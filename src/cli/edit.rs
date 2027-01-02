//! Lossless CST `edit` subcommand (`EditSession`, `ops::diff::apply_patch_to_session`),
//! supporting `."quoted"`, negative array indices, `add()`, `--create`, `--diff`,
//! `--verify`, `--edit-anchors`, RFC 6902 JSON Patch, `--merge-patch`, and path-aware `did_you_mean`.

#![forbid(unsafe_code)]

use std::io::{self, Write};
use std::path::Path;

use stury::formats::dispatch::for_each_doc_tape;
use stury::formats::json as fjson;
use stury::formats::sheet::{
    CellEdit, CellValue, PatchOptions, SheetLimits, SheetReadOptions, SheetReader, SheetSelector,
    SheetTarget, format_a1, parse_a1, patch_workbook,
};
use stury::host::SystemClock;
use stury::lang::did_you_mean;
use stury::model::columnar::ScalarValue;
use stury::model::cst::{SourceEncoding, SyntaxKind as SK};
use stury::model::facts::FactMask;
use stury::model::format::{CapFlags as C, FormatId as F};
use stury::ops::diff::{
    DiffOp, DiffValue, apply_patch_cst, apply_patch_to_session, parse_json_patch,
};
use stury::ops::edit::{
    BatchEditOp, CommitResult, EditError, EditOptions, EditSession, EditStep, EditTarget,
    InsertSpec, Position, ValueSpec,
};
use stury::ops::schema::{SchemaDoc, ValidateOptions, ValidateScratch, validate_tape};

use super::RunExit;
use super::args::{CliDupsPolicy, CliFactsPolicy, CliOptions, OutputFormat, QueryLang};
use super::baseline::CiSession;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::{CliError as E, EXIT_FALSE_OR_DIRTY, EXIT_OK, format_unified_diff};
use super::eval::{CompiledQuery, QueryInput, compile_query, eval_compiled};
use super::input::{
    Res, StrErr, emit_bytes, input_files, jopts, map_write_err, read_opts_from_cli, resolve_filter,
};
use super::io::{
    AtomicFileWriter, open_input_cli, open_input_raw, read_file_bounded, read_text_file,
    refuse_compressed_in_place,
};
use super::out::{OutWriter, check_binary_stdout_tty, compact_json_scalar, resolve_diff_color};
use super::report_ci::CiFinding;
use super::transform::{merge_patch_to_diff_ops, validate_dups_bytes};

enum EditOp {
    Set(Vec<Step>, ValueSpec),
    Add(Vec<Step>, ValueSpec),
    Del(Vec<Step>),
    Rename(Vec<Step>, String),
    JsonPatch(Vec<DiffOp>),
}

