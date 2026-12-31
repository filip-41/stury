//! Dual-arena query plan DAG ([`PlanArena`], [`PlanOp`], [`PlanId`]) paired with [`ExprArena`]
//! and operator specifications.

use alloc::string::String;
use alloc::vec::Vec;

use super::{EvalDialect, ExprArena, ExprId, JqProgram};
use crate::model::columnar::{LogicalType, ScalarValue, ScanPredicate};

/// Aggregate reduction operation over a group or full relation.
#[derive(Debug, Clone, Copy, PartialEq)]
#[non_exhaustive]
pub enum AggOp {
    /// Total row count including nulls (`COUNT(*)`).
    CountStar,
    /// Non-null row count of column `col` (`COUNT(col)`).
    Count(usize),
    /// Sum of non-null values in column `col` (`SUM(col)`).
    Sum(usize),
    /// Minimum non-null value in column `col` (`MIN(col)`).
    Min(usize),
    /// Maximum non-null value in column `col` (`MAX(col)`).
    Max(usize),
    /// Arithmetic mean of non-null values in column `col` (`AVG(col)`).
    Avg(usize),
    /// Distinct non-null row count of column `col` (`COUNT(DISTINCT col)`).
    CountDistinct(usize),
    /// Sum of distinct non-null values in column `col` (`SUM(DISTINCT col)`).
    SumDistinct(usize),
    /// Arithmetic mean of distinct non-null values in column `col` (`AVG(DISTINCT col)`).
    AvgDistinct(usize),
    /// Approximate distinct non-null count via UltraLogLog + FGRA estimator.
    ApproxCountDistinct(usize),
    /// Approximate quantile `q` in `[0.0, 1.0]` via deterministic KLL sketch (`K = 200`).
    ApproxQuantile {
        /// Source column index.
        col: usize,
        /// Target quantile in `[0.0, 1.0]`.
        q: f64,
    },
    /// Approximate relative-error quantile `q` via bounded DDSketch (`alpha > 0`).
    ApproxQuantileRel {
        /// Source column index.
        col: usize,
        /// Target quantile in `[0.0, 1.0]`.
        q: f64,
        /// Relative accuracy parameter (`alpha > 0`).
        alpha: f64,
    },
    /// SQL `GROUPING(...)` bitmask column for `ROLLUP` / `CUBE` / `GROUPING SETS`.
    Grouping(u64),
    /// SQL `GROUPING(arg_0, arg_1, ...)` with explicit argument order (positions in `group_by`).
    GroupingOrdered {
        /// Ordered zero-based positions in [`AggregateSpec::group_by`].
        args: [u8; 22],
        /// Number of active entries in `args`.
        len: u8,
    },
    /// Order-preserving string concatenation skipping `NULL` values (`STRING_AGG(col, sep)`).
    StringAgg {
        /// Source value column index.
        col: usize,
        /// Separator column index.
        sep: usize,
    },
    /// Ordered and/or distinct string concatenation (`STRING_AGG([DISTINCT] col, sep [ORDER BY ...])`).
    StringAggExt {
        /// Source value column index.
        col: usize,
        /// Separator column index.
        sep: usize,
        /// Deduplicate non-null values before concatenation.
        distinct: bool,
        /// Up to 4 packed `(col_idx, flags)` sort keys (`flags`: bit 0 = descending, bit 1 = nulls_first).
        order_keys: [(u32, u8); 4],
        /// Number of active entries in `order_keys`.
        order_len: u8,
    },
    /// Order-preserving list aggregation keeping explicit `NULL` elements (`ARRAY_AGG(col)` / `LIST(col)`).
    ArrayAgg {
        /// Source value column index.
        col: usize,
        /// Optional boolean `FILTER (WHERE ...)` column index (applied without masking explicit `NULL` values).
        filter_col: Option<usize>,
    },
    /// Ordered and/or distinct list aggregation (`ARRAY_AGG([DISTINCT] col [ORDER BY ...])`).
    ArrayAggExt {
        /// Source value column index.
        col: usize,
        /// Optional boolean `FILTER (WHERE ...)` column index.
        filter_col: Option<usize>,
        /// Deduplicate elements before emitting the list.
        distinct: bool,
        /// Up to 4 packed `(col_idx, flags)` sort keys (`flags`: bit 0 = descending, bit 1 = nulls_first).
        order_keys: [(u32, u8); 4],
        /// Number of active entries in `order_keys`.
        order_len: u8,
    },
    /// Value associated with the minimum non-null `ord` (`ARG_MIN(val, ord)`).
    ArgMin {
        /// Value column index.
        val: usize,
        /// Ordering column index.
        ord: usize,
        /// Optional boolean `FILTER (WHERE ...)` column index.
        filter_col: Option<usize>,
    },
    /// Value associated with the maximum non-null `ord` (`ARG_MAX(val, ord)`).
    ArgMax {
        /// Value column index.
        val: usize,
        /// Ordering column index.
        ord: usize,
        /// Optional boolean `FILTER (WHERE ...)` column index.
        filter_col: Option<usize>,
    },
    /// First non-null value in the group (`ANY_VALUE(col)`).
    AnyValue(usize),
    /// SQL 3VL boolean conjunction ignoring `NULL` (`BOOL_AND(col)`).
    BoolAnd(usize),
    /// SQL 3VL boolean disjunction ignoring `NULL` (`BOOL_OR(col)`).
    BoolOr(usize),
    /// Exact bitwise AND over non-null integer values (`BIT_AND(col)`).
    BitAnd(usize),
    /// Exact bitwise OR over non-null integer values (`BIT_OR(col)`).
    BitOr(usize),
    /// Exact bitwise XOR over non-null integer values (`BIT_XOR(col)`).
    BitXor(usize),
    /// Sample standard deviation via Chan's parallel-mergeable Welford state (`STDDEV_SAMP(col)`).
    StddevSamp(usize),
    /// Population standard deviation via Chan's parallel-mergeable Welford state (`STDDEV_POP(col)`).
    StddevPop(usize),
    /// Sample variance via Chan's parallel-mergeable Welford state (`VAR_SAMP(col)`).
    VarSamp(usize),
    /// Population variance via Chan's parallel-mergeable Welford state (`VAR_POP(col)`).
    VarPop(usize),
    /// Exact median (linearly interpolated continuous quantile `0.5`) (`MEDIAN(col)`).
    Median(usize),
    /// Exact continuous quantile with linear interpolation (`QUANTILE_CONT(col, q)`).
    QuantileCont {
        /// Source numeric column index.
        col: usize,
        /// Target quantile in `[0.0, 1.0]`.
        q: f64,
    },
    /// Exact discrete quantile (`QUANTILE_DISC(col, q)`).
    QuantileDisc {
        /// Source column index (numeric, `Date32`, `Timestamp64`, `Utf8`, etc.).
        col: usize,
        /// Target quantile in `[0.0, 1.0]`.
        q: f64,
    },
}

