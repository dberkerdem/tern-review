//! Reviews: create, resolve, list, show, refresh, close, reopen, pin, rm, open, prune.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use trv_contract::*;
use trv_store::rusqlite::{Connection, OptionalExtension, params};
use trv_store::sql_err;

use crate::git::{CommitInfo, DiffScope, FULL_CONTEXT};
use crate::model::*;
use crate::{Ctx, absolute, anchor, diff, relative, text, viewed};

// ---------- resolution ----------

/// Resolves `RV`: an id, a pointer file path, or (omitted) the checkout's active review.
pub fn resolve(ctx: &mut Ctx, rv: Option<&str>) -> Result<ReviewRow> {
    match rv {
        Some(s) if parse_review_id(s).is_some() => load_review(ctx.store.conn(), parse_review_id(s).unwrap_or_default()),
        Some(s) => resolve_pointer(ctx, s),
        None => resolve_from_cwd(ctx),
    }
}

fn resolve_pointer(ctx: &mut Ctx, raw: &str) -> Result<ReviewRow> {
    let path = absolute(&ctx.cwd, Path::new(raw));
    if !path.is_file() {
        return Err(TrvError::not_found(format!("review '{raw}' not found (not an id like rv_42, nor a .review file)"))
            .hint("Run `trv review list --all` to see valid ids."));
    }
    let id = read_pointer(&path)?;
    let row = load_review(ctx.store.conn(), id)?;
    let in_checkout = path.parent().filter(|p| p.file_name().is_some_and(|n| n == ".tern-review")).and_then(Path::parent);
    if let (Some(checkout), Some(_)) = (in_checkout, &row.repo) {
        let checkout = absolute(&ctx.cwd, checkout).to_string_lossy().into_owned();
        if checkout != row.root {
            let now = ctx.now();
            ctx.store.write(|tx| {
                tx.execute("UPDATE review SET root = ?2, updated_at = ?3 WHERE id = ?1", params![row.id, checkout, now])
                    .map_err(sql_err)?;
                insert_event(tx, row.id, EventKind::ReviewUpdated, None, now)?;
                Ok(())
            })?;
            ctx.notes.push(format!("{} moved: root updated from {} to {}", row.rv(), row.root, checkout));
            return load_review(ctx.store.conn(), id);
        }
    }
    Ok(row)
}

pub fn read_pointer(path: &Path) -> Result<i64> {
    let bad = || TrvError::invalid(format!("{} is not a tern-review pointer file", path.display()));
    let raw = std::fs::read_to_string(path).map_err(|_| bad())?;
    let v: serde_json::Value = serde_json::from_str(&raw).map_err(|_| bad())?;
    if v.get("v").and_then(|x| x.as_i64()) != Some(1) {
        return Err(bad());
    }
    v.get("id").and_then(|x| x.as_i64()).filter(|n| *n > 0).ok_or_else(bad)
}

fn checkout_root(ctx: &Ctx, dir: &Path) -> Result<PathBuf> {
    Ok(match ctx.git.toplevel(dir)? {
        Some(t) => absolute(dir, &t),
        None => absolute(dir, Path::new(".")),
    })
}

fn resolve_from_cwd(ctx: &mut Ctx) -> Result<ReviewRow> {
    let root = checkout_root(ctx, &ctx.cwd)?.to_string_lossy().into_owned();
    let rows = load_reviews(ctx.store.conn(), "WHERE root = ?1 AND state = 'active' ORDER BY id DESC", &[&root])?;
    match rows.len() {
        0 => Err(TrvError::not_found(format!("no active review for {root}"))
            .hint("Create one: `trv review create --doc FILE` or `trv review create --base BRANCH`")),
        1 => Ok(rows.into_iter().next().unwrap_or_else(|| unreachable!())),
        _ => Err(TrvError::invalid(format!(
            "several active reviews for {root}: {}; name one",
            rows.iter().map(ReviewRow::rv).collect::<Vec<_>>().join(", ")
        ))
        .hint("Run `trv review list` to see them.")),
    }
}

// ---------- create ----------

pub struct DocCreate {
    pub files: Vec<PathBuf>,
    pub title: Option<String>,
    pub reuse: bool,
    pub agent_command: Option<String>,
}

pub struct GitCreate {
    pub base: Option<String>,
    pub head: Option<String>,
    pub title: Option<String>,
    pub reuse: bool,
    pub agent_command: Option<String>,
}

/// Reads a reviewed file as normalized text; `None` if it does not exist.
/// A media file has no text: it reads as one digest line of its bytes, so
/// the document hash and the viewed mark still follow its content.
pub fn read_doc(root: &str, path: &str) -> Result<Option<String>> {
    let full = Path::new(root).join(path);
    match std::fs::read(&full) {
        Ok(b) if text::is_media(path) => Ok(Some(format!("media sha256 {}\n", text::sha256_hex(&b)))),
        Ok(b) => text::normalize(&b, path).map(Some),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(TrvError::internal(format!("cannot read {}: {e}", full.display()))),
    }
}

fn common_dir(paths: &[PathBuf]) -> PathBuf {
    let mut common: PathBuf = paths[0].parent().map(Path::to_path_buf).unwrap_or_default();
    for p in &paths[1..] {
        while !p.starts_with(&common) {
            if !common.pop() {
                break;
            }
        }
    }
    common
}

