//! The public contract: output formats, exit codes, schema, hints and doc examples.

#[path = "../common/mod.rs"]
mod common;

use std::collections::BTreeMap;
use std::process::Stdio;

use common::*;
use serde_json::Value;

#[test]
fn unknown_command_exits_2_with_json_error() {
    let env = Env::new();
    let e = env.trv(&["nosuch"]).fails(2);
    assert_eq!(e["kind"], "invalid");
    assert_eq!(e["ok"], false);
}

#[test]
fn piped_output_is_json_and_text_flag_gives_text() {
    let env = Env::new();
    let j = env.trv(&["config", "get", "store.keep_days"]).ok();
    assert_eq!(j["value"], 30);
    let t = env.trv(&["--text", "config", "get", "store.keep_days"]);
    assert_eq!(t.code, 0);
    assert!(t.stdout.contains("value: 30"), "{}", t.stdout);
    let e = env.trv(&["--text", "config", "get", "nope.key"]);
    assert_eq!(e.code, 4);
    assert!(e.stderr.starts_with("error: ") && e.stderr.contains("\nhint: "), "{}", e.stderr);
}

#[test]
fn broken_pipe_exits_cleanly() {
    let env = Env::new();
    let mut c = env.cmd(&env.cwd);
    let mut child = c.args(["schema"]).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    drop(child.stdout.take());
    let st = child.wait().unwrap();
    assert_eq!(st.code(), Some(0));
}

#[test]
fn schema_lists_commands_codes_and_settings() {
    let env = Env::new();
    let s = env.trv(&["schema"]).ok();
    assert_eq!(s["cli"], "trv");
    let codes: BTreeMap<String, Value> = serde_json::from_value(s["exit_codes"].clone()).unwrap();
    assert_eq!(codes.keys().cloned().collect::<Vec<_>>(), ["0", "1", "2", "3", "4", "5", "77"]);
    assert_eq!(s["aliases"]["r"], "review");
    assert!(s["commands"]["thread"].as_array().unwrap().contains(&Value::from("reply")));
    for (command, flag, takes_value) in [
        ("review show", "--full-file", false),
        ("review show", "--file", true),
        ("thread add", "--full-file", false),
    ] {
        let args = s["details"][command]["args"].as_array().unwrap();
        let arg = args.iter().find(|a| a["name"] == flag).unwrap();
        assert_eq!(arg["takes_value"], takes_value);
        assert_eq!(arg["required"], false);
    }
    let keys: Vec<&str> = s["settings"].as_array().unwrap().iter().map(|x| x["key"].as_str().unwrap()).collect();
    assert!(keys.contains(&"colors.resolved") && keys.contains(&"limits.exec_timeout_ms"));
    assert_eq!(s["watch_events"].as_array().unwrap().len(), 6);
}

const VERBS: &[&str] = &[
    "list", "show", "create", "add", "set", "unset", "get", "rm", "edit", "reply", "send", "resolve", "reopen", "open",
    "close", "pin", "refresh", "print", "reset", "severity", "seen", "path", "apply",
];
const NOUNS: &[&str] = &["review", "thread", "draft", "round", "viewed", "config", "prune", "path", "skill", "schema", "watch"];

#[cfg(unix)]
#[test]
fn path_resolves_symlinks_and_keeps_missing_paths() {
    let env = Env::new();
    let real = env.root().join("real");
    std::fs::create_dir_all(&real).unwrap();
    let link = env.root().join("link");
    std::os::unix::fs::symlink(&real, &link).unwrap();
    let missing = env.root().join("missing");
    let out = env.trv(&["path", link.to_str().unwrap(), missing.to_str().unwrap()]).ok();
    assert_eq!(out["paths"][0], real.to_string_lossy().as_ref());
    assert_eq!(out["paths"][1], missing.to_string_lossy().as_ref());
}

#[test]
fn grammar_is_noun_verb_from_the_fixed_lists() {
    let root = trv_cli::command();
    for noun in root.get_subcommands() {
        assert!(NOUNS.contains(&noun.get_name()), "noun {} is not in the list", noun.get_name());
        for verb in noun.get_subcommands() {
            assert!(VERBS.contains(&verb.get_name()), "verb {} {} is not in the verb list", noun.get_name(), verb.get_name());
        }
    }
}

/// Parses `trv ...` text with the clap tree (help requests count as valid).
fn parses(line: &str) -> Result<(), String> {
    let words = shell_words(line);
    match trv_cli::command().try_get_matches_from(&words) {
        Ok(_) => Ok(()),
        Err(e) if matches!(e.kind(), clap::error::ErrorKind::DisplayHelp | clap::error::ErrorKind::DisplayVersion) => Ok(()),
        Err(e) => Err(format!("{line}\n{}", e.render())),
    }
}

