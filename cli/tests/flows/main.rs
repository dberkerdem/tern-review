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
fn outside_git_works_unless_turned_off() {
    let env = Env::new();
    let dir = env.cwd.join("notes");
    std::fs::create_dir_all(dir.join("sub")).unwrap();
    std::fs::write(dir.join("a.md"), "a\n").unwrap();
    std::fs::write(dir.join("sub/b.md"), "b\n").unwrap();
    let r = env.trv_at(&dir, &["review", "create", "--doc", "a.md", "--doc", "sub/b.md"]).ok();
    assert_eq!(r["review"]["root"], dir.to_str().unwrap());
    let s = env.trv(&["review", "show", r["id"].as_str().unwrap()]).ok();
    let paths: Vec<&str> = s["documents"].as_array().unwrap().iter().map(|d| d["path"].as_str().unwrap()).collect();
    assert_eq!(paths, ["a.md", "sub/b.md"]);
    env.trv(&["config", "set", "docs.outside_git", "false"]).ok();
    env.trv_at(&dir, &["review", "create", "--doc", "a.md"]).fails(2);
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
fn show_refresh_matches_plain_show_across_scopes() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    std::fs::write(repo.join("work.txt"), "work\n").unwrap();
    std::fs::write(repo.join("staged.txt"), "staged\n").unwrap();
    env.git(&repo, &["add", "staged.txt"]);
    std::fs::write(repo.join("src/lib.rs"), "fn a() {}\nfn b() { todo!() }\nfn c() {}\nfn d() {}\n// work\n").unwrap();
    let sha = commits(&env, &rv)[1]["sha"].as_str().unwrap()[..7].to_string();
    let scopes: Vec<Vec<String>> = vec![
        vec![],
        vec!["--combined".into()],
        vec!["--sha".into(), sha],
        vec!["--working-tree".into()],
        vec!["--working-tree".into(), "--full-file".into()],
    ];
    for scope in scopes {
        let mut args = vec!["review", "show", &rv];
        args.extend(scope.iter().map(String::as_str));
        env.trv(&["review", "refresh", &rv]).ok();
        let plain = env.trv(&args).ok();
        args.push("--refresh");
        let refreshed = env.trv(&args).ok();
        assert_eq!(plain, refreshed, "scope {scope:?}");
    }
}

#[cfg(unix)]
fn git_on_path() -> std::path::PathBuf {
    std::env::var("PATH")
        .unwrap_or_default()
        .split(':')
        .map(|dir| std::path::Path::new(dir).join("git"))
        .find(|path| path.is_file())
        .expect("git on PATH")
}

#[cfg(unix)]
fn trigger_during_refresh(env: &mut Env, repo: &std::path::Path, pattern: &str, mutation: &str) {
    use std::os::unix::fs::PermissionsExt;
    let bin = env.root().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let marker = env.root().join("triggered");
    let real = git_on_path();
    let script = bin.join("git");
    std::fs::write(
        &script,
        format!(
            r#"#!/bin/sh
set -e
git='{real}'
"$git" "$@"
case " $* " in
  {pattern})
    if [ ! -e '{marker}' ]; then
      touch '{marker}'
      cd '{root}'
      {mutation}
    fi ;;
esac
"#,
            real = real.display(), marker = marker.display(), root = repo.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    env.extra_env.push(("PATH".into(), format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default())));
}

#[cfg(unix)]
#[test]
fn a_commit_during_refresh_uses_one_snapshot() {
    for pattern in [r#"*" merge-base "*"#, r#"*" log "*--reverse*"#] {
        let mut env = Env::new();
        let (repo, rv) = code_repo(&env);
        trigger_during_refresh(
            &mut env, &repo, pattern,
            r#"echo late >late.txt && "$git" add late.txt && "$git" -c user.name=t -c user.email=t@example.com commit -qm late"#,
        );
        let s = env.trv(&["review", "show", &rv, "--refresh", "--combined"]).ok();
        assert!(repo.join("late.txt").is_file(), "the trigger commit must have landed");
        assert_eq!(s["commits"].as_array().unwrap().len(), 3);
        assert!(s["combined_files"].as_array().unwrap().iter().any(|f| f["path"] == "late.txt"));
        assert!(s["working_files"].as_array().unwrap().is_empty(), "the late commit is not an uncommitted change");
    }
}

