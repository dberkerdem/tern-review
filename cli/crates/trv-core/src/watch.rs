//! `trv watch`: reads `watch RV --since N` / `unwatch RV` lines on stdin and
//! prints one JSON line per change. Watches parent folders (editors save by
//! rename) and filters by path. Exits when stdin closes.

use std::collections::{BTreeMap, HashSet};
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{RecvTimeoutError, Sender, channel};
use std::time::{Duration, Instant};

use notify::{EventKindMask, RecursiveMode, Watcher};
use trv_contract::*;

use crate::model::*;
use crate::{Ctx, review, viewed};

const DEBOUNCE: Duration = Duration::from_millis(100);

enum Msg {
    Line(String),
    Eof,
    Fs(Vec<PathBuf>),
}

struct Watched {
    rv: String,
    cursor: i64,
    /// Reviewed files (doc reviews), keyed for path matching.
    files: Vec<(PathBuf, String)>,
    /// `<git-dir>` and `<common-dir>` (git reviews).
    git: Option<(PathBuf, PathBuf)>,
}

/// Stable key for a path that may no longer exist: canonical parent + name.
fn key(p: &Path) -> PathBuf {
    match (p.parent(), p.file_name()) {
        (Some(dir), Some(name)) => std::fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf()).join(name),
        _ => p.to_path_buf(),
    }
}

fn canon(p: &Path) -> PathBuf {
    std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

struct Out<'a, W: Write> {
    w: &'a mut W,
    closed: bool,
}

impl<W: Write> Out<'_, W> {
    fn line(&mut self, l: &WatchLine) {
        if self.closed {
            return;
        }
        let s = serde_json::to_string(l).unwrap_or_default();
        if writeln!(self.w, "{s}").and_then(|_| self.w.flush()).is_err() {
            self.closed = true;
        }
    }
    fn error(&mut self, review: Option<String>, e: &TrvError) {
        self.line(&WatchLine::WatchError { review, error_kind: e.kind.as_str().into(), error: e.message.clone() });
    }
}

pub fn run<R: BufRead + Send + 'static, W: Write>(ctx: &mut Ctx, input: R, output: &mut W) -> Result<()> {
    let (tx, rx) = channel::<Msg>();
    let fs_tx = tx.clone();
    let handler = move |res: notify::Result<notify::Event>| {
        if let Ok(ev) = res {
            let _ = fs_tx.send(Msg::Fs(ev.paths));
        }
    };
    // On Linux, watching opens would let refresh's own reads trigger another refresh.
    let config = notify::Config::default().with_event_kinds(EventKindMask::CORE | EventKindMask::ACCESS_CLOSE);
    let mut watcher = notify::RecommendedWatcher::new(handler, config)
        .map_err(|e| TrvError::internal(format!("cannot watch files: {e}")))?;
    spawn_reader(input, tx);

    let stamp = key(ctx.store.stamp_path());
    let config_file = key(&ctx.config.file);
    // Dotfile symlinks: watch the target's parent too, including rename-on-save.
    let config_target = canon(&config_file);
    // Registered again on every `watch` line: a folder deleted and created
    // again (a branch switch, a re-cloned checkout) loses its OS watch.
    let add_dir = |w: &mut notify::RecommendedWatcher, d: &Path, recursive: bool| {
        let d = canon(d);
        if d.is_dir() {
            let mode = if recursive { RecursiveMode::Recursive } else { RecursiveMode::NonRecursive };
            let _ = w.unwatch(&d);
            let _ = w.watch(&d, mode);
        }
    };
    if let Some(dir) = stamp.parent() {
        add_dir(&mut watcher, dir, false);
    }
    if let Some(dir) = config_file.parent().filter(|d| Some(*d) != stamp.parent()) {
        add_dir(&mut watcher, dir, false);
    }
    if let Some(dir) = config_target.parent().filter(|d| Some(*d) != config_file.parent()) {
        add_dir(&mut watcher, dir, false);
    }

    let mut watched: BTreeMap<i64, Watched> = BTreeMap::new();
    let mut out = Out { w: output, closed: false };
    // Read settings now: writes before folder registration produced no event.
    out.line(&WatchLine::ConfigChanged);
    loop {
        if out.closed {
            return Ok(());
        }
        let first = match rx.recv() {
            Ok(m) => m,
            Err(_) => return Ok(()),
        };
        let mut changed: HashSet<PathBuf> = HashSet::new();
        let mut pending = vec![first];
        if matches!(pending[0], Msg::Fs(_)) {
            let deadline = Instant::now() + DEBOUNCE;
            loop {
                match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                    Ok(m @ Msg::Fs(_)) => pending.push(m),
                    Ok(m) => {
                        pending.push(m);
                        break;
                    }
                    Err(RecvTimeoutError::Timeout) | Err(RecvTimeoutError::Disconnected) => break,
                }
            }
        }
        let mut eof = false;
        let mut lines = Vec::new();
        for m in pending {
            match m {
                Msg::Fs(paths) => changed.extend(paths.iter().map(|p| key(p))),
                Msg::Line(l) => lines.push(l),
                Msg::Eof => eof = true,
            }
        }
        if !changed.is_empty() {
            on_change(ctx, &changed, &stamp, &mut watched, &mut out);
            if changed.contains(&config_file) || changed.contains(&config_target) {
                out.line(&WatchLine::ConfigChanged);
            }
        }
        for l in lines {
            match command(ctx, &l, &mut watched) {
                Ok(Some(id)) => {
                    if let Some(w) = watched.get(&id) {
                        for f in &w.files {
                            if let Some(dir) = f.0.parent() {
                                add_dir(&mut watcher, dir, false);
                            }
                        }
                        if let Some((g, c)) = w.git.clone() {
                            add_dir(&mut watcher, &g, false);
                            add_dir(&mut watcher, &c, false);
                            add_dir(&mut watcher, &c.join("refs"), true);
                        }
                    }
                    flush(ctx, id, &mut watched, &mut out);
                }
                Ok(None) => {}
                Err((review, e)) => out.error(review, &e),
            }
        }
        if eof {
            return Ok(());
        }
    }
}

