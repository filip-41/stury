//! Minimal `no_std + alloc` protobuf wire-format codec solely for Apache ORC v0.12 metadata
//! (`PostScript`, `Metadata`, `Footer`, `StripeInformation`, `StripeFooter`, `Type`, `Stream`,
//! `ColumnEncoding`, and `ColumnStatistics`).

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;

use crate::model::wire::{PbWireCursor, write_uleb128, zigzag_decode_64, zigzag_encode_64};

use super::OrcError;

/// Maximum permitted protobuf nesting depth while decoding ORC metadata.
const MAX_PB_DEPTH: usize = 32;

/// Maximum permitted `types` entries inside a single ORC `Footer`.
pub(crate) const MAX_ORC_TYPES: usize = 16_384;

/// Maximum permitted `stripes` entries inside a single ORC `Footer`.
pub(crate) const MAX_ORC_STRIPES: usize = 1_048_576;

/// Maximum permitted cumulative `ColumnStatistics` entries across all stripes in `Metadata`.
pub(crate) const MAX_TOTAL_STRIPE_STATS: usize = 65_536;

/// Maximum permitted `streams` or `columns` entries inside a single `StripeFooter`.
pub(crate) const MAX_ORC_STRIPE_ENTRIES: usize = 131_072;

/// ORC compression codec identifier from `orc_proto.CompressionKind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[repr(u8)]
pub enum OrcCodec {
    /// Uncompressed streams.
    #[default]
    None = 0,
    /// Raw RFC 1951 Deflate compression (ORC `ZLIB`).
    Zlib = 1,
    /// Raw Snappy block compression.
    Snappy = 2,
    /// LZO compression (unsupported).
    Lzo = 3,
    /// Raw LZ4 block compression.
    Lz4 = 4,
    /// Zstandard frame compression.
    Zstd = 5,
}

impl OrcCodec {
    /// Parses a wire enum discriminant into [`OrcCodec`].
    #[must_use]
    pub const fn from_u64(v: u64) -> Option<Self> {
        match v {
            0 => Some(Self::None),
            1 => Some(Self::Zlib),
            2 => Some(Self::Snappy),
            3 => Some(Self::Lzo),
            4 => Some(Self::Lz4),
            5 => Some(Self::Zstd),
            _ => Option::None,
        }
    }

    /// Lowercase codec name for display and diagnostics.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Zlib => "zlib",
            Self::Snappy => "snappy",
            Self::Lzo => "lzo",
            Self::Lz4 => "lz4",
            Self::Zstd => "zstd",
        }
    }
}

/// ORC logical type kind from `orc_proto.Type.Kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum OrcTypeKind {
    /// Boolean value (`BOOLEAN`).
    Boolean = 0,
    /// Signed 8-bit integer (`BYTE`/`TINYINT`).
    Byte = 1,
    /// Signed 16-bit integer (`SHORT`/`SMALLINT`).
    Short = 2,
    /// Signed 32-bit integer (`INT`).
    Int = 3,
    /// Signed 64-bit integer (`LONG`/`BIGINT`).
    Long = 4,
    /// IEEE-754 32-bit float (`FLOAT`).
    Float = 5,
    /// IEEE-754 64-bit float (`DOUBLE`).
    Double = 6,
    /// UTF-8 string (`STRING`).
    String = 7,
    /// Arbitrary binary bytes (`BINARY`).
    Binary = 8,
    /// Naive timestamp (`TIMESTAMP`).
    Timestamp = 9,
    /// Variable-length list (`LIST`).
    List = 10,
    /// Key-value map (`MAP`).
    Map = 11,
    /// Named struct (`STRUCT`).
    Struct = 12,
    /// Tagged union (`UNION`).
    Union = 13,
    /// Fixed-point decimal (`DECIMAL`).
    Decimal = 14,
    /// Days since Unix epoch (`DATE`).
    Date = 15,
    /// Length-bounded UTF-8 string (`VARCHAR`).
    Varchar = 16,
    /// Fixed-width padded UTF-8 string (`CHAR`).
    Char = 17,
    /// UTC instant timestamp (`TIMESTAMP_INSTANT`).
    TimestampInstant = 18,
}

impl OrcTypeKind {
    /// Parses a wire enum discriminant into [`OrcTypeKind`].
    #[must_use]
    pub const fn from_u64(v: u64) -> Option<Self> {
        match v {
            0 => Some(Self::Boolean),
            1 => Some(Self::Byte),
            2 => Some(Self::Short),
            3 => Some(Self::Int),
            4 => Some(Self::Long),
            5 => Some(Self::Float),
            6 => Some(Self::Double),
            7 => Some(Self::String),
            8 => Some(Self::Binary),
            9 => Some(Self::Timestamp),
            10 => Some(Self::List),
            11 => Some(Self::Map),
            12 => Some(Self::Struct),
            13 => Some(Self::Union),
            14 => Some(Self::Decimal),
            15 => Some(Self::Date),
            16 => Some(Self::Varchar),
            17 => Some(Self::Char),
            18 => Some(Self::TimestampInstant),
            _ => None,
        }
    }
}

/// ORC stripe stream kind from `orc_proto.Stream.Kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub(crate) enum StreamKind {
    Present = 0,
    Data = 1,
    Length = 2,
    DictionaryData = 3,
    DictionaryCount = 4,
    Secondary = 5,
    RowIndex = 6,
    BloomFilter = 7,
    BloomFilterUtf8 = 8,
    EncryptedIndex = 9,
    EncryptedData = 10,
}

