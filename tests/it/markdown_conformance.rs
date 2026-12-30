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
        let opts = {
            let mut __o = WriteOptions::default();
            __o.write_header = false;
            __o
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
        use stury::model::write::FormatBatchWriter;
        let (schema, batches) = stury::formats::csv::read_csv_batches(
            b"z,a\n1,2\n",
            stury::formats::csv::CsvOptions::default(),
            None,
            Vec::new(),
            &stury::host::InlineExecutor,
            &stury::host::NeverCancel,
        )
        .unwrap();
        let mut bw = stury::formats::markdown::MarkdownBatchWriter::new({
            let mut __o = WriteOptions::default();
            __o.sort_keys = true;
            __o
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
    let _ = (&facts, &wo);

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
        let strict = {
            let mut __o = WriteOptions::default();
            __o.facts_policy = FactsPolicy::Refuse;
            __o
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
    let capped = {
        let mut __o = stury::ReadOptions::default();
        __o.max_nodes = Some(5);
        __o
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
    let _ = &wo;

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
    stury::formats::json::validate(js.as_bytes()).expect("valid markdown outline json");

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
    assert!(rtxt.contains("fm: {"), "expected fm digest:\n{rtxt}");
    assert!(
        rtxt.contains("code:1(rust)"),
        "expected Tier 2 code:\n{rtxt}"
    );
    assert!(rtxt.contains("tbl:1(2x2)"), "expected Tier 2 tbl:\n{rtxt}");
    assert!(rtxt.contains("tasks:1/2"), "expected Tier 2 tasks:\n{rtxt}");
    assert!(
        rtxt.contains("cols:[Field,Type]"),
        "expected Tier 3 cols:\n{rtxt}"
    );

    let rjs = rrep.render_json(&rich_opts);
    assert!(rjs.contains("\"view\":\"outline\""), "{rjs}");
    assert!(rjs.contains("\"used_bytes\":"), "{rjs}");
    assert!(rjs.contains("\"budget_bytes\":4096"), "{rjs}");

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
    use stury::engine::nav::{NavOptions, NavValue, eval_plan};
    use stury::formats::markdown::{MarkdownWriteOptions, write_markdown_matches};
    use stury::lang::css;

    let md = b"# Alpha\nOuter text.\n\n## Child\nInner text.\n\n| Name | Role |\n| :--- | ---: |\n| Alice | Admin |\n| Bob | User |\n";
    let (tape, facts) = parse_markdown(md).unwrap();

    // Subsumption dedup: matching both outer <section> and nested <section> emits outer once.
    let plan = css::compile("section").unwrap();
    let NavValue::NodeSet(handles) = eval_plan(&tape, &plan, &NavOptions::default())
        .unwrap()
        .value
    else {
        panic!("expected nodeset");
    };
    assert_eq!(handles.len(), 2);
    let mut out = Vec::new();
    write_markdown_matches(
        &tape,
        &handles,
        facts.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut out,
    )
    .unwrap();
    let s = String::from_utf8(out).unwrap();
    assert_eq!(
        s.matches("## Child").count(),
        1,
        "subsumed child duplicated:\n{s}"
    );

    // Standalone <tr> match automatically prepends <thead> + alignment separator row.
    let tr_plan = css::compile("tbody tr:contains(\"Bob\")").unwrap();
    let NavValue::NodeSet(tr_handles) = eval_plan(&tape, &tr_plan, &NavOptions::default())
        .unwrap()
        .value
    else {
        panic!("expected nodeset");
    };
    assert_eq!(tr_handles.len(), 1);
    let mut tr_out = Vec::new();
    write_markdown_matches(
        &tape,
        &tr_handles,
        facts.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut tr_out,
    )
    .unwrap();
    let ts = String::from_utf8(tr_out).unwrap();
    assert!(ts.contains("| Name | Role |"), "missing header:\n{ts}");
    assert!(ts.contains("| :--- | ---: |"), "missing align sep:\n{ts}");
    assert!(ts.contains("| Bob | User |"), "missing row:\n{ts}");
    assert!(!ts.contains("Alice"), "unexpected sibling row:\n{ts}");
}

#[test]
fn markdown_structural_chunker_leaf_isolation_and_table_split() {
    use stury::formats::markdown::{
        BM25F_FIELD_B, BM25F_FIELD_WEIGHTS, BM25F_K1, FIELD_CODE_IDENTIFIERS, FIELD_DOC_TITLE,
        FIELD_FRONTMATTER_TAGS, FIELD_HEADING_BREADCRUMB, FIELD_LINK_ANCHORS, FIELD_PROSE_BODY,
        FIELD_SECTION_HEADING, FIELD_TABLE_HEADERS_CELLS, chunk_markdown_bytes_with_limit,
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

    let chunks = chunk_markdown_bytes_with_limit(md.as_bytes(), 220).unwrap();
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
        chunk_markdown_bytes_with_limit,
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
    let chunks = chunk_markdown_bytes(json_fm_md.as_bytes()).unwrap();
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
    assert!(txt.contains("fm: {"), "{txt}");
    assert!(txt.contains("tags:list[2]"), "{txt}");
    assert!(txt.contains("meta:map[2]"), "{txt}");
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
    let bom_chunks = chunk_markdown_bytes(bom_md.as_bytes()).unwrap();
    assert_eq!(bom_chunks.len(), 1);
    assert_eq!(bom_chunks[0].slug, "_preamble");
    assert_eq!(bom_chunks[0].chunk_byte_start, 3);
    assert!(bom_chunks[0].fields[FIELD_PROSE_BODY].contains("Hello BOM"));

    // Backtick fence rule: ```lang`extra is NOT a code fence per CommonMark §4.5.
    let bt_md = "# Test\n```rust`inline\nnot code\n```\n";
    let bt_chunks = chunk_markdown_bytes(bt_md.as_bytes()).unwrap();
    assert!(
        bt_chunks[0].fields[FIELD_PROSE_BODY].contains("not code"),
        "expected prose, got {:?}",
        bt_chunks[0].fields
    );

    // Setext multi-line heading sets body_line_start after heading underline.
    let setext_md = "Title Line 1\nTitle Line 2\n============\nBody paragraph.\n";
    let sx_chunks = chunk_markdown_bytes(setext_md.as_bytes()).unwrap();
    assert_eq!(sx_chunks[0].section_line_start, 1);
    assert_eq!(sx_chunks[0].chunk_line_start, 4);

    // CRLF table split preserves exact byte offsets.
    let mut crlf_md = String::from("# T\r\n| K | V |\r\n| --- | --- |\r\n");
    for i in 0..8 {
        crlf_md.push_str(&format!("| k{i} | value_{i:02} |\r\n"));
    }
    let crlf_chunks = chunk_markdown_bytes_with_limit(crlf_md.as_bytes(), 60).unwrap();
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
    let bomb_chunks = chunk_markdown_bytes_with_limit(bomb_md.as_bytes(), 120).unwrap();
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
    assert!(md_txt.contains("# Top"), "{md_txt}");
    assert!(
        md_txt.contains("## ShallowSecond"),
        "skipped H3 before H2 must not hide H2:\n{md_txt}"
    );
    assert!(!md_txt.contains("### DeepFirst"), "{md_txt}");
}

#[cfg(feature = "query-nav")]
#[test]
fn markdown_write_matches_header_dedup_inlines_and_scalars() {
    use stury::engine::nav::{NavOptions, NavValue, eval_plan};
    use stury::formats::markdown::{MarkdownWriteOptions, write_markdown_matches};
    use stury::lang::css;

    let md = b"# Doc\n\nSee [link](https://example.com) and `code_tok`.\n\n| A | B |\n| --- | --- |\n| 1 |\n| 2 | 3 |\n";
    let (tape, facts) = parse_markdown(md).unwrap();

    // `thead tr` emits header + separator once, without duplicating header row as a body row.
    let th_plan = css::compile("thead tr").unwrap();
    let NavValue::NodeSet(th_h) = eval_plan(&tape, &th_plan, &NavOptions::default())
        .unwrap()
        .value
    else {
        panic!("expected nodeset");
    };
    let mut out = Vec::new();
    write_markdown_matches(
        &tape,
        &th_h,
        facts.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut out,
    )
    .unwrap();
    let th_s = String::from_utf8(out).unwrap();
    assert_eq!(th_s.matches("| A | B |").count(), 1, "dup header:\n{th_s}");

    // `tr` emits header once and pads short body rows to header width.
    let tr_plan = css::compile("tr").unwrap();
    let NavValue::NodeSet(tr_h) = eval_plan(&tape, &tr_plan, &NavOptions::default())
        .unwrap()
        .value
    else {
        panic!("expected nodeset");
    };
    let mut out = Vec::new();
    write_markdown_matches(
        &tape,
        &tr_h,
        facts.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut out,
    )
    .unwrap();
    let tr_s = String::from_utf8(out).unwrap();
    assert_eq!(tr_s.matches("| A | B |").count(), 1, "dup header:\n{tr_s}");
    assert!(tr_s.contains("| 1 |  |"), "expected padded row:\n{tr_s}");
    assert!(tr_s.contains("| 2 | 3 |"), "{tr_s}");

    // Inline matches `a` and `code` render Markdown syntax instead of empty output.
    let a_plan = css::compile("a").unwrap();
    let NavValue::NodeSet(a_h) = eval_plan(&tape, &a_plan, &NavOptions::default())
        .unwrap()
        .value
    else {
        panic!("expected nodeset");
    };
    let mut out = Vec::new();
    write_markdown_matches(
        &tape,
        &a_h,
        facts.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut out,
    )
    .unwrap();
    let a_s = String::from_utf8(out).unwrap();
    assert!(a_s.contains("[link](https://example.com)"), "{a_s}");

    let c_plan = css::compile("code").unwrap();
    let NavValue::NodeSet(c_h) = eval_plan(&tape, &c_plan, &NavOptions::default())
        .unwrap()
        .value
    else {
        panic!("expected nodeset");
    };
    let mut out = Vec::new();
    write_markdown_matches(
        &tape,
        &c_h,
        facts.as_ref(),
        &MarkdownWriteOptions::default(),
        &mut out,
    )
    .unwrap();
    let c_s = String::from_utf8(out).unwrap();
    assert!(c_s.contains("`code_tok`"), "{c_s}");

    // JSON scalar/object node matches emit output instead of silently dropping to 0 bytes.
    #[cfg(feature = "fmt-json")]
    {
        use stury::formats::json;
        use stury::lang::jsonpath;

        let jtape = json::build(br#"{"a": "hello", "b": {"x": 1}}"#).unwrap();
        let jp = jsonpath::compile("$.a").unwrap();
        let NavValue::NodeSet(jh) = eval_plan(&jtape, &jp, &NavOptions::default())
            .unwrap()
            .value
        else {
            panic!("expected nodeset");
        };
        let mut out = Vec::new();
        write_markdown_matches(
            &jtape,
            &jh,
            None,
            &MarkdownWriteOptions::default(),
            &mut out,
        )
        .unwrap();
        assert_eq!(String::from_utf8(out).unwrap(), "hello\n");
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
    let br_chunks = chunk_markdown_bytes(bomb_br.as_bytes()).unwrap();
    assert!(
        br_chunks[0].fields[FIELD_LINK_ANCHORS].is_empty(),
        "expected empty anchors for unclosed brackets"
    );

    let bomb_pa = format!("# Links\n{}] (\n", "[".repeat(50_000));
    let pa_chunks = chunk_markdown_bytes(bomb_pa.as_bytes()).unwrap();
    assert!(pa_chunks[0].fields[FIELD_LINK_ANCHORS].is_empty());

    let bomb_pa2 = format!("# Links\n{}](", "[".repeat(50_000));
    let pa2_chunks = chunk_markdown_bytes(bomb_pa2.as_bytes()).unwrap();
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
    let deep_chunks = chunk_markdown_bytes(deep_md.as_bytes()).unwrap();
    let tag_count = deep_chunks[0].fields[FIELD_FRONTMATTER_TAGS]
        .split_whitespace()
        .count();
    assert_eq!(tag_count, 16, "hierarchical tag depth must cap at 16");

    let mut many_tags = String::from("# Tags\n");
    for i in 0..2_000 {
        many_tags.push_str(&format!("#t{i:05} "));
    }
    many_tags.push('\n');
    let many_chunks = chunk_markdown_bytes(many_tags.as_bytes()).unwrap();
    assert!(
        many_chunks[0].fields[FIELD_FRONTMATTER_TAGS].len() <= 4096,
        "inline tags exceeded MAX_FM_FIELD_BYTES: {}",
        many_chunks[0].fields[FIELD_FRONTMATTER_TAGS].len()
    );

    // 3. Leading whitespace before fenced code info string (` ``` rust `).
    let fence_md = "# Code\n``` rust\nfn helloWorld() {}\n```\n";
    let fence_chunks = chunk_markdown_bytes(fence_md.as_bytes()).unwrap();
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
    assert!(txt.contains("a:\"NaN\""), "{txt}");
    assert!(txt.contains("b:\"inf\""), "{txt}");
    assert!(txt.contains("c:\"1.0\""), "{txt}");
    assert!(txt.contains("d:42"), "{txt}");
    assert!(
        txt.contains("# Multi Line [L"),
        "Setext heading newline should collapse to space:\n{txt}"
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

#[test]
fn cli_md_view_all_views_frontmatter_fmt_conflicts_and_completions() {
    use std::process::Command;

    let bin = env!("CARGO_BIN_EXE_stury");
    let dir = std::env::temp_dir().join(format!("stury-md-view-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let md_path = dir.join("guide.md");
    std::fs::write(
        &md_path,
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
    )
    .unwrap();
    let md_str = md_path.to_str().unwrap();

    // 1. `--md-view sections` via `--sql` (including nested YAML frontmatter JSON override parity).
    let out = Command::new(bin)
        .args([
            "--md-view",
            "sections",
            "--sql",
            "SELECT level, heading, frontmatter FROM _ ORDER BY section_idx",
            md_str,
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "sections --sql failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert!(
        s.contains("Overview") && s.contains("Metrics") && s.contains("Examples"),
        "{s}"
    );
    assert!(
        s.contains(r#"\"meta\":{\"owner\":\"platform\",\"tags\":[\"core\",\"docs\"]}"#),
        "expected nested YAML frontmatter JSON override in sections view:\n{s}"
    );

    // 2. `--md-view tables` via `--sql`, `--jq`, and `fmt --to csv`.
    let out = Command::new(bin)
        .args([
            "--md-view",
            "tables",
            "--sheet",
            "0",
            "--sql",
            "SELECT service, qps FROM _ WHERE qps > 200",
            md_str,
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert!(
        s.contains("api") && s.contains("420") && !s.contains("worker"),
        "{s}"
    );

    let out = Command::new(bin)
        .args(["--md-view", "tables", "--jq", "-r", ".service", md_str])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert_eq!(s.lines().collect::<Vec<_>>(), vec!["api", "worker"]);

    let out = Command::new(bin)
        .args(["fmt", "--md-view", "tables", "--to", "csv", md_str])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert!(
        s.contains("service,qps") && s.contains("api,420") && s.contains("worker,180"),
        "{s}"
    );

    // 3. `--md-view code` via `--sql`, `--jq`, and `fmt --to csv`.
    let out = Command::new(bin)
        .args([
            "--md-view",
            "code",
            "--sql",
            "SELECT lang, body FROM _ ORDER BY block_idx",
            md_str,
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert!(
        s.contains("rust") && s.contains("fn greet()") && s.contains("sql"),
        "{s}"
    );

    let out = Command::new(bin)
        .args([
            "--md-view",
            "code",
            "--jq",
            "-r",
            "select(.lang == \"rust\") | .body",
            md_str,
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8_lossy(&out.stdout).contains("fn greet()"));

    let out = Command::new(bin)
        .args(["fmt", "--md-view", "code", "--to", "csv", md_str])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert!(
        s.contains("block_idx,lang,info,body") && s.contains("rust") && s.contains("sql"),
        "{s}"
    );

    // 4. `--md-view links` via `--sql`, `--jq`, and `fmt --to csv`.
    let out = Command::new(bin)
        .args([
            "--md-view",
            "links",
            "--sql",
            "SELECT text, href, title FROM _ ORDER BY link_idx",
            md_str,
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert!(
        s.contains("https://example.com/docs") && s.contains("https://example.com/api"),
        "{s}"
    );

    let out = Command::new(bin)
        .args(["--md-view", "links", "--jq", "-r", ".href", md_str])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .collect::<Vec<_>>(),
        vec!["https://example.com/docs", "https://example.com/api"]
    );

    let out = Command::new(bin)
        .args(["fmt", "--md-view", "links", "--to", "csv", md_str])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let s = String::from_utf8_lossy(&out.stdout);
    assert!(
        s.contains("link_idx,kind,text,href") && s.contains("https://example.com/docs"),
        "{s}"
    );

    // 5. Conflict errors (exit code 2).
    for (args, expected_err) in [
        (
            vec!["--md-view", "bogus", ".", md_str],
            "--md-view: expected",
        ),
        (
            vec!["--md-view", "sections", "--xpath", "//h1", md_str],
            "--md-view cannot be combined with --xpath or --css",
        ),
        (
            vec!["--md-view", "code", "--css", "h1", md_str],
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
                md_str,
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
                md_str,
            ],
            "--sheet/--all-sheets with --md-view requires '--md-view tables'",
        ),
        (
            vec!["edit", "--md-view", "sections", ".a = 1", md_str],
            "--md-view is only supported with query or 'fmt'",
        ),
    ] {
        let out = Command::new(bin).args(&args).output().unwrap();
        assert_eq!(
            out.status.code(),
            Some(2),
            "args={args:?} stdout={} stderr={}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains(expected_err), "args={args:?} stderr={err}");
    }

    // 6. Shell completions advertise `--md-view` and all 4 view values.
    for shell in ["bash", "zsh", "fish", "powershell", "elvish"] {
        let out = Command::new(bin)
            .args(["completions", shell])
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{shell}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let script = String::from_utf8_lossy(&out.stdout);
        let flag_tok = if shell == "fish" {
            "-l md-view"
        } else {
            "--md-view"
        };
        assert!(script.contains(flag_tok), "{shell} missing {flag_tok}");
        for view in ["sections", "tables", "code", "links"] {
            assert!(
                script.contains(view),
                "{shell} missing md-view choice {view}"
            );
        }
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn lossless_markdown_cst_edit_session_preserves_untouched_prose_byte_for_byte() {
    use stury::{EditOptions, EditStep, EditTarget, InsertSpec, Position, ValueSpec};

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
    let mut s0 = stury::edit(md.as_bytes(), FormatId::Markdown).expect("open edit");
    let c0 = s0
        .commit(EditOptions {
            verify: true,
            ..Default::default()
        })
        .expect("zero-edit commit");
    assert_eq!(c0.bytes, md.as_bytes());
    assert!(c0.edits.is_empty());

    // 2. Targeted lossless edits across all 5 Markdown domains.
    let mut s = stury::edit(md.as_bytes(), FormatId::Markdown).expect("open edit");

    // Frontmatter YAML update, insert, delete.
    s.set(
        EditTarget::Path(&[EditStep::Key("frontmatter"), EditStep::Key("title")]),
        ValueSpec::String(String::from("v1.0 Release Notes")),
    )
    .expect("set fm title");
    s.insert(
        EditTarget::Path(&[EditStep::Key("frontmatter")]),
        Position::Last,
        InsertSpec::Member {
            key: String::from("author"),
            value: ValueSpec::String(String::from("Grace")),
        },
    )
    .expect("insert fm author");
    s.delete(EditTarget::Path(&[
        EditStep::Key("frontmatter"),
        EditStep::Key("draft"),
    ]))
    .expect("delete fm draft");

    // Link URL + text rewrite.
    s.set(
        EditTarget::Path(&[
            EditStep::Key("links"),
            EditStep::Index(0),
            EditStep::Key("href"),
        ]),
        ValueSpec::String(String::from("https://new.example/v1")),
    )
    .expect("set link href");
    s.set(
        EditTarget::Path(&[
            EditStep::Key("links"),
            EditStep::Index(0),
            EditStep::Key("text"),
        ]),
        ValueSpec::String(String::from("the v1 guide")),
    )
    .expect("set link text");

    // Task checkboxes toggle (true/false).
    s.set(
        EditTarget::Path(&[EditStep::Key("tasks"), EditStep::Index(0)]),
        ValueSpec::Bool(true),
    )
    .expect("check task 0");
    s.set(
        EditTarget::Path(&[EditStep::Key("tasks"), EditStep::Index(1)]),
        ValueSpec::Bool(false),
    )
    .expect("uncheck task 1");

    // GFM table cell edit by column name.
    s.set(
        EditTarget::Path(&[
            EditStep::Key("tables"),
            EditStep::Index(0),
            EditStep::Key("rows"),
            EditStep::Index(0),
            EditStep::Key("Status"),
        ]),
        ValueSpec::String(String::from("Shipped")),
    )
    .expect("set table cell");

    // Delete section by slug, edit heading text, and insert a new subsection.
    s.delete(EditTarget::Path(&[
        EditStep::Key("sections"),
        EditStep::Key("deprecated"),
    ]))
    .expect("delete deprecated section");
    s.set(
        EditTarget::Path(&[
            EditStep::Key("sections"),
            EditStep::Key("appendix"),
            EditStep::Key("heading"),
        ]),
        ValueSpec::String(String::from("Reference Appendix")),
    )
    .expect("rename appendix heading");
    s.insert(
        EditTarget::Path(&[EditStep::Key("sections"), EditStep::Key("summary")]),
        Position::Last,
        InsertSpec::Member {
            key: String::from("Migration"),
            value: ValueSpec::String(String::from("No breaking changes.")),
        },
    )
    .expect("insert migration section");

    let res = s
        .commit(EditOptions {
            verify: true,
            ..Default::default()
        })
        .expect("commit verified");
    let out = String::from_utf8(res.bytes).unwrap();
    assert!(out.contains("# Keep this YAML comment\n"), "{out}");
    assert!(out.contains("title: v1.0 Release Notes\n"), "{out}");
    assert!(out.contains("author: Grace\n"), "{out}");
    assert!(!out.contains("draft:"), "{out}");
    assert!(
        out.contains("Read [the v1 guide](https://new.example/v1) before upgrading.\nUntouched prose with   irregular spacing & *em*.\n"),
        "{out}"
    );
    assert!(
        out.contains("- [x] Run tests\n- [ ] Tag release\n"),
        "{out}"
    );
    assert!(
        out.contains(
            "| :--- | :---: | ---: |\n| Parser | Ada | Shipped |\n| Writer | Lin | Ready |\n"
        ),
        "{out}"
    );
    assert!(!out.contains("## Deprecated"), "{out}");
    assert!(
        out.contains("## Reference Appendix\n\nPreserve every byte here: `a | b` and [keep](https://keep.example).\n\n## Migration\n\nNo breaking changes.\n"),
        "{out}"
    );
}

#[cfg(feature = "cli")]
#[test]
fn cli_markdown_edit_patch_merge_atomic_verify_query_and_mcp() {
    use std::io::Write as _;
    use std::process::{Command, Stdio};

    let bin = env!("CARGO_BIN_EXE_stury");
    let dir = std::env::temp_dir().join(format!("stury_md_cst_e2e_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let toml_md = dir.join("toml_doc.md");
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
    std::fs::write(&toml_md, initial_toml_md).unwrap();

    // 1. `stury edit` with dot-paths (`set`, `add()`, `del()`) and `--verify`
    let out = Command::new(bin)
        .args([
            "edit",
            "--verify",
            ".frontmatter.title = \"Beta\" | add(.frontmatter.tag; \"v2\") | del(.frontmatter.draft) | .tasks[0] = true | .links[0].href = \"https://new.example\" | .tables[0].rows[0].V = \"2\"",
            toml_md.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "stury edit failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let edited = String::from_utf8(out.stdout).unwrap();
    assert!(edited.contains("# Keep comment\n"), "{edited}");
    assert!(edited.contains("title = \"Beta\""), "{edited}");
    assert!(edited.contains("tag = \"v2\""), "{edited}");
    assert!(!edited.contains("draft"), "{edited}");
    assert!(edited.contains("- [x] Ship feature\n"), "{edited}");
    assert!(edited.contains("[Docs](https://new.example)"), "{edited}");
    assert!(edited.contains("| a | 2 |\n"), "{edited}");
    assert!(
        edited.ends_with("## Extra\n\nKeep this prose untouched.\n"),
        "{edited}"
    );

    // 2. `stury edit --atomic --verify-query` failing invariant rolls back (file untouched)!
    let fail_atomic = Command::new(bin)
        .args([
            "edit",
            "--atomic",
            "--verify-query",
            ".section.ul.li.\"@data-task\" == \"unchecked\"",
            ".tasks[0] = true",
            toml_md.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        !fail_atomic.status.success(),
        "failing --verify-query must reject atomic commit"
    );
    assert_eq!(
        std::fs::read_to_string(&toml_md).unwrap(),
        initial_toml_md,
        "failed --atomic must leave file untouched"
    );

    // 3. `stury edit --atomic --verify-query` passing invariant commits atomically!
    let ok_atomic = Command::new(bin)
        .args([
            "edit",
            "--atomic",
            "--verify-query",
            ".section.ul.li.\"@data-task\" == \"checked\"",
            ".tasks[0] = true | .sections.extra.body = \"Updated extra prose.\"",
            toml_md.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        ok_atomic.status.success(),
        "atomic edit failed: {}",
        String::from_utf8_lossy(&ok_atomic.stderr)
    );
    let after_atomic = std::fs::read_to_string(&toml_md).unwrap();
    assert!(
        after_atomic.contains("- [x] Ship feature\n"),
        "{after_atomic}"
    );
    assert!(
        after_atomic.contains("## Extra\n\nUpdated extra prose.\n"),
        "{after_atomic}"
    );
    assert!(after_atomic.contains("# Keep comment\n"), "{after_atomic}");

    // 4. `stury patch` (RFC 6902 JSON Patch) on Markdown.
    let patch_out = Command::new(bin)
        .args([
            "patch",
            "--verify",
            r#"[{"op":"replace","path":"/frontmatter/title","value":"Gamma"},{"op":"replace","path":"/tables/0/tbody/tr/0/td/1","value":"99"}]"#,
            toml_md.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        patch_out.status.success(),
        "stury patch failed: {}",
        String::from_utf8_lossy(&patch_out.stderr)
    );
    let patched = String::from_utf8(patch_out.stdout).unwrap();
    assert!(patched.contains("title = \"Gamma\""), "{patched}");
    assert!(patched.contains("| a | 99 |\n"), "{patched}");

    // 5. `stury merge` (3-way lossless merge) on Markdown.
    let base_f = dir.join("base.md");
    let ours_f = dir.join("ours.md");
    let theirs_f = dir.join("theirs.md");
    let base_md = "# Doc\n\nSee [home](https://old.example).\n\n- [ ] One\n- [ ] Two\n\n| K | V |\n| --- | --- |\n| x | 1 |\n";
    let ours_md = base_md.replace("| x | 1 |", "| x | 2 |");
    let theirs_md = base_md
        .replace("https://old.example", "https://new.example")
        .replace("- [ ] Two", "- [x] Two");
    std::fs::write(&base_f, base_md).unwrap();
    std::fs::write(&ours_f, &ours_md).unwrap();
    std::fs::write(&theirs_f, &theirs_md).unwrap();
    let merge_out = Command::new(bin)
        .args([
            "merge",
            base_f.to_str().unwrap(),
            ours_f.to_str().unwrap(),
            theirs_f.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        merge_out.status.success(),
        "stury merge failed: {}",
        String::from_utf8_lossy(&merge_out.stderr)
    );
    let merged = String::from_utf8(merge_out.stdout).unwrap();
    assert!(merged.contains("| x | 2 |"), "{merged}");
    assert!(merged.contains("https://new.example"), "{merged}");
    assert!(merged.contains("- [ ] One\n- [x] Two\n"), "{merged}");

    // 6. `stury mcp` (`stury_edit`, `stury_patch`, `stury_edit_batch`) on Markdown workspace files.
    let mcp_md = dir.join("mcp.md");
    std::fs::write(
        &mcp_md,
        "---\ntitle: MCP\n---\n\n# Guide\n\nSee [ref](https://old.mcp).\n\n- [ ] Step 1\n",
    )
    .unwrap();
    let mut child = Command::new(bin)
        .args(["mcp", "--baseline-root", dir.to_str().unwrap()])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let stdin = child.stdin.as_mut().unwrap();
        let reqs = [
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"stury_edit","arguments":{"path":"mcp.md","filter":".frontmatter.title = \"MCP Updated\" | .tasks[0] = true","verify":true,"in_place":true}}}"#,
            r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"stury_patch","arguments":{"path":"mcp.md","patch":[{"op":"replace","path":"/links/0/href","value":"https://new.mcp"}],"verify":true,"in_place":true}}}"#,
            r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"stury_edit_batch","arguments":{"files":["mcp.md"],"filter":".sections.guide.heading = \"MCP Guide\"","verify":true,"in_place":true}}}"#,
        ];
        for r in reqs {
            writeln!(stdin, "{r}").unwrap();
        }
    }
    let mcp_out = child.wait_with_output().unwrap();
    assert!(
        mcp_out.status.success(),
        "stury mcp failed: {}",
        String::from_utf8_lossy(&mcp_out.stderr)
    );
    let mcp_stdout = String::from_utf8(mcp_out.stdout).unwrap();
    assert!(
        !mcp_stdout.contains("\"isError\":true"),
        "MCP tool call returned error:\n{mcp_stdout}"
    );
    let mcp_final = std::fs::read_to_string(&mcp_md).unwrap();
    assert_eq!(
        mcp_final,
        "---\ntitle: MCP Updated\n---\n\n# MCP Guide\n\nSee [ref](https://new.mcp).\n\n- [x] Step 1\n"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn markdown_cst_edge_case_regressions() {
    use stury::{EditError, EditOptions, EditStep, EditTarget, InsertSpec, Position, ValueSpec};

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
    let mut s = stury::edit(nested_md.as_bytes(), FormatId::Markdown).unwrap();
    assert!(
        s.resolve(EditTarget::Path(&[
            EditStep::Key("links"),
            EditStep::Index(1)
        ]))
        .is_err()
    );
    s.set(
        EditTarget::Path(&[
            EditStep::Key("links"),
            EditStep::Index(0),
            EditStep::Key("href"),
        ]),
        ValueSpec::String(String::from("https://ok.example")),
    )
    .unwrap();
    s.set(
        EditTarget::Path(&[
            EditStep::Key("tables"),
            EditStep::Index(0),
            EditStep::Key("rows"),
            EditStep::Index(0),
            EditStep::Key("V"),
        ]),
        ValueSpec::String(String::from("2")),
    )
    .unwrap();
    let res = s
        .commit(EditOptions {
            verify: true,
            ..Default::default()
        })
        .unwrap();
    let out = String::from_utf8(res.bytes).unwrap();
    assert!(out.contains("[real](https://ok.example)"), "{out}");
    assert!(out.contains("[fake1](https://fake1.example)"), "{out}");
    assert!(out.contains("[fake2](https://fake2.example)"), "{out}");
    assert!(out.contains("  | a | 2 |\n"), "{out}");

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
    let mut s2 = stury::edit(md2.as_bytes(), FormatId::Markdown).unwrap();
    s2.set(
        EditTarget::Path(&[
            EditStep::Key("sections"),
            EditStep::Index(0),
            EditStep::Key("heading"),
        ]),
        ValueSpec::String(String::from("Hello")),
    )
    .unwrap();
    s2.set(
        EditTarget::Path(&[EditStep::Key("tasks"), EditStep::Index(0)]),
        ValueSpec::Bool(true),
    )
    .unwrap();
    s2.set(
        EditTarget::Path(&[
            EditStep::Key("tasks"),
            EditStep::Index(1),
            EditStep::Key("text"),
        ]),
        ValueSpec::String(String::from("Renamed parent")),
    )
    .unwrap();
    assert_eq!(
        s2.set(
            EditTarget::Path(&[
                EditStep::Key("links"),
                EditStep::Index(0),
                EditStep::Key("href"),
            ]),
            ValueSpec::String(String::from("https://bad\nline")),
        ),
        Err(EditError::UnspellableValue)
    );
    assert_eq!(
        s2.set(
            EditTarget::Path(&[
                EditStep::Key("links"),
                EditStep::Index(1),
                EditStep::Key("href"),
            ]),
            ValueSpec::String(String::from("https://bad space")),
        ),
        Err(EditError::UnspellableValue)
    );
    let res2 = s2
        .commit(EditOptions {
            verify: true,
            ..Default::default()
        })
        .unwrap();
    let out2 = String::from_utf8(res2.bytes).unwrap();
    assert!(out2.starts_with("# Hello\n\n"), "{out2:?}");
    assert!(out2.contains("- - [x] Same-line nested task\n"), "{out2}");
    assert!(
        out2.contains("- [ ] Renamed parent\n  - Keep child A\n  - Keep child B\n"),
        "{out2}"
    );

    // 3. Comment-only YAML frontmatter (created via raw comment body or deleting last key)
    //    preserves comments cleanly when inserting the first key + CRLF new frontmatter.
    let mut s3 = stury::edit(b"# Doc\n", FormatId::Markdown).unwrap();
    s3.insert(
        EditTarget::Path(&[]),
        Position::First,
        InsertSpec::Member {
            key: String::from("frontmatter"),
            value: ValueSpec::String(String::from("# comment\n")),
        },
    )
    .unwrap();
    s3.insert(
        EditTarget::Path(&[EditStep::Key("frontmatter")]),
        Position::Last,
        InsertSpec::Member {
            key: String::from("title"),
            value: ValueSpec::String(String::from("Added")),
        },
    )
    .unwrap();
    let res3 = s3
        .commit(EditOptions {
            verify: true,
            ..Default::default()
        })
        .unwrap();
    let out3 = String::from_utf8(res3.bytes).unwrap();
    assert!(out3.contains("# comment\n"), "{out3}");
    assert!(out3.contains("title: Added\n"), "{out3}");

    let crlf = "# Title\r\n\r\nBody.\r\n";
    let mut s4 = stury::edit(crlf.as_bytes(), FormatId::Markdown).unwrap();
    s4.insert(
        EditTarget::Path(&[]),
        Position::First,
        InsertSpec::Member {
            key: String::from("frontmatter"),
            value: ValueSpec::Object(vec![(
                String::from("author"),
                ValueSpec::String(String::from("Ada")),
            )]),
        },
    )
    .unwrap();
    let res4 = s4
        .commit(EditOptions {
            verify: true,
            ..Default::default()
        })
        .unwrap();
    let out4 = String::from_utf8(res4.bytes).unwrap();
    assert_eq!(
        out4,
        "---\r\nauthor: Ada\r\n---\r\n\r\n# Title\r\n\r\nBody.\r\n"
    );

    // 4. 100 KiB adversarial `[[[[...` parses and round-trips in linear time.
    let adv = "[".repeat(100 * 1024);
    let mut s5 = stury::edit(adv.as_bytes(), FormatId::Markdown).unwrap();
    let res5 = s5.commit(EditOptions::default()).unwrap();
    assert_eq!(res5.bytes, adv.as_bytes());
}
