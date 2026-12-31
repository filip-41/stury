//! Thin query-language compilers lowering RFC 9535 JSONPath, W3C XPath 1.0, and static CSS
//! Selectors Level 4 onto the shared dialect-neutral [`crate::ir::nav::NavPlan`].
//!
//! Strictly pure compilation (`no_std + alloc`, zero engine/format/host dependencies).

#![forbid(unsafe_code)]

#[cfg(feature = "query-nav")]
pub mod css;
#[cfg(feature = "query-core")]
pub mod jq;
#[cfg(feature = "query-nav")]
pub mod jsonpath;
#[cfg(any(
    feature = "query-core",
    feature = "query-nav",
    feature = "query-peg",
    feature = "__sql_lex"
))]
pub(crate) mod lex_common;
#[cfg(feature = "query-peg")]
pub mod peg;
#[cfg(feature = "query-core")]
pub mod sq;
#[cfg(any(feature = "query-core", feature = "__sql_lex"))]
pub mod sql;
#[cfg(feature = "query-nav")]
pub mod xpath;

use alloc::string::String;
use core::fmt;

/// Explicit module source loader shared by `jq` and `sq` compilers (zero ambient `std::fs`).
pub trait ModuleLoader: Send + Sync {
    /// Reads the UTF-8 contents of a module or data file at `path`, returning `None` if not found.
    fn load(&self, path: &str) -> Option<String>;
}

/// Strips any leading `./` segments from a relative path.
#[cfg(feature = "query-core")]
#[inline]
pub(crate) fn strip_dot_slash(mut s: &str) -> &str {
    while let Some(rest) = s.strip_prefix("./") {
        s = rest;
    }
    s
}

/// Returns `true` when `path` starts with a Windows drive prefix (`C:` / `c:`).
#[cfg(feature = "query-core")]
#[inline]
fn has_drive_prefix(path: &str) -> bool {
    let b = path.as_bytes();
    b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':'
}

/// Normalizes `/` path segments, collapsing `.`, empty segments, and interior `..`.
#[cfg(feature = "query-core")]
pub(crate) fn normalize_module_path(path: &str) -> String {
    use alloc::vec::Vec;
    let (prefix, rest) = if let Some(r) = path.strip_prefix('/') {
        ("/", r)
    } else if has_drive_prefix(path) {
        (
            &path[..2],
            path[2..].strip_prefix('/').unwrap_or(&path[2..]),
        )
    } else {
        ("", path)
    };
    let mut parts: Vec<&str> = Vec::new();
    for seg in rest.split('/') {
        match seg {
            "" | "." => {}
            ".." if parts.last().is_some_and(|&p| p != "..") => {
                parts.pop();
            }
            ".." if prefix.is_empty() => parts.push(".."),
            ".." => {}
            s => parts.push(s),
        }
    }
    let joined = parts.join("/");
    if prefix == "/" {
        alloc::format!("/{joined}")
    } else if !prefix.is_empty() {
        alloc::format!("{prefix}/{joined}")
    } else {
        joined
    }
}

/// Joins a base directory and relative path using `/`.
#[cfg(feature = "query-core")]
pub(crate) fn join_module_path(base: &str, rel: &str) -> String {
    let rel_clean = strip_dot_slash(rel);
    if base.is_empty() {
        String::from(rel_clean)
    } else if rel_clean.is_empty() {
        String::from(base)
    } else {
        alloc::format!(
            "{}/{}",
            base.trim_end_matches('/'),
            rel_clean.trim_start_matches('/')
        )
    }
}

/// Checks whether normalized `cand` stays contained within normalized `root`.
#[cfg(feature = "query-core")]
pub(crate) fn is_within_module_root(cand: &str, root: &str) -> bool {
    if root.is_empty() {
        !cand.starts_with(['/', '~'])
            && !has_drive_prefix(cand)
            && cand != ".."
            && !cand.starts_with("../")
    } else if root == "/" {
        cand.starts_with('/')
    } else {
        let r = root.trim_end_matches('/');
        cand == r
            || cand
                .strip_prefix(r)
                .is_some_and(|tail| tail.starts_with('/'))
    }
}

/// Normalizes a host search directory or file path (converting Windows `\` separators to `/`).
#[cfg(feature = "query-core")]
pub(crate) fn normalize_host_module_path(path: &str) -> String {
    if path.contains('\\') {
        normalize_module_path(&path.replace('\\', "/"))
    } else {
        normalize_module_path(path)
    }
}

