//! Text as the CLI and the plugin both see it: UTF-8, `\r\n` turned into `\n`,
//! BOM dropped. Quotes, byte offsets, blocks and hashes use this text.

use pulldown_cmark::{Event, LinkType, Options, Parser, Tag};
use sha2::{Digest, Sha256};
use trv_contract::{Block, Result, TrvError};

pub fn normalize(bytes: &[u8], what: &str) -> Result<String> {
    let bytes = bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(bytes);
    let text = std::str::from_utf8(bytes).map_err(|_| TrvError::invalid(format!("{what} is not UTF-8 text")))?;
    Ok(if text.contains("\r\n") { text.replace("\r\n", "\n") } else { text.to_string() })
}

pub fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    let mut s = String::with_capacity(64);
    for b in digest {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

fn options() -> Options {
    Options::ENABLE_TABLES
        | Options::ENABLE_FOOTNOTES
        | Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_GFM
}

/// Splits Markdown into top-level blocks with their byte ranges. Reference
/// link and footnote definitions used by a block are appended to its text.
pub fn blocks(text: &str) -> Vec<Block> {
    let parser = Parser::new_ext(text, options());
    let refs: Vec<(String, std::ops::Range<usize>)> = parser
        .reference_definitions()
        .iter()
        .map(|(label, def)| (label.to_lowercase(), def.span.clone()))
        .collect();

    struct Raw {
        from: usize,
        to: usize,
        refs: Vec<String>,
        notes: Vec<String>,
    }
    let mut raws: Vec<Raw> = Vec::new();
    let mut footnote_defs: Vec<(String, std::ops::Range<usize>)> = Vec::new();
    let mut depth = 0usize;
    let mut current: Option<Raw> = None;

    for (event, range) in parser.into_offset_iter() {
        match &event {
            Event::Start(tag) => {
                if depth == 0 {
                    if let Tag::FootnoteDefinition(label) = tag {
                        footnote_defs.push((label.to_lowercase(), range.clone()));
                    }
                    current = Some(Raw { from: range.start, to: range.end, refs: vec![], notes: vec![] });
                }
                if let (Tag::Link { link_type, id, .. } | Tag::Image { link_type, id, .. }, Some(c)) = (tag, current.as_mut())
                    && matches!(
                        link_type,
                        LinkType::Reference | LinkType::Collapsed | LinkType::Shortcut
                    )
                {
                    c.refs.push(id.to_lowercase());
                }
                depth += 1;
            }
            Event::End(_) => {
                depth = depth.saturating_sub(1);
                if depth == 0
                    && let Some(mut c) = current.take()
                {
                    c.to = range.end;
                    raws.push(c);
                }
            }
            Event::FootnoteReference(label) => {
                if let Some(c) = current.as_mut() {
                    c.notes.push(label.to_lowercase());
                }
            }
            _ if depth == 0 => raws.push(Raw { from: range.start, to: range.end, refs: vec![], notes: vec![] }),
            _ => {}
        }
    }

    raws.into_iter()
        .enumerate()
        .map(|(i, r)| {
            let to = trim_end(text, r.from, r.to);
            let mut body = text[r.from..to].to_string();
            let mut added: Vec<&std::ops::Range<usize>> = Vec::new();
            for label in &r.refs {
                if let Some((_, span)) = refs.iter().find(|(l, _)| l == label)
                    && !(span.start >= r.from && span.end <= r.to)
                    && !added.contains(&span)
                {
                    added.push(span);
                }
            }
            for label in &r.notes {
                if let Some((_, span)) = footnote_defs.iter().find(|(l, _)| l == label)
                    && !(span.start >= r.from && span.end <= r.to)
                    && !added.contains(&span)
                {
                    added.push(span);
                }
            }
            for span in added {
                body.push_str("\n\n");
                body.push_str(text[span.start..trim_end(text, span.start, span.end)].trim_end());
            }
            Block { id: format!("b{}", i + 1), from: r.from, to, text: body, offset: 0 }
        })
        .collect()
}

/// Drops trailing newlines from a block range so blocks never cover blank lines.
fn trim_end(text: &str, from: usize, to: usize) -> usize {
    let mut to = to.min(text.len());
    while to > from && text.as_bytes()[to - 1] == b'\n' {
        to -= 1;
    }
    to
}

/// Files shown as pictures or players instead of text, by extension.
pub fn is_media(path: &str) -> bool {
    const MEDIA: &[&str] = &[
        "png", "jpg", "jpeg", "gif", "webp", "avif", "bmp", "ico", "svg", "tif", "tiff", "heic", "pdf", "mp4", "mov", "webm",
        "mp3", "wav", "ogg", "m4a", "flac", "glb", "gltf", "stl",
    ];
    let ext = std::path::Path::new(path).extension().and_then(|e| e.to_str()).unwrap_or("");
    MEDIA.iter().any(|m| ext.eq_ignore_ascii_case(m))
}

/// Markdown files split into Markdown blocks; any other text file into code
/// blocks of `CODE_LINES` lines, fenced with the file extension as language.
pub fn blocks_for(path: &str, text: &str) -> Vec<Block> {
    if is_media(path) {
        return Vec::new();
    }
    let ext = std::path::Path::new(path).extension().and_then(|e| e.to_str()).unwrap_or("");
    if ["md", "markdown", "mdx"].iter().any(|m| ext.eq_ignore_ascii_case(m)) {
        return blocks(text);
    }
    const CODE_LINES: usize = 50;
    let lines: Vec<&str> = text.split_inclusive('\n').collect();
    let mut from = 0;
    let mut out = Vec::new();
    for (i, chunk) in lines.chunks(CODE_LINES).enumerate() {
        let src = chunk.concat();
        let longest = src.split(|c| c != '`').map(str::len).max().unwrap_or(0);
        let fence = "`".repeat((longest + 1).max(3));
        let head = format!("{fence}{ext}\n");
        let nl = if src.ends_with('\n') { "" } else { "\n" };
        out.push(Block {
            id: format!("b{}", i + 1),
            from,
            to: from + src.len(),
            offset: head.len(),
            text: format!("{head}{src}{nl}{fence}\n"),
        });
        from += src.len();
    }
    out
}

/// Id of the block holding byte `at`, else the block right after it.
pub fn block_of(blocks: &[Block], at: usize) -> Option<String> {
    blocks
        .iter()
        .find(|b| at >= b.from && at < b.to.max(b.from + 1))
        .or_else(|| blocks.iter().find(|b| b.from >= at))
        .map(|b| b.id.clone())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spans(text: &str) -> Vec<String> {
        blocks(text).into_iter().map(|b| text[b.from..b.to].to_string()).collect()
    }

    #[test]
    fn other_files_become_fenced_code_blocks_of_50_lines() {
        let t: String = (1..=120).map(|i| if i == 60 { "x = ```\n".to_string() } else { format!("k{i} = {i}\n") }).collect();
        let b = blocks_for("conf/app.toml", &t);
        assert_eq!(b.len(), 3);
        for blk in &b {
            assert_eq!(&blk.text[blk.offset..blk.offset + (blk.to - blk.from)], &t[blk.from..blk.to]);
        }
        assert_eq!(b[2].to, t.len());
        assert!(b[0].text.starts_with("```toml\n"));
        assert!(b[1].text.starts_with("````toml\n") && b[1].text.ends_with("\n````\n"));
        assert_eq!(blocks_for("a.MD", "# x\n")[0].offset, 0);
    }

    #[test]
    fn normalize_crlf_and_bom() {
        assert_eq!(normalize(b"\xEF\xBB\xBFa\r\nb\r\n", "f").unwrap(), "a\nb\n");
        assert_eq!(normalize(b"a\rb", "f").unwrap(), "a\rb");
        assert!(normalize(b"\xff", "f").is_err());
    }

    #[test]
    fn splits_top_level_blocks() {
        let t = "# Title\n\nPara one\nstill one.\n\n- a\n- b\n\n  nested para\n\n| x | y |\n|---|---|\n| 1 | 2 |\n\n```mermaid\ngraph TD\n\nA-->B\n```\n\n---\n";
        assert_eq!(
            spans(t),
            vec![
                "# Title",
                "Para one\nstill one.",
                "- a\n- b\n\n  nested para",
                "| x | y |\n|---|---|\n| 1 | 2 |",
                "```mermaid\ngraph TD\n\nA-->B\n```",
                "---",
            ]
        );
        let b = blocks(t);
        assert_eq!(b[0].id, "b1");
        assert_eq!(b[5].id, "b6");
    }

    #[test]
    fn appends_reference_and_footnote_definitions() {
        let t = "See [the docs][d] and a note[^n].\n\nOther.\n\n[d]: https://example.com\n\n[^n]: The note.\n";
        let b = blocks(t);
        assert_eq!(b[0].text, "See [the docs][d] and a note[^n].\n\n[d]: https://example.com\n\n[^n]: The note.");
        assert_eq!(b[1].text, "Other.");
        assert!(b.iter().any(|x| x.text == "[^n]: The note."));
    }

    #[test]
    fn offsets_are_utf8_bytes() {
        let t = "😀 émoji\n\nnext\n";
        let b = blocks(t);
        assert_eq!(b[1].from, "😀 émoji\n\n".len());
        assert_eq!(&t[b[1].from..b[1].to], "next");
        assert_eq!(block_of(&b, b[1].from + 1).as_deref(), Some("b2"));
    }
}
