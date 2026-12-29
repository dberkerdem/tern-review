//! One clap enum per noun, and dispatch into `trv-core`. This module only
//! parses, calls, and returns payloads.

use std::path::PathBuf;

use clap::{Args, Subcommand};
use serde::Serialize;
use serde_json::Value;
use trv_contract::*;
use trv_core::{review, thread, viewed};

use crate::{Format, Run, read_body, read_text_arg};

fn to_value<T: Serialize>(v: T) -> Result<Value> {
    serde_json::to_value(v).map_err(|e| TrvError::internal(format!("cannot encode output: {e}")))
}

/// `[RV] ID`: the review is optional inside a checkout.
fn split_ids(ids: &[String]) -> (Option<&str>, &str) {
    match ids {
        [rv, id] => (Some(rv.as_str()), id.as_str()),
        [id] => (None, id.as_str()),
        _ => (None, ""),
    }
}

#[derive(Args, Debug)]
pub struct Paging {
    /// Return at most N items; the payload then carries `next_cursor`.
    #[arg(long, value_name = "N")]
    pub limit: Option<usize>,
    /// Continue after a previous page (`next_cursor`).
    #[arg(long, value_name = "C")]
    pub cursor: Option<String>,
}

#[derive(Args, Debug)]
#[group(required = false, multiple = false)]
pub struct Body {
    /// Message text. Use --body-file - to pass it on stdin.
    #[arg(long, allow_hyphen_values = true, value_name = "TEXT")]
    pub body: Option<String>,
    /// Read the message text from a file (`-` = stdin).
    #[arg(long, value_name = "PATH")]
    pub body_file: Option<PathBuf>,
}

impl Body {
    fn read(self) -> Result<String> {
        read_body(self.body, self.body_file)
    }
}

// ---------- review ----------

#[derive(Subcommand, Debug)]
pub enum ReviewVerb {
    /// Create a document review (--doc) or a code review of a branch (--base).
    Create {
        /// File to review; repeat for several files.
        #[arg(long = "doc", value_name = "FILE", conflicts_with_all = ["base", "head"])]
        docs: Vec<PathBuf>,
        /// Base branch of a code review (default review.default_base, else origin/HEAD).
        #[arg(long, value_name = "REF")]
        base: Option<String>,
        /// Head of a code review (default: the current branch).
        #[arg(long, value_name = "REF")]
        head: Option<String>,
        #[arg(long)]
        title: Option<String>,
        /// Return the active review of the same files (or branch) if one exists.
        #[arg(long)]
        reuse: bool,
        /// Pin the agent command that answers this review.
        #[arg(long, value_name = "CMD")]
        agent_command: Option<String>,
    },
    /// List reviews (active only unless --all or --state).
    #[command(visible_alias = "ls")]
    List {
        #[arg(long, conflicts_with = "state")]
        all: bool,
        #[arg(long, value_enum)]
        state: Option<ReviewState>,
        /// Only document reviews that include this file.
        #[arg(long, value_name = "FILE")]
        file: Option<PathBuf>,
        #[command(flatten)]
        paging: Paging,
    },
    /// Everything about one review: documents and blocks, or commits; threads; event cursor.
    Show {
        rv: Option<String>,
        /// Re-anchor threads to the current files or commits first.
        #[arg(long)]
        refresh: bool,
        /// Include the parsed diff of this commit (code reviews).
        #[arg(long, value_name = "SHA", conflicts_with_all = ["combined", "working_tree"])]
        sha: Option<String>,
        /// Include the parsed combined branch diff (code reviews).
        #[arg(long, conflicts_with = "working_tree")]
        combined: bool,
        /// Include the parsed working-tree diff (staged, unstaged, untracked; code reviews).
        #[arg(long)]
        working_tree: bool,
        /// Include unchanged lines from the start to the end of each changed file.
        #[arg(long)]
        full_file: bool,
        /// Restrict the parsed diff to this path without filtering file lists.
        #[arg(long, value_name = "PATH")]
        file: Option<String>,
        /// Only commits after the reviewer's last look (code reviews).
        #[arg(long)]
        since_last_look: bool,
    },
    /// Record the newest commit as the reviewer's last look (reviewer only, code reviews).
    Seen { rv: Option<String> },
    /// Path of the review's pointer file for `tern open` (writes it again when missing).
    Path { rv: Option<String> },
    /// Re-anchor threads to the current files or commits.
    Refresh { rv: Option<String> },
    /// Close a review as approved or closed (reviewer only).
    Close {
        rv: Option<String>,
        #[arg(long, value_enum)]
        state: CloseState,
    },
    /// Make a closed review active again (reviewer only).
    Reopen { rv: Option<String> },
    /// Pin or clear the agent command of a review.
    Pin {
        rv: Option<String>,
        #[arg(long, value_name = "CMD", allow_hyphen_values = true, required_unless_present = "clear", conflicts_with = "clear")]
        command: Option<String>,
        #[arg(long)]
        clear: bool,
    },
    /// Remove a review and its pointer file (reviewer only).
    Rm {
        rv: Option<String>,
        #[arg(long)]
        dry_run: bool,
    },
}

