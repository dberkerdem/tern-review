//! Each command does what it says and nothing else.

#[path = "../common/mod.rs"]
mod common;

use common::*;
use serde_json::Value;

// ---------- config and DATA ----------

#[test]
fn config_list_shows_every_key_with_its_source() {
    let mut env = Env::new();
    std::fs::create_dir_all(&env.data).unwrap();
    std::fs::write(env.data.join("config.toml"), "# mine\n[store]\nkeep_days = 9\n").unwrap();
    env.extra_env.push(("TRV_LIMITS_BUSY_MS".into(), "123".into()));
    let l = env.trv(&["config", "list"]).ok();
    let s = l["settings"].as_array().unwrap();
    assert_eq!(s.len(), 13);
    let by = |k: &str| s.iter().find(|x| x["key"] == k).unwrap().clone();
    assert_eq!((by("store.keep_days")["value"].clone(), by("store.keep_days")["source"].clone()), (Value::from(9), Value::from("file")));
    assert_eq!(by("limits.busy_ms")["source"], "env");
    assert_eq!(by("colors.nit")["value"], "neutral");
    assert_eq!(by("colors.nit")["source"], "default");

    let p = env.trv(&["config", "path"]).ok();
    assert_eq!(p["source"], "default");
    assert_eq!(p["data_source"], "env TRV_DATA");
    let other = env.root().join("other.toml");
    let p = env.trv(&["--config", other.to_str().unwrap(), "config", "path"]).ok();
    assert_eq!(p["source"], "flag");
    assert_eq!(p["exists"], false);
}

#[test]
fn config_set_keeps_comments_and_bad_files_name_the_line() {
    let env = Env::new();
    std::fs::create_dir_all(&env.data).unwrap();
    let f = env.data.join("config.toml");
    std::fs::write(&f, "# my notes\n[docs]\noutside_git = false # inline\n").unwrap();
    env.trv(&["config", "set", "docs.outside_git", "true"]).ok();
    let t = std::fs::read_to_string(&f).unwrap();
    assert!(t.starts_with("# my notes\n") && t.contains("outside_git = true"), "{t}");
    assert_eq!(env.trv(&["config", "get", "docs.outside_git"]).ok()["value"], true);
    env.trv(&["config", "set", "store.keep_days", "abc"]).fails(2);
    env.trv(&["config", "set", "nope.key", "1"]).fails(4);
    env.trv(&["config", "reset", "docs.outside_git"]).ok();
    assert_eq!(env.trv(&["config", "get", "docs.outside_git"]).ok()["source"], "default");

    std::fs::write(&f, "[docs]\noutside_git = true\n\n[colors]\nnit = \"pink\"\n").unwrap();
    let e = env.trv(&["review", "list"]).fails(2);
    let msg = e["error"].as_str().unwrap();
    assert!(msg.contains("config.toml:5"), "{msg}");
}

#[test]
fn empty_path_settings_are_rejected() {
    let mut env = Env::new();
    env.extra_env.push(("TRV_STORE_PATH".into(), "".into()));
    env.trv(&["review", "list"]).fails(2);
}

// ---------- review create / show / list ----------

#[test]
fn doc_review_in_main_checkout_and_worktree_keeps_git_status_clean() {
    let env = Env::new();
    let repo = env.repo("r");
    std::fs::write(repo.join("a.md"), "# A\n").unwrap();
    env.commit(&repo, "a.md", "# A\n", "a");
    let wt = env.cwd.join("wt");
    env.git(&repo, &["worktree", "add", "-q", wt.to_str().unwrap(), "-b", "feature"]);
    let r1 = env.trv_at(&repo, &["review", "create", "--doc", "a.md"]).ok();
    let r2 = env.trv_at(&wt, &["review", "create", "--doc", "a.md"]).ok();
    assert_ne!(r1["id"], r2["id"]);
    assert!(wt.join(".tern-review").join(format!("{}.review", r2["id"].as_str().unwrap())).is_file());
    assert_eq!(env.git(&repo, &["status", "--porcelain"]), "");
    assert_eq!(env.git(&wt, &["status", "--porcelain"]), "");
    let exclude = std::fs::read_to_string(repo.join(".git/info/exclude")).unwrap();
    assert_eq!(exclude.matches("/.tern-review/").count(), 1);
}

