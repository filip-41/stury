//! Flat arena-indexed expression IR ([`ExprArena`], [`ExprNode`], [`ExprId`]) and scan-predicate
//! pushdown extraction.

use alloc::borrow::Cow;
use alloc::boxed::Box;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::Write as _;

use super::EvalDialect;
use super::plan::{FrameInterval, PlanId};
use crate::model::columnar::{
    CmpOp, LogicalType, PredicateOp, ScalarValue, ScanPredicate, TimeUnit,
};

/// Resolved static type and nullability metadata for an [`ExprNode`] inside [`ExprArena`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ExprTypeInfo {
    /// Resolved logical output type.
    pub ty: LogicalType,
    /// `true` when the expression may evaluate to `NULL`.
    pub nullable: bool,
    /// `true` when the expression may evaluate to `ABSENT`.
    pub can_absent: bool,
}

impl ExprTypeInfo {
    /// Creates an [`ExprTypeInfo`] with explicit nullability and absence flags.
    #[inline]
    #[must_use]
    pub(crate) const fn new(ty: LogicalType, nullable: bool, can_absent: bool) -> Self {
        Self {
            ty,
            nullable,
            can_absent,
        }
    }
}

/// Error returned by strict static expression type inference.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ExprTypeError {
    /// Column index out of bounds for the input schema `(index, num_columns)`.
    ColumnOutOfBounds(usize, usize),
    /// Incompatible operand types.
    TypeMismatch(&'static str),
    /// Out-of-bounds arena or pool index.
    InvalidPlan(&'static str),
}

/// Unifies two logical types into their narrowest common supertype.
#[must_use]
pub(crate) fn unify_logical_types(a: &LogicalType, b: &LogicalType) -> LogicalType {
    use LogicalType as T;
    let (a, b) = (a.unwrap_dict(), b.unwrap_dict());
    if matches!(a, T::Null) {
        return b.clone();
    }
    if matches!(b, T::Null) || a == b {
        return a.clone();
    }
    match (a, b) {
        (T::Int32, T::Int64) | (T::Int64, T::Int32) => T::Int64,
        (x, T::Float64) | (T::Float64, x) if x.is_numeric() => T::Float64,
        (T::Decimal { scale: s1, .. }, T::Decimal { scale: s2, .. }) => T::Decimal {
            precision: 38,
            scale: (*s1).max(*s2),
        },
        (T::Int32 | T::Int64 | T::UInt64, T::Decimal { scale, .. })
        | (T::Decimal { scale, .. }, T::Int32 | T::Int64 | T::UInt64) => T::Decimal {
            precision: 38,
            scale: *scale,
        },
        (T::Date32, ts @ T::Timestamp64 { .. }) | (ts @ T::Timestamp64 { .. }, T::Date32) => {
            ts.clone()
        }
        _ => T::Variant,
    }
}

/// Interned zero-based column identifier inside [`ExprArena`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ColId(pub u32);

/// Interned field/symbol identifier inside [`ExprArena`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SymId(pub u32);

/// Compact index referencing an [`ExprNode`] inside [`ExprArena`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ExprId(pub u32);

macro_rules! define_builtins {
    (
        $(
            $(#[doc = $doc:literal])+
            $var:ident = $id:literal => $ret:tt : [$($alias:literal),* $(,)?]
        ),* $(,)?
    ) => {
        /// Scalar built-in function identifier evaluated directly by the shared `engine::stdlib`
        /// dispatch table across SQL, `jq`, and `sq`.
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
        #[repr(u16)]
        pub enum BuiltinId {
            $(
                $(#[doc = $doc])+
                $var = $id,
            )*
        }

        impl BuiltinId {
            /// Total number of registered built-in functions.
            pub const COUNT: usize = 0usize $(+ { let _ = Self::$var; 1 })*;

            /// All recognized case-insensitive SQL/stdlib built-in function names and aliases.
            pub const ALL_NAMES: &'static [&'static str] = &[
                $($( $alias, )*)*
            ];

            /// Returns the variant name of this built-in without pulling `core::fmt::Debug`.
            #[inline]
            #[must_use]
            pub(crate) const fn debug_name(self) -> &'static str {
                match self {
                    $(Self::$var => stringify!($var),)*
                }
            }

            /// Resolves a case-insensitive function name (including standard SQL aliases) to a [`BuiltinId`].
            #[must_use]
            pub fn from_name(name: &str) -> Option<Self> {
                let mut buf = [0u8; 32];
                if name.len() > buf.len() {
                    return None;
                }
                for (i, b) in name.bytes().enumerate() {
                    buf[i] = b.to_ascii_lowercase();
                }
                let lower = core::str::from_utf8(&buf[..name.len()]).ok()?;
                match lower {
                    $($( $alias => Some(Self::$var), )*)*
                    _ => None,
                }
            }

            /// Returns the fixed output [`LogicalType`] when independent of input argument types.
            #[must_use]
            pub fn fixed_return_type(self) -> Option<LogicalType> {
                use crate::model::columnar::TimeUnit;
                match self {
                    $(Self::$var => define_builtins!(@ret $ret),)*
                }
            }

            /// Returns `true` if repeated calls with identical arguments always yield identical results.
            #[inline]
            #[must_use]
            pub const fn is_deterministic(self) -> bool {
                true
            }

            /// Infers the return [`LogicalType`] of this built-in from argument types and arena IDs.
            #[must_use]
            pub fn infer_return_type(
                self,
                arg_types: &[LogicalType],
                arena: &ExprArena,
                arg_ids: &[ExprId],
            ) -> LogicalType {
                use LogicalType as T;
                if let Some(fixed) = self.fixed_return_type() {
                    return fixed;
                }
                let at = |i: usize| arg_types.get(i).map(T::unwrap_dict);
                match self {
                    Self::Abs | Self::NullIf => at(0).cloned().unwrap_or(T::Float64),
                    Self::Sign if matches!(at(0), Some(T::Int32 | T::Int64 | T::UInt64)) => T::Int64,
                    Self::Mod if matches!(at(0), Some(T::Int32 | T::Int64))
                        && matches!(at(1), Some(T::Int32 | T::Int64)) => T::Int64,
                    Self::Extract => {
                        let epoch = arg_ids
                            .first()
                            .and_then(|&id| arena.lit_of(id))
                            .is_some_and(|v| {
                                matches!(v, ScalarValue::Utf8(s) if s.eq_ignore_ascii_case("epoch"))
                            });
                        if epoch { T::Float64 } else { T::Int64 }
                    }
                    Self::DateTrunc | Self::DateAdd | Self::IntervalAdd | Self::IntervalSub => {
                        let ti = match self {
                            Self::DateTrunc => 1,
                            Self::DateAdd if arg_types.len() == 3 => 2,
                            _ => 0,
                        };
                        let subday = matches!(self, Self::IntervalAdd | Self::IntervalSub)
                            && arg_ids
                                .get(1)
                                .and_then(|&id| arena.interval_of(id))
                                .is_some_and(|iv| iv.nanos != 0);
                        if at(ti) == Some(&T::Date32) && !subday {
                            T::Date32
                        } else {
                            T::Timestamp64 { unit: TimeUnit::Microsecond, tz_id: 0 }
                        }
                    }
                    Self::TimeBucket => {
                        let const_iv = arg_ids.first().and_then(|&id| {
                            arena.interval_of(id).or_else(|| match arena.lit_of(id)? {
                                ScalarValue::Utf8(s) => FrameInterval::parse_str(s).ok(),
                                _ => None,
                            })
                        });
                        let origin_is_date_or_absent = matches!(at(2), None | Some(T::Date32));
                        if at(1) == Some(&T::Date32)
                            && origin_is_date_or_absent
                            && const_iv.is_some_and(|iv| iv.nanos == 0)
                        {
                            T::Date32
                        } else {
                            T::Timestamp64 {
                                unit: TimeUnit::Microsecond,
                                tz_id: 0,
                            }
                        }
                    }
                    Self::Coalesce | Self::IfNull | Self::Greatest | Self::Least => {
                        arg_types.iter().fold(T::Null, |a, t| unify_logical_types(&a, t))
                    }
                    Self::ListValue => {
                        let elem = arg_types
                            .iter()
                            .fold(T::Null, |a, t| unify_logical_types(&a, t));
                        T::List(Box::new(if elem == T::Null { T::Variant } else { elem }))
                    }
                    Self::ListExtract => match at(0) {
                        Some(T::List(inner)) => (**inner).clone(),
                        _ => T::Variant,
                    },
                    Self::ListSort => match at(0) {
                        Some(t @ T::List(_)) => t.clone(),
                        _ => T::List(Box::new(T::Variant)),
                    },
                    Self::RangeList => T::List(Box::new(T::Int64)),
                    _ => T::Float64,
                }
            }
        }
    };
    (@ret None) => { None };
    (@ret ListUtf8) => { Some(LogicalType::List(Box::new(LogicalType::Utf8))) };
    (@ret TsUs) => { Some(LogicalType::Timestamp64 { unit: TimeUnit::Microsecond, tz_id: 0 }) };
    (@ret $ty:ident) => { Some(LogicalType::$ty) };
}

define_builtins! {
    /// Character length for UTF-8 strings, byte length for binary, or element count for lists (`Int64`).
    StrLen = 0 => Int64 : ["length", "char_length", "character_length", "strlen", "len", "array_length", "list_length"],
    /// Unicode lowercase conversion for UTF-8 strings (`Utf8`).
    Lower = 1 => Utf8 : ["lower", "lcase"],
    /// Unicode uppercase conversion for UTF-8 strings (`Utf8`).
    Upper = 2 => Utf8 : ["upper", "ucase"],
    /// Numeric absolute value preserving input numeric type.
    Abs = 3 => None : ["abs"],
    /// First non-null, non-absent argument per row.
    Coalesce = 4 => None : ["coalesce"],
    /// Byte length of UTF-8 or binary value (`Int64`).
    OctetLen = 5 => Int64 : ["octet_length", "byte_length"],
    /// Trim whitespace or specified characters from both ends (`Utf8`).
    Trim = 6 => Utf8 : ["trim", "btrim"],
    /// Trim whitespace or specified characters from the left (`Utf8`).
    LTrim = 7 => Utf8 : ["ltrim"],
    /// Trim whitespace or specified characters from the right (`Utf8`).
    RTrim = 8 => Utf8 : ["rtrim"],
    /// Substring extraction (`substr(s, start[, len])`, dialect 1-based/0-based) (`Utf8`).
    Substr = 9 => Utf8 : ["substr", "substring"],
    /// Replace all occurrences of a substring (`replace(s, from, to)`) (`Utf8`).
    Replace = 10 => Utf8 : ["replace"],
    /// Split string by delimiter and return 1-based part (`split_part(s, delim, idx)`) (`Utf8`).
    SplitPart = 11 => Utf8 : ["split_part"],
    /// Split string by delimiter into a list of strings (`string_split(s, delim)`) (`List(Utf8)`).
    StringSplit = 12 => ListUtf8 : ["string_split", "str_split", "split"],
    /// Concatenate arguments skipping nulls (`concat(a, b, ...)`) (`Utf8`).
    Concat = 13 => Utf8 : ["concat"],
    /// Concatenate non-null arguments with separator (`concat_ws(sep, a, b, ...)`) (`Utf8`).
    ConcatWs = 14 => Utf8 : ["concat_ws"],
    /// 1-based character position of needle in haystack (`instr`/`strpos`, `0` if absent) (`Int64`).
    Instr = 15 => Int64 : ["instr", "strpos"],
    /// Prefix test (`starts_with(s, prefix)`) (`Bool`).
    StartsWith = 16 => Bool : ["starts_with", "prefix"],
    /// Suffix test (`ends_with(s, suffix)`) (`Bool`).
    EndsWith = 17 => Bool : ["ends_with", "suffix"],
    /// Substring membership test (`contains(s, needle)`) (`Bool`).
    Contains = 18 => Bool : ["contains"],
    /// Leftmost `n` characters (`left(s, n)`) (`Utf8`).
    Left = 19 => Utf8 : ["left"],
    /// Rightmost `n` characters (`right(s, n)`) (`Utf8`).
    Right = 20 => Utf8 : ["right"],
    /// Left-pad string to width (`lpad(s, width[, pad])`) (`Utf8`).
    LPad = 21 => Utf8 : ["lpad"],
    /// Right-pad string to width (`rpad(s, width[, pad])`) (`Utf8`).
    RPad = 22 => Utf8 : ["rpad"],
    /// Reverse Unicode scalar values (`reverse(s)`) (`Utf8`).
    Reverse = 23 => Utf8 : ["reverse"],
    /// Repeat string `n` times (`repeat(s, n)`) (`Utf8`).
    Repeat = 24 => Utf8 : ["repeat"],
    /// SQL `LIKE` pattern match (`like(s, pat[, escape])`) (`Bool`).
    Like = 25 => Bool : ["like"],
    /// Case-insensitive SQL `ILIKE` pattern match (`ilike(s, pat[, escape])`) (`Bool`).
    ILike = 26 => Bool : ["ilike"],
    /// SQL `SIMILAR TO` pattern match (`similar_to(s, pat[, escape])`) (`Bool`).
    SimilarTo = 27 => Bool : ["similar_to"],
    /// Ceiling (`Float64`).
    Ceil = 28 => Float64 : ["ceil", "ceiling"],
    /// Floor (`Float64`).
    Floor = 29 => Float64 : ["floor"],
    /// Round half away from zero (`round(x[, digits])`) (`Float64`).
    Round = 30 => Float64 : ["round"],
    /// Truncate toward zero (`trunc(x[, digits])`) (`Float64`).
    Trunc = 31 => Float64 : ["trunc", "truncate"],
    /// Square root (`Float64`).
    Sqrt = 32 => Float64 : ["sqrt"],
    /// Cube root (`Float64`).
    Cbrt = 33 => Float64 : ["cbrt"],
    /// Exponentiation (`pow(x, y)`) (`Float64`).
    Pow = 34 => Float64 : ["pow", "power"],
    /// Natural exponential `e^x` (`Float64`).
    Exp = 35 => Float64 : ["exp"],
    /// Base-2 exponential `2^x` (`Float64`).
    Exp2 = 36 => Float64 : ["exp2"],
    /// Natural logarithm (`Float64`).
    Ln = 37 => Float64 : ["ln"],
    /// Base-10 logarithm (`Float64`).
    Log10 = 38 => Float64 : ["log10", "log"],
    /// Base-2 logarithm (`Float64`).
    Log2 = 39 => Float64 : ["log2"],
    /// Sine (`Float64`).
    Sin = 40 => Float64 : ["sin"],
    /// Cosine (`Float64`).
    Cos = 41 => Float64 : ["cos"],
    /// Tangent (`Float64`).
    Tan = 42 => Float64 : ["tan"],
    /// Arcsine (`Float64`).
    Asin = 43 => Float64 : ["asin"],
    /// Arccosine (`Float64`).
    Acos = 44 => Float64 : ["acos"],
    /// Arctangent (`Float64`).
    Atan = 45 => Float64 : ["atan"],
    /// Two-argument arctangent (`atan2(y, x)`) (`Float64`).
    Atan2 = 46 => Float64 : ["atan2"],
    /// Hyperbolic sine (`Float64`).
    Sinh = 47 => Float64 : ["sinh"],
    /// Hyperbolic cosine (`Float64`).
    Cosh = 48 => Float64 : ["cosh"],
    /// Hyperbolic tangent (`Float64`).
    Tanh = 49 => Float64 : ["tanh"],
    /// Euclidean hypotenuse `sqrt(x^2 + y^2)` (`Float64`).
    Hypot = 50 => Float64 : ["hypot"],
    /// Sign of number (`-1`, `0`, `1`) (`Int64` or `Float64`).
    Sign = 51 => None : ["sign"],
    /// Floating-point/integer modulo (`mod(x, y)`).
    Mod = 52 => None : ["mod"],
    /// Mathematical constant pi (`Float64`).
    Pi = 53 => Float64 : ["pi"],
    /// NaN predicate (`isnan(x)`) (`Bool`).
    IsNan = 54 => Bool : ["isnan"],
    /// Infinity predicate (`isinfinite(x)`) (`Bool`).
    IsInfinite = 55 => Bool : ["isinfinite", "isinf"],
    /// Error function (`erf(x)`) (`Float64`).
    Erf = 56 => Float64 : ["erf"],
    /// Complementary error function (`erfc(x)`) (`Float64`).
    Erfc = 57 => Float64 : ["erfc"],
    /// Log-gamma function (`lgamma(x)`) (`Float64`).
    Lgamma = 58 => Float64 : ["lgamma"],
    /// Bessel function of the first kind order 0 (`j0(x)`) (`Float64`).
    J0 = 59 => Float64 : ["j0"],
    /// Bessel function of the first kind order 1 (`j1(x)`) (`Float64`).
    J1 = 60 => Float64 : ["j1"],
    /// Bessel function of the first kind order `n` (`jn(n, x)`) (`Float64`).
    Jn = 61 => Float64 : ["jn"],
    /// Bessel function of the second kind order 0 (`y0(x)`) (`Float64`).
    Y0 = 62 => Float64 : ["y0"],
    /// Bessel function of the second kind order 1 (`y1(x)`) (`Float64`).
    Y1 = 63 => Float64 : ["y1"],
    /// Bessel function of the second kind order `n` (`yn(n, x)`) (`Float64`).
    Yn = 64 => Float64 : ["yn"],
    /// Parse ISO-8601 `YYYY-MM-DD` into [`LogicalType::Date32`].
    ParseDate = 65 => Date32 : ["parse_date", "date"],
    /// Parse ISO-8601 timestamp into UTC microsecond [`LogicalType::Timestamp64`].
    ParseTimestamp = 66 => TsUs : ["parse_timestamp", "timestamp"],
    /// Format a `Date32` or `Timestamp64` using glibc-consistent `strftime` specifiers (`Utf8`).
    Strftime = 67 => Utf8 : ["strftime"],
    /// Parse a string into UTC microsecond `Timestamp64` using `strptime` specifiers.
    Strptime = 68 => TsUs : ["strptime"],
    /// Extract a date/time field (`extract(part, ts)`) (`Int64` or `Float64` for `epoch`).
    Extract = 69 => None : ["extract", "date_part"],
    /// Truncate a `Date32` or `Timestamp64` to unit (`date_trunc(part, ts)`).
    DateTrunc = 70 => None : ["date_trunc"],
    /// Add an interval or `(unit, count)` to a `Date32`/`Timestamp64` (`date_add`).
    DateAdd = 71 => None : ["date_add"],
    /// Signed difference in `unit` between two dates/timestamps (`date_diff(unit, start, end)`) (`Int64`).
    DateDiff = 72 => Int64 : ["date_diff", "datediff"],
    /// Convert Unix epoch seconds (`f64`/`i64`) to UTC microsecond `Timestamp64`.
    ToTimestamp = 73 => TsUs : ["to_timestamp"],
    /// Construct a `Date32` from `(year, month, day)`.
    MakeDate = 74 => Date32 : ["make_date"],
    /// Construct a UTC microsecond `Timestamp64` from `(year, month, day, hour, minute, second)`.
    MakeTimestamp = 75 => TsUs : ["make_timestamp"],
    /// Add a [`FrameInterval`] to a date or timestamp.
    IntervalAdd = 76 => None : [],
    /// Subtract a [`FrameInterval`] from a date or timestamp.
    IntervalSub = 77 => None : [],
    /// Hex-encode bytes/UTF-8 to lowercase hex (`Utf8`).
    ToHex = 78 => Utf8 : ["to_hex", "hex"],
    /// Decode hex string to bytes (`Binary`).
    FromHex = 79 => Binary : ["from_hex", "unhex"],
    /// Standard Base64 encode (`Utf8`).
    Base64Encode = 80 => Utf8 : ["base64_encode", "base64", "to_base64"],
    /// Standard Base64 decode (`Binary`).
    Base64Decode = 81 => Binary : ["base64_decode", "from_base64"],
    /// URL-safe Base64 encode (`Utf8`).
    Base64UrlEncode = 82 => Utf8 : ["base64url_encode"],
    /// URL-safe Base64 decode (`Binary`).
    Base64UrlDecode = 83 => Binary : ["base64url_decode"],
    /// RFC 3986 percent-encoding (`Utf8`).
    UrlEncode = 84 => Utf8 : ["url_encode"],
    /// RFC 3986 percent-decoding (`Utf8`).
    UrlDecode = 85 => Utf8 : ["url_decode"],
    /// HTML entity escaping (`&`, `<`, `>`, `"`, `'`) (`Utf8`).
    HtmlEscape = 86 => Utf8 : ["html_escape"],
    /// SHA-256 lowercase hex digest (`Utf8`).
    Sha256 = 87 => Utf8 : ["sha256"],
    /// MD5 lowercase hex digest (`Utf8`).
    Md5 = 88 => Utf8 : ["md5"],
    /// FNV-1a 64-bit hash (`UInt64`).
    Fnv1a64 = 89 => UInt64 : ["fnv1a64"],
    /// Return `NULL` when `a == b`, otherwise `a` (`nullif(a, b)`).
    NullIf = 90 => None : ["nullif"],
    /// Return `b` when `a` is null/absent, otherwise `a` (`ifnull(a, b)`).
    IfNull = 91 => None : ["ifnull", "nvl"],
    /// SQL/engine runtime type name string (`typeof(x)`) (`Utf8`).
    TypeOf = 92 => Utf8 : ["typeof"],
    /// Greatest non-null value across arguments (`greatest(a, b, ...)`).
    Greatest = 93 => None : ["greatest"],
    /// Least non-null value across arguments (`least(a, b, ...)`).
    Least = 94 => None : ["least"],
    /// Strict null-propagating string concatenation (`a || b || ...`) (`Utf8`).
    ConcatStrict = 95 => Utf8 : [],
    /// Full-text tokenized case-folded AND-match (`search(text, query)`) (`Bool`).
    Search = 96 => Bool : ["search"],
    /// Regex match predicate (`regexp_matches(str, pattern[, flags])`) (`Bool`).
    RegexpMatches = 97 => Bool : ["regexp_matches"],
    /// Regex replacement (`regexp_replace(str, pattern, replacement[, flags])`) (`Utf8`).
    RegexpReplace = 98 => Utf8 : ["regexp_replace"],
    /// Regex capture group extraction (`regexp_extract(str, pattern[, group[, flags]])`) (`Utf8`).
    RegexpExtract = 99 => Utf8 : ["regexp_extract"],
    /// Regex split into list of strings (`regexp_split_to_array(str, pattern[, flags])`) (`List(Utf8)`).
    RegexpSplitToArray = 100 => ListUtf8 : ["regexp_split_to_array"],
    /// Bucket a `Date32` or `Timestamp64` into fixed/calendar interval windows (`time_bucket(interval, ts[, origin])`).
    TimeBucket = 101 => None : ["time_bucket"],
    /// Nested-set strict containment check (`under(pre, post, anc_pre, anc_post)`) (`Bool`).
    Under = 102 => Bool : ["under"],
    /// Extended Unicode grapheme cluster count (`grapheme_length(s)`) (`Int64`).
    GraphemeLen = 103 => Int64 : ["grapheme_length"],
    /// Construct a list from variadic arguments (`list_value(a, b, ...)`).
    ListValue = 104 => None : ["list_value"],
    /// Check list membership (`list_contains(list, elem)`) (`Bool`).
    ListContains = 105 => Bool : ["list_contains", "array_contains"],
    /// Extract 1-based (or negative from end) list element (`list_extract(list, idx)`).
    ListExtract = 106 => None : ["list_extract", "list_element", "array_extract"],
    /// Sort list elements in ascending order (`list_sort(list)`).
    ListSort = 107 => None : ["list_sort", "array_sort"],
    /// Generate an integer sequence list (`range(stop)` or `range(start, stop[, step])`) (`List(Int64)`).
    RangeList = 108 => None : ["range"],
    /// Extract a nested JSON/Variant value by path (`json_extract(doc, path)` / `->`) (`Variant`).
    JsonExtract = 109 => Variant : ["json_extract"],
    /// Extract a nested JSON/Variant value as string (`json_extract_string(doc, path)` / `->>`) (`Utf8`).
    JsonExtractStr = 110 => Utf8 : ["json_extract_string"],
    /// Encode a UTF-8 string into raw bytes (`encode(s)`) (`Binary`).
    Encode = 111 => Binary : ["encode"],
    /// Decode raw UTF-8 bytes into a string (`decode(b)`) (`Utf8`).
    Decode = 112 => Utf8 : ["decode"],
    /// Statement-stable UTC current date (`CURRENT_DATE`) (`Date32`).
    CurrentDate = 113 => Date32 : ["current_date"],
    /// Statement-stable UTC current timestamp (`CURRENT_TIMESTAMP` / `NOW()`) (`Timestamp64(us)`).
    CurrentTimestamp = 114 => TsUs : ["current_timestamp", "now"],
    /// Statement-stable UTC current time-of-day (`CURRENT_TIME`, `HH:MM:SS`) (`Utf8`).
    CurrentTime = 115 => Utf8 : ["current_time"],
}

/// Binary operator for arithmetic, comparison, and boolean logic.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum BinaryOp {
    /// Addition (`+`).
    Add,
    /// Subtraction (`-`).
    Sub,
    /// Multiplication (`*`).
    Mul,
    /// Division (`/`).
    Div,
    /// Remainder / modulo (`%`).
    Mod,
    /// Equality (`=`).
    Eq,
    /// Inequality (`!=`).
    Ne,
    /// Less than (`<`).
    Lt,
    /// Less than or equal (`<=`).
    Le,
    /// Greater than (`>`).
    Gt,
    /// Greater than or equal (`>=`).
    Ge,
    /// Logical conjunction (`AND`).
    And,
    /// Logical disjunction (`OR`).
    Or,
    /// Regular-expression test (`haystack =~ spec`), returning `Bool`.
    ///
    /// The right-hand operand is a UTF-8 string encoded via [`Self::encode_regex_spec`] (a
    /// 1-byte ASCII flag header `'0'..='7'` followed directly by the translated regex pattern).
    RegexMatch,
}

