//! Whole journeys, as a person or an agent runs them, with real git.

#[path = "../common/mod.rs"]
mod common;

use std::time::Duration;

use common::*;
use serde_json::Value;

/// The first slice: reviewer comments, sends; agent finds and answers; the
/// watcher sees the answer within a second.
#[test]
fn doc_slice() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "design.md", "# Design\n\nWe cache forever.\n");
    let mut w = env.watch();
    let cursor = env.trv(&["review", "show", &rv]).ok()["cursor"].as_i64().unwrap();
    w.send(&format!("watch {rv} --since {cursor}"));

    let t = env.trv_stdin(
        &["--as", "reviewer", "thread", "add", &rv, "--file", "design.md", "--range", "13-26", "--body-file", "-"],
        b"Forever? What about invalidation?",
    );
    assert_eq!(t.ok()["thread"]["status"], "draft");
    env.trv(&["--as", "reviewer", "round", "send", &rv]).ok();
    let waiting = env.trv_at(&repo, &["thread", "list", "--waiting"]).ok();
    assert_eq!(ids(&waiting, "threads"), ["c1"]);
    assert_eq!(waiting["threads"][0]["anchor"]["quote"], "cache forever");
    w.drain(Duration::from_millis(300));

    std::fs::write(repo.join("design.md"), "# Design\n\nWe cache for 10 minutes; writes invalidate.\n").unwrap();
    env.trv_at(&repo, &["thread", "reply", "c1", "--outcome", "fixed", "--body", "TTL plus invalidation on write"]).ok();
    let (line, _) = w.wait_for(Duration::from_secs(1), |v| v["event"]["kind"] == "message-added");
    assert_eq!(line["event"]["thread"], "c1");

    let s = env.trv(&["--as", "reviewer", "review", "show", &rv, "--refresh"]).ok();
    assert_eq!(s["threads"][0]["outdated"], true, "the quote is gone after the fix");
    assert_eq!(s["threads"][0]["waiting"], false);
    env.trv(&["--as", "reviewer", "thread", "resolve", &rv, "c1"]).ok();
    env.trv(&["--as", "reviewer", "review", "close", &rv, "--state", "approved"]).ok();
}

#[test]
fn doc_anchor_moves_then_goes_outdated_then_comes_back() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "# A\n\nintro\n\nfoo here\n");
    env.trv(&["thread", "add", &rv, "--quote", "foo", "--severity", "blocking", "--body", "x"]).ok();
    std::fs::write(repo.join("a.md"), "# A\n\nfoo here\n\nintro\n").unwrap();
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!((s["threads"][0]["anchor"]["at"].clone(), s["threads"][0]["outdated"].clone()), (Value::from(5), Value::from(false)));
    assert_eq!(s["threads"][0]["anchor"]["block"], "b2");
    std::fs::write(repo.join("a.md"), "# A\n\nintro\n").unwrap();
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!(s["threads"][0]["outdated"], true);
    assert_eq!(s["threads"][0]["anchor"]["quote"], "foo");
    std::fs::write(repo.join("a.md"), "# A\n\nintro\n\nfoo back\n").unwrap();
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!((s["threads"][0]["anchor"]["at"].clone(), s["threads"][0]["outdated"].clone()), (Value::from(12), Value::from(false)));
}

#[test]
fn outside_git_off_then_on() {
    let env = Env::new();
    let dir = env.cwd.join("notes");
    std::fs::create_dir_all(dir.join("sub")).unwrap();
    std::fs::write(dir.join("a.md"), "a\n").unwrap();
    std::fs::write(dir.join("sub/b.md"), "b\n").unwrap();
    env.trv_at(&dir, &["review", "create", "--doc", "a.md", "--doc", "sub/b.md"]).fails(2);
    env.trv(&["config", "set", "docs.outside_git", "true"]).ok();
    let r = env.trv_at(&dir, &["review", "create", "--doc", "a.md", "--doc", "sub/b.md"]).ok();
    assert_eq!(r["review"]["root"], dir.to_str().unwrap());
    let s = env.trv(&["review", "show", r["id"].as_str().unwrap()]).ok();
    let paths: Vec<&str> = s["documents"].as_array().unwrap().iter().map(|d| d["path"].as_str().unwrap()).collect();
    assert_eq!(paths, ["a.md", "sub/b.md"]);
}

