//! Pure `no_std + alloc` Hive partition discovery, glob matching, cross-file type widening,
//! strict 3VL partition pruning, filesystem-safe partition-key encoding, and pre-bind SQL glob
//! target extraction (zero `std::fs`, zero `std::collections`).

#![forbid(unsafe_code)]

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::engine::eval_expr_arena;
use crate::host::is_windows_reserved_name;
use crate::ir::{BinaryOp, EvalDialect, ExprArena, ExprId, UnaryOp};
use crate::lang::sql::SqlError;
use crate::lang::sql::glob_extract::extract_raw_glob_targets;
pub use crate::lang::sql::glob_extract::{RawPartExpr as PartExpr, RawPartUnaryOp as PartUnaryOp};
use crate::model::columnar::{LogicalType, ScalarValue, VariantRef, VectorBatch};
use crate::model::datetime::parse_iso_date32;

/// Sentinel directory value representing SQL `NULL` in Hive partitioning.
pub const HIVE_DEFAULT_PARTITION: &str = "__HIVE_DEFAULT_PARTITION__";
/// Maximum filesystem byte length permitted for a single encoded Hive partition directory segment.
pub const MAX_HIVE_SEGMENT_BYTES: usize = 255;

/// String-literal SQL `FROM '<pattern>'` target extracted before binding.
#[derive(Debug, Clone)]
pub struct GlobTarget {
    /// Raw pattern or local file path literal from `FROM '<pattern>'`.
    pub pattern: String,
    /// Optional table alias (only populated when `single_table_prunable` is `true`).
    pub alias: Option<String>,
    /// Top-level `WHERE` conjuncts split on `AND` only (empty when not single-table prunable).
    pub where_conjuncts: Vec<PartExpr>,
    /// `true` iff this pattern appeared once as a standalone `SELECT ... FROM '<pattern>'`.
    pub single_table_prunable: bool,
}

/// Parses `sql` and returns all string-literal `FROM '<pattern>'` targets paired with any
/// top-level single-table `WHERE` conjuncts eligible for Hive partition pruning.
pub fn extract_glob_targets(sql: &str) -> Result<Vec<GlobTarget>, SqlError> {
    let raw = extract_raw_glob_targets(sql)?;
    Ok(raw
        .into_iter()
        .map(|t| GlobTarget {
            pattern: t.pattern,
            alias: t.alias,
            where_conjuncts: t.where_conjuncts,
            single_table_prunable: t.single_table_prunable,
        })
        .collect())
}

// ---------------------------------------------------------------------------
// Pure glob matcher (`*`, `**`, `?`, `[...]`)
// ---------------------------------------------------------------------------

/// Returns `true` if `s` contains unescaped glob metacharacters (`*`, `?`, `[`).
#[inline]
#[must_use]
pub fn has_glob_meta(s: &str) -> bool {
    s.bytes().any(|b| matches!(b, b'*' | b'?' | b'['))
}

fn normalize_slashes(s: &str) -> String {
    if !s.contains('\\') {
        return String::from(s);
    }
    s.replace('\\', "/")
}

fn split_norm_segments(s: &str) -> (bool, Vec<&str>) {
    let abs = s.starts_with('/');
    let segs = s
        .split('/')
        .filter(|seg| !seg.is_empty() && *seg != ".")
        .collect();
    (abs, segs)
}

