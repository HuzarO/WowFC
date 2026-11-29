-- Music.lua
-- Pre-rendered, lossless music for WowFC.
--
-- WoW addons can only play sound files, so the live APU is approximated with
-- pre-rendered tones (Core/APU.lua). Music can be exact: tools/gen_music.lua
-- makes the game play each of its songs offline, renders them with the
-- cycle-exact APU model (tools/apu_render.lua) to WAV, and records the
-- per-channel fingerprints (APU:_channelHashes) of every frame. This tracker
-- watches the live fingerprints:
--   * idle: when the last K frames match the opening (or the loop point) of
--     a recorded song, the matching WAV starts - its audio begins exactly
--     where those K frames end;
--   * tracking: every frame each channel is compared with the recording.
--     Channels that match are "covered" (the WAV plays them, the APU does
--     not synthesize them); channels that differ (a sound effect took over)
--     are synthesized as before. At the loop point the loop file starts.
--     When no channel has matched for a few frames (pause, song change,
--     reset) the file is stopped and everything is synthesized again.
--
-- Data (WowFC_ROM_<Title>\MusicData.lua):
--   WowFC_MUSIC[romFileName] = { tracks = { {
--       name, h = { flat fingerprints, 5 per frame },
--       file = path, seconds, startFrame = a,  -- file audio begins after frame a,
--                                              -- ends at the loop start
--       loopFile = path, loopSeconds, loopFrom = j, loopTo = i,  -- frames j..i-1 repeat
--       approx = true: they repeat within +-1 frame per note (fractional tempo)
--   }, ... } }

local K = 4              -- frames in a detection window
local MISS_LIMIT = 18    -- miss points before giving up: a frame where the game is
                         -- silent but the song is not counts 3 (pause: ~6 frames),
                         -- other mismatches 1 (an effect over the melody: ~18)
local NCH = 5
local HMOD = 2147483629
local FADE_MS = 30
local KEY_LIMIT = 10          -- frames of "same notes, other pitch" before giving up
local SUPPRESS_FRAMES = 36000 -- a song the game plays in another key stays off
                              -- until another song starts (at most 10 min)

_G.WowFC_Music = {}
local Music = _G.WowFC_Music
Music.__index = Music
Music.K = K

local function combine(x, v) return (x * 1000003 + v) % HMOD end

-- window key of frames (last - K + 1)..last of a flat fingerprint array,
-- leaving out channel `skip` (0 = none); nil when the window is mostly silent
local function windowKey(h, last, skip)
    local x, nonzero, changes = 7, 0, 0
    for f = last - K + 1, last do
        local base = (f - 1) * NCH
        for c = 1, NCH do
            if c ~= skip then
                local v = h[base + c]
                if v ~= 0 then nonzero = nonzero + 1 end
                if f > last - K + 1 and v ~= h[base + c - NCH] then changes = changes + 1 end
                x = combine(x, v)
            end
        end
    end
    -- a mostly silent or completely static window (a held state) also
    -- occurs outside the song: not a usable anchor
    if nonzero < 2 or changes == 0 then return nil end
    return x
end
Music.windowKey = windowKey

function Music.new(data, backend)
    local self = setmetatable({}, Music)
    self.backend = backend
    self.tracks = data.tracks or {}
    -- sig[skip][key] = anchor
    self.sig = {}
    for skip = 0, NCH do self.sig[skip] = {} end
    for ti, tr in ipairs(self.tracks) do
        local anchors = { { frame = tr.startFrame, file = tr.file } }
        if tr.loopFile and tr.loopFrom and tr.loopFrom - 1 >= K then
            anchors[2] = { frame = tr.loopFrom - 1, file = tr.loopFile }
        end
        for _, a in ipairs(anchors) do
            a.track = ti
            for skip = 0, NCH do
                local key = windowKey(tr.h, a.frame, skip)
                if key and not self.sig[skip][key] then self.sig[skip][key] = a end
            end
        end
    end
    self.ring = {}           -- last K live frames, flat
    for i = 1, K * NCH do self.ring[i] = 0 end
    self.cover = {}
    return self
