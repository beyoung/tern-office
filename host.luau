--!strict
-- The `reader` block: an Office (OOXML) file as a readable document. Word and
-- PowerPoint render as a document (styled paragraphs, tables, inline images);
-- Excel as a sheet grid. Word (text-only) and Excel are editable.
--
-- The file path is the block's first launch argument ("Open with › Office
-- Reader", the window's route, or `cx:new_block("office-reader.reader", { path })`).
--
-- Read: ←/→ switch sheets/slides, g/G first/last, c copy section, r reload,
-- o open the file as text, e edit (Word/Excel).
-- Edit: type to insert, ⌃S saves back into the file, esc cancels.

local ui = tern.ui
local extract = require("./extract")

local MAX_BYTES = 32 * 1024 * 1024
-- Blocks rendered per section before a "… more" notice.
local MAX_VIEW_BLOCKS = 2000
-- Images rendered per section.
local MAX_IMAGES = 24
-- A sheet rendered as a table.
local DISPLAY_ROWS = 100
local DISPLAY_COLS = 26
-- A Word table rendered as a table.
local TABLE_ROWS = 200
local TABLE_COLS = 12

type Run = { text: string, bold: boolean?, italic: boolean? }
type Block = {
	kind: string,
	runs: { Run }?,
	rows: { { string } }?,
	data: string?,
	mime: string?,
	w: number?,
	h: number?,
	heading: boolean?,
	alt: string?,
	entry: string?,
	blob: string?,
	failed: boolean?,
}
type Section = { title: string, mode: string, blocks: { Block }?, rows: { { string } }?, note: string? }
type Doc = { kind: string, sections: { Section } }
type Problem = { kind: string, title: string, text: string }

type State = {
	path: string?,
	name: string,
	doc: Doc?,
	problem: Problem?,
	loading: boolean,
	sec: number,
	editing: boolean,
	text: string,
	cursor: number,
	dirty: boolean,
	raw: string?,
}

local function basename(path: string): string
	return string.match(path, "([^/]+)/*$") or path
end

local function col_name(n: number): string
	local s: { string } = {}
	while n > 0 do
		table.insert(s, 1, string.char(65 + (n - 1) % 26))
		n = math.floor((n - 1) / 26)
	end
	return table.concat(s)
end

-- ---- editing text helpers (byte offsets, UTF-8 aware) ----

local function next_cp(text: string, i: number): number
	local b = string.byte(text, i)
	if not b then
		return i + 1
	end
	if b < 0x80 or b < 0xC0 then
		return i + 1
	elseif b < 0xE0 then
		return i + 2
	elseif b < 0xF0 then
		return i + 3
	end
	return i + 4
end

local function prev_cp(text: string, i: number): number
	if i <= 1 then
		return 1
	end
	local j = i - 1
	while j > 1 do
		local b = string.byte(text, j)
		if b and b >= 0x80 and b < 0xC0 then
			j -= 1
		else
			break
		end
	end
	return j
end

