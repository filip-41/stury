use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::formats::markdown::{
    MarkdownError, MarkdownOptions, inspect_markdown, parse_markdown, parse_markdown_with_options,
    validate_markdown, write_markdown,
};
use crate::host::NeverCancel;
use crate::model::facts::{FactKind, FactMask, FactStyle};
use crate::model::format::FormatId;
use crate::model::write::{WriteOptions, present_facts};
use crate::model::{NodeKind, TreeTape};

fn find_elem_tags(tape: &TreeTape<'_>) -> Vec<String> {
    let mut out = Vec::new();
    let nodes = tape.nodes();
    for (i, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::Element)
            && let Some(tag) = nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t))
        {
            out.push(String::from_utf8_lossy(tag).into_owned());
        }
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum TestInline {
    Text(String),
    RawHtml(String),
    Comment(String),
    Break,
    Code(String),
    Em {
        underscore: bool,
        children: Vec<TestInline>,
    },
    Strong {
        underscore: bool,
        children: Vec<TestInline>,
    },
    Del(Vec<TestInline>),
    Link {
        href: String,
        title: Option<String>,
        children: Vec<TestInline>,
        is_autolink: bool,
    },
    Image {
        src: String,
        alt: String,
        title: Option<String>,
    },
    FootnoteRef {
        label: String,
        slug: String,
    },
}

fn parse_inline_tree(
    input: &str,
    _in_table_cell: bool,
    refs: Option<&super::inline::RefLinkMap>,
    footnotes: Option<&super::inline::FootnoteDefSet>,
) -> Vec<TestInline> {
    use super::inline_fast::{InlineEmitSink, InlineScratch, push_normalized_code_span};

    enum Frame {
        Em(bool, Vec<TestInline>),
        Strong(bool, Vec<TestInline>),
        Del(Vec<TestInline>),
        Link(String, Option<String>, bool, Vec<TestInline>),
    }

    struct TreeSink {
        root: Vec<TestInline>,
        stack: Vec<Frame>,
    }

    impl TreeSink {
        fn push(&mut self, node: TestInline) {
            let target = match self.stack.last_mut() {
                Some(Frame::Em(_, c))
                | Some(Frame::Strong(_, c))
                | Some(Frame::Del(c))
                | Some(Frame::Link(_, _, _, c)) => c,
                None => &mut self.root,
            };
            if let TestInline::Text(s) = node {
                if let Some(TestInline::Text(prev)) = target.last_mut() {
                    prev.push_str(&s);
                    return;
                }
                target.push(TestInline::Text(s));
            } else {
                target.push(node);
            }
        }
    }

    impl<'a> InlineEmitSink<'a> for TreeSink {
        fn on_text(&mut self, s: &'a str) {
            self.push(TestInline::Text(String::from(s)));
        }
        fn on_text_bytes(&mut self, b: &[u8]) {
            if let Ok(s) = core::str::from_utf8(b) {
                self.push(TestInline::Text(String::from(s)));
            }
        }
        fn on_raw_html(&mut self, s: &'a str) {
            self.push(TestInline::RawHtml(String::from(s)));
        }
        fn on_comment(&mut self, body: &'a str) {
            self.push(TestInline::Comment(String::from(body)));
        }
        fn on_hard_break(&mut self) {
            self.push(TestInline::Break);
        }
        fn on_code_span(&mut self, raw: &'a str, space_trimmed: bool) {
            let mut s = String::new();
            push_normalized_code_span(&mut s, raw, space_trimmed);
            self.push(TestInline::Code(s));
        }
        fn on_open_em(&mut self, underscore: bool) {
            self.stack.push(Frame::Em(underscore, Vec::new()));
        }
        fn on_close_em(&mut self) {
            if let Some(Frame::Em(underscore, children)) = self.stack.pop() {
                self.push(TestInline::Em {
                    underscore,
                    children,
                });
            }
        }
        fn on_open_strong(&mut self, underscore: bool) {
            self.stack.push(Frame::Strong(underscore, Vec::new()));
        }
        fn on_close_strong(&mut self) {
            if let Some(Frame::Strong(underscore, children)) = self.stack.pop() {
                self.push(TestInline::Strong {
                    underscore,
                    children,
                });
            }
        }
        fn on_open_del(&mut self, _double: bool) {
            self.stack.push(Frame::Del(Vec::new()));
        }
        fn on_close_del(&mut self) {
            if let Some(Frame::Del(children)) = self.stack.pop() {
                self.push(TestInline::Del(children));
            }
        }
        fn on_open_link(&mut self, href: &str, title: Option<&str>, is_autolink: bool) {
            self.stack.push(Frame::Link(
                String::from(href),
                title.map(String::from),
                is_autolink,
                Vec::new(),
            ));
        }
        fn on_close_link(&mut self) {
            if let Some(Frame::Link(href, title, is_autolink, children)) = self.stack.pop() {
                self.push(TestInline::Link {
                    href,
                    title,
                    children,
                    is_autolink,
                });
            }
        }
        fn on_image(&mut self, src: &str, alt: &str, title: Option<&str>) {
            self.push(TestInline::Image {
                src: String::from(src),
                alt: String::from(alt),
                title: title.map(String::from),
            });
        }
        fn on_footnote_ref(&mut self, label: &'a str, slug: &str) {
            self.push(TestInline::FootnoteRef {
                label: String::from(label),
                slug: String::from(slug),
            });
        }
    }

    let mut scratch = InlineScratch::new();
    let mut sink = TreeSink {
        root: Vec::new(),
        stack: Vec::new(),
    };
    scratch.parse_and_emit(input, refs, footnotes, &mut sink);
    sink.root
}

fn find_elem_style(
    tape: &TreeTape<'_>,
    facts: &crate::model::facts::TreeFacts,
    tag: &str,
) -> Option<FactStyle> {
    let nodes = tape.nodes();
    for (i, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::Element)
            && let Some(t) = nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t))
            && t == tag.as_bytes()
        {
            for e in facts.facts_for(i as u32) {
                if let FactKind::Style(st) = e.kind {
                    return Some(st);
                }
            }
        }
    }
    None
}

#[test]
fn parses_core_commonmark_and_gfm_blocks_and_inlines() {
    let md = "\
---
title: Demo
tags: [a, b]
---

# Title ##

Setext H2
---------

Paragraph with *em*, _em2_, **strong**, __strong2__, ~~del~~, `code`, [link](https://example.com \"Example\"), and ![alt](img.png \"Img\").

> Quoted line 1
>
> > Nested quote

- [x] Done task
- [ ] Open task

3. Third item
4. Fourth item

```rust extra info
fn main() { println!(\"hi\"); }
```

~~~python
print(1)
~~~

    indented_code()

| Name | Code | Score |
| :--- | :---: | ---: |
| a\\|b | `x|y` | 42 |
| only_one |

---

<!-- html comment -->
";
    let (tape, facts) = parse_markdown(md.as_bytes()).expect("parse md");
    let facts = facts.expect("facts present");
    assert_eq!(tape.nodes()[0].kind(), Some(NodeKind::Document));

    let tags = find_elem_tags(&tape);
    for expected in [
        "frontmatter",
        "h1",
        "h2",
        "p",
        "em",
        "strong",
        "del",
        "code",
        "a",
        "img",
        "blockquote",
        "ul",
        "ol",
        "li",
        "input",
        "pre",
        "table",
        "thead",
        "tbody",
        "tr",
        "th",
        "td",
        "hr",
    ] {
        assert!(
            tags.iter().any(|t| t == expected),
            "missing <{expected}> in {tags:?}"
        );
    }

    // Default styles (ATX heading, backtick fence, tight lists) are omitted from TreeFacts.
    assert_eq!(find_elem_style(&tape, &facts, "h1"), None);
    assert_eq!(
        find_elem_style(&tape, &facts, "h2"),
        Some(FactStyle::Setext)
    );
    // First `<pre>` is a backtick fence (default omitted); `find_elem_style` finds the second
    // `<pre>` which is the `~~~python` fence (`FactStyle::TildeFence`).
    let first_pre_idx = tape
        .nodes()
        .iter()
        .enumerate()
        .find(|(i, n)| {
            n.kind() == Some(NodeKind::Element)
                && tape.nodes().get(i + 1).and_then(|t| tape.raw_bytes(*t)) == Some(b"pre")
        })
        .map(|(i, _)| i as u32)
        .unwrap();
    assert!(
        facts
            .facts_for(first_pre_idx)
            .iter()
            .all(|e| !matches!(e.kind, FactKind::Style(_)))
    );
    assert_eq!(
        find_elem_style(&tape, &facts, "pre"),
        Some(FactStyle::TildeFence)
    );
    assert_eq!(find_elem_style(&tape, &facts, "ul"), None);
    assert_eq!(find_elem_style(&tape, &facts, "ol"), None);

    // Verify present_facts matches native_facts for --facts-policy strict.
    let present = present_facts(&tape, Some(&facts));
    assert!(
        (present - FormatId::Markdown.caps().native_facts).is_empty(),
        "unexpected facts: {present}"
    );
    assert!(present.contains(FactMask::XML_ATTR));
    assert!(present.contains(FactMask::STYLE));
    assert!(present.contains(FactMask::COMMENT));

    // Verify inspect_markdown summary.
    let sum = inspect_markdown(md.as_bytes()).expect("inspect");
    assert_eq!(sum.frontmatter_lang.as_deref(), Some("yaml"));
    assert_eq!(sum.headings, [1, 1, 0, 0, 0, 0]);
    assert_eq!(sum.tables, 1);
    assert_eq!(sum.code_blocks, 3);
    assert_eq!(sum.code_langs, vec!["rust", "python"]);
    assert_eq!(sum.tasks_checked, 1);
    assert_eq!(sum.tasks_unchecked, 1);
}

#[test]
fn frontmatter_flavors_yaml_toml_json_and_unclosed() {
    for (src, lang) in [
        ("---\na: 1\n---\n\n# Hi\n", Some("yaml")),
        ("+++\na = 1\n+++\n\n# Hi\n", Some("toml")),
        (";;;\n{\"a\":1}\n;;;\n\n# Hi\n", Some("json")),
        ("---json\n{\"a\":1}\n---\n\n# Hi\n", Some("json")),
        ("---\n\n# Not frontmatter if unclosed\n", None),
    ] {
        let sum = inspect_markdown(src.as_bytes()).expect("inspect");
        assert_eq!(sum.frontmatter_lang.as_deref(), lang, "src={src:?}");
    }
}

#[test]
fn roundtrip_preserves_style_facts_and_fence_length() {
    let md = "\
---
k: v
---

# ATX

Setext
======

Sub
---

*star* and _under_ and **bstar** and __bunder__.

~~~rust
let s = \"~~~\";
~~~

```
nested ``` fence
````

    indented()

- tight 1
- tight 2

Between lists.

- loose 1

- loose 2
";
    let (tape, facts) = parse_markdown(md.as_bytes()).unwrap();
    let out = write_markdown(&tape, facts.as_ref(), &WriteOptions::default()).unwrap();
    let s = String::from_utf8(out).unwrap();
    assert!(s.contains("---\nk: v\n---"), "{s}");
    assert!(s.contains("# ATX"), "{s}");
    assert!(s.contains("Setext\n======"), "{s}");
    assert!(s.contains("Sub\n---"), "{s}");
    assert!(s.contains("*star*"), "{s}");
    assert!(s.contains("_under_"), "{s}");
    assert!(s.contains("**bstar**"), "{s}");
    assert!(s.contains("__bunder__"), "{s}");
    assert!(s.contains("~~~~rust"), "{s}");
    assert!(s.contains("    indented()"), "{s}");
    assert!(s.contains("- tight 1\n- tight 2"), "{s}");
    assert!(s.contains("- loose 1\n\n- loose 2"), "{s}");

    // Ensure code fence containing triple backticks gets 4-backtick fence.
    let backtick_md = "````md\n```rust\nfn f() {}\n```\n````\n";
    let (t2, f2) = parse_markdown(backtick_md.as_bytes()).unwrap();
    let out2 =
        String::from_utf8(write_markdown(&t2, f2.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(out2.starts_with("````md\n```rust"), "{out2}");
}

#[test]
fn adversarial_inputs_are_linear_and_enforce_limits() {
    // 100 KB repeated inline delimiter patterns must complete cleanly without backtracking blowup.
    for ch in ['*', '_', '[', '`', '|', '>', '#'] {
        let s: String = core::iter::repeat_n(ch, 100_000).collect();
        let res = parse_markdown(s.as_bytes());
        if ch == '>' {
            let _ = res;
        } else {
            assert!(res.is_ok(), "failed on 100KB of {ch:?}: {res:?}");
        }
    }

    let unclosed_links = "[a](b".repeat(5_000);
    assert!(parse_markdown(unclosed_links.as_bytes()).is_ok());

    let many_em = "*a* ".repeat(10_000);
    assert!(parse_markdown(many_em.as_bytes()).is_ok());

    let unclosed_fence = "```\nline\n".repeat(1_000);
    assert!(parse_markdown(unclosed_fence.as_bytes()).is_ok());

    let unclosed_comment = "<!-- ".repeat(5_000);
    assert!(parse_markdown(unclosed_comment.as_bytes()).is_ok());

    let deep_bq = format!("{}hi\n", "> ".repeat(200));
    assert_eq!(
        validate_markdown(
            deep_bq.as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );

    let many_paras = "para\n\n".repeat(100);
    let node_opts = MarkdownOptions {
        max_nodes: 10,
        ..Default::default()
    };
    assert_eq!(
        parse_markdown_with_options(many_paras.as_bytes(), &node_opts, &NeverCancel).err(),
        Some(MarkdownError::NodeLimitExceeded)
    );

    let byte_opts = MarkdownOptions {
        max_bytes: 8,
        ..Default::default()
    };
    assert_eq!(
        validate_markdown(b"0123456789", &byte_opts, &NeverCancel),
        Err(MarkdownError::ByteLimitExceeded)
    );

    assert_eq!(
        validate_markdown(b"\xFF\xFE\xFD", &MarkdownOptions::default(), &NeverCancel),
        Err(MarkdownError::InvalidUtf8)
    );
}

#[test]
fn adversarial_quadratic_and_deep_nesting_stay_linear_and_stack_safe() {
    // Unclosed link tails with a single trailing `)`.
    let bad_tails = format!("{})", "[a](x ".repeat(10_000));
    assert!(parse_markdown(bad_tails.as_bytes()).is_ok());

    // Deeply nested unclosed `[` followed by many complete links.
    let nested_brackets = format!("{}{}", "[".repeat(20_000), "[a](b)".repeat(5_000));
    assert!(parse_markdown(nested_brackets.as_bytes()).is_ok());

    // Unclosed `![` openers followed by many non-image links must stay linear.
    let image_brackets = format!("{}{}", "![".repeat(20_000), "[a](b)".repeat(20_000));
    assert!(parse_markdown(image_brackets.as_bytes()).is_ok());

    // Many blank lines inside a list item.
    let many_blanks = format!("- a\n{}  b\n", "\n".repeat(20_000));
    assert!(parse_markdown(many_blanks.as_bytes()).is_ok());

    // Deep inline emphasis and image nesting must not overflow the call stack.
    let deep_em = format!("{}x{}", "*".repeat(50_000), "*".repeat(50_000));
    assert!(parse_markdown(deep_em.as_bytes()).is_ok());

    let deep_img = format!("{}x{}", "![".repeat(20_000), "](u)".repeat(20_000));
    assert!(parse_markdown(deep_img.as_bytes()).is_ok());

    // Huge whitespace run inside link parens must stay O(N).
    let ws_link = format!("[a]({})", " ".repeat(50_000));
    assert!(parse_markdown(ws_link.as_bytes()).is_ok());
}

#[test]
fn edge_cases_frontmatter_comments_tables_lists_and_styles() {
    // Thematic-break pair MUST NOT be swallowed as frontmatter.
    let hr_pair = "---\n\n# Heading\n\n---\n";
    let sum = inspect_markdown(hr_pair.as_bytes()).unwrap();
    assert_eq!(sum.frontmatter_lang, None);
    assert_eq!(sum.headings[0], 1);

    // Block HTML comment MUST preserve trailing text on the closing line.
    let (ct, _) = parse_markdown(b"<!-- note --> hello world\n").unwrap();
    let has_comment = ct
        .nodes()
        .iter()
        .any(|n| n.kind() == Some(NodeKind::Comment));
    let has_trailing = ct
        .nodes()
        .iter()
        .any(|n| n.kind() == Some(NodeKind::Text) && ct.raw_bytes(*n) == Some(b"hello world"));
    assert!(has_comment && has_trailing);

    // Abrupt closing comment `<!--->` preserves raw HTML verbatim without swallowing next line.
    let (ab, _) = parse_markdown(b"<!---> after\nnext\n").unwrap();
    assert!(ab.nodes().iter().any(|n| {
        n.kind() == Some(NodeKind::Text)
            && (n.flags() & crate::model::node_flags::IS_RAW_HTML) != 0
            && ab.raw_bytes(*n) == Some(b"<!---> after")
    }));
    assert!(ab.nodes().iter().any(|n| {
        n.kind() == Some(NodeKind::Text)
            && (n.flags() & crate::model::node_flags::IS_RAW_HTML) == 0
            && ab.raw_bytes(*n) == Some(b"next")
    }));

    // GFM §4.10 table backslash runs (ONLY `\|` escapes `|`, including inside code spans;
    // `\` before other chars does not prevent splitting on `|`; `` `a\` | `b` `` splits into
    // 2 cells) & code-span pipe roundtrip.
    let tbl = "\
| A | B |
| --- | --- |
| foo\\\\|bar | ok1 |
| foo\\\\ | bar |
| \\`a|b\\` |
| `a\\` | `b` |
| `x\\|y` | `x\\\\|y` |
";
    let (tt, tf) = parse_markdown(tbl.as_bytes()).unwrap();
    let td_texts: Vec<String> = tt
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tt.raw_bytes(*n)
                .map(|b| String::from_utf8_lossy(b).into_owned())
        })
        .collect();
    assert!(
        td_texts.iter().any(|t| t == "foo|bar"),
        "GFM §4.10 `foo\\\\|bar` must unescape `\\|` into single cell 'foo|bar': {td_texts:?}"
    );
    assert!(
        td_texts.iter().any(|t| t == "bar"),
        "expected split 'bar' cell in {td_texts:?}"
    );
    assert!(
        td_texts.iter().any(|t| t == "b`"),
        "expected split 'b`' cell in {td_texts:?}"
    );
    assert!(
        td_texts.iter().any(|t| t == "a\\"),
        "expected code cell 'a\\' in {td_texts:?}"
    );
    assert!(
        td_texts.iter().any(|t| t == "b"),
        "expected code cell 'b' in {td_texts:?}"
    );
    assert!(
        td_texts.iter().any(|t| t == "x\\|y"),
        "GFM §4.10 `` `x\\\\|y` `` must preserve literal backslash in code span: {td_texts:?}"
    );

    let rt = String::from_utf8(write_markdown(&tt, tf.as_ref(), &WriteOptions::default()).unwrap())
        .unwrap();
    assert!(rt.contains("`x\\|y`"), "code span pipe escaped: {rt}");
    let (tt2, _) = parse_markdown(rt.as_bytes()).unwrap();
    let saw_code_xy = tt2.nodes().iter().enumerate().any(|(i, n)| {
        n.kind() == Some(NodeKind::Element)
            && tt2.nodes().get(i + 1).and_then(|t| tt2.raw_bytes(*t)) == Some(b"code")
            && tt2.nodes().get(i + 2).and_then(|t| tt2.raw_bytes(*t)) == Some(b"x|y")
    });
    assert!(saw_code_xy, "roundtrip lost <code>x|y</code> in {rt}");

    // Table body MUST terminate on blockquote, list marker, and HTML comment.
    let tbl_end = "\
| H |
| --- |
| r1 |
> quote
| H2 |
| --- |
| r2 |
- item
| H3 |
| --- |
| r3 |
<!-- c -->
";
    let sum_end = inspect_markdown(tbl_end.as_bytes()).unwrap();
    assert_eq!(sum_end.tables, 3);

    // Partial tab stripping & blockquote tab handling.
    let (bt, _) = parse_markdown(b">\tcode\n").unwrap();
    assert!(find_elem_tags(&bt).iter().any(|t| t == "blockquote"));

    // List item with 5+ trailing spaces or tab exceeding 4 cols emits `<pre><code>`.
    let (lit, _) = parse_markdown(b"-     code()\n").unwrap();
    assert!(find_elem_tags(&lit).iter().any(|t| t == "pre"));

    let (lit_tab, _) = parse_markdown(b"-\t  code\n").unwrap();
    let tab_tags = find_elem_tags(&lit_tab);
    assert!(
        tab_tags.iter().any(|t| t == "pre") && tab_tags.iter().any(|t| t == "code"),
        "expected <pre><code> for tab-indented list item, got {tab_tags:?}"
    );

    // Escaped `>` inside `<...>` URL destination parses cleanly.
    let (lt_url, _) = parse_markdown(b"[x](<https://example.com/a\\>b>)\n").unwrap();
    assert!(find_elem_tags(&lt_url).iter().any(|t| t == "a"));
    assert!(
        lt_url
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr)
                && lt_url.raw_bytes(*n) == Some(b"https://example.com/a>b"))
    );

    // `MarkdownWriteOptions { preserve_styles: false }` emits ATX + backtick + `*`.
    let style_md = "Setext\n======\n\n~~~rust\nx()\n~~~\n\n_under_\n";
    let (st, sf) = parse_markdown(style_md.as_bytes()).unwrap();
    let mut w = super::MarkdownWriter::with_options(super::MarkdownWriteOptions {
        base: WriteOptions::default(),
        preserve_styles: false,
        max_width: None,
    })
    .unwrap();
    let mut out = Vec::new();
    use crate::model::write::FormatWriter;
    w.write_tree(&st, sf.as_ref(), &mut out).unwrap();
    w.finish(&mut out).unwrap();
    let s = String::from_utf8(out).unwrap();
    assert!(s.contains("# Setext"), "{s}");
    assert!(s.contains("```rust"), "{s}");
    assert!(s.contains("*under*"), "{s}");

    // Fence info string containing backtick switches to `~~~`.
    let (ft, ff) = parse_markdown(b"~~~lang`tick\nbody\n~~~\n").unwrap();
    let fout =
        String::from_utf8(write_markdown(&ft, ff.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(fout.starts_with("~~~lang`tick"), "{fout}");

    // Long delim run inside link destination (`[a](https://example.com/a****b)`).
    let (dlt, dlf) = parse_markdown(b"[a](https://example.com/a****b)\n").unwrap();
    assert!(find_elem_tags(&dlt).iter().any(|t| t == "a"));
    let dlout =
        String::from_utf8(write_markdown(&dlt, dlf.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(dlout.contains("https://example.com/a****b"), "{dlout}");
}

#[test]
fn streaming_scan_and_validate_across_chunk_boundaries_and_exclusion_zones() {
    use crate::formats::markdown::{
        HeadingStyle, inspect_markdown_read_at, read_markdown_slice, scan_markdown_read_at,
        validate_markdown_read_at,
    };
    use crate::host::{IoError, ReadAt};

    struct NonSliceReadAt(Vec<u8>);
    impl ReadAt for NonSliceReadAt {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
            let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
            let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
            if end > self.0.len() {
                return Err(IoError::UnexpectedEof);
            }
            buf.copy_from_slice(&self.0[start..end]);
            Ok(())
        }
    }

    // Place a 4-byte emoji straddling the 64 KiB boundary AND a `\r\n` split across 128 KiB.
    let mut bytes = Vec::new();
    bytes.extend_from_slice(b"\xEF\xBB\xBF---\ntitle: Stream\n---\n\n# Intro\n\n");
    // Pad so 4-byte emoji starts at byte 65534 (2 bytes in chunk 0, 2 bytes in chunk 1).
    let target1 = 65_534usize;
    assert!(bytes.len() < target1);
    let pad1 = target1 - bytes.len();
    bytes.extend(core::iter::repeat_n(b'a', pad1));
    bytes.extend_from_slice("😀".as_bytes()); // bytes 65534..65538
    bytes.extend_from_slice(b"\n\n## Intro\n\n");
    // Exclusion zones: fenced code, indented code, HTML comment, Type 1 HTML, blockquote Setext.
    bytes.extend_from_slice(
        b"```rust,no_run\n# Not a heading\n| Not | Table |\n| --- | --- |\n```\n\n\
          \x20\x20\x20\x20# Indented not heading\n\n\
          <!--\n# Comment not heading\n-->\n\n\
          <pre>\n# Type1 not heading\n</pre>\n\n\
          > Quoted\n> ---\n\n\
          Setext Title\n============\n\n\
          - [x] Done\n- [ ] Todo\n\n",
    );
    // Pad so `\r` sits at byte 131_071 (end of chunk 1) and `\n` sits at 131_072 (start of chunk 2).
    let target2 = 131_071usize;
    if bytes.len() < target2 {
        let pad2 = target2 - bytes.len();
        bytes.extend(core::iter::repeat_n(b'b', pad2));
    }
    bytes.extend_from_slice(b"\r\n### Tail\n");

    let expected_lines = bytes.iter().filter(|&&b| b == b'\n').count() as u64;
    let ra = NonSliceReadAt(bytes.clone());
    let opts = MarkdownOptions::default();

    validate_markdown_read_at(&ra, &opts, &NeverCancel).expect("chunked validate");
    let idx = scan_markdown_read_at(&ra, &opts, &NeverCancel).expect("chunked scan");
    assert_eq!(idx.stats.lines, expected_lines);
    assert_eq!(idx.stats.bytes, bytes.len() as u64);
    assert_eq!(idx.frontmatter.as_ref().map(|f| f.lang), Some("yaml"));
    // Verify BOM offsets are exact file offsets so slicing works.
    let fm = idx.frontmatter.as_ref().unwrap();
    let fm_body = read_markdown_slice(&ra, fm.body_start..fm.body_end, &opts).unwrap();
    assert_eq!(fm_body, b"title: Stream");

    // Only real top-level headings appear (none from exclusion zones or blockquote Setext).
    let titles: Vec<(&str, u8, &str, HeadingStyle)> = idx
        .headings
        .iter()
        .map(|h| (h.title.as_str(), h.level, h.slug.as_str(), h.style))
        .collect();
    assert_eq!(
        titles,
        vec![
            ("Intro", 1, "intro", HeadingStyle::Atx),
            ("Intro", 2, "intro-1", HeadingStyle::Atx),
            ("Setext Title", 1, "setext-title", HeadingStyle::Setext),
            ("Tail", 3, "tail", HeadingStyle::Atx),
        ]
    );
    assert_eq!(idx.heading_path(1), "Intro > Intro");
    assert_eq!(idx.heading_path(3), "Setext Title > Tail");
    assert_eq!(idx.code_blocks.len(), 2);
    assert_eq!(idx.code_blocks[0].lang, "rust");
    assert_eq!(idx.code_blocks[0].info, "no_run");
    assert_eq!(idx.tables.len(), 0);

    let sum = inspect_markdown_read_at(&ra, &opts, &NeverCancel).unwrap();
    assert_eq!(sum.sections, 4);
    assert_eq!(sum.lines, expected_lines);
    assert_eq!(sum.code_langs, vec!["rust"]);
    assert_eq!(sum.tasks_checked, 1);
    assert_eq!(sum.tasks_unchecked, 1);

    // Truncated multi-byte UTF-8 at EOF must fail validation.
    let mut bad = vec![b'x'; 65_535];
    bad.push(0xE2); // incomplete 3-byte UTF-8 lead at chunk boundary / EOF
    assert_eq!(
        validate_markdown_read_at(&NonSliceReadAt(bad), &opts, &NeverCancel),
        Err(MarkdownError::InvalidUtf8)
    );

    // Single-line 160 KiB file with zero newlines validates cleanly in O(1) RAM.
    let single_line = NonSliceReadAt(vec![b'z'; 160 * 1024]);
    validate_markdown_read_at(&single_line, &opts, &NeverCancel).unwrap();
    let sl_idx = scan_markdown_read_at(&single_line, &opts, &NeverCancel).unwrap();
    assert_eq!(sl_idx.stats.lines, 1);
}

#[test]
fn generic_demand_sink_skip_stop_abort_and_real_offsets() {
    use crate::formats::markdown::parse_markdown_with_sink;
    use crate::model::{DemandSink, NodeRole, SinkAction};

    struct RecordingSink {
        mode: u8, // 0=record, 1=skip_second_section, 2=stop_after_h1, 3=abort_on_p
        events: Vec<(u8, u64, String)>, // (0=open, 1=close, 2=scalar)
        seen_sections: usize,
        last_tag_was_h1: bool,
    }
    impl DemandSink for RecordingSink {
        const CAN_SKIP: bool = true;
        type Regs = ();
        fn init_regs(&mut self) {}
        fn on_open(
            &mut self,
            (): (),
            offset: u64,
            kind: NodeKind,
            _role: NodeRole,
        ) -> ((), SinkAction) {
            self.events.push((0, offset, format!("{kind:?}")));
            if self.mode == 1 && kind == NodeKind::Element {
                // Skip the 2nd `<section>` element cleanly (suppresses inner callbacks & on_close).
                if self.seen_sections == 1 && self.last_tag_was_h1 {
                    self.seen_sections += 1;
                    self.last_tag_was_h1 = false;
                    return ((), SinkAction::SkipSubtree);
                }
            }
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), offset: u64, kind: NodeKind) -> ((), SinkAction) {
            self.events.push((1, offset, format!("{kind:?}")));
            if self.mode == 2 && kind == NodeKind::Element && self.last_tag_was_h1 {
                self.last_tag_was_h1 = false;
                return ((), SinkAction::Stop);
            }
            if self.mode == 4 && kind == NodeKind::Element && self.last_tag_was_h1 {
                self.last_tag_was_h1 = false;
                return ((), SinkAction::SkipRestOfContainer);
            }
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            offset: u64,
            _len: u32,
            _kind: NodeKind,
            _role: NodeRole,
            _flags: u16,
        ) -> ((), SinkAction) {
            self.events.push((2, offset, String::from("span")));
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            bytes: &[u8],
            kind: NodeKind,
            role: NodeRole,
            _flags: u16,
        ) -> ((), SinkAction) {
            let s = String::from_utf8_lossy(bytes).into_owned();
            if kind == NodeKind::String && role == NodeRole::Key {
                if s == "section" {
                    self.seen_sections += 1;
                }
                if s == "h1" {
                    self.last_tag_was_h1 = true;
                }
                if self.mode == 3 && s == "p" {
                    return ((), SinkAction::Abort);
                }
            }
            self.events.push((2, 0, s));
            ((), SinkAction::Continue)
        }
        fn finish_regs(&mut self, (): ()) {}
    }

    let md = b"# One\n\nPara one.\n\n# Two\n\nPara two.\n";
    let opts = MarkdownOptions::default();

    // Full record: verify real non-zero closing offsets.
    let mut rec = RecordingSink {
        mode: 0,
        events: Vec::new(),
        seen_sections: 0,
        last_tag_was_h1: false,
    };
    let consumed = parse_markdown_with_sink(md, &opts, &NeverCancel, &mut rec).unwrap();
    assert_eq!(consumed, md.len());
    let doc_close = rec.events.last().unwrap();
    assert_eq!(doc_close.0, 1);
    assert!(
        doc_close.1 > 0,
        "expected real closing offset, got {doc_close:?}"
    );

    // SkipSubtree suppresses inner callbacks and matching on_close of the skipped element.
    let mut skipper = RecordingSink {
        mode: 1,
        events: Vec::new(),
        seen_sections: 0,
        last_tag_was_h1: false,
    };
    parse_markdown_with_sink(md, &opts, &NeverCancel, &mut skipper).unwrap();
    assert!(
        skipper.events.len() < rec.events.len(),
        "SkipSubtree did not skip nodes"
    );
    let opens = skipper.events.iter().filter(|e| e.0 == 0).count();
    let closes = skipper.events.iter().filter(|e| e.0 == 1).count();
    assert_eq!(
        opens,
        closes + 1,
        "SkipSubtree must suppress on_close for the skipped container"
    );

    // SkipRestOfContainer skips remaining siblings in the section and fires enclosing on_close once.
    let mut rest_skip = RecordingSink {
        mode: 4,
        events: Vec::new(),
        seen_sections: 0,
        last_tag_was_h1: false,
    };
    parse_markdown_with_sink(md, &opts, &NeverCancel, &mut rest_skip).unwrap();
    assert!(
        !rest_skip.events.iter().any(|e| e.2 == "p"),
        "SkipRestOfContainer must skip <p>"
    );
    let ropens = rest_skip.events.iter().filter(|e| e.0 == 0).count();
    let rcloses = rest_skip.events.iter().filter(|e| e.0 == 1).count();
    assert_eq!(
        ropens, rcloses,
        "SkipRestOfContainer must still fire enclosing on_close"
    );

    // Stop early after h1 close.
    let mut stopper = RecordingSink {
        mode: 2,
        events: Vec::new(),
        seen_sections: 0,
        last_tag_was_h1: false,
    };
    let stop_off = parse_markdown_with_sink(md, &opts, &NeverCancel, &mut stopper).unwrap();
    assert!(
        stop_off < md.len(),
        "expected early stop before EOF: {stop_off} vs {}",
        md.len()
    );
    assert!(!stopper.events.iter().any(|e| e.2 == "p"));

    // Abort on `<p>` returns `SinkAborted`.
    let mut aborter = RecordingSink {
        mode: 3,
        events: Vec::new(),
        seen_sections: 0,
        last_tag_was_h1: false,
    };
    assert_eq!(
        parse_markdown_with_sink(md, &opts, &NeverCancel, &mut aborter),
        Err(MarkdownError::SinkAborted)
    );
}

#[test]
fn parser_inline_gfm_and_writer_edge_cases() {
    use crate::formats::markdown::{MarkdownWriteOptions, MarkdownWriter, write_markdown_at};
    use crate::model::node_flags;
    use crate::model::write::FormatWriter;

    // 1. Unclosed title in link 1 must not prevent parsing link 2.
    let md1 = b"[a](url \"unclosed) and [b](https://ok.example)\n";
    let (t1, _) = parse_markdown(md1).unwrap();
    assert!(
        t1.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr)
                && t1.raw_bytes(*n) == Some(b"https://ok.example")),
        "second link was disabled by dead_paren_pos"
    );

    // 2. kill_tokens_until straddling backtick inside URL must preserve following *em* & `code`.
    let md2 = b"[a](https://ex.com/`x) *em* `code`\n";
    let (t2, _) = parse_markdown(md2).unwrap();
    let tags2 = find_elem_tags(&t2);
    assert!(tags2.iter().any(|t| t == "a"), "{tags2:?}");
    assert!(tags2.iter().any(|t| t == "em"), "{tags2:?}");
    assert!(tags2.iter().any(|t| t == "code"), "{tags2:?}");

    // 3. Block-aware ref defs: indented code untouched, paragraph not interrupted, multi-line ref
    //    def resolves, footnote def not eaten.
    let md3 = concat!(
        "    [ind]: /not-a-ref\n\n",
        "Para line\n[para]: /not-a-ref2\n\n",
        "See [ok][multi] and note[^1] and literal[^missing].\n\n",
        "[multi]:\n  https://multi.example\n  \"Multi Title\"\n\n",
        "[^1]: Footnote body.\n\n    Second para.\n",
    );
    let (t3, f3) = parse_markdown(md3.as_bytes()).unwrap();
    let tags3 = find_elem_tags(&t3);
    assert!(tags3.iter().any(|t| t == "pre"), "{tags3:?}");
    assert!(tags3.iter().any(|t| t == "sup"), "{tags3:?}");
    assert!(tags3.iter().any(|t| t == "div"), "{tags3:?}");
    assert!(
        t3.nodes().iter().any(|n| n.kind() == Some(NodeKind::Attr)
            && t3.raw_bytes(*n) == Some(b"https://multi.example")),
        "multi-line ref def failed"
    );
    assert!(
        t3.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr) && t3.raw_bytes(*n) == Some(b"Multi Title")),
        "multi-line ref title failed"
    );
    assert!(
        t3.nodes().iter().any(|n| n.kind() == Some(NodeKind::Text)
            && t3
                .raw_bytes(*n)
                .is_some_and(|b| b.windows(10).any(|w| w == b"[^missing]"))),
        "unmatched footnote ref should remain literal text"
    );
    let rt3 =
        String::from_utf8(write_markdown(&t3, f3.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(rt3.contains("[^1]"), "{rt3}");
    assert!(rt3.contains("[^1]: Footnote body."), "{rt3}");
    assert!(rt3.contains("    Second para."), "{rt3}");

    // 4. Raw HTML block & inline passthrough + NUL sanitization.
    let md4 = b"<details>\n<summary>Hi\0</summary>\n</details>\n\nPress <kbd>Ctrl\0</kbd> now.\n";
    let (t4, f4) = parse_markdown(md4).unwrap();
    let raw_nodes: Vec<String> = t4
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text) && (n.flags() & node_flags::IS_RAW_HTML) != 0)
        .filter_map(|n| {
            t4.raw_bytes(*n)
                .map(|b| String::from_utf8_lossy(b).into_owned())
        })
        .collect();
    assert!(
        raw_nodes
            .iter()
            .any(|s| s.contains("<details>") && s.contains('\u{FFFD}')),
        "{raw_nodes:?}"
    );
    assert!(raw_nodes.iter().any(|s| s == "<kbd>"), "{raw_nodes:?}");
    assert!(!raw_nodes.iter().any(|s| s.contains('\0')), "{raw_nodes:?}");
    let rt4 =
        String::from_utf8(write_markdown(&t4, f4.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(
        rt4.contains("<details>") && rt4.contains("<kbd>"),
        "raw HTML escaped: {rt4}"
    );

    // 5. GFM extended autolinks, callouts, multi-line TOML array frontmatter, leading blank line
    //    frontmatter, tight-list Setext/table, blockquote fence/Setext lazy continuation guards.
    let md5 = concat!(
        "+++\n\ntags = [\n\"a\",\n\"b\"\n]\n+++\n\n",
        "> [!WARNING]\n> Watch out.\n\n",
        "Visit https://example.org/a(b). and www.example.net/x! or hi@example.io today.\n\n",
        "- Heading\n  ---\n\n",
        "- | K |\n  | --- |\n  | V |\n\n",
        "> ```\nnot lazy inside fence\n",
    );
    let (t5, f5) = parse_markdown(md5.as_bytes()).unwrap();
    let tags5 = find_elem_tags(&t5);
    assert!(tags5.iter().any(|t| t == "frontmatter"), "{tags5:?}");
    assert!(
        tags5.iter().any(|t| t == "h2"),
        "tight list Setext failed: {tags5:?}"
    );
    assert!(
        tags5.iter().any(|t| t == "table"),
        "tight list table failed: {tags5:?}"
    );
    let attrs5: Vec<String> = t5
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Attr))
        .filter_map(|n| {
            t5.raw_bytes(*n)
                .map(|b| String::from_utf8_lossy(b).into_owned())
        })
        .collect();
    assert!(attrs5.iter().any(|a| a == "warning"), "{attrs5:?}");
    assert!(
        attrs5.iter().any(|a| a == "https://example.org/a(b)"),
        "{attrs5:?}"
    );
    assert!(
        attrs5.iter().any(|a| a == "http://www.example.net/x"),
        "{attrs5:?}"
    );
    assert!(
        attrs5.iter().any(|a| a == "mailto:hi@example.io"),
        "{attrs5:?}"
    );
    let rt5 =
        String::from_utf8(write_markdown(&t5, f5.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(rt5.contains("> [!WARNING]\n> Watch out."), "{rt5}");

    // 6. Context-aware writer escaping + multi-line Setext + trailing blank line in code +
    //    indented code after list + streaming nested lists + max_width wrapping + write_markdown_at.
    let prose = "Use snake_case_id and 2 * 3 and arr[0] and x < y with `code` and [link](https://example.com/long/path).\n";
    let (tp, fp) = parse_markdown(prose.as_bytes()).unwrap();
    let rtp =
        String::from_utf8(write_markdown(&tp, fp.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(
        rtp.contains("snake_case_id"),
        "over-escaped underscore: {rtp}"
    );
    assert!(rtp.contains("2 * 3"), "over-escaped asterisk: {rtp}");
    assert!(rtp.contains("arr[0]"), "over-escaped brackets: {rtp}");
    assert!(rtp.contains("x < y"), "over-escaped lt: {rtp}");

    // max_width wrapping preserves links unbroken.
    let mut wrapped = Vec::new();
    let mut mw = MarkdownWriter::with_options(MarkdownWriteOptions {
        base: WriteOptions::default(),
        preserve_styles: true,
        max_width: Some(30),
    })
    .unwrap();
    mw.write_tree(&tp, fp.as_ref(), &mut wrapped).unwrap();
    mw.finish(&mut wrapped).unwrap();
    let ws = String::from_utf8(wrapped).unwrap();
    assert!(ws.contains("[link](https://example.com/long/path)"), "{ws}");
    assert!(ws.lines().count() >= 3, "expected paragraph wrap: {ws:?}");

    // Multi-line Setext + trailing blank line in fenced code + `---json` frontmatter fallback.
    let edge_rt = "Line 1\nLine 2\n======\n\n```rust,no_run\nfn f() {}\n\n```\n";
    let (te, fe) = parse_markdown(edge_rt.as_bytes()).unwrap();
    assert_eq!(
        find_elem_style(&te, fe.as_ref().unwrap(), "h1"),
        Some(FactStyle::Setext)
    );
    let rte =
        String::from_utf8(write_markdown(&te, fe.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(rte.contains("Line 1\nLine 2\n======"), "{rte}");
    assert!(rte.contains("```rust no_run\nfn f() {}\n\n```"), "{rte}");

    // Indented code block (`FactStyle::IndentedCode`) immediately after a `<ul>` must upgrade to
    // a fenced code block so CommonMark §5.3 does not absorb it into the list item.
    {
        use crate::model::facts::TreeFacts;
        use crate::model::{DemandSink, NodeRole, TapeSink, hash_name16, node_ns, pack_element_lo};
        let mut sink = TapeSink::new(&[]);
        let mut r = sink.init_regs();
        let (nr, _) = sink.on_open(r, 0, NodeKind::Document, NodeRole::Value);
        r = nr;
        let lo_ul = pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"ul"));
        let (nr, _) = sink.on_open(r, lo_ul, NodeKind::Element, NodeRole::Value);
        r = nr;
        let (nr, _) = sink.on_scalar_bytes(r, b"ul", NodeKind::String, NodeRole::Key, 0);
        r = nr;
        let lo_li = pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"li"));
        let (nr, _) = sink.on_open(r, lo_li, NodeKind::Element, NodeRole::Value);
        r = nr;
        let (nr, _) = sink.on_scalar_bytes(r, b"li", NodeKind::String, NodeRole::Key, 0);
        r = nr;
        let (nr, _) = sink.on_scalar_bytes(r, b"item", NodeKind::Text, NodeRole::Value, 0);
        r = nr;
        let (nr, _) = sink.on_close(r, 0, NodeKind::Element);
        r = nr;
        let (nr, _) = sink.on_close(r, 0, NodeKind::Element);
        r = nr;
        let pre_idx = 6u32;
        let lo_pre = pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"pre"));
        let (nr, _) = sink.on_open(r, lo_pre, NodeKind::Element, NodeRole::Value);
        r = nr;
        let (nr, _) = sink.on_scalar_bytes(r, b"pre", NodeKind::String, NodeRole::Key, 0);
        r = nr;
        let lo_code = pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"code"));
        let (nr, _) = sink.on_open(r, lo_code, NodeKind::Element, NodeRole::Value);
        r = nr;
        let (nr, _) = sink.on_scalar_bytes(r, b"code", NodeKind::String, NodeRole::Key, 0);
        r = nr;
        let (nr, _) =
            sink.on_scalar_bytes(r, b"after_list()\n", NodeKind::Text, NodeRole::Value, 0);
        r = nr;
        let (nr, _) = sink.on_close(r, 0, NodeKind::Element);
        r = nr;
        let (nr, _) = sink.on_close(r, 0, NodeKind::Element);
        r = nr;
        let (nr, _) = sink.on_close(r, 0, NodeKind::Document);
        sink.finish_regs(nr);
        let list_pre_tape = sink.finish(0).unwrap();
        let mut list_pre_facts = TreeFacts::new();
        list_pre_facts.push(pre_idx, FactKind::Style(FactStyle::IndentedCode));
        list_pre_facts.finalize();
        let lp_out = String::from_utf8(
            write_markdown(
                &list_pre_tape,
                Some(&list_pre_facts),
                &WriteOptions::default(),
            )
            .unwrap(),
        )
        .unwrap();
        assert!(
            lp_out.contains("- item\n\n```\nafter_list()\n```"),
            "indented code after list was not upgraded to fence: {lp_out}"
        );
    }

    // `---json` frontmatter delimiter fallback when JSON body contains `;;;`.
    {
        let json_fm = b"---json\n{\"sep\": \";;;\"\n;;;\n}\n---\n\n# Body\n";
        let (jt, jf) = parse_markdown(json_fm).unwrap();
        let jout =
            String::from_utf8(write_markdown(&jt, jf.as_ref(), &WriteOptions::default()).unwrap())
                .unwrap();
        assert!(
            jout.starts_with("---json\n"),
            "expected ---json fallback: {jout}"
        );
    }

    // Deeply nested lists stream cleanly.
    let nested = "- outer\n  - mid\n    - inner\n- second\n";
    let (tn, fn_) = parse_markdown(nested.as_bytes()).unwrap();
    let rtn =
        String::from_utf8(write_markdown(&tn, fn_.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert_eq!(rtn, nested);

    // write_markdown_at writes a single `<section>` subtree.
    let two_sec = b"# First\n\nAlpha.\n\n# Second\n\nBeta.\n";
    let (ts, fs) = parse_markdown(two_sec).unwrap();
    let second_sec = ts
        .nodes()
        .iter()
        .enumerate()
        .filter(|(i, n)| {
            n.kind() == Some(NodeKind::Element)
                && ts.nodes().get(i + 1).and_then(|t| ts.raw_bytes(*t)) == Some(b"section")
        })
        .nth(1)
        .unwrap()
        .0;
    let mut sub_out = Vec::new();
    write_markdown_at(
        &ts,
        second_sec,
        fs.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut sub_out,
    )
    .unwrap();
    let sub_s = String::from_utf8(sub_out).unwrap();
    assert!(
        sub_s.contains("# Second") && sub_s.contains("Beta.") && !sub_s.contains("Alpha."),
        "{sub_s}"
    );

    // preserve_styles: false allocates zero TreeFacts.
    let (_, no_facts) = parse_markdown_with_options(
        b"Setext\n======\n\n~~~rust\nx\n~~~\n\n_em_\n",
        &MarkdownOptions {
            preserve_styles: false,
            ..Default::default()
        },
        &NeverCancel,
    )
    .unwrap();
    assert!(no_facts.is_none());
}

#[cfg(feature = "__columnar")]
#[test]
fn markdown_table_source_all_views_empty_preamble_and_projection() {
    use crate::formats::markdown::{
        MarkdownMorselSource, MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt};
    use crate::model::columnar::{MorselSource, ScalarValue, VectorBatch};
    use alloc::sync::Arc;

    let md = "\
---
title: Guide
---

Intro preamble text with [ref link][docs].

# Install

```rust,no_run
fn main() {}
```

| Tool | Version | Active |
| --- | --- | --- |
| stury | 1 | true |
| cargo | 2 | false |

## Metrics

See https://example.org and ![logo](logo.png \"Logo\").

| Tool | Score |
| --- | --- |
| stury | 99.5 |

[docs]: https://docs.example.org \"Docs\"
";
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(md.as_bytes().to_vec()));
    let md_opts = MarkdownOptions::default();

    // 1. Sections view (preamble level=0 + h1 + h2 = 3 rows, all sections-view columns).
    let sec = read_markdown_table_batches(
        Arc::clone(&ra),
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Sections,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(sec.names.len(), 25);
    assert_eq!(sec.batches.len(), 1);
    assert_eq!(sec.batches[0].len(), 3);
    assert_eq!(
        sec.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int32(0)
    );
    assert_eq!(
        sec.batches[0].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int32(1)
    );
    assert_eq!(
        sec.batches[0].columns[1].slice_row_typed_scalar(2),
        ScalarValue::Int32(2)
    );
    assert_eq!(
        sec.batches[0].columns[4].slice_row_typed_scalar(2),
        ScalarValue::Utf8(String::from("Install > Metrics"))
    );
    assert_eq!(
        sec.batches[0].columns[6].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("title: Guide"))
    );

    // Empty file still exposes all sections-view columns with 0 rows.
    let empty_ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(Vec::new()));
    let empty_sec = read_markdown_table_batches(
        empty_ra,
        &md_opts,
        &MarkdownTableOptions::default(),
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(empty_sec.names.len(), 25);
    assert!(empty_sec.batches.is_empty());

    // Projection pushdown on Sections.
    let proj_src = MarkdownMorselSource::open_read_at(
        Arc::clone(&ra),
        &md_opts,
        MarkdownTableOptions::default(),
        Some(vec![2, 1]),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(proj_src.projected_column_names(), vec!["slug", "level"]);
    let mut m = proj_src.claim_morsel().unwrap();
    let mut st = proj_src.new_worker_state();
    let mut batch = VectorBatch::new_with_schema(proj_src.schema(), 16);
    assert!(
        proj_src
            .next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
            .unwrap()
    );
    assert_eq!(batch.columns.len(), 2);
    assert_eq!(batch.len(), 3);

    // 2. Tables view: single table by index and by heading slug + --all-sheets union.
    let t0 = read_markdown_table_batches(
        Arc::clone(&ra),
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            sheet: Some(String::from("0")),
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(t0.names, vec!["Tool", "Version", "Active"]);
    assert_eq!(
        t0.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        t0.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Bool(true)
    );

    let t_slug = read_markdown_table_batches(
        Arc::clone(&ra),
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            sheet: Some(String::from("metrics")),
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(t_slug.names, vec!["Tool", "Score"]);
    assert_eq!(
        t_slug.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Float64(99.5)
    );

    let t_all = read_markdown_table_batches(
        Arc::clone(&ra),
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            all_sheets: true,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        t_all.names,
        vec![
            "_table_idx",
            "_section_slug",
            "_section_heading",
            "Tool",
            "Version",
            "Active",
            "Score"
        ]
    );
    assert_eq!(t_all.batches[0].len(), 3);
    assert_eq!(
        t_all.batches[0].columns[6].slice_row_typed_scalar(0),
        ScalarValue::Null
    );
    assert_eq!(
        t_all.batches[0].columns[6].slice_row_typed_scalar(2),
        ScalarValue::Float64(99.5)
    );

    // 3. Code view (all code-view columns).
    let code = read_markdown_table_batches(
        Arc::clone(&ra),
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Code,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(code.names.len(), 14);
    assert_eq!(code.batches[0].len(), 1);
    assert_eq!(
        code.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("rust"))
    );
    assert_eq!(
        code.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("no_run"))
    );
    assert_eq!(
        code.batches[0].columns[5].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("install"))
    );

    // 4. Links view (all links-view columns: ref link + autolink + image = 3 rows, zero duplicates).
    let links = read_markdown_table_batches(
        Arc::clone(&ra),
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(links.names.len(), 10);
    assert_eq!(links.batches[0].len(), 3);
    assert_eq!(
        links.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("link"))
    );
    assert_eq!(
        links.batches[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("https://docs.example.org"))
    );
    assert_eq!(
        links.batches[0].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("autolink"))
    );
    assert_eq!(
        links.batches[0].columns[1].slice_row_typed_scalar(2),
        ScalarValue::Utf8(String::from("image"))
    );
}