end

-- Audio follows real time, not emulated frames: the next file (the loop)
-- starts when the current one ends by the clock, so loop seams stay tight
-- even when the game runs slightly slower or faster than 60.1 fps. The
-- frames only decide whether the game is still playing the song.
-- Loops: "clock" (default) starts the loop file again with PlaySoundFile when
-- the previous one has run out by the clock; "native" (/fc music loop native)
-- hands the loop file to PlayMusic, which loops it inside the sound engine
-- without a seam. The Music channel is then enabled while a game runs
-- (WowFC.lua) and held with a silent file between songs so WoW's own zone
-- music stays away.
Music.SILENCE = "Interface\\AddOns\\WowFC\\Sound\\silence.wav"
local function nativeLoops()
    local db = _G.WowFCDB
    return db and db.musicLoop == "native"
end
Music.nativeLoops = nativeLoops

local function now()
    return (_G.GetTime and _G.GetTime()) or os.clock()
end

function Music:_play(file, seconds, nextFile, nextSeconds)
    if self.handle then self.backend.stop(self.handle, FADE_MS) end
    self:_endNative()
    if nativeLoops() and nextFile and file == nextFile then
        -- starting right at the loop: the sound engine loops it
        self.handle = nil
        self.native = self.backend.playMusic and self.backend.playMusic(file)
        self.nextFile = nil
        return
    end
    self.handle = self.backend.play(file, "Master")
    self.due = now() + (seconds or 0)
    self.nextFile, self.nextSeconds = nextFile, nextSeconds
end

-- back to the silent hold (native loops) so zone music does not come back
function Music:_endNative()
    if self.native then
        self.native = false
        if self.backend.playMusic then self.backend.playMusic(Music.SILENCE) end
    end
end

-- start the queued loop file when the playing one has run out
function Music:_schedule()
    if self.handle and self.nextFile and now() >= self.due - 0.008 then
        if nativeLoops() and self.backend.playMusic then
            -- the main file has run out: the engine loops the loop file
            self.native = self.backend.playMusic(self.nextFile)
            self.handle, self.nextFile = nil, nil
            return
        end
        self.handle = self.backend.play(self.nextFile, "Master")
        self.due = self.due + self.nextSeconds
    end
end

function Music:stop()
    if self.handle then self.backend.stop(self.handle, FADE_MS) end
    self:_endNative()
    self.handle = nil
    self.nextFile = nil
    self.track = nil
    for c = 1, NCH do self.cover[c] = false end
end

