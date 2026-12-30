//! Non-draining multi-format binary, compression, archive, and text format sniffer
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;

use crate::model::format::FormatId;
use CompressionKind as Ck;
use FormatId as F;
use SniffConfidence as Sc;
use TextEncoding as Te;

/// Default initial peek buffer size (`16 KiB`).
pub const DEFAULT_PEEK_BYTES: usize = 16 * 1024;
/// Maximum peek buffer ceiling (`64 KiB`).
#[cfg(feature = "std")]
const MAX_PEEK_BYTES: usize = 64 * 1024;

/// Classification confidence tier returned by [`sniff_bytes`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum SniffConfidence {
    /// No known format matched.
    Unknown = 0,
    /// Weak lexical or header heuristic.
    Low = 1,
    /// Structural heuristic matched with possible ambiguity.
    Medium = 2,
    /// Strong unambiguous structural match.
    High = 3,
    /// Exact magic-byte + structural header confirmation.
    Definite = 4,
}

/// Outer transport compression wrapper detected on a stream prefix.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum CompressionKind {
    /// No outer compression wrapper detected.
    #[default]
    None,
    /// RFC 1952 Gzip (`1F 8B 08`).
    Gzip,
    /// RFC 8878 Zstandard (`28 B5 2F FD`).
    Zstd,
    /// LZ4 Frame (`04 22 4D 18`) or Legacy (`02 21 4C 18`).
    Lz4,
    /// Bzip2 (`42 5A 68 [31..39]`, `BZh1`–`BZh9`).
    Bzip2,
    /// XZ (`FD 37 7A 58 5A 00`).
    Xz,
    /// RFC 7932 Brotli bitstream (magic-less, gated last).
    Brotli,
}

/// Detected character encoding or binary payload classification.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum TextEncoding {
    /// Clean UTF-8 without BOM.
    #[default]
    Utf8,
    /// UTF-8 preceded by `EF BB BF` BOM.
    Utf8Bom,
    /// UTF-16 Little Endian.
    Utf16Le,
    /// UTF-16 Big Endian.
    Utf16Be,
    /// UTF-32 Little Endian.
    Utf32Le,
    /// UTF-32 Big Endian.
    Utf32Be,
    /// Non-text binary stream.
    Binary,
}

/// Format detection outcome produced by [`sniff_bytes`] or `PeekReader`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SniffResult {
    /// Primary detected structured format, or `None` if unknown / generic archive.
    pub format: Option<FormatId>,
    /// Confidence tier of the primary classification.
    pub confidence: SniffConfidence,
    /// Outer compression wrapper detected before inner format sniffing.
    pub compression: CompressionKind,
    /// Detected text encoding or binary classification.
    pub encoding: TextEncoding,
    /// `true` for generic ZIP containers (`PK\x03\x04`/`PK\x05\x06`) that are not XLSX/ODS.
    pub is_zip: bool,
    /// `true` when runner-up candidates score within ambiguity threshold (`<= 10` points).
    pub ambiguous: bool,
    /// Numeric confidence score (`0..=100`).
    pub score: u8,
    /// Runner-up candidate formats `(format, score)`.
    pub alternatives: Vec<(FormatId, u8)>,
}

fn res(format: Option<F>, confidence: Sc, compression: Ck, encoding: Te, score: u8) -> SniffResult {
    SniffResult {
        format,
        confidence,
        compression,
        encoding,
        is_zip: false,
        ambiguous: false,
        score,
        alternatives: Vec::new(),
    }
}
fn hit(f: F, c: Sc, e: Te, s: u8) -> SniffResult {
    res(Some(f), c, Ck::None, e, s)
}

/// Non-draining `std::io::Read` wrapper peeking up to `N` KiB without draining stdin/pipes and
/// replaying exact bytes verbatim before forwarding to `inner`.
#[cfg(feature = "std")]
pub struct PeekReader<R> {
    inner: R,
    buf: Vec<u8>,
    cur: usize,
    eof: bool,
    max: usize,
}

