--!strict
-- A native review owns one all-files replacement. Changing the open file,
-- cursor or viewed marks never reloads the threads.
local overlay = require("./overlay")
local M = {}

type State = {
	pane: number, repo: string, source: GitReviewSource, generation: number,
	timer: TimerHandle?, result: any, backoff: number?,
	old: boolean?,
}
local panes: { [number]: State } = {}

local function current(cx: WindowCx, s: State, generation: number): boolean
	if panes[s.pane] ~= s or s.generation ~= generation then
		return false
	end
	local r = cx.git:review(s.pane)
	return r ~= nil and s.repo == r.repo and overlay.same(s.source, r.source)
end

local function drop(cx: WindowCx, s: State)
	panes[s.pane] = nil
	if s.timer then
		s.timer:cancel()
	end
	if s.result then
		cx.hosts:send("local", { op = "native_wait", pane = s.pane })
	end
end

local refresh: (cx: WindowCx, s: State, gitChanged: boolean?) -> ()

local function clear(cx: WindowCx, s: State)
	if s.result then
		cx.git:annotate(s.pane, { repo = s.repo })
		s.result = nil
	end
end

-- A failed transport or Git query may leave us with neither a cursor
-- nor the store path. Retry only those failures, with bounded backoff.
local function retry(s: State, generation: number)
	local delay = math.min((s.backoff or 2500) * 2, 60000)
	s.backoff = delay
	s.timer = tern.timer(delay, function(cx)
		if cx and current(cx, s, generation) then
			refresh(cx, s)
		end
	end)
end

local function watch(cx: WindowCx, s: State, generation: number, result: any)
	if result.stamp then
		-- No review or a failed read: we don't have a usable watch cursor.
		s.timer = tern.timer(1000, function(nextCx)
			if not nextCx or panes[s.pane] ~= s or s.generation ~= generation then
				return
			end
			local ok, content = pcall(tern.fs.read, result.stamp, 128)
			if (if ok then content else "") ~= result.version then
				refresh(nextCx, s)
			else
				watch(nextCx, s, generation, result)
			end
		end)
		return
	end
	cx.hosts:send("local", { op = "native_wait", pane = s.pane, reviews = result.reviews }, { timeout_ms = 75000 })
		:next(function(answer, err, nextCx)
			if not nextCx or panes[s.pane] ~= s or s.generation ~= generation then
				return
			end
			if answer and answer.reason == "renew" then
				watch(nextCx, s, generation, result)
			elseif err then
				retry(s, generation)
			elseif answer and answer.reason == "changed" then
				refresh(nextCx, s)
			end
		end)
end

local function replace(cx: WindowCx, s: State, generation: number, result: any)
	local ok, applied = pcall(function()
		return cx.git:annotate(s.pane, { repo = s.repo, source = s.source, notes = result.notes, files = result.files })
	end)
	if not ok then
		tern.log.warn("tern-review: " .. tostring(applied))
	elseif applied then
		s.result = result
		s.old = result.has_old == true
		if result.overflow then
			cx:toast("info", "Only the first 256 notes and 512 file badges fit", "Open the full review for all threads")
		end
	end
	s.backoff = nil
	watch(cx, s, generation, result)
end

type Blocked = { [string]: boolean }

local function withStatus(cx: WindowCx, s: State, generation: number, done: (WindowCx, Blocked) -> ())
	cx.git:status(s.repo):next(function(status, err, fresh)
		if not fresh or not current(fresh, s, generation) then
			return
		end
		if err or not status then
			retry(s, generation)
			return
		end
		local blocked: Blocked = {}
		for _, group in { status.staged, status.conflicts } do
			for _, file in group do
				blocked[file.path] = true
				if type(file.old_path) == "string" then
					blocked[file.old_path] = true
				end
			end
		end
		done(fresh, blocked)
	end)
end

