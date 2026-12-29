//! Cross-layer integration tests for `FormatId::Markdown` (`MARKUP_TREE` + `TreeFacts`).

use stury::formats::detect::sniff_bytes;
use stury::formats::markdown::{parse_markdown, write_markdown};
use stury::model::format::FormatId;
use stury::model::write::{FactsPolicy, WriteOptions};

#[test]
fn markdown_to_html_and_html_to_markdown() {
    #[cfg(feature = "fmt-html")]
    {
        let md =
            "# Hello\n\nA [link](https://example.com) and `code`.\n\n```rust\nfn f() {}\n```\n";
        let (tape, facts) = parse_markdown(md.as_bytes()).unwrap();
        let html =
            stury::formats::html::write_html(&tape, facts.as_ref(), &WriteOptions::default())
                .unwrap();
        let html_s = String::from_utf8(html).unwrap();
        assert!(
            html_s.contains("<section id=\"hello\" data-level=\"1\" data-title=\"Hello\">"),
            "{html_s}"
        );
        assert!(html_s.contains("<h1 id=\"hello\">Hello</h1>"), "{html_s}");
        assert!(
            html_s.contains("<a href=\"https://example.com\">link</a>"),
            "{html_s}"
        );
        assert!(
            html_s.contains("class=\"language-rust\"") && html_s.contains("data-lang=\"rust\""),
            "{html_s}"
        );

        let (flat_tape, flat_facts) = stury::formats::markdown::parse_markdown_with_options(
            md.as_bytes(),
            &stury::formats::markdown::MarkdownOptions::flat(),
            &stury::host::NeverCancel,
        )
        .unwrap();
        let flat_html = String::from_utf8(
            stury::formats::html::write_html(
                &flat_tape,
                flat_facts.as_ref(),
                &WriteOptions::default(),
            )
            .unwrap(),
        )
        .unwrap();
        assert!(flat_html.contains("<h1>Hello</h1>"), "{flat_html}");
        assert!(!flat_html.contains("<section"), "{flat_html}");

        let (htape, hfacts) = stury::formats::html::parse_html(
            b"<html><body><h2>Sub</h2><p>Hi <strong>all</strong>!</p><ul><li>One</li><li>Two</li></ul></body></html>",
        )
        .unwrap();
        let md_out = write_markdown(&htape, hfacts.as_ref(), &WriteOptions::default()).unwrap();
        let md_s = String::from_utf8(md_out).unwrap();
        assert!(md_s.contains("## Sub"), "{md_s}");
        assert!(md_s.contains("Hi **all**!"), "{md_s}");
        assert!(md_s.contains("- One\n- Two"), "{md_s}");
    }
}

