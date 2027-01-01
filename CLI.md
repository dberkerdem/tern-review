# trv: CLI design

`trv` is the command-line interface of tern-review. The repo, crate and Tern plugin keep the name `tern-review`; the binary is `trv` (short for "tern review"; checked free on a typical macOS `PATH`, and `tr`, `rev`, `rv` were rejected: two are core tools, one is a known Ruby tool).

Agents, scripts, other tools and the Tern plugin all use the same CLI. Every feature works through it, without a UI and without prompts.

## 1. Rules

Each rule lives in `docs/rules/<name>.md` with **Rule**, **Why** and **Enforced by**; every rule ships with its check (a test, a Clippy ban, or a line in `scripts/check-rules.sh`).

| Rule | Enforced by |
|---|---|
| Every feature is fully usable through `trv`: create, read, update, delete, inspect. | Review checklist; plugin calls only `trv` |
| Grammar is `trv <noun> <verb> [args] [--flags]`; nouns singular, verbs from the fixed list (section 2). | Test over the clap tree |
| JSON when stdout is not a terminal; `--json` / `--text` force one. | Integration test |
| One contract crate holds exit codes, error kinds, payloads, enums and the settings catalog. No raw exit numbers or `std::process::exit` elsewhere. | Clippy ban, `check-rules.sh` |
| `trv schema` is generated from the clap tree and the contract crate, never written by hand. | Test compares schema with clap |
| No prompts, no TTY needs. Destructive commands are explicit about their target and support `--dry-run`. | `check-rules.sh` bans prompt crates |
| No hidden side effects: a command does what its name says and nothing else (no cleanup or migration on unrelated commands, except opening an older database, which migrates it forward). | Review checklist |
| Every error has a kind, an exit code and, when there is an obvious next step, a hint naming a real command. | Test: every hint's command exists |
| Lists are ordered (explicit `ORDER BY`) and paginated (`--limit`, `--cursor`). | Test |
| `trv schema` is the only command reference for agents. `SKILL.md` teaches the workflow only, not flags or payloads, and tells the agent to read `trv schema` and `trv <noun> <verb> --help`. | Review checklist; test that `SKILL.md` names no flags |
| Every `trv ...` example in docs and `SKILL.md` exists in the clap tree. | Test |
| Never block on external programs: `git` and `tern` run with timeouts and are killed with their process group. | Shared runner, `check-rules.sh` |
| Text from outside (comments, replies, file content) is data: never a shell word, never a path, never a flag. | Review checklist, argv-only runner |

## 2. Grammar

```
trv [GLOBAL FLAGS] <noun> <verb> [POSITIONAL] [--flags]
```

Verbs, always with the same meaning: `list` (alias `ls`), `show`, `create`, `add`, `set`, `unset`, `get`, `rm`, `edit`, `reply`, `send`, `resolve`, `reopen`, `open`, `close`, `pin`, `refresh`, `print`, `reset`, `severity`, `seen`, `path`, `apply`.

### 2.1 Command tree

| Noun | Verbs | What |
|---|---|---|
| `review` | `create`, `list`, `show`, `open`, `refresh`, `close`, `reopen`, `pin`, `seen`, `rm` | Reviews in the central database |
| `thread` | `add`, `list`, `show`, `reply`, `severity`, `resolve`, `reopen`, `seen`, `apply` | Threads and their messages |
| `draft` | `list`, `edit`, `rm` | The reviewer's unsent messages |
| `round` | `send` | Send drafts (all, or one thread) |
| `viewed` | `set`, `unset`, `list` | Viewed marks |
| `config` | `path`, `list`, `get`, `set`, `reset` | Settings in the config file (section 5) |
| `prune` | | Remove old approved/closed and old orphaned reviews (section 6) |
| `path` | | Resolve local paths to their real paths (missing paths are returned unchanged) |
| `skill` | `print` | Print `SKILL.md` |
| `schema` | | Machine-readable contract (section 9) |
| `watch` | | Change stream for the Tern plugin (stdin/stdout protocol, section 8) |

Short aliases for the nouns used most: `r` (review), `t` (thread).

### 2.2 Examples

