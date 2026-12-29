//! Streaming constant-RAM HTML5 rewriter (`stury rewrite --html`).

#![forbid(unsafe_code)]

use std::io::{self, IsTerminal};

use stury::host::{ByteRead, ByteWrite, StdWrite};
use stury::ops::html_rewrite::{ContentType, HtmlRewriter, RewriterConfig};

use super::RunExit;
use super::args::{CliOptions, RewriteAction, RewriteContentKind};
use super::cancel;
use super::diag::{CliError as E, EXIT_OK};
use super::input::{Res, input_files, into_br, map_write_err};
use super::io::{AtomicFileWriter, open_input_cli, refuse_compressed_in_place};
use super::out::OutWriter;

fn content_type(kind: RewriteContentKind) -> ContentType {
    match kind {
        RewriteContentKind::Html => ContentType::Html,
        RewriteContentKind::Text => ContentType::Text,
    }
}

fn rewrite_stream<W: ByteWrite>(
    src: &mut dyn ByteRead,
    nm: &str,
    o: &CliOptions,
    sink: W,
) -> Result<W, E> {
    let cfg = o
        .max_depth
        .map_or_else(RewriterConfig::default, |max_depth| RewriterConfig {
            max_depth,
            ..RewriterConfig::default()
        });
    let mut rw = HtmlRewriter::new(cfg, sink);
    for rule in &o.rewrite_rules {
        let action = rule.action.clone();
        rw.on_element(&rule.selector, move |el| {
            match &action {
                RewriteAction::Remove => el.remove(),
                RewriteAction::RemoveKeep => el.remove_and_keep_content(),
                RewriteAction::SetAttr(k, v) => el.set_attribute(k, v),
                RewriteAction::RemoveAttr(k) => el.remove_attribute(k),
                RewriteAction::SetText(t) => el.set_inner_content(t, ContentType::Text),
                RewriteAction::Replace(c, k) => el.replace(c, content_type(*k)),
                RewriteAction::Before(c, k) => el.before(c, content_type(*k)),
                RewriteAction::After(c, k) => el.after(c, content_type(*k)),
                RewriteAction::Prepend(c, k) => el.prepend(c, content_type(*k)),
                RewriteAction::Append(c, k) => el.append(c, content_type(*k)),
                RewriteAction::Rename(tag) => el.set_tag_name(tag),
            }
            Ok(())
        })
        .map_err(|e| E::usage(format!("stury: rewrite: {e}")))?;
    }
    let mut buf = [0u8; 64 * 1024];
    loop {
        cancel::check_cancelled()?;
        let n = src.read(&mut buf).map_err(|e| E::rt_at(nm, e))?;
        if n == 0 {
            break;
        }
        rw.write(&buf[..n]).map_err(|e| E::rt_at(nm, e))?;
    }
    rw.end().map_err(|e| E::rt_at(nm, e))
}

pub(crate) fn run_rewrite(o: &CliOptions) -> Res {
    if o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage(
            "stury: rewrite requires input file(s) or piped stdin",
        ));
    }
    if o.in_place && (o.files.is_empty() || o.files.iter().any(|f| f == "-")) {
        return Err(E::usage("stury: --in-place requires regular file path(s)"));
    }
    if o.in_place {
        for fp in input_files(o) {
            let p = fp.unwrap();
            let src = open_input_cli(Some(p), o)?;
            refuse_compressed_in_place(&src, o)?;
            let aw = AtomicFileWriter::create(p, true, false)?;
            let mut dst = rewrite_stream(&mut *into_br(src), p, o, StdWrite::new(aw))?.into_inner();
            dst.commit().map_err(|e| E::rt_at(p, e))?;
        }
        return Ok(RunExit::Code(EXIT_OK));
    }
    let mut out = OutWriter::for_options(o)?;
    for fp in input_files(o) {
        let src = open_input_cli(fp, o)?;
        let nm = src.name().to_owned();
        out = rewrite_stream(&mut *into_br(src), &nm, o, out)?;
    }
    if let Err(e) = out.flush_final() {
        return map_write_err(stury::model::write::WriteError::Io(e));
    }
    Ok(RunExit::Code(EXIT_OK))
}
