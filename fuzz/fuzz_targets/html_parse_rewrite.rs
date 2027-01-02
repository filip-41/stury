#![no_main]

use libfuzzer_sys::fuzz_target;
use stury::formats::html::{HtmlParseOptions, parse_html, parse_html_fragment};
use stury::model::write::WriteOptions;

const MAX_FUZZ_INPUT: usize = 16_384;

const CONTEXT_TAGS: &[&str] = &[
    "body", "div", "p", "table", "tbody", "tr", "td", "select", "template", "svg", "math",
    "script", "style", "textarea", "title", "frameset", "head",
];

fuzz_target!(|data: &[u8]| {
    if data.len() < 3 || data.len() > MAX_FUZZ_INPUT {
        return;
    }

    let b0 = data[0];
    let b1 = data[1];
    let html = &data[3..];

    let parse_opts = HtmlParseOptions {
        max_depth: usize::from(b0 & 0x3F).clamp(8, 64),
        max_nodes: 4_096,
        strict_depth: (b0 & 0x40) != 0,
        scripting: (b1 & 1) != 0,
    };

    let mut write_opts = WriteOptions::default();
    write_opts.indent = (b1 >> 1) & 3;
    write_opts.compact = (b1 & 8) != 0;

    // 1. Document parse + write_html + re-parse round-trip.
    if let Ok(doc) = parse_html(html, &parse_opts)
        && let Ok(serialized) = (|| -> Result<Vec<u8>, stury::model::write::WriteError> {
            let mut __out = Vec::new();
            let mut __w = stury::formats::html::HtmlWriter::new(write_opts.clone())?;
            stury::model::write::FormatWriter::write_tree(
                &mut __w,
                &doc.tape,
                doc.facts.as_ref(),
                &mut __out,
            )?;
            stury::model::write::FormatWriter::finish(&mut __w, &mut __out)?;
            Ok(__out)
        })()
    {
        let reparse_opts = HtmlParseOptions {
            strict_depth: false,
            max_nodes: 8_192,
            ..parse_opts
        };
        if let Ok(doc2) = parse_html(&serialized, &reparse_opts) {
            let _ = (|| -> Result<Vec<u8>, stury::model::write::WriteError> {
                let mut __out = Vec::new();
                let mut __w = stury::formats::html::HtmlWriter::new(write_opts.clone())?;
                stury::model::write::FormatWriter::write_tree(
                    &mut __w,
                    &doc2.tape,
                    doc2.facts.as_ref(),
                    &mut __out,
                )?;
                stury::model::write::FormatWriter::finish(&mut __w, &mut __out)?;
                Ok(__out)
            })();
        }
    }

    // 2. Fragment parse + write_html.
    let ctx_tag = CONTEXT_TAGS[usize::from(b1 >> 4) % CONTEXT_TAGS.len()];
    if let Ok(frag) = parse_html_fragment(
        html,
        stury::formats::html::Namespace::Html,
        ctx_tag,
        &parse_opts,
    ) {
        let _ = (|| -> Result<Vec<u8>, stury::model::write::WriteError> {
            let mut __out = Vec::new();
            let mut __w = stury::formats::html::HtmlWriter::new(write_opts.clone())?;
            stury::model::write::FormatWriter::write_tree(
                &mut __w,
                &frag.tape,
                frag.facts.as_ref(),
                &mut __out,
            )?;
            stury::model::write::FormatWriter::finish(&mut __w, &mut __out)?;
            Ok(__out)
        })();
    }
});
