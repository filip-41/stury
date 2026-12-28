//! Streaming Apache ORC v0.12 columnar batch writer implementing
//! [`crate::model::write::FormatBatchWriter`].

#![forbid(unsafe_code)]

use alloc::collections::BTreeSet;
use alloc::string::{String, ToString};
use alloc::vec;
use alloc::vec::Vec;

use crate::host::ByteWrite;
use crate::model::columnar::hash::hash_bytes;
use crate::model::columnar::{
    ColumnData, ColumnVector, DictKeys, LogicalType, ScalarValue, TimeUnit, TimezoneTable,
    VectorBatch,
};
use crate::model::format::FormatId;
use crate::model::write::{
    FormatBatchWriter, WriteError, WriteOptions, WriteReport, format_decimal128,
};

use super::OrcError;
use super::compression::{
    DEFAULT_ORC_BLOCK_SIZE, compress_orc_stream_with_tmp, validate_block_size,
};
use super::container::{ORC_EPOCH_MS, ORC_EPOCH_SECONDS, ORC_MAGIC};
use super::proto::{
    ColumnEncodingKind, OrcBucketStats, OrcCodec, OrcColumnEncoding, OrcColumnStats, OrcDateStats,
    OrcDecimalStats, OrcDoubleStats, OrcFooter, OrcIntStats, OrcMetadata, OrcPostScript, OrcStream,
    OrcStringStats, OrcStripeFooter, OrcStripeInfo, OrcTimestampStats, OrcType, OrcTypeKind,
    StreamKind, encode_footer, encode_metadata, encode_postscript, encode_stripe_footer,
};
use super::rle::{encode_bool_rle, encode_rle_v2, write_varint_i128};

/// Default rows buffered per stripe before flushing.
pub const DEFAULT_ORC_STRIPE_ROWS: usize = 65_536;
/// Deterministic hash seed for the open-addressing string dictionary table.
const DICT_HASH_SEED: u64 = 0x4F52_435F_4449_4354;

/// Configuration options for [`OrcBatchWriter`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrcWriteOptions {
    /// Compression codec for metadata and stripe streams.
    pub codec: OrcCodec,
    /// Compression block size in bytes (`1..=64 MiB`).
    pub compression_block_size: usize,
    /// Maximum rows buffered per stripe before emitting a stripe.
    pub stripe_rows: usize,
    /// Row index stride metadata field written to `Footer`.
    pub row_index_stride: u32,
}

impl Default for OrcWriteOptions {
    fn default() -> Self {
        Self {
            codec: OrcCodec::None,
            compression_block_size: DEFAULT_ORC_BLOCK_SIZE,
            stripe_rows: DEFAULT_ORC_STRIPE_ROWS,
            row_index_stride: 10_000,
        }
    }
}

/// Flat column buffer accumulating one stripe of values with zero per-cell heap allocations.
enum StripeColBuf {
    Bool {
        present: Vec<u8>,
        non_null: Vec<u8>,
        has_null: bool,
        trues: u64,
    },
    Int {
        present: Vec<u8>,
        non_null: Vec<i64>,
        has_null: bool,
        is_i32: bool,
        is_date: bool,
    },
    Float64 {
        present: Vec<u8>,
        raw: Vec<u8>,
        has_null: bool,
        min_v: f64,
        max_v: f64,
        sum_v: f64,
        has_nan: bool,
        count: u64,
    },
    Timestamp {
        present: Vec<u8>,
        secs: Vec<i64>,
        nanos: Vec<i64>,
        has_null: bool,
        instant: bool,
        min_unix_ms: i64,
        max_unix_ms: i64,
    },
    Decimal {
        scale: i8,
        present: Vec<u8>,
        data_raw: Vec<u8>,
        scales: Vec<i64>,
        has_null: bool,
        min_v: i128,
        max_v: i128,
        count: u64,
    },
    Bytes {
        is_string: bool,
        present: Vec<u8>,
        data: Vec<u8>,
        lengths: Vec<i64>,
        has_null: bool,
    },
    List {
        present: Vec<u8>,
        lengths: Vec<i64>,
        has_null: bool,
        child: alloc::boxed::Box<StripeColBuf>,
    },
    Struct {
        present: Vec<u8>,
        has_null: bool,
        fields: Vec<StripeColBuf>,
    },
}

impl StripeColBuf {
    fn new(lt: &LogicalType) -> Self {
        match lt.unwrap_dict() {
            LogicalType::Bool => Self::Bool {
                present: Vec::new(),
                non_null: Vec::new(),
                has_null: false,
                trues: 0,
            },
            LogicalType::Int32 => Self::Int {
                present: Vec::new(),
                non_null: Vec::new(),
                has_null: false,
                is_i32: true,
                is_date: false,
            },
            LogicalType::Int64 | LogicalType::UInt64 => Self::Int {
                present: Vec::new(),
                non_null: Vec::new(),
                has_null: false,
                is_i32: false,
                is_date: false,
            },
            LogicalType::Date32 => Self::Int {
                present: Vec::new(),
                non_null: Vec::new(),
                has_null: false,
                is_i32: true,
                is_date: true,
            },
            LogicalType::Float64 => Self::Float64 {
                present: Vec::new(),
                raw: Vec::new(),
                has_null: false,
                min_v: f64::INFINITY,
                max_v: f64::NEG_INFINITY,
                sum_v: 0.0,
                has_nan: false,
                count: 0,
            },
            LogicalType::Timestamp64 { tz_id, .. } => Self::Timestamp {
                present: Vec::new(),
                secs: Vec::new(),
                nanos: Vec::new(),
                has_null: false,
                instant: *tz_id != TimezoneTable::NAIVE,
                min_unix_ms: i64::MAX,
                max_unix_ms: i64::MIN,
            },
            LogicalType::Decimal { scale, .. } => Self::Decimal {
                scale: *scale,
                present: Vec::new(),
                data_raw: Vec::new(),
                scales: Vec::new(),
                has_null: false,
                min_v: i128::MAX,
                max_v: i128::MIN,
                count: 0,
            },
            LogicalType::Binary => Self::Bytes {
                is_string: false,
                present: Vec::new(),
                data: Vec::new(),
                lengths: Vec::new(),
                has_null: false,
            },
            LogicalType::List(inner) => Self::List {
                present: Vec::new(),
                lengths: Vec::new(),
                has_null: false,
                child: alloc::boxed::Box::new(Self::new(inner)),
            },
            LogicalType::Struct(fs) => Self::Struct {
                present: Vec::new(),
                has_null: false,
                fields: fs.iter().map(|(_, t)| Self::new(t)).collect(),
            },
            LogicalType::Utf8 | LogicalType::Null => Self::Bytes {
                is_string: true,
                present: Vec::new(),
                data: Vec::new(),
                lengths: Vec::new(),
                has_null: false,
            },
            LogicalType::Variant | LogicalType::Dict { .. } => {
                unreachable!("validated in OrcBatchWriter::begin")
            }
        }
    }

