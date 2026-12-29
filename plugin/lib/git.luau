--!strict
-- The `review-git` block: combined and per-commit code review over diffs from
-- `trv review show` (the plugin never runs git).

local model = require("./model")
local trv = require("./trv")
local shared = require("./shared")
local act = require("./act")
local ui_kit = require("./ui_kit")

local ui = tern.ui
local M = {}

type Scope = "combined" | "working" | "commits"

type Row = {
	kind: string, -- "file" | "hunk" | "line"
	lk: string?, -- "context" | "add" | "del"
} & model.SelectionRow & {
	key: string,
	file_idx: number,
	path: string,
	ctx: string?,
	old: number?,
	new: number?,
	segs: { model.WordSegment }?,
}

type Compose = {
	kind: string, -- "new" | "reply" | "edit"
	thread: string?,
	message: string?,
	path: string?,
	side: string?,
	from: number?,
	to: number?,
	text: string,
	severity: string?,
	quote: string?,
}

export type State = {
	cx: BlockCx,
	pointer: string,
	rv: string?,
	data: any?,
	scope: Scope,
	side_tab: "files" | "threads",
	sidebar_override: boolean?,
	split_sizes: { number },
	split_mode: boolean,
	single_file: boolean,
	full_file: boolean,
	active_file: string?,
	wrap: boolean,
	fold_viewed: boolean,
	only_unviewed: boolean,
	since: boolean,
	commit: number,
	diff: { any }?,
	diff_sha: string?,
	diff_full: boolean,
	diff_file: string?,
	rows: { Row },
	cursor: number,
	anchor: number?,
	sel: string?,
	open: { [string]: boolean },
	open_dirs: { [string]: boolean },
	file_folded: { [string]: boolean },
	all_collapsed: boolean,
	filter: model.Filter,
	help: boolean,
	lsp_hover: { title: string, contents: string, kind: string }?,
	confirm: string?,
	compose: Compose?,
	comment_token: string?,
	ask: { status: string, msg: string? }?,
	gone: boolean,
	err: string?,
	loading: boolean,
	again: boolean,
	first: boolean,
	pending_scroll: boolean?,
	waiting_agent: boolean,
	scroll: string?,
	pending_goto: string?,
	pending_thread: string?,
	pending_line: { path: string, line: number, old: boolean? }?,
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

local function active_files(s: State): { model.FileEntry }
	if not s.data then
		return {}
	end
	if s.scope == "combined" then
		return s.data.combined_files or {}
	elseif s.scope == "working" then
		return s.data.working_files or {}
	end
	local c = s.data.commits[s.commit]
	return if c and c.files then c.files else {}
end

local function read_only(s: State): boolean
	return s.data ~= nil and s.data.review.state ~= "active"
end

local function sidebar_visible(s: State): boolean
	if s.sidebar_override ~= nil then
		return s.sidebar_override
	end
	return s.cx.cols >= 72
end

local function positions(s: State): { [string]: number }
	local p: { [string]: number } = {}
	if s.data then
		local primary = if s.scope == "working" then s.data.working_files else s.data.combined_files
		local secondary = if s.scope == "working" then s.data.combined_files else s.data.working_files
		for fi, f in (primary or {}) :: { any } do
			p[f.path] = fi
		end
		for fi, f in (secondary or {}) :: { any } do
			if p[f.path] == nil then
				p[f.path] = 5000 + fi
			end
		end
		for ci, c in (s.data.commits or {}) :: { any } do
			for fi, f in (c.files or {}) :: { any } do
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

local function file_index(files: { model.FileEntry }?, path: string?): number?
	if files and path then
		for i, f in files do
			if f.path == path then
				return i
			end
		end
	end
	return nil
end

local function ensure_active_file(s: State)
	local files = active_files(s)
	if file_index(files, s.active_file) then
		return
	end
	s.active_file = if files[1] then files[1].path else nil
	for _, f in files do
		if not f.viewed then
			s.active_file = f.path
			break
		end
	end
	s.cursor = 0
	s.anchor = nil
	s.pending_goto = nil
	s.pending_thread = nil
end

local function diff_ready(s: State): boolean
	return s.diff ~= nil and s.diff_full == s.full_file
		and (s.diff_file == nil or (s.single_file and s.diff_file == s.active_file))
end

local function scope_matches(s: State, t: model.Thread): boolean
	if t.anchor.kind == "review" then
		return true
	end
	if s.scope == "working" then
		return t.anchor.sha == nil and file_index(s.data.working_files, t.anchor.path) ~= nil
	end
	return model.thread_matches_scope(t, s.scope, if s.scope == "commits" then cur_sha(s) else nil)
end

local function viewed_map(s: State): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, f in active_files(s) do
		out[f.path] = f.viewed == true
	end
	return out
end

local function is_file_folded(s: State, path: string, file_viewed: boolean): boolean
	local override = s.file_folded[path]
	if override ~= nil then
		return override
	end
	if s.single_file or not (s.fold_viewed and file_viewed) then
		return false
	end
	if s.compose and s.compose.path == path then
		return false
	end
	local sel_t = find(s, s.sel)
	if sel_t and sel_t.anchor.path == path then
		return false
	end
	return true
end

local function fold_files(s: State, requested: boolean?)
	local files = active_files(s)
	local folded = requested == true
	if requested == nil then
		for _, f in files do
			if not is_file_folded(s, f.path, f.viewed) then
				folded = true
				break
			end
		end
	end
	for _, f in files do
		s.file_folded[f.path] = folded
	end
end

local function ensure_open_dirs(s: State, nodes: { model.TreeFolder })
	for _, n in nodes do
		if n.is_dir then
			if s.open_dirs[n.path] == nil then
				s.open_dirs[n.path] = true
			end
			ensure_open_dirs(s, n.children)
		end
	end
end

-- ---------- rows ----------

local function focus_first_change(s: State, path: string?): boolean
	for _, i in model.change_runs(s.rows) do
		local row = s.rows[i]
		if not path or row.path == path then
			s.cursor = i
			s.scroll = row.key
			return true
		end
	end
	return false
end

local function build_rows(s: State)
	local rows: { Row } = {}
	for fi, f in (s.diff or {}) :: { any } do
		if s.single_file and f.path ~= s.active_file then
			continue
		end
		table.insert(rows, { key = "f" .. tostring(fi), kind = "file", file_idx = fi, path = f.path, text = f.status })
		for hi, h in (f.hunks or {}) :: { any } do
			table.insert(rows, {
				key = string.format("f%dh%d", fi, hi),
				kind = "hunk",
				file_idx = fi,
				path = f.path,
				text = string.format("@@ -%d,%d +%d,%d @@", h.old_start, h.old_lines, h.new_start, h.new_lines),
				ctx = if h.header and h.header ~= "" then h.header else nil,
			})
			local hlines: { any } = h.lines or {}
			local paired = model.pair_hunk_lines(hlines)
			for li, l in hlines do
				table.insert(rows, {
					key = string.format("f%dh%dl%d", fi, hi, li),
					kind = "line",
					file_idx = fi,
					path = f.path,
					lk = l.kind,
					old = if l.old ~= tern.json.null then l.old else nil,
					new = if l.new ~= tern.json.null then l.new else nil,
					text = l.text,
					segs = paired[li],
				})
			end
		end
	end
	s.rows = rows
	local pending = s.pending_line
	s.pending_line = nil
	if pending then
		local match: number? = nil
		for i, r in rows do
			if r.kind == "line" and r.path == pending.path and (r.new == pending.line or r.old == pending.line) then
				match = i
				if (if pending.old then r.old else r.new) == pending.line then
					break
				end
			end
		end
		if match then
			s.cursor = match
			s.scroll = rows[match].key
			return
		end
	end
	if s.cursor > #rows or (rows[s.cursor] and rows[s.cursor].kind ~= "line") then
		s.cursor = 0
	end
	if s.cursor == 0 and not s.pending_goto then
		if s.full_file and focus_first_change(s, nil) then
			s.active_file = rows[s.cursor].path
			return
		end
		local vmap = viewed_map(s)
		for i, r in rows do
			if r.kind == "line" and r.path == s.active_file and not is_file_folded(s, r.path, vmap[r.path] == true) then
				s.cursor = i
				break
			end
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
end

local function focus_file(s: State, path: string)
	s.file_folded[path] = false
	s.anchor = nil
	if s.full_file and focus_first_change(s, path) then
		return
	end
	local file_key: string? = nil
	for i, r in s.rows do
		if r.path == path then
			if r.kind == "file" and not file_key then
				file_key = r.key
				s.cursor = i
			elseif r.kind == "line" then
				s.cursor = i
				s.scroll = file_key or r.key
				return
			end
		end
	end
	if file_key then
		s.scroll = file_key
	end
end

local function request_file(s: State, path: string, thread: string?)
	s.active_file = path
	s.pending_line = nil
	s.pending_goto = path
	s.pending_thread = thread
	s.sel = thread
	s.file_folded[path] = false
	s.anchor = nil
end

local function find_next_unviewed(s: State, from_path: string?): string?
	local files = active_files(s)
	local n = #files
	if n == 0 then
		return nil
	end
	local cur_idx = file_index(files, from_path or s.active_file) or 0
	for step = 1, n do
		local idx = ((cur_idx + step - 1) % n) + 1
		local f = files[idx]
		if not f.viewed then
			return f.path
		end
	end
	return nil
end

local function move_cursor_to_thread(s: State, t: model.Thread)
	local a = t.anchor
	if not a.path then
		return
	end
	if a.kind == "lines" and a.line_end then
		local target = a.line_end
		for i, r in s.rows do
			if r.kind == "line" and r.path == a.path then
				if (a.side == "old" and r.old == target) or (a.side ~= "old" and r.new == target) then
					s.cursor = i
					s.anchor = nil
					return
				end
			end
		end
	end
	for i, r in s.rows do
		if r.kind == "line" and r.path == a.path then
			s.cursor = i
			s.anchor = nil
			return
		end
	end
end

local function finish_navigation(s: State)
	local path = s.pending_goto
	if not path then
		return
	end
	local t = if s.pending_thread then find(s, s.pending_thread) else nil
	s.pending_goto = nil
	s.pending_thread = nil
	if t then
		move_cursor_to_thread(s, t)
		s.scroll = "t-" .. t.id
	else
		focus_file(s, path)
	end
end

-- ---------- loading ----------

local function apply_comment(s: State, anchor: any): string?
	local rv = s.rv or ""
	if read_only(s) then
		return "Review " .. rv .. " is closed; reopen it first."
	end
	if s.compose then
		return "An unsaved draft is open in " .. rv .. "; save or cancel it first."
	end
	local scope = anchor.scope
	if scope ~= "combined" and scope ~= "working" and scope ~= "commits" then
		return "Cannot open the comment."
	end
	s.scope = scope
	if scope == "commits" then
		local found: number? = nil
		for i, c in (s.data and s.data.commits or {}) do
			if c.sha == anchor.sha then
				found = i
				break
			end
		end
		if not found then
			return "This diff changed; refresh it and pick the line again."
		end
		s.commit = found
	end
	local path = anchor.path :: string
	s.active_file = path
	s.file_folded[path] = false
	s.pending_goto = path
	s.pending_thread = nil
	s.pending_line = { path = path, line = anchor.to, old = anchor.side == "old" }
	s.pending_scroll = true
	s.compose = {
		kind = "new",
		path = path,
		side = anchor.side,
		from = anchor.from,
		to = anchor.to,
		quote = anchor.quote,
		text = "",
		severity = "question",
	}
	return nil
end

local load: (s: State) -> ()
local select: (s: State, id: string?, working: boolean?) -> ()

load = function(s: State)
	if s.loading then
		s.again = true
		return
	end
	s.loading = true
	local was_first = s.first
	local req_scope = s.scope
	local target = s.rv or s.pointer
	local args = { "review", "show", target }
	if req_scope == "combined" then
		table.insert(args, "--combined")
	elseif req_scope == "working" then
		table.insert(args, "--working-tree")
	end
	if was_first then
		table.insert(args, "--refresh")
	end
	if s.since and req_scope ~= "working" then
		table.insert(args, "--since-last-look")
	end
	local want = if req_scope == "commits" then cur_sha(s) else nil
	if want then
		table.insert(args, "--sha")
		table.insert(args, want)
	end
	local req_file = if s.single_file then s.active_file else nil
	local req_full = s.full_file
	if req_scope ~= "commits" or want then
		if req_file then
			table.insert(args, "--file")
			table.insert(args, req_file)
		end
		if req_full then
			table.insert(args, "--full-file")
		end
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
				s.diff_sha = nil
				s.commit = 1
				s.data = nil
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
		local token = s.comment_token
		s.comment_token = nil
		local pending_comment = if token then shared.take_comment(token) else nil
		if pending_comment then
			local problem = apply_comment(s, pending_comment)
			if problem then
				s.cx:toast("info", problem)
			else
				s.again = true
			end
		end
		if #out.commits == 0 then
			s.commit = 1
		elseif s.commit < 1 or s.commit > #out.commits then
			s.commit = math.max(1, #out.commits)
		end
		if was_first and s.scope == "combined" and #out.commits == 0 and out.working_files and #out.working_files > 0 then
			s.scope = "working"
		end
		ensure_active_file(s)
		s.diff = nil
		s.diff_sha = nil
		s.diff_file = req_file
		s.diff_full = req_full
		if req_scope == s.scope then
			if req_scope == "combined" then
				s.diff = out.combined_diff or {}
			elseif req_scope == "working" then
				s.diff = out.working_diff or {}
			else
				local c = out.commits[s.commit]
				if not c then
					s.diff = {}
				elseif c.sha == want then
					s.diff = c.diff or {}
					s.diff_sha = c.sha
				end
			end
		end
		if diff_ready(s) then
			build_rows(s)
			finish_navigation(s)
			if s.pending_scroll then
				s.pending_scroll = nil
				s.scroll = "slot-pending"
			end
		else
			s.diff = nil
			s.rows = {}
			s.again = true
		end
		if was_first and s.sel then
			select(s, s.sel, req_scope == "working")
		end
		s.cx:render()
		if s.again then
			s.again = false
			load(s)
		end
	end)
end

local function show_diff(s: State)
	s.cursor = 0
	s.anchor = nil
	if diff_ready(s) then
		build_rows(s)
		finish_navigation(s)
	else
		s.rows = {}
		s.diff = nil
		load(s)
	end
end

local function jump_to_file(s: State, path: string, thread: string?)
	local rebuild = not diff_ready(s) or (s.single_file and s.active_file ~= path)
	request_file(s, path, thread)
	if rebuild then
		show_diff(s)
	else
		finish_navigation(s)
	end
end

local function goto_next_unviewed(s: State)
	local next_path = find_next_unviewed(s, nil)
	if next_path then
		jump_to_file(s, next_path)
	else
		s.cx:toast("info", "All files viewed")
	end
end

local function set_layout(s: State, single: boolean)
	if single ~= s.single_file then
		s.single_file = single
		show_diff(s)
	end
end

local function toggle_full_file(s: State)
	local r = s.rows[s.cursor]
	if r and r.kind == "line" then
		local line = r.new or r.old
		if line then
			s.pending_line = { path = r.path, line = line, old = r.new == nil }
		end
	end
	s.full_file = not s.full_file
	show_diff(s)
end

local function set_scope(s: State, scope: Scope, commit_idx: number?)
	local target_commit = commit_idx or s.commit
	if s.scope == scope and (scope ~= "commits" or target_commit == s.commit) then
		return
	end
	s.scope = scope
	if commit_idx then
		s.commit = commit_idx
	end
	ensure_active_file(s)
	s.diff = nil
	s.diff_sha = nil
	show_diff(s)
end

local function show_commit(s: State, i: number)
	if not s.data or i < 1 or i > #s.data.commits then
		return
	end
	set_scope(s, "commits", i)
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

select = function(s: State, id: string?, working: boolean?)
	s.sel = id
	local t = find(s, id)
	if t and t.unread > 0 and s.rv and not read_only(s) then
		trv.run({ "thread", "seen", s.rv, t.id }, nil, function() end)
	end
	if t then
		if working ~= nil then
			s.open[t.id] = true
			s.filter = "all"
			s.since = false
		end
		local path = t.anchor.path
		local switched = false
		if t.anchor.sha and s.data then
			if s.scope ~= "commits" or t.anchor.sha ~= cur_sha(s) then
				for i, c in s.data.commits do
					if c.sha == t.anchor.sha then
						if path then
							request_file(s, path, t.id)
						end
						set_scope(s, "commits", i)
						switched = true
						break
					end
				end
			end
		elseif t.anchor.kind ~= "review" and s.data then
			local use_working = if working ~= nil then working else file_index(s.data.working_files, path)
				and (s.scope == "working" or not file_index(s.data.combined_files, path))
			local target: Scope = if use_working then "working" else "combined"
			if target ~= s.scope then
				if path then
					request_file(s, path, t.id)
				end
				set_scope(s, target)
				switched = true
			end
		end
		if not switched and path and file_index(active_files(s), path) then
			jump_to_file(s, path, t.id)
		end
	end
	if id then
		s.scroll = "t-" .. id
	end
end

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
			if s.scope == "working" then
				table.insert(args, "--working-tree")
			elseif s.scope == "commits" then
				local sha = cur_sha(s)
				if sha then
					table.insert(args, "--sha")
					table.insert(args, sha)
				end
			end
		end
		if c.from and c.to and c.side then
			table.insert(args, "--side")
			table.insert(args, c.side)
			table.insert(args, "--lines")
			table.insert(args, tostring(c.from) .. "-" .. tostring(c.to))
			if s.full_file then
				table.insert(args, "--full-file")
			end
		end
		if c.severity then
			table.insert(args, "--severity")
			table.insert(args, c.severity)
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
	s.compose = if last and last.draft
		then { kind = "edit", thread = t.id, message = last.id, path = t.anchor.path, text = last.body }
		else { kind = "reply", thread = t.id, path = t.anchor.path, text = "" }
	s.open[t.id] = true
	if t.anchor.path then
		s.file_folded[t.anchor.path] = false
	end
end

local function ask(s: State, thread: string?)
	if not s.rv or read_only(s) or (s.ask and s.ask.status == "sending") then
		return
	end
	local review = s.data.review
	local id = shared.mint_ask(s.cx.pane)
	local t = find(s, thread)
	local has_drafts = if thread then (t ~= nil and t.messages[#t.messages].draft) else review.counts.drafts > 0
	local waiting: { string } = {}
	for _, th in threads(s) do
		if th.waiting then
			table.insert(waiting, th.id)
		end
	end
	if thread and has_drafts and not table.find(waiting, thread) then
		table.insert(waiting, thread)
	end
	local base = { review = s.rv, root = review.root, agent_command = review.agent_command, thread = thread, round = review.round, waiting = waiting }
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
	local vmap = viewed_map(s)
	local i = s.cursor
	repeat
		i += dir
	until i < 1 or i > #s.rows or (s.rows[i].kind == "line" and not is_file_folded(s, s.rows[i].path, vmap[s.rows[i].path] == true))
	if i >= 1 and i <= #s.rows then
		if extend then
			s.anchor = s.anchor or s.cursor
		else
			s.anchor = nil
		end
		s.cursor = i
		s.active_file = s.rows[i].path
		s.scroll = s.rows[i].key
	end
end

local function step_file(s: State, dir: number)
	local files = active_files(s)
	if #files == 0 then
		return
	end
	local i = (file_index(files, s.active_file) or 0) + dir
	if s.single_file then
		i = (i - 1) % #files + 1
	end
	if files[i] then
		jump_to_file(s, files[i].path)
	end
end

local function step_thread(s: State, dir: number)
	local nt = model.step(ordered(s), s.sel, dir, function(x)
		return model.needs_attention(x) and model.visible(x, s.filter)
	end)
	if nt then
		select(s, nt.id)
		s.open[nt.id] = true
	end
end

local function viewed(s: State, all: boolean, target_path: string?)
	if not s.rv or read_only(s) then
		return
	end
	local sha = if s.scope == "commits" then cur_sha(s) else nil
	if s.scope == "commits" and not sha then
		return
	end
	if all then
		local args = { "viewed", "set", s.rv :: string, "--all" }
		if s.scope == "working" then
			table.insert(args, "--working-tree")
		elseif sha then
			table.insert(args, "--sha")
			table.insert(args, sha)
		end
		s.file_folded = {}
		write(s, args)
		return
	end
	local path = target_path or s.active_file
	if not path then
		return
	end
	local on = viewed_map(s)[path] == true
	local args = { "viewed", if on then "unset" else "set", s.rv :: string, "--file", path }
	if s.scope == "working" then
		table.insert(args, "--working-tree")
	elseif sha then
		table.insert(args, "--sha")
		table.insert(args, sha)
	end
	s.file_folded[path] = nil
	write(s, args, nil, if not on and (s.single_file or s.fold_viewed)
		then function(out)
			if not out or (s.single_file and s.active_file ~= path) then
				return
			end
			local next_path = find_next_unviewed(s, path)
			if next_path and next_path ~= path then
				request_file(s, next_path)
			end
		end
		else nil)
end

local function verb(s: State, name: string, id: string?)
	local t = find(s, id or s.sel)
	if name == "select" then
		select(s, id)
	elseif name == "reply" or name == "edit" then
		select(s, id)
		start_reply(s)
	elseif name == "resolve" and t and s.rv then
		write(s, { "thread", "resolve", s.rv :: string, t.id })
	elseif name == "reopen" and t and s.rv then
		write(s, { "thread", "reopen", s.rv :: string, t.id })
	elseif name == "apply" and t and s.rv then
		write(s, { "thread", "apply", s.rv :: string, t.id }, nil, function(out)
			if out ~= nil then
				s.cx:toast("info", "Applied suggestion" .. (if t and t.anchor.path then " to " .. t.anchor.path else ""))
			end
		end)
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
	elseif (name == "toggle" or name == "collapse") and t then
		s.open[t.id] = collapsed(s, t)
	elseif name == "open" and s.data then
		local r = s.rows[s.cursor]
		local path = (t and t.anchor.path) or (r and r.path) or s.active_file
		local line = (t and t.anchor.line_start) or (r and (r.new or r.old)) or 1
		if path then
			act.open_place(s.cx, s.data.review.root .. "/" .. path, line)
		end
	elseif name == "send" then
		ask(s, nil)
	elseif name == "filter" then
		s.filter = model.next_filter(s.filter)
	elseif name == "help" then
		s.help = not s.help
	elseif name == "agent_next" then
		step_thread(s, 1)
	elseif name == "agent_prev" then
		step_thread(s, -1)
	end
end

local apply_selection: (s: State, ranges: { any }?, text: string?) -> ()

-- ---------- commands & keys ----------

local function step_change(s: State, dir: number)
	local nxt = model.step_change(model.change_runs(s.rows), s.cursor, dir)
	if nxt then
		local row = s.rows[nxt]
		s.cursor = nxt
		s.anchor = nil
		s.active_file = row.path
		s.file_folded[row.path] = false
		s.scroll = row.key
	end
end

local function run_cmd(s: State, name: string)
	if s.gone then
		return
	end
	if name == "help" then
		s.lsp_hover = nil
		s.help = not s.help
		s.cx:render()
		return
	end
	if s.help or s.confirm or s.compose then
		return
	end
	s.lsp_hover = nil
	if not s.waiting_agent then
		s.cx:status(nil)
	end
	local ro = read_only(s)
	if name == "next_change" then
		step_change(s, 1)
	elseif name == "prev_change" then
		step_change(s, -1)
	elseif name == "next_thread" then
		step_thread(s, 1)
	elseif name == "prev_thread" then
		step_thread(s, -1)
	elseif name == "next_file" then
		step_file(s, 1)
	elseif name == "prev_file" then
		step_file(s, -1)
	elseif name == "next_unviewed" then
		goto_next_unviewed(s)
	elseif name == "next_commit" then
		if s.scope ~= "commits" then
			if s.data and #s.data.commits > 0 then
				set_scope(s, "commits", 1)
			end
		else
			show_commit(s, s.commit + 1)
		end
	elseif name == "prev_commit" then
		if s.scope ~= "commits" then
			if s.data and #s.data.commits > 0 then
				set_scope(s, "commits", #s.data.commits)
			end
		else
			show_commit(s, s.commit - 1)
		end
	elseif name == "toggle_thread" then
		verb(s, "toggle")
	elseif name == "toggle_all_threads" then
		s.all_collapsed = not s.all_collapsed
		s.open = {}
	elseif name == "toggle_full_file" then
		toggle_full_file(s)
	elseif name == "toggle_layout" then
		set_layout(s, not s.single_file)
	elseif name == "fold_files" then
		fold_files(s, nil)
	elseif name == "cycle_filter" then
		verb(s, "filter")
	elseif name == "toggle_sidebar" then
		s.sidebar_override = not sidebar_visible(s)
	elseif name == "copy_ref" then
		verb(s, "copy")
	elseif name == "open_editor" then
		verb(s, "open")
	elseif ro then
		return
	elseif name == "comment" then
		if s.anchor then
			apply_selection(s, nil)
		else
			local token = shared.mint_selection(s.cx.pane)
			s.cx:open("tern-review://selection?token=" .. token .. "&pane=" .. tostring(s.cx.pane))
		end
	elseif name == "file_comment" then
		local r = s.rows[s.cursor]
		if r and r.path then
			s.file_folded[r.path] = false
			s.compose = { kind = "new", path = r.path, text = "", severity = "question" }
		end
	elseif name == "delete_draft" then
		verb(s, "delete")
	elseif name == "cycle_severity" then
		verb(s, "severity")
	elseif name == "resolve" then
		verb(s, "resolve")
	elseif name == "reopen" then
		verb(s, "reopen")
	elseif name == "ask_thread" then
		verb(s, "ask")
	elseif name == "send_round" then
		ask(s, nil)
	elseif name == "mark_viewed" then
		viewed(s, false)
	elseif name == "mark_all_viewed" then
		viewed(s, true)
	end
	s.cx:render()
end

local function cursor_place(s: State): { path: string, line: number, text: string }?
	local root = s.data and s.data.review and s.data.review.root
	if not root then
		return nil
	end
	local r = s.rows[s.cursor]
	if r and r.kind == "line" and r.path then
		return {
			path = root .. "/" .. r.path,
			line = r.new or r.old or 1,
			text = r.text or "",
		}
	end
	if s.active_file then
		return { path = root .. "/" .. s.active_file, line = 1, text = "" }
	end
	return nil
end

local function find_diff_row(s: State, fi: number, side: string?, old_n: number?, new_n: number?): number?
	for i, r in s.rows do
		if r.kind == "line" and r.file_idx == fi then
			if old_n and new_n then
				if r.old == old_n and r.new == new_n then
					return i
				end
			elseif side == "old" and old_n then
				if r.old == old_n and r.lk == "del" then
					return i
				end
			elseif side == "new" and new_n then
				if r.new == new_n and r.lk == "add" then
					return i
				end
			end
		end
	end
	for i, r in s.rows do
		if r.kind == "line" and r.file_idx == fi then
			if (side == "old" and old_n and r.old == old_n) or (side == "new" and new_n and r.new == new_n) then
				return i
			end
		end
	end
	return nil
end

local function key(s: State, k: Key, cx: BlockCx): boolean?
	if s.compose and s.compose.kind == "new"
		and ((k.name == "tab" and not k.ctrl and not k.meta and not k.alt) or ((k.ctrl or k.alt) and k.name == "t"))
	then
		s.compose.severity = model.next_severity(s.compose.severity or "question")
		return true
	end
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
		return r ~= nil
	end
	if s.lsp_hover then
		if k.name == "escape" or k.text == "i" then
			s.lsp_hover = nil
			return true
		end
		return false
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
			write(s, { "review", "close", s.rv :: string, "--state", "approved" })
			return true
		elseif k.name == "enter" and s.confirm == "close" and s.rv and not read_only(s) then
			s.confirm = nil
			write(s, { "review", "close", s.rv :: string, "--state", "closed" })
			return true
		end
	end
	local ch = k.text or k.name
	if (ch == "j" or k.name == "down") and not k.shift then
		move_cursor(s, 1, false)
	elseif (ch == "k" or k.name == "up") and not k.shift then
		move_cursor(s, -1, false)
	elseif k.name == "down" and k.shift then
		move_cursor(s, 1, true)
	elseif k.name == "up" and k.shift then
		move_cursor(s, -1, true)
	elseif k.name == "escape" then
		s.anchor = nil
	elseif k.name == "enter" and not read_only(s) then
		start_reply(s)
	else
		return false
	end
	return true
end

-- ---------- view ----------

local function num(n: number?): string
	return if n then string.format("%4d", n) else "    "
end

local function line_node(s: State, r: Row, i: number, lo: number, hi: number, ro: boolean): Node
	local cursor_row = i == s.cursor and not ro and not s.compose and (s.anchor == nil or s.anchor == s.cursor)
	local sign = if r.lk == "add" then "+" elseif r.lk == "del" then "-" else " "
	local num_tok = if r.lk == "add" then "success mono" elseif r.lk == "del" then "error mono" else "dim mono"
	local role = "trv-line"
	if r.lk == "add" then
		role ..= " trv-add"
	elseif r.lk == "del" then
		role ..= " trv-del"
	end
	if s.wrap then
		role ..= " trv-wrap"
	end
	if i == s.cursor and not cursor_row then
		role ..= " trv-cursor"
	end
	if s.anchor and i >= lo and i <= hi then
		role ..= " trv-sel"
	end
	local spans: { Span } = {
		ui.span(num(r.new or r.old) .. " " .. sign .. "  ", num_tok),
	}
	if r.segs then
		local ch_tok = if r.lk == "add" then "strong success" else "strong error"
		for _, seg in r.segs do
			table.insert(spans, if seg.changed then ui.span(seg.text, ch_tok) else ui.span(seg.text))
		end
	else
		table.insert(spans, ui.span(r.text or ""))
	end
	if cursor_row then
		local text_node = ui_kit.keyed(ui.text(spans), "text", { role = role, actions = { click = "line=" .. tostring(i) } })
		local plus_btn = ui.button("", {
			key = "add",
			icon = "plus",
			size = "sm",
			variant = "quiet",
			title = "Comment on line (c)",
			actions = { click = "comment_cursor" },
		})
		return ui.node("row", { key = r.key, role = "trv-cursor-row", align = "center", gap = "none" }, { text_node, plus_btn })
	end
	return ui_kit.keyed(ui.text(spans), r.key, { role = role, actions = { click = "line=" .. tostring(i) } })
end

local function media_pair(s: State, f: any, key: string): Node?
	local root = s.data.review.root
	local old_rev: string?
	local new_rev: string?
	if s.scope == "commits" and s.diff_sha then
		old_rev = (s.diff_sha :: string) .. "^"
		new_rev = s.diff_sha
	elseif s.scope == "working" then
		old_rev = "HEAD"
		new_rev = nil
	else
		old_rev = s.data.review.base
		new_rev = s.data.review.head
	end
	local kids: { Node } = {}
	if f.status ~= "added" and old_rev then
		table.insert(kids, ui.node("media", { key = "old", path = root .. "/" .. (f.old_path or f.path), rev = old_rev, link = key }))
	end
	if f.status ~= "deleted" and (new_rev or s.scope == "working") then
		table.insert(kids, ui.node("media", { key = "new", path = root .. "/" .. f.path, rev = new_rev, link = key }))
	end
	if #kids == 0 then
		return nil
	end
	return ui_kit.keyed(ui.row(kids), key)
end

local function view_counts(s: State, files: { model.FileEntry }): { open: number, blocking: number, waiting: number, drafts: number, files_viewed: number, files_total: number }
	local c = s.data.review.counts
	local fv = 0
	for _, f in files do
		if f.viewed then
			fv += 1
		end
	end
	return {
		open = c.open,
		blocking = c.blocking,
		waiting = c.waiting,
		drafts = c.drafts,
		files_viewed = fv,
		files_total = #files,
	}
end

local function build_view(s: State): (any, string?, string?)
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
		}, nil, nil
	end
	if not s.data then
		return {
			main = ui.col({
				if s.err
					then ui_kit.error_state("Could not load review", s.err :: string, "refresh")
					else ui_kit.loading_state("Loading review…"),
			}),
		}, nil, nil
	end

	local review = s.data.review
	local agent_command = if review.agent_command ~= tern.json.null then review.agent_command else nil
	local commits: { any } = s.data.commits or {}
	local working_files: { model.FileEntry } = s.data.working_files or {}
	local files = active_files(s)
	local counts = view_counts(s, files)
	local ro = read_only(s)
	local colors = act.colors()
	local all_ordered = ordered(s)

	local reveal_id: string? = nil
	local focus_id: string? = nil
	local function track_reveal(key_name: string, full_id: string)
		if s.scroll == key_name then
			reveal_id = full_id
		end
	end

	local file_by_path: { [string]: model.FileEntry } = {}
	local total_add, total_del = 0, 0
	for _, f in files do
		file_by_path[f.path] = f
		if f.additions then
			total_add += f.additions
		end
		if f.deletions then
			total_del += f.deletions
		end
	end
	if total_add == 0 and total_del == 0 and s.diff then
		for _, df in s.diff :: { any } do
			local a, d = model.file_diff_stats(df)
			total_add += a
			total_del += d
		end
	end

	local visible_threads: { model.Thread } = {}
	local scope_threads: { model.Thread } = {}
	local visible_scope_threads = 0
	local filter_counts = { all = 0, open = 0, agent = 0, blocking = 0 }
	local by_review: { model.Thread } = {}
	local by_file: { [string]: { model.Thread } } = {}
	local by_line: { [string]: { model.Thread } } = {}
	local file_thread_counts: { [string]: number } = {}
	local folded_paths: { [string]: boolean } = {}
	local commit_thread_counts: { [string]: number } = {}
	local unread_total = 0
	local other_commits, other_combined = 0, 0

	for _, t in all_ordered do
		local visible = model.visible(t, s.filter)
		if visible then
			table.insert(visible_threads, t)
			unread_total += t.unread
			if s.scope == "combined" and t.anchor.sha ~= nil then
				other_commits += 1
			elseif s.scope == "commits" and t.anchor.sha == nil and t.anchor.kind ~= "review" then
				other_combined += 1
			end
		end
		if t.anchor.sha then
			commit_thread_counts[t.anchor.sha] = (commit_thread_counts[t.anchor.sha] or 0) + 1
		end
		if scope_matches(s, t) then
			table.insert(scope_threads, t)
			filter_counts.all += 1
			if t.status ~= "resolved" then
				filter_counts.open += 1
			end
			if t.author == "agent" then
				filter_counts.agent += 1
			end
			if t.severity == "blocking" then
				filter_counts.blocking += 1
			end
			if visible then
				visible_scope_threads += 1
				local a = t.anchor
				if a.kind == "review" then
					table.insert(by_review, t)
				elseif a.path then
					file_thread_counts[a.path] = (file_thread_counts[a.path] or 0) + 1
					if a.kind == "lines" then
						local k = a.path .. "\0" .. tostring(a.side) .. "\0" .. tostring(a.line_end)
						by_line[k] = by_line[k] or {}
						table.insert(by_line[k], t)
					else
						by_file[a.path] = by_file[a.path] or {}
						table.insert(by_file[a.path], t)
					end
				end
			end
		end
	end

	local agent_idx, agent_total = model.position(all_ordered, s.sel, function(t)
		return model.needs_attention(t) and model.visible(t, s.filter)
	end)

	local menu_items: { any } = {
		{ id = "layout_single", label = "One file", radio = "layout", checked = s.single_file },
		{ id = "layout_all", label = "All files", radio = "layout", checked = not s.single_file },
		"-",
		{ id = "mode_unified", label = "Unified diff", radio = "diff_mode", checked = not s.split_mode },
		{ id = "mode_split", label = "Side-by-side diff", radio = "diff_mode", checked = s.split_mode },
		"-",
		{ id = "toggle_full_file", label = "Full file context", checked = s.full_file, keys = { "w" } },
		{ id = "toggle_wrap", label = "Word wrap", checked = s.wrap },
		{ id = "toggle_fold_viewed", label = "Auto-fold viewed files", checked = s.fold_viewed },
		{ id = "toggle_since", label = "Since last look", checked = s.since },
		"-",
		{ id = "collapse_all", label = "Collapse all threads", keys = { "X" } },
		{ id = "expand_all", label = "Expand all threads" },
		{ id = "fold_all_files", label = "Fold all files", keys = { "z" } },
		{ id = "expand_all_files", label = "Expand all files" },
		{ id = "mark_all_viewed", label = "Mark all files viewed", keys = { "V" } },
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

	local header_branch = if s.scope == "working"
		then (if review.head and review.head ~= "" then tostring(review.head) .. " (working tree)" else "working tree")
		else review.head
	local header_base = if s.scope == "working" then "HEAD" else review.base
	local header_node = ui_kit.header({
		title = review.title or (tostring(review.head or "") .. " vs " .. tostring(review.base or "")),
		counts = counts,
		read_only = ro,
		state = review.state,
		round = review.round,
		branch = header_branch,
		base = header_base,
		additions = total_add,
		deletions = total_del,
		agent_index = agent_idx,
		agent_total = agent_total,
		unread_total = unread_total,
		menu_label = "Diff Options",
		sending = s.ask ~= nil and s.ask.status == "sending",
		waiting_agent = s.waiting_agent,
		menu_items = menu_items,
	})

	local show_sidebar = sidebar_visible(s)
	local bar_left: { Node } = {
		ui.button("", {
			size = "sm",
			variant = "quiet",
			icon = "sidebar",
			on = show_sidebar,
			title = if show_sidebar then "Hide sidebar (b)" else "Show sidebar (b)",
			actions = { click = "toggle_sidebar" },
		}),
		ui.node("tabs", {
			key = "scope",
			variant = "segmented",
			active = s.scope,
			items = {
				{ id = "combined", label = "All changes" },
				{ id = "working", label = "Working tree", badge = if #working_files > 0 then tostring(#working_files) else nil },
				{ id = "commits", label = "Commits", badge = tostring(#commits) },
			},
		}),
		ui.button("", {
			key = "split-toggle",
			icon = "split",
			size = "sm",
			variant = "quiet",
			on = s.split_mode,
			title = if s.split_mode then "Switch to unified diff" else "Switch to side-by-side diff",
			actions = { click = "toggle_split" },
		}),
		ui.button("", {
			key = "layout-toggle",
			icon = "files",
			size = "sm",
			variant = "quiet",
			on = not s.single_file,
			title = if s.single_file then "Show all files on one page (m)" else "Show one file at a time (m)",
			actions = { click = "toggle_layout" },
		}),
	}
	if other_commits > 0 and #commits > 0 then
		table.insert(bar_left, ui.button(string.format("%d in Commits →", other_commits), {
			size = "sm", variant = "quiet", actions = { click = "scope_commits" },
		}))
	elseif other_combined > 0 then
		table.insert(bar_left, ui.button(string.format("%d in All changes →", other_combined), {
			size = "sm", variant = "quiet", actions = { click = "scope_combined" },
		}))
	end
	if s.since and s.scope ~= "working" then
		table.insert(bar_left, ui.button("Since last look ×", {
			size = "sm",
			variant = "quiet",
			tone = "accent",
			title = "Clear since-last-look filter",
			actions = { click = "toggle_since" },
		}))
	end
	local toolbar_node = ui.node("row", { key = "bar", justify = "between", align = "center", gap = "sm", wrap = true }, {
		ui.node("row", { gap = "sm", align = "center", wrap = true }, bar_left),
		ui_kit.filter_tabs(s.filter, filter_counts),
	})

	local diff_parent_id = if show_sidebar then "main.split.diff" else "main.diff"
	local diff_kids: { Node } = {}
	local shown_threads: { [string]: boolean } = {}
	local c = s.compose

	local function make_thread(t: model.Thread, parent_id: string): Node
		shown_threads[t.id] = true
		local key_name = "t-" .. t.id
		local full_id = parent_id .. "." .. key_name
		track_reveal(key_name, full_id)
		if c and c.thread == t.id and not ro then
			focus_id = full_id .. ".compose.field"
		end
		return ui_kit.thread_card(t, {
			selected = s.sel == t.id,
			collapsed = collapsed(s, t),
			read_only = ro,
			colors = colors,
			compose = c,
			parent_id = parent_id,
		})
	end

	local function make_new_composer(parent_id: string, title: string, anchor_label: string): Node
		local comp = c :: Compose
		focus_id = parent_id .. ".pending.field"
		local label = if comp.path and comp.side and comp.from and comp.to
			then model.comment_anchor_label(comp.path, comp.side, comp.from, comp.to)
			else anchor_label
		return ui_kit.composer_card({
			key = "pending",
			title = title,
			anchor_label = label,
			show_anchor = true,
			quote = comp.quote,
			text = comp.text,
			severity = comp.severity or "question",
			show_severity = true,
		})
	end

	local function inline_slot(key: string, child: Node): Node
		return ui.node("col", { key = key, role = "trv-inline-slot" }, { child })
	end

	local function file_thread(t: model.Thread, file_id: string): Node
		local slot = "slot-t-" .. t.id
		return inline_slot(slot, make_thread(t, file_id .. "." .. slot))
	end

	local function file_composer(file_id: string, title: string, anchor_label: string): Node
		return inline_slot("slot-pending", make_new_composer(file_id .. ".slot-pending", title, anchor_label))
	end

	-- Compact commit bar when in Commits scope with sidebar hidden
	if s.scope == "commits" and not show_sidebar and #commits > 0 then
		local cm = commits[s.commit]
		if cm then
			table.insert(diff_kids, ui.node("row", {
				key = "commit-bar",
				justify = "between",
				align = "center",
				gap = "sm",
			}, {
				ui.button("◀", {
					size = "sm",
					variant = "quiet",
					title = "Previous commit ([)",
					disabled = if s.commit <= 1 then "First commit" else nil,
					actions = { click = "commit_prev" },
				}),
				ui.text({
					ui.span(string.sub(cm.sha, 1, 7), "muted mono"),
					ui.span(" · " .. tostring(cm.subject or "")),
					ui.span(string.format(" (%d/%d)", s.commit, #commits), "muted mono"),
				}),
				ui.button("▶", {
					size = "sm",
					variant = "quiet",
					title = "Next commit (])",
					disabled = if s.commit >= #commits then "Last commit" else nil,
					actions = { click = "commit_next" },
				}),
			}))
		end
	end

	-- Ready-to-approve banner
	if not ro and #files > 0 and counts.files_viewed >= counts.files_total and counts.open == 0 and counts.blocking == 0 and counts.drafts == 0 then
		table.insert(diff_kids, ui_kit.ready_banner("approve"))
	end

	-- Inline empty-filter notice
	if s.filter ~= "all" and visible_scope_threads == 0 then
		table.insert(diff_kids, ui_kit.empty_state({
			key = "empty-filter",
			variant = "inline",
			frame = true,
			icon = "funnel",
			title = "No matching threads",
			text = "Filter: " .. model.FILTER_LABELS[s.filter],
			action_label = "Show all",
			action_id = "filter_all",
		}))
	end

	-- Review-level threads
	if #by_review > 0 or (c and c.kind == "new" and c.path == nil) then
		local rev_id = diff_parent_id .. ".rev"
		local rev_kids: { Node } = {}
		for _, t in by_review do
			table.insert(rev_kids, make_thread(t, rev_id))
		end
		if c and c.kind == "new" and c.path == nil then
			table.insert(rev_kids, make_new_composer(rev_id, "New review comment", "review"))
		end
		table.insert(diff_kids, ui.node("col", { key = "rev", gap = "sm" }, rev_kids))
	end

	-- Diff body
	if s.scope == "working" and #files == 0 then
		table.insert(diff_kids, ui_kit.empty_state({
			key = "empty-diff",
			icon = "check",
			title = "Working tree is clean",
			text = "No staged, unstaged, or untracked changes.",
			action_label = if #commits > 0 then "View all changes" else "Refresh",
			action_id = if #commits > 0 then "scope_combined" else "refresh",
			variant = "center",
		}))
	elseif s.scope == "commits" and #commits == 0 then
		table.insert(diff_kids, ui_kit.empty_state({
			key = "empty-diff",
			icon = "diff",
			title = if s.since then "No changes since last look" else "No changes to review",
			text = if s.since then "All commits on this branch were already seen." else "This branch has no commits ahead of its base.",
			action_label = if s.since then "Show all changes" else "Refresh",
			action_id = if s.since then "toggle_since" else "refresh",
			variant = "center",
		}))
	elseif s.diff == nil then
		table.insert(diff_kids, ui_kit.loading_state("Loading diff…"))
	elseif #(s.diff :: { any }) == 0 then
		table.insert(diff_kids, ui_kit.empty_state({
			key = "empty-diff",
			icon = "diff",
			title = if s.since then "No changes since last look" else "No changes to review",
			text = if s.since then "All commits on this branch were already seen." else "This branch has no commits ahead of its base.",
			action_label = if s.since then "Show all changes" else "Refresh",
			action_id = if s.since then "toggle_since" else "refresh",
			variant = "center",
		}))
	else
		local lo, hi = s.cursor, s.cursor
		if s.anchor then
			lo, hi = math.min(s.anchor :: number, s.cursor), math.max(s.anchor :: number, s.cursor)
		end

		local body_end = 0
		local has_threads = next(by_line) ~= nil

		for fi, f in s.diff :: { any } do
			if s.single_file and f.path ~= s.active_file then
				continue
			end
			local body_start = body_end + 2
			if not s.split_mode then
				while s.rows[body_end + 1] and s.rows[body_end + 1].file_idx == fi do
					body_end += 1
				end
			end
			local fe = file_by_path[f.path]
			local file_viewed = fe ~= nil and fe.viewed == true
			local fadd, fdel = 0, 0
			if fe and (fe.additions or fe.deletions) then
				fadd = fe.additions or 0
				fdel = fe.deletions or 0
			else
				fadd, fdel = model.file_diff_stats(f)
			end
			local ft_count = file_thread_counts[f.path] or 0
			local folded = is_file_folded(s, f.path, file_viewed)
			local old_path = if f.old_path and f.old_path ~= tern.json.null then f.old_path else nil

			local header_key = "fh-" .. tostring(fi)
			local header = ui_kit.file_header({
				path = f.path,
				old_path = old_path,
				status = f.status,
				additions = fadd,
				deletions = fdel,
				thread_count = ft_count,
				viewed = file_viewed,
				folded = folded,
				foldable = true,
				full_file = s.full_file,
				compact = s.cx.cols < 96,
				pager = if s.single_file then { index = file_index(files, f.path) or 1, total = #files } else nil,
				read_only = ro,
				key = header_key,
			})

			if folded then
				folded_paths[f.path] = true
				track_reveal("f" .. tostring(fi), diff_parent_id .. "." .. header_key)
				table.insert(diff_kids, header)
			else
				local section_key = "sec-" .. tostring(fi)
				local file_id = diff_parent_id .. "." .. section_key
				track_reveal("f" .. tostring(fi), file_id .. "." .. header_key)
				local file_kids: { Node } = { header }
				if model.is_media(f.path) then
					local mp = media_pair(s, f, "m" .. tostring(fi))
					if mp then
						table.insert(file_kids, mp)
					end
				end

				for _, t in (by_file[f.path] or {}) :: { model.Thread } do
					table.insert(file_kids, file_thread(t, file_id))
				end
				if c and c.kind == "new" and c.path == f.path and c.from == nil then
					table.insert(file_kids, file_composer(file_id, "New file comment", f.path))
				end

				if not s.split_mode then
					local function render_row(idx: number)
						local r = s.rows[idx]
						if r.kind == "hunk" then
							local hspans: { Span } = { ui.span(r.text or "@@", "accent mono") }
							if r.ctx then
								table.insert(hspans, ui.span(" " .. r.ctx, "muted"))
							end
							table.insert(file_kids, ui_kit.keyed(ui.text(hspans), r.key, { role = "trv-hunk" }))
						elseif r.kind == "line" then
							track_reveal(r.key, file_id .. "." .. r.key)
							table.insert(file_kids, line_node(s, r, idx, lo, hi, ro))
							if s.anchor ~= nil and s.anchor ~= s.cursor and idx == hi and not ro then
								local r_path, r_side, r_from, r_to = selected_lines(s)
								if r_path == f.path and r_from and r_to then
									local range_bar = ui.node("row", {
										key = "range-bar",
										role = "trv-range-bar",
										justify = "between",
										align = "center",
										gap = "sm",
									}, {
										ui.text({ ui.span(string.format("Lines %d–%d (%s)", r_from, r_to, tostring(r_side)), "strong") }),
										ui.node("row", { gap = "xs", align = "center" }, {
											ui.button("Comment", {
												size = "sm",
												variant = "primary",
												icon = "message",
												keys = { "c" },
												actions = { click = "comment_range" },
											}),
											ui.button("Clear", {
												size = "sm",
												variant = "quiet",
												keys = { "escape" },
												actions = { click = "clear_range" },
											}),
										}),
									})
									table.insert(file_kids, inline_slot("slot-range-bar", range_bar))
								end
							end
						end
					end

					local pending = if c and c.kind == "new" and c.path == f.path and c.from then c else nil
					local new_prefix, old_prefix = f.path .. "\0new\0", f.path .. "\0old\0"
					local function has_inline(r: Row): boolean
						return (pending ~= nil and (if pending.side == "old" then r.old else r.new) == pending.to)
							or (has_threads and r.new ~= nil and by_line[new_prefix .. tostring(r.new)] ~= nil)
							or (has_threads and r.old ~= nil and by_line[old_prefix .. tostring(r.old)] ~= nil)
					end
					local function attach_line(prefix: string, side: string, n: number?)
						if not n then
							return
						end
						local attached = if has_threads then by_line[prefix .. tostring(n)] else nil
						if attached then
							for _, t in attached do
								table.insert(file_kids, file_thread(t, file_id))
							end
						end
						if pending and pending.side == side and pending.to == n then
							track_reveal("slot-pending", file_id .. ".slot-pending")
							table.insert(file_kids, file_composer(
								file_id,
								"New comment",
								model.format_anchor({ kind = "lines", path = pending.path, side = side, line_start = pending.from, line_end = n })
							))
						end
					end
					local function render_inline(r: Row)
						attach_line(new_prefix, "new", r.new)
						attach_line(old_prefix, "old", r.old)
					end

					local inline = if has_threads or pending then has_inline else nil
					for si, seg in model.chunk_unified(s.rows, body_start, body_end, lo, hi, inline) do
						if seg.kind == "diff" then
							table.insert(file_kids, ui.node("diff", {
								key = string.format("f%du%d", fi, si),
								hunks = seg.hunks,
								path = f.path,
								mode = "unified",
								wrap = s.wrap,
								actions = { line = "diff_line=" .. tostring(fi) },
							}))
						elseif seg.kind == "row" then
							render_inline(s.rows[seg.row_idx])
						else
							render_row(seg.row_idx)
						end
					end
				else
					local pending = if c and c.kind == "new" and c.path == f.path and c.from
						then { side = c.side or "new", to = c.to :: number } else nil
					local chunks = model.chunk_hunks(f.hunks or {}, by_line, f.path, pending)
					for ci, chunk in chunks do
						if chunk.kind == "diff" then
							table.insert(file_kids, ui.node("diff", {
								key = "d" .. tostring(ci),
								mode = "split",
								path = f.path,
								hunks = chunk.hunks,
								wrap = s.wrap,
								actions = { line = "diff_line=" .. tostring(fi) },
							}))
						elseif chunk.kind == "threads" then
							for _, t in chunk.threads do
								table.insert(file_kids, file_thread(t, file_id))
							end
						elseif chunk.kind == "pending" and c then
							track_reveal("slot-pending", file_id .. ".slot-pending")
							table.insert(file_kids, file_composer(
								file_id,
								"New comment",
								model.format_anchor({ kind = "lines", path = c.path, side = chunk.side, line_start = c.from, line_end = chunk.line })
							))
						end
					end
				end
				table.insert(diff_kids, ui.node("col", { key = section_key, role = "trv-file-sec", gap = "none" }, file_kids))
			end
		end
	end

	-- Unmatched threads in current scope whose file/line is no longer in the diff
	local unmatched_kids: { Node } = {}
	local unmatched_id = diff_parent_id .. ".unmatched"
	for _, t in scope_threads do
		local path = t.anchor.path
		if s.single_file and path and path ~= s.active_file then
			continue
		end
		if not shown_threads[t.id] and not (path and folded_paths[path]) and model.visible(t, s.filter) then
			table.insert(unmatched_kids, make_thread(t, unmatched_id))
		end
	end
	if #unmatched_kids > 0 then
		table.insert(diff_kids, ui.node("col", { key = "unmatched", gap = "sm" }, unmatched_kids))
	end

	local diff_pane = ui.node("col", { key = "diff", gap = "md" }, diff_kids)
	local body_node: Node
	if show_sidebar then
		local side_kids: { Node } = {
			ui_kit.sidebar_tabs(s.side_tab, #files, #visible_threads),
		}
		if s.side_tab == "threads" then
			table.insert(side_kids, ui_kit.thread_list(visible_threads, {
				selected = s.sel,
				colors = colors,
				key = "threads",
				parent_id = "main.split.side",
			}))
		else
			table.insert(side_kids, ui_kit.viewed_meter(counts.files_viewed, counts.files_total, "next_unviewed", {
				only_unviewed = s.only_unviewed,
				action = "toggle_unviewed",
			}))
			if s.scope == "commits" and #commits > 0 then
				local seen_i = 0
				for i, cm in commits do
					if cm.sha == s.data.last_look then
						seen_i = i
					end
				end
				local commit_items: { Node } = {}
				for i, cm in commits do
					local tc = commit_thread_counts[cm.sha] or 0
					local value: { Span } = {}
					if tc > 0 then
						table.insert(value, ui.span(tostring(tc), "accent mono"))
					end
					if s.data.last_look and i > seen_i then
						table.insert(value, ui.span((if #value > 0 then " " else "") .. "new", "accent"))
					end
					table.insert(commit_items, ui.node("item", {
						key = "c" .. tostring(i),
						title = cm.sha .. " " .. cm.subject,
						label = { ui.span(string.sub(cm.sha, 1, 7) .. " ", "muted mono"), ui.span(cm.subject) },
						value = value,
					}))
				end
				table.insert(side_kids, ui.text({ ui.span("Commits", "muted") }))
				table.insert(side_kids, ui.node("list", {
					key = "commits",
					selected = "main.split.side.commits.c" .. tostring(s.commit),
				}, commit_items))
				table.insert(side_kids, ui_kit.keyed(ui.text({ ui.span("Changed files", "muted") }), "changed-files", {
					role = "trv-side-sep",
				}))
			end

			if s.only_unviewed and counts.files_viewed == #files then
				table.insert(side_kids, ui_kit.empty_state({
					variant = "inline", icon = "check", title = "All files viewed",
					action_label = "Show all", action_id = "toggle_unviewed",
				}))
			else
				local tree_files = files
				if s.only_unviewed and counts.files_viewed > 0 then
					tree_files = {}
					for _, f in files do
						if not f.viewed then
							table.insert(tree_files, f)
						end
					end
				end
				local folders = model.build_file_tree(tree_files, scope_threads, s.filter)
				ensure_open_dirs(s, folders)
				table.insert(side_kids, ui_kit.file_tree(folders, {
					active_path = s.active_file,
					open_dirs = s.open_dirs,
					key = "files",
					parent_id = "main.split.side",
				}))
			end
		end

		local sidebar_pane = ui.node("col", { key = "side", gap = "sm" }, side_kids)
		body_node = ui.node("split", {
			key = "split",
			grow = 1,
			sizes = s.split_sizes,
			min = { "20ch", "36ch" },
			variant = "hairline",
		}, { sidebar_pane, diff_pane })
	else
		body_node = diff_pane
	end

	local main_kids: { Node } = { header_node, toolbar_node }
	if s.err then
		table.insert(main_kids, ui_kit.error_state("Could not load review", s.err :: string, "refresh"))
	end
	table.insert(main_kids, body_node)

	local scope_label = if s.scope == "combined"
		then "All changes"
		elseif s.scope == "working" then "Working tree"
		else string.format("Commit %d/%d", s.commit, #commits)

	local confirm_node: Node? = nil
	if s.confirm == "approve" and not ro then
		local rem = math.max(0, counts.files_total - counts.files_viewed)
		if rem > 0 then
			confirm_node = ui_kit.confirm_strip({
				title = string.format("Approve with %d unviewed %s?", rem, if rem == 1 then "file" else "files"),
				confirm_label = "Approve",
				confirm_action = "confirm_approve",
				cancel_action = "cancel_confirm",
				tone = "accent",
			})
		else
			s.confirm = nil
		end
	elseif s.confirm == "close" and not ro then
		confirm_node = ui_kit.confirm_strip({
			title = "Close this review without approving?",
			confirm_label = "Close review",
			confirm_action = "confirm_close",
			cancel_action = "cancel_confirm",
			tone = "error",
		})
	end

	local out = {
		main = ui.node("col", { gap = "md", h = "100%" }, main_kids),
		dock = ui_kit.status_dock({
			counts = counts,
			filter = s.filter,
			scope_label = scope_label,
			ask = s.ask,
			mode = "git",
			agent_command = agent_command,
			read_only = ro,
			confirm = confirm_node,
		}),
		layer = if s.help
			then ui_kit.help_layer("git")
			elseif s.lsp_hover then ui.col({
				ui.node("overlay", { key = "lsp-hover", anchor = "center", size = "md", modal = true }, {
					ui.card(s.lsp_hover.title, {
						ui.node("scroll", { max = { h = "20lines" } }, {
							if s.lsp_hover.kind == "plaintext"
								then ui.code(s.lsp_hover.contents)
								else ui.md(s.lsp_hover.contents),
						}),
						ui.node("row", { justify = "end" }, {
							ui.button("Close", { size = "sm", variant = "quiet", keys = { "escape" }, actions = { click = "close_hover" } }),
						}),
					}, { icon = "code" }),
				}),
			})
			else nil,
	}
	return out, reveal_id, focus_id
end

-- ---------- events ----------

local function event(s: State, ev: any, cx: BlockCx)
	if ev.ev == "focus" and s.compose then
		cx:frame({ { "focus", ev.id } })
		return
	end
	if ev.ev == "change" and ev.id == "main.split" and type(ev.value) == "table" and #ev.value == 2 then
		s.split_sizes = { tonumber(ev.value[1]) or 0.24, tonumber(ev.value[2]) or 0.76 }
		return
	end
	if ev.ev == "select" then
		local id = tostring(ev.id or "")
		local item = tostring(ev.item or "")
		if string.match(id, "%.scope$") then
			if item == "combined" or item == "working" or item == "commits" then
				set_scope(s, item :: Scope)
			end
		elseif string.match(id, "%.filter$") then
			if item == "all" or item == "open" or item == "agent" or item == "blocking" then
				s.filter = item :: model.Filter
			end
		elseif string.match(id, "%.severity$") then
			if s.compose and s.compose.kind == "new" and (item == "question" or item == "nit" or item == "blocking") then
				s.compose.severity = item
			end
		elseif string.match(id, "%.side%-tab$") then
			if item == "files" or item == "threads" then
				s.side_tab = item
			end
		elseif string.match(id, "%.threads$") then
			local tid = string.match(item, "thread:(.+)$")
			if tid then
				s.open[tid] = true
				select(s, tid)
			end
		elseif string.match(id, "%.commits$") then
			local ci = tonumber(string.match(item, "c(%d+)$"))
			if ci then
				show_commit(s, ci)
			end
		elseif string.match(id, "%.files$") then
			local dir = string.match(item, "dir:(.+)$")
			if dir then
				s.open_dirs[dir] = not s.open_dirs[dir]
			else
				local file = string.match(item, "file:(.+)$")
				if file then
					jump_to_file(s, file)
				end
			end
		end
		return
	end
	if ev.ev ~= "action" or type(ev.act) ~= "string" then
		return
	end
	local name: string = ev.act
	local value: string? = if ev.value ~= nil and ev.value ~= "" then tostring(ev.value) else nil
	local ro = read_only(s)
	local safe = name == "select"
		or name == "collapse"
		or name == "toggle"
		or name == "copy"
		or name == "copy_path"
		or name == "help"
		or name == "filter"
		or name == "filter_all"
		or name == "agent_next"
		or name == "agent_prev"
		or name == "next_unviewed"
		or name == "toggle_unviewed"
		or name == "prev_file"
		or name == "next_file"
		or name == "goto"
		or name == "layout_single"
		or name == "layout_all"
		or name == "toggle_layout"
		or name == "toggle_full_file"
		or name == "commit_prev"
		or name == "commit_next"
		or name == "line"
		or name == "open"
		or name == "open_file"
		or name == "fold_file"
		or name == "toggle_sidebar"
		or name == "mode_unified"
		or name == "mode_split"
		or name == "toggle_split"
		or name == "toggle_wrap"
		or name == "toggle_syntax"
		or name == "toggle_fold_viewed"
		or name == "toggle_since"
		or name == "collapse_all"
		or name == "expand_all"
		or name == "fold_all_files"
		or name == "expand_all_files"
		or name == "refresh"
		or name == "scope_combined"
		or name == "scope_commits"
		or name == "clear_range"
		or name == "cancel_confirm"
		or (name == "reopen" and value == nil)
	if ro and not safe then
		return
	end
	if name == "line" and value then
		local idx = tonumber(value)
		if idx and s.rows[idx] and s.rows[idx].kind == "line" then
			s.anchor = nil
			s.cursor = idx
			s.active_file = s.rows[idx].path
		end
	elseif name == "diff_line" and value then
		local fi = tonumber(value)
		if fi then
			local idx = find_diff_row(s, fi, ev.side, ev.old, ev.new)
			if idx then
				s.anchor = nil
				s.cursor = idx
				s.active_file = s.rows[idx].path
			end
		end
	elseif name == "close_hover" then
		s.lsp_hover = nil
	elseif name == "goto" and value then
		jump_to_file(s, value)
	elseif name == "prev_file" or name == "next_file" then
		step_file(s, if name == "prev_file" then -1 else 1)
	elseif name == "layout_single" or name == "layout_all" then
		set_layout(s, name == "layout_single")
	elseif name == "toggle_layout" then
		set_layout(s, not s.single_file)
	elseif name == "toggle_full_file" then
		toggle_full_file(s)
	elseif name == "toggle_sidebar" then
		s.sidebar_override = not sidebar_visible(s)
	elseif name == "commit_prev" then
		show_commit(s, s.commit - 1)
	elseif name == "commit_next" then
		show_commit(s, s.commit + 1)
	elseif name == "filter_all" then
		s.filter = "all"
	elseif name == "mode_unified" then
		s.split_mode = false
	elseif name == "mode_split" then
		s.split_mode = true
	elseif name == "toggle_split" then
		s.split_mode = not s.split_mode
	elseif name == "toggle_wrap" then
		s.wrap = not s.wrap
	elseif name == "toggle_fold_viewed" then
		s.fold_viewed = not s.fold_viewed
	elseif name == "toggle_since" then
		s.since = not s.since
		s.commit = 1
		s.diff = nil
		s.diff_sha = nil
		load(s)
	elseif name == "collapse_all" then
		s.all_collapsed = true
		s.open = {}
	elseif name == "expand_all" then
		s.all_collapsed = false
		s.open = {}
	elseif name == "fold_all_files" or name == "expand_all_files" then
		fold_files(s, name == "fold_all_files")
	elseif name == "mark_all_viewed" then
		viewed(s, true)
	elseif name == "mark_all_read" and s.rv then
		ui_kit.mark_all_read(s.cx, s.rv, threads(s), function() load(s) end)
	elseif name == "refresh" then
		s.first = true
		load(s)
	elseif name == "scope_combined" then
		set_scope(s, "combined")
	elseif name == "scope_commits" then
		set_scope(s, "commits")
	elseif name == "fold_file" and value then
		local cur = is_file_folded(s, value, viewed_map(s)[value] == true)
		s.file_folded[value] = not cur
	elseif name == "file_comment" and value then
		s.file_folded[value] = false
		s.compose = { kind = "new", path = value, text = "", severity = "question" }
	elseif name == "review_comment" then
		s.compose = { kind = "new", path = nil, from = nil, to = nil, text = "", severity = "question" }
	elseif name == "copy_path" and value then
		ui_kit.copy_path(s.cx, value)
	elseif name == "open_file" and value and s.data then
		local line = 1
		if s.diff then
			for _, f in s.diff :: { any } do
				if f.path == value then
					local first = f.hunks and f.hunks[1]
					if first and first.new_start > 0 then
						line = first.new_start
					end
					break
				end
			end
		end
		act.open_place(s.cx, s.data.review.root .. "/" .. value, line)
	elseif name == "toggle_viewed" and value then
		viewed(s, false, value)
	elseif name == "next_unviewed" then
		goto_next_unviewed(s)
	elseif name == "toggle_unviewed" then
		s.only_unviewed = not s.only_unviewed
	elseif name == "comment_range" or name == "comment_cursor" then
		apply_selection(s, nil)
	elseif name == "clear_range" then
		s.anchor = nil
	elseif name == "save_compose" then
		save_compose(s)
	elseif name == "cancel_compose" then
		s.compose = nil
	elseif name == "retry_ask" then
		ask(s, nil)
	elseif name == "pin_agent" and s.data then
		s.cx:open(ui_kit.pin_agent_url(s.cx.pane, s.rv, s.data.review.agent_command))
	elseif name == "approve" and s.rv and s.data then
		local counts = view_counts(s, active_files(s))
		if counts.files_viewed < counts.files_total then
			s.confirm = "approve"
		else
			s.confirm = nil
			write(s, { "review", "close", s.rv :: string, "--state", "approved" })
		end
	elseif name == "confirm_approve" and s.rv then
		s.confirm = nil
		write(s, { "review", "close", s.rv :: string, "--state", "approved" })
	elseif name == "close_review" and s.rv then
		s.confirm = "close"
	elseif name == "confirm_close" and s.rv then
		s.confirm = nil
		write(s, { "review", "close", s.rv :: string, "--state", "closed" })
	elseif name == "cancel_confirm" then
		s.confirm = nil
	elseif name == "reopen" and value == nil and ro and s.rv then
		write(s, { "review", "reopen", s.rv :: string })
	else
		verb(s, name, value)
	end
end

apply_selection = function(s: State, ranges: { any }?, text: string?)
	local first: number? = nil
	local last: number? = nil
	for _, r in (ranges or {}) :: { any } do
		local line_key = string.match(r.node or "", "(f%d+h%d+l%d+)")
		if line_key then
			for i, row in s.rows do
				if row.key == line_key then
					first = if first then math.min(first, i) else i
					last = if last then math.max(last, i) else i
				end
			end
		end
	end
	if not first and type(text) == "string" and text:find("%S") then
		first, last = model.match_selected_lines(s.rows, text, s.active_file, s.cursor)
	end
	if first and last then
		s.anchor = if first ~= last then first else nil
		s.cursor = last
		s.active_file = s.rows[last].path
	end
	local path, side, from, to = selected_lines(s)
	if path then
		s.file_folded[path] = false
		s.compose = { kind = "new", path = path, side = side, from = from, to = to, text = "", severity = "question" }
		s.anchor = nil
	end
	s.cx:render()
end

function M.files(s: State): { any }
	local out = {}
	if not s.data then
		return out
	end
	if s.scope == "combined" and s.data.combined_files then
		for _, f in s.data.combined_files do
			table.insert(out, {
				path = "0\0" .. f.path,
				label = f.path,
				detail = "all changes" .. (if f.viewed then " · viewed" else ""),
			})
		end
	elseif s.scope == "working" and s.data.working_files then
		for _, f in s.data.working_files do
			table.insert(out, {
				path = "w\0" .. f.path,
				label = f.path,
				detail = "working tree" .. (if f.viewed then " · viewed" else ""),
			})
		end
	else
		for ci, c in (s.data.commits or {}) :: { any } do
			for _, f in (c.files or {}) :: { any } do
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
	local tag, path = string.match(file, "^([^%z]+)%z(.*)$")
	if not tag or not path then
		return
	end
	if tag == "w" then
		if s.scope ~= "working" then
			request_file(s, path)
			set_scope(s, "working")
			return
		end
	else
		local n = tonumber(tag)
		if not n then
			return
		end
		if n == 0 then
			if s.scope ~= "combined" then
				request_file(s, path)
				set_scope(s, "combined")
				return
			end
		elseif s.scope ~= "commits" or n ~= s.commit then
			request_file(s, path)
			set_scope(s, "commits", n)
			return
		end
	end
	jump_to_file(s, path)
	s.cx:render()
end

function M.ref(s: State): string?
	return if s.rv and s.sel then s.rv .. "#" .. s.sel else nil
end

function M.define()
	tern.block.define("review-git", {
		font = "sans",
		init = function(cx, args, saved)
			local sv = if type(saved) == "table" then saved else nil
			local scope: Scope = if sv and (sv.scope == "combined" or sv.scope == "working" or sv.scope == "commits") then sv.scope else "combined"
			local split_sizes = { 0.24, 0.76 }
			if sv and type(sv.split_sizes) == "table" and #sv.split_sizes == 2 then
				local a, b = tonumber(sv.split_sizes[1]), tonumber(sv.split_sizes[2])
				if a and b then
					split_sizes = { a, b }
				end
			end
			local s: State = {
				cx = cx,
				pointer = args[1] or "",
				rv = nil,
				data = nil,
				scope = if not sv and args[3] == "working" then "working" else scope,
				side_tab = if sv and sv.side_tab == "threads" then "threads" else "files",
				sidebar_override = if sv and type(sv.sidebar_override) == "boolean"
					then sv.sidebar_override
					elseif sv and type(sv.sidebar) == "boolean" then sv.sidebar
					else nil,
				split_sizes = split_sizes,
				split_mode = if sv and type(sv.split_mode) == "boolean" then sv.split_mode else false,
				single_file = if sv and type(sv.single_file) == "boolean" then sv.single_file else true,
				full_file = if sv and type(sv.full_file) == "boolean" then sv.full_file else false,
				active_file = if sv and type(sv.active_file) == "string" then sv.active_file else nil,
				wrap = if sv and type(sv.wrap) == "boolean" then sv.wrap else false,
				fold_viewed = if sv and type(sv.fold_viewed) == "boolean" then sv.fold_viewed else true,
				only_unviewed = if sv then sv.only_unviewed == true else false,
				since = if sv and type(sv.since) == "boolean" then sv.since else false,
				commit = if sv and type(sv.commit) == "number" and sv.commit >= 1 then sv.commit else 1,
				diff = nil,
				diff_sha = nil,
				diff_full = false,
				diff_file = nil,
				rows = {},
				cursor = 0,
				anchor = nil,
				sel = if not sv and type(args[2]) == "string" and args[2] ~= "" then args[2] else nil,
				open = {},
				open_dirs = {},
				file_folded = {},
				all_collapsed = false,
				filter = "all",
				help = false,
				lsp_hover = nil,
				confirm = nil,
				compose = nil,
				comment_token = if not sv and type(args[4]) == "string" and args[4] ~= "" then args[4] else nil,
				ask = nil,
				gone = false,
				err = nil,
				loading = false,
				again = false,
				first = true,
				waiting_agent = false,
				scroll = nil,
				pending_goto = nil,
				pending_thread = nil,
				pending_line = nil,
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
				select = function(st: State, thread: string, working: boolean?)
					select(st, thread, working)
					st.cx:render()
				end,
				selection = apply_selection,
				ref = M.ref,
				files = M.files,
				goto_file = M.goto_file,
				cmd = run_cmd,
				cursor_place = cursor_place,
				lsp_hover = function(st: State, title: string, contents: string, kind: string)
					st.help = false
					st.lsp_hover = { title = title, contents = contents, kind = kind }
					st.cx:render()
				end,
				comment = function(st: State, anchor: any): string?
					local problem = apply_comment(st, anchor)
					if problem then
						return problem
					end
					st.err = nil
					load(st)
					return nil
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
			load(s)
			return s
		end,
		save = function(s: State)
			return {
				scope = s.scope,
				side_tab = s.side_tab,
				sidebar_override = s.sidebar_override,
				split_sizes = s.split_sizes,
				split_mode = s.split_mode,
				single_file = s.single_file,
				full_file = s.full_file,
				active_file = s.active_file,
				wrap = s.wrap,
				fold_viewed = s.fold_viewed,
				only_unviewed = s.only_unviewed,
				since = s.since,
				commit = s.commit,
			}
		end,
		unmount = function(s, cx)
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
		view = function(s, cx)
			local v, reveal_id, focus_id = build_view(s)
			if reveal_id then
				s.scroll = nil
				cx:frame({ { "reveal", reveal_id, "nearest" } })
			end
			if focus_id then
				cx:frame({ { "focus", focus_id } })
			end
			return v
		end,
		key = key,
		event = event,
	})
end

return M