fn review(run: &Run, verb: ReviewVerb, notes: &mut Vec<String>) -> Result<Value> {
    let mut ctx = run.ctx()?;
    let out = match verb {
        ReviewVerb::Create { docs, base, head, title, reuse, agent_command } => {
            if docs.is_empty() {
                to_value(review::create_git(&mut ctx, review::GitCreate { base, head, title, reuse, agent_command })?)
            } else {
                to_value(review::create_doc(&mut ctx, review::DocCreate { files: docs, title, reuse, agent_command })?)
            }
        }
        ReviewVerb::List { all, state, file, paging } => to_value(review::list(
            &mut ctx,
            review::ListArgs { all, state, file, limit: paging.limit, cursor: paging.cursor },
        )?),
        ReviewVerb::Show { rv, refresh, sha, combined, working_tree, since_last_look, full_file, file } => {
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            let args = review::ShowArgs { refresh, sha, combined, working_tree, since_last_look, full_file, file };
            to_value(review::show(&mut ctx, row, args)?)
        }
        ReviewVerb::Seen { rv } => {
            ctx.require_reviewer("review seen")?;
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(review::seen(&mut ctx, &row)?)
        }
        ReviewVerb::Path { rv } => {
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(review::path(&mut ctx, &row)?)
        }
        ReviewVerb::Refresh { rv } => {
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(review::refresh_cmd(&mut ctx, &row)?)
        }
        ReviewVerb::Close { rv, state } => {
            ctx.require_reviewer("review close")?;
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(review::close(&mut ctx, &row, state)?)
        }
        ReviewVerb::Reopen { rv } => {
            ctx.require_reviewer("review reopen")?;
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(review::reopen(&mut ctx, &row)?)
        }
        ReviewVerb::Pin { rv, command, clear: _ } => {
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(review::pin(&mut ctx, &row, command)?)
        }
        ReviewVerb::Rm { rv, dry_run } => {
            ctx.require_reviewer("review rm")?;
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(review::rm(&mut ctx, &row, dry_run)?)
        }
    };
    notes.append(&mut ctx.notes);
    out
}

// ---------- thread ----------

#[derive(Args, Debug)]
pub struct AnchorArgs {
    /// File of the review (path relative to the review root or the current folder).
    #[arg(long, value_name = "F")]
    pub file: Option<String>,
    /// Exact text to anchor on (document reviews).
    #[arg(long, value_name = "Q", allow_hyphen_values = true)]
    pub quote: Option<String>,
    /// Which occurrence of --quote, 1-based.
    #[arg(long, value_name = "K")]
    pub occurrence: Option<usize>,
    /// Half-open UTF-8 byte range A-B of the normalized file text (document reviews).
    #[arg(long, value_name = "A-B")]
    pub range: Option<String>,
    /// Commit of a code review (4+ hex digits; omit for combined branch diff).
    #[arg(long, value_name = "S", conflicts_with = "working_tree")]
    pub sha: Option<String>,
    /// Anchor on the working-tree diff (staged, unstaged, untracked; code reviews).
    #[arg(long)]
    pub working_tree: bool,
    /// Allow --lines anywhere in a changed file, including unchanged context.
    #[arg(long)]
    pub full_file: bool,
    /// Side of the diff for --lines.
    #[arg(long, value_enum)]
    pub side: Option<Side>,
    /// Line range A-B on --side, inside the diff hunks.
    #[arg(long, value_name = "A-B")]
    pub lines: Option<String>,
}