/// Searches `dirs` in order for the first candidate relative path in `rels` that stays within its
/// search directory and loads via `loader`.
#[cfg(feature = "query-core")]
pub(crate) fn load_module_from_dirs(
    dirs: &[&str],
    rels: &[String],
    loader: Option<&dyn ModuleLoader>,
) -> Option<(String, String)> {
    let loader = loader?;
    for &dir in dirs {
        let norm_dir = normalize_host_module_path(dir);
        for rel in rels {
            let cand = normalize_module_path(&join_module_path(&norm_dir, rel));
            if is_within_module_root(&cand, &norm_dir)
                && let Some(c) = loader.load(&cand)
            {
                return Some((cand, c));
            }
        }
    }
    None
}

/// Validates a relative module import path, rejecting empty paths, empty components (`//` or
/// trailing `/`), backslashes, absolute paths, Windows drive prefixes, home-directory (`~`)
/// prefixes (including after any leading `./` segments), NUL bytes, and `..` traversals.
#[cfg(feature = "query-core")]
pub(crate) fn validate_module_rel_path(path: &str) -> Result<(), String> {
    let rel = || alloc::format!("Modules must be named by relative paths ({path})");
    if path.is_empty() {
        return Err(String::from("module path must not be empty"));
    }
    if path.contains('\0') {
        return Err(alloc::format!(
            "Modules must not contain NUL bytes ({path})"
        ));
    }
    if path.contains('\\') {
        return Err(alloc::format!(
            "Modules must be named by relative paths using '/', not '\\' ({path})"
        ));
    }
    let s = strip_dot_slash(path);
    if s.is_empty() || s == "." || s.starts_with(['/', '~']) || has_drive_prefix(s) {
        return Err(rel());
    }
    for part in s.split('/') {
        if part == ".." {
            return Err(alloc::format!(
                "Relative paths to modules may not traverse to parent directories ({path})"
            ));
        }
        if part.is_empty() {
            return Err(rel());
        }
    }
    Ok(())
}

/// Balanced-folds a sequence of items into an O(log N)-depth binary tree while preserving exact
/// left-to-right evaluation order.
#[cfg(feature = "query-nav")]
pub(crate) fn fold_balanced<T>(
    mut items: alloc::vec::Vec<T>,
    combine: impl Fn(alloc::boxed::Box<T>, alloc::boxed::Box<T>) -> T,
    empty: T,
) -> T {
    if items.is_empty() {
        return empty;
    }
    while items.len() > 1 {
        let mut next = alloc::vec::Vec::with_capacity(items.len().div_ceil(2));
        let mut it = items.into_iter();
        while let Some(a) = it.next() {
            if let Some(b) = it.next() {
                next.push(combine(
                    alloc::boxed::Box::new(a),
                    alloc::boxed::Box::new(b),
                ));
            } else {
                next.push(a);
            }
        }
        items = next;
    }
    items.pop().unwrap()
}

/// Default maximum expression/nesting depth enforced by query compilers.
pub const DEFAULT_MAX_QUERY_DEPTH: usize = 128;

/// Category of a query compilation error.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum CompileErrorKind {
    /// Lexical or grammatical syntax error.
    Syntax,
    /// Static semantic / type error (e.g. non-singular JSONPath query in comparison, bad arity).
    Semantic,
    /// Expression exceeded maximum allowed nesting depth.
    Depth,
}

impl CompileErrorKind {
    /// Returns the lowercase diagnostic label (`"syntax"`, `"semantic"`, or `"depth"`).
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Syntax => "syntax",
            Self::Semantic => "semantic",
            Self::Depth => "depth",
        }
    }
}

/// Error returned when compiling a JSONPath, XPath 1.0, or CSS4 query string.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CompileError {
    /// Zero-based byte offset in the source query string where the error occurred.
    pub offset: usize,
    /// Classification of the compilation failure.
    pub kind: CompileErrorKind,
    /// Static human-readable diagnostic message.
    pub message: &'static str,
}

impl CompileError {
    /// Constructs a new [`CompileError`].
    #[inline]
    #[must_use]
    pub const fn new(offset: usize, kind: CompileErrorKind, message: &'static str) -> Self {
        Self {
            offset,
            kind,
            message,
        }
    }
}

impl fmt::Display for CompileError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{} error at byte {}: {}",
            self.kind.as_str(),
            self.offset,
            self.message
        )
    }
}

