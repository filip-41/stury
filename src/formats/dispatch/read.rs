//! Tree readers, multi-document streaming iterators, validators, and columnar batch readers.

#![forbid(unsafe_code)]

#[allow(unused_imports)]
use alloc::format;
#[cfg(all(
    feature = "__columnar",
    any(feature = "fmt-json", feature = "fmt-markdown")
))]
use alloc::string::String;
#[cfg(any(
    feature = "fmt-parquet",
    feature = "fmt-orc",
    feature = "fmt-arrow",
    feature = "fmt-avro",
    feature = "fmt-sty",
    feature = "fmt-sqlite",
    all(feature = "__columnar", feature = "fmt-markdown")
))]
use alloc::sync::Arc;
#[allow(unused_imports)]
use alloc::vec::Vec;

#[allow(unused_imports)]
use crate::formats as fmts;
use crate::host::{CancelToken, Executor};
#[cfg(all(feature = "__columnar", feature = "fmt-json"))]
use crate::model::columnar::{LogicalType, OwnedBatch};
use crate::model::facts::TreeFacts;
use crate::model::format::{CapFlags as C, FormatId as F};
use crate::model::{SourceError, SourceErrorKind as K, TreeTape};

#[cfg(feature = "__columnar")]
use super::TableBatches;
#[cfg(feature = "cst")]
use super::cst::{cst_driver, source_buf};
#[allow(unused_imports)]
use super::retag_src;
use super::{ReadOptions, check_tape_limits, se};

#[cfg(any(
    feature = "cst",
    feature = "fmt-xml",
    feature = "fmt-yaml",
    feature = "fmt-config"
))]
pub(super) fn ed(fmt: F, e: crate::model::diag::EditError) -> SourceError {
    use crate::model::diag::{CstLimitError, EditError};
    let k = if matches!(
        e,
        EditError::Limit(l) if !matches!(l, CstLimitError::InvalidUtf8 | CstLimitError::DepthExceeded)
    ) {
        K::OutOfMemory
    } else {
        K::Corrupt
    };
    se(fmt, k, &format!("{e}"))
}

#[cfg(any(
    all(feature = "fmt-json", feature = "cst"),
    all(feature = "fmt-protobuf", feature = "cst"),
    feature = "fmt-xml",
    feature = "fmt-yaml",
    feature = "fmt-config"
))]
fn ed_at(fmt: F, e: crate::model::diag::EditError, offset: usize) -> SourceError {
    ed(fmt, e).with_offset(offset as u64)
}

/// Maps a Markdown frontmatter language tag (`"yaml"`, `"yml"`, `"toml"`, `"json"`) to its [`FormatId`].
#[cfg(all(feature = "__columnar", feature = "fmt-markdown"))]
#[inline]
fn frontmatter_format(lang: &str) -> Option<F> {
    match lang {
        "yaml" | "yml" => Some(F::Yaml),
        "toml" => Some(F::Toml),
        "json" => Some(F::Json),
        _ => None,
    }
}

/// Parses optional leading YAML/TOML/JSON frontmatter from a scanned [`fmts::markdown::MarkdownIndex`]
/// into compact JSON, forwarding `max_depth`, `max_nodes`, `yaml_schema`, `toml_spec`, and
/// `duplicates` from `opts`.
#[cfg(all(feature = "__columnar", feature = "fmt-markdown"))]
#[doc(hidden)]
pub fn parse_markdown_frontmatter_json(
    reader: &dyn crate::host::ReadAt,
    index: &fmts::markdown::MarkdownIndex,
    opts: &ReadOptions,
) -> Option<String> {
    let fm = index.frontmatter.as_ref()?;
    let len = fm.body_end.saturating_sub(fm.body_start);
    if len > 64 * 1024 {
        return None;
    }
    let fm_fmt = frontmatter_format(fm.lang)?;
    let mut body = alloc::vec![0u8; len as usize];
    reader.read_exact_at(fm.body_start, &mut body).ok()?;
    let fm_ro = ReadOptions {
        max_depth: opts.max_depth,
        max_nodes: opts.max_nodes,
        yaml_schema: opts.yaml_schema,
        toml_spec: opts.toml_spec,
        duplicates: opts.duplicates,
        ..ReadOptions::default()
    };
    with_doc_tape::<String, SourceError>(&body, fm_fmt, &fm_ro, |tape, _| {
        let mut s = String::new();
        crate::model::write::format_scalar_json(&tape.to_scalar(0), &mut s);
        Ok(s)
    })
    .ok()
}

/// Scans and reads a Markdown [`crate::host::ReadAt`] source into columnar batches using
/// Prepares the shared scan index and options for a Markdown relational table view.
#[cfg(all(feature = "__columnar", feature = "fmt-markdown"))]
#[doc(hidden)]
pub fn prepare_markdown_table_plan(
    reader: &dyn crate::host::ReadAt,
    opts: &ReadOptions,
    all_sheets: bool,
    cancel: &dyn CancelToken,
) -> Result<
    (
        Arc<fmts::markdown::MarkdownIndex>,
        fmts::markdown::MarkdownOptions,
        fmts::markdown::MarkdownTableOptions,
    ),
    SourceError,
> {
    let view = opts
        .md_view
        .and_then(fmts::markdown::MarkdownView::from_u8)
        .unwrap_or_else(|| {
            if opts.sheet.is_some() || all_sheets {
                fmts::markdown::MarkdownView::Tables
            } else {
                fmts::markdown::MarkdownView::Sections
            }
        });
    let md_opts = markdown_options(opts, true);
    let index = Arc::new(
        fmts::markdown::scan_markdown_read_at(reader, &md_opts, cancel)
            .map_err(SourceError::from)?,
    );
    let frontmatter_override = if matches!(
        view,
        fmts::markdown::MarkdownView::Sections | fmts::markdown::MarkdownView::Frontmatter
    ) {
        parse_markdown_frontmatter_json(reader, &index, opts)
    } else {
        None
    };
    let tbl_opts = fmts::markdown::MarkdownTableOptions {
        view,
        sheet: opts.sheet.clone(),
        all_sheets,
        all_strings: opts.csv_all_strings,
        max_section_bytes: None,
        frontmatter_override,
    };
    Ok((index, md_opts, tbl_opts))
}