    fn clear(&mut self) {
        match self {
            Self::Bool {
                present,
                non_null,
                has_null,
                trues,
            } => {
                present.clear();
                non_null.clear();
                *has_null = false;
                *trues = 0;
            }
            Self::Int {
                present,
                non_null,
                has_null,
                ..
            } => {
                present.clear();
                non_null.clear();
                *has_null = false;
            }
            Self::Float64 {
                present,
                raw,
                has_null,
                min_v,
                max_v,
                sum_v,
                has_nan,
                count,
            } => {
                present.clear();
                raw.clear();
                *has_null = false;
                *min_v = f64::INFINITY;
                *max_v = f64::NEG_INFINITY;
                *sum_v = 0.0;
                *has_nan = false;
                *count = 0;
            }
            Self::Timestamp {
                present,
                secs,
                nanos,
                has_null,
                min_unix_ms,
                max_unix_ms,
                ..
            } => {
                present.clear();
                secs.clear();
                nanos.clear();
                *has_null = false;
                *min_unix_ms = i64::MAX;
                *max_unix_ms = i64::MIN;
            }
            Self::Decimal {
                present,
                data_raw,
                scales,
                has_null,
                min_v,
                max_v,
                count,
                ..
            } => {
                present.clear();
                data_raw.clear();
                scales.clear();
                *has_null = false;
                *min_v = i128::MAX;
                *max_v = i128::MIN;
                *count = 0;
            }
            Self::Bytes {
                present,
                data,
                lengths,
                has_null,
                ..
            } => {
                present.clear();
                data.clear();
                lengths.clear();
                *has_null = false;
            }
            Self::List {
                present,
                lengths,
                has_null,
                child,
            } => {
                present.clear();
                lengths.clear();
                *has_null = false;
                child.clear();
            }
            Self::Struct {
                present,
                has_null,
                fields,
            } => {
                present.clear();
                *has_null = false;
                for f in fields {
                    f.clear();
                }
            }
        }
    }

    #[inline]
    fn push_ts_ns(&mut self, ns_total: i64) {
        if let Self::Timestamp {
            present,
            secs,
            nanos,
            min_unix_ms,
            max_unix_ms,
            ..
        } = self
        {
            present.push(1);
            let unix_sec = ns_total.div_euclid(1_000_000_000);
            let sub_ns = ns_total.rem_euclid(1_000_000_000) as u64;
            secs.push(unix_sec - ORC_EPOCH_SECONDS);
            nanos.push(encode_orc_nanos(sub_ns) as i64);
            let ms = ns_total.div_euclid(1_000_000);
            *min_unix_ms = (*min_unix_ms).min(ms);
            *max_unix_ms = (*max_unix_ms).max(ms);
        }
    }

    #[inline]
    fn push_f64(&mut self, x: f64) {
        if let Self::Float64 {
            present,
            raw,
            min_v,
            max_v,
            sum_v,
            has_nan,
            count,
            ..
        } = self
        {
            present.push(1);
            raw.extend_from_slice(&x.to_le_bytes());
            if x.is_nan() {
                *has_nan = true;
            } else {
                *min_v = min_v.min(x);
                *max_v = max_v.max(x);
                *sum_v += x;
            }
            *count += 1;
        }
    }

    #[inline]
    fn push_dec(&mut self, value: i128, vs: i8) -> Result<(), WriteError> {
        if let Self::Decimal {
            scale,
            present,
            data_raw,
            scales,
            min_v,
            max_v,
            count,
            ..
        } = self
        {
            let rescaled = if vs == *scale {
                value
            } else if *scale > vs {
                let diff = i16::from(*scale)
                    .checked_sub(i16::from(vs))
                    .and_then(|d| u32::try_from(d).ok())
                    .ok_or(WriteError::UnsupportedValue("ORC decimal scale overflow"))?;
                let pow = 10i128
                    .checked_pow(diff)
                    .ok_or(WriteError::UnsupportedValue("ORC decimal scale overflow"))?;
                value
                    .checked_mul(pow)
                    .ok_or(WriteError::UnsupportedValue("ORC decimal overflow"))?
            } else {
                let diff = i16::from(vs)
                    .checked_sub(i16::from(*scale))
                    .and_then(|d| u32::try_from(d).ok())
                    .ok_or(WriteError::UnsupportedValue("ORC decimal scale overflow"))?;
                let pow = 10i128
                    .checked_pow(diff)
                    .ok_or(WriteError::UnsupportedValue("ORC decimal scale overflow"))?;
                value / pow
            };
            present.push(1);
            write_varint_i128(rescaled, data_raw);
            scales.push(i64::from(*scale));
            *min_v = (*min_v).min(rescaled);
            *max_v = (*max_v).max(rescaled);
            *count += 1;
        }
        Ok(())
    }

    #[inline]
    fn push_null(&mut self) {
        match self {
            Self::Bool {
                present, has_null, ..
            }
            | Self::Int {
                present, has_null, ..
            }
            | Self::Float64 {
                present, has_null, ..
            }
            | Self::Timestamp {
                present, has_null, ..
            }
            | Self::Decimal {
                present, has_null, ..
            }
            | Self::Bytes {
                present, has_null, ..
            }
            | Self::List {
                present, has_null, ..
            }
            | Self::Struct {
                present, has_null, ..
            } => {
                present.push(0);
                *has_null = true;
            }
        }
    }

