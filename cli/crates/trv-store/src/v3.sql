CREATE TABLE thread_new (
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
    at         INTEGER,
    sha        TEXT,
    side       TEXT CHECK (side IN ('old', 'new')),
    line_start INTEGER,
    line_end   INTEGER,
    suggestion TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    applied_at INTEGER,
    PRIMARY KEY (review_id, n),
    UNIQUE (review_id, key),
    CHECK (
        (anchor = 'review' AND path IS NULL AND quote IS NULL AND at IS NULL
            AND sha IS NULL AND side IS NULL AND line_start IS NULL AND line_end IS NULL) OR
        (anchor = 'file'   AND path IS NOT NULL AND quote IS NULL AND at IS NULL
            AND side IS NULL AND line_start IS NULL AND line_end IS NULL) OR
        (anchor = 'text'   AND path IS NOT NULL AND quote IS NOT NULL AND at IS NOT NULL
            AND sha IS NULL AND side IS NULL AND line_start IS NULL AND line_end IS NULL) OR
        (anchor = 'lines'  AND path IS NOT NULL AND side IS NOT NULL
            AND line_start IS NOT NULL AND line_end IS NOT NULL AND line_start <= line_end)
    )
);

INSERT INTO thread_new (
    review_id, n, author, key, source, severity, status, outdated, anchor,
    path, quote, at, sha, side, line_start, line_end, suggestion,
    created_at, updated_at, applied_at
)
SELECT
    review_id, n, author, key, source, severity, status, outdated, anchor,
    path, quote, at, sha, side, line_start, line_end, suggestion,
    created_at, updated_at, applied_at
FROM thread;

DROP TABLE thread;
ALTER TABLE thread_new RENAME TO thread;
CREATE INDEX idx_thread_review_status ON thread (review_id, status);