#[cfg(feature = "std")]
impl<R: std::io::Read> PeekReader<R> {
    /// Wraps `inner` with the default 16 KiB peek ceiling.
    #[must_use]
    pub fn new(inner: R) -> Self {
        Self::with_limit(inner, DEFAULT_PEEK_BYTES)
    }
    /// Wraps `inner` with a custom peek ceiling clamped to `64..=MAX_PEEK_BYTES`.
    #[must_use]
    pub fn with_limit(inner: R, max_peek: usize) -> Self {
        let max = max_peek.clamp(64, MAX_PEEK_BYTES);
        Self {
            inner,
            buf: Vec::new(),
            cur: 0,
            eof: false,
            max,
        }
    }
    /// Peeks up to `target` bytes without advancing the read cursor.
    pub fn peek(&mut self, target: usize) -> std::io::Result<&[u8]> {
        let want = target.min(self.max);
        if self.cur > 0 && self.buf.len() - self.cur < want {
            self.buf.drain(..self.cur);
            self.cur = 0;
        }
        let mut tmp = [0u8; 4096];
        while self.buf.len() - self.cur < want && !self.eof {
            let need = (want - (self.buf.len() - self.cur)).min(tmp.len());
            match self.inner.read(&mut tmp[..need]) {
                Ok(0) => self.eof = true,
                Ok(n) => self.buf.extend_from_slice(&tmp[..n]),
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
        Ok(&self.buf[self.cur..])
    }
    /// Peeks without draining `inner` and classifies the stream format.
    pub fn sniff(&mut self) -> std::io::Result<SniffResult> {
        self.peek(self.max)?;
        Ok(sniff_bytes_with_eof(&self.buf[self.cur..], self.eof))
    }
    /// Consumes this wrapper and returns the inner reader.
    #[must_use]
    pub fn into_inner(self) -> R {
        self.inner
    }
}

#[cfg(feature = "std")]
impl<R: std::io::Read> std::io::Read for PeekReader<R> {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        let n = (self.buf.len() - self.cur).min(out.len());
        if n == 0 {
            return if self.eof {
                Ok(0)
            } else {
                self.inner.read(out)
            };
        }
        out[..n].copy_from_slice(&self.buf[self.cur..self.cur + n]);
        self.cur += n;
        if self.cur == self.buf.len() {
            self.buf.clear();
            self.cur = 0;
        }
        Ok(n)
    }
}

/// Classifies a complete input byte slice (`eof = true`).
#[must_use]
pub fn sniff_bytes(bytes: &[u8]) -> SniffResult {
    sniff_bytes_with_eof(bytes, true)
}

/// Classifies a prefix byte slice with explicit `eof` flag (`false` for partial streaming peeks).
#[must_use]
pub fn sniff_bytes_with_eof(buf: &[u8], eof: bool) -> SniffResult {
    if buf.is_empty() {
        return res(None, Sc::Unknown, Ck::None, Te::Utf8, 0);
    }
    if let Some(f) = sniff_magic(buf, eof) {
        return hit(f, Sc::Definite, Te::Binary, 100);
    }
    let head_eof = eof && buf.len() <= DEFAULT_PEEK_BYTES;
    let buf = &buf[..buf.len().min(DEFAULT_PEEK_BYTES)];
    if let Some(r) = sniff_comp(buf) {
        return r;
    }
    if buf.len() >= 4 && matches!(&buf[..4], b"PK\x03\x04" | b"PK\x05\x06" | b"PK\x07\x08") {
        return sniff_zip(buf);
    }
    if let Some((enc, utf8)) = detect_utf(buf, head_eof) {
        let mut r = classify_text(&utf8, head_eof);
        r.encoding = enc;
        return r;
    }
    let bom = buf.strip_prefix(&[0xEF, 0xBB, 0xBF]);
    let (tb, enc) = bom.map_or((buf, Te::Utf8), |s| (s, Te::Utf8Bom));
    let clean = match core::str::from_utf8(tb) {
        Ok(s) => Some(s),
        Err(e) if !head_eof && e.error_len().is_none() => {
            core::str::from_utf8(&tb[..e.valid_up_to()]).ok()
        }
        Err(_) => None,
    };
    if let Some(s) = clean
        && s.bytes()
            .all(|c| c >= 0x20 || b"\t\n\r\x0C\x1E".contains(&c))
    {
        let mut r = classify_text(s, head_eof);
        r.encoding = enc;
        return r;
    }
    sniff_binary(buf, head_eof).unwrap_or_else(|| {
        let br = !buf.starts_with(b"ORC") && looks_like_brotli(buf);
        let (cf, ck, sc) = if br {
            (Sc::Low, Ck::Brotli, 35)
        } else {
            (Sc::Unknown, Ck::None, 0)
        };
        res(None, cf, ck, Te::Binary, sc)
    })
}

fn u16le(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}
fn u32le(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
}
fn ube(b: &[u8]) -> u64 {
    b.iter().fold(0u64, |a, &x| (a << 8) | u64::from(x))
}
fn tier(s: u8) -> Sc {
    if s >= 85 { Sc::High } else { Sc::Medium }
}

fn sniff_magic(b: &[u8], eof: bool) -> Option<F> {
    if b.starts_with(b"SQLite format 3\0") {
        return Some(F::Sqlite);
    }
    if b.len() >= 6 && &b[..4] == b"STYF" && b[4..6] == [1, 0] {
        return Some(F::Sty);
    }
    if b.starts_with(b"ARROW1\0\0") {
        return Some(F::ArrowIpc);
    }
    if b.starts_with(b"Obj\x01") {
        return Some(F::Avro);
    }
    if b.len() >= 8 && b[..4] == [0xFF; 4] {
        let ml = u32le(b, 4) as i32;
        let msg = (24..=64 << 20).contains(&ml)
            && b.len() >= 16
            && (u32le(b, 8) & 3) == 0
            && u32le(b, 8) >= 4;
        if (ml == 0 && eof && b.len() == 8) || msg {
            return Some(F::ArrowIpc);
        }
    }
    let par = b.len() >= 4 && matches!(&b[..4], b"PAR1" | b"PARE");
    if par && !matches!(b.get(4), Some(b',' | b'\t' | b'\r' | b'\n')) {
        return Some(F::Parquet);
    }
    if eof && looks_like_orc_tail(b) {
        return Some(F::Orc);
    }
    (b.len() >= 4 && b[..3] == [0xD9, 0xD9, 0xF7] && ((b[3] & 31) <= 27 || (b[3] & 31) == 31))
        .then_some(F::Cbor)
}

fn sniff_comp(b: &[u8]) -> Option<SniffResult> {
    let (ck, sc) = if b.len() >= 10 && b[..3] == [0x1F, 0x8B, 8] && (b[3] & 0xE0) == 0 {
        (Ck::Gzip, 100u8)
    } else if b.len() >= 5 && b[..4] == [0x28, 0xB5, 0x2F, 0xFD] && (b[4] & 8) == 0 {
        (Ck::Zstd, 100)
    } else if b.len() >= 7 && b[..4] == [4, 0x22, 0x4D, 0x18] && (b[4] >> 6) == 1 {
        (Ck::Lz4, 100)
    } else if b.len() >= 4 && b[..4] == [2, 0x21, 0x4C, 0x18] {
        (Ck::Lz4, 90)
    } else if b.len() >= 6 && b[..6] == [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00] {
        (Ck::Xz, 100)
    } else if b.len() >= 4
        && &b[..3] == b"BZh"
        && (b'1'..=b'9').contains(&b[3])
        && (b.len() < 10
            || &b[4..10] == b"\x31\x41\x59\x26\x53\x59"
            || &b[4..10] == b"\x17\x72\x45\x38\x50\x90")
    {
        (Ck::Bzip2, if b.len() >= 10 { 100 } else { 90 })
    } else {
        return None;
    };
    let cf = if sc == 100 { Sc::Definite } else { Sc::High };
    Some(res(None, cf, ck, Te::Binary, sc))
}

fn sniff_zip(b: &[u8]) -> SniffResult {
    let (mut zip, mut p) = (res(None, Sc::Definite, Ck::None, Te::Binary, 100), 0usize);
    zip.is_zip = true;
    while let Some(rel) = b
        .get(p..)
        .and_then(|s| s.windows(4).position(|w| w == b"PK\x03\x04"))
    {
        p += rel;
        if p + 30 > b.len() {
            break;
        }
        let (m, nl, xl) = (
            u16le(b, p + 8),
            u16le(b, p + 26) as usize,
            u16le(b, p + 28) as usize,
        );
        let (ne, ds) = (p + 30 + nl, p + 30 + nl + xl);
        if ne > b.len() {
            break;
        }
        let name = &b[p + 30..ne];
        let mut is_xlsx = name.starts_with(b"xl/");
        if !is_xlsx && name == b"[Content_Types].xml" && ds < b.len() {
            let has_ss = |d: &[u8]| d.windows(13).any(|w| w == b"spreadsheetml");
            if m == 0 {
                is_xlsx = has_ss(&b[ds..b.len().min(ds + 4096)]);
            }
            #[cfg(feature = "io-gzip")]
            if m == 8 {
                let csz = u32le(b, p + 18) as usize;
                let end = b
                    .len()
                    .min(ds.saturating_add(if csz > 0 { csz } else { 4096 }));
                let dec = crate::io::compress::decompress_deflate_raw_prefix(&b[ds..end], 8192);
                is_xlsx = has_ss(&dec);
            }
        }
        if is_xlsx {
            return hit(F::Xlsx, Sc::Definite, Te::Binary, 100);
        }
        let ods_mime = b"application/vnd.oasis.opendocument.spreadsheet";
        if name == b"mimetype" && m == 0 && b.get(ds..).is_some_and(|d| d.starts_with(ods_mime)) {
            return hit(F::Ods, Sc::Definite, Te::Binary, 100);
        }
        p += 4;
    }
    zip
}

fn detect_utf(b: &[u8], eof: bool) -> Option<(Te, String)> {
    const BOMS: &[(&[u8], Te, usize, bool)] = &[
        (&[0xFF, 0xFE, 0, 0], Te::Utf32Le, 4, true),
        (&[0, 0, 0xFE, 0xFF], Te::Utf32Be, 4, false),
        (&[0xFF, 0xFE], Te::Utf16Le, 2, true),
        (&[0xFE, 0xFF], Te::Utf16Be, 2, false),
    ];
    let &(bom, enc, w, le) = BOMS.iter().find(|&&(bom, ..)| b.starts_with(bom))?;
    let sl = &b[bom.len()..];
    if sl.len() < w || (eof && (sl.len() & (w - 1)) != 0) {
        return None;
    }
    let (lim, mut o, mut i) = (sl.len().min(2048) & !(w - 1), String::new(), 0usize);
    let rd = |at| match (w, le) {
        (4, true) => u32le(sl, at),
        (2, true) => u32::from(u16le(sl, at)),
        _ => ube(&sl[at..at + w]) as u32,
    };
    while i < lim {
        let mut cp = rd(i);
        i += w;
        if w == 2 && (0xD800..=0xDFFF).contains(&cp) {
            if cp >= 0xDC00 || (i >= lim && eof && lim == sl.len()) {
                return None;
            }
            if i >= lim {
                break;
            }
            let lo = rd(i);
            i += 2;
            if !(0xDC00..=0xDFFF).contains(&lo) {
                return None;
            }
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
        }
        if cp < 0x20 && !matches!(cp, 9 | 10 | 12 | 13 | 0x1E) {
            return None;
        }
        o.push(char::from_u32(cp)?);
    }
    (!o.is_empty()).then_some((enc, o))
}

struct Bin<'a> {
    b: &'a [u8],
    p: usize,
    rem: usize,
    eof: bool,
}

impl<'a> Bin<'a> {
    fn scan(b: &'a [u8], eof: bool, f: fn(&mut Self, u8) -> Result<bool, bool>) -> Option<u8> {
        let mut s = Self {
            b,
            p: 0,
            rem: 64,
            eof,
        };
        let (mut roots, mut st, mut bare) = (0usize, false, false);
        while s.p < b.len() && s.rem > 0 {
            match f(&mut s, 16) {
                Ok(x) => (roots, st, bare) = (roots + 1, st | x, bare | !x),
                Err(true) => {
                    (roots, st) = (roots + 1, true);
                    break;
                }
                Err(false) => return None,
            }
        }
        (roots > 0 && !(roots > 1 && bare)).then_some(if st { 88 } else { 78 })
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], bool> {
        let end = self.p.checked_add(n).ok_or(false)?;
        if end > self.b.len() {
            return Err(!self.eof);
        }
        let s = &self.b[self.p..end];
        self.p = end;
        Ok(s)
    }

    fn be(&mut self, nb: usize, inl: u64) -> Result<u64, bool> {
        if nb == 0 {
            Ok(inl)
        } else {
            Ok(ube(self.take(nb)?))
        }
    }

    fn skip(&mut self, n: usize, utf8: bool) -> Result<bool, bool> {
        let start = self.p;
        match self.take(n) {
            Ok(s) if !utf8 || core::str::from_utf8(s).is_ok() => Ok(true),
            Err(true)
                if !utf8
                    || core::str::from_utf8(&self.b[start..])
                        .err()
                        .is_none_or(|e| e.error_len().is_none()) =>
            {
                Err(true)
            }
            _ => Err(false),
        }
    }

    fn kids(
        &mut self,
        count: u64,
        is_map: bool,
        dep: u8,
        f: fn(&mut Self, u8) -> Result<bool, bool>,
    ) -> Result<bool, bool> {
        let slots = if is_map {
            count.checked_mul(2).ok_or(false)?
        } else {
            count
        };
        if self.eof && slots > (self.b.len() - self.p) as u64 {
            return Err(false);
        }
        for _ in 0..slots {
            if self.rem == 0 || (!self.eof && self.p >= self.b.len()) {
                return Err(true);
            }
            f(self, dep - 1)?;
        }
        Ok(true)
    }

    fn lead(&mut self, dep: u8) -> Result<u8, bool> {
        if dep == 0 || self.rem == 0 {
            return Err(true);
        }
        self.rem -= 1;
        Ok(self.take(1)?[0])
    }

    fn cbor(&mut self, dep: u8) -> Result<bool, bool> {
        let ib = self.lead(dep)?;
        let (mt, ai) = (ib >> 5, ib & 31);
        if (28..=30).contains(&ai) || (ai == 31 && matches!(mt, 0 | 1 | 6 | 7)) {
            return Err(false);
        }
        let nb = if (24..=27).contains(&ai) {
            1 << (ai - 24)
        } else {
            0
        };
        let arg = self.be(nb, u64::from(ai))?;
        match mt {
            0 | 1 => Ok(false),
            6 => self.cbor(dep - 1).map(|_| true),
            2 | 3 if ai != 31 => self.skip(usize::try_from(arg).map_err(|_| false)?, mt == 3),
            2..=5 if ai == 31 => {
                let mut odd = false;
                while self.rem > 0 {
                    let cb = *self.b.get(self.p).ok_or(!self.eof)?;
                    if cb == 0xFF {
                        self.p += usize::from(!odd);
                        return if !odd { Ok(true) } else { Err(false) };
                    }
                    if mt <= 3 && ((cb >> 5) != mt || (cb & 31) >= 28) {
                        return Err(false);
                    }
                    self.cbor(dep - 1)?;
                    odd ^= mt == 5;
                }
                Ok(true)
            }
            4 | 5 => self.kids(arg, mt == 5, dep, Self::cbor),
            7 if !(ai == 24 && arg < 32) => Ok((25..=27).contains(&ai)),
            _ => Err(false),
        }
    }

