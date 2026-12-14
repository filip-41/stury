use std::collections::HashMap;
use std::ffi::CStr;
use std::os::raw::{c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::ptr;
use std::sync::Arc;

pub const STURY_ABI_VERSION: u32 = 1;
pub const STURY_NO_BYTE: u64 = u64::MAX;

// Format IDs matching src/capi/stury.h
pub const STURY_FORMAT_JSON: u32 = 0;
pub const STURY_FORMAT_JSONC: u32 = 1;
pub const STURY_FORMAT_JSON5: u32 = 2;
pub const STURY_FORMAT_TOML_1_0: u32 = 3;
pub const STURY_FORMAT_TOML_1_1: u32 = 4;
pub const STURY_FORMAT_XML: u32 = 5;
pub const STURY_FORMAT_CSV: u32 = 6;
pub const STURY_FORMAT_TSV: u32 = 7;
pub const STURY_FORMAT_PLAIN: u32 = 8;
pub const STURY_FORMAT_CBOR: u32 = 9;
pub const STURY_FORMAT_CBOR_PREFERRED: u32 = 10;
pub const STURY_FORMAT_CBOR_DETERMINISTIC: u32 = 11;
pub const STURY_FORMAT_CBOR_LENGTH_FIRST: u32 = 12;
pub const STURY_FORMAT_YAML: u32 = 13;
pub const STURY_FORMAT_YAML_MERGE: u32 = 14;
pub const STURY_FORMAT_HTML: u32 = 15;
pub const STURY_FORMAT_HTML_FRAGMENT: u32 = 16;
pub const STURY_FORMAT_MSGPACK: u32 = 17;
pub const STURY_FORMAT_MSGPACK_COMPACT: u32 = 18;
pub const STURY_FORMAT_ARROW: u32 = 19;
pub const STURY_FORMAT_ARROW_STREAM: u32 = 20;
pub const STURY_FORMAT_PARQUET: u32 = 21;
pub const STURY_FORMAT_XLSX: u32 = 22;
pub const STURY_FORMAT_ODS: u32 = 23;
pub const STURY_FORMAT_DOTENV: u32 = 24;
pub const STURY_FORMAT_INI: u32 = 25;
pub const STURY_FORMAT_HCL: u32 = 26;
pub const STURY_FORMAT_UNKNOWN: u32 = 255;

const STURY_CAP_BINARY: u32 = 1 << 2;
const STURY_BUILD_INFER_TYPES: u32 = 1 << 4;

const STURY_SHEET_SELECTOR_SHEET: i32 = 0;
const STURY_SHEET_SELECTOR_TABLE: i32 = 1;
const STURY_SHEET_SELECTOR_RANGE: i32 = 2;
const STURY_SHEET_SELECTOR_DEFINED_NAME: i32 = 3;

const STURY_PAGE_INCLUDE_FACTS: u32 = 1 << 0;

pub const STURY_SCHEMA_JSON: u32 = 0;
pub const STURY_SCHEMA_DDL: u32 = 1;
pub const STURY_SCHEMA_XSD: u32 = 2;
pub const STURY_SCHEMA_DTD: u32 = 3;

pub const STURY_COMMIT_REFLOW: u32 = 1 << 0;
pub const STURY_COMMIT_EDIT_ANCHORS: u32 = 1 << 1;
pub const STURY_COMMIT_OVERWRITE_FORMULAS: u32 = 1 << 2;

pub const STURY_EVAL_WHERE: u32 = 1 << 0;

pub const STURY_DIFF_VALUE: u32 = 0;
pub const STURY_DIFF_SHAPE: u32 = 1;
pub const STURY_DIFF_JSON_PATCH: u32 = 2;

pub const STURY_WRITE_TAB: u32 = 1 << 0;
pub const STURY_WRITE_SORT_KEYS: u32 = 1 << 1;
pub const STURY_WRITE_ASCII: u32 = 1 << 2;
pub const STURY_WRITE_NO_HEADER: u32 = 1 << 3;
pub const STURY_WRITE_CRLF: u32 = 1 << 4;
pub const STURY_WRITE_GROW_HEADER: u32 = 1 << 5;
pub const STURY_WRITE_ALLOW_MIXED: u32 = 1 << 6;

pub const STURY_FRAMING_NONE: u8 = 0;
pub const STURY_FRAMING_LINES: u8 = 1;
pub const STURY_FRAMING_SEQ: u8 = 2;

pub const STURY_YAML_CORE: u8 = 0;
pub const STURY_YAML_JSON: u8 = 1;
pub const STURY_YAML_FAILSAFE: u8 = 2;
pub const STURY_YAML_1_1: u8 = 3;

pub const STURY_OK: u32 = 0;
pub const STURY_ERR_INVALID_ARG: u32 = 1;
pub const STURY_ERR_SYNTAX: u32 = 2;
pub const STURY_ERR_BUDGET: u32 = 3;
pub const STURY_ERR_NO_MEMORY: u32 = 4;
pub const STURY_ERR_UNSPELLABLE: u32 = 5;
pub const STURY_ERR_SCHEMA_INVALID: u32 = 6;
pub const STURY_ERR_EDIT_REFUSED: u32 = 7;
pub const STURY_ERR_QUERY_RUNTIME: u32 = 8;
pub const STURY_ERR_STOPPED: u32 = 9;
pub const STURY_ERR_UNSUPPORTED: u32 = 10;
pub const STURY_ERR_HALTED: u32 = 11;

const MAX_EMIT_BYTES: usize = 32 * 1024 * 1024;
const MAX_RESOLVED_BYTES: usize = 256 * 1024 * 1024;
const MAX_ARENA_OUTPUT_BYTES: usize = 256 * 1024 * 1024;

const FACT_NAMES: &[(u32, &str)] = &[
    (1 << 0, "comment"),
    (1 << 1, "comment_inline"),
    (1 << 2, "comment_foot"),
    (1 << 3, "tag"),
    (1 << 4, "tag_number"),
    (1 << 5, "anchor"),
    (1 << 6, "alias"),
    (1 << 7, "instruction"),
    (1 << 8, "instruction_foot"),
    (1 << 9, "doctype"),
    (1 << 10, "directive"),
    (1 << 11, "attribute"),
    (1 << 12, "namespace"),
    (1 << 13, "style"),
    (1 << 14, "name"),
    (1 << 15, "content"),
    (1 << 16, "absent"),
    (1 << 17, "template_syntax"),
    (1 << 18, "formula"),
    (1 << 19, "merge"),
    (1 << 20, "hidden"),
];

pub fn fact_names_from_mask(mask: u32) -> Vec<String> {
    FACT_NAMES
        .iter()
        .filter(|(bit, _)| mask & bit != 0)
        .map(|(_, name)| (*name).to_string())
        .collect()
}

pub fn format_name(fmt: u32) -> &'static str {
    match fmt {
        STURY_FORMAT_JSON => "json",
        STURY_FORMAT_JSONC => "jsonc",
        STURY_FORMAT_JSON5 => "json5",
        STURY_FORMAT_TOML_1_0 => "toml1.0",
        STURY_FORMAT_TOML_1_1 => "toml",
        STURY_FORMAT_XML => "xml",
        STURY_FORMAT_CSV => "csv",
        STURY_FORMAT_TSV => "tsv",
        STURY_FORMAT_PLAIN => "plain",
        STURY_FORMAT_CBOR => "cbor",
        STURY_FORMAT_CBOR_PREFERRED => "cbor:preferred",
        STURY_FORMAT_CBOR_DETERMINISTIC => "cbor:deterministic",
        STURY_FORMAT_CBOR_LENGTH_FIRST => "cbor:length-first",
        STURY_FORMAT_YAML => "yaml",
        STURY_FORMAT_YAML_MERGE => "yaml:merge",
        STURY_FORMAT_HTML => "html",
        STURY_FORMAT_HTML_FRAGMENT => "html:fragment",
        STURY_FORMAT_MSGPACK => "msgpack",
        STURY_FORMAT_MSGPACK_COMPACT => "msgpack:compact",
        STURY_FORMAT_ARROW => "arrow",
        STURY_FORMAT_ARROW_STREAM => "arrow:stream",
        STURY_FORMAT_PARQUET => "parquet",
        STURY_FORMAT_XLSX => "xlsx",
        STURY_FORMAT_ODS => "ods",
        STURY_FORMAT_DOTENV => "dotenv",
        STURY_FORMAT_INI => "ini",
        STURY_FORMAT_HCL => "hcl",
        _ => "unknown",
    }
}

