-- gen_cpu_core.lua
-- Generates WowFC/Core/CPURun_Generated.lua: CPU:run(), a batch 6502 executor
-- with the exact semantics of CPU:emulate() (Core/CPU.lua), built for speed
-- on WoW's stock Lua 5.1 (no JIT):
--   * registers and flags live in locals for the whole batch (no table
--     field access per instruction), written back once at the end;
--   * one dispatch: a binary if-tree on the opcode (8 comparisons), with the
--     addressing mode and the operation inlined per opcode, cycle counts
--     inlined as constants;
--   * RAM / zero page / stack / PRG-ROM reads and RAM writes are inlined;
--     only I/O ($2000-$7FFF and mapper writes) goes through function calls.
-- The cycle table, page-cross rules and all quirks are taken from CPU.lua's
-- own tables at generation time so behaviour stays identical.
--
-- usage: luajit tools/gen_cpu_core.lua <addonDir>

local ADDON = arg[1] or "WowFC"
_G.bit = _G.bit or require("bit")
assert(loadfile(ADDON .. "/Utils/Buffer.lua"))()
assert(loadfile(ADDON .. "/Core/CPU.lua"))()
local MODE, CYC, NOPEN = CPU._addrMode, CPU._baseCycles, CPU._noPageCrossPenalty
local AM = { IMM = 1, ZP = 2, ZPX = 3, ZPY = 4, ABS = 5, ABSX = 6, ABSY = 7, INDX = 8, INDY = 9, ACC = 10 }

-- PRG reads go through the page tables (CPU:setPrgPage): pg[window] is the
-- 8 KB bank mapped at that window, indexed 0..8191; anything else (RAM run
-- from $0000-$1FFF, PRG-RAM, I/O) falls back to LOAD.
-- FP(k): byte at PC + k, valid while PC still holds the opcode address; uses
-- the page looked up for the opcode fetch (pt, po = PC % 8192). A read past
-- the end of the page gives nil (pt[8192]) and falls back to LOAD.
local function FP(k) return "((pt and pt[po + " .. k .. "]) or LOAD(self, PC + " .. k .. "))" end
-- F(e): byte at any address expression
local function F(e)
    return "((pg[(" .. e .. ") - (" .. e .. ") % 8192] or NONE)[(" .. e .. ") % 8192] or LOAD(self, " .. e .. "))"
end

-- effective address code for a memory-mode opcode
local function addressing(op)
    local m = MODE[op]
    local c = CYC[op]
    local pen = not NOPEN[op]
    if m == AM.IMM then
        return "local iv = " .. FP(1) .. "\nPC = PC + 2\ncyc = " .. c
    elseif m == AM.ZP then
        return "local ea = " .. FP(1) .. "\nPC = PC + 2\ncyc = " .. c
    elseif m == AM.ZPX then
        return "local ea = band(" .. FP(1) .. " + X, 0xFF)\nPC = PC + 2\ncyc = " .. c
    elseif m == AM.ZPY then
        return "local ea = band(" .. FP(1) .. " + Y, 0xFF)\nPC = PC + 2\ncyc = " .. c
    elseif m == AM.ABS then
        return "local ea = " .. FP(1) .. " + " .. FP(2) .. " * 256\nPC = PC + 3\ncyc = " .. c
    elseif m == AM.ABSX or m == AM.ABSY then
        local r = m == AM.ABSX and "X" or "Y"
        local s = "local base = " .. FP(1) .. " + " .. FP(2) .. " * 256\n" ..
            "local ea = band(base + " .. r .. ", 0xFFFF)\nPC = PC + 3\ncyc = " .. c
        if pen then s = s .. "\nif band(base, 0xFF00) ~= band(ea, 0xFF00) then cyc = cyc + 1 end" end
        return s
    elseif m == AM.INDX then
        return "local zp = band(" .. FP(1) .. " + X, 0xFF)\n" ..
            "local ea = mem[zp] + mem[band(zp + 1, 0xFF)] * 256\nPC = PC + 2\ncyc = " .. c
    elseif m == AM.INDY then
        local s = "local zp = " .. FP(1) .. "\n" ..
            "local base = mem[zp] + mem[band(zp + 1, 0xFF)] * 256\n" ..
            "local ea = band(base + Y, 0xFFFF)\nPC = PC + 2\ncyc = " .. c
        if pen then s = s .. "\nif band(base, 0xFF00) ~= band(ea, 0xFF00) then cyc = cyc + 1 end" end
        return s
    end
    error("no addressing for " .. op)