impl AggOp {
    /// Visits every input column index referenced by this aggregate in place.
    #[inline]
    pub fn for_each_col_mut(&mut self, mut f: impl FnMut(&mut usize)) {
        match self {
            Self::Count(c)
            | Self::CountDistinct(c)
            | Self::Sum(c)
            | Self::SumDistinct(c)
            | Self::Min(c)
            | Self::Max(c)
            | Self::Avg(c)
            | Self::AvgDistinct(c)
            | Self::ApproxCountDistinct(c)
            | Self::ApproxQuantile { col: c, .. }
            | Self::ApproxQuantileRel { col: c, .. }
            | Self::AnyValue(c)
            | Self::BoolAnd(c)
            | Self::BoolOr(c)
            | Self::BitAnd(c)
            | Self::BitOr(c)
            | Self::BitXor(c)
            | Self::StddevSamp(c)
            | Self::StddevPop(c)
            | Self::VarSamp(c)
            | Self::VarPop(c)
            | Self::Median(c)
            | Self::QuantileCont { col: c, .. }
            | Self::QuantileDisc { col: c, .. } => f(c),
            Self::StringAgg { col, sep } => {
                f(col);
                f(sep);
            }
            Self::StringAggExt {
                col,
                sep,
                order_keys,
                order_len,
                ..
            } => {
                f(col);
                f(sep);
                for (oc, _) in order_keys.iter_mut().take(*order_len as usize) {
                    let mut c = *oc as usize;
                    f(&mut c);
                    *oc = c as u32;
                }
            }
            Self::ArrayAgg { col, filter_col } => {
                f(col);
                if let Some(fc) = filter_col {
                    f(fc);
                }
            }
            Self::ArrayAggExt {
                col,
                filter_col,
                order_keys,
                order_len,
                ..
            } => {
                f(col);
                if let Some(fc) = filter_col {
                    f(fc);
                }
                for (oc, _) in order_keys.iter_mut().take(*order_len as usize) {
                    let mut c = *oc as usize;
                    f(&mut c);
                    *oc = c as u32;
                }
            }
            Self::ArgMin {
                val,
                ord,
                filter_col,
            }
            | Self::ArgMax {
                val,
                ord,
                filter_col,
            } => {
                f(val);
                f(ord);
                if let Some(fc) = filter_col {
                    f(fc);
                }
            }
            Self::CountStar | Self::Grouping(_) | Self::GroupingOrdered { .. } => {}
        }
    }

    /// Visits every input column index referenced by this aggregate.
    #[inline]
    pub fn for_each_col(mut self, mut f: impl FnMut(usize)) {
        self.for_each_col_mut(|c| f(*c));
    }

    /// Returns `true` when this aggregate depends on input row ordering `(batch_seq, batch_sub_seq, row_idx)`.
    #[inline]
    #[must_use]
    pub const fn is_order_sensitive(self) -> bool {
        matches!(
            self,
            Self::StringAgg { .. }
                | Self::StringAggExt { .. }
                | Self::ArrayAgg { .. }
                | Self::ArrayAggExt { .. }
                | Self::ArgMin { .. }
                | Self::ArgMax { .. }
        )
    }
}

/// Specification for grouped, ungrouped, or multi-set (`ROLLUP`/`CUBE`/`GROUPING SETS`) hash aggregation.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct AggregateSpec {
    /// Zero-based group key column indices (empty for global aggregation).
    pub group_by: Vec<usize>,
    /// Ordered list of aggregate operations.
    pub aggs: Vec<AggOp>,
    /// Optional grouping sets (empty = single standard `group_by` set).
    pub grouping_sets: Vec<Vec<usize>>,
}

impl AggregateSpec {
    /// Creates a standard single-set [`AggregateSpec`].
    #[inline]
    #[must_use]
    pub const fn new(group_by: Vec<usize>, aggs: Vec<AggOp>) -> Self {
        Self {
            group_by,
            aggs,
            grouping_sets: Vec::new(),
        }
    }

    /// Creates a `GROUPING SETS` specification over `group_by`.
    #[inline]
    #[must_use]
    pub const fn with_grouping_sets(
        group_by: Vec<usize>,
        aggs: Vec<AggOp>,
        grouping_sets: Vec<Vec<usize>>,
    ) -> Self {
        Self {
            group_by,
            aggs,
            grouping_sets,
        }
    }

    /// Creates a `ROLLUP(group_by...)` specification emitting all `group_by.len() + 1` prefixes.
    #[must_use]
    pub fn rollup(group_by: Vec<usize>, aggs: Vec<AggOp>) -> Self {
        let grouping_sets = (0..=group_by.len())
            .rev()
            .map(|l| group_by[..l].to_vec())
            .collect();
        Self {
            group_by,
            aggs,
            grouping_sets,
        }
    }

    /// Creates a `CUBE(group_by...)` specification emitting all `2^k` subsets (`k <= 20`).
    #[must_use]
    pub fn cube(group_by: Vec<usize>, aggs: Vec<AggOp>) -> Self {
        assert!(group_by.len() <= 20, "CUBE supports at most 20 columns");
        let n = group_by.len();
        let grouping_sets = (0..(1usize << n))
            .rev()
            .map(|mask| {
                group_by
                    .iter()
                    .enumerate()
                    .filter_map(|(i, &c)| ((mask & (1usize << (n - 1 - i))) != 0).then_some(c))
                    .collect()
            })
            .collect();
        Self {
            group_by,
            aggs,
            grouping_sets,
        }
    }
}

/// Relational join semantics (`left` = probe, `right` = build).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum JoinKind {
    /// Standard inner join.
    Inner,
    /// Left outer join.
    Left,
    /// Right outer join.
    Right,
    /// Full outer join.
    Full,
    /// Left semi-join.
    Semi,
    /// Left anti-join.
    Anti,
    /// SQL 3VL mark join appending a nullable `Bool` mark column.
    Mark,
    /// Scalar-subquery single join (errors with `CardinalityViolation` on `> 1` matches).
    Single,
    /// Left duplicate-eliminating join (`delta(L) join R`).
    LeftDelim,
    /// Right duplicate-eliminating join (`L join delta(R)`).
    RightDelim,
    /// ASOF inner join matching the closest qualifying right row per left row.
    AsofInner,
    /// ASOF left outer join preserving unmatched left rows with NULL right columns.
    AsofLeft,
}

/// Ordering comparator for `ASOF JOIN` and single-sided inequality range joins.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AsofCmp {
    /// Match right rows satisfying `left_col >= right_col` (greatest right `<=` left).
    Ge,
    /// Match right rows satisfying `left_col > right_col` (greatest right `<` left).
    Gt,
    /// Match right rows satisfying `left_col <= right_col` (least right `>=` left).
    Le,
    /// Match right rows satisfying `left_col < right_col` (least right `>` left).
    Lt,
}

/// Coarse ordering category shared by `ASOF` and range join binding and execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OrderKeyCategory {
    /// Exact/floating numeric types (`Int32`, `Int64`, `UInt64`, `Float64`, `Decimal`).
    Numeric,
    /// Calendar dates and timestamps (`Date32`, `Timestamp64`).
    Temporal,
    /// UTF-8 lexicographic strings.
    Utf8,
}

impl OrderKeyCategory {
    /// Classifies a logical type for `ASOF`/range ordering (`None` for dynamic `Variant`/`Null`).
    pub fn from_logical_type(ty: &LogicalType) -> Result<Option<Self>, &'static str> {
        match ty.unwrap_dict() {
            LogicalType::Int32
            | LogicalType::Int64
            | LogicalType::UInt64
            | LogicalType::Float64
            | LogicalType::Decimal { .. } => Ok(Some(Self::Numeric)),
            LogicalType::Date32 | LogicalType::Timestamp64 { .. } => Ok(Some(Self::Temporal)),
            LogicalType::Utf8 => Ok(Some(Self::Utf8)),
            LogicalType::Variant | LogicalType::Null => Ok(None),
            _ => Err("ASOF/range join key type is not orderable"),
        }
    }
}

/// Validates static logical types of ordering columns for `ASOF` and range joins.
///
/// Returns `(static_category, static_tz_id)`. `Variant` and `Null` defer resolution to runtime.
pub fn validate_order_key_types(
    tys: &[&LogicalType],
) -> Result<(Option<OrderKeyCategory>, Option<u16>), &'static str> {
    let mut cat: Option<OrderKeyCategory> = None;
    let mut tz: Option<u16> = None;
    for ty in tys {
        let u = ty.unwrap_dict();
        let cur = OrderKeyCategory::from_logical_type(u)?;
        if let LogicalType::Timestamp64 { tz_id, .. } = u {
            if let Some(prev_tz) = tz
                && prev_tz != *tz_id
            {
                return Err("ASOF/range join timestamp timezone mismatch");
            }
            tz = Some(*tz_id);
        }
        if let Some(c) = cur {
            if let Some(prev) = cat
                && prev != c
            {
                return Err(
                    "ASOF/range join ordering columns must share a compatible type category",
                );
            }
            cat = Some(c);
        }
    }
    Ok((cat, tz))
}

