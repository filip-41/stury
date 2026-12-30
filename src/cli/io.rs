//! CLI host I/O helpers: `LazyExecutor`, `FileReadAt` vs `PeekByteRead`, streaming
//! decompression/transcoding (`gzip`, `zstd`, `lz4`), format sniffing, `FsModuleLoader`,
//! `AtomicFileWriter` (for `--in-place` and lazy `-o`), and Unix `SIGPIPE` clean termination.

use std::env;
use std::fmt::Display;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

use stury::formats::detect::{
    CompressionKind, DEFAULT_PEEK_BYTES, PeekReader, SniffResult, TextEncoding as DetectEncoding,
    sniff_bytes_with_eof,
};
use stury::host::{
    ByteRead, Executor, FileReadAt, InlineExecutor, IoError, OwnedReadAt, ReadAt, ReadAtByteRead,
    StdRead, ThreadPoolExecutor,
};
use stury::io::compress::{DEFAULT_MAX_DECOMPRESSED_BYTES, Lz4FrameReader};
use stury::io::stream::{StreamEncoding, TranscodingReader};
use stury::io::{Bzip2Reader, Compression, XzReader, decompress_auto, detect_compression};
use stury::lang::jq::ModuleLoader;
use stury::model::format::FormatId;

use super::args::CliOptions;
use super::diag::CliError as E;

/// Inputs smaller than 256 KiB run inline with zero thread-pool spinup.
pub(crate) const INLINE_THRESHOLD_BYTES: u64 = 256 * 1024;
/// Sensitive directory components refused inside workspace-jailed `serve`/`mcp` paths and SQL globs.
pub(crate) const SENSITIVE_DIR_COMPONENTS: &[&str] = &[".ssh", ".gnupg", ".aws", ".kube", ".git"];
const OLE2_MAGIC: &[u8; 8] = b"\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1";

#[inline]
pub(crate) fn is_sensitive_dir_component(name: &str) -> bool {
    SENSITIVE_DIR_COMPONENTS
        .iter()
        .any(|&b| name.eq_ignore_ascii_case(b))
}

pub(crate) fn has_sensitive_component(path: &Path) -> bool {
    path.components().any(|c| match c {
        std::path::Component::Normal(os) => os.to_str().is_some_and(is_sensitive_dir_component),
        _ => false,
    })
}

pub(crate) fn is_binary_format(fmt: FormatId) -> bool {
    matches!(
        fmt,
        FormatId::Cbor
            | FormatId::MsgPack
            | FormatId::Parquet
            | FormatId::Orc
            | FormatId::ArrowIpc
            | FormatId::Avro
            | FormatId::Sty
            | FormatId::Sqlite
            | FormatId::Xlsx
            | FormatId::Ods
            | FormatId::Protobuf
    )
}

pub(crate) fn compression_name(c: CompressionKind) -> &'static str {
    match c {
        CompressionKind::None => "none",
        CompressionKind::Gzip => "gzip",
        CompressionKind::Zstd => "zstd",
        CompressionKind::Lz4 => "lz4",
        CompressionKind::Bzip2 => "bzip2",
        CompressionKind::Xz => "xz",
        CompressionKind::Brotli => "brotli",
    }
}

fn io_use(ctx: &str, e: impl Display) -> E {
    E::usage(format!("stury: {ctx}: {e}"))
}

pub(crate) fn map_stream_err(ctx: &str, e: IoError) -> E {
    if super::cancel::is_cancelled() {
        return super::cancel::cancelled_error();
    }
    match e {
        IoError::OutOfMemory => E::runtime(format!("stury: {ctx}: input exceeds memory limit")),
        IoError::Corrupt | IoError::UnexpectedEof => {
            E::runtime(format!("stury: {ctx}: corrupt compressed or encoded input"))
        }
        other => io_use(ctx, other),
    }
}

fn map_tx_enc(enc: DetectEncoding) -> Option<StreamEncoding> {
    match enc {
        DetectEncoding::Utf16Le => Some(StreamEncoding::Utf16Le),
        DetectEncoding::Utf16Be => Some(StreamEncoding::Utf16Be),
        DetectEncoding::Utf32Le => Some(StreamEncoding::Utf32Le),
        DetectEncoding::Utf32Be => Some(StreamEncoding::Utf32Be),
        _ => None,
    }
}

pub(crate) fn read_retry(r: &mut impl Read, buf: &mut [u8]) -> io::Result<usize> {
    loop {
        match r.read(buf) {
            Err(e) if e.kind() == io::ErrorKind::Interrupted && !super::cancel::is_cancelled() => {}
            res => return res,
        }
    }
}

pub(crate) fn has_uri_scheme(s: &str) -> bool {
    s.find(':').is_some_and(|i| {
        let p = &s.as_bytes()[..i];
        !p.is_empty()
            && p[0].is_ascii_alphabetic()
            && p[1..]
                .iter()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
    })
}

