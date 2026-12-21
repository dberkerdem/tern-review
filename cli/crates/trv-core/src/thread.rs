//! Threads, messages, drafts and rounds.

use std::path::Path;

use trv_contract::*;
use trv_store::rusqlite::{OptionalExtension, params};
use trv_store::sql_err;

use crate::model::*;
use crate::review::{DocPlan, apply_doc_plan, commit_rows, page, plan_doc, read_doc};
use crate::{Ctx, absolute, anchor, diff, relative, viewed};

#[derive(Default)]
pub struct AddArgs {
    pub file: Option<String>,
    pub quote: Option<String>,
    pub occurrence: Option<usize>,
    pub range: Option<String>,
    pub sha: Option<String>,
    pub working_tree: bool,
    pub side: Option<Side>,
    pub lines: Option<String>,
    pub severity: Option<Severity>,
    pub body: String,
    pub key: Option<String>,
    pub source: Option<String>,
    pub suggestion: Option<String>,
}

/// A resolved anchor, ready to store.
#[derive(Debug, Clone, PartialEq, Eq)]
struct NewAnchor {
    kind: AnchorKind,
    path: Option<String>,
    quote: Option<String>,
    at: Option<i64>,
    sha: Option<String>,
    side: Option<Side>,
    line_start: Option<i64>,
    line_end: Option<i64>,
}

impl NewAnchor {
    fn review() -> Self {
        NewAnchor { kind: AnchorKind::Review, path: None, quote: None, at: None, sha: None, side: None, line_start: None, line_end: None }
    }

    fn same_target(&self, t: &ThreadRow) -> bool {
        self.kind == t.anchor
            && self.path == t.path
            && self.quote == t.quote
            && self.sha == t.sha
            && self.side == t.side
            && self.line_start == t.line_start
            && self.line_end == t.line_end
    }
}

fn review_path(ctx: &Ctx, row: &ReviewRow, raw: &str) -> String {
    let abs = absolute(&ctx.cwd, Path::new(raw));
    relative(Path::new(&row.root), &abs).unwrap_or_else(|| raw.trim_start_matches("./").replace('\\', "/"))
}

fn parse_lines(raw: &str) -> Result<(u32, u32)> {
    let (a, b) = if raw.contains('-') {
        anchor::parse_span(raw, "--lines")?
    } else {
        let n = raw.trim().parse().map_err(|_| TrvError::invalid(format!("--lines expects A-B, got '{raw}'")))?;
        (n, n)
    };
    if a == 0 || a > b {
        return Err(TrvError::invalid(format!("--lines {raw}: lines start at 1 and A <= B")));
    }
    Ok((a as u32, b as u32))
}

