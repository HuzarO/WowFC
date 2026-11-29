-- APU.lua
-- NES APU (2A03 audio) for WowFC.
--
-- WoW addons cannot synthesize audio; they can only play files
-- (PlaySoundFile) and stop them (StopSound, optional fade in ms). So:
--
--   * The register-level state of the four main channels is emulated:
--     length counters, envelopes, the triangle linear counter, pulse sweep
--     (pitch slides such as the SMB1 jump), duty cycle and the noise
--     period/mode. The frame sequencer is clocked once per NES frame
--     (4 quarter-frame + 2 half-frame clocks).
--   * Each channel ("voice") plays a pre-rendered sustained sample
--     (tools/gen_tones.py) chosen by waveform + pitch. A voice is restarted on
--     note-on ($4003/$4007/$400B/$400F writes), on pitch/duty change, and
--     shortly before the sample runs out; it is stopped with a short fade on
--     note-off (length counter, $4015, sweep mute, volume 0).
--   * Loudness. Many games (SMB1 included) shape every note in software by
--     rewriting the 4-bit volume each frame, so the pulse channels need real
--     per-frame volume. WoW has no per-sound volume for files, but each sound
--     channel has a volume CVar. In "cvar" mode pulse 1 plays on the SFX
--     channel and pulse 2 on Dialog, and their CVars follow the NES volume
--     every frame (WowFC.lua saves/restores the user's settings). The
--     triangle has no volume control on the NES and the noise channel is
--     mostly on/off, so both play on Master; hardware envelope decays are
--     approximated with StopSound's fade. In "fixed" mode everything plays
--     on Master and only the on/off timing and the decay fades are kept.
--
-- Interface used by FC.lua / WowFC.lua:
--   APU:new(nes), :reset(), :writeRegister(addr, value), :readStatus(),
--   :tick() (once per NES frame), :setEnabled(on), :isEnabled(),
--   :setVolumeMode("cvar"|"fixed"), :getVolumeMode(), :stopAll().

local band   = bit.band
local bor    = bit.bor
local rshift = bit.rshift
local lshift = bit.lshift
local floor  = math.floor
local log    = math.log

_G.APU = {}
APU.__index = APU

APU.CPU_CLOCK = 1789773

local LENGTH_TABLE = {
    [0] = 10, 254, 20, 2, 40, 4, 80, 6, 160, 8, 60, 10, 14, 12, 26, 14,
    12, 16, 24, 18, 48, 20, 96, 22, 192, 24, 72, 26, 16, 28, 32, 30,
}

-- WoW channel + volume CVar per voice in "cvar" mode
local VOICE_CHANNEL = {
    pulse1   = { channel = "SFX",    cvar = "Sound_SFXVolume" },
    pulse2   = { channel = "Dialog", cvar = "Sound_DialogVolume" },
    triangle = { channel = "Master" },
    noise    = { channel = "Master" },
}
APU.VOICE_CHANNEL = VOICE_CHANNEL

local STOP_FADE_MS = 8      -- fade on note-off / restart, avoids clicks

-- ============================================================================
-- SoundBackend: the only place that touches WoW audio APIs (replaceable in tests)
-- ============================================================================
local SoundBackend = {}

function SoundBackend.isAvailable()
    return type(_G.PlaySoundFile) == "function"
end

function SoundBackend.play(path, channel)
    local fn = _G.PlaySoundFile
    if type(fn) ~= "function" then return nil end
    local ok, willPlay, handle = pcall(fn, path, channel or "Master")
    if not ok or not willPlay then return nil end
    return handle
end

function SoundBackend.stop(handle, fadeMs)
    if handle == nil then return end
    local fn = _G.StopSound
    if type(fn) ~= "function" then return end
    pcall(fn, handle, fadeMs)
end

-- PlayMusic loops a file in the sound engine itself (gapless) on the Music
-- channel until StopMusic or another PlayMusic
function SoundBackend.playMusic(path)
    local fn = _G.PlayMusic
    if type(fn) ~= "function" then return false end
    return pcall(fn, path)
end

function SoundBackend.stopMusic()
    local fn = _G.StopMusic
    if type(fn) == "function" then pcall(fn) end
end

function SoundBackend.setVolume(cvar, value)
    local fn = _G.SetCVar
    if type(fn) ~= "function" then return end
    pcall(fn, cvar, value)
end

APU.SoundBackend = SoundBackend

APU.SoundBackend = SoundBackend

local function toneMap()
    local m = _G.WowFC_APU_TONEMAP
    return type(m) == "table" and m or nil
end

-- ============================================================================
-- channel state
-- ============================================================================
local function newPulse(isFirst)
    return {
        isFirst = isFirst,
        duty = 0, halt = false, constVol = false, volume = 0,
        envStart = false, envDivider = 0, envDecay = 0,
        sweepEnabled = false, sweepPeriod = 0, sweepNegate = false, sweepShift = 0,
        sweepReload = false, sweepDivider = 0,
        timer = 0, length = 0, enabled = false, noteOn = false,
    }
end

local function newTriangle()
    return {
        control = false, linearReload = 0, linearCounter = 0, linearReloadFlag = false,
        timer = 0, length = 0, enabled = false, noteOn = false,
    }
end

local function newNoise()
    return {
        halt = false, constVol = false, volume = 0,
        envStart = false, envDivider = 0, envDecay = 0,
        mode = 0, period = 0, length = 0, enabled = false, noteOn = false,
    }
end

local function newVoice(name)
    return { name = name, handle = nil, path = nil, startFrame = 0, vol = -1 }
end

function APU:new(nes)
    local apu = setmetatable({}, self)
    apu.nes = nes
    apu.enabled = true
    apu.volumeMode = "cvar"
    local map = toneMap()
    apu.available = SoundBackend.isAvailable() and map ~= nil and map.pulse ~= nil
    apu:reset()
    return apu
end

function APU:reset()
    if self.voices then self:stopAll() end
    self.pulse1 = newPulse(true)
    self.pulse2 = newPulse(false)
    self.triangle = newTriangle()
    self.noise = newNoise()
    self.dmc = { rate = 0, loop = false, addr = 0xC000, len = 1, pending = false,
        stopRequested = false, handle = nil, endFrame = 0 }
    self.frameMode5 = false
    self.frameCounter = 0
    self.voices = {
        pulse1 = newVoice("pulse1"), pulse2 = newVoice("pulse2"),
        triangle = newVoice("triangle"), noise = newVoice("noise"),
    }
    self.cvarVolume = {}
end

-- ============================================================================
-- registers
-- ============================================================================
local function writePulse(p, reg, v, enabledBit)
    if reg == 0 then
        p.duty = rshift(v, 6)
        p.halt = band(v, 0x20) ~= 0
        p.constVol = band(v, 0x10) ~= 0
        p.volume = band(v, 0x0F)
    elseif reg == 1 then
        p.sweepEnabled = band(v, 0x80) ~= 0
        p.sweepPeriod = band(rshift(v, 4), 7)
        p.sweepNegate = band(v, 0x08) ~= 0
        p.sweepShift = band(v, 7)
        p.sweepReload = true
    elseif reg == 2 then
        p.timer = bor(band(p.timer, 0x700), v)
    else
        p.timer = bor(band(p.timer, 0xFF), lshift(band(v, 7), 8))
        if p.enabled then p.length = LENGTH_TABLE[rshift(v, 3)] end
        p.envStart = true
        p.noteOn = true
    end
end

function APU:writeRegister(address, value)
    if type(address) ~= "number" or address < 0x4000 or address > 0x4017 then return end
    local v = band(tonumber(value) or 0, 0xFF)

    -- Offline capture (tools/apu_render.lua renders it sample-exact): every
    -- register write with its CPU cycle; a $4015 write that enables the DMC
    -- also carries the sample bytes as they are mapped at that moment.
    local cap = self.capture
    if cap then
        local cpu = self.nes and self.nes.cpu
        local e = { cpu and (cpu._cpuCycleBase + (cpu._batchCycles or 0)) or 0, address, v }
        if address == 0x4015 and band(v, 0x10) ~= 0 and cpu then
            local d, bytes, a = self.dmc, {}, self.dmc.addr
            for i = 1, d.len do
                bytes[i] = cpu:load(a)
                a = a + 1
                if a > 0xFFFF then a = 0x8000 end
            end
            e[4] = bytes
        end
        cap[#cap + 1] = e
    end

    if address <= 0x4003 then
        writePulse(self.pulse1, address - 0x4000, v)
    elseif address <= 0x4007 then
        writePulse(self.pulse2, address - 0x4004, v)
    elseif address == 0x4008 then
        local t = self.triangle
        t.control = band(v, 0x80) ~= 0
        t.linearReload = band(v, 0x7F)
    elseif address == 0x400A then
        local t = self.triangle
        t.timer = bor(band(t.timer, 0x700), v)
    elseif address == 0x400B then
        local t = self.triangle
        t.timer = bor(band(t.timer, 0xFF), lshift(band(v, 7), 8))
        if t.enabled then t.length = LENGTH_TABLE[rshift(v, 3)] end
        t.linearReloadFlag = true
        t.noteOn = true
    elseif address == 0x400C then
        local n = self.noise
        n.halt = band(v, 0x20) ~= 0
        n.constVol = band(v, 0x10) ~= 0
        n.volume = band(v, 0x0F)
    elseif address == 0x400E then
        local n = self.noise
        n.mode = band(rshift(v, 7), 1)
        n.period = band(v, 0x0F)
    elseif address == 0x400F then
        local n = self.noise
        if n.enabled then n.length = LENGTH_TABLE[rshift(v, 3)] end
        n.envStart = true
        n.noteOn = true
    elseif address == 0x4010 then
        local d = self.dmc
        d.rate = band(v, 0x0F)
        d.loop = band(v, 0x40) ~= 0
    elseif address == 0x4012 then
        self.dmc.addr = 0xC000 + v * 64
    elseif address == 0x4013 then
        self.dmc.len = v * 16 + 1
    elseif address == 0x4015 then
        local chans = { self.pulse1, self.pulse2, self.triangle, self.noise }
        for i = 1, 4 do
            local c = chans[i]
            c.enabled = band(v, lshift(1, i - 1)) ~= 0
            if not c.enabled then c.length = 0 end
        end
        -- DMC: bit 4 starts the sample if none is playing, clearing it stops it
        local d = self.dmc
        if band(v, 0x10) ~= 0 then
            if not self:_dmcActive() then d.pending = true end
        else
            d.pending = false
            d.stopRequested = true
        end
    elseif address == 0x4017 then
        self.frameMode5 = band(v, 0x80) ~= 0
    end
    -- $4009/$400D unused, $4010-$4013 DMC: ignored (no sample playback)
end

function APU:readStatus()
    local s = 0
    if self.pulse1.length > 0 then s = bor(s, 0x01) end
    if self.pulse2.length > 0 then s = bor(s, 0x02) end
    if self.triangle.length > 0 then s = bor(s, 0x04) end
    if self.noise.length > 0 then s = bor(s, 0x08) end
    if self:_dmcActive() then s = bor(s, 0x10) end
    return s
end

-- ============================================================================
-- DMC (delta-modulation samples: drums, voices, explosions)
-- WoW cannot synthesize audio, so every sample a game uses is pre-rendered by
-- tools/gen_dmc_samples.py and found by APU.dmcKey (rate, length and a hash
-- of the sample bytes, independent of the PRG bank). Samples not rendered yet
-- are logged to WowFCDB.dmcMissing so the tool can add them later.
-- ============================================================================
local DMC_RATE = { [0] = 428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54 }
local DMC_MISSING_MAX = 48

function APU.dmcKey(rate, bytes, len)
    local h = 0
    for i = 1, len do
        h = (h * 31 + bytes[i]) % 2147483647
    end
    return rate .. "_" .. len .. "_" .. h
end

function APU:_dmcActive()
    local d = self.dmc
    return d.pending or (d.handle ~= nil and self.frameCounter < d.endFrame)
end

function APU:_dmcStart()
    local d = self.dmc
    local cpu = self.nes and self.nes.cpu
    if not cpu then return end
    local bytes, addr = {}, d.addr
    for i = 1, d.len do
        bytes[i] = cpu:load(addr)
        addr = addr + 1
        if addr > 0xFFFF then addr = 0x8000 end
    end
    local key = APU.dmcKey(d.rate, bytes, d.len)
    local entry = _G.WowFC_DMC_MAP and _G.WowFC_DMC_MAP[key]
    if d.handle then SoundBackend.stop(d.handle, STOP_FADE_MS) end
    d.handle = nil
    local seconds = d.len * 8 * DMC_RATE[d.rate] / APU.CPU_CLOCK
    d.endFrame = self.frameCounter + math.max(1, floor(seconds * 60 + 0.5))
    if self._dmcMuted then
        d.handle = false     -- the pre-rendered music file plays this sample
    elseif entry then
        if self.available then d.handle = SoundBackend.play(entry.path, "Master") end
        if not d.handle then d.handle = false end   -- still "active" for $4015 reads
    else
        d.handle = false
        local db = _G.WowFCDB
        if type(db) == "table" then
            db.dmcMissing = db.dmcMissing or {}
            local n = 0
            for _ in pairs(db.dmcMissing) do n = n + 1 end
            if not db.dmcMissing[key] and n < DMC_MISSING_MAX then
                local hex = {}
                for i = 1, d.len do hex[i] = string.format("%02X", bytes[i]) end
                db.dmcMissing[key] = "dmc|" .. d.rate .. "|" .. (d.loop and 1 or 0) .. "|" .. table.concat(hex)
            end
        end
    end
end

function APU:_dmcTick()
    local d = self.dmc
    if d.stopRequested then
        d.stopRequested = false
        if d.handle then SoundBackend.stop(d.handle, STOP_FADE_MS) end
        d.handle = nil
    end
    if d.pending then
        d.pending = false
        self:_dmcStart()
    elseif d.handle ~= nil and self.frameCounter >= d.endFrame then
        if d.loop then
            self:_dmcStart()
        else
            d.handle = nil
        end
    end
end

-- ============================================================================
-- frame sequencer
-- ============================================================================
local function clockEnvelope(c)
    if c.envStart then
        c.envStart = false
        c.envDecay = 15
        c.envDivider = c.volume
    elseif c.envDivider == 0 then
        c.envDivider = c.volume
        if c.envDecay > 0 then
            c.envDecay = c.envDecay - 1
        elseif c.halt then
            c.envDecay = 15          -- loop flag shares the halt bit
        end
    else
        c.envDivider = c.envDivider - 1
    end
end

local function sweepTarget(p)
    local change = rshift(p.timer, p.sweepShift)
    if p.sweepNegate then
        return p.timer - change - (p.isFirst and 1 or 0)
    end
    return p.timer + change
end

local function sweepMuted(p)
    return p.timer < 8 or (not p.sweepNegate and sweepTarget(p) > 0x7FF)
end

local function clockSweep(p)
    if p.sweepDivider == 0 and p.sweepEnabled and p.sweepShift > 0 and not sweepMuted(p) then
        local t = sweepTarget(p)
        if t < 0 then t = 0 end
        p.timer = t
    end
    if p.sweepDivider == 0 or p.sweepReload then
        p.sweepDivider = p.sweepPeriod
        p.sweepReload = false
    else
        p.sweepDivider = p.sweepDivider - 1
    end
end

local function clockLength(c, halted)
    if not halted and c.length > 0 then c.length = c.length - 1 end
end

function APU:_quarterFrame()
    clockEnvelope(self.pulse1)
    clockEnvelope(self.pulse2)
    clockEnvelope(self.noise)
    local t = self.triangle
    if t.linearReloadFlag then
        t.linearCounter = t.linearReload
    elseif t.linearCounter > 0 then
        t.linearCounter = t.linearCounter - 1
    end
    if not t.control then t.linearReloadFlag = false end
end

function APU:_halfFrame()
    clockLength(self.pulse1, self.pulse1.halt)
    clockLength(self.pulse2, self.pulse2.halt)
    clockLength(self.triangle, self.triangle.control)
    clockLength(self.noise, self.noise.halt)
    clockSweep(self.pulse1)
    clockSweep(self.pulse2)
end

-- ============================================================================
-- voices
-- ============================================================================
local function freqToMidi(freq, range)
    local n = floor(69 + 12 * log(freq / 440) / log(2) + 0.5)
    if n < range.low then n = range.low elseif n > range.high then n = range.high end
    return n
end
APU.freqToMidi = freqToMidi

-- ms for a hardware envelope to decay from 15 to 0 (quarter frames at 240 Hz)
local function envelopeFadeMs(c)
    return floor(15 * (c.volume + 1) * 1000 / 240)
end

function APU:_setChannelVolume(cvar, vol)
    if self.cvarVolume[cvar] == vol then return end
    self.cvarVolume[cvar] = vol
    SoundBackend.setVolume(cvar, string.format("%.3f", vol / 15))
end

-- Drive one voice towards the desired state.
--   path   : sample to play (nil = silent)
--   vol    : 0..15 NES volume (pulse/noise), nil for the triangle
--   noteOn : the game (re)started the note this frame
--   fadeMs : for hardware-envelope notes without per-frame volume: decay time
function APU:_driveVoice(voice, path, vol, noteOn, fadeMs)
    local route = VOICE_CHANNEL[voice.name]
    local useCvar = self.volumeMode == "cvar" and route.cvar ~= nil
    local channel = useCvar and route.channel or "Master"
    local maxAge = self._maxAgeFrames

    local audible = path ~= nil and (vol == nil or vol > 0)

    if not audible then
        if voice.handle then
            -- volume 0 on a cvar voice: keep the sample, just silence the channel,
            -- so tremolo / software envelopes resume without a re-attack
            if useCvar and path ~= nil and path == voice.path
                and (self.frameCounter - voice.startFrame) < maxAge then
                self:_setChannelVolume(route.cvar, 0)
            else
                SoundBackend.stop(voice.handle, STOP_FADE_MS)
                voice.handle, voice.path = nil, nil
            end
        end
        return
    end

    if useCvar then self:_setChannelVolume(route.cvar, vol) end

    local age = self.frameCounter - voice.startFrame
    if voice.handle == nil or voice.path ~= path or noteOn or age >= maxAge then
        if voice.handle then SoundBackend.stop(voice.handle, STOP_FADE_MS) end
        voice.handle = SoundBackend.play(path, channel)
        voice.path = path
        voice.startFrame = self.frameCounter
        if voice.handle and fadeMs and not useCvar then
            SoundBackend.stop(voice.handle, fadeMs)
        end
    end
end

function APU:_pulseState(p, duties)
    if p.length == 0 or sweepMuted(p) then return nil, 0 end
    local vol = p.constVol and p.volume or p.envDecay
    local freq = APU.CPU_CLOCK / (16 * (p.timer + 1))
    local map = toneMap()
    local duty = p.duty == 3 and 1 or p.duty
    local path = map.pulse[duty] and map.pulse[duty][freqToMidi(freq, map.pulseRange)]
    return path, vol
end

-- ============================================================================
-- channel fingerprints (pre-rendered music, Core/Music.lua)
-- One number per channel per frame from the state that decides what the
-- channel sounds like: pitch, duty, volume and whether a note started. The
-- offline tool (tools/gen_music.lua) records the same numbers while it
-- renders a song, so the tracker can tell, frame by frame and channel by
-- channel, whether the game is playing that song.
-- ============================================================================
local HMOD = 2147483629
local NO_COVER = {}

local function pulseHash(p)
    if p.length == 0 or sweepMuted(p) then return 0 end
    local vol = p.constVol and p.volume or p.envDecay
    return 1 + p.timer + 2048 * (p.duty + 4 * (vol + 16 * (p.noteOn and 1 or 0)))
end

function APU:_channelHashes(h)
    h[1] = pulseHash(self.pulse1)
    h[2] = pulseHash(self.pulse2)
    local t = self.triangle
    h[3] = (t.length > 0 and t.linearCounter > 0) and (1 + t.timer + 2048 * (t.noteOn and 1 or 0)) or 0
    local n = self.noise
    local nv = n.constVol and n.volume or n.envDecay
    h[4] = (n.length > 0 and nv > 0) and (1 + n.period + 16 * (n.mode + 2 * (nv + 16 * (n.noteOn and 1 or 0)))) or 0
    local d = self.dmc
    h[5] = d.pending and (1 + ((d.addr * 4096 + d.len) * 16 + d.rate) % HMOD) or 0
    return h
end

function APU:tick()
    if not self.enabled then return end
    self.frameCounter = self.frameCounter + 1

    -- 4 quarter-frame and 2 half-frame clocks per NES frame
    self:_quarterFrame()
    self:_quarterFrame()
    self:_halfFrame()
    self:_quarterFrame()
    self:_quarterFrame()
    self:_halfFrame()

    -- fingerprints, then the music tracker decides which channels its
    -- pre-rendered file covers this frame (those are not synthesized)
    local h = self:_channelHashes(self.chHash or {})
    self.chHash = h
    local cover = NO_COVER
    if self.music then cover = self.music:update(h) or NO_COVER end
    self._cover = cover
    self._dmcMuted = cover[5]

    self:_dmcTick()

    if not self.available then
        self.pulse1.noteOn, self.pulse2.noteOn, self.triangle.noteOn, self.noise.noteOn = false, false, false, false
        return
    end
    local map = toneMap()
    if not self._maxAgeFrames then
        self._maxAgeFrames = math.max(6, floor((map.sampleSeconds or 0.6) * 60) - 3)
    end

    local cvar = self.volumeMode == "cvar"
    for i, name in ipairs({ "pulse1", "pulse2" }) do
        local p = self[name]
        local path, vol = self:_pulseState(p)
        if cover[i] then path, vol = nil, 0 end
        local fade = (not p.constVol and not p.halt) and envelopeFadeMs(p) or nil
        if not cvar and vol > 0 then vol = 15 end   -- fixed mode: on/off only
        self:_driveVoice(self.voices[name], path, vol, p.noteOn, fade)
        p.noteOn = false
    end

    local t = self.triangle
    local tpath
    if t.length > 0 and t.linearCounter > 0 and t.timer >= 2 then
        local freq = APU.CPU_CLOCK / (32 * (t.timer + 1))
        tpath = map.triangle[freqToMidi(freq, map.triangleRange)]
    end
    if cover[3] then tpath = nil end
    self:_driveVoice(self.voices.triangle, tpath, nil, t.noteOn)
    t.noteOn = false

    local n = self.noise
    local npath, nvol = nil, 0
    if n.length > 0 then
        nvol = n.constVol and n.volume or n.envDecay
        npath = map.noise[n.mode] and map.noise[n.mode][n.period]
    end
    if cover[4] then npath = nil end
    local nfade = (not n.constVol and not n.halt) and envelopeFadeMs(n) or nil
    if nvol > 0 then nvol = 15 end   -- Master channel: on/off + decay fade
    self:_driveVoice(self.voices.noise, npath, nvol, n.noteOn, nfade)
    n.noteOn = false
end

function APU:stopAll()
    if self.music then self.music:stop() end
    if not self.voices then return end
    for _, voice in pairs(self.voices) do
        if voice.handle then SoundBackend.stop(voice.handle, STOP_FADE_MS) end
        voice.handle, voice.path = nil, nil
    end
    if self.dmc then
        if self.dmc.handle then SoundBackend.stop(self.dmc.handle, STOP_FADE_MS) end
        self.dmc.handle = nil
    end
    self.cvarVolume = {}
end

function APU:setEnabled(on)
    local was = self.enabled
    self.enabled = on and true or false
    if was and not self.enabled then self:stopAll() end
end

function APU:isEnabled()
    return self.enabled
end

function APU:setVolumeMode(mode)
    if mode ~= "cvar" and mode ~= "fixed" then return false end
    if mode ~= self.volumeMode then
        self:stopAll()
        self.volumeMode = mode
    end
    return true
end

function APU:getVolumeMode()
    return self.volumeMode
end
