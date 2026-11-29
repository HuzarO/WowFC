-- TileRenderer.lua
-- Tile-based NES renderer: draws the PPU state (nametables, palettes, OAM)
-- with pre-baked mask atlases instead of one texture per pixel.
--
-- Why: the pixel renderers need 61,440 textures. The WoW Forever client stops
-- drawing the whole UI above roughly 16k visible textures (shared with every
-- other addon), and nested framebuffers hang its GPU. This renderer needs a
-- few thousand visible textures at most and skips the per-pixel PPU work.
--
-- Two modes, one renderer instance each (TileRenderer:Create opts.quad):
--   * CHR-ROM games: tools/gen_chr_atlas.py bakes, for every CHR-ROM tile,
--     three 8x8 white masks (2-bit color values 1, 2, 3) into CHR/<rom>_<k>.tga
--     (+ _G.WowFC_CHR_ATLAS metadata). A tile = up to 3 textures.
--   * CHR-RAM games ("quad"): the game writes tile graphics into video memory
--     at runtime, so nothing can be baked per ROM. QuadMasks.tga
--     (tools/gen_quad_atlas.py) holds all 65536 possible 4x4 one-bit masks; a
--     tile is decoded from CHR-RAM into 4 quadrants x 3 color values = up to 12
--     textures. The PPU reports which tiles were written (ppu._chrRamDirty), so
--     only those are decoded again.
-- In both modes SetTexCoord picks the mask, SetVertexColor tints it with the
-- current palette color, and masks a tile does not use stay hidden (sky tiles
-- cost nothing).
--   * Background: a grid of 33 x N cells per "band", shifted by the fine
--     scroll and clipped. SMB1 uses two bands (fixed status bar + scrolled
--     playfield), matching PPU:renderBackground's split.
--   * Sprites: 64 OAM slots, 8x8 or 8x16, flips via swapped tex coords,
--     behind-BG sprites in a frame below the background.
--
-- Interface (same as UltraRenderer): Create(parent, opts) -> renderer with
-- Render(buffer, ppu), GetModeName(), Show(), Hide(), currentFps, frame.
-- Extra: TileRenderer:GetAtlas(romName, nes) -> atlas (atlas.kind == "quad"
--        for CHR-RAM games) or nil, reason; renderer:SetAtlas(atlas) -> ok, err.

local TileRenderer = {}
_G.WowFC_TileRenderer = TileRenderer

local L = _G.WowFC_Locale or {}

local band   = bit.band
local bor    = bit.bor
local bxor   = bit.bxor
local rshift = bit.rshift
local lshift = bit.lshift
local floor  = math.floor
local strbyte = string.byte

local SCREEN_W, SCREEN_H = 256, 240
local GRID_COLS = 33

local QUAD_ATLAS = { kind = "quad", path = "Interface\\AddOns\\WowFC\\QuadMasks.tga", size = 1024 }

-- 24-bit RGB int -> {r, g, b} in 0..1, filled lazily
local rgbCache = setmetatable({}, {
    __index = function(t, k)
        local v = {
            band(rshift(k, 16), 0xFF) / 255,
            band(rshift(k, 8), 0xFF) / 255,
            band(k, 0xFF) / 255,
        }
        t[k] = v
        return v
    end,
})

-- Returns the atlas for a ROM when the tile renderer can draw it.
function TileRenderer:GetAtlas(romName, nes)
    local mmap = nes and nes.mmap
    if not (mmap and mmap.getChrTileMap) then
        return nil, "mapper has no CHR bank map"
    end
    if nes.rom and (nes.rom.vromCount or 0) == 0 then
        return QUAD_ATLAS
    end
    local atlases = _G.WowFC_CHR_ATLAS
    local atlas = atlases and atlases[romName]
    if not atlas then
        return nil, "no CHR atlas (run tools/gen_chr_atlas.py or the ROM converter)"
    end
    return atlas
end