/// Resolves anchor flags. For doc text anchors also returns the plan that
/// re-anchors that document to the text on disk, so offsets agree.
fn resolve_anchor(ctx: &Ctx, row: &ReviewRow, a: &AddArgs) -> Result<(NewAnchor, Option<DocPlan>)> {
    let text_flags = a.quote.is_some() || a.range.is_some();
    let git_flags = a.sha.is_some() || a.working_tree || a.side.is_some() || a.lines.is_some();
    if a.occurrence.is_some() && a.quote.is_none() {
        return Err(TrvError::invalid("--occurrence goes with --quote"));
    }
    if a.quote.is_some() && a.range.is_some() {
        return Err(TrvError::invalid("pass --quote or --range, not both"));
    }
    if a.sha.is_some() && a.working_tree {
        return Err(TrvError::invalid("pass --sha or --working-tree, not both"));
    }
    match row.kind {
        ReviewKind::Doc => {
            if git_flags {
                return Err(TrvError::invalid("--sha, --working-tree, --side and --lines are for code reviews; use --quote or --range"));
            }
            let docs = viewed::documents(ctx.store.conn(), row.id)?;
            let path = match &a.file {
                Some(f) => review_path(ctx, row, f),
                None if !text_flags => return Ok((NewAnchor::review(), None)),
                None if docs.len() == 1 => docs[0].path.clone(),
                None => return Err(TrvError::invalid("this review has several files; pass --file")),
            };
            let Some(doc) = docs.iter().find(|d| d.path == path) else {
                return Err(TrvError::not_found(format!("file '{path}' is not in {}", row.rv()))
                    .hint(format!("Run `trv review show {}` to see its files.", row.rv())));
            };
            if !text_flags {
                return Ok((NewAnchor { kind: AnchorKind::File, path: Some(path), ..NewAnchor::review() }, None));
            }
            if crate::text::is_media(&path) {
                return Err(TrvError::invalid(format!("{path} is a media file; comment on the whole file (drop --quote and --range)")));
            }
            let current = read_doc(&row.root, &path)?.ok_or_else(|| TrvError::not_found(format!("file '{path}' no longer exists")))?;
            let (quote, at) = match (&a.quote, &a.range) {
                (Some(q), _) => (q.clone(), anchor::from_quote(&current, q, a.occurrence, &path)?),
                (_, Some(r)) => {
                    let (x, y) = anchor::parse_span(r, "--range")?;
                    (anchor::from_range(&current, x, y)?, x)
                }
                _ => unreachable!(),
            };
            let mut plan = DocPlan::default();
            let threads = load_threads(ctx.store.conn(), row.id, None)?;
            plan_doc(&mut plan, doc, Some(&current), &threads);
            Ok((NewAnchor { kind: AnchorKind::Text, path: Some(path), quote: Some(quote), at: Some(at as i64), ..NewAnchor::review() }, Some(plan)))
        }
        ReviewKind::Git => {
            if text_flags {
                return Err(TrvError::invalid("--quote and --range are for document reviews; use --file --side --lines [--sha|--working-tree]"));
            }
            let Some(f) = &a.file else {
                if git_flags {
                    return Err(TrvError::invalid("--sha, --working-tree, --side and --lines need --file"));
                }
                return Ok((NewAnchor::review(), None));
            };
            let path = review_path(ctx, row, f);
            if a.working_tree {
                let files = ctx.git.working_tree_diff(Path::new(&row.root))?;
                let Some(fd) = files.iter().find(|d| d.path == path || d.old_path.as_deref() == Some(path.as_str())) else {
                    return Err(TrvError::not_found(format!("file '{path}' is not changed in the working tree of {}", row.rv()))
                        .hint(format!("Run `trv review show {} --working-tree` to see changed files.", row.rv())));
                };
                let Some(lines) = &a.lines else {
                    if a.side.is_some() {
                        return Err(TrvError::invalid("--side goes with --lines"));
                    }
                    return Ok((NewAnchor { kind: AnchorKind::File, path: Some(fd.path.clone()), sha: None, ..NewAnchor::review() }, None));
                };
                let side = a.side.ok_or_else(|| TrvError::invalid("--lines needs --side new or --side old"))?;
                let (x, y) = parse_lines(lines)?;
                let quote = diff::quote_lines(fd, side, x, y).ok_or_else(|| {
                    TrvError::invalid(format!(
                        "lines {x}-{y} are not all in the diff of {} on the {side} side; comment on changed or context lines",
                        fd.path
                    ))
                    .hint(format!("Run `trv review show {} --working-tree` to see the hunks.", row.rv()))
                })?;
                return Ok((
                    NewAnchor {
                        kind: AnchorKind::Lines,
                        path: Some(fd.path.clone()),
                        quote: Some(quote),
                        at: None,
                        sha: None,
                        side: Some(side),
                        line_start: Some(x as i64),
                        line_end: Some(y as i64),
                    },
                    None,
                ));
            }
            let Some(raw_sha) = &a.sha else {
                let Some(lines) = &a.lines else {
                    if a.side.is_some() {
                        return Err(TrvError::invalid("--side goes with --lines"));
                    }
                    return Ok((NewAnchor { kind: AnchorKind::File, path: Some(path), ..NewAnchor::review() }, None));
                };
                let side = a.side.ok_or_else(|| TrvError::invalid("--lines needs --side new or --side old"))?;
                let (x, y) = parse_lines(lines)?;
                let (Some(base), Some(head)) = (row.base.as_deref(), row.head.as_deref()) else {
                    return Err(TrvError::internal("code review is missing base or head"));
                };
                let files = ctx.git.combined_diff(Path::new(&row.root), base, head)?;
                let Some(fd) = files.iter().find(|d| d.path == path || d.old_path.as_deref() == Some(path.as_str())) else {
                    return Err(TrvError::not_found(format!("file '{path}' is not changed in {}", row.rv()))
                        .hint(format!("Run `trv review show {} --combined` to see changed files.", row.rv())));
                };
                let quote = diff::quote_lines(fd, side, x, y).ok_or_else(|| {
                    TrvError::invalid(format!(
                        "lines {x}-{y} are not all in the diff of {} on the {side} side; comment on changed or context lines",
                        fd.path
                    ))
                    .hint(format!("Run `trv review show {} --combined` to see the hunks.", row.rv()))
                })?;
                return Ok((
                    NewAnchor {
                        kind: AnchorKind::Lines,
                        path: Some(fd.path.clone()),
                        quote: Some(quote),
                        at: None,
                        sha: None,
                        side: Some(side),
                        line_start: Some(x as i64),
                        line_end: Some(y as i64),
                    },
                    None,
                ));
            };
            let shas: Vec<String> = commit_rows(ctx.store.conn(), row.id)?.into_iter().map(|c| c.sha).collect();
            let sha = crate::git::Git::match_sha(&shas, raw_sha)?.to_string();
            let files = ctx.git.commit_diff(Path::new(&row.root), &sha)?;
            let Some(fd) = files.iter().find(|d| d.path == path || d.old_path.as_deref() == Some(path.as_str())) else {
                return Err(TrvError::not_found(format!("file '{path}' is not changed in commit {}", &sha[..12.min(sha.len())])));
            };
            let Some(lines) = &a.lines else {
                if a.side.is_some() {
                    return Err(TrvError::invalid("--side goes with --lines"));
                }
                return Ok((NewAnchor { kind: AnchorKind::File, path: Some(fd.path.clone()), sha: Some(sha), ..NewAnchor::review() }, None));
            };
            let side = a.side.ok_or_else(|| TrvError::invalid("--lines needs --side new or --side old"))?;
            let (x, y) = parse_lines(lines)?;
            let quote = diff::quote_lines(fd, side, x, y).ok_or_else(|| {
                TrvError::invalid(format!(
                    "lines {x}-{y} are not all in the diff of {} on the {side} side; comment on changed or context lines",
                    fd.path
                ))
                .hint(format!("Run `trv review show {} --sha {}` to see the hunks.", row.rv(), &sha[..12.min(sha.len())]))
            })?;
            Ok((
                NewAnchor {
                    kind: AnchorKind::Lines,
                    path: Some(fd.path.clone()),
                    quote: Some(quote),
                    at: None,
                    sha: Some(sha),
                    side: Some(side),
                    line_start: Some(x as i64),
                    line_end: Some(y as i64),
                },
                None,
            ))
        }
    }
}

