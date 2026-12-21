ALTER TABLE thread ADD COLUMN applied_at INTEGER; -- set once by `thread apply`

CREATE TABLE review_view (
    review_id     INTEGER PRIMARY KEY REFERENCES review(id) ON DELETE CASCADE,
    seen_patch_id TEXT NOT NULL, -- patch id of the newest commit at the reviewer's last look
    seen_at       INTEGER NOT NULL
);