#[test]
fn worktree_deleted_then_pruned() {
    let mut env = Env::new();
    let t0 = 1_800_000_000_000i64;
    env.now_ms = Some(t0);
    let repo = env.repo("r");
    let wt = env.cwd.join("wt");
    env.git(&repo, &["worktree", "add", "-q", wt.to_str().unwrap(), "-b", "f"]);
    let rv = env.doc_review(&wt, "a.md", "a\n");
    env.git(&repo, &["worktree", "remove", "--force", wt.to_str().unwrap()]);
    env.now_ms = Some(t0 + 10 * 86_400_000);
    assert!(env.trv(&["--as", "reviewer", "prune"]).ok()["removed"].as_array().unwrap().is_empty());
    env.now_ms = Some(t0 + 31 * 86_400_000);
    let p = env.trv(&["--as", "reviewer", "prune"]).ok();
    assert_eq!(p["removed"][0]["id"], rv.as_str());
    assert_eq!(p["removed"][0]["reason"], "orphaned");
}

// ---------- code review ----------

fn code_repo(env: &Env) -> (std::path::PathBuf, String) {
    let repo = env.repo("r");
    env.git(&repo, &["checkout", "-qb", "feature"]);
    env.commit(&repo, "src/lib.rs", "fn a() {}\nfn b() {}\nfn c() {}\n", "add lib");
    env.commit(&repo, "src/lib.rs", "fn a() {}\nfn b() { todo!() }\nfn c() {}\nfn d() {}\n", "fill b");
    let rv = env.trv_at(&repo, &["review", "create", "--base", "main"]).ok()["id"].as_str().unwrap().to_string();
    (repo, rv)
}

fn commits(env: &Env, rv: &str) -> Vec<Value> {
    env.trv(&["review", "show", rv]).ok()["commits"].as_array().unwrap().clone()
}

#[test]
fn code_review_lists_commits_and_checks_lines_against_hunks() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let cs = commits(&env, &rv);
    assert_eq!(cs.iter().map(|c| c["subject"].as_str().unwrap()).collect::<Vec<_>>(), ["add lib", "fill b"]);
    let sha = cs[1]["sha"].as_str().unwrap().to_string();
    let s = env.trv(&["review", "show", &rv, "--sha", &sha[..7]]).ok();
    let d = &s["commits"][1]["diff"][0];
    assert_eq!(d["path"], "src/lib.rs");
    assert!(s["commits"][0].get("diff").is_none());
    let lines: Vec<String> = d["hunks"][0]["lines"].as_array().unwrap().iter().map(|l| format!("{}{}", l["kind"].as_str().unwrap(), l["text"].as_str().unwrap())).collect();
    assert!(lines.contains(&"delfn b() {}".to_string()) && lines.contains(&"addfn b() { todo!() }".to_string()), "{lines:?}");

    let t = env.trv_at(&repo, &["thread", "add", "--sha", &sha[..7], "--file", "src/lib.rs", "--side", "new", "--lines", "2-2", "--severity", "blocking", "--body", "todo!"]).ok();
    assert_eq!(t["thread"]["anchor"]["quote"], "fn b() { todo!() }");
    env.trv(&["thread", "add", &rv, "--sha", &sha[..7], "--file", "src/lib.rs", "--side", "old", "--lines", "2-2", "--body", "old side"]).ok();
    let e = env.trv(&["thread", "add", &rv, "--sha", &sha[..7], "--file", "src/lib.rs", "--side", "new", "--lines", "9-9", "--body", "x"]).fails(2);
    assert!(e["hint"].as_str().unwrap().contains("--sha"));
    env.trv(&["thread", "add", &rv, "--sha", &sha[..7], "--file", "src/lib.rs", "--side", "old", "--lines", "4-4", "--body", "x"]).fails(2);
    env.trv(&["thread", "add", &rv, "--sha", "ffffffff", "--file", "src/lib.rs", "--body", "x"]).fails(4);
}

