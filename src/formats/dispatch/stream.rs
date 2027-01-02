//! Bounded-memory `ByteRead -> ByteWrite` streaming validation and conversion primitives.

#![forbid(unsafe_code)]

#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-csv",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-logfmt"
    )
))]
use alloc::boxed::Box;
#[cfg(any(
    feature = "fmt-csv",
    feature = "fmt-arrow",
    feature = "fmt-avro",
    all(feature = "__columnar", feature = "fmt-logfmt")
))]
use alloc::string::String;
use alloc::vec::Vec;

#[cfg(any(feature = "fmt-csv", feature = "fmt-arrow", feature = "fmt-avro"))]
use crate::formats as fmts;
use crate::formats::detect::{CompressionKind, sniff_bytes};
use crate::host::{ByteRead, ByteWrite, CancelToken, Executor, IoError};
use crate::io::compress::{
    Bzip2Reader, CompressError, Compression, Lz4FrameReader, XzReader, decompress_with,
};
#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-csv",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-logfmt"
    )
))]
use crate::model::columnar::{LogicalType, VectorBatch};
#[cfg(any(
    feature = "fmt-json",
    feature = "fmt-csv",
    feature = "fmt-arrow",
    feature = "fmt-logfmt",
    feature = "fmt-avro"
))]
use crate::model::format::CapFlags as C;
use crate::model::format::FormatId as F;
#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-json",
        feature = "fmt-csv",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-logfmt"
    )
))]
use crate::model::write::FormatBatchWriter;
#[cfg(any(
    feature = "fmt-json",
    feature = "fmt-csv",
    feature = "fmt-arrow",
    feature = "fmt-avro",
    feature = "fmt-logfmt"
))]
use crate::model::write::FormatWriter;
#[cfg(any(
    feature = "fmt-json",
    feature = "fmt-logfmt",
    all(
        feature = "__columnar",
        any(feature = "fmt-csv", feature = "fmt-arrow", feature = "fmt-avro")
    )
))]
use crate::model::write::WriteError;
use crate::model::write::WriteOptions;
use crate::model::{SourceError, SourceErrorKind as K};

#[cfg(feature = "fmt-csv")]
use super::read::csv_options_for;
#[cfg(feature = "fmt-logfmt")]
use super::read::logfmt_options;
#[cfg(all(feature = "fmt-json", feature = "__columnar"))]
use super::read::{
    compile_ndjson_plan, infer_json_stream_schema, infer_json_stream_schema_raw,
    scan_json_stream_with_plan,
};
#[cfg(all(feature = "__columnar", feature = "fmt-json"))]
use super::write::make_batch_writer;
#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-csv",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-logfmt"
    )
))]
use super::write::make_batch_writer_with_tz;
#[cfg(any(
    feature = "fmt-json",
    feature = "fmt-csv",
    feature = "fmt-arrow",
    feature = "fmt-logfmt",
    feature = "fmt-avro"
))]
use super::write::make_tree_writer;
#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-csv",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-logfmt"
    )
))]
use super::write::write_batches_to_tree;
#[cfg(feature = "fmt-json")]
use super::write::{json_indent_step, write_json_array_elem};
use super::{ReadOptions, se, validate_bytes};

#[cfg(any(feature = "fmt-json", feature = "fmt-csv", feature = "fmt-logfmt"))]
const STREAM_CHUNK_TARGET: usize = 64 * 1024;
#[cfg(any(feature = "fmt-json", feature = "fmt-csv", feature = "fmt-logfmt"))]
const STREAM_READ_STEP: usize = 16 * 1024;

/// Outcome of [`try_convert_stream`].
pub(crate) enum StreamConvertOutcome {
    #[cfg(any(
        feature = "fmt-json",
        feature = "fmt-logfmt",
        all(
            feature = "__columnar",
            any(feature = "fmt-csv", feature = "fmt-arrow", feature = "fmt-avro")
        )
    ))]
    Done,
    Buffered(Vec<u8>),
}

/// Error returned by streaming dispatch routines.
#[derive(Debug)]
pub(crate) enum StreamConvertError {
    Source(SourceError),
    #[cfg(any(
        feature = "fmt-json",
        feature = "fmt-logfmt",
        all(
            feature = "__columnar",
            any(feature = "fmt-csv", feature = "fmt-arrow", feature = "fmt-avro")
        )
    ))]
    Write(F, WriteError),
    Io(IoError),
}

impl From<SourceError> for StreamConvertError {
    fn from(e: SourceError) -> Self {
        Self::Source(e)
    }
}
impl From<IoError> for StreamConvertError {
    fn from(e: IoError) -> Self {
        Self::Io(e)
    }
}