/// Minimal shell word splitting for doc examples (quotes, backslash-newline).
fn shell_words(line: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut started = false;
    for ch in line.chars() {
        match (quote, ch) {
            (Some(q), c) if c == q => quote = None,
            (Some(_), c) => cur.push(c),
            (None, '"' | '\'') => {
                quote = Some(ch);
                started = true;
            }
            (None, '#') if !started && cur.is_empty() => break,
            (None, c) if c.is_whitespace() => {
                if started {
                    words.push(std::mem::take(&mut cur));
                    started = false;
                }
            }
            (None, c) => {
                cur.push(c);
                started = true;
            }
        }
    }
    if started {
        words.push(cur);
    }
    words
}

/// Command path (`noun verb`) of an inline mention exists in the clap tree.
fn path_exists(line: &str) -> Result<(), String> {
    let words: Vec<String> = shell_words(line).into_iter().skip(1).filter(|w| !w.starts_with('-') && !w.starts_with('[')).collect();
    let root = trv_cli::command();
    let Some(noun) = words.first().and_then(|n| root.find_subcommand(n)) else {
        return Err(format!("{line}: unknown noun"));
    };
    if noun.get_subcommands().next().is_none() {
        return Ok(());
    }
    match words.get(1) {
        Some(v) if noun.find_subcommand(v).is_some() => Ok(()),
        None => Ok(()),
        Some(v) => Err(format!("{line}: unknown verb '{v}'")),
    }
}

/// Backticked spans of a text that start with `trv `.
fn inline_commands(text: &str) -> Vec<String> {
    text.split('`').enumerate().filter(|(i, p)| i % 2 == 1 && p.starts_with("trv ")).map(|(_, p)| p.to_string()).collect()
}

/// `trv ...` command lines in code blocks, and inline `trv ...` spans outside them.
fn examples(text: &str) -> (Vec<String>, Vec<String>) {
    let mut inline = Vec::new();
    let mut out = Vec::new();
    let mut in_code = false;
    let mut pending = String::new();
    for line in text.lines() {
        if line.trim_start().starts_with("```") {
            in_code = !in_code;
            continue;
        }
        if in_code {
            let l = line.trim();
            if !pending.is_empty() {
                pending.push(' ');
                pending.push_str(l.trim_end_matches('\\'));
                if !l.ends_with('\\') {
                    out.push(std::mem::take(&mut pending));
                }
                continue;
            }
            if let Some(rest) = l.strip_prefix("trv ") {
                let full = format!("trv {}", rest.trim_end_matches('\\'));
                if l.ends_with('\\') {
                    pending = full;
                } else {
                    out.push(full);
                }
            }
            continue;
        }
        inline.extend(inline_commands(line));
    }
    (out, inline)
}

/// Placeholder words used in docs prose (`trv <noun> <verb>`, `RV`, `...`).
fn is_template(ex: &str) -> bool {
    ex.contains('<') || ex.contains("...") || ex.contains('…') || ex.split_whitespace().any(|w| w == "RV" || w == "CMD" || w == "cN" || w == "mN")
}

