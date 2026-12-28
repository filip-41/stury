//! Compression (`stury_compress`/`decompress`/`zstd_*`), `stury_inspect`, and `stury_partial_*`.

use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use stury::FormatId;
use stury::formats::arrow::{ArrowFileSource, ArrowReadOptions, ArrowStreamReader};
use stury::formats::avro::{AvroReadOptions, AvroStreamReader};
use stury::formats::csv::{CsvOptions, sniff_csv_read_at};
use stury::formats::json::partial::{PartialError, PartialJsonParser};
use stury::formats::orc::OrcSource;
use stury::formats::parquet::ParquetSource;
use stury::formats::sheet::SheetReader;
use stury::formats::sty::{StyReadOptions, StyReader};
use stury::host::{OwnedReadAt, ReadAtByteRead};
use stury::io::compress::{
    CompressError, DEFAULT_MAX_DECOMPRESSED_BYTES, OutputCodec, compress_bytes, decompress_auto,
    decompress_stream,
};
use stury::model::columnar::{LogicalType, ScalarValue};

use crate::bytes::{IntoSv, SturyBytes, check_out_ptr, opt_bytes, push_u64s, req_bytes, write_out};
use crate::error::{
    FfiError, STURY_ERR_IO, STURY_ERR_LIMIT, STURY_ERR_SYNTAX, STURY_ERR_UNSUPPORTED, SturyErr,
};
use crate::ops::resolve_format;
use crate::{ffi_free_fn, ffi_guard, impl_poisonable, sv_obj};

pub type SturyCodec = u32;
pub const STURY_CODEC_NONE: SturyCodec = 0;
pub const STURY_CODEC_GZIP: SturyCodec = 1;
pub const STURY_CODEC_ZSTD: SturyCodec = 2;
pub const STURY_CODEC_LZ4: SturyCodec = 3;
pub const STURY_CODEC_AUTO: SturyCodec = 255;

fn map_ce(e: CompressError) -> FfiError {
    match e {
        CompressError::Corrupt(m) => FfiError::new(STURY_ERR_SYNTAX, m),
        CompressError::Unsupported(m) => FfiError::new(STURY_ERR_UNSUPPORTED, m),
        CompressError::OutOfMemory => FfiError::new(STURY_ERR_LIMIT, e.to_string()),
        other => FfiError::new(STURY_ERR_IO, other.to_string()),
    }
}

fn codec_out(c: SturyCodec) -> Result<OutputCodec, FfiError> {
    match c {
        STURY_CODEC_NONE => Ok(OutputCodec::None),
        STURY_CODEC_GZIP => Ok(OutputCodec::Gzip),
        STURY_CODEC_ZSTD => Ok(OutputCodec::Zstd),
        STURY_CODEC_LZ4 => Ok(OutputCodec::Lz4),
        o => Err(FfiError::invalid_arg(format!("unknown codec {o}"))),
    }
}

fn do_comp(b: &[u8], c: SturyCodec, lvl: i32) -> Result<Vec<u8>, FfiError> {
    let mut d = Vec::new();
    compress_bytes(codec_out(c)?, (lvl != 0).then_some(lvl), b, &mut d).map_err(map_ce)?;
    Ok(d)
}

fn do_decomp(b: &[u8], c: SturyCodec, max: usize) -> Result<Vec<u8>, FfiError> {
    let (cap, mut d) = (
        if max == 0 {
            DEFAULT_MAX_DECOMPRESSED_BYTES
        } else {
            max
        },
        Vec::new(),
    );
    let r = if c == STURY_CODEC_AUTO {
        decompress_auto(b, &mut d, cap).map(|_| ())
    } else {
        decompress_stream(codec_out(c)?, b, &mut d, cap)
    };
    r.map_err(map_ce)?;
    Ok(d)
}

fn col_list<I: IntoIterator<Item = (String, LogicalType)>>(it: I) -> ScalarValue {
    let v = it
        .into_iter()
        .map(|(n, t)| sv_obj!("name" => n, "type" => format!("{t:?}")));
    ScalarValue::List(v.collect())
}

macro_rules! byte_op_fn {
    ($($f:ident($($a:ident: $t:ty),*) => |$b:ident| $body:expr;)*) => {$(
        /// # Safety
        /// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(data: *const u8, len: usize $(, $a: $t)*, out: *mut SturyBytes) -> SturyErr {
            ffi_guard!({
                check_out_ptr(out, "out")?;
                // SAFETY: Caller guarantees `data[..len]` is readable.
                let $b = unsafe { req_bytes(data, len, "data")? };
                let res: Vec<u8> = $body?;
                // SAFETY: `out` validated non-NULL above.
                unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
            })
        }
    )*};
}

