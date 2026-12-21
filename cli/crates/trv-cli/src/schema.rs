//! `trv schema`: generated from the clap tree and the contract crate.

use serde_json::{Map, Value, json};
use trv_contract::*;

fn arg_json(a: &clap::Arg) -> Value {
    let mut m = Map::new();
    let name = match a.get_long() {
        Some(l) => format!("--{l}"),
        None => a.get_value_names().and_then(|v| v.first()).map(|s| s.to_string()).unwrap_or_else(|| a.get_id().to_string().to_uppercase()),
    };
    m.insert("name".into(), Value::from(name));
    m.insert("positional".into(), Value::from(a.is_positional()));
    m.insert("required".into(), Value::from(a.is_required_set()));
    let takes_value = a.get_action().takes_values();
    m.insert("takes_value".into(), Value::from(takes_value));
    if matches!(a.get_action(), clap::ArgAction::Append) || a.get_num_args().is_some_and(|n| n.max_values() > 1) {
        m.insert("repeatable".into(), Value::from(true));
    }
    let values: Vec<Value> = a.get_possible_values().iter().map(|p| Value::from(p.get_name())).collect();
    if !values.is_empty() {
        m.insert("values".into(), Value::Array(values));
    }
    if let Some(env) = a.get_env() {
        m.insert("env".into(), Value::from(env.to_string_lossy().into_owned()));
    }
    if let Some(h) = a.get_help() {
        m.insert("help".into(), Value::from(h.to_string()));
    }
    Value::Object(m)
}

fn command_args(c: &clap::Command) -> Vec<Value> {
    c.get_arguments()
        .filter(|a| !a.is_global_set() && a.get_id() != "help" && a.get_id() != "version")
        .map(arg_json)
        .collect()
}

pub fn build() -> Value {
    let root = crate::command();
    let mut commands = Map::new();
    let mut details = Map::new();
    let mut aliases = Map::new();
    let payload_of = |path: &str| COMMAND_PAYLOADS.iter().find(|(c, _)| *c == path).map(|(_, p)| Value::from(*p)).unwrap_or(Value::Null);
    for noun in root.get_subcommands() {
        let n = noun.get_name().to_string();
        for a in noun.get_all_aliases() {
            aliases.insert(a.to_string(), Value::from(n.clone()));
        }
        let verbs: Vec<&clap::Command> = noun.get_subcommands().collect();
        commands.insert(n.clone(), Value::Array(verbs.iter().map(|v| Value::from(v.get_name())).collect()));
        if verbs.is_empty() {
            details.insert(
                n.clone(),
                json!({ "about": noun.get_about().map(|s| s.to_string()), "args": command_args(noun), "payload": payload_of(&n) }),
            );
        }
        for v in verbs {
            let path = format!("{n} {}", v.get_name());
            let valiases: Vec<&str> = v.get_visible_aliases().collect();
            details.insert(
                path.clone(),
                json!({
                    "about": v.get_about().map(|s| s.to_string()),
                    "aliases": valiases,
                    "args": command_args(v),
                    "payload": payload_of(&path),
                }),
            );
        }
    }
    let global_flags: Vec<Value> = root.get_arguments().filter(|a| a.is_global_set()).map(arg_json).collect();
    let mut payloads = Map::new();
    for (name, schema) in payload_schemas() {
        payloads.insert(name.to_string(), schema);
    }
    let enums: Map<String, Value> = enum_catalog()
        .into_iter()
        .map(|(k, v)| (k.to_string(), Value::Array(v.into_iter().map(Value::from).collect())))
        .collect();
    let settings: Vec<Value> = SETTINGS
        .iter()
        .map(|s| {
            let (min, max) = match s.kind {
                SettingKind::Int { min, max } => (Some(min), Some(max)),
                _ => (None, None),
            };
            json!({
                "key": s.key,
                "kind": s.kind.name(),
                "default": s.default_note,
                "choices": choices(s.kind),
                "min": min,
                "max": max,
                "env": s.env(),
                "description": s.description,
            })
        })
        .collect();
    let exit_codes: Map<String, Value> =
        ExitCode::ALL.iter().map(|c| (c.code().to_string(), Value::from(c.kind()))).collect();
    json!({
        "ok": true,
        "cli": "trv",
        "version": env!("CARGO_PKG_VERSION"),
        "contract_version": CONTRACT_VERSION,
        "commands": commands,
        "aliases": aliases,
        "details": details,
        "global_flags": global_flags,
        "payloads": payloads,
        "enums": enums,
        "settings": settings,
        "paths": { "config": "TRV_CONFIG", "data": "TRV_DATA" },
        "watch_events": WatchLine::KINDS,
        "watch_stdin": ["watch rv_N [--since N]", "unwatch rv_N"],
        "exit_codes": exit_codes,
    })
}
