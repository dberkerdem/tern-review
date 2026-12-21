--!strict
-- The `review-git` block service: builds the model (commits, files, diff
-- rows, threads) for the `ui.luau` bundle, and handles its keys and events.
-- Diffs come from `trv review show --sha` (the plugin never runs git).

local model = require("./model")
local trv = require("./trv")
local shared = require("./shared")
local act = require("./act")

local M = {}

type Row = {
	key: string,
	kind: string, -- "file" | "hunk" | "line" | "thread" | "pending" | "note"
	path: string?,
	text: string?,
	lk: string?, -- line kind: context | add | del
	old: number?,
	new: number?,
	thread: string?,
}

type Compose = { kind: string, thread: string?, message: string?, path: string?, side: string?, from: number?, to: number?, text: string }

export type State = {
	cx: BlockCx,
	pointer: string,
	rv: string?,
	data: any?,
	commit: number, -- index into data.commits
	diff: { any }?, -- FileDiff list of the shown commit
	diff_sha: string?,
	rows: { Row },
	cursor: number, -- index into rows (line rows only)
	anchor: number?, -- selection anchor (line row index)
	sel: string?,
	open: { [string]: boolean },
	all_collapsed: boolean,
	filter: model.Filter,
	help: boolean,
	compose: Compose?,
	ask: { status: string, msg: string? }?,
	gone: boolean,
	err: string?,
	loading: boolean,
	again: boolean,
	first: boolean,
	waiting_agent: boolean,
	scroll: string?,
	split: boolean, -- side-by-side view
	since: boolean, -- only commits after the last look
}

local function threads(s: State): { model.Thread }
	return if s.data then s.data.threads else {}
end

local function find(s: State, id: string?): model.Thread?
	for _, t in threads(s) do
		if t.id == id then
			return t
		end
	end
	return nil
end

local function cur_sha(s: State): string?
	local c = s.data and s.data.commits[s.commit]
	return c and c.sha
end

local function read_only(s: State): boolean
	return s.data ~= nil and s.data.review.state ~= "active"
end

local function positions(s: State): { [string]: number }
	local p: { [string]: number } = {}
	if s.data then
		for ci, c in s.data.commits do
			for fi, f in c.files do
				p[c.sha .. "\0" .. f.path] = ci * 10000 + fi
			end
		end
	end
	return p
end

local function ordered(s: State): { model.Thread }
	return model.reading_order(threads(s), positions(s))
end

local function collapsed(s: State, t: model.Thread): boolean
	local o = s.open[t.id]
	if o ~= nil then
		return not o
	end
	return s.all_collapsed or t.status == "resolved"
end

-- ---------- rows ----------

local function build_rows(s: State)
	local rows: { Row } = {}
	local sha = cur_sha(s)
	local by_line: { [string]: { model.Thread } } = {}
	local by_file: { [string]: { model.Thread } } = {}
	for _, t in ordered(s) do
		local a = t.anchor
		local kind: string = a.kind
		local here = a.sha == sha or (a.sha == nil and kind == "file")
		if here and a.path and model.visible(t, s.filter) then
			if kind == "lines" then
				local k = a.path .. "\0" .. tostring(a.side) .. "\0" .. tostring(a.line_end)
				by_line[k] = by_line[k] or {}
				table.insert(by_line[k], t)
			else
				by_file[a.path] = by_file[a.path] or {}
				table.insert(by_file[a.path], t)
			end
		end
	end
	local c = s.compose
	for fi, f in (s.diff or {}) :: { any } do
		table.insert(rows, { key = "f" .. fi, kind = "file", path = f.path, text = f.status })
		for _, t in (by_file[f.path] or {}) :: { model.Thread } do
			table.insert(rows, { key = "t-" .. t.id, kind = "thread", thread = t.id, path = f.path })
		end
		if c and c.kind == "new" and c.path == f.path and c.from == nil then
			table.insert(rows, { key = "pending", kind = "pending", path = f.path })
		end
		for hi, h in f.hunks do
			table.insert(rows, { key = string.format("f%dh%d", fi, hi), kind = "hunk", path = f.path, text = h.header })
			for li, l in h.lines do
				table.insert(rows, {
					key = string.format("f%dh%dl%d", fi, hi, li),
					kind = "line",
					path = f.path,
					lk = l.kind,
					old = if l.old ~= tern.json.null then l.old else nil,
					new = if l.new ~= tern.json.null then l.new else nil,
					text = l.text,
				})
				local function attach(side: string, n: number?)
					if n then
						for _, t in (by_line[f.path .. "\0" .. side .. "\0" .. tostring(n)] or {}) :: { model.Thread } do
							table.insert(rows, { key = "t-" .. t.id, kind = "thread", thread = t.id, path = f.path })
						end
						if c and c.kind == "new" and c.path == f.path and c.side == side and c.to == n then
							table.insert(rows, { key = "pending", kind = "pending", path = f.path })
						end
					end
				end
				attach("new", if l.new ~= tern.json.null then l.new else nil)
				if l.kind == "del" then
					attach("old", l.old)
				end
			end
		end
	end
	-- Threads on this commit whose file or line is gone from the diff.
	local shown: { [string]: boolean } = {}
	for _, r in rows do
		if r.thread then
			shown[r.thread] = true
		end
	end
	for _, t in ordered(s) do
		if t.anchor.sha == sha and not shown[t.id] and model.visible(t, s.filter) then
			table.insert(rows, { key = "t-" .. t.id, kind = "thread", thread = t.id, path = t.anchor.path })
		end
	end
	s.rows = rows
	if s.cursor > #rows or (rows[s.cursor] and rows[s.cursor].kind ~= "line") then
		s.cursor = 0
	end
	if s.cursor == 0 then
		for i, r in rows do
			if r.kind == "line" then
				s.cursor = i
				break
			end
		end
	end
