//! Database rows and their conversion into contract payloads.

use std::path::{Path, PathBuf};

use trv_contract::*;
use trv_store::rusqlite::{Connection, OptionalExtension, Row, params};
use trv_store::sql_err;

pub fn review_id(n: i64) -> String {
    format!("rv_{n}")
}
pub fn thread_id(n: i64) -> String {
    format!("c{n}")
}
pub fn message_id(n: i64) -> String {
    format!("m{n}")
}

fn parse_prefixed(raw: &str, prefix: &str, what: &str) -> Result<i64> {
    raw.strip_prefix(prefix)
        .and_then(|n| n.parse::<i64>().ok())
        .filter(|n| *n > 0)
        .ok_or_else(|| TrvError::invalid(format!("'{raw}' is not a {what} id (expected {prefix}N)")))
}

pub fn parse_review_id(raw: &str) -> Option<i64> {
    parse_prefixed(raw, "rv_", "review").ok()
}
pub fn parse_thread_id(raw: &str) -> Result<i64> {
    parse_prefixed(raw, "c", "thread")
}
pub fn parse_message_id(raw: &str) -> Result<i64> {
    parse_prefixed(raw, "m", "message")
}

fn parse<T: std::str::FromStr<Err = TrvError>>(s: String) -> Result<T> {
    s.parse()
}

#[derive(Debug, Clone)]
pub struct ReviewRow {
    pub id: i64,
    pub kind: ReviewKind,
    pub root: String,
    pub repo: Option<String>,
    pub base: Option<String>,
    pub head: Option<String>,
    pub title: Option<String>,
    pub state: ReviewState,
    pub agent_command: Option<String>,
    pub round: i64,
    pub created_at: i64,
    pub updated_at: i64,
    pub closed_at: Option<i64>,
}

pub const REVIEW_COLS: &str =
    "id, kind, root, repo, base, head, title, state, agent_command, round, created_at, updated_at, closed_at";

type RawReview = (i64, String, String, Option<String>, Option<String>, Option<String>, Option<String>, String, Option<String>, i64, i64, i64, Option<i64>);

fn review_from_row(r: &Row) -> trv_store::rusqlite::Result<RawReview> {
    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?, r.get(9)?, r.get(10)?, r.get(11)?, r.get(12)?))
}

fn review_from_raw(t: RawReview) -> Result<ReviewRow> {
    Ok(ReviewRow {
        id: t.0,
        kind: parse(t.1)?,
        root: t.2,
        repo: t.3,
        base: t.4,
        head: t.5,
        title: t.6,
        state: parse(t.7)?,
        agent_command: t.8,
        round: t.9,
        created_at: t.10,
        updated_at: t.11,
        closed_at: t.12,
    })
}

pub fn load_reviews(conn: &Connection, where_sql: &str, args: &[&dyn trv_store::rusqlite::ToSql]) -> Result<Vec<ReviewRow>> {
    let sql = format!("SELECT {REVIEW_COLS} FROM review {where_sql}");
    let mut st = conn.prepare(&sql).map_err(sql_err)?;
    let rows = st.query_map(args, review_from_row).map_err(sql_err)?;
    let mut out = Vec::new();
    for r in rows {
        out.push(review_from_raw(r.map_err(sql_err)?)?);
    }
    Ok(out)
}

pub fn load_review(conn: &Connection, id: i64) -> Result<ReviewRow> {
    load_reviews(conn, "WHERE id = ?1", &[&id])?.into_iter().next().ok_or_else(|| {
        TrvError::not_found(format!("review '{}' not found", review_id(id))).hint("Run `trv review list --all` to see valid ids.")
    })
}

impl ReviewRow {
    pub fn rv(&self) -> String {
        review_id(self.id)
    }

    pub fn pointer(&self, data: &Path) -> PathBuf {
        let name = format!("rv_{}.review", self.id);
        if self.repo.is_some() {
            Path::new(&self.root).join(".tern-review").join(name)
        } else {
            data.join("docs").join(name)
        }
    }