end

local function isZP(op)
    local m = MODE[op]
    return m == AM.ZP or m == AM.ZPX or m == AM.ZPY
end

local function read(op)
    if MODE[op] == AM.IMM then return "iv" end
    if isZP(op) then return "mem[ea]" end
    return "((ea < 0x2000 and mem[band(ea, 0x7FF)]) or (pg[ea - ea % 8192] or NONE)[ea % 8192] or LOADC(self, ea, cycles))"
end

local function write(op, v)
    if isZP(op) then return "if mem[ea] ~= " .. v .. " then lw = instrs; mem[ea] = " .. v .. " end" end
    return "if ea < 0x2000 then local ra = band(ea, 0x7FF)\nif mem[ra] ~= " .. v .. " then lw = instrs; mem[ra] = " .. v .. " end\n" ..
        "else lw = instrs; STORE(self, ea, " .. v .. ", cycles + cyc); io = true end"
end

local function nz(v) return "N = " .. v .. " >= 128 and 1 or 0\nZ = " .. v .. " == 0 and 1 or 0" end
local function push(v)
    return "local pv = band(" .. v .. ", 0xFF)\nif mem[0x100 + SP] ~= pv then lw = instrs; mem[0x100 + SP] = pv end\nSP = band(SP - 1, 0xFF)"
end

-- Idle-loop detection, at every backward branch / JMP to target T: if the
-- previous backward transfer also went to T, nothing was written since then
-- (lw), no I/O register was read (LOADC sets self._ioMark) and all registers
-- and flags are the same, the loop is a fixed point: it will repeat exactly
-- until an interrupt. The batch then stops with "jmpself" and FC:frame
-- fast-forwards the PPU like for a JMP-to-self.
-- Two snapshot slots: "b" for branches, "j" for JMP, so an outer JMP loop
-- around an inner branch loop (Mega Man 3) is still seen. I/O reads are
-- counted in self._ioCount (LOADC) and compared per slot.
local function idleCheck(t, k)
    local v = { "T", "I", "O", "A", "X", "Y", "S", "C", "Z", "N", "V", "F", "D" }
    for i, n in ipairs(v) do v[i] = k .. n end
    local function s(n) return k .. n end
    return "local ioc = self._ioCount\n" ..
        "if " .. t .. " == " .. s("T") .. " and lw < " .. s("I") .. " and ioc == " .. s("O") ..
        " and A == " .. s("A") .. " and X == " .. s("X") .. " and Y == " .. s("Y") .. " and SP == " .. s("S") ..
        " and C == " .. s("C") .. " and Z == " .. s("Z") .. " and N == " .. s("N") .. " and V == " .. s("V") ..
        " and I == " .. s("F") .. " and D == " .. s("D") .. " then jmpself = not self.noIdle end\n" ..
        table.concat(v, ", ") .. " = " .. t .. ", instrs, ioc, A, X, Y, SP, C, Z, N, V, I, D"
