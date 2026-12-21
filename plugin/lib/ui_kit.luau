--!strict

local model = require("./model")
local ui = tern.ui
local M = {}

type Counts = {
	open: number,
	blocking: number,
	waiting: number,
	drafts: number,
	files_viewed: number,
	files_total: number,
}

type HeaderOpts = {
	title: string,
	counts: Counts,
	read_only: boolean,
	state: string?,
	round: number,
	branch: string?,
	base: string?,
	additions: number?,
	deletions: number?,
	agent_index: number?,
	agent_total: number?,
	show_agent_nav: boolean?,
	menu_items: { any }?,
	menu_label: string?,
	sending: boolean?,
}

type TreeOpts = { active_path: string?, open_dirs: { [string]: boolean }, key: string?, parent_id: string? }
type ComposerOpts = {
	title: string, anchor_label: string, text: string, severity: string?, show_severity: boolean, key: string?,
}
type ThreadOpts = {
	selected: boolean,
	collapsed: boolean,
	read_only: boolean,
	colors: { [string]: string },
	compose: { thread: string?, text: string, kind: string? }?,
	key_prefix: string?,
	parent_id: string?,
}
type DockOpts = {
	counts: Counts, filter: model.Filter, scope_label: string?, ask: { status: string, msg: string? }?,
	mode: "git" | "doc", read_only: boolean,
}

function M.keyed(node: Node, key: string, extra: { [string]: any }?): Node
	local props: { [string]: any } = {}
	if node.p then
		for k, v in node.p do
			props[k] = v
		end
	end
	if extra then
		for k, v in extra do
			props[k] = v
		end
	end
	props.key = key
	return { k = node.k, p = props, c = node.c }
end

local function small(label: string, action: string, opts: ButtonProps?): Node
	local p: ButtonProps = opts or {}
	p.size = "sm"
	p.variant = p.variant or "quiet"
	p.actions = { click = action }
	return ui.button(label, p)
end

local function toolbar(children: { Node }): Node
	return ui.node("row", { gap = "sm", align = "center", wrap = true }, children)
end

local function review_action(opts: HeaderOpts): Node
	local c = opts.counts
	local send = { click = "send" }
	if opts.read_only then
		return ui.button("Reopen", { variant = "quiet", actions = { click = "reopen" } })
	elseif c.drafts > 0 then
		return ui.button(string.format("Send round (%d)", c.drafts), {
			variant = "primary", icon = "send", keys = { "s" }, busy = opts.sending, actions = send,
		})
	elseif c.waiting > 0 then
		return ui.button(string.format("Waiting (%d)", c.waiting), { variant = "default", busy = true, actions = send })
	elseif c.open == 0 and c.blocking == 0 then
		return ui.button("Approve", { variant = "primary", icon = "check", actions = { click = "approve" } })
	end
	return ui.button("Send round", { variant = "default", icon = "send", keys = { "s" }, disabled = "No drafts to send", actions = send })
end

function M.header(opts: HeaderOpts): Node
	local c = opts.counts
	local meta: { Span } = {}
	if opts.branch and opts.base then
		local add, del = opts.additions or 0, opts.deletions or 0
		table.insert(meta, ui.span(opts.branch .. " → " .. opts.base .. " · ", "muted"))
		table.insert(meta, ui.span("+" .. tostring(add), if add > 0 then "success mono" else "muted mono"))
		table.insert(meta, ui.span(" -" .. tostring(del), if del > 0 then "error mono" else "muted mono"))
	else
		table.insert(meta, ui.span(string.format("%d %s", c.files_total, if c.files_total == 1 then "file" else "files"), "muted"))
	end
	table.insert(meta, ui.span(" · round " .. opts.round, "muted"))
	local title = { ui.text({ ui.span(opts.title, "title") }) }
	if opts.read_only then
		table.insert(title, ui.badge((opts.state or "Closed") .. " · read-only", "neutral"))
	end
	local right: { Node } = {}
	local total = opts.agent_total or 0
	if total > 0 or opts.show_agent_nav then
		local disabled = if total == 0 then "No agent threads" else nil
		table.insert(right, small("", "agent_prev", { icon = "arrow-up", title = "Previous agent thread", disabled = disabled }))
		table.insert(right, small("", "agent_next", { icon = "arrow-down", title = "Next agent thread", disabled = disabled }))
		table.insert(right, M.keyed(ui.text({ ui.span(string.format("agent %d/%d", opts.agent_index or 0, total), "muted") }),
			"agent-count", { role = "trv-count" }))
	end
	table.insert(right, ui.node("menu", {
		key = "options", icon = "sliders", text = opts.menu_label or "View", trigger = "default", caret = true, items = opts.menu_items or {},
	}))
	table.insert(right, review_action(opts))
	return ui.node("row", { key = "head", gap = "sm", justify = "between", align = "center", wrap = true }, {
		ui.node("col", { gap = "xs" }, { toolbar(title), ui.text(meta) }), toolbar(right),
	})