fn require_body(body: &str) -> Result<()> {
    if body.trim().is_empty() {
        return Err(TrvError::invalid("the message body is empty").hint("Pass --body TEXT or --body-file PATH (- for stdin)."));
    }
    Ok(())
}

fn thread_one(ctx: &Ctx, row: &ReviewRow, n: i64) -> Result<Thread> {
    let t = load_thread(ctx.store.conn(), row, n)?;
    let msgs = load_messages(ctx.store.conn(), row.id, Some(n), false)?;
    Ok(thread_payload(&t, &msgs, ctx.actor))
}

pub fn add(ctx: &mut Ctx, row: &ReviewRow, a: AddArgs) -> Result<ThreadAdded> {
    row.require_active()?;
    require_body(&a.body)?;
    let (anc, plan) = resolve_anchor(ctx, row, &a)?;
    let severity = a.severity.unwrap_or_else(|| ctx.config.severity());
    let now = ctx.now();
    let id = row.id;

    if let Some(key) = &a.key {
        let existing: Option<i64> = ctx
            .store
            .conn()
            .query_row("SELECT n FROM thread WHERE review_id = ?1 AND key = ?2", params![id, key], |r| r.get(0))
            .optional()
            .map_err(sql_err)?;
        if let Some(n) = existing {
            let t = load_thread(ctx.store.conn(), row, n)?;
            let msgs = load_messages(ctx.store.conn(), id, Some(n), false)?;
            let first = msgs.first().map(|m| m.body.as_str());
            let same = anc.same_target(&t)
                && t.severity == severity
                && first == Some(a.body.as_str())
                && t.suggestion == a.suggestion
                && t.source == a.source;
            if same {
                return Ok(ThreadAdded { review: row.rv(), created: false, changed: false, thread: thread_one(ctx, row, n)? });
            }
            if msgs.len() > 1 {
                return Err(TrvError::conflict(format!(
                    "thread {} (key '{key}') already has replies; its content cannot change",
                    thread_id(n)
                ))
                .hint(format!("Reply instead: `trv thread reply {} {} --outcome question --body TEXT`", row.rv(), thread_id(n))));
            }
            let first_id = msgs.first().map(|m| m.id);
            ctx.store.write(|tx| {
                if let Some(p) = &plan {
                    apply_doc_plan(tx, id, p, now)?;
                }
                tx.execute(
                    "UPDATE thread SET severity = ?3, anchor = ?4, path = ?5, quote = ?6, at = ?7, sha = ?8, side = ?9, \
                     line_start = ?10, line_end = ?11, suggestion = ?12, source = ?13, outdated = 0, updated_at = ?14 \
                     WHERE review_id = ?1 AND n = ?2",
                    params![
                        id, n, severity.as_str(), anc.kind.as_str(), anc.path, anc.quote, anc.at, anc.sha,
                        anc.side.map(Side::as_str), anc.line_start, anc.line_end, a.suggestion, a.source, now
                    ],
                )
                .map_err(sql_err)?;
                if let Some(m) = first_id {
                    tx.execute("UPDATE message SET body = ?2, edited_at = ?3 WHERE id = ?1", params![m, a.body, now]).map_err(sql_err)?;
                }
                insert_event(tx, id, EventKind::ThreadUpdated, Some(n), now)?;
                touch_review(tx, id, now)
            })?;
            return Ok(ThreadAdded { review: row.rv(), created: false, changed: true, thread: thread_one(ctx, row, n)? });
        }
    }

    let (status, round) = match ctx.actor {
        Actor::Reviewer => (ThreadStatus::Draft, None),
        Actor::Agent => (ThreadStatus::Open, Some(row.round)),
    };
    let actor = ctx.actor;
    let n = ctx.store.write(|tx| {
        if let Some(p) = &plan {
            apply_doc_plan(tx, id, p, now)?;
        }
        let n: i64 = tx.query_row("SELECT next_thread FROM review WHERE id = ?1", [id], |r| r.get(0)).map_err(sql_err)?;
        tx.execute("UPDATE review SET next_thread = next_thread + 1, updated_at = ?2 WHERE id = ?1", params![id, now])
            .map_err(sql_err)?;
        tx.execute(
            "INSERT INTO thread (review_id, n, author, key, source, severity, status, anchor, path, quote, at, sha, side, \
             line_start, line_end, suggestion, created_at, updated_at) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?17)",
            params![
                id, n, actor.as_str(), a.key, a.source, severity.as_str(), status.as_str(), anc.kind.as_str(), anc.path,
                anc.quote, anc.at, anc.sha, anc.side.map(Side::as_str), anc.line_start, anc.line_end, a.suggestion, now
            ],
        )
        .map_err(sql_err)?;
        tx.execute(
            "INSERT INTO message (review_id, thread_n, author, body, round, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![id, n, actor.as_str(), a.body, round, now],
        )
        .map_err(sql_err)?;
        insert_event(tx, id, EventKind::ThreadAdded, Some(n), now)?;
        Ok(n)
    })?;
    Ok(ThreadAdded { review: row.rv(), created: true, changed: true, thread: thread_one(ctx, row, n)? })
}

