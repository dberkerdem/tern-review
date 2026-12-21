# tern-review: requirements

What the product must do. How it does it: [ARCHITECTURE.md](ARCHITECTURE.md). Short overview: [README.md](README.md).

## 1. Purpose

Review documents and code inside Tern together with an agent. The reviewer reads, comments, and talks with the agent in threads under the text. Agents can also open threads through the CLI. Everything stays local on the machine.

How a review is started, pre-review summaries, review guides, reviewer personas, and opening an agent session beside the review belong to the surrounding workflow, not this product.

## 2. Deliverables

| Deliverable | Language | What it is |
|---|---|---|
| Tern plugin | Luau | Two review block types (document, code), commands, key overrides, help popup |
| `trv` CLI | Rust | Owns the central review database: checks and saves every change, streams changes to the plugin |
| Agent skill | `SKILL.md` | Teaches any agent how to take part in review threads with the CLI |

## 3. Review targets

| Target | Reviewed | Comment anchor | Built |
|---|---|---|---|
| `doc` | One file or an ordered list of files | file + quoted text + offset + file hash | First |
| `git` | A PR or branch, compared with its merge base by default; switch to Working tree, a commit, or Since last look | file + side (old/new) + line range (combined diff, working tree, or specific commit) | Second |

## 4. Functional requirements

MUST = first usable version of that target. SHOULD = later.

### 4.1 Core (both targets)

| ID | Requirement | Level |
|---|---|---|
| CORE-1 | Every reviewer comment and every agent thread has a short id (`c1`, `c2`, ...), unique within the review. | MUST |
| CORE-2 | Thread states: `draft`, `open`, `resolved`; plus an `outdated` flag when its anchor is gone. | MUST |
| CORE-3 | Severity per thread: `question` (default for new comments), `nit`, `blocking`. Cycle severity with `Tab` in a new-thread composer or `t` on a selected thread. | MUST |
| CORE-4 | Drafts: the reviewer writes comments and replies (`Enter` or `Esc` with text saves as a draft; `⇧Enter` adds a new line; `Esc` when empty leaves without writing), can edit or delete (`d`) them, then sends them as one round. | MUST |
| CORE-5 | Ask one thread now, without sending the other drafts. | MUST |
| CORE-6 | The agent replies in a thread with an outcome: `fixed`, `pushback`, or `question`, plus text. | MUST |
| CORE-7 | The reviewer can reply, resolve, and reopen. Only the reviewer resolves; agents reply. | MUST |
| CORE-8 | Anchors follow the text when it moves; a thread whose anchor is gone is outdated, and its last known text is still shown. | MUST |
| CORE-9 | Comments on a whole file and on the whole review. | MUST |
| CORE-10 | Several threads can wait for the agent at once (waiting = the last message is a sent reviewer message). Replies arrive through the database, not through the agent's chat output. | MUST |
| CORE-11 | Changes made by anyone (agent replies, new agent threads, edits to reviewed files, new commits) show in an open review within about 1 second, without a manual reload. | MUST |
| CORE-12 | Threads, drafts and viewed marks survive Tern, agent and machine restarts. | MUST |
| CORE-13 | Counts in the block title or header: open threads, blocking threads, unread replies, files viewed. | MUST |
| CORE-14 | Close a review as `approved` or `closed`; a closed review is read-only and can be reopened. | MUST |
| CORE-15 | Suggested change on a thread that the reviewer can apply in one step. | SHOULD |
| CORE-16 | A question reaches the agent once, even with Tern open in several windows; a failed ask shows as "not delivered" with a retry. | MUST |
| CORE-17 | Unread agent replies are marked, and the block shows a status Tern's inbox can see. | MUST |
| CORE-19 | Copy a thread reference (`rv_42#c5`) to paste anywhere. | MUST |

### 4.2 Agent threads

| ID | Requirement | Level |
|---|---|---|
| AGENT-1 | An agent can open threads before or during a review: anchor, severity, text, optional suggested change, optional source name, and optional idempotent key. | MUST |
| AGENT-2 | The CLI rejects a thread whose anchor does not exist or is ambiguous (file not in the review, lines not in the diff, quote not in the file or found more than once without an occurrence number). | MUST |
| AGENT-3 | Agent threads show as highlights where the reviewer reads, and as thread cards. | MUST |
| AGENT-4 | Once a thread has replies, its opening message is never edited; discussion happens in replies. An agent thread with the same `--key` and different content updates only while it has no replies. | MUST |