#[derive(Clone)]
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
    if err == EditError::AliasUnshare {
        return E::rt_at(nm, format!("{err} (pass --edit-anchors to unshare safely)"));
    }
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
    match fjson::build(raw.as_bytes(), fjson::ParseOptions::default()).map(|t| t.to_scalar(0)) {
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
    let tr = script.trim_start_matches('\u{feff}').trim();
    if tr.is_empty() || tr == "." {
        return Ok(Vec::new());
    }
    let ce = |m: String| {
        let mut err = E::compile(m, Some(script), Some(0));
        if Path::new(tr).exists() {
            err = err.with_hint(
                "first positional argument to 'stury edit' is an edit expression (e.g. '.key = value' or -f SCRIPT)",
            );
        }
        err
    };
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
            let t = fjson::build(val_part.as_bytes(), fjson::ParseOptions::default()).map_err(|e| {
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
            let t = fjson::build(
                st[eq + 1..].trim().as_bytes(),
                fjson::ParseOptions::default(),
            )
            .map_err(|e| {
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

/// In-memory staged edit ready for verification and atomic multi-file commit.
pub(crate) struct StagedEdit {
    pub(crate) label: String,
    pub(crate) target_path: String,
    pub(crate) format: F,
    pub(crate) orig_bytes: Vec<u8>,
    pub(crate) new_bytes: Vec<u8>,
    pub(crate) dirty: bool,
    pub(crate) diff_old: Option<String>,
    pub(crate) diff_new: Option<String>,
}

/// Optional compiled verification rules run against every staged output before any file commits.
#[derive(Default)]
pub(crate) struct EditVerifyConfig<'a> {
    pub(crate) schema: Option<(&'a SchemaDoc, &'a str)>,
    pub(crate) query: Option<(&'a CompiledQuery, &'a str, &'a CliOptions)>,
    pub(crate) max_depth: Option<usize>,
    pub(crate) max_nodes: Option<usize>,
    pub(crate) max_errors: Option<usize>,
    pub(crate) assert_format: Option<bool>,
    pub(crate) diff_on_fail: bool,
    pub(crate) color_diff: bool,
}

/// Outcome for a single file inside an atomic batch commit.
#[derive(Debug)]
pub(crate) struct AtomicFileResult {
    pub(crate) label: String,
    pub(crate) changed: bool,
    pub(crate) written: bool,
    pub(crate) diff: String,
}

/// Loads and compiles a JSON Schema, SQL DDL, XSD, or DTD schema once for batch verification.
fn compile_verify_schema_bytes(
    bytes: &[u8],
    label: &str,
    dialect: Option<&str>,
    opts: &CliOptions,
) -> Result<SchemaDoc, E> {
    if let Some(other) = dialect
        && stury::ops::schema::SchemaDialect::from_name(other).is_none()
    {
        return Err(E::usage(format!(
            "stury: unknown verification schema dialect '{other}' (expected json-schema, sql-ddl, xsd, or dtd)"
        )));
    }
    super::schema::load_offline_schema_bytes(bytes, dialect, Some(label), opts)
        .map_err(|e| E::rt_at(label, format!("verification schema error: {e}")))
}

/// Compiles a verification query expression once using `lang` (default: `jq`).
pub(crate) fn compile_verify_query(
    expr: &str,
    lang: QueryLang,
    opts: &CliOptions,
) -> Result<CompiledQuery, E> {
    compile_query(lang, expr, opts).map_err(|e| match e {
        super::eval::EvalError::Compile(m, off) => E::compile(m, Some(expr), off),
        super::eval::EvalError::Runtime(m) => E::runtime(m),
        super::eval::EvalError::Cancelled => cancel::cancelled_error(),
    })
}

fn format_diff_pair(
    label: &str,
    orig: &[u8],
    new: &[u8],
    diff_old: Option<&str>,
    diff_new: Option<&str>,
    color: bool,
) -> String {
    match (diff_old, diff_new) {
        (Some(a), Some(b)) => format_unified_diff(label, a.as_bytes(), b.as_bytes(), color),
        _ => format_unified_diff(label, orig, new, color),
    }
}

fn format_staged_diff(item: &StagedEdit, color: bool) -> String {
    format_diff_pair(
        &item.label,
        &item.orig_bytes,
        &item.new_bytes,
        item.diff_old.as_deref(),
        item.diff_new.as_deref(),
        color,
    )
}

fn ensure_unique_targets(staged: &[StagedEdit]) -> Result<(), E> {
    let mut seen: std::collections::HashMap<std::path::PathBuf, &str> =
        std::collections::HashMap::with_capacity(staged.len());
    for item in staged {
        if item.target_path.is_empty() {
            continue;
        }
        let canon = std::fs::canonicalize(&item.target_path)
            .unwrap_or_else(|_| std::path::PathBuf::from(&item.target_path));
        if let Some(prev) = seen.insert(canon, item.label.as_str()) {
            return Err(E::usage(format!(
                "stury: duplicate target path in atomic edit: '{prev}' and '{}' resolve to the same file",
                item.label
            )));
        }
    }
    Ok(())
}

fn rollback_one_file(target_path: &str, orig_bytes: &[u8]) -> Result<(), String> {
    let mut w = AtomicFileWriter::create(target_path, true, false).map_err(|e| e.message)?;
    w.write_all(orig_bytes).map_err(|e| e.to_string())?;
    w.sync_all().map_err(|e| e.to_string())?;
    w.commit().map_err(|e| e.to_string())
}

/// Validates a single staged byte buffer against all configured verification checks.
fn verify_staged_edit(edit: &StagedEdit, cfg: &EditVerifyConfig<'_>) -> Result<(), String> {
    if let Some((doc, schema_label)) = cfg.schema {
        let mut vo = ValidateOptions::default();
        vo.max_depth = cfg.max_depth.unwrap_or(vo.max_depth);
        vo.max_nodes = cfg.max_nodes;
        vo.max_errors = cfg.max_errors.unwrap_or(vo.max_errors);
        vo.assert_format = cfg.assert_format;
        let mut sc = ValidateScratch::new();
        let format_err =
            |doc_idx: Option<usize>, rep: &stury::ops::schema::ValidationReport| -> String {
                let first = rep
                    .result
                    .findings
                    .first()
                    .map_or("validation failed", |f| f.message.as_str());
                let path = rep.details.first().map_or("", |d| d.instance_path.as_str());
                let where_s = if path.is_empty() {
                    String::new()
                } else {
                    format!(" at {path}")
                };
                let doc_s = doc_idx
                    .map(|i| format!(" (doc #{})", i + 1))
                    .unwrap_or_default();
                format!("schema verification failed ({schema_label}){doc_s}{where_s}: {first}")
            };
        if matches!(edit.format, F::Json | F::Xml) {
            let mut ro = stury::formats::dispatch::ReadOptions::default();
            ro.max_depth = cfg.max_depth;
            ro.max_nodes = cfg.max_nodes;
            let rep = super::schema::validate_doc_bytes(
                doc,
                edit.format,
                &edit.new_bytes,
                &vo,
                &ro,
                &mut sc,
                None,
            );
            if !rep.valid {
                return Err(format_err(None, &rep));
            }
        } else {
            let mut ro = stury::formats::dispatch::ReadOptions::default();
            ro.max_depth = cfg.max_depth;
            ro.max_nodes = cfg.max_nodes;
            let is_multi = edit.format.caps().flags.contains(C::MULTI_DOC);
            let mut doc_idx = 0usize;
            let mut schema_fail: Option<String> = None;
            for_each_doc_tape::<StrErr>(&edit.new_bytes, edit.format, &ro, |t, _| {
                let rep = validate_tape(doc, t, &vo, &mut sc, None);
                if !rep.valid {
                    schema_fail = Some(format_err(is_multi.then_some(doc_idx), &rep));
                    return Err(StrErr(String::new()));
                }
                doc_idx += 1;
                Ok(())
            })
            .map_err(|e| {
                schema_fail
                    .take()
                    .unwrap_or_else(|| format!("schema '{schema_label}' parse failed: {}", e.0))
            })?;
            if let Some(msg) = schema_fail {
                return Err(msg);
            }
            if doc_idx == 0 {
                return Err(format!("schema '{schema_label}': empty document"));
            }
        }
    }

    if let Some((compiled, expr, opts)) = cfg.query {
        let (eng, clk) = (super::input::make_engine(opts), SystemClock::new());
        let inp = QueryInput::raw(&edit.new_bytes, edit.format, false);
        let vals = eval_compiled(compiled, inp, opts, &eng, &clk).map_err(|e| {
            let msg = match e {
                super::eval::EvalError::Compile(m, _) | super::eval::EvalError::Runtime(m) => m,
                super::eval::EvalError::Cancelled => String::from("cancelled"),
            };
            format!("query verification failed ({expr}): {msg}")
        })?;
        if vals.is_empty() {
            return Err(format!(
                "query verification failed ({expr}): query returned no values"
            ));
        }
        for v in &vals {
            if matches!(
                v,
                ScalarValue::Bool(false) | ScalarValue::Null | ScalarValue::Absent
            ) {
                return Err(format!(
                    "query verification failed ({expr}): returned {}",
                    compact_json_scalar(v)
                ));
            }
        }
    }
    Ok(())
}

/// Verifies every staged edit, writes sibling temp files (same directory/filesystem) with
/// `sync_all`, and commits via atomic rename ONLY if every file passes. Leaves all originals
/// untouched and removes all temp files on any error (and attempts best-effort rollback of
/// already-renamed files if a later rename fails).
pub(crate) fn verify_and_commit_atomic(
    staged: &[StagedEdit],
    verify: &EditVerifyConfig<'_>,
    commit_to_disk: bool,
    dry_run: bool,
    include_diffs: bool,
) -> Result<Vec<AtomicFileResult>, E> {
    commit_staged_with(
        staged,
        verify,
        commit_to_disk,
        dry_run,
        include_diffs,
        |_idx, w| w.commit(),
    )
}

fn commit_staged_with(
    staged: &[StagedEdit],
    verify: &EditVerifyConfig<'_>,
    commit_to_disk: bool,
    dry_run: bool,
    include_diffs: bool,
    mut commit_fn: impl FnMut(usize, &mut AtomicFileWriter) -> io::Result<()>,
) -> Result<Vec<AtomicFileResult>, E> {
    if commit_to_disk && !dry_run {
        ensure_unique_targets(staged)?;
    }

    // Phase 1: verify ALL staged edits before creating a single temp file.
    let mut failures: Vec<String> = Vec::new();
    let mut diff_previews: Vec<String> = Vec::new();
    for item in staged {
        if let Err(msg) = verify_staged_edit(item, verify) {
            failures.push(format!("{}: {msg}", item.label));
            if verify.diff_on_fail && item.dirty {
                let d = format_staged_diff(item, verify.color_diff);
                if !d.is_empty() {
                    diff_previews.push(d);
                }
            }
        }
    }
    if !failures.is_empty() {
        let mut msg = format!(
            "stury: atomic edit verification failed (no files modified):\n  {}",
            failures.join("\n  ")
        );
        if !diff_previews.is_empty() {
            msg.push('\n');
            for d in &diff_previews {
                msg.push_str(d);
            }
        }
        return Err(E::runtime(msg));
    }

    // Phase 2: stage sibling temp files and fsync ALL dirty targets before renaming ANY.
    if commit_to_disk && !dry_run {
        let mut temp_writers: Vec<(usize, AtomicFileWriter)> = Vec::new();
        for (idx, item) in staged.iter().enumerate() {
            if !item.dirty {
                continue;
            }
            let mut w = AtomicFileWriter::create(&item.target_path, true, false)?;
            w.write_all(&item.new_bytes)
                .map_err(|e| E::rt_at(&item.label, e))?;
            w.sync_all().map_err(|e| E::rt_at(&item.label, e))?;
            temp_writers.push((idx, w));
        }
        // Phase 3: commit all staged temp files via atomic rename, rolling back on partial failure.
        let mut committed: Vec<usize> = Vec::new();
        for (idx, mut w) in temp_writers {
            if let Err(err) = commit_fn(idx, &mut w) {
                let mut restored = Vec::new();
                let mut restore_failed = Vec::new();
                for cidx in committed.into_iter().rev() {
                    let prev = &staged[cidx];
                    match rollback_one_file(&prev.target_path, &prev.orig_bytes) {
                        Ok(()) => restored.push(prev.label.clone()),
                        Err(re) => restore_failed.push(format!("{} ({re})", prev.label)),
                    }
                }
                let mut msg = format!(
                    "stury: {}: atomic commit failed during rename: {err}",
                    staged[idx].label
                );
                if !restored.is_empty() {
                    msg.push_str(&format!("; rolled back: {}", restored.join(", ")));
                }
                if !restore_failed.is_empty() {
                    msg.push_str(&format!(
                        "; FAILED to roll back: {}",
                        restore_failed.join(", ")
                    ));
                }
                return Err(E::runtime(msg));
            }
            committed.push(idx);
        }
    }

    let mut results = Vec::with_capacity(staged.len());
    for item in staged {
        let diff = if include_diffs && item.dirty && (dry_run || commit_to_disk) {
            format_staged_diff(item, false)
        } else {
            String::new()
        };
        results.push(AtomicFileResult {
            label: item.label.clone(),
            changed: item.dirty,
            written: commit_to_disk && !dry_run && item.dirty,
            diff,
        });
    }
    Ok(results)
}

pub(crate) fn edit_dirty_and_summaries(
    raw: &[u8],
    out: &[u8],
    fmt: F,
) -> (bool, Option<String>, Option<String>) {
    if matches!(fmt, F::Xlsx | F::Ods) {
        let old_s = format_sheet_summary(raw);
        let new_s = format_sheet_summary(out);
        let dirty = match (&old_s, &new_s) {
            (Some(a), Some(b)) => a != b,
            _ => out != raw,
        };
        (dirty, old_s, new_s)
    } else {
        (out != raw, None, None)
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_edit_outcome(
    o: &CliOptions,
    fp: Option<&str>,
    label: &str,
    target_label: &str,
    dirty: bool,
    bytes: &[u8],
    only_if_dirty_emit: bool,
    ci: &mut Option<CiSession>,
    ci_code: &str,
    out: &mut Option<OutWriter>,
    make_diff: impl FnOnce() -> String,
) -> Result<Option<RunExit>, E> {
    if o.check {
        if dirty {
            if let Some(sess) = ci {
                sess.report.push(CiFinding::error(
                    ci_code,
                    target_label,
                    format!("would modify: {label}"),
                ));
            } else {
                let _ = writeln!(io::stderr().lock(), "would modify: {label}");
            }
        }
        return Ok(None);
    }
    if o.diff_preview {
        if dirty {
            let udiff = make_diff();
            return emit_bytes(o, fp, udiff.as_bytes(), out.as_mut().unwrap());
        }
        return Ok(None);
    }
    if !only_if_dirty_emit || dirty {
        return emit_bytes(o, fp, bytes, out.as_mut().unwrap());
    }
    Ok(None)
}

fn run_session_edit(
    raw: &[u8],
    fmt: F,
    eo: EditOptions,
    map_err: impl Fn(EditError) -> E,
    mutate: impl FnOnce(&mut EditSession) -> Result<(), E>,
) -> Result<CommitResult, E> {
    let mut s = EditSession::parse_encoded(raw, None, fmt).map_err(&map_err)?;
    s.set_edit_anchors(eo.edit_anchors);
    mutate(&mut s)?;
    s.commit(eo).map_err(map_err)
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
    let effective_in_place = o.in_place || (o.atomic && !o.diff_preview);
    if effective_in_place && (o.files.is_empty() || o.files.iter().any(|f| f == "-")) {
        return Err(E::usage(
            "stury: --in-place/--atomic requires regular file path(s) and cannot be used with stdin ('-')",
        ));
    }
    let tf = match o.to {
        Some(OutputFormat::Format(f)) => Some(f),
        Some(OutputFormat::Markdown) => Some(F::Markdown),
        Some(OutputFormat::Raw | OutputFormat::Table) => {
            return Err(E::usage(
                "stury: edit does not support '--to raw' or '--to table'",
            ));
        }
        None => None,
    };
    let use_staged = o.atomic || o.verify_schema.is_some() || o.verify_query.is_some();
    let compiled_schema = if let Some(ref sp) = o.verify_schema {
        let bytes = read_file_bounded(sp, o.max_memory)?;
        Some((
            compile_verify_schema_bytes(&bytes, sp, None, o)?,
            sp.as_str(),
        ))
    } else {
        None
    };
    let compiled_query = if let Some(ref q) = o.verify_query {
        let lang = o.verify_lang.unwrap_or(QueryLang::Jq);
        Some((compile_verify_query(q, lang, o)?, q.as_str()))
    } else {
        None
    };
    let diff_color = resolve_diff_color(o);
    let verify_cfg = EditVerifyConfig {
        schema: compiled_schema.as_ref().map(|(d, l)| (d, *l)),
        query: compiled_query.as_ref().map(|(c, q)| (c, *q, o)),
        max_depth: o.max_depth,
        max_nodes: o.max_nodes,
        max_errors: o.max_errors,
        assert_format: o.schema_format_assert,
        diff_on_fail: o.diff_preview,
        color_diff: diff_color,
    };
    let mut ci = CiSession::start_if(ci_req, o, cfg)?;
    let (mut dirty_any, mut docs) = (false, 0u64);
    let mut out = if o.check {
        None
    } else {
        Some(OutWriter::for_options(o)?)
    };
    let ci_code = "edit.modified";
    let mut staged: Vec<StagedEdit> = Vec::new();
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
            validate_dups_bytes(&raw, fmt, &nm, &read_opts_from_cli(&eff)?, eff.dups)?;
        }
        if !matches!(fmt, F::Xlsx | F::Ods) && !fmt.caps().flags.contains(C::HAS_CST) {
            return Err(E::rt_at(
                &nm,
                format!("lossless edit is not supported for format '{}'", fmt.name()),
            ));
        }
        let is_sheet = matches!(fmt, F::Xlsx | F::Ods);
        if is_sheet && !o.check && !o.diff_preview && !effective_in_place {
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
        if !use_staged && !o.check && !o.diff_preview && !effective_in_place {
            if let Some(ex) = emit_bytes(o, fp, bytes, out.as_mut().unwrap())? {
                return Ok((ex, docs, dirty_any));
            }
            continue;
        }
        let (dirty, diff_old, diff_new) = edit_dirty_and_summaries(&raw, bytes, fmt);
        if use_staged {
            dirty_any |= dirty;
            staged.push(StagedEdit {
                label: nm,
                target_path: fp.unwrap_or("").to_owned(),
                format: fmt,
                orig_bytes: raw,
                new_bytes: bytes.to_vec(),
                dirty,
                diff_old,
                diff_new,
            });
            continue;
        }
        if o.check || o.diff_preview {
            dirty_any |= dirty;
        }
        if let Some(ex) = emit_edit_outcome(
            o,
            fp,
            &nm,
            target_label,
            dirty,
            bytes,
            true,
            &mut ci,
            ci_code,
            &mut out,
            || {
                format_diff_pair(
                    &nm,
                    &raw,
                    bytes,
                    diff_old.as_deref(),
                    diff_new.as_deref(),
                    diff_color,
                )
            },
        )? {
            return Ok((ex, docs, dirty_any));
        }
    }
    if use_staged {
        let commit_now = effective_in_place && !o.check && !o.diff_preview;
        verify_and_commit_atomic(
            &staged,
            &verify_cfg,
            commit_now,
            o.check || o.diff_preview,
            false,
        )?;
        if !commit_now {
            for item in &staged {
                let fp = (!item.target_path.is_empty()).then_some(item.target_path.as_str());
                if let Some(ex) = emit_edit_outcome(
                    o,
                    fp,
                    &item.label,
                    item.label.as_str(),
                    item.dirty,
                    &item.new_bytes,
                    false,
                    &mut ci,
                    ci_code,
                    &mut out,
                    || format_staged_diff(item, diff_color),
                )? {
                    return Ok((ex, docs, dirty_any));
                }
            }
        }
    }
    if let Some(sess) = ci {
        return Ok((sess.finish(o)?, docs, dirty_any));
    }
    if !effective_in_place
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
        F::Html => match EditSession::try_fast_html_commit(raw, &bops, eo) {
            Err(EditError::NotFound | EditError::InvalidTarget) => Ok(None),
            other => other,
        },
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
    let t = script.trim_start_matches('\u{feff}').trim_start();
    !(t.is_empty()
        || t.starts_with('.')
        || t.starts_with('[')
        || t.starts_with("del(")
        || t.starts_with("add(")
        || t.starts_with("rename("))
}

pub(crate) fn is_dot_edit_script(script: &str) -> bool {
    let t = script.trim_start_matches('\u{feff}').trim_start();
    t.starts_with('.') || t.starts_with("del(") || t.starts_with("add(") || t.starts_with("rename(")
}

fn format_sheet_summary(bytes: &[u8]) -> Option<String> {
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
        strip_signatures: false,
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

fn apply_edit_ops_to_session(
    s: &mut EditSession,
    nm: &str,
    ops: &[EditOp],
    create: bool,
) -> Result<(), E> {
    for op in ops {
        match op {
            EditOp::JsonPatch(patch_ops) => {
                apply_patch_to_session(s, patch_ops, &stury::ops::diff::PatchOptions::default())
                    .map_err(|e| E::rt_at(nm, e))?;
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

#[allow(clippy::too_many_arguments)]
fn commit_edit_ops(
    raw: &[u8],
    fmt: F,
    nm: &str,
    ops: &[EditOp],
    sheet_opt: Option<&str>,
    create: bool,
    max_memory: Option<usize>,
    eo: EditOptions,
) -> Result<CommitResult, E> {
    if let [EditOp::JsonPatch(patch_ops)] = ops {
        return commit_json_patch(raw, fmt, nm, patch_ops, sheet_opt, max_memory, eo);
    }
    if matches!(fmt, F::Xlsx | F::Ods) {
        let edits = edit_ops_to_cell_edits(raw, nm, ops, sheet_opt)?;
        return patch_sheet_commit(raw, nm, &edits, max_memory);
    }
    let ee = |e: EditError| {
        if e == EditError::AliasUnshare {
            E::rt_at(nm, format!("{e} (pass --edit-anchors to unshare safely)"))
        } else {
            E::rt_at(nm, e)
        }
    };
    if !create
        && matches!(fmt, F::Json | F::Hcl | F::Html)
        && let Some(c) = try_fast_edit(fmt, raw, ops, eo).map_err(ee)?
    {
        return Ok(c);
    }
    if fmt == F::Yaml {
        let probe = EditSession::parse_encoded(raw, None, F::Yaml).map_err(ee)?;
        let doc_count = stury::formats::yaml::cst::document_nodes(probe.tree()).len();
        if doc_count > 1 {
            return commit_yaml_multi_doc_edit_ops(&probe, nm, ops, create, eo, ee);
        }
    }
    run_session_edit(raw, fmt, eo, ee, |s| {
        apply_edit_ops_to_session(s, nm, ops, create)
    })
}

fn commit_yaml_multi_doc_edit_ops(
    initial: &EditSession,
    nm: &str,
    ops: &[EditOp],
    create: bool,
    eo: EditOptions,
    ee: impl Fn(EditError) -> E,
) -> Result<CommitResult, E> {
    use stury::formats::yaml::cst::{
        join_document_slices, join_document_slices_encoded, split_document_slices,
    };

    let encoding = initial.tree().source().encoding();
    let (mut slices, mut trailing) = split_document_slices(initial.tree());
    let mut dropped = FactMask::NONE;
    let mut unshared = Vec::new();
    let resolve_doc_idx = |steps: &[Step], len: usize| -> Result<usize, E> {
        let Some(Step::Idx(raw_idx)) = steps.first() else {
            return Err(E::rt_at(
                nm,
                format!(
                    "multi-document YAML has {len} documents; address a document by index (e.g. '.[0].key = ...' or '.[1].key = ...')"
                ),
            ));
        };
        let resolved = if *raw_idx < 0 {
            len as isize + *raw_idx
        } else {
            *raw_idx
        };
        usize::try_from(resolved)
            .ok()
            .filter(|&i| i < len)
            .ok_or_else(|| {
                E::rt_at(
                    nm,
                    format!(
                        "YAML document index [{raw_idx}] out of range (stream has {len} documents)"
                    ),
                )
            })
    };

    for op in ops {
        let (doc_i, sub_op) = match op {
            EditOp::JsonPatch(patch_ops) => {
                let joined = join_document_slices(&slices, &trailing);
                let committed = apply_patch_cst(&joined, F::Yaml, patch_ops, eo)
                    .map_err(|e| E::rt_at(nm, e))?;
                let next =
                    EditSession::parse_encoded(&committed.bytes, None, F::Yaml).map_err(&ee)?;
                (slices, trailing) = split_document_slices(next.tree());
                dropped |= committed.dropped;
                unshared.extend(committed.unshared);
                continue;
            }
            EditOp::Del(steps) => {
                let doc_i = resolve_doc_idx(steps, slices.len())?;
                if steps.len() == 1 {
                    slices.remove(doc_i);
                    continue;
                }
                (doc_i, EditOp::Del(steps[1..].to_vec()))
            }
            EditOp::Set(steps, val) => (
                resolve_doc_idx(steps, slices.len())?,
                EditOp::Set(steps[1..].to_vec(), val.clone()),
            ),
            EditOp::Add(steps, val) => (
                resolve_doc_idx(steps, slices.len())?,
                EditOp::Add(steps[1..].to_vec(), val.clone()),
            ),
            EditOp::Rename(steps, new_key) => (
                resolve_doc_idx(steps, slices.len())?,
                EditOp::Rename(steps[1..].to_vec(), new_key.clone()),
            ),
        };
        let c = run_session_edit(&slices[doc_i], F::Yaml, eo, &ee, |s| {
            apply_edit_ops_to_session(s, nm, &[sub_op], create)
        })?;
        slices[doc_i] = c.bytes;
        dropped |= c.dropped;
        unshared.extend(c.unshared);
    }

    Ok(CommitResult {
        bytes: join_document_slices_encoded(&slices, &trailing, encoding),
        edits: Vec::new(),
        dropped,
        unshared,
        encoding,
    })
}

fn commit_json_patch(
    raw: &[u8],
    fmt: F,
    nm: &str,
    ops: &[DiffOp],
    sheet_opt: Option<&str>,
    max_memory: Option<usize>,
    eo: EditOptions,
) -> Result<CommitResult, E> {
    if matches!(fmt, F::Xlsx | F::Ods) {
        let edits = diff_ops_to_cell_edits(raw, nm, ops, sheet_opt)?;
        return patch_sheet_commit(raw, nm, &edits, max_memory);
    }
    if fmt == F::Yaml {
        return apply_patch_cst(raw, fmt, ops, eo).map_err(|e| E::rt_at(nm, e));
    }
    run_session_edit(
        raw,
        fmt,
        eo,
        |e| E::rt_at(nm, e),
        |s| {
            apply_patch_to_session(s, ops, &stury::ops::diff::PatchOptions::default())
                .map_err(|e| E::rt_at(nm, e))
        },
    )
}

fn commit_merge_patch(
    raw: &[u8],
    fmt: F,
    nm: &str,
    patch: &DiffValue,
    eo: EditOptions,
) -> Result<CommitResult, E> {
    run_session_edit(
        raw,
        fmt,
        eo,
        |e| E::rt_at(nm, e),
        |s| {
            let cur = {
                let (t, _, _) = s.project_tape().map_err(|e| E::rt_at(nm, e))?;
                DiffValue::from_tape(&t, 0)
            };
            let ops = merge_patch_to_diff_ops(&cur, patch);
            apply_patch_to_session(s, &ops, &stury::ops::diff::PatchOptions::default())
                .map_err(|e| E::rt_at(nm, e))
        },
    )
}

pub(crate) fn run_edit_cst_ops(o: &CliOptions, script: &str, cfg: Option<&ProjectConfig>) -> Res {
    let ops = parse_edit_script(script)?;
    let (ex, _, _) = run_cst_edit_loop(o, cfg, |nm, raw, fmt, eo| {
        commit_edit_ops(
            raw,
            fmt,
            nm,
            &ops,
            o.sheet.as_deref(),
            o.create,
            o.max_memory,
            eo,
        )
        .map(Ok)
    })?;
    Ok(ex)
}

#[cfg(not(target_family = "wasm"))]
pub(crate) fn apply_json_patch_bytes(
    raw: &[u8],
    fmt: F,
    nm: &str,
    ops: &[DiffOp],
    sheet_opt: Option<&str>,
    max_memory: Option<usize>,
    eo: EditOptions,
) -> Result<Vec<u8>, E> {
    Ok(commit_json_patch(raw, fmt, nm, ops, sheet_opt, max_memory, eo)?.bytes)
}

#[cfg(not(target_family = "wasm"))]
pub(crate) fn apply_merge_patch_bytes(
    raw: &[u8],
    fmt: F,
    nm: &str,
    patch: &DiffValue,
    eo: EditOptions,
) -> Result<Vec<u8>, E> {
    Ok(commit_merge_patch(raw, fmt, nm, patch, eo)?.bytes)
}

#[cfg(not(target_family = "wasm"))]
#[allow(clippy::too_many_arguments)]
pub(crate) fn apply_dot_or_sheet_edit_bytes(
    raw: &[u8],
    fmt: F,
    nm: &str,
    script: &str,
    sheet_opt: Option<&str>,
    create: bool,
    max_memory: Option<usize>,
    eo: EditOptions,
) -> Result<Vec<u8>, E> {
    let ops = parse_edit_script(script)?;
    Ok(commit_edit_ops(raw, fmt, nm, &ops, sheet_opt, create, max_memory, eo)?.bytes)
}

pub(crate) fn run_merge_patch(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    let path = o
        .merge_patch
        .as_deref()
        .ok_or_else(|| E::usage("stury: --merge-patch requires a JSON Merge Patch file path"))?;
    let raw_patch = read_text_file(path, o.max_memory)?;
    let tape = fjson::build(raw_patch.as_bytes(), jopts(o.max_depth, false)).map_err(|e| {
        E::compile(
            format!("stury: {path}: invalid JSON Merge Patch: {}", e.kind),
            o.redact.is_empty().then_some(raw_patch.as_str()),
            Some(e.offset as usize),
        )
    })?;
    let patch = DiffValue::from_tape(&tape, 0);
    let (ex, _, _) = run_cst_edit_loop(o, cfg, |nm, raw, fmt, eo| {
        commit_merge_patch(raw, fmt, nm, &patch, eo).map(Ok)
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
            "stury: edit requires an edit expression, JSON Patch, -f FILE, or --merge-patch"
        }));
    }
    if !o.explicit_lang
        && o.filter_file.is_none()
        && let Some(ref arg) = o.filter
    {
        let tr = arg.trim_start();
        if tr == "-" && !o.files.is_empty() {
            return Ok((read_text_file("-", o.max_memory)?, String::from("<stdin>")));
        }
        if !tr.is_empty()
            && (!tr.starts_with('.')
                || tr.starts_with("./")
                || tr.starts_with("../")
                || (cfg!(windows) && (tr.starts_with(".\\") || tr.starts_with("..\\"))))
            && !tr.starts_with('[')
            && Path::new(arg).is_file()
        {
            let content = read_text_file(arg, o.max_memory)?;
            let trimmed = content.trim_start_matches('\u{feff}').trim_start();
            if trimmed.starts_with('[') {
                return Ok((trimmed.to_owned(), arg.clone()));
            }
        }
    }
    resolve_filter(o)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::args::{ReportFormat, Subcommand};
    use crate::cli::test_util::TempDir;
    use std::fs;

    fn mk_staged(label: &str, path: String, format: F, orig: &[u8], new: &[u8]) -> StagedEdit {
        StagedEdit {
            label: label.into(),
            target_path: path,
            format,
            orig_bytes: orig.to_vec(),
            new_bytes: new.to_vec(),
            dirty: true,
            diff_old: None,
            diff_new: None,
        }
    }

    fn has_temp_files(dir: &Path) -> bool {
        fs::read_dir(dir)
            .unwrap()
            .flatten()
            .any(|e| e.file_name().to_string_lossy().contains(".stury.tmp."))
    }

    #[test]
    fn edit_and_patch_check_ci_report_and_baseline() {
        let dir = TempDir::new("edit_reports");
        dir.write("clean.json", "{\"v\": 2}\n");
        dir.write("dirty.json", "{\"v\": 1}\n");
        let (clean_s, dirty_s, root_s) = (
            dir.path_str("clean.json"),
            dir.path_str("dirty.json"),
            dir.0.to_string_lossy().into_owned(),
        );
        let both = vec![clean_s.clone(), dirty_s.clone()];

        // 1. Plain --check without --report preserves clean=0 / dirty=1 exit status.
        for (files, want) in [
            (vec![clean_s.clone()], EXIT_OK),
            (both.clone(), EXIT_FALSE_OR_DIRTY),
        ] {
            let o = CliOptions {
                subcommand: Subcommand::Edit,
                check: true,
                files,
                ..Default::default()
            };
            assert_eq!(
                run_edit_cst_ops(&o, ".v = 2", None).unwrap(),
                RunExit::Code(want)
            );
        }

        // 2 & 3. edit --check --report sarif / junit.
        for (fmt, out_rel, must_have, must_not) in [
            (
                ReportFormat::Sarif,
                "edit.sarif",
                &[
                    "\"version\": \"2.1.0\"",
                    "\"ruleId\": \"edit.modified\"",
                    "\"uri\": \"dirty.json\"",
                ][..],
                Some("clean.json"),
            ),
            (
                ReportFormat::Junit,
                "edit.xml",
                &[
                    "tests=\"2\" failures=\"1\"",
                    "name=\"clean.json\"/>",
                    "type=\"edit.modified\"",
                ],
                None,
            ),
        ] {
            let o = CliOptions {
                subcommand: Subcommand::Edit,
                check: true,
                report: Some(fmt),
                baseline_root: Some(root_s.clone()),
                output_file: Some(dir.path_str(out_rel)),
                files: both.clone(),
                ..Default::default()
            };
            assert_eq!(
                run_edit_cst_ops(&o, ".v = 2", None).unwrap(),
                RunExit::Code(EXIT_FALSE_OR_DIRTY)
            );
            let body = fs::read_to_string(dir.join(out_rel)).unwrap();
            for s in must_have {
                assert!(body.contains(s), "{body}");
            }
            if let Some(ban) = must_not {
                assert!(!body.contains(ban), "{body}");
            }
        }

        // 4. edit with RFC 6902 JSON Patch --check --report github emits ::error with edit.modified.
        let o_patch = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            report: Some(ReportFormat::Github),
            baseline_root: Some(root_s.clone()),
            output_file: Some(dir.path_str("patch.github")),
            files: vec![dirty_s],
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(
                &o_patch,
                r#"[{"op":"replace","path":"/v","value":2}]"#,
                None
            )
            .unwrap(),
            RunExit::Code(EXIT_FALSE_OR_DIRTY)
        );
        let gh = fs::read_to_string(dir.join("patch.github")).unwrap();
        assert!(
            gh.starts_with("::error file=dirty.json,title=edit.modified::would modify:"),
            "{gh}"
        );

        // 5. Baseline create -> suppress returns EXIT_OK.
        let bl = dir.path_str("baseline.json");
        let o_upd = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            update_baseline: Some(bl.clone()),
            baseline_root: Some(root_s.clone()),
            files: both.clone(),
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_upd, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_OK)
        );
        let o_bl = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            baseline: Some(bl),
            baseline_root: Some(root_s),
            report: Some(ReportFormat::Json),
            output_file: Some(dir.path_str("bl_out.json")),
            files: both,
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_bl, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_OK)
        );

        // 6. Empty walked directory with --check --report json emits clean empty report.
        let o_empty = CliOptions {
            subcommand: Subcommand::Edit,
            check: true,
            walked: true,
            report: Some(ReportFormat::Json),
            output_file: Some(dir.path_str("empty.json")),
            ..Default::default()
        };
        assert_eq!(
            run_edit_cst_ops(&o_empty, ".v = 2", None).unwrap(),
            RunExit::Code(EXIT_OK)
        );
        let empty_rep = fs::read_to_string(dir.join("empty.json")).unwrap();
        assert!(empty_rep.contains("\"errors\": 0"), "{empty_rep}");
    }

    #[test]
    fn atomic_edit_verify_schema_rollback_and_commit() {
        let dir = TempDir::new("atomic_schema");
        let orig1 = "{\"name\":\"alpha\",\"port\":8080}\n";
        let orig2 = "{\"name\":\"beta\",\"port\":9000}\n";
        let f1 = dir.write("a.json", orig1);
        let f2 = dir.write("b.json", orig2);
        dir.write(
            "schema.json",
            r#"{"type":"object","required":["name","port"],"properties":{"name":{"type":"string"},"port":{"type":"integer","minimum":1024}}}"#,
        );
        let files = vec![dir.path_str("a.json"), dir.path_str("b.json")];
        let schema_s = dir.path_str("schema.json");

        // Fail case: port = 80 fails schema minimum (1024) -> rollback, ZERO files modified.
        let err = run_edit_cst_ops(
            &CliOptions {
                subcommand: Subcommand::Edit,
                atomic: true,
                verify_schema: Some(schema_s.clone()),
                files: files.clone(),
                ..Default::default()
            },
            ".port = 80",
            None,
        )
        .unwrap_err();
        assert!(
            err.message.contains("verification failed") && err.message.contains("a.json"),
            "{}",
            err.message
        );
        assert_eq!(
            (
                fs::read_to_string(&f1).unwrap().as_str(),
                fs::read_to_string(&f2).unwrap().as_str()
            ),
            (orig1, orig2)
        );
        assert!(!has_temp_files(&dir));

        // Asymmetric query failure: only b.json fails -> both untouched.
        let (asym1, asym2) = (
            "{\"name\":\"alpha\",\"port\":8080,\"ok\":true}\n",
            "{\"name\":\"beta\",\"port\":9000,\"ok\":false}\n",
        );
        fs::write(&f1, asym1).unwrap();
        fs::write(&f2, asym2).unwrap();
        let err_q = run_edit_cst_ops(
            &CliOptions {
                subcommand: Subcommand::Edit,
                atomic: true,
                verify_query: Some(".ok and .port >= 1024".into()),
                files: files.clone(),
                ..Default::default()
            },
            ".port = 4000",
            None,
        )
        .unwrap_err();
        assert!(
            err_q.message.contains("b.json") && !err_q.message.contains("a.json:"),
            "{}",
            err_q.message
        );
        assert_eq!(
            (
                fs::read_to_string(&f1).unwrap().as_str(),
                fs::read_to_string(&f2).unwrap().as_str()
            ),
            (asym1, asym2)
        );
        assert!(!has_temp_files(&dir));

        // Happy path: both pass schema and query verification -> both committed cleanly.
        fs::write(&f2, "{\"name\":\"beta\",\"port\":9000,\"ok\":true}\n").unwrap();
        let ok = run_edit_cst_ops(
            &CliOptions {
                subcommand: Subcommand::Edit,
                atomic: true,
                verify_schema: Some(schema_s),
                verify_query: Some(".ok and .port >= 1024".into()),
                files,
                ..Default::default()
            },
            ".port = 4000",
            None,
        )
        .unwrap();
        assert_eq!(ok, RunExit::Code(EXIT_OK));
        assert!(fs::read_to_string(&f1).unwrap().contains("4000"));
        assert!(fs::read_to_string(&f2).unwrap().contains("4000"));
        assert!(!has_temp_files(&dir));
    }

    #[test]
    fn atomic_edit_rejects_duplicate_targets_and_verifies_multidoc_and_depth() {
        let dir = TempDir::new("atomic_guards");
        let f1 = dir.write("dup.json", "{\"port\":8080}\n");

        // Duplicate canonical path rejected before touching file.
        let dup_err = run_edit_cst_ops(
            &CliOptions {
                subcommand: Subcommand::Edit,
                atomic: true,
                files: vec![dir.path_str("dup.json"), dir.path_str("./dup.json")],
                ..Default::default()
            },
            ".port = 9000",
            None,
        )
        .unwrap_err();
        assert!(
            dup_err.message.contains("duplicate target path"),
            "{}",
            dup_err.message
        );
        assert_eq!(fs::read_to_string(&f1).unwrap(), "{\"port\":8080}\n");

        // Multi-doc YAML schema verification catches invalid doc #2.
        let yaml_bytes = b"name: ok\nport: 8080\n---\nname: bad\nport: 80\n";
        let yaml_path = dir.write("multi.yaml", yaml_bytes);
        let schema_bytes = br#"{"type":"object","required":["name","port"],"properties":{"port":{"type":"integer","minimum":1024}}}"#;
        let doc = compile_verify_schema_bytes(
            schema_bytes,
            "item.schema.json",
            None,
            &CliOptions::default(),
        )
        .unwrap();
        let multi_staged = mk_staged(
            "multi.yaml",
            yaml_path.to_string_lossy().into_owned(),
            F::Yaml,
            yaml_bytes,
            yaml_bytes,
        );
        let vcfg = EditVerifyConfig {
            schema: Some((&doc, "item.schema.json")),
            ..Default::default()
        };
        let multi_err = verify_staged_edit(&multi_staged, &vcfg).unwrap_err();
        assert!(multi_err.contains("doc #2"), "{multi_err}");

        // `--max-depth` applies to `--verify-schema` even when `--verify-query` is unset.
        let deep = br#"{"a":{"b":{"c":{"d":1}}}}"#;
        let deep_staged = mk_staged("deep.json", String::new(), F::Json, deep, deep);
        let deep_cfg = EditVerifyConfig {
            schema: Some((&doc, "item.schema.json")),
            max_depth: Some(2),
            max_errors: Some(1),
            ..Default::default()
        };
        assert!(
            verify_staged_edit(&deep_staged, &deep_cfg)
                .unwrap_err()
                .contains("schema verification failed")
        );

        // XML DTD verification strips `<!DOCTYPE ...>` consistently with `schema.rs` / `serve.rs` / `lsp.rs`.
        let dtd = br#"<!ELEMENT note (to,body)><!ELEMENT to (#PCDATA)><!ELEMENT body (#PCDATA)>"#;
        let dtd_doc =
            compile_verify_schema_bytes(dtd, "note.dtd", Some("dtd"), &CliOptions::default())
                .unwrap();
        let xml = br#"<!DOCTYPE note [<!ELEMENT note (to,body)>]><note><to>Ada</to><body>Hi</body></note>"#;
        let xml_staged = mk_staged("note.xml", String::new(), F::Xml, xml, xml);
        let xml_cfg = EditVerifyConfig {
            schema: Some((&dtd_doc, "note.dtd")),
            ..Default::default()
        };
        assert!(verify_staged_edit(&xml_staged, &xml_cfg).is_ok());

        // Partial rename failure rolls back already-committed target.
        let a = dir.write("r1.json", "{\"v\":1}\n");
        let staged_rb = vec![
            mk_staged(
                "r1.json",
                dir.path_str("r1.json"),
                F::Json,
                b"{\"v\":1}\n",
                b"{\"v\":2}\n",
            ),
            mk_staged(
                "r2.json",
                dir.path_str("no_such_dir/r2.json"),
                F::Json,
                b"{\"v\":1}\n",
                b"{\"v\":2}\n",
            ),
        ];
        let rb_err =
            verify_and_commit_atomic(&staged_rb, &EditVerifyConfig::default(), true, false, false)
                .unwrap_err();
        assert!(!rb_err.message.is_empty());
        assert_eq!(fs::read_to_string(&a).unwrap(), "{\"v\":1}\n");
        assert!(!has_temp_files(&dir));

        // Phase 3 partial rename failure: file 0 committed, file 1 fails -> file 0 rolled back.
        let rb_dir = TempDir::new("phase3_rb");
        let p1 = rb_dir.write("p1.json", "{\"v\":1}\n");
        let p2 = rb_dir.write("p2.json", "{\"v\":1}\n");
        let staged_p3 = vec![
            mk_staged(
                "p1.json",
                rb_dir.path_str("p1.json"),
                F::Json,
                b"{\"v\":1}\n",
                b"{\"v\":2}\n",
            ),
            mk_staged(
                "p2.json",
                rb_dir.path_str("p2.json"),
                F::Json,
                b"{\"v\":1}\n",
                b"{\"v\":2}\n",
            ),
        ];
        let mut saw_p1_written = false;
        let p3_err = commit_staged_with(
            &staged_p3,
            &EditVerifyConfig::default(),
            true,
            false,
            false,
            |idx, w| {
                if idx == 0 {
                    w.commit()?;
                    saw_p1_written = fs::read_to_string(&p1).unwrap().contains('2');
                    Ok(())
                } else {
                    Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "injected rename failure",
                    ))
                }
            },
        )
        .unwrap_err();
        assert!(
            saw_p1_written,
            "file 0 should have been committed before fault"
        );
        assert!(
            p3_err.message.contains("rolled back: p1.json"),
            "{}",
            p3_err.message
        );
        assert_eq!(fs::read_to_string(&p1).unwrap(), "{\"v\":1}\n");
        assert_eq!(fs::read_to_string(&p2).unwrap(), "{\"v\":1}\n");
        assert!(!has_temp_files(&rb_dir));

        // Phase 3 rollback failure reporting when p1 is replaced with a dir before rollback.
        let p3_rb_fail = commit_staged_with(
            &staged_p3,
            &EditVerifyConfig::default(),
            true,
            false,
            false,
            |idx, w| {
                if idx == 0 {
                    w.commit()?;
                    let _ = fs::remove_file(&p1);
                    fs::create_dir(&p1)?;
                    Ok(())
                } else {
                    Err(io::Error::other("injected failure"))
                }
            },
        )
        .unwrap_err();
        assert!(
            p3_rb_fail.message.contains("FAILED to roll back: p1.json"),
            "{}",
            p3_rb_fail.message
        );
    }
}