/// Optional maximum non-negative distance tolerance for `ASOF JOIN`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum AsofTolerance {
    /// Non-negative integer or nanosecond difference (`|l - r| <= tol`).
    Int(i128),
    /// Non-negative finite floating-point difference (`|l - r| <= tol`).
    Float(f64),
    /// Non-negative calendar or fixed-duration interval offset.
    Interval(FrameInterval),
}

impl AsofTolerance {
    /// Converts a constant scalar literal into a validated [`AsofTolerance`].
    pub fn from_scalar(sv: &ScalarValue) -> Result<Option<Self>, &'static str> {
        let tol = match *sv {
            ScalarValue::Int32(v) => Self::Int(i128::from(v)),
            ScalarValue::Int64(v) => Self::Int(i128::from(v)),
            ScalarValue::UInt64(v) => Self::Int(i128::from(v)),
            ScalarValue::Float64(f) => Self::Float(if f == 0.0 { 0.0 } else { f }),
            _ => return Ok(None),
        };
        tol.validate()?;
        Ok(Some(tol))
    }

    /// Validates that this tolerance is finite and non-negative.
    pub fn validate(self) -> Result<(), &'static str> {
        match self {
            Self::Int(v) if v < 0 => Err("ASOF tolerance must be non-negative"),
            Self::Float(v) if v.is_nan() || v.is_infinite() || v < 0.0 => {
                Err("ASOF tolerance must be finite and non-negative")
            }
            Self::Interval(iv) if iv.is_negative() => {
                Err("ASOF tolerance interval must be non-negative")
            }
            _ => Ok(()),
        }
    }

    /// Validates compatibility between this tolerance and a resolved [`OrderKeyCategory`].
    pub fn validate_for_category(self, cat: Option<OrderKeyCategory>) -> Result<(), &'static str> {
        match (self, cat) {
            (Self::Interval(_), Some(c)) if c != OrderKeyCategory::Temporal => {
                Err("ASOF interval tolerance requires Date32 or Timestamp64 columns")
            }
            (Self::Int(_) | Self::Float(_), Some(OrderKeyCategory::Utf8)) => {
                Err("ASOF numeric tolerance is not supported on Utf8 columns")
            }
            _ => Ok(()),
        }
    }
}

/// Specification for an `ASOF [INNER | LEFT] JOIN` inequality condition.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AsofSpec {
    /// Zero-based ordering key column index on the left input.
    pub left_col: usize,
    /// Zero-based ordering key column index on the right input.
    pub right_col: usize,
    /// Inequality comparator written as `left_col <cmp> right_col`.
    pub cmp: AsofCmp,
    /// Optional non-negative distance tolerance.
    pub tolerance: Option<AsofTolerance>,
}

/// Specification for a range or inequality merge join (`BETWEEN` or single-sided inequality).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RangeJoinSpec {
    /// Band join matching `left_col` against `[right_lo, right_hi]` (inclusive or exclusive).
    Between {
        /// Zero-based probe column index on the left input.
        left_col: usize,
        /// Zero-based lower-bound column index on the right input.
        right_lo: usize,
        /// Zero-based upper-bound column index on the right input.
        right_hi: usize,
        /// `true` for `left_col >= right_lo`, `false` for `left_col > right_lo`.
        lo_inclusive: bool,
        /// `true` for `left_col <= right_hi`, `false` for `left_col < right_hi`.
        hi_inclusive: bool,
    },
    /// Single-sided inequality join matching `left_col <cmp> right_col`.
    Inequality {
        /// Zero-based probe column index on the left input.
        left_col: usize,
        /// Zero-based bound column index on the right input.
        right_col: usize,
        /// Inequality comparator written as `left_col <cmp> right_col`.
        cmp: AsofCmp,
    },
}

/// Runtime dynamic-filter pushdown configuration for hash join build stages.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct DynamicFilterPushdown {
    /// When `true`, builds and publishes a 4-tier `DynamicFilter`.
    pub enabled: bool,
    /// When `true`, prefers higher-precision `BinaryFuse16` pushdown for Parquet/CSV scans.
    pub high_penalty_pushdown: bool,
}

/// Complete specification for a relational join (`HashJoin` or `DelimJoin`).
#[derive(Debug, Clone, PartialEq)]
pub struct JoinSpec {
    /// Join semantics.
    pub kind: JoinKind,
    /// Zero-based equality key column indices on the left (probe) input.
    pub left_keys: Vec<usize>,
    /// Zero-based equality key column indices on the right (build) input.
    pub right_keys: Vec<usize>,
    /// Per-key `IS NOT DISTINCT FROM` flags (empty defaults to `false`, or `true` for delim joins).
    pub null_eq: Vec<bool>,
    /// Optional arena-indexed residual predicate over `[left_cols..., right_cols...]`.
    pub residual: Option<(ExprArena, ExprId)>,
    /// Evaluation dialect governing residual and 3VL mark semantics.
    pub dialect: EvalDialect,
    /// Runtime dynamic-filter pushdown configuration.
    pub dynamic_filter: DynamicFilterPushdown,
    /// Optional per-column output liveness bitmap for left (probe) columns (`None` = all live).
    /// Columns marked `false` are guaranteed unread downstream and may be emitted as null constants.
    pub left_output_live: Option<Vec<bool>>,
    /// Optional per-column output liveness bitmap for right (build) columns (`None` = all live).
    /// Columns marked `false` are guaranteed unread downstream and may be emitted as null constants.
    pub right_output_live: Option<Vec<bool>>,
    /// Optional `ASOF JOIN` inequality match specification.
    pub asof: Option<AsofSpec>,
    /// Optional range/inequality merge-join specification (`BETWEEN` or single-sided inequality).
    pub range: Option<RangeJoinSpec>,
}

macro_rules! dispatch_join_side_cols {
    ($self:expr, $left:expr, $iter:ident, $opt:ident, |$c:ident| $body:expr) => {
        if $left {
            for $c in $self.left_keys.$iter() {
                $body;
            }
            if let Some(AsofSpec { left_col: $c, .. }) = $self.asof.$opt() {
                $body;
            }
            if let Some(
                RangeJoinSpec::Between { left_col: $c, .. }
                | RangeJoinSpec::Inequality { left_col: $c, .. },
            ) = $self.range.$opt()
            {
                $body;
            }
        } else {
            for $c in $self.right_keys.$iter() {
                $body;
            }
            if let Some(AsofSpec { right_col: $c, .. }) = $self.asof.$opt() {
                $body;
            }
            if let Some(range) = $self.range.$opt() {
                match range {
                    RangeJoinSpec::Between {
                        right_lo, right_hi, ..
                    } => {
                        let $c = right_lo;
                        $body;
                        let $c = right_hi;
                        $body;
                    }
                    RangeJoinSpec::Inequality { right_col: $c, .. } => $body,
                }
            }
        }
    };
}

impl JoinSpec {
    /// Creates an equi-join [`JoinSpec`] with SQL 3VL semantics and standard `NULL != NULL`.
    #[inline]
    #[must_use]
    pub fn new(kind: JoinKind, left_keys: Vec<usize>, right_keys: Vec<usize>) -> Self {
        Self {
            kind,
            left_keys,
            right_keys,
            null_eq: Vec::new(),
            residual: None,
            dialect: EvalDialect::Sql3vl,
            dynamic_filter: DynamicFilterPushdown::default(),
            left_output_live: None,
            right_output_live: None,
            asof: None,
            range: None,
        }
    }