pub fn is_dsv_format(fmt: u32) -> bool {
    matches!(fmt, STURY_FORMAT_CSV | STURY_FORMAT_TSV | STURY_FORMAT_PLAIN)
}

pub fn is_ndjson_path(path: &str) -> bool {
    let lower = path.to_ascii_lowercase();
    lower.ends_with(".ndjson") || lower.ends_with(".jsonl") || lower.ends_with(".ldjson")
}

pub fn is_ndjson_file(path: &str, fmt: u32) -> bool {
    fmt == STURY_FORMAT_JSON && is_ndjson_path(path)
}

pub fn format_name_for_path(path: &str, fmt: u32) -> &'static str {
    if is_ndjson_file(path, fmt) {
        "ndjson"
    } else {
        format_name(fmt)
    }
}

/// Normalizes newline-delimited JSON bytes into a single JSON array (`[\nline1,\nline2\n]`)
/// so single-document C ABI operations work cleanly on `.ndjson`/`.jsonl` files.
pub fn ndjson_as_json_array(bytes: &[u8]) -> Vec<u8> {
    let bytes = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    let mut out = Vec::with_capacity(bytes.len() + 16);
    out.push(b'[');
    let mut first = true;
    for raw_line in bytes.split(|&b| b == b'\n') {
        let mut line = raw_line;
        while let Some(&b) = line.last() {
            if b == b'\r' || b == b' ' || b == b'\t' {
                line = &line[..line.len() - 1];
            } else {
                break;
            }
        }
        while let Some(&b) = line.first() {
            if b == b' ' || b == b'\t' {
                line = &line[1..];
            } else {
                break;
            }
        }
        if line.is_empty() {
            continue;
        }
        if !first {
            out.push(b',');
        }
        out.push(b'\n');
        out.extend_from_slice(line);
        first = false;
    }
    if !first {
        out.push(b'\n');
    }
    out.push(b']');
    out
}

pub fn is_binary_format(fmt: u32) -> bool {
    unsafe { (stury_format_caps(fmt) & STURY_CAP_BINARY) != 0 }
}

pub fn is_tabular_format(fmt: u32) -> bool {
    matches!(
        fmt,
        STURY_FORMAT_CSV
            | STURY_FORMAT_TSV
            | STURY_FORMAT_XLSX
            | STURY_FORMAT_ODS
            | STURY_FORMAT_PARQUET
            | STURY_FORMAT_ARROW
            | STURY_FORMAT_ARROW_STREAM
    )
}

macro_rules! opaque_handle {
    ($($name:ident),* $(,)?) => {
        $(
            #[repr(C)]
            pub struct $name {
                _private: [u8; 0],
            }
        )*
    };
}

opaque_handle!(
    SturyArena,
    SturyDoc,
    SturyOverlay,
    SturySchema,
    SturyJq,
    SturyJsonpath,
    SturySql,
    SturyXpath,
);

macro_rules! guard {
    ($($name:ident($ty:ty, $free:ident)),* $(,)?) => {
        $(
            struct $name(*mut $ty);
            impl Drop for $name {
                fn drop(&mut self) {
                    unsafe { $free(self.0) };
                }
            }
        )*
    };
}

guard!(
    DocGuard(SturyDoc, stury_doc_free),
    OverlayGuard(SturyOverlay, stury_overlay_free),
    SchemaGuard(SturySchema, stury_schema_free),
    JqGuard(SturyJq, stury_jq_free),
    JsonpathGuard(SturyJsonpath, stury_jsonpath_free),
    SqlGuard(SturySql, stury_sql_free),
    XpathGuard(SturyXpath, stury_xpath_free),
);

