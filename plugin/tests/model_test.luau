--!strict
-- Unit tests of lib/model.luau (pure logic), run with `luau tests/model_test.luau`.

local model = require("../lib/model")

local failures = 0
local function eq(got: any, want: any, what: string)
	if got ~= want then
		failures += 1
		print(string.format("FAIL %s: got %s, want %s", what, tostring(got), tostring(want)))
	end
end

local function t(id: string, author: string, path: string?, at: number?, extra: { [string]: any }?): model.Thread
	local th: any = {
		id = id,
		author = author,
		severity = "question",
		status = "open",
		outdated = false,
		waiting = false,
		unread = 0,
		anchor = { kind = if path == nil then "review" elseif at == nil then "file" else "text", path = path, at = at },
		messages = {},
	}
	for k, v in extra or {} do
		th[k] = v
	end
	return th
end

-- Reading order: review comments, then file order, file comments first, then offset.
do
	local list = {
		t("c4", "agent", "b.md", 5),
		t("c1", "reviewer", "a.md", 40),
		t("c2", "agent", nil, nil),
		t("c3", "reviewer", "a.md", 10),
		t("c5", "agent", "a.md", nil),
	}
	local ord = model.reading_order(list, { ["a.md"] = 1, ["b.md"] = 2 })
	local ids = {}
	for _, x in ord do
		table.insert(ids, x.id)
	end
	eq(table.concat(ids, ","), "c2,c5,c3,c1,c4", "reading order")

	-- Agent jumps skip reviewer threads and threads hidden by the filter, and wrap.
	local agent = function(x: model.Thread)
		return x.author == "agent"
	end
	eq((model.step(ord, "c2", 1, agent) :: any).id, "c5", "next agent")
	eq((model.step(ord, "c5", 1, agent) :: any).id, "c4", "next agent skips reviewer threads")
	eq((model.step(ord, "c4", 1, agent) :: any).id, "c2", "next agent wraps")
	eq((model.step(ord, "c2", -1, agent) :: any).id, "c4", "previous agent wraps")
	eq((model.step(ord, nil, 1, agent) :: any).id, "c2", "first agent from nothing selected")
	local blocking = function(x: model.Thread)
		return model.visible(x, "blocking")
	end
	eq(model.step(ord, nil, 1, blocking), nil, "filter hides all")
	local idx, total = model.position(ord, "c4", agent)
	eq(idx, 3, "agent counter index")
	eq(total, 3, "agent counter total")
end

