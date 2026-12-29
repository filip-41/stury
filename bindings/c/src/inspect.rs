//! Structural metadata inspection (`stury_inspect`).

use std::sync::Arc;

use stury::FormatId;
use stury::formats::arrow::{ArrowFileSource, ArrowReadOptions, ArrowStreamReader};
use stury::formats::avro::{AvroReadOptions, AvroStreamReader};
use stury::formats::csv::{CsvOptions, sniff_csv_read_at};
use stury::formats::orc::OrcSource;
use stury::formats::parquet::ParquetSource;
use stury::formats::sheet::SheetReader;
use stury::formats::sty::{StyReadOptions, StyReader};
use stury::host::{OwnedReadAt, ReadAtByteRead};
use stury::model::columnar::{LogicalType, ScalarValue};

use crate::bytes::{IntoSv, SturyBytes, check_out_ptr, push_u64s, req_bytes, write_out};
use crate::error::SturyErr;
use crate::ops::resolve_format;
use crate::{ffi_guard, sv_obj};

fn col_list<I: IntoIterator<Item = (String, LogicalType)>>(it: I) -> ScalarValue {
    let v = it
        .into_iter()
        .map(|(n, t)| sv_obj!("name" => n, "type" => format!("{t:?}")));
    ScalarValue::List(v.collect())
}