pub(crate) enum RegularReadErr {
    Io(&'static str, io::Error),
    NotRegular,
    TooLarge,
}

pub(crate) fn read_open_file_capped_with_meta(
    f: File,
    meta: &fs::Metadata,
    max_bytes: u64,
) -> Result<Vec<u8>, RegularReadErr> {
    if !meta.is_file() {
        return Err(RegularReadErr::NotRegular);
    }
    if meta.len() > max_bytes {
        return Err(RegularReadErr::TooLarge);
    }
    let mut buf = Vec::new();
    f.take(max_bytes.saturating_add(1))
        .read_to_end(&mut buf)
        .map_err(|e| RegularReadErr::Io("read", e))?;
    if buf.len() as u64 > max_bytes {
        Err(RegularReadErr::TooLarge)
    } else {
        Ok(buf)
    }
}

pub(crate) struct ByteReadToStd<R>(pub(crate) R);
impl<R: ByteRead> Read for ByteReadToStd<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.read(buf).map_err(|e| {
            let k = match e {
                IoError::OutOfMemory => io::ErrorKind::OutOfMemory,
                IoError::Corrupt => io::ErrorKind::InvalidData,
                IoError::UnexpectedEof => io::ErrorKind::UnexpectedEof,
                IoError::BrokenPipe => io::ErrorKind::BrokenPipe,
                _ => io::ErrorKind::Other,
            };
            io::Error::new(k, e.to_string())
        })
    }
}

struct LimitedRead<R>(R, u64);
impl<R: Read> Read for LimitedRead<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        let cap = usize::try_from(self.1)
            .unwrap_or(usize::MAX)
            .saturating_add(1)
            .min(buf.len());
        let n = self.0.read(&mut buf[..cap])?;
        if n as u64 > self.1 {
            return Err(io::Error::new(
                io::ErrorKind::OutOfMemory,
                "decompressed input exceeds --max-memory limit",
            ));
        }
        self.1 -= n as u64;
        Ok(n)
    }
}

#[cfg(all(feature = "io-zstd-c", not(target_family = "wasm")))]
struct ZstdErrMap<R>(R);
#[cfg(all(feature = "io-zstd-c", not(target_family = "wasm")))]
impl<R: Read> Read for ZstdErrMap<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.read(buf).map_err(|e| {
            if e.kind() == io::ErrorKind::Other {
                io::Error::new(io::ErrorKind::InvalidData, e)
            } else {
                e
            }
        })
    }
}

#[cfg(all(feature = "io-gzip", not(target_family = "wasm")))]
struct GzipReader<R> {
    inner: R,
    inf: zlib_rs::Inflate,
    buf: Vec<u8>,
    pos: usize,
    len: usize,
    eof: bool,
    done: bool,
}
#[cfg(all(feature = "io-gzip", not(target_family = "wasm")))]
impl<R: Read> Read for GzipReader<R> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() || self.done {
            return Ok(0);
        }
        let refill = |s: &mut Self| -> io::Result<()> {
            if s.pos == s.len && !s.eof {
                match read_retry(&mut s.inner, &mut s.buf)? {
                    0 => s.eof = true,
                    n => (s.pos, s.len) = (0, n),
                }
            }
            Ok(())
        };
        loop {
            refill(self)?;
            let (bi, bo) = (self.inf.total_in() as usize, self.inf.total_out() as usize);
            let st = self
                .inf
                .decompress(
                    &self.buf[self.pos..self.len],
                    out,
                    zlib_rs::InflateFlush::NoFlush,
                )
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "corrupt gzip"))?;
            let (cons, prod) = (
                self.inf.total_in() as usize - bi,
                self.inf.total_out() as usize - bo,
            );
            self.pos += cons;
            if st == zlib_rs::Status::StreamEnd {
                refill(self)?;
                if self.pos < self.len {
                    self.inf = zlib_rs::Inflate::new(true, 31);
                } else {
                    self.done = true;
                }
            }
            if prod > 0 || self.done {
                return Ok(prod);
            }
            if cons == 0 && (self.eof || st == zlib_rs::Status::BufError) {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "truncated gzip"));
            }
        }
    }
}

#[cfg(all(
    feature = "io-zstd",
    not(all(feature = "io-zstd-c", not(target_family = "wasm")))
))]
struct RuzstdAdapter<R>(R);
#[cfg(all(
    feature = "io-zstd",
    not(all(feature = "io-zstd-c", not(target_family = "wasm")))
))]
impl<R: Read> ruzstd::io::Read for RuzstdAdapter<R> {
    fn read(&mut self, b: &mut [u8]) -> Result<usize, ruzstd::io::Error> {
        self.0
            .read(b)
            .map_err(|_| ruzstd::io::Error::from(ruzstd::io::ErrorKind::Other))
    }
}
#[cfg(all(
    feature = "io-zstd",
    not(all(feature = "io-zstd-c", not(target_family = "wasm")))
))]
impl<R: Read> Read
    for RuzstdAdapter<
        ruzstd::decoding::StreamingDecoder<RuzstdAdapter<R>, ruzstd::decoding::FrameDecoder>,
    >
{
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        use ruzstd::io::Read as _;
        self.0
            .read(out)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "corrupt zstd"))
    }
}

fn check_unsupported_container(
    head: &[u8],
    sn: &SniffResult,
    name: &str,
    path: Option<&str>,
    explicit_fmt: Option<FormatId>,
    full_peek: bool,
) -> Result<(), E> {
    let path_fmt = explicit_fmt.or_else(|| detect_format_from_path(path));
    let is_br = path.is_some_and(|p| {
        let l = p.to_ascii_lowercase();
        l.ends_with(".br") || l.ends_with(".brotli")
    });
    let unsup = match sn.compression {
        CompressionKind::Brotli if path_fmt.is_none() && (is_br || head.len() >= 16) => {
            Some(("brotli", "brotli -dc"))
        }
        _ => None,
    };
    if let Some((kind, cmd)) = unsup {
        return Err(E::runtime(format!(
            "stury: {name}: {kind} compression is not supported (decompress first, e.g. '{cmd} {name} | stury ...')"
        )));
    }
    if full_peek
        && sn.is_zip
        && sn.format.is_none()
        && !matches!(path_fmt, Some(FormatId::Xlsx | FormatId::Ods))
    {
        return Err(E::runtime(format!(
            "stury: {name}: generic ZIP archive is not a supported document format (extract an entry or pass an .xlsx/.ods spreadsheet)"
        )));
    }
    if head.starts_with(OLE2_MAGIC) && path_fmt.is_none() {
        return Err(E::runtime(format!(
            "stury: {name}: legacy binary .xls (OLE2) format is not supported (convert to .xlsx or .csv first)"
        )));
    }
    Ok(())
}

