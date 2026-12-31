--!strict
-- Host half: the review blocks, the `trv` runner, the watcher manager, and
-- the answers to the window half (asks, selections, highlights, opens).

local trv = require("./lib/trv")
local doc = require("./lib/doc")
local git = require("./lib/git")
local shared = require("./lib/shared")
local overlay = require("./lib/overlay")
local git_comment = require("./lib/git_comment")

-- Snapshot of the settings the window half reads (colors, open_markdown).
-- It starts at load, refreshes when the watcher starts or config.toml changes,
-- and is re-read when a Markdown route asks whether to open in the review view.
local stamp: string? = nil
local config_warned = false
local config_loading = false
local config_again = false
local config_waiters: { (any) -> () } = {}

local function warn_config(message: string)
	if not config_warned then
		config_warned = true
		tern.log.warn("tern-review: " .. message)
	end
end

local function config_snapshot(out: any): { [string]: any }?
	if type(out) ~= "table" or type(out.settings) ~= "table" or #out.settings == 0 then
		return nil
	end
	local snap: { [string]: any } = {}
	for _, s in out.settings do
		if type(s) ~= "table" or type(s.key) ~= "string" or s.key == "" then
			return nil
		end
		snap[s.key] = s.value
	end
	return snap
end

local function current_config(): any
	local ok, snap = pcall(tern.kv.get, "config")
	return if ok and type(snap) == "table" then snap else {}
end

local function load_config(done: ((any) -> ())?)
	if done then
		table.insert(config_waiters, done)
	end
	if config_loading then
		config_again = true
		return
	end
	config_loading = true
	local function finish()
		config_loading = false
		if config_again then
			config_again = false
			load_config()
			return
		end
		local snap = current_config()
		local waiters = config_waiters
		config_waiters = {}
		for _, cb in waiters do
			local okc, err = pcall(function()
				cb(snap)
			end)
			if not okc then
				tern.log.warn("tern-review: config waiter failed: " .. tostring(err))
			end
		end
	end
	trv.run({ "config", "list" }, nil, function(out, err)
		if err or not out then
			warn_config("trv config list failed: " .. tostring(if err and err.error then err.error else "invalid output"))
			finish()
			return
		end
		local snap = config_snapshot(out)
		if not snap then
			warn_config("trv config list failed: malformed output")
			finish()
			return
		end
		config_warned = false
		local ok_old, old = pcall(tern.kv.get, "config")
		local had_old = ok_old and type(old) == "table"
		if not had_old then
			old = {}
		end
		local old_path = if had_old and type(old["store.path"]) == "string" then old["store.path"] else nil
		local new_path = if type(snap["store.path"]) == "string" then snap["store.path"] else nil
		tern.kv.set("config", snap)
		local path = if type(out.path) == "string" then out.path else nil
		local raw: string? = nil
		if path then
			local ok_read, text = pcall(tern.fs.read, path, 1024 * 1024)
			if ok_read then
				raw = text
			end
		end
		tern.kv.set("config_file", { path = path, raw = raw })
		if had_old and old_path ~= new_path then
			stamp = nil
			shared.restart_watcher()
		end
		shared.rerender_config()
		finish()
	end)
end

shared.set_config_changed(load_config)
load_config()

doc.define()
git.define()

