-- apu_capture.lua
-- Runs a ROM in WowFC's emulator (no WoW needed) and writes every APU
-- register write with its CPU cycle to a log for tools/apu_render.lua.
--
-- usage: luajit tools/apu_capture.lua <WowFC addon dir> <rom.nes> <out.lua> <frames> [inputScript]
--   inputScript: optional Lua file returning function(frame) -> { A=true, START=true, ... }
--   (default: press Start at frame 120, nothing else)

local ADDON, ROMFILE, OUT, FRAMES, SCRIPT = arg[1], arg[2], arg[3], tonumber(arg[4] or "3600"), arg[5]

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

local fh = assert(io.open(ROMFILE, "rb")); local raw = fh:read("*a"); fh:close()
local data = {}; for i = 1, #raw do data[i - 1] = raw:byte(i) end
local nes = FC:new({})
assert(nes:loadROM(data), "loadROM failed")
nes.ppu._tileMode = true
-- exact timing for audio: no idle-loop skipping (it shifts loop phases)
nes.cpu.noIdle = true
-- real NMI timing (the SMB1 shortcut runs its NMI handler with the PPU stopped,
-- which stretches the CPU cycle timeline)
nes._smb1HackEnabled = false
nes:start()
nes.apu.capture = {}

local script = SCRIPT and dofile(SCRIPT) or function(f)
    return { START = (f >= 120 and f < 126) }
end
local C = Controller
local names = { "A", "B", "SELECT", "START", "UP", "DOWN", "LEFT", "RIGHT" }
for f = 1, FRAMES do
    local keys = script(f) or {}
    for _, n in ipairs(names) do nes:setButtonState(1, C["BUTTON_" .. n], keys[n] and true or false) end
    nes:frame()
end

local cap = nes.apu.capture
local o = assert(io.open(OUT, "wb"))
o:write("return { endCycle = ", tostring(nes.cpu._cpuCycleBase), ", events = {\n")
for _, e in ipairs(cap) do
    if e[4] then
        o:write("{", e[1], ",", e[2], ",", e[3], ",{", table.concat(e[4], ","), "}},\n")
    else
        o:write("{", e[1], ",", e[2], ",", e[3], "},\n")
    end
end
o:write("} }\n")
o:close()
print(string.format("captured %d APU writes over %d frames (%.1f s) -> %s", #cap, FRAMES, FRAMES / 60.0988, OUT))
