//! Pull-based constant-RAM chunked text transcoding (`no_std + alloc`, `#![forbid(unsafe_code)]`).
//!
//! Incrementally transcodes UTF-8, UTF-16 LE/BE, UTF-32 LE/BE, ISO-8859-1 (Latin-1), and
//! Windows-1252 (CP1252) streams into valid UTF-8 across arbitrary chunk boundaries (including
//! 1-byte chunks splitting BOMs, multi-byte UTF-8 sequences, UTF-16 surrogate pairs, and 4-byte
//! UTF-32 code units).

#![forbid(unsafe_code)]

use alloc::vec;
use alloc::vec::Vec;
use core::fmt;

use crate::host::{ByteRead, IoError};

/// WHATWG Encoding Standard Windows-1252 (CP1252) mapping for bytes `0x80..=0x9F`.
const CP1252_80_9F: [char; 32] = [
    '\u{20AC}', '\u{0081}', '\u{201A}', '\u{0192}', '\u{201E}', '\u{2026}', '\u{2020}', '\u{2021}',
    '\u{02C6}', '\u{2030}', '\u{0160}', '\u{2039}', '\u{0152}', '\u{008D}', '\u{017D}', '\u{008F}',
    '\u{0090}', '\u{2018}', '\u{2019}', '\u{201C}', '\u{201D}', '\u{2022}', '\u{2013}', '\u{2014}',
    '\u{02DC}', '\u{2122}', '\u{0161}', '\u{203A}', '\u{0153}', '\u{009D}', '\u{017E}', '\u{0178}',
];

/// Input text encoding supported by [`ChunkTranscoder`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum TextEncoding {
    /// Detect encoding from leading BOM (`UTF-32 BE/LE`, `UTF-8`, `UTF-16 LE/BE`), defaulting to
    /// UTF-8 when no BOM is present.
    #[default]
    Auto,
    /// UTF-8 (with optional leading `EF BB BF` BOM).
    Utf8,
    /// Little-endian UTF-16 (with optional leading `FF FE` BOM).
    Utf16Le,
    /// Big-endian UTF-16 (with optional leading `FE FF` BOM).
    Utf16Be,
    /// Little-endian UTF-32 (with optional leading `FF FE 00 00` BOM).
    Utf32Le,
    /// Big-endian UTF-32 (with optional leading `00 00 FE FF` BOM).
    Utf32Be,
    /// ISO-8859-1 (Latin-1): maps every byte `0x00..=0xFF` directly to `U+0000..=U+00FF`.
    Latin1,
    /// Windows-1252 (CP1252) single-byte superset of ISO-8859-1 (WHATWG mapping).
    Windows1252,
}

/// Alias for [`TextEncoding`] used by streaming I/O consumers.
pub type StreamEncoding = TextEncoding;

impl TextEncoding {
    /// Parses a standard encoding name or common alias (ASCII case-insensitive, trimmed).
    ///
    /// Recognized names include `auto`, `utf-8`/`utf8`, `utf-16le`/`utf16le`,
    /// `utf-16be`/`utf16be`, `utf-32le`/`utf32le`, `utf-32be`/`utf32be`,
    /// `latin1`/`latin-1`/`iso-8859-1`, and `windows-1252`/`cp1252`/`win1252`.
    #[must_use]
    pub fn parse(name: &str) -> Option<Self> {
        let trimmed = name.trim();
        let bytes = trimmed.as_bytes();
        if bytes.is_empty() || bytes.len() > 24 {
            return None;
        }
        let mut lower = [0u8; 24];
        for (dst, &b) in lower.iter_mut().zip(bytes.iter()) {
            *dst = b.to_ascii_lowercase();
        }
        match &lower[..bytes.len()] {
            b"auto" => Some(Self::Auto),
            b"utf-8" | b"utf8" | b"utf_8" => Some(Self::Utf8),
            b"utf-16le" | b"utf16le" | b"utf-16-le" | b"utf16-le" | b"utf_16le" | b"utf_16_le" => {
                Some(Self::Utf16Le)
            }
            b"utf-16be" | b"utf16be" | b"utf-16-be" | b"utf16-be" | b"utf_16be" | b"utf_16_be" => {
                Some(Self::Utf16Be)
            }
            b"utf-32le" | b"utf32le" | b"utf-32-le" | b"utf32-le" | b"utf_32le" | b"utf_32_le" => {
                Some(Self::Utf32Le)
            }
            b"utf-32be" | b"utf32be" | b"utf-32-be" | b"utf32-be" | b"utf_32be" | b"utf_32_be" => {
                Some(Self::Utf32Be)
            }
            b"latin1" | b"latin-1" | b"latin_1" | b"iso-8859-1" | b"iso8859-1" | b"iso88591"
            | b"iso_8859_1" | b"l1" => Some(Self::Latin1),
            b"windows-1252" | b"windows1252" | b"windows_1252" | b"cp1252" | b"cp-1252"
            | b"win1252" | b"win-1252" => Some(Self::Windows1252),
            _ => None,
        }
    }

    /// Returns the canonical lowercase identifier for this encoding.
    #[inline]
    #[must_use]
    pub const fn canonical_name(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Utf8 => "utf-8",
            Self::Utf16Le => "utf-16le",
            Self::Utf16Be => "utf-16be",
            Self::Utf32Le => "utf-32le",
            Self::Utf32Be => "utf-32be",
            Self::Latin1 => "latin1",
            Self::Windows1252 => "windows-1252",
        }
    }
}

impl fmt::Display for TextEncoding {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.canonical_name())
    }
}