end

function M.filter_tabs(active: model.Filter, counts: { all: number, open: number, agent: number, blocking: number }): Node
	local items = {}
	for _, id in { "all", "open", "agent", "blocking" } :: { model.Filter } do
		local label = id:sub(1, 1):upper() .. id:sub(2)
		table.insert(items, { id = id, label = label, badge = tostring(counts[id]) })
	end
	return ui.node("tabs", { key = "filter", variant = "segmented", active = active, items = items })
end

local function thread_badges(f: model.TreeFolder, spans: { Span })
	local sep = if #spans == 0 then "" else " "
	if f.blocking_threads > 0 then
		table.insert(spans, ui.span(sep .. "●" .. f.blocking_threads, "error mono"))
	elseif f.unread_threads > 0 then
		table.insert(spans, ui.span(sep .. "●" .. f.unread_threads, "warning mono"))
	elseif f.open_threads > 0 then
		table.insert(spans, ui.span(sep .. tostring(f.open_threads), "muted mono"))
	end
end

function M.file_tree(folders: { model.TreeFolder }, opts: TreeOpts): Node
	local key = opts.key or "files"
	local items: { Node } = {}
	local function add(nodes: { model.TreeFolder }, depth: number)
		local indent = ("  "):rep(depth)
		for _, f in nodes do
			local label: { Span } = { ui.span(indent) }
			local value: { Span } = {}
			local icon: string
			local open = f.is_dir and opts.open_dirs[f.path] == true
			local file = f.file
			if f.is_dir then
				icon = if open then "folder-open" else "folder"
			elseif file then
				local ext = file.path:lower():match("%.([^./]+)$")
				icon = if model.is_media(file.path) then "file-image" elseif ext == "md" or ext == "markdown" then "markdown" else "file-code"
				if file.viewed then
					table.insert(label, ui.span("✓ ", "success"))
				end
				if file.additions and file.additions > 0 then
					table.insert(value, ui.span("+" .. file.additions, "success mono"))
				end
				if file.deletions and file.deletions > 0 then
					table.insert(value, ui.span((if #value > 0 then " " else "") .. "-" .. file.deletions, "error mono"))
				end
			else
				icon = "file-code"
			end
			table.insert(label, ui.span(f.name))
			if not open then
				thread_badges(f, value)
			end
			table.insert(items, ui.node("item", { key = f.id, title = f.path, label = label, value = value, icon = icon }))
			if open then
				add(f.children, depth + 1)
			end
		end
	end
	add(folders, 0)
	local selected = if opts.active_path then (opts.parent_id or "main") .. "." .. key .. ".file:" .. opts.active_path else nil
	return ui.node("list", { key = key, selected = selected }, items)
end

function M.composer_card(opts: ComposerOpts): Node
	local children: { Node } = {}
	if opts.show_severity then
		local items = {}
		for _, severity in model.SEVERITIES do
			table.insert(items, { id = severity, label = severity })
		end
		table.insert(children, ui.node("tabs", { key = "severity", variant = "segmented", items = items, active = opts.severity or "question", title = "Cycle severity (t)" }))
	end
	table.insert(children, ui.node("editor", {
		key = "field", text = opts.text, cursor = model.utf16_len(opts.text), maxLines = 8,
		placeholder = "Write feedback… (Enter saves draft, ⇧Enter newline, Esc cancels)",
	}))
	table.insert(children, ui.node("row", { justify = "between", align = "center", gap = "sm", wrap = true }, {
		ui.text({ ui.span("Enter save · ⇧Enter newline · Esc cancel", "muted") }),
		toolbar({ small("Cancel", "cancel_compose"), small("Save draft", "save_compose", { variant = "primary", keys = { "enter" } }) }),
	}))
	return ui.card(opts.title, children, { key = opts.key or "compose", tone = "accent", icon = "pen", meta = opts.anchor_label })
end

local OUTCOME_TONES: { [string]: string } = { fixed = "success", pushback = "warning", question = "info" }

local function suggestion(t: model.Thread, text: string): Node
	local quote = t.anchor.quote
	if not quote or quote == "" then
		return ui.code(text)
	end
	local lines: { string } = {}
	local function append(source: string, prefix: string): number
		local start = #lines
		for line in source:gmatch("([^\n]*)\n") do
			table.insert(lines, prefix .. line)
		end
		local last = source:match("([^\n]+)$")
		if last then
			table.insert(lines, prefix .. last)
		end
		return #lines - start
	end
	local old_count, new_count = append(quote, "-"), append(text, "+")
	local patch = string.format("@@ -1,%d +%s @@\n", old_count, if new_count == 0 then "0,0" else "1," .. new_count) .. table.concat(lines, "\n")
	return ui.node("diff", { text = patch, path = t.anchor.path or "patch" })
end

function M.thread_card(t: model.Thread, opts: ThreadOpts): Node
	local key = (opts.key_prefix or "t-") .. t.id
	local id = "=" .. t.id
	local author = t.source or (if t.author == "agent" then "Agent" else "You")
	local head = { ui.span(t.id, "strong mono"), ui.span(" · " .. t.severity, model.tone(t, opts.colors)), ui.span(" · " .. author, "muted") }
	if t.status == "draft" or t.status == "resolved" then
		table.insert(head, ui.span(" · " .. t.status, "muted"))
	end
	if t.waiting then table.insert(head, ui.span(" · waiting", "pending")) end
	if t.outdated then table.insert(head, ui.span(" · outdated", "warning")) end
	if t.unread > 0 then table.insert(head, ui.span(" · " .. t.unread .. " new", "accent")) end
	local tools = { small("", "collapse" .. id, {
		icon = if opts.collapsed then "chev-r" else "chev", title = if opts.collapsed then "Expand thread" else "Collapse thread",
	}) }
	if not opts.read_only then
		if t.status == "open" then
			table.insert(tools, small("Resolve", "resolve" .. id, { icon = "check" }))
		elseif t.status == "resolved" then
			table.insert(tools, small("Reopen", "reopen" .. id, { icon = "repeat" }))
		end
		if t.status == "draft" or t.waiting then table.insert(tools, small("Ask", "ask" .. id, { icon = "send" })) end
	end
	local children = { M.keyed(toolbar(tools), "tools") }
	if not opts.collapsed then
		if t.outdated or t.anchor.kind == "lines" or t.anchor.kind == "file" then
			local anchor = model.format_anchor(t.anchor)
			if t.outdated and t.anchor.quote and t.anchor.kind == "lines" then
				anchor ..= " · " .. model.format_anchor({ kind = "text", quote = t.anchor.quote })
			end
			table.insert(children, ui.text({ ui.span(anchor, "muted") }))
		end
		for _, m in t.messages do
			local by = if m.author == "agent" then (t.source or "Agent") else "You"
			local labels = { ui.text({ ui.span(by, "strong") }) }
			if m.outcome then table.insert(labels, ui.badge(m.outcome, OUTCOME_TONES[m.outcome] or "neutral")) end
			if m.draft then table.insert(labels, ui.badge("Draft", "accent")) end
			table.insert(children, ui.node("col", { key = m.id, gap = "xs" }, { toolbar(labels), ui.md(m.body, { run = false }) }))
		end
		if t.suggestion then
			table.insert(children, suggestion(t, t.suggestion))
			if t.applied_at then
				table.insert(children, ui.badge("Applied", "success"))
			elseif not opts.read_only then
				table.insert(children, toolbar({ small("Apply", "apply" .. id, { icon = "wand", variant = if opts.selected then "primary" else "default" }) }))
			end
		end
		local compose = opts.compose
		if compose and compose.thread == t.id and not opts.read_only then
			table.insert(children, M.composer_card({ title = if compose.kind == "edit" then "Edit draft" else "Reply", anchor_label = model.format_anchor(t.anchor), text = compose.text, show_severity = false }))
		end
		local actions: { Node } = {}
		if not opts.read_only then
			if t.status ~= "resolved" then
				table.insert(actions, small("Reply", "reply" .. id, { keys = { "enter" } }))
				if t.status ~= "draft" and not t.waiting then table.insert(actions, small("Ask", "ask" .. id, { keys = { "a" } })) end
			end
			table.insert(actions, small("Severity", "severity" .. id, { keys = { "t" } }))
			local last = t.messages[#t.messages]
			if last and last.draft then
				table.insert(actions, small("Edit draft", "edit" .. id, { icon = "pen" }))
				table.insert(actions, small("Delete draft", "delete" .. id, { icon = "trash", keys = { "d" }, variant = "quiet" }))
			end
		end
		if t.anchor.path then table.insert(actions, small("Open", "open" .. id, { icon = "open", keys = { "o" } })) end
		table.insert(actions, small("Copy ref", "copy" .. id, { icon = "copy", keys = { "y" } }))
		table.insert(children, toolbar(actions))
	end
	return ui.node("card", {
		key = key, selected = opts.selected, head = head,
		["end"] = (opts.parent_id or "main") .. "." .. key .. ".tools",
		tone = if t.severity == "blocking" and t.status ~= "resolved" then "error" elseif t.outdated then "warning" else "neutral",
		icon = if t.author == "agent" then "sparkle" else "message",
		role = if t.author == "agent" then "trv-card trv-agent" else "trv-card",
		actions = { click = "select" .. id },
	}, children)
end

function M.status_dock(opts: DockOpts): Node
	local c = opts.counts
	local function seg(key: string, text: string, tone: string?, icon: string?): Node
		return ui.node("seg", { key = key, text = text, tone = tone, icon = icon })
	end
	local segs = {
		seg("viewed", string.format("viewed %d/%d", c.files_viewed, c.files_total), nil, "list-checks"),
		seg("open", "open " .. c.open), seg("blocking", "blocking " .. c.blocking, if c.blocking > 0 then "error" else nil),
		seg("drafts", "drafts " .. c.drafts, if c.drafts > 0 then "accent" else nil),
		seg("waiting", "waiting " .. c.waiting, if c.waiting > 0 then "pending" else nil),
		seg("filter", "filter: " .. model.FILTER_LABELS[opts.filter]),
	}
	if opts.scope_label then table.insert(segs, seg("scope", opts.scope_label)) end
	local ask = opts.ask
	if ask then
		local failed = ask.status == "failed"
		local label = ask.msg or (if failed then "Ask not delivered" elseif ask.status == "sending" then "Sending…" else ask.status)
		table.insert(segs, ui.node("seg", {
			key = "ask", text = if failed and not opts.read_only then label .. " · Retry" else label,
			side = "right", priority = 1, tone = if failed then "error" elseif ask.status == "sending" then "pending" else nil,
			actions = if failed and not opts.read_only then { click = "retry_ask" } else nil,
		}))
	end
	local move = if opts.mode == "git" then "j/k move" else "j/k thread"
	local legend = move .. (if opts.read_only then " · ? help" else " · c comment · v viewed · s send · ? help")
	table.insert(segs, ui.node("seg", { key = "keys", side = "right", priority = -1, text = legend }))
	return ui.col({ ui.node("status", { key = "dock-status" }, segs) })
end

function M.help_layer(mode: "git" | "doc"): Node
	local sections: { Node } = {}
	local function row(keys: string, label: string): { Spans }
		return { { ui.span(keys, "key") }, label }
	end
	for _, group in model.help_rows(mode) do
		local rows: { { Spans } } = {}
		for _, r in group.rows do table.insert(rows, row(r.keys, r.doc)) end
		table.insert(sections, ui.section(group.group, { ui.kv(rows) }))
	end
	table.insert(sections, ui.section("Tern", { ui.kv({ row("⌘P", "Quick open"), row("⇧⌘F", "Search in files"), row("⇧⌘⏎", "Zoom pane") }) }))
	table.insert(sections, ui.node("row", { justify = "end" }, { small("Close", "help", { keys = { "escape" } }) }))
	local card = ui.card("Review keys", { ui.node("scroll", { max = { h = "24lines" } }, sections) }, { icon = "help" })
	return ui.col({ ui.node("overlay", { key = "help", anchor = "center", size = "md", modal = true }, { card }) })
end

return M
