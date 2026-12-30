//! Sound self-owning parsed document (`stury_doc_t`) and versioned opaque cursor (`StuCursorV1`).

use std::ffi::c_char;
use std::mem::{ManuallyDrop, size_of};
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use stury::host::{InlineExecutor, NeverCancel};
use stury::model::columnar::{ColumnVector, LogicalType, OwnedBatch, TimezoneTable};
use stury::model::cst::{CstTree, SourceBuf};
use stury::model::{Node, NodeKind, NodeRole, TreeTape, node_flags};
use stury::ops::query::{BatchTableSource, TableSource};
use stury::{FormatId, WriteOptions};

use crate::arrow::export::export_batch;
use crate::arrow::import::import_batch_with_tz;
use crate::arrow::stream::stream_from_batches;
use crate::arrow::{ArrowArray, ArrowArrayStream, ArrowSchema};
use crate::bytes::{check_out_ptr, req_bytes, req_str, write_out};
use crate::error::{FfiError, PoisonableHandle, STURY_ERR_SYNTAX, SturyErr};
use crate::ops::{resolve_format, serialize_batches_to_format};
use crate::{STURY_ABI_VERSION, ffi_free_fn, ffi_guard, impl_poisonable};

/// Node kind discriminant exposed by [`stury_cursor_kind`] (never exposes internal `Node` packing).
pub type SturyNodeKind = u32;

pub const STURY_KIND_INVALID: SturyNodeKind = 0;
pub const STURY_KIND_NULL: SturyNodeKind = 1;
pub const STURY_KIND_BOOL: SturyNodeKind = 2;
pub const STURY_KIND_INT: SturyNodeKind = 3;
pub const STURY_KIND_UINT: SturyNodeKind = 4;
pub const STURY_KIND_FLOAT: SturyNodeKind = 5;
pub const STURY_KIND_STRING: SturyNodeKind = 6;
pub const STURY_KIND_BYTES: SturyNodeKind = 7;
pub const STURY_KIND_ARRAY: SturyNodeKind = 8;
pub const STURY_KIND_OBJECT: SturyNodeKind = 9;
pub const STURY_KIND_ELEMENT: SturyNodeKind = 10;
pub const STURY_KIND_TEXT: SturyNodeKind = 11;
pub const STURY_KIND_DOCUMENT: SturyNodeKind = 12;

/// Heap-owned backing storage kept behind a raw pointer so moving [`OwnedTape`] never retags
/// the referenced allocation under Stacked Borrows / Tree Borrows.
enum TapeBacking {
    Bytes(*mut [u8]),
    Cst(*mut CstTree),
}

/// Self-owning parsed [`TreeTape`] holding a heap-allocated immutable backing buffer (or CST) and
/// a [`ManuallyDrop<TreeTape<'static>>`] dropped strictly before the backing storage is reclaimed.
pub struct OwnedTape {
    tape: ManuallyDrop<TreeTape<'static>>,
    backing: TapeBacking,
    facts_mask: u32,
}

// SAFETY: `TreeTape<'static>`, `[u8]`, and `CstTree` are `Send + Sync`, and `backing` points to
// exclusively owned immutable heap data never mutated after construction until `OwnedTape::drop`.
unsafe impl Send for OwnedTape {}
// SAFETY: `backing` is strictly read-only while shared through `&OwnedTape`.
unsafe impl Sync for OwnedTape {}

impl Drop for OwnedTape {
    fn drop(&mut self) {
        // SAFETY: `self.tape` is dropped strictly before `self.backing` is freed, ensuring no
        // borrowed reference into the backing storage survives deallocation.
        unsafe {
            ManuallyDrop::drop(&mut self.tape);
            match self.backing {
                TapeBacking::Bytes(p) => drop(Box::from_raw(p)),
                TapeBacking::Cst(p) => drop(Box::from_raw(p)),
            }
        }
    }
}

struct RawBoxGuard<T: ?Sized>(Option<*mut T>);
impl<T: ?Sized> Drop for RawBoxGuard<T> {
    fn drop(&mut self) {
        if let Some(raw) = self.0.take() {
            // SAFETY: Only runs if parsing/projection fails before ownership transfers to `OwnedTape`.
            unsafe { drop(Box::from_raw(raw)) };
        }
    }
}

impl OwnedTape {
    fn from_owned_tape(tape: TreeTape<'static>, facts_mask: u32) -> Self {
        let empty: Box<[u8]> = Vec::new().into_boxed_slice();
        Self {
            tape: ManuallyDrop::new(tape),
            backing: TapeBacking::Bytes(Box::into_raw(empty)),
            facts_mask,
        }
    }

