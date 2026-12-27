--!strict
-- Host half of Comment in tern-review: match a native Git review's picked
-- lines to one active trv review, validate the target quote, and open the
-- composer without writing until Enter.

local trv = require("./trv")
local model = require("./model")
local shared = require("./shared")

local M = {}

local CHANGED_DIFF = "This diff changed; refresh it and pick the line again."

function M.same_sha(a: any, b: any): boolean
	if type(a) ~= "string" or type(b) ~= "string" or a == "" or b == "" then
		return false
	end
	return a == b or string.sub(a, 1, #b) == b or string.sub(b, 1, #a) == a
end

local function find_file(files: any, path: string, side: string): any
	if side == "old" then
		for _, f in files or {} do
			if type(f.old_path) == "string" and f.old_path == path then
				return f
			end
		end
	end
	for _, f in files or {} do
		if f.path == path then
			return f
		end
	end
	return nil
end

function M.span_from_files(files: any, path: string, side: string, from: number, to: number, rv: string): (string?, string?, string?)
	local fd = find_file(files, path, side)
	if not fd then
		return nil, nil, string.format("%s does not have this file in that diff.", rv)
	end
	local wanted: { [number]: string } = {}
	for _, h in fd.hunks or {} do
		for _, line in h.lines or {} do
			local n = if side == "old" then line.old else line.new
			if type(n) == "number" and n >= from and n <= to then
				wanted[n] = line.text or ""
			end
		end
	end
	local lines: { string } = {}
	for n = from, to do
		local text = wanted[n]
		if text == nil then
			return nil, nil, string.format("Lines %d-%d are not all in %s's diff on the %s side.", from, to, rv, side)
		end
		table.insert(lines, text)
	end
	return fd.path, table.concat(lines, "\n"), nil
end

function M.handle(ev: HostMessage, data: any)
	local function fail(message: string)
		ev:reply({ error = message })
	end
	local source = data and data.source
	local repo = data and data.repo
	local path = data and data.path
	if type(source) ~= "table" or type(repo) ~= "string" or type(path) ~= "string" then
		fail("Cannot comment on this Git diff.")
		return
	end
	if source.kind == "worktree" and source.side ~= "unstaged" then
		fail("Tern's staged diff has no tern-review scope; use All changes.")
		return
	end
	if source.kind ~= "worktree" and source.kind ~= "branch" and source.kind ~= "commit" then
		fail("Tern's range view has no tern-review scope; use a branch or commit review.")
		return
	end
	local side = data.side
	local from = tonumber(data.from)
	local to = tonumber(data.to)
	if (side ~= "old" and side ~= "new") or not from or not to or from < 1 or to < from then
		fail("Select a diff line first.")
		return
	end
	if source.kind == "branch" and side == "old" and source.base == nil then
		fail("This branch diff has no explicit base; old-side lines cannot be anchored.")
		return
	end
	if source.kind == "commit" and (type(source.commit) ~= "string" or source.commit == "") then
		fail("Cannot comment on this Git diff.")
		return
	end

	local function finish(matching: { any })
		if #matching > 1 then
			local ids: { string } = {}
			for i, r in matching do
				if i <= 2 then
					table.insert(ids, r.id)
				end
			end
			local extra = if #matching > 2 then "+" .. tostring(#matching - 2) else ""
			fail("Several active reviews match this diff (" .. table.concat(ids, ", ") .. extra .. "); open one and comment there.")
			return
		end
		if #matching == 0 then
			fail("No active tern-review matches this diff; start a code review first.")
			return
		end
		local review = matching[1]
		local scope = if source.kind == "branch" then "combined" elseif source.kind == "worktree" then "working" else "commits"
		local sha: string? = if source.kind == "commit" then source.commit else nil
		local args = { "review", "show", review.id }
		if scope == "combined" then
			table.insert(args, "--combined")
		elseif scope == "working" then
			table.insert(args, "--working-tree")
		else
			table.insert(args, "--sha")
			table.insert(args, sha :: string)
		end
		table.insert(args, "--file")
		table.insert(args, path)
		table.insert(args, "--full-file")
		trv.run(args, nil, function(out, err)
			if err or not out then
				fail("Cannot read this review's diff.")
				return
			end
			local files: any = nil
			if scope == "combined" then
				files = out.combined_diff
			elseif scope == "working" then
				files = out.working_diff
			else
				for _, c in out.commits or {} do
					if M.same_sha(c.sha, sha) then
						files = c.diff
						break
					end
				end
			end
			if files == nil then
				fail("Cannot read this review's diff.")
				return
			end
			local target_path, quote, problem = M.span_from_files(files, path, side, from, to, review.id)
			if not target_path or not quote then
				fail(problem or "Cannot anchor these lines.")
				return
			end
			local last = string.match(quote, "[^\n]*$") or ""
			if type(data.quote) ~= "string" or data.quote ~= last then
				fail(CHANGED_DIFF)
				return
			end
			if type(data.patch) == "string" and not model.patch_matches(data.patch, side, from, to, quote) then
				fail(CHANGED_DIFF)
				return
			end
			local anchor = {
				scope = scope,
				sha = sha,
				path = target_path,
				side = side,
				from = from,
				to = to,
				quote = quote,
			}
			local panes = shared.panes_of(review.id)
			if #panes > 0 then
				for _, p in panes do
					local e = shared.entry(p)
					if e and type(e.state) == "table" and e.state.compose then
						fail("An unsaved draft is open in " .. review.id .. "; save or cancel it first.")
						return
					end
				end
				local target = panes[1]
				local focused = data.focused
				if type(focused) == "number" then
					for _, p in panes do
						if p == focused then
							target = p
						end
					end
				end
				local e = shared.entry(target)
				if not e or not e.h.comment then
					fail("Cannot open the comment in this review.")
					return
				end
				local problem_text = e.h.comment(e.state, anchor)
				if problem_text then
					fail(problem_text)
				else
					ev:reply({ pane = target, review = review.id })
				end
			else
				shared.set_comment(review.id, anchor)
				ev:reply({ create = true, pointer = review.pointer, review = review.id })
			end
		end)
	end

	local function after_commit(active: { any })
		local matching: { any } = {}
		local i = 0
		local function next_one()
			i += 1
			if i > #active then
				finish(matching)
				return
			end
			local r = active[i]
			trv.run({ "review", "show", r.id, "--sha", source.commit, "--quiet" }, nil, function(_, err)
				if not err then
					table.insert(matching, r)
				end
				next_one()
			end)
		end
		next_one()
	end

	trv.run({ "review", "list" }, nil, function(list, err)
		if err or not list then
			fail("Cannot look up reviews.")
			return
		end
		local active: { any } = {}
		for _, r in list.reviews or {} do
			if r.kind == "git" and r.state == "active" and not r.orphaned and r.root == repo then
				table.insert(active, r)
			end
		end
		if source.kind == "commit" then
			after_commit(active)
			return
		end
		local matching: { any } = {}
		for _, r in active do
			if source.kind == "worktree" then
				table.insert(matching, r)
			elseif source.kind == "branch" and r.head == source.tip and (source.base == nil or r.base == source.base) then
				table.insert(matching, r)
			end
		end
		finish(matching)
	end)
end

return M
