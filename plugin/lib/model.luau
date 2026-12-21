--!strict
-- Pure logic shared by the host and window halves: reading order, filters,
-- severity cycle, offset conversion and the key table. No `tern` calls, so
-- the unit tests run it under plain `luau`.

local M = {}

export type Anchor = {
	kind: string,
	path: string?,
	quote: string?,
	at: number?,
	block: string?,
	sha: string?,
	side: string?,
	line_start: number?,
	line_end: number?,
}

export type Message = {
	id: string,
	author: string,
	outcome: string?,
	body: string,
	round: number?,
	draft: boolean,
	seen: boolean,
}

export type Thread = {
	id: string,
	author: string,
	severity: string,
	status: string,
	outdated: boolean,
	waiting: boolean,
	unread: number,
	anchor: Anchor,
	suggestion: string?,
	applied_at: string?,
	messages: { Message },
}

export type Filter = "all" | "agent" | "open" | "blocking"

M.FILTERS = { "all", "agent", "open", "blocking" } :: { Filter }

M.FILTER_LABELS = {
	all = "all",
	agent = "agent only",
	open = "open only",
	blocking = "blocking only",
} :: { [string]: string }

M.SEVERITIES = { "question", "nit", "blocking" }

function M.next_severity(s: string): string
	for i, v in M.SEVERITIES do
		if v == s then
			return M.SEVERITIES[i % #M.SEVERITIES + 1]
		end
	end
	return "question"
end

function M.next_filter(f: Filter): Filter
	for i, v in M.FILTERS do
		if v == f then
			return M.FILTERS[i % #M.FILTERS + 1]
		end
	end
	return "all"
end

function M.visible(t: Thread, filter: Filter): boolean
	if filter == "agent" then
		return t.author == "agent"
	elseif filter == "open" then
		return t.status ~= "resolved"
	elseif filter == "blocking" then
		return t.severity == "blocking"
	end
	return true
end

-- Sort key of a thread in reading order: review comments first, then by the
-- position of its file (`positions[path]`, or commit position for code), then
-- file comments before anchored ones, then by offset or line.
local function sort_key(t: Thread, positions: { [string]: number }): { number }
	local a = t.anchor
	if a.kind == "review" then
		return { 0, 0, 0, 0, tonumber(string.sub(t.id, 2)) or 0 }
	end
	local file_pos = if a.path then (positions[(a.sha or "") .. "\0" .. a.path] or positions[a.path] or 1e9) else 1e9
	local kind_rank = if a.kind == "file" then 0 else 1
	local at = a.at or a.line_start or 0
	return { 1, file_pos, kind_rank, at, tonumber(string.sub(t.id, 2)) or 0 }
end

local function less(x: { number }, y: { number }): boolean
	for i = 1, #x do
		if x[i] ~= y[i] then
			return x[i] < y[i]
		end
	end
	return false
end

-- Threads in reading order. `positions` maps a path (or `sha .. "\0" .. path`
-- for code reviews) to its order.
function M.reading_order(threads: { Thread }, positions: { [string]: number }): { Thread }
	-- Decoded JSON tables are protected; copy by hand instead of table.clone.
	local out = {}
	for i, t in threads do
		out[i] = t
	end
	table.sort(out, function(a, b)
		return less(sort_key(a, positions), sort_key(b, positions))
	end)
	return out
end

-- The next thread after `current` (or before, with `dir = -1`) that passes
-- `pred`, wrapping around. `nil` when none does.
function M.step(ordered: { Thread }, current: string?, dir: number, pred: (Thread) -> boolean): Thread?
	local n = #ordered
	if n == 0 then
		return nil
	end
	local start = 0
	for i, t in ordered do
		if t.id == current then
			start = i
			break
		end
	end
	if start == 0 then
		start = if dir > 0 then 0 else n + 1
	end
	for k = 1, n do
		local i = ((start - 1 + dir * k) % n) + 1
		if pred(ordered[i]) then
			return ordered[i]
		end
	end
	return nil
end

-- Position of `id` among the threads passing `pred`: (index, count).
function M.position(ordered: { Thread }, id: string?, pred: (Thread) -> boolean): (number, number)
	local idx, count = 0, 0
	for _, t in ordered do
		if pred(t) then
			count += 1
			if t.id == id then
				idx = count
			end
		end
	end
	return idx, count
end

-- Converts a byte offset into raw file text (as on disk) into an offset into
-- the normalized text: BOM dropped, `\r\n` counted as one byte.
function M.normalize_offset(raw: string, offset: number): number
	local skip = 0
	local start = 1
	if string.sub(raw, 1, 3) == "\239\187\191" then
		skip = 3
		start = 4
	end
	local crs = 0
	local i = start
	while true do
		local j = string.find(raw, "\r\n", i, true)
		if not j or j > offset then
			break
		end
		crs += 1
		i = j + 2
	end
	return math.max(0, offset - skip - crs)
end

local MEDIA = {}
for _, e in { "png", "jpg", "jpeg", "gif", "webp", "avif", "bmp", "ico", "svg", "tif", "tiff", "heic", "pdf", "mp4", "mov", "webm", "mp3", "wav", "ogg", "m4a", "flac", "glb", "gltf", "stl" } do
	MEDIA[e] = true
end

-- Files shown as pictures or players, by extension (same list as `trv`).
function M.is_media(path: string): boolean
	local ext = string.match(path, "%.([^./]+)$")
	return ext ~= nil and MEDIA[string.lower(ext)] == true
end

-- Maps a range inside a block's Markdown (`[from, to)` bytes of the block's
-- text) to a range of the document. `nil` when it falls in text appended to
-- the block (reference or footnote definitions).
function M.block_range(block_from: number, block_to: number, from: number, to: number): (number?, number?)
	local len = block_to - block_from
	if from < 0 or to > len or from >= to then
		return nil, nil
	end
	return block_from + from, block_from + to
end

-- The byte range of the line holding byte `at` in `text`: `[from, to)`
-- without the newline.
function M.line_range(text: string, at: number): (number, number)
	local from = at
	while from > 0 and string.sub(text, from, from) ~= "\n" do
		from -= 1
	end
	local to = at
	while to < #text and string.sub(text, to + 1, to + 1) ~= "\n" do
		to += 1
	end
	return from, to
end

-- Number of UTF-16 code units in a UTF-8 string (field offsets are UTF-16).
function M.utf16_len(s: string): number
	local n = 0
	for _, c in utf8.codes(s) do
		n += if c > 0xFFFF then 2 else 1
	end
	return n
end

-- A reply/comment field edited by keys: insert, delete back, newline.
export type Field = { text: string }

function M.field_key(f: Field, name: string, text: string?, shift: boolean): string?
	if name == "enter" and shift then
		f.text ..= "\n"
		return "edit"
	elseif name == "enter" then
		return "save"
	elseif name == "escape" then
		return if string.find(f.text, "%S") then "save" else "cancel"
	elseif name == "backspace" then
		local last = utf8.offset(f.text, -1)
		if last then
			f.text = string.sub(f.text, 1, last - 1)
		end
		return "edit"
	elseif name == "paste" and text then
		f.text ..= (string.gsub(text, "\r\n", "\n"))
		return "edit"
	elseif text and text ~= "" then
		f.text ..= text
		return "edit"
	end
	return nil
end

export type KeyRow = { keys: string, group: string, doc: string, git: string }

M.KEYS = {
	{ keys = "j / k", group = "Move", doc = "Next / previous thread", git = "Move line cursor down / up" },
	{ keys = "n / N", group = "Move", doc = "Next / previous agent thread", git = "Next / previous agent thread" },
	{ keys = "J / K", group = "Move", doc = "Next / previous file", git = "Next / previous file" },
	{ keys = "[ / ]", group = "Move", doc = "", git = "Previous / next commit" },
	{ keys = "⇧↑ / ⇧↓", group = "Move", doc = "", git = "Extend line selection" },
	{ keys = "c", group = "Threads", doc = "Comment on the selection (or the thread's block)", git = "Comment on selected lines" },
	{ keys = "C", group = "Threads", doc = "Comment on the file", git = "Comment on the file" },
	{ keys = "Enter", group = "Threads", doc = "Reply to the selected thread", git = "Reply to the selected thread" },
	{ keys = "x / X", group = "Threads", doc = "Collapse thread / all", git = "Collapse thread / all" },
	{ keys = "d", group = "Threads", doc = "Delete the selected draft", git = "Delete the selected draft" },
	{ keys = "t", group = "Threads", doc = "Cycle severity", git = "Cycle severity" },
	{ keys = "r / R", group = "Threads", doc = "Resolve / reopen", git = "Resolve / reopen" },
	{ keys = "a", group = "Threads", doc = "Ask the agent about this thread", git = "Ask the agent about this thread" },
	{ keys = "o", group = "Threads", doc = "Open the place in the editor", git = "Open the place in the editor" },
	{ keys = "y", group = "Threads", doc = "Copy thread reference", git = "Copy thread reference" },
	{ keys = "f", group = "Filter", doc = "Filter: all, agent, open, blocking", git = "Filter: all, agent, open, blocking" },
	{ keys = "v / V", group = "Review", doc = "Mark file / all files viewed", git = "Mark file / commit viewed" },
	{ keys = "s", group = "Review", doc = "Send round", git = "Send round" },
	{ keys = "h / ?", group = "Review", doc = "Toggle this help", git = "Toggle this help" },
} :: { KeyRow }

M.KEY_GROUPS = { "Move", "Threads", "Filter", "Review" }

-- Help rows for one block kind, grouped, skipping keys the kind lacks.
function M.help_rows(kind: "doc" | "git"): { { group: string, rows: { { keys: string, doc: string } } } }
	local out = {}
	for _, g in M.KEY_GROUPS do
		local rows = {}
		for _, k in M.KEYS do
			local doc = if kind == "doc" then k.doc else k.git
			if k.group == g and doc ~= "" then
				table.insert(rows, { keys = k.keys, doc = doc })
			end
		end
		table.insert(out, { group = g, rows = rows })
	end
	return out
end

-- Tone of a thread from the color settings snapshot.
function M.tone(t: Thread, colors: { [string]: string }): string
	if t.status == "resolved" then
		return colors.resolved or "success"
	end
	return colors[t.severity] or (if t.severity == "blocking" then "error" elseif t.severity == "nit" then "neutral" else "warning")
end

-- The badge text of a thread's highlight: `c2 · agent · blocking`.
function M.badge(t: Thread): string
	if t.status == "draft" then
		return t.id .. " · draft"
	end
	local who = if t.author == "agent" then "agent" else "you"
	return t.id .. " · " .. who .. " · " .. t.severity
end

-- The one-line summary of a collapsed thread.
function M.summary(t: Thread): string
	local replies = #t.messages - 1
	local parts = { t.id, t.severity, t.status }
	if replies > 0 then
		table.insert(parts, tostring(replies) .. (if replies == 1 then " reply" else " replies"))
	end
	local last = t.messages[#t.messages]
	if last and last.author == "agent" and last.outcome then
		table.insert(parts, "agent: " .. last.outcome)
	end
	return table.concat(parts, " · ")
end

-- Parses `tern-review://<op>?k=v&...` into op and params.
function M.parse_link(url: string): (string?, { [string]: string })
	local op, query = string.match(url, "^tern%-review://([%w%-]+)%??(.*)$")
	local params: { [string]: string } = {}
	if not op then
		return nil, params
	end
	for k, v in string.gmatch(tostring(query or ""), "([^&=]+)=([^&]*)") do
		params[tostring(k)] = tostring(v)
	end
	return op, params
end

return M