local function read(cx: WindowCx, s: State, generation: number, blocked: Blocked?, tip: string?, base: string?)
	cx.hosts:send("local", { op = "native", repo = s.repo, source = s.source, blocked = blocked, tip = tip }, { timeout_ms = 60000 })
		:next(function(result, err, nextCx)
			if not nextCx or not current(nextCx, s, generation) then
				return
			end
			if err or not result or result.error then
				tern.log.warn("tern-review: " .. tostring(err or (result and result.error)))
				if result and result.stamp then
					watch(nextCx, s, generation, result)
				else
					retry(s, generation)
				end
				return
			end
			if result.has_old and s.source.kind == "worktree" then
				s.old = true
				if not blocked then
					-- A store-only change added the first old note. Keep the
					-- current annotations until we have checked the index.
					refresh(nextCx, s)
					return
				end
				-- Staging can race the host read. Rebuild badges as well as
				-- notes if a previously visible old path became blocked.
				withStatus(nextCx, s, generation, function(fresh, now)
					for _, note in result.notes do
						if note.side == "old" and now[note.path] then
							refresh(fresh, s)
							return
						end
					end
					replace(fresh, s, generation, result)
				end)
				return
			end
			if not tip or #result.notes == 0 then
				replace(nextCx, s, generation, result)
				return
			end
			-- A ref can move while trv reads the diff. Check both ends again
			-- before publishing, independently of the debounced Git event.
			nextCx.git:branches(s.repo):next(function(branches, failure, fresh)
				if not fresh or not current(fresh, s, generation) then
					return
				end
				local now, from = overlay.refs(branches or {}, s.source)
				if failure or now ~= tip or from ~= base then
					clear(fresh, s)
					retry(s, generation)
					return
				end
				result.tip, result.base = tip, base
				replace(fresh, s, generation, result)
			end)
		end)
end

refresh = function(cx: WindowCx, s: State, gitChanged: boolean?)
	s.generation += 1
	local generation = s.generation
	if s.timer then
		s.timer:cancel()
	end
	-- A store write does not change line numbers. Keep click routing and the
	-- old set until its replacement is accepted. Commits are immutable too.
	if gitChanged then
		cx.hosts:send("local", { op = "native_wait", pane = s.pane })
		if s.source.kind == "worktree" then
			clear(cx, s)
		end
	end
	s.timer = tern.timer(120, function(nextCx)
		if not nextCx or not current(nextCx, s, generation) then
			return
		end
		if s.source.kind == "branch" then
			nextCx.git:branches(s.repo):next(function(branches, err, fresh)
				if not fresh or not current(fresh, s, generation) then
					return
				end
				local tip, base = overlay.refs(branches or {}, s.source)
				if s.result and (err or not tip or s.result.tip ~= tip or s.result.base ~= base) then
					clear(fresh, s)
				end
				if err then
					retry(s, generation)
				elseif tip then
					read(fresh, s, generation, nil, tip, base)
				end
			end)
			return
		elseif s.source.kind ~= "worktree" or s.old == false then
			read(nextCx, s, generation, nil, nil, nil)
			return
		end
		-- trv compares HEAD to disk; the native unstaged old side is the
		-- index. They agree only for paths with nothing staged.
		withStatus(nextCx, s, generation, function(fresh, blocked)
			read(fresh, s, generation, blocked, nil, nil)
		end)
	end)
end

local function shown(ev: { pane: number }, cx: WindowCx)
	local pane = ev.pane
	local r = cx.git:review(pane)
	local old = panes[pane]
	if old then
		if r and r.repo == old.repo and overlay.same(r.source, old.source) then
			return
		end
		drop(cx, old)
	end
	if not r then
		return
	end
	-- Clear even an old branch guard with an implicit (wildcard) base.
	if old then
		cx.git:annotate(pane, { repo = r.repo })
	end
	local source = r.source
	if source.kind == "range" or (source.kind == "worktree" and source.side == "staged") then
		return
	end
	local s: State = { pane = pane, repo = r.repo, source = source, generation = 0, result = nil }
	panes[pane] = s
	refresh(cx, s)
end

function M.start(open: (WindowCx, string, How?, string?, boolean?) -> ())
	tern.on("review_changed", shown)
	tern.on("git_changed", function(ev: GitChangedEvent, cx: WindowCx)
		for _, s in panes do
			if ev.repo == s.repo then
				refresh(cx, s, true)
			end
		end
	end)
	tern.on("window_start", function(cx: WindowCx)
		for _, pane in cx.session:panes() do
			if pane.kind == "git" then
				shown(pane, cx)
			end
		end
	end)
	tern.on("focus", shown)
	tern.on("pane_closed", function(ev: PaneLifecycleEvent, cx: WindowCx)
		local s = panes[ev.pane]
		if s then
			drop(cx, s)
		end
	end)
	tern.on("annotation", function(ev, cx)
		local s = panes[ev.pane]
		if ev.act ~= "click" or not ev.path or not s or not s.result or not current(cx, s, s.generation) then
			return false
		end
		local rv, thread = string.match(ev.id, "^(rv_%d+):(c%d+)$")
		local review = rv and s.result.reviews[rv]
		if not review then
			return false
		end
		-- Native Review changes is a glimpse above the whole tab. A split
		-- beside it would open behind the diff, hiding the selected thread.
		open(cx, review.pointer, "tab", thread, s.source.kind == "worktree")
		return true
	end)
end

return M