#[cfg(unix)]
#[test]
fn a_checkout_during_refresh_uses_one_snapshot() {
    let mut env = Env::new();
    let (repo, rv) = code_repo(&env);
    env.git(&repo, &["checkout", "-q", "main"]);
    env.git(&repo, &["checkout", "-qb", "other"]);
    env.commit(&repo, "other.txt", "other\n", "other");
    env.git(&repo, &["checkout", "-q", "feature"]);
    trigger_during_refresh(&mut env, &repo, r#"*" log "*--reverse*"#, r#""$git" checkout -q other"#);
    let s = env.trv(&["review", "show", &rv, "--refresh", "--working-tree"]).ok();
    assert_eq!(env.git(&repo, &["rev-parse", "--abbrev-ref", "HEAD"]), "other", "the trigger checkout must have landed");
    assert_eq!(s["commits"].as_array().unwrap().len(), 2);
    let combined: Vec<&str> = s["combined_files"].as_array().unwrap().iter().map(|f| f["path"].as_str().unwrap()).collect();
    assert!(combined.contains(&"src/lib.rs"), "{combined:?}");
    assert!(s["working_files"].as_array().unwrap().is_empty(), "the new checkout is clean");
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

#[test]
fn combined_diff_show_stats_and_validation() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let sha = commits(&env, &rv)[1]["sha"].as_str().unwrap().to_string();

    // Default show includes combined_files with additions/deletions, omits combined_diff.
    let s = env.trv(&["review", "show", &rv]).ok();
    assert!(s.get("combined_diff").is_none());
    let cf = s["combined_files"].as_array().unwrap();
    assert_eq!(cf.len(), 1);
    assert_eq!(cf[0]["path"], "src/lib.rs");
    assert_eq!(cf[0]["additions"], 4);
    assert_eq!(cf[0]["deletions"], 0);
    assert_eq!(cf[0]["viewed"], false);
    assert_eq!(s["commits"][1]["files"][0]["additions"], 2);
    assert_eq!(s["commits"][1]["files"][0]["deletions"], 1);

    // --combined includes combined_diff.
    let c = env.trv(&["review", "show", &rv, "--combined"]).ok();
    let cd = c["combined_diff"].as_array().unwrap();
    assert_eq!(cd.len(), 1);
    assert_eq!(cd[0]["path"], "src/lib.rs");
    assert_eq!(cd[0]["hunks"][0]["lines"].as_array().unwrap().len(), 4);

    // --combined and --sha are mutually exclusive (exit 2).
    env.trv(&["review", "show", &rv, "--combined", "--sha", &sha[..7]]).fails(2);

    // --combined on a doc review is exit 2.
    let doc_rv = env.doc_review(&repo, "notes.md", "# Notes\n");
    env.trv(&["review", "show", &doc_rv, "--combined"]).fails(2);
}

fn full_file_repo(env: &Env) -> (std::path::PathBuf, String, String) {
    let repo = env.repo("r");
    let text = (1..=60).map(|i| format!("line {i}\n")).collect::<String>();
    std::fs::write(repo.join("work.txt"), &text).unwrap();
    env.commit(&repo, "old.txt", &text, "base");
    env.git(&repo, &["checkout", "-qb", "feature"]);
    env.git(&repo, &["mv", "old.txt", "new.txt"]);
    std::fs::write(repo.join("extra.txt"), "extra\n").unwrap();
    let changed = text.replace("line 30\n", "changed\n");
    let sha = env.commit(&repo, "new.txt", &changed, "edit and rename");
    std::fs::write(repo.join("work.txt"), &changed).unwrap();
    std::fs::write(repo.join("untracked.txt"), "untracked\n").unwrap();
    let rv = env.trv_at(&repo, &["review", "create", "--base", "main"]).ok()["id"].as_str().unwrap().to_string();
    (repo, rv, sha)
}

#[test]
fn full_file_diff_keeps_file_lists_stats_and_viewed_marks() {
    let env = Env::new();
    let (_, rv, sha) = full_file_repo(&env);
    for (scope, file, list, diff) in [
        (&["--combined"][..], "new.txt", "combined_files", "combined_diff"),
        (&["--sha", &sha][..], "new.txt", "files", "diff"),
        (&["--working-tree"][..], "work.txt", "working_files", "working_diff"),
    ] {
        let mark_scope = if scope[0] == "--combined" { &[][..] } else { scope };
        env.trv(&[&["--as", "reviewer", "viewed", "set", &rv, "--file", file][..], mark_scope].concat()).ok();
        let mut args = vec!["review", "show", &rv, "--file", file];
        args.extend_from_slice(scope);
        let normal = env.trv(&args).ok();
        args.push("--full-file");
        let full = env.trv(&args).ok();
        let (normal, full) = if scope[0] == "--sha" {
            (&normal["commits"][0], &full["commits"][0])
        } else {
            (&normal, &full)
        };
        assert_eq!(normal[diff].as_array().unwrap().len(), 1);
        assert_eq!(normal[diff][0]["hunks"][0]["new_start"], 27);
        assert_eq!(full[list], normal[list]);
        let files = full[list].as_array().unwrap();
        assert_eq!(files.len(), 2);
        let marked = files.iter().find(|f| f["path"] == file).unwrap();
        assert_eq!(marked["viewed"], true);
        assert_eq!(marked["additions"], 1);
        assert_eq!(marked["deletions"], 1);
        assert_eq!(full[diff].as_array().unwrap().len(), 1);
        let d = &full[diff][0];
        assert_eq!(d["path"], file);
        if file == "new.txt" {
            assert_eq!(d["old_path"], "old.txt");
        }
        let lines = d["hunks"][0]["lines"].as_array().unwrap();
        assert_eq!(lines[0]["text"], "line 1");
        assert_eq!(lines[0]["old"], 1);
        assert_eq!(lines[0]["new"], 1);
        assert_eq!(lines[29]["kind"], "del");
        assert_eq!(lines[30]["text"], "changed");
        assert_eq!(lines.last().unwrap()["text"], "line 60");
    }
    let untracked = env.trv(&["review", "show", &rv, "--working-tree", "--full-file", "--file", "untracked.txt"]).ok();
    assert_eq!(untracked["working_diff"].as_array().unwrap().len(), 1);
    assert_eq!(untracked["working_diff"][0]["hunks"][0]["lines"][0]["text"], "untracked");
    let all = env.trv(&["review", "show", &rv, "--combined", "--full-file"]).ok();
    assert_eq!(all["combined_diff"].as_array().unwrap().len(), 2);
    let marks = env.trv(&["viewed", "list", &rv]).ok();
    assert_eq!(marks["marks"].as_array().unwrap().len(), 3);
    assert!(marks["marks"].as_array().unwrap().iter().all(|m| m["viewed"] == true));
}

#[cfg(unix)]
#[test]
fn refresh_save_between_working_reads_keeps_the_anchor_and_diff_together() {
    let before_full = r#"*" ls-files "*"#;
    for (pattern, scope, expected_line) in [
        (before_full, &[][..], 1),
        (before_full, &["--full-file"], 1),
        (before_full, &["--full-file", "--file", "work.txt"], 1),
        // Once both diffs are in memory, relocation must not read the file again.
        ("*-U999999*", &["--full-file"], 21),
    ] {
        let mut env = Env::new();
        let (repo, rv, _) = full_file_repo(&env);
        env.trv(&[
            "thread", "add", &rv, "--working-tree", "--full-file", "--file", "work.txt", "--side", "new", "--lines", "21-21", "--body",
            "context",
        ])
        .ok();
        trigger_during_refresh(&mut env, &repo, pattern, "tail -n +21 work.txt >saved && mv saved work.txt");
        let mut args = vec!["review", "show", &rv, "--refresh", "--working-tree"];
        args.extend_from_slice(scope);
        let show = env.trv(&args).ok();
        assert!(env.root().join("triggered").exists());
        let anchor = &show["threads"][0]["anchor"];
        assert_eq!(anchor["line_start"], expected_line);
        let file = show["working_diff"].as_array().unwrap().iter().find(|f| f["path"] == "work.txt").unwrap();
        let line = file["hunks"][0]["lines"].as_array().unwrap().iter()
            .find(|l| l["new"] == anchor["line_start"]).expect("the note must point into the returned diff");
        assert_eq!(line["text"], anchor["quote"]);
        assert_eq!(env.trv(&["review", "show", &rv]).ok()["threads"][0]["anchor"], *anchor);
    }
}

fn check_working_scopes(env: &Env, rv: &str) {
    for scope in [
        &[][..],
        &["--working-tree"],
        &["--working-tree", "--file", "work.txt"],
        &["--working-tree", "--full-file"],
        &["--working-tree", "--file", "work.txt", "--full-file"],
    ] {
        let mut args = vec!["review", "show", rv];
        args.extend_from_slice(scope);
        let plain = env.trv(&args).ok();
        args.push("--refresh");
        assert_eq!(env.trv(&args).ok(), plain, "scope {scope:?}");
    }
}

#[cfg(unix)]
#[test]
fn refresh_keeps_both_records_of_a_working_tree_type_change() {
    let env = Env::new();
    let (repo, rv, _) = full_file_repo(&env);
    env.trv(&["thread", "add", &rv, "--working-tree", "--file", "work.txt", "--side", "new", "--lines", "30-30", "--body", "note"]).ok();
    let work = repo.join("work.txt");
    std::fs::remove_file(&work).unwrap();
    std::os::unix::fs::symlink("new.txt", &work).unwrap();
    env.trv(&["review", "refresh", &rv]).ok();
    let shown = env.trv(&["review", "show", &rv, "--working-tree", "--file", "work.txt", "--refresh"]).ok();
    assert_eq!(shown["threads"][0]["outdated"], true);
    assert_eq!(shown["working_diff"][0]["status"], "deleted");
    assert_eq!(shown["working_diff"][1]["status"], "added");
    check_working_scopes(&env, &rv);
}

#[test]
fn refresh_resolves_a_rename_before_filtering_the_old_path() {
    let env = Env::new();
    let (repo, rv, _) = full_file_repo(&env);
    for side in ["new", "old"] {
        env.trv(&["thread", "add", &rv, "--working-tree", "--file", "work.txt", "--side", side, "--lines", "30-30", "--body", "note"]).ok();
    }
    env.git(&repo, &["mv", "work.txt", "zafter.txt"]);
    std::fs::write(repo.join("work.txt"), "replacement\n").unwrap();
    env.trv(&["review", "refresh", &rv]).ok();
    check_working_scopes(&env, &rv);
}

#[cfg(unix)]
#[test]
fn refresh_full_file_limits_the_read_to_both_names_of_a_rename() {
    let mut env = Env::new();
    let (repo, rv, _) = full_file_repo(&env);
    env.git(&repo, &["mv", "work.txt", "renamed.txt"]);
    trigger_during_refresh(&mut env, &repo, "*-U999999*", r#"echo "$*" >.git/full-args"#);
    let s = env.trv(&["review", "show", &rv, "--refresh", "--working-tree", "--full-file", "--file", "work.txt"]).ok();
    assert_eq!(s["working_diff"][0]["path"], "renamed.txt");
    assert_eq!(s["working_diff"][0]["old_path"], "work.txt");
    let args = std::fs::read_to_string(repo.join(".git/full-args")).unwrap();
    assert!(args.trim().ends_with("-- work.txt renamed.txt"), "{args}");
}

#[test]
fn full_file_threads_relocate_outside_standard_hunks() {
    let env = Env::new();
    let (repo, rv, sha) = full_file_repo(&env);
    for (scope, file, side) in [
        (&[][..], "new.txt", "new"),
        (&["--sha", &sha][..], "old.txt", "old"),
        (&["--working-tree"][..], "work.txt", "new"),
    ] {
        let mut args = vec!["thread", "add", &rv, "--file", file, "--side", side, "--lines", "10-11", "--body", "context"];
        args.extend_from_slice(scope);
        env.trv(&args).fails(2);
        args.push("--full-file");
        let added = env.trv(&args).ok();
        assert_eq!(added["thread"]["anchor"]["quote"], "line 10\nline 11");
    }
    env.git(&repo, &["commit", "--amend", "-qm", "reword"]);
    let reworded = env.git(&repo, &["rev-parse", "HEAD"]);
    let work = repo.join("work.txt");
    let text = std::fs::read_to_string(&work).unwrap();
    std::fs::write(&work, format!("header\n{text}")).unwrap();
    env.trv(&["review", "refresh", &rv]).ok();
    let s = env.trv(&["review", "show", &rv]).ok();
    let threads = s["threads"].as_array().unwrap();
    assert_eq!(threads.len(), 3);
    assert!(threads.iter().all(|t| t["outdated"] == false));
    assert_eq!(threads[1]["anchor"]["sha"], reworded);
    assert_eq!(threads[2]["anchor"]["line_start"], 11);
    assert_eq!(threads[2]["anchor"]["line_end"], 12);
}

#[test]
fn full_file_options_require_a_code_diff() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let doc = env.doc_review(&repo, "notes.md", "# Notes\n");
    for flags in [&["--full-file"][..], &["--file", "notes.md"][..]] {
        env.trv(&[&["review", "show", &rv][..], flags].concat()).fails(2);
        env.trv(&[&["review", "show", &doc, "--combined"][..], flags].concat()).fails(2);
    }
    env.trv(&["thread", "add", &doc, "--file", "notes.md", "--full-file", "--body", "bad"]).fails(2);
}

#[test]
fn combined_diff_thread_add_relocate_outdated_and_apply() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);

    // Reject out-of-hunk lines with exit 2 and --combined hint.
    let e = env
        .trv(&["thread", "add", &rv, "--file", "src/lib.rs", "--side", "new", "--lines", "9-9", "--body", "out"])
        .fails(2);
    assert!(e["hint"].as_str().unwrap().contains("--combined"));

    // Add combined-diff thread (no --sha) with a suggestion.
    let t = env
        .trv_at(
            &repo,
            &[
                "thread",
                "add",
                "--file",
                "src/lib.rs",
                "--side",
                "new",
                "--lines",
                "2-2",
                "--suggestion",
                "fn b() { 42 }",
                "--body",
                "implement b",
            ],
        )
        .ok();
    assert!(t["thread"]["anchor"]["sha"].is_null());
    assert_eq!(t["thread"]["anchor"]["quote"], "fn b() { todo!() }");
    assert_eq!(t["thread"]["anchor"]["line_start"], 2);
    assert_eq!(t["thread"]["anchor"]["line_end"], 2);

    // A new commit shifts lines down: refresh relocates the combined thread.
    env.commit(
        &repo,
        "src/lib.rs",
        "// header\nfn a() {}\nfn b() { todo!() }\nfn c() {}\nfn d() {}\n",
        "add header",
    );
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!(s["threads"][0]["anchor"]["line_start"], 3);
    assert_eq!(s["threads"][0]["anchor"]["line_end"], 3);
    assert_eq!(s["threads"][0]["outdated"], false);

    // Apply suggestion on the combined thread (sha: None) edits working tree.
    let applied = env.trv(&["--as", "reviewer", "thread", "apply", &rv, "c1"]).ok();
    assert!(applied["thread"]["applied_at"].is_string());
    let disk = std::fs::read_to_string(repo.join("src/lib.rs")).unwrap();
    assert!(disk.contains("fn b() { 42 }"));

    // Commit the edit: anchored quote is gone -> refresh marks thread outdated.
    env.git(&repo, &["commit", "-qam", "apply b"]);
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!(s["threads"][0]["outdated"], true);

    // Bring the quote back: refresh clears outdated.
    env.commit(
        &repo,
        "src/lib.rs",
        "// header\nfn a() {}\nfn b() { todo!() }\nfn c() {}\nfn d() {}\n",
        "revert b",
    );
    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!(s["threads"][0]["outdated"], false);
    assert_eq!(s["threads"][0]["anchor"]["line_start"], 3);
}

