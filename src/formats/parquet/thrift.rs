//! Minimal hand-written Apache Thrift Compact Protocol reader for Parquet metadata.

use alloc::string::String;
use alloc::vec::Vec;

use crate::model::columnar::encoding::write_zigzag_i64;
use crate::model::wire::write_uleb128;

use super::ParquetError;

const MAX_THRIFT_DEPTH: usize = 64;

trait ThriftEnum: Sized {
    fn from_i32(v: i32) -> Result<Self, ParquetError>;
}

macro_rules! thrift_enum {
    ($(#[$meta:meta])* $vis:vis enum $name:ident ($err:expr) {
        $($(#[doc = $d:expr])* $var:ident = $val:literal),* $(,)?
    }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
        #[repr(i32)]
        $vis enum $name {
            $($(#[doc = $d])* $var = $val),*
        }
        impl ThriftEnum for $name {
            fn from_i32(v: i32) -> Result<Self, ParquetError> {
                match v {
                    $($val => Ok(Self::$var),)*
                    _ => Err($err),
                }
            }
        }
    };
}

thrift_enum! {
    /// Parquet physical storage type (`parquet.thrift` `Type` enum).
    pub enum PhysicalType (ParquetError::Corrupt("unknown Parquet PhysicalType")) {
        /// 1-bit boolean value.
        Boolean = 0,
        /// 32-bit signed little-endian integer.
        Int32 = 1,
        /// 64-bit signed little-endian integer.
        Int64 = 2,
        /// Legacy 96-bit timestamp integer.
        Int96 = 3,
        /// 32-bit IEEE-754 float.
        Float = 4,
        /// 64-bit IEEE-754 double.
        Double = 5,
        /// Variable-length byte array.
        ByteArray = 6,
        /// Fixed-length byte array (`SchemaElement::type_length`).
        FixedLenByteArray = 7,
    }
}

thrift_enum! {
    pub(crate) enum RepetitionType (ParquetError::Corrupt("unknown FieldRepetitionType")) {
        Required = 0,
        Optional = 1,
        Repeated = 2,
    }
}

thrift_enum! {
    /// Parquet page value encoding (`Encoding` enum).
    pub enum Encoding (ParquetError::Unsupported("unknown Parquet Encoding")) {
        /// Plain uncompressed values.
        Plain = 0,
        /// Legacy dictionary encoding (equivalent to `RleDictionary` for data pages).
        PlainDictionary = 2,
        /// Hybrid RLE / bit-packed encoding.
        Rle = 3,
        /// Legacy bit-packed encoding.
        BitPacked = 4,
        /// Delta binary packed integer encoding.
        DeltaBinaryPacked = 5,
        /// Delta-packed lengths followed by raw byte array values.
        DeltaLengthByteArray = 6,
        /// Incremental prefix-encoded byte array values.
        DeltaByteArray = 7,
        /// Dictionary indices encoded with Hybrid RLE / bit-packing.
        RleDictionary = 8,
        /// Byte-stream split encoding for fixed-width numeric / byte-array types.
        ByteStreamSplit = 9,
    }
}

thrift_enum! {
    /// Parquet page compression codec (`CompressionCodec` enum).
    pub enum CompressionCodec (ParquetError::Unsupported("unknown CompressionCodec")) {
        /// Uncompressed page bytes.
        Uncompressed = 0,
        /// Snappy raw block format.
        Snappy = 1,
        /// RFC 1952 Gzip format.
        Gzip = 2,
        /// LZO compression (unsupported).
        Lzo = 3,
        /// Brotli compression (unsupported).
        Brotli = 4,
        /// Deprecated Hadoop LZ4 framing (unsupported).
        Lz4 = 5,
        /// Zstandard frame format.
        Zstd = 6,
        /// Raw LZ4 block format.
        Lz4Raw = 7,
    }
}

thrift_enum! {
    pub(crate) enum PageType (ParquetError::Corrupt("unknown PageType")) {
        DataPage = 0,
        IndexPage = 1,
        DictionaryPage = 2,
        DataPageV2 = 3,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ParquetTimeUnit {
    Millis,
    Micros,
    Nanos,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ParquetLogicalType {
    String,
    Map,
    List,
    Decimal {
        scale: i32,
        precision: i32,
    },
    Date,
    Timestamp {
        is_adjusted_to_utc: bool,
        unit: ParquetTimeUnit,
    },
    Integer {
        bit_width: i8,
        is_signed: bool,
    },
    Unknown,
    Json,
    Uuid,
    Other,
}

macro_rules! thrift_init {
    () => {
        Default::default()
    };
    ($e:expr) => {
        $e
    };
}

macro_rules! thrift_struct {
    (
        $(#[$meta:meta])*
        pub(crate) struct $name:ident {
            $(
                $field:ident : $fty:ty $(= $init:expr)? => ($fid:literal, $ct:pat $(if $guard:expr)?) $read:expr
            ),* $(,)?
        }
        $fn_vis:vis fn $fn_name:ident (&mut $r:ident $(, $arg:ident : $arg_ty:ty)*) [depth = $depth:expr, ft = $ft:ident]
    ) => {
        $(#[$meta])*
        pub(crate) struct $name {
            $(pub(crate) $field: $fty,)*
        }
        impl CompactReader<'_> {
            $fn_vis fn $fn_name(&mut self $(, $arg: $arg_ty)*) -> Result<$name, ParquetError> {
                let mut out = $name { $($field: thrift_init!($($init)?),)* };
                let mut last = 0i16;
                while let Some((fid, $ft)) = self.read_field_header(&mut last)? {
                    let $r = &mut *self;
                    match (fid, $ft) {
                        $(($fid, $ct) $(if $guard)? => out.$field = $read,)*
                        _ => $r.skip_value($ft, false, $depth)?,
                    }
                }
                Ok(out)
            }
        }
    };
}

#[derive(Debug, Clone, Default)]
pub(crate) struct FileMetaData {
    pub(crate) schema: Vec<SchemaElement>,
    pub(crate) num_rows: i64,
    pub(crate) row_groups: Vec<RowGroup>,
}

#[derive(Debug, Clone)]
pub(crate) struct ColumnMetaData {
    pub(crate) physical_type: PhysicalType,
    pub(crate) codec: CompressionCodec,
    pub(crate) num_values: i64,
    pub(crate) total_compressed_size: i64,
    pub(crate) data_page_offset: i64,
    pub(crate) dictionary_page_offset: Option<i64>,
    pub(crate) statistics: Option<Statistics>,
    pub(crate) bloom_filter_offset: Option<i64>,
    pub(crate) bloom_filter_length: Option<i32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct BloomFilterHeader {
    pub(crate) num_bytes: i32,
}

#[derive(Debug, Clone)]
pub(crate) struct PageHeader {
    pub(crate) page_type: PageType,
    pub(crate) uncompressed_page_size: i32,
    pub(crate) compressed_page_size: i32,
    pub(crate) data_page_header: Option<DataPageHeader>,
    pub(crate) dictionary_page_header: Option<DictionaryPageHeader>,
    pub(crate) data_page_header_v2: Option<DataPageHeaderV2>,
}

thrift_struct! {
    #[derive(Debug, Clone, Default)]
    pub(crate) struct SchemaElement {
        physical_type: Option<PhysicalType> => (1, CT_I32) Some(r.read_enum()?),
        type_length: Option<i32> => (2, CT_I32) Some(r.read_zigzag_i32()?),
        repetition_type: Option<RepetitionType> => (3, CT_I32) Some(r.read_enum()?),
        name: String => (4, CT_BINARY) r.read_string()?,
        num_children: Option<i32> => (5, CT_I32) Some(r.read_zigzag_i32()?),
        converted_type: Option<i32> => (6, CT_I32) Some(r.read_zigzag_i32()?),
        scale: Option<i32> => (7, CT_I32) Some(r.read_zigzag_i32()?),
        precision: Option<i32> => (8, CT_I32) Some(r.read_zigzag_i32()?),
        logical_type: Option<ParquetLogicalType> => (10, CT_STRUCT) Some(r.read_logical_type()?),
    }
    fn read_schema_element(&mut r) [depth = 0, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone, Default)]
    pub(crate) struct RowGroup {
        columns: Vec<ColumnChunk> => (1, CT_LIST) {
            let mut idx = 0usize;
            r.read_list(CT_STRUCT, |el| {
                let keep = proj.is_none_or(|m| m.binary_search(&idx).is_ok());
                idx += 1;
                if keep {
                    el.read_column_chunk_projected(need_stats)
                } else {
                    el.skip_value(CT_STRUCT, true, 1)?;
                    Ok(ColumnChunk::default())
                }
            })?
        },
        num_rows: i64 => (3, CT_I64) r.read_zigzag_i64()?,
    }
    fn read_row_group_projected(&mut r, proj: Option<&[usize]>, need_stats: bool) [depth = 0, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone, Default)]
    pub(crate) struct ColumnChunk {
        file_path: Option<String> => (1, CT_BINARY) Some(r.read_string()?),
        meta_data: Option<ColumnMetaData> => (3, CT_STRUCT) Some(r.read_column_metadata_projected(need_stats)?),
        offset_index_offset: Option<i64> => (4, CT_I64) Some(r.read_zigzag_i64()?),
        offset_index_length: Option<i32> => (5, CT_I32) Some(r.read_zigzag_i32()?),
        column_index_offset: Option<i64> => (6, CT_I64) Some(r.read_zigzag_i64()?),
        column_index_length: Option<i32> => (7, CT_I32) Some(r.read_zigzag_i32()?),
    }
    fn read_column_chunk_projected(&mut r, need_stats: bool) [depth = 0, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone, Default)]
    pub(crate) struct Statistics {
        max: Option<Vec<u8>> => (1, CT_BINARY) Some(r.read_bytes()?),
        min: Option<Vec<u8>> => (2, CT_BINARY) Some(r.read_bytes()?),
        null_count: Option<i64> => (3, CT_I64) Some(r.read_zigzag_i64()?),
        max_value: Option<Vec<u8>> => (5, CT_BINARY) Some(r.read_bytes()?),
        min_value: Option<Vec<u8>> => (6, CT_BINARY) Some(r.read_bytes()?),
    }
    fn read_statistics(&mut r) [depth = 1, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone)]
    pub(crate) struct DataPageHeader {
        num_values: i32 = 0 => (1, CT_I32) r.read_zigzag_i32()?,
        encoding: Encoding = Encoding::Plain => (2, CT_I32) r.read_enum()?,
        definition_level_encoding: Encoding = Encoding::Rle => (3, CT_I32) r.read_enum()?,
        repetition_level_encoding: Encoding = Encoding::Rle => (4, CT_I32) r.read_enum()?,
    }
    fn read_data_page_header(&mut r) [depth = 1, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone)]
    pub(crate) struct DataPageHeaderV2 {
        num_values: i32 = 0 => (1, CT_I32) r.read_zigzag_i32()?,
        num_nulls: i32 = 0 => (2, CT_I32) r.read_zigzag_i32()?,
        num_rows: i32 = 0 => (3, CT_I32) r.read_zigzag_i32()?,
        encoding: Encoding = Encoding::Plain => (4, CT_I32) r.read_enum()?,
        definition_levels_byte_length: i32 = 0 => (5, CT_I32) r.read_zigzag_i32()?,
        repetition_levels_byte_length: i32 = 0 => (6, CT_I32) r.read_zigzag_i32()?,
        is_compressed: bool = true => (7, CT_BOOL_TRUE | CT_BOOL_FALSE) ft == CT_BOOL_TRUE,
    }
    fn read_data_page_header_v2(&mut r) [depth = 1, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone)]
    pub(crate) struct DictionaryPageHeader {
        num_values: i32 = 0 => (1, CT_I32) r.read_zigzag_i32()?,
        encoding: Encoding = Encoding::Plain => (2, CT_I32) r.read_enum()?,
    }
    fn read_dictionary_page_header(&mut r) [depth = 1, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone, Default)]
    pub(crate) struct ColumnIndex {
        null_pages: Vec<bool> => (1, CT_LIST) r.read_list(CT_BOOL_FALSE, |el| Ok(el.read_u8()? == CT_BOOL_TRUE))?,
        min_values: Vec<Vec<u8>> => (2, CT_LIST) r.read_list(CT_BINARY, Self::read_bytes)?,
        max_values: Vec<Vec<u8>> => (3, CT_LIST) r.read_list(CT_BINARY, Self::read_bytes)?,
        null_counts: Option<Vec<i64>> => (5, CT_LIST) Some(r.read_list(CT_I64, Self::read_zigzag_i64)?),
    }
    pub(crate) fn read_column_index(&mut r) [depth = 0, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone, Default)]
    pub(crate) struct OffsetIndex {
        page_locations: Vec<PageLocation> => (1, CT_LIST) r.read_list(CT_STRUCT, Self::read_page_location)?,
    }
    pub(crate) fn read_offset_index(&mut r) [depth = 0, ft = ft]
}

thrift_struct! {
    #[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
    pub(crate) struct PageLocation {
        offset: i64 => (1, CT_I64) r.read_zigzag_i64()?,
        compressed_page_size: i32 => (2, CT_I32) r.read_zigzag_i32()?,
        first_row_index: i64 => (3, CT_I64) r.read_zigzag_i64()?,
    }
    fn read_page_location(&mut r) [depth = 1, ft = ft]
}

pub(crate) const CT_BOOL_TRUE: u8 = 1;
pub(crate) const CT_BOOL_FALSE: u8 = 2;
pub(crate) const CT_BYTE: u8 = 3;
pub(crate) const CT_I16: u8 = 4;
pub(crate) const CT_I32: u8 = 5;
pub(crate) const CT_I64: u8 = 6;
const CT_DOUBLE: u8 = 7;
pub(crate) const CT_BINARY: u8 = 8;
pub(crate) const CT_LIST: u8 = 9;
const CT_SET: u8 = 10;
const CT_MAP: u8 = 11;
pub(crate) const CT_STRUCT: u8 = 12;
const CT_UUID: u8 = 13;

/// Minimal Thrift Compact Protocol (`TCompactProtocol`) encoder tracking `last_field_id`.
#[derive(Default)]
pub(crate) struct Cw(pub(crate) Vec<u8>, i16);

impl Cw {
    pub(crate) fn zz(&mut self, v: i64) {
        write_zigzag_i64(v, &mut self.0);
    }
    pub(crate) fn hdr(&mut self, fid: i16, ct: u8) {
        let d = fid - self.1;
        if (1..=15).contains(&d) {
            self.0.push(((d as u8) << 4) | ct);
        } else {
            self.0.push(ct);
            self.zz(i64::from(fid));
        }
        self.1 = fid;
    }
    pub(crate) fn fi(&mut self, fid: i16, ct: u8, v: i64) {
        self.hdr(fid, ct);
        self.zz(v);
    }
    pub(crate) fn f32(&mut self, fid: i16, v: i32) {
        self.fi(fid, CT_I32, i64::from(v));
    }
    pub(crate) fn f64(&mut self, fid: i16, v: i64) {
        self.fi(fid, CT_I64, v);
    }
    pub(crate) fn bin(&mut self, b: &[u8]) {
        write_uleb128(&mut self.0, b.len() as u64);
        self.0.extend_from_slice(b);
    }
    pub(crate) fn fbin(&mut self, fid: i16, b: &[u8]) {
        self.hdr(fid, CT_BINARY);
        self.bin(b);
    }
    pub(crate) fn flist(&mut self, fid: i16, ct: u8, n: usize) {
        self.hdr(fid, CT_LIST);
        self.0
            .push((if n < 15 { (n as u8) << 4 } else { 0xF0 }) | ct);
        if n >= 15 {
            write_uleb128(&mut self.0, n as u64);
        }
    }
    pub(crate) fn elem(&mut self, f: impl FnOnce(&mut Self)) {
        let saved = core::mem::replace(&mut self.1, 0);
        f(self);
        self.0.push(0);
        self.1 = saved;
    }
    pub(crate) fn fstruct(&mut self, fid: i16, f: impl FnOnce(&mut Self)) {
        self.hdr(fid, CT_STRUCT);
        self.elem(f);
    }
    pub(crate) fn finish(mut self) -> Vec<u8> {
        self.0.push(0);
        self.0
    }
}

pub(crate) struct CompactReader<'a> {
    buf: &'a [u8],
    pos: usize,
}

