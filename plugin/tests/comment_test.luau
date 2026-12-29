-- Unit tests for the host-side Git comment helpers and pending-comment tokens.

local shared = require("../lib/shared")
local git_comment = require("../lib/git_comment")

local clock = 0
shared.now = function()
	return clock
end

local failures = 0
local function eq(got: any, want: any, what: string)
	if got ~= want then
		failures += 1
		print(string.format("FAIL %s: got %s, want %s", what, tostring(got), tostring(want)))
	end
end

-- Pending native-Git comments expire after 60s, are keyed per opened block,
-- and can be cleared when opening fails.
do
	clock = 0
	local t1 = shared.set_comment({ path = "a.rs" })
	local t2 = shared.set_comment({ path = "b.rs" })
	eq(t1 ~= t2, true, "tokens differ per open")
	clock = 59999
	eq(shared.take_comment(t1) ~= nil, true, "fresh pending comment")
	eq(shared.take_comment(t2) ~= nil, true, "first token does not take the second")
	local t3 = shared.set_comment({ path = "a.rs" })
	clock = 119999
	eq(shared.take_comment(t3), nil, "expired pending comment")
	clock = 0
	local t4 = shared.set_comment({ path = "a.rs" })
	shared.clear_comment(t4)
	eq(shared.take_comment(t4), nil, "cleared pending comment")
end

-- Commit ids never match an empty string.
do
	eq(git_comment.same_sha("", ""), false, "empty both")
	eq(git_comment.same_sha("abc", ""), false, "empty right")
	eq(git_comment.same_sha("", "abc"), false, "empty left")
	eq(git_comment.same_sha("abcdef", "abc"), true, "prefix")
	eq(git_comment.same_sha("abc", "abcdef"), true, "reverse prefix")
end

-- A rename a -> b plus a new file a picks the side's exact path.
do
	local files = {
		{
			path = "a",
			status = "added",
			hunks = { { lines = { { new = 1, text = "new a" } } } },
		},
		{
			path = "b",
			old_path = "a",
			status = "renamed",
			hunks = { { lines = { { old = 1, text = "old a" }, { new = 1, text = "new b" } } } },
		},
	}
	local old_path, old_quote = git_comment.span_from_files(files, "a", "old", 1, 1, "rv_1")
	eq(old_path, "b", "old side rename path")
	eq(old_quote, "old a", "old side rename quote")
	local new_path, new_quote = git_comment.span_from_files(files, "a", "new", 1, 1, "rv_1")
	eq(new_path, "a", "new side added path")
	eq(new_quote, "new a", "new side added quote")
	local normal = { { path = "c", hunks = { { lines = { { old = 2, text = "two" }, { new = 2, text = "TWO" } } } } } }
	local normal_path, normal_quote = git_comment.span_from_files(normal, "c", "old", 2, 2, "rv_1")
	eq(normal_path, "c", "old side non-rename path")
	eq(normal_quote, "two", "old side non-rename quote")
end

if failures > 0 then
	error(string.format("%d failure(s)", failures))
end

print("comment_test: ok")
