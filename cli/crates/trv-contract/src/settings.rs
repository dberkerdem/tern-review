//! Catalog of every `config.toml` key. `trv config` and `trv schema` read it.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SettingKind {
    /// A file path; an empty string is rejected.
    Path,
    Int { min: i64, max: i64 },
    Bool,
    String,
    Enum(&'static [&'static str]),
    /// One of Tern's tone names.
    Tone,
}

impl SettingKind {
    pub fn name(self) -> &'static str {
        match self {
            SettingKind::Path => "path",
            SettingKind::Int { .. } => "int",
            SettingKind::Bool => "bool",
            SettingKind::String => "string",
            SettingKind::Enum(_) => "enum",
            SettingKind::Tone => "tone",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Setting {
    /// `section.key`
    pub key: &'static str,
    pub kind: SettingKind,
    /// Built-in default; `None` when it is computed (shown as `default_note`).
    pub default: Option<DefaultValue>,
    pub default_note: &'static str,
    pub description: &'static str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DefaultValue {
    Int(i64),
    Bool(bool),
    Str(&'static str),
}

impl Setting {
    /// `TRV_<SECTION>_<KEY>`
    pub fn env(&self) -> String {
        format!("TRV_{}", self.key.replace('.', "_").to_ascii_uppercase())
    }
}

const TONES: &str = "accent, info, success, warning, error, pending, neutral, muted, user";

pub const SETTINGS: &[Setting] = &[
    Setting {
        key: "store.path",
        kind: SettingKind::Path,
        default: None,
        default_note: "DATA/reviews.db",
        description: "Path to the central SQLite database",
    },
    Setting {
        key: "store.keep_days",
        kind: SettingKind::Int { min: 1, max: 3650 },
        default: Some(DefaultValue::Int(30)),
        default_note: "30",
        description: "Default age in days for trv prune --keep",
    },
    Setting {
        key: "docs.outside_git",
        kind: SettingKind::Bool,
        default: Some(DefaultValue::Bool(false)),
        default_note: "false",
        description: "Allow document reviews outside a git checkout (pointers in DATA/docs/)",
    },
    Setting {
        key: "review.severity",
        kind: SettingKind::Enum(&["question", "nit", "blocking"]),
        default: Some(DefaultValue::Str("question")),
        default_note: "question",
        description: "Default severity of a new comment",
    },
    Setting {
        key: "review.open_markdown",
        kind: SettingKind::Bool,
        default: Some(DefaultValue::Bool(false)),
        default_note: "false",
        description: "Tern plugin: open every Markdown file in the review view",
    },
    Setting {
        key: "review.default_base",
        kind: SettingKind::String,
        default: None,
        default_note: "remote default branch (origin/HEAD)",
        description: "Default --base for trv review create",
    },
    Setting {
        key: "agent.default_command",
        kind: SettingKind::String,
        default: Some(DefaultValue::Str("")),
        default_note: "empty (Tern's default agent)",
        description: "Command to start an agent when none is pinned or running",
    },
    Setting {
        key: "colors.blocking",
        kind: SettingKind::Tone,
        default: Some(DefaultValue::Str("error")),
        default_note: "error",
        description: "Highlight tone of blocking threads",
    },
    Setting {
        key: "colors.question",
        kind: SettingKind::Tone,
        default: Some(DefaultValue::Str("warning")),
        default_note: "warning",
        description: "Highlight tone of question threads",
    },
    Setting {
        key: "colors.nit",
        kind: SettingKind::Tone,
        default: Some(DefaultValue::Str("neutral")),
        default_note: "neutral",
        description: "Highlight tone of nit threads",
    },
    Setting {
        key: "colors.resolved",
        kind: SettingKind::Tone,
        default: Some(DefaultValue::Str("success")),
        default_note: "success",
        description: "Highlight tone of resolved threads, any severity",
    },
    Setting {
        key: "limits.busy_ms",
        kind: SettingKind::Int { min: 0, max: 600_000 },
        default: Some(DefaultValue::Int(5000)),
        default_note: "5000",
        description: "SQLite busy timeout in milliseconds",
    },
    Setting {
        key: "limits.exec_timeout_ms",
        kind: SettingKind::Int { min: 1, max: 600_000 },
        default: Some(DefaultValue::Int(10_000)),
        default_note: "10000",
        description: "Timeout in milliseconds for git and tern calls",
    },
];

pub fn setting(key: &str) -> Option<&'static Setting> {
    SETTINGS.iter().find(|s| s.key == key)
}

/// Human-readable choices for a kind, used in error messages and the schema.
pub fn choices(kind: SettingKind) -> Option<String> {
    match kind {
        SettingKind::Enum(v) => Some(v.join(", ")),
        SettingKind::Tone => Some(TONES.to_string()),
        _ => None,
    }
}
