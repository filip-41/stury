//! Lossless CST `edit` and `patch` subcommands (`EditSession`, `ops::diff::apply_patch_to_session`),
//! supporting `."quoted"`, negative array indices, `add()`, `--create`/`--upsert`, `--diff`,
//! `--verify`, `--edit-anchors`, and path-aware `did_you_mean` diagnostics.

#![forbid(unsafe_code)]

use std::io::{self, Write};
use std::path::Path;

use stury::formats::json as fjson;
use stury::formats::sheet::{
    CellEdit, CellValue, PatchOptions, SheetLimits, SheetReadOptions, SheetReader, SheetSelector,
    SheetTarget, format_a1, parse_a1, patch_workbook,
};
use stury::lang::did_you_mean;
use stury::model::columnar::ScalarValue;
use stury::model::cst::{SourceEncoding, SyntaxKind as SK};
use stury::model::facts::FactMask;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::ops::diff::{DiffOp, DiffValue, apply_patch_to_session, parse_json_patch};
use stury::ops::edit::{
    BatchEditOp, CommitResult, EditError, EditOptions, EditSession, EditStep, EditTarget,
    InsertSpec, Position, ValueSpec,
};

use super::RunExit;
use super::args::{CliDupsPolicy, CliFactsPolicy, CliOptions, OutputFormat, QueryLang, Subcommand};
use super::baseline::CiSession;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_OK, format_unified_diff};
use super::input::{
    Res, emit_bytes, input_files, jopts, map_write_err, read_opts_from_cli, resolve_filter,
};
use super::io::{open_input_cli, open_input_raw, read_text_file, refuse_compressed_in_place};
use super::out::{OutWriter, check_binary_stdout_tty, resolve_diff_color};
use super::parity::{merge_patch_to_diff_ops, validate_dups_bytes};
use super::report_ci::CiFinding;

enum EditOp {
    Set(Vec<Step>, ValueSpec),
    Add(Vec<Step>, ValueSpec),
    Del(Vec<Step>),
    Rename(Vec<Step>, String),
    JsonPatch(Vec<DiffOp>),
}

enum Step {
    Key(String),
    Idx(isize),
}

impl Step {
    fn display_seg(&self) -> String {
        match self {
            Self::Key(k) => k.clone(),
            Self::Idx(i) => format!("[{i}]"),
        }
    }
}

fn format_step_path(steps: &[Step]) -> String {
    let mut out = String::from(".");
    for (i, s) in steps.iter().enumerate() {
        match s {
            Step::Key(k) => {
                if i > 0 {
                    out.push('.');
                }
                if k.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') && !k.is_empty() {
                    out.push_str(k);
                } else {
                    out.push('"');
                    out.push_str(k);
                    out.push('"');
                }
            }
            Step::Idx(idx) => {
                out.push_str(&format!("[{idx}]"));
            }
        }
    }
    out
}

fn seq_len_at(s: &mut EditSession, prefix: &[EditStep<'_>]) -> Option<usize> {
    let cid = s.resolve(EditTarget::Path(prefix)).ok()?;
    let nid = cid.as_node()?;
    let node = s.tree().node(nid)?;
    if !matches!(SK(node.kind), SK::ARRAY | SK::SEQUENCE) {
        return None;
    }
    // Count semantic child items via projected tape at this container.
    if let Ok((tape, _, _)) = s.project_tape() {
        let sc = tape.to_scalar(0);
        let mut cur = &sc;
        for st in prefix {
            cur = match (cur, st) {
                (ScalarValue::Struct(fs), EditStep::Key(k)) => {
                    &fs.iter().find(|(fk, _)| fk.as_ref() == *k)?.1
                }
                (ScalarValue::List(xs), EditStep::Index(i)) => xs.get(*i)?,
                _ => return None,
            };
        }
        if let ScalarValue::List(xs) = cur {
            return Some(xs.len());
        }
    }
    None
}

fn resolve_steps<'a>(s: &mut EditSession, path: &'a [Step]) -> Result<Vec<EditStep<'a>>, E> {
    let mut out = Vec::with_capacity(path.len());
    for st in path {
        out.push(match st {
            Step::Key(k) => EditStep::Key(k),
            Step::Idx(i) if *i >= 0 => EditStep::Index(*i as usize),
            Step::Idx(neg) => {
                let Some(len) = seq_len_at(s, &out) else {
                    return Err(E::runtime(format!(
                        "stury: cannot resolve negative index [{neg}] on non-array target"
                    )));
                };
                let abs = (-*neg) as usize;
                if abs > len {
                    return Err(E::runtime(format!(
                        "stury: index [{neg}] out of bounds for array of length {len}"
                    )));
                }
                EditStep::Index(len - abs)
            }
        });
    }
    Ok(out)
}

fn root_markup_tag(tape: &stury::model::TreeTape<'_>) -> Option<String> {
    use stury::model::NodeKind;
    let nodes = tape.nodes();
    let root = *nodes.first()?;
    let elem = match root.kind() {
        Some(NodeKind::Element) => 0,
        Some(NodeKind::Document) => {
            let end = (root.n() as usize).min(nodes.len());
            let mut cur = 1;
            let mut found = None;
            while cur < end {
                if nodes[cur].kind() == Some(NodeKind::Element) {
                    found = Some(cur);
                    break;
                }
                cur = tape.next_sibling(cur);
            }
            found?
        }
        _ => return None,
    };
    let name_node = *nodes.get(elem + 1)?;
    let raw = tape.raw_bytes(name_node)?;
    Some(String::from_utf8_lossy(raw).into_owned())
}

