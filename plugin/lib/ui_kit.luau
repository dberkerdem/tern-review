--!strict

local model = require("./model")
local act = require("./act")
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
	unread_total: number?,
	show_agent_nav: boolean?,
	menu_items: { any }?,
	menu_label: string?,
	sending: boolean?,
	-- An agent works on the open round.
	waiting_agent: boolean?,
}

type TreeOpts = { active_path: string?, open_dirs: { [string]: boolean }, key: string?, parent_id: string? }
type ThreadListOpts = { selected: string?, colors: { [string]: string }, key: string?, parent_id: string? }
type ComposerOpts = {
	title: string, anchor_label: string, text: string, severity: string?, show_severity: boolean, key: string?, quote: string?, show_anchor: boolean?,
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
	mode: "git" | "doc", read_only: boolean, confirm: Node?, agent_command: string?,
}
export type EmptyOpts = {
	icon: string?, title: string, text: string?, action_label: string?, action_id: string?,
	variant: ("center" | "inline")?, frame: boolean?, key: string?, tone: string?,
}
export type ConfirmOpts = {
	title: string, text: string?, confirm_label: string, confirm_action: string,
	cancel_action: string?, tone: string?, key: string?,
}
export type FileHeaderOpts = {
	path: string, old_path: string?, status: string?, additions: number?, deletions: number?,
	thread_count: number?, viewed: boolean, folded: boolean?, foldable: boolean?,
	full_file: boolean?, compact: boolean?, pager: { index: number, total: number }?,
	read_only: boolean, icon: string?, key: string?,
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
	elseif c.waiting > 0 and (opts.sending or opts.waiting_agent) then
		return ui.button(string.format("Waiting (%d)", c.waiting), { variant = "default", busy = true, actions = send })
	elseif c.waiting > 0 then
		return ui.button(string.format("Ask agent (%d)", c.waiting), { variant = "default", icon = "send", keys = { "s" }, actions = send })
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
	local unread = opts.unread_total or 0
	if unread > 0 then
		table.insert(right, M.keyed(ui.badge(tostring(unread) .. " new", "accent"), "unread-count", {
			title = "Jump to unread agent reply (n)",
			actions = { click = "agent_next" },
		}))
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

function M.sidebar_tabs(active: "files" | "threads", file_count: number, thread_count: number): Node
	return ui.node("tabs", {
		key = "side-tab", variant = "segmented", active = active,
		items = {
			{ id = "files", label = "Files", badge = tostring(file_count) },
			{ id = "threads", label = "Threads", badge = tostring(thread_count) },
		},
	})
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
				icon = model.folder_icon(f.name, open)
			elseif file then
				icon = model.file_icon(file.path)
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
	if opts.show_anchor and opts.anchor_label ~= "" then
		table.insert(children, ui.text({ ui.span(opts.anchor_label, "strong") }))
	end
	if opts.show_severity then
		local items = {}
		for _, severity in model.SEVERITIES do
			table.insert(items, { id = severity, label = severity })
		end
		table.insert(children, ui.node("tabs", { key = "severity", variant = "segmented", items = items, active = opts.severity or "question", title = "Cycle severity (Tab)" }))
	end
	if opts.quote and opts.quote ~= "" then
		table.insert(children, ui.text({ ui.span("Quoted text", "muted") }))
		table.insert(children, ui.node("scroll", { max = { h = "8lines" } }, { ui.code(opts.quote) }))
	end
	table.insert(children, ui.node("editor", {
		key = "field", text = opts.text, cursor = model.utf16_len(opts.text), maxLines = 8,
		placeholder = "Write feedback… (Enter saves draft, ⇧Enter newline, Esc cancels)",
	}))
	local hint = if opts.show_severity then "Enter save · ⇧Enter newline · Tab severity · Esc cancel" else "Enter save · ⇧Enter newline · Esc cancel"
	table.insert(children, ui.node("row", { justify = "between", align = "center", gap = "sm", wrap = true }, {
		ui.text({ ui.span(hint, "muted") }),
		toolbar({ small("Cancel", "cancel_compose"), small("Save draft", "save_compose", { variant = "primary", keys = { "enter" } }) }),
	}))
	return ui.card(opts.title, children, {
		key = opts.key or "compose",
		tone = "accent",
		icon = "pen",
		meta = if opts.show_anchor then nil else opts.anchor_label,
	})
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

local function thread_icon(t: model.Thread): string
	return if t.status == "resolved" then "check" elseif t.author == "agent" then "sparkle" else "message"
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
	local last_msg = t.messages[#t.messages]
	local tools = { small("", "collapse" .. id, {
		icon = if opts.collapsed then "chev-r" else "chev", title = if opts.collapsed then "Expand thread" else "Collapse thread",
	}) }
	if not opts.read_only then
		if t.status == "open" then
			local fixed = last_msg and last_msg.author == "agent" and last_msg.outcome == "fixed"
			table.insert(tools, small("Resolve", "resolve" .. id, {
				icon = "check",
				tone = if fixed then "success" else nil,
				variant = if fixed and opts.selected then "default" else "quiet",
			}))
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
		if #t.messages == 1 then
			local m = t.messages[1]
			if m.outcome then
				table.insert(children, ui.node("col", { key = m.id, gap = "xs" }, {
					toolbar({ ui.badge(m.outcome, OUTCOME_TONES[m.outcome] or "neutral") }),
					ui.md(m.body, { run = false }),
				}))
			else
				table.insert(children, M.keyed(ui.md(m.body, { run = false }), m.id))
			end
		elseif #t.messages > 1 then
			local msg_nodes: { Node } = {}
			for _, m in t.messages do
				local by = if m.author == "agent" then (t.source or "Agent") else "You"
				local author_label = { ui.span(by, "strong") }
				if type(m.round) == "number" then
					table.insert(author_label, ui.span(" · r" .. tostring(m.round), "muted mono"))
				end
				local labels = { ui.text(author_label) }
				if m.outcome then table.insert(labels, ui.badge(m.outcome, OUTCOME_TONES[m.outcome] or "neutral")) end
				if m.draft then table.insert(labels, ui.badge("Draft", "accent")) end
				table.insert(msg_nodes, ui.node("col", { key = m.id, gap = "xs" }, { toolbar(labels), ui.md(m.body, { run = false }) }))
			end
			table.insert(children, ui.node("col", { key = "msgs", gap = "sm" }, msg_nodes))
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
			end
			if last_msg and last_msg.draft then
				table.insert(actions, small("Edit", "edit" .. id, { icon = "pen" }))
				table.insert(actions, small("Delete", "delete" .. id, { icon = "trash", keys = { "d" }, variant = "quiet" }))
			end
			table.insert(actions, small("", "severity" .. id, { icon = "sliders", title = "Cycle severity (t)" }))
		end
		if t.anchor.path then
			table.insert(actions, small("", "open" .. id, { icon = "open", title = "Open in editor (o)" }))
		end
		table.insert(actions, small("", "copy" .. id, { icon = "copy", title = "Copy reference (y)" }))
		table.insert(children, toolbar(actions))
	end
	local menu_items: { any } = {}
	if not opts.read_only then
		table.insert(menu_items, { id = "severity" .. id, label = "Cycle severity", icon = "sliders", keys = { "t" } })
		if t.status == "open" and not t.waiting then
			table.insert(menu_items, { id = "ask" .. id, label = "Ask agent", icon = "send", keys = { "a" } })
		end
	end
	if t.anchor.path then
		table.insert(menu_items, { id = "open" .. id, label = "Open in editor", icon = "open", keys = { "o" } })
	end
	table.insert(menu_items, { id = "copy" .. id, label = "Copy reference", icon = "copy", keys = { "y" } })
	return ui.node("card", {
		key = key, selected = opts.selected, head = head,
		["end"] = (opts.parent_id or "main") .. "." .. key .. ".tools",
		tone = if t.severity == "blocking" and t.status ~= "resolved" then "error" elseif t.outdated then "warning" else "neutral",
		icon = thread_icon(t),
		role = if t.author == "agent" then "trv-card trv-agent" else "trv-card",
		actions = { click = "select" .. id, menu = menu_items },
	}, children)
end

function M.viewed_meter(viewed: number, total: number, next_action: string?, filter_opts: { only_unviewed: boolean, action: string }?): Node
	local done = total > 0 and viewed >= total
	local buttons: { Node } = {}
	if filter_opts then
		table.insert(buttons, small("", filter_opts.action, {
			icon = "eye-off",
			on = filter_opts.only_unviewed,
			title = if filter_opts.only_unviewed then "Show all files" else "Hide viewed files",
		}))
	end
	if next_action and viewed < total then
		table.insert(buttons, small("", next_action, {
			icon = "arrow-down",
			keys = { "u" },
			title = "Next unviewed file (u)",
		}))
	end
	return ui.node("col", { key = "progress", gap = "xs", role = "trv-progress" }, {
		ui.node("row", { justify = "between", align = "center", gap = "xs", wrap = false }, {
			M.keyed(ui.text({ ui.span(string.format("%d/%d", viewed, total), if done then "success mono" else "muted mono") }),
				"viewed-label", { role = "trv-count" }),
			ui.node("row", { align = "center", gap = "xs", wrap = false }, buttons),
		}),
		ui.node("meter", {
			key = "viewed-meter",
			value = if total > 0 then viewed / total else 0,
			style = "bar",
			size = "sm",
			tone = if done then "success" else "accent",
		}),
	})
end

function M.loading_state(text: string): Node
	return ui.node("shimmer", { key = "state", text = text })
end

function M.error_state(title: string, err: string, retry_action: string?): Node
	local retry = retry_action or "refresh"
	return ui.card(title, {
		ui.code(err),
		ui.node("row", { justify = "end" }, {
			small("Retry", retry, { icon = "repeat", variant = "default" }),
		}),
	}, { key = "state", icon = "warn", tone = "error" })
end

function M.empty_state(opts: EmptyOpts): Node
	local kids: { Node } = {}
	if opts.action_label and opts.action_id then
		local inline = opts.variant == "inline"
		table.insert(kids, ui.button(opts.action_label, {
			variant = if inline then "quiet" else "default",
			size = if inline then "sm" else "md",
			actions = { click = opts.action_id },
		}))
	end
	return ui.node("empty", {
		key = opts.key or "state",
		icon = opts.icon,
		title = opts.title,
		text = opts.text,
		variant = opts.variant or "center",
		frame = opts.frame,
		tone = opts.tone,
	}, kids)
end

function M.thread_list(threads: { model.Thread }, opts: ThreadListOpts): Node
	if #threads == 0 then
		return M.empty_state({
			variant = "inline", icon = "message", title = "No threads", text = "Select lines and press c to comment.",
		})
	end
	local key = opts.key or "threads"
	local items: { Node } = {}
	for _, t in threads do
		local label: { Span } = {
			ui.span(t.id, "strong mono"),
			ui.span(" · " .. t.severity, model.tone(t, opts.colors)),
		}
		if t.unread > 0 then
			table.insert(label, ui.span(" · new", "accent"))
		elseif t.status == "draft" then
			table.insert(label, ui.span(" · draft", "muted"))
		end
		table.insert(items, ui.node("item", {
			key = "thread:" .. t.id,
			icon = thread_icon(t),
			label = label,
			value = { ui.span(model.short_location(t.anchor), "muted mono") },
			title = (t.anchor.path or "review") .. " · " .. model.summary(t),
		}))
	end
	local selected = if opts.selected then (opts.parent_id or "main") .. "." .. key .. ".thread:" .. opts.selected else nil
	return ui.node("list", { key = key, selected = selected }, items)
end

function M.ready_banner(action_id: string): Node
	return ui.node("empty", {
		key = "ready",
		variant = "inline",
		frame = true,
		icon = "check",
		tone = "success",
		title = "All files reviewed",
		text = "No open or blocking threads remain.",
	}, {
		small("Approve", action_id, { icon = "check", variant = "primary" }),
	})
end

function M.confirm_strip(opts: ConfirmOpts): Node
	local children: { Node } = {}
	if opts.text and opts.text ~= "" then
		table.insert(children, ui.text({ ui.span(opts.text, "muted") }))
	end
	table.insert(children, ui.node("row", { justify = "end", align = "center", gap = "sm" }, {
		small("Cancel", opts.cancel_action or "cancel_confirm", { keys = { "esc" }, variant = "quiet" }),
		small(opts.confirm_label, opts.confirm_action, {
			keys = { "enter" },
			variant = if opts.tone == "error" then "danger" else "primary",
		}),
	}))
	return ui.card(opts.title, children, {
		key = opts.key or "confirm",
		tone = opts.tone or "warning",
		icon = "warn",
	})
end

local function file_status_badge(status: string): Node
	if status == "added" or status == "A" then
		return ui.badge("A", "success")
	elseif status == "deleted" or status == "D" then
		return ui.badge("D", "error")
	elseif status == "renamed" or status == "R" then
		return ui.badge("R", "info")
	end
	return ui.badge("M", "warning")
end

function M.file_header(opts: FileHeaderOpts): Node
	local left: { Node } = {}
	if opts.foldable then
		local folded = opts.folded == true
		table.insert(left, small("", "fold_file=" .. opts.path, {
			icon = if folded then "chev-r" else "chev",
			title = if folded then "Expand file" else "Fold file",
		}))
	end
	if opts.status then
		table.insert(left, file_status_badge(opts.status))
	end
	table.insert(left, ui.node("icon", { name = opts.icon or model.file_icon(opts.path), tone = "muted" }))
	local label = if opts.old_path and opts.old_path ~= opts.path then (opts.old_path .. " → " .. opts.path) else opts.path
	table.insert(left, M.keyed(ui.text({ ui.span(label, "mono strong") }), "path", {
		role = "trv-file-path", title = label,
	}))
	if opts.additions and opts.additions > 0 then
		table.insert(left, M.keyed(ui.text({ ui.span("+" .. tostring(opts.additions), "success mono") }),
			"additions", { role = "trv-count" }))
	end
	if opts.deletions and opts.deletions > 0 then
		table.insert(left, M.keyed(ui.text({ ui.span("-" .. tostring(opts.deletions), "error mono") }),
			"deletions", { role = "trv-count" }))
	end
	if opts.thread_count and opts.thread_count > 0 then
		table.insert(left, ui.badge(tostring(opts.thread_count), "accent"))
	end

	local right: { Node } = {}
	local pager = opts.pager
	if pager and pager.total > 1 then
		table.insert(right, small("", "prev_file", { icon = "arrow-left", title = "Previous file (K)" }))
		table.insert(right, M.keyed(ui.text({ ui.span(string.format("%d/%d", pager.index, pager.total), "muted mono") }),
			"file-count", { role = "trv-count" }))
		table.insert(right, small("", "next_file", { icon = "arrow-right", title = "Next file (J)" }))
	end
	local menu_items: { any } = {}
	local open_file = "open_file=" .. opts.path
	local toggle_viewed = "toggle_viewed=" .. opts.path
	if not opts.read_only then
		local file_comment = "file_comment=" .. opts.path
		table.insert(menu_items, {
			id = toggle_viewed, label = if opts.viewed then "Unmark viewed" else "Mark viewed", icon = "check", keys = { "v" },
		})
		table.insert(menu_items, { id = file_comment, label = "Comment on file", icon = "message", keys = { "C" } })
		table.insert(right, small("", file_comment, {
			icon = "message",
			title = "Comment on file (C)",
		}))
	end
	table.insert(menu_items, { id = open_file, label = "Open in editor", icon = "open", keys = { "o" } })
	table.insert(right, small("", open_file, {
		icon = "open",
		title = "Open in editor (o)",
	}))
	if opts.full_file ~= nil then
		table.insert(menu_items, { id = "toggle_full_file", label = "Full file context", checked = opts.full_file, keys = { "w" } })
		table.insert(right, small(if opts.compact then "" else "Full file", "toggle_full_file", {
			icon = "expand",
			on = opts.full_file,
			title = "Show entire file with diffs inline (w)",
		}))
	end
	table.insert(menu_items, "-")
	table.insert(menu_items, { id = "copy_path=" .. opts.path, label = "Copy file path", icon = "copy" })
	if not opts.read_only then
		table.insert(right, small("Viewed", toggle_viewed, {
			icon = "check",
			on = opts.viewed,
		}))
	elseif opts.viewed then
		table.insert(right, ui.badge("Viewed", "success"))
	end

	return ui.node("row", {
		key = opts.key or "h",
		role = "trv-file-head",
		actions = { menu = menu_items },
		wrap = false,
		justify = "between",
		align = "center",
		gap = "sm",
	}, {
		ui.node("row", { role = "trv-file-left", gap = "sm", align = "center", wrap = false }, left),
		ui.node("row", { role = "trv-file-right", gap = "xs", align = "center", wrap = false }, right),
	})
end

function M.copy_path(cx: BlockCx, path: string)
	cx:copy(path)
	cx:toast("info", "Copied " .. path)
end

function M.mark_all_read(cx: BlockCx, rv: string, threads: { model.Thread }, done: () -> ())
	local i = 0
	local function mark_next()
		while i < #threads do
			i += 1
			local t = threads[i]
			if t.unread > 0 then
				act.write(cx, { "thread", "seen", rv, t.id }, nil, mark_next)
				return
			end
		end
		done()
	end
	mark_next()
end

function M.pin_agent_url(pane: number, rv: string?, command: any): string
	local cur = if type(command) == "string" then command else ""
	local encoded = string.gsub(cur, "[^%w%-%._~]", function(c)
		return string.format("%%%02X", string.byte(c))
	end)
	return "tern-review://pin?pane=" .. tostring(pane) .. "&rv=" .. (rv or "") .. "&cur=" .. encoded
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
			side = "right", priority = 1,
			tone = if failed then "error" elseif ask.status == "blocked" then "warning" elseif ask.status == "sending" then "pending" else nil,
			actions = if failed and not opts.read_only then { click = "retry_ask" } else nil,
		}))
	end
	local command = opts.agent_command
	if command and command ~= "" then
		local executable = string.match(command, "%S+") or command
		local short = string.match(executable, "([^/\\]+)$") or executable
		table.insert(segs, ui.node("seg", {
			key = "pinned-agent", icon = "terminal", text = "agent: " .. short,
			side = "right", priority = 0, title = "Pinned agent: " .. command .. " (click to change)",
			actions = if not opts.read_only then { click = "pin_agent" } else nil,
		}))
	end
	local move = if opts.mode == "git" then "j/k move" else "j/k thread"
	local legend = move .. (if opts.read_only then " · ? help" else " · c comment · v viewed · u next · s send · ? help")
	table.insert(segs, ui.node("seg", { key = "keys", side = "right", priority = -1, text = legend }))
	local nodes: { Node } = {}
	if opts.confirm then
		table.insert(nodes, opts.confirm)
	end
	table.insert(nodes, ui.node("status", { key = "dock-status" }, segs))
	return ui.col(nodes)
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
	table.insert(sections, ui.section("Tern", { ui.kv({
		row("⌘P", "Quick open"),
		row("⇧⌘F", "Search in files"),
		row("⇧⌘⏎", "Zoom pane"),
		row("⌃⌥⌘C", "Comment from any file"),
		row("⌘K", "All review commands (rebindable in Settings)"),
	}) }))
	table.insert(sections, ui.node("row", { justify = "end" }, { small("Close", "help", { keys = { "escape" } }) }))
	local card = ui.card("Review keys", { ui.node("scroll", { max = { h = "24lines" } }, sections) }, { icon = "help" })
	return ui.col({ ui.node("overlay", { key = "help", anchor = "center", size = "md", modal = true }, { card }) })
end

return M