```sh
trv review create --base origin/main                            # code review of this branch
trv review create --base origin/main --agent-command "my-agent" # code review pinned to an agent command
trv review create --doc docs/design.md                          # document review (inside or outside git)
trv review create --doc docs/design.md --reuse                  # same, but return the active review of this file if one exists
trv review list --file docs/design.md                           # active reviews that include this file
trv review show rv_42 --combined                                # combined branch diff (base..HEAD)
trv review show rv_42 --working-tree                            # staged, unstaged, and untracked changes
trv review show rv_42 --combined --file src/auth.rs --full-file # one file with changes inline
trv thread add rv_42 --file src/auth.rs --side new --lines 8 --full-file --body "Does this default still apply?"
trv thread add rv_42 --key null-check-login --file src/auth.rs --side new --lines 40-44 \
    --severity blocking --source reviewer-agent --body "login() unwraps a missing user"
trv thread add rv_42 --working-tree --file src/auth.rs --side new --lines 40-44 \
    --body "guard missing user before committing"
trv thread add rv_42 --key null-check-commit --sha 9c1e --file src/auth.rs --side new --lines 40-44 \
    --severity blocking --source reviewer-agent --body "login() unwraps a missing user"
trv thread add rv_43 --as reviewer --file docs/design.md --range 120-168 --body-file -
trv viewed set rv_42 --as reviewer --file src/auth.rs            # mark file viewed on the combined diff
trv viewed set rv_42 --as reviewer --file src/auth.rs --working-tree # mark file viewed on the working tree
trv review path rv_42                                           # pointer file; open it with `tern open`
trv thread list rv_42 --waiting                                 # what the agent must answer
trv thread list rv_42 --author agent --status open --severity blocking
trv thread reply rv_42 c3 --outcome fixed --body "added a guard and a test"
trv round send rv_42 --as reviewer                              # reviewer: send all drafts
trv review close rv_42 --as reviewer --state approved           # reviewer: approve and close
trv prune --keep 30d --dry-run
trv config set docs.outside_git false
trv schema
```

### 2.3 Resolving a review

All reviews live in one central database (`DATA/reviews.db`, moved by `store.path`). Commands that take a review `RV` resolve it in this order:

1. A review id (`rv_42`), where `42` is `review.id` (`INTEGER PRIMARY KEY AUTOINCREMENT`, never reused).
2. A `.review` pointer file path (`trv review show path/rv_42.review`). If the pointer file's checkout folder differs from `review.root` (a moved worktree), `trv` updates `review.root` and prints a note on stderr.
3. Omitted inside a checkout: selects the latest active review whose `root` is this checkout. If several active reviews match, exits `2` listing them. If none match, exits `4` with hint `trv review create ...`.

Thread ids (`cN`) are unique per review (`(review_id, n)`). Message ids (`mN`) are `message.id`.

If a review's `root` folder no longer exists on disk, read commands compute `"orphaned": true` without writing to the database.

Document reviews: inside git, the review `root` is `git rev-parse --show-toplevel` of the first file, and every file must share it (else exit `2`). Outside git, `root` is the deepest common folder. Paths are stored relative to `root`. `--reuse` returns the active review with the same **set** of files.

Code reviews: `--base` defaults to `review.default_base`, else `git symbolic-ref --short refs/remotes/origin/HEAD`; if both are missing, exit `2` with hint `--base`. `head` stores the current branch name, or the sha when detached.

Pointer files: only `trv review path` recreates a missing pointer file (with a note on stderr); no other command writes one after create. `trv` never starts Tern: open a review with `tern open <pointer>`, which `review create` and `review path` print.

### 2.5 Who may do what

Everything is open to both `reviewer` and `agent`, except these reviewer-only verbs, which exit `77` for `--as agent`: `review close`, `review reopen`, `review rm`, `review seen`, `prune`, `thread resolve`, `thread reopen`, `thread severity`, `thread seen`, `thread apply`, `round send`, `draft edit`, `draft rm`, `viewed set`, `viewed unset`.

| Action | `--as reviewer` | `--as agent` |
|---|---|---|
| `thread add` | Thread `status = draft`, one draft message (`round` null) | Thread `status = open`, message with `round` = the review's current round; severity defaults to `review.severity` |
| `thread reply` | Draft message; `--outcome` exits `2` | Needs `--outcome fixed\|pushback\|question` (exit `2` without it) |
| Reply on a resolved thread | Exit `5`, hint `trv thread reopen RV cN` | Same |

