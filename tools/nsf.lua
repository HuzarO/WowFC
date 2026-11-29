-- nsf.lua
-- NSF / NSFe music files (NES Sound Format: a game's sound driver and music
-- data with its INIT and PLAY routines) played on WowFC's own CPU and APU,
-- so tools/gen_music.lua can render every song of a game from an NSF rip
-- (e.g. made with NesNsfRipper, or from an NSF archive).
--
--   NSF.read(path) -> nsf { songs, start, load, init, play, banks (8 values
--       or nil), data (0-based bytes), labels (NSFe tlbl), chips }
--   NSF.player(nsf) -> p:start(song) (1-based), p:frame() -> APU
--       fingerprints, p:cycle(), p.apu.capture (writes for apu_render.lua)
--
-- Requires WowFC's emulator to be loaded (tools/sound_engine.lua SE.load).
-- Expansion sound chips (VRC6, N163, ...) are not emulated: NSFs that need
-- them are reported.

local NSF = {}
local CYC = 29780.5      -- NTSC CPU cycles per frame

local function u16(b, i) return b[i] + b[i + 1] * 256 end
local function u32(b, i) return b[i] + b[i + 1] * 256 + b[i + 2] * 65536 + b[i + 3] * 16777216 end

local function readBytes(path)
    local fh = assert(io.open(path, "rb"))
    local raw = fh:read("*a")
    fh:close()
    local b = {}
    for i = 1, #raw do b[i - 1] = raw:byte(i) end
    return b, #raw
end

