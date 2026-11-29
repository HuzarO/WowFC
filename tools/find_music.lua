-- find_music.lua
-- Finds a game's sound engine and how songs are started, and lists the songs
-- - the input for tools/music_config.lua (mode = "nsf").
--
-- 1. tools/sound_engine.lua runs the game (Start at the title, then a little
--    play) and finds the per-frame play routine, the RAM it reads, routines
--    that feed it ("start sound(A)") and snapshots every 150 frames.
-- 2. For every RAM candidate (poke value) and every start routine (call with
--    A = value), values 0..255 are tried: the engine alone runs 150 frames
--    from several snapshots. A value is a song when the result is sustained
--    sound (not a short effect) and at least two snapshots give exactly the
--    same result - a song starts the same whatever was playing before.
--
-- usage: luajit tools/find_music.lua <repo root> <rom file name> [frames]

local ROOT, ROM = arg[1], arg[2]
local FRAMES = tonumber(arg[3] or "1800")
local SE = dofile(ROOT .. "/tools/sound_engine.lua")
SE.load(ROOT)
local NCH = SE.NCH
local HMOD = 2147483629
local PROBE, SKIP, MAXSNAPS = 150, 8, 8

local rom = SE.readRom(ROOT, ROM)
local t0 = os.clock()
local info, err = SE.analyze(rom, { frames = FRAMES })
assert(info, err)
print(string.format("%s: play routine $%04X (%.2f calls/frame, %.0f%% of %d APU writes), %d RAM candidates, %d start routines, %d snapshots, %.1f s",
    ROM, info.play, info.calls, info.coverage * 100, info.apuWrites, #info.candidates, #info.inits, #info.snaps, os.clock() - t0))
assert(#info.snaps >= 2, "not enough snapshots")

-- evenly spaced snapshots
local players, snapIndex = {}, {}
local step = math.max(1, #info.snaps / MAXSNAPS)
for k = 1, #info.snaps, step do
    players[#players + 1] = SE.player(rom, info.snaps[math.floor(k)])
    snapIndex[#players] = math.floor(k)
end

local function run(p, addr, v, init)
    p:restore()
    if init then p:callInit(init.addr, v, init.regs, init.reg) elseif addr then p:poke(addr, v) end
    local x, sounding, late = 7, 0, 0
    for f = 1, PROBE do
        local h = p:frame()
        local any = false
        for c = 1, NCH do
            if f > SKIP then x = (x * 1000003 + h[c]) % HMOD end
            if h[c] ~= 0 then any = true end
        end
        if any then
            sounding = sounding + 1
            if f > PROBE - 30 then late = late + 1 end
        end
    end
    return x, (sounding >= 90 or late >= 20)
end

local base = {}
for i, p in ipairs(players) do base[i] = run(p) end

-- value -> song outcome (or nil) and the snapshot to record it from: two
-- snapshots agreeing on sustained sound
local function probe(addr, v, init)
    local got = {}
    for i, p in ipairs(players) do
        local x, sustained = run(p, addr, v, init)
        if sustained and x ~= base[i] then
            if got[x] then return x, got[x] end
            got[x] = snapIndex[i]
        end
    end
    return nil
end

local function scan(addr, init)
    -- quick check: does this candidate change anything at all?
    local p = players[1]
    local touched = false
    for _, v in ipairs({ 0x01, 0x02, 0x10, 0x40, 0x80 }) do
        if run(p, addr, v, init) ~= base[1] then touched = true; break end
    end
    if not touched then return nil end
    local seen, songs = {}, {}
    for v = 0, 255 do
        local x, snap = probe(addr, v, init)
        if x and not seen[x] then seen[x] = true; songs[#songs + 1] = v; songs["snap" .. v] = snap end
    end
    return songs
end

local results = {}
for _, a in ipairs(info.candidates) do
    local songs = scan(a)
    if songs and #songs > 0 then results[#results + 1] = { addr = a, songs = songs } end
end
for i = 1, math.min(10, #info.inits) do
    for _, reg in ipairs({ "A", "X", "Y" }) do
        local init = { addr = info.inits[i].addr, regs = info.inits[i].regs, reg = reg }
        local songs = scan(nil, init)
        if songs and #songs > 0 then results[#results + 1] = { addr = init.addr, songs = songs, init = init } end
    end
end
table.sort(results, function(a, b) return #a.songs > #b.songs end)
for i = 1, math.min(6, #results) do
    local r = results[i]
    local vs = {}
    for _, v in ipairs(r.songs) do vs[#vs + 1] = string.format("%02X", v) end
    print(string.format("  %s $%04X%s: %d songs: %s", r.init and ("call(" .. r.init.reg .. ")") or "poke", r.addr,
        (not r.init and info.writtenOutside[r.addr]) and " (game writes it)" or "", #r.songs, table.concat(vs, " ")))
end
-- the ways to start songs, for tools/gen_music.lua (mode "nsf"): the best
-- one plus others with at least 3 songs (e.g. separate music / jingle
-- requests); a routine giving the same list as one already taken is a wrapper
local chosen = {}
-- engines with one request flag per sound (e.g. Namco: a byte per sound):
-- every address is its own song
local perAddress = results[1] and #results[1].songs < 3
for _, r in ipairs(results) do
    if perAddress then
        if #chosen < 40 then chosen[#chosen + 1] = r end
    elseif #chosen >= 3 then break end
    if not perAddress and (#chosen == 0 or #r.songs >= 3) then
        local key = table.concat(r.songs, ",")
        local dup = false
        for _, c in ipairs(chosen) do if table.concat(c.songs, ",") == key then dup = true end end
        if not dup then chosen[#chosen + 1] = r end
    end
end
if #chosen > 0 then
    local dir = ROOT .. "/tools/music_found"
    os.execute('mkdir "' .. dir:gsub("/", "\\") .. '" 2>nul')
    local o = assert(io.open(dir .. "/" .. ROM:gsub("[^%w]+", "_") .. ".lua", "wb"))
    local NL = "\n"
    o:write("-- generated by tools/find_music.lua" .. NL .. "return {" .. NL)
    o:write(string.format("    rom = %q, frames = %d, play = 0x%04X,", ROM, FRAMES, info.play) .. NL)
    o:write("    songs = {" .. NL)
    for _, r in ipairs(chosen) do
        local start = r.init and string.format("call = 0x%04X, reg = %q", r.addr, r.init.reg)
            or string.format("poke = 0x%04X", r.addr)
        for _, v in ipairs(r.songs) do
            o:write(string.format("        { value = 0x%02X, snap = %d, %s },", v, r.songs["snap" .. v], start) .. NL)
        end
    end
    o:write("    }," .. NL .. "}" .. NL)
    o:close()
end
print(string.format("done in %.1f s", os.clock() - t0))