#[test]
fn doc_and_skill_examples_are_real_commands() {
    let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../..");
    let mut failures = Vec::new();
    let mut count = 0;
    for f in ["README.md", "CLI.md", "ARCHITECTURE.md", "skill/SKILL.md"] {
        let text = std::fs::read_to_string(format!("{root}/{f}")).unwrap();
        let (blocks, inline) = examples(&text);
        for ex in blocks {
            // Only the trv part of a shell line: stop at a redirect, pipe or chain.
            let ex = ex.split(' ').take_while(|w| !matches!(*w, ">" | ">>" | "|" | "&&" | ";")).collect::<Vec<_>>().join(" ");
            let ex = ex.replace("RV", "rv_1").replace(" cN", " c1").replace(" mN", " m1").replace("CMD", "x");
            if is_template(&ex) {
                continue;
            }
            count += 1;
            if let Err(e) = parses(&ex) {
                failures.push(format!("{f}: {e}"));
            }
        }
        for ex in inline {
            if ex.contains('<') || ex.contains("...") {
                continue;
            }
            count += 1;
            if let Err(e) = path_exists(&ex) {
                failures.push(format!("{f}: {e}"));
            }
        }
    }
    assert!(count > 20, "found only {count} examples");
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn skill_names_no_flags() {
    let skill = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../skill/SKILL.md")).unwrap();
    let body = skill.splitn(3, "---").nth(2).unwrap();
    for (i, _) in body.match_indices("--") {
        let next = body[i + 2..].chars().next().unwrap_or(' ');
        assert!(!next.is_ascii_lowercase(), "SKILL.md names a flag near: {}", &body[i..(i + 20).min(body.len())]);
    }
    assert!(skill.starts_with("---\nname: tern-review\ndescription: "));
}

/// Runs a scenario touching every command and checks each success payload
/// against its schema, and that every error hint names a real command.
#[test]
fn payloads_match_schema_and_hints_are_real() {
    let env = Env::new();
    let schema = env.trv(&["schema"]).ok();
    let repo = env.repo("r");
    std::fs::write(repo.join("a.md"), "# A\n\nfoo bar\n").unwrap();
    env.commit(&repo, "src/x.rs", "fn a() {}\n", "add x");

    let mut checked = 0;
    let mut check = |path: &str, out: Out| {
        if out.code == 0 {
            let name = schema["details"][path]["payload"].as_str().unwrap_or_else(|| panic!("no payload for {path}"));
            let s = &schema["payloads"][name];
            let v = jsonschema::validator_for(s).unwrap();
            let doc = out.json();
            let errs: Vec<String> = v.iter_errors(&doc).map(|e| format!("{e} at {}", e.instance_path())).collect();
            assert!(errs.is_empty(), "{path} does not match {name}: {errs:?}\n{doc:#}");
            checked += 1;
        } else {
            let err = out.err();
            eprintln!("{path}: exit {} {}", out.code, err["error"]);
            for key in ["ok", "code", "kind", "error"] {
                assert!(err.get(key).is_some(), "{path}: error lacks {key}: {err}");
            }
            for cmd in inline_commands(err["hint"].as_str().unwrap_or_default()) {
                let cmd = placeholders(&cmd);
                parses(&cmd).unwrap_or_else(|e| panic!("{path}: hint is not a real command: {e}"));
            }
        }
    };
    let r = |a: &[&str]| env.trv_at(&repo, a);
    check("config path", r(&["config", "path"]));
    check("config list", r(&["config", "list"]));
    check("config get", r(&["config", "get", "docs.outside_git"]));
    check("config set", r(&["config", "set", "review.severity", "nit"]));
    check("config reset", r(&["config", "reset", "review.severity"]));
    check("config get", r(&["config", "get", "nope.x"]));
    check("review create", r(&["review", "create", "--doc", "a.md"]));
    check("review create", r(&["review", "create", "--base", "main~1", "--head", "main"]));
    check("review list", r(&["review", "list", "--all"]));
    check("review show", r(&["review", "show", "rv_1", "--refresh"]));
    let sha = env.git(&repo, &["rev-parse", "HEAD"]);
    std::fs::write(repo.join("src/wt.rs"), "fn wt() {}\n").unwrap();
    check("review show", r(&["review", "show", "rv_2", "--sha", &sha[..8]]));
    check("review show", r(&["review", "show", "rv_2", "--combined"]));
    check("review show", r(&["review", "show", "rv_2", "--working-tree"]));
    check("review show", r(&["review", "show", "rv_2", "--combined", "--full-file", "--file", "src/x.rs"]));
    check("review show", r(&["review", "show", "rv_2", "--working-tree", "--full-file", "--file", "src/wt.rs"]));
    check("review show", r(&["review", "show", "rv_2", "--sha", &sha[..8], "--full-file", "--file", "src/x.rs"]));
    check("review show", r(&["review", "show", "rv_99"]));
    check("review refresh", r(&["review", "refresh", "rv_1"]));
    check("review pin", r(&["review", "pin", "rv_1", "--command", "agent-x"]));
    check("thread add", r(&["thread", "add", "rv_1", "--quote", "foo", "--body", "why"]));
    check("thread add", r(&["--as", "reviewer", "thread", "add", "rv_1", "--file", "a.md", "--body", "file note"]));
    check("thread add", r(&["thread", "add", "rv_2", "--sha", &sha[..8], "--file", "src/x.rs", "--side", "new", "--lines", "1-1", "--body", "l"]));
    check("thread add", r(&["thread", "add", "rv_2", "--file", "src/x.rs", "--side", "new", "--lines", "1-1", "--body", "combined"]));
    check("thread add", r(&["thread", "add", "rv_2", "--full-file", "--file", "src/x.rs", "--side", "new", "--lines", "1", "--body", "full"]));
    check("thread add", r(&["thread", "add", "rv_2", "--working-tree", "--file", "src/wt.rs", "--side", "new", "--lines", "1-1", "--body", "wt"]));
    check("thread add", r(&["thread", "add", "rv_2", "--working-tree", "--file", "src/wt.rs", "--side", "new", "--lines", "5-6", "--body", "bad"]));
    check("thread add", r(&["thread", "add", "rv_2", "--file", "src/x.rs", "--side", "new", "--lines", "5-6", "--body", "bad"]));
    check("thread add", r(&["thread", "add", "rv_2", "--sha", &sha[..8], "--file", "src/x.rs", "--side", "new", "--lines", "5-6", "--body", "l"]));
    check("thread list", r(&["thread", "list", "rv_1"]));
    check("thread show", r(&["thread", "show", "rv_1", "c1"]));
    check("thread reply", r(&["thread", "reply", "rv_1", "c1", "--outcome", "question", "--body", "hm"]));
    check("thread reply", r(&["thread", "reply", "rv_1", "c1", "--body", "hm"]));
    check("thread severity", r(&["--as", "reviewer", "thread", "severity", "rv_1", "c1", "--severity", "blocking"]));
    check("thread seen", r(&["--as", "reviewer", "thread", "seen", "rv_1", "c1"]));
    check("thread resolve", r(&["--as", "reviewer", "thread", "resolve", "rv_1", "c1"]));
    check("thread reply", r(&["thread", "reply", "rv_1", "c1", "--outcome", "fixed", "--body", "x"]));
    check("thread reopen", r(&["--as", "reviewer", "thread", "reopen", "rv_1", "c1"]));
    check("thread resolve", r(&["thread", "resolve", "rv_1", "c1"]));
    check("draft list", r(&["draft", "list", "rv_1"]));
    check("draft edit", r(&["--as", "reviewer", "draft", "edit", "rv_1", "m2", "--body", "edited"]));
    check("draft rm", r(&["--as", "reviewer", "draft", "rm", "rv_1", "m2", "--dry-run"]));
    check("round send", r(&["--as", "reviewer", "round", "send", "rv_1"]));
    check("round send", r(&["--as", "reviewer", "round", "send", "rv_1"]));
    check("viewed set", r(&["--as", "reviewer", "viewed", "set", "rv_1", "--file", "a.md"]));
    check("viewed list", r(&["viewed", "list", "rv_1"]));
    check("viewed unset", r(&["--as", "reviewer", "viewed", "unset", "rv_1", "--all"]));
    check("viewed set", r(&["--as", "reviewer", "viewed", "set", "rv_2", "--all", "--sha", &sha[..8]]));
    check("viewed set", r(&["--as", "reviewer", "viewed", "set", "rv_2", "--all", "--working-tree"]));
    check("viewed list", r(&["viewed", "list", "rv_2"]));
    check("viewed unset", r(&["--as", "reviewer", "viewed", "unset", "rv_2", "--all", "--working-tree"]));
    check("review close", r(&["--as", "reviewer", "review", "close", "rv_1", "--state", "approved"]));
    check("thread add", r(&["thread", "add", "rv_1", "--body", "late"]));
    check("review reopen", r(&["--as", "reviewer", "review", "reopen", "rv_1"]));
    check("review rm", r(&["--as", "reviewer", "review", "rm", "rv_2", "--dry-run"]));
    check("prune", r(&["--as", "reviewer", "prune", "--dry-run"]));
    check("skill print", r(&["skill", "print"]));
    check("review list", r(&["review", "list"]));
    assert!(checked >= 35, "only {checked} payloads checked");
}

#[test]
fn hint_texts_in_source_are_real_commands() {
    let src = concat!(env!("CARGO_MANIFEST_DIR"), "/..");
    let mut bad = Vec::new();
    let mut seen = 0;
    for dir in ["trv-core/src", "trv-config/src", "trv-store/src", "trv-cli/src"] {
        for entry in std::fs::read_dir(format!("{src}/{dir}")).unwrap() {
            let p = entry.unwrap().path();
            let text = std::fs::read_to_string(&p).unwrap();
            for (i, _) in text.match_indices(".hint(") {
                let tail = &text[i..(i + 300).min(text.len())];
                let lit = tail.split('"').nth(1).unwrap_or_default();
                let mut n = 0;
                for cmd in inline_commands(lit) {
                    let cmd = placeholders(&cmd.replacen("{}", "rv_1", 1).replace("{}", "c1"));
                    n += 1;
                    if let Err(e) = parses(&cmd) {
                        bad.push(format!("{}: {e}", p.display()));
                    }
                }
                if lit.contains("trv ") && n == 0 {
                    bad.push(format!("{}: hint names trv without backticks: {lit}", p.display()));
                }
                seen += n;
            }
        }
    }
    assert!(seen > 10, "found {seen} hints");
    assert!(bad.is_empty(), "{}", bad.join("\n"));
}

fn placeholders(cmd: &str) -> String {
    cmd.replace("RV", "rv_1").replace(" cN", " c1").replace("TEXT", "x").replace("FILE", "f").replace("BRANCH", "main")
}

#[test]
fn help_and_version_exit_0() {
    let env = Env::new();
    assert_eq!(env.trv(&["--help"]).code, 0);
    assert_eq!(env.trv(&["thread", "add", "--help"]).code, 0);
    assert_eq!(env.trv(&["--version"]).code, 0);
}