/// Handling policy for malformed byte sequences or unpaired UTF-16 surrogates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum TranscodePolicy {
    /// Reject malformed sequences, invalid Unicode scalar values, and truncated code units.
    #[default]
    Strict,
    /// Replace invalid sequences, unpaired surrogates, and truncated trailing bytes with U+FFFD.
    Lossy,
}

/// Error returned by [`ChunkTranscoder`] or [`TranscodingReader`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum TranscodeError {
    /// Input contained an invalid UTF-8 byte sequence.
    InvalidUtf8,
    /// UTF-16 input contained an unpaired high or low surrogate code unit.
    UnpairedSurrogate,
    /// UTF-32 input contained a surrogate or value above `U+10FFFF`.
    InvalidCodePoint,
    /// Stream ended mid-character or mid-code-unit.
    TruncatedSequence,
    /// Underlying host [`ByteRead`] I/O failure.
    Io(IoError),
}

impl fmt::Display for TranscodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidUtf8 => f.write_str("invalid UTF-8 byte sequence"),
            Self::UnpairedSurrogate => f.write_str("unpaired UTF-16 surrogate code unit"),
            Self::InvalidCodePoint => f.write_str("invalid Unicode scalar value"),
            Self::TruncatedSequence => f.write_str("truncated character sequence at EOF"),
            Self::Io(e) => write!(f, "transcoding I/O error: {e}"),
        }
    }
}

impl core::error::Error for TranscodeError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<IoError> for TranscodeError {
    #[inline]
    fn from(err: IoError) -> Self {
        Self::Io(err)
    }
}

fn push_char(ch: char, out: &mut Vec<u8>) {
    let mut buf = [0u8; 4];
    out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
}

const fn u16_endian(b: [u8; 2], be: bool) -> u16 {
    if be {
        u16::from_be_bytes(b)
    } else {
        u16::from_le_bytes(b)
    }
}

const fn u32_endian(b: [u8; 4], be: bool) -> u32 {
    if be {
        u32::from_be_bytes(b)
    } else {
        u32::from_le_bytes(b)
    }
}

const fn utf8_valid_cont(lead: u8, pos: usize, b: u8) -> bool {
    if pos == 1 {
        match lead {
            0xE0 => matches!(b, 0xA0..=0xBF),
            0xED => matches!(b, 0x80..=0x9F),
            0xF0 => matches!(b, 0x90..=0xBF),
            0xF4 => matches!(b, 0x80..=0x8F),
            _ => matches!(b, 0x80..=0xBF),
        }
    } else {
        matches!(b, 0x80..=0xBF)
    }
}

const fn utf8_seq_len(first: u8) -> usize {
    match first {
        0x00..=0x7F => 1,
        0xC2..=0xDF => 2,
        0xE0..=0xEF => 3,
        0xF0..=0xF4 => 4,
        _ => 0,
    }
}

/// Constant-RAM incremental chunk transcoder producing valid UTF-8 from UTF-8, UTF-16 LE/BE,
/// UTF-32 LE/BE, ISO-8859-1 (Latin-1), or Windows-1252 streams.
#[derive(Debug, Clone)]
pub struct ChunkTranscoder {
    requested: TextEncoding,
    resolved: Option<TextEncoding>,
    strip_bom: bool,
    policy: TranscodePolicy,
    bom_buf: [u8; 4],
    bom_len: u8,
    bom_done: bool,
    pending: [u8; 4],
    pending_len: u8,
    high_surrogate: Option<u16>,
    finished: bool,
}

impl ChunkTranscoder {
    /// Creates a new [`ChunkTranscoder`] for `encoding` with BOM stripping enabled and
    /// [`TranscodePolicy::Strict`].
    #[inline]
    #[must_use]
    pub const fn new(encoding: TextEncoding) -> Self {
        let bom_done = matches!(encoding, TextEncoding::Latin1 | TextEncoding::Windows1252);
        let resolved = match encoding {
            TextEncoding::Auto => None,
            other => Some(other),
        };
        Self {
            requested: encoding,
            resolved,
            strip_bom: true,
            policy: TranscodePolicy::Strict,
            bom_buf: [0; 4],
            bom_len: 0,
            bom_done,
            pending: [0; 4],
            pending_len: 0,
            high_surrogate: None,
            finished: false,
        }
    }

    /// Configures whether a leading BOM matching the encoding is stripped (default `true`).
    #[inline]
    #[must_use]
    pub const fn with_strip_bom(mut self, strip_bom: bool) -> Self {
        self.strip_bom = strip_bom;
        if !matches!(
            self.requested,
            TextEncoding::Auto | TextEncoding::Latin1 | TextEncoding::Windows1252
        ) {
            self.bom_done = !strip_bom;
        }
        self
    }

    /// Configures error vs replacement-character handling for invalid input sequences.
    #[inline]
    #[must_use]
    pub const fn with_policy(mut self, policy: TranscodePolicy) -> Self {
        self.policy = policy;
        self
    }

    /// Convenience toggle for [`Self::with_policy`]: `true` replaces invalid sequences with
    /// `U+FFFD` (`EF BF BD`), `false` rejects them strictly.
    #[inline]
    #[must_use]
    pub const fn with_lossy(self, lossy: bool) -> Self {
        self.with_policy(if lossy {
            TranscodePolicy::Lossy
        } else {
            TranscodePolicy::Strict
        })
    }

    /// Returns the resolved concrete encoding once BOM detection has completed.
    #[inline]
    #[must_use]
    pub const fn detected_encoding(&self) -> Option<TextEncoding> {
        self.resolved
    }