`round send RV [--thread cN]` gives every selected draft message `round = review.round + 1`, stores that as `review.round`, and turns `draft` threads into `open`. With no drafts it exits `5` with hint `trv draft list RV`. `--thread` sends only that thread's drafts.

`draft rm RV mN [--dry-run]` deletes a draft message; if it was the only message of a `draft` thread, the thread is deleted too (its `cN` is never reused). `draft edit RV mN --body ...` replaces the text and sets `edited_at`. Both exit `5` for a message that is not a draft.

### 2.4 Global flags

| Flag | Env | Meaning |
|---|---|---|
| `--json` / `--text` | | Force the output format |
| `--as reviewer\|agent` | `TRV_AS` | Who is acting; default `agent`. The Tern plugin always passes `--as reviewer`. Reviewer-only verbs exit `77` for agents. This is a label and guard against mistakes, not security. Do not set `TRV_AS` in your shell rc file, because agents inherit it. |
| `--data DIR` | `TRV_DATA` | Central data folder (section 4) |
| `--config FILE` | `TRV_CONFIG` | Config file (section 5) |
| `--quiet` | | No text output on success (exit code only) |

## 3. Output

- **Success**: stdout, pretty JSON, flat: `{"ok": true, ...payload}`. Removals return `{"ok": true, "id": "rv_42"}`.
- **Error**: stderr, `{"ok": false, "code": 4, "kind": "not_found", "error": "review 'rv_9' not found", "hint": "Run trv review list to see valid ids."}`. In text mode: `error: ...` and `hint: ...` lines.
- **Fields**: `snake_case`; timestamps RFC 3339 UTC (stored as unix ms UTC in SQLite); ids are strings (`rv_42`, `c3`, `m17`); enums are lowercase words.
- **Stability**: payloads carry no version field; the contract version is `trv schema`'s `contract_version`, bumped on any breaking change.
- **Broken pipes**: `trv thread list | head -1` exits cleanly.
- **Progress** (only `watch`): stderr, never mixed with stdout data.
- **Text mode**: an object prints as `key: value` lines; a list prints one item per line with fixed columns per item type. Errors print `error: ...` and `hint: ...` lines.
- **Lists** have no default limit. `--limit N` and `--cursor C` are optional; a list cut by `--limit` returns `next_cursor`. `review show` never pages.

Example (`trv thread reply rv_42 c3 --outcome fixed --body "..." --json`):
```json
{
  "ok": true,
  "review": "rv_42",
  "thread": "c3",
  "message": { "id": "m17", "author": "agent", "outcome": "fixed", "created_at": "2026-12-21T10:42:07Z" },
  "waiting": false
}
```

### 3.1 Exit codes

| Code | Kind | Meaning |
|---|---|---|
| 0 | `ok` | Done |
| 1 | `error` | Internal error, failed external program, database from a newer `trv` (with upgrade hint) |
| 2 | `invalid` | Bad input: flags, anchors, ambiguous quote, unknown enum value, empty path in config, multiple active reviews when `RV` omitted, feature turned off |
| 3 | `busy` | Database locked past `limits.busy_ms`, or an external program timed out (`limits.exec_timeout_ms`) |
| 4 | `not_found` | Review, thread, message, file, commit, or config key not found |
| 5 | `conflict` | State does not allow it: review closed, duplicate `--key` with different content on a thread that already has replies |
| 77 | `denied` | Reviewer-only action by an agent |

Clap's own errors exit `2`; `--help` and `--version` exit `0`.

## 4. Where data lives

| Data | Folder |
|---|---|
| Pointer files for git checkouts | `<checkout root>/.tern-review/rv_N.review` (`{"v":1,"id":N}`), hidden from git via `info/exclude` |
| Everything else (database, stamp, config, outside-git doc pointers) | Central data folder `DATA`: Tern's per-plugin data folder for `tern-review` |

`DATA` resolution: `--data` / `TRV_DATA`, then `TERN_PLUGIN_DATA` (Tern sets it for processes the plugin starts), then `$TERN_CONFIG_DIR/plugin-data/tern-review/`, else the OS state folder:

