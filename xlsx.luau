--!strict
-- SpreadsheetML: reads worksheets from `xl/workbook.xml` and each sheet's
-- cells, and rewrites a sheet's `<sheetData>` when the user saves edits.

local xml = require("./xml")
local zipwrite = require("./zipwrite")

local M = {}

export type Section = { title: string, mode: string, lines: { { text: string, heading: boolean } }?, rows: { { string } }?, note: string? }
export type Doc = { kind: string, sections: { Section } }

-- Extraction caps: a stray cell at XFD1048576 must not blow up.
local MAX_ROW = 2000
local MAX_COL = 52

local function pct(s: string): string
	if string.find(s, "%%", 1, true) == nil then
		return s
	end
	return (string.gsub(s, "%%(%x%x)", function(h)
		return string.char(tonumber(h, 16) :: number)
	end))
end

-- Resolves an OPC relationship target to a zip entry path.
local function resolve(base: string, target: string): string
	target = pct(target)
	if string.sub(target, 1, 1) == "/" then
		return string.sub(target, 2)
	end
	return base .. target
end

-- Column letters ("AB") to 1-based index.
local function col_index(ref: string): number
	local letters = string.match(ref, "^%a+") or ""
	local n = 0
	for i = 1, #letters do
		n = n * 26 + (string.byte(letters, i) - 64)
	end
	return n
end

-- 1-based index to column letters.
local function col_name(n: number): string
	local s: { string } = {}
	while n > 0 do
		table.insert(s, 1, string.char(65 + (n - 1) % 26))
		n = math.floor((n - 1) / 26)
	end
	return table.concat(s)
end

local function escape_xml(s: string): string
	s = string.gsub(s, "&", "&amp;")
	s = string.gsub(s, "<", "&lt;")
	s = string.gsub(s, ">", "&gt;")
	return s
end