#[test]
fn combined_diff_viewed_marks_and_since_last_look() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let sha1 = commits(&env, &rv)[0]["sha"].as_str().unwrap().to_string();

    // Mark combined diff file viewed (no --sha) and also a commit file viewed (with --sha).
    let set = env.trv(&["--as", "reviewer", "viewed", "set", &rv, "--file", "src/lib.rs"]).ok();
    assert!(set["sha"].is_null());
    env.trv(&["--as", "reviewer", "viewed", "set", &rv, "--file", "src/lib.rs", "--sha", &sha1[..7]]).ok();

    let s = env.trv(&["review", "show", &rv]).ok();
    assert_eq!(s["combined_files"][0]["viewed"], true);

    // viewed list shows both combined (sha: null) and commit marks; --sha filters.
    let vl = env.trv(&["viewed", "list", &rv]).ok();
    assert_eq!(vl["marks"].as_array().unwrap().len(), 2);
    assert!(vl["marks"].as_array().unwrap().iter().any(|m| m["sha"].is_null() && m["viewed"] == true));
    let vl_sha = env.trv(&["viewed", "list", &rv, "--sha", &sha1[..7]]).ok();
    assert_eq!(vl_sha["marks"].as_array().unwrap().len(), 1);
    assert_eq!(vl_sha["marks"][0]["sha"], sha1);

    // Record last look, then add a new commit touching another file and src/lib.rs.
    env.trv(&["--as", "reviewer", "review", "seen", &rv]).ok();
    env.commit(&repo, "src/extra.rs", "pub fn e() {}\n", "add extra");
    let s = env.trv(&["review", "show", &rv, "--refresh", "--combined", "--since-last-look"]).ok();
    let cf = s["combined_files"].as_array().unwrap();
    assert_eq!(cf.len(), 1);
    assert_eq!(cf[0]["path"], "src/extra.rs");
    assert_eq!(s["combined_diff"].as_array().unwrap()[0]["path"], "src/extra.rs");

    // Full combined_files still has src/lib.rs viewed (unchanged by the extra commit).
    let full = env.trv(&["review", "show", &rv]).ok();
    let lib = full["combined_files"].as_array().unwrap().iter().find(|f| f["path"] == "src/lib.rs").unwrap();
    assert_eq!(lib["viewed"], true);

    // Modifying src/lib.rs in a new commit auto-clears its combined viewed mark.
    env.commit(&repo, "src/lib.rs", "fn a() {}\nfn b() { 1 }\nfn c() {}\nfn d() {}\n", "edit lib");
    let after = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    let lib = after["combined_files"].as_array().unwrap().iter().find(|f| f["path"] == "src/lib.rs").unwrap();
    assert_eq!(lib["viewed"], false);

    // Unset combined viewed mark works cleanly.
    let unset = env.trv(&["--as", "reviewer", "viewed", "unset", &rv, "--all"]).ok();
    assert!(unset["sha"].is_null());
}