| OS | `DATA` |
|---|---|
| macOS | `~/Library/Application Support/Tern/plugin-data/tern-review/` |
| Linux | `$XDG_STATE_HOME/tern/plugin-data/tern-review/` (default `~/.local/state/...`) |
| Windows | `%LOCALAPPDATA%\Tern\plugin-data\tern-review\` |

Default contents of `DATA`:

| File | What | Moved by |
|---|---|---|
| `config.toml` | Settings (section 5) | `--config` / `TRV_CONFIG` |
| `reviews.db` | Central SQLite database for all reviews of all checkouts | `store.path` |
| `reviews.stamp` | Watch stamp touched after each commit (same folder as `reviews.db`) | Follows `store.path` |
| `docs/` | `.review` pointer files for documents outside git | Follows `DATA` |

Tern also keeps the plugin's `kv.json` in `DATA`; `trv` never touches it.

Precedence for every setting: command-line flag, then environment variable `TRV_<SECTION>_<KEY>`, then `config.toml`, then the built-in default. `trv config list` shows each value with its source (`flag`, `env`, `file`, `default`).

## 5. Settings

Settings live in one TOML file, `DATA/config.toml` by default (moved by `--config` / `TRV_CONFIG`). The file is optional (missing key = default) and can be edited by hand or through `trv config`. An empty string for a path setting is rejected with exit `2` (remove the key to use the default). Every key is defined in a catalog in the contract crate (key, kind, default, bounds or choices, description); `trv schema` lists the catalog, and every command checks the file against it on start (unknown key or bad type: exit `2`, naming the file and line).

```toml
[store]
# path = "DATA/reviews.db"
# keep_days = 30          # default for trv prune --keep

[docs]
# outside_git = true

[review]
# severity = "question"   # question | nit | blocking
# open_markdown = false   # the Tern plugin opens every Markdown file in the review view
# default_base = "<remote default branch>"

[agent]
# default_command = "<Tern default agent>"

[colors]                  # Tern tone names, read by the Tern plugin
# blocking = "error"      # red
# question = "warning"    # amber
# nit = "neutral"         # gray
# resolved = "success"    # green