pub fn create_doc(ctx: &mut Ctx, args: DocCreate) -> Result<ReviewCreated> {
    if args.files.is_empty() {
        return Err(TrvError::invalid("--doc needs at least one file"));
    }
    let mut files = Vec::new();
    for f in &args.files {
        let p = absolute(&ctx.cwd, f);
        if !p.is_file() {
            return Err(TrvError::not_found(format!("file '{}' not found", f.display())));
        }
        if !files.contains(&p) {
            files.push(p);
        }
    }
    let dir_of = |p: &PathBuf| p.parent().map(Path::to_path_buf).unwrap_or_default();
    let first_top = ctx.git.toplevel(&dir_of(&files[0]))?.map(|t| absolute(&ctx.cwd, &t));
    for f in &files[1..] {
        let top = ctx.git.toplevel(&dir_of(f))?.map(|t| absolute(&ctx.cwd, &t));
        if top != first_top {
            return Err(TrvError::invalid(format!(
                "{} and {} are in different checkouts; review them separately",
                files[0].display(),
                f.display()
            )));
        }
    }
    let (root, repo) = match &first_top {
        Some(t) => (t.clone(), Some(ctx.git.dirs(t)?.1.to_string_lossy().into_owned())),
        None => {
            if !ctx.config.outside_git() {
                return Err(TrvError::invalid(format!(
                    "{} is outside any git checkout; document reviews outside git are off (docs.outside_git)",
                    files[0].display()
                ))
                .hint("Turn them on: `trv config set docs.outside_git true`"));
            }
            (common_dir(&files), None)
        }
    };
    let root_s = root.to_string_lossy().into_owned();
    let mut docs: Vec<(String, String)> = Vec::new();
    for f in &files {
        let rel = relative(&root, f).ok_or_else(|| TrvError::invalid(format!("{} is not inside {}", f.display(), root.display())))?;
        let txt = read_doc(&root_s, &rel)?.ok_or_else(|| TrvError::not_found(format!("file '{rel}' not found")))?;
        docs.push((rel, txt));
    }

    if args.reuse {
        let want: HashSet<&str> = docs.iter().map(|(p, _)| p.as_str()).collect();
        let rows = load_reviews(ctx.store.conn(), "WHERE root = ?1 AND kind = 'doc' AND state = 'active' ORDER BY id DESC", &[&root_s])?;
        for row in rows {
            let have = doc_paths(ctx.store.conn(), row.id)?;
            if have.iter().map(String::as_str).collect::<HashSet<_>>() == want {
                let review = payload(ctx, &row)?;
                return Ok(ReviewCreated { id: row.rv(), created: false, review });
            }
        }
    }

    if repo.is_some() {
        ctx.git.exclude_pointer_dir(&root)?;
    }
    let title = args.title.clone().unwrap_or_else(|| {
        let name = docs[0].0.rsplit('/').next().unwrap_or(&docs[0].0).to_string();
        if docs.len() > 1 { format!("{name} +{}", docs.len() - 1) } else { name }
    });
    let now = ctx.now();
    let id = ctx.store.write(|tx| {
        tx.execute(
            "INSERT INTO review (kind, root, repo, title, state, agent_command, created_at, updated_at) \
             VALUES ('doc', ?1, ?2, ?3, 'active', ?4, ?5, ?5)",
            params![root_s, repo, title, args.agent_command, now],
        )
        .map_err(sql_err)?;
        let id = tx.last_insert_rowid();
        for (i, (path, txt)) in docs.iter().enumerate() {
            tx.execute(
                "INSERT INTO document (review_id, path, position, hash, text) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![id, path, i as i64, text::sha256_hex(txt.as_bytes()), txt],
            )
            .map_err(sql_err)?;
        }
        Ok(id)
    })?;
    finish_create(ctx, id)
}

fn finish_create(ctx: &mut Ctx, id: i64) -> Result<ReviewCreated> {
    let row = load_review(ctx.store.conn(), id)?;
    write_pointer(ctx, &row)?;
    let review = payload(ctx, &row)?;
    Ok(ReviewCreated { id: row.rv(), created: true, review })
}

pub fn write_pointer(ctx: &Ctx, row: &ReviewRow) -> Result<PathBuf> {
    let p = row.pointer(ctx.data());
    if let Some(dir) = p.parent() {
        std::fs::create_dir_all(dir).map_err(|e| TrvError::internal(format!("cannot create {}: {e}", dir.display())))?;
    }
    std::fs::write(&p, format!("{{\"v\":1,\"id\":{}}}\n", row.id))
        .map_err(|e| TrvError::internal(format!("cannot write {}: {e}", p.display())))?;
    Ok(p)
}

pub fn doc_paths(conn: &Connection, id: i64) -> Result<Vec<String>> {
    let mut st = conn.prepare("SELECT path FROM document WHERE review_id = ?1 ORDER BY position").map_err(sql_err)?;
    let rows = st.query_map([id], |r| r.get::<_, String>(0)).map_err(sql_err)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(sql_err)
}

pub fn create_git(ctx: &mut Ctx, args: GitCreate) -> Result<ReviewCreated> {
    let root = ctx
        .git
        .toplevel(&ctx.cwd)?
        .map(|t| absolute(&ctx.cwd, &t))
        .ok_or_else(|| TrvError::invalid("not inside a git checkout; code reviews need one").hint("For a document, run `trv review create --doc FILE`."))?;
    let base = match args.base.clone().or_else(|| ctx.config.default_base()) {
        Some(b) => b,
        None => ctx.git.default_base(&root)?.ok_or_else(|| {
            TrvError::invalid("no --base given, review.default_base is not set, and origin/HEAD is missing")
                .hint("Pass the base branch: `trv review create --base main`")
        })?,
    };
    let head = match args.head.clone() {
        Some(h) => h,
        None => ctx.git.current_head(&root)?,
    };
    let commits = ctx.git.commits(&root, &base, &head)?;
    let root_s = root.to_string_lossy().into_owned();
    if args.reuse {
        let rows = load_reviews(
            ctx.store.conn(),
            "WHERE root = ?1 AND kind = 'git' AND state = 'active' AND base = ?2 AND head = ?3 ORDER BY id DESC",
            &[&root_s, &base, &head],
        )?;
        if let Some(row) = rows.into_iter().next() {
            let review = payload(ctx, &row)?;
            return Ok(ReviewCreated { id: row.rv(), created: false, review });
        }
    }
    let shas: Vec<String> = commits.iter().map(|c| c.sha.clone()).collect();
    let pids = ctx.git.patch_ids(&root, &shas)?;
    let repo = ctx.git.dirs(&root)?.1.to_string_lossy().into_owned();
    ctx.git.exclude_pointer_dir(&root)?;
    let title = args.title.clone().unwrap_or_else(|| format!("{head} vs {base}"));
    let now = ctx.now();
    let id = ctx.store.write(|tx| {
        tx.execute(
            "INSERT INTO review (kind, root, repo, base, head, title, state, agent_command, created_at, updated_at) \
             VALUES ('git', ?1, ?2, ?3, ?4, ?5, 'active', ?6, ?7, ?7)",
            params![root_s, repo, base, head, title, args.agent_command, now],
        )
        .map_err(sql_err)?;
        let id = tx.last_insert_rowid();
        for (i, c) in commits.iter().enumerate() {
            tx.execute(
                "INSERT INTO \"commit\" (review_id, sha, patch_id, position, subject) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![id, c.sha, pids[i], i as i64, c.subject],
            )
            .map_err(sql_err)?;
        }
        Ok(id)
    })?;
    finish_create(ctx, id)
}

// ---------- payloads ----------