fn diagnose_edit_error(nm: &str, s: &mut EditSession, path: &[Step], err: EditError) -> E {
    if !matches!(err, EditError::NotFound | EditError::InvalidTarget) || path.is_empty() {
        return E::rt_at(nm, err);
    }
    let full = format_step_path(path);
    let is_markup = matches!(s.format(), F::Xml | F::Html);
    let is_hash_text =
        is_markup && matches!(path.last(), Some(Step::Key(k)) if k == "#text") && path.len() >= 2;
    if s.format() == F::Html {
        let mut prefix: Vec<EditStep<'_>> = Vec::with_capacity(path.len());
        for (idx, st) in path.iter().enumerate() {
            match st {
                Step::Key(k) => prefix.push(EditStep::Key(k)),
                Step::Idx(i) if *i >= 0 => prefix.push(EditStep::Index(*i as usize)),
                Step::Idx(_) => break,
            }
            if s.resolve(EditTarget::Path(&prefix)).is_err() {
                if idx == 0 {
                    break;
                }
                let parent = format_step_path(&path[..idx]);
                if is_hash_text && idx + 1 == path.len() {
                    return E::rt_at(
                        nm,
                        format!("target member or index not found at path '{full}'"),
                    )
                    .with_hint(format!(
                        "HTML element text is set on the element directly; try '{parent} = ...' instead of '.\"#text\"'"
                    ));
                }
                return match st {
                    Step::Key(k) if k.starts_with('@') => E::rt_at(
                        nm,
                        format!("attribute '{k}' not found at '{parent}' (path '{full}')"),
                    )
                    .with_hint("pass --create to insert missing attributes or elements"),
                    Step::Key(k) => E::rt_at(
                        nm,
                        format!("key '{k}' not found at '{parent}' (path '{full}')"),
                    )
                    .with_hint("pass --create to insert missing keys"),
                    Step::Idx(raw_i) => E::rt_at(
                        nm,
                        format!("index [{raw_i}] not found at '{parent}' (path '{full}')"),
                    ),
                };
            }
        }
    }
    let Ok((tape, _, _)) = s.project_tape() else {
        return E::rt_at(nm, format!("{err} at path '{full}'"));
    };
    let unwrapped_root = tape.to_scalar(0);
    let markup_root_tag = is_markup.then(|| root_markup_tag(&tape)).flatten();
    let root = match &markup_root_tag {
        Some(tag) => ScalarValue::Struct(vec![(tag.clone().into_boxed_str(), unwrapped_root)]),
        None => unwrapped_root,
    };
    let mut cur = &root;
    for (idx, st) in path.iter().enumerate() {
        match (cur, st) {
            (ScalarValue::Struct(fs), Step::Key(k)) => {
                if let Some((_, next)) = fs.iter().find(|(fk, _)| fk.as_ref() == k.as_str()) {
                    cur = next;
                } else {
                    let keys: Vec<&str> = fs.iter().map(|(fk, _)| fk.as_ref()).collect();
                    let parent = if idx == 0 {
                        ".".to_owned()
                    } else {
                        format_step_path(&path[..idx])
                    };
                    let mut cli_err = E::rt_at(
                        nm,
                        format!("key '{k}' not found at '{parent}' (path '{full}')"),
                    );
                    if idx == 0
                        && let Some(ref tag) = markup_root_tag
                        && let Some((_, ScalarValue::Struct(inner))) = fs.first()
                        && inner.iter().any(|(fk, _)| fk.as_ref() == k.as_str())
                    {
                        if is_hash_text {
                            let elem_path = format_step_path(&path[..path.len() - 1]);
                            cli_err = cli_err.with_hint(format!(
                                "XML/HTML edit paths include the root element tag and set element text directly (omit '.\"#text\"'); try '.{tag}{elem_path} = ...' (root element: '{tag}')"
                            ));
                        } else {
                            cli_err = cli_err.with_hint(format!(
                                "XML/HTML edit paths include the root element tag; try '.{tag}{full}' (root element: '{tag}')"
                            ));
                        }
                    } else if is_hash_text && idx + 1 == path.len() {
                        cli_err = cli_err.with_hint(format!(
                            "XML/HTML element text is set on the element directly; try '{parent} = ...' instead of '.\"#text\"'"
                        ));
                    } else if let Some(sug) = did_you_mean(k, keys.iter().copied()) {
                        cli_err = cli_err.with_hint(format!(
                            "did you mean '{sug}'? (or pass --create to insert missing keys)"
                        ));
                    } else if !keys.is_empty() {
                        let shown: Vec<&str> = keys.iter().take(8).copied().collect();
                        cli_err = cli_err.with_hint(format!(
                            "available keys: {} (or pass --create to insert missing keys)",
                            shown.join(", ")
                        ));
                    }
                    return cli_err;
                }
            }
            (ScalarValue::List(xs), Step::Idx(raw_i)) => {
                let resolved = if *raw_i >= 0 {
                    Some(*raw_i as usize)
                } else {
                    xs.len().checked_sub((-*raw_i) as usize)
                };
                if let Some(next) = resolved.and_then(|i| xs.get(i)) {
                    cur = next;
                } else {
                    return E::rt_at(
                        nm,
                        format!(
                            "index [{raw_i}] out of bounds for array of length {} (path '{full}')",
                            xs.len()
                        ),
                    );
                }
            }
            (_, st) => {
                let parent = if idx == 0 {
                    ".".to_owned()
                } else {
                    format_step_path(&path[..idx])
                };
                if is_hash_text && idx + 1 == path.len() {
                    return E::rt_at(
                        nm,
                        format!("target member or index not found at path '{full}'"),
                    )
                    .with_hint(format!(
                        "XML/HTML element text is set on the element directly; try '{parent} = ...' instead of '.\"#text\"'"
                    ));
                }
                return E::rt_at(
                    nm,
                    format!(
                        "{err}: cannot traverse '{}' inside non-container at '{parent}' (path '{full}')",
                        st.display_seg()
                    ),
                );
            }
        }
    }
    let mut cli_err = E::rt_at(nm, format!("{err} at path '{full}'"));
    if is_hash_text {
        let elem_path = format_step_path(&path[..path.len() - 1]);
        cli_err = cli_err.with_hint(format!(
            "XML/HTML element text is set on the element directly; try '{elem_path} = ...' instead of '.\"#text\"'"
        ));
    }
    cli_err
}

fn find_delims(s: &str, delim: u8, once: bool) -> Vec<usize> {
    let (mut out, mut ins, mut esc, mut d) = (Vec::new(), false, false, 0usize);
    for (i, &b) in s.as_bytes().iter().enumerate() {
        if ins {
            esc = !esc && b == b'\\';
            ins = esc || b != b'"';
        } else if b == delim && d == 0 {
            out.push(i);
            if once {
                break;
            }
        } else if b == b'"' {
            ins = true;
        } else if matches!(b, b'[' | b'(' | b'{') {
            d += 1;
        } else if matches!(b, b']' | b')' | b'}') {
            d = d.saturating_sub(1);
        }
    }
    out
}