end
local function pull(var) return "SP = band(SP + 1, 0xFF)\nlocal " .. var .. " = mem[0x100 + SP]" end
local STATUS = "bor(C, lshift(Z, 1), lshift(I, 2), lshift(D, 3), lshift(B, 4), lshift(U, 5), lshift(V, 6), lshift(N, 7))"
local function setStatus(v)
    return "C = band(" .. v .. ", 1); Z = band(rshift(" .. v .. ", 1), 1); I = band(rshift(" .. v .. ", 2), 1); " ..
        "D = band(rshift(" .. v .. ", 3), 1); B = band(rshift(" .. v .. ", 4), 1); U = band(rshift(" .. v .. ", 5), 1); " ..
        "V = band(rshift(" .. v .. ", 6), 1); N = band(rshift(" .. v .. ", 7), 1)"
end

local cases = {}
local function mem(ops, body)
    for _, op in ipairs(ops) do cases[op] = addressing(op) .. "\n" .. body(op) end
end
local function imp(ops, code) for _, op in ipairs(ops) do cases[op] = code end end

mem({ 0x69, 0x65, 0x75, 0x6D, 0x7D, 0x79, 0x61, 0x71 }, function(op) return
    "local m = " .. read(op) .. "\nlocal s = m + A + C\nlocal r = band(s, 0xFF)\n" ..
    "V = (band(band(bnot(bxor(A, m)), bxor(A, r)), 0x80) ~= 0) and 1 or 0\nC = s > 0xFF and 1 or 0\nA = r\n" .. nz("A") end)
mem({ 0xE9, 0xE5, 0xF5, 0xED, 0xFD, 0xF9, 0xE1, 0xF1 }, function(op) return
    "local m = " .. read(op) .. "\nlocal s = A - m - (1 - C)\nlocal r = band(s, 0xFF)\n" ..
    "V = (band(band(bxor(A, m), bxor(A, r)), 0x80) ~= 0) and 1 or 0\nC = s >= 0 and 1 or 0\nA = r\n" .. nz("A") end)
mem({ 0x29, 0x25, 0x35, 0x2D, 0x3D, 0x39, 0x21, 0x31 }, function(op) return "A = band(A, " .. read(op) .. ")\n" .. nz("A") end)
mem({ 0x09, 0x05, 0x15, 0x0D, 0x1D, 0x19, 0x01, 0x11 }, function(op) return "A = bor(A, " .. read(op) .. ")\n" .. nz("A") end)
mem({ 0x49, 0x45, 0x55, 0x4D, 0x5D, 0x59, 0x41, 0x51 }, function(op) return "A = bxor(A, " .. read(op) .. ")\n" .. nz("A") end)
mem({ 0xA9, 0xA5, 0xB5, 0xAD, 0xBD, 0xB9, 0xA1, 0xB1 }, function(op) return "A = " .. read(op) .. "\n" .. nz("A") end)
mem({ 0xA2, 0xA6, 0xB6, 0xAE, 0xBE }, function(op) return "X = " .. read(op) .. "\n" .. nz("X") end)
mem({ 0xA0, 0xA4, 0xB4, 0xAC, 0xBC }, function(op) return "Y = " .. read(op) .. "\n" .. nz("Y") end)
mem({ 0x85, 0x95, 0x8D, 0x9D, 0x99, 0x81, 0x91 }, function(op) return write(op, "A") end)
mem({ 0x86, 0x96, 0x8E }, function(op) return write(op, "X") end)
mem({ 0x84, 0x94, 0x8C }, function(op) return write(op, "Y") end)
for reg, ops in pairs({ A = { 0xC9, 0xC5, 0xD5, 0xCD, 0xDD, 0xD9, 0xC1, 0xD1 }, X = { 0xE0, 0xE4, 0xEC }, Y = { 0xC0, 0xC4, 0xCC } }) do
    mem(ops, function(op) return "local s = " .. reg .. " - " .. read(op) .. "\nC = s >= 0 and 1 or 0\nlocal r = band(s, 0xFF)\n" .. nz("r") end)