    fn mp(&mut self, dep: u8) -> Result<bool, bool> {
        let ib = self.lead(dep)?;
        match ib {
            0xC1 => Err(false),
            0x00..=0x7F | 0xE0..=0xFF | 0xC0 | 0xC2 | 0xC3 => Ok(false),
            0xCA..=0xD3 => {
                self.take([4, 8, 1, 2, 4, 8, 1, 2, 4, 8][(ib - 0xCA) as usize])?;
                Ok(matches!(ib, 0xCA | 0xCB))
            }
            0xA0..=0xBF | 0xD9..=0xDB | 0xC4..=0xC6 => {
                let nb = match ib {
                    0xA0..=0xBF => 0,
                    0xD9 | 0xC4 => 1,
                    0xDA | 0xC5 => 2,
                    _ => 4,
                };
                let n = self.be(nb, u64::from(ib & 31))? as usize;
                self.skip(n, !matches!(ib, 0xC4..=0xC6))
            }
            0xC7..=0xC9 | 0xD4..=0xD8 => {
                let (nb, inl) = if ib >= 0xD4 {
                    (0, 1u64 << (ib - 0xD4))
                } else {
                    (1 << (ib - 0xC7), 0)
                };
                let (n, ty) = (self.be(nb, inl)? as usize, self.take(1)?[0] as i8);
                if ty == -1 && !matches!(n, 4 | 8 | 12) {
                    return Err(false);
                }
                let pay = self.take(n)?;
                let ns = match (ty, n) {
                    (-1, 8) => (ube(pay) >> 34) as u32,
                    (-1, 12) => ube(&pay[..4]) as u32,
                    _ => 0,
                };
                if ns > 999_999_999 {
                    Err(false)
                } else {
                    Ok(true)
                }
            }
            0x80..=0x9F | 0xDC..=0xDF => {
                let nb = match ib {
                    0x80..=0x9F => 0,
                    0xDC | 0xDE => 2,
                    _ => 4,
                };
                let c = self.be(nb, u64::from(ib & 15))?;
                self.kids(c, matches!(ib, 0x80..=0x8F | 0xDE | 0xDF), dep, Self::mp)
            }
        }
    }
}

fn sniff_binary(b: &[u8], eof: bool) -> Option<SniffResult> {
    match (Bin::scan(b, eof, Bin::cbor), Bin::scan(b, eof, Bin::mp)) {
        (Some(s), None) => Some(hit(F::Cbor, tier(s), Te::Binary, s)),
        (None, Some(s)) => Some(hit(F::MsgPack, tier(s), Te::Binary, s)),
        (Some(sc), Some(sm)) => {
            let amb = sc == sm;
            let (w, a) = [(F::Cbor, F::MsgPack), (F::MsgPack, F::Cbor)][usize::from(sm > sc)];
            let (cf, s1, s2) = [(Sc::High, 82, 45), (Sc::Medium, 65, 62)][usize::from(amb)];
            let mut r = hit(w, cf, Te::Binary, s1);
            (r.ambiguous, r.alternatives) = (amb, alloc::vec![(a, s2)]);
            Some(r)
        }
        _ => None,
    }
}

fn looks_like_brotli(b: &[u8]) -> bool {
    if b.len() < 4 {
        return false;
    }
    let w = u32le(b, 0);
    let (a, m) = (w & 1, (w >> 1) & 7);
    if a != 0 && m == 0 && ((w >> 4) & 7) == 1 {
        return false;
    }
    let p = if a == 0 {
        1
    } else if m > 0 {
        4
    } else {
        7
    };
    let q = p + 1 + u32::from(((w >> p) & 1) != 0);
    !(((w >> q) & 3) == 3 && ((w >> (q + 2)) & 1) != 0)
}

fn classify_text(text: &str, eof: bool) -> SniffResult {
    let t = text.trim_start_matches([' ', '\t', '\r', '\n']);
    let tb = t.as_bytes();
    if tb.is_empty() {
        return res(None, Sc::Unknown, Ck::None, Te::Utf8, 0);
    }
    if tb[0] == 0x1E
        && tb[1..]
            .iter()
            .find(|c| !c.is_ascii_whitespace())
            .is_some_and(|c| b"{[\"-0123456789tfn".contains(c))
    {
        return hit(F::Rfc7464, Sc::Definite, Te::Utf8, 100);
    }
    let mut ls = t.lines().map(str::trim).filter(|s| !s.is_empty());
    if let (Some(a), Some(mut cur)) = (ls.next(), ls.next())
        && matches!(a.as_bytes()[0], b'{' | b'[')
        && scan_json(a, true) == Some(F::Json)
    {
        let mut ok = true;
        for _ in 0..8 {
            let next = ls.next();
            ok &= scan_json(cur, eof || next.is_some()) == Some(F::Json);
            match next {
                Some(n) if ok => cur = n,
                _ => break,
            }
        }
        if ok {
            return hit(F::Ndjson, Sc::High, Te::Utf8, 96);
        }
    }
    if let Some(fmt) = scan_json(t, eof) {
        let sc = match fmt {
            F::Json if matches!(tb[0], b'{' | b'[') => 95,
            F::Json => 78,
            F::Jsonc => 92,
            _ => 88,
        };
        return hit(fmt, tier(sc), Te::Utf8, sc);
    }
    if tb[0] == b'<' {
        let mut cap = t.len().min(512);
        while !t.is_char_boundary(cap) {
            cap -= 1;
        }
        let low = t[..cap].to_ascii_lowercase();
        let html = [
            "<html", "<head", "<body", "<meta ", "<br>", "<hr>", "<img ", "<input ", "<link ",
        ];
        if low.starts_with("<?xml") {
            return hit(F::Xml, Sc::Definite, Te::Utf8, 100);
        }
        if low.starts_with("<!doctype html") {
            return hit(F::Html, Sc::Definite, Te::Utf8, 100);
        }
        let is_full_html =
            low.starts_with("<html") || low.starts_with("<head") || low.starts_with("<body");
        if !is_full_html
            && !low.starts_with("<!doctype ")
            && let Some(md_sc) = looks_like_markdown(t)
        {
            return hit(F::Markdown, tier(md_sc), Te::Utf8, md_sc);
        }
        if html.iter().any(|p| low.contains(p)) {
            return hit(F::Html, Sc::High, Te::Utf8, 90);
        }
        let mut r = t;
        loop {
            let rt = r.trim_start();
            let next = rt
                .strip_prefix("<!--")
                .and_then(|s| s.split_once("-->"))
                .or_else(|| rt.strip_prefix("<?").and_then(|s| s.split_once("?>")));
            let Some((_, rest)) = next else {
                break;
            };
            r = rest;
        }
        let rb = r.trim_start().as_bytes();
        let xml_el = rb.len() >= 3
            && rb[0] == b'<'
            && (rb[1].is_ascii_alphabetic() || rb[1] == b'_')
            && r.contains('>');
        if low.starts_with("<!doctype ") || xml_el {
            return hit(F::Xml, Sc::High, Te::Utf8, 90);
        }
    }
    if looks_like_clf_stream(t) {
        return hit(F::Logfmt, Sc::High, Te::Utf8, 94);
    }
    score_lines(t, eof)
}

fn is_json_num(tok: &str) -> Option<bool> {
    if matches!(
        tok,
        "Infinity" | "+Infinity" | "-Infinity" | "NaN" | "+NaN" | "-NaN"
    ) {
        return Some(true);
    }
    let plus = tok.strip_prefix('+');
    let (s, j5) = plus.map_or((tok.strip_prefix('-').unwrap_or(tok), false), |r| (r, true));
    if let Some(h) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        return (!h.is_empty() && h.bytes().all(|c| c.is_ascii_hexdigit())).then_some(true);
    }
    let (mant, exp) = s
        .find(['e', 'E'])
        .map_or((s, None), |i| (&s[..i], Some(&s[i + 1..])));
    if let Some(e) = exp.map(|e| e.strip_prefix(['+', '-']).unwrap_or(e))
        && (e.is_empty() || !e.bytes().all(|c| c.is_ascii_digit()))
    {
        return None;
    }
    let (ip, fp) = mant
        .split_once('.')
        .map_or((mant, None), |(a, b)| (a, Some(b)));
    let ok = ip.bytes().all(|c| c.is_ascii_digit())
        && !(ip.len() > 1 && ip.starts_with('0'))
        && fp.is_none_or(|f| f.bytes().all(|c| c.is_ascii_digit()))
        && !(ip.is_empty() && fp.is_none_or(str::is_empty));
    ok.then_some(j5 || ip.is_empty() || fp == Some(""))
}