#[test]
fn working_tree_show_stats_untracked_and_validation() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let sha = commits(&env, &rv)[1]["sha"].as_str().unwrap().to_string();

    // Clean working tree: working_files is empty, working_diff is omitted.
    let clean = env.trv(&["review", "show", &rv]).ok();
    assert_eq!(clean["working_files"].as_array().unwrap().len(), 0);
    assert!(clean.get("working_diff").is_none());

    // 1. Unstaged modification to tracked file.
    std::fs::write(repo.join("src/lib.rs"), "fn a() {}\nfn b() { 1 }\nfn c() {}\nfn d() {}\nfn e() {}\n").unwrap();
    // 2. Staged new file.
    std::fs::write(repo.join("src/staged.rs"), "pub fn staged() {}\n").unwrap();
    env.git(&repo, &["add", "src/staged.rs"]);
    // 3. Untracked text file.
    std::fs::write(repo.join("src/untracked.rs"), "fn u1() {}\nfn u2() {}\n").unwrap();
    // 4. Untracked binary file (NUL byte) and media file.
    std::fs::write(repo.join("assets.bin"), b"\x00\x01\x02binary").unwrap();
    std::fs::write(repo.join("shot.png"), b"not-a-real-png-but-media-ext").unwrap();

    let s = env.trv(&["review", "show", &rv, "--working-tree"]).ok();
    let wf = s["working_files"].as_array().unwrap();
    let paths: Vec<&str> = wf.iter().map(|f| f["path"].as_str().unwrap()).collect();
    assert_eq!(paths, vec!["assets.bin", "shot.png", "src/lib.rs", "src/staged.rs", "src/untracked.rs"]);

    // Verify stats and hunks.
    let wd = s["working_diff"].as_array().unwrap();
    let by_path = |p: &str| wd.iter().find(|f| f["path"] == p).unwrap();
    let file_stat = |p: &str| wf.iter().find(|f| f["path"] == p).unwrap();

    assert_eq!(file_stat("src/lib.rs")["additions"], 2);
    assert_eq!(file_stat("src/lib.rs")["deletions"], 1);
    assert_eq!(file_stat("src/lib.rs")["viewed"], false);

    assert_eq!(file_stat("src/staged.rs")["status"], "added");
    assert_eq!(file_stat("src/staged.rs")["additions"], 1);

    assert_eq!(file_stat("src/untracked.rs")["status"], "added");
    assert_eq!(file_stat("src/untracked.rs")["additions"], 2);
    assert_eq!(file_stat("src/untracked.rs")["deletions"], 0);
    let uh = &by_path("src/untracked.rs")["hunks"][0];
    assert_eq!(uh["old_start"], 0);
    assert_eq!(uh["old_lines"], 0);
    assert_eq!(uh["new_start"], 1);
    assert_eq!(uh["new_lines"], 2);
    assert_eq!(uh["lines"][0]["text"], "fn u1() {}");
    assert_eq!(uh["lines"][1]["new"], 2);

    assert_eq!(by_path("assets.bin")["status"], "added");
    assert_eq!(by_path("assets.bin")["hunks"].as_array().unwrap().len(), 0);
    assert_eq!(by_path("shot.png")["status"], "added");
    assert_eq!(by_path("shot.png")["hunks"].as_array().unwrap().len(), 0);

    // Mutually exclusive flags and doc review rejection (exit 2).
    env.trv(&["review", "show", &rv, "--working-tree", "--combined"]).fails(2);
    env.trv(&["review", "show", &rv, "--working-tree", "--sha", &sha[..7]]).fails(2);
    let doc_rv = env.doc_review(&repo, "notes.md", "# Notes\n");
    env.trv(&["review", "show", &doc_rv, "--working-tree"]).fails(2);
}

