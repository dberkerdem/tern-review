--!strict
-- The `review-doc` block: a document review drawn in the host view. Each
-- top-level Markdown block is an `md` node; thread cards sit under the block
-- holding their quote. File and review comments sit at the top.

local model = require("./model")
local trv = require("./trv")
local shared = require("./shared")
local act = require("./act")
local ui_kit = require("./ui_kit")

local ui = tern.ui

local M = {}

type Compose = {
	kind: string, -- "new" | "reply" | "edit"
	thread: string?,
	message: string?,
	path: string?,
	from: number?,
	to: number?,
	block: string?, -- node key of the block it sits under
	severity: string?,
	text: string,
}

export type State = {
	cx: BlockCx,
	arg: string,
	new_path: string?, -- an unreviewed file (opened by ⌃⌥⌘C / ⌥⌘R)
	new_text: string?,
	rv: string?,
	data: any?,
	err: string?,
	gone: boolean,
	loading: boolean,
	again: boolean,
	first: boolean,
	sel: string?,
	active_path: string?,
	open: { [string]: boolean },
	all_collapsed: boolean,
	filter: model.Filter,
	sidebar_override: boolean?,
	side_tab: "files" | "threads",
	only_unviewed: boolean,
	split_sizes: { number },
	open_dirs: { [string]: boolean },
	help: boolean,
	compose: Compose?,
	confirm: string?,
	ask: { status: string, msg: string? }?,
	last_ask_thread: string?,
	waiting_agent: boolean,
	notes_sig: string?,
	reveal: string?,
}

local function threads(s: State): { model.Thread }
	return if s.data then s.data.threads else {}
end

local function positions(s: State): { [string]: number }
	local p: { [string]: number } = {}
	if s.data and s.data.documents then
		for i, d in s.data.documents do
			p[d.path] = i
		end
	end
	return p
end

local function ordered(s: State): { model.Thread }
	return model.reading_order(threads(s), positions(s))
end

local function find(s: State, id: string?): model.Thread?
	for _, t in threads(s) do
		if t.id == id then
			return t
		end
	end
	return nil
end

local function doc_index(s: State, path: string?): number?
	if s.data and s.data.documents then
		for i, d in s.data.documents do
			if d.path == path then
				return i
			end
		end
	end
	return nil
end

local function read_only(s: State): boolean
	return s.data ~= nil and s.data.review.state ~= "active"
end

local function has_sidebar(s: State): boolean
	if s.sidebar_override ~= nil then
		return s.sidebar_override
	end
	return s.data ~= nil and s.data.documents ~= nil and #s.data.documents > 1
end

local function body_prefix(s: State): string
	return if has_sidebar(s) then "main.split.body" else "main.body"
end

local function doc_node_prefix(s: State, di: number): string
	return body_prefix(s) .. ".d" .. tostring(di)
end

-- Whether a card shows collapsed: resolved threads start folded; `x` flips one.
local function collapsed(s: State, t: model.Thread): boolean
	local o = s.open[t.id]
	if o ~= nil then
		return not o
	end
	if s.all_collapsed then
		return true
	end
	return t.status == "resolved"
end

local function filter_counts(s: State): { all: number, open: number, agent: number, blocking: number }
	local counts = { all = 0, open = 0, agent = 0, blocking = 0 }
	for _, t in threads(s) do
		counts.all += 1
		if t.status ~= "resolved" then
			counts.open += 1
		end
		if t.author == "agent" then
			counts.agent += 1
		end
		if t.severity == "blocking" then
			counts.blocking += 1
		end
	end
	return counts
end

local function ensure_open_dirs(nodes: { model.TreeFolder }, open_dirs: { [string]: boolean })
	for _, n in nodes do
		if n.is_dir then
			if open_dirs[n.path] == nil then
				open_dirs[n.path] = true
			end
			ensure_open_dirs(n.children, open_dirs)
		end
	end
end

-- ---------- loading ----------

local load: (s: State) -> ()

local function sync_notes(s: State)
	local sig = tern.json.encode(M.notes(s))
	if sig ~= s.notes_sig then
		s.notes_sig = sig
		s.cx:open("tern-review://sync?pane=" .. tostring(s.cx.pane))
	end
end

load = function(s: State)
	if s.loading then
		s.again = true
		return
	end
	local target = s.rv or (if s.new_path then nil else s.arg)
	if not target then
		return
	end
	s.loading = true
	local args = { "review", "show", target }
	if s.first then
		table.insert(args, "--refresh")
	end
	trv.run(args, nil, function(out, err)
		s.loading = false
		if not act.alive(s.cx.pane) then
			return
		end
		if err then
			if err.kind == "not_found" then
				s.gone = true
				shared.unwatch(s.cx.pane)
			else
				s.err = err.error
			end
			s.cx:render()
			return
		end
		s.first = false
		s.err = nil
		s.data = out
		s.rv = out.review.id
		if out.review.state ~= "active" then
			s.confirm = nil
		end
		shared.watch(s.cx.pane, out.review.id, out.cursor)
		if out.documents and not s.compose then
			for _, d in out.documents do
				local p = shared.take_pending(out.review.root .. "/" .. d.path)
				if p then
					s.compose = { kind = "new", path = d.path, from = p.from, to = p.to, severity = "question", text = "" }
					break
				end
			end
		end
		s.cx:render()
		sync_notes(s)
		if s.again then
			s.again = false
			load(s)
		end
	end)
end

-- ---------- highlights ----------

