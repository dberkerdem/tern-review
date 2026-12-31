//! Success payloads. Each is printed flat: `{"ok": true, ...payload}`.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::enums::*;

#[derive(Debug, Clone, Default, Serialize, Deserialize, JsonSchema, PartialEq, Eq)]
pub struct Counts {
    /// Threads with status `open`.
    pub open: u32,
    /// Open threads with severity `blocking`.
    pub blocking: u32,
    /// Threads waiting for the agent.
    pub waiting: u32,
    /// Agent messages the reviewer has not seen.
    pub unread: u32,
    /// Unsent reviewer messages.
    pub drafts: u32,
    pub files_viewed: u32,
    pub files_total: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Review {
    pub id: String,
    pub kind: ReviewKind,
    pub title: Option<String>,
    pub root: String,
    pub repo: Option<String>,
    pub base: Option<String>,
    pub head: Option<String>,
    pub state: ReviewState,
    /// `root` no longer exists on disk (computed on read).
    pub orphaned: bool,
    pub agent_command: Option<String>,
    pub round: i64,
    /// Path of the `.review` pointer file.
    pub pointer: String,
    pub created_at: String,
    pub updated_at: String,
    pub closed_at: Option<String>,
    pub counts: Counts,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Block {
    pub id: String,
    /// Byte offset into the normalized text (inclusive).
    pub from: usize,
    /// Byte offset into the normalized text (exclusive).
    pub to: usize,
    /// Renderable Markdown, with used reference and footnote definitions appended.
    pub text: String,
    /// Bytes of `text` before the source starts: non-Markdown files are
    /// wrapped in a code fence, so source byte `from + k` is `text` byte `offset + k`.
    pub offset: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Document {
    pub path: String,
    pub position: i64,
    pub hash: String,
    pub viewed: bool,
    /// An image, PDF, audio or video file: shown as is, with no blocks; only file comments.
    pub media: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blocks: Option<Vec<Block>>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct CommitFile {
    pub path: String,
    pub old_path: Option<String>,
    pub status: FileStatus,
    pub viewed: bool,
    pub additions: u32,
    pub deletions: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, PartialEq, Eq)]
pub struct DiffLine {
    pub kind: LineKind,
    pub old: Option<u32>,
    pub new: Option<u32>,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, PartialEq, Eq)]
pub struct Hunk {
    pub old_start: u32,
    pub old_lines: u32,
    pub new_start: u32,
    pub new_lines: u32,
    pub header: String,
    pub lines: Vec<DiffLine>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, PartialEq, Eq)]
pub struct FileDiff {
    pub path: String,
    pub old_path: Option<String>,
    pub status: FileStatus,
    pub hunks: Vec<Hunk>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Commit {
    pub sha: String,
    pub patch_id: String,
    pub position: i64,
    pub subject: String,
    pub files: Vec<CommitFile>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diff: Option<Vec<FileDiff>>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Anchor {
    pub kind: AnchorKind,
    pub path: Option<String>,
    pub quote: Option<String>,
    /// Byte offset of `quote` in the normalized text (`text` anchors).
    pub at: Option<usize>,
    /// Id of the block holding the quote (`text` anchors, `review show` only).
    pub block: Option<String>,
    pub sha: Option<String>,
    pub side: Option<Side>,
    pub line_start: Option<u32>,
    pub line_end: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Message {
    pub id: String,
    pub author: Actor,
    pub outcome: Option<Outcome>,
    pub body: String,
    /// Round the message was sent in; null for drafts.
    pub round: Option<i64>,
    pub draft: bool,
    pub seen: bool,
    pub created_at: String,
    pub edited_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Thread {
    pub id: String,
    pub author: Actor,
    pub key: Option<String>,
    pub source: Option<String>,
    pub severity: Severity,
    pub status: ThreadStatus,
    pub outdated: bool,
    /// The last message is a sent reviewer message.
    pub waiting: bool,
    /// Agent messages not yet seen by the reviewer.
    pub unread: u32,
    pub anchor: Anchor,
    pub suggestion: Option<String>,
    /// When the reviewer applied the suggestion (`thread apply`); applied once.
    pub applied_at: Option<String>,
    pub messages: Vec<Message>,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, PartialEq, Eq)]
pub struct Event {
    /// Increasing cursor; pass the highest seen to `watch --since`.
    pub id: i64,
    pub kind: EventKind,
    pub thread: Option<String>,
    pub created_at: String,
}

// ---- command payloads ----

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ReviewCreated {
    pub id: String,
    /// False when `--reuse` returned an existing review.
    pub created: bool,
    pub review: Review,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ReviewList {
    pub reviews: Vec<Review>,
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ReviewShow {
    pub review: Review,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub documents: Option<Vec<Document>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commits: Option<Vec<Commit>>,
    /// Code reviews: files changed across the combined branch diff.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub combined_files: Option<Vec<CommitFile>>,
    /// Code reviews: parsed hunks of the combined branch diff (`--combined`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub combined_diff: Option<Vec<FileDiff>>,
    /// Code reviews: files changed in the working tree (staged, unstaged, untracked).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub working_files: Option<Vec<CommitFile>>,
    /// Code reviews: parsed hunks of the working-tree diff (`--working-tree`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub working_diff: Option<Vec<FileDiff>>,
    /// Code reviews: sha of the newest commit at the reviewer's last look (`review seen`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_look: Option<String>,
    pub threads: Vec<Thread>,
    /// Highest event id of this review.
    pub cursor: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ReviewOne {
    pub review: Review,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ReviewRefreshed {
    pub review: String,
    /// Events written by this refresh (empty when nothing changed).
    pub events: Vec<Event>,
    pub cursor: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ReviewPath {
    pub review: String,
    pub pointer: String,
    /// The pointer file was missing and was written again.
    pub recreated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ReviewRemoved {
    pub id: String,
    pub dry_run: bool,
    /// Pointer file removed (or that would be removed).
    pub pointer: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct PrunedReview {
    pub id: String,
    pub reason: PruneReason,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Pruned {
    pub dry_run: bool,
    pub keep_days: u32,
    pub removed: Vec<PrunedReview>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ThreadAdded {
    pub review: String,
    /// False when `--key` matched an existing thread.
    pub created: bool,
    /// True when the thread was written (new, or updated through `--key`).
    pub changed: bool,
    pub thread: Thread,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ThreadList {
    pub review: String,
    pub threads: Vec<Thread>,
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ThreadOne {
    pub review: String,
    pub thread: Thread,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ThreadReplied {
    pub review: String,
    pub thread: String,
    pub message: Message,
    pub waiting: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct Draft {
    pub thread: String,
    pub message: Message,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct DraftList {
    pub review: String,
    pub drafts: Vec<Draft>,
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct DraftEdited {
    pub review: String,
    pub thread: String,
    pub message: Message,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct DraftRemoved {
    pub review: String,
    pub id: String,
    pub thread: String,
    /// The thread had only this draft and was removed too.
    pub thread_removed: bool,
    pub dry_run: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct RoundSent {
    pub review: String,
    pub round: i64,
    pub threads: Vec<String>,
    pub messages: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ViewedMark {
    /// Commit sha (`git` per-commit marks); null for `doc` reviews and `git` combined-diff marks.
    pub sha: Option<String>,
    pub path: String,
    /// The mark still matches the current content.
    pub viewed: bool,
    pub viewed_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ViewedList {
    pub review: String,
    pub marks: Vec<ViewedMark>,
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ViewedChanged {
    pub review: String,
    /// Files marked or unmarked by this call.
    pub files: Vec<String>,
    pub sha: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ConfigPath {
    pub path: String,
    pub source: ValueSource,
    pub exists: bool,
    pub data: String,
    pub data_source: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct SettingValue {
    pub key: String,
    pub value: Value,
    pub source: ValueSource,
    pub env: String,
    pub description: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ConfigList {
    pub path: String,
    pub settings: Vec<SettingValue>,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ConfigValue {
    pub key: String,
    pub value: Value,
    pub source: ValueSource,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct ConfigWritten {
    pub key: String,
    pub path: String,
    /// The value now in effect (after `reset`, the default or env value).
    pub value: Value,
    pub source: ValueSource,
}

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub struct SkillText {
    pub name: String,
    pub text: String,
}

/// One line on `trv watch` stdout.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum WatchLine {
    Event { review: String, event: Event },
    DocChanged { review: String, file: String },
    CommitsChanged { review: String },
    ReviewGone { review: String },
    ConfigChanged,
    WatchError { review: Option<String>, error_kind: String, error: String },
}

impl WatchLine {
    pub const KINDS: [&'static str; 6] =
        ["event", "doc-changed", "commits-changed", "review-gone", "config-changed", "watch-error"];
}

/// Success payload type of each command, by command path.
pub const COMMAND_PAYLOADS: &[(&str, &str)] = &[
    ("review create", "ReviewCreated"),
    ("review list", "ReviewList"),
    ("review show", "ReviewShow"),
    ("review path", "ReviewPath"),
    ("review refresh", "ReviewRefreshed"),
    ("review close", "ReviewOne"),
    ("review reopen", "ReviewOne"),
    ("review pin", "ReviewOne"),
    ("review seen", "ReviewOne"),
    ("review rm", "ReviewRemoved"),
    ("thread add", "ThreadAdded"),
    ("thread list", "ThreadList"),
    ("thread show", "ThreadOne"),
    ("thread reply", "ThreadReplied"),
    ("thread severity", "ThreadOne"),
    ("thread resolve", "ThreadOne"),
    ("thread reopen", "ThreadOne"),
    ("thread seen", "ThreadOne"),
    ("thread apply", "ThreadOne"),
    ("draft list", "DraftList"),
    ("draft edit", "DraftEdited"),
    ("draft rm", "DraftRemoved"),
    ("round send", "RoundSent"),
    ("viewed set", "ViewedChanged"),
    ("viewed unset", "ViewedChanged"),
    ("viewed list", "ViewedList"),
    ("config path", "ConfigPath"),
    ("config list", "ConfigList"),
    ("config get", "ConfigValue"),
    ("config set", "ConfigWritten"),
    ("config reset", "ConfigWritten"),
    ("prune", "Pruned"),
    ("skill print", "SkillText"),
];

/// JSON Schemas of every payload type named in [`COMMAND_PAYLOADS`], plus `WatchLine`.
pub fn payload_schemas() -> Vec<(&'static str, Value)> {
    fn s<T: JsonSchema>() -> Value {
        serde_json::to_value(schemars::schema_for!(T)).unwrap_or(Value::Null)
    }
    vec![
        ("ReviewCreated", s::<ReviewCreated>()),
        ("ReviewList", s::<ReviewList>()),
        ("ReviewShow", s::<ReviewShow>()),
        ("ReviewPath", s::<ReviewPath>()),
        ("ReviewRefreshed", s::<ReviewRefreshed>()),
        ("ReviewOne", s::<ReviewOne>()),
        ("ReviewRemoved", s::<ReviewRemoved>()),
        ("Pruned", s::<Pruned>()),
        ("ThreadAdded", s::<ThreadAdded>()),
        ("ThreadList", s::<ThreadList>()),
        ("ThreadOne", s::<ThreadOne>()),
        ("ThreadReplied", s::<ThreadReplied>()),
        ("DraftList", s::<DraftList>()),
        ("DraftEdited", s::<DraftEdited>()),
        ("DraftRemoved", s::<DraftRemoved>()),
        ("RoundSent", s::<RoundSent>()),
        ("ViewedChanged", s::<ViewedChanged>()),
        ("ViewedList", s::<ViewedList>()),
        ("ConfigPath", s::<ConfigPath>()),
        ("ConfigList", s::<ConfigList>()),
        ("ConfigValue", s::<ConfigValue>()),
        ("ConfigWritten", s::<ConfigWritten>()),
        ("SkillText", s::<SkillText>()),
        ("WatchLine", s::<WatchLine>()),
    ]
}