#[derive(Default)]
pub struct ListArgs {
    pub author: Option<Actor>,
    pub waiting: bool,
    pub status: Option<ThreadStatus>,
    pub severity: Option<Severity>,
    pub file: Option<String>,
    pub limit: Option<usize>,
    pub cursor: Option<String>,
}

pub fn list(ctx: &Ctx, row: &ReviewRow, a: ListArgs) -> Result<ThreadList> {
    if a.limit == Some(0) {
        return Err(TrvError::invalid("--limit must be at least 1"));
    }
    let file = a.file.as_deref().map(|f| review_path(ctx, row, f));
    let msgs = load_messages(ctx.store.conn(), row.id, None, false)?;
    let threads: Vec<Thread> = load_threads(ctx.store.conn(), row.id, None)?
        .iter()
        .filter(|t| ctx.actor == Actor::Reviewer || t.status != ThreadStatus::Draft)
        .map(|t| thread_payload(t, &msgs, ctx.actor))
        .filter(|t| a.author.is_none_or(|x| t.author == x))
        .filter(|t| !a.waiting || t.waiting)
        .filter(|t| a.status.is_none_or(|x| t.status == x))
        .filter(|t| a.severity.is_none_or(|x| t.severity == x))
        .filter(|t| file.as_ref().is_none_or(|f| t.anchor.path.as_ref() == Some(f)))
        .collect();
    let (threads, next_cursor) = page(threads, a.limit, a.cursor.as_deref())?;
    Ok(ThreadList { review: row.rv(), threads, next_cursor })
}

