--!strict
-- Window half: routes for `.review` files and `tern-review://` links, the
-- file-block commands (⌃⌥⌘C, ⌥⌘R), palette commands, overrides, highlights
-- and agent asks.

local model = require("./lib/model")
local native = require("./lib/native")

local DOC_KIND = "tern-review.review-doc"
local GIT_KIND = "tern-review.review-git"

local function config(): { [string]: any }
	local ok, v = pcall(tern.kv.get, "config")
	return if ok and type(v) == "table" then v else {}
end

local function decode(s: string): string
	return (string.gsub(s, "%%(%x%x)", function(h)
		return string.char(tonumber(h, 16) :: number)
	end))
end

-- The review block in `pane`, if it is one: "doc", "git" or nil.
local function review_kind(cx: WindowCx, pane: number?): string?
	if not pane then
		return nil
	end
	local info = cx.session:pane(pane)
	if not info then
		return nil
	end
	if info.block == DOC_KIND then
		return "doc"
	elseif info.block == GIT_KIND then
		return "git"
	end
	return nil
end

local function send(cx: WindowCx, data: any, timeout: number?): Awaitable<any>
	return cx.hosts:send("local", data, { timeout_ms = timeout or 15000 })
end

-- The pane this window created for each review. Remembered until its pane
-- closes, so another open can focus it before the host registers the block.
local opened: { [string]: number } = {}

local function pane_in_session(cx: WindowCx, pane: number): boolean
	return cx.session:pane(pane) ~= nil
end

-- The pane in this window's session that shows a review, if any.
local function own_review_pane(cx: WindowCx, panes: { number }?): number?
	return model.open_pane(panes, nil, function(pane)
		return pane_in_session(cx, pane)
	end)
end

-- Opens a review pointer: focuses a block already showing it in this window,
-- else opens the right block kind beside the focused pane.
local function open_pointer(cx: WindowCx, pointer: string, how: How?, thread: string?, working: boolean?)
	send(cx, { op = "resolve", pointer = pointer }):next(function(answer, err, cx2)
		if not cx2 then
			return
		end
		if err or not answer or answer.error then
			cx2:toast("error", "Cannot open the review", err or (answer and answer.error))
			return
		end
		local rv = if type(answer.review) == "string" then answer.review else nil
		local own = model.open_pane(answer.panes, rv and opened[rv], function(pane)
			return pane_in_session(cx2, pane)
		end)
		if rv and not own and opened[rv] then
			opened[rv] = nil
		end
		if own then
			if rv then
				opened[rv] = own
			end
			cx2.layout:focus(own)
			if thread then
				send(cx2, { op = "select", pane = own, thread = thread, working = working })
			end
			return
		end
		local kind = if answer.kind == "git" then GIT_KIND else DOC_KIND
		local args = if thread then { pointer, thread, if working then "working" else "combined" } else { pointer }
		local pane = cx2:new_block(kind, args, how or "default")
		if pane and rv then
			opened[rv] = pane
		end
		if not pane then
			cx2:toast("error", "Cannot open the review", "The tern-review plugin does not run on this host")
		end
	end)
end

native.start(open_pointer)

-- Open requests name the host; file reads return its numeric slot.
local function route_how(h: any): any
	if h == "below" or h == "beside" or h == "glimpse" or h == "over"
		or h == "preview" or h == "replace" or h == "split" or h == "tab" then
		return h
	end
	return nil
end

local function config_file_changed(): boolean
	local ok, meta = pcall(tern.kv.get, "config_file")
	if not ok or type(meta) ~= "table" then
		return true
	end
	local path = meta.path
	if type(path) ~= "string" then
		return false
	end
	local ok_read, text = pcall(tern.fs.read, path, 1024 * 1024)
	if ok_read then
		return text ~= meta.raw
	end
	-- A missing config file means defaults; no need to ask the host when the
	-- snapshot already says off (which is the only way a deleted file can end).
	return config()["review.open_markdown"] == true
end

local function open_editor(cx: WindowCx, path: string, line: number?, how: any)
	local ok = pcall(function()
		cx.docs:open(path, { how = how, line = line })
	end)
	if not ok then
		cx:open(path, how)
	end
end

local function is_local(cx: WindowCx, host: (string | number)?): boolean
	for _, h in cx.hosts:list() do
		if h.kind == "local" then
			return h.name == host or h.id == host
		end
	end
	return false
end

-- A pane on this machine, not one on a remote host whose cwd is a path there.
local function pane_is_local(cx: WindowCx, pane: number): boolean
	for _, h in cx.hosts:list() do
		if h.kind == "local" then
			return table.find(h.panes, pane) ~= nil
		end
	end
	return false
end

tern.route.open(function(req, cx)
	if string.sub(req.path, -7) == ".review" then
		if not is_local(cx, req.host) then
			return nil
		end
		open_pointer(cx, req.path, if req.how == "default" then nil else req.how)
		return { handled = true }
	end
	if req.origin ~= "carly" and string.lower(string.sub(req.path, -3)) == ".md"
		and is_local(cx, req.host) then
		local path = req.path
		local line = req.line
		local how = route_how(req.how)
		if config_file_changed() then
			send(cx, { op = "open_markdown", path = path }):next(function(answer, err, cx2)
				if not cx2 then
					return
				end
				if not err and answer and answer.open_markdown == true then
					if answer.pointer then
						open_pointer(cx2, answer.pointer)
					else
						cx2:new_block(DOC_KIND, { "new:" .. path }, "default")
					end
				else
					open_editor(cx2, path, line, how)
				end
			end)
			return { handled = true }
		end
		if config()["review.open_markdown"] == true then
			send(cx, { op = "find_review", path = path }):next(function(answer, err, cx2)
				if not cx2 then
					return
				end
				if not err and answer and answer.pointer then
					open_pointer(cx2, answer.pointer)
				else
					cx2:new_block(DOC_KIND, { "new:" .. path }, "default")
				end
			end)
			return { handled = true }
		end
		return nil
	end
	return nil
end)

