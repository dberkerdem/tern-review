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

    /// Commits of `base..head` oldest first (`merge-base(base, head)..head`).
    pub fn commits(&self, root: &Path, base: &str, head: &str) -> Result<Vec<CommitInfo>> {
        let head_sha = self.rev(root, head)?;
        let base_sha = self.rev(root, base)?;
        let range = match self.merge_base(root, &base_sha, &head_sha)? {
            Some(mb) => format!("{mb}..{head_sha}"),
            None => head_sha,
        };
        let out = self.run(root, &["log", "--reverse", "--format=%H%x1f%s", "--end-of-options", &range])?;
        Ok(out
            .lines()
            .filter_map(|l| l.split_once('\x1f'))
            .map(|(sha, subject)| CommitInfo { sha: sha.to_string(), subject: subject.to_string() })
            .collect())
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

    fn empty_tree(&self, root: &Path) -> Result<String> {
        let out = self.raw(root, &["hash-object", "-t", "tree", "--stdin"], Some(b""))?;
        Ok(out.stdout_str().trim().to_string())
    }

    /// Diff between two revisions (`from` -> `to`).
    pub fn range_diff(&self, root: &Path, from: &str, to: &str) -> Result<Vec<FileDiff>> {
        let out = self.run(
            root,
            &["diff", "--no-ext-diff", "--no-color", "-U3", "-M", "--src-prefix=a/", "--dst-prefix=b/", from, to, "--"],
        )?;
        Ok(crate::diff::parse(&out))
    }

    /// Combined diff of `merge-base(base, head)..head` (or `empty_tree..head` if no merge-base).
    pub fn combined_diff(&self, root: &Path, base: &str, head: &str) -> Result<Vec<FileDiff>> {
        let head_sha = self.rev(root, head)?;
        let base_sha = self.rev(root, base)?;
        let from = match self.merge_base(root, &base_sha, &head_sha)? {
            Some(mb) => mb,
            None => self.empty_tree(root)?,
        };
        self.range_diff(root, &from, &head_sha)
    }

    /// Diff of one commit against its first parent (the empty tree for a root commit).
    pub fn commit_diff(&self, root: &Path, sha: &str) -> Result<Vec<FileDiff>> {
        let parents = self.run(root, &["rev-list", "--parents", "-n", "1", "--end-of-options", sha])?;
        let parent = match parents.split_whitespace().nth(1) {
            Some(p) => p.to_string(),
            None => self.empty_tree(root)?,
        };
        self.range_diff(root, &parent, sha)
    }

    /// Diff of tracked staged + unstaged changes against `HEAD` (or empty tree
    /// when `HEAD` is unborn) merged with untracked non-ignored files.
    pub fn working_tree_diff(&self, root: &Path) -> Result<Vec<FileDiff>> {
        const MAX_UNTRACKED_BYTES: u64 = 1024 * 1024;

        let base = match self.run_opt(root, &["rev-parse", "--verify", "-q", "HEAD^{commit}"])?.filter(|s| !s.is_empty()) {
            Some(_) => "HEAD".to_string(),
            None => self.empty_tree(root)?,
        };
        let out = self.run(
            root,
            &["diff", "--no-ext-diff", "--no-color", "-U3", "-M", "--src-prefix=a/", "--dst-prefix=b/", &base, "--"],
        )?;
        let mut files = crate::diff::parse(&out);

        let untracked = self.run(root, &["ls-files", "--others", "--exclude-standard", "-z"])?;
        for rel in untracked.split('\0').filter(|s| !s.is_empty()) {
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
        Ok(files)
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
