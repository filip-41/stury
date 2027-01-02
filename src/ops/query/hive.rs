//! Pure `no_std + alloc` Hive partition discovery, glob matching, cross-file type widening,
//! strict 3VL partition pruning, filesystem-safe partition-key encoding, and pre-bind SQL glob
//! target extraction (zero `std::fs`, zero `std::collections`).

#![forbid(unsafe_code)]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;

use crate::engine::eval_expr_arena;
use crate::host::is_windows_reserved_name;
use crate::ir::{BinaryOp, BuiltinId, EvalDialect, ExprArena, ExprId, UnaryOp};
use crate::lang::sql::glob_extract::extract_raw_table_sources_ex;
pub use crate::lang::sql::glob_extract::{
    RawPartExpr as PartExpr, RawPartPatternKind as PartPatternKind, RawPartUnaryOp as PartUnaryOp,
    RawSourceKind as SourceKind, RawTableExtraction as TableExtraction,
    RawTableSourceTarget as TableSourceTarget, TableExtractError,
};
use crate::model::columnar::{LogicalType, ScalarValue, VariantRef, VectorBatch};
use crate::model::datetime::parse_iso_date32;

/// Sentinel directory value representing SQL `NULL` in Hive partitioning.
pub const HIVE_DEFAULT_PARTITION: &str = "__HIVE_DEFAULT_PARTITION__";
/// Maximum filesystem byte length permitted for a single encoded Hive partition directory segment.
pub const MAX_HIVE_SEGMENT_BYTES: usize = 255;
/// Hard cap on total patterns produced by brace expansion (`{a,b,c}`).
pub const MAX_BRACE_EXPANSIONS: usize = 64;
/// Hard cap on nested `{...}` brace depth during brace expansion.
const MAX_BRACE_DEPTH: usize = 4;

/// Error returned when a glob brace-alternation pattern exceeds safety bounds.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum BraceExpandError {
    /// Expansion would exceed the allowed maximum number of branches.
    TooManyExpansions {
        /// Maximum permitted expanded patterns.
        max: usize,
    },
    /// Brace nesting depth exceeds `MAX_BRACE_DEPTH`.
    NestingTooDeep {
        /// Maximum permitted brace nesting depth.
        max_depth: usize,
    },
}

impl fmt::Display for BraceExpandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TooManyExpansions { max } => write!(
                f,
                "glob brace expansion exceeds maximum of {max} expanded patterns"
            ),
            Self::NestingTooDeep { max_depth } => {
                write!(f, "glob brace nesting exceeds maximum depth of {max_depth}")
            }
        }
    }
}

impl core::error::Error for BraceExpandError {}

/// Parses `sql` and returns all string-literal `FROM '<glob>'` and table-function (`read_*`)
/// targets along with whether the query references an unshadowed primary input placeholder.
pub fn extract_table_source_targets_ex(
    sql: &str,
    params: &BTreeMap<String, ScalarValue>,
) -> Result<TableExtraction, TableExtractError> {
    extract_raw_table_sources_ex(sql, params)
}

// ---------------------------------------------------------------------------
// Bounded `{a,b,c}` brace expansion (`no_std + alloc`)
// ---------------------------------------------------------------------------

/// If `bytes[start] == b'['` starts a closed glob character class `[...]`, returns the byte index
/// immediately past its closing `]`. Unclosed `[` returns `None` (treated literally).
fn find_char_class_end(bytes: &[u8], start: usize) -> Option<usize> {
    let n = bytes.len();
    let mut i = start + 1;
    if i >= n {
        return None;
    }
    if matches!(bytes[i], b'!' | b'^') {
        i += 1;
    }
    let first_pos = i;
    while i < n {
        if bytes[i] == b']' && i > first_pos {
            return Some(i + 1);
        }
        i += 1;
    }
    None
}

/// Advances past a `[...]` character class when one exists at `i`, returning the next index.
#[inline]
fn skip_char_class(bytes: &[u8], i: usize, no_closing_bracket: &mut bool) -> usize {
    if !*no_closing_bracket {
        if let Some(end) = find_char_class_end(bytes, i) {
            return end;
        }
        *no_closing_bracket = true;
    }
    i + 1
}

/// Scans `bytes` starting at `open` (where `bytes[open] == b'{'`) to locate its matching `}`
/// (skipping `[...]` character classes and nested `{...}` pairs) and collects top-level comma
/// byte positions at level 1.
fn scan_brace_group(bytes: &[u8], open: usize) -> Option<(usize, Vec<usize>)> {
    let n = bytes.len();
    let mut i = open + 1;
    let mut depth = 1usize;
    let mut commas = Vec::new();
    let mut no_closing_bracket = false;
    while i < n {
        match bytes[i] {
            b'[' => i = skip_char_class(bytes, i, &mut no_closing_bracket),
            b'{' => {
                depth += 1;
                i += 1;
            }
            b'}' => {
                depth -= 1;
                if depth == 0 {
                    return Some((i, commas));
                }
                i += 1;
            }
            b',' if depth == 1 => {
                commas.push(i);
                i += 1;
            }
            _ => i += 1,
        }
    }
    None
}

fn check_brace_depth(pattern: &str) -> Result<(), BraceExpandError> {
    let bytes = pattern.as_bytes();
    let mut i = 0usize;
    let mut depth = 0usize;
    let mut no_closing_bracket = false;
    while i < bytes.len() {
        match bytes[i] {
            b'[' => i = skip_char_class(bytes, i, &mut no_closing_bracket),
            b'{' => {
                depth += 1;
                if depth > MAX_BRACE_DEPTH {
                    return Err(BraceExpandError::NestingTooDeep {
                        max_depth: MAX_BRACE_DEPTH,
                    });
                }
                i += 1;
            }
            b'}' => {
                depth = depth.saturating_sub(1);
                i += 1;
            }
            _ => i += 1,
        }
    }
    Ok(())
}

/// Finds the first expandable `{...,...}` group in `s` (skipping `[...]` character classes and
/// non-expandable `{single}` groups).
fn find_first_expandable_brace(s: &str) -> Option<(usize, usize, Vec<usize>)> {
    let bytes = s.as_bytes();
    let last_rbrace = bytes.iter().rposition(|&b| b == b'}')?;
    let mut i = 0usize;
    let mut no_closing_bracket = false;
    while i < last_rbrace {
        match bytes[i] {
            b'[' => i = skip_char_class(bytes, i, &mut no_closing_bracket),
            b'{' => {
                if let Some((close, commas)) = scan_brace_group(bytes, i)
                    && !commas.is_empty()
                {
                    return Some((i, close, commas));
                }
                i += 1;
            }
            _ => i += 1,
        }
    }
    None
}