struct PrefixReader<'a> {
    head: [u8; 16],
    pos: usize,
    len: usize,
    inner: &'a mut dyn ByteRead,
}

impl<'a> PrefixReader<'a> {
    fn peek(inner: &'a mut dyn ByteRead, want: usize) -> Result<Self, IoError> {
        let cap = want.min(16);
        let (mut head, mut len) = ([0u8; 16], 0usize);
        while len < cap {
            let n = inner.read(&mut head[len..cap])?;
            if n == 0 {
                break;
            }
            len += n;
        }
        Ok(Self {
            head,
            pos: 0,
            len,
            inner,
        })
    }
    fn prefix(&self) -> &[u8] {
        &self.head[self.pos..self.len]
    }
}

impl ByteRead for PrefixReader<'_> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        if self.pos < self.len {
            let n = (self.len - self.pos).min(buf.len());
            buf[..n].copy_from_slice(&self.head[self.pos..self.pos + n]);
            self.pos += n;
            return Ok(n);
        }
        self.inner.read(buf)
    }
}

fn read_bounded(
    reader: &mut dyn ByteRead,
    fmt: F,
    max_bytes: usize,
) -> Result<Vec<u8>, SourceError> {
    let (mut out, mut tmp) = (Vec::new(), [0u8; 8192]);
    loop {
        let rem = max_bytes.saturating_sub(out.len());
        let want = if rem == 0 { 1 } else { rem.min(tmp.len()) };
        let n = reader
            .read(&mut tmp[..want])
            .map_err(|e| se(fmt, K::Io(e), "stream read failed"))?;
        if n == 0 {
            return Ok(out);
        }
        if rem == 0 || out.len().saturating_add(n) > max_bytes {
            return Err(se(fmt, K::OutOfMemory, "stream exceeds max_bytes limit"));
        }
        out.try_reserve(n)
            .map_err(|_| se(fmt, K::OutOfMemory, "out of memory"))?;
        out.extend_from_slice(&tmp[..n]);
    }
}

fn with_decompressed<T, E>(
    reader: &mut dyn ByteRead,
    fmt: F,
    max_bytes: usize,
    map_src: impl Fn(SourceError) -> E,
    f: impl FnOnce(&mut dyn ByteRead) -> Result<T, E>,
) -> Result<T, E> {
    if matches!(
        fmt,
        F::Cbor
            | F::MsgPack
            | F::Parquet
            | F::Orc
            | F::ArrowIpc
            | F::Avro
            | F::Sty
            | F::Sqlite
            | F::Xlsx
            | F::Ods
            | F::Protobuf
    ) {
        return f(reader);
    }
    let mut pre = PrefixReader::peek(reader, 10)
        .map_err(|e| map_src(se(fmt, K::Io(e), "stream read failed")))?;
    match sniff_bytes(pre.prefix()).compression {
        CompressionKind::None => f(&mut pre),
        CompressionKind::Brotli => Err(map_src(se(
            fmt,
            K::Unsupported,
            "brotli compression is not supported",
        ))),
        CompressionKind::Lz4 => f(&mut Lz4FrameReader::new(pre)),
        CompressionKind::Bzip2 => f(&mut Bzip2Reader::new(pre)),
        CompressionKind::Xz => f(&mut XzReader::new(pre)),
        comp @ (CompressionKind::Gzip | CompressionKind::Zstd) => {
            let raw = read_bounded(&mut pre, fmt, max_bytes).map_err(&map_src)?;
            let codec = if comp == CompressionKind::Gzip {
                Compression::Gzip
            } else {
                Compression::Zstd
            };
            let mut plain = Vec::new();
            decompress_with(codec, &raw, &mut plain, max_bytes).map_err(|e| {
                let s = match e {
                    CompressError::OutOfMemory => {
                        se(fmt, K::OutOfMemory, "stream exceeds max_bytes limit")
                    }
                    CompressError::Unsupported(m) => se(fmt, K::Unsupported, m),
                    CompressError::Corrupt(m) => se(fmt, K::Corrupt, m),
                };
                map_src(s)
            })?;
            let mut slice = plain.as_slice();
            f(&mut slice)
        }
    }
}

