//! Document anchors: picking a quote from `--quote`/`--range`, and finding it
//! again after the text changed.

use similar::{Algorithm, DiffOp, capture_diff_slices};
use trv_contract::{Result, TrvError};

/// Byte offsets of every occurrence of `quote` (overlaps included).
pub fn occurrences(text: &str, quote: &str) -> Vec<usize> {
    if quote.is_empty() {
        return vec![];
    }
    let mut out = Vec::new();
    let mut from = 0;
    while let Some(i) = text[from..].find(quote) {
        out.push(from + i);
        let step = text[from + i..].chars().next().map_or(1, char::len_utf8);
        from += i + step;
    }
    out
}

fn check_quote(quote: &str) -> Result<()> {
    if quote.trim().is_empty() {
        return Err(TrvError::invalid("the quote is empty or only whitespace").hint("Select some text, or comment on the whole file with --file only."));
    }
    Ok(())
}

/// `--quote Q [--occurrence K]` (K is 1-based). Returns the byte offset.
pub fn from_quote(text: &str, quote: &str, occurrence: Option<usize>, file: &str) -> Result<usize> {
    check_quote(quote)?;
    let all = occurrences(text, quote);
    match (all.len(), occurrence) {
        (0, _) => Err(TrvError::invalid(format!("the quote was not found in {file}"))),
        (_, Some(0)) => Err(TrvError::invalid("--occurrence starts at 1")),
        (n, Some(k)) if k > n => Err(TrvError::invalid(format!("--occurrence {k} but the quote appears {n} time(s) in {file}"))),
        (_, Some(k)) => Ok(all[k - 1]),
        (1, None) => Ok(all[0]),
        (n, None) => Err(TrvError::invalid(format!("the quote appears {n} times in {file}; pass --occurrence 1 to {n}"))),
    }
}

/// Parses `A-B`.
pub fn parse_span(raw: &str, flag: &str) -> Result<(usize, usize)> {
    let bad = || TrvError::invalid(format!("{flag} expects A-B with whole numbers, got '{raw}'"));
    let (a, b) = raw.split_once('-').ok_or_else(bad)?;
    Ok((a.trim().parse().map_err(|_| bad())?, b.trim().parse().map_err(|_| bad())?))
}

/// `--range A-B`: half-open byte range of the normalized text. Returns the quote.
pub fn from_range(text: &str, a: usize, b: usize) -> Result<String> {
    if a >= b || b > text.len() {
        return Err(TrvError::invalid(format!("--range {a}-{b} must satisfy A < B <= {} (the text length in bytes)", text.len())));
    }
    if !text.is_char_boundary(a) || !text.is_char_boundary(b) {
        return Err(TrvError::invalid(format!("--range {a}-{b} splits a character; offsets are UTF-8 bytes of the normalized text")));
    }
    let quote = &text[a..b];
    check_quote(quote)?;
    Ok(quote.to_string())
}

fn line_starts(text: &str) -> Vec<usize> {
    let mut v = vec![0];
    v.extend(text.match_indices('\n').map(|(i, _)| i + 1));
    v
}

fn lines(text: &str) -> Vec<&str> {
    text.split_inclusive('\n').collect()
}

/// Maps byte `at` of `old` to the matching position in `new` through a line diff.
pub fn map_offset(old: &str, new: &str, at: usize) -> usize {
    let (ol, nl) = (lines(old), lines(new));
    let (os, ns) = (line_starts(old), line_starts(new));
    let line = os.partition_point(|s| *s <= at).saturating_sub(1);
    let col = at - os.get(line).copied().unwrap_or(0);
    for op in capture_diff_slices(Algorithm::Myers, &ol, &nl) {
        let (oi, olen, ni) = match op {
            DiffOp::Equal { old_index, new_index, len } => (old_index, len, new_index),
            DiffOp::Delete { old_index, old_len, new_index } => (old_index, old_len, new_index),
            DiffOp::Replace { old_index, old_len, new_index, .. } => (old_index, old_len, new_index),
            DiffOp::Insert { .. } => continue,
        };
        if line >= oi && line < oi + olen {
            let start = |i: usize| ns.get(i).copied().unwrap_or(new.len()).min(new.len());
            return if matches!(op, DiffOp::Equal { .. }) {
                (start(ni + line - oi) + col).min(new.len())
            } else {
                start(ni)
            };
        }
    }
    new.len()
}