#[derive(Subcommand, Debug)]
#[allow(clippy::large_enum_variant)] // parsed once per process
pub enum ThreadVerb {
    /// Open a thread. Reviewer threads start as drafts; agent threads are open at once.
    Add {
        rv: Option<String>,
        #[command(flatten)]
        anchor: AnchorArgs,
        #[arg(long, value_enum)]
        severity: Option<Severity>,
        /// Stable key: adding the same key again updates or does nothing.
        #[arg(long, value_name = "K")]
        key: Option<String>,
        /// Name of the agent or tool that found this.
        #[arg(long, value_name = "NAME")]
        source: Option<String>,
        /// Replacement text for the anchored quote or lines.
        #[arg(long, value_name = "TEXT", allow_hyphen_values = true, conflicts_with = "suggestion_file")]
        suggestion: Option<String>,
        /// Read the suggestion from a file (`-` = stdin).
        #[arg(long, value_name = "PATH")]
        suggestion_file: Option<PathBuf>,
        #[command(flatten)]
        body: Body,
    },
    /// List threads with filters.
    #[command(visible_alias = "ls")]
    List {
        rv: Option<String>,
        #[arg(long, value_enum)]
        author: Option<Actor>,
        /// Only threads waiting for the agent.
        #[arg(long)]
        waiting: bool,
        #[arg(long, value_enum)]
        status: Option<ThreadStatus>,
        #[arg(long, value_enum)]
        severity: Option<Severity>,
        #[arg(long, value_name = "F")]
        file: Option<String>,
        #[command(flatten)]
        paging: Paging,
    },
    /// Show one thread with its messages.
    Show {
        #[arg(num_args = 1..=2, value_names = ["RV", "THREAD"], required = true)]
        ids: Vec<String>,
    },
    /// Reply. Agents pass --outcome; reviewer replies are drafts.
    Reply {
        #[arg(num_args = 1..=2, value_names = ["RV", "THREAD"], required = true)]
        ids: Vec<String>,
        #[arg(long, value_enum)]
        outcome: Option<Outcome>,
        #[command(flatten)]
        body: Body,
    },
    /// Change the severity (reviewer only).
    Severity {
        #[arg(num_args = 1..=2, value_names = ["RV", "THREAD"], required = true)]
        ids: Vec<String>,
        #[arg(long, value_enum)]
        severity: Severity,
    },
    /// Resolve an open thread (reviewer only).
    Resolve {
        #[arg(num_args = 1..=2, value_names = ["RV", "THREAD"], required = true)]
        ids: Vec<String>,
    },
    /// Reopen a resolved thread (reviewer only).
    Reopen {
        #[arg(num_args = 1..=2, value_names = ["RV", "THREAD"], required = true)]
        ids: Vec<String>,
    },
    /// Mark the agent messages of a thread as seen (reviewer only).
    Seen {
        #[arg(num_args = 1..=2, value_names = ["RV", "THREAD"], required = true)]
        ids: Vec<String>,
    },
    /// Write the thread's suggestion into the file, once (reviewer only).
    Apply {
        #[arg(num_args = 1..=2, value_names = ["RV", "THREAD"], required = true)]
        ids: Vec<String>,
        /// Check that it applies; write nothing.
        #[arg(long)]
        dry_run: bool,
    },
}