/// Scans a Markdown [`ReadAt`] source into columnar batches using the active view and
/// [`ReadOptions`], automatically parsing YAML/TOML/JSON frontmatter into JSON for the
/// `Sections` view.
#[cfg(all(feature = "__columnar", feature = "fmt-markdown"))]
#[doc(hidden)]
pub fn read_markdown_table_read_at(
    reader: Arc<dyn crate::host::ReadAt>,
    opts: &ReadOptions,
    all_sheets: bool,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<fmts::markdown::MarkdownTableResult, SourceError> {
    let (index, md_opts, tbl_opts) =
        prepare_markdown_table_plan(reader.as_ref(), opts, all_sheets, cancel)?;
    fmts::markdown::read_markdown_table_batches_with_index(
        reader, index, &md_opts, &tbl_opts, exec, cancel,
    )
}

/// Maps a [`ReadOptions::duplicates`] discriminant (`0` = Last, `1` = First, `2` = Refuse,
/// `3` = All) into [`crate::model::format::Duplicates`].
#[doc(hidden)]
#[inline]
#[must_use]
pub const fn duplicates_from_u8(v: u8) -> crate::model::format::Duplicates {
    match v {
        1 => crate::model::format::Duplicates::First,
        2 => crate::model::format::Duplicates::Refuse,
        3 => crate::model::format::Duplicates::All,
        _ => crate::model::format::Duplicates::Last,
    }
}

#[cfg(feature = "fmt-json")]
fn json_parse_options(opts: &ReadOptions, allow_bom: bool) -> fmts::json::ParseOptions {
    fmts::json::ParseOptions {
        allow_bom,
        max_depth: opts.max_depth.unwrap_or(10_000),
        ..Default::default()
    }
}

#[cfg(feature = "fmt-yaml")]
fn yaml_schema(opts: &ReadOptions) -> fmts::yaml::YamlSchema {
    opts.yaml_schema
        .map(fmts::yaml::YamlSchema::from_u8)
        .unwrap_or_default()
}

#[cfg(feature = "fmt-yaml")]
fn yaml_dup_policy(opts: &ReadOptions) -> fmts::yaml::cst::DuplicateKeyPolicy {
    opts.duplicates
        .map(fmts::yaml::cst::DuplicateKeyPolicy::from_u8)
        .unwrap_or_default()
}

/// Splits multi-document YAML on column-0 `---` markers for parallel validation when no `%`
/// directives, aliases (`*`), BOMs, or standalone `\r` line breaks are present (preserving
/// cross-document `StreamBudget` alias accounting and directive scoping).
#[cfg(feature = "fmt-yaml")]
fn split_yaml_docs_for_parallel(bytes: &[u8]) -> Option<Vec<(usize, usize)>> {
    if bytes.starts_with(b"%")
        || bytes.starts_with(b"\xEF\xBB\xBF")
        || memchr::memchr(b'*', bytes).is_some()
    {
        return None;
    }
    let mut starts = alloc::vec![0usize];
    let mut pos = 0usize;
    while let Some(nl) = memchr::memchr(b'\n', &bytes[pos..]) {
        let line_end = pos + nl;
        let check_end = if line_end > pos && bytes[line_end - 1] == b'\r' {
            line_end - 1
        } else {
            line_end
        };
        if memchr::memchr(b'\r', &bytes[pos..check_end]).is_some() {
            return None;
        }
        let line_start = line_end + 1;
        pos = line_start;
        if line_start >= bytes.len() {
            break;
        }
        let rest = &bytes[line_start..];
        if rest[0] == b'%' || rest.starts_with(b"\xEF\xBB\xBF") {
            return None;
        }
        if rest.starts_with(b"---")
            && rest
                .get(3)
                .is_none_or(|&b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        {
            starts.push(line_start);
        }
    }
    if pos < bytes.len() && memchr::memchr(b'\r', &bytes[pos..]).is_some() {
        return None;
    }
    if starts.len() < 2 {
        return None;
    }
    let mut docs = Vec::with_capacity(starts.len());
    for i in 0..starts.len() {
        let end = starts.get(i + 1).copied().unwrap_or(bytes.len());
        docs.push((starts[i], end));
    }
    Some(docs)
}

#[cfg(feature = "fmt-yaml")]
fn validate_yaml_bytes(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(), SourceError> {
    let depth = opts.max_depth.unwrap_or(128);
    let dups = yaml_dup_policy(opts);
    let schema = yaml_schema(opts);
    let seed = dispatch_hash_seed(bytes);
    if bytes.len() >= 128 * 1024
        && exec.parallelism() > 1
        && let Some(docs) = split_yaml_docs_for_parallel(bytes)
    {
        use core::sync::atomic::{AtomicUsize, Ordering};
        let next = AtomicUsize::new(0);
        let stop = AtomicUsize::new(docs.len());
        let first_err: crate::host::SyncLock<Option<(usize, SourceError)>> =
            crate::host::SyncLock::new(None);
        let workers = exec.parallelism().min(docs.len());
        exec.run_parallel(workers, &|_, _| {
            loop {
                let idx = next.fetch_add(1, Ordering::Relaxed);
                if idx >= docs.len() || idx >= stop.load(Ordering::Relaxed) {
                    break;
                }
                if cancel.is_cancelled() {
                    stop.fetch_min(idx, Ordering::Relaxed);
                    first_err.with(|slot| {
                        if slot.as_ref().is_none_or(|(ci, _)| idx < *ci) {
                            *slot = Some((idx, se(fmt, K::Cancelled, "cancelled")));
                        }
                    });
                    break;
                }
                let (s, e) = docs[idx];
                if let Err(mut info) =
                    fmts::yaml::cst::validate_yaml_with_depth_schema_dups_and_seed_offset(
                        &bytes[s..e],
                        depth,
                        dups,
                        schema,
                        seed,
                    )
                {
                    info.offset = info.offset.saturating_add(s);
                    let err = yaml_err(fmt, info);
                    stop.fetch_min(idx, Ordering::Relaxed);
                    first_err.with(|slot| {
                        if slot.as_ref().is_none_or(|(ci, _)| idx < *ci) {
                            *slot = Some((idx, err));
                        }
                    });
                    break;
                }
            }
        });
        if let Some((_, err)) = first_err.into_inner() {
            return Err(err);
        }
        return Ok(());
    }
    fmts::yaml::cst::validate_yaml_with_depth_schema_dups_and_seed_offset(
        bytes, depth, dups, schema, seed,
    )
    .map_err(|e| yaml_err(fmt, e))
}

#[cfg(feature = "fmt-config")]
fn hcl_limits(opts: &ReadOptions) -> fmts::hcl::HclLimits {
    fmts::hcl::HclLimits {
        max_depth: opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH),
        max_nodes: opts.max_nodes.unwrap_or(0),
    }
}

#[cfg(feature = "fmt-yaml")]
fn yaml_err(fmt: F, info: fmts::yaml::cst::YamlErrorInfo) -> SourceError {
    if info.duplicate_key {
        se(fmt, K::Corrupt, "duplicate key in YAML mapping").with_offset(info.offset as u64)
    } else {
        ed_at(fmt, info.err, info.offset)
    }
}

#[cfg(feature = "fmt-logfmt")]
pub(super) fn logfmt_options(opts: &ReadOptions) -> fmts::logfmt::LogfmtOptions {
    let duplicates = opts.duplicates.map(duplicates_from_u8).unwrap_or_default();
    fmts::logfmt::LogfmtOptions {
        mode: opts.logfmt_mode.unwrap_or_default(),
        duplicates,
        max_depth: opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH),
        max_nodes: opts.max_nodes.unwrap_or(0),
        ..Default::default()
    }
}

#[cfg(feature = "fmt-config")]
fn toml_options(opts: &ReadOptions, max_nodes: usize) -> fmts::toml::TomlParseOptions {
    fmts::toml::TomlParseOptions {
        spec: if opts.toml_spec == Some(0) {
            fmts::toml::TomlSpec::V1_0
        } else {
            fmts::toml::TomlSpec::V1_1
        },
        limits: fmts::toml::TomlLimits {
            max_depth: opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH),
            max_nodes,
        },
    }
}

#[cfg(feature = "fmt-binary")]
fn cbor_options(opts: &ReadOptions) -> fmts::cbor::CborOptions {
    let mut o = fmts::cbor::CborOptions::default();
    o.max_depth = opts.max_depth.unwrap_or(o.max_depth);
    o.max_nodes = opts.max_nodes.unwrap_or(0);
    o
}

#[cfg(feature = "fmt-binary")]
fn msgpack_options(opts: &ReadOptions) -> fmts::msgpack::MsgPackOptions {
    let mut o = fmts::msgpack::MsgPackOptions::default();
    o.max_depth = opts.max_depth.unwrap_or(o.max_depth);
    o.max_nodes = opts.max_nodes.unwrap_or(0);
    o
}

#[cfg(feature = "fmt-protobuf")]
fn protobuf_options(opts: &ReadOptions) -> fmts::protobuf::ProtobufOptions {
    fmts::protobuf::ProtobufOptions {
        max_depth: opts.max_depth.unwrap_or(fmts::protobuf::DEFAULT_MAX_DEPTH),
        max_nodes: opts.max_nodes.unwrap_or(0),
        ..Default::default()
    }
}

#[cfg(feature = "fmt-markdown")]
fn markdown_options(opts: &ReadOptions, preserve_styles: bool) -> fmts::markdown::MarkdownOptions {
    fmts::markdown::MarkdownOptions {
        max_depth: opts
            .max_depth
            .unwrap_or(fmts::markdown::DEFAULT_MARKDOWN_MAX_DEPTH),
        max_nodes: opts
            .max_nodes
            .unwrap_or(fmts::markdown::DEFAULT_MARKDOWN_MAX_NODES),
        preserve_styles,
        ..Default::default()
    }
}

