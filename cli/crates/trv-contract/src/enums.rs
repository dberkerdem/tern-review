use crate::TrvError;

/// Declares a string enum shared by clap, serde, JSON Schema and SQLite.
macro_rules! string_enum {
    ($(#[$meta:meta])* $name:ident, $label:literal { $($variant:ident = $text:literal),+ $(,)? }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord,
                 serde::Serialize, serde::Deserialize, schemars::JsonSchema, clap::ValueEnum)]
        pub enum $name {
            $(
                #[serde(rename = $text)]
                #[value(name = $text)]
                $variant,
            )+
        }

        impl $name {
            pub const ALL: &'static [$name] = &[$($name::$variant),+];
            /// Name used in `trv schema`'s `enums` map.
            pub const LABEL: &'static str = $label;

            pub fn as_str(self) -> &'static str {
                match self { $($name::$variant => $text),+ }
            }

            pub fn names() -> Vec<&'static str> {
                Self::ALL.iter().map(|v| v.as_str()).collect()
            }
        }

        impl std::str::FromStr for $name {
            type Err = TrvError;
            fn from_str(s: &str) -> Result<Self, TrvError> {
                match s {
                    $($text => Ok($name::$variant),)+
                    _ => Err(TrvError::invalid(format!(
                        "unknown {} '{}' (expected one of: {})",
                        $label, s, Self::names().join(", ")
                    ))),
                }
            }
        }

        impl std::fmt::Display for $name {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str(self.as_str())
            }
        }
    };
}

string_enum!(Actor, "actor" { Reviewer = "reviewer", Agent = "agent" });
string_enum!(Severity, "severity" { Question = "question", Nit = "nit", Blocking = "blocking" });
string_enum!(Outcome, "outcome" { Fixed = "fixed", Pushback = "pushback", Question = "question" });
string_enum!(ReviewState, "review_state" { Active = "active", Approved = "approved", Closed = "closed" });
string_enum!(CloseState, "close_state" { Approved = "approved", Closed = "closed" });
string_enum!(ReviewKind, "review_kind" { Doc = "doc", Git = "git" });
string_enum!(ThreadStatus, "thread_status" { Draft = "draft", Open = "open", Resolved = "resolved" });
string_enum!(AnchorKind, "anchor_kind" { Review = "review", File = "file", Text = "text", Lines = "lines" });
string_enum!(Side, "side" { Old = "old", New = "new" });
string_enum!(LineKind, "line_kind" { Context = "context", Add = "add", Del = "del" });
string_enum!(FileStatus, "file_status" {
    Added = "added", Modified = "modified", Deleted = "deleted", Renamed = "renamed",
    Copied = "copied", TypeChanged = "type_changed",
});
string_enum!(EventKind, "event_kind" {
    ReviewUpdated = "review-updated",
    ReviewClosed = "review-closed",
    ThreadAdded = "thread-added",
    ThreadUpdated = "thread-updated",
    MessageAdded = "message-added",
    MessageEdited = "message-edited",
    MessageRemoved = "message-removed",
    RoundSent = "round-sent",
    ViewedChanged = "viewed-changed",
    SeenChanged = "seen-changed",
});
string_enum!(Tone, "tone" {
    Accent = "accent", Info = "info", Success = "success", Warning = "warning", Error = "error",
    Pending = "pending", Neutral = "neutral", Muted = "muted", User = "user",
});
string_enum!(ValueSource, "value_source" { Flag = "flag", Env = "env", File = "file", Default = "default" });
string_enum!(PruneReason, "prune_reason" { Finished = "finished", Orphaned = "orphaned" });

impl From<CloseState> for ReviewState {
    fn from(s: CloseState) -> Self {
        match s {
            CloseState::Approved => ReviewState::Approved,
            CloseState::Closed => ReviewState::Closed,
        }
    }
}

/// Every enum by its schema label, for `trv schema`.
pub fn enum_catalog() -> Vec<(&'static str, Vec<&'static str>)> {
    vec![
        (Actor::LABEL, Actor::names()),
        (Severity::LABEL, Severity::names()),
        (Outcome::LABEL, Outcome::names()),
        (ReviewState::LABEL, ReviewState::names()),
        (CloseState::LABEL, CloseState::names()),
        (ReviewKind::LABEL, ReviewKind::names()),
        (ThreadStatus::LABEL, ThreadStatus::names()),
        (AnchorKind::LABEL, AnchorKind::names()),
        (Side::LABEL, Side::names()),
        (LineKind::LABEL, LineKind::names()),
        (FileStatus::LABEL, FileStatus::names()),
        (EventKind::LABEL, EventKind::names()),
        (Tone::LABEL, Tone::names()),
        (ValueSource::LABEL, ValueSource::names()),
        (PruneReason::LABEL, PruneReason::names()),
    ]
}
