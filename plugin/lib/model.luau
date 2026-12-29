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
	source: string?,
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

export type FileEntry = {
	path: string,
	old_path: string?,
	status: string?,
	additions: number?,
	deletions: number?,
	viewed: boolean,
}

export type TreeFolder = {
	id: string,
	name: string,
	path: string,
	is_dir: boolean,
	file: FileEntry?,
	open_threads: number,
	unread_threads: number,
	blocking_threads: number,
	children: { TreeFolder },
}

export type DiffHunk = { oldStart: number, newStart: number, lines: { string } }
export type DiffChunk =
	{ kind: "diff", hunks: { DiffHunk } }
	| { kind: "threads", side: string, line: number, threads: { Thread } }
	| { kind: "pending", side: string, line: number }

export type WordSegment = { text: string, changed: boolean }
export type SelectionRow = { kind: string, path: string?, text: string? }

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

function M.needs_attention(t: Thread): boolean
	return t.author == "agent" or t.unread > 0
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

local function tree_node(path: string, name: string, file: FileEntry?): TreeFolder
	return {
		id = (if file then "file:" else "dir:") .. path,
		name = name,
		path = path,
		is_dir = file == nil,
		file = file,
		open_threads = 0,
		unread_threads = 0,
		blocking_threads = 0,
		children = {},
	}
end

local function finish_tree(nodes: { TreeFolder })
	for _, node in nodes do
		if node.is_dir then
			finish_tree(node.children)
			for _, child in node.children do
				node.open_threads += child.open_threads
				node.unread_threads += child.unread_threads
				node.blocking_threads += child.blocking_threads
			end
			local only = node.children[1]
			if #node.children == 1 and only.is_dir then
				node.name ..= "/" .. only.name
				node.id, node.path, node.children = only.id, only.path, only.children
			end
		end
	end
	table.sort(nodes, function(a, b)
		if a.is_dir ~= b.is_dir then
			return a.is_dir
		end
		return a.name < b.name
	end)
end

