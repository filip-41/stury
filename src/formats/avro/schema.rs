//! Self-contained `no_std` JSON schema parser and Apache Avro 1.11.1 type system.
//!
//! Intentionally avoids importing `crate::formats::json` to keep intra-format dependencies
//! strictly isolated.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::{String, ToString};
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;

use crate::model::MAX_SCALAR_LEN;
use crate::model::columnar::{LogicalType, TimeUnit, TimezoneTable};

use super::AvroError;

/// Minimal JSON AST used solely for parsing `avro.schema` metadata.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum JsonVal {
    Null,
    Bool(bool),
    Num(String),
    Str(String),
    Arr(Vec<JsonVal>),
    Obj(Vec<(String, JsonVal)>),
}

impl JsonVal {
    fn as_str(&self) -> Option<&str> {
        match self {
            Self::Str(s) => Some(s.as_str()),
            _ => None,
        }
    }

    fn as_arr(&self) -> Option<&[JsonVal]> {
        match self {
            Self::Arr(a) => Some(a.as_slice()),
            _ => None,
        }
    }

    fn as_obj(&self) -> Option<&[(String, JsonVal)]> {
        match self {
            Self::Obj(o) => Some(o.as_slice()),
            _ => None,
        }
    }

    fn as_i64(&self) -> Option<i64> {
        match self {
            Self::Num(s) => s.parse::<i64>().ok(),
            _ => None,
        }
    }

    fn obj_get<'a>(obj: &'a [(String, JsonVal)], key: &str) -> Option<&'a JsonVal> {
        obj.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v)
    }
}

struct JsonParser<'a> {
    src: &'a [u8],
    pos: usize,
    nodes: usize,
    max_nodes: usize,
    max_depth: usize,
}

impl<'a> JsonParser<'a> {
    fn new(src: &'a [u8], max_depth: usize, max_nodes: usize) -> Self {
        Self {
            src,
            pos: 0,
            nodes: 0,
            max_nodes,
            max_depth,
        }
    }

    fn schema_err(&self, msg: impl Into<String>) -> AvroError {
        AvroError::Schema(msg.into())
    }

    fn bump_node(&mut self) -> Result<(), AvroError> {
        self.nodes = self.nodes.saturating_add(1);
        if self.nodes > self.max_nodes {
            return Err(self.schema_err("avro schema exceeds maximum JSON node limit"));
        }
        Ok(())
    }

    fn skip_ws(&mut self) {
        while let Some(&b) = self.src.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.src.get(self.pos).copied()
    }

    fn next_byte(&mut self) -> Result<u8, AvroError> {
        let &b = self
            .src
            .get(self.pos)
            .ok_or_else(|| self.schema_err("unexpected EOF in avro schema JSON"))?;
        self.pos += 1;
        Ok(b)
    }

    fn parse_hex4(&mut self) -> Result<u16, AvroError> {
        let b0 = self.next_byte()?;
        let b1 = self.next_byte()?;
        let b2 = self.next_byte()?;
        let b3 = self.next_byte()?;
        crate::model::decode_hex4_bytes(b0, b1, b2, b3)
            .ok_or_else(|| self.schema_err("invalid hex digit in \\u escape"))
    }

