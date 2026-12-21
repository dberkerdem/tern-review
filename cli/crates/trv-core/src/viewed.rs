//! Viewed marks. A mark stores a content fingerprint; `viewed` is computed by
//! comparing it with the current content, so a mark clears itself on change.

use std::collections::HashMap;
use std::path::Path;

use trv_contract::*;
use trv_store::rusqlite::{Connection, params};
use trv_store::sql_err;

use crate::model::*;
use crate::review::{commit_rows, page, read_doc};
use crate::{Ctx, absolute, diff, relative, text};

#[derive(Debug, Clone)]
pub struct DocRow {
    pub path: String,
    pub position: i64,
    pub hash: String,
    pub text: String,
}

pub fn documents(conn: &Connection, review: i64) -> Result<Vec<DocRow>> {
    let mut st = conn
        .prepare("SELECT path, position, hash, text FROM document WHERE review_id = ?1 ORDER BY position")
        .map_err(sql_err)?;
    let rows = st
        .query_map([review], |r| Ok(DocRow { path: r.get(0)?, position: r.get(1)?, hash: r.get(2)?, text: r.get(3)? }))
        .map_err(sql_err)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(sql_err)
}

/// `(sha, path) -> fingerprint` (sha is `''` for doc reviews).
pub fn marks(conn: &Connection, review: i64) -> Result<HashMap<(String, String), String>> {
    let mut st = conn.prepare("SELECT sha, path, fingerprint FROM viewed WHERE review_id = ?1").map_err(sql_err)?;
    let rows = st
        .query_map([review], |r| Ok(((r.get::<_, String>(0)?, r.get::<_, String>(1)?), r.get::<_, String>(2)?)))
        .map_err(sql_err)?;
    rows.collect::<Result<HashMap<_, _>, _>>().map_err(sql_err)
}

pub struct DocStatus {
    pub path: String,
    /// Hash of the file on disk now; `None` if it is gone.
    pub current: Option<String>,
    pub viewed: bool,
}

pub fn doc_status(ctx: &Ctx, row: &ReviewRow) -> Result<Vec<DocStatus>> {
    let m = marks(ctx.store.conn(), row.id)?;
    let mut out = Vec::new();
    for d in documents(ctx.store.conn(), row.id)? {
        let current = read_doc(&row.root, &d.path)?.map(|t| text::sha256_hex(t.as_bytes()));
        let viewed = matches!((&current, m.get(&(String::new(), d.path.clone()))), (Some(c), Some(f)) if c == f);
        out.push(DocStatus { path: d.path, current, viewed });
    }
    Ok(out)
}

pub const WORKING_TREE_SHA: &str = "working-tree";

pub struct ViewedArgs {
    pub file: Option<String>,
    pub all: bool,
    pub sha: Option<String>,
    pub working_tree: bool,
}

/// Normalizes `--file` to a review-relative path.
fn review_path(ctx: &Ctx, row: &ReviewRow, raw: &str) -> String {
    let abs = absolute(&ctx.cwd, Path::new(raw));
    relative(Path::new(&row.root), &abs).unwrap_or_else(|| raw.trim_start_matches("./").to_string())
}

/// Files to mark and their fingerprints: `(sha or '', path, fingerprint)`.
fn targets(ctx: &Ctx, row: &ReviewRow, args: &ViewedArgs) -> Result<Vec<(String, String, String)>> {
    if args.file.is_some() == args.all {
        return Err(TrvError::invalid("pass exactly one of --file F or --all"));
    }
    if args.sha.is_some() && args.working_tree {
        return Err(TrvError::invalid("pass --sha or --working-tree, not both"));
    }
    let want = args.file.as_deref().map(|f| review_path(ctx, row, f));
    match row.kind {
        ReviewKind::Doc => {
            if args.sha.is_some() || args.working_tree {
                return Err(TrvError::invalid("--sha and --working-tree are only for code reviews"));
            }
            let st = doc_status(ctx, row)?;
            if let Some(w) = &want
                && !st.iter().any(|d| &d.path == w)
            {
                return Err(TrvError::not_found(format!("file '{w}' is not in {}", row.rv())));
            }
            st.into_iter()
                .filter(|d| want.as_ref().is_none_or(|w| *w == d.path))
                .map(|d| {
                    let fp = d.current.ok_or_else(|| TrvError::not_found(format!("file '{}' no longer exists", d.path)))?;
                    Ok((String::new(), d.path, fp))
                })
                .collect()
        }
        ReviewKind::Git => {
            let (sha_key, files, not_found_msg) = if args.working_tree {
                let files = ctx.git.working_tree_diff(Path::new(&row.root))?;
                (WORKING_TREE_SHA.to_string(), files, format!("the working tree of {}", row.rv()))
            } else if let Some(raw) = args.sha.as_deref() {
                let shas: Vec<String> = commit_rows(ctx.store.conn(), row.id)?.into_iter().map(|c| c.sha).collect();
                let sha = crate::git::Git::match_sha(&shas, raw)?.to_string();
                let files = ctx.git.commit_diff(Path::new(&row.root), &sha)?;
                let msg = format!("commit {}", &sha[..12.min(sha.len())]);
                (sha, files, msg)
            } else {
                let (Some(base), Some(head)) = (row.base.as_deref(), row.head.as_deref()) else {
                    return Err(TrvError::internal("code review is missing base or head"));
                };
                let files = ctx.git.combined_diff(Path::new(&row.root), base, head)?;
                (String::new(), files, row.rv())
            };
            if let Some(w) = &want
                && !files.iter().any(|f| &f.path == w)
            {
                return Err(TrvError::not_found(format!("file '{w}' is not changed in {not_found_msg}")));
            }
            Ok(files
                .iter()
                .filter(|f| want.as_ref().is_none_or(|w| *w == f.path))
                .map(|f| (sha_key.clone(), f.path.clone(), diff::fingerprint(f)))
                .collect())
        }
    }
}

