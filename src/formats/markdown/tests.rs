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
    assert_eq!(find_elem_style(&tape, &facts, "h2"), Some(FactStyle::Block));
    // First `<pre>` is a backtick fence (default omitted); `find_elem_style` finds the second
    // `<pre>` which is the `~~~python` fence (`FactStyle::Folded`).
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
        Some(FactStyle::Folded)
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

    // Abrupt closing comment `<!--->` preserves trailing text without swallowing the line.
    let (ab, _) = parse_markdown(b"<!---> after\n").unwrap();
    assert!(
        ab.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Comment))
    );
    assert!(
        ab.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Text) && ab.raw_bytes(*n) == Some(b"after"))
    );

    // GFM table backslash runs (`\\|` splits, `` \`a|b\` `` is not a code span,
    // `` `a\` | `b` `` splits into 2 cells) & code-span pipe roundtrip.
    let tbl = "\
| A | B |
| --- | --- |
| foo\\\\|bar |
| \\`a|b\\` |
| `a\\` | `b` |
| `x\\|y` | ok |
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