    fn parse_string(&mut self) -> Result<String, AvroError> {
        let q = self.next_byte()?;
        if q != b'"' {
            return Err(self.schema_err("expected '\"' in avro schema JSON"));
        }
        let mut out = String::new();
        let mut chunk_start = self.pos;
        loop {
            let b = self.next_byte()?;
            if b == b'"' {
                let tail = &self.src[chunk_start..self.pos - 1];
                if !tail.is_empty() {
                    let s = core::str::from_utf8(tail)
                        .map_err(|_| self.schema_err("invalid UTF-8 in avro schema string"))?;
                    out.push_str(s);
                }
                if out.len() > MAX_SCALAR_LEN {
                    return Err(AvroError::OutOfMemory);
                }
                return Ok(out);
            }
            if b < 0x20 {
                return Err(self.schema_err("unescaped control character in JSON string"));
            }
            if b == b'\\' {
                let seg = &self.src[chunk_start..self.pos - 1];
                if !seg.is_empty() {
                    let s = core::str::from_utf8(seg)
                        .map_err(|_| self.schema_err("invalid UTF-8 in avro schema string"))?;
                    out.push_str(s);
                }
                let esc = self.next_byte()?;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\x08'),
                    b'f' => out.push('\x0C'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let hi = self.parse_hex4()?;
                        if (0xD800..=0xDBFF).contains(&hi) {
                            if self.next_byte()? != b'\\' || self.next_byte()? != b'u' {
                                return Err(self.schema_err("missing low surrogate in \\u escape"));
                            }
                            let lo = self.parse_hex4()?;
                            if !(0xDC00..=0xDFFF).contains(&lo) {
                                return Err(self.schema_err("invalid low surrogate in \\u escape"));
                            }
                            let cp = 0x1_0000
                                + ((u32::from(hi - 0xD800)) << 10)
                                + u32::from(lo - 0xDC00);
                            let ch = char::from_u32(cp)
                                .ok_or_else(|| self.schema_err("invalid unicode scalar"))?;
                            out.push(ch);
                        } else if (0xDC00..=0xDFFF).contains(&hi) {
                            return Err(self.schema_err("unpaired low surrogate in \\u escape"));
                        } else {
                            let ch = char::from_u32(u32::from(hi))
                                .ok_or_else(|| self.schema_err("invalid unicode scalar"))?;
                            out.push(ch);
                        }
                    }
                    _ => return Err(self.schema_err("invalid escape sequence in JSON string")),
                }
                if out.len() > MAX_SCALAR_LEN {
                    return Err(AvroError::OutOfMemory);
                }
                chunk_start = self.pos;
            }
        }
    }

    fn parse_number(&mut self) -> Result<String, AvroError> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                    self.pos += 1;
                }
            }
            _ => return Err(self.schema_err("invalid number in avro schema JSON")),
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            let ds = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos += 1;
            }
            if self.pos == ds {
                return Err(self.schema_err("missing fractional digits in JSON number"));
            }
        }
        if self.peek().is_some_and(|b| matches!(b, b'e' | b'E')) {
            self.pos += 1;
            if self.peek().is_some_and(|b| matches!(b, b'+' | b'-')) {
                self.pos += 1;
            }
            let ds = self.pos;
            while self.peek().is_some_and(|b| b.is_ascii_digit()) {
                self.pos += 1;
            }
            if self.pos == ds {
                return Err(self.schema_err("missing exponent digits in JSON number"));
            }
        }
        let s = core::str::from_utf8(&self.src[start..self.pos])
            .map_err(|_| self.schema_err("invalid number bytes"))?;
        Ok(s.to_string())
    }

    fn expect_lit(&mut self, lit: &[u8]) -> Result<(), AvroError> {
        if self.src.get(self.pos..).is_some_and(|r| r.starts_with(lit)) {
            self.pos += lit.len();
            Ok(())
        } else {
            Err(self.schema_err("invalid literal in avro schema JSON"))
        }
    }

    fn parse_value(&mut self, depth: usize) -> Result<JsonVal, AvroError> {
        self.skip_ws();
        self.bump_node()?;
        match self.peek() {
            Some(b'n') => {
                self.expect_lit(b"null")?;
                Ok(JsonVal::Null)
            }
            Some(b't') => {
                self.expect_lit(b"true")?;
                Ok(JsonVal::Bool(true))
            }
            Some(b'f') => {
                self.expect_lit(b"false")?;
                Ok(JsonVal::Bool(false))
            }
            Some(b'"') => Ok(JsonVal::Str(self.parse_string()?)),
            Some(b'-' | b'0'..=b'9') => Ok(JsonVal::Num(self.parse_number()?)),
            Some(b'[') => {
                if depth >= self.max_depth {
                    return Err(self.schema_err("avro schema JSON exceeds maximum depth"));
                }
                self.pos += 1;
                self.skip_ws();
                let mut items = Vec::new();
                if self.peek() == Some(b']') {
                    self.pos += 1;
                    return Ok(JsonVal::Arr(items));
                }
                loop {
                    items.push(self.parse_value(depth + 1)?);
                    self.skip_ws();
                    match self.next_byte()? {
                        b',' => continue,
                        b']' => return Ok(JsonVal::Arr(items)),
                        _ => return Err(self.schema_err("expected ',' or ']' in JSON array")),
                    }
                }
            }
            Some(b'{') => {
                if depth >= self.max_depth {
                    return Err(self.schema_err("avro schema JSON exceeds maximum depth"));
                }
                self.pos += 1;
                self.skip_ws();
                let mut fields = Vec::new();
                if self.peek() == Some(b'}') {
                    self.pos += 1;
                    return Ok(JsonVal::Obj(fields));
                }
                loop {
                    self.skip_ws();
                    let key = self.parse_string()?;
                    self.skip_ws();
                    if self.next_byte()? != b':' {
                        return Err(self.schema_err("expected ':' after object key"));
                    }
                    let val = self.parse_value(depth + 1)?;
                    fields.push((key, val));
                    self.skip_ws();
                    match self.next_byte()? {
                        b',' => continue,
                        b'}' => return Ok(JsonVal::Obj(fields)),
                        _ => return Err(self.schema_err("expected ',' or '}' in JSON object")),
                    }
                }
            }
            _ => Err(self.schema_err("unexpected token in avro schema JSON")),
        }
    }
}

pub(crate) fn parse_json_schema(
    text: &str,
    max_depth: usize,
    max_nodes: usize,
) -> Result<JsonVal, AvroError> {
    let mut p = JsonParser::new(text.as_bytes(), max_depth, max_nodes);
    let val = p.parse_value(0)?;
    p.skip_ws();
    if p.pos != p.src.len() {
        return Err(AvroError::Schema(String::from(
            "trailing bytes in avro schema JSON",
        )));
    }
    Ok(val)
}

/// Avro 1.11.1 logical type annotation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AvroLogicalType {
    /// Calendar date (`int`: days since 1970-01-01).
    Date,
    /// UTC timestamp in milliseconds (`long`).
    TimestampMillis,
    /// UTC timestamp in microseconds (`long`).
    TimestampMicros,
    /// Naive local timestamp in milliseconds (`long`).
    LocalTimestampMillis,
    /// Naive local timestamp in microseconds (`long`).
    LocalTimestampMicros,
    /// Time of day in milliseconds (`int`).
    TimeMillis,
    /// Time of day in microseconds (`long`).
    TimeMicros,
    /// Fixed-point decimal (`bytes` or `fixed`, big-endian two's complement).
    Decimal {
        /// Total decimal digits (`1..=38`).
        precision: u8,
        /// Fractional decimal digits (`0..=precision`).
        scale: u8,
    },
    /// RFC 4122 UUID string (`string`).
    Uuid,
}

/// Field definition inside an [`AvroRecord`].
#[derive(Debug, Clone, PartialEq)]
pub struct AvroField {
    /// Field name.
    pub name: String,
    /// Field schema type.
    pub schema: AvroType,
    /// Optional schema evolution aliases.
    pub aliases: Vec<String>,
    /// Optional raw JSON default value.
    pub(crate) default_json: Option<JsonVal>,
}

/// Avro `record` complex type.
#[derive(Debug, Clone, PartialEq)]
pub struct AvroRecord {
    /// Unqualified record name.
    pub name: String,
    /// Effective namespace (if any).
    pub namespace: Option<String>,
    /// Dot-qualified full name.
    pub fullname: String,
    /// Optional schema evolution aliases.
    pub aliases: Vec<String>,
    /// Ordered record fields.
    pub fields: Vec<AvroField>,
}

/// Avro `enum` complex type.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AvroEnum {
    /// Unqualified enum name.
    pub name: String,
    /// Dot-qualified full name.
    pub fullname: String,
    /// Optional schema evolution aliases.
    pub aliases: Vec<String>,
    /// Ordered unique symbol names.
    pub symbols: Vec<String>,
    /// Optional default symbol (must belong to `symbols`).
    pub default: Option<String>,
}

/// Avro `fixed` complex type.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AvroFixed {
    /// Unqualified fixed type name.
    pub name: String,
    /// Dot-qualified full name.
    pub fullname: String,
    /// Optional schema evolution aliases.
    pub aliases: Vec<String>,
    /// Exact byte length.
    pub size: usize,
    /// Optional logical type (`decimal`).
    pub logical: Option<AvroLogicalType>,
}