byte_op_fn! {
    stury_compress(codec: SturyCodec, level: i32) => |b| do_comp(b, codec, level);
    stury_decompress(codec: SturyCodec, max_bytes: usize) => |b| do_decomp(b, codec, max_bytes);
    stury_zstd_compress(level: i32) => |b| do_comp(b, STURY_CODEC_ZSTD, level);
    stury_zstd_decompress(max_bytes: usize) => |b| do_decomp(b, STURY_CODEC_ZSTD, max_bytes);
    stury_inspect(fmt: u32) => |bytes| {
        let (sn, format) = (stury::sniff(bytes), resolve_format(bytes, fmt)?);
        let ScalarValue::Struct(mut fs) = sv_obj!(
            "format" => format.name(), "bytes" => bytes.len(),
            "compression" => format!("{:?}", sn.compression).to_ascii_lowercase(),
            "encoding" => format!("{:?}", sn.encoding).to_ascii_lowercase(),
            "confidence" => format!("{:?}", sn.confidence).to_ascii_lowercase(),
            "score" => i64::from(sn.score), "caps" => format.caps().flags.bits()
        ) else { unreachable!() };
        let ra = || Arc::new(OwnedReadAt::new(Arc::from(bytes)));
        match format {
            FormatId::Orc => if let Ok(orc) = OrcSource::new(ra(), None, Vec::new(), None) {
                push_u64s(&mut fs, &[("rows", orc.num_rows()), ("stripes", orc.num_stripes() as u64)]);
                fs.push(("columns".into(), col_list(orc.file_schema().iter().map(|c| (c.name.clone(), c.logical_type.clone())))));
            },
            FormatId::Parquet => if let Ok(pq) = ParquetSource::new(ra(), None, Vec::new(), None) {
                push_u64s(&mut fs, &[("rows", pq.num_rows()), ("row_groups", pq.num_row_groups() as u64)]);
                fs.push(("columns".into(), col_list(pq.file_schema().iter().map(|c| (c.name.clone(), c.logical_type.clone())))));
            },
            FormatId::ArrowIpc => {
                let r = ra();
                if bytes.starts_with(b"ARROW1") {
                    if let Ok(af) = ArrowFileSource::new(r, ArrowReadOptions::default()) {
                        fs.push(("batches".into(), af.num_batches().into_sv()));
                        fs.push(("columns".into(), col_list(af.arrow_schema().fields.iter().map(|f| (f.name.clone(), f.logical_type())))));
                    }
                } else if let Ok(sr) = ArrowStreamReader::try_new(ReadAtByteRead::new(r), ArrowReadOptions::default()) {
                    fs.push(("columns".into(), col_list(sr.schema().fields.iter().map(|f| (f.name.clone(), f.logical_type())))));
                }
            }
            FormatId::Avro => if let Ok(mut ar) = AvroStreamReader::try_new(ReadAtByteRead::new(ra()), AvroReadOptions::default()) {
                if let Ok((blocks, rows)) = ar.count_blocks_and_rows(&stury::host::NeverCancel) {
                    push_u64s(&mut fs, &[("blocks", blocks), ("rows", rows)]);
                }
                let m = ar.meta();
                fs.push(("codec".into(), m.codec.as_str().into_sv()));
                fs.push(("columns".into(), col_list(m.schema.columns().into_iter().map(|(n, ty)| (n, ty.logical_type())))));
            },
            FormatId::Sty => if let Ok(s) = StyReader::open(ra(), &StyReadOptions::default()) {
                let m = s.meta();
                push_u64s(&mut fs, &[("rows", m.row_count()), ("stripes", m.stripe_count() as u64)]);
                fs.push(("columns".into(), col_list(m.column_names().into_iter().zip(m.logical_types()))));
            },
            FormatId::Sqlite => if let Ok(db) = stury::formats::sqlite::SqliteReader::open(ra()) {
                let h = db.header();
                push_u64s(&mut fs, &[("page_size", u64::from(h.page_size)), ("page_count", u64::from(db.page_count()))]);
                fs.push(("text_encoding".into(), h.text_encoding.name().into_sv()));
                fs.push(("wal_mode".into(), h.is_wal_mode.into_sv()));
                let tbls: Vec<_> = db.tables().iter().filter(|t| !t.is_internal).map(|t| {
                    let cols = col_list(t.columns.iter().map(|c| (c.name.clone(), stury::formats::sqlite::affinity_default_type(c.affinity))));
                    sv_obj!("name" => t.name.as_str(), "without_rowid" => t.without_rowid, "columns" => cols)
                }).collect();
                fs.push(("tables".into(), tbls.into_sv()));
            },
            FormatId::Xlsx | FormatId::Ods => if let Ok(r) = SheetReader::open(bytes) {
                let sh: Vec<_> = r.sheets().iter().map(|s| sv_obj!("index" => s.index, "name" => s.name.as_str(), "hidden" => s.hidden)).collect();
                fs.push(("sheets".into(), sh.into_sv()));
            },
            FormatId::Csv | FormatId::Tsv => {
                let co = CsvOptions { delimiter: (format == FormatId::Tsv).then_some(b'\t'), ..Default::default() };
                if let Ok(sh) = sniff_csv_read_at(ra().as_ref(), &co) {
                    fs.push(("has_header".into(), sh.has_header.into_sv()));
                    fs.push(("columns".into(), col_list(sh.columns.into_iter().map(|c| (c.name, c.logical_type)))));
                }
            }
            FormatId::Logfmt => if let Ok(sum) = stury::formats::logfmt::inspect_logfmt(bytes, stury::formats::logfmt::LogfmtOptions::default()) {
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
                push_u64s(&mut fs, &[
                    ("records", sum.records),
                    ("clf_records", sum.clf_records),
                    ("logfmt_records", sum.logfmt_records),
                    ("comments", sum.comments),
                ]);
                let cols: Vec<_> = sum.columns.into_iter().map(|(n, ty)| sv_obj!("name" => n.as_str(), "type" => ty)).collect();
                fs.push(("columns".into(), cols.into_sv()));
            },
            FormatId::Markdown => if let Ok(sum) = stury::formats::markdown::inspect_markdown(bytes) {
                if let Some(lang) = sum.frontmatter_lang {
                    fs.push(("frontmatter".into(), lang.into_sv()));
                }
                let headings: Vec<_> = sum.headings.iter().enumerate().map(|(i, &c)| {
                    (format!("h{}", i + 1).into_boxed_str(), ScalarValue::UInt64(c as u64))
                }).collect();
                fs.push(("headings".into(), ScalarValue::Struct(headings)));
                push_u64s(&mut fs, &[("tables", sum.tables as u64), ("code_blocks", sum.code_blocks as u64)]);
                let langs: Vec<_> = sum.code_langs.into_iter().map(ScalarValue::Utf8).collect();
                fs.push(("code_languages".into(), ScalarValue::List(langs)));
                if sum.tasks_checked > 0 || sum.tasks_unchecked > 0 {
                    fs.push(("tasks".into(), sv_obj!("checked" => sum.tasks_checked as u64, "unchecked" => sum.tasks_unchecked as u64)));
                }
            },
            _ => {}
        }
        crate::ops::scalar_to_json_bytes(&ScalarValue::Struct(fs))
    };
}