/// Splits `pattern` into `(literal_base_dir, relative_glob_pattern)` with `/` separators.
///
/// When `pattern` has no glob metacharacters, returns `(normalized_pattern, "")`.
#[must_use]
pub fn glob_base_dir(pattern: &str) -> (String, String) {
    let norm = normalize_slashes(pattern);
    if !has_glob_meta(&norm) {
        return (norm, String::new());
    }
    let abs = norm.starts_with('/');
    let mut lit_parts: Vec<&str> = Vec::new();
    let mut glob_parts: Vec<&str> = Vec::new();
    let mut in_glob = false;
    for part in norm.split('/') {
        if part.is_empty() {
            continue;
        }
        if !in_glob && has_glob_meta(part) {
            in_glob = true;
        }
        if in_glob {
            glob_parts.push(part);
        } else {
            lit_parts.push(part);
        }
    }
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
        && lit_parts[0].as_bytes()[0].is_ascii_alphabetic()
        && lit_parts[0].as_bytes()[1] == b':'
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
#[must_use]
pub fn match_glob(pattern: &str, path: &str) -> bool {
    let pnorm = normalize_slashes(pattern);
    let snorm = normalize_slashes(path);
    let (p_abs, p_segs) = split_norm_segments(&pnorm);
    let (s_abs, s_segs) = split_norm_segments(&snorm);
    if p_abs != s_abs {
        return false;
    }
    // Segment-level two-pointer matcher for `**` (linear/quadratic, never exponential).
    let (mut pi, mut si) = (0usize, 0usize);
    let (mut star_pi, mut star_si) = (None::<usize>, 0usize);
    while si < s_segs.len() {
        if pi < p_segs.len() && p_segs[pi] == "**" {
            star_pi = Some(pi);
            star_si = si;
            pi += 1;
        } else if pi < p_segs.len() && match_glob_segment(p_segs[pi], s_segs[si]) {
            pi += 1;
            si += 1;
        } else if let Some(sp) = star_pi {
            star_si += 1;
            si = star_si;
            pi = sp + 1;
        } else {
            return false;
        }
    }
    while pi < p_segs.len() && p_segs[pi] == "**" {
        pi += 1;
    }
    pi == p_segs.len()
}

fn match_char_class(pat: &[char], start: usize, ch: char) -> Option<(bool, usize)> {
    let n = pat.len();
    let mut i = start + 1; // skip '['
    if i >= n {
        return None;
    }
    let negated = matches!(pat[i], '!' | '^');
    if negated {
        i += 1;
    }
    let mut matched = false;
    let first_pos = i;
    while i < n {
        if pat[i] == ']' && i > first_pos {
            return Some((if negated { !matched } else { matched }, i + 1));
        }
        let lo = pat[i];
        if i + 2 < n && pat[i + 1] == '-' && pat[i + 2] != ']' {
            let hi = pat[i + 2];
            if lo <= ch && ch <= hi {
                matched = true;
            }
            i += 3;
        } else {
            if lo == ch {
                matched = true;
            }
            i += 1;
        }
    }
    None // unclosed '[': treat literally
}

fn match_glob_segment(pat_s: &str, text_s: &str) -> bool {
    if pat_s == "*" {
        return true;
    }
    let pat: Vec<char> = pat_s.chars().collect();
    let text: Vec<char> = text_s.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star_pi, mut star_ti) = (None::<usize>, 0usize);
    while ti < text.len() {
        if pi < pat.len() && pat[pi] == '*' {
            star_pi = Some(pi);
            star_ti = ti;
            pi += 1;
        } else if pi < pat.len() && pat[pi] == '?' {
            pi += 1;
            ti += 1;
        } else if pi < pat.len()
            && pat[pi] == '['
            && let Some((hit, next_pi)) = match_char_class(&pat, pi, text[ti])
        {
            if hit {
                pi = next_pi;
                ti += 1;
            } else if let Some(sp) = star_pi {
                star_ti += 1;
                ti = star_ti;
                pi = sp + 1;
            } else {
                return false;
            }
        } else if pi < pat.len() && pat[pi] == text[ti] {
            pi += 1;
            ti += 1;
        } else if let Some(sp) = star_pi {
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }
    while pi < pat.len() && pat[pi] == '*' {
        pi += 1;
    }
    pi == pat.len()
}

// ---------------------------------------------------------------------------
// Percent decoding / encoding & Hive `key=value` segment parsing
// ---------------------------------------------------------------------------

pub use crate::model::format_validate::percent_decode;

#[inline]
fn push_pct_byte(out: &mut String, byte: u8) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    out.push('%');
    out.push(HEX[(byte >> 4) as usize] as char);
    out.push(HEX[(byte & 0x0F) as usize] as char);
}