#[test]
fn outside_git_is_off_by_default_and_uses_data_docs_when_on() {
    let env = Env::new();
    let dir = env.cwd.join("plain");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("n.md"), "note\n").unwrap();
    let e = env.trv_at(&dir, &["review", "create", "--doc", "n.md"]).fails(2);
    assert!(e["error"].as_str().unwrap().contains("docs.outside_git"));
    env.trv(&["config", "set", "docs.outside_git", "true"]).ok();
    let r = env.trv_at(&dir, &["review", "create", "--doc", "n.md"]).ok();
    let pointer = env.data.join("docs").join(format!("{}.review", r["id"].as_str().unwrap()));
    assert!(pointer.is_file());
    assert_eq!(r["review"]["pointer"], pointer.to_str().unwrap());
    assert!(std::fs::read_dir(&dir).unwrap().count() == 1, "nothing written next to the document");
}

#[test]
fn reuse_returns_the_same_review_for_the_same_files() {
    let env = Env::new();
    let repo = env.repo("r");
    std::fs::write(repo.join("a.md"), "a\n").unwrap();
    std::fs::write(repo.join("b.md"), "b\n").unwrap();
    let r1 = env.trv_at(&repo, &["review", "create", "--doc", "a.md", "--doc", "b.md"]).ok();
    let r2 = env.trv_at(&repo, &["review", "create", "--doc", "b.md", "--doc", "a.md", "--reuse"]).ok();
    assert_eq!(r1["id"], r2["id"]);
    assert_eq!(r2["created"], false);
    let r3 = env.trv_at(&repo, &["review", "create", "--doc", "a.md", "--reuse"]).ok();
    assert_ne!(r3["id"], r1["id"]);
    let l = env.trv(&["review", "list", "--file", repo.join("a.md").to_str().unwrap()]).ok();
    assert_eq!(l["reviews"].as_array().unwrap().len(), 2);
}

#[test]
fn reads_never_write() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "# A\n\nfoo\n");
    env.trv_at(&repo, &["thread", "add", &rv, "--quote", "foo", "--body", "x"]).ok();
    let before = env.db_state();
    env.trv_at(&repo, &["review", "show", &rv]).ok();
    env.trv_at(&repo, &["review", "show"]).ok();
    env.trv(&["review", "list", "--all"]).ok();
    env.trv(&["thread", "list", &rv]).ok();
    env.trv(&["thread", "show", &rv, "c1"]).ok();
    env.trv(&["draft", "list", &rv]).ok();
    env.trv(&["viewed", "list", &rv]).ok();
    assert_eq!(before, env.db_state());
}

#[test]
fn show_returns_blocks_and_block_of_each_quote() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "# Title\n\nPara with foo.\n\n- item\n");
    env.trv(&["thread", "add", &rv, "--quote", "foo", "--body", "x"]).ok();
    let s = env.trv(&["review", "show", &rv]).ok();
    let blocks = s["documents"][0]["blocks"].as_array().unwrap();
    assert_eq!(blocks.len(), 3);
    assert_eq!(blocks[1]["text"], "Para with foo.");
    assert_eq!(s["threads"][0]["anchor"]["block"], "b2");
    assert!(s["cursor"].as_i64().unwrap() > 0);
}

#[test]
fn review_resolution_by_cwd_pointer_and_ambiguity() {
    let env = Env::new();
    let repo = env.repo("r");
    let sub = repo.join("docs");
    std::fs::create_dir_all(&sub).unwrap();
    std::fs::write(sub.join("a.md"), "a\n").unwrap();
    env.trv_at(&repo, &["review", "show"]).fails(4);
    let r1 = env.trv_at(&sub, &["review", "create", "--doc", "a.md"]).ok();
    assert_eq!(env.trv_at(&sub, &["review", "show"]).ok()["review"]["id"], r1["id"]);
    let pointer = r1["review"]["pointer"].as_str().unwrap().to_string();
    assert_eq!(env.trv(&["review", "show", &pointer]).ok()["review"]["id"], r1["id"]);
    std::fs::write(repo.join("b.md"), "b\n").unwrap();
    env.trv_at(&repo, &["review", "create", "--doc", "b.md"]).ok();
    let e = env.trv_at(&repo, &["review", "show"]).fails(2);
    assert!(e["error"].as_str().unwrap().contains("rv_1"));
    env.trv(&["review", "show", "rv_77"]).fails(4);
}

#[test]
fn moved_worktree_updates_root_through_the_pointer() {
    let env = Env::new();
    let repo = env.repo("r");
    let wt = env.cwd.join("wt");
    env.git(&repo, &["worktree", "add", "-q", wt.to_str().unwrap(), "-b", "f"]);
    let rv = env.doc_review(&wt, "a.md", "a\n");
    let moved = env.cwd.join("moved");
    env.git(&repo, &["worktree", "move", wt.to_str().unwrap(), moved.to_str().unwrap()]);
    let s = env.trv(&["review", "show", "rv_1"]).ok();
    assert_eq!(s["review"]["orphaned"], true);
    let pointer = moved.join(".tern-review").join(format!("{rv}.review"));
    let o = env.trv(&["review", "show", pointer.to_str().unwrap()]);
    let s = o.ok();
    assert_eq!(s["review"]["root"], moved.to_str().unwrap());
    assert_eq!(s["review"]["orphaned"], false);
    assert!(o.stderr.contains("note: rv_1 moved"), "{}", o.stderr);
}