fn dec_jstr(raw: &str, ctx: &str, src: &str, off: usize) -> Result<String, E> {
    match fjson::build(raw.as_bytes()).map(|t| t.to_scalar(0)) {
        Ok(ScalarValue::Utf8(k)) => Ok(k),
        _ => Err(E::compile(
            format!("stury: invalid string key {raw} in {ctx}"),
            Some(src),
            Some(off),
        )),
    }
}

fn parse_edit_path(raw: &str) -> Result<Vec<Step>, E> {
    let s = raw.trim();
    if s == "." {
        return Ok(Vec::new());
    }
    let rest = s.strip_prefix('.').ok_or_else(|| {
        let mut err = E::compile(
            format!("stury: edit path must start with '.', got '{s}'"),
            Some(raw),
            Some(0),
        );
        if matches!(
            s.split_whitespace().next(),
            Some("set" | "set?" | "insert" | "drop" | "move" | "append" | "prepend" | "merge" | "for")
        ) {
            err = err.with_hint(
                "positional/conditional edits ('insert ... before|after ...', 'move', 'for') use sq update syntax — write the whole script with 'set input.a = 1; insert k = v after input.a' (or pass --sq)",
            );
        }
        err
    })?;
    let (bs, mut out, mut i) = (rest.as_bytes(), Vec::new(), 0usize);
    while i < bs.len() {
        if bs[i] == b'.' {
            i += 1;
            continue;
        }
        if bs[i] == b'"' {
            let st = i;
            i += 1;
            let mut esc = false;
            while i < bs.len() {
                if esc {
                    esc = false;
                } else if bs[i] == b'\\' {
                    esc = true;
                } else if bs[i] == b'"' {
                    i += 1;
                    break;
                }
                i += 1;
            }
            if i <= st + 1 || bs[i - 1] != b'"' {
                return Err(E::compile(
                    "stury: unterminated '\"' in edit path",
                    Some(raw),
                    Some(st),
                ));
            }
            out.push(Step::Key(dec_jstr(&rest[st..i], "edit path", raw, st)?));
        } else if bs[i] == b'[' {
            let st = i + 1;
            let rel = find_delims(&rest[st..], b']', true)
                .first()
                .copied()
                .ok_or_else(|| {
                    E::compile("stury: unterminated '[' in edit path", Some(raw), Some(st))
                })?;
            let inn = rest[st..st + rel].trim();
            i = st + rel + 1;
            out.push(
                if inn.starts_with('"') && inn.ends_with('"') && inn.len() >= 2 {
                    Step::Key(dec_jstr(inn, "edit path", raw, st)?)
                } else {
                    Step::Idx(inn.parse::<isize>().map_err(|_| {
                        E::compile(
                            format!("stury: invalid index '{inn}' in edit path"),
                            Some(raw),
                            Some(st),
                        )
                    })?)
                },
            );
        } else {
            let st = i;
            while i < bs.len() && bs[i] != b'.' && bs[i] != b'[' {
                i += 1;
            }
            let k = rest[st..i].trim();
            if k.is_empty() {
                return Err(E::compile(
                    "stury: empty key segment in edit path",
                    Some(raw),
                    Some(st),
                ));
            }
            out.push(Step::Key(k.into()));
        }
    }
    Ok(out)
}

fn parse_edit_script(script: &str) -> Result<Vec<EditOp>, E> {
    let tr = script.trim();
    if tr.is_empty() || tr == "." {
        return Ok(Vec::new());
    }
    let ce = |m: String| E::compile(m, Some(script), Some(0));
    if tr.starts_with('[') {
        let patch_ops = parse_json_patch(tr.as_bytes()).map_err(|e| {
            E::compile(
                format!("stury: invalid JSON patch: {e}"),
                Some(script),
                Some(0),
            )
        })?;
        return Ok(vec![EditOp::JsonPatch(patch_ops)]);
    }
    let mut start = 0;
    let mut parts: Vec<&str> = find_delims(tr, b'|', false)
        .into_iter()
        .map(|i| {
            let p = &tr[start..i];
            start = i + 1;
            p
        })
        .collect();
    parts.push(&tr[start..]);
    let mut ops = Vec::new();
    for st in parts
        .into_iter()
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != ".")
    {
        if let Some(inn) = st.strip_prefix("del(").and_then(|s| s.strip_suffix(')')) {
            ops.push(EditOp::Del(parse_edit_path(inn)?));
        } else if let Some(inn) = st.strip_prefix("add(").and_then(|s| s.strip_suffix(')'))
            && let Some(&semi) = find_delims(inn, b';', true).first()
        {
            let path_part = &inn[..semi];
            let val_part = inn[semi + 1..].trim();
            if path_part.contains(" after ") || path_part.contains(" before ") {
                return Err(E::compile(
                    format!("stury: invalid path in add(): '{path_part}'"),
                    Some(script),
                    None,
                )
                .with_hint(
                    "for positional insertion before/after a sibling, use sq update syntax: 'insert key = value before|after input.anchor'",
                ));
            }
            let p = parse_edit_path(path_part)?;
            let t = fjson::build(val_part.as_bytes()).map_err(|e| {
                let mut err = E::compile(
                    format!("stury: add() value is not valid JSON: {e}"),
                    Some(script),
                    None,
                );
                if val_part.contains(';') {
                    err = err.with_hint(
                        "add(.path; <json>) takes two arguments; for positional insertion before/after a sibling use sq update syntax: 'insert key = value before|after input.anchor'",
                    );
                }
                err
            })?;
            ops.push(EditOp::Add(p, ValueSpec::from_scalar(&t.to_scalar(0))));
        } else if let Some(inn) = st.strip_prefix("rename(").and_then(|s| s.strip_suffix(')'))
            && let Some(&semi) = find_delims(inn, b';', true).first()
        {
            let r = inn[semi + 1..].trim();
            if r.starts_with('.') {
                return Err(E::compile(
                    format!("stury: rename() expects a new key name, got path '{r}'"),
                    Some(script),
                    None,
                )
                .with_hint(
                    "pass only the new key name as a quoted string, e.g. rename(.services.api.image; \"container_image\")",
                ));
            }
            let nk = if r.starts_with('"') {
                dec_jstr(r, "rename()", script, 0)?
            } else {
                r.into()
            };
            ops.push(EditOp::Rename(parse_edit_path(&inn[..semi])?, nk));
        } else if let Some(&eq) = find_delims(st, b'=', true).first() {
            let p = parse_edit_path(st[..eq].trim().trim_end_matches('|').trim())?;
            let t = fjson::build(st[eq + 1..].trim().as_bytes()).map_err(|e| {
                E::compile(
                    format!("stury: edit value is not valid JSON: {e}"),
                    Some(script),
                    None,
                )
            })?;
            ops.push(EditOp::Set(p, ValueSpec::from_scalar(&t.to_scalar(0))));
        } else {
            let mut err = ce(format!("stury: unsupported edit expression '{st}'"));
            if st.contains("[]") || st.contains("|=") || st.starts_with("if ") {
                err = err.with_hint(
                    "dot-path edit supports '.a.b = <json>', 'add()', 'del()', 'rename()'; for conditional/loop edits use sq update syntax: 'for x in input.items where ... { set x.field = ... }'",
                );
            }
            return Err(err);
        }
    }
    Ok(ops)
}