    /// Appends rows `range_start..range_end` (logical indices into `sel` if present, else physical)
    /// directly from `col` without constructing `ScalarValue` on primitive/string/dict columns.
    fn append_column_slice(
        &mut self,
        col: &ColumnVector<'_>,
        sel: Option<&[u32]>,
        start: usize,
        end: usize,
    ) -> Result<(), WriteError> {
        let len = end - start;
        if len == 0 {
            return Ok(());
        }
        let bm = col.validity();
        let row_at = |i: usize| sel.map_or(i, |s| s[i] as usize);
        let all_valid = bm.is_none();

        match (self, &col.data) {
            (
                Self::Bool {
                    present,
                    non_null,
                    has_null,
                    trues,
                },
                ColumnData::FlatBool(vals),
            ) => {
                present.reserve(len);
                non_null.reserve(len);
                if all_valid && sel.is_none() {
                    present.resize(present.len() + len, 1);
                    for &b in &vals[start..end] {
                        let bit = u8::from(b != 0);
                        non_null.push(bit);
                        *trues += u64::from(bit);
                    }
                } else {
                    for i in start..end {
                        let r = row_at(i);
                        if bm.is_none_or(|m| m.is_valid(r)) {
                            let bit = u8::from(vals[r] != 0);
                            present.push(1);
                            non_null.push(bit);
                            *trues += u64::from(bit);
                        } else {
                            present.push(0);
                            *has_null = true;
                        }
                    }
                }
                Ok(())
            }
            (
                Self::Int {
                    present,
                    non_null,
                    has_null,
                    is_i32: true,
                    ..
                },
                ColumnData::FlatI32(vals),
            ) => {
                present.reserve(len);
                non_null.reserve(len);
                if all_valid && sel.is_none() {
                    present.resize(present.len() + len, 1);
                    non_null.extend(vals[start..end].iter().map(|&x| i64::from(x)));
                } else {
                    for i in start..end {
                        let r = row_at(i);
                        if bm.is_none_or(|m| m.is_valid(r)) {
                            present.push(1);
                            non_null.push(i64::from(vals[r]));
                        } else {
                            present.push(0);
                            *has_null = true;
                        }
                    }
                }
                Ok(())
            }
            (
                Self::Int {
                    present,
                    non_null,
                    has_null,
                    is_i32: false,
                    is_date: false,
                },
                ColumnData::FlatI64(vals),
            ) => {
                present.reserve(len);
                non_null.reserve(len);
                if all_valid && sel.is_none() {
                    present.resize(present.len() + len, 1);
                    non_null.extend_from_slice(&vals[start..end]);
                } else {
                    for i in start..end {
                        let r = row_at(i);
                        if bm.is_none_or(|m| m.is_valid(r)) {
                            present.push(1);
                            non_null.push(vals[r]);
                        } else {
                            present.push(0);
                            *has_null = true;
                        }
                    }
                }
                Ok(())
            }
            (
                Self::Int {
                    present,
                    non_null,
                    has_null,
                    is_i32: false,
                    is_date: false,
                },
                ColumnData::FlatU64(vals),
            ) => {
                present.reserve(len);
                non_null.reserve(len);
                for i in start..end {
                    let r = row_at(i);
                    if bm.is_none_or(|m| m.is_valid(r)) {
                        let x = i64::try_from(vals[r]).map_err(|_| {
                            WriteError::UnsupportedValue(
                                "ORC LONG cannot represent UInt64 > i64::MAX",
                            )
                        })?;
                        present.push(1);
                        non_null.push(x);
                    } else {
                        present.push(0);
                        *has_null = true;
                    }
                }
                Ok(())
            }
            (dst @ Self::Float64 { .. }, ColumnData::FlatF64(vals)) => {
                if let Self::Float64 {
                    present,
                    raw,
                    has_null,
                    ..
                } = dst
                {
                    present.reserve(len);
                    raw.reserve(len * 8);
                    let _ = has_null;
                }
                if all_valid && sel.is_none() {
                    for &x in &vals[start..end] {
                        dst.push_f64(x);
                    }
                } else {
                    for i in start..end {
                        let r = row_at(i);
                        if bm.is_none_or(|m| m.is_valid(r)) {
                            dst.push_f64(vals[r]);
                        } else {
                            dst.push_null();
                        }
                    }
                }
                Ok(())
            }
            (dst @ Self::Timestamp { .. }, ColumnData::FlatI64(vals)) => {
                let unit = match col.logical_type.unwrap_dict() {
                    LogicalType::Timestamp64 { unit, .. } => *unit,
                    _ => TimeUnit::Nanosecond,
                };
                for i in start..end {
                    let r = row_at(i);
                    if bm.is_none_or(|m| m.is_valid(r)) {
                        let ns = match unit {
                            TimeUnit::Second => i128::from(vals[r]) * 1_000_000_000,
                            TimeUnit::Millisecond => i128::from(vals[r]) * 1_000_000,
                            TimeUnit::Microsecond => i128::from(vals[r]) * 1_000,
                            TimeUnit::Nanosecond => i128::from(vals[r]),
                        };
                        let ns64 = i64::try_from(ns)
                            .map_err(|_| WriteError::UnsupportedValue("ORC timestamp overflow"))?;
                        dst.push_ts_ns(ns64);
                    } else {
                        dst.push_null();
                    }
                }
                Ok(())
            }
            (dst @ Self::Decimal { .. }, ColumnData::FlatI32(vals)) => {
                let vs = match col.logical_type.unwrap_dict() {
                    LogicalType::Decimal { scale, .. } => *scale,
                    _ => 0,
                };
                for i in start..end {
                    let r = row_at(i);
                    if bm.is_none_or(|m| m.is_valid(r)) {
                        dst.push_dec(i128::from(vals[r]), vs)?;
                    } else {
                        dst.push_null();
                    }
                }
                Ok(())
            }
            (dst @ Self::Decimal { .. }, ColumnData::FlatI64(vals)) => {
                let vs = match col.logical_type.unwrap_dict() {
                    LogicalType::Decimal { scale, .. } => *scale,
                    _ => 0,
                };
                for i in start..end {
                    let r = row_at(i);
                    if bm.is_none_or(|m| m.is_valid(r)) {
                        dst.push_dec(i128::from(vals[r]), vs)?;
                    } else {
                        dst.push_null();
                    }
                }
                Ok(())
            }
            (dst @ Self::Decimal { .. }, ColumnData::FlatI128(vals)) => {
                let vs = match col.logical_type.unwrap_dict() {
                    LogicalType::Decimal { scale, .. } => *scale,
                    _ => 0,
                };
                for i in start..end {
                    let r = row_at(i);
                    if bm.is_none_or(|m| m.is_valid(r)) {
                        dst.push_dec(vals[r], vs)?;
                    } else {
                        dst.push_null();
                    }
                }
                Ok(())
            }
            (
                Self::Bytes {
                    present,
                    data,
                    lengths,
                    has_null,
                    ..
                },
                ColumnData::StringView { views, buffers },
            ) => {
                present.reserve(len);
                lengths.reserve(len);
                let bufs = buffers.as_slice();
                if all_valid && sel.is_none() {
                    present.resize(present.len() + len, 1);
                    for sv in &views[start..end] {
                        let b = sv.as_bytes(bufs);
                        data.extend_from_slice(b);
                        lengths.push(b.len() as i64);
                    }
                } else {
                    for i in start..end {
                        let r = row_at(i);
                        if bm.is_none_or(|m| m.is_valid(r)) {
                            let b = views[r].as_bytes(bufs);
                            present.push(1);
                            data.extend_from_slice(b);
                            lengths.push(b.len() as i64);
                        } else {
                            present.push(0);
                            *has_null = true;
                        }
                    }
                }
                Ok(())
            }
            (
                Self::Bytes {
                    present,
                    data,
                    lengths,
                    has_null,
                    ..
                },
                ColumnData::Dictionary { keys, values },
            ) => {
                present.reserve(len);
                lengths.reserve(len);
                if let ColumnData::StringView { views, buffers } = &values.data {
                    let bufs = buffers.as_slice();
                    let dv = values.validity();
                    for i in start..end {
                        let r = row_at(i);
                        if bm.is_none_or(|m| m.is_valid(r)) {
                            let k = match keys {
                                DictKeys::U16(v) => v[r] as usize,
                                DictKeys::U32(v) => v[r] as usize,
                            };
                            if dv.is_none_or(|m| m.is_valid(k)) {
                                let b = views[k].as_bytes(bufs);
                                present.push(1);
                                data.extend_from_slice(b);
                                lengths.push(b.len() as i64);
                            } else {
                                present.push(0);
                                *has_null = true;
                            }
                        } else {
                            present.push(0);
                            *has_null = true;
                        }
                    }
                    Ok(())
                } else {
                    Err(WriteError::UnsupportedValue(
                        "expected string/binary dictionary for ORC STRING/BINARY",
                    ))
                }
            }
            (dst, _) => {
                for i in start..end {
                    let r = row_at(i);
                    let sv = col.slice_row_typed_scalar(r);
                    dst.push_scalar(&sv)?;
                }
                Ok(())
            }
        }
    }