impl BinaryOp {
    /// Case-insensitive regex flag bit (`(?i)` / jq `"i"`).
    pub const REGEX_FLAG_CI: u8 = 1;
    /// Dot-matches-newline regex flag bit (`(?s)` / jq `"m"` or `"p"`).
    pub const REGEX_FLAG_DOT_ALL: u8 = 2;
    /// Unicode regex flag bit (`(?u)` / jq default).
    pub const REGEX_FLAG_UNICODE: u8 = 4;

    /// Encodes a regex flag mask (`0..=7`) and translated pattern into a UTF-8 literal for
    /// [`Self::RegexMatch`].
    #[must_use]
    pub fn encode_regex_spec(flags: u8, pattern: &str) -> String {
        let mut out = String::with_capacity(1 + pattern.len());
        out.push((b'0' + (flags & 0x07)) as char);
        out.push_str(pattern);
        out
    }

    /// Decodes a [`Self::RegexMatch`] right-hand literal produced by [`Self::encode_regex_spec`]
    /// into `(flags, pattern)`.
    #[inline]
    #[must_use]
    pub fn decode_regex_spec(spec: &str) -> Option<(u8, &str)> {
        let &first = spec.as_bytes().first()?;
        (b'0'..=b'7')
            .contains(&first)
            .then(|| (first - b'0', &spec[1..]))
    }

