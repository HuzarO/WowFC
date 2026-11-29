-- sound_engine.lua
-- Finds and drives a game's sound engine in isolation, the way NSF rips
-- play NES music: only the engine's per-frame "play" routine runs, the rest
-- of the game is frozen (no sound effects, no deaths, no timers).
--
--   SE.load(root)                         loads WowFC's emulator (no WoW)
--   SE.analyze(romData, opts)             runs the game with scripted input and
--       returns { play = addr, calls = n per frame, snap = snapshot taken when
--       the play routine is entered, candidates = { RAM addresses the engine
--       reads but the game writes } }
--   SE.player(snap)                       an isolated player:
--       p:restore()  p:poke(addr, v)  p:frame() -> fingerprints (5)
--       p.apu.capture / p:cycle()  for rendering
--
-- usage as a library: local SE = dofile("tools/sound_engine.lua")

local SE = {}
local NCH = 5

function SE.load(root)
    local ADDON = root .. "/WowFC"
    local function noop() end
    local mt = { __index = function(t, k) if type(k) == "string" and k:match("^%u") then return noop end end }
    CreateFrame = function() return setmetatable({}, mt) end
    UIParent = CreateFrame(); GetTime = os.clock; debugprofilestop = function() return os.clock() * 1000 end
    PlaySoundFile = function() return false end; StopSound = noop; SetCVar = noop; GetCVar = function() return "1" end
    GetLocale = function() return "enUS" end
    C_Timer = { After = noop, NewTicker = function() return { Cancel = noop } end }; WowFCDB = {}
    for line in io.lines(ADDON .. "/WowFC.toc") do
        line = line:gsub("\r", "")
        if line:match("^Core\\.*%.lua$") or (line:match("^Utils\\.*%.lua$") and not line:match("ROMData")) or line:match("^Locales") then
            assert(loadfile(ADDON .. "/" .. line:gsub("\\", "/")))("WowFC", {})
        end
    end
    assert(loadfile(ADDON .. "/Utils/ROMData_Generated.lua"))()
end

function SE.readRom(root, name)
    local fh = assert(io.open(root .. "/WowFC/ROMs/" .. name, "rb")); local raw = fh:read("*a"); fh:close()
    local data = {}; for i = 1, #raw do data[i - 1] = raw:byte(i) end
    return data
end

local KEYS = { "A", "B", "SELECT", "START", "UP", "DOWN", "LEFT", "RIGHT" }

-- Start once, later a little movement
function SE.defaultScript(f)
    return { START = (f >= 120 and f < 126), RIGHT = f > 900 and (f % 120) < 60,
        A = f > 900 and (f % 90) < 8 }
end
local function input(nes, keys)
    for _, n in ipairs(KEYS) do nes:setButtonState(1, Controller["BUTTON_" .. n], keys and keys[n] and true or false) end
end

-- copy of the mapper's bank registers (scalars and small tables, not RAM)
local function mapperRegs(m)
    local r = {}
    for k, v in pairs(m) do
        if k ~= "nes" and k ~= "rom" and k ~= "_prgRam" then
            if type(v) == "table" then
                local t = {}
                for i, x in pairs(v) do t[i] = x end
                r[k] = t
            elseif type(v) ~= "function" then
                r[k] = v
            end
        end
    end
    return r
end

local function restoreMapper(m, r)
    for k, v in pairs(r) do
        if type(v) == "table" then
            local t = m[k]
            for i, x in pairs(v) do t[i] = x end
        else
            m[k] = v
        end
    end
end

local function copyTable(t)
    local c = {}
    for k, v in pairs(t) do c[k] = v end
    return c
end

local APU_PARTS = { "pulse1", "pulse2", "triangle", "noise", "dmc" }

