//! Pure `no_std + alloc` SQL table-function (`read_*`) specification parser and validator.
//!
//! Stores strictly core `no_std` types (`FormatId`, `Option<u8>`, `String`, `bool`) with **zero**
//! `#[cfg(feature = "fmt-...")]` gates so option validation works identically under every Cargo
//! feature combination.

#![forbid(unsafe_code)]

use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec;
use alloc::vec::Vec;

use crate::lang::sql::SqlError;
use crate::lang::{CompileErrorKind, did_you_mean};
use crate::model::columnar::ScalarValue;
use crate::model::format::FormatId;

/// All 33 built-in SQL file/document table-function names.
pub use crate::ir::{KNOWN_TABLE_FUNCS, canonical_tvf_arg_name};

/// Row-vs-document projection mode for SQL table functions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum ReadMode {
    /// Tabular / schema-inferred row mode (default for `read_file` and `read_<fmt>`).
    #[default]
    Rows,
    /// Uniform document mode `(_file, _format, _doc_index, doc Variant)` (default for `read_docs`).
    Doc,
}

/// Input decompression policy for SQL table functions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum CompressionOpt {
    /// Auto-detect compression from magic bytes and strip double compression extensions.
    #[default]
    Auto,
    /// Disable automatic decompression and do not strip compression extensions.
    None,
    /// Force gzip decompression.
    Gzip,
    /// Force Zstandard decompression.
    Zstd,
    /// Force LZ4 frame decompression.
    Lz4,
    /// Force bzip2 decompression.
    Bzip2,
    /// Force XZ / LZMA2 decompression.
    Xz,
}

/// Validated, feature-independent specification for a SQL `read_*` table function call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableFuncSpec {
    /// Canonical lowercased function name (e.g. `"read_csv"`, `"read_docs"`).
    pub func_name: &'static str,
    /// Non-empty list of file paths or glob patterns from positional argument 0.
    pub patterns: Vec<String>,
    /// Fixed format implied by `read_<fmt>` or explicit `format = '...'` on `read_file`/`read_docs`.
    /// `None` for untyped `read_file`/`read_docs` and generic `read_sheet`.
    pub format: Option<FormatId>,
    /// `true` when invoked via generic `read_sheet(...)` (constrained to `Xlsx | Ods`).
    pub is_sheet_generic: bool,
    /// `true` when invoked via `read_docs(...)`.
    pub is_read_docs: bool,
    /// Row vs uniform document projection mode.
    pub mode: ReadMode,
    /// Whether `_file` is visible (`hidden = false`) in `SELECT *` (defaults `true` on `read_docs`).
    pub filename: bool,
    /// Whether `_format` is visible (`hidden = false`) in `SELECT *` (defaults `true` on `read_docs`).
    pub format_col: bool,
    /// Union heterogeneous schemas by column name, null-padding missing columns.
    pub union_by_name: bool,
    /// Discover and attach Hive `key=value/` directory partition columns (default `true`).
    pub hive_partitioning: bool,
    /// Explicit input compression option (default [`CompressionOpt::Auto`]).
    pub compression: CompressionOpt,
    // CSV / TSV options
    /// Single-byte field separator override (`delimiter`).
    pub delimiter: Option<u8>,
    /// Single-byte quote character override (`quote`).
    pub quote: Option<u8>,
    /// Header-row presence override (`header`, valid on CSV/TSV and spreadsheets).
    pub header: Option<bool>,
    /// Disable CSV/TSV and Markdown-table type inference and read all columns as `Utf8` (`all_strings`).
    pub all_strings: Option<bool>,
    /// Single-byte comment-line prefix (`comment`).
    pub comment: Option<u8>,
    /// Tolerate ragged CSV/TSV rows (`ragged`).
    pub ragged: Option<bool>,
    // Markdown options
    /// Compact `u8` matching `MarkdownView::as_u8()` (`0..=6`).
    pub md_view: Option<u8>,
    // Sheet / SQLite / Markdown options
    /// Worksheet name/index or SQLite table name (`sheet`, or `table` on `read_sqlite`).
    pub sheet: Option<String>,
    /// Read and union all visible worksheets/tables (`all_sheets`, default `false`).
    pub all_sheets: bool,
    /// Evaluate spreadsheet formulas through the dependency DAG (`eval_formulas`).
    pub eval_formulas: Option<bool>,
    // Protobuf options
    /// Path to `.proto` schema file (`proto`).
    pub proto: Option<String>,
    /// Root protobuf message name (`message`).
    pub message: Option<String>,
    // YAML / CBOR / MsgPack options
    /// Stream all documents in multi-document YAML/CBOR/MsgPack files (`multi_doc`, default `true`).
    pub multi_doc: bool,
    /// Compact `u8` matching `ReadOptions::yaml_schema` (`0` = core, `1` = json, `2` = failsafe, `3` = 1.1).
    pub yaml_schema: Option<u8>,
    // Dotenv options
    /// Expand intra-file `$VAR`/`${VAR}` references in `.env` files (`expand_env`, default `false`).
    pub expand_env: bool,
}

#[derive(Clone, Copy)]
struct FuncMeta {
    canonical: &'static str,
    fixed_fmt: Option<FormatId>,
    is_sheet_generic: bool,
    is_read_docs: bool,
    allows_format_opt: bool,
}

