//! Printing: flat JSON envelopes, or text (`key: value` lines for objects,
//! fixed columns for lists). A closed pipe is not an error.

use std::io::Write;

use serde_json::{Map, Value};
use trv_contract::TrvError;

use crate::Format;

fn write_out(s: &str) {
    let mut out = std::io::stdout().lock();
    // A broken pipe (`trv ... | head -1`) ends output quietly.
    let _ = out.write_all(s.as_bytes()).and_then(|_| out.flush());
}

pub fn raw(s: &str) {
    write_out(s);
    if !s.ends_with('\n') {
        write_out("\n");
    }
}

pub fn success(payload: Value, format: Format) {
    if payload.is_null() {
        return;
    }
    let mut obj = Map::new();
    obj.insert("ok".into(), Value::Bool(true));
    if let Value::Object(m) = payload {
        for (k, v) in m {
            if k != "ok" {
                obj.insert(k, v);
            }
        }
    }
    match format {
        Format::Json => raw(&serde_json::to_string_pretty(&Value::Object(obj)).unwrap_or_default()),
        Format::Text => raw(&text(&obj)),
    }
}

pub fn error(e: &TrvError, format: Format) {
    let s = match format {
        Format::Json => {
            let mut m = Map::new();
            m.insert("ok".into(), Value::Bool(false));
            m.insert("code".into(), Value::from(e.kind.exit_code().code()));
            m.insert("kind".into(), Value::from(e.kind.as_str()));
            m.insert("error".into(), Value::from(e.message.clone()));
            m.insert("hint".into(), e.hint.clone().map(Value::from).unwrap_or(Value::Null));
            serde_json::to_string_pretty(&Value::Object(m)).unwrap_or_default()
        }
        Format::Text => match &e.hint {
            Some(h) => format!("error: {}\nhint: {h}", e.message),
            None => format!("error: {}", e.message),
        },
    };
    let mut err = std::io::stderr().lock();
    let _ = writeln!(err, "{s}");
}

fn scalar(v: &Value) -> String {
    match v {
        Value::Null => "-".into(),
        Value::String(s) => s.clone(),
        Value::Array(a) if a.iter().all(|x| !x.is_object() && !x.is_array()) => {
            a.iter().map(scalar).collect::<Vec<_>>().join(", ")
        }
        Value::Array(a) => format!("({} items)", a.len()),
        Value::Object(_) => "{...}".into(),
        other => other.to_string(),
    }
}

fn first_line(s: &str, max: usize) -> String {
    let line = s.lines().next().unwrap_or("");
    if line.chars().count() > max {
        format!("{}...", line.chars().take(max).collect::<String>())
    } else {
        line.to_string()
    }
}

fn get<'a>(v: &'a Value, path: &str) -> &'a Value {
    path.split('.').fold(v, |acc, k| acc.get(k).unwrap_or(&Value::Null))
}

/// Columns per list type.
fn row(list: &str, v: &Value) -> Vec<String> {
    match list {
        "reviews" => vec![
            scalar(get(v, "id")),
            scalar(get(v, "state")),
            scalar(get(v, "kind")),
            format!("open {}", scalar(get(v, "counts.open"))),
            format!("waiting {}", scalar(get(v, "counts.waiting"))),
            scalar(get(v, "title")),
            scalar(get(v, "root")),
        ],
        "threads" => {
            let a = get(v, "anchor");
            let place = match scalar(get(a, "kind")).as_str() {
                "review" => "review".to_string(),
                "file" => scalar(get(a, "path")),
                "text" => format!("{}@{}", scalar(get(a, "path")), scalar(get(a, "at"))),
                _ => format!("{}:{}-{}", scalar(get(a, "path")), scalar(get(a, "line_start")), scalar(get(a, "line_end"))),
            };
            let body = v.get("messages").and_then(|m| m.as_array()).and_then(|m| m.first()).map(|m| scalar(get(m, "body"))).unwrap_or_default();
            vec![
                scalar(get(v, "id")),
                scalar(get(v, "status")),
                scalar(get(v, "severity")),
                scalar(get(v, "author")),
                if get(v, "waiting").as_bool() == Some(true) { "waiting".into() } else { "-".into() },
                if get(v, "outdated").as_bool() == Some(true) { "outdated".into() } else { "-".into() },
                place,
                first_line(&body, 60),
            ]
        }
        "drafts" => vec![scalar(get(v, "message.id")), scalar(get(v, "thread")), first_line(&scalar(get(v, "message.body")), 60)],
        "marks" => vec![
            get(v, "sha").as_str().map(|s| s.chars().take(12).collect()).unwrap_or_else(|| "-".into()),
            scalar(get(v, "path")),
            if get(v, "viewed").as_bool() == Some(true) { "viewed".into() } else { "changed".into() },
        ],
        "settings" => vec![scalar(get(v, "key")), scalar(get(v, "value")), scalar(get(v, "source"))],
        "removed" => vec![scalar(get(v, "id")), scalar(get(v, "reason"))],
        _ => vec![scalar(v)],
    }
}

const LISTS: [&str; 6] = ["reviews", "threads", "drafts", "marks", "settings", "removed"];

fn table(list: &str, items: &[Value]) -> String {
    let rows: Vec<Vec<String>> = items.iter().map(|v| row(list, v)).collect();
    let cols = rows.iter().map(Vec::len).max().unwrap_or(0);
    let widths: Vec<usize> = (0..cols)
        .map(|c| rows.iter().filter_map(|r| r.get(c)).map(|s| s.chars().count()).max().unwrap_or(0))
        .collect();
    let mut out = String::new();
    for r in rows {
        let line: Vec<String> = r
            .iter()
            .enumerate()
            .map(|(i, s)| if i + 1 == r.len() { s.clone() } else { format!("{s:<w$}", w = widths[i]) })
            .collect();
        out.push_str(line.join("  ").trim_end());
        out.push('\n');
    }
    out
}

fn text(obj: &Map<String, Value>) -> String {
    let mut out = String::new();
    let mut tables = String::new();
    for (k, v) in obj {
        if k == "ok" {
            continue;
        }
        match v {
            Value::Array(items) if LISTS.contains(&k.as_str()) => {
                if !tables.is_empty() {
                    tables.push('\n');
                }
                tables.push_str(&table(k, items));
            }
            Value::Object(m) if k != "counts" => {
                for (k2, v2) in m {
                    if let Value::Object(m3) = v2 {
                        for (k3, v3) in m3 {
                            out.push_str(&format!("{k}.{k2}.{k3}: {}\n", scalar(v3)));
                        }
                    } else {
                        out.push_str(&format!("{k}.{k2}: {}\n", scalar(v2)));
                    }
                }
            }
            _ => out.push_str(&format!("{k}: {}\n", scalar(v))),
        }
    }
    if !tables.is_empty() {
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(&tables);
    }
    out.trim_end().to_string()
}