    fn from_bytes<F>(bytes: Vec<u8>, parse_fn: F) -> Result<Self, FfiError>
    where
        F: FnOnce(&'static [u8]) -> Result<(TreeTape<'static>, u32), FfiError>,
    {
        let raw_src: *mut [u8] = Box::into_raw(bytes.into_boxed_slice());
        let mut guard = RawBoxGuard(Some(raw_src));
        // SAFETY: `raw_src` remains immutable and live until `OwnedTape::drop` drops `tape` first.
        let (tape, facts_mask) = parse_fn(unsafe { &*raw_src })?;
        guard.0 = None;
        Ok(Self {
            tape: ManuallyDrop::new(tape),
            backing: TapeBacking::Bytes(raw_src),
            facts_mask,
        })
    }

    fn from_cst<F>(tree: CstTree, project_fn: F) -> Result<Self, FfiError>
    where
        F: FnOnce(&'static CstTree) -> Result<(TreeTape<'static>, u32), FfiError>,
    {
        let raw_cst: *mut CstTree = Box::into_raw(Box::new(tree));
        let mut guard = RawBoxGuard(Some(raw_cst));
        // SAFETY: `raw_cst` remains immutable and live until `OwnedTape::drop` drops `tape` first.
        let (tape, facts_mask) = project_fn(unsafe { &*raw_cst })?;
        guard.0 = None;
        Ok(Self {
            tape: ManuallyDrop::new(tape),
            backing: TapeBacking::Cst(raw_cst),
            facts_mask,
        })
    }

    /// Parses `input` in `fmt` into an [`OwnedTape`], using direct native tape construction for
    /// all tree formats to preserve binary bytes, exact `u64`, and markup facts without JSON loss.
    pub fn parse(input: &[u8], fmt: FormatId) -> Result<Self, FfiError> {
        let syn = |e: &dyn std::fmt::Display| FfiError::new(STURY_ERR_SYNTAX, e.to_string());
        let src_buf = || {
            SourceBuf::from_encoded(input, SourceBuf::detect_encoding(input)).map_err(|e| syn(&e))
        };
        macro_rules! cst_tape {
            ($parse:expr, $project:expr) => {{
                let tree = ($parse)(src_buf()?)?;
                Self::from_cst(tree, |t| {
                    ($project)(t)
                        .map(|(tape, facts, _)| (tape, facts.map_or(0, |f| f.mask().bits())))
                        .map_err(FfiError::from)
                })
            }};
        }
        macro_rules! bytes_tape {
            ($f:expr) => {
                Self::from_bytes(input.to_vec(), |s| ($f)(s).map_err(|e| syn(&e)))
            };
        }
        match fmt {
            FormatId::Json => bytes_tape!(|s| stury::formats::json::build(s).map(|t| (t, 0))),
            FormatId::Yaml => cst_tape!(
                stury::formats::yaml::cst::parse_yaml_cst,
                stury::formats::yaml::cst::project_yaml_tape
            ),
            FormatId::Toml => {
                bytes_tape!(|s| stury::formats::toml::parse_toml_tape(s).map(|t| (t, 0)))
            }
            FormatId::Xml => bytes_tape!(|s| stury::formats::xml::parse_xml_to_tape(s)
                .map(|(t, f)| (t, f.map_or(0, |x| x.mask().bits())))),
            FormatId::Html => bytes_tape!(|s| stury::formats::html::parse_html(s)
                .map(|(t, f)| (t, f.map_or(0, |x| x.mask().bits())))),
            FormatId::Markdown => bytes_tape!(|s| stury::formats::markdown::parse_markdown(s)
                .map(|(t, f)| (t, f.map_or(0, |x| x.mask().bits())))),
            FormatId::Cbor => bytes_tape!(
                |s| stury::formats::cbor::parse(s).map(|d| (d.tape, d.facts.mask().bits()))
            ),
            FormatId::MsgPack => bytes_tape!(
                |s| stury::formats::msgpack::parse(s).map(|d| (d.tape, d.facts.mask().bits()))
            ),
            FormatId::Jsonc | FormatId::Json5 => {
                let d = stury::formats::json::cst::JsonDialect::from_format_id(fmt)
                    .ok_or_else(|| FfiError::unsupported("unsupported JSON dialect"))?;
                cst_tape!(
                    |b| stury::formats::json::cst::parse_json_cst(b, d),
                    stury::formats::json::cst::project_json_tape
                )
            }
            FormatId::Ini => cst_tape!(
                stury::formats::ini::parse_ini_cst,
                stury::formats::ini::project_ini_tape
            ),
            FormatId::Dotenv => cst_tape!(
                stury::formats::dotenv::parse_dotenv_cst,
                stury::formats::dotenv::project_dotenv_tape
            ),
            FormatId::Hcl => cst_tape!(
                stury::formats::hcl::parse_hcl_cst,
                stury::formats::hcl::project_hcl_tape
            ),
            FormatId::Properties => cst_tape!(
                stury::formats::properties::parse_properties_cst,
                stury::formats::properties::project_properties_tape
            ),
            FormatId::Lua => cst_tape!(
                stury::formats::lua::parse_lua_cst,
                stury::formats::lua::project_lua_tape
            ),
            FormatId::Xlsx | FormatId::Ods => {
                let r = stury::formats::sheet::SheetReader::open(input).map_err(|e| syn(&e))?;
                let is_xlsx = r.format() == stury::formats::sheet::SheetFormat::Xlsx;
                if (fmt == FormatId::Xlsx) != is_xlsx {
                    return Err(syn(&"spreadsheet container mismatch"));
                }
                let tape = r
                    .to_tree_tape(&stury::formats::sheet::SheetReadOptions::default())
                    .map_err(|e| syn(&e))?;
                Ok(Self::from_owned_tape(tape, 0))
            }
            FormatId::Ndjson | FormatId::Rfc7464 => {
                let tape = stury::formats::dispatch::parse_json_stream_tape(
                    input,
                    fmt,
                    &stury::formats::dispatch::ReadOptions::default(),
                )
                .map_err(|e| syn(&e))?;
                Ok(Self::from_owned_tape(tape, 0))
            }
            FormatId::Protobuf => {
                bytes_tape!(|s| stury::formats::protobuf::parse_wire(s).map(|t| (t, 0)))
            }
            FormatId::Textproto => cst_tape!(
                stury::formats::protobuf::parse_textproto_cst,
                stury::formats::protobuf::project_textproto_tape
            ),
            FormatId::Sqlite => {
                let tape = stury::formats::sqlite::parse_sqlite_tape(
                    input,
                    None,
                    &stury::host::NeverCancel,
                )
                .map_err(stury::model::SourceError::from)?;
                Ok(Self::from_owned_tape(tape, 0))
            }
            other => {
                let mut wo = WriteOptions::default();
                wo.compact = true;
                let json = stury::convert(input, other, FormatId::Json, &wo)?;
                Self::from_bytes(json, |s| {
                    stury::formats::json::build(s)
                        .map(|t| (t, 0))
                        .map_err(|e| syn(&e))
                })
            }
        }
    }