/// Returns the closest candidate to `needle` within a small edit distance (Damerau–Levenshtein
/// with ASCII case-insensitive comparison), or `None` if no candidate is sufficiently close.
///
/// Pure `no_std`, zero heap allocation.
#[doc(hidden)]
#[must_use]
pub fn did_you_mean<'a>(
    needle: &str,
    candidates: impl IntoIterator<Item = &'a str>,
) -> Option<&'a str> {
    if needle.is_empty() || needle.len() > 64 {
        return None;
    }
    let max_dist = match needle.len() {
        1 => 0,
        2 => 1,
        _ => 2,
    };
    let mut best: Option<(&'a str, usize, usize)> = None;
    for cand in candidates {
        if cand.is_empty() || cand.len() > 64 || cand == needle {
            continue;
        }
        let eff_max = match cand.len().min(needle.len()) {
            1 => 0,
            2 => 1,
            _ => max_dist,
        };
        if cand.len().abs_diff(needle.len()) > eff_max {
            continue;
        }
        let d = osa_distance(needle, cand, true);
        if d <= eff_max {
            let cs = osa_distance(needle, cand, false);
            if best.is_none_or(|(_, bd, bcs)| d < bd || (d == bd && cs < bcs)) {
                best = Some((cand, d, cs));
            }
        }
    }
    best.map(|(c, _, _)| c)
}

fn osa_distance(a: &str, b: &str, ascii_ci: bool) -> usize {
    let (ab, bb) = (a.as_bytes(), b.as_bytes());
    let (m, n) = (ab.len(), bb.len());
    let norm = |c: u8| if ascii_ci { c.to_ascii_lowercase() } else { c };
    let mut prev2 = [0u8; 65];
    let mut prev = [0u8; 65];
    let mut cur = [0u8; 65];
    for (j, slot) in prev.iter_mut().enumerate().take(n + 1) {
        *slot = j as u8;
    }
    for i in 1..=m {
        cur[0] = i as u8;
        let ai = norm(ab[i - 1]);
        for j in 1..=n {
            let bj = norm(bb[j - 1]);
            let cost = u8::from(ai != bj);
            let mut v = (prev[j] + 1).min(cur[j - 1] + 1).min(prev[j - 1] + cost);
            if i > 1 && j > 1 && ai == norm(bb[j - 2]) && norm(ab[i - 2]) == bj {
                v = v.min(prev2[j - 2] + 1);
            }
            cur[j] = v;
        }
        prev2[..=n].copy_from_slice(&prev[..=n]);
        prev[..=n].copy_from_slice(&cur[..=n]);
    }
    usize::from(prev[n])
}

impl core::error::Error for CompileError {}

/// Returns `true` when `tag` names a data serialization format rather than an embedded query
/// language (`~json`, `~yaml`, `~csv`, etc.).
#[doc(hidden)]
#[must_use]
pub fn is_format_tag(tag: &str) -> bool {
    crate::model::format::FormatId::from_name(tag).is_some()
}

#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EmbedTok {
    pub spec: crate::ir::EmbedSpec,
    pub target: Option<(String, usize)>,
}

#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) struct ScannedEmbed {
    pub spec: crate::ir::EmbedSpec,
    pub target_expr: Option<String>,
    pub target_offset: usize,
    #[cfg_attr(not(feature = "query-core"), allow(dead_code))]
    pub explicit_mode: Option<crate::ir::EmbedMode>,
    pub next_pos: usize,
}

#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum EmbedScanErrKind {
    Syntax,
    FormatTag,
    BadMode,
    Depth,
}

#[cfg(feature = "query-core")]
impl EmbedScanErrKind {
    #[inline]
    pub(crate) fn map<T>(self, syntax: T, semantic: T, depth: T) -> T {
        match self {
            Self::FormatTag | Self::BadMode => semantic,
            Self::Depth => depth,
            Self::Syntax => syntax,
        }
    }
}

#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) struct EmbedScanError {
    pub offset: usize,
    pub kind: EmbedScanErrKind,
    #[cfg(feature = "query-core")]
    pub message: String,
}

/// Maps an [`EmbedScanError`] into a static zero-allocation [`CompileError`].
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
#[inline]
pub(crate) fn scan_embed_compile_err(e: EmbedScanError) -> CompileError {
    let (kind, msg) = match e.kind {
        EmbedScanErrKind::FormatTag => (
            CompileErrorKind::Semantic,
            "data format tag cannot be used as an embedded query language; use ~sq, ~jq, ~sql, ~jsonpath, ~xpath, ~css, or ~peg",
        ),
        EmbedScanErrKind::BadMode => (
            CompileErrorKind::Semantic,
            "unknown embed mode; expected :scalar, :table, or :text",
        ),
        EmbedScanErrKind::Depth => (
            CompileErrorKind::Depth,
            "embedded query nesting limit exceeded",
        ),
        EmbedScanErrKind::Syntax => (
            CompileErrorKind::Syntax,
            "invalid or unterminated ~lang{...} embed",
        ),
    };
    CompileError::new(e.offset, kind, msg)
}