#[cfg(any(feature = "fmt-json", feature = "fmt-csv", feature = "fmt-logfmt"))]
#[allow(clippy::too_many_arguments)]
fn for_each_framed_chunk<E>(
    reader: &mut dyn ByteRead,
    fmt: F,
    max_bytes: usize,
    emit_empty: bool,
    cancel: &dyn CancelToken,
    map_src: impl Fn(SourceError) -> E,
    mut on_start: impl FnMut(&mut Vec<u8>, &mut u64, bool) -> Result<bool, E>,
    mut find_split: impl FnMut(&[u8]) -> Option<usize>,
    mut on_chunk: impl FnMut(&[u8], u64) -> Result<(), E>,
) -> Result<(), E> {
    let chunk_target = max_bytes.clamp(1, STREAM_CHUNK_TARGET);
    let (mut buf, mut base_off, mut started, mut eof, mut emitted) =
        (Vec::new(), 0u64, false, false, false);
    loop {
        if cancel.is_cancelled() {
            return Err(map_src(se(fmt, K::Cancelled, "cancelled")));
        }
        if !eof {
            let goal = (buf.len() + chunk_target).min(max_bytes.max(1));
            while buf.len() < goal {
                let prev = buf.len();
                let step = (goal - prev).min(STREAM_READ_STEP);
                buf.try_reserve(step)
                    .map_err(|_| map_src(se(fmt, K::OutOfMemory, "out of memory")))?;
                buf.resize(prev + step, 0);
                let n = reader
                    .read(&mut buf[prev..prev + step])
                    .map_err(|e| map_src(se(fmt, K::Io(e), "stream read failed")))?;
                buf.truncate(prev + n);
                if n == 0 {
                    eof = true;
                    break;
                }
            }
        }
        if !started {
            if !on_start(&mut buf, &mut base_off, eof)? {
                continue;
            }
            started = true;
        }
        if buf.is_empty() {
            if emit_empty && !emitted {
                if cancel.is_cancelled() {
                    return Err(map_src(se(fmt, K::Cancelled, "cancelled")));
                }
                on_chunk(&[], 0)?;
            }
            return Ok(());
        }
        if max_bytes == 0 {
            return Err(map_src(se(
                fmt,
                K::OutOfMemory,
                "stream exceeds max_bytes limit",
            )));
        }
        let split = if eof {
            Some(buf.len())
        } else {
            find_split(&buf)
        };
        if let Some(end) = split.filter(|&n| n > 0) {
            if cancel.is_cancelled() {
                return Err(map_src(se(fmt, K::Cancelled, "cancelled")));
            }
            on_chunk(&buf[..end], base_off)?;
            emitted = true;
            buf.drain(..end);
            base_off += end as u64;
            if eof && buf.is_empty() {
                return Ok(());
            }
        } else if buf.len() >= max_bytes {
            return Err(map_src(se(
                fmt,
                K::OutOfMemory,
                "record exceeds max_bytes limit",
            )));
        }
    }
}

