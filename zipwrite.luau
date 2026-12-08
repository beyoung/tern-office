--!strict
-- Writes a ZIP archive from scratch, storing every entry uncompressed
-- (method 0). Used to save edits back into an OOXML package; storing is
-- correct and dependency-free (no DEFLATE compressor needed), at the cost of
-- a larger file.

local bit32 = bit32

local M = {}

local CRC: { number } = {}
for i = 0, 255 do
	local c = i
	for _ = 1, 8 do
		if bit32.band(c, 1) == 1 then
			c = bit32.bxor(0xEDB88320, bit32.rshift(c, 1))
		else
			c = bit32.rshift(c, 1)
		end
	end
	CRC[i] = c
end

local function crc32(s: string): number
	local c = 0xFFFFFFFF
	for i = 1, #s do
		local idx = bit32.bxor(bit32.band(c, 0xFF), string.byte(s, i))
		c = bit32.bxor(CRC[idx], bit32.rshift(c, 8))
	end
	return bit32.bxor(c, 0xFFFFFFFF)
end

local function u16le(n: number): string
	return string.char(bit32.band(n, 0xFF), bit32.band(bit32.rshift(n, 8), 0xFF))
end

local function u32le(n: number): string
	return string.char(
		bit32.band(n, 0xFF),
		bit32.band(bit32.rshift(n, 8), 0xFF),
		bit32.band(bit32.rshift(n, 16), 0xFF),
		bit32.band(bit32.rshift(n, 24), 0xFF)
	)
end

-- `entries` is `{ { name, data }, ... }`; returns the archive bytes.
local function build(entries: { { name: string, data: string } }): string
	local locals: { string } = {}
	local central: { string } = {}
	local offset = 0
	for _, e in entries do
		local crc = crc32(e.data)
		local n = #e.data
		local name = e.name
		local header = "PK\3\4"
			.. u16le(20) -- version needed
			.. u16le(0) -- flags
			.. u16le(0) -- method 0: stored
			.. u16le(0) -- mod time
			.. u16le(0) -- mod date
			.. u32le(crc)
			.. u32le(n)
			.. u32le(n)
			.. u16le(#name)
			.. u16le(0) -- extra length
			.. name
		locals[#locals + 1] = header .. e.data
		central[#central + 1] = "PK\1\2"
			.. u16le(20) -- version made by
			.. u16le(20) -- version needed
			.. u16le(0) -- flags
			.. u16le(0) -- method
			.. u16le(0) -- mod time
			.. u16le(0) -- mod date
			.. u32le(crc)
			.. u32le(n)
			.. u32le(n)
			.. u16le(#name)
			.. u16le(0) -- extra
			.. u16le(0) -- comment
			.. u16le(0) -- disk start
			.. u16le(0) -- internal attrs
			.. u32le(0) -- external attrs
			.. u32le(offset)
			.. name
		offset += #header + n
	end
	local cd = table.concat(central)
	local eocd = "PK\5\6"
		.. u16le(0) -- disk
		.. u16le(0) -- central dir disk
		.. u16le(#entries)
		.. u16le(#entries)
		.. u32le(#cd)
		.. u32le(offset)
		.. u16le(0) -- comment length
	return table.concat(locals) .. cd .. eocd
end

M.build = build
M.crc32 = crc32

return M