/// Loads a thread the current actor may see (agents never see draft threads).
fn visible(ctx: &Ctx, row: &ReviewRow, raw: &str) -> Result<ThreadRow> {
    let n = parse_thread_id(raw)?;
    let t = load_thread(ctx.store.conn(), row, n)?;
    if ctx.actor == Actor::Agent && t.status == ThreadStatus::Draft {
        return Err(TrvError::not_found(format!("thread '{raw}' not found in {}", row.rv()))
            .hint(format!("Run `trv thread list {}` to see valid ids.", row.rv())));
    }
    Ok(t)
}

pub fn show(ctx: &Ctx, row: &ReviewRow, raw: &str) -> Result<ThreadOne> {
    let t = visible(ctx, row, raw)?;
    Ok(ThreadOne { review: row.rv(), thread: thread_one(ctx, row, t.n)? })
}

pub fn reply(ctx: &mut Ctx, row: &ReviewRow, raw: &str, body: String, outcome: Option<Outcome>) -> Result<ThreadReplied> {
    row.require_active()?;
    let t = visible(ctx, row, raw)?;
    require_body(&body)?;
    match (ctx.actor, outcome) {
        (Actor::Agent, None) => {
            return Err(TrvError::invalid("agents reply with --outcome fixed, pushback, or question")
                .hint(format!("`trv thread reply {} {} --outcome fixed --body TEXT`", row.rv(), thread_id(t.n))));
        }
        (Actor::Reviewer, Some(_)) => return Err(TrvError::invalid("--outcome is only for agent replies")),
        _ => {}
    }
    if t.status == ThreadStatus::Resolved {
        return Err(TrvError::conflict(format!("thread {} is resolved", thread_id(t.n)))
            .hint(format!("Reopen it first: `trv thread reopen {} {} --as reviewer`", row.rv(), thread_id(t.n))));
    }
    let round = (ctx.actor == Actor::Agent).then_some(row.round);
    let (id, n, now, actor) = (row.id, t.n, ctx.now(), ctx.actor);
    let mid = ctx.store.write(|tx| {
        tx.execute(
            "INSERT INTO message (review_id, thread_n, author, outcome, body, round, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![id, n, actor.as_str(), outcome.map(Outcome::as_str), body, round, now],
        )
        .map_err(sql_err)?;
        let mid = tx.last_insert_rowid();
        tx.execute("UPDATE thread SET updated_at = ?3 WHERE review_id = ?1 AND n = ?2", params![id, n, now]).map_err(sql_err)?;
        insert_event(tx, id, EventKind::MessageAdded, Some(n), now)?;
        touch_review(tx, id, now)?;
        Ok(mid)
    })?;
    let th = thread_one(ctx, row, n)?;
    let message = th.messages.iter().find(|m| m.id == message_id(mid)).cloned().ok_or_else(|| TrvError::internal("reply vanished"))?;
    Ok(ThreadReplied { review: row.rv(), thread: th.id, message, waiting: th.waiting })
}

fn update_thread(ctx: &mut Ctx, row: &ReviewRow, n: i64, sql: &str, value: &str, kind: EventKind) -> Result<ThreadOne> {
    let (id, now) = (row.id, ctx.now());
    ctx.store.write(|tx| {
        tx.execute(sql, params![id, n, value, now]).map_err(sql_err)?;
        insert_event(tx, id, kind, Some(n), now)?;
        touch_review(tx, id, now)
    })?;
    Ok(ThreadOne { review: row.rv(), thread: thread_one(ctx, row, n)? })
}

pub fn severity(ctx: &mut Ctx, row: &ReviewRow, raw: &str, sev: Severity) -> Result<ThreadOne> {
    ctx.require_reviewer("thread severity")?;
    row.require_active()?;
    let t = visible(ctx, row, raw)?;
    if t.severity == sev {
        return Ok(ThreadOne { review: row.rv(), thread: thread_one(ctx, row, t.n)? });
    }
    update_thread(ctx, row, t.n, "UPDATE thread SET severity = ?3, updated_at = ?4 WHERE review_id = ?1 AND n = ?2", sev.as_str(), EventKind::ThreadUpdated)
}