/// Resolved Apache Avro 1.11.1 schema node.
#[derive(Debug, Clone, PartialEq)]
pub enum AvroType {
    /// `null` (0 bytes).
    Null,
    /// `boolean` (1 byte: `0` or `1`).
    Boolean,
    /// 32-bit signed zigzag varint (`int`), with optional logical type (`date`, `time-millis`).
    Int(Option<AvroLogicalType>),
    /// 64-bit signed zigzag varint (`long`), with optional logical type (`timestamp-*`, `time-micros`).
    Long(Option<AvroLogicalType>),
    /// 32-bit IEEE-754 little-endian float.
    Float,
    /// 64-bit IEEE-754 little-endian double.
    Double,
    /// Length-prefixed raw byte sequence, with optional `decimal` logical type.
    Bytes(Option<AvroLogicalType>),
    /// Length-prefixed UTF-8 string, with optional `uuid` logical type.
    String(Option<AvroLogicalType>),
    /// Named record of ordered fields.
    Record(AvroRecord),
    /// Named enumeration of unique string symbols.
    Enum(AvroEnum),
    /// Variable-length blocked array.
    Array(Box<AvroType>),
    /// Variable-length blocked string-keyed map.
    Map(Box<AvroType>),
    /// Discriminated union of distinct branch types.
    Union(Vec<AvroType>),
    /// Fixed-width raw byte sequence (optionally annotated with `decimal`).
    Fixed(AvroFixed),
}

impl AvroType {
    /// If `self` is a 2-branch nullable union (`["null", T]` or `[T, "null"]`), returns
    /// `(null_branch_index, &T)`.
    #[inline]
    #[must_use]
    pub fn as_nullable_union(&self) -> Option<(u8, &Self)> {
        let Self::Union(bs) = self else {
            return None;
        };
        if bs.len() != 2 {
            return None;
        }
        if matches!(bs[0], Self::Null) && !matches!(bs[1], Self::Null) {
            Some((0, &bs[1]))
        } else if matches!(bs[1], Self::Null) && !matches!(bs[0], Self::Null) {
            Some((1, &bs[0]))
        } else {
            None
        }
    }

    /// Returns the union-uniqueness key defined by Avro 1.11.1 §Unions.
    fn union_key(&self) -> String {
        match self {
            Self::Null => String::from("null"),
            Self::Boolean => String::from("boolean"),
            Self::Int(_) => String::from("int"),
            Self::Long(_) => String::from("long"),
            Self::Float => String::from("float"),
            Self::Double => String::from("double"),
            Self::Bytes(_) => String::from("bytes"),
            Self::String(_) => String::from("string"),
            Self::Array(_) => String::from("array"),
            Self::Map(_) => String::from("map"),
            Self::Record(r) => format!("record:{}", r.fullname),
            Self::Enum(e) => format!("enum:{}", e.fullname),
            Self::Fixed(f) => format!("fixed:{}", f.fullname),
            Self::Union(_) => String::from("union"),
        }
    }

    /// Returns a compact human-readable type name for CLI `inspect`.
    #[must_use]
    pub fn display_name(&self) -> String {
        match self {
            Self::Null => String::from("null"),
            Self::Boolean => String::from("boolean"),
            Self::Int(Some(AvroLogicalType::Date)) => String::from("date"),
            Self::Int(Some(AvroLogicalType::TimeMillis)) => String::from("time-millis"),
            Self::Int(_) => String::from("int"),
            Self::Long(Some(AvroLogicalType::TimestampMillis)) => String::from("timestamp-millis"),
            Self::Long(Some(AvroLogicalType::TimestampMicros)) => String::from("timestamp-micros"),
            Self::Long(Some(AvroLogicalType::LocalTimestampMillis)) => {
                String::from("local-timestamp-millis")
            }
            Self::Long(Some(AvroLogicalType::LocalTimestampMicros)) => {
                String::from("local-timestamp-micros")
            }
            Self::Long(Some(AvroLogicalType::TimeMicros)) => String::from("time-micros"),
            Self::Long(_) => String::from("long"),
            Self::Float => String::from("float"),
            Self::Double => String::from("double"),
            Self::Bytes(Some(AvroLogicalType::Decimal { precision, scale })) => {
                format!("decimal({precision},{scale})")
            }
            Self::Bytes(_) => String::from("bytes"),
            Self::String(Some(AvroLogicalType::Uuid)) => String::from("uuid"),
            Self::String(_) => String::from("string"),
            Self::Record(r) => format!("record<{}>", r.fullname),
            Self::Enum(e) => format!("enum<{}>", e.fullname),
            Self::Array(t) => format!("array<{}>", t.display_name()),
            Self::Map(t) => format!("map<{}>", t.display_name()),
            Self::Fixed(f) => match f.logical {
                Some(AvroLogicalType::Decimal { precision, scale }) => {
                    format!("decimal({precision},{scale})")
                }
                _ => format!("fixed({})", f.size),
            },
            Self::Union(bs) => {
                if let Some((_, inner)) = self.as_nullable_union() {
                    format!("{}?", inner.display_name())
                } else {
                    let parts: Vec<String> = bs.iter().map(Self::display_name).collect();
                    format!("union<{}>", parts.join("|"))
                }
            }
        }
    }