impl StreamKind {
    const fn from_u64(v: u64) -> Option<Self> {
        match v {
            0 => Some(Self::Present),
            1 => Some(Self::Data),
            2 => Some(Self::Length),
            3 => Some(Self::DictionaryData),
            4 => Some(Self::DictionaryCount),
            5 => Some(Self::Secondary),
            6 => Some(Self::RowIndex),
            7 => Some(Self::BloomFilter),
            8 => Some(Self::BloomFilterUtf8),
            9 => Some(Self::EncryptedIndex),
            10 => Some(Self::EncryptedData),
            _ => None,
        }
    }
}

/// ORC column encoding kind from `orc_proto.ColumnEncoding.Kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub(crate) enum ColumnEncodingKind {
    Direct = 0,
    Dictionary = 1,
    DirectV2 = 2,
    DictionaryV2 = 3,
}

impl ColumnEncodingKind {
    const fn from_u64(v: u64) -> Option<Self> {
        match v {
            0 => Some(Self::Direct),
            1 => Some(Self::Dictionary),
            2 => Some(Self::DirectV2),
            3 => Some(Self::DictionaryV2),
            _ => None,
        }
    }
}

/// Parsed ORC `PostScript` message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrcPostScript {
    /// Compressed byte length of the `Footer` section.
    pub footer_length: u64,
    /// Compression codec used across metadata and stripe streams.
    pub compression: OrcCodec,
    /// Maximum uncompressed chunk size per compressed block.
    pub compression_block_size: u64,
    /// Format version tuple (e.g. `[0, 12]`).
    pub version: Vec<u32>,
    /// Compressed byte length of the `Metadata` (per-stripe statistics) section.
    pub metadata_length: u64,
    /// Writer software version tag.
    pub writer_version: u32,
    /// Optional encrypted stripe statistics length.
    pub stripe_statistics_length: u64,
    /// Trailing magic identifier (must equal `"ORC"`).
    pub magic: String,
}

/// Parsed ORC `StripeInformation` message.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OrcStripeInfo {
    /// Byte offset of the stripe start within the file.
    pub offset: u64,
    /// Byte length of the stripe index streams.
    pub index_length: u64,
    /// Byte length of the stripe data streams.
    pub data_length: u64,
    /// Byte length of the stripe footer message.
    pub footer_length: u64,
    /// Number of rows stored in this stripe.
    pub number_of_rows: u64,
}

/// Parsed ORC `Type` node inside `Footer.types`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrcType {
    /// Logical/physical kind of this schema node.
    pub kind: OrcTypeKind,
    /// Child schema node indices into `Footer.types`.
    pub subtypes: Vec<u32>,
    /// Field names for `STRUCT` nodes (parallel to `subtypes`).
    pub field_names: Vec<String>,
    /// Maximum length for `VARCHAR`/`CHAR` types.
    pub maximum_length: Option<u32>,
    /// Precision for `DECIMAL` types.
    pub precision: Option<u32>,
    /// Scale for `DECIMAL` types.
    pub scale: Option<u32>,
}

/// Parsed ORC `Stream` entry inside `StripeFooter.streams`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct OrcStream {
    pub kind: StreamKind,
    pub column: u32,
    pub length: u64,
}

/// Parsed ORC `ColumnEncoding` entry inside `StripeFooter.columns`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct OrcColumnEncoding {
    pub kind: ColumnEncodingKind,
    pub dictionary_size: u32,
}

/// Parsed ORC `StripeFooter` message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct OrcStripeFooter {
    pub streams: Vec<OrcStream>,
    pub columns: Vec<OrcColumnEncoding>,
    pub writer_timezone: Option<String>,
}

/// Integer column statistics.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct OrcIntStats {
    /// Minimum observed integer value.
    pub minimum: Option<i64>,
    /// Maximum observed integer value.
    pub maximum: Option<i64>,
    /// Optional sum of values (when overflow-free).
    pub sum: Option<i64>,
}

/// Double/Float column statistics.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct OrcDoubleStats {
    /// Minimum observed non-`NaN` value.
    pub minimum: Option<f64>,
    /// Maximum observed non-`NaN` value.
    pub maximum: Option<f64>,
    /// Optional sum of values.
    pub sum: Option<f64>,
}

/// String/Varchar/Char column statistics.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OrcStringStats {
    /// Minimum observed string value.
    pub minimum: Option<String>,
    /// Maximum observed string value.
    pub maximum: Option<String>,
    /// Total byte length across all non-null strings.
    pub sum: Option<i64>,
    /// Optional truncated lower bound.
    pub lower_bound: Option<String>,
    /// Optional truncated upper bound.
    pub upper_bound: Option<String>,
}

/// Date column statistics (days since 1970-01-01).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct OrcDateStats {
    /// Minimum observed date value.
    pub minimum: Option<i32>,
    /// Maximum observed date value.
    pub maximum: Option<i32>,
}

/// Decimal column statistics stored as decimal strings.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OrcDecimalStats {
    /// Minimum observed decimal string.
    pub minimum: Option<String>,
    /// Maximum observed decimal string.
    pub maximum: Option<String>,
    /// Optional sum decimal string.
    pub sum: Option<String>,
}

/// Timestamp column statistics (milliseconds since 1970-01-01, UTC variants in UTC epoch ms).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct OrcTimestampStats {
    /// Minimum observed local timestamp in ms.
    pub minimum: Option<i64>,
    /// Maximum observed local timestamp in ms.
    pub maximum: Option<i64>,
    /// Minimum observed UTC timestamp in ms.
    pub minimum_utc: Option<i64>,
    /// Maximum observed UTC timestamp in ms.
    pub maximum_utc: Option<i64>,
}