/// # Safety
/// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_inspect(
    data: *const u8,
    len: usize,
    fmt: u32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let (sn, format) = (stury::sniff(bytes), resolve_format(bytes, fmt)?);
        let ScalarValue::Struct(mut fs) = sv_obj!(
            "format" => format.name(), "bytes" => bytes.len(),
            "compression" => format!("{:?}", sn.compression).to_ascii_lowercase(),
            "encoding" => format!("{:?}", sn.encoding).to_ascii_lowercase(),
            "confidence" => format!("{:?}", sn.confidence).to_ascii_lowercase(),
            "score" => i64::from(sn.score), "caps" => format.caps().flags.bits()
        ) else {
            unreachable!()
        };
        let ra = || Arc::new(OwnedReadAt::new(Arc::from(bytes)));
        match format {
            FormatId::Orc => {
                if let Ok(orc) = OrcSource::new(ra(), None, Vec::new(), None) {
                    push_u64s(
                        &mut fs,
                        &[
                            ("rows", orc.num_rows()),
                            ("stripes", orc.num_stripes() as u64),
                        ],
                    );
                    fs.push((
                        "columns".into(),
                        col_list(
                            orc.file_schema()
                                .iter()
                                .map(|c| (c.name.clone(), c.logical_type.clone())),
                        ),
                    ));
                }
            }
            FormatId::Parquet => {
                if let Ok(pq) = ParquetSource::new(ra(), None, Vec::new(), None) {
                    push_u64s(
                        &mut fs,
                        &[
                            ("rows", pq.num_rows()),
                            ("row_groups", pq.num_row_groups() as u64),
                        ],
                    );
                    fs.push((
                        "columns".into(),
                        col_list(
                            pq.file_schema()
                                .iter()
                                .map(|c| (c.name.clone(), c.logical_type.clone())),
                        ),
                    ));
                }
            }
            FormatId::ArrowIpc => {
                let r = ra();
                if bytes.starts_with(b"ARROW1") {
                    if let Ok(af) = ArrowFileSource::new(r, ArrowReadOptions::default()) {
                        fs.push(("batches".into(), af.num_batches().into_sv()));
                        fs.push((
                            "columns".into(),
                            col_list(
                                af.arrow_schema()
                                    .fields
                                    .iter()
                                    .map(|f| (f.name.clone(), f.logical_type())),
                            ),
                        ));
                    }
                } else if let Ok(sr) =
                    ArrowStreamReader::try_new(ReadAtByteRead::new(r), ArrowReadOptions::default())
                {
                    fs.push((
                        "columns".into(),
                        col_list(
                            sr.schema()
                                .fields
                                .iter()
                                .map(|f| (f.name.clone(), f.logical_type())),
                        ),
                    ));
                }
            }
            FormatId::Avro => {
                if let Ok(mut ar) =
                    AvroStreamReader::try_new(ReadAtByteRead::new(ra()), AvroReadOptions::default())
                {
                    if let Ok((blocks, rows)) = ar.count_blocks_and_rows(&stury::host::NeverCancel)
                    {
                        push_u64s(&mut fs, &[("blocks", blocks), ("rows", rows)]);
                    }
                    let m = ar.meta();
                    fs.push(("codec".into(), m.codec.as_str().into_sv()));
                    fs.push((
                        "columns".into(),
                        col_list(
                            m.schema
                                .columns()
                                .into_iter()
                                .map(|(n, ty)| (n, ty.logical_type())),
                        ),
                    ));
                }
            }
            FormatId::Sty => {
                if let Ok(s) = StyReader::open(ra(), &StyReadOptions::default()) {
                    let m = s.meta();
                    push_u64s(
                        &mut fs,
                        &[
                            ("rows", m.row_count()),
                            ("stripes", m.stripe_count() as u64),
                        ],
                    );
                    fs.push((
                        "columns".into(),
                        col_list(m.column_names().into_iter().zip(m.logical_types())),
                    ));
                }
            }
            FormatId::Sqlite => {
                if let Ok(db) = stury::formats::sqlite::SqliteReader::open(ra()) {
                    let h = db.header();
                    push_u64s(
                        &mut fs,
                        &[
                            ("page_size", u64::from(h.page_size)),
                            ("page_count", u64::from(db.page_count())),
                        ],
                    );
                    fs.push(("text_encoding".into(), h.text_encoding.name().into_sv()));
                    fs.push(("wal_mode".into(), h.is_wal_mode.into_sv()));
                    let tbls: Vec<_> = db
                        .tables()
                        .iter()
                        .filter(|t| !t.is_internal)
                        .map(|t| {
                            let cols = col_list(t.columns.iter().map(|c| {
                                (
                                    c.name.clone(),
                                    stury::formats::sqlite::affinity_default_type(c.affinity),
                                )
                            }));
                            sv_obj!(
                                "name" => t.name.as_str(),
                                "without_rowid" => t.without_rowid,
                                "columns" => cols
                            )
                        })
                        .collect();
                    fs.push(("tables".into(), tbls.into_sv()));
                }
            }
            FormatId::Xlsx | FormatId::Ods => {
                if let Ok(r) = SheetReader::open(bytes) {
                    let sh: Vec<_> = r
                        .sheets()
                        .iter()
                        .map(|s| {
                            sv_obj!(
                                "index" => s.index,
                                "name" => s.name.as_str(),
                                "hidden" => s.hidden
                            )
                        })
                        .collect();
                    fs.push(("sheets".into(), sh.into_sv()));
                }
            }
            FormatId::Csv | FormatId::Tsv => {
                let co = CsvOptions {
                    delimiter: (format == FormatId::Tsv).then_some(b'\t'),
                    ..Default::default()
                };
                if let Ok(sh) = sniff_csv_read_at(ra().as_ref(), &co) {
                    fs.push(("has_header".into(), sh.has_header.into_sv()));
                    fs.push((
                        "columns".into(),
                        col_list(sh.columns.into_iter().map(|c| (c.name, c.logical_type))),
                    ));
                }
            }
            FormatId::Logfmt => {
                if let Ok(sum) = stury::formats::logfmt::inspect_logfmt(
                    bytes,
                    stury::formats::logfmt::LogfmtOptions::default(),
                ) {
                    let dialect = if sum.clf_records > 0 && sum.logfmt_records == 0 {
                        "clf"
                    } else if sum.logfmt_records > 0 && sum.clf_records == 0 {
                        "logfmt"
                    } else if sum.records == 0 {
                        "empty"
                    } else {
                        "mixed"
                    };
                    fs.push(("dialect".into(), dialect.into_sv()));
                    push_u64s(
                        &mut fs,
                        &[
                            ("records", sum.records),
                            ("clf_records", sum.clf_records),
                            ("logfmt_records", sum.logfmt_records),
                            ("comments", sum.comments),
                        ],
                    );
                    let cols: Vec<_> = sum
                        .columns
                        .into_iter()
                        .map(|(n, ty)| sv_obj!("name" => n.as_str(), "type" => ty))
                        .collect();
                    fs.push(("columns".into(), cols.into_sv()));
                }
            }
            FormatId::Markdown => {
                if let Ok(sum) = stury::formats::markdown::inspect_markdown(bytes) {
                    if let Some(lang) = sum.frontmatter_lang {
                        fs.push(("frontmatter".into(), lang.into_sv()));
                    }
                    let headings: Vec<_> = sum
                        .headings
                        .iter()
                        .enumerate()
                        .map(|(i, &c)| {
                            (
                                format!("h{}", i + 1).into_boxed_str(),
                                ScalarValue::UInt64(c as u64),
                            )
                        })
                        .collect();
                    fs.push(("headings".into(), ScalarValue::Struct(headings)));
                    push_u64s(
                        &mut fs,
                        &[
                            ("tables", sum.tables as u64),
                            ("code_blocks", sum.code_blocks as u64),
                        ],
                    );
                    let langs: Vec<_> = sum.code_langs.into_iter().map(ScalarValue::Utf8).collect();
                    fs.push(("code_languages".into(), ScalarValue::List(langs)));
                    if sum.tasks_checked > 0 || sum.tasks_unchecked > 0 {
                        fs.push((
                            "tasks".into(),
                            sv_obj!(
                                "checked" => sum.tasks_checked as u64,
                                "unchecked" => sum.tasks_unchecked as u64
                            ),
                        ));
                    }
                }
            }
            _ => {}
        }
        let res = crate::ops::scalar_to_json_bytes(&ScalarValue::Struct(fs))?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
    })
}
