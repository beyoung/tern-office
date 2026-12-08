--!strict
-- WordprocessingML: reads a document into ordered blocks (paragraphs with
-- styled runs, tables, inline images) and rewrites paragraphs back into the
-- package when the user saves edits to a text-only document.

local xml = require("./xml")
local zipwrite = require("./zipwrite")

local M = {}

export type Run = { text: string, bold: boolean?, italic: boolean? }
export type Block =
	| { kind: "p", runs: { Run }, heading: boolean? }
	| { kind: "table", rows: { { string } }, header: boolean? }
	| { kind: "image", data: string, mime: string, w: number?, h: number?, alt: string? }
export type Section = { title: string, mode: string, blocks: { Block }?, rows: { { string } }?, note: string? }
export type Doc = { kind: string, sections: { Section } }

-- Caps so a large document does not produce an unbounded view.
local MAX_BLOCKS = 4000
local MAX_TABLE_ROWS = 400
local MAX_TABLE_COLS = 40

local function pct(s: string): string
	if string.find(s, "%%", 1, true) == nil then
		return s
	end
	return (string.gsub(s, "%%(%x%x)", function(h)
		return string.char(tonumber(h, 16) :: number)
	end))
end

local function resolve_media(target: string): string
	target = pct(target)
	if string.sub(target, 1, 1) == "/" then
		return string.sub(target, 2)
	end
	return "word/" .. target
end

local MIME: { [string]: string } = {
	png = "image/png",
	jpg = "image/jpeg",
	jpeg = "image/jpeg",
	gif = "image/gif",
	webp = "image/webp",
	bmp = "image/bmp",
}

local function mime_of(path: string): string?
	local ext = string.lower(string.match(path, "%.([^.]+)$") or "")
	return MIME[ext]
end

-- EMU (914400 per inch) to CSS px (96 per inch).
local function emu_to_px(v: number?): number?
	if v == nil or v <= 0 then
		return nil
	end
	return math.floor(v / 9525 + 0.5)
end

local function is_heading_style(style: string?): boolean
	if style == nil then
		return false
	end
	return string.find(style, "Heading", 1, true) ~= nil or style == "Title" or style == "Subtitle"
end

-- A run is bold/italic unless its property says "0"/"false".
local function flag(attrs: { [string]: string }): boolean
	local v = attrs.val
	return v ~= "0" and v ~= "false" and v ~= "off"
end