#[test]
fn gfm_autolinks_preserve_underscores_ampersands_tildes_and_bangs() {
    let input = "See https://example.com/a?x=1&y=2 and https://example.com/a_b_c and https://example.com/a~b!c and user_name@example.com done";
    let nodes = parse_inline_tree(input, false, None, None);
    let hrefs: Vec<&str> = nodes
        .iter()
        .filter_map(|n| match n {
            TestInline::Link { href, .. } => Some(href.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(
        hrefs,
        vec![
            "https://example.com/a?x=1&y=2",
            "https://example.com/a_b_c",
            "https://example.com/a~b!c",
            "mailto:user_name@example.com",
        ]
    );

    // Ensure autolinks still expand inside emphasis but not inside existing links.
    let nested =
        "*https://example.com/a_b_c* [x](https://outer.test) [https://no.nest](https://outer.test)";
    let nested_nodes = parse_inline_tree(nested, false, None, None);
    let mut found_in_em = false;
    let mut nested_link_count = 0usize;
    for n in &nested_nodes {
        match n {
            TestInline::Em { children, .. } => {
                found_in_em = children.iter().any(|c| {
                    matches!(
                        c,
                        TestInline::Link { href, is_autolink: true, .. }
                            if href == "https://example.com/a_b_c"
                    )
                });
            }
            TestInline::Link { children, .. } => {
                nested_link_count += children
                    .iter()
                    .filter(|c| matches!(c, TestInline::Link { .. }))
                    .count();
            }
            _ => {}
        }
    }
    assert!(found_in_em);
    assert_eq!(nested_link_count, 0);
}

#[test]
fn adversarial_50k_delimiters_stay_linear() {
    use super::scan::scan_markdown_bytes;

    let lt_50k = "<".repeat(50_000);
    let rparen_url = format!("https://example.com/{}", ")".repeat(50_000));
    let lbr_50k = "[".repeat(50_000);
    let lbr_tail_rb = format!("{}]", "[".repeat(50_000));
    let bt_50k = format!("{} ", "`".repeat(25_000));
    let md_opts = MarkdownOptions::default();

    for sample in [&lt_50k, &rparen_url, &lbr_50k, &lbr_tail_rb, &bt_50k] {
        let idx = scan_markdown_bytes(sample.as_bytes(), &md_opts, &NeverCancel).unwrap();
        assert_eq!(idx.stats.bytes, sample.len() as u64);
        let (tape, facts) = parse_markdown(sample.as_bytes()).unwrap();
        let out = write_markdown(&tape, facts.as_ref(), &WriteOptions::default()).unwrap();
        assert!(!out.is_empty());
    }
}

#[test]
fn nul_bytes_sanitized_in_code_attrs_and_index() {
    use super::scan::scan_markdown_bytes;

    let md = "```rust\0evil foo\0bar\ncode\n```\n";
    let md_opts = MarkdownOptions::default();
    let idx = scan_markdown_bytes(md.as_bytes(), &md_opts, &NeverCancel).unwrap();
    assert_eq!(idx.code_blocks.len(), 1);
    assert!(!idx.code_blocks[0].lang.contains('\0'));
    assert!(!idx.code_blocks[0].info.contains('\0'));
    assert!(idx.code_blocks[0].lang.contains('\u{FFFD}'));
    assert!(idx.code_blocks[0].info.contains('\u{FFFD}'));

    let (tape, _) = parse_markdown(md.as_bytes()).unwrap();
    let nodes = tape.nodes();
    for (i, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::Attr)
            && let Some(val) = tape.raw_bytes(*n)
        {
            assert!(
                !val.contains(&0),
                "NUL byte leaked in attr value at node {i}: {val:?}"
            );
        }
    }
}

#[test]
fn indented_nested_list_depth_and_utf8_fence_prefix_in_scanner_and_validator() {
    use super::scan::{scan_markdown_bytes, validate_markdown_read_at};
    use crate::host::SliceReadAt;

    let mut deep = String::new();
    for lvl in 0..150 {
        for _ in 0..lvl {
            deep.push_str("  ");
        }
        deep.push_str("- item\n");
    }
    let md_opts = MarkdownOptions::default();
    let ra = SliceReadAt::new(deep.as_bytes());
    assert_eq!(
        validate_markdown_read_at(&ra, &md_opts, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        scan_markdown_bytes(deep.as_bytes(), &md_opts, &NeverCancel).unwrap_err(),
        MarkdownError::DepthLimitExceeded
    );

    // Multi-byte UTF-8 fence info string spanning byte 64 must still open `in_fence`.
    let mut utf8_fence = String::from("```");
    utf8_fence.push_str(&"a".repeat(60)); // bytes 3..63
    utf8_fence.push('\u{20AC}'); // bytes 63..66 (straddles byte 64)
    utf8_fence.push('\n');
    for _ in 0..200 {
        utf8_fence.push_str("> ");
    }
    utf8_fence.push_str("inside fence\n```\n");
    let ra_utf8 = SliceReadAt::new(utf8_fence.as_bytes());
    assert_eq!(
        validate_markdown_read_at(&ra_utf8, &md_opts, &NeverCancel),
        Ok(())
    );
}

#[test]
fn blockquote_unclosed_fence_tab_and_multiline_ref_defs() {
    let md = "\
> ```rust
> unclosed fence inside blockquote

[after]: https://after.example.com

>	[tabref]: https://tab.example.com

> [multi]:
> https://multi.example.com

Links: [a][after] [b][tabref] [c][multi]
";
    let (tape, _) = parse_markdown(md.as_bytes()).unwrap();
    let mut hrefs = Vec::new();
    let nodes = tape.nodes();
    for (i, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::String)
            && tape.raw_bytes(*n) == Some(b"href")
            && let Some(val) = nodes.get(i + 1).and_then(|v| tape.raw_bytes(*v))
        {
            hrefs.push(String::from_utf8_lossy(val).into_owned());
        }
    }
    assert_eq!(
        hrefs,
        vec![
            "https://after.example.com",
            "https://tab.example.com",
            "https://multi.example.com",
        ]
    );
}

#[test]
fn write_wraps_prose_after_bare_lt() {
    use super::write::{MarkdownWriteOptions, write_markdown_at};

    let md = "if x < 5 then word1 word2 word3 word4 word5\n";
    let (tape, facts) = parse_markdown(md.as_bytes()).unwrap();
    let mut out = Vec::new();
    let opts = MarkdownWriteOptions {
        max_width: Some(20),
        ..Default::default()
    };
    write_markdown_at(&tape, 0, facts.as_ref(), &opts, &mut out).unwrap();
    let rendered = String::from_utf8(out).unwrap();
    let lines: Vec<&str> = rendered.lines().collect();
    assert!(lines.len() >= 2, "expected wrapping, got: {rendered:?}");
    for line in &lines {
        assert!(
            line.chars().count() <= 20,
            "line exceeded max_width 20: {line:?}"
        );
    }
}

#[test]
fn bare_cr_matches_slice_and_streaming_read_at() {
    use super::scan::scan_markdown_read_at;
    use crate::host::{IoError, ReadAt};

    struct NonSliceReadAt(Vec<u8>);
    impl ReadAt for NonSliceReadAt {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
            let start = offset as usize;
            let end = start + dst.len();
            dst.copy_from_slice(&self.0[start..end]);
            Ok(())
        }
    }

    let md = b"# One\rBody line\r\n## Two\rMore\nEnd";
    let opts = MarkdownOptions::default();
    let idx_slice =
        scan_markdown_read_at(&crate::host::SliceReadAt::new(md), &opts, &NeverCancel).unwrap();
    let idx_stream =
        scan_markdown_read_at(&NonSliceReadAt(md.to_vec()), &opts, &NeverCancel).unwrap();
    assert_eq!(idx_slice, idx_stream);
    assert_eq!(idx_slice.stats.lines, 5);
    assert_eq!(idx_slice.headings.len(), 2);
}

#[test]
fn tight_list_item_table_on_line_two_parses_as_table() {
    let md = "\
- Label
  | A | B |
  | --- | --- |
  | 1 | 2 |
";
    let (tape, _) = parse_markdown(md.as_bytes()).unwrap();
    let tags = find_elem_tags(&tape);
    assert!(
        tags.iter().any(|t| t == "table"),
        "expected <table> in {tags:?}"
    );
}

#[test]
fn empty_attr_does_not_clobber_stop_offset() {
    use super::parse_markdown_with_sink;
    use crate::model::{DemandSink, SinkAction};

    #[derive(Default)]
    struct CaptureEmptyAttr {
        zero_off_seen: bool,
        saw_disabled: bool,
        stop_after_disabled: bool,
    }
    impl DemandSink for CaptureEmptyAttr {
        type Regs = ();
        const CAN_SKIP: bool = false;
        fn init_regs(&mut self) {}
        fn on_open(
            &mut self,
            (): (),
            _lo: u64,
            _kind: NodeKind,
            _role: crate::model::NodeRole,
        ) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _off: u64, _kind: NodeKind) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            offset: u64,
            len: u32,
            kind: NodeKind,
            _role: crate::model::NodeRole,
            _flags: u16,
        ) -> ((), SinkAction) {
            if kind == NodeKind::Attr && len == 0 && self.saw_disabled {
                self.zero_off_seen = offset == 0;
                return (
                    (),
                    if self.stop_after_disabled {
                        SinkAction::Stop
                    } else {
                        SinkAction::Continue
                    },
                );
            }
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            bytes: &[u8],
            _kind: NodeKind,
            role: crate::model::NodeRole,
            _flags: u16,
        ) -> ((), SinkAction) {
            if role == crate::model::NodeRole::Key && bytes == b"disabled" {
                self.saw_disabled = true;
            }
            ((), SinkAction::Continue)
        }
        fn finish_regs(&mut self, (): ()) {}
    }

    let md = b"- [x] done\n";
    let mut sink = CaptureEmptyAttr {
        stop_after_disabled: true,
        ..Default::default()
    };
    let consumed =
        parse_markdown_with_sink(md, &MarkdownOptions::default(), &NeverCancel, &mut sink).unwrap();
    assert!(sink.zero_off_seen);
    assert!(consumed > 0, "empty attr must not reset stop_offset to 0");
}