    /// Maps this Avro type to stury's columnar [`LogicalType`].
    #[must_use]
    pub fn logical_type(&self) -> LogicalType {
        match self {
            Self::Null => LogicalType::Null,
            Self::Boolean => LogicalType::Bool,
            Self::Int(Some(AvroLogicalType::Date)) => LogicalType::Date32,
            Self::Int(_) => LogicalType::Int32,
            Self::Long(Some(AvroLogicalType::TimestampMillis)) => LogicalType::Timestamp64 {
                unit: TimeUnit::Millisecond,
                tz_id: TimezoneTable::UTC,
            },
            Self::Long(Some(AvroLogicalType::TimestampMicros)) => LogicalType::Timestamp64 {
                unit: TimeUnit::Microsecond,
                tz_id: TimezoneTable::UTC,
            },
            Self::Long(Some(AvroLogicalType::LocalTimestampMillis)) => LogicalType::Timestamp64 {
                unit: TimeUnit::Millisecond,
                tz_id: TimezoneTable::NAIVE,
            },
            Self::Long(Some(AvroLogicalType::LocalTimestampMicros)) => LogicalType::Timestamp64 {
                unit: TimeUnit::Microsecond,
                tz_id: TimezoneTable::NAIVE,
            },
            Self::Long(_) => LogicalType::Int64,
            Self::Float | Self::Double => LogicalType::Float64,
            Self::Bytes(Some(AvroLogicalType::Decimal { precision, scale })) => {
                LogicalType::Decimal {
                    precision: *precision,
                    scale: *scale as i8,
                }
            }
            Self::Fixed(f) => match f.logical {
                Some(AvroLogicalType::Decimal { precision, scale }) => LogicalType::Decimal {
                    precision,
                    scale: scale as i8,
                },
                _ => LogicalType::Binary,
            },
            Self::Bytes(_) => LogicalType::Binary,
            Self::String(_) | Self::Enum(_) => LogicalType::Utf8,
            Self::Array(elem) => LogicalType::List(Box::new(elem.logical_type())),
            Self::Map(val) => LogicalType::List(Box::new(LogicalType::Struct(Arc::from([
                (Box::from("key"), LogicalType::Utf8),
                (Box::from("value"), val.logical_type()),
            ])))),
            Self::Record(r) => LogicalType::Struct(
                r.fields
                    .iter()
                    .map(|f| (Box::from(f.name.as_str()), f.schema.logical_type()))
                    .collect(),
            ),
            Self::Union(bs) => {
                if let Some((_, inner)) = self.as_nullable_union() {
                    inner.logical_type()
                } else if bs.len() == 1 {
                    bs[0].logical_type()
                } else {
                    LogicalType::Variant
                }
            }
        }
    }
}

/// Top-level parsed Apache Avro 1.11.1 schema.
#[derive(Debug, Clone, PartialEq)]
pub struct AvroSchema {
    /// Root Avro type.
    pub root: AvroType,
    /// Raw JSON text as stored in `avro.schema`.
    pub raw_json: String,
    /// Resolved named type registry keyed by fullname.
    pub named_types: BTreeMap<String, AvroType>,
}

/// Maximum total resolved schema nodes permitted after named-type expansion (prevents DAG
/// billion-laughs expansion bombs).
const MAX_RESOLVED_SCHEMA_NODES: usize = 65_536;

impl AvroSchema {
    /// Parses an Avro 1.11.1 JSON schema string with configured nesting/node limits.
    pub fn parse(raw_json: &str, max_depth: usize, max_nodes: usize) -> Result<Self, AvroError> {
        let ast = parse_json_schema(raw_json, max_depth, max_nodes)?;
        let mut resolver = SchemaResolver {
            named: BTreeMap::new(),
            visiting: BTreeSet::new(),
            max_depth,
            resolved_nodes: 0,
            max_resolved_nodes: MAX_RESOLVED_SCHEMA_NODES.max(max_nodes),
        };
        let root = resolver.resolve(&ast, None, 0)?;
        Ok(Self {
            root,
            raw_json: raw_json.to_string(),
            named_types: resolver.named,
        })
    }

    /// Borrows top-level column schemas without allocating or cloning names.
    #[inline]
    pub(crate) fn column_types(&self) -> &[AvroField] {
        match &self.root {
            AvroType::Record(r) => r.fields.as_slice(),
            _ => &[],
        }
    }

    /// Returns top-level table column `(name, AvroType)` pairs.
    ///
    /// A root `record` exposes its fields directly; any other root type exposes a single `"value"`
    /// column.
    #[must_use]
    pub fn columns(&self) -> Vec<(String, &AvroType)> {
        match &self.root {
            AvroType::Record(r) => r
                .fields
                .iter()
                .map(|f| (f.name.clone(), &f.schema))
                .collect(),
            other => vec![(String::from("value"), other)],
        }
    }

    /// Returns top-level column names in schema order.
    #[must_use]
    pub fn column_names(&self) -> Vec<String> {
        match &self.root {
            AvroType::Record(r) => r.fields.iter().map(|f| f.name.clone()).collect(),
            _ => vec![String::from("value")],
        }
    }

    /// Returns top-level columnar [`LogicalType`]s in schema order.
    #[must_use]
    pub fn logical_types(&self) -> Vec<LogicalType> {
        self.columns()
            .into_iter()
            .map(|(_, ty)| ty.logical_type())
            .collect()
    }
}

fn is_valid_avro_ident(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == b'_') {
        return false;
    }
    bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn is_primitive_name(name: &str) -> bool {
    matches!(
        name,
        "null" | "boolean" | "int" | "long" | "float" | "double" | "bytes" | "string"
    )
}

fn qualify_name(
    raw_name: &str,
    explicit_ns: Option<&str>,
    enclosing_ns: Option<&str>,
) -> Result<(String, Option<String>, String), AvroError> {
    if raw_name.is_empty() {
        return Err(AvroError::Schema(String::from("empty Avro type name")));
    }
    if raw_name.contains('.') {
        let mut parts = raw_name.split('.');
        if !parts.all(is_valid_avro_ident) {
            return Err(AvroError::Schema(format!(
                "invalid Avro fullname '{raw_name}'"
            )));
        }
        let (ns, name) = raw_name.rsplit_once('.').unwrap();
        if is_primitive_name(name) {
            return Err(AvroError::Schema(format!(
                "primitive type name '{name}' cannot be used as an Avro named type"
            )));
        }
        Ok((name.to_string(), Some(ns.to_string()), raw_name.to_string()))
    } else {
        if !is_valid_avro_ident(raw_name) {
            return Err(AvroError::Schema(format!("invalid Avro name '{raw_name}'")));
        }
        if is_primitive_name(raw_name) {
            return Err(AvroError::Schema(format!(
                "primitive type name '{raw_name}' cannot be used as an Avro named type"
            )));
        }
        let eff_ns = explicit_ns.or(enclosing_ns).filter(|s| !s.is_empty());
        if let Some(ns) = eff_ns {
            if !ns.split('.').all(is_valid_avro_ident) {
                return Err(AvroError::Schema(format!("invalid Avro namespace '{ns}'")));
            }
            Ok((
                raw_name.to_string(),
                Some(ns.to_string()),
                format!("{ns}.{raw_name}"),
            ))
        } else {
            Ok((raw_name.to_string(), None, raw_name.to_string()))
        }
    }
}