    pub fn orphaned(&self) -> bool {
        !Path::new(&self.root).exists()
    }

    pub fn require_active(&self) -> Result<()> {
        if self.state != ReviewState::Active {
            return Err(TrvError::conflict(format!("review {} is {}; it is read-only", self.rv(), self.state))
                .hint(format!("Run `trv review reopen {} --as reviewer` to change it.", self.rv())));
        }
        Ok(())
    }

    pub fn to_payload(&self, conn: &Connection, data: &Path, files: (u32, u32)) -> Result<Review> {
        Ok(Review {
            id: self.rv(),
            kind: self.kind,
            title: self.title.clone(),
            root: self.root.clone(),
            repo: self.repo.clone(),
            base: self.base.clone(),
            head: self.head.clone(),
            state: self.state,
            orphaned: self.orphaned(),
            agent_command: self.agent_command.clone(),
            round: self.round,
            pointer: self.pointer(data).to_string_lossy().into_owned(),
            created_at: rfc3339(self.created_at),
            updated_at: rfc3339(self.updated_at),
            closed_at: self.closed_at.map(rfc3339),
            counts: counts(conn, self.id, files)?,
        })
    }
}

const WAITING_SQL: &str = "t.status = 'open' AND (SELECT m.author FROM message m WHERE m.review_id = t.review_id \
     AND m.thread_n = t.n AND m.round IS NOT NULL ORDER BY m.id DESC LIMIT 1) = 'reviewer'";

pub fn counts(conn: &Connection, id: i64, (files_viewed, files_total): (u32, u32)) -> Result<Counts> {
    let one = |sql: &str| -> Result<u32> { conn.query_row(sql, [id], |r| r.get::<_, u32>(0)).map_err(sql_err) };
    Ok(Counts {
        open: one("SELECT count(*) FROM thread WHERE review_id = ?1 AND status = 'open'")?,
        blocking: one("SELECT count(*) FROM thread WHERE review_id = ?1 AND status = 'open' AND severity = 'blocking'")?,
        waiting: one(&format!("SELECT count(*) FROM thread t WHERE t.review_id = ?1 AND {WAITING_SQL}"))?,
        unread: one("SELECT count(*) FROM message WHERE review_id = ?1 AND author = 'agent' AND seen = 0")?,
        drafts: one("SELECT count(*) FROM message WHERE review_id = ?1 AND round IS NULL")?,
        files_viewed,
        files_total,
    })
}

#[derive(Debug, Clone)]
pub struct ThreadRow {
    pub n: i64,
    pub author: Actor,
    pub key: Option<String>,
    pub source: Option<String>,
    pub severity: Severity,
    pub status: ThreadStatus,
    pub outdated: bool,
    pub anchor: AnchorKind,
    pub path: Option<String>,
    pub quote: Option<String>,
    pub at: Option<i64>,
    pub sha: Option<String>,
    pub side: Option<Side>,
    pub line_start: Option<i64>,
    pub line_end: Option<i64>,
    pub suggestion: Option<String>,
    pub applied_at: Option<i64>,
    pub created_at: i64,
    pub updated_at: i64,
}

const THREAD_COLS: &str = "n, author, key, source, severity, status, outdated, anchor, path, quote, at, sha, side, \
     line_start, line_end, suggestion, created_at, updated_at, applied_at";