// ---------- threads ----------

#[test]
fn key_makes_agent_thread_add_idempotent() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "alpha beta\n");
    let add = |body: &str| env.trv(&["thread", "add", &rv, "--key", "k1", "--quote", "beta", "--severity", "nit", "--source", "bot", "--body", body]);
    let a = add("same").ok();
    assert_eq!((a["created"].clone(), a["changed"].clone()), (Value::from(true), Value::from(true)));
    let before = env.db_state();
    let b = add("same").ok();
    assert_eq!((b["created"].clone(), b["changed"].clone()), (Value::from(false), Value::from(false)));
    assert_eq!(before, env.db_state(), "a no-op upsert writes nothing");
    let c = add("different").ok();
    assert_eq!(c["changed"], true);
    assert_eq!(c["thread"]["messages"][0]["body"], "different");
    assert_eq!(env.trv(&["thread", "list", &rv]).ok()["threads"].as_array().unwrap().len(), 1);
    env.trv(&["thread", "reply", &rv, "c1", "--outcome", "question", "--body", "more"]).ok();
    let e = add("third").fails(5);
    assert!(e["hint"].as_str().unwrap().contains("trv thread reply"));
}

#[test]
fn reviewer_threads_are_drafts_and_agents_must_give_an_outcome() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "alpha beta\n");
    let t = env.trv(&["--as", "reviewer", "thread", "add", &rv, "--quote", "alpha", "--body", "q"]).ok();
    assert_eq!(t["thread"]["status"], "draft");
    assert_eq!(t["thread"]["messages"][0]["draft"], true);
    assert_eq!(t["thread"]["severity"], "question");
    assert_eq!(env.trv(&["thread", "list", &rv]).ok()["threads"].as_array().unwrap().len(), 0, "agents do not see drafts");
    env.trv(&["thread", "show", &rv, "c1"]).fails(4);
    let a = env.trv(&["thread", "add", &rv, "--body", "agent note"]).ok();
    assert_eq!((a["thread"]["status"].clone(), a["thread"]["anchor"]["kind"].clone()), (Value::from("open"), Value::from("review")));
    env.trv(&["thread", "reply", &rv, "c2", "--body", "no outcome"]).fails(2);
    env.trv(&["--as", "reviewer", "thread", "reply", &rv, "c2", "--outcome", "fixed", "--body", "x"]).fails(2);
    let r = env.trv(&["--as", "reviewer", "thread", "reply", &rv, "c2", "--body", "reviewer reply"]).ok();
    assert_eq!(r["message"]["draft"], true);
}

#[test]
fn anchors_validate_quotes_ranges_and_files() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "é foo and foo\n");
    let e = env.trv(&["thread", "add", &rv, "--quote", "foo", "--body", "x"]).fails(2);
    assert!(e["error"].as_str().unwrap().contains("--occurrence"));
    let t = env.trv(&["thread", "add", &rv, "--quote", "foo", "--occurrence", "2", "--body", "x"]).ok();
    assert_eq!(t["thread"]["anchor"]["at"], 11);
    env.trv(&["thread", "add", &rv, "--file", "a.md", "--range", "1-3", "--body", "x"]).fails(2);
    let t = env.trv(&["thread", "add", &rv, "--file", "a.md", "--range", "3-6", "--body", "x"]).ok();
    assert_eq!(t["thread"]["anchor"]["quote"], "foo");
    env.trv(&["thread", "add", &rv, "--file", "a.md", "--range", "2-3", "--body", "x"]).fails(2);
    env.trv(&["thread", "add", &rv, "--file", "nope.md", "--body", "x"]).fails(4);
    env.trv(&["thread", "add", &rv, "--sha", "abcd", "--body", "x"]).fails(2);
    let f = env.trv(&["thread", "add", &rv, "--file", "a.md", "--body", "file comment"]).ok();
    assert_eq!(f["thread"]["anchor"]["kind"], "file");
}

#[test]
fn range_is_in_normalized_text_for_crlf_and_bom() {
    let env = Env::new();
    let repo = env.repo("r");
    std::fs::write(repo.join("w.md"), b"\xEF\xBB\xBFline one\r\nfoo bar\r\n").unwrap();
    let rv = env.trv_at(&repo, &["review", "create", "--doc", "w.md"]).ok()["id"].as_str().unwrap().to_string();
    let t = env.trv(&["thread", "add", &rv, "--file", "w.md", "--range", "9-12", "--body", "x"]).ok();
    assert_eq!(t["thread"]["anchor"]["quote"], "foo");
}

