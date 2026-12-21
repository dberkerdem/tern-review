//! Where `DATA` lives, and the settings file: load, check against the
//! catalog, precedence (flag, env, file, default), and in-place edits.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::Value;
use toml_edit::{DocumentMut, Item};
use trv_contract::{
    DefaultValue, Result, SETTINGS, Setting, SettingKind, SettingValue, Severity, Tone, TrvError,
    ValueSource, choices, setting,
};

/// Reads one environment variable; injected so tests need not touch the process env.
pub type EnvFn<'a> = &'a dyn Fn(&str) -> Option<String>;

pub fn process_env(name: &str) -> Option<String> {
    std::env::var(name).ok()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DataDir {
    pub path: PathBuf,
    /// `flag`, `env TRV_DATA`, `env TERN_PLUGIN_DATA`, `env TERN_CONFIG_DIR`, or `default`.
    pub source: String,
}

const PLUGIN_ID: &str = "tern-review";

fn non_empty(name: &str, value: String) -> Result<PathBuf> {
    if value.is_empty() {
        return Err(TrvError::invalid(format!("{name} is set but empty")).hint(format!("Unset {name} to use the default.")));
    }
    Ok(PathBuf::from(value))
}

/// `--data` / `TRV_DATA`, then `TERN_PLUGIN_DATA`, then
/// `$TERN_CONFIG_DIR/plugin-data/tern-review`, then the OS state folder.
pub fn resolve_data(flag: Option<&Path>, env: EnvFn) -> Result<DataDir> {
    if let Some(p) = flag {
        if p.as_os_str().is_empty() {
            return Err(TrvError::invalid("--data is empty"));
        }
        return Ok(DataDir { path: p.to_path_buf(), source: "flag".into() });
    }
    if let Some(v) = env("TRV_DATA") {
        return Ok(DataDir { path: non_empty("TRV_DATA", v)?, source: "env TRV_DATA".into() });
    }
    if let Some(v) = env("TERN_PLUGIN_DATA") {
        return Ok(DataDir { path: non_empty("TERN_PLUGIN_DATA", v)?, source: "env TERN_PLUGIN_DATA".into() });
    }
    if let Some(v) = env("TERN_CONFIG_DIR") {
        let base = non_empty("TERN_CONFIG_DIR", v)?;
        return Ok(DataDir { path: base.join("plugin-data").join(PLUGIN_ID), source: "env TERN_CONFIG_DIR".into() });
    }
    let state = tern_state_dir(env)?;
    Ok(DataDir { path: state.join("plugin-data").join(PLUGIN_ID), source: "default".into() })
}

/// Tern's own state folder (same rules as Tern's `state_dir`).
fn tern_state_dir(env: EnvFn) -> Result<PathBuf> {
    let home = || {
        env("HOME")
            .or_else(|| env("USERPROFILE"))
            .filter(|h| !h.is_empty())
            .map(PathBuf::from)
            .ok_or_else(|| TrvError::internal("cannot find the home folder").hint("Pass --data DIR or set TRV_DATA."))
    };
    if cfg!(target_os = "macos") {
        Ok(home()?.join("Library").join("Application Support").join("Tern"))
    } else if cfg!(windows) {
        match env("LOCALAPPDATA").filter(|v| !v.is_empty()) {
            Some(v) => Ok(PathBuf::from(v).join("Tern")),
            None => Ok(home()?.join("AppData").join("Local").join("Tern")),
        }
    } else {
        match env("XDG_STATE_HOME").filter(|v| !v.is_empty()) {
            Some(v) => Ok(PathBuf::from(v).join("tern")),
            None => Ok(home()?.join(".local").join("state").join("tern")),
        }
    }
}

/// Effective settings with the source of each value.
#[derive(Debug, Clone)]
pub struct Config {
    pub data: DataDir,
    pub file: PathBuf,
    pub file_source: ValueSource,
    pub file_exists: bool,
    values: BTreeMap<&'static str, (Value, ValueSource)>,
}

impl Config {
    /// `flags` are command-line overrides as `(key, raw value)`.
    pub fn load(data: DataDir, config_flag: Option<&Path>, env: EnvFn, flags: &[(&str, String)]) -> Result<Config> {
        let (file, file_source) = match config_flag {
            Some(p) if p.as_os_str().is_empty() => return Err(TrvError::invalid("--config is empty")),
            Some(p) => (p.to_path_buf(), ValueSource::Flag),
            None => match env("TRV_CONFIG") {
                Some(v) => (non_empty("TRV_CONFIG", v)?, ValueSource::Env),
                None => (data.path.join("config.toml"), ValueSource::Default),
            },
        };
        let file_values = match std::fs::read_to_string(&file) {
            Ok(text) => check_file(&file, &text)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => BTreeMap::new(),
            Err(e) => return Err(TrvError::internal(format!("cannot read {}: {e}", file.display()))),
        };
        let file_exists = file.exists();

        let mut values = BTreeMap::new();
        for s in SETTINGS {
            let v = if let Some((_, raw)) = flags.iter().find(|(k, _)| *k == s.key) {
                Some((parse_raw(s, raw).map_err(|e| prefix(e, &format!("flag for {}", s.key)))?, ValueSource::Flag))
            } else if let Some(raw) = env(&s.env()) {
                Some((parse_raw(s, &raw).map_err(|e| prefix(e, &s.env()))?, ValueSource::Env))
            } else {
                file_values.get(s.key).map(|v| (v.clone(), ValueSource::File))
            };
            let v = v.unwrap_or_else(|| (default_value(s), ValueSource::Default));
            values.insert(s.key, v);
        }
        Ok(Config { data, file, file_source, file_exists, values })
    }

    pub fn get(&self, key: &str) -> Result<(&Value, ValueSource)> {
        self.values
            .get(key)
            .map(|(v, s)| (v, *s))
            .ok_or_else(|| TrvError::not_found(format!("unknown setting '{key}'")).hint("Run `trv config list` to see every key."))
    }

    fn val(&self, key: &str) -> &Value {
        &self.values[key].0
    }

    pub fn list(&self) -> Vec<SettingValue> {
        SETTINGS
            .iter()
            .map(|s| {
                let (v, src) = &self.values[s.key];
                SettingValue {
                    key: s.key.into(),
                    value: v.clone(),
                    source: *src,
                    env: s.env(),
                    description: s.description.into(),
                }
            })
            .collect()
    }

    /// `store.path`, relative paths resolved against `DATA`.
    pub fn store_path(&self) -> PathBuf {
        match self.val("store.path").as_str() {
            Some(p) => {
                let p = PathBuf::from(p);
                if p.is_absolute() { p } else { self.data.path.join(p) }
            }
            None => self.data.path.join("reviews.db"),
        }
    }

    pub fn keep_days(&self) -> u32 {
        self.val("store.keep_days").as_u64().unwrap_or(30) as u32
    }
    pub fn outside_git(&self) -> bool {
        self.val("docs.outside_git").as_bool().unwrap_or(false)
    }
    pub fn severity(&self) -> Severity {
        self.val("review.severity").as_str().and_then(|s| s.parse().ok()).unwrap_or(Severity::Question)
    }
    pub fn default_base(&self) -> Option<String> {
        self.val("review.default_base").as_str().filter(|s| !s.is_empty()).map(str::to_string)
    }
    pub fn busy_ms(&self) -> u64 {
        self.val("limits.busy_ms").as_u64().unwrap_or(5000)
    }
    pub fn exec_timeout_ms(&self) -> u64 {
        self.val("limits.exec_timeout_ms").as_u64().unwrap_or(10_000)
    }
}

fn prefix(mut e: TrvError, what: &str) -> TrvError {
    e.message = format!("{what}: {}", e.message);
    e
}

fn default_value(s: &Setting) -> Value {
    match s.default {
        Some(DefaultValue::Int(i)) => Value::from(i),
        Some(DefaultValue::Bool(b)) => Value::from(b),
        Some(DefaultValue::Str(v)) => Value::from(v),
        None => Value::Null,
    }
}

/// Parses a raw string (env var, `config set`, flag) for a setting.
pub fn parse_raw(s: &Setting, raw: &str) -> Result<Value> {
    match s.kind {
        SettingKind::Bool => match raw {
            "true" => Ok(Value::Bool(true)),
            "false" => Ok(Value::Bool(false)),
            _ => Err(TrvError::invalid(format!("{} expects true or false, got '{raw}'", s.key))),
        },
        SettingKind::Int { .. } => {
            let i: i64 = raw
                .trim()
                .parse()
                .map_err(|_| TrvError::invalid(format!("{} expects an integer, got '{raw}'", s.key)))?;
            check_int(s, i)
        }
        _ => check_str(s, raw),
    }
}

fn check_int(s: &Setting, i: i64) -> Result<Value> {
    let SettingKind::Int { min, max } = s.kind else {
        return Err(TrvError::invalid(format!("{} does not take an integer", s.key)));
    };
    if i < min || i > max {
        return Err(TrvError::invalid(format!("{} must be between {min} and {max}, got {i}", s.key)));
    }
    Ok(Value::from(i))
}

fn check_str(s: &Setting, v: &str) -> Result<Value> {
    match s.kind {
        SettingKind::Path if v.is_empty() => Err(TrvError::invalid(format!("{} is an empty path", s.key))
            .hint(format!("Run `trv config reset {}` to use the default.", s.key))),
        SettingKind::Path | SettingKind::String => Ok(Value::from(v)),
        SettingKind::Enum(opts) if opts.contains(&v) => Ok(Value::from(v)),
        SettingKind::Tone if v.parse::<Tone>().is_ok() => Ok(Value::from(v)),
        SettingKind::Enum(_) | SettingKind::Tone => Err(TrvError::invalid(format!(
            "{} must be one of: {}; got '{v}'",
            s.key,
            choices(s.kind).unwrap_or_default()
        ))),
        SettingKind::Bool | SettingKind::Int { .. } => {
            Err(TrvError::invalid(format!("{} expects a {}, got a string", s.key, s.kind.name())))
        }
    }
}

fn line_of(text: &str, offset: usize) -> usize {
    text[..offset.min(text.len())].bytes().filter(|b| *b == b'\n').count() + 1
}

/// Checks a config file against the catalog; errors name the file and line.
pub fn check_file(file: &Path, text: &str) -> Result<BTreeMap<&'static str, Value>> {
    let at = |offset: Option<usize>| match offset {
        Some(o) => format!("{}:{}", file.display(), line_of(text, o)),
        None => file.display().to_string(),
    };
    let doc = toml_edit::Document::parse(text.to_string()).map_err(|e| {
        TrvError::invalid(format!("{}: {}", at(e.span().map(|r| r.start)), e.message().trim()))
    })?;
    let mut out = BTreeMap::new();
    for (section, item) in doc.as_table().iter() {
        let section_span = doc.as_table().key(section).and_then(|k| k.span()).map(|r| r.start);
        let Some(table) = item.as_table_like() else {
            return Err(TrvError::invalid(format!("{}: '{section}' must be a table like [{section}]", at(section_span))));
        };
        for (key, value) in table.iter() {
            let full = format!("{section}.{key}");
            let span = table.key(key).and_then(|k| k.span()).map(|r| r.start).or(section_span);
            let Some(s) = setting(&full) else {
                return Err(TrvError::invalid(format!("{}: unknown setting '{full}'", at(span)))
                    .hint("Run `trv config list` to see every key."));
            };
            let v = toml_value(s, value).map_err(|e| prefix(e, &at(span)))?;
            out.insert(s.key, v);
        }
    }
    Ok(out)
}