/// Boolean column statistics.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct OrcBucketStats {
    /// Number of `true` values observed.
    pub true_count: Option<u64>,
}

/// Per-column statistics message (`orc_proto.ColumnStatistics`).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct OrcColumnStats {
    /// Count of non-null values.
    pub number_of_values: Option<u64>,
    /// Integer statistics, if applicable.
    pub int_stats: Option<OrcIntStats>,
    /// Floating-point statistics, if applicable.
    pub double_stats: Option<OrcDoubleStats>,
    /// String statistics, if applicable.
    pub string_stats: Option<OrcStringStats>,
    /// Boolean bucket statistics, if applicable.
    pub bucket_stats: Option<OrcBucketStats>,
    /// Decimal statistics, if applicable.
    pub decimal_stats: Option<OrcDecimalStats>,
    /// Date statistics, if applicable.
    pub date_stats: Option<OrcDateStats>,
    /// Total byte length for binary columns.
    pub binary_sum: Option<i64>,
    /// Timestamp statistics, if applicable.
    pub timestamp_stats: Option<OrcTimestampStats>,
    /// `true` when at least one null value exists in this column scope.
    pub has_null: Option<bool>,
}

/// Parsed ORC `Footer` message.
#[derive(Debug, Clone, PartialEq)]
pub struct OrcFooter {
    /// File header byte length (3 bytes for `"ORC"`).
    pub header_length: u64,
    /// Total byte length of all stripe contents.
    pub content_length: u64,
    /// Stripe directory entries.
    pub stripes: Vec<OrcStripeInfo>,
    /// Flattened schema type tree (root at index `0`).
    pub types: Vec<OrcType>,
    /// Total row count across all stripes.
    pub number_of_rows: u64,
    /// File-level column statistics indexed by `type_id`.
    pub statistics: Vec<OrcColumnStats>,
    /// Number of rows per row-index entry.
    pub row_index_stride: u32,
    /// Writer identifier.
    pub writer: u32,
}

/// Parsed ORC `Metadata` message (per-stripe column statistics).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct OrcMetadata {
    /// Per-stripe vectors of column statistics indexed by `[stripe_idx][type_id]`.
    pub stripe_stats: Vec<Vec<OrcColumnStats>>,
}

#[inline]
const fn zigzag_decode_i32(n: u64) -> Option<i32> {
    let v = zigzag_decode_64(n);
    if v >= i32::MIN as i64 && v <= i32::MAX as i64 {
        Some(v as i32)
    } else {
        None
    }
}

struct PbReader<'a>(PbWireCursor<'a>);

impl<'a> PbReader<'a> {
    const fn new(data: &'a [u8]) -> Self {
        Self(PbWireCursor::new(data))
    }

    #[inline]
    fn is_eof(&self) -> bool {
        self.0.is_eof()
    }

    #[inline]
    fn read_varint(&mut self) -> Result<u64, OrcError> {
        self.0
            .read_varint()
            .ok_or(OrcError::Corrupt("invalid or truncated protobuf varint"))
    }

    #[inline]
    fn read_tag(&mut self) -> Result<(u32, u8), OrcError> {
        self.0
            .read_tag()
            .ok_or(OrcError::Corrupt("invalid protobuf tag"))
    }

    #[inline]
    fn read_bytes(&mut self) -> Result<&'a [u8], OrcError> {
        self.0
            .read_len_bytes()
            .ok_or(OrcError::Corrupt("truncated protobuf bytes"))
    }

    #[inline]
    fn read_string(&mut self) -> Result<String, OrcError> {
        let b = self.read_bytes()?;
        core::str::from_utf8(b)
            .map(String::from)
            .map_err(|_| OrcError::Corrupt("invalid UTF-8 in protobuf string"))
    }

    #[inline]
    fn read_f64(&mut self) -> Result<f64, OrcError> {
        self.0
            .read_fixed64()
            .map(f64::from_bits)
            .ok_or(OrcError::Corrupt("truncated protobuf fixed64"))
    }

    fn read_packed_u32(
        &mut self,
        wire: u8,
        out: &mut Vec<u32>,
        cap: usize,
    ) -> Result<(), OrcError> {
        match wire {
            0 => {
                if out.len() >= cap {
                    return Err(OrcError::Corrupt("ORC metadata list exceeds limit"));
                }
                let v = u32::try_from(self.read_varint()?)
                    .map_err(|_| OrcError::Corrupt("protobuf uint32 overflow"))?;
                out.push(v);
                Ok(())
            }
            2 => {
                let mut sr = PbReader::new(self.read_bytes()?);
                while !sr.is_eof() {
                    if out.len() >= cap {
                        return Err(OrcError::Corrupt("ORC metadata list exceeds limit"));
                    }
                    let v = u32::try_from(sr.read_varint()?)
                        .map_err(|_| OrcError::Corrupt("protobuf uint32 overflow"))?;
                    out.push(v);
                }
                Ok(())
            }
            _ => Err(OrcError::Corrupt(
                "unexpected protobuf wire type for uint32",
            )),
        }
    }

    fn read_packed_u64(
        &mut self,
        wire: u8,
        out: &mut Vec<u64>,
        cap: usize,
    ) -> Result<(), OrcError> {
        match wire {
            0 => {
                if out.len() >= cap {
                    return Err(OrcError::Corrupt("ORC metadata list exceeds limit"));
                }
                out.push(self.read_varint()?);
                Ok(())
            }
            2 => {
                let mut sr = PbReader::new(self.read_bytes()?);
                while !sr.is_eof() {
                    if out.len() >= cap {
                        return Err(OrcError::Corrupt("ORC metadata list exceeds limit"));
                    }
                    out.push(sr.read_varint()?);
                }
                Ok(())
            }
            _ => Err(OrcError::Corrupt(
                "unexpected protobuf wire type for uint64",
            )),
        }
    }

    #[inline]
    fn skip_field(&mut self, wire: u8, field: u32) -> Result<(), OrcError> {
        self.0
            .skip_field(wire, field, MAX_PB_DEPTH)
            .ok_or(OrcError::Corrupt("invalid or truncated protobuf field"))
    }

    #[inline]
    fn expect_wire(wire: u8, want: u8) -> Result<(), OrcError> {
        if wire == want {
            Ok(())
        } else {
            Err(OrcError::Corrupt("unexpected protobuf wire type"))
        }
    }
}