    /// Parses jq regex modifier characters (`g`, `n`, `i`, `m`, `p`, `x`, `s`, `l`) into
    /// `(global, ignore_empty, case_insensitive, dot_all, extended)`.
    ///
    /// Returns `None` if `flags` contains any invalid modifier character.
    #[must_use]
    pub fn parse_jq_regex_flags(flags: &str) -> Option<(bool, bool, bool, bool, bool)> {
        let (mut global, mut ignore_empty, mut ci, mut dot_all, mut extended) =
            (false, false, false, false, false);
        for ch in flags.chars() {
            match ch {
                'g' => global = true,
                'n' => ignore_empty = true,
                'i' => ci = true,
                'm' | 'p' => dot_all = true,
                'x' => extended = true,
                's' | 'l' => {}
                _ => return None,
            }
        }
        Some((global, ignore_empty, ci, dot_all, extended))
    }

    /// Translates Oniguruma-specific escapes (`\R`, `\h`, `\H`, `\p{...}`, `\P{...}`, and `x`
    /// extended mode) to `regex-automata` syntax, borrowing `pat` with zero heap allocation when
    /// no translation is required.
    #[must_use]
    pub fn translate_onig_pattern<'a>(pat: &'a str, extended: bool) -> Cow<'a, str> {
        if !extended && !needs_onig_translation(pat) {
            return Cow::Borrowed(pat);
        }
        Cow::Owned(translate_onig_pattern_owned(pat, extended))
    }

    /// Converts comparison operators into [`CmpOp`], returning `None` for non-comparisons.
    #[inline]
    #[must_use]
    pub const fn to_cmp_op(self) -> Option<CmpOp> {
        match self {
            Self::Eq => Some(CmpOp::Eq),
            Self::Ne => Some(CmpOp::Ne),
            Self::Lt => Some(CmpOp::Lt),
            Self::Le => Some(CmpOp::Le),
            Self::Gt => Some(CmpOp::Gt),
            Self::Ge => Some(CmpOp::Ge),
            _ => None,
        }
    }

    /// Flips operand direction for a comparison operator (`a < b` becomes `b > a`).
    #[inline]
    #[must_use]
    pub const fn flip_cmp(self) -> Option<CmpOp> {
        match self {
            Self::Eq => Some(CmpOp::Eq),
            Self::Ne => Some(CmpOp::Ne),
            Self::Lt => Some(CmpOp::Gt),
            Self::Le => Some(CmpOp::Ge),
            Self::Gt => Some(CmpOp::Lt),
            Self::Ge => Some(CmpOp::Le),
            _ => None,
        }
    }
}

fn needs_onig_translation(pat: &str) -> bool {
    if pat.contains("{,") {
        return true;
    }
    let b = pat.as_bytes();
    let mut i = 0;
    while let Some(rel) = memchr::memchr(b'\\', &b[i..]) {
        let p = i + rel;
        match b.get(p + 1) {
            Some(b'R' | b'h' | b'H' | b'p' | b'P') => return true,
            Some(_) => i = p + 2,
            None => break,
        }
    }
    false
}

