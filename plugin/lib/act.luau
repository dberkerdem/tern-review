--!strict
-- Small helpers both review blocks use: liveness, colors, writes with error
-- toasts, and opening a place in Tern's editor.

local trv = require("./trv")

local M = {}

-- Whether pane `pane` still runs a block (plugin blocks get no close event
-- in callbacks; check before acting on a late result).
function M.alive(pane: number): boolean
	for _, p in tern.pane.list() do
		if p.pane == pane then
			return true
		end
	end
	return false
end

-- Tones from the `[colors]` settings snapshot.
function M.colors(): { [string]: string }
	local ok, snap = pcall(tern.kv.get, "config")
	local out: { [string]: string } = {}
	if ok and type(snap) == "table" then
		for _, k in { "blocking", "question", "nit", "resolved" } do
			local v = snap["colors." .. k]
			if type(v) == "string" then
				out[k] = v
			end
		end
	end
	return out
end

-- Runs a write; a failure becomes a toast with the CLI's hint.
function M.write(cx: BlockCx, args: { string }, stdin: string?, done: (any) -> ())
	trv.run(args, stdin, function(out, err)
		if err then
			cx:toast("error", err.error, err.hint)
			if err.kind == "missing" then
				return
			end
			done(nil)
			return
		end
		done(out)
	end)
end

local function encode(s: string): string
	return (string.gsub(s, "[^%w%-%._~/]", function(c)
		return string.format("%%%02X", string.byte(c))
	end))
end

function M.decode(s: string): string
	return (string.gsub(s, "%%(%x%x)", function(h)
		return string.char(tonumber(h, 16) :: number)
	end))
end

-- Opens `path` at `line` in Tern's editor through the window half (a plain
-- open would route Markdown back into the review when open_markdown is on).
function M.open_place(cx: BlockCx, path: string, line: number)
	cx:open("tern-review://open?path=" .. encode(path) .. "&line=" .. tostring(line))
end

-- 1-based line of byte `at` of the normalized text of `path`.
function M.line_of(path: string, at: number): number
	local ok, raw = pcall(tern.fs.read, path, 16 * 1024 * 1024)
	if not ok then
		return 1
	end
	local text = string.gsub(raw, "^\239\187\191", "")
	text = string.gsub(text, "\r\n", "\n")
	local _, n = string.gsub(string.sub(text, 1, at), "\n", "")
	return n + 1
end

return M