fn probe_head(
    mut inner: Box<dyn Read + Send>,
) -> io::Result<(Vec<u8>, bool, Box<dyn Read + Send>)> {
    let (mut head, mut tmp, mut eof) = (Vec::new(), [0u8; 256], false);
    loop {
        let want = if head.is_empty() {
            256
        } else {
            16 - head.len()
        };
        match read_retry(&mut inner, &mut tmp[..want])? {
            0 => {
                eof = true;
                break;
            }
            n => head.extend_from_slice(&tmp[..n]),
        }
        let needs_more = head.len() < 16
            && (matches!(
                head.first(),
                Some(0x1F | 0x28 | 0x04 | 0x02 | 0x42 | 0xFD | 0x50 | 0xD0 | 0xFF | 0xFE | 0x00)
            ) || (head.len() >= 2 && (head[0] == 0 || head[1] == 0)));
        if !needs_more {
            break;
        }
    }
    Ok((head, eof, inner))
}

fn comp_to_kind(c: Compression) -> CompressionKind {
    match c {
        Compression::None => CompressionKind::None,
        Compression::Gzip => CompressionKind::Gzip,
        Compression::Zstd => CompressionKind::Zstd,
        Compression::Lz4 => CompressionKind::Lz4,
        Compression::Bzip2 => CompressionKind::Bzip2,
        Compression::Xz => CompressionKind::Xz,
    }
}

fn wrap_stream_pipeline(
    inner: Box<dyn Read + Send>,
    name: &str,
    path: Option<&str>,
    explicit_fmt: Option<FormatId>,
    max_memory: Option<usize>,
    transcode: (bool, Option<StreamEncoding>, bool),
    allow_decomp: bool,
) -> Result<(PeekByteRead, CompressionKind, SniffResult), E> {
    let (transcode_text, explicit_enc, lossy) = transcode;
    let (mut head, mut eof, mut rest) =
        probe_head(inner).map_err(|e| map_stream_err(name, IoError::from(e)))?;
    let mut sniffed = sniff_bytes_with_eof(&head, eof);
    check_unsupported_container(&head, &sniffed, name, path, explicit_fmt, eof)?;
    let outer_c = detect_compression(&head);
    let outer_comp = if outer_c == Compression::None {
        sniffed.compression
    } else {
        comp_to_kind(outer_c)
    };
    let mut cur: Box<dyn Read + Send> = Box::new(Cursor::new(head.clone()).chain(rest));
    if allow_decomp && outer_c != Compression::None {
        let mut decomp: Box<dyn Read + Send> = match outer_c {
            #[cfg(all(feature = "io-gzip", not(target_family = "wasm")))]
            Compression::Gzip => Box::new(GzipReader {
                inner: cur,
                inf: zlib_rs::Inflate::new(true, 31),
                buf: vec![0u8; 16 * 1024],
                pos: 0,
                len: 0,
                eof: false,
                done: false,
            }),
            #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm")))]
            Compression::Zstd => {
                let mut dec =
                    zstd::stream::read::Decoder::new(cur).map_err(|e| E::rt_at(name, e))?;
                dec.window_log_max(25).map_err(|e| E::rt_at(name, e))?;
                Box::new(ZstdErrMap(dec))
            }
            #[cfg(all(
                feature = "io-zstd",
                not(all(feature = "io-zstd-c", not(target_family = "wasm")))
            ))]
            Compression::Zstd => Box::new(RuzstdAdapter(
                ruzstd::decoding::StreamingDecoder::new(RuzstdAdapter(cur))
                    .map_err(|_| E::rt_at(name, "corrupt zstd"))?,
            )),
            Compression::Lz4 => {
                let r = Lz4FrameReader::new(StdRead::new(cur));
                Box::new(ByteReadToStd(match max_memory {
                    Some(lim) => r.with_max_output_bytes(lim as u64),
                    None => r,
                }))
            }
            Compression::Bzip2 => {
                let r = Bzip2Reader::new(StdRead::new(cur));
                Box::new(ByteReadToStd(match max_memory {
                    Some(lim) => r.with_max_output_bytes(lim as u64),
                    None => r,
                }))
            }
            Compression::Xz => {
                let r = XzReader::new(StdRead::new(cur));
                Box::new(ByteReadToStd(match max_memory {
                    Some(lim) => r.with_max_output_bytes(lim as u64),
                    None => r,
                }))
            }
            c => {
                return Err(E::runtime(format!(
                    "stury: {name}: compression '{}' is not supported in this build",
                    compression_name(comp_to_kind(c))
                )));
            }
        };
        if let Some(lim) = max_memory {
            decomp = Box::new(LimitedRead(decomp, lim as u64));
        }
        (head, eof, rest) =
            probe_head(decomp).map_err(|e| map_stream_err(name, IoError::from(e)))?;
        sniffed = sniff_bytes_with_eof(&head, eof);
        check_unsupported_container(&head, &sniffed, name, path, explicit_fmt, eof)?;
        cur = Box::new(Cursor::new(head).chain(rest));
    }
    let bin_hint = explicit_fmt
        .or_else(|| detect_format_from_path(path))
        .is_some_and(is_binary_format);
    let eff_enc = match explicit_enc {
        Some(enc) if enc != StreamEncoding::Auto || lossy => Some(enc),
        _ if lossy => Some(StreamEncoding::Auto),
        _ => map_tx_enc(sniffed.encoding),
    };
    let final_r: Box<dyn Read + Send> = if transcode_text
        && !bin_hint
        && let Some(enc) = eff_enc
    {
        Box::new(ByteReadToStd(
            TranscodingReader::new(PeekByteRead::new(cur), enc).with_lossy(lossy),
        ))
    } else {
        cur
    };
    Ok((PeekByteRead(PeekReader::new(final_r)), outer_comp, sniffed))
}