fn spawn_reader<R: BufRead + Send + 'static>(input: R, tx: Sender<Msg>) {
    std::thread::spawn(move || {
        for line in input.lines() {
            match line {
                Ok(l) => {
                    if tx.send(Msg::Line(l)).is_err() {
                        return;
                    }
                }
                Err(_) => break,
            }
        }
        let _ = tx.send(Msg::Eof);
    });
}

type CmdError = (Option<String>, TrvError);

/// Handles one stdin line. Returns the review id to catch up on.
fn command(ctx: &mut Ctx, line: &str, watched: &mut BTreeMap<i64, Watched>) -> Result<Option<i64>, CmdError> {
    let words: Vec<&str> = line.split_whitespace().collect();
    let bad = |msg: &str| (None, TrvError::invalid(format!("{msg}: '{line}' (expected 'watch rv_N --since N' or 'unwatch rv_N')")));
    match words.as_slice() {
        [] => Ok(None),
        ["unwatch", rv] => {
            let id = parse_review_id(rv).ok_or_else(|| bad("bad review id"))?;
            watched.remove(&id);
            Ok(None)
        }
        ["watch", rv, rest @ ..] => {
            let id = parse_review_id(rv).ok_or_else(|| bad("bad review id"))?;
            let since = match rest {
                [] => None,
                ["--since", n] => Some(n.parse::<i64>().map_err(|_| bad("bad --since"))?),
                _ => return Err(bad("unknown arguments")),
            };
            let row = load_review(ctx.store.conn(), id).map_err(|e| (Some(rv.to_string()), e))?;
            let cursor = match since {
                Some(n) => n,
                None => max_event(ctx.store.conn(), id).map_err(|e| (Some(rv.to_string()), e))?,
            };
            let files = if row.kind == ReviewKind::Doc {
                viewed::documents(ctx.store.conn(), id)
                    .map_err(|e| (Some(rv.to_string()), e))?
                    .into_iter()
                    .map(|d| (key(&Path::new(&row.root).join(&d.path)), d.path))
                    .collect()
            } else {
                vec![]
            };
            let git = if row.kind == ReviewKind::Git && !row.orphaned() {
                ctx.git.dirs(Path::new(&row.root)).ok().map(|(g, c)| (canon(&g), canon(&c)))
            } else {
                None
            };
            watched.insert(id, Watched { rv: row.rv(), cursor, files, git });
            Ok(Some(id))
        }
        _ => Err(bad("unknown command")),
    }
}

fn on_change<W: Write>(ctx: &mut Ctx, changed: &HashSet<PathBuf>, stamp: &Path, watched: &mut BTreeMap<i64, Watched>, out: &mut Out<W>) {
    let ids: Vec<i64> = watched.keys().copied().collect();
    for id in ids {
        let Some(w) = watched.get(&id) else { continue };
        let docs: Vec<String> = w.files.iter().filter(|(k, _)| changed.contains(k)).map(|(_, p)| p.clone()).collect();
        let refs_changed = w.git.as_ref().is_some_and(|(g, c)| {
            changed.iter().any(|p| p == &g.join("HEAD") || p.starts_with(c.join("refs")) || p == &c.join("packed-refs"))
        });
        if docs.is_empty() && !refs_changed {
            continue;
        }
        let rv = w.rv.clone();
        let row = match load_review(ctx.store.conn(), id) {
            Ok(r) => r,
            Err(_) => continue, // removed: flush below reports review-gone
        };
        let can_refresh = row.state == ReviewState::Active && !row.orphaned();
        let mut commits_changed = false;
        if can_refresh {
            match review::refresh(ctx, &row) {
                Ok(r) => commits_changed = !r.events.is_empty(),
                Err(e) => out.error(Some(rv.clone()), &e),
            }
        }
        flush(ctx, id, watched, out);
        for file in docs {
            out.line(&WatchLine::DocChanged { review: rv.clone(), file });
        }
        if refs_changed && commits_changed {
            out.line(&WatchLine::CommitsChanged { review: rv });
        }
    }
    if changed.contains(stamp) {
        let ids: Vec<i64> = watched.keys().copied().collect();
        for id in ids {
            flush(ctx, id, watched, out);
        }
    }
}

/// Prints events after the review's cursor, or `review-gone` if it was removed.
fn flush<W: Write>(ctx: &Ctx, id: i64, watched: &mut BTreeMap<i64, Watched>, out: &mut Out<W>) {
    let Some(w) = watched.get_mut(&id) else { return };
    match review_exists(ctx.store.conn(), id) {
        Ok(true) => {}
        Ok(false) => {
            out.line(&WatchLine::ReviewGone { review: w.rv.clone() });
            watched.remove(&id);
            return;
        }
        Err(e) => return out.error(Some(w.rv.clone()), &e),
    }
    match events_after(ctx.store.conn(), id, w.cursor) {
        Ok(events) => {
            for e in events {
                w.cursor = w.cursor.max(e.id);
                out.line(&WatchLine::Event { review: w.rv.clone(), event: e });
            }
        }
        Err(e) => out.error(Some(w.rv.clone()), &e),
    }
}

