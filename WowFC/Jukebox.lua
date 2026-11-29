-- Jukebox.lua
-- Plays the pre-rendered music of any game (WowFC_ROM_<Title>\MusicData.lua,
-- made by tools/gen_music.lua) without running the game: /fc jukebox or the
-- "Jukebox" button of the game list.
--
-- A song with a loop plays its opening file, then its loop file again and
-- again (or once, with "Loop" off). Files start on the clock (OnUpdate +
-- GetTime) like the in-game tracker does. WoW's own zone music is switched
-- off while a song plays and restored afterwards (also after a crash, from
-- WowFCDB.jukeboxMusic at the next login).

local L = _G.WowFC_Locale or {}

local Jukebox = {}
_G.WowFC_Jukebox = Jukebox

local FADE_MS = 300

local function fmtTime(s)
    s = math.floor((s or 0) + 0.5)
    return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

local function romTitle(rom)
    local t = _G.WowFC_ROM_TITLES and _G.WowFC_ROM_TITLES[rom]
    return t or (rom:gsub("%.nes$", ""))
end

-- every game, sorted by title
local function gameList()
    local list = {}
    for rom in pairs(_G.WowFC_ROM_INDEX or {}) do list[#list + 1] = rom end
    table.sort(list, function(a, b) return romTitle(a):lower() < romTitle(b):lower() end)
    return list
end

-- the music of a game (loads its addon on first use)
local function musicOf(rom)
    local all = _G.WowFC_MUSIC
    if not (all and all[rom]) then
        local lod = _G.WowFC_ROM_INDEX and _G.WowFC_ROM_INDEX[rom]
        local load = (C_AddOns and C_AddOns.LoadAddOn) or _G.LoadAddOn
        if lod and load then pcall(load, lod) end
        all = _G.WowFC_MUSIC
    end
    return all and all[rom]
end

-- ============================================================================
-- player
-- ============================================================================
function Jukebox:_muteZoneMusic(on)
    if not (GetCVar and SetCVar) then return end
    WowFCDB = WowFCDB or {}
    if on then
        if WowFCDB.jukeboxMusic == nil then
            WowFCDB.jukeboxMusic = GetCVar("Sound_EnableMusic") or "1"
            pcall(SetCVar, "Sound_EnableMusic", "0")
        end
    elseif WowFCDB.jukeboxMusic ~= nil then
        pcall(SetCVar, "Sound_EnableMusic", WowFCDB.jukeboxMusic)
        WowFCDB.jukeboxMusic = nil
    end
end

-- a crash or /reload while a song played: give WoW its music back
function Jukebox.RestoreAfterCrash()
    if WowFCDB and WowFCDB.jukeboxMusic ~= nil then Jukebox:_muteZoneMusic(false) end
end

local function play(path)
    local ok, willPlay, handle = pcall(PlaySoundFile, path, "Master")
    if ok and willPlay then return handle end
    return nil
end

function Jukebox:Stop()
    if self.handle then pcall(StopSound, self.handle, FADE_MS) end
    self.handle, self.track, self.nextFile = nil, nil, nil
    self:_muteZoneMusic(false)
    if self.frame then self.frame:UpdateNowPlaying() end
end

function Jukebox:Play(rom, index)
    local data = musicOf(rom)
    local tr = data and data.tracks and data.tracks[index]
    if not tr then return end
    if self.handle then pcall(StopSound, self.handle, 50) end
    -- a game in the emulator and the jukebox would play over each other
    local wowfc = _G.WowFC
    if wowfc and wowfc.PauseGame and wowfc.IsGameRunning and wowfc:IsGameRunning() then wowfc:PauseGame() end
    self:_muteZoneMusic(true)
    self.rom, self.index, self.track = rom, index, tr
    self.handle = play(tr.file)
    self.due = GetTime() + (tr.seconds or tr.loopSeconds or 0)
    -- a song that starts right at its loop (file == loopFile) goes on with it
    self.nextFile = tr.loopFile
    self.passes = 0
    if not self.handle then
        print("|cffff8800WowFC|r: cannot play " .. tostring(tr.file) .. " (new files need a full WoW restart)")
    end
    if self.frame then self.frame:UpdateNowPlaying() end
end

-- clock: start the loop file when the playing one has run out
function Jukebox:_tick()
    if not self.track then return end
    if GetTime() < self.due - 0.008 then return end
    local tr = self.track
    local loop = not (WowFCDB and WowFCDB.jukeboxNoLoop)
    if self.nextFile and (loop or self.passes < 1) then
        self.handle = play(self.nextFile)
        self.due = self.due + (tr.loopSeconds or 0)
        self.passes = self.passes + 1
    else
        -- finished (a jingle, or the one loop pass with "Loop" off)
        self.handle, self.track, self.nextFile = nil, nil, nil
        self:_muteZoneMusic(false)
        if self.frame then self.frame:UpdateNowPlaying() end
    end
end

-- ============================================================================
-- window
-- ============================================================================
function Jukebox:Toggle()
    if self.frame and self.frame:IsShown() then self.frame:Hide() else self:Show() end
end

function Jukebox:Show()
    if self.frame then
        self.frame:Show()
        return
    end
    local GAME_W, TRACK_W, ROW_H = 170, 320, 20
    local f = CreateFrame("Frame", "WowFCJukebox", UIParent, "BasicFrameTemplateWithInset")
    self.frame = f
    f:SetSize(GAME_W + TRACK_W + 70, 440)
    f:SetPoint("CENTER")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetFrameStrata("DIALOG")
    f.TitleBg:SetHeight(30)
    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.title:SetPoint("TOP", f.TitleBg, "TOP", 0, -8)
    f.title:SetText(L["TITLE_JUKEBOX"] or "WowFC Jukebox")

    -- clock for the loop files, also while the window is closed
    local driver = CreateFrame("Frame", nil, UIParent)
    driver:SetScript("OnUpdate", function() Jukebox:_tick() end)

    local function scrollList(x, w)
        local scroll = CreateFrame("ScrollFrame", nil, f, "UIPanelScrollFrameTemplate")
        scroll:SetPoint("TOPLEFT", f, "TOPLEFT", x, -36)
        scroll:SetSize(w, 330)
        local content = CreateFrame("Frame", nil, scroll)
        content:SetSize(w, 1)
        scroll:SetScrollChild(content)
        return content
    end
    local games = scrollList(12, GAME_W)
    local tracks = scrollList(12 + GAME_W + 28, TRACK_W)
    local gameButtons, trackButtons = {}, {}

    local function rowButton(pool, parent, i, w)
        local b = pool[i]
        if not b then
            b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
            b:SetSize(w, ROW_H)
            local fs = b:GetFontString()
            if fs then
                fs:SetFont(fs:GetFont(), 10, "")
                fs:SetWidth(w - 10)
                fs:SetWordWrap(false)
                fs:SetJustifyH("LEFT")
            end
            pool[i] = b
        end
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, -(i - 1) * (ROW_H + 2))
        b:Show()
        return b
    end

    function f:ShowTracks(rom)
        f.rom = rom
        local data = musicOf(rom)
        local list = data and data.tracks or {}
        for i = #list + 1, #trackButtons do trackButtons[i]:Hide() end
        for i, tr in ipairs(list) do
            local b = rowButton(trackButtons, tracks, i, TRACK_W)
            local len
            if tr.loopFile and tr.file ~= tr.loopFile then
                len = fmtTime(tr.seconds) .. " + loop " .. fmtTime(tr.loopSeconds)
            elseif tr.loopFile then
                len = "loop " .. fmtTime(tr.loopSeconds)
            else
                len = fmtTime(tr.seconds)
            end
            b:SetText(string.format("%2d.  %s   |cffaaaaaa%s|r", i, tr.name or "", len))
            b:SetScript("OnClick", function() Jukebox:Play(rom, i) end)
        end
        tracks:SetHeight(math.max(1, #list * (ROW_H + 2)))
        f.empty:SetShown(#list == 0)
    end

    function f:Refresh()
        local list = gameList()
        for i = #list + 1, #gameButtons do gameButtons[i]:Hide() end
        for i, rom in ipairs(list) do
            local b = rowButton(gameButtons, games, i, GAME_W)
            b:SetText(romTitle(rom))
            b:SetScript("OnClick", function() f:ShowTracks(rom) end)
        end
        games:SetHeight(math.max(1, #list * (ROW_H + 2)))
    end

    f.empty = f:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    f.empty:SetPoint("TOPLEFT", tracks, "TOPLEFT", 4, -8)
    f.empty:SetText(L["JUKEBOX_NO_MUSIC"] or "No pre-rendered music for this game.")
    f.empty:Hide()

    -- bottom row: Stop, loop switch, now playing
    local stop = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    stop:SetSize(70, 22)
    stop:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 14, 14)
    stop:SetText(L["BTN_STOP"] or "Stop")
    stop:SetScript("OnClick", function() Jukebox:Stop() end)

    local loop = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    loop:SetSize(24, 24)
    loop:SetPoint("LEFT", stop, "RIGHT", 8, 0)
    loop:SetChecked(not (WowFCDB and WowFCDB.jukeboxNoLoop))
    loop:SetScript("OnClick", function(self)
        WowFCDB = WowFCDB or {}
        WowFCDB.jukeboxNoLoop = not self:GetChecked() or nil
    end)
    local loopText = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    loopText:SetPoint("LEFT", loop, "RIGHT", 2, 0)
    loopText:SetText(L["JUKEBOX_LOOP"] or "Loop")

    f.now = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.now:SetPoint("LEFT", loopText, "RIGHT", 16, 0)
    f.now:SetPoint("RIGHT", f, "RIGHT", -14, 0)
    f.now:SetJustifyH("LEFT")
    f.now:SetWordWrap(false)

    function f:UpdateNowPlaying()
        local tr = Jukebox.track
        if tr then
            f.now:SetText(string.format("%s: %s", romTitle(Jukebox.rom), tr.name or ""))
        else
            f.now:SetText(L["JUKEBOX_IDLE"] or "Pick a game, then a song.")
        end
    end

    f:Refresh()
    f:UpdateNowPlaying()
    f:Show()
end

return Jukebox