function TileRenderer:Create(parent, options)
    options = options or {}
    local s = options.scale or 2
    local quad = options.quad and true or false
    local perTile = quad and 12 or 3

    local r = {
        scale = s,
        quad = quad,
        perTile = perTile,              -- textures per 8x8 tile
        spriteTex = perTile * 2,        -- 8x16 sprites need two tiles
        texSize = (quad and 4 or 8) * s,
        -- NES shows sprites one line below their OAM Y
        spriteYOffset = options.spriteYOffset or 1,
        frameCount = 0,
        currentFps = 0,
        lastFpsUpdate = 0,
        bands = {},
        sprites = {},
        chrMap = {},
        bgColors = {},      -- [p*4+v] = 24-bit color (BG palettes)
        spColors = {},      -- [p*4+v] = 24-bit color (sprite palettes)
        backdrop = -1,
        tc = {},            -- CHR-ROM: [cell] = { page, u0, u1, v0, v1 }
        maskCache = {},     -- [absTile] = { [k] = mask (0 = empty) }
        tileVer = {},       -- quad: [tile] = content version (bumped on CHR-RAM writes)
        offX = {}, offY = {}, valOf = {},
    }
    -- texture k of a tile: color value valOf[k], pixel offset (offX, offY)
    for k = 1, perTile do
        local q = floor((k - 1) / 3)
        r.valOf[k] = (k - 1) % 3 + 1
        r.offX[k] = quad and (q % 2) * 4 or 0
        r.offY[k] = quad and floor(q / 2) * 4 or 0
    end

    local root = CreateFrame("Frame", nil, parent)
    root:SetSize(SCREEN_W * s, SCREEN_H * s)
    root:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    root:SetClipsChildren(true)
    r.frame = root

    r.backdropTex = root:CreateTexture(nil, "BACKGROUND")
    r.backdropTex:SetAllPoints()
    r.backdropTex:SetColorTexture(0, 0, 0)

    local base = root:GetFrameLevel()
    r.spriteBack = CreateFrame("Frame", nil, root)
    r.spriteBack:SetAllPoints()
    r.spriteBack:SetFrameLevel(base + 1)
    r.bgFrame = CreateFrame("Frame", nil, root)
    r.bgFrame:SetAllPoints()
    r.bgFrame:SetFrameLevel(base + 2)
    r.spriteFront = CreateFrame("Frame", nil, root)
    r.spriteFront:SetAllPoints()
    -- well above the band frames (bgFrame -> clip -> grid nest 2 levels deeper)
    r.spriteFront:SetFrameLevel(base + 10)

    setmetatable(r, { __index = TileRenderer.proto })
    return r
end

local R = {}
TileRenderer.proto = R

-- Load a ROM's atlas. Must be called before Render.
function R:SetAtlas(atlas)
    self.atlas = atlas
    self.tc = {}
    self.maskCache = {}
    local probePath
    if self.quad then
        self.quadPath = atlas.path
        self.quadSize = atlas.size or 1024
        probePath = atlas.path
    else
        self.used = atlas.used
        self.pagePaths = {}
        for k, page in pairs(atlas.pages) do
            self.pagePaths[k] = page.path
        end
        probePath = self.pagePaths[0]
    end
    -- Probe the texture: files added while the client runs are invisible
    -- until WoW is restarted, which makes SetTexture fail.
    local probe = self.frame:CreateTexture(nil, "BACKGROUND")
    local ok = probe:SetTexture(probePath)
    probe:Hide()
    -- Create every texture now (ROM load) instead of on first use: ~3000
    -- CreateTexture calls in one game frame showed up as a ~37 ms hitch.
    -- Band 1 at full height covers the single-band layout, band 2 the SMB1
    -- playfield (CHR-ROM only); all 64 sprite slots.
    self:_getBand(1, 0, SCREEN_H).clip:Hide()
    if not self.quad then
        self:_getBand(2, 32, SCREEN_H - 32).clip:Hide()
    else
        -- a second band for mid-frame splits (bigger ones grow on demand)
        self:_getBand(2, 120, 120).clip:Hide()
    end
    for i = 0, 63 do self:_getSprite(i) end
    self:Invalidate()
    if not ok then
        return false, "texture not found: " .. tostring(probePath) ..
            " (fully restart WoW after adding new files)"
    end
    return true
end