/// Review payload with file counts computed from disk / git.
pub fn payload(ctx: &Ctx, row: &ReviewRow) -> Result<Review> {
    let files = if row.orphaned() {
        (0, 0)
    } else {
        match row.kind {
            ReviewKind::Doc => {
                let st = viewed::doc_status(ctx, row)?;
                (st.iter().filter(|d| d.viewed).count() as u32, st.len() as u32)
            }
            ReviewKind::Git => match commit_rows(ctx.store.conn(), row.id).and_then(|c| commits_payload(ctx, row, &c, None, None)) {
                Ok(cs) => count_commit_files(&cs),
                Err(_) => (0, 0),
            },
        }
    };
    row.to_payload(ctx.store.conn(), ctx.data(), files)
}

fn count_commit_files(cs: &[Commit]) -> (u32, u32) {
    let all = cs.iter().flat_map(|c| c.files.iter());
    let (mut v, mut t) = (0, 0);
    for f in all {
        t += 1;
        if f.viewed {
            v += 1;
        }
    }
    (v, t)
}

#[derive(Debug, Clone)]
pub struct CommitRow {
    pub sha: String,
    pub patch_id: String,
    pub position: i64,
    pub subject: String,
}

pub fn commit_rows(conn: &Connection, id: i64) -> Result<Vec<CommitRow>> {
    let mut st = conn
        .prepare("SELECT sha, patch_id, position, subject FROM \"commit\" WHERE review_id = ?1 ORDER BY position")
        .map_err(sql_err)?;
    let rows = st
        .query_map([id], |r| Ok(CommitRow { sha: r.get(0)?, patch_id: r.get(1)?, position: r.get(2)?, subject: r.get(3)? }))
        .map_err(sql_err)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(sql_err)
}

fn commit_files(diffs: &[FileDiff], marks: &HashMap<(String, String), String>, sha_key: &str) -> Vec<CommitFile> {
    diffs
        .iter()
        .map(|f| {
            let (additions, deletions) = diff::stats(f);
            CommitFile {
                path: f.path.clone(),
                old_path: f.old_path.clone(),
                status: f.status,
                viewed: marks.get(&(sha_key.to_string(), f.path.clone())).is_some_and(|m| *m == diff::fingerprint(f)),
                additions,
                deletions,
            }
        })
        .collect()
}

fn commits_payload(
    ctx: &Ctx, row: &ReviewRow, commits: &[CommitRow], with_diff: Option<(&str, &ShowArgs)>, mut snapshot: Option<&mut GitSnapshot>,
) -> Result<Vec<Commit>> {
    let marks = viewed::marks(ctx.store.conn(), row.id)?;
    let mut out = Vec::new();
    for c in commits {
        let root = Path::new(&row.root);
        let standard = match snapshot.as_deref_mut().and_then(|s| s.commit_diffs.remove(&c.sha)) {
            Some(d) => d,
            None => ctx.git.commit_diff(root, &c.sha)?,
        };
        let files = commit_files(&standard, &marks, &c.sha);
        let diff = match with_diff {
            Some((sha, args)) if sha == c.sha => Some(show_diff(ctx, root, DiffScope::Commit(sha), standard, args)?),
            _ => None,
        };
        out.push(Commit {
            sha: c.sha.clone(),
            patch_id: c.patch_id.clone(),
            position: c.position,
            subject: c.subject.clone(),
            files,
            diff,
        });
    }
    Ok(out)
}

// ---------- list / show ----------

pub struct ListArgs {
    pub all: bool,
    pub state: Option<ReviewState>,
    pub file: Option<PathBuf>,
    pub limit: Option<usize>,
    pub cursor: Option<String>,
}

pub fn page<T>(items: Vec<T>, limit: Option<usize>, cursor: Option<&str>) -> Result<(Vec<T>, Option<String>)> {
    let start: usize = match cursor {
        Some(c) => c.parse().map_err(|_| TrvError::invalid(format!("--cursor '{c}' is not a cursor from a previous page")))?,
        None => 0,
    };
    let total = items.len();
    let taken: Vec<T> = items.into_iter().skip(start).take(limit.unwrap_or(usize::MAX)).collect();
    let end = start + taken.len();
    Ok((taken, (end < total).then(|| end.to_string())))
}

pub fn list(ctx: &mut Ctx, args: ListArgs) -> Result<ReviewList> {
    if args.limit == Some(0) {
        return Err(TrvError::invalid("--limit must be at least 1"));
    }
    let rows = match (args.state, args.all) {
        (Some(s), _) => load_reviews(ctx.store.conn(), "WHERE state = ?1 ORDER BY updated_at DESC, id DESC", &[&s.as_str()])?,
        (None, true) => load_reviews(ctx.store.conn(), "ORDER BY updated_at DESC, id DESC", &[])?,
        (None, false) => load_reviews(ctx.store.conn(), "WHERE state = 'active' ORDER BY updated_at DESC, id DESC", &[])?,
    };
    let rows = match &args.file {
        Some(f) => {
            let want = absolute(&ctx.cwd, f);
            let mut keep = Vec::new();
            for r in rows {
                if r.kind == ReviewKind::Doc && doc_paths(ctx.store.conn(), r.id)?.iter().any(|p| absolute(Path::new(&r.root), Path::new(p)) == want) {
                    keep.push(r);
                }
            }
            keep
        }
        None => rows,
    };
    let (rows, next_cursor) = page(rows, args.limit, args.cursor.as_deref())?;
    let reviews = rows.iter().map(|r| payload(ctx, r)).collect::<Result<Vec<_>>>()?;
    Ok(ReviewList { reviews, next_cursor })
}

#[derive(Default)]
pub struct ShowArgs {
    pub refresh: bool,
    pub sha: Option<String>,
    pub combined: bool,
    pub working_tree: bool,
    pub since_last_look: bool,
    pub full_file: bool,
    pub file: Option<String>,
}

fn show_diff(
    ctx: &Ctx, root: &Path, scope: DiffScope<'_>, standard: impl AsRef<[FileDiff]> + Into<Vec<FileDiff>>, args: &ShowArgs,
) -> Result<Vec<FileDiff>> {
    if !args.full_file && args.file.is_none() {
        return Ok(standard.into());
    }
    let file = match args.file.as_deref() {
        Some(path) => {
            let Some(f) = standard.as_ref().iter().find(|f| f.path == path || f.old_path.as_deref() == Some(path)) else {
                return Ok(Vec::new());
            };
            Some(f)
        }
        None => None,
    };
    ctx.git.diff(root, scope, if args.full_file { FULL_CONTEXT } else { 3 }, file)
}

/// Git state read once for both refresh and show, so the two cannot mix
/// different commits, branch tips, or working-tree bases.
struct GitSnapshot {
    head_sha: String,
    combined_from: String,
    working_head: Option<String>,
    commits: Vec<CommitInfo>,
    commit_diffs: HashMap<String, Vec<FileDiff>>,
    combined: Vec<FileDiff>,
    working: Vec<FileDiff>,
    working_view: Option<Vec<FileDiff>>,
    full_file: bool,
}

