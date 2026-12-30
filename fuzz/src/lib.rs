//! Shared test doubles, bounded input builders, and CST/columnar helpers for `stury` fuzz targets.

use std::io::Read;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock};

use arbitrary::{Arbitrary, Unstructured};
use stury::host::{ByteRead, IoError, OwnedReadAt, ReadAt, ThreadPoolExecutor};
use stury::model::columnar::{
    BudgetAccount, BufferBacking, BufferBackingList, ColumnData, ColumnVector, DictKeys,
    LogicalType, ScalarValue, StringView, TimeUnit, ValidityBitmap, VectorBatch,
};
use stury::model::cst::{CstTree, NodeId};

/// `ReadAt` wrapper without an `as_slice` fast-path so copy-based random-access paths are fuzzed.
pub struct NonSliceReadAt(pub Vec<u8>);

impl ReadAt for NonSliceReadAt {
    fn len(&self) -> u64 {
        self.0.len() as u64
    }

    fn read_exact_at(&self, offset: u64, buf: &mut [u8]) -> Result<(), IoError> {
        let start = usize::try_from(offset).map_err(|_| IoError::UnexpectedEof)?;
        let end = start.checked_add(buf.len()).ok_or(IoError::UnexpectedEof)?;
        let slice = self.0.get(start..end).ok_or(IoError::UnexpectedEof)?;
        buf.copy_from_slice(slice);
        Ok(())
    }
}

/// Returns either a zero-copy `OwnedReadAt` or a copy-only `NonSliceReadAt` over `bytes`.
pub fn fuzz_read_at(bytes: &[u8], non_slice: bool) -> Arc<dyn ReadAt> {
    if non_slice {
        Arc::new(NonSliceReadAt(bytes.to_vec()))
    } else {
        Arc::new(OwnedReadAt::from_vec(bytes.to_vec()))
    }
}

/// Atomic `BudgetAccount` that enforces a strict byte cap and panics on release underflow.
pub struct TrackingBudget {
    limit: usize,
    used: AtomicUsize,
}

impl TrackingBudget {
    pub fn new(limit: usize) -> Self {
        Self {
            limit,
            used: AtomicUsize::new(0),
        }
    }

    pub fn net_reserved(&self) -> usize {
        self.used.load(Ordering::SeqCst)
    }
}

impl BudgetAccount for TrackingBudget {
    fn try_reserve(&self, bytes: usize) -> bool {
        let mut cur = self.used.load(Ordering::SeqCst);
        loop {
            let Some(next) = cur.checked_add(bytes) else {
                return false;
            };
            if next > self.limit {
                return false;
            }
            match self
                .used
                .compare_exchange(cur, next, Ordering::SeqCst, Ordering::SeqCst)
            {
                Ok(_) => return true,
                Err(actual) => cur = actual,
            }
        }
    }

    fn release(&self, bytes: usize) {
        let prev = self.used.fetch_sub(bytes, Ordering::SeqCst);
        assert!(
            prev >= bytes,
            "BudgetAccount::release underflow: prev={prev}, bytes={bytes}"
        );
    }
}

/// Shared 2-worker `ThreadPoolExecutor` reused across fuzz iterations.
pub fn shared_pool() -> &'static ThreadPoolExecutor {
    static POOL: OnceLock<ThreadPoolExecutor> = OnceLock::new();
    POOL.get_or_init(|| ThreadPoolExecutor::new(2))
}

/// Truncates `s` to at most `max_bytes` on a valid UTF-8 character boundary.
pub fn truncate_utf8(s: &mut String, max_bytes: usize) {
    if s.len() > max_bytes {
        let mut end = max_bytes;
        while !s.is_char_boundary(end) {
            end -= 1;
        }
        s.truncate(end);
    }
}

/// In-memory reader returning at most `max_read` bytes per `read` call (`Read` + `ByteRead`).
pub struct ChunkedReader<'a> {
    data: &'a [u8],
    pos: usize,
    max_read: usize,
}