fn scan_json(t: &str, eof: bool) -> Option<F> {
    let (b, mut i, mut comm, mut j5, mut st, mut comma) =
        (t.as_bytes(), 0, false, false, 0u8, false);
    let mut stack: Vec<u8> = Vec::new();
    let kind =
        |j5, c| [F::Json, F::Jsonc, F::Json5, F::Json5][usize::from(c) + 2 * usize::from(j5)];
    while i < b.len() {
        while i < b.len() && b[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= b.len() {
            break;
        }
        match b[i] {
            b'/' if b[i..].starts_with(b"//") => {
                comm = true;
                i += b[i..]
                    .iter()
                    .position(|&c| c == b'\n')
                    .unwrap_or(b.len() - i);
            }
            b'/' if b[i..].starts_with(b"/*") => {
                comm = true;
                let off = b[i + 2..].windows(2).position(|w| w == b"*/");
                i += 2 + off.map_or(b.len() - i - 2, |x| x + 2);
            }
            c @ (b'{' | b'[') if st == 0 => {
                if stack.len() >= 256 {
                    return None;
                }
                stack.push(c);
                (comma, st, i) = (false, u8::from(c == b'{'), i + 1);
            }
            c @ (b'}' | b']') if stack.pop() == Some(if c == b'}' { b'{' } else { b'[' }) => {
                let es = u8::from(c == b'}');
                if st != 3 && st != es {
                    return None;
                }
                j5 |= st == es && comma;
                (comma, st, i) = (false, 3, i + 1);
            }
            b',' if st == 3 && !stack.is_empty() => {
                (comma, st, i) = (true, u8::from(stack.last() == Some(&b'{')), i + 1);
            }
            b':' if st == 2 => (comma, st, i) = (false, 0, i + 1),
            q @ (b'"' | b'\'') if st <= 1 => {
                j5 |= q == b'\'';
                i += 1;
                while i < b.len() && b[i] != q {
                    if b[i] == b'\\' {
                        j5 |= b.get(i + 1).is_some_and(|c| matches!(c, b'\n' | b'\r'));
                        i += 2;
                    } else if b[i] < 0x20 {
                        return None;
                    } else {
                        i += 1;
                    }
                }
                if i >= b.len() {
                    return (!eof).then_some(kind(j5, comm));
                }
                (comma, st, i) = (false, 3 - u8::from(st == 1), i + 1);
            }
            _ => {
                let s = i;
                while i < b.len() && !b[i].is_ascii_whitespace() && !b",:{}[]/\"'".contains(&b[i]) {
                    i += 1;
                }
                let tok = &t[s..i];
                if tok.is_empty() || st >= 2 {
                    return None;
                }
                if st == 1 {
                    let tb = tok.as_bytes();
                    let head = tb[0].is_ascii_alphabetic() || matches!(tb[0], b'_' | b'$');
                    if !head
                        || !tb
                            .iter()
                            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'$'))
                    {
                        return None;
                    }
                    (j5, comma, st) = (true, false, 2);
                } else {
                    if !matches!(tok, "true" | "false" | "null") {
                        let Some(nj) = is_json_num(tok) else {
                            let pfx = !eof
                                && i == b.len()
                                && ["true", "false", "null"].iter().any(|k| k.starts_with(tok));
                            return pfx.then_some(kind(j5, comm));
                        };
                        j5 |= nj;
                    }
                    (comma, st) = (false, 3);
                }
            }
        }
    }
    (!eof || (stack.is_empty() && st == 3)).then_some(kind(j5, comm))
}

fn score_lines(t: &str, eof: bool) -> SniffResult {
    let lines: Vec<&str> = t
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .take(64)
        .collect();
    let f = lines.first().copied().unwrap_or("");
    let fnc = lines
        .iter()
        .copied()
        .find(|s| !s.starts_with('#') && !s.starts_with("//"))
        .unwrap_or("");
    let (mut ok, mut flg, mut c) = (15u8, 0u8, [0u32; 9]);
    for &l in &lines {
        if l.starts_with('#') {
            continue;
        }
        if l == "---" || l == "..." {
            ok = 0;
            continue;
        }
        let (m, b) = match l.as_bytes()[0] {
            b';' => (4, 1),
            b'!' => (8, 2),
            b'[' if l.ends_with(']') && !l.contains('=') => (5, 4),
            _ => (0, 0),
        };
        if b != 0 {
            (ok, flg, c[8]) = (ok & m, flg | b, c[8] + 1);
            continue;
        }
        let yv = l.split_once(':').is_some_and(|(k, v)| {
            !k.is_empty() && !k.contains('=') && (v.is_empty() || v.starts_with(' '))
        });
        c[7 + usize::from(!(l.starts_with("- ") || l == "-" || yv))] += 1;
        let body = l.strip_prefix("export ").map_or(l, |r| {
            (ok, flg) = (ok & 2, flg | 8);
            r.trim_start()
        });
        if let Some((k, v)) = body.split_once('=').filter(|(k, _)| !k.trim().is_empty()) {
            let kb = k.trim().as_bytes();
            c[4] += 1;
            let ek = (kb[0].is_ascii_alphabetic() || kb[0] == b'_')
                && kb.iter().all(|x| x.is_ascii_alphanumeric() || *x == b'_');
            if ek {
                c[2] += 1;
                c[3] += u32::from(kb.iter().all(|x| !x.is_ascii_lowercase()));
            } else {
                ok &= !2;
            }
            let vt = v.trim();
            let val = if vt.starts_with(['"', '\'']) {
                vt
            } else {
                vt.split('#').next().unwrap_or("").trim()
            };
            let ty = val.starts_with(['"', '\'', '[', '{'])
                || matches!(val, "true" | "false")
                || val.parse::<i64>().is_ok();
            if ty || val.parse::<f64>().is_ok() || (val.len() >= 10 && val.as_bytes()[4] == b'-') {
                (c[0], c[1]) = (c[0] + 1, c[1] + u32::from(ty));
            } else {
                ok &= !1;
            }
        } else {
            ok &= 8;
        }
        if let Some(pk) = l
            .find(['=', ':'])
            .map(|s| l[..s].trim())
            .filter(|k| !k.is_empty() && !k.contains(' '))
        {
            (c[5], c[6]) = (c[5] + 1, c[6] + u32::from(pk.contains('.')));
        } else {
            ok &= !8;
        }
    }
    let (sec, yh) = (
        (flg & 4) != 0,
        fnc.starts_with("%YAML") || fnc == "---" || fnc.starts_with("--- "),
    );
    let lua = ["return {", "return{", "--[[", "local ", "function "]
        .iter()
        .any(|p| f.starts_with(p))
        || (f.starts_with("--") && (t.contains("return {") || t.contains("local ")));
    let hcl = fnc.strip_suffix('{').is_some_and(|h| !h.contains(':'))
        && has_unquoted_eq(t)
        && t.contains('}');
    let textproto = !hcl && !lua && looks_like_textproto(&lines, eof);
    let st = 72 + 10 * u8::from(c[1] > 0) + 8 * u8::from(sec && c[1] > 0);
    let se = [70 + 16 * u8::from(c[3] == c[2]), 92][usize::from((flg & 8) != 0)];
    let si = 80 + 4 * u8::from(sec) + 8 * u8::from(sec && (flg & 1) != 0);
    let sp = 78 + 10 * u8::from((flg & 2) != 0);
    let sy = [66 + 16 * u8::from(c[8] == 0), 94][usize::from(yh)];
    let ini_ok = (ok & 4) != 0 && (sec || (flg & 1) != 0) && (c[4] > 0 || sec);
    let prop_ok = (ok & 8) != 0 && c[5] > 0 && ((flg & 2) != 0 || c[6] > 0);
    let y_ok = yh || (!t.lines().take(64).any(|r| r.starts_with('\t')) && c[7] > 0 && c[8] <= c[7]);
    let md_score = looks_like_markdown(t);
    let rules = [
        (lua, F::Lua, 90),
        (hcl, F::Hcl, 90),
        (textproto, F::Textproto, 91),
        ((ok & 1) != 0 && (c[0] > 0 || sec), F::Toml, st),
        ((ok & 2) != 0 && c[2] > 0, F::Dotenv, se),
        (ini_ok, F::Ini, si),
        (prop_ok, F::Properties, sp),
        (y_ok, F::Yaml, sy),
        (md_score.is_some(), F::Markdown, md_score.unwrap_or(0)),
    ];
    let mut cands: Vec<(F, u8)> = rules
        .into_iter()
        .filter(|r| r.0)
        .map(|(_, f, s)| (f, s))
        .collect();
    if let Some(ls) = score_logfmt(&lines, eof) {
        cands.push((F::Logfmt, ls));
    }
    let kv_all = !lines.is_empty() && c[4] as usize == lines.len();
    for (d, fmt) in [
        (b'\t', F::Tsv),
        (b',', F::Csv),
        (b';', F::Csv),
        (b'|', F::Csv),
    ] {
        if matches!(d, b';' | b'|') && (kv_all || (d == b';' && (flg & 1) != 0)) {
            continue;
        }
        let (mut first, mut same) = (0usize, 0usize);
        for &l in lines.iter().take(32) {
            let (mut n, mut q) = (1usize, false);
            for ch in l.bytes() {
                q ^= ch == b'"';
                n += usize::from(!q && ch == d);
            }
            if first == 0 {
                first = n;
            } else if n != first {
                same = 0;
                break;
            }
            same += 1;
        }
        let ok_dsv = (same >= 2 && first >= 2)
            || (eof && same == 1 && first >= 3 && !t.contains([':', '=']));
        if ok_dsv {
            cands.push((
                fmt,
                60 + 14 * u8::from(same >= 2) + 10 * u8::from(same >= 3),
            ));
            break;
        }
    }
    if cands.is_empty() {
        return res(None, Sc::Unknown, Ck::None, Te::Utf8, 0);
    }
    crate::model::sort_by_cold(&mut cands, &mut |a, b| b.1.cmp(&a.1));
    let (best, sc) = cands[0];
    let amb = cands
        .get(1)
        .is_some_and(|&(_, s2)| sc.saturating_sub(s2) <= 10);
    let cf = if sc < 60 {
        Sc::Low
    } else {
        tier(if amb { 84 } else { sc })
    };
    let mut r = hit(best, cf, Te::Utf8, sc);
    (r.ambiguous, r.alternatives) = (amb, cands[1..].to_vec());
    r
}