#[test]
fn apply_writes_the_suggestion_once_and_keeps_crlf() {
    let env = Env::new();
    let repo = env.repo("r");
    std::fs::write(repo.join("w.md"), b"\xEF\xBB\xBFline one\r\nfoo bar\r\n").unwrap();
    let rv = env.trv_at(&repo, &["review", "create", "--doc", "w.md"]).ok()["id"].as_str().unwrap().to_string();
    env.trv(&["thread", "add", &rv, "--quote", "foo", "--suggestion", "baz\nqux", "--body", "rename"]).ok();
    env.trv(&["thread", "apply", &rv, "c1", "--as", "reviewer", "--dry-run"]).ok();
    assert_eq!(std::fs::read(repo.join("w.md")).unwrap(), b"\xEF\xBB\xBFline one\r\nfoo bar\r\n");
    let t = env.trv(&["thread", "apply", &rv, "c1", "--as", "reviewer"]).ok();
    assert!(t["thread"]["applied_at"].is_string());
    assert_eq!(std::fs::read(repo.join("w.md")).unwrap(), b"\xEF\xBB\xBFline one\r\nbaz\r\nqux bar\r\n");
    assert_eq!(env.trv(&["thread", "apply", &rv, "c1", "--as", "reviewer"]).fails(5)["kind"], "conflict");
}

#[test]
fn apply_on_a_changed_file_exits_5_and_writes_nothing() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one foo two\n");
    env.trv(&["thread", "add", &rv, "--quote", "foo", "--suggestion", "bar", "--body", "x"]).ok();
    env.trv(&["thread", "add", &rv, "--quote", "one", "--body", "no suggestion"]).ok();
    std::fs::write(repo.join("a.md"), "one fox two\n").unwrap();
    env.trv(&["thread", "apply", &rv, "c1", "--as", "reviewer"]).fails(5);
    assert_eq!(std::fs::read_to_string(repo.join("a.md")).unwrap(), "one fox two\n");
    env.trv(&["thread", "apply", &rv, "c2", "--as", "reviewer"]).fails(2);
}

#[test]
fn apply_replaces_new_side_lines_in_the_working_tree() {
    let env = Env::new();
    let repo = env.repo("r");
    env.git(&repo, &["checkout", "-qb", "feature"]);
    let sha = env.commit(&repo, "lib.rs", "fn a() {}\nfn b() { todo!() }\nfn c() {}\n", "fill");
    let rv = env.trv_at(&repo, &["review", "create", "--base", "main"]).ok()["id"].as_str().unwrap().to_string();
    let add = ["thread", "add", &rv, "--sha", &sha, "--file", "lib.rs", "--side", "new", "--lines", "2-2", "--body", "x"];
    env.trv(&[&add[..], &["--suggestion", "fn b() {\n    2\n}"]].concat()).ok();
    env.trv(&["thread", "apply", &rv, "c1", "--as", "reviewer"]).ok();
    assert_eq!(std::fs::read_to_string(repo.join("lib.rs")).unwrap(), "fn a() {}\nfn b() {\n    2\n}\nfn c() {}\n");
}