fn translate_onig_pattern_owned(pat: &str, extended: bool) -> String {
    let mut out = String::with_capacity(pat.len() + 8);
    if extended {
        out.push_str("(?x)");
    }
    let b = pat.as_bytes();
    let (mut i, mut depth, mut first) = (0usize, 0usize, false);
    while i < b.len() {
        if b[i] == b'\\' && i + 1 < b.len() {
            first = false;
            match b[i + 1] {
                b'R' | b'h' | b'H' => {
                    out.push_str(match (b[i + 1], depth > 0) {
                        (b'R', true) => "R",
                        (b'R', false) => "(?:\\r\\n|[\\n\\x0B\\x0C\\r\\u{0085}\\u{2028}\\u{2029}])",
                        (b'h', true) => "0-9A-Fa-f",
                        (b'h', false) => "[0-9A-Fa-f]",
                        (_, true) => "H",
                        (_, false) => "[^0-9A-Fa-f]",
                    });
                    i += 2;
                }
                b'p' | b'P'
                    if pat[i + 2..]
                        .strip_prefix('{')
                        .is_some_and(|r| r.contains('}')) =>
                {
                    let rest = pat[i + 2..].strip_prefix('{').unwrap();
                    let rel = rest.find('}').unwrap();
                    let (neg, raw) = (b[i + 1] == b'P', &rest[..rel]);
                    let (en, prop) = raw.strip_prefix('^').map_or((neg, raw), |p| (!neg, p));
                    match (en, prop) {
                        (false, "Word") => out.push_str("\\w"),
                        (true, "Word") => out.push_str("\\W"),
                        (false, "In_Basic_Latin") => out.push_str("[\\x00-\\x7F]"),
                        (true, "In_Basic_Latin") => out.push_str("[^\\x00-\\x7F]"),
                        (false, "ASCII_Hex_Digit") => out.push_str("[0-9A-Fa-f]"),
                        (true, "ASCII_Hex_Digit") => out.push_str("[^0-9A-Fa-f]"),
                        _ => {
                            let _ = write!(out, "\\{}{{{prop}}}", if en { 'P' } else { 'p' });
                        }
                    }
                    i += 4 + rel;
                }
                _ => {
                    let ch = pat[i + 1..].chars().next().unwrap();
                    out.push('\\');
                    out.push(ch);
                    i += 1 + ch.len_utf8();
                }
            }
            continue;
        }
        if depth > 0 {
            if pat[i..].starts_with("[:")
                && let Some(end) = pat[i + 2..].find(":]")
            {
                out.push_str(&pat[i..i + 4 + end]);
                (i, first) = (i + 4 + end, false);
                continue;
            }
            match b[i] {
                b'[' => (depth, first) = (depth + 1, true),
                b']' if !first => depth -= 1,
                b'^' if first => {}
                _ => first = false,
            }
        } else if b[i] == b'[' {
            (depth, first) = (1, true);
        } else if pat[i..].starts_with("{,") {
            out.push_str("\\{");
            i += 1;
            continue;
        }
        let ch = pat[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Unary operator for negation, boolean inversion, and null tests.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum UnaryOp {
    /// Arithmetic negation (`-x`).
    Neg,
    /// Logical negation (`NOT x`).
    Not,
    /// Null check (`x IS NULL`).
    IsNull,
    /// Non-null check (`x IS NOT NULL`).
    IsNotNull,
    /// Presence check (`present(x)`: `true` for valid or explicit `null`, `false` for `absent`).
    IsPresent,
}

/// Logical subquery predicate kind eliminated during top-down subquery unnesting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SubqueryKind {
    /// Scalar subquery returning at most one row / one column.
    Scalar,
    /// Existential subquery (`EXISTS` or `NOT EXISTS`).
    Exists {
        /// `true` for `NOT EXISTS`.
        negated: bool,
    },
    /// Membership subquery (`expr [NOT] IN (subquery)`).
    In {
        /// Left-hand expression compared against subquery output column 0.
        expr: ExprId,
        /// `true` for `NOT IN`.
        negated: bool,
    },
    /// Quantified comparison (`expr op ANY|ALL (subquery)`).
    Quantified {
        /// Comparison operator (`Eq`, `Ne`, `Lt`, `Le`, `Gt`, `Ge`).
        op: BinaryOp,
        /// Left-hand expression.
        expr: ExprId,
        /// `true` for `ALL`, `false` for `ANY`/`SOME`.
        all: bool,
    },
    /// Per-row scalar cross-language embed (`~lang(target){body}` inside a SQL expression).
    RowEmbed {
        /// Per-row target expression passed as the embedded query's input.
        target: ExprId,
    },
}

impl SubqueryKind {
    const fn child_expr(self) -> Option<ExprId> {
        match self {
            Self::In { expr, .. } | Self::Quantified { expr, .. } => Some(expr),
            Self::RowEmbed { target } => Some(target),
            Self::Scalar | Self::Exists { .. } => None,
        }
    }

    const fn with_child_expr(self, expr: ExprId) -> Self {
        match self {
            Self::In { negated, .. } => Self::In { expr, negated },
            Self::Quantified { op, all, .. } => Self::Quantified { op, expr, all },
            Self::RowEmbed { .. } => Self::RowEmbed { target: expr },
            other => other,
        }
    }
}

/// Logical subquery descriptor stored inside [`ExprArena`] prior to decorrelation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SubqueryExpr {
    /// Subquery evaluation mode (`Scalar`, `Exists`, `In`, `Quantified`).
    pub kind: SubqueryKind,
    /// Root [`PlanId`] of the inner query block inside the enclosing `PlanArena`.
    pub plan_id: PlanId,
    /// Outer columns referenced via [`ExprNode::OuterCol`] inside `plan_id`.
    pub outer_cols: Vec<ColId>,
}

/// Flat, `Copy` expression node stored inside [`ExprArena`] without per-node heap allocation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ExprNode {
    /// Column reference by zero-based [`ColId`].
    Col(ColId),
    /// Scalar literal index into [`ExprArena`]'s literal pool.
    Lit(u32),
    /// Binary operation `(op, lhs, rhs)`.
    Binary(BinaryOp, ExprId, ExprId),
    /// Unary operation `(op, arg)`.
    Unary(UnaryOp, ExprId),
    /// Range comparison `(arg, lo, hi, lo_inclusive, hi_inclusive)`.
    Between(ExprId, ExprId, ExprId, bool, bool),
    /// Membership test `(arg, list_start, list_len)` referencing [`ExprArena::args`].
    InList(ExprId, u32, u32),
    /// Explicit cast `(arg, ty_idx)` referencing [`ExprArena::logical_type`].
    Cast(ExprId, u32),
    /// Scoped per-row error capture `(body, fallback)`.
    TryCatch(ExprId, ExprId),
    /// Built-in call `(builtin, args_start, args_len)` referencing [`ExprArena::args`].
    Call(BuiltinId, u32, u32),
    /// Field path traversal `(base, path_start, path_len)` referencing [`ExprArena::path`].
    PathGet(ExprId, u32, u32),
    /// Searched `CASE WHEN c0 THEN v0 ... ELSE e END` where `arg_pool[start .. start + 2*pairs]`
    /// holds alternating `(cond, result)` pairs.
    Case(u32, u32, Option<ExprId>),
    /// Null-safe distinctness comparison `(lhs, rhs, negated)` where `negated = true` is
    /// `IS NOT DISTINCT FROM`.
    IsDistinctFrom(ExprId, ExprId, bool),
    /// Calendar/duration interval literal index into [`ExprArena::interval`].
    Interval(u32),
    /// Query parameter reference (`$name` or `$1`) indexing [`ExprArena::param_name`].
    Param(u32),
    /// Correlated outer-scope column reference `(depth, col)` eliminated by decorrelation.
    OuterCol(u32, ColId),
    /// Logical subquery expression indexing [`ExprArena::subquery`], eliminated by decorrelation.
    Subquery(u32),
}

/// Contiguous flat arena storing [`ExprNode`]s, interned [`SymId`]s, argument lists, literals,
/// intervals, parameters, subqueries, and cast target types without recursive `Box` indirection.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ExprArena {
    nodes: Vec<ExprNode>,
    expr_types: Vec<Option<ExprTypeInfo>>,
    arg_pool: Vec<ExprId>,
    sym_pool: Vec<SymId>,
    syms: Vec<String>,
    lits: Vec<ScalarValue>,
    types: Vec<LogicalType>,
    intervals: Vec<FrameInterval>,
    params: Vec<String>,
    subqueries: Vec<SubqueryExpr>,
}

impl ExprArena {
    fn push_pool<T>(vec: &mut Vec<T>, item: T, name: &'static str) -> u32 {
        let idx = u32::try_from(vec.len()).expect(name);
        vec.push(item);
        idx
    }

    fn extend_pool<T: Copy>(vec: &mut Vec<T>, items: &[T], name: &'static str) -> (u32, u32) {
        let start = u32::try_from(vec.len()).expect(name);
        vec.extend_from_slice(items);
        (start, items.len() as u32)
    }

    fn intern_str(vec: &mut Vec<String>, s: &str, name: &'static str) -> u32 {
        vec.iter()
            .position(|x| x == s)
            .map_or_else(|| Self::push_pool(vec, String::from(s), name), |p| p as u32)
    }

    fn slice_pool<T>(vec: &[T], start: u32, len: u32) -> &[T] {
        vec.get(start as usize..start as usize + len as usize)
            .unwrap_or(&[])
    }

    fn lit_of(&self, id: ExprId) -> Option<&ScalarValue> {
        match self.node(id)? {
            ExprNode::Lit(i) => self.lit(i),
            _ => None,
        }
    }

    fn interval_of(&self, id: ExprId) -> Option<FrameInterval> {
        match self.node(id)? {
            ExprNode::Interval(i) => self.interval(i),
            _ => None,
        }
    }

    fn col_of(&self, id: ExprId) -> Option<ColId> {
        match self.node(id)? {
            ExprNode::Col(c) => Some(c),
            _ => None,
        }
    }