fn expand_braces_inner(
    s: &str,
    depth: usize,
    budget: usize,
    orig_max: usize,
) -> Result<Vec<String>, BraceExpandError> {
    if budget == 0 {
        return Err(BraceExpandError::TooManyExpansions { max: orig_max });
    }
    let Some((open, close, commas)) = find_first_expandable_brace(s) else {
        return Ok(vec![String::from(s)]);
    };
    if depth + 1 > MAX_BRACE_DEPTH {
        return Err(BraceExpandError::NestingTooDeep {
            max_depth: MAX_BRACE_DEPTH,
        });
    }
    let prefix = &s[..open];
    let suffix = &s[close + 1..];

    let mut expanded_alts = Vec::new();
    let mut alt_start = open + 1;
    for comma in commas.into_iter().chain(core::iter::once(close)) {
        let alt = &s[alt_start..comma];
        let rem = budget.saturating_sub(expanded_alts.len());
        if rem == 0 {
            return Err(BraceExpandError::TooManyExpansions { max: orig_max });
        }
        let mut sub = expand_braces_inner(alt, depth + 1, rem, orig_max)?;
        if expanded_alts.len().saturating_add(sub.len()) > budget {
            return Err(BraceExpandError::TooManyExpansions { max: orig_max });
        }
        expanded_alts.append(&mut sub);
        alt_start = comma + 1;
    }

    let suffix_budget = budget / expanded_alts.len().max(1);
    let expanded_suffixes = expand_braces_inner(suffix, depth, suffix_budget, orig_max)?;
    let total = expanded_alts
        .len()
        .checked_mul(expanded_suffixes.len())
        .filter(|&n| n <= budget)
        .ok_or(BraceExpandError::TooManyExpansions { max: orig_max })?;

    let mut out = Vec::with_capacity(total);
    for alt in &expanded_alts {
        for suf in &expanded_suffixes {
            let mut joined = String::with_capacity(prefix.len() + alt.len() + suf.len());
            joined.push_str(prefix);
            joined.push_str(alt);
            joined.push_str(suf);
            out.push(joined);
        }
    }
    Ok(out)
}

/// Expands bounded `{a,b,c}` brace alternations in `pattern` (`no_std + alloc`).
///
/// - Braces inside `[...]` character classes are treated literally.
/// - Only `{...}` groups containing at least one top-level `,` are expanded (literal `{id}` stays
///   untouched).
/// - Empty alternatives (e.g. `foo{,.bak}.yaml`) and nested braces up to `MAX_BRACE_DEPTH` are
///   supported.
/// - Rejects patterns exceeding `max_expansions` or `MAX_BRACE_DEPTH`.
pub fn expand_braces(
    pattern: &str,
    max_expansions: usize,
) -> Result<Vec<String>, BraceExpandError> {
    check_brace_depth(pattern)?;
    expand_braces_inner(pattern, 0, max_expansions, max_expansions)
}

// ---------------------------------------------------------------------------
// Pure glob matcher (`*`, `**`, `?`, `[...]`)
// ---------------------------------------------------------------------------

/// Returns `true` if `s` contains glob metacharacters (`*`, `?`, `[`) or an expandable
/// `{...,...}` brace group.
#[inline]
#[must_use]
pub fn has_glob_meta(s: &str) -> bool {
    s.bytes().any(|b| matches!(b, b'*' | b'?' | b'[')) || find_first_expandable_brace(s).is_some()
}

fn normalize_slashes(s: &str) -> String {
    if !s.contains('\\') {
        return String::from(s);
    }
    s.replace('\\', "/")
}

/// Splits `pattern` into `(literal_base_dir, relative_glob_pattern)` with `/` separators.
///
/// When `pattern` has no glob metacharacters, returns `(normalized_pattern, "")`.
#[must_use]
pub fn glob_base_dir(pattern: &str) -> (String, String) {
    let norm = normalize_slashes(pattern);
    let first_wild = norm.bytes().position(|b| matches!(b, b'*' | b'?' | b'['));
    let first_brace = find_first_expandable_brace(&norm).map(|(open, _, _)| open);
    let first_meta = match (first_wild, first_brace) {
        (Some(a), Some(b)) => a.min(b),
        (Some(a), None) | (None, Some(a)) => a,
        (None, None) => return (norm, String::new()),
    };
    let abs = norm.starts_with('/');
    let (lit_prefix, glob_suffix) = match norm[..first_meta].rfind('/') {
        Some(slash) => (&norm[..slash], &norm[slash + 1..]),
        None => ("", norm.as_str()),
    };
    let lit_parts: Vec<&str> = lit_prefix.split('/').filter(|p| !p.is_empty()).collect();
    let glob_parts: Vec<&str> = glob_suffix.split('/').filter(|p| !p.is_empty()).collect();
    let base = if lit_parts.is_empty() {
        if abs {
            String::from("/")
        } else {
            String::from(".")
        }
    } else if abs {
        format!("/{}", lit_parts.join("/"))
    } else if lit_parts.len() == 1
        && lit_parts[0].len() == 2
        && crate::model::glob::is_ascii_drive_prefix(lit_parts[0])
    {
        format!("{}/", lit_parts[0])
    } else {
        lit_parts.join("/")
    };
    (base, glob_parts.join("/"))
}

/// Matches `path` against `pattern` supporting `*` (single segment), `**` (zero or more path
/// segments), `?` (single char within segment), and `[abc]` / `[a-z]` / `[!abc]` / `[^abc]`
/// character classes.
#[inline]
#[must_use]
pub fn match_glob(pattern: &str, path: &str) -> bool {
    crate::model::glob::match_normalized_path_glob(pattern, path)
}

// ---------------------------------------------------------------------------
// Percent decoding / encoding & Hive `key=value` segment parsing
// ---------------------------------------------------------------------------

pub use crate::model::format_validate::percent_decode;

/// Percent-encodes any byte outside `[A-Za-z0-9._-]` using uppercase `%XX` escapes.
#[inline]
#[must_use]
fn percent_encode_component(s: &str) -> String {
    crate::model::format_validate::percent_encode(s, b"")
}