fn lookup_func(name_lower: &str) -> Option<FuncMeta> {
    use FormatId as F;
    let mk = |canonical: &'static str, fixed_fmt: Option<FormatId>| FuncMeta {
        canonical,
        fixed_fmt,
        is_sheet_generic: false,
        is_read_docs: false,
        allows_format_opt: false,
    };
    Some(match name_lower {
        "read_file" => FuncMeta {
            canonical: "read_file",
            fixed_fmt: None,
            is_sheet_generic: false,
            is_read_docs: false,
            allows_format_opt: true,
        },
        "read_docs" => FuncMeta {
            canonical: "read_docs",
            fixed_fmt: None,
            is_sheet_generic: false,
            is_read_docs: true,
            allows_format_opt: true,
        },
        "read_json" => mk("read_json", Some(F::Json)),
        "read_jsonc" => mk("read_jsonc", Some(F::Jsonc)),
        "read_json5" => mk("read_json5", Some(F::Json5)),
        "read_ndjson" => mk("read_ndjson", Some(F::Ndjson)),
        "read_json_seq" => mk("read_json_seq", Some(F::Rfc7464)),
        "read_csv" => mk("read_csv", Some(F::Csv)),
        "read_tsv" => mk("read_tsv", Some(F::Tsv)),
        "read_parquet" => mk("read_parquet", Some(F::Parquet)),
        "read_orc" => mk("read_orc", Some(F::Orc)),
        "read_arrow" => mk("read_arrow", Some(F::ArrowIpc)),
        "read_avro" => mk("read_avro", Some(F::Avro)),
        "read_sty" => mk("read_sty", Some(F::Sty)),
        "read_sqlite" => mk("read_sqlite", Some(F::Sqlite)),
        "read_logfmt" => mk("read_logfmt", Some(F::Logfmt)),
        "read_yaml" => mk("read_yaml", Some(F::Yaml)),
        "read_toml" => mk("read_toml", Some(F::Toml)),
        "read_hcl" => mk("read_hcl", Some(F::Hcl)),
        "read_xml" => mk("read_xml", Some(F::Xml)),
        "read_html" => mk("read_html", Some(F::Html)),
        "read_markdown" => mk("read_markdown", Some(F::Markdown)),
        "read_sheet" => FuncMeta {
            canonical: "read_sheet",
            fixed_fmt: None,
            is_sheet_generic: true,
            is_read_docs: false,
            allows_format_opt: false,
        },
        "read_xlsx" => mk("read_xlsx", Some(F::Xlsx)),
        "read_ods" => mk("read_ods", Some(F::Ods)),
        "read_ini" => mk("read_ini", Some(F::Ini)),
        "read_dotenv" => mk("read_dotenv", Some(F::Dotenv)),
        "read_properties" => mk("read_properties", Some(F::Properties)),
        "read_lua" => mk("read_lua", Some(F::Lua)),
        "read_cbor" => mk("read_cbor", Some(F::Cbor)),
        "read_msgpack" => mk("read_msgpack", Some(F::MsgPack)),
        "read_protobuf" => mk("read_protobuf", Some(F::Protobuf)),
        "read_textproto" => mk("read_textproto", Some(F::Textproto)),
        _ => return None,
    })
}

#[derive(Clone, Copy)]
enum FormatConstraint {
    Any,
    Sheet,
    Exact(FormatId),
}

impl FormatConstraint {
    #[inline]
    fn allows_csv(self) -> bool {
        matches!(self, Self::Any | Self::Exact(FormatId::Csv | FormatId::Tsv))
    }

    #[inline]
    fn allows_sheet(self) -> bool {
        matches!(
            self,
            Self::Any | Self::Sheet | Self::Exact(FormatId::Xlsx | FormatId::Ods)
        )
    }

    #[inline]
    fn allows_markdown(self) -> bool {
        matches!(self, Self::Any | Self::Exact(FormatId::Markdown))
    }

    #[inline]
    fn allows_sqlite(self) -> bool {
        matches!(self, Self::Any | Self::Exact(FormatId::Sqlite))
    }

    #[inline]
    fn allows_protobuf(self) -> bool {
        matches!(self, Self::Any | Self::Exact(FormatId::Protobuf))
    }

    #[inline]
    fn allows_multi_doc(self) -> bool {
        matches!(
            self,
            Self::Any | Self::Exact(FormatId::Yaml | FormatId::Cbor | FormatId::MsgPack)
        )
    }

    #[inline]
    fn allows_yaml(self) -> bool {
        matches!(self, Self::Any | Self::Exact(FormatId::Yaml))
    }

    #[inline]
    fn allows_dotenv(self) -> bool {
        matches!(self, Self::Any | Self::Exact(FormatId::Dotenv))
    }

    #[inline]
    fn allows_option(self, opt: &str) -> bool {
        match opt {
            "delimiter" | "quote" | "comment" | "ragged" => self.allows_csv(),
            "header" => self.allows_csv() || self.allows_sheet(),
            "all_strings" => self.allows_csv() || self.allows_markdown(),
            "view" => self.allows_markdown(),
            "table" => self.allows_sqlite(),
            "sheet" => self.allows_sheet() || self.allows_sqlite() || self.allows_markdown(),
            "all_sheets" => self.allows_sheet() || self.allows_markdown(),
            "eval_formulas" => self.allows_sheet(),
            "proto" | "message" => self.allows_protobuf(),
            "multi_doc" => self.allows_multi_doc(),
            "yaml_schema" => self.allows_yaml(),
            "expand_env" => self.allows_dotenv(),
            _ => true,
        }
    }
}

