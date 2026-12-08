--!strict
-- A small streaming XML scanner for OOXML parts. It walks the text once,
-- calling `open(name, attrs)`, `text(s)` and `close(name)` in document order.
-- Element and attribute names are reduced to their local part (the namespace
-- prefix is dropped), and character/entity references are decoded.

local M = {}

export type Callbacks = {
	open: (name: string, attrs: { [string]: string }) -> (),
	text: (s: string) -> (),
	close: (name: string) -> (),
}

local function localname(name: string): string
	local c = string.find(name, ":", 1, true)
	if c then
		return string.sub(name, c + 1)
	end
	return name
end

-- Decodes the five predefined entities and numeric character references.
local function decode(s: string): string
	if string.find(s, "&", 1, true) == nil then
		return s
	end
	local out: { string } = {}
	local i = 1
	local n = #s
	while true do
		local amp = string.find(s, "&", i, true)
		if amp == nil then
			out[#out + 1] = string.sub(s, i)
			break
		end
		out[#out + 1] = string.sub(s, i, amp - 1)
		local semi = string.find(s, ";", amp + 1, true)
		if semi == nil then
			out[#out + 1] = "&"
			i = amp + 1
		else
			local body = string.sub(s, amp + 1, semi - 1)
			if body == "amp" then
				out[#out + 1] = "&"
			elseif body == "lt" then
				out[#out + 1] = "<"
			elseif body == "gt" then
				out[#out + 1] = ">"
			elseif body == "quot" then
				out[#out + 1] = '"'
			elseif body == "apos" then
				out[#out + 1] = "'"
			else
				local code: number? = nil
				local prefix = string.sub(body, 1, 2)
				if prefix == "#x" or prefix == "#X" then
					code = tonumber(string.sub(body, 3), 16)
				elseif string.sub(body, 1, 1) == "#" then
					code = tonumber(string.sub(body, 2), 10)
				end
				if code and code >= 0 and code <= 0x10FFFF and not (code >= 0xD800 and code <= 0xDFFF) then
					out[#out + 1] = utf8.char(code)
				else
					out[#out + 1] = "&" .. body .. ";" -- keep unknown references as written
				end
			end
			i = semi + 1
		end
	end
	return table.concat(out)
end

local function is_space(c: string): boolean
	return c == " " or c == "\t" or c == "\r" or c == "\n"
end

-- Reads an XML name starting at `i`, stopping before whitespace, `>`, `/` or `=`.
local function read_name(s: string, i: number): (string, number)
	local n = #s
	local start = i
	while i <= n do
		local c = string.sub(s, i, i)
		if is_space(c) or c == ">" or c == "/" or c == "=" then
			break
		end
		i += 1
	end
	return string.sub(s, start, i - 1), i
end

local function scan(src: string, cb: Callbacks)
	local n = #src
	local i = 1
	if string.sub(src, 1, 3) == "\239\187\191" then
		i = 4 -- UTF-8 byte order mark
	end

	while i <= n do
		local lt = string.find(src, "<", i, true)
		if lt == nil then
			local tail = string.sub(src, i)
			if tail ~= "" then
				cb.text(decode(tail))
			end
			break
		end
		if lt > i then
			cb.text(decode(string.sub(src, i, lt - 1)))
		end

		local c = string.sub(src, lt + 1, lt + 1)
		if c == "" then
			break
		elseif c == "/" then
			local name, after = read_name(src, lt + 2)
			local gt = string.find(src, ">", after, true)
			cb.close(localname(name))
			i = (gt or n) + 1
		elseif c == "?" then
			local gt = string.find(src, "?>", lt + 2, true)
			i = (gt or n) + 2
		elseif c == "!" then
			if string.sub(src, lt + 2, lt + 3) == "--" then
				local gt = string.find(src, "-->", lt + 4, true)
				i = (gt or n) + 3
			elseif string.sub(src, lt + 2, lt + 10) == "[CDATA[" then
				local gt = string.find(src, "]]>", lt + 9, true)
				cb.text(string.sub(src, lt + 9, (gt or n) - 1))
				i = (gt or n) + 3
			else
				local gt = string.find(src, ">", lt + 2, true)
				i = (gt or n) + 1
			end
		else
			local name, after = read_name(src, lt + 1)
			local attrs: { [string]: string } = {}
			local selfclose = false
			local p = after
			while true do
				while p <= n and is_space(string.sub(src, p, p)) do
					p += 1
				end
				local cc = string.sub(src, p, p)
				if cc == ">" then
					p += 1
					break
				elseif cc == "/" and string.sub(src, p + 1, p + 1) == ">" then
					selfclose = true
					p += 2
					break
				elseif cc == "" then
					break
				else
					local aname, aafter = read_name(src, p)
					p = aafter
					while p <= n and is_space(string.sub(src, p, p)) do
						p += 1
					end
					local aval: string? = ""
					if string.sub(src, p, p) == "=" then
						p += 1
						while p <= n and is_space(string.sub(src, p, p)) do
							p += 1
						end
						local q = string.sub(src, p, p)
						if q == '"' or q == "'" then
							local eq = string.find(src, q, p + 1, true)
							aval = string.sub(src, p + 1, (eq or n + 1) - 1)
							p = (eq or n + 1) + 1
						else
							local vs = p
							while p <= n and not is_space(string.sub(src, p, p)) and string.sub(src, p, p) ~= ">" do
								p += 1
							end
							aval = string.sub(src, vs, p - 1)
						end
					end
					attrs[localname(aname)] = decode(aval)
				end
			end
			local ln = localname(name)
			cb.open(ln, attrs)
			if selfclose then
				cb.close(ln)
			end
			i = p
		end
	end
end

M.scan = scan
M.decode = decode

return M