/// Extracts `(decoded_key, Option<decoded_value>)` pairs from directory segments of `path`.
///
/// The final filename segment is ignored. Empty values and `__HIVE_DEFAULT_PARTITION__` decode
/// to `None` (SQL `NULL`).
#[must_use]
pub fn parse_hive_segments(path: &str) -> Vec<(String, Option<String>)> {
    let norm = normalize_slashes(path);
    let mut parts: Vec<&str> = norm.split('/').filter(|p| !p.is_empty()).collect();
    if parts.is_empty() {
        return Vec::new();
    }
    // Drop the trailing filename segment.
    parts.pop();
    let mut out = Vec::new();
    for seg in parts {
        let Some(eq) = seg.find('=') else {
            continue;
        };
        if eq == 0 {
            continue;
        }
        let raw_k = &seg[..eq];
        let raw_v = &seg[eq + 1..];
        let key = percent_decode(raw_k);
        if key.is_empty() || key == "." || key == ".." || key.contains(['/', '\0']) {
            continue;
        }
        let val = if raw_v.is_empty() {
            None
        } else {
            let dv = percent_decode(raw_v);
            if dv.is_empty() || dv == HIVE_DEFAULT_PARTITION {
                None
            } else {
                Some(dv)
            }
        };
        if let Some(pos) = out
            .iter()
            .position(|(k, _): &(String, Option<String>)| k.eq_ignore_ascii_case(&key))
        {
            out[pos] = (key, val);
        } else {
            out.push((key, val));
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Cross-file Hive type inference & widening
// ---------------------------------------------------------------------------

/// Inferred widened Hive partition schema and per-file typed partition values.
#[derive(Debug, Clone, PartialEq)]
pub struct HiveSchema {
    /// Ordered `(column_name, widened_logical_type)` definitions.
    pub columns: Vec<(String, LogicalType)>,
    /// Per-file typed values aligned with `columns` (same length as input file slice).
    pub per_file_values: Vec<Vec<ScalarValue>>,
}

impl HiveSchema {
    /// Returns the set of lowercased Hive partition column names.
    #[must_use]
    pub fn lower_col_set(&self) -> BTreeSet<String> {
        self.columns
            .iter()
            .map(|(n, _)| n.to_ascii_lowercase())
            .collect()
    }

    /// Builds a lowercased `col_name -> ScalarValue` lookup map for `file_idx`.
    #[must_use]
    pub fn row_map(&self, file_idx: usize) -> BTreeMap<String, ScalarValue> {
        let vals = &self.per_file_values[file_idx];
        self.columns
            .iter()
            .zip(vals.iter())
            .map(|((name, _), val)| (name.to_ascii_lowercase(), val.clone()))
            .collect()
    }
}

fn parse_strict_i64(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.is_empty() {
        return None;
    }
    let digits = if b[0] == b'-' { &b[1..] } else { b };
    if digits.is_empty() || !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    s.parse::<i64>().ok()
}

fn parse_hive_date32(s: &str) -> Option<i32> {
    let b = s.as_bytes();
    if b.len() == 10 && b[4] == b'-' && b[7] == b'-' {
        parse_iso_date32(s)
    } else {
        None
    }
}

fn infer_raw_hive_type(val: Option<&str>) -> LogicalType {
    let Some(s) = val else {
        return LogicalType::Null;
    };
    if s.eq_ignore_ascii_case("true") || s.eq_ignore_ascii_case("false") {
        LogicalType::Bool
    } else if parse_strict_i64(s).is_some() {
        LogicalType::Int64
    } else if parse_hive_date32(s).is_some() {
        LogicalType::Date32
    } else {
        LogicalType::Utf8
    }
}

fn widen_hive_type(a: &LogicalType, b: &LogicalType) -> LogicalType {
    if *a == LogicalType::Null {
        return b.clone();
    }
    if *b == LogicalType::Null || a == b {
        return a.clone();
    }
    LogicalType::Utf8
}

fn parse_as_hive_scalar(raw: Option<&str>, ty: &LogicalType) -> ScalarValue {
    let Some(s) = raw else {
        return ScalarValue::Null;
    };
    match ty {
        LogicalType::Bool => {
            if s.eq_ignore_ascii_case("true") {
                ScalarValue::Bool(true)
            } else {
                ScalarValue::Bool(false)
            }
        }
        LogicalType::Int64 => parse_strict_i64(s)
            .map(ScalarValue::Int64)
            .unwrap_or_else(|| ScalarValue::Utf8(String::from(s))),
        LogicalType::Date32 => parse_hive_date32(s)
            .map(ScalarValue::Date32)
            .unwrap_or_else(|| ScalarValue::Utf8(String::from(s))),
        _ => ScalarValue::Utf8(String::from(s)),
    }
}

/// Infers widened Hive partition column types (`Int64`, `Date32`, `Bool`, `Utf8`) across ALL
/// matched files (must be called before partition pruning!).
#[must_use]
pub fn infer_hive_schema(per_file_segments: &[Vec<(String, Option<String>)>]) -> HiveSchema {
    let mut col_names: Vec<String> = Vec::new();
    let mut col_types: Vec<LogicalType> = Vec::new();
    let mut col_index: BTreeMap<String, usize> = BTreeMap::new();

    for segs in per_file_segments {
        for (k, v) in segs {
            let kl = k.to_ascii_lowercase();
            let vty = infer_raw_hive_type(v.as_deref());
            if let Some(&pos) = col_index.get(&kl) {
                col_types[pos] = widen_hive_type(&col_types[pos], &vty);
            } else {
                col_index.insert(kl, col_names.len());
                col_names.push(k.clone());
                col_types.push(vty);
            }
        }
    }
    for ty in &mut col_types {
        if *ty == LogicalType::Null {
            *ty = LogicalType::Utf8;
        }
    }

    let mut per_file_values = Vec::with_capacity(per_file_segments.len());
    for segs in per_file_segments {
        let mut row = vec![ScalarValue::Null; col_names.len()];
        for (k, v) in segs {
            let kl = k.to_ascii_lowercase();
            if let Some(&pos) = col_index.get(&kl) {
                row[pos] = parse_as_hive_scalar(v.as_deref(), &col_types[pos]);
            }
        }
        per_file_values.push(row);
    }

    HiveSchema {
        columns: col_names.into_iter().zip(col_types).collect(),
        per_file_values,
    }
}

// ---------------------------------------------------------------------------
// Strict 3VL partition-pruning evaluator
// ---------------------------------------------------------------------------

/// Four-state result for strict SQL 3VL partition pruning (`Indeterminate` never prunes).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TriBool {
    /// Definitively `TRUE`.
    True,
    /// Definitively `FALSE` (eligible to prune at top level).
    False,
    /// SQL `NULL` (eligible to prune at top level of `WHERE`).
    Null,
    /// Unknown / non-partition / unsupported / type mismatch (never prunes).
    Indeterminate,
}

impl TriBool {
    #[inline]
    const fn not(self) -> Self {
        match self {
            Self::True => Self::False,
            Self::False => Self::True,
            Self::Null => Self::Null,
            Self::Indeterminate => Self::Indeterminate,
        }
    }

    #[inline]
    const fn and(self, rhs: Self) -> Self {
        match (self, rhs) {
            (Self::False, _) | (_, Self::False) => Self::False,
            (Self::True, Self::True) => Self::True,
            (Self::Indeterminate, _) | (_, Self::Indeterminate) => Self::Indeterminate,
            _ => Self::Null,
        }
    }

    #[inline]
    const fn or(self, rhs: Self) -> Self {
        match (self, rhs) {
            (Self::True, _) | (_, Self::True) => Self::True,
            (Self::False, Self::False) => Self::False,
            (Self::Indeterminate, _) | (_, Self::Indeterminate) => Self::Indeterminate,
            _ => Self::Null,
        }
    }
}

/// Returns `true` iff every column reference in `expr` belongs to `table_alias` (if qualified)
/// and is present in `hive_cols_lower`, and `expr` contains no `Unknown` sub-expression.
#[must_use]
fn expr_is_partition_only(
    expr: &PartExpr,
    table_alias: Option<&str>,
    hive_cols_lower: &BTreeSet<String>,
) -> bool {
    match expr {
        PartExpr::Col { table, name } => {
            if let Some(q) = table
                && !table_alias.is_some_and(|a| a.eq_ignore_ascii_case(q))
            {
                return false;
            }
            hive_cols_lower.contains(&name.to_ascii_lowercase())
        }
        PartExpr::Lit(_) => true,
        PartExpr::Unary { expr, .. } | PartExpr::Cast { expr, .. } => {
            expr_is_partition_only(expr, table_alias, hive_cols_lower)
        }
        PartExpr::Binary { left, right, .. } | PartExpr::IsDistinctFrom { left, right, .. } => {
            expr_is_partition_only(left, table_alias, hive_cols_lower)
                && expr_is_partition_only(right, table_alias, hive_cols_lower)
        }
        PartExpr::Between { expr, lo, hi, .. } => {
            expr_is_partition_only(expr, table_alias, hive_cols_lower)
                && expr_is_partition_only(lo, table_alias, hive_cols_lower)
                && expr_is_partition_only(hi, table_alias, hive_cols_lower)
        }
        PartExpr::InList { expr, list, .. } => {
            expr_is_partition_only(expr, table_alias, hive_cols_lower)
                && list
                    .iter()
                    .all(|e| expr_is_partition_only(e, table_alias, hive_cols_lower))
        }
        PartExpr::Pattern {
            expr,
            pattern,
            escape,
            ..
        } => {
            expr_is_partition_only(expr, table_alias, hive_cols_lower)
                && expr_is_partition_only(pattern, table_alias, hive_cols_lower)
                && escape
                    .as_deref()
                    .is_none_or(|e| expr_is_partition_only(e, table_alias, hive_cols_lower))
        }
        PartExpr::Unknown => false,
    }
}

fn lower_part_expr(
    arena: &mut ExprArena,
    expr: &PartExpr,
    table_alias: Option<&str>,
    row: &BTreeMap<String, ScalarValue>,
) -> Option<ExprId> {
    match expr {
        PartExpr::Col { table, name } => {
            if let Some(q) = table
                && !table_alias.is_some_and(|a| a.eq_ignore_ascii_case(q))
            {
                return None;
            }
            Some(arena.lit_expr(row.get(&name.to_ascii_lowercase())?.clone()))
        }
        PartExpr::Lit(v) => Some(arena.lit_expr(v.clone())),
        PartExpr::Unary { op, expr } => {
            let e = lower_part_expr(arena, expr, table_alias, row)?;
            let uop = match op {
                PartUnaryOp::Neg => UnaryOp::Neg,
                PartUnaryOp::Not => UnaryOp::Not,
                PartUnaryOp::IsNull => UnaryOp::IsNull,
                PartUnaryOp::IsNotNull => UnaryOp::IsNotNull,
            };
            Some(arena.unary(uop, e))
        }
        PartExpr::Binary { op, left, right }
            if matches!(
                op,
                BinaryOp::And
                    | BinaryOp::Or
                    | BinaryOp::Eq
                    | BinaryOp::Ne
                    | BinaryOp::Lt
                    | BinaryOp::Le
                    | BinaryOp::Gt
                    | BinaryOp::Ge
            ) =>
        {
            let l = lower_part_expr(arena, left, table_alias, row)?;
            let r = lower_part_expr(arena, right, table_alias, row)?;
            Some(arena.binary(*op, l, r))
        }
        PartExpr::Binary { .. } | PartExpr::Unknown => None,
        PartExpr::IsDistinctFrom {
            left,
            right,
            negated,
        } => {
            let l = lower_part_expr(arena, left, table_alias, row)?;
            let r = lower_part_expr(arena, right, table_alias, row)?;
            let l_null = arena.unary(UnaryOp::IsNull, l);
            let r_null = arena.unary(UnaryOp::IsNull, r);
            let any_null = arena.binary(BinaryOp::Or, l_null, r_null);
            let dist = arena.is_distinct_from(l, r, *negated);
            // Guard non-null comparisons with `=` so incompatible types (e.g. Date32 vs Utf8)
            // fail with `TypeMismatch` -> `Indeterminate` instead of falsely pruning.
            let eq = arena.binary(BinaryOp::Eq, l, r);
            let eq_ok = arena.unary(UnaryOp::IsNotNull, eq);
            let checked = arena.binary(BinaryOp::And, eq_ok, dist);
            Some(arena.case_expr(&[(any_null, dist)], Some(checked)))
        }
        PartExpr::Between {
            expr,
            lo,
            hi,
            negated,
        } => {
            let e = lower_part_expr(arena, expr, table_alias, row)?;
            let l = lower_part_expr(arena, lo, table_alias, row)?;
            let h = lower_part_expr(arena, hi, table_alias, row)?;
            let b = arena.between(e, l, h, true, true);
            Some(if *negated {
                arena.unary(UnaryOp::Not, b)
            } else {
                b
            })
        }
        PartExpr::InList {
            expr,
            list,
            negated,
        } => {
            let e = lower_part_expr(arena, expr, table_alias, row)?;
            let items: Vec<ExprId> = list
                .iter()
                .map(|x| lower_part_expr(arena, x, table_alias, row))
                .collect::<Option<_>>()?;
            let in_id = arena.in_list(e, &items);
            Some(if *negated {
                arena.unary(UnaryOp::Not, in_id)
            } else {
                in_id
            })
        }
        PartExpr::Cast { expr, ty } => {
            let e = lower_part_expr(arena, expr, table_alias, row)?;
            Some(arena.cast(e, ty.clone()))
        }
        PartExpr::Pattern {
            kind,
            expr,
            pattern,
            escape,
            negated,
        } => {
            let bi = match kind {
                PartPatternKind::Like => BuiltinId::Like,
                PartPatternKind::ILike => BuiltinId::ILike,
                PartPatternKind::SimilarTo => BuiltinId::SimilarTo,
            };
            let e = lower_part_expr(arena, expr, table_alias, row)?;
            let p = lower_part_expr(arena, pattern, table_alias, row)?;
            let mut args = vec![e, p];
            if let Some(esc) = escape {
                args.push(lower_part_expr(arena, esc, table_alias, row)?);
            }
            let call = arena.call(bi, &args);
            Some(if *negated {
                arena.unary(UnaryOp::Not, call)
            } else {
                call
            })
        }
    }
}

/// Evaluates `expr` against a single partition `row` using strict SQL 3VL.
#[must_use]
pub fn eval_part_expr(
    expr: &PartExpr,
    table_alias: Option<&str>,
    row: &BTreeMap<String, ScalarValue>,
) -> TriBool {
    match expr {
        PartExpr::Unary {
            op: PartUnaryOp::Not,
            expr,
        } => return eval_part_expr(expr, table_alias, row).not(),
        PartExpr::Binary {
            op: BinaryOp::And,
            left,
            right,
        } => {
            return eval_part_expr(left, table_alias, row).and(eval_part_expr(
                right,
                table_alias,
                row,
            ));
        }
        PartExpr::Binary {
            op: BinaryOp::Or,
            left,
            right,
        } => {
            return eval_part_expr(left, table_alias, row).or(eval_part_expr(
                right,
                table_alias,
                row,
            ));
        }
        _ => {}
    }
    let mut arena = ExprArena::default();
    let Some(eid) = lower_part_expr(&mut arena, expr, table_alias, row) else {
        return TriBool::Indeterminate;
    };
    let batch = VectorBatch::dense(Vec::new(), 1, 0);
    match eval_expr_arena(&batch, &arena, eid, EvalDialect::Sql3vl) {
        Ok(col) => match col.slice_row_typed_scalar(0) {
            ScalarValue::Bool(true) => TriBool::True,
            ScalarValue::Bool(false) => TriBool::False,
            ScalarValue::Null => TriBool::Null,
            _ => TriBool::Indeterminate,
        },
        Err(_) => TriBool::Indeterminate,
    }
}

/// Returns `true` if a partitioned file must be kept (cannot be pruned) for `conjuncts`.
///
/// Only conjuncts whose entire expression tree (including every branch of any `OR`) references
/// exclusively Hive partition columns are evaluated. Under strict SQL 3VL, both `FALSE` and
/// `NULL` at the top level of `WHERE` prune the file; `TRUE` and `INDETERMINATE` keep it.
#[must_use]
pub fn should_keep_partition(
    conjuncts: &[PartExpr],
    table_alias: Option<&str>,
    hive_cols_lower: &BTreeSet<String>,
    row: &BTreeMap<String, ScalarValue>,
) -> bool {
    if hive_cols_lower.is_empty() {
        return true;
    }
    for c in conjuncts {
        if !expr_is_partition_only(c, table_alias, hive_cols_lower) {
            continue;
        }
        if matches!(
            eval_part_expr(c, table_alias, row),
            TriBool::False | TriBool::Null
        ) {
            return false;
        }
    }
    true
}

// ---------------------------------------------------------------------------
// Filesystem-safe Hive partition key/value encoding
// ---------------------------------------------------------------------------

fn encode_plain_encoded(plain: &str) -> String {
    let mut enc = percent_encode_component(plain);
    if enc.ends_with('.') {
        enc.pop();
        enc.push_str("%2E");
    }
    enc
}

fn encode_variant_value(framed: &[u8]) -> Result<String, String> {
    let Some((meta, val)) = crate::model::columnar::decode_variant_framed(framed) else {
        return Err(String::from("corrupt variant payload in partition key"));
    };
    let Some(vr) = VariantRef::decode(meta, val) else {
        return Err(String::from("corrupt variant value in partition key"));
    };
    match vr {
        VariantRef::Str(bytes) if core::str::from_utf8(bytes).is_err() => Err(String::from(
            "invalid UTF-8 string inside variant partition key",
        )),
        VariantRef::Binary(_) => Err(String::from(
            "binary value inside variant cannot be used as a Hive partition key",
        )),
        VariantRef::Array(_) => Err(String::from(
            "nested array value inside variant cannot be used as a Hive partition key",
        )),
        VariantRef::Object(_) => Err(String::from(
            "nested object value inside variant cannot be used as a Hive partition key",
        )),
        _ => encode_hive_value(&vr.to_scalar(val, true)),
    }
}

/// Encodes a [`ScalarValue`] as a filesystem-safe Hive partition value string.
///
/// - `Null` / `Absent` / empty `Utf8` encode to `__HIVE_DEFAULT_PARTITION__`.
/// - `-0.0` and `+0.0` canonicalize to `"0.0"`.
/// - All `NaN` bit patterns canonicalize to `"NaN"`.
/// - `Variant` payloads are decoded to their underlying scalar (rejecting arrays/objects/binary).
/// - Unsafe bytes outside `[A-Za-z0-9._-]` and trailing `.` are percent-encoded.
fn encode_hive_value(value: &ScalarValue) -> Result<String, String> {
    let plain = match value {
        ScalarValue::Null | ScalarValue::Absent => return Ok(String::from(HIVE_DEFAULT_PARTITION)),
        ScalarValue::Utf8(s) if s.is_empty() => return Ok(String::from(HIVE_DEFAULT_PARTITION)),
        ScalarValue::Bool(_)
        | ScalarValue::Int32(_)
        | ScalarValue::Int64(_)
        | ScalarValue::UInt64(_)
        | ScalarValue::Int128(_)
        | ScalarValue::Date32(_) => return Ok(crate::engine::stdlib::scalar_to_string(value)),
        ScalarValue::Float64(f) => {
            if f.is_nan() {
                return Ok(String::from("NaN"));
            } else if *f == 0.0 {
                return Ok(String::from("0.0"));
            }
            format!("{f}")
        }
        ScalarValue::Decimal128 { .. } => crate::engine::stdlib::scalar_to_string(value),
        ScalarValue::Timestamp64 { ticks, unit, .. } => {
            let ns = crate::model::columnar::timestamp_to_nanos(*ticks, *unit);
            let mut out = String::with_capacity(30);
            crate::model::write::format_timestamp_ns_fixed(ns, &mut out);
            out
        }
        ScalarValue::Utf8(s) => return Ok(encode_plain_encoded(s)),
        ScalarValue::Variant(framed) => return encode_variant_value(framed),
        ScalarValue::Binary(_) => {
            return Err(String::from(
                "binary value cannot be used as a Hive partition key",
            ));
        }
        ScalarValue::List(_) => {
            return Err(String::from(
                "nested list value cannot be used as a Hive partition key",
            ));
        }
        ScalarValue::Struct(_) => {
            return Err(String::from(
                "nested struct value cannot be used as a Hive partition key",
            ));
        }
    };
    Ok(encode_plain_encoded(&plain))
}

fn escape_first(s: &str) -> String {
    format!("%{:02X}{}", s.as_bytes()[0], &s[1..])
}

/// Encodes a `(key, value)` pair as a filesystem-safe Hive directory segment `key=value`,
/// guarding against percent-unsafe bytes, trailing dots, Windows reserved device names, and the
/// 255-byte filesystem component limit.
pub fn encode_hive_segment(key: &str, value: &ScalarValue) -> Result<String, String> {
    let mut enc_key = percent_encode_component(key);
    if enc_key.is_empty() {
        enc_key.push_str("%5F");
    } else if enc_key == "." || enc_key == ".." || is_windows_reserved_name(&enc_key) {
        enc_key = escape_first(&enc_key);
    }
    if enc_key.ends_with('.') {
        enc_key.pop();
        enc_key.push_str("%2E");
    }
    let enc_val = encode_hive_value(value)?;
    let seg = format!("{enc_key}={enc_val}");
    let seg = if is_windows_reserved_name(&seg) {
        escape_first(&seg)
    } else {
        seg
    };
    if seg.len() > MAX_HIVE_SEGMENT_BYTES {
        return Err(format!(
            "encoded Hive partition segment for column '{key}' is {} bytes (exceeds maximum of {MAX_HIVE_SEGMENT_BYTES} bytes)",
            seg.len()
        ));
    }
    Ok(seg)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn keep(sql: &str, cols: &BTreeSet<String>, row: &BTreeMap<String, ScalarValue>) -> bool {
        let t = extract_table_source_targets_ex(sql, &BTreeMap::new())
            .unwrap()
            .targets;
        should_keep_partition(&t[0].where_conjuncts, t[0].alias.as_deref(), cols, row)
    }

    fn mk_variant(f: impl FnOnce(&mut Vec<u8>)) -> ScalarValue {
        let mut vb = Vec::new();
        f(&mut vb);
        ScalarValue::variant(&crate::model::columnar::VARIANT_EMPTY_METADATA, &vb)
    }

    #[test]
    fn glob_matcher_basics_and_character_classes() {
        for (pat, path, want) in [
            ("logs/*.parquet", "logs/a.parquet", true),
            ("logs/*.parquet", "logs/sub/a.parquet", false),
            ("logs/**/*.parquet", "logs/a.parquet", true),
            ("logs/**/*.parquet", "logs/y=2024/m=01/a.parquet", true),
            ("**/*.parquet", "a.parquet", true),
            ("**/*.parquet", "d/e/f.parquet", true),
            ("logs/year=202?/*.parquet", "logs/year=2024/a.parquet", true),
            (
                "logs/year=202?/*.parquet",
                "logs/year=20245/a.parquet",
                false,
            ),
            (
                "logs/year=202[3-5]/*.parquet",
                "logs/year=2024/a.parquet",
                true,
            ),
            (
                "logs/year=202[3-5]/*.parquet",
                "logs/year=2022/a.parquet",
                false,
            ),
            (
                "logs/year=202[!4]/*.parquet",
                "logs/year=2023/a.parquet",
                true,
            ),
            (
                "logs/year=202[!4]/*.parquet",
                "logs/year=2024/a.parquet",
                false,
            ),
            ("./logs/*.parquet", "logs/a.parquet", true),
            ("logs/./*.parquet", "logs/a.parquet", true),
            ("/./logs/./*.parquet", "/logs/a.parquet", true),
            ("/logs/*.parquet", "logs/a.parquet", false),
            ("/logs/*.parquet", "/logs/a.parquet", true),
            // Pathological backtracking stays instant.
            (
                "a*a*a*a*a*a*a*a*a*a*b",
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                false,
            ),
        ] {
            assert_eq!(match_glob(pat, path), want, "pat={pat} path={path}");
        }
        for (pat, base, rem) in [
            ("logs/year=*/part.parquet", "logs", "year=*/part.parquet"),
            ("*.parquet", ".", "*.parquet"),
            ("/**/*.parquet", "/", "**/*.parquet"),
        ] {
            assert_eq!(glob_base_dir(pat), (String::from(base), String::from(rem)));
        }
    }

    #[test]
    fn hive_percent_decode_and_default_null() {
        let segs = parse_hive_segments(
            "logs/region=us%2Feast/tag=a%3Db/pct=100%25/empty=/def=__HIVE_DEFAULT_PARTITION__/part-0.parquet",
        );
        assert_eq!(
            segs,
            vec![
                (String::from("region"), Some(String::from("us/east"))),
                (String::from("tag"), Some(String::from("a=b"))),
                (String::from("pct"), Some(String::from("100%"))),
                (String::from("empty"), None),
                (String::from("def"), None),
            ]
        );
        // Filename containing '=' is ignored.
        assert!(parse_hive_segments("logs/a=1.parquet").is_empty());
        assert!(parse_hive_segments("a=1.parquet").is_empty());
        assert_eq!(percent_decode("bad%ZZ%2"), "bad%ZZ%2");
    }

    #[test]
    fn hive_cross_file_type_widening() {
        let p = |k: &str, v: Option<&str>| (String::from(k), v.map(String::from));
        let files = vec![
            vec![
                p("year", Some("2024")),
                p("dt", Some("2024-01-15")),
                p("active", Some("true")),
                p("mixed", Some("42")),
                p("allnull", None),
            ],
            vec![
                p("year", None),
                p("dt", Some("2024-02-01")),
                p("active", Some("false")),
                p("mixed", Some("abc")),
                p("allnull", None),
            ],
        ];
        let hs = infer_hive_schema(&files);
        assert_eq!(
            hs.columns,
            vec![
                (String::from("year"), LogicalType::Int64),
                (String::from("dt"), LogicalType::Date32),
                (String::from("active"), LogicalType::Bool),
                (String::from("mixed"), LogicalType::Utf8),
                (String::from("allnull"), LogicalType::Utf8),
            ]
        );
        assert_eq!(hs.per_file_values[0][0], ScalarValue::Int64(2024));
        assert_eq!(hs.per_file_values[1][0], ScalarValue::Null);
        assert_eq!(
            hs.per_file_values[0][3],
            ScalarValue::Utf8(String::from("42"))
        );
        assert_eq!(
            hs.per_file_values[1][3],
            ScalarValue::Utf8(String::from("abc"))
        );
    }

    #[test]
    fn strict_3vl_pruning_rules() {
        let cols: BTreeSet<String> = ["year", "region"].into_iter().map(String::from).collect();
        let row = BTreeMap::from([
            (String::from("year"), ScalarValue::Int64(2024)),
            (
                String::from("region"),
                ScalarValue::Utf8(String::from("us")),
            ),
        ]);
        let null_row = BTreeMap::from([
            (String::from("year"), ScalarValue::Null),
            (
                String::from("region"),
                ScalarValue::Utf8(String::from("eu")),
            ),
        ]);

        let t1 = extract_table_source_targets_ex(
            "SELECT * FROM 'logs/*.parquet' WHERE year = 2024 AND (region = 'eu' OR region = 'ap')",
            &BTreeMap::new(),
        )
        .unwrap()
        .targets;
        assert!(t1.len() == 1 && t1[0].single_table_prunable);
        assert!(!should_keep_partition(
            &t1[0].where_conjuncts,
            None,
            &cols,
            &row
        ));

        for (sql, r, want) in [
            (
                "SELECT * FROM 'logs/*.parquet' WHERE region = 'eu' OR amount > 100",
                &row,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE year = 2025 AND (region = 'us' OR amount > 100)",
                &row,
                false,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE year IS NULL",
                &row,
                false,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE year IS NULL",
                &null_row,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE year IS NOT DISTINCT FROM NULL",
                &row,
                false,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE year IS NOT DISTINCT FROM NULL",
                &null_row,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' AS l WHERE l.year = 2023",
                &row,
                false,
            ),
        ] {
            assert_eq!(keep(sql, &cols, r), want, "sql={sql}");
        }

        // Self-join disables single-table pruning.
        let t6 = extract_table_source_targets_ex(
            "SELECT * FROM 'logs/*.parquet' a JOIN 'logs/*.parquet' b ON a.year = b.year",
            &BTreeMap::new(),
        )
        .unwrap()
        .targets;
        assert!(t6.len() == 1 && !t6[0].single_table_prunable && t6[0].where_conjuncts.is_empty());
    }

    #[test]
    fn nan_comparison_and_float_varchar_cast_never_falsely_prune() {
        let cols: BTreeSet<String> = ["year", "part"].into_iter().map(String::from).collect();
        let row_num = BTreeMap::from([
            (String::from("year"), ScalarValue::Int64(2024)),
            (String::from("part"), ScalarValue::Int64(0)),
        ]);
        let row_nan_str = BTreeMap::from([
            (String::from("year"), ScalarValue::Int64(2024)),
            (String::from("part"), ScalarValue::Utf8(String::from("NaN"))),
        ]);

        for (sql, r, want) in [
            (
                "SELECT * FROM 'logs/*.parquet' WHERE CAST(part AS DOUBLE) != CAST('NaN' AS DOUBLE)",
                &row_num,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE CAST(part AS DOUBLE) != CAST('NaN' AS DOUBLE)",
                &row_nan_str,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE NOT (year > CAST('NaN' AS DOUBLE))",
                &row_num,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE CAST(part AS DOUBLE) IS NOT DISTINCT FROM CAST('NaN' AS DOUBLE)",
                &row_num,
                false,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE CAST(part AS DOUBLE) IS NOT DISTINCT FROM CAST('NaN' AS DOUBLE)",
                &row_nan_str,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE CAST(0.0 AS VARCHAR) = '0'",
                &row_num,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE CAST(CAST(part AS DOUBLE) AS VARCHAR) = '0'",
                &row_num,
                true,
            ),
        ] {
            assert_eq!(keep(sql, &cols, r), want, "sql={sql}");
        }
    }

    #[test]
    fn date32_vs_utf8_never_implicitly_prunes_while_explicit_date_prunes() {
        let cols: BTreeSet<String> = ["dt"].into_iter().map(String::from).collect();
        let row_jan = BTreeMap::from([(
            String::from("dt"),
            ScalarValue::Date32(parse_iso_date32("2024-01-15").unwrap()),
        )]);
        let row_feb = BTreeMap::from([(
            String::from("dt"),
            ScalarValue::Date32(parse_iso_date32("2024-02-01").unwrap()),
        )]);

        let t_dist = extract_table_source_targets_ex(
            "SELECT * FROM 'logs/*.parquet' WHERE dt IS DISTINCT FROM '2024-01-15'",
            &BTreeMap::new(),
        )
        .unwrap()
        .targets;
        assert_eq!(
            eval_part_expr(&t_dist[0].where_conjuncts[0], None, &row_jan),
            TriBool::Indeterminate
        );

        for (sql, r, want) in [
            (
                "SELECT * FROM 'logs/*.parquet' WHERE dt IS DISTINCT FROM '2024-01-15'",
                &row_jan,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE dt = '2024-01-15'",
                &row_feb,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE dt = DATE '2024-01-15'",
                &row_jan,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE dt = DATE '2024-01-15'",
                &row_feb,
                false,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE dt = CAST('2024-01-15' AS DATE)",
                &row_jan,
                true,
            ),
            (
                "SELECT * FROM 'logs/*.parquet' WHERE dt = CAST('2024-01-15' AS DATE)",
                &row_feb,
                false,
            ),
        ] {
            assert_eq!(keep(sql, &cols, r), want, "sql={sql}");
        }

        // Pattern predicates (`LIKE`, `ILIKE`, `SIMILAR TO`, optional `ESCAPE`, `NOT`).
        let mut pcols = BTreeSet::new();
        pcols.insert(String::from("_file"));
        pcols.insert(String::from("region"));
        let mut row_prod = BTreeMap::new();
        row_prod.insert(
            String::from("_file"),
            ScalarValue::Utf8(String::from("prod/app_1.yaml")),
        );
        row_prod.insert(
            String::from("region"),
            ScalarValue::Utf8(String::from("US-East")),
        );
        for (sql, want) in [
            ("SELECT * FROM 'x' WHERE _file LIKE 'prod/%'", true),
            ("SELECT * FROM 'x' WHERE _file LIKE 'dev/%'", false),
            ("SELECT * FROM 'x' WHERE _file NOT LIKE 'prod/%'", false),
            (
                "SELECT * FROM 'x' WHERE _file LIKE 'prod/app!_1%' ESCAPE '!'",
                true,
            ),
            (
                "SELECT * FROM 'x' WHERE _file LIKE 'prod/app!_2%' ESCAPE '!'",
                false,
            ),
            // Invalid non-string ESCAPE degrades conservatively to Indeterminate (keep).
            (
                "SELECT * FROM 'x' WHERE _file LIKE 'dev/%' ESCAPE 123",
                true,
            ),
            ("SELECT * FROM 'x' WHERE region ILIKE 'us-%'", true),
            ("SELECT * FROM 'x' WHERE region ILIKE 'eu-%'", false),
            (
                "SELECT * FROM 'x' WHERE region SIMILAR TO '(US|EU)-%'",
                true,
            ),
            (
                "SELECT * FROM 'x' WHERE region SIMILAR TO '(AP|SA)-%'",
                false,
            ),
        ] {
            assert_eq!(keep(sql, &pcols, &row_prod), want, "sql={sql}");
        }
    }

    #[test]
    fn encode_hive_key_and_value_safety() {
        use crate::model::columnar::variant_enc as ve;
        for (val, want) in [
            (ScalarValue::Null, HIVE_DEFAULT_PARTITION),
            (ScalarValue::Utf8(String::new()), HIVE_DEFAULT_PARTITION),
            (ScalarValue::Float64(-0.0), "0.0"),
            (ScalarValue::Float64(0.0), "0.0"),
            (
                ScalarValue::Float64(f64::from_bits(0x7FF8_0000_0000_0001)),
                "NaN",
            ),
            (
                ScalarValue::Float64(f64::from_bits(0x7FF8_0000_0000_0042)),
                "NaN",
            ),
            (
                ScalarValue::Utf8(String::from("us/east=1%")),
                "us%2Feast%3D1%25",
            ),
            (ScalarValue::Date32(0), "1970-01-01"),
            (
                ScalarValue::Decimal128 {
                    value: 0,
                    precision: 10,
                    scale: -2,
                },
                "0",
            ),
            (
                ScalarValue::Timestamp64 {
                    ticks: -62_167_219_200 - 86_400,
                    tz_id: 0,
                    unit: crate::model::columnar::TimeUnit::Second,
                },
                "-0001-12-31T00%3A00%3A00",
            ),
            (mk_variant(|b| ve::encode_str(b, b"us/east")), "us%2Feast"),
        ] {
            assert_eq!(encode_hive_value(&val).unwrap(), want);
        }

        let con_seg = encode_hive_segment("CON", &ScalarValue::Int64(1)).unwrap();
        assert!(con_seg.starts_with("%43ON=1"), "got {con_seg}");
        assert_eq!(percent_decode(con_seg.split('=').next().unwrap()), "CON");
        assert_eq!(
            encode_hive_segment("k", &ScalarValue::Utf8(String::from("a."))).unwrap(),
            "k=a%2E"
        );

        for bad in [
            mk_variant(|b| ve::encode_array(b, &[&[0x00u8]])),
            mk_variant(|b| ve::encode_binary(b, &[1, 2])),
            ScalarValue::Binary(vec![1, 2]),
            ScalarValue::List(vec![ScalarValue::Int64(1)]),
            ScalarValue::Struct(Vec::new()),
        ] {
            assert!(encode_hive_value(&bad).is_err());
        }

        let err = encode_hive_segment("k", &ScalarValue::Utf8("x".repeat(254))).unwrap_err();
        assert!(err.contains("255"), "got: {err}");
    }

    #[test]
    fn expand_braces_handles_alternation_nesting_classes_and_limits() {
        assert_eq!(
            expand_braces("configs/**/*.{yaml,yml,toml,json}", MAX_BRACE_EXPANSIONS).unwrap(),
            vec![
                "configs/**/*.yaml",
                "configs/**/*.yml",
                "configs/**/*.toml",
                "configs/**/*.json",
            ]
        );
        // Empty alternatives.
        assert_eq!(
            expand_braces("foo{,.bak}.yaml", MAX_BRACE_EXPANSIONS).unwrap(),
            vec!["foo.yaml", "foo.bak.yaml"]
        );
        // Literal single-element brace group (no top-level comma) stays untouched.
        assert_eq!(
            expand_braces("template/{id}.yaml", MAX_BRACE_EXPANSIONS).unwrap(),
            vec!["template/{id}.yaml"]
        );
        assert!(!has_glob_meta("template/{id}.yaml"));
        assert!(has_glob_meta("configs/app.{yaml,yml}"));
        assert!(has_glob_meta("foo{,.bak}.yaml"));
        assert_eq!(
            glob_base_dir("configs/app.{yaml,yml}"),
            (String::from("configs"), String::from("app.{yaml,yml}"))
        );

        // Braces inside `[...]` character classes are literal.
        assert_eq!(
            expand_braces("a[x{1,2}y]b", MAX_BRACE_EXPANSIONS).unwrap(),
            vec!["a[x{1,2}y]b"]
        );
        assert_eq!(
            expand_braces("a[{,}]/{x,y}", MAX_BRACE_EXPANSIONS).unwrap(),
            vec!["a[{,}]/x", "a[{,}]/y"]
        );

        // Nested braces up to depth 4 succeed.
        assert_eq!(
            expand_braces("{a,{b,{c,{d,e}}}}", MAX_BRACE_EXPANSIONS).unwrap(),
            vec!["a", "b", "c", "d", "e"]
        );
        // Depth 5 exceeds MAX_BRACE_DEPTH.
        assert_eq!(
            expand_braces("{a,{b,{c,{d,{e,f}}}}}", MAX_BRACE_EXPANSIONS).unwrap_err(),
            BraceExpandError::NestingTooDeep {
                max_depth: MAX_BRACE_DEPTH
            }
        );
        // Even unmatched `{` nesting exceeding depth 4 is rejected.
        assert_eq!(
            expand_braces("{{{{{a", MAX_BRACE_EXPANSIONS).unwrap_err(),
            BraceExpandError::NestingTooDeep {
                max_depth: MAX_BRACE_DEPTH
            }
        );
        // Literal outer braces wrapping expandable inner braces.
        assert_eq!(
            expand_braces("{a{b,c}}", MAX_BRACE_EXPANSIONS).unwrap(),
            vec!["{ab}", "{ac}"]
        );

        // Cartesian product within cap (2^6 = 64) succeeds; 2^7 = 128 fails.
        let ok64 = expand_braces("{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}", MAX_BRACE_EXPANSIONS).unwrap();
        assert_eq!(ok64.len(), 64);
        assert_eq!(
            expand_braces("{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}", MAX_BRACE_EXPANSIONS).unwrap_err(),
            BraceExpandError::TooManyExpansions {
                max: MAX_BRACE_EXPANSIONS
            }
        );
        // Tight caller-supplied cap.
        assert_eq!(
            expand_braces("x.{a,b,c}", 2).unwrap_err(),
            BraceExpandError::TooManyExpansions { max: 2 }
        );
    }

    #[test]
    fn should_keep_partition_omitted_format_stays_indeterminate() {
        let mut cols = BTreeSet::new();
        cols.insert(String::from("_file"));
        cols.insert(String::from("_format"));
        cols.insert(String::from("env"));

        // Extensionless / `.log` file: `_file` and `env` are known, `_format` is omitted.
        let mut row = BTreeMap::new();
        row.insert(
            String::from("_file"),
            ScalarValue::Utf8(String::from("env=prod/app.log")),
        );
        row.insert(String::from("env"), ScalarValue::Utf8(String::from("prod")));

        let targets = extract_table_source_targets_ex(
            "SELECT * FROM read_docs('**/*.log') WHERE _format = 'logfmt'",
            &BTreeMap::new(),
        )
        .unwrap()
        .targets;
        assert_eq!(targets.len(), 1);
        assert!(should_keep_partition(
            &targets[0].where_conjuncts,
            targets[0].alias.as_deref(),
            &cols,
            &row,
        ));

        // Still prunes on `_file` or Hive column even when `_format` is omitted.
        for (sql, want) in [
            (
                "SELECT * FROM read_docs('**/*.log') WHERE _format = 'logfmt' AND env = 'dev'",
                false,
            ),
            (
                "SELECT * FROM read_docs('**/*.log') WHERE _format = 'logfmt' AND _file LIKE 'env=dev/%'",
                false,
            ),
            (
                "SELECT * FROM read_docs('**/*.log') WHERE _format = 'logfmt' OR _file LIKE 'env=dev/%'",
                true,
            ),
            (
                "SELECT * FROM read_docs('**/*.log') WHERE NOT (_format = 'logfmt')",
                true,
            ),
            (
                "SELECT * FROM read_docs('**/*.log') WHERE _format IS NULL",
                true,
            ),
            (
                "SELECT * FROM read_docs('**/*.log') WHERE env = 'prod' AND _file LIKE 'env=prod/%'",
                true,
            ),
        ] {
            let ts = extract_table_source_targets_ex(sql, &BTreeMap::new())
                .unwrap()
                .targets;
            assert_eq!(
                should_keep_partition(&ts[0].where_conjuncts, ts[0].alias.as_deref(), &cols, &row),
                want,
                "sql={sql}"
            );
        }
    }

    #[test]
    fn glob_base_dir_cross_dir_braces_and_unclosed_bracket_linear_time() {
        assert_eq!(
            glob_base_dir("configs/{a/b,c/d}.yaml"),
            (String::from("configs"), String::from("{a/b,c/d}.yaml"))
        );
        assert_eq!(
            glob_base_dir("a/{b/c,d}/*.yaml"),
            (String::from("a"), String::from("{b/c,d}/*.yaml"))
        );
        assert_eq!(
            glob_base_dir("/{a/b,c/d}.yaml"),
            (String::from("/"), String::from("{a/b,c/d}.yaml"))
        );
        assert_eq!(
            glob_base_dir("{a/b,c/d}.yaml"),
            (String::from("."), String::from("{a/b,c/d}.yaml"))
        );
        assert_eq!(
            glob_base_dir("template/{id}/data/*.yaml"),
            (String::from("template/{id}/data"), String::from("*.yaml"))
        );

        // Unclosed `[` runs in linear O(N) time across brace expansion, meta detection, and matching.
        let many_lbrackets = "[".repeat(50_000);
        assert!(has_glob_meta(&many_lbrackets));
        assert_eq!(
            expand_braces(&many_lbrackets, MAX_BRACE_EXPANSIONS).unwrap(),
            vec![many_lbrackets.clone()]
        );
        assert!(match_glob(&many_lbrackets, &many_lbrackets));
        assert!(!match_glob(&many_lbrackets, "x"));

        // Backtracking `*` past a closed char class followed by an unclosed `[` remains exact.
        assert!(match_glob("*[a-z][unclosed", "123a[unclosed"));
        assert!(!match_glob("*[a-z][unclosed", "1239[unclosed"));

        // `extract_table_source_targets_ex` exposes `references_primary`.
        let ext = extract_table_source_targets_ex(
            "SELECT * FROM read_csv('a.csv') JOIN _ ON x = y",
            &BTreeMap::new(),
        )
        .unwrap();
        assert_eq!(ext.targets.len(), 1);
        assert!(ext.references_primary);
    }
}
