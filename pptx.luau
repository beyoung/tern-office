--!strict
-- PresentationML: reads slide text as ordered paragraph blocks.

local xml = require("./xml")

local M = {}

export type Run = { text: string, bold: boolean?, italic: boolean? }
export type Block = { kind: "p", runs: { Run }, heading: boolean? }
export type Section = { title: string, mode: string, blocks: { Block }?, rows: { { string } }?, note: string? }
export type Doc = { kind: string, sections: { Section } }

local function pct(s: string): string
	if string.find(s, "%%", 1, true) == nil then
		return s
	end
	return (string.gsub(s, "%%(%x%x)", function(h)
		return string.char(tonumber(h, 16) :: number)
	end))
end

local function resolve(base: string, target: string): string
	target = pct(target)
	if string.sub(target, 1, 1) == "/" then
		return string.sub(target, 2)
	end
	return base .. target
end

local function read_slide(zip: any, path: string): { Block }
	local blocks: { Block } = {}
	local data = zip:read(path)
	local cur: { string } = {}
	local in_t = false

	local function flush()
		local text = table.concat(cur)
		cur = {}
		if text ~= "" then
			blocks[#blocks + 1] = { kind = "p", runs = { { text = text } } }
		end
	end

	xml.scan(data, {
		open = function(name, _attrs)
			if name == "p" then
				cur = {}
			elseif name == "t" then
				in_t = true
			elseif name == "br" then
				cur[#cur + 1] = "\n"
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
			elseif name == "p" then
				flush()
			end
		end,
	})
	return blocks
end

local function extract(zip: any): Doc
	local rids: { string } = {}
	if zip:has("ppt/presentation.xml") then
		xml.scan(zip:read("ppt/presentation.xml"), {
			open = function(name, attrs)
				if name == "sldId" then
					rids[#rids + 1] = attrs.id or ""
				end
			end,
			text = function(_s) end,
			close = function(_name) end,
		})
	end

	local rels: { [string]: string } = {}
	if zip:has("ppt/_rels/presentation.xml.rels") then
		xml.scan(zip:read("ppt/_rels/presentation.xml.rels"), {
			open = function(name, attrs)
				if name == "Relationship" then
					rels[attrs.Id] = attrs.Target
				end
			end,
			text = function(_s) end,
			close = function(_name) end,
		})
	end

	local sections: { Section } = {}
	local n = 0
	while true do
		n += 1
		local path: string? = nil
		if n <= #rids then
			local target = rels[rids[n]]
			path = if target then resolve("ppt/", target) else nil
		end
		if path == nil then
			path = "ppt/slides/slide" .. n .. ".xml"
		end
		if not zip:has(path) then
			break
		end
		sections[n] = { title = "Slide " .. n, mode = "text", blocks = read_slide(zip, path) }
	end

	if #sections == 0 then
		error("pptx: no slides found")
	end

	return { kind = "pptx", sections = sections }
end

M.extract = extract

return M