-- Force every cell and sprite to be rewritten on the next Render.
function R:Invalidate()
    -- per-frame colour snapshots are keyed by the PPU's frame number, which
    -- starts again at 0 when another game is loaded
    self._snapCache = nil
    -- _page = -1 forces SetTexture again: page numbers repeat across ROMs
    for _, b in pairs(self.bands) do
        b.contentKey = nil
        for _, cell in pairs(b.cells) do
            cell.key = -1
            for k = 1, self.perTile do cell[k]._page = -1 end
        end
    end
    for _, sp in pairs(self.sprites) do
        sp.key = -1
        for k = 1, self.spriteTex do
            sp.front[k]._page = -1
            sp.back[k]._page = -1
        end
    end
    self.maskCache = {}
    self.backdrop = -1
    for i = 0, 15 do
        self.bgColors[i] = -1
        self.spColors[i] = -1
    end
end

-- tex coords of CHR-ROM atlas cell (tile*3 + v-1), cached
function R:_cell(c)
    local t = self.tc[c]
    if t then return t end
    local a = self.atlas
    local page = floor(c / a.cellsPerPage)
    local loc = c % a.cellsPerPage
    local col = loc % a.cols
    local row = floor(loc / a.cols)
    local w, h = a.width, a.pages[page].height
    local cs = a.cell
    -- tiny inset so NEAREST sampling never touches the neighbouring cell
    local eu, ev = 0.01 / w, 0.01 / h
    t = { page, col * cs / w + eu, (col + 1) * cs / w - eu, row * cs / h + ev, (row + 1) * cs / h - ev }
    self.tc[c] = t
    return t
end

local function newMaskTexture(frame, layer, sub, size)
    local tex = frame:CreateTexture(nil, layer, nil, sub)
    tex:SetSize(size, size)
    tex:Hide()
    tex._page = -1
    tex._cell = -1
    return tex
end

-- Point a texture at a mask: CHR-ROM atlas cell (mask - 1) or quad mask.
local function applyMask(self, tex, mask, flipH, flipV)
    local key = mask * 4 + (flipH and 1 or 0) + (flipV and 2 or 0)
    local u0, u1, v0, v1
    if self.quad then
        if tex._page ~= 0 then
            tex:SetTexture(self.quadPath, "CLAMP", "CLAMP", "NEAREST")
            tex._page = 0
            tex._cell = -1
        end
        if tex._cell == key then return end
        local size = self.quadSize
        local col, row = mask % 256, floor(mask / 256)
        local e = 0.01 / size
        u0, u1 = col * 4 / size + e, (col + 1) * 4 / size - e
        v0, v1 = row * 4 / size + e, (row + 1) * 4 / size - e
    else
        local t = self:_cell(mask - 1)
        if tex._page ~= t[1] then
            tex:SetTexture(self.pagePaths[t[1]], "CLAMP", "CLAMP", "NEAREST")
            tex._page = t[1]
            tex._cell = -1
        end
        if tex._cell == key then return end
        u0, u1, v0, v1 = t[2], t[3], t[4], t[5]
    end
    if flipH then u0, u1 = u1, u0 end
    if flipV then v0, v1 = v1, v0 end
    tex:SetTexCoord(u0, u1, v0, v1)
    tex._cell = key
end

-- Masks of one tile, cached: [k] = mask for texture k, 0 = nothing to draw.
-- CHR-ROM: atlas cell + 1. Quad: 16-bit 4x4 mask of quadrant/value k,
-- decoded from the pattern bytes currently in CHR memory.
function R:_tileMasks(absTile, ppuTile)
    local m = self.maskCache[absTile]
    if m then return m end
    m = {}
    if self.quad then
        for k = 1, 12 do m[k] = 0 end
        local mmap = self.mmap
        local addr = ppuTile * 16
        for y = 0, 7 do
            local lo = mmap:loadVRAM(addr + y) or 0
            local hi = mmap:loadVRAM(addr + y + 8) or 0
            if lo ~= 0 or hi ~= 0 then
                local qrow = y >= 4 and 6 or 0           -- quadrant row * 3 values
                local bitRow = (y % 4) * 4
                for x = 0, 7 do
                    local sh = 7 - x
                    local v = band(rshift(lo, sh), 1) + band(rshift(hi, sh), 1) * 2
                    if v > 0 then
                        local k = qrow + (x >= 4 and 3 or 0) + v
                        m[k] = bor(m[k], lshift(1, bitRow + x % 4))
                    end
                end
            end
        end
    else
        local bits = (strbyte(self.used, absTile + 1) or 48) - 48
        for v = 1, 3 do
            m[v] = band(bits, lshift(1, v - 1)) ~= 0 and (absTile * 3 + v) or 0
        end
    end
    self.maskCache[absTile] = m
    return m