fn parse_aliases(obj: &[(String, JsonVal)]) -> Result<Vec<String>, AvroError> {
    let Some(v) = JsonVal::obj_get(obj, "aliases") else {
        return Ok(Vec::new());
    };
    let arr = v
        .as_arr()
        .ok_or_else(|| AvroError::Schema(String::from("aliases must be an array")))?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let s = item
            .as_str()
            .ok_or_else(|| AvroError::Schema(String::from("alias entries must be strings")))?;
        out.push(s.to_string());
    }
    Ok(out)
}

fn parse_decimal_params(
    obj: &[(String, JsonVal)],
    fixed_size: Option<usize>,
) -> Result<AvroLogicalType, AvroError> {
    let prec_raw = JsonVal::obj_get(obj, "precision")
        .and_then(JsonVal::as_i64)
        .ok_or_else(|| AvroError::Schema(String::from("decimal requires integer precision")))?;
    if !(1..=38).contains(&prec_raw) {
        return Err(AvroError::Schema(format!(
            "decimal precision {prec_raw} out of supported range 1..=38"
        )));
    }
    let scale_raw = match JsonVal::obj_get(obj, "scale") {
        Some(v) => v
            .as_i64()
            .ok_or_else(|| AvroError::Schema(String::from("decimal scale must be an integer")))?,
        None => 0,
    };
    if scale_raw < 0 || scale_raw > prec_raw {
        return Err(AvroError::Schema(format!(
            "decimal scale {scale_raw} out of range 0..={prec_raw}"
        )));
    }
    if let Some(sz) = fixed_size {
        if sz == 0 {
            return Err(AvroError::Schema(String::from(
                "decimal fixed size must be > 0",
            )));
        }
        if sz <= 16 {
            let max_unscaled = (1u128 << (8 * sz - 1)) - 1;
            let mut need = 1u128;
            let mut ok = true;
            for _ in 0..prec_raw {
                match need.checked_mul(10) {
                    Some(n) => need = n,
                    None => {
                        ok = false;
                        break;
                    }
                }
            }
            if !ok || need - 1 > max_unscaled {
                return Err(AvroError::Schema(format!(
                    "decimal precision {prec_raw} exceeds capacity of fixed({sz})"
                )));
            }
        }
    }
    Ok(AvroLogicalType::Decimal {
        precision: prec_raw as u8,
        scale: scale_raw as u8,
    })
}

fn parse_json_int_i128(s: &str) -> Option<i128> {
    let (mant, exp_i32) = match s.find(['e', 'E']) {
        Some(ei) => {
            let exp: i32 = s[ei + 1..].parse().ok()?;
            (&s[..ei], exp)
        }
        None => (s, 0),
    };
    if mant.contains('.') {
        // Only accept fractional digits if shifting by positive exponent yields an exact integer.
        let (int_p, frac_p) = mant.split_once('.')?;
        let trimmed_frac = frac_p.trim_end_matches('0');
        if trimmed_frac.is_empty() && exp_i32 >= 0 {
            let mut v = int_p.parse::<i128>().ok()?;
            if exp_i32 > 38 {
                return None;
            }
            v = v.checked_mul(10i128.checked_pow(exp_i32 as u32)?)?;
            return Some(v);
        }
        if exp_i32 < trimmed_frac.len() as i32 {
            return None;
        }
        let rem = exp_i32 - trimmed_frac.len() as i32;
        if rem > 38 {
            return None;
        }
        let mut combined = String::with_capacity(int_p.len() + trimmed_frac.len());
        combined.push_str(int_p);
        combined.push_str(trimmed_frac);
        let mut v = combined.parse::<i128>().ok()?;
        v = v.checked_mul(10i128.checked_pow(rem as u32)?)?;
        return Some(v);
    }
    let mut v = mant.parse::<i128>().ok()?;
    if exp_i32 >= 0 {
        if exp_i32 > 38 {
            return None;
        }
        v = v.checked_mul(10i128.checked_pow(exp_i32 as u32)?)?;
    } else {
        let neg_exp = exp_i32.unsigned_abs();
        if neg_exp > 38 {
            return (v == 0).then_some(0);
        }
        let div = 10i128.checked_pow(neg_exp)?;
        if v % div != 0 {
            return None;
        }
        v /= div;
    }
    Some(v)
}

fn validate_default(ty: &AvroType, def: &JsonVal) -> bool {
    match ty {
        AvroType::Null => matches!(def, JsonVal::Null),
        AvroType::Boolean => matches!(def, JsonVal::Bool(_)),
        AvroType::Int(_) => match def {
            JsonVal::Num(s) => parse_json_int_i128(s).is_some_and(|v| i32::try_from(v).is_ok()),
            _ => false,
        },
        AvroType::Long(_) => match def {
            JsonVal::Num(s) => parse_json_int_i128(s).is_some_and(|v| i64::try_from(v).is_ok()),
            _ => false,
        },
        AvroType::Float | AvroType::Double => matches!(def, JsonVal::Num(_)),
        AvroType::Bytes(_) => matches!(def, JsonVal::Str(_)),
        AvroType::Fixed(f) => matches!(def, JsonVal::Str(s) if s.chars().count() == f.size),
        AvroType::String(_) => matches!(def, JsonVal::Str(_)),
        AvroType::Enum(e) => {
            matches!(def, JsonVal::Str(s) if e.symbols.iter().any(|sym| sym == s))
        }
        AvroType::Array(_) => matches!(def, JsonVal::Arr(_)),
        AvroType::Map(_) | AvroType::Record(_) => matches!(def, JsonVal::Obj(_)),
        AvroType::Union(bs) => bs.first().is_some_and(|first| validate_default(first, def)),
    }
}

fn count_type_nodes(ty: &AvroType) -> usize {
    match ty {
        AvroType::Array(inner) | AvroType::Map(inner) => {
            1usize.saturating_add(count_type_nodes(inner))
        }
        AvroType::Union(bs) => bs
            .iter()
            .fold(1usize, |acc, b| acc.saturating_add(count_type_nodes(b))),
        AvroType::Record(r) => r.fields.iter().fold(1usize, |acc, f| {
            acc.saturating_add(count_type_nodes(&f.schema))
        }),
        _ => 1,
    }
}