    #[inline]
    pub fn tape(&self) -> &TreeTape<'static> {
        &self.tape
    }

    #[inline]
    pub fn facts_mask(&self) -> u32 {
        self.facts_mask
    }
}

/// Opaque parsed document handle (`stury_doc_t`), immutable and safe to share across threads.
pub struct SturyDoc {
    inner: Arc<OwnedTape>,
    poisoned: AtomicBool,
}
impl_poisonable!(SturyDoc);

/// Opaque versioned document cursor (`StuCursorV1` / `stury_cursor_t`).
#[repr(C)]
pub struct StuCursorV1 {
    /// Struct byte size (`size_of::<StuCursorV1>()`).
    pub size: u32,
    /// ABI version (`STURY_ABI_VERSION`).
    pub version: u32,
    doc: Arc<OwnedTape>,
    idx: usize,
    parent_end: usize,
    is_object_val: bool,
    decoded_scratch: Vec<u8>,
    poisoned: AtomicBool,
}

impl_poisonable!(StuCursorV1);

impl StuCursorV1 {
    fn new(doc: Arc<OwnedTape>, idx: usize, parent_end: usize, is_object_val: bool) -> Self {
        Self {
            size: size_of::<Self>() as u32,
            version: STURY_ABI_VERSION,
            doc,
            idx,
            parent_end,
            is_object_val,
            decoded_scratch: Vec::new(),
            poisoned: AtomicBool::new(false),
        }
    }

    #[inline]
    fn tape(&self) -> &TreeTape<'static> {
        self.doc.tape()
    }

    #[inline]
    fn current_node(&self) -> Option<Node> {
        self.tape().nodes().get(self.idx).copied()
    }
}

