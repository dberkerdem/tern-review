//! Test harness: runs the built `trv` against a temp DATA folder and temp git
//! repos. Nothing about our own code is mocked.
#![allow(dead_code)]

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde_json::Value;

pub fn trv_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_trv"))
}

pub struct Out {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
}

impl Out {
    pub fn json(&self) -> Value {
        serde_json::from_str(&self.stdout).unwrap_or_else(|e| panic!("stdout is not JSON ({e}):\n{}\nstderr: {}", self.stdout, self.stderr))
    }
    pub fn err(&self) -> Value {
        serde_json::from_str(&self.stderr).unwrap_or_else(|e| panic!("stderr is not JSON ({e}):\n{}", self.stderr))
    }
    #[track_caller]
    pub fn ok(&self) -> Value {
        assert_eq!(self.code, 0, "expected success\nstdout: {}\nstderr: {}", self.stdout, self.stderr);
        self.json()
    }
    #[track_caller]
    pub fn fails(&self, code: i32) -> Value {
        assert_eq!(self.code, code, "expected exit {code}\nstdout: {}\nstderr: {}", self.stdout, self.stderr);
        self.err()
    }
}

pub struct Env {
    pub tmp: tempfile::TempDir,
    pub data: PathBuf,
    pub cwd: PathBuf,
    pub now_ms: Option<i64>,
    pub extra_env: Vec<(String, String)>,
}

impl Env {
    pub fn new() -> Env {
        let tmp = tempfile::tempdir().expect("tempdir");
        let root = std::fs::canonicalize(tmp.path()).expect("canonical");
        let data = root.join("data");
        let cwd = root.join("work");
        std::fs::create_dir_all(&cwd).unwrap();
        Env { tmp, data, cwd, now_ms: None, extra_env: vec![] }
    }

    pub fn root(&self) -> PathBuf {
        std::fs::canonicalize(self.tmp.path()).unwrap()
    }

    pub fn cmd(&self, dir: &Path) -> Command {
        let mut c = Command::new(trv_bin());
        c.current_dir(dir)
            .env_clear()
            .env("PATH", std::env::var("PATH").unwrap_or_default())
            .env("HOME", self.root())
            .env("TRV_DATA", &self.data)
            .env("GIT_CONFIG_GLOBAL", self.root().join("gitconfig"))
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com");
        for (k, v) in std::env::vars() {
            if k.starts_with("LLVM_PROFILE") || k.starts_with("CARGO_LLVM_COV") {
                c.env(k, v);
            }
        }
        if let Some(ms) = self.now_ms {
            c.env("TRV_TEST_NOW_MS", ms.to_string());
        }
        for (k, v) in &self.extra_env {
            c.env(k, v);
        }
        c
    }