impl GitSnapshot {
    fn refresh(ctx: &mut Ctx, row: &ReviewRow, base: &str, head: &str, args: &ShowArgs) -> Result<Option<Self>> {
        let root = Path::new(&row.root);
        for _ in 0..3 {
            let working_head = ctx.git.head_commit(root)?;
            let (_, head_sha, merge_base) = ctx.git.range_refs(root, base, head)?;
            let commits = ctx.git.commits_from(root, &head_sha, merge_base.as_deref())?;
            let mut commit_diffs = HashMap::with_capacity(commits.len());
            for c in &commits {
                commit_diffs.insert(c.sha.clone(), ctx.git.commit_diff(root, &c.sha)?);
            }
            let combined_from = match merge_base.as_deref() {
                Some(mb) => mb.to_string(),
                None => ctx.git.empty_tree(root)?,
            };
            let combined = ctx.git.diff(root, DiffScope::Range(&combined_from, &head_sha), 3, None)?;
            let working = ctx.git.working_tree_diff_at(root, working_head.as_deref(), 3, None)?;
            let working_view = if args.working_tree && (args.full_file || args.file.is_some()) {
                // Use the same Git pathspec and rename handling as a plain show.
                let scope = DiffScope::WorkingTreeAt(working_head.as_deref());
                Some(show_diff(ctx, root, scope, working.as_slice(), args)?)
            } else {
                None
            };
            if ctx.git.head_commit(root)? != working_head {
                continue;
            }
            let git = Self {
                head_sha, combined_from, working_head, commits, commit_diffs, combined, working, working_view, full_file: args.full_file,
            };
            if refresh_git(ctx, row, Some(&git))? {
                return Ok(Some(git));
            }
            // A scoped diff can differ even on a stable checkout. Fall back to
            // ordinary refresh + show rather than retrying a permanent mismatch.
            refresh_git(ctx, row, None)?;
            return Ok(None);
        }
        Err(TrvError::busy(format!("repository changed while reading {base}..{head}")).hint("Run the command again."))
    }

    fn combined_scope(&self) -> DiffScope<'_> {
        DiffScope::Range(&self.combined_from, &self.head_sha)
    }

    fn working_scope(&self) -> DiffScope<'_> {
        DiffScope::WorkingTreeAt(self.working_head.as_deref())
    }
}

// Against a pinned base the ordered edits identify the result independently
// of context. A type change can emit both a delete and an add for one path.
fn same_edits(working: &[FileDiff], path: &str, read: &[FileDiff]) -> bool {
    fn edits(file: &FileDiff) -> impl Iterator<Item = &DiffLine> {
        file.hunks.iter().flat_map(|h| &h.lines).filter(|l| l.kind != LineKind::Context)
    }
    let mut selected = working.iter().filter(|f| f.path == path);
    for b in read {
        let Some(a) = selected.next() else { return false };
        if a.path != b.path || a.old_path != b.old_path || a.status != b.status || !edits(a).eq(edits(b)) {
            return false;
        }
    }
    selected.next().is_none()
}

pub fn show(ctx: &mut Ctx, row: ReviewRow, args: ShowArgs) -> Result<ReviewShow> {
    let scopes = usize::from(args.sha.is_some()) + usize::from(args.combined) + usize::from(args.working_tree);
    if scopes > 1 {
        return Err(TrvError::invalid("pass at most one of --sha, --combined, or --working-tree"));
    }
    if args.full_file || args.file.is_some() {
        if row.kind == ReviewKind::Doc {
            return Err(TrvError::invalid("--full-file and --file are only for code reviews")
                .hint("Omit --full-file and --file to show a document review."));
        }
        if scopes == 0 {
            return Err(TrvError::invalid("--full-file and --file need a diff scope")
                .hint("Pass --combined, --working-tree or --sha SHA."));
        }
    }
    let mut snapshot = None;
    let row = if args.refresh && row.state == ReviewState::Active && !row.orphaned() {
        match row.kind {
            ReviewKind::Doc => {
                refresh(ctx, &row)?;
            }
            ReviewKind::Git => {
                if let (Some(base), Some(head)) = (row.base.as_deref(), row.head.as_deref()) {
                    snapshot = GitSnapshot::refresh(ctx, &row, base, head, &args)?;
                }
            }
        }
        load_review(ctx.store.conn(), row.id)?
    } else {
        row
    };
    let conn = ctx.store.conn();
    let messages = load_messages(conn, row.id, None, false)?;
    let mut threads: Vec<Thread> = load_threads(conn, row.id, None)?
        .iter()
        .filter(|t| ctx.actor == Actor::Reviewer || t.status != ThreadStatus::Draft)
        .map(|t| thread_payload(t, &messages, ctx.actor))
        .collect();
    let mut documents = None;
    let mut commits = None;
    let mut combined_files = None;
    let mut combined_diff = None;
    let mut working_files = None;
    let mut working_diff = None;
    let mut last_look = None;
    let files;
    match row.kind {
        ReviewKind::Doc => {
            if scopes != 0 || args.since_last_look {
                return Err(TrvError::invalid("--sha, --combined, --working-tree and --since-last-look are only for code reviews"));
            }
            let status = viewed::doc_status(ctx, &row)?;
            let mut docs = Vec::new();
            for d in viewed::documents(conn, row.id)? {
                let blocks = text::blocks_for(&d.path, &d.text);
                for t in threads.iter_mut().filter(|t| t.anchor.path.as_deref() == Some(d.path.as_str())) {
                    if let Some(at) = t.anchor.at {
                        t.anchor.block = text::block_of(&blocks, at);
                    }
                }
                let v = status.iter().find(|s| s.path == d.path).is_some_and(|s| s.viewed);
                let media = text::is_media(&d.path);
                docs.push(Document { path: d.path, position: d.position, hash: d.hash, viewed: v, media, blocks: Some(blocks) });
            }
            files = (docs.iter().filter(|d| d.viewed).count() as u32, docs.len() as u32);
            documents = Some(docs);
        }
        ReviewKind::Git => {
            let mut rows = commit_rows(conn, row.id)?;
            let seen = last_look_row(conn, row.id, &rows)?;
            last_look = seen.map(|c| c.sha.clone());
            if let Some(pos) = seen.map(|c| c.position).filter(|_| args.since_last_look) {
                rows.retain(|c| c.position > pos);
            }
            let shas: Vec<String> = rows.iter().map(|c| c.sha.clone()).collect();
            let want = args.sha.as_deref().map(|s| crate::git::Git::match_sha(&shas, s)).transpose()?;
            let (cs, c_files, c_diff, w_files, w_diff) = if row.orphaned() {
                (Vec::new(), Some(Vec::new()), None, Some(Vec::new()), None)
            } else {
                let root = Path::new(&row.root);
                let cs = commits_payload(ctx, &row, &rows, want.map(|s| (s, &args)), snapshot.as_mut())?;
                let marks = viewed::marks(conn, row.id)?;
                let (c_files, c_diff) = if let (Some(base), Some(head)) = (row.base.as_deref(), row.head.as_deref()) {
                    if args.since_last_look && let Some(seen_sha) = last_look.as_deref() {
                        let head_sha = match snapshot.as_ref() {
                            Some(git) => git.head_sha.clone(),
                            None => ctx.git.rev(root, head)?,
                        };
                        let scope = DiffScope::Range(seen_sha, &head_sha);
                        let cdiff = ctx.git.diff(root, scope, 3, None)?;
                        let files = commit_files(&cdiff, &marks, "");
                        let diff = args.combined.then(|| show_diff(ctx, root, scope, cdiff, &args)).transpose()?;
                        (files, diff)
                    } else if let Some(git) = snapshot.as_mut() {
                        let files = commit_files(&git.combined, &marks, "");
                        let diff = args.combined.then(|| {
                            let standard = std::mem::take(&mut git.combined);
                            show_diff(ctx, root, git.combined_scope(), standard, &args)
                        }).transpose()?;
                        (files, diff)
                    } else {
                        let scope = DiffScope::Combined(base, head);
                        let cdiff = ctx.git.diff(root, scope, 3, None)?;
                        let files = commit_files(&cdiff, &marks, "");
                        let diff = args.combined.then(|| show_diff(ctx, root, scope, cdiff, &args)).transpose()?;
                        (files, diff)
                    }
                } else {
                    (Vec::new(), args.combined.then(Vec::new))
                };
                let (w_files, w_diff) = if let Some(git) = snapshot {
                    let files = commit_files(&git.working, &marks, viewed::WORKING_TREE_SHA);
                    let diff = args.working_tree.then(|| git.working_view.unwrap_or(git.working));
                    (files, diff)
                } else {
                    let wdiff = ctx.git.working_tree_diff(root)?;
                    let files = commit_files(&wdiff, &marks, viewed::WORKING_TREE_SHA);
                    let diff = args.working_tree.then(|| show_diff(ctx, root, DiffScope::WorkingTree, wdiff, &args)).transpose()?;
                    (files, diff)
                };
                (cs, Some(c_files), c_diff, Some(w_files), w_diff)
            };
            files = count_commit_files(&cs);
            commits = Some(cs);
            combined_files = c_files;
            combined_diff = c_diff;
            working_files = w_files;
            working_diff = w_diff;
        }
    }
    let review = row.to_payload(conn, ctx.data(), files)?;
    let cursor = max_event(conn, row.id)?;
    Ok(ReviewShow { review, documents, commits, combined_files, combined_diff, working_files, working_diff, last_look, threads, cursor })
}

