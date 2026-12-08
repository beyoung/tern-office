--!strict
-- A minimal ZIP reader for OOXML packages: parses the central directory and
-- inflates individual entries on demand. Only stored (method 0) and deflated
-- (method 8) entries are supported, which covers everything Office writes.

local inflate = require("./inflate")

local M = {}

export type Entry = { name: string, method: number, csize: number, usize: number }
export type Zip = {
	list: (self: any) -> { Entry },
	has: (self: any, name: string) -> boolean,
	read: (self: any, name: string, max_out: number?) -> string,
}

local function u16(s: string, i: number): number
	return string.byte(s, i) + string.byte(s, i + 1) * 256
end

local function u32(s: string, i: number): number
	return string.byte(s, i) + string.byte(s, i + 1) * 256 + string.byte(s, i + 2) * 65536 + string.byte(s, i + 3) * 16777216
end

-- Finds the End of Central Directory signature "PK\x05\x06" (0x06054b50),
-- scanning back from the end over the possible 64 KiB comment.
local function find_eocd(data: string): number
	local n = #data
	local start = math.max(1, n - 22 - 65535)
	for i = n - 21, start, -1 do
		if string.byte(data, i) == 0x50
			and string.byte(data, i + 1) == 0x4B
			and string.byte(data, i + 2) == 0x05
			and string.byte(data, i + 3) == 0x06 then
			return i
		end
	end
	error("zip: end of central directory not found (not a zip archive?)")
end

local function open(data: string): Zip
	local eocd = find_eocd(data)
	local count = u16(data, eocd + 10)
	local cd_offset = u32(data, eocd + 16)
	if count == 0xFFFF or cd_offset == 0xFFFFFFFF then
		error("zip: ZIP64 archives are not supported")
	end

	local entries: { Entry } = {}
	local full: { [string]: { method: number, csize: number, usize: number, offset: number } } = {}
	local p = cd_offset + 1

	for _ = 1, count do
		if u32(data, p) ~= 0x02014b50 then
			error("zip: bad central directory entry")
		end
		local flags = u16(data, p + 8)
		local method = u16(data, p + 10)
		local csize = u32(data, p + 20)
		local usize = u32(data, p + 24)
		local name_len = u16(data, p + 28)
		local extra_len = u16(data, p + 30)
		local comment_len = u16(data, p + 32)
		local offset = u32(data, p + 42)
		local name = string.sub(data, p + 46, p + 45 + name_len)
		if csize == 0xFFFFFFFF or usize == 0xFFFFFFFF or offset == 0xFFFFFFFF then
			error("zip: ZIP64 entries are not supported")
		end
		if bit32.band(flags, 1) == 1 then
			error("zip: encrypted entries are not supported")
		end
		table.insert(entries, { name = name, method = method, csize = csize, usize = usize })
		full[name] = { method = method, csize = csize, usize = usize, offset = offset }
		p = p + 46 + name_len + extra_len + comment_len
	end

	local function read(name: string, max_out: number?): string
		local e = full[name]
		if e == nil then
			error("zip: no entry named " .. name)
		end
		if max_out and e.usize > max_out then
			error("zip: entry " .. name .. " expands to " .. e.usize .. " bytes, over the " .. max_out .. "-byte limit")
		end
		local lp = e.offset + 1
		if u32(data, lp) ~= 0x04034b50 then
			error("zip: bad local file header for " .. name)
		end
		local lname_len = u16(data, lp + 26)
		local lextra_len = u16(data, lp + 28)
		local start = lp + 30 + lname_len + lextra_len
		local cdata = string.sub(data, start, start + e.csize - 1)
		if e.method == 0 then
			return cdata
		elseif e.method == 8 then
			return inflate.inflate(cdata, max_out)
		else
			error("zip: unsupported compression method " .. e.method .. " for " .. name)
		end
	end

	return {
		list = function()
			return entries
		end,
		has = function(_self, name)
			return full[name] ~= nil
		end,
		read = function(_self, name, max_out)
			return read(name, max_out)
		end,
	}
end

M.open = open

return M