macro_rules! read_fields {
    ($reader:expr, depth = $depth:expr, $($pat:pat $(if $guard:expr)? => $body:expr),* $(,)?) => {{
        let mut last = 0i16;
        while let Some((fid, ft)) = $reader.read_field_header(&mut last)? {
            match (fid, ft) {
                $($pat $(if $guard)? => $body,)*
                _ => $reader.skip_value(ft, false, $depth)?,
            }
        }
    }};
}

impl<'a> CompactReader<'a> {
    #[inline]
    pub(crate) const fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }
    #[inline]
    pub(crate) const fn position(&self) -> usize {
        self.pos
    }
    #[inline]
    pub(crate) const fn remaining(&self) -> usize {
        self.buf.len() - self.pos
    }

    #[inline]
    fn read_u8(&mut self) -> Result<u8, ParquetError> {
        let &b = self
            .buf
            .get(self.pos)
            .ok_or(ParquetError::Corrupt("unexpected EOF in Thrift stream"))?;
        self.pos += 1;
        Ok(b)
    }

    #[inline]
    fn read_exact(&mut self, n: usize) -> Result<&'a [u8], ParquetError> {
        let end = self
            .pos
            .checked_add(n)
            .ok_or(ParquetError::Corrupt("Thrift length overflow"))?;
        let slice = self
            .buf
            .get(self.pos..end)
            .ok_or(ParquetError::Corrupt("unexpected EOF in Thrift payload"))?;
        self.pos = end;
        Ok(slice)
    }

    #[inline]
    fn read_varint_u64(&mut self) -> Result<u64, ParquetError> {
        super::read_uleb128_u64(self.buf, &mut self.pos)
    }
    #[inline]
    fn read_varint_u32(&mut self) -> Result<u32, ParquetError> {
        u32::try_from(self.read_varint_u64()?)
            .map_err(|_| ParquetError::Corrupt("Thrift varint32 overflow"))
    }
    #[inline]
    fn read_zigzag_i16(&mut self) -> Result<i16, ParquetError> {
        i16::try_from(self.read_zigzag_i32()?)
            .map_err(|_| ParquetError::Corrupt("Thrift i16 overflow"))
    }
    #[inline]
    fn read_zigzag_i32(&mut self) -> Result<i32, ParquetError> {
        super::read_zigzag_i32(self.buf, &mut self.pos)
    }
    #[inline]
    pub(crate) fn read_zigzag_i64(&mut self) -> Result<i64, ParquetError> {
        super::read_zigzag_i64(self.buf, &mut self.pos)
    }
    #[inline]
    fn read_enum<T: ThriftEnum>(&mut self) -> Result<T, ParquetError> {
        T::from_i32(self.read_zigzag_i32()?)
    }

    fn read_field_header(&mut self, last_id: &mut i16) -> Result<Option<(i16, u8)>, ParquetError> {
        let b = self.read_u8()?;
        if b == 0 {
            return Ok(None);
        }
        let delta = (b >> 4) as i16;
        let fid = if delta != 0 {
            last_id
                .checked_add(delta)
                .ok_or(ParquetError::Corrupt("Thrift field id overflow"))?
        } else {
            self.read_zigzag_i16()?
        };
        *last_id = fid;
        Ok(Some((fid, b & 0x0F)))
    }

    fn read_list_header(&mut self) -> Result<(u8, usize), ParquetError> {
        let b = self.read_u8()?;
        let len = if (b >> 4) == 0x0F {
            self.read_varint_u32()? as usize
        } else {
            (b >> 4) as usize
        };
        if len > self.remaining() {
            return Err(ParquetError::Corrupt(
                "Thrift list length exceeds remaining bytes",
            ));
        }
        Ok((b & 0x0F, len))
    }

    fn read_list<T>(
        &mut self,
        expect_ty: u8,
        mut read_elem: impl FnMut(&mut Self) -> Result<T, ParquetError>,
    ) -> Result<Vec<T>, ParquetError> {
        let (et, len) = self.read_list_header()?;
        let ok = if expect_ty == CT_BOOL_FALSE {
            et == CT_BOOL_TRUE || et == CT_BOOL_FALSE
        } else {
            et == expect_ty
        };
        if !ok {
            return Err(ParquetError::Corrupt("unexpected Thrift list element type"));
        }
        let mut out = Vec::new();
        out.try_reserve_exact(len.min(4096))
            .map_err(|_| ParquetError::OutOfMemory)?;
        for _ in 0..len {
            out.push(read_elem(self)?);
        }
        Ok(out)
    }

    fn read_bytes(&mut self) -> Result<Vec<u8>, ParquetError> {
        let len = self.read_varint_u32()? as usize;
        let slice = self.read_exact(len)?;
        let mut out = Vec::new();
        out.try_reserve_exact(len)
            .map_err(|_| ParquetError::OutOfMemory)?;
        out.extend_from_slice(slice);
        Ok(out)
    }

    fn read_string(&mut self) -> Result<String, ParquetError> {
        String::from_utf8(self.read_bytes()?)
            .map_err(|_| ParquetError::Corrupt("invalid UTF-8 in Thrift"))
    }

    fn skip_value(
        &mut self,
        type_id: u8,
        in_container: bool,
        depth: usize,
    ) -> Result<(), ParquetError> {
        if depth >= MAX_THRIFT_DEPTH {
            return Err(ParquetError::Corrupt("Thrift nesting depth limit exceeded"));
        }
        match type_id {
            CT_BOOL_TRUE | CT_BOOL_FALSE if !in_container => {}
            CT_BOOL_TRUE | CT_BOOL_FALSE | CT_BYTE => {
                self.read_u8()?;
            }
            CT_I16 | CT_I32 | CT_I64 => {
                self.read_varint_u64()?;
            }
            CT_DOUBLE | CT_UUID => {
                self.read_exact(if type_id == CT_DOUBLE { 8 } else { 16 })?;
            }
            CT_BINARY => {
                let len = self.read_varint_u32()? as usize;
                self.read_exact(len)?;
            }
            CT_LIST | CT_SET => {
                let (et, len) = self.read_list_header()?;
                for _ in 0..len {
                    self.skip_value(et, true, depth + 1)?;
                }
            }
            CT_MAP => {
                let len = self.read_varint_u32()? as usize;
                if len > 0 {
                    if len.saturating_mul(2) > self.remaining() {
                        return Err(ParquetError::Corrupt("Thrift map length exceeds remaining"));
                    }
                    let kv = self.read_u8()?;
                    for _ in 0..len {
                        self.skip_value(kv >> 4, true, depth + 1)?;
                        self.skip_value(kv & 0x0F, true, depth + 1)?;
                    }
                }
            }
            CT_STRUCT => {
                let mut last = 0i16;
                while let Some((_, ft)) = self.read_field_header(&mut last)? {
                    self.skip_value(ft, false, depth + 1)?;
                }
            }
            _ => return Err(ParquetError::Corrupt("unknown Thrift compact type id")),
        }
        Ok(())
    }

    pub(crate) fn read_file_metadata_projected(
        &mut self,
        projection: Option<&[usize]>,
        need_stats: bool,
    ) -> Result<FileMetaData, ParquetError> {
        let mut fm = FileMetaData::default();
        let mut leaf_proj: Option<Vec<usize>> = None;
        read_fields!(self, depth = 0,
            (2, CT_LIST) => {
                fm.schema = self.read_list(CT_STRUCT, Self::read_schema_element)?;
                leaf_proj = projection.and_then(|cols| expand_top_projection_to_leaves(&fm.schema, cols));
            },
            (3, CT_I64) => fm.num_rows = self.read_zigzag_i64()?,
            (4, CT_LIST) => {
                let effective_proj = if leaf_proj.is_some() {
                    leaf_proj.as_deref()
                } else {
                    None
                };
                fm.row_groups = self.read_list(CT_STRUCT, |r| r.read_row_group_projected(effective_proj, need_stats))?;
            },
        );
        Ok(fm)
    }

    fn read_logical_type(&mut self) -> Result<ParquetLogicalType, ParquetError> {
        let mut out = ParquetLogicalType::Other;
        read_fields!(self, depth = 1,
            (fid @ (1 | 2 | 3 | 6 | 11 | 12 | 14), CT_STRUCT) => {
                self.skip_value(CT_STRUCT, false, 1)?;
                out = match fid {
                    1 => ParquetLogicalType::String,
                    2 => ParquetLogicalType::Map,
                    3 => ParquetLogicalType::List,
                    6 => ParquetLogicalType::Date,
                    11 => ParquetLogicalType::Unknown,
                    12 => ParquetLogicalType::Json,
                    _ => ParquetLogicalType::Uuid,
                };
            },
            (5, CT_STRUCT) => {
                let (mut scale, mut precision) = (0, 0);
                read_fields!(self, depth = 2,
                    (1, CT_I32) => scale = self.read_zigzag_i32()?,
                    (2, CT_I32) => precision = self.read_zigzag_i32()?,
                );
                out = ParquetLogicalType::Decimal { scale, precision };
            },
            (8, CT_STRUCT) => {
                let (mut utc, mut unit) = (false, ParquetTimeUnit::Micros);
                read_fields!(self, depth = 2,
                    (1, t @ (CT_BOOL_TRUE | CT_BOOL_FALSE)) => utc = t == CT_BOOL_TRUE,
                    (2, CT_STRUCT) => {
                        read_fields!(self, depth = 3,
                            (uf @ 1..=3, CT_STRUCT) => {
                                self.skip_value(CT_STRUCT, false, 3)?;
                                unit = match uf {
                                    1 => ParquetTimeUnit::Millis,
                                    2 => ParquetTimeUnit::Micros,
                                    _ => ParquetTimeUnit::Nanos,
                                };
                            },
                        );
                    },
                );
                out = ParquetLogicalType::Timestamp { is_adjusted_to_utc: utc, unit };
            },
            (10, CT_STRUCT) => {
                let (mut bit_width, mut is_signed) = (32i8, true);
                read_fields!(self, depth = 2,
                    (1, CT_BYTE) => bit_width = self.read_u8()? as i8,
                    (2, t @ (CT_BOOL_TRUE | CT_BOOL_FALSE)) => is_signed = t == CT_BOOL_TRUE,
                );
                out = ParquetLogicalType::Integer { bit_width, is_signed };
            },
        );
        Ok(out)
    }

    fn read_column_metadata_projected(
        &mut self,
        need_stats: bool,
    ) -> Result<ColumnMetaData, ParquetError> {
        let (
            mut physical_type,
            mut codec,
            mut num_values,
            mut total_compressed_size,
            mut data_page_offset,
        ) = (None, None, 0, 0, 0);
        let (mut dictionary_page_offset, mut statistics) = (None, None);
        let (mut bloom_filter_offset, mut bloom_filter_length) = (None, None);
        read_fields!(self, depth = 0,
            (1, CT_I32) => physical_type = Some(self.read_enum()?),
            (4, CT_I32) => codec = Some(self.read_enum()?),
            (5, CT_I64) => num_values = self.read_zigzag_i64()?,
            (7, CT_I64) => total_compressed_size = self.read_zigzag_i64()?,
            (9, CT_I64) => data_page_offset = self.read_zigzag_i64()?,
            (11, CT_I64) => dictionary_page_offset = Some(self.read_zigzag_i64()?),
            (12, CT_STRUCT) if need_stats => statistics = Some(self.read_statistics()?),
            (14, CT_I64) if need_stats => bloom_filter_offset = Some(self.read_zigzag_i64()?),
            (15, CT_I32) if need_stats => bloom_filter_length = Some(self.read_zigzag_i32()?),
        );
        Ok(ColumnMetaData {
            physical_type: physical_type
                .ok_or(ParquetError::Corrupt("missing ColumnMetaData.type"))?,
            codec: codec.ok_or(ParquetError::Corrupt("missing ColumnMetaData.codec"))?,
            num_values,
            total_compressed_size,
            data_page_offset,
            dictionary_page_offset,
            statistics,
            bloom_filter_offset,
            bloom_filter_length,
        })
    }

    /// Reads a Parquet `BloomFilterHeader`, returning `Ok(Some(..))` only when it declares the
    /// standard `SplitBlockAlgorithm` (`BLOCK`), `XXHASH`, `UNCOMPRESSED`, and a valid power-of-two
    /// bitset size `>= 32`. Unknown algorithms/hashes/compressions return `Ok(None)` conservatively.
    pub(crate) fn read_bloom_filter_header(
        &mut self,
    ) -> Result<Option<BloomFilterHeader>, ParquetError> {
        fn read_union_is_field1(r: &mut CompactReader<'_>) -> Result<bool, ParquetError> {
            let mut is_one = false;
            read_fields!(r, depth = 1,
                (1, CT_STRUCT) => {
                    r.skip_value(CT_STRUCT, false, 2)?;
                    is_one = true;
                },
            );
            Ok(is_one)
        }

        let (mut num_bytes, mut alg_ok, mut hash_ok, mut comp_ok) = (None, false, false, false);
        read_fields!(self, depth = 0,
            (1, CT_I32) => num_bytes = Some(self.read_zigzag_i32()?),
            (2, CT_STRUCT) => alg_ok = read_union_is_field1(self)?,
            (3, CT_STRUCT) => hash_ok = read_union_is_field1(self)?,
            (4, CT_STRUCT) => comp_ok = read_union_is_field1(self)?,
        );
        let Some(nb) = num_bytes else {
            return Ok(None);
        };
        if alg_ok && hash_ok && comp_ok && nb >= 32 && (nb as u32).is_power_of_two() {
            Ok(Some(BloomFilterHeader { num_bytes: nb }))
        } else {
            Ok(None)
        }
    }

    pub(crate) fn read_page_header(&mut self) -> Result<PageHeader, ParquetError> {
        let (mut page_type, mut uncompressed_page_size, mut compressed_page_size) = (None, 0, 0);
        let (mut data_page_header, mut dictionary_page_header, mut data_page_header_v2) =
            (None, None, None);
        read_fields!(self, depth = 0,
            (1, CT_I32) => page_type = Some(self.read_enum()?),
            (2, CT_I32) => uncompressed_page_size = self.read_zigzag_i32()?,
            (3, CT_I32) => compressed_page_size = self.read_zigzag_i32()?,
            (5, CT_STRUCT) => data_page_header = Some(self.read_data_page_header()?),
            (7, CT_STRUCT) => dictionary_page_header = Some(self.read_dictionary_page_header()?),
            (8, CT_STRUCT) => data_page_header_v2 = Some(self.read_data_page_header_v2()?),
        );
        Ok(PageHeader {
            page_type: page_type.ok_or(ParquetError::Corrupt("missing PageHeader.type"))?,
            uncompressed_page_size,
            compressed_page_size,
            data_page_header,
            dictionary_page_header,
            data_page_header_v2,
        })
    }
}