local function byte_to_utf16(text: string, bytepos: number): number
	local u16 = 0
	local i = 1
	local limit = math.min(bytepos - 1, #text)
	while i <= limit do
		local ok, cp = pcall(utf8.codepoint, text, i)
		if ok and cp >= 0x10000 then
			u16 += 2
		else
			u16 += 1
		end
		local nxt = next_cp(text, i)
		if nxt <= i then
			nxt = i + 1
		end
		i = nxt
	end
	return u16
end

local function line_start(text: string, pos: number): number
	local i = pos
	while i > 1 and string.sub(text, i - 1, i - 1) ~= "\n" do
		i -= 1
	end
	return i
end

local function line_end(text: string, pos: number): number
	local i = pos
	local n = #text
	while i <= n and string.sub(text, i, i) ~= "\n" do
		i += 1
	end
	return i
end

local function split_lines(text: string): { string }
	local out: { string } = {}
	local i = 1
	local n = #text
	while true do
		local nl = string.find(text, "\n", i, true)
		if nl == nil then
			out[#out + 1] = string.sub(text, i)
			break
		end
		out[#out + 1] = string.sub(text, i, nl - 1)
		i = nl + 1
	end
	return out
end

local function parse_tsv(text: string): { { string } }
	local rows: { { string } } = {}
	for _, line in ipairs(split_lines(text)) do
		local cells: { string } = {}
		local i = 1
		while true do
			local tab = string.find(line, "\t", i, true)
			if tab == nil then
				cells[#cells + 1] = string.sub(line, i)
				break
			end
			cells[#cells + 1] = string.sub(line, i, tab - 1)
			i = tab + 1
		end
		rows[#rows + 1] = cells
	end
	return rows
end

-- ---- document model helpers ----

local function block_text(b: Block): string
	local parts: { string } = {}
	for _, r in ipairs(b.runs or {}) do
		parts[#parts + 1] = r.text
	end
	return table.concat(parts)
end

local function section_text(doc: Doc, sec: number): string
	local s = doc.sections[sec]
	if s.mode == "grid" then
		local out: { string } = {}
		for _, row in s.rows or {} do
			out[#out + 1] = table.concat(row, "\t")
		end
		return table.concat(out, "\n")
	end
	local out: { string } = {}
	for _, b in s.blocks or {} do
		if b.kind == "p" then
			out[#out + 1] = block_text(b)
		elseif b.kind == "table" then
			for _, row in b.rows or {} do
				out[#out + 1] = table.concat(row, "\t")
			end
		end
	end
	return table.concat(out, "\n")
end

-- Whether this section can be edited in place (Word text-only, or a sheet).
local function can_edit(state: State): boolean
	local doc = state.doc
	if doc == nil then
		return false
	end
	if doc.kind == "xlsx" then
		return true
	end
	if doc.kind == "docx" then
		for _, b in (doc.sections[state.sec].blocks or {}) do
			if b.kind ~= "p" then
				return false
			end
		end
		return true
	end
	return false
end

local function load(state: State)
	if state.path == nil or state.loading then
		return
	end
	state.loading = true
	local ok, data = pcall(tern.fs.read, state.path :: string, MAX_BYTES)
	if not ok then
		state.loading = false
		state.problem = { kind = "read", title = "Could not read " .. state.name, text = tostring(data) }
		return
	end
	state.raw = data
	local parsed, doc = pcall(extract.extract, data, state.name)
	state.loading = false
	if not parsed then
		state.problem = { kind = "parse", title = "Could not read " .. state.name, text = tostring(doc) }
		return
	end
	state.doc = doc
	state.problem = nil
	if state.sec > #doc.sections then
		state.sec = 1
	end
end

-- Loads image media one at a time. Native `unzip -p` extracts the entry off
-- the Lua budget (fast for multi-MB images); the pure-Luau reader is a
-- fallback for small images where no process is available (e.g. iOS).
local function next_image(state: State): Block?
	local doc = state.doc
	if doc == nil then
		return nil
	end
	for _, sec in doc.sections do
		for _, b in sec.blocks or {} do
			if b.kind == "image" and b.data == nil and not b.failed and b.entry ~= nil then
				return b
			end
		end
	end
	return nil
end

local function pump_images(state: State, cx: BlockCx)
	local b = next_image(state)
	if b == nil then
		return
	end
	local path = state.path
	local function done()
		cx:render()
		tern.timer(0, function()
			pump_images(state, cx)
		end)
	end
	local started = false
	if path then
		started = pcall(function()
			tern.process.run({ "unzip", "-p", path, b.entry }, { timeout_ms = 10000 }, function(result)
				if result.status == 0 and result.stdout and #result.stdout > 0 then
					b.data = result.stdout
				else
					local ok, bytes = pcall(extract.read_entry, state.raw or "", b.entry)
					if ok and #bytes <= 600 * 1024 then
						b.data = bytes
					else
						b.failed = true
					end
				end
				done()
			end)
		end)
	end
	if not started then
		local ok, bytes = pcall(extract.read_entry, state.raw or "", b.entry)
		if ok and #bytes <= 600 * 1024 then
			b.data = bytes
		else
			b.failed = true
		end
		done()
	end
end

-- Reads the file and starts loading its images.
local function start(state: State, cx: BlockCx)
	load(state)
	tern.timer(0, function()
		pump_images(state, cx)
	end)
end

local function open_raw(state: State, cx: BlockCx)
	if state.path then
		cx:open(state.path :: string)
	end
end

local function button(label: string, act: string, tone: string): Node
	local node = ui.badge(label, tone)
	local p: { [string]: any } = node.p or {}
	p.actions = { click = act }
	node.p = p
	return node
end

local function problem_view(state: State, problem: Problem): Node
	local card = ui.card({ ui.span(problem.title, "strong") }, {
		ui.text({ ui.span(problem.text) }),
		ui.row({
			button("Open as text", "open", "accent"),
			button("Reload", "reload", "neutral"),
		}),
	})
	local p: { [string]: any } = card.p or {}
	p.tone = if problem.kind == "large" or problem.kind == "nofile" then "warning" else "error"
	card.p = p
	return card
end

-- ---- rendering ----

local function render_runs(runs: { Run }, heading: boolean?): { Span }
	local spans: { Span } = {}
	for _, r in ipairs(runs) do
		if r.text ~= "" then
			local tokens: { string } = {}
			if heading or r.bold then
				tokens[#tokens + 1] = "strong"
			end
			if r.italic then
				tokens[#tokens + 1] = "em"
			end
			spans[#spans + 1] = ui.span(r.text, table.concat(tokens, " "))
		end
	end
	if #spans == 0 then
		spans[1] = ui.span(" ")
	end
	return spans
end

local function table_node(rows: { { string } }): Node
	local n = #rows
	if n == 0 then
		return ui.text({ ui.span("(empty table)", "muted") })
	end
	local ncol = math.min(#rows[1], TABLE_COLS)
	local header = n >= 2
	local body_start = if header then 2 else 1
	local cols: { { id: string, head: string } } = {}
	for c = 1, ncol do
		cols[c] = { id = "c" .. c, head = if header then rows[1][c] else col_name(c) }
	end
	local trows: { { id: string, cells: { string } } } = {}
	for r = body_start, math.min(n, TABLE_ROWS + body_start - 1) do
		local cells: { string } = {}
		for c = 1, ncol do
			cells[c] = rows[r][c]
		end
		trows[#trows + 1] = { id = "r" .. r, cells = cells }
	end
	return ui.table(cols, trows, { empty = "Empty table" })
end

local function image_node(b: Block, cx: BlockCx): Node
	if b.failed then
		return ui.text({ ui.span("[image unavailable]", "muted") })
	end
	if b.data == nil then
		return ui.text({ ui.span("[loading image…]", "muted") })
	end
	if b.blob == nil then
		local ok, id = pcall(cx.blob, cx, b.data, b.mime)
		if not ok then
			return ui.text({ ui.span("[image: " .. tostring(b.mime) .. "]", "muted") })
		end
		b.blob = id
	end
	local p: { [string]: any } = { blob = b.blob, alt = b.alt or "Image", max = { w = "70ch", h = "24lines" } }
	if b.w then
		p.w = b.w
	end
	if b.h then
		p.h = b.h
	end
	return ui.node("col", { align = "center" }, { ui.node("image", p) })
end

local function blocks_view(section: Section, cx: BlockCx): Node
	local nodes: { Node } = {}
	local shown = 0
	local images = 0
	for _, b in ipairs(section.blocks or {}) do
		if shown >= MAX_VIEW_BLOCKS then
			nodes[#nodes + 1] = ui.text({ ui.span("… more content", "muted") })
			break
		end
		if b.kind == "p" then
			shown += 1
			nodes[#nodes + 1] = ui.text(render_runs(b.runs or {}, b.heading))
		elseif b.kind == "table" then
			shown += 1
			nodes[#nodes + 1] = table_node(b.rows or {})
		elseif b.kind == "image" then
			if images < MAX_IMAGES then
				images += 1
				shown += 1
				nodes[#nodes + 1] = image_node(b, cx)
			end
		end
	end
	if #nodes == 0 then
		nodes[1] = ui.text({ ui.span("(empty document)", "muted") })
	end
	return ui.col(nodes)
end

local function grid_view(section: Section): Node
	local rows = section.rows or {}
	local nrow = math.min(#rows, DISPLAY_ROWS)
	local ncol = math.min(#(rows[1] or {}), DISPLAY_COLS)

	local cols: { { id: string, head: string, align: string?, mono: boolean? } } = {
		{ id = "rn", head = "", align = "end", mono = true },
	}
	for c = 1, ncol do
		cols[#cols + 1] = { id = "c" .. c, head = col_name(c) }
	end

	local trows: { { id: string, cells: { any } } } = {}
	for r = 1, nrow do
		local cells: { any } = { tostring(r) }
		for c = 1, ncol do
			cells[#cells + 1] = rows[r][c]
		end
		trows[#trows + 1] = { id = "r" .. r, cells = cells }
	end

	local nodes: { Node } = {}
	if section.note then
		nodes[#nodes + 1] = ui.text({ ui.span(section.note, "warning") })
	end
	nodes[#nodes + 1] = ui.table(cols, trows, { empty = "Empty sheet" })
	if #rows > nrow or (rows[1] and #rows[1] > ncol) then
		nodes[#nodes + 1] = ui.text({
			ui.span("Showing " .. nrow .. " rows × " .. ncol .. " columns; copy (c) takes the full sheet.", "muted"),
		})
	end
	return ui.col(nodes)
end

local function section_view(state: State, cx: BlockCx): Node
	local doc = state.doc :: Doc
	local section = doc.sections[state.sec]
	if section.mode == "grid" then
		return grid_view(section)
	end
	return blocks_view(section, cx)
end

local function dock_view(state: State): Node
	local doc = state.doc :: Doc
	local section = doc.sections[state.sec]
	local crumbs: { Span | string } = { ui.span(state.name, "strong"), ui.span("  ›  ", "dim"), ui.span(section.title, "muted") }
	local info: { Span | string } = { ui.span("Section " .. state.sec .. "/" .. #doc.sections, "muted") }
	if section.mode == "grid" then
		local rows = section.rows or {}
		local cols = #(rows[1] or {})
		table.insert(info, ui.span("  ·  " .. #rows .. " rows × " .. cols .. " columns", "dim"))
	else
		local n, t, im = 0, 0, 0
		for _, b in section.blocks or {} do
			if b.kind == "p" then
				n += 1
			elseif b.kind == "table" then
				t += 1
			elseif b.kind == "image" then
				im += 1
			end
		end
		local parts: { string } = { n .. " paragraphs" }
		if t > 0 then
			table.insert(parts, t .. " tables")
		end
		if im > 0 then
			table.insert(parts, im .. " images")
		end
		table.insert(info, ui.span("  ·  " .. table.concat(parts, " · "), "dim"))
	end
	local hint = if can_edit(state)
		then "←→ switch  g/G first/last  c copy  r reload  o open as text  e edit"
		else "←→ switch  g/G first/last  c copy  r reload  o open as text"
	return ui.col({ ui.lines({ ui.text(crumbs), ui.text(info), ui.text({ ui.span(hint, "dim") }) }) })
end

local function goto_sec(state: State, to: number)
	local doc = state.doc
	if doc then
		state.sec = math.clamp(to, 1, #doc.sections)
	end
end

-- ---- editing ----

local function insert_text(state: State, s: string)
	state.text = string.sub(state.text, 1, state.cursor - 1) .. s .. string.sub(state.text, state.cursor)
	state.cursor += #s
	state.dirty = true
end

local function backspace(state: State)
	if state.cursor <= 1 then
		return
	end
	local prev = prev_cp(state.text, state.cursor)
	state.text = string.sub(state.text, 1, prev - 1) .. string.sub(state.text, state.cursor)
	state.cursor = prev
	state.dirty = true
end

local function delete_fwd(state: State)
	if state.cursor > #state.text then
		return
	end
	local nxt = next_cp(state.text, state.cursor)
	state.text = string.sub(state.text, 1, state.cursor - 1) .. string.sub(state.text, nxt)
	state.dirty = true
end

local function move_vert(state: State, dir: number)
	local text = state.text
	local ls = line_start(text, state.cursor)
	local col = state.cursor - ls
	if dir < 0 then
		if ls <= 1 then
			return
		end
		local pls = line_start(text, ls - 1)
		local ple = line_end(text, pls)
		state.cursor = math.min(pls + col, ple)
	else
		local le = line_end(text, state.cursor)
		if le > #text then
			return
		end
		local nls = le + 1
		local nle = line_end(text, nls)
		state.cursor = math.min(nls + col, nle)
	end
end

local function begin_edit(state: State, cx: BlockCx)
	local doc = state.doc
	if doc == nil or not can_edit(state) then
		return
	end
	state.text = section_text(doc, state.sec)
	state.cursor = 1
	state.dirty = false
	state.editing = true
	cx:frame({ { "focus", "main.edit" } })
end

local function cancel_edit(state: State)
	state.editing = false
	state.dirty = false
end

local function save_edit(state: State, cx: BlockCx)
	local path = state.path
	local doc = state.doc
	if path == nil or doc == nil then
		return
	end
	local ok, data = pcall(tern.fs.read, path, MAX_BYTES)
	if not ok then
		cx:toast("error", "Could not read " .. state.name, tostring(data))
		return
	end
	local payload: any
	if doc.kind == "docx" then
		payload = { lines = split_lines(state.text) }
	elseif doc.kind == "xlsx" then
		payload = { grid = parse_tsv(state.text) }
	else
		cx:toast("error", "Editing is not supported", doc.kind)
		return
	end
	local rebuilt, bytes = pcall(extract.rewrite, data, doc.kind, state.sec, payload)
	if not rebuilt then
		cx:toast("error", "Could not save " .. state.name, tostring(bytes))
		return
	end
	local wrote, err = pcall(tern.fs.write, path, bytes)
	if not wrote then
		cx:toast("error", "Could not write " .. state.name, tostring(err))
		return
	end
	state.editing = false
	state.dirty = false
	start(state, cx)
	cx:toast("success", "Saved " .. state.name)
end

local function edit_key(state: State, key: Key, cx: BlockCx): boolean
	local name = key.name
	if key.ctrl and name == "s" then
		save_edit(state, cx)
		return true
	elseif name == "escape" then
		cancel_edit(state)
		return true
	elseif key.ctrl or key.alt or key.meta then
		return false
	elseif name == "enter" then
		insert_text(state, "\n")
		return true
	elseif name == "tab" then
		insert_text(state, "\t")
		return true
	elseif name == "space" then
		insert_text(state, " ")
		return true
	elseif name == "backspace" then
		backspace(state)
		return true
	elseif name == "delete" then
		delete_fwd(state)
		return true
	elseif name == "left" then
		state.cursor = prev_cp(state.text, state.cursor)
		return true
	elseif name == "right" then
		state.cursor = math.min(next_cp(state.text, state.cursor), #state.text + 1)
		return true
	elseif name == "up" then
		move_vert(state, -1)
		return true
	elseif name == "down" then
		move_vert(state, 1)
		return true
	elseif name == "home" then
		state.cursor = line_start(state.text, state.cursor)
		return true
	elseif name == "end" then
		state.cursor = line_end(state.text, state.cursor)
		return true
	elseif key.text and #key.text > 0 then
		insert_text(state, key.text)
		return true
	end
	return false
end

local function edit_view(state: State, cx: BlockCx): BlockView
	local editor = ui.node("editor", {
		text = state.text,
		cursor = byte_to_utf16(state.text, state.cursor),
		key = "edit",
		maxLines = math.max(4, (cx.rows or 24) - 8),
	})
	local section = state.doc and (state.doc :: Doc).sections[state.sec]
	local title = if section then section.title else ""
	local crumbs: { Span | string } = {
		ui.span(state.name .. (if state.dirty then " *" else ""), "strong"),
		ui.span("  ›  editing " .. title, "muted"),
	}
	local dock = ui.col({
		ui.row({ button("Save", "save", "accent"), button("Cancel", "cancel", "neutral") }),
		ui.lines({
			ui.text(crumbs),
			ui.text({ ui.span("⌃S save   esc cancel   ⏎ newline   ⇥ tab", "dim") }),
		}),
	})
	return { main = ui.col({ editor }), dock = dock }
end

local function read_view(state: State, cx: BlockCx): BlockView
	local doc = state.doc :: Doc
	local children: { Node } = {}
	if can_edit(state) then
		children[#children + 1] = ui.row({ button("Edit", "edit", "accent") })
	end
	children[#children + 1] = section_view(state, cx)
	if doc.sections[state.sec].mode == "grid" then
		return { main = ui.col(children), dock = dock_view(state) }
	end
	-- Word/PowerPoint: a centered "page" with margins, like a document.
	local page = ui.node("col", { role = "page", gap = "md", max = { w = "120ch" } }, children)
	return { main = ui.col({ ui.node("col", { align = "center" }, { page }) }), dock = dock_view(state) }
end

tern.block.define("reader", {
	init = function(cx: BlockCx, args: { string }, saved: any): State
		local path: string? = args[1]
		if path and string.sub(path, 1, 1) ~= "/" and cx.cwd then
			path = cx.cwd .. "/" .. path
		end
		local state: State = {
			path = path,
			name = if path then basename(path) else "Office Reader",
			doc = nil,
			problem = nil,
			loading = false,
			sec = 1,
			editing = false,
			text = "",
			cursor = 1,
			dirty = false,
		}
		if type(saved) == "table" and type(saved.sec) == "number" then
			state.sec = saved.sec
		end
		if path == nil then
			state.problem = {
				kind = "nofile",
				title = "No file to read",
				text = "Open a `.docx`, `.xlsx` or `.pptx` file from the Files pane, or choose **Open with › Office Reader** in a file's menu.",
			}
		else
			start(state, cx)
		end
		return state
	end,

	title = function(state: State): string?
		return state.name .. (if state.dirty then " *" else "")
	end,

	view = function(state: State, cx: BlockCx): BlockView
		if state.editing then
			return edit_view(state, cx)
		elseif state.doc and not state.problem then
			return read_view(state, cx)
		elseif state.problem then
			return { main = ui.col({ problem_view(state, state.problem) }) }
		end
		return { main = ui.col({ ui.progress(nil, "Reading " .. state.name .. "…") }) }
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if state.editing then
			return edit_key(state, key, cx)
		end
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or key.name
		if k == "r" then
			start(state, cx)
			return true
		elseif k == "o" then
			open_raw(state, cx)
			return true
		elseif k == "e" and can_edit(state) then
			begin_edit(state, cx)
			return true
		end
		if state.doc == nil or state.problem then
			return false
		end
		if k == "c" then
			local doc = state.doc :: Doc
			cx:copy(section_text(doc, state.sec))
			cx:toast("success", "Copied " .. doc.sections[state.sec].title, "As plain text")
			return true
		end
		if key.name == "left" or k == "[" or k == "h" then
			goto_sec(state, state.sec - 1)
		elseif key.name == "right" or k == "]" or k == "l" then
			goto_sec(state, state.sec + 1)
		elseif k == "g" then
			goto_sec(state, 1)
		elseif k == "G" then
			local doc = state.doc :: Doc
			goto_sec(state, #doc.sections)
		else
			return false
		end
		return true
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		if ev.ev == "action" then
			if ev.act == "open" then
				open_raw(state, cx)
			elseif ev.act == "reload" then
				load(state)
			elseif ev.act == "edit" then
				begin_edit(state, cx)
			elseif ev.act == "save" then
				save_edit(state, cx)
			elseif ev.act == "cancel" then
				cancel_edit(state)
			end
		elseif ev.ev == "focus" and state.editing then
			cx:frame({ { "focus", "main.edit" } })
		end
	end,

	save = function(state: State): any
		return { sec = state.sec }
	end,
})