    /// Transcodes `input` incrementally, appending valid UTF-8 bytes to `out` and returning the
    /// number of UTF-8 bytes appended during this call.
    pub fn push_chunk(
        &mut self,
        mut input: &[u8],
        out: &mut Vec<u8>,
    ) -> Result<usize, TranscodeError> {
        let before = out.len();
        if self.finished || input.is_empty() {
            return Ok(0);
        }
        if !self.bom_done {
            input = self.feed_bom_probe(input, out)?;
            if !self.bom_done || input.is_empty() {
                return Ok(out.len() - before);
            }
        }
        self.transcode_resolved(input, out)?;
        Ok(out.len() - before)
    }

    #[inline]
    fn on_invalid(&self, err: TranscodeError, out: &mut Vec<u8>) -> Result<(), TranscodeError> {
        match self.policy {
            TranscodePolicy::Strict => Err(err),
            TranscodePolicy::Lossy => {
                push_char('\u{FFFD}', out);
                Ok(())
            }
        }
    }

    /// Finalizes the stream at EOF, flushing any buffered BOM probe bytes and checking for
    /// truncated sequences or dangling UTF-16 high surrogates.
    pub fn finish(&mut self, out: &mut Vec<u8>) -> Result<usize, TranscodeError> {
        if self.finished {
            return Ok(0);
        }
        self.finished = true;
        let before = out.len();
        if !self.bom_done {
            self.finalize_bom_probe(out)?;
        }
        if self.high_surrogate.take().is_some() {
            self.on_invalid(TranscodeError::UnpairedSurrogate, out)?;
        }
        if self.pending_len > 0 {
            self.pending_len = 0;
            self.on_invalid(TranscodeError::TruncatedSequence, out)?;
        }
        Ok(out.len() - before)
    }

    fn flush_bom_buf(&mut self, out: &mut Vec<u8>) -> Result<(), TranscodeError> {
        self.bom_done = true;
        let (n, saved) = (self.bom_len as usize, self.bom_buf);
        self.bom_len = 0;
        if n > 0 {
            self.transcode_resolved(&saved[..n], out)?;
        }
        Ok(())
    }

