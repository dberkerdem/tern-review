//! `trv watch` never loses or duplicates an event.

#[path = "../common/mod.rs"]
mod common;

use std::time::{Duration, Instant};

use common::*;

const S: Duration = Duration::from_secs(1);

fn kind(v: &serde_json::Value) -> String {
    match v["kind"].as_str().unwrap() {
        "event" => format!("event:{}", v["event"]["kind"].as_str().unwrap()),
        k => k.to_string(),
    }
}

#[test]
fn writer_in_another_process_gives_each_event_once_in_order() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let mut w = env.watch();
    w.send(&format!("watch {rv} --since 0"));
    let data = env.data.clone();
    let bin = trv_bin();
    let writer = std::thread::spawn(move || {
        for i in 0..50 {
            let st = std::process::Command::new(&bin)
                .env("TRV_DATA", &data)
                .args(["thread", "add", "rv_1", "--body", &format!("n{i}")])
                .output()
                .unwrap();
            assert!(st.status.success());
        }
    });
    let mut ids = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(30);
    while ids.len() < 50 && Instant::now() < deadline {
        if let Some(v) = w.next(Duration::from_secs(5)) {
            assert_eq!(kind(&v), "event:thread-added", "{v}");
            ids.push(v["event"]["id"].as_i64().unwrap());
        }
    }
    writer.join().unwrap();
    assert!(w.drain(Duration::from_millis(400)).is_empty(), "no extra lines");
    assert_eq!(ids.len(), 50);
    assert!(ids.windows(2).all(|p| p[0] < p[1]), "in order, no duplicates: {ids:?}");
}

#[test]
fn since_catches_up_after_a_restart() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    env.trv(&["thread", "add", &rv, "--body", "1"]).ok();
    let cursor = env.trv(&["review", "show", &rv]).ok()["cursor"].as_i64().unwrap();
    env.trv(&["thread", "add", &rv, "--body", "2"]).ok();
    env.trv(&["thread", "reply", &rv, "c1", "--outcome", "fixed", "--body", "r"]).ok();
    let mut w = env.watch();
    w.send(&format!("watch {rv} --since {cursor}"));
    let got: Vec<String> = (0..2).map(|_| kind(&w.next(S).expect("line"))).collect();
    assert_eq!(got, ["event:thread-added", "event:message-added"]);
    assert!(w.drain(Duration::from_millis(300)).is_empty());
}

#[test]
fn rename_on_save_gives_one_doc_changed() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "top\nfoo\n");
    env.trv(&["thread", "add", &rv, "--quote", "foo", "--body", "x"]).ok();
    let mut w = env.watch();
    w.send(&format!("watch {rv}"));
    std::thread::sleep(Duration::from_millis(300));
    let tmp = repo.join(".a.md.tmp");
    std::fs::write(&tmp, "new\ntop\nfoo\n").unwrap();
    std::fs::rename(&tmp, repo.join("a.md")).unwrap();
    let (line, before) = w.wait_for(Duration::from_secs(5), |v| v["kind"] == "doc-changed");
    assert_eq!(line["file"], "a.md");
    assert_eq!(before.iter().map(kind).collect::<Vec<_>>(), ["event:thread-updated"], "refresh events come first");
    let rest = w.drain(Duration::from_millis(500));
    assert!(rest.iter().all(|v| v["kind"] != "doc-changed"), "only one doc-changed: {rest:?}");
    let s = env.trv(&["review", "show", &rv]).ok();
    assert_eq!(s["threads"][0]["anchor"]["at"], 8);
}

fn config_watcher(env: &Env) -> Watcher {
    let mut w = env.watch();
    // A response proves the parent directory watches are registered.
    w.send("invalid");
    w.wait_for(Duration::from_secs(5), |v| v["kind"] == "watch-error");
    w
}

#[test]
fn config_changes_are_reported_without_a_watched_review() {
    let env = Env::new();
    let w = config_watcher(&env);
    env.trv(&["config", "set", "colors.blocking", "success"]).ok();
    let (line, _) = w.wait_for(Duration::from_secs(5), |v| v["kind"] == "config-changed");
    assert_eq!(kind(&line), "config-changed");
    assert!(w.drain(Duration::from_millis(300)).is_empty());
}