#[test]
fn rebase_with_reword_moves_threads_and_viewed_marks() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let sha = commits(&env, &rv)[1]["sha"].as_str().unwrap().to_string();
    env.trv(&["thread", "add", &rv, "--sha", &sha, "--file", "src/lib.rs", "--side", "new", "--lines", "2-2", "--body", "x"]).ok();
    env.trv(&["--as", "reviewer", "viewed", "set", &rv, "--sha", &sha, "--all"]).ok();
    // Reword the last commit and add an unrelated commit on main, then rebase.
    env.git(&repo, &["commit", "--amend", "-qm", "fill b (reworded)"]);
    env.git(&repo, &["checkout", "-q", "main"]);
    env.commit(&repo, "other.txt", "x\n", "main moves");
    env.git(&repo, &["checkout", "-q", "feature"]);
    env.git(&repo, &["rebase", "-q", "main"]);
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    let new_sha = s["commits"][1]["sha"].as_str().unwrap();
    assert_ne!(new_sha, sha);
    assert_eq!(s["threads"][0]["anchor"]["sha"], new_sha);
    assert_eq!(s["threads"][0]["outdated"], false);
    assert_eq!(s["commits"][1]["files"][0]["viewed"], true, "same patch keeps the mark");
}

#[test]
fn rebase_that_edits_the_anchored_line_makes_the_thread_outdated() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let sha = commits(&env, &rv)[1]["sha"].as_str().unwrap().to_string();
    env.trv(&["thread", "add", &rv, "--sha", &sha, "--file", "src/lib.rs", "--side", "new", "--lines", "2-2", "--body", "x"]).ok();
    env.trv(&["thread", "add", &rv, "--sha", &sha, "--file", "src/lib.rs", "--side", "new", "--lines", "4-4", "--body", "y"]).ok();
    std::fs::write(repo.join("src/lib.rs"), "fn a() {}\nfn b() { 42 }\nfn c() {}\nfn d() {}\n").unwrap();
    env.git(&repo, &["commit", "-qa", "--amend", "--no-edit"]);
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    let new_sha = s["commits"][1]["sha"].as_str().unwrap();
    let c1 = s["threads"].as_array().unwrap().iter().find(|t| t["id"] == "c1").unwrap();
    let c2 = s["threads"].as_array().unwrap().iter().find(|t| t["id"] == "c2").unwrap();
    assert_eq!((c1["outdated"].clone(), c1["anchor"]["sha"].clone()), (Value::from(true), Value::from(sha.as_str())), "keeps its old sha");
    assert_eq!((c2["outdated"].clone(), c2["anchor"]["sha"].clone()), (Value::from(false), Value::from(new_sha)), "unchanged line moves");
}

#[test]
fn new_commit_is_listed_and_rebase_works_in_a_linked_worktree() {
    let env = Env::new();
    let repo = env.repo("r");
    let wt = env.cwd.join("wt");
    env.git(&repo, &["worktree", "add", "-q", wt.to_str().unwrap(), "-b", "feature"]);
    let sha = env.commit(&wt, "f.txt", "a\nb\nc\n", "one");
    let rv = env.trv_at(&wt, &["review", "create", "--base", "main"]).ok()["id"].as_str().unwrap().to_string();
    env.trv(&["thread", "add", &rv, "--sha", &sha, "--file", "f.txt", "--side", "new", "--lines", "2-3", "--body", "x"]).ok();
    env.commit(&wt, "g.txt", "g\n", "two");
    assert_eq!(env.trv(&["review", "show", &rv, "--refresh"]).ok()["commits"].as_array().unwrap().len(), 2);
    env.commit(&repo, "main.txt", "m\n", "main moves");
    env.git(&wt, &["rebase", "-q", "main"]);
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!(s["commits"].as_array().unwrap().len(), 2);
    assert_eq!(s["threads"][0]["anchor"]["sha"], s["commits"][0]["sha"]);
    assert_eq!(s["threads"][0]["outdated"], false);
    assert_eq!(env.git(&wt, &["status", "--porcelain"]), "");
}

