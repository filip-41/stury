use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::formats::markdown::{
    MarkdownError, MarkdownOptions, MarkdownWriteOptions, MarkdownWriter, inspect_markdown,
    parse_markdown, parse_markdown_with_options, parse_markdown_with_sink, scan_markdown_bytes,
    scan_markdown_read_at, validate_markdown, validate_markdown_read_at, write_markdown,
    write_markdown_at,
};
use crate::host::{IoError, NeverCancel, ReadAt, SliceReadAt};
use crate::model::facts::{FactKind, FactMask, FactStyle, TreeFacts};
use crate::model::format::FormatId;
use crate::model::write::{FormatWriter, WriteOptions, present_facts};
use crate::model::{
    DemandSink, NodeKind, NodeRole, SinkAction, TapeSink, TreeTape, hash_name16, node_flags,
    node_ns, pack_element_lo,
};

#[cfg(feature = "__columnar")]
use crate::formats::markdown::{
    MarkdownMorselSource, MarkdownTableOptions, MarkdownTableResult, MarkdownView,
    read_markdown_table_batches,
};
#[cfg(feature = "__columnar")]
use crate::host::{InlineExecutor, OwnedReadAt};
#[cfg(feature = "__columnar")]
use crate::model::columnar::{LogicalType, MorselSource, ScalarValue, VectorBatch};
#[cfg(feature = "__columnar")]
use alloc::sync::Arc;

// ---------------------------------------------------------------------------
// Shared test helpers (ReadAt, DOM inspection, HTML render, synthetic tapes)
// ---------------------------------------------------------------------------

struct NonSliceReadAt(Vec<u8>);

impl ReadAt for NonSliceReadAt {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }

    fn read_exact_at(&self, offset: u64, dst: &mut [u8]) -> Result<(), IoError> {
        let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start.checked_add(dst.len()).ok_or(IoError::UnexpectedEof)?;
        if end > self.0.len() {
            return Err(IoError::UnexpectedEof);
        }
        dst.copy_from_slice(&self.0[start..end]);
        Ok(())
    }
}

fn parse_flat(md: &[u8]) -> (TreeTape<'_>, Option<TreeFacts>) {
    parse_markdown_with_options(md, &MarkdownOptions::flat(), &NeverCancel).unwrap()
}

fn write_md_str(tape: &TreeTape<'_>, facts: Option<&TreeFacts>) -> String {
    String::from_utf8(write_markdown(tape, facts, &WriteOptions::default()).unwrap()).unwrap()
}

fn roundtrip_md(md: &[u8]) -> String {
    let (tape, facts) = parse_markdown(md).unwrap();
    write_md_str(&tape, facts.as_ref())
}

fn roundtrip_md_flat(md: &[u8]) -> String {
    let (tape, facts) = parse_flat(md);
    write_md_str(&tape, facts.as_ref())
}

fn find_elem_tags(tape: &TreeTape<'_>) -> Vec<String> {
    let nodes = tape.nodes();
    nodes
        .iter()
        .enumerate()
        .filter_map(|(i, n)| {
            (n.kind() == Some(NodeKind::Element))
                .then(|| nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)))
                .flatten()
                .map(|tag| String::from_utf8_lossy(tag).into_owned())
        })
        .collect()
}

fn collect_texts<'a>(tape: &'a TreeTape<'a>) -> Vec<&'a str> {
    tape.nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text))
        .filter_map(|n| {
            tape.raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect()
}

fn collect_text_concat(tape: &TreeTape<'_>) -> String {
    collect_texts(tape).concat()
}

fn collect_raw_html<'a>(tape: &'a TreeTape<'a>) -> Vec<&'a str> {
    tape.nodes()
        .iter()
        .filter(|n| n.kind() == Some(NodeKind::Text) && (n.flags() & node_flags::IS_RAW_HTML) != 0)
        .filter_map(|n| {
            tape.raw_bytes(*n)
                .and_then(|b| core::str::from_utf8(b).ok())
        })
        .collect()
}

fn collect_attr_for_key<'a>(tape: &'a TreeTape<'a>, key: &[u8]) -> Vec<&'a str> {
    let nodes = tape.nodes();
    nodes
        .iter()
        .enumerate()
        .filter_map(|(i, n)| {
            (n.kind() == Some(NodeKind::Attr) && i > 0 && tape.raw_bytes(nodes[i - 1]) == Some(key))
                .then(|| {
                    tape.raw_bytes(*n)
                        .and_then(|b| core::str::from_utf8(b).ok())
                })
                .flatten()
        })
        .collect()
}

fn first_attr_for_key<'a>(tape: &'a TreeTape<'a>, key: &[u8]) -> Option<&'a str> {
    collect_attr_for_key(tape, key).into_iter().next()
}

fn first_code_text(md: &str) -> String {
    let (tape, _) = parse_flat(md.as_bytes());
    let nodes = tape.nodes();
    for (i, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::Element)
            && nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)) == Some(b"code")
        {
            let end = (i + n.n().max(1) as usize).min(nodes.len());
            let mut out = String::new();
            for cn in &nodes[i + 2..end] {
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
}

fn render_html_inner(md: &[u8], opts: &MarkdownOptions, with_attrs: bool) -> String {
    fn walk(tape: &TreeTape<'_>, idx: usize, with_attrs: bool, out: &mut String) {
        let nodes = tape.nodes();
        let n = nodes[idx];
        match n.kind() {
            Some(NodeKind::Document) => {
                let (mut c, end) = (idx + 1, tape.next_sibling(idx));
                while c < end {
                    walk(tape, c, with_attrs, out);
                    c = tape.next_sibling(c);
                }
            }
            Some(NodeKind::Element) => {
                let tag = core::str::from_utf8(tape.raw_bytes(nodes[idx + 1]).unwrap_or(b""))
                    .unwrap_or("");
                out.push('<');
                out.push_str(tag);
                let (mut c, end) = (idx + 2, tape.next_sibling(idx));
                while c < end && nodes[c].role() == Some(NodeRole::Key) {
                    let k =
                        core::str::from_utf8(tape.raw_bytes(nodes[c]).unwrap_or(b"")).unwrap_or("");
                    c = tape.next_sibling(c);
                    if c < end && nodes[c].kind() == Some(NodeKind::Attr) {
                        if with_attrs {
                            let v = core::str::from_utf8(tape.raw_bytes(nodes[c]).unwrap_or(b""))
                                .unwrap_or("");
                            out.push(' ');
                            out.push_str(k);
                            out.push_str("=\"");
                            out.push_str(v);
                            out.push('"');
                        }
                        c = tape.next_sibling(c);
                    }
                }
                out.push('>');
                while c < end {
                    walk(tape, c, with_attrs, out);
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
    walk(&tape, 0, with_attrs, &mut out);
    out
}

fn render_html_with_opts(md: &[u8], opts: &MarkdownOptions) -> String {
    render_html_inner(md, opts, true)
}

fn render_html(md: &[u8]) -> String {
    render_html_inner(md, &MarkdownOptions::flat(), true)
}

fn render_flat_html_no_attrs(md: &str) -> String {
    render_html_inner(md.as_bytes(), &MarkdownOptions::flat(), false)
}

struct TestTapeBuilder {
    sink: TapeSink<'static>,
    regs: <TapeSink<'static> as DemandSink>::Regs,
}

impl TestTapeBuilder {
    fn new_doc() -> Self {
        let mut sink = TapeSink::new(b"");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Document, NodeRole::Value);
        Self { sink, regs }
    }

    fn open_elem(&mut self, tag: &[u8], attrs: &[(&[u8], &[u8])]) -> &mut Self {
        let lo = pack_element_lo(attrs.len() as u16, 0, node_ns::NONE, hash_name16(tag));
        (self.regs, _) = self
            .sink
            .on_open(self.regs, lo, NodeKind::Element, NodeRole::Value);
        (self.regs, _) =
            self.sink
                .on_scalar_bytes(self.regs, tag, NodeKind::String, NodeRole::Key, 0);
        for &(k, v) in attrs {
            (self.regs, _) =
                self.sink
                    .on_scalar_bytes(self.regs, k, NodeKind::String, NodeRole::Key, 0);
            (self.regs, _) =
                self.sink
                    .on_scalar_bytes(self.regs, v, NodeKind::Attr, NodeRole::Value, 0);
        }
        self
    }

    fn text(&mut self, s: &[u8]) -> &mut Self {
        (self.regs, _) =
            self.sink
                .on_scalar_bytes(self.regs, s, NodeKind::Text, NodeRole::Value, 0);
        self
    }

    fn close_elem(&mut self) -> &mut Self {
        (self.regs, _) = self.sink.on_close(self.regs, 0, NodeKind::Element);
        self
    }

    fn finish_doc(mut self) -> TreeTape<'static> {
        (self.regs, _) = self.sink.on_close(self.regs, 0, NodeKind::Document);
        self.sink.finish_regs(self.regs);
        self.sink.finish(0).unwrap()
    }
}

fn build_p_text_tape(text: &str) -> TreeTape<'static> {
    let mut b = TestTapeBuilder::new_doc();
    b.open_elem(b"p", &[]).text(text.as_bytes()).close_elem();
    b.finish_doc()
}

fn build_p_link_tape(href: &str, title: Option<&str>, text: &str) -> TreeTape<'static> {
    let mut b = TestTapeBuilder::new_doc();
    b.open_elem(b"p", &[]);
    if let Some(t) = title {
        b.open_elem(
            b"a",
            &[(b"href", href.as_bytes()), (b"title", t.as_bytes())],
        );
    } else {
        b.open_elem(b"a", &[(b"href", href.as_bytes())]);
    }
    b.text(text.as_bytes()).close_elem().close_elem();
    b.finish_doc()
}

fn build_p_img_tape(src: &str, alt: &str, title: Option<&str>) -> TreeTape<'static> {
    let mut b = TestTapeBuilder::new_doc();
    b.open_elem(b"p", &[]);
    if let Some(t) = title {
        b.open_elem(
            b"img",
            &[
                (b"src", src.as_bytes()),
                (b"alt", alt.as_bytes()),
                (b"title", t.as_bytes()),
            ],
        );
    } else {
        b.open_elem(
            b"img",
            &[(b"src", src.as_bytes()), (b"alt", alt.as_bytes())],
        );
    }
    b.close_elem().close_elem();
    b.finish_doc()
}

fn assert_followed_by_p(md: &[u8], container_tag: &[u8]) {
    let (tape, _) = parse_flat(md);
    let nodes = tape.nodes();
    let idx = nodes
        .iter()
        .enumerate()
        .find_map(|(i, n)| {
            (n.kind() == Some(NodeKind::Element)
                && nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)) == Some(container_tag))
            .then_some(i)
        })
        .expect("container element");
    let after = tape.next_sibling(idx);
    assert!(
        after < nodes.len()
            && nodes[after].kind() == Some(NodeKind::Element)
            && nodes.get(after + 1).and_then(|t| tape.raw_bytes(*t)) == Some(b"p"),
        "outside paragraph was swallowed for {:?}",
        core::str::from_utf8(md)
    );
}

#[cfg(feature = "__columnar")]
fn read_view_ra(ra: Arc<dyn ReadAt>, opts: MarkdownTableOptions) -> MarkdownTableResult {
    read_markdown_table_batches(
        ra,
        &MarkdownOptions::default(),
        &opts,
        &InlineExecutor,
        &NeverCancel,
    )
    .unwrap()
}

#[cfg(feature = "__columnar")]
fn read_view_opts(md: &[u8], opts: MarkdownTableOptions) -> MarkdownTableResult {
    read_view_ra(Arc::new(OwnedReadAt::from_vec(md.to_vec())), opts)
}

#[cfg(feature = "__columnar")]
fn read_view(md: &[u8], view: MarkdownView) -> MarkdownTableResult {
    read_view_opts(
        md,
        MarkdownTableOptions {
            view,
            ..Default::default()
        },
    )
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

fn find_elem_style(tape: &TreeTape<'_>, facts: &TreeFacts, tag: &str) -> Option<FactStyle> {
    let nodes = tape.nodes();
    for (i, n) in nodes.iter().enumerate() {
        if n.kind() == Some(NodeKind::Element)
            && nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)) == Some(tag.as_bytes())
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

// ---------------------------------------------------------------------------
// Core parser, writer, streaming scanner, and columnar view tests
// ---------------------------------------------------------------------------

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

    assert_eq!(find_elem_style(&tape, &facts, "h1"), None);
    assert_eq!(
        find_elem_style(&tape, &facts, "h2"),
        Some(FactStyle::Setext)
    );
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

    let present = present_facts(&tape, Some(&facts));
    assert!((present - FormatId::Markdown.caps().native_facts).is_empty());
    assert!(present.contains(FactMask::XML_ATTR));
    assert!(present.contains(FactMask::STYLE));
    assert!(present.contains(FactMask::COMMENT));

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
    let s = roundtrip_md(md.as_bytes());
    for needle in [
        "---\nk: v\n---",
        "# ATX",
        "Setext\n======",
        "Sub\n---",
        "*star*",
        "_under_",
        "**bstar**",
        "__bunder__",
        "~~~~rust",
        "    indented()",
        "- tight 1\n- tight 2",
        "- loose 1\n\n- loose 2",
    ] {
        assert!(s.contains(needle), "missing {needle:?} in {s}");
    }
    let out2 = roundtrip_md(b"````md\n```rust\nfn f() {}\n```\n````\n");
    assert!(out2.starts_with("````md\n```rust"), "{out2}");
}

#[test]
fn adversarial_inputs_are_linear_and_enforce_limits() {
    for ch in ['*', '_', '[', '`', '|', '>', '#'] {
        let s: String = core::iter::repeat_n(ch, 100_000).collect();
        let res = parse_markdown(s.as_bytes());
        if ch != '>' {
            assert!(res.is_ok(), "failed on 100KB of {ch:?}: {res:?}");
        }
    }
    for sample in [
        "[a](b".repeat(5_000),
        "*a* ".repeat(10_000),
        "```\nline\n".repeat(1_000),
        "<!-- ".repeat(5_000),
    ] {
        assert!(parse_markdown(sample.as_bytes()).is_ok());
    }
    assert_eq!(
        validate_markdown(
            format!("{}hi\n", "> ".repeat(200)).as_bytes(),
            &MarkdownOptions::default(),
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        parse_markdown_with_options(
            "para\n\n".repeat(100).as_bytes(),
            &MarkdownOptions {
                max_nodes: 10,
                ..Default::default()
            },
            &NeverCancel
        )
        .err(),
        Some(MarkdownError::NodeLimitExceeded)
    );
    assert_eq!(
        validate_markdown(
            b"0123456789",
            &MarkdownOptions {
                max_bytes: 8,
                ..Default::default()
            },
            &NeverCancel
        ),
        Err(MarkdownError::ByteLimitExceeded)
    );
    assert_eq!(
        validate_markdown(b"\xFF\xFE\xFD", &MarkdownOptions::default(), &NeverCancel),
        Err(MarkdownError::InvalidUtf8)
    );
}

#[test]
fn adversarial_quadratic_and_deep_nesting_stay_linear_and_stack_safe() {
    for sample in [
        format!("{})", "[a](x ".repeat(10_000)),
        format!("{}{}", "[".repeat(20_000), "[a](b)".repeat(5_000)),
        format!("{}{}", "![".repeat(20_000), "[a](b)".repeat(20_000)),
        format!("- a\n{}  b\n", "\n".repeat(20_000)),
        format!("{}x{}", "*".repeat(50_000), "*".repeat(50_000)),
        format!("{}x{}", "![".repeat(20_000), "](u)".repeat(20_000)),
        format!("[a]({})", " ".repeat(50_000)),
    ] {
        assert!(parse_markdown(sample.as_bytes()).is_ok());
    }
}

#[test]
fn edge_cases_frontmatter_comments_tables_lists_and_styles() {
    let sum = inspect_markdown(b"---\n\n# Heading\n\n---\n").unwrap();
    assert_eq!(sum.frontmatter_lang, None);
    assert_eq!(sum.headings[0], 1);

    let (ct, _) = parse_markdown(b"<!-- note --> hello world\n").unwrap();
    assert!(
        ct.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Comment))
    );
    assert!(collect_texts(&ct).contains(&"hello world"));

    let (ab, _) = parse_markdown(b"<!---> after\nnext\n").unwrap();
    assert!(collect_raw_html(&ab).contains(&"<!---> after"));
    assert!(ab.nodes().iter().any(|n| {
        n.kind() == Some(NodeKind::Text)
            && (n.flags() & node_flags::IS_RAW_HTML) == 0
            && ab.raw_bytes(*n) == Some(b"next")
    }));

    let tbl = "| A | B |\n| --- | --- |\n| foo\\\\|bar | ok1 |\n| foo\\\\ | bar |\n| \\`a|b\\` |\n| `a\\` | `b` |\n| `x\\|y` | `x\\\\|y` |\n";
    let (tt, tf) = parse_markdown(tbl.as_bytes()).unwrap();
    let td_texts = collect_texts(&tt);
    for exp in ["foo|bar", "bar", "b`", "a\\", "b", "x\\|y"] {
        assert!(td_texts.contains(&exp), "missing {exp:?} in {td_texts:?}");
    }
    let rt = write_md_str(&tt, tf.as_ref());
    assert!(rt.contains("`x\\|y`"), "{rt}");
    let (tt2, _) = parse_markdown(rt.as_bytes()).unwrap();
    assert!(tt2.nodes().iter().enumerate().any(|(i, n)| {
        n.kind() == Some(NodeKind::Element)
            && tt2.nodes().get(i + 1).and_then(|t| tt2.raw_bytes(*t)) == Some(b"code")
            && tt2.nodes().get(i + 2).and_then(|t| tt2.raw_bytes(*t)) == Some(b"x|y")
    }));

    let tbl_end = "| H |\n| --- |\n| r1 |\n> quote\n| H2 |\n| --- |\n| r2 |\n- item\n| H3 |\n| --- |\n| r3 |\n<!-- c -->\n";
    assert_eq!(inspect_markdown(tbl_end.as_bytes()).unwrap().tables, 3);

    for (md, expected_tags) in [
        (b">\tcode\n".as_slice(), &["blockquote"][..]),
        (b"-     code()\n".as_slice(), &["pre"][..]),
        (b"-\t  code\n".as_slice(), &["pre", "code"][..]),
    ] {
        let tags = find_elem_tags(&parse_markdown(md).unwrap().0);
        for &t in expected_tags {
            assert!(tags.iter().any(|x| x == t), "missing <{t}> in {tags:?}");
        }
    }

    let (lt_url, _) = parse_markdown(b"[x](<https://example.com/a\\>b>)\n").unwrap();
    assert!(find_elem_tags(&lt_url).iter().any(|t| t == "a"));
    assert_eq!(
        first_attr_for_key(&lt_url, b"href"),
        Some("https://example.com/a>b")
    );

    let (st, sf) = parse_markdown(b"Setext\n======\n\n~~~rust\nx()\n~~~\n\n_under_\n").unwrap();
    let mut w = MarkdownWriter::with_options(MarkdownWriteOptions {
        base: WriteOptions::default(),
        preserve_styles: false,
        max_width: None,
    })
    .unwrap();
    let mut out = Vec::new();
    w.write_tree(&st, sf.as_ref(), &mut out).unwrap();
    w.finish(&mut out).unwrap();
    let s = String::from_utf8(out).unwrap();
    assert!(
        s.contains("# Setext") && s.contains("```rust") && s.contains("*under*"),
        "{s}"
    );

    assert!(roundtrip_md(b"~~~lang`tick\nbody\n~~~\n").starts_with("~~~lang`tick"));
    let (dlt, dlf) = parse_markdown(b"[a](https://example.com/a****b)\n").unwrap();
    assert!(find_elem_tags(&dlt).iter().any(|t| t == "a"));
    assert!(write_md_str(&dlt, dlf.as_ref()).contains("https://example.com/a****b"));
}