fn thread_cmd(run: &Run, verb: ThreadVerb, notes: &mut Vec<String>) -> Result<Value> {
    let mut ctx = run.ctx()?;
    let out = match verb {
        ThreadVerb::Add { rv, anchor, severity, key, source, suggestion, suggestion_file, body } => {
            let suggestion = match (suggestion, suggestion_file) {
                (Some(s), _) => Some(s),
                (None, Some(f)) => Some(read_text_arg(&f, "--suggestion-file")?),
                (None, None) => None,
            };
            let body = body.read()?;
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(thread::add(
                &mut ctx,
                &row,
                thread::AddArgs {
                    file: anchor.file,
                    quote: anchor.quote,
                    occurrence: anchor.occurrence,
                    range: anchor.range,
                    sha: anchor.sha,
                    working_tree: anchor.working_tree,
                    full_file: anchor.full_file,
                    side: anchor.side,
                    lines: anchor.lines,
                    severity,
                    body,
                    key,
                    source,
                    suggestion,
                },
            )?)
        }
        ThreadVerb::List { rv, author, waiting, status, severity, file, paging } => {
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(thread::list(
                &ctx,
                &row,
                thread::ListArgs { author, waiting, status, severity, file, limit: paging.limit, cursor: paging.cursor },
            )?)
        }
        ThreadVerb::Show { ids } => {
            let (rv, id) = split_ids(&ids);
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::show(&ctx, &row, id)?)
        }
        ThreadVerb::Reply { ids, outcome, body } => {
            let (rv, id) = split_ids(&ids);
            let body = body.read()?;
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::reply(&mut ctx, &row, id, body, outcome)?)
        }
        ThreadVerb::Severity { ids, severity } => {
            ctx.require_reviewer("thread severity")?;
            let (rv, id) = split_ids(&ids);
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::severity(&mut ctx, &row, id, severity)?)
        }
        ThreadVerb::Resolve { ids } => {
            ctx.require_reviewer("thread resolve")?;
            let (rv, id) = split_ids(&ids);
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::set_status(&mut ctx, &row, id, ThreadStatus::Resolved)?)
        }
        ThreadVerb::Reopen { ids } => {
            ctx.require_reviewer("thread reopen")?;
            let (rv, id) = split_ids(&ids);
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::set_status(&mut ctx, &row, id, ThreadStatus::Open)?)
        }
        ThreadVerb::Seen { ids } => {
            ctx.require_reviewer("thread seen")?;
            let (rv, id) = split_ids(&ids);
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::seen(&mut ctx, &row, id)?)
        }
        ThreadVerb::Apply { ids, dry_run } => {
            ctx.require_reviewer("thread apply")?;
            let (rv, id) = split_ids(&ids);
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::apply(&mut ctx, &row, id, dry_run)?)
        }
    };
    notes.append(&mut ctx.notes);
    out
}

// ---------- draft / round ----------

#[derive(Subcommand, Debug)]
pub enum DraftVerb {
    /// List unsent reviewer messages.
    #[command(visible_alias = "ls")]
    List {
        rv: Option<String>,
        #[command(flatten)]
        paging: Paging,
    },
    /// Replace the text of a draft (reviewer only).
    Edit {
        #[arg(num_args = 1..=2, value_names = ["RV", "MESSAGE"], required = true)]
        ids: Vec<String>,
        #[command(flatten)]
        body: Body,
    },
    /// Delete a draft; a draft thread with no other message goes too (reviewer only).
    Rm {
        #[arg(num_args = 1..=2, value_names = ["RV", "MESSAGE"], required = true)]
        ids: Vec<String>,
        #[arg(long)]
        dry_run: bool,
    },
}

fn draft(run: &Run, verb: DraftVerb, notes: &mut Vec<String>) -> Result<Value> {
    let mut ctx = run.ctx()?;
    let out = match verb {
        DraftVerb::List { rv, paging } => {
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(thread::draft_list(&ctx, &row, paging.limit, paging.cursor.as_deref())?)
        }
        DraftVerb::Edit { ids, body } => {
            ctx.require_reviewer("draft edit")?;
            let (rv, id) = split_ids(&ids);
            let body = body.read()?;
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::draft_edit(&mut ctx, &row, id, body)?)
        }
        DraftVerb::Rm { ids, dry_run } => {
            ctx.require_reviewer("draft rm")?;
            let (rv, id) = split_ids(&ids);
            let row = review::resolve(&mut ctx, rv)?;
            to_value(thread::draft_rm(&mut ctx, &row, id, dry_run)?)
        }
    };
    notes.append(&mut ctx.notes);
    out
}