fn classify_node(tape: &TreeTape<'_>, node: Node) -> SturyNodeKind {
    match node.kind() {
        Some(NodeKind::Null) => STURY_KIND_NULL,
        Some(NodeKind::False | NodeKind::True) => STURY_KIND_BOOL,
        Some(NodeKind::Int | NodeKind::Date32 | NodeKind::Timestamp64 | NodeKind::Decimal64) => {
            STURY_KIND_INT
        }
        Some(NodeKind::Uint) => STURY_KIND_UINT,
        Some(NodeKind::Float) => STURY_KIND_FLOAT,
        Some(NodeKind::Number) => {
            if (node.flags() & node_flags::HAS_FRAC_OR_EXP) != 0 {
                STURY_KIND_FLOAT
            } else if let Some(raw) = tape
                .raw_bytes(node)
                .and_then(|b| std::str::from_utf8(b).ok())
            {
                if raw.parse::<i64>().is_ok() {
                    STURY_KIND_INT
                } else if raw.parse::<u64>().is_ok() {
                    STURY_KIND_UINT
                } else {
                    STURY_KIND_FLOAT
                }
            } else {
                STURY_KIND_FLOAT
            }
        }
        Some(NodeKind::String | NodeKind::Attr) => STURY_KIND_STRING,
        Some(NodeKind::Bytes) => STURY_KIND_BYTES,
        Some(NodeKind::Array) => STURY_KIND_ARRAY,
        Some(NodeKind::Object) => STURY_KIND_OBJECT,
        Some(NodeKind::Element) => STURY_KIND_ELEMENT,
        Some(NodeKind::Text | NodeKind::Comment | NodeKind::Pi | NodeKind::Doctype) => {
            STURY_KIND_TEXT
        }
        Some(NodeKind::Document) => STURY_KIND_DOCUMENT,
        None => STURY_KIND_INVALID,
    }
}