pub(crate) struct LazyExecutor {
    max_threads: usize,
    pool: OnceLock<ThreadPoolExecutor>,
}

impl LazyExecutor {
    pub(crate) fn new(threads: Option<usize>) -> Self {
        let max_threads = threads
            .unwrap_or_else(|| {
                std::thread::available_parallelism()
                    .map(usize::from)
                    .unwrap_or(1)
            })
            .max(1);
        Self {
            max_threads,
            pool: OnceLock::new(),
        }
    }
    pub(crate) fn select(&self, input_bytes: Option<u64>) -> &dyn Executor {
        if self.max_threads <= 1 || input_bytes.is_some_and(|n| n < INLINE_THRESHOLD_BYTES) {
            &InlineExecutor
        } else {
            self
        }
    }
}

impl Executor for LazyExecutor {
    fn parallelism(&self) -> usize {
        self.max_threads
    }
    fn run_parallel(&self, workers: usize, task: &(dyn Fn(usize, usize) + Sync)) {
        if workers <= 1 || self.max_threads <= 1 {
            task(0, 1);
        } else {
            self.pool
                .get_or_init(|| ThreadPoolExecutor::new(self.max_threads))
                .run_parallel(workers, task);
        }
    }
}

pub(crate) struct PeekByteRead(PeekReader<Box<dyn Read + Send>>);
impl PeekByteRead {
    pub(crate) fn new<R: Read + Send + 'static>(inner: R) -> Self {
        Self(PeekReader::new(Box::new(inner)))
    }
    pub(crate) fn sniff_result(&mut self) -> Option<SniffResult> {
        self.0.sniff().ok()
    }
    pub(crate) fn is_empty(&mut self) -> io::Result<bool> {
        self.0.peek(1).map(|b| b.is_empty())
    }
}
impl ByteRead for PeekByteRead {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        self.0.read(buf).map_err(IoError::from)
    }
}

fn probe_orc_tail(reader: &dyn ReadAt, len: u64, head: &[u8]) -> bool {
    if len < 10 || !head.starts_with(b"ORC") {
        return false;
    }
    let tail_len = len.min(257) as usize;
    let tail_off = len - tail_len as u64;
    if let Some(s) = reader.as_slice() {
        stury::formats::detect::has_orc_postscript_tail(&s[tail_off as usize..])
    } else {
        let mut tail = vec![0u8; tail_len];
        reader.read_exact_at(tail_off, &mut tail).is_ok()
            && stury::formats::detect::has_orc_postscript_tail(&tail)
    }
}

fn sniff_read_at(reader: &dyn ReadAt, len: u64, limit: usize) -> SniffResult {
    let mut r = if let Some(s) = reader.as_slice() {
        let n = s.len().min(limit);
        let head = &s[..n];
        let mut sn = sniff_bytes_with_eof(head, (n as u64) >= len);
        if sn.format.is_none() && (n as u64) < len && probe_orc_tail(reader, len, head) {
            sn.format = Some(FormatId::Orc);
            sn.confidence = stury::formats::detect::SniffConfidence::Definite;
            sn.compression = CompressionKind::None;
            sn.score = 100;
        }
        sn
    } else {
        let head = peek_read_at(reader, limit).unwrap_or_default();
        let mut sn = sniff_bytes_with_eof(&head, (head.len() as u64) >= len);
        if sn.format.is_none() && (head.len() as u64) < len && probe_orc_tail(reader, len, &head) {
            sn.format = Some(FormatId::Orc);
            sn.confidence = stury::formats::detect::SniffConfidence::Definite;
            sn.compression = CompressionKind::None;
            sn.score = 100;
        }
        sn
    };
    let _ = &mut r;
    r
}

pub(crate) enum InputSource {
    Random {
        reader: Arc<dyn ReadAt>,
        name: String,
        len: u64,
        compression: CompressionKind,
        sniff: Option<SniffResult>,
    },
    Stream {
        reader: PeekByteRead,
        name: String,
        compression: CompressionKind,
        sniff: Option<SniffResult>,
    },
}

