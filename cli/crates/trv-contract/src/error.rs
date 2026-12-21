use std::fmt;

/// Process exit codes. The only place that knows the numbers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExitCode {
    Ok,
    Error,
    Invalid,
    Busy,
    NotFound,
    Conflict,
    Denied,
}

impl ExitCode {
    pub const ALL: [ExitCode; 7] = [
        ExitCode::Ok,
        ExitCode::Error,
        ExitCode::Invalid,
        ExitCode::Busy,
        ExitCode::NotFound,
        ExitCode::Conflict,
        ExitCode::Denied,
    ];

    pub fn code(self) -> i32 {
        match self {
            ExitCode::Ok => 0,
            ExitCode::Error => 1,
            ExitCode::Invalid => 2,
            ExitCode::Busy => 3,
            ExitCode::NotFound => 4,
            ExitCode::Conflict => 5,
            ExitCode::Denied => 77,
        }
    }

    pub fn kind(self) -> &'static str {
        match self {
            ExitCode::Ok => "ok",
            ExitCode::Error => "error",
            ExitCode::Invalid => "invalid",
            ExitCode::Busy => "busy",
            ExitCode::NotFound => "not_found",
            ExitCode::Conflict => "conflict",
            ExitCode::Denied => "denied",
        }
    }
}

/// What went wrong; each kind has exactly one exit code.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    Error,
    Invalid,
    Busy,
    NotFound,
    Conflict,
    Denied,
}

impl ErrorKind {
    pub fn exit_code(self) -> ExitCode {
        match self {
            ErrorKind::Error => ExitCode::Error,
            ErrorKind::Invalid => ExitCode::Invalid,
            ErrorKind::Busy => ExitCode::Busy,
            ErrorKind::NotFound => ExitCode::NotFound,
            ErrorKind::Conflict => ExitCode::Conflict,
            ErrorKind::Denied => ExitCode::Denied,
        }
    }

    pub fn as_str(self) -> &'static str {
        self.exit_code().kind()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrvError {
    pub kind: ErrorKind,
    pub message: String,
    /// The obvious next step; names a real `trv ...` command when it is one.
    pub hint: Option<String>,
}

pub type Result<T, E = TrvError> = std::result::Result<T, E>;

impl TrvError {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        TrvError { kind, message: message.into(), hint: None }
    }
    pub fn internal(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Error, message)
    }
    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Invalid, message)
    }
    pub fn busy(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Busy, message)
    }
    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::NotFound, message)
    }
    pub fn conflict(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Conflict, message)
    }
    pub fn denied(message: impl Into<String>) -> Self {
        Self::new(ErrorKind::Denied, message)
    }
    pub fn hint(mut self, hint: impl Into<String>) -> Self {
        self.hint = Some(hint.into());
        self
    }
}

impl fmt::Display for TrvError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for TrvError {}