const ALL_KNOWN_CANONICAL_OPTS: &[&str] = &[
    "filename",
    "format_col",
    "union_by_name",
    "hive_partitioning",
    "mode",
    "format",
    "compression",
    "delimiter",
    "quote",
    "header",
    "all_strings",
    "comment",
    "ragged",
    "view",
    "sheet",
    "table",
    "all_sheets",
    "eval_formulas",
    "proto",
    "message",
    "multi_doc",
    "yaml_schema",
    "expand_env",
];

fn valid_options_for(meta: FuncMeta, constraint: FormatConstraint) -> Vec<&'static str> {
    let mut opts = vec![
        "filename",
        "format_col",
        "union_by_name",
        "hive_partitioning",
        "mode",
        "compression",
    ];
    if meta.allows_format_opt {
        opts.push("format");
    }
    if constraint.allows_csv() {
        opts.extend_from_slice(&[
            "delimiter",
            "quote",
            "header",
            "all_strings",
            "comment",
            "ragged",
        ]);
    }
    if constraint.allows_sheet() {
        if !opts.contains(&"header") {
            opts.push("header");
        }
        opts.extend_from_slice(&["sheet", "all_sheets", "eval_formulas"]);
    }
    if constraint.allows_markdown() {
        opts.push("view");
        if !opts.contains(&"all_strings") {
            opts.push("all_strings");
        }
        if !opts.contains(&"sheet") {
            opts.push("sheet");
        }
        if !opts.contains(&"all_sheets") {
            opts.push("all_sheets");
        }
    }
    if constraint.allows_sqlite() {
        opts.push("table");
        if !opts.contains(&"sheet") {
            opts.push("sheet");
        }
    }
    if constraint.allows_protobuf() {
        opts.extend_from_slice(&["proto", "message"]);
    }
    if constraint.allows_multi_doc() {
        opts.push("multi_doc");
    }
    if constraint.allows_yaml() {
        opts.push("yaml_schema");
    }
    if constraint.allows_dotenv() {
        opts.push("expand_env");
    }
    opts
}

#[inline]
fn sem(offset: usize, msg: impl Into<String>) -> SqlError {
    SqlError::new(offset, CompileErrorKind::Semantic, msg)
}

fn expect_bool(func: &str, opt: &str, val: &ScalarValue, offset: usize) -> Result<bool, SqlError> {
    match val {
        ScalarValue::Bool(b) => Ok(*b),
        _ => Err(sem(
            offset,
            format!("{func}: option '{opt}' expects a boolean (true/false)"),
        )),
    }
}

fn expect_str<'a>(
    func: &str,
    opt: &str,
    val: &'a ScalarValue,
    offset: usize,
) -> Result<&'a str, SqlError> {
    match val {
        ScalarValue::Utf8(s) => Ok(s.as_str()),
        _ => Err(sem(
            offset,
            format!("{func}: option '{opt}' expects a string"),
        )),
    }
}

fn expect_single_byte(
    func: &str,
    opt: &str,
    val: &ScalarValue,
    allow_tab_escape: bool,
    offset: usize,
) -> Result<u8, SqlError> {
    let s = expect_str(func, opt, val, offset)?;
    if allow_tab_escape && s == "\\t" {
        return Ok(b'\t');
    }
    let bytes = s.as_bytes();
    if bytes.len() == 1 {
        Ok(bytes[0])
    } else {
        Err(sem(
            offset,
            format!("{func}: option '{opt}' must be a single ASCII byte"),
        ))
    }
}

fn parse_markdown_view_code(s: &str) -> Option<u8> {
    if s.eq_ignore_ascii_case("sections") || s.eq_ignore_ascii_case("section") {
        Some(0)
    } else if s.eq_ignore_ascii_case("tables") || s.eq_ignore_ascii_case("table") {
        Some(1)
    } else if s.eq_ignore_ascii_case("code") {
        Some(2)
    } else if s.eq_ignore_ascii_case("links") || s.eq_ignore_ascii_case("link") {
        Some(3)
    } else if s.eq_ignore_ascii_case("tasks") || s.eq_ignore_ascii_case("task") {
        Some(4)
    } else if s.eq_ignore_ascii_case("frontmatter") || s.eq_ignore_ascii_case("fm") {
        Some(5)
    } else if s.eq_ignore_ascii_case("chunks") || s.eq_ignore_ascii_case("chunk") {
        Some(6)
    } else {
        None
    }
}

fn parse_yaml_schema_code(s: &str) -> Option<u8> {
    if s.eq_ignore_ascii_case("core")
        || s.eq_ignore_ascii_case("1.2")
        || s.eq_ignore_ascii_case("yaml12")
    {
        Some(0)
    } else if s.eq_ignore_ascii_case("json") {
        Some(1)
    } else if s.eq_ignore_ascii_case("failsafe") {
        Some(2)
    } else if s.eq_ignore_ascii_case("1.1")
        || s.eq_ignore_ascii_case("yaml1.1")
        || s.eq_ignore_ascii_case("yaml11")
        || s.eq_ignore_ascii_case("yaml-1.1")
    {
        Some(3)
    } else {
        None
    }
}

fn parse_compression(s: &str) -> Option<CompressionOpt> {
    match s.trim().to_ascii_lowercase().as_str() {
        "auto" => Some(CompressionOpt::Auto),
        "none" => Some(CompressionOpt::None),
        "gzip" | "gz" => Some(CompressionOpt::Gzip),
        "zstd" | "zst" => Some(CompressionOpt::Zstd),
        "lz4" => Some(CompressionOpt::Lz4),
        "bzip2" | "bz2" => Some(CompressionOpt::Bzip2),
        "xz" | "lzma2" => Some(CompressionOpt::Xz),
        _ => None,
    }
}