#[test]
fn working_tree_thread_add_relocate_and_survive_commit() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let sha = commits(&env, &rv)[1]["sha"].as_str().unwrap().to_string();

    // Modify tracked file and add untracked file.
    std::fs::write(repo.join("src/lib.rs"), "fn a() {}\nfn b() { todo!() }\nfn c() {}\nfn d() {}\nfn wip() {}\n").unwrap();
    std::fs::write(repo.join("src/new.rs"), "fn alpha() {}\nfn beta() {}\n").unwrap();

    // Validation: out-of-hunk lines -> exit 2 with --working-tree hint; conflicts -> exit 2.
    let e = env
        .trv(&["thread", "add", &rv, "--working-tree", "--file", "src/new.rs", "--side", "new", "--lines", "9-9", "--body", "out"])
        .fails(2);
    assert!(e["hint"].as_str().unwrap().contains("--working-tree"));
    env.trv(&["thread", "add", &rv, "--working-tree", "--sha", &sha[..7], "--file", "src/lib.rs", "--body", "x"]).fails(2);

    // Add working-tree threads on modified tracked line, untracked line, and file-level.
    let t1 = env
        .trv(&["thread", "add", &rv, "--working-tree", "--file", "src/lib.rs", "--side", "new", "--lines", "5-5", "--body", "check wip"])
        .ok();
    assert!(t1["thread"]["anchor"]["sha"].is_null());
    assert_eq!(t1["thread"]["anchor"]["quote"], "fn wip() {}");
    assert_eq!(t1["thread"]["anchor"]["line_start"], 5);

    let t2 = env
        .trv(&["thread", "add", &rv, "--working-tree", "--file", "src/new.rs", "--side", "new", "--lines", "2-2", "--body", "check beta"])
        .ok();
    assert!(t2["thread"]["anchor"]["sha"].is_null());
    assert_eq!(t2["thread"]["anchor"]["quote"], "fn beta() {}");
    assert_eq!(t2["thread"]["anchor"]["line_start"], 2);

    let t3 = env.trv(&["thread", "add", &rv, "--working-tree", "--file", "src/new.rs", "--body", "file note"]).ok();
    assert_eq!(t3["thread"]["anchor"]["kind"], "file");
    assert!(t3["thread"]["anchor"]["sha"].is_null());

    // Edit both files before committing (shift lines down) -> refresh relocates both threads.
    std::fs::write(
        repo.join("src/lib.rs"),
        "fn a() {}\nfn b() { todo!() }\nfn c() {}\nfn d() {}\n// comment\nfn wip() {}\n",
    )
    .unwrap();
    std::fs::write(repo.join("src/new.rs"), "// top\n// top2\nfn alpha() {}\nfn beta() {}\n").unwrap();

    let s = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    let c1 = s["threads"].as_array().unwrap().iter().find(|t| t["id"] == "c1").unwrap();
    let c2 = s["threads"].as_array().unwrap().iter().find(|t| t["id"] == "c2").unwrap();
    assert_eq!(c1["anchor"]["line_start"], 6);
    assert_eq!(c1["outdated"], false);
    assert_eq!(c2["anchor"]["line_start"], 4);
    assert_eq!(c2["outdated"], false);

    // Commit both files -> refresh keeps both threads anchored via combined_diff.
    env.git(&repo, &["add", "src/lib.rs", "src/new.rs"]);
    env.git(&repo, &["commit", "-qm", "commit wip and new"]);

    let after = env.trv(&["review", "show", &rv, "--refresh"]).ok();
    assert_eq!(after["working_files"].as_array().unwrap().len(), 0);
    let c1 = after["threads"].as_array().unwrap().iter().find(|t| t["id"] == "c1").unwrap();
    let c2 = after["threads"].as_array().unwrap().iter().find(|t| t["id"] == "c2").unwrap();
    assert_eq!(c1["anchor"]["line_start"], 6);
    assert_eq!(c1["outdated"], false);
    assert_eq!(c2["anchor"]["line_start"], 4);
    assert_eq!(c2["outdated"], false);

    // --working-tree is rejected on doc reviews (exit 2).
    let doc_rv = env.doc_review(&repo, "notes.md", "# Notes\n");
    env.trv(&["thread", "add", &doc_rv, "--working-tree", "--file", "notes.md", "--body", "x"]).fails(2);
}