#[cfg(feature = "__columnar")]
#[test]
fn all_sheets_all_null_col_widens_to_int64_and_duplicate_projections_work() {
    use crate::formats::markdown::{
        MarkdownMorselSource, MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt};
    use crate::model::columnar::{LogicalType, MorselSource, ScalarValue, VectorBatch};
    use alloc::sync::Arc;

    let md = "\
# First

| name | val |
| --- | --- |
| a |  |

# Second

| name | val |
| --- | --- |
| b | 42 |
";
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(md.as_bytes().to_vec()));
    let md_opts = MarkdownOptions::default();
    let res = read_markdown_table_batches(
        Arc::clone(&ra),
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            all_sheets: true,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let val_pos = res.names.iter().position(|n| n == "val").unwrap();
    assert_eq!(res.schema[val_pos], LogicalType::Int64);
    assert_eq!(
        res.batches[0].columns[val_pos].slice_row_typed_scalar(1),
        ScalarValue::Int64(42)
    );

    // Duplicate projection indices work consistently across all views.
    for view in [
        MarkdownView::Sections,
        MarkdownView::Code,
        MarkdownView::Tables,
        MarkdownView::Links,
    ] {
        let src = MarkdownMorselSource::open_read_at(
            Arc::clone(&ra),
            &md_opts,
            MarkdownTableOptions {
                view,
                all_sheets: view == MarkdownView::Tables,
                ..Default::default()
            },
            Some(vec![0, 0]),
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(src.schema().len(), 2);
        if let Some(mut m) = src.claim_morsel() {
            let mut st = src.new_worker_state();
            let mut batch = VectorBatch::new_with_schema(src.schema(), 0);
            let has_batch = src
                .next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
                .unwrap();
            if has_batch && !batch.is_empty() {
                assert_eq!(batch.columns.len(), 2);
                assert_eq!(
                    batch.columns[0].slice_row_typed_scalar(0),
                    batch.columns[1].slice_row_typed_scalar(0)
                );
            }
        }
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn sections_max_section_bytes_line_end_and_links_abrupt_comment() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    // `line_end` on `\n`-terminated chunks has no off-by-one.
    let md = "# S\nline1\nline2\nline3\nline4\n";
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(md.as_bytes().to_vec()));
    let md_opts = MarkdownOptions::default();
    let res = read_markdown_table_batches(
        ra,
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Sections,
            max_section_bytes: Some(12),
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let b = &res.batches[0];
    assert!(b.len() >= 2);
    let mut prev_end = 0i64;
    for r in 0..b.len() {
        let ScalarValue::Int64(ls) = b.columns[9].slice_row_typed_scalar(r) else {
            panic!("expected Int64 line_start");
        };
        let ScalarValue::Int64(le) = b.columns[10].slice_row_typed_scalar(r) else {
            panic!("expected Int64 line_end");
        };
        assert!(ls <= le, "chunk {r}: line_start={ls} > line_end={le}");
        if r > 0 {
            assert_eq!(ls, prev_end + 1, "chunk {r}: expected contiguous lines");
        }
        prev_end = le;
    }

    // Abrupt HTML comments `<!-->` and `<!--->` close on the same line in Links view.
    let links_md = "<!-->\n[one](https://one.example)\n<!--->\n[two](https://two.example)\n";
    let ra2: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(links_md.as_bytes().to_vec()));
    let lres = read_markdown_table_batches(
        ra2,
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(lres.batches[0].len(), 2);
    assert_eq!(
        lres.batches[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("https://one.example"))
    );
    assert_eq!(
        lres.batches[0].columns[3].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("https://two.example"))
    );
}

#[test]
fn split_md_wrap_tokens_linear_and_accurate() {
    use crate::formats::markdown::{MarkdownWriteOptions, write_markdown_at};
    use crate::model::write::WriteOptions;

    let wrap_md = |input: &[u8], width: usize| -> String {
        let (tape, facts) =
            parse_markdown_with_options(input, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let mut out = Vec::new();
        let wopts = MarkdownWriteOptions {
            base: WriteOptions::default(),
            preserve_styles: true,
            max_width: Some(width),
        };
        write_markdown_at(&tape, 0, facts.as_ref(), &wopts, &mut out).unwrap();
        String::from_utf8(out).unwrap()
    };

    // Adversarial unmatched `<1 ` and escaped backticks wrap linearly without O(N^2) blowup.
    let lt_input = format!("{}>\n", "<1 ".repeat(20_000));
    let lt_wrapped = wrap_md(lt_input.as_bytes(), 40);
    assert!(lt_wrapped.contains("<1"));
    assert!(lt_wrapped.trim_end().ends_with('>'));

    let esc_tick = format!("{}\n", "\\` ".repeat(20_000));
    let esc_wrapped = wrap_md(esc_tick.as_bytes(), 40);
    assert!(esc_wrapped.lines().count() > 500);

    // Code spans (including >= 64-backtick runs) stay unbroken across wrap boundaries.
    assert_eq!(wrap_md(b"`a b` c\n", 5), "`a b`\nc\n");
    assert_eq!(wrap_md(b"`a \\` b` c\n", 4), "`a \\`\nb\\`\nc\n");
    let ticks70 = "`".repeat(70);
    let inner69 = "`".repeat(69);
    let long_bt = format!("{ticks70} {inner69} a b {ticks70} c\n");
    let long_wrapped = wrap_md(long_bt.as_bytes(), 10);
    let mut long_lines = long_wrapped.lines();
    let l0 = long_lines.next().unwrap();
    assert!(l0.starts_with(&ticks70) && l0.ends_with(&ticks70), "{l0}");
    assert_eq!(long_lines.next(), Some("c"));
}

#[test]
fn gfm_autolinks_linear_on_adversarial_inputs() {
    let trail = format!("https://a.b/{}", ").".repeat(50_000));
    let n1 = parse_inline_tree(&trail, false, None, None);
    assert!(matches!(&n1[0], TestInline::Link { href, .. } if href == "https://a.b/"));

    let open_http = "(http://".repeat(50_000);
    let n2 = parse_inline_tree(&open_http, false, None, None);
    assert!(!n2.iter().any(|n| matches!(n, TestInline::Link { .. })));

    let open_www = "(www.".repeat(50_000);
    let n3 = parse_inline_tree(&open_www, false, None, None);
    assert!(!n3.iter().any(|n| matches!(n, TestInline::Link { .. })));

    let under_www = "_www.a_".repeat(50_000);
    let n4 = parse_inline_tree(&under_www, false, None, None);
    assert!(!n4.iter().any(|n| matches!(n, TestInline::Link { .. })));

    let paren_no_dot = "(https://a)".repeat(50_000);
    let n5 = parse_inline_tree(&paren_no_dot, false, None, None);
    assert!(!n5.iter().any(|n| matches!(n, TestInline::Link { .. })));
}

#[test]
fn backslash_escapes_suppress_gfm_autolinks() {
    fn text_of(s: &str) -> Vec<TestInline> {
        parse_inline_tree(s, false, None, None)
    }

    // 4 escaped cases must NOT autolink the escaped portion.
    assert_eq!(
        text_of(r"https\://example.com"),
        vec![TestInline::Text(String::from("https://example.com"))]
    );
    assert_eq!(
        text_of(r"www\.example.com"),
        vec![TestInline::Text(String::from("www.example.com"))]
    );
    assert_eq!(
        text_of(r"user\@example.com"),
        vec![TestInline::Text(String::from("user@example.com"))]
    );
    let tail_nodes = text_of(r"https://example.com\*tail");
    assert_eq!(tail_nodes.len(), 2);
    assert!(matches!(
        &tail_nodes[0],
        TestInline::Link { href, is_autolink: true, .. } if href == "https://example.com"
    ));
    assert_eq!(tail_nodes[1], TestInline::Text(String::from("*tail")));

    // 3 unescaped cases MUST still autolink in full.
    for (input, expected_href) in [
        (
            "https://example.com/a?x=1&y=2",
            "https://example.com/a?x=1&y=2",
        ),
        ("https://example.com/a_b_c", "https://example.com/a_b_c"),
        ("user_name@example.com", "mailto:user_name@example.com"),
    ] {
        let nodes = text_of(input);
        assert_eq!(nodes.len(), 1, "input={input:?}, nodes={nodes:?}");
        assert!(
            matches!(
                &nodes[0],
                TestInline::Link { href, is_autolink: true, .. } if href == expected_href
            ),
            "input={input:?}, expected={expected_href:?}, got={nodes:?}"
        );
    }

    // Escaped chars inside emphasis and link label are lowered cleanly.
    let em = text_of(r"*https\://example.com*");
    assert!(
        matches!(
            &em[0],
            TestInline::Em { children, .. }
                if children == &vec![TestInline::Text(String::from("https://example.com"))]
        ),
        "em={em:?}"
    );
    let lnk = text_of(r"[https\://a.b](https://c.d)");
    assert!(
        matches!(
            &lnk[0],
            TestInline::Link { children, .. }
                if children == &vec![TestInline::Text(String::from("https://a.b"))]
        ),
        "lnk={lnk:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn streaming_crlf_split_and_mixed_case_www() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, IoError, ReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    struct NonSliceReadAt(Vec<u8>);
    impl ReadAt for NonSliceReadAt {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
            let start = offset as usize;
            let end = start + dst.len();
            dst.copy_from_slice(&self.0[start..end]);
            Ok(())
        }
    }

    // Place `\r` at byte 65535 and `\n` at byte 65536 immediately after a reference def line
    // and followed by a paragraph containing mixed-case `Www.example.com`.
    let mut doc = Vec::with_capacity(66_000);
    let prefix = b"[r1]: https://ref.example\r\n";
    doc.extend_from_slice(prefix);
    while doc.len() < 65_535 {
        doc.push(b'a');
    }
    doc.push(b'\r');
    doc.push(b'\n');
    doc.extend_from_slice(b"See [r1] and Www.example.com\n");

    let ra: Arc<dyn ReadAt> = Arc::new(NonSliceReadAt(doc));
    let res = read_markdown_table_batches(
        ra,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut hrefs = Vec::new();
    for b in &res.batches {
        for r in 0..b.len() {
            if let ScalarValue::Utf8(h) = b.columns[3].slice_row_typed_scalar(r) {
                hrefs.push(h);
            }
        }
    }
    assert!(
        hrefs.iter().any(|h| h == "https://ref.example"),
        "expected ref link in {hrefs:?}"
    );
    assert!(
        hrefs.iter().any(|h| h == "http://Www.example.com"),
        "expected mixed-case www autolink in {hrefs:?}"
    );
}

#[test]
fn bare_nested_list_markers_enforced_by_max_depth() {
    let md = b"-\n  -\n    -\n";
    let opts2 = MarkdownOptions {
        max_depth: 2,
        ..Default::default()
    };
    assert_eq!(
        validate_markdown(md, &opts2, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    let opts3 = MarkdownOptions {
        max_depth: 3,
        ..Default::default()
    };
    assert_eq!(validate_markdown(md, &opts3, &NeverCancel), Ok(()));
}

#[test]
fn gfm_autolink_trailing_punct_and_linear_dos_guards() {
    fn link_hrefs(s: &str) -> Vec<String> {
        parse_inline_tree(s, false, None, None)
            .into_iter()
            .filter_map(|n| match n {
                TestInline::Link { href, .. } => Some(href),
                _ => None,
            })
            .collect()
    }

    assert_eq!(
        link_hrefs("Visit https://example.com."),
        vec!["https://example.com"]
    );
    assert_eq!(
        link_hrefs("See www.example.com."),
        vec!["http://www.example.com"]
    );
    assert_eq!(
        link_hrefs("https://example.com..."),
        vec!["https://example.com"]
    );
    assert_eq!(
        link_hrefs("https://example.com_"),
        vec!["https://example.com"]
    );
    assert_eq!(
        link_hrefs("https://example.com.?"),
        vec!["https://example.com"]
    );
    assert!(link_hrefs("https://example.com.?a=1").is_empty());

    assert_eq!(
        link_hrefs(&"(www.a.b!".repeat(20_000)),
        vec!["http://www.a.b"]
    );
    for payload in [
        format!("{})", "(http://a..b:".repeat(20_000)),
        format!("{})", "(http://a.b_?x".repeat(20_000)),
        format!("{};", "(http://a..b?".repeat(20_000)),
    ] {
        assert!(
            link_hrefs(&payload).is_empty(),
            "unexpected link for len={} payload",
            payload.len()
        );
    }
}

#[test]
fn ref_and_footnote_label_999_char_cap_linear() {
    use super::inline::{FootnoteDefSet, RefLinkMap};

    let mut refs = RefLinkMap::new();
    refs.insert(String::from("a"), (String::from("/x"), None));
    let ref_body = format!("{}{}", "[".repeat(10_000), "]".repeat(10_000));
    let nodes = parse_inline_tree(&ref_body, false, Some(&refs), None);
    assert!(!nodes.iter().any(|n| matches!(n, TestInline::Link { .. })));

    let mut fns = FootnoteDefSet::new();
    fns.insert(String::from("a"));
    let fn_body = format!("{}{}", "[^".repeat(10_000), "]".repeat(10_000));
    let nodes = parse_inline_tree(&fn_body, false, None, Some(&fns));
    assert!(
        !nodes
            .iter()
            .any(|n| matches!(n, TestInline::FootnoteRef { .. }))
    );
}

#[test]
fn escaped_char_before_gfm_autolink_blocks_link() {
    for input in [r"foo\!https://example.com", r"foo\.www.example.com"] {
        let nodes = parse_inline_tree(input, false, None, None);
        assert!(
            !nodes.iter().any(|n| matches!(n, TestInline::Link { .. })),
            "expected no autolink for {input:?}, got {nodes:?}"
        );
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn streaming_links_view_peels_tab_blockquote_ref_def() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, ReadAt, SliceReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    let doc = b">\t[ref]: https://example.com\n\nSee [ref]\n";
    let ra: Arc<dyn ReadAt> = Arc::new(SliceReadAt::new(doc.as_slice()));
    let res = read_markdown_table_batches(
        ra,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut rows = Vec::new();
    for b in &res.batches {
        for r in 0..b.len() {
            if let (ScalarValue::Utf8(text), ScalarValue::Utf8(href), ScalarValue::Int64(line)) = (
                b.columns[2].slice_row_typed_scalar(r),
                b.columns[3].slice_row_typed_scalar(r),
                b.columns[7].slice_row_typed_scalar(r),
            ) {
                rows.push((line, text, href));
            }
        }
    }
    assert!(
        rows.iter()
            .any(|(line, text, href)| *line == 3 && text == "ref" && href == "https://example.com"),
        "expected resolved [ref] on line 3 in {rows:?}"
    );
}

#[test]
fn raw_html_block_inside_blockquote_and_list_no_prefix_leak() {
    let bq_md = b"> <div>\n> hello\n> </div>\n";
    let (tape, _) =
        parse_markdown_with_options(bq_md, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    let raw_nodes: Vec<&str> = tape
        .nodes()
        .iter()
        .filter(|n| {
            n.kind() == Some(NodeKind::Text)
                && (n.flags() & crate::model::node_flags::IS_RAW_HTML) != 0
        })
        .map(|n| core::str::from_utf8(tape.raw_bytes(*n).unwrap()).unwrap())
        .collect();
    assert_eq!(raw_nodes, vec!["<div>\nhello\n</div>"]);

    let list_md = b"- <div>\n  world\n  </div>\n";
    let (ltape, _) =
        parse_markdown_with_options(list_md, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    let lraw: Vec<&str> = ltape
        .nodes()
        .iter()
        .filter(|n| {
            n.kind() == Some(NodeKind::Text)
                && (n.flags() & crate::model::node_flags::IS_RAW_HTML) != 0
        })
        .map(|n| core::str::from_utf8(ltape.raw_bytes(*n).unwrap()).unwrap())
        .collect();
    assert_eq!(lraw, vec!["<div>\nworld\n</div>"]);

    // Tab expansion inside a blockquoted raw HTML block must not alias source offsets either.
    let tab_md = b"> <pre>\n>\tfoo\n>   </pre>\n";
    let (ttape, _) =
        parse_markdown_with_options(tab_md, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    let traw: Vec<&str> = ttape
        .nodes()
        .iter()
        .filter(|n| {
            n.kind() == Some(NodeKind::Text)
                && (n.flags() & crate::model::node_flags::IS_RAW_HTML) != 0
        })
        .map(|n| core::str::from_utf8(ttape.raw_bytes(*n).unwrap()).unwrap())
        .collect();
    assert_eq!(traw, vec!["<pre>\n  foo\n  </pre>"]);
}

#[test]
fn skip_subtree_on_element_tag_skips_attrs_and_children_fires_single_close() {
    use crate::formats::markdown::parse_markdown_with_sink;
    use crate::model::{DemandSink, NodeRole, SinkAction};

    #[derive(Default)]
    struct TagSkipSink {
        events: Vec<String>,
    }

    impl DemandSink for TagSkipSink {
        const CAN_SKIP: bool = true;
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(&mut self, (): (), _: u64, kind: NodeKind, _: NodeRole) -> ((), SinkAction) {
            self.events.push(format!("open:{kind:?}"));
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _: u64, kind: NodeKind) -> ((), SinkAction) {
            self.events.push(format!("close:{kind:?}"));
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            _: u64,
            _: u32,
            kind: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            self.events.push(format!("scalar:{kind:?}:{role:?}"));
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            bytes: &[u8],
            kind: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            let s = String::from_utf8_lossy(bytes);
            self.events.push(format!("bytes:{kind:?}:{role:?}:{s}"));
            if kind == NodeKind::String && role == NodeRole::Key && bytes == b"pre" {
                return ((), SinkAction::SkipSubtree);
            }
            ((), SinkAction::Continue)
        }
    }

    let md = b"```rust\nfn hidden() {}\n```\n\nvisible\n";
    let mut sink = TagSkipSink::default();
    parse_markdown_with_sink(md, &MarkdownOptions::flat(), &NeverCancel, &mut sink).unwrap();

    // `pre` opens, tag `"pre"` triggers SkipSubtree -> inner `<code>`, attrs, and body text are
    // completely skipped, `close:Element` fires ONCE for `pre`, and `<p>visible</p>` still emits!
    assert_eq!(
        sink.events,
        vec![
            "open:Document",
            "open:Element",
            "bytes:String:Key:pre",
            "close:Element",
            "open:Element",
            "bytes:String:Key:p",
            "scalar:Text:Value",
            "close:Element",
            "close:Document",
        ]
    );
}

#[test]
fn ref_defs_across_blockquotes_lists_999_cap_and_indented_title() {
    let md = "\
> <!-- unclosed comment in blockquote

[c1]: https://comment.example

> <pre> unclosed pre in blockquote

[c2]: https://pre.example

> <div> unclosed div in blockquote
[c3]: https://div.example

> paragraph inside blockquote
[c4]: https://para.example

- [l1]: https://list.example
- [l2]:
  https://list-ml.example
  \"List Title\"

[t4]: https://title4.example
    \"Four Space Title\"

See [c1] [c2] [c3] [c4] [l1] [l2] [t4]
";
    let (tape, _) =
        parse_markdown_with_options(md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel).unwrap();
    let attrs: Vec<&str> = tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Attr))
        .map(|n| core::str::from_utf8(tape.raw_bytes(*n).unwrap()).unwrap())
        .collect();
    for expected in [
        "https://comment.example",
        "https://pre.example",
        "https://div.example",
        "https://para.example",
        "https://list.example",
        "https://list-ml.example",
        "List Title",
        "https://title4.example",
        "Four Space Title",
    ] {
        assert!(attrs.contains(&expected), "missing {expected} in {attrs:?}");
    }

    // 999-char label succeeds; 1000-char label is rejected per CommonMark §4.7.
    let lbl999 = "a".repeat(999);
    let md999 = format!("[{lbl999}]: https://ok999.example\n\n[{lbl999}]\n");
    let (t999, _) =
        parse_markdown_with_options(md999.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert!(t999.nodes().iter().any(|n| n.kind() == Some(NodeKind::Attr)
        && t999.raw_bytes(*n) == Some(b"https://ok999.example")));

    let lbl1000 = "a".repeat(1000);
    let md1000 = format!("[{lbl1000}]: https://bad1000.example\n\n[{lbl1000}]\n");
    let (t1000, _) =
        parse_markdown_with_options(md1000.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    // Should NOT resolve `[lbl1000]` as a reference link (the definition line itself stays text).
    assert!(
        t1000
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Text)
                && t1000.raw_bytes(*n).is_some_and(|b| b.starts_with(b"[aaaa")))
    );
}

#[test]
fn validate_thematic_breaks_and_real_nesting_depth() {
    let opts2 = MarkdownOptions {
        max_depth: 2,
        ..Default::default()
    };
    let def = MarkdownOptions::default();

    // Valid thematic breaks must NEVER trigger DepthLimitExceeded.
    assert_eq!(validate_markdown(b"- - -\n", &opts2, &NeverCancel), Ok(()));
    assert_eq!(validate_markdown(b"* * *\n", &opts2, &NeverCancel), Ok(()));
    assert_eq!(validate_markdown(b"_ _ _\n", &opts2, &NeverCancel), Ok(()));
    assert_eq!(
        validate_markdown(b"> - - -\n", &opts2, &NeverCancel),
        Ok(())
    );
    assert_eq!(
        validate_markdown(b"-     -     -\n", &opts2, &NeverCancel),
        Ok(())
    );
    let long_tb = "- ".repeat(130);
    assert_eq!(
        validate_markdown(long_tb.as_bytes(), &def, &NeverCancel),
        Ok(())
    );
    let long_tb_spaces = format!("{long_tb}    -\n");
    assert_eq!(
        validate_markdown(long_tb_spaces.as_bytes(), &def, &NeverCancel),
        Ok(())
    );

    // Non-thematic-break lines exceeding max_depth MUST still fail.
    let too_deep_text = format!("{long_tb}x\n");
    assert_eq!(
        validate_markdown(too_deep_text.as_bytes(), &def, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    let too_deep_dbl = format!("{long_tb}-- x\n");
    assert_eq!(
        validate_markdown(too_deep_dbl.as_bytes(), &def, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        validate_markdown(b"- * -\n", &opts2, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    let plus_deep = "+ ".repeat(130);
    assert_eq!(
        validate_markdown(plus_deep.as_bytes(), &def, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
}

#[test]
fn scan_list_fences_post_bq_indented_code_type6_html_and_ref_setext() {
    use super::scan_markdown_bytes;

    // Closed & unclosed fences inside 4+-col list items.
    let closed_list_fence = b"10. ```rust\n    fn ok() {}\n    ```\n\n# After Closed\n";
    let idx1 =
        scan_markdown_bytes(closed_list_fence, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx1.code_blocks.len(), 1);
    assert_eq!(idx1.code_blocks[0].lang, "rust");
    assert_eq!(idx1.code_blocks[0].line_end, 3);
    assert_eq!(idx1.headings.len(), 1);
    assert_eq!(idx1.headings[0].title, "After Closed");

    let unclosed_list_fence = b"10. ```rust\n    fn ok() {}\n# Chapter 2\n";
    let idx2 = scan_markdown_bytes(
        unclosed_list_fence,
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(idx2.code_blocks.len(), 1);
    assert_eq!(idx2.headings.len(), 1);
    assert_eq!(idx2.headings[0].title, "Chapter 2");

    // Indented code after blockquote or indented heading following a list.
    let bq_then_code = b"- item\n\n> quote\n\n    indented_after_bq()\n";
    let idx3 =
        scan_markdown_bytes(bq_then_code, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx3.code_blocks.len(), 1);
    assert_eq!(idx3.code_blocks[0].fence_char, b' ');

    let hdr_then_code = b"- item\n\n # Indented Heading\n\n    indented_after_hdr()\n";
    let idx4 =
        scan_markdown_bytes(hdr_then_code, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx4.headings.len(), 1);
    assert_eq!(idx4.code_blocks.len(), 1);
    assert_eq!(idx4.code_blocks[0].fence_char, b' ');

    // Type 6 HTML block hides `# Not a heading`, and ref-def followed by `---` is NOT Setext h2.
    let type6_doc = b"<div>\n# Not a heading\n</div>\n\n[ref]: https://example.com\n---\n\n[ref2]:\n  https://example.org\n---\n\n# Real Heading\n";
    let idx5 = scan_markdown_bytes(type6_doc, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx5.headings.len(), 1);
    assert_eq!(idx5.headings[0].title, "Real Heading");
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_views_edge_cases() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, IoError, OwnedReadAt, ReadAt, SliceReadAt};
    use crate::model::columnar::{LogicalType, ScalarValue};
    use alloc::sync::Arc;

    // Single-table > 2^53 integer + float mix in both orders, plus i64-overflowing integer.
    for md in [
        "| v |\n| --- |\n| 9007199254740993 |\n| 1.5 |\n",
        "| v |\n| --- |\n| 1.5 |\n| 9007199254740993 |\n",
        "| v |\n| --- |\n| 1.5 |\n| 99999999999999999999999 |\n",
    ] {
        let ra: Arc<dyn ReadAt> = Arc::new(SliceReadAt::new(md.as_bytes()));
        let res = read_markdown_table_batches(
            ra,
            &MarkdownOptions::default(),
            &MarkdownTableOptions {
                view: MarkdownView::Tables,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(res.schema, vec![LogicalType::Variant], "md={md:?}");
        // Verify row values survive as exact Variant encodings without rounding 2^53+1 to 2^53.
        let mut s = String::new();
        for r in 0..res.batches[0].len() {
            let v = res.batches[0].columns[0].slice_row_typed_scalar(r);
            crate::model::write::format_scalar_json(&v, &mut s);
            s.push(',');
        }
        assert!(
            s.contains("9007199254740993") || s.contains("99999999999999999999999"),
            "lost integer precision in {s}"
        );
    }

    // Duplicate table header suffix collision (`| a | a | a_2 |` & `| a | a_2 | a |`).
    let dup1 = b"| a | a | a_2 |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n";
    let r1 = read_markdown_table_batches(
        Arc::new(SliceReadAt::new(dup1.as_slice())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(r1.names, vec!["a", "a_2", "a_2_2"]);
    assert_eq!(
        r1.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Int64(3)
    );

    let dup2 = b"| a | a_2 | a |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n";
    let r2 = read_markdown_table_batches(
        Arc::new(SliceReadAt::new(dup2.as_slice())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(r2.names, vec!["a", "a_2", "a_3"]);
    assert_eq!(
        r2.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Int64(3)
    );

    // Preamble section_idx/section_slug join consistency across Sections, Code, and Links.
    let pre_md = "\
Preamble [link](https://pre.example).

```rust
fn pre() {}
```

# One

Section [link2](https://one.example).

```rust
fn one() {}
```
";
    let pre_ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(pre_md.as_bytes().to_vec()));
    let sec = read_markdown_table_batches(
        Arc::clone(&pre_ra),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Sections,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let code = read_markdown_table_batches(
        Arc::clone(&pre_ra),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Code,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let links = read_markdown_table_batches(
        Arc::clone(&pre_ra),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    // Preamble row in Sections has section_idx=0, slug="".
    assert_eq!(
        sec.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(0)
    );
    assert_eq!(
        sec.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::new())
    );
    // Code row 0 (preamble) and row 1 (# One) match Sections identically.
    assert_eq!(
        code.batches[0].columns[4].slice_row_typed_scalar(0),
        ScalarValue::Int64(0)
    );
    assert_eq!(
        code.batches[0].columns[5].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::new())
    );
    assert_eq!(
        code.batches[0].columns[4].slice_row_typed_scalar(1),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        code.batches[0].columns[5].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("one"))
    );
    // Links row 0 (preamble) and row 1 (# One) match Sections identically.
    assert_eq!(
        links.batches[0].columns[5].slice_row_typed_scalar(0),
        ScalarValue::Int64(0)
    );
    assert_eq!(
        links.batches[0].columns[6].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::new())
    );
    assert_eq!(
        links.batches[0].columns[5].slice_row_typed_scalar(1),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        links.batches[0].columns[6].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("one"))
    );

    // Links view consecutive ref defs, multi-line ref defs, blockquoted fences, and CR-only lines.
    let links_md = "\
> ```
> https://in-bq-fence.example
> ```

> <!-- unclosed comment in bq

See [a] [b] [c].

[a]: https://a.test
[b]: https://b.test
[c]:
  https://c.test
  \"C Title\"
";
    let lres = read_markdown_table_batches(
        Arc::new(SliceReadAt::new(links_md.as_bytes())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let got_hrefs: Vec<String> = (0..lres.batches[0].len())
        .filter_map(
            |r| match lres.batches[0].columns[3].slice_row_typed_scalar(r) {
                ScalarValue::Utf8(s) => Some(s),
                _ => None,
            },
        )
        .collect();
    assert_eq!(
        got_hrefs,
        vec!["https://a.test", "https://b.test", "https://c.test"]
    );
    assert_eq!(
        lres.batches[0].columns[4].slice_row_typed_scalar(2),
        ScalarValue::Utf8(String::from("C Title"))
    );

    // CR-only (`\r`) line endings in Links, Tables, and chunked Sections.
    struct NonSliceRa(Vec<u8>);
    impl ReadAt for NonSliceRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }
    let cr_links = b"[r]: https://cr.test\r\rSee [r] and https://cr2.test\r";
    let cr_lres = read_markdown_table_batches(
        Arc::new(NonSliceRa(cr_links.to_vec())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(cr_lres.batches[0].len(), 2);
    assert_eq!(
        cr_lres.batches[0].columns[7].slice_row_typed_scalar(0),
        ScalarValue::Int64(3)
    );

    let cr_table = b"| k | v |\r| --- | --- |\r| x | 42 |\r| y | 99 |\r";
    let cr_tres = read_markdown_table_batches(
        Arc::new(SliceReadAt::new(cr_table.as_slice())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(cr_tres.names, vec!["k", "v"]);
    assert_eq!(cr_tres.batches[0].len(), 2);
    assert_eq!(
        cr_tres.batches[0].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(99)
    );

    let cr_secs = b"# Top\rline1\rline2\rline3\rline4\r";
    let cr_sres = read_markdown_table_batches(
        Arc::new(SliceReadAt::new(cr_secs.as_slice())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Sections,
            max_section_bytes: Some(12),
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert!(cr_sres.batches[0].len() >= 2);
    // Line numbers advance across `\r` breaks rather than staying stuck at 1.
    let lstart_row1 = cr_sres.batches[0].columns[9].slice_row_typed_scalar(1);
    assert!(
        matches!(lstart_row1, ScalarValue::Int64(n) if n > 1),
        "expected line_start > 1 on chunk 2, got {lstart_row1:?}"
    );
}

#[test]
fn inline_boundaries_footnotes_and_entity_space_newline() {
    use super::inline::FootnoteDefSet;

    let mut fns = FootnoteDefSet::new();
    fns.insert(String::from("1"));

    // Non-boundary inline nodes & escaped `_` must NOT trigger GFM autolinks.
    for blocked in [
        "`code`https://example.com",
        "[a](https://a.test)https://example.com",
        "![a](img.png)https://example.com",
        "<span>https://example.com</span>",
        "<!--c-->https://example.com",
        "[^1]https://example.com",
        r"foo\_bar@example.com",
    ] {
        let nodes = parse_inline_tree(blocked, false, None, Some(&fns));
        let has_auto = nodes.iter().any(|n| {
            matches!(
                n,
                TestInline::Link {
                    is_autolink: true,
                    ..
                }
            )
        });
        assert!(!has_auto, "unexpected autolink for {blocked:?}: {nodes:?}");
    }

    // `_foo@bar.com_`, `*x*https://...`, `~~x~~https://...`, and hard break STILL autolink.
    let em_mail = parse_inline_tree("_foo@bar.com_", false, None, None);
    assert!(matches!(
        &em_mail[0],
        TestInline::Em { children, .. }
            if matches!(&children[0], TestInline::Link { href, is_autolink: true, .. } if href == "mailto:foo@bar.com")
    ));
    for allowed in [
        "*x*https://example.com",
        "~~x~~https://example.com",
        "line1  \nhttps://example.com",
    ] {
        let nodes = parse_inline_tree(allowed, false, None, None);
        assert!(
            nodes.iter().any(|n| matches!(
                n,
                TestInline::Link {
                    is_autolink: true,
                    ..
                }
            )),
            "expected autolink for {allowed:?}: {nodes:?}"
        );
    }

    // `[see [^1]](https://example.com)` must NOT nest `<a>` inside `<a>`; image alt still works.
    let nested = parse_inline_tree("[see [^1]](https://example.com)", false, None, Some(&fns));
    fn contains_link_with_fn(nodes: &[TestInline]) -> bool {
        nodes.iter().any(|n| match n {
            TestInline::Link { children, .. } => children
                .iter()
                .any(|c| matches!(c, TestInline::FootnoteRef { .. })),
            TestInline::Em { children, .. }
            | TestInline::Strong { children, .. }
            | TestInline::Del(children) => contains_link_with_fn(children),
            _ => false,
        })
    }
    assert!(!contains_link_with_fn(&nested), "nested <a> in {nested:?}");
    assert!(
        nested
            .iter()
            .any(|n| matches!(n, TestInline::FootnoteRef { label, .. } if label == "1"))
    );

    let img_fn = parse_inline_tree("![alt [^1]](img.png)", false, None, Some(&fns));
    assert!(matches!(
        &img_fn[0],
        TestInline::Image { src, .. } if src == "img.png"
    ));

    // `&#32;\n` and `&#32;&#32;\n` preserve entity-decoded spaces and do NOT become `<br>`.
    let ent1 = parse_inline_tree("foo&#32;\nbar", false, None, None);
    assert_eq!(ent1, vec![TestInline::Text(String::from("foo \nbar"))]);
    let ent2 = parse_inline_tree("foo&#32;&#32;\nbar", false, None, None);
    assert_eq!(ent2, vec![TestInline::Text(String::from("foo  \nbar"))]);
}

#[test]
fn writer_wrap_escaping_cross_node_brackets_and_max_nodes_clamp() {
    use crate::formats::markdown::{MarkdownWriteOptions, write_markdown_at};
    use crate::model::write::WriteOptions;

    // Wrapping onto block-marker line starts must escape them so round-trip stays a `<p>`.
    for prose in [
        "hello world 1. ordered item",
        "hello world 1) paren item",
        "hello world - bullet item",
        "hello world * star item",
        "hello world + plus item",
        "hello world # heading text",
        "hello world > quote text",
        "hello world ---",
        "hello world ===",
        "hello world ~~~rust",
    ] {
        let input = format!("{prose}\n");
        let (tape, facts) =
            parse_markdown_with_options(input.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let mut out = Vec::new();
        let wopts = MarkdownWriteOptions {
            base: WriteOptions::default(),
            preserve_styles: true,
            max_width: Some(11),
        };
        write_markdown_at(&tape, 0, facts.as_ref(), &wopts, &mut out).unwrap();
        let md_str = String::from_utf8(out).unwrap();
        assert!(
            md_str.contains('\n'),
            "expected wrap for {prose:?}: {md_str:?}"
        );

        let (rt, _) =
            parse_markdown_with_options(md_str.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let tags: Vec<&str> = rt
            .nodes()
            .iter()
            .enumerate()
            .filter_map(|(i, n)| {
                if n.kind() == Some(NodeKind::Element) {
                    rt.nodes()
                        .get(i + 1)
                        .and_then(|t| rt.raw_bytes(*t))
                        .and_then(|b| core::str::from_utf8(b).ok())
                } else {
                    None
                }
            })
            .collect();
        assert_eq!(
            tags,
            vec!["p"],
            "wrapped {prose:?} became {md_str:?} -> {tags:?}"
        );
    }

    // Cross-node `[a<em>b</em>](...)` escapes `[` and does not turn literal text into a link.
    for md_in in [
        "\\[a*b*](/relative/path)\n",
        "\\[a*b*](https://ex.com)\n",
        "\\[a[0]*b*](/u)\n",
        "*\\[a*b](/u)\n",
        "\\[a`b`]\\[r]\n",
        "\\[a`b`][r]\n\n[r]: https://r.example\n",
    ] {
        let (t1, f1) =
            parse_markdown_with_options(md_in.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let mut out = Vec::new();
        write_markdown_at(
            &t1,
            0,
            f1.as_ref(),
            &MarkdownWriteOptions::default(),
            &mut out,
        )
        .unwrap();
        let rendered = String::from_utf8(out).unwrap();
        assert!(
            rendered.contains("\\["),
            "expected escaped `[` for {md_in:?}, got {rendered:?}"
        );
        let (t2, _) = parse_markdown_with_options(
            rendered.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
        )
        .unwrap();
        let has_rel_link = t2.nodes().iter().any(|n| {
            n.kind() == Some(NodeKind::Attr)
                && matches!(t2.raw_bytes(*n), Some(b"/relative/path" | b"/u"))
        });
        assert!(!has_rel_link, "literal text became link: {rendered:?}");
    }

    // `max_nodes: usize::MAX` clamps safely to `u32::MAX` without overflow.
    let opts_max = MarkdownOptions {
        max_nodes: usize::MAX,
        ..MarkdownOptions::flat()
    };
    let (tmax, _) = parse_markdown_with_options(b"# Ok\n", &opts_max, &NeverCancel).unwrap();
    assert!(tmax.nodes().len() >= 3);
}

#[test]
fn cr_lines_tight_list_defs_bq_code_setext_dash_and_stop_offset() {
    use crate::formats::markdown::{
        MarkdownWriteOptions, parse_markdown_with_sink, scan_markdown_bytes, write_markdown_at,
    };
    use crate::model::{DemandSink, NodeRole, SinkAction, node_flags};

    // CR-only `\r`, CRLF `\r\n`, and LF `\n` parse/scan identically with exact zero-copy offsets.
    let lf =
        "# Title\n\nHello world\n\n```rust\nfn f() {}\n```\n\n| a | b |\n| - | - |\n| 1 | 2 |\n";
    let crlf = lf.replace('\n', "\r\n");
    let cr = lf.replace('\n', "\r");
    let (t_lf, _) = parse_markdown(lf.as_bytes()).unwrap();
    let (t_crlf, _) = parse_markdown(crlf.as_bytes()).unwrap();
    let (t_cr, _) = parse_markdown(cr.as_bytes()).unwrap();
    assert_eq!(find_elem_tags(&t_lf), find_elem_tags(&t_crlf));
    assert_eq!(find_elem_tags(&t_lf), find_elem_tags(&t_cr));
    for (label, tape) in [("lf", &t_lf), ("crlf", &t_crlf), ("cr", &t_cr)] {
        let hello = tape
            .nodes()
            .iter()
            .find(|n| {
                n.kind() == Some(NodeKind::Text) && tape.raw_bytes(**n) == Some(b"Hello world")
            })
            .copied()
            .unwrap_or_else(|| panic!("missing Hello world in {label}"));
        assert_eq!(
            hello.flags() & node_flags::IN_ARENA,
            0,
            "{label}: plain text must be zero-copy from src"
        );
        let lo = hello.lo() as usize;
        let len = hello.n() as usize;
        assert_eq!(&tape.src()[lo..lo + len], b"Hello world", "{label}");
    }
    let idx_lf =
        scan_markdown_bytes(lf.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    let idx_cr =
        scan_markdown_bytes(cr.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_lf.headings.len(), idx_cr.headings.len());
    assert_eq!(idx_lf.headings[0].title, idx_cr.headings[0].title);
    assert_eq!(idx_lf.code_blocks.len(), idx_cr.code_blocks.len());
    assert_eq!(idx_lf.tables.len(), idx_cr.tables.len());

    // Tight list item containing link ref def or footnote def must not emit literal def text.
    let m2_ref = b"- [ref]: https://tight.example\n\n[click][ref]\n";
    let (t_ref, _) =
        parse_markdown_with_options(m2_ref, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    assert!(
        !t_ref.nodes().iter().any(|n| {
            n.kind() == Some(NodeKind::Text)
                && t_ref
                    .raw_bytes(*n)
                    .is_some_and(|b| b.windows(5).any(|w| w == b"[ref]"))
        }),
        "tight list ref def leaked literal text"
    );
    assert!(t_ref.nodes().iter().any(|n| {
        n.kind() == Some(NodeKind::Attr) && t_ref.raw_bytes(*n) == Some(b"https://tight.example")
    }));

    let m2_fn = b"- [^1]: note body\n\nSee[^1].\n";
    let (t_fn, _) =
        parse_markdown_with_options(m2_fn, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    assert!(
        find_elem_tags(&t_fn).contains(&String::from("div")),
        "expected footnote <div> inside tight list item: {:?}",
        find_elem_tags(&t_fn)
    );
    assert!(
        t_fn.nodes()
            .iter()
            .any(|n| { n.kind() == Some(NodeKind::Attr) && t_fn.raw_bytes(*n) == Some(b"fn-1") })
    );

    // Indented code inside blockquote must NOT allow lazy continuation outside the quote.
    for bq_in in [
        &b">     code\noutside\n"[..],
        &b"> para\n>\n>     code\noutside\n"[..],
        &b"> Title\n> ==\n>     code\noutside\n"[..],
    ] {
        let (t_bq, _) =
            parse_markdown_with_options(bq_in, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let nodes = t_bq.nodes();
        let bq_idx = nodes
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                (n.kind() == Some(NodeKind::Element)
                    && nodes.get(i + 1).and_then(|t| t_bq.raw_bytes(*t)) == Some(b"blockquote"))
                .then_some(i)
            })
            .expect("blockquote element");
        let after_bq = t_bq.next_sibling(bq_idx);
        assert!(
            after_bq < nodes.len()
                && nodes[after_bq].kind() == Some(NodeKind::Element)
                && nodes.get(after_bq + 1).and_then(|t| t_bq.raw_bytes(*t)) == Some(b"p"),
            "outside paragraph was swallowed into blockquote for {:?}",
            core::str::from_utf8(bq_in)
        );
    }

    // `<p>Title\n--</p>` escapes `--` on continuation line so round-trip stays `<p>`.
    for raw in [
        b"Title\n\\--\n".as_slice(),
        b"Title\n\\-- \nnext\n".as_slice(),
    ] {
        let (t1, f1) =
            parse_markdown_with_options(raw, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        assert_eq!(find_elem_tags(&t1), vec!["p"]);
        let mut out = Vec::new();
        write_markdown_at(
            &t1,
            0,
            f1.as_ref(),
            &MarkdownWriteOptions::default(),
            &mut out,
        )
        .unwrap();
        let rendered = String::from_utf8(out).unwrap();
        let (t2, _) = parse_markdown_with_options(
            rendered.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(
            find_elem_tags(&t2),
            vec!["p"],
            "round-trip turned {rendered:?} into heading"
        );
    }

    // `SinkAction::Stop` on `on_open` reports the block's opening byte offset, not its end.
    struct StopOnOpenNth {
        target: usize,
        seen: usize,
    }
    impl DemandSink for StopOnOpenNth {
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(&mut self, (): (), _lo: u64, kind: NodeKind, _r: NodeRole) -> ((), SinkAction) {
            if kind == NodeKind::Element {
                self.seen += 1;
                if self.seen == self.target {
                    return ((), SinkAction::Stop);
                }
            }
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _off: u64, _k: NodeKind) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            _lo: u64,
            _len: u32,
            _k: NodeKind,
            _r: NodeRole,
            _f: u16,
        ) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            _b: &[u8],
            _k: NodeKind,
            _r: NodeRole,
            _f: u16,
        ) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
    }

    let doc = "First para\n\n```rust\nlet x = 1;\n```\n\n> quoted line\n\n- item one\n";
    let fence_off = doc.find("```rust").unwrap();
    let bq_off = doc.find("> quoted").unwrap();
    let list_off = doc.find("- item").unwrap();

    // Element #1: <p> at offset 0.
    let mut s1 = StopOnOpenNth { target: 1, seen: 0 };
    assert_eq!(
        parse_markdown_with_sink(
            doc.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
            &mut s1
        )
        .unwrap(),
        0
    );
    // Element #2: <pre> at `fence_off`.
    let mut s2 = StopOnOpenNth { target: 2, seen: 0 };
    assert_eq!(
        parse_markdown_with_sink(
            doc.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
            &mut s2
        )
        .unwrap(),
        fence_off
    );
    // Element #4: <blockquote> (after <p>, <pre>, <code>) at `bq_off`.
    let mut s4 = StopOnOpenNth { target: 4, seen: 0 };
    assert_eq!(
        parse_markdown_with_sink(
            doc.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
            &mut s4
        )
        .unwrap(),
        bq_off
    );
    // Element #6: <ul> (after <blockquote> and its inner <p>) at `list_off`.
    let mut s6 = StopOnOpenNth { target: 6, seen: 0 };
    assert_eq!(
        parse_markdown_with_sink(
            doc.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
            &mut s6
        )
        .unwrap(),
        list_off
    );
}

#[test]
fn block_scan_html345_long_fences_nested_lists_and_bq_html_index() {
    use super::scan_markdown_bytes;

    // HTML Types 3/4/5 (including blank lines inside CDATA) and persistent list indents in parser.
    let m4_doc = "\
<![CDATA[

[fake_cdata]: https://bad.example
]]>

<?php

[fake_pi]: https://bad.example
?>

<!DOCTYPE

[fake_decl]: https://bad.example
>

10. item

    [real_list]: https://list.example

10. item2
    ```rust
    [fake_fence]: https://bad.example
    ```

[fake_cdata] [fake_pi] [fake_decl] [fake_fence] [real_list]
";
    let (tape, _) =
        parse_markdown_with_options(m4_doc.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let nodes = tape.nodes();
    let hrefs: Vec<&str> = nodes
        .iter()
        .enumerate()
        .filter_map(|(i, n)| {
            if n.kind() == Some(NodeKind::Attr)
                && i > 0
                && tape.raw_bytes(nodes[i - 1]) == Some(b"href")
            {
                tape.raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
            } else {
                None
            }
        })
        .collect();
    assert_eq!(hrefs, vec!["https://list.example"]);

    // `validate_markdown` handles > 64-byte fence lines and > 64-char fences.
    let ok_trailing_x = format!(
        "```\n```{spaces}x\n{bqs}ok\n```\n",
        spaces = " ".repeat(64),
        bqs = "> ".repeat(130)
    );
    assert_eq!(
        validate_markdown(
            ok_trailing_x.as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Ok(())
    );

    let bad_info_bt = format!(
        "```{a}`\n{bqs}bad\n",
        a = "a".repeat(64),
        bqs = "> ".repeat(130)
    );
    assert_eq!(
        validate_markdown(
            bad_info_bt.as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );

    let fence70_ok = format!(
        "{f70}\n{f64}\n{bqs}ok\n{f70}\n",
        f70 = "`".repeat(70),
        f64 = "`".repeat(64),
        bqs = "> ".repeat(130)
    );
    assert_eq!(
        validate_markdown(
            fence70_ok.as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Ok(())
    );

    let fence70_closed = format!(
        "{f70}\n{f70}\n{bqs}bad\n",
        f70 = "`".repeat(70),
        bqs = "> ".repeat(130)
    );
    assert_eq!(
        validate_markdown(
            fence70_closed.as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );

    let info_quotes_ok = format!("```{}x`\n", "> ".repeat(130));
    assert_eq!(
        validate_markdown(
            info_quotes_ok.as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Ok(())
    );

    // Inline nested list `- - - item` records 3 list-indent ops `[2, 2, 2]` for nested fence.
    let s3_doc = b"- - - item\n      ```rust\n      fn nested() {}\n      ```\n";
    let idx_s3 = scan_markdown_bytes(s3_doc, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_s3.code_blocks.len(), 1);
    assert_eq!(idx_s3.code_blocks[0].lang, "rust");
    assert_eq!(idx_s3.code_prefix_ops(&idx_s3.code_blocks[0]), &[2, 2, 2]);
    assert_eq!(idx_s3.code_blocks[0].strip_cols, 0);

    // Scanner ignores fences inside blockquoted HTML comments / Types 1, 3, 4, 5, 6.
    let n3_doc = "\
> <!--
> ```rust
> fn in_comment() {}
> ```
> -->

> <![CDATA[
> ```rust
> fn in_cdata() {}
> ```
> ]]>

> <?php
> ```rust
> fn in_pi() {}
> ```
> ?>

> <!DOCTYPE
> ```rust
> fn in_decl() {}
> ```
> >

> <pre>
> ```rust
> fn in_pre() {}
> ```
> </pre>

> ```rust
> fn real_code() {}
> ```
";
    let idx_n3 =
        scan_markdown_bytes(n3_doc.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(
        idx_n3.code_blocks.len(),
        1,
        "expected only 1 real code block, got {:?}",
        idx_n3.code_blocks
    );
    assert_eq!(idx_n3.code_prefix_ops(&idx_n3.code_blocks[0]), &[0]);
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_cr_bom_code_strip_list_fence_and_preamble_tables() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt, SliceReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    // CR-only `\r` table and links parity.
    let cr_doc = "| k | v |\r| - | - |\r| a | 42 |\r\r[ok](https://cr.example)\r";
    let ra_cr: Arc<dyn ReadAt> = Arc::new(SliceReadAt::new(cr_doc.as_bytes()));
    let tbl_cr = read_markdown_table_batches(
        Arc::clone(&ra_cr),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(tbl_cr.names, vec!["k", "v"]);
    assert_eq!(
        tbl_cr.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(42)
    );
    let lnk_cr = read_markdown_table_batches(
        ra_cr,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        lnk_cr.batches[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("https://cr.example"))
    );

    // Links view: CDATA/PI/DOCTYPE exclusion + 4+-col list ref defs & fenced code exclusion.
    let m4_links = "\
<![CDATA[

[fake](https://bad.example)
[fake_ref]: https://bad.example
]]>

10. item

    [a]: https://list-ref.example

10. item2
    ```rust
    [fake_in_fence](https://bad.example)
    ```

[ok][a]
";
    let res_m4 = read_markdown_table_batches(
        Arc::new(OwnedReadAt::from_vec(m4_links.as_bytes().to_vec())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(res_m4.batches.len(), 1);
    assert_eq!(res_m4.batches[0].len(), 1);
    assert_eq!(
        res_m4.batches[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("https://list-ref.example"))
    );

    // UTF-8 BOM + line-1 ref def resolves in `MarkdownView::Links`.
    let bom_md = b"\xEF\xBB\xBF[ref]: https://bom.example\n\n[click][ref]\n";
    for ra in [
        Arc::new(SliceReadAt::new(bom_md.as_slice())) as Arc<dyn ReadAt>,
        Arc::new(OwnedReadAt::from_vec(bom_md.to_vec())) as Arc<dyn ReadAt>,
    ] {
        let res_bom = read_markdown_table_batches(
            ra,
            &MarkdownOptions::default(),
            &MarkdownTableOptions {
                view: MarkdownView::Links,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(res_bom.batches.len(), 1);
        assert_eq!(res_bom.batches[0].len(), 1);
        assert_eq!(
            res_bom.batches[0].columns[3].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("https://bom.example"))
        );
    }

    // `MarkdownView::Code` strips `> `, fence indent, and inline-nested list indent.
    let code_md = "\
> ```rust
> let a = 1;
> ```

  ```rust
  let b = 2;
   let c = 3;
  ```

>   ```rust
>   let d = 4;
>   ```

- - - item
      ```rust
      let e = 5;
      ```
";
    let res_code = read_markdown_table_batches(
        Arc::new(OwnedReadAt::from_vec(code_md.as_bytes().to_vec())),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Code,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(res_code.batches[0].len(), 4);
    let bodies: Vec<ScalarValue> = (0..4)
        .map(|r| res_code.batches[0].columns[3].slice_row_typed_scalar(r))
        .collect();
    assert_eq!(
        bodies,
        vec![
            ScalarValue::Utf8(String::from("let a = 1;\n")),
            ScalarValue::Utf8(String::from("let b = 2;\n let c = 3;\n")),
            ScalarValue::Utf8(String::from("let d = 4;\n")),
            ScalarValue::Utf8(String::from("let e = 5;\n")),
        ]
    );

    // Preamble table `_section_slug` and `_section_heading` emit `""` (not NULL) to join Sections.
    let pre_tbl_md = "\
| a | b |
| - | - |
| 1 | 2 |

# Sec

| a | b |
| - | - |
| 3 | 4 |
";
    let pre_tbl_ra: Arc<dyn ReadAt> =
        Arc::new(OwnedReadAt::from_vec(pre_tbl_md.as_bytes().to_vec()));
    let sec = read_markdown_table_batches(
        Arc::clone(&pre_tbl_ra),
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Sections,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let tbls = read_markdown_table_batches(
        pre_tbl_ra,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Tables,
            all_sheets: true,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        tbls.batches[0].columns[1].slice_row_typed_scalar(0),
        sec.batches[0].columns[2].slice_row_typed_scalar(0)
    );
    assert_eq!(
        tbls.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::new())
    );
    assert_eq!(
        tbls.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::new())
    );
    assert_eq!(
        tbls.batches[0].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("sec"))
    );
    assert_eq!(
        tbls.batches[0].columns[2].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("Sec"))
    );
}

#[test]
fn list_cont_stairs_type7_bq_html_cross_link_type1_bq_fence() {
    use crate::formats::markdown::{
        MarkdownWriteOptions, scan_markdown_bytes, validate_markdown_read_at, write_markdown_at,
    };
    use crate::host::SliceReadAt;
    use crate::model::{DemandSink, NodeRole, TapeSink, hash_name16, node_ns, pack_element_lo};

    // Indented list continuations must not leak into top-level headings, tables, or prev_para.
    let m1_atx = b"- item\n\n  # Inner heading\n\n# Top Heading\n";
    let idx_atx = scan_markdown_bytes(m1_atx, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_atx.headings.len(), 1);
    assert_eq!(idx_atx.headings[0].title, "Top Heading");

    let m1_setext = b"- item\n\n  para\n---\n";
    let idx_setext =
        scan_markdown_bytes(m1_setext, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert!(
        idx_setext.headings.is_empty(),
        "list continuation leaked into Setext heading: {:?}",
        idx_setext.headings
    );

    let m1_tbl = b"- item\n\n  | a | b |\n  | - | - |\n  | 1 | 2 |\n";
    let idx_tbl = scan_markdown_bytes(m1_tbl, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert!(
        idx_tbl.tables.is_empty(),
        "list continuation leaked into top-level table: {:?}",
        idx_tbl.tables
    );

    // 140-line 1-space stairstep list succeeds across parse, scan, and validate;
    // truly nested 130-level 2-space stairstep list still fails with DepthLimitExceeded.
    let stairs: String = (0..140)
        .map(|i| format!("{}- item\n", " ".repeat(i)))
        .collect();
    assert!(parse_markdown(stairs.as_bytes()).is_ok());
    assert!(
        scan_markdown_bytes(stairs.as_bytes(), &MarkdownOptions::default(), &NeverCancel).is_ok()
    );
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(stairs.as_bytes()),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Ok(())
    );

    let deep_nested: String = (0..130)
        .map(|i| format!("{}- item\n", "  ".repeat(i)))
        .collect();
    assert_eq!(
        parse_markdown(deep_nested.as_bytes()).unwrap_err(),
        MarkdownError::DepthLimitExceeded
    );
    assert_eq!(
        scan_markdown_bytes(
            deep_nested.as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(deep_nested.as_bytes()),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );

    // CommonMark §4.6 Type 7 HTML blocks exclude ref defs and headings when not in paragraph.
    let m3_doc =
        b"<span>\n[fake_t7]: https://bad.example\n# Not A Heading\n\n[fake_t7]\n\n# Real Heading\n";
    let (t_m3, _) =
        parse_markdown_with_options(m3_doc, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    assert!(
        !t_m3.nodes().iter().any(|n| n.kind() == Some(NodeKind::Attr)
            && t_m3.raw_bytes(*n) == Some(b"https://bad.example")),
        "Type 7 HTML block leaked ref def"
    );
    let idx_m3 = scan_markdown_bytes(m3_doc, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_m3.headings.len(), 1);
    assert_eq!(idx_m3.headings[0].title, "Real Heading");

    // Type 7 must NOT interrupt an active paragraph.
    let m3_para = b"para\n<span>\n# Real After Para\n";
    let idx_m3_para =
        scan_markdown_bytes(m3_para, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_m3_para.headings.len(), 1);
    assert_eq!(idx_m3_para.headings[0].title, "Real After Para");

    // Blockquoted raw HTML blocks (<pre>, <!--, <span>) must NOT lazily swallow `outside`.
    for bq_in in [
        &b"> <pre>\n> code\noutside\n"[..],
        &b"> <!--\n> comment\noutside\n"[..],
        &b"> <span>\n> html\noutside\n"[..],
        &b"> para\n> <pre>\n> code\noutside\n"[..],
    ] {
        let (t_bq, _) =
            parse_markdown_with_options(bq_in, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let nodes = t_bq.nodes();
        let bq_idx = nodes
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                (n.kind() == Some(NodeKind::Element)
                    && nodes.get(i + 1).and_then(|t| t_bq.raw_bytes(*t)) == Some(b"blockquote"))
                .then_some(i)
            })
            .expect("blockquote element");
        let after_bq = t_bq.next_sibling(bq_idx);
        assert!(
            after_bq < nodes.len()
                && nodes[after_bq].kind() == Some(NodeKind::Element)
                && nodes.get(after_bq + 1).and_then(|t| t_bq.raw_bytes(*t)) == Some(b"p"),
            "outside paragraph was swallowed into blockquote for {:?}",
            core::str::from_utf8(bq_in)
        );
    }

    // Cross-node `[foo ]` + `<span>(url)</span>` (and nested `[a[b]]`) escapes `[`.
    let build_p_span_tape = |left: &str, right: &str| {
        let mut sink = TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, left.as_bytes(), NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"span")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"span", NodeKind::String, NodeRole::Key, 0);
        (regs, _) =
            sink.on_scalar_bytes(regs, right.as_bytes(), NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        sink.finish(0).unwrap()
    };

    for (left, right, expect_no_a) in [
        ("[foo ]", "(https://example.com)", false),
        ("[foo ]", "(/relative)", true),
        ("[a[b]]", "(/relative)", true),
    ] {
        let tape = build_p_span_tape(left, right);
        let mut out = Vec::new();
        write_markdown_at(&tape, 0, None, &MarkdownWriteOptions::default(), &mut out).unwrap();
        let rendered = String::from_utf8(out).unwrap();
        assert!(
            rendered.starts_with("\\["),
            "expected escaped `[` for ({left:?}, {right:?}), got {rendered:?}"
        );
        let (rt, _) = parse_markdown_with_options(
            rendered.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
        )
        .unwrap();
        if expect_no_a {
            assert_eq!(
                find_elem_tags(&rt),
                vec!["p"],
                "literal text turned into link: {rendered:?}"
            );
        } else {
            // `[foo ]` must remain literal text rather than becoming `<a href="...">foo </a>`.
            assert!(
                rt.nodes().iter().any(|n| {
                    n.kind() == Some(NodeKind::Text)
                        && rt.raw_bytes(*n).is_some_and(|b| b.starts_with(b"[foo ]("))
                }),
                "[foo ] became link label in {rendered:?}"
            );
        }
    }

    // Type 1 HTML block closes on any of `</pre>`, `</script>`, `</style>`, `</textarea>`.
    let s1_doc = b"<pre>\n</script>\n# After\n";
    let (t_s1, _) =
        parse_markdown_with_options(s1_doc, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    assert!(
        find_elem_tags(&t_s1).contains(&String::from("h1")),
        "parser did not close <pre> on </script>: {:?}",
        find_elem_tags(&t_s1)
    );
    let idx_s1 = scan_markdown_bytes(s1_doc, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_s1.headings.len(), 1);
    assert_eq!(idx_s1.headings[0].title, "After");

    let s1_ref = b"<textarea>\n</STYLE>\n[ok]: https://s1.example\n\n[ok]\n";
    let (t_s1_ref, _) =
        parse_markdown_with_options(s1_ref, &MarkdownOptions::flat(), &NeverCancel).unwrap();
    assert!(
        t_s1_ref
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr)
                && t_s1_ref.raw_bytes(*n) == Some(b"https://s1.example")),
        "BlockScanState did not close <textarea> on </STYLE>"
    );

    // Fenced code blocks inside blockquotes in `validate_markdown_read_at`.
    let bq_150 = "> ".repeat(150);
    let fenced_bq = format!("> ```\n{bq_150}\n> ```\n");
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(fenced_bq.as_bytes()),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Ok(())
    );
    let nested_fenced_bq = format!("> > ```\n> {bq_150}\n> > ```\n");
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(nested_fenced_bq.as_bytes()),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Ok(())
    );
    for failing in [
        format!("{bq_150}\n"),
        format!("> ```\n> ```\n{bq_150}\n"),
        format!("> ```\n\n{bq_150}\n"),
    ] {
        assert_eq!(
            validate_markdown_read_at(
                &SliceReadAt::new(failing.as_bytes()),
                &MarkdownOptions::default(),
                &NeverCancel
            ),
            Err(MarkdownError::DepthLimitExceeded),
            "expected DepthLimitExceeded for len={}",
            failing.len()
        );
    }

    // Blank line closing Type 6 / Type 7 HTML block inside a list ends HTML block and tracks list blank.
    for (tag, url) in [
        ("<div>", "https://t6-blank.example"),
        ("<span>", "https://t7-blank.example"),
    ] {
        let doc = format!("- {tag}\n  hello\n\n  para in list\n[r]: {url}\n\n[r]\n");
        let (t, _) =
            parse_markdown_with_options(doc.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        assert!(
            t.nodes().iter().any(
                |n| n.kind() == Some(NodeKind::Attr) && t.raw_bytes(*n) == Some(url.as_bytes())
            ),
            "missing resolved ref def {url} after blank-terminated {tag}"
        );
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn section_split_cap1_crlf_and_top_level_code_crlf_norm() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, ReadAt, SliceReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    // `max_section_bytes == Some(1)` keeps `\r\n` atomic and never double-counts line numbers.
    let sec_md = b"# H\r\na\r\nb\r\n";
    let res_sec = read_markdown_table_batches(
        Arc::new(SliceReadAt::new(sec_md.as_slice())) as Arc<dyn ReadAt>,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Sections,
            max_section_bytes: Some(1),
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let mut joined = String::new();
    let mut max_line_end = 0i64;
    for batch in &res_sec.batches {
        for r in 0..batch.len() {
            if let ScalarValue::Utf8(chunk) = batch.columns[5].slice_row_typed_scalar(r) {
                assert!(
                    !chunk.ends_with('\r'),
                    "split CRLF in half with chunk={chunk:?}"
                );
                joined.push_str(&chunk);
            }
            if let ScalarValue::Int64(le) = batch.columns[10].slice_row_typed_scalar(r) {
                max_line_end = max_line_end.max(le);
            }
        }
    }
    assert_eq!(joined, "# H\r\na\r\nb\r\n");
    assert_eq!(max_line_end, 3);

    // Top-level fenced code blocks with `\r\n` or `\r` normalize body line endings to `\n`.
    for raw in [
        "```rust\r\nlet a = 1;\r\nlet b = 2;\r\n```\r\n",
        "```rust\rlet a = 1;\rlet b = 2;\r```\r",
    ] {
        let res_code = read_markdown_table_batches(
            Arc::new(SliceReadAt::new(raw.as_bytes())) as Arc<dyn ReadAt>,
            &MarkdownOptions::default(),
            &MarkdownTableOptions {
                view: MarkdownView::Code,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(res_code.batches[0].len(), 1);
        assert_eq!(
            res_code.batches[0].columns[3].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("let a = 1;\nlet b = 2;\n"))
        );
    }
}

#[test]
fn validate_stream_list_fences_indented_bq_and_digit_lines() {
    use crate::formats::markdown::validate_markdown_read_at;
    use crate::host::SliceReadAt;

    let opts3 = MarkdownOptions {
        max_depth: 3,
        ..MarkdownOptions::default()
    };
    let opts4 = MarkdownOptions {
        max_depth: 4,
        ..MarkdownOptions::default()
    };
    let opts2 = MarkdownOptions {
        max_depth: 2,
        ..MarkdownOptions::default()
    };

    // MF-1: list-scoped fences suppress `- `/`>` counting inside fence body and close early on
    // dedented non-whitespace lines (re-processing that exact byte).
    for ok_doc in [
        "- a\n  - b\n    ```\n    - - - - not a list\n    ```\n",
        "- ```\n  - - - - not a list\n  ```\n",
        "1. ```\n   - - - - not a list\n   ```\n",
        "- item\n  ```\n\n  - - - - still fenced after blank\n  ```\n",
    ] {
        assert_eq!(
            validate_markdown_read_at(&SliceReadAt::new(ok_doc.as_bytes()), &opts3, &NeverCancel),
            Ok(()),
            "false positive DepthLimitExceeded for {ok_doc:?}"
        );
    }
    for err_doc in [
        "- item\n  ```\n  code\n> > > > deep\n",
        "- item\n  ```\n  code\n  ```\n> > > > deep after close\n",
        "- - - - ```\n  code\n  ```\n",
    ] {
        assert_eq!(
            validate_markdown_read_at(&SliceReadAt::new(err_doc.as_bytes()), &opts3, &NeverCancel),
            Err(MarkdownError::DepthLimitExceeded),
            "missed DepthLimitExceeded for {err_doc:?}"
        );
    }

    // MF-2: deep blockquotes inside indented list continuations & preserving enclosing list depth.
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(b"- a\n  - b\n    > > > > > > > > deep\n"),
            &opts4,
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        validate_markdown_read_at(&SliceReadAt::new(b"- a\n  > > > x\n"), &opts3, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        validate_markdown_read_at(&SliceReadAt::new(b"- a\n  > > x\n"), &opts3, &NeverCancel),
        Ok(())
    );
    // Blockquote inside list must preserve enclosing list depth for subsequent list lines.
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(b"- a\n  > b\n  - c\n    - d\n      - e\n"),
            &opts3,
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );

    // MF-3: digit-only lines (1..=9 digits) and non-TB `_`/`--` lines:
    // - After a blank line, they close the list item (depth 2 -> Ok at max_depth = 2).
    // - Without a blank line, per CommonMark 0.31.2 §5.2 they lazily continue `- a`'s paragraph,
    //   keeping `- a` open so `  - b` / `    - c` reaches true depth 3 (parity with parse_markdown).
    for ok_doc in [
        "- a\n\n1\n  - b\n    - c\n",
        "- a\n\n123456789\n  - b\n    - c\n",
        "- a\n\n_\n  - b\n    - c\n",
    ] {
        assert_eq!(
            validate_markdown_read_at(&SliceReadAt::new(ok_doc.as_bytes()), &opts2, &NeverCancel),
            Ok(()),
            "digit/symbol line after blank failed to pop list for {ok_doc:?}"
        );
    }
    for lazy_doc in [
        "- a\n1\n  - b\n    - c\n",
        "- a\n123456789\n  - b\n    - c\n",
        "- a\n_\n  - b\n    - c\n",
    ] {
        assert_eq!(
            validate_markdown_read_at(&SliceReadAt::new(lazy_doc.as_bytes()), &opts2, &NeverCancel),
            Err(MarkdownError::DepthLimitExceeded),
            "lazy continuation depth mismatch at max_depth=2 for {lazy_doc:?}"
        );
        assert_eq!(
            validate_markdown_read_at(&SliceReadAt::new(lazy_doc.as_bytes()), &opts3, &NeverCancel),
            Ok(()),
            "lazy continuation should succeed at max_depth=3 for {lazy_doc:?}"
        );
    }
}

#[test]
fn index_builder_inner_para_blocks_type7_and_type7_rejects_self_closing_type1() {
    use super::inline::is_html_block_type7_line;
    use crate::formats::markdown::scan_markdown_bytes;

    // MF-4: Type 7 HTML tags must NOT interrupt paragraphs inside blockquotes or list items.
    for doc in [
        "> paragraph\n> <span class=\"x\">\n> ```rust\n> fn main() {}\n> ```\n",
        "- paragraph\n  <span class=\"x\">\n  ```rust\n  fn main() {}\n  ```\n",
    ] {
        let idx =
            scan_markdown_bytes(doc.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
        assert_eq!(idx.code_blocks.len(), 1, "missing rust block for {doc:?}");
        assert_eq!(idx.code_blocks[0].lang, "rust");
    }

    // Without an active inner paragraph (first line or after ATX heading), Type 7 DOES open.
    for doc in [
        "> <span class=\"x\">\n> ```rust\n> fn main() {}\n> ```\n",
        "- <span class=\"x\">\n  ```rust\n  fn main() {}\n  ```\n",
        "> # Heading\n> <span class=\"x\">\n> ```rust\n> fn main() {}\n> ```\n",
    ] {
        let idx =
            scan_markdown_bytes(doc.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
        assert_eq!(
            idx.code_blocks.len(),
            0,
            "Type 7 should have swallowed fence for {doc:?}"
        );
    }

    // SF-2: self-closing Type 1 tags (`<pre/>`, `<script/>`, `<style/>`, `<textarea/>`) are NOT Type 7.
    for rejected in ["<pre/>", "<script/>", "<style/>", "<textarea/>", "<PRE/>"] {
        assert!(
            !is_html_block_type7_line(rejected),
            "{rejected} must not open a Type 7 HTML block"
        );
        let doc = format!("{rejected}\n# After\n");
        let (tape, _) =
            parse_markdown_with_options(doc.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        assert!(
            find_elem_tags(&tape).contains(&String::from("h1")),
            "{rejected} swallowed # After into HTML block: {:?}",
            find_elem_tags(&tape)
        );
    }
    assert!(!is_html_block_type7_line("<PRE />"));
    assert!(is_html_block_type7_line("</pre>"));
    assert!(is_html_block_type7_line("<pre-x>"));
}

#[test]
fn writer_balanced_brackets_and_tilde_boundary_escaping() {
    use crate::formats::markdown::{MarkdownWriteOptions, write_markdown_at};
    use crate::model::{DemandSink, NodeRole, TapeSink, node_flags};

    // MF-5: balanced-bracket escaping for nested `[a[b]]` forms (both relative URLs and full URLs).
    for (md_in, expected_text, expect_escaped) in [
        ("\\[a[b]](/path)\n", "[a[b]](/path)", "\\[a[b]](/path)"),
        (
            "\\[a[b]](https://example.com)\n",
            "[a[b]](https://example.com)",
            "\\[a[b]](",
        ),
        ("\\[a[b]][ref]\n", "[a[b]][ref]", "\\[a[b]][ref]"),
        (
            "!\\[a[b]](img.png)\n",
            "![a[b]](img.png)",
            "!\\[a[b]](img.png)",
        ),
        ("\\[\\[a](/path)]\n", "[[a](/path)]", "\\[\\[a](/path)]"),
        (
            "\\[\\[a](https://example.com)]\n",
            "[[a](https://example.com)]",
            "\\[\\[a](",
        ),
    ] {
        let (t1, f1) =
            parse_markdown_with_options(md_in.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let mut out = Vec::new();
        write_markdown_at(
            &t1,
            0,
            f1.as_ref(),
            &MarkdownWriteOptions::default(),
            &mut out,
        )
        .unwrap();
        let rendered = String::from_utf8(out).unwrap();
        assert!(
            rendered.contains(expect_escaped),
            "expected {expect_escaped:?} in {rendered:?} for {md_in:?}"
        );
        let (t2, _) = parse_markdown_with_options(
            rendered.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(
            find_elem_tags(&t2),
            find_elem_tags(&t1),
            "round-trip altered element structure for {md_in:?} -> {rendered:?}"
        );
        let got_text: String = t2
            .nodes()
            .iter()
            .filter(|n| n.kind() == Some(NodeKind::Text))
            .filter_map(|n| t2.raw_bytes(*n))
            .filter_map(|b| core::str::from_utf8(b).ok())
            .collect();
        assert_eq!(got_text, expected_text, "rendered={rendered:?}");
    }

    // MF-5 cross-node `[foo ]` + `<span>(https://example.com)</span>`.
    let mut sink = TapeSink::new(&[]);
    let mut r = sink.init_regs();
    (r, _) = sink.on_open(r, 0, NodeKind::Document, NodeRole::Value);
    (r, _) = sink.on_open(
        r,
        crate::model::pack_element_lo(
            0,
            0,
            crate::model::node_ns::NONE,
            crate::model::hash_name16(b"p"),
        ),
        NodeKind::Element,
        NodeRole::Value,
    );
    (r, _) = sink.on_scalar_bytes(
        r,
        b"p",
        NodeKind::String,
        NodeRole::Key,
        node_flags::PURE_ASCII,
    );
    (r, _) = sink.on_scalar_bytes(
        r,
        b"[foo ]",
        NodeKind::Text,
        NodeRole::Value,
        node_flags::PURE_ASCII,
    );
    (r, _) = sink.on_open(
        r,
        crate::model::pack_element_lo(
            0,
            0,
            crate::model::node_ns::NONE,
            crate::model::hash_name16(b"span"),
        ),
        NodeKind::Element,
        NodeRole::Value,
    );
    (r, _) = sink.on_scalar_bytes(
        r,
        b"span",
        NodeKind::String,
        NodeRole::Key,
        node_flags::PURE_ASCII,
    );
    (r, _) = sink.on_scalar_bytes(
        r,
        b"(https://example.com)",
        NodeKind::Text,
        NodeRole::Value,
        node_flags::PURE_ASCII,
    );
    (r, _) = sink.on_close(r, 0, NodeKind::Element);
    (r, _) = sink.on_close(r, 0, NodeKind::Element);
    (r, _) = sink.on_close(r, 0, NodeKind::Document);
    sink.finish_regs(r);
    let span_tape = sink.finish(0).unwrap();
    let mut span_out = Vec::new();
    write_markdown_at(
        &span_tape,
        0,
        None,
        &MarkdownWriteOptions::default(),
        &mut span_out,
    )
    .unwrap();
    let span_md = String::from_utf8(span_out).unwrap();
    assert!(
        span_md.contains("\\[foo ]"),
        "expected escaped `[foo ]`, got {span_md:?}"
    );
    let (span_rt, _) =
        parse_markdown_with_options(span_md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert!(
        span_rt.nodes().iter().any(|n| {
            n.kind() == Some(NodeKind::Text)
                && span_rt
                    .raw_bytes(*n)
                    .is_some_and(|b| b.starts_with(b"[foo ]("))
        }),
        "[foo ] became link label in {span_md:?}"
    );

    // MF-6: `~` stays unescaped when whitespace-isolated (`a ~ b`), but escapes at node boundaries.
    let (t_iso, f_iso) =
        parse_markdown_with_options(b"a ~ b\n", &MarkdownOptions::flat(), &NeverCancel).unwrap();
    let mut iso_out = Vec::new();
    write_markdown_at(
        &t_iso,
        0,
        f_iso.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut iso_out,
    )
    .unwrap();
    assert_eq!(String::from_utf8(iso_out).unwrap(), "a ~ b\n");

    for tilde_in in ["*a*\\~*b*\\~*c*\n", "*a*\\~ b \\~*c*\n"] {
        let (t1, f1) = parse_markdown_with_options(
            tilde_in.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
        )
        .unwrap();
        assert!(!find_elem_tags(&t1).contains(&String::from("del")));
        let mut out = Vec::new();
        write_markdown_at(
            &t1,
            0,
            f1.as_ref(),
            &MarkdownWriteOptions::default(),
            &mut out,
        )
        .unwrap();
        let rendered = String::from_utf8(out).unwrap();
        let (t2, _) = parse_markdown_with_options(
            rendered.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(
            find_elem_tags(&t2),
            find_elem_tags(&t1),
            "tilde round-trip injected <del> for {tilde_in:?} -> {rendered:?}"
        );
    }
}

#[test]
fn list_item_lazy_continuation_state_machine() {
    // MF-7: fenced code, HTML block, ATX heading, and Type 7 HTML block inside a list item must
    // close the list item before an unindented `outside` paragraph.
    for doc in [
        "- ```\n  code\noutside\n",
        "- <div>\n  html\noutside\n",
        "- # Heading\noutside\n",
        "- <span>\n  html\noutside\n",
    ] {
        let (tape, _) =
            parse_markdown_with_options(doc.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let nodes = tape.nodes();
        let ul_idx = nodes
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                (n.kind() == Some(NodeKind::Element)
                    && nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)) == Some(b"ul"))
                .then_some(i)
            })
            .expect("ul element");
        let after_ul = tape.next_sibling(ul_idx);
        assert!(
            after_ul < nodes.len()
                && nodes[after_ul].kind() == Some(NodeKind::Element)
                && nodes.get(after_ul + 1).and_then(|t| tape.raw_bytes(*t)) == Some(b"p"),
            "outside paragraph was swallowed into list item for {doc:?}: {:?}",
            find_elem_tags(&tape)
        );
    }

    // Type 7 HTML tag does NOT interrupt a paragraph inside a list item (lazy continuation allowed).
    let (t_t7, _) =
        parse_markdown_with_options(b"- para\n<span>\n", &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let tags_t7 = find_elem_tags(&t_t7);
    assert_eq!(tags_t7, vec!["ul", "li"]);

    // Ordered list siblings `1. a\n2. b\n` remain two separate `<li>` items.
    let (t_ol, _) =
        parse_markdown_with_options(b"1. a\n2. b\n", &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert_eq!(find_elem_tags(&t_ol), vec!["ol", "li", "li"]);
}

#[test]
fn block_and_inline_state_machine_edges() {
    use super::block::{LineStartKind, SlugDedupTable, classify_line_start};
    use super::inline_fast::{InlineEmitSink, InlineScratch};
    use super::scan::scan_markdown_bytes;

    struct HtmlSink(String);
    impl<'a> InlineEmitSink<'a> for HtmlSink {
        fn on_text(&mut self, s: &'a str) {
            self.0.push_str(s);
        }
        fn on_text_bytes(&mut self, b: &[u8]) {
            self.0.push_str(core::str::from_utf8(b).unwrap_or(""));
        }
        fn on_raw_html(&mut self, s: &'a str) {
            self.0.push_str(s);
        }
        fn on_comment(&mut self, body: &'a str) {
            self.0.push_str("<!--");
            self.0.push_str(body);
            self.0.push_str("-->");
        }
        fn on_hard_break(&mut self) {
            self.0.push_str("<br />");
        }
        fn on_code_span(&mut self, raw: &'a str, trimmed: bool) {
            let s = if trimmed && raw.len() >= 2 {
                &raw[1..raw.len() - 1]
            } else {
                raw
            };
            self.0.push_str("<code>");
            self.0.push_str(s);
            self.0.push_str("</code>");
        }
        fn on_open_em(&mut self, _: bool) {
            self.0.push_str("<em>");
        }
        fn on_close_em(&mut self) {
            self.0.push_str("</em>");
        }
        fn on_open_strong(&mut self, _: bool) {
            self.0.push_str("<strong>");
        }
        fn on_close_strong(&mut self) {
            self.0.push_str("</strong>");
        }
        fn on_open_del(&mut self, _: bool) {
            self.0.push_str("<del>");
        }
        fn on_close_del(&mut self) {
            self.0.push_str("</del>");
        }
        fn on_open_link(&mut self, href: &str, title: Option<&str>, _: bool) {
            self.0.push_str("<a href=\"");
            self.0.push_str(href);
            self.0.push('"');
            if let Some(t) = title {
                self.0.push_str(" title=\"");
                self.0.push_str(t);
                self.0.push('"');
            }
            self.0.push('>');
        }
        fn on_close_link(&mut self) {
            self.0.push_str("</a>");
        }
        fn on_image(&mut self, src: &str, alt: &str, _: Option<&str>) {
            self.0.push_str("<img src=\"");
            self.0.push_str(src);
            self.0.push_str("\" alt=\"");
            self.0.push_str(alt);
            self.0.push_str("\" />");
        }
        fn on_footnote_ref(&mut self, label: &'a str, _: &str) {
            self.0.push_str("[^");
            self.0.push_str(label);
            self.0.push(']');
        }
    }

    let render_fast = |input: &str| -> String {
        let mut sc = InlineScratch::new();
        let mut sink = HtmlSink(String::new());
        sc.parse_and_emit(input, None, None, &mut sink);
        sink.0
    };

    let render_flat_html = |md: &str| -> String {
        fn walk(tape: &TreeTape<'_>, idx: usize, out: &mut String) {
            let nodes = tape.nodes();
            let n = nodes[idx];
            match n.kind() {
                Some(NodeKind::Document) => {
                    let mut c = idx + 1;
                    let end = tape.next_sibling(idx);
                    while c < end {
                        walk(tape, c, out);
                        c = tape.next_sibling(c);
                    }
                }
                Some(NodeKind::Element) => {
                    let tag = core::str::from_utf8(tape.raw_bytes(nodes[idx + 1]).unwrap_or(b""))
                        .unwrap_or("");
                    out.push('<');
                    out.push_str(tag);
                    let end = tape.next_sibling(idx);
                    let mut c = idx + 2;
                    while c < end && nodes[c].role() == Some(crate::model::NodeRole::Key) {
                        c = tape.next_sibling(c);
                        if c < end && nodes[c].kind() == Some(NodeKind::Attr) {
                            c = tape.next_sibling(c);
                        }
                    }
                    out.push('>');
                    while c < end {
                        walk(tape, c, out);
                        c = tape.next_sibling(c);
                    }
                    out.push_str("</");
                    out.push_str(tag);
                    out.push('>');
                }
                Some(NodeKind::Text) => {
                    if let Some(b) = tape.raw_bytes(n) {
                        out.push_str(core::str::from_utf8(b).unwrap_or(""));
                    }
                }
                _ => {}
            }
        }
        let (tape, _) =
            parse_markdown_with_options(md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let mut out = String::new();
        walk(&tape, 0, &mut out);
        out
    };

    // Stale fresh_bq_id / fresh_list_item_id cleared on non-para start / blank line.
    let (bq_t, _) = parse_markdown_with_options(
        b"> # Heading\n\n[!NOTE]\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    assert!(
        !bq_t
            .nodes()
            .iter()
            .any(|n| bq_t.raw_bytes(*n) == Some(b"data-callout"))
    );
    let (li_t, _) = parse_markdown_with_options(
        b"- # Heading\n\n[x] para\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    assert!(
        !li_t
            .nodes()
            .iter()
            .any(|n| li_t.raw_bytes(*n) == Some(b"data-task"))
    );

    // Reference definition resets ActiveLeaf::None and rejects >3 leading spaces.
    let html_ref_code = render_flat_html("[a]: https://example.com\n    code\n");
    assert!(
        html_ref_code.contains("<pre><code>code\n</code></pre>"),
        "{html_ref_code}"
    );
    let html_ref_ind4 = render_flat_html("    [a]: https://example.com\n[a]\n");
    assert!(!html_ref_ind4.contains("<a "), "{html_ref_ind4}");

    // Seeded SlugDedupTable deduplicates accurately with different seeds.
    let mut s1 = SlugDedupTable::new(16, 42);
    let (o0, l0) = s1.intern_title("Hello World");
    let (o1, l1) = s1.intern_title("Hello World");
    assert_eq!(s1.get_str(o0, l0), "hello-world");
    assert_eq!(s1.get_str(o1, l1), "hello-world-1");
    let mut s2 = SlugDedupTable::new(16, 999);
    let (o2, l2) = s2.intern_title("Hello World");
    assert_eq!(s2.get_str(o2, l2), "hello-world");

    // Emphasis emit order: closes, then remaining literal chars, then opens.
    assert_eq!(render_fast("*a***b*"), "<em>a</em>*<em>b</em>");

    // Emphasis scope seals flags and skips LinkClose interiors.
    assert_eq!(render_fast("[*a](u) b*"), "<a href=\"u\">*a</a> b*");
    assert_eq!(
        render_fast("![*a](u) b*"),
        "<img src=\"u\" alt=\"*a\" /> b*"
    );

    // Inline link destination watermarks only latch when closing delimiter is absent to EOF.
    assert_eq!(
        render_fast("[a](<foo>bar) [b](https://ok.com)"),
        "[a](<foo>bar) <a href=\"https://ok.com\">b</a>"
    );
    assert_eq!(
        render_fast("[a](<unclosed [b](https://ok.com)"),
        "[a](<unclosed <a href=\"https://ok.com\">b</a>"
    );
    assert_eq!(
        render_fast("[a](foo(bar)[b](https://ok.com)"),
        "[a](foo(bar)<a href=\"https://ok.com\">b</a>"
    );

    // Image alt extraction runs after emphasis resolution and keeps unmatched literal delims.
    assert_eq!(
        render_fast("![foo *bar*](train.jpg)"),
        "<img src=\"train.jpg\" alt=\"foo bar\" />"
    );
    assert_eq!(
        render_fast("![***foo*](img)"),
        "<img src=\"img\" alt=\"**foo\" />"
    );
    assert_eq!(
        render_fast("![see <https://x.io>](img)"),
        "<img src=\"img\" alt=\"see https://x.io\" />"
    );

    // GFM email autolink stops at paired emphasis closers and checks left boundary for mailto:.
    assert_eq!(render_fast("_a_@example.com"), "<em>a</em>@example.com");
    assert_eq!(render_fast("xmailto:a@b.com"), "xmailto:a@b.com");

    // OverflowTags stays O(N log K) on huge delimiter runs and max_depth caps inline nesting.
    let huge_stars = "*".repeat(400);
    let opts_d50 = MarkdownOptions {
        max_depth: 50,
        ..MarkdownOptions::flat()
    };
    let deep_em = format!("{huge_stars}x{huge_stars}");
    let (deep_tape, _) =
        parse_markdown_with_options(deep_em.as_bytes(), &opts_d50, &NeverCancel).unwrap();
    let strong_count = find_elem_tags(&deep_tape)
        .iter()
        .filter(|t| t.as_str() == "strong" || t.as_str() == "em")
        .count();
    assert_eq!(
        strong_count, 50,
        "inline nesting must cap cleanly at max_depth=50"
    );
    let run_10k = "**********".repeat(1_000);
    let _ = render_fast(&format!("{run_10k}x{run_10k}"));

    // CRLF/LF contiguous paragraph trims continuation leading spaces.
    assert_eq!(render_flat_html("hello\n  world\n"), "<p>hello\nworld</p>");

    // 1-line indented code and container fenced code emit trailing `\n`.
    assert_eq!(
        render_flat_html("    foo\n"),
        "<pre><code>foo\n</code></pre>"
    );
    assert_eq!(
        render_flat_html("> ```\n> foo\n> ```\n"),
        "<blockquote><pre><code>foo\n</code></pre></blockquote>"
    );

    // Table promotion preserves preceding contiguous paragraph lines.
    let tbl_html = render_flat_html("Intro\na | b\n- | -\n1 | 2\n");
    assert!(tbl_html.contains("<p>Intro</p>"), "{tbl_html}");
    assert!(tbl_html.contains("<table>"), "{tbl_html}");

    // Scanner does not double-shift frontmatter line count into stats.lines.
    let fm_doc = b"---\ntitle: Hi\n---\n\nBody\n";
    let idx = scan_markdown_bytes(fm_doc, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(
        idx.stats.lines, 5,
        "expected 5 lines, got {}",
        idx.stats.lines
    );

    // Link tail validation (ws before title after <dest>, 32-paren cap, control chars).
    assert_eq!(render_fast("[a](<u>\"t\")"), "[a](<u>\"t\")");
    assert_eq!(
        render_fast("[a](<u> \"t\")"),
        "<a href=\"u\" title=\"t\">a</a>"
    );
    assert_eq!(render_fast("[a](<u\x01>)"), "<a href=\"u\x01\">a</a>");
    assert_eq!(render_fast("[a](u\x01)"), "[a](u\x01)");
    assert_eq!(
        render_fast(&format!("[a]({}x{})", "(".repeat(33), ")".repeat(33))),
        format!("[a]({}x{})", "(".repeat(33), ")".repeat(33))
    );

    // Code span trims `\n` and 2-space HardBreak strips leading spaces on next line.
    assert_eq!(render_fast("`\na\n`"), "<code>a</code>");
    assert_eq!(render_fast("a  \n  b"), "a<br />b");
    assert_eq!(render_fast("www.foo"), "www.foo");
    assert_eq!(render_fast("http://a"), "http://a");

    // `classify_line_start` detects GFM table delimiter rows.
    assert_eq!(
        classify_line_start("| --- | :---: |"),
        LineStartKind::BlockMarker
    );
    assert_eq!(classify_line_start("--- | ---"), LineStartKind::BlockMarker);

    // Scanner strips frontmatter when enabled, tracks max_depth, and keeps BOM after frontmatter.
    let fm_with_bom = b"---\na: 1\n---\n\xEF\xBB\xBF# H1\n";
    let idx_bom =
        scan_markdown_bytes(fm_with_bom, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_bom.headings.len(), 0); // `\u{FEFF}# H1` is NOT stripped so `#` is not at col 0!
    let nested_idx =
        scan_markdown_bytes(b"> - a\n", &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert!(nested_idx.stats.max_depth >= 2);
}

#[test]
fn commonmark_and_gfm_edge_cases() {
    use super::inline_fast::{InlineEmitSink, InlineScratch};
    use super::{scan_markdown_bytes, scan_markdown_read_at};
    use crate::host::ReadAt;

    fn render_html_with_opts(md: &[u8], opts: &MarkdownOptions) -> String {
        fn walk(tape: &TreeTape<'_>, idx: usize, out: &mut String) {
            let nodes = tape.nodes();
            let n = nodes[idx];
            match n.kind() {
                Some(NodeKind::Document) => {
                    let mut c = idx + 1;
                    let end = tape.next_sibling(idx);
                    while c < end {
                        walk(tape, c, out);
                        c = tape.next_sibling(c);
                    }
                }
                Some(NodeKind::Element) => {
                    let tag = core::str::from_utf8(tape.raw_bytes(nodes[idx + 1]).unwrap_or(b""))
                        .unwrap_or("");
                    out.push('<');
                    out.push_str(tag);
                    let end = tape.next_sibling(idx);
                    let mut c = idx + 2;
                    while c < end && nodes[c].role() == Some(crate::model::NodeRole::Key) {
                        let k = core::str::from_utf8(tape.raw_bytes(nodes[c]).unwrap_or(b""))
                            .unwrap_or("");
                        c = tape.next_sibling(c);
                        if c < end && nodes[c].kind() == Some(NodeKind::Attr) {
                            let v = core::str::from_utf8(tape.raw_bytes(nodes[c]).unwrap_or(b""))
                                .unwrap_or("");
                            out.push(' ');
                            out.push_str(k);
                            out.push_str("=\"");
                            out.push_str(v);
                            out.push('"');
                            c = tape.next_sibling(c);
                        }
                    }
                    out.push('>');
                    while c < end {
                        walk(tape, c, out);
                        c = tape.next_sibling(c);
                    }
                    out.push_str("</");
                    out.push_str(tag);
                    out.push('>');
                }
                Some(NodeKind::Text) => {
                    if let Some(b) = tape.raw_bytes(n) {
                        out.push_str(core::str::from_utf8(b).unwrap_or(""));
                    }
                }
                _ => {}
            }
        }
        let (tape, _) = parse_markdown_with_options(md, opts, &NeverCancel).unwrap();
        let mut out = String::new();
        walk(&tape, 0, &mut out);
        out
    }

    let render_html = |md: &[u8]| render_html_with_opts(md, &MarkdownOptions::flat());

    fn list_is_loose(
        tape: &TreeTape<'_>,
        facts: Option<&crate::model::facts::TreeFacts>,
    ) -> Vec<bool> {
        let mut res = Vec::new();
        for (i, &n) in tape.nodes().iter().enumerate() {
            if n.kind() == Some(NodeKind::Element)
                && i + 1 < tape.nodes().len()
                && matches!(
                    tape.raw_bytes(tape.nodes()[i + 1]),
                    Some(b"ul") | Some(b"ol")
                )
            {
                let loose = facts.is_some_and(|f| {
                    f.facts_for(i as u32)
                        .iter()
                        .any(|fe| fe.kind == FactKind::Style(FactStyle::LooseList))
                });
                res.push(loose);
            }
        }
        res
    }

    // 1. O(N^2) DoS in resolve_emphasis_scope.
    let pat1 = format!("{}{}", "*a ".repeat(20_000), " a*".repeat(20_000));
    let _ = parse_markdown_with_options(pat1.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
        .unwrap();
    let pat2 = format!(
        "{}{}{}",
        "*a ".repeat(15_000),
        "_x ".repeat(15_000),
        " a*".repeat(15_000)
    );
    let _ = parse_markdown_with_options(pat2.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
        .unwrap();

    // 2. O(N^2) DoS + CommonMark Example 569 in handle_close_bracket.
    assert_eq!(
        render_html(b"[foo]: /url\n\n[foo][bar"),
        "<p><a href=\"/url\">foo</a>[bar</p>"
    );
    let pat_br = format!(
        "{}{}{}",
        "[".repeat(10_000),
        " ".repeat(10_000),
        "]".repeat(10_000)
    );
    let _ = parse_markdown_with_options(pat_br.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
        .unwrap();

    // 3. Top-level Setext heading closes previous <section> instead of nesting inside it.
    let sec_opts = MarkdownOptions {
        group_sections: true,
        ..MarkdownOptions::default()
    };
    let (sec_tape, _) =
        parse_markdown_with_options(b"# First\n\nSecond\n======\n", &sec_opts, &NeverCancel)
            .unwrap();
    let mut top_sections = 0usize;
    let mut c = 1;
    let doc_end = sec_tape.next_sibling(0);
    while c < doc_end {
        if sec_tape.nodes()[c].kind() == Some(NodeKind::Element)
            && sec_tape.raw_bytes(sec_tape.nodes()[c + 1]) == Some(b"section")
        {
            top_sections += 1;
        }
        c = sec_tape.next_sibling(c);
    }
    assert_eq!(
        top_sections, 2,
        "Setext heading must be a sibling top-level <section>, not nested"
    );

    // 4. Lazy continuation after ref-def does not drop line.
    assert_eq!(
        render_html(b"> [foo]: /url\nbar\n"),
        "<blockquote></blockquote><p>bar</p>"
    );

    // 5. Empty-first-line list item does not break on subsequent internal blank line.
    let html5 = render_html(b"-\n  foo\n\n  bar\n");
    assert_eq!(html5, "<ul><li><p>foo</p><p>bar</p></li></ul>");

    // 6. Tight vs loose list handling.
    let (t6a, f6a) = parse_markdown_with_options(
        b"- a\n  - sub1\n\n- b\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(list_is_loose(&t6a, f6a.as_ref()), vec![true, false]);

    let (t6b, f6b) = parse_markdown_with_options(
        b"- > a\n  >\n  > b\n- c\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(list_is_loose(&t6b, f6b.as_ref()), vec![false]);

    let (t6c, f6c) = parse_markdown_with_options(
        b"- a\n  - b\n\n  - c\n- d\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(list_is_loose(&t6c, f6c.as_ref()), vec![false, true]);

    let (t6d, f6d) = parse_markdown_with_options(
        b"- a\n  ```\n  x\n\n  y\n  ```\n- b\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(list_is_loose(&t6d, f6d.as_ref()), vec![false]);

    // 7. GFM extended autolink edge cases.
    assert_eq!(
        render_html(b"_https://example.com_"),
        "<p><em><a href=\"https://example.com\">https://example.com</a></em></p>"
    );
    assert_eq!(
        render_html(b"__https://example.com__"),
        "<p><strong><a href=\"https://example.com\">https://example.com</a></strong></p>"
    );
    assert_eq!(
        render_html(b"_www.example.com_"),
        "<p><em><a href=\"http://www.example.com\">www.example.com</a></em></p>"
    );
    assert_eq!(
        render_html(b"_foo@bar.com_"),
        "<p><em><a href=\"mailto:foo@bar.com\">foo@bar.com</a></em></p>"
    );
    assert_eq!(
        render_html(b"__foo@bar.com__"),
        "<p><strong><a href=\"mailto:foo@bar.com\">foo@bar.com</a></strong></p>"
    );
    assert_eq!(
        render_html(b"https://example.com\\*tail"),
        "<p><a href=\"https://example.com\">https://example.com</a>*tail</p>"
    );
    assert_eq!(
        render_html(b"foo\\_bar@example.com"),
        "<p>foo_bar@example.com</p>"
    );
    assert_eq!(
        render_html(b"\\*https://example.com"),
        "<p>*https://example.com</p>"
    );
    assert_eq!(
        render_html(b"\\_www.example.com"),
        "<p>_www.example.com</p>"
    );
    assert_eq!(
        render_html(b"\\(https://example.com"),
        "<p>(https://example.com</p>"
    );
    assert_eq!(
        render_html(b"https://example.com_/"),
        "<p>https://example.com_/</p>"
    );

    // 8. Single trailing space (and tab) before soft break is stripped.
    assert_eq!(render_html(b"foo \nbar\n"), "<p>foo\nbar</p>");
    assert_eq!(render_html(b"foo\t\nbar\n"), "<p>foo\nbar</p>");

    // 9. Single empty line inside container/indented fenced code block emits `\n`.
    assert_eq!(
        render_html(b"> ```\n>\n> ```\n"),
        "<blockquote><pre><code>\n</code></pre></blockquote>"
    );

    // 10. Failed ref-def followed by Setext underline promotes to heading.
    assert_eq!(render_html(b"[foo]:\n===\n"), "<h1>[foo]:</h1>");
    assert_eq!(render_html(b"[foo]:\n---\n"), "<h2>[foo]:</h2>");

    // 11. MarkdownIndex / MarkdownStats accuracy.
    let doc11 = b"# [Top](https://a.com) ###\n\n| h |\n| - |\n| [cell](https://b.com) |\n\n<div>\nhi\n</div>\n\n[ref]: /x\n\n";
    let idx11 = scan_markdown_bytes(doc11, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(
        idx11.stats.lines, 12,
        "stats.lines must count all fed lines"
    );
    assert_eq!(
        idx11.stats.links, 2,
        "must count links in top-level ATX heading and table body"
    );
    assert_eq!(
        &doc11[idx11.headings[0].title_start as usize..idx11.headings[0].title_end as usize],
        b"[Top](https://a.com)",
        "title_end must exclude trailing closing hashes"
    );
    let nest11 =
        scan_markdown_bytes(b"> - a\n", &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(
        nest11.stats.blocks, 1,
        "only top-level container counts toward stats.blocks"
    );

    // 12. extract_alt_from_marks normalizes `\n`, `\0`, and `\|` in table cells.
    struct AltCap(String);
    impl<'a> InlineEmitSink<'a> for AltCap {
        fn on_text(&mut self, _: &'a str) {}
        fn on_text_bytes(&mut self, _: &[u8]) {}
        fn on_raw_html(&mut self, _: &'a str) {}
        fn on_comment(&mut self, _: &'a str) {}
        fn on_hard_break(&mut self) {}
        fn on_code_span(&mut self, _: &'a str, _: bool) {}
        fn on_open_em(&mut self, _: bool) {}
        fn on_close_em(&mut self) {}
        fn on_open_strong(&mut self, _: bool) {}
        fn on_close_strong(&mut self) {}
        fn on_open_del(&mut self, _: bool) {}
        fn on_close_del(&mut self) {}
        fn on_open_link(&mut self, _: &str, _: Option<&str>, _: bool) {}
        fn on_close_link(&mut self) {}
        fn on_image(&mut self, _: &str, alt: &str, _: Option<&str>) {
            self.0.push_str(alt);
        }
        fn on_footnote_ref(&mut self, _: &'a str, _: &str) {}
    }
    let mut sc = InlineScratch::new();
    let mut cap = AltCap(String::new());
    let cell = &super::block::split_table_row("| ![`a\\|b\nc\0d`](img) |")[0];
    sc.parse_and_emit(cell, None, None, &mut cap);
    assert_eq!(cap.0, "a|b c\u{FFFD}d");

    // 13. Streaming 64 KiB+ HTML block line detects closing delimiter past truncation.
    struct ChunkOnlyReadAt(Vec<u8>);
    impl ReadAt for ChunkOnlyReadAt {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            let e = s + dst.len();
            dst.copy_from_slice(&self.0[s..e]);
            Ok(())
        }
    }
    let mut big_html = Vec::new();
    big_html.extend_from_slice(b"<!-- ");
    big_html.resize(big_html.len() + 70_000, b'x');
    big_html.extend_from_slice(b" -->\n# After\n");
    let ra_big = ChunkOnlyReadAt(big_html);
    let idx_big =
        scan_markdown_read_at(&ra_big, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_big.headings.len(), 1);
    assert_eq!(idx_big.headings[0].title, "After");

    // 16. Escaping `\\` inside angle-bracketed URLs.
    let (url_tape, url_facts) = parse_markdown_with_options(
        b"[link](<a b\\\\c\\<d\\>>)\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    let url_out =
        super::write::write_markdown(&url_tape, url_facts.as_ref(), &WriteOptions::default())
            .unwrap();
    assert_eq!(
        core::str::from_utf8(&url_out).unwrap(),
        "[link](<a b\\\\c\\<d\\>>)\n"
    );

    // 19. Depth-capped single tilde emits `~` not `~~`.
    let cap_opts = MarkdownOptions {
        max_depth: 0,
        ..MarkdownOptions::flat()
    };
    assert_eq!(render_html_with_opts(b"~a~", &cap_opts), "<p>~a~</p>");
    assert_eq!(render_html_with_opts(b"~~a~~", &cap_opts), "<p>~~a~~</p>");

    // FootnoteDef inside ListItem marks list item as having seen content.
    let (t20, f20) = parse_markdown_with_options(
        b"- a\n\n  [^fn]: note\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(list_is_loose(&t20, f20.as_ref()), vec![true]);

    // Deeply nested images materialize alt text once in O(N) CPU and RAM.
    let nested_img = format!("{}{}", "![aaaaaaaaaa".repeat(10_000), "](u)".repeat(10_000));
    let (nested_tape, _) = parse_markdown_with_options(
        nested_img.as_bytes(),
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    let nested_alt = nested_tape
        .nodes()
        .iter()
        .enumerate()
        .find_map(|(i, n)| {
            if n.kind() == Some(NodeKind::Attr)
                && i > 0
                && nested_tape.raw_bytes(nested_tape.nodes()[i - 1]) == Some(b"alt")
            {
                nested_tape.raw_bytes(*n)
            } else {
                None
            }
        })
        .expect("outer image alt attr");
    assert_eq!(nested_alt.len(), 100_000);
    assert_eq!(
        render_html(b"![foo ![bar *baz*](u2) [link](u3) **raw](u1)"),
        "<p><img src=\"u1\" alt=\"foo bar baz link **raw\"></img></p>"
    );

    // GFM scheme autolink never overlaps an earlier email autolink mark.
    assert_eq!(
        render_html(b"a@b._https://example.com"),
        "<p><a href=\"mailto:a@b._https\">a@b._https</a>://example.com</p>"
    );

    // Popping nested list inside outer list preserves pending blank lines from inner items.
    let (t_pop, f_pop) = parse_markdown_with_options(
        b"- a\n  - > b\n\n- c\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(list_is_loose(&t_pop, f_pop.as_ref()), vec![true, false]);

    // Blank lines terminating Type 6/7 HTML blocks and indented code inside lists mark list loose.
    for loose_case in [
        b"- <div>\n  a\n\n- b\n".as_slice(),
        b"- <div>\n  a\n\n  b\n".as_slice(),
        b"-     a\n\n- b\n".as_slice(),
        b"-     a\n\n  b\n".as_slice(),
    ] {
        let (tl, fl) =
            parse_markdown_with_options(loose_case, &MarkdownOptions::default(), &NeverCancel)
                .unwrap();
        assert_eq!(
            list_is_loose(&tl, fl.as_ref()),
            vec![true],
            "expected loose list for {:?}",
            core::str::from_utf8(loose_case)
        );
    }
    // Internal blank line inside an indented code block keeps the enclosing list tight.
    let (t_ic_tight, f_ic_tight) = parse_markdown_with_options(
        b"-     a\n\n      b\n- c\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(list_is_loose(&t_ic_tight, f_ic_tight.as_ref()), vec![false]);

    // GFM email autolinks absorb flanking `_` in local part, preserve outer `_..._`, reject trailing `_`.
    assert_eq!(
        render_html(b"foo._bar@example.com"),
        "<p><a href=\"mailto:foo._bar@example.com\">foo._bar@example.com</a></p>"
    );
    assert_eq!(
        render_html(b"mailto:foo._bar@example.com"),
        "<p><a href=\"mailto:foo._bar@example.com\">mailto:foo._bar@example.com</a></p>"
    );
    assert_eq!(
        render_html(b"foo_bar_@example.com"),
        "<p><a href=\"mailto:foo_bar_@example.com\">foo_bar_@example.com</a></p>"
    );
    assert_eq!(
        render_html(b"_foo@bar.com_"),
        "<p><em><a href=\"mailto:foo@bar.com\">foo@bar.com</a></em></p>"
    );
    assert_eq!(render_html(b"a.b-c_d@a.b_"), "<p>a.b-c_d@a.b_</p>");

    // CommonMark §6.5 shortcut ref fallback for whitespace-only or >999-scalar second bracket.
    assert_eq!(
        render_html(b"[foo]: /url\n\n[foo][   ]"),
        "<p><a href=\"/url\">foo</a>[   ]</p>"
    );
    let long_esc_lbl = format!("[foo]: /url\n\n[foo][{}]", "\\a".repeat(500));
    let long_esc_html = render_html(long_esc_lbl.as_bytes());
    assert!(
        long_esc_html.starts_with("<p><a href=\"/url\">foo</a>["),
        "expected shortcut ref fallback, got {long_esc_html}"
    );

    // Lazy continuation allows 4+-space indented lines and Setext-looking underlines.
    assert_eq!(
        render_html(b"> foo\n    bar\n"),
        "<blockquote><p>foo\nbar</p></blockquote>"
    );
    assert_eq!(
        render_html(b"> Foo\n===\n"),
        "<blockquote><p>Foo\n===</p></blockquote>"
    );
    assert_eq!(render_html(b"- Foo\n===\n"), "<ul><li>Foo\n===</li></ul>");
    assert_eq!(
        render_html(b"> Foo\n--\n"),
        "<blockquote><p>Foo\n--</p></blockquote>"
    );
    assert_eq!(
        render_html(b"> Foo\n---\n"),
        "<blockquote><p>Foo</p></blockquote><hr></hr>"
    );

    // Writer angle-brackets URLs containing backslashes or control characters for clean round-trip.
    for url in ["foo\\", "a\\(b)", "https://x.io/a\\*b", "a\x01b"] {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        use crate::model::{DemandSink, NodeRole, hash_name16, node_ns, pack_element_lo};
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(1, 0, node_ns::NONE, hash_name16(b"a")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"a", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"href", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, url.as_bytes(), NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"t", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let got_href = t_rt
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                if n.kind() == Some(NodeKind::Attr)
                    && i > 0
                    && t_rt.raw_bytes(t_rt.nodes()[i - 1]) == Some(b"href")
                {
                    t_rt.raw_bytes(*n)
                        .and_then(|b| core::str::from_utf8(b).ok())
                } else {
                    None
                }
            })
            .unwrap_or("");
        assert_eq!(
            got_href,
            url,
            "URL round-trip failed for {url:?} via {:?}",
            core::str::from_utf8(&md_out)
        );
    }

    // Empty task item followed by `| --- |` must NOT promote to a table.
    let empty_task_html = render_html(b"- [ ]\n  | --- |\n");
    assert!(
        !empty_task_html.contains("<table>"),
        "empty task item promoted to table: {empty_task_html}"
    );

    // Code spans inside headings normalize `\n` -> `' '` and `\0` -> U+FFFD for plain text & slug.
    let h_code = b"`foo\nbar`\n===\n";
    let (th_code, _) =
        parse_markdown_with_options(h_code, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert!(
        th_code
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr) && th_code.raw_bytes(*n) == Some(b"foo-bar")),
        "expected slug `foo-bar` for Setext code-span heading"
    );
    assert!(
        th_code
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr) && th_code.raw_bytes(*n) == Some(b"foo bar")),
        "expected data-title `foo bar` for Setext code-span heading"
    );
    let idx_h_code =
        scan_markdown_bytes(h_code, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_h_code.headings[0].title, "foo bar");
    assert_eq!(idx_h_code.headings[0].slug, "foo-bar");

    let h_nul = b"`foo\0bar`\n===\n";
    let (th_nul, _) =
        parse_markdown_with_options(h_nul, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert!(
        th_nul.nodes().iter().any(|n| {
            n.kind() == Some(NodeKind::Attr)
                && th_nul.raw_bytes(*n) == Some("foo\u{FFFD}bar".as_bytes())
        }),
        "expected NUL replacement U+FFFD in Setext code-span heading data-title"
    );

    // Streaming >64 KiB single-line HTML block inside container detects closing delimiter.
    let mut big_bq_html = Vec::new();
    big_bq_html.extend_from_slice(b"> <!-- ");
    big_bq_html.resize(big_bq_html.len() + 70_000, b'x');
    big_bq_html.extend_from_slice(b" -->\n# After\n");
    let ra_big_bq = ChunkOnlyReadAt(big_bq_html);
    let idx_big_bq =
        scan_markdown_read_at(&ra_big_bq, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_big_bq.headings.len(), 1);
    assert_eq!(idx_big_bq.headings[0].title, "After");

    // Trailing space before soft break coalesces into a single Text node `"foo\nbar"`.
    let (t_soft, _) =
        parse_markdown_with_options(b"foo \nbar\n", &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let soft_texts: Vec<&[u8]> = t_soft
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| t_soft.raw_bytes(*n))
        .collect();
    assert_eq!(soft_texts, vec![b"foo\nbar".as_slice()]);

    // TableSpan::byte_end aligns consistently across header-only and body-row tables.
    let tbl_pair = b"| a |\n| - |\n\n| b |\n| - |\n| 1 |\n\nend\n";
    let idx_tbls =
        scan_markdown_bytes(tbl_pair, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_tbls.tables.len(), 2);
    assert_eq!(
        &tbl_pair[idx_tbls.tables[0].byte_start as usize..idx_tbls.tables[0].byte_end as usize],
        b"| a |\n| - |"
    );
    assert_eq!(
        &tbl_pair[idx_tbls.tables[1].byte_start as usize..idx_tbls.tables[1].byte_end as usize],
        b"| b |\n| - |\n| 1 |"
    );

    // Unclosed HTML tags with quoted attributes still allow valid inner raw HTML tags.
    assert_eq!(render_html(b"<a x=\"<b>\" "), "<p><a x=\"<b>\"</p>");
    let inner_b = parse_inline_tree("<a x=\"<b>\" ", false, None, None);
    assert!(
        inner_b.contains(&TestInline::RawHtml(String::from("<b>"))),
        "expected RawHtml `<b>` in {inner_b:?}"
    );
    let inner_em = parse_inline_tree("<a x=\"<em>hi</em>\" y=", false, None, None);
    assert!(
        inner_em.contains(&TestInline::RawHtml(String::from("<em>")))
            && inner_em.contains(&TestInline::RawHtml(String::from("</em>"))),
        "expected RawHtml `<em>` and `</em>` in {inner_em:?}"
    );
    let inner_dq = parse_inline_tree("<a x='<b c=\"1\">' y=\"unclosed", false, None, None);
    assert!(
        inner_dq.contains(&TestInline::RawHtml(String::from("<b c=\"1\">"))),
        "expected RawHtml `<b c=\"1\">` in {inner_dq:?}"
    );
    let inner_sq = parse_inline_tree("<a x=\"<b c='1'>\" y='unclosed", false, None, None);
    assert!(
        inner_sq.contains(&TestInline::RawHtml(String::from("<b c='1'>"))),
        "expected RawHtml `<b c='1'>` in {inner_sq:?}"
    );
    // Repeated unclosed quotes and unclosed tags remain strictly linear.
    for adv_html in [
        "<a x=\"".repeat(20_000),
        "<a x='".repeat(20_000),
        format!("{} y=\"unclosed", "<a x=' ".repeat(10_000)),
    ] {
        let _ = parse_markdown_with_options(
            adv_html.as_bytes(),
            &MarkdownOptions::flat(),
            &NeverCancel,
        )
        .unwrap();
    }

    // Adversarial `www._` autolink scans remain strictly linear while preserving valid URLs.
    let www_adv1 = "www._".repeat(20_000);
    let _ =
        parse_markdown_with_options(www_adv1.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let www_adv2 = format!("{}a.b@ www.ok.com", "www._".repeat(20_000));
    let www_adv2_html = render_html(www_adv2.as_bytes());
    assert!(
        www_adv2_html.ends_with("<a href=\"http://www.ok.com\">www.ok.com</a></p>"),
        "trailing valid www autolink missed: tail={:?}",
        &www_adv2_html[www_adv2_html.len().saturating_sub(80)..]
    );
    assert_eq!(
        render_html(b"www._http://example.com"),
        "<p>www._<a href=\"http://example.com\">http://example.com</a></p>"
    );
    assert_eq!(
        render_html(b"www._www.a.b.._www.ok.com"),
        "<p>www._www.a.b.._<a href=\"http://www.ok.com\">www.ok.com</a></p>"
    );

    // GFM email autolinks + underscore emphasis balance + dot segment validation.
    assert_eq!(
        render_html(b"__foo_ bar_@example.com"),
        "<p><em><em>foo</em> bar</em>@example.com</p>"
    );
    assert_eq!(
        render_html(b"_foo a@b.com_"),
        "<p><em>foo <a href=\"mailto:a@b.com\">a@b.com</a></em></p>"
    );
    assert_eq!(
        render_html(b"foo._bar@baz.com_"),
        "<p>foo.<em>bar@baz.com</em></p>"
    );
    assert_eq!(render_html(b"a@.b.c"), "<p>a@.b.c</p>");
    assert_eq!(render_html(b"a@b..c"), "<p>a@b..c</p>");
    assert_eq!(
        render_html(b"a@b.c..."),
        "<p><a href=\"mailto:a@b.c\">a@b.c</a>...</p>"
    );

    // Empty list items (`-` / `1.`) do not interrupt lazy blockquote continuation (CM §5.2).
    assert_eq!(
        render_html(b"> foo\n-\n"),
        "<blockquote><p>foo\n-</p></blockquote>"
    );
    assert_eq!(
        render_html(b"> foo\n1.\n"),
        "<blockquote><p>foo\n1.</p></blockquote>"
    );
    assert_eq!(
        render_html(b"> foo\n- bar\n"),
        "<blockquote><p>foo</p></blockquote><ul><li>bar</li></ul>"
    );

    // Streamed >64 KiB line exiting a blockquoted unclosed HTML comment into `<pre>...</pre>`.
    let mut big_exit_bq = Vec::new();
    big_exit_bq.extend_from_slice(b"> <!--\n<pre>");
    big_exit_bq.resize(big_exit_bq.len() + 70_000, b'x');
    big_exit_bq.extend_from_slice(b"</pre>\n# After\n");
    let ra_exit_bq = ChunkOnlyReadAt(big_exit_bq);
    let idx_exit_bq =
        scan_markdown_read_at(&ra_exit_bq, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx_exit_bq.headings.len(), 1);
    assert_eq!(idx_exit_bq.headings[0].title, "After");

    // Ref-def `<dest>` rejects unseparated titles and backslash-escaped newlines.
    assert_eq!(
        render_html(b"[a]: <https://example.com>\"title\"\n\n[a]"),
        "<p>[a]: <a href=\"https://example.com\">https://example.com</a>\"title\"</p><p>[a]</p>"
    );
    assert_eq!(
        render_html(b"[a]: <https://example.com> \"title\"\n\n[a]"),
        "<p><a href=\"https://example.com\" title=\"title\">a</a></p>"
    );
    assert!(super::inline::split_dest_and_title("<dest\\\nnext>").is_none());

    // Empty task item followed by pipe table in loose list emits no empty `<p></p>`.
    let task_tbl_html = render_html(b"- [ ]\n  | a | b |\n  | - | - |\n\n- next\n");
    assert_eq!(
        task_tbl_html,
        "<ul><li data-task=\"unchecked\"><input type=\"checkbox\" disabled=\"\"></input><table><thead><tr><th>a</th><th>b</th></tr></thead></table></li><li><p>next</p></li></ul>"
    );

    // IndexBlockSink::stats.blocks counts both intro paragraph and promoted table.
    let idx_para_tbl = scan_markdown_bytes(
        b"hello\n| a | b |\n| - | - |\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(idx_para_tbl.tables.len(), 1);
    assert_eq!(idx_para_tbl.stats.blocks, 2);
    let idx_only_tbl = scan_markdown_bytes(
        b"| a | b |\n| - | - |\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(idx_only_tbl.tables.len(), 1);
    assert_eq!(idx_only_tbl.stats.blocks, 1);

    // Writer escapes inline Markdown triggers and entity-leading `&` in image `alt` for round-trip.
    for alt in [
        "*bold* `code`",
        "_em_ ~~del~~ [a](b) <b> &amp; &#38; a & b \\x",
    ] {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        use crate::model::{DemandSink, NodeRole, hash_name16, node_ns, pack_element_lo};
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(2, 0, node_ns::NONE, hash_name16(b"img")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"img", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"src", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"pic.png", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"alt", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, alt.as_bytes(), NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let got_alt = t_rt
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                if n.kind() == Some(NodeKind::Attr)
                    && i > 0
                    && t_rt.raw_bytes(t_rt.nodes()[i - 1]) == Some(b"alt")
                {
                    t_rt.raw_bytes(*n)
                        .and_then(|b| core::str::from_utf8(b).ok())
                } else {
                    None
                }
            })
            .unwrap_or("");
        assert_eq!(
            got_alt,
            alt,
            "alt round-trip failed for {alt:?} via {:?}",
            core::str::from_utf8(&md_out)
        );
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn links_view_enforces_cumulative_ref_expand_budget() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt};
    use crate::model::SourceErrorKind;
    use alloc::sync::Arc;

    // Single-slice reference-link expansion bomb.
    let target = "a".repeat(8 * 1024);
    let single_bomb = format!(
        "[a]: https://example.com/{target}\n\n{}\n",
        "[a]".repeat(128)
    );
    let ra_single: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(single_bomb.into_bytes()));
    let err_single = read_markdown_table_batches(
        ra_single,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap_err();
    assert_eq!(err_single.kind, SourceErrorKind::OutOfMemory);

    // Multi-slice reference-link expansion bomb (each section individually under budget, cumulative exceeds).
    let mut multi_bomb = format!("[a]: https://example.com/{target}\n\n");
    for s in 0..30 {
        multi_bomb.push_str(&format!("# S{s}\n\n{}\n\n", "[a]".repeat(6)));
    }
    let ra_multi: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(multi_bomb.into_bytes()));
    let err_multi = read_markdown_table_batches(
        ra_multi,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap_err();
    assert_eq!(err_multi.kind, SourceErrorKind::OutOfMemory);
}

#[test]
fn angle_link_dest_linearity_ref_defs_and_inline_declarations() {
    use crate::model::node_flags;

    // Repeated `[a](<` both with and without a trailing `>` must remain O(N).
    let adv_gt = format!("{}>", "[a](<".repeat(20_000));
    let (adv_tape, _) =
        parse_markdown_with_options(adv_gt.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert!(!adv_tape.nodes().is_empty());
    let adv_no_gt = "[a](<".repeat(20_000);
    let (adv_tape2, _) =
        parse_markdown_with_options(adv_no_gt.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert!(!adv_tape2.nodes().is_empty());

    // Positive angle-bracketed destinations (including after an aborted `<...` on a prior line).
    assert_eq!(
        parse_inline_tree("[a](<foo>)", false, None, None),
        vec![TestInline::Link {
            href: String::from("foo"),
            title: None,
            children: vec![TestInline::Text(String::from("a"))],
            is_autolink: false,
        }]
    );
    assert_eq!(
        parse_inline_tree("[a](<x\n[b](<ok>)", false, None, None),
        vec![
            TestInline::Text(String::from("[a](<x\n")),
            TestInline::Link {
                href: String::from("ok"),
                title: None,
                children: vec![TestInline::Text(String::from("b"))],
                is_autolink: false,
            },
        ]
    );

    // CommonMark 0.31.2 §4.7 empty angle-bracketed reference definitions (`[foo]: <>`).
    let first_href = |md: &[u8]| -> Option<String> {
        let (tape, _) =
            parse_markdown_with_options(md, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        tape.nodes().iter().enumerate().find_map(|(i, n)| {
            if n.kind() == Some(NodeKind::Attr)
                && i > 0
                && tape.raw_bytes(tape.nodes()[i - 1]) == Some(b"href")
            {
                tape.raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
                    .map(String::from)
            } else {
                None
            }
        })
    };
    assert_eq!(first_href(b"[foo]: <>\n\n[foo]\n"), Some(String::new()));
    assert_eq!(first_href(b"[foo]:\n<>\n\n[foo]\n"), Some(String::new()));
    assert_eq!(
        first_href(b"[foo]: <> \"t\"\n\n[foo]\n"),
        Some(String::new())
    );

    // Invalid unbracketed ref-defs (unbalanced parens, depth > 32, ASCII control chars) are rejected.
    assert_eq!(first_href(b"[foo]: (a\n\n[foo]\n"), None);
    assert_eq!(first_href(b"[foo]: a)\n\n[foo]\n"), None);
    assert_eq!(first_href(b"[foo]: \x01\n\n[foo]\n"), None);
    assert_eq!(first_href(b"[foo]: \x7f\n\n[foo]\n"), None);
    assert_eq!(
        first_href(b"[foo]: https://example.com/a(b)\n\n[foo]\n"),
        Some(String::from("https://example.com/a(b)"))
    );
    assert!(super::inline::split_dest_and_title("").is_none());
    assert!(super::inline::split_dest_and_title("   ").is_none());
    assert_eq!(
        super::inline::split_dest_and_title("<>"),
        Some((alloc::borrow::Cow::Borrowed(""), None))
    );
    assert!(super::inline::split_dest_and_title("(a").is_none());
    assert!(super::inline::split_dest_and_title("\x01").is_none());
    let deep_parens = format!("{}a{}", "(".repeat(33), ")".repeat(33));
    assert!(super::inline::split_dest_and_title(&deep_parens).is_none());

    // CommonMark 0.31.2 §6.6 inline HTML declarations without whitespace (`<!DOCTYPE>`, `<!A1>`).
    assert_eq!(
        parse_inline_tree("foo <!DOCTYPE> bar", false, None, None),
        vec![
            TestInline::Text(String::from("foo ")),
            TestInline::RawHtml(String::from("<!DOCTYPE>")),
            TestInline::Text(String::from(" bar")),
        ]
    );
    assert_eq!(
        parse_inline_tree("foo <!A1> bar", false, None, None),
        vec![
            TestInline::Text(String::from("foo ")),
            TestInline::RawHtml(String::from("<!A1>")),
            TestInline::Text(String::from(" bar")),
        ]
    );
    assert_eq!(
        parse_inline_tree("foo <!1> bar", false, None, None),
        vec![TestInline::Text(String::from("foo <!1> bar"))]
    );
    let (decl_tape, _) = parse_markdown_with_options(
        b"foo <!DOCTYPE> <!A1> bar\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    let raw_htmls: Vec<&str> = decl_tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text) && (n.flags() & node_flags::IS_RAW_HTML) != 0)
        .filter_map(|n| {
            decl_tape
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(raw_htmls, vec!["<!DOCTYPE>", "<!A1>"]);

    // Footnote ref emission (`href` + `id` attributes via reused buffer) and header-only pipe table.
    let (fn_tbl_tape, _) = parse_markdown_with_options(
        b"See [^n1].\n\n[^n1]: note\n\n| h1 | h2 |\n| - | - |\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    let mut saw_fn_href = false;
    let mut saw_fn_id = false;
    let mut saw_th = 0usize;
    for (i, n) in fn_tbl_tape.nodes().iter().enumerate() {
        if n.kind() == Some(NodeKind::Attr) && i > 0 {
            let k = fn_tbl_tape.raw_bytes(fn_tbl_tape.nodes()[i - 1]);
            let v = fn_tbl_tape.raw_bytes(*n);
            if k == Some(b"href") && v == Some(b"#fn-n1") {
                saw_fn_href = true;
            }
            if k == Some(b"id") && v == Some(b"fnref-n1") {
                saw_fn_id = true;
            }
        }
        if n.kind() == Some(NodeKind::Element)
            && fn_tbl_tape
                .nodes()
                .get(i + 1)
                .and_then(|k| fn_tbl_tape.raw_bytes(*k))
                == Some(b"th")
        {
            saw_th += 1;
        }
    }
    assert!(saw_fn_href && saw_fn_id);
    assert_eq!(saw_th, 2);
}

#[test]
fn writer_escapes_alt_newlines_title_entities_and_plain_task_brackets() {
    use crate::model::{DemandSink, NodeRole, hash_name16, node_ns, pack_element_lo};

    // Image `alt` with `\n\n`, `"a \nb"`, and `\r\n` round-trips losslessly.
    for alt in ["a\n\nb", "a \nb", "a\r\nb", "line1\n  line2"] {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(2, 0, node_ns::NONE, hash_name16(b"img")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"img", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"src", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"pic.png", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"alt", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, alt.as_bytes(), NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let got_alt = t_rt
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                if n.kind() == Some(NodeKind::Attr)
                    && i > 0
                    && t_rt.raw_bytes(t_rt.nodes()[i - 1]) == Some(b"alt")
                {
                    t_rt.raw_bytes(*n)
                        .and_then(|b| core::str::from_utf8(b).ok())
                } else {
                    None
                }
            })
            .unwrap_or("");
        assert_eq!(
            got_alt,
            alt,
            "alt round-trip failed for {alt:?} via {:?}",
            core::str::from_utf8(&md_out)
        );
    }

    // Link `title` with entity-leading `&` (`"a &amp; b"`, `"&#38;"`) round-trips faithfully.
    for title in ["a &amp; b", "a &#38; \"q\" \\ b", "a & b"] {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(2, 0, node_ns::NONE, hash_name16(b"a")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"a", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"href", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(
            regs,
            b"https://example.com",
            NodeKind::Attr,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"title", NodeKind::String, NodeRole::Key, 0);
        (regs, _) =
            sink.on_scalar_bytes(regs, title.as_bytes(), NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"go", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let got_title = t_rt
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                if n.kind() == Some(NodeKind::Attr)
                    && i > 0
                    && t_rt.raw_bytes(t_rt.nodes()[i - 1]) == Some(b"title")
                {
                    t_rt.raw_bytes(*n)
                        .and_then(|b| core::str::from_utf8(b).ok())
                } else {
                    None
                }
            })
            .unwrap_or("");
        assert_eq!(
            got_title,
            title,
            "title round-trip failed for {title:?} via {:?}",
            core::str::from_utf8(&md_out)
        );
    }

    // Non-task `<li>[ ]</li>` and `<li>[x]</li>` at EOL must not round-trip as GFM task items.
    for item_text in ["[ ]", "[x]", "[X]"] {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"ul")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"ul", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"li")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"li", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(
            regs,
            item_text.as_bytes(),
            NodeKind::Text,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let has_task_or_input = t_rt
            .nodes()
            .iter()
            .any(|n| matches!(t_rt.raw_bytes(*n), Some(b"data-task") | Some(b"input")));
        assert!(
            !has_task_or_input,
            "plain <li>{item_text}</li> turned into task item via {:?}",
            core::str::from_utf8(&md_out)
        );
        let text: String = t_rt
            .nodes()
            .iter()
            .filter(|n| n.kind() == Some(NodeKind::Text))
            .filter_map(|n| {
                t_rt.raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
            })
            .collect();
        assert_eq!(text, item_text);
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn code_view_list_indented_blockquote_fence_and_links_nul_sanitization() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    // 1. Indented code inside list, nested list, fenced code inside list -> blockquote, and bq -> list.
    let read_single_code = |md: &str| -> String {
        let res = read_markdown_table_batches(
            Arc::new(OwnedReadAt::from_vec(md.as_bytes().to_vec())) as Arc<dyn ReadAt>,
            &MarkdownOptions::default(),
            &MarkdownTableOptions {
                view: MarkdownView::Code,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        assert_eq!(res.batches.len(), 1);
        assert_eq!(res.batches[0].len(), 1);
        match res.batches[0].columns[3].slice_row_typed_scalar(0) {
            ScalarValue::Utf8(s) => s,
            other => panic!("expected Utf8 code body, got {other:?}"),
        }
    };

    assert_eq!(
        read_single_code("- item\n\n      fn main() {}\n"),
        "fn main() {}\n"
    );
    assert_eq!(
        read_single_code("- outer\n  - inner\n\n        code\n"),
        "code\n"
    );
    assert_eq!(
        read_single_code("- > ```\n  >   indented_line\n  > ```\n"),
        "  indented_line\n"
    );
    assert_eq!(
        read_single_code("> - item\n>\n>       bq_list_code\n"),
        "bq_list_code\n"
    );

    // 2. `MarkdownView::Links` sanitizes NUL bytes in href/src and title to U+FFFD.
    let nul_links = b"[link](<https://ex.com/a\0b> \"t\0u\")\n\n![img](<pic\0.png> \"i\0t\")\n";
    let res_links = read_markdown_table_batches(
        Arc::new(OwnedReadAt::from_vec(nul_links.to_vec())) as Arc<dyn ReadAt>,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(res_links.batches.len(), 1);
    assert_eq!(res_links.batches[0].len(), 2);
    assert_eq!(
        res_links.batches[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("https://ex.com/a\u{FFFD}b"))
    );
    assert_eq!(
        res_links.batches[0].columns[4].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("t\u{FFFD}u"))
    );
    assert_eq!(
        res_links.batches[0].columns[3].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("pic\u{FFFD}.png"))
    );
    assert_eq!(
        res_links.batches[0].columns[4].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("i\u{FFFD}t"))
    );

    // 3. General container prefix stripping, line-1 indented code, footnote code, and NUL bytes.
    let parse_single_code = |md: &str| -> String {
        let (tape, _) =
            parse_markdown_with_options(md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let nodes = tape.nodes();
        for (i, n) in nodes.iter().enumerate() {
            if n.kind() == Some(NodeKind::Element)
                && nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)) == Some(b"code")
            {
                let end = i + n.n().max(1) as usize;
                let mut out = String::new();
                for cn in &nodes[i + 2..end.min(nodes.len())] {
                    if cn.kind() == Some(NodeKind::Text)
                        && let Some(raw) = tape.raw_bytes(*cn)
                    {
                        out.push_str(core::str::from_utf8(raw).unwrap());
                    }
                }
                return out;
            }
        }
        panic!("no <code> element parsed for {md:?}");
    };

    for (md, expected) in [
        ("- - > ```\n    > code\n    > ```\n", "code\n"),
        ("100. > ```\n     > code\n     > ```\n", "code\n"),
        (
            "-     fn main() {}\n      let x = 1;\n",
            "fn main() {}\nlet x = 1;\n",
        ),
        (
            "> -     fn main() {}\n>       let x = 1;\n",
            "fn main() {}\nlet x = 1;\n",
        ),
        (
            "[^1]:\n\n    ```rs\n    fn main() {}\n    ```\n",
            "fn main() {}\n",
        ),
        ("[^1]:\n\n        fn main() {}\n", "fn main() {}\n"),
        (
            "- > ```\n  >   indented_line\n  > ```\n",
            "  indented_line\n",
        ),
        (
            "-     > literal_gt\n      > second\n",
            "> literal_gt\n> second\n",
        ),
        (
            "-\t\tfn main() {}\n      let x = 1;\n",
            "  fn main() {}\nlet x = 1;\n",
        ),
        (">\t\tfoo\n", "  foo\n"),
        ("-\t\tfoo\n", "  foo\n"),
        ("-     a\n\t\tb\n", "a\n  b\n"),
        (">\t\tfoo\n>\t\tbar\n", "  foo\n  bar\n"),
        ("> >\t\tfoo\n> >\t\tbar\n", "foo\nbar\n"),
        ("    hello", "hello\n"),
        ("```rs\nlet x = 1;", "let x = 1;\n"),
        ("```\n```\n", ""),
        ("   -\t  foo\n         bar\n", " foo\nbar\n"),
        (
            "    top_indented()\n    second()\n",
            "top_indented()\nsecond()\n",
        ),
        ("```\na\0b\n```\n", "a\u{FFFD}b\n"),
    ] {
        let got_view = read_single_code(md);
        let got_dom = parse_single_code(md);
        assert_eq!(got_view, expected, "MarkdownView::Code mismatch for {md:?}");
        assert_eq!(
            got_view, got_dom,
            "MarkdownView::Code diverged from parse_markdown for {md:?}"
        );
    }

    // `"-\n   \tfoo\n"` is a paragraph (`<p>foo</p>`), producing 0 code blocks in `MarkdownView::Code`.
    let no_code = read_markdown_table_batches(
        Arc::new(OwnedReadAt::from_vec(b"-\n   \tfoo\n".to_vec())) as Arc<dyn ReadAt>,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Code,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert!(no_code.batches.is_empty());

    // Top-level fenced & indented code blocks store zero prefix-op bytes.
    let top_idx = super::scan::scan_markdown_bytes(
        b"```rs\nlet a = 1;\n```\n\n    let b = 2;\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(top_idx.code_blocks.len(), 2);
    assert!(top_idx.code_prefix_ops.is_empty());
}

#[test]
fn task_refdef_writer_entities_nbsp_short_comments_and_fm_cap() {
    use crate::model::{DemandSink, NodeRole, hash_name16, node_flags, node_ns, pack_element_lo};

    // 1. Aborted angle destination does not suppress subsequent inline link `[b](ok)`.
    assert_eq!(
        parse_inline_tree("[a](<x) [b](ok)", false, None, None),
        vec![
            TestInline::Text(String::from("[a](<x) ")),
            TestInline::Link {
                href: String::from("ok"),
                title: None,
                children: vec![TestInline::Text(String::from("b"))],
                is_autolink: false,
            },
        ]
    );

    // 2. GFM task checkbox prefix prevents `[foo]: url` on line 1 from registering a ref-def.
    let (task_tape, _) = parse_markdown_with_options(
        b"- [ ] [foo]: https://example.com\n\n[foo]\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    // Inside `<li>`, `https://example.com` is only a GFM autolink while `[foo]: ` stays literal
    // text; the following `<p>` must NOT resolve `[foo]` as a reference link.
    let task_tags = find_elem_tags(&task_tape);
    assert_eq!(task_tags, vec!["ul", "li", "input", "a", "p"]);
    let task_texts: Vec<&str> = task_tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            task_tape
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(task_texts, vec!["[foo]: ", "https://example.com", "[foo]"]);

    // 3. Writer round-trips entity-like text, entity-like URLs, >32-paren URLs, and multiline titles.
    let roundtrip_text = |text: &str| -> (String, String) {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, text.as_bytes(), NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let md_str = String::from_utf8(md_out.clone()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let got: String = t_rt
            .nodes()
            .iter()
            .filter(|n| n.kind() == Some(NodeKind::Text))
            .filter_map(|n| {
                t_rt.raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
            })
            .collect();
        (md_str, got)
    };
    let (amp_md, amp_rt) = roundtrip_text("&amp;");
    assert_eq!(amp_md, "\\&amp;\n");
    assert_eq!(amp_rt, "&amp;");
    let (plain_amp_md, plain_amp_rt) = roundtrip_text("a & b");
    assert_eq!(plain_amp_md, "a & b\n");
    assert_eq!(plain_amp_rt, "a & b");

    let roundtrip_link = |href: &str, title: Option<&str>| -> (String, String, Option<String>) {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        let attr_cnt = if title.is_some() { 2 } else { 1 };
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(attr_cnt, 0, node_ns::NONE, hash_name16(b"a")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"a", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"href", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, href.as_bytes(), NodeKind::Attr, NodeRole::Value, 0);
        if let Some(t) = title {
            (regs, _) = sink.on_scalar_bytes(regs, b"title", NodeKind::String, NodeRole::Key, 0);
            (regs, _) =
                sink.on_scalar_bytes(regs, t.as_bytes(), NodeKind::Attr, NodeRole::Value, 0);
        }
        (regs, _) = sink.on_scalar_bytes(regs, b"go", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let md_str = String::from_utf8(md_out.clone()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let mut got_href = String::new();
        let mut got_title = None;
        for (i, n) in t_rt.nodes().iter().enumerate() {
            if n.kind() == Some(NodeKind::Attr) && i > 0 {
                let k = t_rt.raw_bytes(t_rt.nodes()[i - 1]);
                let v = t_rt
                    .raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
                    .unwrap_or("");
                if k == Some(b"href") {
                    got_href = String::from(v);
                } else if k == Some(b"title") {
                    got_title = Some(String::from(v));
                }
            }
        }
        (md_str, got_href, got_title)
    };

    let (u1_md, u1_href, _) = roundtrip_link("https://example.com/?a=1&amp;b=2", None);
    assert_eq!(u1_href, "https://example.com/?a=1&amp;b=2", "via {u1_md:?}");
    let (u2_md, u2_href, _) = roundtrip_link("https://example.com/a b?x=1&amp;y=2", None);
    assert_eq!(
        u2_href, "https://example.com/a b?x=1&amp;y=2",
        "via {u2_md:?}"
    );
    let deep_url = format!("https://example.com/{}x{}", "(".repeat(33), ")".repeat(33));
    let (u3_md, u3_href, _) = roundtrip_link(&deep_url, None);
    assert!(
        u3_md.contains("<https://"),
        "expected <...> wrap in {u3_md:?}"
    );
    assert_eq!(u3_href, deep_url, "via {u3_md:?}");
    let (t1_md, t1_href, t1_title) = roundtrip_link("https://example.com", Some("a\n\nb"));
    assert_eq!(t1_href, "https://example.com");
    assert_eq!(t1_title.as_deref(), Some("a\n\nb"), "via {t1_md:?}");
    let (t2_md, _, t2_title) = roundtrip_link("https://example.com", Some("a\r\nb"));
    assert_eq!(t2_title.as_deref(), Some("a\r\nb"), "via {t2_md:?}");

    // 4. CommonMark ASCII-only whitespace preserves U+00A0 NBSP in inline links & ref-defs.
    assert_eq!(
        parse_inline_tree("[a](foo\\&\u{00A0})", false, None, None),
        vec![TestInline::Link {
            href: String::from("foo&\u{00A0}"),
            title: None,
            children: vec![TestInline::Text(String::from("a"))],
            is_autolink: false,
        }]
    );
    let (nbsp_tape, _) = parse_markdown_with_options(
        "[foo]: \u{00A0}\n\n[foo]\n".as_bytes(),
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    let nbsp_href = nbsp_tape.nodes().iter().enumerate().find_map(|(i, n)| {
        if n.kind() == Some(NodeKind::Attr)
            && i > 0
            && nbsp_tape.raw_bytes(nbsp_tape.nodes()[i - 1]) == Some(b"href")
        {
            nbsp_tape
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        } else {
            None
        }
    });
    assert_eq!(nbsp_href, Some("\u{00A0}"));

    // 5. CommonMark 0.31.2 short comments `<!-->` and `<!--->` round-trip verbatim (inline & block).
    for (md, expected_raw) in [
        ("foo <!--> bar\n", "<!-->"),
        ("foo <!---> bar\n", "<!--->"),
        ("<!-->\n", "<!-->"),
        ("<!--->\n", "<!--->"),
    ] {
        let (tape, facts) =
            parse_markdown_with_options(md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let raw_nodes: Vec<&str> = tape
            .nodes()
            .iter()
            .filter(|n| {
                n.kind() == Some(NodeKind::Text) && (n.flags() & node_flags::IS_RAW_HTML) != 0
            })
            .filter_map(|n| {
                tape.raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
            })
            .collect();
        assert_eq!(raw_nodes, vec![expected_raw], "input {md:?}");
        assert!(
            !tape
                .nodes()
                .iter()
                .any(|n| n.kind() == Some(NodeKind::Comment)),
            "short comment {md:?} must not emit NodeKind::Comment"
        );
        let md_rt =
            super::write::write_markdown(&tape, facts.as_ref(), &WriteOptions::default()).unwrap();
        assert_eq!(core::str::from_utf8(&md_rt).unwrap(), md);
    }
    // Standard `<!---->` and `<!-- note -->` still emit `NodeKind::Comment`.
    for std_c in [
        b"foo <!----> bar\n".as_slice(),
        b"<!-- note -->\n".as_slice(),
    ] {
        let (t_std, _) =
            parse_markdown_with_options(std_c, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        assert!(
            t_std
                .nodes()
                .iter()
                .any(|n| n.kind() == Some(NodeKind::Comment)),
            "expected NodeKind::Comment for {:?}",
            core::str::from_utf8(std_c)
        );
    }

    // 6. Frontmatter 64 KiB cap matches between `parse_markdown` and `scan_markdown_read_at`.
    let mut fm_doc = String::from("---\nk: ");
    // Make `body_start + body + close` sit right at `body_start + 64 KiB`, past `0 + 64 KiB`.
    let body_prefix_len = "k: ".len();
    let pad_len = super::block::MAX_FRONTMATTER_BYTES - body_prefix_len - "\n---\n".len();
    for _ in 0..pad_len {
        fm_doc.push('a');
    }
    fm_doc.push_str("\n---\n# Body\n");
    let (fm_tape, _) =
        parse_markdown_with_options(fm_doc.as_bytes(), &MarkdownOptions::default(), &NeverCancel)
            .unwrap();
    let has_fm_dom = find_elem_tags(&fm_tape).iter().any(|t| t == "frontmatter");
    let fm_idx_slice = super::scan::scan_markdown_bytes(
        fm_doc.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    struct OwnedChunked(Vec<u8>);
    impl crate::host::ReadAt for OwnedChunked {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }
    let fm_idx_chunked = super::scan::scan_markdown_read_at(
        &OwnedChunked(fm_doc.into_bytes()),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(has_fm_dom);
    assert!(fm_idx_slice.frontmatter.is_some());
    assert!(fm_idx_chunked.frontmatter.is_some());
    assert_eq!(fm_idx_slice.frontmatter, fm_idx_chunked.frontmatter);
}

#[test]
fn virtual_tabs_writer_table_delim_nbsp_fm_ref_budget_and_task_table() {
    use crate::model::{DemandSink, NodeRole, hash_name16, node_ns, pack_element_lo};

    let render_code = |md: &str| -> String {
        let (tape, _) =
            parse_markdown_with_options(md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        let nodes = tape.nodes();
        for (i, n) in nodes.iter().enumerate() {
            if n.kind() == Some(NodeKind::Element)
                && nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)) == Some(b"code")
            {
                let end = i + n.n().max(1) as usize;
                let mut out = String::new();
                for cn in &nodes[i + 2..end.min(nodes.len())] {
                    if cn.kind() == Some(NodeKind::Text)
                        && let Some(raw) = tape.raw_bytes(*cn)
                    {
                        out.push_str(core::str::from_utf8(raw).unwrap());
                    }
                }
                return out;
            }
        }
        panic!("no <code> element parsed for {md:?}");
    };

    // 1. CommonMark 0.31.2 §2.2 Examples 6 & 7, list-item virtual column reset and tab expansion.
    assert_eq!(render_code(">\t\tfoo\n"), "  foo\n");
    assert_eq!(render_code("-\t\tfoo\n"), "  foo\n");
    assert_eq!(render_code("-     a\n\t\tb\n"), "a\n  b\n");
    let (tab_para_tape, _) =
        parse_markdown_with_options(b"-\n   \tfoo\n", &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let tab_para_tags = find_elem_tags(&tab_para_tape);
    assert!(
        !tab_para_tags.iter().any(|t| t == "pre" || t == "code"),
        "expected paragraph, not code block: {tab_para_tags:?}"
    );
    let tab_para_text: String = tab_para_tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tab_para_tape
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(tab_para_text, "foo");

    // 2. Stage-1 writer escapes line-start GFM table delimiter rows inside paragraphs.
    for para_text in [
        "a | b\n| --- | --- |",
        "a | b\n:--- | ---:",
        "a | b\n--- | ---",
    ] {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(
            regs,
            para_text.as_bytes(),
            NodeKind::Text,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let t_in = sink.finish(0).unwrap();
        let md_out = super::write::write_markdown(&t_in, None, &WriteOptions::default()).unwrap();
        let (t_rt, _) =
            parse_markdown_with_options(&md_out, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let tags = find_elem_tags(&t_rt);
        assert_eq!(
            tags,
            vec!["p"],
            "paragraph promoted to table for {para_text:?} via {:?}",
            core::str::from_utf8(&md_out)
        );
        let got: String = t_rt
            .nodes()
            .iter()
            .filter(|n| n.kind() == Some(NodeKind::Text))
            .filter_map(|n| {
                t_rt.raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
            })
            .collect();
        assert_eq!(got, para_text);
    }

    // 3. CommonMark ASCII whitespace: NBSP (`\u{00A0}`) is NOT whitespace in ref labels or fence info.
    let (nbsp_ref_tape, _) = parse_markdown_with_options(
        "[\u{00A0}]: https://example.com\n\n[\u{00A0}]\n".as_bytes(),
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    assert!(
        find_elem_tags(&nbsp_ref_tape).iter().any(|t| t == "a"),
        "NBSP-only ref label should resolve as a link"
    );
    let (nbsp_prefix_tape, _) = parse_markdown_with_options(
        "[\u{00A0}foo]: https://example.com\n\n[foo]\n".as_bytes(),
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    assert!(
        !find_elem_tags(&nbsp_prefix_tape).iter().any(|t| t == "a"),
        "leading NBSP must not trim to match [foo]"
    );
    let nbsp_fence = "```\u{00A0}rust\n```\n";
    let nbsp_idx = super::scan::scan_markdown_bytes(
        nbsp_fence.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(nbsp_idx.code_blocks.len(), 1);
    assert_eq!(nbsp_idx.code_blocks[0].lang, "\u{00A0}rust");
    let (nbsp_fence_tape, _) = parse_markdown_with_options(
        nbsp_fence.as_bytes(),
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    let got_data_lang = nbsp_fence_tape
        .nodes()
        .iter()
        .enumerate()
        .find_map(|(i, n)| {
            if nbsp_fence_tape.raw_bytes(*n) == Some(b"data-lang") {
                nbsp_fence_tape
                    .nodes()
                    .get(i + 1)
                    .and_then(|v| nbsp_fence_tape.raw_bytes(*v))
                    .and_then(|b| core::str::from_utf8(b).ok())
            } else {
                None
            }
        });
    assert_eq!(got_data_lang, Some("\u{00A0}rust"));

    // 4. `probe_frontmatter_read_at` rejects >64 KiB opening delimiter lines (no mid-line split).
    let mut long_open_fm = String::from("---");
    for _ in 0..(super::block::MAX_FRONTMATTER_BYTES + 128) {
        long_open_fm.push(' ');
    }
    long_open_fm.push_str("\nk: v\n---\n# Heading\n");
    struct ChunkedRa(Vec<u8>);
    impl crate::host::ReadAt for ChunkedRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }
    let idx_long_slice = super::scan::scan_markdown_bytes(
        long_open_fm.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    let idx_long_chunked = super::scan::scan_markdown_read_at(
        &ChunkedRa(long_open_fm.as_bytes().to_vec()),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(idx_long_slice.frontmatter.is_none());
    assert!(idx_long_chunked.frontmatter.is_none());
    let (long_fm_tape, _) = parse_markdown_with_options(
        long_open_fm.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(
        !find_elem_tags(&long_fm_tape)
            .iter()
            .any(|t| t == "frontmatter")
    );

    // 5. `parse_markdown` enforces `ref_expand_budget` overflow with `ByteLimitExceeded`.
    let target = "a".repeat(8 * 1024);
    let ref_bomb = format!(
        "[a]: https://example.com/{target}\n\n{}\n",
        "[a]".repeat(128)
    );
    let err = parse_markdown_with_options(
        ref_bomb.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap_err();
    assert_eq!(err, MarkdownError::ByteLimitExceeded);

    // 6. `parse_standalone_title` only treats `\` before ASCII punctuation as an escape.
    assert_eq!(
        super::inline::parse_standalone_title("\"foo\\a\"").as_deref(),
        Some("foo\\a")
    );
    assert_eq!(
        super::inline::parse_standalone_title("\"foo\\\"bar\"").as_deref(),
        Some("foo\"bar")
    );

    // 7. Task checkbox line `- [ ] | a | b |\n  | - | - |\n` does not promote to a table with
    //    a stale checkbox; empty `- [ ]\n  | a | b |\n  | - | - |\n` keeps table child.
    let (task_pipe_tape, _) = parse_markdown_with_options(
        b"- [ ] | a | b |\n  | - | - |\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    let task_pipe_tags = find_elem_tags(&task_pipe_tape);
    assert!(
        !task_pipe_tags.iter().any(|t| t == "table"),
        "task item line must not promote to table: {task_pipe_tags:?}"
    );
    assert_eq!(task_pipe_tags, vec!["ul", "li", "input"]);
    let task_pipe_idx = super::scan::scan_markdown_bytes(
        b"- [ ] | a | b |\n  | - | - |\n",
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(task_pipe_idx.tables.len(), 0);
    assert_eq!(task_pipe_idx.stats.tasks_unchecked, 1);
}

#[cfg(feature = "__columnar")]
#[test]
fn links_view_multiline_links_and_multiline_code_spans() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    let md = "\
[click
here](https://example.com)

`code
[fake](https://x.com)
end`

See [intro](https://intro.example)
| [hdr](https://hdr.example) | b |
| --- | --- |
| [cell](https://cell.example) | 1 |
";
    let res = read_markdown_table_batches(
        Arc::new(OwnedReadAt::from_vec(md.as_bytes().to_vec())) as Arc<dyn ReadAt>,
        &MarkdownOptions::default(),
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(res.batches.len(), 1);
    let b = &res.batches[0];
    assert_eq!(b.len(), 4);
    let hrefs: Vec<String> = (0..b.len())
        .map(|r| match b.columns[3].slice_row_typed_scalar(r) {
            ScalarValue::Utf8(s) => s,
            other => panic!("expected Utf8 href, got {other:?}"),
        })
        .collect();
    assert_eq!(
        hrefs,
        vec![
            "https://example.com",
            "https://intro.example",
            "https://hdr.example",
            "https://cell.example",
        ]
    );
    assert_eq!(
        b.columns[2].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("click\nhere"))
    );
    // Exact physical line numbers: [click\nhere] on line 1, [intro] on line 8, [hdr] on line 9,
    // [cell] on line 11.
    let lines: Vec<i64> = (0..b.len())
        .map(|r| match b.columns[7].slice_row_typed_scalar(r) {
            ScalarValue::Int64(n) => n,
            other => panic!("expected Int64 line, got {other:?}"),
        })
        .collect();
    assert_eq!(lines, vec![1, 8, 9, 11]);
}

#[test]
fn markdown_block_frontmatter_writer_and_casefold() {
    use super::block::MAX_FRONTMATTER_BYTES;
    use super::inline_fast::{InlineEmitSink, InlineScratch};
    use super::scan::{scan_markdown_bytes, scan_markdown_read_at};
    use super::write::write_markdown;
    use crate::host::ReadAt;
    use crate::model::write::WriteOptions;
    use crate::model::{
        DemandSink, NodeKind, NodeRole, TapeSink, hash_name16, node_ns, pack_element_lo,
    };

    fn render_html(md: &[u8]) -> String {
        fn walk(tape: &TreeTape<'_>, idx: usize, out: &mut String) {
            let nodes = tape.nodes();
            let n = nodes[idx];
            match n.kind() {
                Some(NodeKind::Document) => {
                    let mut c = idx + 1;
                    let end = tape.next_sibling(idx);
                    while c < end {
                        walk(tape, c, out);
                        c = tape.next_sibling(c);
                    }
                }
                Some(NodeKind::Element) => {
                    let tag = core::str::from_utf8(tape.raw_bytes(nodes[idx + 1]).unwrap_or(b""))
                        .unwrap_or("");
                    out.push('<');
                    out.push_str(tag);
                    let end = tape.next_sibling(idx);
                    let mut c = idx + 2;
                    while c < end && nodes[c].role() == Some(crate::model::NodeRole::Key) {
                        let k = core::str::from_utf8(tape.raw_bytes(nodes[c]).unwrap_or(b""))
                            .unwrap_or("");
                        c = tape.next_sibling(c);
                        if c < end && nodes[c].kind() == Some(NodeKind::Attr) {
                            let v = core::str::from_utf8(tape.raw_bytes(nodes[c]).unwrap_or(b""))
                                .unwrap_or("");
                            out.push(' ');
                            out.push_str(k);
                            out.push_str("=\"");
                            out.push_str(v);
                            out.push('"');
                            c = tape.next_sibling(c);
                        }
                    }
                    out.push('>');
                    while c < end {
                        walk(tape, c, out);
                        c = tape.next_sibling(c);
                    }
                    out.push_str("</");
                    out.push_str(tag);
                    out.push('>');
                }
                Some(NodeKind::Text) => {
                    if let Some(b) = tape.raw_bytes(n) {
                        out.push_str(core::str::from_utf8(b).unwrap_or(""));
                    }
                }
                _ => {}
            }
        }
        let (tape, _) =
            parse_markdown_with_options(md, &MarkdownOptions::flat(), &NeverCancel).unwrap();
        let mut out = String::new();
        walk(&tape, 0, &mut out);
        out
    }

    struct ChunkOnlyRa(Vec<u8>);
    impl ReadAt for ChunkOnlyRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }

    // 1. `strip_container_prefixes_for_html_probe` preserves virtual `col` for `> \t<!-- ...`.
    let mut bq_tab_html = String::from("> \t<!-- ");
    bq_tab_html.push_str(&"a".repeat(70_000));
    bq_tab_html.push_str(" -->\n# Heading\n");
    let idx_slice = scan_markdown_bytes(
        bq_tab_html.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    let idx_chunk = scan_markdown_read_at(
        &ChunkOnlyRa(bq_tab_html.as_bytes().to_vec()),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(idx_slice.headings.len(), 1);
    assert_eq!(idx_chunk.headings.len(), 1);
    assert_eq!(idx_chunk.headings[0].title, "Heading");
    assert_eq!(idx_slice.headings[0].title, idx_chunk.headings[0].title);

    // 2. GFM table delimiter requires `lead <= 3` on both promotion and lazy continuation.
    assert_eq!(
        render_html(b"| a | b |\n    | --- | --- |\n"),
        "<p>| a | b |\n| --- | --- |</p>"
    );
    assert_eq!(
        render_html(b"| a | b |\n\t| --- | --- |\n"),
        "<p>| a | b |\n| --- | --- |</p>"
    );
    assert_eq!(
        render_html(b"> | a | b |\n    | --- | --- |\n"),
        "<blockquote><p>| a | b |\n| --- | --- |</p></blockquote>"
    );
    assert_eq!(
        render_html(b"| a | b |\n   | --- | --- |\n"),
        "<table><thead><tr><th>a</th><th>b</th></tr></thead></table>"
    );
    for no_tbl in [
        b"| a | b |\n    | --- | --- |\n".as_slice(),
        b"| a | b |\n\t| --- | --- |\n".as_slice(),
        b"> | a | b |\n    | --- | --- |\n".as_slice(),
    ] {
        let idx = scan_markdown_bytes(no_tbl, &MarkdownOptions::default(), &NeverCancel).unwrap();
        assert_eq!(idx.tables.len(), 0);
    }

    // Helper to build a minimal single-element HTML tape for writer round-trip tests.
    type Regs = <TapeSink<'static> as DemandSink>::Regs;
    let build_single_block = |tag: &[u8],
                              build_children: &dyn Fn(&mut TapeSink<'static>, Regs) -> Regs|
     -> crate::model::TreeTape<'static> {
        let mut sink = TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(tag)),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, tag, NodeKind::String, NodeRole::Key, 0);
        regs = build_children(&mut sink, regs);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        sink.finish(0).unwrap()
    };

    // 3. Empty link/image destination with a title emits `<> "title"`; without title stays `()`.
    let t_link_title = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(2, 0, node_ns::NONE, hash_name16(b"a")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"a", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"href", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"title", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"hi", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"link", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        regs
    });
    let md_link_title = write_markdown(&t_link_title, None, &WriteOptions::default()).unwrap();
    assert_eq!(
        core::str::from_utf8(&md_link_title).unwrap(),
        "[link](<> \"hi\")\n"
    );
    assert_eq!(
        render_html(&md_link_title),
        "<p><a href=\"\" title=\"hi\">link</a></p>"
    );

    let t_img_title = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(3, 0, node_ns::NONE, hash_name16(b"img")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"img", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"src", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"alt", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"x", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"title", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"hi", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        regs
    });
    let md_img_title = write_markdown(&t_img_title, None, &WriteOptions::default()).unwrap();
    assert_eq!(
        core::str::from_utf8(&md_img_title).unwrap(),
        "![x](<> \"hi\")\n"
    );
    assert_eq!(
        render_html(&md_img_title),
        "<p><img src=\"\" alt=\"x\" title=\"hi\"></img></p>"
    );

    let t_link_notitle = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(1, 0, node_ns::NONE, hash_name16(b"a")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"a", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"href", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"", NodeKind::Attr, NodeRole::Value, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"link", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        regs
    });
    let md_link_notitle = write_markdown(&t_link_notitle, None, &WriteOptions::default()).unwrap();
    assert_eq!(
        core::str::from_utf8(&md_link_notitle).unwrap(),
        "[link]()\n"
    );

    // 4. Frontmatter 64 KiB closing-delimiter boundary:
    //    (a) EOF-truncated prefix `---extra` where `search_end` lands right after `---`.
    let pad_eof_len = MAX_FRONTMATTER_BYTES - 3 - "k: ".len() - 1;
    let fm_eof_trunc = format!("---\nk: {}\n---extra\n# Heading\n", "a".repeat(pad_eof_len));
    let idx_eof_s = scan_markdown_bytes(
        fm_eof_trunc.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    let idx_eof_c = scan_markdown_read_at(
        &ChunkOnlyRa(fm_eof_trunc.as_bytes().to_vec()),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(idx_eof_s.frontmatter.is_none());
    assert!(idx_eof_c.frontmatter.is_none());
    let (tape_eof, _) = parse_markdown_with_options(
        fm_eof_trunc.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(!find_elem_tags(&tape_eof).iter().any(|t| t == "frontmatter"));

    //    (b) Closing `---\r\n` whose `\r` lands at `search_end - 1` and `\n` at `search_end`.
    let pad_cr_len = MAX_FRONTMATTER_BYTES - 4 - "k: ".len() - 1;
    let fm_cr_split = format!("---\nk: {}\n---\r\n# Heading\n", "a".repeat(pad_cr_len));
    let idx_cr_s = scan_markdown_bytes(
        fm_cr_split.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    let idx_cr_c = scan_markdown_read_at(
        &ChunkOnlyRa(fm_cr_split.as_bytes().to_vec()),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(idx_cr_s.frontmatter.is_none());
    assert!(idx_cr_c.frontmatter.is_none());
    assert_eq!(idx_cr_s.stats.lines, 4);
    assert_eq!(idx_cr_c.stats.lines, 4);
    // Without frontmatter, `k: ...\n---` forms a Setext H2 and `# Heading` sits on line 4 (not 5).
    assert_eq!(idx_cr_s.headings.len(), 2);
    assert_eq!(idx_cr_c.headings.len(), 2);
    assert_eq!(idx_cr_s.headings[1].title, "Heading");
    assert_eq!(idx_cr_s.headings[1].line_start, 4);
    assert_eq!(idx_cr_c.headings[1].line_start, 4);
    let (tape_cr, _) = parse_markdown_with_options(
        fm_cr_split.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(!find_elem_tags(&tape_cr).iter().any(|t| t == "frontmatter"));

    //    (c) Closing `---\r\n` fitting completely at `search_end` IS accepted cleanly.
    let pad_fit_len = MAX_FRONTMATTER_BYTES - 5 - "k: ".len() - 1;
    let fm_fit = format!("---\nk: {}\n---\r\n# Heading\n", "a".repeat(pad_fit_len));
    let idx_fit_s =
        scan_markdown_bytes(fm_fit.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    let idx_fit_c = scan_markdown_read_at(
        &ChunkOnlyRa(fm_fit.as_bytes().to_vec()),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert!(idx_fit_s.frontmatter.is_some());
    assert_eq!(idx_fit_s.frontmatter, idx_fit_c.frontmatter);
    assert_eq!(idx_fit_s.headings.len(), 1);
    assert_eq!(idx_fit_s.headings[0].line_start, 4);
    assert_eq!(idx_fit_c.headings[0].line_start, 4);
    let (tape_fit, _) =
        parse_markdown_with_options(fm_fit.as_bytes(), &MarkdownOptions::default(), &NeverCancel)
            .unwrap();
    assert!(find_elem_tags(&tape_fit).iter().any(|t| t == "frontmatter"));

    // 6. Symmetric 34-byte char-ref window in `unescape_inline_cow` preserves overlong numeric ref.
    let overlong_href = "&#0000000000000000000000000000000065;";
    let t_ent = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(1, 0, node_ns::NONE, hash_name16(b"a")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"a", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"href", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(
            regs,
            overlong_href.as_bytes(),
            NodeKind::Attr,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"x", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        regs
    });
    let md_ent = write_markdown(&t_ent, None, &WriteOptions::default()).unwrap();
    assert_eq!(
        render_html(&md_ent),
        format!("<p><a href=\"{overlong_href}\">x</a></p>")
    );
    assert_eq!(super::inline::unescape_inline_cow("&#65;"), "A");
    assert_eq!(
        super::inline::unescape_inline_cow(overlong_href),
        overlong_href
    );

    // 7. Leading whitespace trimmed after Stage-1 escaping never exposes block/task markers.
    let t_p_hdr = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) =
            sink.on_scalar_bytes(regs, b"    # heading", NodeKind::Text, NodeRole::Value, 0);
        regs
    });
    let md_p_hdr = write_markdown(&t_p_hdr, None, &WriteOptions::default()).unwrap();
    assert_eq!(core::str::from_utf8(&md_p_hdr).unwrap(), "\\# heading\n");
    assert_eq!(render_html(&md_p_hdr), "<p># heading</p>");

    let t_p_ol = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) = sink.on_scalar_bytes(regs, b"    1. item", NodeKind::Text, NodeRole::Value, 0);
        regs
    });
    let md_p_ol = write_markdown(&t_p_ol, None, &WriteOptions::default()).unwrap();
    assert_eq!(core::str::from_utf8(&md_p_ol).unwrap(), "1\\. item\n");
    assert_eq!(render_html(&md_p_ol), "<p>1. item</p>");

    let t_p_hr = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) = sink.on_scalar_bytes(regs, b"    * * *", NodeKind::Text, NodeRole::Value, 0);
        regs
    });
    let md_p_hr = write_markdown(&t_p_hr, None, &WriteOptions::default()).unwrap();
    assert_eq!(core::str::from_utf8(&md_p_hr).unwrap(), "\\* * \\*\n");
    assert_eq!(render_html(&md_p_hr), "<p>* * *</p>");

    let t_p_dash_hr = build_single_block(b"p", &|sink, mut regs| {
        (regs, _) = sink.on_scalar_bytes(regs, b"    ---", NodeKind::Text, NodeRole::Value, 0);
        regs
    });
    let md_p_dash_hr = write_markdown(&t_p_dash_hr, None, &WriteOptions::default()).unwrap();
    assert_eq!(core::str::from_utf8(&md_p_dash_hr).unwrap(), "\\---\n");
    assert_eq!(render_html(&md_p_dash_hr), "<p>---</p>");

    let t_li_task = build_single_block(b"ul", &|sink, mut regs| {
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"li")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"li", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"    [ ] item", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        regs
    });
    let md_li_task = write_markdown(&t_li_task, None, &WriteOptions::default()).unwrap();
    assert_eq!(core::str::from_utf8(&md_li_task).unwrap(), "- \\[ ] item\n");
    assert_eq!(render_html(&md_li_task), "<ul><li>[ ] item</li></ul>");

    let t_bq_callout = build_single_block(b"blockquote", &|sink, mut regs| {
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) = sink.on_scalar_bytes(regs, b"    [!NOTE]", NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        regs
    });
    let md_bq_callout = write_markdown(&t_bq_callout, None, &WriteOptions::default()).unwrap();
    assert_eq!(
        core::str::from_utf8(&md_bq_callout).unwrap(),
        "> \\[!NOTE]\n"
    );
    assert_eq!(
        render_html(&md_bq_callout),
        "<blockquote><p>[!NOTE]</p></blockquote>"
    );

    // 9. Once `ref_expand_exceeded` latches, no further small ref links expand in the same para.
    let mut ref_map = super::inline::RefLinkMap::new();
    ref_map.insert(String::from("big"), ("x".repeat(200), None));
    ref_map.insert(String::from("s"), (String::from("/s"), None));
    struct CountLinks(usize);
    impl<'a> InlineEmitSink<'a> for CountLinks {
        fn on_text(&mut self, _: &'a str) {}
        fn on_text_bytes(&mut self, _: &[u8]) {}
        fn on_raw_html(&mut self, _: &'a str) {}
        fn on_comment(&mut self, _: &'a str) {}
        fn on_hard_break(&mut self) {}
        fn on_code_span(&mut self, _: &'a str, _: bool) {}
        fn on_open_em(&mut self, _: bool) {}
        fn on_close_em(&mut self) {}
        fn on_open_strong(&mut self, _: bool) {}
        fn on_close_strong(&mut self) {}
        fn on_open_del(&mut self, _: bool) {}
        fn on_close_del(&mut self) {}
        fn on_open_link(&mut self, _: &str, _: Option<&str>, _: bool) {
            self.0 += 1;
        }
        fn on_close_link(&mut self) {}
        fn on_image(&mut self, _: &str, _: &str, _: Option<&str>) {}
        fn on_footnote_ref(&mut self, _: &'a str, _: &str) {}
    }
    let mut sc = InlineScratch::new();
    sc.set_ref_expand_budget(100);
    let mut cnt = CountLinks(0);
    sc.parse_and_emit("[big] [s]", Some(&ref_map), None, &mut cnt);
    assert!(sc.ref_expand_exceeded());
    assert_eq!(
        cnt.0, 0,
        "small ref link after exceeded budget must not expand"
    );

    // 11. CommonMark §4.7 Unicode case-folding `ẞ` / `ß` -> `ss` in `normalize_ref_label`.
    assert_eq!(
        render_html("[ẞ]: /u\n\n[SS]\n".as_bytes()),
        "<p><a href=\"/u\">SS</a></p>"
    );
    assert_eq!(
        render_html("[ß]: /u\n\n[ss]\n".as_bytes()),
        "<p><a href=\"/u\">ss</a></p>"
    );
    assert_eq!(
        render_html("[SS]: /u\n\n[ß]\n".as_bytes()),
        "<p><a href=\"/u\">ß</a></p>"
    );
    assert_eq!(
        render_html("[ss]: /u\n\n[ẞ]\n".as_bytes()),
        "<p><a href=\"/u\">ẞ</a></p>"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn links_view_streaming_long_html_comment_and_exact_multiline_lines() {
    use crate::formats::markdown::{
        MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use crate::host::{InlineExecutor, OwnedReadAt, ReadAt};
    use crate::model::columnar::ScalarValue;
    use alloc::sync::Arc;

    struct NonSliceRa(Vec<u8>);
    impl ReadAt for NonSliceRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }

    // 5. Streaming non-slice ReadAt handles >64 KiB single-line HTML comment in both
    //    `RefDefCollectSink` and `LinkLineSink`, matching `OwnedReadAt` (`SliceReadAt`) verbatim.
    let mut doc = String::from("<!-- ");
    doc.push_str(&"x".repeat(70_000));
    doc.push_str(" -->\n\n[r]: https://ref.example\n\n[ok](https://example.com) and [r]\n");
    let extract = |ra: Arc<dyn ReadAt>| -> Vec<(String, String, i64)> {
        let res = read_markdown_table_batches(
            ra,
            &MarkdownOptions::default(),
            &MarkdownTableOptions {
                view: MarkdownView::Links,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let mut rows = Vec::new();
        for b in &res.batches {
            for r in 0..b.len() {
                let text = match b.columns[2].slice_row_typed_scalar(r) {
                    ScalarValue::Utf8(s) => s,
                    other => panic!("expected Utf8 text, got {other:?}"),
                };
                let href = match b.columns[3].slice_row_typed_scalar(r) {
                    ScalarValue::Utf8(s) => s,
                    other => panic!("expected Utf8 href, got {other:?}"),
                };
                let line = match b.columns[7].slice_row_typed_scalar(r) {
                    ScalarValue::Int64(n) => n,
                    other => panic!("expected Int64 line, got {other:?}"),
                };
                rows.push((text, href, line));
            }
        }
        rows
    };

    let slice_rows = extract(Arc::new(OwnedReadAt::from_vec(doc.as_bytes().to_vec())));
    let stream_rows = extract(Arc::new(NonSliceRa(doc.as_bytes().to_vec())));
    assert_eq!(
        stream_rows,
        vec![
            (String::from("ok"), String::from("https://example.com"), 5),
            (String::from("r"), String::from("https://ref.example"), 5),
        ]
    );
    assert_eq!(slice_rows, stream_rows);

    // 8. Exact physical line numbers inside multi-line paragraphs (including multi-line links
    //    and nested images).
    let multi = "\
line 1
line 2 [a](https://a.example)
line 3 [b](https://b.example) and ![img](https://img.example)
[multi
line](https://m.example
\"title\")
line 7 [after](https://after.example)
[outer
![inner](https://in.example)](https://out.example)
";
    let multi_rows = extract(Arc::new(NonSliceRa(multi.as_bytes().to_vec())));
    assert_eq!(
        multi_rows,
        vec![
            (String::from("a"), String::from("https://a.example"), 2),
            (String::from("b"), String::from("https://b.example"), 3),
            (String::from("img"), String::from("https://img.example"), 3),
            (
                String::from("multi\nline"),
                String::from("https://m.example"),
                4
            ),
            (
                String::from("after"),
                String::from("https://after.example"),
                7
            ),
            (
                String::from("outer\ninner"),
                String::from("https://out.example"),
                8
            ),
            (String::from("inner"), String::from("https://in.example"), 9),
        ]
    );
}

#[test]
fn frontmatter_utf8_multibyte_straddling_64k_boundary() {
    use crate::formats::markdown::{scan_markdown_bytes, scan_markdown_read_at};
    use crate::host::ReadAt;

    struct NonSliceRa(Vec<u8>);
    impl ReadAt for NonSliceRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }

    let max_fm = super::block::MAX_FRONTMATTER_BYTES;
    let opts = MarkdownOptions::default();

    // Case 1: `'é'` (0xC3 0xA9) straddles `body_start + MAX_FRONTMATTER_BYTES` on the first body
    // line (`0xC3` at `search_end - 1`, `0xA9` at `search_end`).
    let mut doc1 = String::from("---\nk: ");
    doc1.push_str(&"a".repeat(max_fm - 4));
    doc1.push('\u{00E9}');
    doc1.push_str("\n---\n# Heading\n");
    assert_eq!(doc1.as_bytes()[4 + max_fm - 1], 0xC3);
    assert_eq!(doc1.as_bytes()[4 + max_fm], 0xA9);

    let (tape1, _) = parse_markdown(doc1.as_bytes()).unwrap();
    assert!(!find_elem_tags(&tape1).iter().any(|t| t == "frontmatter"));
    let idx1_slice = scan_markdown_bytes(doc1.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx1_stream =
        scan_markdown_read_at(&NonSliceRa(doc1.as_bytes().to_vec()), &opts, &NeverCancel).unwrap();
    assert!(idx1_slice.frontmatter.is_none());
    assert!(idx1_stream.frontmatter.is_none());
    assert_eq!(idx1_slice.stats, idx1_stream.stats);
    assert_eq!(idx1_slice.headings.len(), 2);
    assert_eq!(idx1_stream.headings.len(), 2);
    assert_eq!(idx1_slice.headings[1], idx1_stream.headings[1]);
    assert_eq!(idx1_slice.headings[1].title, "Heading");

    // Case 2: Multi-line body (all lines well under 64 KiB) where the boundary line has `'é'`
    // straddling `body_start + MAX_FRONTMATTER_BYTES`: exact full-index parity across paths.
    let mut doc2 = String::from("---\n");
    let line_unit = format!("k: {}\n", "x".repeat(1020)); // 1024 bytes per line
    for _ in 0..63 {
        doc2.push_str(&line_unit);
    }
    // 63 * 1024 = 64512 bytes of body so far; add 1023 bytes so `'é'` sits at 65535..65537.
    doc2.push_str("last: ");
    doc2.push_str(&"y".repeat(max_fm - 63 * 1024 - "last: ".len() - 1));
    doc2.push('\u{00E9}');
    doc2.push_str("\n---\n# After\n");
    assert_eq!(doc2.as_bytes()[4 + max_fm - 1], 0xC3);
    assert_eq!(doc2.as_bytes()[4 + max_fm], 0xA9);

    let (tape2, _) = parse_markdown(doc2.as_bytes()).unwrap();
    assert!(!find_elem_tags(&tape2).iter().any(|t| t == "frontmatter"));
    let idx2_slice = scan_markdown_bytes(doc2.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx2_stream =
        scan_markdown_read_at(&NonSliceRa(doc2.as_bytes().to_vec()), &opts, &NeverCancel).unwrap();
    assert!(idx2_slice.frontmatter.is_none());
    assert_eq!(idx2_slice, idx2_stream);
    assert_eq!(idx2_slice.headings.last().unwrap().title, "After");

    // Case 3: Opening line itself exceeds 64 KiB with `'é'` straddling `MAX_FRONTMATTER_BYTES`.
    let mut doc3 = String::from("---");
    doc3.push_str(&"a".repeat(max_fm - 4));
    doc3.push('\u{00E9}');
    doc3.push_str("\n# Top\n");
    assert_eq!(doc3.as_bytes()[max_fm - 1], 0xC3);
    assert_eq!(doc3.as_bytes()[max_fm], 0xA9);

    let (tape3, _) = parse_markdown(doc3.as_bytes()).unwrap();
    assert!(!find_elem_tags(&tape3).iter().any(|t| t == "frontmatter"));
    let idx3_slice = scan_markdown_bytes(doc3.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx3_stream =
        scan_markdown_read_at(&NonSliceRa(doc3.as_bytes().to_vec()), &opts, &NeverCancel).unwrap();
    assert!(idx3_slice.frontmatter.is_none());
    assert_eq!(idx3_slice, idx3_stream);
}

#[test]
fn table_roundtrip_backslashes_before_pipe_idempotent() {
    use crate::model::{DemandSink, NodeRole, hash_name16, node_ns, pack_element_lo};

    let collect_cell_texts = |tape: &TreeTape<'_>| -> Vec<String> {
        let mut out = Vec::new();
        let nodes = tape.nodes();
        let mut i = 0usize;
        while i < nodes.len() {
            if nodes[i].kind() == Some(NodeKind::Element)
                && let Some(tag) = nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t))
                && matches!(tag, b"th" | b"td")
            {
                let end = (i + nodes[i].n().max(1) as usize).min(nodes.len());
                let mut cell = String::new();
                for n in &nodes[i + 2..end] {
                    if n.kind() == Some(NodeKind::Text)
                        && let Some(b) = tape.raw_bytes(*n)
                    {
                        cell.push_str(&String::from_utf8_lossy(b));
                    }
                }
                out.push(cell);
                i = end;
                continue;
            }
            i += 1;
        }
        out
    };

    // 1. Prose and inline-code cells with backslashes before `|` must round-trip with exact
    //    idempotence across 1, 2, and 3 cycles (zero exponential backslash doubling).
    let src = "\
| A | B |
| --- | --- |
| a\\|b | a\\\\\\|b |
| a\\\\\\\\\\|b | a\\\\ |
| `a\\` | `a\\|b` |
| `a\\\\|b` | `a\\\\\\|b` |
";
    let (t0, f0) =
        parse_markdown_with_options(src.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let expected_cells = vec![
        String::from("A"),
        String::from("B"),
        String::from("a|b"),
        String::from("a\\|b"),
        String::from("a\\\\|b"),
        String::from("a\\"),
        String::from("a\\"),
        String::from("a|b"),
        String::from("a\\|b"),
        String::from("a\\\\|b"),
    ];
    assert_eq!(collect_cell_texts(&t0), expected_cells);

    let w1 = String::from_utf8(write_markdown(&t0, f0.as_ref(), &WriteOptions::default()).unwrap())
        .unwrap();
    assert_eq!(w1, src, "first write must match canonical input");

    let mut cur_md = w1.clone();
    for round in 1..=3 {
        let (tr, fr) =
            parse_markdown_with_options(cur_md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        assert_eq!(
            collect_cell_texts(&tr),
            expected_cells,
            "cell text drifted on round-trip {round}: {cur_md:?}"
        );
        let next_md =
            String::from_utf8(write_markdown(&tr, fr.as_ref(), &WriteOptions::default()).unwrap())
                .unwrap();
        assert_eq!(
            next_md, w1,
            "Markdown output grew or drifted on round-trip {round}"
        );
        cur_md = next_md;
    }

    // 2. Synthetic DOM `<td><code>a\|b</code></td>` (odd backslash before `|` inside code span):
    //    never splits the cell, and stabilizes immediately with zero growth on subsequent rounds.
    let mut sink = crate::model::TapeSink::new(b"");
    let mut regs = sink.init_regs();
    (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
    (regs, _) = sink.on_open(
        regs,
        pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"table")),
        NodeKind::Element,
        NodeRole::Value,
    );
    (regs, _) = sink.on_scalar_bytes(regs, b"table", NodeKind::String, NodeRole::Key, 0);
    (regs, _) = sink.on_open(
        regs,
        pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"tr")),
        NodeKind::Element,
        NodeRole::Value,
    );
    (regs, _) = sink.on_scalar_bytes(regs, b"tr", NodeKind::String, NodeRole::Key, 0);
    (regs, _) = sink.on_open(
        regs,
        pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"th")),
        NodeKind::Element,
        NodeRole::Value,
    );
    (regs, _) = sink.on_scalar_bytes(regs, b"th", NodeKind::String, NodeRole::Key, 0);
    (regs, _) = sink.on_scalar_bytes(regs, b"H", NodeKind::Text, NodeRole::Value, 0);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    (regs, _) = sink.on_open(
        regs,
        pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"tr")),
        NodeKind::Element,
        NodeRole::Value,
    );
    (regs, _) = sink.on_scalar_bytes(regs, b"tr", NodeKind::String, NodeRole::Key, 0);
    (regs, _) = sink.on_open(
        regs,
        pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"td")),
        NodeKind::Element,
        NodeRole::Value,
    );
    (regs, _) = sink.on_scalar_bytes(regs, b"td", NodeKind::String, NodeRole::Key, 0);
    (regs, _) = sink.on_open(
        regs,
        pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"code")),
        NodeKind::Element,
        NodeRole::Value,
    );
    (regs, _) = sink.on_scalar_bytes(regs, b"code", NodeKind::String, NodeRole::Key, 0);
    (regs, _) = sink.on_scalar_bytes(regs, b"a\\|b", NodeKind::Text, NodeRole::Value, 0);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
    sink.finish_regs(regs);
    let syn_tape = sink.finish(0).unwrap();

    let syn_w1 =
        String::from_utf8(write_markdown(&syn_tape, None, &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(
        syn_w1.contains("| `a\\\\|b` |"),
        "expected GFM §4.10 `a\\\\|b` encoding inside code span: {syn_w1:?}"
    );
    let mut syn_cur = syn_w1.clone();
    for round in 1..=3 {
        let (syn_tr, syn_fr) =
            parse_markdown_with_options(syn_cur.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        assert_eq!(
            collect_cell_texts(&syn_tr),
            vec!["H", "a\\|b"],
            "synthetic <td><code>a\\|b</code></td> must round-trip 100% losslessly on round {round}: {syn_cur:?}"
        );
        let syn_next = String::from_utf8(
            write_markdown(&syn_tr, syn_fr.as_ref(), &WriteOptions::default()).unwrap(),
        )
        .unwrap();
        assert_eq!(
            syn_next, syn_w1,
            "synthetic code-span table must remain fixed point on round {round}"
        );
        syn_cur = syn_next;
    }

    // 2b. Unclosed backtick before `\|` in a table cell unescapes `\|` -> `|` cleanly.
    let unclosed_bt = "| `a \\| b |\n| --- |\n| `c \\| d |\n";
    let (ub_tape, _) = parse_markdown_with_options(
        unclosed_bt.as_bytes(),
        &MarkdownOptions::flat(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(collect_cell_texts(&ub_tape), vec!["`a | b", "`c | d"]);

    // 3. Raw structured table mode (`escape_html = true`): lossless round-trip for raw `a|b`,
    //    `a\|b`, `a\\|b`, `a\\`, `a\`, and `a\\b`.
    let mut osink = crate::model::TapeSink::new(b"");
    let mut oregs = osink.init_regs();
    (oregs, _) = osink.on_open(oregs, 0, NodeKind::Object, NodeRole::Value);
    let raw_cases = [
        ("k0", "a|b"),
        ("k1", "a\\|b"),
        ("k2", "a\\\\|b"),
        ("k3", "a\\\\"),
        ("k4", "a\\"),
        ("k5", "a\\\\b"),
    ];
    for (k, v) in raw_cases {
        (oregs, _) = osink.on_scalar_bytes(oregs, k.as_bytes(), NodeKind::String, NodeRole::Key, 0);
        (oregs, _) =
            osink.on_scalar_bytes(oregs, v.as_bytes(), NodeKind::String, NodeRole::Value, 0);
    }
    (oregs, _) = osink.on_close(oregs, 0, NodeKind::Object);
    osink.finish_regs(oregs);
    let obj_tape = osink.finish(0).unwrap();
    let obj_md =
        String::from_utf8(write_markdown(&obj_tape, None, &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(
        obj_md.contains("| a\\|b | a\\\\\\|b | a\\\\\\\\\\|b | a\\\\\\\\ | a\\\\ | a\\\\\\b |"),
        "{obj_md:?}"
    );
    let (obj_rt, _) =
        parse_markdown_with_options(obj_md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert_eq!(
        collect_cell_texts(&obj_rt),
        vec![
            "k0", "k1", "k2", "k3", "k4", "k5", "a|b", "a\\|b", "a\\\\|b", "a\\\\", "a\\", "a\\\\b"
        ]
    );
}

#[test]
fn streaming_html_probe_respects_empty_second_line_blocked() {
    use crate::formats::markdown::{scan_markdown_bytes, scan_markdown_read_at};
    use crate::host::ReadAt;

    struct NonSliceRa(Vec<u8>);
    impl ReadAt for NonSliceRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }

    let opts = MarkdownOptions::default();

    // Counterexample: empty list item `-` followed by blank line blocks second-line continuation;
    // the 4-space indented `<!-- ... -->` line (>64 KiB) is top-level IndentedCode, NOT HtmlBlock.
    let mut doc_code = String::from("-\n\n    <!-- ");
    doc_code.push_str(&"x".repeat(70_000));
    doc_code.push_str(" -->\n\n# After\n");

    let idx_s = scan_markdown_bytes(doc_code.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_c = scan_markdown_read_at(
        &NonSliceRa(doc_code.as_bytes().to_vec()),
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(idx_s, idx_c);
    assert_eq!(idx_s.code_blocks.len(), 1);
    assert_eq!(idx_s.code_blocks[0].fence_char, b' ');
    assert_eq!(idx_s.code_blocks[0].line_start, 3);
    assert_eq!(idx_s.code_blocks[0].line_end, 3);
    assert_eq!(idx_s.headings.len(), 1);
    assert_eq!(idx_s.headings[0].title, "After");
    assert_eq!(idx_s.headings[0].line_start, 5);

    let (tape_code, _) =
        parse_markdown_with_options(doc_code.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert_eq!(
        find_elem_tags(&tape_code),
        vec!["ul", "li", "pre", "code", "h1"]
    );

    // Companion check: 2-space `<!-- ... -->` (>64 KiB) after blocked empty list item IS a
    // top-level HtmlBlock Type 2 that closes on `-->`, so `# After` still parses as H1.
    let mut doc_html = String::from("-\n\n  <!-- ");
    doc_html.push_str(&"x".repeat(70_000));
    doc_html.push_str(" -->\n\n# After\n");

    let idx_hs = scan_markdown_bytes(doc_html.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_hc = scan_markdown_read_at(
        &NonSliceRa(doc_html.as_bytes().to_vec()),
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(idx_hs, idx_hc);
    assert!(idx_hs.code_blocks.is_empty());
    assert_eq!(idx_hs.headings.len(), 1);
    assert_eq!(idx_hs.headings[0].title, "After");
    assert_eq!(idx_hs.headings[0].line_start, 5);
}

#[test]
fn table_header_escaped_backtick_before_pipe() {
    use crate::formats::markdown::{scan_markdown_bytes, scan_markdown_read_at};
    use crate::host::ReadAt;

    struct NonSliceRa(Vec<u8>);
    impl ReadAt for NonSliceRa {
        fn len(&self) -> u64 {
            self.0.len() as u64
        }
        fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), crate::host::IoError> {
            let s = offset as usize;
            dst.copy_from_slice(&self.0[s..s + dst.len()]);
            Ok(())
        }
    }

    let opts = MarkdownOptions::default();

    let src1 = "| \\`foo \\| bar |\n| --- |\n";
    let idx1_s = scan_markdown_bytes(src1.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx1_c =
        scan_markdown_read_at(&NonSliceRa(src1.as_bytes().to_vec()), &opts, &NeverCancel).unwrap();
    assert_eq!(idx1_s, idx1_c);
    assert_eq!(idx1_s.tables.len(), 1);
    assert_eq!(idx1_s.tables[0].headers, vec!["\\`foo | bar"]);

    let (tape1, _) =
        parse_markdown_with_options(src1.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert_eq!(
        find_elem_tags(&tape1),
        vec!["table", "thead", "tr", "th"],
        "escaped backtick must not open a <code> span"
    );
    let th_text: String = tape1
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tape1
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(th_text, "`foo | bar");

    // Escaped backtick before a real code span containing `\|` and a trailing escaped pipe.
    let src2 = "| \\`foo `bar \\| baz` \\| qux |\n| --- |\n";
    let idx2 = scan_markdown_bytes(src2.as_bytes(), &opts, &NeverCancel).unwrap();
    assert_eq!(idx2.tables.len(), 1);
    assert_eq!(idx2.tables[0].headers, vec!["\\`foo `bar | baz` | qux"]);
    let (tape2, _) =
        parse_markdown_with_options(src2.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert_eq!(
        find_elem_tags(&tape2),
        vec!["table", "thead", "tr", "th", "code"]
    );
    let texts2: Vec<&str> = tape2
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tape2
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(texts2, vec!["`foo ", "bar | baz", " | qux"]);

    // Escaped backslash before a real backtick code span containing `\|`.
    let src3 = "| \\\\`bar \\| baz` |\n| --- |\n";
    let idx3 = scan_markdown_bytes(src3.as_bytes(), &opts, &NeverCancel).unwrap();
    assert_eq!(idx3.tables[0].headers, vec!["\\\\`bar | baz`"]);
    let (tape3, _) =
        parse_markdown_with_options(src3.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let texts3: Vec<&str> = tape3
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tape3
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(texts3, vec!["\\", "bar | baz"]);
}

#[test]
fn commonmark_2_5_numeric_char_ref_digit_limits_and_writer_symmetry() {
    use crate::model::{DemandSink, NodeRole, hash_name16, node_ns, pack_element_lo};

    let parse_p_text = |md: &str| -> String {
        let (tape, _) =
            parse_markdown_with_options(md.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
                .unwrap();
        tape.nodes()
            .iter()
            .filter(|n| n.kind() == Some(NodeKind::Text))
            .filter_map(|n| {
                tape.raw_bytes(*n)
                    .and_then(|b| core::str::from_utf8(b).ok())
            })
            .collect()
    };

    let roundtrip_p_text = |literal: &str| -> (String, String) {
        let mut sink = crate::model::TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        (regs, _) = sink.on_open(
            regs,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(b"p")),
            NodeKind::Element,
            NodeRole::Value,
        );
        (regs, _) = sink.on_scalar_bytes(regs, b"p", NodeKind::String, NodeRole::Key, 0);
        (regs, _) =
            sink.on_scalar_bytes(regs, literal.as_bytes(), NodeKind::Text, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
        sink.finish_regs(regs);
        let tape = sink.finish(0).unwrap();
        let md = String::from_utf8(write_markdown(&tape, None, &WriteOptions::default()).unwrap())
            .unwrap();
        let parsed = parse_p_text(&md);
        (md, parsed)
    };

    // Overlong numeric refs (>7 decimal digits or >6 hex digits) stay literal everywhere.
    for overlong in [
        "&#99999999;",
        "&#00000001;",
        "&#87654321;",
        "&#x0000001;",
        "&#X0000001;",
    ] {
        assert_eq!(parse_p_text(overlong), overlong, "inline parse: {overlong}");
        assert_eq!(
            super::inline::unescape_inline_cow(overlong),
            overlong,
            "unescape_inline_cow: {overlong}"
        );
        let (written, rt) = roundtrip_p_text(overlong);
        assert_eq!(
            written,
            format!("{overlong}\n"),
            "writer should not needlessly escape invalid numeric ref: {overlong}"
        );
        assert_eq!(rt, overlong, "writer round-trip: {overlong}");
    }

    // Valid-length numeric refs decode per CommonMark 0.31.2 §2.5 (Examples 27-28) and are
    // escaped symmetrically by the writer when appearing as literal text.
    let valid_cases = [
        ("&#35;", "#"),
        ("&#1234;", "\u{04D2}"),
        ("&#992;", "\u{03E0}"),
        ("&#0;", "\u{FFFD}"),
        ("&#1234567;", "\u{FFFD}"),
        ("&#0000065;", "A"),
        ("&#128;", "\u{0080}"),
        ("&#X22;", "\""),
        ("&#XD06;", "\u{0D06}"),
        ("&#xcab;", "\u{0CAB}"),
        ("&#x1F600;", "\u{1F600}"),
        ("&#x000041;", "A"),
        ("&#xD800;", "\u{FFFD}"),
    ];
    for (raw, expected) in valid_cases {
        assert_eq!(parse_p_text(raw), expected, "inline parse: {raw}");
        assert_eq!(
            super::inline::unescape_inline_cow(raw),
            expected,
            "unescape_inline_cow: {raw}"
        );
        let (written, rt) = roundtrip_p_text(raw);
        assert_eq!(
            written,
            format!("\\{raw}\n"),
            "writer must escape valid numeric ref: {raw}"
        );
        assert_eq!(rt, raw, "writer round-trip: {raw}");
    }

    // Named entities still require trailing `;`.
    assert_eq!(
        parse_p_text("&copy; &copy &NotReal;"),
        "\u{00A9} &copy &NotReal;"
    );
    assert_eq!(
        super::inline::unescape_inline_cow("&copy; &copy &NotReal;"),
        "\u{00A9} &copy &NotReal;"
    );
}

#[test]
fn anti_dos_unmatched_backtick_runs_and_angle_runs_linear() {
    use crate::formats::markdown::scan_markdown_bytes;

    // 1. K = 1000 distinct unmatched backtick runs followed by a tail with a trailing link
    //    (triggers both `inline_fast::find_closing_backtick` and `scan::count_line_links_images`).
    let mut bt_doc = String::new();
    for k in 1..=1000usize {
        for _ in 0..k {
            bt_doc.push('`');
        }
        bt_doc.push(' ');
    }
    bt_doc.push_str(&"x".repeat(40_000));
    bt_doc.push_str(" [ok](https://example.com)\n");

    let (tape, _) =
        parse_markdown_with_options(bt_doc.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let idx =
        scan_markdown_bytes(bt_doc.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx.stats.links, 1);
    assert!(
        find_elem_tags(&tape).iter().any(|t| t == "a"),
        "trailing link must still resolve"
    );
    assert!(
        !find_elem_tags(&tape).iter().any(|t| t == "code"),
        "distinct unmatched backtick runs must produce zero <code> spans"
    );
    let rendered: String = tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tape.raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert!(rendered.starts_with("` `` ``` "));
    assert!(rendered.ends_with("ok"));

    // 2. 100,000 consecutive `<` bytes must scan in 1xN linear time without 2050x autolink scans.
    let lt_doc = "<".repeat(100_000);
    let (lt_tape, _) =
        parse_markdown_with_options(lt_doc.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    let lt_text: String = lt_tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            lt_tape
                .raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(lt_text.len(), 100_000);
    assert!(lt_text.bytes().all(|b| b == b'<'));
}

#[test]
fn gfm_table_body_row_indented_four_spaces() {
    use crate::formats::markdown::scan_markdown_bytes;

    let src = "| a | b |\n| --- | --- |\n    | 1 | 2 |\n";
    let (tape, _) =
        parse_markdown_with_options(src.as_bytes(), &MarkdownOptions::flat(), &NeverCancel)
            .unwrap();
    assert_eq!(
        find_elem_tags(&tape),
        vec![
            "table", "thead", "tr", "th", "th", "tbody", "tr", "td", "td"
        ],
        "4-space indented table row must parse inside <tbody>, not as indented code"
    );
    let texts: Vec<&str> = tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tape.raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect();
    assert_eq!(texts, vec!["a", "b", "1", "2"]);

    let idx =
        scan_markdown_bytes(src.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx.tables.len(), 1);
    assert_eq!(idx.tables[0].row_count, 1);
    assert!(idx.code_blocks.is_empty());
}

#[test]
fn markdown_writer_preserves_html_tfoot_rows() {
    use crate::model::{DemandSink, NodeRole, hash_name16, node_ns, pack_element_lo};

    let mut sink = crate::model::TapeSink::new(b"");
    let mut regs = sink.init_regs();
    let open = |s: &mut crate::model::TapeSink<'_>, r, tag: &[u8]| {
        let (r, _) = s.on_open(
            r,
            pack_element_lo(0, 0, node_ns::NONE, hash_name16(tag)),
            NodeKind::Element,
            NodeRole::Value,
        );
        let (r, _) = s.on_scalar_bytes(r, tag, NodeKind::String, NodeRole::Key, 0);
        r
    };
    (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
    regs = open(&mut sink, regs, b"table");
    for (section, cell_tag, c1, c2) in [
        (
            b"thead".as_slice(),
            b"th".as_slice(),
            b"Item".as_slice(),
            b"Qty".as_slice(),
        ),
        (b"tbody", b"td", b"Widget", b"3"),
        (b"tfoot", b"td", b"Total", b"3"),
    ] {
        regs = open(&mut sink, regs, section);
        regs = open(&mut sink, regs, b"tr");
        for txt in [c1, c2] {
            regs = open(&mut sink, regs, cell_tag);
            (regs, _) = sink.on_scalar_bytes(regs, txt, NodeKind::Text, NodeRole::Value, 0);
            (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        }
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
        (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    }
    (regs, _) = sink.on_close(regs, 0, NodeKind::Element);
    (regs, _) = sink.on_close(regs, 0, NodeKind::Document);
    sink.finish_regs(regs);
    let tape = sink.finish(0).unwrap();

    let md =
        String::from_utf8(write_markdown(&tape, None, &WriteOptions::default()).unwrap()).unwrap();
    assert_eq!(
        md,
        "| Item | Qty |\n| --- | --- |\n| Widget | 3 |\n| Total | 3 |\n"
    );
}