#[allow(clippy::type_complexity)]
pub fn load_threads(conn: &Connection, review: i64, only: Option<i64>) -> Result<Vec<ThreadRow>> {
    let sql = format!(
        "SELECT {THREAD_COLS} FROM thread WHERE review_id = ?1 AND (?2 IS NULL OR n = ?2) \
         ORDER BY CASE anchor WHEN 'review' THEN 0 ELSE 1 END, path, sha, coalesce(at, line_start, -1), n"
    );
    let mut st = conn.prepare(&sql).map_err(sql_err)?;
    let rows = st
        .query_map(params![review, only], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, Option<String>>(2)?,
                r.get::<_, Option<String>>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, String>(5)?,
                r.get::<_, i64>(6)?,
                r.get::<_, String>(7)?,
                r.get::<_, Option<String>>(8)?,
                r.get::<_, Option<String>>(9)?,
                r.get::<_, Option<i64>>(10)?,
                r.get::<_, Option<String>>(11)?,
                r.get::<_, Option<String>>(12)?,
                (
                    r.get::<_, Option<i64>>(13)?,
                    r.get::<_, Option<i64>>(14)?,
                    r.get::<_, Option<String>>(15)?,
                    r.get::<_, i64>(16)?,
                    r.get::<_, i64>(17)?,
                    r.get::<_, Option<i64>>(18)?,
                ),
            ))
        })
        .map_err(sql_err)?;
    let mut out = Vec::new();
    for r in rows {
        let t = r.map_err(sql_err)?;
        out.push(ThreadRow {
            n: t.0,
            author: parse(t.1)?,
            key: t.2,
            source: t.3,
            severity: parse(t.4)?,
            status: parse(t.5)?,
            outdated: t.6 != 0,
            anchor: parse(t.7)?,
            path: t.8,
            quote: t.9,
            at: t.10,
            sha: t.11,
            side: t.12.map(parse).transpose()?,
            line_start: t.13.0,
            line_end: t.13.1,
            suggestion: t.13.2,
            created_at: t.13.3,
            updated_at: t.13.4,
            applied_at: t.13.5,
        });
    }
    Ok(out)
}

pub fn load_thread(conn: &Connection, review: &ReviewRow, n: i64) -> Result<ThreadRow> {
    load_threads(conn, review.id, Some(n))?.into_iter().next().ok_or_else(|| {
        TrvError::not_found(format!("thread '{}' not found in {}", thread_id(n), review.rv()))
            .hint(format!("Run `trv thread list {}` to see valid ids.", review.rv()))
    })
}

#[derive(Debug, Clone)]
pub struct MessageRow {
    pub id: i64,
    pub thread_n: i64,
    pub author: Actor,
    pub outcome: Option<Outcome>,
    pub body: String,
    pub round: Option<i64>,
    pub seen: bool,
    pub created_at: i64,
    pub edited_at: Option<i64>,
}

impl MessageRow {
    pub fn to_payload(&self) -> Message {
        Message {
            id: message_id(self.id),
            author: self.author,
            outcome: self.outcome,
            body: self.body.clone(),
            round: self.round,
            draft: self.round.is_none(),
            seen: self.seen,
            created_at: rfc3339(self.created_at),
            edited_at: self.edited_at.map(rfc3339),
        }
    }
}

pub fn load_messages(conn: &Connection, review: i64, thread: Option<i64>, only_drafts: bool) -> Result<Vec<MessageRow>> {
    let mut st = conn
        .prepare(
            "SELECT id, thread_n, author, outcome, body, round, seen, created_at, edited_at FROM message \
             WHERE review_id = ?1 AND (?2 IS NULL OR thread_n = ?2) AND (?3 = 0 OR round IS NULL) ORDER BY id",
        )
        .map_err(sql_err)?;
    let rows = st
        .query_map(params![review, thread, only_drafts as i64], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, Option<String>>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, Option<i64>>(5)?,
                r.get::<_, i64>(6)?,
                r.get::<_, i64>(7)?,
                r.get::<_, Option<i64>>(8)?,
            ))
        })
        .map_err(sql_err)?;
    let mut out = Vec::new();
    for r in rows {
        let t = r.map_err(sql_err)?;
        out.push(MessageRow {
            id: t.0,
            thread_n: t.1,
            author: parse(t.2)?,
            outcome: t.3.map(parse).transpose()?,
            body: t.4,
            round: t.5,
            seen: t.6 != 0,
            created_at: t.7,
            edited_at: t.8,
        });
    }
    Ok(out)
}