-- live: this frame's fingerprints (5 numbers). Returns the cover flags.
function Music:update(live)
    self.clock = (self.clock or 0) + 1
    local ring = self.ring
    for i = 1, (K - 1) * NCH do ring[i] = ring[i + NCH] end
    local base = (K - 1) * NCH
    for c = 1, NCH do ring[base + c] = live[c] end

    local cover = self.cover
    local tr = self.track

    -- the opening (or loop point) of a song in the last K frames: start it,
    -- also while another song is tracked (the game changed songs) or while
    -- this one has gone off track (it was restarted)
    local a = self:_anchor()
    if a and tr then
        -- while the tracked song still matches, other anchors are just
        -- look-alike passages; only a song that has gone off can be replaced
        -- (by another song, or by its own opening)
        if self.miss == 0 or (tr == self.tracks[a.track] and a.frame ~= tr.startFrame) then a = nil end
    end
    if a and self:_start(a) then
        for c = 1, NCH do cover[c] = false end
        return cover
    end

    if tr then
        local f = self.frame + 1
        self.frame = f
        local h = tr.h
        local fb = (f - 1) * NCH
        local any = false
        local otherKey = false
        local approx = tr.approx
        for c = 1, NCH do
            local e, l = h[fb + c], live[c]
            local m = e == l
            -- songs whose loops repeat within +-1 frame per note
            if not m and approx then
                m = h[fb + c - NCH] == l or h[fb + c + NCH] == l
            end
            cover[c] = m
            if m and l ~= 0 then any = true end
            -- pulses / triangle: same note start, duty and volume, other
            -- pitch - the game plays this song in another key (e.g. Super
            -- Robin Hood transposes per level); the file would double it
            if c <= 3 and not m and e ~= 0 and l ~= 0 and (e - 1 - (e - 1) % 2048) == (l - 1 - (l - 1) % 2048) then
                otherKey = true
            end
        end
        self.keyOff = otherKey and (self.keyOff or 0) + 1 or math.max(0, (self.keyOff or 0) - 0.25)
        if self.keyOff >= KEY_LIMIT then
            self.suppress = self.suppress or {}
            self.suppress[tr] = self.clock + SUPPRESS_FRAMES
            self:stop()
            return cover
        end
        -- a frame where the song itself is silent matches without evidence
        local silent = true
        for c = 1, NCH do if h[fb + c] ~= 0 then silent = false; break end end
        if any or silent then
            self.miss = 0
        else
            -- the game went (nearly) silent: a pause or the end of the song.
            -- A triangle with period 0/1 is a common way to mute it.
            local active = 0
            for c = 1, NCH do
                local v = live[c]
                if v ~= 0 and not (c == 3 and (v - 1) % 2048 < 2) then active = active + 1 end
            end
            self.miss = self.miss + (active <= 1 and 3 or 1)
        end
        if self.miss >= MISS_LIMIT then
            -- lost: not restarted for half a second (no start/stop flapping)
            self.cool = self.cool or {}
            self.cool[tr] = self.clock + 30
            self:stop()
            return cover
        end
        self:_schedule()
        -- frames: at the end of the recording the loop repeats
        local last = (tr.loopTo or (#h / NCH + 1)) - 1
        if f >= last then
            if tr.loopFile then
                self.frame = tr.loopFrom - 1
            else
                -- the song (a jingle) is over; its file ends by itself
                self.handle = nil
                self.track = nil
                for c = 1, NCH do cover[c] = false end
            end
        end
        return cover
    end

    for c = 1, NCH do cover[c] = false end
    return cover
end

-- the anchor (song opening or loop point) the last K frames match, if any
function Music:_anchor()
    local ring, sig = self.ring, self.sig
    for skip = 0, NCH do
        local key = windowKey(ring, K, skip)
        local a = key and sig[skip][key]
        if a then return a end
    end
    return nil
end

function Music:_start(a)
    local tr = self.tracks[a.track]
    if self.suppress and (self.suppress[tr] or 0) > self.clock then return false end
    if self.cool and (self.cool[tr] or 0) > self.clock then return false end
    -- a new song lifts the "other key" block of the others
    if self.suppress then
        for t in pairs(self.suppress) do if t ~= tr then self.suppress[t] = nil end end
    end
    self.keyOff = 0
    self.track = tr
    self.frame = a.frame
    self.miss = 0
    if a.file == tr.loopFile then
        self:_play(tr.loopFile, tr.loopSeconds, tr.loopFile, tr.loopSeconds)
    else
        self:_play(tr.file, tr.seconds, tr.loopFile, tr.loopSeconds)
    end
    return true
end

-- Attach the music of a ROM (if its MusicData was loaded) to an APU.
function Music.attach(apu, romName)
    if apu.music then apu.music:stop() end
    apu.music = nil
    local all = _G.WowFC_MUSIC
    local data = all and all[romName]
    if data and data.tracks and #data.tracks > 0 and _G.APU and _G.APU.SoundBackend then
        apu.music = Music.new(data, _G.APU.SoundBackend)
    end
    return apu.music
end

return Music