pub struct SturyPartial {
    parser: PartialJsonParser,
    poisoned: AtomicBool,
}
impl_poisonable!(SturyPartial);

fn map_pe(e: PartialError) -> FfiError {
    match e {
        PartialError::MaxBytesExceeded(_)
        | PartialError::DepthExceeded(_)
        | PartialError::OutOfMemory(_) => FfiError::new(STURY_ERR_LIMIT, e.to_string()),
        _ => FfiError::new(STURY_ERR_SYNTAX, e.to_string()),
    }
}

macro_rules! partial_fns {
    (new $f:ident($($a:ident: $t:ty),*) => $b:expr;
     mut $mf:ident($($ma:ident: $mt:ty),*) => |$mp:ident| $mb:expr;
     ref $rf:ident($($ra:ident: $rt:ty),*) => |$rp:ident| $rb:expr;) => {
        /// # Safety
        /// Output pointer must be valid and non-NULL.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f($($a: $t),*) -> SturyErr { ffi_guard!({ $b }) }
        /// # Safety
        /// `ps` and pointer args must satisfy the C ABI validity contract.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $mf(ps: *mut SturyPartial $(, $ma: $mt)*) -> SturyErr { ffi_guard!(mut ps, |$mp| { $mb }) }
        /// # Safety
        /// `ps` and pointer args must satisfy the C ABI validity contract.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $rf(ps: *const SturyPartial $(, $ra: $rt)*) -> SturyErr { ffi_guard!(ref ps, |$rp| { $rb }) }
    };
}
partial_fns! {
    new stury_partial_new(max_bytes: usize, out_partial: *mut *mut SturyPartial) => {
        check_out_ptr(out_partial, "out_partial")?;
        let parser = if max_bytes == 0 { PartialJsonParser::new() } else { PartialJsonParser::with_max_bytes(max_bytes) };
        let h = Box::new(SturyPartial { parser, poisoned: AtomicBool::new(false) });
        // SAFETY: `out_partial` validated non-NULL above.
        unsafe { write_out(out_partial, Box::into_raw(h), "out_partial") }
    };
    mut stury_partial_feed(chunk: *const u8, chunk_len: usize, is_last: bool, out_complete_opt: *mut bool, out_consumed_opt: *mut u64) => |p| {
        // SAFETY: Caller guarantees non-NULL `chunk[..chunk_len]` is readable.
        p.parser.feed(unsafe { opt_bytes(chunk, chunk_len, "chunk")? }).map_err(map_pe)?;
        if is_last { p.parser.finish().map_err(map_pe)?; }
        // SAFETY: Caller guarantees non-NULL out-pointers are writable.
        unsafe {
            if !out_complete_opt.is_null() { out_complete_opt.write(p.parser.is_complete()); }
            if !out_consumed_opt.is_null() { out_consumed_opt.write(p.parser.consumed_bytes() as u64); }
        }
        Ok(())
    };
    ref stury_partial_snapshot_json(out_json: *mut SturyBytes) => |p| {
        check_out_ptr(out_json, "out_json")?;
        let json = p.parser.snapshot_json().map_err(map_pe)?;
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_out(out_json, SturyBytes::from_vec(json), "out_json") }
    };
}

ffi_free_fn!(
    /// # Safety
    /// `p` must be NULL or returned by `stury_partial_new`, freed at most once.
    stury_partial_free,
    SturyPartial
);