#[repr(C)]
#[derive(Debug, Clone, Copy)]
struct SturyErrRaw {
    code: u32,
    at: u64,
    message: *const c_char,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct SturyBudget {
    pub depth: u32,
    pub nodes: u32,
    pub memory: u64,
    pub steps: u64,
    pub expansion: u64,
}

impl SturyBudget {
    pub fn hub_default() -> Self {
        Self {
            depth: 512,
            nodes: 0,
            memory: 256 * 1024 * 1024,
            steps: 10_000_000,
            expansion: 64 * 1024 * 1024,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
struct SturyBuildOpts {
    struct_size: u32,
    flags: u32,
    budget: SturyBudget,
    sheet_selector: i32,
    header_row: u32,
    csv_delim: u8,
    dups_policy: u8,
    _reserved: [u8; 6],
    sheet_name: *const c_char,
    sheet_name_len: usize,
}

impl Default for SturyBuildOpts {
    fn default() -> Self {
        Self {
            struct_size: std::mem::size_of::<Self>() as u32,
            flags: 0,
            budget: SturyBudget::hub_default(),
            sheet_selector: 0,
            header_row: 0,
            csv_delim: 0,
            dups_policy: 0,
            _reserved: [0; 6],
            sheet_name: ptr::null(),
            sheet_name_len: 0,
        }
    }
}

type SturyEmitFn =
    Option<unsafe extern "C" fn(ctx: *mut c_void, bytes: *const u8, len: usize) -> bool>;
type SturyJsonpathEmitFn = Option<
    unsafe extern "C" fn(
        ctx: *mut c_void,
        bytes: *const u8,
        len: usize,
        norm_path: *const c_char,
        norm_path_len: usize,
    ) -> bool,
>;
type SturySourceResolveFn = Option<
    unsafe extern "C" fn(
        ctx: *mut c_void,
        name: *const c_char,
        name_len: usize,
        out_bytes: *mut *const u8,
        out_len: *mut usize,
        out_fmt: *mut u32,
        out_build_opts: *mut SturyBuildOpts,
    ) -> bool,
>;

#[repr(C)]
#[derive(Clone, Copy)]
struct SturyEvalOpts {
    struct_size: u32,
    flags: u32,
    budget: SturyBudget,
    resolve: SturySourceResolveFn,
    resolve_ctx: *mut c_void,
    primary_opts: *const SturyBuildOpts,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
struct SturyWriteOpts {
    struct_size: u32,
    flags: u32,
    indent: u8,
    framing: u8,
    delim: u8,
    yaml_dialect: u8,
    _reserved: [u8; 4],
    xml_root: *const c_char,
    xml_root_len: usize,
    sheet_name: *const c_char,
    sheet_name_len: usize,
}

impl Default for SturyWriteOpts {
    fn default() -> Self {
        Self {
            struct_size: std::mem::size_of::<Self>() as u32,
            flags: 0,
            indent: 0,
            framing: STURY_FRAMING_NONE,
            delim: 0,
            yaml_dialect: STURY_YAML_CORE,
            _reserved: [0; 4],
            xml_root: ptr::null(),
            xml_root_len: 0,
            sheet_name: ptr::null(),
            sheet_name_len: 0,
        }
    }
}

#[cfg(target_pointer_width = "64")]
const _: () = {
    assert!(std::mem::size_of::<SturyErrRaw>() == 24);
    assert!(std::mem::offset_of!(SturyErrRaw, code) == 0);
    assert!(std::mem::offset_of!(SturyErrRaw, at) == 8);
    assert!(std::mem::offset_of!(SturyErrRaw, message) == 16);

    assert!(std::mem::size_of::<SturyBudget>() == 32);
    assert!(std::mem::offset_of!(SturyBudget, depth) == 0);
    assert!(std::mem::offset_of!(SturyBudget, nodes) == 4);
    assert!(std::mem::offset_of!(SturyBudget, memory) == 8);
    assert!(std::mem::offset_of!(SturyBudget, steps) == 16);
    assert!(std::mem::offset_of!(SturyBudget, expansion) == 24);

    assert!(std::mem::size_of::<SturyBuildOpts>() == 72);
    assert!(std::mem::offset_of!(SturyBuildOpts, struct_size) == 0);
    assert!(std::mem::offset_of!(SturyBuildOpts, flags) == 4);
    assert!(std::mem::offset_of!(SturyBuildOpts, budget) == 8);
    assert!(std::mem::offset_of!(SturyBuildOpts, sheet_selector) == 40);
    assert!(std::mem::offset_of!(SturyBuildOpts, header_row) == 44);
    assert!(std::mem::offset_of!(SturyBuildOpts, csv_delim) == 48);
    assert!(std::mem::offset_of!(SturyBuildOpts, dups_policy) == 49);
    assert!(std::mem::offset_of!(SturyBuildOpts, _reserved) == 50);
    assert!(std::mem::offset_of!(SturyBuildOpts, sheet_name) == 56);
    assert!(std::mem::offset_of!(SturyBuildOpts, sheet_name_len) == 64);

    assert!(std::mem::size_of::<SturyEvalOpts>() == 64);
    assert!(std::mem::offset_of!(SturyEvalOpts, struct_size) == 0);
    assert!(std::mem::offset_of!(SturyEvalOpts, flags) == 4);
    assert!(std::mem::offset_of!(SturyEvalOpts, budget) == 8);
    assert!(std::mem::offset_of!(SturyEvalOpts, resolve) == 40);
    assert!(std::mem::offset_of!(SturyEvalOpts, resolve_ctx) == 48);
    assert!(std::mem::offset_of!(SturyEvalOpts, primary_opts) == 56);

    assert!(std::mem::size_of::<SturyWriteOpts>() == 48);
    assert!(std::mem::offset_of!(SturyWriteOpts, struct_size) == 0);
    assert!(std::mem::offset_of!(SturyWriteOpts, flags) == 4);
    assert!(std::mem::offset_of!(SturyWriteOpts, indent) == 8);
    assert!(std::mem::offset_of!(SturyWriteOpts, framing) == 9);
    assert!(std::mem::offset_of!(SturyWriteOpts, delim) == 10);
    assert!(std::mem::offset_of!(SturyWriteOpts, yaml_dialect) == 11);
    assert!(std::mem::offset_of!(SturyWriteOpts, _reserved) == 12);
    assert!(std::mem::offset_of!(SturyWriteOpts, xml_root) == 16);
    assert!(std::mem::offset_of!(SturyWriteOpts, xml_root_len) == 24);
    assert!(std::mem::offset_of!(SturyWriteOpts, sheet_name) == 32);
    assert!(std::mem::offset_of!(SturyWriteOpts, sheet_name_len) == 40);
};

unsafe extern "C" {
    fn stury_version() -> *const c_char;
    fn stury_abi_version() -> u32;

    fn stury_arena_new() -> *mut SturyArena;
    fn stury_arena_reset(a: *mut SturyArena);
    fn stury_arena_free(a: *mut SturyArena);

    fn stury_format_by_name(name: *const c_char, len: usize) -> u32;
    fn stury_format_of_path(path: *const c_char, len: usize) -> u32;
    fn stury_format_detect(src: *const u8, len: usize) -> u32;
    fn stury_format_caps(fmt: u32) -> u32;

    fn stury_inspect(
        a: *mut SturyArena,
        src: *const u8,
        len: usize,
        fmt: u32,
        budget: *const SturyBudget,
        out_json: *mut *mut u8,
        out_json_len: *mut usize,
    ) -> SturyErrRaw;

    fn stury_build_ex(
        a: *mut SturyArena,
        src: *const u8,
        len: usize,
        fmt: u32,
        opts: *const SturyBuildOpts,
        out_doc: *mut *mut SturyDoc,
    ) -> SturyErrRaw;
    fn stury_doc_free(doc: *mut SturyDoc);
    fn stury_doc_page_json(
        a: *mut SturyArena,
        doc: *const SturyDoc,
        offset: u64,
        limit: u64,
        flags: u32,
        out_json: *mut *mut u8,
        out_json_len: *mut usize,
        out_total_rows: *mut u64,
    ) -> SturyErrRaw;

    fn stury_write_ex(
        a: *mut SturyArena,
        doc: *const SturyDoc,
        to: u32,
        opts: *const SturyWriteOpts,
        out: *mut *mut u8,
        out_len: *mut usize,
        dropped: *mut u32,
    ) -> SturyErrRaw;

    fn stury_convert(
        a: *mut SturyArena,
        src: *const u8,
        len: usize,
        from: u32,
        to: u32,
        budget: *const SturyBudget,
        out: *mut *mut u8,
        out_len: *mut usize,
        dropped: *mut u32,
    ) -> SturyErrRaw;

    fn stury_schema_compile_ex(
        a: *mut SturyArena,
        schema_src: *const u8,
        schema_len: usize,
        lang: u32,
        out: *mut *mut SturySchema,
    ) -> SturyErrRaw;
    fn stury_schema_free(schema: *mut SturySchema);
    fn stury_schema_check_errors(
        a: *mut SturyArena,
        schema: *const SturySchema,
        src: *const u8,
        len: usize,
        fmt: u32,
        build_opts: *const SturyBuildOpts,
        max_errors: u32,
        out_valid: *mut bool,
        out_errors_json: *mut *mut u8,
        out_errors_json_len: *mut usize,
    ) -> SturyErrRaw;
    fn stury_schema_infer(
        a: *mut SturyArena,
        doc: *const SturyDoc,
        target_lang: u32,
        out: *mut *mut u8,
        out_len: *mut usize,
    ) -> SturyErrRaw;
    fn stury_schema_diff(
        a: *mut SturyArena,
        old_schema: *const SturySchema,
        new_schema: *const SturySchema,
        out_json: *mut *mut u8,
        out_json_len: *mut usize,
    ) -> SturyErrRaw;

    fn stury_overlay_new(
        a: *mut SturyArena,
        doc: *const SturyDoc,
        out: *mut *mut SturyOverlay,
    ) -> SturyErrRaw;
    fn stury_overlay_free(ov: *mut SturyOverlay);
    fn stury_overlay_set_raw(
        a: *mut SturyArena,
        ov: *mut SturyOverlay,
        pointer: *const c_char,
        pointer_len: usize,
        raw: *const u8,
        raw_len: usize,
    ) -> SturyErrRaw;
    fn stury_overlay_set_string(
        a: *mut SturyArena,
        ov: *mut SturyOverlay,
        pointer: *const c_char,
        pointer_len: usize,
        val: *const c_char,
        val_len: usize,
    ) -> SturyErrRaw;
    fn stury_overlay_set_int(
        a: *mut SturyArena,
        ov: *mut SturyOverlay,
        pointer: *const c_char,
        pointer_len: usize,
        val: i64,
    ) -> SturyErrRaw;
    fn stury_overlay_set_json(
        a: *mut SturyArena,
        ov: *mut SturyOverlay,
        pointer: *const c_char,
        pointer_len: usize,
        json: *const u8,
        json_len: usize,
    ) -> SturyErrRaw;
    fn stury_overlay_del_path(
        a: *mut SturyArena,
        ov: *mut SturyOverlay,
        pointer: *const c_char,
        pointer_len: usize,
    ) -> SturyErrRaw;
    fn stury_overlay_apply_jq(
        a: *mut SturyArena,
        ov: *mut SturyOverlay,
        prog: *const SturyJq,
        budget: *const SturyBudget,
    ) -> SturyErrRaw;
    fn stury_overlay_commit_ex(
        a: *mut SturyArena,
        ov: *mut SturyOverlay,
        target: u32,
        flags: u32,
        out: *mut *mut u8,
        out_len: *mut usize,
        dropped: *mut u32,
    ) -> SturyErrRaw;

    fn stury_diff(
        a: *mut SturyArena,
        old_doc: *const SturyDoc,
        new_doc: *const SturyDoc,
        mode: u32,
        out_json: *mut *mut u8,
        out_json_len: *mut usize,
    ) -> SturyErrRaw;

    fn stury_jq_compile(
        a: *mut SturyArena,
        src: *const c_char,
        len: usize,
        out: *mut *mut SturyJq,
    ) -> SturyErrRaw;
    fn stury_jq_free(prog: *mut SturyJq);
    fn stury_jq_eval_ex(
        a: *mut SturyArena,
        prog: *const SturyJq,
        src: *const u8,
        len: usize,
        fmt: u32,
        opts: *const SturyEvalOpts,
        emit: SturyEmitFn,
        emit_ctx: *mut c_void,
    ) -> SturyErrRaw;

    fn stury_jsonpath_compile(
        a: *mut SturyArena,
        src: *const c_char,
        len: usize,
        out: *mut *mut SturyJsonpath,
    ) -> SturyErrRaw;
    fn stury_jsonpath_free(prog: *mut SturyJsonpath);
    fn stury_jsonpath_eval(
        a: *mut SturyArena,
        prog: *const SturyJsonpath,
        src: *const u8,
        len: usize,
        fmt: u32,
        budget: *const SturyBudget,
        want_paths: bool,
        emit: SturyJsonpathEmitFn,
        emit_ctx: *mut c_void,
    ) -> SturyErrRaw;

    fn stury_sql_compile(
        a: *mut SturyArena,
        src: *const c_char,
        len: usize,
        out: *mut *mut SturySql,
    ) -> SturyErrRaw;
    fn stury_sql_free(prog: *mut SturySql);
    fn stury_sql_eval_ex(
        a: *mut SturyArena,
        prog: *const SturySql,
        src: *const u8,
        len: usize,
        fmt: u32,
        opts: *const SturyEvalOpts,
        emit: SturyEmitFn,
        emit_ctx: *mut c_void,
    ) -> SturyErrRaw;

    fn stury_xpath_compile(
        a: *mut SturyArena,
        src: *const c_char,
        len: usize,
        out: *mut *mut SturyXpath,
    ) -> SturyErrRaw;
    fn stury_xpath_free(prog: *mut SturyXpath);
    fn stury_xpath_eval(
        a: *mut SturyArena,
        prog: *const SturyXpath,
        src: *const u8,
        len: usize,
        fmt: u32,
        budget: *const SturyBudget,
        emit: SturyEmitFn,
        emit_ctx: *mut c_void,
    ) -> SturyErrRaw;
}

// ---- Safe Rust Error & Helpers

#[derive(Debug, Clone)]
pub struct SturyError {
    pub code: u32,
    pub at: Option<u64>,
    pub message: String,
}

impl std::fmt::Display for SturyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for SturyError {}

fn check_err(raw: SturyErrRaw) -> Result<(), SturyError> {
    if raw.code == STURY_OK {
        return Ok(());
    }
    let message = if raw.message.is_null() {
        format!("stury error code {}", raw.code)
    } else {
        unsafe { CStr::from_ptr(raw.message) }
            .to_string_lossy()
            .into_owned()
    };
    Err(SturyError {
        code: raw.code,
        at: (raw.at != STURY_NO_BYTE).then_some(raw.at),
        message,
    })
}

pub fn version() -> String {
    unsafe {
        let p = stury_version();
        if p.is_null() {
            "unknown".to_string()
        } else {
            CStr::from_ptr(p).to_string_lossy().into_owned()
        }
    }
}

pub fn abi_version() -> u32 {
    unsafe { stury_abi_version() }
}

pub fn format_by_name(name: &str) -> u32 {
    unsafe { stury_format_by_name(name.as_ptr() as *const c_char, name.len()) }
}

pub fn format_of_path(path: &str) -> u32 {
    unsafe { stury_format_of_path(path.as_ptr() as *const c_char, path.len()) }
}

pub fn format_detect(bytes: &[u8]) -> u32 {
    if bytes.is_empty() {
        return STURY_FORMAT_UNKNOWN;
    }
    unsafe { stury_format_detect(bytes.as_ptr(), bytes.len()) }
}

struct Arena(*mut SturyArena);

impl Arena {
    fn new() -> Result<Self, SturyError> {
        let p = unsafe { stury_arena_new() };
        if p.is_null() {
            return Err(SturyError {
                code: STURY_ERR_NO_MEMORY,
                at: None,
                message: "failed to allocate stury arena".into(),
            });
        }
        Ok(Self(p))
    }

    fn as_ptr(&self) -> *mut SturyArena {
        self.0
    }

    fn reset(&mut self) {
        unsafe { stury_arena_reset(self.0) };
    }
}

impl Drop for Arena {
    fn drop(&mut self) {
        unsafe { stury_arena_free(self.0) };
    }
}

fn require_non_null<T>(ptr: *mut T, label: &str) -> Result<*mut T, SturyError> {
    if ptr.is_null() {
        return Err(SturyError {
            code: STURY_ERR_NO_MEMORY,
            at: None,
            message: format!("libstury returned null {label} handle"),
        });
    }
    Ok(ptr)
}

unsafe fn arena_slice_checked<'a>(
    _arena: &'a Arena,
    ptr: *const u8,
    len: usize,
    label: &str,
) -> Result<&'a [u8], SturyError> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err(SturyError {
            code: STURY_ERR_QUERY_RUNTIME,
            at: None,
            message: format!("libstury returned null {label} output pointer for {len} bytes"),
        });
    }
    if len > MAX_ARENA_OUTPUT_BYTES {
        return Err(SturyError {
            code: STURY_ERR_BUDGET,
            at: None,
            message: format!(
                "libstury {label} output ({len} bytes) exceeds {MAX_ARENA_OUTPUT_BYTES} byte limit"
            ),
        });
    }
    Ok(unsafe { std::slice::from_raw_parts(ptr, len) })
}

