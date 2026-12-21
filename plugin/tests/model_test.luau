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
	eq(has(doc, "h / ?"), true, "help key listed")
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

if failures > 0 then
	error(string.format("%d failure(s)", failures))
end
print("model_test: ok")