/// The commit the reviewer saw last, matched by patch id so a rebase keeps it.
fn last_look_row<'a>(conn: &Connection, id: i64, rows: &'a [CommitRow]) -> Result<Option<&'a CommitRow>> {
    let seen: Option<String> = conn
        .query_row("SELECT seen_patch_id FROM review_view WHERE review_id = ?1", [id], |r| r.get(0))
        .optional()
        .map_err(sql_err)?;
    Ok(seen.and_then(|p| rows.iter().find(|c| c.patch_id == p)))
}

/// Records the newest commit as the reviewer's last look (code reviews).
pub fn seen(ctx: &mut Ctx, row: &ReviewRow) -> Result<ReviewOne> {
    ctx.require_reviewer("review seen")?;
    if row.kind != ReviewKind::Git {
        return Err(TrvError::invalid("review seen is only for code reviews"));
    }
    let rows = commit_rows(ctx.store.conn(), row.id)?;
    if let Some(last) = rows.last() {
        let already = last_look_row(ctx.store.conn(), row.id, &rows)?.is_some_and(|c| c.sha == last.sha);
        if !already {
            let (id, patch, now) = (row.id, last.patch_id.clone(), ctx.now());
            ctx.store.write(|tx| {
                tx.execute(
                    "INSERT INTO review_view (review_id, seen_patch_id, seen_at) VALUES (?1, ?2, ?3) \
                     ON CONFLICT (review_id) DO UPDATE SET seen_patch_id = ?2, seen_at = ?3",
                    params![id, patch, now],
                )
                .map_err(sql_err)?;
                Ok(())
            })?;
        }
    }
    one(ctx, row.id)
}

// ---------- refresh ----------

pub fn refresh_cmd(ctx: &mut Ctx, row: &ReviewRow) -> Result<ReviewRefreshed> {
    row.require_active()?;
    if row.orphaned() {
        return Err(TrvError::conflict(format!("{} is orphaned: {} no longer exists", row.rv(), row.root))
            .hint("Remove it: `trv review rm RV --as reviewer`, or `trv prune --as reviewer`"));
    }
    refresh(ctx, row)
}

/// Re-anchors threads to the current files or commits. Writes only what changed.
pub fn refresh(ctx: &mut Ctx, row: &ReviewRow) -> Result<ReviewRefreshed> {
    let before = max_event(ctx.store.conn(), row.id)?;
    match row.kind {
        ReviewKind::Doc => refresh_docs(ctx, row, None)?,
        ReviewKind::Git => {
            refresh_git(ctx, row, None)?;
        }
    }
    let conn = ctx.store.conn();
    Ok(ReviewRefreshed { review: row.rv(), events: events_after(conn, row.id, before)?, cursor: max_event(conn, row.id)? })
}

/// Refreshes the documents of a doc review (all, or one path) in one write.
pub fn refresh_docs(ctx: &mut Ctx, row: &ReviewRow, only: Option<&str>) -> Result<()> {
    let docs = viewed::documents(ctx.store.conn(), row.id)?;
    let threads = load_threads(ctx.store.conn(), row.id, None)?;
    let mut plan = DocPlan::default();
    for d in docs.iter().filter(|d| only.is_none_or(|p| p == d.path)) {
        let current = read_doc(&row.root, &d.path)?;
        plan_doc(&mut plan, d, current.as_deref(), &threads);
    }
    if plan.is_empty() {
        return Ok(());
    }
    let now = ctx.now();
    ctx.store.write(|tx| apply_doc_plan(tx, row.id, &plan, now))
}