#[test]
fn since_last_look_shows_only_newer_commits_and_survives_a_rebase() {
    let env = Env::new();
    let repo = env.repo("r");
    env.git(&repo, &["checkout", "-qb", "feature"]);
    env.commit(&repo, "a.rs", "a\n", "one");
    let rv = env.trv_at(&repo, &["review", "create", "--base", "main"]).ok()["id"].as_str().unwrap().to_string();
    let subjects = |v: &Value| v["commits"].as_array().unwrap().iter().map(|c| c["subject"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert_eq!(subjects(&env.trv(&["review", "show", &rv, "--since-last-look"]).ok()), ["one"]);
    env.trv(&["review", "seen", &rv, "--as", "reviewer"]).ok();
    env.commit(&repo, "b.rs", "b\n", "two");
    let s = env.trv(&["review", "show", &rv, "--refresh", "--since-last-look"]).ok();
    assert_eq!(subjects(&s), ["two"]);
    // A new base commit rebases "one" to a new sha; its patch id still marks the last look.
    env.git(&repo, &["checkout", "-q", "main"]);
    env.commit(&repo, "base.rs", "base\n", "base");
    env.git(&repo, &["checkout", "-q", "feature"]);
    env.git(&repo, &["rebase", "-q", "main"]);
    let s = env.trv(&["review", "show", &rv, "--refresh", "--since-last-look"]).ok();
    assert_eq!(subjects(&s), ["two"]);
    assert!(s["last_look"].is_string());
    let doc = env.doc_review(&repo, "d.md", "x\n");
    env.trv(&["review", "show", &doc, "--since-last-look"]).fails(2);
}

#[test]
fn an_image_is_a_media_document_with_file_comments_only() {
    let env = Env::new();
    let repo = env.repo("r");
    std::fs::write(repo.join("shot.png"), b"\x89PNG\r\n\x1a\n\xff\x00one").unwrap();
    let rv = env.trv_at(&repo, &["review", "create", "--doc", "shot.png"]).ok()["id"].as_str().unwrap().to_string();
    let doc = &env.trv(&["review", "show", &rv]).ok()["documents"][0];
    assert_eq!(doc["media"], true);
    assert_eq!(doc["blocks"].as_array().unwrap().len(), 0);
    env.trv(&["thread", "add", &rv, "--quote", "media", "--body", "x"]).fails(2);
    env.trv(&["thread", "add", &rv, "--file", "shot.png", "--body", "too dark"]).ok();
    env.trv(&["viewed", "set", &rv, "--file", "shot.png", "--as", "reviewer"]).ok();
    std::fs::write(repo.join("shot.png"), b"\x89PNG\r\n\x1a\n\xff\x00two").unwrap();
    assert_eq!(env.trv(&["review", "show", &rv]).ok()["documents"][0]["viewed"], false);
}

#[test]
fn bodies_round_trip_through_stdin_and_hyphens() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let big: String = "line of text with ünïcode\n".repeat(40_000);
    assert!(big.len() > 1_000_000);
    let t = env.trv_stdin(&["thread", "add", &rv, "--body-file", "-"], big.as_bytes()).ok();
    let shown = env.trv(&["thread", "show", &rv, t["thread"]["id"].as_str().unwrap()]).ok();
    assert_eq!(shown["thread"]["messages"][0]["body"].as_str().unwrap(), big);
    let h = env.trv(&["thread", "add", &rv, "--body", "-starts with a dash"]).ok();
    assert_eq!(h["thread"]["messages"][0]["body"], "-starts with a dash");
    env.trv(&["thread", "add", &rv, "--body", "  "]).fails(2);
}

#[test]
fn thread_list_filters() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one two three\n");
    env.trv(&["thread", "add", &rv, "--quote", "one", "--severity", "blocking", "--body", "x"]).ok();
    env.trv(&["--as", "reviewer", "thread", "add", &rv, "--quote", "two", "--severity", "nit", "--body", "y"]).ok();
    env.trv(&["--as", "reviewer", "round", "send", &rv]).ok();
    let l = |args: &[&str]| {
        let mut a = vec!["thread", "list", rv.as_str()];
        a.extend_from_slice(args);
        ids(&env.trv(&a).ok(), "threads")
    };
    assert_eq!(l(&["--author", "agent"]), ["c1"]);
    assert_eq!(l(&["--waiting"]), ["c2"]);
    assert_eq!(l(&["--severity", "nit"]), ["c2"]);
    assert_eq!(l(&["--status", "open"]).len(), 2);
    assert_eq!(l(&["--file", "a.md", "--limit", "1"]).len(), 1);
    let p = env.trv(&["thread", "list", &rv, "--limit", "1"]).ok();
    let next = p["next_cursor"].as_str().unwrap().to_string();
    let p2 = env.trv(&["thread", "list", &rv, "--limit", "1", "--cursor", &next]).ok();
    assert_eq!(p2["next_cursor"], Value::Null);
    assert_ne!(p["threads"][0]["id"], p2["threads"][0]["id"]);
}

// ---------- drafts and rounds ----------

#[test]
fn round_send_by_thread_and_empty_round() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one two three\n");
    let rev = |a: &[&str]| {
        let mut v = vec!["--as", "reviewer"];
        v.extend_from_slice(a);
        env.trv(&v)
    };
    rev(&["thread", "add", &rv, "--quote", "one", "--body", "a"]).ok();
    rev(&["thread", "add", &rv, "--quote", "two", "--body", "b"]).ok();
    rev(&["thread", "add", &rv, "--quote", "three", "--body", "c"]).ok();
    let s = rev(&["round", "send", &rv, "--thread", "c2"]).ok();
    assert_eq!(s["threads"], serde_json::json!(["c2"]));
    assert_eq!(s["round"], 1);
    let d = env.trv(&["draft", "list", &rv]).ok();
    let left: Vec<&str> = d["drafts"].as_array().unwrap().iter().map(|x| x["thread"].as_str().unwrap()).collect();
    assert_eq!(left, ["c1", "c3"]);
    rev(&["round", "send", &rv]).ok();
    let e = rev(&["round", "send", &rv]).fails(5);
    assert!(e["hint"].as_str().unwrap().contains("trv draft list"));
    assert_eq!(env.trv(&["review", "show", &rv]).ok()["review"]["round"], 2);
}

