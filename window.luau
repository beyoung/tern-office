--!strict
-- The window half: Office files opened from the Files pane, the palette, the
-- Finder or the command line go to the Office Reader block instead of a file
-- block, unless the toggle command turned that off. Self-contained (no
-- requires) so the window half stays cheap to load.

local ROUTE_KEY = "route_office"

local EXT: { [string]: boolean } = {
	xlsx = true,
	xlsm = true,
	xltx = true,
	docx = true,
	docm = true,
	dotx = true,
	pptx = true,
	pptm = true,
	ppsx = true,
}

local function is_office(path: string): boolean
	local ext = string.lower(string.match(path, "%.([^.]+)$") or "")
	return EXT[ext] == true
end

local function enabled(): boolean
	return tern.kv.get(ROUTE_KEY) ~= false
end

tern.command({
	id = "toggle_route",
	title = "Toggle Office Reader for .docx/.xlsx/.pptx opens",
	icon = "file",
	run = function(cx: WindowCx)
		local on = not enabled()
		tern.kv.set(ROUTE_KEY, on)
		if on then
			cx:toast("success", "Office files open in Office Reader", "From the Files pane and the palette")
		else
			cx:toast("info", "Office files open in the editor", "Open with › Office Reader still works")
		end
	end,
})

tern.route.open(function(req: OpenRequest, _cx: WindowCx): RouteDecision?
	tern.log.warn("office-route", req.path, "how=" .. tostring(req.how), "origin=" .. tostring(req.origin), "line=" .. tostring(req.line))
	if not enabled() then
		return nil
	end
	-- A line to reveal asks for the editor; everything else (any placement or
	-- origin) can open the reader, since the built-in views a binary Office
	-- file poorly (a hex dump or a partial preview).
	if req.line ~= nil then
		return nil
	end
	if not is_office(req.path) then
		return nil
	end
	tern.log.warn("office-route claim", req.path)
	return { block = "office-reader.reader", args = { req.path } }
end)