/// Parses `data[..len]` in `fmt` (or auto-sniffs when `fmt == STURY_FORMAT_UNKNOWN`) into an
/// owned immutable `stury_doc_t` freed with [`stury_doc_free`].
///
/// # Safety
/// `data` must point to `len` readable bytes; `out_doc` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_doc_parse(
    data: *const u8,
    len: usize,
    fmt: u32,
    out_doc: *mut *mut SturyDoc,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_doc, "out_doc")?;
        // SAFETY: Caller guarantees `data` is readable for `len` bytes.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let format = resolve_format(bytes, fmt)?;
        let owned = OwnedTape::parse(bytes, format)?;
        if owned.tape().nodes().is_empty() {
            return Err(FfiError::syntax("parsed document has no root node"));
        }
        let doc = Box::new(SturyDoc {
            inner: Arc::new(owned),
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_doc` was validated non-NULL above.
        unsafe { write_out(out_doc, Box::into_raw(doc), "out_doc") }
    })
}

ffi_free_fn!(
    /// Frees a `stury_doc_t` created by [`stury_doc_parse`]. NULL-safe.
    /// # Safety
    /// `ptr` must be NULL or returned by `stury_doc_parse`, freed at most once.
    stury_doc_free,
    SturyDoc
);

macro_rules! doc_getter {
    ($f:ident -> $r:ty = |$d:ident| $e:expr) => {
        /// # Safety
        /// `doc` must be NULL or a valid live `stury_doc_t` pointer.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(doc: *const SturyDoc) -> $r {
            ffi_guard!(ret: 0, {
                // SAFETY: Caller guarantees non-NULL `doc` is a valid live `SturyDoc`.
                (!doc.is_null()).then(|| unsafe { &*doc }).filter(|d| !d.is_poisoned()).map_or(0, |$d| $e)
            })
        }
    };
}
doc_getter!(stury_doc_facts -> u32 = |d| d.inner.facts_mask());
doc_getter!(stury_doc_node_count -> usize = |d| d.inner.tape().nodes().len());

type DocBatches = (Vec<String>, Vec<LogicalType>, Vec<OwnedBatch>);

fn doc_to_batches(tape: &TreeTape<'_>) -> Result<DocBatches, FfiError> {
    let src = BatchTableSource::from_tree_tape(tape).map_err(|e| FfiError::query(e.to_string()))?;
    let (names, types) = src
        .table_schema()
        .columns
        .into_iter()
        .map(|c| (c.name, c.logical_type))
        .unzip();
    let batches = src
        .scan(None, &[], &InlineExecutor, &NeverCancel)
        .map_err(|e| FfiError::query(e.to_string()))?;
    Ok((names, types, batches))
}

macro_rules! doc_arrow_fns {
    ($($f:ident($($a:ident: $t:ty),*) => |$d:ident| $b:expr;)*) => {$(
        /// # Safety
        /// `doc` and output pointers must be valid non-NULL pointers.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(doc: *const SturyDoc $(, $a: $t)*) -> SturyErr {
            ffi_guard!(ref doc, |$d| { $b })
        }
    )*};
}
doc_arrow_fns! {
    stury_doc_export_arrow(out_schema: *mut ArrowSchema, out_array: *mut ArrowArray) => |d| {
        check_out_ptr(out_schema, "out_schema")?;
        check_out_ptr(out_array, "out_array")?;
        let (names, types, mut batches) = doc_to_batches(d.inner.tape())?;
        let batch = if batches.len() == 1 { batches.pop().expect("1") } else {
            let total: usize = batches.iter().map(OwnedBatch::len).sum();
            let cols = types.iter().enumerate().map(|(ci, ty)| {
                let vals: Vec<_> = batches.iter().flat_map(|b| (0..b.len()).map(|r| b.columns[ci].slice_row_typed_scalar(b.sel.as_ref().map_or(r, |s| s[r] as usize)))).collect();
                ColumnVector::try_from_scalars(ty.clone(), &vals).ok_or_else(|| FfiError::query("failed to build Arrow col"))
            }).collect::<Result<Vec<_>, _>>()?;
            OwnedBatch::dense(cols, total, 0)
        };
        let (schema, array) = export_batch(&names, batch)?;
        // SAFETY: `out_schema` and `out_array` validated non-NULL above.
        unsafe { write_out(out_schema, schema, "out_schema")?; write_out(out_array, array, "out_array") }
    };
    stury_doc_export_arrow_stream(out_stream: *mut ArrowArrayStream) => |d| {
        check_out_ptr(out_stream, "out_stream")?;
        let (names, types, batches) = doc_to_batches(d.inner.tape())?;
        // SAFETY: `out_stream` validated non-NULL above.
        unsafe { write_out(out_stream, stream_from_batches(names, types, batches)?, "out_stream") }
    };
}

/// # Safety
/// `schema`, `array`, and `out_doc` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_doc_from_arrow(
    schema: *const ArrowSchema,
    array: *const ArrowArray,
    out_doc: *mut *mut SturyDoc,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_doc, "out_doc")?;
        if schema.is_null() || array.is_null() {
            return Err(FfiError::invalid_arg("NULL schema/array"));
        }
        let mut tz = TimezoneTable::new();
        // SAFETY: Caller guarantees non-NULL `schema` and `array` conform to Arrow C Data spec.
        let (names, batch) = unsafe { import_batch_with_tz(&*schema, &*array, &mut tz)? };
        let types: Vec<_> = batch
            .columns
            .iter()
            .map(|c| c.logical_type.clone())
            .collect();
        let mut wo = WriteOptions::default();
        wo.compact = true;
        let json = serialize_batches_to_format(
            &names,
            &types,
            std::slice::from_ref(&batch),
            FormatId::Json,
            wo,
            Some(tz),
        )?;
        let doc = Box::new(SturyDoc {
            inner: Arc::new(OwnedTape::parse(&json, FormatId::Json)?),
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_doc` validated non-NULL above.
        unsafe { write_out(out_doc, Box::into_raw(doc), "out_doc") }
    })
}

/// Creates a versioned [`StuCursorV1`] positioned at the root node of `doc`.
///
/// # Safety
/// `doc` must be a valid `stury_doc_t` pointer; `out_cursor` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_root(
    doc: *const SturyDoc,
    out_cursor: *mut *mut StuCursorV1,
) -> SturyErr {
    ffi_guard!(ref doc, |d| {
        check_out_ptr(out_cursor, "out_cursor")?;
        let end = d.inner.tape().nodes().len();
        let cur = Box::new(StuCursorV1::new(Arc::clone(&d.inner), 0, end, false));
        // SAFETY: `out_cursor` was validated non-NULL above.
        unsafe { write_out(out_cursor, Box::into_raw(cur), "out_cursor") }
    })
}

/// Returns the [`SturyNodeKind`] at the cursor's current node, or `STURY_KIND_INVALID` on NULL/poisoned.
///
/// # Safety
/// `cur` must be NULL or a valid live `StuCursorV1` pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_kind(cur: *const StuCursorV1) -> SturyNodeKind {
    ffi_guard!(ret: STURY_KIND_INVALID, {
        if cur.is_null() {
            return STURY_KIND_INVALID;
        }
        // SAFETY: Caller guarantees non-NULL `cur` is a valid live `StuCursorV1`.
        let c = unsafe { &*cur };
        if c.is_poisoned() {
            return STURY_KIND_INVALID;
        }
        c.current_node()
            .map_or(STURY_KIND_INVALID, |n| classify_node(c.tape(), n))
    })
}