#[derive(Default)]
pub(crate) struct DocPlan {
    /// (thread n, new at, outdated)
    threads: Vec<(i64, Option<i64>, bool)>,
    /// (path, new text, hash)
    docs: Vec<(String, String, String)>,
}

impl DocPlan {
    fn is_empty(&self) -> bool {
        self.threads.is_empty() && self.docs.is_empty()
    }
}

pub(crate) fn plan_doc(plan: &mut DocPlan, d: &viewed::DocRow, current: Option<&str>, threads: &[ThreadRow]) {
    let on_file = threads.iter().filter(|t| t.path.as_deref() == Some(d.path.as_str()));
    let Some(new) = current else {
        for t in on_file {
            if !t.outdated && matches!(t.anchor, AnchorKind::Text | AnchorKind::File) {
                plan.threads.push((t.n, t.at, true));
            }
        }
        return;
    };
    let hash = text::sha256_hex(new.as_bytes());
    for t in on_file {
        match t.anchor {
            AnchorKind::File if t.outdated => plan.threads.push((t.n, None, false)),
            AnchorKind::Text if hash != d.hash || t.outdated => {
                let (Some(at), Some(q)) = (t.at, t.quote.as_deref()) else { continue };
                match anchor::relocate(&d.text, new, at as usize, q) {
                    Some(a) if a as i64 != at || t.outdated => plan.threads.push((t.n, Some(a as i64), false)),
                    Some(_) => {}
                    None if !t.outdated => plan.threads.push((t.n, Some(at), true)),
                    None => {}
                }
            }
            _ => {}
        }
    }
    if hash != d.hash {
        plan.docs.push((d.path.clone(), new.to_string(), hash));
    }
}

pub(crate) fn apply_doc_plan(tx: &Connection, review: i64, plan: &DocPlan, now: i64) -> Result<()> {
    for (n, at, outdated) in &plan.threads {
        tx.execute(
            "UPDATE thread SET at = coalesce(?3, at), outdated = ?4, updated_at = ?5 WHERE review_id = ?1 AND n = ?2",
            params![review, n, at, *outdated as i64, now],
        )
        .map_err(sql_err)?;
        insert_event(tx, review, EventKind::ThreadUpdated, Some(*n), now)?;
    }
    for (path, txt, hash) in &plan.docs {
        tx.execute(
            "UPDATE document SET text = ?3, hash = ?4 WHERE review_id = ?1 AND path = ?2",
            params![review, path, txt, hash],
        )
        .map_err(sql_err)?;
    }
    if !plan.threads.is_empty() {
        touch_review(tx, review, now)?;
    }
    Ok(())
}

/// What happens to one thread on a commit that left the review.
enum Move {
    To { sha: String, lines: Option<(u32, u32)> },
    Outdated,
}

struct CombinedMove {
    n: i64,
    lines: Option<(u32, u32)>,
    outdated: bool,
}

type FullDiffs<'a> = HashMap<(DiffScope<'a>, &'a str), Cow<'a, [FileDiff]>>;

fn relocate_lines<'a>(
    ctx: &Ctx,
    root: &Path,
    scope: DiffScope<'a>,
    t: &'a ThreadRow,
    file: &FileDiff,
    full: &mut FullDiffs<'a>,
) -> Result<Option<(u32, u32)>> {
    let (Some(path), Some(quote)) = (t.path.as_deref(), t.quote.as_deref()) else {
        return Ok(None);
    };
    let find = |f: &FileDiff| diff::find_lines(f, t.side.unwrap_or(Side::New), quote, t.line_start.unwrap_or(1) as u32);
    if let Some(lines) = find(file) {
        return Ok(Some(lines));
    }
    let files = match full.entry((scope, path)) {
        std::collections::hash_map::Entry::Occupied(e) => e.into_mut(),
        std::collections::hash_map::Entry::Vacant(e) => e.insert(Cow::Owned(ctx.git.diff(root, scope, FULL_CONTEXT, Some(file))?)),
    };
    Ok(files.first().and_then(find))
}