#[test]
fn streaming_scan_and_validate_across_chunk_boundaries_and_exclusion_zones() {
    use crate::formats::markdown::{HeadingStyle, inspect_markdown_read_at, read_markdown_slice};

    let mut bytes = Vec::new();
    bytes.extend_from_slice(b"\xEF\xBB\xBF---\ntitle: Stream\n---\n\n# Intro\n\n");
    let pad1 = 65_534usize - bytes.len();
    bytes.extend(core::iter::repeat_n(b'a', pad1));
    bytes.extend_from_slice("😀".as_bytes());
    bytes.extend_from_slice(b"\n\n## Intro\n\n");
    bytes.extend_from_slice(
        b"```rust,no_run\n# Not a heading\n| Not | Table |\n| --- | --- |\n```\n\n\
          \x20\x20\x20\x20# Indented not heading\n\n\
          <!--\n# Comment not heading\n-->\n\n\
          <pre>\n# Type1 not heading\n</pre>\n\n\
          > Quoted\n> ---\n\n\
          Setext Title\n============\n\n\
          - [x] Done\n- [ ] Todo\n\n",
    );
    if bytes.len() < 131_071 {
        let pad2 = 131_071 - bytes.len();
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
    let fm = idx.frontmatter.as_ref().unwrap();
    assert_eq!(fm.lang, "yaml");
    assert_eq!(
        read_markdown_slice(&ra, fm.body_start..fm.body_end, &opts).unwrap(),
        b"title: Stream"
    );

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

    let mut bad = vec![b'x'; 65_535];
    bad.push(0xE2);
    assert_eq!(
        validate_markdown_read_at(&NonSliceReadAt(bad), &opts, &NeverCancel),
        Err(MarkdownError::InvalidUtf8)
    );

    let single_line = NonSliceReadAt(vec![b'z'; 160 * 1024]);
    validate_markdown_read_at(&single_line, &opts, &NeverCancel).unwrap();
    assert_eq!(
        scan_markdown_read_at(&single_line, &opts, &NeverCancel)
            .unwrap()
            .stats
            .lines,
        1
    );
}

#[test]
fn generic_demand_sink_skip_stop_abort_and_real_offsets() {
    #[derive(Default)]
    struct RecordingSink {
        mode: u8,
        events: Vec<(u8, u64, String)>,
        seen_sections: usize,
        last_tag_was_h1: bool,
    }
    impl DemandSink for RecordingSink {
        const CAN_SKIP: bool = true;
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(
            &mut self,
            (): (),
            offset: u64,
            kind: NodeKind,
            _: NodeRole,
        ) -> ((), SinkAction) {
            self.events.push((0, offset, format!("{kind:?}")));
            if self.mode == 1
                && kind == NodeKind::Element
                && self.seen_sections == 1
                && self.last_tag_was_h1
            {
                self.seen_sections += 1;
                self.last_tag_was_h1 = false;
                return ((), SinkAction::SkipSubtree);
            }
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), offset: u64, kind: NodeKind) -> ((), SinkAction) {
            self.events.push((1, offset, format!("{kind:?}")));
            if kind == NodeKind::Element && self.last_tag_was_h1 {
                if self.mode == 2 {
                    self.last_tag_was_h1 = false;
                    return ((), SinkAction::Stop);
                }
                if self.mode == 4 {
                    self.last_tag_was_h1 = false;
                    return ((), SinkAction::SkipRestOfContainer);
                }
            }
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            offset: u64,
            _: u32,
            _: NodeKind,
            _: NodeRole,
            _: u16,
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
            _: u16,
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
    }

    let md = b"# One\n\nPara one.\n\n# Two\n\nPara two.\n";
    let opts = MarkdownOptions::default();
    let run = |mode: u8| {
        let mut s = RecordingSink {
            mode,
            ..Default::default()
        };
        let res = parse_markdown_with_sink(md, &opts, &NeverCancel, &mut s);
        (res, s.events)
    };

    let (res0, ev0) = run(0);
    assert_eq!(res0.unwrap(), md.len());
    assert!(ev0.last().unwrap().0 == 1 && ev0.last().unwrap().1 > 0);

    let (res1, ev1) = run(1);
    res1.unwrap();
    assert!(ev1.len() < ev0.len());
    assert_eq!(
        ev1.iter().filter(|e| e.0 == 0).count(),
        ev1.iter().filter(|e| e.0 == 1).count() + 1
    );

    let (res4, ev4) = run(4);
    res4.unwrap();
    assert!(!ev4.iter().any(|e| e.2 == "p"));
    assert_eq!(
        ev4.iter().filter(|e| e.0 == 0).count(),
        ev4.iter().filter(|e| e.0 == 1).count()
    );

    let (res2, ev2) = run(2);
    assert!(res2.unwrap() < md.len());
    assert!(!ev2.iter().any(|e| e.2 == "p"));

    assert_eq!(run(3).0, Err(MarkdownError::SinkAborted));
}

#[test]
fn parser_inline_gfm_and_writer_edge_cases() {
    let (t1, _) = parse_markdown(b"[a](url \"unclosed) and [b](https://ok.example)\n").unwrap();
    assert_eq!(first_attr_for_key(&t1, b"href"), Some("https://ok.example"));

    let tags2 = find_elem_tags(
        &parse_markdown(b"[a](https://ex.com/`x) *em* `code`\n")
            .unwrap()
            .0,
    );
    assert!(
        tags2.iter().any(|t| t == "a")
            && tags2.iter().any(|t| t == "em")
            && tags2.iter().any(|t| t == "code")
    );

    let md3 = "    [ind]: /not-a-ref\n\nPara line\n[para]: /not-a-ref2\n\nSee [ok][multi] and note[^1] and literal[^missing].\n\n[multi]:\n  https://multi.example\n  \"Multi Title\"\n\n[^1]: Footnote body.\n\n    Second para.\n";
    let (t3, f3) = parse_markdown(md3.as_bytes()).unwrap();
    let tags3 = find_elem_tags(&t3);
    assert!(
        tags3.iter().any(|t| t == "pre")
            && tags3.iter().any(|t| t == "sup")
            && tags3.iter().any(|t| t == "div")
    );
    assert!(collect_attr_for_key(&t3, b"href").contains(&"https://multi.example"));
    assert!(collect_attr_for_key(&t3, b"title").contains(&"Multi Title"));
    assert!(collect_texts(&t3).iter().any(|s| s.contains("[^missing]")));
    let rt3 = write_md_str(&t3, f3.as_ref());
    assert!(
        rt3.contains("[^1]")
            && rt3.contains("[^1]: Footnote body.")
            && rt3.contains("    Second para.")
    );

    let md4 = b"<details>\n<summary>Hi\0</summary>\n</details>\n\nPress <kbd>Ctrl\0</kbd> now.\n";
    let (t4, f4) = parse_markdown(md4).unwrap();
    let raw4 = collect_raw_html(&t4);
    assert!(
        raw4.iter()
            .any(|s| s.contains("<details>") && s.contains('\u{FFFD}'))
    );
    assert!(raw4.contains(&"<kbd>"));
    assert!(!raw4.iter().any(|s| s.contains('\0')));
    let rt4 = write_md_str(&t4, f4.as_ref());
    assert!(rt4.contains("<details>") && rt4.contains("<kbd>"));

    let md5 = "+++\n\ntags = [\n\"a\",\n\"b\"\n]\n+++\n\n> [!WARNING]\n> Watch out.\n\nVisit https://example.org/a(b). and www.example.net/x! or hi@example.io today.\n\n- Heading\n  ---\n\n- | K |\n  | --- |\n  | V |\n\n> ```\nnot lazy inside fence\n";
    let (t5, f5) = parse_markdown(md5.as_bytes()).unwrap();
    let tags5 = find_elem_tags(&t5);
    for t in ["frontmatter", "h2", "table"] {
        assert!(tags5.iter().any(|x| x == t), "missing <{t}> in {tags5:?}");
    }
    let hrefs5 = collect_attr_for_key(&t5, b"href");
    assert_eq!(first_attr_for_key(&t5, b"data-callout"), Some("warning"));
    for h in [
        "https://example.org/a(b)",
        "http://www.example.net/x",
        "mailto:hi@example.io",
    ] {
        assert!(hrefs5.contains(&h), "missing {h} in {hrefs5:?}");
    }
    assert!(write_md_str(&t5, f5.as_ref()).contains("> [!WARNING]\n> Watch out."));

    let prose = b"Use snake_case_id and 2 * 3 and arr[0] and x < y with `code` and [link](https://example.com/long/path).\n";
    let (tp, fp) = parse_markdown(prose).unwrap();
    let rtp = write_md_str(&tp, fp.as_ref());
    for ok in ["snake_case_id", "2 * 3", "arr[0]", "x < y"] {
        assert!(rtp.contains(ok), "over-escaped {ok:?} in {rtp}");
    }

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
    assert!(ws.contains("[link](https://example.com/long/path)") && ws.lines().count() >= 3);

    let (te, fe) =
        parse_markdown(b"Line 1\nLine 2\n======\n\n```rust,no_run\nfn f() {}\n\n```\n").unwrap();
    assert_eq!(
        find_elem_style(&te, fe.as_ref().unwrap(), "h1"),
        Some(FactStyle::Setext)
    );
    let rte = write_md_str(&te, fe.as_ref());
    assert!(
        rte.contains("Line 1\nLine 2\n======") && rte.contains("```rust no_run\nfn f() {}\n\n```")
    );

    // Indented code immediately after `<ul>` upgrades to fenced code block.
    let mut b = TestTapeBuilder::new_doc();
    b.open_elem(b"ul", &[])
        .open_elem(b"li", &[])
        .text(b"item")
        .close_elem()
        .close_elem()
        .open_elem(b"pre", &[])
        .open_elem(b"code", &[])
        .text(b"after_list()\n")
        .close_elem()
        .close_elem();
    let list_pre_tape = b.finish_doc();
    let mut list_pre_facts = TreeFacts::new();
    list_pre_facts.push(6u32, FactKind::Style(FactStyle::IndentedCode));
    list_pre_facts.finalize();
    assert!(
        write_md_str(&list_pre_tape, Some(&list_pre_facts))
            .contains("- item\n\n```\nafter_list()\n```")
    );

    assert!(
        roundtrip_md(b"---json\n{\"sep\": \";;;\"\n;;;\n}\n---\n\n# Body\n")
            .starts_with("---json\n")
    );
    let nested = "- outer\n  - mid\n    - inner\n- second\n";
    assert_eq!(roundtrip_md(nested.as_bytes()), nested);

    let (ts, fs) = parse_markdown(b"# First\n\nAlpha.\n\n# Second\n\nBeta.\n").unwrap();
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
    assert!(sub_s.contains("# Second") && sub_s.contains("Beta.") && !sub_s.contains("Alpha."));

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
    let md = "---\ntitle: Guide\n---\n\nIntro preamble text with [ref link][docs].\n\n# Install\n\n```rust,no_run\nfn main() {}\n```\n\n| Tool | Version | Active |\n| --- | --- | --- |\n| stury | 1 | true |\n| cargo | 2 | false |\n\n## Metrics\n\nSee https://example.org and ![logo](logo.png \"Logo\").\n\n| Tool | Score |\n| --- | --- |\n| stury | 99.5 |\n\n[docs]: https://docs.example.org \"Docs\"\n";
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(md.as_bytes().to_vec()));

    let sec = read_view_ra(Arc::clone(&ra), MarkdownTableOptions::default());
    assert_eq!(sec.names.len(), 25);
    assert_eq!(sec.batches.len(), 1);
    assert_eq!(sec.batches[0].len(), 3);
    for (r, lvl) in [(0, 0), (1, 1), (2, 2)] {
        assert_eq!(
            sec.batches[0].columns[1].slice_row_typed_scalar(r),
            ScalarValue::Int32(lvl)
        );
    }
    assert_eq!(
        sec.batches[0].columns[4].slice_row_typed_scalar(2),
        ScalarValue::Utf8(String::from("Install > Metrics"))
    );
    assert_eq!(
        sec.batches[0].columns[6].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("title: Guide"))
    );

    let empty_sec = read_view(b"", MarkdownView::Sections);
    assert_eq!(empty_sec.names.len(), 25);
    assert!(empty_sec.batches.is_empty());

    let proj_src = MarkdownMorselSource::open_read_at(
        Arc::clone(&ra),
        &MarkdownOptions::default(),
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
    assert_eq!((batch.columns.len(), batch.len()), (2, 3));

    let t0 = read_view_ra(
        Arc::clone(&ra),
        MarkdownTableOptions {
            view: MarkdownView::Tables,
            sheet: Some(String::from("0")),
            ..Default::default()
        },
    );
    assert_eq!(t0.names, vec!["Tool", "Version", "Active"]);
    assert_eq!(
        t0.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(1)
    );
    assert_eq!(
        t0.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Bool(true)
    );

    let t_slug = read_view_ra(
        Arc::clone(&ra),
        MarkdownTableOptions {
            view: MarkdownView::Tables,
            sheet: Some(String::from("metrics")),
            ..Default::default()
        },
    );
    assert_eq!(t_slug.names, vec!["Tool", "Score"]);
    assert_eq!(
        t_slug.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Float64(99.5)
    );

    let t_all = read_view_ra(
        Arc::clone(&ra),
        MarkdownTableOptions {
            view: MarkdownView::Tables,
            all_sheets: true,
            ..Default::default()
        },
    );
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

    let code = read_view_ra(
        Arc::clone(&ra),
        MarkdownTableOptions {
            view: MarkdownView::Code,
            ..Default::default()
        },
    );
    assert_eq!((code.names.len(), code.batches[0].len()), (14, 1));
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

    let links = read_view_ra(
        ra,
        MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
    );
    assert_eq!((links.names.len(), links.batches[0].len()), (10, 3));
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
    let hrefs: Vec<String> = parse_inline_tree(input, false, None, None)
        .into_iter()
        .filter_map(|n| match n {
            TestInline::Link { href, .. } => Some(href),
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

    let nested = parse_inline_tree(
        "*https://example.com/a_b_c* [x](https://outer.test) [https://no.nest](https://outer.test)",
        false,
        None,
        None,
    );
    let mut found_in_em = false;
    let mut nested_link_count = 0usize;
    for n in &nested {
        match n {
            TestInline::Em { children, .. } => {
                found_in_em = children.iter().any(|c| {
                    matches!(c, TestInline::Link { href, is_autolink: true, .. } if href == "https://example.com/a_b_c")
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
    let md_opts = MarkdownOptions::default();
    for sample in [
        "<".repeat(50_000),
        format!("https://example.com/{}", ")".repeat(50_000)),
        "[".repeat(50_000),
        format!("{}]", "[".repeat(50_000)),
        format!("{} ", "`".repeat(25_000)),
    ] {
        let idx = scan_markdown_bytes(sample.as_bytes(), &md_opts, &NeverCancel).unwrap();
        assert_eq!(idx.stats.bytes, sample.len() as u64);
        assert!(!roundtrip_md(sample.as_bytes()).is_empty());
    }
}

#[test]
fn nul_bytes_sanitized_in_code_attrs_and_index() {
    let md = "```rust\0evil foo\0bar\ncode\n```\n";
    let idx =
        scan_markdown_bytes(md.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx.code_blocks.len(), 1);
    assert!(
        !idx.code_blocks[0].lang.contains('\0') && idx.code_blocks[0].lang.contains('\u{FFFD}')
    );
    assert!(
        !idx.code_blocks[0].info.contains('\0') && idx.code_blocks[0].info.contains('\u{FFFD}')
    );

    let (tape, _) = parse_markdown(md.as_bytes()).unwrap();
    for n in tape.nodes() {
        if n.kind() == Some(NodeKind::Attr)
            && let Some(val) = tape.raw_bytes(*n)
        {
            assert!(!val.contains(&0), "NUL leaked in attr: {val:?}");
        }
    }
}

#[test]
fn indented_nested_list_depth_and_utf8_fence_prefix_in_scanner_and_validator() {
    let mut deep = String::new();
    for lvl in 0..150 {
        deep.push_str(&"  ".repeat(lvl));
        deep.push_str("- item\n");
    }
    let opts = MarkdownOptions::default();
    assert_eq!(
        validate_markdown_read_at(&SliceReadAt::new(deep.as_bytes()), &opts, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        scan_markdown_bytes(deep.as_bytes(), &opts, &NeverCancel).unwrap_err(),
        MarkdownError::DepthLimitExceeded
    );

    let utf8_fence = format!(
        "```{}\u{20AC}\n{}inside fence\n```\n",
        "a".repeat(60),
        "> ".repeat(200)
    );
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(utf8_fence.as_bytes()),
            &opts,
            &NeverCancel
        ),
        Ok(())
    );
}

#[test]
fn blockquote_unclosed_fence_tab_and_multiline_ref_defs() {
    let md = "> ```rust\n> unclosed fence inside blockquote\n\n[after]: https://after.example.com\n\n>\t[tabref]: https://tab.example.com\n\n> [multi]:\n> https://multi.example.com\n\nLinks: [a][after] [b][tabref] [c][multi]\n";
    let (tape, _) = parse_markdown(md.as_bytes()).unwrap();
    assert_eq!(
        collect_attr_for_key(&tape, b"href"),
        vec![
            "https://after.example.com",
            "https://tab.example.com",
            "https://multi.example.com",
        ]
    );
}

#[test]
fn write_wraps_prose_after_bare_lt() {
    let (tape, facts) = parse_markdown(b"if x < 5 then word1 word2 word3 word4 word5\n").unwrap();
    let mut out = Vec::new();
    let opts = MarkdownWriteOptions {
        max_width: Some(20),
        ..Default::default()
    };
    write_markdown_at(&tape, 0, facts.as_ref(), &opts, &mut out).unwrap();
    let rendered = String::from_utf8(out).unwrap();
    let lines: Vec<&str> = rendered.lines().collect();
    assert!(
        lines.len() >= 2 && lines.iter().all(|l| l.chars().count() <= 20),
        "{rendered:?}"
    );
}

#[test]
fn bare_cr_matches_slice_and_streaming_read_at() {
    let md = b"# One\rBody line\r\n## Two\rMore\nEnd";
    let opts = MarkdownOptions::default();
    let idx_slice = scan_markdown_read_at(&SliceReadAt::new(md), &opts, &NeverCancel).unwrap();
    let idx_stream =
        scan_markdown_read_at(&NonSliceReadAt(md.to_vec()), &opts, &NeverCancel).unwrap();
    assert_eq!(idx_slice, idx_stream);
    assert_eq!((idx_slice.stats.lines, idx_slice.headings.len()), (5, 2));
}

#[test]
fn tight_list_item_table_on_line_two_parses_as_table() {
    let tags = find_elem_tags(
        &parse_markdown(b"- Label\n  | A | B |\n  | --- | --- |\n  | 1 | 2 |\n")
            .unwrap()
            .0,
    );
    assert!(tags.iter().any(|t| t == "table"), "{tags:?}");
}

#[test]
fn empty_attr_does_not_clobber_stop_offset() {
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
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(&mut self, (): (), _: u64, _: NodeKind, _: NodeRole) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            offset: u64,
            len: u32,
            kind: NodeKind,
            _: NodeRole,
            _: u16,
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
            _: NodeKind,
            role: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            if role == NodeRole::Key && bytes == b"disabled" {
                self.saw_disabled = true;
            }
            ((), SinkAction::Continue)
        }
    }

    let mut sink = CaptureEmptyAttr {
        stop_after_disabled: true,
        ..Default::default()
    };
    let consumed = parse_markdown_with_sink(
        b"- [x] done\n",
        &MarkdownOptions::default(),
        &NeverCancel,
        &mut sink,
    )
    .unwrap();
    assert!(sink.zero_off_seen && consumed > 0);
}

#[cfg(feature = "__columnar")]
#[test]
fn all_sheets_all_null_col_widens_to_int64_and_duplicate_projections_work() {
    let md = "# First\n\n| name | val |\n| --- | --- |\n| a |  |\n\n# Second\n\n| name | val |\n| --- | --- |\n| b | 42 |\n";
    let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(md.as_bytes().to_vec()));
    let res = read_view_ra(
        Arc::clone(&ra),
        MarkdownTableOptions {
            view: MarkdownView::Tables,
            all_sheets: true,
            ..Default::default()
        },
    );
    let val_pos = res.names.iter().position(|n| n == "val").unwrap();
    assert_eq!(res.schema[val_pos], LogicalType::Int64);
    assert_eq!(
        res.batches[0].columns[val_pos].slice_row_typed_scalar(1),
        ScalarValue::Int64(42)
    );

    for view in [
        MarkdownView::Sections,
        MarkdownView::Code,
        MarkdownView::Tables,
        MarkdownView::Links,
    ] {
        let src = MarkdownMorselSource::open_read_at(
            Arc::clone(&ra),
            &MarkdownOptions::default(),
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
            if src
                .next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
                .unwrap()
                && !batch.is_empty()
            {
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
    let res = read_view_opts(
        b"# S\nline1\nline2\nline3\nline4\n",
        MarkdownTableOptions {
            view: MarkdownView::Sections,
            max_section_bytes: Some(12),
            ..Default::default()
        },
    );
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
        assert!(ls <= le);
        if r > 0 {
            assert_eq!(ls, prev_end + 1);
        }
        prev_end = le;
    }

    let lres = read_view(
        b"<!-->\n[one](https://one.example)\n<!--->\n[two](https://two.example)\n",
        MarkdownView::Links,
    );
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
    let wrap_md = |input: &[u8], width: usize| -> String {
        let (tape, facts) = parse_flat(input);
        let mut out = Vec::new();
        let wopts = MarkdownWriteOptions {
            base: WriteOptions::default(),
            preserve_styles: true,
            max_width: Some(width),
        };
        write_markdown_at(&tape, 0, facts.as_ref(), &wopts, &mut out).unwrap();
        String::from_utf8(out).unwrap()
    };

    let lt_wrapped = wrap_md(format!("{}>\n", "<1 ".repeat(20_000)).as_bytes(), 40);
    assert!(lt_wrapped.contains("<1") && lt_wrapped.trim_end().ends_with('>'));
    assert!(
        wrap_md(format!("{}\n", "\\` ".repeat(20_000)).as_bytes(), 40)
            .lines()
            .count()
            > 500
    );
    assert_eq!(wrap_md(b"`a b` c\n", 5), "`a b`\nc\n");
    assert_eq!(wrap_md(b"`a \\` b` c\n", 4), "`a \\`\nb\\`\nc\n");

    let ticks70 = "`".repeat(70);
    let long_bt = format!("{ticks70} {} a b {ticks70} c\n", "`".repeat(69));
    let long_wrapped = wrap_md(long_bt.as_bytes(), 10);
    let mut lines = long_wrapped.lines();
    let l0 = lines.next().unwrap();
    assert!(l0.starts_with(&ticks70) && l0.ends_with(&ticks70));
    assert_eq!(lines.next(), Some("c"));
}

#[test]
fn gfm_autolinks_linear_on_adversarial_inputs() {
    let trail = format!("https://a.b/{}", ").".repeat(50_000));
    let n1 = parse_inline_tree(&trail, false, None, None);
    assert!(matches!(&n1[0], TestInline::Link { href, .. } if href == "https://a.b/"));
    for sample in [
        "(http://".repeat(50_000),
        "(www.".repeat(50_000),
        "_www.a_".repeat(50_000),
        "(https://a)".repeat(50_000),
    ] {
        let nodes = parse_inline_tree(&sample, false, None, None);
        assert!(!nodes.iter().any(|n| matches!(n, TestInline::Link { .. })));
    }
}

#[test]
fn backslash_escapes_suppress_gfm_autolinks() {
    let text_of = |s: &str| parse_inline_tree(s, false, None, None);
    for (src, exp) in [
        (r"https\://example.com", "https://example.com"),
        (r"www\.example.com", "www.example.com"),
        (r"user\@example.com", "user@example.com"),
    ] {
        assert_eq!(text_of(src), vec![TestInline::Text(String::from(exp))]);
    }
    let tail = text_of(r"https://example.com\*tail");
    assert_eq!(tail.len(), 2);
    assert!(
        matches!(&tail[0], TestInline::Link { href, is_autolink: true, .. } if href == "https://example.com")
    );
    assert_eq!(tail[1], TestInline::Text(String::from("*tail")));

    for (input, exp_href) in [
        (
            "https://example.com/a?x=1&y=2",
            "https://example.com/a?x=1&y=2",
        ),
        ("https://example.com/a_b_c", "https://example.com/a_b_c"),
        ("user_name@example.com", "mailto:user_name@example.com"),
    ] {
        let nodes = text_of(input);
        assert_eq!(nodes.len(), 1);
        assert!(
            matches!(&nodes[0], TestInline::Link { href, is_autolink: true, .. } if href == exp_href)
        );
    }

    assert!(matches!(
        &text_of(r"*https\://example.com*")[0],
        TestInline::Em { children, .. } if children == &vec![TestInline::Text(String::from("https://example.com"))]
    ));
    assert!(matches!(
        &text_of(r"[https\://a.b](https://c.d)")[0],
        TestInline::Link { children, .. } if children == &vec![TestInline::Text(String::from("https://a.b"))]
    ));
}

#[cfg(feature = "__columnar")]
#[test]
fn streaming_crlf_split_and_mixed_case_www() {
    let mut doc = Vec::with_capacity(66_000);
    doc.extend_from_slice(b"[r1]: https://ref.example\r\n");
    doc.resize(65_535, b'a');
    doc.extend_from_slice(b"\r\nSee [r1] and Www.example.com\n");

    let res = read_view_ra(
        Arc::new(NonSliceReadAt(doc)),
        MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
    );
    let hrefs: Vec<String> = res
        .batches
        .iter()
        .flat_map(|b| {
            (0..b.len()).filter_map(|r| match b.columns[3].slice_row_typed_scalar(r) {
                ScalarValue::Utf8(h) => Some(h),
                _ => None,
            })
        })
        .collect();
    assert!(hrefs.iter().any(|h| h == "https://ref.example"));
    assert!(hrefs.iter().any(|h| h == "http://Www.example.com"));
}

#[test]
fn bare_nested_list_markers_enforced_by_max_depth() {
    let md = b"-\n  -\n    -\n";
    assert_eq!(
        validate_markdown(
            md,
            &MarkdownOptions {
                max_depth: 2,
                ..Default::default()
            },
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        validate_markdown(
            md,
            &MarkdownOptions {
                max_depth: 3,
                ..Default::default()
            },
            &NeverCancel
        ),
        Ok(())
    );
}

#[test]
fn gfm_autolink_trailing_punct_and_linear_dos_guards() {
    let link_hrefs = |s: &str| -> Vec<String> {
        parse_inline_tree(s, false, None, None)
            .into_iter()
            .filter_map(|n| match n {
                TestInline::Link { href, .. } => Some(href),
                _ => None,
            })
            .collect()
    };
    for (src, exp) in [
        ("Visit https://example.com.", vec!["https://example.com"]),
        ("See www.example.com.", vec!["http://www.example.com"]),
        ("https://example.com...", vec!["https://example.com"]),
        ("https://example.com_", vec!["https://example.com"]),
        ("https://example.com.?", vec!["https://example.com"]),
        ("https://example.com.?a=1", vec![]),
    ] {
        assert_eq!(link_hrefs(src), exp, "src={src:?}");
    }
    assert_eq!(
        link_hrefs(&"(www.a.b!".repeat(20_000)),
        vec!["http://www.a.b"]
    );
    for payload in [
        format!("{})", "(http://a..b:".repeat(20_000)),
        format!("{})", "(http://a.b_?x".repeat(20_000)),
        format!("{};", "(http://a..b?".repeat(20_000)),
    ] {
        assert!(link_hrefs(&payload).is_empty());
    }
}

#[test]
fn ref_and_footnote_label_999_char_cap_linear() {
    use super::inline::{FootnoteDefSet, RefLinkMap};

    let mut refs = RefLinkMap::new();
    refs.insert(String::from("a"), (String::from("/x"), None));
    let nodes = parse_inline_tree(
        &format!("{}{}", "[".repeat(10_000), "]".repeat(10_000)),
        false,
        Some(&refs),
        None,
    );
    assert!(!nodes.iter().any(|n| matches!(n, TestInline::Link { .. })));

    let mut fns = FootnoteDefSet::new();
    fns.insert(String::from("a"));
    let nodes = parse_inline_tree(
        &format!("{}{}", "[^".repeat(10_000), "]".repeat(10_000)),
        false,
        None,
        Some(&fns),
    );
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
        assert!(!nodes.iter().any(|n| matches!(n, TestInline::Link { .. })));
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn streaming_links_view_peels_tab_blockquote_ref_def() {
    let res = read_view_ra(
        Arc::new(SliceReadAt::new(
            b">\t[ref]: https://example.com\n\nSee [ref]\n".as_slice(),
        )),
        MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
    );
    let rows: Vec<(i64, String, String)> = res
        .batches
        .iter()
        .flat_map(|b| {
            (0..b.len()).filter_map(|r| {
                match (
                    b.columns[2].slice_row_typed_scalar(r),
                    b.columns[3].slice_row_typed_scalar(r),
                    b.columns[7].slice_row_typed_scalar(r),
                ) {
                    (ScalarValue::Utf8(t), ScalarValue::Utf8(h), ScalarValue::Int64(l)) => {
                        Some((l, t, h))
                    }
                    _ => None,
                }
            })
        })
        .collect();
    assert!(
        rows.iter()
            .any(|(l, t, h)| *l == 3 && t == "ref" && h == "https://example.com")
    );
}

#[test]
fn raw_html_block_inside_blockquote_and_list_no_prefix_leak() {
    for (md, exp) in [
        (
            b"> <div>\n> hello\n> </div>\n".as_slice(),
            "<div>\nhello\n</div>",
        ),
        (
            b"- <div>\n  world\n  </div>\n".as_slice(),
            "<div>\nworld\n</div>",
        ),
        (
            b"> <pre>\n>\tfoo\n>   </pre>\n".as_slice(),
            "<pre>\n  foo\n  </pre>",
        ),
    ] {
        assert_eq!(collect_raw_html(&parse_flat(md).0), vec![exp]);
    }
}

#[test]
fn skip_subtree_on_element_tag_skips_attrs_and_children_fires_single_close() {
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
            k: NodeKind,
            r: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            self.events.push(format!("scalar:{k:?}:{r:?}"));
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
            self.events.push(format!(
                "bytes:{kind:?}:{role:?}:{}",
                String::from_utf8_lossy(bytes)
            ));
            if kind == NodeKind::String && role == NodeRole::Key && bytes == b"pre" {
                return ((), SinkAction::SkipSubtree);
            }
            ((), SinkAction::Continue)
        }
    }

    let mut sink = TagSkipSink::default();
    parse_markdown_with_sink(
        b"```rust\nfn hidden() {}\n```\n\nvisible\n",
        &MarkdownOptions::flat(),
        &NeverCancel,
        &mut sink,
    )
    .unwrap();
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
    let md = "> <!-- unclosed comment in blockquote\n\n[c1]: https://comment.example\n\n> <pre> unclosed pre in blockquote\n\n[c2]: https://pre.example\n\n> <div> unclosed div in blockquote\n[c3]: https://div.example\n\n> paragraph inside blockquote\n[c4]: https://para.example\n\n- [l1]: https://list.example\n- [l2]:\n  https://list-ml.example\n  \"List Title\"\n\n[t4]: https://title4.example\n    \"Four Space Title\"\n\nSee [c1] [c2] [c3] [c4] [l1] [l2] [t4]\n";
    let (tape, _) = parse_flat(md.as_bytes());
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

    let lbl999 = "a".repeat(999);
    let src999 = format!("[{lbl999}]: https://ok999.example\n\n[{lbl999}]\n");
    let (t999, _) = parse_flat(src999.as_bytes());
    assert_eq!(
        first_attr_for_key(&t999, b"href"),
        Some("https://ok999.example")
    );

    let lbl1000 = "a".repeat(1000);
    let src1000 = format!("[{lbl1000}]: https://bad1000.example\n\n[{lbl1000}]\n");
    let (t1000, _) = parse_flat(src1000.as_bytes());
    assert!(collect_texts(&t1000).iter().any(|s| s.starts_with("[aaaa")));
}

#[test]
fn validate_thematic_breaks_and_real_nesting_depth() {
    let opts2 = MarkdownOptions {
        max_depth: 2,
        ..Default::default()
    };
    let def = MarkdownOptions::default();
    let long_tb = "- ".repeat(130);

    for (src, opts) in [
        ("- - -\n", &opts2),
        ("* * *\n", &opts2),
        ("_ _ _\n", &opts2),
        ("> - - -\n", &opts2),
        ("-     -     -\n", &opts2),
        (long_tb.as_str(), &def),
    ] {
        assert_eq!(
            validate_markdown(src.as_bytes(), opts, &NeverCancel),
            Ok(())
        );
    }
    let long_tb_spaces = format!("{long_tb}    -\n");
    assert_eq!(
        validate_markdown(long_tb_spaces.as_bytes(), &def, &NeverCancel),
        Ok(())
    );

    for (src, opts) in [
        (format!("{long_tb}x\n"), &def),
        (format!("{long_tb}-- x\n"), &def),
        (String::from("- * -\n"), &opts2),
        ("+ ".repeat(130), &def),
    ] {
        assert_eq!(
            validate_markdown(src.as_bytes(), opts, &NeverCancel),
            Err(MarkdownError::DepthLimitExceeded)
        );
    }
}

#[test]
fn scan_list_fences_post_bq_indented_code_type6_html_and_ref_setext() {
    let opts = MarkdownOptions::default();

    let idx1 = scan_markdown_bytes(
        b"10. ```rust\n    fn ok() {}\n    ```\n\n# After Closed\n",
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (
            idx1.code_blocks.len(),
            idx1.code_blocks[0].lang.as_str(),
            idx1.code_blocks[0].line_end
        ),
        (1, "rust", 3)
    );
    assert_eq!(
        (idx1.headings.len(), idx1.headings[0].title.as_str()),
        (1, "After Closed")
    );

    let idx2 = scan_markdown_bytes(
        b"10. ```rust\n    fn ok() {}\n# Chapter 2\n",
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (
            idx2.code_blocks.len(),
            idx2.headings.len(),
            idx2.headings[0].title.as_str()
        ),
        (1, 1, "Chapter 2")
    );

    let idx3 = scan_markdown_bytes(
        b"- item\n\n> quote\n\n    indented_after_bq()\n",
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (idx3.code_blocks.len(), idx3.code_blocks[0].fence_char),
        (1, b' ')
    );

    let idx4 = scan_markdown_bytes(
        b"- item\n\n # Indented Heading\n\n    indented_after_hdr()\n",
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (
            idx4.headings.len(),
            idx4.code_blocks.len(),
            idx4.code_blocks[0].fence_char
        ),
        (1, 1, b' ')
    );

    let idx5 = scan_markdown_bytes(
        b"<div>\n# Not a heading\n</div>\n\n[ref]: https://example.com\n---\n\n[ref2]:\n  https://example.org\n---\n\n# Real Heading\n",
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (idx5.headings.len(), idx5.headings[0].title.as_str()),
        (1, "Real Heading")
    );
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_views_edge_cases() {
    for md in [
        "| v |\n| --- |\n| 9007199254740993 |\n| 1.5 |\n",
        "| v |\n| --- |\n| 1.5 |\n| 9007199254740993 |\n",
        "| v |\n| --- |\n| 1.5 |\n| 99999999999999999999999 |\n",
    ] {
        let res = read_view(md.as_bytes(), MarkdownView::Tables);
        assert_eq!(res.schema, vec![LogicalType::Variant], "md={md:?}");
        let mut s = String::new();
        for r in 0..res.batches[0].len() {
            let v = res.batches[0].columns[0].slice_row_typed_scalar(r);
            crate::model::write::format_scalar_json(&v, &mut s);
            s.push(',');
        }
        assert!(
            s.contains("9007199254740993") || s.contains("99999999999999999999999"),
            "{s}"
        );
    }

    for (dup, expected_names) in [
        (
            b"| a | a | a_2 |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n".as_slice(),
            vec!["a", "a_2", "a_2_2"],
        ),
        (
            b"| a | a_2 | a |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n".as_slice(),
            vec!["a", "a_2", "a_3"],
        ),
    ] {
        let r = read_view(dup, MarkdownView::Tables);
        assert_eq!(r.names, expected_names);
        assert_eq!(
            r.batches[0].columns[2].slice_row_typed_scalar(0),
            ScalarValue::Int64(3)
        );
    }

    let pre_md = "Preamble [link](https://pre.example).\n\n```rust\nfn pre() {}\n```\n\n# One\n\nSection [link2](https://one.example).\n\n```rust\nfn one() {}\n```\n";
    let pre_ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(pre_md.as_bytes().to_vec()));
    let sec = read_view_ra(Arc::clone(&pre_ra), MarkdownTableOptions::default());
    let code = read_view_ra(
        Arc::clone(&pre_ra),
        MarkdownTableOptions {
            view: MarkdownView::Code,
            ..Default::default()
        },
    );
    let links = read_view_ra(
        pre_ra,
        MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
    );
    assert_eq!(
        sec.batches[0].columns[0].slice_row_typed_scalar(0),
        ScalarValue::Int64(0)
    );
    assert_eq!(
        sec.batches[0].columns[2].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::new())
    );
    for (res, idx_c, slug_c) in [(&code, 4usize, 5usize), (&links, 5, 6)] {
        assert_eq!(
            res.batches[0].columns[idx_c].slice_row_typed_scalar(0),
            ScalarValue::Int64(0)
        );
        assert_eq!(
            res.batches[0].columns[slug_c].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::new())
        );
        assert_eq!(
            res.batches[0].columns[idx_c].slice_row_typed_scalar(1),
            ScalarValue::Int64(1)
        );
        assert_eq!(
            res.batches[0].columns[slug_c].slice_row_typed_scalar(1),
            ScalarValue::Utf8(String::from("one"))
        );
    }

    let links_md = "> ```\n> https://in-bq-fence.example\n> ```\n\n> <!-- unclosed comment in bq\n\nSee [a] [b] [c].\n\n[a]: https://a.test\n[b]: https://b.test\n[c]:\n  https://c.test\n  \"C Title\"\n";
    let lres = read_view(links_md.as_bytes(), MarkdownView::Links);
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

    let cr_lres = read_view_ra(
        Arc::new(NonSliceReadAt(
            b"[r]: https://cr.test\r\rSee [r] and https://cr2.test\r".to_vec(),
        )),
        MarkdownTableOptions {
            view: MarkdownView::Links,
            ..Default::default()
        },
    );
    assert_eq!(cr_lres.batches[0].len(), 2);
    assert_eq!(
        cr_lres.batches[0].columns[7].slice_row_typed_scalar(0),
        ScalarValue::Int64(3)
    );

    let cr_tres = read_view(
        b"| k | v |\r| --- | --- |\r| x | 42 |\r| y | 99 |\r",
        MarkdownView::Tables,
    );
    assert_eq!(
        (cr_tres.names, cr_tres.batches[0].len()),
        (vec![String::from("k"), String::from("v")], 2)
    );
    assert_eq!(
        cr_tres.batches[0].columns[1].slice_row_typed_scalar(1),
        ScalarValue::Int64(99)
    );

    let cr_sres = read_view_opts(
        b"# Top\rline1\rline2\rline3\rline4\r",
        MarkdownTableOptions {
            view: MarkdownView::Sections,
            max_section_bytes: Some(12),
            ..Default::default()
        },
    );
    assert!(cr_sres.batches[0].len() >= 2);
    assert!(
        matches!(cr_sres.batches[0].columns[9].slice_row_typed_scalar(1), ScalarValue::Int64(n) if n > 1)
    );
}

#[test]
fn inline_boundaries_footnotes_and_entity_space_newline() {
    use super::inline::FootnoteDefSet;

    let mut fns = FootnoteDefSet::new();
    fns.insert(String::from("1"));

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
        assert!(
            !nodes.iter().any(|n| matches!(
                n,
                TestInline::Link {
                    is_autolink: true,
                    ..
                }
            )),
            "{blocked:?}"
        );
    }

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
        assert!(nodes.iter().any(|n| matches!(
            n,
            TestInline::Link {
                is_autolink: true,
                ..
            }
        )));
    }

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
    assert!(!contains_link_with_fn(&nested));
    assert!(
        nested
            .iter()
            .any(|n| matches!(n, TestInline::FootnoteRef { label, .. } if label == "1"))
    );
    assert!(
        matches!(&parse_inline_tree("![alt [^1]](img.png)", false, None, Some(&fns))[0], TestInline::Image { src, .. } if src == "img.png")
    );

    assert_eq!(
        parse_inline_tree("foo&#32;\nbar", false, None, None),
        vec![TestInline::Text(String::from("foo \nbar"))]
    );
    assert_eq!(
        parse_inline_tree("foo&#32;&#32;\nbar", false, None, None),
        vec![TestInline::Text(String::from("foo  \nbar"))]
    );
}

#[test]
fn writer_wrap_escaping_cross_node_brackets_and_max_nodes_clamp() {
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
        let src = format!("{prose}\n");
        let (tape, facts) = parse_flat(src.as_bytes());
        let mut out = Vec::new();
        let wopts = MarkdownWriteOptions {
            base: WriteOptions::default(),
            preserve_styles: true,
            max_width: Some(11),
        };
        write_markdown_at(&tape, 0, facts.as_ref(), &wopts, &mut out).unwrap();
        let md_str = String::from_utf8(out).unwrap();
        assert!(md_str.contains('\n'), "expected wrap for {prose:?}");
        assert_eq!(
            find_elem_tags(&parse_flat(md_str.as_bytes()).0),
            vec!["p"],
            "wrapped {prose:?} -> {md_str:?}"
        );
    }

    for md_in in [
        "\\[a*b*](/relative/path)\n",
        "\\[a*b*](https://ex.com)\n",
        "\\[a[0]*b*](/u)\n",
        "*\\[a*b](/u)\n",
        "\\[a`b`]\\[r]\n",
        "\\[a`b`][r]\n\n[r]: https://r.example\n",
    ] {
        let rendered = roundtrip_md_flat(md_in.as_bytes());
        assert!(
            rendered.contains("\\["),
            "expected escaped `[` for {md_in:?}, got {rendered:?}"
        );
        let (t2, _) = parse_flat(rendered.as_bytes());
        assert!(
            !collect_attr_for_key(&t2, b"href")
                .iter()
                .any(|h| matches!(*h, "/relative/path" | "/u"))
        );
    }

    let (tmax, _) = parse_markdown_with_options(
        b"# Ok\n",
        &MarkdownOptions {
            max_nodes: usize::MAX,
            ..MarkdownOptions::flat()
        },
        &NeverCancel,
    )
    .unwrap();
    assert!(tmax.nodes().len() >= 3);
}