impl<'a> ChunkedReader<'a> {
    pub fn new(data: &'a [u8], max_read: usize) -> Self {
        Self {
            data,
            pos: 0,
            max_read: max_read.max(1),
        }
    }

    fn read_chunk(&mut self, buf: &mut [u8]) -> usize {
        if self.pos >= self.data.len() || buf.is_empty() {
            return 0;
        }
        let n = (self.data.len() - self.pos)
            .min(buf.len())
            .min(self.max_read);
        buf[..n].copy_from_slice(&self.data[self.pos..self.pos + n]);
        self.pos += n;
        n
    }
}

impl Read for ChunkedReader<'_> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        Ok(self.read_chunk(buf))
    }
}

impl ByteRead for ChunkedReader<'_> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, IoError> {
        Ok(self.read_chunk(buf))
    }
}

/// Collects up to `max_nodes` live CST nodes in deterministic preorder.
pub fn collect_cst_nodes(tree: &CstTree, max_nodes: usize) -> Vec<NodeId> {
    let mut out = Vec::with_capacity(max_nodes.min(64));
    let mut stack = vec![tree.root()];
    while let Some(nid) = stack.pop() {
        out.push(nid);
        if out.len() >= max_nodes {
            break;
        }
        for &child in tree.children_of(nid).iter().rev() {
            if let Some(cn) = child.as_node() {
                stack.push(cn);
            }
        }
    }
    out
}

/// Appends an inline or outline `StringView` referencing `buf` for `bytes`.
pub fn push_string_view(views: &mut Vec<StringView>, buf: &mut Vec<u8>, bytes: &[u8]) {
    if let Some(sv) = StringView::try_new_inline(bytes) {
        views.push(sv);
    } else {
        let off = buf.len() as u32;
        buf.extend_from_slice(bytes);
        views.push(StringView::new_outline(bytes, 0, off));
    }
}

/// Wraps an optional outline backing buffer into a `BufferBackingList`.
pub fn backing_from_vec(buf: Vec<u8>) -> BufferBackingList<'static> {
    if buf.is_empty() {
        BufferBackingList::Empty
    } else {
        BufferBackingList::One(BufferBacking::from_vec(buf))
    }
}

/// Builds a `StringView` column from byte slices.
pub fn string_view_column(
    logical_type: LogicalType,
    items: &[&[u8]],
    validity: Option<ValidityBitmap>,
) -> ColumnVector<'static> {
    let mut views = Vec::with_capacity(items.len());
    let mut buf = Vec::new();
    for &item in items {
        push_string_view(&mut views, &mut buf, item);
    }
    ColumnVector::with_validity(
        logical_type,
        ColumnData::StringView {
            views,
            buffers: backing_from_vec(buf),
        },
        validity,
    )
}

fn arb_str(u: &mut Unstructured<'_>, max_bytes: usize) -> String {
    let mut s = String::arbitrary(u).unwrap_or_default();
    truncate_utf8(&mut s, max_bytes);
    s
}