struct SchemaResolver {
    named: BTreeMap<String, AvroType>,
    visiting: BTreeSet<String>,
    max_depth: usize,
    resolved_nodes: usize,
    max_resolved_nodes: usize,
}

fn type_depth(ty: &AvroType) -> usize {
    match ty {
        AvroType::Array(inner) | AvroType::Map(inner) => 1usize.saturating_add(type_depth(inner)),
        AvroType::Union(bs) => bs
            .iter()
            .map(type_depth)
            .max()
            .map_or(1, |d| 1usize.saturating_add(d)),
        AvroType::Record(r) => r
            .fields
            .iter()
            .map(|f| type_depth(&f.schema))
            .max()
            .map_or(1, |d| 1usize.saturating_add(d)),
        _ => 0,
    }
}

impl SchemaResolver {
    fn charge_nodes(&mut self, n: usize) -> Result<(), AvroError> {
        self.resolved_nodes = self.resolved_nodes.saturating_add(n);
        if self.resolved_nodes > self.max_resolved_nodes {
            return Err(AvroError::Schema(String::from(
                "avro schema exceeds maximum expanded node limit",
            )));
        }
        Ok(())
    }

    fn resolve_primitive_or_ref(
        &mut self,
        name: &str,
        enclosing_ns: Option<&str>,
        depth: usize,
    ) -> Result<AvroType, AvroError> {
        match name {
            "null" => return Ok(AvroType::Null),
            "boolean" => return Ok(AvroType::Boolean),
            "int" => return Ok(AvroType::Int(None)),
            "long" => return Ok(AvroType::Long(None)),
            "float" => return Ok(AvroType::Float),
            "double" => return Ok(AvroType::Double),
            "bytes" => return Ok(AvroType::Bytes(None)),
            "string" => return Ok(AvroType::String(None)),
            _ => {}
        }
        let fq = if name.contains('.') {
            name.to_string()
        } else if let Some(ns) = enclosing_ns.filter(|s| !s.is_empty()) {
            format!("{ns}.{name}")
        } else {
            name.to_string()
        };
        if self.visiting.contains(&fq) {
            return Err(AvroError::Unsupported(
                "recursive Avro record types are not supported",
            ));
        }
        if let Some(t) = self.named.get(&fq) {
            let td = type_depth(t);
            if depth.saturating_add(td) > self.max_depth {
                return Err(AvroError::Schema(String::from(
                    "avro schema exceeds maximum nesting depth",
                )));
            }
            let cost = count_type_nodes(t);
            let next_nodes = self.resolved_nodes.saturating_add(cost);
            if next_nodes > self.max_resolved_nodes {
                return Err(AvroError::Schema(String::from(
                    "avro schema exceeds maximum expanded node limit",
                )));
            }
            self.resolved_nodes = next_nodes;
            return Ok(t.clone());
        }
        Err(AvroError::Schema(format!("unknown Avro type '{fq}'")))
    }

    fn resolve(
        &mut self,
        node: &JsonVal,
        enclosing_ns: Option<&str>,
        depth: usize,
    ) -> Result<AvroType, AvroError> {
        if depth > self.max_depth {
            return Err(AvroError::Schema(String::from(
                "avro schema exceeds maximum nesting depth",
            )));
        }
        self.charge_nodes(1)?;
        match node {
            JsonVal::Str(s) => self.resolve_primitive_or_ref(s, enclosing_ns, depth),
            JsonVal::Arr(branches) => {
                if branches.is_empty() {
                    return Err(AvroError::Schema(String::from(
                        "avro union cannot be empty",
                    )));
                }
                let mut resolved = Vec::with_capacity(branches.len());
                let mut seen = BTreeSet::new();
                for br in branches {
                    let t = self.resolve(br, enclosing_ns, depth + 1)?;
                    if matches!(t, AvroType::Union(_)) {
                        return Err(AvroError::Schema(String::from(
                            "avro union cannot directly contain another union",
                        )));
                    }
                    let key = t.union_key();
                    if !seen.insert(key.clone()) {
                        return Err(AvroError::Schema(format!(
                            "duplicate type in avro union: '{key}'"
                        )));
                    }
                    resolved.push(t);
                }
                Ok(AvroType::Union(resolved))
            }
            JsonVal::Obj(obj) => {
                let ty_name = JsonVal::obj_get(obj, "type")
                    .and_then(JsonVal::as_str)
                    .ok_or_else(|| {
                        AvroError::Schema(String::from("schema object missing string 'type'"))
                    })?;
                let logical_str = JsonVal::obj_get(obj, "logicalType").and_then(JsonVal::as_str);
                match ty_name {
                    "null" => Ok(AvroType::Null),
                    "boolean" => Ok(AvroType::Boolean),
                    "int" => {
                        let lt = match logical_str {
                            Some("date") => Some(AvroLogicalType::Date),
                            Some("time-millis") => Some(AvroLogicalType::TimeMillis),
                            _ => None,
                        };
                        Ok(AvroType::Int(lt))
                    }
                    "long" => {
                        let lt = match logical_str {
                            Some("timestamp-millis") => Some(AvroLogicalType::TimestampMillis),
                            Some("timestamp-micros") => Some(AvroLogicalType::TimestampMicros),
                            Some("local-timestamp-millis") => {
                                Some(AvroLogicalType::LocalTimestampMillis)
                            }
                            Some("local-timestamp-micros") => {
                                Some(AvroLogicalType::LocalTimestampMicros)
                            }
                            Some("time-micros") => Some(AvroLogicalType::TimeMicros),
                            _ => None,
                        };
                        Ok(AvroType::Long(lt))
                    }
                    "float" => Ok(AvroType::Float),
                    "double" => Ok(AvroType::Double),
                    "bytes" => {
                        // Avro 1.11.1 §Logical Types: ignore invalid/unsupported logical types.
                        let lt = if logical_str == Some("decimal") {
                            parse_decimal_params(obj, None).ok()
                        } else {
                            None
                        };
                        Ok(AvroType::Bytes(lt))
                    }
                    "string" => {
                        let lt = if logical_str == Some("uuid") {
                            Some(AvroLogicalType::Uuid)
                        } else {
                            None
                        };
                        Ok(AvroType::String(lt))
                    }
                    "array" => {
                        let items = JsonVal::obj_get(obj, "items").ok_or_else(|| {
                            AvroError::Schema(String::from("array schema missing 'items'"))
                        })?;
                        Ok(AvroType::Array(Box::new(self.resolve(
                            items,
                            enclosing_ns,
                            depth + 1,
                        )?)))
                    }
                    "map" => {
                        let values = JsonVal::obj_get(obj, "values").ok_or_else(|| {
                            AvroError::Schema(String::from("map schema missing 'values'"))
                        })?;
                        Ok(AvroType::Map(Box::new(self.resolve(
                            values,
                            enclosing_ns,
                            depth + 1,
                        )?)))
                    }
                    "record" => self.resolve_record(obj, enclosing_ns, depth),
                    "enum" => self.resolve_enum(obj, enclosing_ns),
                    "fixed" => self.resolve_fixed(obj, enclosing_ns, logical_str),
                    other => self.resolve_primitive_or_ref(other, enclosing_ns, depth),
                }
            }
            _ => Err(AvroError::Schema(String::from(
                "invalid Avro schema node (expected string, array, or object)",
            ))),
        }
    }