#[cfg(feature = "fmt-sheet")]
fn open_sheet(bytes: &[u8], fmt: F) -> Result<fmts::sheet::SheetReader<'_>, SourceError> {
    let r = fmts::sheet::SheetReader::open(bytes).map_err(|e| retag_src(fmt, e))?;
    if (fmt == F::Xlsx) != (r.format() == fmts::sheet::SheetFormat::Xlsx) {
        return Err(se(fmt, K::Corrupt, "spreadsheet container mismatch"));
    }
    Ok(r)
}

#[cfg(any(feature = "fmt-yaml", feature = "fmt-config"))]
#[inline]
fn dispatch_hash_seed(bytes: &[u8]) -> u64 {
    #[cfg(feature = "std")]
    {
        let _ = bytes;
        crate::host::os_seed()
    }
    #[cfg(not(feature = "std"))]
    {
        let mut x = (bytes.len() as u64) ^ (bytes.as_ptr() as usize as u64) ^ 0x9e37_79b9_7f4a_7c15;
        x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        x ^ (x >> 31)
    }
}

#[cfg(feature = "fmt-sheet")]
fn sheet_read_options(
    reader: &fmts::sheet::SheetReader<'_>,
    opts: &ReadOptions,
) -> fmts::sheet::SheetReadOptions {
    use fmts::sheet::{SheetReadOptions, SheetSelector};
    let sheet = match opts.sheet.as_deref() {
        None => SheetSelector::First,
        Some(name) => {
            let by_name = SheetSelector::Name(alloc::string::String::from(name));
            if reader.resolve_sheet(&by_name).is_ok() {
                by_name
            } else if let Ok(idx) = name.parse::<usize>() {
                SheetSelector::Index(idx)
            } else {
                by_name
            }
        }
    };
    let mut so = SheetReadOptions {
        sheet,
        evaluate_formulas: opts.eval_formulas,
        ..SheetReadOptions::default()
    };
    if let Some(h) = opts.csv_header {
        so.has_header = h;
    }
    so
}