/// Reads a boolean value at `cur`.
///
/// # Safety
/// `cur` and `out` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_bool(cur: *const StuCursorV1, out: *mut bool) -> SturyErr {
    ffi_guard!(ref cur, |c| {
        check_out_ptr(out, "out")?;
        let node = c
            .current_node()
            .ok_or_else(|| FfiError::not_found("cursor out of bounds"))?;
        let val = match node.kind() {
            Some(NodeKind::True) => true,
            Some(NodeKind::False) => false,
            _ => return Err(FfiError::type_mismatch("cursor node is not a boolean")),
        };
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, val, "out") }
    })
}

/// Reads a signed 64-bit integer value at `cur`.
///
/// # Safety
/// `cur` and `out` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_i64(cur: *const StuCursorV1, out: *mut i64) -> SturyErr {
    ffi_guard!(ref cur, |c| {
        check_out_ptr(out, "out")?;
        let node = c
            .current_node()
            .ok_or_else(|| FfiError::not_found("cursor out of bounds"))?;
        let val = match node.kind() {
            Some(NodeKind::Int | NodeKind::Timestamp64 | NodeKind::Decimal64) => node.lo() as i64,
            Some(NodeKind::Date32) => i64::from(node.lo() as i32),
            Some(NodeKind::Uint) => i64::try_from(node.lo())
                .map_err(|_| FfiError::type_mismatch("unsigned integer overflows i64"))?,
            Some(NodeKind::Number) => {
                let raw = c
                    .tape()
                    .raw_bytes(node)
                    .and_then(|b| std::str::from_utf8(b).ok())
                    .ok_or_else(|| FfiError::type_mismatch("invalid number span"))?;
                raw.parse::<i64>()
                    .map_err(|_| FfiError::type_mismatch("number is not a signed 64-bit integer"))?
            }
            _ => return Err(FfiError::type_mismatch("cursor node is not an integer")),
        };
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, val, "out") }
    })
}

/// Reads an IEEE-754 `double` value at `cur` (also widens integers losslessly when representable).
///
/// # Safety
/// `cur` and `out` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_f64(cur: *const StuCursorV1, out: *mut f64) -> SturyErr {
    ffi_guard!(ref cur, |c| {
        check_out_ptr(out, "out")?;
        let node = c
            .current_node()
            .ok_or_else(|| FfiError::not_found("cursor out of bounds"))?;
        let val = match node.kind() {
            Some(NodeKind::Float) => f64::from_bits(node.lo()),
            Some(NodeKind::Int) => (node.lo() as i64) as f64,
            Some(NodeKind::Uint) => node.lo() as f64,
            Some(NodeKind::Number) => {
                let raw = c
                    .tape()
                    .raw_bytes(node)
                    .and_then(|b| std::str::from_utf8(b).ok())
                    .ok_or_else(|| FfiError::type_mismatch("invalid number span"))?;
                raw.parse::<f64>()
                    .map_err(|_| FfiError::type_mismatch("number cannot be parsed as f64"))?
            }
            _ => return Err(FfiError::type_mismatch("cursor node is not a number")),
        };
        // SAFETY: `out` was validated non-NULL above.
        unsafe { write_out(out, val, "out") }
    })
}

/// Borrows the UTF-8 string or raw span bytes of the node at `cur` (zero-copy when unescaped;
/// decoded into cursor-owned scratch when escaped, valid until the next cursor call or free).
///
/// # Safety
/// `cur`, `out_ptr`, and `out_len` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_str(
    cur: *mut StuCursorV1,
    out_ptr: *mut *const c_char,
    out_len: *mut usize,
) -> SturyErr {
    ffi_guard!(mut cur, |c| {
        check_out_ptr(out_ptr, "out_ptr")?;
        check_out_ptr(out_len, "out_len")?;
        let node = c
            .current_node()
            .ok_or_else(|| FfiError::not_found("cursor out of bounds"))?;
        let (ptr_val, len_val) = match node.kind() {
            Some(NodeKind::String) => {
                if (node.flags() & node_flags::NEEDS_DECODE) == 0 {
                    let raw = c
                        .tape()
                        .raw_bytes(node)
                        .ok_or_else(|| FfiError::type_mismatch("invalid string span"))?;
                    (raw.as_ptr().cast::<c_char>(), raw.len())
                } else {
                    let tape = Arc::clone(&c.doc);
                    match tape.tape().decode_string(node, &mut c.decoded_scratch) {
                        Some(Ok(())) => (
                            c.decoded_scratch.as_ptr().cast::<c_char>(),
                            c.decoded_scratch.len(),
                        ),
                        _ => return Err(FfiError::syntax("failed to decode escaped string")),
                    }
                }
            }
            Some(
                NodeKind::Text
                | NodeKind::Attr
                | NodeKind::Bytes
                | NodeKind::Number
                | NodeKind::Comment
                | NodeKind::Pi
                | NodeKind::Doctype,
            ) => {
                let raw = c
                    .tape()
                    .raw_bytes(node)
                    .ok_or_else(|| FfiError::type_mismatch("invalid scalar span"))?;
                (raw.as_ptr().cast::<c_char>(), raw.len())
            }
            _ => return Err(FfiError::type_mismatch("cursor node is not a string")),
        };
        // SAFETY: `out_ptr` and `out_len` were validated non-NULL above.
        unsafe {
            write_out(out_ptr, ptr_val, "out_ptr")?;
            write_out(out_len, len_val, "out_len")
        }
    })
}

