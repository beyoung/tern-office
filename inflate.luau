--!strict
-- DEFLATE (RFC 1951) decompression in pure Luau, for the raw-deflate entries
-- of OOXML packages (ZIP method 8; no zlib wrapper). Raises on corrupt input.

local bit32 = bit32

local M = {}

local MAXBITS = 15
local WINSIZE = 32768

-- Length codes 257..285, indexed by code - 257 (0..28).
local LEN_BASE = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
local LEN_EXTRA = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }

-- Distance codes 0..29.
local DIST_BASE = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
local DIST_EXTRA = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }

-- Order in which code-length code lengths appear in a dynamic header.
local CL_ORDER = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }

type Tree = { z: { number }, o: { number }, sym: { number } }

-- Builds a canonical Huffman decode tree from code lengths. `lengths[i]` is
-- the code length of symbol `i - 1`. Internal nodes carry `sym = -1` and
-- children in `z`/`o`; leaves carry `sym >= 0`. Node 1 is the root.
local function build_tree(lengths: { number }): Tree
	local count: { number } = {}
	for i = 1, MAXBITS do
		count[i] = 0
	end
	for i = 1, #lengths do
		local l = lengths[i]
		if l ~= 0 then
			count[l] += 1
		end
	end

	-- Over-subscription check: a prefix code cannot claim more than 2^bits leaves.
	local left = 1
	for bits = 1, MAXBITS do
		left = left * 2 - count[bits]
		if left < 0 then
			error("inflate: over-subscribed huffman code")
		end
	end

	-- next_code[len] is the first canonical code of that length.
	local next_code: { number } = {}
	local code = 0
	for bits = 1, MAXBITS do
		code = (code + (count[bits - 1] or 0)) * 2
		next_code[bits] = code
	end

	local z: { number } = { 0 }
	local o: { number } = { 0 }
	local sym: { number } = { -1 }
	local function newnode(): number
		z[#z + 1] = 0
		o[#o + 1] = 0
		sym[#sym + 1] = -1
		return #z
	end

	for i = 1, #lengths do
		local l = lengths[i]
		if l ~= 0 then
			local c = next_code[l]
			next_code[l] = c + 1
			local node = 1
			for b = l - 1, 0, -1 do
				if bit32.extract(c, b, 1) == 0 then
					local child = z[node]
					if child == 0 then
						child = newnode()
						z[node] = child
					end
					node = child
				else
					local child = o[node]
					if child == 0 then
						child = newnode()
						o[node] = child
					end
					node = child
				end
			end
			sym[node] = i - 1
		end
	end

	return { z = z, o = o, sym = sym }
end

local function make_fixed(): (Tree, Tree)
	local lit: { number } = {}
	for i = 1, 288 do
		if i <= 144 then
			lit[i] = 8
		elseif i <= 256 then
			lit[i] = 9
		elseif i <= 280 then
			lit[i] = 7
		else
			lit[i] = 8
		end
	end
	local dist: { number } = {}
	for i = 1, 32 do
		dist[i] = 5
	end
	return build_tree(lit), build_tree(dist)
end

-- Decompresses `src` (raw DEFLATE). `max_out` caps the output in bytes
-- (default 64 MiB) as a guard against decompression bombs.
local function inflate(src: string, max_out: number?): string
	local maxout = max_out or (64 * 1024 * 1024)
	local n = #src
	local pos = 1
	local bitbuf = 0
	local bitcnt = 0

	local function readbyte(): number
		if pos > n then
			error("inflate: unexpected end of stream")
		end
		local b = string.byte(src, pos)
		pos += 1
		return b
	end

	local function needbits(k: number)
		while bitcnt < k do
			bitbuf = bitbuf + bit32.lshift(readbyte(), bitcnt)
			bitcnt += 8
		end
	end

	local function bits(k: number): number
		needbits(k)
		local v = bit32.band(bitbuf, bit32.lshift(1, k) - 1)
		bitbuf = bit32.rshift(bitbuf, k)
		bitcnt -= k
		return v
	end

	-- Output: finalized chunks plus a growing current chunk, with a 32 KiB
	-- ring buffer for back-references.
	local CHUNK = 4096
	local out: { string } = {}
	local cur: { number } = {}
	local total = 0
	local win: { number } = {}

	local function put(b: number)
		if total >= maxout then
			error("inflate: output exceeds " .. maxout .. " bytes")
		end
		total += 1
		win[(total - 1) % WINSIZE + 1] = b
		cur[#cur + 1] = b
		if #cur == CHUNK then
			out[#out + 1] = string.char(table.unpack(cur))
			cur = {}
		end
	end

	local function copy(dist: number, len: number)
		if dist > total then
			error("inflate: distance " .. dist .. " beyond output")
		end
		for _ = 1, len do
			-- `total` advances with each put, so `total - dist` is the source
			-- byte for the current write, including overlapping matches.
			put(win[(total - dist) % WINSIZE + 1])
		end
	end

	local function finish(): string
		if #cur > 0 then
			out[#out + 1] = string.char(table.unpack(cur))
			cur = {}
		end
		return table.concat(out)
	end

	local function decode(tree: Tree): number
		local z = tree.z
		local o = tree.o
		local s = tree.sym
		local node = 1
		while s[node] < 0 do
			node = if bits(1) == 0 then z[node] else o[node]
			if node == 0 then
				error("inflate: invalid huffman code")
			end
		end
		return s[node]
	end

	local fixed_lit, fixed_dist = make_fixed()

	local function decode_block(lit: Tree, dist_tree: Tree)
		while true do
			local sym = decode(lit)
			if sym < 256 then
				put(sym)
			elseif sym == 256 then
				return
			else
				local lcode = sym - 257
				local len = LEN_BASE[lcode + 1] + bits(LEN_EXTRA[lcode + 1])
				local dcode = decode(dist_tree)
				local dist = DIST_BASE[dcode + 1] + bits(DIST_EXTRA[dcode + 1])
				copy(dist, len)
			end
		end
	end

	local function read_dynamic(): (Tree, Tree)
		local hlit = bits(5) + 257
		local hdist = bits(5) + 1
		local hclen = bits(4) + 4

		local cl_lengths: { number } = {}
		for i = 1, 19 do
			cl_lengths[i] = 0
		end
		for i = 1, hclen do
			cl_lengths[CL_ORDER[i] + 1] = bits(3)
		end
		local cl_tree = build_tree(cl_lengths)

		local total = hlit + hdist
		local lengths: { number } = {}
		local i = 1
		local prev = 0
		while i <= total do
			local sym = decode(cl_tree)
			if sym < 16 then
				lengths[i] = sym
				prev = sym
				i += 1
			elseif sym == 16 then
				local rep = bits(2) + 3
				for _ = 1, rep do
					lengths[i] = prev
					i += 1
				end
			elseif sym == 17 then
				local rep = bits(3) + 3
				for _ = 1, rep do
					lengths[i] = 0
					i += 1
				end
			elseif sym == 18 then
				local rep = bits(7) + 11
				for _ = 1, rep do
					lengths[i] = 0
					i += 1
				end
			end
		end
		if i > total + 1 then
			error("inflate: code lengths repeat past the end")
		end

		local lit_lengths: { number } = {}
		for j = 1, 288 do
			lit_lengths[j] = 0
		end
		for j = 1, hlit do
			lit_lengths[j] = lengths[j]
		end
		local dist_lengths: { number } = {}
		for j = 1, 32 do
			dist_lengths[j] = 0
		end
		for j = 1, hdist do
			dist_lengths[j] = lengths[hlit + j]
		end

		return build_tree(lit_lengths), build_tree(dist_lengths)
	end

	while true do
		local bfinal = bits(1)
		local btype = bits(2)
		if btype == 0 then
			-- Stored block: skip to the next byte boundary, then copy raw bytes.
			bitbuf = 0
			bitcnt = 0
			local len = readbyte() + bit32.lshift(readbyte(), 8)
			local nlen = readbyte() + bit32.lshift(readbyte(), 8)
			if bit32.bxor(len, nlen) ~= 0xFFFF then
				error("inflate: stored block length mismatch")
			end
			for _ = 1, len do
				put(readbyte())
			end
		elseif btype == 1 then
			decode_block(fixed_lit, fixed_dist)
		elseif btype == 2 then
			local lit, dist = read_dynamic()
			decode_block(lit, dist)
		else
			error("inflate: invalid block type " .. btype)
		end
		if bfinal == 1 then
			break
		end
	end

	return finish()
end

M.inflate = inflate

return M