pub(crate) fn run_cst_edit_loop(
    o: &CliOptions,
    cfg: Option<&ProjectConfig>,
    mut edit_one: impl FnMut(&str, &[u8], F, EditOptions) -> Result<Result<CommitResult, RunExit>, E>,
) -> Result<(RunExit, u64, bool), E> {
    let ci_req = o.check && CiSession::is_requested(o);
    if o.walked && o.files.is_empty() {
        if let Some(ci) = CiSession::start_if(ci_req, o, cfg)? {
            return Ok((ci.finish(o)?, 0, false));
        }
        return Ok((RunExit::Code(EXIT_OK), 0, false));
    }
    if o.in_place && (o.files.is_empty() || o.files.iter().any(|f| f == "-")) {
        return Err(E::usage(
            "stury: --in-place requires regular file path(s) and cannot be used with stdin ('-')",
        ));
    }
    let tf = match o.to {
        Some(OutputFormat::Format(f)) => Some(f),
        Some(OutputFormat::Raw | OutputFormat::Table | OutputFormat::Markdown) => {
            return Err(E::usage(
                "stury: edit/patch does not support '--to raw', '--to table', or '--to markdown'",
            ));
        }
        None => None,
    };
    let mut ci = CiSession::start_if(ci_req, o, cfg)?;
    let (mut dirty_any, mut docs) = (false, 0u64);
    let mut out = if o.check {
        None
    } else {
        Some(OutWriter::for_options(o)?)
    };
    let diff_color = resolve_diff_color(o);
    let ci_code = if o.subcommand == Subcommand::Patch {
        "patch.modified"
    } else {
        "edit.modified"
    };
    for fp in input_files(o) {
        cancel::check_cancelled()?;
        let eff = resolve_opt_for_file(o, cfg, fp);
        let target_label = fp.unwrap_or("<stdin>");
        if let Some(ref mut sess) = ci {
            sess.report.add_target(target_label);
        }
        let eo = EditOptions {
            target_format: tf,
            verify: eff.verify,
            edit_anchors: eff.edit_anchors,
            ..Default::default()
        };
        let mut src = if eff.decompress || eff.encoding.is_some() || eff.encoding_lossy {
            open_input_cli(fp, &eff)?
        } else {
            open_input_raw(fp, eff.max_memory, eff.from)?
        };
        refuse_compressed_in_place(&src, &eff)?;
        let (nm, fmt) = (src.name().to_owned(), src.detect_format(eff.from, fp));
        let raw = src.read_all_bounded(eff.max_memory)?;
        if eff.dups == CliDupsPolicy::Refuse {
            validate_dups_bytes(&raw, fmt, &nm, &read_opts_from_cli(&eff), eff.dups)?;
        }
        if !matches!(fmt, F::Html | F::Xlsx | F::Ods) && !fmt.caps().flags.contains(C::HAS_CST) {
            return Err(E::rt_at(
                &nm,
                format!("lossless edit is not supported for format '{}'", fmt.name()),
            ));
        }
        let is_sheet = matches!(fmt, F::Xlsx | F::Ods);
        if is_sheet && !o.check && !o.diff_preview && !o.in_place {
            check_binary_stdout_tty(o, fmt)?;
        }
        docs += 1;
        let commit = match edit_one(&nm, &raw, fmt, eo)? {
            Ok(c) => c,
            Err(ex) => return Ok((ex, docs, dirty_any)),
        };
        if !commit.dropped.is_empty() {
            match eff.facts_policy {
                CliFactsPolicy::Strict => {
                    return Err(E::rt_at(
                        &nm,
                        format!(
                            "--facts-policy strict: conversion would drop semantic facts: {}",
                            commit.dropped
                        ),
                    )
                    .with_hint("pass --facts-policy drop to allow dropping unsupported facts"));
                }
                CliFactsPolicy::Warn => {
                    let _ = writeln!(
                        io::stderr().lock(),
                        "stury: warning: {nm}: edit dropped semantic facts: {}",
                        commit.dropped
                    );
                }
                CliFactsPolicy::Preserve | CliFactsPolicy::Drop => {}
            }
        }
        let utf8_no_bom = matches!(commit.encoding, SourceEncoding::Utf8 { has_bom: false });
        let encoded;
        let bytes: &[u8] = if utf8_no_bom {
            &commit.bytes
        } else {
            encoded = commit.render_original_encoding();
            &encoded
        };
        if !o.check && !o.diff_preview && !o.in_place {
            if let Some(ex) = emit_bytes(o, fp, bytes, out.as_mut().unwrap())? {
                return Ok((ex, docs, dirty_any));
            }
            continue;
        }
        let (dirty, diff_old, diff_new) = if is_sheet {
            let old_s = format_sheet_summary(&raw);
            let new_s = format_sheet_summary(bytes);
            let changed = match (&old_s, &new_s) {
                (Some(a), Some(b)) => a != b,
                _ => bytes != raw.as_slice(),
            };
            (changed, old_s, new_s)
        } else {
            (bytes != raw.as_slice(), None, None)
        };
        if o.check {
            if dirty {
                if let Some(ref mut sess) = ci {
                    sess.report.push(CiFinding::error(
                        ci_code,
                        target_label,
                        format!("would modify: {nm}"),
                    ));
                } else {
                    let _ = writeln!(io::stderr().lock(), "would modify: {nm}");
                }
            }
            dirty_any |= dirty;
        } else if o.diff_preview {
            dirty_any |= dirty;
            if dirty {
                let udiff = match (&diff_old, &diff_new) {
                    (Some(a), Some(b)) => {
                        format_unified_diff(&nm, a.as_bytes(), b.as_bytes(), diff_color)
                    }
                    _ => format_unified_diff(&nm, &raw, bytes, diff_color),
                };
                if let Some(ex) = emit_bytes(o, fp, udiff.as_bytes(), out.as_mut().unwrap())? {
                    return Ok((ex, docs, dirty_any));
                }
            }
        } else if dirty && let Some(ex) = emit_bytes(o, fp, bytes, out.as_mut().unwrap())? {
            return Ok((ex, docs, dirty_any));
        }
    }
    if let Some(sess) = ci {
        return Ok((sess.finish(o)?, docs, dirty_any));
    }
    if !o.in_place
        && !o.check
        && (!o.diff_preview || dirty_any || o.output_file.is_some())
        && let Some(mut w) = out
        && let Err(e) = w.flush_final()
    {
        return match map_write_err(stury::model::write::WriteError::Io(e)) {
            Ok(ex) => Ok((ex, docs, dirty_any)),
            Err(err) => Err(err),
        };
    }
    Ok((
        RunExit::Code(if (o.check || o.diff_preview) && dirty_any {
            EXIT_FALSE_OR_DIRTY
        } else {
            EXIT_OK
        }),
        docs,
        dirty_any,
    ))
}