    fn resolve_record(
        &mut self,
        obj: &[(String, JsonVal)],
        enclosing_ns: Option<&str>,
        depth: usize,
    ) -> Result<AvroType, AvroError> {
        let raw_name = JsonVal::obj_get(obj, "name")
            .and_then(JsonVal::as_str)
            .ok_or_else(|| AvroError::Schema(String::from("record schema missing 'name'")))?;
        let explicit_ns = JsonVal::obj_get(obj, "namespace").and_then(JsonVal::as_str);
        let (name, namespace, fullname) = qualify_name(raw_name, explicit_ns, enclosing_ns)?;
        if self.named.contains_key(&fullname) {
            return Err(AvroError::Schema(format!(
                "duplicate Avro named type '{fullname}'"
            )));
        }
        if !self.visiting.insert(fullname.clone()) {
            return Err(AvroError::Unsupported(
                "recursive Avro record types are not supported",
            ));
        }
        let aliases = parse_aliases(obj)?;
        let raw_fields = JsonVal::obj_get(obj, "fields")
            .and_then(JsonVal::as_arr)
            .ok_or_else(|| AvroError::Schema(String::from("record schema missing 'fields'")))?;
        let mut fields = Vec::with_capacity(raw_fields.len());
        let mut seen_fields = BTreeSet::new();
        for rf in raw_fields {
            let fobj = rf
                .as_obj()
                .ok_or_else(|| AvroError::Schema(String::from("record field must be an object")))?;
            let fname = JsonVal::obj_get(fobj, "name")
                .and_then(JsonVal::as_str)
                .ok_or_else(|| AvroError::Schema(String::from("record field missing 'name'")))?;
            if !is_valid_avro_ident(fname) {
                return Err(AvroError::Schema(format!(
                    "invalid Avro field name '{fname}'"
                )));
            }
            if !seen_fields.insert(fname.to_string()) {
                return Err(AvroError::Schema(format!(
                    "duplicate field '{fname}' in record '{fullname}'"
                )));
            }
            let ftype_node = JsonVal::obj_get(fobj, "type")
                .ok_or_else(|| AvroError::Schema(String::from("record field missing 'type'")))?;
            let fschema = self.resolve(ftype_node, namespace.as_deref(), depth + 1)?;
            let faliases = parse_aliases(fobj)?;
            let default_json = JsonVal::obj_get(fobj, "default").cloned();
            if let Some(ref def) = default_json
                && !validate_default(&fschema, def)
            {
                return Err(AvroError::Schema(format!(
                    "default value for field '{fname}' does not match its schema"
                )));
            }
            fields.push(AvroField {
                name: fname.to_string(),
                schema: fschema,
                aliases: faliases,
                default_json,
            });
        }
        self.visiting.remove(&fullname);
        let ty = AvroType::Record(AvroRecord {
            name,
            namespace,
            fullname: fullname.clone(),
            aliases,
            fields,
        });
        self.named.insert(fullname, ty.clone());
        Ok(ty)
    }

    fn resolve_enum(
        &mut self,
        obj: &[(String, JsonVal)],
        enclosing_ns: Option<&str>,
    ) -> Result<AvroType, AvroError> {
        let raw_name = JsonVal::obj_get(obj, "name")
            .and_then(JsonVal::as_str)
            .ok_or_else(|| AvroError::Schema(String::from("enum schema missing 'name'")))?;
        let explicit_ns = JsonVal::obj_get(obj, "namespace").and_then(JsonVal::as_str);
        let (name, _ns, fullname) = qualify_name(raw_name, explicit_ns, enclosing_ns)?;
        if self.named.contains_key(&fullname) || self.visiting.contains(&fullname) {
            return Err(AvroError::Schema(format!(
                "duplicate Avro named type '{fullname}'"
            )));
        }
        let aliases = parse_aliases(obj)?;
        let raw_syms = JsonVal::obj_get(obj, "symbols")
            .and_then(JsonVal::as_arr)
            .ok_or_else(|| AvroError::Schema(String::from("enum schema missing 'symbols'")))?;
        if raw_syms.is_empty() {
            return Err(AvroError::Schema(String::from(
                "enum schema requires at least one symbol",
            )));
        }
        let mut symbols = Vec::with_capacity(raw_syms.len());
        let mut seen = BTreeSet::new();
        for s in raw_syms {
            let sym = s
                .as_str()
                .ok_or_else(|| AvroError::Schema(String::from("enum symbol must be a string")))?;
            if !is_valid_avro_ident(sym) {
                return Err(AvroError::Schema(format!(
                    "invalid Avro enum symbol '{sym}'"
                )));
            }
            if !seen.insert(sym.to_string()) {
                return Err(AvroError::Schema(format!(
                    "duplicate enum symbol '{sym}' in '{fullname}'"
                )));
            }
            symbols.push(sym.to_string());
        }
        let default = match JsonVal::obj_get(obj, "default") {
            Some(v) => {
                let d = v.as_str().ok_or_else(|| {
                    AvroError::Schema(String::from("enum default must be a string"))
                })?;
                if !seen.contains(d) {
                    return Err(AvroError::Schema(format!(
                        "enum default '{d}' not in symbols of '{fullname}'"
                    )));
                }
                Some(d.to_string())
            }
            None => None,
        };
        let ty = AvroType::Enum(AvroEnum {
            name,
            fullname: fullname.clone(),
            aliases,
            symbols,
            default,
        });
        self.named.insert(fullname, ty.clone());
        Ok(ty)
    }