    /// Attaches an [`AsofSpec`] for `ASOF [INNER | LEFT] JOIN`.
    #[inline]
    #[must_use]
    pub const fn with_asof(mut self, asof: AsofSpec) -> Self {
        self.asof = Some(asof);
        self
    }

    /// Attaches a [`RangeJoinSpec`] for range/inequality merge joins.
    #[inline]
    #[must_use]
    pub const fn with_range(mut self, range: RangeJoinSpec) -> Self {
        self.range = Some(range);
        self
    }

    /// Returns `true` when this join uses `ASOF` semantics.
    #[inline]
    #[must_use]
    pub const fn is_asof(&self) -> bool {
        self.asof.is_some() || matches!(self.kind, JoinKind::AsofInner | JoinKind::AsofLeft)
    }

    /// Configures per-key `IS NOT DISTINCT FROM` null equality flags.
    #[inline]
    #[must_use]
    pub fn with_null_eq(mut self, null_eq: Vec<bool>) -> Self {
        self.null_eq = null_eq;
        self
    }

    /// Attaches an arena-indexed residual predicate evaluated over `[left_cols..., right_cols...]`.
    #[inline]
    #[must_use]
    pub fn with_residual_arena(mut self, arena: ExprArena, expr: ExprId) -> Self {
        self.residual = Some((arena, expr));
        self
    }

    /// Returns `true` if a residual join predicate is attached.
    #[inline]
    #[must_use]
    pub const fn has_residual(&self) -> bool {
        self.residual.is_some()
    }

    /// Sets the evaluation dialect for residual and 3VL mark evaluation.
    #[inline]
    #[must_use]
    pub const fn with_dialect(mut self, dialect: EvalDialect) -> Self {
        self.dialect = dialect;
        self
    }

    /// Enables or configures dynamic-filter publishing from the build side.
    #[inline]
    #[must_use]
    pub const fn with_dynamic_filter(mut self, cfg: DynamicFilterPushdown) -> Self {
        self.dynamic_filter = cfg;
        self
    }

    /// Returns whether key position `i` treats `NULL` as equal (`IS NOT DISTINCT FROM`).
    #[inline]
    #[must_use]
    pub fn key_null_eq(&self, i: usize) -> bool {
        self.null_eq.get(i).copied().unwrap_or(matches!(
            self.kind,
            JoinKind::LeftDelim | JoinKind::RightDelim
        ))
    }

    /// Visits every column index on the left (`left == true`) or right (`left == false`) input
    /// referenced by equality keys, `asof`, or `range` specs (excluding `residual`).
    #[inline]
    pub fn for_each_side_col_mut(&mut self, left: bool, mut f: impl FnMut(&mut usize)) {
        dispatch_join_side_cols!(self, left, iter_mut, as_mut, |c| f(c));
    }

    /// Visits every column index on the left or right input referenced by keys, `asof`, or `range`.
    #[inline]
    pub fn for_each_side_col(&self, left: bool, mut f: impl FnMut(usize)) {
        dispatch_join_side_cols!(self, left, iter, as_ref, |c| f(*c));
    }
}

/// Sort key specification for `ORDER BY`, `TopK`, and window ordering.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct SortKey {
    /// Zero-based column index to order by.
    pub col: usize,
    /// `true` for descending order, `false` for ascending order.
    pub descending: bool,
    /// `true` to place nulls before non-null values, `false` for nulls last.
    pub nulls_first: bool,
}

impl SortKey {
    /// Creates an ascending sort key with nulls placed last.
    #[inline]
    #[must_use]
    pub const fn asc(col: usize) -> Self {
        Self {
            col,
            descending: false,
            nulls_first: false,
        }
    }

    /// Creates a descending sort key with nulls placed last.
    #[inline]
    #[must_use]
    pub const fn desc(col: usize) -> Self {
        Self {
            col,
            descending: true,
            nulls_first: false,
        }
    }
}

/// Null-handling mode for value/navigation window functions (`FIRST_VALUE`, `LAST_VALUE`,
/// `NTH_VALUE`, `LAG`, `LEAD`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum NullTreatment {
    /// Preserve null values in positional indexing (SQL default).
    #[default]
    RespectNulls,
    /// Skip null values when resolving positional values (`IGNORE NULLS`).
    IgnoreNulls,
}

/// Window function evaluated over a partitioned and ordered relation.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum WindowOp {
    /// Sequential 1-based row number within each partition (`ROW_NUMBER()`).
    RowNumber,
    /// Peer rank with gaps (`RANK()`).
    Rank,
    /// Peer rank without gaps (`DENSE_RANK()`).
    DenseRank,
    /// Relative rank within partition `(rank - 1) / (n - 1)` (`PERCENT_RANK()`, `0.0` if `n <= 1`).
    PercentRank,
    /// Cumulative distribution `peer_end / n` (`CUME_DIST()`).
    CumeDist,
    /// Equi-depth bucket number `1..=buckets` within each partition (`NTILE(buckets)`).
    Ntile(usize),
    /// Value from `offset` rows preceding the current row (`LAG(col, offset, default)`).
    Lag {
        /// Zero-based source column index.
        col: usize,
        /// Number of preceding rows to look back.
        offset: usize,
        /// Fallback value when out of partition bounds (`None` yields `NULL`).
        default: Option<ScalarValue>,
        /// Null handling (`RESPECT NULLS` vs `IGNORE NULLS`).
        null_treatment: NullTreatment,
    },
    /// Value from `offset` rows following the current row (`LEAD(col, offset, default)`).
    Lead {
        /// Zero-based source column index.
        col: usize,
        /// Number of following rows to look ahead.
        offset: usize,
        /// Fallback value when out of partition bounds (`None` yields `NULL`).
        default: Option<ScalarValue>,
        /// Null handling (`RESPECT NULLS` vs `IGNORE NULLS`).
        null_treatment: NullTreatment,
    },
    /// First value in the active window frame (`FIRST_VALUE(col)`).
    FirstValue {
        /// Zero-based source column index.
        col: usize,
        /// Null handling (`RESPECT NULLS` vs `IGNORE NULLS`).
        null_treatment: NullTreatment,
    },
    /// Last value in the active window frame (`LAST_VALUE(col)`).
    LastValue {
        /// Zero-based source column index.
        col: usize,
        /// Null handling (`RESPECT NULLS` vs `IGNORE NULLS`).
        null_treatment: NullTreatment,
    },
    /// 1-based `n`-th value in the active window frame (`NTH_VALUE(col, n)`).
    NthValue {
        /// Zero-based source column index.
        col: usize,
        /// 1-based ordinal position inside the active frame (`0` yields `NULL`).
        n: usize,
        /// Null handling (`RESPECT NULLS` vs `IGNORE NULLS`).
        null_treatment: NullTreatment,
    },
    /// Framed sum over column `col` (`SUM(col) OVER (...)`).
    Sum(usize),
    /// Framed average over column `col` (`AVG(col) OVER (...)`).
    Avg(usize),
    /// Framed non-null count over column `col` (`COUNT(col) OVER (...)`).
    Count(usize),
    /// Framed distinct non-null count over column `col` (`COUNT(DISTINCT col) OVER (...)`).
    CountDistinct(usize),
    /// Framed row count (`COUNT(*) OVER (...)`).
    CountStar,
    /// Framed minimum over column `col` (`MIN(col) OVER (...)`).
    Min(usize),
    /// Framed maximum over column `col` (`MAX(col) OVER (...)`).
    Max(usize),
}