/// Returns the child count (for containers) or decoded byte length (for strings/bytes/text) at `cur`.
///
/// # Safety
/// `cur` and `out_len` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_len(
    cur: *const StuCursorV1,
    out_len: *mut usize,
) -> SturyErr {
    ffi_guard!(ref cur, |c| {
        check_out_ptr(out_len, "out_len")?;
        let node = c
            .current_node()
            .ok_or_else(|| FfiError::not_found("cursor out of bounds"))?;
        let len = if node.is_container() {
            c.tape()
                .container_len(c.idx as u32)
                .ok_or_else(|| FfiError::type_mismatch("invalid container length"))?
                as usize
        } else if node.kind() == Some(NodeKind::String) {
            if (node.flags() & node_flags::NEEDS_DECODE) == 0 {
                c.tape()
                    .raw_bytes(node)
                    .ok_or_else(|| FfiError::type_mismatch("invalid string span"))?
                    .len()
            } else {
                let mut tmp = Vec::new();
                match c.tape().decode_string(node, &mut tmp) {
                    Some(Ok(())) => tmp.len(),
                    _ => return Err(FfiError::syntax("failed to decode string")),
                }
            }
        } else if matches!(
            node.kind(),
            Some(NodeKind::Bytes | NodeKind::Text | NodeKind::Attr)
        ) {
            c.tape()
                .raw_bytes(node)
                .ok_or_else(|| FfiError::type_mismatch("invalid scalar span"))?
                .len()
        } else {
            return Err(FfiError::type_mismatch(
                "cursor node is neither a container nor a string",
            ));
        };
        // SAFETY: `out_len` was validated non-NULL above.
        unsafe { write_out(out_len, len, "out_len") }
    })
}

/// Returns a new cursor pointing to the `index`-th child of the container at `cur`.
///
/// For objects, returns the `index`-th member's value; for elements, returns the `index`-th
/// content child (skipping tag name and attributes).
///
/// # Safety
/// `cur` and `out_child` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_child_at(
    cur: *const StuCursorV1,
    index: usize,
    out_child: *mut *mut StuCursorV1,
) -> SturyErr {
    ffi_guard!(ref cur, |c| {
        check_out_ptr(out_child, "out_child")?;
        let tape = c.tape();
        let node = c
            .current_node()
            .ok_or_else(|| FfiError::not_found("cursor out of bounds"))?;
        let end = c
            .idx
            .saturating_add((node.n() as usize).max(1))
            .min(tape.nodes().len());

        let walk = |mut pos: usize, steps: usize, kind: &str| -> Result<usize, FfiError> {
            for _ in 0..steps {
                if pos >= end {
                    return Err(FfiError::not_found(format!("{kind} index out of bounds")));
                }
                pos = tape.next_sibling(pos);
            }
            (pos < end)
                .then_some(pos)
                .ok_or_else(|| FfiError::not_found(format!("{kind} index out of bounds")))
        };

        let (child_idx, is_obj_val) = match node.kind() {
            Some(NodeKind::Array) => {
                let count = tape.container_len(c.idx as u32).unwrap_or(0) as usize;
                if index >= count {
                    return Err(FfiError::not_found(format!(
                        "array index {index} out of bounds (len {count})"
                    )));
                }
                let pos = if tape.is_all_scalar_array(c.idx as u32) {
                    c.idx + 1 + index
                } else {
                    walk(c.idx + 1, index, "array")?
                };
                (pos, false)
            }
            Some(NodeKind::Object) => {
                let ki = walk(c.idx + 1, index.saturating_mul(2), "object member")?;
                let vi = tape.next_sibling(ki);
                if vi >= end {
                    return Err(FfiError::not_found("object member value missing"));
                }
                (vi, true)
            }
            Some(NodeKind::Element) => (
                walk(tape.first_content(c.idx as u32), index, "element child")?,
                false,
            ),
            Some(NodeKind::Document) => (walk(c.idx + 1, index, "document child")?, false),
            _ => return Err(FfiError::type_mismatch("cursor node is not a container")),
        };

        let child = Box::new(StuCursorV1::new(
            Arc::clone(&c.doc),
            child_idx,
            end,
            is_obj_val,
        ));
        // SAFETY: `out_child` was validated non-NULL above.
        unsafe { write_out(out_child, Box::into_raw(child), "out_child") }
    })
}