fn is_clf_line_detect(line: &[u8]) -> bool {
    is_clf_line_detect_opt(line).is_some()
}

fn is_clf_line_detect_opt(line: &[u8]) -> Option<()> {
    const MONTHS: [&[u8; 3]; 12] = [
        b"Jan", b"Feb", b"Mar", b"Apr", b"May", b"Jun", b"Jul", b"Aug", b"Sep", b"Oct", b"Nov",
        b"Dec",
    ];
    let is_hws = |c: u8| matches!(c, b' ' | b'\t');
    let skip = |mut p: usize| {
        while p < line.len() && is_hws(line[p]) {
            p += 1;
        }
        p
    };
    let skip_sep = |p: usize| line.get(p).is_some_and(|&c| is_hws(c)).then(|| skip(p + 1));
    let take_tok = |s: usize| {
        let mut e = s;
        while e < line.len() && !is_hws(line[e]) {
            e += 1;
        }
        (e > s).then_some((s, e))
    };
    let scan_q = |s: usize| -> Option<usize> {
        if line.get(s) != Some(&b'"') {
            return None;
        }
        let mut p = s + 1;
        while p < line.len() {
            p += crate::kern::write::find_json_escape_utf8(&line[p..], b'"');
            match *line.get(p)? {
                b'"' => return Some(p + 1),
                b'\\' => p = p.checked_add(2)?,
                _ => return None,
            }
        }
        None
    };

    let mut i = skip(0);
    for idx in 0..3 {
        let start = if idx == 0 { i } else { skip_sep(i)? };
        let (s, e) = take_tok(start)?;
        if matches!(line[s], b'[' | b'"' | b'{' | b'}' | b'#') {
            return None;
        }
        i = e;
    }
    let ts_open = skip_sep(i)?;
    if line.get(ts_open) != Some(&b'[') {
        return None;
    }
    let rel = memchr::memchr(b']', &line[ts_open + 1..])?;
    let ts = &line[ts_open + 1..ts_open + 1 + rel];
    if ts.len() != 26 {
        return None;
    }
    let dig = |r: core::ops::Range<usize>| ts[r].iter().all(u8::is_ascii_digit);
    if !(dig(0..2)
        && ts[2] == b'/'
        && MONTHS.iter().any(|m| &ts[3..6] == m.as_slice())
        && ts[6] == b'/'
        && dig(7..11)
        && ts[11] == b':'
        && dig(12..14)
        && ts[14] == b':'
        && dig(15..17)
        && ts[17] == b':'
        && dig(18..20)
        && ts[20] == b' '
        && matches!(ts[21], b'+' | b'-')
        && dig(22..26))
    {
        return None;
    }
    let req_end = scan_q(skip_sep(ts_open + 1 + rel + 1)?)?;
    let (st_s, st_e) = take_tok(skip_sep(req_end)?)?;
    let st = &line[st_s..st_e];
    if !(st == b"-" || (st.len() == 3 && st.iter().all(u8::is_ascii_digit))) {
        return None;
    }
    let (by_s, by_e) = take_tok(skip_sep(st_e)?)?;
    let by = &line[by_s..by_e];
    if !(by == b"-" || (!by.is_empty() && by.iter().all(u8::is_ascii_digit))) {
        return None;
    }
    let tail = skip(by_e);
    if tail == line.len() {
        return Some(());
    }
    if tail == by_e {
        return None;
    }
    let ref_end = scan_q(tail)?;
    let ua_end = scan_q(skip_sep(ref_end)?)?;
    (skip(ua_end) == line.len()).then_some(())
}

fn looks_like_clf_stream(t: &str) -> bool {
    let mut non_empty = t
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.starts_with('#'))
        .take(8);
    let Some(first) = non_empty.next() else {
        return false;
    };
    if !is_clf_line_detect(first.as_bytes()) {
        return false;
    }
    let (mut total, mut matched) = (1usize, 1usize);
    for l in non_empty {
        total += 1;
        if is_clf_line_detect(l.as_bytes()) {
            matched += 1;
        }
    }
    matched * 5 >= total * 4
}