end

-- Background band: a clipped window [y0, y0+height) of the screen.
-- Columns are a ring buffer: cell column "slot" holds nametable column
-- (col0 + c) at screen column c = (slot - col0) mod 33, each slot is its own
-- frame. A one-tile horizontal scroll then moves 33 column frames (one
-- SetPoint each) and redraws only the column that wrapped around, instead of
-- re-texturing every cell.
function R:_getBand(i, y0, height)
    local b = self.bands[i]
    local s = self.scale
    if not b then
        b = { cells = {}, rows = 0, cols = {}, colPos = {} }
        b.clip = CreateFrame("Frame", nil, self.bgFrame)
        b.clip:SetClipsChildren(true)
        -- this band's backdrop ($3F00 of its palette; also shown while the
        -- game has rendering off on these lines)
        b.bdTex = b.clip:CreateTexture(nil, "BACKGROUND")
        b.bdTex:SetAllPoints()
        b.bdTex:Hide()
        b.grid = CreateFrame("Frame", nil, b.clip)
        b.grid:SetSize(GRID_COLS * 8 * s, 8 * s)
        for slot = 0, GRID_COLS - 1 do
            local cf = CreateFrame("Frame", nil, b.grid)
            cf:SetSize(8 * s, 8 * s)
            cf:SetPoint("TOPLEFT", b.grid, "TOPLEFT", slot * 8 * s, 0)
            b.cols[slot] = cf
            b.colPos[slot] = slot
        end
        self.bands[i] = b
    end
    if b.y0 ~= y0 or b.height ~= height then
        b.y0, b.height = y0, height
        b.clip:ClearAllPoints()
        b.clip:SetPoint("TOPLEFT", self.frame, "TOPLEFT", 0, -y0 * s)
        b.clip:SetSize(SCREEN_W * s, height * s)
        b.fineX, b.fineY = nil, nil
    end
    local rows = floor((height + 7) / 8) + 1
    for row = b.rows, rows - 1 do
        for slot = 0, GRID_COLS - 1 do
            local cell = { key = -1 }
            local cf = b.cols[slot]
            for k = 1, self.perTile do
                local tex = newMaskTexture(cf, "ARTWORK", 0, self.texSize)
                tex:SetPoint("TOPLEFT", cf, "TOPLEFT", self.offX[k] * s, -(row * 8 + self.offY[k]) * s)
                cell[k] = tex
            end
            b.cells[row * GRID_COLS + slot] = cell
        end
    end
    if rows > b.rows then b.rows = rows end
    b.useRows = rows
    b.clip:Show()
    return b
end