#[derive(Subcommand, Debug)]
pub enum RoundVerb {
    /// Send drafts: all, or one thread's (reviewer only).
    Send {
        rv: Option<String>,
        #[arg(long, value_name = "cN")]
        thread: Option<String>,
    },
}

fn round(run: &Run, verb: RoundVerb, notes: &mut Vec<String>) -> Result<Value> {
    let mut ctx = run.ctx()?;
    let RoundVerb::Send { rv, thread: only } = verb;
    ctx.require_reviewer("round send")?;
    let row = review::resolve(&mut ctx, rv.as_deref())?;
    let out = to_value(thread::round_send(&mut ctx, &row, only.as_deref())?);
    notes.append(&mut ctx.notes);
    out
}

// ---------- viewed ----------

#[derive(Args, Debug)]
pub struct ViewedTarget {
    rv: Option<String>,
    #[arg(long, value_name = "F", conflicts_with = "all", required_unless_present = "all")]
    file: Option<String>,
    /// Every file (of the commit, combined diff, or working tree, for code reviews).
    #[arg(long)]
    all: bool,
    /// Commit (code reviews; omit for combined branch diff).
    #[arg(long, value_name = "S", conflicts_with = "working_tree")]
    sha: Option<String>,
    /// Working-tree diff (staged, unstaged, untracked; code reviews).
    #[arg(long)]
    working_tree: bool,
}

#[derive(Subcommand, Debug)]
pub enum ViewedVerb {
    /// Mark files viewed (reviewer only).
    Set(ViewedTarget),
    /// Clear viewed marks (reviewer only).
    Unset(ViewedTarget),
    /// List viewed marks; `viewed` is false when the content changed since.
    #[command(visible_alias = "ls")]
    List {
        rv: Option<String>,
        /// Filter to marks of one commit (code reviews).
        #[arg(long, value_name = "S")]
        sha: Option<String>,
        #[command(flatten)]
        paging: Paging,
    },
}

fn viewed_cmd(run: &Run, verb: ViewedVerb, notes: &mut Vec<String>) -> Result<Value> {
    let mut ctx = run.ctx()?;
    let out = match verb {
        ViewedVerb::Set(t) => {
            ctx.require_reviewer("viewed set")?;
            let row = review::resolve(&mut ctx, t.rv.as_deref())?;
            to_value(viewed::set(
                &mut ctx,
                &row,
                viewed::ViewedArgs { file: t.file, all: t.all, sha: t.sha, working_tree: t.working_tree },
                true,
            )?)
        }
        ViewedVerb::Unset(t) => {
            ctx.require_reviewer("viewed unset")?;
            let row = review::resolve(&mut ctx, t.rv.as_deref())?;
            to_value(viewed::set(
                &mut ctx,
                &row,
                viewed::ViewedArgs { file: t.file, all: t.all, sha: t.sha, working_tree: t.working_tree },
                false,
            )?)
        }
        ViewedVerb::List { rv, sha, paging } => {
            let row = review::resolve(&mut ctx, rv.as_deref())?;
            to_value(viewed::list(&ctx, &row, sha.as_deref(), paging.limit, paging.cursor.as_deref())?)
        }
    };
    notes.append(&mut ctx.notes);
    out
}

// ---------- config ----------

#[derive(Subcommand, Debug)]
pub enum ConfigVerb {
    /// Which config file is in use and why.
    Path,
    /// Every key: effective value, source, description.
    #[command(visible_alias = "ls")]
    List,
    /// One key's effective value and source.
    Get { key: String },
    /// Write one key to the config file (comments and order are kept).
    Set {
        key: String,
        #[arg(allow_hyphen_values = true)]
        value: String,
    },
    /// Remove one key from the config file.
    Reset { key: String },
}