/// Returns `true` when `bytes[pos..]` looks like the start of a
/// `~lang[:mode][#*]{` embedded query (so CSS `~` sibling combinators,
/// PEG `~` local cuts, and `~r/.../` regex atoms are never confused with embeds).
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) fn looks_like_embed_start(bytes: &[u8], pos: usize) -> bool {
    if bytes.get(pos) != Some(&b'~') {
        return false;
    }
    let mut i = pos + 1;
    if !bytes
        .get(i)
        .is_some_and(|c| c.is_ascii_alphabetic() || *c == b'_')
    {
        return false;
    }
    i += 1;
    lex_common::scan_while(bytes, &mut i, |c| {
        c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-')
    });
    if bytes.get(i) == Some(&b':') {
        let mstart = i + 1;
        i = mstart;
        lex_common::scan_while(bytes, &mut i, |c| c.is_ascii_alphabetic());
        if i == mstart {
            return false;
        }
    }
    lex_common::scan_while(bytes, &mut i, |c| c == b'#');
    bytes.get(i) == Some(&b'{')
}

/// Scans one or more whitespace-separated trailing `~lang[:mode][#...]{...}[#...]` embeds to EOF.
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) fn scan_trailing_embeds(
    src: &str,
    start: usize,
    max_depth: usize,
) -> Result<alloc::vec::Vec<crate::ir::EmbedSpec>, CompileError> {
    let bytes = src.as_bytes();
    let mut i = start;
    lex_common::scan_while(bytes, &mut i, |c| c.is_ascii_whitespace());
    if i >= bytes.len() {
        return Ok(alloc::vec::Vec::new());
    }
    let mut out = alloc::vec::Vec::new();
    while i < bytes.len() {
        if bytes[i] != b'~' {
            return Err(CompileError::new(
                i,
                CompileErrorKind::Syntax,
                "unexpected trailing token after embed",
            ));
        }
        let sc = scan_embed(src, i, max_depth).map_err(scan_embed_compile_err)?;
        if sc.target_expr.is_some() {
            return Err(CompileError::new(
                sc.target_offset,
                CompileErrorKind::Syntax,
                "target expressions are not supported on trailing embeds",
            ));
        }
        out.push(sc.spec);
        i = sc.next_pos;
        lex_common::scan_while(bytes, &mut i, |c| c.is_ascii_whitespace());
    }
    Ok(out)
}