-- Draw one band: screen rows y0.. of the background scrolled by (sx, sy, nt),
-- tiles from pattern table pt (0/1).
function R:_drawBand(b, ppu, sx, sy, nt, ntBase, palDirty, pt, colors, chrMap)
    local s = self.scale
    local vram = ppu.vramMem
    chrMap = chrMap or self.chrMap
    colors = colors or self.bgColors
    pt = pt or ppu.f_bgPatternTable
    local bgPT = pt * 256
    local perTile, valOf = self.perTile, self.valOf
    local quad, tileVer = self.quad, self.tileVer

    local fineX = sx % 8
    local py = sy + b.y0
    local fineY = py % 8
    if b.fineX ~= fineX or b.fineY ~= fineY then
        b.grid:ClearAllPoints()
        b.grid:SetPoint("TOPLEFT", b.clip, "TOPLEFT", -fineX * s, fineY * s)
        b.fineX, b.fineY = fineX, fineY
    end

    local col0 = floor(sx / 8)
    local row0 = floor(py / 8)
    -- Nothing that feeds this band changed (nametables, palettes, CHR banks,
    -- CHR-RAM, mirroring: ppu._tileDirty; coarse scroll, nametable, pattern
    -- table, layout: contentKey) -> the fine-scroll SetPoint above was all it needed.
    local contentKey = ((((col0 * 64 + row0) * 4 + nt) * 2 + pt) * 256 + b.y0) * 256 + b.useRows
    if not ppu._tileDirty and not palDirty and b.contentKey == contentKey then
        return
    end
    b.contentKey = contentKey
    local cells = b.cells

    -- per-row nametable coordinates, once per draw
    local rowNtY, rowSel, rowAttr, rowShift = self._rowNtY or {}, self._rowSel or {}, self._rowAttr or {}, self._rowShift or {}
    self._rowNtY, self._rowSel, self._rowAttr, self._rowShift = rowNtY, rowSel, rowAttr, rowShift
    for row = 0, b.useRows - 1 do
        local ntYraw = row0 + row
        local selY = nt
        while ntYraw >= 30 do ntYraw = ntYraw - 30; selY = bxor(selY, 2) end
        rowNtY[row] = ntYraw
        rowSel[row] = selY
        rowAttr[row] = rshift(ntYraw, 2) * 8
        rowShift[row] = lshift(band(ntYraw, 2), 1)
    end

    local colFrames, colPos = b.cols, b.colPos
    for col = 0, GRID_COLS - 1 do
        local slot = (col0 + col) % GRID_COLS
        if colPos[slot] ~= col then
            colFrames[slot]:ClearAllPoints()
            colFrames[slot]:SetPoint("TOPLEFT", b.grid, "TOPLEFT", col * 8 * s, 0)
            colPos[slot] = col
        end
        for row = 0, b.useRows - 1 do
            local ntY, selY, attrRow, attrShiftY = rowNtY[row], rowSel[row], rowAttr[row], rowShift[row]
            local ntX = col0 + col
            local sel = selY
            if ntX >= 32 then ntX = ntX - 32; sel = bxor(sel, 1) end
            local baseAddr = ntBase[sel]
            local tileIndex = vram[baseAddr + ntY * 32 + ntX] or 0
            local attr = vram[baseAddr + 0x3C0 + attrRow + rshift(ntX, 2)] or 0
            local pal = band(rshift(attr, band(ntX, 2) + attrShiftY), 3)
            local ppuTile = bgPT + tileIndex
            local absTile = chrMap[rshift(ppuTile, 6)] + band(ppuTile, 63)
            local key = ((quad and (tileVer[absTile] or 0) or 0) * 16384 + absTile) * 4 + pal

            local cell = cells[row * GRID_COLS + slot]
            if cell.key ~= key or palDirty then
                local newTile = cell.key ~= key
                cell.key = key
                local masks = self:_tileMasks(absTile, ppuTile)
                local pb = pal * 4
                for k = 1, perTile do
                    local tex = cell[k]
                    local mk = masks[k]
                    if mk ~= 0 then
                        if newTile then applyMask(self, tex, mk) end
                        local c = rgbCache[colors[pb + valOf[k]]]
                        tex:SetVertexColor(c[1], c[2], c[3])
                        tex:Show()
                    else
                        tex:Hide()
                    end
                end
            end
        end
    end
end

function R:_getSprite(i)
    local sp = self.sprites[i]
    if sp then return sp end
    -- lower OAM index = drawn on top; 16 sublevels shared by 64 sprites
    local sub = 7 - floor(i / 4)
    sp = { key = -1, front = {}, back = {} }
    for k = 1, self.spriteTex do
        sp.front[k] = newMaskTexture(self.spriteFront, "ARTWORK", sub, self.texSize)
        sp.back[k] = newMaskTexture(self.spriteBack, "ARTWORK", sub, self.texSize)
    end
    self.sprites[i] = sp
    return sp
end

local function hideSet(set, n)
    for k = 1, n do set[k]:Hide() end
end