/// Unit governing how window frame offsets are interpreted.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum FrameKind {
    /// Physical row-offset frame (`ROWS BETWEEN ...`).
    Rows,
    /// Logical value/peer-range frame (`RANGE BETWEEN ...`).
    Range,
    /// Peer-group counting frame (`GROUPS BETWEEN ...`).
    Groups,
}

/// Frame exclusion clause removing rows relative to the current row / peer group.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum FrameExclude {
    /// Include all rows in the frame (`EXCLUDE NO OTHERS`, SQL default).
    #[default]
    NoOthers,
    /// Exclude the current row (`EXCLUDE CURRENT ROW`).
    CurrentRow,
    /// Exclude the entire current peer group (`EXCLUDE GROUP`).
    Group,
    /// Exclude all peers of the current row except the current row itself (`EXCLUDE TIES`).
    Ties,
}

/// Calendar and fixed-duration interval offset for temporal `RANGE` window frames over
/// [`LogicalType::Date32`] and [`LogicalType::Timestamp64`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct FrameInterval {
    /// Calendar months component (must be non-negative for frame bounds).
    pub months: i32,
    /// Whole calendar days component (must be non-negative for frame bounds).
    pub days: i32,
    /// Fixed nanosecond component (must be non-negative for frame bounds).
    pub nanos: i64,
}

impl FrameInterval {
    /// Creates a [`FrameInterval`] from `(months, days, nanos)`.
    #[inline]
    #[must_use]
    pub const fn new(months: i32, days: i32, nanos: i64) -> Self {
        Self {
            months,
            days,
            nanos,
        }
    }
    /// Creates a [`FrameInterval`] of `months` calendar months.
    #[inline]
    #[must_use]
    pub const fn from_months(months: i32) -> Self {
        Self::new(months, 0, 0)
    }
    /// Creates a [`FrameInterval`] of `days` whole days.
    #[inline]
    #[must_use]
    pub const fn from_days(days: i32) -> Self {
        Self::new(0, days, 0)
    }
    /// Creates a [`FrameInterval`] of `nanos` nanoseconds.
    #[inline]
    #[must_use]
    pub const fn from_nanos(nanos: i64) -> Self {
        Self::new(0, 0, nanos)
    }
    /// Returns `true` if any component is negative.
    #[inline]
    #[must_use]
    pub const fn is_negative(self) -> bool {
        self.months < 0 || self.days < 0 || self.nanos < 0
    }
    /// Adds `count` of a named SQL interval unit (e.g. `"day"`, `"minutes"`, `"h"`) to `self`
    /// using checked arithmetic.
    pub fn add_unit(&mut self, unit: &str, count: i64) -> Result<(), &'static str> {
        let mut buf = [0u8; 16];
        if unit.len() > buf.len() {
            return Err("unknown interval unit");
        }
        for (dst, b) in buf.iter_mut().zip(unit.bytes()) {
            *dst = b.to_ascii_lowercase();
        }
        let lower =
            core::str::from_utf8(&buf[..unit.len()]).map_err(|_| "unknown interval unit")?;
        let (m, d, ns) = match lower {
            "year" | "years" | "y" => (12i64, 0i64, 0i64),
            "quarter" | "quarters" => (3, 0, 0),
            "month" | "months" | "mon" => (1, 0, 0),
            "week" | "weeks" | "w" => (0, 7, 0),
            "day" | "days" | "d" => (0, 1, 0),
            "hour" | "hours" | "h" => (0, 0, 3_600_000_000_000i64),
            "minute" | "minutes" | "min" | "m" => (0, 0, 60_000_000_000),
            "second" | "seconds" | "sec" | "s" => (0, 0, 1_000_000_000),
            "millisecond" | "milliseconds" | "ms" => (0, 0, 1_000_000),
            "microsecond" | "microseconds" | "us" => (0, 0, 1_000),
            "nanosecond" | "nanoseconds" | "ns" => (0, 0, 1),
            _ => return Err("unknown interval unit"),
        };
        fn add_scaled<T: Copy + Into<i128> + TryFrom<i128>>(
            dst: &mut T,
            count: i64,
            scale: i64,
        ) -> Result<(), &'static str> {
            let add = i128::from(count)
                .checked_mul(i128::from(scale))
                .ok_or("interval overflow")?;
            *dst = T::try_from((*dst).into() + add).map_err(|_| "interval overflow")?;
            Ok(())
        }
        if m != 0 {
            add_scaled(&mut self.months, count, m)
        } else if d != 0 {
            add_scaled(&mut self.days, count, d)
        } else {
            add_scaled(&mut self.nanos, count, ns)
        }
    }
    /// Parses a SQL interval string such as `'5 minutes'`, `'1 day'`, `'1 h'`, or `'0 hours 1 day'`.
    pub fn parse_str(raw: &str) -> Result<Self, &'static str> {
        let mut parts = raw.split_whitespace();
        let mut out = Self::default();
        let mut any = false;
        while let Some(num_s) = parts.next() {
            let Some(unit) = parts.next() else {
                return Err("malformed interval string (expected '<count> <unit>')");
            };
            let count: i64 = num_s
                .parse()
                .map_err(|_| "invalid interval numeric value")?;
            out.add_unit(unit, count)?;
            any = true;
        }
        if !any {
            return Err("empty interval string");
        }
        Ok(out)
    }
}

/// Endpoint of a [`WindowFrame`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum FrameBound {
    /// Start of the partition (`UNBOUNDED PRECEDING`).
    UnboundedPreceding,
    /// Relative preceding offset (`n PRECEDING`).
    Preceding(i64),
    /// Temporal interval preceding offset (`INTERVAL ... PRECEDING`).
    PrecedingInterval(FrameInterval),
    /// Current row or current peer group (`CURRENT ROW`).
    CurrentRow,
    /// Relative following offset (`n FOLLOWING`).
    Following(i64),
    /// Temporal interval following offset (`INTERVAL ... FOLLOWING`).
    FollowingInterval(FrameInterval),
    /// End of the partition (`UNBOUNDED FOLLOWING`).
    UnboundedFollowing,
}

/// Window frame clause specifying which rows contribute to framed window aggregates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct WindowFrame {
    /// Physical `ROWS`, value-based `RANGE`, or peer-group `GROUPS` semantics.
    pub kind: FrameKind,
    /// Lower frame boundary.
    pub start: FrameBound,
    /// Upper frame boundary.
    pub end: FrameBound,
    /// Optional frame exclusion mode (`EXCLUDE NO OTHERS` by default).
    pub exclude: FrameExclude,
}

impl WindowFrame {
    /// Creates a [`WindowFrame`] with [`FrameExclude::NoOthers`].
    #[inline]
    #[must_use]
    pub const fn new(kind: FrameKind, start: FrameBound, end: FrameBound) -> Self {
        Self {
            kind,
            start,
            end,
            exclude: FrameExclude::NoOthers,
        }
    }

    /// Returns this frame with `exclude` applied.
    #[inline]
    #[must_use]
    pub const fn with_exclude(mut self, exclude: FrameExclude) -> Self {
        self.exclude = exclude;
        self
    }
}

impl Default for WindowFrame {
    #[inline]
    fn default() -> Self {
        Self {
            kind: FrameKind::Range,
            start: FrameBound::UnboundedPreceding,
            end: FrameBound::CurrentRow,
            exclude: FrameExclude::NoOthers,
        }
    }
}

/// Complete specification for a vectorized window operator.
///
/// Ordering and peer-equality comparison semantics are supplied by the enclosing [`PlanNode`]'s
/// [`EvalDialect::cmp_mode`].
#[derive(Debug, Clone, PartialEq)]
pub struct WindowSpec {
    /// Zero-based partition key columns (empty means a single partition).
    pub partition_by: Vec<usize>,
    /// Intra-partition sort keys.
    pub order_by: Vec<SortKey>,
    /// Window frame applied to framed aggregate functions.
    pub frame: WindowFrame,
    /// Window functions appended to the output schema in order.
    pub funcs: Vec<WindowOp>,
}