/// Scans a `~lang[(expr)][:mode][#...]{...}[#...]` embedded query starting at byte offset `start` (`'~'`).
#[cfg(any(feature = "query-core", feature = "query-nav", feature = "query-peg"))]
pub(crate) fn scan_embed(
    src: &str,
    start: usize,
    max_depth: usize,
) -> Result<ScannedEmbed, EmbedScanError> {
    use crate::ir::EmbedMode;
    use lex_common::{Q_BS, Q_SQ, Q_SQL, scan_balanced, scan_while};
    let err = |offset, kind, _msg: String| EmbedScanError {
        offset,
        kind,
        #[cfg(feature = "query-core")]
        message: _msg,
    };
    let (bytes, n, mut i) = (src.as_bytes(), src.len(), start + 1);
    let lstart = i;
    scan_while(bytes, &mut i, |c| {
        c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-')
    });
    if i == lstart {
        return Err(err(
            start,
            EmbedScanErrKind::Syntax,
            String::from("expected ~lang{...} embed expression"),
        ));
    }
    let lang = src[lstart..i].to_ascii_lowercase();
    if is_format_tag(&lang) {
        return Err(err(
            start,
            EmbedScanErrKind::FormatTag,
            alloc::format!(
                "~{lang}{{...}} is a data format, not a query language; supported embedded query languages are ~sq, ~jq, ~sql, ~jsonpath, ~xpath, ~css, ~peg"
            ),
        ));
    }
    let (target_expr, target_offset) = if bytes.get(i) == Some(&b'(') {
        i += 1;
        let pstart = i;
        scan_balanced(bytes, &mut i, (b'(', b')'), max_depth, Q_SQ).map_err(|over| {
            let (off, kind, msg) = if over {
                (
                    i,
                    EmbedScanErrKind::Depth,
                    String::from("embedded target expression nesting limit exceeded"),
                )
            } else {
                (
                    start,
                    EmbedScanErrKind::Syntax,
                    alloc::format!("unterminated target expression in ~{lang}(...){{...}}"),
                )
            };
            err(off, kind, msg)
        })?;
        let raw = &src[pstart..i];
        let lead_ws = raw.len() - raw.trim_start().len();
        i += 1;
        (Some(String::from(raw.trim())), pstart + lead_ws)
    } else {
        (None, start)
    };
    let explicit_mode = if bytes.get(i) == Some(&b':') {
        i += 1;
        let mstart = i;
        scan_while(bytes, &mut i, |c| c.is_ascii_alphabetic());
        let mode_str = &src[mstart..i];
        Some(EmbedMode::parse(mode_str).ok_or_else(|| {
            err(
                mstart,
                EmbedScanErrKind::BadMode,
                alloc::format!(
                    "unknown embed mode ':{mode_str}'; expected :scalar, :table, or :text"
                ),
            )
        })?)
    } else {
        None
    };
    let mode = explicit_mode.unwrap_or_else(|| EmbedMode::default_for(&lang));
    let hstart = i;
    scan_while(bytes, &mut i, |c| c == b'#');
    let hashes = i - hstart;
    if bytes.get(i) != Some(&b'{') {
        return Err(err(
            start,
            EmbedScanErrKind::Syntax,
            alloc::format!("expected ~{lang}{{...}} or ~{lang}#{{...}}# embed body"),
        ));
    }
    i += 1;
    let bstart = i;
    let (raw, next_pos) = if hashes > 0 {
        while i < n
            && !(bytes[i] == b'}'
                && i + hashes < n
                && bytes[i + 1..i + 1 + hashes].iter().all(|&c| c == b'#'))
        {
            i += 1;
        }
        if i >= n {
            return Err(err(
                start,
                EmbedScanErrKind::Syntax,
                alloc::format!("unterminated raw ~{lang}#{{...}}# embed"),
            ));
        }
        (true, i + 1 + hashes)
    } else {
        let qm = if lang == "sql" { Q_SQL } else { Q_BS };
        scan_balanced(bytes, &mut i, (b'{', b'}'), max_depth, qm).map_err(|over| {
            let (off, kind, msg) = if over {
                (
                    i,
                    EmbedScanErrKind::Depth,
                    String::from("embedded query brace nesting limit exceeded"),
                )
            } else {
                (
                    start,
                    EmbedScanErrKind::Syntax,
                    alloc::format!("unterminated ~{lang}{{...}} embed"),
                )
            };
            err(off, kind, msg)
        })?;
        (false, i + 1)
    };
    Ok(ScannedEmbed {
        spec: crate::ir::EmbedSpec {
            lang,
            body: String::from(&src[bstart..i]),
            mode,
            raw,
        },
        target_expr,
        target_offset,
        explicit_mode,
        next_pos,
    })
}

/// Shared `ORDER BY` + `LIMIT`/`OFFSET` lowering emitting `TopK` when `limit + offset <= 65_536`.
#[cfg(feature = "query-core")]
pub(crate) fn emit_order_limit(
    mut input: crate::ir::PlanId,
    keys: alloc::vec::Vec<crate::ir::SortKey>,
    limit: Option<usize>,
    offset: usize,
    mut add: impl FnMut(crate::ir::PlanOp) -> crate::ir::PlanId,
) -> crate::ir::PlanId {
    const TOPK_LIMIT_MAX: usize = 65_536;
    let mut need_limit = limit.is_some() || offset > 0;
    if !keys.is_empty() {
        let op = match limit {
            Some(lim) if offset == 0 || lim == 0 => {
                need_limit = false;
                crate::ir::PlanOp::TopK {
                    input,
                    keys,
                    limit: lim,
                }
            }
            Some(lim) if lim.checked_add(offset).is_some_and(|t| t <= TOPK_LIMIT_MAX) => {
                crate::ir::PlanOp::TopK {
                    input,
                    keys,
                    limit: lim + offset,
                }
            }
            _ => crate::ir::PlanOp::Sort { input, keys },
        };
        input = add(op);
    }
    if need_limit {
        input = add(crate::ir::PlanOp::Limit {
            input,
            limit,
            offset,
        });
    }
    input
}

/// Returns the output [`crate::model::columnar::LogicalType`] of `SUM(arg_ty)` for `dialect`
/// (`Sql3vl` promotes integer/decimal inputs to `Decimal(38, s)`; `Sq`/`Jq2vl` use `Float64`).
#[cfg(feature = "query-core")]
pub(crate) fn sum_output_type(
    arg_ty: &crate::model::columnar::LogicalType,
    dialect: crate::ir::EvalDialect,
) -> crate::model::columnar::LogicalType {
    use crate::model::columnar::LogicalType as L;
    match dialect {
        crate::ir::EvalDialect::Sql3vl => match arg_ty.unwrap_dict() {
            L::Int32 | L::Int64 | L::UInt64 => L::Decimal {
                precision: 38,
                scale: 0,
            },
            L::Decimal { scale, .. } => L::Decimal {
                precision: 38,
                scale: *scale,
            },
            _ => L::Float64,
        },
        crate::ir::EvalDialect::Sq | crate::ir::EvalDialect::Jq2vl => L::Float64,
    }
}

