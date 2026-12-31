//! Git calls, all through the argv-only runner with a timeout.

use std::path::{Path, PathBuf};
use std::time::Duration;

use trv_contract::{DiffLine, FileDiff, FileStatus, Hunk, LineKind, Result, TrvError};

use crate::exec;

#[derive(Debug, Clone)]
pub struct Git {
    pub timeout: Duration,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommitInfo {
    pub sha: String,
    pub subject: String,
}

const BASE_ARGS: [&str; 6] = ["-c", "core.quotePath=false", "-c", "diff.noprefix=false", "-c", "color.ui=false"];

pub(crate) const FULL_CONTEXT: u32 = 999_999;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum DiffScope<'a> {
    Commit(&'a str),
    Combined(&'a str, &'a str),
    Range(&'a str, &'a str),
    WorkingTree,
    WorkingTreeAt(Option<&'a str>),
}

impl Git {
    pub fn new(timeout_ms: u64) -> Git {
        Git { timeout: Duration::from_millis(timeout_ms) }
    }

    fn raw(&self, dir: &Path, args: &[&str], stdin: Option<&[u8]>) -> Result<exec::Output> {
        let mut all: Vec<&str> = BASE_ARGS.to_vec();
        all.extend_from_slice(args);
        exec::run("git", &all, Some(dir), stdin, self.timeout)
    }

    /// Runs git and returns stdout; a failing git is exit 1 with its stderr.
    pub fn run(&self, dir: &Path, args: &[&str]) -> Result<String> {
        let out = self.raw(dir, args, None)?;
        if !out.success {
            return Err(TrvError::internal(format!("git {} failed: {}", args.first().copied().unwrap_or_default(), out.stderr_str())));
        }
        Ok(out.stdout_str())
    }

    fn run_opt(&self, dir: &Path, args: &[&str]) -> Result<Option<String>> {
        let out = self.raw(dir, args, None)?;
        Ok(out.success.then(|| out.stdout_str().trim().to_string()))
    }

    /// Checkout root holding `dir`, or `None` outside git.
    pub fn toplevel(&self, dir: &Path) -> Result<Option<PathBuf>> {
        Ok(self.run_opt(dir, &["rev-parse", "--show-toplevel"])?.filter(|s| !s.is_empty()).map(PathBuf::from))
    }

    /// `(git-dir, common-dir)`, both absolute.
    pub fn dirs(&self, root: &Path) -> Result<(PathBuf, PathBuf)> {
        let out = self.run(root, &["rev-parse", "--absolute-git-dir", "--git-common-dir"])?;
        let mut it = out.lines();
        let git_dir = PathBuf::from(it.next().unwrap_or_default());
        let common = PathBuf::from(it.next().unwrap_or_default());
        let common = if common.is_absolute() { common } else { root.join(common) };
        Ok((git_dir, std::fs::canonicalize(&common).unwrap_or(common)))
    }

    /// Adds `/.tern-review/` once to the repo's `info/exclude`.
    pub fn exclude_pointer_dir(&self, root: &Path) -> Result<()> {
        let rel = self.run(root, &["rev-parse", "--git-path", "info/exclude"])?;
        let path = root.join(rel.trim());
        let current = std::fs::read_to_string(&path).unwrap_or_default();
        if current.lines().any(|l| l.trim() == "/.tern-review/") {
            return Ok(());
        }
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| TrvError::internal(format!("cannot create {}: {e}", dir.display())))?;
        }
        let mut text = current;
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text.push_str("/.tern-review/\n");
        std::fs::write(&path, text).map_err(|e| TrvError::internal(format!("cannot write {}: {e}", path.display())))
    }

    pub fn current_head(&self, root: &Path) -> Result<String> {
        if let Some(b) = self.run_opt(root, &["symbolic-ref", "--short", "-q", "HEAD"])?.filter(|s| !s.is_empty()) {
            return Ok(b);
        }
        self.rev(root, "HEAD")
    }

    pub fn default_base(&self, root: &Path) -> Result<Option<String>> {
        Ok(self.run_opt(root, &["symbolic-ref", "--short", "-q", "refs/remotes/origin/HEAD"])?.filter(|s| !s.is_empty()))
    }

    /// Full sha of a revision; unknown revision is exit 4.
    pub fn rev(&self, root: &Path, rev: &str) -> Result<String> {
        let spec = format!("{rev}^{{commit}}");
        self.run_opt(root, &["rev-parse", "--verify", "-q", "--end-of-options", &spec])?
            .filter(|s| !s.is_empty())
            .ok_or_else(|| TrvError::not_found(format!("git revision '{rev}' not found")))
    }

    pub fn merge_base(&self, root: &Path, a: &str, b: &str) -> Result<Option<String>> {
        Ok(self.run_opt(root, &["merge-base", "--end-of-options", a, b])?.filter(|s| !s.is_empty()))
    }