end

-- ---------- loading ----------

local load: (s: State) -> ()

load = function(s: State)
	if s.loading then
		s.again = true
		return
	end
	s.loading = true
	local target = s.rv or s.pointer
	local args = { "review", "show", target }
	if s.first then
		table.insert(args, "--refresh")
	end
	if s.since then
		table.insert(args, "--since-last-look")
	end
	local want = cur_sha(s)
	if want then
		table.insert(args, "--sha")
		table.insert(args, want)
	end
	trv.run(args, nil, function(out, err)
		s.loading = false
		if not act.alive(s.cx.pane) then
			return
		end
		if err then
			if err.kind == "not_found" and not want then
				s.gone = true
				shared.unwatch(s.cx.pane)
			elseif err.kind == "not_found" then
				-- The shown commit left the review (rebase): show the first one.
				s.diff_sha = nil
				s.commit = 1
				s.data = nil
				s.loading = false
				load(s)
				return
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
		if s.commit < 1 or s.commit > #out.commits then
			s.commit = math.max(1, #out.commits)
		end
		local c = out.commits[s.commit]
		if c and c.diff then
			s.diff = c.diff
			s.diff_sha = c.sha
		elseif c and s.diff_sha ~= c.sha then
			-- First load: fetch the diff of the chosen commit.
			s.diff = nil
			s.again = true
		end
		if s.waiting_agent and out.review.counts.waiting == 0 then
			s.waiting_agent = false
			s.cx:status("done", { msg = "agent answered " .. out.review.id })
		end
		build_rows(s)
		s.cx:render()
		if s.again then
			s.again = false
			load(s)
		end
	end)
end

local function show_commit(s: State, i: number)
	if not s.data or i < 1 or i > #s.data.commits then
		return
	end
	if i ~= s.commit then
		s.commit = i
		s.diff = nil
		s.diff_sha = nil
		s.cursor = 0
		s.anchor = nil
		s.rows = {}
		load(s)
	end
end

-- ---------- actions ----------

local function write(s: State, args: { string }, stdin: string?, done: ((any) -> ())?)
	act.write(s.cx, args, stdin, function(out)
		if done then
			done(out)
		end
		load(s)
	end)
end

local function select(s: State, id: string?)
	s.sel = id
	local t = find(s, id)
	if t and t.unread > 0 and s.rv and not read_only(s) then
		trv.run({ "thread", "seen", s.rv, t.id }, nil, function() end)
	end
	if t and t.anchor.sha and t.anchor.sha ~= cur_sha(s) and s.data then
		for i, c in s.data.commits do
			if c.sha == t.anchor.sha then
				show_commit(s, i)
			end
		end
	end
	if id then
		s.scroll = "t-" .. id
	end
end

-- Lines covered by the cursor or the selection: side, first and last number.
local function selected_lines(s: State): (string?, string?, number?, number?)
	local a = s.anchor or s.cursor
	local lo, hi = math.min(a, s.cursor), math.max(a, s.cursor)
	local path: string? = nil
	local news, olds = {}, {}
	local only_old = true
	for i = lo, hi do
		local r = s.rows[i]
		if r and r.kind == "line" then
			path = path or r.path
			if r.path == path then
				if r.new then
					table.insert(news, r.new)
					only_old = false
				end
				if r.old then
					table.insert(olds, r.old)
				end
			end
		end
	end
	if not path then
		return nil, nil, nil, nil
	end
	local list = if only_old then olds else news
	local side = if only_old then "old" else "new"
	if #list == 0 then
		return nil, nil, nil, nil
	end
	return path, side, math.min(table.unpack(list)), math.max(table.unpack(list))
end

local function save_compose(s: State)
	local c = s.compose
	s.compose = nil
	if not c or not string.find(c.text, "%S") or not s.rv then
		return
	end
	local rv = s.rv :: string
	if c.kind == "reply" then
		write(s, { "thread", "reply", rv, c.thread :: string, "--body-file", "-" }, c.text)
	elseif c.kind == "edit" then
		write(s, { "draft", "edit", rv, c.message :: string, "--body-file", "-" }, c.text)
	else
		local args = { "thread", "add", rv }
		if c.path then
			table.insert(args, "--file")
			table.insert(args, c.path)
			local sha = cur_sha(s)
			if sha then
				table.insert(args, "--sha")
				table.insert(args, sha)
			end
		end
		if c.from and c.to and c.side then
			table.insert(args, "--side")
			table.insert(args, c.side)
			table.insert(args, "--lines")
			table.insert(args, tostring(c.from) .. "-" .. tostring(c.to))
		end
		table.insert(args, "--body-file")
		table.insert(args, "-")
		write(s, args, c.text, function(out)
			if out and out.thread then
				select(s, out.thread.id)
			end
		end)
	end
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
	s.compose = if last and last.draft then { kind = "edit", thread = t.id, message = last.id, text = last.body } else { kind = "reply", thread = t.id, text = "" }
	s.open[t.id] = true
end

local function ask(s: State, thread: string?)
	if not s.rv or read_only(s) or (s.ask and s.ask.status == "sending") then
		return
	end
	local review = s.data.review
	local id = shared.mint_ask(s.cx.pane)
	local base = { review = s.rv, root = review.root, agent_command = review.agent_command, thread = thread, round = review.round }
	local t = find(s, thread)
	local has_drafts = if thread then (t ~= nil and t.messages[#t.messages].draft) else review.counts.drafts > 0
	s.ask = { status = "sending", msg = if thread then "asking about " .. thread else "sending round" }
	if has_drafts then
		local args = { "round", "send", s.rv :: string }
		if thread then
			table.insert(args, "--thread")
			table.insert(args, thread)
		end
		trv.run(args, nil, function(out, err)
			if err then
				shared.answer(id, false)
				s.ask = { status = "failed", msg = err.error }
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

local function move_cursor(s: State, dir: number, extend: boolean)
	local i = s.cursor
	repeat
		i += dir
	until i < 1 or i > #s.rows or s.rows[i].kind == "line"
	if i >= 1 and i <= #s.rows then
		if extend then
			s.anchor = s.anchor or s.cursor
		else
			s.anchor = nil
		end
		s.cursor = i
		s.scroll = s.rows[i].key
	end
end

local function step_file(s: State, dir: number)
	local path = s.rows[s.cursor] and s.rows[s.cursor].path
	local i = s.cursor
	while true do
		i += dir
		local r = s.rows[i]
		if not r then
			return
		end
		if r.kind == "line" and r.path ~= path then
			if dir < 0 then
				-- Go to the first line of that file.
				local p = r.path
				while s.rows[i - 1] and s.rows[i - 1].path == p do
					i -= 1
				end
				while s.rows[i] and s.rows[i].kind ~= "line" do
					i += 1
				end
			end
			s.cursor = i
			s.anchor = nil
			s.scroll = s.rows[i].key
			return
		end
	end
end

local function step_thread(s: State, dir: number)
	local nt = model.step(ordered(s), s.sel, dir, function(x)
		return x.author == "agent" and model.visible(x, s.filter)
	end)
	if nt then
		select(s, nt.id)
		s.open[nt.id] = true
	end
end

local function viewed(s: State, all: boolean)
	local sha = cur_sha(s)
	if not s.rv or not sha or read_only(s) then
		return
	end
	if all then
		write(s, { "viewed", "set", s.rv :: string, "--all", "--sha", sha })
		return
	end
	local r = s.rows[s.cursor]
	if not r or not r.path then
		return
	end
	local on = false
	for _, f in s.data.commits[s.commit].files do
		if f.path == r.path then
			on = f.viewed
		end
	end
	write(s, { "viewed", if on then "unset" else "set", s.rv :: string, "--file", r.path :: string, "--sha", sha })
end

local function verb(s: State, name: string, id: string?)
	local t = find(s, id or s.sel)
	if name == "select" then
		select(s, id)
	elseif name == "line" and id then
		local i = tonumber(id)
		if i and s.rows[i] and s.rows[i].kind == "line" then
			s.anchor = nil
			s.cursor = i
		end
	elseif name == "extend" and id then
		local i = tonumber(id)
		if i and s.rows[i] and s.rows[i].kind == "line" then
			s.anchor = s.anchor or s.cursor
			s.cursor = i
		end
	elseif name == "commit" and id then
		show_commit(s, tonumber(id) or s.commit)
	elseif name == "reply" then
		select(s, id)
		start_reply(s)
	elseif name == "resolve" and t and s.rv then
		write(s, { "thread", "resolve", s.rv :: string, t.id })
	elseif name == "reopen" and t and s.rv then
		write(s, { "thread", "reopen", s.rv :: string, t.id })
	elseif name == "apply" and t and s.rv then
		write(s, { "thread", "apply", s.rv :: string, t.id })
	elseif name == "severity" and t and s.rv then
		write(s, { "thread", "severity", s.rv :: string, t.id, "--severity", model.next_severity(t.severity) })
	elseif name == "delete" and t and s.rv then
		local last = t.messages[#t.messages]
		if last and last.draft then
			write(s, { "draft", "rm", s.rv :: string, last.id })
		end
	elseif name == "ask" then
		ask(s, if t then t.id else nil)
	elseif name == "copy" and t and s.rv then
		s.cx:copy(s.rv .. "#" .. t.id)
		s.cx:toast("success", "Copied " .. s.rv .. "#" .. t.id)
	elseif name == "toggle" and t then
		s.open[t.id] = collapsed(s, t)
	elseif name == "open" and s.data then
		local r = s.rows[s.cursor]
		local path = (t and t.anchor.path) or (r and r.path)
		local line = (t and t.anchor.line_start) or (r and (r.new or r.old)) or 1
		if path then
			act.open_place(s.cx, s.data.review.root .. "/" .. path, line)
		end
	elseif name == "send" then
		ask(s, nil)
	elseif name == "filter" then
		s.filter = model.next_filter(s.filter)
		build_rows(s)
	elseif name == "help" then
		s.help = not s.help
	elseif name == "agent_next" then
		step_thread(s, 1)
	elseif name == "agent_prev" then
		step_thread(s, -1)
	end
end

local apply_selection: (s: State, ranges: { any }?) -> ()

-- ---------- keys ----------

local function key(s: State, k: Key, cx: BlockCx): boolean?
	if k.ctrl or k.meta then
		return false
	end
	if not s.waiting_agent then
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
		build_rows(s)
		return r ~= nil
	end
	if s.help then
		if k.name == "escape" or k.name == "h" or k.text == "?" then
			s.help = false
			return true
		end
		return false
	end
	local ch = k.text or k.name
	local ro = read_only(s)
	if (ch == "j" or k.name == "down") and not k.shift then
		move_cursor(s, 1, false)
	elseif (ch == "k" or k.name == "up") and not k.shift then
		move_cursor(s, -1, false)
	elseif k.name == "down" and k.shift then
		move_cursor(s, 1, true)
	elseif k.name == "up" and k.shift then
		move_cursor(s, -1, true)
	elseif ch == "n" then
		step_thread(s, 1)
	elseif ch == "N" then
		step_thread(s, -1)
	elseif ch == "J" then
		step_file(s, 1)
	elseif ch == "K" then
		step_file(s, -1)
	elseif ch == "]" then
		show_commit(s, s.commit + 1)
	elseif ch == "[" then
		show_commit(s, s.commit - 1)
	elseif ch == "x" then
		verb(s, "toggle")
		build_rows(s)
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
	elseif k.name == "escape" then
		s.anchor = nil
	elseif ro then
		return false
	elseif ch == "c" then
		if s.anchor then
			apply_selection(s, nil)
		else
			-- A mouse selection in the diff wins over the cursor line.
			local token = shared.mint_selection(cx.pane)
			cx:open("tern-review://selection?token=" .. token .. "&pane=" .. tostring(cx.pane))
		end
	elseif ch == "C" then
		local r = s.rows[s.cursor]
		if r and r.path then
			s.compose = { kind = "new", path = r.path, text = "" }
			build_rows(s)
		end
	elseif k.name == "enter" then
		start_reply(s)
	elseif ch == "d" then
		verb(s, "delete")
	elseif ch == "t" then
		verb(s, "severity")
	elseif ch == "r" then
		verb(s, "resolve")
	elseif ch == "R" then
		verb(s, "reopen")
	elseif ch == "a" then
		verb(s, "ask")
	elseif ch == "s" then
		ask(s, nil)
	elseif ch == "v" then
		viewed(s, false)
	elseif ch == "V" then
		viewed(s, true)
	else
		return false
	end
	return true
end

-- ---------- view ----------

local ui = tern.ui

local function button(label: string, action: string, tone: string?): Node
	return ui.button(label, { size = "sm", variant = "quiet", tone = tone, actions = { click = action } })
end

local function keyed(n: Node, key: string, extra: { [string]: any }?): Node
	local p: { [string]: any } = n.p or {}
	p.key = key
	for k, v in (extra or {}) :: { [string]: any } do
		p[k] = v
	end
	n.p = p
	return n
end

local function field(s: State): Node
	return ui.node("editor", {
		key = "field",
		text = (s.compose :: Compose).text,
		placeholder = "Enter saves a draft, ⇧Enter adds a line, Esc leaves",
	})
end

local function thread_card(s: State, t: model.Thread, colors: { [string]: string }): Node
	local tone = model.tone(t, colors)
	local head = { ui.span(t.id, "strong"), ui.span(" · " .. t.severity, tone), ui.span(" · " .. (if t.author == "agent" then "agent" else "you")), ui.span(" · " .. t.status, "muted") }
	if t.anchor.kind == "lines" then
		table.insert(head, ui.span(string.format(" · %s %d-%d", tostring(t.anchor.side), t.anchor.line_start or 0, t.anchor.line_end or 0), "muted"))
	end
	if t.outdated then
		table.insert(head, ui.span(" · outdated", "warning"))
	end
	if t.waiting then
		table.insert(head, ui.span(" · waiting for agent", "muted"))
	end
	if t.unread > 0 then
		table.insert(head, ui.span(" · " .. tostring(t.unread) .. " new", "accent"))
	end
	local kids: { Node } = {}
	if collapsed(s, t) then
		kids = { ui.text({ ui.span(model.summary(t), "muted") }) }
	else
		if t.outdated and t.anchor.quote then
			table.insert(kids, ui.text({ ui.span("no longer in the diff: ", "muted") }))
			table.insert(kids, ui.code(t.anchor.quote :: string))
		end
		for i, m in t.messages do
			local who = if m.author == "agent" then (if m.outcome then "agent (" .. m.outcome .. ")" else "agent") else (if m.draft then "you (draft)" else "you")
			table.insert(kids, keyed(ui.col({ ui.text({ ui.span(who, "strong") }), ui.md(m.body, { run = false }) }), "m" .. tostring(i), { gap = "xs" }))
		end
		if t.suggestion then
			table.insert(kids, ui.text({ ui.span(if t.applied_at then "suggested change (applied)" else "suggested change", "muted") }))
			table.insert(kids, ui.code(t.suggestion :: string))
		end
		if s.compose and s.compose.thread == t.id then
			table.insert(kids, field(s))
		end
		if not read_only(s) then
			local b = { button("Reply", "reply=" .. t.id) }
			if t.status == "open" then
				table.insert(b, button("Resolve", "resolve=" .. t.id))
			elseif t.status == "resolved" then
				table.insert(b, button("Reopen", "reopen=" .. t.id))
			end
			table.insert(b, button("Severity", "severity=" .. t.id))
			local last = t.messages[#t.messages]
			if last and last.draft then
				table.insert(b, button("Delete draft", "delete=" .. t.id, "error"))
			end
			if t.suggestion and not t.applied_at then
				table.insert(b, button("Apply", "apply=" .. t.id, "accent"))
			end
			table.insert(b, button("Ask agent", "ask=" .. t.id))
			table.insert(b, button("Copy ref", "copy=" .. t.id))
			table.insert(kids, ui.row(b))
		end
	end
	local n = ui.card(head, kids, { key = "t-" .. t.id, tone = tone, actions = { click = "select=" .. t.id } })
	local p: { [string]: any } = n.p or {}
	p.role = if s.sel == t.id then "trv-selected" else (if t.author == "agent" then "trv-agent" else "trv-card")
	n.p = p
	return n
end

local function num(n: number?): string
	return if n then string.format("%5d", n) else "     "
end

local function line_node(s: State, r: Row, i: number, lo: number, hi: number): Node
	local sign = if r.lk == "add" then "+" elseif r.lk == "del" then "-" else " "
	local token = if r.lk == "add" then "ins" elseif r.lk == "del" then "error" else nil
	local role = "trv-line trv-" .. (r.lk or "context")
	if i == s.cursor then
		role ..= " trv-cursor"
	end
	if s.anchor and i >= lo and i <= hi then
		role ..= " trv-sel"
	end
	local spans = { ui.span(num(r.old) .. " " .. num(r.new) .. " " .. sign .. " ", "muted num") }
	table.insert(spans, if token then ui.span(r.text or "", token) else ui.span(r.text or ""))
	return keyed(ui.text(spans), r.key, { role = role, actions = { click = "line=" .. r.key } })
end

local function header(s: State): Node
	local r = s.data.review
	local c = r.counts
	local idx, total = model.position(ordered(s), s.sel, function(t)
		return t.author == "agent" and model.visible(t, s.filter)
	end)
	local line1 = { ui.span(r.id, "strong"), ui.span(" · " .. tostring(r.title or "")), ui.span(string.format(" · %s..%s", tostring(r.base), tostring(r.head)), "muted") }
	if r.state ~= "active" then
		table.insert(line1, ui.span(" · " .. r.state .. " (read-only)", "warning"))
	end
	local kids = {
		ui.text(line1),
		ui.text({
			ui.span(string.format("open %d · blocking %d · waiting %d · new %d · drafts %d · viewed %d/%d · filter: %s", c.open, c.blocking, c.waiting, c.unread, c.drafts, c.files_viewed, c.files_total, model.FILTER_LABELS[s.filter]), "muted"),
		}),
		ui.row({
			button("↓ agent", "agent_next"),
			button("↑ agent", "agent_prev"),
			keyed(ui.text({ ui.span(string.format("agent %d/%d", idx, total), "muted num") }), "agent-count", { role = "trv-count" }),
			button("Send round", "send", "accent"),
			button(if s.split then "Unified" else "Side by side", "split"),
			button(if s.since then "All commits" else "Since last look", "since"),
			button("Help", "help"),
		}),
	}
	if s.ask then
		local a = s.ask :: { status: string, msg: string? }
		table.insert(kids, ui.text({ ui.span(a.msg or a.status, if a.status == "failed" then "error" else "muted") }))
	end
	if s.err then
		table.insert(kids, ui.text({ ui.span(s.err :: string, "error") }))
	end
	local commits = {}
	local seen_i = 0
	for i, cm in s.data.commits do
		if cm.sha == s.data.last_look then
			seen_i = i
		end
	end
	for i, cm in s.data.commits do
		local v = 0
		for _, f in cm.files do
			if f.viewed then
				v += 1
			end
		end
		local cur = i == s.commit
		table.insert(commits, keyed(ui.text({
			ui.span(if cur then "▸ " else "  "),
			ui.span(string.sub(cm.sha, 1, 8), "muted num"),
			ui.span(" " .. cm.subject, if cur then "strong" else nil),
			ui.span(string.format("  %d/%d viewed", v, #cm.files), "muted"),
			ui.span(if s.data.last_look and i > seen_i then "  new" else "", "accent"),
		}), "c" .. tostring(i), { actions = { click = "commit=" .. tostring(i) } }))
	end
	table.insert(kids, keyed(ui.col(commits), "commits", { gap = "none" }))
	return keyed(ui.col(kids), "head")
end

local function help_layer(): Node
	local sections = {}
	for _, g in model.help_rows("git") do
		local rows = {}
		for _, r in g.rows do
			table.insert(rows, { { r.keys }, { r.doc } })
		end
		table.insert(sections, ui.section(g.group, { ui.kv(rows) }))
	end
	table.insert(sections, ui.text({ ui.span("Tern shortcuts (⌘P, ⌘F, ⇧⌘F, ⇧⌘⏎) still work. Esc or h closes.", "muted") }))
	return ui.col({ ui.card("Review keys", sections, { key = "help", tone = "accent" }) })
end

-- Hunks of one file for the `diff` node (side-by-side view).
local function split_node(f: any): Node
	local hunks = {}
	for _, h in f.hunks do
		local lines = {}
		for _, l in h.lines do
			table.insert(lines, (if l.kind == "add" then "+" elseif l.kind == "del" then "-" else " ") .. l.text)
		end
		table.insert(hunks, { oldStart = h.old_start, newStart = h.new_start, lines = lines })
	end
	return ui.node("diff", { key = "split", hunks = hunks, path = f.path, mode = "split" })
end

-- A changed image (or PDF, audio, video): old and new side by side, read from git.
local function media_pair(s: State, f: any, sha: string, key: string): Node
	local root = s.data.review.root
	local kids: { Node } = {}
	if f.status ~= "added" then
		table.insert(kids, ui.node("media", { key = "old", path = root .. "/" .. (f.old_path or f.path), rev = sha .. "^", link = key }))
	end
	if f.status ~= "deleted" then
		table.insert(kids, ui.node("media", { key = "new", path = root .. "/" .. f.path, rev = sha, link = key }))
	end
	return keyed(ui.row(kids), key)
end

local function view(s: State, _cx: BlockCx): any
	if s.gone then
		return { main = ui.col({ ui.card("Review not found", { ui.text("This review was removed. Press any key to close.") }, { tone = "warning" }) }) }
	end
	if not s.data then
		return { main = ui.col({ if s.err then ui.text({ ui.span(s.err :: string, "error") }) else ui.progress(nil, "Loading review") }) }
	end
	local colors = act.colors()
	local main: { Node } = { header(s) }
	if #s.data.commits == 0 then
		table.insert(main, ui.text({ ui.span("No commits between base and head.", "muted") }))
	elseif s.diff == nil then
		table.insert(main, ui.progress(nil, "Loading diff"))
	end
	local lo, hi = s.cursor, s.cursor
	if s.anchor then
		lo, hi = math.min(s.anchor :: number, s.cursor), math.max(s.anchor :: number, s.cursor)
	end
	local viewed_files: { [string]: boolean } = {}
	local cc = s.data.commits[s.commit]
	if cc then
		for _, f in cc.files do
			viewed_files[f.path] = f.viewed
		end
	end
	local file_kids: { Node }? = nil
	local file_i = 0
	local function flush()
		if file_kids then
			table.insert(main, keyed(ui.col(file_kids :: { Node }), "f" .. tostring(file_i), { gap = "none" }))
		end
	end
	for i, r in s.rows do
		if r.kind == "file" then
			flush()
			file_i += 1
			local v = viewed_files[r.path or ""] == true
			file_kids = {
				keyed(ui.row({
					ui.text({ ui.span(r.path or "", "path strong"), ui.span("  " .. tostring(r.text), "muted") }),
					ui.badge(if v then "viewed" else "not viewed", if v then "success" else "muted"),
				}), "h"),
			}
			local f = s.diff and (s.diff :: { any })[file_i]
			if f and s.diff_sha and model.is_media(f.path) then
				table.insert(file_kids :: { Node }, media_pair(s, f, s.diff_sha :: string, "m" .. tostring(file_i)))
			end
			if s.split and f then
				table.insert(file_kids :: { Node }, split_node(f))
			end
		elseif file_kids then
			local kids = file_kids :: { Node }
			if r.kind == "hunk" and not s.split then
				table.insert(kids, keyed(ui.text({ ui.span("@@ " .. (r.text or ""), "muted") }), r.key, { role = "trv-hunk" }))
			elseif r.kind == "line" and not s.split then
				table.insert(kids, line_node(s, r, i, lo, hi))
			elseif r.kind == "thread" then
				local t = find(s, r.thread)
				if t then
					table.insert(kids, thread_card(s, t, colors))
				end
			elseif r.kind == "pending" then
				local c = s.compose :: Compose
				local what = if c.from then string.format("lines %d-%d (%s)", c.from :: number, c.to :: number, tostring(c.side)) else "the file"
				table.insert(kids, ui.card({ ui.span("New comment ", "strong"), ui.span("on " .. what, "muted") }, { field(s) }, { key = "pending", tone = "accent" }))
			end
		else
			-- Threads on lines no longer in the diff, before any file.
			if r.kind == "thread" then
				local t = find(s, r.thread)
				if t then
					table.insert(main, thread_card(s, t, colors))
				end
			end
		end
	end
	flush()
	return { main = ui.col(main), layer = if s.help then help_layer() else nil }
end

-- Node id of a row (for `reveal` and `focus`).
local function row_node_id(s: State, key: string): string?
	local fi = 0
	for _, r in s.rows do
		if r.kind == "file" then
			fi += 1
		end
		if r.key == key then
			return if fi == 0 then "main." .. key else "main.f" .. tostring(fi) .. "." .. key
		end
	end
	return nil
end

local function event(s: State, ev: any, cx: BlockCx)
	if ev.ev == "focus" and s.compose then
		cx:frame({ { "focus", ev.id } })
		return
	end
	if ev.ev ~= "action" or type(ev.act) ~= "string" then
		return
	end
	local name: string = ev.act
	local value: string? = if ev.value ~= "" then ev.value else nil
	local safe = name == "select" or name == "copy" or name == "help" or name == "filter" or name == "agent_next" or name == "agent_prev" or name == "line" or name == "commit" or name == "split" or name == "since"
	if read_only(s) and not safe then
		return
	end
	local shift = false
	for _, m in ev.mods or {} do
		if m == "shift" then
			shift = true
		end
	end
	if name == "line" and value then
		for i, r in s.rows do
			if r.key == value then
				verb(s, if shift then "extend" else "line", tostring(i))
			end
		end
	elseif name == "split" then
		s.split = not s.split
	elseif name == "since" then
		s.since = not s.since
		s.commit = 1
		s.diff = nil
		s.diff_sha = nil
		load(s)
	elseif name == "send" then
		ask(s, nil)
	else
		verb(s, name, value)
	end
	build_rows(s)
end

-- The window's selection for `c`: lines under the selected text.
apply_selection = function(s: State, ranges: { any }?)
	local first, last
	for _, r in (ranges or {}) :: { any } do
		local key = string.match(r.node or "", "^main%.f%d+%.(f%d+h%d+l%d+)$")
		if key then
			for i, row in s.rows do
				if row.key == key then
					first = if first then math.min(first, i) else i
					last = if last then math.max(last, i) else i
				end
			end
		end
	end
	if first and last then
		s.anchor = first
		s.cursor = last
	end
	local path, side, from, to = selected_lines(s)
	if path then
		s.compose = { kind = "new", path = path, side = side, from = from, to = to, text = "" }
		s.anchor = nil
		build_rows(s)
	end
	s.cx:render()
end

function M.files(s: State): { any }
	local out = {}
	if s.data then
		for ci, c in s.data.commits do
			for _, f in c.files do
				table.insert(out, {
					path = tostring(ci) .. "\0" .. f.path,
					label = f.path,
					detail = string.sub(c.sha, 1, 8) .. " " .. c.subject .. (if f.viewed then " · viewed" else ""),
				})
			end
		end
	end
	return out
end

function M.goto_file(s: State, file: string)
	local ci, path = string.match(file, "^(%d+)%z(.*)$")
	if not ci then
		return
	end
	local n = tonumber(ci) :: number
	if n ~= s.commit then
		show_commit(s, n)
	end
	for i, r in s.rows do
		if r.kind == "line" and r.path == path then
			s.cursor = i
			s.anchor = nil
			s.scroll = r.key
			break
		end
	end
	s.cx:render()
end

function M.ref(s: State): string?
	return if s.rv and s.sel then s.rv .. "#" .. s.sel else nil
end

function M.define()
	tern.block.define("review-git", {
		init = function(cx, args, _saved)
			local s: State = {
				cx = cx,
				pointer = args[1] or "",
				rv = nil,
				data = nil,
				commit = 1,
				diff = nil,
				diff_sha = nil,
				rows = {},
				cursor = 0,
				anchor = nil,
				sel = nil,
				open = {},
				all_collapsed = false,
				filter = "all",
				help = false,
				compose = nil,
				ask = nil,
				gone = false,
				err = nil,
				loading = false,
				again = false,
				first = true,
				waiting_agent = false,
				scroll = nil,
				split = false,
				since = false,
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
				notes = function(_st)
					return {}
				end,
				select = function(st: State, thread: string)
					select(st, thread)
					st.cx:render()
				end,
				selection = apply_selection,
				ref = M.ref,
				files = M.files,
				goto_file = M.goto_file,
				ask_update = function(st: State, status: string, msg: string?)
					st.ask = { status = status, msg = msg }
					if status == "asked" then
						st.waiting_agent = true
						st.cx:status("working", { msg = "waiting for the agent on " .. (st.rv or "") })
					end
					st.cx:render()
				end,
			})
			load(s)
			return s
		end,
		unmount = function(s, cx)
			-- Closing the block is the reviewer's last look at these commits.
			if s.rv and not read_only(s) then
				trv.run({ "review", "seen", s.rv :: string }, nil, function() end)
			end
			shared.unregister(cx.pane)
		end,
		title = function(s)
			if s.data then
				return s.data.review.id .. " · " .. tostring(s.data.review.title or "code review")
			end
			return nil
		end,
		font = "sans",
		view = function(s, cx)
			local v = view(s, cx)
			if s.scroll then
				local id = row_node_id(s, s.scroll :: string)
				s.scroll = nil
				if id then
					cx:frame({ { "reveal", id, "nearest" } })
				end
			end
			if s.compose then
				local c = s.compose :: Compose
				local id = row_node_id(s, if c.kind == "new" then "pending" else "t-" .. tostring(c.thread))
				if id then
					cx:frame({ { "focus", id .. ".field" } })
				end
			end
			return v
		end,
		key = key,
		event = event,
	})
end

return M