fn try_fast_edit(
    fmt: F,
    raw: &[u8],
    ops: &[EditOp],
    eo: EditOptions,
) -> Result<Option<CommitResult>, EditError> {
    if eo.verify || eo.edit_anchors {
        return Ok(None);
    }
    let svs: Option<Vec<Vec<EditStep<'_>>>> = ops
        .iter()
        .map(|op| match op {
            EditOp::Set(p, _) | EditOp::Rename(p, _) => p
                .iter()
                .map(|s| match s {
                    Step::Key(k) => Some(EditStep::Key(k)),
                    Step::Idx(i) if *i >= 0 => Some(EditStep::Index(*i as usize)),
                    Step::Idx(_) => None,
                })
                .collect(),
            EditOp::Add(..) | EditOp::Del(_) | EditOp::JsonPatch(_) => None,
        })
        .collect();
    let Some(svs) = svs else {
        return Ok(None);
    };
    let bops: Vec<_> = ops
        .iter()
        .zip(&svs)
        .map(|(op, path)| match op {
            EditOp::Set(_, v) => BatchEditOp::Set {
                path,
                value: v.clone(),
            },
            EditOp::Rename(_, k) => BatchEditOp::Rename { path, new_key: k },
            EditOp::Add(..) | EditOp::Del(_) | EditOp::JsonPatch(_) => unreachable!(),
        })
        .collect();
    match fmt {
        F::Json => EditSession::try_fast_json_commit(raw, &bops, eo),
        F::Hcl => EditSession::try_fast_hcl_commit(raw, &bops, eo),
        _ => Ok(None),
    }
}

pub(crate) fn is_sq_edit_script(o: &CliOptions, script: &str) -> bool {
    if o.explicit_lang {
        return o.lang == QueryLang::Sq;
    }
    if o.filter_file.as_deref().is_some_and(|p| {
        Path::new(p)
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("sq"))
    }) {
        return true;
    }
    let t = script.trim_start();
    !(t.is_empty()
        || t.starts_with('.')
        || t.starts_with('[')
        || t.starts_with("del(")
        || t.starts_with("add(")
        || t.starts_with("rename("))
}

pub(crate) fn is_dot_edit_script(script: &str) -> bool {
    let t = script.trim_start();
    t.starts_with('.') || t.starts_with("del(") || t.starts_with("add(") || t.starts_with("rename(")
}

pub(crate) fn format_sheet_summary(bytes: &[u8]) -> Option<String> {
    use std::fmt::Write as _;
    let reader = SheetReader::open(bytes).ok()?;
    let wb = reader.read_workbook(&SheetReadOptions::default()).ok()?;
    let mut out = String::new();
    for sh in &wb.sheets {
        for (&coord, cell) in &sh.cells {
            let a1 = format_a1(coord);
            let _ = write!(out, "{}!{a1} = ", sh.name);
            if let Some(ref f) = cell.formula {
                let _ = writeln!(out, "={f} (cached: {:?})", cell.value);
            } else {
                let _ = writeln!(out, "{:?}", cell.value);
            }
        }
    }
    Some(out)
}

fn resolve_default_sheet_target(raw: &[u8], sheet_opt: Option<&str>) -> SheetTarget {
    let Some(name) = sheet_opt else {
        return SheetTarget::Index(0);
    };
    if let Ok(r) = SheetReader::open(raw)
        && r.resolve_sheet(&SheetSelector::Name(name.to_owned()))
            .is_ok()
    {
        return SheetTarget::Name(name.to_owned());
    }
    if let Ok(idx) = name.parse::<usize>() {
        return SheetTarget::Index(idx);
    }
    SheetTarget::Name(name.to_owned())
}

fn parse_sheet_step_target(
    raw: &[u8],
    nm: &str,
    steps: &[Step],
    sheet_opt: Option<&str>,
) -> Result<(SheetTarget, stury::formats::sheet::CellCoord), E> {
    let bad = |msg: &str| {
        E::rt_at(nm, msg)
            .with_hint("use A1 cell paths like '.A1 = 42' or '.Sheet1.B2 = \"=SUM(A1:A5)\"'")
    };
    match steps {
        [Step::Key(cell)] => {
            let coord = parse_a1(cell)
                .ok_or_else(|| bad(&format!("invalid A1 cell reference '{cell}'")))?;
            Ok((resolve_default_sheet_target(raw, sheet_opt), coord))
        }
        [Step::Key(sheet), Step::Key(cell)] => {
            let coord = parse_a1(cell)
                .ok_or_else(|| bad(&format!("invalid A1 cell reference '{cell}'")))?;
            Ok((SheetTarget::Name(sheet.clone()), coord))
        }
        [Step::Idx(idx), Step::Key(cell)] if *idx >= 0 => {
            let coord = parse_a1(cell)
                .ok_or_else(|| bad(&format!("invalid A1 cell reference '{cell}'")))?;
            Ok((SheetTarget::Index(*idx as usize), coord))
        }
        _ => Err(bad(&format!(
            "unsupported spreadsheet edit path '{}'",
            format_step_path(steps)
        ))),
    }
}