/// Looks up UTF-8 `key[..key_len]` in the object at `cur` and returns a new cursor positioned on
/// its value (following last-key-wins semantics on duplicate keys).
///
/// # Safety
/// `cur`, `key`, and `out_val` must be valid non-NULL pointers; `key` must be readable for `key_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_field(
    cur: *const StuCursorV1,
    key: *const c_char,
    key_len: usize,
    out_val: *mut *mut StuCursorV1,
) -> SturyErr {
    ffi_guard!(ref cur, |c| {
        check_out_ptr(out_val, "out_val")?;
        // SAFETY: Caller guarantees `key` is readable for `key_len` bytes.
        let target = unsafe { req_str(key, key_len, "key")? }.as_bytes();
        let tape = c.tape();
        let node = c
            .current_node()
            .ok_or_else(|| FfiError::not_found("cursor out of bounds"))?;
        if node.kind() != Some(NodeKind::Object) {
            return Err(FfiError::type_mismatch("cursor node is not an object"));
        }
        let end = c
            .idx
            .saturating_add((node.n() as usize).max(1))
            .min(tape.nodes().len());

        let mut ki = c.idx + 1;
        let mut scratch = Vec::new();
        let mut matched: Option<usize> = None;
        while ki < end {
            let kn = tape.nodes()[ki];
            let vi = tape.next_sibling(ki);
            if vi >= end {
                break;
            }
            let key_bytes: &[u8] = if kn.kind() == Some(NodeKind::String) {
                if (kn.flags() & node_flags::NEEDS_DECODE) == 0 {
                    tape.raw_bytes(kn).unwrap_or(&[])
                } else if matches!(tape.decode_string(kn, &mut scratch), Some(Ok(()))) {
                    scratch.as_slice()
                } else {
                    &[]
                }
            } else if kn.role() == Some(NodeRole::Key) {
                tape.raw_bytes(kn).unwrap_or(&[])
            } else {
                &[]
            };
            if key_bytes == target {
                matched = Some(vi);
            }
            ki = tape.next_sibling(vi);
        }

        let val_idx = matched.ok_or_else(|| {
            FfiError::not_found(format!(
                "field `{}` not found",
                String::from_utf8_lossy(target)
            ))
        })?;
        let val_cur = Box::new(StuCursorV1::new(Arc::clone(&c.doc), val_idx, end, true));
        // SAFETY: `out_val` was validated non-NULL above.
        unsafe { write_out(out_val, Box::into_raw(val_cur), "out_val") }
    })
}

/// Advances `cur` in place to its next sibling within the enclosing container.
///
/// Sets `*out_has_next = true` when advanced, or `false` if already at the last sibling.
///
/// # Safety
/// `cur` and `out_has_next` must be valid non-NULL pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_cursor_next(
    cur: *mut StuCursorV1,
    out_has_next: *mut bool,
) -> SturyErr {
    ffi_guard!(mut cur, |c| {
        check_out_ptr(out_has_next, "out_has_next")?;
        let tape = c.tape();
        let next_idx = if c.is_object_val {
            let next_key = tape.next_sibling(c.idx);
            if next_key < c.parent_end {
                tape.next_sibling(next_key)
            } else {
                c.parent_end
            }
        } else {
            tape.next_sibling(c.idx)
        };
        let has_next = next_idx < c.parent_end && next_idx < tape.nodes().len();
        if has_next {
            c.idx = next_idx;
            c.decoded_scratch.clear();
        }
        // SAFETY: `out_has_next` was validated non-NULL above.
        unsafe { write_out(out_has_next, has_next, "out_has_next") }
    })
}

ffi_free_fn!(
    /// Frees a [`StuCursorV1`] handle. NULL-safe.
    /// # Safety
    /// `ptr` must be NULL or returned by `stury_cursor_*`, freed at most once.
    stury_cursor_free,
    StuCursorV1
);
