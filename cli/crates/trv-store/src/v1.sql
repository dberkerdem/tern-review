CREATE TABLE review (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    kind          TEXT NOT NULL CHECK (kind IN ('doc', 'git')),
    root          TEXT NOT NULL,
    repo          TEXT,
    base          TEXT,
    head          TEXT,
    title         TEXT,
    state         TEXT NOT NULL CHECK (state IN ('active', 'approved', 'closed')),
    agent_command TEXT,
    next_thread   INTEGER NOT NULL DEFAULT 1,
    round         INTEGER NOT NULL DEFAULT 0,
    created_at    INTEGER NOT NULL,
    updated_at    INTEGER NOT NULL,
    closed_at     INTEGER
);
CREATE INDEX idx_review_root_state ON review (root, state);
CREATE INDEX idx_review_state_updated ON review (state, updated_at);

CREATE TABLE document (
    review_id INTEGER NOT NULL REFERENCES review(id) ON DELETE CASCADE,
    path      TEXT NOT NULL,
    position  INTEGER NOT NULL,
    hash      TEXT NOT NULL,
    text      TEXT NOT NULL, -- normalized text at last anchoring
    PRIMARY KEY (review_id, path)
);

CREATE TABLE "commit" (
    review_id INTEGER NOT NULL REFERENCES review(id) ON DELETE CASCADE,
    sha       TEXT NOT NULL,
    patch_id  TEXT NOT NULL,
    position  INTEGER NOT NULL,
    subject   TEXT NOT NULL,
    PRIMARY KEY (review_id, sha)
);

CREATE TABLE thread (
    review_id  INTEGER NOT NULL REFERENCES review(id) ON DELETE CASCADE,
    n          INTEGER NOT NULL,
    author     TEXT NOT NULL CHECK (author IN ('reviewer', 'agent')),
    key        TEXT,
    source     TEXT,
    severity   TEXT NOT NULL CHECK (severity IN ('question', 'nit', 'blocking')),
    status     TEXT NOT NULL CHECK (status IN ('draft', 'open', 'resolved')),
    outdated   INTEGER NOT NULL DEFAULT 0,
    anchor     TEXT NOT NULL CHECK (anchor IN ('review', 'file', 'text', 'lines')),
    path       TEXT,
    quote      TEXT,
    at         INTEGER, -- UTF-8 byte offset for doc anchors
    sha        TEXT,
    side       TEXT CHECK (side IN ('old', 'new')),
    line_start INTEGER,
    line_end   INTEGER,
    suggestion TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (review_id, n),
    UNIQUE (review_id, key),
    CHECK (
        (anchor = 'review' AND path IS NULL AND quote IS NULL AND at IS NULL
            AND sha IS NULL AND side IS NULL AND line_start IS NULL AND line_end IS NULL) OR
        (anchor = 'file'   AND path IS NOT NULL AND quote IS NULL AND at IS NULL
            AND side IS NULL AND line_start IS NULL AND line_end IS NULL) OR
        (anchor = 'text'   AND path IS NOT NULL AND quote IS NOT NULL AND at IS NOT NULL
            AND sha IS NULL AND side IS NULL AND line_start IS NULL AND line_end IS NULL) OR
        (anchor = 'lines'  AND path IS NOT NULL AND sha IS NOT NULL AND side IS NOT NULL
            AND line_start IS NOT NULL AND line_end IS NOT NULL AND line_start <= line_end)
    )
);
CREATE INDEX idx_thread_review_status ON thread (review_id, status);

CREATE TABLE message (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    review_id  INTEGER NOT NULL,
    thread_n   INTEGER NOT NULL,
    author     TEXT NOT NULL CHECK (author IN ('reviewer', 'agent')),
    outcome    TEXT CHECK (outcome IS NULL OR (author = 'agent' AND outcome IN ('fixed', 'pushback', 'question'))),
    body       TEXT NOT NULL,
    round      INTEGER CHECK (round IS NOT NULL OR author = 'reviewer'), -- null = draft; agents never write drafts
    seen       INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    edited_at  INTEGER,
    FOREIGN KEY (review_id, thread_n) REFERENCES thread(review_id, n) ON DELETE CASCADE
);
CREATE INDEX idx_message_thread ON message (review_id, thread_n, id);

CREATE TABLE viewed (
    review_id   INTEGER NOT NULL REFERENCES review(id) ON DELETE CASCADE,
    sha         TEXT NOT NULL DEFAULT '', -- '' for doc reviews
    path        TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    viewed_at   INTEGER NOT NULL,
    PRIMARY KEY (review_id, sha, path)
);

CREATE TABLE event (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    review_id  INTEGER NOT NULL REFERENCES review(id) ON DELETE CASCADE,
    kind       TEXT NOT NULL,
    thread_n   INTEGER,
    created_at INTEGER NOT NULL
);
CREATE INDEX idx_event_review_id ON event (review_id, id);