unsafe fn copy_arena_bytes_checked(
    arena: &Arena,
    ptr: *const u8,
    len: usize,
    label: &str,
) -> Result<Vec<u8>, SturyError> {
    Ok(unsafe { arena_slice_checked(arena, ptr, len, label) }?.to_vec())
}

unsafe fn parse_arena_json(
    arena: &Arena,
    ptr: *const u8,
    len: usize,
    label: &str,
) -> Result<serde_json::Value, SturyError> {
    let slice = unsafe { arena_slice_checked(arena, ptr, len, label) }?;
    serde_json::from_slice(slice).map_err(|e| SturyError {
        code: STURY_ERR_QUERY_RUNTIME,
        at: None,
        message: format!("invalid {label} JSON: {e}"),
    })
}

#[derive(Debug, Clone, Copy, Default)]
pub struct SheetSelection<'a> {
    pub name: Option<&'a str>,
    pub selector: i32,
}

impl<'a> SheetSelection<'a> {
    pub fn from_params(
        sheet: Option<&'a str>,
        table: Option<&'a str>,
        range: Option<&'a str>,
        defined_name: Option<&'a str>,
    ) -> Self {
        let pick = |opt: Option<&'a str>, sel: i32| {
            opt.map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| Self { name: Some(s), selector: sel })
        };
        pick(table, STURY_SHEET_SELECTOR_TABLE)
            .or_else(|| pick(range, STURY_SHEET_SELECTOR_RANGE))
            .or_else(|| pick(defined_name, STURY_SHEET_SELECTOR_DEFINED_NAME))
            .unwrap_or_else(|| Self {
                name: sheet.map(str::trim).filter(|s| !s.is_empty()),
                selector: STURY_SHEET_SELECTOR_SHEET,
            })
    }
}

fn make_build_opts(selection: SheetSelection<'_>, infer: bool) -> SturyBuildOpts {
    let mut opts = SturyBuildOpts::default();
    if infer {
        opts.flags |= STURY_BUILD_INFER_TYPES;
    }
    opts.sheet_selector = selection.selector;
    if let Some(s) = selection.name
        && !s.is_empty()
    {
        opts.sheet_name = s.as_ptr() as *const c_char;
        opts.sheet_name_len = s.len();
    }
    opts
}