fn parse_patterns(
    func: &str,
    positional: &[ScalarValue],
    offset: usize,
) -> Result<Vec<String>, SqlError> {
    if positional.is_empty() {
        return Err(sem(
            offset,
            format!("{func}: requires a file path or glob pattern argument"),
        ));
    }
    if positional.len() > 1 {
        return Err(sem(
            offset,
            format!(
                "{func}: expected 1 positional argument, got {}",
                positional.len()
            ),
        ));
    }
    match &positional[0] {
        ScalarValue::Utf8(s) => {
            if s.is_empty() {
                return Err(sem(
                    offset,
                    format!("{func}: file pattern must not be empty"),
                ));
            }
            Ok(vec![s.clone()])
        }
        ScalarValue::List(items) => {
            if items.is_empty() {
                return Err(sem(
                    offset,
                    format!("{func}: file pattern list must not be empty"),
                ));
            }
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                match item {
                    ScalarValue::Utf8(s) if !s.is_empty() => out.push(s.clone()),
                    ScalarValue::Utf8(_) => {
                        return Err(sem(
                            offset,
                            format!("{func}: file pattern list elements must not be empty"),
                        ));
                    }
                    _ => {
                        return Err(sem(
                            offset,
                            format!(
                                "{func}: file pattern list elements must be string paths or globs"
                            ),
                        ));
                    }
                }
            }
            Ok(out)
        }
        _ => Err(sem(
            offset,
            format!("{func}: first argument must be a string path/glob or list of strings"),
        )),
    }
}