local function extract(zip: any): Doc
	local data = zip:read("word/document.xml")

	local rels: { [string]: string } = {}
	if zip:has("word/_rels/document.xml.rels") then
		xml.scan(zip:read("word/_rels/document.xml.rels"), {
			open = function(name, attrs)
				if name == "Relationship" then
					rels[attrs.Id] = attrs.Target
				end
			end,
			text = function(_s) end,
			close = function(_name) end,
		})
	end

	local blocks: { Block } = {}
	local stack: { any } = {}
	local function top(): any
		return stack[#stack]
	end
	local function nearest_p(): any
		for i = #stack, 1, -1 do
			if stack[i].t == "p" then
				return stack[i]
			end
		end
		return nil
	end
	local function pop(t: string): any
		local item = stack[#stack]
		stack[#stack] = nil
		return item
	end

	local function add_image(p: any, rid: string?)
		if rid == nil then
			return
		end
		local target = rels[rid]
		if target == nil then
			return
		end
		local path = resolve_media(target)
		local mime = mime_of(path)
		if mime == nil or not zip:has(path) then
			return
		end
		blocks[#blocks + 1] = { kind = "image", entry = path, mime = mime, w = emu_to_px(p.draw_w), h = emu_to_px(p.draw_h) }
	end

	xml.scan(data, {
		open = function(name, attrs)
			if name == "tbl" then
				stack[#stack + 1] = { t = "tbl", rows = {} }
			elseif name == "tr" then
				stack[#stack + 1] = { t = "tr", cells = {} }
			elseif name == "tc" then
				stack[#stack + 1] = { t = "tc", buf = {} }
			elseif name == "p" then
				stack[#stack + 1] = { t = "p", runs = {}, style = nil, run = nil, in_t = false, tbuf = {}, draw_w = nil, draw_h = nil, draws = {} }
			elseif name == "pStyle" then
				local p = nearest_p()
				if p then
					p.style = attrs.val
				end
			elseif name == "r" then
				local p = nearest_p()
				if p then
					p.run = {}
				end
			elseif name == "b" then
				local p = nearest_p()
				if p and p.run then
					p.run.bold = flag(attrs)
				end
			elseif name == "i" then
				local p = nearest_p()
				if p and p.run then
					p.run.italic = flag(attrs)
				end
			elseif name == "t" then
				local p = nearest_p()
				if p then
					p.in_t = true
					p.tbuf = {}
				end
			elseif name == "tab" then
				local p = nearest_p()
				if p then
					p.runs[#p.runs + 1] = { text = "\t", bold = p.run and p.run.bold, italic = p.run and p.run.italic }
				end
			elseif name == "br" or name == "cr" then
				local p = nearest_p()
				if p then
					p.runs[#p.runs + 1] = { text = "\n" }
				end
			elseif name == "drawing" then
				local p = nearest_p()
				if p then
					p.draws[#p.draws + 1] = {}
				end
			elseif name == "extent" then
				local p = nearest_p()
				if p and #p.draws > 0 then
					p.draw_w = tonumber(attrs.cx)
					p.draw_h = tonumber(attrs.cy)
				end
			elseif name == "blip" or name == "imagedata" then
				local p = nearest_p()
				if p then
					p.pending_rid = attrs.embed or attrs.id
				end
			end
		end,
		text = function(s)
			local p = nearest_p()
			if p and p.in_t then
				p.tbuf[#p.tbuf + 1] = s
			end
		end,
		close = function(name)
			if name == "t" then
				local p = nearest_p()
				if p and p.in_t then
					local text = table.concat(p.tbuf)
					p.runs[#p.runs + 1] = { text = text, bold = p.run and p.run.bold, italic = p.run and p.run.italic }
					p.in_t = false
				end
			elseif name == "r" then
				local p = nearest_p()
				if p then
					p.run = nil
				end
			elseif name == "drawing" then
				local p = nearest_p()
				if p and #p.draws > 0 then
					p.draws[#p.draws] = { rid = p.pending_rid, w = p.draw_w, h = p.draw_h }
					p.pending_rid = nil
				end
			elseif name == "p" then
				local p = pop("p")
				local parent = top()
				if parent and parent.t == "tc" then
					local parts: { string } = {}
					for _, r in p.runs do
						parts[#parts + 1] = r.text
					end
					local text = table.concat(parts)
					if text ~= "" then
						parent.buf[#parent.buf + 1] = text
					end
				else
					local parts: { string } = {}
					local has = false
					for _, r in p.runs do
						parts[#parts + 1] = r.text
						if r.text ~= "" then
							has = true
						end
					end
					local text = table.concat(parts)
					if has and #blocks < MAX_BLOCKS then
						blocks[#blocks + 1] = { kind = "p", runs = p.runs, heading = is_heading_style(p.style) }
					end
					for _, d in p.draws do
						if #blocks < MAX_BLOCKS then
							local saved_w, saved_h = p.draw_w, p.draw_h
							p.draw_w, p.draw_h = d.w, d.h
							add_image(p, d.rid)
							p.draw_w, p.draw_h = saved_w, saved_h
						end
					end
				end
			elseif name == "tc" then
				local c = pop("tc")
				local row = top()
				if row and row.t == "tr" then
					local text = table.concat(c.buf, " ")
					row.cells[#row.cells + 1] = text
				end
			elseif name == "tr" then
				local r = pop("tr")
				local tbl = top()
				if tbl and tbl.t == "tbl" then
					tbl.rows[#tbl.rows + 1] = r.cells
				end
			elseif name == "tbl" then
				local tbl = pop("tbl")
				local parent = top()
				if parent and parent.t == "tc" then
					for _, row in ipairs(tbl.rows) do
						parent.buf[#parent.buf + 1] = table.concat(row, " | ")
					end
				else
					-- keep the grid rectangular, capped
					local ncols = 0
					for _, row in ipairs(tbl.rows) do
						if #row > ncols then
							ncols = #row
						end
					end
					ncols = math.min(ncols, MAX_TABLE_COLS)
					local nrows = math.min(#tbl.rows, MAX_TABLE_ROWS)
					local rows: { { string } } = {}
					for i = 1, nrows do
						local line: { string } = {}
						for c = 1, ncols do
							line[c] = tbl.rows[i][c] or ""
						end
						rows[i] = line
					end
					if #blocks < MAX_BLOCKS then
						blocks[#blocks + 1] = { kind = "table", rows = rows }
					end
				end
			end
		end,
	})

	if #blocks == 0 then
		blocks[#blocks + 1] = { kind = "p", runs = { { text = "(empty document)" } } }
	end
	return { kind = "docx", sections = { { title = "Document", mode = "text", blocks = blocks } } }
end

-- ---- rewriting (save edits) ----

local function escape_xml(s: string): string
	s = string.gsub(s, "&", "&amp;")
	s = string.gsub(s, "<", "&lt;")
	s = string.gsub(s, ">", "&gt;")
	return s
end

local function find_tag(src: string, name: string, from: number): number?
	local i = from
	while true do
		local s = string.find(src, "<" .. name, i, true)
		if s == nil then
			return nil
		end
		local after = string.sub(src, s + #name + 1, s + #name + 1)
		if after == ">" or after == " " or after == "\t" or after == "\r" or after == "\n" or after == "/" then
			return s
		end
		i = s + 1
	end
end

local function body_span(data: string): (number, number)
	local s = find_tag(data, "w:body", 1)
	if s == nil then
		error("docx: no <w:body>")
	end
	local gt = string.find(data, ">", s, true)
	if gt == nil then
		error("docx: malformed <w:body>")
	end
	local close = string.find(data, "</w:body>", gt, true)
	if close == nil then
		error("docx: unterminated <w:body>")
	end
	return gt + 1, close - 1
end

local function split_body(content: string): { { kind: string, xml: string, ppr: string? } }
	local items: { { kind: string, xml: string, ppr: string? } } = {}
	local i = 1
	local n = #content
	while i <= n do
		local s = find_tag(content, "w:p", i)
		if s == nil then
			items[#items + 1] = { kind = "other", xml = string.sub(content, i) }
			break
		end
		if s > i then
			items[#items + 1] = { kind = "other", xml = string.sub(content, i, s - 1) }
		end
		local gt = string.find(content, ">", s, true)
		local close = string.find(content, "</w:p>", gt, true)
		if close == nil then
			error("docx: unterminated paragraph")
		end
		local px = string.sub(content, s, close + 5)
		local ppr: string? = nil
		local ps = find_tag(px, "w:pPr", 1)
		if ps then
			local pe = string.find(px, "</w:pPr>", ps, true)
			if pe then
				ppr = string.sub(px, ps, pe + 7)
			end
		end
		items[#items + 1] = { kind = "p", xml = px, ppr = ppr }
		i = close + 6
	end
	return items
end

local function rewrite(zip: any, lines: { string }): string
	local data = zip:read("word/document.xml")
	local body_start, body_end = body_span(data)
	local content = string.sub(data, body_start, body_end)
	local items = split_body(content)

	local pprs: { string? } = {}
	local tail: { string } = {}
	for _, it in ipairs(items) do
		if it.kind == "p" then
			pprs[#pprs + 1] = it.ppr
		else
			if string.find(it.xml, "<w:tbl", 1, true) or string.find(it.xml, "<w:sdt", 1, true) then
				error("docx: editing documents with tables or content controls is not supported")
			end
			if string.gsub(it.xml, "%s+", "") ~= "" then
				tail[#tail + 1] = it.xml
			end
		end
	end

	local out: { string } = {}
	for i, line in ipairs(lines) do
		local ppr = pprs[i] or ""
		out[#out + 1] = '<w:p>' .. ppr .. '<w:r><w:t xml:space="preserve">' .. escape_xml(line) .. "</w:t></w:r></w:p>"
	end
	out[#out + 1] = table.concat(tail)

	local new_doc = string.sub(data, 1, body_start - 1) .. table.concat(out) .. string.sub(data, body_end + 1)

	local entries: { { name: string, data: string } } = {}
	for _, e in zip:list() do
		if e.name == "word/document.xml" then
			entries[#entries + 1] = { name = e.name, data = new_doc }
		else
			entries[#entries + 1] = { name = e.name, data = zip:read(e.name) }
		end
	end
	return zipwrite.build(entries)
end

M.extract = extract
M.rewrite = rewrite

return M