fn build_doc(
    arena: &Arena,
    bytes: &[u8],
    fmt: u32,
    selection: SheetSelection<'_>,
    infer: bool,
) -> Result<DocGuard, SturyError> {
    let opts = make_build_opts(selection, infer);
    let mut doc_ptr: *mut SturyDoc = ptr::null_mut();
    check_err(unsafe {
        stury_build_ex(
            arena.as_ptr(),
            bytes.as_ptr(),
            bytes.len(),
            fmt,
            &opts,
            &mut doc_ptr,
        )
    })?;
    Ok(DocGuard(require_non_null(doc_ptr, "document")?))
}

pub fn inspect_json(bytes: &[u8], fmt: u32) -> Result<serde_json::Value, SturyError> {
    let arena = Arena::new()?;
    let budget = SturyBudget::hub_default();
    let (mut out_ptr, mut out_len) = (ptr::null_mut(), 0);
    check_err(unsafe {
        stury_inspect(
            arena.as_ptr(),
            bytes.as_ptr(),
            bytes.len(),
            fmt,
            &budget,
            &mut out_ptr,
            &mut out_len,
        )
    })?;
    unsafe { parse_arena_json(&arena, out_ptr, out_len, "inspect") }
}

pub fn page_json(
    bytes: &[u8],
    fmt: u32,
    selection: SheetSelection<'_>,
    infer: bool,
    offset: u64,
    limit: u64,
    include_facts: bool,
) -> Result<serde_json::Value, SturyError> {
    let arena = Arena::new()?;
    let doc = build_doc(&arena, bytes, fmt, selection, infer)?;
    let (mut out_ptr, mut out_len, mut total_rows) = (ptr::null_mut(), 0, 0);
    let flags = if include_facts { STURY_PAGE_INCLUDE_FACTS } else { 0 };
    check_err(unsafe {
        stury_doc_page_json(
            arena.as_ptr(),
            doc.0,
            offset,
            limit,
            flags,
            &mut out_ptr,
            &mut out_len,
            &mut total_rows,
        )
    })?;
    unsafe { parse_arena_json(&arena, out_ptr, out_len, "page") }
}

pub fn diff_docs(
    old_bytes: &[u8],
    new_bytes: &[u8],
    fmt: u32,
    selection: SheetSelection<'_>,
    mode: u32,
) -> Result<serde_json::Value, SturyError> {
    diff_docs_ex(old_bytes, fmt, new_bytes, fmt, selection, mode)
}

pub fn diff_docs_ex(
    old_bytes: &[u8],
    old_fmt: u32,
    new_bytes: &[u8],
    new_fmt: u32,
    selection: SheetSelection<'_>,
    mode: u32,
) -> Result<serde_json::Value, SturyError> {
    let arena = Arena::new()?;
    let d1 = build_doc(&arena, old_bytes, old_fmt, selection, is_dsv_format(old_fmt))?;
    let d2 = build_doc(&arena, new_bytes, new_fmt, selection, is_dsv_format(new_fmt))?;
    let (mut out_ptr, mut out_len) = (ptr::null_mut(), 0);
    check_err(unsafe { stury_diff(arena.as_ptr(), d1.0, d2.0, mode, &mut out_ptr, &mut out_len) })?;
    unsafe { parse_arena_json(&arena, out_ptr, out_len, "diff") }
}

pub fn convert(bytes: &[u8], from_fmt: u32, to_fmt: u32) -> Result<Vec<u8>, SturyError> {
    let arena = Arena::new()?;
    let budget = SturyBudget::hub_default();
    let (mut out_ptr, mut out_len, mut dropped) = (ptr::null_mut(), 0, 0);
    check_err(unsafe {
        stury_convert(
            arena.as_ptr(),
            bytes.as_ptr(),
            bytes.len(),
            from_fmt,
            to_fmt,
            &budget,
            &mut out_ptr,
            &mut out_len,
            &mut dropped,
        )
    })?;
    unsafe { copy_arena_bytes_checked(&arena, out_ptr, out_len, "convert") }
}

/// Builds a single `stury_doc_t` from binary CBOR/MsgPack bytes and projects it to pretty YAML
/// plus (optionally) a parsed JSON value without parsing the input twice.
pub fn project_binary_yaml_and_json(
    bytes: &[u8],
    fmt: u32,
    include_parsed: bool,
) -> Result<(Vec<u8>, Option<serde_json::Value>), SturyError> {
    let mut arena = Arena::new()?;
    let doc = build_doc(&arena, bytes, fmt, SheetSelection::default(), false)?;

    let yaml_opts = SturyWriteOpts {
        indent: 2,
        ..Default::default()
    };
    let (mut y_ptr, mut y_len, mut dropped) = (ptr::null_mut(), 0, 0);
    check_err(unsafe {
        stury_write_ex(
            arena.as_ptr(),
            doc.0,
            STURY_FORMAT_YAML,
            &yaml_opts,
            &mut y_ptr,
            &mut y_len,
            &mut dropped,
        )
    })?;
    let yaml_bytes = unsafe { copy_arena_bytes_checked(&arena, y_ptr, y_len, "yaml projection") }?;

    let parsed = if include_parsed {
        arena.reset();
        let json_opts = SturyWriteOpts {
            indent: 0,
            ..Default::default()
        };
        let (mut j_ptr, mut j_len, mut j_dropped) = (ptr::null_mut(), 0, 0);
        let j_err = unsafe {
            stury_write_ex(
                arena.as_ptr(),
                doc.0,
                STURY_FORMAT_JSON,
                &json_opts,
                &mut j_ptr,
                &mut j_len,
                &mut j_dropped,
            )
        };
        (j_err.code == STURY_OK)
            .then(|| unsafe { parse_arena_json(&arena, j_ptr, j_len, "json projection") }.ok())
            .flatten()
    } else {
        None
    };

    Ok((yaml_bytes, parsed))
}

#[derive(Debug, Clone, Default)]
pub struct WriteOptions {
    pub compact: bool,
    pub indent: Option<u8>,
    pub tab: bool,
    pub sort_keys: bool,
    pub ascii: bool,
    pub framing: u8,
    pub delim: Option<u8>,
    pub no_header: bool,
    pub crlf: bool,
    pub grow_header: bool,
    pub yaml_dialect: u8,
    pub xml_root: Option<String>,
    pub allow_mixed: bool,
    pub out_sheet: Option<String>,
}

pub fn supports_pretty_default(fmt: u32) -> bool {
    matches!(
        fmt,
        STURY_FORMAT_JSON
            | STURY_FORMAT_JSONC
            | STURY_FORMAT_JSON5
            | STURY_FORMAT_YAML
            | STURY_FORMAT_YAML_MERGE
            | STURY_FORMAT_XML
            | STURY_FORMAT_HTML
            | STURY_FORMAT_HTML_FRAGMENT
            | STURY_FORMAT_HCL
    )
}

pub fn accepts_indent(fmt: u32) -> bool {
    supports_pretty_default(fmt)
        || matches!(
            fmt,
            STURY_FORMAT_TOML_1_0 | STURY_FORMAT_TOML_1_1 | STURY_FORMAT_INI
        )
}

fn accepts_sort_keys(fmt: u32) -> bool {
    !matches!(
        fmt,
        STURY_FORMAT_XML | STURY_FORMAT_HTML | STURY_FORMAT_HTML_FRAGMENT
    )
}

fn accepts_ascii(fmt: u32) -> bool {
    matches!(
        fmt,
        STURY_FORMAT_JSON
            | STURY_FORMAT_JSONC
            | STURY_FORMAT_JSON5
            | STURY_FORMAT_YAML
            | STURY_FORMAT_YAML_MERGE
            | STURY_FORMAT_TOML_1_0
            | STURY_FORMAT_TOML_1_1
            | STURY_FORMAT_XML
            | STURY_FORMAT_HTML
            | STURY_FORMAT_HTML_FRAGMENT
            | STURY_FORMAT_DOTENV
            | STURY_FORMAT_INI
            | STURY_FORMAT_HCL
    )
}