    /// Creates an empty [`ExprArena`].
    #[must_use]
    pub const fn new() -> Self {
        Self {
            nodes: Vec::new(),
            expr_types: Vec::new(),
            arg_pool: Vec::new(),
            sym_pool: Vec::new(),
            syms: Vec::new(),
            lits: Vec::new(),
            types: Vec::new(),
            intervals: Vec::new(),
            params: Vec::new(),
            subqueries: Vec::new(),
        }
    }
    crate::model::ref_getters! {
        /// Returns the number of expression nodes in this arena.
        fn len -> usize = |s| s.nodes.len();
        /// Returns `true` if this arena contains zero expression nodes.
        fn is_empty -> bool = |s| s.nodes.is_empty();
        /// Returns all expression nodes stored in this arena.
        fn nodes -> &[ExprNode] = |s| &s.nodes;
    }
    /// Returns the resolved [`ExprTypeInfo`] for `id`, if populated by typechecking.
    #[inline]
    #[must_use]
    pub(crate) fn expr_type(&self, id: ExprId) -> Option<&ExprTypeInfo> {
        self.expr_types.get(id.0 as usize).and_then(Option::as_ref)
    }
    /// Stores resolved [`ExprTypeInfo`] for `id`, growing the side-table as needed.
    pub(crate) fn set_expr_type(&mut self, id: ExprId, info: ExprTypeInfo) {
        let idx = id.0 as usize;
        if idx >= self.expr_types.len() {
            self.expr_types.resize(idx + 1, None);
        }
        self.expr_types[idx] = Some(info);
    }
    /// Clears all cached [`ExprTypeInfo`] entries.
    #[inline]
    pub fn clear_expr_types(&mut self) {
        self.expr_types.clear();
    }
    /// Replaces the [`ExprNode`] stored at `id` in place.
    pub fn set_node(&mut self, id: ExprId, node: ExprNode) {
        if let Some(slot) = self.nodes.get_mut(id.0 as usize) {
            *slot = node;
        }
    }
    /// Interns `name`, returning an existing [`SymId`] or inserting a new one.
    pub fn intern_sym(&mut self, name: &str) -> SymId {
        SymId(Self::intern_str(&mut self.syms, name, "syms"))
    }
    /// Resolves an interned [`SymId`] back to its string slice.
    #[must_use]
    pub fn sym(&self, id: SymId) -> Option<&str> {
        self.syms.get(id.0 as usize).map(String::as_str)
    }
    /// Appends a raw [`ExprNode`] to the arena and returns its [`ExprId`].
    pub fn add_expr(&mut self, node: ExprNode) -> ExprId {
        ExprId(Self::push_pool(&mut self.nodes, node, "ExprArena nodes"))
    }
    /// Returns the [`ExprNode`] at `id`.
    #[must_use]
    pub fn node(&self, id: ExprId) -> Option<ExprNode> {
        self.nodes.get(id.0 as usize).copied()
    }
    /// Returns a pooled argument slice (`InList` items, `Call` arguments, or `Case` pairs).
    #[must_use]
    pub fn args(&self, start: u32, len: u32) -> &[ExprId] {
        Self::slice_pool(&self.arg_pool, start, len)
    }
    /// Returns a pooled [`SymId`] path slice for [`ExprNode::PathGet`].
    #[must_use]
    pub fn path(&self, start: u32, len: u32) -> &[SymId] {
        Self::slice_pool(&self.sym_pool, start, len)
    }
    /// Returns the [`ScalarValue`] literal at `idx`.
    #[must_use]
    pub fn lit(&self, idx: u32) -> Option<&ScalarValue> {
        self.lits.get(idx as usize)
    }
    /// Returns the [`LogicalType`] cast target at `idx`.
    #[must_use]
    pub fn logical_type(&self, idx: u32) -> Option<&LogicalType> {
        self.types.get(idx as usize)
    }
    /// Returns the [`FrameInterval`] literal at `idx`.
    #[must_use]
    pub fn interval(&self, idx: u32) -> Option<FrameInterval> {
        self.intervals.get(idx as usize).copied()
    }
    /// Returns the query parameter name at `idx`.
    #[must_use]
    pub fn param_name(&self, idx: u32) -> Option<&str> {
        self.params.get(idx as usize).map(String::as_str)
    }
    /// Returns the [`SubqueryExpr`] descriptor at `idx`.
    #[must_use]
    pub fn subquery(&self, idx: u32) -> Option<&SubqueryExpr> {
        self.subqueries.get(idx as usize)
    }
    /// Inserts a column reference node.
    pub fn col(&mut self, col: ColId) -> ExprId {
        self.add_expr(ExprNode::Col(col))
    }
    /// Inserts a scalar literal node.
    pub fn lit_expr(&mut self, value: ScalarValue) -> ExprId {
        let idx = Self::push_pool(&mut self.lits, value, "ExprArena literals");
        self.add_expr(ExprNode::Lit(idx))
    }
    /// Inserts a binary operation node.
    pub fn binary(&mut self, op: BinaryOp, lhs: ExprId, rhs: ExprId) -> ExprId {
        self.add_expr(ExprNode::Binary(op, lhs, rhs))
    }
    /// Inserts a unary operation node.
    pub fn unary(&mut self, op: UnaryOp, arg: ExprId) -> ExprId {
        self.add_expr(ExprNode::Unary(op, arg))
    }
    /// Inserts a range `BETWEEN` node.
    pub fn between(
        &mut self,
        arg: ExprId,
        lo: ExprId,
        hi: ExprId,
        lo_inclusive: bool,
        hi_inclusive: bool,
    ) -> ExprId {
        self.add_expr(ExprNode::Between(arg, lo, hi, lo_inclusive, hi_inclusive))
    }
    /// Inserts an `IN (...)` list membership node.
    pub fn in_list(&mut self, arg: ExprId, items: &[ExprId]) -> ExprId {
        let (s, n) = Self::extend_pool(&mut self.arg_pool, items, "ExprArena arg_pool");
        self.add_expr(ExprNode::InList(arg, s, n))
    }
    /// Inserts an explicit cast node.
    pub fn cast(&mut self, arg: ExprId, to: LogicalType) -> ExprId {
        let ti = Self::push_pool(&mut self.types, to, "ExprArena types");
        self.add_expr(ExprNode::Cast(arg, ti))
    }
    /// Inserts a `TRY_CAST(arg AS to)` node (`TryCatch(Cast(arg, to), Lit(Null))`).
    pub fn try_cast(&mut self, arg: ExprId, to: LogicalType) -> ExprId {
        let (c, null) = (self.cast(arg, to), self.lit_expr(ScalarValue::Null));
        self.add_expr(ExprNode::TryCatch(c, null))
    }
    /// Inserts a scoped `TryCatch(body, fallback)` node.
    pub fn try_catch(&mut self, body: ExprId, fallback: ExprId) -> ExprId {
        self.add_expr(ExprNode::TryCatch(body, fallback))
    }
    /// Inserts a built-in function call node.
    pub fn call(&mut self, builtin: BuiltinId, args: &[ExprId]) -> ExprId {
        let (s, n) = Self::extend_pool(&mut self.arg_pool, args, "ExprArena arg_pool");
        self.add_expr(ExprNode::Call(builtin, s, n))
    }
    /// Inserts a [`ExprNode::PathGet`] field traversal node from interned [`SymId`]s.
    pub fn path_get(&mut self, base: ExprId, path: &[SymId]) -> ExprId {
        let (s, n) = Self::extend_pool(&mut self.sym_pool, path, "ExprArena sym_pool");
        self.add_expr(ExprNode::PathGet(base, s, n))
    }
    /// Inserts a searched `CASE WHEN ... THEN ... ELSE ... END` node.
    pub fn case_expr(
        &mut self,
        when_then: &[(ExprId, ExprId)],
        else_expr: Option<ExprId>,
    ) -> ExprId {
        let start = u32::try_from(self.arg_pool.len()).expect("ExprArena arg_pool");
        for &(c, v) in when_then {
            self.arg_pool.extend_from_slice(&[c, v]);
        }
        self.add_expr(ExprNode::Case(start, when_then.len() as u32, else_expr))
    }
    /// Inserts an `IS [NOT] DISTINCT FROM` comparison node.
    pub fn is_distinct_from(&mut self, lhs: ExprId, rhs: ExprId, negated: bool) -> ExprId {
        self.add_expr(ExprNode::IsDistinctFrom(lhs, rhs, negated))
    }
    /// Inserts a [`FrameInterval`] literal node.
    pub fn interval_expr(&mut self, interval: FrameInterval) -> ExprId {
        let idx = Self::push_pool(&mut self.intervals, interval, "ExprArena intervals");
        self.add_expr(ExprNode::Interval(idx))
    }
    /// Inserts a `$param` parameter reference node.
    pub fn param_expr(&mut self, name: &str) -> ExprId {
        let idx = Self::intern_str(&mut self.params, name, "params");
        self.add_expr(ExprNode::Param(idx))
    }
    /// Inserts a correlated outer-scope column reference node.
    pub fn outer_col(&mut self, depth: u32, col: ColId) -> ExprId {
        self.add_expr(ExprNode::OuterCol(depth, col))
    }
    /// Inserts a logical subquery expression node.
    pub fn subquery_expr(&mut self, sub: SubqueryExpr) -> ExprId {
        let idx = Self::push_pool(&mut self.subqueries, sub, "ExprArena subqueries");
        self.add_expr(ExprNode::Subquery(idx))
    }
    /// Invokes `f` on every direct child [`ExprId`] of `id`.
    pub fn for_each_child(&self, id: ExprId, mut f: impl FnMut(ExprId)) {
        let Some(node) = self.node(id) else { return };
        match node {
            ExprNode::Binary(_, l, r)
            | ExprNode::TryCatch(l, r)
            | ExprNode::IsDistinctFrom(l, r, _) => {
                f(l);
                f(r);
            }
            ExprNode::Unary(_, a) | ExprNode::Cast(a, _) | ExprNode::PathGet(a, _, _) => f(a),
            ExprNode::Between(a, l, h, _, _) => {
                f(a);
                f(l);
                f(h);
            }
            ExprNode::InList(a, s, n) => {
                f(a);
                for &x in self.args(s, n) {
                    f(x);
                }
            }
            ExprNode::Call(_, s, n) => {
                for &x in self.args(s, n) {
                    f(x);
                }
            }
            ExprNode::Case(s, n, el) => {
                for &x in self.args(s, n * 2) {
                    f(x);
                }
                if let Some(e) = el {
                    f(e);
                }
            }
            ExprNode::Subquery(idx) => {
                if let Some(expr) = self.subquery(idx).and_then(|s| s.kind.child_expr()) {
                    f(expr);
                }
            }
            _ => {}
        }
    }

    fn rebuild_with_children(&mut self, node: ExprNode, ch: &[ExprId]) -> ExprId {
        match node {
            ExprNode::Binary(op, ..) => self.binary(op, ch[0], ch[1]),
            ExprNode::Unary(op, _) => self.unary(op, ch[0]),
            ExprNode::Between(_, _, _, li, hi) => self.between(ch[0], ch[1], ch[2], li, hi),
            ExprNode::InList(..) => self.in_list(ch[0], &ch[1..]),
            ExprNode::Cast(_, ti) => self.add_expr(ExprNode::Cast(ch[0], ti)),
            ExprNode::TryCatch(..) => self.try_catch(ch[0], ch[1]),
            ExprNode::Call(bi, ..) => self.call(bi, ch),
            ExprNode::PathGet(_, s, n) => self.add_expr(ExprNode::PathGet(ch[0], s, n)),
            ExprNode::Case(_, _, el) => {
                let (pairs, nel) = if el.is_some() {
                    let (&last, rest) = ch.split_last().unwrap();
                    (rest, Some(last))
                } else {
                    (ch, None)
                };
                let (s, len) = Self::extend_pool(&mut self.arg_pool, pairs, "ExprArena arg_pool");
                self.add_expr(ExprNode::Case(s, len / 2, nel))
            }
            ExprNode::IsDistinctFrom(_, _, neg) => self.is_distinct_from(ch[0], ch[1], neg),
            ExprNode::Subquery(idx) => {
                let Some(sub) = self.subquery(idx).cloned() else {
                    return self.lit_expr(ScalarValue::Null);
                };
                let kind = sub.kind.with_child_expr(ch[0]);
                self.subquery_expr(SubqueryExpr { kind, ..sub })
            }
            other => self.add_expr(other),
        }
    }

    /// Visits every [`ExprId`] in the subtree rooted at `root` in preorder.
    pub fn visit_expr(&self, root: ExprId, f: &mut impl FnMut(ExprId, ExprNode)) {
        let Some(node) = self.node(root) else { return };
        f(root, node);
        self.for_each_child(root, |c| self.visit_expr(c, f));
    }

    /// Rewrites every [`ExprNode::Col`] inside `id` using `f`.
    pub fn remap_cols(&mut self, id: ExprId, mut f: impl FnMut(usize) -> usize) -> ExprId {
        self.rewrite_expr(id, &mut |a, _, n| match n {
            ExprNode::Col(ColId(c)) => {
                let nc = f(c as usize) as u32;
                (nc != c).then(|| a.col(ColId(nc)))
            }
            _ => None,
        })
    }

    /// Splits top-level `AND` conjuncts of `id` into `out`.
    pub fn split_and(&self, id: ExprId, out: &mut Vec<ExprId>) {
        if let Some(ExprNode::Binary(BinaryOp::And, l, r)) = self.node(id) {
            self.split_and(l, out);
            self.split_and(r, out);
        } else {
            out.push(id);
        }
    }

    /// Splits top-level `AND` conjuncts of `root` into pushable [`ScanPredicate`]s and an optional
    /// residual [`ExprId`].
    pub fn extract_scan_predicates_arena(
        &mut self,
        root: ExprId,
        schema: Option<&[LogicalType]>,
        dialect: EvalDialect,
    ) -> (Vec<ScanPredicate>, Option<ExprId>) {
        let mut conjuncts = Vec::new();
        self.split_and(root, &mut conjuncts);
        let (mut pushed, mut residual) = (Vec::new(), None);
        for cid in conjuncts {
            let pred = try_lower_arena_conjunct(self, cid).and_then(|p| match schema {
                Some(cols) => validate_pred_for_col(p, |c| cols.get(c), dialect),
                None => predicate_safe_for_dialect(&p.op, dialect).then_some(p),
            });
            if let Some(p) = pred {
                pushed.push(p);
            } else {
                residual = Some(match residual {
                    None => cid,
                    Some(prev) => self.binary(BinaryOp::And, prev, cid),
                });
            }
        }
        (pushed, residual)
    }

    /// Rewrites an expression subtree bottom-up, invoking `f` on every node first.
    #[inline]
    pub fn rewrite_expr(
        &mut self,
        id: ExprId,
        f: &mut impl FnMut(&mut Self, ExprId, ExprNode) -> Option<ExprId>,
    ) -> ExprId {
        self.rewrite_expr_dyn(id, f)
    }

    #[inline(never)]
    fn rewrite_expr_dyn(
        &mut self,
        id: ExprId,
        f: &mut dyn FnMut(&mut Self, ExprId, ExprNode) -> Option<ExprId>,
    ) -> ExprId {
        let Some(node) = self.node(id) else { return id };
        if let Some(rep) = f(self, id, node) {
            return rep;
        }
        let mut children = Vec::new();
        self.for_each_child(id, |c| children.push(c));
        if children.is_empty() {
            return id;
        }
        let mut changed = false;
        for c in &mut children {
            let nc = self.rewrite_expr_dyn(*c, f);
            changed |= nc != *c;
            *c = nc;
        }
        if changed {
            self.rebuild_with_children(node, &children)
        } else {
            id
        }
    }