#[test]
fn reviewer_only_verbs_deny_agents_without_writing() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one\n");
    env.trv(&["thread", "add", &rv, "--body", "a"]).ok();
    let before = env.db_state();
    for args in [
        vec!["thread", "resolve", rv.as_str(), "c1"],
        vec!["thread", "reopen", rv.as_str(), "c1"],
        vec!["thread", "severity", rv.as_str(), "c1", "--severity", "nit"],
        vec!["thread", "seen", rv.as_str(), "c1"],
        vec!["thread", "apply", rv.as_str(), "c1"],
        vec!["review", "seen", rv.as_str()],
        vec!["round", "send", rv.as_str()],
        vec!["draft", "edit", rv.as_str(), "m1", "--body", "x"],
        vec!["draft", "rm", rv.as_str(), "m1"],
        vec!["viewed", "set", rv.as_str(), "--all"],
        vec!["viewed", "unset", rv.as_str(), "--all"],
        vec!["review", "close", rv.as_str(), "--state", "approved"],
        vec!["review", "reopen", rv.as_str()],
        vec!["review", "rm", rv.as_str()],
        vec!["prune"],
    ] {
        let e = env.trv(&args).fails(77);
        assert_eq!(e["kind"], "denied", "{args:?}");
    }
    assert_eq!(before, env.db_state());
}

#[test]
fn draft_rm_dry_run_and_thread_numbers_are_never_reused() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one two\n");
    let rev = |a: &[&str]| {
        let mut v = vec!["--as", "reviewer"];
        v.extend_from_slice(a);
        env.trv(&v)
    };
    rev(&["thread", "add", &rv, "--quote", "one", "--body", "a"]).ok();
    rev(&["thread", "add", &rv, "--quote", "two", "--body", "b"]).ok();
    let before = env.db_state();
    let d = rev(&["draft", "rm", &rv, "m2", "--dry-run"]).ok();
    assert_eq!(d["thread_removed"], true);
    assert_eq!(before, env.db_state());
    rev(&["draft", "rm", &rv, "m2"]).ok();
    rev(&["thread", "show", &rv, "c2"]).fails(4);
    let t = rev(&["thread", "add", &rv, "--quote", "two", "--body", "again"]).ok();
    assert_eq!(t["thread"]["id"], "c3");
    let e = rev(&["draft", "edit", &rv, "m2", "--body", "x"]).fails(4);
    assert_eq!(e["kind"], "not_found");
    rev(&["round", "send", &rv]).ok();
    rev(&["draft", "edit", &rv, "m1", "--body", "x"]).fails(5);
    rev(&["draft", "rm", &rv, "m1"]).fails(5);
    let ed = rev(&["thread", "reply", &rv, "c1", "--body", "follow-up"]).ok();
    let mid = ed["message"]["id"].as_str().unwrap().to_string();
    let e = rev(&["draft", "edit", &rv, &mid, "--body", "edited"]).ok();
    assert!(e["message"]["edited_at"].is_string());
    let r = rev(&["draft", "rm", &rv, &mid]).ok();
    assert_eq!(r["thread_removed"], false, "an open thread stays");
}

#[test]
fn resolve_reopen_and_replies_on_resolved_threads() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one\n");
    let rev = |a: &[&str]| {
        let mut v = vec!["--as", "reviewer"];
        v.extend_from_slice(a);
        env.trv(&v)
    };
    rev(&["thread", "add", &rv, "--body", "a"]).ok();
    rev(&["thread", "resolve", &rv, "c1"]).fails(5);
    rev(&["round", "send", &rv]).ok();
    rev(&["thread", "resolve", &rv, "c1"]).ok();
    let e = env.trv(&["thread", "reply", &rv, "c1", "--outcome", "fixed", "--body", "x"]).fails(5);
    assert!(e["hint"].as_str().unwrap().contains("trv thread reopen"));
    rev(&["thread", "reply", &rv, "c1", "--body", "x"]).fails(5);
    rev(&["thread", "reopen", &rv, "c1"]).ok();
    env.trv(&["thread", "reply", &rv, "c1", "--outcome", "fixed", "--body", "x"]).ok();
    let t = rev(&["thread", "seen", &rv, "c1"]).ok();
    assert_eq!(t["thread"]["unread"], 0);
    let t = rev(&["thread", "severity", &rv, "c1", "--severity", "blocking"]).ok();
    assert_eq!(t["thread"]["severity"], "blocking");
}