/// Generates a bounded nested `ScalarValue` tree from `Unstructured` bytes.
pub fn build_scalar(
    u: &mut Unstructured<'_>,
    depth: usize,
    budget: &mut usize,
    rich: bool,
) -> ScalarValue {
    if *budget == 0 {
        return ScalarValue::Null;
    }
    *budget -= 1;
    let tag = u8::arbitrary(u).unwrap_or(0);
    let max_tag = match (rich, depth >= 4) {
        (true, true) => 12,
        (true, false) => 14,
        (false, true) => 10,
        (false, false) => 12,
    };
    let kind = if rich {
        tag % max_tag
    } else {
        let t = tag % max_tag;
        if t < 5 { t } else { t + 2 }
    };
    match kind {
        0 => ScalarValue::Null,
        1 => ScalarValue::Bool(bool::arbitrary(u).unwrap_or(false)),
        2 => ScalarValue::Int32(if rich {
            i32::arbitrary(u).unwrap_or(0)
        } else {
            i32::from(i16::arbitrary(u).unwrap_or(0))
        }),
        3 => ScalarValue::Int64(if rich {
            i64::arbitrary(u).unwrap_or(0)
        } else {
            i64::from(i16::arbitrary(u).unwrap_or(0))
        }),
        4 => ScalarValue::UInt64(if rich {
            u64::arbitrary(u).unwrap_or(0)
        } else {
            u64::from(u16::arbitrary(u).unwrap_or(0))
        }),
        5 => ScalarValue::Int128(i128::from(i64::arbitrary(u).unwrap_or(0)) * 1_000_000_007),
        6 => ScalarValue::Decimal128 {
            value: i128::from(i64::arbitrary(u).unwrap_or(0)),
            precision: 18,
            scale: (i8::arbitrary(u).unwrap_or(0)).clamp(-6, 6),
        },
        7 => ScalarValue::Float64(
            match u8::arbitrary(u).unwrap_or(0) % if rich { 7 } else { 6 } {
                0 => 0.0,
                1 => -0.0,
                2 => f64::NAN,
                3 => f64::INFINITY,
                4 if rich => f64::NEG_INFINITY,
                5 if rich => f64::from(i16::arbitrary(u).unwrap_or(0)) * 0.25,
                6 if rich => f64::from(i32::arbitrary(u).unwrap_or(0)) / 3.0,
                _ => f64::from(i16::arbitrary(u).unwrap_or(0)) * 0.25,
            },
        ),
        8 => ScalarValue::Utf8(arb_str(u, 32)),
        9 => {
            let mut b = Vec::<u8>::arbitrary(u).unwrap_or_default();
            b.truncate(if rich { 24 } else { 16 });
            ScalarValue::Binary(b)
        }
        10 => ScalarValue::Date32(i32::from(i16::arbitrary(u).unwrap_or(0))),
        11 => {
            let (unit, tz_id) = if rich {
                let unit = [
                    TimeUnit::Second,
                    TimeUnit::Millisecond,
                    TimeUnit::Microsecond,
                    TimeUnit::Nanosecond,
                ][usize::from(u8::arbitrary(u).unwrap_or(0)) % 4];
                (unit, u16::from(bool::arbitrary(u).unwrap_or(true)))
            } else {
                (TimeUnit::Microsecond, 0)
            };
            ScalarValue::Timestamp64 {
                ticks: i64::from(i32::arbitrary(u).unwrap_or(0)),
                unit,
                tz_id,
            }
        }
        12 => {
            let len = usize::from(u8::arbitrary(u).unwrap_or(0) % 5);
            let mut items = Vec::with_capacity(len);
            for _ in 0..len {
                if *budget == 0 {
                    break;
                }
                items.push(build_scalar(u, depth + 1, budget, rich));
            }
            ScalarValue::List(items)
        }
        _ => {
            let len = usize::from(u8::arbitrary(u).unwrap_or(0) % 5);
            let mut fields = Vec::with_capacity(len);
            for i in 0..len {
                if *budget == 0 {
                    break;
                }
                let name = if rich {
                    format!("k{i}_{}", arb_str(u, 10))
                } else if bool::arbitrary(u).unwrap_or(true) {
                    format!("k{i}")
                } else {
                    arb_str(u, 12)
                };
                fields.push((
                    name.into_boxed_str(),
                    build_scalar(u, depth + 1, budget, rich),
                ));
            }
            ScalarValue::Struct(fields)
        }
    }
}

/// Configuration for [`build_fuzz_batch`].
pub struct FuzzBatchConfig<'a> {
    pub max_rows: u8,
    pub dict_words: &'a [&'a [u8]],
    pub extended: bool,
    pub batch_seq: u64,
}

