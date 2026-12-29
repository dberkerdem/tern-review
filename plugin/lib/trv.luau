--!strict
-- Runs the `trv` CLI: argv only, always `--json --as reviewer`, free text on
-- stdin. The callback gets the decoded payload, or an error table.

local M = {}

export type Err = { kind: string, error: string, hint: string?, code: number }

local TIMEOUT_MS = 30000

-- `cli_path` in tern.kv overrides the program; else `trv` on the login PATH.
function M.cli(): string
	local ok, v = pcall(tern.kv.get, "cli_path")
	if ok and type(v) == "string" and v ~= "" then
		return v
	end
	return "trv"
end

function M.argv(args: { string }): { string }
	local argv = { M.cli(), "--json", "--as", "reviewer" }
	for _, a in args do
		table.insert(argv, a)
	end
	return argv
end

local function decode(text: string): any
	local ok, v = pcall(tern.json.decode, text)
	return if ok then v else nil
end

function M.run(args: { string }, stdin: string?, cb: (any, Err?) -> (), cwd: string?, timeout_ms: number?)
	local argv = M.argv(args)
	local ok, err = pcall(function()
		tern.process.run(argv, { stdin = stdin, timeout_ms = timeout_ms or TIMEOUT_MS, cwd = cwd }, function(r: ProcessResult)
		if r.timed_out then
			cb(nil, { kind = "busy", error = "trv " .. table.concat(args, " ") .. " timed out", code = 3 })
			return
		end
		if r.status == 0 then
			cb(decode(r.stdout), nil)
			return
		end
		local e = decode(r.stderr)
		if type(e) == "table" and e.error then
			cb(nil, { kind = e.kind, error = e.error, hint = if e.hint ~= tern.json.null then e.hint else nil, code = e.code })
		else
			cb(nil, { kind = "error", error = (string.gsub(r.stderr, "%s+$", "")), code = r.status })
		end
		end)
	end)
	if not ok then
		cb(nil, {
			kind = "missing",
			error = "trv was not found: " .. tostring(err),
			hint = "Install trv and put it on PATH, or set the full path with tern.kv key cli_path.",
			code = 1,
		})
	end
end

return M