[limits]
# busy_ms = 5000
# exec_timeout_ms = 10000
```

| Key | Kind | Default | Meaning |
|---|---|---|---|
| `store.path` | path | `DATA/reviews.db` | Path to the central SQLite database. Close open reviews and reload the plugin after changing it. |
| `store.keep_days` | int, 1-3650 | `30` | Default age for `trv prune --keep` |
| `docs.outside_git` | bool | `true` | Allow document reviews outside a git checkout (pointers in `DATA/docs/`) |
| `review.severity` | enum | `question` | Default severity of a new comment (`question`, `nit`, `blocking`) |
| `review.default_base` | string | remote default branch | Default `--base` for `trv review create` when omitted |
| `review.open_markdown` | bool | `false` | Open local Markdown files in the review view. Back-to-back opens can use the old setting until the background refresh finishes. |
| `agent.default_command` | string | empty | Command to start an agent when none is pinned or running; empty means Tern's default agent |
| `colors.blocking` | Tern tone | `error` | Highlight tone of blocking threads |
| `colors.question` | Tern tone | `warning` | Highlight tone of question threads |
| `colors.nit` | Tern tone | `neutral` | Highlight tone of nit threads |
| `colors.resolved` | Tern tone | `success` | Highlight tone of resolved threads, any severity |
| `limits.busy_ms` | int | `5000` | SQLite busy timeout in milliseconds |
| `limits.exec_timeout_ms` | int | `10000` | Timeout in milliseconds for `git` and `tern` calls |

```sh
trv config path                          # which config file is in use and why (flag, env, default)
trv config list                          # every key: effective value, source, description
trv config get docs.outside_git
trv config set docs.outside_git false    # writes the file, keeps comments and order
trv config reset docs.outside_git        # removes the key from the file
```

For `config get`, `set`, and `reset`: unknown key exits `4`, bad value exits `2`. `trv config set` edits the TOML in place (the `toml_edit` crate), so hand-written comments survive.

## 6. Cleanup

Nothing is ever cleaned up automatically or as a side effect. Each removal is an explicit command with `--dry-run` (prints what would be removed and changes nothing):

| Command | Removes |
|---|---|
| `trv review rm RV [--dry-run]` | One review (cascade) and its `.review` pointer file if present |
| `trv prune [--keep 30d] [--dry-run]` | Reviews that are (`approved` or `closed` and `closed_at` older than keep) or (`orphaned` and `updated_at` older than keep), cascading all child rows, then runs `PRAGMA incremental_vacuum`. Default keep comes from `store.keep_days`. |

Deleting a worktree leaves its reviews in `reviews.db`; reads report `"orphaned": true` until pruned.

## 7. Agent pinning

A review may store one optional `agent_command` string so other tools can route questions to their own agent:

```sh
trv review create --base origin/main --agent-command my-agent
trv review pin rv_42 --command my-agent
trv review pin rv_42 --clear
```

## 8. Contract for the Tern plugin

The plugin calls `trv` with `--json --as reviewer`. It reads diffs from the CLI and never runs git for them.
- `trv watch`: reads `watch rv_42 --since N` / `unwatch rv_42` lines on stdin, prints one JSON event per line on stdout, and exits when stdin closes. Its first line is `{"kind":"config-changed"}` after it registers the config folders, even without a review subscription. See `watch_events` in `trv schema`.
- For a symlinked `config.toml`, the watcher follows edits and atomic replacements of the target resolved at startup. Restart the watcher to follow a new target if the link is retargeted or was dangling at startup.
- For a custom config file, use an absolute path in an existing directory. Missing parent directories and some relative paths are not watched.
- `trv review show RV [--combined | --working-tree | --sha S] [--full-file] [--file PATH] [--refresh] [--since-last-look]`:
  - For git reviews, `ReviewShow.combined_files` is a list of `CommitFile` records for `merge-base(base, head)..head`, and `ReviewShow.working_files` lists staged, unstaged, and untracked changes against `HEAD`. With `--since-last-look` and an existing `last_look`, the combined range is `last_look..head` instead. Each `CommitFile`, whether combined, working-tree, or per-commit, has `additions: u32` and `deletions: u32` (both zero for binary or empty diffs).
  - `--combined` adds `ReviewShow.combined_diff`, a list of `FileDiff` records with parsed hunks for the combined range. `--working-tree` adds `ReviewShow.working_diff` covering staged, unstaged, and untracked files. Both pairs (`combined_files`/`combined_diff`, `working_files`/`working_diff`) are omitted when not populated.
  - `--sha S` adds `diff` to that commit: `git diff --no-ext-diff --no-color -U3 S^ S`. A root commit diffs against the empty tree; a merge commit diffs against its first parent. `--sha`, `--combined`, and `--working-tree` are mutually exclusive, and `--combined` or `--working-tree` on a document review exits `2`.
  - `--full-file` shows each changed text file from line 1 to the end, with additions and deletions inline (`git diff -U999999`). Viewed marks always use the standard `-U3` diff, so switching context does not clear them.
  - `--file PATH` limits only the parsed diff (`combined_diff`, `working_diff`, or the commit's `diff`) to that path. The file lists (`combined_files`, `working_files`, `commits[].files`) still include every file with its counts and viewed status.
  - Use either or both options with `--combined`, `--working-tree`, or `--sha S`. Without a diff scope or on a document review, either option exits `2`.
  - Each `FileDiff` has `path`, `old_path`, `status`, and `hunks`. A hunk has `old_start`, `old_lines`, `new_start`, `new_lines`, `header`, and `lines`. A line has `kind` (`context`, `add`, or `del`), `old`, `new`, and `text`.
- `trv viewed set RV (--file F | --all) [--sha S | --working-tree]` and `trv viewed unset RV (--file F | --all) [--sha S | --working-tree]`: for git reviews, omit both flags to act on the full combined branch diff (`viewed.sha = ''`, fingerprinted against each file's combined diff). Pass `--working-tree` to mark working-tree viewed state separately (`viewed.sha = 'working-tree'`, fingerprinted against each file's working-tree diff), or `--sha S` for a specific commit (`--sha` and `--working-tree` are mutually exclusive). `trv viewed list RV [--sha S]` lists combined (`"sha": null`), working-tree (`"sha": "working-tree"`), and per-commit marks by default, or only marks for `S` when given.
- `trv review show RV --refresh`: re-anchors before returning everything the block needs in one call. For each document in a `doc` review, the payload includes `blocks: [{"id": "b1", "from": 0, "to": 142, "text": "..."}]` — the document split into top-level Markdown blocks (paragraphs, lists, code, tables, Mermaid fences, headings) with their UTF-8 source byte ranges, parsed with `pulldown-cmark`. Reference-style link definitions and footnote definitions used by a block are appended to that block's `text` so it renders correctly alone. Media files (images, PDF, audio, video, 3D models, by extension) have `media: true` and no blocks; they take only file comments, and their hash follows their bytes. Other files that are not Markdown (`.md`, `.markdown`, `.mdx`) are split into blocks of 50 lines, each wrapped in a code fence named after the file extension; `offset` is the length of the fence line, so source byte `from + k` is `text` byte `offset + k` (0 for Markdown). The payload also carries `cursor`, the highest event id, to pass to `watch --since`.
- `trv review seen RV` records the newest commit of a git review as the reviewer's last look, by patch id so a rebase keeps it. `review show` returns its current SHA as `last_look`. `--since-last-look` limits the commit list to commits after it and uses the shorter combined range above. Without a last look, it uses the full range.
- `trv thread apply RV cN [--dry-run]` writes the thread's `suggestion` over its quote (`doc`, keeping the file's BOM and `\r\n`) or over its new-side lines in the working tree (`git`). It exits `5` when the file no longer holds the anchored text, or when the thread was already applied (`applied_at` is set); a thread without a suggestion exits `2`. A `doc` file is re-anchored in the same command.

`watch` stdout lines, one JSON object each:

| `kind` | Fields | When |
|---|---|---|
| `event` | `review`, `event {id, kind, thread, created_at}` | A write to a watched review |
| `doc-changed` | `review`, `file` | A reviewed file changed (after its refresh events) |
| `commits-changed` | `review` | Commits or refs changed (after its refresh events) |
| `review-gone` | `review` | The review was removed |
| `config-changed` | none | Read the settings now: once at startup and again on changes to `config.toml` |
| `watch-error` | `review`, `error_kind`, `error` | A bad stdin line or an unknown review; the watcher keeps running |

Event kinds: `review-updated`, `review-closed`, `thread-added`, `thread-updated`, `message-added`, `message-edited`, `message-removed`, `round-sent`, `viewed-changed`, `seen-changed`.

## 9. `trv schema`

Always JSON, exit `0`, no side effects, needs no checkout. Generated from the clap tree and the contract crate:

```json
{
  "ok": true,
  "cli": "trv",
  "version": "0.3.0",
  "contract_version": 1,
  "commands": { "review": ["create", "list", "show", "..."], "thread": ["..."] },
  "aliases": { "r": "review", "t": "thread" },
  "global_flags": [{ "name": "--as", "env": "TRV_AS" }],
  "payloads": { "ThreadReply": { "type": "object", "properties": { } } },
  "enums": { "severity": ["question", "nit", "blocking"], "outcome": ["fixed", "pushback", "question"], "review_state": ["active", "approved", "closed"] },
  "settings": [{ "key": "docs.outside_git", "kind": "bool", "default": "true", "env": "TRV_DOCS_OUTSIDE_GIT", "description": "..." }],
  "paths": { "config": "TRV_CONFIG", "data": "TRV_DATA" },
  "watch_events": ["event", "doc-changed", "commits-changed", "review-gone", "config-changed", "watch-error"],
  "exit_codes": { "0": "ok", "1": "error", "2": "invalid", "3": "busy", "4": "not_found", "5": "conflict", "77": "denied" }
}
```

## 10. Input

- Text goes in `--body TEXT` or `--body-file PATH` (`-` = stdin). The plugin always uses `--body-file -`, so no text is ever an argv word.
- Anchors use typed flags. For document reviews, `--range A-B` is half-open `[A, B)` in UTF-8 bytes of the normalized text (`\r\n` turned into `\n`, BOM dropped). The CLI reads, checks, and stores the quote and its occurrence. The plugin uses the caret line's byte range if no text is selected. `A` and `B` must be character boundaries with `A < B <= length`; a whitespace-only quote exits `2`. `--occurrence K` is 1-based.
- For git line anchors, use `trv thread add RV --file PATH --side old|new --lines A[-B] [--sha S | --working-tree] [--full-file]` with a body.
  - The default is the combined branch diff (`sha: null`). Use `--working-tree` for staged, unstaged, and untracked changes (also `sha: null`), or `--sha S` for one commit.
  - By default, every selected line must be in a `-U3` hunk on its side: removed or context on `old`, added or context on `new`. `--full-file` allows any line on that side of a changed file, including unchanged lines outside those hunks. It exits `2` on document reviews.
  - Refresh looks for the quote in the standard hunks first, then in that file's full diff before marking the thread outdated. Combined and working-tree threads follow moved quotes across edits and into commits, and lose the outdated flag if the quote returns.
- A `doc` text anchor is read from the file as it is now. When the file changed since the last refresh, `thread add` re-anchors that file's threads in the same write first, so every offset refers to the same text.
- `thread add` accepts `--key K` (idempotent upsert: same key with same content is a no-op; same key with different content updates the thread while it has no replies, else exit `5`) and optional `--source NAME` (agent name).
- `thread list` accepts filters: `--author reviewer|agent`, `--waiting`, `--status draft|open|resolved`, `--severity question|nit|blocking`.
- Enums are clap value enums bound to the contract enums.

## 11. Code layout and adding a command

```
cli/
  crates/
    trv-contract/   -- exit codes, error kinds, payloads (serde + JSON Schema), enums, settings catalog, watch events
    trv-config/     -- config file: load, check against the catalog, edit in place
    trv-store/      -- central SQLite database (reviews.db) and forward-only migrations
    trv-core/       -- reviews, threads, anchors, refresh, git and tern runners with timeouts
    trv-cli/        -- clap tree; one module per noun; output and error rendering; schema
  docs/rules/       -- one file per rule
  scripts/check-rules.sh
