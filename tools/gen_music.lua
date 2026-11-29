-- gen_music.lua
-- Pre-renders a game's music to lossless WAV for WowFC (see Core/Music.lua).
--
-- For every song in tools/music_config.lua: run the ROM in WowFC's emulator,
-- wait until the sound engine is idle, write the song request to RAM, then
-- record every APU register write (with its CPU cycle) and the per-channel
-- fingerprints of every frame. The loop point is found where the frame
-- fingerprints start repeating up to the end of the recording. The audio is
-- rendered cycle-exact (tools/apu_render.lua) and cut into:
--   NN.wav       from the end of detection frame K to the loop start
--   NN_loop.wav  one loop (repeated by the tracker)
-- Output goes into the ROM's load-on-demand addon (WowFC_ROM_<Title>\Music\
-- and MusicData.lua, added to its TOC).
--
-- usage: luajit tools/gen_music.lua <repo root> [rom file name filter]

local ROOT, FILTER = arg[1] or ".", arg[2]
local ADDON = ROOT .. "/WowFC"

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
local APURender = dofile(ROOT .. "/tools/apu_render.lua")
local CONFIG = dofile(ROOT .. "/tools/music_config.lua")
local SE = dofile(ROOT .. "/tools/sound_engine.lua")

-- games found by tools/find_music.lua (tools/music_found/*.lua): the sound
-- engine plays the songs alone ("nsf" mode); music_config.lua entries win
do
    local list = io.popen('dir /b "' .. (ROOT .. "/tools/music_found"):gsub("/", "\\") .. '" 2>nul')
    for name in list:lines() do
        if name:match("%.lua$") then
            local found = dofile(ROOT .. "/tools/music_found/" .. name)
            if found.rom and not CONFIG[found.rom] then
                local songs = {}
                for _, s in ipairs(found.songs) do
                    -- (older files: one start method for all songs)
                    local start = found.start or {}
                    songs[#songs + 1] = { value = s.value, snap = s.snap,
                        call = s.call or start.call, poke = s.poke or start.poke, reg = s.reg or "A",
                        name = string.format("%s %02X", (s.poke or start.poke) and string.format("$%04X", s.poke or start.poke) or "Song", s.value) }
                end
                CONFIG[found.rom] = { mode = "nsf", found = found, songs = songs, maxSeconds = 600 }
            end
        end
    end
    list:close()
end

local K = WowFC_Music.K
local NCH = 5
local GAIN = 2.6          -- matches the level of the synthesized tones (tools/gen_tones.py)
local HMOD = 2147483629

local function readRom(name)
    local fh = assert(io.open(ADDON .. "/ROMs/" .. name, "rb")); local raw = fh:read("*a"); fh:close()
    local data = {}; for i = 1, #raw do data[i - 1] = raw:byte(i) end
    return data
end

local frameHashes, findLoop

-- record one song with the sound engine alone (tools/sound_engine.lua)
local function recordNSF(romData, cfg, song)
    local found = cfg.found
    if not cfg._info then
        cfg._info = assert(SE.analyze(romData, { frames = found.frames }))
        assert(cfg._info.play == found.play, "sound engine moved - run find_music.lua again")
    end
    local info = cfg._info
    local p = SE.player(romData, info.snaps[song.snap])
    p:restore()
    p.apu.capture = {}
    if song.call then
        local regs
        for _, it in ipairs(info.inits) do if it.addr == song.call then regs = it.regs end end
        p:callInit(song.call, song.value, regs, song.reg)
    else
        p:poke(song.poke, song.value)
    end
    local h, cyc = {}, {}
    local maxFrames = math.floor((cfg.maxSeconds or 240) * 60)
    local lastSound, sounding = 0, false
    for f = 1, maxFrames do
        local ch = p:frame()
        local any = false
        for c = 1, NCH do
            h[#h + 1] = ch[c]
            if ch[c] ~= 0 then any = true end
        end
        cyc[#cyc + 1] = p:cycle()
        if any then lastSound = f; sounding = true end
        if sounding and f - lastSound > 300 then break end
        if f % 600 == 0 then
            local fh = frameHashes(h)
            local st
            for g = 1, #fh do if fh[g] ~= 0 then st = g; break end end
            if st and findLoop(fh, st) then break end
        end
    end
    return p.apu.capture, h, cyc, 0, 1
end

-- record one song: returns events, per-frame hashes (flat), per-frame end cycles, start cycle
local function record(romData, cfg, song)
    local nes = FC:new({})
    assert(nes:loadROM(romData))
    nes.ppu._tileMode = true
    nes.cpu.noIdle = true
    nes._smb1HackEnabled = false
    nes:start()
    local names = { "A", "B", "SELECT", "START", "UP", "DOWN", "LEFT", "RIGHT" }
    local function input(keys)
        for _, n in ipairs(names) do nes:setButtonState(1, Controller["BUTTON_" .. n], keys[n] and true or false) end
    end
    local every = cfg.everyFrame
    for f = 1, cfg.quiet do
        input(cfg.script and cfg.script(f) or {})
        if every then every(nes.cpu.mem) end
        nes:frame()
    end
    input({})
    local apu, cpu = nes.apu, nes.cpu
    if cfg.silence then
        cpu.mem[cfg.silence.addr] = cfg.silence.value
        for _ = 1, 30 do
            if every then every(cpu.mem) end
            nes:frame()
        end
    end
    cpu.mem[song.addr] = song.value
    apu.capture = {}
    local h, cyc = {}, {}
    local origTick = apu.tick
    apu.tick = function(self)
        origTick(self)
        local ch = self.chHash
        for c = 1, NCH do h[#h + 1] = ch[c] end
        cyc[#cyc + 1] = cpu._cpuCycleBase
    end
    local cycle0 = cpu._cpuCycleBase
    local maxFrames = math.floor((cfg.maxSeconds or 120) * 60)
    local lastSound, sounding = 0, false
    local consumed
    local jingleGap = song.jingle and 120 or 300
    for f = 1, maxFrames do
        if every then every(cpu.mem) end
        nes:frame()
        if not consumed and cpu.mem[song.addr] ~= song.value then consumed = f end
        -- stop as soon as the loop is confirmed (checked every 10 s)
        if not song.jingle and f % 600 == 0 then
            local fh = frameHashes(h)
            local st
            for g = consumed or 1, #fh do if fh[g] ~= 0 then st = g; break end end
            if st and findLoop(fh, st) then break end
        end
        local b = (f - 1) * NCH
        local any = false
        for c = 1, NCH do if h[b + c] ~= 0 then any = true; break end end
        if any then lastSound = f; sounding = true end
        -- a jingle is over after 2 s of silence (other songs: 5 s)
        if sounding and f - lastSound > jingleGap then break end
    end
    return apu.capture, h, cyc, cycle0, consumed or 1
end

frameHashes = function(h)
    local n = #h / NCH
    local fh = {}
    for f = 1, n do
        local x = 7
        for c = 1, NCH do x = (x * 1000003 + h[(f - 1) * NCH + c]) % HMOD end
        local silent = true
        for c = 1, NCH do if h[(f - 1) * NCH + c] ~= 0 then silent = false; break end end
        fh[f] = silent and 0 or x
    end
    return fh
end

-- earliest (j, i) with frames j.. == frames i.. up to the end of the recording
-- and at least one whole period recorded after i
findLoop = function(fh, s)
    local n = #fh
    local W = 16
    local index = {}
    local function wkey(p)
        local x, nz = 11, 0
        for k = 0, W - 1 do
            local v = fh[p + k]
            if v ~= 0 then nz = nz + 1 end
            x = (x * 1000003 + v) % HMOD
        end
        return nz >= 4 and x or nil
    end
    for i = s, n - W do
        local key = wkey(i)
        if key then
            local list = index[key]
            if list then
                for _, j in ipairs(list) do
                    local period = i - j
                    if n - i >= period and period >= 120 then
                        local ok = true
                        for k = 0, n - i - 1 do
                            if fh[j + k] ~= fh[i + k] then ok = false; break end
                        end
                        if ok then return j, i end
                    end
                end
                list[#list + 1] = i
            else
                index[key] = { i }
            end
        end
    end
    return nil
end

local function slice(samples, cycle0, fromCycle, toCycle)
    local hz = APURender.OUT_HZ / APURender.CPU_HZ
    local a = math.floor((fromCycle - cycle0) * hz + 0.5) + 1
    local b = math.floor((toCycle - cycle0) * hz + 0.5)
    local out = {}
    for k = a, b do out[#out + 1] = samples[k] or 0 end
    return out
end

local function luaList(t)
    local parts = {}
    for i = 1, #t do parts[i] = tostring(t[i]) end
    return table.concat(parts, ",")
end

for romName, cfg in pairs(CONFIG) do
    if not FILTER or romName:find(FILTER, 1, true) then
        local folder = WowFC_ROM_INDEX[romName]
        assert(folder, "no ROM addon for " .. romName .. " (run convert_roms.py first)")
        local dir = ROOT .. "/" .. folder
        os.execute('mkdir "' .. (dir .. "/Music"):gsub("/", "\\") .. '" 2>nul')
        local romData = readRom(romName)
        local entries = {}
        local seenSongs = {}
        for si, song in ipairs(cfg.songs) do
            local t0 = os.clock()
            local events, h, cyc, cycle0, consumed = (cfg.mode == "nsf" and recordNSF or record)(romData, cfg, song)
            local fh = frameHashes(h)
            local s
            for f = consumed, #fh do if fh[f] ~= 0 then s = f; break end end
            if not s or not cyc[s + K] then
                print(string.format("  %-14s no sound - skipped (request consumed at frame %s, %d frames)",
                    song.name, tostring(consumed), #fh))
            else
                local j, i
                if not song.jingle then j, i = findLoop(fh, s) end
                local holdEnd
                if i then
                    -- a "loop" that is really a held state after the song (a
                    -- pattern shorter than 2 s repeating): the song has ended
                    for per = 1, 119 do
                        local ok = true
                        for k = j, i - 1 - per do
                            if fh[k] ~= fh[k + per] then ok = false; break end
                        end
                        if ok then holdEnd = math.min(#fh, j + 30); j, i = nil, nil; break end
                    end
                end
                if i then
                    -- the loop anchor needs K frames of the song before the loop
                    -- start; frames repeat to the end, so the loop may start later
                    local d = math.max(0, s + K - j)
                    j, i = j + d, i + d
                end
                local lastAbs
                if i then
                    lastAbs = i - 1
                elseif holdEnd then
                    lastAbs = holdEnd
                else
                    lastAbs = s
                    for f = #fh, s, -1 do if fh[f] ~= 0 then lastAbs = math.min(#fh, f + 30); break end end
                end
                -- skip short effects (no loop, under 3 s) and repeats of a song
                local sig = 7
                for f = s, lastAbs do sig = (sig * 1000003 + fh[f]) % HMOD end
                local short = not i and (lastAbs - s) < 180 and cfg.mode == "nsf"
                -- still sounding at the end of the recording, with no loop: no
                -- exact repetition was found, the tracker could not follow it
                local runaway = not i and not holdEnd and cfg.mode == "nsf" and lastAbs >= #fh - 31
                    and #fh >= math.floor((cfg.maxSeconds or 240) * 60) - 1
                if runaway then
                    print(string.format("  %-14s no loop within %d s - skipped", song.name, cfg.maxSeconds or 240))
                    goto continue
                end
                local skip = short or seenSongs[sig]
                seenSongs[sig] = true
                if skip then
                    print(string.format("  %-14s %s - skipped", song.name, short and "short effect" or "same as an earlier song"))
                    goto continue
                end
                local endCycle = cyc[lastAbs]
                local samples = APURender.render(events, endCycle, cycle0)
                local base = string.format("%02d", si)
                local rel = "Interface\\AddOns\\" .. folder .. "\\Music\\"
                -- main file: up to the loop start (the loop file takes over there)
                -- (a song that loops from its first frame starts with the loop file)
                local mainS = slice(samples, cycle0, cyc[s + K - 1], cyc[i and (j - 1) or lastAbs])
                local entry = { name = song.name, startFrame = K }
                if #mainS > 0 then
                    APURender.writeWav(dir .. "/Music/" .. base .. ".wav", mainS, GAIN)
                    entry.file = rel .. base .. ".wav"
                    entry.seconds = #mainS / APURender.OUT_HZ
                else
                    entry.file = rel .. base .. "_loop.wav"
                end
                local hs = {}
                for f = s, lastAbs do
                    for c = 1, NCH do hs[#hs + 1] = h[(f - 1) * NCH + c] end
                end
                entry.h = hs
                if i then
                    local loopS = slice(samples, cycle0, cyc[j - 1], cyc[i - 1])
                    APURender.writeWav(dir .. "/Music/" .. base .. "_loop.wav", loopS, GAIN)
                    entry.loopFile = rel .. base .. "_loop.wav"
                    entry.loopSeconds = #loopS / APURender.OUT_HZ
                    if not entry.seconds then entry.seconds = entry.loopSeconds end
                    entry.loopFrom = j - s + 1
                    entry.loopTo = i - s + 1
                end
                entries[#entries + 1] = entry
                print(string.format("  %-14s %5.1f s%s  (%.1f s to make)", song.name, #mainS / APURender.OUT_HZ,
                    i and string.format(", loop %.1f s", (i - j) / 60.0988) or ", no loop", os.clock() - t0))
            end
            ::continue::
        end
        -- MusicData.lua
        local o = assert(io.open(dir .. "/MusicData.lua", "wb"))
        o:write("-- MusicData.lua - generated by tools/gen_music.lua, do not edit\n")
        o:write("_G.WowFC_MUSIC = _G.WowFC_MUSIC or {}\n")
        o:write(string.format("WowFC_MUSIC[%q] = { tracks = {\n", romName))
        for _, e in ipairs(entries) do
            o:write(string.format("{ name = %q, startFrame = %d, file = %q, seconds = %.6f, ", e.name, e.startFrame, e.file, e.seconds))
            if e.loopFile then
                o:write(string.format("loopFile = %q, loopSeconds = %.6f, loopFrom = %d, loopTo = %d, ",
                    e.loopFile, e.loopSeconds, e.loopFrom, e.loopTo))
            end
            o:write("h = {", luaList(e.h), "} },\n")
        end
        o:write("} }\n")
        o:close()
        -- add MusicData.lua to the ROM addon's TOC
        local tocPath = dir .. "/" .. folder .. ".toc"
        local f = assert(io.open(tocPath, "rb")); local toc = f:read("*a"); f:close()
        if not toc:find("MusicData.lua", 1, true) then
            f = assert(io.open(tocPath, "ab")); f:write("MusicData.lua\n"); f:close()
        end
        print(string.format("%s: %d songs -> %s", romName, #entries, folder))
    end
end