#[test]
fn structured_json_and_batch_writer_emit_gfm_tables() {
    #[cfg(feature = "fmt-json")]
    {
        let json = br#"[{"name":"a|b","note":"line1\nline2"},{"name":"c","note":"ok"}]"#;
        let tape = stury::formats::json::build(json).unwrap();
        let out = write_markdown(&tape, None, &WriteOptions::default()).unwrap();
        let s = String::from_utf8(out).unwrap();
        assert!(s.contains("| name | note |"), "{s}");
        assert!(s.contains("| --- | --- |"), "{s}");
        assert!(s.contains("| a\\|b | line1<br>line2 |"), "{s}");
        assert!(s.contains("| c | ok |"), "{s}");

        // Object root renders as single-row GFM table (no magic key-name heuristics).
        let obj = br#"{"title":"fake","body":"still a table"}"#;
        let otape = stury::formats::json::build(obj).unwrap();
        let oout =
            String::from_utf8(write_markdown(&otape, None, &WriteOptions::default()).unwrap())
                .unwrap();
        assert!(oout.contains("| title | body |"), "{oout}");
        assert!(oout.contains("| fake | still a table |"), "{oout}");
    }

    #[cfg(feature = "fmt-csv")]
    {
        use stury::model::write::FormatBatchWriter;
        let (schema, batches) = stury::formats::csv::read_csv_batches(
            b"k,v\na|b,1\nc,2\n",
            stury::formats::csv::CsvOptions::default(),
            None,
            Vec::new(),
            &stury::host::InlineExecutor,
            &stury::host::NeverCancel,
        )
        .unwrap();
        let mut bw =
            stury::formats::markdown::MarkdownBatchWriter::new(WriteOptions::default()).unwrap();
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
        let s = String::from_utf8(out).unwrap();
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
        let (tape, _) = parse_markdown(md.as_bytes()).unwrap();
        let nopts = stury::engine::nav::NavOptions::default();

        let node_len = |v: stury::engine::nav::NavValue| match v {
            stury::engine::nav::NavValue::NodeSet(ns) => ns.len(),
            other => panic!("expected NodeSet, got {other:?}"),
        };

        let css_h2 = stury::lang::css::compile("h2").unwrap();
        let r = stury::engine::nav::eval_plan(&tape, &css_h2, &nopts).unwrap();
        assert_eq!(node_len(r.value), 1);

        let css_td = stury::lang::css::compile("table tbody tr td").unwrap();
        let r = stury::engine::nav::eval_plan(&tape, &css_td, &nopts).unwrap();
        assert_eq!(node_len(r.value), 2);

        let css_code = stury::lang::css::compile("pre > code.language-rust").unwrap();
        let r = stury::engine::nav::eval_plan(&tape, &css_code, &nopts).unwrap();
        assert_eq!(node_len(r.value), 1);

        let css_link = stury::lang::css::compile("a[href]").unwrap();
        let r = stury::engine::nav::eval_plan(&tape, &css_link, &nopts).unwrap();
        assert_eq!(node_len(r.value), 1);

        let xp_h1 = stury::lang::xpath::compile("//h1").unwrap();
        let r = stury::engine::nav::eval_plan(&tape, &xp_h1, &nopts).unwrap();
        assert_eq!(node_len(r.value), 1);

        let xp_href = stury::lang::xpath::compile("//a/@href").unwrap();
        let r = stury::engine::nav::eval_plan(&tape, &xp_href, &nopts).unwrap();
        assert_eq!(node_len(r.value), 1);

        let xp_fm = stury::lang::xpath::compile("//frontmatter[@lang='yaml']").unwrap();
        let r = stury::engine::nav::eval_plan(&tape, &xp_fm, &nopts).unwrap();
        assert_eq!(node_len(r.value), 1);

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
    let (tape, facts) = parse_markdown(md.as_bytes()).unwrap();
    let strict_opts = WriteOptions {
        facts_policy: FactsPolicy::Refuse,
        ..Default::default()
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
    assert_eq!(
        sniff_bytes(b"# Title\n\nSee [docs](https://example.com) for details.\n").format,
        Some(FormatId::Markdown)
    );
    assert_eq!(
        sniff_bytes(b"---\ntitle: Hi\n---\n\n# Heading\n\nBody text.\n").format,
        Some(FormatId::Markdown)
    );
    assert_eq!(
        sniff_bytes(b"---\ntitle: Hi\n---\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n").format,
        Some(FormatId::Markdown)
    );
    assert_eq!(
        sniff_bytes(b"| a | b |\n| --- | --- |\n| 1 | 2 |\n").format,
        Some(FormatId::Markdown)
    );
    assert_eq!(
        sniff_bytes(b"# Guide\n\n```rust\nfn main() {}\n```\n").format,
        Some(FormatId::Markdown)
    );

    assert_ne!(
        sniff_bytes(b"---\nfoo: bar\nbaz: 1\n").format,
        Some(FormatId::Markdown)
    );
    assert_eq!(
        sniff_bytes(b"---\nfoo: bar\nbaz: 1\n").format,
        Some(FormatId::Yaml)
    );
    assert_ne!(
        sniff_bytes(b"---\nfoo: bar\n---\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"+++\nfoo = 1\nbar = \"x\"\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"#!/bin/bash\n# Install\necho hello\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"# Setup\nexport FOO=bar\necho $FOO\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"resource \"a\" \"b\" {\n  name = \"x\"\n}\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"[section]\nkey = value\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"app.name=stury\napp.port=8080\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"level=info msg=\"started\" port=8080\n").format,
        Some(FormatId::Markdown)
    );

    // Non-collisions: multi-doc YAML, commented TOML/YAML config, code `arr[0](x)`, adversarial `](`.
    assert_ne!(
        sniff_bytes(b"---\na: 1\n---\n- hello world\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"---\na: 1\n---\n# doc 2\nb: 2\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"---\na: 1\n---\nhello\n---\nb: 2\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"# H1\n## H2\na = 1\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"# Config\n## Server\nhost: localhost\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"# Note\narr[0](x)\n").format,
        Some(FormatId::Markdown)
    );
    assert_ne!(
        sniff_bytes(b"# Script\nimport os\ndef main():\n    pass\n").format,
        Some(FormatId::Markdown)
    );
    let many_links = format!("{})", "](".repeat(30_000));
    assert_ne!(
        sniff_bytes(many_links.as_bytes()).format,
        Some(FormatId::Markdown)
    );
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
        let (ht, hf) = stury::formats::html::parse_html(html).unwrap();
        let md =
            String::from_utf8(write_markdown(&ht, hf.as_ref(), &WriteOptions::default()).unwrap())
                .unwrap();
        assert!(md.contains("| a | b |\n| --- | --- |\n| 1 | 2 |"), "{md}");
        assert!(md.contains("18446744073709551615. max"), "{md}");
        assert!(md.contains("18446744073709551615. clamped"), "{md}");
        assert!(md.contains("<https://example.com/a b>"), "{md}");
        assert!(md.contains("\"say \\\"hi\\\"\""), "{md}");
        assert!(md.contains("![a\\]b](<x).png> \"t\\\"1\")"), "{md}");
        assert!(md.contains("<https://example.com/a \\>b>"), "{md}");
        assert!(md.contains("<https://example.com/a%0Ab>"), "{md}");

        // Roundtrip `<a href="...a >b">` and `<a href="...a%0Ab">` back through `parse_markdown`.
        let (rt, _) = parse_markdown(md.as_bytes()).unwrap();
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
        let jt = stury::formats::json::build(json).unwrap();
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
        use stury::model::write::FormatBatchWriter;
        let (schema, mut batches) = stury::formats::csv::read_csv_batches(
            b"k,v\n<script>,1\nskip,2\nkeep|me,3\n",
            stury::formats::csv::CsvOptions::default(),
            None,
            Vec::new(),
            &stury::host::InlineExecutor,
            &stury::host::NeverCancel,
        )
        .unwrap();
        // Filter via SelectionVector selecting rows 0 and 2.
        batches[0].sel = Some(vec![0, 2]);
        let opts = WriteOptions {
            write_header: false,
            ..Default::default()
        };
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
        let s = String::from_utf8(out).unwrap();
        assert!(!s.contains("| --- |"), "header should be omitted: {s}");
        assert!(!s.contains("skip"), "selection vector ignored: {s}");
        assert!(s.contains("&lt;script&gt;"), "HTML not escaped: {s}");
        assert!(s.contains("keep\\|me"), "pipe not escaped: {s}");
    }
}

#[cfg(feature = "cli")]
#[test]
fn cli_markdown_e2e_fmt_inspect_strict_and_from() {
    use std::process::Command;
    let bin = env!("CARGO_BIN_EXE_stury");
    let dir = std::env::temp_dir().join(format!("stury_md_e2e_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let html = dir.join("doc.html");
    let md = dir.join("doc.md");
    let json = dir.join("data.json");
    std::fs::write(
        &html,
        "<html><body><h1>Title</h1><p>Visit <a href=\"https://example.com\">site</a>.</p></body></html>\n",
    )
    .unwrap();
    std::fs::write(
        &md,
        "---\ntitle: Demo\n---\n\n# One\n\n## Two\n\n```rust\nfn main() {}\n```\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n",
    )
    .unwrap();
    std::fs::write(
        &json,
        r#"[{"name":"ada","note":"a very long description that should wrap or truncate"}]"#,
    )
    .unwrap();

    // fmt doc.html --to markdown
    let out = Command::new(bin)
        .args(["fmt", html.to_str().unwrap(), "--to", "markdown"])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8(out.stdout).unwrap();
    assert!(
        s.contains("# Title") && s.contains("[site](https://example.com)"),
        "{s}"
    );

    // fmt data.json --to markdown --max-width 36
    let out = Command::new(bin)
        .args([
            "fmt",
            json.to_str().unwrap(),
            "--to",
            "markdown",
            "--max-width",
            "36",
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8(out.stdout).unwrap();
    assert!(s.contains("| name") && s.contains('…'), "{s}");

    // fmt doc.md --facts-policy strict
    let out = Command::new(bin)
        .args(["fmt", md.to_str().unwrap(), "--facts-policy", "strict"])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8(out.stdout).unwrap();
    assert!(
        s.contains("---\ntitle: Demo\n---") && s.contains("```rust"),
        "{s}"
    );

    // inspect doc.md
    let out = Command::new(bin)
        .args(["inspect", md.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8(out.stdout).unwrap();
    assert!(
        s.contains("\"format\": \"markdown\"") && s.contains("\"frontmatter\": \"yaml\""),
        "{s}"
    );
    assert!(s.contains("\"tables\": 1") && s.contains("\"rust\""), "{s}");

    // --from markdown (explicit) + stdin sniff
    let out = Command::new(bin)
        .args([
            "--from",
            "markdown",
            "--css",
            "pre > code.language-rust",
            md.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8(out.stdout).unwrap();
    assert!(s.contains("fn main() {}"), "{s}");

    // .md auto-detect with --css
    let out = Command::new(bin)
        .args(["--css", "h2", md.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8(out.stdout).unwrap();
    assert!(s.contains("Two"), "{s}");

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn hard_break_roundtrip_escapes_links_entities_refs_and_blocks() {
    use stury::model::NodeKind;
    use stury::model::write::FormatBatchWriter;

    // 1. Two-space `<br>` hard break preserved across parse and roundtrip.
    let hb = "line one  \nline two\n";
    let (ht, hf) = parse_markdown(hb.as_bytes()).unwrap();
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
    let (et, ef) = parse_markdown(esc.as_bytes()).unwrap();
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
    let (lt, _) = parse_markdown(links.as_bytes()).unwrap();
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
    let (rt_tape, _) = parse_markdown(rich.as_bytes()).unwrap();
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
    let (bt, _) = parse_markdown(blocks.as_bytes()).unwrap();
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
        )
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
        let (schema, batches) = stury::formats::csv::read_csv_batches(
            b"z,a\n1,2\n",
            stury::formats::csv::CsvOptions::default(),
            None,
            Vec::new(),
            &stury::host::InlineExecutor,
            &stury::host::NeverCancel,
        )
        .unwrap();
        let mut bw = stury::formats::markdown::MarkdownBatchWriter::new(WriteOptions {
            sort_keys: true,
            ..Default::default()
        })
        .unwrap();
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
        let s = String::from_utf8(out).unwrap();
        assert_eq!(s, "| a | z |\n| --- | --- |\n| 2 | 1 |\n");
    }
}

#[test]
fn multi_root_document_contract_across_all_formats_diff_serde_and_validation() {
    let md = b"---\ntitle: Multi\n---\n\n# First\n\nAlpha <kbd>K</kbd>.\n\n# Second\n\nBeta.\n";

    // 1. DocElemRoots classification.
    let (tape, facts) = parse_markdown(md).unwrap();
    assert_eq!(tape.doc_element_roots(0), stury::model::DocElemRoots::Multi);

    let wo = WriteOptions::default();

    // 2. JSON conversion preserves frontmatter AND both sections.
    #[cfg(feature = "fmt-json")]
    {
        let json = stury::convert(md, FormatId::Markdown, FormatId::Json, &wo).unwrap();
        let js = String::from_utf8(json).unwrap();
        assert!(js.contains("\"frontmatter\""), "{js}");
        assert!(js.contains("\"section\""), "{js}");
        assert!(js.contains("Alpha") && js.contains("Beta"), "{js}");
    }

    // 3. YAML conversion preserves frontmatter AND both sections.
    #[cfg(feature = "fmt-yaml")]
    {
        let yaml = stury::convert(md, FormatId::Markdown, FormatId::Yaml, &wo).unwrap();
        let ys = String::from_utf8(yaml).unwrap();
        assert!(
            ys.contains("frontmatter:") && ys.contains("section:"),
            "{ys}"
        );
        assert!(ys.contains("Alpha") && ys.contains("Beta"), "{ys}");
    }

    // 4. CBOR & MsgPack preserve all top-level elements.
    #[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
    {
        for bin_fmt in [FormatId::Cbor, FormatId::MsgPack] {
            let bin = stury::convert(md, FormatId::Markdown, bin_fmt, &wo).unwrap();
            let back = stury::convert(&bin, bin_fmt, FormatId::Json, &wo).unwrap();
            let bs = String::from_utf8(back).unwrap();
            assert!(
                bs.contains("frontmatter") && bs.contains("Alpha") && bs.contains("Beta"),
                "{bin_fmt:?}: {bs}"
            );
        }
    }

    // 5. XML: Markdown -> XML auto-wraps in `<document>`, while direct XmlWriter default refuses.
    #[cfg(feature = "fmt-xml")]
    {
        let xml = stury::convert(md, FormatId::Markdown, FormatId::Xml, &wo).unwrap();
        let xs = String::from_utf8(xml).unwrap();
        assert!(
            xs.contains("<document>") && xs.contains("</document>"),
            "{xs}"
        );
        assert!(xs.contains("<frontmatter") && xs.contains("Beta"), "{xs}");

        use stury::model::write::FormatWriter;
        let mut xw = stury::formats::xml::XmlWriter::new(WriteOptions::default()).unwrap();
        let mut xout = Vec::new();
        assert!(xw.write_tree(&tape, facts.as_ref(), &mut xout).is_err());
    }

    // 6. HTML: strips non-HTML-ns `<frontmatter>` with `FactMask::FRONTMATTER` reported,
    //    passes `IS_RAW_HTML` verbatim, and preserves real HTML5 `<frontmatter>`.
    #[cfg(feature = "fmt-html")]
    {
        let ro = stury::ReadOptions::default();
        let (html, dropped) = stury::convert_with_read_options_report(
            md,
            FormatId::Markdown,
            FormatId::Html,
            &ro,
            &wo,
        )
        .unwrap();
        let hs = String::from_utf8(html).unwrap();
        assert!(!hs.contains("<frontmatter"), "{hs}");
        assert!(
            hs.contains("<kbd>K</kbd>"),
            "raw HTML escaped in HTML output: {hs}"
        );
        assert!(dropped.contains(stury::model::facts::FactMask::FRONTMATTER));

        // Strict facts policy refuses MD -> HTML with frontmatter.
        let strict = WriteOptions {
            facts_policy: FactsPolicy::Refuse,
            ..Default::default()
        };
        assert!(
            stury::convert_with_read_options_report(
                md,
                FormatId::Markdown,
                FormatId::Html,
                &ro,
                &strict,
            )
            .is_err()
        );

        // Real HTML5 `<frontmatter>` (parsed by `parse_html`, has `IS_HTML_NS`) is NOT stripped.
        let (ht, hf) = stury::formats::html::parse_html(
            b"<html><body><frontmatter>keep</frontmatter></body></html>",
        )
        .unwrap();
        let hout = String::from_utf8(
            stury::formats::html::write_html(&ht, hf.as_ref(), &WriteOptions::default()).unwrap(),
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
            let h_short = stury::convert(src, FormatId::Markdown, FormatId::Html, &wo).unwrap();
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
        let ops = stury::diff(
            md,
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
        let de = stury::serde_bridge::from_tape::<MultiDocSummary>(&tape).unwrap();
        assert!(de.has_frontmatter);
        assert_eq!(de.section_count, 2);
    }

    // 8b. typed_model `tape_to_compact_json` walks multi-root Document preserving all sections.
    {
        let compact = stury::model::typed_model::tape_to_compact_json(&tape);
        assert!(
            compact.contains("\"frontmatter\"")
                && compact.contains("\"section\":[")
                && compact.contains("Alpha")
                && compact.contains("Beta"),
            "{compact}"
        );
    }

    // 9. validate_bytes with max_nodes cap strictly enforces NodeLimitExceeded.
    let capped = stury::ReadOptions {
        max_nodes: Some(5),
        ..Default::default()
    };
    assert!(stury::validate_with_options(md, FormatId::Markdown, &capped).is_err());

    // 10. Markdown -> CSV via streaming MarkdownTableSource (with parsed JSON frontmatter).
    #[cfg(all(feature = "fmt-csv", feature = "fmt-yaml"))]
    {
        let csv = stury::convert(md, FormatId::Markdown, FormatId::Csv, &wo).unwrap();
        let cs = String::from_utf8(csv).unwrap();
        assert!(
            cs.contains("section_idx,level,slug,heading,heading_path"),
            "{cs}"
        );
        assert!(
            cs.contains("first,First") && cs.contains("second,Second"),
            "{cs}"
        );
        assert!(
            cs.contains("\"title\""),
            "expected parsed JSON frontmatter: {cs}"
        );
    }
}

#[test]
fn raw_html_only_markdown_doc_diff_and_conversions() {
    let md_a = b"<div>a</div>\n";
    let md_b = b"<div>b</div>\n";
    let (tape_a, _) = parse_markdown(md_a).unwrap();
    let (tape_b, _) = parse_markdown(md_b).unwrap();
    assert_eq!(
        tape_a.doc_element_roots(0),
        stury::model::DocElemRoots::Multi
    );
    assert_eq!(
        tape_b.doc_element_roots(0),
        stury::model::DocElemRoots::Multi
    );

    let wo = WriteOptions::default();

    #[cfg(feature = "fmt-json")]
    {
        let ja = String::from_utf8(
            stury::convert(md_a, FormatId::Markdown, FormatId::Json, &wo).unwrap(),
        )
        .unwrap();
        let jb = String::from_utf8(
            stury::convert(md_b, FormatId::Markdown, FormatId::Json, &wo).unwrap(),
        )
        .unwrap();
        assert_eq!(ja, "\"<div>a</div>\"\n");
        assert_eq!(jb, "\"<div>b</div>\"\n");
        assert_ne!(ja, jb);
    }

    #[cfg(feature = "fmt-yaml")]
    {
        let ya = String::from_utf8(
            stury::convert(md_a, FormatId::Markdown, FormatId::Yaml, &wo).unwrap(),
        )
        .unwrap();
        let yb = String::from_utf8(
            stury::convert(md_b, FormatId::Markdown, FormatId::Yaml, &wo).unwrap(),
        )
        .unwrap();
        assert!(ya.contains("<div>a</div>"), "{ya:?}");
        assert!(yb.contains("<div>b</div>"), "{yb:?}");
        assert_ne!(ya, yb);
    }

    #[cfg(all(feature = "fmt-binary", feature = "fmt-json"))]
    {
        for bin_fmt in [FormatId::Cbor, FormatId::MsgPack] {
            let ba = stury::convert(md_a, FormatId::Markdown, bin_fmt, &wo).unwrap();
            let bb = stury::convert(md_b, FormatId::Markdown, bin_fmt, &wo).unwrap();
            assert_ne!(ba, bb, "{bin_fmt:?}");
            let back =
                String::from_utf8(stury::convert(&ba, bin_fmt, FormatId::Json, &wo).unwrap())
                    .unwrap();
            assert_eq!(back, "\"<div>a</div>\"\n", "{bin_fmt:?}");
        }
    }

    #[cfg(feature = "query-core")]
    {
        let ops = stury::diff(
            md_a,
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
        let s: String = stury::serde_bridge::from_tape(&tape_a).unwrap();
        assert_eq!(s, "<div>a</div>");
    }

    assert_eq!(
        stury::model::typed_model::tape_to_compact_json(&tape_a),
        "\"<div>a</div>\""
    );
}

#[test]
fn outline_tape_preserves_all_roots_of_multiroot_markdown_document() {
    let md = b"---\ntitle: Spec\n---\n\n# First\nPara 1\n\n# Second\nPara 2\n";
    let (tape, _) = parse_markdown(md).unwrap();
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