    /// Clones the subtree rooted at `root` from `src` into `self`, remapping columns via `map_col`.
    pub fn import_subtree(
        &mut self,
        src: &ExprArena,
        root: ExprId,
        map_col: &mut dyn FnMut(ColId) -> ColId,
    ) -> ExprId {
        let Some(node) = src.node(root) else {
            return self.lit_expr(ScalarValue::Null);
        };
        match node {
            ExprNode::Col(c) => self.col(map_col(c)),
            ExprNode::Lit(i) => self.lit_expr(src.lit(i).cloned().unwrap_or(ScalarValue::Null)),
            ExprNode::Interval(i) => self.interval_expr(src.interval(i).unwrap_or_default()),
            ExprNode::Param(i) => self.param_expr(src.param_name(i).unwrap_or("")),
            ExprNode::OuterCol(d, c) => self.outer_col(d, c),
            ExprNode::Cast(a, ti) => {
                let na = self.import_subtree(src, a, map_col);
                self.cast(
                    na,
                    src.logical_type(ti).cloned().unwrap_or(LogicalType::Null),
                )
            }
            ExprNode::PathGet(b, s, n) => {
                let nb = self.import_subtree(src, b, map_col);
                let syms: Vec<_> = src
                    .path(s, n)
                    .iter()
                    .map(|&sym| self.intern_sym(src.sym(sym).unwrap_or("")))
                    .collect();
                self.path_get(nb, &syms)
            }
            ExprNode::Subquery(i) => match src.subquery(i).cloned() {
                Some(sub) => {
                    let kind = match sub.kind.child_expr() {
                        Some(e) => sub
                            .kind
                            .with_child_expr(self.import_subtree(src, e, map_col)),
                        None => sub.kind,
                    };
                    self.subquery_expr(SubqueryExpr { kind, ..sub })
                }
                None => self.lit_expr(ScalarValue::Null),
            },
            _ => {
                let mut children = Vec::new();
                src.for_each_child(root, |c| children.push(c));
                for c in &mut children {
                    *c = self.import_subtree(src, *c, map_col);
                }
                self.rebuild_with_children(node, &children)
            }
        }
    }

    fn next_postorder(
        &self,
        stack: &mut Vec<(ExprId, bool)>,
        is_done: impl Fn(ExprId) -> bool,
    ) -> Option<ExprId> {
        while let Some((eid, expanded)) = stack.pop() {
            if is_done(eid) {
                continue;
            }
            if expanded {
                return Some(eid);
            }
            stack.push((eid, true));
            self.for_each_child(eid, |c| {
                if !is_done(c) {
                    stack.push((c, false));
                }
            });
        }
        None
    }

    /// Single-node static type inference given already-resolved child types via `get_child`.
    fn infer_expr_node_with(
        &self,
        expr: ExprId,
        input_schema: &[LogicalType],
        dialect: EvalDialect,
        get_child: &mut dyn FnMut(ExprId) -> Result<ExprTypeInfo, ExprTypeError>,
        hooks: &mut TypeHooks<'_>,
    ) -> Result<ExprTypeInfo, ExprTypeError> {
        use LogicalType as T;
        let node = self
            .node(expr)
            .ok_or(ExprTypeError::InvalidPlan("ExprId out of bounds"))?;
        let (may_abs, is_sq) = (dialect != EvalDialect::Sql3vl, dialect == EvalDialect::Sq);
        let bool_info = |n: bool, a: bool| {
            Ok(ExprTypeInfo::new(
                T::Bool,
                dialect != EvalDialect::Jq2vl && n,
                is_sq && a,
            ))
        };
        match node {
            ExprNode::Col(ColId(c)) => {
                let idx = c as usize;
                let ty = input_schema
                    .get(idx)
                    .cloned()
                    .ok_or(ExprTypeError::ColumnOutOfBounds(idx, input_schema.len()))?;
                Ok(ExprTypeInfo::new(ty, true, may_abs))
            }
            ExprNode::Lit(i) => {
                let v = self
                    .lit(i)
                    .ok_or(ExprTypeError::InvalidPlan("literal index out of bounds"))?;
                Ok(ExprTypeInfo::new(
                    v.logical_type(),
                    v.is_null(),
                    v.is_absent(),
                ))
            }
            ExprNode::Cast(arg, ti) => {
                let a = get_child(arg)?;
                let ty = self
                    .logical_type(ti)
                    .cloned()
                    .ok_or(ExprTypeError::InvalidPlan("type index out of bounds"))?;
                Ok(ExprTypeInfo::new(ty, a.nullable, a.can_absent))
            }
            ExprNode::Between(arg, lo, hi, _, _) => {
                let (n, ab) = fold_child_flags([arg, lo, hi].into_iter(), get_child)?;
                bool_info(n, ab)
            }
            ExprNode::InList(arg, s, len) => {
                let ids = core::iter::once(arg).chain(self.args(s, len).iter().copied());
                let (n, ab) = fold_child_flags(ids, get_child)?;
                bool_info(n, ab)
            }
            ExprNode::Unary(op, arg) => {
                let a = get_child(arg)?;
                match op {
                    UnaryOp::IsNull | UnaryOp::IsNotNull | UnaryOp::IsPresent => {
                        Ok(ExprTypeInfo::new(T::Bool, false, false))
                    }
                    UnaryOp::Not => Ok(ExprTypeInfo::new(
                        T::Bool,
                        dialect == EvalDialect::Sql3vl && a.nullable,
                        false,
                    )),
                    UnaryOp::Neg => {
                        let ty = match a.ty.unwrap_dict() {
                            T::UInt64 => T::Decimal {
                                precision: 38,
                                scale: 0,
                            },
                            other => other.clone(),
                        };
                        Ok(ExprTypeInfo::new(ty, a.nullable, a.can_absent))
                    }
                }
            }
            ExprNode::TryCatch(body, fallback) => {
                let ft = get_child(fallback)?;
                match get_child(body) {
                    Ok(bt) => {
                        let ty = if bt.ty == ft.ty {
                            bt.ty
                        } else if matches!(bt.ty, T::Null) {
                            ft.ty
                        } else {
                            T::Variant
                        };
                        Ok(ExprTypeInfo::new(
                            ty,
                            bt.nullable || ft.nullable,
                            bt.can_absent || ft.can_absent,
                        ))
                    }
                    Err(ExprTypeError::TypeMismatch(_)) => Ok(ft),
                    Err(e) => Err(e),
                }
            }
            ExprNode::Call(bi, s, n) => {
                let args = self.args(s, n);
                let (mut tys, mut any_n, mut any_a, mut all_na) =
                    (Vec::with_capacity(args.len()), false, false, true);
                for &a in args {
                    let info = get_child(a)?;
                    (any_n, any_a, all_na) = (
                        any_n | info.nullable,
                        any_a | info.can_absent,
                        all_na & (info.nullable || info.can_absent),
                    );
                    tys.push(info.ty);
                }
                let ty = (hooks.on_call)(bi, &tys, args)?;
                let (nl, ab) = match bi {
                    BuiltinId::Coalesce | BuiltinId::IfNull => (
                        args.is_empty() || (all_na && any_n),
                        !args.is_empty() && all_na && any_a,
                    ),
                    BuiltinId::Pi | BuiltinId::TypeOf => (false, false),
                    _ => (true, may_abs && any_a),
                };
                Ok(ExprTypeInfo::new(ty, nl, ab))
            }
            ExprNode::Case(s, pairs, el) => {
                let mut tys = Vec::with_capacity(pairs as usize + 1);
                let (mut nl, mut ab) = (el.is_none(), false);
                for eid in self
                    .args(s, pairs * 2)
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .map(|c| c[1])
                    .chain(el)
                {
                    let vi = get_child(eid)?;
                    (nl, ab) = (nl | vi.nullable, ab | vi.can_absent);
                    tys.push(vi.ty);
                }
                Ok(ExprTypeInfo::new((hooks.on_case)(&tys), nl, ab))
            }
            ExprNode::IsDistinctFrom(..) => Ok(ExprTypeInfo::new(T::Bool, false, false)),
            ExprNode::Interval(_) => Ok(ExprTypeInfo::new(T::Null, false, false)),
            ExprNode::Param(_) => Ok(ExprTypeInfo::new(T::Null, true, false)),
            ExprNode::OuterCol(..) | ExprNode::Subquery(_) => {
                Ok(ExprTypeInfo::new(T::Variant, true, may_abs))
            }
            ExprNode::PathGet(base, s, n) => {
                let mut cur = get_child(base)?.ty.unwrap_dict().clone();
                for &sym in self.path(s, n) {
                    let name = self
                        .sym(sym)
                        .ok_or(ExprTypeError::InvalidPlan("SymId out of bounds"))?;
                    cur = match cur {
                        T::Struct(fs) => fs
                            .iter()
                            .find(|(k, _)| k.as_ref() == name)
                            .map_or(T::Null, |(_, t)| t.clone()),
                        T::Variant | T::Null => return Ok(ExprTypeInfo::new(cur, true, may_abs)),
                        _ => {
                            return Err(ExprTypeError::TypeMismatch(
                                "PathGet requires Struct or Variant",
                            ));
                        }
                    };
                }
                Ok(ExprTypeInfo::new(cur, true, may_abs))
            }
            ExprNode::Binary(op, lhs, rhs) => {
                let (li, ri) = (get_child(lhs)?, get_child(rhs)?);
                let (nl, ab) = (li.nullable || ri.nullable, li.can_absent || ri.can_absent);
                if matches!(op, BinaryOp::And | BinaryOp::Or | BinaryOp::RegexMatch) {
                    return Ok(ExprTypeInfo::new(
                        T::Bool,
                        dialect == EvalDialect::Sql3vl && nl,
                        is_sq && ab,
                    ));
                }
                if op.to_cmp_op().is_some() {
                    return bool_info(nl, ab);
                }
                let (lt, rt) = (li.ty.unwrap_dict(), ri.ty.unwrap_dict());
                let ty = if matches!(lt, T::Null) || matches!(rt, T::Null) {
                    T::Null
                } else if matches!(lt, T::Variant) || matches!(rt, T::Variant) {
                    T::Variant
                } else if matches!(op, BinaryOp::Add) && matches!((lt, rt), (T::Utf8, T::Utf8)) {
                    T::Utf8
                } else if let Some((precision, scale)) = (hooks.on_decimal_binop)(op, lt, rt) {
                    T::Decimal { precision, scale }
                } else {
                    let rank = |t: &T| match t {
                        T::Int32
                        | T::Decimal {
                            precision: 0..=9, ..
                        } => Some(0u8),
                        T::Int64
                        | T::Decimal {
                            precision: 10..=18, ..
                        } => Some(1),
                        T::UInt64 => Some(2),
                        T::Decimal { .. } => Some(3),
                        T::Float64 => Some(4),
                        _ => None,
                    };
                    let (Some(lr), Some(rr)) = (rank(lt), rank(rt)) else {
                        return Err(ExprTypeError::TypeMismatch(
                            "arithmetic expression requires numeric operands",
                        ));
                    };
                    if dialect == EvalDialect::Jq2vl && op == BinaryOp::Div {
                        T::Float64
                    } else {
                        match lr.max(rr) {
                            4 => T::Float64,
                            2 if lr == 2 && rr == 2 => T::UInt64,
                            2 | 3 => T::Decimal {
                                precision: 38,
                                scale: 0,
                            },
                            1 => T::Int64,
                            _ => T::Int32,
                        }
                    }
                };
                Ok(ExprTypeInfo::new(ty, nl, ab))
            }
        }
    }