local function parseNSF(b, n)
    local nsf = {
        songs = b[6], start = b[7], load = u16(b, 8), init = u16(b, 10), play = u16(b, 12),
        chips = b[0x7B], data = {}, labels = {},
    }
    local banked = false
    for i = 0, 7 do if b[0x70 + i] ~= 0 then banked = true end end
    if banked then
        nsf.banks = {}
        for i = 0, 7 do nsf.banks[i] = b[0x70 + i] end
    end
    for i = 0x80, n - 1 do nsf.data[i - 0x80] = b[i] end
    local function str(o)
        local s = {}
        for i = o, o + 31 do
            if b[i] == 0 then break end
            s[#s + 1] = string.char(b[i])
        end
        return table.concat(s)
    end
    nsf.title = str(0x0E)
    return nsf
end

local function parseNSFe(b, n)
    local nsf = { data = {}, labels = {}, chips = 0 }
    local p = 4
    while p + 8 <= n do
        local len = u32(b, p)
        local id = string.char(b[p + 4], b[p + 5], b[p + 6], b[p + 7])
        local o = p + 8
        if id == "INFO" then
            nsf.load, nsf.init, nsf.play = u16(b, o), u16(b, o + 2), u16(b, o + 4)
            nsf.chips = b[o + 7] or 0
            nsf.songs = len > 8 and b[o + 8] or 1
            nsf.start = (len > 9 and b[o + 9] or 0) + 1
        elseif id == "DATA" then
            for i = 0, len - 1 do nsf.data[i] = b[o + i] end
        elseif id == "BANK" then
            nsf.banks = {}
            for i = 0, 7 do nsf.banks[i] = i < len and b[o + i] or 0 end
        elseif id == "tlbl" then
            local cur, k = {}, 1
            for i = 0, len - 1 do
                if b[o + i] == 0 then
                    nsf.labels[k] = table.concat(cur); cur = {}; k = k + 1
                else
                    cur[#cur + 1] = string.char(b[o + i])
                end
            end
        elseif id == "auth" then
            local cur = {}
            for i = 0, len - 1 do
                if b[o + i] == 0 then break end
                cur[#cur + 1] = string.char(b[o + i])
            end
            nsf.title = table.concat(cur)
        elseif id == "NEND" then
            break
        end
        p = o + len
    end
    assert(nsf.init and nsf.play, "NSFe without INFO chunk")
    return nsf
end

function NSF.read(path)
    local b, n = readBytes(path)
    local magic = string.char(b[0], b[1], b[2], b[3])
    if magic == "NESM" then return parseNSF(b, n) end
    if magic == "NSFE" then return parseNSFe(b, n) end
    error("not an NSF/NSFe file: " .. path)
end

-- An emulator instance whose memory map is the NSF's: RAM, $6000-$7FFF RAM,
-- $8000-$FFFF from the NSF data (directly at the load address, or in 4 KB
-- banks selected by $5FF8-$5FFF).
function NSF.player(nsf)
    local nes = FC:new({})
    nes.cpu:setPrgSource(nil)      -- no PRG page tables: every read goes through the map below
    nes.cpu.noIdle = true
    local data, load = nsf.data, nsf.load
    local bank = {}
    local ram6 = {}
    local mapper = {}
    function mapper.load(_, a)
        if a >= 0x6000 and a < 0x8000 then return ram6[a - 0x6000] or 0 end
        if a < 0x8000 then return 0 end
        if nsf.banks then
            local w = math.floor((a - 0x8000) / 4096)
            -- banked data starts at the load address' offset inside its 4 KB page
            return data[bank[w] * 4096 + (a % 4096) - (load % 4096)] or 0
        end
        return data[a - load] or 0
    end
    function mapper.write(_, a, v)
        if a >= 0x6000 and a < 0x8000 then ram6[a - 0x6000] = v end
    end
    nes.mmap = mapper
    -- bank registers $5FF8-$5FFF (not routed by FC:memoryMapperWrite)
    local baseWrite = nes.memoryMapperWrite
    nes.memoryMapperWrite = function(self, a, v)
        if a >= 0x5FF8 and a <= 0x5FFF then
            bank[a - 0x5FF8] = v
            return
        end
        return baseWrite(self, a, v)
    end

    local p = { nes = nes, cpu = nes.cpu, apu = nes.apu, frameNo = 0, nsf = nsf }
    local SENTINEL_SP = 0xFD

    local function call(addr, a, x)
        local cpu = p.cpu
        local sp = SENTINEL_SP
        cpu.mem[0x100 + sp] = 0xFF; cpu.mem[0x100 + sp - 1] = 0xFF
        cpu.REG_SP = sp - 2
        cpu.REG_PC = addr
        cpu.REG_ACC, cpu.REG_X, cpu.REG_Y = a or 0, x or 0, 0
        cpu.F_INTERRUPT = 1
        cpu.nmiRaised, cpu.irqRequested = false, false
        cpu:run(1e9, 500000, sp)
    end

    -- NSF spec init: RAM and $6000 cleared, APU reset, banks from the header,
    -- A = song - 1, X = 0 (NTSC), then INIT
    function p:start(song)
        local cpu = self.cpu
        for i = 0, 0x7FF do cpu.mem[i] = 0 end
        for k in pairs(ram6) do ram6[k] = nil end
        self.apu:reset()
        self.apu.chHash = {}
        cpu._cpuCycleBase = 0
        self.frameNo = 0
        local w = function(a, v) nes:memoryMapperWrite(a, v) end
        for a = 0x4000, 0x4013 do w(a, 0) end
        w(0x4015, 0x00); w(0x4015, 0x0F); w(0x4017, 0x40)
        for i = 0, 7 do
            if nsf.banks then bank[i] = nsf.banks[i] else bank[i] = i end
        end
        call(nsf.init, song - 1, 0)
        cpu._cpuCycleBase = 0
    end

    function p:frame()
        local cpu = self.cpu
        cpu._cpuCycleBase = math.floor(self.frameNo * CYC)
        call(nsf.play)
        self.frameNo = self.frameNo + 1
        cpu._cpuCycleBase = math.floor(self.frameNo * CYC)
        self.apu:tick()
        return self.apu.chHash
    end

    function p:cycle() return self.cpu._cpuCycleBase end
    return p
end

return NSF