pub fn set_status(ctx: &mut Ctx, row: &ReviewRow, raw: &str, to: ThreadStatus) -> Result<ThreadOne> {
    let (verb, from) = match to {
        ThreadStatus::Resolved => ("thread resolve", ThreadStatus::Open),
        _ => ("thread reopen", ThreadStatus::Resolved),
    };
    ctx.require_reviewer(verb)?;
    row.require_active()?;
    let t = visible(ctx, row, raw)?;
    if t.status != from {
        let hint = if t.status == ThreadStatus::Draft {
            format!("Send it first: `trv round send {} --thread {} --as reviewer`", row.rv(), thread_id(t.n))
        } else {
            format!("Run `trv thread show {} {}` to see its state.", row.rv(), thread_id(t.n))
        };
        return Err(TrvError::conflict(format!("thread {} is {}, not {from}", thread_id(t.n), t.status)).hint(hint));
    }
    update_thread(ctx, row, t.n, "UPDATE thread SET status = ?3, updated_at = ?4 WHERE review_id = ?1 AND n = ?2", to.as_str(), EventKind::ThreadUpdated)
}

/// Writes the thread's suggestion over its quote (document) or its new-side
/// lines (code, in the working tree). Applies once, and only while the file
/// still holds the anchored text.
pub fn apply(ctx: &mut Ctx, row: &ReviewRow, raw: &str, dry_run: bool) -> Result<ThreadOne> {
    ctx.require_reviewer("thread apply")?;
    row.require_active()?;
    let t = visible(ctx, row, raw)?;
    let id = thread_id(t.n);
    let Some(suggestion) = &t.suggestion else {
        return Err(TrvError::invalid(format!("thread {id} has no suggestion")));
    };
    if t.applied_at.is_some() {
        return Err(TrvError::conflict(format!("thread {id} was already applied")));
    }
    let path = t.path.clone().ok_or_else(|| TrvError::invalid(format!("thread {id} is not on a quote or lines")))?;
    let full = Path::new(&row.root).join(&path);
    let bytes = std::fs::read(&full).map_err(|e| TrvError::not_found(format!("cannot read {path}: {e}")))?;
    let changed = || {
        TrvError::conflict(format!("{path} no longer holds the text of thread {id}"))
            .hint(format!("Run `trv review refresh {}`, then look at the thread again.", row.rv()))
    };
    let new_bytes = match (t.anchor, &t.quote) {
        (AnchorKind::Text, Some(quote)) => {
            let at = t.at.unwrap_or_default() as usize;
            replace_text(&bytes, at, quote, suggestion).ok_or_else(changed)?
        }
        (AnchorKind::Lines, Some(quote)) => {
            if t.side != Some(Side::New) {
                return Err(TrvError::invalid(format!("thread {id} is on old-side lines; only new-side lines can be applied")));
            }
            let (a, b) = (t.line_start.unwrap_or_default() as usize, t.line_end.unwrap_or_default() as usize);
            replace_lines(&bytes, a, b, quote, suggestion).ok_or_else(changed)?
        }
        _ => return Err(TrvError::invalid(format!("thread {id} is not on a quote or lines"))),
    };
    if dry_run {
        return Ok(ThreadOne { review: row.rv(), thread: thread_one(ctx, row, t.n)? });
    }
    std::fs::write(&full, new_bytes).map_err(|e| TrvError::internal(format!("cannot write {path}: {e}")))?;
    if row.kind == ReviewKind::Doc {
        crate::review::refresh_docs(ctx, row, Some(&path))?;
    }
    let now = ctx.now().to_string();
    update_thread(ctx, row, t.n, "UPDATE thread SET applied_at = ?3, updated_at = ?4 WHERE review_id = ?1 AND n = ?2", &now, EventKind::ThreadUpdated)
}