/// False means a concurrent edit invalidated the plan before any writes.
fn refresh_git(ctx: &mut Ctx, row: &ReviewRow, snapshot: Option<&GitSnapshot>) -> Result<bool> {
    let root = PathBuf::from(&row.root);
    let (Some(base), Some(head)) = (row.base.clone(), row.head.clone()) else {
        return Ok(true);
    };
    let own_commits;
    let new: &[CommitInfo] = match snapshot {
        Some(git) => &git.commits,
        None => {
            own_commits = ctx.git.commits(&root, &base, &head)?;
            &own_commits
        }
    };
    let old = commit_rows(ctx.store.conn(), row.id)?;
    let commits_changed = !new.iter().map(|c| &c.sha).eq(old.iter().map(|c| &c.sha));
    let threads = load_threads(ctx.store.conn(), row.id, None)?;

    let mut new_rows: Vec<CommitRow> = Vec::new();
    let mut moves: Vec<(i64, Move)> = Vec::new();
    // (old sha, Some(new sha)) moves marks; (old sha, None) deletes them.
    let mut mark_moves: Vec<(String, Option<String>)> = Vec::new();
    let mut full = HashMap::new();

    if commits_changed {
        let old_by_sha: HashMap<&str, &CommitRow> = old.iter().map(|c| (c.sha.as_str(), c)).collect();
        let unknown: Vec<String> = new.iter().filter(|c| !old_by_sha.contains_key(c.sha.as_str())).map(|c| c.sha.clone()).collect();
        let fresh_pids = ctx.git.patch_ids(&root, &unknown)?;
        new_rows = new
            .iter()
            .enumerate()
            .map(|(i, c)| CommitRow {
                sha: c.sha.clone(),
                patch_id: old_by_sha.get(c.sha.as_str()).map(|o| o.patch_id.clone()).unwrap_or_else(|| {
                    unknown.iter().position(|u| *u == c.sha).map(|j| fresh_pids[j].clone()).unwrap_or_default()
                }),
                position: i as i64,
                subject: c.subject.clone(),
            })
            .collect();
        let new_shas: HashSet<&str> = new_rows.iter().map(|c| c.sha.as_str()).collect();
        let added: Vec<&CommitRow> = new_rows.iter().filter(|c| !old_by_sha.contains_key(c.sha.as_str())).collect();
        let gone: Vec<&CommitRow> = old.iter().filter(|c| !new_shas.contains(c.sha.as_str())).collect();

        let mut diffs: HashMap<String, Vec<FileDiff>> = HashMap::new();
        for g in &gone {
            let by_patch = added.iter().find(|a| !g.patch_id.is_empty() && a.patch_id == g.patch_id);
            let candidate = by_patch
                .or_else(|| added.iter().find(|a| a.subject == g.subject))
                .or_else(|| added.iter().find(|a| a.position == g.position));
            mark_moves.push((g.sha.clone(), by_patch.map(|c| c.sha.clone())));
            for t in threads.iter().filter(|t| t.sha.as_deref() == Some(g.sha.as_str())) {
                let Some(c) = candidate else {
                    if !t.outdated {
                        moves.push((t.n, Move::Outdated));
                    }
                    continue;
                };
                if !diffs.contains_key(&c.sha) {
                    let diff = match snapshot.and_then(|git| git.commit_diffs.get(&c.sha)) {
                        Some(diff) => diff.clone(),
                        None => ctx.git.commit_diff(&root, &c.sha)?,
                    };
                    diffs.insert(c.sha.clone(), diff);
                }
                let file = t.path.as_deref().and_then(|p| diffs[&c.sha].iter().find(|f| f.path == p));
                let m = match (t.anchor, file) {
                    (AnchorKind::Lines, Some(f)) => match relocate_lines(ctx, &root, DiffScope::Commit(&c.sha), t, f, &mut full)? {
                        Some(lines) => Move::To { sha: c.sha.clone(), lines: Some(lines) },
                        None => Move::Outdated,
                    },
                    (AnchorKind::File, Some(_)) => Move::To { sha: c.sha.clone(), lines: None },
                    _ => Move::Outdated,
                };
                if matches!(m, Move::Outdated) && t.outdated {
                    continue;
                }
                moves.push((t.n, m));
            }
        }
    }

    let combined_threads: Vec<&ThreadRow> = threads.iter().filter(|t| t.anchor == AnchorKind::Lines && t.sha.is_none()).collect();
    let mut combined_moves: Vec<CombinedMove> = Vec::new();
    if !combined_threads.is_empty() {
        let combined_scope = match snapshot {
            Some(git) => git.combined_scope(),
            None => DiffScope::Combined(&base, &head),
        };
        let working_scope = match snapshot {
            Some(git) => git.working_scope(),
            None => DiffScope::WorkingTree,
        };
        let cdiff_owned;
        let cdiff: &[FileDiff] = match snapshot {
            Some(git) => &git.combined,
            None => {
                cdiff_owned = ctx.git.combined_diff(&root, &base, &head)?;
                &cdiff_owned
            }
        };
        if let Some(git) = snapshot && let Some(view) = &git.working_view {
            for group in view.chunk_by(|a, b| a.path == b.path) {
                let path = group[0].path.as_str();
                if !combined_threads.iter().any(|t| t.path.as_deref() == Some(path)) {
                    continue;
                }
                if !same_edits(&git.working, path, group) {
                    return Ok(false);
                }
                // A path-only read of an untracked replacement can still
                // show the original deletion at a rename source.
                if git.full_file && group[0].status != FileStatus::Added {
                    full.insert((working_scope, path), Cow::Borrowed(group));
                }
            }
        }
        let mut wdiff_owned: Option<Vec<FileDiff>> = None;
        for t in combined_threads {
            let mut find_in = |scope, diffs: &[FileDiff]| {
                match diffs.iter().find(|f| Some(f.path.as_str()) == t.path.as_deref()) {
                    Some(f) => relocate_lines(ctx, &root, scope, t, f, &mut full),
                    None => Ok(None),
                }
            };
            let found = match find_in(combined_scope, cdiff)? {
                Some(hit) => Some(hit),
                None => {
                    let wd: &[FileDiff] = match snapshot {
                        Some(git) => &git.working,
                        None => {
                            if wdiff_owned.is_none() {
                                wdiff_owned = Some(ctx.git.working_tree_diff(&root)?);
                            }
                            wdiff_owned.as_deref().unwrap_or(&[])
                        }
                    };
                    find_in(working_scope, wd)?
                }
            };
            match found {
                Some((s, e)) => {
                    if t.outdated || t.line_start != Some(s as i64) || t.line_end != Some(e as i64) {
                        combined_moves.push(CombinedMove { n: t.n, lines: Some((s, e)), outdated: false });
                    }
                }
                None => {
                    if !t.outdated {
                        combined_moves.push(CombinedMove { n: t.n, lines: None, outdated: true });
                    }
                }
            }
        }
    }

    if let Some(git) = snapshot {
        // A full-context fallback may have read a later save than the
        // ordinary diff. Discard the entire plan, including outdated flags.
        let scope = git.working_scope();
        for (&(read_scope, path), read) in &full {
            if scope == read_scope && matches!(read, Cow::Owned(_)) && !same_edits(&git.working, path, read) {
                return Ok(false);
            }
        }
    }
    if !commits_changed && combined_moves.is_empty() {
        return Ok(true);
    }

    let now = ctx.now();
    let id = row.id;
    ctx.store.write(|tx| {
        if commits_changed {
            tx.execute("DELETE FROM \"commit\" WHERE review_id = ?1", [id]).map_err(sql_err)?;
            for c in &new_rows {
                tx.execute(
                    "INSERT INTO \"commit\" (review_id, sha, patch_id, position, subject) VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![id, c.sha, c.patch_id, c.position, c.subject],
                )
                .map_err(sql_err)?;
            }
            insert_event(tx, id, EventKind::ReviewUpdated, None, now)?;
        }
        for (n, m) in &moves {
            match m {
                Move::To { sha, lines } => tx.execute(
                    "UPDATE thread SET sha = ?3, line_start = coalesce(?4, line_start), line_end = coalesce(?5, line_end), \
                     outdated = 0, updated_at = ?6 WHERE review_id = ?1 AND n = ?2",
                    params![id, n, sha, lines.map(|l| l.0), lines.map(|l| l.1), now],
                ),
                Move::Outdated => tx.execute(
                    "UPDATE thread SET outdated = 1, updated_at = ?3 WHERE review_id = ?1 AND n = ?2",
                    params![id, n, now],
                ),
            }
            .map_err(sql_err)?;
            insert_event(tx, id, EventKind::ThreadUpdated, Some(*n), now)?;
        }
        for m in &combined_moves {
            tx.execute(
                "UPDATE thread SET line_start = coalesce(?3, line_start), line_end = coalesce(?4, line_end), \
                 outdated = ?5, updated_at = ?6 WHERE review_id = ?1 AND n = ?2",
                params![id, m.n, m.lines.map(|l| l.0), m.lines.map(|l| l.1), m.outdated as i64, now],
            )
            .map_err(sql_err)?;
            insert_event(tx, id, EventKind::ThreadUpdated, Some(m.n), now)?;
        }
        let mut marks_changed = 0;
        for (from, to) in &mark_moves {
            if from.is_empty() || from == viewed::WORKING_TREE_SHA {
                continue;
            }
            marks_changed += match to {
                Some(to) => tx.execute("UPDATE viewed SET sha = ?3 WHERE review_id = ?1 AND sha = ?2", params![id, from, to]),
                None => tx.execute("DELETE FROM viewed WHERE review_id = ?1 AND sha = ?2", params![id, from]),
            }
            .map_err(sql_err)?;
        }
        if marks_changed > 0 {
            insert_event(tx, id, EventKind::ViewedChanged, None, now)?;
        }
        touch_review(tx, id, now)
    })?;
    Ok(true)
}

