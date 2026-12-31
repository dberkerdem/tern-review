--!strict
-- Host-wide state shared by every review block: which blocks are open, the
-- one `trv watch` child, agent asks, pending comments and selections.

local model = require("./model")
local trv = require("./trv")

local M = {}

export type Handlers = {
	-- A watch line for this block's review.
	changed: (state: any, line: any) -> (),
	-- Highlight notes for the window half.
	notes: (state: any) -> { any },
	-- An annotation click asked to select a thread.
	select: (state: any, thread: string, working: boolean?) -> (),
	-- The window's selection for a `c` press. Text can exist without source ranges.
	selection: ((state: any, ranges: any, text: string?) -> ())?,
	-- An ask changed state: `status` is "asked", "failed" or "done".
	ask_update: (state: any, status: string, msg: string?) -> (),
	-- `rv_42#c5` of the selected thread.
	ref: (state: any) -> string?,
	-- Files for ⌘P: `{path, label, detail}`.
	files: (state: any) -> { any },
	goto_file: (state: any, file: string) -> (),
	-- A block-scoped palette/key command dispatched from the window half.
	cmd: ((state: any, name: string) -> ())?,
	-- Current cursor file/line/text for window-side LSP queries.
	cursor_place: ((state: any) -> { path: string, line: number, text: string }?)?,
	-- Displays an LSP hover result inside the block.
	lsp_hover: ((state: any, title: string, contents: string, kind: string) -> ())?,
	-- Opens a new-comment composer for the anchor; returns a problem message or nil.
	comment: ((state: any, anchor: any) -> string?)?,
	-- Reapply document highlights when colors change.
	sync_notes: ((state: any) -> ())?,
}

type Entry = { rv: string?, state: any, h: Handlers }

local blocks: { [number]: Entry } = {}
local pending_selects: { [number]: { thread: string, working: boolean? } } = {}

function M.register(pane: number, state: any, h: Handlers)
	blocks[pane] = { rv = nil, state = state, h = h }
end

function M.entry(pane: number): Entry?
	return blocks[pane]
end

-- Panes showing review `rv`. Panes that closed without `unmount` reaching
-- us yet are dropped here.
function M.panes_of(rv: string): { number }
	local live: { [number]: boolean } = {}
	for _, p in tern.pane.list() do
		live[p.pane] = true
	end
	local out = {}
	for pane, e in blocks do
		if not live[pane] then
			M.unregister(pane)
		elseif e.rv == rv then
			table.insert(out, pane)
		end
	end
	table.sort(out)
	return out
end

-- ---------- settings shared with the window ----------

local config_loading = false
local config_again = false
local config_warned = false
local snapshot: { [string]: any } = {}

local function publish_config(settings: { any })
	-- Most Markdown opens see the same values. Skip the disk write and redraw.
	local changed = false
	for _, s in settings do
		if snapshot[s.key] ~= s.value then
			snapshot[s.key] = s.value
			changed = true
		end
	end
	if not changed then
		return
	end
	tern.kv.set("config", snapshot)
	for _, e in blocks do
		local ok, problem = pcall(function()
			if e.h.sync_notes then
				e.h.sync_notes(e.state)
			end
			e.state.cx:render()
		end)
		if not ok then
			tern.log.warn("tern-review: block update failed: " .. tostring(problem))
		end
	end
end

function M.refresh_config()
	if config_loading then
		config_again = true
		return
	end
	config_loading = true
	trv.run({ "config", "list" }, nil, function(out, err)
		config_loading = false
		if type(out) == "table" and type(out.settings) == "table" and #out.settings > 0 then
			publish_config(out.settings)
			config_warned = false
		elseif not config_warned then
			config_warned = true
			tern.log.warn("tern-review: trv config list failed: " .. (if err then err.error else "invalid output"))
		end
		if config_again then
			config_again = false
			M.refresh_config()
		end
	end)
end

-- ---------- watcher ----------

local watcher: Child? = nil
local counts: { [string]: number } = {}
local cursors: { [string]: number } = {}
-- A window waits for the next write to any review in its native pane.
-- Long polling gives it a fresh window cx without a second watcher.
type Subscription = { reviews: { [string]: any }, event: HostMessage, timer: TimerHandle? }
local waiting: { [number]: Subscription } = {}
local release: (rv: string) -> ()

local function finish(pane: number, reason: string)
	local sub = waiting[pane]
	if not sub then
		return
	end
	waiting[pane] = nil
	if sub.timer then
		sub.timer:cancel()
	end
	for rv in sub.reviews do
		release(rv)
	end
	sub.event:reply({ reason = reason })