    fn push_scalar(&mut self, val: &ScalarValue) -> Result<(), WriteError> {
        if val.is_null_or_absent() {
            self.push_null();
            return Ok(());
        }
        match self {
            Self::Bool {
                present,
                non_null,
                trues,
                ..
            } => {
                let ScalarValue::Bool(b) = val else {
                    return Err(WriteError::UnsupportedValue(
                        "expected boolean for ORC BOOL",
                    ));
                };
                present.push(1);
                non_null.push(u8::from(*b));
                *trues += u64::from(*b);
            }
            Self::Int {
                present,
                non_null,
                is_i32,
                is_date,
                ..
            } => {
                let v = if *is_date {
                    let ScalarValue::Date32(d) = val else {
                        return Err(WriteError::UnsupportedValue("expected date32 for ORC DATE"));
                    };
                    i64::from(*d)
                } else if *is_i32 {
                    match val {
                        ScalarValue::Int32(x) => i64::from(*x),
                        ScalarValue::Int64(x) => i64::from(
                            i32::try_from(*x)
                                .map_err(|_| WriteError::UnsupportedValue("ORC INT32 overflow"))?,
                        ),
                        _ => {
                            return Err(WriteError::UnsupportedValue("expected int32 for ORC INT"));
                        }
                    }
                } else {
                    match val {
                        ScalarValue::Int64(x) => *x,
                        ScalarValue::Int32(x) => i64::from(*x),
                        ScalarValue::UInt64(x) => i64::try_from(*x).map_err(|_| {
                            WriteError::UnsupportedValue(
                                "ORC LONG cannot represent UInt64 > i64::MAX",
                            )
                        })?,
                        _ => {
                            return Err(WriteError::UnsupportedValue(
                                "expected int64 for ORC LONG",
                            ));
                        }
                    }
                };
                present.push(1);
                non_null.push(v);
            }
            Self::Float64 { .. } => {
                let x = match val {
                    ScalarValue::Float64(x) => *x,
                    ScalarValue::Int64(x) => *x as f64,
                    ScalarValue::Int32(x) => f64::from(*x),
                    _ => {
                        return Err(WriteError::UnsupportedValue(
                            "expected float64 for ORC DOUBLE",
                        ));
                    }
                };
                self.push_f64(x);
            }
            Self::Timestamp { .. } => {
                let ScalarValue::Timestamp64 { ticks, unit, .. } = val else {
                    return Err(WriteError::UnsupportedValue(
                        "expected timestamp for ORC TIMESTAMP",
                    ));
                };
                let ns = match unit {
                    TimeUnit::Second => i128::from(*ticks) * 1_000_000_000,
                    TimeUnit::Millisecond => i128::from(*ticks) * 1_000_000,
                    TimeUnit::Microsecond => i128::from(*ticks) * 1_000,
                    TimeUnit::Nanosecond => i128::from(*ticks),
                };
                let ns64 = i64::try_from(ns)
                    .map_err(|_| WriteError::UnsupportedValue("ORC timestamp overflow"))?;
                self.push_ts_ns(ns64);
            }
            Self::Decimal { .. } => {
                let ScalarValue::Decimal128 {
                    value, scale: vs, ..
                } = val
                else {
                    return Err(WriteError::UnsupportedValue(
                        "expected decimal for ORC DECIMAL",
                    ));
                };
                self.push_dec(*value, *vs)?;
            }
            Self::Bytes {
                is_string,
                present,
                data,
                lengths,
                ..
            } => {
                let bytes = if *is_string {
                    let ScalarValue::Utf8(s) = val else {
                        return Err(WriteError::UnsupportedValue(
                            "expected utf8 string for ORC STRING",
                        ));
                    };
                    s.as_bytes()
                } else {
                    let ScalarValue::Binary(b) = val else {
                        return Err(WriteError::UnsupportedValue(
                            "expected binary for ORC BINARY",
                        ));
                    };
                    b.as_slice()
                };
                present.push(1);
                data.extend_from_slice(bytes);
                lengths.push(bytes.len() as i64);
            }
            Self::List {
                present,
                lengths,
                child,
                ..
            } => {
                let ScalarValue::List(items) = val else {
                    return Err(WriteError::UnsupportedValue("expected list for ORC LIST"));
                };
                let n = i64::from(
                    u32::try_from(items.len())
                        .map_err(|_| WriteError::UnsupportedValue("ORC list too large"))?,
                );
                present.push(1);
                lengths.push(n);
                for item in items {
                    child.push_scalar(item)?;
                }
            }
            Self::Struct {
                present, fields, ..
            } => {
                let ScalarValue::Struct(pairs) = val else {
                    return Err(WriteError::UnsupportedValue(
                        "expected struct for ORC STRUCT",
                    ));
                };
                present.push(1);
                for (fi, fbuf) in fields.iter_mut().enumerate() {
                    if let Some((_, fv)) = pairs.get(fi) {
                        fbuf.push_scalar(fv)?;
                    } else {
                        fbuf.push_null();
                    }
                }
            }
        }
        Ok(())
    }
}

/// Streaming Apache ORC v0.12 columnar writer.
pub struct OrcBatchWriter {
    opts: OrcWriteOptions,
    types: Vec<OrcType>,
    col_bufs: Vec<StripeColBuf>,
    buffered_rows: usize,
    total_rows: u64,
    offset: u64,
    stripes: Vec<OrcStripeInfo>,
    stripe_stats: Vec<Vec<OrcColumnStats>>,
    file_stats: Vec<OrcColumnStats>,
    comp_tmp: Vec<u8>,
    enc_tmp: Vec<u8>,
    started: bool,
    finished: bool,
}

impl OrcBatchWriter {
    /// Creates an [`OrcBatchWriter`] from [`WriteOptions`] (default uncompressed ORC v0.12).
    pub fn new(_opts: WriteOptions) -> Result<Self, WriteError> {
        Self::with_options(OrcWriteOptions::default())
    }

    /// Creates an [`OrcBatchWriter`] with explicit [`OrcWriteOptions`].
    pub fn with_options(opts: OrcWriteOptions) -> Result<Self, WriteError> {
        validate_block_size(opts.compression_block_size as u64).map_err(map_orc_write_err)?;
        if opts.stripe_rows == 0 {
            return Err(WriteError::BadOption("ORC stripe_rows must be >= 1"));
        }
        if opts.codec == OrcCodec::Lzo {
            return Err(WriteError::BadOption("ORC LZO codec is not supported"));
        }
        Ok(Self {
            opts,
            types: Vec::new(),
            col_bufs: Vec::new(),
            buffered_rows: 0,
            total_rows: 0,
            offset: 0,
            stripes: Vec::new(),
            stripe_stats: Vec::new(),
            file_stats: Vec::new(),
            comp_tmp: Vec::new(),
            enc_tmp: Vec::new(),
            started: false,
            finished: false,
        })
    }

    fn flush_stripe(&mut self, out: &mut dyn ByteWrite) -> Result<(), WriteError> {
        if self.buffered_rows == 0 {
            return Ok(());
        }
        let stripe_offset = self.offset;
        let num_types = self.types.len();
        let mut streams: Vec<OrcStream> = Vec::new();
        let mut encodings: Vec<OrcColumnEncoding> = vec![
            OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            };
            num_types
        ];
        let mut stats: Vec<OrcColumnStats> = vec![OrcColumnStats::default(); num_types];
        stats[0] = OrcColumnStats {
            number_of_values: Some(self.buffered_rows as u64),
            has_null: Some(false),
            ..Default::default()
        };

