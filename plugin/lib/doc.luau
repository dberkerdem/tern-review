--!strict
-- The `review-doc` block: a document review drawn in the host view. Each
-- top-level Markdown block is an `md` node; thread cards sit under the block
-- holding their quote. File and review comments sit at the top.

local model = require("./model")
local trv = require("./trv")
local shared = require("./shared")
local act = require("./act")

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
	open: { [string]: boolean },
	all_collapsed: boolean,
	filter: model.Filter,
	help: boolean,
	compose: Compose?,
	ask: { status: string, msg: string? }?,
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
		shared.watch(s.cx.pane, out.review.id, out.cursor)
		if out.documents and not s.compose then
			for _, d in out.documents do
				local p = shared.take_pending(out.review.root .. "/" .. d.path)
				if p then
					s.compose = { kind = "new", path = d.path, from = p.from, to = p.to, text = "" }
					break
				end
			end
		end
		if s.waiting_agent and out.review.counts.waiting == 0 then
			s.waiting_agent = false
			s.cx:status("done", { msg = "agent answered " .. out.review.id })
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
			if d then
				for _, b in d.blocks do
					if b.id == a.block then
						local from = a.at - b.from
						local to = math.min(from + #a.quote, b.to - b.from)
						if from >= 0 and to > from then
							table.insert(out, {
								id = t.id,
								ranges = { { node = "main.d" .. tostring(di) .. "." .. b.id, from = b.offset + from, to = b.offset + to, of = "source" } },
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
	s.compose = { kind = "new", path = path, from = from, to = to, block = block, text = "" }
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
			local di, bid = string.match(r.node or "", "^main%.d(%d+)%.(b%d+)$")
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
	s.ask = { status = "sending", msg = if thread then "asking about " .. thread else "sending round" }
	local args = { "round", "send", rv }
	local t = find(s, thread)
	local has_drafts = if thread then (t ~= nil and #t.messages > 0 and t.messages[#t.messages].draft) else review.counts.drafts > 0
	if thread then
		table.insert(args, "--thread")
		table.insert(args, thread)
	end
	local base = { review = rv, root = review.root, agent_command = review.agent_command, thread = thread, round = review.round }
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

local function verb(s: State, name: string, id: string?)
	local t = find(s, id or s.sel)
	if name == "select" then
		select(s, id, false)
	elseif name == "reply" then
		select(s, id, false)
		start_reply(s)
	elseif name == "resolve" and t and s.rv then
		write(s, { "thread", "resolve", s.rv, t.id })
	elseif name == "reopen" and t and s.rv then
		write(s, { "thread", "reopen", s.rv, t.id })
	elseif name == "apply" and t and s.rv then
		write(s, { "thread", "apply", s.rv, t.id })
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
	elseif name == "toggle" and t then
		s.open[t.id] = collapsed(s, t)
	elseif name == "send" then
		ask(s, nil)
	elseif name == "viewed" then
		M.viewed(s, false)
	elseif name == "filter" then
		s.filter = model.next_filter(s.filter)
	elseif name == "help" then
		s.help = not s.help
	elseif name == "agent_next" or name == "agent_prev" then
		local nt = model.step(ordered(s), s.sel, if name == "agent_next" then 1 else -1, function(x)
			return x.author == "agent" and model.visible(x, s.filter)
		end)
		if nt then
			select(s, nt.id, true)
			s.open[nt.id] = true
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
	local path = current_path(s)
	local di = doc_index(s, path)
	if not path or not di then
		return
	end
	local on = s.data.documents[di].viewed
	write(s, { "viewed", if on then "unset" else "set", s.rv, "--file", path })
end

-- ---------- keys ----------

local function step_thread(s: State, dir: number, agent_only: boolean)
	local nt = model.step(ordered(s), s.sel, dir, function(x)
		return model.visible(x, s.filter) and (not agent_only or x.author == "agent")
	end)
	if nt then
		select(s, nt.id, true)
		s.open[nt.id] = true
	end
end

local function step_file(s: State, dir: number)
	if not (s.data and s.data.documents) then
		return
	end
	local n = #s.data.documents
	local cur = doc_index(s, current_path(s)) or 1
	local next_i = ((cur - 1 + dir) % n) + 1
	local path = s.data.documents[next_i].path
	for _, t in ordered(s) do
		if t.anchor.path == path and model.visible(t, s.filter) then
			select(s, t.id, true)
			return
		end
	end
	s.sel = nil
	s.reveal = "h" .. tostring(next_i)
end

local function key(s: State, k: Key, cx: BlockCx): boolean?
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
	local ro = read_only(s)
	local ch = k.text or k.name
	if ch == "j" or k.name == "down" then
		step_thread(s, 1, false)
	elseif ch == "k" or k.name == "up" then
		step_thread(s, -1, false)
	elseif ch == "n" then
		step_thread(s, 1, true)
	elseif ch == "N" then
		step_thread(s, -1, true)
	elseif ch == "J" then
		step_file(s, 1)
	elseif ch == "K" then
		step_file(s, -1)
	elseif ch == "x" then
		verb(s, "toggle")
	elseif ch == "X" then
		s.all_collapsed = not s.all_collapsed
		s.open = {}
	elseif ch == "f" then
		verb(s, "filter")
	elseif ch == "h" or ch == "?" then
		s.help = true
	elseif ch == "y" then
		verb(s, "copy")
	elseif ch == "o" then
		verb(s, "open")
	elseif ro then
		if ch == "c" or ch == "C" or ch == "s" or ch == "a" or ch == "r" or ch == "R" or ch == "t" or ch == "d" or ch == "v" or ch == "V" or k.name == "enter" then
			cx:toast("info", (s.rv or "Review") .. " is " .. tostring(s.data and s.data.review.state) .. "; it is read-only")
			return true
		end
		return false
	elseif ch == "c" then
		if s.new_path and not s.rv then
			new_comment(s, s.new_path, nil, nil, nil)
			return true
		end
		-- The window reads the pressing client's selection and answers.
		local token = shared.mint_selection(cx.pane)
		cx:open("tern-review://selection?token=" .. token .. "&pane=" .. tostring(cx.pane))
	elseif ch == "C" then
		new_comment(s, current_path(s), nil, nil, nil)
	elseif k.name == "enter" then
		start_reply(s)
	elseif ch == "d" then
		delete_draft(s)
	elseif ch == "t" then
		verb(s, "severity")
	elseif ch == "r" then
		verb(s, "resolve")
	elseif ch == "R" then
		verb(s, "reopen")
	elseif ch == "a" then
		local t = find(s, s.sel)
		ask(s, if t then t.id else nil)
	elseif ch == "s" then
		ask(s, nil)
	elseif ch == "v" then
		M.viewed(s, false)
	elseif ch == "V" then
		M.viewed(s, true)
	else
		return false
	end
	return true
end

-- Node id of the compose field, for the `focus` op.
local function compose_node_id(s: State): string
	local c = s.compose :: Compose
	if c.kind ~= "new" then
		local t = find(s, c.thread)
		if t and t.anchor.kind == "review" then
			return "main.top.t-" .. t.id .. ".field"
		end
		local di = t and doc_index(s, t.anchor.path)
		return "main.d" .. tostring(di or 1) .. ".t-" .. tostring(c.thread) .. ".field"
	end
	if not s.data then
		return "main.pending.field"
	end
	local di = doc_index(s, c.path)
	if not di then
		return "main.top.pending.field"
	end
	return "main.d" .. tostring(di) .. ".pending.field"
end

-- ---------- view ----------

local function button(label: string, action: string, tone: string?): Node
	return ui.button(label, { size = "sm", variant = "quiet", tone = tone, actions = { click = action } })
end

local function editor(s: State): Node
	local c = s.compose :: Compose
	local place = if c.kind == "new" then "New comment" else "Reply"
	return ui.node("editor", {
		key = "field",
		text = c.text,
		placeholder = place .. ": Enter saves a draft, ⇧Enter adds a line, Esc leaves",
	})
end

local function message_node(m: model.Message, i: number): Node
	local who = if m.author == "agent" then (if m.outcome then "agent (" .. m.outcome .. ")" else "agent") else (if m.draft then "you (draft)" else "you")
	local tone = if m.author == "agent" then "accent" else (if m.draft then "muted" else nil)
	local head = ui.text({ ui.span(who, "strong" .. (if tone then " " .. tone else "")) })
	local body = ui.md(m.body, { run = false })
	local n = ui.col({ head, body })
	local p: { [string]: any } = n.p or {}
	p.key = "m" .. tostring(i)
	p.gap = "xs"
	n.p = p
	return n
end

local function card(s: State, t: model.Thread, colors: { [string]: string }): Node
	local tone = model.tone(t, colors)
	local head = {
		ui.span(t.id, "strong"),
		ui.span(" · " .. t.severity, tone),
		ui.span(" · " .. (if t.author == "agent" then "agent" else "you")),
		ui.span(" · " .. t.status, "muted"),
	}
	if t.outdated then
		table.insert(head, ui.span(" · outdated", "warning"))
	end
	if t.waiting then
		table.insert(head, ui.span(" · waiting for agent", "muted"))
	end
	if t.unread > 0 then
		table.insert(head, ui.span(" · " .. tostring(t.unread) .. " new", "accent"))
	end
	local is_collapsed = collapsed(s, t)
	local children: { Node } = {}
	if is_collapsed then
		children = { ui.text({ ui.span(model.summary(t), "muted") }) }
	else
		if t.outdated and t.anchor.quote then
			table.insert(children, ui.text({ ui.span("quote no longer in the file: ", "muted"), ui.span(t.anchor.quote, "code") }))
		end
		for i, m in t.messages do
			table.insert(children, message_node(m, i))
		end
		if t.suggestion then
			table.insert(children, ui.text({ ui.span(if t.applied_at then "suggested change (applied)" else "suggested change", "muted") }))
			table.insert(children, ui.code(t.suggestion))
		end
		if s.compose and s.compose.thread == t.id then
			table.insert(children, editor(s))
		end
		if not read_only(s) then
			local buttons = { button("Reply", "reply=" .. t.id) }
			if t.status == "open" then
				table.insert(buttons, button("Resolve", "resolve=" .. t.id))
			elseif t.status == "resolved" then
				table.insert(buttons, button("Reopen", "reopen=" .. t.id))
			end
			table.insert(buttons, button("Severity", "severity=" .. t.id))
			local last = t.messages[#t.messages]
			if last and last.draft then
				table.insert(buttons, button("Delete draft", "delete=" .. t.id, "error"))
			end
			if t.suggestion and not t.applied_at then
				table.insert(buttons, button("Apply", "apply=" .. t.id, "accent"))
			end
			table.insert(buttons, button("Ask agent", "ask=" .. t.id))
			table.insert(buttons, button("Copy ref", "copy=" .. t.id))
			table.insert(children, ui.row(buttons))
		end
	end
	local n = ui.card(head, children, { key = "t-" .. t.id, tone = tone, actions = { click = "select=" .. t.id } })
	local p: { [string]: any } = n.p or {}
	p.role = if s.sel == t.id then "trv-selected" else "trv-card"
	n.p = p
	return n
end

local function pending_card(s: State): Node
	local c = s.compose :: Compose
	local what = if c.from then "on the selected text" elseif c.path then "on " .. c.path else "on the review"
	local n = ui.card({ ui.span("New comment ", "strong"), ui.span(what, "muted") }, { editor(s) }, { key = "pending", tone = "accent" })
	return n
end

local function header(s: State): Node
	local r = s.data.review
	local c = r.counts
	local ord = ordered(s)
	local idx, total = model.position(ord, s.sel, function(t)
		return t.author == "agent" and model.visible(t, s.filter)
	end)
	local line1 = {
		ui.span(r.id, "strong"),
		ui.span(" · " .. tostring(r.title or "")),
	}
	if r.state ~= "active" then
		table.insert(line1, ui.span(" · " .. r.state .. " (read-only)", "warning"))
	end
	if r.orphaned then
		table.insert(line1, ui.span(" · orphaned", "warning"))
	end
	local line2 = ui.text({
		ui.span(string.format("open %d · blocking %d · waiting %d · new %d · drafts %d · viewed %d/%d", c.open, c.blocking, c.waiting, c.unread, c.drafts, c.files_viewed, c.files_total), "muted"),
		ui.span(" · filter: " .. model.FILTER_LABELS[s.filter], "muted"),
	})
	local count = ui.text({ ui.span(string.format("agent %d/%d", idx, total), "muted num") })
	local cp: { [string]: any } = count.p or {}
	cp.role = "trv-count"
	count.p = cp
	local nav = ui.row({
		button("↓ agent", "agent_next"),
		button("↑ agent", "agent_prev"),
		count,
		button("Send round", "send", "accent"),
		button("Help", "help"),
	})
	local kids = { ui.text(line1), line2, nav }
	if s.ask then
		local a = s.ask :: { status: string, msg: string? }
		table.insert(kids, ui.text({ ui.span(a.msg or a.status, if a.status == "failed" then "error" else "muted") }))
	end
	if s.err then
		table.insert(kids, ui.text({ ui.span(s.err :: string, "error") }))
	end
	local n = ui.col(kids)
	local p: { [string]: any } = n.p or {}
	p.key = "head"
	n.p = p
	return n
end

local function help_layer(): Node
	local sections = {}
	for _, g in model.help_rows("doc") do
		local rows = {}
		for _, r in g.rows do
			table.insert(rows, { { r.keys }, { r.doc } })
		end
		table.insert(sections, ui.section(g.group, { ui.kv(rows) }))
	end
	table.insert(sections, ui.text({ ui.span("Tern shortcuts (⌘P, ⇧⌘F, ⇧⌘⏎) still work. Esc or h closes.", "muted") }))
	local n = ui.card("Review keys", sections, { key = "help", tone = "accent" })
	return ui.col({ n })
end

local function view(s: State, _cx: BlockCx): any
	if s.gone then
		return { main = ui.col({ ui.card("Review not found", { ui.text("This review was removed. Press any key to close.") }, { tone = "warning" }) }) }
	end
	if not s.data then
		if s.new_path then
			local kids = {
				ui.text({ ui.span("Not reviewed yet: ", "muted"), ui.span(s.new_path :: string, "path") }),
				ui.text({ ui.span("Press C to comment; the review starts when you save the first comment.", "muted") }),
			}
			if s.compose then
				table.insert(kids, pending_card(s))
			end
			if s.new_text then
				table.insert(kids, ui.md(s.new_text :: string, { run = false }))
			end
			return { main = ui.col(kids) }
		end
		return { main = ui.col({ if s.err then ui.text({ ui.span(s.err :: string, "error") }) else ui.progress(nil, "Loading review") }) }
	end
	local colors = act.colors()
	local main: { Node } = { header(s) }
	local top: { Node } = {}
	local by_block: { [string]: { model.Thread } } = {}
	local by_file: { [string]: { model.Thread } } = {}
	for _, t in ordered(s) do
		if model.visible(t, s.filter) then
			local a = t.anchor
			if a.kind == "review" then
				table.insert(top, card(s, t, colors))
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
		table.insert(top, pending_card(s))
	end
	if #top > 0 then
		local n = ui.col(top)
		local p: { [string]: any } = n.p or {}
		p.key = "top"
		n.p = p
		table.insert(main, n)
	end
	for i, d in s.data.documents do
		local kids: { Node } = {}
		local h = ui.row({
			ui.text({ ui.span(d.path, "path strong") }),
			ui.badge(if d.viewed then "viewed" else "not viewed", if d.viewed then "success" else "muted"),
		})
		local hp: { [string]: any } = h.p or {}
		hp.key = "h"
		h.p = hp
		table.insert(kids, h)
		if d.media then
			table.insert(kids, ui.node("media", { key = "media", path = s.data.review.root .. "/" .. d.path }))
		end
		for _, t in (by_file[d.path] or {}) :: { model.Thread } do
			table.insert(kids, card(s, t, colors))
		end
		local c = s.compose
		if c and c.kind == "new" and c.path == d.path and c.block == nil and c.from == nil then
			table.insert(kids, pending_card(s))
		end
		for _, b in d.blocks do
			local md = ui.md(b.text, { run = false, cwd = s.data.review.root })
			local mp: { [string]: any } = md.p or {}
			mp.key = b.id
			md.p = mp
			table.insert(kids, md)
			for _, t in (by_block[d.path .. "\0" .. b.id] or {}) :: { model.Thread } do
				table.insert(kids, card(s, t, colors))
			end
			if c and c.kind == "new" and c.path == d.path and (c.block == b.id or (c.block == nil and c.from ~= nil and c.from >= b.from and c.from < b.to)) then
				table.insert(kids, pending_card(s))
			end
		end
		local col = ui.col(kids)
		local p: { [string]: any } = col.p or {}
		p.key = "d" .. tostring(i)
		col.p = p
		table.insert(main, col)
	end
	return { main = ui.col(main), layer = if s.help then help_layer() else nil }
end

local function event(s: State, ev: any, cx: BlockCx)
	if ev.ev == "action" and type(ev.act) == "string" then
		local name: string = ev.act
		local safe = name == "select" or name == "copy" or name == "help" or name == "filter" or name == "agent_next" or name == "agent_prev"
		if read_only(s) and not safe then
			return
		end
		if name == "send" then
			ask(s, nil)
		elseif name == "ask" then
			ask(s, ev.value)
		else
			verb(s, name, if ev.value ~= "" then ev.value else nil)
		end
	elseif ev.ev == "focus" and s.compose then
		cx:frame({ { "focus", ev.id } })
	end
end

function M.define()
	tern.block.define("review-doc", {
		font = "sans",
		init = function(cx, args, _saved)
			local arg = args[1] or ""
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
				open = {},
				all_collapsed = false,
				filter = "all",
				help = false,
				compose = nil,
				ask = nil,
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
						st.reveal = "h" .. tostring(di)
						st.cx:render()
					end
				end,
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
					s.compose = { kind = "new", path = path, from = p.from, to = p.to, text = "" }
				end
			else
				load(s)
			end
			return s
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
				local id = "main." .. target
				if string.sub(target, 1, 2) == "t-" then
					local t = find(s, string.sub(target, 3))
					if t and t.anchor.path then
						local di = doc_index(s, t.anchor.path)
						id = if t.anchor.kind == "review" then "main.top." .. target else "main.d" .. tostring(di) .. "." .. target
					end
				elseif string.sub(target, 1, 1) == "h" then
					id = "main.d" .. string.sub(target, 2) .. ".h"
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