fn score_logfmt(lines: &[&str], eof: bool) -> Option<u8> {
    const SHELL_WORDS: &[&[u8]] = &[
        b"if", b"then", b"fi", b"else", b"elif", b"for", b"while", b"do", b"done", b"local",
        b"export",
    ];
    let (mut non_comment, mut valid_lines, mut max_kv) = (0usize, 0usize, 0usize);
    for &l in lines {
        if l.starts_with('#') {
            continue;
        }
        if l.starts_with(['[', ';', '!']) || l.starts_with("export ") || l == "---" || l == "..." {
            return None;
        }
        // Do not steal tab-separated tables whose cells happen to contain '='.
        if l.contains('\t') {
            return None;
        }
        non_comment += 1;
        let b = l.as_bytes();
        let (mut i, mut kv, mut bare, mut bad, mut first_tok) =
            (0usize, 0usize, 0usize, false, true);
        while i < b.len() {
            while i < b.len() && b[i] == b' ' {
                i += 1;
            }
            if i >= b.len() {
                break;
            }
            let ks = i;
            while i < b.len() && b[i] != b' ' && b[i] != b'=' {
                if b[i] == b'"' || b[i] < 0x20 || b[i] == 0x7F {
                    bad = true;
                    break;
                }
                i += 1;
            }
            if bad {
                break;
            }
            let key = &b[ks..i];
            if key.is_empty() {
                // Leading '=' (e.g. `key = val` or `=foo`) is TOML/INI/HCL/invalid, not logfmt.
                return None;
            }
            if first_tok && SHELL_WORDS.contains(&key) {
                return None;
            }
            first_tok = false;
            if i < b.len() && b[i] == b'=' {
                // URL query strings / paths / arithmetic expressions / CSV headers before '=' are not logfmt.
                if key
                    .iter()
                    .any(|&c| matches!(c, b'?' | b'&' | b'+' | b';' | b','))
                {
                    bad = true;
                    break;
                }
                let is_all_caps_env = key.len() >= 2
                    && (key[0].is_ascii_uppercase() || key[0] == b'_')
                    && key
                        .iter()
                        .all(|&c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == b'_');
                let is_dotted_prop = key.contains(&b'.')
                    && key
                        .iter()
                        .all(|&c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'));
                i += 1;
                // Trailing '=' followed by whitespace or EOF (`foo= bar baz= qux`) is ambiguous.
                if i >= b.len() || b[i] == b' ' {
                    bad = true;
                    break;
                }
                if b[i] == b'"' {
                    i += 1;
                    let mut closed = false;
                    while i < b.len() {
                        if b[i] == b'\\' {
                            i = i.saturating_add(2);
                        } else if b[i] == b'"' {
                            closed = true;
                            i += 1;
                            break;
                        } else {
                            i += 1;
                        }
                    }
                    if !closed && eof {
                        bad = true;
                        break;
                    }
                    if i < b.len() && b[i] != b' ' {
                        bad = true;
                        break;
                    }
                } else {
                    while i < b.len() && b[i] != b' ' {
                        if b[i] == b'"' || b[i] == b'=' {
                            // Reject `=` in unquoted values (e.g. `FOO=a=b` .env / .properties).
                            bad = true;
                            break;
                        }
                        i += 1;
                    }
                    if (is_all_caps_env || is_dotted_prop) && kv == 0 && bare == 0 {
                        let rest_eq = b[i..].contains(&b'=');
                        if !rest_eq {
                            bad = true;
                            break;
                        }
                    }
                }
                if bad {
                    break;
                }
                kv += 1;
            } else {
                // Reject `key: val` YAML lines and shell statement separators (`;`).
                if key.ends_with(b":") || key.ends_with(b";") {
                    bad = true;
                    break;
                }
                bare += 1;
            }
        }
        // Require high `key=val` density so prose/math lines (`Given x=1 and y=2 ...`) stay out.
        let total = kv + bare;
        if !bad && kv >= 2 && total >= 2 && kv * 2 >= total && (kv > 2 || bare <= 1) {
            valid_lines += 1;
            max_kv = max_kv.max(kv);
        }
    }
    if non_comment == 0 || max_kv < 2 {
        return None;
    }
    if valid_lines * 5 < non_comment * 4 {
        return None;
    }
    if valid_lines >= 2 {
        Some(88)
    } else if max_kv >= 3 {
        Some(84)
    } else {
        Some(76)
    }
}

fn has_unquoted_eq(t: &str) -> bool {
    let (mut in_q, mut qch, mut esc, mut line_comment) = (false, b'"', false, false);
    for &ch in t.as_bytes() {
        if line_comment {
            if ch == b'\n' {
                line_comment = false;
            }
            continue;
        }
        if esc {
            esc = false;
            continue;
        }
        if in_q {
            if ch == b'\\' {
                esc = true;
            } else if ch == qch {
                in_q = false;
            }
        } else if ch == b'"' || ch == b'\'' {
            in_q = true;
            qch = ch;
        } else if ch == b'#' {
            line_comment = true;
        } else if ch == b'=' {
            return true;
        }
    }
    false
}

fn strip_unquoted_hash_comment(line: &str) -> (&str, bool) {
    let bytes = line.as_bytes();
    let (mut in_q, mut qch, mut esc) = (false, b'"', false);
    for (i, &ch) in bytes.iter().enumerate() {
        if esc {
            esc = false;
        } else if in_q {
            if ch == b'\\' {
                esc = true;
            } else if ch == qch {
                in_q = false;
            }
        } else if ch == b'"' || ch == b'\'' {
            in_q = true;
            qch = ch;
        } else if ch == b'='
            || (ch == b'/' && bytes.get(i + 1) == Some(&b'*'))
            || (ch == b'*' && bytes.get(i + 1) == Some(&b'/'))
        {
            return ("", true);
        } else if ch == b'#' {
            return (line[..i].trim(), false);
        }
    }
    (line.trim(), false)
}

fn looks_like_textproto(lines: &[&str], eof: bool) -> bool {
    let mut blocks = 0usize;
    let mut fields = 0usize;
    let mut has_distinctive = false;
    let mut has_trailing_comma = false;
    let mut block_stack: Vec<(u8, usize, usize, bool)> = Vec::new();
    let mut after_string = false;
    let is_id = |s: &str| {
        if let Some(inner) = s.strip_prefix('[').and_then(|r| r.strip_suffix(']')) {
            return !inner.is_empty()
                && inner
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'/' | b'-'));
        }
        let b = s.as_bytes();
        !b.is_empty()
            && (b[0].is_ascii_alphabetic() || b[0] == b'_')
            && b.iter().all(|&c| c.is_ascii_alphanumeric() || c == b'_')
    };
    let is_quoted_line = |s: &str| {
        let b = s.as_bytes();
        b.len() >= 2 && matches!(b[0], b'"' | b'\'') && b[b.len() - 1] == b[0]
    };
    for &l in lines {
        if l.starts_with('#') {
            continue;
        }
        if l == "---" || l == "..." || l.starts_with("- ") || l == "-" {
            return false;
        }
        if l.contains("</") || l.starts_with("<?") || l.starts_with("<!") {
            return false;
        }
        let (code, rejected) = strip_unquoted_hash_comment(l);
        if rejected {
            return false;
        }
        if code.is_empty() {
            continue;
        }
        // Adjacent multiline string continuation line.
        if after_string && is_quoted_line(code) {
            has_distinctive = true;
            continue;
        }
        after_string = false;
        if code == "}" || code == ">" {
            let expected = if code == "}" { b'{' } else { b'<' };
            let Some((open, bf, bs, last_semi)) = block_stack.pop() else {
                return false;
            };
            if open != expected {
                return false;
            }
            // Reject CSS rule blocks where every declaration ends with `;` (or all but the last).
            if bf > 0 && (bs == bf || (bf >= 2 && bs == bf - 1 && !last_semi)) {
                return false;
            }
            continue;
        }
        if code.starts_with('[')
            && !code.contains(':')
            && !code.contains('{')
            && !code.contains('<')
        {
            return false;
        }
        if let Some(rest) = code.strip_suffix('{').or_else(|| code.strip_suffix('<')) {
            let delim = if code.ends_with('{') { b'{' } else { b'<' };
            let has_colon = rest.trim().ends_with(':');
            let head = rest.trim().strip_suffix(':').map_or(rest.trim(), str::trim);
            if !is_id(head) {
                return false;
            }
            if !has_colon || delim == b'<' || head.starts_with('[') {
                has_distinctive = true;
            }
            blocks += 1;
            block_stack.push((delim, 0, 0, false));
            continue;
        }
        if let Some((k, v)) = code.split_once(':') {
            let kt = k.trim();
            if !is_id(kt) {
                return false;
            }
            if kt.starts_with('[') {
                has_distinctive = true;
            }
            let vt = v.trim();
            if vt.ends_with('{') || vt.ends_with('<') {
                let delim = if vt.ends_with('{') { b'{' } else { b'<' };
                if delim == b'<' {
                    has_distinctive = true;
                }
                blocks += 1;
                block_stack.push((delim, 0, 0, false));
            } else if !vt.is_empty() {
                if vt.ends_with(',') {
                    has_trailing_comma = true;
                }
                let has_semi = vt.ends_with(';');
                if let Some((_, bf, bs, last_semi)) = block_stack.last_mut() {
                    *bf += 1;
                    if has_semi {
                        *bs += 1;
                    }
                    *last_semi = has_semi;
                }
                let val_no_sep = vt.strip_suffix([';', ',']).map_or(vt, str::trim);
                if is_quoted_line(val_no_sep) {
                    after_string = true;
                }
                fields += 1;
            } else {
                return false;
            }
            continue;
        }
        return false;
    }
    if has_trailing_comma && !has_distinctive {
        return false;
    }
    if block_stack.is_empty() {
        blocks >= 1 && fields >= 1
    } else {
        // Truncated preview (>64 lines or partial peek): allow unclosed block with strong evidence.
        (lines.len() >= 64 || !eof) && blocks >= 1 && fields >= 2 && has_distinctive
    }
}

fn is_md_atx_heading(l: &str) -> Option<usize> {
    let b = l.as_bytes();
    let mut n = 0usize;
    while n < b.len() && b[n] == b'#' {
        n += 1;
    }
    if (1..=6).contains(&n)
        && b.get(n).is_some_and(|&c| matches!(c, b' ' | b'\t'))
        && !l[n..].trim().is_empty()
    {
        Some(n)
    } else {
        None
    }
}

fn is_md_table_delim_line(l: &str) -> bool {
    let t = l.trim();
    if !t.contains('-') || !t.contains('|') {
        return false;
    }
    let inner = t.strip_prefix('|').unwrap_or(t);
    let inner = inner.strip_suffix('|').unwrap_or(inner);
    let parts: Vec<&str> = inner.split('|').collect();
    if parts.len() < 2 {
        return false;
    }
    parts.iter().all(|p| {
        let s = p.trim();
        let s = s.strip_prefix(':').unwrap_or(s);
        let s = s.strip_suffix(':').unwrap_or(s);
        !s.is_empty() && s.bytes().all(|b| b == b'-')
    })
}

/// O(L) inline Markdown link detector (`[label](url)` not preceded by identifier char).
fn is_md_inline_link(l: &str) -> bool {
    let bytes = l.as_bytes();
    let mut last_open: Option<usize> = None;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'[' => {
                last_open = Some(i);
                i += 1;
            }
            b']' if i + 1 < bytes.len() && bytes[i + 1] == b'(' => {
                if let Some(open) = last_open.take() {
                    let prev_is_ident = open > 0
                        && (bytes[open - 1].is_ascii_alphanumeric() || bytes[open - 1] == b'_');
                    let url_start = i + 2;
                    let mut p = url_start;
                    let mut close = None;
                    while p < bytes.len() {
                        if bytes[p] == b')' {
                            close = Some(p);
                            break;
                        }
                        if bytes[p] == b'(' {
                            break;
                        }
                        p += 1;
                    }
                    if let Some(c) = close {
                        let url = l[url_start..c].trim();
                        let url_ok = !url.is_empty()
                            && (url.contains(['/', ':', '.', '#']) || url.starts_with("mailto:"));
                        if !prev_is_ident && url_ok {
                            return true;
                        }
                        i = c + 1;
                        continue;
                    }
                    i = p.max(i + 2);
                    continue;
                }
                i += 2;
            }
            _ => i += 1,
        }
    }
    false
}

fn is_valid_detect_frontmatter(first: &str, body_lines: &[&str]) -> bool {
    if body_lines.is_empty() || body_lines[0].trim().is_empty() {
        return false;
    }
    let nonempty: Vec<&str> = body_lines
        .iter()
        .copied()
        .filter(|l| !l.trim().is_empty())
        .collect();
    if nonempty.is_empty() {
        return false;
    }
    match first {
        "+++" => nonempty.iter().all(|l| {
            let t = l.trim();
            t.starts_with('#') || (t.starts_with('[') && t.ends_with(']')) || t.contains('=')
        }),
        ";;;" | "---json" => nonempty[0].trim_start().starts_with(['{', '[']),
        _ => {
            let mut saw_key = false;
            for &l in &nonempty {
                let t = l.trim();
                if t.starts_with('#') {
                    continue;
                }
                let is_indented = l.starts_with([' ', '\t']);
                let is_seq = t == "-" || t.starts_with("- ");
                let is_kv = t.split_once(':').is_some_and(|(k, v)| {
                    !k.is_empty()
                        && !k.starts_with(['#', '-', '>', '`'])
                        && (v.is_empty() || v.starts_with([' ', '\t']))
                });
                if is_kv {
                    saw_key = true;
                } else if !is_indented && !is_seq {
                    return false;
                }
            }
            saw_key
        }
    }
}