pub fn convert_bytes_ex(
    bytes: &[u8],
    from_fmt: u32,
    to_fmt: u32,
    selection: SheetSelection<'_>,
    infer: bool,
    write_opts: &WriteOptions,
) -> Result<(Vec<u8>, Vec<String>), SturyError> {
    let arena = Arena::new()?;
    let doc = build_doc(&arena, bytes, from_fmt, selection, infer)?;
    let mut raw = SturyWriteOpts::default();

    let is_json = matches!(
        to_fmt,
        STURY_FORMAT_JSON | STURY_FORMAT_JSONC | STURY_FORMAT_JSON5
    );
    let is_dsv = matches!(
        to_fmt,
        STURY_FORMAT_CSV | STURY_FORMAT_TSV | STURY_FORMAT_PLAIN
    );
    let is_yaml = matches!(to_fmt, STURY_FORMAT_YAML | STURY_FORMAT_YAML_MERGE);
    let is_sheet = matches!(to_fmt, STURY_FORMAT_XLSX | STURY_FORMAT_ODS);
    let is_xml = to_fmt == STURY_FORMAT_XML;

    if is_json {
        raw.framing = write_opts.framing;
    }

    if raw.framing == STURY_FRAMING_LINES {
        raw.indent = 0;
    } else if accepts_indent(to_fmt) {
        if write_opts.compact {
            raw.indent = 0;
        } else if write_opts.tab && !is_yaml {
            raw.flags |= STURY_WRITE_TAB;
            raw.indent = 0;
        } else if let Some(ind) = write_opts.indent {
            raw.indent = ind;
        } else if supports_pretty_default(to_fmt) {
            raw.indent = 2;
        }
    }

    if write_opts.sort_keys && accepts_sort_keys(to_fmt) {
        raw.flags |= STURY_WRITE_SORT_KEYS;
    }
    if write_opts.ascii && accepts_ascii(to_fmt) {
        raw.flags |= STURY_WRITE_ASCII;
    }

    if is_dsv {
        if let Some(d) = write_opts.delim {
            raw.delim = d;
        }
        if write_opts.no_header {
            raw.flags |= STURY_WRITE_NO_HEADER;
        }
        if write_opts.crlf {
            raw.flags |= STURY_WRITE_CRLF;
        }
        if write_opts.grow_header {
            raw.flags |= STURY_WRITE_GROW_HEADER;
        }
    }

    if is_yaml {
        raw.yaml_dialect = write_opts.yaml_dialect;
    }

    let xml_root_trimmed = write_opts
        .xml_root
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if is_xml {
        if let Some(root) = xml_root_trimmed {
            raw.xml_root = root.as_ptr() as *const c_char;
            raw.xml_root_len = root.len();
        }
        if write_opts.allow_mixed {
            raw.flags |= STURY_WRITE_ALLOW_MIXED;
        }
    }

    let sheet_trimmed = write_opts
        .out_sheet
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if is_sheet {
        if write_opts.no_header {
            raw.flags |= STURY_WRITE_NO_HEADER;
        }
        if let Some(sh) = sheet_trimmed {
            raw.sheet_name = sh.as_ptr() as *const c_char;
            raw.sheet_name_len = sh.len();
        }
    }

    let (mut out_ptr, mut out_len, mut dropped) = (ptr::null_mut(), 0, 0);
    check_err(unsafe {
        stury_write_ex(
            arena.as_ptr(),
            doc.0,
            to_fmt,
            &raw,
            &mut out_ptr,
            &mut out_len,
            &mut dropped,
        )
    })?;
    Ok((
        unsafe { copy_arena_bytes_checked(&arena, out_ptr, out_len, "write") }?,
        fact_names_from_mask(dropped),
    ))
}

pub fn convert_bytes(
    bytes: &[u8],
    from_fmt: u32,
    to_fmt: u32,
    selection: SheetSelection<'_>,
    infer: bool,
) -> Result<(Vec<u8>, Vec<String>), SturyError> {
    convert_bytes_ex(
        bytes,
        from_fmt,
        to_fmt,
        selection,
        infer,
        &WriteOptions::default(),
    )
}

pub fn schema_check_errors(
    schema_bytes: &[u8],
    schema_lang: u32,
    data_bytes: &[u8],
    data_fmt: u32,
    selection: SheetSelection<'_>,
    infer: bool,
    max_errors: u32,
) -> Result<(bool, Vec<serde_json::Value>), SturyError> {
    let arena = Arena::new()?;
    let mut sc_ptr: *mut SturySchema = ptr::null_mut();
    check_err(unsafe {
        stury_schema_compile_ex(
            arena.as_ptr(),
            schema_bytes.as_ptr(),
            schema_bytes.len(),
            schema_lang,
            &mut sc_ptr,
        )
    })?;
    let sc = SchemaGuard(require_non_null(sc_ptr, "schema")?);

    let opts = make_build_opts(selection, infer);
    let (mut valid, mut err_ptr, mut err_len) = (false, ptr::null_mut(), 0);
    let raw_err = unsafe {
        stury_schema_check_errors(
            arena.as_ptr(),
            sc.0,
            data_bytes.as_ptr(),
            data_bytes.len(),
            data_fmt,
            &opts,
            max_errors,
            &mut valid,
            &mut err_ptr,
            &mut err_len,
        )
    };
    if raw_err.code == STURY_OK || raw_err.code == STURY_ERR_SCHEMA_INVALID {
        let slice = unsafe { arena_slice_checked(&arena, err_ptr, err_len, "schema errors") }?;
        let errs = if slice.is_empty() {
            Vec::new()
        } else {
            serde_json::from_slice(slice).unwrap_or_default()
        };
        return Ok((valid, errs));
    }
    check_err(raw_err)?;
    Ok((valid, Vec::new()))
}

/// Validates each non-empty line of an NDJSON/JSONL file against a compiled schema,
/// remapping each diagnostic's `line` to the 1-based line number in the NDJSON file.
pub fn schema_check_ndjson_errors(
    schema_bytes: &[u8],
    schema_lang: u32,
    data_bytes: &[u8],
    max_errors: u32,
) -> Result<(bool, Vec<serde_json::Value>), SturyError> {
    let arena = Arena::new()?;
    let mut sc_ptr: *mut SturySchema = ptr::null_mut();
    check_err(unsafe {
        stury_schema_compile_ex(
            arena.as_ptr(),
            schema_bytes.as_ptr(),
            schema_bytes.len(),
            schema_lang,
            &mut sc_ptr,
        )
    })?;
    let sc = SchemaGuard(require_non_null(sc_ptr, "schema")?);

    let opts = make_build_opts(SheetSelection::default(), false);
    let cap = if max_errors == 0 {
        200usize
    } else {
        max_errors as usize
    };
    let mut all_valid = true;
    let mut all_errs: Vec<serde_json::Value> = Vec::new();
    let mut record_idx = 0usize;
    let mut line_arena = Arena::new()?;

    let data_bytes = data_bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(data_bytes);
    for (line_idx, raw_line) in data_bytes.split(|&b| b == b'\n').enumerate() {
        let mut line = raw_line;
        while let Some(&b) = line.last() {
            if b == b'\r' || b == b' ' || b == b'\t' {
                line = &line[..line.len() - 1];
            } else {
                break;
            }
        }
        while let Some(&b) = line.first() {
            if b == b' ' || b == b'\t' {
                line = &line[1..];
            } else {
                break;
            }
        }
        if line.is_empty() {
            continue;
        }
        record_idx += 1;
        let file_line = (line_idx + 1) as u64;
        let rem = cap.saturating_sub(all_errs.len());
        if rem == 0 {
            break;
        }
        line_arena.reset();
        let (mut valid, mut err_ptr, mut err_len) = (false, ptr::null_mut(), 0);
        let raw_err = unsafe {
            stury_schema_check_errors(
                line_arena.as_ptr(),
                sc.0,
                line.as_ptr(),
                line.len(),
                STURY_FORMAT_JSON,
                &opts,
                rem as u32,
                &mut valid,
                &mut err_ptr,
                &mut err_len,
            )
        };
        if raw_err.code == STURY_OK || raw_err.code == STURY_ERR_SCHEMA_INVALID {
            if !valid {
                all_valid = false;
            }
            let slice =
                unsafe { arena_slice_checked(&line_arena, err_ptr, err_len, "schema errors") }?;
            if !slice.is_empty()
                && let Ok(mut errs) = serde_json::from_slice::<Vec<serde_json::Value>>(slice)
            {
                for e in &mut errs {
                    if let Some(obj) = e.as_object_mut() {
                        obj.insert("line".into(), serde_json::json!(file_line));
                        obj.insert("record".into(), serde_json::json!(record_idx));
                    }
                }
                all_errs.extend(errs);
            }
        } else if raw_err.code == STURY_ERR_NO_MEMORY || raw_err.code == STURY_ERR_BUDGET {
            check_err(raw_err)?;
        } else {
            all_valid = false;
            let se = check_err(raw_err).unwrap_err();
            all_errs.push(serde_json::json!({
                "path": "/",
                "line": file_line,
                "col": 1,
                "record": record_idx,
                "keyword": "syntax",
                "message": se.message,
            }));
        }
    }
    Ok((all_valid, all_errs))
}

