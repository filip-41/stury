//! Lossless byte-preserving CST edit session (`stury_edit_*`).

use std::ffi::c_char;
use std::sync::atomic::AtomicBool;

use stury::engine::vm::JqRunConfig;
use stury::ops::diff::{DiffValue, PatchOptions, apply_patch_to_session, diff_values};
use stury::ops::query::{QueryEngine, SqRunOptions};
use stury::{
    DiffOptions, EditOptions, EditSession, EditStep, EditTarget, InsertSpec, Position, ValueSpec,
};

use crate::bytes::{SturyBytes, check_out_ptr, opt_str, req_bytes, req_str, write_out};
use crate::error::{FfiError, STURY_ERR_EDIT, SturyErr};
use crate::ops::{
    STURY_LANG_JQ, STURY_LANG_SQ, SturyLang, resolve_format, write_options_from_flags,
};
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

/// Parses a single RFC 8259 JSON value byte slice into a [`ValueSpec`].
fn parse_json_value_spec(json_bytes: &[u8]) -> Result<ValueSpec, FfiError> {
    Ok(ValueSpec::from_scalar(&crate::db::parse_json_scalar(
        json_bytes,
    )?))
}

/// Runs an edit operation along an RFC 6901 JSON Pointer, retrying with numeric segments treated
/// as string object keys (e.g. `{"0": {}}` via `"/0"`) if the index-typed path fails.
fn with_pointer_retry<T>(
    ptr_str: &str,
    op: impl FnMut(&[EditStep<'_>]) -> Result<T, stury::EditError>,
) -> Result<T, FfiError> {
    let owned = stury::ops::edit::parse_json_pointer(ptr_str)
        .map_err(|_| FfiError::invalid_arg(format!("invalid RFC 6901 JSON Pointer `{ptr_str}`")))?;
    stury::ops::edit::with_owned_pointer_retry(&owned, op).map_err(FfiError::from)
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

/// Applies a `jq` (`STURY_LANG_JQ`) or `sq` (`STURY_LANG_SQ`) update expression to `edit`.
///
/// # Safety
/// `edit` and `expr[..expr_len]` must be valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_edit_apply(
    edit: *mut SturyEdit,
    lang: SturyLang,
    expr: *const c_char,
    expr_len: usize,
) -> SturyErr {
    ffi_guard!(mut edit, |e| {
        // SAFETY: Caller guarantees `expr[..expr_len]` is readable.
        let expr_str = unsafe { req_str(expr, expr_len, "expr")? };
        match lang {
            STURY_LANG_JQ => {
                let old_val = {
                    let (tape, _, _) = e.session.project_tape()?;
                    tape.to_scalar(0)
                };
                let eng = QueryEngine::new();
                let c = eng
                    .compile_jq(expr_str, &stury::lang::jq::JqCompileOptions::default())
                    .map_err(|er| FfiError::syntax(er.to_string()))?;
                let res = eng.eval_jq_scalar(&c, &old_val, JqRunConfig::default(), None, None);
                if let Some(err) = res.error {
                    return Err(FfiError::query(err.to_string()));
                }
                if res.values.len() != 1 {
                    return Err(FfiError::new(
                        STURY_ERR_EDIT,
                        format!("jq edit must emit 1 value, got {}", res.values.len()),
                    ));
                }
                let dopts = DiffOptions::default();
                let lhs = DiffValue::try_from_scalar(&old_val, dopts.max_depth)
                    .map_err(|er| FfiError::new(STURY_ERR_EDIT, er.to_string()))?;
                let rhs = DiffValue::try_from_scalar(&res.values[0], dopts.max_depth)
                    .map_err(|er| FfiError::new(STURY_ERR_EDIT, er.to_string()))?;
                let ops = diff_values(&lhs, &rhs, &dopts)
                    .map_err(|er| FfiError::new(STURY_ERR_EDIT, er.to_string()))?;
                apply_patch_to_session(&mut e.session, &ops, &PatchOptions::default())
                    .map_err(|er| FfiError::new(STURY_ERR_EDIT, er.to_string()))
            }
            STURY_LANG_SQ => {
                let fmt = e.session.format();
                let cur = e.session.commit(EditOptions::default())?;
                let up = QueryEngine::new()
                    .update_doc_sq(
                        expr_str,
                        &cur.bytes,
                        fmt,
                        EditOptions::default(),
                        &SqRunOptions::default(),
                    )
                    .map_err(|er| FfiError::query(er.to_string()))?;
                e.session = stury::edit(&up.bytes, fmt)?;
                Ok(())
            }
            other => Err(FfiError::invalid_arg(format!(
                "unsupported edit lang {other}"
            ))),
        }
    })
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
        let result =
            stury::ops::edit::format_byte_range(bytes, format, start_byte, end_byte, |slice| {
                stury::convert(
                    slice,
                    format,
                    format,
                    None,
                    &opts,
                    &stury::host::InlineExecutor,
                    &stury::host::NeverCancel,
                )
                .map(|(b, _)| b)
                .map_err(FfiError::from)
            })?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(result), "out") }
    })
}

fn parse_sheet_edits_json(raw: &[u8]) -> Result<Vec<stury::CellEdit>, FfiError> {
    use stury::model::columnar::ScalarValue as SV;
    use stury::model::{NodeKind, node_flags};

    let tape = stury::formats::json::build(raw, stury::formats::json::ParseOptions::default())
        .map_err(|e| FfiError::invalid_arg(format!("invalid edits JSON: {e}")))?;
    for &n in tape.nodes() {
        if n.kind() == Some(NodeKind::Number)
            && (n.flags() & node_flags::HAS_FRAC_OR_EXP) == 0
            && tape
                .raw_bytes(n)
                .and_then(|b| core::str::from_utf8(b).ok())
                .is_none_or(|s| s.parse::<i64>().is_err())
        {
            return Err(FfiError::invalid_arg("integer cell value out of i64 range"));
        }
    }
    let SV::List(items) = tape.to_scalar(0) else {
        return Err(FfiError::invalid_arg("edits JSON must be an array"));
    };
    stury::formats::sheet::parse_cell_edits_scalars(items).map_err(FfiError::invalid_arg)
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