-- ---------- agent asks ----------

local function prompt_for(answer: any, cover: boolean?): string
	if answer.thread and answer.thread ~= tern.json.null then
		if cover then
			return string.format(
				"Review %s: answer thread %s and every waiting thread with trv (skill: tern-review).\nRun: trv thread show %s %s\nRun: trv thread list %s --waiting",
				answer.review,
				answer.thread,
				answer.review,
				answer.thread,
				answer.review
			)
		end
		return string.format(
			"Review %s: answer thread %s with trv (skill: tern-review).\nRun: trv thread show %s %s",
			answer.review,
			answer.thread,
			answer.review,
			answer.thread
		)
	end
	return string.format(
		"Review %s, round %s: answer the waiting threads with trv (skill: tern-review).\nRun: trv thread list %s --waiting",
		answer.review,
		tostring(answer.round),
		answer.review
	)
end

local function inside(cwd: string, root: string): boolean
	return cwd == root or string.sub(cwd, 1, #root + 1) == root .. "/"
end

local function local_host(cx: WindowCx): number?
	for _, h in cx.hosts:list() do
		if h.kind == "local" then
			return h.id
		end
	end
	return nil
end

local function pick_agent(agents: { any }, root: string, last: any, resolved: any, host_id: number?): any
	local best: any = nil
	for _, a in agents do
		local row: any = a
		if host_id == nil or row.host ~= host_id then
			continue
		end
		local cwd = a.cwd
		local hit = a.state ~= "exited" and type(cwd) == "string" and inside(cwd, root)
		if not hit and resolved and resolved.cwds and type(cwd) == "string" then
			local real = resolved.cwds[cwd]
			hit = real ~= nil and inside(real, resolved.root)
		end
		if hit then
			if a.pane == last then
				return a
			end
			if not best or (a.state == "idle" and best.state ~= "idle") or (a.state == best.state and a.pane < best.pane) then
				best = a
			end
		end
	end
	return best
end

-- The agent pane each review's open round went to. Only these panes' events
-- count; any other agent is not ours. `queued`: Tern holds the prompt; `covers`:
-- the prompt covers the waiting list; `named`: the thread the prompt names.
-- `behind`: the agent was on other work when asked, so its turn is not only the round's.
type Round = model.LiveRound
local rounds: { [string]: Round } = {}
local round_seq = 0
local failed_error: { [number]: string } = {}

-- The agent in `pane` while it works or waits for the user.
local function busy_agent(cx: WindowCx, pane: number): AgentBlock?
	for _, a in cx.agents:list() do
		if a.pane == pane and (a.state == "working" or a.state == "waiting_input") then
			return a
		end
	end
	return nil
end

-- Ends every round pane `pane` works on, saying how.
local function end_rounds(cx: WindowCx, pane: number, what: string)
	for rv, r in table.clone(rounds) do
		if r.pane == pane then
			rounds[rv] = nil
			local stopped = r.stopping and what ~= "closed" and what ~= "left"
			send(cx, { op = "round", rv = rv, what = if stopped then "interrupted" else what })
		end
	end
end

tern.on("agent_finished", function(ev, cx)
	end_rounds(cx, ev.pane, ev.result)
end)

-- Fires after agent_finished when the agent ended with its pane. Alone, the
-- agent runs on but its pane left this window, which hears no more of it.
tern.on("pane_closed", function(ev, cx)
	end_rounds(cx, ev.pane, "left")
end)

tern.on("agent_state", function(ev, cx)
	if ev.new == "idle" and not busy_agent(cx, ev.pane) then
		-- A turn can end without "done" or an error, which is no agent_finished.
		end_rounds(cx, ev.pane, "done")
	end
	if ev.new ~= "waiting_input" and ev.new ~= "working" then
		return
	end
	local notice = model.agent_round_notice(rounds, failed_error, ev, cx.agents:list())
	if notice.kind == "not_delivered" and notice.rv then
		rounds[notice.rv] = nil
		if notice.detail then
			failed_error[ev.pane] = notice.detail
		end
		send(cx, { op = "round", rv = notice.rv, what = "not_delivered", detail = notice.detail })
		return
	end
	if notice.kind ~= "event" then
		return
	end
	for rv, r in rounds do
		if r.pane == ev.pane and not r.stopping then
			send(cx, { op = "round", rv = rv, what = ev.new })
		end
	end
end)

-- omp sends a prompt, and its Stop, to the session it shows. While that is a
-- subagent, goes back to main with the viewing header's own exit, as a click
-- does; the draft stays. `left`: there was a subagent to leave. `composer`:
-- omp shows its composer.
local function back_to_main(cx: WindowCx, pane: number): (boolean, boolean)
	local tree = cx.session:surface(pane, { root = "dock", nodes = 5000 })
	local composer = false
	-- A rooted read answers under `main`.
	local nodes = { if type(tree) == "table" then tree.main else nil }
	while #nodes > 0 do
		local node = table.remove(nodes) :: TspNode
		local p = node.p
		local role = p and p.role
		if role == "omp.composer.exit" then
			cx.session:event(pane, { ev = "action", sf = (tree :: SurfaceTree).surface.id, id = node.id, act = (p :: any).actions.click })
			return true, composer
		end
		composer = composer or (type(role) == "string" and string.find(role, "^omp%.editor") ~= nil)
		for _, child in (node.c or {}) :: { TspNode } do
			table.insert(nodes, child)
		end
	end
	return false, composer
end

-- How often, and how far apart, an ask looks for omp to be back on main.
local BACK_TRIES = 5
local BACK_EVERY_MS = 300

local function ready_for_single(row: any?): boolean
	return row ~= nil
		and row.at_prompt == true
		and row.delivery_error == nil
		and row.state ~= "waiting_input"
		and row.state ~= "exited"
end

local function deliver(cx: WindowCx, ask_id: string, answer: any, tries: number, resolved: any?)
	local prompt = prompt_for(answer)
	local combined_prompt = prompt_for(answer, true)
	local round_prompt = prompt_for({ review = answer.review, round = answer.round })
	local named_thread = if type(answer.thread) == "string" and answer.thread ~= "" then answer.thread else nil
	local waiting = if type(answer.waiting) == "table" then answer.waiting else {}
	local root = answer.root
	local pinned = if answer.agent_command ~= tern.json.null then answer.agent_command else nil
	local agents = cx.agents:list()
	local host_id = local_host(cx)
	local target: number? = nil
	local target_row: any? = nil
	if pinned then
		for _, a in agents do
			local row: any = a
			if host_id ~= nil and row.host == host_id and a.command == pinned and a.state ~= "exited" then
				target = a.pane
				target_row = row
				break
			end
		end
	else
		local last = tern.kv.get("agent:" .. answer.review)
		local best = pick_agent(agents, root, last, resolved, host_id)
		target = best and best.pane
		target_row = best
		if not target and resolved == nil then
			local paths: { string } = { root }
			local candidates: { string } = {}
			local seen: { [string]: boolean } = { [root] = true }
			if host_id then
				for _, a in agents do
					local row: any = a
					if a.state ~= "exited" and type(a.cwd) == "string" and row.host == host_id then
						local cwd = a.cwd :: string
						if not seen[cwd] then
							seen[cwd] = true
							table.insert(paths, cwd)
							table.insert(candidates, cwd)
						end
					end
				end
			end
			if #candidates > 0 then
				send(cx, { op = "realpaths", paths = paths }, 3000):next(function(answer2, err, cx2)
					if not cx2 then
						return
					end
					local next_resolved: any = false
					if not err and answer2 and type(answer2.paths) == "table" and #answer2.paths == #paths then
						local real_root = answer2.paths[1]
						if type(real_root) == "string" then
							local cwds: { [string]: string } = {}
							for i, cwd in candidates do
								local real = answer2.paths[i + 1]
								if type(real) == "string" then
									cwds[cwd] = real
								end
							end
							next_resolved = { root = real_root, cwds = cwds }
						end
					end
					deliver(cx2, ask_id, answer, tries, next_resolved)
				end)
				return
			end
		end
	end
	-- Leaving a subagent takes omp a moment: ask once it shows main.
	local viewing = target ~= nil and back_to_main(cx, target)
	if viewing and tries > 0 then
		tern.timer(BACK_EVERY_MS, function(cx2)
			if cx2 then
				deliver(cx2, ask_id, answer, tries - 1, resolved)
			end
		end)
		return
	end
	local queued, behind, used_cover, prompt_named = false, false, false, named_thread
	local ok, err = pcall(function()
		if viewing then
			error("omp still shows a subagent: go back to main, then send again", 0)
		elseif target then
			-- Read before the ask, which makes the agent show as working.
			-- A chat that cannot take the prompt now gets a prompt that names
			-- its thread and every waiting thread: the agent reads the waiting
			-- list when it runs, so later asks are covered. An awake ready chat
			-- keeps the single-thread prompt.
			local open = rounds[answer.review]
			if open and open.pane == target then
				behind = open.behind == true
			else
				behind = busy_agent(cx, target) ~= nil
			end
			local use_cover = named_thread == nil or not ready_for_single(target_row)
			if use_cover then
				prompt = if named_thread then combined_prompt else round_prompt
			end
			local status = cx.agents:try_ask(target, prompt).status
			if status == "exited" then
				error("The agent has exited", 0)
			elseif status == "busy" then
				-- Only coalesce a prompt already queued for this review, and
				-- only when it truly covers the new ask.
				local pending = rounds[answer.review]
				if not pending or pending.pane ~= target or not pending.queued then
					error("The agent already has a pending prompt", 0)
				end
				if named_thread then
					local is_waiting = table.find(waiting, named_thread) ~= nil
					if pending.named ~= named_thread and not (pending.covers and is_waiting) then
						error("The agent already has a pending prompt", 0)
					end
				elseif not pending.covers then
					error("The agent already has a pending prompt", 0)
				end
				queued = true
				used_cover = pending.covers == true
				prompt_named = pending.named
			elseif status == "queued" then
				queued = true
				used_cover = use_cover
				prompt_named = named_thread
			elseif status == "accepted" then
				used_cover = use_cover
				prompt_named = named_thread
			else
				error("The agent could not take the prompt", 0)
			end
		else
			local cmd = pinned or config()["agent.default_command"]
			if cmd == "" or cmd == tern.json.null then
				cmd = nil
			end
			prompt = if named_thread then combined_prompt else round_prompt
			target = cx.agents:start({ prompt = prompt, cwd = root, command = cmd })
			queued = true
			used_cover = true
			prompt_named = named_thread
		end
	end)
	if ok and target then
		tern.kv.set("agent:" .. answer.review, target)
		round_seq += 1
		failed_error[target] = nil
		rounds[answer.review] = { pane = target, queued = queued, covers = used_cover, named = prompt_named, behind = behind, stopping = false, seq = round_seq }
	end
	send(cx, { op = "asked", ask = ask_id, ok = ok, round = used_cover })
	if not ok then
		cx:toast("error", "Could not ask the agent", tostring(err))
	end
end

local function prompt_pin(cx: WindowCx, pane: number, rv: string, cur: string)
	cx:prompt({
		placeholder = "Agent command (leave empty to use default)",
		value = cur,
		icon = "terminal",
		action = "pin agent",
	}):next(function(text, _, cx2)
		if not cx2 or type(text) ~= "string" then
			return
		end
		send(cx2, { op = "pin", pane = pane, rv = rv, command = text }):next(function(answer, err, cx3)
			if not cx3 then
				return
			end
			if err or not answer or answer.error then
				cx3:toast("error", "Cannot update agent pin", err or (answer and answer.error))
			else
				cx3:toast("info", if text:find("%S") then "Pinned agent updated" else "Agent pin cleared")
			end
		end)
	end)
end

-- ---------- links ----------

local function sync_notes(cx: WindowCx, pane: number)
	send(cx, { op = "notes", pane = pane }):next(function(answer, err, cx2)
		if err or not cx2 or not answer then
			return
		end
		local keep: { [string]: boolean } = {}
		for _, note in answer.notes do
			keep[note.id] = true
			pcall(function()
				cx2.session:annotate(pane, note)
			end)
		end
		for _, old in cx2.session:annotations(pane) do
			if not keep[old.id] then
				cx2.session:unannotate(pane, old.id)
			end
		end
	end)
end

tern.route.link(function(link, cx)
	local op, p = model.parse_link(link.url)
	if not op then
		return nil
	end
	if op == "ask" then
		-- Only a link from a review block carries a valid ask; the host
		-- answers each id once.
		if review_kind(cx, link.pane) and p.ask then
			local ask_id = p.ask
			send(cx, { op = "claim", ask = ask_id }):next(function(answer, err, cx2)
				if not cx2 then
					return
				end
				if err then
					cx2:toast("error", "Ask failed", err)
				elseif answer then
					deliver(cx2, ask_id, answer, BACK_TRIES)
				end
			end)
		end
	elseif op == "pin" and p.rv then
		local pane = tonumber(p.pane)
		if pane and pane == link.pane and review_kind(cx, pane) then
			prompt_pin(cx, pane, p.rv, decode(p.cur or ""))
		end
	elseif op == "selection" and p.token then
		local pane = tonumber(p.pane)
		local sel = pane and cx.session:selection(pane) or nil
		local ranges = if sel and sel.source then sel.source.ranges else nil
		send(cx, {
			op = "selection",
			token = p.token,
			ranges = ranges,
			text = if sel and type(sel.text) == "string" then sel.text else tern.json.null,
		})
	elseif op == "sync" and p.pane then
		local pane = tonumber(p.pane)
		if pane then
			sync_notes(cx, pane)
		end
	elseif op == "open" and p.path then
		local path = decode(p.path)
		local line = tonumber(p.line) or 1
		local ok = pcall(function()
			cx.docs:open(path, { how = "beside", line = line })
		end)
		if not ok then
			cx:open(path, "beside")
		end
	end
	return { handled = true }
end)

tern.on("annotation", function(ev, cx)
	if ev.act == "click" and not ev.path then
		send(cx, { op = "select", pane = ev.pane, thread = ev.id })
		return true
	end
	return false
end)

-- ---------- file block commands ----------

-- The focused file block: its path and the normalized byte range of the
-- selection, or of the caret's line when nothing is selected.
local function file_target(cx: WindowCx): (string?, number?, number?, string?)
	local pane = cx.session:focused()
	if not pane then
		return nil, nil, nil, "Focus a file first"
	end
	local r = cx.session:read(pane)
	if type(r) ~= "table" or r.kind ~= "file" or not r.path then
		return nil, nil, nil, "Focus a file block first"
	end
	if not is_local(cx, r.host) then
		return nil, nil, nil, "Review a local file instead"
	end
	if r.dirty then
		return nil, nil, nil, "Save the file first: comments anchor to the text on disk"
	end
	local path = r.path :: string
	local ok, raw = pcall(tern.fs.read, path, 8 * 1024 * 1024)
	if not ok then
		return path, nil, nil, nil
	end
	local sel = r.selection
	if type(sel) == "table" and sel.anchor and sel.head and sel.anchor ~= sel.head then
		local a, b = math.min(sel.anchor, sel.head), math.max(sel.anchor, sel.head)
		return path, model.normalize_offset(raw, a), model.normalize_offset(raw, b), nil
	end
	local caret = r.caret
	if type(caret) == "table" and caret.line then
		local text = string.gsub(string.gsub(raw, "^\239\187\191", ""), "\r\n", "\n")
		local at = 0
		local line = 1
		while line < caret.line do
			local nl = string.find(text, "\n", at + 1, true)
			if not nl then
				break
			end
			at = nl
			line += 1
		end
		local from, to = model.line_range(text, at)
		if to > from then
			return path, from, to, nil
		end
	end
	return path, nil, nil, nil
end

local function review_this_file(cx: WindowCx, with_comment: boolean)
	local path, from, to, problem = file_target(cx)
	if problem or not path then
		cx:toast("info", problem or "Focus a file first")
		return
	end
	local file = path :: string
	local function go(cx2: WindowCx)
		send(cx2, { op = "find_review", path = file }):next(function(answer, err, cx3)
			if not cx3 then
				return
			end
			if err or (answer and answer.error) then
				cx3:toast("error", "Cannot look up reviews", err or answer.error)
				return
			end
			if answer and answer.pointer then
				open_pointer(cx3, answer.pointer, "beside")
			else
				cx3:new_block(DOC_KIND, { "new:" .. file }, "beside")
			end
		end)
	end
	if with_comment then
		send(cx, { op = "pending", path = file, from = from, to = to }):next(function(_, err, cx2)
			if cx2 and not err then
				go(cx2)
			end
		end)
	else
		go(cx)
	end
end

tern.command({
	id = "comment",
	block = "file",
	title = "Review: comment",
	icon = "message",
	keys = { "ctrl+alt+cmd+c" },
	run = function(cx)
		review_this_file(cx, true)
	end,
})

tern.command({
	id = "this-file",
	block = "file",
	title = "Review: this file",
	icon = "doc-review",
	keys = { "alt+cmd+r" },
	run = function(cx)
		review_this_file(cx, false)
	end,
})

-- ---------- comments from Tern's own Git view ----------

local CHANGED_DIFF = "This diff changed; refresh it and pick the line again."

local function contains_pane(node: any, pane: number): boolean
	if type(node) ~= "table" then
		return false
	end
	if node.pane == pane then
		return true
	end
	return contains_pane(node[1], pane) or contains_pane(node[2], pane)
end

local function is_glimpse(cx: WindowCx, pane: number?): boolean
	if not pane then
		return false
	end
	local info = cx.session:pane(pane)
	local tab = if info and type(info.tab) == "number" then info.tab else cx.session:tab_of(pane)
	if not tab then
		return false
	end
	local lay = cx.session:layout(tab)
	if not lay or contains_pane(lay.root, pane) then
		return false
	end
	local floats: { any } = lay.floats or {}
	for _, f in floats do
		if type(f) == "table" and f.pane == pane then
			return false
		end
	end
	return true
end

local function close_review_overlay(cx: WindowCx, source_pane: number?)
	if is_glimpse(cx, source_pane) then
		cx:command("review_changes")
	end
end

local function comment_git(cx: WindowCx, info: any, keyboard: boolean)
	if info.host and not is_local(cx, info.host) then
		cx:toast("info", "Comment in tern-review needs a local Git pane.")
		return
	end
	local pane = info.pane
	if not pane then
		cx:toast("info", "Comment in tern-review needs a local Git pane.")
		return
	end
	local r = cx.git:review(pane)
	if not r then
		cx:toast("info", "Open Review changes to comment in tern-review.")
		return
	end
	if info.root and info.root ~= r.repo then
		cx:toast("info", "This Git view is from another repository.")
		return
	end
	local path = info.path or r.path
	local lines = r.lines
	if keyboard then
		if not lines or not path then
			cx:toast("info", "Select a diff line first.")
			return
		end
	elseif not lines or r.path ~= info.path or lines.side ~= info.side or lines.from ~= info.from or lines.to ~= info.to then
		cx:toast("info", CHANGED_DIFF)
		return
	end
	if not path or not lines or type(lines.from) ~= "number" or type(lines.to) ~= "number" or lines.to < lines.from then
		cx:toast("info", "Select a diff line first.")
		return
	end
	local side, from, to, quote = lines.side, lines.from, lines.to, lines.quote
	local source = r.source
	local function submit(cx2: WindowCx, patch: string?)
		local data: any = {
			op = "git_comment",
			repo = r.repo,
			source = source,
			path = path,
			side = side,
			from = from,
			to = to,
			quote = if type(quote) == "string" then quote else tern.json.null,
		}
		if patch then
			data.patch = patch
		end
		send(cx2, data, 30000):next(function(answer, err, cx3)
			if not cx3 then
				return
			end
			if err then
				cx3:toast("error", "Cannot comment", tostring(err))
			elseif not answer or answer.error then
				cx3:toast("info", (answer and answer.error) or "Cannot comment on this Git diff.")
			elseif type(answer.review) == "string" and type(answer.pointer) == "string" and type(answer.anchor) == "table" then
				local token = if type(answer.token) == "string" then answer.token else nil
				local own = own_review_pane(cx3, answer.panes)
				if own then
					if token then
						send(cx3, { op = "clear_comment", token = token }):next(function() end)
					end
					send(cx3, { op = "comment", pane = own, review = answer.review, anchor = answer.anchor }):next(function(res, err2, cx4)
						if not cx4 then
							return
						end
						if err2 or not res or res.error then
							cx4:toast("info", "Cannot comment", tostring(err2 or (res and res.error)))
							return
						end
						close_review_overlay(cx4, pane)
						cx4.layout:focus(own)
					end)
				else
					local kind = if answer.kind == "git" then GIT_KIND else DOC_KIND
					local args: { string } = if kind == GIT_KIND then { answer.pointer, "", "", token or "" } else { answer.pointer }
					local target = cx3:new_block(kind, args, "beside")
					if not target then
						if token then
							send(cx3, { op = "clear_comment", token = token }):next(function() end)
						end
						cx3:toast("error", "Cannot open the review", "The tern-review plugin does not run on this host")
						return
					end
					close_review_overlay(cx3, pane)
					cx3.layout:focus(target)
				end
			end
		end)
	end
	local function with_patch(cx2: WindowCx)
		if (source.kind == "worktree" and source.side == "unstaged") or source.kind == "commit" then
			local opts: { path: string, rev: string?, staged: boolean } = { path = path, staged = false }
			if source.kind == "commit" then
				opts.rev = source.commit
			end
			cx2.git:diff(r.repo, opts):next(function(patch, err, cx3)
				if not cx3 then
					return
				end
				if err then
					cx3:toast("info", CHANGED_DIFF)
				else
					submit(cx3, patch)
				end
			end)
		else
			submit(cx2, nil)
		end
	end
	if source.kind == "worktree" and source.side == "unstaged" and side == "old" then
		cx.git:status(r.repo):next(function(st, err, cx2)
			if not cx2 then
				return
			end
			if err or not st then
				cx2:toast("info", CHANGED_DIFF)
				return
			end
			for _, group in { st.staged, st.conflicts } do
				for _, f in group do
					if f.path == path or f.old_path == path then
						cx2:toast("info", "This file has staged changes; the old side is HEAD. Comment on the new side.")
						return
					end
				end
			end
			with_patch(cx2)
		end)
	else
		with_patch(cx)
	end
end

tern.command({
	id = "git-comment",
	block = "git",
	title = "Review: comment",
	description = "Comment on the picked Git lines in tern-review",
	icon = "message",
	keys = { "ctrl+alt+cmd+c" },
	run = function(cx)
		local pane = cx.session:focused()
		local info = pane and cx.session:pane(pane)
		if not pane or not info or info.kind ~= "git" then
			cx:toast("info", "Focus a Git diff first.")
			return
		end
		comment_git(cx, { pane = pane }, true)
	end,
})

tern.git.line_item({
	id = "comment",
	title = "Comment in tern-review",
	icon = "message",
	run = function(info, cx)
		comment_git(cx, {
			pane = info.pane,
			root = info.root,
			host = info.host,
			path = info.path,
			side = info.side,
			from = info.from,
			to = info.to,
		}, false)
	end,
})

-- ---------- palette ----------

-- Compares the focused pane's branch with a base (the default base, else one
-- the reviewer types) and opens the review, reusing an active one.
local function start_code_review(cx: WindowCx, base: string?)
	local pane = cx.session:focused()
	local info = pane and cx.session:pane(pane)
	local cwd = info and info.cwd
	if not cwd then
		cx:toast("info", "Focus a terminal or file in a git repo first")
		return
	end
	if pane and not pane_is_local(cx, pane) then
		cx:toast("info", "Start a code review from a local pane", "A remote pane's folder belongs to another machine")
		return
	end
	send(cx, { op = "start_code", cwd = cwd, base = base or tern.json.null }):next(function(answer, err, cx2)
		if not cx2 then
			return
		end
		if answer and answer.pointer then
			open_pointer(cx2, answer.pointer, "beside")
			return
		end
		local e = err or (answer and answer.error) or "unknown error"
		if not base and answer and answer.needs_base then
			cx2:prompt({ placeholder = "Base branch to compare with", value = "main", icon = "branch", action = "start review" }):next(function(text, _, cx3)
				if cx3 and type(text) == "string" and text ~= "" then
					start_code_review(cx3, text)
				end
			end)
			return
		end
		cx2:toast("error", "Cannot start the code review", e)
	end)