### 4.3 Document review (`doc`)

| ID | Requirement | Level |
|---|---|---|
| DOC-1 | Review one Markdown file or an ordered list of them. | MUST |
| DOC-2 | Markdown is shown formatted, Mermaid diagrams drawn. | MUST |
| DOC-3 | Inside the review block, mouse-select any span and press `c`; only that text becomes the quote. Keyboard annotating is DOC-9. | MUST |
| DOC-4 | When a file changes, each comment is found again by its quote; a comment whose quote is gone is outdated. | MUST |
| DOC-5 | The agent may edit the file to fix a thread, then reply `fixed`; the view shows the new text. | MUST |
| DOC-6 | Thread replies are readable next to the text they belong to. | MUST |
| DOC-7 | Plain text and config files. | SHOULD |
| DOC-8 | Mark a file of a document review as viewed. | MUST |
| DOC-9 | Annotate from Tern's own file block (formatted Markdown with a caret): select text with the mouse or ⇧⌘ + arrows, or select nothing, then press one shortcut; the thread gets exactly the selected text, or the caret's line. | MUST |
| DOC-10 | Review on first comment: commenting on a file that has no review creates the review, then the thread. Just opening or reading a file writes nothing. Outside git this works only when the setting for documents outside git is on. | MUST |
| DOC-11 | Threads show inline directly under the block of text they belong to, with all messages and an inline multi-line reply field. | MUST |

### 4.4 Code review (`git`)

| ID | Requirement | Level |
|---|---|---|
| GIT-1 | Switch between the combined branch diff, the working tree, an individual commit, and Since last look. | MUST |
| GIT-2 | Line-level diff: a line cursor (`j`/`k` or arrows) where `c` comments on the cursor line with nothing selected, `⇧↑`/`⇧↓` extend the range line by line, and mouse drag in the gutter selects lines on the old or new side. | MUST |
| GIT-3 | Mark one file or all files viewed in the current scope. A mark clears when that file's diff changes. | MUST |
| GIT-4 | New commits on the branch appear in the list; combined-diff threads re-anchor against the updated branch diff, and rewritten commits (rebase) keep their per-commit threads and viewed marks when their patch is the same. Works in linked worktrees. | MUST |
| GIT-5 | Unified view. | MUST |
| GIT-6 | Side-by-side view, with threads inline. | MUST |
| GIT-7 | Since last look shows only the changes after the reviewer's last look, or the full branch diff if there is none. | MUST |
| GIT-8 | A 5,000-line diff opens and scrolls without visible lag. | MUST |
| GIT-9 | The combined branch diff (`base..HEAD`, starting at the merge base) is the default. With no commits ahead of the base and local changes, open Working tree instead. The combined diff has its own line anchors and viewed marks, separate from per-commit anchors and marks. | MUST |
| GIT-10 | A resizable file tree shows per-file `+N/-M` counts, viewed checks, and open and unread thread badges. Viewed files fold in the diff and unfold on click or when their diff changes. `z` or Diff Options folds or expands all files. `Open` in a file header opens Tern's editor at the first changed line. | MUST |
| GIT-11 | Working-tree scope (staged, unstaged, and untracked changes before committing), with line comments that follow code across edits and into commits, and separate viewed marks. | MUST |

### 4.5 Tern integration