function R:_drawSprites(ppu, palDirty, chrChanged)
    local s = self.scale
    local oam = ppu.spriteMem
    local chrMap = self.chrMap
    local colors = self.spColors
    local tall = ppu.f_spriteSize == 1
    local spPT = ppu.f_spPatternTable * 256
    local perTile, n = self.perTile, self.spriteTex
    local valOf, offX, offY, quad = self.valOf, self.offX, self.offY, self.quad
    local yOff = self.spriteYOffset

    for i = 0, 63 do
        local o = i * 4
        local y = oam[o] or 0xFF
        local sp = self:_getSprite(i)
        if y >= 0xEF then
            if sp.key ~= -2 then
                hideSet(sp.front, n); hideSet(sp.back, n)
                sp.key = -2
            end
        else
            local tile = oam[o + 1] or 0
            local attr = oam[o + 2] or 0
            local x = oam[o + 3] or 0
            -- key covers everything that changes the textures of this slot
            local key = ((((y * 256 + x) * 256 + tile) * 256 + attr) * 2 + (tall and 1 or 0)) * 512 + spPT
            -- banded mode: sprite colors from the palette in effect on its first line
            local spCol, spHash, spChr = colors, 0, chrMap
            if self._banded then
                local line = y + 1
                if line > 239 then line = 239 end
                local c, _, h = self:_snapColors(ppu, ppu._linePal[line] or 0, 16)
                spCol, spHash = c, h
                local cs = ppu._chrSnaps and ppu._lineChr and ppu._chrSnaps[ppu._lineChr[line]]
                if cs then spChr = cs end
            end
            if sp.key ~= key or palDirty or chrChanged or sp.palHash ~= spHash then
                sp.key = key
                sp.palHash = spHash
                local behind = band(attr, 0x20) ~= 0
                local set = behind and sp.back or sp.front
                local parent = behind and self.spriteBack or self.spriteFront
                hideSet(behind and sp.front or sp.back, n)
                local flipH = band(attr, 0x40) ~= 0
                local flipV = band(attr, 0x80) ~= 0
                local pb = band(attr, 3) * 4
                local parts, top, bottom
                if tall then
                    local pt = band(tile, 1) * 256 + band(tile, 0xFE)
                    top, bottom = pt, pt + 1
                    if flipV then top, bottom = bottom, top end
                    parts = 2
                else
                    top = spPT + tile
                    parts = 1
                end
                local idx = 0
                for part = 0, 1 do
                    local ppuTile = (part == 0) and top or bottom
                    local masks
                    if part < parts and ppuTile then
                        masks = self:_tileMasks(spChr[rshift(ppuTile, 6)] + band(ppuTile, 63), ppuTile)
                    end
                    for k = 1, perTile do
                        idx = idx + 1
                        local tex = set[idx]
                        local mk = masks and masks[k] or 0
                        if mk ~= 0 then
                            applyMask(self, tex, mk, flipH, flipV)
                            local c = rgbCache[spCol[pb + valOf[k]]]
                            tex:SetVertexColor(c[1], c[2], c[3])
                            local ox, oy = offX[k], offY[k]
                            if quad then
                                if flipH then ox = 4 - ox end
                                if flipV then oy = 4 - oy end
                            end
                            tex:ClearAllPoints()
                            tex:SetPoint("TOPLEFT", parent, "TOPLEFT", (x + ox) * s, -(y + yOff + part * 8 + oy) * s)
                            tex:Show()
                        else
                            tex:Hide()
                        end
                    end
                end
            end
        end
    end
end

-- Refresh palette colors; returns true when anything changed.
function R:_readPalettes(ppu)
    local mirror = ppu.vramMirrorTable
    local vram = ppu.vramMem
    local nesPal = ppu.palette
    local changed = false
    local function color(addr)
        return nesPal[(vram[mirror[addr] or addr] or 0) % 64] or 0
    end
    for p = 0, 3 do
        for v = 1, 3 do
            local i = p * 4 + v
            local bc = color(0x3F00 + i)
            if self.bgColors[i] ~= bc then self.bgColors[i] = bc; changed = true end
            local sc = color(0x3F10 + i)
            if self.spColors[i] ~= sc then self.spColors[i] = sc; changed = true end
        end
    end
    local bd = color(0x3F00)
    if self.backdrop ~= bd then
        self.backdrop = bd
        local c = rgbCache[bd]
        self.backdropTex:SetColorTexture(c[1], c[2], c[3])
    end
    return changed
end

-- Colors from a per-line palette snapshot (PPU:_recordLine): base 0 = BG
-- palettes, 16 = sprite palettes. Returns colors[1..15], backdrop, hash.
-- Cached per emulated frame.
function R:_snapColors(ppu, ver, base)
    local cache = self._snapCache
    if not cache or cache.frame ~= ppu._lineFrame then
        cache = { frame = ppu._lineFrame }
        self._snapCache = cache
    end
    local key = ver * 2 + (base == 16 and 1 or 0)
    local e = cache[key]
    if e then return e[1], e[2], e[3] end
    local snap = ppu._palSnaps and ppu._palSnaps[ver]
    local nesPal = ppu.palette
    local colors, hash = {}, 0
    local fallback = base == 16 and self.spColors or self.bgColors
    for i = 1, 15 do
        local c = snap and (nesPal[(snap[base + i] or 0) % 64] or 0) or (fallback[i] or 0)
        colors[i] = c
        hash = (hash * 31 + c) % 2147483647
    end
    local backdrop = snap and (nesPal[(snap[0] or 0) % 64] or 0) or self.backdrop
    cache[key] = { colors, backdrop, hash }
    return colors, backdrop, hash