    fn feed_bom_probe<'a>(
        &mut self,
        input: &'a [u8],
        out: &mut Vec<u8>,
    ) -> Result<&'a [u8], TranscodeError> {
        let target: &[u8] = match self.requested {
            TextEncoding::Auto => return self.feed_auto_bom(input, out),
            TextEncoding::Utf8 => &[0xEF, 0xBB, 0xBF],
            TextEncoding::Utf16Le => &[0xFF, 0xFE],
            TextEncoding::Utf16Be => &[0xFE, 0xFF],
            TextEncoding::Utf32Le => &[0xFF, 0xFE, 0x00, 0x00],
            TextEncoding::Utf32Be => &[0x00, 0x00, 0xFE, 0xFF],
            TextEncoding::Latin1 | TextEncoding::Windows1252 => {
                self.bom_done = true;
                return Ok(input);
            }
        };
        let mut idx = 0usize;
        while (self.bom_len as usize) < target.len() && idx < input.len() {
            let b = input[idx];
            if b == target[self.bom_len as usize] {
                self.bom_buf[self.bom_len as usize] = b;
                self.bom_len += 1;
                idx += 1;
                if self.bom_len as usize == target.len() {
                    self.bom_done = true;
                    self.bom_len = 0;
                    return Ok(&input[idx..]);
                }
            } else {
                self.flush_bom_buf(out)?;
                return Ok(&input[idx..]);
            }
        }
        Ok(&input[idx..])
    }

    fn feed_auto_bom<'a>(
        &mut self,
        input: &'a [u8],
        out: &mut Vec<u8>,
    ) -> Result<&'a [u8], TranscodeError> {
        let mut idx = 0usize;
        while idx < input.len() && (self.bom_len as usize) < 4 {
            self.bom_buf[self.bom_len as usize] = input[idx];
            self.bom_len += 1;
            idx += 1;
            if !could_be_longer_bom(&self.bom_buf[..self.bom_len as usize]) {
                self.resolve_auto_buf(out)?;
                return Ok(&input[idx..]);
            }
        }
        if self.bom_len == 4 {
            self.resolve_auto_buf(out)?;
        }
        Ok(&input[idx..])
    }

    fn finalize_bom_probe(&mut self, out: &mut Vec<u8>) -> Result<(), TranscodeError> {
        if self.requested == TextEncoding::Auto {
            self.resolve_auto_buf(out)
        } else {
            self.flush_bom_buf(out)
        }
    }

    fn resolve_auto_buf(&mut self, out: &mut Vec<u8>) -> Result<(), TranscodeError> {
        self.bom_done = true;
        let (n, saved) = (self.bom_len as usize, self.bom_buf);
        self.bom_len = 0;
        let slice = &saved[..n];
        let (enc, bom_bytes) = match slice {
            [0x00, 0x00, 0xFE, 0xFF] => (TextEncoding::Utf32Be, 4),
            [0xFF, 0xFE, 0x00, 0x00] => (TextEncoding::Utf32Le, 4),
            [0xEF, 0xBB, 0xBF, ..] => (TextEncoding::Utf8, 3),
            [0xFF, 0xFE, ..] => (TextEncoding::Utf16Le, 2),
            [0xFE, 0xFF, ..] => (TextEncoding::Utf16Be, 2),
            _ => (TextEncoding::Utf8, 0),
        };
        self.resolved = Some(enc);
        let start = if self.strip_bom { bom_bytes } else { 0 };
        if start < n {
            self.transcode_resolved(&slice[start..], out)?;
        }
        Ok(())
    }

    fn transcode_resolved(
        &mut self,
        input: &[u8],
        out: &mut Vec<u8>,
    ) -> Result<(), TranscodeError> {
        match self.resolved.unwrap_or(TextEncoding::Utf8) {
            TextEncoding::Utf8 | TextEncoding::Auto => self.transcode_utf8(input, out),
            TextEncoding::Utf16Le => self.transcode_utf16(input, false, out),
            TextEncoding::Utf16Be => self.transcode_utf16(input, true, out),
            TextEncoding::Utf32Le => self.transcode_utf32(input, false, out),
            TextEncoding::Utf32Be => self.transcode_utf32(input, true, out),
            TextEncoding::Latin1 => {
                transcode_latin1(input, out);
                Ok(())
            }
            TextEncoding::Windows1252 => {
                transcode_cp1252(input, out);
                Ok(())
            }
        }
    }

    fn transcode_utf8(
        &mut self,
        mut input: &[u8],
        out: &mut Vec<u8>,
    ) -> Result<(), TranscodeError> {
        // Complete any split multi-byte sequence from the previous chunk first.
        if self.pending_len > 0 {
            let expected = utf8_seq_len(self.pending[0]);
            while (self.pending_len as usize) < expected && !input.is_empty() {
                if !utf8_valid_cont(self.pending[0], self.pending_len as usize, input[0]) {
                    self.pending_len = 0;
                    self.on_invalid(TranscodeError::InvalidUtf8, out)?;
                    break;
                }
                self.pending[self.pending_len as usize] = input[0];
                self.pending_len += 1;
                input = &input[1..];
            }
            if (self.pending_len as usize) == expected {
                out.extend_from_slice(&self.pending[..expected]);
                self.pending_len = 0;
            }
            if input.is_empty() {
                return Ok(());
            }
        }

        // Fast path over contiguous valid UTF-8 runs.
        while !input.is_empty() {
            let Err(err) = core::str::from_utf8(input) else {
                out.extend_from_slice(input);
                return Ok(());
            };
            let valid_len = err.valid_up_to();
            out.extend_from_slice(&input[..valid_len]);
            let rest = &input[valid_len..];
            match err.error_len() {
                None => {
                    self.pending[..rest.len()].copy_from_slice(rest);
                    self.pending_len = rest.len() as u8;
                    return Ok(());
                }
                Some(bad_len) => {
                    self.on_invalid(TranscodeError::InvalidUtf8, out)?;
                    input = &rest[bad_len..];
                }
            }
        }
        Ok(())
    }

    fn transcode_utf16(
        &mut self,
        mut input: &[u8],
        be: bool,
        out: &mut Vec<u8>,
    ) -> Result<(), TranscodeError> {
        out.reserve(input.len());
        if self.pending_len == 1 {
            let unit = u16_endian([self.pending[0], input[0]], be);
            self.pending_len = 0;
            input = &input[1..];
            self.emit_utf16_unit(unit, out)?;
        }
        let (chunks, rem) = input.as_chunks::<2>();
        for &pair in chunks {
            self.emit_utf16_unit(u16_endian(pair, be), out)?;
        }
        if let Some(&b) = rem.first() {
            self.pending[0] = b;
            self.pending_len = 1;
        }
        Ok(())
    }

    #[inline]
    fn emit_utf16_unit(&mut self, unit: u16, out: &mut Vec<u8>) -> Result<(), TranscodeError> {
        if let Some(hi) = self.high_surrogate.take() {
            if (0xDC00..=0xDFFF).contains(&unit) {
                let cp = 0x1_0000 + ((u32::from(hi - 0xD800) << 10) | u32::from(unit - 0xDC00));
                if let Some(ch) = char::from_u32(cp) {
                    push_char(ch, out);
                    return Ok(());
                }
            }
            self.on_invalid(TranscodeError::UnpairedSurrogate, out)?;
        }
        if (0xD800..=0xDBFF).contains(&unit) {
            self.high_surrogate = Some(unit);
            Ok(())
        } else if (0xDC00..=0xDFFF).contains(&unit) {
            self.on_invalid(TranscodeError::UnpairedSurrogate, out)
        } else if unit < 0x80 {
            out.push(unit as u8);
            Ok(())
        } else {
            if let Some(ch) = char::from_u32(u32::from(unit)) {
                push_char(ch, out);
            }
            Ok(())
        }
    }

    fn transcode_utf32(
        &mut self,
        mut input: &[u8],
        be: bool,
        out: &mut Vec<u8>,
    ) -> Result<(), TranscodeError> {
        if self.pending_len > 0 {
            let take = (4 - self.pending_len as usize).min(input.len());
            self.pending[self.pending_len as usize..self.pending_len as usize + take]
                .copy_from_slice(&input[..take]);
            self.pending_len += take as u8;
            input = &input[take..];
            if self.pending_len < 4 {
                return Ok(());
            }
            self.pending_len = 0;
            self.emit_utf32_scalar(u32_endian(self.pending, be), out)?;
        }
        let (chunks, rem) = input.as_chunks::<4>();
        for &quad in chunks {
            self.emit_utf32_scalar(u32_endian(quad, be), out)?;
        }
        if !rem.is_empty() {
            self.pending[..rem.len()].copy_from_slice(rem);
            self.pending_len = rem.len() as u8;
        }
        Ok(())
    }

    #[inline]
    fn emit_utf32_scalar(&self, cp: u32, out: &mut Vec<u8>) -> Result<(), TranscodeError> {
        if cp < 0x80 {
            out.push(cp as u8);
            Ok(())
        } else if let Some(ch) = char::from_u32(cp) {
            push_char(ch, out);
            Ok(())
        } else {
            self.on_invalid(TranscodeError::InvalidCodePoint, out)
        }
    }
}

#[inline]
fn could_be_longer_bom(buf: &[u8]) -> bool {
    matches!(
        buf,
        [0xEF]
            | [0xEF, 0xBB]
            | [0xFF]
            | [0xFF, 0xFE]
            | [0xFF, 0xFE, 0x00]
            | [0xFE]
            | [0x00]
            | [0x00, 0x00]
            | [0x00, 0x00, 0xFE]
    )
}