end

local function send(line: string)
	if watcher then
		local ok, err = pcall(function()
			(watcher :: Child):write(line .. "\n")
		end)
		if not ok then
			tern.log.warn("tern-review: watch write failed: " .. tostring(err))
		end
	end
end

type Round = {
	thread: string?, -- the only thread asked about; nil: every waiting one
	threads: { string }?, -- what the agent has to answer, once read
	finish: string?, -- how its turn ended
	checking: boolean,
	again: boolean,
}

local rounds: { [string]: Round } = {}
local round_status: { [string]: { status: string, msg: string, ask: string } } = {}

local start_watcher: () -> ()
local check_round: (rv: string) -> ()

local function on_line(line: string)
	local ok, v = pcall(tern.json.decode, line)
	if not ok or type(v) ~= "table" then
		return
	end
	local rv = v.review
	if v.kind == "event" and rv and v.event then
		cursors[rv] = math.max(cursors[rv] or 0, v.event.id)
	end
	if v.kind == "watch-error" then
		tern.log.warn("tern-review: watch error: " .. tostring(v.error))
	end
	if v.kind == "config-changed" then
		M.refresh_config()
		return
	end
	if type(rv) ~= "string" then
		return
	end
	if v.kind ~= "watch-error" then
		for pane, sub in waiting do
			if sub.reviews[rv] then
				finish(pane, "changed")
			end
		end
	end
	check_round(rv)
	for _, e in blocks do
		if e.rv == rv then
			local okh, err = pcall(function()
				e.h.changed(e.state, v)
			end)
			if not okh then
				tern.log.warn("tern-review: block update failed: " .. tostring(err))
			end
		end
	end
end

local function any_watched(): boolean
	for _, n in counts do
		if n > 0 then
			return true
		end
	end
	return false
end

start_watcher = function()
	local me: Child? = nil
	local ok, child = pcall(tern.process.spawn, trv.argv({ "watch" }), {
		stdout = function(line: string)
			-- A retired watcher's late output is ignored.
			if watcher == me then
				on_line(line)
			end
		end,
		exit = function(r: SpawnExit)
			if watcher ~= me then
				return
			end
			watcher = nil
			-- Restart after a crash while blocks still need it.
			if any_watched() then
				tern.log.warn("tern-review: trv watch exited (" .. tostring(r.status) .. "); restarting")
				tern.timer(500, function()
					if watcher == nil and any_watched() then
						start_watcher()
					end
				end)
			end
		end,
	})
	if not ok then
		tern.log.warn("tern-review: cannot start trv watch: " .. tostring(child))
		return
	end
	me = child
	watcher = child
	for rv, n in counts do
		if n > 0 then
			send(string.format("watch %s --since %d", rv, cursors[rv] or 0))
		end
	end
	M.refresh_config()
end

local function retain(rv: string, cursor: number)
	cursors[rv] = math.max(cursors[rv] or 0, cursor)
	counts[rv] = (counts[rv] or 0) + 1
	if watcher == nil then
		start_watcher()
	elseif counts[rv] == 1 then
		send(string.format("watch %s --since %d", rv, cursors[rv]))
	end
end

release = function(rv: string)
	counts[rv] = (counts[rv] or 1) - 1
	if counts[rv] <= 0 then
		counts[rv] = nil
		send("unwatch " .. rv)
	end
	if not any_watched() and watcher then
		local w = watcher :: Child
		watcher = nil
		pcall(function()
			w:close_stdin()
		end)
	end
end

function M.watch(pane: number, rv: string, cursor: number)
	local e = blocks[pane]
	if not e or e.rv == rv then
		return
	end
	M.unwatch(pane)
	e.rv = rv
	local st = round_status[rv]
	if st then
		local s = e.state
		s.waiting_agent = st.status == "working" or st.status == "blocked"
		s.ask = { status = st.ask, msg = st.msg }
		pcall(function()
			s.cx:status(st.status, { msg = st.msg })
		end)
	else
		e.state.waiting_agent = rounds[rv] ~= nil
	end
	local pending = pending_selects[pane]
	if pending then
		pending_selects[pane] = nil
		pcall(e.h.select, e.state, pending.thread, pending.working)
	end
	retain(rv, cursor)
end

function M.unwatch(pane: number)
	local e = blocks[pane]
	if e and e.rv then
		release(e.rv)
		e.rv = nil
	end
