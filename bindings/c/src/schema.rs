//! Unified Schema Engine C ABI (`stury_schema_compile`, `check`, `infer`, `free`).

use std::sync::atomic::AtomicBool;

use stury::FormatId;
use stury::formats::dispatch::ReadOptions;
use stury::host::{CancelToken, NeverCancel};
use stury::model::columnar::ScalarValue;
use stury::ops::schema::driver::{analyze_impact_with_subsumption, infer_bytes, validate_bytes};
use stury::ops::schema::{
    CodegenOptions, CodegenTarget, CompatMode, EmptyResolver, InferOptions, SchemaDialect,
    SchemaDoc, SchemaLoadOptions, SubsumptionOptions, ValidateOptions, ValidateScratch,
    codegen_emit, load_schema,
};

use crate::bytes::{SturyBytes, check_out_ptr, req_bytes, write_out};
use crate::error::{
    FfiError, PoisonableHandle, STURY_ERR_CANCELLED, STURY_ERR_SCHEMA_INVALID, SturyErr,
};
use crate::ops::{resolve_format, scalar_to_json_bytes};
use crate::{ffi_free_fn, ffi_guard, impl_poisonable};

/// Schema dialect selector for [`stury_schema_compile`].
pub type SturySchemaDialect = u32;

pub const STURY_SCHEMA_JSON: SturySchemaDialect = 0;
pub const STURY_SCHEMA_DDL: SturySchemaDialect = 1;
pub const STURY_SCHEMA_XSD: SturySchemaDialect = 2;
pub const STURY_SCHEMA_DTD: SturySchemaDialect = 3;

/// Schema compatibility mode selector (`stury_compat_mode_t`) for [`stury_schema_diff`].
pub type SturyCompatMode = u32;
pub const STURY_COMPAT_BACKWARD: SturyCompatMode = 0;
pub const STURY_COMPAT_FORWARD: SturyCompatMode = 1;
pub const STURY_COMPAT_FULL: SturyCompatMode = 2;

/// Immutable compiled schema handle (`stury_schema_t`), safe to share across threads.
pub struct SturySchema {
    doc: SchemaDoc,
    poisoned: AtomicBool,
}

impl_poisonable!(SturySchema);