macro_rules! pb_decode {
    ($bytes:expr, |$r:ident| { $($field:pat => $wire:expr => $body:expr),+ $(,)? }) => {{
        let mut $r = PbReader::new($bytes);
        while !$r.is_eof() {
            let (field, wire) = $r.read_tag()?;
            match field {
                $($field => {
                    PbReader::expect_wire(wire, $wire)?;
                    $body
                })+
                _ => $r.skip_field(wire, field)?,
            }
        }
    }};
}

pub(crate) struct PbWriter {
    pub(crate) buf: Vec<u8>,
}

impl PbWriter {
    pub(crate) const fn new() -> Self {
        Self { buf: Vec::new() }
    }

    #[inline]
    pub(crate) fn write_varint(&mut self, v: u64) {
        write_uleb128(&mut self.buf, v);
    }

    #[inline]
    fn write_tag(&mut self, field: u32, wire: u8) {
        self.write_varint((u64::from(field) << 3) | u64::from(wire));
    }

    pub(crate) fn write_u64(&mut self, field: u32, v: u64) {
        self.write_tag(field, 0);
        self.write_varint(v);
    }

    pub(crate) fn write_u32(&mut self, field: u32, v: u32) {
        self.write_u64(field, u64::from(v));
    }

    pub(crate) fn write_bool(&mut self, field: u32, v: bool) {
        self.write_u64(field, u64::from(v));
    }

    pub(crate) fn write_sint64(&mut self, field: u32, v: i64) {
        self.write_u64(field, zigzag_encode_64(v));
    }

    pub(crate) fn write_sint32(&mut self, field: u32, v: i32) {
        self.write_sint64(field, i64::from(v));
    }