function M.build_file_tree(files: { FileEntry }, threads: { Thread }, filter: Filter): { TreeFolder }
	local roots: { TreeFolder } = {}
	local dirs: { [string]: TreeFolder } = {}
	local leaves: { [string]: TreeFolder } = {}
	for _, f in files do
		local children = roots
		local prefix = ""
		for name in f.path:gmatch("([^/]+)/") do
			local path = prefix .. name
			local dir = dirs[path]
			if not dir then
				local new_dir = tree_node(path, name, nil)
				dirs[path] = new_dir
				table.insert(children, new_dir)
				dir = new_dir
			end
			prefix = path .. "/"
			children = dir.children
		end
		local leaf = tree_node(f.path, f.path:sub(#prefix + 1), f)
		table.insert(children, leaf)
		leaves[f.path] = leaf
		-- Comments on the old side of a rename may still use the old path.
		if f.old_path and not leaves[f.old_path] then
			leaves[f.old_path] = leaf
		end
	end
	for _, t in threads do
		local path = t.anchor.path
		local leaf = if path then leaves[path] else nil
		if leaf and M.visible(t, filter) then
			if t.status == "open" then
				leaf.open_threads += 1
				if t.severity == "blocking" then
					leaf.blocking_threads += 1
				end
			end
			if t.unread > 0 then
				leaf.unread_threads += 1
			end
		end
	end
	finish_tree(roots)
	return roots
end

local function is_utf8_cont(b: number?): boolean
	return b ~= nil and b >= 128 and b <= 191
end

local function slice_segments(line: string, prefix: number, suffix: number): { WordSegment }
	if prefix + suffix >= #line then
		return { { text = line, changed = false } }
	end
	local segs: { WordSegment } = {}
	if prefix > 0 then
		table.insert(segs, { text = string.sub(line, 1, prefix), changed = false })
	end
	table.insert(segs, { text = string.sub(line, prefix + 1, #line - suffix), changed = true })
	if suffix > 0 then
		table.insert(segs, { text = string.sub(line, #line - suffix + 1), changed = false })
	end
	return segs
end

function M.word_diff(old_line: string, new_line: string): ({ WordSegment }, { WordSegment })
	if old_line == new_line or old_line == "" or new_line == "" then
		return { { text = old_line, changed = false } }, { { text = new_line, changed = false } }
	end
	local old_len, new_len = #old_line, #new_line
	local min_len = if old_len < new_len then old_len else new_len

	local prefix = 0
	while prefix < min_len and string.byte(old_line, prefix + 1) == string.byte(new_line, prefix + 1) do
		prefix += 1
	end
	while prefix > 0 and (
		(prefix < old_len and is_utf8_cont(string.byte(old_line, prefix + 1)))
		or (prefix < new_len and is_utf8_cont(string.byte(new_line, prefix + 1)))
	) do
		prefix -= 1
	end

	local max_suffix = min_len - prefix
	local suffix = 0
	while suffix < max_suffix and string.byte(old_line, old_len - suffix) == string.byte(new_line, new_len - suffix) do
		suffix += 1
	end
	while suffix > 0 and (
		is_utf8_cont(string.byte(old_line, old_len - suffix + 1))
		or is_utf8_cont(string.byte(new_line, new_len - suffix + 1))
	) do
		suffix -= 1
	end

	if prefix == 0 and suffix == 0 then
		return { { text = old_line, changed = false } }, { { text = new_line, changed = false } }
	end
	return slice_segments(old_line, prefix, suffix), slice_segments(new_line, prefix, suffix)
end

local MAX_PAIR_RUN = 20

function M.pair_hunk_lines(lines: { any }): { [number]: { WordSegment } }
	local out: { [number]: { WordSegment } } = {}
	local n = #lines
	local i = 1
	while i <= n do
		if lines[i].kind == "del" then
			local del_start = i
			while i <= n and lines[i].kind == "del" do
				i += 1
			end
			local del_len = i - del_start
			local add_start = i
			while i <= n and lines[i].kind == "add" do
				i += 1
			end
			local add_len = i - add_start
			if add_len == del_len and del_len <= MAX_PAIR_RUN then
				for k = 0, del_len - 1 do
					local old_segs, new_segs = M.word_diff(lines[del_start + k].text, lines[add_start + k].text)
					out[del_start + k] = old_segs
					out[add_start + k] = new_segs
				end
			end
		else
			i += 1
		end
	end
	return out
end

function M.file_diff_stats(diff_file: any): (number, number)
	local additions, deletions = 0, 0
	for _, h in diff_file.hunks do
		for _, line in h.lines do
			if line.kind == "add" then
				additions += 1
			elseif line.kind == "del" then
				deletions += 1
			end
		end
	end
	return additions, deletions
end

-- Use the same path/side/line_end index as the unified diff.
function M.chunk_hunks(
	hunks: { any },
	thread_lines: { [string]: { Thread } },
	path: string,
	pending: { side: string, to: number }?
): { DiffChunk }
	local chunks: { DiffChunk } = {}
	local group: { DiffHunk } = {}
	local function flush()
		if #group > 0 then
			table.insert(chunks, { kind = "diff", hunks = group })
			group = {}
		end
	end
	local old_prefix, new_prefix = path .. "\0old\0", path .. "\0new\0"
	local has_threads = next(thread_lines) ~= nil
	for _, h in hunks do
		local old: number, new: number = h.old_start, h.new_start
		local part: { string }? = nil
		for _, line in h.lines do
			local lines = part
			if not lines then
				local new_lines: { string } = {}
				table.insert(group, { oldStart = old, newStart = new, lines = new_lines })
				part, lines = new_lines, new_lines
			end
			local add, del = line.kind == "add", line.kind == "del"
			table.insert(lines :: { string }, (if add then "+" elseif del then "-" else " ") .. line.text)
			local new_threads = if has_threads and not del then thread_lines[new_prefix .. tostring(new)] else nil
			local old_threads = if has_threads and not add then thread_lines[old_prefix .. tostring(old)] else nil
			local compose_here = pending and (
				(not del and pending.side == "new" and pending.to == new)
				or (not add and pending.side == "old" and pending.to == old)
			)
			if compose_here or (new_threads and #new_threads > 0) or (old_threads and #old_threads > 0) then
				flush()
				part = nil
				if new_threads and #new_threads > 0 then
					table.insert(chunks, { kind = "threads", side = "new", line = new, threads = new_threads })
				end
				if old_threads and #old_threads > 0 then
					table.insert(chunks, { kind = "threads", side = "old", line = old, threads = old_threads })
				end
				if compose_here and pending then
					table.insert(chunks, { kind = "pending", side = pending.side, line = pending.to })
				end
			end
			if not add then
				old += 1
			end
			if not del then
				new += 1
			end
		end
	end
	flush()
	return chunks
end

function M.chunk_unified(
	rows: { any },
	start_idx: number,
	end_idx: number,
	lo: number,
	hi: number,
	has_inline: ((any) -> boolean)?
): { any }
	local segments: { any } = {}
	local hunks: { DiffHunk }? = nil
	local part: DiffHunk? = nil
	local old: number?, new: number? = nil, nil
	for i = start_idx, end_idx do
		local r = rows[i]
		if r.kind ~= "line" or (i >= lo and i <= hi) then
			local kind = if r.kind == "hunk" then "hunk" elseif r.kind == "line" then "line" else "row"
			table.insert(segments, { kind = kind, row_idx = i })
			hunks = nil
		else
			if not hunks then
				hunks = {}
				table.insert(segments, { kind = "diff", hunks = hunks })
				part = nil
			end
			if not part or (r.old and old and r.old ~= old) or (r.new and new and r.new ~= new) then
				local hunk: DiffHunk = { oldStart = 1, newStart = 1, lines = {} }
				table.insert(hunks :: { DiffHunk }, hunk)
				part = hunk
				old, new = nil, nil
			end
			local current = part :: DiffHunk
			if r.old then
				if not old then
					current.oldStart = r.old
				end
				old = r.old + 1
			end
			if r.new then
				if not new then
					current.newStart = r.new
				end
				new = r.new + 1
			end
			local prefix = if r.lk == "add" then "+" elseif r.lk == "del" then "-" else " "
			table.insert(current.lines, prefix .. r.text)
		end
		if r.kind == "line" and has_inline and has_inline(r) then
			table.insert(segments, { kind = "row", row_idx = i })
			hunks = nil
		end
	end
	return segments
end

function M.thread_matches_scope(t: Thread, scope: string, sha: string?): boolean
	local a = t.anchor
	if scope == "combined" then
		return a.sha == nil
	elseif scope == "commits" then
		return if a.sha then a.sha == sha else a.kind == "file"
	end
	return false
end

function M.count_other_scope_threads(threads: { Thread }, scope: string, sha: string?): number
	local count = 0
	for _, t in threads do
		if not M.thread_matches_scope(t, scope, sha) then
			if (scope == "combined" and t.anchor.sha ~= nil)
				or (scope == "commits" and t.anchor.sha == nil)
			then
				count += 1
			end
		end
	end
	return count
end

function M.short_location(a: Anchor): string
	if a.kind == "review" then
		return "review"
	end
	local path = a.path or ""
	local base = string.match(path, "([^/]+)$") or path
	local first, last = a.line_start, a.line_end
	if a.kind == "lines" and first then
		return base .. ":" .. first .. (if last and last > first then "–" .. last else "")
	elseif a.kind == "file" then
		return base .. " (file)"
	end
	return base
end

function M.comment_anchor_label(path: string, side: string, from: number, to: number): string
	local range = if from == to then "line " .. tostring(from) else string.format("lines %d-%d", from, to)
	return string.format("%s, %s, %s", path, side, range)
end

function M.format_anchor(a: Anchor): string
	local first = a.line_start
	if a.kind == "lines" and first then
		local last = a.line_end or first
		local label = if first == last then "line " .. first else string.format("lines %d–%d", first, last)
		return label .. (if a.side then " (" .. a.side .. ")" else "")
	elseif a.kind == "file" then
		return "whole file"
	elseif a.kind == "review" then
		return "review"
	elseif a.quote then
		local preview = a.quote:gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
		local cutoff = utf8.offset(preview, 61)
		return if cutoff and cutoff <= #preview then preview:sub(1, cutoff - 1) .. "…" else preview
	end
	return "selected text"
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

local function strip_gutter(line: string): (string, string?)
	local stripped = line:match("^%s*%d+%s+[+%- ]%s*(%S.*)$") or line:match("^%s*[+%-]%s+(%S.*)$")
	return line, stripped
end

local function matches_line(text: string, query: string, edge: boolean): boolean
	if edge then
		return text:find(query, 1, true) ~= nil
	end
	return text == query or text:match("^%s*(.-)%s*$") == query:match("^%s*(.-)%s*$")
end

function M.match_selected_lines(rows: { SelectionRow }, sel_text: string, preferred_path: string?, near_cursor: number?): (number?, number?)
	local q: { { raw: string, stripped: string? } } = {}
	for line in sel_text:gmatch("[^\r\n]+") do
		if line:find("%S") then
			local raw, stripped = strip_gutter(line)
			table.insert(q, { raw = raw, stripped = stripped })
		end
	end
	if #q == 0 then
		return nil, nil
	end

	local best: number? = nil
	local distance = math.huge
	for i = 1, #rows - #q + 1 do
		local path = rows[i].path
		local d = math.abs(i - (near_cursor or 1))
		if preferred_path and path ~= preferred_path then
			d += #rows
		end
		if d >= distance then
			continue
		end
		for j, query in q do
			local row = rows[i + j - 1]
			local text = row.text
			local edge = j == 1 or j == #q
			if row.kind ~= "line" or row.path ~= path or not text
				or not (matches_line(text, query.raw, edge) or (query.stripped and matches_line(text, query.stripped, edge))) then
				break
			end
			if j == #q then
				best, distance = i, d
			end
		end
	end
	return best, if best then best + #q - 1 else nil
end

function M.change_runs(rows: { { kind: string, lk: string? } }): { number }
	local runs: { number } = {}
	local in_run = false
	for i, row in rows do
		local changed = row.kind == "line" and (row.lk == "add" or row.lk == "del")
		if changed and not in_run then
			table.insert(runs, i)
		end
		in_run = changed
	end
	return runs
end

function M.step_change(runs: { number }, cursor: number, dir: number): number?
	if #runs == 0 then
		return nil
	end
	if dir > 0 then
		for _, start in runs do
			if start > cursor then
				return start
			end
		end
		return runs[1]
	end
	for i = #runs, 1, -1 do
		if runs[i] < cursor then
			return runs[i]
		end
	end
	return runs[#runs]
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

local FILE_NAMES: { [string]: string } = {
	["cargo.toml"] = "mi-rust",
	["cargo.lock"] = "mi-lock",
	["dockerfile"] = "mi-docker",
	["docker-compose.yml"] = "mi-docker",
	["docker-compose.yaml"] = "mi-docker",
	["compose.yml"] = "mi-docker",
	["compose.yaml"] = "mi-docker",
	[".gitignore"] = "mi-git",
	[".gitattributes"] = "mi-git",
	[".gitmodules"] = "mi-git",
	["makefile"] = "mi-makefile",
	["gnumakefile"] = "mi-makefile",
	["cmakelists.txt"] = "mi-cmake",
	["justfile"] = "mi-just",
	["license"] = "mi-license",
	["license.md"] = "mi-license",
	["license.txt"] = "mi-license",
	["readme"] = "mi-readme",
	["readme.md"] = "mi-readme",
	["readme.txt"] = "mi-readme",
	["changelog.md"] = "mi-changelog",
	["package.json"] = "mi-nodejs",
	["package-lock.json"] = "mi-npm",
	["pnpm-lock.yaml"] = "mi-pnpm",
	["yarn.lock"] = "mi-yarn",
	["bun.lock"] = "mi-bun",
	["bun.lockb"] = "mi-bun",
	["tsconfig.json"] = "mi-tsconfig",
	["go.mod"] = "mi-go-mod",
	["go.sum"] = "mi-go-mod",
	[".editorconfig"] = "mi-editorconfig",
}

local FILE_EXTS: { [string]: string } = {
	rs = "mi-rust",
	ts = "mi-typescript",
	mts = "mi-typescript",
	cts = "mi-typescript",
	tsx = "mi-react-ts",
	jsx = "mi-react",
	js = "mi-javascript",
	mjs = "mi-javascript",
	cjs = "mi-javascript",
	py = "mi-python",
	pyi = "mi-python",
	go = "mi-go",
	lua = "mi-lua",
	luau = "mi-luau",
	md = "mi-markdown",
	markdown = "mi-markdown",
	mdx = "mi-mdx",
	json = "mi-json",
	jsonc = "mi-json",
	jsonl = "mi-json",
	toml = "mi-toml",
	yaml = "mi-yaml",
	yml = "mi-yaml",
	css = "mi-css",
	scss = "mi-sass",
	sass = "mi-sass",
	less = "mi-less",
	html = "mi-html",
	htm = "mi-html",
	sh = "mi-console",
	bash = "mi-console",
	zsh = "mi-console",
	fish = "mi-console",
	sql = "mi-database",
	c = "mi-c",
	h = "mi-h",
	cpp = "mi-cpp",
	cc = "mi-cpp",
	cxx = "mi-cpp",
	hpp = "mi-hpp",
	hh = "mi-hpp",
	hxx = "mi-hpp",
	java = "mi-java",
	kt = "mi-kotlin",
	kts = "mi-kotlin",
	scala = "mi-scala",
	cs = "mi-csharp",
	rb = "mi-ruby",
	swift = "mi-swift",
	zig = "mi-zig",
	php = "mi-php",
	pl = "mi-perl",
	pm = "mi-perl",
	vue = "mi-vue",
	svelte = "mi-svelte",
	astro = "mi-astro",
	xml = "mi-xml",
	graphql = "mi-graphql",
	gql = "mi-graphql",
	proto = "mi-proto",
	tf = "mi-terraform",
	tfvars = "mi-terraform",
	nix = "mi-nix",
	lock = "mi-lock",
	diff = "mi-diff",
	patch = "mi-diff",
	log = "mi-log",
	pdf = "mi-pdf",
	svg = "mi-svg",
	png = "mi-image",
	jpg = "mi-image",
	jpeg = "mi-image",
	gif = "mi-image",
	webp = "mi-image",
	avif = "mi-image",
	bmp = "mi-image",
	ico = "mi-image",
	tif = "mi-image",
	tiff = "mi-image",
	heic = "mi-image",
	mp3 = "mi-audio",
	wav = "mi-audio",
	ogg = "mi-audio",
	m4a = "mi-audio",
	flac = "mi-audio",
	mp4 = "mi-video",
	mov = "mi-video",
	webm = "mi-video",
	mkv = "mi-video",
	avi = "mi-video",
}

local FOLDER_ICONS: { [string]: string } = {
	src = "src",
	api = "api",
	core = "core",
	lib = "lib",
	libs = "lib",
	test = "test",
	tests = "test",
	__tests__ = "test",
	spec = "test",
	specs = "test",
	docs = "docs",
	doc = "docs",
	config = "config",
	configs = "config",
	[".config"] = "config",
	scripts = "scripts",
	script = "scripts",
	components = "components",
	component = "components",
	ui = "ui",
	utils = "utils",
	util = "utils",
	client = "client",
	clients = "client",
	server = "server",
	servers = "server",
	assets = "resource",
	resources = "resource",
	resource = "resource",
	public = "public",
	static = "public",
	cmd = "command",
	command = "command",
	commands = "command",
	pkg = "packages",
	pkgs = "packages",
	crates = "packages",
	packages = "packages",
	package = "packages",
	migrations = "migrations",
	migration = "migrations",
	db = "database",
	database = "database",
	databases = "database",
	app = "app",
	apps = "app",
	views = "views",
	view = "views",
	plugin = "plugin",
	plugins = "plugin",
	tools = "tools",
	tool = "tools",
	examples = "examples",
	example = "examples",
	docker = "docker",
	terraform = "terraform",
	[".github"] = "github",
	[".git"] = "git",
	images = "images",
	img = "images",
	styles = "css",
	css = "css",
	hooks = "hook",
	hook = "hook",
	routes = "routes",
	router = "routes",
	middleware = "middleware",
	middlewares = "middleware",
	controller = "controller",
	controllers = "controller",
	shared = "shared",
	common = "shared",
	store = "store",
	stores = "store",
	dist = "dist",
	build = "dist",
	out = "dist",
	target = "target",
	ci = "ci",
	templates = "template",
	template = "template",
}

function M.file_icon(path: string): string
	local base = string.lower(string.match(path, "([^/]+)$") or path)
	local exact = FILE_NAMES[base]
	if exact then
		return exact
	end
	if string.sub(base, 1, 11) == "dockerfile." then
		return "mi-docker"
	end
	if string.sub(base, -5) == ".d.ts" then
		return "mi-typescript-def"
	end
	local ext = string.match(base, "%.([^./]+)$")
	if ext then
		local by_ext = FILE_EXTS[ext]
		if by_ext then
			return by_ext
		end
	end
	return "file-code"
end

function M.folder_icon(name: string, open: boolean): string
	local lower = string.lower(name)
	local slug: string? = FOLDER_ICONS[lower]
	if not slug and string.find(lower, "/", 1, true) then
		local tail = string.match(lower, "([^/]+)$")
		local head = string.match(lower, "^([^/]+)")
		slug = (if tail then FOLDER_ICONS[tail] else nil) or (if head then FOLDER_ICONS[head] else nil)
	end
	if slug then
		return "mi-folder-" .. slug .. (if open then "-open" else "")
	end
	return if open then "folder-open" else "folder"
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
	{ keys = "F7 / ⇧F7", group = "Move", doc = "", git = "Next / previous change (⌥↓/⌥↑)" },
	{ keys = "n / N", group = "Move", doc = "Next / previous agent or unread thread", git = "Next / previous agent or unread thread" },
	{ keys = "J / K", group = "Move", doc = "Next / previous file", git = "Next / previous file" },
	{ keys = "u", group = "Move", doc = "Next unviewed file", git = "Next unviewed file" },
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
	{ keys = "F12", group = "Threads", doc = "", git = "Go to definition (LSP)" },
	{ keys = "⇧F12", group = "Threads", doc = "", git = "Find references (LSP)" },
	{ keys = "i", group = "Threads", doc = "", git = "Show hover info (LSP)" },
	{ keys = "y", group = "Threads", doc = "Copy thread reference", git = "Copy thread reference" },
	{ keys = "f", group = "Filter", doc = "Filter: all, agent, open, blocking", git = "Filter: all, agent, open, blocking" },
	{ keys = "v / V", group = "Review", doc = "Mark file / all files viewed", git = "Mark file / commit viewed" },
	{ keys = "s", group = "Review", doc = "Send round", git = "Send round" },
	{ keys = "S", group = "Review", doc = "Stop the agent working on the round", git = "Stop the agent working on the round" },
	{ keys = "b", group = "Review", doc = "Toggle file sidebar", git = "Toggle file sidebar" },
	{ keys = "w", group = "Review", doc = "", git = "Toggle full file / hunk diff" },
	{ keys = "m", group = "Review", doc = "", git = "Toggle one file / all files" },
	{ keys = "z", group = "Review", doc = "", git = "Fold / expand all files" },
	{ keys = "h / ?", group = "Review", doc = "Toggle this help", git = "Toggle this help" },
} :: { KeyRow }

-- How many of the asked `threads` are still in `waiting` (thread ids).
function M.round_left(threads: { string }, waiting: { string }): number
	local left = 0
	for _, id in threads do
		if table.find(waiting, id) then
			left += 1
		end
	end
	return left
end

local FINISH = {
	done = { status = "done", text = "agent finished" },
	failed = { status = "error", text = "agent failed" },
	exited = { status = "error", text = "agent exited" },
	closed = { status = "error", text = "agent was closed" },
	interrupted = { status = "idle", text = "agent stopped" },
	left = { status = "idle", text = "agent left this window" },
}

-- The end of a round: the block's status, what to say, and whether to offer a
-- retry. `total` and `left` are nil when the threads could not be read.
function M.round_end(finish: string?, total: number?, left: number?): (string, string, boolean)
	if total and total > 0 and left == 0 then
		return "done", if total == 1 then "agent answered the thread" else string.format("agent answered all %d threads", total), false
	end
	local f = FINISH[finish or "done"] or FINISH.done
	if total and total > 0 and left then
		-- An agent that left still works on the round: asking again would double it.
		return f.status, string.format("%s: %d of %d threads answered", f.text, total - left, total), finish ~= "left"
	end
	return f.status, f.text, f.status == "error"
end

export type LiveRound = { pane: number, queued: boolean, covers: boolean?, named: string?, behind: boolean?, stopping: boolean, seq: number }
export type AgentRow = { pane: number, state: string, delivery_error: string? }
export type RoundNotice = { kind: "none" | "event" | "not_delivered", rv: string?, what: string?, detail: string? }

local function newest_round(rounds: { [string]: LiveRound }, pane: number): (string?, LiveRound?)
	local rv: string? = nil
	local best: LiveRound? = nil
	for id, r in rounds do
		if r.pane == pane and not r.stopping and (best == nil or r.seq > best.seq) then
			rv = id
			best = r
		end
	end
	return rv, best
end

-- What an `agent_state` event means for the rounds assigned to its pane.
-- Other panes, stale events and errors already attributed to a failed round
-- do not touch the active rounds.
function M.agent_round_notice(
	rounds: { [string]: LiveRound },
	handled: { [number]: string },
	ev: { pane: number, new: string },
	agents: { any }
): RoundNotice
	if ev.new ~= "waiting_input" and ev.new ~= "working" then
		return { kind = "none" }
	end
	local agent: AgentRow? = nil
	for _, a in agents do
		if a.pane == ev.pane then
			agent = a
			break
		end
	end
	if agent and agent.state ~= ev.new then
		return { kind = "none" }
	end
	local rv, latest = newest_round(rounds, ev.pane)
	if not rv or not latest then
		return { kind = "none" }
	end
	if ev.new == "waiting_input" and agent and type(agent.delivery_error) == "string" and agent.delivery_error ~= "" then
		if handled[ev.pane] == agent.delivery_error then
			return { kind = "none" }
		end
		return { kind = "not_delivered", rv = rv, what = "not_delivered", detail = agent.delivery_error }
	end
	return { kind = "event", rv = rv, what = ev.new }
end

-- What the dock says when Tern could not deliver a round's prompt.
function M.delivery_message(detail: string?): string
	local reason: string? = if type(detail) == "string" then string.match(detail, "^%s*(.-)%s*$") else nil
	if not reason or reason == "" then
		reason = "the agent did not accept the prompt"
	end
	return "Round not delivered: " .. (reason :: string)
end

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

local function patch_maps(patch: string): { old: { [number]: string }, new: { [number]: string } }
	local old: { [number]: string } = {}
	local new: { [number]: string } = {}
	local old_n: number? = nil
	local new_n: number? = nil
	for line in string.gmatch(patch .. "\n", "(.-)\n") do
		local old_start, new_start = string.match(line, "^@@ %-(%d+)[^ ]* %+(%d+)[^ ]* @@")
		if old_start then
			old_n = tonumber(old_start)
			new_n = tonumber(new_start)
		else
			local prefix = string.sub(line, 1, 1)
			local text = string.sub(line, 2)
			if prefix == " " and old_n and new_n then
				old[old_n] = text
				new[new_n] = text
				old_n += 1
				new_n += 1
			elseif prefix == "-" and old_n then
				old[old_n] = text
				old_n += 1
			elseif prefix == "+" and new_n then
				new[new_n] = text
				new_n += 1
			elseif prefix == "\\" then
				-- "No newline at end of file" applies to the previous line.
			else
				old_n = nil
				new_n = nil
			end
		end
	end
	return { old = old, new = new }
end

-- Checks the lines a unified patch exposes within the full endpoint span.
-- Gaps between separated hunks are absent from `cx.git:diff`, so they are
-- unchecked; both endpoints must be present and every present line must match.
function M.patch_matches(patch: string, side: string, from: number, to: number, quote: string): boolean
	local maps = patch_maps(patch)
	local lines: { string } = {}
	for text in string.gmatch(quote .. "\n", "(.-)\n") do
		table.insert(lines, text)
	end
	if #lines ~= to - from + 1 then
		return false
	end
	local map = if side == "old" then maps.old else maps.new
	if map[from] == nil or map[to] == nil then
		return false
	end
	for n = from, to do
		local text = map[n]
		if text ~= nil and text ~= lines[n - from + 1] then
			return false
		end
	end
	return true
end

-- Parses `tern-review://<op>?k=v&...` into op and params.
local LSP_KEYWORDS: { [string]: boolean } = {
	["local"] = true, ["function"] = true, ["fn"] = true, ["pub"] = true, ["let"] = true,
	["const"] = true, ["var"] = true, ["val"] = true, ["return"] = true, ["if"] = true,
	["else"] = true, ["elseif"] = true, ["then"] = true, ["end"] = true, ["for"] = true,
	["while"] = true, ["in"] = true, ["do"] = true, ["import"] = true, ["export"] = true,
	["from"] = true, ["use"] = true, ["mod"] = true, ["def"] = true, ["class"] = true,
	["async"] = true, ["await"] = true, ["type"] = true, ["struct"] = true, ["enum"] = true,
	["impl"] = true, ["trait"] = true, ["match"] = true, ["switch"] = true, ["case"] = true,
	["break"] = true, ["continue"] = true, ["true"] = true, ["false"] = true, ["nil"] = true,
	["null"] = true, ["none"] = true, ["self"] = true, ["this"] = true, ["super"] = true,
	["new"] = true, ["try"] = true, ["catch"] = true, ["finally"] = true, ["throw"] = true,
	["with"] = true, ["as"] = true, ["is"] = true, ["not"] = true, ["and"] = true, ["or"] = true,
	["mut"] = true, ["ref"] = true, ["static"] = true, ["private"] = true, ["public"] = true,
	["protected"] = true, ["readonly"] = true, ["interface"] = true, ["package"] = true,
	["func"] = true, ["go"] = true, ["defer"] = true, ["chan"] = true, ["select"] = true,
	["range"] = true,
}

local function byte_to_scalar_col(s: string, byte_idx: number): number
	if byte_idx <= 1 then
		return 1
	end
	local n = utf8.len(string.sub(s, 1, byte_idx - 1))
	return (n or (byte_idx - 1)) + 1
end

-- 1-based Unicode scalar column and symbol name on `line` for LSP queries.
function M.symbol_col(line: string, selected: string?): (number, string)
	if type(selected) == "string" then
		local trimmed = string.match(selected, "^%s*(.-)%s*$") or ""
		if trimmed ~= "" and not string.find(trimmed, "\n", 1, true) then
			local b = string.find(line, trimmed, 1, true)
			if b then
				return byte_to_scalar_col(line, b), trimmed
			end
		end
	end
	local first_col: number? = nil
	local first_word: string? = nil
	local pos = 1
	while true do
		local s, e, word = string.find(line, "([%a_][%w_]*)", pos)
		if not s or not e or not word then
			break
		end
		local col = byte_to_scalar_col(line, s)
		if not first_col then
			first_col, first_word = col, word
		end
		if not LSP_KEYWORDS[word] then
			return col, word
		end
		pos = e + 1
	end
	return first_col or 1, first_word or ""
end

-- The pane in this window that already shows a review: one the host listed
-- in this session, else the pane this window opened for it. The host can lag
-- behind a new block, and a closed remembered pane must not be focused.
function M.open_pane(panes: { number }?, remembered: number?, exists: (number) -> boolean): number?
	if panes then
		for _, pane in panes do
			if exists(pane) then
				return pane
			end
		end
	end
	if remembered and exists(remembered) then
		return remembered
	end
	return nil
end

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