/// Compiles a schema in `dialect` (`STURY_SCHEMA_JSON`, `STURY_SCHEMA_DDL`, `STURY_SCHEMA_XSD`, or `STURY_SCHEMA_DTD`).
///
/// # Safety
/// `src` must point to `len` readable bytes; `out_schema` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_schema_compile(
    src: *const u8,
    len: usize,
    dialect: SturySchemaDialect,
    out_schema: *mut *mut SturySchema,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_schema, "out_schema")?;
        // SAFETY: Caller guarantees `src` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(src, len, "src")? };
        let d = match dialect {
            STURY_SCHEMA_JSON => SchemaDialect::JsonDraft202012,
            STURY_SCHEMA_DDL => SchemaDialect::SqlDdl,
            STURY_SCHEMA_XSD => SchemaDialect::Xsd10,
            STURY_SCHEMA_DTD => SchemaDialect::XmlDtd,
            other => {
                return Err(FfiError::invalid_arg(format!(
                    "unknown schema dialect id {other}"
                )));
            }
        };
        let doc = load_schema(bytes, d, &SchemaLoadOptions::default(), &EmptyResolver)?;
        let handle = Box::new(SturySchema {
            doc,
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_schema` was validated non-NULL above.
        unsafe { write_out(out_schema, Box::into_raw(handle), "out_schema") }
    })
}

/// `(instance_path, schema_path, message)` validation diagnostic.
pub type SchemaFinding = (String, String, String);

/// Validates `bytes` in `format` against `doc`, returning `(valid, findings)` where each finding is
/// `(instance_path, schema_path, message)`.
pub fn check_schema_doc(
    doc: &SchemaDoc,
    bytes: &[u8],
    format: FormatId,
    fail_fast: bool,
    cancel: &dyn CancelToken,
) -> Result<(bool, Vec<SchemaFinding>), FfiError> {
    if cancel.is_cancelled() {
        return Err(FfiError::new(STURY_ERR_CANCELLED, "operation cancelled"));
    }
    let opts = if fail_fast {
        ValidateOptions::fail_fast()
    } else {
        ValidateOptions::default()
    };
    let mut scratch = ValidateScratch::default();
    let rep = validate_bytes(
        doc,
        bytes,
        format,
        &opts,
        &ReadOptions::default(),
        &mut scratch,
        Some(cancel),
    );
    if rep.cancelled {
        return Err(FfiError::new(STURY_ERR_CANCELLED, "operation cancelled"));
    }
    let findings = rep
        .result
        .findings
        .into_iter()
        .zip(rep.details)
        .map(|(f, d)| (d.instance_path, d.schema_path, f.message))
        .collect();
    Ok((rep.valid, findings))
}

/// Infers a JSON Schema Draft 2020-12 string from `bytes` in `format`.
pub fn infer_schema_doc(
    bytes: &[u8],
    format: FormatId,
    cancel: &dyn CancelToken,
) -> Result<String, FfiError> {
    if cancel.is_cancelled() {
        return Err(FfiError::new(STURY_ERR_CANCELLED, "operation cancelled"));
    }
    let doc = infer_bytes(
        bytes,
        format,
        InferOptions::default(),
        &ReadOptions::default(),
        Some(cancel),
    )
    .map_err(|e| {
        if cancel.is_cancelled() {
            FfiError::new(STURY_ERR_CANCELLED, "operation cancelled")
        } else {
            FfiError::from(e)
        }
    })?;
    Ok(codegen_emit(
        &doc,
        CodegenTarget::JsonSchema202012,
        &CodegenOptions::default(),
    )?)
}

/// Validates `data[..len]` (format `fmt`) against compiled `schema`.
///
/// Sets `*out_valid` (if non-NULL). If `out_errors_json_opt` is non-NULL, writes a compact JSON
/// array of diagnostic objects (`[]` when valid). Both out-params are written atomically only
/// after serialization succeeds. Returns `STURY_OK` when valid, or `STURY_ERR_SCHEMA_INVALID`
/// when invalid.
///
/// # Safety
/// `schema` and `data` must be valid pointers; `out_valid` and `out_errors_json_opt` may be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_schema_check(
    schema: *const SturySchema,
    data: *const u8,
    len: usize,
    fmt: u32,
    out_valid: *mut bool,
    out_errors_json_opt: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!(ref schema, |s| {
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let format = resolve_format(bytes, fmt)?;
        let (valid, findings) = check_schema_doc(
            &s.doc,
            bytes,
            format,
            out_errors_json_opt.is_null(),
            &NeverCancel,
        )?;

        // Format diagnostics before mutating any out-param so errors leave caller memory untouched.
        let err_json = if !out_errors_json_opt.is_null() {
            let items: Vec<ScalarValue> = findings
                .iter()
                .map(|(path, schema_path, msg)| {
                    ScalarValue::Struct(vec![
                        ("path".into(), ScalarValue::Utf8(path.clone())),
                        ("schema_path".into(), ScalarValue::Utf8(schema_path.clone())),
                        ("message".into(), ScalarValue::Utf8(msg.clone())),
                    ])
                })
                .collect();
            Some(scalar_to_json_bytes(&ScalarValue::List(items))?)
        } else {
            None
        };

        if !out_valid.is_null() {
            // SAFETY: Caller guarantees non-NULL `out_valid` is writable.
            unsafe { out_valid.write(valid) };
        }
        if let Some(json) = err_json {
            // SAFETY: `out_errors_json_opt` was checked non-NULL above.
            unsafe { out_errors_json_opt.write(SturyBytes::from_vec(json)) };
        }

        if valid {
            Ok(())
        } else {
            let msg = findings
                .first()
                .map_or_else(|| "schema validation failed".into(), |(_, _, m)| m.clone());
            Err(FfiError::new(STURY_ERR_SCHEMA_INVALID, msg))
        }
    })
}

/// Infers a JSON Schema Draft 2020-12 document from `data[..len]` (format `fmt`) and writes it to
/// `*out_schema_json`.
///
/// # Safety
/// `data` must point to `len` readable bytes; `out_schema_json` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_schema_infer(
    data: *const u8,
    len: usize,
    fmt: u32,
    out_schema_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_schema_json, "out_schema_json")?;
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let format = resolve_format(bytes, fmt)?;
        let emitted = infer_schema_doc(bytes, format, &NeverCancel)?;
        // SAFETY: `out_schema_json` was validated non-NULL above.
        unsafe {
            write_out(
                out_schema_json,
                SturyBytes::from_vec(emitted.into_bytes()),
                "out_schema_json",
            )
        }
    })
}

/// # Safety
/// `old_schema`, `new_schema`, and `out_json` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_schema_diff(
    old_schema: *const SturySchema,
    new_schema: *const SturySchema,
    mode: SturyCompatMode,
    out_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!(ref old_schema, |old_s| {
        check_out_ptr(out_json, "out_json")?;
        if new_schema.is_null() {
            return Err(FfiError::invalid_arg("NULL new_schema"));
        }
        // SAFETY: Caller guarantees non-NULL `new_schema` is a valid live `SturySchema`.
        let new_s = unsafe { &*new_schema };
        if new_s.is_poisoned() {
            return Err(FfiError::new(
                crate::error::STURY_ERR_POISONED,
                "new_schema poisoned",
            ));
        }
        let compat = match mode {
            STURY_COMPAT_BACKWARD => CompatMode::Backward,
            STURY_COMPAT_FORWARD => CompatMode::Forward,
            STURY_COMPAT_FULL => CompatMode::Full,
            o => return Err(FfiError::invalid_arg(format!("unknown compat mode {o}"))),
        };
        let sub = SubsumptionOptions::default();
        let bytes = analyze_impact_with_subsumption(&old_s.doc, &new_s.doc, compat, &sub)
            .to_json_string()
            .into_bytes();
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_out(out_json, SturyBytes::from_vec(bytes), "out_json") }
    })
}

ffi_free_fn!(
    /// Frees a compiled `stury_schema_t` handle. NULL-safe.
    /// # Safety
    /// `ptr` must be NULL or returned by `stury_schema_compile`, freed at most once.
    stury_schema_free,
    SturySchema
);