pub fn schema_infer(
    data_bytes: &[u8],
    data_fmt: u32,
    selection: SheetSelection<'_>,
    infer_types: bool,
    target_lang: u32,
) -> Result<String, SturyError> {
    let arena = Arena::new()?;
    let doc = build_doc(&arena, data_bytes, data_fmt, selection, infer_types)?;
    let (mut out_ptr, mut out_len) = (ptr::null_mut(), 0);
    check_err(unsafe {
        stury_schema_infer(arena.as_ptr(), doc.0, target_lang, &mut out_ptr, &mut out_len)
    })?;
    let raw = unsafe { arena_slice_checked(&arena, out_ptr, out_len, "schema infer") }?;
    Ok(String::from_utf8_lossy(raw).into_owned())
}

pub fn schema_diff(
    old_bytes: &[u8],
    new_bytes: &[u8],
    schema_lang: u32,
) -> Result<serde_json::Value, SturyError> {
    let arena = Arena::new()?;
    let (mut s1, mut s2) = (ptr::null_mut(), ptr::null_mut());
    check_err(unsafe {
        stury_schema_compile_ex(
            arena.as_ptr(),
            old_bytes.as_ptr(),
            old_bytes.len(),
            schema_lang,
            &mut s1,
        )
    })?;
    let g1 = SchemaGuard(require_non_null(s1, "old schema")?);
    check_err(unsafe {
        stury_schema_compile_ex(
            arena.as_ptr(),
            new_bytes.as_ptr(),
            new_bytes.len(),
            schema_lang,
            &mut s2,
        )
    })?;
    let g2 = SchemaGuard(require_non_null(s2, "new schema")?);

    let (mut out_ptr, mut out_len) = (ptr::null_mut(), 0);
    check_err(unsafe {
        stury_schema_diff(arena.as_ptr(), g1.0, g2.0, &mut out_ptr, &mut out_len)
    })?;
    unsafe { parse_arena_json(&arena, out_ptr, out_len, "schema diff") }
}

pub enum OverlayOp {
    SetRaw { pointer: String, raw_json: String },
    SetJson { pointer: String, json: String },
    SetString { pointer: String, val: String },
    SetInt { pointer: String, val: i64 },
    Del { pointer: String },
}

pub fn overlay_apply_and_commit(
    src_bytes: &[u8],
    fmt: u32,
    selection: SheetSelection<'_>,
    infer: bool,
    ops: &[OverlayOp],
    jq_expr: Option<&str>,
    commit_flags: u32,
) -> Result<(Vec<u8>, Vec<String>), SturyError> {
    let arena = Arena::new()?;
    let doc = build_doc(&arena, src_bytes, fmt, selection, infer)?;
    let mut ov_ptr: *mut SturyOverlay = ptr::null_mut();
    check_err(unsafe { stury_overlay_new(arena.as_ptr(), doc.0, &mut ov_ptr) })?;
    let ov = OverlayGuard(require_non_null(ov_ptr, "overlay")?);

    for op in ops {
        let raw = match op {
            OverlayOp::SetRaw { pointer, raw_json } => unsafe {
                stury_overlay_set_raw(
                    arena.as_ptr(),
                    ov.0,
                    pointer.as_ptr() as *const c_char,
                    pointer.len(),
                    raw_json.as_ptr(),
                    raw_json.len(),
                )
            },
            OverlayOp::SetJson { pointer, json } => unsafe {
                stury_overlay_set_json(
                    arena.as_ptr(),
                    ov.0,
                    pointer.as_ptr() as *const c_char,
                    pointer.len(),
                    json.as_ptr(),
                    json.len(),
                )
            },
            OverlayOp::SetString { pointer, val } => unsafe {
                stury_overlay_set_string(
                    arena.as_ptr(),
                    ov.0,
                    pointer.as_ptr() as *const c_char,
                    pointer.len(),
                    val.as_ptr() as *const c_char,
                    val.len(),
                )
            },
            OverlayOp::SetInt { pointer, val } => unsafe {
                stury_overlay_set_int(
                    arena.as_ptr(),
                    ov.0,
                    pointer.as_ptr() as *const c_char,
                    pointer.len(),
                    *val,
                )
            },
            OverlayOp::Del { pointer } => unsafe {
                stury_overlay_del_path(
                    arena.as_ptr(),
                    ov.0,
                    pointer.as_ptr() as *const c_char,
                    pointer.len(),
                )
            },
        };
        check_err(raw)?;
    }

    if let Some(expr) = jq_expr
        && !expr.trim().is_empty()
    {
        let mut jp_ptr: *mut SturyJq = ptr::null_mut();
        check_err(unsafe {
            stury_jq_compile(
                arena.as_ptr(),
                expr.as_ptr() as *const c_char,
                expr.len(),
                &mut jp_ptr,
            )
        })?;
        let jp = JqGuard(require_non_null(jp_ptr, "jq program")?);
        let budget = SturyBudget::hub_default();
        check_err(unsafe { stury_overlay_apply_jq(arena.as_ptr(), ov.0, jp.0, &budget) })?;
    }

    let (mut out_ptr, mut out_len, mut dropped) = (ptr::null_mut(), 0, 0);
    check_err(unsafe {
        stury_overlay_commit_ex(
            arena.as_ptr(),
            ov.0,
            STURY_FORMAT_UNKNOWN,
            commit_flags,
            &mut out_ptr,
            &mut out_len,
            &mut dropped,
        )
    })?;
    Ok((
        unsafe { copy_arena_bytes_checked(&arena, out_ptr, out_len, "overlay commit") }?,
        fact_names_from_mask(dropped),
    ))
}

// ---- Query evaluation with panic-safe callbacks & bounded sandboxed resolution

struct EmitCollector {
    rows: Vec<serde_json::Value>,
    limit: usize,
    total_bytes: usize,
    truncated: bool,
}

impl EmitCollector {
    fn new(limit: usize) -> Self {
        Self {
            rows: Vec::new(),
            limit,
            total_bytes: 0,
            truncated: false,
        }
    }
}

unsafe extern "C" fn collect_emit_cb(ctx: *mut c_void, bytes: *const u8, len: usize) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if ctx.is_null() {
            return false;
        }
        let col = unsafe { &mut *(ctx as *mut EmitCollector) };
        if (col.limit > 0 && col.rows.len() >= col.limit)
            || col.total_bytes.saturating_add(len) > MAX_EMIT_BYTES
        {
            col.truncated = true;
            return false;
        }
        let slice = if bytes.is_null() || len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(bytes, len) }
        };
        col.total_bytes += len;
        let val = serde_json::from_slice(slice).unwrap_or_else(|_| {
            serde_json::Value::String(String::from_utf8_lossy(slice).into_owned())
        });
        col.rows.push(val);
        true
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn collect_jp_emit_cb(
    ctx: *mut c_void,
    bytes: *const u8,
    len: usize,
    _norm_path: *const c_char,
    _norm_path_len: usize,
) -> bool {
    unsafe { collect_emit_cb(ctx, bytes, len) }
}

pub type SourceResolver<'a> = &'a (dyn Fn(&str) -> Option<(PathBuf, Arc<[u8]>, u32)> + Sync);