        let mut data_bytes = Vec::new();
        let mut scratch = Vec::new();
        let mut next_type_id = 1usize;
        for buf in &self.col_bufs {
            encode_col_buf(
                buf,
                &mut next_type_id,
                &self.opts,
                &mut streams,
                &mut encodings,
                &mut stats,
                &mut data_bytes,
                &mut self.enc_tmp,
                &mut self.comp_tmp,
                &mut scratch,
            )?;
        }

        let sf = OrcStripeFooter {
            streams,
            columns: encodings,
            writer_timezone: None,
        };
        let sf_plain = encode_stripe_footer(&sf);
        compress_orc_stream_with_tmp(
            &sf_plain,
            self.opts.codec,
            self.opts.compression_block_size,
            &mut self.enc_tmp,
            &mut self.comp_tmp,
        )
        .map_err(map_orc_write_err)?;

        out.write_all(&data_bytes)?;
        out.write_all(&self.enc_tmp)?;
        self.offset = self
            .offset
            .saturating_add(data_bytes.len() as u64)
            .saturating_add(self.enc_tmp.len() as u64);

        self.stripes.push(OrcStripeInfo {
            offset: stripe_offset,
            index_length: 0,
            data_length: data_bytes.len() as u64,
            footer_length: self.enc_tmp.len() as u64,
            number_of_rows: self.buffered_rows as u64,
        });

        for (acc, cur) in self.file_stats.iter_mut().zip(&stats) {
            merge_col_stats(acc, cur);
        }
        self.stripe_stats.push(stats);
        self.total_rows = self.total_rows.saturating_add(self.buffered_rows as u64);
        self.buffered_rows = 0;
        for b in &mut self.col_bufs {
            b.clear();
        }
        Ok(())
    }
}

impl FormatBatchWriter for OrcBatchWriter {
    fn format(&self) -> FormatId {
        FormatId::Orc
    }

    fn begin(
        &mut self,
        column_names: &[&str],
        schema: &[LogicalType],
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if self.started {
            return Err(WriteError::BadOption("OrcBatchWriter::begin called twice"));
        }
        if column_names.len() != schema.len() {
            return Err(WriteError::BadOption(
                "ORC column_names and schema length mismatch",
            ));
        }
        let mut seen = BTreeSet::new();
        for &name in column_names {
            if !seen.insert(name) {
                return Err(WriteError::BadOption("ORC duplicate column name"));
            }
        }
        let mut types = vec![OrcType {
            kind: OrcTypeKind::Struct,
            subtypes: Vec::new(),
            field_names: Vec::new(),
            maximum_length: None,
            precision: None,
            scale: None,
        }];
        let mut col_bufs = Vec::with_capacity(schema.len());
        for (name, lt) in column_names.iter().zip(schema) {
            let cid = append_orc_type(&mut types, lt)?;
            types[0].subtypes.push(cid as u32);
            types[0].field_names.push(String::from(*name));
            col_bufs.push(StripeColBuf::new(lt));
        }
        out.write_all(ORC_MAGIC)?;
        self.types = types;
        self.col_bufs = col_bufs;
        self.file_stats = vec![OrcColumnStats::default(); self.types.len()];
        self.offset = ORC_MAGIC.len() as u64;
        self.started = true;
        Ok(())
    }

    fn write_batch(
        &mut self,
        batch: &VectorBatch<'_>,
        out: &mut dyn ByteWrite,
    ) -> Result<(), WriteError> {
        if !self.started || self.finished {
            return Err(WriteError::BadOption(
                "OrcBatchWriter::write_batch called in invalid state",
            ));
        }
        if batch.columns.len() != self.col_bufs.len() {
            return Err(WriteError::BadOption(
                "ORC batch column count does not match schema",
            ));
        }
        let total = batch.len();
        let sel = batch.sel.as_deref();
        let mut pos = 0usize;
        while pos < total {
            let room = self.opts.stripe_rows - self.buffered_rows;
            let take = (total - pos).min(room);
            for (ci, cbuf) in self.col_bufs.iter_mut().enumerate() {
                cbuf.append_column_slice(&batch.columns[ci], sel, pos, pos + take)?;
            }
            self.buffered_rows += take;
            pos += take;
            if self.buffered_rows >= self.opts.stripe_rows {
                self.flush_stripe(out)?;
            }
        }
        Ok(())
    }

    fn finish(&mut self, out: &mut dyn ByteWrite) -> Result<WriteReport, WriteError> {
        if !self.started || self.finished {
            return Ok(WriteReport::default());
        }
        self.finished = true;
        self.flush_stripe(out)?;

        let content_length = self.offset.saturating_sub(ORC_MAGIC.len() as u64);

        let meta_plain = encode_metadata(&OrcMetadata {
            stripe_stats: core::mem::take(&mut self.stripe_stats),
        });
        let mut meta_len = 0u64;
        if !self.stripes.is_empty() {
            compress_orc_stream_with_tmp(
                &meta_plain,
                self.opts.codec,
                self.opts.compression_block_size,
                &mut self.enc_tmp,
                &mut self.comp_tmp,
            )
            .map_err(map_orc_write_err)?;
            out.write_all(&self.enc_tmp)?;
            meta_len = self.enc_tmp.len() as u64;
            self.offset = self.offset.saturating_add(meta_len);
        }

        let footer = OrcFooter {
            header_length: ORC_MAGIC.len() as u64,
            content_length,
            stripes: core::mem::take(&mut self.stripes),
            types: core::mem::take(&mut self.types),
            number_of_rows: self.total_rows,
            statistics: core::mem::take(&mut self.file_stats),
            row_index_stride: self.opts.row_index_stride,
            writer: 0,
        };
        let footer_plain = encode_footer(&footer);
        compress_orc_stream_with_tmp(
            &footer_plain,
            self.opts.codec,
            self.opts.compression_block_size,
            &mut self.enc_tmp,
            &mut self.comp_tmp,
        )
        .map_err(map_orc_write_err)?;
        let footer_len = self.enc_tmp.len() as u64;
        out.write_all(&self.enc_tmp)?;

        let ps = OrcPostScript {
            footer_length: footer_len,
            compression: self.opts.codec,
            compression_block_size: self.opts.compression_block_size as u64,
            version: vec![0, 12],
            metadata_length: meta_len,
            writer_version: 6,
            stripe_statistics_length: 0,
            magic: String::from("ORC"),
        };
        let ps_bytes = encode_postscript(&ps);
        let ps_len = u8::try_from(ps_bytes.len())
            .map_err(|_| WriteError::UnsupportedValue("ORC PostScript exceeds 255 bytes"))?;
        out.write_all(&ps_bytes)?;
        out.write_all(&[ps_len])?;

        Ok(WriteReport {
            bytes_written: self
                .offset
                .saturating_add(footer_len)
                .saturating_add(ps_bytes.len() as u64 + 1),
            ..WriteReport::default()
        })
    }
}