impl WindowSpec {
    /// Creates a new [`WindowSpec`].
    #[inline]
    #[must_use]
    pub fn new(
        partition_by: Vec<usize>,
        order_by: Vec<SortKey>,
        frame: WindowFrame,
        funcs: Vec<WindowOp>,
    ) -> Self {
        Self {
            partition_by,
            order_by,
            frame,
            funcs,
        }
    }
}

/// Compact arena index referencing a node inside a [`PlanArena`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct PlanId(pub u32);

/// Format-agnostic logical identifier for a scan source.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum ScanSourceId {
    /// Positional input stream (`0` = primary input).
    Input(u32),
    /// Named relation, CTE, or `--with` binding.
    Named(String),
}

/// Relational set operation kind (`UNION`, `INTERSECT`, `EXCEPT`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SetOpKind {
    /// Set union (`UNION [ALL]`).
    Union,
    /// Set intersection (`INTERSECT [ALL]`).
    Intersect,
    /// Set difference (`EXCEPT [ALL]`).
    Except,
}

/// Specification for streaming `generate_series(start, stop[, step])`.
#[derive(Debug, Clone, PartialEq)]
pub struct GenerateSeriesSpec {
    /// Constant start bound (`Int64`, `Float64`, `Date32`, `Timestamp64`, or `Null`).
    pub start: ScalarValue,
    /// Constant stop bound (same domain as `start`, or `Null`).
    pub stop: ScalarValue,
    /// Optional numeric step (`Int64` or `Float64`).
    pub step: Option<ScalarValue>,
    /// Optional calendar/duration step for temporal series (`Date32` / `Timestamp64`).
    pub step_interval: Option<FrameInterval>,
    /// Logical output column type.
    pub output_type: LogicalType,
}

/// Relational and VM operator node kinds stored inside [`PlanArena`].
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum PlanOp {
    /// Format-agnostic scan with optional projection, pushed predicates, and row limit.
    Scan {
        /// Logical scan target.
        source: ScanSourceId,
        /// Optional projected column indices.
        projection: Option<Vec<usize>>,
        /// Pushed single-column scan predicates.
        pushed_predicates: Vec<ScanPredicate>,
        /// Optional pushed row limit (`LIMIT n` when safe to apply at scan time).
        limit: Option<usize>,
    },
    /// Inline constant or expression row set (`VALUES (...), (...)`).
    Values {
        /// Row expressions referencing [`PlanArena::exprs`].
        rows: Vec<Vec<ExprId>>,
    },
    /// Streaming series generator table function (`generate_series(start, stop[, step])`).
    GenerateSeries {
        /// Bounds, step, and output type specification.
        spec: GenerateSeriesSpec,
    },
    /// Row-level filter predicate referencing [`PlanArena::exprs`].
    Filter {
        /// Upstream input node.
        input: PlanId,
        /// Boolean filter expression inside [`PlanArena::exprs`].
        predicate: ExprId,
    },
    /// Column projection / computed expressions referencing [`PlanArena::exprs`].
    Project {
        /// Upstream input node.
        input: PlanId,
        /// Output expressions in schema order inside [`PlanArena::exprs`].
        exprs: Vec<ExprId>,
    },
    /// Deduplication (`SELECT DISTINCT` or `SELECT DISTINCT ON (on_cols)`).
    Distinct {
        /// Upstream input node.
        input: PlanId,
        /// Key columns for `DISTINCT ON` (empty means all columns).
        on_cols: Vec<usize>,
    },
    /// Grouped or ungrouped hash aggregation.
    HashAggregate {
        /// Upstream input node.
        input: PlanId,
        /// Aggregation specification.
        spec: AggregateSpec,
    },
    /// Partitioned / ordered window evaluation.
    Window {
        /// Upstream input node.
        input: PlanId,
        /// Window specification.
        spec: WindowSpec,
    },
    /// Full relation sort (comparison mode governed by [`PlanNode::dialect`]).
    Sort {
        /// Upstream input node.
        input: PlanId,
        /// Sort keys.
        keys: Vec<SortKey>,
    },
    /// Bounded top-K sort (comparison mode governed by [`PlanNode::dialect`]).
    TopK {
        /// Upstream input node.
        input: PlanId,
        /// Sort keys.
        keys: Vec<SortKey>,
        /// Maximum output rows.
        limit: usize,
    },
    /// Row slice (`LIMIT` / `OFFSET`).
    Limit {
        /// Upstream input node.
        input: PlanId,
        /// Maximum rows to emit (`None` means unbounded).
        limit: Option<usize>,
        /// Leading rows to skip.
        offset: usize,
    },
    /// Physical hash join (`left` = probe, `right` = build).
    HashJoin {
        /// Left (probe) input.
        left: PlanId,
        /// Right (build) input.
        right: PlanId,
        /// Join specification.
        spec: JoinSpec,
    },
    /// Logical correlated dependent join (`LATERAL` / subquery link) eliminated during
    /// top-down Neumann–Kemper unnesting.
    DependentJoin {
        /// Outer (left) input providing correlated columns.
        left: PlanId,
        /// Inner (right) subquery input referencing `correlated_cols`.
        right: PlanId,
        /// Target join semantics (`Inner`, `Left`, `Semi`, `Anti`, `Mark`, `Single`).
        kind: JoinKind,
        /// Outer column indices referenced by `right`.
        correlated_cols: Vec<usize>,
        /// Optional residual predicate referencing concatenated `[left..., right...]` inside
        /// [`PlanArena::exprs`].
        residual: Option<ExprId>,
        /// Default non-null aggregate results for empty correlated groups (e.g. `COUNT(*) -> 0`),
        /// indexed relative to `right`'s output columns.
        agg_null_defaults: Vec<(usize, ScalarValue)>,
    },
    /// Physical duplicate-eliminating join produced by subquery decorrelation.
    DelimJoin {
        /// Outer input whose distinct correlation keys feed matching [`PlanOp::DelimGet`] nodes.
        left: PlanId,
        /// Decorrelated inner input containing one or more [`PlanOp::DelimGet`] scans.
        right: PlanId,
        /// Equi-join specification combining `left` and `right` on the delim keys.
        spec: JoinSpec,
        /// Unique identifier pairing this join with its [`PlanOp::DelimGet`] consumer(s).
        delim_id: u32,
        /// Outer column indices projected into `delim_tables[delim_id]` for [`PlanOp::DelimGet`].
        delim_cols: Vec<usize>,
        /// Post-join null-to-default replacements for unmatched outer rows (e.g. `COUNT(*) -> 0`),
        /// indexed relative to the joined output columns.
        agg_null_defaults: Vec<(usize, ScalarValue)>,
    },
    /// Distinct correlation-key scan fed by an enclosing [`PlanOp::DelimJoin`] with matching
    /// `delim_id`.
    DelimGet {
        /// Identifier of the enclosing [`PlanOp::DelimJoin`].
        delim_id: u32,
        /// Outer column indices projected by this duplicate-eliminated scan.
        cols: Vec<usize>,
    },
    /// Set operation (`UNION`, `INTERSECT`, `EXCEPT`).
    SetOp {
        /// Set operation kind.
        kind: SetOpKind,
        /// Left input relation.
        left: PlanId,
        /// Right input relation.
        right: PlanId,
        /// `true` for multiset (`ALL`), `false` for deduplicated set semantics.
        all: bool,
    },
    /// Unnest a list/variant array column into rows, optionally appending 1-based ordinality.
    Unnest {
        /// Upstream input relation.
        input: PlanId,
        /// Source column index containing list/array values.
        col: usize,
        /// `true` to append a 1-based `Int64` ordinality column (`WITH ORDINALITY`).
        with_ordinality: bool,
        /// `true` to emit a single NULL-padded row when the list is empty or NULL (`LEFT JOIN`).
        outer: bool,
    },
    /// Recursive CTE fixpoint (`WITH RECURSIVE [USING KEY (...)]`).
    RecursiveCte {
        /// CTE name referenced by [`PlanOp::CteRef`] inside `step`.
        name: String,
        /// Non-recursive anchor term.
        anchor: PlanId,
        /// Recursive step term referencing `CteRef(name)`.
        step: PlanId,
        /// `true` for `UNION ALL`, `false` for deduplicated `UNION`.
        union_all: bool,
        /// Optional retained-state key column indices (`USING KEY (...)`).
        using_key: Vec<usize>,
    },
    /// Reference to the working table of an enclosing [`PlanOp::RecursiveCte`].
    CteRef {
        /// Name of the referenced CTE.
        name: String,
    },
    /// Spools a multi-referenced non-recursive CTE (`def`) once and exposes it to matching
    /// [`PlanOp::SharedCteScan`] consumers inside `body`.
    WithCte {
        /// Unique identifier pairing this CTE definition with its [`PlanOp::SharedCteScan`] nodes.
        cte_id: u32,
        /// CTE definition plan evaluated once.
        def: PlanId,
        /// Body plan containing [`PlanOp::SharedCteScan`] references to `cte_id`.
        body: PlanId,
    },
    /// Scan of a spooled non-recursive CTE defined by an enclosing [`PlanOp::WithCte`].
    SharedCteScan {
        /// Identifier of the enclosing [`PlanOp::WithCte`].
        cte_id: u32,
    },
    /// Pivot rows into columns (`PIVOT ... ON ... USING ... [GROUP BY ...]`).
    Pivot {
        /// Upstream input relation.
        input: PlanId,
        /// Column index pivoted into output columns (`ON`).
        on_col: usize,
        /// Static `IN (...)` values (empty for dynamic discovery).
        in_values: Vec<ScalarValue>,
        /// Group-by column indices.
        group_by: Vec<usize>,
        /// Aggregate specifications `(op, alias)` evaluated per pivot value.
        aggs: Vec<(AggOp, String)>,
        /// `true` when executed via the 2-stage dynamic pivot path (`> 20` values or dynamic `ON`).
        dynamic: bool,
    },
    /// Unpivot multiple columns into `(name_col, value_col)` rows.
    Unpivot {
        /// Upstream input relation.
        input: PlanId,
        /// Source column indices to unpivot.
        value_cols: Vec<usize>,
        /// Source column names matching `value_cols`.
        value_col_names: Vec<String>,
        /// Output column name holding the source column label.
        name_col: String,
        /// Output column name holding the unpivoted value.
        value_col: String,
        /// `true` to retain rows whose unpivoted value is `NULL` (`INCLUDE NULLS`).
        include_nulls: bool,
    },
    /// Schema metadata inspection (`DESCRIBE <query>`).
    Describe {
        /// Input relation whose schema is described.
        input: PlanId,
    },
    /// Statistical summary inspection (`SUMMARIZE <query>`).
    Summarize {
        /// Input relation whose per-column statistics are summarized.
        input: PlanId,
    },
    /// Plan inspection (`EXPLAIN [ANALYZE] <query>`).
    Explain {
        /// Input query plan to explain (and execute when `analyze` is `true`).
        input: PlanId,
        /// `true` for `EXPLAIN ANALYZE`.
        analyze: bool,
    },
    /// Cross-language embedded query expression (`~lang{body}`).
    Embed {
        /// Optional upstream input feeding the embedded language.
        input: Option<PlanId>,
        /// Target language identifier (e.g. `"jsonpath"`, `"xpath"`, `"css"`, `"jq"`).
        lang: String,
        /// Raw embedded query source text.
        body: String,
    },
    /// Per-row scalar cross-language embed (`~lang(target_col){body}`) appending one `Variant` column.
    RowEmbed {
        /// Upstream input rows.
        input: PlanId,
        /// Column index holding the per-row embed target value.
        target_col: usize,
        /// Optional boolean guard column (short-circuits to `NULL` when not `true`, e.g. `CASE WHEN`).
        guard_col: Option<usize>,
        /// Target language identifier (optionally carrying explicit `:mode` suffix).
        lang: String,
        /// Raw embedded query source text.
        body: String,
    },
    /// Resumable fork-stack `JqVm` evaluation with pass-through columns.
    JqVm {
        /// Upstream input node.
        input: PlanId,
        /// Compiled bytecode program.
        program: JqProgram,
        /// Zero-copy pass-through relational columns.
        passthrough_cols: Vec<usize>,
        /// Column index fed as `.` input.
        input_col: usize,
    },
}