#[test]
fn cr_lines_tight_list_defs_bq_code_setext_dash_and_stop_offset() {
    let lf =
        "# Title\n\nHello world\n\n```rust\nfn f() {}\n```\n\n| a | b |\n| - | - |\n| 1 | 2 |\n";
    let crlf = lf.replace('\n', "\r\n");
    let cr = lf.replace('\n', "\r");
    let (t_lf, _) = parse_markdown(lf.as_bytes()).unwrap();
    let (t_crlf, _) = parse_markdown(crlf.as_bytes()).unwrap();
    let (t_cr, _) = parse_markdown(cr.as_bytes()).unwrap();
    assert_eq!(find_elem_tags(&t_lf), find_elem_tags(&t_crlf));
    assert_eq!(find_elem_tags(&t_lf), find_elem_tags(&t_cr));
    for tape in [&t_lf, &t_crlf, &t_cr] {
        let hello = *tape
            .nodes()
            .iter()
            .find(|n| {
                n.kind() == Some(NodeKind::Text) && tape.raw_bytes(**n) == Some(b"Hello world")
            })
            .unwrap();
        assert_eq!(hello.flags() & node_flags::IN_ARENA, 0);
        assert_eq!(
            &tape.src()[hello.lo() as usize..hello.lo() as usize + hello.n() as usize],
            b"Hello world"
        );
    }
    let opts = MarkdownOptions::default();
    let idx_lf = scan_markdown_bytes(lf.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_cr = scan_markdown_bytes(cr.as_bytes(), &opts, &NeverCancel).unwrap();
    assert_eq!(
        (
            idx_lf.headings.len(),
            idx_lf.headings[0].title.as_str(),
            idx_lf.code_blocks.len(),
            idx_lf.tables.len()
        ),
        (
            idx_cr.headings.len(),
            idx_cr.headings[0].title.as_str(),
            idx_cr.code_blocks.len(),
            idx_cr.tables.len()
        )
    );

    let (t_ref, _) = parse_flat(b"- [ref]: https://tight.example\n\n[click][ref]\n");
    assert!(!collect_texts(&t_ref).iter().any(|s| s.contains("[ref]")));
    assert_eq!(
        first_attr_for_key(&t_ref, b"href"),
        Some("https://tight.example")
    );

    let (t_fn, _) = parse_flat(b"- [^1]: note body\n\nSee[^1].\n");
    assert!(find_elem_tags(&t_fn).contains(&String::from("div")));
    assert!(
        t_fn.nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr) && t_fn.raw_bytes(*n) == Some(b"fn-1"))
    );

    for bq_in in [
        b">     code\noutside\n".as_slice(),
        b"> para\n>\n>     code\noutside\n",
        b"> Title\n> ==\n>     code\noutside\n",
    ] {
        assert_followed_by_p(bq_in, b"blockquote");
    }

    for raw in [b"Title\n\\--\n".as_slice(), b"Title\n\\-- \nnext\n"] {
        assert_eq!(find_elem_tags(&parse_flat(raw).0), vec!["p"]);
        let rendered = roundtrip_md_flat(raw);
        assert_eq!(
            find_elem_tags(&parse_flat(rendered.as_bytes()).0),
            vec!["p"]
        );
    }

    struct StopOnOpenNth {
        target: usize,
        seen: usize,
    }
    impl DemandSink for StopOnOpenNth {
        type Regs = ();
        fn init_regs(&mut self) {}
        fn finish_regs(&mut self, (): ()) {}
        fn on_open(&mut self, (): (), _: u64, kind: NodeKind, _: NodeRole) -> ((), SinkAction) {
            if kind == NodeKind::Element {
                self.seen += 1;
                if self.seen == self.target {
                    return ((), SinkAction::Stop);
                }
            }
            ((), SinkAction::Continue)
        }
        fn on_close(&mut self, (): (), _: u64, _: NodeKind) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar(
            &mut self,
            (): (),
            _: u64,
            _: u32,
            _: NodeKind,
            _: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
        fn on_scalar_bytes(
            &mut self,
            (): (),
            _: &[u8],
            _: NodeKind,
            _: NodeRole,
            _: u16,
        ) -> ((), SinkAction) {
            ((), SinkAction::Continue)
        }
    }

    let doc = "First para\n\n```rust\nlet x = 1;\n```\n\n> quoted line\n\n- item one\n";
    for (target, expected_off) in [
        (1, 0),
        (2, doc.find("```rust").unwrap()),
        (4, doc.find("> quoted").unwrap()),
        (6, doc.find("- item").unwrap()),
    ] {
        let mut s = StopOnOpenNth { target, seen: 0 };
        assert_eq!(
            parse_markdown_with_sink(
                doc.as_bytes(),
                &MarkdownOptions::flat(),
                &NeverCancel,
                &mut s
            )
            .unwrap(),
            expected_off
        );
    }
}

