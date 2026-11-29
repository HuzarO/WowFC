-- music_config.lua
-- How tools/gen_music.lua makes each game play its songs: after `quiet`
-- frames with no input (the sound engine running, nothing playing), the song
-- request value is written to the game's RAM, then the song is recorded.
--   script(frame) -> keys held while getting there (e.g. into a level)
--   silence = { addr, value }: request that stops the current music first
--   songs = { { addr = RAM address, value = request value, name = label,
--               jingle = true for songs that do not loop }, ... }
--   everyFrame(mem): RAM pokes before every frame (e.g. freeze a timer)
--   maxSeconds: longest recording per song (must cover the loop twice)

return {
    ["Super Mario Bros. (World).nes"] = {
        -- AreaMusicQueue $FB / EventMusicQueue $FC (SMB1 disassembly).
        -- The title screen keeps the APU off, so the songs are played in
        -- World 1-1 with Mario standing still (no enemy reaches him there).
        script = function(f) return { START = f >= 120 and f < 126 } end,
        quiet = 400,
        silence = { addr = 0xFC, value = 0x80 },
        -- keep the level timer at 400 so "hurry up" never changes the music
        everyFrame = function(mem) mem[0x07F8], mem[0x07F9], mem[0x07FA] = 4, 0, 0 end,
        maxSeconds = 240,
        songs = {
            { addr = 0xFB, value = 0x01, name = "Overworld" },
            { addr = 0xFB, value = 0x02, name = "Underwater" },
            { addr = 0xFB, value = 0x04, name = "Underground" },
            { addr = 0xFB, value = 0x08, name = "Castle" },
            { addr = 0xFB, value = 0x10, name = "Cloud" },
            { addr = 0xFB, value = 0x20, name = "Pipe intro" },
            { addr = 0xFB, value = 0x40, name = "Starman" },
            { addr = 0xFC, value = 0x01, name = "Death", jingle = true },
            { addr = 0xFC, value = 0x02, name = "Game over", jingle = true },
            { addr = 0xFC, value = 0x04, name = "Victory" },
            { addr = 0xFC, value = 0x08, name = "Castle clear", jingle = true },
            { addr = 0xFC, value = 0x20, name = "Level clear", jingle = true },
            { addr = 0xFC, value = 0x40, name = "Hurry up" },
        },
    },
}