/// Maps standard aggregate function names (`count`, `sum`, `avg`/`mean`, `min`, `max`) to
/// `(AggOp, LogicalType)` parameterized by [`crate::ir::EvalDialect`].
#[cfg(feature = "query-core")]
pub(crate) fn bind_standard_agg_op(
    lname: &str,
    col: usize,
    distinct: bool,
    arg_ty: &crate::model::columnar::LogicalType,
    dialect: crate::ir::EvalDialect,
) -> Option<(crate::ir::AggOp, crate::model::columnar::LogicalType)> {
    use crate::ir::AggOp as A;
    use crate::model::columnar::LogicalType as L;
    let sum_ty = sum_output_type(arg_ty, dialect);
    Some(match (lname, distinct) {
        ("count", false) => (A::Count(col), L::Int64),
        ("count", true) => (A::CountDistinct(col), L::Int64),
        ("sum", false) => (A::Sum(col), sum_ty),
        ("sum", true) => (A::SumDistinct(col), sum_ty),
        ("avg" | "mean", false) => (A::Avg(col), L::Float64),
        ("avg" | "mean", true) => (A::AvgDistinct(col), L::Float64),
        ("min", _) => (A::Min(col), arg_ty.clone()),
        ("max", _) => (A::Max(col), arg_ty.clone()),
        _ => return None,
    })
}

/// Maps zero-argument ranking window function names to `(WindowOp, LogicalType)`.
#[cfg(feature = "query-core")]
pub(crate) fn lookup_zero_arg_window_op(
    name: &str,
) -> Option<(crate::ir::WindowOp, crate::model::columnar::LogicalType)> {
    use crate::ir::WindowOp as W;
    use crate::model::columnar::LogicalType as L;
    Some(match name {
        "row_number" => (W::RowNumber, L::Int64),
        "rank" => (W::Rank, L::Int64),
        "dense_rank" => (W::DenseRank, L::Int64),
        "percent_rank" => (W::PercentRank, L::Float64),
        "cume_dist" => (W::CumeDist, L::Float64),
        _ => return None,
    })
}

/// Maps single-column aggregate/value window function names to `(WindowOp, LogicalType)`.
#[cfg(feature = "query-core")]
pub(crate) fn lookup_simple_col_window_op(
    name: &str,
    col: usize,
    ty: crate::model::columnar::LogicalType,
    sum_ty: crate::model::columnar::LogicalType,
    nt: crate::ir::NullTreatment,
) -> Option<(crate::ir::WindowOp, crate::model::columnar::LogicalType)> {
    use crate::ir::WindowOp as W;
    use crate::model::columnar::LogicalType as L;
    Some(match name {
        "count" => (W::Count(col), L::Int64),
        "avg" => (W::Avg(col), L::Float64),
        "sum" => (W::Sum(col), sum_ty),
        "min" => (W::Min(col), ty),
        "max" => (W::Max(col), ty),
        "first_value" => (
            W::FirstValue {
                col,
                null_treatment: nt,
            },
            ty,
        ),
        "last_value" => (
            W::LastValue {
                col,
                null_treatment: nt,
            },
            ty,
        ),
        _ => return None,
    })
}

/// Builds a [`crate::ir::WindowOp::Lag`] or [`crate::ir::WindowOp::Lead`].
#[cfg(feature = "query-core")]
pub(crate) fn lag_lead_window_op(
    is_lag: bool,
    col: usize,
    offset: usize,
    default: Option<crate::model::columnar::ScalarValue>,
    null_treatment: crate::ir::NullTreatment,
) -> crate::ir::WindowOp {
    if is_lag {
        crate::ir::WindowOp::Lag {
            col,
            offset,
            default,
            null_treatment,
        }
    } else {
        crate::ir::WindowOp::Lead {
            col,
            offset,
            default,
            null_treatment,
        }
    }
}

