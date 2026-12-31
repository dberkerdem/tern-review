# tern-review

A Tern plugin for human/agent review conversations on documents and code. You read, you comment, the agent answers under your comment. Everything stays local on your machine.

Details: [REQUIREMENTS.md](REQUIREMENTS.md) (what), [ARCHITECTURE.md](ARCHITECTURE.md) (how), [CLI.md](CLI.md) (CLI contract).

```mermaid
flowchart LR
    Agent -->|optional: open threads with trv thread add| DB[("reviews.db in DATA")]
    You -->|read, comment, resolve| Block[Tern review block]
    Block <--> DB
    Block -->|"answer thread c3"| Agent
    Agent -->|reply: fixed / pushback / question| DB
```

## Install

Needs Tern (see [which version](#tern-versions)), `git`, and (to build from source) a Rust toolchain.

1. **The `trv` CLI.** Download the archive for your system from the releases page and put `trv` on your `PATH`, or install it from the repository root:

   ```sh
   cargo install --locked --path cli/crates/trv-cli
   ```

2. **The Tern plugin.** From the repository root:

   ```sh
   tern plugin link ./plugin
   ```

   On Tern 1.0.7 and older, a linked checkout loses the plugin after a pull. Upgrade Tern to 1.0.8 before pulling, or keep the linked checkout on `v0.2.0` (`35bbe087`) for Tern 1.0.3-1.0.7.

   The plugin finds `trv` through your login shell's `PATH`. If it cannot, write `{"cli_path": "/full/path/to/trv"}` to `kv.json` in the plugin's data folder (macOS: `~/Library/Application Support/Tern/plugin-data/tern-review/`).

3. **The agent skill.** Put it where your coding agent reads skills, for example:

   ```sh
   mkdir -p ~/.agents/skills/tern-review
   trv skill print --text > ~/.agents/skills/tern-review/SKILL.md
   ```

Check it works: in Tern, open a Markdown file of any git repo and press ⌥⌘R.

## What it does

### Two kinds of review

| Kind | You review | You comment on |
|---|---|---|
| Document | One or more files, Markdown drawn with Mermaid diagrams | Selected text |
| Code | All changes (`base..HEAD`) by default, plus Working tree (uncommitted + untracked), per-commit, and Since last look views | One line or a range of lines in the diff |

Document review comes first; code review second.

### Reading threads in Tern's Review changes

In Tern 1.0.8 and later, **Review changes** shows the latest message of each matching `trv` thread under its line, and a count beside the file. The count is tinted by the most severe matching thread: blocking red, question amber, otherwise the default color. Notes follow their exact quoted line while Tern can match it, and show **Outdated** when it cannot. Click the note or move to it and press Enter to open the full thread in the plugin. Reading the native diff creates no review. Tern's own comment keys and review chip keep their usual behavior.

- Commit notes match the full commit id. Branch notes match the branch name and tip commit. With an automatic base only new-side lines can be verified; old-side lines require the same explicit base.
- On the unstaged diff, new lines are the files on disk. Old lines match `trv` only in files with nothing staged. Notes carry their last anchored line's display text as Tern's quote: one trailing CR removed, tabs expanded to four-column stops, and lines over 4096 bytes without a quote. Tern follows the quote when lines move and shows Outdated when the line is gone; a long line without a quote is placed by line number after the next refresh.
- Outdated line notes stay visible as Outdated while their file is in the current diff and count beside it. Threads that are neither verified nor outdated, and file-only and review-wide threads, are omitted from both notes and counts. Staged diffs and arbitrary commit ranges have no overlay. The full review remains available from **Review: open…**, including drafts, replies, rounds and other scopes.
- Tern accepts 256 notes and 512 file counts per view. A notice tells you when there's more in the full review.

### Threads with the agent

- Every reviewer comment and every agent thread has a short id (`c1`, `c2`, ...).
- Press `Tab` while writing a new thread to cycle severity (`question`, `nit`, `blocking`). Save several comments as drafts and send them as one round, or ask about one thread right away.
- The agent answers each thread with `fixed` (changed the code or doc), `pushback` (disagrees, says why) or `question`.
- You reply, resolve, or reopen. Only you resolve; agents reply.
- When the code or text moves, threads follow it. A thread whose text is gone is marked outdated.
- Threads survive Tern and agent restarts.

### Reading and navigation

- Colors: blocking red, question amber, nit gray, resolved green. Agent threads are underlined, yours are highlighted, and every mark has a badge (`c2 · agent · blocking`). Change them in `config.toml` under `[colors]`.
- In code reviews, click the toolbar buttons beside the scope tabs to switch between **Unified** and **Side-by-side** diffs or between **One file** and **All files** (`m`).
- Press `b` to toggle the **Files | Threads** sidebar in code or document reviews, even for a single document. Click a thread to jump to its file and line, switching commits if needed.
- Each file has one frame around its header, content or diff, and inline comments. Fold the file to show just the header.
- Code reviews show **One file** by default. Use the pager or `J`/`K` to switch files. Toggle **Full file** (`w`) to see changes inline and comment on unchanged lines.
- Unified and side-by-side diffs use Tern's native Tree-Sitter syntax highlighting and word-level emphasis in both **Hunk** and **Full file** views. Click any line directly to move the cursor, or drag-select text and press `c` to comment on the selected lines.
- Use `F7`/`⇧F7` to jump to the next/previous change block in the file, especially in **Full file** mode. Use `F12` (go to definition), `⇧F12` (find references), and `i` (hover) directly inside code reviews once the read-only `lsp` capability is approved in Settings › Plugins, or press `o` to open the focused line in Tern's editor beside the review.
- Review commands are block-scoped in Tern: they appear in the Command Palette (`⌘K`) only while a review block is focused, pause while typing in a composer, and can be rebound in Settings › Keyboard.
- In code reviews, `z` or **Diff Options** folds or expands all files. Click **Open** in a file header to open Tern's editor at the first changed line.
- In code and multi-document reviews, click **Unviewed only** beside the sidebar progress bar to hide viewed files in the tree. In code reviews, viewed files fold automatically and unfold on click or when their diff changes.
- Each thread card has Resolve/Reopen, Ask and Collapse buttons; the keys do the same.
- Inline thread cards directly under the text they belong to (resolved threads start collapsed); plain keys: `j`/`k` move (threads in docs, line cursor in diffs, with a clickable `+` button on the cursor line), `⇧↑`/`⇧↓` extend line selection in diffs, `n`/`N` next/previous agent thread or unread agent reply across files and commits (with header buttons, an `agent 3/11` counter, and an unread badge), `x`/`X` collapse/expand one or all threads, `J`/`K` files, `u` next unviewed file, `b` toggle sidebar, `[`/`]` commits, `c` comment on selection, `Enter` focus reply field (`Enter` or `Esc` with text saves a draft; `⇧Enter` new line; `d` deletes a draft), `t` cycle severity (new comments start as `question`), `r`/`R` resolve/reopen, `a` ask agent, `o` open in editor, `y` copy ref, `f` filter (`all`, `agent`, `open`, `blocking`), `v` mark viewed, `s` send round, `h`/`?` help popup.
- Mark a file viewed; the mark clears if the file changes.
- Images, PDFs, audio and video: review one as a document (file comments only); changed ones in a code review show old and new side by side.
- Text files that are not Markdown show as code, 50 lines per block.
- Live updates: agent replies, edits to the document, and new commits show up without reloading.

### Tern integration

- Tern's own shortcuts keep working (⇧⌘E, ⇧⌘G, ⇧⌘⏎ zoom, palette, tabs).
- ⌘P inside a review jumps to a file of the review; outside, it works as usual.
- ⇧⌘F searches the reviewed repo.
- Open a review from the palette, a shortcut, or `tern open <repo>/.tern-review/rv_42.review` from any script.
- Start a code review from the palette (⌘K, "Review: start code review"): it compares the focused pane's branch with the default base, asks for a base when there is none, and reuses an open review of that branch.
- Questions go to the agent working in the repo by default. To pin a command for this review, choose **Pin agent…** in **Diff Options** or **View**, use **Review: pin agent...** in the palette, or run `trv review pin rv_42 --command my-agent`. The dock shows the pinned agent. Submit an empty command to clear the pin.
- After you send a round, the review follows the agent that got it: "waiting for the agent", "agent needs your input", then how it ended, such as "agent finished: 3 of 4 threads answered". Press `⇧S` to stop that agent. If omp is showing a subagent, sending a round or pressing `⇧S` goes back to the main session first; the subagent keeps running.
- If Tern cannot deliver a round, the dock says **Round not delivered** with a **Retry** action. Press `s` or click **Retry** to send it again; the plugin never retries on its own.
- Annotate a local Markdown file right after opening it in Tern: select text (or not) and press **⌃⌥⌘C**. The first comment creates the review; just reading writes nothing. The two file shortcuts only apply in file blocks. Remote files stay in Tern's editor.
- Comment from Tern's own Git view: in **Review changes**, right-click picked lines and choose **Comment in tern-review**, or focus the review block and press **⌃⌥⌘C**. The matching review opens with a new-comment composer showing the exact file, side, line span and quoted text; nothing is saved until Enter. On success, Tern's Review changes overlay closes to reveal and focus the composer; a refusal leaves the overlay and picked lines untouched. Tern does not report gaps in picked lines, so a split pick becomes the whole span from the first to the last picked line. Staged and range views, ambiguous reviews and changed diffs are refused.
- **⌥⌘R** ("Review this file") opens the inline review beside the file, creating it if needed.
- Want every Markdown file to open in the review view? `trv config set review.open_markdown true` (off by default). Press `o` there to get Tern's editor.

### Where reviews live

- All reviews of all checkouts live in one central SQLite database, `reviews.db`, inside Tern's per-plugin data folder (macOS: `~/Library/Application Support/Tern/plugin-data/tern-review/`). Move it with `store.path` in `config.toml`.
- Each checkout keeps only a tiny pointer file `<repo>/.tern-review/rv_42.review` (`{"v":1,"id":42}`), hidden from git via `info/exclude`, so `tern open` places the block in the repo and ⇧⌘F searches it.
- Documents outside git work too. Their pointer files live in `DATA/docs/`; nothing is written next to the document. `trv config set docs.outside_git false` turns this off.
- Deleting a worktree leaves its reviews in `reviews.db`; reads mark them `"orphaned": true`.
- Cleanup is always explicit: `trv prune --keep 30d` (removes old approved/closed and old orphaned reviews) and `trv review rm RV`. Both support `--dry-run`.

Note: `git clean -fdX` and `git stash --all` remove or move the `.tern-review/` pointer file because it is ignored, though the review itself stays in `reviews.db`.

### Workflow examples

**Pre-review by an agent.** `tern-review` has no built-in pre-review flow. A workflow can do one by telling any agent to open threads before the human reads:

```sh
trv review create --base origin/main
# Agent inspects the diff and opens threads (omit --sha for the combined branch diff, or pass --sha <commit>):
trv thread add rv_42 --key null-check-login --file src/auth.rs \
    --side new --lines 40-44 --severity blocking --source reviewer-agent \
    --body "login() unwraps a missing user"
# Human opens the review in Tern:
tern open .tern-review/rv_42.review
```

**Optional cleanup hook.** If you use Worktrunk, a `post-remove` hook can run `trv prune --keep 30d` after removing a worktree.

### Requirements on `PATH`

The plugin needs `git` on the `PATH` that Tern's daemon sees (`trv` runs it), and finds `trv` itself through the login shell or its `cli_path` setting. Neither the plugin nor `trv` runs `tern`; a script or agent opens a review with `tern open <repo>/.tern-review/rv_42.review`.

### Tern versions

| Tern | Plugin commit that works |
|---|---|
| 1.0.1 | `8f6a7d4` or older |
| 1.0.2 (`2d7f515`) | `d137796` for review blocks and agent controls; no native Git notes |
| 1.0.3 (`8055aad39`) | `v0.2.0` (`35bbe087`): review blocks, native Git notes, file-only shortcuts and agent delivery status |
| 1.0.4 (`9f6b5a5ca59`) | Same as `v0.2.0` (`35bbe087`) |
| 1.0.5 (`84aa0507dc7`) | Same as `v0.2.0` (`35bbe087`), with refreshed API types and native badge/typed-event fixes |
| 1.0.6 (`d6485d8bb7d`) | Same as `v0.2.0` (`35bbe087`), with refreshed API comments |
| 1.0.7 (`e66a2e03e39`) | Same as `v0.2.0` (`35bbe087`), with refreshed API comments |
| 1.0.8 (`17a8e817a18`) | Current plugin: notes follow exact quoted lines, file badges carry severity tones, and `plugin/tern.d.luau` is refreshed |

The current plugin needs **Tern 1.0.8 or later**; `plugin/plugin.toml` sets `min_tern_version = "1.0.8"`, so Tern 1.0.7 and older refuse to load it.

| The plugin uses | Since | In Tern 1.0.1 |
|---|---|---|
| Own icons | [#91](https://github.com/stencil-hq/tern/pull/91) | yes |
| `agent_finished`, `agent_state` and `pane_closed` events | before 1.0.1 | yes |
| Clickable diff lines | [#249](https://github.com/stencil-hq/tern/pull/249) | no |
| Commands and keys scoped to a review block | [#259](https://github.com/stencil-hq/tern/pull/259) | no |
| Language server queries (`lsp`) | [#264](https://github.com/stencil-hq/tern/pull/264) | no |
| Commands scoped to a file block | [#330](https://github.com/stencil-hq/tern/pull/330) | no |
| Native Git review notes and badges | [#335](https://github.com/stencil-hq/tern/pull/335), [#355](https://github.com/stencil-hq/tern/pull/355) | no |
| Review and repository changes | [#357](https://github.com/stencil-hq/tern/pull/357), [#358](https://github.com/stencil-hq/tern/pull/358) | no |
| Agent delivery errors (`AgentBlock.delivery_error`) | before 1.0.1 | yes |

`plugin/tern.d.luau` is Tern's own list of the plugin API, generated by Tern 1.0.8 (`17a8e817a18`). The plugin needs Tern 1.0.8 or later at run time. It is used only to check the code; Tern provides the API at run time. To use a newer Tern feature, run that Tern's `tern plugin types .`, then update this section in the same commit.

## What ships

| Part | Language | Job |
|---|---|---|
| Tern plugin | Luau | The review screen |
| `trv` CLI | Rust | Saves and checks everything (one central SQLite database `reviews.db`), watches for changes. Agent friendly: JSON by default when piped, stable exit codes, `trv schema`. See [CLI.md](CLI.md). |
| Agent skill | `SKILL.md` | Teaches any coding agent how to take part in review threads with the CLI |

## What it does not do

- Post comments to GitHub.
- Show stacked PRs.
- Rate agent threads (thumbs up/down).
- Decide when or how a review starts, write pre-review summaries, keep reviewer personas, or start an agent session beside the review: that is up to you, a script, or a workflow tool.
- Send anything over the network.

## License

MIT.