fn append_orc_type(types: &mut Vec<OrcType>, lt: &LogicalType) -> Result<usize, WriteError> {
    let id = types.len();
    match lt.unwrap_dict() {
        LogicalType::Bool => types.push(prim_type(OrcTypeKind::Boolean)),
        LogicalType::Int32 => types.push(prim_type(OrcTypeKind::Int)),
        LogicalType::Int64 | LogicalType::UInt64 => types.push(prim_type(OrcTypeKind::Long)),
        LogicalType::Float64 => types.push(prim_type(OrcTypeKind::Double)),
        LogicalType::Date32 => types.push(prim_type(OrcTypeKind::Date)),
        LogicalType::Timestamp64 { tz_id, .. } => {
            types.push(prim_type(if *tz_id == TimezoneTable::NAIVE {
                OrcTypeKind::Timestamp
            } else {
                OrcTypeKind::TimestampInstant
            }))
        }
        LogicalType::Decimal { precision, scale } => {
            if *precision == 0 || *precision > 38 || *scale < 0 || (*scale as u8) > *precision {
                return Err(WriteError::UnsupportedValue(
                    "ORC Decimal requires 1 <= precision <= 38 and 0 <= scale <= precision",
                ));
            }
            types.push(OrcType {
                kind: OrcTypeKind::Decimal,
                subtypes: Vec::new(),
                field_names: Vec::new(),
                maximum_length: None,
                precision: Some(u32::from(*precision)),
                scale: Some(u32::from(*scale as u8)),
            });
        }
        LogicalType::Binary => types.push(prim_type(OrcTypeKind::Binary)),
        LogicalType::Utf8 | LogicalType::Null => types.push(prim_type(OrcTypeKind::String)),
        LogicalType::Variant => {
            return Err(WriteError::UnsupportedValue(
                "ORC writer does not support Variant columns",
            ));
        }
        LogicalType::List(inner) => {
            types.push(prim_type(OrcTypeKind::List));
            let cid = append_orc_type(types, inner)?;
            types[id].subtypes.push(cid as u32);
        }
        LogicalType::Struct(fields) => {
            types.push(prim_type(OrcTypeKind::Struct));
            let mut seen = BTreeSet::new();
            for (name, fty) in fields.iter() {
                if !seen.insert(name.as_ref()) {
                    return Err(WriteError::UnsupportedValue(
                        "duplicate field name in nested ORC struct",
                    ));
                }
                let cid = append_orc_type(types, fty)?;
                types[id].subtypes.push(cid as u32);
                types[id].field_names.push(name.to_string());
            }
        }
        LogicalType::Dict { .. } => unreachable!(),
    }
    Ok(id)
}

const fn prim_type(kind: OrcTypeKind) -> OrcType {
    OrcType {
        kind,
        subtypes: Vec::new(),
        field_names: Vec::new(),
        maximum_length: None,
        precision: None,
        scale: None,
    }
}