impl InputSource {
    pub(crate) fn from_bytes(bytes: Vec<u8>, name: &str) -> Self {
        let len = bytes.len() as u64;
        Self::Random {
            reader: Arc::new(OwnedReadAt::from_vec(bytes)),
            name: name.to_owned(),
            len,
            compression: CompressionKind::None,
            sniff: None,
        }
    }
    pub(crate) fn name(&self) -> &str {
        match self {
            Self::Random { name, .. } | Self::Stream { name, .. } => name,
        }
    }
    pub(crate) fn byte_len(&self) -> Option<u64> {
        match self {
            Self::Random { len, .. } => Some(*len),
            Self::Stream { .. } => None,
        }
    }
    pub(crate) fn compression(&self) -> CompressionKind {
        match self {
            Self::Random { compression, .. } | Self::Stream { compression, .. } => *compression,
        }
    }
    pub(crate) fn sniff_info(&self) -> Option<&SniffResult> {
        match self {
            Self::Random { sniff, .. } | Self::Stream { sniff, .. } => sniff.as_ref(),
        }
    }
    pub(crate) fn is_empty_input(&mut self) -> Result<bool, E> {
        match self {
            Self::Random { len, .. } => Ok(*len == 0),
            Self::Stream { reader, name, .. } => reader.is_empty().map_err(|e| E::rt_at(name, e)),
        }
    }
    pub(crate) fn detect_format(
        &mut self,
        explicit: Option<FormatId>,
        path: Option<&str>,
    ) -> FormatId {
        if let Some(f) = explicit.or_else(|| detect_format_from_path(path)) {
            return f;
        }
        let sn = match self {
            Self::Random {
                reader, len, sniff, ..
            } => {
                *sniff = Some(sniff_read_at(reader.as_ref(), *len, DEFAULT_PEEK_BYTES));
                sniff.as_ref()
            }
            Self::Stream { reader, sniff, .. } => {
                if let Some(s) = reader.sniff_result() {
                    *sniff = Some(s);
                }
                sniff.as_ref()
            }
        };
        sn.and_then(|s| s.format).unwrap_or(FormatId::Json)
    }
    pub(crate) fn read_all_bounded(self, max_memory: Option<usize>) -> Result<Vec<u8>, E> {
        let cap = match (max_memory, self.compression()) {
            (Some(m), _) => m,
            (None, CompressionKind::None) => usize::MAX,
            (None, _) => DEFAULT_MAX_DECOMPRESSED_BYTES,
        };
        match self {
            Self::Random {
                reader, len, name, ..
            } => {
                let n = usize::try_from(len)
                    .map_err(|_| E::rt_at(&name, "file exceeds addressable memory"))?;
                if n > cap {
                    return Err(E::runtime(format!(
                        "stury: {name}: input size ({n} bytes) exceeds --max-memory ({cap})"
                    )));
                }
                let mut buf = vec![0u8; n];
                if n > 0 {
                    reader
                        .read_exact_at(0, &mut buf)
                        .map_err(|e| io_use(&name, e))?;
                }
                Ok(buf)
            }
            Self::Stream {
                mut reader, name, ..
            } => read_stream_bounded(&mut reader, &name, cap),
        }
    }
}

pub(crate) fn refuse_compressed_in_place(src: &InputSource, o: &CliOptions) -> Result<(), E> {
    let sniff_comp = match src {
        InputSource::Random { sniff, .. } | InputSource::Stream { sniff, .. } => sniff
            .as_ref()
            .map_or(CompressionKind::None, |s| s.compression),
    };
    if (o.writes_in_place() || o.merge_git)
        && (src.compression() != CompressionKind::None || sniff_comp != CompressionKind::None)
    {
        let flag = if o.merge_git {
            "--git"
        } else if o.in_place {
            "--in-place"
        } else {
            "--atomic"
        };
        return Err(E::usage(format!(
            "stury: {}: {flag} is not supported on compressed files (use -o FILE)",
            src.name()
        )));
    }
    Ok(())
}

pub(crate) fn read_stream_bounded(
    r: &mut dyn ByteRead,
    name: &str,
    max_mem: usize,
) -> Result<Vec<u8>, E> {
    let (mut out, mut chunk) = (Vec::new(), [0u8; 64 * 1024]);
    loop {
        let n = r.read(&mut chunk).map_err(|e| map_stream_err(name, e))?;
        if n == 0 {
            return Ok(out);
        }
        if out.len().saturating_add(n) > max_mem {
            return Err(E::runtime(format!(
                "stury: {name}: input exceeds --max-memory ({max_mem} bytes)"
            )));
        }
        out.extend_from_slice(&chunk[..n]);
    }
}

pub(crate) fn open_input_bounded(
    path: Option<&str>,
    max_memory: Option<usize>,
    explicit_fmt: Option<FormatId>,
) -> Result<InputSource, E> {
    open_input_with_opts(
        path,
        max_memory,
        explicit_fmt,
        true,
        None,
        false,
        true,
        true,
    )
}

pub(crate) fn open_input_cli(path: Option<&str>, o: &CliOptions) -> Result<InputSource, E> {
    let emit_warnings =
        !(o.mcp || o.serve_stdio || o.serve_socket.is_some() || o.serve_http.is_some());
    open_input_with_opts(
        path,
        o.max_memory,
        o.from,
        true,
        o.encoding,
        o.encoding_lossy,
        true,
        emit_warnings,
    )
}

pub(crate) fn open_input_raw(
    path: Option<&str>,
    max_memory: Option<usize>,
    explicit_fmt: Option<FormatId>,
) -> Result<InputSource, E> {
    open_input_with_opts(
        path,
        max_memory,
        explicit_fmt,
        false,
        None,
        false,
        false,
        false,
    )
}