/// Percent-encodes any byte outside `[A-Za-z0-9._-]` using uppercase `%XX` escapes.
#[must_use]
pub fn percent_encode_component(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for &b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.') {
            out.push(b as char);
        } else {
            push_pct_byte(&mut out, b);
        }
    }
    out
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
pub fn expr_is_partition_only(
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
pub fn encode_hive_value(value: &ScalarValue) -> Result<String, String> {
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

/// Encodes a `(key, value)` pair as a filesystem-safe Hive directory segment `key=value`,
/// guarding against percent-unsafe bytes, trailing dots, Windows reserved device names, and the
/// 255-byte filesystem component limit.
pub fn encode_hive_segment(key: &str, value: &ScalarValue) -> Result<String, String> {
    let mut enc_key = percent_encode_component(key);
    if enc_key.is_empty() {
        enc_key.push_str("%5F");
    } else if enc_key == "." || enc_key == ".." || is_windows_reserved_name(&enc_key) {
        let first = enc_key.as_bytes()[0];
        let mut guarded = String::with_capacity(enc_key.len() + 2);
        push_pct_byte(&mut guarded, first);
        guarded.push_str(&enc_key[1..]);
        enc_key = guarded;
    }
    if enc_key.ends_with('.') {
        enc_key.pop();
        enc_key.push_str("%2E");
    }
    let enc_val = encode_hive_value(value)?;
    let seg = format!("{enc_key}={enc_val}");
    let seg = if is_windows_reserved_name(&seg) {
        let first = seg.as_bytes()[0];
        let mut guarded = String::with_capacity(seg.len() + 2);
        push_pct_byte(&mut guarded, first);
        guarded.push_str(&seg[1..]);
        guarded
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

    #[test]
    fn glob_matcher_basics_and_character_classes() {
        assert!(match_glob("logs/*.parquet", "logs/a.parquet"));
        assert!(!match_glob("logs/*.parquet", "logs/sub/a.parquet"));
        assert!(match_glob("logs/**/*.parquet", "logs/a.parquet"));
        assert!(match_glob(
            "logs/**/*.parquet",
            "logs/y=2024/m=01/a.parquet"
        ));
        assert!(match_glob("**/*.parquet", "a.parquet"));
        assert!(match_glob("**/*.parquet", "d/e/f.parquet"));
        assert!(match_glob(
            "logs/year=202?/*.parquet",
            "logs/year=2024/a.parquet"
        ));
        assert!(!match_glob(
            "logs/year=202?/*.parquet",
            "logs/year=20245/a.parquet"
        ));
        assert!(match_glob(
            "logs/year=202[3-5]/*.parquet",
            "logs/year=2024/a.parquet"
        ));
        assert!(!match_glob(
            "logs/year=202[3-5]/*.parquet",
            "logs/year=2022/a.parquet"
        ));
        assert!(match_glob(
            "logs/year=202[!4]/*.parquet",
            "logs/year=2023/a.parquet"
        ));
        assert!(!match_glob(
            "logs/year=202[!4]/*.parquet",
            "logs/year=2024/a.parquet"
        ));
        assert!(match_glob("./logs/*.parquet", "logs/a.parquet"));
        assert!(match_glob("logs/./*.parquet", "logs/a.parquet"));
        assert!(match_glob("/./logs/./*.parquet", "/logs/a.parquet"));
        assert!(!match_glob("/logs/*.parquet", "logs/a.parquet"));
        assert!(match_glob("/logs/*.parquet", "/logs/a.parquet"));
        assert_eq!(
            glob_base_dir("logs/year=*/part.parquet"),
            (String::from("logs"), String::from("year=*/part.parquet"))
        );
        assert_eq!(
            glob_base_dir("*.parquet"),
            (String::from("."), String::from("*.parquet"))
        );
        assert_eq!(
            glob_base_dir("/**/*.parquet"),
            (String::from("/"), String::from("**/*.parquet"))
        );
        // Pathological backtracking stays instant.
        assert!(!match_glob(
            "a*a*a*a*a*a*a*a*a*a*b",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        ));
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
        let files = vec![
            vec![
                (String::from("year"), Some(String::from("2024"))),
                (String::from("dt"), Some(String::from("2024-01-15"))),
                (String::from("active"), Some(String::from("true"))),
                (String::from("mixed"), Some(String::from("42"))),
                (String::from("allnull"), None),
            ],
            vec![
                (String::from("year"), None),
                (String::from("dt"), Some(String::from("2024-02-01"))),
                (String::from("active"), Some(String::from("false"))),
                (String::from("mixed"), Some(String::from("abc"))),
                (String::from("allnull"), None),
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

        // Pure partition AND + OR
        let t1 = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE year = 2024 AND (region = 'eu' OR region = 'ap')",
        )
        .unwrap();
        assert_eq!(t1.len(), 1);
        assert!(t1[0].single_table_prunable);
        assert!(!should_keep_partition(
            &t1[0].where_conjuncts,
            None,
            &cols,
            &row
        ));

        // OR containing a non-partition branch MUST NOT prune.
        let t2 = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE region = 'eu' OR amount > 100",
        )
        .unwrap();
        assert!(should_keep_partition(
            &t2[0].where_conjuncts,
            None,
            &cols,
            &row
        ));

        // AND splits: pure-partition conjunct still prunes alongside mixed OR.
        let t3 = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE year = 2025 AND (region = 'us' OR amount > 100)",
        )
        .unwrap();
        assert!(!should_keep_partition(
            &t3[0].where_conjuncts,
            None,
            &cols,
            &row
        ));

        // IS NULL and IS NOT DISTINCT FROM keep NULL partition, prune non-null.
        let t4 = extract_glob_targets("SELECT * FROM 'logs/*.parquet' WHERE year IS NULL").unwrap();
        assert!(!should_keep_partition(
            &t4[0].where_conjuncts,
            None,
            &cols,
            &row
        ));
        assert!(should_keep_partition(
            &t4[0].where_conjuncts,
            None,
            &cols,
            &null_row
        ));

        let t5 = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE year IS NOT DISTINCT FROM NULL",
        )
        .unwrap();
        assert!(!should_keep_partition(
            &t5[0].where_conjuncts,
            None,
            &cols,
            &row
        ));
        assert!(should_keep_partition(
            &t5[0].where_conjuncts,
            None,
            &cols,
            &null_row
        ));

        // Self-join disables single-table pruning.
        let t6 = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' a JOIN 'logs/*.parquet' b ON a.year = b.year",
        )
        .unwrap();
        assert_eq!(t6.len(), 1);
        assert!(!t6[0].single_table_prunable);
        assert!(t6[0].where_conjuncts.is_empty());

        // Qualified alias matching.
        let t7 = extract_glob_targets("SELECT * FROM 'logs/*.parquet' AS l WHERE l.year = 2023")
            .unwrap();
        assert!(!should_keep_partition(
            &t7[0].where_conjuncts,
            t7[0].alias.as_deref(),
            &cols,
            &row
        ));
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

        // IEEE-754 / Sql3vl: NaN != NaN is TRUE, finite != NaN is TRUE.
        let t_ne = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE CAST(part AS DOUBLE) != CAST('NaN' AS DOUBLE)",
        )
        .unwrap();
        assert!(should_keep_partition(
            &t_ne[0].where_conjuncts,
            None,
            &cols,
            &row_num
        ));
        assert!(should_keep_partition(
            &t_ne[0].where_conjuncts,
            None,
            &cols,
            &row_nan_str
        ));

        // IEEE-754 / Sql3vl: year > NaN is FALSE, so NOT (year > NaN) is TRUE (must NOT prune).
        let t_not_gt = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE NOT (year > CAST('NaN' AS DOUBLE))",
        )
        .unwrap();
        assert!(should_keep_partition(
            &t_not_gt[0].where_conjuncts,
            None,
            &cols,
            &row_num
        ));

        // IS NOT DISTINCT FROM still treats NaN == NaN.
        let t_ndf = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE CAST(part AS DOUBLE) IS NOT DISTINCT FROM CAST('NaN' AS DOUBLE)",
        )
        .unwrap();
        assert!(!should_keep_partition(
            &t_ndf[0].where_conjuncts,
            None,
            &cols,
            &row_num
        ));
        assert!(should_keep_partition(
            &t_ndf[0].where_conjuncts,
            None,
            &cols,
            &row_nan_str
        ));

        // Float -> VARCHAR cast must stay Indeterminate (SQL formats 0.0 as '0', not '0.0').
        let t_cast0 =
            extract_glob_targets("SELECT * FROM 'logs/*.parquet' WHERE CAST(0.0 AS VARCHAR) = '0'")
                .unwrap();
        assert!(should_keep_partition(
            &t_cast0[0].where_conjuncts,
            None,
            &cols,
            &row_num
        ));
        let t_cast_col = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE CAST(CAST(part AS DOUBLE) AS VARCHAR) = '0'",
        )
        .unwrap();
        assert!(should_keep_partition(
            &t_cast_col[0].where_conjuncts,
            None,
            &cols,
            &row_num
        ));
    }

    #[test]
    fn date32_vs_utf8_never_implicitly_prunes_while_explicit_date_prunes() {
        let cols: BTreeSet<String> = ["dt"].into_iter().map(String::from).collect();
        let jan = parse_iso_date32("2024-01-15").unwrap();
        let feb = parse_iso_date32("2024-02-01").unwrap();
        let row_jan = BTreeMap::from([(String::from("dt"), ScalarValue::Date32(jan))]);
        let row_feb = BTreeMap::from([(String::from("dt"), ScalarValue::Date32(feb))]);

        // Mixed (Date32, Utf8) stays Indeterminate under strict Sql3vl: IS DISTINCT FROM must NOT prune.
        let t_dist = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE dt IS DISTINCT FROM '2024-01-15'",
        )
        .unwrap();
        assert_eq!(
            eval_part_expr(&t_dist[0].where_conjuncts[0], None, &row_jan),
            TriBool::Indeterminate
        );
        assert!(should_keep_partition(
            &t_dist[0].where_conjuncts,
            None,
            &cols,
            &row_jan
        ));

        let t_eq_str =
            extract_glob_targets("SELECT * FROM 'logs/*.parquet' WHERE dt = '2024-01-15'").unwrap();
        assert!(should_keep_partition(
            &t_eq_str[0].where_conjuncts,
            None,
            &cols,
            &row_feb
        ));

        // Typed DATE literal and explicit CAST(... AS DATE) still prune accurately via eval_cast.
        let t_date_lit =
            extract_glob_targets("SELECT * FROM 'logs/*.parquet' WHERE dt = DATE '2024-01-15'")
                .unwrap();
        assert!(should_keep_partition(
            &t_date_lit[0].where_conjuncts,
            None,
            &cols,
            &row_jan
        ));
        assert!(!should_keep_partition(
            &t_date_lit[0].where_conjuncts,
            None,
            &cols,
            &row_feb
        ));

        let t_cast = extract_glob_targets(
            "SELECT * FROM 'logs/*.parquet' WHERE dt = CAST('2024-01-15' AS DATE)",
        )
        .unwrap();
        assert!(should_keep_partition(
            &t_cast[0].where_conjuncts,
            None,
            &cols,
            &row_jan
        ));
        assert!(!should_keep_partition(
            &t_cast[0].where_conjuncts,
            None,
            &cols,
            &row_feb
        ));
    }

    #[test]
    fn encode_hive_key_and_value_safety() {
        assert_eq!(
            encode_hive_value(&ScalarValue::Null).unwrap(),
            HIVE_DEFAULT_PARTITION
        );
        assert_eq!(
            encode_hive_value(&ScalarValue::Utf8(String::new())).unwrap(),
            HIVE_DEFAULT_PARTITION
        );
        assert_eq!(
            encode_hive_value(&ScalarValue::Float64(-0.0)).unwrap(),
            "0.0"
        );
        assert_eq!(
            encode_hive_value(&ScalarValue::Float64(0.0)).unwrap(),
            "0.0"
        );
        let qnan = f64::from_bits(0x7FF8_0000_0000_0001);
        let snan = f64::from_bits(0x7FF8_0000_0000_0042);
        assert_eq!(
            encode_hive_value(&ScalarValue::Float64(qnan)).unwrap(),
            "NaN"
        );
        assert_eq!(
            encode_hive_value(&ScalarValue::Float64(snan)).unwrap(),
            "NaN"
        );
        assert_eq!(
            encode_hive_value(&ScalarValue::Utf8(String::from("us/east=1%"))).unwrap(),
            "us%2Feast%3D1%25"
        );
        assert_eq!(
            encode_hive_value(&ScalarValue::Date32(0)).unwrap(),
            "1970-01-01"
        );
        assert_eq!(
            encode_hive_value(&ScalarValue::Decimal128 {
                value: 0,
                precision: 10,
                scale: -2,
            })
            .unwrap(),
            "0"
        );
        // Negative year -1 pads to 4 digits for both Date32 and Timestamp64.
        let ts_neg1 = ScalarValue::Timestamp64 {
            ticks: -62_167_219_200 - 86_400, // 0000-01-01 minus 1 day = -0001-12-31T00:00:00
            tz_id: 0,
            unit: crate::model::columnar::TimeUnit::Second,
        };
        assert_eq!(
            encode_hive_value(&ts_neg1).unwrap(),
            "-0001-12-31T00%3A00%3A00"
        );
        let con_seg = encode_hive_segment("CON", &ScalarValue::Int64(1)).unwrap();
        assert!(con_seg.starts_with("%43ON=1"), "got {con_seg}");
        assert_eq!(percent_decode(con_seg.split('=').next().unwrap()), "CON");
        let dot_seg = encode_hive_segment("k", &ScalarValue::Utf8(String::from("a."))).unwrap();
        assert_eq!(dot_seg, "k=a%2E");

        // Variant scalar decoding + container/binary/length rejections.
        let mut vb = Vec::new();
        crate::model::columnar::variant_enc::encode_str(&mut vb, b"us/east");
        let var_str = ScalarValue::variant(&crate::model::columnar::VARIANT_EMPTY_METADATA, &vb);
        assert_eq!(encode_hive_value(&var_str).unwrap(), "us%2Feast");

        let mut vb_arr = Vec::new();
        crate::model::columnar::variant_enc::encode_array(&mut vb_arr, &[&[0x00u8]]);
        let var_arr =
            ScalarValue::variant(&crate::model::columnar::VARIANT_EMPTY_METADATA, &vb_arr);
        assert!(encode_hive_value(&var_arr).is_err());

        let mut vb_bin = Vec::new();
        crate::model::columnar::variant_enc::encode_binary(&mut vb_bin, &[1, 2]);
        let var_bin =
            ScalarValue::variant(&crate::model::columnar::VARIANT_EMPTY_METADATA, &vb_bin);
        assert!(encode_hive_value(&var_bin).is_err());

        assert!(encode_hive_value(&ScalarValue::Binary(vec![1, 2])).is_err());
        assert!(encode_hive_value(&ScalarValue::List(vec![ScalarValue::Int64(1)])).is_err());
        assert!(encode_hive_value(&ScalarValue::Struct(Vec::new())).is_err());

        let too_long = ScalarValue::Utf8("x".repeat(254));
        let err = encode_hive_segment("k", &too_long).unwrap_err();
        assert!(err.contains("255"), "got: {err}");
    }
}