// ---------- lifecycle ----------

pub fn close(ctx: &mut Ctx, row: &ReviewRow, state: CloseState) -> Result<ReviewOne> {
    ctx.require_reviewer("review close")?;
    row.require_active()?;
    let now = ctx.now();
    let id = row.id;
    ctx.store.write(|tx| {
        tx.execute(
            "UPDATE review SET state = ?2, closed_at = ?3, updated_at = ?3 WHERE id = ?1",
            params![id, ReviewState::from(state).as_str(), now],
        )
        .map_err(sql_err)?;
        tx.execute("DELETE FROM event WHERE review_id = ?1", [id]).map_err(sql_err)?;
        insert_event(tx, id, EventKind::ReviewClosed, None, now)?;
        Ok(())
    })?;
    one(ctx, id)
}

fn one(ctx: &Ctx, id: i64) -> Result<ReviewOne> {
    let row = load_review(ctx.store.conn(), id)?;
    Ok(ReviewOne { review: payload(ctx, &row)? })
}

pub fn reopen(ctx: &mut Ctx, row: &ReviewRow) -> Result<ReviewOne> {
    ctx.require_reviewer("review reopen")?;
    if row.state == ReviewState::Active {
        return Err(TrvError::conflict(format!("{} is already active", row.rv())));
    }
    let now = ctx.now();
    let id = row.id;
    ctx.store.write(|tx| {
        tx.execute("UPDATE review SET state = 'active', closed_at = NULL, updated_at = ?2 WHERE id = ?1", params![id, now])
            .map_err(sql_err)?;
        insert_event(tx, id, EventKind::ReviewUpdated, None, now)?;
        Ok(())
    })?;
    one(ctx, id)
}

pub fn pin(ctx: &mut Ctx, row: &ReviewRow, command: Option<String>) -> Result<ReviewOne> {
    row.require_active()?;
    if command.as_deref().is_some_and(|c| c.trim().is_empty()) {
        return Err(TrvError::invalid("--command is empty").hint(format!("Run `trv review pin {} --clear` to remove the pin.", row.rv())));
    }
    let now = ctx.now();
    let id = row.id;
    ctx.store.write(|tx| {
        tx.execute("UPDATE review SET agent_command = ?2, updated_at = ?3 WHERE id = ?1", params![id, command, now])
            .map_err(sql_err)?;
        insert_event(tx, id, EventKind::ReviewUpdated, None, now)?;
        Ok(())
    })?;
    one(ctx, id)
}

pub fn rm(ctx: &mut Ctx, row: &ReviewRow, dry_run: bool) -> Result<ReviewRemoved> {
    ctx.require_reviewer("review rm")?;
    let pointer = row.pointer(ctx.data());
    let pointer_s = pointer.exists().then(|| pointer.to_string_lossy().into_owned());
    if !dry_run {
        let id = row.id;
        ctx.store.write(|tx| tx.execute("DELETE FROM review WHERE id = ?1", [id]).map(|_| ()).map_err(sql_err))?;
        remove_pointer(&pointer);
    }
    Ok(ReviewRemoved { id: row.rv(), dry_run, pointer: pointer_s })
}

fn remove_pointer(p: &Path) {
    if std::fs::remove_file(p).is_ok()
        && let Some(dir) = p.parent()
    {
        // Leaves the folder if other pointers remain.
        let _ = std::fs::remove_dir(dir);
    }
}

/// The review's pointer file, written again when it is missing; `tern open`
/// takes this path.
pub fn path(ctx: &mut Ctx, row: &ReviewRow) -> Result<ReviewPath> {
    let pointer = row.pointer(ctx.data());
    let recreated = !pointer.exists();
    if recreated {
        if row.orphaned() {
            return Err(TrvError::conflict(format!("{} is orphaned: {} no longer exists", row.rv(), row.root)));
        }
        if row.repo.is_some() {
            ctx.git.exclude_pointer_dir(Path::new(&row.root))?;
        }
        write_pointer(ctx, row)?;
        ctx.notes.push(format!("pointer file was missing; wrote {}", pointer.display()));
    }
    Ok(ReviewPath { review: row.rv(), pointer: pointer.to_string_lossy().into_owned(), recreated })
}

pub fn parse_keep(raw: &str) -> Result<u32> {
    let n = raw.strip_suffix('d').unwrap_or(raw);
    n.parse::<u32>()
        .ok()
        .filter(|d| (1..=3650).contains(d))
        .ok_or_else(|| TrvError::invalid(format!("--keep expects days like 30d (1 to 3650), got '{raw}'")))
}

pub fn prune(ctx: &mut Ctx, keep_days: u32, dry_run: bool) -> Result<Pruned> {
    ctx.require_reviewer("prune")?;
    let cutoff = ctx.now() - keep_days as i64 * 86_400_000;
    let rows = load_reviews(ctx.store.conn(), "ORDER BY id", &[])?;
    let mut removed = Vec::new();
    let mut pointers = Vec::new();
    for r in rows {
        let reason = if r.state != ReviewState::Active && r.closed_at.is_some_and(|c| c < cutoff) {
            PruneReason::Finished
        } else if r.orphaned() && r.updated_at < cutoff {
            PruneReason::Orphaned
        } else {
            continue;
        };
        pointers.push(r.pointer(ctx.data()));
        removed.push((r.id, PrunedReview { id: r.rv(), reason }));
    }
    if !dry_run && !removed.is_empty() {
        ctx.store.write(|tx| {
            for (id, _) in &removed {
                tx.execute("DELETE FROM review WHERE id = ?1", [id]).map_err(sql_err)?;
            }
            Ok(())
        })?;
        for p in &pointers {
            remove_pointer(p);
        }
        ctx.store.incremental_vacuum()?;
    }
    Ok(Pruned { dry_run, keep_days, removed: removed.into_iter().map(|(_, p)| p).collect() })
}