#[allow(clippy::too_many_arguments)]
fn push_stream(
    col_id: u32,
    kind: StreamKind,
    raw: &[u8],
    opts: &OrcWriteOptions,
    streams: &mut Vec<OrcStream>,
    data_bytes: &mut Vec<u8>,
    enc_tmp: &mut Vec<u8>,
    comp_tmp: &mut Vec<u8>,
) -> Result<(), WriteError> {
    compress_orc_stream_with_tmp(
        raw,
        opts.codec,
        opts.compression_block_size,
        enc_tmp,
        comp_tmp,
    )
    .map_err(map_orc_write_err)?;
    data_bytes.extend_from_slice(enc_tmp);
    streams.push(OrcStream {
        kind,
        column: col_id,
        length: enc_tmp.len() as u64,
    });
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn write_present_if_needed(
    col_id: u32,
    present: &[u8],
    has_null: bool,
    opts: &OrcWriteOptions,
    streams: &mut Vec<OrcStream>,
    data_bytes: &mut Vec<u8>,
    enc_tmp: &mut Vec<u8>,
    comp_tmp: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    if !has_null {
        return Ok(());
    }
    scratch.clear();
    encode_bool_rle(present, scratch);
    push_stream(
        col_id,
        StreamKind::Present,
        scratch,
        opts,
        streams,
        data_bytes,
        enc_tmp,
        comp_tmp,
    )
}

/// Single-probe open-addressing dictionary encoder backed by flat byte storage (zero `BTreeMap`,
/// zero per-string allocation). Returns `Some((dict_data, dict_lens, idxs))` when cardinality is
/// below 50% and fits within `u16::MAX` entries.
fn try_build_string_dict(data: &[u8], lengths: &[i64]) -> Option<(Vec<u8>, Vec<i64>, Vec<i64>)> {
    let n = lengths.len();
    if n < 4 {
        return None;
    }
    let max_entries = (n / 2).min(u16::MAX as usize);
    if max_entries == 0 {
        return None;
    }
    // Power-of-two table with <= 50% load factor at `max_entries`.
    let table_cap = max_entries.checked_mul(2)?.next_power_of_two().max(16);
    let mask = table_cap - 1;
    let mut slots = vec![u32::MAX; table_cap];
    let mut dict_spans: Vec<(u32, u32)> = Vec::new();
    let mut dict_data = Vec::new();
    let mut dict_lens = Vec::new();
    let mut idxs = Vec::with_capacity(n);

    let mut pos = 0usize;
    for &l in lengths {
        let slen = l as usize;
        let slice = &data[pos..pos + slen];
        pos += slen;
        let h = hash_bytes(slice, DICT_HASH_SEED) as usize;
        let mut slot = h & mask;
        loop {
            let entry = slots[slot];
            if entry == u32::MAX {
                if dict_lens.len() >= max_entries {
                    return None;
                }
                let id = dict_lens.len() as u32;
                let off = u32::try_from(dict_data.len()).ok()?;
                let end = off.checked_add(u32::try_from(slen).ok()?)?;
                dict_data.extend_from_slice(slice);
                dict_lens.push(l);
                dict_spans.push((off, end));
                slots[slot] = id;
                idxs.push(i64::from(id));
                break;
            }
            let (s, e) = dict_spans[entry as usize];
            if &dict_data[s as usize..e as usize] == slice {
                idxs.push(i64::from(entry));
                break;
            }
            slot = (slot + 1) & mask;
        }
    }
    (!dict_lens.is_empty()).then_some((dict_data, dict_lens, idxs))
}

#[allow(clippy::too_many_arguments)]
fn encode_col_buf(
    buf: &StripeColBuf,
    next_type_id: &mut usize,
    opts: &OrcWriteOptions,
    streams: &mut Vec<OrcStream>,
    encodings: &mut [OrcColumnEncoding],
    stats: &mut [OrcColumnStats],
    data_bytes: &mut Vec<u8>,
    enc_tmp: &mut Vec<u8>,
    comp_tmp: &mut Vec<u8>,
    scratch: &mut Vec<u8>,
) -> Result<(), WriteError> {
    let tid = *next_type_id;
    *next_type_id += 1;
    let cid = tid as u32;

    match buf {
        StripeColBuf::Bool {
            present,
            non_null,
            has_null,
            trues,
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            scratch.clear();
            encode_bool_rle(non_null, scratch);
            push_stream(
                cid,
                StreamKind::Data,
                scratch,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            stats[tid] = OrcColumnStats {
                number_of_values: Some(non_null.len() as u64),
                bucket_stats: Some(OrcBucketStats {
                    true_count: Some(*trues),
                }),
                has_null: Some(*has_null),
                ..Default::default()
            };
        }
        StripeColBuf::Int {
            present,
            non_null,
            has_null,
            is_date,
            ..
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            scratch.clear();
            encode_rle_v2(non_null, true, scratch);
            push_stream(
                cid,
                StreamKind::Data,
                scratch,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            encodings[tid] = OrcColumnEncoding {
                kind: ColumnEncodingKind::DirectV2,
                dictionary_size: 0,
            };
            if *is_date {
                let (mut min_v, mut max_v) = (i32::MAX, i32::MIN);
                for &x in non_null {
                    let d = x as i32;
                    min_v = min_v.min(d);
                    max_v = max_v.max(d);
                }
                stats[tid] = OrcColumnStats {
                    number_of_values: Some(non_null.len() as u64),
                    date_stats: (!non_null.is_empty()).then_some(OrcDateStats {
                        minimum: Some(min_v),
                        maximum: Some(max_v),
                    }),
                    has_null: Some(*has_null),
                    ..Default::default()
                };
            } else {
                let (mut min_v, mut max_v, mut sum_v, mut sum_ok) =
                    (i64::MAX, i64::MIN, 0i64, true);
                for &x in non_null {
                    min_v = min_v.min(x);
                    max_v = max_v.max(x);
                    if sum_ok {
                        match sum_v.checked_add(x) {
                            Some(s) => sum_v = s,
                            None => sum_ok = false,
                        }
                    }
                }
                stats[tid] = OrcColumnStats {
                    number_of_values: Some(non_null.len() as u64),
                    int_stats: (!non_null.is_empty()).then_some(OrcIntStats {
                        minimum: Some(min_v),
                        maximum: Some(max_v),
                        sum: sum_ok.then_some(sum_v),
                    }),
                    has_null: Some(*has_null),
                    ..Default::default()
                };
            }
        }
        StripeColBuf::Float64 {
            present,
            raw,
            has_null,
            min_v,
            max_v,
            sum_v,
            has_nan,
            count,
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            push_stream(
                cid,
                StreamKind::Data,
                raw,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            let double_stats = (*count > 0 && (min_v.is_finite() || max_v.is_finite())).then_some(
                OrcDoubleStats {
                    minimum: (*min_v <= *max_v).then_some(*min_v),
                    maximum: (*min_v <= *max_v).then_some(*max_v),
                    sum: (!*has_nan && sum_v.is_finite()).then_some(*sum_v),
                },
            );
            stats[tid] = OrcColumnStats {
                number_of_values: Some(*count),
                double_stats,
                has_null: Some(*has_null),
                ..Default::default()
            };
        }
        StripeColBuf::Timestamp {
            present,
            secs,
            nanos,
            has_null,
            instant,
            min_unix_ms,
            max_unix_ms,
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            scratch.clear();
            encode_rle_v2(secs, true, scratch);
            push_stream(
                cid,
                StreamKind::Data,
                scratch,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            scratch.clear();
            encode_rle_v2(nanos, false, scratch);
            push_stream(
                cid,
                StreamKind::Secondary,
                scratch,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            // Per Apache ORC v0.12: fields 1-2 (`minimum`/`maximum`) are ORC-epoch ms;
            // fields 3-4 (`minimumUtc`/`maximumUtc`) are Unix-epoch ms for TIMESTAMP_INSTANT only.
            let timestamp_stats = (!secs.is_empty()).then_some(OrcTimestampStats {
                minimum: Some(min_unix_ms.saturating_sub(ORC_EPOCH_MS)),
                maximum: Some(max_unix_ms.saturating_sub(ORC_EPOCH_MS)),
                minimum_utc: (*instant).then_some(*min_unix_ms),
                maximum_utc: (*instant).then_some(*max_unix_ms),
            });
            stats[tid] = OrcColumnStats {
                number_of_values: Some(secs.len() as u64),
                timestamp_stats,
                has_null: Some(*has_null),
                ..Default::default()
            };
        }
        StripeColBuf::Decimal {
            scale,
            present,
            data_raw,
            scales,
            has_null,
            min_v,
            max_v,
            count,
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            push_stream(
                cid,
                StreamKind::Data,
                data_raw,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            scratch.clear();
            encode_rle_v2(scales, true, scratch);
            push_stream(
                cid,
                StreamKind::Secondary,
                scratch,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            let decimal_stats = (*count > 0).then(|| {
                let mut min_s = String::new();
                let mut max_s = String::new();
                format_decimal128(*min_v, *scale, &mut min_s);
                format_decimal128(*max_v, *scale, &mut max_s);
                OrcDecimalStats {
                    minimum: Some(min_s),
                    maximum: Some(max_s),
                    sum: None,
                }
            });
            stats[tid] = OrcColumnStats {
                number_of_values: Some(*count),
                decimal_stats,
                has_null: Some(*has_null),
                ..Default::default()
            };
        }
        StripeColBuf::Bytes {
            is_string,
            present,
            data,
            lengths,
            has_null,
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            if *is_string {
                let mut min_s: Option<&[u8]> = None;
                let mut max_s: Option<&[u8]> = None;
                let mut pos = 0usize;
                for &l in lengths {
                    let s = &data[pos..pos + l as usize];
                    pos += l as usize;
                    min_s = Some(min_s.map_or(s, |m| m.min(s)));
                    max_s = Some(max_s.map_or(s, |m| m.max(s)));
                }
                if let Some((dict_data, dict_lens, idxs)) = try_build_string_dict(data, lengths) {
                    scratch.clear();
                    encode_rle_v2(&idxs, false, scratch);
                    push_stream(
                        cid,
                        StreamKind::Data,
                        scratch,
                        opts,
                        streams,
                        data_bytes,
                        enc_tmp,
                        comp_tmp,
                    )?;
                    scratch.clear();
                    encode_rle_v2(&dict_lens, false, scratch);
                    push_stream(
                        cid,
                        StreamKind::Length,
                        scratch,
                        opts,
                        streams,
                        data_bytes,
                        enc_tmp,
                        comp_tmp,
                    )?;
                    push_stream(
                        cid,
                        StreamKind::DictionaryData,
                        &dict_data,
                        opts,
                        streams,
                        data_bytes,
                        enc_tmp,
                        comp_tmp,
                    )?;
                    encodings[tid] = OrcColumnEncoding {
                        kind: ColumnEncodingKind::DictionaryV2,
                        dictionary_size: dict_lens.len() as u32,
                    };
                } else {
                    push_stream(
                        cid,
                        StreamKind::Data,
                        data,
                        opts,
                        streams,
                        data_bytes,
                        enc_tmp,
                        comp_tmp,
                    )?;
                    scratch.clear();
                    encode_rle_v2(lengths, false, scratch);
                    push_stream(
                        cid,
                        StreamKind::Length,
                        scratch,
                        opts,
                        streams,
                        data_bytes,
                        enc_tmp,
                        comp_tmp,
                    )?;
                    encodings[tid] = OrcColumnEncoding {
                        kind: ColumnEncodingKind::DirectV2,
                        dictionary_size: 0,
                    };
                }
                stats[tid] = OrcColumnStats {
                    number_of_values: Some(lengths.len() as u64),
                    string_stats: (!lengths.is_empty()).then(|| OrcStringStats {
                        minimum: min_s.and_then(|b| core::str::from_utf8(b).ok().map(String::from)),
                        maximum: max_s.and_then(|b| core::str::from_utf8(b).ok().map(String::from)),
                        sum: Some(data.len() as i64),
                        lower_bound: None,
                        upper_bound: None,
                    }),
                    has_null: Some(*has_null),
                    ..Default::default()
                };
            } else {
                push_stream(
                    cid,
                    StreamKind::Data,
                    data,
                    opts,
                    streams,
                    data_bytes,
                    enc_tmp,
                    comp_tmp,
                )?;
                scratch.clear();
                encode_rle_v2(lengths, false, scratch);
                push_stream(
                    cid,
                    StreamKind::Length,
                    scratch,
                    opts,
                    streams,
                    data_bytes,
                    enc_tmp,
                    comp_tmp,
                )?;
                stats[tid] = OrcColumnStats {
                    number_of_values: Some(lengths.len() as u64),
                    binary_sum: Some(data.len() as i64),
                    has_null: Some(*has_null),
                    ..Default::default()
                };
            }
        }
        StripeColBuf::List {
            present,
            lengths,
            has_null,
            child,
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            scratch.clear();
            encode_rle_v2(lengths, false, scratch);
            push_stream(
                cid,
                StreamKind::Length,
                scratch,
                opts,
                streams,
                data_bytes,
                enc_tmp,
                comp_tmp,
            )?;
            stats[tid] = OrcColumnStats {
                number_of_values: Some(lengths.len() as u64),
                has_null: Some(*has_null),
                ..Default::default()
            };
            encode_col_buf(
                child,
                next_type_id,
                opts,
                streams,
                encodings,
                stats,
                data_bytes,
                enc_tmp,
                comp_tmp,
                scratch,
            )?;
        }
        StripeColBuf::Struct {
            present,
            has_null,
            fields,
        } => {
            write_present_if_needed(
                cid, present, *has_null, opts, streams, data_bytes, enc_tmp, comp_tmp, scratch,
            )?;
            let non_null = if *has_null {
                present.iter().filter(|&&b| b != 0).count() as u64
            } else {
                present.len() as u64
            };
            stats[tid] = OrcColumnStats {
                number_of_values: Some(non_null),
                has_null: Some(*has_null),
                ..Default::default()
            };
            for f in fields {
                encode_col_buf(
                    f,
                    next_type_id,
                    opts,
                    streams,
                    encodings,
                    stats,
                    data_bytes,
                    enc_tmp,
                    comp_tmp,
                    scratch,
                )?;
            }
        }
    }
    Ok(())
}

fn encode_orc_nanos(orig: u64) -> u64 {
    if orig == 0 {
        return 0;
    }
    let mut ns = orig;
    let mut zeros = 0u64;
    while zeros < 7 && ns.is_multiple_of(10) {
        ns /= 10;
        zeros += 1;
    }
    if zeros >= 2 {
        (ns << 3) | (zeros - 1)
    } else {
        orig << 3
    }
}

#[inline]
fn merge_min<T: Copy>(acc: &mut Option<T>, cur: Option<T>, f: impl FnOnce(T, T) -> T) {
    *acc = match (*acc, cur) {
        (Some(a), Some(b)) => Some(f(a, b)),
        (a, b) => a.or(b),
    };
}

fn merge_col_stats(acc: &mut OrcColumnStats, cur: &OrcColumnStats) {
    acc.number_of_values = Some(
        acc.number_of_values
            .unwrap_or(0)
            .saturating_add(cur.number_of_values.unwrap_or(0)),
    );
    acc.has_null = Some(acc.has_null.unwrap_or(false) || cur.has_null.unwrap_or(false));
    if let Some(ci) = cur.int_stats {
        let had = acc.int_stats.is_some();
        let ai = acc.int_stats.get_or_insert_default();
        merge_min(&mut ai.minimum, ci.minimum, i64::min);
        merge_min(&mut ai.maximum, ci.maximum, i64::max);
        ai.sum = if !had {
            ci.sum
        } else {
            ai.sum.zip(ci.sum).and_then(|(a, b)| a.checked_add(b))
        };
    }
    if let Some(cd) = cur.double_stats {
        let had = acc.double_stats.is_some();
        let ad = acc.double_stats.get_or_insert_default();
        merge_min(&mut ad.minimum, cd.minimum, f64::min);
        merge_min(&mut ad.maximum, cd.maximum, f64::max);
        ad.sum = if !had {
            cd.sum
        } else {
            ad.sum
                .zip(cd.sum)
                .map(|(a, b)| a + b)
                .filter(|s| s.is_finite())
        };
    }
    if let Some(ref cs) = cur.string_stats {
        let as_ = acc.string_stats.get_or_insert_default();
        as_.minimum = match (&as_.minimum, &cs.minimum) {
            (Some(a), Some(b)) => Some(a.min(b).clone()),
            (a, b) => a.clone().or_else(|| b.clone()),
        };
        as_.maximum = match (&as_.maximum, &cs.maximum) {
            (Some(a), Some(b)) => Some(a.max(b).clone()),
            (a, b) => a.clone().or_else(|| b.clone()),
        };
        as_.sum = Some(as_.sum.unwrap_or(0).saturating_add(cs.sum.unwrap_or(0)));
    }
    if let Some(cdt) = cur.date_stats {
        let adt = acc.date_stats.get_or_insert_default();
        merge_min(&mut adt.minimum, cdt.minimum, i32::min);
        merge_min(&mut adt.maximum, cdt.maximum, i32::max);
    }
    if let Some(cb) = cur.bucket_stats {
        let ab = acc.bucket_stats.get_or_insert_default();
        ab.true_count = Some(
            ab.true_count
                .unwrap_or(0)
                .saturating_add(cb.true_count.unwrap_or(0)),
        );
    }
    if let Some(cts) = cur.timestamp_stats {
        let ats = acc.timestamp_stats.get_or_insert_default();
        merge_min(&mut ats.minimum, cts.minimum, i64::min);
        merge_min(&mut ats.maximum, cts.maximum, i64::max);
        merge_min(&mut ats.minimum_utc, cts.minimum_utc, i64::min);
        merge_min(&mut ats.maximum_utc, cts.maximum_utc, i64::max);
    }
    if let Some(cb) = cur.binary_sum {
        acc.binary_sum = Some(acc.binary_sum.unwrap_or(0).saturating_add(cb));
    }
    if let Some(ref cdec) = cur.decimal_stats {
        let adec = acc.decimal_stats.get_or_insert_default();
        adec.minimum = match (&adec.minimum, &cdec.minimum) {
            (Some(a), Some(b)) => Some(match super::container::cmp_decimal_strings(a, b) {
                Some(core::cmp::Ordering::Greater) => b.clone(),
                _ => a.clone(),
            }),
            (a, b) => a.clone().or_else(|| b.clone()),
        };
        adec.maximum = match (&adec.maximum, &cdec.maximum) {
            (Some(a), Some(b)) => Some(match super::container::cmp_decimal_strings(a, b) {
                Some(core::cmp::Ordering::Less) => b.clone(),
                _ => a.clone(),
            }),
            (a, b) => a.clone().or_else(|| b.clone()),
        };
    }
}

fn map_orc_write_err(e: OrcError) -> WriteError {
    match e {
        OrcError::Io(io) => WriteError::Io(io),
        OrcError::InvalidArgument(m) | OrcError::Unsupported(m) => WriteError::BadOption(m),
        OrcError::Corrupt(m) => WriteError::UnsupportedValue(m),
        OrcError::OutOfMemory => WriteError::UnsupportedValue("ORC write exceeded memory limit"),
        OrcError::Cancelled => WriteError::UnsupportedValue("ORC write cancelled"),
    }
}