fn looks_like_markdown(t: &str) -> Option<u8> {
    if t.starts_with("#!") {
        return None;
    }
    let raw_lines: Vec<&str> = t.lines().take(128).collect();
    if raw_lines.is_empty() {
        return None;
    }
    // Check closed frontmatter at line 0 (`---`, `+++`, `;;;`, `---json`).
    let first = raw_lines[0].trim_end();
    let fm_close = match first {
        "---" => Some(("---", "...")),
        "+++" => Some(("+++", "+++")),
        ";;;" => Some((";;;", ";;;")),
        "---json" => Some(("---", "---")),
        _ => None,
    };
    let (body_start, has_frontmatter) = if let Some((ca, cb)) = fm_close {
        if let Some(ci) = raw_lines
            .iter()
            .enumerate()
            .skip(1)
            .find(|(_, l)| {
                let lt = l.trim_end();
                lt == ca || lt == cb
            })
            .map(|(i, _)| i)
        {
            if is_valid_detect_frontmatter(first, &raw_lines[1..ci]) {
                (ci + 1, true)
            } else {
                (0, false)
            }
        } else {
            (0, false)
        }
    } else {
        (0, false)
    };
    let body = &raw_lines[body_start..];
    if has_frontmatter && body.iter().all(|l| l.trim().is_empty()) {
        return None;
    }

    let mut has_h1 = false;
    let mut has_h2_plus = false;
    let mut has_fence = false;
    let mut has_gfm_table = false;
    let mut has_link = false;
    let mut has_blockquote = false;
    let mut has_task = false;
    let mut has_setext = false;
    let mut has_list = false;
    let mut has_prose = false;
    let mut has_shell_or_kv = false;
    let mut kv_lines = 0usize;
    let mut nonempty_lines = 0usize;
    let mut in_fence: Option<u8> = None;
    let mut yaml_block_scalar_indent: Option<usize> = None;

    for (idx, &raw) in body.iter().enumerate() {
        let indent = raw.bytes().take_while(|&b| b == b' ').count();
        let l = raw.trim();
        if l.is_empty() {
            continue;
        }
        if let Some(base_ind) = yaml_block_scalar_indent {
            if indent > base_ind {
                continue;
            }
            yaml_block_scalar_indent = None;
        }
        nonempty_lines += 1;
        if let Some(fc) = in_fence {
            if l.bytes().take_while(|&b| b == fc).count() >= 3
                && l.bytes().all(|b| b == fc || matches!(b, b' ' | b'\t'))
            {
                in_fence = None;
            }
            continue;
        }
        if l.starts_with("```") || l.starts_with("~~~") {
            has_fence = true;
            in_fence = Some(l.as_bytes()[0]);
            continue;
        }
        // Track YAML block scalar headers (`key: |`, `key: |-`, `key: >`, `key: >+`) so indented
        // prose or `# Heading` / table lines inside the YAML string never trigger Markdown.
        if let Some((k, v)) = l.split_once(':')
            && !k.is_empty()
            && !k.contains(' ')
            && matches!(v.trim(), "|" | "|-" | "|+" | ">" | ">-" | ">+")
        {
            kv_lines += 1;
            yaml_block_scalar_indent = Some(indent);
            continue;
        }
        if l.starts_with("export ")
            || l.starts_with("local ")
            || l.starts_with("function ")
            || l.starts_with("import ")
            || l.starts_with("def ")
        {
            has_shell_or_kv = true;
        }
        if let Some(lvl) = is_md_atx_heading(l) {
            if lvl >= 2 {
                has_h2_plus = true;
            } else {
                has_h1 = true;
            }
            continue;
        }
        if idx + 1 < body.len() && l.contains('|') && is_md_table_delim_line(body[idx + 1]) {
            has_gfm_table = true;
            continue;
        }
        if idx + 1 < body.len() && !l.starts_with(['-', '=', '#']) {
            let next = body[idx + 1].trim();
            let is_eq = next.len() >= 3 && next.bytes().all(|b| b == b'=');
            let is_dash = next.len() >= 3 && next.bytes().all(|b| b == b'-');
            // Avoid treating YAML document separator `---` after frontmatter as a Setext heading.
            if is_eq || (is_dash && !(has_frontmatter && first == "---")) {
                has_setext = true;
            }
        }
        if l.starts_with("- [ ] ") || l.starts_with("- [x] ") || l.starts_with("- [X] ") {
            has_task = true;
            has_list = true;
            continue;
        }
        if l.starts_with("> ") && l.len() > 2 {
            has_blockquote = true;
        }
        if l.starts_with("- ") || l.starts_with("* ") || l.starts_with("+ ") {
            has_list = true;
        }
        if is_md_inline_link(l) {
            has_link = true;
        }
        let is_kv = l
            .split_once(':')
            .is_some_and(|(k, v)| !k.contains(' ') && (v.is_empty() || v.starts_with(' ')))
            || l.split_once('=')
                .is_some_and(|(k, _)| !k.trim().contains(' ') && !k.trim().is_empty());
        if is_kv {
            kv_lines += 1;
        } else if l.contains(' ') && l.bytes().any(|b| b.is_ascii_alphabetic()) {
            has_prose = true;
        }
    }

    if has_shell_or_kv {
        return None;
    }
    if has_frontmatter {
        // After closed frontmatter, reject bare multi-doc YAML (`- item`, `# comment` + `k: v`).
        let strong_md = has_h2_plus
            || has_fence
            || has_gfm_table
            || has_link
            || has_blockquote
            || has_task
            || has_setext
            || (has_h1 && kv_lines == 0 && !has_list)
            || (has_h1 && has_prose && kv_lines == 0);
        return strong_md.then_some(96);
    }
    if has_gfm_table {
        return Some(95);
    }
    if has_fence && (has_h1 || has_h2_plus || has_link || has_task || has_blockquote || has_prose) {
        return Some(90);
    }
    if kv_lines > 0 && kv_lines * 2 >= nonempty_lines {
        return None;
    }
    if has_task && (has_h1 || has_h2_plus || has_list) {
        return Some(89);
    }
    if has_h2_plus
        && kv_lines == 0
        && (has_h1 || has_link || has_blockquote || has_setext || has_list || has_prose)
    {
        return Some(88);
    }
    if has_h1 && (has_link || has_blockquote || has_setext) {
        return Some(88);
    }
    None
}

/// Validates a trailing Apache ORC protobuf `PostScript` whose field `8000` equals `"ORC"`.
#[must_use]
pub fn has_orc_postscript_tail(tail: &[u8]) -> bool {
    let Some(&ps_len_b) = tail.last() else {
        return false;
    };
    let ps_len = usize::from(ps_len_b);
    if ps_len < 5 {
        return false;
    }
    let Some(ps_start) = tail.len().checked_sub(1 + ps_len) else {
        return false;
    };
    let mut cur = crate::model::wire::PbWireCursor::new(&tail[ps_start..tail.len() - 1]);
    let mut found_magic = false;
    while !cur.is_eof() {
        let Some((field, wire)) = cur.read_tag() else {
            return false;
        };
        match wire {
            0 | 1 | 5 => {
                if cur.skip_field(wire, field, 1).is_none() {
                    return false;
                }
            }
            2 => {
                let Some(val) = cur.read_len_bytes() else {
                    return false;
                };
                if field == 8000 {
                    found_magic = val == b"ORC";
                }
            }
            _ => return false,
        }
    }
    found_magic
}

/// Verifies leading `b"ORC"` magic and a trailing protobuf `PostScript` containing field `8000`
/// (`magic = "ORC"`), ensuring plain text starting with `"ORC"` is never misclassified as ORC.
fn looks_like_orc_tail(b: &[u8]) -> bool {
    b.len() >= 10 && &b[..3] == b"ORC" && has_orc_postscript_tail(&b[3..])
}

#[cfg(test)]
mod sty_detect_tests {
    use super::*;

    #[test]
    fn sniff_orc_tail_and_reject_plain_text() {
        assert_ne!(
            sniff_bytes(b"ORACLE DATABASE REPORT\n").format,
            Some(F::Orc)
        );
        assert_ne!(sniff_bytes(b"ORC").format, Some(F::Orc));
        // Minimal valid ORC tail: header "ORC" + PostScript(field 8000 = "ORC") + ps_len
        // field 8000, wire 2 => (8000 << 3) | 2 = 64002 => varint [0x82, 0xF4, 0x03], len 3, "ORC"
        let mut orc = b"ORC\x00".to_vec();
        let ps = [0x82u8, 0xF4, 0x03, 0x03, b'O', b'R', b'C'];
        orc.extend_from_slice(&ps);
        orc.push(ps.len() as u8);
        assert_eq!(sniff_bytes(&orc).format, Some(F::Orc));
    }

    #[test]
    fn sniff_sty_magic_and_csv_non_collision() {
        let mut sty_hdr = [0u8; 64];
        sty_hdr[0..4].copy_from_slice(b"STYF");
        sty_hdr[4..6].copy_from_slice(&1u16.to_le_bytes());
        assert_eq!(sniff_bytes(&sty_hdr).format, Some(F::Sty));
        assert_ne!(sniff_bytes(b"STYF,b\n1,2\n").format, Some(F::Sty));
        assert_ne!(sniff_bytes(b"STYF: true\n").format, Some(F::Sty));
        assert_ne!(sniff_bytes(b"STYF foo\n").format, Some(F::Sty));

        let mut sqlite_hdr = [0u8; 100];
        sqlite_hdr[..16].copy_from_slice(b"SQLite format 3\0");
        let r_sq = sniff_bytes(&sqlite_hdr);
        assert_eq!(r_sq.format, Some(F::Sqlite));
        assert_eq!(r_sq.confidence, Sc::Definite);
        assert_eq!(r_sq.score, 100);
    }

    #[test]
    fn sniff_bzip2_xz_ole2_and_semicolon_pipe_dsv() {
        let bz2 = b"BZh9\x31\x41\x59\x26\x53\x59\x00\x00";
        let r_bz = sniff_bytes(bz2);
        assert_eq!(r_bz.compression, Ck::Bzip2);
        assert_eq!(r_bz.confidence, Sc::Definite);

        let xz = b"\xFD7zXZ\x00\x00\x04\xE6\xD6\xB4\x46";
        let r_xz = sniff_bytes(xz);
        assert_eq!(r_xz.compression, Ck::Xz);
        assert_eq!(r_xz.confidence, Sc::Definite);

        let ole2 = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0, 0];
        let r_ole = sniff_bytes(&ole2);
        assert_eq!(r_ole.format, None);
        assert_ne!(r_ole.confidence, Sc::Definite);

