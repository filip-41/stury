//! Zero-scan `stury inspect [FILE...]` subcommand reporting O(1) container metadata,
//! schema, compression, encoding, and sniffer diagnostics across all formats.

#![forbid(unsafe_code)]

use std::io::{self, IsTerminal};
use std::sync::Arc;

use stury::formats::arrow::{ArrowFileSource, ArrowReadOptions, ArrowSchema, ArrowStreamReader};
use stury::formats::avro::{AvroReadOptions, AvroStreamReader};
use stury::formats::csv::{CsvOptions, sniff_csv_read_at};
use stury::formats::detect::{SniffConfidence, TextEncoding};
use stury::formats::orc::OrcSource;
use stury::formats::parquet::ParquetSource;
use stury::formats::sheet::SheetReader;
use stury::formats::sty::{StyReadOptions, StyReader};
use stury::host::ReadAtByteRead;
use stury::model::columnar::{LogicalType, ScalarValue};
use stury::model::format::FormatId as F;

use super::args::CliOptions;
use super::cancel;
use super::config::{ProjectConfig, resolve_opt_for_file};
use super::diag::CliError as E;
use super::input::{Res, emit_scalar_report, input_files, into_ra, sf, ss, su};
use super::io::{compression_name, open_input_cli};

fn enc_name(e: TextEncoding) -> &'static str {
    match e {
        TextEncoding::Utf8 => "utf-8",
        TextEncoding::Utf8Bom => "utf-8-bom",
        TextEncoding::Utf16Le => "utf-16le",
        TextEncoding::Utf16Be => "utf-16be",
        TextEncoding::Utf32Le => "utf-32le",
        TextEncoding::Utf32Be => "utf-32be",
        TextEncoding::Binary => "binary",
    }
}

fn conf_name(c: SniffConfidence) -> &'static str {
    match c {
        SniffConfidence::Unknown => "unknown",
        SniffConfidence::Low => "low",
        SniffConfidence::Medium => "medium",
        SniffConfidence::High => "high",
        SniffConfidence::Definite => "definite",
    }
}

pub(crate) fn logical_type_str(t: &LogicalType) -> String {
    match t {
        LogicalType::Null => "null".into(),
        LogicalType::Bool => "bool".into(),
        LogicalType::Int32 => "int32".into(),
        LogicalType::Int64 => "int64".into(),
        LogicalType::UInt64 => "uint64".into(),
        LogicalType::Float64 => "float64".into(),
        LogicalType::Decimal { precision, scale } => format!("decimal({precision},{scale})"),
        LogicalType::Utf8 => "utf8".into(),
        LogicalType::Binary => "binary".into(),
        LogicalType::Date32 => "date32".into(),
        LogicalType::Timestamp64 { .. } => "timestamp64".into(),
        LogicalType::Dict { value_type, .. } => format!("dict({})", logical_type_str(value_type)),
        LogicalType::List(inner) => format!("list({})", logical_type_str(inner)),
        LogicalType::Struct(fs) => format!("struct({} fields)", fs.len()),
        LogicalType::Variant => "variant".into(),
        _ => "unknown".into(),
    }
}

pub(crate) fn col_meta_scalar(
    name: impl Into<String>,
    ty: &LogicalType,
    nullable: Option<bool>,
) -> ScalarValue {
    let mut fs = vec![ss("name", name), ss("type", logical_type_str(ty))];
    if let Some(n) = nullable {
        fs.push(sf("nullable", ScalarValue::Bool(n)));
    }
    ScalarValue::Struct(fs)
}

fn arrow_schema_cols(schema: &ArrowSchema) -> ScalarValue {
    ScalarValue::List(
        schema
            .fields
            .iter()
            .map(|f| col_meta_scalar(&f.name, &f.logical_type(), Some(f.nullable)))
            .collect(),
    )
}

fn pq_codec_name(c: stury::formats::parquet::CompressionCodec) -> &'static str {
    use stury::formats::parquet::CompressionCodec as CC;
    match c {
        CC::Uncompressed => "uncompressed",
        CC::Snappy => "snappy",
        CC::Gzip => "gzip",
        CC::Lzo => "lzo",
        CC::Brotli => "brotli",
        CC::Lz4 => "lz4",
        CC::Zstd => "zstd",
        CC::Lz4Raw => "lz4_raw",
    }
}