/// Builds a fuzz `VectorBatch` with nulls, strings, binaries, dictionaries, and optional
/// selection vector; when `cfg.extended` is true, also includes `UInt64`, `Timestamp64`,
/// `Decimal`, `List<Int32>`, `Struct{a, b}`, and `Null` columns (for Arrow IPC fuzzing).
pub fn build_fuzz_batch(
    u: &mut Unstructured<'_>,
    cfg: &FuzzBatchConfig<'_>,
) -> (Vec<&'static str>, Vec<LogicalType>, VectorBatch<'static>) {
    let nrows = usize::from(u8::arbitrary(u).unwrap_or(1) % cfg.max_rows.max(1)) + 1;
    let ext = cfg.extended;
    let ext_cap = if ext { nrows } else { 0 };

    let (mut bools, mut i32s, mut i64s, mut u64s, mut f64s) = (
        Vec::with_capacity(nrows),
        Vec::with_capacity(nrows),
        Vec::with_capacity(nrows),
        Vec::with_capacity(ext_cap),
        Vec::with_capacity(nrows),
    );
    let (mut s_views, mut s_buf, mut b_views, mut b_buf) = (
        Vec::with_capacity(nrows),
        Vec::new(),
        Vec::with_capacity(nrows),
        Vec::new(),
    );
    let (mut dates, mut ts, mut decs, mut dict_keys) = (
        Vec::with_capacity(nrows),
        Vec::with_capacity(ext_cap),
        Vec::with_capacity(ext_cap),
        Vec::with_capacity(nrows),
    );
    let (mut list_offsets, mut list_vals) = (
        Vec::with_capacity(if ext { nrows + 1 } else { 0 }),
        Vec::new(),
    );
    let (mut struct_a, mut struct_b_views, mut struct_b_buf) = (
        Vec::with_capacity(ext_cap),
        Vec::with_capacity(ext_cap),
        Vec::new(),
    );
    if ext {
        list_offsets.push(0u32);
    }

    let mut null_map = ValidityBitmap::all_valid(nrows);
    let mut any_null = false;
    for r in 0..nrows {
        if u8::arbitrary(u).unwrap_or(1) % 5 == 0 {
            null_map.set_null(r);
            any_null = true;
        }
        bools.push(u8::from(bool::arbitrary(u).unwrap_or(false)));
        i32s.push(i32::arbitrary(u).unwrap_or(0));
        i64s.push(i64::arbitrary(u).unwrap_or(0));
        if ext {
            u64s.push(u64::arbitrary(u).unwrap_or(0));
        }
        let f = if ext {
            match u8::arbitrary(u).unwrap_or(0) % 6 {
                0 => 0.0,
                1 => -0.0,
                2 => f64::NAN,
                3 => f64::INFINITY,
                _ => f64::from(i16::arbitrary(u).unwrap_or(0)) * 0.5,
            }
        } else {
            f64::from(i16::arbitrary(u).unwrap_or(0)) * 0.5
        };
        f64s.push(f);
        push_string_view(
            &mut s_views,
            &mut s_buf,
            arb_str(u, if ext { 24 } else { 20 }).as_bytes(),
        );
        let mut raw = Vec::<u8>::arbitrary(u).unwrap_or_default();
        raw.truncate(if ext { 20 } else { 16 });
        push_string_view(&mut b_views, &mut b_buf, &raw);
        dates.push(i32::from(i16::arbitrary(u).unwrap_or(0)));
        if ext {
            ts.push(i64::from(i32::arbitrary(u).unwrap_or(0)) * 1_000);
            decs.push(i128::from(i32::arbitrary(u).unwrap_or(0)));
        }
        dict_keys.push((usize::from(u8::arbitrary(u).unwrap_or(0)) % cfg.dict_words.len()) as u16);
        if ext {
            for _ in 0..usize::from(u8::arbitrary(u).unwrap_or(0) % 4) {
                list_vals.push(i32::from(i16::arbitrary(u).unwrap_or(0)));
            }
            list_offsets.push(list_vals.len() as u32);
            struct_a.push(i32::from(i16::arbitrary(u).unwrap_or(0)));
            push_string_view(
                &mut struct_b_views,
                &mut struct_b_buf,
                arb_str(u, 18).as_bytes(),
            );
        }
    }

    let val_opt = any_null.then_some(null_map);
    let col = |lt, data| ColumnVector::with_validity(lt, data, val_opt.clone());
    let sv = |lt, views, buf| {
        col(
            lt,
            ColumnData::StringView {
                views,
                buffers: backing_from_vec(buf),
            },
        )
    };
    let dict_lt = LogicalType::Dict {
        key_bits: 16,
        value_type: Box::new(LogicalType::Utf8),
    };
    let dict_values = Arc::new(string_view_column(LogicalType::Utf8, cfg.dict_words, None));

    let (mut names, mut columns) = (
        vec![
            "c_bool", "c_i32", "c_i64", "c_f64", "c_str", "c_bin", "c_date", "c_dict",
        ],
        vec![
            col(LogicalType::Bool, ColumnData::FlatBool(bools)),
            col(LogicalType::Int32, ColumnData::FlatI32(i32s)),
            col(LogicalType::Int64, ColumnData::FlatI64(i64s)),
            col(LogicalType::Float64, ColumnData::FlatF64(f64s)),
            sv(LogicalType::Utf8, s_views, s_buf),
            sv(LogicalType::Binary, b_views, b_buf),
            col(LogicalType::Date32, ColumnData::FlatI32(dates)),
            col(
                dict_lt,
                ColumnData::Dictionary {
                    keys: DictKeys::U16(dict_keys),
                    values: dict_values,
                },
            ),
        ],
    );
    if ext {
        names.insert(3, "c_u64");
        columns.insert(3, col(LogicalType::UInt64, ColumnData::FlatU64(u64s)));
        names.insert(8, "c_ts");
        columns.insert(
            8,
            col(
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Microsecond,
                    tz_id: 1,
                },
                ColumnData::FlatI64(ts),
            ),
        );
        names.insert(9, "c_dec");
        columns.insert(
            9,
            col(
                LogicalType::Decimal {
                    precision: 18,
                    scale: 4,
                },
                ColumnData::FlatI128(decs),
            ),
        );
        names.extend(["c_list", "c_struct", "c_null"]);
        columns.extend([
            col(
                LogicalType::List(Box::new(LogicalType::Int32)),
                ColumnData::List {
                    offsets: list_offsets,
                    values: Box::new(ColumnVector::new(
                        LogicalType::Int32,
                        ColumnData::FlatI32(list_vals),
                    )),
                },
            ),
            col(
                LogicalType::Struct(
                    vec![
                        (Box::from("a"), LogicalType::Int32),
                        (Box::from("b"), LogicalType::Utf8),
                    ]
                    .into(),
                ),
                ColumnData::Struct {
                    fields: vec![
                        (
                            Box::from("a"),
                            ColumnVector::new(LogicalType::Int32, ColumnData::FlatI32(struct_a)),
                        ),
                        (
                            Box::from("b"),
                            ColumnVector::new(
                                LogicalType::Utf8,
                                ColumnData::StringView {
                                    views: struct_b_views,
                                    buffers: backing_from_vec(struct_b_buf),
                                },
                            ),
                        ),
                    ],
                    len: nrows,
                },
            ),
            ColumnVector::new(
                LogicalType::Null,
                ColumnData::Constant {
                    value: ScalarValue::Null,
                    len: nrows,
                },
            ),
        ]);
    }

    let schema: Vec<LogicalType> = columns.iter().map(|c| c.logical_type.clone()).collect();
    let sel = (bool::arbitrary(u).unwrap_or(false) && nrows > 1).then(|| {
        (0..nrows)
            .filter(|r| (r & 1) == 0)
            .map(|r| r as u32)
            .collect()
    });
    let batch = VectorBatch {
        columns,
        sel,
        raw_len: nrows,
        batch_seq: cfg.batch_seq,
        batch_sub_seq: 0,
        outlier_mask: None,
        outlier_rows: None,
    };
    (names, schema, batch)
}