-- Sheet names and their zip paths, in workbook order.
local function sheet_entries(zip: any): { { name: string, path: string } }
	local names: { string } = {}
	local rids: { string } = {}
	if zip:has("xl/workbook.xml") then
		local data = zip:read("xl/workbook.xml")
		xml.scan(data, {
			open = function(name, attrs)
				if name == "sheet" then
					names[#names + 1] = attrs.name or ("Sheet" .. (#names + 1))
					rids[#rids + 1] = attrs.id or ""
				end
			end,
			text = function(_s) end,
			close = function(_name) end,
		})
	end
	local rels: { [string]: string } = {}
	if zip:has("xl/_rels/workbook.xml.rels") then
		local data = zip:read("xl/_rels/workbook.xml.rels")
		xml.scan(data, {
			open = function(name, attrs)
				if name == "Relationship" then
					rels[attrs.Id] = attrs.Target
				end
			end,
			text = function(_s) end,
			close = function(_name) end,
		})
	end
	local out: { { name: string, path: string } } = {}
	for i, rid in rids do
		local target = rels[rid]
		out[i] = { name = names[i], path = if target then resolve("xl/", target) else "xl/worksheets/sheet" .. i .. ".xml" }
	end
	return out
end

local function read_shared(zip: any): { string }
	local out: { string } = {}
	if not zip:has("xl/sharedStrings.xml") then
		return out
	end
	local data = zip:read("xl/sharedStrings.xml")
	local cur: { string } = {}
	local in_t = false
	xml.scan(data, {
		open = function(name, _attrs)
			if name == "si" then
				cur = {}
			elseif name == "t" then
				in_t = true
			end
		end,
		text = function(s)
			if in_t then
				cur[#cur + 1] = s
			end
		end,
		close = function(name)
			if name == "t" then
				in_t = false
			elseif name == "si" then
				out[#out + 1] = table.concat(cur)
			end
		end,
	})
	return out
end

local function read_sheet(zip: any, path: string, shared: { string })
	local data = zip:read(path)
	local rows_map: { [number]: { string } } = {}
	local max_row = 0
	local max_col = 0
	local overflow = false

	local cur_row: number? = nil
	local cur_cells: { string } = {}
	local prev_row = 0
	local in_cell = false
	local in_v = false
	local in_t = false
	local cell_type: string? = nil
	local cell_ref: string? = nil
	local v_text: { string } = {}
	local t_text: { string } = {}

	xml.scan(data, {
		open = function(name, attrs)
			if name == "row" then
				local r = tonumber(attrs.r)
				if r then
					cur_row = r
					prev_row = r
				else
					prev_row += 1
					cur_row = prev_row
				end
				cur_cells = {}
			elseif name == "c" then
				cell_type = attrs.t
				cell_ref = attrs.r
				in_cell = true
				v_text = {}
				t_text = {}
			elseif name == "v" and in_cell then
				in_v = true
			elseif name == "t" and in_cell then
				in_t = true
			end
		end,
		text = function(s)
			if in_v then
				v_text[#v_text + 1] = s
			elseif in_t then
				t_text[#t_text + 1] = s
			end
		end,
		close = function(name)
			if name == "v" then
				in_v = false
			elseif name == "t" then
				in_t = false
			elseif name == "c" then
				if in_cell and cell_ref and cur_row then
					local text = ""
					if cell_type == "s" then
						local idx = tonumber(table.concat(v_text))
						if idx then
							text = shared[idx + 1] or ""
						end
					elseif cell_type == "inlineStr" then
						text = table.concat(t_text)
					elseif cell_type == "b" then
						text = if table.concat(v_text) == "1" then "TRUE" else "FALSE"
					else
						text = table.concat(v_text)
					end
					local c = col_index(cell_ref)
					if c > MAX_COL then
						overflow = true
					else
						if c > max_col then
							max_col = c
						end
						cur_cells[c] = text
					end
				end
				in_cell = false
				in_v = false
				in_t = false
			elseif name == "row" then
				if cur_row and cur_row <= MAX_ROW then
					rows_map[cur_row] = cur_cells
					if cur_row > max_row then
						max_row = cur_row
					end
				else
					overflow = true
				end
			end
		end,
	})

	local grid: { { string } } = {}
	for r = 1, max_row do
		local cells = rows_map[r] or {}
		local line: { string } = {}
		for c = 1, max_col do
			line[c] = cells[c] or ""
		end
		grid[r] = line
	end
	return grid, overflow
end

local function extract(zip: any): Doc
	local shared = read_shared(zip)
	local sheets = sheet_entries(zip)
	local sections: { Section } = {}
	for i, sh in sheets do
		local grid, overflow = read_sheet(zip, sh.path, shared)
		sections[#sections + 1] = {
			title = sh.name,
			mode = "grid",
			rows = grid,
			note = if overflow then ("Large sheet: kept up to " .. MAX_ROW .. " rows × " .. MAX_COL .. " columns.") else nil,
		}
	end
	if #sections == 0 then
		error("xlsx: no worksheets found")
	end
	return { kind = "xlsx", sections = sections }
end

-- Span of the whole `<sheetData ...>…</sheetData>` element (or self-closing).
local function sheet_data_span(data: string): (number, number)
	local s = string.find(data, "<sheetData", 1, true)
	if s == nil then
		error("xlsx: no <sheetData>")
	end
	local gt = string.find(data, ">", s, true)
	if string.sub(data, gt - 1, gt) == "/>" then
		return s, gt + 1
	end
	local close = string.find(data, "</sheetData>", gt, true)
	if close == nil then
		error("xlsx: unterminated <sheetData>")
	end
	return s, close + #("</sheetData>")
end

local function looks_number(v: string): boolean
	return string.match(v, "^[+-]?%d+$") ~= nil
		or string.match(v, "^[+-]?%d+%.%d+$") ~= nil
		or string.match(v, "^[+-]?%d+%.?%d*[eE][+-]?%d+$") ~= nil
end

local function build_sheet_data(grid: { { string } }): string
	local rows: { string } = {}
	for r, row in ipairs(grid) do
		local cells: { string } = {}
		for c, v in ipairs(row) do
			if v ~= "" then
				local ref = col_name(c) .. r
				if looks_number(v) then
					cells[#cells + 1] = '<c r="' .. ref .. '"><v>' .. v .. "</v></c>"
				else
					cells[#cells + 1] = '<c r="' .. ref .. '" t="inlineStr"><is><t xml:space="preserve">' .. escape_xml(v) .. "</t></is></c>"
				end
			end
		end
		if #cells > 0 then
			rows[#rows + 1] = '<row r="' .. r .. '">' .. table.concat(cells) .. "</row>"
		end
	end
	return "<sheetData>" .. table.concat(rows) .. "</sheetData>"
end

-- Rebuilds the package with sheet `sheet_index`'s `<sheetData>` replaced by
-- `grid`. Everything else in the worksheet and package is preserved.
local function rewrite(zip: any, sheet_index: number, grid: { { string } }): string
	local sheets = sheet_entries(zip)
	local sh = sheets[sheet_index]
	if sh == nil then
		error("xlsx: no sheet " .. sheet_index)
	end
	local data = zip:read(sh.path)
	local from, to = sheet_data_span(data)
	local new_sheet = string.sub(data, 1, from - 1) .. build_sheet_data(grid) .. string.sub(data, to)

	local entries: { { name: string, data: string } } = {}
	for _, e in zip:list() do
		if e.name == sh.path then
			entries[#entries + 1] = { name = e.name, data = new_sheet }
		else
			entries[#entries + 1] = { name = e.name, data = zip:read(e.name) }
		end
	end
	return zipwrite.build(entries)
end

M.extract = extract
M.rewrite = rewrite
M.col_index = col_index
M.col_name = col_name

return M