/// Finds `quote` again in `new`: the occurrence nearest to the mapped old
/// position. `None` means the quote is gone (the thread becomes outdated).
pub fn relocate(old: &str, new: &str, at: usize, quote: &str) -> Option<usize> {
    let all = occurrences(new, quote);
    if all.is_empty() {
        return None;
    }
    let target = map_offset(old, new, at.min(old.len()));
    all.into_iter().min_by_key(|o| (o.abs_diff(target), *o))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Case {
        name: &'static str,
        old: &'static str,
        new: &'static str,
        quote: &'static str,
        occurrence: usize,
        expect: Option<&'static str>,
    }

    /// `expect` is the text right after the found quote in `new` (to tell copies apart).
    #[test]
    fn relocate_table() {
        let cases = [
            Case { name: "insert above", old: "a\nfoo bar\n", new: "new line\nmore\na\nfoo bar\n", quote: "foo", occurrence: 1, expect: Some(" bar\n") },
            Case { name: "moved to another section", old: "# A\nfoo here\n# B\nother\n", new: "# A\n# B\nother\nfoo here\n", quote: "foo here", occurrence: 1, expect: Some("\n") },
            Case { name: "duplicate, edit between copies keeps the second", old: "x foo 1\nmid\ny foo 2\n", new: "x foo 1\nmid changed\nand more\ny foo 2\n", quote: "foo", occurrence: 2, expect: Some(" 2\n") },
            Case { name: "duplicate, first copy stays first", old: "foo 1\nfoo 2\n", new: "top\nfoo 1\nfoo 2\n", quote: "foo", occurrence: 1, expect: Some(" 1\nfoo 2\n") },
            Case { name: "quote deleted", old: "keep\nfoo\n", new: "keep\n", quote: "foo", occurrence: 1, expect: None },
            Case { name: "quote restored", old: "keep\n", new: "keep\nfoo\n", quote: "foo", occurrence: 1, expect: Some("\n") },
            Case { name: "emoji before the quote", old: "foo\n", new: "😀😀 é\nfoo\n", quote: "foo", occurrence: 1, expect: Some("\n") },
            Case { name: "line edited around the quote", old: "say foo now\n", new: "we say foo later\n", quote: "foo", occurrence: 1, expect: Some(" later\n") },
        ];
        for c in cases {
            let at = occurrences(c.old, c.quote).get(c.occurrence - 1).copied().unwrap_or(0);
            let got = relocate(c.old, c.new, at, c.quote).map(|i| &c.new[i + c.quote.len()..]);
            assert_eq!(got, c.expect, "case: {}", c.name);
        }
    }

    #[test]
    fn crlf_file_after_normalize() {
        let old = crate::text::normalize(b"a\r\nfoo\r\n", "f").unwrap();
        let new = crate::text::normalize(b"\xEF\xBB\xBFz\r\na\r\nfoo\r\n", "f").unwrap();
        assert_eq!(relocate(&old, &new, 2, "foo"), Some(4));
    }

    #[test]
    fn quote_rules() {
        let t = "foo and foo";
        let e = from_quote(t, "foo", None, "a.md").unwrap_err();
        assert!(e.message.contains("--occurrence"), "{}", e.message);
        assert_eq!(from_quote(t, "foo", Some(2), "a.md").unwrap(), 8);
        assert!(from_quote(t, "foo", Some(3), "a.md").is_err());
        assert!(from_quote(t, "  ", None, "a.md").is_err());
        assert!(from_quote(t, "bar", None, "a.md").is_err());
    }

    #[test]
    fn range_rules() {
        let t = "é foo";
        assert_eq!(from_range(t, 3, 6).unwrap(), "foo");
        assert!(from_range(t, 1, 4).is_err(), "inside é");
        assert!(from_range(t, 4, 4).is_err());
        assert!(from_range(t, 3, 99).is_err());
        assert!(from_range(t, 2, 3).is_err(), "only whitespace");
        assert_eq!(parse_span("120-168", "--range").unwrap(), (120, 168));
        assert!(parse_span("12", "--range").is_err());
    }
}