end

tern.command({
	id = "start-code",
	title = "Review: start code review",
	icon = "code-review",
	run = function(cx)
		start_code_review(cx, nil)
	end,
})

tern.command({
	id = "open",
	title = "Review: open…",
	icon = "list",
	run = function(cx)
		send(cx, { op = "list" }):next(function(answer, err, cx2)
			if not cx2 then
				return
			end
			if err or not answer or answer.error then
				cx2:toast("error", "Cannot list reviews", err or (answer and answer.error))
				return
			end
			local items = {}
			for _, r in answer.reviews do
				table.insert(items, {
					id = r.pointer,
					label = r.id .. " · " .. tostring(r.title or ""),
					detail = string.format("%s · open %d · waiting %d · %s", r.kind, r.counts.open, r.counts.waiting, r.root),
				})
			end
			if #items == 0 then
				cx2:toast("info", "No active reviews")
				return
			end
			cx2:pick({ items = items, placeholder = "Open a review" } :: any):next(function(item, _, cx3)
				if item and cx3 then
					open_pointer(cx3, (item :: any).id)
				end
			end)
		end)
	end,
})

local function focused_review(cx: WindowCx): number?
	local pane = cx.session:focused()
	if pane and review_kind(cx, pane) then
		return pane
	end
	return nil
