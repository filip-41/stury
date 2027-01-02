//! Cross-layer integration tests for `FormatId::Markdown` (`MARKUP_TREE` + `TreeFacts`).

use crate::common::assert_contains_all;
#[cfg(feature = "cli")]
use crate::common::mocks::TempDir;
use stury::formats::detect::sniff_bytes;
use stury::formats::markdown::{parse_markdown, write_markdown};
use stury::model::format::FormatId;
use stury::model::write::{FactsPolicy, WriteOptions};

#[cfg(feature = "fmt-csv")]
fn csv_to_md_table(csv: &[u8], opts: WriteOptions, sel: Option<Vec<u32>>) -> String {
    use stury::model::write::FormatBatchWriter;
    let (schema, mut batches) = stury::formats::csv::read_csv_batches(
        csv,
        None,
        stury::formats::csv::CsvOptions::default(),
        None,
        Vec::new(),
        &stury::host::InlineExecutor,
        &stury::host::NeverCancel,
    )
    .unwrap();
    if let Some(s) = sel {
        batches[0].sel = Some(s);
    }
    let mut bw = stury::formats::markdown::MarkdownBatchWriter::new(opts).unwrap();
    let names: Vec<&str> = schema.columns.iter().map(|c| c.name.as_str()).collect();
    let types: Vec<_> = schema
        .columns
        .iter()
        .map(|c| c.logical_type.clone())
        .collect();
    let mut out = Vec::new();
    bw.begin(&names, &types, &mut out).unwrap();
    for b in &batches {
        bw.write_batch(b, &mut out).unwrap();
    }
    bw.finish(&mut out).unwrap();
    String::from_utf8(out).unwrap()
}

#[cfg(feature = "query-nav")]
fn nav_count(tape: &stury::model::TreeTape<'_>, plan: &stury::ir::nav::NavPlan) -> usize {
    let idx = stury::engine::nav::TapeIndex::new(tape);
    let r = stury::engine::nav::eval_plan(&idx, plan, &stury::engine::nav::NavOptions::default())
        .unwrap();
    match r.value {
        stury::engine::nav::NavValue::NodeSet(ns) => ns.len(),
        other => panic!("expected NodeSet, got {other:?}"),
    }
}

#[cfg(feature = "query-nav")]
fn render_nav_matches(
    tape: &stury::model::TreeTape<'_>,
    facts: Option<&stury::model::facts::TreeFacts>,
    plan: &stury::ir::nav::NavPlan,
) -> (usize, String) {
    let idx = stury::engine::nav::TapeIndex::new(tape);
    let stury::engine::nav::NavValue::NodeSet(handles) =
        stury::engine::nav::eval_plan(&idx, plan, &stury::engine::nav::NavOptions::default())
            .unwrap()
            .value
    else {
        panic!("expected nodeset");
    };
    let mut out = Vec::new();
    stury::formats::markdown::write_markdown_matches(
        tape,
        &handles,
        facts,
        &stury::formats::markdown::MarkdownWriteOptions::default(),
        &mut out,
    )
    .unwrap();
    (handles.len(), String::from_utf8(out).unwrap())
}

#[test]
fn markdown_to_html_and_html_to_markdown() {
    #[cfg(feature = "fmt-html")]
    {
        let md =
            "# Hello\n\nA [link](https://example.com) and `code`.\n\n```rust\nfn f() {}\n```\n";
        let (tape, facts) = parse_markdown(
            md.as_bytes(),
            &stury::formats::markdown::MarkdownOptions::default(),
            &stury::host::NeverCancel,
        )
        .unwrap();
        let html = (|| -> Result<Vec<u8>, stury::model::write::WriteError> {
            let mut __out = Vec::new();
            let mut __w = stury::formats::html::HtmlWriter::new(WriteOptions::default().clone())?;
            stury::model::write::FormatWriter::write_tree(
                &mut __w,
                &tape,
                facts.as_ref(),
                &mut __out,
            )?;
            stury::model::write::FormatWriter::finish(&mut __w, &mut __out)?;
            Ok(__out)
        })()
        .unwrap();
        let html_s = String::from_utf8(html).unwrap();
        assert_contains_all(
            &html_s,
            &[
                "<section id=\"hello\" data-level=\"1\" data-title=\"Hello\">",
                "<h1 id=\"hello\">Hello</h1>",
                "<a href=\"https://example.com\">link</a>",
                "class=\"language-rust\"",
                "data-lang=\"rust\"",
            ],
        );

        let (flat_tape, flat_facts) = stury::formats::markdown::parse_markdown(
            md.as_bytes(),
            &stury::formats::markdown::MarkdownOptions::flat(),
            &stury::host::NeverCancel,
        )
        .unwrap();
        let flat_html = String::from_utf8(
            (|| -> Result<Vec<u8>, stury::model::write::WriteError> {
                let mut __out = Vec::new();
                let mut __w =
                    stury::formats::html::HtmlWriter::new(WriteOptions::default().clone())?;
                stury::model::write::FormatWriter::write_tree(
                    &mut __w,
                    &flat_tape,
                    flat_facts.as_ref(),
                    &mut __out,
                )?;
                stury::model::write::FormatWriter::finish(&mut __w, &mut __out)?;
                Ok(__out)
            })()
            .unwrap(),
        )
        .unwrap();
        assert!(flat_html.contains("<h1>Hello</h1>"), "{flat_html}");
        assert!(!flat_html.contains("<section"), "{flat_html}");

        let (htape, hfacts) = stury::formats::html::parse_html(b"<html><body><h2>Sub</h2><p>Hi <strong>all</strong>!</p><ul><li>One</li><li>Two</li></ul></body></html>", &stury::formats::html::HtmlParseOptions::default()).map(|__d| (__d.tape, __d.facts))
        .unwrap();
        let md_out = write_markdown(&htape, hfacts.as_ref(), &WriteOptions::default()).unwrap();
        let md_s = String::from_utf8(md_out).unwrap();
        assert_contains_all(&md_s, &["## Sub", "Hi **all**!", "- One\n- Two"]);
    }
}

#[test]
fn structured_json_and_batch_writer_emit_gfm_tables() {
    #[cfg(feature = "fmt-json")]
    {
        let json = br#"[{"name":"a|b","note":"line1\nline2"},{"name":"c","note":"ok"}]"#;
        let tape = stury::formats::json::build(json, stury::formats::json::ParseOptions::default())
            .unwrap();
        let out = write_markdown(&tape, None, &WriteOptions::default()).unwrap();
        let s = String::from_utf8(out).unwrap();
        assert_contains_all(
            &s,
            &[
                "| name | note |",
                "| --- | --- |",
                "| a\\|b | line1<br>line2 |",
                "| c | ok |",
            ],
        );

        // Object root renders as single-row GFM table (no magic key-name heuristics).
        let obj = br#"{"title":"fake","body":"still a table"}"#;
        let otape = stury::formats::json::build(obj, stury::formats::json::ParseOptions::default())
            .unwrap();
        let oout =
            String::from_utf8(write_markdown(&otape, None, &WriteOptions::default()).unwrap())
                .unwrap();
        assert_contains_all(&oout, &["| title | body |", "| fake | still a table |"]);
    }

    #[cfg(feature = "fmt-csv")]
    {
        let s = csv_to_md_table(b"k,v\na|b,1\nc,2\n", WriteOptions::default(), None);
        assert!(
            s.contains("| k | v |\n| --- | --- |\n| a\\|b | 1 |\n| c | 2 |\n"),
            "{s}"
        );
    }
}