#[test]
fn working_tree_viewed_set_unset_and_auto_clear() {
    let env = Env::new();
    let (repo, rv) = code_repo(&env);
    let sha = commits(&env, &rv)[0]["sha"].as_str().unwrap().to_string();

    std::fs::write(repo.join("src/lib.rs"), "fn a() {}\nfn b() { todo!() }\nfn c() {}\nfn d() {}\nfn w() {}\n").unwrap();
    std::fs::write(repo.join("src/untracked.rs"), "fn u() {}\n").unwrap();

    // Validation: conflicts with --sha and rejected on doc reviews (exit 2).
    env.trv(&["--as", "reviewer", "viewed", "set", &rv, "--working-tree", "--sha", &sha[..7], "--all"]).fails(2);
    let doc_rv = env.doc_review(&repo, "notes.md", "# Notes\n");
    env.trv(&["--as", "reviewer", "viewed", "set", &doc_rv, "--working-tree", "--all"]).fails(2);

    // Mark working-tree files viewed.
    let set = env.trv(&["--as", "reviewer", "viewed", "set", &rv, "--working-tree", "--file", "src/untracked.rs"]).ok();
    assert_eq!(set["sha"], "working-tree");

    let s = env.trv(&["review", "show", &rv]).ok();
    let wf = s["working_files"].as_array().unwrap();
    let u = wf.iter().find(|f| f["path"] == "src/untracked.rs").unwrap();
    let l = wf.iter().find(|f| f["path"] == "src/lib.rs").unwrap();
    assert_eq!(u["viewed"], true);
    assert_eq!(l["viewed"], false);

    // viewed list distinguishes working-tree marks with sha == "working-tree".
    let vl = env.trv(&["viewed", "list", &rv]).ok();
    assert_eq!(vl["marks"].as_array().unwrap().len(), 1);
    assert_eq!(vl["marks"][0]["sha"], "working-tree");
    assert_eq!(vl["marks"][0]["path"], "src/untracked.rs");
    assert_eq!(vl["marks"][0]["viewed"], true);

    // Modifying the working-tree file auto-clears viewed to false.
    std::fs::write(repo.join("src/untracked.rs"), "fn u() { 2 }\n").unwrap();
    let s2 = env.trv(&["review", "show", &rv]).ok();
    let u2 = s2["working_files"].as_array().unwrap().iter().find(|f| f["path"] == "src/untracked.rs").unwrap();
    assert_eq!(u2["viewed"], false);
    let vl2 = env.trv(&["viewed", "list", &rv]).ok();
    assert_eq!(vl2["marks"][0]["viewed"], false);

    // Unset working-tree marks cleanly.
    let unset = env.trv(&["--as", "reviewer", "viewed", "unset", &rv, "--working-tree", "--all"]).ok();
    assert_eq!(unset["sha"], "working-tree");
    let vl3 = env.trv(&["viewed", "list", &rv]).ok();
    assert_eq!(vl3["marks"].as_array().unwrap().len(), 0);
}