do
	local runs = model.change_runs({
		{ kind = "file" },
		{ kind = "hunk" },
		{ kind = "line", lk = "del" },
		{ kind = "line", lk = "add" },
		{ kind = "line", lk = "add" },
		{ kind = "line", lk = "context" },
		{ kind = "line", lk = "del" },
		{ kind = "hunk" },
		{ kind = "line", lk = "add" },
	})
	eq(table.concat(runs, ","), "3,7,9", "mixed changes stay together; context and hunk headers split runs")
	eq(#model.change_runs({}), 0, "empty diff has no changes")
	eq(#model.change_runs({ { kind = "line", lk = "context" } }), 0, "context has no changes")
	eq(model.step_change(runs, 3, 1), 7, "next skips the current run start")
	eq(model.step_change(runs, 4, 1), 7, "next from inside a run")
	eq(model.step_change(runs, 7, -1), 3, "previous skips the current run start")
	eq(model.step_change(runs, 5, -1), 3, "previous from inside a run returns to its start")
	eq(model.step_change(runs, 9, 1), 3, "next wraps to first change")
	eq(model.step_change(runs, 3, -1), 9, "previous wraps to last change")
	eq(model.step_change({}, 0, 1), nil, "no next change")
	eq(model.step_change({}, 0, -1), nil, "no previous change")
end

do
	local rows: { model.SelectionRow } = {
		{ kind = "line", path = "a", text = "config.max_retries: 3," },
		{ kind = "hunk", path = "b", text = "config.max_retries" },
		{ kind = "line", path = "b", text = "config.max_retries: 3," },
		{ kind = "line", path = "b", text = "  retry_delay: 5," },
		{ kind = "line", path = "b", text = "  timeout: 15," },
		{ kind = "line", path = "b", text = "config.max_retries: 3," },
	}
	local function selection(text: string, path: string?, cursor: number?, first: number?, last: number?)
		local lo, hi = model.match_selected_lines(rows, text, path, cursor)
		eq(lo, first, "selection start: " .. text)
		eq(hi, last, "selection end: " .. text)
	end
	selection("config.max", nil, 5, 6, 6)
	selection("max_retries", "b", 1, 3, 3)
	selection("\r\nretries: 3,\r\nretry_delay: 5,\r\n  time\r\n", "b", 6, 3, 5)
	selection("14 -   max_retries: 3,", "b", 3, 3, 3)
	selection("+ retry_delay: 5,", nil, nil, 4, 4)
	selection("max_retries\ndelay\ntimeout", nil, nil, nil, nil)
	selection("max_retries\nconfig.max", nil, nil, nil, nil)
	selection("", nil, nil, nil, nil)
	selection("\n  \r\n", nil, nil, nil, nil)
	selection("configXmax", nil, nil, nil, nil)
end

-- Filters.
do
	local resolved = t("c1", "reviewer", "a.md", 1, { status = "resolved" })
	eq(model.visible(resolved, "open"), false, "open filter hides resolved")
	eq(model.visible(resolved, "all"), true, "all shows resolved")
	eq(model.visible(t("c2", "agent", nil, nil, { severity = "blocking" }), "blocking"), true, "blocking filter")
	eq(model.visible(t("c3", "reviewer", nil, nil), "agent"), false, "agent filter")
	eq(model.next_filter("blocking"), "all", "filter cycle wraps")
end

-- Severity cycle.
eq(model.next_severity("question"), "nit", "question -> nit")
eq(model.next_severity("nit"), "blocking", "nit -> blocking")
eq(model.next_severity("blocking"), "question", "blocking -> question")

-- Raw file offsets to normalized offsets (BOM, CRLF).
do
	local raw = "\239\187\191a\r\nfoo\r\nbar"
	-- "foo" starts at raw byte 6 (3 BOM + "a\r\n"); normalized: "a\nfoo" -> 2.
	eq(model.normalize_offset(raw, 6), 2, "BOM and one CRLF before")
	eq(model.normalize_offset(raw, 11), 6, "two CRLFs before")
	eq(model.normalize_offset("plain\ntext", 6), 6, "LF only unchanged")
end

-- Media files by extension, any case; dotted folders do not count.
do
	eq(model.is_media("img/Shot.PNG"), true, "upper-case png is media")
	eq(model.is_media("a.v2/readme"), false, "dot in a folder name is not an extension")
	eq(model.is_media("notes.md"), false, "markdown is text")
end

-- Block ranges and line ranges.
do
	local a, b = model.block_range(100, 120, 3, 8)
	eq(a, 103, "block range start")
	eq(b, 108, "block range end")
	local c = model.block_range(100, 120, 15, 30)
	eq(c, nil, "range into appended definitions is rejected")
	local f, to = model.line_range("one\ntwo\nthree", 5)
	eq(f, 4, "line start")
	eq(to, 7, "line end")
end

-- The reply field.
do
	local field = { text = "" }
	eq(model.field_key(field, "h", "h", false), "edit", "typing")
	model.field_key(field, "i", "i", false)
	model.field_key(field, "enter", nil, true)
	model.field_key(field, "é", "é", false)
	eq(field.text, "hi\né", "text with newline and non-ASCII")
	model.field_key(field, "backspace", nil, false)
	eq(field.text, "hi\n", "backspace removes a whole character")
	eq(model.field_key(field, "enter", nil, false), "save", "enter saves")
	eq(model.field_key({ text = "  " }, "escape", nil, false), "cancel", "escape on blank cancels")
	eq(model.field_key({ text = "x" }, "escape", nil, false), "save", "escape with text saves")
	eq(model.utf16_len("a😀"), 3, "UTF-16 length")
end

-- Key table: the help popup lists every group, and kinds skip keys they lack.
do
	local doc = model.help_rows("doc")
	local git = model.help_rows("git")
	eq(#doc, 4, "four groups")
	local function has(rows: any, keys: string): boolean
		for _, g in rows do
			for _, r in g.rows do
				if r.keys == keys then
					return true
				end
			end
		end
		return false
	end
	eq(has(doc, "[ / ]"), false, "doc has no commit keys")
	eq(has(git, "[ / ]"), true, "git has commit keys")
	eq(has(doc, "b"), true, "doc has sidebar toggle key")
	eq(has(git, "b"), true, "git has sidebar toggle key")
	eq(has(git, "w"), true, "git has full file context key")
	eq(has(git, "F7 / ⇧F7"), true, "git has change navigation keys")
	eq(has(doc, "F7 / ⇧F7"), false, "documents omit change navigation keys")
	eq(has(git, "m"), true, "git has file layout key")
	eq(has(doc, "w"), false, "doc has no full file context key")
	eq(has(doc, "m"), false, "doc has no file layout key")
	eq(has(git, "z"), true, "git has fold all files key")
	eq(has(doc, "z"), false, "doc has no fold all files key")
	eq(has(doc, "u"), true, "doc has next unviewed file key")
	eq(has(git, "u"), true, "git has next unviewed file key")
	eq(has(doc, "h / ?"), true, "help key listed")
end

-- File and folder Material icon mapping.
do
	eq(model.file_icon("src/main.rs"), "mi-rust", ".rs icon")
	eq(model.file_icon("src/app.ts"), "mi-typescript", ".ts icon")
	eq(model.file_icon("src/view.tsx"), "mi-react-ts", ".tsx icon")
	eq(model.file_icon("plugin/lib/model.luau"), "mi-luau", ".luau icon")
	eq(model.file_icon("docs/guide.md"), "mi-markdown", ".md icon")
	eq(model.file_icon("deploy/Dockerfile"), "mi-docker", "Dockerfile icon")
	eq(model.file_icon("Cargo.toml"), "mi-rust", "Cargo.toml icon")
	eq(model.file_icon("Cargo.lock"), "mi-lock", "Cargo.lock icon")
	eq(model.file_icon("assets/logo.png"), "mi-image", "image icon")
	eq(model.file_icon("notes/spec.pdf"), "mi-pdf", "pdf icon")
	eq(model.file_icon("weird/file.unknownext"), "file-code", "unknown extension fallback")

	eq(model.folder_icon("src", false), "mi-folder-src", "src folder closed")
	eq(model.folder_icon("src", true), "mi-folder-src-open", "src folder open")
	eq(model.folder_icon("tests", false), "mi-folder-test", "tests folder closed")
	eq(model.folder_icon("tests", true), "mi-folder-test-open", "tests folder open")
	eq(model.folder_icon("docs/work", false), "mi-folder-docs", "compacted folder falls back to head")
	eq(model.folder_icon("misc", false), "folder", "unknown folder closed fallback")
	eq(model.folder_icon("misc", true), "folder-open", "unknown folder open fallback")
end

-- Smart attention predicate: agent-authored threads and reviewer threads with unread replies.
do
	eq(model.needs_attention(t("c1", "agent", "a.rs", 1, { unread = 0 })), true, "agent thread needs attention")
	eq(model.needs_attention(t("c2", "reviewer", "a.rs", 1, { unread = 2 })), true, "reviewer thread with unread needs attention")
	eq(model.needs_attention(t("c3", "reviewer", "a.rs", 1, { unread = 0 })), false, "reviewer thread without unread does not need attention")
end

-- Links.
do
	local op, p = model.parse_link("tern-review://ask?ask=a12&x=1")
	eq(op, "ask", "link op")
	eq(p.ask, "a12", "link param")
	eq((model.parse_link("https://example.com")), nil, "other links pass")
end

-- Badges.
eq(model.badge(t("c2", "agent", "a.md", 1, { severity = "blocking" })), "c2 · agent · blocking", "badge names thread, author and severity")
eq(model.badge(t("c3", "reviewer", "a.md", 1, { status = "draft" })), "c3 · draft", "draft badge")

do
	local files: { model.FileEntry } = {
		{ path = "z.txt", viewed = false },
		{ path = "src/crates/trv/z.rs", old_path = "old.rs", viewed = true, additions = 3, deletions = 1 },
		{ path = "src/crates/trv/b/a.rs", viewed = false },
		{ path = "src/crates/trv/a.rs", viewed = false },
		{ path = "docs/work/guide.md", viewed = false },
	}
	local threads = {
		t("c1", "agent", "old.rs", nil, { severity = "blocking", unread = 3 }),
		t("c2", "agent", "src/crates/trv/b/a.rs", 10),
		t("c3", "reviewer", "src/crates/trv/a.rs", nil),
		t("c4", "agent", "src/crates/trv/a.rs", nil, { status = "resolved", severity = "blocking", unread = 1 }),
		t("c5", "reviewer", "src/crates/trv/z.rs", nil, { status = "draft", severity = "blocking" }),
		t("c6", "agent", nil, nil, { unread = 1 }),
	}
	local tree = model.build_file_tree(files, threads, "all")
	eq(tree[1].name, "docs/work", "first compact directory")
	eq(tree[2].name, "src/crates/trv", "whole single-child directory chain")
	eq(tree[2].id, "dir:src/crates/trv", "compacted directory retains full stable id")
	eq(tree[3].id, "file:z.txt", "directories sort before root file")
	local src = tree[2]
	eq(src.children[1].name, "b", "nested directory sorts before files")
	eq(src.children[2].name, "a.rs", "sibling files sort alphabetically")
	eq(src.children[3].name, "z.rs", "renamed leaf uses new name")
	eq((src.children[3].file :: model.FileEntry).viewed, true, "compaction preserves viewed mark")
	eq((src.children[3].file :: model.FileEntry).additions, 3, "compaction preserves file stats")
	eq(src.children[3].blocking_threads, 1, "old-path thread appears on renamed leaf")
	eq(src.children[1].open_threads, 1, "nested folder shows its own descendants")
	eq(src.open_threads, 3, "open thread count bubbles up without drafts or resolved")
	eq(src.unread_threads, 2, "unread counts threads, not the number of messages")
	eq(src.blocking_threads, 1, "only open blocking threads bubble up")
	local agents = model.build_file_tree(files, threads, "agent")[2]
	eq(agents.open_threads, 2, "hidden reviewer threads do not count")
	local open = model.build_file_tree(files, threads, "open")[2]
	eq(open.unread_threads, 1, "hidden resolved threads do not count")
end

do
	local path = "src/lib.rs"
	local hunks = {
		{ old_start = 2, new_start = 5, lines = {
			{ kind = "context", text = "start" },
			{ kind = "del", text = "before" },
			{ kind = "add", text = "after" },
			{ kind = "add", text = "another" },
			{ kind = "context", text = "end" },
		} },
		{ old_start = 20, new_start = 24, lines = { { kind = "context", text = "next hunk" } } },
	}
	local add, del = model.file_diff_stats({ hunks = hunks })
	eq(add, 2, "additions across hunks")
	eq(del, 1, "deletions ignore context")
	local no_add, no_del = model.file_diff_stats({ hunks = {} })
	eq(no_add, 0, "binary file additions")
	eq(no_del, 0, "binary file deletions")
	eq(#model.chunk_hunks({}, {}, path), 0, "binary file needs no diff chunk")
	local unsplit = model.chunk_hunks(hunks, { ["other\0new\0" .. 6] = { t("c9", "agent", "other") } }, path)
	eq(#unsplit, 1, "unrelated thread leaves one chunk")
	local whole = unsplit[1]
	assert(whole.kind == "diff")
	eq(#whole.hunks, 2, "untouched hunk boundaries remain")
	eq(whole.hunks[1].lines[1], " start", "context prefix")
	eq(whole.hunks[1].lines[2], "-before", "deletion prefix")
	eq(whole.hunks[1].lines[3], "+after", "addition prefix")

	local pending = model.chunk_hunks(hunks, {}, path, { side = "new", to = 6 })
	eq(#pending, 3, "one split for the composer without threads")
	local before, composer, after = table.unpack(pending)
	assert(before.kind == "diff" and composer.kind == "pending" and after.kind == "diff")
	eq(table.concat(before.hunks[1].lines, "|"), " start|-before|+after", "composer follows the selected addition")
	eq(composer.side, "new", "composer targets the new side")
	eq(composer.line, 6, "composer targets the selected line")
	eq(after.hunks[1].lines[1], "+another", "remaining lines resume after the composer")
	eq(after.hunks[1].newStart, 7, "new numbering resumes after the addition")

	local shared = model.chunk_hunks(hunks, {
		[path .. "\0old\0" .. 3] = { t("c1", "agent", path) },
	}, path, { side = "old", to = 3 })
	eq(#shared, 4, "thread and composer share one split")
	local head, attached, draft, rest = table.unpack(shared)
	assert(head.kind == "diff" and attached.kind == "threads" and draft.kind == "pending" and rest.kind == "diff")
	eq(table.concat(head.hunks[1].lines, "|"), " start|-before", "deletion precedes its thread and composer")
	eq(attached.threads[1].id, "c1", "existing thread precedes composer")
	eq(draft.side, "old", "composer targets the old side")
	eq(draft.line, 3, "composer shares the deletion line with its thread")
	eq(rest.hunks[1].lines[1], "+after", "no lines lost after shared split")
	eq(rest.hunks[1].oldStart, 4, "old numbering advances once for the deletion")
	eq(rest.hunks[1].newStart, 6, "deletion preserves the next addition number")

	local chunks = model.chunk_hunks(hunks, {
		[path .. "\0old\0" .. 3] = { t("c1", "agent", path) },
		[path .. "\0new\0" .. 6] = { t("c2", "agent", path), t("c3", "reviewer", path) },
		[path .. "\0old\0" .. 4] = { t("c4", "reviewer", path) },
		[path .. "\0new\0" .. 8] = { t("c5", "agent", path) },
	}, path)
	eq(#chunks, 8, "split once per anchored row and emit both sides of anchored context")
	local first, old, second, new, tail, context_new, context_old, next_hunk = table.unpack(chunks)
	assert(first.kind == "diff" and old.kind == "threads" and second.kind == "diff" and new.kind == "threads")
	assert(tail.kind == "diff" and context_new.kind == "threads" and context_old.kind == "threads" and next_hunk.kind == "diff")
	eq(table.concat(first.hunks[1].lines, "|"), " start|-before", "threads follow the line they target")
	eq(old.side, "old", "deletion thread attaches to the old side")
	eq(old.line, 3, "old line number")
	eq(second.hunks[1].oldStart, 4, "old numbering advances past deletion")
	eq(second.hunks[1].newStart, 6, "new numbering stays put through deletion")
	eq(second.hunks[1].lines[1], "+after", "chunk starts directly after old thread")
	eq(new.side, "new", "addition threads attach to the new side")
	eq(new.line, 6, "new line number")
	eq(new.threads[2].id, "c3", "same-row threads stay together in input order")
	eq(tail.hunks[1].oldStart, 4, "adding a line does not advance old numbering")
	eq(tail.hunks[1].newStart, 7, "adding a line advances new numbering")
	eq(context_new.line, 8, "context attaches its new-side thread")
	eq(context_old.line, 4, "context also attaches its old-side thread")
	eq(next_hunk.hunks[1].oldStart, 20, "next hunk retains its original origin")
end

do
	local combined = t("c1", "agent", "a.rs", nil, { anchor = { kind = "lines", path = "a.rs" } })
	local review = t("c2", "agent")
	local file = t("c3", "reviewer", "a.rs")
	local commit = t("c4", "agent", "a.rs", nil, { anchor = { kind = "lines", path = "a.rs", sha = "abcd" } })
	local other_commit = t("c5", "agent", "a.rs", nil, { anchor = { kind = "file", path = "a.rs", sha = "ef01" } })
	local threads = { combined, review, file, commit, other_commit }
	eq(model.thread_matches_scope(combined, "combined"), true, "combined line thread")
	eq(model.thread_matches_scope(review, "combined"), true, "review thread belongs to combined")
	eq(model.thread_matches_scope(commit, "combined"), false, "commit thread hidden in combined")
	eq(model.thread_matches_scope(file, "commits", "abcd"), true, "sha-less file thread shared")
	eq(model.thread_matches_scope(commit, "commits", "abcd"), true, "selected commit line thread")
	eq(model.thread_matches_scope(other_commit, "commits", "abcd"), false, "unselected commit file thread")
	eq(model.thread_matches_scope(combined, "commits"), false, "unselected commit does not show combined lines")
	eq(model.count_other_scope_threads(threads, "combined"), 2, "all commit-specific threads counted as other scope")
	eq(model.count_other_scope_threads(threads, "commits", "abcd"), 2, "shared file and other commits are not combined-only")
end

do
	local rows: { any } = {
		{ kind = "file" },
		{ kind = "hunk", text = "@@ -8,4 +12,4 @@", ctx = "fn example()" },
		{ kind = "line", lk = "context", old = 8, new = 12, text = "start" },
		{ kind = "line", lk = "del", old = 9, text = "before" },
		{ kind = "line", lk = "add", new = 13, text = "after" },
		{ kind = "line", lk = "context", old = 10, new = 14, text = "cursor" },
		{ kind = "line", lk = "context", old = 11, new = 15, text = "  end" },
		{ kind = "file" },
	}
	local cursor = model.chunk_unified(rows, 2, 7, 6, 6)
	eq(#cursor, 4, "cursor splits the hunk in two")
	eq(cursor[1].kind, "hunk", "preserve hunk header")
	eq(cursor[1].row_idx, 2, "header index in original rows")
	eq(cursor[2].kind, "diff", "native diff above cursor")
	local above = cursor[2].hunks[1]
	eq(above.oldStart, 8, "old origin above cursor")
	eq(above.newStart, 12, "new origin above cursor")
	eq(table.concat(above.lines, "|"), " start|-before|+after", "native diff prefixes")
	eq(cursor[3].kind, "line", "cursor is clickable")
	eq(cursor[3].row_idx, 6, "cursor index in original rows")
	eq(cursor[4].kind, "diff", "native diff below cursor")
	local below = cursor[4].hunks[1]
	eq(below.oldStart, 11, "old origin below cursor")
	eq(below.newStart, 15, "new origin below cursor")
	eq(table.concat(below.lines), "   end", "context retains indentation")

	local range = model.chunk_unified(rows, 2, 7, 4, 6)
	eq(#range, 6, "range splits only the selected lines")
	for i = 4, 6 do
		eq(range[i - 1].kind, "line", "selected line stays clickable")
		eq(range[i - 1].row_idx, i, "selected row index")
	end
	eq(table.concat(range[2].hunks[1].lines), " start", "range starts after context")
	eq(range[6].hunks[1].newStart, 15, "range ends before last context")

	local whole = model.chunk_unified(rows, 2, 7, 9, 9)
	eq(#whole, 2, "unfocused hunk uses one native diff")
	eq(whole[1].kind, "hunk", "unfocused header")
	eq(whole[2].kind, "diff", "unfocused native body")
	eq(#whole[2].hunks, 1, "replacement does not break contiguous numbering")
	eq(table.concat(whole[2].hunks[1].lines, "|"), " start|-before|+after| cursor|   end", "whole hunk in order")
	eq(#model.chunk_unified(rows, 2, 1, 0, 0), 0, "empty file has no segments")

	local inline = model.chunk_unified(rows, 2, 7, 6, 6, function(r)
		return r.old == 9 or r.new == 14
	end)
	eq(table.concat(inline[2].hunks[1].lines, "|"), " start|-before", "old-side card follows deletion")
	eq(inline[3].kind, "row", "card after native row")
	eq(inline[3].row_idx, 4, "deletion anchor")
	eq(inline[4].hunks[1].lines[1], "+after", "addition after old-side card")
	eq(inline[5].kind, "line", "active row before composer")
	eq(inline[6].kind, "row", "composer after active row")
	eq(inline[6].row_idx, 6, "composer anchor")
	eq(inline[7].hunks[1].oldStart, 11, "context after composer")

	table.insert(rows, 5, { kind = "thread" })
	table.insert(rows, 6, { kind = "pending" })
	local cards = model.chunk_unified(rows, 2, 9, 0, 0)
	eq(#cards, 5, "adjacent cards do not introduce empty diffs")
	eq(table.concat(cards[2].hunks[1].lines, "|"), " start|-before", "thread immediately follows anchor")
	eq(cards[3].kind, "row", "thread slot")
	eq(cards[3].row_idx, 5, "thread index")
	eq(cards[4].kind, "row", "pending slot")
	eq(cards[4].row_idx, 6, "pending index")
	eq(cards[5].hunks[1].oldStart, 10, "old origin after leading addition")
	eq(cards[5].hunks[1].newStart, 13, "new origin after cards")
	eq(table.concat(cards[5].hunks[1].lines, "|"), "+after| cursor|   end", "remaining rows after cards")
end

do
	local parts = model.chunk_unified({
		{ kind = "line", lk = "add", new = 2, text = "" },
		{ kind = "line", lk = "add", new = 7, text = "+literal" },
		{ kind = "hunk" },
		{ kind = "line", lk = "del", old = 18, text = "-literal" },
	}, 1, 4, 0, 0)
	eq(#parts[1].hunks, 2, "jump starts a new native sub-hunk")
	eq(parts[1].hunks[1].oldStart, 1, "addition-only old origin")
	eq(parts[1].hunks[1].lines[1], "+", "blank addition retained")
	eq(parts[1].hunks[2].newStart, 7, "jump resets line numbering")
	eq(parts[1].hunks[2].lines[1], "++literal", "leading plus retained")
	eq(parts[2].kind, "hunk", "next header breaks native diff")
	eq(parts[3].hunks[1].newStart, 1, "deletion-only new origin")
	eq(parts[3].hunks[1].lines[1], "--literal", "leading minus retained")
end

eq(model.short_location({ kind = "review" }), "review", "review location")
eq(model.short_location({ kind = "file", path = "src/main.rs" }), "main.rs (file)", "file location")
eq(model.short_location({ kind = "lines", path = "parser.rs", line_start = 2 }), "parser.rs:2", "single line location")
eq(model.short_location({ kind = "lines", path = "src/parser.rs", line_start = 2, line_end = 2 }), "parser.rs:2", "equal line endpoints")
eq(model.short_location({ kind = "lines", path = "src/parser.rs", line_start = 2, line_end = 4 }), "parser.rs:2–4", "line range location")
eq(model.short_location({ kind = "text", path = "docs/guide/Start.md" }), "Start.md", "nested text location")

eq(model.format_anchor({ kind = "lines", line_start = 10, line_end = 14, side = "new" }), "lines 10–14 (new)", "line range label")
eq(model.format_anchor({ kind = "lines", line_start = 7, side = "old" }), "line 7 (old)", "single line label")
eq(model.format_anchor({ kind = "file" }), "whole file", "file label")
eq(model.format_anchor({ kind = "review" }), "review", "review label")
eq(model.format_anchor({ kind = "text", quote = " leading\n \t words " }), "leading words", "quote preview collapses whitespace")
eq(model.format_anchor({ kind = "text", quote = ("é"):rep(61) }), ("é"):rep(60) .. "…", "quote preview clips on a UTF-8 boundary")

-- Word diff and hunk line pairing.
do
	local function segs_str(segs: { model.WordSegment }): string
		local parts = {}
		for _, s in segs do
			table.insert(parts, (if s.changed then "[" .. s.text .. "]" else s.text))
		end
		return table.concat(parts, "|")
	end

	local a, b = model.word_diff("local count = 10", "local count = 20")
	eq(segs_str(a), "local count = |[1]|0", "word_diff prefix+mid+suffix old")
	eq(segs_str(b), "local count = |[2]|0", "word_diff prefix+mid+suffix new")

	local id1, id2 = model.word_diff("same line", "same line")
	eq(#id1, 1, "identical old single segment")
	eq(id1[1].changed, false, "identical old unchanged")
	eq(#id2, 1, "identical new single segment")
	eq(id2[1].changed, false, "identical new unchanged")

	local d1, d2 = model.word_diff("alpha", "zzzzz")
	eq(#d1, 1, "completely different old single segment")
	eq(d1[1].changed, false, "completely different old not noisy")
	eq(#d2, 1, "completely different new single segment")
	eq(d2[1].changed, false, "completely different new not noisy")

	local e1, e2 = model.word_diff("", "added")
	eq(#e1, 1, "empty old single segment")
	eq(e1[1].changed, false, "empty old unchanged")
	eq(#e2, 1, "non-empty new single segment when old empty")
	eq(e2[1].changed, false, "non-empty new unchanged when old empty")

	local p1, p2 = model.word_diff("foo", "foobar")
	eq(segs_str(p1), "foo", "prefix-only old drops empty mid")
	eq(segs_str(p2), "foo|[bar]", "prefix-only new highlights suffix addition")

	-- UTF-8 multi-byte boundaries: arrows (3-byte E2 86 92 vs E2 86 90) and emoji (4-byte F0 9F 98 80 vs F0 9F 98 81).
	local u1, u2 = model.word_diff("a → b", "a ← b")
	eq(segs_str(u1), "a |[→]| b", "UTF-8 3-byte arrow not sliced mid-char old")
	eq(segs_str(u2), "a |[←]| b", "UTF-8 3-byte arrow not sliced mid-char new")
	eq(utf8.len(u1[2].text), 1, "old changed arrow is valid UTF-8")
	eq(utf8.len(u2[2].text), 1, "new changed arrow is valid UTF-8")

	local em1, em2 = model.word_diff("hi 😀!", "hi 😁!")
	eq(segs_str(em1), "hi |[😀]|!", "UTF-8 4-byte emoji not sliced mid-char old")
	eq(segs_str(em2), "hi |[😁]|!", "UTF-8 4-byte emoji not sliced mid-char new")
	eq(utf8.len(em1[2].text), 1, "old changed emoji is valid UTF-8")
	eq(utf8.len(em2[2].text), 1, "new changed emoji is valid UTF-8")

	-- Shared trailing continuation byte (é = C3 A9 vs © = C2 A9) must not slice suffix mid-char.
	local s1, s2 = model.word_diff("xé", "x©")
	eq(segs_str(s1), "x|[é]", "UTF-8 suffix does not split C3 A9")
	eq(segs_str(s2), "x|[©]", "UTF-8 suffix does not split C2 A9")

	-- pair_hunk_lines: equal del/add run pairs; unequal skips; pure add/del skips.
	local paired = model.pair_hunk_lines({
		{ kind = "context", text = "top" },
		{ kind = "del", text = "let x = 1;" },
		{ kind = "del", text = "let y = 2;" },
		{ kind = "add", text = "let x = 10;" },
		{ kind = "add", text = "let y = 20;" },
		{ kind = "context", text = "mid" },
		{ kind = "del", text = "unequal 1" },
		{ kind = "add", text = "unequal a" },
		{ kind = "add", text = "unequal b" },
		{ kind = "context", text = "end" },
		{ kind = "add", text = "pure add" },
	})
	eq(paired[1], nil, "context not paired")
	eq(segs_str(paired[2]), "let x = 1;", "paired del 1")
	eq(segs_str(paired[4]), "let x = 1|[0]|;", "paired add 1")
	eq(segs_str(paired[3]), "let y = 2;", "paired del 2")
	eq(segs_str(paired[5]), "let y = 2|[0]|;", "paired add 2")
	eq(paired[7], nil, "unequal run del skipped")
	eq(paired[8], nil, "unequal run add 1 skipped")
	eq(paired[9], nil, "unequal run add 2 skipped")
	eq(paired[11], nil, "pure add skipped")
end

-- symbol_col: selected word, keyword skipping, UTF-8 scalar columns, fallback
do
	local c1, w1 = model.symbol_col("local function render_row(idx)", nil)
	eq(c1, 16, "skips leading keywords")
	eq(w1, "render_row", "picks first non-keyword identifier")

	local c2, w2 = model.symbol_col("local function render_row(idx)", "idx")
	eq(c2, 27, "prefers selected symbol column")
	eq(w2, "idx", "returns selected symbol")

	local c3, w3 = model.symbol_col("  -- ✓ foo_bar()", nil)
	eq(c3, 8, "counts Unicode scalars, not UTF-8 bytes")
	eq(w3, "foo_bar", "finds identifier after UTF-8 text")

	local c3b, w3b = model.symbol_col("  -- café: foo_bar()", "foo_bar")
	eq(c3b, 12, "counts Unicode scalars for selected symbol")
	eq(w3b, "foo_bar", "returns selected symbol after UTF-8 text")

	local c4, w4 = model.symbol_col("   return true", nil)
	eq(c4, 4, "falls back to first keyword when line has only keywords")
	eq(w4, "return", "returns fallback keyword")

	local c5, w5 = model.symbol_col("   ---", nil)
	eq(c5, 1, "falls back to col 1 when line has no identifier")
	eq(w5, "", "returns empty symbol when none")
end

-- A round ends with what its agent did and how many asked threads it answered.
do
	local function ended(finish: string?, total: number?, left: number?): string
		local status, msg, retry = model.round_end(finish, total, left)
		return status .. "|" .. msg .. "|" .. tostring(retry)
	end
	eq(model.round_left({ "c1", "c2" }, { "c2", "c9" }), 1, "only asked threads count")
	eq(ended(nil, 4, 0), "done|agent answered all 4 threads|false", "all answered mid-turn")
	eq(ended("closed", 1, 0), "done|agent answered the thread|false", "answered, then closed")
	eq(ended("done", 4, 1), "done|agent finished: 3 of 4 threads answered|true", "skipped a thread")
	eq(ended("closed", 4, 4), "error|agent was closed: 0 of 4 threads answered|true", "closed early")
	eq(ended("interrupted", 2, 1), "idle|agent stopped: 1 of 2 threads answered|true", "stopped by the user")
	eq(ended("left", 2, 1), "idle|agent left this window: 1 of 2 threads answered|false", "still running elsewhere")
	eq(ended("failed", nil, nil), "error|agent failed|true", "threads unreadable")
	eq(ended("done", 0, 0), "done|agent finished|false", "nothing was waiting")
end

-- Agent delivery failures end only the matching round and leave approvals alone.
do
	local rounds: { [string]: model.LiveRound } = {
		rv_1 = { pane = 7, queued = true, stopping = false, seq = 1 },
	}
	local handled: { [number]: string } = {}
	local function notice(ev: { pane: number, new: string }, agents: { model.AgentRow }): model.RoundNotice
		return model.agent_round_notice(rounds, handled, ev, agents)
	end
	local failed = notice(
		{ pane = 7, new = "waiting_input" },
		{ { pane = 7, state = "waiting_input", delivery_error = "the chat closed before delivery" } }
	)
	eq(failed.kind, "not_delivered", "delivery error ends the matching round")
	eq(failed.rv, "rv_1", "failed round is the active one")
	eq(failed.detail, "the chat closed before delivery", "delivery reason reaches the review")
	eq(
		string.find(model.delivery_message(failed.detail), "Round not delivered:", 1, true) ~= nil,
		true,
		"not-delivered status"
	)
	rounds[failed.rv :: string] = nil
	handled[7] = failed.detail :: string
	eq(
		notice(
			{ pane = 7, new = "waiting_input" },
			{ { pane = 7, state = "waiting_input", delivery_error = "the chat closed before delivery" } }
		).kind,
		"none",
		"late error from an older round is ignored"
	)

	rounds.rv_2 = { pane = 8, queued = true, stopping = false, seq = 2 }
	local approval = notice({ pane = 8, new = "waiting_input" }, { { pane = 8, state = "waiting_input" } })
	eq(approval.kind, "event", "a real approval prompt is not a delivery failure")
	eq(approval.what, "waiting_input", "approval still asks for input")

	rounds.rv_old = { pane = 9, queued = true, stopping = false, seq = 3 }
	rounds.rv_new = { pane = 9, queued = true, stopping = false, seq = 4 }
	local newest = notice(
		{ pane = 9, new = "waiting_input" },
		{ { pane = 9, state = "waiting_input", delivery_error = "lost recipient" } }
	)
	eq(newest.rv, "rv_new", "newest round gets a delivery error")
	rounds[newest.rv :: string] = nil
	handled[9] = newest.detail :: string
	eq(
		notice(
			{ pane = 9, new = "waiting_input" },
			{ { pane = 9, state = "waiting_input", delivery_error = "lost recipient" } }
		).kind,
		"none",
		"same error does not fail an older round"
	)

	rounds.rv_late = { pane = 10, queued = true, stopping = false, seq = 5 }
	eq(
		notice(
			{ pane = 10, new = "waiting_input" },
			{ { pane = 10, state = "working", delivery_error = "old round" } }
		).kind,
		"none",
		"stale waiting_input event is ignored"
	)

	rounds.rv_mine = { pane = 11, queued = true, stopping = false, seq = 6 }
	local agents = {
		{ pane = 11, state = "waiting_input" },
		{ pane = 12, state = "waiting_input", delivery_error = "other failed" },
	}
	eq(
		notice({ pane = 12, new = "waiting_input" }, agents).kind,
		"none",
		"another agent's error does not touch this round"
	)
	eq(notice({ pane = 11, new = "waiting_input" }, agents).kind, "event", "this pane's approval is unaffected")
	eq(
		notice(
			{ pane = 11, new = "waiting_input" },
			{ { pane = 11, state = "waiting_input", delivery_error = "" } }
		).kind,
		"event",
		"empty delivery error is not a failure"
	)
	eq(rounds.rv_mine ~= nil, true, "unrelated failure keeps the round")
end

do
	local overlay = require("../lib/overlay")
	local function line(id, sha, side, quote)
		return {
			id = id, status = "open", severity = "blocking",
			anchor = { kind = "lines", path = "code.rs", side = side, sha = sha, line_start = 4, line_end = 5, quote = quote },
			messages = { { author = "reviewer", body = string.rep("a", 2044) .. "日本" } },
		}
	end
	local review = { id = "rv_1", root = "/repo", kind = "git", state = "active", head = "f", base = "main" }
	local branch = { kind = "branch", tip = "f", base = "main" }
	eq(overlay.matches(review, "/repo", branch), true, "explicit base matches")
	local implicit = { kind = "branch", tip = "f" }
	eq(overlay.matches(review, "/repo", implicit), true, "a named tip suffices on the new side")
	eq(overlay.matches(review, "/repo", { kind = "branch", tip = "other" }), false, "not this branch")
	eq(overlay.matches(review, "/repo", { kind = "branch", tip = "f", base = "other" }), false, "other explicit base")
	local refs = { { name = "f", target = "tip" }, { name = "main", target = "base" } }
	local tip, base = overlay.refs(refs, branch)
	eq(tip, "tip", "resolve named branch")
	eq(base, "base", "resolve explicit base")
	eq(overlay.refs({ refs[1] }, branch), nil, "missing explicit base")
	eq(overlay.refs({ refs[1], refs[1] }, implicit), nil, "ambiguous tip")
	eq(overlay.matches(review, "/other", branch), false, "same branch, other checkout")
	eq(overlay.same(branch, { kind = "branch", tip = "f", base = "other" }), false, "late branch changed base")
	local data: any = {
		review = review,
		threads = {
			line("c1", nil, "new", "a\nb"), line("c2", nil, "old", "c\nd"), line("c3", "abc", "new", "a\nb"),
			line("c4", nil, "new", "wrong\nb"), line("c5", nil, "new", "a\nb"),
		},
		working_diff = { { path = "code.rs", hunks = { { lines = {
			{ old = 4, text = "c" }, { old = 5, text = "d" }, { new = 4, text = "a" }, { new = 5, text = "b" },
		} } } } },
	}
	data.threads[5].outdated = true
	local source = { kind = "worktree", side = "unstaged" }
	local both = overlay.empty()
	overlay.add(both, data, source, {})
	eq(both.files["code.rs"].badge, "2", "badge only counts verified lines")
	eq(both.notes[2].side, "old", "unstaged-only old side is HEAD")
	local mixed = overlay.empty()
	overlay.add(mixed, data, source, { ["code.rs"] = true })
	eq(#mixed.notes, 1, "mixed staged and unstaged ignores old lines and stale quotes")
	eq(mixed.notes[1].id, "rv_1:c1", "new side still points at disk")
	eq(mixed.notes[1].to, 5, "anchor on last line")
	eq(mixed.notes[1].text, string.rep("a", 2044) .. "…", "clip on utf8 boundary")
	data.commits = { { sha = "earlier" }, { sha = "tip" } }
	data.combined_diff, data.working_diff = data.working_diff, nil
	local auto, explicit, moved = overlay.empty(), overlay.empty(), overlay.empty()
	overlay.add(auto, data, implicit, {}, "tip")
	overlay.add(explicit, data, branch, {}, "tip")
	overlay.add(moved, data, implicit, {}, "moved")
	eq(#auto.notes, 1, "automatic base excludes old lines and stale new quotes")
	eq(auto.notes[1].side, "new", "new lines belong to the tip")
	eq(explicit.files["code.rs"].badge, "2", "matching explicit base admits both sides")
	eq(#moved.notes, 0, "moved tip invalidates even matching text")
	eq(moved.files["code.rs"], nil, "no badge for unverified commit")
	local commit = { kind = "commit", commit = "abc" }
	local exact = overlay.empty()
	overlay.add(exact, data, commit, {})
	review.id = "rv_2"
	overlay.add(exact, data, commit, {})
	eq(#exact.notes, 2, "commit excludes unscoped lines")
	eq(exact.notes[2].id, "rv_2:c3", "short thread ids are local to a review")
	local many = overlay.empty()
	data.threads = { data.threads[3] }
	for i = 1, 513 do
		data.threads[1].anchor.path = tostring(i)
		data.threads[1].id = "c" .. tostring(i)
		overlay.add(many, data, commit, {})
		if i == 256 then
			eq(many.overflow, false, "exact cap fits")
		elseif i == 257 then
			eq(many.overflow, true, "thread beyond cap needs visible hint")
		end
	end
	eq(#many.notes, 256, "atomic note cap")
	eq(many.files["512"].badge, "1", "last file badge still shown")
	eq(many.files["513"], nil, "do not invalidate whole replacement with too many badges")
end

do
	local overlay = require("../lib/overlay")
	local function thread(id, path, severity)
		return {
			id = id, status = "draft", severity = severity,
			anchor = { kind = "lines", path = path, side = "new", line_start = 1, line_end = 1, quote = "line" },
			messages = { { author = "reviewer", body = "note" } },
		}
	end
	local data: any = {
		review = { id = "rv_1", root = "/repo", kind = "git", state = "active" },
		threads = {
			thread("question", "question.rs", "question"),
			thread("blocking", "blocking.rs", "blocking"),
			thread("nit", "nit.rs", "nit"),
			thread("mixed-n", "mixed.rs", "nit"),
			thread("mixed-q", "mixed.rs", "question"),
			thread("mixed-b", "mixed.rs", "blocking"),
		},
		working_diff = {
			{ path = "question.rs", hunks = { { lines = { { new = 1, text = "line" } } } } },
			{ path = "blocking.rs", hunks = { { lines = { { new = 1, text = "line" } } } } },
			{ path = "nit.rs", hunks = { { lines = { { new = 1, text = "line" } } } } },
			{ path = "mixed.rs", hunks = { { lines = { { new = 1, text = "line" } } } } },
		},
	}
	local out = overlay.empty()
	overlay.add(out, data, { kind = "worktree", side = "unstaged" }, {})
	eq(out.files["question.rs"].tone, "warning", "question badge tone")
	eq(out.files["blocking.rs"].tone, "error", "blocking badge tone")
	eq(out.files["nit.rs"].tone, "info", "nit badge tone")
	eq(out.files["mixed.rs"].tone, "error", "file badge keeps the most severe tone")
	eq(out.notes[1].tone, "warning", "question note tone")
	eq(out.notes[2].tone, "error", "blocking note tone")
	data.review.id = "rv_2"
	data.threads = { thread("later-nit", "mixed.rs", "nit") }
	overlay.add(out, data, { kind = "worktree", side = "unstaged" }, {})
	eq(out.files["mixed.rs"].badge, "4", "later review adds to the existing badge")
	eq(out.files["mixed.rs"].tone, "error", "later nit from another review keeps error")
	local cap_threads = { thread("cap-question", "cap.rs", "question") }
	for i = 1, 255 do
		table.insert(cap_threads, thread("cap-nit-" .. i, "cap.rs", "nit"))
	end
	table.insert(cap_threads, thread("cap-blocking", "cap.rs", "blocking"))
	local cap: any = {
		review = { id = "rv_1", root = "/repo", kind = "git", state = "active" },
		threads = cap_threads,
		working_diff = {
			{ path = "cap.rs", hunks = { { lines = { { new = 1, text = "line" } } } } },
		},
	}
	local capped = overlay.empty()
	overlay.add(capped, cap, { kind = "worktree", side = "unstaged" }, {})
	eq(#capped.notes, 256, "note cap fills exactly")
	eq(capped.overflow, true, "blocking past note cap marks overflow")
	eq(capped.files["cap.rs"].badge, "257", "blocking past note cap still counts")
	eq(capped.files["cap.rs"].tone, "error", "blocking past note cap upgrades the badge")
end

do
	local overlay = require("../lib/overlay")
	local function thread(id, path, first, last, quote, severity)
		return {
			id = id, status = "draft", severity = severity,
			anchor = { kind = "lines", path = path, side = "new", sha = nil, line_start = first, line_end = last, quote = quote },
			messages = { { author = "reviewer", body = "note " .. id } },
		}
	end
	local long = string.rep("x", 4097)
	local data: any = {
		review = { id = "rv_1", root = "/repo", kind = "git", state = "active" },
		threads = {
			thread("exact", "ok.rs", 1, 1, "ok", "question"),
			thread("blocking", "ok.rs", 1, 1, "ok", "blocking"),
			thread("tab", "edge.rs", 1, 1, "\tindented", "nit"),
			thread("cr", "edge.rs", 2, 2, "crlf\r", "question"),
			thread("long", "edge.rs", 3, 3, long, "nit"),
			thread("multi", "edge.rs", 4, 5, "first\nlast", "blocking"),
			thread("mixed", "mixed.rs", 1, 1, "a\tb", "nit"),
			thread("unicode", "mixed.rs", 2, 2, "é\tb", "nit"),
			thread("empty", "empty.rs", 1, 1, "", "nit"),
		},
		working_diff = {
			{ path = "ok.rs", hunks = { { lines = { { new = 1, text = "ok" } } } } },
			{ path = "edge.rs", hunks = { { lines = {
				{ new = 1, text = "\tindented" },
				{ new = 2, text = "crlf\r" },
				{ new = 3, text = long },
				{ new = 4, text = "first" },
				{ new = 5, text = "last" },
			} } } },
			{ path = "mixed.rs", hunks = { { lines = {
				{ new = 1, text = "a\tb" },
				{ new = 2, text = "é\tb" },
			} } } },
			{ path = "empty.rs", hunks = { { lines = { { new = 1, text = "" } } } } },
		},
	}
	local out = overlay.empty()
	overlay.add(out, data, { kind = "worktree", side = "unstaged" }, {})
	eq(out.notes[1].quote, "ok", "quote keeps an exact line")
	eq(out.notes[2].quote, "ok", "quote repeats for another thread")
	eq(out.notes[3].quote, "    indented", "tab quote uses Tern's 4-column expansion")
	eq(out.notes[4].quote, "crlf", "CR quote drops one trailing CR like Tern")
	eq(out.notes[5].quote, nil, "quote over 4096 bytes omitted")
	eq(out.notes[6].quote, "last", "multiline quote uses its last line")
	eq(out.notes[7].quote, "a   b", "tab expansion counts preceding characters")
	eq(out.notes[8].quote, "é   b", "tab expansion counts UTF-8 characters, not bytes")
	eq(out.notes[9].quote, nil, "empty quote omitted to avoid matching another blank line")
end

do
	local overlay = require("../lib/overlay")
	local function thread(id, quote, outdated)
		return {
			id = id, status = "open", severity = "blocking", outdated = outdated,
			anchor = { kind = "lines", path = "code.rs", side = "new", sha = nil, line_start = 3, line_end = 3, quote = quote },
			messages = { { author = "reviewer", body = "note " .. id } },
		}
	end
	local data: any = {
		review = { id = "rv_1", root = "/repo", kind = "git", state = "active" },
		threads = {
			thread("gone", "removed\nwe cache briefly", true),
			thread("stale-flag", "still here", true),
			thread("not-outdated", "still here", false),
			thread("long-gone", string.rep("x", 5000), true),
		},
		working_diff = {
			{ path = "code.rs", hunks = { { lines = { { new = 3, text = "still here" } } } } },
		},
	}
	local out = overlay.empty()
	overlay.add(out, data, { kind = "worktree", side = "unstaged" }, {})
	eq(#out.notes, 2, "outdated line notes stay for Tern, stale flags and unquotable lines stay out")
	eq(out.notes[1].quote, "we cache briefly", "outdated note carries its last quote line")
	eq(out.notes[1].id, "rv_1:gone", "outdated note id")
	eq(out.notes[2].id, "rv_1:not-outdated", "current note remains")
	eq(out.files["code.rs"].badge, "2", "outdated line counts beside the file")
end

do
	eq(model.comment_anchor_label("src/a.rs", "new", 3, 9), "src/a.rs, new, lines 3-9", "Git comma anchor label")
	eq(model.comment_anchor_label("src/a.rs", "old", 2, 2), "src/a.rs, old, line 2", "single-line label")
	local patch = table.concat({
		"diff --git a/a.rs b/a.rs",
		"@@ -1,3 +1,4 @@",
		" one",
		"-two",
		"+new two",
		"+three",
		" four",
	}, "\n")
	eq(model.patch_matches(patch, "old", 2, 2, "two"), true, "old patch span")
	eq(model.patch_matches(patch, "new", 2, 5, "new two\nthree\nfour\nfive"), false, "missing patch endpoint")
	local split = table.concat({
		"@@ -2,1 +2,1 @@",
		"-two",
		"+new two",
		"@@ -5,1 +5,1 @@",
		"-five",
		"+new five",
	}, "\n")
	eq(model.patch_matches(split, "new", 2, 5, "new two\nthree\nfour\nnew five"), true, "gap lines are unchecked with full quote")
	eq(model.patch_matches(split, "old", 2, 5, "two\nthree\nfour\nfive"), true, "old-side gap is unchecked with full quote")
	eq(model.patch_matches(split, "new", 2, 5, "new two\nthree\nfour\nwrong"), false, "present line mismatch")
	eq(model.patch_matches(split, "new", 2, 5, "new two\nthree\nfour"), false, "short quote")
	eq(model.patch_matches(patch, "new", 2, 4, "new two\nthree\nfour"), true, "full patch match")
	eq(model.patch_matches(patch, "new", 2, 4, "new two\nchanged\nfour"), false, "patch mismatch")
	eq(model.patch_matches(patch, "old", 2, 4, "two\nthree\nfour"), false, "missing endpoint")
end

do
	local session = { [7] = true }
	local function exists(id: number): boolean
		return session[id] == true
	end
	eq(model.open_pane({ 7 }, nil, exists), 7, "open review in this session")
	eq(model.open_pane({ 9 }, nil, exists), nil, "review pane in another window is not ours")
	eq(model.open_pane({}, 7, exists), 7, "remembered pane before the host registers it")
	session[7] = nil
	eq(model.open_pane({}, 7, exists), nil, "closed remembered pane is ignored")
	session[8] = true
	eq(model.open_pane({}, 8, exists), 8, "second back-to-back open reuses the first block")
end

if failures > 0 then
	error(string.format("%d failure(s)", failures))
end

print("model_test: ok")