fn toml_value(s: &Setting, item: &Item) -> Result<Value> {
    let v = item.as_value().ok_or_else(|| TrvError::invalid(format!("{} must be a {}", s.key, s.kind.name())))?;
    match (s.kind, v) {
        (SettingKind::Bool, toml_edit::Value::Boolean(b)) => Ok(Value::Bool(*b.value())),
        (SettingKind::Int { .. }, toml_edit::Value::Integer(i)) => check_int(s, *i.value()),
        (SettingKind::Path | SettingKind::String | SettingKind::Enum(_) | SettingKind::Tone, toml_edit::Value::String(t)) => {
            check_str(s, t.value())
        }
        _ => Err(TrvError::invalid(format!("{} must be a {}", s.key, s.kind.name()))),
    }
}

fn known(key: &str) -> Result<&'static Setting> {
    setting(key).ok_or_else(|| TrvError::not_found(format!("unknown setting '{key}'")).hint("Run `trv config list` to see every key."))
}

fn read_doc(file: &Path) -> Result<DocumentMut> {
    match std::fs::read_to_string(file) {
        Ok(text) => {
            check_file(file, &text)?;
            text.parse::<DocumentMut>().map_err(|e| TrvError::invalid(format!("{}: {e}", file.display())))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(DocumentMut::new()),
        Err(e) => Err(TrvError::internal(format!("cannot read {}: {e}", file.display()))),
    }
}

fn write_doc(file: &Path, doc: &DocumentMut) -> Result<()> {
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir).map_err(|e| TrvError::internal(format!("cannot create {}: {e}", dir.display())))?;
    }
    let tmp = file.with_extension("toml.tmp");
    std::fs::write(&tmp, doc.to_string()).map_err(|e| TrvError::internal(format!("cannot write {}: {e}", tmp.display())))?;
    std::fs::rename(&tmp, file).map_err(|e| TrvError::internal(format!("cannot write {}: {e}", file.display())))
}