#[test]
fn css_xpath_and_sq_queries_work_on_markdown_tape() {
    #[cfg(feature = "query-nav")]
    {
        let md = "\
---
author: ada
---

# Top

## Section Two

Visit [site](https://example.org).

```rust
fn run() {}
```

| Col | Val |
| --- | --- |
| A | 42 |
";
        let (tape, _) = parse_markdown(
            md.as_bytes(),
            &stury::formats::markdown::MarkdownOptions::default(),
            &stury::host::NeverCancel,
        )
        .unwrap();
        for (css_sel, want) in [
            ("h2", 1),
            ("table tbody tr td", 2),
            ("pre > code.language-rust", 1),
            ("a[href]", 1),
        ] {
            let plan = stury::lang::css::compile(css_sel, &Default::default()).unwrap();
            assert_eq!(nav_count(&tape, &plan), want, "css={css_sel}");
        }
        for (xp, want) in [
            ("//h1", 1),
            ("//a/@href", 1),
            ("//frontmatter[@lang='yaml']", 1),
        ] {
            let plan = stury::lang::xpath::compile(xp, &Default::default()).unwrap();
            assert_eq!(nav_count(&tape, &plan), want, "xpath={xp}");
        }

        #[cfg(feature = "query-core")]
        {
            let eng = stury::ops::query::QueryEngine::new();
            let res = eng
                .query_sq_doc(
                    "[input.frontmatter.&lang, text(input.section.h1), input.section.section.p.a.&href]",
                    md.as_bytes(),
                    FormatId::Markdown,
                    &stury::ops::query::SqRunOptions::default(),
                )
                .unwrap();
            assert_eq!(res.values.len(), 1);
            assert_eq!(
                res.values[0],
                stury::model::columnar::ScalarValue::List(vec![
                    stury::model::columnar::ScalarValue::Utf8(String::from("yaml")),
                    stury::model::columnar::ScalarValue::Utf8(String::from("Top")),
                    stury::model::columnar::ScalarValue::Utf8(String::from("https://example.org")),
                ])
            );
        }
    }
}

#[test]
fn facts_policy_strict_passes_markdown_to_markdown_and_rejects_lossy_json() {
    let md = "# Title\n\n*em* and [a](https://example.com) <!-- note -->\n";
    let (tape, facts) = parse_markdown(
        md.as_bytes(),
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    let strict_opts = {
        let mut __o = WriteOptions::default();
        __o.facts_policy = FactsPolicy::Refuse;
        __o
    };
    let mut w = stury::formats::make_tree_writer(FormatId::Markdown, strict_opts.clone()).unwrap();
    let mut out = Vec::new();
    w.write_tree(&tape, facts.as_ref(), &mut out).unwrap();
    w.finish(&mut out).unwrap();

    #[cfg(feature = "fmt-json")]
    {
        let mut jw = stury::formats::make_tree_writer(FormatId::Json, strict_opts).unwrap();
        let mut jout = Vec::new();
        assert!(jw.write_tree(&tape, facts.as_ref(), &mut jout).is_err());
    }
}

#[test]
fn detect_sniff_markdown_and_non_collisions() {
    for md in [
        b"# Title\n\nSee [docs](https://example.com) for details.\n".as_slice(),
        b"---\ntitle: Hi\n---\n\n# Heading\n\nBody text.\n",
        b"---\ntitle: Hi\n---\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n",
        b"| a | b |\n| --- | --- |\n| 1 | 2 |\n",
        b"# Guide\n\n```rust\nfn main() {}\n```\n",
    ] {
        assert_eq!(sniff_bytes(md).format, Some(FormatId::Markdown), "{md:?}");
    }

    assert_eq!(
        sniff_bytes(b"---\nfoo: bar\nbaz: 1\n").format,
        Some(FormatId::Yaml)
    );
    let many_links = format!("{})", "](".repeat(30_000));
    for non_md in [
        b"---\nfoo: bar\nbaz: 1\n".as_slice(),
        b"---\nfoo: bar\n---\n",
        b"+++\nfoo = 1\nbar = \"x\"\n",
        b"#!/bin/bash\n# Install\necho hello\n",
        b"# Setup\nexport FOO=bar\necho $FOO\n",
        b"resource \"a\" \"b\" {\n  name = \"x\"\n}\n",
        b"[section]\nkey = value\n",
        b"app.name=stury\napp.port=8080\n",
        b"level=info msg=\"started\" port=8080\n",
        // Non-collisions: multi-doc YAML, commented TOML/YAML config, code `arr[0](x)`, adversarial `](`.
        b"---\na: 1\n---\n- hello world\n",
        b"---\na: 1\n---\n# doc 2\nb: 2\n",
        b"---\na: 1\n---\nhello\n---\nb: 2\n",
        b"# H1\n## H2\na = 1\n",
        b"# Config\n## Server\nhost: localhost\n",
        b"# Note\narr[0](x)\n",
        b"# Script\nimport os\ndef main():\n    pass\n",
        many_links.as_bytes(),
    ] {
        assert_ne!(
            sniff_bytes(non_md).format,
            Some(FormatId::Markdown),
            "unexpected Markdown sniff for {:?}",
            &non_md[..non_md.len().min(64)]
        );
    }
}

#[test]
fn html_headless_table_ol_u64_max_and_escaping_to_markdown() {
    #[cfg(feature = "fmt-html")]
    {
        let html = br#"<html><body>
<table><tbody><tr><td>a</td><td>b</td></tr><tr><td>1</td><td>2</td></tr></tbody></table>
<ol start="18446744073709551615"><li>max</li><li>clamped</li></ol>
<p><a href="https://example.com/a b" title='say "hi"'>link</a> <img src="x).png" alt="a]b" title='t"1'></p>
<p><a href="https://example.com/a >b">gt</a> <a href="https://example.com/a&#10;b">nl</a></p>
</body></html>"#;
        let (ht, hf) = stury::formats::html::parse_html(
            html,
            &stury::formats::html::HtmlParseOptions::default(),
        )
        .map(|__d| (__d.tape, __d.facts))
        .unwrap();
        let md =
            String::from_utf8(write_markdown(&ht, hf.as_ref(), &WriteOptions::default()).unwrap())
                .unwrap();
        assert_contains_all(
            &md,
            &[
                "| a | b |\n| --- | --- |\n| 1 | 2 |",
                "18446744073709551615. max",
                "18446744073709551615. clamped",
                "<https://example.com/a b>",
                "\"say \\\"hi\\\"\"",
                "![a\\]b](<x).png> \"t\\\"1\")",
                "<https://example.com/a \\>b>",
                "<https://example.com/a%0Ab>",
            ],
        );

        // Roundtrip `<a href="...a >b">` and `<a href="...a%0Ab">` back through `parse_markdown`.
        let (rt, _) = parse_markdown(
            md.as_bytes(),
            &stury::formats::markdown::MarkdownOptions::default(),
            &stury::host::NeverCancel,
        )
        .unwrap();
        assert!(
            rt.nodes()
                .iter()
                .any(|n| n.kind() == Some(stury::model::NodeKind::Attr)
                    && rt.raw_bytes(*n) == Some(b"https://example.com/a >b"))
        );
        assert!(
            rt.nodes()
                .iter()
                .any(|n| n.kind() == Some(stury::model::NodeKind::Attr)
                    && rt.raw_bytes(*n) == Some(b"https://example.com/a%0Ab"))
        );
    }

    #[cfg(feature = "fmt-json")]
    {
        // JSON cell `a\|b` emits `a\\\|b` so it re-parses without collapsing the backslash.
        let json = br#"[{"k":"a\\|b"}]"#;
        let jt = stury::formats::json::build(json, stury::formats::json::ParseOptions::default())
            .unwrap();
        let md = String::from_utf8(write_markdown(&jt, None, &WriteOptions::default()).unwrap())
            .unwrap();
        assert!(
            md.contains("a\\\\\\|b"),
            "expected doubled slash before pipe: {md}"
        );
    }
}

#[test]
fn batch_writer_selection_vector_no_header_and_html_escaping() {
    #[cfg(feature = "fmt-csv")]
    {
        let opts = {
            let mut __o = WriteOptions::default();
            __o.write_header = false;
            __o
        };
        let s = csv_to_md_table(
            b"k,v\n<script>,1\nskip,2\nkeep|me,3\n",
            opts,
            Some(vec![0, 2]),
        );
        assert!(!s.contains("| --- |"), "header should be omitted: {s}");
        assert!(!s.contains("skip"), "selection vector ignored: {s}");
        assert_contains_all(&s, &["&lt;script&gt;", "keep\\|me"]);
    }
}

#[cfg(feature = "cli")]
#[test]
fn cli_markdown_e2e_fmt_inspect_strict_and_from() {
    let dir = TempDir::new("md_e2e");
    let html_s = dir.write_s(
        "doc.html",
        "<html><body><h1>Title</h1><p>Visit <a href=\"https://example.com\">site</a>.</p></body></html>\n",
    );
    let md_s = dir.write_s(
        "doc.md",
        "---\ntitle: Demo\n---\n\n# One\n\n## Two\n\n```rust\nfn main() {}\n```\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n",
    );
    let json_s = dir.write_s(
        "data.json",
        r#"[{"name":"ada","note":"a very long description that should wrap or truncate"}]"#,
    );

    use crate::common::cli::cli_ok_contains;
    for (args, needles) in [
        (
            vec!["fmt", &html_s, "--to", "markdown"],
            vec!["# Title", "[site](https://example.com)"],
        ),
        (
            vec!["fmt", &json_s, "--to", "markdown", "--max-width", "36"],
            vec!["| name", "…"],
        ),
        (
            vec!["fmt", &md_s, "--facts-policy", "strict"],
            vec!["---\ntitle: Demo\n---", "```rust"],
        ),
        (
            vec!["inspect", &md_s],
            vec![
                "\"format\": \"markdown\"",
                "\"frontmatter\": \"yaml\"",
                "\"tables\": 1",
                "\"rust\"",
            ],
        ),
        (
            vec![
                "--from",
                "markdown",
                "--css",
                "pre > code.language-rust",
                &md_s,
            ],
            vec!["fn main() {}"],
        ),
        (vec!["--css", "h2", &md_s], vec!["Two"]),
    ] {
        cli_ok_contains(&args, None, &needles);
    }
}
#[test]
fn hard_break_roundtrip_escapes_links_entities_refs_and_blocks() {
    use stury::model::NodeKind;

    // 1. Two-space `<br>` hard break preserved across parse and roundtrip.
    let hb = "line one  \nline two\n";
    let (ht, hf) = parse_markdown(
        hb.as_bytes(),
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    let has_br = ht.nodes().iter().enumerate().any(|(i, n)| {
        n.kind() == Some(NodeKind::Element)
            && ht.nodes().get(i + 1).and_then(|t| ht.raw_bytes(*t)) == Some(b"br")
    });
    assert!(has_br, "expected <br> element for two-space hard break");
    let rt = String::from_utf8(write_markdown(&ht, hf.as_ref(), &WriteOptions::default()).unwrap())
        .unwrap();
    assert!(
        rt.contains("line one  \nline two"),
        "lost hard break: {rt:?}"
    );

    // 2. Backslash escapes & metacharacter preservation on roundtrip.
    let esc = "\\*not em\\* and \\[not link\\]\n";
    let (et, ef) = parse_markdown(
        esc.as_bytes(),
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    assert!(
        !et.nodes().iter().enumerate().any(|(i, n)| {
            n.kind() == Some(NodeKind::Element)
                && et.nodes().get(i + 1).and_then(|t| et.raw_bytes(*t)) == Some(b"em")
        }),
        "escaped asterisks must not produce <em>"
    );
    let ert =
        String::from_utf8(write_markdown(&et, ef.as_ref(), &WriteOptions::default()).unwrap())
            .unwrap();
    assert!(ert.contains("\\*not em\\*"), "{ert}");

    // 3. `[`, `]`, backtick inside link URLs/titles, parenthesized `(title)`, reject `"t1" "t2"`.
    let links = concat!(
        "[u1](https://example.com/[a]/`b` \"title\")\n\n",
        "[u2](https://example.com/p (paren title))\n\n",
        "[bad](/relative/x \"t1\" \"t2\")\n",
        "[bad2](https://example.com/x \"t1\" \"t2\")\n",
    );
    let (lt, _) = parse_markdown(
        links.as_bytes(),
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    let attrs: Vec<String> = lt
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Attr))
        .filter_map(|n| {
            lt.raw_bytes(*n)
                .map(|b| String::from_utf8_lossy(b).into_owned())
        })
        .collect();
    assert!(
        attrs.iter().any(|a| a == "https://example.com/[a]/`b`"),
        "{attrs:?}"
    );
    assert!(attrs.iter().any(|a| a == "paren title"), "{attrs:?}");
    assert!(
        !attrs.iter().any(|a| a == "/relative/x") && !attrs.iter().any(|a| a == "t1"),
        "multi-quote title must be rejected: {attrs:?}"
    );
    // In `[bad2](https://example.com/x "t1" "t2")`, the inline link is rejected while GFM §6.9
    // extended autolink turns the bare URL into an autolink without `title="t1"`.
    assert!(
        attrs.iter().any(|a| a == "https://example.com/x"),
        "GFM extended autolink should link bare URL after rejected link: {attrs:?}"
    );

    // 4. Reference link definitions, autolinks, WHATWG HTML entities, single-tilde ~del~.
    let rich = concat!(
        "[Full][ref] [ref][] [ref] <https://auto.example> <a@b.example> &copy; &#x41; ~gone~\n\n",
        "[ref]: https://ref.example \"RefTitle\"\n",
    );
    let (rt_tape, _) = parse_markdown(
        rich.as_bytes(),
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    let r_attrs: Vec<String> = rt_tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Attr))
        .filter_map(|n| {
            rt_tape
                .raw_bytes(*n)
                .map(|b| String::from_utf8_lossy(b).into_owned())
        })
        .collect();
    assert_eq!(
        r_attrs
            .iter()
            .filter(|a| *a == "https://ref.example")
            .count(),
        3,
        "{r_attrs:?}"
    );
    assert!(
        r_attrs.iter().any(|a| a == "https://auto.example"),
        "{r_attrs:?}"
    );
    assert!(
        r_attrs.iter().any(|a| a == "mailto:a@b.example"),
        "{r_attrs:?}"
    );
    let r_texts: Vec<String> = rt_tape
        .nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            rt_tape
                .raw_bytes(*n)
                .map(|b| String::from_utf8_lossy(b).into_owned())
        })
        .collect();
    assert!(
        r_texts.iter().any(|t| t.contains('\u{00A9}')),
        "{r_texts:?}"
    );
    assert!(r_texts.iter().any(|t| t.contains('A')), "{r_texts:?}");
    assert!(
        rt_tape.nodes().iter().enumerate().any(|(i, n)| {
            n.kind() == Some(NodeKind::Element)
                && rt_tape
                    .nodes()
                    .get(i + 1)
                    .and_then(|t| rt_tape.raw_bytes(*t))
                    == Some(b"del")
        }),
        "expected <del> for single-tilde ~gone~"
    );

    // 5. Lazy blockquote continuation, tight multi-line list items, non-1. ordered list not
    //    interrupting paragraph, BOM stripping, multi-line TOML frontmatter, 4-space indented
    //    table body row per GFM §4.10, and indented code block after blank line.
    let blocks = concat!(
        "\u{FEFF}+++\n",
        "desc = \"\"\"\nmulti line\n\"\"\"\n",
        "+++\n\n",
        "> lazy line 1\nlazy line 2\n\n",
        "- item line 1\n  item line 2\n\n",
        "para before\n2. not a list\n\n",
        "| H |\n| --- |\n| r1 |\n    | r2 |\n\n    indented()\n",
    );
    let (bt, _) = parse_markdown(
        blocks.as_bytes(),
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    let tags: Vec<String> = bt
        .nodes()
        .iter()
        .enumerate()
        .filter(|(_, n)| n.kind() == Some(NodeKind::Element))
        .filter_map(|(i, _)| {
            bt.nodes()
                .get(i + 1)
                .and_then(|t| bt.raw_bytes(*t))
                .map(|b| String::from_utf8_lossy(b).into_owned())
        })
        .collect();
    assert!(tags.iter().any(|t| t == "frontmatter"), "{tags:?}");
    assert!(tags.iter().any(|t| t == "blockquote"), "{tags:?}");
    assert!(tags.iter().any(|t| t == "pre"), "{tags:?}");
    assert_eq!(
        tags.iter().filter(|t| t.as_str() == "td").count(),
        2,
        "4-space indented row must stay in <tbody> per GFM §4.10: {tags:?}"
    );
    assert!(
        !tags.iter().any(|t| t == "ol"),
        "2. must not interrupt paragraph: {tags:?}"
    );
    // Tight multi-line list item must not wrap its content in `<p>`.
    let li_pos = bt
        .nodes()
        .iter()
        .enumerate()
        .find(|(i, n)| {
            n.kind() == Some(NodeKind::Element)
                && bt.nodes().get(i + 1).and_then(|t| bt.raw_bytes(*t)) == Some(b"li")
        })
        .unwrap()
        .0;
    let li_end = li_pos + bt.nodes()[li_pos].n() as usize;
    assert!(
        !bt.nodes()[li_pos + 2..li_end]
            .iter()
            .enumerate()
            .any(|(off, n)| {
                n.kind() == Some(NodeKind::Element)
                    && bt
                        .nodes()
                        .get(li_pos + 2 + off + 1)
                        .and_then(|t| bt.raw_bytes(*t))
                        == Some(b"p")
            }),
        "tight multi-line list item should not wrap in <p>"
    );

    // 6. Frontmatter with closing delimiter in body must not be silently dropped.
    #[cfg(feature = "fmt-html")]
    {
        let (fm_tape, _) = stury::formats::html::parse_html(
            b"<frontmatter lang=\"yaml\">a: 1\n---\nb: 2</frontmatter>",
            &stury::formats::html::HtmlParseOptions::default(),
        )
        .map(|__d| (__d.tape, __d.facts))
        .unwrap();
        let out =
            String::from_utf8(write_markdown(&fm_tape, None, &WriteOptions::default()).unwrap())
                .unwrap();
        assert!(
            out.contains("frontmatter(yaml)") && out.contains("a: 1"),
            "frontmatter was silently dropped: {out:?}"
        );
    }

    // 7. MarkdownBatchWriter honors `sort_keys: true`.
    #[cfg(feature = "fmt-csv")]
    {
        let opts = {
            let mut __o = WriteOptions::default();
            __o.sort_keys = true;
            __o
        };
        let s = csv_to_md_table(b"z,a\n1,2\n", opts, None);
        assert_eq!(s, "| a | z |\n| --- | --- |\n| 2 | 1 |\n");
    }
}

#[test]
fn multi_root_document_contract_across_all_formats_diff_serde_and_validation() {
    let md = b"---\ntitle: Multi\n---\n\n# First\n\nAlpha <kbd>K</kbd>.\n\n# Second\n\nBeta.\n";

    // 1. DocElemRoots classification.
    let (tape, facts) = parse_markdown(
        md,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    assert_eq!(tape.doc_element_roots(0), stury::model::DocElemRoots::Multi);

    let wo = WriteOptions::default();
    let _ = (&facts, &wo);

    // 2. JSON conversion preserves frontmatter AND both sections.
    let (ex, nc) = (&stury::host::InlineExecutor, &stury::host::NeverCancel);
    #[cfg(feature = "fmt-json")]
    {
        let (json, _) =
            stury::convert(md, FormatId::Markdown, FormatId::Json, None, &wo, ex, nc).unwrap();
        let js = String::from_utf8(json).unwrap();
        assert_contains_all(&js, &["\"frontmatter\"", "\"section\"", "Alpha", "Beta"]);
    }

    // 3. YAML conversion preserves frontmatter AND both sections.
    #[cfg(feature = "fmt-yaml")]
    {
        let (yaml, _) =
            stury::convert(md, FormatId::Markdown, FormatId::Yaml, None, &wo, ex, nc).unwrap();
        let ys = String::from_utf8(yaml).unwrap();
        assert_contains_all(&ys, &["frontmatter:", "section:", "Alpha", "Beta"]);
    }

    // 4. CBOR & MsgPack preserve all top-level elements.
    #[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
    {
        for bin_fmt in [FormatId::Cbor, FormatId::MsgPack] {
            let (bin, _) =
                stury::convert(md, FormatId::Markdown, bin_fmt, None, &wo, ex, nc).unwrap();
            let (back, _) =
                stury::convert(&bin, bin_fmt, FormatId::Json, None, &wo, ex, nc).unwrap();
            let bs = String::from_utf8(back).unwrap();
            assert_contains_all(&bs, &["frontmatter", "Alpha", "Beta"]);
        }
    }

    // 5. XML: Markdown -> XML auto-wraps in `<document>`, while direct XmlWriter default refuses.
    #[cfg(feature = "fmt-xml")]
    {
        let (xml, _) =
            stury::convert(md, FormatId::Markdown, FormatId::Xml, None, &wo, ex, nc).unwrap();
        let xs = String::from_utf8(xml).unwrap();
        assert_contains_all(&xs, &["<document>", "</document>", "<frontmatter", "Beta"]);

        use stury::model::write::FormatWriter;
        let mut xw = stury::formats::xml::XmlWriter::new(WriteOptions::default().into()).unwrap();
        let mut xout = Vec::new();
        assert!(xw.write_tree(&tape, facts.as_ref(), &mut xout).is_err());
    }

    // 6. HTML: strips non-HTML-ns `<frontmatter>` with `FactMask::FRONTMATTER` reported,
    //    passes `IS_RAW_HTML` verbatim, and preserves real HTML5 `<frontmatter>`.
    #[cfg(feature = "fmt-html")]
    {
        let ro = stury::ReadOptions::default();
        let (html, rep) = stury::convert(
            md,
            FormatId::Markdown,
            FormatId::Html,
            Some(&ro),
            &wo,
            ex,
            nc,
        )
        .unwrap();
        let hs = String::from_utf8(html).unwrap();
        assert!(!hs.contains("<frontmatter"), "{hs}");
        assert!(
            hs.contains("<kbd>K</kbd>"),
            "raw HTML escaped in HTML output: {hs}"
        );
        assert!(
            rep.dropped_facts
                .contains(stury::model::facts::FactMask::FRONTMATTER)
        );

        // Strict facts policy refuses MD -> HTML with frontmatter.
        let strict = {
            let mut __o = WriteOptions::default();
            __o.facts_policy = FactsPolicy::Refuse;
            __o
        };
        assert!(
            stury::convert(
                md,
                FormatId::Markdown,
                FormatId::Html,
                Some(&ro),
                &strict,
                ex,
                nc
            )
            .is_err()
        );

        // Real HTML5 `<frontmatter>` (parsed by `parse_html`, has `IS_HTML_NS`) is NOT stripped.
        let (ht, hf) = stury::formats::html::parse_html(
            b"<html><body><frontmatter>keep</frontmatter></body></html>",
            &stury::formats::html::HtmlParseOptions::default(),
        )
        .map(|__d| (__d.tape, __d.facts))
        .unwrap();
        let hout = String::from_utf8(
            (|| -> Result<Vec<u8>, stury::model::write::WriteError> {
                let mut __out = Vec::new();
                let mut __w =
                    stury::formats::html::HtmlWriter::new(WriteOptions::default().clone())?;
                stury::model::write::FormatWriter::write_tree(
                    &mut __w,
                    &ht,
                    hf.as_ref(),
                    &mut __out,
                )?;
                stury::model::write::FormatWriter::finish(&mut __w, &mut __out)?;
                Ok(__out)
            })()
            .unwrap(),
        )
        .unwrap();
        assert!(hout.contains("<frontmatter>keep</frontmatter>"), "{hout}");

        // CommonMark 0.31.2 #713 short comments (`<!-->`, `<!--->`) stay verbatim in HTML output.
        for (src, expect) in [
            (b"foo <!--> bar\n".as_slice(), "<!-->"),
            (b"foo <!---> bar\n".as_slice(), "<!--->"),
            (b"<!-->\n".as_slice(), "<!-->"),
            (b"<!--->\n".as_slice(), "<!--->"),
        ] {
            let (h_short, _) =
                stury::convert(src, FormatId::Markdown, FormatId::Html, None, &wo, ex, nc).unwrap();
            let h_s = String::from_utf8(h_short).unwrap();
            assert!(
                h_s.contains(expect) && !h_s.contains("<!---->"),
                "short comment {:?} mangled in HTML: {h_s:?}",
                std::str::from_utf8(src)
            );
        }
    }

    // 7. Semantic diff detects changes in 2nd section of multi-root Markdown document.
    #[cfg(feature = "query-core")]
    {
        let md_b =
            b"---\ntitle: Multi\n---\n\n# First\n\nAlpha <kbd>K</kbd>.\n\n# Second\n\nGamma.\n";
        let ops = stury::diff_formats(
            md,
            FormatId::Markdown,
            md_b,
            FormatId::Markdown,
            &stury::ops::diff::DiffOptions::default(),
        )
        .unwrap();
        assert!(!ops.is_empty(), "diff must detect change in 2nd section");
    }

    // 8. serde_bridge deserializes multi-root Markdown tape preserving all top-level elements.
    #[cfg(feature = "serde")]
    {
        struct MultiDocSummary {
            has_frontmatter: bool,
            section_count: usize,
        }
        struct MultiDocVisitor;
        impl<'de> serde::de::Visitor<'de> for MultiDocVisitor {
            type Value = MultiDocSummary;
            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a multi-root markdown document map")
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                let mut has_frontmatter = false;
                let mut section_count = 0usize;
                while let Some(k) = map.next_key::<String>()? {
                    if k == "frontmatter" {
                        let _ = map.next_value::<serde::de::IgnoredAny>()?;
                        has_frontmatter = true;
                    } else if k == "section" {
                        let secs: Vec<serde::de::IgnoredAny> = map.next_value()?;
                        section_count = secs.len();
                    } else {
                        let _ = map.next_value::<serde::de::IgnoredAny>()?;
                    }
                }
                Ok(MultiDocSummary {
                    has_frontmatter,
                    section_count,
                })
            }
        }
        impl<'de> serde::Deserialize<'de> for MultiDocSummary {
            fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                d.deserialize_any(MultiDocVisitor)
            }
        }
        let de = stury::serde_bridge::from_tape::<MultiDocSummary>(&tape, 0).unwrap();
        assert!(de.has_frontmatter);
        assert_eq!(de.section_count, 2);
    }

    // 8b. typed_model `tape_node_to_compact_json` walks multi-root Document preserving all sections.
    {
        let compact = stury::model::typed_model::tape_node_to_compact_json(&tape, 0);
        assert_contains_all(
            &compact,
            &["\"frontmatter\"", "\"section\":[", "Alpha", "Beta"],
        );
    }

    // 9. validate_bytes with max_nodes cap strictly enforces NodeLimitExceeded.
    let capped = {
        let mut __o = stury::ReadOptions::default();
        __o.max_nodes = Some(5);
        __o
    };
    assert!(stury::validate(md, FormatId::Markdown, &capped, ex, nc).is_err());

    // 10. Markdown -> CSV via streaming MarkdownTableSource (with parsed JSON frontmatter).
    #[cfg(all(feature = "fmt-csv", feature = "fmt-yaml"))]
    {
        let (csv, _) =
            stury::convert(md, FormatId::Markdown, FormatId::Csv, None, &wo, ex, nc).unwrap();
        let cs = String::from_utf8(csv).unwrap();
        assert_contains_all(
            &cs,
            &[
                "section_idx,level,slug,heading,heading_path",
                "first,First",
                "second,Second",
                "\"title\"",
            ],
        );
    }
}