#[allow(clippy::too_many_arguments)]
fn open_input_with_opts(
    path: Option<&str>,
    max_memory: Option<usize>,
    explicit_fmt: Option<FormatId>,
    transcode_text: bool,
    explicit_enc: Option<StreamEncoding>,
    lossy: bool,
    allow_decomp: bool,
    emit_warnings: bool,
) -> Result<InputSource, E> {
    let force_tx = explicit_enc.is_some_and(|e| e != StreamEncoding::Auto) || lossy;
    let (std_r, name, p_opt): (Box<dyn Read + Send>, String, Option<&str>) =
        match path.filter(|&p| p != "-") {
            None => (Box::new(io::stdin()), "<stdin>".into(), None),
            Some(p) => {
                let file = File::open(p).map_err(|e| io_use(p, e))?;
                let meta = file.metadata().map_err(|e| io_use(p, e))?;
                if !meta.is_file() {
                    (Box::new(file), p.into(), Some(p))
                } else {
                    let len = meta.len();
                    let ra: Arc<dyn ReadAt> =
                        Arc::new(FileReadAt::from_file(file).map_err(|e| io_use(p, e))?);
                    let mut hb = [0u8; 256];
                    let head = if let Some(s) = ra.as_slice() {
                        &s[..s.len().min(256)]
                    } else {
                        let n = (len as usize).min(256);
                        if n > 0 {
                            ra.read_exact_at(0, &mut hb[..n])
                                .map_err(|e| io_use(p, e))?;
                        }
                        &hb[..n]
                    };
                    let sn = sniff_bytes_with_eof(head, (head.len() as u64) >= len);
                    let full_sn = if sn.is_zip && (head.len() as u64) < len {
                        sniff_read_at(ra.as_ref(), len, DEFAULT_PEEK_BYTES)
                    } else if sn.format.is_none()
                        && (head.len() as u64) < len
                        && probe_orc_tail(ra.as_ref(), len, head)
                    {
                        SniffResult {
                            format: Some(FormatId::Orc),
                            confidence: stury::formats::detect::SniffConfidence::Definite,
                            compression: CompressionKind::None,
                            encoding: stury::formats::detect::TextEncoding::Binary,
                            is_zip: false,
                            ambiguous: false,
                            score: 100,
                            alternatives: Vec::new(),
                        }
                    } else {
                        sn
                    };
                    check_unsupported_container(head, &full_sn, p, Some(p), explicit_fmt, true)?;
                    if emit_warnings
                        && (full_sn.format == Some(FormatId::Sqlite)
                            || explicit_fmt == Some(FormatId::Sqlite))
                    {
                        let wal_path = PathBuf::from(format!("{p}-wal"));
                        if wal_path
                            .metadata()
                            .is_ok_and(|m| m.is_file() && m.len() > 0)
                        {
                            let _ = writeln!(
                                io::stderr().lock(),
                                "{}",
                                stury::formats::sqlite::wal_companion_warning(p)
                            );
                        }
                    }
                    let bin = explicit_fmt
                        .or_else(|| detect_format_from_path(Some(p)))
                        .is_some_and(is_binary_format);
                    let det_c = detect_compression(head);
                    let comp = allow_decomp && det_c != Compression::None;
                    if comp
                        && !force_tx
                        && !(transcode_text && !bin && map_tx_enc(full_sn.encoding).is_some())
                        && let Some(raw_slice) = ra.as_slice()
                        && raw_slice.len() <= 256 * 1024
                    {
                        let mut out = Vec::new();
                        let cap = max_memory.unwrap_or(DEFAULT_MAX_DECOMPRESSED_BYTES);
                        let used = decompress_auto(raw_slice, &mut out, cap)
                            .map_err(|e| E::rt_at(p, e))?;
                        let inner_sn =
                            sniff_bytes_with_eof(&out[..out.len().min(DEFAULT_PEEK_BYTES)], true);
                        if !transcode_text || bin || map_tx_enc(inner_sn.encoding).is_none() {
                            let out_len = out.len() as u64;
                            return Ok(InputSource::Random {
                                reader: Arc::new(OwnedReadAt::from_vec(out)),
                                name: p.into(),
                                len: out_len,
                                compression: comp_to_kind(used),
                                sniff: Some(inner_sn),
                            });
                        }
                    }
                    if !comp
                        && !(transcode_text
                            && !bin
                            && (force_tx || map_tx_enc(full_sn.encoding).is_some()))
                    {
                        return Ok(InputSource::Random {
                            reader: ra,
                            name: p.into(),
                            len,
                            compression: CompressionKind::None,
                            sniff: Some(full_sn),
                        });
                    }
                    (
                        Box::new(ByteReadToStd(ReadAtByteRead::new(ra))),
                        p.into(),
                        Some(p),
                    )
                }
            }
        };
    let (reader, compression, sniff) = wrap_stream_pipeline(
        std_r,
        &name,
        p_opt,
        explicit_fmt,
        max_memory,
        (transcode_text, explicit_enc, lossy),
        allow_decomp,
    )?;
    Ok(InputSource::Stream {
        reader,
        name,
        compression,
        sniff: Some(sniff),
    })
}

pub(crate) fn detect_format_from_path(path: Option<&str>) -> Option<FormatId> {
    let s = path.filter(|&p| p != "-")?;
    let raw = s.rsplit(['/', '\\']).next().unwrap_or(s);
    let fname = raw
        .rsplit_once('.')
        .filter(|(stem, ext)| {
            !stem.is_empty()
                && matches!(
                    ext.to_ascii_lowercase().as_str(),
                    "gz" | "gzip" | "zst" | "zstd" | "lz4" | "bz2" | "bzip2" | "xz" | "lzma2"
                )
        })
        .map_or(raw, |(stem, _)| stem);
    if fname == ".env" || fname.starts_with(".env.") {
        return Some(FormatId::Dotenv);
    }
    let (stem, ext) = fname.rsplit_once('.')?;
    (!stem.is_empty())
        .then(|| FormatId::from_extension(ext))
        .flatten()
}