/// Validates a key without touching any file (unknown key: exit 4).
pub fn validate_key(key: &str) -> Result<()> {
    known(key).map(|_| ())
}

/// `trv config set`: writes one key, keeping comments and order.
pub fn set_key(file: &Path, key: &str, raw: &str) -> Result<Value> {
    let s = known(key)?;
    let value = parse_raw(s, raw)?;
    let mut doc = read_doc(file)?;
    let (section, name) = s.key.split_once('.').unwrap_or(("", s.key));
    if doc.get(section).is_none() {
        doc[section] = toml_edit::table();
    }
    let item = match &value {
        Value::Bool(b) => toml_edit::value(*b),
        Value::Number(n) => toml_edit::value(n.as_i64().unwrap_or_default()),
        Value::String(t) => toml_edit::value(t.as_str()),
        _ => return Err(TrvError::internal("unexpected setting value")),
    };
    doc[section][name] = item;
    write_doc(file, &doc)?;
    Ok(value)
}

/// `trv config reset`: removes one key from the file.
pub fn reset_key(file: &Path, key: &str) -> Result<()> {
    let s = known(key)?;
    if !file.exists() {
        return Ok(());
    }
    let mut doc = read_doc(file)?;
    let (section, name) = s.key.split_once('.').unwrap_or(("", s.key));
    if let Some(t) = doc.get_mut(section).and_then(Item::as_table_like_mut) {
        t.remove(name);
    }
    write_doc(file, &doc)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn env_of(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let m: HashMap<String, String> = pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        move |k| m.get(k).cloned()
    }

    #[test]
    fn data_dir_order() {
        let e = env_of(&[("TRV_DATA", "/a"), ("TERN_PLUGIN_DATA", "/b"), ("TERN_CONFIG_DIR", "/c"), ("HOME", "/h")]);
        assert_eq!(resolve_data(Some(Path::new("/f")), &e).unwrap().path, PathBuf::from("/f"));
        assert_eq!(resolve_data(None, &e).unwrap().path, PathBuf::from("/a"));
        let e = env_of(&[("TERN_PLUGIN_DATA", "/b"), ("TERN_CONFIG_DIR", "/c"), ("HOME", "/h")]);
        assert_eq!(resolve_data(None, &e).unwrap().path, PathBuf::from("/b"));
        let e = env_of(&[("TERN_CONFIG_DIR", "/c"), ("HOME", "/h")]);
        assert_eq!(resolve_data(None, &e).unwrap().path, PathBuf::from("/c/plugin-data/tern-review"));
        let e = env_of(&[("HOME", "/h"), ("XDG_STATE_HOME", "/x"), ("LOCALAPPDATA", "/l")]);
        let d = resolve_data(None, &e).unwrap();
        assert_eq!(d.source, "default");
        let expect = if cfg!(target_os = "macos") {
            "/h/Library/Application Support/Tern/plugin-data/tern-review"
        } else if cfg!(windows) {
            "/l/Tern/plugin-data/tern-review"
        } else {
            "/x/tern/plugin-data/tern-review"
        };
        assert_eq!(d.path, PathBuf::from(expect));
    }

    #[test]
    fn empty_env_path_is_invalid() {
        let e = env_of(&[("TRV_DATA", "")]);
        assert_eq!(resolve_data(None, &e).unwrap_err().kind, trv_contract::ErrorKind::Invalid);
        let dir = tempfile_dir();
        let data = DataDir { path: dir.clone(), source: "flag".into() };
        let e = env_of(&[("TRV_STORE_PATH", "")]);
        assert_eq!(Config::load(data, None, &e, &[]).unwrap_err().kind, trv_contract::ErrorKind::Invalid);
    }

    fn tempfile_dir() -> PathBuf {
        let d = std::env::temp_dir().join(format!("trv-config-test-{}-{:?}", std::process::id(), std::thread::current().id()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn precedence_flag_env_file_default() {
        let dir = tempfile_dir();
        std::fs::write(dir.join("config.toml"), "[store]\nkeep_days = 7\n[limits]\nbusy_ms = 100\nexec_timeout_ms = 50\n").unwrap();
        let data = DataDir { path: dir.clone(), source: "flag".into() };
        let e = env_of(&[("TRV_LIMITS_BUSY_MS", "200"), ("TRV_LIMITS_EXEC_TIMEOUT_MS", "300")]);
        let c = Config::load(data, None, &e, &[("limits.exec_timeout_ms", "400".into())]).unwrap();
        assert_eq!(c.get("limits.exec_timeout_ms").unwrap(), (&Value::from(400), ValueSource::Flag));
        assert_eq!(c.get("limits.busy_ms").unwrap(), (&Value::from(200), ValueSource::Env));
        assert_eq!(c.get("store.keep_days").unwrap(), (&Value::from(7), ValueSource::File));
        assert_eq!(c.get("docs.outside_git").unwrap(), (&Value::from(false), ValueSource::Default));
        assert_eq!(c.store_path(), dir.join("reviews.db"));
    }

    #[test]
    fn file_errors_name_file_and_line() {
        let f = Path::new("/x/config.toml");
        let e = check_file(f, "[store]\nkeep_days = 7\n\n[docs]\nnope = 1\n").unwrap_err();
        assert_eq!(e.kind, trv_contract::ErrorKind::Invalid);
        assert!(e.message.starts_with("/x/config.toml:5:"), "{}", e.message);
        let e = check_file(f, "[store]\nkeep_days = \"x\"\n").unwrap_err();
        assert!(e.message.starts_with("/x/config.toml:2:"), "{}", e.message);
        let e = check_file(f, "[colors]\nnit = \"pink\"\n").unwrap_err();
        assert!(e.message.contains("accent"), "{}", e.message);
        let e = check_file(f, "[store]\npath = \"\"\n").unwrap_err();
        assert!(e.message.contains("empty path"), "{}", e.message);
        let e = check_file(f, "[store]\nkeep_days = 0\n").unwrap_err();
        assert!(e.message.contains("between 1 and 3650"), "{}", e.message);
        let e = check_file(f, "[store\n").unwrap_err();
        assert!(e.message.starts_with("/x/config.toml:1:"), "{}", e.message);
    }

    #[test]
    fn set_keeps_comments_and_reset_removes() {
        let dir = tempfile_dir().join("edit");
        std::fs::create_dir_all(&dir).unwrap();
        let f = dir.join("config.toml");
        std::fs::write(&f, "# mine\n[docs]\n# keep me\noutside_git = false\n").unwrap();
        set_key(&f, "docs.outside_git", "true").unwrap();
        set_key(&f, "colors.nit", "muted").unwrap();
        let t = std::fs::read_to_string(&f).unwrap();
        assert!(t.contains("# mine") && t.contains("# keep me") && t.contains("outside_git = true"), "{t}");
        assert!(t.contains("[colors]\nnit = \"muted\""), "{t}");
        reset_key(&f, "docs.outside_git").unwrap();
        assert!(!std::fs::read_to_string(&f).unwrap().contains("outside_git"));
        assert_eq!(set_key(&f, "docs.nope", "1").unwrap_err().kind, trv_contract::ErrorKind::NotFound);
        assert_eq!(set_key(&f, "store.keep_days", "x").unwrap_err().kind, trv_contract::ErrorKind::Invalid);
    }
}