fn transcode_latin1(input: &[u8], out: &mut Vec<u8>) {
    let mut start = 0usize;
    for (i, &b) in input.iter().enumerate() {
        if b < 0x80 {
            continue;
        }
        if start < i {
            out.extend_from_slice(&input[start..i]);
        }
        out.push(0xC0 | (b >> 6));
        out.push(0x80 | (b & 0x3F));
        start = i + 1;
    }
    if start < input.len() {
        out.extend_from_slice(&input[start..]);
    }
}

fn transcode_cp1252(input: &[u8], out: &mut Vec<u8>) {
    let mut start = 0usize;
    for (i, &b) in input.iter().enumerate() {
        if b < 0x80 {
            continue;
        }
        if start < i {
            out.extend_from_slice(&input[start..i]);
        }
        if b < 0xA0 {
            push_char(CP1252_80_9F[(b - 0x80) as usize], out);
        } else {
            out.push(0xC0 | (b >> 6));
            out.push(0x80 | (b & 0x3F));
        }
        start = i + 1;
    }
    if start < input.len() {
        out.extend_from_slice(&input[start..]);
    }
}

/// Convenience helper transcoding an entire byte slice into UTF-8 using [`ChunkTranscoder`].
pub fn transcode_all(encoding: TextEncoding, input: &[u8]) -> Result<Vec<u8>, TranscodeError> {
    transcode_all_with_policy(encoding, TranscodePolicy::Strict, input)
}

/// Convenience helper transcoding an entire byte slice into UTF-8 with an explicit
/// [`TranscodePolicy`] (`Strict` or `Lossy`).
pub fn transcode_all_with_policy(
    encoding: TextEncoding,
    policy: TranscodePolicy,
    input: &[u8],
) -> Result<Vec<u8>, TranscodeError> {
    let mut tx = ChunkTranscoder::new(encoding).with_policy(policy);
    let mut out = Vec::with_capacity(input.len());
    tx.push_chunk(input, &mut out)?;
    tx.finish(&mut out)?;
    Ok(out)
}

/// Pull-based constant-RAM [`ByteRead`] adapter that reads raw chunks from `R` and yields valid
/// UTF-8 chunks via [`ChunkTranscoder`].
#[derive(Debug)]
pub struct TranscodingReader<R> {
    inner: R,
    transcoder: ChunkTranscoder,
    in_buf: Vec<u8>,
    out_buf: Vec<u8>,
    out_pos: usize,
    eof: bool,
    err: Option<IoError>,
}

impl<R: ByteRead> TranscodingReader<R> {
    /// Creates a new [`TranscodingReader`] with a 4 KiB internal input chunk buffer.
    #[must_use]
    pub fn new(inner: R, encoding: TextEncoding) -> Self {
        Self::with_chunk_size(inner, ChunkTranscoder::new(encoding), 4096)
    }

    /// Creates a new [`TranscodingReader`] using a custom [`ChunkTranscoder`] and fixed input
    /// buffer size (clamped to `>= 1`).
    #[must_use]
    pub fn with_chunk_size(inner: R, transcoder: ChunkTranscoder, chunk_size: usize) -> Self {
        let sz = chunk_size.max(1);
        Self {
            inner,
            transcoder,
            in_buf: vec![0u8; sz],
            out_buf: Vec::with_capacity(sz.saturating_mul(2).min(16 * 1024)),
            out_pos: 0,
            eof: false,
            err: None,
        }
    }

    /// Configures error vs replacement-character handling on the underlying [`ChunkTranscoder`].
    #[inline]
    #[must_use]
    pub fn with_policy(mut self, policy: TranscodePolicy) -> Self {
        self.transcoder = self.transcoder.with_policy(policy);
        self
    }

    /// Convenience toggle for [`Self::with_policy`]: `true` replaces invalid sequences with
    /// `U+FFFD` (`EF BF BD`) instead of returning [`IoError::Corrupt`].
    #[inline]
    #[must_use]
    pub fn with_lossy(mut self, lossy: bool) -> Self {
        self.transcoder = self.transcoder.with_lossy(lossy);
        self
    }

    /// Configures whether a leading BOM matching the encoding is stripped (default `true`).
    #[inline]
    #[must_use]
    pub fn with_strip_bom(mut self, strip_bom: bool) -> Self {
        self.transcoder = self.transcoder.with_strip_bom(strip_bom);
        self
    }

    /// Returns the resolved [`TextEncoding`] once detected.
    #[inline]
    #[must_use]
    pub const fn detected_encoding(&self) -> Option<TextEncoding> {
        self.transcoder.detected_encoding()
    }

    /// Consumes this adapter and returns the underlying reader.
    #[inline]
    #[must_use]
    pub fn into_inner(self) -> R {
        self.inner
    }
}

