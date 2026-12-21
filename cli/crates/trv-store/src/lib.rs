//! The central SQLite database `reviews.db`: open, forward-only migrations,
//! and the write transaction that touches `reviews.stamp` after COMMIT.

use std::path::{Path, PathBuf};
use std::time::Duration;

use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension, Transaction, TransactionBehavior};
use trv_contract::{Result, TrvError};

pub use rusqlite;

/// Schema migrations; index + 1 is the `user_version` after applying it.
pub const MIGRATIONS: &[&str] = &[include_str!("v1.sql"), include_str!("v2.sql"), include_str!("v3.sql")];

pub fn schema_version() -> i64 {
    MIGRATIONS.len() as i64
}

pub fn sql_err(e: rusqlite::Error) -> TrvError {
    if let rusqlite::Error::SqliteFailure(f, _) = &e
        && matches!(f.code, ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked)
    {
        return TrvError::busy("the review database is locked by another process")
            .hint("Retry, or raise the limit: `trv config set limits.busy_ms 10000`");
    }
    TrvError::internal(format!("database error: {e}"))
}

pub struct Store {
    conn: Connection,
    path: PathBuf,
    stamp: PathBuf,
}

impl Store {
    pub fn open(path: &Path, busy_ms: u64) -> Result<Store> {
        if let Some(dir) = path.parent()
            && !dir.as_os_str().is_empty()
        {
            std::fs::create_dir_all(dir)
                .map_err(|e| TrvError::internal(format!("cannot create {}: {e}", dir.display())))?;
        }
        let conn = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .map_err(|e| TrvError::internal(format!("cannot open {}: {e}", path.display())))?;
        conn.busy_timeout(Duration::from_millis(busy_ms)).map_err(sql_err)?;
        conn.pragma_update(None, "foreign_keys", true).map_err(sql_err)?;

        let version: i64 = conn.pragma_query_value(None, "user_version", |r| r.get(0)).map_err(sql_err)?;
        if version > schema_version() {
            return Err(TrvError::internal(format!(
                "{} has schema version {version}, newer than this trv ({}); a newer trv wrote it",
                path.display(),
                schema_version()
            ))
            .hint("Install the latest trv, or pass --data DIR to use another database."));
        }
        let mut store = Store { conn, path: path.to_path_buf(), stamp: path.with_file_name("reviews.stamp") };
        let journal: String = store.conn.pragma_query_value(None, "journal_mode", |r| r.get(0)).map_err(sql_err)?;
        if version == 0 {
            // auto_vacuum must be set before the first table exists.
            store.conn.pragma_update(None, "auto_vacuum", "INCREMENTAL").map_err(sql_err)?;
        }
        if !journal.eq_ignore_ascii_case("wal") {
            store.conn.pragma_update(None, "journal_mode", "WAL").map_err(sql_err)?;
        }
        if version < schema_version() {
            store.migrate(version)?;
        }
        Ok(store)
    }

    fn migrate(&mut self, from: i64) -> Result<()> {
        // Table-rebuilding migrations (e.g. v3) must run with foreign_keys OFF outside the transaction.
        self.conn.pragma_update(None, "foreign_keys", false).map_err(sql_err)?;
        let res = (|| {
            let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(sql_err)?;
            // Another process may have migrated while we waited for the lock.
            let now: i64 = tx.pragma_query_value(None, "user_version", |r| r.get(0)).map_err(sql_err)?;
            for (i, sql) in MIGRATIONS.iter().enumerate().skip(now.max(from) as usize) {
                tx.execute_batch(sql).map_err(sql_err)?;
                tx.pragma_update(None, "user_version", (i + 1) as i64).map_err(sql_err)?;
            }
            let fk_err: Option<String> = tx
                .query_row("PRAGMA foreign_key_check", [], |r| r.get::<_, String>(0))
                .optional()
                .map_err(sql_err)?;
            if let Some(table) = fk_err {
                return Err(TrvError::internal(format!("foreign key check failed after migration on table {table}")));
            }
            tx.commit().map_err(sql_err)
        })();
        let _ = self.conn.pragma_update(None, "foreign_keys", true);
        res
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn stamp_path(&self) -> &Path {
        &self.stamp
    }

    /// Read access. Reads never write.
    pub fn conn(&self) -> &Connection {
        &self.conn
    }

    /// One `BEGIN IMMEDIATE` transaction; touches the stamp after COMMIT.
    pub fn write<T>(&mut self, f: impl FnOnce(&Transaction) -> Result<T>) -> Result<T> {
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate).map_err(sql_err)?;
        let out = f(&tx)?;
        tx.commit().map_err(sql_err)?;
        self.touch_stamp()?;
        Ok(out)
    }

    /// Runs `f` in a transaction and rolls it back (for `--dry-run`).
    pub fn dry_run<T>(&mut self, f: impl FnOnce(&Transaction) -> Result<T>) -> Result<T> {
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Deferred).map_err(sql_err)?;
        let out = f(&tx)?;
        tx.rollback().map_err(sql_err)?;
        Ok(out)
    }

    /// Runs `PRAGMA incremental_vacuum` (after prune).
    pub fn incremental_vacuum(&self) -> Result<()> {
        self.conn.execute_batch("PRAGMA incremental_vacuum;").map_err(sql_err)
    }

    fn touch_stamp(&self) -> Result<()> {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or_default();
        std::fs::write(&self.stamp, nanos.to_string())
            .map_err(|e| TrvError::internal(format!("cannot write {}: {e}", self.stamp.display())))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn creates_v1_with_pragmas() {
        let dir = std::env::temp_dir().join(format!("trv-store-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let s = Store::open(&dir.join("reviews.db"), 100).unwrap();
        let c = s.conn();
        let v: i64 = c.pragma_query_value(None, "user_version", |r| r.get(0)).unwrap();
        let av: i64 = c.pragma_query_value(None, "auto_vacuum", |r| r.get(0)).unwrap();
        let jm: String = c.pragma_query_value(None, "journal_mode", |r| r.get(0)).unwrap();
        let fk: i64 = c.pragma_query_value(None, "foreign_keys", |r| r.get(0)).unwrap();
        assert_eq!((v, av, jm.as_str(), fk), (schema_version(), 2, "wal", 1));
        drop(s);
        // Reopen is a no-op.
        Store::open(&dir.join("reviews.db"), 100).unwrap();
    }
}