#[cfg(feature = "fmt-json")]
fn for_each_json_chunk<E>(
    reader: &mut dyn ByteRead,
    fmt: F,
    max_bytes: usize,
    cancel: &dyn CancelToken,
    map_src: impl Fn(SourceError) -> E,
    on_chunk: impl FnMut(&[u8], u64) -> Result<(), E>,
) -> Result<(), E> {
    let rs = fmt == F::Rfc7464;
    for_each_framed_chunk(
        reader,
        fmt,
        max_bytes,
        false,
        cancel,
        &map_src,
        |buf, off, eof| {
            if buf.starts_with(b"\xEF\xBB\xBF") {
                buf.drain(..3);
                *off += 3;
            }
            if !rs {
                return Ok(true);
            }
            let ws = buf
                .iter()
                .position(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
                .unwrap_or(buf.len());
            if ws > 0 {
                buf.drain(..ws);
                *off += ws as u64;
            }
            if buf.is_empty() {
                return Ok(eof);
            }
            if buf[0] != 0x1E {
                return Err(map_src(
                    se(fmt, K::Corrupt, "RFC 7464 must start with 0x1E").with_offset(*off),
                ));
            }
            Ok(true)
        },
        |buf| {
            if rs {
                (buf.len() > 1)
                    .then(|| memchr::memrchr(0x1E, &buf[1..]).map(|r| 1 + r))
                    .flatten()
            } else {
                memchr::memrchr(b'\n', buf).map(|r| r + 1)
            }
        },
        on_chunk,
    )
}

#[cfg(feature = "fmt-csv")]
fn last_unquoted_row_end(buf: &[u8], quote: u8, comment: Option<u8>) -> Option<usize> {
    let (mut in_q, mut last, mut pos) = (false, 0usize, 0usize);
    while pos < buf.len() {
        if !in_q
            && let Some(c) = comment
            && (pos == 0 || buf[pos - 1] == b'\n')
            && buf[pos] == c
        {
            match memchr::memchr(b'\n', &buf[pos..]) {
                Some(r) => {
                    pos += r + 1;
                    last = pos;
                    continue;
                }
                None => break,
            }
        }
        let Some(r) = memchr::memchr2(b'\n', quote, &buf[pos..]) else {
            break;
        };
        let i = pos + r;
        if buf[i] == quote {
            in_q = !in_q;
        } else if !in_q {
            last = i + 1;
        }
        pos = i + 1;
    }
    (last > 0).then_some(last)
}

#[cfg(feature = "fmt-csv")]
#[allow(clippy::too_many_arguments)]
fn stream_csv_batches<E>(
    reader: &mut dyn ByteRead,
    fmt: F,
    ro: &ReadOptions,
    max_bytes: usize,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
    map_src: impl Fn(SourceError) -> E,
    mut on_chunk: impl FnMut(&[String], &[LogicalType], &[VectorBatch<'_>], bool) -> Result<(), E>,
) -> Result<(), E> {
    let (co, quote) = (csv_options_for(fmt, ro), ro.csv_quote.unwrap_or(b'"'));
    let (mut schema, mut names, mut ltypes) =
        (None::<fmts::csv::CsvSchema>, Vec::new(), Vec::new());
    for_each_framed_chunk(
        reader,
        fmt,
        max_bytes,
        true,
        cancel,
        &map_src,
        |_, _, _| Ok(true),
        |buf| last_unquoted_row_end(buf, quote, ro.csv_comment),
        |chunk, base| {
            let (first, bs) = if let Some(sh) = &schema {
                let mut cco = co.clone();
                cco.has_header = Some(false);
                let (_, bs) = fmts::csv::read_csv_batches(
                    chunk,
                    Some(sh.clone()),
                    cco,
                    None,
                    Vec::new(),
                    exec,
                    cancel,
                )
                .map_err(|e| map_src(shift_off(super::retag_src(fmt, e), base)))?;
                (false, bs)
            } else {
                if chunk.is_empty() {
                    return on_chunk(&[], &[], &[], true);
                }
                let mut sh = fmts::csv::sniff_csv(chunk, &co)
                    .map_err(|e| map_src(super::retag_src(fmt, e)))?;
                names = sh.columns.iter().map(|c| c.name.clone()).collect();
                ltypes = sh.columns.iter().map(|c| c.logical_type.clone()).collect();
                let (_, bs) = fmts::csv::read_csv_batches(
                    chunk,
                    Some(sh.clone()),
                    co.clone(),
                    None,
                    Vec::new(),
                    exec,
                    cancel,
                )
                .map_err(|e| map_src(super::retag_src(fmt, e)))?;
                (sh.has_header, sh.data_start) = (false, 0);
                schema = Some(sh);
                (true, bs)
            };
            on_chunk(&names, &ltypes, &bs, first)
        },
    )
}

#[cfg(any(feature = "fmt-json", feature = "fmt-csv", feature = "fmt-logfmt"))]
fn shift_off(mut err: SourceError, base: u64) -> SourceError {
    if let Some(off) = err.offset {
        err.offset = Some(off.saturating_add(base));
    }
    err
}

#[cfg(feature = "fmt-json")]
fn shift_conv(err: StreamConvertError, base: u64) -> StreamConvertError {
    match err {
        StreamConvertError::Source(s) => StreamConvertError::Source(shift_off(s, base)),
        other => other,
    }
}

#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-csv",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-logfmt"
    )
))]
enum TableStreamSink {
    Batch(Box<dyn FormatBatchWriter>),
    Tree(Box<dyn FormatWriter>),
}

#[cfg(all(
    feature = "__columnar",
    any(
        feature = "fmt-csv",
        feature = "fmt-arrow",
        feature = "fmt-avro",
        feature = "fmt-logfmt"
    )
))]
impl TableStreamSink {
    #[cfg(feature = "fmt-arrow")]
    fn supports(to: F) -> bool {
        let tf = to.caps().flags;
        (tf.contains(C::WRITE_BATCH) && to != F::Json)
            || (tf.contains(C::WRITE_TREE) && tf.contains(C::MULTI_DOC))
    }

    #[allow(dead_code)]
    fn open(to: F, opts: &WriteOptions) -> Result<Option<Self>, StreamConvertError> {
        Self::open_with_tz(to, opts, None)
    }