    fn resolve_fixed(
        &mut self,
        obj: &[(String, JsonVal)],
        enclosing_ns: Option<&str>,
        logical_str: Option<&str>,
    ) -> Result<AvroType, AvroError> {
        let raw_name = JsonVal::obj_get(obj, "name")
            .and_then(JsonVal::as_str)
            .ok_or_else(|| AvroError::Schema(String::from("fixed schema missing 'name'")))?;
        let explicit_ns = JsonVal::obj_get(obj, "namespace").and_then(JsonVal::as_str);
        let (name, _ns, fullname) = qualify_name(raw_name, explicit_ns, enclosing_ns)?;
        if self.named.contains_key(&fullname) || self.visiting.contains(&fullname) {
            return Err(AvroError::Schema(format!(
                "duplicate Avro named type '{fullname}'"
            )));
        }
        let size_raw = JsonVal::obj_get(obj, "size")
            .and_then(JsonVal::as_i64)
            .ok_or_else(|| {
                AvroError::Schema(String::from("fixed schema missing integer 'size'"))
            })?;
        if size_raw < 0 || size_raw as u64 > MAX_SCALAR_LEN as u64 {
            return Err(AvroError::Schema(format!("invalid fixed size {size_raw}")));
        }
        let size = size_raw as usize;
        // Avro 1.11.1 §Logical Types: ignore invalid/unsupported logical types.
        let logical = if logical_str == Some("decimal") {
            parse_decimal_params(obj, Some(size)).ok()
        } else {
            None
        };
        let aliases = parse_aliases(obj)?;
        let ty = AvroType::Fixed(AvroFixed {
            name,
            fullname: fullname.clone(),
            aliases,
            size,
            logical,
        });
        self.named.insert(fullname, ty.clone());
        Ok(ty)
    }
}

/// Escapes and appends a JSON string literal into `out`, reusing the shared writer helper.
pub(crate) fn push_json_string(out: &mut String, s: &str) {
    let mut bytes = Vec::with_capacity(s.len() + 2);
    crate::model::write::write_quoted_escaped_str(s.as_bytes(), b'"', false, &mut bytes);
    // `s` is valid UTF-8 and JSON escapes are pure ASCII.
    out.push_str(core::str::from_utf8(&bytes).unwrap_or("\"\""));
}

/// Serializes an [`AvroType`] to canonical Avro JSON schema syntax.
pub(crate) fn write_avro_type_json(ty: &AvroType, out: &mut String) {
    match ty {
        AvroType::Null => out.push_str("\"null\""),
        AvroType::Boolean => out.push_str("\"boolean\""),
        AvroType::Int(None) => out.push_str("\"int\""),
        AvroType::Int(Some(AvroLogicalType::Date)) => {
            out.push_str("{\"type\":\"int\",\"logicalType\":\"date\"}");
        }
        AvroType::Int(Some(AvroLogicalType::TimeMillis)) => {
            out.push_str("{\"type\":\"int\",\"logicalType\":\"time-millis\"}");
        }
        AvroType::Int(Some(_)) => out.push_str("\"int\""),
        AvroType::Long(None) => out.push_str("\"long\""),
        AvroType::Long(Some(lt)) => {
            let name = match lt {
                AvroLogicalType::TimestampMillis => "timestamp-millis",
                AvroLogicalType::TimestampMicros => "timestamp-micros",
                AvroLogicalType::LocalTimestampMillis => "local-timestamp-millis",
                AvroLogicalType::LocalTimestampMicros => "local-timestamp-micros",
                AvroLogicalType::TimeMicros => "time-micros",
                _ => {
                    out.push_str("\"long\"");
                    return;
                }
            };
            out.push_str("{\"type\":\"long\",\"logicalType\":\"");
            out.push_str(name);
            out.push_str("\"}");
        }
        AvroType::Float => out.push_str("\"float\""),
        AvroType::Double => out.push_str("\"double\""),
        AvroType::Bytes(Some(AvroLogicalType::Decimal { precision, scale })) => {
            out.push_str(&format!(
                "{{\"type\":\"bytes\",\"logicalType\":\"decimal\",\"precision\":{precision},\"scale\":{scale}}}"
            ));
        }
        AvroType::Bytes(_) => out.push_str("\"bytes\""),
        AvroType::String(Some(AvroLogicalType::Uuid)) => {
            out.push_str("{\"type\":\"string\",\"logicalType\":\"uuid\"}");
        }
        AvroType::String(_) => out.push_str("\"string\""),
        AvroType::Array(elem) => {
            out.push_str("{\"type\":\"array\",\"items\":");
            write_avro_type_json(elem, out);
            out.push('}');
        }
        AvroType::Map(val) => {
            out.push_str("{\"type\":\"map\",\"values\":");
            write_avro_type_json(val, out);
            out.push('}');
        }
        AvroType::Union(bs) => {
            out.push('[');
            for (i, b) in bs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_avro_type_json(b, out);
            }
            out.push(']');
        }
        AvroType::Fixed(f) => {
            out.push_str("{\"type\":\"fixed\",\"name\":");
            push_json_string(out, &f.fullname);
            out.push_str(&format!(",\"size\":{}", f.size));
            if let Some(AvroLogicalType::Decimal { precision, scale }) = f.logical {
                out.push_str(&format!(
                    ",\"logicalType\":\"decimal\",\"precision\":{precision},\"scale\":{scale}"
                ));
            }
            out.push('}');
        }
        AvroType::Enum(e) => {
            out.push_str("{\"type\":\"enum\",\"name\":");
            push_json_string(out, &e.fullname);
            out.push_str(",\"symbols\":[");
            for (i, s) in e.symbols.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                push_json_string(out, s);
            }
            out.push_str("]}");
        }
        AvroType::Record(r) => {
            out.push_str("{\"type\":\"record\",\"name\":");
            push_json_string(out, &r.fullname);
            out.push_str(",\"fields\":[");
            for (i, f) in r.fields.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str("{\"name\":");
                push_json_string(out, &f.name);
                out.push_str(",\"type\":");
                write_avro_type_json(&f.schema, out);
                out.push('}');
            }
            out.push_str("]}");
        }
    }
}