end
mem({ 0xE6, 0xF6, 0xEE, 0xFE }, function(op) return "local v = band(" .. read(op) .. " + 1, 0xFF)\n" .. write(op, "v") .. "\n" .. nz("v") end)
mem({ 0xC6, 0xD6, 0xCE, 0xDE }, function(op) return "local v = band(" .. read(op) .. " - 1, 0xFF)\n" .. write(op, "v") .. "\n" .. nz("v") end)
mem({ 0x06, 0x16, 0x0E, 0x1E }, function(op) return "local v = " .. read(op) .. "\nC = band(rshift(v, 7), 1)\nv = band(lshift(v, 1), 0xFF)\n" .. write(op, "v") .. "\n" .. nz("v") end)
mem({ 0x46, 0x56, 0x4E, 0x5E }, function(op) return "local v = " .. read(op) .. "\nC = band(v, 1)\nv = rshift(v, 1)\n" .. write(op, "v") .. "\n" .. nz("v") end)
mem({ 0x26, 0x36, 0x2E, 0x3E }, function(op) return "local v = " .. read(op) .. "\nlocal c = C\nC = band(rshift(v, 7), 1)\nv = band(lshift(v, 1) + c, 0xFF)\n" .. write(op, "v") .. "\n" .. nz("v") end)
mem({ 0x66, 0x76, 0x6E, 0x7E }, function(op) return "local v = " .. read(op) .. "\nlocal c = C\nC = band(v, 1)\nv = rshift(v, 1) + lshift(c, 7)\n" .. write(op, "v") .. "\n" .. nz("v") end)
mem({ 0x24, 0x2C }, function(op) return "local m = " .. read(op) .. "\nV = band(rshift(m, 6), 1)\nN = band(rshift(m, 7), 1)\nZ = band(A, m) == 0 and 1 or 0" end)

local function acc(code) return code .. "\nPC = PC + 1\ncyc = 2" end
imp({ 0x0A }, acc("C = band(rshift(A, 7), 1)\nA = band(lshift(A, 1), 0xFF)\n" .. nz("A")))
imp({ 0x4A }, acc("C = band(A, 1)\nA = rshift(A, 1)\n" .. nz("A")))
imp({ 0x2A }, acc("local c = C\nC = band(rshift(A, 7), 1)\nA = band(lshift(A, 1) + c, 0xFF)\n" .. nz("A")))
imp({ 0x6A }, acc("local c = C\nC = band(A, 1)\nA = rshift(A, 1) + lshift(c, 7)\n" .. nz("A")))
imp({ 0xAA }, acc("X = A\n" .. nz("X")))
imp({ 0xA8 }, acc("Y = A\n" .. nz("Y")))
imp({ 0xBA }, acc("X = SP\n" .. nz("X")))
imp({ 0x8A }, acc("A = X\n" .. nz("A")))
imp({ 0x9A }, acc("SP = X"))
imp({ 0x98 }, acc("A = Y\n" .. nz("A")))
imp({ 0xE8 }, acc("X = band(X + 1, 0xFF)\n" .. nz("X")))
imp({ 0xC8 }, acc("Y = band(Y + 1, 0xFF)\n" .. nz("Y")))
imp({ 0xCA }, acc("X = band(X - 1, 0xFF)\n" .. nz("X")))
imp({ 0x88 }, acc("Y = band(Y - 1, 0xFF)\n" .. nz("Y")))
imp({ 0x18 }, acc("C = 0"))
imp({ 0x38 }, acc("C = 1"))
imp({ 0x58 }, acc("I = 0"))
imp({ 0x78 }, acc("I = 1"))
imp({ 0xB8 }, acc("V = 0"))
imp({ 0xD8 }, acc("D = 0"))
imp({ 0xF8 }, acc("D = 1"))
imp({ 0xEA }, acc(""))
imp({ 0x00 }, "PC = PC + 2\n" .. push("rshift(PC, 8)") .. "\n" .. push("band(PC, 0xFF)") .. "\nB = 1\n" ..
    push(STATUS) .. "\nI = 1\nPC = " .. F("0xFFFE") .. " + " .. F("0xFFFF") .. " * 256\ncyc = 7")