end

function M.native_wait(pane: number, reviews: { [string]: any }?, ev: HostMessage): any
	finish(pane, "cancel")
	if not reviews then
		return true
	end
	for rv, review in reviews do
		if (cursors[rv] or 0) > review.cursor then
			return { reason = "changed" }
		end
	end
	for rv, review in reviews do
		retain(rv, review.cursor)
	end
	local sub: Subscription = { reviews = reviews, event = ev }
	waiting[pane] = sub
	-- Expire abandoned windows, including a window VM reloaded on its own.
	sub.timer = tern.timer(60000, function()
		finish(pane, "renew")
	end)
	return nil
end

function M.unregister(pane: number)
	M.unwatch(pane)
	blocks[pane] = nil
	pending_selects[pane] = nil
end

function M.stop_watcher()
	if watcher then
		local w = watcher :: Child
		watcher = nil
		pcall(function()
			w:close_stdin()
		end)
	end
end

function M.watcher_running(): boolean
	return watcher ~= nil
end

-- ---------- rounds an agent is working on ----------

-- Tells every block showing `rv` its agent round status. `ask` is the dock's
-- status; the asking block can close while the round continues.
local function show_round(rv: string, status: string, msg: string, ask: string)
	round_status[rv] = { status = status, msg = msg, ask = ask }
	for _, e in blocks do
		local s = e.state
		if e.rv == rv then
			s.waiting_agent = status == "working" or status == "blocked"
			s.ask = { status = ask, msg = msg }
			pcall(function()
				s.cx:status(status, { msg = msg })
				s.cx:render()
			end)
		end
	end
end

-- Ends `rv`'s round once its threads are answered or its agent's turn ended.
check_round = function(rv: string)
	local r = rounds[rv]
	if not r then
		return
	end
	if r.checking then
		r.again = true
		return
	end
	r.checking = true
	trv.run({ "thread", "list", rv, "--waiting" }, nil, function(out, err)
		r.checking = false
		if rounds[rv] ~= r then
			return
		end
		local waiting: { string }? = nil
		if not err then
			local ids: { string } = {}
			for _, t in out.threads do
				table.insert(ids, t.id)
			end
			waiting = ids
			if not r.threads then
				local only = r.thread
				r.threads = if not only then ids elseif table.find(ids, only) then { only } else {}
			end
		end
		if r.again then
			r.again = false
			check_round(rv)
			return
		end
		local total = if r.threads then #r.threads else nil
		local left = if r.threads and waiting then model.round_left(r.threads, waiting) else nil
		if r.finish or (total and total > 0 and left == 0) then
			rounds[rv] = nil
			local status, msg, retry = model.round_end(r.finish, total, left)
			show_round(rv, status, msg, if retry then "failed" else "done")
		end
	end)
end

-- An agent got `rv`'s waiting threads, or only `thread`. With a round still
-- open the new one covers every waiting thread.
local function begin_round(rv: string, thread: string?)
	rounds[rv] = { thread = if rounds[rv] then nil else thread, checking = false, again = false }
	check_round(rv)
end

-- What the agent working on `rv` does: "waiting_input", "working",
-- "stopping", "not_delivered", or how its turn ended.
function M.round_event(rv: string, what: string, detail: string?)
	local r = rounds[rv]
	if not r then
		return
	end
	if what == "not_delivered" then
		rounds[rv] = nil
		show_round(rv, "error", model.delivery_message(detail), "failed")
	elseif what == "waiting_input" then
		show_round(rv, "blocked", "agent needs your input", "blocked")
	elseif what == "working" then
		show_round(rv, "working", "waiting for the agent", "asked")
	elseif what == "stopping" then
		show_round(rv, "working", "stopping the agent", "asked")
	else
		r.finish = what
		check_round(rv)
	end
end

-- ---------- one-time tokens (asks, selections) ----------

local seq = 0
local function mint(prefix: string): string
	seq += 1
	return string.format("%s%d%04d", prefix, seq, math.floor(M.now()) % 10000)
end

type Ask = {
	pane: number,
	answer: any, -- nil while waiting, a table, or false
	claim: any, -- the window's claim event, while waiting for the answer
	claimed: boolean,
	asked: boolean,
}

local asks: { [string]: Ask } = {}

local function update(a: Ask, status: string, msg: string?)
	local e = blocks[a.pane]
	if e then
		pcall(e.h.ask_update, e.state, status, msg)
	end