end

tern.command({
	id = "pin-agent",
	title = "Review: pin agent...",
	icon = "terminal",
	available = function(cx)
		return focused_review(cx) ~= nil
	end,
	run = function(cx)
		local pane = focused_review(cx)
		if not pane then
			return
		end
		send(cx, { op = "pin_info", pane = pane }):next(function(answer, err, cx2)
			if not cx2 then
				return
			end
			if err or not answer or answer.error then
				cx2:toast("error", "Cannot read agent pin", err or (answer and answer.error))
				return
			end
			prompt_pin(cx2, pane, answer.rv, answer.cur or "")
		end)
	end,
})

tern.command({
	id = "close",
	title = "Review: close",
	icon = "check",
	available = function(cx)
		return focused_review(cx) ~= nil
	end,
	run = function(cx)
		local pane = focused_review(cx)
		if not pane then
			return
		end
		cx:pick({
			items = {
				{ id = "approved", label = "Approve and close" },
				{ id = "closed", label = "Close without approving" },
			},
		} :: any):next(function(item, _, cx2)
			if item and cx2 then
				send(cx2, { op = "close", pane = pane, state = (item :: any).id }):next(function(answer, err, cx3)
					if cx3 and (err or (answer and answer.error)) then
						cx3:toast("error", "Close failed", err or answer.error)
					end
				end)
			end
		end)
	end,
})