fn value_spec_to_cell_edit(
    nm: &str,
    sheet: SheetTarget,
    coord: stury::formats::sheet::CellCoord,
    val: &ValueSpec,
) -> Result<CellEdit, E> {
    Ok(match val {
        ValueSpec::Null => CellEdit::ClearCell { sheet, coord },
        ValueSpec::Bool(b) => CellEdit::SetValue {
            sheet,
            coord,
            value: CellValue::Bool(*b),
        },
        ValueSpec::Int(i) => CellEdit::SetValue {
            sheet,
            coord,
            value: CellValue::Int(*i),
        },
        ValueSpec::Float(f) => CellEdit::SetValue {
            sheet,
            coord,
            value: CellValue::Float(*f),
        },
        ValueSpec::String(s) if s.starts_with('=') => CellEdit::SetFormula {
            sheet,
            coord,
            formula: s.clone(),
        },
        ValueSpec::String(s) => CellEdit::SetValue {
            sheet,
            coord,
            value: CellValue::Str(s.clone()),
        },
        _ => {
            return Err(E::rt_at(
                nm,
                "spreadsheet cells only accept scalar values (number, string, bool, null) or '=...' formulas",
            ));
        }
    })
}

fn diff_pointer_to_steps(nm: &str, ptr: &str) -> Result<Vec<Step>, E> {
    let rest = ptr
        .strip_prefix('/')
        .ok_or_else(|| E::rt_at(nm, format!("invalid JSON Pointer '{ptr}'")))?;
    let mut out = Vec::new();
    for seg in rest.split('/') {
        let dec = seg.replace("~1", "/").replace("~0", "~");
        if out.is_empty()
            && dec.chars().all(|c| c.is_ascii_digit())
            && !dec.is_empty()
            && let Ok(i) = dec.parse::<isize>()
        {
            out.push(Step::Idx(i));
            continue;
        }
        out.push(Step::Key(dec));
    }
    Ok(out)
}

fn diff_ops_to_cell_edits(
    raw: &[u8],
    nm: &str,
    patch_ops: &[DiffOp],
    sheet_opt: Option<&str>,
) -> Result<Vec<CellEdit>, E> {
    let mut out = Vec::with_capacity(patch_ops.len());
    for op in patch_ops {
        match op {
            DiffOp::Add { path, value } | DiffOp::Replace { path, value, .. } => {
                let steps = diff_pointer_to_steps(nm, path)?;
                let (sheet, coord) = parse_sheet_step_target(raw, nm, &steps, sheet_opt)?;
                let vs = value.to_value_spec().map_err(|e| E::rt_at(nm, e))?;
                out.push(value_spec_to_cell_edit(nm, sheet, coord, &vs)?);
            }
            DiffOp::Remove { path } => {
                let steps = diff_pointer_to_steps(nm, path)?;
                let (sheet, coord) = parse_sheet_step_target(raw, nm, &steps, sheet_opt)?;
                out.push(CellEdit::ClearCell { sheet, coord });
            }
            _ => {
                return Err(E::rt_at(
                    nm,
                    "spreadsheet patching only supports 'add', 'replace', and 'remove' patch operations",
                ));
            }
        }
    }
    Ok(out)
}

fn patch_sheet_commit(
    raw: &[u8],
    nm: &str,
    edits: &[CellEdit],
    max_memory: Option<usize>,
) -> Result<CommitResult, E> {
    let mut limits = SheetLimits::default();
    if let Some(cap) = max_memory {
        limits.max_uncompressed_bytes = cap;
    }
    let opts = PatchOptions {
        recalculate: true,
        limits,
    };
    let bytes = patch_workbook(raw, edits, &opts).map_err(|e| E::rt_at(nm, e))?;
    Ok(CommitResult {
        bytes,
        edits: Vec::new(),
        dropped: FactMask::NONE,
        unshared: Vec::new(),
        encoding: SourceEncoding::Utf8 { has_bom: false },
    })
}

fn edit_ops_to_cell_edits(
    raw: &[u8],
    nm: &str,
    ops: &[EditOp],
    sheet_opt: Option<&str>,
) -> Result<Vec<CellEdit>, E> {
    let mut edits = Vec::with_capacity(ops.len());
    for op in ops {
        match op {
            EditOp::Set(p, v) | EditOp::Add(p, v) => {
                let (sheet, coord) = parse_sheet_step_target(raw, nm, p, sheet_opt)?;
                edits.push(value_spec_to_cell_edit(nm, sheet, coord, v)?);
            }
            EditOp::Del(p) => {
                let (sheet, coord) = parse_sheet_step_target(raw, nm, p, sheet_opt)?;
                edits.push(CellEdit::ClearCell { sheet, coord });
            }
            EditOp::JsonPatch(patch_ops) => {
                edits.extend(diff_ops_to_cell_edits(raw, nm, patch_ops, sheet_opt)?);
            }
            EditOp::Rename(..) => {
                return Err(E::rt_at(
                    nm,
                    "rename() is not supported on spreadsheet cell edits",
                ));
            }
        }
    }
    Ok(edits)
}

pub(crate) fn patch_sheet_with_script(
    raw: &[u8],
    nm: &str,
    script: &str,
    sheet_opt: Option<&str>,
    max_memory: Option<usize>,
) -> Result<Vec<u8>, E> {
    let ops = parse_edit_script(script)?;
    let edits = edit_ops_to_cell_edits(raw, nm, &ops, sheet_opt)?;
    Ok(patch_sheet_commit(raw, nm, &edits, max_memory)?.bytes)
}

pub(crate) fn patch_sheet_with_diff_ops(
    raw: &[u8],
    nm: &str,
    patch_ops: &[DiffOp],
    sheet_opt: Option<&str>,
    max_memory: Option<usize>,
) -> Result<Vec<u8>, E> {
    let edits = diff_ops_to_cell_edits(raw, nm, patch_ops, sheet_opt)?;
    Ok(patch_sheet_commit(raw, nm, &edits, max_memory)?.bytes)
}