    fn open_with_tz(
        to: F,
        opts: &WriteOptions,
        tz: Option<crate::model::columnar::TimezoneTable>,
    ) -> Result<Option<Self>, StreamConvertError> {
        let tf = to.caps().flags;
        let werr = |e| StreamConvertError::Write(to, e);
        if tf.contains(C::WRITE_BATCH) && to != F::Json {
            Ok(Some(Self::Batch(
                make_batch_writer_with_tz(to, opts.clone(), tz).map_err(werr)?,
            )))
        } else if tf.contains(C::WRITE_TREE) && tf.contains(C::MULTI_DOC) {
            Ok(Some(Self::Tree(
                make_tree_writer(to, opts.clone()).map_err(werr)?,
            )))
        } else {
            Ok(None)
        }
    }
    fn push(
        &mut self,
        to: F,
        names: &[String],
        ltypes: &[LogicalType],
        batches: &[VectorBatch<'_>],
        first: bool,
        out: &mut dyn ByteWrite,
    ) -> Result<(), StreamConvertError> {
        let werr = |e| StreamConvertError::Write(to, e);
        match self {
            Self::Batch(w) => {
                if first {
                    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
                    w.begin(&refs, ltypes, out).map_err(werr)?;
                }
                for b in batches {
                    w.write_batch(b, out).map_err(werr)?;
                }
                Ok(())
            }
            Self::Tree(w) => {
                write_batches_to_tree(names, batches, true, w.as_mut(), out).map_err(werr)
            }
        }
    }
    fn finish(self, to: F, out: &mut dyn ByteWrite) -> Result<(), StreamConvertError> {
        let werr = |e| StreamConvertError::Write(to, e);
        match self {
            Self::Batch(mut w) => w.finish(out).map_err(werr)?,
            Self::Tree(mut w) => w.finish(out).map_err(werr)?,
        };
        out.flush()?;
        Ok(())
    }
}

#[cfg(all(
    feature = "__columnar",
    any(feature = "fmt-arrow", feature = "fmt-avro")
))]
fn drain_table_stream(
    mut sink: TableStreamSink,
    to: F,
    names: &[String],
    ltypes: &[LogicalType],
    writer: &mut dyn ByteWrite,
    mut next_batch: impl FnMut() -> Result<Option<VectorBatch<'static>>, StreamConvertError>,
) -> Result<(), StreamConvertError> {
    let mut first = true;
    while let Some(b) = next_batch()? {
        sink.push(to, names, ltypes, &[b], first, writer)?;
        first = false;
    }
    if first {
        sink.push(to, names, ltypes, &[], true, writer)?;
    }
    sink.finish(to, writer)
}