/// Decodes a JSON `\uXXXX` escape (and paired `\uXXXX\uYYYY` UTF-16 surrogate pair) starting
/// immediately after `\u`, advancing `*i` past all consumed hex digits.
///
/// When `allow_lone_low` is `true` (jq 1.8.2 semantics), an unpaired low surrogate maps to
/// `'\u{FFFD}'` instead of returning an error.
#[cfg(any(feature = "query-core", feature = "query-nav"))]
pub(crate) fn decode_json_unicode_escape(
    b: &[u8],
    i: &mut usize,
    allow_lone_low: bool,
) -> Result<char, &'static str> {
    let hex4 = |off: usize| -> Result<u16, &'static str> {
        let s = b.get(off..off + 4).ok_or("invalid \\uXXXX escape")?;
        crate::model::decode_hex4_bytes(s[0], s[1], s[2], s[3]).ok_or("invalid \\uXXXX escape")
    };
    let hi = hex4(*i)?;
    *i += 4;
    let cp = if (0xD800..=0xDBFF).contains(&hi) {
        if b.get(*i..*i + 2) != Some(b"\\u") {
            return Err("unpaired UTF-16 high surrogate in \\uXXXX escape");
        }
        *i += 2;
        let lo = hex4(*i)?;
        *i += 4;
        if !(0xDC00..=0xDFFF).contains(&lo) {
            return Err("invalid UTF-16 low surrogate in \\uXXXX escape");
        }
        0x10000 + ((u32::from(hi - 0xD800) << 10) | u32::from(lo - 0xDC00))
    } else if (0xDC00..=0xDFFF).contains(&hi) {
        return if allow_lone_low {
            Ok('\u{FFFD}')
        } else {
            Err("unpaired UTF-16 low surrogate in \\uXXXX escape")
        };
    } else {
        u32::from(hi)
    };
    char::from_u32(cp).ok_or("invalid unicode escape")
}