fn apply_edit_ops_to_session(
    s: &mut EditSession,
    nm: &str,
    ops: &[EditOp],
    create: bool,
) -> Result<(), E> {
    for op in ops {
        match op {
            EditOp::JsonPatch(patch_ops) => {
                apply_patch_to_session(s, patch_ops).map_err(|e| E::rt_at(nm, e))?;
            }
            EditOp::Set(p, v) => {
                let st = resolve_steps(s, p)?;
                let res = if create {
                    s.set_path(&st, v.clone(), true)
                } else {
                    s.set(EditTarget::Path(&st), v.clone())
                };
                res.map_err(|e| diagnose_edit_error(nm, s, p, e))?;
            }
            EditOp::Add(p, v) => {
                let Some((leaf, parent)) = p.split_last() else {
                    return Err(E::rt_at(nm, EditError::InvalidTarget));
                };
                if let Step::Idx(raw_i) = leaf {
                    let parent_st = resolve_steps(s, parent)?;
                    let Some(len) = seq_len_at(s, &parent_st) else {
                        return Err(diagnose_edit_error(nm, s, p, EditError::InvalidTarget));
                    };
                    let idx = if *raw_i >= 0 {
                        let i = *raw_i as usize;
                        if i > len {
                            return Err(diagnose_edit_error(nm, s, p, EditError::NotFound));
                        }
                        i
                    } else {
                        let abs = (-*raw_i) as usize;
                        if abs > len {
                            return Err(diagnose_edit_error(nm, s, p, EditError::NotFound));
                        }
                        len - abs
                    };
                    let _ = s
                        .insert(
                            EditTarget::Path(&parent_st),
                            Position::At(idx),
                            InsertSpec::Item(v.clone()),
                        )
                        .map_err(|e| diagnose_edit_error(nm, s, p, e))?;
                } else {
                    let st = resolve_steps(s, p)?;
                    s.set_path(&st, v.clone(), create)
                        .map_err(|e| diagnose_edit_error(nm, s, p, e))?;
                }
            }
            EditOp::Del(p) => {
                let st = resolve_steps(s, p)?;
                s.delete(EditTarget::Path(&st))
                    .map_err(|e| diagnose_edit_error(nm, s, p, e))?;
            }
            EditOp::Rename(p, k) => {
                let st = resolve_steps(s, p)?;
                s.rename(EditTarget::Path(&st), k)
                    .map_err(|e| diagnose_edit_error(nm, s, p, e))?;
            }
        }
    }
    Ok(())
}

pub(crate) fn apply_edit_script_to_session(
    s: &mut EditSession,
    nm: &str,
    script: &str,
    create: bool,
) -> Result<(), E> {
    let ops = parse_edit_script(script)?;
    apply_edit_ops_to_session(s, nm, &ops, create)
}

pub(crate) fn run_edit_cst_ops(o: &CliOptions, script: &str, cfg: Option<&ProjectConfig>) -> Res {
    let ops = parse_edit_script(script)?;
    let (ex, _, _) = run_cst_edit_loop(o, cfg, |nm, raw, fmt, eo| {
        if matches!(fmt, F::Xlsx | F::Ods) {
            let edits = edit_ops_to_cell_edits(raw, nm, &ops, o.sheet.as_deref())?;
            return patch_sheet_commit(raw, nm, &edits, o.max_memory).map(Ok);
        }
        let ee = |e: EditError| E::rt_at(nm, e);
        if !o.create
            && matches!(fmt, F::Json | F::Hcl)
            && let Some(c) = try_fast_edit(fmt, raw, &ops, eo).map_err(ee)?
        {
            return Ok(Ok(c));
        }
        let mut s = EditSession::parse_encoded(raw, None, fmt).map_err(ee)?;
        s.set_edit_anchors(eo.edit_anchors);
        apply_edit_ops_to_session(&mut s, nm, &ops, o.create)?;
        s.commit(eo).map(Ok).map_err(ee)
    })?;
    Ok(ex)
}

pub(crate) fn run_merge_patch(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    let path = o
        .merge_patch
        .as_deref()
        .ok_or_else(|| E::usage("stury: --merge-patch requires a JSON Merge Patch file path"))?;
    let raw_patch = read_text_file(path, o.max_memory)?;
    let tape = fjson::build_with_options(raw_patch.as_bytes(), jopts(o.max_depth, false)).map_err(
        |e| {
            E::compile(
                format!("stury: {path}: invalid JSON Merge Patch: {}", e.kind),
                if o.redact.is_empty() {
                    Some(&raw_patch)
                } else {
                    None
                },
                Some(e.offset as usize),
            )
        },
    )?;
    let patch = DiffValue::from_tape(&tape, 0);
    let (ex, _, _) = run_cst_edit_loop(o, cfg, |nm, raw, fmt, eo| {
        let mut s = EditSession::parse_encoded(raw, None, fmt).map_err(|e| E::rt_at(nm, e))?;
        s.set_edit_anchors(eo.edit_anchors);
        let cur = {
            let (t, _, _) = s.project_tape().map_err(|e| E::rt_at(nm, e))?;
            DiffValue::from_tape(&t, 0)
        };
        let ops = merge_patch_to_diff_ops(&cur, &patch);
        apply_patch_to_session(&mut s, &ops).map_err(|e| E::rt_at(nm, e))?;
        s.commit(eo).map(Ok).map_err(|e| E::rt_at(nm, e))
    })?;
    Ok(ex)
}