end

-- Quad mode: drop decoded masks of tiles the game rewrote in CHR-RAM.
-- Returns true when any tile changed (sprites must then be redrawn too).
function R:_syncChrRam(ppu)
    local dirty = ppu._chrRamDirty
    if not self.quad then
        if dirty and next(dirty) then for t in pairs(dirty) do dirty[t] = nil end end
        -- a CHR bank switch changes what every sprite shows even when OAM did
        -- not change (MMC3 games animate characters this way)
        local changed = ppu._chrAllDirty and true or false
        ppu._chrAllDirty = false
        return changed
    end
    local tileVer, cache = self.tileVer, self.maskCache
    if ppu._chrAllDirty then
        ppu._chrAllDirty = false
        for t = 0, 511 do tileVer[t] = (tileVer[t] or 0) + 1 end
        self.maskCache = {}
        if dirty then for t in pairs(dirty) do dirty[t] = nil end end
        return true
    end
    if not (dirty and next(dirty)) then return false end
    for t in pairs(dirty) do
        tileVer[t] = (tileVer[t] or 0) + 1
        cache[t] = nil
        dirty[t] = nil
    end
    return true
end

local ntBase = { [0] = 0, 0, 0, 0 }
local MAX_BANDS = 6

-- Split the screen into bands of lines drawn with one continuous scroll,
-- from the per-line records the PPU keeps (PPU:_trackLine). A new band starts
-- where the horizontal scroll, horizontal nametable, pattern table or BG
-- enable changes, or the vertical position jumps (mid-frame $2006/$2005
-- splits). Returns the band count; bands beyond MAX_BANDS merge into the last.
local bandList = {}
local function buildBands(ppu)
    local X, Y, NT, PT, BG, PAL, CHR = ppu._lineX, ppu._lineY, ppu._lineNT, ppu._linePT, ppu._lineBG, ppu._linePal, ppu._lineChr
    local n, prevAbs, cur = 0, -1, nil
    for line = 0, 239 do
        local x, nt, pt, bg, pal = X[line] or 0, NT[line] or 0, PT[line] or 0, BG[line] or 1, PAL[line] or 0
        local chr = CHR and CHR[line] or 0
        local absY = (band(nt, 2) ~= 0 and 240 or 0) + (Y[line] or 0)
        -- lines with BG off only show the backdrop: merge them even when the game
        -- rewrites the palette on each of them (Micro Machines does)
        local same = cur and cur.bg == bg and (bg == 0 or (cur.pal == pal and cur.chr == chr and cur.x == x
            and cur.ntH == band(nt, 1) and cur.pt == pt and absY == (prevAbs + 1) % 480))
        if cur and (n == MAX_BANDS or same) then
            cur.h = cur.h + 1
        else
            n = n + 1
            cur = bandList[n] or {}
            bandList[n] = cur
            cur.y0, cur.h, cur.x, cur.ntH, cur.pt, cur.bg, cur.pal, cur.chr = line, 1, x, band(nt, 1), pt, bg, pal, chr
            cur.topY, cur.nt = Y[line] or 0, nt
        end
        prevAbs = absY
    end
    return n
end