| ID | Requirement | Level |
|---|---|---|
| TERN-1 | Native Tern blocks: split, move, focus, close, and ⇧⌘⏎ zoom work as for any block. | MUST |
| TERN-2 | Tern's own shortcuts keep working in a review block (⇧⌘E, ⇧⌘G, palette, tabs). Review keys are plain keys Tern does not bind: `j`/`k` move (threads in doc, line cursor in git), `n`/`N` next/previous attention thread (agent-opened threads and reviewer threads with unread agent replies), `J`/`K` files, `u` next unviewed file (marking a file viewed with `v` auto-advances when viewed auto-fold is enabled), `b` toggle sidebar, `z` fold/expand all diff files, `[`/`]` commits, `x`/`X` collapse/expand one or all threads, `c` comment, `Enter` reply, `d` delete draft, `t` cycle severity, `r`/`R` resolve/reopen, `a` ask agent, `o` open in editor, `y` copy ref, `v` viewed, `s` send round, `f` filter, `h`/`?` help. | MUST |
| TERN-3 | ⌘P in a review block jumps to a file of the review; elsewhere it is Tern's normal ⌘P. | MUST |
| TERN-4 | ⇧⌘F from a review block searches the reviewed repo (git reviews). | MUST |
| TERN-5 | Find text inside a review (⌘F). | SHOULD |
| TERN-6 | Open a review with `tern open <review file>` from any shell or script, from a palette command (picker of the checkout's reviews), or with a shortcut. Opening a review that is already open focuses its block. | MUST |
| TERN-7 | Questions go to the agent working in the reviewed checkout; if there is none, start one there with `agent.default_command` (or Tern's default agent when empty). | MUST |
| TERN-8 | Open a thread's place in a normal Tern file block. | MUST |
| TERN-9 | Only review blocks can trigger agent asks; links printed by other programs cannot. | MUST |
| TERN-10 | A review can store an agent command (`--agent-command` or `trv review pin`), so other tools can route questions to their own agent. Without one, the default rules apply. | MUST |
| TERN-12 | Jump across agent-opened threads and reviewer threads with unread agent replies across files and commits (`n`/`N` and header buttons ↓/↑) with a counter (`agent 3/11`) and an unread badge when unread replies exist. Jumps follow reading order, unfold folded files, and mark the thread seen. In code and single- or multi-file document reviews, `b` toggles the Files / Threads sidebar. Clicking a thread jumps to its file, line, and commit where applicable. | MUST |
| TERN-13 | Filter threads by author, state, or severity (`all`, `agent only`, `open only`, `blocking only`). Jump keys skip hidden threads. | MUST |
| TERN-14 | In-block help popup (`h` or `?`) listing review keys grouped by action plus active Tern shortcuts. | MUST |
| TERN-15 | "Review this file" (⌥⌘R) opens the inline review beside the focused Markdown file block, creating the review if the file has none. | MUST |
| TERN-16 | Opt-in setting (off by default): every Markdown file opened in Tern shows the review view instead of Tern's editor; Tern's editor stays one key away. | SHOULD |
| TERN-17 | Collapse or expand the selected thread (`x`) or all threads (`X`); resolved threads start collapsed, and highlights stay visible while collapsed. | MUST |
| TERN-18 | Highlight colors by severity (blocking red, question amber, nit gray) and a separate color for resolved threads (green). Agent threads are underlined, the reviewer's are highlighted. Every mark also has a text badge, so color is never the only signal. Colors can be changed in the config. | MUST |
| TERN-19 | Each thread card has buttons for Resolve/Reopen, Ask and Collapse/Expand, doing the same as their keys. | MUST |
| TERN-20 | Use Tern's native controls, bundled Material file/folder icons (`mi-*`) in the file tree and headers, and `font = "sans"` for chrome, with monospace for code, SHAs, counts, and keys across both Light and Dark themes. Show one primary action (`Send round (N)` or `Approve`), a `Diff Options` / `View` menu (including review comments, Approve, and Close), segmented scope and filter tabs, a clickable `+` comment affordance on the focused diff cursor line, and a bottom `dock` for live agent delivery status, key hints, and confirmation strips (when approving with unviewed files remaining or closing without approval). Unified diffs use native primary-ink typography with word-level emphasis on paired modified lines; split diffs keep threads inline between chunks. | MUST |

### 4.6 CLI

| ID | Requirement | Level |
|---|---|---|
| CLI-1 | One short binary, `trv`, with no runtime dependencies (SQLite built in). The repo, crate and plugin keep the name `tern-review`. | MUST |
[:raw truncated at 12000 chars: lines 1-121 of 1-128 shown verbatim. Read on with /Users/dberkerdem/Playground/tern-review/REQUIREMENTS.md:122-128:raw.]