// ---------- refresh, viewed ----------

#[test]
fn refresh_twice_adds_no_events() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "top\nfoo\n");
    env.trv(&["thread", "add", &rv, "--quote", "foo", "--body", "x"]).ok();
    std::fs::write(repo.join("a.md"), "new\ntop\nfoo\n").unwrap();
    let r1 = env.trv(&["review", "refresh", &rv]).ok();
    assert_eq!(r1["events"].as_array().unwrap().len(), 1);
    let before = env.db_state();
    let r2 = env.trv(&["review", "refresh", &rv]).ok();
    assert_eq!(r2["events"].as_array().unwrap().len(), 0);
    assert_eq!(before, env.db_state());
}

#[test]
fn editing_a_document_clears_viewed_without_a_write() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one\n");
    env.trv(&["--as", "reviewer", "viewed", "set", &rv, "--file", "a.md"]).ok();
    let s = env.trv(&["review", "show", &rv]).ok();
    assert_eq!(s["documents"][0]["viewed"], true);
    assert_eq!(s["review"]["counts"]["files_viewed"], 1);
    let before = env.db_state();
    std::fs::write(repo.join("a.md"), "two\n").unwrap();
    let s = env.trv(&["review", "show", &rv]).ok();
    assert_eq!(s["documents"][0]["viewed"], false);
    assert_eq!(env.trv(&["viewed", "list", &rv]).ok()["marks"][0]["viewed"], false);
    assert_eq!(before, env.db_state());
}

// ---------- lifecycle ----------

#[test]
fn deleted_worktree_is_orphaned_without_a_write() {
    let env = Env::new();
    let repo = env.repo("r");
    let wt = env.cwd.join("wt");
    env.git(&repo, &["worktree", "add", "-q", wt.to_str().unwrap(), "-b", "f"]);
    let rv = env.doc_review(&wt, "a.md", "a\n");
    env.git(&repo, &["worktree", "remove", "--force", wt.to_str().unwrap()]);
    let before = env.db_state();
    let s = env.trv(&["review", "show", &rv]).ok();
    assert_eq!(s["review"]["orphaned"], true);
    assert_eq!(env.trv(&["review", "list"]).ok()["reviews"][0]["orphaned"], true);
    assert_eq!(before, env.db_state());
}

#[test]
fn close_reduces_events_and_makes_the_review_read_only() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    for _ in 0..3 {
        env.trv(&["thread", "add", &rv, "--body", "a"]).ok();
    }
    let c = env.trv(&["--as", "reviewer", "review", "close", &rv, "--state", "approved"]).ok();
    assert_eq!(c["review"]["state"], "approved");
    let conn = trv_store::rusqlite::Connection::open(env.db()).unwrap();
    let kinds: Vec<String> = conn
        .prepare("SELECT kind FROM event")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    assert_eq!(kinds, ["review-closed"]);
    env.trv(&["thread", "add", &rv, "--body", "late"]).fails(5);
    env.trv(&["--as", "reviewer", "review", "close", &rv, "--state", "closed"]).fails(5);
    env.trv(&["--as", "reviewer", "review", "reopen", &rv]).ok();
    env.trv(&["thread", "add", &rv, "--body", "ok now"]).ok();
}

#[test]
fn pin_and_rm_with_dry_run() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let p = env.trv(&["review", "pin", &rv, "--command", "my-agent --fast"]).ok();
    assert_eq!(p["review"]["agent_command"], "my-agent --fast");
    let p = env.trv(&["review", "pin", &rv, "--clear"]).ok();
    assert_eq!(p["review"]["agent_command"], Value::Null);
    let pointer = repo.join(".tern-review").join(format!("{rv}.review"));
    let before = env.db_state();
    let d = env.trv(&["--as", "reviewer", "review", "rm", &rv, "--dry-run"]).ok();
    assert_eq!(d["pointer"], pointer.to_str().unwrap());
    assert!(pointer.exists());
    assert_eq!(before, env.db_state());
    env.trv(&["--as", "reviewer", "review", "rm", &rv]).ok();
    assert!(!pointer.exists());
    env.trv(&["review", "show", &rv]).fails(4);
}