function R:Render(_buffer, ppu)
    if not ppu or not self.atlas then
        -- reset / no ROM: plain black screen
        self.bgFrame:Hide()
        self.spriteFront:Hide()
        self.spriteBack:Hide()
        self.backdropTex:SetColorTexture(0, 0, 0)
        self.backdrop = -1
        return 0, 0
    end
    local startTime = debugprofilestop and debugprofilestop() or 0

    local nes = ppu.nes
    self.mmap = nes.mmap
    nes.mmap:getChrTileMap(self.chrMap)
    local chrChanged = self:_syncChrRam(ppu)
    local palDirty = self:_readPalettes(ppu)

    local mirror = ppu.vramMirrorTable
    for sel = 0, 3 do
        local a = 0x2000 + sel * 0x400
        ntBase[sel] = mirror[a] or a
    end

    -- With per-line records, visibility comes from the lines that were drawn:
    -- games often switch rendering off after the visible area to upload in
    -- vblank, so the mask at the end of the frame says nothing about the frame.
    local bgOn, spOn = ppu.f_bgVisibility == 1, ppu.f_spVisibility == 1
    if not nes._smb1HackEnabled and ppu._lineFrame and ppu._lineFrame > 0 then
        bgOn, spOn = false, false
        local lb, ls = ppu._lineBG, ppu._lineSP
        for line = 0, 239 do
            if lb[line] == 1 then bgOn = true end
            if ls[line] == 1 then spOn = true end
            if bgOn and spOn then break end
        end
    end
    if bgOn then
        self.bgFrame:Show()
        local sx = ppu.regHT * 8 + ppu.regFH
        local sy = ppu.regVT * 8 + ppu.regFV
        local nt = ppu.f_nTblAddress
        local bandedNow = not nes._smb1HackEnabled and ppu._lineFrame and ppu._lineFrame > 0
        if self._banded and not bandedNow then
            -- leaving banded mode: band backdrops off, grids back on
            for _, b in pairs(self.bands) do b.bdTex:Hide(); b.grid:Show() end
            self._banded = false
        end
        if nes._smb1HackEnabled then
            -- same split as PPU:renderBackground: fixed status bar, scrolled playfield
            self:_drawBand(self:_getBand(1, 0, 32), ppu, 0, 0, 0, ntBase, palDirty)
            self:_drawBand(self:_getBand(2, 32, SCREEN_H - 32), ppu, sx, sy, nt, ntBase, palDirty)
        elseif ppu._lineFrame and ppu._lineFrame > 0 then
            -- per-line scroll/palette records -> one band per continuous region,
            -- each with the palette that was in effect on its lines
            local n = buildBands(ppu)
            for i = 1, n do
                local bd = bandList[i]
                local b = self:_getBand(i, bd.y0, bd.h)
                local colors, backdrop, hash = self:_snapColors(ppu, bd.pal, 0)
                if b.backdrop ~= backdrop then
                    local c = rgbCache[backdrop]
                    b.bdTex:SetColorTexture(c[1], c[2], c[3])
                    b.backdrop = backdrop
                end
                b.bdTex:Show()
                local pd = palDirty or b.colorHash ~= hash
                b.colorHash = hash
                if bd.bg == 1 then
                    b.grid:Show()
                    local snaps = ppu._chrSnaps
                    self:_drawBand(b, ppu, bd.x, bd.topY - bd.y0, bd.nt, ntBase, pd, bd.pt, colors,
                        snaps and snaps[bd.chr] or nil)
                else
                    b.grid:Hide()
                end
            end
            for i = n + 1, #self.bands do self.bands[i].clip:Hide() end
            self._banded = true
        else
            self:_drawBand(self:_getBand(1, 0, SCREEN_H), ppu, sx, sy, nt, ntBase, palDirty)
            for i = 2, #self.bands do self.bands[i].clip:Hide() end
        end
        ppu._tileDirty = false
    else
        self.bgFrame:Hide()
    end

    if spOn then
        self.spriteFront:Show()
        self.spriteBack:Show()
        self:_drawSprites(ppu, palDirty, chrChanged)
    else
        self.spriteFront:Hide()
        self.spriteBack:Hide()
    end

    self.frameCount = self.frameCount + 1
    local now = GetTime and GetTime() or 0
    if now - self.lastFpsUpdate >= 1.0 then
        self.currentFps = self.frameCount
        self.frameCount = 0
        self.lastFpsUpdate = now
    end
    return (debugprofilestop and debugprofilestop() or 0) - startTime, 0
end

function R:GetModeName()
    if self.quad then return L["MODE_TILE_QUAD"] or "Tiles 4x4" end
    return L["MODE_TILE"] or "Tiles"
end

function R:SetMode(_mode) end
function R:Show() self.frame:Show() end
function R:Hide() self.frame:Hide() end
function R:SetPoint(...) self.frame:SetPoint(...) end