pub fn load_message(conn: &Connection, review: &ReviewRow, id: i64) -> Result<MessageRow> {
    load_messages(conn, review.id, None, false)?.into_iter().find(|m| m.id == id).ok_or_else(|| {
        TrvError::not_found(format!("message '{}' not found in {}", message_id(id), review.rv()))
            .hint(format!("Run `trv draft list {}` to see drafts.", review.rv()))
    })
}

/// Builds the thread payload. Agents never see reviewer drafts.
pub fn thread_payload(t: &ThreadRow, messages: &[MessageRow], viewer: Actor) -> Thread {
    let mine: Vec<&MessageRow> = messages
        .iter()
        .filter(|m| m.thread_n == t.n && (viewer == Actor::Reviewer || m.round.is_some()))
        .collect();
    let last_sent = mine.iter().rev().find(|m| m.round.is_some());
    let waiting = t.status == ThreadStatus::Open && last_sent.is_some_and(|m| m.author == Actor::Reviewer);
    let unread = mine.iter().filter(|m| m.author == Actor::Agent && !m.seen).count() as u32;
    Thread {
        id: thread_id(t.n),
        author: t.author,
        key: t.key.clone(),
        source: t.source.clone(),
        severity: t.severity,
        status: t.status,
        outdated: t.outdated,
        waiting,
        unread,
        anchor: Anchor {
            kind: t.anchor,
            path: t.path.clone(),
            quote: t.quote.clone(),
            at: t.at.map(|a| a as usize),
            block: None,
            sha: t.sha.clone(),
            side: t.side,
            line_start: t.line_start.map(|v| v as u32),
            line_end: t.line_end.map(|v| v as u32),
        },
        suggestion: t.suggestion.clone(),
        applied_at: t.applied_at.map(rfc3339),
        messages: mine.iter().map(|m| m.to_payload()).collect(),
        created_at: rfc3339(t.created_at),
        updated_at: rfc3339(t.updated_at),
    }
}

pub fn insert_event(conn: &Connection, review: i64, kind: EventKind, thread: Option<i64>, now: i64) -> Result<i64> {
    conn.execute(
        "INSERT INTO event (review_id, kind, thread_n, created_at) VALUES (?1, ?2, ?3, ?4)",
        params![review, kind.as_str(), thread, now],
    )
    .map_err(sql_err)?;
    Ok(conn.last_insert_rowid())
}

pub fn events_after(conn: &Connection, review: i64, after: i64) -> Result<Vec<Event>> {
    let mut st = conn
        .prepare("SELECT id, kind, thread_n, created_at FROM event WHERE review_id = ?1 AND id > ?2 ORDER BY id")
        .map_err(sql_err)?;
    let rows = st
        .query_map(params![review, after], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?, r.get::<_, Option<i64>>(2)?, r.get::<_, i64>(3)?))
        })
        .map_err(sql_err)?;
    let mut out = Vec::new();
    for r in rows {
        let (id, kind, n, at) = r.map_err(sql_err)?;
        out.push(Event { id, kind: parse(kind)?, thread: n.map(thread_id), created_at: rfc3339(at) });
    }
    Ok(out)
}

pub fn max_event(conn: &Connection, review: i64) -> Result<i64> {
    conn.query_row("SELECT coalesce(max(id), 0) FROM event WHERE review_id = ?1", [review], |r| r.get(0))
        .map_err(sql_err)
}

pub fn review_exists(conn: &Connection, id: i64) -> Result<bool> {
    conn.query_row("SELECT 1 FROM review WHERE id = ?1", [id], |_| Ok(()))
        .optional()
        .map(|o| o.is_some())
        .map_err(sql_err)
}

pub fn touch_review(conn: &Connection, id: i64, now: i64) -> Result<()> {
    conn.execute("UPDATE review SET updated_at = ?2 WHERE id = ?1", params![id, now]).map_err(sql_err)?;
    Ok(())
}