/// Parses an optional `~lang(target){...}` target expression fragment, rejecting empty targets
/// (when `reject_empty` is `true`), rejecting unexpected trailing tokens when `parse` returns a
/// trailing offset, and rebasing all sub-parser error offsets by the target's byte offset.
#[cfg(any(feature = "query-core", feature = "query-nav"))]
pub(crate) fn parse_embed_target_with<T, E>(
    target: Option<(String, usize)>,
    reject_empty: bool,
    parse: impl FnOnce(&str) -> Result<(T, Option<usize>), E>,
    mut make_syn: impl FnMut(usize, &'static str) -> E,
    mut shift_err: impl FnMut(E, usize) -> E,
) -> Result<Option<T>, E> {
    let Some((tsrc, toff)) = target else {
        return Ok(None);
    };
    if reject_empty && tsrc.trim().is_empty() {
        return Err(make_syn(toff, "empty embed target expression"));
    }
    let (val, trailing) = parse(&tsrc).map_err(|e| shift_err(e, toff))?;
    if let Some(rel) = trailing {
        return Err(make_syn(
            toff.saturating_add(rel),
            "unexpected trailing token in embed target expression",
        ));
    }
    Ok(Some(val))
}

/// Shared SQL:2011 `ROWS | RANGE | GROUPS` window frame parser (`BETWEEN ... AND ...` and
/// `EXCLUDE CURRENT ROW | GROUP | TIES | NO OTHERS`) shared by `sql` and `sq`.
#[cfg(feature = "query-core")]
pub(crate) fn parse_window_frame<P, E>(
    p: &mut P,
    mut eat_kw: impl FnMut(&mut P, &str) -> bool,
    mut expect_kw: impl FnMut(&mut P, &str) -> Result<(), E>,
    mut parse_bound: impl FnMut(&mut P) -> Result<crate::ir::FrameBound, E>,
    mut err: impl FnMut(&P, &'static str) -> E,
) -> Result<Option<crate::ir::WindowFrame>, E> {
    use crate::ir::{FrameBound, FrameExclude, FrameKind, WindowFrame};
    let kind = if eat_kw(p, "rows") {
        FrameKind::Rows
    } else if eat_kw(p, "range") {
        FrameKind::Range
    } else if eat_kw(p, "groups") {
        FrameKind::Groups
    } else {
        return Ok(None);
    };
    let (start, end) = if eat_kw(p, "between") {
        let s = parse_bound(p)?;
        expect_kw(p, "and")?;
        (s, parse_bound(p)?)
    } else {
        (parse_bound(p)?, FrameBound::CurrentRow)
    };
    let exclude = if eat_kw(p, "exclude") {
        if eat_kw(p, "current") {
            expect_kw(p, "row")?;
            FrameExclude::CurrentRow
        } else if eat_kw(p, "group") {
            FrameExclude::Group
        } else if eat_kw(p, "ties") {
            FrameExclude::Ties
        } else if eat_kw(p, "no") {
            expect_kw(p, "others")?;
            FrameExclude::NoOthers
        } else {
            return Err(err(p, "invalid window EXCLUDE clause"));
        }
    } else {
        FrameExclude::NoOthers
    };
    Ok(Some(
        WindowFrame::new(kind, start, end).with_exclude(exclude),
    ))
}

/// Shared SQL:2011 window frame bound parser (`CURRENT ROW`, `UNBOUNDED PRECEDING/FOLLOWING`,
/// or caller-parsed numeric/interval offset + `PRECEDING/FOLLOWING`).
#[cfg(feature = "query-core")]
pub(crate) fn parse_frame_bound<P, E>(
    p: &mut P,
    mut eat_kw: impl FnMut(&mut P, &str) -> bool,
    mut expect_kw: impl FnMut(&mut P, &str) -> Result<(), E>,
    parse_offset: impl FnOnce(&mut P) -> Result<(crate::ir::FrameBound, crate::ir::FrameBound), E>,
    err: impl FnOnce(&P, &'static str) -> E,
) -> Result<crate::ir::FrameBound, E> {
    use crate::ir::FrameBound;
    if eat_kw(p, "current") {
        expect_kw(p, "row")?;
        return Ok(FrameBound::CurrentRow);
    }
    let (prec, foll) = if eat_kw(p, "unbounded") {
        (
            FrameBound::UnboundedPreceding,
            FrameBound::UnboundedFollowing,
        )
    } else {
        parse_offset(p)?
    };
    if eat_kw(p, "preceding") {
        Ok(prec)
    } else if eat_kw(p, "following") {
        Ok(foll)
    } else {
        Err(err(p, "expected PRECEDING or FOLLOWING"))
    }
}

/// In-memory map-backed [`ModuleLoader`] shared by `jq` and `sq` unit tests.
#[cfg(all(test, feature = "query-core"))]
pub(crate) struct MapModuleLoader(pub(crate) alloc::collections::BTreeMap<String, String>);

#[cfg(all(test, feature = "query-core"))]
impl MapModuleLoader {
    pub(crate) fn from_pairs<K: Into<String>, V: Into<String>>(
        pairs: impl IntoIterator<Item = (K, V)>,
    ) -> Self {
        Self(
            pairs
                .into_iter()
                .map(|(k, v)| (k.into(), v.into()))
                .collect(),
        )
    }
}

#[cfg(all(test, feature = "query-core"))]
impl ModuleLoader for MapModuleLoader {
    fn load(&self, path: &str) -> Option<String> {
        self.0.get(path).cloned()
    }
}

/// Returns `true` for XML / RFC 9535 whitespace (` `, `\t`, `\r`, `\n`).
#[cfg(feature = "query-nav")]
#[inline]
pub(crate) const fn is_ascii_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n')
}

#[cfg(test)]
mod tests {
    #[cfg(feature = "query-core")]
    use super::validate_module_rel_path;
    use super::{CompileError, CompileErrorKind, did_you_mean};

    #[test]
    fn compile_error_display_uses_lowercase_kind() {
        let s = alloc::format!("{}", CompileError::new(3, CompileErrorKind::Syntax, "bad"));
        assert_eq!(s, "syntax error at byte 3: bad");
        let sem = alloc::format!(
            "{}",
            CompileError::new(5, CompileErrorKind::Semantic, "oops")
        );
        assert_eq!(sem, "semantic error at byte 5: oops");
        let dep = alloc::format!("{}", CompileError::new(9, CompileErrorKind::Depth, "deep"));
        assert_eq!(dep, "depth error at byte 9: deep");
    }

    #[test]
    fn did_you_mean_handles_typos_transpositions_and_case() {
        assert_eq!(did_you_mean("nmae", ["name", "other"]), Some("name"));
        assert_eq!(did_you_mean("usre", ["user", "id"]), Some("user"));
        assert_eq!(did_you_mean("COUTN", ["count", "sum"]), Some("count"));
        assert_eq!(did_you_mean("Name", ["name", "other"]), Some("name"));
        assert_eq!(did_you_mean("idd", ["id", "name"]), Some("id"));
        assert_eq!(did_you_mean("di", ["id", "name"]), Some("id"));
        assert_eq!(did_you_mean("xyz", ["name", "other"]), None);
        assert_eq!(did_you_mean("a", ["b", "c"]), None);
    }

    #[cfg(feature = "query-core")]
    #[test]
    fn validate_module_rel_path_rejects_drive_tilde_nul_and_traversal() {
        for bad in [
            "",
            "/etc/passwd",
            "C:/Windows/win.ini",
            "C:foo",
            "~/secret",
            "a\0b",
            "sub\\mod",
            "../escape",
            "a/../b",
        ] {
            assert!(
                validate_module_rel_path(bad).is_err(),
                "expected rejection for {bad:?}"
            );
        }
        for good in ["foo", "sub/foo", "./foo"] {
            assert!(
                validate_module_rel_path(good).is_ok(),
                "expected acceptance for {good:?}"
            );
        }
    }
}