/// Validates a sequential [`ByteRead`] stream as `fmt` while bounding memory to `max_bytes`.
pub(crate) fn validate_stream_dyn(
    reader: &mut dyn ByteRead,
    fmt: F,
    opts: &ReadOptions,
    max_bytes: usize,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<(), SourceError> {
    with_decompressed(
        reader,
        fmt,
        max_bytes,
        |e| e,
        |r| {
            #[cfg(feature = "fmt-json")]
            if matches!(fmt, F::Ndjson | F::Rfc7464) {
                return for_each_json_chunk(
                    r,
                    fmt,
                    max_bytes,
                    cancel,
                    |e| e,
                    |chunk, base| {
                        validate_bytes(chunk, fmt, opts, exec, cancel)
                            .map_err(|e| shift_off(e, base))
                    },
                );
            }
            #[cfg(feature = "fmt-logfmt")]
            if fmt == F::Logfmt {
                return for_each_framed_chunk(
                    r,
                    fmt,
                    max_bytes,
                    false,
                    cancel,
                    |e| e,
                    |_, _, _| Ok(true),
                    |buf| memchr::memrchr(b'\n', buf).map(|i| i + 1),
                    |chunk, base| {
                        crate::formats::logfmt::validate_logfmt(
                            chunk,
                            crate::formats::logfmt::LogfmtOptions {
                                strip_bom: base == 0,
                                ..logfmt_options(opts)
                            },
                        )
                        .map_err(|e| shift_off(e, base))
                    },
                );
            }
            #[cfg(feature = "fmt-csv")]
            if matches!(fmt, F::Csv | F::Tsv) {
                return stream_csv_batches(
                    r,
                    fmt,
                    opts,
                    max_bytes,
                    exec,
                    cancel,
                    |e| e,
                    |_, _, _, _| Ok(()),
                );
            }
            #[cfg(feature = "fmt-arrow")]
            if fmt == F::ArrowIpc {
                let mut pre = PrefixReader::peek(r, 6)
                    .map_err(|e| se(fmt, K::Io(e), "stream read failed"))?;
                if !pre.prefix().starts_with(fmts::arrow::ARROW_MAGIC) {
                    let mut ar = fmts::arrow::ArrowStreamReader::try_new(pre, Default::default())?;
                    while ar.next_batch()?.is_some() {
                        if cancel.is_cancelled() {
                            return Err(se(fmt, K::Cancelled, "cancelled"));
                        }
                    }
                    return Ok(());
                }
                return validate_bytes(
                    &read_bounded(&mut pre, fmt, max_bytes)?,
                    fmt,
                    opts,
                    exec,
                    cancel,
                );
            }
            #[cfg(feature = "fmt-avro")]
            if fmt == F::Avro {
                let mut ar = fmts::avro::AvroStreamReader::try_new(r, Default::default())?;
                while ar.next_batch(cancel)?.is_some() {}
                return Ok(());
            }
            validate_bytes(&read_bounded(r, fmt, max_bytes)?, fmt, opts, exec, cancel)
        },
    )
}

/// Attempts bounded-memory streaming conversion from `reader` into `writer`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn try_convert_stream(
    reader: &mut dyn ByteRead,
    from: F,
    writer: &mut dyn ByteWrite,
    to: F,
    ro: &ReadOptions,
    opts: &WriteOptions,
    max_bytes: usize,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<StreamConvertOutcome, StreamConvertError> {
    let _ = (&writer, to, ro, opts, exec, cancel);
    with_decompressed(reader, from, max_bytes, StreamConvertError::Source, |r| {
        #[cfg(feature = "fmt-json")]
        if matches!(from, F::Ndjson | F::Rfc7464)
            && let Some(done) =
                try_stream_json_records(r, from, writer, to, ro, opts, max_bytes, exec, cancel)?
        {
            return Ok(done);
        }
        #[cfg(feature = "fmt-logfmt")]
        if from == F::Logfmt
            && to.caps().flags.contains(C::WRITE_TREE)
            && to.caps().flags.contains(C::MULTI_DOC)
        {
            let werr = |e| StreamConvertError::Write(to, e);
            let mut w = make_tree_writer(to, opts.clone()).map_err(werr)?;
            for_each_framed_chunk(
                r,
                from,
                max_bytes,
                false,
                cancel,
                StreamConvertError::Source,
                |_, _, _| Ok(true),
                |buf| memchr::memrchr(b'\n', buf).map(|i| i + 1),
                |chunk, base| {
                    crate::formats::logfmt::for_each_logfmt_tape::<StreamConvertError>(
                        chunk,
                        crate::formats::logfmt::LogfmtOptions {
                            strip_bom: base == 0,
                            ..logfmt_options(ro)
                        },
                        |t| w.write_tree(t, None, writer).map(|_| ()).map_err(werr),
                    )
                    .map_err(|e| match e {
                        StreamConvertError::Source(s) => {
                            StreamConvertError::Source(shift_off(s, base))
                        }
                        other => other,
                    })
                },
            )?;
            w.finish(writer).map_err(werr)?;
            writer.flush()?;
            return Ok(StreamConvertOutcome::Done);
        }
        #[cfg(all(feature = "fmt-logfmt", feature = "__columnar"))]
        if from == F::Logfmt
            && let Some(mut sink) = TableStreamSink::open(to, opts)?
        {
            let lo = logfmt_options(ro);
            let mut schema: Option<(Vec<String>, Vec<LogicalType>)> = None;
            let mut began = false;
            for_each_framed_chunk(
                r,
                from,
                max_bytes,
                false,
                cancel,
                StreamConvertError::Source,
                |_, _, _| Ok(true),
                |buf| memchr::memrchr(b'\n', buf).map(|i| i + 1),
                |chunk, base| {
                    if chunk.is_empty() {
                        return Ok(());
                    }
                    let chunk_lo = crate::formats::logfmt::LogfmtOptions {
                        strip_bom: base == 0 && lo.strip_bom,
                        ..lo
                    };
                    let (names, ltypes) = match schema.as_ref() {
                        Some(s) => s,
                        None => {
                            let (ns, ts) =
                                crate::formats::logfmt::sniff_logfmt_schema(chunk, chunk_lo)
                                    .map_err(|e| StreamConvertError::Source(shift_off(e, base)))?;
                            if ns.is_empty() {
                                return Ok(());
                            }
                            schema.insert((ns, ts))
                        }
                    };
                    let ra: alloc::sync::Arc<dyn crate::host::ReadAt> =
                        alloc::sync::Arc::new(crate::host::OwnedReadAt::from_vec(chunk.to_vec()));
                    let pr = crate::formats::logfmt::LogfmtProjectedReader::new(
                        ra,
                        chunk_lo,
                        names.clone(),
                        ltypes.clone(),
                        Vec::new(),
                        None,
                    );
                    let mut cur = pr.new_cursor();
                    let mut batch = VectorBatch::dense(Vec::new(), 0, 0);
                    while cur
                        .next_batch(&mut batch, cancel)
                        .map_err(|e| StreamConvertError::Source(shift_off(e, base)))?
                    {
                        sink.push(
                            to,
                            names,
                            ltypes,
                            core::slice::from_ref(&batch),
                            !began,
                            writer,
                        )?;
                        began = true;
                    }
                    Ok(())
                },
            )?;
            if !began {
                let (ns, ts) = schema
                    .as_ref()
                    .map_or((&[][..], &[][..]), |(n, t)| (n.as_slice(), t.as_slice()));
                sink.push(to, ns, ts, &[], true, writer)?;
            }
            sink.finish(to, writer)?;
            return Ok(StreamConvertOutcome::Done);
        }
        #[cfg(feature = "fmt-csv")]
        if matches!(from, F::Csv | F::Tsv)
            && let Some(mut sink) = TableStreamSink::open(to, opts)?
        {
            stream_csv_batches(
                r,
                from,
                ro,
                max_bytes,
                exec,
                cancel,
                StreamConvertError::Source,
                |n, t, bs, first| sink.push(to, n, t, bs, first, writer),
            )?;
            sink.finish(to, writer)?;
            return Ok(StreamConvertOutcome::Done);
        }
        #[cfg(feature = "fmt-arrow")]
        if from == F::ArrowIpc && TableStreamSink::supports(to) {
            let mut pre = PrefixReader::peek(r, 6)?;
            if !pre.prefix().starts_with(fmts::arrow::ARROW_MAGIC) {
                let mut ar = fmts::arrow::ArrowStreamReader::try_new(pre, Default::default())
                    .map_err(|e| StreamConvertError::Source(e.into()))?;
                let tz = ar.timezone_table().clone();
                let sink = TableStreamSink::open_with_tz(
                    to,
                    opts,
                    (to == F::ArrowIpc && !tz.is_empty()).then_some(tz),
                )?
                .unwrap();
                let names: Vec<String> =
                    ar.schema().fields.iter().map(|f| f.name.clone()).collect();
                let ltypes = ar.schema().logical_types();
                drain_table_stream(sink, to, &names, &ltypes, writer, || {
                    if cancel.is_cancelled() {
                        return Err(StreamConvertError::Source(se(
                            from,
                            K::Cancelled,
                            "cancelled",
                        )));
                    }
                    ar.next_batch()
                        .map_err(|e| StreamConvertError::Source(e.into()))
                })?;
                return Ok(StreamConvertOutcome::Done);
            }
            return Ok(StreamConvertOutcome::Buffered(read_bounded(
                &mut pre, from, max_bytes,
            )?));
        }
        #[cfg(feature = "fmt-avro")]
        if from == F::Avro
            && let Some(sink) = TableStreamSink::open(to, opts)?
        {
            let mut ar = fmts::avro::AvroStreamReader::try_new(r, Default::default())
                .map_err(|e| StreamConvertError::Source(e.into()))?;
            let names = ar.meta().schema.column_names();
            let ltypes = ar.logical_schema().to_vec();
            drain_table_stream(sink, to, &names, &ltypes, writer, || {
                ar.next_batch(cancel)
                    .map_err(|e| StreamConvertError::Source(e.into()))
            })?;
            return Ok(StreamConvertOutcome::Done);
        }
        Ok(StreamConvertOutcome::Buffered(read_bounded(
            r, from, max_bytes,
        )?))
    })
}

#[cfg(feature = "fmt-json")]
#[allow(clippy::too_many_arguments)]
fn try_stream_json_records(
    r: &mut dyn ByteRead,
    from: F,
    writer: &mut dyn ByteWrite,
    to: F,
    ro: &ReadOptions,
    opts: &WriteOptions,
    max_bytes: usize,
    exec: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<Option<StreamConvertOutcome>, StreamConvertError> {
    let (tf, werr) = (to.caps().flags, |e| StreamConvertError::Write(to, e));
    let _ = exec;
    if tf.contains(C::WRITE_TREE) && tf.contains(C::MULTI_DOC) {
        let mut w = make_tree_writer(to, opts.clone()).map_err(werr)?;
        for_each_json_chunk(
            r,
            from,
            max_bytes,
            cancel,
            StreamConvertError::Source,
            |chunk, base| {
                super::for_each_doc_tape::<StreamConvertError>(chunk, from, ro, |t, fa| {
                    w.write_tree(t, fa, writer).map(|_| ()).map_err(werr)
                })
                .map_err(|e| shift_conv(e, base))
            },
        )?;
        w.finish(writer).map_err(werr)?;
        writer.flush()?;
        return Ok(Some(StreamConvertOutcome::Done));
    }
    if to == F::Json && tf.contains(C::WRITE_TREE) {
        let mut w = make_tree_writer(F::Json, opts.clone()).map_err(werr)?;
        let (step, mut first, mut in_arr, mut doc_buf) =
            (json_indent_step(opts), None::<Vec<u8>>, false, Vec::new());
        for_each_json_chunk(
            r,
            from,
            max_bytes,
            cancel,
            StreamConvertError::Source,
            |chunk, base| {
                super::for_each_doc_tape::<StreamConvertError>(chunk, from, ro, |t, fa| {
                    doc_buf.clear();
                    w.write_tree(t, fa, &mut doc_buf).map_err(werr)?;
                    if in_arr {
                        writer.write_all(if opts.compact { b"," } else { b",\n" })?;
                        write_json_array_elem(&doc_buf, opts.compact, &step, writer)?;
                    } else if let Some(d0) = first.take() {
                        writer.write_all(if opts.compact { b"[" } else { b"[\n" })?;
                        write_json_array_elem(&d0, opts.compact, &step, writer)?;
                        writer.write_all(if opts.compact { b"," } else { b",\n" })?;
                        write_json_array_elem(&doc_buf, opts.compact, &step, writer)?;
                        in_arr = true;
                    } else {
                        first = Some(doc_buf.clone());
                    }
                    Ok(())
                })
                .map_err(|e| shift_conv(e, base))
            },
        )?;
        w.finish(&mut Vec::new()).map_err(werr)?;
        if in_arr {
            writer.write_all(if opts.compact { b"]\n" } else { b"\n]\n" })?;
        } else if let Some(d0) = first {
            writer.write_all(&d0)?;
        }
        writer.flush()?;
        return Ok(Some(StreamConvertOutcome::Done));
    }
    #[cfg(all(feature = "fmt-json", feature = "__columnar"))]
    if matches!(from, F::Ndjson | F::Rfc7464) && tf.contains(C::WRITE_BATCH) && to != F::Json {
        use crate::model::columnar::{LogicalType, widen_logical_type};
        let mut w = make_batch_writer(to, opts.clone()).map_err(werr)?;
        let mut state: Option<(
            crate::model::columnar::ProjectionPlan,
            alloc::collections::BTreeMap<alloc::string::String, usize>,
            Vec<LogicalType>,
        )> = None;
        for_each_json_chunk(
            r,
            from,
            max_bytes,
            cancel,
            StreamConvertError::Source,
            |chunk, base| {
                let batches = if let Some((p, locked_map, locked_schema)) = &state {
                    let (chunk_names, chunk_schema) = infer_json_stream_schema_raw(chunk, from, ro)
                        .map_err(|e| StreamConvertError::Source(shift_off(e, base)))?;
                    for (cname, cty) in chunk_names.iter().zip(chunk_schema.iter()) {
                        let Some(&idx) = locked_map.get(cname) else {
                            return Err(StreamConvertError::Source(shift_off(
                                se(
                                    from,
                                    K::TypeMismatch,
                                    "streaming JSON schema drift: new column appeared after initial chunk",
                                ),
                                base,
                            )));
                        };
                        let ltype = &locked_schema[idx];
                        if *cty != LogicalType::Null && widen_logical_type(ltype, cty) != *ltype {
                            return Err(StreamConvertError::Source(shift_off(
                                se(
                                    from,
                                    K::TypeMismatch,
                                    "streaming JSON schema drift: column type changed after initial chunk",
                                ),
                                base,
                            )));
                        }
                    }
                    let (_, bs) = scan_json_stream_with_plan(chunk, from, p.clone(), exec, cancel)
                        .map_err(|e| StreamConvertError::Source(shift_off(e, base)))?;
                    bs
                } else {
                    let (names, schema) = infer_json_stream_schema(chunk, from, ro)
                        .map_err(|e| StreamConvertError::Source(shift_off(e, base)))?;
                    if names.is_empty() {
                        return Ok(());
                    }
                    let p = compile_ndjson_plan(&names, &schema)?;
                    let (out_schema, bs) =
                        scan_json_stream_with_plan(chunk, from, p.clone(), exec, cancel)
                            .map_err(|e| StreamConvertError::Source(shift_off(e, base)))?;
                    let refs: Vec<&str> = names.iter().map(alloc::string::String::as_str).collect();
                    w.begin(&refs, &out_schema, writer).map_err(werr)?;
                    let locked_map: alloc::collections::BTreeMap<alloc::string::String, usize> =
                        names.into_iter().enumerate().map(|(i, n)| (n, i)).collect();
                    state = Some((p, locked_map, out_schema));
                    bs
                };
                for b in &batches {
                    if b.has_outliers() {
                        return Err(StreamConvertError::Source(shift_off(
                            se(
                                from,
                                K::TypeMismatch,
                                "streaming JSON schema drift: incompatible row value",
                            ),
                            base,
                        )));
                    }
                    w.write_batch(b, writer).map_err(werr)?;
                }
                Ok(())
            },
        )?;
        if state.is_none() {
            w.begin(&[], &[], writer).map_err(werr)?;
        }
        w.finish(writer).map_err(werr)?;
        writer.flush()?;
        return Ok(Some(StreamConvertOutcome::Done));
    }
    Ok(None)
}