impl TableFuncSpec {
    /// Parses and validates a SQL table-function call (`name`, evaluated `positional` and `named`
    /// arguments, and source byte `offset`) into a strongly-typed [`TableFuncSpec`].
    pub fn parse(
        name: &str,
        positional: &[ScalarValue],
        named: &[(String, ScalarValue)],
        offset: usize,
    ) -> Result<Self, SqlError> {
        let lower_name = name.to_ascii_lowercase();
        let Some(meta) = lookup_func(&lower_name) else {
            let msg = match did_you_mean(&lower_name, KNOWN_TABLE_FUNCS.iter().copied()) {
                Some(cand) => format!("unknown table function '{name}'; did you mean '{cand}'?"),
                None => format!("unknown table function '{name}'"),
            };
            return Err(sem(offset, msg));
        };
        let func = meta.canonical;
        let patterns = parse_patterns(func, positional, offset)?;

        // Normalize named options and check for duplicate keys (including aliases).
        let mut norm_named: Vec<(alloc::borrow::Cow<'_, str>, &str, &ScalarValue)> =
            Vec::with_capacity(named.len());
        for (raw_k, v) in named {
            let canon = crate::ir::canonical_tvf_arg_name(func, raw_k);
            if norm_named.iter().any(|(existing, _, _)| existing == &canon) {
                return Err(sem(
                    offset,
                    format!("{func}: duplicate option '{raw_k}' (canonical: '{canon}')"),
                ));
            }
            norm_named.push((canon, raw_k.as_str(), v));
        }

        // Resolve `format` option first so format-scoped validation applies even on
        // `read_file(..., format = '...', ...)`.
        let mut resolved_format = meta.fixed_fmt;
        for (canon, _, val) in &norm_named {
            if canon == "format" {
                if !meta.allows_format_opt {
                    return Err(sem(
                        offset,
                        format!(
                            "{func}: 'format' option is only supported on read_file and read_docs"
                        ),
                    ));
                }
                let s = expect_str(func, "format", val, offset)?;
                let Some(fmt) = FormatId::from_name(s) else {
                    return Err(sem(offset, format!("{func}: unknown format '{s}'")));
                };
                resolved_format = Some(fmt);
            }
        }

        let constraint = if meta.is_sheet_generic {
            FormatConstraint::Sheet
        } else if let Some(f) = resolved_format {
            FormatConstraint::Exact(f)
        } else {
            FormatConstraint::Any
        };
        let mut spec = Self {
            func_name: func,
            patterns,
            format: resolved_format,
            is_sheet_generic: meta.is_sheet_generic,
            is_read_docs: meta.is_read_docs,
            mode: if meta.is_read_docs {
                ReadMode::Doc
            } else {
                ReadMode::Rows
            },
            filename: meta.is_read_docs,
            format_col: meta.is_read_docs,
            union_by_name: false,
            hive_partitioning: true,
            compression: CompressionOpt::Auto,
            delimiter: None,
            quote: None,
            header: None,
            all_strings: None,
            comment: None,
            ragged: None,
            md_view: None,
            sheet: None,
            all_sheets: false,
            eval_formulas: None,
            proto: None,
            message: None,
            multi_doc: true,
            yaml_schema: None,
            expand_env: false,
        };

        for (canon, raw_k, val) in &norm_named {
            spec.apply_table_func_option(meta, constraint, canon.as_ref(), raw_k, val, offset)?;
        }
        spec.validate_table_func_spec(resolved_format, offset)?;
        Ok(spec)
    }

    fn apply_table_func_option(
        &mut self,
        meta: FuncMeta,
        constraint: FormatConstraint,
        canon: &str,
        raw_k: &str,
        val: &ScalarValue,
        offset: usize,
    ) -> Result<(), SqlError> {
        let func = self.func_name;
        let reject_incompat = |opt: &str| {
            let target = if meta.allows_format_opt
                && let Some(fmt) = self.format
            {
                format!("format '{}'", fmt.name())
            } else {
                String::from(func)
            };
            Err(sem(
                offset,
                format!("{func}: option '{opt}' is not supported for {target}"),
            ))
        };
        if !constraint.allows_option(canon) {
            return reject_incompat(canon);
        }
        let expect_non_empty_str = |opt: &str, v: &ScalarValue| -> Result<String, SqlError> {
            let s = expect_str(func, opt, v, offset)?;
            if s.is_empty() {
                return Err(sem(
                    offset,
                    format!("{func}: option '{opt}' must not be empty"),
                ));
            }
            Ok(String::from(s))
        };
        let parse_sheet_index = |n: Result<usize, _>, disp: &dyn core::fmt::Display| {
            n.map(|idx| idx.to_string()).map_err(|_| {
                sem(
                    offset,
                    format!("{func}: option 'sheet' index {disp} is out of range"),
                )
            })
        };

        match canon {
            "format" => {} // already resolved before option loop
            "filename" => self.filename = expect_bool(func, raw_k, val, offset)?,
            "format_col" => self.format_col = expect_bool(func, raw_k, val, offset)?,
            "union_by_name" => self.union_by_name = expect_bool(func, raw_k, val, offset)?,
            "hive_partitioning" => self.hive_partitioning = expect_bool(func, raw_k, val, offset)?,
            "mode" => {
                let s = expect_str(func, "mode", val, offset)?;
                if s.eq_ignore_ascii_case("rows") {
                    if meta.is_read_docs {
                        return Err(sem(
                            offset,
                            "read_docs: mode = 'rows' is not supported (use read_file for row mode)",
                        ));
                    }
                    self.mode = ReadMode::Rows;
                } else if s.eq_ignore_ascii_case("doc") {
                    self.mode = ReadMode::Doc;
                } else {
                    return Err(sem(
                        offset,
                        format!("{func}: invalid mode '{s}' (expected 'rows' or 'doc')"),
                    ));
                }
            }
            "compression" => {
                let s = expect_str(func, "compression", val, offset)?;
                self.compression = parse_compression(s).ok_or_else(|| {
                    sem(
                        offset,
                        format!(
                            "{func}: invalid compression '{s}' (expected one of: auto, none, gzip, zstd, lz4, bzip2, xz)"
                        ),
                    )
                })?;
            }
            "delimiter" => {
                self.delimiter = Some(expect_single_byte(func, "delimiter", val, true, offset)?);
            }
            "quote" => {
                self.quote = Some(expect_single_byte(func, "quote", val, false, offset)?);
            }
            "header" => self.header = Some(expect_bool(func, "header", val, offset)?),
            "all_strings" => {
                self.all_strings = Some(expect_bool(func, "all_strings", val, offset)?)
            }
            "comment" => {
                self.comment = Some(expect_single_byte(func, "comment", val, false, offset)?);
            }
            "ragged" => self.ragged = Some(expect_bool(func, "ragged", val, offset)?),
            "view" => {
                let s = expect_str(func, "view", val, offset)?;
                self.md_view = Some(parse_markdown_view_code(s).ok_or_else(|| {
                    sem(
                        offset,
                        format!(
                            "{func}: invalid markdown view '{s}' (expected one of: sections, tables, code, links, tasks, frontmatter, chunks)"
                        ),
                    )
                })?);
            }
            "table" => {
                if self.sheet.is_some() {
                    return Err(sem(
                        offset,
                        format!("{func}: cannot specify both 'table' and 'sheet'"),
                    ));
                }
                self.sheet = Some(expect_non_empty_str("table", val)?);
            }
            "sheet" => {
                if self.sheet.is_some() {
                    return Err(sem(
                        offset,
                        format!("{func}: cannot specify both 'table' and 'sheet'"),
                    ));
                }
                let sqlite_only = matches!(constraint, FormatConstraint::Exact(FormatId::Sqlite));
                match val {
                    ScalarValue::Utf8(_) => {
                        self.sheet = Some(expect_non_empty_str(raw_k, val)?);
                    }
                    ScalarValue::Int64(n) if !sqlite_only => {
                        self.sheet = Some(parse_sheet_index(usize::try_from(*n), n)?);
                    }
                    ScalarValue::Int32(n) if !sqlite_only => {
                        self.sheet = Some(parse_sheet_index(usize::try_from(*n), n)?);
                    }
                    ScalarValue::UInt64(n) if !sqlite_only => {
                        self.sheet = Some(parse_sheet_index(usize::try_from(*n), n)?);
                    }
                    _ if sqlite_only => {
                        return Err(sem(
                            offset,
                            format!("{func}: option '{raw_k}' expects a table name string"),
                        ));
                    }
                    _ => {
                        return Err(sem(
                            offset,
                            format!(
                                "{func}: option 'sheet' expects a sheet name string or non-negative integer index"
                            ),
                        ));
                    }
                }
            }
            "all_sheets" => self.all_sheets = expect_bool(func, "all_sheets", val, offset)?,
            "eval_formulas" => {
                self.eval_formulas = Some(expect_bool(func, "eval_formulas", val, offset)?)
            }
            "proto" => self.proto = Some(expect_non_empty_str("proto", val)?),
            "message" => self.message = Some(expect_non_empty_str("message", val)?),
            "multi_doc" => self.multi_doc = expect_bool(func, "multi_doc", val, offset)?,
            "yaml_schema" => {
                let s = expect_str(func, "yaml_schema", val, offset)?;
                self.yaml_schema = Some(parse_yaml_schema_code(s).ok_or_else(|| {
                    sem(
                        offset,
                        format!(
                            "{func}: invalid yaml_schema '{s}' (expected one of: core, json, failsafe, 1.1)"
                        ),
                    )
                })?);
            }
            "expand_env" => self.expand_env = expect_bool(func, "expand_env", val, offset)?,
            other => {
                if ALL_KNOWN_CANONICAL_OPTS.contains(&other) {
                    return reject_incompat(raw_k);
                }
                let valid_opts = valid_options_for(meta, constraint);
                let msg = match did_you_mean(other, valid_opts.iter().copied()) {
                    Some(cand) => {
                        format!("{func}: unknown option '{raw_k}'; did you mean '{cand}'?")
                    }
                    None => format!(
                        "{func}: unknown option '{raw_k}' (valid options: {})",
                        valid_opts.join(", ")
                    ),
                };
                return Err(sem(offset, msg));
            }
        }
        Ok(())
    }

    fn validate_table_func_spec(
        &self,
        resolved_format: Option<FormatId>,
        offset: usize,
    ) -> Result<(), SqlError> {
        let func = self.func_name;
        if self.md_view.is_some() && self.mode == ReadMode::Doc {
            return Err(sem(
                offset,
                format!("{func}: cannot combine 'view' with mode = 'doc'"),
            ));
        }
        if self.md_view.is_some_and(|v| v != 1) && (self.sheet.is_some() || self.all_sheets) {
            return Err(sem(
                offset,
                format!("{func}: 'sheet' / 'all_sheets' on markdown requires view = 'tables'"),
            ));
        }
        if self.mode == ReadMode::Doc
            && matches!(resolved_format, Some(FormatId::Markdown))
            && (self.sheet.is_some() || self.all_sheets)
        {
            return Err(sem(
                offset,
                format!(
                    "{func}: cannot combine 'sheet' / 'all_sheets' with mode = 'doc' on markdown"
                ),
            ));
        }
        if self.sheet.is_some() && self.all_sheets {
            return Err(sem(
                offset,
                format!("{func}: cannot combine 'sheet' with 'all_sheets = true'"),
            ));
        }
        if self.proto.is_some() && self.message.is_none() {
            return Err(sem(
                offset,
                format!("{func}: 'proto' requires 'message = ...'"),
            ));
        }
        if self.message.is_some() && self.proto.is_none() {
            return Err(sem(
                offset,
                format!("{func}: 'message' requires 'proto = ...'"),
            ));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &str) -> ScalarValue {
        ScalarValue::Utf8(String::from(v))
    }

    #[test]
    fn all_33_known_table_functions_parse() {
        assert_eq!(KNOWN_TABLE_FUNCS.len(), 33);
        for &func in KNOWN_TABLE_FUNCS {
            let spec = TableFuncSpec::parse(func, &[s("data/x")], &[], 0).unwrap();
            assert_eq!(spec.func_name, func);
            assert_eq!(spec.patterns, vec![String::from("data/x")]);
            assert!(spec.hive_partitioning);
            assert!(spec.multi_doc);
            if func == "read_docs" {
                assert_eq!(spec.mode, ReadMode::Doc);
                assert!(spec.filename);
                assert!(spec.format_col);
                assert!(spec.is_read_docs);
            } else {
                assert_eq!(spec.mode, ReadMode::Rows);
                assert!(!spec.filename);
                assert!(!spec.format_col);
                assert!(!spec.is_read_docs);
            }
            if func == "read_sheet" {
                assert!(spec.is_sheet_generic);
                assert_eq!(spec.format, None);
            } else if func == "read_file" || func == "read_docs" {
                assert_eq!(spec.format, None);
            } else {
                assert!(spec.format.is_some(), "{func} should have fixed FormatId");
            }
        }
    }

    #[test]
    fn positional_list_aliases_and_format_options() {
        let spec = TableFuncSpec::parse(
            "read_csv",
            &[ScalarValue::List(vec![s("a.csv"), s("b.csv")])],
            &[
                (String::from("with_filename"), ScalarValue::Bool(true)),
                (
                    String::from("null_missing_columns"),
                    ScalarValue::Bool(true),
                ),
                (String::from("delimiter"), s(";")),
                (String::from("quote"), s("'")),
                (String::from("header"), ScalarValue::Bool(false)),
                (String::from("all_strings"), ScalarValue::Bool(true)),
                (String::from("comment"), s("#")),
                (String::from("ragged"), ScalarValue::Bool(true)),
                (String::from("compression"), s("gzip")),
            ],
            12,
        )
        .unwrap();
        assert_eq!(spec.patterns, vec!["a.csv", "b.csv"]);
        assert!(spec.filename);
        assert!(spec.union_by_name);
        assert_eq!(spec.delimiter, Some(b';'));
        assert_eq!(spec.quote, Some(b'\''));
        assert_eq!(spec.header, Some(false));
        assert_eq!(spec.all_strings, Some(true));
        assert_eq!(spec.comment, Some(b'#'));
        assert_eq!(spec.ragged, Some(true));
        assert_eq!(spec.compression, CompressionOpt::Gzip);

        // SQLite `table` alias maps to `sheet`.
        let sq = TableFuncSpec::parse(
            "read_sqlite",
            &[s("app.db")],
            &[(String::from("table"), s("prices"))],
            0,
        )
        .unwrap();
        assert_eq!(sq.sheet.as_deref(), Some("prices"));
        assert_eq!(sq.format, Some(FormatId::Sqlite));

        // Sheet integer index and eval_formulas + header.
        let sh = TableFuncSpec::parse(
            "read_sheet",
            &[s("book.xlsx")],
            &[
                (String::from("sheet"), ScalarValue::Int64(2)),
                (String::from("eval_formulas"), ScalarValue::Bool(true)),
                (String::from("header"), ScalarValue::Bool(false)),
            ],
            0,
        )
        .unwrap();
        assert!(sh.is_sheet_generic);
        assert_eq!(sh.sheet.as_deref(), Some("2"));
        assert_eq!(sh.eval_formulas, Some(true));
        assert_eq!(sh.header, Some(false));
    }

    #[test]
    fn markdown_views_yaml_schema_and_protobuf_validation() {
        for (name, code) in [
            ("sections", 0),
            ("section", 0),
            ("tables", 1),
            ("table", 1),
            ("code", 2),
            ("links", 3),
            ("link", 3),
            ("tasks", 4),
            ("task", 4),
            ("frontmatter", 5),
            ("fm", 5),
            ("chunks", 6),
            ("chunk", 6),
        ] {
            let sp = TableFuncSpec::parse(
                "read_markdown",
                &[s("README.md")],
                &[(String::from("view"), s(name))],
                0,
            )
            .unwrap();
            assert_eq!(sp.md_view, Some(code), "view={name}");
        }

        // `view` + `mode = 'doc'` rejected.
        let err = TableFuncSpec::parse(
            "read_markdown",
            &[s("README.md")],
            &[
                (String::from("view"), s("tables")),
                (String::from("mode"), s("doc")),
            ],
            0,
        )
        .unwrap_err();
        assert!(err.message.contains("view") && err.message.contains("doc"));

        for (ys, code) in [("core", 0), ("json", 1), ("failsafe", 2), ("1.1", 3)] {
            let sp = TableFuncSpec::parse(
                "read_yaml",
                &[s("a.yaml")],
                &[
                    (String::from("yaml_schema"), s(ys)),
                    (String::from("multi_doc"), ScalarValue::Bool(false)),
                ],
                0,
            )
            .unwrap();
            assert_eq!(sp.yaml_schema, Some(code));
            assert!(!sp.multi_doc);
        }

        // Protobuf: `proto` requires `message`.
        let perr = TableFuncSpec::parse(
            "read_protobuf",
            &[s("m.pb")],
            &[(String::from("proto"), s("a.proto"))],
            0,
        )
        .unwrap_err();
        assert_eq!(
            perr.message,
            "read_protobuf: 'proto' requires 'message = ...'"
        );
        let pok = TableFuncSpec::parse(
            "read_protobuf",
            &[s("m.pb")],
            &[
                (String::from("proto"), s("a.proto")),
                (String::from("message"), s("pkg.Msg")),
            ],
            0,
        )
        .unwrap();
        assert_eq!(pok.proto.as_deref(), Some("a.proto"));
        assert_eq!(pok.message.as_deref(), Some("pkg.Msg"));
    }

    #[test]
    fn rejects_invalid_functions_options_and_combinations() {
        // Unknown function with did_you_mean.
        let err = TableFuncSpec::parse("read_yamll", &[s("a.yaml")], &[], 5).unwrap_err();
        assert!(err.message.contains("read_yaml"), "got: {}", err.message);

        // Unknown option with did_you_mean.
        let err = TableFuncSpec::parse(
            "read_csv",
            &[s("a.csv")],
            &[(String::from("delimter"), s(","))],
            5,
        )
        .unwrap_err();
        assert!(err.message.contains("delimiter"), "got: {}", err.message);

        // `format` rejected on non-read_file/read_docs.
        let err = TableFuncSpec::parse(
            "read_csv",
            &[s("a.csv")],
            &[(String::from("format"), s("tsv"))],
            0,
        )
        .unwrap_err();
        assert!(err.message.contains("read_file"), "got: {}", err.message);

        // `mode = 'rows'` rejected on `read_docs`.
        let err = TableFuncSpec::parse(
            "read_docs",
            &[s("*.yaml")],
            &[(String::from("mode"), s("rows"))],
            0,
        )
        .unwrap_err();
        assert!(err.message.contains("read_docs"), "got: {}", err.message);

        // `sheet` + `all_sheets = true` rejected.
        let err = TableFuncSpec::parse(
            "read_xlsx",
            &[s("a.xlsx")],
            &[
                (String::from("sheet"), s("Q1")),
                (String::from("all_sheets"), ScalarValue::Bool(true)),
            ],
            0,
        )
        .unwrap_err();
        assert!(err.message.contains("all_sheets"), "got: {}", err.message);

        // Incompatible format-scoped options rejected.
        assert!(
            TableFuncSpec::parse(
                "read_yaml",
                &[s("a.yaml")],
                &[(String::from("delimiter"), s(","))],
                0,
            )
            .is_err()
        );
        assert!(
            TableFuncSpec::parse(
                "read_cbor",
                &[s("a.cbor")],
                &[(String::from("yaml_schema"), s("1.1"))],
                0,
            )
            .is_err()
        );
        assert!(
            TableFuncSpec::parse(
                "read_file",
                &[s("a.json")],
                &[
                    (String::from("format"), s("json")),
                    (String::from("delimiter"), s(",")),
                ],
                0,
            )
            .is_err()
        );

        // Duplicate alias rejected.
        assert!(
            TableFuncSpec::parse(
                "read_csv",
                &[s("a.csv")],
                &[
                    (String::from("filename"), ScalarValue::Bool(true)),
                    (String::from("with_filename"), ScalarValue::Bool(false)),
                ],
                0,
            )
            .is_err()
        );

        // Empty list / 0 positional / 2 positional rejected.
        assert!(TableFuncSpec::parse("read_csv", &[], &[], 0).is_err());
        assert!(TableFuncSpec::parse("read_csv", &[s("a.csv"), s("b.csv")], &[], 0).is_err());
        assert!(
            TableFuncSpec::parse("read_csv", &[ScalarValue::List(Vec::new())], &[], 0).is_err()
        );
        assert!(TableFuncSpec::parse("read_csv", &[ScalarValue::Int64(1)], &[], 0).is_err());
    }

    #[test]
    fn sheet_uint64_overflow_markdown_combos_all_strings_and_diagnostics() {
        // `UInt64` sheet index works; negative `Int64` / `Int32` fail cleanly.
        let sp_u64 = TableFuncSpec::parse(
            "read_xlsx",
            &[s("a.xlsx")],
            &[(String::from("sheet"), ScalarValue::UInt64(1))],
            0,
        )
        .unwrap();
        assert_eq!(sp_u64.sheet.as_deref(), Some("1"));
        assert!(
            TableFuncSpec::parse(
                "read_xlsx",
                &[s("a.xlsx")],
                &[(String::from("sheet"), ScalarValue::Int64(-1))],
                0,
            )
            .unwrap_err()
            .message
            .contains("out of range")
        );
        assert!(
            TableFuncSpec::parse(
                "read_xlsx",
                &[s("a.xlsx")],
                &[(String::from("sheet"), ScalarValue::Int32(-2))],
                0,
            )
            .unwrap_err()
            .message
            .contains("out of range")
        );

        // Markdown `view` + `sheet` / `all_sheets` validation and `all_strings` support.
        assert!(
            TableFuncSpec::parse(
                "read_markdown",
                &[s("README.md")],
                &[
                    (String::from("view"), s("sections")),
                    (String::from("sheet"), s("0")),
                ],
                0,
            )
            .unwrap_err()
            .message
            .contains("view = 'tables'")
        );
        assert!(
            TableFuncSpec::parse(
                "read_markdown",
                &[s("README.md")],
                &[
                    (String::from("view"), s("code")),
                    (String::from("all_sheets"), ScalarValue::Bool(true)),
                ],
                0,
            )
            .unwrap_err()
            .message
            .contains("view = 'tables'")
        );
        assert!(
            TableFuncSpec::parse(
                "read_markdown",
                &[s("README.md")],
                &[
                    (String::from("mode"), s("doc")),
                    (String::from("sheet"), s("0")),
                ],
                0,
            )
            .unwrap_err()
            .message
            .contains("mode = 'doc'")
        );
        assert!(
            TableFuncSpec::parse(
                "read_markdown",
                &[s("README.md")],
                &[
                    (String::from("mode"), s("doc")),
                    (String::from("all_sheets"), ScalarValue::Bool(true)),
                ],
                0,
            )
            .unwrap_err()
            .message
            .contains("mode = 'doc'")
        );
        let md_ok = TableFuncSpec::parse(
            "read_markdown",
            &[s("README.md")],
            &[
                (String::from("view"), s("tables")),
                (String::from("sheet"), ScalarValue::UInt64(0)),
                (String::from("all_strings"), ScalarValue::Bool(true)),
            ],
            0,
        )
        .unwrap();
        assert_eq!(md_ok.md_view, Some(1));
        assert_eq!(md_ok.sheet.as_deref(), Some("0"));
        assert_eq!(md_ok.all_strings, Some(true));

        // `valid_options_for` on `read_file` has no duplicate `all_strings`.
        let any_opts = valid_options_for(lookup_func("read_file").unwrap(), FormatConstraint::Any);
        assert_eq!(any_opts.iter().filter(|&&o| o == "all_strings").count(), 1);

        // Diagnostics polish: format name in `reject_incompat`, dynamic func name on protobuf,
        // clean `read_docs` message, and aligned `yaml_schema` aliases.
        let e_fmt = TableFuncSpec::parse(
            "read_file",
            &[s("a.json")],
            &[
                (String::from("format"), s("json")),
                (String::from("delimiter"), s(",")),
            ],
            0,
        )
        .unwrap_err();
        assert!(
            e_fmt.message.contains("format 'json'"),
            "got: {}",
            e_fmt.message
        );
        let e_pb = TableFuncSpec::parse(
            "read_file",
            &[s("m.pb")],
            &[
                (String::from("format"), s("protobuf")),
                (String::from("proto"), s("a.proto")),
            ],
            0,
        )
        .unwrap_err();
        assert_eq!(e_pb.message, "read_file: 'proto' requires 'message = ...'");
        let e_docs = TableFuncSpec::parse(
            "read_docs",
            &[s("*.yaml")],
            &[(String::from("mode"), s("rows"))],
            0,
        )
        .unwrap_err();
        assert_eq!(
            e_docs.message,
            "read_docs: mode = 'rows' is not supported (use read_file for row mode)"
        );
        for (ys, code) in [("1.2", 0), ("yaml12", 0), ("yaml-1.1", 3)] {
            let sp = TableFuncSpec::parse(
                "read_yaml",
                &[s("a.yaml")],
                &[(String::from("yaml_schema"), s(ys))],
                0,
            )
            .unwrap();
            assert_eq!(sp.yaml_schema, Some(code), "yaml_schema={ys}");
        }
    }
}