-- Keep Git and JSON work off the window thread. Read each matching review
-- once, not once per file, and send back just the bounded annotation set.
local function native_threads(ev: HostMessage, data: any)
	if not stamp then
		trv.run({ "config", "path" }, nil, function(out, err)
			if err then
				ev:reply({ error = err.error })
				return
			end
			local settings = tern.kv.get("config") or {}
			local path = settings["store.path"]
			if type(path) ~= "string" then
				path = "reviews.db"
			end
			if not string.match(path, "^[/\\]") and not string.match(path, "^%a:[/\\]") then
				path = out.data .. "/" .. path
			end
			stamp = (string.match(path, "^.*[/\\]") or "") .. "reviews.stamp"
			native_threads(ev, data)
		end)
		return
	end
	local ok, before = pcall(tern.fs.read, stamp, 128)
	local function failed(message: string)
		ev:reply({ error = message, stamp = stamp, version = if ok then before else "" })
	end
	trv.run({ "review", "list" }, nil, function(list, err)
		if err or not list then
			failed(if err then err.error else "Invalid review list")
			return
		end
		local result = overlay.empty()
		local index = 0
		local function more()
			while index < #list.reviews do
				index += 1
				local review = list.reviews[index]
				if not overlay.matches(review, data.repo, data.source) then
					continue
				end
				local args = { "review", "show", review.id, "--refresh" }
				if data.source.kind == "worktree" then
					table.insert(args, "--working-tree")
				elseif data.source.kind == "branch" then
					table.insert(args, "--combined")
				end
				trv.run(args, nil, function(out, failure)
					if failure or not out then
						failed(if failure then failure.error else "Invalid review")
						return
					elseif overlay.matches(out.review, data.repo, data.source) then
						overlay.add(result, out, data.source, data.blocked or {}, data.tip)
					end
					more()
				end)
				return
			end
			if not next(result.reviews) then
				result.stamp = stamp
				result.version = if ok then before else ""
			end
			result.notes = tern.json.array(result.notes)
			ev:reply(result)
		end
		more()
	end)
end