pub(crate) fn peek_read_at(reader: &dyn ReadAt, max_bytes: usize) -> Result<Vec<u8>, IoError> {
    let n = reader.len().min(max_bytes as u64) as usize;
    let mut buf = vec![0u8; n];
    if n > 0 {
        reader.read_exact_at(0, &mut buf)?;
    }
    Ok(buf)
}

pub(crate) fn read_file_bounded(path: &str, max_memory: Option<usize>) -> Result<Vec<u8>, E> {
    let cap = max_memory.unwrap_or(usize::MAX);
    let f = File::open(path).map_err(|e| io_use(path, e))?;
    if let Ok(m) = f.metadata()
        && m.is_file()
        && !usize::try_from(m.len()).is_ok_and(|n| n <= cap)
    {
        return Err(E::runtime(format!(
            "stury: {path}: exceeds --max-memory ({cap} bytes)"
        )));
    }
    read_stream_bounded(&mut StdRead::new(f), path, cap)
}

pub(crate) fn read_text_file(path: &str, max_memory: Option<usize>) -> Result<String, E> {
    let bytes = if path == "-" {
        read_stream_bounded(
            &mut StdRead::new(io::stdin()),
            "<stdin>",
            max_memory.unwrap_or(usize::MAX),
        )?
    } else {
        read_file_bounded(path, max_memory)?
    };
    String::from_utf8(bytes).map_err(|_| io_use(path, "file is not valid UTF-8"))
}

pub(crate) fn strip_win_verbatim(s: String) -> String {
    if let Some(unc) = s.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{unc}")
    } else if let Some(rest) = s.strip_prefix(r"\\?\") {
        rest.to_owned()
    } else {
        s
    }
}

pub(crate) fn strip_win_verbatim_path(p: &Path) -> PathBuf {
    let s = p.to_string_lossy();
    if s.starts_with(r"\\?\") {
        PathBuf::from(strip_win_verbatim(s.into_owned()))
    } else {
        p.to_path_buf()
    }
}

pub(crate) fn canonicalize_no_verbatim(p: &Path) -> io::Result<PathBuf> {
    fs::canonicalize(p).map(|c| strip_win_verbatim_path(&c))
}

pub(crate) fn canonicalize_no_verbatim_or_self(p: &Path) -> PathBuf {
    canonicalize_no_verbatim(p).unwrap_or_else(|_| strip_win_verbatim_path(p))
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Percent-decodes `raw` into bytes. When `strict`, rejects malformed `%` escapes;
/// when `reject_nul`, rejects literal or decoded NUL (`0x00`) bytes.
pub(crate) fn percent_decode_bytes(
    raw: &str,
    strict: bool,
    reject_nul: bool,
) -> Result<Vec<u8>, &'static str> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if reject_nul && bytes[i] == 0 {
            return Err("file URI contains NUL byte");
        }
        if bytes[i] == b'%' {
            if i + 2 < bytes.len()
                && let (Some(hi), Some(lo)) = (hex_nibble(bytes[i + 1]), hex_nibble(bytes[i + 2]))
            {
                let b = (hi << 4) | lo;
                if reject_nul && b == 0 {
                    return Err("file URI contains NUL byte (%00)");
                }
                out.push(b);
                i += 3;
                continue;
            }
            if strict {
                return Err("invalid percent-encoding in file URI");
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    Ok(out)
}

pub(crate) fn percent_decode_utf8(raw: &str, strict: bool) -> Result<String, &'static str> {
    String::from_utf8(percent_decode_bytes(raw, strict, true)?)
        .map_err(|_| "file URI is not valid UTF-8")
}

pub(crate) fn percent_decode_lossy(raw: &str) -> String {
    if !raw.contains('%') {
        return raw.to_owned();
    }
    String::from_utf8_lossy(&percent_decode_bytes(raw, false, false).unwrap_or_default())
        .into_owned()
}

pub(crate) fn json_quote(s: &str) -> String {
    let mut buf = Vec::with_capacity(s.len() + 2);
    stury::model::write::write_json_escaped_str(s.as_bytes(), false, &mut buf);
    String::from_utf8(buf).unwrap_or_else(|_| String::from("\"\""))
}

pub(crate) fn lexical_clean(path: &Path) -> PathBuf {
    use std::path::Component;
    let mut stack = Vec::new();
    for c in path.components() {
        match c {
            Component::CurDir => {}
            Component::ParentDir => match stack.last() {
                Some(Component::Normal(_)) => {
                    stack.pop();
                }
                Some(Component::RootDir | Component::Prefix(_)) => {}
                _ => stack.push(c),
            },
            other => stack.push(other),
        }
    }
    stack.iter().collect()
}

pub(crate) fn resolve_library_paths(raw_paths: &[String]) -> Vec<String> {
    let origin = env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf));
    raw_paths
        .iter()
        .map(|raw| {
            let exp = match (&origin, raw.strip_prefix("$ORIGIN")) {
                (Some(orig), Some(rest)) => {
                    let tail = rest.trim_start_matches(['/', '\\']);
                    (if tail.is_empty() {
                        orig.clone()
                    } else {
                        orig.join(tail)
                    })
                    .to_string_lossy()
                    .into_owned()
                }
                _ => raw.clone(),
            };
            fs::canonicalize(&exp)
                .map(|p| strip_win_verbatim(p.to_string_lossy().into_owned()))
                .unwrap_or(exp)
        })
        .collect()
}

pub(crate) struct FsModuleLoader;
impl ModuleLoader for FsModuleLoader {
    fn load(&self, path: &str) -> Option<String> {
        fs::read_to_string(path).ok()
    }
}

#[cfg(target_family = "wasm")]
const fn current_pid() -> u32 {
    0
}
#[cfg(not(target_family = "wasm"))]
fn current_pid() -> u32 {
    std::process::id()
}