pub(crate) fn run_patch(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if o.merge_patch.is_some() {
        return run_merge_patch(o, cfg);
    }
    let raw_patch = if let Some(ref fp) = o.filter_file {
        read_text_file(fp, o.max_memory)?
    } else if let Some(ref arg) = o.filter {
        let tr = arg.trim_start();
        if tr.starts_with('[') {
            arg.clone()
        } else {
            read_text_file(arg, o.max_memory)?
        }
    } else {
        return Err(E::usage(
            "stury: patch requires a JSON Patch argument or -f PATCH_FILE (stury patch PATCH [FILE...])",
        ));
    };
    let patch_ops = parse_json_patch(raw_patch.as_bytes()).map_err(|e| {
        E::compile(
            format!("stury: invalid JSON patch: {e}"),
            Some(&raw_patch),
            Some(0),
        )
    })?;
    let (ex, _, _) = run_cst_edit_loop(o, cfg, |nm, raw, fmt, eo| {
        if matches!(fmt, F::Xlsx | F::Ods) {
            let edits = diff_ops_to_cell_edits(raw, nm, &patch_ops, o.sheet.as_deref())?;
            return patch_sheet_commit(raw, nm, &edits, o.max_memory).map(Ok);
        }
        let mut s = EditSession::parse_encoded(raw, None, fmt).map_err(|e| E::rt_at(nm, e))?;
        s.set_edit_anchors(eo.edit_anchors);
        apply_patch_to_session(&mut s, &patch_ops).map_err(|e| E::rt_at(nm, e))?;
        s.commit(eo).map(Ok).map_err(|e| E::rt_at(nm, e))
    })?;
    Ok(ex)
}

pub(crate) fn validate_edit_lang(o: &CliOptions) -> Result<(String, String), E> {
    if o.explicit_lang && !matches!(o.lang, QueryLang::Sq | QueryLang::Jq) {
        return Err(E::usage(format!(
            "stury: edit does not support --{} (use --sq or --jq)",
            o.lang.name()
        )));
    }
    if o.filter.is_none() && o.filter_file.is_none() && o.merge_patch.is_none() {
        return Err(E::usage(if o.explicit_lang && o.lang == QueryLang::Sq {
            "stury: edit --sq requires an update expression or -f FILE"
        } else {
            "stury: edit requires an edit expression, -f FILE, or --merge-patch"
        }));
    }
    resolve_filter(o)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::args::ReportFormat;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_dir(tag: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir = std::env::temp_dir().join(format!(
            "stury_edit_ci_{tag}_{}_{}",
            std::process::id(),
            nanos
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn edit_and_patch_check_ci_report_and_baseline() {
        let dir = tmp_dir("reports");
        let clean = dir.join("clean.json");
        let dirty = dir.join("dirty.json");
        let sarif_out = dir.join("edit.sarif");
        let junit_out = dir.join("edit.xml");
        let gh_out = dir.join("patch.github");
        let bl_path = dir.join("baseline.json");
        fs::write(&clean, "{\"v\": 2}\n").unwrap();
        fs::write(&dirty, "{\"v\": 1}\n").unwrap();

        let clean_s = clean.to_string_lossy().into_owned();
        let dirty_s = dirty.to_string_lossy().into_owned();
        let root_s = dir.to_string_lossy().into_owned();

        // 1. Plain --check without --report preserves clean=0 / dirty=1 exit status.
        let o_clean = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            files: vec![clean_s.clone()],
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_clean, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_OK)
        );
        let o_dirty = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            files: vec![clean_s.clone(), dirty_s.clone()],
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_dirty, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_FALSE_OR_DIRTY)
        );

        // 2. edit --check --report sarif emits SARIF v2.1.0 with edit.modified rule.
        let o_sarif = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            report: Some(ReportFormat::Sarif),
            baseline_root: Some(root_s.clone()),
            output_file: Some(sarif_out.to_string_lossy().into_owned()),
            files: vec![clean_s.clone(), dirty_s.clone()],
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_sarif, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_FALSE_OR_DIRTY)
        );
        let sarif = fs::read_to_string(&sarif_out).unwrap();
        assert!(sarif.contains("\"version\": \"2.1.0\""), "{sarif}");
        assert!(sarif.contains("\"ruleId\": \"edit.modified\""), "{sarif}");
        assert!(sarif.contains("\"uri\": \"dirty.json\""), "{sarif}");
        assert!(!sarif.contains("clean.json"), "{sarif}");

        // 3. edit --check --report junit includes both passing and failing targets.
        let o_junit = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            report: Some(ReportFormat::Junit),
            baseline_root: Some(root_s.clone()),
            output_file: Some(junit_out.to_string_lossy().into_owned()),
            files: vec![clean_s.clone(), dirty_s.clone()],
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_junit, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_FALSE_OR_DIRTY)
        );
        let xml = fs::read_to_string(&junit_out).unwrap();
        assert!(xml.contains("tests=\"2\" failures=\"1\""), "{xml}");
        assert!(xml.contains("name=\"clean.json\"/>"), "{xml}");
        assert!(xml.contains("type=\"edit.modified\""), "{xml}");

        // 4. patch --check --report github emits ::error with patch.modified.
        let o_patch = CliOptions {
            subcommand: Subcommand::Patch,
            check: true,
            filter: Some(r#"[{"op":"replace","path":"/v","value":2}]"#.into()),
            report: Some(ReportFormat::Github),
            baseline_root: Some(root_s.clone()),
            output_file: Some(gh_out.to_string_lossy().into_owned()),
            files: vec![dirty_s.clone()],
            ..Default::default()
        };
        assert_eq!(
            run_patch(&o_patch, None).unwrap(),
            RunExit::Code(EXIT_FALSE_OR_DIRTY)
        );
        let gh = fs::read_to_string(&gh_out).unwrap();
        assert!(
            gh.starts_with("::error file=dirty.json,title=patch.modified::would modify:"),
            "{gh}"
        );

        // 5. Baseline create -> suppress returns EXIT_OK.
        let o_upd = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            update_baseline: Some(bl_path.to_string_lossy().into_owned()),
            baseline_root: Some(root_s.clone()),
            files: vec![clean_s.clone(), dirty_s.clone()],
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_upd, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_OK)
        );
        let o_bl = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            baseline: Some(bl_path.to_string_lossy().into_owned()),
            baseline_root: Some(root_s),
            report: Some(ReportFormat::Json),
            output_file: Some(dir.join("bl_out.json").to_string_lossy().into_owned()),
            files: vec![clean_s, dirty_s],
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_bl, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_OK)
        );

        // 6. Empty walked directory with --check --report json emits clean empty report.
        let empty_json = dir.join("empty.json");
        let o_empty = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            walked: true,
            report: Some(ReportFormat::Json),
            output_file: Some(empty_json.to_string_lossy().into_owned()),
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_empty, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_OK)
        );
        let empty_rep = fs::read_to_string(&empty_json).unwrap();
        assert!(empty_rep.contains("\"errors\": 0"), "{empty_rep}");

        let _ = fs::remove_dir_all(&dir);
    }
}