    /// Strict static type and nullability inference for `expr` against `input_schema` and
    /// `dialect`, delegating builtin, `CASE`, and decimal-arithmetic rules to caller hooks.
    /// Runs iteratively with memoization so deep trees and shared DAGs are `O(N)` with no call
    /// stack growth.
    pub(crate) fn infer_expr_type_with(
        &self,
        expr: ExprId,
        input_schema: &[LogicalType],
        dialect: EvalDialect,
        on_call: &mut impl FnMut(
            BuiltinId,
            &[LogicalType],
            &[ExprId],
        ) -> Result<LogicalType, ExprTypeError>,
        on_case: &mut impl FnMut(&[LogicalType]) -> LogicalType,
        on_decimal_binop: &mut impl FnMut(BinaryOp, &LogicalType, &LogicalType) -> Option<(u8, i8)>,
    ) -> Result<ExprTypeInfo, ExprTypeError> {
        let mut memo: alloc::collections::BTreeMap<ExprId, Result<ExprTypeInfo, ExprTypeError>> =
            alloc::collections::BTreeMap::new();
        let mut stack = alloc::vec![(expr, false)];
        let mut hooks = TypeHooks {
            on_call,
            on_case,
            on_decimal_binop,
        };
        while let Some(eid) = self.next_postorder(&mut stack, |id| memo.contains_key(&id)) {
            let res = self.infer_expr_node_with(
                eid,
                input_schema,
                dialect,
                &mut |c| {
                    memo.get(&c)
                        .cloned()
                        .unwrap_or(Err(ExprTypeError::InvalidPlan("ExprId out of bounds")))
                },
                &mut hooks,
            );
            memo.insert(eid, res);
        }
        memo.remove(&expr)
            .unwrap_or(Err(ExprTypeError::InvalidPlan("ExprId out of bounds")))
    }

    /// Populates `self.expr_types` for every expression reachable from `roots` under one
    /// `(input_schema, dialect)` in a single `O(N)` iterative post-order pass.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn typecheck_exprs_with(
        &mut self,
        roots: &[ExprId],
        input_schema: &[LogicalType],
        dialect: EvalDialect,
        visited_gen: &mut Vec<u32>,
        epoch: u32,
        stack: &mut Vec<(ExprId, bool)>,
        on_call: &mut impl FnMut(
            &Self,
            BuiltinId,
            &[LogicalType],
            &[ExprId],
        ) -> Result<LogicalType, ExprTypeError>,
        on_case: &mut impl FnMut(&[LogicalType]) -> LogicalType,
        on_decimal_binop: &mut impl FnMut(BinaryOp, &LogicalType, &LogicalType) -> Option<(u8, i8)>,
    ) {
        if visited_gen.len() < self.nodes.len() {
            visited_gen.resize(self.nodes.len(), 0);
        }
        let fallback =
            ExprTypeInfo::new(LogicalType::Variant, true, dialect != EvalDialect::Sql3vl);
        let mut errors: alloc::collections::BTreeMap<ExprId, ExprTypeError> =
            alloc::collections::BTreeMap::new();
        for &root in roots {
            if visited_gen.get(root.0 as usize).copied() == Some(epoch) {
                continue;
            }
            stack.clear();
            stack.push((root, false));
            while let Some(eid) = self.next_postorder(stack, |id| {
                visited_gen.get(id.0 as usize).copied() == Some(epoch)
            }) {
                if let Some(slot) = visited_gen.get_mut(eid.0 as usize) {
                    *slot = epoch;
                }
                let mut call_hook =
                    |bi, arg_tys: &[LogicalType], args: &[ExprId]| on_call(self, bi, arg_tys, args);
                let mut hooks = TypeHooks {
                    on_call: &mut call_hook,
                    on_case,
                    on_decimal_binop,
                };
                let res = self.infer_expr_node_with(
                    eid,
                    input_schema,
                    dialect,
                    &mut |c| {
                        if let Some(err) = errors.get(&c) {
                            return Err(err.clone());
                        }
                        Ok(self
                            .expr_type(c)
                            .cloned()
                            .unwrap_or_else(|| fallback.clone()))
                    },
                    &mut hooks,
                );
                let info = res.unwrap_or_else(|err| {
                    errors.insert(eid, err);
                    fallback.clone()
                });
                self.set_expr_type(eid, info);
            }
        }
    }

    /// Best-effort static type inference falling back to [`LogicalType::Variant`] for unresolved
    /// or polymorphic expressions.
    #[must_use]
    pub(crate) fn infer_expr_type(
        &self,
        expr: ExprId,
        input_schema: &[LogicalType],
        dialect: EvalDialect,
    ) -> ExprTypeInfo {
        self.infer_expr_type_with(
            expr,
            input_schema,
            dialect,
            &mut |bi, arg_tys, arg_ids| Ok(bi.infer_return_type(arg_tys, self, arg_ids)),
            &mut |tys| {
                tys.iter()
                    .fold(LogicalType::Null, |acc, t| unify_logical_types(&acc, t))
            },
            &mut |_, _, _| None,
        )
        .unwrap_or_else(|_| {
            ExprTypeInfo::new(LogicalType::Variant, true, dialect != EvalDialect::Sql3vl)
        })
    }
}

type ExprCallHook<'a> =
    dyn FnMut(BuiltinId, &[LogicalType], &[ExprId]) -> Result<LogicalType, ExprTypeError> + 'a;
type DecimalBinopHook<'a> =
    dyn FnMut(BinaryOp, &LogicalType, &LogicalType) -> Option<(u8, i8)> + 'a;

struct TypeHooks<'a> {
    on_call: &'a mut ExprCallHook<'a>,
    on_case: &'a mut dyn FnMut(&[LogicalType]) -> LogicalType,
    on_decimal_binop: &'a mut DecimalBinopHook<'a>,
}

fn fold_child_flags(
    ids: impl Iterator<Item = ExprId>,
    get_child: &mut dyn FnMut(ExprId) -> Result<ExprTypeInfo, ExprTypeError>,
) -> Result<(bool, bool), ExprTypeError> {
    let (mut n, mut ab) = (false, false);
    for cid in ids {
        let info = get_child(cid)?;
        (n, ab) = (n | info.nullable, ab | info.can_absent);
    }
    Ok((n, ab))
}

/// Lowers a single non-`And` arena conjunct targeting an arbitrary caller-extracted target `T`
/// (e.g., a bare [`ColId`] or a `(col, path)` pair for cross-embed pushdown).
pub(crate) fn try_lower_arena_conjunct_target<T: PartialEq>(
    arena: &ExprArena,
    id: ExprId,
    target_of: &impl Fn(&ExprArena, ExprId) -> Option<T>,
) -> Option<(T, PredicateOp)> {
    match arena.node(id)? {
        ExprNode::Binary(BinaryOp::Or, lhs, rhs) => {
            let (mut branches, mut target, mut stack) = (Vec::new(), None, alloc::vec![rhs, lhs]);
            while let Some(cur) = stack.pop() {
                if let Some(ExprNode::Binary(BinaryOp::Or, l, r)) = arena.node(cur) {
                    stack.extend_from_slice(&[r, l]);
                    continue;
                }
                let (t, op) = try_lower_arena_conjunct_target(arena, cur, target_of)?;
                if matches!(op, PredicateOp::IsNull | PredicateOp::Or(_))
                    || target.as_ref().is_some_and(|prev| prev != &t)
                {
                    return None;
                }
                target = Some(t);
                branches.push(op);
            }
            Some((target?, PredicateOp::Or(branches)))
        }
        ExprNode::Binary(op, lhs, rhs) => {
            if let (Some(t), Some(v)) = (target_of(arena, lhs), arena.lit_of(rhs)) {
                Some((t, PredicateOp::Cmp(op.to_cmp_op()?, v.clone())))
            } else if let (Some(v), Some(t)) = (arena.lit_of(lhs), target_of(arena, rhs)) {
                Some((t, PredicateOp::Cmp(op.flip_cmp()?, v.clone())))
            } else {
                None
            }
        }
        ExprNode::Call(bi @ (BuiltinId::StartsWith | BuiltinId::Like), s, 2) => {
            let args = arena.args(s, 2);
            let t = target_of(arena, args[0])?;
            let ScalarValue::Utf8(pat) = arena.lit_of(args[1])? else {
                return None;
            };
            let pfx = if bi == BuiltinId::StartsWith {
                pat.as_str()
            } else {
                pat.strip_suffix('%').filter(|p| !p.contains(['%', '_']))?
            };
            Some((t, PredicateOp::Prefix(String::from(pfx))))
        }
        ExprNode::Between(arg, lo, hi, lo_inclusive, hi_inclusive) => Some((
            target_of(arena, arg)?,
            PredicateOp::Between {
                lo: arena.lit_of(lo)?.clone(),
                hi: arena.lit_of(hi)?.clone(),
                lo_inclusive,
                hi_inclusive,
            },
        )),
        ExprNode::InList(arg, s, n) => {
            let t = target_of(arena, arg)?;
            let vals = arena
                .args(s, n)
                .iter()
                .map(|&item| arena.lit_of(item).cloned())
                .collect::<Option<Vec<_>>>()?;
            Some((t, PredicateOp::InList(vals)))
        }
        ExprNode::Unary(op @ (UnaryOp::IsNull | UnaryOp::IsNotNull), arg) => Some((
            target_of(arena, arg)?,
            if op == UnaryOp::IsNull {
                PredicateOp::IsNull
            } else {
                PredicateOp::IsNotNull
            },
        )),
        _ => None,
    }
}

/// Attempts to lower a single non-`And` arena conjunct into a [`ScanPredicate`].
fn try_lower_arena_conjunct(arena: &ExprArena, id: ExprId) -> Option<ScanPredicate> {
    let (col, op) = try_lower_arena_conjunct_target(arena, id, &|a, e| a.col_of(e))?;
    Some(ScanPredicate {
        col: col.0 as usize,
        op,
    })
}

/// Returns `true` if `scalar` can be handled natively by SQL 3VL [`ScanPredicate`] evaluation
/// against a column of `logical_type` without cross-family coercion.
fn predicate_scalar_compatible(logical_type: &LogicalType, scalar: &ScalarValue) -> bool {
    use LogicalType as T;
    use ScalarValue as S;
    if scalar.is_absent() {
        return false;
    }
    if scalar.is_null() {
        return true;
    }
    match logical_type.unwrap_dict() {
        T::Bool => matches!(scalar, S::Bool(_)),
        T::Int32 | T::Date32 | T::Int64 | T::UInt64 | T::Timestamp64 { .. } => matches!(
            scalar,
            S::Int32(_)
                | S::Int64(_)
                | S::UInt64(_)
                | S::Int128(_)
                | S::Date32(_)
                | S::Timestamp64 { .. }
                | S::Decimal128 { scale: 0, .. }
        ),
        T::Decimal { scale: cs, .. } => match scalar {
            S::Decimal128 { scale, .. } => *scale == *cs,
            S::Int32(_) | S::Int64(_) | S::UInt64(_) | S::Int128(_) => *cs == 0,
            _ => false,
        },
        T::Float64 => matches!(
            scalar,
            S::Float64(_) | S::Int32(_) | S::Int64(_) | S::UInt64(_)
        ),
        T::Utf8 => matches!(scalar, S::Utf8(_)),
        T::Binary => matches!(scalar, S::Binary(_)),
        T::Null => true,
        T::Dict { .. } | T::Variant | T::Struct(_) | T::List(_) => false,
    }
}

/// Returns `true` if `op` has identical semantics under `dialect` and SQL 3VL scan-predicate
/// evaluation (in particular, never matching `NULL` rows under `dialect` when SQL 3VL drops them).
fn predicate_safe_for_dialect(op: &PredicateOp, dialect: EvalDialect) -> bool {
    use EvalDialect as D;
    use PredicateOp as P;
    match op {
        P::IsNull => dialect != D::Sq,
        P::IsNotNull => true,
        P::Cmp(cmp, val) => match dialect {
            D::Sql3vl => !val.is_absent(),
            D::Sq => !val.is_null_or_absent() && *cmp == CmpOp::Eq,
            D::Jq2vl => {
                !val.is_null_or_absent() && matches!(cmp, CmpOp::Eq | CmpOp::Gt | CmpOp::Ge)
            }
        },
        P::Between { lo, hi, .. } => match dialect {
            D::Sql3vl => !lo.is_absent() && !hi.is_absent(),
            D::Sq => false,
            D::Jq2vl => !lo.is_null_or_absent() && !hi.is_null_or_absent(),
        },
        P::InList(vals) => match dialect {
            D::Sql3vl => vals.iter().all(|v| !v.is_absent()),
            D::Sq => false,
            D::Jq2vl => vals.iter().all(|v| !v.is_null_or_absent()),
        },
        P::Prefix(_) => dialect != D::Sq,
        P::Or(ops) => !ops.is_empty() && ops.iter().all(|s| predicate_safe_for_dialect(s, dialect)),
    }
}