macro_rules! dispatch_plan_children {
    ($self:expr, |$c:ident| $body:expr) => {
        match $self {
            Self::Filter { input: $c, .. }
            | Self::Project { input: $c, .. }
            | Self::Distinct { input: $c, .. }
            | Self::HashAggregate { input: $c, .. }
            | Self::Window { input: $c, .. }
            | Self::Sort { input: $c, .. }
            | Self::TopK { input: $c, .. }
            | Self::Limit { input: $c, .. }
            | Self::Unnest { input: $c, .. }
            | Self::Pivot { input: $c, .. }
            | Self::Unpivot { input: $c, .. }
            | Self::Describe { input: $c }
            | Self::Summarize { input: $c }
            | Self::Explain { input: $c, .. }
            | Self::JqVm { input: $c, .. }
            | Self::RowEmbed { input: $c, .. }
            | Self::Embed {
                input: Some($c), ..
            } => {
                $body;
            }
            Self::HashJoin { left, right, .. }
            | Self::DependentJoin { left, right, .. }
            | Self::DelimJoin { left, right, .. }
            | Self::SetOp { left, right, .. }
            | Self::RecursiveCte {
                anchor: left,
                step: right,
                ..
            }
            | Self::WithCte {
                def: left,
                body: right,
                ..
            } => {
                {
                    let $c = left;
                    $body;
                }
                {
                    let $c = right;
                    $body;
                }
            }
            Self::Scan { .. }
            | Self::Values { .. }
            | Self::GenerateSeries { .. }
            | Self::DelimGet { .. }
            | Self::CteRef { .. }
            | Self::SharedCteScan { .. }
            | Self::Embed { input: None, .. } => {}
        }
    };
}

macro_rules! dispatch_plan_exprs {
    (@reborrow $x:expr, ) => { &*$x };
    (@reborrow $x:expr, mut) => { &mut *$x };
    ($self:expr, $plan_exprs:expr, $iter:ident, $opt:ident, [$($m:ident)?], |$arena:ident, $e:ident, $in_plan:ident| $body:expr) => {
        match $self {
            Self::Filter { predicate: $e, .. } => {
                let ($arena, $in_plan) = (dispatch_plan_exprs!(@reborrow $plan_exprs, $($m)?), true);
                $body;
            }
            Self::Project { exprs, .. } => {
                for $e in exprs.$iter() {
                    let ($arena, $in_plan) = (dispatch_plan_exprs!(@reborrow $plan_exprs, $($m)?), true);
                    $body;
                }
            }
            Self::Values { rows } => {
                for r in rows.$iter() {
                    for $e in r.$iter() {
                        let ($arena, $in_plan) = (dispatch_plan_exprs!(@reborrow $plan_exprs, $($m)?), true);
                        $body;
                    }
                }
            }
            Self::DependentJoin { residual: Some($e), .. } => {
                let ($arena, $in_plan) = (dispatch_plan_exprs!(@reborrow $plan_exprs, $($m)?), true);
                $body;
            }
            Self::HashJoin { spec, .. } | Self::DelimJoin { spec, .. } => {
                if let Some(($arena, $e)) = spec.residual.$opt() {
                    let $in_plan = false;
                    $body;
                }
            }
            _ => {}
        }
    };
}