imp({ 0x4C }, "local np = " .. FP(1) .. " + " .. FP(2) .. " * 256\nif np == PC then jmpself = true " ..
    "elseif np < PC and PC - np < 256 then\n" .. idleCheck("np", "j") .. "\nend\nPC = np\ncyc = 3")
imp({ 0x6C }, "local a = self:load(PC + 1) + self:load(PC + 2) * 256\n" ..
    "if band(a, 0xFF) == 0xFF then PC = bor(self:load(a), lshift(self:load(band(a, 0xFF00)), 8)) " ..
    "else PC = bor(self:load(a), lshift(self:load(a + 1), 8)) end\ncyc = 5")
imp({ 0x20 }, "local np = " .. FP(1) .. " + " .. FP(2) .. " * 256\nPC = PC + 2\n" .. push("rshift(PC, 8)") .. "\n" ..
    push("band(PC, 0xFF)") .. "\nPC = np\ncyc = 6")
imp({ 0x60 }, pull("lo") .. "\n" .. pull("hi") .. "\nPC = bor(lo, lshift(hi, 8)) + 1\ncyc = 6")
imp({ 0x40 }, pull("st") .. "\n" .. setStatus("st") .. "\n" .. pull("lo") .. "\n" .. pull("hi") .. "\nPC = bor(lo, lshift(hi, 8))\ncyc = 6")
imp({ 0x48 }, push("A") .. "\nPC = PC + 1\ncyc = 3")
imp({ 0x68 }, pull("v") .. "\nA = v\n" .. nz("A") .. "\nPC = PC + 1\ncyc = 4")
imp({ 0x08 }, "B = 1\n" .. push(STATUS) .. "\nPC = PC + 1\ncyc = 3")
imp({ 0x28 }, pull("st") .. "\n" .. setStatus("st") .. "\nB = 0\nU = 1\nPC = PC + 1\ncyc = 4")
local branches = { [0x90] = "C == 0", [0xB0] = "C ~= 0", [0xF0] = "Z ~= 0", [0x30] = "N ~= 0",
    [0xD0] = "Z == 0", [0x10] = "N == 0", [0x50] = "V == 0", [0x70] = "V ~= 0" }
for op, cond in pairs(branches) do
    cases[op] = "if " .. cond .. " then\nlocal off = " .. FP(1) .. "\nif off > 127 then off = off - 256 end\n" ..
        "local bp = PC + 2\nlocal np = band(bp + off, 0xFFFF)\nPC = np\n" ..
        "if off < 0 then\n" .. idleCheck("np", "b") .. "\nend\n" ..
        "if band(bp, 0xFF00) ~= band(np, 0xFF00) then cyc = 4 else cyc = 3 end\nelse\nPC = PC + 2\ncyc = 2\nend"
end

-- sanity: every opcode CPU.lua handles must be generated, and nothing else
for op = 0, 255 do
    assert((CPU._opcodeTable[op] ~= nil) == (cases[op] ~= nil), string.format("opcode %02X mismatch", op))
end

local DEFAULT = "PC = PC + 1\ncyc = 2"
local function indent(s, n)
    local pad = string.rep("    ", n)
    return pad .. s:gsub("\n", "\n" .. pad)
end
-- Dispatch tree weighted by how often each opcode runs (tools/opcode_freq.lua,
-- measured over the test ROMs): frequent opcodes are reached with fewer
-- comparisons. A dominant opcode gets its own equality test first.
local FREQ = {}
do
    local chunk = loadfile((arg[0]:match("^(.*)[/\\]") or ".") .. "/opcode_freq.lua")
    if chunk then FREQ = chunk() end