fn config(run: &Run, verb: ConfigVerb) -> Result<Value> {
    match verb {
        ConfigVerb::Path => {
            let c = run.config_with(&[])?;
            to_value(ConfigPath {
                path: c.file.to_string_lossy().into_owned(),
                source: c.file_source,
                exists: c.file_exists,
                data: c.data.path.to_string_lossy().into_owned(),
                data_source: c.data.source.clone(),
            })
        }
        ConfigVerb::List => {
            let c = run.config_with(&[])?;
            to_value(ConfigList { path: c.file.to_string_lossy().into_owned(), settings: c.list() })
        }
        ConfigVerb::Get { key } => {
            let c = run.config_with(&[])?;
            let (value, source) = c.get(&key)?;
            to_value(ConfigValue { key, value: value.clone(), source })
        }
        ConfigVerb::Set { key, value } => {
            trv_config::validate_key(&key)?;
            let c = run.config_with(&[])?;
            trv_config::set_key(&c.file, &key, &value)?;
            written(run, key)
        }
        ConfigVerb::Reset { key } => {
            trv_config::validate_key(&key)?;
            let c = run.config_with(&[])?;
            trv_config::reset_key(&c.file, &key)?;
            written(run, key)
        }
    }
}

fn written(run: &Run, key: String) -> Result<Value> {
    let c = run.config_with(&[])?;
    let (value, source) = c.get(&key)?;
    to_value(ConfigWritten { key, path: c.file.to_string_lossy().into_owned(), value: value.clone(), source })
}

// ---------- prune / skill / schema / watch ----------

#[derive(Args, Debug)]
pub struct PruneArgs {
    /// Age like 30d (default store.keep_days).
    #[arg(long, value_name = "DAYS")]
    pub keep: Option<String>,
    #[arg(long)]
    pub dry_run: bool,
}

#[derive(Serialize)]
struct ResolvedPaths {
    paths: Vec<String>,
}

#[derive(Subcommand, Debug)]
pub enum SkillVerb {
    /// Print SKILL.md.
    Print,
}

pub const SKILL_MD: &str = include_str!("../../../../skill/SKILL.md");

pub(crate) fn dispatch(run: &Run, noun: crate::Noun, format: Format, notes: &mut Vec<String>) -> Result<Value> {
    use crate::Noun;
    match noun {
        Noun::Review { verb } => review(run, verb, notes),
        Noun::Thread { verb } => thread_cmd(run, verb, notes),
        Noun::Draft { verb } => draft(run, verb, notes),
        Noun::Round { verb } => round(run, verb, notes),
        Noun::Viewed { verb } => viewed_cmd(run, verb, notes),
        Noun::Config { verb } => config(run, verb),
        Noun::Prune(a) => {
            let flags: Vec<(&str, String)> = match &a.keep {
                Some(k) => vec![("store.keep_days", review::parse_keep(k)?.to_string())],
                None => vec![],
            };
            let mut ctx = run.ctx_with(&flags)?;
            ctx.require_reviewer("prune")?;
            let keep = ctx.config.keep_days();
            to_value(review::prune(&mut ctx, keep, a.dry_run)?)
        }
        Noun::Path { paths } => {
            let paths = paths.iter().map(|p| trv_core::absolute(&run.cwd, p).to_string_lossy().into_owned()).collect();
            to_value(ResolvedPaths { paths })
        }
        Noun::Skill { verb: SkillVerb::Print } => {
            if format == Format::Text {
                crate::output::raw(SKILL_MD);
                return Ok(Value::Null);
            }
            to_value(SkillText { name: "tern-review".into(), text: SKILL_MD.into() })
        }
        Noun::Schema => Ok(crate::schema::build()),
        Noun::Watch => {
            let mut ctx = run.ctx()?;
            let stdin = std::io::BufReader::new(std::io::stdin());
            let mut stdout = std::io::stdout();
            trv_core::watch::run(&mut ctx, stdin, &mut stdout)?;
            Ok(Value::Null)
        }
    }
}