/// `bytes` with the normalized span `at..at+quote.len()` replaced, keeping the
/// file's BOM and `\r\n` line ends. None when the span no longer holds `quote`.
fn replace_text(bytes: &[u8], at: usize, quote: &str, with: &str) -> Option<Vec<u8>> {
    let (bom, body) = match bytes.strip_prefix(b"\xEF\xBB\xBF") {
        Some(rest) => (&bytes[..3], rest),
        None => (&bytes[..0], bytes),
    };
    let text = std::str::from_utf8(body).ok()?;
    let crlf = text.contains("\r\n");
    // Raw offset of each normalized offset: a `\r` before `\n` has no normalized byte.
    let raw_at = |norm: usize| -> Option<usize> {
        let mut n = 0;
        let b = text.as_bytes();
        for i in 0..=b.len() {
            if n == norm {
                return Some(i);
            }
            if i == b.len() {
                break;
            }
            if !(b[i] == b'\r' && b.get(i + 1) == Some(&b'\n')) {
                n += 1;
            }
        }
        None
    };
    let (x, y) = (raw_at(at)?, raw_at(at + quote.len())?);
    if text.get(x..y)?.replace("\r\n", "\n") != quote {
        return None;
    }
    let with = if crlf { with.replace('\n', "\r\n") } else { with.to_string() };
    Some([bom, &body[..x], with.as_bytes(), &body[y..]].concat())
}

/// `bytes` with 1-based lines `a..=b` replaced by `with`, keeping the line
/// end the file uses. None when those lines no longer equal `quote`.
fn replace_lines(bytes: &[u8], a: usize, b: usize, quote: &str, with: &str) -> Option<Vec<u8>> {
    let text = std::str::from_utf8(bytes).ok()?;
    let lines: Vec<&str> = text.split_inclusive('\n').collect();
    if a == 0 || b > lines.len() || a > b {
        return None;
    }
    let strip = |l: &str| l.trim_end_matches('\n').trim_end_matches('\r').to_string();
    let current: Vec<String> = lines[a - 1..b].iter().map(|l| strip(l)).collect();
    if current.join("\n") != quote {
        return None;
    }
    let eol = if lines[b - 1].ends_with("\r\n") {
        "\r\n"
    } else if lines[b - 1].ends_with('\n') {
        "\n"
    } else {
        ""
    };
    let body = with.strip_suffix('\n').unwrap_or(with);
    let mut out = String::with_capacity(text.len() + with.len());
    for l in &lines[..a - 1] {
        out.push_str(l);
    }
    out.push_str(&if eol == "\r\n" { body.replace('\n', "\r\n") } else { body.to_string() });
    out.push_str(eol);
    for l in &lines[b..] {
        out.push_str(l);
    }
    Some(out.into_bytes())
}

pub fn seen(ctx: &mut Ctx, row: &ReviewRow, raw: &str) -> Result<ThreadOne> {
    ctx.require_reviewer("thread seen")?;
    row.require_active()?;
    let t = visible(ctx, row, raw)?;
    let unseen: i64 = ctx
        .store
        .conn()
        .query_row(
            "SELECT count(*) FROM message WHERE review_id = ?1 AND thread_n = ?2 AND author = 'agent' AND seen = 0",
            params![row.id, t.n],
            |r| r.get(0),
        )
        .map_err(sql_err)?;
    if unseen == 0 {
        return Ok(ThreadOne { review: row.rv(), thread: thread_one(ctx, row, t.n)? });
    }
    let (id, n, now) = (row.id, t.n, ctx.now());
    ctx.store.write(|tx| {
        tx.execute("UPDATE message SET seen = 1 WHERE review_id = ?1 AND thread_n = ?2 AND author = 'agent'", params![id, n])
            .map_err(sql_err)?;
        insert_event(tx, id, EventKind::SeenChanged, Some(n), now)?;
        Ok(())
    })?;
    Ok(ThreadOne { review: row.rv(), thread: thread_one(ctx, row, n)? })
}

// ---------- drafts and rounds ----------

pub fn draft_list(ctx: &Ctx, row: &ReviewRow, limit: Option<usize>, cursor: Option<&str>) -> Result<DraftList> {
    if limit == Some(0) {
        return Err(TrvError::invalid("--limit must be at least 1"));
    }
    let drafts: Vec<Draft> = load_messages(ctx.store.conn(), row.id, None, true)?
        .iter()
        .map(|m| Draft { thread: thread_id(m.thread_n), message: m.to_payload() })
        .collect();
    let (drafts, next_cursor) = page(drafts, limit, cursor)?;
    Ok(DraftList { review: row.rv(), drafts, next_cursor })
}