tern.command({
	id = "copy-ref",
	title = "Review: copy thread reference",
	icon = "copy",
	available = function(cx)
		return focused_review(cx) ~= nil
	end,
	run = function(cx)
		local pane = focused_review(cx)
		if not pane then
			return
		end
		send(cx, { op = "ref", pane = pane }):next(function(answer, _, cx2)
			if cx2 and answer and answer.ref then
				cx2:copy(answer.ref)
				cx2:toast("success", "Copied " .. answer.ref)
			end
		end)
	end,
})

-- ---------- block-scoped commands (#259) ----------

local function block_cmd(block: string, id: string, title: string, keys: { string }, cmd: string, icon: string?)
	tern.command({
		id = id,
		title = title,
		block = block,
		keys = keys,
		icon = icon,
		run = function(cx)
			local pane = cx.session:focused()
			if pane then
				send(cx, { op = "cmd", pane = pane, cmd = cmd })
			end
		end,
	})
end

local SHARED_CMDS: { { id: string, title: string, keys: { string }, cmd: string, icon: string? } } = {
	{ id = "next-thread", title = "Review: next unread or agent thread", keys = { "n" }, cmd = "next_thread" },
	{ id = "prev-thread", title = "Review: previous unread or agent thread", keys = { "shift+n" }, cmd = "prev_thread" },
	{ id = "next-file", title = "Review: next file", keys = { "shift+j" }, cmd = "next_file" },
	{ id = "prev-file", title = "Review: previous file", keys = { "shift+k" }, cmd = "prev_file" },
	{ id = "next-unviewed", title = "Review: next unviewed file", keys = { "u" }, cmd = "next_unviewed" },
	{ id = "toggle-thread", title = "Review: toggle thread", keys = { "x" }, cmd = "toggle_thread" },
	{ id = "toggle-all-threads", title = "Review: collapse or expand all threads", keys = { "shift+x" }, cmd = "toggle_all_threads" },
	{ id = "cycle-filter", title = "Review: cycle thread filter", keys = { "f" }, cmd = "cycle_filter" },
	{ id = "toggle-sidebar", title = "Review: toggle sidebar", keys = { "b" }, cmd = "toggle_sidebar" },
	{ id = "help", title = "Review: keyboard shortcuts", keys = { "h", "?" }, cmd = "help", icon = "help" },
	{ id = "copy-thread-ref", title = "Review: copy selected thread reference", keys = { "y" }, cmd = "copy_ref", icon = "copy" },
	{ id = "open-editor", title = "Review: open in editor", keys = { "o" }, cmd = "open_editor", icon = "open" },
	{ id = "comment-selection", title = "Review: comment on selection", keys = { "c" }, cmd = "comment", icon = "message" },
	{ id = "comment-file", title = "Review: comment on file", keys = { "shift+c" }, cmd = "file_comment", icon = "message" },
	{ id = "delete-draft", title = "Review: delete selected draft", keys = { "d" }, cmd = "delete_draft" },
	{ id = "cycle-severity", title = "Review: cycle thread severity", keys = { "t" }, cmd = "cycle_severity" },
	{ id = "resolve-thread", title = "Review: resolve thread", keys = { "r" }, cmd = "resolve", icon = "check" },
	{ id = "reopen-thread", title = "Review: reopen thread", keys = { "shift+r" }, cmd = "reopen" },
	{ id = "ask-thread", title = "Review: ask agent about thread", keys = { "a" }, cmd = "ask_thread", icon = "send" },
	{ id = "send-round", title = "Review: send round to agent", keys = { "s" }, cmd = "send_round", icon = "send" },
	{ id = "mark-viewed", title = "Review: mark file viewed", keys = { "v" }, cmd = "mark_viewed", icon = "check" },
	{ id = "mark-all-viewed", title = "Review: mark all files viewed", keys = { "shift+v" }, cmd = "mark_all_viewed", icon = "check" },
}

for _, def in SHARED_CMDS do
	block_cmd(GIT_KIND, "git-" .. def.id, def.title, def.keys, def.cmd, def.icon)
	block_cmd(DOC_KIND, "doc-" .. def.id, def.title, def.keys, def.cmd, def.icon)
end

local STOP_TRIES = 6
local STOP_EVERY_MS = 1500

-- One try at stopping the turn in `pane`. `cx.agents:interrupt` is omp's Stop
-- while omp shows its composer, and Ctrl-C otherwise. `held`: Tern held the
-- prompt, so the agent may still be starting, where Ctrl-C quits it; then only
-- omp's Stop is sent. That Stop acts on the session omp shows, so over a
-- subagent this try only goes back to main.
local function try_stop(cx: WindowCx, pane: number, held: boolean)
	local left, composer = back_to_main(cx, pane)
	if not left and (composer or not held) then
		cx.agents:interrupt(pane)
	end
end

-- Tern holds a prompt until its agent can take it, so the first interrupt may
-- come before the round's turn: repeat until the agent rests.
local function keep_stopping(cx: WindowCx, rv: string, r: Round, tries: number)
	if rounds[rv] ~= r then
		return
	end
	local a = busy_agent(cx, r.pane)
	if not a then
		end_rounds(cx, r.pane, "interrupted")
	elseif tries == 0 then
		r.stopping = false
		send(cx, { op = "round", rv = rv, what = "working" })
		cx:toast("error", "The agent did not stop", "Stop it in pane " .. tostring(r.pane))
	else
		try_stop(cx, a.pane, r.queued)
		tern.timer(STOP_EVERY_MS, function(cx2)
			if cx2 then
				keep_stopping(cx2, rv, r, tries - 1)
			end
		end)
	end
end

-- Stops only the agent this review's open round went to.
local function stop_agent(cx: WindowCx)
	local pane = cx.session:focused()
	if not pane then
		return
	end
	send(cx, { op = "rv", pane = pane }):next(function(answer, err, cx2)
		if not cx2 then
			return
		end
		local rv = answer and answer.rv
		local r = if err or type(rv) ~= "string" then nil else rounds[rv]
		if not r or not busy_agent(cx2, r.pane) then
			cx2:toast("info", "No agent is working on this review")
		elseif r.behind then
			-- This would stop the other work, which the round waits behind.
			cx2:toast("info", "Not stopped: the agent was busy with other work", "Stop it in pane " .. tostring(r.pane))
		elseif not r.stopping then
			r.stopping = true
			send(cx2, { op = "round", rv = rv, what = "stopping" })
			keep_stopping(cx2, rv, r, STOP_TRIES)
		end
	end)
end

for _, def in { { id = "git-stop-agent", block = GIT_KIND }, { id = "doc-stop-agent", block = DOC_KIND } } do
	tern.command({
		id = def.id,
		title = "Review: stop agent",
		block = def.block,
		keys = { "shift+s" },
		icon = "x",
		run = stop_agent,
	})
end

local GIT_ONLY_CMDS: { { id: string, title: string, keys: { string }, cmd: string } } = {
	{ id = "git-next-change", title = "Review: next change", keys = { "f7", "alt+down" }, cmd = "next_change" },
	{ id = "git-prev-change", title = "Review: previous change", keys = { "shift+f7", "alt+up" }, cmd = "prev_change" },
	{ id = "git-prev-commit", title = "Review: previous commit", keys = { "[" }, cmd = "prev_commit" },
	{ id = "git-next-commit", title = "Review: next commit", keys = { "]" }, cmd = "next_commit" },
	{ id = "git-toggle-full-file", title = "Review: toggle full file context", keys = { "w" }, cmd = "toggle_full_file" },
	{ id = "git-toggle-layout", title = "Review: toggle one file / all files", keys = { "m" }, cmd = "toggle_layout" },
	{ id = "git-fold-files", title = "Review: fold or expand all files", keys = { "z" }, cmd = "fold_files" },
}

for _, def in GIT_ONLY_CMDS do
	block_cmd(GIT_KIND, def.id, def.title, def.keys, def.cmd, nil)
end

-- ---------- in-review LSP queries (#264) ----------

local function open_location(cx: WindowCx, loc: LspLocation)
	local ok = pcall(function()
		cx.docs:open(loc.path, { how = "beside", line = loc.line })
	end)
	if not ok then
		cx:open(loc.path, "beside")
	end
end

local function pick_locations(cx: WindowCx, placeholder: string, locs: { LspLocation })
	if #locs == 0 then
		cx:toast("info", "No locations found")
		return
	end
	if #locs == 1 then
		open_location(cx, locs[1])
		return
	end
	local items = {}
	for i, loc in locs do
		local name = string.match(loc.path, "[^/]+$") or loc.path
		table.insert(items, {
			id = tostring(i),
			label = string.format("%s:%d", name, loc.line),
			detail = loc.path,
		})
	end
	cx:pick({ items = items, placeholder = placeholder } :: any):next(function(item, _, cx2)
		if item and cx2 then
			local idx = tonumber((item :: any).id)
			if idx and locs[idx] then
				open_location(cx2, locs[idx])
			end
		end
	end)
end

local function with_cursor_symbol(cx: WindowCx, fn: (cx: WindowCx, pane: number, path: string, line: number, col: number, sym: string) -> ())
	local pane = cx.session:focused()
	if not pane then
		return
	end
	local sel = cx.session:selection(pane)
	local sel_text = if sel and type(sel.text) == "string" then sel.text else nil
	send(cx, { op = "cursor_place", pane = pane }):next(function(place, err, cx2)
		if not cx2 then
			return
		end
		if err or not place or place.error or type(place.path) ~= "string" then
			cx2:toast("info", "Move cursor to a diff line first")
			return
		end
		local col, sym = model.symbol_col(tostring(place.text or ""), sel_text)
		fn(cx2, pane, place.path, tonumber(place.line) or 1, col, sym)
	end)
end

tern.command({
	id = "git-lsp-definition",
	title = "Review: go to definition (LSP)",
	block = GIT_KIND,
	keys = { "f12" },
	icon = "open",
	run = function(cx)
		with_cursor_symbol(cx, function(cx2, _pane, path, line, col, _sym)
			local ok, aw = pcall(function()
				return cx2.lsp:definition(path, line, col)
			end)
			if not ok then
				cx2:toast("error", "LSP unavailable", tostring(aw))
				return
			end
			aw:next(function(locs, err, cx3)
				if not cx3 then
					return
				end
				if err then
					cx3:toast("error", "LSP definition failed", tostring(err))
				elseif locs then
					pick_locations(cx3, "Go to definition", locs)
				end
			end)
		end)
	end,
})

tern.command({
	id = "git-lsp-references",
	title = "Review: find references (LSP)",
	block = GIT_KIND,
	keys = { "shift+f12" },
	icon = "list",
	run = function(cx)
		with_cursor_symbol(cx, function(cx2, _pane, path, line, col, _sym)
			local ok, aw = pcall(function()
				return cx2.lsp:references(path, line, col, true)
			end)
			if not ok then
				cx2:toast("error", "LSP unavailable", tostring(aw))
				return
			end
			aw:next(function(locs, err, cx3)
				if not cx3 then
					return
				end
				if err then
					cx3:toast("error", "LSP references failed", tostring(err))
				elseif locs then
					pick_locations(cx3, string.format("References (%d)", #locs), locs)
				end
			end)
		end)
	end,
})

tern.command({
	id = "git-lsp-hover",
	title = "Review: show hover (LSP)",
	block = GIT_KIND,
	keys = { "i" },
	icon = "help",
	run = function(cx)
		with_cursor_symbol(cx, function(cx2, pane, path, line, col, sym)
			local ok, aw = pcall(function()
				return cx2.lsp:hover(path, line, col)
			end)
			if not ok then
				cx2:toast("error", "LSP unavailable", tostring(aw))
				return
			end
			aw:next(function(hover, err, cx3)
				if not cx3 then
					return
				end
				if err then
					cx3:toast("error", "LSP hover failed", tostring(err))
				elseif not hover or hover.contents == "" then
					cx3:toast("info", "No hover info")
				else
					local title = if sym ~= "" then "LSP · " .. sym else "LSP hover"
					send(cx3, { op = "lsp_hover", pane = pane, title = title, contents = hover.contents, kind = hover.kind })
				end
			end)
		end)
	end,
})

-- ⌘P in a review block picks among the review's files.
tern.override("open_file", function(cx)
	local pane = focused_review(cx)
	if not pane then
		return false
	end
	send(cx, { op = "files", pane = pane }):next(function(answer, _, cx2)
		if not cx2 or not answer or not answer.files then
			return
		end
		local items = {}
		for _, f in answer.files do
			table.insert(items, { id = f.path, label = f.label, detail = f.detail })
		end
		cx2:pick({ items = items, placeholder = "Review files" } :: any):next(function(item, _, cx3)
			if item and cx3 then
				send(cx3, { op = "goto_file", pane = pane, file = (item :: any).id })
			end
		end)
	end)
	return true
end)