    pub fn run_in(&self, dir: &Path, args: &[&str], stdin: Option<&[u8]>) -> Out {
        let mut c = self.cmd(dir);
        c.args(args).stdout(Stdio::piped()).stderr(Stdio::piped());
        c.stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() });
        let mut child = c.spawn().expect("spawn trv");
        if let Some(data) = stdin {
            let mut pipe = child.stdin.take().unwrap();
            let data = data.to_vec();
            std::thread::spawn(move || {
                let _ = pipe.write_all(&data);
            });
        }
        let o = child.wait_with_output().expect("wait trv");
        Out {
            code: o.status.code().unwrap_or(-1),
            stdout: String::from_utf8_lossy(&o.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&o.stderr).into_owned(),
        }
    }

    pub fn trv(&self, args: &[&str]) -> Out {
        self.run_in(&self.cwd, args, None)
    }

    pub fn trv_at(&self, dir: &Path, args: &[&str]) -> Out {
        self.run_in(dir, args, None)
    }

    pub fn trv_stdin(&self, args: &[&str], stdin: &[u8]) -> Out {
        self.run_in(&self.cwd, args, Some(stdin))
    }

    pub fn git(&self, dir: &Path, args: &[&str]) -> String {
        let o = Command::new("git")
            .current_dir(dir)
            .args(args)
            .env("GIT_CONFIG_GLOBAL", self.root().join("gitconfig"))
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com")
            .env("GIT_EDITOR", "true")
            .output()
            .expect("git");
        assert!(o.status.success(), "git {args:?} failed: {}", String::from_utf8_lossy(&o.stderr));
        String::from_utf8_lossy(&o.stdout).trim().to_string()
    }

    /// A git repo in `work/<name>` on branch `main` with one commit.
    pub fn repo(&self, name: &str) -> PathBuf {
        let dir = self.cwd.join(name);
        std::fs::create_dir_all(&dir).unwrap();
        self.git(&dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("README.md"), "# Repo\n").unwrap();
        self.git(&dir, &["add", "."]);
        self.git(&dir, &["commit", "-qm", "init"]);
        dir
    }

    pub fn commit(&self, dir: &Path, file: &str, content: &str, msg: &str) -> String {
        let p = dir.join(file);
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(p, content).unwrap();
        self.git(dir, &["add", "-A"]);
        self.git(dir, &["commit", "-qm", msg]);
        self.git(dir, &["rev-parse", "HEAD"])
    }

    pub fn db(&self) -> PathBuf {
        self.data.join("reviews.db")
    }

    /// Hash of the database file (and its WAL) to prove nothing was written.
    pub fn db_state(&self) -> Vec<u8> {
        let mut v = std::fs::read(self.db()).unwrap_or_default();
        v.extend(std::fs::read(self.data.join("reviews.db-wal")).unwrap_or_default());
        v
    }

    /// Creates a doc review of `file` (written with `text`) in repo `dir`; returns `rv_N`.
    pub fn doc_review(&self, dir: &Path, file: &str, text: &str) -> String {
        std::fs::write(dir.join(file), text).unwrap();
        let out = self.trv_at(dir, &["review", "create", "--doc", file]).ok();
        out["id"].as_str().unwrap().to_string()
    }
}

/// A running `trv watch` with line access to its stdout.
pub struct Watcher {
    pub child: std::process::Child,
    stdin: Option<std::process::ChildStdin>,
    lines: std::sync::mpsc::Receiver<String>,
}

impl Env {
    pub fn watch(&self) -> Watcher {
        let mut c = self.cmd(&self.cwd);
        c.arg("watch").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit());
        let mut child = c.spawn().expect("spawn watch");
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            use std::io::BufRead;
            for l in std::io::BufReader::new(stdout).lines() {
                match l {
                    Ok(l) => {
                        if tx.send(l).is_err() {
                            return;
                        }
                    }
                    Err(_) => return,
                }
            }
        });
        let w = Watcher { stdin: child.stdin.take(), child, lines: rx };
        let first = w.next(std::time::Duration::from_secs(5)).expect("watcher startup");
        assert_eq!(first["kind"], "config-changed");
        w
    }
}

impl Watcher {
    pub fn send(&mut self, line: &str) {
        let s = self.stdin.as_mut().expect("stdin open");
        writeln!(s, "{line}").unwrap();
        s.flush().unwrap();
    }

    /// Next line within `timeout`, parsed as JSON.
    pub fn next(&self, timeout: std::time::Duration) -> Option<Value> {
        self.lines.recv_timeout(timeout).ok().map(|l| serde_json::from_str(&l).unwrap_or_else(|e| panic!("bad watch line {l}: {e}")))
    }

    /// Reads lines until `pred` matches one, or panics after `timeout`.
    #[track_caller]
    pub fn wait_for(&self, timeout: std::time::Duration, pred: impl Fn(&Value) -> bool) -> (Value, Vec<Value>) {
        let deadline = std::time::Instant::now() + timeout;
        let mut seen = Vec::new();
        loop {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            match self.next(left) {
                Some(v) if pred(&v) => return (v, seen),
                Some(v) => seen.push(v),
                None => panic!("no matching watch line within {timeout:?}; saw {seen:#?}"),
            }
        }
    }

    /// Collects lines until none arrive for `quiet`.
    pub fn drain(&self, quiet: std::time::Duration) -> Vec<Value> {
        let mut v = Vec::new();
        while let Some(l) = self.next(quiet) {
            v.push(l);
        }
        v
    }

    pub fn close_stdin(&mut self) {
        self.stdin.take();
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub fn ids(v: &Value, list: &str) -> Vec<String> {
    v[list].as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap().to_string()).collect()
}