#[test]
fn block_scan_html345_long_fences_nested_lists_and_bq_html_index() {
    let m4_doc = "<![CDATA[\n\n[fake_cdata]: https://bad.example\n]]>\n\n<?php\n\n[fake_pi]: https://bad.example\n?>\n\n<!DOCTYPE\n\n[fake_decl]: https://bad.example\n>\n\n10. item\n\n    [real_list]: https://list.example\n\n10. item2\n    ```rust\n    [fake_fence]: https://bad.example\n    ```\n\n[fake_cdata] [fake_pi] [fake_decl] [fake_fence] [real_list]\n";
    assert_eq!(
        collect_attr_for_key(&parse_flat(m4_doc.as_bytes()).0, b"href"),
        vec!["https://list.example"]
    );

    let opts = MarkdownOptions::default();
    let bqs = "> ".repeat(130);
    let f70 = "`".repeat(70);
    for (doc, exp) in [
        (
            format!("```\n```{}x\n{bqs}ok\n```\n", " ".repeat(64)),
            Ok(()),
        ),
        (
            format!("```{}x`\n{bqs}bad\n", "a".repeat(64)),
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (
            format!("{f70}\n{}\n{bqs}ok\n{f70}\n", "`".repeat(64)),
            Ok(()),
        ),
        (
            format!("{f70}\n{f70}\n{bqs}bad\n"),
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (format!("```{bqs}x`\n"), Ok(())),
    ] {
        assert_eq!(validate_markdown(doc.as_bytes(), &opts, &NeverCancel), exp);
    }

    let idx_s3 = scan_markdown_bytes(
        b"- - - item\n      ```rust\n      fn nested() {}\n      ```\n",
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (
            idx_s3.code_blocks.len(),
            idx_s3.code_blocks[0].lang.as_str(),
            idx_s3.code_blocks[0].strip_cols
        ),
        (1, "rust", 0)
    );
    assert_eq!(idx_s3.code_prefix_ops(&idx_s3.code_blocks[0]), &[2, 2, 2]);

    let n3_doc = "> <!--\n> ```rust\n> fn in_comment() {}\n> ```\n> -->\n\n> <![CDATA[\n> ```rust\n> fn in_cdata() {}\n> ```\n> ]]>\n\n> <?php\n> ```rust\n> fn in_pi() {}\n> ```\n> ?>\n\n> <!DOCTYPE\n> ```rust\n> fn in_decl() {}\n> ```\n> >\n\n> <pre>\n> ```rust\n> fn in_pre() {}\n> ```\n> </pre>\n\n> ```rust\n> fn real_code() {}\n> ```\n";
    let idx_n3 = scan_markdown_bytes(n3_doc.as_bytes(), &opts, &NeverCancel).unwrap();
    assert_eq!(idx_n3.code_blocks.len(), 1);
    assert_eq!(idx_n3.code_prefix_ops(&idx_n3.code_blocks[0]), &[0]);
}

#[cfg(feature = "__columnar")]
#[test]
fn columnar_cr_bom_code_strip_list_fence_and_preamble_tables() {
    let cr_doc = b"| k | v |\r| - | - |\r| a | 42 |\r\r[ok](https://cr.example)\r";
    let tbl_cr = read_view(cr_doc, MarkdownView::Tables);
    assert_eq!(tbl_cr.names, vec!["k", "v"]);
    assert_eq!(
        tbl_cr.batches[0].columns[1].slice_row_typed_scalar(0),
        ScalarValue::Int64(42)
    );
    assert_eq!(
        read_view(cr_doc, MarkdownView::Links).batches[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("https://cr.example"))
    );

    let m4_links = b"<![CDATA[\n\n[fake](https://bad.example)\n[fake_ref]: https://bad.example\n]]>\n\n10. item\n\n    [a]: https://list-ref.example\n\n10. item2\n    ```rust\n    [fake_in_fence](https://bad.example)\n    ```\n\n[ok][a]\n";
    let res_m4 = read_view(m4_links, MarkdownView::Links);
    assert_eq!((res_m4.batches.len(), res_m4.batches[0].len()), (1, 1));
    assert_eq!(
        res_m4.batches[0].columns[3].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("https://list-ref.example"))
    );

    let bom_md = b"\xEF\xBB\xBF[ref]: https://bom.example\n\n[click][ref]\n";
    for ra in [
        Arc::new(SliceReadAt::new(bom_md.as_slice())) as Arc<dyn ReadAt>,
        Arc::new(OwnedReadAt::from_vec(bom_md.to_vec())) as Arc<dyn ReadAt>,
    ] {
        let r = read_view_ra(
            ra,
            MarkdownTableOptions {
                view: MarkdownView::Links,
                ..Default::default()
            },
        );
        assert_eq!((r.batches.len(), r.batches[0].len()), (1, 1));
        assert_eq!(
            r.batches[0].columns[3].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("https://bom.example"))
        );
    }

    let code_md = b"> ```rust\n> let a = 1;\n> ```\n\n  ```rust\n  let b = 2;\n   let c = 3;\n  ```\n\n>   ```rust\n>   let d = 4;\n>   ```\n\n- - - item\n      ```rust\n      let e = 5;\n      ```\n";
    let res_code = read_view(code_md, MarkdownView::Code);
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

    let pre_tbl = b"| a | b |\n| - | - |\n| 1 | 2 |\n\n# Sec\n\n| a | b |\n| - | - |\n| 3 | 4 |\n";
    let sec = read_view(pre_tbl, MarkdownView::Sections);
    let tbls = read_view_opts(
        pre_tbl,
        MarkdownTableOptions {
            view: MarkdownView::Tables,
            all_sheets: true,
            ..Default::default()
        },
    );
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
    let opts = MarkdownOptions::default();

    let idx_atx = scan_markdown_bytes(
        b"- item\n\n  # Inner heading\n\n# Top Heading\n",
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (idx_atx.headings.len(), idx_atx.headings[0].title.as_str()),
        (1, "Top Heading")
    );
    assert!(
        scan_markdown_bytes(b"- item\n\n  para\n---\n", &opts, &NeverCancel)
            .unwrap()
            .headings
            .is_empty()
    );
    assert!(
        scan_markdown_bytes(
            b"- item\n\n  | a | b |\n  | - | - |\n  | 1 | 2 |\n",
            &opts,
            &NeverCancel
        )
        .unwrap()
        .tables
        .is_empty()
    );

    let stairs: String = (0..140)
        .map(|i| format!("{}- item\n", " ".repeat(i)))
        .collect();
    assert!(parse_markdown(stairs.as_bytes()).is_ok());
    assert!(scan_markdown_bytes(stairs.as_bytes(), &opts, &NeverCancel).is_ok());
    assert_eq!(
        validate_markdown_read_at(&SliceReadAt::new(stairs.as_bytes()), &opts, &NeverCancel),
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
        scan_markdown_bytes(deep_nested.as_bytes(), &opts, &NeverCancel),
        Err(MarkdownError::DepthLimitExceeded)
    );
    assert_eq!(
        validate_markdown_read_at(
            &SliceReadAt::new(deep_nested.as_bytes()),
            &opts,
            &NeverCancel
        ),
        Err(MarkdownError::DepthLimitExceeded)
    );

    let m3_doc =
        b"<span>\n[fake_t7]: https://bad.example\n# Not A Heading\n\n[fake_t7]\n\n# Real Heading\n";
    assert_eq!(first_attr_for_key(&parse_flat(m3_doc).0, b"href"), None);
    let idx_m3 = scan_markdown_bytes(m3_doc, &opts, &NeverCancel).unwrap();
    assert_eq!(
        (idx_m3.headings.len(), idx_m3.headings[0].title.as_str()),
        (1, "Real Heading")
    );
    let idx_m3p =
        scan_markdown_bytes(b"para\n<span>\n# Real After Para\n", &opts, &NeverCancel).unwrap();
    assert_eq!(
        (idx_m3p.headings.len(), idx_m3p.headings[0].title.as_str()),
        (1, "Real After Para")
    );

    for bq_in in [
        b"> <pre>\n> code\noutside\n".as_slice(),
        b"> <!--\n> comment\noutside\n",
        b"> <span>\n> html\noutside\n",
        b"> para\n> <pre>\n> code\noutside\n",
    ] {
        assert_followed_by_p(bq_in, b"blockquote");
    }

    for (left, right, expect_no_a) in [
        ("[foo ]", "(https://example.com)", false),
        ("[foo ]", "(/relative)", true),
        ("[a[b]]", "(/relative)", true),
    ] {
        let mut b = TestTapeBuilder::new_doc();
        b.open_elem(b"p", &[])
            .text(left.as_bytes())
            .open_elem(b"span", &[])
            .text(right.as_bytes())
            .close_elem()
            .close_elem();
        let rendered = write_md_str(&b.finish_doc(), None);
        assert!(rendered.starts_with("\\["), "got {rendered:?}");
        let (rt, _) = parse_flat(rendered.as_bytes());
        if expect_no_a {
            assert_eq!(find_elem_tags(&rt), vec!["p"]);
        } else {
            assert!(collect_texts(&rt).iter().any(|s| s.starts_with("[foo ](")));
        }
    }

    let s1_doc = b"<pre>\n</script>\n# After\n";
    assert!(find_elem_tags(&parse_flat(s1_doc).0).contains(&String::from("h1")));
    let idx_s1 = scan_markdown_bytes(s1_doc, &opts, &NeverCancel).unwrap();
    assert_eq!(
        (idx_s1.headings.len(), idx_s1.headings[0].title.as_str()),
        (1, "After")
    );
    assert_eq!(
        first_attr_for_key(
            &parse_flat(b"<textarea>\n</STYLE>\n[ok]: https://s1.example\n\n[ok]\n").0,
            b"href"
        ),
        Some("https://s1.example")
    );

    let bq_150 = "> ".repeat(150);
    for (doc, exp) in [
        (format!("> ```\n{bq_150}\n> ```\n"), Ok(())),
        (format!("> > ```\n> {bq_150}\n> > ```\n"), Ok(())),
        (
            format!("{bq_150}\n"),
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (
            format!("> ```\n> ```\n{bq_150}\n"),
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (
            format!("> ```\n\n{bq_150}\n"),
            Err(MarkdownError::DepthLimitExceeded),
        ),
    ] {
        assert_eq!(
            validate_markdown_read_at(&SliceReadAt::new(doc.as_bytes()), &opts, &NeverCancel),
            exp
        );
    }

    for (tag, url) in [
        ("<div>", "https://t6-blank.example"),
        ("<span>", "https://t7-blank.example"),
    ] {
        let doc = format!("- {tag}\n  hello\n\n  para in list\n[r]: {url}\n\n[r]\n");
        assert_eq!(
            first_attr_for_key(&parse_flat(doc.as_bytes()).0, b"href"),
            Some(url)
        );
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn section_split_cap1_crlf_and_top_level_code_crlf_norm() {
    let res_sec = read_view_opts(
        b"# H\r\na\r\nb\r\n",
        MarkdownTableOptions {
            view: MarkdownView::Sections,
            max_section_bytes: Some(1),
            ..Default::default()
        },
    );
    let (mut joined, mut max_line_end) = (String::new(), 0i64);
    for batch in &res_sec.batches {
        for r in 0..batch.len() {
            if let ScalarValue::Utf8(chunk) = batch.columns[5].slice_row_typed_scalar(r) {
                assert!(!chunk.ends_with('\r'));
                joined.push_str(&chunk);
            }
            if let ScalarValue::Int64(le) = batch.columns[10].slice_row_typed_scalar(r) {
                max_line_end = max_line_end.max(le);
            }
        }
    }
    assert_eq!((joined.as_str(), max_line_end), ("# H\r\na\r\nb\r\n", 3));

    for raw in [
        b"```rust\r\nlet a = 1;\r\nlet b = 2;\r\n```\r\n".as_slice(),
        b"```rust\rlet a = 1;\rlet b = 2;\r```\r",
    ] {
        let res = read_view(raw, MarkdownView::Code);
        assert_eq!(res.batches[0].len(), 1);
        assert_eq!(
            res.batches[0].columns[3].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("let a = 1;\nlet b = 2;\n"))
        );
    }
}

#[test]
fn validate_stream_list_fences_indented_bq_and_digit_lines() {
    let opts = |d: usize| MarkdownOptions {
        max_depth: d,
        ..Default::default()
    };
    let (o2, o3, o4) = (opts(2), opts(3), opts(4));

    for (doc, o, exp) in [
        (
            "- a\n  - b\n    ```\n    - - - - not a list\n    ```\n",
            &o3,
            Ok(()),
        ),
        ("- ```\n  - - - - not a list\n  ```\n", &o3, Ok(())),
        ("1. ```\n   - - - - not a list\n   ```\n", &o3, Ok(())),
        (
            "- item\n  ```\n\n  - - - - still fenced after blank\n  ```\n",
            &o3,
            Ok(()),
        ),
        (
            "- item\n  ```\n  code\n> > > > deep\n",
            &o3,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (
            "- item\n  ```\n  code\n  ```\n> > > > deep after close\n",
            &o3,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (
            "- - - - ```\n  code\n  ```\n",
            &o3,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (
            "- a\n  - b\n    > > > > > > > > deep\n",
            &o4,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        (
            "- a\n  > > > x\n",
            &o3,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        ("- a\n  > > x\n", &o3, Ok(())),
        (
            "- a\n  > b\n  - c\n    - d\n      - e\n",
            &o3,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        ("- a\n\n1\n  - b\n    - c\n", &o2, Ok(())),
        ("- a\n\n123456789\n  - b\n    - c\n", &o2, Ok(())),
        ("- a\n\n_\n  - b\n    - c\n", &o2, Ok(())),
        (
            "- a\n1\n  - b\n    - c\n",
            &o2,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        ("- a\n1\n  - b\n    - c\n", &o3, Ok(())),
        (
            "- a\n123456789\n  - b\n    - c\n",
            &o2,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        ("- a\n123456789\n  - b\n    - c\n", &o3, Ok(())),
        (
            "- a\n_\n  - b\n    - c\n",
            &o2,
            Err(MarkdownError::DepthLimitExceeded),
        ),
        ("- a\n_\n  - b\n    - c\n", &o3, Ok(())),
    ] {
        assert_eq!(
            validate_markdown_read_at(&SliceReadAt::new(doc.as_bytes()), o, &NeverCancel),
            exp,
            "doc={doc:?}"
        );
    }
}

#[test]
fn index_builder_inner_para_blocks_type7_and_type7_rejects_self_closing_type1() {
    use super::inline::is_html_block_type7_line;

    let opts = MarkdownOptions::default();
    for doc in [
        "> paragraph\n> <span class=\"x\">\n> ```rust\n> fn main() {}\n> ```\n",
        "- paragraph\n  <span class=\"x\">\n  ```rust\n  fn main() {}\n  ```\n",
    ] {
        let idx = scan_markdown_bytes(doc.as_bytes(), &opts, &NeverCancel).unwrap();
        assert_eq!(
            (idx.code_blocks.len(), idx.code_blocks[0].lang.as_str()),
            (1, "rust")
        );
    }
    for doc in [
        "> <span class=\"x\">\n> ```rust\n> fn main() {}\n> ```\n",
        "- <span class=\"x\">\n  ```rust\n  fn main() {}\n  ```\n",
        "> # Heading\n> <span class=\"x\">\n> ```rust\n> fn main() {}\n> ```\n",
    ] {
        assert_eq!(
            scan_markdown_bytes(doc.as_bytes(), &opts, &NeverCancel)
                .unwrap()
                .code_blocks
                .len(),
            0
        );
    }

    for rejected in ["<pre/>", "<script/>", "<style/>", "<textarea/>", "<PRE/>"] {
        assert!(!is_html_block_type7_line(rejected));
        assert!(
            find_elem_tags(&parse_flat(format!("{rejected}\n# After\n").as_bytes()).0)
                .contains(&String::from("h1"))
        );
    }
    assert!(!is_html_block_type7_line("<PRE />"));
    assert!(is_html_block_type7_line("</pre>"));
    assert!(is_html_block_type7_line("<pre-x>"));
}

#[test]
fn writer_balanced_brackets_and_tilde_boundary_escaping() {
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
        let (t1, f1) = parse_flat(md_in.as_bytes());
        let rendered = write_md_str(&t1, f1.as_ref());
        assert!(rendered.contains(expect_escaped), "rendered={rendered:?}");
        let (t2, _) = parse_flat(rendered.as_bytes());
        assert_eq!(find_elem_tags(&t2), find_elem_tags(&t1));
        assert_eq!(collect_text_concat(&t2), expected_text);
    }

    let mut b = TestTapeBuilder::new_doc();
    b.open_elem(b"p", &[])
        .text(b"[foo ]")
        .open_elem(b"span", &[])
        .text(b"(https://example.com)")
        .close_elem()
        .close_elem();
    let span_md = write_md_str(&b.finish_doc(), None);
    assert!(span_md.contains("\\[foo ]"));
    assert!(
        collect_texts(&parse_flat(span_md.as_bytes()).0)
            .iter()
            .any(|s| s.starts_with("[foo ]("))
    );

    assert_eq!(roundtrip_md_flat(b"a ~ b\n"), "a ~ b\n");
    for tilde_in in [b"*a*\\~*b*\\~*c*\n".as_slice(), b"*a*\\~ b \\~*c*\n"] {
        let (t1, f1) = parse_flat(tilde_in);
        assert!(!find_elem_tags(&t1).contains(&String::from("del")));
        let rendered = write_md_str(&t1, f1.as_ref());
        assert_eq!(
            find_elem_tags(&parse_flat(rendered.as_bytes()).0),
            find_elem_tags(&t1)
        );
    }
}

#[test]
fn list_item_lazy_continuation_state_machine() {
    for doc in [
        b"- ```\n  code\noutside\n".as_slice(),
        b"- <div>\n  html\noutside\n",
        b"- # Heading\noutside\n",
        b"- <span>\n  html\noutside\n",
    ] {
        assert_followed_by_p(doc, b"ul");
    }
    assert_eq!(
        find_elem_tags(&parse_flat(b"- para\n<span>\n").0),
        vec!["ul", "li"]
    );
    assert_eq!(
        find_elem_tags(&parse_flat(b"1. a\n2. b\n").0),
        vec!["ol", "li", "li"]
    );
}

#[test]
fn block_and_inline_state_machine_edges() {
    use super::block::{LineStartKind, SlugDedupTable, classify_line_start};
    use super::inline_fast::{InlineEmitSink, InlineScratch};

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
            self.0.push_str(&format!("<!--{body}-->"));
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
            self.0.push_str(&format!("<code>{s}</code>"));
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
            self.0.push_str(&format!("<a href=\"{href}\""));
            if let Some(t) = title {
                self.0.push_str(&format!(" title=\"{t}\""));
            }
            self.0.push('>');
        }
        fn on_close_link(&mut self) {
            self.0.push_str("</a>");
        }
        fn on_image(&mut self, src: &str, alt: &str, _: Option<&str>) {
            self.0
                .push_str(&format!("<img src=\"{src}\" alt=\"{alt}\" />"));
        }
        fn on_footnote_ref(&mut self, label: &'a str, _: &str) {
            self.0.push_str(&format!("[^{label}]"));
        }
    }

    let render_fast = |input: &str| -> String {
        let mut sc = InlineScratch::new();
        let mut sink = HtmlSink(String::new());
        sc.parse_and_emit(input, None, None, &mut sink);
        sink.0
    };

    let (bq_t, _) = parse_flat(b"> # Heading\n\n[!NOTE]\n");
    assert!(
        !bq_t
            .nodes()
            .iter()
            .any(|n| bq_t.raw_bytes(*n) == Some(b"data-callout"))
    );
    let (li_t, _) = parse_flat(b"- # Heading\n\n[x] para\n");
    assert!(
        !li_t
            .nodes()
            .iter()
            .any(|n| li_t.raw_bytes(*n) == Some(b"data-task"))
    );

    assert!(
        render_flat_html_no_attrs("[a]: https://example.com\n    code\n")
            .contains("<pre><code>code\n</code></pre>")
    );
    assert!(!render_flat_html_no_attrs("    [a]: https://example.com\n[a]\n").contains("<a "));

    let mut s1 = SlugDedupTable::new(16, 42);
    let (o0, l0) = s1.intern_title("Hello World");
    let (o1, l1) = s1.intern_title("Hello World");
    assert_eq!(
        (s1.get_str(o0, l0), s1.get_str(o1, l1)),
        ("hello-world", "hello-world-1")
    );
    let mut s2 = SlugDedupTable::new(16, 999);
    let (o2, l2) = s2.intern_title("Hello World");
    assert_eq!(s2.get_str(o2, l2), "hello-world");

    let deep_33 = format!("[a]({}x{})", "(".repeat(33), ")".repeat(33));
    for (input, expected) in [
        ("*a***b*", "<em>a</em>*<em>b</em>"),
        ("[*a](u) b*", "<a href=\"u\">*a</a> b*"),
        ("![*a](u) b*", "<img src=\"u\" alt=\"*a\" /> b*"),
        (
            "[a](<foo>bar) [b](https://ok.com)",
            "[a](<foo>bar) <a href=\"https://ok.com\">b</a>",
        ),
        (
            "[a](<unclosed [b](https://ok.com)",
            "[a](<unclosed <a href=\"https://ok.com\">b</a>",
        ),
        (
            "[a](foo(bar)[b](https://ok.com)",
            "[a](foo(bar)<a href=\"https://ok.com\">b</a>",
        ),
        (
            "![foo *bar*](train.jpg)",
            "<img src=\"train.jpg\" alt=\"foo bar\" />",
        ),
        ("![***foo*](img)", "<img src=\"img\" alt=\"**foo\" />"),
        (
            "![see <https://x.io>](img)",
            "<img src=\"img\" alt=\"see https://x.io\" />",
        ),
        ("_a_@example.com", "<em>a</em>@example.com"),
        ("xmailto:a@b.com", "xmailto:a@b.com"),
        ("[a](<u>\"t\")", "[a](<u>\"t\")"),
        ("[a](<u> \"t\")", "<a href=\"u\" title=\"t\">a</a>"),
        ("[a](<u\x01>)", "<a href=\"u\x01\">a</a>"),
        ("[a](u\x01)", "[a](u\x01)"),
        (deep_33.as_str(), deep_33.as_str()),
        ("`\na\n`", "<code>a</code>"),
        ("a  \n  b", "a<br />b"),
        ("www.foo", "www.foo"),
        ("http://a", "http://a"),
    ] {
        assert_eq!(render_fast(input), expected, "input={input:?}");
    }

    let huge_stars = "*".repeat(400);
    let huge_src = format!("{huge_stars}x{huge_stars}");
    let (deep_tape, _) = parse_markdown_with_options(
        huge_src.as_bytes(),
        &MarkdownOptions {
            max_depth: 50,
            ..MarkdownOptions::flat()
        },
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        find_elem_tags(&deep_tape)
            .iter()
            .filter(|t| matches!(t.as_str(), "strong" | "em"))
            .count(),
        50
    );
    let run_10k = "**********".repeat(1_000);
    let _ = render_fast(&format!("{run_10k}x{run_10k}"));

    assert_eq!(
        render_flat_html_no_attrs("hello\n  world\n"),
        "<p>hello\nworld</p>"
    );
    assert_eq!(
        render_flat_html_no_attrs("    foo\n"),
        "<pre><code>foo\n</code></pre>"
    );
    assert_eq!(
        render_flat_html_no_attrs("> ```\n> foo\n> ```\n"),
        "<blockquote><pre><code>foo\n</code></pre></blockquote>"
    );
    let tbl_html = render_flat_html_no_attrs("Intro\na | b\n- | -\n1 | 2\n");
    assert!(tbl_html.contains("<p>Intro</p>") && tbl_html.contains("<table>"));

    let opts = MarkdownOptions::default();
    assert_eq!(
        scan_markdown_bytes(b"---\ntitle: Hi\n---\n\nBody\n", &opts, &NeverCancel)
            .unwrap()
            .stats
            .lines,
        5
    );
    assert_eq!(
        classify_line_start("| --- | :---: |"),
        LineStartKind::BlockMarker
    );
    assert_eq!(classify_line_start("--- | ---"), LineStartKind::BlockMarker);
    assert_eq!(
        scan_markdown_bytes(b"---\na: 1\n---\n\xEF\xBB\xBF# H1\n", &opts, &NeverCancel)
            .unwrap()
            .headings
            .len(),
        0
    );
    assert!(
        scan_markdown_bytes(b"> - a\n", &opts, &NeverCancel)
            .unwrap()
            .stats
            .max_depth
            >= 2
    );
}

#[test]
fn commonmark_and_gfm_edge_cases() {
    use super::inline_fast::{InlineEmitSink, InlineScratch};

    fn list_is_loose(tape: &TreeTape<'_>, facts: Option<&TreeFacts>) -> Vec<bool> {
        tape.nodes()
            .iter()
            .enumerate()
            .filter(|&(i, &n)| {
                n.kind() == Some(NodeKind::Element)
                    && matches!(
                        tape.nodes().get(i + 1).and_then(|t| tape.raw_bytes(*t)),
                        Some(b"ul" | b"ol")
                    )
            })
            .map(|(i, _)| {
                facts.is_some_and(|f| {
                    f.facts_for(i as u32)
                        .iter()
                        .any(|fe| fe.kind == FactKind::Style(FactStyle::LooseList))
                })
            })
            .collect()
    }

    // Linear-time DoS guards.
    for pat in [
        format!("{}{}", "*a ".repeat(20_000), " a*".repeat(20_000)),
        format!(
            "{}{}{}",
            "*a ".repeat(15_000),
            "_x ".repeat(15_000),
            " a*".repeat(15_000)
        ),
        format!(
            "{}{}{}",
            "[".repeat(10_000),
            " ".repeat(10_000),
            "]".repeat(10_000)
        ),
        "<a x=\"".repeat(20_000),
        "<a x='".repeat(20_000),
        format!("{} y=\"unclosed", "<a x=' ".repeat(10_000)),
        "www._".repeat(20_000),
    ] {
        let _ = parse_flat(pat.as_bytes());
    }

    // Top-level Setext heading closes previous `<section>`.
    let (sec_tape, _) = parse_markdown_with_options(
        b"# First\n\nSecond\n======\n",
        &MarkdownOptions {
            group_sections: true,
            ..Default::default()
        },
        &NeverCancel,
    )
    .unwrap();
    let (mut top_sections, mut c, doc_end) = (0usize, 1usize, sec_tape.next_sibling(0));
    while c < doc_end {
        if sec_tape.nodes()[c].kind() == Some(NodeKind::Element)
            && sec_tape.raw_bytes(sec_tape.nodes()[c + 1]) == Some(b"section")
        {
            top_sections += 1;
        }
        c = sec_tape.next_sibling(c);
    }
    assert_eq!(top_sections, 2);

    // Tight vs loose list cases.
    for (src, exp) in [
        ("- a\n  - sub1\n\n- b\n", vec![true, false]),
        ("- > a\n  >\n  > b\n- c\n", vec![false]),
        ("- a\n  - b\n\n  - c\n- d\n", vec![false, true]),
        ("- a\n  ```\n  x\n\n  y\n  ```\n- b\n", vec![false]),
        ("- a\n\n  [^fn]: note\n", vec![true]),
        ("- a\n  - > b\n\n- c\n", vec![true, false]),
        ("- <div>\n  a\n\n- b\n", vec![true]),
        ("- <div>\n  a\n\n  b\n", vec![true]),
        ("-     a\n\n- b\n", vec![true]),
        ("-     a\n\n  b\n", vec![true]),
        ("-     a\n\n      b\n- c\n", vec![false]),
    ] {
        let (t, f) =
            parse_markdown_with_options(src.as_bytes(), &MarkdownOptions::default(), &NeverCancel)
                .unwrap();
        assert_eq!(list_is_loose(&t, f.as_ref()), exp, "src={src:?}");
    }

    // Table-driven HTML rendering assertions (CommonMark + GFM autolinks, lazy continuation, refs, tables).
    for (md, expected) in [
        (
            "[foo]: /url\n\n[foo][bar",
            "<p><a href=\"/url\">foo</a>[bar</p>",
        ),
        (
            "> [foo]: /url\nbar\n",
            "<blockquote></blockquote><p>bar</p>",
        ),
        (
            "-\n  foo\n\n  bar\n",
            "<ul><li><p>foo</p><p>bar</p></li></ul>",
        ),
        (
            "_https://example.com_",
            "<p><em><a href=\"https://example.com\">https://example.com</a></em></p>",
        ),
        (
            "__https://example.com__",
            "<p><strong><a href=\"https://example.com\">https://example.com</a></strong></p>",
        ),
        (
            "_www.example.com_",
            "<p><em><a href=\"http://www.example.com\">www.example.com</a></em></p>",
        ),
        (
            "_foo@bar.com_",
            "<p><em><a href=\"mailto:foo@bar.com\">foo@bar.com</a></em></p>",
        ),
        (
            "__foo@bar.com__",
            "<p><strong><a href=\"mailto:foo@bar.com\">foo@bar.com</a></strong></p>",
        ),
        (
            "https://example.com\\*tail",
            "<p><a href=\"https://example.com\">https://example.com</a>*tail</p>",
        ),
        ("foo\\_bar@example.com", "<p>foo_bar@example.com</p>"),
        ("\\*https://example.com", "<p>*https://example.com</p>"),
        ("\\_www.example.com", "<p>_www.example.com</p>"),
        ("\\(https://example.com", "<p>(https://example.com</p>"),
        ("https://example.com_/", "<p>https://example.com_/</p>"),
        ("foo \nbar\n", "<p>foo\nbar</p>"),
        ("foo\t\nbar\n", "<p>foo\nbar</p>"),
        (
            "> ```\n>\n> ```\n",
            "<blockquote><pre><code>\n</code></pre></blockquote>",
        ),
        ("[foo]:\n===\n", "<h1>[foo]:</h1>"),
        ("[foo]:\n---\n", "<h2>[foo]:</h2>"),
        (
            "![foo ![bar *baz*](u2) [link](u3) **raw](u1)",
            "<p><img src=\"u1\" alt=\"foo bar baz link **raw\"></img></p>",
        ),
        (
            "a@b._https://example.com",
            "<p><a href=\"mailto:a@b._https\">a@b._https</a>://example.com</p>",
        ),
        (
            "foo._bar@example.com",
            "<p><a href=\"mailto:foo._bar@example.com\">foo._bar@example.com</a></p>",
        ),
        (
            "mailto:foo._bar@example.com",
            "<p><a href=\"mailto:foo._bar@example.com\">mailto:foo._bar@example.com</a></p>",
        ),
        (
            "foo_bar_@example.com",
            "<p><a href=\"mailto:foo_bar_@example.com\">foo_bar_@example.com</a></p>",
        ),
        ("a.b-c_d@a.b_", "<p>a.b-c_d@a.b_</p>"),
        (
            "[foo]: /url\n\n[foo][   ]",
            "<p><a href=\"/url\">foo</a>[   ]</p>",
        ),
        (
            "> foo\n    bar\n",
            "<blockquote><p>foo\nbar</p></blockquote>",
        ),
        ("> Foo\n===\n", "<blockquote><p>Foo\n===</p></blockquote>"),
        ("- Foo\n===\n", "<ul><li>Foo\n===</li></ul>"),
        ("> Foo\n--\n", "<blockquote><p>Foo\n--</p></blockquote>"),
        (
            "> Foo\n---\n",
            "<blockquote><p>Foo</p></blockquote><hr></hr>",
        ),
        ("<a x=\"<b>\" ", "<p><a x=\"<b>\"</p>"),
        (
            "www._http://example.com",
            "<p>www._<a href=\"http://example.com\">http://example.com</a></p>",
        ),
        (
            "www._www.a.b.._www.ok.com",
            "<p>www._www.a.b.._<a href=\"http://www.ok.com\">www.ok.com</a></p>",
        ),
        (
            "__foo_ bar_@example.com",
            "<p><em><em>foo</em> bar</em>@example.com</p>",
        ),
        (
            "_foo a@b.com_",
            "<p><em>foo <a href=\"mailto:a@b.com\">a@b.com</a></em></p>",
        ),
        ("foo._bar@baz.com_", "<p>foo.<em>bar@baz.com</em></p>"),
        ("a@.b.c", "<p>a@.b.c</p>"),
        ("a@b..c", "<p>a@b..c</p>"),
        ("a@b.c...", "<p><a href=\"mailto:a@b.c\">a@b.c</a>...</p>"),
        ("> foo\n-\n", "<blockquote><p>foo\n-</p></blockquote>"),
        ("> foo\n1.\n", "<blockquote><p>foo\n1.</p></blockquote>"),
        (
            "> foo\n- bar\n",
            "<blockquote><p>foo</p></blockquote><ul><li>bar</li></ul>",
        ),
        (
            "[a]: <https://example.com>\"title\"\n\n[a]",
            "<p>[a]: <a href=\"https://example.com\">https://example.com</a>\"title\"</p><p>[a]</p>",
        ),
        (
            "[a]: <https://example.com> \"title\"\n\n[a]",
            "<p><a href=\"https://example.com\" title=\"title\">a</a></p>",
        ),
        (
            "- [ ]\n  | a | b |\n  | - | - |\n\n- next\n",
            "<ul><li data-task=\"unchecked\"><input type=\"checkbox\" disabled=\"\"></input><table><thead><tr><th>a</th><th>b</th></tr></thead></table></li><li><p>next</p></li></ul>",
        ),
    ] {
        assert_eq!(render_html(md.as_bytes()), expected, "md={md:?}");
    }

    assert!(!render_html(b"- [ ]\n  | --- |\n").contains("<table>"));
    assert!(
        render_html(format!("[foo]: /url\n\n[foo][{}]", "\\a".repeat(500)).as_bytes())
            .starts_with("<p><a href=\"/url\">foo</a>[")
    );
    assert!(
        render_html(format!("{}a.b@ www.ok.com", "www._".repeat(20_000)).as_bytes())
            .ends_with("<a href=\"http://www.ok.com\">www.ok.com</a></p>")
    );

    let cap_opts = MarkdownOptions {
        max_depth: 0,
        ..MarkdownOptions::flat()
    };
    assert_eq!(render_html_with_opts(b"~a~", &cap_opts), "<p>~a~</p>");
    assert_eq!(render_html_with_opts(b"~~a~~", &cap_opts), "<p>~~a~~</p>");

    // Index / Stats accuracy.
    let opts = MarkdownOptions::default();
    let doc11 = b"# [Top](https://a.com) ###\n\n| h |\n| - |\n| [cell](https://b.com) |\n\n<div>\nhi\n</div>\n\n[ref]: /x\n\n";
    let idx11 = scan_markdown_bytes(doc11, &opts, &NeverCancel).unwrap();
    assert_eq!((idx11.stats.lines, idx11.stats.links), (12, 2));
    assert_eq!(
        &doc11[idx11.headings[0].title_start as usize..idx11.headings[0].title_end as usize],
        b"[Top](https://a.com)"
    );
    assert_eq!(
        scan_markdown_bytes(b"> - a\n", &opts, &NeverCancel)
            .unwrap()
            .stats
            .blocks,
        1
    );

    let idx_pt =
        scan_markdown_bytes(b"hello\n| a | b |\n| - | - |\n", &opts, &NeverCancel).unwrap();
    assert_eq!((idx_pt.tables.len(), idx_pt.stats.blocks), (1, 2));
    let idx_ot = scan_markdown_bytes(b"| a | b |\n| - | - |\n", &opts, &NeverCancel).unwrap();
    assert_eq!((idx_ot.tables.len(), idx_ot.stats.blocks), (1, 1));

    // extract_alt_from_marks normalizes `\n`, `\0`, and `\|` in table cells.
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

    // Streaming >64 KiB HTML block lines (top-level, blockquoted, and exiting bq comment into `<pre>`).
    for (prefix, suffix) in [
        ("<!-- ", " -->\n# After\n"),
        ("> <!-- ", " -->\n# After\n"),
        ("> <!--\n<pre>", "</pre>\n# After\n"),
    ] {
        let mut big = prefix.as_bytes().to_vec();
        big.resize(big.len() + 70_000, b'x');
        big.extend_from_slice(suffix.as_bytes());
        let idx = scan_markdown_read_at(&NonSliceReadAt(big), &opts, &NeverCancel).unwrap();
        assert_eq!(
            (idx.headings.len(), idx.headings[0].title.as_str()),
            (1, "After")
        );
    }

    assert_eq!(
        roundtrip_md_flat(b"[link](<a b\\\\c\\<d\\>>)\n"),
        "[link](<a b\\\\c\\<d\\>>)\n"
    );

    let nested_img = format!("{}{}", "![aaaaaaaaaa".repeat(10_000), "](u)".repeat(10_000));
    assert_eq!(
        first_attr_for_key(&parse_flat(nested_img.as_bytes()).0, b"alt")
            .unwrap()
            .len(),
        100_000
    );

    for url in ["foo\\", "a\\(b)", "https://x.io/a\\*b", "a\x01b"] {
        let md_out = write_md_str(&build_p_link_tape(url, None, "t"), None);
        assert_eq!(
            first_attr_for_key(&parse_flat(md_out.as_bytes()).0, b"href"),
            Some(url)
        );
    }

    for alt in [
        "*bold* `code`",
        "_em_ ~~del~~ [a](b) <b> &amp; &#38; a & b \\x",
    ] {
        let md_out = write_md_str(&build_p_img_tape("pic.png", alt, None), None);
        assert_eq!(
            first_attr_for_key(&parse_flat(md_out.as_bytes()).0, b"alt"),
            Some(alt)
        );
    }

    let h_code = b"`foo\nbar`\n===\n";
    let (th_code, _) = parse_markdown(h_code).unwrap();
    assert!(
        th_code
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr) && th_code.raw_bytes(*n) == Some(b"foo-bar"))
    );
    assert!(
        th_code
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr) && th_code.raw_bytes(*n) == Some(b"foo bar"))
    );
    let idx_h = scan_markdown_bytes(h_code, &opts, &NeverCancel).unwrap();
    assert_eq!(
        (
            idx_h.headings[0].title.as_str(),
            idx_h.headings[0].slug.as_str()
        ),
        ("foo bar", "foo-bar")
    );

    let (th_nul, _) = parse_markdown(b"`foo\0bar`\n===\n").unwrap();
    assert!(
        th_nul
            .nodes()
            .iter()
            .any(|n| n.kind() == Some(NodeKind::Attr)
                && th_nul.raw_bytes(*n) == Some("foo\u{FFFD}bar".as_bytes()))
    );

    assert_eq!(
        collect_texts(&parse_flat(b"foo \nbar\n").0),
        vec!["foo\nbar"]
    );

    let tbl_pair = b"| a |\n| - |\n\n| b |\n| - |\n| 1 |\n\nend\n";
    let idx_tp = scan_markdown_bytes(tbl_pair, &opts, &NeverCancel).unwrap();
    assert_eq!(idx_tp.tables.len(), 2);
    assert_eq!(
        &tbl_pair[idx_tp.tables[0].byte_start as usize..idx_tp.tables[0].byte_end as usize],
        b"| a |\n| - |"
    );
    assert_eq!(
        &tbl_pair[idx_tp.tables[1].byte_start as usize..idx_tp.tables[1].byte_end as usize],
        b"| b |\n| - |\n| 1 |"
    );

    for (src, expected_raw) in [
        ("<a x=\"<b>\" ", &["<b>"][..]),
        ("<a x=\"<em>hi</em>\" y=", &["<em>", "</em>"][..]),
        ("<a x='<b c=\"1\">' y=\"unclosed", &["<b c=\"1\">"][..]),
        ("<a x=\"<b c='1'>\" y='unclosed", &["<b c='1'>"][..]),
    ] {
        let nodes = parse_inline_tree(src, false, None, None);
        for &r in expected_raw {
            assert!(nodes.contains(&TestInline::RawHtml(String::from(r))));
        }
    }
    assert!(super::inline::split_dest_and_title("<dest\\\nnext>").is_none());
}

#[cfg(feature = "__columnar")]
#[test]
fn links_view_enforces_cumulative_ref_expand_budget() {
    use crate::model::SourceErrorKind;

    let target = "a".repeat(8 * 1024);
    let single_bomb = format!(
        "[a]: https://example.com/{target}\n\n{}\n",
        "[a]".repeat(128)
    );
    let mut multi_bomb = format!("[a]: https://example.com/{target}\n\n");
    for s in 0..30 {
        multi_bomb.push_str(&format!("# S{s}\n\n{}\n\n", "[a]".repeat(6)));
    }
    for bomb in [single_bomb, multi_bomb] {
        let err = read_markdown_table_batches(
            Arc::new(OwnedReadAt::from_vec(bomb.into_bytes())),
            &MarkdownOptions::default(),
            &MarkdownTableOptions {
                view: MarkdownView::Links,
                ..Default::default()
            },
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap_err();
        assert_eq!(err.kind, SourceErrorKind::OutOfMemory);
    }
}

#[test]
fn angle_link_dest_linearity_ref_defs_and_inline_declarations() {
    for adv in [
        format!("{}>", "[a](<".repeat(20_000)),
        "[a](<".repeat(20_000),
    ] {
        assert!(!parse_flat(adv.as_bytes()).0.nodes().is_empty());
    }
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

    for (md, exp) in [
        ("[foo]: <>\n\n[foo]\n", Some("")),
        ("[foo]:\n<>\n\n[foo]\n", Some("")),
        ("[foo]: <> \"t\"\n\n[foo]\n", Some("")),
        ("[foo]: (a\n\n[foo]\n", None),
        ("[foo]: a)\n\n[foo]\n", None),
        ("[foo]: \x01\n\n[foo]\n", None),
        ("[foo]: \x7f\n\n[foo]\n", None),
        (
            "[foo]: https://example.com/a(b)\n\n[foo]\n",
            Some("https://example.com/a(b)"),
        ),
    ] {
        assert_eq!(
            first_attr_for_key(&parse_flat(md.as_bytes()).0, b"href"),
            exp
        );
    }

    assert_eq!(
        super::inline::split_dest_and_title("<>"),
        Some((alloc::borrow::Cow::Borrowed(""), None))
    );
    let deep_parens = format!("{}a{}", "(".repeat(33), ")".repeat(33));
    for bad in ["", "   ", "(a", "\x01", deep_parens.as_str()] {
        assert!(super::inline::split_dest_and_title(bad).is_none());
    }

    for (src, exp_raw) in [
        ("foo <!DOCTYPE> bar", Some("<!DOCTYPE>")),
        ("foo <!A1> bar", Some("<!A1>")),
        ("foo <!1> bar", None),
    ] {
        let nodes = parse_inline_tree(src, false, None, None);
        if let Some(raw) = exp_raw {
            assert_eq!(
                nodes,
                vec![
                    TestInline::Text(String::from("foo ")),
                    TestInline::RawHtml(String::from(raw)),
                    TestInline::Text(String::from(" bar"))
                ]
            );
        } else {
            assert_eq!(nodes, vec![TestInline::Text(String::from(src))]);
        }
    }
    assert_eq!(
        collect_raw_html(&parse_flat(b"foo <!DOCTYPE> <!A1> bar\n").0),
        vec!["<!DOCTYPE>", "<!A1>"]
    );

    let (fn_tbl, _) = parse_flat(b"See [^n1].\n\n[^n1]: note\n\n| h1 | h2 |\n| - | - |\n");
    assert_eq!(first_attr_for_key(&fn_tbl, b"href"), Some("#fn-n1"));
    assert_eq!(first_attr_for_key(&fn_tbl, b"id"), Some("fnref-n1"));
    assert_eq!(
        find_elem_tags(&fn_tbl)
            .iter()
            .filter(|t| t.as_str() == "th")
            .count(),
        2
    );
}

#[test]
fn writer_escapes_alt_newlines_title_entities_and_plain_task_brackets() {
    for alt in ["a\n\nb", "a \nb", "a\r\nb", "line1\n  line2"] {
        let md_out = write_md_str(&build_p_img_tape("pic.png", alt, None), None);
        assert_eq!(
            first_attr_for_key(&parse_flat(md_out.as_bytes()).0, b"alt"),
            Some(alt)
        );
    }
    for title in ["a &amp; b", "a &#38; \"q\" \\ b", "a & b"] {
        let md_out = write_md_str(
            &build_p_link_tape("https://example.com", Some(title), "go"),
            None,
        );
        assert_eq!(
            first_attr_for_key(&parse_flat(md_out.as_bytes()).0, b"title"),
            Some(title)
        );
    }
    for item_text in ["[ ]", "[x]", "[X]"] {
        let mut b = TestTapeBuilder::new_doc();
        b.open_elem(b"ul", &[])
            .open_elem(b"li", &[])
            .text(item_text.as_bytes())
            .close_elem()
            .close_elem();
        let md_out = write_md_str(&b.finish_doc(), None);
        let (t_rt, _) = parse_flat(md_out.as_bytes());
        assert!(
            !t_rt
                .nodes()
                .iter()
                .any(|n| matches!(t_rt.raw_bytes(*n), Some(b"data-task" | b"input")))
        );
        assert_eq!(collect_text_concat(&t_rt), item_text);
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn code_view_list_indented_blockquote_fence_and_links_nul_sanitization() {
    let read_single_code = |md: &str| -> String {
        let res = read_view(md.as_bytes(), MarkdownView::Code);
        assert_eq!((res.batches.len(), res.batches[0].len()), (1, 1));
        match res.batches[0].columns[3].slice_row_typed_scalar(0) {
            ScalarValue::Utf8(s) => s,
            other => panic!("expected Utf8, got {other:?}"),
        }
    };

    for (md, expected) in [
        ("- item\n\n      fn main() {}\n", "fn main() {}\n"),
        ("- outer\n  - inner\n\n        code\n", "code\n"),
        (
            "- > ```\n  >   indented_line\n  > ```\n",
            "  indented_line\n",
        ),
        ("> - item\n>\n>       bq_list_code\n", "bq_list_code\n"),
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
        assert_eq!(got_view, expected, "md={md:?}");
        assert_eq!(got_view, first_code_text(md), "DOM divergence for {md:?}");
    }

    let res_links = read_view(
        b"[link](<https://ex.com/a\0b> \"t\0u\")\n\n![img](<pic\0.png> \"i\0t\")\n",
        MarkdownView::Links,
    );
    assert_eq!(
        (res_links.batches.len(), res_links.batches[0].len()),
        (1, 2)
    );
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

    assert!(
        read_view(b"-\n   \tfoo\n", MarkdownView::Code)
            .batches
            .is_empty()
    );
    let top_idx = scan_markdown_bytes(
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

    let (task_tape, _) = parse_flat(b"- [ ] [foo]: https://example.com\n\n[foo]\n");
    assert_eq!(
        find_elem_tags(&task_tape),
        vec!["ul", "li", "input", "a", "p"]
    );
    assert_eq!(
        collect_texts(&task_tape),
        vec!["[foo]: ", "https://example.com", "[foo]"]
    );

    for (literal, exp_md) in [("&amp;", "\\&amp;\n"), ("a & b", "a & b\n")] {
        let md = write_md_str(&build_p_text_tape(literal), None);
        assert_eq!(md, exp_md);
        assert_eq!(collect_text_concat(&parse_flat(md.as_bytes()).0), literal);
    }

    let deep_url = format!("https://example.com/{}x{}", "(".repeat(33), ")".repeat(33));
    for (href, title, expect_angle) in [
        ("https://example.com/?a=1&amp;b=2", None, false),
        ("https://example.com/a b?x=1&amp;y=2", None, false),
        (deep_url.as_str(), None, true),
        ("https://example.com", Some("a\n\nb"), false),
        ("https://example.com", Some("a\r\nb"), false),
    ] {
        let md = write_md_str(&build_p_link_tape(href, title, "go"), None);
        if expect_angle {
            assert!(md.contains("<https://"), "{md:?}");
        }
        let (rt, _) = parse_flat(md.as_bytes());
        assert_eq!(first_attr_for_key(&rt, b"href"), Some(href));
        assert_eq!(first_attr_for_key(&rt, b"title"), title);
    }

    assert_eq!(
        parse_inline_tree("[a](foo\\&\u{00A0})", false, None, None),
        vec![TestInline::Link {
            href: String::from("foo&\u{00A0}"),
            title: None,
            children: vec![TestInline::Text(String::from("a"))],
            is_autolink: false,
        }]
    );
    assert_eq!(
        first_attr_for_key(
            &parse_flat("[foo]: \u{00A0}\n\n[foo]\n".as_bytes()).0,
            b"href"
        ),
        Some("\u{00A0}")
    );

    for (md, exp_raw) in [
        ("foo <!--> bar\n", "<!-->"),
        ("foo <!---> bar\n", "<!--->"),
        ("<!-->\n", "<!-->"),
        ("<!--->\n", "<!--->"),
    ] {
        let (tape, facts) = parse_flat(md.as_bytes());
        assert_eq!(collect_raw_html(&tape), vec![exp_raw]);
        assert!(
            !tape
                .nodes()
                .iter()
                .any(|n| n.kind() == Some(NodeKind::Comment))
        );
        assert_eq!(write_md_str(&tape, facts.as_ref()), md);
    }
    for std_c in [b"foo <!----> bar\n".as_slice(), b"<!-- note -->\n"] {
        assert!(
            parse_flat(std_c)
                .0
                .nodes()
                .iter()
                .any(|n| n.kind() == Some(NodeKind::Comment))
        );
    }

    let pad_len = super::block::MAX_FRONTMATTER_BYTES - "k: ".len() - "\n---\n".len();
    let fm_doc = format!("---\nk: {}\n---\n# Body\n", "a".repeat(pad_len));
    let opts = MarkdownOptions::default();
    assert!(
        find_elem_tags(&parse_markdown(fm_doc.as_bytes()).unwrap().0)
            .iter()
            .any(|t| t == "frontmatter")
    );
    let idx_s = scan_markdown_bytes(fm_doc.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_c =
        scan_markdown_read_at(&NonSliceReadAt(fm_doc.into_bytes()), &opts, &NeverCancel).unwrap();
    assert!(idx_s.frontmatter.is_some() && idx_s.frontmatter == idx_c.frontmatter);
}

#[test]
fn virtual_tabs_writer_table_delim_nbsp_fm_ref_budget_and_task_table() {
    assert_eq!(first_code_text(">\t\tfoo\n"), "  foo\n");
    assert_eq!(first_code_text("-\t\tfoo\n"), "  foo\n");
    assert_eq!(first_code_text("-     a\n\t\tb\n"), "a\n  b\n");
    let (tab_p, _) = parse_flat(b"-\n   \tfoo\n");
    assert!(
        !find_elem_tags(&tab_p)
            .iter()
            .any(|t| t == "pre" || t == "code")
    );
    assert_eq!(collect_text_concat(&tab_p), "foo");

    for para_text in [
        "a | b\n| --- | --- |",
        "a | b\n:--- | ---:",
        "a | b\n--- | ---",
    ] {
        let md = write_md_str(&build_p_text_tape(para_text), None);
        let (t_rt, _) = parse_flat(md.as_bytes());
        assert_eq!(find_elem_tags(&t_rt), vec!["p"]);
        assert_eq!(collect_text_concat(&t_rt), para_text);
    }

    assert!(
        find_elem_tags(&parse_flat("[\u{00A0}]: https://example.com\n\n[\u{00A0}]\n".as_bytes()).0)
            .iter()
            .any(|t| t == "a")
    );
    assert!(
        !find_elem_tags(&parse_flat("[\u{00A0}foo]: https://example.com\n\n[foo]\n".as_bytes()).0)
            .iter()
            .any(|t| t == "a")
    );
    let nbsp_fence = "```\u{00A0}rust\n```\n";
    let nbsp_idx = scan_markdown_bytes(
        nbsp_fence.as_bytes(),
        &MarkdownOptions::default(),
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (
            nbsp_idx.code_blocks.len(),
            nbsp_idx.code_blocks[0].lang.as_str()
        ),
        (1, "\u{00A0}rust")
    );
    assert_eq!(
        first_attr_for_key(&parse_flat(nbsp_fence.as_bytes()).0, b"data-lang"),
        Some("\u{00A0}rust")
    );

    let long_open_fm = format!(
        "---{}\nk: v\n---\n# Heading\n",
        " ".repeat(super::block::MAX_FRONTMATTER_BYTES + 128)
    );
    let opts = MarkdownOptions::default();
    assert!(
        scan_markdown_bytes(long_open_fm.as_bytes(), &opts, &NeverCancel)
            .unwrap()
            .frontmatter
            .is_none()
    );
    assert!(
        scan_markdown_read_at(
            &NonSliceReadAt(long_open_fm.as_bytes().to_vec()),
            &opts,
            &NeverCancel
        )
        .unwrap()
        .frontmatter
        .is_none()
    );
    assert!(
        !find_elem_tags(&parse_markdown(long_open_fm.as_bytes()).unwrap().0)
            .iter()
            .any(|t| t == "frontmatter")
    );

    let ref_bomb = format!(
        "[a]: https://example.com/{}\n\n{}\n",
        "a".repeat(8 * 1024),
        "[a]".repeat(128)
    );
    assert_eq!(
        parse_markdown(ref_bomb.as_bytes()).unwrap_err(),
        MarkdownError::ByteLimitExceeded
    );

    assert_eq!(
        super::inline::parse_standalone_title("\"foo\\a\"").as_deref(),
        Some("foo\\a")
    );
    assert_eq!(
        super::inline::parse_standalone_title("\"foo\\\"bar\"").as_deref(),
        Some("foo\"bar")
    );

    assert_eq!(
        find_elem_tags(&parse_flat(b"- [ ] | a | b |\n  | - | - |\n").0),
        vec!["ul", "li", "input"]
    );
    let tp_idx =
        scan_markdown_bytes(b"- [ ] | a | b |\n  | - | - |\n", &opts, &NeverCancel).unwrap();
    assert_eq!((tp_idx.tables.len(), tp_idx.stats.tasks_unchecked), (0, 1));
}

#[cfg(feature = "__columnar")]
#[test]
fn links_view_multiline_links_and_multiline_code_spans() {
    let md = "[click\nhere](https://example.com)\n\n`code\n[fake](https://x.com)\nend`\n\nSee [intro](https://intro.example)\n| [hdr](https://hdr.example) | b |\n| --- | --- |\n| [cell](https://cell.example) | 1 |\n";
    let res = read_view(md.as_bytes(), MarkdownView::Links);
    assert_eq!(res.batches.len(), 1);
    let b = &res.batches[0];
    assert_eq!(b.len(), 4);
    let hrefs: Vec<String> = (0..b.len())
        .map(|r| match b.columns[3].slice_row_typed_scalar(r) {
            ScalarValue::Utf8(s) => s,
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(
        hrefs,
        vec![
            "https://example.com",
            "https://intro.example",
            "https://hdr.example",
            "https://cell.example"
        ]
    );
    assert_eq!(
        b.columns[2].slice_row_typed_scalar(0),
        ScalarValue::Utf8(String::from("click\nhere"))
    );
    let lines: Vec<i64> = (0..b.len())
        .map(|r| match b.columns[7].slice_row_typed_scalar(r) {
            ScalarValue::Int64(n) => n,
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(lines, vec![1, 8, 9, 11]);
}

#[test]
fn markdown_block_frontmatter_writer_and_casefold() {
    use super::block::MAX_FRONTMATTER_BYTES;
    use super::inline_fast::{InlineEmitSink, InlineScratch};

    let opts = MarkdownOptions::default();

    let bq_tab_html = format!("> \t<!-- {} -->\n# Heading\n", "a".repeat(70_000));
    let idx_s = scan_markdown_bytes(bq_tab_html.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_c = scan_markdown_read_at(
        &NonSliceReadAt(bq_tab_html.into_bytes()),
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(
        (
            idx_s.headings.len(),
            idx_c.headings.len(),
            idx_c.headings[0].title.as_str()
        ),
        (1, 1, "Heading")
    );

    for (md, expected, tbls) in [
        (
            "| a | b |\n    | --- | --- |\n",
            "<p>| a | b |\n| --- | --- |</p>",
            0usize,
        ),
        (
            "| a | b |\n\t| --- | --- |\n",
            "<p>| a | b |\n| --- | --- |</p>",
            0,
        ),
        (
            "> | a | b |\n    | --- | --- |\n",
            "<blockquote><p>| a | b |\n| --- | --- |</p></blockquote>",
            0,
        ),
        (
            "| a | b |\n   | --- | --- |\n",
            "<table><thead><tr><th>a</th><th>b</th></tr></thead></table>",
            1,
        ),
    ] {
        assert_eq!(render_html(md.as_bytes()), expected);
        if tbls == 0 {
            assert_eq!(
                scan_markdown_bytes(md.as_bytes(), &opts, &NeverCancel)
                    .unwrap()
                    .tables
                    .len(),
                0
            );
        }
    }

    let md_lt = write_md_str(&build_p_link_tape("", Some("hi"), "link"), None);
    assert_eq!(md_lt, "[link](<> \"hi\")\n");
    assert_eq!(
        render_html(md_lt.as_bytes()),
        "<p><a href=\"\" title=\"hi\">link</a></p>"
    );

    let md_it = write_md_str(&build_p_img_tape("", "x", Some("hi")), None);
    assert_eq!(md_it, "![x](<> \"hi\")\n");
    assert_eq!(
        render_html(md_it.as_bytes()),
        "<p><img src=\"\" alt=\"x\" title=\"hi\"></img></p>"
    );
    assert_eq!(
        write_md_str(&build_p_link_tape("", None, "link"), None),
        "[link]()\n"
    );

    // Frontmatter 64 KiB closing-delimiter boundary cases.
    let fm_eof = format!(
        "---\nk: {}\n---extra\n# Heading\n",
        "a".repeat(MAX_FRONTMATTER_BYTES - 3 - "k: ".len() - 1)
    );
    assert!(
        scan_markdown_bytes(fm_eof.as_bytes(), &opts, &NeverCancel)
            .unwrap()
            .frontmatter
            .is_none()
    );
    assert!(
        scan_markdown_read_at(
            &NonSliceReadAt(fm_eof.as_bytes().to_vec()),
            &opts,
            &NeverCancel
        )
        .unwrap()
        .frontmatter
        .is_none()
    );
    assert!(
        !find_elem_tags(&parse_markdown(fm_eof.as_bytes()).unwrap().0)
            .iter()
            .any(|t| t == "frontmatter")
    );

    let fm_cr = format!(
        "---\nk: {}\n---\r\n# Heading\n",
        "a".repeat(MAX_FRONTMATTER_BYTES - 4 - "k: ".len() - 1)
    );
    let idx_cr_s = scan_markdown_bytes(fm_cr.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_cr_c = scan_markdown_read_at(
        &NonSliceReadAt(fm_cr.as_bytes().to_vec()),
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert!(idx_cr_s.frontmatter.is_none() && idx_cr_c.frontmatter.is_none());
    assert_eq!(
        (
            idx_cr_s.stats.lines,
            idx_cr_c.stats.lines,
            idx_cr_s.headings.len(),
            idx_cr_c.headings.len()
        ),
        (4, 4, 2, 2)
    );
    assert_eq!(
        (
            idx_cr_s.headings[1].title.as_str(),
            idx_cr_s.headings[1].line_start,
            idx_cr_c.headings[1].line_start
        ),
        ("Heading", 4, 4)
    );
    assert!(
        !find_elem_tags(&parse_markdown(fm_cr.as_bytes()).unwrap().0)
            .iter()
            .any(|t| t == "frontmatter")
    );

    let fm_fit = format!(
        "---\nk: {}\n---\r\n# Heading\n",
        "a".repeat(MAX_FRONTMATTER_BYTES - 5 - "k: ".len() - 1)
    );
    let idx_fit_s = scan_markdown_bytes(fm_fit.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_fit_c = scan_markdown_read_at(
        &NonSliceReadAt(fm_fit.as_bytes().to_vec()),
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert!(idx_fit_s.frontmatter.is_some() && idx_fit_s.frontmatter == idx_fit_c.frontmatter);
    assert_eq!(
        (
            idx_fit_s.headings.len(),
            idx_fit_s.headings[0].line_start,
            idx_fit_c.headings[0].line_start
        ),
        (1, 4, 4)
    );
    assert!(
        find_elem_tags(&parse_markdown(fm_fit.as_bytes()).unwrap().0)
            .iter()
            .any(|t| t == "frontmatter")
    );

    let overlong_href = "&#0000000000000000000000000000000065;";
    let md_ent = write_md_str(&build_p_link_tape(overlong_href, None, "x"), None);
    assert_eq!(
        render_html(md_ent.as_bytes()),
        format!("<p><a href=\"{overlong_href}\">x</a></p>")
    );
    assert_eq!(super::inline::unescape_inline_cow("&#65;"), "A");
    assert_eq!(
        super::inline::unescape_inline_cow(overlong_href),
        overlong_href
    );

    for (raw_text, exp_md, exp_html) in [
        ("    # heading", "\\# heading\n", "<p># heading</p>"),
        ("    1. item", "1\\. item\n", "<p>1. item</p>"),
        ("    * * *", "\\* * \\*\n", "<p>* * *</p>"),
        ("    ---", "\\---\n", "<p>---</p>"),
    ] {
        let md = write_md_str(&build_p_text_tape(raw_text), None);
        assert_eq!(md, exp_md);
        assert_eq!(render_html(md.as_bytes()), exp_html);
    }

    let mut b_li = TestTapeBuilder::new_doc();
    b_li.open_elem(b"ul", &[])
        .open_elem(b"li", &[])
        .text(b"    [ ] item")
        .close_elem()
        .close_elem();
    let md_li = write_md_str(&b_li.finish_doc(), None);
    assert_eq!(md_li, "- \\[ ] item\n");
    assert_eq!(render_html(md_li.as_bytes()), "<ul><li>[ ] item</li></ul>");

    let mut b_bq = TestTapeBuilder::new_doc();
    b_bq.open_elem(b"blockquote", &[])
        .open_elem(b"p", &[])
        .text(b"    [!NOTE]")
        .close_elem()
        .close_elem();
    let md_bq = write_md_str(&b_bq.finish_doc(), None);
    assert_eq!(md_bq, "> \\[!NOTE]\n");
    assert_eq!(
        render_html(md_bq.as_bytes()),
        "<blockquote><p>[!NOTE]</p></blockquote>"
    );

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
    assert!(sc.ref_expand_exceeded() && cnt.0 == 0);

    for (src, exp) in [
        ("[ẞ]: /u\n\n[SS]\n", "<p><a href=\"/u\">SS</a></p>"),
        ("[ß]: /u\n\n[ss]\n", "<p><a href=\"/u\">ss</a></p>"),
        ("[SS]: /u\n\n[ß]\n", "<p><a href=\"/u\">ß</a></p>"),
        ("[ss]: /u\n\n[ẞ]\n", "<p><a href=\"/u\">ẞ</a></p>"),
    ] {
        assert_eq!(render_html(src.as_bytes()), exp);
    }
}

#[cfg(feature = "__columnar")]
#[test]
fn links_view_streaming_long_html_comment_and_exact_multiline_lines() {
    let extract = |ra: Arc<dyn ReadAt>| -> Vec<(String, String, i64)> {
        let res = read_view_ra(
            ra,
            MarkdownTableOptions {
                view: MarkdownView::Links,
                ..Default::default()
            },
        );
        res.batches
            .iter()
            .flat_map(|b| {
                (0..b.len()).map(|r| {
                    let ScalarValue::Utf8(text) = b.columns[2].slice_row_typed_scalar(r) else {
                        panic!()
                    };
                    let ScalarValue::Utf8(href) = b.columns[3].slice_row_typed_scalar(r) else {
                        panic!()
                    };
                    let ScalarValue::Int64(line) = b.columns[7].slice_row_typed_scalar(r) else {
                        panic!()
                    };
                    (text, href, line)
                })
            })
            .collect()
    };

    let doc = format!(
        "<!-- {} -->\n\n[r]: https://ref.example\n\n[ok](https://example.com) and [r]\n",
        "x".repeat(70_000)
    );
    let slice_rows = extract(Arc::new(OwnedReadAt::from_vec(doc.as_bytes().to_vec())));
    let stream_rows = extract(Arc::new(NonSliceReadAt(doc.into_bytes())));
    assert_eq!(
        stream_rows,
        vec![
            (String::from("ok"), String::from("https://example.com"), 5),
            (String::from("r"), String::from("https://ref.example"), 5),
        ]
    );
    assert_eq!(slice_rows, stream_rows);

    let multi = "line 1\nline 2 [a](https://a.example)\nline 3 [b](https://b.example) and ![img](https://img.example)\n[multi\nline](https://m.example\n\"title\")\nline 7 [after](https://after.example)\n[outer\n![inner](https://in.example)](https://out.example)\n";
    assert_eq!(
        extract(Arc::new(NonSliceReadAt(multi.as_bytes().to_vec()))),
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
    let max_fm = super::block::MAX_FRONTMATTER_BYTES;
    let opts = MarkdownOptions::default();

    let doc1 = format!(
        "---\nk: {}\u{00E9}\n---\n# Heading\n",
        "a".repeat(max_fm - 4)
    );
    assert_eq!(
        (doc1.as_bytes()[4 + max_fm - 1], doc1.as_bytes()[4 + max_fm]),
        (0xC3, 0xA9)
    );

    let mut doc2 = String::from("---\n");
    let line_unit = format!("k: {}\n", "x".repeat(1020));
    for _ in 0..63 {
        doc2.push_str(&line_unit);
    }
    doc2.push_str(&format!(
        "last: {}\u{00E9}\n---\n# After\n",
        "y".repeat(max_fm - 63 * 1024 - "last: ".len() - 1)
    ));
    assert_eq!(
        (doc2.as_bytes()[4 + max_fm - 1], doc2.as_bytes()[4 + max_fm]),
        (0xC3, 0xA9)
    );

    let doc3 = format!("---{}\u{00E9}\n# Top\n", "a".repeat(max_fm - 4));
    assert_eq!(
        (doc3.as_bytes()[max_fm - 1], doc3.as_bytes()[max_fm]),
        (0xC3, 0xA9)
    );

    for (doc, exp_last_heading, full_eq) in [
        (&doc1, Some("Heading"), false),
        (&doc2, Some("After"), true),
        (&doc3, None, true),
    ] {
        assert!(
            !find_elem_tags(&parse_markdown(doc.as_bytes()).unwrap().0)
                .iter()
                .any(|t| t == "frontmatter")
        );
        let idx_s = scan_markdown_bytes(doc.as_bytes(), &opts, &NeverCancel).unwrap();
        let idx_c = scan_markdown_read_at(
            &NonSliceReadAt(doc.as_bytes().to_vec()),
            &opts,
            &NeverCancel,
        )
        .unwrap();
        assert!(idx_s.frontmatter.is_none() && idx_c.frontmatter.is_none());
        if full_eq {
            assert_eq!(idx_s, idx_c);
        } else {
            assert_eq!(idx_s.stats, idx_c.stats);
            assert_eq!((idx_s.headings.len(), idx_c.headings.len()), (2, 2));
            assert_eq!(idx_s.headings[1], idx_c.headings[1]);
        }
        if let Some(title) = exp_last_heading {
            assert_eq!(idx_s.headings.last().unwrap().title, title);
        }
    }
}

#[test]
fn table_roundtrip_backslashes_before_pipe_idempotent() {
    let collect_cell_texts = |tape: &TreeTape<'_>| -> Vec<String> {
        let (mut out, nodes, mut i) = (Vec::new(), tape.nodes(), 0usize);
        while i < nodes.len() {
            if nodes[i].kind() == Some(NodeKind::Element)
                && matches!(
                    nodes.get(i + 1).and_then(|t| tape.raw_bytes(*t)),
                    Some(b"th" | b"td")
                )
            {
                let end = (i + nodes[i].n().max(1) as usize).min(nodes.len());
                let cell: String = nodes[i + 2..end]
                    .iter()
                    .filter(|n| n.kind() == Some(NodeKind::Text))
                    .filter_map(|n| tape.raw_bytes(*n))
                    .map(|b| String::from_utf8_lossy(b).into_owned())
                    .collect();
                out.push(cell);
                i = end;
                continue;
            }
            i += 1;
        }
        out
    };

    let src = "| A | B |\n| --- | --- |\n| a\\|b | a\\\\\\|b |\n| a\\\\\\\\\\|b | a\\\\ |\n| `a\\` | `a\\|b` |\n| `a\\\\|b` | `a\\\\\\|b` |\n";
    let expected_cells = vec![
        "A", "B", "a|b", "a\\|b", "a\\\\|b", "a\\", "a\\", "a|b", "a\\|b", "a\\\\|b",
    ];
    let (t0, f0) = parse_flat(src.as_bytes());
    assert_eq!(collect_cell_texts(&t0), expected_cells);
    let w1 = write_md_str(&t0, f0.as_ref());
    assert_eq!(w1, src);
    let mut cur_md = w1.clone();
    for _ in 1..=3 {
        let (tr, fr) = parse_flat(cur_md.as_bytes());
        assert_eq!(collect_cell_texts(&tr), expected_cells);
        cur_md = write_md_str(&tr, fr.as_ref());
        assert_eq!(cur_md, w1);
    }

    let mut b = TestTapeBuilder::new_doc();
    b.open_elem(b"table", &[])
        .open_elem(b"tr", &[])
        .open_elem(b"th", &[])
        .text(b"H")
        .close_elem()
        .close_elem()
        .open_elem(b"tr", &[])
        .open_elem(b"td", &[])
        .open_elem(b"code", &[])
        .text(b"a\\|b")
        .close_elem()
        .close_elem()
        .close_elem()
        .close_elem();
    let syn_w1 = write_md_str(&b.finish_doc(), None);
    assert!(syn_w1.contains("| `a\\\\|b` |"));
    let mut syn_cur = syn_w1.clone();
    for _ in 1..=3 {
        let (tr, fr) = parse_flat(syn_cur.as_bytes());
        assert_eq!(collect_cell_texts(&tr), vec!["H", "a\\|b"]);
        syn_cur = write_md_str(&tr, fr.as_ref());
        assert_eq!(syn_cur, syn_w1);
    }

    assert_eq!(
        collect_cell_texts(&parse_flat(b"| `a \\| b |\n| --- |\n| `c \\| d |\n").0),
        vec!["`a | b", "`c | d"]
    );

    let mut osink = TapeSink::new(b"");
    let mut oregs = osink.init_regs();
    (oregs, _) = osink.on_open(oregs, 0, NodeKind::Object, NodeRole::Value);
    for (k, v) in [
        ("k0", "a|b"),
        ("k1", "a\\|b"),
        ("k2", "a\\\\|b"),
        ("k3", "a\\\\"),
        ("k4", "a\\"),
        ("k5", "a\\\\b"),
    ] {
        (oregs, _) = osink.on_scalar_bytes(oregs, k.as_bytes(), NodeKind::String, NodeRole::Key, 0);
        (oregs, _) =
            osink.on_scalar_bytes(oregs, v.as_bytes(), NodeKind::String, NodeRole::Value, 0);
    }
    (oregs, _) = osink.on_close(oregs, 0, NodeKind::Object);
    osink.finish_regs(oregs);
    let obj_md = write_md_str(&osink.finish(0).unwrap(), None);
    assert!(
        obj_md.contains("| a\\|b | a\\\\\\|b | a\\\\\\\\\\|b | a\\\\\\\\ | a\\\\ | a\\\\\\b |")
    );
    assert_eq!(
        collect_cell_texts(&parse_flat(obj_md.as_bytes()).0),
        vec![
            "k0", "k1", "k2", "k3", "k4", "k5", "a|b", "a\\|b", "a\\\\|b", "a\\\\", "a\\", "a\\\\b"
        ]
    );
}

#[test]
fn streaming_html_probe_respects_empty_second_line_blocked() {
    let opts = MarkdownOptions::default();

    let doc_code = format!("-\n\n    <!-- {} -->\n\n# After\n", "x".repeat(70_000));
    let idx_s = scan_markdown_bytes(doc_code.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_c = scan_markdown_read_at(
        &NonSliceReadAt(doc_code.as_bytes().to_vec()),
        &opts,
        &NeverCancel,
    )
    .unwrap();
    assert_eq!(idx_s, idx_c);
    assert_eq!(
        (
            idx_s.code_blocks.len(),
            idx_s.code_blocks[0].fence_char,
            idx_s.code_blocks[0].line_start,
            idx_s.code_blocks[0].line_end
        ),
        (1, b' ', 3, 3)
    );
    assert_eq!(
        (
            idx_s.headings.len(),
            idx_s.headings[0].title.as_str(),
            idx_s.headings[0].line_start
        ),
        (1, "After", 5)
    );
    assert_eq!(
        find_elem_tags(&parse_flat(doc_code.as_bytes()).0),
        vec!["ul", "li", "pre", "code", "h1"]
    );

    let doc_html = format!("-\n\n  <!-- {} -->\n\n# After\n", "x".repeat(70_000));
    let idx_hs = scan_markdown_bytes(doc_html.as_bytes(), &opts, &NeverCancel).unwrap();
    let idx_hc =
        scan_markdown_read_at(&NonSliceReadAt(doc_html.into_bytes()), &opts, &NeverCancel).unwrap();
    assert_eq!(idx_hs, idx_hc);
    assert!(idx_hs.code_blocks.is_empty());
    assert_eq!(
        (
            idx_hs.headings.len(),
            idx_hs.headings[0].title.as_str(),
            idx_hs.headings[0].line_start
        ),
        (1, "After", 5)
    );
}

#[test]
fn table_header_escaped_backtick_before_pipe() {
    let opts = MarkdownOptions::default();

    let src1 = b"| \\`foo \\| bar |\n| --- |\n";
    let idx1_s = scan_markdown_bytes(src1, &opts, &NeverCancel).unwrap();
    let idx1_c =
        scan_markdown_read_at(&NonSliceReadAt(src1.to_vec()), &opts, &NeverCancel).unwrap();
    assert_eq!(idx1_s, idx1_c);
    assert_eq!(
        (idx1_s.tables.len(), idx1_s.tables[0].headers.as_slice()),
        (1, &[String::from("\\`foo | bar")][..])
    );
    let (tape1, _) = parse_flat(src1);
    assert_eq!(find_elem_tags(&tape1), vec!["table", "thead", "tr", "th"]);
    assert_eq!(collect_text_concat(&tape1), "`foo | bar");

    let src2 = b"| \\`foo `bar \\| baz` \\| qux |\n| --- |\n";
    let idx2 = scan_markdown_bytes(src2, &opts, &NeverCancel).unwrap();
    assert_eq!(
        (idx2.tables.len(), idx2.tables[0].headers.as_slice()),
        (1, &[String::from("\\`foo `bar | baz` | qux")][..])
    );
    let (tape2, _) = parse_flat(src2);
    assert_eq!(
        find_elem_tags(&tape2),
        vec!["table", "thead", "tr", "th", "code"]
    );
    assert_eq!(collect_texts(&tape2), vec!["`foo ", "bar | baz", " | qux"]);

    let src3 = b"| \\\\`bar \\| baz` |\n| --- |\n";
    assert_eq!(
        scan_markdown_bytes(src3, &opts, &NeverCancel)
            .unwrap()
            .tables[0]
            .headers,
        vec!["\\\\`bar | baz`"]
    );
    assert_eq!(collect_texts(&parse_flat(src3).0), vec!["\\", "bar | baz"]);
}

#[test]
fn commonmark_2_5_numeric_char_ref_digit_limits_and_writer_symmetry() {
    let parse_p_text = |md: &str| collect_text_concat(&parse_flat(md.as_bytes()).0);
    let roundtrip_p_text = |literal: &str| -> (String, String) {
        let md = write_md_str(&build_p_text_tape(literal), None);
        let parsed = parse_p_text(&md);
        (md, parsed)
    };

    for overlong in [
        "&#99999999;",
        "&#00000001;",
        "&#87654321;",
        "&#x0000001;",
        "&#X0000001;",
    ] {
        assert_eq!(parse_p_text(overlong), overlong);
        assert_eq!(super::inline::unescape_inline_cow(overlong), overlong);
        assert_eq!(
            roundtrip_p_text(overlong),
            (format!("{overlong}\n"), String::from(overlong))
        );
    }
    for (raw, expected) in [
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
    ] {
        assert_eq!(parse_p_text(raw), expected);
        assert_eq!(super::inline::unescape_inline_cow(raw), expected);
        assert_eq!(
            roundtrip_p_text(raw),
            (format!("\\{raw}\n"), String::from(raw))
        );
    }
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
    let mut bt_doc = String::new();
    for k in 1..=1000usize {
        bt_doc.extend(core::iter::repeat_n('`', k));
        bt_doc.push(' ');
    }
    bt_doc.push_str(&"x".repeat(40_000));
    bt_doc.push_str(" [ok](https://example.com)\n");

    let (tape, _) = parse_flat(bt_doc.as_bytes());
    let idx =
        scan_markdown_bytes(bt_doc.as_bytes(), &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!(idx.stats.links, 1);
    let tags = find_elem_tags(&tape);
    assert!(tags.iter().any(|t| t == "a") && !tags.iter().any(|t| t == "code"));
    let rendered = collect_text_concat(&tape);
    assert!(rendered.starts_with("` `` ``` ") && rendered.ends_with("ok"));

    let lt_text = collect_text_concat(&parse_flat("<".repeat(100_000).as_bytes()).0);
    assert_eq!(lt_text.len(), 100_000);
    assert!(lt_text.bytes().all(|b| b == b'<'));
}

#[test]
fn gfm_table_body_row_indented_four_spaces() {
    let src = b"| a | b |\n| --- | --- |\n    | 1 | 2 |\n";
    let (tape, _) = parse_flat(src);
    assert_eq!(
        find_elem_tags(&tape),
        vec![
            "table", "thead", "tr", "th", "th", "tbody", "tr", "td", "td"
        ]
    );
    assert_eq!(collect_texts(&tape), vec!["a", "b", "1", "2"]);
    let idx = scan_markdown_bytes(src, &MarkdownOptions::default(), &NeverCancel).unwrap();
    assert_eq!((idx.tables.len(), idx.tables[0].row_count), (1, 1));
    assert!(idx.code_blocks.is_empty());
}

#[test]
fn markdown_writer_preserves_html_tfoot_rows() {
    let mut b = TestTapeBuilder::new_doc();
    b.open_elem(b"table", &[]);
    for (section, cell_tag, c1, c2) in [
        ("thead", "th", "Item", "Qty"),
        ("tbody", "td", "Widget", "3"),
        ("tfoot", "td", "Total", "3"),
    ] {
        b.open_elem(section.as_bytes(), &[]).open_elem(b"tr", &[]);
        for txt in [c1, c2] {
            b.open_elem(cell_tag.as_bytes(), &[])
                .text(txt.as_bytes())
                .close_elem();
        }
        b.close_elem().close_elem();
    }
    b.close_elem();
    assert_eq!(
        write_md_str(&b.finish_doc(), None),
        "| Item | Qty |\n| --- | --- |\n| Widget | 3 |\n| Total | 3 |\n"
    );
}