#[test]
fn raw_html_only_markdown_doc_diff_and_conversions() {
    let md_a = b"<div>a</div>\n";
    let md_b = b"<div>b</div>\n";
    let (tape_a, _) = parse_markdown(
        md_a,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    let (tape_b, _) = parse_markdown(
        md_b,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    assert_eq!(
        tape_a.doc_element_roots(0),
        stury::model::DocElemRoots::Multi
    );
    assert_eq!(
        tape_b.doc_element_roots(0),
        stury::model::DocElemRoots::Multi
    );

    let wo = WriteOptions::default();
    let _ = &wo;
    let (ex, nc) = (&stury::host::InlineExecutor, &stury::host::NeverCancel);

    #[cfg(feature = "fmt-json")]
    {
        let ja = String::from_utf8(
            stury::convert(md_a, FormatId::Markdown, FormatId::Json, None, &wo, ex, nc)
                .unwrap()
                .0,
        )
        .unwrap();
        let jb = String::from_utf8(
            stury::convert(md_b, FormatId::Markdown, FormatId::Json, None, &wo, ex, nc)
                .unwrap()
                .0,
        )
        .unwrap();
        assert_eq!(ja, "\"<div>a</div>\"\n");
        assert_eq!(jb, "\"<div>b</div>\"\n");
        assert_ne!(ja, jb);
    }

    #[cfg(feature = "fmt-yaml")]
    {
        let ya = String::from_utf8(
            stury::convert(md_a, FormatId::Markdown, FormatId::Yaml, None, &wo, ex, nc)
                .unwrap()
                .0,
        )
        .unwrap();
        let yb = String::from_utf8(
            stury::convert(md_b, FormatId::Markdown, FormatId::Yaml, None, &wo, ex, nc)
                .unwrap()
                .0,
        )
        .unwrap();
        assert!(ya.contains("<div>a</div>"), "{ya:?}");
        assert!(yb.contains("<div>b</div>"), "{yb:?}");
        assert_ne!(ya, yb);
    }

    #[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
    {
        for bin_fmt in [FormatId::Cbor, FormatId::MsgPack] {
            let (ba, _) =
                stury::convert(md_a, FormatId::Markdown, bin_fmt, None, &wo, ex, nc).unwrap();
            let (bb, _) =
                stury::convert(md_b, FormatId::Markdown, bin_fmt, None, &wo, ex, nc).unwrap();
            assert_ne!(ba, bb, "{bin_fmt:?}");
            let back = String::from_utf8(
                stury::convert(&ba, bin_fmt, FormatId::Json, None, &wo, ex, nc)
                    .unwrap()
                    .0,
            )
            .unwrap();
            assert_eq!(back, "\"<div>a</div>\"\n", "{bin_fmt:?}");
        }
    }

    #[cfg(feature = "query-core")]
    {
        let ops = stury::diff_formats(
            md_a,
            FormatId::Markdown,
            md_b,
            FormatId::Markdown,
            &stury::ops::diff::DiffOptions::default(),
        )
        .unwrap();
        assert!(
            !ops.is_empty(),
            "raw HTML-only Markdown docs must diff as unequal"
        );
    }

    #[cfg(feature = "__columnar")]
    {
        assert_eq!(
            tape_a.to_scalar(0),
            stury::model::columnar::ScalarValue::Utf8(String::from("<div>a</div>"))
        );
    }

    #[cfg(feature = "serde")]
    {
        let s: String = stury::serde_bridge::from_tape(&tape_a, 0).unwrap();
        assert_eq!(s, "<div>a</div>");
    }

    assert_eq!(
        stury::model::typed_model::tape_node_to_compact_json(&tape_a, 0),
        "\"<div>a</div>\""
    );
}

#[test]
fn outline_tape_preserves_all_roots_of_multiroot_markdown_document() {
    let md = b"---\ntitle: Spec\n---\n\n# First\nPara 1\n\n# Second\nPara 2\n";
    let (tape, _) = parse_markdown(
        md,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    let opts = stury::ops::outline::OutlineOptions::default();
    let report = stury::ops::outline::outline_tape("markdown", &tape, &opts);
    assert_eq!(report.root_type.as_deref(), Some("document"));
    assert!(
        report.entries.iter().any(|e| e.path == ".frontmatter"),
        "{report:?}"
    );
    assert!(
        report.entries.iter().any(|e| e.path == ".section[0]"),
        "{report:?}"
    );
    assert!(
        report.entries.iter().any(|e| e.path == ".section[1]"),
        "{report:?}"
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn enriched_markdown_views_and_nested_set_intervals() {
    use stury::formats::markdown::{
        MarkdownOptions, MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
    };
    use stury::host::{InlineExecutor, NeverCancel, SliceReadAt};
    use stury::model::columnar::ScalarValue;

    let md = b"---\ntitle: Service Spec\ntags: [ops, \"k8s\"]\nowner: alice\n---\n\nIntro prose before headings.\n\n# Guide\nTop section prose with [doc](https://example.com).\n\n- [ ] open task\n- [x] done task\n\n```rust\nfn hello() {}\n```\n\n## Install\nInstall **details**.\n\n```bash\necho hi\n```\n\nSee [home](/).\n";
    let ra = std::sync::Arc::new(SliceReadAt::new(md));
    let md_opts = MarkdownOptions::default();

    let sec = read_markdown_table_batches(
        ra.clone(),
        None,
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Sections,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let col = |name: &str| sec.names.iter().position(|n| n == name).unwrap();
    let b = &sec.batches[0];
    assert_eq!(b.raw_len, 3); // preamble + Guide + Install

    // Check appended columns exist and preserve leading order.
    assert_eq!(
        &sec.names[..13],
        &[
            "section_idx",
            "level",
            "slug",
            "heading",
            "heading_path",
            "body",
            "frontmatter",
            "byte_start",
            "byte_end",
            "line_start",
            "line_end",
            "code_blocks",
            "tables",
        ]
    );
    for name in [
        "parent_slug",
        "pre",
        "post",
        "plain_text",
        "doc_title",
        "tags",
        "fm_format",
        "fm_keys",
        "task_open",
        "task_done",
        "link_count",
        "content_hash",
    ] {
        assert!(sec.names.iter().any(|n| n == name), "missing column {name}");
    }

    assert_eq!(
        b.columns[col("parent_slug")].slice_row_typed_scalar(1),
        ScalarValue::Null
    );
    assert_eq!(
        b.columns[col("parent_slug")].slice_row_typed_scalar(2),
        ScalarValue::Utf8(String::from("guide"))
    );
    assert_eq!(
        b.columns[col("doc_title")].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("Service Spec"))
    );
    assert_eq!(
        b.columns[col("fm_format")].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("yaml"))
    );
    assert_eq!(
        b.columns[col("tags")].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("[\"ops\",\"k8s\"]"))
    );
    assert_eq!(
        b.columns[col("fm_keys")].slice_row_typed_scalar(1),
        ScalarValue::Utf8(String::from("[\"owner\",\"tags\",\"title\"]"))
    );
    assert_eq!(
        b.columns[col("task_open")].slice_row_typed_scalar(1),
        ScalarValue::Int32(1)
    );
    assert_eq!(
        b.columns[col("task_done")].slice_row_typed_scalar(1),
        ScalarValue::Int32(1)
    );
    assert_eq!(
        b.columns[col("link_count")].slice_row_typed_scalar(1),
        ScalarValue::Int32(1)
    );
    assert_eq!(
        b.columns[col("link_count")].slice_row_typed_scalar(2),
        ScalarValue::Int32(1)
    );
    let ScalarValue::Utf8(plain_install) = b.columns[col("plain_text")].slice_row_typed_scalar(2)
    else {
        panic!("expected plain_text string");
    };
    assert!(
        plain_install.contains("Install details."),
        "{plain_install}"
    );
    let ScalarValue::Utf8(sec_hash) = b.columns[col("content_hash")].slice_row_typed_scalar(1)
    else {
        panic!("expected content_hash string");
    };
    assert_eq!(sec_hash.len(), 64);
    assert!(sec_hash.bytes().all(|c| c.is_ascii_hexdigit()));

    let int_i32 = |cv: &stury::model::columnar::ColumnVector<'_>, r: usize| match cv
        .slice_row_typed_scalar(r)
    {
        ScalarValue::Int32(v) => v,
        other => panic!("expected Int32, got {other:?}"),
    };
    let (g_pre, g_post) = (
        int_i32(&b.columns[col("pre")], 1),
        int_i32(&b.columns[col("post")], 1),
    );
    let (i_pre, i_post) = (
        int_i32(&b.columns[col("pre")], 2),
        int_i32(&b.columns[col("post")], 2),
    );
    assert!(
        g_pre < i_pre && i_post < g_post,
        "Install must nest under Guide"
    );

    // Code view carries `(pre, post)` and 64-hex `content_hash`.
    let code = read_markdown_table_batches(
        ra.clone(),
        None,
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Code,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let cc = |name: &str| code.names.iter().position(|n| n == name).unwrap();
    let cb = &code.batches[0];
    assert_eq!(cb.raw_len, 2);
    let c0_pre = int_i32(&cb.columns[cc("pre")], 0);
    let c0_post = int_i32(&cb.columns[cc("post")], 0);
    let c1_pre = int_i32(&cb.columns[cc("pre")], 1);
    let c1_post = int_i32(&cb.columns[cc("post")], 1);
    assert!(g_pre < c0_pre && c0_post < g_post);
    assert!(!(i_pre < c0_pre && c0_post < i_post));
    assert!(g_pre < c1_pre && c1_post < g_post);
    assert!(i_pre < c1_pre && c1_post < i_post);
    let ScalarValue::Utf8(chash) = cb.columns[cc("content_hash")].slice_row_typed_scalar(0) else {
        panic!("expected code content_hash");
    };
    assert_eq!(chash.len(), 64);

    // Links view carries `(pre, post)`.
    let links = read_markdown_table_batches(
        ra,
        None,
        &md_opts,
        &MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap();
    let lc = |name: &str| links.names.iter().position(|n| n == name).unwrap();
    let lb = &links.batches[0];
    assert_eq!(lb.raw_len, 2);
    let l1_pre = int_i32(&lb.columns[lc("pre")], 1);
    let l1_post = int_i32(&lb.columns[lc("post")], 1);
    assert!(g_pre < l1_pre && l1_post < g_post);
    assert!(i_pre < l1_pre && l1_post < i_post);
}

#[test]
fn markdown_outline_wide_changelog_budget_and_tiers() {
    use stury::ops::outline::{OutlineOptions, outline_bytes};

    // 1. Wide 1,400-heading changelog under strict 512-byte budget.
    let mut changelog = String::from("# Changelog\n\n");
    for i in (1..=1400).rev() {
        changelog.push_str(&format!("## v1.{i}.0\nRelease notes for version {i}.\n\n"));
    }
    let opts = OutlineOptions {
        budget_bytes: 512,
        ..Default::default()
    };
    let rep = outline_bytes(
        changelog.as_bytes(),
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &opts,
    )
    .unwrap();
    let txt = rep.render_text(&opts);
    assert!(txt.len() <= 512, "len {} > 512:\n{txt}", txt.len());
    assert!(txt.contains("⋯ +"), "expected sibling fold pointer:\n{txt}");
    assert!(rep.truncated);

    let js = rep.render_json(&opts);
    assert!(js.len() <= 512, "json len {} > 512:\n{js}", js.len());
    #[cfg(feature = "fmt-json")]
    stury::formats::json::validate(js.as_bytes(), stury::formats::json::ParseOptions::default())
        .expect("valid markdown outline json");

    // 2. Frontmatter digest + Tier 0-3 slack upgrades + token sizing.
    let rich_doc = b"---\ntitle: API Guide\ntags: [api, http]\n---\n\n# Overview\nShort summary.\n\n## Endpoints\nDescription here.\n\n- [ ] add retry\n- [x] add auth\n\n```rust\nfn get() {}\n```\n\n| Field | Type |\n| --- | --- |\n| id | i64 |\n| name | str |\n";
    let rich_opts = OutlineOptions {
        budget_bytes: 4096,
        ..Default::default()
    };
    let rrep = outline_bytes(
        rich_doc,
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &rich_opts,
    )
    .unwrap();
    let rtxt = rrep.render_text(&rich_opts);
    assert_contains_all(
        &rtxt,
        &[
            "fm: {",
            "code:1(rust)",
            "tbl:1(2x2)",
            "tasks:1/2",
            "cols:[Field,Type]",
        ],
    );

    let rjs = rrep.render_json(&rich_opts);
    assert_contains_all(
        &rjs,
        &[
            "\"view\":\"outline\"",
            "\"used_bytes\":",
            "\"budget_bytes\":4096",
        ],
    );

    let tok_opts = OutlineOptions {
        budget_bytes: 4096,
        budget_tokens: Some(1024),
        ..Default::default()
    };
    let trep = outline_bytes(
        rich_doc,
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &tok_opts,
    )
    .unwrap();
    let ttxt = trep.render_text(&tok_opts);
    assert!(ttxt.contains('t'), "expected token unit in {ttxt}");
}

#[cfg(feature = "query-nav")]
#[test]
fn markdown_write_matches_dedups_subsumed_and_prepends_thead_for_tr() {
    use stury::lang::css;

    let md = b"# Alpha\nOuter text.\n\n## Child\nInner text.\n\n| Name | Role |\n| :--- | ---: |\n| Alice | Admin |\n| Bob | User |\n";
    let (tape, facts) = parse_markdown(
        md,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();

    // Subsumption dedup: matching both outer <section> and nested <section> emits outer once.
    let (cnt, s) = render_nav_matches(
        &tape,
        facts.as_ref(),
        &css::compile("section", &Default::default()).unwrap(),
    );
    assert_eq!(cnt, 2);
    assert_eq!(
        s.matches("## Child").count(),
        1,
        "subsumed child duplicated:\n{s}"
    );

    // Standalone <tr> match automatically prepends <thead> + alignment separator row.
    let (tr_cnt, ts) = render_nav_matches(
        &tape,
        facts.as_ref(),
        &css::compile("tbody tr:contains(\"Bob\")", &Default::default()).unwrap(),
    );
    assert_eq!(tr_cnt, 1);
    assert_contains_all(
        &ts,
        &["| Name | Role |", "| :--- | ---: |", "| Bob | User |"],
    );
    assert!(!ts.contains("Alice"), "unexpected sibling row:\n{ts}");
}

#[test]
fn markdown_structural_chunker_leaf_isolation_and_table_split() {
    use stury::formats::markdown::{
        BM25F_FIELD_B, BM25F_FIELD_WEIGHTS, BM25F_K1, FIELD_CODE_IDENTIFIERS, FIELD_DOC_TITLE,
        FIELD_FRONTMATTER_TAGS, FIELD_HEADING_BREADCRUMB, FIELD_LINK_ANCHORS, FIELD_PROSE_BODY,
        FIELD_SECTION_HEADING, FIELD_TABLE_HEADERS_CELLS, chunk_markdown_bytes,
    };

    assert_eq!(BM25F_K1, 1.25);
    assert_eq!(
        BM25F_FIELD_WEIGHTS,
        [4.0, 3.5, 3.2, 1.6, 1.5, 1.4, 1.3, 1.2, 1.0]
    );
    assert_eq!(
        BM25F_FIELD_B,
        [0.25, 0.00, 0.30, 0.20, 0.35, 0.40, 0.50, 0.30, 0.65]
    );

    let mut md = String::from(
        "---\ntitle: Auth Guide\ntags: [\"#ops/k8s\"]\nauthor: alice\n---\n\nPreamble paragraph.\n\n# OAuth\nParent body only.\n\n## Parameters\nDirect child prose with [API Ref](https://example.com) and [[auth/tokens|Token Docs]].\n\n```rust\nlet myToken_v2 = parseHeader::run();\n```\n\n",
    );
    md.push_str("| Key | Value |\n| --- | --- |\n");
    for i in 0..20 {
        md.push_str(&format!(
            "| param_{i:02} | description value number {i} |\n"
        ));
    }

    let chunks = chunk_markdown_bytes(md.as_bytes(), None, 220).unwrap();
    // Level-0 preamble chunk exists.
    assert_eq!(chunks[0].slug, "_preamble");
    assert_eq!(chunks[0].level, 0);
    assert!(chunks[0].fields[FIELD_PROSE_BODY].contains("Preamble paragraph."));

    // Minimal-scope leaf isolation: parent `oauth` must not contain child prose.
    let oauth = chunks.iter().find(|c| c.slug == "oauth").unwrap();
    assert!(oauth.fields[FIELD_PROSE_BODY].contains("Parent body only."));
    assert!(!oauth.fields[FIELD_PROSE_BODY].contains("Direct child prose"));

    // 9-field population, hierarchical tag expansion, breadcrumb dedup, code identifier split.
    let params: Vec<_> = chunks.iter().filter(|c| c.slug == "parameters").collect();
    assert!(
        params.len() >= 2,
        "expected oversized table to split into multiple chunks"
    );
    let first_p = params[0];
    assert_eq!(first_p.fields[FIELD_DOC_TITLE], "Auth Guide");
    assert!(first_p.fields[FIELD_FRONTMATTER_TAGS].contains("ops"));
    assert!(first_p.fields[FIELD_FRONTMATTER_TAGS].contains("ops/k8s"));
    assert_eq!(first_p.fields[FIELD_SECTION_HEADING], "Parameters");
    let bc_tokens: Vec<&str> = first_p.fields[FIELD_HEADING_BREADCRUMB]
        .split_whitespace()
        .collect();
    assert!(bc_tokens.contains(&"OAuth"), "{bc_tokens:?}");
    assert!(!bc_tokens.contains(&"Parameters"), "{bc_tokens:?}");
    assert!(!bc_tokens.contains(&"Auth"), "{bc_tokens:?}");
    assert!(first_p.fields[FIELD_LINK_ANCHORS].contains("API Ref"));
    assert!(first_p.fields[FIELD_LINK_ANCHORS].contains("Token Docs"));
    let code_chunk = params
        .iter()
        .find(|c| !c.fields[FIELD_CODE_IDENTIFIERS].is_empty())
        .expect("expected code chunk");
    assert!(code_chunk.fields[FIELD_CODE_IDENTIFIERS].contains("myToken_v2"));
    assert!(code_chunk.fields[FIELD_CODE_IDENTIFIERS].contains("Token"));
    assert!(code_chunk.fields[FIELD_CODE_IDENTIFIERS].contains("parseHeader::run"));

    // Every split table segment repeats header + separator rows and retains dual spans.
    let tbl_chunks: Vec<_> = params
        .iter()
        .filter(|c| !c.fields[FIELD_TABLE_HEADERS_CELLS].is_empty())
        .collect();
    assert!(
        tbl_chunks.len() >= 2,
        "expected at least 2 split table segments"
    );
    for tc in &tbl_chunks {
        assert!(
            tc.content.starts_with("| Key | Value |\n| --- | --- |\n"),
            "{}",
            tc.content
        );
        assert!(tc.chunk_byte_start >= tc.section_byte_start);
        assert!(tc.chunk_byte_end <= tc.section_byte_end);
        assert!(tc.chunk_line_start >= tc.section_line_start);
        assert!(tc.chunk_line_end <= tc.section_line_end);
        assert_eq!(tc.chunk_count as usize, params.len());
    }
}

#[test]
fn markdown_frontmatter_escapes_and_chunker_edge_cases() {
    use stury::formats::markdown::{
        BM25F_FIELD_NAMES, DEFAULT_MAX_CHUNK_BYTES, FIELD_DOC_TITLE, FIELD_FRONTMATTER_META,
        FIELD_FRONTMATTER_TAGS, FIELD_PROSE_BODY, chunk_markdown_bytes,
    };
    use stury::ops::outline::{OutlineOptions, outline_bytes};

    assert_eq!(BM25F_FIELD_NAMES[0], "doc_title");
    assert_eq!(
        BM25F_FIELD_NAMES[FIELD_FRONTMATTER_META],
        "frontmatter_meta"
    );
    assert_eq!(DEFAULT_MAX_CHUNK_BYTES, 4800);

    // JSON frontmatter with unknown UTF-8 escape `\\é`, standard escapes, comma inside string & array.
    let json_fm_md = ";;;
{\"title\": \"Caf\\é \\\"A, B\\\" \\u00e9\", \"tags\": [\"/ops/k8s\", \"a,b\"], \"owner\": \"alice\", \"meta\": {\"k1\": 1, \"k2\": 2}}
;;;

Intro line.

# First
Body text.
";
    let chunks = chunk_markdown_bytes(
        json_fm_md.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert_eq!(chunks[0].slug, "_preamble");
    assert_eq!(chunks[0].fields[FIELD_DOC_TITLE], "Café \"A, B\" é");
    assert!(
        chunks[0].fields[FIELD_FRONTMATTER_TAGS].contains("ops/k8s"),
        "tags={}",
        chunks[0].fields[FIELD_FRONTMATTER_TAGS]
    );
    assert!(
        chunks[0].fields[FIELD_FRONTMATTER_TAGS].contains("ops"),
        "leading slash tag should expand: {}",
        chunks[0].fields[FIELD_FRONTMATTER_TAGS]
    );
    assert!(
        chunks[0].fields[FIELD_FRONTMATTER_META].contains("owner:alice"),
        "meta={}",
        chunks[0].fields[FIELD_FRONTMATTER_META]
    );

    // Outline JSON frontmatter digest respects quotes/brackets when splitting commas.
    let outline_opts = OutlineOptions {
        budget_bytes: 512,
        ..Default::default()
    };
    let rep = outline_bytes(
        json_fm_md.as_bytes(),
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &outline_opts,
    )
    .unwrap();
    let txt = rep.render_text(&outline_opts);
    assert_contains_all(&txt, &["fm: {", "tags:list[2]", "meta:map[2]"]);
    assert!(
        !txt.contains("B\\\""),
        "should not split inside quotes: {txt}"
    );

    // Table view also decodes JSON frontmatter with `\\é` without panicking on char boundary.
    #[cfg(feature = "__columnar")]
    {
        use stury::formats::markdown::{
            MarkdownOptions, MarkdownTableOptions, MarkdownView, read_markdown_table_batches,
        };
        use stury::host::{InlineExecutor, NeverCancel, SliceReadAt};
        use stury::model::columnar::ScalarValue;

        let res = read_markdown_table_batches(
            std::sync::Arc::new(SliceReadAt::new(json_fm_md.as_bytes())),
            None,
            &MarkdownOptions::default(),
            &MarkdownTableOptions {
                view: MarkdownView::Sections,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let dt_col = res.names.iter().position(|n| n == "doc_title").unwrap();
        assert_eq!(
            res.batches[0].columns[dt_col].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("Café \"A, B\" é"))
        );
    }

    // BOM-prefixed headingless doc produces `_preamble` starting after the BOM.
    let bom_md = "\u{FEFF}Hello BOM document.\n";
    let bom_chunks = chunk_markdown_bytes(
        bom_md.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert_eq!(bom_chunks.len(), 1);
    assert_eq!(bom_chunks[0].slug, "_preamble");
    assert_eq!(bom_chunks[0].chunk_byte_start, 3);
    assert!(bom_chunks[0].fields[FIELD_PROSE_BODY].contains("Hello BOM"));

    // Backtick fence rule: ```lang`extra is NOT a code fence per CommonMark §4.5.
    let bt_md = "# Test\n```rust`inline\nnot code\n```\n";
    let bt_chunks = chunk_markdown_bytes(
        bt_md.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert!(
        bt_chunks[0].fields[FIELD_PROSE_BODY].contains("not code"),
        "expected prose, got {:?}",
        bt_chunks[0].fields
    );

    // Setext multi-line heading sets body_line_start after heading underline.
    let setext_md = "Title Line 1\nTitle Line 2\n============\nBody paragraph.\n";
    let sx_chunks = chunk_markdown_bytes(
        setext_md.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert_eq!(sx_chunks[0].section_line_start, 1);
    assert_eq!(sx_chunks[0].chunk_line_start, 4);

    // CRLF table split preserves exact byte offsets.
    let mut crlf_md = String::from("# T\r\n| K | V |\r\n| --- | --- |\r\n");
    for i in 0..8 {
        crlf_md.push_str(&format!("| k{i} | value_{i:02} |\r\n"));
    }
    let crlf_chunks = chunk_markdown_bytes(crlf_md.as_bytes(), None, 60).unwrap();
    assert!(crlf_chunks.len() >= 2);
    for c in &crlf_chunks {
        let s = c.chunk_byte_start as usize;
        let e = c.chunk_byte_end as usize;
        assert!(e <= crlf_md.len());
        assert!(crlf_md.is_char_boundary(s) && crlf_md.is_char_boundary(e));
    }

    // Oversized table header guard prevents amplification bomb (`O(input)` output).
    let wide_hdr = format!("| {} |\n| --- |\n", "H".repeat(200));
    let mut bomb_md = String::from("# Wide\n");
    bomb_md.push_str(&wide_hdr);
    for i in 0..20 {
        bomb_md.push_str(&format!("| r{i} |\n"));
    }
    let bomb_chunks = chunk_markdown_bytes(bomb_md.as_bytes(), None, 120).unwrap();
    let total_out: usize = bomb_chunks.iter().map(|c| c.content.len()).sum();
    assert!(
        total_out <= bomb_md.len() + 64,
        "oversized header amplified output: {total_out} vs {}",
        bomb_md.len()
    );

    // Setext heading link attribution assigns link to the Setext section, not the prior section.
    let setext_link_md =
        "# Prev\nPlain text.\n\nHeading [link](https://example.com)\n---\nAfter.\n";
    let idx = stury::formats::markdown::scan_markdown_bytes(
        setext_link_md.as_bytes(),
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();
    assert_eq!(idx.headings.len(), 2);
    assert_eq!(idx.headings[0].link_count, 0);
    assert_eq!(idx.headings[1].link_count, 1);
}

#[test]
fn markdown_outline_scaling_tiny_budgets_and_max_depth() {
    use stury::ops::outline::{OutlineOptions, outline_bytes};

    // 1. 10,000 headings outline under tight 512-byte budget completes quickly and stays exact.
    let mut huge = String::from("# Root\n\n");
    for i in 0..10_000 {
        huge.push_str(&format!("## S{i}\nText {i}.\n\n"));
    }
    let opts = OutlineOptions {
        budget_bytes: 512,
        ..Default::default()
    };
    let rep = outline_bytes(
        huge.as_bytes(),
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &opts,
    )
    .unwrap();
    let txt = rep.render_text(&opts);
    assert!(txt.len() <= 512, "len {} > 512", txt.len());
    assert!(rep.truncated);

    // 2. budget == 0 and budget == 1 JSON outline guards.
    let small = b"# One\nText.\n\n## Two\nMore.\n";
    let rep_small = outline_bytes(
        small,
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &OutlineOptions {
            budget_bytes: 512,
            ..Default::default()
        },
    )
    .unwrap();
    let j0 = rep_small.render_json(&OutlineOptions {
        budget_bytes: 0,
        ..Default::default()
    });
    assert!(
        j0.is_empty(),
        "expected empty JSON for budget=0, got {j0:?}"
    );
    let j1 = rep_small.render_json(&OutlineOptions {
        budget_bytes: 1,
        ..Default::default()
    });
    assert_eq!(j1.len(), 1, "expected 1-byte JSON for budget=1, got {j1:?}");

    // 3. max_depth filters individual children across skipped heading levels (H1 -> H3, H2).
    let skipped = b"# Top\n\n### DeepFirst\nBody.\n\n## ShallowSecond\nBody.\n";
    let md_opts = OutlineOptions {
        budget_bytes: 2048,
        max_depth: Some(2),
        ..Default::default()
    };
    let md_rep = outline_bytes(
        skipped,
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &md_opts,
    )
    .unwrap();
    let md_txt = md_rep.render_text(&md_opts);
    assert_contains_all(&md_txt, &["# Top", "## ShallowSecond"]);
    assert!(!md_txt.contains("### DeepFirst"), "{md_txt}");
}

#[cfg(feature = "query-nav")]
#[test]
fn markdown_write_matches_header_dedup_inlines_and_scalars() {
    use stury::lang::css;

    let md = b"# Doc\n\nSee [link](https://example.com) and `code_tok`.\n\n| A | B |\n| --- | --- |\n| 1 |\n| 2 | 3 |\n";
    let (tape, facts) = parse_markdown(
        md,
        &stury::formats::markdown::MarkdownOptions::default(),
        &stury::host::NeverCancel,
    )
    .unwrap();

    // `thead tr` emits header + separator once, without duplicating header row as a body row.
    let (_, th_s) = render_nav_matches(
        &tape,
        facts.as_ref(),
        &css::compile("thead tr", &Default::default()).unwrap(),
    );
    assert_eq!(th_s.matches("| A | B |").count(), 1, "dup header:\n{th_s}");

    // `tr` emits header once and pads short body rows to header width.
    let (_, tr_s) = render_nav_matches(
        &tape,
        facts.as_ref(),
        &css::compile("tr", &Default::default()).unwrap(),
    );
    assert_eq!(tr_s.matches("| A | B |").count(), 1, "dup header:\n{tr_s}");
    assert_contains_all(&tr_s, &["| 1 |  |", "| 2 | 3 |"]);

    // Inline matches `a` and `code` render Markdown syntax instead of empty output.
    let (_, a_s) = render_nav_matches(
        &tape,
        facts.as_ref(),
        &css::compile("a", &Default::default()).unwrap(),
    );
    assert!(a_s.contains("[link](https://example.com)"), "{a_s}");

    let (_, c_s) = render_nav_matches(
        &tape,
        facts.as_ref(),
        &css::compile("code", &Default::default()).unwrap(),
    );
    assert!(c_s.contains("`code_tok`"), "{c_s}");

    // JSON scalar/object node matches emit output instead of silently dropping to 0 bytes.
    #[cfg(feature = "fmt-json")]
    {
        let jtape = stury::formats::json::build(
            br#"{"a": "hello", "b": {"x": 1}}"#,
            stury::formats::json::ParseOptions::default(),
        )
        .unwrap();
        let (_, js) = render_nav_matches(
            &jtape,
            None,
            &stury::lang::jsonpath::compile("$.a", &Default::default()).unwrap(),
        );
        assert_eq!(js, "hello\n");
    }
}

#[test]
fn markdown_dos_guards_fence_space_and_outline_fm_quoting() {
    use stury::formats::markdown::{
        FIELD_CODE_IDENTIFIERS, FIELD_FRONTMATTER_TAGS, FIELD_LINK_ANCHORS, chunk_markdown_bytes,
    };
    use stury::ops::outline::{OutlineOptions, outline_bytes};

    // 1. Pathological unclosed brackets must stay O(N) with empty link_anchors.
    let bomb_br = format!("# Links\n{}]\n", "[".repeat(50_000));
    let br_chunks = chunk_markdown_bytes(
        bomb_br.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert!(
        br_chunks[0].fields[FIELD_LINK_ANCHORS].is_empty(),
        "expected empty anchors for unclosed brackets"
    );

    let bomb_pa = format!("# Links\n{}] (\n", "[".repeat(50_000));
    let pa_chunks = chunk_markdown_bytes(
        bomb_pa.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert!(pa_chunks[0].fields[FIELD_LINK_ANCHORS].is_empty());

    let bomb_pa2 = format!("# Links\n{}](", "[".repeat(50_000));
    let pa2_chunks = chunk_markdown_bytes(
        bomb_pa2.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert!(
        pa2_chunks[0].fields[FIELD_LINK_ANCHORS].is_empty(),
        "expected empty anchors when no closing ')' exists"
    );

    // 2. Deep hierarchical tag (2,000 segments) and many unique tags are capped cleanly.
    let mut deep_tag = String::from("#deep");
    for _ in 0..2_000 {
        deep_tag.push_str("/a");
    }
    let deep_md = format!("# Tags\n{deep_tag}\n");
    let deep_chunks = chunk_markdown_bytes(
        deep_md.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    let tag_count = deep_chunks[0].fields[FIELD_FRONTMATTER_TAGS]
        .split_whitespace()
        .count();
    assert_eq!(tag_count, 16, "hierarchical tag depth must cap at 16");

    let mut many_tags = String::from("# Tags\n");
    for i in 0..2_000 {
        many_tags.push_str(&format!("#t{i:05} "));
    }
    many_tags.push('\n');
    let many_chunks = chunk_markdown_bytes(
        many_tags.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert!(
        many_chunks[0].fields[FIELD_FRONTMATTER_TAGS].len() <= 4096,
        "inline tags exceeded MAX_FM_FIELD_BYTES: {}",
        many_chunks[0].fields[FIELD_FRONTMATTER_TAGS].len()
    );

    // 3. Leading whitespace before fenced code info string (` ``` rust `).
    let fence_md = "# Code\n``` rust\nfn helloWorld() {}\n```\n";
    let fence_chunks = chunk_markdown_bytes(
        fence_md.as_bytes(),
        None,
        stury::formats::markdown::DEFAULT_MAX_CHUNK_BYTES,
    )
    .unwrap();
    assert!(
        fence_chunks[0].fields[FIELD_CODE_IDENTIFIERS].starts_with("rust "),
        "code_ids={:?}",
        fence_chunks[0].fields[FIELD_CODE_IDENTIFIERS]
    );

    // 4. Outline frontmatter quotes NaN, inf, quoted numbers ("1.0"), and collapses newlines.
    let fm_md = "---\na: NaN\nb: inf\nc: \"1.0\"\nd: 42\n---\n\nMulti\nLine\n====\nBody.\n";
    let opts = OutlineOptions {
        budget_bytes: 512,
        ..Default::default()
    };
    let rep = outline_bytes(
        fm_md.as_bytes(),
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &opts,
    )
    .unwrap();
    let txt = rep.render_text(&opts);
    assert_contains_all(
        &txt,
        &[
            "a:\"NaN\"",
            "b:\"inf\"",
            "c:\"1.0\"",
            "d:42",
            "# Multi Line [L",
        ],
    );

    // 5. Shorter root heading retry succeeds when first (higher-priority) heading exceeds budget
    // even without fold size.
    let long_title = "LongRootHeadingThatIsTooWideForBudget";
    let retry_md = format!(
        "# {long_title}\n\n| A | B |\n| - | - |\n| 1 | 2 |\n\n| C | D |\n| - | - |\n| 3 | 4 |\n\n```rs\nfn a(){{}}\n```\n\n```rs\nfn b(){{}}\n```\n\n```rs\nfn c(){{}}\n```\n\n# Ok\nShort.\n"
    );
    let retry_opts = OutlineOptions {
        budget_bytes: 56,
        ..Default::default()
    };
    let retry_rep = outline_bytes(
        retry_md.as_bytes(),
        FormatId::Markdown,
        &stury::ReadOptions::default(),
        &retry_opts,
    )
    .unwrap();
    let retry_txt = retry_rep.render_text(&retry_opts);
    assert!(
        retry_txt.len() <= 56,
        "len {} > 56: {retry_txt:?}",
        retry_txt.len()
    );
    assert!(
        retry_txt.contains("# Ok"),
        "expected shorter root heading to fit on retry:\n{retry_txt}"
    );
}

#[cfg(feature = "cli")]
#[test]
fn cli_md_view_all_views_frontmatter_fmt_conflicts_and_completions() {
    let dir = TempDir::new("md-view");
    let md_str = dir.write_s(
        "guide.md",
        r#"---
title: Guide
meta:
  owner: platform
  tags:
    - core
    - docs
---

# Overview

Read [Docs](https://example.com/docs "Ref") and [API](https://example.com/api).

## Metrics

| service | qps |
| --- | ---: |
| api | 420 |
| worker | 180 |

## Examples

```rust
fn greet() -> &'static str { "hi" }
```

```sql
SELECT 1;
```
"#,
    );

    use crate::common::cli::{cli_err_contains, cli_ok, cli_ok_contains};

    // 1-4. `--md-view` (`sections`, `tables`, `code`, `links`) via `--sql`, `--jq`, and `fmt --to csv`.
    let md_s = md_str.as_str();
    for (args, must_have, must_not) in [
        (
            vec![
                "--md-view",
                "sections",
                "--sql",
                "SELECT level, heading, frontmatter FROM _ ORDER BY section_idx",
                md_s,
            ],
            vec![
                "Overview",
                "Metrics",
                "Examples",
                r#"\"meta\":{\"owner\":\"platform\",\"tags\":[\"core\",\"docs\"]}"#,
            ],
            vec![],
        ),
        (
            vec![
                "--md-view",
                "tables",
                "--sheet",
                "0",
                "--sql",
                "SELECT service, qps FROM _ WHERE qps > 200",
                md_s,
            ],
            vec!["api", "420"],
            vec!["worker"],
        ),
        (
            vec!["fmt", "--md-view", "tables", "--to", "csv", md_s],
            vec!["service,qps", "api,420", "worker,180"],
            vec![],
        ),
        (
            vec![
                "--md-view",
                "code",
                "--sql",
                "SELECT lang, body FROM _ ORDER BY block_idx",
                md_s,
            ],
            vec!["rust", "fn greet()", "sql"],
            vec![],
        ),
        (
            vec![
                "--md-view",
                "code",
                "--jq",
                "-r",
                "select(.lang == \"rust\") | .body",
                md_s,
            ],
            vec!["fn greet()"],
            vec![],
        ),
        (
            vec!["fmt", "--md-view", "code", "--to", "csv", md_s],
            vec!["block_idx,lang,info,body", "rust", "sql"],
            vec![],
        ),
        (
            vec![
                "--md-view",
                "links",
                "--sql",
                "SELECT text, href, title FROM _ ORDER BY link_idx",
                md_s,
            ],
            vec!["https://example.com/docs", "https://example.com/api"],
            vec![],
        ),
        (
            vec!["fmt", "--md-view", "links", "--to", "csv", md_s],
            vec!["link_idx,kind,text,href", "https://example.com/docs"],
            vec![],
        ),
    ] {
        let s = cli_ok_contains(&args, None, &must_have);
        for neg in must_not {
            assert!(
                !s.contains(neg),
                "unexpected {neg:?} in stdout for {args:?}:\n{s}"
            );
        }
    }
    assert_eq!(
        cli_ok(
            &["--md-view", "tables", "--jq", "-r", ".service", md_s],
            None
        )
        .lines()
        .collect::<Vec<_>>(),
        vec!["api", "worker"]
    );
    assert_eq!(
        cli_ok(&["--md-view", "links", "--jq", "-r", ".href", md_s], None)
            .lines()
            .collect::<Vec<_>>(),
        vec!["https://example.com/docs", "https://example.com/api"]
    );

    // 5. Conflict errors (exit code 2).
    for (args, expected_err) in [
        (vec!["--md-view", "bogus", ".", md_s], "--md-view: expected"),
        (
            vec!["--md-view", "sections", "--xpath", "//h1", md_s],
            "--md-view cannot be combined with --xpath or --css",
        ),
        (
            vec!["--md-view", "code", "--css", "h1", md_s],
            "--md-view cannot be combined with --xpath or --css",
        ),
        (
            vec![
                "--md-view",
                "sections",
                "--sheet",
                "0",
                "--sql",
                "SELECT * FROM _",
                md_s,
            ],
            "--sheet/--all-sheets with --md-view requires '--md-view tables'",
        ),
        (
            vec![
                "--md-view",
                "links",
                "--all-sheets",
                "--sql",
                "SELECT * FROM _",
                md_s,
            ],
            "--sheet/--all-sheets with --md-view requires '--md-view tables'",
        ),
        (
            vec!["edit", "--md-view", "sections", ".a = 1", md_s],
            "--md-view is only supported with query, 'fmt', or 'db import'",
        ),
    ] {
        cli_err_contains(&args, None, 2, &[expected_err]);
    }

    // 6. Shell completions advertise `--md-view` and all 7 view values.
    for shell in ["bash", "zsh", "fish", "pwsh", "elvish"] {
        let flag_tok = if shell == "fish" {
            "-l md-view"
        } else {
            "--md-view"
        };
        cli_ok_contains(
            &["completions", shell],
            None,
            &[
                flag_tok,
                "sections",
                "tables",
                "code",
                "links",
                "tasks",
                "frontmatter",
                "chunks",
            ],
        );
    }
}

#[test]
fn lossless_markdown_cst_edit_session_preserves_untouched_prose_byte_for_byte() {
    use crate::common::cst::{SessionExt, assert_noop_roundtrip, edit_str, idx, k, vstr};
    use stury::{Position, ValueSpec};

    let md = concat!(
        "---\n",
        "# Keep this YAML comment\n",
        "title: Release Notes\n",
        "draft: true\n",
        "---\n\n",
        "# Summary\n\n",
        "Read [the guide](https://old.example/guide) before upgrading.\n",
        "Untouched prose with   irregular spacing & *em*.\n\n",
        "- [ ] Run tests\n",
        "- [x] Tag release\n\n",
        "| Component | Owner | Status |\n",
        "| :--- | :---: | ---: |\n",
        "| Parser | Ada | Pending |\n",
        "| Writer | Lin | Ready |\n\n",
        "## Deprecated\n\n",
        "Old notes to remove.\n\n",
        "## Appendix\n\n",
        "Preserve every byte here: `a | b` and [keep](https://keep.example).\n",
    );

    // 1. Zero-edit round-trip is byte-for-byte identical with zero TextEdits.
    assert_noop_roundtrip(md.as_bytes(), FormatId::Markdown);

    // 2. Targeted lossless edits across all 5 Markdown domains.
    let out = edit_str(md, FormatId::Markdown, |s| {
        // Frontmatter YAML update, insert, delete.
        s.set_p(&[k("frontmatter"), k("title")], vstr("v1.0 Release Notes"));
        s.ins_m(&[k("frontmatter")], Position::Last, "author", vstr("Grace"));
        s.del_p(&[k("frontmatter"), k("draft")]);

        // Link URL + text rewrite.
        s.set_p(
            &[k("links"), idx(0), k("href")],
            vstr("https://new.example/v1"),
        );
        s.set_p(&[k("links"), idx(0), k("text")], vstr("the v1 guide"));

        // Task checkboxes toggle (true/false).
        s.set_p(&[k("tasks"), idx(0)], ValueSpec::Bool(true));
        s.set_p(&[k("tasks"), idx(1)], ValueSpec::Bool(false));

        // GFM table cell edit by column name.
        s.set_p(
            &[k("tables"), idx(0), k("rows"), idx(0), k("Status")],
            vstr("Shipped"),
        );

        // Delete section by slug, edit heading text, and insert a new subsection.
        s.del_p(&[k("sections"), k("deprecated")]);
        s.set_p(
            &[k("sections"), k("appendix"), k("heading")],
            vstr("Reference Appendix"),
        );
        s.ins_m(
            &[k("sections"), k("summary")],
            Position::Last,
            "Migration",
            vstr("No breaking changes."),
        );
    });
    assert_contains_all(
        &out,
        &[
            "# Keep this YAML comment\n",
            "title: v1.0 Release Notes\n",
            "author: Grace\n",
            "Read [the v1 guide](https://new.example/v1) before upgrading.\nUntouched prose with   irregular spacing & *em*.\n",
            "- [x] Run tests\n- [ ] Tag release\n",
            "| :--- | :---: | ---: |\n| Parser | Ada | Shipped |\n| Writer | Lin | Ready |\n",
            "## Reference Appendix\n\nPreserve every byte here: `a | b` and [keep](https://keep.example).\n\n## Migration\n\nNo breaking changes.\n",
        ],
    );
    assert!(!out.contains("draft:"), "{out}");
    assert!(!out.contains("## Deprecated"), "{out}");
}

#[cfg(feature = "cli")]
#[test]
fn cli_markdown_edit_patch_merge_atomic_verify_query_and_mcp() {
    use crate::common::cli::{cli_err, cli_ok, cli_ok_contains};

    let dir = TempDir::new("md_cst_e2e");
    let initial_toml_md = concat!(
        "+++\n",
        "# Keep comment\n",
        "title = \"Alpha\"\n",
        "draft = true\n",
        "+++\n\n",
        "# Intro\n\n",
        "Visit [Docs](https://old.example) today.\n\n",
        "- [ ] Ship feature\n\n",
        "| K | V |\n",
        "| --- | --- |\n",
        "| a | 1 |\n\n",
        "## Extra\n\n",
        "Keep this prose untouched.\n",
    );
    let toml_s = dir.write_s("toml_doc.md", initial_toml_md);

    // 1. `stury edit` with dot-paths (`set`, `add()`, `del()`) and `--verify`
    let edited = cli_ok_contains(
        &[
            "edit",
            "--verify",
            ".frontmatter.title = \"Beta\" | add(.frontmatter.tag; \"v2\") | del(.frontmatter.draft) | .tasks[0] = true | .links[0].href = \"https://new.example\" | .tables[0].rows[0].V = \"2\"",
            &toml_s,
        ],
        None,
        &[
            "# Keep comment\n",
            "title = \"Beta\"",
            "tag = \"v2\"",
            "- [x] Ship feature\n",
            "[Docs](https://new.example)",
            "| a | 2 |\n",
        ],
    );
    assert!(!edited.contains("draft"), "{edited}");
    assert!(
        edited.ends_with("## Extra\n\nKeep this prose untouched.\n"),
        "{edited}"
    );

    // 2. `stury edit --atomic --verify-query` failing invariant rolls back (file untouched)!
    cli_err(
        &[
            "edit",
            "--atomic",
            "--verify-query",
            ".section.ul.li.\"@data-task\" == \"unchecked\"",
            ".tasks[0] = true",
            &toml_s,
        ],
        None,
    );
    assert_eq!(
        std::fs::read_to_string(dir.path("toml_doc.md")).unwrap(),
        initial_toml_md,
        "failed --atomic must leave file untouched"
    );

    // 3. `stury edit --atomic --verify-query` passing invariant commits atomically!
    cli_ok(
        &[
            "edit",
            "--atomic",
            "--verify-query",
            ".section.ul.li.\"@data-task\" == \"checked\"",
            ".tasks[0] = true | .sections.extra.body = \"Updated extra prose.\"",
            &toml_s,
        ],
        None,
    );
    let after_atomic = std::fs::read_to_string(dir.path("toml_doc.md")).unwrap();
    for needle in [
        "- [x] Ship feature\n",
        "## Extra\n\nUpdated extra prose.\n",
        "# Keep comment\n",
    ] {
        assert!(after_atomic.contains(needle), "{after_atomic}");
    }

    // 4. `stury edit` (RFC 6902 JSON Patch) on Markdown.
    cli_ok_contains(
        &[
            "edit",
            "--verify",
            r#"[{"op":"replace","path":"/frontmatter/title","value":"Gamma"},{"op":"replace","path":"/tables/0/tbody/tr/0/td/1","value":"99"}]"#,
            &toml_s,
        ],
        None,
        &["title = \"Gamma\"", "| a | 99 |\n"],
    );

    // 5. `stury merge` (3-way lossless merge) on Markdown.
    let base_md = "# Doc\n\nSee [home](https://old.example).\n\n- [ ] One\n- [ ] Two\n\n| K | V |\n| --- | --- |\n| x | 1 |\n";
    let ours_md = base_md.replace("| x | 1 |", "| x | 2 |");
    let theirs_md = base_md
        .replace("https://old.example", "https://new.example")
        .replace("- [ ] Two", "- [x] Two");
    let base_f = dir.write_s("base.md", base_md);
    let ours_f = dir.write_s("ours.md", &ours_md);
    let theirs_f = dir.write_s("theirs.md", &theirs_md);
    cli_ok_contains(
        &["merge", &base_f, &ours_f, &theirs_f],
        None,
        &["| x | 2 |", "https://new.example", "- [ ] One\n- [x] Two\n"],
    );

    // 6. `stury mcp` (`stury_edit`, `stury_patch`, `stury_edit_batch`) on Markdown workspace files.
    dir.write(
        "mcp.md",
        "---\ntitle: MCP\n---\n\n# Guide\n\nSee [ref](https://old.mcp).\n\n- [ ] Step 1\n",
    );
    let reqs = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"stury_edit","arguments":{"path":"mcp.md","filter":".frontmatter.title = \"MCP Updated\" | .tasks[0] = true","verify":true,"in_place":true}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"stury_edit","arguments":{"path":"mcp.md","patch":[{"op":"replace","path":"/links/0/href","value":"https://new.mcp"}],"verify":true,"in_place":true}}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"stury_edit_batch","arguments":{"files":["mcp.md"],"filter":".sections.guide.heading = \"MCP Guide\"","verify":true,"in_place":true}}}"#,
        "\n",
    );
    let mcp_stdout = cli_ok(
        &["mcp", "--baseline-root", &dir.root_s()],
        Some(reqs.as_bytes()),
    );
    assert!(
        !mcp_stdout.contains("\"isError\":true"),
        "MCP tool call returned error:\n{mcp_stdout}"
    );
    let mcp_final = std::fs::read_to_string(dir.path("mcp.md")).unwrap();
    assert_eq!(
        mcp_final,
        "---\ntitle: MCP Updated\n---\n\n# MCP Guide\n\nSee [ref](https://new.mcp).\n\n- [x] Step 1\n"
    );
}

#[test]
fn markdown_cst_edge_case_regressions() {
    use crate::common::cst::{SessionExt, edit_str, idx, k, open, p, vstr};
    use stury::{EditError, EditOptions, Position, ValueSpec};

    // 1. Links inside fenced/indented code blocks inside list items are never misparsed as SK_LINK,
    //    and tables inside list items / blockquotes remain editable!
    let nested_md = concat!(
        "- item [real](https://real.example)\n",
        "  ```txt\n",
        "  [fake1](https://fake1.example)\n",
        "  <https://fake-auto.example>\n",
        "  ```\n",
        "  | K | V |\n",
        "  | --- | --- |\n",
        "  | a | 1 |\n",
        "- item2\n\n",
        "      [fake2](https://fake2.example)\n",
    );
    let out = edit_str(nested_md, FormatId::Markdown, |s| {
        assert!(s.resolve(p(&[k("links"), idx(1)])).is_err());
        s.set_p(&[k("links"), idx(0), k("href")], vstr("https://ok.example"));
        s.set_p(&[k("tables"), idx(0), k("rows"), idx(0), k("V")], vstr("2"));
    });
    assert_contains_all(
        &out,
        &[
            "[real](https://ok.example)",
            "[fake1](https://fake1.example)",
            "[fake2](https://fake2.example)",
            "  | a | 2 |\n",
        ],
    );

    // 2. Same-line nested task list (`- - [ ] Task`), empty ATX heading (`#\n`),
    //    nested sub-list preservation in `set_list_item_text`, and link href validation.
    let md2 = concat!(
        "#\n\n",
        "- - [ ] Same-line nested task\n",
        "- [ ] Parent task\n",
        "  - Keep child A\n",
        "  - Keep child B\n\n",
        "Link [x](https://x.example) and <https://auto.example>.\n",
    );
    let out2 = edit_str(md2, FormatId::Markdown, |s2| {
        s2.set_p(&[k("sections"), idx(0), k("heading")], vstr("Hello"));
        s2.set_p(&[k("tasks"), idx(0)], ValueSpec::Bool(true));
        s2.set_p(&[k("tasks"), idx(1), k("text")], vstr("Renamed parent"));
        assert_eq!(
            s2.set(
                p(&[k("links"), idx(0), k("href")]),
                vstr("https://bad\nline")
            ),
            Err(EditError::UnspellableValue)
        );
        assert_eq!(
            s2.set(
                p(&[k("links"), idx(1), k("href")]),
                vstr("https://bad space")
            ),
            Err(EditError::UnspellableValue)
        );
    });
    assert!(out2.starts_with("# Hello\n\n"), "{out2:?}");
    assert_contains_all(
        &out2,
        &[
            "- - [x] Same-line nested task\n",
            "- [ ] Renamed parent\n  - Keep child A\n  - Keep child B\n",
        ],
    );

    // 3. Comment-only YAML frontmatter (created via raw comment body or deleting last key)
    //    preserves comments cleanly when inserting the first key + CRLF new frontmatter.
    let out3 = edit_str("# Doc\n", FormatId::Markdown, |s3| {
        s3.ins_m(&[], Position::First, "frontmatter", vstr("# comment\n"));
        s3.ins_m(&[k("frontmatter")], Position::Last, "title", vstr("Added"));
    });
    assert_contains_all(&out3, &["# comment\n", "title: Added\n"]);

    let crlf = "# Title\r\n\r\nBody.\r\n";
    let out4 = edit_str(crlf, FormatId::Markdown, |s4| {
        s4.ins_m(
            &[],
            Position::First,
            "frontmatter",
            ValueSpec::Object(vec![(String::from("author"), vstr("Ada"))]),
        );
    });
    assert_eq!(
        out4,
        "---\r\nauthor: Ada\r\n---\r\n\r\n# Title\r\n\r\nBody.\r\n"
    );

    // 4. 100 KiB adversarial `[[[[...` parses and round-trips in linear time.
    let adv = "[".repeat(100 * 1024);
    let mut s5 = open(&adv, FormatId::Markdown);
    let res5 = s5.commit_with(EditOptions::default());
    assert_eq!(res5.bytes, adv.as_bytes());
}

#[test]
fn markdown_new_views_nested_tables_row_insert_and_cross_format_parity() {
    use crate::common::cli::{cli_ok, cli_ok_contains};
    use crate::common::cst::{SessionExt, edit_str, idx, k, vstr};
    use stury::{Position, ValueSpec};

    let tmp = TempDir::new("md-new-views-parity");

    // 1. Markdown doc with JSON frontmatter, tasks (incl. nested & tab-separated),
    //    a nested GFM table inside a blockquote, and prose for chunking/wrapping.
    let md_doc = concat!(
        ";;;\n",
        "{\"title\": \"Launch Guide\", \"tags\": [\"rust\", \"docs\"]}\n",
        ";;;\n\n",
        "# Overview\n\n",
        "This is a long prose paragraph that should wrap cleanly when formatted with max width enabled.\n\n",
        "- [x] Ship parser\n",
        "-\t[ ] Wire chunker\n",
        "- - [x] Nested task\n\n",
        "## Quoted Table\n\n",
        "> | Service | Port | Enabled |\n",
        "> | --- | --- | --- |\n",
        "> | api | 8080 | True |\n",
        "> | worker | 9090 | False |\n",
    );
    let md_path = tmp.write("guide.md", md_doc);
    let md_s = md_path.to_str().unwrap();

    // --md-view tasks (SQL + projection pushdown)
    cli_ok_contains(
        &[
            "--md-view",
            "tasks",
            "--sql",
            "SELECT checked, text FROM _ ORDER BY task_idx",
            md_s,
        ],
        None,
        &["Ship parser", "Wire chunker", "Nested task"],
    );

    // --md-view frontmatter (JSON frontmatter metadata parsed properly)
    cli_ok_contains(
        &[
            "--md-view",
            "frontmatter",
            "--sql",
            "SELECT format, title, tags FROM _",
            md_s,
        ],
        None,
        &["json", "Launch Guide", "rust"],
    );

    // --md-view chunks (9-field BM25F structural chunker wired to SQL & db import)
    cli_ok_contains(
        &[
            "--md-view",
            "chunks",
            "--sql",
            "SELECT slug, doc_title, section_heading FROM _",
            md_s,
        ],
        None,
        &["overview", "Launch Guide", "Quoted Table"],
    );
    let db_dir = tmp.path("vault.dbsty");
    let db_s = db_dir.to_str().unwrap();
    cli_ok_contains(&["db", "init", db_s], None, &[]);
    cli_ok_contains(
        &["db", "import", db_s, "chunks", "--md-view", "chunks", md_s],
        None,
        &[],
    );

    // Nested GFM table inside blockquote + case-insensitive True/False bool inference
    cli_ok_contains(
        &[
            "--md-view",
            "tables",
            "--sql",
            "SELECT Service, Port, Enabled FROM _ WHERE Enabled = true",
            md_s,
        ],
        None,
        &["api", "8080", "true"],
    );

    // fmt --to markdown --max-width wraps Markdown prose instead of rendering a sections GFM table
    let stdout = cli_ok(
        &["fmt", "--to", "markdown", "--max-width", "40", md_s],
        None,
    );
    assert!(stdout.contains("# Overview"), "got: {stdout}");
    assert!(
        !stdout.contains("| section_idx |"),
        "must not emit sections table: {stdout}"
    );

    // Lossless GFM table row insert (Last + header-only table creating SK_TABLE_BODY)
    let tbl_md = "| Name | Score |\n| --- | --- |\n| Alice | 10 |\n";
    let added = edit_str(tbl_md, FormatId::Markdown, |s| {
        s.ins_i(
            &[k("tables"), idx(0)],
            Position::Last,
            ValueSpec::Object(vec![
                (String::from("Name"), vstr("Bob")),
                (String::from("Score"), vstr("20")),
            ]),
        );
    });
    assert_eq!(
        added,
        "| Name | Score |\n| --- | --- |\n| Alice | 10 |\n| Bob | 20 |\n"
    );

    let hdr_only = "| Name | Score |\n| --- | --- |\n";
    let added_hdr = edit_str(hdr_only, FormatId::Markdown, |s| {
        s.ins_i(
            &[k("tables"), idx(0)],
            Position::Last,
            ValueSpec::Array(vec![vstr("Eve"), vstr("99")]),
        );
    });
    assert_eq!(added_hdr, "| Name | Score |\n| --- | --- |\n| Eve | 99 |\n");

    // HtmlBatchWriter via SQL -> --to html
    cli_ok_contains(
        &[
            "--md-view",
            "tables",
            "--sql",
            "SELECT Service, Port FROM _ ORDER BY Port",
            "--to",
            "html",
            md_s,
        ],
        None,
        &[
            "<table><thead><tr><th>Service</th><th>Port</th></tr></thead><tbody>",
            "<tr><td>api</td><td>8080</td></tr>",
            "</tbody></table>",
        ],
    );

    // RFC 7464 CLI SQL reads every record in the sequence.
    let rs_path = tmp.write(
        "events.json-seq",
        "\x1e{\"n\":1}\n\x1e{\"n\":2}\n\x1e{\"n\":3}\n",
    );
    cli_ok_contains(
        &[
            "--sql",
            "SELECT SUM(n) AS total FROM _",
            rs_path.to_str().unwrap(),
        ],
        None,
        &["6"],
    );
}

#[test]
fn commonmark_0312_and_gfm_spec_conformance_matrix() {
    use stury::formats::markdown::{MarkdownOptions, parse_markdown};

    let render = |md: &str| -> String {
        let opts = MarkdownOptions {
            frontmatter: false,
            ..MarkdownOptions::flat()
        };
        let (tape, facts) = parse_markdown(md.as_bytes(), &opts, &stury::host::NeverCancel)
            .unwrap_or_else(|e| panic!("parse failed for {md:?}: {e}"));
        let wo = crate::common::compact_write_opts();
        let out = (|| -> Result<Vec<u8>, stury::model::write::WriteError> {
            let mut __out = Vec::new();
            let mut __w = stury::formats::html::HtmlWriter::new(wo.clone())?;
            stury::model::write::FormatWriter::write_tree(
                &mut __w,
                &tape,
                facts.as_ref(),
                &mut __out,
            )?;
            stury::model::write::FormatWriter::finish(&mut __w, &mut __out)?;
            Ok(__out)
        })()
        .expect("write_html");
        String::from_utf8(out).expect("utf8")
    };

    // Representative CommonMark 0.31.2 + GFM 0.29 spec examples across all major sections.
    let cases: &[(&str, &str, &[&str])] = &[
        // Thematic breaks
        (
            "thematic_break_stars",
            "***\n---\n___\n",
            &["<hr>", "<hr>", "<hr>"],
        ),
        // ATX headings (levels 1-6, closing hashes)
        (
            "atx_headings",
            "# foo\n## bar ##\n###### baz\n",
            &["<h1>foo</h1>", "<h2>bar</h2>", "<h6>baz</h6>"],
        ),
        // Setext headings
        (
            "setext_headings",
            "Foo\n===\n\nBar\n---\n",
            &["<h1>Foo</h1>", "<h2>Bar</h2>"],
        ),
        // Indented code blocks
        (
            "indented_code",
            "    a simple\n      indented code block\n",
            &["<pre><code>a simple\n  indented code block\n</code></pre>"],
        ),
        // Fenced code blocks (backticks + tildes + info string)
        (
            "fenced_code_lang",
            "```rust\nfn main() {}\n```\n",
            &[
                "<pre><code class=\"language-rust\"",
                "fn main() {}\n</code></pre>",
            ],
        ),
        (
            "fenced_code_tilde",
            "~~~\n<tag>&amp;\n~~~\n",
            &["<pre><code>&lt;tag&gt;&amp;amp;\n</code></pre>"],
        ),
        // Block quotes (nested)
        (
            "blockquote_nested",
            "> # Foo\n> bar\n> > baz\n",
            &[
                "<blockquote>",
                "<h1>Foo</h1>",
                "<p>bar</p>",
                "<blockquote><p>baz</p></blockquote>",
            ],
        ),
        // Unordered & ordered lists
        (
            "unordered_list",
            "- a\n- b\n- c\n",
            &["<ul>", "<li>a</li>", "<li>b</li>", "<li>c</li>", "</ul>"],
        ),
        (
            "ordered_list_start",
            "3. three\n4. four\n",
            &[
                "<ol start=\"3\">",
                "<li>three</li>",
                "<li>four</li>",
                "</ol>",
            ],
        ),
        // Backslash escapes & HTML entities
        (
            "escapes_and_entities",
            "\\*not em\\* &amp; &copy; &#35;\n",
            &["*not em*", "&amp;", "©", "#"],
        ),
        // Code spans
        (
            "code_spans",
            "Use `` `code` `` here.\n",
            &["<code>`code`</code>"],
        ),
        // Emphasis & strong emphasis
        (
            "emphasis_strong",
            "*em* **strong** ***both***\n",
            &[
                "<em>em</em>",
                "<strong>strong</strong>",
                "<em><strong>both</strong></em>",
            ],
        ),
        // Inline links & reference links & images
        (
            "inline_link",
            "[stury](https://example.com \"Title\")\n",
            &["<a href=\"https://example.com\" title=\"Title\">stury</a>"],
        ),
        (
            "ref_link",
            "[foo][bar]\n\n[bar]: /url \"title\"\n",
            &["<a href=\"/url\" title=\"title\">foo</a>"],
        ),
        (
            "image",
            "![alt text](/img.png \"pic\")\n",
            &["<img src=\"/img.png\" alt=\"alt text\" title=\"pic\">"],
        ),
        // Autolinks
        (
            "autolink_url",
            "<https://example.com/a?b=1>\n",
            &["<a href=\"https://example.com/a?b=1\">https://example.com/a?b=1</a>"],
        ),
        // Hard line break
        ("hard_break", "foo\\\nbar\n", &["<p>foo<br>bar</p>"]),
        // GFM tables with alignment
        (
            "gfm_table",
            "| L | C | R |\n| :--- | :---: | ---: |\n| 1 | 2 | 3 |\n",
            &[
                "<table>",
                "<thead>",
                "<th align=\"left\">L</th>",
                "<th align=\"center\">C</th>",
                "<th align=\"right\">R</th>",
                "<tbody>",
                "<td align=\"left\">1</td>",
                "<td align=\"center\">2</td>",
                "<td align=\"right\">3</td>",
            ],
        ),
        // GFM strikethrough
        (
            "gfm_strikethrough",
            "~~deleted~~\n",
            &["<del>deleted</del>"],
        ),
        // GFM task list items
        (
            "gfm_task_list",
            "- [x] done\n- [ ] todo\n",
            &["type=\"checkbox\"", "checked", "done", "todo"],
        ),
        // GFM extended autolink
        (
            "gfm_ext_autolink",
            "Visit https://example.org/docs today.\n",
            &["<a href=\"https://example.org/docs\">https://example.org/docs</a>"],
        ),
    ];

    for &(name, md, needles) in cases {
        let html = render(md);
        for &needle in needles {
            assert!(
                html.contains(needle),
                "CommonMark/GFM case `{name}` missing `{needle}` in rendered HTML:\n{html}"
            );
        }
    }
}