fn inspect_one(fp: Option<&str>, o: &CliOptions) -> Result<ScalarValue, E> {
    cancel::check_cancelled()?;
    if let Some(path) = fp
        && super::db::is_dbsty_dir(path)
    {
        return super::db::inspect_dbsty(path);
    }
    let mut src = open_input_cli(fp, o)?;
    let name = src.name().to_owned();
    let byte_len = src.byte_len();
    let comp = src.compression();
    let fmt = src.detect_format(o.from, fp);
    let sniff = src.sniff_info().cloned();

    let mut fields = vec![
        ss("file", &name),
        ss("format", fmt.name()),
        ss("compression", compression_name(comp)),
    ];
    if let Some(len) = byte_len {
        fields.push(su("bytes", len));
    }
    if let Some(ref sn) = sniff {
        fields.extend([
            ss("encoding", enc_name(sn.encoding)),
            ss("confidence", conf_name(sn.confidence)),
            sf("score", ScalarValue::Int64(i64::from(sn.score))),
        ]);
        if !sn.alternatives.is_empty() {
            let alts = sn
                .alternatives
                .iter()
                .map(|(af, sc)| {
                    ScalarValue::Struct(vec![
                        ss("format", af.name()),
                        sf("score", ScalarValue::Int64(i64::from(*sc))),
                    ])
                })
                .collect();
            fields.push(sf("alternatives", ScalarValue::List(alts)));
        }
    }

    match fmt {
        F::Orc => {
            let ra = into_ra(src, o.max_memory)?;
            let orc = OrcSource::new(ra, None, Vec::new(), None).map_err(|e| E::rt_at(&name, e))?;
            let meta = orc.file_meta();
            let ver = meta
                .postscript
                .version
                .iter()
                .map(u32::to_string)
                .collect::<Vec<_>>()
                .join(".");
            fields.extend([
                ss("orc_version", ver),
                ss("orc_codec", meta.codec().name()),
                su("rows", orc.num_rows()),
                su("stripes", orc.num_stripes() as u64),
            ]);
            let cols = orc
                .file_schema()
                .iter()
                .map(|c| {
                    let has_null = meta
                        .footer
                        .statistics
                        .get(c.type_id)
                        .and_then(|s| s.has_null);
                    col_meta_scalar(&c.name, &c.logical_type, has_null)
                })
                .collect();
            fields.push(sf("columns", ScalarValue::List(cols)));
            let stats_list = orc
                .file_schema()
                .iter()
                .filter_map(|c| {
                    let st = meta.footer.statistics.get(c.type_id)?;
                    let mut sf_vec = vec![ss("name", &c.name)];
                    if let Some(nv) = st.number_of_values {
                        sf_vec.push(su("values", nv));
                    }
                    if let Some(hn) = st.has_null {
                        sf_vec.push(sf("has_null", ScalarValue::Bool(hn)));
                    }
                    if let Some(i) = st.int_stats {
                        if let Some(lo) = i.minimum {
                            sf_vec.push(sf("min", ScalarValue::Int64(lo)));
                        }
                        if let Some(hi) = i.maximum {
                            sf_vec.push(sf("max", ScalarValue::Int64(hi)));
                        }
                    } else if let Some(d) = st.double_stats {
                        if let Some(lo) = d.minimum {
                            sf_vec.push(sf("min", ScalarValue::Float64(lo)));
                        }
                        if let Some(hi) = d.maximum {
                            sf_vec.push(sf("max", ScalarValue::Float64(hi)));
                        }
                    } else if let Some(ref s) = st.string_stats {
                        if let Some(ref lo) = s.minimum {
                            sf_vec.push(ss("min", lo));
                        }
                        if let Some(ref hi) = s.maximum {
                            sf_vec.push(ss("max", hi));
                        }
                    } else if let Some(dt) = st.date_stats {
                        if let Some(lo) = dt.minimum {
                            sf_vec.push(sf("min", ScalarValue::Date32(lo)));
                        }
                        if let Some(hi) = dt.maximum {
                            sf_vec.push(sf("max", ScalarValue::Date32(hi)));
                        }
                    } else if let Some(ref dec) = st.decimal_stats {
                        if let Some(ref lo) = dec.minimum {
                            sf_vec.push(ss("min", lo));
                        }
                        if let Some(ref hi) = dec.maximum {
                            sf_vec.push(ss("max", hi));
                        }
                    }
                    Some(ScalarValue::Struct(sf_vec))
                })
                .collect();
            fields.push(sf("column_stats", ScalarValue::List(stats_list)));
        }
        F::Parquet => {
            let ra = into_ra(src, o.max_memory)?;
            let pq =
                ParquetSource::new(ra, None, Vec::new(), None).map_err(|e| E::rt_at(&name, e))?;
            fields.extend([
                su("rows", pq.num_rows()),
                su("row_groups", pq.num_row_groups() as u64),
            ]);
            let cols = pq
                .file_schema()
                .iter()
                .map(|c| col_meta_scalar(&c.name, &c.logical_type, Some(c.max_def_level > 0)))
                .collect();
            fields.push(sf("columns", ScalarValue::List(cols)));
            let rgs = pq
                .row_groups_meta()
                .into_iter()
                .map(|rg| {
                    let chunks = rg
                        .columns
                        .into_iter()
                        .map(|ch| {
                            let mut cf = vec![
                                ss("name", ch.name),
                                ss("codec", pq_codec_name(ch.codec)),
                                su("compressed_bytes", ch.compressed_size),
                            ];
                            if let Some(st) = ch.stats {
                                if let Some(nc) = st.null_count {
                                    cf.push(su("null_count", nc));
                                }
                                if let Some(min) = st.min {
                                    cf.push(sf("min", min));
                                }
                                if let Some(max) = st.max {
                                    cf.push(sf("max", max));
                                }
                            }
                            ScalarValue::Struct(cf)
                        })
                        .collect();
                    ScalarValue::Struct(vec![
                        su("index", rg.index as u64),
                        su("rows", rg.num_rows),
                        su("compressed_bytes", rg.total_compressed_size),
                        sf("columns", ScalarValue::List(chunks)),
                    ])
                })
                .collect();
            fields.push(sf("row_group_details", ScalarValue::List(rgs)));
        }
        F::ArrowIpc => {
            let ra = into_ra(src, o.max_memory)?;
            let mut head = [0u8; 6];
            let is_file =
                ra.len() >= 6 && ra.read_exact_at(0, &mut head).is_ok() && &head == b"ARROW1";
            if is_file {
                let arrow = ArrowFileSource::new(ra, ArrowReadOptions::default())
                    .map_err(|e| E::rt_at(&name, e))?;
                fields.extend([
                    ss("arrow_framing", "file"),
                    su("batches", arrow.num_batches() as u64),
                    sf("columns", arrow_schema_cols(arrow.arrow_schema())),
                ]);
            } else {
                let stream = ArrowStreamReader::try_new(
                    ReadAtByteRead::new(ra),
                    ArrowReadOptions::default(),
                )
                .map_err(|e| E::rt_at(&name, e))?;
                fields.extend([
                    ss("arrow_framing", "stream"),
                    sf("columns", arrow_schema_cols(stream.schema())),
                ]);
            }
        }
        F::Avro => {
            let ra = into_ra(src, o.max_memory)?;
            let mut reader =
                AvroStreamReader::try_new(ReadAtByteRead::new(ra), AvroReadOptions::default())
                    .map_err(|e| E::rt_at(&name, e))?;
            let (blocks, rows) = reader
                .count_blocks_and_rows(&stury::host::NeverCancel)
                .map_err(|e| E::rt_at(&name, e))?;
            let meta = reader.meta();
            let cols: Vec<ScalarValue> = meta
                .schema
                .columns()
                .into_iter()
                .map(|(n, ty)| {
                    let mut sv = col_meta_scalar(
                        n,
                        &ty.logical_type(),
                        Some(ty.as_nullable_union().is_some()),
                    );
                    if let ScalarValue::Struct(ref mut fs) = sv {
                        fs.push((Box::from("avro_type"), ScalarValue::Utf8(ty.display_name())));
                    }
                    sv
                })
                .collect();
            let meta_keys: Vec<ScalarValue> = meta
                .metadata
                .iter()
                .map(|(k, _)| ScalarValue::Utf8(k.clone()))
                .collect();
            fields.extend([
                ss("codec", meta.codec.as_str()),
                su("blocks", blocks),
                su("rows", rows),
                sf("metadata_keys", ScalarValue::List(meta_keys)),
                sf("columns", ScalarValue::List(cols)),
            ]);
        }
        F::Sty => {
            let ra = into_ra(src, o.max_memory)?;
            let sty =
                StyReader::open(ra, &StyReadOptions::default()).map_err(|e| E::rt_at(&name, e))?;
            let m = sty.meta();
            fields.extend([
                su("rows", m.row_count()),
                su("stripes", m.stripe_count() as u64),
                su("raw_bytes", m.table_raw_bytes()),
                su("stored_bytes", m.table_stored_bytes()),
            ]);
            let cols = m
                .column_names()
                .into_iter()
                .zip(m.logical_types())
                .map(|(n, ty)| col_meta_scalar(n, &ty, None))
                .collect();
            fields.push(sf("columns", ScalarValue::List(cols)));
        }
        F::Sqlite => {
            let ra = into_ra(src, o.max_memory)?;
            let db =
                stury::formats::sqlite::SqliteReader::open(ra).map_err(|e| E::rt_at(&name, e))?;
            let h = db.header();
            fields.extend([
                su("page_size", u64::from(h.page_size)),
                su("usable_size", u64::from(h.usable_size)),
                su("page_count", u64::from(db.page_count())),
                ss("text_encoding", h.text_encoding.name()),
                sf("wal_mode", ScalarValue::Bool(h.is_wal_mode)),
                su("schema_cookie", u64::from(h.schema_cookie)),
                su("user_version", u64::from(h.user_version)),
            ]);
            let tables: Vec<ScalarValue> = db
                .tables()
                .iter()
                .filter(|t| !t.is_internal)
                .map(|t| {
                    let cols = t
                        .columns
                        .iter()
                        .map(|c| {
                            let mut cf = vec![
                                ss("name", &c.name),
                                ss("declared_type", &c.declared_type),
                                ss("affinity", c.affinity.name()),
                                sf("not_null", ScalarValue::Bool(c.not_null)),
                                sf("primary_key", ScalarValue::Bool(c.is_primary_key)),
                            ];
                            if c.is_rowid_alias {
                                cf.push(sf("rowid_alias", ScalarValue::Bool(true)));
                            }
                            ScalarValue::Struct(cf)
                        })
                        .collect();
                    ScalarValue::Struct(vec![
                        ss("name", &t.name),
                        su("root_page", u64::from(t.root_page)),
                        sf("without_rowid", ScalarValue::Bool(t.without_rowid)),
                        sf("strict", ScalarValue::Bool(t.strict)),
                        sf("columns", ScalarValue::List(cols)),
                    ])
                })
                .collect();
            let indexes: Vec<ScalarValue> = db
                .indexes()
                .iter()
                .map(|ix| {
                    ScalarValue::Struct(vec![
                        ss("name", &ix.name),
                        ss("table", &ix.table_name),
                        su("root_page", u64::from(ix.root_page)),
                    ])
                })
                .collect();
            fields.extend([
                sf("tables", ScalarValue::List(tables)),
                sf("indexes", ScalarValue::List(indexes)),
            ]);
        }
        F::Xlsx | F::Ods => {
            let raw = src.read_all_bounded(o.max_memory)?;
            let r = SheetReader::open(&raw).map_err(|e| E::rt_at(&name, e))?;
            fields.push(sf("date_1904", ScalarValue::Bool(r.date_1904())));
            let sheets: Vec<ScalarValue> = r
                .sheets()
                .iter()
                .map(|sh| {
                    ScalarValue::Struct(vec![
                        su("index", sh.index as u64),
                        ss("name", &sh.name),
                        sf("hidden", ScalarValue::Bool(sh.hidden)),
                    ])
                })
                .collect();
            fields.extend([
                su("sheet_count", sheets.len() as u64),
                sf("sheets", ScalarValue::List(sheets)),
            ]);
        }
        F::Csv | F::Tsv => {
            let ra = into_ra(src, o.max_memory)?;
            let co = CsvOptions {
                delimiter: o.delimiter.or((fmt == F::Tsv).then_some(b'\t')),
                quote: o.quote.unwrap_or(b'"'),
                has_header: o.header.or(o.no_header.then_some(false)),
                all_strings: o.all_strings,
                comment: o.comment,
                ..Default::default()
            };
            let sh = sniff_csv_read_at(Arc::as_ref(&ra), &co).map_err(|e| E::rt_at(&name, e))?;
            fields.extend([
                ss(
                    "delimiter",
                    if sh.delimiter == b'\t' {
                        "\\t".to_owned()
                    } else {
                        String::from(sh.delimiter as char)
                    },
                ),
                ss("quote", String::from(sh.quote as char)),
                sf("has_header", ScalarValue::Bool(sh.has_header)),
                sf(
                    "columns",
                    ScalarValue::List(
                        sh.columns
                            .into_iter()
                            .map(|c| col_meta_scalar(c.name, &c.logical_type, None))
                            .collect(),
                    ),
                ),
            ]);
        }
        F::Logfmt => {
            let raw = src.read_all_bounded(o.max_memory)?;
            let lo = stury::formats::logfmt::LogfmtOptions {
                mode: o.logfmt_mode.unwrap_or_default(),
                max_depth: o.max_depth.unwrap_or(stury::model::DEFAULT_MAX_DEPTH),
                max_nodes: o.max_nodes.unwrap_or(0),
                ..Default::default()
            };
            let sum =
                stury::formats::logfmt::inspect_logfmt(&raw, lo).map_err(|e| E::rt_at(&name, e))?;
            let dialect = if sum.clf_records > 0 && sum.logfmt_records == 0 {
                "clf"
            } else if sum.logfmt_records > 0 && sum.clf_records == 0 {
                "logfmt"
            } else if sum.records == 0 {
                "empty"
            } else {
                "mixed"
            };
            fields.extend([
                ss("dialect", dialect),
                su("records", sum.records),
                su("clf_records", sum.clf_records),
                su("logfmt_records", sum.logfmt_records),
                su("comments", sum.comments),
                sf(
                    "columns",
                    ScalarValue::List(
                        sum.columns
                            .into_iter()
                            .map(|(k, ty)| ScalarValue::Struct(vec![ss("name", k), ss("type", ty)]))
                            .collect(),
                    ),
                ),
            ]);
        }
        F::Markdown => {
            let raw = src.read_all_bounded(o.max_memory)?;
            let sum =
                stury::formats::markdown::inspect_markdown(&raw).map_err(|e| E::rt_at(&name, e))?;
            if let Some(lang) = sum.frontmatter_lang {
                fields.push(ss("frontmatter", lang));
            }
            fields.push(sf(
                "headings",
                ScalarValue::Struct(
                    sum.headings
                        .iter()
                        .enumerate()
                        .map(|(i, &c)| {
                            (
                                format!("h{}", i + 1).into_boxed_str(),
                                ScalarValue::UInt64(c as u64),
                            )
                        })
                        .collect(),
                ),
            ));
            fields.extend([
                su("tables", sum.tables as u64),
                su("code_blocks", sum.code_blocks as u64),
                sf(
                    "code_languages",
                    ScalarValue::List(sum.code_langs.into_iter().map(ScalarValue::Utf8).collect()),
                ),
            ]);
            if sum.tasks_checked > 0 || sum.tasks_unchecked > 0 {
                fields.push(sf(
                    "tasks",
                    ScalarValue::Struct(vec![
                        su("checked", sum.tasks_checked as u64),
                        su("unchecked", sum.tasks_unchecked as u64),
                    ]),
                ));
            }
        }
        _ => {}
    }

    Ok(ScalarValue::Struct(fields))
}

pub(crate) fn run_inspect(o: &CliOptions, cfg: Option<&ProjectConfig>) -> Res {
    if o.walked && o.files.is_empty() {
        return Err(E::usage("stury: no supported files found in directory"));
    }
    if o.files.is_empty() && io::stdin().is_terminal() {
        return Err(E::usage(
            "stury: inspect requires input file(s) or piped stdin",
        ));
    }
    let vals: Vec<ScalarValue> = input_files(o)
        .into_iter()
        .map(|fp| {
            let eff = resolve_opt_for_file(o, cfg, fp);
            inspect_one(fp, &eff)
        })
        .collect::<Result<_, _>>()?;
    emit_scalar_report(o, &vals)
}