function M.notes(s: State): { any }
	local out = {}
	if not (s.data and s.data.documents) then
		return out
	end
	local colors = act.colors()
	for _, t in threads(s) do
		local a = t.anchor
		if a.kind == "text" and a.block and a.at and a.quote and not t.outdated and model.visible(t, s.filter) then
			local di = doc_index(s, a.path)
			local d = di and s.data.documents[di]
			if d and di then
				local prefix = doc_node_prefix(s, di)
				for _, b in d.blocks do
					if b.id == a.block then
						local from = a.at - b.from
						local to = math.min(from + #a.quote, b.to - b.from)
						if from >= 0 and to > from then
							table.insert(out, {
								id = t.id,
								ranges = { { node = prefix .. "." .. b.id, from = b.offset + from, to = b.offset + to, of = "source" } },
								look = if t.author == "agent" then "underline" else "highlight",
								tone = model.tone(t, colors),
								muted = t.status == "draft",
								badge = model.badge(t),
								title = model.summary(t),
							})
						end
						break
					end
				end
			end
		end
	end
	return out
end

-- ---------- actions ----------

local function select(s: State, id: string?, reveal: boolean?)
	s.sel = id
	local t = find(s, id)
	if t and t.anchor.path then
		s.active_path = t.anchor.path
	end
	if t and t.unread > 0 and s.rv and not read_only(s) then
		trv.run({ "thread", "seen", s.rv, t.id }, nil, function() end)
	end
	if reveal and id then
		s.reveal = "t-" .. id
	end
end

local function current_path(s: State): string?
	local t = find(s, s.sel)
	if t and t.anchor.path then
		return t.anchor.path
	end
	if s.active_path and doc_index(s, s.active_path) then
		return s.active_path
	end
	if s.data and s.data.documents and s.data.documents[1] then
		return s.data.documents[1].path
	end
	return s.new_path
end

local function write(s: State, args: { string }, stdin: string?, done: ((any) -> ())?)
	act.write(s.cx, args, stdin, function(out)
		if done then
			done(out)
		end
		load(s)
	end)
end

local function start_reply(s: State)
	local t = find(s, s.sel)
	if not t or read_only(s) then
		return
	end
	if t.status == "resolved" then
		s.cx:toast("info", t.id .. " is resolved", "Press R to reopen it first")
		return
	end
	local last = t.messages[#t.messages]
	if last and last.draft then
		s.compose = { kind = "edit", thread = t.id, message = last.id, text = last.body }
	else
		s.compose = { kind = "reply", thread = t.id, text = "" }
	end
	s.open[t.id] = true
end

local function save_compose(s: State)
	local c = s.compose
	if not c then
		return
	end
	s.compose = nil
	if not string.find(c.text, "%S") then
		return
	end
	if c.kind == "reply" and s.rv then
		write(s, { "thread", "reply", s.rv, c.thread :: string, "--body-file", "-" }, c.text)
	elseif c.kind == "edit" and s.rv then
		write(s, { "draft", "edit", s.rv, c.message :: string, "--body-file", "-" }, c.text)
	elseif c.kind == "new" then
		local function add(rv: string)
			local args = { "thread", "add", rv }
			if c.path then
				table.insert(args, "--file")
				table.insert(args, c.path)
			end
			if c.from and c.to then
				table.insert(args, "--range")
				table.insert(args, tostring(c.from) .. "-" .. tostring(c.to))
			end
			if c.severity then
				table.insert(args, "--severity")
				table.insert(args, c.severity)
			end
			table.insert(args, "--body-file")
			table.insert(args, "-")
			write(s, args, c.text, function(out)
				if out and out.thread then
					select(s, out.thread.id, true)
				end
			end)
		end
		if s.rv then
			add(s.rv)
		elseif s.new_path then
			-- First save on an unreviewed file creates the review (DOC-10).
			act.write(s.cx, { "review", "create", "--doc", s.new_path, "--reuse" }, nil, function(out)
				s.arg = out.review.pointer
				s.rv = out.id
				s.new_path = nil
				s.new_text = nil
				load(s)
				add(out.id)
			end)
		end
	end
end

local function new_comment(s: State, path: string?, from: number?, to: number?, block: string?)
	if read_only(s) then
		return
	end
	s.compose = { kind = "new", path = path, from = from, to = to, block = block, severity = "question", text = "" }
end

-- `c` with nothing selected: the selected thread's block.
local function block_comment(s: State)
	local t = find(s, s.sel)
	if t and t.anchor.kind == "text" and t.anchor.block then
		local di = doc_index(s, t.anchor.path)
		local d = di and s.data.documents[di]
		if d then
			for _, b in d.blocks do
				if b.id == t.anchor.block then
					new_comment(s, d.path, b.from, b.to, b.id)
					return
				end
			end
		end
	end
	new_comment(s, current_path(s), nil, nil, nil)
end

-- The window's selection arrived for a `c` press.
local function apply_selection(s: State, ranges: { any }?)
	if ranges and s.data and s.data.documents then
		for _, r in ranges do
			local di, bid = string.match(r.node or "", "%.d(%d+)%.(b%d+)$")
			local d = di and s.data.documents[tonumber(di) :: number]
			if d and r.of == "source" then
				for _, b in d.blocks do
					if b.id == bid then
						local from, to = model.block_range(b.from, b.to, r.from - b.offset, r.to - b.offset)
						if from then
							new_comment(s, d.path, from, to, b.id)
							s.cx:render()
							return
						end
					end
				end
			end
		end
	end
	block_comment(s)
	s.cx:render()
end

local function ask(s: State, thread: string?)
	if not s.rv or read_only(s) then
		return
	end
	if s.ask and s.ask.status == "sending" then
		return
	end
	local rv = s.rv :: string
	local review = s.data.review
	local id = shared.mint_ask(s.cx.pane)
	s.last_ask_thread = thread
	s.ask = { status = "sending", msg = if thread then "asking about " .. thread else "sending round" }
	local args = { "round", "send", rv }
	local t = find(s, thread)
	local has_drafts = if thread then (t ~= nil and #t.messages > 0 and t.messages[#t.messages].draft) else review.counts.drafts > 0
	if thread then
		table.insert(args, "--thread")
		table.insert(args, thread)
	end
	local waiting: { string } = {}
	for _, th in threads(s) do
		if th.waiting then
			table.insert(waiting, th.id)
		end
	end
	if thread and has_drafts and not table.find(waiting, thread) then
		table.insert(waiting, thread)
	end
	local base = { review = rv, root = review.root, agent_command = review.agent_command, thread = thread, round = review.round, waiting = waiting }
	if has_drafts then
		trv.run(args, nil, function(out, err)
			if err then
				shared.answer(id, false)
				s.ask = { status = "failed", msg = err.error }
				s.cx:toast("error", "Send failed", err.error)
			else
				base.round = out.round
				shared.answer(id, base)
				load(s)
			end
			s.cx:render()
		end)
	elseif thread or review.counts.waiting > 0 then
		shared.answer(id, base)
	else
		shared.answer(id, false)
		s.ask = { status = "failed", msg = "nothing to send: no drafts and no waiting threads" }
		return
	end
	s.cx:open("tern-review://ask?ask=" .. id)
end

local function delete_draft(s: State)
	local t = find(s, s.sel)
	if not t or not s.rv then
		return
	end
	local last = t.messages[#t.messages]
	if not (last and last.draft) then
		s.cx:toast("info", t.id .. " has no draft to delete")
		return
	end
	write(s, { "draft", "rm", s.rv, last.id })
end

local function toggle_file_viewed(s: State, path: string?)
	if not s.rv or not s.data or read_only(s) or not path then
		return
	end
	local di = doc_index(s, path)
	if not di then
		return
	end
	local on = s.data.documents[di].viewed
	write(s, { "viewed", if on then "unset" else "set", s.rv, "--file", path })
end

local function verb(s: State, name: string, id: string?)
	local t = find(s, id or s.sel)
	if name == "select" then
		select(s, id, false)
	elseif name == "reply" or name == "edit" then
		select(s, id, false)
		start_reply(s)
	elseif name == "resolve" and t and s.rv then
		write(s, { "thread", "resolve", s.rv, t.id })
	elseif name == "reopen" and t and s.rv then
		write(s, { "thread", "reopen", s.rv, t.id })
	elseif name == "apply" and t and s.rv then
		write(s, { "thread", "apply", s.rv, t.id }, nil, function(out)
			if out ~= nil then
				s.cx:toast("info", "Applied suggestion" .. (if t and t.anchor.path then " to " .. t.anchor.path else ""))
			end
		end)
	elseif name == "severity" and t and s.rv then
		write(s, { "thread", "severity", s.rv, t.id, "--severity", model.next_severity(t.severity) })
	elseif name == "delete" then
		select(s, id, false)
		delete_draft(s)
	elseif name == "ask" and t then
		ask(s, t.id)
	elseif name == "open" and s.data then
		local path = (t and t.anchor.path) or current_path(s)
		if path then
			local full = s.data.review.root .. "/" .. path
			act.open_place(s.cx, full, if t and t.anchor.at then act.line_of(full, t.anchor.at) else 1)
		end
	elseif name == "copy" and t and s.rv then
		s.cx:copy(s.rv .. "#" .. t.id)
		s.cx:toast("success", "Copied " .. s.rv .. "#" .. t.id)
	elseif (name == "toggle" or name == "collapse") and t then
		s.open[t.id] = collapsed(s, t)
	elseif name == "send" then
		ask(s, nil)
	elseif name == "viewed" then
		M.viewed(s, false)
	elseif name == "filter" then
		s.filter = model.next_filter(s.filter)
		sync_notes(s)
	elseif name == "help" then
		s.help = not s.help
	elseif name == "agent_next" or name == "agent_prev" then
		local nt = model.step(ordered(s), s.sel, if name == "agent_next" then 1 else -1, function(x)
			return model.needs_attention(x) and model.visible(x, s.filter)
		end)
		if nt then
			s.open[nt.id] = true
			select(s, nt.id, true)
		end
	end
end

function M.viewed(s: State, all: boolean)
	if not s.rv or not s.data or read_only(s) then
		return
	end
	if all then
		write(s, { "viewed", "set", s.rv, "--all" })
		return
	end
	toggle_file_viewed(s, current_path(s))
end

-- ---------- keys ----------

local function step_thread(s: State, dir: number, agent_only: boolean)
	local nt = model.step(ordered(s), s.sel, dir, function(x)
		return model.visible(x, s.filter) and (not agent_only or model.needs_attention(x))
	end)
	if nt then
		s.open[nt.id] = true
		select(s, nt.id, true)
	end
end

local function goto_next_unviewed(s: State)
	if not (s.data and s.data.documents) then
		return
	end
	local docs = s.data.documents
	local n = #docs
	if n == 0 then
		return
	end
	local cur = doc_index(s, current_path(s)) or 0
	for offset = 1, n do
		local i = ((cur + offset - 1) % n) + 1
		local d = docs[i]
		if not d.viewed then
			s.sel = nil
			s.active_path = d.path
			s.reveal = doc_node_prefix(s, i) .. ".fh-" .. tostring(i)
			return
		end
	end
	s.cx:toast("info", "All files viewed")
end

local function step_file(s: State, dir: number)
	if not (s.data and s.data.documents) then
		return
	end
	local n = #s.data.documents
	local cur = doc_index(s, current_path(s)) or 1
	local next_i = ((cur - 1 + dir) % n) + 1
	local path = s.data.documents[next_i].path
	s.active_path = path
	for _, t in ordered(s) do
		if t.anchor.path == path and model.visible(t, s.filter) then
			select(s, t.id, true)
			return
		end
	end
	s.sel = nil
	s.reveal = "h" .. tostring(next_i)
end

local function toggle_sidebar(s: State)
	s.sidebar_override = not has_sidebar(s)
	if s.sidebar_override and s.data and s.data.documents and #s.data.documents == 1 then
		s.side_tab = "threads"
	end
	sync_notes(s)
end

local function run_cmd(s: State, name: string)
	if s.gone then
		return
	end
	if name == "help" then
		s.help = not s.help
		s.cx:render()
		return
	end
	if s.help or s.confirm or s.compose then
		return
	end
	if s.waiting_agent == false then
		s.cx:status(nil)
	end
	local ro = read_only(s)
	if name == "next_thread" then
		step_thread(s, 1, true)
	elseif name == "prev_thread" then
		step_thread(s, -1, true)
	elseif name == "next_file" then
		step_file(s, 1)
	elseif name == "prev_file" then
		step_file(s, -1)
	elseif name == "next_unviewed" then
		goto_next_unviewed(s)
	elseif name == "toggle_thread" then
		verb(s, "toggle")
	elseif name == "toggle_all_threads" then
		s.all_collapsed = not s.all_collapsed
		s.open = {}
	elseif name == "cycle_filter" then
		verb(s, "filter")
	elseif name == "toggle_sidebar" and s.data and s.data.documents then
		toggle_sidebar(s)
	elseif name == "copy_ref" then
		verb(s, "copy")
	elseif name == "open_editor" then
		verb(s, "open")
	elseif ro then
		s.cx:toast("info", (s.rv or "Review") .. " is " .. tostring(s.data and s.data.review.state) .. "; it is read-only")
		return
	elseif name == "comment" then
		if s.new_path and not s.rv then
			new_comment(s, s.new_path, nil, nil, nil)
		else
			local token = shared.mint_selection(s.cx.pane)
			s.cx:open("tern-review://selection?token=" .. token .. "&pane=" .. tostring(s.cx.pane))
		end
	elseif name == "file_comment" then
		new_comment(s, current_path(s), nil, nil, nil)
	elseif name == "delete_draft" then
		delete_draft(s)
	elseif name == "cycle_severity" then
		verb(s, "severity")
	elseif name == "resolve" then
		verb(s, "resolve")
	elseif name == "reopen" then
		verb(s, "reopen")
	elseif name == "ask_thread" then
		local t = find(s, s.sel)
		ask(s, if t then t.id else nil)
	elseif name == "send_round" then
		ask(s, nil)
	elseif name == "mark_viewed" then
		M.viewed(s, false)
	elseif name == "mark_all_viewed" then
		M.viewed(s, true)
	end
	s.cx:render()
end

local function key(s: State, k: Key, cx: BlockCx): boolean?
	local cycle_severity = (k.name == "tab" and not k.ctrl and not k.meta and not k.alt)
		or (k.name == "t" and (k.ctrl or k.alt))
	if s.compose and s.compose.kind == "new" and cycle_severity then
		s.compose.severity = model.next_severity(s.compose.severity or "question")
		return true
	end
	if k.ctrl or k.meta then
		return false
	end
	if s.waiting_agent == false then
		cx:status(nil)
	end
	if s.gone then
		cx:exit(0)
		return true
	end
	if s.compose then
		local r = model.field_key(s.compose :: any, k.name, k.text, k.shift)
		if r == "save" then
			save_compose(s)
		elseif r == "cancel" then
			s.compose = nil
		end
		return r ~= nil
	end
	if s.help then
		if k.name == "escape" or k.name == "h" or k.text == "?" then
			s.help = false
			return true
		end
		return false
	end
	if s.confirm then
		if k.name == "escape" then
			s.confirm = nil
			return true
		elseif k.name == "enter" and s.confirm == "approve" and s.rv and not read_only(s) then
			s.confirm = nil
			write(s, { "review", "close", s.rv, "--state", "approved" })
			return true
		elseif k.name == "enter" and s.confirm == "close" and s.rv and not read_only(s) then
			s.confirm = nil
			write(s, { "review", "close", s.rv, "--state", "closed" })
			return true
		end
	end
	local ro = read_only(s)
	local ch = k.text or k.name
	if ch == "j" or k.name == "down" then
		step_thread(s, 1, false)
	elseif ch == "k" or k.name == "up" then
		step_thread(s, -1, false)
	elseif k.name == "enter" then
		if ro then
			cx:toast("info", (s.rv or "Review") .. " is " .. tostring(s.data and s.data.review.state) .. "; it is read-only")
		else
			start_reply(s)
		end
	else
		return false
	end
	return true
end

-- Node id of the compose field, for the `focus` op.
local function compose_node_id(s: State): string
	local c = s.compose :: Compose
	if not s.data then
		return "main.pending.field"
	end
	if c.kind ~= "new" then
		local t = find(s, c.thread)
		if t and t.anchor.kind == "review" then
			return body_prefix(s) .. ".top.t-" .. t.id .. ".compose.field"
		end
		local di = t and doc_index(s, t.anchor.path)
		return doc_node_prefix(s, di or 1) .. ".t-" .. tostring(c.thread) .. ".compose.field"
	end
	local di = doc_index(s, c.path)
	if not di then
		return body_prefix(s) .. ".top.pending.field"
	end
	return doc_node_prefix(s, di) .. ".pending.field"
end

-- ---------- view ----------

local function new_composer(c: Compose): Node
	local what = if c.from then "selected text" elseif c.path then c.path else "review"
	return ui_kit.composer_card({
		title = "New comment",
		anchor_label = what,
		text = c.text,
		severity = c.severity or "question",
		show_severity = true,
		key = "pending",
	})
end

local function view(s: State, _cx: BlockCx): BlockView
	if s.gone then
		return {
			main = ui.col({
				ui_kit.empty_state({
					icon = "inbox",
					title = "Review not found",
					text = "This review was removed. Press any key to close.",
					variant = "center",
				}),
			}),
		}
	end
	if not s.data then
		if s.new_path then
			local kids: { Node } = {
				ui.node("row", { key = "head", gap = "sm", align = "center", wrap = true }, {
					ui.badge("Not reviewed yet", "neutral"),
					ui.text({ ui.span(s.new_path :: string, "mono strong") }),
				}),
				ui.text({ ui.span("Press C to comment; the review starts when you save the first comment.", "muted") }),
			}
			if s.compose then
				table.insert(kids, new_composer(s.compose :: Compose))
			end
			if s.new_text then
				table.insert(kids, ui_kit.keyed(ui.md(s.new_text :: string, { run = false }), "preview", { max = { w = "82ch" } }))
			end
			return { main = ui.col(kids) }
		end
		if s.err then
			return { main = ui.col({ ui_kit.error_state("Could not load review", s.err, "refresh") }) }
		end
		return { main = ui.col({ ui_kit.loading_state("Loading review…") }) }
	end

	local r = s.data.review
	local agent_command = if r.agent_command ~= tern.json.null then r.agent_command else nil
	local docs = s.data.documents or {}
	local ro = read_only(s)
	local colors = act.colors()
	local ord = ordered(s)
	local agent_idx, agent_total = model.position(ord, s.sel, function(t)
		return model.needs_attention(t) and model.visible(t, s.filter)
	end)
	local unread_total = 0
	for _, t in ord do
		if t.unread > 0 then
			unread_total += t.unread
		end
	end

	local menu_items: { any } = {
		{ id = "collapse_all", label = "Collapse all threads", keys = { "X" } },
		{ id = "expand_all", label = "Expand all threads" },
		{ id = "mark_all_viewed", label = "Mark all viewed", keys = { "V" } },
		"-",
		{ id = "refresh", label = "Refresh" },
		{ id = "help", label = "Keyboard shortcuts", keys = { "?" } },
		"-",
	}
	if ro then
		table.insert(menu_items, { id = "reopen", label = "Reopen review", icon = "repeat" })
	else
		if unread_total > 0 then
			table.insert(menu_items, { id = "mark_all_read", label = "Mark all read", icon = "check" })
		end
		local pinned = agent_command and agent_command ~= ""
		table.insert(menu_items, { id = "pin_agent", label = if pinned then "Change pinned agent…" else "Pin agent…", icon = "terminal" })
		table.insert(menu_items, { id = "review_comment", label = "Add review comment", icon = "message" })
		table.insert(menu_items, { id = "approve", label = "Approve review", icon = "check" })
		table.insert(menu_items, { id = "close_review", label = "Close review", icon = "x", danger = true })
	end

	local header = ui_kit.header({
		title = tostring(r.title or (docs[1] and docs[1].path) or r.id),
		counts = r.counts,
		read_only = ro,
		state = r.state,
		round = r.round,
		agent_index = agent_idx,
		agent_total = agent_total,
		unread_total = unread_total,
		show_agent_nav = agent_total > 0,
		menu_label = "View",
		menu_items = menu_items,
		sending = s.ask ~= nil and s.ask.status == "sending",
		waiting_agent = s.waiting_agent,
	})

	local show_sidebar = has_sidebar(s)
	local path_text = if #docs > 1 then " · " .. (current_path(s) or "Review") else ""
	local bar_left: { Node } = {
		ui.button("", {
			icon = "sidebar", size = "sm", variant = "quiet", on = show_sidebar,
			title = "Toggle outline sidebar (b)", actions = { click = "toggle_sidebar" },
		}),
		ui.text({
			ui.span(r.id, "muted mono"),
			ui.span(path_text .. " · filter: " .. model.FILTER_LABELS[s.filter], "muted"),
		}),
	}
	if r.orphaned then
		table.insert(bar_left, ui.badge("orphaned", "warning"))
	end
	local toolbar = ui.node("row", { key = "bar", justify = "between", align = "center", gap = "sm", wrap = true }, {
		ui.node("row", { gap = "xs", align = "center" }, bar_left),
		ui_kit.filter_tabs(s.filter, filter_counts(s)),
	})

	local top_prefix = body_prefix(s) .. ".top"
	local top: { Node } = {}
	local by_block: { [string]: { model.Thread } } = {}
	local by_file: { [string]: { model.Thread } } = {}
	local doc_counts: { [string]: number } = {}
	local visible_count = 0
	local visible_threads: { model.Thread }? = nil
	if show_sidebar and (#docs == 1 or s.side_tab == "threads") then
		visible_threads = if s.filter == "all" then ord else {}
	end
	for _, t in ord do
		if model.visible(t, s.filter) then
			visible_count += 1
			if visible_threads and visible_threads ~= ord then
				table.insert(visible_threads, t)
			end
			local a = t.anchor
			if a.path then
				doc_counts[a.path] = (doc_counts[a.path] or 0) + 1
			end
			if a.kind == "review" then
				table.insert(top, ui_kit.thread_card(t, {
					selected = s.sel == t.id,
					collapsed = collapsed(s, t),
					read_only = ro,
					colors = colors,
					compose = s.compose,
					parent_id = top_prefix,
				}))
			elseif a.kind == "file" or a.block == nil then
				by_file[a.path or ""] = by_file[a.path or ""] or {}
				table.insert(by_file[a.path or ""], t)
			else
				local k = (a.path or "") .. "\0" .. a.block
				by_block[k] = by_block[k] or {}
				table.insert(by_block[k], t)
			end
		end
	end
	if s.compose and s.compose.kind == "new" and s.compose.path == nil then
		table.insert(top, new_composer(s.compose :: Compose))
	end

	local body_nodes: { Node } = {}
	if not ro and r.counts.files_total > 0 and r.counts.files_viewed >= r.counts.files_total and r.counts.open == 0 and r.counts.blocking == 0 and r.counts.drafts == 0 then
		table.insert(body_nodes, ui_kit.ready_banner("approve"))
	end
	if s.filter ~= "all" and visible_count == 0 then
		table.insert(body_nodes, ui_kit.empty_state({
			variant = "inline",
			frame = true,
			icon = "funnel",
			title = "No matching threads",
			text = "Filter: " .. model.FILTER_LABELS[s.filter],
			action_label = "Show all",
			action_id = "filter_all",
		}))
	end
	if #top > 0 then
		table.insert(body_nodes, ui.node("col", { key = "top", gap = "sm" }, top))
	end

	local c = s.compose
	for i, d in docs do
		local doc_prefix = doc_node_prefix(s, i)
		local kids: { Node } = {
			ui_kit.file_header({
				path = d.path,
				thread_count = doc_counts[d.path] or 0,
				viewed = d.viewed == true,
				foldable = false,
				read_only = ro,
				key = "fh-" .. tostring(i),
			}),
		}
		if d.media then
			table.insert(kids, ui.node("media", { key = "media", path = r.root .. "/" .. d.path }))
		end
		for _, t in (by_file[d.path] or {}) :: { model.Thread } do
			table.insert(kids, ui_kit.thread_card(t, {
				selected = s.sel == t.id,
				collapsed = collapsed(s, t),
				read_only = ro,
				colors = colors,
				compose = s.compose,
				parent_id = doc_prefix,
			}))
		end
		if c and c.kind == "new" and c.path == d.path and c.block == nil and c.from == nil then
			table.insert(kids, new_composer(c))
		end
		for _, b in d.blocks do
			local anchored = by_block[d.path .. "\0" .. b.id]
			table.insert(kids, ui_kit.keyed(ui.md(b.text, { run = false, cwd = r.root }), b.id, {
				max = { w = "82ch" },
				role = if anchored then "trv-annotated" else nil,
			}))
			for _, t in (anchored or {}) :: { model.Thread } do
				table.insert(kids, ui_kit.thread_card(t, {
					selected = s.sel == t.id,
					collapsed = collapsed(s, t),
					read_only = ro,
					colors = colors,
					compose = s.compose,
					parent_id = doc_prefix,
				}))
			end
			if c and c.kind == "new" and c.path == d.path and (c.block == b.id or (c.block == nil and c.from ~= nil and c.from >= b.from and c.from < b.to)) then
				table.insert(kids, new_composer(c))
			end
		end
		table.insert(body_nodes, ui.node("col", { key = "d" .. tostring(i), gap = "sm" }, kids))
	end

	local doc_body = ui.node("col", { key = "body", gap = "md", role = "trv-doc-body" }, body_nodes)
	local main_nodes: { Node } = { header, toolbar }
	if s.err then
		table.insert(main_nodes, ui_kit.error_state("Could not load review", s.err, "refresh"))
	end
	if show_sidebar then
		local side: { Node } = {
			if #docs > 1 then ui_kit.sidebar_tabs(s.side_tab, #docs, visible_count)
			else ui.text({ ui.span("Threads", "muted") }),
		}
		if visible_threads then
			table.insert(side, ui_kit.thread_list(visible_threads, {
				selected = s.sel, colors = colors, key = "threads", parent_id = "main.split.side",
			}))
		else
			table.insert(side, ui_kit.viewed_meter(r.counts.files_viewed, r.counts.files_total, "next_unviewed", {
				only_unviewed = s.only_unviewed,
				action = "toggle_unviewed",
			}))
			local entries: { model.FileEntry } = {}
			for _, d in docs do
				if not s.only_unviewed or not d.viewed then
					table.insert(entries, { path = d.path, viewed = d.viewed == true })
				end
			end
			if s.only_unviewed and #entries == 0 then
				table.insert(side, ui_kit.empty_state({
					variant = "inline", icon = "check", title = "All files viewed",
					action_label = "Show all", action_id = "toggle_unviewed",
				}))
			else
				local folders = model.build_file_tree(entries, threads(s), s.filter)
				ensure_open_dirs(folders, s.open_dirs)
				table.insert(side, ui_kit.file_tree(folders, {
					active_path = current_path(s),
					open_dirs = s.open_dirs,
					key = "files",
					parent_id = "main.split.side",
				}))
			end
		end
		local doc_sidebar = ui.node("col", { key = "side", gap = "xs" }, side)
		table.insert(main_nodes, ui.node("split", {
			key = "split", sizes = s.split_sizes, min = { "18ch", "40ch" }, variant = "hairline",
		}, { doc_sidebar, doc_body }))
	else
		table.insert(main_nodes, doc_body)
	end

	local confirm_node: Node? = nil
	if s.confirm == "approve" and not ro then
		local unviewed = math.max(0, r.counts.files_total - r.counts.files_viewed)
		confirm_node = ui_kit.confirm_strip({
			title = "Approve with unviewed files?",
			text = string.format(
				"%d of %d %s not marked viewed yet.",
				unviewed,
				r.counts.files_total,
				if r.counts.files_total == 1 then "file is" else "files are"
			),
			confirm_label = "Approve",
			confirm_action = "confirm_approve",
			cancel_action = "cancel_confirm",
			tone = "warning",
		})
	elseif s.confirm == "close" and not ro then
		confirm_node = ui_kit.confirm_strip({
			title = "Close this review without approving?",
			confirm_label = "Close review",
			confirm_action = "confirm_close",
			cancel_action = "cancel_confirm",
			tone = "error",
		})
	end

	return {
		main = ui.col(main_nodes),
		dock = ui_kit.status_dock({
			counts = r.counts,
			filter = s.filter,
			ask = s.ask,
			mode = "doc",
			agent_command = agent_command,
			read_only = ro,
			confirm = confirm_node,
		}),
		layer = if s.help then ui_kit.help_layer("doc") else nil,
	}
end

local function event(s: State, ev: UiEvent, cx: BlockCx)
	if ev.ev == "change" and ev.id == "main.split" and type(ev.value) == "table" then
		local a, b = ev.value[1], ev.value[2]
		if type(a) == "number" and type(b) == "number" then
			s.split_sizes = { a, b }
		end
	elseif ev.ev == "select" and type(ev.id) == "string" then
		local id: string = ev.id
		if string.match(id, "%.filter$") then
			if ev.item == "all" or ev.item == "open" or ev.item == "agent" or ev.item == "blocking" then
				s.filter = ev.item
				sync_notes(s)
			end
		elseif string.match(id, "%.severity$") then
			if s.compose and s.compose.kind == "new" and type(ev.item) == "string" then
				s.compose.severity = ev.item
			end
		elseif string.match(id, "%.side%-tab$") then
			if ev.item == "files" or ev.item == "threads" then
				s.side_tab = ev.item
			end
		elseif string.match(id, "%.threads$") and type(ev.item) == "string" then
			local tid = string.match(ev.item, "thread:(.+)$")
			if tid then
				s.open[tid] = true
				select(s, tid, true)
			end
		elseif string.match(id, "%.files$") and type(ev.item) == "string" then
			local item: string = ev.item
			local dir_path = string.match(item, "dir:(.+)$")
			local file_path = string.match(item, "file:(.+)$")
			if dir_path then
				s.open_dirs[dir_path] = not (s.open_dirs[dir_path] == true)
			elseif file_path then
				local di = doc_index(s, file_path)
				if di then
					s.active_path = file_path
					s.reveal = "d" .. tostring(di)
				end
			end
		end
	elseif ev.ev == "action" and type(ev.act) == "string" then
		local name: string = ev.act
		local val: string? = if type(ev.value) == "string" and ev.value ~= "" then ev.value else nil
		if name == "reopen" and val == nil then
			if s.rv and read_only(s) then
				write(s, { "review", "reopen", s.rv })
			end
			return
		end
		if name == "toggle_sidebar" then
			toggle_sidebar(s)
			return
		elseif name == "filter_all" then
			s.filter = "all"
			sync_notes(s)
			return
		elseif name == "cancel_confirm" then
			s.confirm = nil
			return
		elseif name == "collapse_all" then
			s.all_collapsed = true
			s.open = {}
			return
		elseif name == "expand_all" then
			s.all_collapsed = false
			s.open = {}
			return
		elseif name == "refresh" then
			s.first = true
			load(s)
			return
		elseif name == "next_unviewed" then
			goto_next_unviewed(s)
			return
		elseif name == "open_file" and val and s.data then
			act.open_place(s.cx, s.data.review.root .. "/" .. val, 1)
			return
		elseif name == "cancel_compose" then
			s.compose = nil
			return
		elseif name == "save_compose" then
			save_compose(s)
			return
		end
		local safe = name == "select" or name == "collapse" or name == "toggle" or name == "copy"
			or name == "copy_path"
			or name == "open" or name == "help" or name == "filter" or name == "toggle_unviewed"
			or name == "agent_next" or name == "agent_prev"
		if read_only(s) and not safe then
			return
		end
		if name == "send" then
			ask(s, nil)
		elseif name == "ask" then
			ask(s, val)
		elseif name == "retry_ask" then
			ask(s, s.last_ask_thread)
		elseif name == "pin_agent" and s.data then
			s.cx:open(ui_kit.pin_agent_url(s.cx.pane, s.rv, s.data.review.agent_command))
		elseif name == "approve" and s.rv then
			local counts = s.data and s.data.review.counts
			if counts and counts.files_total > counts.files_viewed then
				s.confirm = "approve"
			else
				s.confirm = nil
				write(s, { "review", "close", s.rv, "--state", "approved" })
			end
		elseif name == "confirm_approve" and s.rv then
			s.confirm = nil
			write(s, { "review", "close", s.rv, "--state", "approved" })
		elseif name == "close_review" and s.rv then
			s.confirm = "close"
		elseif name == "confirm_close" and s.rv then
			s.confirm = nil
			write(s, { "review", "close", s.rv, "--state", "closed" })
		elseif name == "mark_all_viewed" then
			M.viewed(s, true)
		elseif name == "mark_all_read" and s.rv then
			ui_kit.mark_all_read(s.cx, s.rv, threads(s), function() load(s) end)
		elseif name == "copy_path" and val then
			ui_kit.copy_path(s.cx, val)
		elseif name == "review_comment" then
			new_comment(s, nil, nil, nil, nil)
		elseif name == "file_comment" and val then
			new_comment(s, val, nil, nil, nil)
		elseif name == "toggle_unviewed" then
			s.only_unviewed = not s.only_unviewed
		elseif name == "toggle_viewed" and val then
			toggle_file_viewed(s, val)
		else
			verb(s, name, val)
		end
	elseif ev.ev == "focus" and s.compose and type(ev.id) == "string" then
		cx:frame({ { "focus", ev.id } })
	end
end

function M.define()
	tern.block.define("review-doc", {
		font = "sans",
		init = function(cx, args, saved)
			local arg = args[1] or ""
			local sidebar_override: boolean? = nil
			local side_tab: "files" | "threads" = "files"
			local split_sizes = { 0.24, 0.76 }
			if type(saved) == "table" then
				if saved.side_tab == "threads" then
					side_tab = "threads"
				end
				if saved.sidebar == false or (saved.side_tab ~= nil and saved.sidebar == true) then
					sidebar_override = saved.sidebar
				end
				if type(saved.split_sizes) == "table" and type(saved.split_sizes[1]) == "number" and type(saved.split_sizes[2]) == "number" then
					split_sizes = { saved.split_sizes[1], saved.split_sizes[2] }
				end
			end
			local s: State = {
				cx = cx,
				arg = arg,
				new_path = nil,
				new_text = nil,
				rv = nil,
				data = nil,
				err = nil,
				gone = false,
				loading = false,
				again = false,
				first = true,
				sel = nil,
				active_path = nil,
				open = {},
				all_collapsed = false,
				filter = "all",
				sidebar_override = sidebar_override,
				side_tab = side_tab,
				only_unviewed = type(saved) == "table" and saved.only_unviewed == true,
				split_sizes = split_sizes,
				open_dirs = {},
				help = false,
				compose = nil,
				confirm = nil,
				ask = nil,
				last_ask_thread = nil,
				waiting_agent = false,
				notes_sig = nil,
				reveal = nil,
			}
			shared.register(cx.pane, s, {
				changed = function(st: State, line: any)
					if line.kind == "review-gone" then
						st.gone = true
						shared.unwatch(st.cx.pane)
						st.cx:render()
					else
						load(st)
					end
				end,
				notes = function(st: State)
					return M.notes(st)
				end,
				config_changed = function(st: State)
					sync_notes(st)
					st.cx:render()
				end,
				select = function(st: State, thread: string)
					select(st, thread, true)
					st.open[thread] = true
					st.cx:render()
				end,
				selection = apply_selection,
				ref = function(st: State)
					return if st.rv and st.sel then st.rv .. "#" .. st.sel else nil
				end,
				files = function(st: State)
					local out = {}
					if st.data and st.data.documents then
						for _, d in st.data.documents do
							table.insert(out, { path = d.path, label = d.path, detail = if d.viewed then "viewed" else "not viewed" })
						end
					end
					return out
				end,
				goto_file = function(st: State, file: string)
					local di = doc_index(st, file)
					if di then
						st.sel = nil
						st.active_path = file
						st.reveal = "h" .. tostring(di)
						st.cx:render()
					end
				end,
				cmd = run_cmd,
				ask_update = function(st: State, status: string, msg: string?)
					st.ask = { status = status, msg = msg }
					if status == "asked" then
						st.waiting_agent = true
						st.cx:status("working", { msg = "waiting for the agent on " .. (st.rv or "") })
					end
					st.cx:render()
				end,
			})
			local path = string.match(arg, "^new:(.+)$")
			if path then
				s.new_path = path
				local ok, text = pcall(tern.fs.read, path, 4 * 1024 * 1024)
				s.new_text = if ok then text else nil
				local p = shared.take_pending(path)
				if p then
					s.compose = { kind = "new", path = path, from = p.from, to = p.to, severity = "question", text = "" }
				end
			else
				load(s)
			end
			return s
		end,
		save = function(s)
			return {
				sidebar = s.sidebar_override,
				side_tab = s.side_tab,
				only_unviewed = s.only_unviewed,
				split_sizes = s.split_sizes,
			}
		end,
		unmount = function(_s, cx)
			shared.unregister(cx.pane)
		end,
		title = function(s)
			if s.data then
				return s.data.review.id .. " · " .. tostring(s.data.review.title or "review")
			end
			if s.new_path then
				return "Review · " .. (string.match(s.new_path, "[^/]+$") or s.new_path)
			end
			return nil
		end,
		view = function(s, cx)
			local v = view(s, cx)
			if s.reveal then
				local target = s.reveal :: string
				s.reveal = nil
				local id = body_prefix(s) .. "." .. target
				if string.sub(target, 1, 2) == "t-" then
					local t = find(s, string.sub(target, 3))
					if t then
						if t.anchor.kind == "review" then
							id = body_prefix(s) .. ".top." .. target
						elseif t.anchor.path then
							local di = doc_index(s, t.anchor.path)
							if di then
								id = doc_node_prefix(s, di) .. "." .. target
							end
						end
					end
				elseif string.sub(target, 1, 5) == "main." then
					id = target
				elseif string.sub(target, 1, 1) == "h" or string.sub(target, 1, 1) == "d" then
					local di = tonumber(string.sub(target, 2))
					if di then
						id = doc_node_prefix(s, di) .. ".fh-" .. tostring(di)
					end
				end
				cx:frame({ { "reveal", id, "nearest" } })
			end
			if s.compose then
				cx:frame({ { "focus", compose_node_id(s) } })
			end
			return v
		end,
		key = key,
		event = event,
	})
end

return M