    /// Resolves head, base and merge-base once for a review snapshot.
    pub fn range_refs(&self, root: &Path, base: &str, head: &str) -> Result<(String, String, Option<String>)> {
        let head_sha = self.rev(root, head)?;
        let base_sha = self.rev(root, base)?;
        let merge_base = self.merge_base(root, &base_sha, &head_sha)?;
        Ok((base_sha, head_sha, merge_base))
    }

    /// Commits of `merge-base(base, head)..head` oldest first, with refs already resolved.
    pub fn commits_from(&self, root: &Path, head_sha: &str, merge_base: Option<&str>) -> Result<Vec<CommitInfo>> {
        let range = match merge_base {
            Some(mb) => format!("{mb}..{head_sha}"),
            None => head_sha.to_string(),
        };
        let out = self.run(root, &["log", "--reverse", "--format=%H%x1f%s", "--end-of-options", &range])?;
        Ok(out
            .lines()
            .filter_map(|l| l.split_once('\x1f'))
            .map(|(sha, subject)| CommitInfo { sha: sha.to_string(), subject: subject.to_string() })
            .collect())
    }

    /// Commits of `base..head` oldest first (`merge-base(base, head)..head`).
    pub fn commits(&self, root: &Path, base: &str, head: &str) -> Result<Vec<CommitInfo>> {
        let (_, head_sha, merge_base) = self.range_refs(root, base, head)?;
        self.commits_from(root, &head_sha, merge_base.as_deref())
    }

    /// `git patch-id --stable` of each commit (first-parent diff for merges).
    pub fn patch_ids(&self, root: &Path, shas: &[String]) -> Result<Vec<String>> {
        let mut out = vec![String::new(); shas.len()];
        if shas.is_empty() {
            return Ok(out);
        }
        let mut args = vec!["log", "-p", "--no-walk=unsorted", "--no-ext-diff", "--diff-merges=first-parent", "--format=commit %H"];
        args.push("--end-of-options");
        args.extend(shas.iter().map(String::as_str));
        let patch = self.raw(root, &args, None)?;
        if !patch.success {
            return Err(TrvError::internal(format!("git log -p failed: {}", patch.stderr_str())));
        }
        let ids = self.raw(root, &["patch-id", "--stable"], Some(&patch.stdout))?;
        for line in ids.stdout_str().lines() {
            if let Some((pid, sha)) = line.split_once(' ')
                && let Some(i) = shas.iter().position(|s| s == sha)
            {
                out[i] = pid.to_string();
            }
        }
        Ok(out)
    }

    pub(crate) fn empty_tree(&self, root: &Path) -> Result<String> {
        let out = self.raw(root, &["hash-object", "-t", "tree", "--stdin"], Some(b""))?;
        Ok(out.stdout_str().trim().to_string())
    }

    /// Combined diff of `merge-base(base, head)..head` (or `empty_tree..head` if no merge-base).
    pub fn combined_diff(&self, root: &Path, base: &str, head: &str) -> Result<Vec<FileDiff>> {
        self.diff(root, DiffScope::Combined(base, head), 3, None)
    }

    /// Diff of one commit against its first parent (the empty tree for a root commit).
    pub fn commit_diff(&self, root: &Path, sha: &str) -> Result<Vec<FileDiff>> {
        self.diff(root, DiffScope::Commit(sha), 3, None)
    }

    /// Full sha of `HEAD`, or `None` when the checkout has no commit yet.
    pub fn head_commit(&self, root: &Path) -> Result<Option<String>> {
        Ok(self.run_opt(root, &["rev-parse", "--verify", "-q", "HEAD^{commit}"])?.filter(|s| !s.is_empty()))
    }

    /// Staged, unstaged and untracked non-ignored files against HEAD.
    pub fn working_tree_diff(&self, root: &Path) -> Result<Vec<FileDiff>> {
        self.diff(root, DiffScope::WorkingTree, 3, None)
    }

    /// Working-tree diff against a HEAD resolved earlier, so a checkout cannot change the base mid-read.
    pub(crate) fn working_tree_diff_at(
        &self, root: &Path, head: Option<&str>, context: u32, file: Option<&FileDiff>,
    ) -> Result<Vec<FileDiff>> {
        let base = match head {
            Some(sha) => sha.to_string(),
            None => self.empty_tree(root)?,
        };
        let path = file.map(|f| f.path.as_str());
        let old_path = file.and_then(|f| f.old_path.as_deref());
        let mut files = self.range_diff(root, &base, None, context, path, old_path)?;
        if path.is_none() || files.is_empty() {
            self.add_untracked(root, path, &mut files)?;
        }
        Ok(files)
    }

