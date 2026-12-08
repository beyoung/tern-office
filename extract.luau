--!strict
-- Dispatches an Office (OOXML) file's bytes to the right extractor and
-- returns one uniform document model.

local zip = require("./zip")
local docx = require("./docx")
local xlsx = require("./xlsx")
local pptx = require("./pptx")

local M = {}

export type Run = { text: string, bold: boolean?, italic: boolean? }
export type Block = {
	kind: string,
	runs: { Run }?,
	rows: { { string } }?,
	data: string?,
	mime: string?,
	w: number?,
	h: number?,
	heading: boolean?,
	alt: string?,
}
export type Section = { title: string, mode: string, blocks: { Block }?, rows: { { string } }?, note: string? }
export type Doc = { kind: string, sections: { Section } }

local EXT: { [string]: string } = {
	xlsx = "xlsx",
	xlsm = "xlsx",
	xltx = "xlsx",
	docx = "docx",
	docm = "docx",
	dotx = "docx",
	pptx = "pptx",
	pptm = "pptx",
	ppsx = "pptx",
}

-- The OOXML kind for a file name, or nil when it isn't a supported Office file.
local function extension(name: string): string?
	local ext = string.lower(string.match(name, "%.([^.]+)$") or "")
	return EXT[ext]
end

-- `data` are the file's bytes; `filename` selects the format.
local function extract(data: string, filename: string): Doc
	local kind = extension(filename)
	if kind == nil then
		error("unsupported file type: " .. filename)
	end
	local z = zip.open(data)
	if kind == "docx" then
		return docx.extract(z)
	elseif kind == "xlsx" then
		return xlsx.extract(z)
	else
		return pptx.extract(z)
	end
end

M.extension = extension
M.extract = extract

-- Rebuilds the package with an edited section and returns the new bytes.
-- `payload.lines` edits a Word document; `payload.grid` edits a spreadsheet
-- sheet at `section_index`. Other kinds are read-only.
local function rewrite(data: string, kind: string, section_index: number, payload: any): string
	local z = zip.open(data)
	if kind == "docx" then
		return docx.rewrite(z, payload.lines)
	elseif kind == "xlsx" then
		return xlsx.rewrite(z, section_index, payload.grid)
	else
		error("editing " .. tostring(kind) .. " is not supported")
	end
end

-- Reads (and inflates) one entry from a package's bytes. Used to load image
-- media one at a time, so a large document stays within a handler's budget.
local function read_entry(data: string, name: string): string
	return zip.open(data):read(name)
end

M.rewrite = rewrite
M.read_entry = read_entry

return M