#[cfg(unix)]
#[test]
fn symlinked_config_reports_target_edits_and_replacements() {
    let env = Env::new();
    std::fs::create_dir_all(&env.data).unwrap();
    let target = env.cwd.join("settings.toml");
    std::fs::write(&target, "").unwrap();
    std::os::unix::fs::symlink(&target, env.data.join("config.toml")).unwrap();
    let w = config_watcher(&env);

    std::fs::write(&target, "[colors]\nblocking = 'info'\n").unwrap();
    w.wait_for(Duration::from_secs(5), |v| v["kind"] == "config-changed");
    let tmp = env.cwd.join("new.toml");
    std::fs::write(&tmp, "").unwrap();
    std::fs::rename(tmp, target).unwrap();
    w.wait_for(Duration::from_secs(5), |v| v["kind"] == "config-changed");
}

#[test]
fn closing_stdin_exits_within_a_second() {
    let env = Env::new();
    let mut w = env.watch();
    std::thread::sleep(Duration::from_millis(200));
    let t = Instant::now();
    w.close_stdin();
    loop {
        if let Some(st) = w.child.try_wait().unwrap() {
            assert!(st.success());
            break;
        }
        assert!(t.elapsed() < S, "watch did not exit within 1 s");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn bad_lines_and_unknown_reviews_report_watch_error_and_keep_running() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let mut w = env.watch();
    w.send("hello there");
    let e = w.next(S).unwrap();
    assert_eq!((e["kind"].as_str(), e["error_kind"].as_str()), (Some("watch-error"), Some("invalid")));
    w.send("watch rv_99 --since 0");
    let e = w.next(S).unwrap();
    assert_eq!((e["kind"].as_str(), e["error_kind"].as_str(), e["review"].as_str()), (Some("watch-error"), Some("not_found"), Some("rv_99")));
    w.send(&format!("watch {rv}"));
    std::thread::sleep(Duration::from_millis(200));
    env.trv(&["thread", "add", &rv, "--body", "x"]).ok();
    assert_eq!(kind(&w.next(Duration::from_secs(3)).unwrap()), "event:thread-added");
    w.send(&format!("unwatch {rv}"));
    std::thread::sleep(Duration::from_millis(200));
    env.trv(&["thread", "add", &rv, "--body", "y"]).ok();
    assert!(w.drain(Duration::from_millis(500)).is_empty());
}

#[test]
fn close_and_remove_are_reported() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let mut w = env.watch();
    w.send(&format!("watch {rv}"));
    std::thread::sleep(Duration::from_millis(200));
    env.trv(&["--as", "reviewer", "review", "close", &rv, "--state", "approved"]).ok();
    assert_eq!(kind(&w.next(Duration::from_secs(3)).unwrap()), "event:review-closed");
    env.trv(&["--as", "reviewer", "review", "rm", &rv]).ok();
    assert_eq!(kind(&w.next(Duration::from_secs(3)).unwrap()), "review-gone");
}

#[test]
fn commit_and_rebase_in_a_linked_worktree_give_commits_changed() {
    let env = Env::new();
    let repo = env.repo("r");
    let wt = env.cwd.join("wt");
    env.git(&repo, &["worktree", "add", "-q", wt.to_str().unwrap(), "-b", "feature"]);
    env.commit(&wt, "x.txt", "one\n", "first");
    let rv = env.trv_at(&wt, &["review", "create", "--base", "main"]).ok()["id"].as_str().unwrap().to_string();
    let mut w = env.watch();
    w.send(&format!("watch {rv}"));
    std::thread::sleep(Duration::from_millis(300));
    env.commit(&wt, "y.txt", "two\n", "second");
    let (_, before) = w.wait_for(Duration::from_secs(5), |v| v["kind"] == "commits-changed");
    assert!(before.iter().any(|v| kind(v) == "event:review-updated"), "{before:?}");
    let s = env.trv(&["review", "show", &rv]).ok();
    assert_eq!(s["commits"].as_array().unwrap().len(), 2);
    env.git(&wt, &["commit", "--amend", "-qm", "second, reworded"]);
    w.wait_for(Duration::from_secs(5), |v| v["kind"] == "commits-changed");
}