fn draft_message(ctx: &Ctx, row: &ReviewRow, raw: &str) -> Result<MessageRow> {
    let m = load_message(ctx.store.conn(), row, parse_message_id(raw)?)?;
    if m.round.is_some() {
        return Err(TrvError::conflict(format!("message {raw} was already sent; only drafts can change"))
            .hint(format!("Run `trv draft list {}` to see drafts.", row.rv())));
    }
    Ok(m)
}

pub fn draft_edit(ctx: &mut Ctx, row: &ReviewRow, raw: &str, body: String) -> Result<DraftEdited> {
    ctx.require_reviewer("draft edit")?;
    row.require_active()?;
    let m = draft_message(ctx, row, raw)?;
    require_body(&body)?;
    let (id, now) = (row.id, ctx.now());
    ctx.store.write(|tx| {
        tx.execute("UPDATE message SET body = ?2, edited_at = ?3 WHERE id = ?1", params![m.id, body, now]).map_err(sql_err)?;
        insert_event(tx, id, EventKind::MessageEdited, Some(m.thread_n), now)?;
        touch_review(tx, id, now)
    })?;
    let m = load_message(ctx.store.conn(), row, m.id)?;
    Ok(DraftEdited { review: row.rv(), thread: thread_id(m.thread_n), message: m.to_payload() })
}

pub fn draft_rm(ctx: &mut Ctx, row: &ReviewRow, raw: &str, dry_run: bool) -> Result<DraftRemoved> {
    ctx.require_reviewer("draft rm")?;
    row.require_active()?;
    let m = draft_message(ctx, row, raw)?;
    let t = load_thread(ctx.store.conn(), row, m.thread_n)?;
    let count = load_messages(ctx.store.conn(), row.id, Some(t.n), false)?.len();
    let thread_removed = t.status == ThreadStatus::Draft && count == 1;
    if !dry_run {
        let (id, now) = (row.id, ctx.now());
        ctx.store.write(|tx| {
            tx.execute("DELETE FROM message WHERE id = ?1", [m.id]).map_err(sql_err)?;
            if thread_removed {
                tx.execute("DELETE FROM thread WHERE review_id = ?1 AND n = ?2", params![id, t.n]).map_err(sql_err)?;
            }
            insert_event(tx, id, EventKind::MessageRemoved, Some(t.n), now)?;
            touch_review(tx, id, now)
        })?;
    }
    Ok(DraftRemoved { review: row.rv(), id: message_id(m.id), thread: thread_id(t.n), thread_removed, dry_run })
}

pub fn round_send(ctx: &mut Ctx, row: &ReviewRow, thread: Option<&str>) -> Result<RoundSent> {
    ctx.require_reviewer("round send")?;
    row.require_active()?;
    let only = match thread {
        Some(raw) => Some(load_thread(ctx.store.conn(), row, parse_thread_id(raw)?)?.n),
        None => None,
    };
    let drafts = load_messages(ctx.store.conn(), row.id, only, true)?;
    if drafts.is_empty() {
        return Err(TrvError::conflict("no drafts to send").hint(format!("Run `trv draft list {}` to see drafts.", row.rv())));
    }
    let mut threads: Vec<i64> = drafts.iter().map(|m| m.thread_n).collect();
    threads.sort_unstable();
    threads.dedup();
    let (id, now) = (row.id, ctx.now());
    let round = row.round + 1;
    ctx.store.write(|tx| {
        for m in &drafts {
            tx.execute("UPDATE message SET round = ?2 WHERE id = ?1", params![m.id, round]).map_err(sql_err)?;
        }
        for n in &threads {
            tx.execute(
                "UPDATE thread SET status = 'open', updated_at = ?3 WHERE review_id = ?1 AND n = ?2 AND status = 'draft'",
                params![id, n, now],
            )
            .map_err(sql_err)?;
        }
        tx.execute("UPDATE review SET round = ?2, updated_at = ?3 WHERE id = ?1", params![id, round, now]).map_err(sql_err)?;
        insert_event(tx, id, EventKind::RoundSent, only, now)?;
        Ok(())
    })?;
    Ok(RoundSent {
        review: row.rv(),
        round,
        threads: threads.into_iter().map(thread_id).collect(),
        messages: drafts.iter().map(|m| message_id(m.id)).collect(),
    })
}