#[test]
fn root_and_merge_commit_diffs() {
    let env = Env::new();
    let dir = env.cwd.join("fresh");
    std::fs::create_dir_all(&dir).unwrap();
    env.git(&dir, &["init", "-q", "-b", "main"]);
    let root = env.commit(&dir, "a.txt", "1\n2\n", "root");
    env.git(&dir, &["checkout", "-qb", "side"]);
    env.commit(&dir, "b.txt", "side\n", "side work");
    env.git(&dir, &["checkout", "-q", "main"]);
    env.commit(&dir, "a.txt", "1\n2\n3\n", "main work");
    env.git(&dir, &["merge", "-q", "--no-ff", "-m", "merge side", "side"]);
    let rv = env.trv_at(&dir, &["review", "create", "--base", &root, "--head", "main"]).ok()["id"].as_str().unwrap().to_string();
    let cs = commits(&env, &rv);
    let merge = cs.iter().find(|c| c["subject"] == "merge side").unwrap();
    let files: Vec<&str> = merge["files"].as_array().unwrap().iter().map(|f| f["path"].as_str().unwrap()).collect();
    assert_eq!(files, ["b.txt"], "a merge diffs against its first parent");

    // A review whose base has no merge base with head includes the root commit.
    let orphan_rv = env.trv_at(&dir, &["review", "create", "--base", "side", "--head", root.as_str()]).ok()["id"].as_str().unwrap().to_string();
    let s = env.trv(&["review", "show", &orphan_rv]).ok();
    assert!(s["commits"].as_array().unwrap().is_empty(), "root is an ancestor of side: nothing to review");
    let s = env.trv_at(&dir, &["review", "create", "--base", &root, "--head", "side"]).ok();
    let rv2 = s["id"].as_str().unwrap().to_string();
    let sha = env.git(&dir, &["rev-parse", "side"]);
    let d = env.trv(&["review", "show", &rv2, "--sha", &sha]).ok();
    assert_eq!(d["commits"][0]["diff"][0]["status"], "added");
    let fresh = env.cwd.join("solo");
    std::fs::create_dir_all(&fresh).unwrap();
    env.git(&fresh, &["init", "-q", "-b", "main"]);
    let only = env.commit(&fresh, "z.txt", "z\n", "only");
    env.git(&fresh, &["checkout", "-q", "--orphan", "empty"]);
    env.git(&fresh, &["rm", "-rfq", "."]);
    env.git(&fresh, &["commit", "-q", "--allow-empty", "-m", "empty root"]);
    env.git(&fresh, &["checkout", "-q", "main"]);
    let r = env.trv_at(&fresh, &["review", "create", "--base", "empty", "--head", "main"]).ok();
    let rv3 = r["id"].as_str().unwrap().to_string();
    let d = env.trv(&["review", "show", &rv3, "--sha", &only]).ok();
    assert_eq!(d["commits"][0]["diff"][0]["hunks"][0]["lines"][0]["text"], "z", "root commit diffs against the empty tree");
}

#[test]
fn missing_origin_head_needs_base() {
    let env = Env::new();
    let repo = env.repo("r");
    let e = env.trv_at(&repo, &["review", "create"]).fails(2);
    assert!(e["hint"].as_str().unwrap().contains("--base"));
    env.trv_at(&repo, &["config", "set", "review.default_base", "main"]).ok();
    let r = env.trv_at(&repo, &["review", "create"]).ok();
    assert_eq!((r["review"]["base"].clone(), r["review"]["head"].clone()), (Value::from("main"), Value::from("main")));
    env.git(&repo, &["checkout", "-q", "--detach"]);
    let r = env.trv_at(&repo, &["review", "create", "--base", "main"]).ok();
    assert_eq!(r["review"]["head"].as_str().unwrap().len(), 40, "detached head stores the sha");
}