-- Run the game with the stepping CPU and a shadow call stack (by stack
-- pointer, robust to RTS tricks): attribute every APU register write and
-- every RAM access to the routines on the stack.
function SE.analyze(romData, opts)
    local frames = opts.frames or 1800
    local script = opts.script or SE.defaultScript
    local snapEvery = opts.snapEvery or 150

    local nes, cpu
    local stack = {}                 -- { target, sp }
    local writesIn = {}              -- target -> APU writes inside
    local callsIn = {}               -- target -> number of entries
    local apuWrites = 0
    local readByEngine, writtenOutside = {}, {}
    local engine                     -- set after the first pass
    local engineDepth = 0
    local writesBy, aValues, initRegs = {}, {}, {}
    local snaps, nextSnap = {}, 60
    local tracing = true
    local function peek(a)
        tracing = false
        local v = cpu:load(a)
        tracing = true
        return v
    end

    -- a fresh run of the game, instrumented
    local function boot()
        nes = FC:new({})
        assert(nes:loadROM(romData))
        nes.ppu._tileMode = true
        nes.useFastCPU = false
        nes._smb1HackEnabled = false
        nes:start()
        cpu = nes.cpu
        stack, engineDepth = {}, 0
        local origEmu = cpu.emulate
        -- the stepping CPU reports every memory access here
        cpu.traceMem = function(a, v)
            if not tracing then return end
            if v == nil then
                if engine and engineDepth > 0 and a < 0x2000 then readByEngine[a % 0x800] = true end
                return
            end
            if not engine and a >= 0x4000 and a <= 0x4017 and a ~= 0x4014 and a ~= 0x4016 then
                apuWrites = apuWrites + 1
                local seen = {}
                for _, e in ipairs(stack) do
                    if not seen[e[1]] then seen[e[1]] = true; writesIn[e[1]] = (writesIn[e[1]] or 0) + 1 end
                end
            end
            if engine and engineDepth == 0 and a < 0x2000 then
                local ra = a % 0x800
                writtenOutside[ra] = true
                for _, e in ipairs(stack) do
                    local w = writesBy[e[1]]
                    if not w then w = {}; writesBy[e[1]] = w end
                    w[ra] = true
                end
            end
        end
        cpu.emulate = function(self)
            local nmi = self.nmiRaised
            local pc = self.REG_PC
            local sp = self.REG_SP
            local op = peek(pc)
            if nmi then
                local vec = peek(0xFFFA) + peek(0xFFFB) * 256
                stack[#stack + 1] = { vec, sp }
            elseif op == 0x20 then
                local t = peek(pc + 1) + peek(pc + 2) * 256
                if engine and t == engine and nes.frameCount >= nextSnap then
                    -- snapshots at the call (the banks and RAM the engine runs
                    -- with), every snapEvery frames from the title screen on
                    snaps[#snaps + 1] = SE.snapshot(nes, t)
                    nextSnap = nes.frameCount + snapEvery
                end
                stack[#stack + 1] = { t, sp }
                if not engine then callsIn[t] = (callsIn[t] or 0) + 1 end
                -- a possible "start sound(A)" routine: remember A and the banks
                if engine and engineDepth == 0 and t ~= engine then
                    local av = aValues[t]
                    if not av then av = {}; aValues[t] = av; initRegs[t] = mapperRegs(nes.mmap) end
                    av[self.REG_ACC] = true
                    callsIn[t] = (callsIn[t] or 0) + 1
                end
                if engine and t == engine then engineDepth = engineDepth + 1 end
            end
            local c = origEmu(self)
            while #stack > 0 and self.REG_SP >= stack[#stack][2] do
                local e = table.remove(stack)
                if engine and e[1] == engine then engineDepth = engineDepth - 1 end
            end
            return c
        end
    end

    -- pass 1: find the engine routine
    boot()
    for f = 1, frames do input(nes, script(f)); nes:frame() end
    local best, bestCalls
    for t, n in pairs(writesIn) do
        if n >= apuWrites * 0.5 then
            local calls = (callsIn[t] or 0) / frames
            -- outermost routine called about once per frame (not the NMI itself)
            if calls >= 0.5 and calls <= 1.5 and (not best or n > writesIn[best] or
                (n == writesIn[best] and calls < bestCalls)) then
                best, bestCalls = t, calls
            end
        end
    end
    if not best then return nil, "no per-frame routine contains the APU writes", { writesIn = writesIn, callsIn = callsIn, apuWrites = apuWrites, frames = frames } end
    local coverage = writesIn[best] / math.max(1, apuWrites)
    engine = best
    callsIn = {}
    -- pass 2: the same run again from power-on, collecting the engine's RAM,
    -- the routines that feed it and snapshots
    boot()
    for f = 1, frames do input(nes, script(f)); nes:frame() end
    -- every RAM byte the engine reads (not the stack page)
    local candidates = {}
    for a in pairs(readByEngine) do if a < 0x100 or a >= 0x200 then candidates[#candidates + 1] = a end end
    table.sort(candidates)
    -- routines outside the engine that write RAM the engine reads and are
    -- called with several values of A: candidates for "start sound(A)"
    local inits = {}
    for t, w in pairs(writesBy) do
        local hits = 0
        for a in pairs(w) do if readByEngine[a] and (a < 0x100 or a >= 0x200) then hits = hits + 1 end end
        local na = 0
        for _ in pairs(aValues[t] or {}) do na = na + 1 end
        if hits > 0 and na >= 2 and t ~= engine then
            inits[#inits + 1] = { addr = t, hits = hits, aCount = na, regs = initRegs[t], calls = callsIn[t] or 0 }
        end
    end
    table.sort(inits, function(x, y)
        if (x.hits <= 4) ~= (y.hits <= 4) then return x.hits <= 4 end   -- small, focused writers first
        return x.aCount > y.aCount
    end)
    return { play = engine, calls = bestCalls, snaps = snaps, snap = snaps[1], candidates = candidates, nes = nes,
        inits = inits,
        writtenOutside = writtenOutside,
        apuWrites = apuWrites, coverage = coverage }
end

function SE.snapshot(nes, play)
    local cpu, apu = nes.cpu, nes.apu
    local s = { play = play, ram = {}, mapper = mapperRegs(nes.mmap), apu = {} }
    for i = 0, 0x7FF do s.ram[i] = cpu.mem[i] end
    if nes.mmap._prgRam then
        s.prgRam = {}
        for i = 0, 0x1FFF do s.prgRam[i] = nes.mmap._prgRam[i] end
    end
    for _, k in ipairs(APU_PARTS) do s.apu[k] = copyTable(apu[k]) end
    s.sp = cpu.REG_SP
    s.flags = cpu:getStatus()
    return s
end

-- isolated player over a fresh emulator instance
function SE.player(romData, snap)
    local nes = FC:new({})
    assert(nes:loadROM(romData))
    nes.cpu.noIdle = true
    nes:start()
    local p = { nes = nes, cpu = nes.cpu, apu = nes.apu, snap = snap, frameNo = 0 }
    local CYC = 29780.5
    function p:restore()
        local cpu, apu = self.cpu, self.apu
        for i = 0, 0x7FF do cpu.mem[i] = snap.ram[i] end
        if snap.prgRam and nes.mmap._prgRam then
            for i = 0, 0x1FFF do nes.mmap._prgRam[i] = snap.prgRam[i] end
        end
        apu:reset()
        for _, k in ipairs(APU_PARTS) do
            local t = apu[k]
            for key, v in pairs(snap.apu[k]) do t[key] = v end
        end
        apu.chHash = {}
        self.frameNo = 0
        cpu._cpuCycleBase = 0
    end
    function p:poke(a, v) self.cpu.mem[a] = v end
    -- call a "start sound(A)" routine with the banks it was called with
    function p:callInit(addr, a, regs, reg)
        local cpu = self.cpu
        if regs then restoreMapper(nes.mmap, regs); nes:_syncPrgPages() end
        local sp = snap.sp
        cpu.mem[0x100 + sp] = 0xFF; cpu.mem[0x100 + ((sp - 1) % 256)] = 0xFF
        cpu.REG_SP = (sp - 2) % 256
        cpu.REG_PC = addr
        cpu.REG_ACC, cpu.REG_X, cpu.REG_Y = 0, 0, 0
        if reg == "X" then cpu.REG_X = a elseif reg == "Y" then cpu.REG_Y = a else cpu.REG_ACC = a end
        cpu.F_INTERRUPT = 1
        cpu.nmiRaised, cpu.irqRequested = false, false
        local c0 = cpu._cpuCycleBase
        cpu:run(1e9, 100000, sp)
        cpu._cpuCycleBase = c0
    end
    -- one frame: call the play routine (with the banks it was called with), clock the APU
    function p:frame()
        local cpu = self.cpu
        restoreMapper(nes.mmap, snap.mapper)
        nes:_syncPrgPages()
        cpu._cpuCycleBase = math.floor(self.frameNo * CYC)
        cpu:setStatus(snap.flags)
        cpu.F_INTERRUPT = 1
        cpu.nmiRaised, cpu.irqRequested = false, false
        -- return address $0000 - 1 pushed on the snapshot's stack
        local sp = snap.sp
        cpu.mem[0x100 + sp] = 0xFF; cpu.mem[0x100 + ((sp - 1) % 256)] = 0xFF
        cpu.REG_SP = (sp - 2) % 256
        cpu.REG_PC = snap.play
        local spEntry = sp
        local _, n, why = cpu:run(1e9, 200000, spEntry)
        self.frameNo = self.frameNo + 1
        cpu._cpuCycleBase = math.floor(self.frameNo * CYC)
        self.apu:tick()
        return self.apu.chHash
    end
    function p:cycle() return self.cpu._cpuCycleBase end
    return p
end

SE.NCH = NCH
return SE
