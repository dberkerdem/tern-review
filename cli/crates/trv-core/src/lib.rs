//! Reviews, threads, drafts, rounds, viewed marks, refresh and watch.
//! The CLI only parses arguments, calls these, and renders the result.

pub mod anchor;
pub mod diff;
pub mod exec;
pub mod git;
pub mod model;
pub mod review;
pub mod text;
pub mod thread;
pub mod viewed;
pub mod watch;

use std::path::{Path, PathBuf};

use trv_config::Config;
use trv_contract::{Actor, Result, TrvError};
use trv_store::Store;

pub use git::Git;

pub struct Ctx {
    pub store: Store,
    pub config: Config,
    pub actor: Actor,
    pub cwd: PathBuf,
    pub git: Git,
    /// Notes for stderr (e.g. a moved review root).
    pub notes: Vec<String>,
}

impl Ctx {
    pub fn open(config: Config, actor: Actor, cwd: PathBuf) -> Result<Ctx> {
        let store = Store::open(&config.store_path(), config.busy_ms())?;
        let git = Git::new(config.exec_timeout_ms());
        Ok(Ctx { store, config, actor, cwd, git, notes: Vec::new() })
    }

    pub fn now(&self) -> i64 {
        now_ms()
    }

    pub fn data(&self) -> &Path {
        &self.config.data.path
    }

    /// Reviewer-only verbs exit 77 for agents.
    pub fn require_reviewer(&self, what: &str) -> Result<()> {
        if self.actor != Actor::Reviewer {
            return Err(TrvError::denied(format!("'{what}' is a reviewer action; agents cannot do it"))
                .hint("Reply on the thread instead: `trv thread reply RV cN --outcome fixed --body TEXT`"));
        }
        Ok(())
    }
}

/// Unix milliseconds. Debug builds honor `TRV_TEST_NOW_MS` for tests.
pub fn now_ms() -> i64 {
    #[cfg(debug_assertions)]
    if let Some(ms) = std::env::var("TRV_TEST_NOW_MS").ok().and_then(|v| v.parse().ok()) {
        return ms;
    }
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or_default()
}

/// Canonical absolute path; falls back to joining with `cwd` when it does not exist.
pub fn absolute(cwd: &Path, p: &Path) -> PathBuf {
    let joined = if p.is_absolute() { p.to_path_buf() } else { cwd.join(p) };
    std::fs::canonicalize(&joined).unwrap_or(joined)
}

/// `path` relative to `root` with `/` separators, if inside it.
pub fn relative(root: &Path, path: &Path) -> Option<String> {
    let rel = path.strip_prefix(root).ok()?;
    let parts: Vec<String> = rel.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
    (!parts.is_empty()).then(|| parts.join("/"))
}