/// Maps top-level projected column indices (`0..root.num_children`) to sorted, deduplicated
/// physical leaf column indices in `RowGroup::columns`. Returns `None` if `schema` is malformed
/// so the caller conservatively reads all column chunks and lets schema validation report errors.
fn expand_top_projection_to_leaves(
    schema: &[SchemaElement],
    top_cols: &[usize],
) -> Option<Vec<usize>> {
    let root_n = usize::try_from(schema.first()?.num_children?).ok()?;
    if root_n > schema.len().saturating_sub(1) {
        return None;
    }
    let mut ranges = Vec::with_capacity(root_n);
    let mut idx = 1usize;
    let mut leaf_count = 0usize;
    for _ in 0..root_n {
        let leaf_lo = leaf_count;
        let mut rem_stack = alloc::vec![1usize];
        while let Some(rem) = rem_stack.last_mut() {
            if *rem == 0 {
                rem_stack.pop();
                continue;
            }
            *rem -= 1;
            let el = schema.get(idx)?;
            idx += 1;
            let nc = el.num_children.unwrap_or(0);
            if nc < 0 {
                return None;
            }
            if nc > 0 {
                rem_stack.push(nc as usize);
            } else {
                leaf_count += 1;
            }
        }
        ranges.push((leaf_lo, leaf_count));
    }
    let mut out = Vec::with_capacity(top_cols.len());
    for &tc in top_cols {
        let &(lo, hi) = ranges.get(tc)?;
        out.extend(lo..hi);
    }
    out.sort_unstable();
    out.dedup();
    Some(out)
}