/// Reusable atomic temp-file + rename writer shared by `--in-place` and lazy `-o/--output`.
pub(crate) struct AtomicFileWriter {
    target: PathBuf,
    tmp_path: PathBuf,
    file: Option<File>,
    perms: Option<fs::Permissions>,
    committed: bool,
}

impl AtomicFileWriter {
    pub(crate) fn create(path: &str, refuse_symlink: bool, allow_create: bool) -> Result<Self, E> {
        Self::create_with_label(path, refuse_symlink, allow_create, "--in-place")
    }

    pub(crate) fn create_with_label(
        path: &str,
        refuse_symlink: bool,
        allow_create: bool,
        label: &str,
    ) -> Result<Self, E> {
        let orig = PathBuf::from(path);
        let (target, perms) = match fs::symlink_metadata(&orig) {
            Ok(meta) if meta.file_type().is_symlink() => {
                if refuse_symlink {
                    return Err(E::runtime(format!(
                        "stury: {label} refuses to overwrite symlink '{path}'"
                    )));
                }
                let res = fs::canonicalize(&orig).unwrap_or(orig);
                let perms = fs::metadata(&res).ok().map(|m| m.permissions());
                (res, perms)
            }
            Ok(meta) => (orig, Some(meta.permissions())),
            Err(e) if allow_create && e.kind() == io::ErrorKind::NotFound => (orig, None),
            Err(e) => return Err(io_use(path, e)),
        };
        let parent = target
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let fname = target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("stury");
        static TMP_SEQ: AtomicU64 = AtomicU64::new(0);
        let pid = current_pid();
        for _ in 0..64 {
            let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
            let tmp_path = parent.join(format!(".{fname}.stury.tmp.{pid}.{seq}"));
            match OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&tmp_path)
            {
                Ok(f) => {
                    return Ok(Self {
                        target,
                        tmp_path,
                        file: Some(f),
                        perms,
                        committed: false,
                    });
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(E::rt_at(path, e)),
            }
        }
        Err(E::rt_at(path, "failed to allocate temp file"))
    }

    /// Flushes buffered bytes and calls `fsync` (`sync_all`) on the temp file before rename.
    pub(crate) fn sync_all(&mut self) -> io::Result<()> {
        if let Some(ref mut f) = self.file {
            f.flush()?;
            f.sync_all()?;
        }
        Ok(())
    }

    pub(crate) fn commit(&mut self) -> io::Result<()> {
        if self.committed {
            return Ok(());
        }
        if let Some(mut f) = self.file.take() {
            f.flush()?;
        }
        if let Some(ref p) = self.perms {
            let _ = fs::set_permissions(&self.tmp_path, p.clone());
        }
        fs::rename(&self.tmp_path, &self.target)?;
        self.committed = true;
        Ok(())
    }
}

impl Write for AtomicFileWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.file
            .as_mut()
            .ok_or_else(|| io::Error::other("atomic writer already committed"))?
            .write(buf)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.file.as_mut().map_or(Ok(()), Write::flush)
    }
}

impl Drop for AtomicFileWriter {
    fn drop(&mut self) {
        if !self.committed {
            drop(self.file.take());
            let _ = fs::remove_file(&self.tmp_path);
        }
    }
}

pub(crate) fn write_in_place_atomic(path: &str, bytes: &[u8]) -> Result<(), E> {
    if path == "-" {
        return Err(E::usage(
            "stury: --in-place cannot be used with stdin ('-')",
        ));
    }
    let mut w = AtomicFileWriter::create(path, true, false)?;
    w.write_all(bytes).map_err(|e| E::rt_at(path, e))?;
    w.commit().map_err(|e| E::rt_at(path, e))
}

pub(crate) fn output_needs_atomic(out_path: &str) -> bool {
    fs::metadata(Path::new(out_path)).is_ok_and(|m| m.is_file())
}

#[cfg(unix)]
#[allow(unsafe_code)]
pub(crate) fn raise_sigpipe_and_exit() -> ! {
    const SIGPIPE: i32 = 13;
    type SigHandler = Option<unsafe extern "C" fn(i32)>;
    unsafe extern "C" {
        fn signal(sig: i32, handler: SigHandler) -> SigHandler;
        fn raise(sig: i32) -> i32;
    }
    // SAFETY: POSIX async-signal-safe libc calls linked into every Rust std Unix binary.
    unsafe {
        signal(SIGPIPE, None);
        raise(SIGPIPE);
    }
    std::process::exit(141);
}

#[cfg(not(unix))]
pub(crate) fn raise_sigpipe_and_exit() -> ! {
    std::process::exit(0);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_win_verbatim_and_compression_suffix() {
        assert_eq!(
            strip_win_verbatim(r"\\?\C:\Users\dev\mods".into()),
            r"C:\Users\dev\mods"
        );
        assert_eq!(
            strip_win_verbatim(r"\\?\UNC\srv\share\mods".into()),
            r"\\srv\share\mods"
        );
        assert_eq!(strip_win_verbatim("/tmp/mods".into()), "/tmp/mods");
        assert_eq!(
            detect_format_from_path(Some("a.json.gz")),
            Some(FormatId::Json)
        );
        assert_eq!(
            detect_format_from_path(Some("a.ndjson.zst")),
            Some(FormatId::Ndjson)
        );
        assert_eq!(
            detect_format_from_path(Some("a.csv.lz4")),
            Some(FormatId::Csv)
        );
        assert_eq!(detect_format_from_path(Some("archive.gz")), None);
    }
}
