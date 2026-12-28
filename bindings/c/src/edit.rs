//! Lossless byte-preserving CST edit session (`stury_edit_*`).

use std::ffi::c_char;
use std::sync::atomic::AtomicBool;

use stury::engine::vm::JqRunConfig;
use stury::model::cst::{CstTree, NodeId, SyntaxKind};
use stury::ops::diff::{apply_patch_to_session, diff_scalars};
use stury::ops::query::{QueryEngine, SqRunOptions};
use stury::{
    CapFlags, DiffOptions, EditOptions, EditSession, EditStep, EditTarget, InsertSpec, Position,
    ValueSpec,
};

use crate::bytes::{SturyBytes, check_out_ptr, opt_str, req_bytes, req_str, write_out};
use crate::error::{FfiError, STURY_ERR_EDIT, STURY_ERR_SYNTAX, SturyErr};
use crate::ops::{resolve_format, write_options_from_flags};
use crate::{STURY_FORMAT_UNKNOWN, ffi_free_fn, ffi_guard, format_from_c, impl_poisonable};

/// Commit flags for [`stury_edit_commit`].
pub const STURY_EDIT_REFLOW: u32 = 1 << 0;
pub const STURY_EDIT_ANCHORS: u32 = 1 << 1;
pub const STURY_EDIT_VERIFY: u32 = 1 << 2;

/// Opaque lossless CST edit session handle (`stury_edit_t`).
pub struct SturyEdit {
    session: EditSession,
    poisoned: AtomicBool,
}

impl_poisonable!(SturyEdit);

/// Owned RFC 6901 JSON Pointer path segments converted to `EditStep` slices.
pub enum OwnedStep {
    Key(String),
    Index(usize),
}

pub fn parse_json_pointer(ptr_str: &str) -> Result<Vec<OwnedStep>, FfiError> {
    if !ptr_str.is_empty() && !ptr_str.starts_with('/') {
        return Err(FfiError::invalid_arg(format!(
            "JSON Pointer must be empty or start with `/`, got `{ptr_str}`"
        )));
    }
    let segs = stury::model::pointer::parse_segments(ptr_str).ok_or_else(|| {
        FfiError::invalid_arg(format!(
            "invalid RFC 6901 escape in JSON Pointer `{ptr_str}`"
        ))
    })?;
    Ok(segs
        .into_iter()
        .map(|s| match stury::model::pointer::parse_array_index(&s) {
            Some(idx) => OwnedStep::Index(idx),
            None => OwnedStep::Key(s),
        })
        .collect())
}

pub fn as_edit_steps(owned: &[OwnedStep]) -> Vec<EditStep<'_>> {
    owned
        .iter()
        .map(|s| match s {
            OwnedStep::Key(k) => EditStep::Key(k.as_str()),
            OwnedStep::Index(i) => EditStep::Index(*i),
        })
        .collect()
}

fn as_key_only_steps<'a>(owned: &'a [OwnedStep], key_bufs: &'a [String]) -> Vec<EditStep<'a>> {
    owned
        .iter()
        .zip(key_bufs.iter())
        .map(|(s, kb)| match s {
            OwnedStep::Key(k) => EditStep::Key(k.as_str()),
            OwnedStep::Index(_) => EditStep::Key(kb.as_str()),
        })
        .collect()
}

/// Parses a single RFC 8259 JSON value byte slice into a [`ValueSpec`].
fn parse_json_value_spec(json_bytes: &[u8]) -> Result<ValueSpec, FfiError> {
    let tape = stury::formats::json::build(json_bytes)
        .map_err(|e| FfiError::new(STURY_ERR_SYNTAX, format!("invalid JSON value: {e}")))?;
    Ok(ValueSpec::from_scalar(&tape.to_scalar(0)))
}