struct ResolveBridge<'a> {
    resolver: SourceResolver<'a>,
    /// Deduplicated zero-copy buffers keyed by canonical path, kept alive for the eval call.
    pinned: HashMap<PathBuf, (Arc<[u8]>, u32)>,
    total_bytes: usize,
}

impl<'a> ResolveBridge<'a> {
    fn new(resolver: SourceResolver<'a>) -> Self {
        Self {
            resolver,
            pinned: HashMap::new(),
            total_bytes: 0,
        }
    }
}

unsafe extern "C" fn resolve_source_cb(
    ctx: *mut c_void,
    name: *const c_char,
    name_len: usize,
    out_bytes: *mut *const u8,
    out_len: *mut usize,
    out_fmt: *mut u32,
    out_build_opts: *mut SturyBuildOpts,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if ctx.is_null()
            || name.is_null()
            || name_len == 0
            || out_bytes.is_null()
            || out_len.is_null()
            || out_fmt.is_null()
        {
            return false;
        }
        let bridge = unsafe { &mut *(ctx as *mut ResolveBridge<'_>) };
        let name_bytes = unsafe { std::slice::from_raw_parts(name as *const u8, name_len) };
        let Ok(name_str) = std::str::from_utf8(name_bytes) else {
            return false;
        };
        let Some((canon, data, fmt)) = (bridge.resolver)(name_str) else {
            return false;
        };

        let (ptr, len, eff_fmt) = if let Some((existing, efmt)) = bridge.pinned.get(&canon) {
            (existing.as_ptr(), existing.len(), *efmt)
        } else {
            if bridge.total_bytes.saturating_add(data.len()) > MAX_RESOLVED_BYTES {
                return false;
            }
            bridge.total_bytes += data.len();
            let ptr = data.as_ptr();
            let len = data.len();
            bridge.pinned.insert(canon, (data, fmt));
            (ptr, len, fmt)
        };

        unsafe {
            *out_bytes = ptr;
            *out_len = len;
            *out_fmt = eff_fmt;
            if !out_build_opts.is_null() {
                (*out_build_opts).struct_size = std::mem::size_of::<SturyBuildOpts>() as u32;
                (*out_build_opts).budget = SturyBudget::hub_default();
                if is_dsv_format(eff_fmt) {
                    (*out_build_opts).flags = STURY_BUILD_INFER_TYPES;
                }
            }
        }
        true
    }))
    .unwrap_or(false)
}

fn make_eval_opts(
    bridge: &mut ResolveBridge<'_>,
    primary_opts: &SturyBuildOpts,
    eval_flags: u32,
) -> SturyEvalOpts {
    SturyEvalOpts {
        struct_size: std::mem::size_of::<SturyEvalOpts>() as u32,
        flags: eval_flags,
        budget: SturyBudget::hub_default(),
        resolve: Some(resolve_source_cb),
        resolve_ctx: (bridge as *mut ResolveBridge<'_>).cast(),
        primary_opts,
    }
}

pub struct QueryOutput {
    pub rows: Vec<serde_json::Value>,
    pub truncated: bool,
}

fn finish_query(raw_err: SturyErrRaw, col: EmitCollector) -> Result<QueryOutput, SturyError> {
    if raw_err.code == STURY_ERR_STOPPED && col.truncated {
        return Ok(QueryOutput {
            rows: col.rows,
            truncated: true,
        });
    }
    check_err(raw_err)?;
    Ok(QueryOutput {
        rows: col.rows,
        truncated: col.truncated,
    })
}

pub fn eval_sql(
    expr: &str,
    primary_bytes: Option<&[u8]>,
    primary_fmt: u32,
    selection: SheetSelection<'_>,
    limit: usize,
    eval_flags: u32,
    resolver: SourceResolver<'_>,
) -> Result<QueryOutput, SturyError> {
    let arena = Arena::new()?;
    let mut prog: *mut SturySql = ptr::null_mut();
    check_err(unsafe {
        stury_sql_compile(
            arena.as_ptr(),
            expr.as_ptr() as *const c_char,
            expr.len(),
            &mut prog,
        )
    })?;
    let prog = SqlGuard(require_non_null(prog, "sql program")?);

    let mut bridge = ResolveBridge::new(resolver);
    let primary_opts = make_build_opts(selection, is_dsv_format(primary_fmt));
    let eval_opts = make_eval_opts(&mut bridge, &primary_opts, eval_flags);
    let mut col = EmitCollector::new(limit);
    let (src_ptr, src_len) = primary_bytes.map_or((ptr::null(), 0), |b| (b.as_ptr(), b.len()));
    let raw_err = unsafe {
        stury_sql_eval_ex(
            arena.as_ptr(),
            prog.0,
            src_ptr,
            src_len,
            primary_fmt,
            &eval_opts,
            Some(collect_emit_cb),
            (&mut col as *mut EmitCollector).cast(),
        )
    };
    finish_query(raw_err, col)
}

pub fn eval_jq(
    expr: &str,
    src_bytes: &[u8],
    fmt: u32,
    selection: SheetSelection<'_>,
    limit: usize,
    eval_flags: u32,
    resolver: SourceResolver<'_>,
) -> Result<QueryOutput, SturyError> {
    let arena = Arena::new()?;
    let mut prog: *mut SturyJq = ptr::null_mut();
    check_err(unsafe {
        stury_jq_compile(
            arena.as_ptr(),
            expr.as_ptr() as *const c_char,
            expr.len(),
            &mut prog,
        )
    })?;
    let prog = JqGuard(require_non_null(prog, "jq program")?);

    let mut bridge = ResolveBridge::new(resolver);
    let primary_opts = make_build_opts(selection, is_dsv_format(fmt));
    let eval_opts = make_eval_opts(&mut bridge, &primary_opts, eval_flags);
    let mut col = EmitCollector::new(limit);
    let raw_err = unsafe {
        stury_jq_eval_ex(
            arena.as_ptr(),
            prog.0,
            src_bytes.as_ptr(),
            src_bytes.len(),
            fmt,
            &eval_opts,
            Some(collect_emit_cb),
            (&mut col as *mut EmitCollector).cast(),
        )
    };
    finish_query(raw_err, col)
}

pub fn eval_jsonpath(
    expr: &str,
    src_bytes: &[u8],
    fmt: u32,
    limit: usize,
) -> Result<QueryOutput, SturyError> {
    let arena = Arena::new()?;
    let mut prog: *mut SturyJsonpath = ptr::null_mut();
    check_err(unsafe {
        stury_jsonpath_compile(
            arena.as_ptr(),
            expr.as_ptr() as *const c_char,
            expr.len(),
            &mut prog,
        )
    })?;
    let prog = JsonpathGuard(require_non_null(prog, "jsonpath program")?);

    let budget = SturyBudget::hub_default();
    let mut col = EmitCollector::new(limit);
    let raw_err = unsafe {
        stury_jsonpath_eval(
            arena.as_ptr(),
            prog.0,
            src_bytes.as_ptr(),
            src_bytes.len(),
            fmt,
            &budget,
            false,
            Some(collect_jp_emit_cb),
            (&mut col as *mut EmitCollector).cast(),
        )
    };
    finish_query(raw_err, col)
}

pub fn eval_xpath(
    expr: &str,
    src_bytes: &[u8],
    fmt: u32,
    limit: usize,
) -> Result<QueryOutput, SturyError> {
    let arena = Arena::new()?;
    let mut prog: *mut SturyXpath = ptr::null_mut();
    check_err(unsafe {
        stury_xpath_compile(
            arena.as_ptr(),
            expr.as_ptr() as *const c_char,
            expr.len(),
            &mut prog,
        )
    })?;
    let prog = XpathGuard(require_non_null(prog, "xpath program")?);

    let budget = SturyBudget::hub_default();
    let mut col = EmitCollector::new(limit);
    let raw_err = unsafe {
        stury_xpath_eval(
            arena.as_ptr(),
            prog.0,
            src_bytes.as_ptr(),
            src_bytes.len(),
            fmt,
            &budget,
            Some(collect_emit_cb),
            (&mut col as *mut EmitCollector).cast(),
        )
    };
    finish_query(raw_err, col)
}
