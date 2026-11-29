-- apu_render.lua
-- Cycle-exact NES (2A03, NTSC) APU renderer: turns a log of APU register
-- writes (each with its CPU cycle) into 44.1 kHz 16-bit PCM.
--
-- WoW addons cannot synthesize audio, so the addon plays pre-rendered files;
-- this is the reference that produces them (and a way to hear how a game
-- should sound). Behaviour follows the NESdev wiki APU pages:
--   * pulse x2: 11-bit timer clocked every APU cycle (2 CPU cycles), 8-step
--     duty sequencer, envelope, sweep (pulse 1 one's complement negate),
--     length counter, muting when timer < 8 or sweep target > $7FF;
--   * triangle: timer clocked every CPU cycle, 32-step sequencer gated by
--     the linear and length counters (frozen output when halted);
--   * noise: 15-bit LFSR, mode bit 6/bit 1 feedback, NTSC period table;
--   * DMC: delta modulation from the logged sample bytes, $4011 direct load
--     (PCM drums / voices), loop flag;
--   * frame counter: 4-step / 5-step sequence at the NTSC cycle positions,
--     $4017 write reset with immediate clock in 5-step mode;
--   * mixer: the non-linear 2A03 formulas (NESdev "APU Mixer"), then the
--     NES output filters (high-pass 90 Hz, high-pass 440 Hz, low-pass 14 kHz);
--   * resampling: the mix is averaged over every CPU cycle into 4x 44.1 kHz,
--     then a windowed-sinc low-pass (20 kHz) decimates to 44.1 kHz.
--
-- Log format (Lua file): return { endCycle = N, events = { {cycle, addr, value [, dmcBytes]}, ... } }
-- usage: luajit tools/apu_render.lua <log.lua> <out.wav> [startCycle] [endCycle]
--        or require/dofile and call APURender.render(events, endCycle) -> samples

local bit = require("bit")
local band, bor, bxor, rshift, lshift = bit.band, bit.bor, bit.bxor, bit.rshift, bit.lshift
local floor, sin, cos, pi, exp = math.floor, math.sin, math.cos, math.pi, math.exp

local CPU_HZ = 1789773
local OUT_HZ = 44100
local OS = 4                                  -- oversampling before the FIR decimator
local SUB_HZ = OUT_HZ * OS

local LENGTH = { [0] = 10, 254, 20, 2, 40, 4, 80, 6, 160, 8, 60, 10, 14, 12, 26, 14,
    12, 16, 24, 18, 48, 20, 96, 22, 192, 24, 72, 26, 16, 28, 32, 30 }
local DUTY = {
    [0] = { [0] = 0, 1, 0, 0, 0, 0, 0, 0 },
    [1] = { [0] = 0, 1, 1, 0, 0, 0, 0, 0 },
    [2] = { [0] = 0, 1, 1, 1, 1, 0, 0, 0 },
    [3] = { [0] = 1, 0, 0, 1, 1, 1, 1, 1 },
}
local TRI = {}
for i = 0, 15 do TRI[i] = 15 - i; TRI[16 + i] = i end
local NOISE_PERIOD = { [0] = 4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068 }
local DMC_PERIOD = { [0] = 428, 380, 340, 320, 286, 254, 226, 214, 190, 160, 142, 128, 106, 84, 72, 54 }
-- frame counter step positions in CPU cycles after a reset (NESdev "APU Frame Counter")
local STEP4 = { 7457, 14913, 22371, 29829 }
local STEP5 = { 7457, 14913, 22371, 29829, 37281 }

-- non-linear mixer lookup tables
local PULSE_TABLE, TND_TABLE = {}, {}
for n = 0, 30 do PULSE_TABLE[n] = n == 0 and 0 or 95.52 / (8128.0 / n + 100) end
for n = 0, 202 do TND_TABLE[n] = n == 0 and 0 or 163.67 / (24329.0 / n + 100) end

local function newPulse(neg1)
    return { duty = 0, step = 0, timer = 0, period = 0, len = 0, halt = false, constVol = false, vol = 0,
        envStart = false, envDiv = 0, envDecay = 0, swEn = false, swPer = 0, swNeg = false, swShift = 0,
        swReload = false, swDiv = 0, ones = neg1, enabled = false }
end

local function sweepTarget(p)
    local c = rshift(p.period, p.swShift)
    if p.swNeg then return p.period - c - (p.ones and 1 or 0) end
    return p.period + c
end

local function envOut(c)
    return c.constVol and c.vol or c.envDecay
end

local function clockEnv(c)
    if c.envStart then
        c.envStart = false; c.envDecay = 15; c.envDiv = c.vol
    elseif c.envDiv == 0 then
        c.envDiv = c.vol
        if c.envDecay > 0 then c.envDecay = c.envDecay - 1 elseif c.halt then c.envDecay = 15 end
    else
        c.envDiv = c.envDiv - 1
    end
end

local function clockSweep(p)
    local t = sweepTarget(p)
    if p.swDiv == 0 and p.swEn and p.swShift > 0 and p.period >= 8 and t <= 0x7FF then
        p.period = t
    end
    if p.swDiv == 0 or p.swReload then
        p.swDiv = p.swPer; p.swReload = false
    else
        p.swDiv = p.swDiv - 1
    end
end

local APURender = {}

-- events: sorted by cycle. Returns a table of float samples (-1..1) at 44.1 kHz.
function APURender.render(events, endCycle, startCycle)
    startCycle = startCycle or 0
    local p1, p2 = newPulse(true), newPulse(false)
    local tri = { timer = 0, period = 0, step = 0, len = 0, halt = false, linear = 0, linReload = 0,
        linFlag = false, enabled = false }
    local noise = { timer = 0, period = 4, mode = false, lfsr = 1, len = 0, halt = false, constVol = false,
        vol = 0, envStart = false, envDiv = 0, envDecay = 0, enabled = false }
    local dmc = { rate = 428, timer = 428, loop = false, level = 0, addr = 0, len = 1, bytes = nil, pos = 0,
        remaining = 0, buffer = nil, shift = 0, bits = 0, silent = true, enabled = false }
    local fcMode, fcCycle = 0, 0

    local function quarter()
        clockEnv(p1); clockEnv(p2); clockEnv(noise)
        if tri.linFlag then tri.linear = tri.linReload elseif tri.linear > 0 then tri.linear = tri.linear - 1 end
        if not tri.halt then tri.linFlag = false end
    end
    local function half()
        if p1.len > 0 and not p1.halt then p1.len = p1.len - 1 end
        if p2.len > 0 and not p2.halt then p2.len = p2.len - 1 end
        if tri.len > 0 and not tri.halt then tri.len = tri.len - 1 end
        if noise.len > 0 and not noise.halt then noise.len = noise.len - 1 end
        clockSweep(p1); clockSweep(p2)
    end

    local function dmcRestart()
        dmc.pos = 1; dmc.remaining = dmc.len
    end

    local function write(addr, v, bytes)
        if addr <= 0x4007 then
            local p = addr < 0x4004 and p1 or p2
            local r = addr % 4
            if r == 0 then
                p.duty = rshift(v, 6); p.halt = band(v, 0x20) ~= 0; p.constVol = band(v, 0x10) ~= 0; p.vol = band(v, 15)
            elseif r == 1 then
                p.swEn = band(v, 0x80) ~= 0; p.swPer = band(rshift(v, 4), 7); p.swNeg = band(v, 8) ~= 0
                p.swShift = band(v, 7); p.swReload = true
            elseif r == 2 then
                p.period = bor(band(p.period, 0x700), v)
            else
                p.period = bor(band(p.period, 0xFF), lshift(band(v, 7), 8))
                if p.enabled then p.len = LENGTH[rshift(v, 3)] end
                p.step = 0; p.envStart = true
            end
        elseif addr == 0x4008 then
            tri.halt = band(v, 0x80) ~= 0; tri.linReload = band(v, 0x7F)
        elseif addr == 0x400A then
            tri.period = bor(band(tri.period, 0x700), v)
        elseif addr == 0x400B then
            tri.period = bor(band(tri.period, 0xFF), lshift(band(v, 7), 8))
            if tri.enabled then tri.len = LENGTH[rshift(v, 3)] end
            tri.linFlag = true
        elseif addr == 0x400C then
            noise.halt = band(v, 0x20) ~= 0; noise.constVol = band(v, 0x10) ~= 0; noise.vol = band(v, 15)
        elseif addr == 0x400E then
            noise.mode = band(v, 0x80) ~= 0; noise.period = NOISE_PERIOD[band(v, 15)]
        elseif addr == 0x400F then
            if noise.enabled then noise.len = LENGTH[rshift(v, 3)] end
            noise.envStart = true
        elseif addr == 0x4010 then
            dmc.loop = band(v, 0x40) ~= 0; dmc.rate = DMC_PERIOD[band(v, 15)]
        elseif addr == 0x4011 then
            dmc.level = band(v, 0x7F)
        elseif addr == 0x4012 then
            dmc.addr = 0xC000 + v * 64
        elseif addr == 0x4013 then
            dmc.len = v * 16 + 1
        elseif addr == 0x4015 then
            p1.enabled = band(v, 1) ~= 0; if not p1.enabled then p1.len = 0 end
            p2.enabled = band(v, 2) ~= 0; if not p2.enabled then p2.len = 0 end
            tri.enabled = band(v, 4) ~= 0; if not tri.enabled then tri.len = 0 end
            noise.enabled = band(v, 8) ~= 0; if not noise.enabled then noise.len = 0 end
            if band(v, 0x10) ~= 0 then
                if dmc.remaining == 0 then
                    if bytes then dmc.bytes = bytes end
                    dmcRestart()
                end
            else
                dmc.remaining = 0
            end
        elseif addr == 0x4017 then
            fcMode = band(v, 0x80) ~= 0 and 1 or 0
            fcCycle = 0
            if fcMode == 1 then quarter(); half() end
        end
    end

    -- output filters (one-pole), at the oversampled rate
    local function hpCoef(fc) local rc = 1 / (2 * pi * fc); local dt = 1 / SUB_HZ; return rc / (rc + dt) end
    local function lpCoef(fc) local rc = 1 / (2 * pi * fc); local dt = 1 / SUB_HZ; return dt / (rc + dt) end
    local hp90, hp440, lp14k = hpCoef(90), hpCoef(440), lpCoef(14000)
    local hp1x, hp1y, hp2x, hp2y, lpy = 0, 0, 0, 0, 0

    -- FIR decimator (windowed sinc, cutoff 20 kHz at SUB_HZ)
    local TAPS = 96
    local fir = {}
    local fc = 20000 / SUB_HZ
    local sum = 0
    for i = 0, TAPS - 1 do
        local m = i - (TAPS - 1) / 2
        local s = m == 0 and 2 * fc or sin(2 * pi * fc * m) / (pi * m)
        local w = 0.42 - 0.5 * cos(2 * pi * i / (TAPS - 1)) + 0.08 * cos(4 * pi * i / (TAPS - 1))
        fir[i] = s * w; sum = sum + fir[i]
    end
    for i = 0, TAPS - 1 do fir[i] = fir[i] / sum end
    local hist, hpos = {}, 0
    for i = 0, TAPS - 1 do hist[i] = 0 end

    local out, nOut = {}, 0
    local cyclesPerSub = CPU_HZ / SUB_HZ
    local nextSub = cyclesPerSub
    local acc, accN = 0, 0
    local subCount = 0
    local ev = 1
    local nEv = #events
    -- skip events before start? they still set state: apply them instantly
    while ev <= nEv and events[ev][1] < startCycle do
        local e = events[ev]; write(e[2], e[3], e[4]); ev = ev + 1
    end
    local apuOdd = false
    for cyc = startCycle, endCycle - 1 do
        while ev <= nEv and events[ev][1] <= cyc do
            local e = events[ev]; write(e[2], e[3], e[4]); ev = ev + 1
        end
        -- frame counter
        fcCycle = fcCycle + 1
        if fcMode == 0 then
            if fcCycle == STEP4[1] or fcCycle == STEP4[3] then quarter()
            elseif fcCycle == STEP4[2] then quarter(); half()
            elseif fcCycle == STEP4[4] then quarter(); half(); fcCycle = 0 end
        else
            if fcCycle == STEP5[1] or fcCycle == STEP5[3] then quarter()
            elseif fcCycle == STEP5[2] then quarter(); half()
            elseif fcCycle == STEP5[5] then quarter(); half(); fcCycle = 0 end
        end
        -- pulses: timers clock every other CPU cycle
        apuOdd = not apuOdd
        if apuOdd then
            if p1.timer == 0 then p1.timer = p1.period; p1.step = band(p1.step + 7, 7) else p1.timer = p1.timer - 1 end
            if p2.timer == 0 then p2.timer = p2.period; p2.step = band(p2.step + 7, 7) else p2.timer = p2.timer - 1 end
            if noise.timer == 0 then
                noise.timer = noise.period / 2 - 1
                local fb = bxor(band(noise.lfsr, 1), band(rshift(noise.lfsr, noise.mode and 6 or 1), 1))
                noise.lfsr = bor(rshift(noise.lfsr, 1), lshift(fb, 14))
            else
                noise.timer = noise.timer - 1
            end
        end
        -- triangle: every CPU cycle
        if tri.timer == 0 then
            tri.timer = tri.period
            if tri.len > 0 and tri.linear > 0 then tri.step = band(tri.step + 1, 31) end
        else
            tri.timer = tri.timer - 1
        end
        -- DMC: every CPU cycle
        dmc.timer = dmc.timer - 1
        if dmc.timer <= 0 then
            dmc.timer = dmc.rate
            if dmc.bits == 0 then
                dmc.bits = 8
                if dmc.buffer then dmc.silent = false; dmc.shift = dmc.buffer; dmc.buffer = nil else dmc.silent = true end
            end
            if not dmc.silent then
                if band(dmc.shift, 1) == 1 then
                    if dmc.level <= 125 then dmc.level = dmc.level + 2 end
                elseif dmc.level >= 2 then
                    dmc.level = dmc.level - 2
                end
                dmc.shift = rshift(dmc.shift, 1)
            end
            dmc.bits = dmc.bits - 1
        end
        if dmc.buffer == nil and dmc.remaining > 0 and dmc.bytes then
            dmc.buffer = dmc.bytes[dmc.pos] or 0
            dmc.pos = dmc.pos + 1
            dmc.remaining = dmc.remaining - 1
            if dmc.remaining == 0 and dmc.loop then dmcRestart() end
        end

        -- channel outputs
        local o1, o2 = 0, 0
        if p1.len > 0 and p1.period >= 8 and sweepTarget(p1) <= 0x7FF and DUTY[p1.duty][p1.step] == 1 then o1 = envOut(p1) end
        if p2.len > 0 and p2.period >= 8 and sweepTarget(p2) <= 0x7FF and DUTY[p2.duty][p2.step] == 1 then o2 = envOut(p2) end
        local t = TRI[tri.step]
        if tri.period < 2 then t = 7.5 end      -- ultrasonic: averages out on the real console
        local n = 0
        if noise.len > 0 and band(noise.lfsr, 1) == 0 then n = envOut(noise) end
        local tnd = 3 * t + 2 * n + dmc.level
        local ti = floor(tnd)
        local tv = TND_TABLE[ti] + (TND_TABLE[ti + 1 <= 202 and ti + 1 or 202] - TND_TABLE[ti]) * (tnd - ti)
        acc = acc + PULSE_TABLE[o1 + o2] + tv
        accN = accN + 1

        if cyc - startCycle + 1 >= nextSub then
            nextSub = nextSub + cyclesPerSub
            local x = acc / accN
            acc, accN = 0, 0
            -- NES output filters
            local y1 = hp90 * (hp1y + x - hp1x); hp1x, hp1y = x, y1
            local y2 = hp440 * (hp2y + y1 - hp2x); hp2x, hp2y = y1, y2
            lpy = lpy + lp14k * (y2 - lpy)
            hist[hpos] = lpy
            hpos = (hpos + 1) % TAPS
            subCount = subCount + 1
            if subCount == OS then
                subCount = 0
                local s = 0
                for i = 0, TAPS - 1 do s = s + fir[i] * hist[(hpos + i) % TAPS] end
                nOut = nOut + 1
                out[nOut] = s
            end
        end
    end
    return out
end

function APURender.writeWav(path, samples, gain)
    gain = gain or 1.6
    local f = assert(io.open(path, "wb"))
    local n = #samples
    local function u32(x) return string.char(x % 256, floor(x / 256) % 256, floor(x / 65536) % 256, floor(x / 16777216) % 256) end
    local function u16(x) return string.char(x % 256, floor(x / 256) % 256) end
    f:write("RIFF", u32(36 + n * 2), "WAVE", "fmt ", u32(16), u16(1), u16(1), u32(OUT_HZ), u32(OUT_HZ * 2), u16(2), u16(16),
        "data", u32(n * 2))
    local parts, k = {}, 0
    for i = 1, n do
        local v = floor(samples[i] * gain * 32767 + 0.5)
        if v > 32767 then v = 32767 elseif v < -32768 then v = -32768 end
        if v < 0 then v = v + 65536 end
        k = k + 1
        parts[k] = string.char(v % 256, floor(v / 256))
        if k == 4096 then f:write(table.concat(parts)); parts, k = {}, 0 end
    end
    f:write(table.concat(parts, "", 1, k))
    f:close()
end

APURender.CPU_HZ = CPU_HZ
APURender.OUT_HZ = OUT_HZ

if arg and arg[0] and arg[0]:match("apu_render%.lua$") and arg[1] then
    local log = dofile(arg[1])
    local s = APURender.render(log.events, tonumber(arg[4]) or log.endCycle, tonumber(arg[3]) or 0)
    APURender.writeWav(arg[2], s)
    print(string.format("wrote %s: %d samples (%.1f s)", arg[2], #s, #s / OUT_HZ))
end

return APURender