tern.on("message", function(ev, cx): any
	local data = ev.data
	local op = data and data.op
	if op == "open_markdown" then
		local path = data.path
		if type(path) ~= "string" then
			ev:reply({ error = "missing path" })
			return nil
		end
		load_config(function(snap)
			if snap["review.open_markdown"] ~= true then
				ev:reply(({ open_markdown = false } :: any))
				return
			end
			trv.run({ "review", "list", "--file", path }, nil, function(out, err)
				if err or not out then
					ev:reply(({ error = if err then err.error else "Invalid review list" } :: any))
					return
				end
				local r = out.reviews[1]
				ev:reply(({
					open_markdown = true,
					pointer = if r then r.pointer else tern.json.null,
				} :: any))
			end)
		end)
		return nil
	end
	if op == "native" then
		native_threads(ev, data)
		return nil
	elseif op == "git_comment" then
		git_comment.handle(ev, data)
		return nil
	elseif op == "comment" then
		local e = shared.entry(data.pane)
		if not e or e.rv ~= data.review or not e.h.comment then
			return { error = "Open this review in this window first." }
		end
		local problem = e.h.comment(e.state, data.anchor)
		return if problem then { error = problem } else { ok = true }
	elseif op == "clear_comment" then
		shared.clear_comment(data.token)
		return nil
	elseif op == "native_wait" then
		return shared.native_wait(data.pane, data.reviews, ev)
	elseif op == "claim" then
		return shared.claim(data.ask, ev)
	elseif op == "asked" then
		shared.asked(data.ask, data.ok == true, data.round == true)
		return true
	elseif op == "round" then
		shared.round_event(data.rv, data.what, if type(data.detail) == "string" then data.detail else nil)
		return true
	elseif op == "rv" then
		local e = shared.entry(data.pane)
		return { rv = (e and e.rv) or tern.json.null }
	elseif op == "selection" then
		shared.selection(data.token, data.ranges, if type(data.text) == "string" then data.text else nil)
		return true
	elseif op == "notes" then
		return shared.notes(data.pane)
	elseif op == "select" then
		shared.select_thread(data.pane, data.thread, data.working)
		return true
	elseif op == "resolve" then
		shared.resolve_open(data.pointer, ev)
		return nil
	elseif op == "pin_info" then
		local e = shared.entry(data.pane)
		local rv = e and e.rv
		if not rv then
			return { error = "not a review block" }
		end
		trv.run({ "review", "show", rv }, nil, function(out, err)
			if err then
				ev:reply({ error = err.error })
				return
			end
			local cur = out.review.agent_command
			ev:reply({ rv = rv, cur = if type(cur) == "string" then cur else "" } :: any)
		end)
		return nil
	elseif op == "pin" then
		local rv = data.rv
		if data.pane then
			local e = shared.entry(data.pane)
			if not e or e.rv ~= rv then
				return { error = "not the active review in this pane" }
			end
		end
		local cmd = tostring(data.command or ""):match("^%s*(.-)%s*$") or ""
		local args = if cmd == "" then { "review", "pin", rv, "--clear" } else { "review", "pin", rv, "--command", cmd }
		trv.run(args, nil, function(_, err)
			ev:reply((if err then { error = err.error } else { ok = true }) :: any)
		end)
		return nil
	elseif op == "ref" or op == "files" or op == "goto_file" or op == "close" then
		local e = shared.entry(data.pane)
		if not e then
			return { error = "not a review block" }
		end
		if op == "ref" then
			return { ref = e.h.ref(e.state) or tern.json.null }
		elseif op == "files" then
			return { files = tern.json.array(e.h.files(e.state)) }
		elseif op == "goto_file" then
			e.h.goto_file(e.state, data.file)
			return true
		end
		if not e.rv then
			return { error = "the review has not loaded" }
		end
		trv.run({ "review", "close", e.rv :: string, "--state", data.state }, nil, function(_, err)
			ev:reply((if err then { error = err.error } else { ok = true }) :: any)
		end)
		return nil
	elseif op == "list" then
		trv.run({ "review", "list" }, nil, function(out, err)
			ev:reply((if err then { error = err.error } else { reviews = tern.json.array(out.reviews) }) :: any)
		end)
		return nil
	elseif op == "start_code" then
		local args = { "review", "create", "--reuse" }
		if type(data.base) == "string" then
			table.insert(args, "--base")
			table.insert(args, data.base)
		end
		trv.run(args, nil, function(out, err)
			if err then
				local needs_base = err.hint ~= nil and string.find(err.hint, "--base", 1, true) ~= nil
				ev:reply({ error = err.error, needs_base = needs_base } :: any)
			else
				ev:reply({ review = out.id, pointer = out.review.pointer } :: any)
			end
		end, data.cwd)
		return nil
	elseif op == "cmd" then
		local e = shared.entry(data.pane)
		if not e or not e.h.cmd then
			return { error = "not a review block" }
		end
		e.h.cmd(e.state, tostring(data.cmd or ""))
		return true
	elseif op == "cursor_place" then
		local e = shared.entry(data.pane)
		if not e or not e.h.cursor_place then
			return { error = "not a review block" }
		end
		local place = e.h.cursor_place(e.state)
		return if place then place else { error = "no line selected" }
	elseif op == "lsp_hover" then
		local e = shared.entry(data.pane)
		if not e or not e.h.lsp_hover then
			return { error = "not a review block" }
		end
		e.h.lsp_hover(e.state, tostring(data.title or "Hover"), tostring(data.contents or ""), tostring(data.kind or "markdown"))
		return true
	elseif op == "pending" then
		shared.set_pending(data.path, data.from, data.to)
		return true
	elseif op == "realpaths" then
		if type(data.paths) ~= "table" then
			return { error = "paths must be a list" }
		end
		local args = { "path" }
		for _, p in data.paths do
			table.insert(args, tostring(p))
		end
		trv.run(args, nil, function(out, err)
			if err or not out or type(out.paths) ~= "table" then
				ev:reply({ error = if err then err.error else "Invalid path list" })
				return
			end
			ev:reply({ paths = out.paths })
		end, nil, 2500)
		return nil
	elseif op == "find_review" then
		trv.run({ "review", "list", "--file", data.path }, nil, function(out, err)
			if err then
				ev:reply({ error = err.error })
				return
			end
			local r = out.reviews[1]
			ev:reply((if r then { review = r.id, pointer = r.pointer, kind = r.kind } else { review = tern.json.null }) :: any)
		end)
		return nil
	end
	return { error = "unknown op" }
end)

tern.on("unload", function(_cx)
	shared.stop_watcher()
end)