pub(crate) fn predicate_op_compatible(
    col_ty: &LogicalType,
    op: &PredicateOp,
    inside_or: bool,
) -> bool {
    use PredicateOp as P;
    match op {
        P::IsNull => !inside_or,
        P::IsNotNull => true,
        P::Cmp(cmp, val) => {
            !(inside_or
                && col_ty.unwrap_dict() == &LogicalType::Float64
                && matches!(cmp, CmpOp::Ne | CmpOp::Gt | CmpOp::Ge))
                && predicate_scalar_compatible(col_ty, val)
        }
        P::Between { lo, hi, .. } => {
            predicate_scalar_compatible(col_ty, lo) && predicate_scalar_compatible(col_ty, hi)
        }
        P::InList(vals) => vals.iter().all(|v| predicate_scalar_compatible(col_ty, v)),
        P::Prefix(_) => matches!(col_ty.unwrap_dict(), LogicalType::Utf8),
        P::Or(ops) => {
            !ops.is_empty() && ops.iter().all(|s| predicate_op_compatible(col_ty, s, true))
        }
    }
}

fn validate_pred_for_col<'a>(
    pred: ScanPredicate,
    col_type: impl Fn(usize) -> Option<&'a LogicalType>,
    dialect: EvalDialect,
) -> Option<ScanPredicate> {
    if !predicate_safe_for_dialect(&pred.op, dialect) {
        return None;
    }
    let col_ty = col_type(pred.col)?;
    predicate_op_compatible(col_ty, &pred.op, false).then_some(pred)
}

/// Lowers a single non-`And` arena conjunct into a [`ScanPredicate`] validated against a
/// column-type lookup `col_type` and `dialect`.
pub(crate) fn try_lower_arena_conjunct_with<'a>(
    arena: &ExprArena,
    id: ExprId,
    col_type: impl Fn(usize) -> Option<&'a LogicalType>,
    dialect: EvalDialect,
) -> Option<ScanPredicate> {
    validate_pred_for_col(try_lower_arena_conjunct(arena, id)?, col_type, dialect)
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::string::String;
    use alloc::vec;

    #[test]
    fn extract_splits_all_pushable_forms_and_preserves_residuals() {
        let mut a = ExprArena::new();
        let [c0, c1, c2, c3, c4, c5] = [0, 1, 2, 3, 4, 5].map(|i| a.col(ColId(i)));
        let (l10, l5) = (
            a.lit_expr(ScalarValue::Int64(10)),
            a.lit_expr(ScalarValue::Int64(5)),
        );
        let (f1, f9) = (
            a.lit_expr(ScalarValue::Float64(1.0)),
            a.lit_expr(ScalarValue::Float64(9.0)),
        );
        let (sa, sb) = (
            a.lit_expr(ScalarValue::Utf8("a".into())),
            a.lit_expr(ScalarValue::Utf8("b".into())),
        );
        let res_gt = a.binary(BinaryOp::Gt, c0, c1);
        let e = [
            a.binary(BinaryOp::Ge, c0, l10),
            a.binary(BinaryOp::Lt, l5, c1),
            a.between(c2, f1, f9, true, false),
            a.in_list(c3, &[sa, sb]),
            a.unary(UnaryOp::IsNotNull, c4),
            a.unary(UnaryOp::IsNull, c5),
            res_gt,
        ]
        .into_iter()
        .reduce(|acc, rhs| a.binary(BinaryOp::And, acc, rhs))
        .unwrap();

        let (preds, residual) = a.extract_scan_predicates_arena(e, None, EvalDialect::Sql3vl);
        let sp = |col, op| ScanPredicate { col, op };
        assert_eq!(
            preds,
            vec![
                sp(0, PredicateOp::Cmp(CmpOp::Ge, ScalarValue::Int64(10))),
                sp(1, PredicateOp::Cmp(CmpOp::Gt, ScalarValue::Int64(5))), // Flipped: 5 < col1
                sp(
                    2,
                    PredicateOp::Between {
                        lo: ScalarValue::Float64(1.0),
                        hi: ScalarValue::Float64(9.0),
                        lo_inclusive: true,
                        hi_inclusive: false,
                    }
                ),
                sp(
                    3,
                    PredicateOp::InList(vec![
                        ScalarValue::Utf8("a".into()),
                        ScalarValue::Utf8("b".into()),
                    ])
                ),
                sp(4, PredicateOp::IsNotNull),
                sp(5, PredicateOp::IsNull),
            ]
        );
        assert_eq!(residual, Some(res_gt));
    }

    #[test]
    fn non_pushable_expressions_stay_residual() {
        let mut a = ExprArena::new();
        let (c0, c1) = (a.col(ColId(0)), a.col(ColId(1)));
        let l1 = a.lit_expr(ScalarValue::Int64(1));
        let l2 = a.lit_expr(ScalarValue::Int64(2));
        // Cross-column OR stays residual; same-column OR lowers into `PredicateOp::Or`.
        let eq01 = a.binary(BinaryOp::Eq, c0, l1);
        let eq12 = a.binary(BinaryOp::Eq, c1, l2);
        let cross_or = a.binary(BinaryOp::Or, eq01, eq12);
        let (preds, residual) =
            a.extract_scan_predicates_arena(cross_or, None, EvalDialect::Sql3vl);
        assert!(preds.is_empty());
        assert_eq!(residual, Some(cross_or));

        let eq02 = a.binary(BinaryOp::Eq, c0, l2);
        let same_or = a.binary(BinaryOp::Or, eq01, eq02);
        let (or_preds, or_res) =
            a.extract_scan_predicates_arena(same_or, None, EvalDialect::Sql3vl);
        assert!(or_res.is_none());
        assert_eq!(
            or_preds,
            vec![ScanPredicate {
                col: 0,
                op: PredicateOp::Or(vec![
                    PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(1)),
                    PredicateOp::Cmp(CmpOp::Eq, ScalarValue::Int64(2)),
                ]),
            }]
        );

        let dyn_in = a.in_list(c0, &[l1, c1]);
        let (preds2, residual2) =
            a.extract_scan_predicates_arena(dyn_in, None, EvalDialect::Sql3vl);
        assert!(preds2.is_empty());
        assert_eq!(residual2, Some(dyn_in));
    }

    #[test]
    fn expr_arena_interns_symbols_and_lowers_calls_and_paths() {
        let mut arena = ExprArena::new();
        let s_user = arena.intern_sym("user");
        let s_name = arena.intern_sym("name");
        assert_eq!(arena.intern_sym("user"), s_user);
        assert_eq!(arena.sym(s_user), Some("user"));
        assert_eq!(arena.sym(s_name), Some("name"));

        let base = arena.col(ColId(0));
        let path_id = arena.path_get(base, &[s_user, s_name]);
        let len_id = arena.call(BuiltinId::StrLen, &[path_id]);
        assert_eq!(arena.len(), 3);
        assert_eq!(
            arena.node(len_id),
            Some(ExprNode::Call(BuiltinId::StrLen, 0, 1))
        );
        assert_eq!(arena.args(0, 1), &[path_id]);
        assert_eq!(arena.path(0, 2), &[s_user, s_name]);
        let lower_id = arena.call(BuiltinId::Lower, &[path_id]);
        assert!(arena.node(lower_id).is_some());
    }

    #[test]
    fn sq_dialect_blocks_unsound_null_ordering_between_and_inlist_pushdown() {
        let schema = [LogicalType::Int64];
        let mut a = ExprArena::new();
        let c0 = a.col(ColId(0));
        let l1 = a.lit_expr(ScalarValue::Int64(1));
        let l2 = a.lit_expr(ScalarValue::Int64(2));
        let l5 = a.lit_expr(ScalarValue::Int64(5));
        let residual_cases = [
            a.unary(UnaryOp::IsNull, c0),
            a.binary(BinaryOp::Lt, c0, l5),
            a.binary(BinaryOp::Le, c0, l5),
            a.binary(BinaryOp::Gt, c0, l5),
            a.binary(BinaryOp::Ge, c0, l5),
            a.between(c0, l1, l5, true, true),
            a.in_list(c0, &[l1, l2]),
        ];
        for expr in residual_cases {
            let (preds, residual) =
                a.extract_scan_predicates_arena(expr, Some(&schema), EvalDialect::Sq);
            assert!(preds.is_empty(), "Sq must not push {expr:?}");
            assert!(residual.is_some());
        }
        let eq_expr = a.binary(BinaryOp::Eq, c0, l5);
        let (eq_preds, eq_res) =
            a.extract_scan_predicates_arena(eq_expr, Some(&schema), EvalDialect::Sq);
        assert_eq!(eq_preds.len(), 1);
        assert!(eq_res.is_none());
        let not_null = a.unary(UnaryOp::IsNotNull, c0);
        let (nn_preds, nn_res) =
            a.extract_scan_predicates_arena(not_null, Some(&schema), EvalDialect::Sq);
        assert_eq!(nn_preds.len(), 1);
        assert!(nn_res.is_none());
    }

    #[test]
    fn prefix_and_or_scan_predicate_extraction_and_type_inference() {
        let mut a = ExprArena::new();
        let c0 = a.col(ColId(0));
        let p_like = a.lit_expr(ScalarValue::Utf8(String::from("abc%")));
        let p_wild = a.lit_expr(ScalarValue::Utf8(String::from("a_c%")));
        let p_sw = a.lit_expr(ScalarValue::Utf8(String::from("xyz")));
        let like_ok = a.call(BuiltinId::Like, &[c0, p_like]);
        let like_bad = a.call(BuiltinId::Like, &[c0, p_wild]);
        let sw_ok = a.call(BuiltinId::StartsWith, &[c0, p_sw]);
        let both = a.binary(BinaryOp::And, like_ok, sw_ok);
        let schema = [LogicalType::Utf8];
        let (preds, res) =
            a.extract_scan_predicates_arena(both, Some(&schema), EvalDialect::Sql3vl);
        assert!(res.is_none());
        assert_eq!(
            preds,
            vec![
                ScanPredicate {
                    col: 0,
                    op: PredicateOp::Prefix(String::from("abc")),
                },
                ScanPredicate {
                    col: 0,
                    op: PredicateOp::Prefix(String::from("xyz")),
                },
            ]
        );
        let (bad_preds, bad_res) =
            a.extract_scan_predicates_arena(like_bad, Some(&schema), EvalDialect::Sql3vl);
        assert!(bad_preds.is_empty());
        assert_eq!(bad_res, Some(like_bad));

        let is_null = a.unary(UnaryOp::IsNull, c0);
        let t_null = a.infer_expr_type(is_null, &schema, EvalDialect::Sql3vl);
        assert_eq!(t_null, ExprTypeInfo::new(LogicalType::Bool, false, false));
        let t_sw = a.infer_expr_type(sw_ok, &schema, EvalDialect::Sql3vl);
        assert_eq!(t_sw.ty, LogicalType::Bool);
    }
}