        let semi = sniff_bytes(b"id;name;city\n1;alice;nyc\n2;bob;sf\n");
        assert_eq!(semi.format, Some(F::Csv));
        let pipe = sniff_bytes(b"id|name|city\n1|alice|nyc\n2|bob|sf\n");
        assert_eq!(pipe.format, Some(F::Csv));
    }

    #[test]
    fn sniff_logfmt_and_clf_without_stealing_other_formats() {
        let logfmt_multi = b"ts=2026-01-01T00:00:00Z level=info msg=\"started\" port=8080\nts=2026-01-01T00:00:01Z level=warn msg=\"slow\" ms=250\n";
        assert_eq!(sniff_bytes(logfmt_multi).format, Some(F::Logfmt));

        let clf = br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /index.html HTTP/1.1" 200 1024
10.0.0.1 - - [10/Oct/2000:13:55:37 -0700] "POST /login HTTP/1.1" 302 0 "https://example.com" "Mozilla/5.0"
"#;
        let r_clf = sniff_bytes(clf);
        assert_eq!(r_clf.format, Some(F::Logfmt));
        assert_eq!(r_clf.confidence, Sc::High);

        // Must NEVER steal .env, INI, TOML, Properties, CSV, TSV, YAML, HCL, or URL query strings.
        assert_ne!(
            sniff_bytes(b"DB_HOST=localhost\nDB_PORT=5432\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(
            sniff_bytes(b"export FOO=bar\nexport BAZ=qux\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(
            sniff_bytes(b"[server]\nhost = 127.0.0.1\nport = 8080\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(
            sniff_bytes(b"title = \"TOML\"\nport = 8080\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(
            sniff_bytes(b"app.name=my app\napp.port=8080\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(
            sniff_bytes(b"a,b,c\n1,2,3\n4,5,6\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(sniff_bytes(b"a\tb\tc\n1\t2\t3\n").format, Some(F::Logfmt));
        assert_ne!(
            sniff_bytes(b"level: info\nmsg: ok\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(sniff_bytes(b"foo=1&bar=2&baz=3\n").format, Some(F::Logfmt));
        assert_ne!(sniff_bytes(b"?foo=1&bar=2&baz=3").format, Some(F::Logfmt));
        // Prose, math, shell, trailing '=', 2-col TSV with '=', and CLF trailing garbage.
        assert_ne!(
            sniff_bytes(b"Given x=1 and y=2 we conclude x+y=3\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(
            sniff_bytes(b"if a=1 b=2; then echo ok; fi\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(sniff_bytes(b"foo= bar baz= qux\n").format, Some(F::Logfmt));
        assert_eq!(sniff_bytes(b"a=1\tb=2\na=3\tb=4\n").format, Some(F::Tsv));
        assert_ne!(
            sniff_bytes(
                br#"127.0.0.1 - frank [10/Oct/2000:13:55:36 -0700] "GET /a HTTP/1.1" 200 100 garbage"#
            )
            .format,
            Some(F::Logfmt)
        );
    }

    #[test]
    fn detect_textproto_without_stealing_other_formats() {
        let tp = b"name: \"svc\"\nserver {\n  host: \"localhost\"\n  port: 8080\n}\n";
        assert_eq!(sniff_bytes(tp).format, Some(F::Textproto));

        let hcl = b"resource \"null_resource\" \"x\" {\n  name = \"a\"\n}\n";
        assert_eq!(sniff_bytes(hcl).format, Some(F::Hcl));
        let json = br#"{"server":{"host":"localhost","port":8080}}"#;
        assert_eq!(sniff_bytes(json).format, Some(F::Json));
        let yaml = b"server:\n  host: localhost\n  port: 8080\n";
        assert_eq!(sniff_bytes(yaml).format, Some(F::Yaml));
        let toml = b"[server]\nhost = \"localhost\"\nport = 8080\n";
        assert_eq!(sniff_bytes(toml).format, Some(F::Toml));
        let csv = b"host,port\nlocalhost,8080\nexample,443\n";
        assert_eq!(sniff_bytes(csv).format, Some(F::Csv));
        let xml = b"<server><host>localhost</host></server>";
        assert_eq!(sniff_bytes(xml).format, Some(F::Xml));

        // CSS declaration blocks must never be stolen as textproto.
        let css = b"body {\n  color: red;\n  margin: 0;\n}\n";
        assert_ne!(sniff_bytes(css).format, Some(F::Textproto));
        let css_no_last_semi = b"body {\n  color: red;\n  margin: 0\n}\n";
        assert_ne!(sniff_bytes(css_no_last_semi).format, Some(F::Textproto));
        let css_comment = b"body {\n  color: red; /* inline */\n  margin: 0\n}\n";
        assert_ne!(sniff_bytes(css_comment).format, Some(F::Textproto));

        // Textproto with '=' or '/*' inside quoted string must still match textproto.
        let tp_eq = b"msg {\n  query: \"a=b\"\n  note: \"keep # hash and /* literal */\"\n}\n";
        assert_eq!(sniff_bytes(tp_eq).format, Some(F::Textproto));

        // Mismatched delimiters must be rejected.
        let bad_delim = b"msg {\n  a: 1\n>\n";
        assert_ne!(sniff_bytes(bad_delim).format, Some(F::Textproto));

        // Extension keys and multiline adjacent strings should match textproto.
        let tp_ext = b"[pkg.ext] {\n  name: \"hello \"\n    \"world\"\n}\n";
        assert_eq!(sniff_bytes(tp_ext).format, Some(F::Textproto));

        // >64-line textproto with unclosed final block still matches when distinctive syntax present.
        let mut long_tp = String::from("root {\n");
        for i in 0..70 {
            long_tp.push_str(&alloc::format!("  field_{i}: {i}\n"));
        }
        long_tp.push_str("}\n");
        assert_eq!(sniff_bytes(long_tp.as_bytes()).format, Some(F::Textproto));

        // Flow map with `key: {` and trailing comma without distinctive textproto syntax rejected.
        let flow_map = b"server: {\n  host: \"localhost\",\n  port: 8080,\n}\n";
        assert_ne!(sniff_bytes(flow_map).format, Some(F::Textproto));

        // Single-rule CSS without trailing semicolon rejected as textproto.
        let single_css = b"body { color: red }\n";
        assert_ne!(sniff_bytes(single_css).format, Some(F::Textproto));
    }

    #[test]
    fn detect_adversarial_orc_logfmt_markdown_yaml() {
        // Streaming partial `ORC` prefix must not be misclassified as Brotli.
        let orc_pfx = b"ORC\x00\x11\x22\x33\x44\x55\x66\x77\x88";
        let r_pfx = sniff_bytes_with_eof(orc_pfx, false);
        assert_eq!(r_pfx.compression, Ck::None);
        assert_ne!(r_pfx.format, Some(F::Orc));

        // Logfmt must reject `=` inside unquoted values, `,` in keys, ALL_CAPS_ENV, dotted props.
        assert_ne!(sniff_bytes(b"FOO=a=b\nBAR=c=d\n").format, Some(F::Logfmt));
        assert_ne!(
            sniff_bytes(b"a,b=1 c=2\nd,e=3 f=4\n").format,
            Some(F::Logfmt)
        );
        assert_ne!(
            sniff_bytes(b"app.url=http://a?x=1\napp.name=demo\n").format,
            Some(F::Logfmt)
        );

        // HTML-banner README with `# Heading` / table must classify as Markdown, not HTML/XML.
        let readme = b"<div align=\"center\">\n  <img src=\"logo.png\">\n</div>\n\n# My Project\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n";
        assert_eq!(sniff_bytes(readme).format, Some(F::Markdown));

        // Full HTML documents remain HTML.
        let html = b"<html><body><h1>Title</h1><p>hi</p></body></html>\n";
        assert_eq!(sniff_bytes(html).format, Some(F::Html));

        // Multi-doc YAML with `# comment` after `---` must remain YAML, never Markdown.
        let yaml_md = b"---\nname: svc\n---\n# secondary doc\nport: 8080\n";
        assert_eq!(sniff_bytes(yaml_md).format, Some(F::Yaml));

        // YAML block scalar containing Markdown-looking `# Heading` + table must remain YAML.
        let yaml_block = b"title: demo\nbody: |\n  # Not a heading\n  | a | b |\n  | --- | --- |\n  | 1 | 2 |\nport: 8080\n";
        assert_eq!(sniff_bytes(yaml_block).format, Some(F::Yaml));

        // Large JSON (> DEFAULT_PEEK_BYTES) clamps to prefix cleanly with head_eof = false.
        let mut big_json = alloc::vec![b'['];
        while big_json.len() < DEFAULT_PEEK_BYTES * 4 {
            big_json.extend_from_slice(br#"{"id":1,"name":"demo"},"#);
        }
        big_json.extend_from_slice(b"{\"id\":2}]");
        assert_eq!(sniff_bytes(&big_json).format, Some(F::Json));

        // Deeply nested `[` payload exceeds scan_json stack cap (256) without unbounded growth.
        let deep = alloc::vec![b'['; DEFAULT_PEEK_BYTES + 1024];
        assert_ne!(sniff_bytes(&deep).format, Some(F::Json));
    }
}
