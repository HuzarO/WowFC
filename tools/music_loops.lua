-- music_loops.lua
-- Games whose songs are captured from play instead of being started on
-- purpose (tools/gen_music.lua, "loops"): the game runs with this script,
-- every 150 frames the sound engine is snapshotted and then run alone
-- until the song it is playing repeats; each different loop becomes a
-- track (the tracker joins it at the loop point). This also catches songs
-- the game plays in a particular state (e.g. transposed per level).
--   frames: how long the scripted play runs; script(frame) -> keys held
--   captures = { {from, frames, every, script, fullSeconds}, ... }: several
--     whole-game recordings (see full)
--   full = true: record the whole game (not the sound engine alone), from
--     every `every` frames of the script, with no input afterwards, for at
--     most fullSeconds - for games whose music is spread over several
--     routines (Sky Destroyer, Micro Machines)

-- Start, then play: walk right, jump and fire now and then, Start once more
-- for games with a menu after the title
local function explorer(f)
    return {
        START = (f >= 120 and f < 124) or (f >= 600 and f < 604),
        RIGHT = f > 900 and (f % 360) < 240,
        LEFT = f > 900 and (f % 360) >= 300,
        A = f > 900 and (f % 50) < 6,
        B = f > 900 and (f % 30) < 4,
    }
end

return {
    ["Tiny Toon Adventures (USA).nes"] = { frames = 7200, script = explorer },
    ["Adventure Island II (USA).nes"] = { frames = 7200, script = explorer },
    ["Sky Destroyer (Japan).nes"] = { frames = 7200, script = explorer, full = true, every = 300, fullSeconds = 120 },
    -- the title music loops slowly: record the untouched title screen long.
    -- (Races have no music, only engine sounds - checked from a Challenge
    -- race reached with A, Left, Start on SELECT GAME and A for the racer.)
    ["Micro Machines (USA) (Unl).nes"] = { captures = {
        { frames = 60, every = 60, script = function() return {} end, fullSeconds = 400 },
    } },
    ["BattleCity (World) (Ja) (Namcot Collection, Namco Museum Archives Vol 2).nes"] = { frames = 7200, script = explorer },
    ["Super Robin Hood (Asia) (En) (Unl).nes"] = { frames = 7200, script = explorer },
}