    pub(crate) fn write_f64(&mut self, field: u32, v: f64) {
        self.write_tag(field, 1);
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub(crate) fn write_bytes(&mut self, field: u32, b: &[u8]) {
        self.write_tag(field, 2);
        self.write_varint(b.len() as u64);
        self.buf.extend_from_slice(b);
    }

    pub(crate) fn write_string(&mut self, field: u32, s: &str) {
        self.write_bytes(field, s.as_bytes());
    }

    pub(crate) fn write_msg(&mut self, field: u32, f: impl FnOnce(&mut PbWriter)) {
        let mut sub = PbWriter::new();
        f(&mut sub);
        self.write_bytes(field, &sub.buf);
    }

    pub(crate) fn write_packed_u32(&mut self, field: u32, vals: &[u32]) {
        if vals.is_empty() {
            return;
        }
        self.write_msg(field, |w| {
            for &v in vals {
                w.write_varint(u64::from(v));
            }
        });
    }

    pub(crate) fn write_packed_u64(&mut self, field: u32, vals: &[u64]) {
        if vals.is_empty() {
            return;
        }
        self.write_msg(field, |w| {
            for &v in vals {
                w.write_varint(v);
            }
        });
    }
}

pub(crate) fn decode_postscript(bytes: &[u8]) -> Result<OrcPostScript, OrcError> {
    let mut r = PbReader::new(bytes);
    let mut ps = OrcPostScript {
        footer_length: 0,
        compression: OrcCodec::None,
        compression_block_size: 256 * 1024,
        version: Vec::new(),
        metadata_length: 0,
        writer_version: 0,
        stripe_statistics_length: 0,
        magic: String::new(),
    };
    while !r.is_eof() {
        let (field, wire) = r.read_tag()?;
        match field {
            1 => {
                PbReader::expect_wire(wire, 0)?;
                ps.footer_length = r.read_varint()?;
            }
            2 => {
                PbReader::expect_wire(wire, 0)?;
                let c = r.read_varint()?;
                ps.compression = OrcCodec::from_u64(c)
                    .ok_or(OrcError::Unsupported("unknown ORC compression codec"))?;
            }
            3 => {
                PbReader::expect_wire(wire, 0)?;
                ps.compression_block_size = r.read_varint()?;
            }
            4 => r.read_packed_u32(wire, &mut ps.version, 16)?,
            5 => {
                PbReader::expect_wire(wire, 0)?;
                ps.metadata_length = r.read_varint()?;
            }
            6 => {
                PbReader::expect_wire(wire, 0)?;
                ps.writer_version = u32::try_from(r.read_varint()?)
                    .map_err(|_| OrcError::Corrupt("writer_version overflow"))?;
            }
            7 => {
                PbReader::expect_wire(wire, 0)?;
                ps.stripe_statistics_length = r.read_varint()?;
            }
            8000 => {
                PbReader::expect_wire(wire, 2)?;
                ps.magic = r.read_string()?;
            }
            _ => r.skip_field(wire, field)?,
        }
    }
    if ps.magic != "ORC" {
        return Err(OrcError::Corrupt("invalid ORC PostScript magic"));
    }
    Ok(ps)
}

pub(crate) fn encode_postscript(ps: &OrcPostScript) -> Vec<u8> {
    let mut w = PbWriter::new();
    w.write_u64(1, ps.footer_length);
    w.write_u64(2, ps.compression as u64);
    w.write_u64(3, ps.compression_block_size);
    w.write_packed_u32(4, &ps.version);
    w.write_u64(5, ps.metadata_length);
    if ps.writer_version != 0 {
        w.write_u32(6, ps.writer_version);
    }
    if ps.stripe_statistics_length != 0 {
        w.write_u64(7, ps.stripe_statistics_length);
    }
    w.write_string(8000, "ORC");
    w.buf
}

fn decode_stripe_info(bytes: &[u8]) -> Result<OrcStripeInfo, OrcError> {
    let mut s = OrcStripeInfo {
        offset: 0,
        index_length: 0,
        data_length: 0,
        footer_length: 0,
        number_of_rows: 0,
    };
    pb_decode!(bytes, |r| {
        1 => 0 => s.offset = r.read_varint()?,
        2 => 0 => s.index_length = r.read_varint()?,
        3 => 0 => s.data_length = r.read_varint()?,
        4 => 0 => s.footer_length = r.read_varint()?,
        5 => 0 => s.number_of_rows = r.read_varint()?,
    });
    Ok(s)
}

fn encode_stripe_info(w: &mut PbWriter, s: &OrcStripeInfo) {
    w.write_u64(1, s.offset);
    w.write_u64(2, s.index_length);
    w.write_u64(3, s.data_length);
    w.write_u64(4, s.footer_length);
    w.write_u64(5, s.number_of_rows);
}

fn decode_type(bytes: &[u8]) -> Result<OrcType, OrcError> {
    let mut r = PbReader::new(bytes);
    let mut kind = None;
    let mut subtypes = Vec::new();
    let mut field_names = Vec::new();
    let mut maximum_length = None;
    let mut precision = None;
    let mut scale = None;
    while !r.is_eof() {
        let (field, wire) = r.read_tag()?;
        match field {
            1 => {
                PbReader::expect_wire(wire, 0)?;
                kind = Some(
                    OrcTypeKind::from_u64(r.read_varint()?)
                        .ok_or(OrcError::Unsupported("unknown ORC type kind"))?,
                );
            }
            2 => r.read_packed_u32(wire, &mut subtypes, MAX_ORC_TYPES)?,
            3 => {
                PbReader::expect_wire(wire, 2)?;
                if field_names.len() >= MAX_ORC_TYPES {
                    return Err(OrcError::Corrupt("ORC struct field count exceeds limit"));
                }
                field_names.push(r.read_string()?);
            }
            4 => {
                PbReader::expect_wire(wire, 0)?;
                maximum_length = Some(
                    u32::try_from(r.read_varint()?)
                        .map_err(|_| OrcError::Corrupt("maximum_length overflow"))?,
                );
            }
            5 => {
                PbReader::expect_wire(wire, 0)?;
                precision = Some(
                    u32::try_from(r.read_varint()?)
                        .map_err(|_| OrcError::Corrupt("decimal precision overflow"))?,
                );
            }
            6 => {
                PbReader::expect_wire(wire, 0)?;
                scale = Some(
                    u32::try_from(r.read_varint()?)
                        .map_err(|_| OrcError::Corrupt("decimal scale overflow"))?,
                );
            }
            _ => r.skip_field(wire, field)?,
        }
    }
    let kind = kind.ok_or(OrcError::Corrupt("ORC Type missing kind"))?;
    Ok(OrcType {
        kind,
        subtypes,
        field_names,
        maximum_length,
        precision,
        scale,
    })
}

fn encode_type(w: &mut PbWriter, t: &OrcType) {
    w.write_u64(1, t.kind as u64);
    w.write_packed_u32(2, &t.subtypes);
    for name in &t.field_names {
        w.write_string(3, name);
    }
    if let Some(m) = t.maximum_length {
        w.write_u32(4, m);
    }
    if let Some(p) = t.precision {
        w.write_u32(5, p);
    }
    if let Some(s) = t.scale {
        w.write_u32(6, s);
    }
}

fn decode_int_stats(bytes: &[u8]) -> Result<OrcIntStats, OrcError> {
    let mut s = OrcIntStats::default();
    pb_decode!(bytes, |r| {
        1 => 0 => s.minimum = Some(zigzag_decode_64(r.read_varint()?)),
        2 => 0 => s.maximum = Some(zigzag_decode_64(r.read_varint()?)),
        3 => 0 => s.sum = Some(zigzag_decode_64(r.read_varint()?)),
    });
    Ok(s)
}

fn decode_double_stats(bytes: &[u8]) -> Result<OrcDoubleStats, OrcError> {
    let mut s = OrcDoubleStats::default();
    pb_decode!(bytes, |r| {
        1 => 1 => s.minimum = Some(r.read_f64()?),
        2 => 1 => s.maximum = Some(r.read_f64()?),
        3 => 1 => s.sum = Some(r.read_f64()?),
    });
    Ok(s)
}

fn decode_string_stats(bytes: &[u8]) -> Result<OrcStringStats, OrcError> {
    let mut s = OrcStringStats::default();
    pb_decode!(bytes, |r| {
        1 => 2 => s.minimum = Some(r.read_string()?),
        2 => 2 => s.maximum = Some(r.read_string()?),
        3 => 0 => s.sum = Some(zigzag_decode_64(r.read_varint()?)),
        4 => 2 => s.lower_bound = Some(r.read_string()?),
        5 => 2 => s.upper_bound = Some(r.read_string()?),
    });
    Ok(s)
}

fn decode_bucket_stats(bytes: &[u8]) -> Result<OrcBucketStats, OrcError> {
    let mut r = PbReader::new(bytes);
    let mut counts = Vec::new();
    while !r.is_eof() {
        let (field, wire) = r.read_tag()?;
        if field == 1 {
            r.read_packed_u64(wire, &mut counts, 16)?;
        } else {
            r.skip_field(wire, field)?;
        }
    }
    Ok(OrcBucketStats {
        true_count: counts.first().copied(),
    })
}

fn decode_decimal_stats(bytes: &[u8]) -> Result<OrcDecimalStats, OrcError> {
    let mut s = OrcDecimalStats::default();
    pb_decode!(bytes, |r| {
        1 => 2 => s.minimum = Some(r.read_string()?),
        2 => 2 => s.maximum = Some(r.read_string()?),
        3 => 2 => s.sum = Some(r.read_string()?),
    });
    Ok(s)
}

fn decode_date_stats(bytes: &[u8]) -> Result<OrcDateStats, OrcError> {
    let mut s = OrcDateStats::default();
    pb_decode!(bytes, |r| {
        1 => 0 => s.minimum = zigzag_decode_i32(r.read_varint()?),
        2 => 0 => s.maximum = zigzag_decode_i32(r.read_varint()?),
    });
    Ok(s)
}

fn decode_binary_sum(bytes: &[u8]) -> Result<Option<i64>, OrcError> {
    let mut sum = None;
    pb_decode!(bytes, |r| {
        1 => 0 => sum = Some(zigzag_decode_64(r.read_varint()?)),
    });
    Ok(sum)
}

fn decode_timestamp_stats(bytes: &[u8]) -> Result<OrcTimestampStats, OrcError> {
    let mut s = OrcTimestampStats::default();
    pb_decode!(bytes, |r| {
        1 => 0 => s.minimum = Some(zigzag_decode_64(r.read_varint()?)),
        2 => 0 => s.maximum = Some(zigzag_decode_64(r.read_varint()?)),
        3 => 0 => s.minimum_utc = Some(zigzag_decode_64(r.read_varint()?)),
        4 => 0 => s.maximum_utc = Some(zigzag_decode_64(r.read_varint()?)),
    });
    Ok(s)
}

fn decode_column_stats(bytes: &[u8], depth: usize) -> Result<OrcColumnStats, OrcError> {
    if depth > MAX_PB_DEPTH {
        return Err(OrcError::Corrupt("ORC protobuf nesting exceeds limit"));
    }
    let mut s = OrcColumnStats::default();
    pb_decode!(bytes, |r| {
        1 => 0 => s.number_of_values = Some(r.read_varint()?),
        2 => 2 => s.int_stats = Some(decode_int_stats(r.read_bytes()?)?),
        3 => 2 => s.double_stats = Some(decode_double_stats(r.read_bytes()?)?),
        4 => 2 => s.string_stats = Some(decode_string_stats(r.read_bytes()?)?),
        5 => 2 => s.bucket_stats = Some(decode_bucket_stats(r.read_bytes()?)?),
        6 => 2 => s.decimal_stats = Some(decode_decimal_stats(r.read_bytes()?)?),
        7 => 2 => s.date_stats = Some(decode_date_stats(r.read_bytes()?)?),
        8 => 2 => s.binary_sum = decode_binary_sum(r.read_bytes()?)?,
        9 => 2 => s.timestamp_stats = Some(decode_timestamp_stats(r.read_bytes()?)?),
        10 => 0 => s.has_null = Some(r.read_varint()? != 0),
    });
    Ok(s)
}

fn encode_column_stats(w: &mut PbWriter, s: &OrcColumnStats) {
    if let Some(nv) = s.number_of_values {
        w.write_u64(1, nv);
    }
    if let Some(i) = s.int_stats {
        w.write_msg(2, |sw| {
            if let Some(v) = i.minimum {
                sw.write_sint64(1, v);
            }
            if let Some(v) = i.maximum {
                sw.write_sint64(2, v);
            }
            if let Some(v) = i.sum {
                sw.write_sint64(3, v);
            }
        });
    }
    if let Some(d) = s.double_stats {
        w.write_msg(3, |sw| {
            if let Some(v) = d.minimum {
                sw.write_f64(1, v);
            }
            if let Some(v) = d.maximum {
                sw.write_f64(2, v);
            }
            if let Some(v) = d.sum {
                sw.write_f64(3, v);
            }
        });
    }
    if let Some(ref st) = s.string_stats {
        w.write_msg(4, |sw| {
            if let Some(ref v) = st.minimum {
                sw.write_string(1, v);
            }
            if let Some(ref v) = st.maximum {
                sw.write_string(2, v);
            }
            if let Some(v) = st.sum {
                sw.write_sint64(3, v);
            }
            if let Some(ref v) = st.lower_bound {
                sw.write_string(4, v);
            }
            if let Some(ref v) = st.upper_bound {
                sw.write_string(5, v);
            }
        });
    }
    if let Some(b) = s.bucket_stats
        && let Some(tc) = b.true_count
    {
        w.write_msg(5, |sw| {
            sw.write_packed_u64(1, &[tc]);
        });
    }
    if let Some(ref dec) = s.decimal_stats {
        w.write_msg(6, |sw| {
            if let Some(ref v) = dec.minimum {
                sw.write_string(1, v);
            }
            if let Some(ref v) = dec.maximum {
                sw.write_string(2, v);
            }
            if let Some(ref v) = dec.sum {
                sw.write_string(3, v);
            }
        });
    }
    if let Some(dt) = s.date_stats {
        w.write_msg(7, |sw| {
            if let Some(v) = dt.minimum {
                sw.write_sint32(1, v);
            }
            if let Some(v) = dt.maximum {
                sw.write_sint32(2, v);
            }
        });
    }
    if let Some(bs) = s.binary_sum {
        w.write_msg(8, |sw| {
            sw.write_sint64(1, bs);
        });
    }
    if let Some(ts) = s.timestamp_stats {
        w.write_msg(9, |sw| {
            if let Some(v) = ts.minimum {
                sw.write_sint64(1, v);
            }
            if let Some(v) = ts.maximum {
                sw.write_sint64(2, v);
            }
            if let Some(v) = ts.minimum_utc {
                sw.write_sint64(3, v);
            }
            if let Some(v) = ts.maximum_utc {
                sw.write_sint64(4, v);
            }
        });
    }
    if let Some(hn) = s.has_null {
        w.write_bool(10, hn);
    }
}

pub(crate) fn decode_footer(bytes: &[u8]) -> Result<OrcFooter, OrcError> {
    let mut r = PbReader::new(bytes);
    let mut f = OrcFooter {
        header_length: 0,
        content_length: 0,
        stripes: Vec::new(),
        types: Vec::new(),
        number_of_rows: 0,
        statistics: Vec::new(),
        row_index_stride: 0,
        writer: 0,
    };
    while !r.is_eof() {
        let (field, wire) = r.read_tag()?;
        match field {
            1 => {
                PbReader::expect_wire(wire, 0)?;
                f.header_length = r.read_varint()?;
            }
            2 => {
                PbReader::expect_wire(wire, 0)?;
                f.content_length = r.read_varint()?;
            }
            3 => {
                PbReader::expect_wire(wire, 2)?;
                if f.stripes.len() >= MAX_ORC_STRIPES {
                    return Err(OrcError::Corrupt("ORC stripe count exceeds limit"));
                }
                f.stripes.push(decode_stripe_info(r.read_bytes()?)?);
            }
            4 => {
                PbReader::expect_wire(wire, 2)?;
                if f.types.len() >= MAX_ORC_TYPES {
                    return Err(OrcError::Corrupt("ORC type count exceeds limit"));
                }
                f.types.push(decode_type(r.read_bytes()?)?);
            }
            5 => {
                PbReader::expect_wire(wire, 2)?;
                let _ = r.read_bytes()?;
            }
            6 => {
                PbReader::expect_wire(wire, 0)?;
                f.number_of_rows = r.read_varint()?;
            }
            7 => {
                PbReader::expect_wire(wire, 2)?;
                if f.statistics.len() >= MAX_ORC_TYPES {
                    return Err(OrcError::Corrupt("ORC footer stats count exceeds limit"));
                }
                f.statistics.push(decode_column_stats(r.read_bytes()?, 1)?);
            }
            8 => {
                PbReader::expect_wire(wire, 0)?;
                f.row_index_stride = u32::try_from(r.read_varint()?)
                    .map_err(|_| OrcError::Corrupt("row_index_stride overflow"))?;
            }
            9 => {
                PbReader::expect_wire(wire, 0)?;
                f.writer = u32::try_from(r.read_varint()?)
                    .map_err(|_| OrcError::Corrupt("writer overflow"))?;
            }
            _ => r.skip_field(wire, field)?,
        }
    }
    Ok(f)
}

pub(crate) fn encode_footer(f: &OrcFooter) -> Vec<u8> {
    let mut w = PbWriter::new();
    w.write_u64(1, f.header_length);
    w.write_u64(2, f.content_length);
    for s in &f.stripes {
        w.write_msg(3, |sw| encode_stripe_info(sw, s));
    }
    for t in &f.types {
        w.write_msg(4, |sw| encode_type(sw, t));
    }
    w.write_u64(6, f.number_of_rows);
    for st in &f.statistics {
        w.write_msg(7, |sw| encode_column_stats(sw, st));
    }
    if f.row_index_stride != 0 {
        w.write_u32(8, f.row_index_stride);
    }
    if f.writer != 0 {
        w.write_u32(9, f.writer);
    }
    w.buf
}

#[cfg(test)]
pub(crate) fn decode_metadata(bytes: &[u8]) -> Result<OrcMetadata, OrcError> {
    decode_metadata_bounded(bytes, MAX_ORC_STRIPES, MAX_ORC_TYPES)
}

pub(crate) fn decode_metadata_bounded(
    bytes: &[u8],
    max_stripes: usize,
    max_cols: usize,
) -> Result<OrcMetadata, OrcError> {
    let mut r = PbReader::new(bytes);
    let mut meta = OrcMetadata::default();
    let mut total_stats = 0usize;
    while !r.is_eof() {
        let (field, wire) = r.read_tag()?;
        if field == 1 {
            PbReader::expect_wire(wire, 2)?;
            if meta.stripe_stats.len() >= max_stripes {
                return Err(OrcError::Corrupt("ORC stripe metadata exceeds limit"));
            }
            let sb = r.read_bytes()?;
            let mut sr = PbReader::new(sb);
            let mut cols = Vec::new();
            while !sr.is_eof() {
                let (sf, sw) = sr.read_tag()?;
                if sf == 1 {
                    PbReader::expect_wire(sw, 2)?;
                    // Stripe stats are strictly optional for pruning: stop accumulating beyond
                    // `MAX_TOTAL_STRIPE_STATS` instead of rejecting wide warehouse tables.
                    if total_stats >= MAX_TOTAL_STRIPE_STATS {
                        return Ok(meta);
                    }
                    if cols.len() >= max_cols {
                        return Err(OrcError::Corrupt("ORC stripe column stats exceeds limit"));
                    }
                    total_stats += 1;
                    cols.push(decode_column_stats(sr.read_bytes()?, 1)?);
                } else {
                    sr.skip_field(sw, sf)?;
                }
            }
            meta.stripe_stats.push(cols);
        } else {
            r.skip_field(wire, field)?;
        }
    }
    Ok(meta)
}

pub(crate) fn encode_metadata(meta: &OrcMetadata) -> Vec<u8> {
    let mut w = PbWriter::new();
    for cols in &meta.stripe_stats {
        w.write_msg(1, |sw| {
            for st in cols {
                sw.write_msg(1, |cw| encode_column_stats(cw, st));
            }
        });
    }
    w.buf
}

pub(crate) fn decode_stripe_footer(bytes: &[u8]) -> Result<OrcStripeFooter, OrcError> {
    let mut r = PbReader::new(bytes);
    let mut sf = OrcStripeFooter {
        streams: Vec::new(),
        columns: Vec::new(),
        writer_timezone: None,
    };
    while !r.is_eof() {
        let (field, wire) = r.read_tag()?;
        match field {
            1 => {
                PbReader::expect_wire(wire, 2)?;
                if sf.streams.len() >= MAX_ORC_STRIPE_ENTRIES {
                    return Err(OrcError::Corrupt("ORC stripe streams exceed limit"));
                }
                let sb = r.read_bytes()?;
                let mut sr = PbReader::new(sb);
                let (mut kind, mut column, mut length) = (None, 0u32, 0u64);
                while !sr.is_eof() {
                    let (f, w) = sr.read_tag()?;
                    match f {
                        1 => {
                            PbReader::expect_wire(w, 0)?;
                            kind = StreamKind::from_u64(sr.read_varint()?);
                        }
                        2 => {
                            PbReader::expect_wire(w, 0)?;
                            column = u32::try_from(sr.read_varint()?)
                                .map_err(|_| OrcError::Corrupt("stream column overflow"))?;
                        }
                        3 => {
                            PbReader::expect_wire(w, 0)?;
                            length = sr.read_varint()?;
                        }
                        _ => sr.skip_field(w, f)?,
                    }
                }
                let kind = kind.ok_or(OrcError::Corrupt("ORC Stream missing or unknown kind"))?;
                sf.streams.push(OrcStream {
                    kind,
                    column,
                    length,
                });
            }
            2 => {
                PbReader::expect_wire(wire, 2)?;
                if sf.columns.len() >= MAX_ORC_STRIPE_ENTRIES {
                    return Err(OrcError::Corrupt("ORC stripe columns exceed limit"));
                }
                let cb = r.read_bytes()?;
                let mut cr = PbReader::new(cb);
                let (mut kind, mut dict_size) = (None, 0u32);
                while !cr.is_eof() {
                    let (f, w) = cr.read_tag()?;
                    match f {
                        1 => {
                            PbReader::expect_wire(w, 0)?;
                            kind = Some(
                                ColumnEncodingKind::from_u64(cr.read_varint()?)
                                    .ok_or(OrcError::Unsupported("unknown ORC column encoding"))?,
                            );
                        }
                        2 => {
                            PbReader::expect_wire(w, 0)?;
                            dict_size = u32::try_from(cr.read_varint()?)
                                .map_err(|_| OrcError::Corrupt("dictionary_size overflow"))?;
                        }
                        _ => cr.skip_field(w, f)?,
                    }
                }
                let kind = kind.ok_or(OrcError::Corrupt("ORC ColumnEncoding missing kind"))?;
                sf.columns.push(OrcColumnEncoding {
                    kind,
                    dictionary_size: dict_size,
                });
            }
            3 => {
                PbReader::expect_wire(wire, 2)?;
                sf.writer_timezone = Some(r.read_string()?);
            }
            _ => r.skip_field(wire, field)?,
        }
    }
    Ok(sf)
}

pub(crate) fn encode_stripe_footer(sf: &OrcStripeFooter) -> Vec<u8> {
    let mut w = PbWriter::new();
    for s in &sf.streams {
        w.write_msg(1, |sw| {
            sw.write_u64(1, s.kind as u64);
            sw.write_u32(2, s.column);
            sw.write_u64(3, s.length);
        });
    }
    for c in &sf.columns {
        w.write_msg(2, |cw| {
            cw.write_u64(1, c.kind as u64);
            if c.dictionary_size != 0 {
                cw.write_u32(2, c.dictionary_size);
            }
        });
    }
    if let Some(ref tz) = sf.writer_timezone {
        w.write_string(3, tz);
    }
    w.buf
}
