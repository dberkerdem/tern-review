--!strict
-- Host half: the review blocks, the `trv` runner, the watcher manager, and
-- the answers to the window half (asks, selections, highlights, opens).

local trv = require("./lib/trv")
local doc = require("./lib/doc")
local git = require("./lib/git")
local shared = require("./lib/shared")

-- Snapshot of the settings the window half reads (colors, open_markdown).
trv.run({ "config", "list" }, nil, function(out, err)
	if err then
		tern.log.warn("tern-review: trv config list failed: " .. err.error)
		return
	end
	local snap: { [string]: any } = {}
	for _, s in out.settings do
		snap[s.key] = s.value
	end
	tern.kv.set("config", snap)
end)

doc.define()
git.define()

tern.on("message", function(ev, cx)
	local data = ev.data
	local op = data and data.op
	if op == "claim" then
		return shared.claim(data.ask, ev)
	elseif op == "asked" then
		shared.asked(data.ask, data.ok == true, data.agent)
		return true
	elseif op == "round" then
		shared.round_event(data.rv, data.what)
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
		shared.select_thread(data.pane, data.thread)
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