end
local function weight(op) return (FREQ[op] or 0) + 1e-7 end
local function wtree(ops, depth)
    if #ops == 0 then return indent(DEFAULT, depth) end
    local total, heavy = 0, ops[1]
    for _, op in ipairs(ops) do
        total = total + weight(op)
        if weight(op) > weight(heavy) then heavy = op end
    end
    if #ops <= 2 or weight(heavy) >= 0.4 * total then
        local rest = {}
        for _, op in ipairs(ops) do if op ~= heavy then rest[#rest + 1] = op end end
        return indent(string.format("if op == 0x%02X then", heavy), depth) .. "\n" .. indent(cases[heavy], depth + 1) .. "\n" ..
            indent("else", depth) .. "\n" .. wtree(rest, depth + 1) .. "\n" .. indent("end", depth)
    end
    local acc, k = 0, 1
    for i, op in ipairs(ops) do
        acc = acc + weight(op)
        if acc >= total / 2 then k = i; break end
    end
    if k >= #ops then k = #ops - 1 end
    local left, right = {}, {}
    for i, op in ipairs(ops) do
        if i <= k then left[#left + 1] = op else right[#right + 1] = op end
    end
    return indent(string.format("if op < 0x%02X then", right[1]), depth) .. "\n" .. wtree(left, depth + 1) .. "\n" ..
        indent("else", depth) .. "\n" .. wtree(right, depth + 1) .. "\n" .. indent("end", depth)
end

local function tree(lo, hi, depth)
    local defined = {}
    for op = lo, hi do if cases[op] then defined[#defined + 1] = op end end
    if #defined == 0 then return indent(DEFAULT, depth) end
    if #defined <= 3 then
        local out = {}
        for i, op in ipairs(defined) do
            out[#out + 1] = indent((i == 1 and "if" or "elseif") .. string.format(" op == 0x%02X then", op), depth)
            out[#out + 1] = indent(cases[op], depth + 1)
        end
        out[#out + 1] = indent("else", depth)
        out[#out + 1] = indent(DEFAULT, depth + 1)
        out[#out + 1] = indent("end", depth)
        return table.concat(out, "\n")
    end
    local mid = math.floor((lo + hi + 1) / 2)
    return indent(string.format("if op < 0x%02X then", mid), depth) .. "\n" .. tree(lo, mid - 1, depth + 1) .. "\n" ..
        indent("else", depth) .. "\n" .. tree(mid, hi, depth + 1) .. "\n" .. indent("end", depth)
end

local out = {}
out[#out + 1] = [[
-- CPURun_Generated.lua
-- Generated by tools/gen_cpu_core.lua from Core/CPU.lua - do not edit.
--
-- CPU:run(budget, maxInstr, spEntry, stopA, stopB) -> cycles, instructions, reason
-- Executes 6502 instructions with the exact semantics of CPU:emulate() until:
--   "budget"  : at least `budget` cycles ran (the crossing instruction included)
--   "count"   : maxInstr instructions ran
--   "jmpself" : a JMP to itself (sets self._jmpSelfDetected like emulate)
--   "io"      : an I/O write requested DMA halt / IRQ / NMI
--   "sp"      : SP >= spEntry (NMI handler returned), when spEntry is given
--   "stoppc"  : PC reached stopA / stopB (checked before each instruction)
-- Registers/flags are kept in locals and written back on exit. Pending
-- interrupts at entry are handled by the original CPU:emulate().

local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local lshift, rshift = bit.lshift, bit.rshift

local function LOAD(cpu, addr) return cpu:load(addr) end
local NONE = {}
-- operand reads of I/O: tell the PPU how many CPU cycles of the batch have
-- run, so mid-line reads ($2004, $2002) see the right dot
local function LOADC(cpu, addr, c) cpu._batchCycles = c; cpu._ioCount = cpu._ioCount + 1; local v = cpu:load(addr); cpu._batchCycles = 0; return v end
-- I/O writes also report their cycle within the batch (APU capture timestamps)
local function STORE(cpu, addr, v, c) cpu._batchCycles = c; cpu:write(addr, v); cpu._batchCycles = 0 end

]]

local DEFINED = {}
for op = 0, 255 do if cases[op] then DEFINED[#DEFINED + 1] = op end end
local TREE = wtree(DEFINED, 2)

-- full = CPU:run (legacy NMI handler: instruction limit, stop PCs, SP exit);
-- lean = CPU:runLine (main loop: budget only)
local function variant(full)
    local o = {}
    local function add(x) o[#o + 1] = x end
    if full then
        add("function CPU:run(budget, maxInstr, spEntry, stopA, stopB)")
    else
        add("function CPU:runLine(budget)")
    end
    add([[
    local cycles, instrs = 0, 0
    if self.nmiRaised or self.irqRequested then
        local nmi = self.nmiRaised
        cycles = self:emulate()
        if not nmi then instrs = 1 end
        if self._jmpSelfDetected then return cycles, instrs, "jmpself" end
        if self.cyclesToHalt > 0 then return cycles, instrs, "io" end]])
    if full then add([[        if spEntry and self.REG_SP >= spEntry then return cycles, instrs, "sp" end]]) end
    add([[
    end
    local c0 = cycles
    local mem, pg = self.mem, self.prgPages
    local A, X, Y, PC, SP = self.REG_ACC, self.REG_X, self.REG_Y, self.REG_PC, self.REG_SP
    local C, Z, I, D = self.F_CARRY, self.F_ZERO, self.F_INTERRUPT, self.F_DECIMAL
    local B, U, V, N = self.F_BRK, self.F_NOTUSED, self.F_OVERFLOW, self.F_SIGN
    local reason = "budget"
    local io, jmpself = false, false
    if not self._ioCount then self._ioCount = 0 end
    local lw = -1
    local bT, bI, bO, bA, bX, bY, bS, bC, bZ, bN, bV, bF, bD = -1
    local jT, jI, jO, jA, jX, jY, jS, jC, jZ, jN, jV, jF, jD = -1
    while cycles < budget do]])
    if full then
        add([[
        if instrs >= maxInstr then reason = "count"; break end
        if PC == stopA or PC == stopB then reason = "stoppc"; break end]])
    end
    add([[
        local po = PC % 8192
        local pt = pg[PC - po]
        local op = (pt and pt[po]) or LOAD(self, PC)
        local cyc]])
    add(TREE)
    add([[
        cycles = cycles + cyc
        instrs = instrs + 1
        if jmpself or io then
            if jmpself then
                self._jmpSelfDetected = true
                reason = "jmpself"
                break
            end
            io = false
            if self.cyclesToHalt > 0 or self.irqRequested or self.nmiRaised then reason = "io"; break end
        end]])
    if full then add([[        if spEntry and SP >= spEntry then reason = "sp"; break end]]) end
    add([[
    end
    self.REG_ACC, self.REG_X, self.REG_Y, self.REG_PC, self.REG_SP = A, X, Y, PC, SP
    self.F_CARRY, self.F_ZERO, self.F_INTERRUPT, self.F_DECIMAL = C, Z, I, D
    self.F_BRK, self.F_NOTUSED, self.F_OVERFLOW, self.F_SIGN = B, U, V, N
    self._cpuCycleBase = self._cpuCycleBase + (cycles - c0)
    return cycles, instrs, reason
end
]])
    return table.concat(o, "\n")
end
out[#out + 1] = variant(true)
out[#out + 1] = "-- CPU:runLine(budget): CPU:run for the main loop, without the instruction\n-- limit, stop PCs and SP exit (fewer checks per instruction)."
out[#out + 1] = variant(false)

local path = ADDON .. "/Core/CPURun_Generated.lua"
local f = assert(io.open(path, "wb"))
f:write(table.concat(out, "\n"))
f:close()
print("wrote " .. path)