end

-- Mints an ask id for block `pane`. Call `answer` once the round is sent.
function M.mint_ask(pane: number): string
	local id = mint("a")
	local a: Ask = { pane = pane, answer = nil, claim = nil, claimed = false, asked = false }
	asks[id] = a
	tern.timer(2000, function()
		if asks[id] == a and not a.claimed then
			asks[id] = nil
			update(a, "failed", "no window took the ask; press a to retry")
		end
	end)
	return id
end

local function after_answer(id: string, a: Ask)
	tern.timer(10000, function()
		if asks[id] == a and not a.asked then
			asks[id] = nil
			update(a, "failed", "not delivered; press a to retry")
		end
	end)
end

-- The send finished: `answer` is what the window builds the prompt from, or
-- `false` when the send failed.
function M.answer(id: string, answer: any)
	local a = asks[id]
	if not a then
		return
	end
	a.answer = answer
	if a.claim then
		local ev = a.claim
		a.claim = nil
		ev:reply(answer)
		if answer == false then
			asks[id] = nil
		else
			after_answer(id, a)
		end
	end
end

-- The window claims an ask from its link. Only the first claim counts.
function M.claim(id: string, ev: any): any
	local a = asks[id]
	if not a or a.claimed then
		return false
	end
	a.claimed = true
	if a.answer ~= nil then
		if a.answer == false then
			asks[id] = nil
		else
			after_answer(id, a)
		end
		return a.answer
	end
	a.claim = ev
	return nil
end

function M.asked(id: string, ok: boolean, round: boolean?)
	local a = asks[id]
	if not a then
		return
	end
	a.asked = true
	asks[id] = nil
	if ok then
		show_round(a.answer.review, "working", "waiting for the agent", "asked")
		begin_round(a.answer.review, if round then nil else a.answer.thread)
	else
		update(a, "failed", "not delivered; press a to retry")
	end
end

-- ---------- selections for `c` ----------

local selections: { [string]: number } = {}

function M.mint_selection(pane: number): string
	local t = mint("s")
	selections[t] = pane
	tern.timer(5000, function()
		selections[t] = nil
	end)
	return t
end

function M.selection(token: string, ranges: any, text: string?)
	local pane = selections[token]
	selections[token] = nil
	local e = pane and blocks[pane]
	if e and e.h.selection then
		e.h.selection(e.state, ranges, text)
	end
end

function M.notes(pane: number): { notes: { any } }
	local e = blocks[pane]
	return { notes = if e then e.h.notes(e.state) else {} }
end

function M.select_thread(pane: number, thread: string, working: boolean?)
	local e = blocks[pane]
	if e and e.rv then
		e.h.select(e.state, thread, working)
	else
		pending_selects[pane] = { thread = thread, working = working }
	end
end

-- ---------- pending comments from a file block (⌃⌥⌘C) ----------

local pending: { [string]: { from: number?, to: number?, at: number } } = {}

function M.set_pending(path: string, from: number?, to: number?)
	pending[path] = { from = from, to = to, at = tern.now() }
end

function M.take_pending(path: string): { from: number?, to: number? }?
	local p = pending[path]
	pending[path] = nil
	if p and tern.now() - p.at < 60000 then
		return { from = p.from, to = p.to }
	end
	return nil
end

-- ---------- pending comments from a native Git view ----------

local pending_comments: { [string]: { anchor: any, at: number } } = {}

function M.now(): number
	return tern.now()
end

function M.set_comment(anchor: any): string
	local token = mint("m")
	pending_comments[token] = { anchor = anchor, at = M.now() }
	return token
end

function M.clear_comment(token: string)
	pending_comments[token] = nil
end

function M.take_comment(token: string): any?
	local p = pending_comments[token]
	pending_comments[token] = nil
	if p and M.now() - p.at < 60000 then
		return p.anchor
	end
	return nil
end

-- ---------- opening a pointer file ----------

-- Answers the window's route: the review's id, kind and every pane showing
-- it on this host. The window focuses one in its own session, or opens one
-- here; the host cannot tell which windows own these panes.
function M.resolve_open(pointer: string, ev: any)
	trv.run({ "review", "show", pointer }, nil, function(out, err)
		if err then
			ev:reply({ error = err.error, kind_error = err.kind })
			return
		end
		local rv = out.review.id
		ev:reply({
			review = rv,
			kind = out.review.kind,
			panes = tern.json.array(M.panes_of(rv)),
		})
	end)
end

return M