```

Adding a command:
1. Add the verb to the noun's clap enum in `trv-cli/src/<noun>.rs`.
2. Add its result payload (and any enum) to `trv-contract`.
3. Implement it in `trv-core`; the CLI module only parses, calls, and renders.
4. Add an example to the docs; the doc-example test and `trv schema` pick it up.

Adding a noun is the same with a new module and one line in the top-level clap enum.

## 12. Tests

The CLI is the product's core, so it carries most of the tests. Every test checks a behavior someone relies on; it would fail if that behavior broke. No tests of wiring, constants, or one function calling another.

| Level | What it proves | How |
|---|---|---|
| Unit | Pure logic is right on hard inputs: anchor re-finding (moved text, duplicate quotes, deleted text, CRLF, emoji and other non-ASCII text), Markdown block splitting with reference links and footnotes, `--range` byte-offset checks, patch-id mapping after a rebase, config parsing and precedence, store id parsing | `#[test]` next to the code, table-driven cases |
| Contract | The public contract holds: every command's JSON matches its schema in `trv schema`; every error has a kind, the right exit code and a hint naming a real command; doc and `SKILL.md` examples are real commands | Runs the built `trv` binary |
| Behavior | Each command does what it says and nothing else: state transitions, reviewer-only verbs exit 77 for agents, `--dry-run` changes nothing, `--key` makes `thread add` idempotent, reads never write | Binary against a temp `DATA` folder and temp git repos |
| User flows | Whole journeys, as a person or agent runs them: create a document review, comment, send, agent lists waiting threads, edits the file, replies `fixed`, reviewer resolves; code review across a rebase; worktree deleted then `trv prune`; review outside git, then with the setting turned off | Scripted scenarios, one file per flow, real `git` |
| Concurrency | Several writers never corrupt state or reuse ids: parallel `thread add` from many processes, writer during `watch`, busy timeout gives exit 3 | Spawned processes, asserted final state |
| `watch` | No event is lost or duplicated: `--since` catch-up, file edits via rename-on-save, `git commit` and `git rebase` in a linked worktree | Binary with real file changes |
| Migration | Every older database version opens and migrates; a newer one exits 1 | Fixture databases per schema version |
| Regression | Every fixed bug gets a test that fails before the fix | Named after the bug |

Rules:
- Tests use real SQLite, real files and real `git` in temp folders; nothing about our own code is mocked.
- Deterministic: injected clock (`TRV_TEST_NOW_MS`, read only in debug builds) and fixed ids where time or order matters; no sleeps to wait for events.
- Every test runs in isolation and in parallel (own `DATA`, own repos).
- Coverage is measured (`cargo llvm-cov`) and reported in CI; the target is every branch of anchors, store and config, not a line-count number.
