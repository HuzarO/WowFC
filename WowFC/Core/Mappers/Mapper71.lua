-- Mapper71.lua
-- Camerica / Codemasters BF909x (mapper 71), e.g. Micro Machines, Bee 52,
-- Fire Hawk. Reference: NESdev wiki "INES Mapper 071".
--
-- Same layout as UxROM (Mapper2): 16 KB switchable PRG bank at $8000, last
-- bank fixed at $C000, 8 KB CHR-RAM. Differences:
--   * the bank register is written at $C000-$FFFF (writes to $8000-$BFFF do
--     not select a bank; the CIC-defeat logic on the real board ignores them);
--   * Fire Hawk (NES 2.0 submapper 1) uses $9000-$9FFF bit 4 for one-screen
--     mirroring. Only one-screen page A is supported by the PPU, so page B is
--     approximated by it.

local band = bit.band

_G.Mapper71 = setmetatable({}, { __index = _G.Mapper2 })
Mapper71.__index = Mapper71

function Mapper71:new(nes, rom)
    local m = _G.Mapper2.new(self, nes, rom)
    m._fireHawk = (rom.submapper == 1)
    return m
end

function Mapper71:write(address, value)
    address = band(address, 0xFFFF)
    value = band(value, 0xFF)
    if address >= 0xC000 then
        self._prgBank = band(value, 0x0F) % self._prgBankCount
    elseif self._fireHawk and address >= 0x9000 and address < 0xA000 then
        self.nes.ppu:setMirroring(self.nes.ppu.SINGLESCREEN_MIRRORING)
    end
end

function Mapper71:regWrite(address, value) self:write(address, value) end

return Mapper71
