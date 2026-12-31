--!strict
-- Pure projection of trv anchors into the diff Tern is showing.
local M = {}

function M.same(a: any, b: any): boolean
	return a.kind == b.kind and a.side == b.side and a.commit == b.commit
		and a.tip == b.tip and a.base == b.base and a.oldest == b.oldest and a.newest == b.newest
end

function M.matches(review: any, repo: string, source: any): boolean
	if review.kind ~= "git" or review.root ~= repo or review.orphaned or review.state ~= "active" then
		return false
	end
	if source.kind == "branch" then
		return source.tip == review.head and (source.base == nil or source.base == review.base)
	end
	return source.kind == "commit" or (source.kind == "worktree" and source.side == "unstaged")
end

-- Branch names in a GitReview do not pin commits. Refuse ambiguous local
-- and remote names rather than guessing which target the diff resolved.
function M.refs(branches: { any }, source: any): (string?, string?)
	local tip, base = nil, nil
	for _, branch in branches do
		if branch.name == source.tip then
			if tip then
				return nil, nil
			end
			tip = branch.target
		elseif source.base and branch.name == source.base then
			if base then
				return nil, nil
			end
			base = branch.target
		end
	end
	if source.base and not base then
		return nil, nil
	end
	return tip, base
end

-- trv stores combined and working lines with the same nil sha. Only place
-- one if the *entire* quote is still at those coordinates in this diff.
local function verified(file: any, a: any): boolean
	if not file or type(a.quote) ~= "string" then
		return false
	end
	local nextLine, pos = a.line_start, 1
	for _, hunk in file.hunks do
		for _, row in hunk.lines do
			if row[a.side] == nextLine then
				if string.sub(a.quote, pos, pos + #row.text - 1) ~= row.text then
					return false
				end
				pos += #row.text
				if nextLine == a.line_end then
					return pos == #a.quote + 1
				end
				if string.byte(a.quote, pos) ~= 10 then
					return false
				end
				pos += 1
				nextLine += 1
			end
		end
	end
	return false
end

local function clipped(s: string): string
	if #s <= 2048 then
		return s
	end
	local last = 2046
	while (string.byte(s, last) :: number) >= 128 and (string.byte(s, last) :: number) < 192 do
		last -= 1
	end
	return string.sub(s, 1, last - 1) .. "…"
end

local SEVERITY_RANK: { [string]: number } = { info = 1, warning = 2, error = 3 }

-- Tern compares a note's quote with the diff line's display text: one
-- trailing CR dropped, decoded, and tabs expanded to 4-column stops where
-- columns count characters (`stencil_git::diff::texts`/`expand_tabs`). trv
-- stores the raw diff line, so normalize the last line the same way.
local function expand_tabs(line: string): string
	if not string.find(line, "\t", 1, true) then
		return line
	end
	local out = {}
	local column = 0
	local i = 1
	while i <= #line do
		local byte = string.byte(line, i) :: number
		if byte == 9 then
			local pad = 4 - column % 4
			table.insert(out, string.rep(" ", pad))
			column += pad
			i += 1
		else
			local width = 1
			if byte >= 0xF0 and byte <= 0xF4 then
				width = 4
			elseif byte >= 0xE0 and byte <= 0xEF then
				width = 3
			elseif byte >= 0xC2 and byte <= 0xDF then
				width = 2
			end
			table.insert(out, string.sub(line, i, i + width - 1))
			column += 1
			i += width
		end
	end
	return table.concat(out)
end

local function quote_line(quote: any): string?
	if type(quote) ~= "string" then
		return nil
	end
	local line = string.match(quote, "[^\n]*$")
	if line == nil then
		return nil
	end
	if string.sub(line, -1) == "\r" then
		line = string.sub(line, 1, -2)
	end
	if string.find(line, "\r", 1, true) then
		return nil
	end
	if line == "" then
		return nil
	end
	line = expand_tabs(line)
	if #line > 4096 then
		return nil
	end
	return line
end

function M.empty(): any
	return { notes = {}, files = {}, paths = 0, overflow = false, reviews = {} }
end

function M.add(result: any, data: any, source: any, blocked: { [string]: boolean }, tip: string?)
	local rv = data.review.id
	result.reviews[rv] = { pointer = data.review.pointer, cursor = data.cursor }
	if source.kind == "branch" then
		-- `show --refresh` lists merge-base..head oldest first. Never use
		-- lines from a different tip, even if the branch name still matches.
		local last = data.commits[#data.commits]
		if not last or last.sha ~= tip then
			return
		end
	end
	local files: { [string]: any } = {}
	if source.kind ~= "commit" then
		for _, f in (data.working_diff or data.combined_diff or {}) do
			files[f.path] = f
		end
	end
	for _, thread in data.threads do
		local a = thread.anchor
		if a.kind ~= "lines" or not a.line_start or not a.line_end then
			continue
		end
		local quote = quote_line(a.quote)
		if source.kind == "commit" then
			if a.sha ~= source.commit then
				continue
			end
		else
			if type(a.sha) == "string" or (a.side == "old" and (blocked[a.path]
				or (source.kind == "branch" and not source.base))) then
				continue
			end
			local ok = verified(files[a.path], a)
			if thread.outdated then
				-- Tern shows Outdated when the note carries the old quote but
				-- the line no longer has it. A stale flag with a matching quote
				-- is not a real outdated note.
				if ok or files[a.path] == nil or quote == nil then
					continue
				end
			elseif not ok then
				continue
			end
		end
		if thread.outdated and quote == nil then
			continue
		end
		local tone = if thread.severity == "blocking" then "error" elseif thread.severity == "question" then "warning" else "info"
		local file = result.files[a.path]
		if file then
			file.badge = tostring((tonumber(file.badge) :: number) + 1)
			if (SEVERITY_RANK[tone] :: number) > (SEVERITY_RANK[file.tone] :: number) then
				file.tone = tone
			end
		elseif result.paths < 512 then
			result.files[a.path] = { badge = "1", tone = tone }
			result.paths += 1
		else
			result.overflow = true
		end
		if #result.notes == 256 then
			result.overflow = true
			continue
		end
		local last = thread.messages[#thread.messages]
		local id = rv .. ":" .. thread.id
		table.insert(result.notes, {
			id = id, path = a.path, side = a.side, from = a.line_start, to = a.line_end,
			title = id .. " · " .. thread.status .. " · " .. thread.severity .. " · " .. last.author,
			text = clipped(last.body),
			tone = tone,
			quote = quote,
		})
	end
end

return M