/// Runs an edit operation along already-parsed RFC 6901 JSON Pointer steps, retrying with numeric
/// segments treated as string object keys (e.g. `{"0": {}}` via `"/0"`) if the index-typed path fails.
pub fn with_owned_pointer_retry<T>(
    owned: &[OwnedStep],
    mut op: impl FnMut(&[EditStep<'_>]) -> Result<T, stury::EditError>,
) -> Result<T, FfiError> {
    let steps = as_edit_steps(owned);
    match op(&steps) {
        Ok(v) => Ok(v),
        Err(err) if owned.iter().any(|s| matches!(s, OwnedStep::Index(_))) => {
            let key_bufs: Vec<String> = owned
                .iter()
                .map(|s| match s {
                    OwnedStep::Index(i) => i.to_string(),
                    OwnedStep::Key(_) => String::new(),
                })
                .collect();
            let ksteps = as_key_only_steps(owned, &key_bufs);
            op(&ksteps).map_err(|_| FfiError::from(err))
        }
        Err(err) => Err(FfiError::from(err)),
    }
}

/// Runs an edit operation along an RFC 6901 JSON Pointer, retrying with numeric segments treated
/// as string object keys (e.g. `{"0": {}}` via `"/0"`) if the index-typed path fails.
pub fn with_pointer_retry<T>(
    ptr_str: &str,
    op: impl FnMut(&[EditStep<'_>]) -> Result<T, stury::EditError>,
) -> Result<T, FfiError> {
    let owned = parse_json_pointer(ptr_str)?;
    with_owned_pointer_retry(&owned, op)
}

/// Opens a lossless byte-preserving CST edit session over `data[..len]` in `fmt`.
///
/// # Safety
/// `data` must point to `len` readable bytes; `out_edit` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_edit_open(
    data: *const u8,
    len: usize,
    fmt: u32,
    out_edit: *mut *mut SturyEdit,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_edit, "out_edit")?;
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let format = resolve_format(bytes, fmt)?;
        let session = stury::edit(bytes, format)?;
        let handle = Box::new(SturyEdit {
            session,
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_edit` was validated non-NULL above.
        unsafe { write_out(out_edit, Box::into_raw(handle), "out_edit") }
    })
}

/// Replaces the value at RFC 6901 JSON Pointer `pointer` with the parsed JSON value `json_val`.
///
/// # Safety
/// `edit`, `pointer`, and `json_val` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_edit_set(
    edit: *mut SturyEdit,
    pointer: *const c_char,
    pointer_len: usize,
    json_val: *const u8,
    json_val_len: usize,
) -> SturyErr {
    ffi_guard!(mut edit, |e| {
        // SAFETY: Caller guarantees `pointer` and `json_val` are readable for their lengths.
        let ptr_str = unsafe { req_str(pointer, pointer_len, "pointer")? };
        // SAFETY: Same as above.
        let val_bytes = unsafe { req_bytes(json_val, json_val_len, "json_val")? };
        let spec = parse_json_value_spec(val_bytes)?;
        with_pointer_retry(ptr_str, |steps| {
            e.session.set(EditTarget::Path(steps), spec.clone())
        })
    })
}

/// Deletes the member or array element at RFC 6901 JSON Pointer `pointer`.
///
/// # Safety
/// `edit` and `pointer` must be valid pointers for their declared lengths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_edit_delete(
    edit: *mut SturyEdit,
    pointer: *const c_char,
    pointer_len: usize,
) -> SturyErr {
    ffi_guard!(mut edit, |e| {
        // SAFETY: Caller guarantees `pointer` is readable for `pointer_len` bytes.
        let ptr_str = unsafe { req_str(pointer, pointer_len, "pointer")? };
        with_pointer_retry(ptr_str, |steps| e.session.delete(EditTarget::Path(steps)))
    })
}

/// Inserts a new object member (`key_opt != NULL`) or array element (`key_opt == NULL`) into the
/// container at RFC 6901 JSON Pointer `container_pointer`.
///
/// `index < 0` appends at the end (`Position::Last`); `index >= 0` inserts at `Position::At(index)`.
///
/// # Safety
/// `edit`, `container_pointer`, optional `key_opt`, and `json_val` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_edit_insert(
    edit: *mut SturyEdit,
    container_pointer: *const c_char,
    container_pointer_len: usize,
    key_opt: *const c_char,
    key_len: usize,
    index: i64,
    json_val: *const u8,
    json_val_len: usize,
) -> SturyErr {
    ffi_guard!(mut edit, |e| {
        // SAFETY: Caller guarantees pointers are valid for their declared lengths.
        let ptr_str = unsafe {
            req_str(
                container_pointer,
                container_pointer_len,
                "container_pointer",
            )?
        };
        // SAFETY: Same as above.
        let key = unsafe { opt_str(key_opt, key_len, "key_opt")? };
        // SAFETY: Same as above.
        let val_bytes = unsafe { req_bytes(json_val, json_val_len, "json_val")? };

        let value = parse_json_value_spec(val_bytes)?;
        let pos = if index < 0 {
            Position::Last
        } else if index == 0 {
            Position::First
        } else {
            Position::At(index as usize)
        };
        with_pointer_retry(ptr_str, |steps| {
            let spec = match key {
                Some(k) => InsertSpec::Member {
                    key: k.to_owned(),
                    value: value.clone(),
                },
                None => InsertSpec::Item(value.clone()),
            };
            e.session.insert(EditTarget::Path(steps), pos, spec)
        })
        .map(|_| ())
    })
}

/// Commits all staged lossless edits and writes the rendered UTF-8 bytes into `*out`.
///
/// Pass `target_fmt == STURY_FORMAT_UNKNOWN` to preserve the base document's original format.
///
/// # Safety
/// `edit` and `out` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_edit_commit(
    edit: *mut SturyEdit,
    target_fmt: u32,
    flags: u32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!(mut edit, |e| {
        check_out_ptr(out, "out")?;
        let target_format = if target_fmt == STURY_FORMAT_UNKNOWN {
            None
        } else {
            Some(format_from_c(target_fmt).ok_or_else(|| {
                FfiError::invalid_arg(format!("unknown target format id {target_fmt}"))
            })?)
        };
        let opts = EditOptions {
            reflow: (flags & STURY_EDIT_REFLOW) != 0,
            edit_anchors: (flags & STURY_EDIT_ANCHORS) != 0,
            verify: (flags & STURY_EDIT_VERIFY) != 0,
            target_format,
            ..EditOptions::default()
        };
        let committed = e.session.commit(opts)?;
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(committed.bytes), "out") }
    })
}

ffi_free_fn!(
    /// Frees a `stury_edit_t` handle. NULL-safe.
    /// # Safety
    /// `ptr` must be NULL or returned by `stury_edit_open`, freed at most once.
    stury_edit_free,
    SturyEdit
);

macro_rules! edit_expr_fns {
    ($($f:ident => |$e:ident, $s:ident| $b:expr;)*) => {$(
        /// # Safety
        /// `edit` and `expr[..expr_len]` must be valid pointers.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(edit: *mut SturyEdit, expr: *const c_char, expr_len: usize) -> SturyErr {
            ffi_guard!(mut edit, |$e| {
                // SAFETY: Caller guarantees `expr[..expr_len]` is readable.
                let $s = unsafe { req_str(expr, expr_len, "expr")? };
                $b
            })
        }
    )*};
}
edit_expr_fns! {
    stury_edit_apply_jq => |e, expr_str| {
        let old_val = { let (tape, _, _) = e.session.project_tape()?; tape.to_scalar(0) };
        let eng = QueryEngine::new();
        let c = eng.compile_jq(expr_str).map_err(|er| FfiError::syntax(er.to_string()))?;
        let res = eng.eval_jq_scalar(&c, &old_val, JqRunConfig::default());
        if let Some(err) = res.error { return Err(FfiError::query(err.to_string())); }
        if res.values.len() != 1 {
            return Err(FfiError::new(STURY_ERR_EDIT, format!("jq edit must emit 1 value, got {}", res.values.len())));
        }
        let ops = diff_scalars(&old_val, &res.values[0], &DiffOptions::default()).map_err(|er| FfiError::new(STURY_ERR_EDIT, er.to_string()))?;
        apply_patch_to_session(&mut e.session, &ops).map_err(|er| FfiError::new(STURY_ERR_EDIT, er.to_string()))
    };
    stury_edit_apply_sq => |e, expr_str| {
        let fmt = e.session.format();
        let cur = e.session.commit(EditOptions::default())?;
        let up = QueryEngine::new()
            .update_doc_sq(expr_str, &cur.bytes, fmt, EditOptions::default(), &SqRunOptions::default())
            .map_err(|er| FfiError::query(er.to_string()))?;
        e.session = stury::edit(&up.bytes, fmt)?;
        Ok(())
    };
}

fn node_byte_span(tree: &CstTree, nid: NodeId) -> Option<(usize, usize)> {
    let (f, l) = (
        tree.first_token(nid).and_then(|t| tree.token(t))?,
        tree.last_token(nid).and_then(|t| tree.token(t))?,
    );
    if f.span.is_synth() || l.span.is_synth() {
        return None;
    }
    let (lo, hi) = (
        f.span.offset() as usize,
        (l.span.offset() as usize).saturating_add(l.span.len() as usize),
    );
    (lo <= hi && hi <= tree.source().len()).then_some((lo, hi))
}

fn splice_indented(src: &[u8], lo: usize, hi: usize, formatted: &[u8]) -> Vec<u8> {
    let body = formatted.strip_suffix(b"\n").unwrap_or(formatted);
    let ls = src[..lo]
        .iter()
        .rposition(|&b| b == b'\n')
        .map_or(0, |p| p + 1);
    let indent = &src[ls..ls
        + src[ls..lo]
            .iter()
            .take_while(|&&b| b == b' ' || b == b'\t')
            .count()];
    let mut out = Vec::with_capacity(src.len() + body.len());
    out.extend_from_slice(&src[..lo]);
    for (i, line) in body.split(|&b| b == b'\n').enumerate() {
        if i > 0 {
            out.push(b'\n');
            if !line.is_empty() {
                out.extend_from_slice(indent);
            }
        }
        out.extend_from_slice(line);
    }
    out.extend_from_slice(&src[hi..]);
    out
}

/// # Safety
/// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_fmt_range(
    data: *const u8,
    len: usize,
    fmt: u32,
    start_byte: usize,
    end_byte: usize,
    flags: u32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        if start_byte > end_byte || end_byte > bytes.len() {
            return Err(FfiError::invalid_arg("byte range out of bounds"));
        }
        let (format, opts) = (resolve_format(bytes, fmt)?, write_options_from_flags(flags));
        let mut res = None;
        if !(start_byte == 0 && end_byte == bytes.len())
            && format.caps().flags.contains(CapFlags::HAS_CST)
        {
            let session = stury::edit(bytes, format)?;
            let (tree, src) = (session.tree(), session.tree().source().as_bytes());
            let (mut best, mut stack) = (None::<(NodeId, usize, usize)>, vec![tree.root()]);
            while let Some(nid) = stack.pop() {
                if let Some((lo, hi)) = node_byte_span(tree, nid)
                    && lo <= start_byte
                    && end_byte <= hi
                {
                    if tree.node(nid).map(|n| n.syntax_kind()) != Some(SyntaxKind::ROOT)
                        && best.is_none_or(|(_, blo, bhi)| hi - lo <= bhi - blo)
                    {
                        best = Some((nid, lo, hi));
                    }
                    stack.extend(tree.children_of(nid).iter().filter_map(|c| c.as_node()));
                }
            }
            res = best.and_then(|(nid, lo, hi)| {
                let (slo, shi) = match tree.node(nid).map(|n| n.syntax_kind()) {
                    Some(SyntaxKind::MEMBER | SyntaxKind::ENTRY) => tree
                        .children_of(nid)
                        .iter()
                        .rev()
                        .find_map(|c| c.as_node().and_then(|id| node_byte_span(tree, id)))
                        .unwrap_or((lo, hi)),
                    _ => (lo, hi),
                };
                stury::format(&src[slo..shi], format, &opts)
                    .ok()
                    .map(|f| splice_indented(src, slo, shi, &f))
            });
        }
        let result = match res {
            Some(v) => v,
            None => stury::format(bytes, format, &opts)?,
        };
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(result), "out") }
    })
}

fn parse_sheet_edits_json(raw: &[u8]) -> Result<Vec<stury::CellEdit>, FfiError> {
    use stury::model::{NodeKind, node_flags};
    use stury::{CellCoord, CellEdit, CellValue, SheetTarget};

    let tape = stury::formats::json::build(raw)
        .map_err(|e| FfiError::invalid_arg(format!("invalid edits JSON: {e}")))?;
    let nodes = tape.nodes();
    if nodes.first().and_then(|n| n.kind()) != Some(NodeKind::Array) {
        return Err(FfiError::invalid_arg("edits JSON must be an array"));
    }
    let mut sc = Vec::new();
    let get_str = |tape: &stury::model::TreeTape<'_>,
                   idx: usize,
                   buf: &mut Vec<u8>|
     -> Result<Option<String>, FfiError> {
        let Some(&n) = tape.nodes().get(idx) else {
            return Ok(None);
        };
        if n.kind() != Some(NodeKind::String) {
            return Ok(None);
        }
        if (n.flags() & node_flags::NEEDS_DECODE) == 0 {
            let Some(b) = tape.raw_bytes(n) else {
                return Ok(None);
            };
            core::str::from_utf8(b)
                .map(|s| Some(String::from(s)))
                .map_err(|_| FfiError::invalid_arg("invalid UTF-8 in edits JSON"))
        } else {
            buf.clear();
            match tape.decode_string(n, buf) {
                Some(Ok(())) => {}
                Some(Err(e)) => {
                    return Err(FfiError::invalid_arg(format!(
                        "invalid escape in edits JSON: {e:?}"
                    )));
                }
                None => {
                    return Err(FfiError::invalid_arg("invalid string node in edits JSON"));
                }
            }
            core::str::from_utf8(buf)
                .map(|s| Some(String::from(s)))
                .map_err(|_| FfiError::invalid_arg("invalid UTF-8 in edits JSON"))
        }
    };
    let get_num_str = |tape: &stury::model::TreeTape<'_>, idx: usize| -> Option<String> {
        let n = *tape.nodes().get(idx)?;
        (n.kind() == Some(NodeKind::Number))
            .then(|| {
                tape.raw_bytes(n)
                    .and_then(|b| core::str::from_utf8(b).ok())
                    .map(String::from)
            })
            .flatten()
    };

    let mut edits = Vec::new();
    let end = (nodes[0].n() as usize).min(nodes.len());
    let mut cur = 1usize;
    while cur < end {
        let obj = nodes[cur];
        if obj.kind() != Some(NodeKind::Object) {
            return Err(FfiError::invalid_arg("each sheet edit must be an object"));
        }
        let oend = cur.saturating_add(obj.n() as usize).min(end);
        let mut sheet: Option<SheetTarget> = None;
        let mut cell: Option<String> = None;
        let mut row: Option<u32> = None;
        let mut col: Option<u32> = None;
        let mut value: Option<CellValue> = None;
        let mut formula: Option<String> = None;
        let mut clear = false;
        let mut ki = cur + 1;
        while ki < oend {
            let vi = tape.next_sibling(ki);
            if vi >= oend {
                break;
            }
            let key = get_str(&tape, ki, &mut sc)?.unwrap_or_default();
            let vn = nodes[vi];
            match key.as_str() {
                "sheet" => {
                    if let Some(s) = get_str(&tape, vi, &mut sc)? {
                        sheet = Some(SheetTarget::Name(s));
                    } else if let Some(ns) = get_num_str(&tape, vi)
                        && let Ok(i) = ns.parse::<usize>()
                    {
                        sheet = Some(SheetTarget::Index(i));
                    } else {
                        return Err(FfiError::invalid_arg("invalid 'sheet' field"));
                    }
                }
                "cell" => {
                    cell = Some(
                        get_str(&tape, vi, &mut sc)?
                            .ok_or_else(|| FfiError::invalid_arg("'cell' must be a string"))?,
                    );
                }
                "row" => {
                    row = get_num_str(&tape, vi).and_then(|s| s.parse::<u32>().ok());
                    if row.is_none() {
                        return Err(FfiError::invalid_arg("invalid 'row' field"));
                    }
                }
                "col" => {
                    col = get_num_str(&tape, vi).and_then(|s| s.parse::<u32>().ok());
                    if col.is_none() {
                        return Err(FfiError::invalid_arg("invalid 'col' field"));
                    }
                }
                "formula" => {
                    formula = Some(
                        get_str(&tape, vi, &mut sc)?
                            .ok_or_else(|| FfiError::invalid_arg("'formula' must be a string"))?,
                    );
                }
                "clear" => match vn.kind() {
                    Some(NodeKind::True) => clear = true,
                    Some(NodeKind::False) => clear = false,
                    _ => return Err(FfiError::invalid_arg("'clear' must be a boolean")),
                },
                "value" => {
                    value = Some(match vn.kind() {
                        Some(NodeKind::Null) => CellValue::Empty,
                        Some(NodeKind::True) => CellValue::Bool(true),
                        Some(NodeKind::False) => CellValue::Bool(false),
                        Some(NodeKind::String) => {
                            CellValue::Str(get_str(&tape, vi, &mut sc)?.unwrap_or_default())
                        }
                        Some(NodeKind::Number) => {
                            let ns = get_num_str(&tape, vi).unwrap_or_default();
                            if (vn.flags() & node_flags::HAS_FRAC_OR_EXP) == 0 {
                                let i = ns.parse::<i64>().map_err(|_| {
                                    FfiError::invalid_arg("integer cell value out of i64 range")
                                })?;
                                CellValue::Int(i)
                            } else if let Ok(f) = ns.parse::<f64>()
                                && f.is_finite()
                            {
                                CellValue::Float(f)
                            } else {
                                return Err(FfiError::invalid_arg("invalid numeric cell value"));
                            }
                        }
                        _ => {
                            return Err(FfiError::invalid_arg(
                                "sheet cell value must be scalar (null/bool/number/string)",
                            ));
                        }
                    });
                }
                _ => {}
            }
            ki = tape.next_sibling(vi);
        }
        let target = sheet.unwrap_or(SheetTarget::Index(0));
        let coord = match (cell, row, col) {
            (Some(a1), None, None) => stury::parse_a1(&a1)
                .ok_or_else(|| FfiError::invalid_arg(format!("invalid A1 cell ref '{a1}'")))?,
            (None, Some(r), Some(c)) => CellCoord { row: r, col: c },
            (Some(_), _, _) => {
                return Err(FfiError::invalid_arg(
                    "sheet edit cannot specify both 'cell' and 'row'/'col'",
                ));
            }
            _ => {
                return Err(FfiError::invalid_arg(
                    "sheet edit requires 'cell' or both 'row' and 'col'",
                ));
            }
        };
        let action_count =
            usize::from(clear) + usize::from(formula.is_some()) + usize::from(value.is_some());
        if action_count != 1 {
            return Err(FfiError::invalid_arg(
                "sheet edit requires exactly one of 'value', 'formula', or 'clear': true",
            ));
        }
        if clear {
            edits.push(CellEdit::ClearCell {
                sheet: target,
                coord,
            });
        } else if let Some(f) = formula {
            edits.push(CellEdit::SetFormula {
                sheet: target,
                coord,
                formula: f,
            });
        } else if let Some(v) = value {
            edits.push(CellEdit::SetValue {
                sheet: target,
                coord,
                value: v,
            });
        }
        cur = tape.next_sibling(cur);
    }
    Ok(edits)
}

/// # Safety
/// `workbook[..workbook_len]` and `edits_json[..edits_json_len]` must be readable;
/// `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_sheet_patch_json(
    workbook: *const u8,
    workbook_len: usize,
    edits_json: *const u8,
    edits_json_len: usize,
    recalculate: u32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `workbook[..workbook_len]` is readable.
        let wb = unsafe { req_bytes(workbook, workbook_len, "workbook")? };
        // SAFETY: Caller guarantees `edits_json[..edits_json_len]` is readable.
        let ej = unsafe { req_bytes(edits_json, edits_json_len, "edits_json")? };
        let edits = parse_sheet_edits_json(ej)?;
        let opts = stury::SheetPatchOptions {
            recalculate: recalculate != 0,
            ..Default::default()
        };
        let patched = stury::patch_workbook(wb, &edits, &opts)
            .map_err(|e| FfiError::new(crate::error::STURY_ERR_SYNTAX, e.to_string()))?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(patched), "out") }
    })
}
