//! Every older database opens and migrates forward; a newer one exits 1.

#[path = "../common/mod.rs"]
mod common;

use common::*;
use trv_store::rusqlite::Connection;

fn user_version(path: &std::path::Path) -> i64 {
    Connection::open(path).unwrap().pragma_query_value(None, "user_version", |r| r.get(0)).unwrap()
}

#[test]
fn empty_file_migrates_to_the_current_schema() {
    let env = Env::new();
    std::fs::create_dir_all(&env.data).unwrap();
    std::fs::write(env.db(), b"").unwrap();
    env.trv(&["review", "list"]).ok();
    assert_eq!(user_version(&env.db()), trv_store::schema_version());
    let c = Connection::open(env.db()).unwrap();
    let av: i64 = c.pragma_query_value(None, "auto_vacuum", |r| r.get(0)).unwrap();
    assert_eq!(av, 2, "auto_vacuum INCREMENTAL is set before the first table");
}

#[test]
fn every_fixture_opens_and_keeps_its_data() {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/migration/fixtures");
    for v in 1..=trv_store::schema_version() {
        let env = Env::new();
        std::fs::create_dir_all(&env.data).unwrap();
        std::fs::copy(format!("{dir}/v{v}.db"), env.db()).unwrap_or_else(|e| panic!("fixture v{v}.db missing ({e}); run scripts/make-fixture.sh {v}"));
        let s = env.trv(&["review", "show", "rv_1"]).ok();
        assert_eq!(s["threads"][0]["messages"].as_array().unwrap().len(), 2, "v{v}");
        assert_eq!(s["threads"][0]["severity"], "blocking");
        assert_eq!(user_version(&env.db()), trv_store::schema_version());
        let c = Connection::open(env.db()).unwrap();
        let fk_rows: usize = c
            .prepare("PRAGMA foreign_key_check")
            .unwrap()
            .query_map([], |_| Ok(()))
            .unwrap()
            .count();
        assert_eq!(fk_rows, 0, "v{v} foreign_key_check");
        // Verify v3 allows inserting a combined-diff lines thread (sha IS NULL).
        let repo = env.repo(&format!("git-v{v}"));
        env.git(&repo, &["checkout", "-qb", "feat"]);
        env.commit(&repo, "a.rs", "fn a() {}\n", "add a");
        let rv = env.trv_at(&repo, &["review", "create", "--base", "main"]).ok()["id"].as_str().unwrap().to_string();
        let t = env
            .trv_at(&repo, &["thread", "add", &rv, "--file", "a.rs", "--side", "new", "--lines", "1-1", "--body", "combined"])
            .ok();
        assert!(t["thread"]["anchor"]["sha"].is_null(), "v{v} combined thread sha should be null");
    }
}

#[test]
fn a_newer_database_exits_1_with_a_hint() {
    let env = Env::new();
    std::fs::create_dir_all(&env.data).unwrap();
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/migration/fixtures");
    std::fs::copy(format!("{dir}/v1.db"), env.db()).unwrap();
    Connection::open(env.db()).unwrap().pragma_update(None, "user_version", trv_store::schema_version() + 1).unwrap();
    let before = std::fs::read(env.db()).unwrap();
    let e = env.trv(&["review", "list"]).fails(1);
    assert!(e["hint"].as_str().unwrap().contains("latest trv"));
    assert_eq!(before, std::fs::read(env.db()).unwrap());
}