#[test]
fn prune_uses_the_clock_and_dry_run_changes_nothing() {
    let mut env = Env::new();
    let day = 86_400_000i64;
    let t0 = 1_800_000_000_000i64;
    env.now_ms = Some(t0);
    let repo = env.repo("r");
    let old = env.doc_review(&repo, "a.md", "a\n");
    let fresh = env.doc_review(&repo, "b.md", "b\n");
    let active = env.doc_review(&repo, "c.md", "c\n");
    env.trv(&["--as", "reviewer", "review", "close", &old, "--state", "closed"]).ok();
    env.now_ms = Some(t0 + 20 * day);
    env.trv(&["--as", "reviewer", "review", "close", &fresh, "--state", "approved"]).ok();
    env.now_ms = Some(t0 + 31 * day);
    let before = env.db_state();
    let d = env.trv(&["--as", "reviewer", "prune", "--dry-run"]).ok();
    assert_eq!(ids(&d, "removed"), std::slice::from_ref(&old));
    assert_eq!(before, env.db_state());
    let p = env.trv(&["--as", "reviewer", "prune", "--keep", "5d"]).ok();
    assert_eq!(ids(&p, "removed"), [old.clone(), fresh.clone()]);
    env.trv(&["review", "show", &active]).ok();
    env.trv(&["review", "show", &old]).fails(4);
    env.trv(&["--as", "reviewer", "prune", "--keep", "0d"]).fails(2);
}

// ---------- external programs, text output ----------

#[cfg(unix)]
#[test]
fn a_hung_git_is_killed_and_exits_3() {
    use std::os::unix::fs::PermissionsExt;
    let mut env = Env::new();
    let bin = env.root().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let pidfile = env.root().join("child.pid");
    let script = bin.join("git");
    std::fs::write(&script, format!("#!/bin/sh\nsleep 30 &\necho $! > '{}'\nwait\n", pidfile.display())).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    env.extra_env.push(("PATH".into(), format!("{}:/usr/bin:/bin", bin.display())));
    env.extra_env.push(("TRV_LIMITS_EXEC_TIMEOUT_MS".into(), "300".into()));
    let t = std::time::Instant::now();
    let e = env.trv(&["review", "create", "--base", "main"]).fails(3);
    assert!(t.elapsed() < std::time::Duration::from_secs(5));
    assert!(e["hint"].as_str().unwrap().contains("limits.exec_timeout_ms"));
    let pid = std::fs::read_to_string(&pidfile).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(100));
    let alive = std::process::Command::new("kill").args(["-0", pid.trim()]).status().unwrap().success();
    assert!(!alive, "the whole process group was killed");
}

#[test]
fn text_mode_prints_lists_as_rows() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "one two\n");
    env.trv(&["thread", "add", &rv, "--quote", "two", "--severity", "blocking", "--body", "first line\nsecond"]).ok();
    let t = env.trv(&["--text", "thread", "list", &rv]);
    assert_eq!(t.code, 0);
    let rows: Vec<&str> = t.stdout.lines().filter(|l| l.starts_with("c1")).collect();
    assert_eq!(rows.len(), 1, "{}", t.stdout);
    assert!(rows[0].contains("blocking") && rows[0].contains("a.md@4") && rows[0].ends_with("first line"), "{}", rows[0]);
    let q = env.trv(&["--quiet", "thread", "add", &rv, "--body", "x"]);
    assert_eq!((q.code, q.stdout.as_str()), (0, ""));
}

// ---------- review open ----------

#[test]
fn review_open_runs_tern_and_recreates_a_missing_pointer() {
    let mut env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let bin = env.root().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let log = env.root().join("tern.log");
    let script = bin.join("tern");
    std::fs::write(&script, format!("#!/bin/sh\necho \"$@\" >> '{}'\n", log.display())).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
    env.extra_env.push(("PATH".into(), path));
    let pointer = repo.join(".tern-review").join(format!("{rv}.review"));
    std::fs::remove_file(&pointer).unwrap();
    let o = env.trv(&["review", "open", &rv]);
    let j = o.ok();
    assert_eq!(j["recreated"], true);
    assert!(pointer.is_file());
    assert!(o.stderr.contains("note: pointer file was missing"));
    assert_eq!(std::fs::read_to_string(&log).unwrap().trim(), format!("open {}", pointer.display()));

    let mut env2 = Env::new();
    env2.extra_env.push(("PATH".into(), "/usr/bin:/bin".into()));
    let repo2 = env2.repo("r");
    let rv2 = env2.doc_review(&repo2, "a.md", "a\n");
    let e = env2.trv(&["review", "open", &rv2]).fails(1);
    assert!(e["error"].as_str().unwrap().contains("'tern'"));

    // Inside a Tern pane the running Tern (TERN_EXE) opens it, with no tern on PATH.
    env2.extra_env.push(("TERN_EXE".into(), script.display().to_string()));
    env2.trv(&["review", "open", &rv2]).ok();
    assert!(std::fs::read_to_string(&log).unwrap().contains(&format!("{rv2}.review")));
}
