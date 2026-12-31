//! Several writers never corrupt state or reuse ids.

#[path = "../common/mod.rs"]
mod common;

use std::process::{Command, Stdio};
use std::time::Duration;

use common::*;
use trv_store::rusqlite::Connection;

fn integrity(env: &Env) {
    let c = Connection::open(env.db()).unwrap();
    let ok: String = c.query_row("PRAGMA integrity_check", [], |r| r.get(0)).unwrap();
    assert_eq!(ok, "ok");
    let fk: i64 = c.query_row("SELECT count(*) FROM pragma_foreign_key_check", [], |r| r.get(0)).unwrap();
    assert_eq!(fk, 0);
    let orphans: i64 = c
        .query_row("SELECT count(*) FROM thread t WHERE NOT EXISTS (SELECT 1 FROM message m WHERE m.review_id = t.review_id AND m.thread_n = t.n)", [], |r| r.get(0))
        .unwrap();
    assert_eq!(orphans, 0, "every thread has its first message");
}

#[test]
fn parallel_thread_adds_get_unique_gapless_numbers() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let handles: Vec<_> = (0..8)
        .map(|p| {
            let bin = trv_bin();
            let data = env.data.clone();
            let rv = rv.clone();
            std::thread::spawn(move || {
                for i in 0..25 {
                    let o = Command::new(&bin)
                        .env("TRV_DATA", &data)
                        .args(["thread", "add", &rv, "--body", &format!("p{p} i{i}")])
                        .output()
                        .unwrap();
                    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }
    let l = env.trv(&["thread", "list", &rv]).ok();
    let mut ns: Vec<u32> = ids(&l, "threads").iter().map(|s| s[1..].parse().unwrap()).collect();
    ns.sort_unstable();
    assert_eq!(ns, (1..=200).collect::<Vec<_>>());
    integrity(&env);
}

#[test]
fn a_held_write_lock_gives_exit_3_after_busy_ms() {
    let mut env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let c = Connection::open(env.db()).unwrap();
    c.execute_batch("BEGIN IMMEDIATE").unwrap();
    env.extra_env.push(("TRV_LIMITS_BUSY_MS".into(), "200".into()));
    let t = std::time::Instant::now();
    let e = env.trv(&["thread", "add", &rv, "--body", "x"]).fails(3);
    assert_eq!(e["kind"], "busy");
    assert!(t.elapsed() < Duration::from_secs(5));
    c.execute_batch("ROLLBACK").unwrap();
    env.trv(&["thread", "add", &rv, "--body", "x"]).ok();
}

#[test]
fn killing_writers_mid_write_leaves_a_consistent_database() {
    let env = Env::new();
    let repo = env.repo("r");
    let rv = env.doc_review(&repo, "a.md", "a\n");
    let body = "y".repeat(200_000);
    for round in 0..30u64 {
        let mut children: Vec<_> = (0..4)
            .map(|_| {
                let mut c = env.cmd(&env.cwd);
                // The reply echoes the 200 KB body. Leave the pipe unread so a
                // writer that commits before SIGKILL blocks on output instead
                // of racing the kill while LLVM writes its profile at exit.
                c.args(["thread", "add", &rv, "--body-file", "-"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
                let mut ch = c.spawn().unwrap();
                let mut stdin = ch.stdin.take().unwrap();
                let b = body.clone();
                std::thread::spawn(move || {
                    use std::io::Write;
                    let _ = stdin.write_all(b.as_bytes());
                });
                ch
            })
            .collect();
        std::thread::sleep(Duration::from_millis(5 + (round * 7) % 40));
        for ch in &mut children {
            let _ = ch.kill();
        }
        for mut ch in children {
            let _ = ch.wait();
        }
    }
    integrity(&env);
    let l = env.trv(&["thread", "list", &rv]).ok();
    let mut ns: Vec<u32> = ids(&l, "threads").iter().map(|s| s[1..].parse().unwrap()).collect();
    ns.sort_unstable();
    assert_eq!(ns, (1..=ns.len() as u32).collect::<Vec<_>>(), "numbers stay gapless after killed writers");
    env.trv(&["thread", "add", &rv, "--body", "after"]).ok();
}
