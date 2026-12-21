//! Parses `git diff` output into hunks, and the line rules for `--lines`.

use trv_contract::{DiffLine, FileDiff, FileStatus, Hunk, LineKind, Side};

/// Undoes git's C-style path quoting (`"a\tb"`).
fn unquote(raw: &str) -> String {
    let Some(inner) = raw.strip_prefix('"').and_then(|r| r.strip_suffix('"')) else {
        return raw.to_string();
    };
    let mut bytes = Vec::new();
    let mut it = inner.bytes().peekable();
    while let Some(b) = it.next() {
        if b != b'\\' {
            bytes.push(b);
            continue;
        }
        match it.next() {
            Some(b'n') => bytes.push(b'\n'),
            Some(b't') => bytes.push(b'\t'),
            Some(b'r') => bytes.push(b'\r'),
            Some(b'"') => bytes.push(b'"'),
            Some(b'\\') => bytes.push(b'\\'),
            Some(d @ b'0'..=b'7') => {
                let mut v = (d - b'0') as u32;
                for _ in 0..2 {
                    if let Some(n @ b'0'..=b'7') = it.peek().copied() {
                        v = v * 8 + (n - b'0') as u32;
                        it.next();
                    }
                }
                bytes.push(v as u8);
            }
            Some(o) => bytes.push(o),
            None => {}
        }
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

fn strip_prefix_path(raw: &str, prefix: &str) -> Option<String> {
    let p = unquote(raw.trim_end_matches('\t'));
    if p == "/dev/null" {
        return None;
    }
    Some(p.strip_prefix(prefix).unwrap_or(&p).to_string())
}

fn parse_range(s: &str) -> (u32, u32) {
    match s.split_once(',') {
        Some((a, b)) => (a.parse().unwrap_or(0), b.parse().unwrap_or(0)),
        None => (s.parse().unwrap_or(0), 1),
    }
}

/// Parses output of `git diff --no-color --src-prefix=a/ --dst-prefix=b/`.
pub fn parse(out: &str) -> Vec<FileDiff> {
    let mut files: Vec<FileDiff> = Vec::new();
    let mut old_no = 0u32;
    let mut new_no = 0u32;
    let mut in_hunk = false;
    for line in out.split('\n') {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            in_hunk = false;
            // Best effort for diffs without ---/+++ (binary, mode-only).
            let (a, b) = split_git_header(rest);
            files.push(FileDiff { path: b.clone(), old_path: Some(a), status: FileStatus::Modified, hunks: vec![] });
            continue;
        }
        let Some(f) = files.last_mut() else { continue };
        if !in_hunk || line.starts_with("@@") {
            if let Some(rest) = line.strip_prefix("@@ -") {
                let Some((ranges, header)) = rest.split_once(" @@") else { continue };
                let (o, n) = ranges.split_once(" +").unwrap_or((ranges, "0,0"));
                let ((os, ol), (ns, nl)) = (parse_range(o), parse_range(n));
                f.hunks.push(Hunk { old_start: os, old_lines: ol, new_start: ns, new_lines: nl, header: header.trim().to_string(), lines: vec![] });
                old_no = os;
                new_no = ns;
                in_hunk = true;
            } else if line.starts_with("new file mode") {
                f.status = FileStatus::Added;
            } else if line.starts_with("deleted file mode") {
                f.status = FileStatus::Deleted;
            } else if let Some(p) = line.strip_prefix("rename from ") {
                f.old_path = Some(unquote(p));
                f.status = FileStatus::Renamed;
            } else if let Some(p) = line.strip_prefix("rename to ") {
                f.path = unquote(p);
            } else if let Some(p) = line.strip_prefix("copy from ") {
                f.old_path = Some(unquote(p));
                f.status = FileStatus::Copied;
            } else if let Some(p) = line.strip_prefix("copy to ") {
                f.path = unquote(p);
            } else if let Some(p) = line.strip_prefix("--- ").and_then(|p| strip_prefix_path(p, "a/")) {
                f.old_path = Some(p);
            } else if let Some(p) = line.strip_prefix("+++ ").and_then(|p| strip_prefix_path(p, "b/")) {
                f.path = p;
            }
            continue;
        }
        let Some(h) = f.hunks.last_mut() else { continue };
        let (kind, text) = match line.as_bytes().first() {
            Some(b' ') => (LineKind::Context, &line[1..]),
            Some(b'+') => (LineKind::Add, &line[1..]),
            Some(b'-') => (LineKind::Del, &line[1..]),
            Some(b'\\') => continue, // "\ No newline at end of file"
            _ => {
                in_hunk = false;
                continue;
            }
        };
        let (old, new) = match kind {
            LineKind::Context => (Some(old_no), Some(new_no)),
            LineKind::Add => (None, Some(new_no)),
            LineKind::Del => (Some(old_no), None),
        };
        if old.is_some() {
            old_no += 1;
        }
        if new.is_some() {
            new_no += 1;
        }
        h.lines.push(DiffLine { kind, old, new, text: text.to_string() });
    }
    for f in &mut files {
        if f.status == FileStatus::Deleted
            && let Some(o) = &f.old_path
        {
            f.path = o.clone();
        }
        if f.status == FileStatus::Modified || f.status == FileStatus::Added || f.status == FileStatus::Deleted {
            f.old_path = None;
        }
    }
    files
}

fn split_git_header(rest: &str) -> (String, String) {
    if let Some(end) = rest.strip_prefix('"').and_then(|r| r.find("\" ")).map(|i| i + 2) {
        let a = unquote(&rest[..end]);
        let b = unquote(rest[end + 1..].trim());
        return (a.strip_prefix("a/").unwrap_or(&a).to_string(), b.strip_prefix("b/").unwrap_or(&b).to_string());
    }
    // "a/X b/X": both halves have the same length when the path did not change.
    let half = rest.len().saturating_sub(1) / 2;
    let (a, b) = if rest.len() % 2 == 1 && rest.is_char_boundary(half) && rest.as_bytes().get(half) == Some(&b' ') {
        (&rest[..half], &rest[half + 1..])
    } else {
        rest.split_once(" b/").unwrap_or((rest, rest))
    };
    let a = a.strip_prefix("a/").unwrap_or(a);
    let b = b.strip_prefix("b/").unwrap_or(b);
    (a.to_string(), b.to_string())
}

/// Lines visible on one side of a file diff, in order: `(line number, text)`.
pub fn side_lines(f: &FileDiff, side: Side) -> Vec<(u32, &str)> {
    let mut out = Vec::new();
    for h in &f.hunks {
        for l in &h.lines {
            let n = match side {
                Side::New => l.new,
                Side::Old => l.old,
            };
            if let Some(n) = n {
                out.push((n, l.text.as_str()));
            }
        }
    }
    out
}

/// Text of lines `start..=end` on `side` if every one is in the hunks.
pub fn quote_lines(f: &FileDiff, side: Side, start: u32, end: u32) -> Option<String> {
    let visible = side_lines(f, side);
    let mut out = Vec::new();
    for n in start..=end {
        out.push(visible.iter().find(|(m, _)| *m == n)?.1);
    }
    Some(out.join("\n"))
}

/// Finds `quote` (lines joined by `\n`) as consecutive lines on `side`.
/// Picks the match nearest to `near`.
pub fn find_lines(f: &FileDiff, side: Side, quote: &str, near: u32) -> Option<(u32, u32)> {
    let want: Vec<&str> = quote.split('\n').collect();
    let visible = side_lines(f, side);
    let mut best: Option<(u32, u32)> = None;
    for w in visible.windows(want.len()) {
        let consecutive = w.windows(2).all(|p| p[1].0 == p[0].0 + 1);
        if consecutive && w.iter().zip(&want).all(|(a, b)| a.1 == *b) {
            let cand = (w[0].0, w[w.len() - 1].0);
            if best.is_none_or(|b| cand.0.abs_diff(near) < b.0.abs_diff(near)) {
                best = Some(cand);
            }
        }
    }
    best
}

/// Counts added and deleted lines across all hunks of a file diff.
pub fn stats(f: &FileDiff) -> (u32, u32) {
    let mut additions = 0u32;
    let mut deletions = 0u32;
    for h in &f.hunks {
        for l in &h.lines {
            match l.kind {
                LineKind::Add => additions += 1,
                LineKind::Del => deletions += 1,
                LineKind::Context => {}
            }
        }
    }
    (additions, deletions)
}

/// Content fingerprint of one file's diff, stable across line shifts.
pub fn fingerprint(f: &FileDiff) -> String {
    let mut s = String::new();
    s.push_str(&f.path);
    s.push('\0');
    for h in &f.hunks {
        for l in &h.lines {
            s.push(match l.kind {
                LineKind::Context => ' ',
                LineKind::Add => '+',
                LineKind::Del => '-',
            });
            s.push_str(&l.text);
            s.push('\n');
        }
    }
    crate::text::sha256_hex(s.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "diff --git a/src/a.rs b/src/a.rs
index 1..2 100644
--- a/src/a.rs
+++ b/src/a.rs
@@ -1,3 +1,4 @@ fn main() {
 one
-two
+TWO
+three
 four
diff --git a/old name.txt b/new name.txt
similarity index 90%
rename from old name.txt
rename to new name.txt
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
--- a/gone.txt
+++ /dev/null
@@ -1 +0,0 @@
-bye
\\ No newline at end of file
diff --git a/img.png b/img.png
new file mode 100644
Binary files /dev/null and b/img.png differ
";

    #[test]
    fn parses_files_and_hunks() {
        let f = parse(SAMPLE);
        assert_eq!(f.len(), 4);
        assert_eq!((f[0].path.as_str(), f[0].status), ("src/a.rs", FileStatus::Modified));
        assert_eq!(f[0].hunks[0].header, "fn main() {");
        let kinds: Vec<_> = f[0].hunks[0].lines.iter().map(|l| (l.kind, l.old, l.new)).collect();
        assert_eq!(
            kinds,
            vec![
                (LineKind::Context, Some(1), Some(1)),
                (LineKind::Del, Some(2), None),
                (LineKind::Add, None, Some(2)),
                (LineKind::Add, None, Some(3)),
                (LineKind::Context, Some(3), Some(4)),
            ]
        );
        assert_eq!((f[1].path.as_str(), f[1].old_path.as_deref(), f[1].status), ("new name.txt", Some("old name.txt"), FileStatus::Renamed));
        assert_eq!((f[2].path.as_str(), f[2].status), ("gone.txt", FileStatus::Deleted));
        assert_eq!(f[2].hunks[0].lines.len(), 1);
        assert_eq!((f[3].path.as_str(), f[3].status), ("img.png", FileStatus::Added));
    }

    #[test]
    fn line_rules() {
        let f = &parse(SAMPLE)[0];
        assert_eq!(quote_lines(f, Side::New, 2, 3).as_deref(), Some("TWO\nthree"));
        assert_eq!(quote_lines(f, Side::Old, 2, 2).as_deref(), Some("two"));
        assert_eq!(quote_lines(f, Side::New, 4, 5), None, "line 5 is outside the hunk");
        assert_eq!(find_lines(f, Side::New, "three\nfour", 1), Some((3, 4)));
        assert_eq!(stats(f), (2, 1));
    }
}