#[cfg(feature = "fmt-json")]
fn strip_json_stream_prefix(bytes: &[u8], fmt: F) -> Result<(usize, &[u8]), SourceError> {
    let (bom, raw) = bytes
        .strip_prefix(b"\xEF\xBB\xBF")
        .map_or((0, bytes), |r| (3, r));
    if fmt != F::Rfc7464 {
        return Ok((bom, raw));
    }
    let ws = raw
        .iter()
        .position(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        .unwrap_or(raw.len());
    let (base, body) = (bom + ws, &raw[ws..]);
    if !body.is_empty() && body[0] != 0x1E {
        return Err(se(
            fmt,
            K::Corrupt,
            &format!("RFC 7464 must start with 0x1E at byte {base}"),
        )
        .with_offset(base as u64));
    }
    Ok((base, body))
}

#[inline(never)]
fn with_doc_tape_dyn(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    cb: &mut dyn FnMut(&TreeTape<'_>, Option<&TreeFacts>),
) -> Result<(), SourceError> {
    if !fmt.caps().flags.contains(C::READ_TREE) {
        return Err(se(fmt, K::Unsupported, "format has no tree reader"));
    }
    let _ = (bytes, opts, &cb);
    #[allow(unused_variables, unused_mut)]
    let mut invoke = |tape: &TreeTape<'_>, facts: Option<&TreeFacts>| -> Result<(), SourceError> {
        check_tape_limits(fmt, opts, tape)?;
        cb(tape, facts);
        Ok(())
    };
    match fmt {
        #[cfg(feature = "fmt-json")]
        F::Json | F::Ndjson | F::Rfc7464 => {
            let body = if fmt == F::Rfc7464 {
                let (base, b) = strip_json_stream_prefix(bytes, fmt)?;
                b.strip_prefix(b"\x1E").ok_or_else(|| {
                    se(
                        fmt,
                        K::Corrupt,
                        &format!("RFC 7464 must start with 0x1E at byte {base}"),
                    )
                    .with_offset(base as u64)
                })?
            } else {
                bytes
            };
            let po = json_parse_options(opts, true);
            let t = fmts::json::build_with_options(body, po).map_err(|e| retag_src(fmt, e))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-xml")]
        F::Xml => {
            let md = opts.max_depth.unwrap_or(fmts::xml::cst::MAX_XML_DEPTH);
            let (t, fa) = fmts::xml::parse_xml_to_tape_with_depth_offset(bytes, md)
                .map_err(|(e, off)| ed_at(fmt, e, off))?;
            invoke(&t, fa.as_ref())
        }
        #[cfg(feature = "fmt-yaml")]
        F::Yaml if !opts.preserve_facts => {
            let t = fmts::yaml::cst::parse_yaml_to_tape_with_schema_and_seed_offset(
                bytes,
                opts.max_depth.unwrap_or(128),
                yaml_dup_policy(opts),
                yaml_schema(opts),
                dispatch_hash_seed(bytes),
            )
            .map_err(|e| yaml_err(fmt, e))?;
            invoke(&t, None)
        }
        #[cfg(all(feature = "fmt-yaml", feature = "cst"))]
        F::Yaml => for_each_yaml_cst_doc(bytes, fmt, opts, true, |t, fa| {
            invoke(t, fa)?;
            Ok(false)
        }),
        #[cfg(feature = "fmt-html")]
        F::Html => {
            let mut ho = fmts::html::HtmlParseOptions::default();
            if let Some(d) = opts.max_depth {
                ho.max_depth = d;
            }
            if let Some(n) = opts.max_nodes {
                ho.max_nodes = n;
            }
            let doc = fmts::html::parse_html_with_options(bytes, &ho).map_err(|e| {
                let k = match e {
                    fmts::html::HtmlError::DepthExceeded => K::Corrupt,
                    fmts::html::HtmlError::NodeLimitExceeded
                    | fmts::html::HtmlError::OutOfMemory => K::OutOfMemory,
                    fmts::html::HtmlError::InvalidOption(_) => K::InvalidArgument,
                    _ => K::Corrupt,
                };
                se(fmt, k, &format!("{e}"))
            })?;
            invoke(&doc.tape, doc.facts.as_ref())
        }
        #[cfg(feature = "fmt-markdown")]
        F::Markdown => {
            let mo = markdown_options(opts, opts.preserve_facts);
            let (t, fa) =
                fmts::markdown::parse_markdown_with_options(bytes, &mo, &crate::host::NeverCancel)
                    .map_err(SourceError::from)?;
            invoke(&t, fa.as_ref())
        }
        #[cfg(feature = "fmt-config")]
        F::Toml if !opts.preserve_facts => {
            let to = toml_options(opts, opts.max_nodes.unwrap_or(0));
            let t = fmts::toml::parse_toml_tape_with_options_and_seed_offset(
                bytes,
                &to,
                dispatch_hash_seed(bytes),
            )
            .map_err(|(e, off)| ed_at(fmt, e, off))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-config")]
        F::Hcl if !opts.preserve_facts => {
            let t = fmts::hcl::parse_hcl_tape_with_limits_offset(bytes, hcl_limits(opts))
                .map_err(|(e, off)| ed_at(fmt, e, off))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-config")]
        F::Ini if !opts.preserve_facts => {
            let o = fmts::ini::IniOptions {
                max_nodes: opts.max_nodes.unwrap_or(0),
                ..Default::default()
            };
            let t = fmts::ini::parse_ini_tape_with_options_offset(bytes, o)
                .map_err(|(e, off)| ed_at(fmt, e, off))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-config")]
        F::Properties if !opts.preserve_facts => {
            let o = fmts::properties::PropertiesOptions {
                max_nodes: opts.max_nodes.unwrap_or(0),
                ..Default::default()
            };
            let t = fmts::properties::parse_properties_tape_with_options_offset(bytes, o)
                .map_err(|(e, off)| ed_at(fmt, e, off))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-config")]
        F::Dotenv if !opts.preserve_facts && !opts.dotenv_expand => {
            let o = fmts::dotenv::DotenvOptions {
                expand: false,
                max_nodes: opts.max_nodes.unwrap_or(0),
                ..Default::default()
            };
            if let Some(res) = fmts::dotenv::parse_dotenv_tape_fast_offset(bytes, o) {
                let t = res.map_err(|(e, off)| ed_at(fmt, e, off))?;
                return invoke(&t, None);
            }
            Err(se(fmt, K::Unsupported, "dotenv expansion requires cst"))
        }
        #[cfg(feature = "fmt-config")]
        F::Lua if !opts.preserve_facts => {
            let o = fmts::lua::LuaOptions {
                max_depth: opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH),
                max_nodes: opts.max_nodes.unwrap_or(0),
                ..Default::default()
            };
            if let Some(res) = fmts::lua::parse_lua_tape_fast_offset(bytes, o) {
                let t = res.map_err(|(e, off)| ed_at(fmt, e, off))?;
                return invoke(&t, None);
            }
            #[cfg(feature = "cst")]
            {
                let tree = fmts::lua::parse_lua_cst_with_options_offset(source_buf(fmt, bytes)?, o)
                    .map_err(|(e, off)| ed_at(fmt, e, off))?;
                let (t, fa, _) =
                    fmts::lua::project_lua_tape_with_options(&tree, o).map_err(|e| ed(fmt, e))?;
                invoke(&t, fa.as_ref())
            }
            #[cfg(not(feature = "cst"))]
            Err(se(fmt, K::Unsupported, "feature not enabled: cst"))
        }
        #[cfg(all(feature = "fmt-config", feature = "cst"))]
        F::Toml | F::Dotenv | F::Ini | F::Hcl | F::Properties | F::Lua => {
            macro_rules! project_config_cst {
                ($parse:expr, $proj:expr) => {{
                    let tree = $parse.map_err(|(e, off)| ed_at(fmt, e, off))?;
                    let (t, fa, _) = $proj(&tree).map_err(|e| ed(fmt, e))?;
                    invoke(&t, fa.as_ref())
                }};
            }
            let sb = source_buf(fmt, bytes)?;
            let max_nodes = opts.max_nodes.unwrap_or(0);
            let max_depth = opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH);
            match fmt {
                F::Toml => {
                    let to = toml_options(opts, max_nodes);
                    project_config_cst!(
                        fmts::toml::parse_toml_cst_with_limits_and_seed_offset(
                            sb,
                            to.spec,
                            to.limits,
                            dispatch_hash_seed(bytes)
                        ),
                        fmts::toml::project_toml_tape
                    )
                }
                F::Dotenv => {
                    let o = fmts::dotenv::DotenvOptions {
                        expand: opts.dotenv_expand,
                        max_nodes,
                        ..Default::default()
                    };
                    project_config_cst!(
                        fmts::dotenv::parse_dotenv_cst_with_options_offset(sb, o),
                        |t| fmts::dotenv::project_dotenv_tape_with_options(t, o)
                    )
                }
                F::Ini => {
                    let o = fmts::ini::IniOptions {
                        max_nodes,
                        ..Default::default()
                    };
                    project_config_cst!(fmts::ini::parse_ini_cst_with_options_offset(sb, o), |t| {
                        fmts::ini::project_ini_tape_with_options(t, o)
                    })
                }
                F::Hcl => project_config_cst!(
                    fmts::hcl::parse_hcl_cst_with_limits_offset(sb, hcl_limits(opts)),
                    fmts::hcl::project_hcl_tape
                ),
                F::Properties => {
                    let o = fmts::properties::PropertiesOptions {
                        max_nodes,
                        ..Default::default()
                    };
                    project_config_cst!(
                        fmts::properties::parse_properties_cst_with_options_offset(sb, o),
                        |t| fmts::properties::project_properties_tape_with_options(t, o)
                    )
                }
                _ => {
                    let o = fmts::lua::LuaOptions {
                        max_depth,
                        max_nodes,
                        ..Default::default()
                    };
                    project_config_cst!(fmts::lua::parse_lua_cst_with_options_offset(sb, o), |t| {
                        fmts::lua::project_lua_tape_with_options(t, o)
                    })
                }
            }
        }
        #[cfg(feature = "fmt-logfmt")]
        F::Logfmt => {
            let t = fmts::logfmt::parse_logfmt_tape(bytes, logfmt_options(opts))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-binary")]
        F::Cbor => {
            let d = fmts::cbor::parse_with_options(bytes, cbor_options(opts))?;
            invoke(&d.tape, (!d.facts.is_empty()).then_some(&d.facts))
        }
        #[cfg(feature = "fmt-binary")]
        F::MsgPack => {
            let d = fmts::msgpack::parse_with_options(bytes, msgpack_options(opts))?;
            invoke(&d.tape, (!d.facts.is_empty()).then_some(&d.facts))
        }
        #[cfg(feature = "fmt-protobuf")]
        F::Protobuf => {
            let po = protobuf_options(opts);
            let t = if let Some(ref proto) = opts.proto {
                let schema = proto.resolve_schema()?;
                let msg = proto.message.as_deref().ok_or_else(|| {
                    se(
                        fmt,
                        K::Unsupported,
                        "--proto requires --proto-message <NAME>",
                    )
                })?;
                fmts::protobuf::parse_wire_typed_with_options(bytes, &schema, msg, po)?
            } else {
                fmts::protobuf::parse_wire_tape_with_options(bytes, po)?
            };
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-protobuf")]
        F::Textproto => {
            let po = protobuf_options(opts);
            #[cfg(feature = "cst")]
            if opts.preserve_facts {
                let tree = fmts::protobuf::cst::parse_textproto_cst_with_options_offset(
                    source_buf(fmt, bytes)?,
                    po,
                )
                .map_err(|(e, off)| ed_at(fmt, e, off))?;
                let (t, fa, _) =
                    fmts::protobuf::cst::project_textproto_tape_with_options(&tree, po)
                        .map_err(|e| ed(fmt, e))?;
                return invoke(&t, fa.as_ref());
            }
            let t = fmts::protobuf::parse_textproto_tape_with_options(bytes, po)?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-sheet")]
        F::Xlsx | F::Ods => {
            let r = open_sheet(bytes, fmt)?;
            let so = sheet_read_options(&r, opts);
            let t = r.to_tree_tape(&so).map_err(|e| retag_src(fmt, e))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-sqlite")]
        F::Sqlite => {
            let t = fmts::sqlite::parse_sqlite_tape(
                bytes,
                opts.sheet.as_deref(),
                &crate::host::NeverCancel,
            )
            .map_err(|e| retag_src(fmt, e))?;
            invoke(&t, None)
        }
        #[cfg(feature = "fmt-json")]
        F::Jsonc | F::Json5 if !opts.preserve_facts => {
            let md = opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH);
            let mn = opts.max_nodes.unwrap_or(0);
            if fmt == F::Jsonc {
                let t = fmts::json::validate_ext::parse_jsonc_tape(bytes, md, mn)
                    .map_err(|e| retag_src(fmt, e))?;
                return invoke(&t, None);
            }
            if let Some(res) = fmts::json::validate_ext::parse_json5_tape_fast(bytes, md, mn) {
                let t = res.map_err(|e| retag_src(fmt, e))?;
                return invoke(&t, None);
            }
            #[cfg(feature = "cst")]
            {
                let tree = fmts::json::cst::parse_json_cst_with_depth_offset(
                    source_buf(fmt, bytes)?,
                    fmts::json::cst::JsonDialect::Json5,
                    md,
                )
                .map_err(|(e, off)| ed_at(fmt, e, off))?;
                let (t, fa, _) =
                    fmts::json::cst::project_json_tape(&tree).map_err(|e| ed(fmt, e))?;
                invoke(&t, fa.as_ref())
            }
            #[cfg(not(feature = "cst"))]
            Err(se(fmt, K::Unsupported, "feature not enabled: cst"))
        }
        _ => {
            #[cfg(all(feature = "fmt-json", feature = "cst"))]
            if matches!(fmt, F::Jsonc | F::Json5) {
                let dialect = fmts::json::cst::JsonDialect::from_format_id(fmt).unwrap();
                let md = opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH);
                let tree = fmts::json::cst::parse_json_cst_with_depth_offset(
                    source_buf(fmt, bytes)?,
                    dialect,
                    md,
                )
                .map_err(|(e, off)| {
                    if fmt == F::Jsonc
                        && let Err(pe) = fmts::json::validate_ext::validate_jsonc(bytes, md)
                    {
                        return retag_src(fmt, pe);
                    }
                    if fmt == F::Json5
                        && let Some(Err(pe)) =
                            fmts::json::validate_ext::validate_json5_fast(bytes, md)
                    {
                        return retag_src(fmt, pe);
                    }
                    ed_at(fmt, e, off)
                })?;
                let (t, fa, _) =
                    fmts::json::cst::project_json_tape(&tree).map_err(|e| ed(fmt, e))?;
                return invoke(&t, fa.as_ref());
            }
            #[cfg(feature = "cst")]
            if let Some(drv) = cst_driver(fmt) {
                let tree = drv.parse(source_buf(fmt, bytes)?).map_err(|e| ed(fmt, e))?;
                let (t, fa, _) = drv.project_tape(&tree).map_err(|e| ed(fmt, e))?;
                return invoke(&t, fa.as_ref());
            }
            Err(se(fmt, K::Unsupported, "feature not enabled: tree reader"))
        }
    }
}

/// Parses an `Ndjson` or `Rfc7464` stream into a self-owning `Array` [`TreeTape<'static>`]
/// preserving native scalar kinds and flags without JSON re-serialization.
#[doc(hidden)]
pub fn parse_json_stream_tape(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
) -> Result<TreeTape<'static>, SourceError> {
    if !matches!(fmt, F::Ndjson | F::Rfc7464) {
        return Err(se(
            fmt,
            K::Unsupported,
            "expected ndjson or json-seq format",
        ));
    }
    let mut tb = crate::model::typed_model::TapeBuilder::new();
    tb.begin_array();
    for_each_doc_tape_dyn(bytes, fmt, opts, &mut |tape, _| {
        crate::model::typed_model::copy_tape_into(tape, &mut tb);
        true
    })?;
    tb.end_array();
    tb.finish().map_err(|e| retag_src(fmt, e))
}

/// Parses a single document in `fmt` into a zero-copy [`TreeTape`] (and optional [`TreeFacts`]).
#[doc(hidden)]
pub fn with_doc_tape<T, E: From<SourceError>>(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    f: impl FnOnce(&TreeTape<'_>, Option<&TreeFacts>) -> Result<T, E>,
) -> Result<T, E> {
    let (mut f, mut out) = (Some(f), None);
    with_doc_tape_dyn(bytes, fmt, opts, &mut |t, fa| {
        if let Some(func) = f.take() {
            out = Some(func(t, fa));
        }
    })?;
    out.unwrap_or_else(|| Err(se(fmt, K::Corrupt, "tree reader produced no document").into()))
}

/// Returns the starting index of a truncated top-level RFC 7464 JSON number record lacking
/// trailing whitespace, if `seg` matches that condition (RFC 7464 §2.3).
#[doc(hidden)]
#[inline]
#[must_use]
pub fn is_truncated_rs_number(seg: &[u8]) -> Option<usize> {
    if seg
        .last()
        .is_some_and(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        && let Some(fi) = seg
            .iter()
            .position(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        && (seg[fi] == b'-' || seg[fi].is_ascii_digit())
        && seg[fi..]
            .iter()
            .all(|&b| b.is_ascii_digit() || matches!(b, b'-' | b'+' | b'.' | b'e' | b'E'))
    {
        Some(fi)
    } else {
        None
    }
}

#[inline(never)]
fn for_each_doc_tape_dyn(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    cb: &mut dyn FnMut(&TreeTape<'_>, Option<&TreeFacts>) -> bool,
) -> Result<(), SourceError> {
    #[cfg(any(feature = "fmt-binary", feature = "fmt-yaml", feature = "fmt-logfmt"))]
    macro_rules! stream_tapes {
        ($err:ty, $map_err:expr, |$emit:ident| $run:expr) => {{
            enum Se {
                E($err),
                Lim(SourceError),
                Stop,
            }
            impl From<$err> for Se {
                fn from(e: $err) -> Self {
                    Self::E(e)
                }
            }
            #[allow(unused_mut)]
            let mut $emit = |t: &TreeTape<'_>, fa: Option<&TreeFacts>| -> Result<(), Se> {
                check_tape_limits(fmt, opts, t).map_err(Se::Lim)?;
                if cb(t, fa) { Ok(()) } else { Err(Se::Stop) }
            };
            match $run {
                Ok(()) | Err(Se::Stop) => Ok(()),
                Err(Se::Lim(le)) => Err(le),
                Err(Se::E(e)) => Err($map_err(e)),
            }
        }};
    }
    match fmt {
        #[cfg(feature = "fmt-json")]
        F::Ndjson | F::Rfc7464 => {
            let rs = fmt == F::Rfc7464;
            let (base_off, body) = strip_json_stream_prefix(bytes, fmt)?;
            let (delim, mut pos) = (if rs { 0x1E } else { b'\n' }, 0usize);
            let po = json_parse_options(opts, false);
            while pos < body.len() {
                let s = pos + usize::from(rs);
                let e = memchr::memchr(delim, &body[s..]).map_or(body.len(), |r| s + r);
                let raw_rec = &body[s..e];
                if rs && is_truncated_rs_number(raw_rec).is_some() {
                    return Err(se(
                        fmt,
                        K::Corrupt,
                        &format!(
                            "RFC 7464 truncated number without trailing whitespace at byte {}",
                            s + base_off
                        ),
                    )
                    .with_offset((s + base_off) as u64));
                }
                let rec = raw_rec.strip_suffix(b"\r").unwrap_or(raw_rec);
                if !rec
                    .iter()
                    .all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
                {
                    let t = fmts::json::build_with_options(rec, po).map_err(|mut err| {
                        err.offset = err.offset.saturating_add((s + base_off) as u64);
                        retag_src(fmt, err)
                    })?;
                    check_tape_limits(fmt, opts, &t)?;
                    if !cb(&t, None) {
                        return Ok(());
                    }
                }
                pos = e + usize::from(!rs);
            }
            Ok(())
        }
        #[cfg(feature = "fmt-logfmt")]
        F::Logfmt => stream_tapes!(SourceError, |e| e, |emit| {
            fmts::logfmt::for_each_logfmt_tape(bytes, logfmt_options(opts), |t| emit(t, None))
        }),
        #[cfg(feature = "fmt-binary")]
        F::Cbor => stream_tapes!(fmts::cbor::CborError, SourceError::from, |emit| {
            fmts::cbor::parse_stream_each_with_options(bytes, cbor_options(opts), emit)
        }),
        #[cfg(feature = "fmt-binary")]
        F::MsgPack => stream_tapes!(fmts::msgpack::MsgPackError, SourceError::from, |emit| {
            fmts::msgpack::parse_stream_each_with_options(bytes, msgpack_options(opts), emit)
        }),
        #[cfg(feature = "fmt-yaml")]
        F::Yaml if !opts.preserve_facts => {
            use fmts::yaml::cst as yc;
            let md = opts.max_depth.unwrap_or(128);
            let schema = yaml_schema(opts);
            let dups = yaml_dup_policy(opts);
            let seed = dispatch_hash_seed(bytes);
            stream_tapes!(yc::YamlErrorInfo, |e| yaml_err(fmt, e), |emit| {
                yc::for_each_yaml_doc_tape_with_schema_and_seed_offset(
                    bytes,
                    md,
                    dups,
                    schema,
                    seed,
                    |t| emit(t, None),
                )
            })
        }
        #[cfg(all(feature = "fmt-yaml", feature = "cst"))]
        F::Yaml => for_each_yaml_cst_doc(bytes, fmt, opts, false, |t, fa| {
            check_tape_limits(fmt, opts, t)?;
            Ok(cb(t, fa))
        }),
        _ => with_doc_tape_dyn(bytes, fmt, opts, &mut |t, fa| {
            let _ = cb(t, fa);
        }),
    }
}

#[cfg(all(feature = "fmt-yaml", feature = "cst"))]
fn for_each_yaml_cst_doc(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    first_only: bool,
    mut on_doc: impl FnMut(&TreeTape<'_>, Option<&TreeFacts>) -> Result<bool, SourceError>,
) -> Result<(), SourceError> {
    use fmts::yaml::cst as yc;
    let schema = yaml_schema(opts);
    let dups = yaml_dup_policy(opts);
    let tree = yc::parse_yaml_cst_with_depth_offset(
        source_buf(fmt, bytes)?,
        opts.max_depth.unwrap_or(128),
    )
    .map_err(|(e, off)| ed_at(fmt, e, off))?;
    let n_docs = if first_only {
        1
    } else {
        yc::document_nodes(&tree).len()
    };
    for i in 0..n_docs {
        let (t, fa, _) = yc::project_yaml_document_tape_with_schema(&tree, i, dups, schema)
            .map_err(|e| {
                if dups == yc::DuplicateKeyPolicy::Refuse
                    && e == crate::model::diag::EditError::SyntaxError
                {
                    se(fmt, K::Corrupt, "duplicate key in YAML mapping")
                } else {
                    ed(fmt, e)
                }
            })?;
        if !on_doc(&t, fa.as_ref())? {
            break;
        }
    }
    Ok(())
}

/// Streams zero or more documents in `fmt` as [`TreeTape`]s into `f` (multi-doc for `Ndjson`,
/// `Rfc7464`, `Cbor`, `MsgPack`, `Yaml`; single-doc otherwise).
#[doc(hidden)]
pub fn for_each_doc_tape<E: From<SourceError>>(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    mut f: impl FnMut(&TreeTape<'_>, Option<&TreeFacts>) -> Result<(), E>,
) -> Result<(), E> {
    let mut err: Option<E> = None;
    let res = for_each_doc_tape_dyn(bytes, fmt, opts, &mut |t, fa| match f(t, fa) {
        Ok(()) => true,
        Err(e) => {
            err = Some(e);
            false
        }
    });
    if let Some(e) = err {
        return Err(e);
    }
    res.map_err(Into::into)
}

/// Validates `bytes` as `fmt` (fast native validators -> columnar drain -> [`with_doc_tape`]).
#[doc(hidden)]
pub fn validate_bytes(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(), SourceError> {
    if cancel.is_cancelled() {
        return Err(se(fmt, K::Cancelled, "cancelled"));
    }
    let has_node_cap = opts.max_nodes.is_some();
    let _ = (exec, cancel, has_node_cap);
    match fmt {
        #[cfg(feature = "fmt-json")]
        F::Json if !has_node_cap => {
            fmts::json::validate_parallel(bytes, json_parse_options(opts, true), exec, cancel)
                .map_err(Into::into)
        }
        #[cfg(feature = "fmt-json")]
        F::Jsonc if !has_node_cap => {
            fmts::json::validate_ext::validate_jsonc(bytes, opts.max_depth.unwrap_or(10_000))
                .map_err(|e| retag_src(fmt, e))
        }
        #[cfg(feature = "fmt-json")]
        F::Json5 if !has_node_cap => {
            let md = opts.max_depth.unwrap_or(10_000);
            if let Some(res) = fmts::json::validate_ext::validate_json5_fast(bytes, md) {
                return res.map_err(|e| retag_src(fmt, e));
            }
            #[cfg(feature = "cst")]
            {
                let tree = fmts::json::cst::parse_json_cst_with_depth_offset(
                    source_buf(fmt, bytes)?,
                    fmts::json::cst::JsonDialect::Json5,
                    md,
                )
                .map_err(|(e, off)| ed_at(fmt, e, off))?;
                fmts::json::cst::project_json_tape(&tree)
                    .map(|_| ())
                    .map_err(|e| ed(fmt, e))
            }
            #[cfg(not(feature = "cst"))]
            Err(se(fmt, K::Unsupported, "feature not enabled: cst"))
        }
        #[cfg(feature = "fmt-json")]
        F::Ndjson | F::Rfc7464 if !has_node_cap => {
            let fr = if fmt == F::Ndjson {
                fmts::json::Framing::Ndjson
            } else {
                fmts::json::Framing::Rfc7464
            };
            let so = fmts::json::StreamOptions {
                parse: json_parse_options(opts, true),
                ..Default::default()
            };
            fmts::json::validate_stream(bytes, fr, so, exec, cancel)
                .map(|_| ())
                .map_err(|e| retag_src(fmt, e))
        }
        #[cfg(feature = "fmt-config")]
        F::Toml if !has_node_cap => fmts::toml::validate_with_options_and_seed_offset(
            bytes,
            &toml_options(opts, 0),
            dispatch_hash_seed(bytes),
        )
        .map_err(|(e, off)| ed_at(fmt, e, off)),
        #[cfg(feature = "fmt-config")]
        F::Ini if !has_node_cap => {
            let o = fmts::ini::IniOptions::default();
            fmts::ini::validate_ini_with_options_offset(bytes, o)
                .map_err(|(e, off)| ed_at(fmt, e, off))
        }
        #[cfg(feature = "fmt-config")]
        F::Properties if !has_node_cap => {
            let o = fmts::properties::PropertiesOptions::default();
            fmts::properties::validate_properties_with_options_offset(bytes, o)
                .map_err(|(e, off)| ed_at(fmt, e, off))
        }
        #[cfg(feature = "fmt-config")]
        F::Dotenv if !has_node_cap && !opts.dotenv_expand => {
            let o = fmts::dotenv::DotenvOptions::default();
            fmts::dotenv::validate_dotenv_with_options_offset(bytes, o)
                .map_err(|(e, off)| ed_at(fmt, e, off))
        }
        #[cfg(feature = "fmt-html")]
        F::Html => {
            let mut ho = fmts::html::HtmlParseOptions::default();
            if let Some(d) = opts.max_depth {
                ho.max_depth = d;
            }
            if let Some(n) = opts.max_nodes {
                ho.max_nodes = n;
            }
            fmts::html::validate_html_with_options(bytes, &ho).map_err(|e| {
                let k = match e {
                    fmts::html::HtmlError::DepthExceeded => K::Corrupt,
                    fmts::html::HtmlError::NodeLimitExceeded
                    | fmts::html::HtmlError::OutOfMemory => K::OutOfMemory,
                    fmts::html::HtmlError::InvalidOption(_) => K::InvalidArgument,
                    _ => K::Corrupt,
                };
                se(fmt, k, &format!("{e}"))
            })
        }
        #[cfg(feature = "fmt-config")]
        F::Lua if !has_node_cap => {
            let o = fmts::lua::LuaOptions {
                max_depth: opts.max_depth.unwrap_or(crate::model::DEFAULT_MAX_DEPTH),
                max_nodes: 0,
                ..Default::default()
            };
            if let Some(res) = fmts::lua::validate_lua_fast_offset(bytes, o) {
                return res.map_err(|(e, off)| ed_at(fmt, e, off));
            }
            for_each_doc_tape_dyn(bytes, fmt, opts, &mut |_, _| true)
        }
        #[cfg(feature = "fmt-config")]
        F::Hcl => fmts::hcl::validate_with_limits_offset(bytes, hcl_limits(opts))
            .map_err(|(e, off)| ed_at(fmt, e, off)),
        #[cfg(feature = "fmt-xml")]
        F::Xml if !has_node_cap => fmts::xml::validate_xml_with_depth_offset(
            bytes,
            opts.max_depth.unwrap_or(fmts::xml::cst::MAX_XML_DEPTH),
        )
        .map_err(|(e, off)| ed_at(fmt, e, off)),
        #[cfg(feature = "fmt-markdown")]
        F::Markdown if !has_node_cap => {
            fmts::markdown::validate_markdown(bytes, &markdown_options(opts, false), cancel)
                .map_err(SourceError::from)
        }
        #[cfg(feature = "fmt-yaml")]
        F::Yaml if !has_node_cap => validate_yaml_bytes(bytes, fmt, opts, exec, cancel),
        #[cfg(feature = "fmt-logfmt")]
        F::Logfmt => fmts::logfmt::validate_logfmt_with_options(bytes, logfmt_options(opts)),
        #[cfg(feature = "fmt-binary")]
        F::Cbor => fmts::cbor::validate_stream_with_options(bytes, cbor_options(opts))
            .map_err(SourceError::from),
        #[cfg(feature = "fmt-binary")]
        F::MsgPack => fmts::msgpack::validate_stream_with_options(bytes, msgpack_options(opts))
            .map_err(SourceError::from),
        #[cfg(feature = "fmt-protobuf")]
        F::Protobuf if opts.proto.is_none() => {
            fmts::protobuf::validate_wire_with_options(bytes, protobuf_options(opts))
                .map_err(SourceError::from)
        }
        #[cfg(feature = "fmt-protobuf")]
        F::Textproto => {
            fmts::protobuf::validate_textproto_with_options(bytes, protobuf_options(opts))
                .map_err(|e| e.into_source_error(fmt.name()))
        }
        #[cfg(feature = "fmt-sheet")]
        F::Xlsx | F::Ods => {
            let r = open_sheet(bytes, fmt)?;
            let so = sheet_read_options(&r, opts);
            r.validate(&so, opts.sheet.is_none())
                .map_err(|e| retag_src(fmt, e))
        }
        #[cfg(feature = "fmt-sty")]
        F::Sty => {
            let r: Arc<dyn crate::host::ReadAt> =
                Arc::new(crate::host::OwnedReadAt::from_vec(bytes.to_vec()));
            fmts::sty::validate_sty(r, exec, cancel)
                .map(|_| ())
                .map_err(Into::into)
        }
        #[cfg(feature = "fmt-sqlite")]
        F::Sqlite => fmts::sqlite::validate_sqlite_bytes(bytes, opts.sheet.as_deref(), cancel)
            .map_err(|e| retag_src(fmt, e)),
        #[cfg(feature = "fmt-csv")]
        F::Csv | F::Tsv => {
            fmts::csv::validate_with_options(bytes, csv_options_for(fmt, opts), exec, cancel)
                .map_err(|e| retag_src(fmt, e))
        }
        #[cfg(feature = "__columnar")]
        f if f.caps().flags.contains(C::READ_TABLE) && !f.caps().flags.contains(C::READ_TREE) => {
            read_table_batches(bytes, fmt, opts, exec, cancel).map(|_| ())
        }
        f if f.caps().flags.contains(C::READ_TREE) => {
            for_each_doc_tape_dyn(bytes, fmt, opts, &mut |_, _| true)
        }
        _ => Err(se(fmt, K::Unsupported, "feature not enabled: validator")),
    }
}

#[cfg(feature = "fmt-csv")]
pub(super) fn csv_options_for(fmt: F, opts: &ReadOptions) -> fmts::csv::CsvOptions {
    fmts::csv::CsvOptions {
        delimiter: opts.delimiter.or((fmt == F::Tsv).then_some(b'\t')),
        has_header: opts.csv_header,
        quote: opts.csv_quote.unwrap_or(b'"'),
        all_strings: opts.csv_all_strings,
        comment: opts.csv_comment,
        ..Default::default()
    }
}

/// Reads native tabular formats (`Csv`, `Tsv`, `Parquet`, `ArrowIpc`, `Xlsx`, `Ods`) into [`TableBatches`].
#[cfg(feature = "__columnar")]
pub(crate) fn read_table_batches(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<TableBatches, SourceError> {
    if !fmt.caps().flags.contains(C::READ_TABLE) {
        return Err(se(fmt, K::Unsupported, "format has no table reader"));
    }
    let _ = (bytes, opts, exec, cancel);
    #[cfg(any(
        feature = "fmt-parquet",
        feature = "fmt-orc",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-sty",
        feature = "fmt-sqlite",
        feature = "fmt-markdown"
    ))]
    let rd = || -> Arc<dyn crate::host::ReadAt> {
        Arc::new(crate::host::OwnedReadAt::from_vec(bytes.to_vec()))
    };
    match fmt {
        #[cfg(feature = "fmt-json")]
        F::Ndjson | F::Rfc7464 => {
            let (names, schema) = infer_json_stream_schema(bytes, fmt, opts)?;
            if names.is_empty() {
                return Ok(TableBatches {
                    names,
                    schema,
                    batches: Vec::new(),
                });
            }
            let plan = compile_ndjson_plan(&names, &schema)?;
            let (schema, batches) = scan_json_stream_with_plan(bytes, fmt, plan, exec, cancel)?;
            Ok(TableBatches {
                names,
                schema,
                batches,
            })
        }
        #[cfg(feature = "fmt-logfmt")]
        F::Logfmt => read_logfmt_table_batches(bytes, opts, exec, cancel),
        #[cfg(feature = "fmt-csv")]
        F::Csv | F::Tsv => {
            let (sh, bs) = fmts::csv::read_csv_batches(
                bytes,
                csv_options_for(fmt, opts),
                None,
                Vec::new(),
                exec,
                cancel,
            )
            .map_err(|e| retag_src(fmt, e))?;
            let (names, schema) = sh
                .columns
                .into_iter()
                .map(|c| (c.name, c.logical_type))
                .unzip();
            Ok(TableBatches {
                names,
                schema,
                batches: bs.into_iter().map(|b| b.into_owned()).collect(),
            })
        }
        #[cfg(feature = "fmt-parquet")]
        F::Parquet => {
            let r = rd();
            let p = fmts::parquet::ParquetSource::with_options(
                r,
                fmts::parquet::ParquetReadOptions {
                    target_parallelism: exec.parallelism(),
                    ..Default::default()
                },
            )?;
            let names = p.file_schema().iter().map(|m| m.name.clone()).collect();
            let schema = p.logical_schema();
            let batches = fmts::parquet::read_parquet_source_batches(&p, exec, cancel)?;
            Ok(TableBatches {
                names,
                schema,
                batches,
            })
        }
        #[cfg(feature = "fmt-orc")]
        F::Orc => {
            let r = rd();
            let p = fmts::orc::OrcSource::new(Arc::clone(&r), None, Vec::new(), None)?;
            let names = p.file_schema().iter().map(|m| m.name.clone()).collect();
            let schema = p.logical_schema();
            let batches = fmts::orc::read_orc_source_batches(&p, exec, cancel)?;
            Ok(TableBatches {
                names,
                schema,
                batches,
            })
        }
        #[cfg(feature = "fmt-arrow")]
        F::ArrowIpc => {
            if cancel.is_cancelled() {
                return Err(se(fmt, K::Cancelled, "cancelled"));
            }
            let (sh, batches) = if bytes.starts_with(fmts::arrow::ARROW_MAGIC) {
                fmts::arrow::read_arrow_file(rd(), Default::default(), exec, cancel)?
            } else {
                fmts::arrow::read_arrow_stream(bytes, Default::default())?
            };
            if cancel.is_cancelled() {
                return Err(se(fmt, K::Cancelled, "cancelled"));
            }
            Ok(TableBatches {
                names: sh.fields.iter().map(|f| f.name.clone()).collect(),
                schema: sh.logical_types(),
                batches,
            })
        }
        #[cfg(feature = "fmt-avro")]
        F::Avro => {
            if cancel.is_cancelled() {
                return Err(se(fmt, K::Cancelled, "cancelled"));
            }
            let (meta, batches) = fmts::avro::read_avro_file(rd(), Default::default(), cancel)?;
            Ok(TableBatches {
                names: meta.schema.column_names(),
                schema: meta.schema.logical_types(),
                batches,
            })
        }
        #[cfg(feature = "fmt-sty")]
        F::Sty => {
            let (meta, batches) =
                fmts::sty::read_sty_batches(rd(), Default::default(), exec, cancel)?;
            Ok(TableBatches {
                names: meta.column_names(),
                schema: meta.logical_types(),
                batches,
            })
        }
        #[cfg(feature = "fmt-sheet")]
        F::Xlsx | F::Ods => {
            let r = open_sheet(bytes, fmt)?;
            let (sh, batches) = r
                .read_batches(&sheet_read_options(&r, opts))
                .map_err(|e| retag_src(fmt, e))?;
            let (names, schema) = sh
                .columns
                .into_iter()
                .map(|c| (c.name, c.logical_type))
                .unzip();
            Ok(TableBatches {
                names,
                schema,
                batches,
            })
        }
        #[cfg(feature = "fmt-sqlite")]
        F::Sqlite => {
            let (names, schema, batches) = fmts::sqlite::read_sqlite_batches_projected(
                rd(),
                opts.sheet.as_deref(),
                None,
                exec,
                cancel,
            )
            .map_err(|e| retag_src(fmt, e))?;
            Ok(TableBatches {
                names,
                schema,
                batches,
            })
        }
        #[cfg(feature = "fmt-markdown")]
        F::Markdown => {
            let res = read_markdown_table_read_at(rd(), opts, false, exec, cancel)?;
            Ok(TableBatches {
                names: res.names,
                schema: res.schema,
                batches: res.batches,
            })
        }
        _ => Err(se(fmt, K::Unsupported, "feature not enabled: table reader")),
    }
}

#[cfg(all(feature = "fmt-json", feature = "__columnar"))]
pub(super) fn infer_json_stream_schema(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
) -> Result<(Vec<String>, Vec<LogicalType>), SourceError> {
    let (names, mut schema) = infer_json_stream_schema_raw(bytes, fmt, opts)?;
    for ty in &mut schema {
        if *ty == LogicalType::Null {
            *ty = LogicalType::Utf8;
        }
    }
    Ok((names, schema))
}

#[cfg(all(feature = "fmt-json", feature = "__columnar"))]
pub(super) fn infer_json_stream_schema_raw(
    bytes: &[u8],
    fmt: F,
    opts: &ReadOptions,
) -> Result<(Vec<String>, Vec<LogicalType>), SourceError> {
    use crate::model::columnar::widen_logical_type;
    use crate::model::{NodeKind as NK, node_flags};
    let (mut names, mut schema, mut sc) = (Vec::new(), Vec::new(), Vec::new());
    let mut name_to_idx: alloc::collections::BTreeMap<String, usize> =
        alloc::collections::BTreeMap::new();
    for_each_doc_tape::<SourceError>(bytes, fmt, opts, |tape, _| {
        let nodes = tape.nodes();
        if nodes.first().and_then(|n| n.kind()) != Some(NK::Object) {
            return Err(se(
                fmt,
                K::TypeMismatch,
                "JSON stream table reader requires top-level JSON objects",
            ));
        }
        let (end, mut ki) = ((nodes[0].n() as usize).min(nodes.len()), 1usize);
        while ki < end {
            let vi = tape.next_sibling(ki);
            if vi >= end {
                break;
            }
            let (kn, vn) = (nodes[ki], nodes[vi]);
            let kb = if (kn.flags() & node_flags::NEEDS_DECODE) == 0 {
                tape.raw_bytes(kn).unwrap_or(&[])
            } else {
                sc.clear();
                let _ = tape.decode_string(kn, &mut sc);
                sc.as_slice()
            };
            let key = core::str::from_utf8(kb).unwrap_or("");
            let ty = match vn.kind() {
                Some(NK::Null) => LogicalType::Null,
                Some(NK::True | NK::False) => LogicalType::Bool,
                Some(NK::Int) => LogicalType::Int64,
                Some(NK::Uint) => LogicalType::UInt64,
                Some(NK::Float) => LogicalType::Float64,
                Some(NK::String) => LogicalType::Utf8,
                Some(NK::Number) if (vn.flags() & node_flags::HAS_FRAC_OR_EXP) != 0 => {
                    LogicalType::Float64
                }
                Some(NK::Number) => {
                    let raw = tape
                        .raw_bytes(vn)
                        .and_then(|b| core::str::from_utf8(b).ok())
                        .unwrap_or("");
                    if raw.parse::<i64>().is_ok() {
                        LogicalType::Int64
                    } else if raw.parse::<u64>().is_ok() {
                        LogicalType::UInt64
                    } else if raw.parse::<i128>().is_ok()
                        && raw.strip_prefix('-').unwrap_or(raw).len() <= 38
                    {
                        LogicalType::Decimal {
                            precision: 38,
                            scale: 0,
                        }
                    } else if raw.parse::<f64>().is_ok_and(f64::is_finite) {
                        LogicalType::Float64
                    } else {
                        LogicalType::Variant
                    }
                }
                _ => LogicalType::Variant,
            };
            if let Some(&pos) = name_to_idx.get(key) {
                schema[pos] = widen_logical_type(&schema[pos], &ty);
            } else {
                let idx = names.len();
                let owned = String::from(key);
                name_to_idx.insert(owned.clone(), idx);
                names.push(owned);
                schema.push(ty);
            }
            ki = tape.next_sibling(vi);
        }
        Ok(())
    })?;
    Ok((names, schema))
}

#[cfg(all(feature = "fmt-json", feature = "__columnar"))]
pub(super) fn compile_ndjson_plan(
    names: &[String],
    schema: &[LogicalType],
) -> Result<crate::model::columnar::ProjectionPlan, SourceError> {
    use crate::model::columnar::{
        ColSpec, NumericDriftMode, ProjectionPlan, col_spec_for_logical_type,
    };
    use crate::model::format::Duplicates;
    let paths: Vec<[&str; 1]> = names.iter().map(|n| [n.as_str()]).collect();
    let specs: Vec<(&[&str], ColSpec)> = paths
        .iter()
        .zip(schema)
        .map(|(p, t)| (p.as_slice(), col_spec_for_logical_type(t, false)))
        .collect();
    ProjectionPlan::compile(&specs, Duplicates::Last, NumericDriftMode::Sql3vl)
}

#[cfg(all(feature = "fmt-json", feature = "__columnar"))]
pub(super) fn scan_json_stream_with_plan(
    bytes: &[u8],
    fmt: F,
    plan: crate::model::columnar::ProjectionPlan,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(Vec<LogicalType>, Vec<OwnedBatch>), SourceError> {
    use crate::model::columnar::DynMorselSource;
    let framing = if fmt == F::Rfc7464 {
        fmts::json::Framing::Rfc7464
    } else {
        fmts::json::Framing::Ndjson
    };
    let scan_opts = fmts::json::NdjsonScanOptions {
        framing,
        ..fmts::json::NdjsonScanOptions::default()
    };
    let src = fmts::json::NdjsonSource::new(bytes, plan, scan_opts)?;
    let out_schema = src.projected_types().to_vec();
    let next_idx = core::sync::atomic::AtomicUsize::new(0);
    let batches = <dyn DynMorselSource<'static>>::drain_parallel(
        &out_schema,
        src.num_morsels().max(1),
        exec,
        cancel,
        || se(fmt, K::Cancelled, "cancelled"),
        || src.new_worker_state(),
        || {
            src.claim_morsel().map(|m| {
                (
                    next_idx.fetch_add(1, core::sync::atomic::Ordering::Relaxed),
                    m,
                )
            })
        },
        |m, st, out| {
            src.next_batch(m, st, out, cancel).map_err(|e| {
                let s = SourceError::from(e);
                se(fmt, s.kind, &s.message)
            })
        },
    )?;
    Ok((
        out_schema,
        batches.into_iter().map(|b| b.into_owned()).collect(),
    ))
}

#[cfg(all(feature = "fmt-logfmt", feature = "__columnar"))]
fn read_logfmt_table_batches(
    bytes: &[u8],
    opts: &ReadOptions,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<TableBatches, SourceError> {
    let res = fmts::logfmt::table::read_logfmt_table_batches_parallel(
        bytes,
        logfmt_options(opts),
        exec,
        cancel,
    )?;
    Ok(TableBatches {
        names: res.names,
        schema: res.schema,
        batches: res.batches,
    })
}