#[cfg(test)]
impl CompactReader<'_> {
    pub(crate) fn read_file_metadata(&mut self) -> Result<FileMetaData, ParquetError> {
        self.read_file_metadata_projected(None, true)
    }
}

#[cfg(test)]
pub(crate) struct TestColChunk<'a> {
    pub(crate) physical: PhysicalType,
    pub(crate) path: &'a [&'a str],
    pub(crate) num_values: i64,
    pub(crate) payload: &'a [u8],
}

#[cfg(test)]
pub(crate) fn encode_test_v1_page(num_values: i32, payload: &[u8]) -> Vec<u8> {
    let mut w = Cw::default();
    w.f32(1, PageType::DataPage as i32);
    w.f32(2, payload.len() as i32);
    w.f32(3, payload.len() as i32);
    w.fstruct(5, |d| {
        d.f32(1, num_values);
        d.f32(2, Encoding::Plain as i32);
        d.f32(3, Encoding::Rle as i32);
        d.f32(4, Encoding::Rle as i32);
    });
    let mut out = w.finish();
    out.extend_from_slice(payload);
    out
}

#[cfg(test)]
pub(crate) fn build_test_parquet(
    num_rows: i64,
    schema_elems: usize,
    write_schema: impl FnOnce(&mut Cw),
    cols: &[TestColChunk<'_>],
) -> Vec<u8> {
    let mut file = Vec::from(&b"PAR1"[..]);
    let mut chunks = Vec::with_capacity(cols.len());
    let mut total_bytes = 0i64;
    for c in cols {
        let off = file.len() as i64;
        let page = encode_test_v1_page(c.num_values as i32, c.payload);
        let len = page.len() as i64;
        file.extend_from_slice(&page);
        total_bytes += len;
        chunks.push((c, off, len));
    }
    let mut fw = Cw::default();
    fw.f32(1, 1);
    fw.flist(2, CT_STRUCT, schema_elems);
    write_schema(&mut fw);
    fw.f64(3, num_rows);
    fw.flist(4, CT_STRUCT, 1);
    fw.elem(|rg| {
        rg.flist(1, CT_STRUCT, chunks.len());
        for (c, off, len) in &chunks {
            rg.elem(|cc| {
                cc.f64(2, *off);
                cc.fstruct(3, |m| {
                    m.f32(1, c.physical as i32);
                    m.flist(2, CT_I32, 1);
                    m.zz(Encoding::Plain as i64);
                    m.flist(3, CT_BINARY, c.path.len());
                    for p in c.path {
                        m.bin(p.as_bytes());
                    }
                    m.f32(4, CompressionCodec::Uncompressed as i32);
                    m.f64(5, c.num_values);
                    m.f64(6, *len);
                    m.f64(7, *len);
                    m.f64(9, *off);
                });
            });
        }
        rg.f64(2, total_bytes);
        rg.f64(3, num_rows);
    });
    let footer = fw.finish();
    file.extend_from_slice(&footer);
    file.extend_from_slice(&(footer.len() as u32).to_le_bytes());
    file.extend_from_slice(b"PAR1");
    file
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn varint_and_zigzag_roundtrip() {
        let vals = [
            0i64,
            1,
            -1,
            2,
            -2,
            127,
            -128,
            65535,
            -65536,
            i64::MAX,
            i64::MIN,
        ];
        let mut buf = Vec::new();
        for &v in &vals {
            write_zigzag_i64(v, &mut buf);
        }
        let mut r = CompactReader::new(&buf);
        for &v in &vals {
            assert_eq!(r.read_zigzag_i64().unwrap(), v);
        }
        assert_eq!(r.remaining(), 0);
    }

    #[test]
    fn pre_allocation_bomb_rejected() {
        let mut buf = vec![(2 << 4) | CT_LIST, (0x0F << 4) | CT_STRUCT];
        write_uleb128(&mut buf, 1_000_000_000);
        buf.push(0);
        assert!(matches!(
            CompactReader::new(&buf).read_file_metadata(),
            Err(ParquetError::Corrupt(_))
        ));

        let mut sbuf = vec![(1 << 4) | CT_BINARY];
        write_uleb128(&mut sbuf, 500_000_000);
        assert!(matches!(
            CompactReader::new(&sbuf).read_page_header(),
            Err(ParquetError::Corrupt(_))
        ));
    }

    #[test]
    fn nesting_depth_bomb_rejected() {
        let buf = vec![(9 << 4) | CT_STRUCT; 80];
        assert!(matches!(
            CompactReader::new(&buf).read_page_header(),
            Err(ParquetError::Corrupt(_))
        ));
    }

    #[test]
    fn decode_offset_and_column_index() {
        let mut ow = Cw::default();
        ow.flist(1, CT_STRUCT, 2);
        for (off, sz, row) in [(100i64, 50i32, 0i64), (150, 60, 1000)] {
            ow.elem(|e| {
                e.f64(1, off);
                e.f32(2, sz);
                e.f64(3, row);
            });
        }
        let oi = CompactReader::new(&ow.finish())
            .read_offset_index()
            .unwrap();
        assert_eq!(oi.page_locations.len(), 2);
        assert_eq!(oi.page_locations[0].offset, 100);
        assert_eq!(oi.page_locations[1].first_row_index, 1000);

        let mut cw = Cw::default();
        cw.flist(1, CT_BOOL_FALSE, 2);
        cw.0.extend_from_slice(&[CT_BOOL_FALSE, CT_BOOL_TRUE]);
        cw.flist(2, CT_BINARY, 2);
        cw.bin(b"a");
        cw.bin(b"");
        cw.flist(3, CT_BINARY, 2);
        cw.bin(b"z");
        cw.bin(b"");
        cw.f32(4, 1);
        cw.flist(5, CT_I64, 2);
        cw.zz(0);
        cw.zz(50);
        let ci = CompactReader::new(&cw.finish())
            .read_column_index()
            .unwrap();
        assert_eq!(ci.null_pages, vec![false, true]);
        assert_eq!(ci.min_values, vec![b"a".to_vec(), Vec::new()]);
        assert_eq!(ci.max_values, vec![b"z".to_vec(), Vec::new()]);
        assert_eq!(ci.null_counts, Some(vec![0, 50]));
    }

    #[test]
    fn decode_column_index_bool_list_compact_encoding() {
        let ci_buf = vec![
            (1 << 4) | CT_LIST,
            (3 << 4) | CT_BOOL_FALSE,
            0x02,
            0x01,
            0x02,
            0,
        ];
        let ci = CompactReader::new(&ci_buf).read_column_index().unwrap();
        assert_eq!(ci.null_pages, vec![false, true, false]);
    }
}