pub fn set(ctx: &mut Ctx, row: &ReviewRow, args: ViewedArgs, on: bool) -> Result<ViewedChanged> {
    ctx.require_reviewer(if on { "viewed set" } else { "viewed unset" })?;
    row.require_active()?;
    let items = targets(ctx, row, &args)?;
    let now = ctx.now();
    let id = row.id;
    let current = marks(ctx.store.conn(), id)?;
    let changed: Vec<&(String, String, String)> = items
        .iter()
        .filter(|(s, p, f)| {
            let have = current.get(&(s.clone(), p.clone()));
            if on { have != Some(f) } else { have.is_some() }
        })
        .collect();
    if !changed.is_empty() {
        ctx.store.write(|tx| {
            for (sha, path, fp) in &changed {
                if on {
                    tx.execute(
                        "INSERT INTO viewed (review_id, sha, path, fingerprint, viewed_at) VALUES (?1, ?2, ?3, ?4, ?5) \
                         ON CONFLICT (review_id, sha, path) DO UPDATE SET fingerprint = excluded.fingerprint, viewed_at = excluded.viewed_at",
                        params![id, sha, path, fp, now],
                    )
                } else {
                    tx.execute("DELETE FROM viewed WHERE review_id = ?1 AND sha = ?2 AND path = ?3", params![id, sha, path])
                }
                .map_err(sql_err)?;
            }
            insert_event(tx, id, EventKind::ViewedChanged, None, now)?;
            touch_review(tx, id, now)
        })?;
    }
    let sha = items
        .first()
        .map(|i| i.0.clone())
        .or_else(|| args.working_tree.then(|| WORKING_TREE_SHA.to_string()))
        .filter(|s| !s.is_empty());
    Ok(ViewedChanged { review: row.rv(), files: items.into_iter().map(|i| i.1).collect(), sha })
}

pub fn list(ctx: &Ctx, row: &ReviewRow, sha_filter: Option<&str>, limit: Option<usize>, cursor: Option<&str>) -> Result<ViewedList> {
    let conn = ctx.store.conn();
    let only_sha = match (row.kind, sha_filter) {
        (ReviewKind::Doc, Some(_)) => return Err(TrvError::invalid("--sha is only for code reviews")),
        (ReviewKind::Git, Some(raw)) => {
            let shas: Vec<String> = commit_rows(conn, row.id)?.into_iter().map(|c| c.sha).collect();
            Some(crate::git::Git::match_sha(&shas, raw)?.to_string())
        }
        _ => None,
    };
    let mut st = conn
        .prepare("SELECT sha, path, fingerprint, viewed_at FROM viewed WHERE review_id = ?1 ORDER BY sha, path")
        .map_err(sql_err)?;
    let rows = st
        .query_map([row.id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?, r.get::<_, i64>(3)?)))
        .map_err(sql_err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(sql_err)?;
    let docs = if row.kind == ReviewKind::Doc && !row.orphaned() { doc_status(ctx, row)? } else { vec![] };
    let mut combined_diff: Option<Vec<FileDiff>> = None;
    let mut working_diff: Option<Vec<FileDiff>> = None;
    let mut diffs: HashMap<String, Vec<FileDiff>> = HashMap::new();
    let mut out = Vec::new();
    for (sha, path, fp, at) in rows {
        if let Some(want) = &only_sha
            && sha != *want
        {
            continue;
        }
        let viewed = if sha.is_empty() {
            match row.kind {
                ReviewKind::Doc => docs.iter().any(|d| d.path == path && d.current.as_deref() == Some(fp.as_str())),
                ReviewKind::Git if row.orphaned() => false,
                ReviewKind::Git => {
                    let cd = combined_diff.get_or_insert_with(|| {
                        row.base
                            .as_deref()
                            .zip(row.head.as_deref())
                            .and_then(|(b, h)| ctx.git.combined_diff(Path::new(&row.root), b, h).ok())
                            .unwrap_or_default()
                    });
                    cd.iter().any(|f| f.path == path && diff::fingerprint(f) == fp)
                }
            }
        } else if row.orphaned() {
            false
        } else if sha == WORKING_TREE_SHA {
            let wd = working_diff.get_or_insert_with(|| ctx.git.working_tree_diff(Path::new(&row.root)).unwrap_or_default());
            wd.iter().any(|f| f.path == path && diff::fingerprint(f) == fp)
        } else {
            if !diffs.contains_key(&sha) {
                let d = ctx.git.commit_diff(Path::new(&row.root), &sha).unwrap_or_default();
                diffs.insert(sha.clone(), d);
            }
            diffs[&sha].iter().any(|f| f.path == path && diff::fingerprint(f) == fp)
        };
        out.push(ViewedMark { sha: (!sha.is_empty()).then_some(sha), path, viewed, viewed_at: rfc3339(at) });
    }
    let (marks, next_cursor) = page(out, limit, cursor)?;
    Ok(ViewedList { review: row.rv(), marks, next_cursor })
}