    pub(crate) fn diff(&self, root: &Path, scope: DiffScope<'_>, context: u32, file: Option<&FileDiff>) -> Result<Vec<FileDiff>> {
        let path = file.map(|f| f.path.as_str());
        let old_path = file.and_then(|f| f.old_path.as_deref());
        let range = |from: &str, to: Option<&str>| self.range_diff(root, from, to, context, path, old_path);
        match scope {
            DiffScope::Range(from, to) => range(from, Some(to)),
            DiffScope::Combined(base, head) => {
                let head = self.rev(root, head)?;
                let base = self.rev(root, base)?;
                let from = match self.merge_base(root, &base, &head)? {
                    Some(mb) => mb,
                    None => self.empty_tree(root)?,
                };
                range(&from, Some(&head))
            }
            DiffScope::Commit(sha) => {
                let parents = self.run(root, &["rev-list", "--parents", "-n", "1", "--end-of-options", sha])?;
                match parents.split_whitespace().nth(1) {
                    Some(parent) => range(parent, Some(sha)),
                    None => range(&self.empty_tree(root)?, Some(sha)),
                }
            }
            DiffScope::WorkingTree => {
                let head = self.head_commit(root)?;
                self.working_tree_diff_at(root, head.as_deref(), context, file)
            }
            DiffScope::WorkingTreeAt(head) => self.working_tree_diff_at(root, head, context, file),
        }
    }

    fn range_diff(
        &self, root: &Path, from: &str, to: Option<&str>, context: u32, path: Option<&str>, old_path: Option<&str>,
    ) -> Result<Vec<FileDiff>> {
        let unified = format!("-U{context}");
        let mut args = vec![
            "--literal-pathspecs", "diff", "--no-ext-diff", "--no-color", &unified, "-M", "--src-prefix=a/", "--dst-prefix=b/", from,
        ];
        args.extend(to);
        args.push("--");
        // Both names must be visible to -M or a rename becomes a deletion or addition.
        args.extend(old_path);
        args.extend(path);
        let mut files = crate::diff::parse(&self.run(root, &args)?);
        if let Some(path) = path {
            files.retain(|f| f.path == path);
        }
        Ok(files)
    }

    fn add_untracked(&self, root: &Path, path: Option<&str>, files: &mut Vec<FileDiff>) -> Result<()> {
        const MAX_UNTRACKED_BYTES: u64 = 1024 * 1024;
        let mut args = vec!["--literal-pathspecs", "ls-files", "--others", "--exclude-standard", "-z", "--"];
        args.extend(path);
        let untracked = self.run(root, &args)?;
        for rel in untracked.split('\0').filter(|s| !s.is_empty() && path.is_none_or(|p| p == *s)) {
            if rel == ".tern-review" || rel.starts_with(".tern-review/") {
                continue;
            }
            if files.iter().any(|f| f.path == rel) {
                continue;
            }
            let full = root.join(rel);
            let Ok(meta) = std::fs::metadata(&full) else {
                continue;
            };
            if !meta.is_file() {
                continue;
            }
            let hunks = if meta.len() > MAX_UNTRACKED_BYTES || crate::text::is_media(rel) {
                Vec::new()
            } else {
                let Ok(bytes) = std::fs::read(&full) else {
                    continue;
                };
                if bytes.len() as u64 > MAX_UNTRACKED_BYTES || bytes.iter().take(8192).any(|&b| b == 0) {
                    Vec::new()
                } else if let Ok(text) = crate::text::normalize(&bytes, rel) {
                    let lines: Vec<DiffLine> = text
                        .lines()
                        .enumerate()
                        .map(|(i, l)| DiffLine {
                            kind: LineKind::Add,
                            old: None,
                            new: Some((i + 1) as u32),
                            text: l.to_string(),
                        })
                        .collect();
                    if lines.is_empty() {
                        Vec::new()
                    } else {
                        vec![Hunk {
                            old_start: 0,
                            old_lines: 0,
                            new_start: 1,
                            new_lines: lines.len() as u32,
                            header: String::new(),
                            lines,
                        }]
                    }
                } else {
                    Vec::new()
                }
            };
            files.push(FileDiff { path: rel.to_string(), old_path: None, status: FileStatus::Added, hunks });
        }
        files.sort_by(|a, b| a.path.cmp(&b.path));
        Ok(())
    }

    /// Full sha of the commit `prefix` among `known` shas.
    pub fn match_sha<'a>(known: &'a [String], prefix: &str) -> Result<&'a str> {
        if prefix.len() < 4 || !prefix.chars().all(|c| c.is_ascii_hexdigit()) {
            return Err(TrvError::invalid(format!("--sha '{prefix}' must be at least 4 hex digits")));
        }
        let hits: Vec<&String> = known.iter().filter(|s| s.starts_with(&prefix.to_ascii_lowercase())).collect();
        match hits.len() {
            0 => Err(TrvError::not_found(format!("commit '{prefix}' is not in this review"))),
            1 => Ok(hits[0]),
            _ => Err(TrvError::invalid(format!("--sha '{prefix}' matches {} commits; use more digits", hits.len()))),
        }
    }
}