impl<R: ByteRead> ByteRead for TranscodingReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        if let Some(e) = self.err {
            return Err(e);
        }
        if buf.is_empty() {
            return Ok(0);
        }
        loop {
            if self.out_pos < self.out_buf.len() {
                let avail = self.out_buf.len() - self.out_pos;
                let n = avail.min(buf.len());
                buf[..n].copy_from_slice(&self.out_buf[self.out_pos..self.out_pos + n]);
                self.out_pos += n;
                if self.out_pos == self.out_buf.len() {
                    self.out_buf.clear();
                    self.out_pos = 0;
                }
                return Ok(n);
            }
            if self.eof {
                return Ok(0);
            }
            self.out_buf.clear();
            self.out_pos = 0;
            let n = match self.inner.read(&mut self.in_buf) {
                Ok(n) => n,
                Err(e) => {
                    self.err = Some(e);
                    return Err(e);
                }
            };
            let res = if n == 0 {
                self.eof = true;
                self.transcoder.finish(&mut self.out_buf)
            } else {
                self.transcoder
                    .push_chunk(&self.in_buf[..n], &mut self.out_buf)
            };
            if res.is_err() {
                self.out_buf.clear();
                self.out_pos = 0;
                self.err = Some(IoError::Corrupt);
                return Err(IoError::Corrupt);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::string::{String, ToString};

    fn stream_transcode_chunks(
        enc: TextEncoding,
        lossy: bool,
        input: &[u8],
        chunk_size: usize,
    ) -> Result<Vec<u8>, TranscodeError> {
        let mut tx = ChunkTranscoder::new(enc).with_lossy(lossy);
        let mut out = Vec::new();
        for ch in input.chunks(chunk_size) {
            tx.push_chunk(ch, &mut out)?;
        }
        tx.finish(&mut out)?;
        Ok(out)
    }

    fn reader_transcode_chunks(
        enc: TextEncoding,
        lossy: bool,
        input: &[u8],
        in_chunk: usize,
        read_chunk: usize,
    ) -> Result<Vec<u8>, IoError> {
        let tx = ChunkTranscoder::new(enc).with_lossy(lossy);
        let mut r = TranscodingReader::with_chunk_size(input, tx, in_chunk);
        let mut out = Vec::new();
        let mut buf = vec![0u8; read_chunk];
        loop {
            let n = r.read(&mut buf)?;
            if n == 0 {
                break;
            }
            out.extend_from_slice(&buf[..n]);
        }
        Ok(out)
    }

    #[test]
    fn error_source_delegates_io() {
        let io_err = TranscodeError::Io(IoError::UnexpectedEof);
        assert!(core::error::Error::source(&io_err).is_some());
        assert!(core::error::Error::source(&TranscodeError::InvalidUtf8).is_none());
    }

    #[test]
    fn stream_encoding_parse_and_canonical_names() {
        let cases: &[(&str, TextEncoding)] = &[
            ("auto", TextEncoding::Auto),
            ("utf-8", TextEncoding::Utf8),
            ("UTF8", TextEncoding::Utf8),
            (" utf_8 ", TextEncoding::Utf8),
            ("utf-16le", TextEncoding::Utf16Le),
            ("UTF16LE", TextEncoding::Utf16Le),
            ("utf-16-le", TextEncoding::Utf16Le),
            ("utf-16be", TextEncoding::Utf16Be),
            ("utf16be", TextEncoding::Utf16Be),
            ("utf-16-be", TextEncoding::Utf16Be),
            ("utf-32le", TextEncoding::Utf32Le),
            ("utf32le", TextEncoding::Utf32Le),
            ("utf-32-le", TextEncoding::Utf32Le),
            ("utf-32be", TextEncoding::Utf32Be),
            ("utf32be", TextEncoding::Utf32Be),
            ("utf-32-be", TextEncoding::Utf32Be),
            ("latin1", TextEncoding::Latin1),
            ("latin-1", TextEncoding::Latin1),
            ("ISO-8859-1", TextEncoding::Latin1),
            ("iso8859-1", TextEncoding::Latin1),
            ("windows-1252", TextEncoding::Windows1252),
            ("CP1252", TextEncoding::Windows1252),
            ("win1252", TextEncoding::Windows1252),
            ("win-1252", TextEncoding::Windows1252),
        ];
        for &(name, expected) in cases {
            assert_eq!(StreamEncoding::parse(name), Some(expected), "name={name:?}");
            assert_eq!(
                StreamEncoding::parse(expected.canonical_name()),
                Some(expected)
            );
            assert_eq!(expected.to_string(), expected.canonical_name());
        }
        assert_eq!(StreamEncoding::parse(""), None);
        assert_eq!(StreamEncoding::parse("shift-jis"), None);
        assert_eq!(StreamEncoding::parse("utf-16"), None);
    }

    #[test]
    fn latin1_maps_all_256_bytes_across_chunk_boundaries() {
        let all_bytes: Vec<u8> = (0u8..=255).collect();
        let expected: String = all_bytes.iter().map(|&b| char::from(b)).collect();
        for &chunk in &[1usize, 3, 7, 64, 256] {
            let out = stream_transcode_chunks(TextEncoding::Latin1, false, &all_bytes, chunk)
                .expect("latin1 chunked");
            assert_eq!(out, expected.as_bytes(), "chunk={chunk}");
            let r_out =
                reader_transcode_chunks(TextEncoding::Latin1, false, &all_bytes, chunk, chunk)
                    .expect("latin1 reader");
            assert_eq!(r_out, expected.as_bytes(), "reader chunk={chunk}");
        }
    }

    #[test]
    fn windows1252_maps_all_27_whatwg_specials_and_5_c1_bytes() {
        // Explicit verification of all 27 special WHATWG Windows-1252 mappings in 0x80..=0x9F.
        let specials: &[(u8, char)] = &[
            (0x80, '\u{20AC}'), // €
            (0x82, '\u{201A}'), // ‚
            (0x83, '\u{0192}'), // ƒ
            (0x84, '\u{201E}'), // „
            (0x85, '\u{2026}'), // …
            (0x86, '\u{2020}'), // †
            (0x87, '\u{2021}'), // ‡
            (0x88, '\u{02C6}'), // ˆ
            (0x89, '\u{2030}'), // ‰
            (0x8A, '\u{0160}'), // Š
            (0x8B, '\u{2039}'), // ‹
            (0x8C, '\u{0152}'), // Œ
            (0x8E, '\u{017D}'), // Ž
            (0x91, '\u{2018}'), // ‘
            (0x92, '\u{2019}'), // ’
            (0x93, '\u{201C}'), // “
            (0x94, '\u{201D}'), // ”
            (0x95, '\u{2022}'), // •
            (0x96, '\u{2013}'), // –
            (0x97, '\u{2014}'), // —
            (0x98, '\u{02DC}'), // ˜
            (0x99, '\u{2122}'), // ™
            (0x9A, '\u{0161}'), // š
            (0x9B, '\u{203A}'), // ›
            (0x9C, '\u{0153}'), // œ
            (0x9E, '\u{017E}'), // ž
            (0x9F, '\u{0178}'), // Ÿ
        ];
        assert_eq!(specials.len(), 27);
        for &(byte, expected_ch) in specials {
            let out = transcode_all(TextEncoding::Windows1252, &[byte]).unwrap();
            assert_eq!(
                core::str::from_utf8(&out).unwrap(),
                expected_ch.encode_utf8(&mut [0; 4]),
                "cp1252 byte 0x{byte:02X}"
            );
        }
        // The 5 undefined WHATWG Windows-1252 slots map directly to U+0081/8D/8F/90/9D.
        for &c1 in &[0x81u8, 0x8D, 0x8F, 0x90, 0x9D] {
            let out = transcode_all(TextEncoding::Windows1252, &[c1]).unwrap();
            assert_eq!(
                core::str::from_utf8(&out).unwrap(),
                char::from(c1).encode_utf8(&mut [0; 4]),
                "cp1252 C1 byte 0x{c1:02X}"
            );
        }
        // Full 0x00..=0xFF table across 1, 3, 7 byte chunk boundaries.
        let all_bytes: Vec<u8> = (0u8..=255).collect();
        let expected_full = transcode_all(TextEncoding::Windows1252, &all_bytes).unwrap();
        for &chunk in &[1usize, 3, 7] {
            let out = stream_transcode_chunks(TextEncoding::Windows1252, false, &all_bytes, chunk)
                .unwrap();
            assert_eq!(out, expected_full, "cp1252 chunk={chunk}");
            let r_out =
                reader_transcode_chunks(TextEncoding::Windows1252, false, &all_bytes, chunk, chunk)
                    .unwrap();
            assert_eq!(r_out, expected_full, "cp1252 reader chunk={chunk}");
        }
    }

    #[test]
    fn bomless_and_bom_utf16_utf32_across_chunk_boundaries() {
        // Start with U+00FF (`ÿ`), whose UTF-16LE encoding `FF 00` shares byte 0 with the BOM `FF FE`.
        let sample = "\u{00FF}café € 🚀 𝄞 plain ASCII";
        let mut u16le = Vec::new();
        let mut u16be = Vec::new();
        for u in sample.encode_utf16() {
            u16le.extend_from_slice(&u.to_le_bytes());
            u16be.extend_from_slice(&u.to_be_bytes());
        }
        let mut u32le = Vec::new();
        let mut u32be = Vec::new();
        for ch in sample.chars() {
            let cp = ch as u32;
            u32le.extend_from_slice(&cp.to_le_bytes());
            u32be.extend_from_slice(&cp.to_be_bytes());
        }

        let mut u16le_bom = vec![0xFF, 0xFE];
        u16le_bom.extend_from_slice(&u16le);
        let mut u16be_bom = vec![0xFE, 0xFF];
        u16be_bom.extend_from_slice(&u16be);
        let mut u32le_bom = vec![0xFF, 0xFE, 0x00, 0x00];
        u32le_bom.extend_from_slice(&u32le);
        let mut u32be_bom = vec![0x00, 0x00, 0xFE, 0xFF];
        u32be_bom.extend_from_slice(&u32be);

        let cases: &[(&str, TextEncoding, &[u8])] = &[
            ("utf16le-bomless", TextEncoding::Utf16Le, &u16le),
            ("utf16le-bom", TextEncoding::Utf16Le, &u16le_bom),
            ("utf16be-bomless", TextEncoding::Utf16Be, &u16be),
            ("utf16be-bom", TextEncoding::Utf16Be, &u16be_bom),
            ("utf32le-bomless", TextEncoding::Utf32Le, &u32le),
            ("utf32le-bom", TextEncoding::Utf32Le, &u32le_bom),
            ("utf32be-bomless", TextEncoding::Utf32Be, &u32be),
            ("utf32be-bom", TextEncoding::Utf32Be, &u32be_bom),
        ];

        for &(label, enc, bytes) in cases {
            for &chunk in &[1usize, 3, 7] {
                let out = stream_transcode_chunks(enc, false, bytes, chunk).unwrap();
                assert_eq!(out, sample.as_bytes(), "{label} chunk={chunk}");
                let r_out = reader_transcode_chunks(enc, false, bytes, chunk, chunk).unwrap();
                assert_eq!(r_out, sample.as_bytes(), "{label} reader chunk={chunk}");
            }
        }
    }

    #[test]
    fn strict_vs_lossy_utf8_utf16_utf32_and_chunk_boundaries() {
        // 1. Invalid UTF-8: bad byte, overlong 2-byte, truncated 4-byte at EOF.
        let bad_utf8 = b"hi\xFF\xC0\xAFok\xF0\x9F";
        for &chunk in &[1usize, 3, 7] {
            assert!(stream_transcode_chunks(TextEncoding::Utf8, false, bad_utf8, chunk).is_err());
            assert_eq!(
                reader_transcode_chunks(TextEncoding::Utf8, false, bad_utf8, chunk, chunk),
                Err(IoError::Corrupt)
            );
            let lossy = stream_transcode_chunks(TextEncoding::Utf8, true, bad_utf8, chunk).unwrap();
            assert_eq!(
                core::str::from_utf8(&lossy).unwrap(),
                "hi\u{FFFD}\u{FFFD}\u{FFFD}ok\u{FFFD}",
                "utf8 lossy chunk={chunk}"
            );
            let r_lossy =
                reader_transcode_chunks(TextEncoding::Utf8, true, bad_utf8, chunk, chunk).unwrap();
            assert_eq!(r_lossy, lossy, "utf8 reader lossy chunk={chunk}");
        }

        // 2. UTF-16LE/BE lone high surrogate + lone low surrogate + valid pair + trailing odd byte.
        let units: &[u16] = &[
            b'A' as u16,
            0xD800, // lone high surrogate followed by ASCII
            b'B' as u16,
            0xDC00, // lone low surrogate
            0xD83D,
            0xDE80, // valid 🚀
            0xD801, // dangling high surrogate at EOF
        ];
        let mut u16le_bad = Vec::new();
        let mut u16be_bad = Vec::new();
        for &u in units {
            u16le_bad.extend_from_slice(&u.to_le_bytes());
            u16be_bad.extend_from_slice(&u.to_be_bytes());
        }
        // Append one stray byte to also test truncated code unit at EOF.
        u16le_bad.push(0x41);
        u16be_bad.push(0x41);
        let expected_u16_lossy = "A\u{FFFD}B\u{FFFD}\u{1F680}\u{FFFD}\u{FFFD}";

        for (enc, bytes) in [
            (TextEncoding::Utf16Le, u16le_bad.as_slice()),
            (TextEncoding::Utf16Be, u16be_bad.as_slice()),
        ] {
            for &chunk in &[1usize, 3, 7] {
                assert!(stream_transcode_chunks(enc, false, bytes, chunk).is_err());
                let lossy = stream_transcode_chunks(enc, true, bytes, chunk).unwrap();
                assert_eq!(
                    core::str::from_utf8(&lossy).unwrap(),
                    expected_u16_lossy,
                    "{enc:?} lossy chunk={chunk}"
                );
                let r_lossy = reader_transcode_chunks(enc, true, bytes, chunk, chunk).unwrap();
                assert_eq!(r_lossy, lossy, "{enc:?} reader lossy chunk={chunk}");
            }
        }

        // 3. UTF-32LE/BE out-of-range & surrogate codepoints + truncated trailing bytes.
        let cps: &[u32] = &[b'X' as u32, 0xD800, 0x11_0000, 0x1F680, 0xFFFF_FFFF];
        let mut u32le_bad = Vec::new();
        let mut u32be_bad = Vec::new();
        for &cp in cps {
            u32le_bad.extend_from_slice(&cp.to_le_bytes());
            u32be_bad.extend_from_slice(&cp.to_be_bytes());
        }
        u32le_bad.extend_from_slice(&[0x41, 0x00]); // truncated 2-byte tail
        u32be_bad.extend_from_slice(&[0x00, 0x00]);
        let expected_u32_lossy = "X\u{FFFD}\u{FFFD}\u{1F680}\u{FFFD}\u{FFFD}";

        for (enc, bytes) in [
            (TextEncoding::Utf32Le, u32le_bad.as_slice()),
            (TextEncoding::Utf32Be, u32be_bad.as_slice()),
        ] {
            for &chunk in &[1usize, 3, 7] {
                assert!(stream_transcode_chunks(enc, false, bytes, chunk).is_err());
                let lossy = stream_transcode_chunks(enc, true, bytes, chunk).unwrap();
                assert_eq!(
                    core::str::from_utf8(&lossy).unwrap(),
                    expected_u32_lossy,
                    "{enc:?} lossy chunk={chunk}"
                );
                let r_lossy = reader_transcode_chunks(enc, true, bytes, chunk, chunk).unwrap();
                assert_eq!(r_lossy, lossy, "{enc:?} reader lossy chunk={chunk}");
            }
        }

        // Verify `TranscodingReader::new(...).with_lossy(true)` builder ergonomics.
        let mut r = TranscodingReader::new(&b"ok\xFF!"[..], TextEncoding::Utf8).with_lossy(true);
        let mut got = Vec::new();
        let mut tmp = [0u8; 3];
        loop {
            let n = r.read(&mut tmp).unwrap();
            if n == 0 {
                break;
            }
            got.extend_from_slice(&tmp[..n]);
        }
        assert_eq!(core::str::from_utf8(&got).unwrap(), "ok\u{FFFD}!");
    }

    #[test]
    fn transcoding_reader_latches_errors() {
        // 1. Corrupt sequence latches IoError::Corrupt on subsequent reads.
        let mut r = TranscodingReader::new(&b"\xFFvalid"[..], TextEncoding::Utf8);
        let mut buf = [0u8; 16];
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));
        assert_eq!(r.read(&mut buf), Err(IoError::Corrupt));

        // 2. Inner I/O error latches and is returned on subsequent reads without re-reading inner.
        struct FailOnce {
            calls: usize,
        }
        impl ByteRead for FailOnce {
            fn read(&mut self, _buf: &mut [u8]) -> Result<usize, IoError> {
                self.calls += 1;
                if self.calls == 1 {
                    Err(IoError::Other)
                } else {
                    Ok(0)
                }
            }
        }
        let mut r2 = TranscodingReader::new(FailOnce { calls: 0 }, TextEncoding::Utf8);
        assert_eq!(r2.read(&mut buf), Err(IoError::Other));
        assert_eq!(r2.read(&mut buf), Err(IoError::Other));
        assert_eq!(r2.into_inner().calls, 1);
    }
}