impl PlanOp {
    /// Applies `f` to every child [`PlanId`] inside this operator, returning a transformed copy.
    pub fn try_map_children<E>(
        mut self,
        f: &mut impl FnMut(PlanId) -> Result<PlanId, E>,
    ) -> Result<Self, E> {
        dispatch_plan_children!(&mut self, |c| *c = f(*c)?);
        Ok(self)
    }

    /// Invokes `f` on every direct child [`PlanId`] of this operator.
    pub fn for_each_child(&self, mut f: impl FnMut(PlanId)) {
        dispatch_plan_children!(self, |c| f(*c));
    }

    /// Visits every [`ExprId`] directly owned by this operator (`in_plan == true` for expressions
    /// in the plan's [`ExprArena`], `false` for join-local residual arenas).
    pub fn try_visit_exprs<E>(
        &self,
        plan_exprs: &ExprArena,
        f: &mut impl FnMut(&ExprArena, ExprId, bool) -> Result<(), E>,
    ) -> Result<(), E> {
        dispatch_plan_exprs!(self, plan_exprs, iter, as_ref, [], |a, e, ip| f(a, *e, ip)?);
        Ok(())
    }

    /// Rewrites every [`ExprId`] directly owned by this operator in place.
    pub fn rewrite_exprs(
        &mut self,
        plan_exprs: &mut ExprArena,
        f: &mut impl FnMut(&mut ExprArena, ExprId) -> ExprId,
    ) {
        dispatch_plan_exprs!(self, plan_exprs, iter_mut, as_mut, [mut], |a, e, _ip| *e =
            f(a, *e));
    }
}

/// Node inside a [`PlanArena`], tagged with its [`EvalDialect`], output schema, and optional
/// output column names.
#[derive(Debug, Clone, PartialEq)]
pub struct PlanNode {
    /// Evaluation dialect governing this operator.
    pub dialect: EvalDialect,
    /// Operator payload.
    pub op: PlanOp,
    /// Output logical column schema.
    pub output_schema: Vec<LogicalType>,
    /// Optional output column names parallel to [`Self::output_schema`].
    pub output_names: Vec<String>,
}

/// Dual-arena query plan DAG storing flat [`PlanNode`]s alongside a flat [`ExprArena`].
#[derive(Debug, Clone, PartialEq, Default)]
pub struct PlanArena {
    nodes: Vec<PlanNode>,
    exprs: ExprArena,
    root: Option<PlanId>,
}

impl PlanArena {
    /// Creates an empty dual-arena plan DAG.
    #[inline]
    #[must_use]
    pub const fn new() -> Self {
        Self {
            nodes: Vec::new(),
            exprs: ExprArena::new(),
            root: None,
        }
    }

    crate::model::ref_getters! {
        /// Returns a shared reference to the companion [`ExprArena`].
        fn exprs -> &ExprArena = |s| &s.exprs;
        /// Returns the root [`PlanId`], if any.
        fn root -> Option<PlanId> = |s| s.root;
        /// Returns all nodes stored in this arena.
        fn nodes -> &[PlanNode] = |s| &s.nodes;
        /// Returns the number of nodes in this plan.
        fn len -> usize = |s| s.nodes.len();
        /// Returns `true` if this plan contains zero nodes.
        fn is_empty -> bool = |s| s.nodes.is_empty();
    }

    /// Returns a mutable reference to the companion [`ExprArena`].
    #[inline]
    #[must_use]
    pub const fn exprs_mut(&mut self) -> &mut ExprArena {
        &mut self.exprs
    }

    /// Inserts a node into the arena, updates the root, and returns its [`PlanId`].
    pub fn add_node(
        &mut self,
        dialect: EvalDialect,
        op: PlanOp,
        output_schema: Vec<LogicalType>,
    ) -> PlanId {
        self.add_named_node(dialect, op, output_schema, Vec::new())
    }

    /// Inserts a node with explicit output column names, updates the root, and returns its [`PlanId`].
    pub fn add_named_node(
        &mut self,
        dialect: EvalDialect,
        op: PlanOp,
        output_schema: Vec<LogicalType>,
        output_names: Vec<String>,
    ) -> PlanId {
        let id = PlanId(u32::try_from(self.nodes.len()).expect("PlanArena exceeded u32::MAX"));
        self.nodes.push(PlanNode {
            dialect,
            op,
            output_schema,
            output_names,
        });
        self.root = Some(id);
        id
    }

    /// Explicitly sets the root [`PlanId`].
    #[inline]
    pub fn set_root(&mut self, root: PlanId) {
        self.root = Some(root);
    }

    /// Returns the [`PlanNode`] at `id`.
    #[inline]
    #[must_use]
    pub fn node(&self, id: PlanId) -> Option<&PlanNode> {
        self.nodes.get(id.0 as usize)
    }

    /// Returns a mutable reference to the [`PlanNode`] at `id`.
    #[inline]
    #[must_use]
    pub fn node_mut(&mut self, id: PlanId) -> Option<&mut PlanNode> {
        self.nodes.get_mut(id.0 as usize)
    }

    /// Prunes a `PlanOp::Scan` node at `id` to `need` (plus any columns referenced by
    /// `pushed_predicates`), composing onto any existing `projection` when `allow_existing_proj`
    /// is `true`. Returns the old-to-new column remap if any columns were pruned.
    pub(crate) fn prune_scan_columns(
        &mut self,
        id: PlanId,
        mut need: alloc::collections::BTreeSet<usize>,
        allow_existing_proj: bool,
        allow_empty: bool,
    ) -> Option<Vec<Option<usize>>> {
        let n = self.node_mut(id)?;
        let orig = n.output_schema.len();
        let PlanOp::Scan {
            projection,
            pushed_predicates,
            ..
        } = &mut n.op
        else {
            return None;
        };
        if !allow_existing_proj && projection.is_some() {
            return None;
        }
        need.extend(pushed_predicates.iter().map(|sp| sp.col));
        if (!allow_empty && need.is_empty()) || need.len() >= orig {
            return None;
        }
        let kept: Vec<usize> = need.into_iter().collect();
        let mut map = alloc::vec![None; orig];
        for (new_i, &old_i) in kept.iter().enumerate() {
            map[old_i] = Some(new_i);
        }
        *projection = Some(match projection.take() {
            Some(old) => kept.iter().map(|&k| old[k]).collect(),
            None => kept.clone(),
        });
        for sp in pushed_predicates {
            sp.col = map.get(sp.col).copied().flatten().unwrap_or(0);
        }
        n.output_schema = kept.iter().map(|&k| n.output_schema[k].clone()).collect();
        n.output_names = kept
            .iter()
            .filter_map(|&k| n.output_names.get(k).cloned())
            .collect();
        Some(map)
    }

    /// Computes output `(schema, names)` for a join of `kind` over left and right metadata.
    #[must_use]
    pub fn join_output_meta(
        kind: JoinKind,
        left_schema: &[LogicalType],
        left_names: &[String],
        right_schema: &[LogicalType],
        right_names: &[String],
    ) -> (Vec<LogicalType>, Vec<String>) {
        let (mut s, mut n) = (left_schema.to_vec(), left_names.to_vec());
        match kind {
            JoinKind::Semi | JoinKind::Anti => {}
            JoinKind::Mark => {
                s.push(LogicalType::Bool);
                if !left_names.is_empty() || !right_names.is_empty() {
                    n.push(String::from("_mark"));
                }
            }
            _ => {
                s.extend_from_slice(right_schema);
                n.extend_from_slice(right_names);
            }
        }
        (s, n)
    }
}
