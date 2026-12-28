//! Pure-Rust `.proto` (proto2 + proto3) schema parser, type resolver, and import loader trait
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::format;
use alloc::string::{String, ToString};
use alloc::vec::Vec;

use crate::model::hex_nibble;

use super::{
    DEFAULT_MAX_IMPORT_DEPTH, DEFAULT_MAX_IMPORTS, MAX_PROTO_DEPTH, MAX_PROTO_FIELDS,
    MAX_PROTO_TYPES, ProtobufError,
};

/// Maximum legal protobuf field number (`2^29 - 1`).
pub const MAX_FIELD_NUMBER: u32 = (1 << 29) - 1;
/// Start of the protobuf implementation-reserved field number range (inclusive).
pub const RESERVED_RANGE_START: u32 = 19_000;
/// End of the protobuf implementation-reserved field number range (inclusive).
pub const RESERVED_RANGE_END: u32 = 19_999;

/// Protocol Buffers schema syntax edition.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ProtoSyntax {
    /// `syntax = "proto2";` (also the spec default when omitted).
    #[default]
    Proto2,
    /// `syntax = "proto3";`.
    Proto3,
}

/// Built-in protobuf scalar field types.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ProtoScalarType {
    /// IEEE-754 `double` (wire type 1).
    Double,
    /// IEEE-754 `float` (wire type 5).
    Float,
    /// Two's-complement varint `int32` (wire type 0).
    Int32,
    /// Two's-complement varint `int64` (wire type 0).
    Int64,
    /// Unsigned varint `uint32` (wire type 0).
    Uint32,
    /// Unsigned varint `uint64` (wire type 0).
    Uint64,
    /// ZigZag varint `sint32` (wire type 0).
    Sint32,
    /// ZigZag varint `sint64` (wire type 0).
    Sint64,
    /// Little-endian `fixed32` (wire type 5).
    Fixed32,
    /// Little-endian `fixed64` (wire type 1).
    Fixed64,
    /// Little-endian `sfixed32` (wire type 5).
    Sfixed32,
    /// Little-endian `sfixed64` (wire type 1).
    Sfixed64,
    /// Varint `bool` (wire type 0).
    Bool,
    /// UTF-8 `string` (wire type 2).
    String,
    /// Raw `bytes` (wire type 2).
    Bytes,
}

impl ProtoScalarType {
    /// Parses a `.proto` scalar keyword.
    #[must_use]
    pub fn from_name(s: &str) -> Option<Self> {
        match s {
            "double" => Some(Self::Double),
            "float" => Some(Self::Float),
            "int32" => Some(Self::Int32),
            "int64" => Some(Self::Int64),
            "uint32" => Some(Self::Uint32),
            "uint64" => Some(Self::Uint64),
            "sint32" => Some(Self::Sint32),
            "sint64" => Some(Self::Sint64),
            "fixed32" => Some(Self::Fixed32),
            "fixed64" => Some(Self::Fixed64),
            "sfixed32" => Some(Self::Sfixed32),
            "sfixed64" => Some(Self::Sfixed64),
            "bool" => Some(Self::Bool),
            "string" => Some(Self::String),
            "bytes" => Some(Self::Bytes),
            _ => None,
        }
    }

    /// Returns `true` if this scalar can be encoded as a packed repeated field (wire type 2).
    #[inline]
    #[must_use]
    pub const fn is_packable(self) -> bool {
        !matches!(self, Self::String | Self::Bytes)
    }

    /// Returns `true` if this scalar is a legal `map<K, V>` key type.
    #[inline]
    #[must_use]
    pub const fn is_valid_map_key(self) -> bool {
        matches!(
            self,
            Self::Int32
                | Self::Int64
                | Self::Uint32
                | Self::Uint64
                | Self::Sint32
                | Self::Sint64
                | Self::Fixed32
                | Self::Fixed64
                | Self::Sfixed32
                | Self::Sfixed64
                | Self::Bool
                | Self::String
        )
    }

    /// Returns the protobuf wire type number (`0`, `1`, `2`, or `5`).
    #[inline]
    #[must_use]
    pub const fn wire_type(self) -> u8 {
        match self {
            Self::Int32
            | Self::Int64
            | Self::Uint32
            | Self::Uint64
            | Self::Sint32
            | Self::Sint64
            | Self::Bool => 0,
            Self::Double | Self::Fixed64 | Self::Sfixed64 => 1,
            Self::String | Self::Bytes => 2,
            Self::Float | Self::Fixed32 | Self::Sfixed32 => 5,
        }
    }
}

/// Field type reference inside a [`ProtoMessage`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProtoFieldType {
    /// Built-in scalar type.
    Scalar(ProtoScalarType),
    /// Resolved message type index into [`ProtoSchema::messages`].
    Message(usize),
    /// Resolved enum type index into [`ProtoSchema::enums`].
    Enum(usize),
    /// Unresolved named type during parsing (resolved to `Message` or `Enum`).
    Unresolved(String),
    /// `map<K, V>` field type.
    Map(ProtoScalarType, Box<ProtoFieldType>),
}

impl ProtoFieldType {
    /// Returns `true` when this field type is packable in repeated wire encoding.
    #[inline]
    #[must_use]
    pub const fn is_packable(&self) -> bool {
        match self {
            Self::Scalar(s) => s.is_packable(),
            Self::Enum(_) => true,
            _ => false,
        }
    }
}

/// Field cardinality label.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ProtoFieldLabel {
    /// Singular optional field (proto3 implicit or explicit `optional`).
    #[default]
    Optional,
    /// Proto2 `required` field.
    Required,
    /// `repeated` field (or `map<K, V>`).
    Repeated,
}

/// Parsed `[default = ...]` value attached to a proto2 field.
#[derive(Debug, Clone, PartialEq)]
pub enum ProtoDefaultValue {
    /// Boolean default.
    Bool(bool),
    /// Signed integer default.
    Int(i64),
    /// Unsigned integer default.
    Uint(u64),
    /// Floating-point default.
    Float(f64),
    /// UTF-8 string default.
    String(String),
    /// Byte-slice default.
    Bytes(Vec<u8>),
    /// Enum value identifier default.
    Enum(String),
}

/// Parsed field declaration inside a [`ProtoMessage`].
#[derive(Debug, Clone, PartialEq)]
pub struct ProtoField {
    /// Field identifier as declared in `.proto`.
    pub name: String,
    /// JSON camelCase or explicit `[json_name = "..."]` name.
    pub json_name: String,
    /// Protobuf field tag number (`1..=536_870_911`).
    pub number: u32,
    /// Field cardinality label.
    pub label: ProtoFieldLabel,
    /// Field value type.
    pub ty: ProtoFieldType,
    /// Explicit `[packed = ...]` override, if specified.
    pub packed: Option<bool>,
    /// Explicit proto2 `[default = ...]` value, if specified.
    pub default: Option<ProtoDefaultValue>,
    /// Owning `oneof` index inside [`ProtoMessage::oneofs`], if any.
    pub oneof_index: Option<usize>,
    /// Syntax edition of the file declaring this field.
    pub syntax: ProtoSyntax,
    /// `true` when the field has explicit wire presence (`proto2`, `proto3 optional`, `oneof`,
    /// `message`, `group`, or `repeated`).
    pub explicit_presence: bool,
    /// `true` for proto2 `group` fields encoded with `WIRE_START_GROUP`/`WIRE_END_GROUP`.
    pub is_group: bool,
}

impl ProtoField {
    /// Returns `true` when this field should preserve explicit presence (never omit zero defaults).
    #[inline]
    #[must_use]
    pub const fn has_explicit_presence(&self) -> bool {
        self.explicit_presence
            || self.is_group
            || self.oneof_index.is_some()
            || matches!(self.syntax, ProtoSyntax::Proto2)
            || matches!(self.label, ProtoFieldLabel::Repeated)
            || matches!(
                self.ty,
                ProtoFieldType::Message(_) | ProtoFieldType::Map(_, _)
            )
    }

    /// Returns `true` when this field should be written using packed repeated encoding by default.
    #[inline]
    #[must_use]
    pub const fn is_packed_default(&self) -> bool {
        if !matches!(self.label, ProtoFieldLabel::Repeated) || !self.ty.is_packable() {
            return false;
        }
        match self.packed {
            Some(p) => p,
            None => matches!(self.syntax, ProtoSyntax::Proto3),
        }
    }
}

/// Parsed `oneof` group inside a [`ProtoMessage`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProtoOneof {
    /// `oneof` group name.
    pub name: String,
    /// Indices into [`ProtoMessage::fields`].
    pub fields: Vec<usize>,
}

/// Parsed `enum` declaration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProtoEnum {
    /// Fully qualified enum name (e.g. `pkg.Outer.Status`).
    pub full_name: String,
    /// Short declared enum name.
    pub name: String,
    /// `(value_name, number)` pairs in declaration order.
    pub values: Vec<(String, i32)>,
    /// Whether `option allow_alias = true;` was specified.
    pub allow_alias: bool,
}

impl ProtoEnum {
    /// Looks up the symbolic name for `num` (returns first match on aliases).
    #[must_use]
    pub fn name_of(&self, num: i32) -> Option<&str> {
        self.values
            .iter()
            .find(|(_, v)| *v == num)
            .map(|(n, _)| n.as_str())
    }

    /// Looks up the integer value for symbolic name `name`.
    #[must_use]
    pub fn number_of(&self, name: &str) -> Option<i32> {
        self.values.iter().find(|(n, _)| n == name).map(|(_, v)| *v)
    }
}

/// Parsed `message` declaration.
#[derive(Debug, Clone, PartialEq)]
pub struct ProtoMessage {
    /// Fully qualified message name (e.g. `pkg.Outer.Inner`).
    pub full_name: String,
    /// Short declared message name.
    pub name: String,
    /// Fields declared in this message.
    pub fields: Vec<ProtoField>,
    /// `oneof` declarations in this message.
    pub oneofs: Vec<ProtoOneof>,
    /// Indices of nested messages in [`ProtoSchema::messages`].
    pub nested_messages: Vec<usize>,
    /// Indices of nested enums in [`ProtoSchema::enums`].
    pub nested_enums: Vec<usize>,
    /// Inclusive reserved field-number ranges.
    pub reserved_numbers: Vec<(u32, u32)>,
    /// Reserved field names.
    pub reserved_names: Vec<String>,
    /// Field-number lookup index into `fields`.
    number_index: BTreeMap<u32, usize>,
    /// Field-name (`name` and `json_name`) lookup index into `fields`.
    name_index: BTreeMap<String, usize>,
}

impl ProtoMessage {
    /// Finds a field by wire tag number in `O(log F)`.
    #[inline]
    #[must_use]
    pub fn field_by_number(&self, number: u32) -> Option<&ProtoField> {
        self.number_index.get(&number).map(|&i| &self.fields[i])
    }

    /// Finds the index of a field by wire tag number in `O(log F)`.
    #[inline]
    #[must_use]
    pub fn field_index_by_number(&self, number: u32) -> Option<usize> {
        self.number_index.get(&number).copied()
    }

    /// Finds a field by declared `name` or `[json_name]` in `O(log F)`.
    #[inline]
    #[must_use]
    pub fn field_by_name(&self, name: &str) -> Option<&ProtoField> {
        self.name_index.get(name).map(|&i| &self.fields[i])
    }

    fn rebuild_index(&mut self) {
        self.number_index.clear();
        self.name_index.clear();
        for (i, f) in self.fields.iter().enumerate() {
            self.number_index.insert(f.number, i);
            self.name_index.entry(f.name.clone()).or_insert(i);
            self.name_index.entry(f.json_name.clone()).or_insert(i);
        }
    }
}

/// Compiled `.proto` schema containing all messages and enums across resolved imports.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ProtoSchema {
    /// Root file syntax edition.
    pub syntax: ProtoSyntax,
    /// Root file package name (empty if omitted).
    pub package: String,
    /// All declared messages (including nested messages).
    pub messages: Vec<ProtoMessage>,
    /// All declared enums (including nested enums).
    pub enums: Vec<ProtoEnum>,
}

impl ProtoSchema {
    /// Finds a message index by full name (with or without leading `.`) or unambiguous short name.
    #[must_use]
    pub fn find_message(&self, name: &str) -> Option<usize> {
        let q = name.trim().strip_prefix('.').unwrap_or(name.trim());
        if q.is_empty() {
            return None;
        }
        if let Some(i) = self.messages.iter().position(|m| m.full_name == q) {
            return Some(i);
        }
        if !self.package.is_empty() {
            let fq = format!("{}.{}", self.package, q);
            if let Some(i) = self.messages.iter().position(|m| m.full_name == fq) {
                return Some(i);
            }
        }
        let mut found = None;
        for (i, m) in self.messages.iter().enumerate() {
            if m.name == q {
                if found.is_some() {
                    return None;
                }
                found = Some(i);
            }
        }
        found
    }
}

/// Resolver trait supplying imported `.proto` sources without ambient filesystem access.
pub trait ProtoResolver {
    /// Returns the UTF-8 source text for `import_path`, or `Ok(None)` if not found.
    fn resolve(&mut self, import_path: &str) -> Result<Option<String>, ProtobufError>;
}

/// Default resolver rejecting all `import` statements.
#[derive(Debug, Clone, Copy, Default)]
pub struct EmptyProtoResolver;

impl ProtoResolver for EmptyProtoResolver {
    fn resolve(&mut self, _import_path: &str) -> Result<Option<String>, ProtobufError> {
        Ok(None)
    }
}

/// In-memory map-backed [`ProtoResolver`] for embedded schemas and tests.
#[derive(Debug, Clone, Default)]
pub struct MapProtoResolver {
    files: BTreeMap<String, String>,
}

impl MapProtoResolver {
    /// Creates an empty resolver.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Registers a `.proto` source file under `path` (normalized for duplicate-alias lookup).
    pub fn insert(&mut self, path: impl Into<String>, source: impl Into<String>) {
        self.files
            .insert(normalize_import_key(&path.into()), source.into());
    }
}

impl ProtoResolver for MapProtoResolver {
    fn resolve(&mut self, import_path: &str) -> Result<Option<String>, ProtobufError> {
        Ok(self.files.get(&normalize_import_key(import_path)).cloned())
    }
}

/// Parses a single `.proto` source with no external imports.
pub fn parse_proto(src: &str) -> Result<ProtoSchema, ProtobufError> {
    parse_proto_with_resolver(src, &mut EmptyProtoResolver)
}

/// Parses a `.proto` source and resolves `import` statements through `resolver`.
pub fn parse_proto_with_resolver(
    src: &str,
    resolver: &mut dyn ProtoResolver,
) -> Result<ProtoSchema, ProtobufError> {
    parse_proto_named_with_resolver("<root>", src, resolver)
}

/// Parses a named `.proto` source (enabling root self-import cycle detection) and resolves
/// `import` statements through `resolver`.
pub fn parse_proto_named_with_resolver(
    root_id: &str,
    src: &str,
    resolver: &mut dyn ProtoResolver,
) -> Result<ProtoSchema, ProtobufError> {
    let mut builder = SchemaBuilder {
        schema: ProtoSchema::default(),
        seen_type_names: BTreeSet::new(),
        visiting: BTreeSet::new(),
        loaded: BTreeSet::new(),
        resolver,
        import_count: 0,
    };
    let root_key = if root_id == "<root>" {
        String::from("<root>")
    } else {
        normalize_import_key(root_id)
    };
    let (syn, pkg) = builder.parse_file(src, &root_key, 0, true)?;
    builder.schema.syntax = syn;
    builder.schema.package = pkg;
    builder.resolve_types()?;
    for m in &mut builder.schema.messages {
        m.rebuild_index();
    }
    Ok(builder.schema)
}

/// Strips `//` and `/* ... */` comments from a `.proto` source while preserving string literals.
fn strip_proto_comments(src: &str) -> String {
    let b = src.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0usize;
    while i < b.len() {
        if b[i] == b'/' && b.get(i + 1) == Some(&b'/') {
            i += 2;
            while i < b.len() && b[i] != b'\n' {
                i += 1;
            }
        } else if b[i] == b'/' && b.get(i + 1) == Some(&b'*') {
            i += 2;
            while i + 1 < b.len() && !(b[i] == b'*' && b[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(b.len());
            out.push(b' ');
        } else if matches!(b[i], b'"' | b'\'') {
            let q = b[i];
            out.push(q);
            i += 1;
            while i < b.len() {
                let c = b[i];
                out.push(c);
                i += 1;
                if c == b'\\' && i < b.len() {
                    out.push(b[i]);
                    i += 1;
                } else if c == q {
                    break;
                }
            }
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_default()
}

/// Extracts all `import [public|weak] "..."` paths from a `.proto` source after stripping comments.
pub fn extract_proto_imports(src: &str, max_queue: usize) -> Result<Vec<String>, ProtobufError> {
    let clean = strip_proto_comments(src);
    let b = clean.as_bytes();
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < b.len() {
        if matches!(b[i], b'"' | b'\'') {
            let q = b[i];
            i += 1;
            while i < b.len() {
                if b[i] == b'\\' {
                    i += 2;
                } else if b[i] == q {
                    i += 1;
                    break;
                } else {
                    i += 1;
                }
            }
            continue;
        }
        if b[i..].starts_with(b"import")
            && (i == 0 || !(b[i - 1].is_ascii_alphanumeric() || b[i - 1] == b'_'))
            && b.get(i + 6)
                .is_some_and(|&c| c.is_ascii_whitespace() || matches!(c, b'"' | b'\''))
        {
            i += 6;
            while b.get(i).is_some_and(u8::is_ascii_whitespace) {
                i += 1;
            }
            if b[i..].starts_with(b"public")
                && b.get(i + 6)
                    .is_some_and(|&c| c.is_ascii_whitespace() || matches!(c, b'"' | b'\''))
            {
                i += 6;
            } else if b[i..].starts_with(b"weak")
                && b.get(i + 4)
                    .is_some_and(|&c| c.is_ascii_whitespace() || matches!(c, b'"' | b'\''))
            {
                i += 4;
            }
            while b.get(i).is_some_and(u8::is_ascii_whitespace) {
                i += 1;
            }
            if let Some(&q @ (b'"' | b'\'')) = b.get(i) {
                let start = i + 1;
                i += 1;
                while i < b.len() && b[i] != q {
                    if b[i] == b'\\' {
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                if i < b.len() {
                    if out.len() >= max_queue {
                        return Err(ProtobufError::LimitExceeded(
                            i as u64,
                            "too many queued proto imports",
                        ));
                    }
                    out.push(clean[start..i].to_string());
                    i += 1;
                    continue;
                }
            }
        }
        i += 1;
    }
    Ok(out)
}

fn normalize_import_key(path: &str) -> String {
    let is_abs = path.starts_with('/') || path.starts_with('\\');
    let mut parts: Vec<&str> = Vec::new();
    for seg in path.split(['/', '\\']) {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            if matches!(parts.last(), Some(&p) if p != "..") {
                parts.pop();
            } else if !is_abs {
                parts.push("..");
            }
            continue;
        }
        parts.push(seg);
    }
    let joined = parts.join("/");
    if is_abs { format!("/{joined}") } else { joined }
}

struct SchemaBuilder<'r> {
    schema: ProtoSchema,
    seen_type_names: BTreeSet<String>,
    visiting: BTreeSet<String>,
    loaded: BTreeSet<String>,
    resolver: &'r mut dyn ProtoResolver,
    import_count: usize,
}

impl SchemaBuilder<'_> {
    fn register_type_name(&mut self, full_name: &str, pos: usize) -> Result<(), ProtobufError> {
        if !self.seen_type_names.insert(full_name.to_string()) {
            return Err(ProtobufError::SchemaSyntax(
                pos as u64,
                format!("duplicate type definition '{full_name}'"),
            ));
        }
        Ok(())
    }

    fn parse_file(
        &mut self,
        src: &str,
        id: &str,
        depth: usize,
        is_root: bool,
    ) -> Result<(ProtoSyntax, String), ProtobufError> {
        if depth > DEFAULT_MAX_IMPORT_DEPTH {
            return Err(ProtobufError::LimitExceeded(0, "proto import depth"));
        }
        if !self.visiting.insert(id.to_string()) {
            return Err(ProtobufError::ImportError(format!(
                "import cycle at '{id}'"
            )));
        }
        let mut lex = Lexer::new(src);
        let mut syntax = ProtoSyntax::Proto2;
        let mut saw_syntax = false;
        let mut saw_package = false;
        let mut saw_decl = false;
        let mut pkg = String::new();
        while let Some(tok) = lex.peek()?.cloned() {
            match tok.as_ident() {
                Some("syntax") => {
                    if saw_syntax || saw_decl || saw_package {
                        return Err(lex.err("syntax must appear once at the start of the file"));
                    }
                    saw_syntax = true;
                    lex.next()?;
                    lex.expect_sym(b'=')?;
                    let s = lex.expect_string()?;
                    syntax = match s.as_str() {
                        "proto2" => ProtoSyntax::Proto2,
                        "proto3" => ProtoSyntax::Proto3,
                        other => {
                            return Err(lex.err(format!("unsupported proto syntax '{other}'")));
                        }
                    };
                    lex.expect_sym(b';')?;
                }
                Some("edition") => {
                    if saw_syntax || saw_decl || saw_package {
                        return Err(lex.err("edition must appear once at the start of the file"));
                    }
                    saw_syntax = true;
                    lex.next()?;
                    lex.expect_sym(b'=')?;
                    let _ = lex.expect_string()?;
                    syntax = ProtoSyntax::Proto3;
                    lex.expect_sym(b';')?;
                }
                Some("package") => {
                    if saw_package || saw_decl {
                        return Err(lex.err("package must appear at most once before declarations"));
                    }
                    saw_package = true;
                    lex.next()?;
                    pkg = lex.parse_full_ident()?;
                    lex.expect_sym(b';')?;
                }
                Some("import") => {
                    // Per protobuf spec, `import` may appear before `package` (only `syntax`/`edition`
                    // must precede both).
                    saw_syntax = true;
                    lex.next()?;
                    if matches!(lex.peek()?.and_then(Tok::as_ident), Some("public" | "weak")) {
                        lex.next()?;
                    }
                    let path = lex.expect_string()?;
                    lex.expect_sym(b';')?;
                    let norm_key = normalize_import_key(&path);
                    if !self.loaded.contains(&norm_key) {
                        self.import_count += 1;
                        if self.import_count > DEFAULT_MAX_IMPORTS {
                            return Err(ProtobufError::LimitExceeded(
                                lex.pos as u64,
                                "too many proto imports",
                            ));
                        }
                        if self.visiting.contains(&norm_key) {
                            return Err(ProtobufError::ImportError(format!(
                                "import cycle involving '{path}'"
                            )));
                        }
                        let imported = self.resolver.resolve(&path)?.ok_or_else(|| {
                            ProtobufError::ImportError(format!("cannot resolve import '{path}'"))
                        })?;
                        self.parse_file(&imported, &norm_key, depth + 1, false)?;
                    }
                }
                Some("option") => {
                    saw_decl = true;
                    lex.next()?;
                    skip_option_stmt(&mut lex)?;
                }
                Some("message") => {
                    saw_decl = true;
                    lex.next()?;
                    self.parse_message(&mut lex, &pkg, syntax, None, 0)?;
                }
                Some("enum") => {
                    saw_decl = true;
                    lex.next()?;
                    self.parse_enum(&mut lex, &pkg, syntax, None)?;
                }
                Some("service") => {
                    saw_decl = true;
                    lex.next()?;
                    let _ = lex.expect_bare_ident()?;
                    skip_brace_block(&mut lex, 0)?;
                }
                Some("extend") => {
                    saw_decl = true;
                    lex.next()?;
                    let _ = lex.parse_type_name()?;
                    skip_brace_block(&mut lex, 0)?;
                }
                None if tok.is_sym(b';') => {
                    lex.next()?;
                }
                _ => {
                    return Err(lex.err(format!("unexpected top-level token '{}'", tok.desc())));
                }
            }
        }
        self.visiting.remove(id);
        if !is_root {
            self.loaded.insert(id.to_string());
        }
        Ok((syntax, pkg))
    }

    fn parse_message(
        &mut self,
        lex: &mut Lexer<'_>,
        scope: &str,
        syntax: ProtoSyntax,
        parent_idx: Option<usize>,
        depth: usize,
    ) -> Result<usize, ProtobufError> {
        let name = lex.expect_bare_ident()?;
        self.parse_message_body(lex, scope, name, syntax, parent_idx, depth)
    }

    fn parse_message_body(
        &mut self,
        lex: &mut Lexer<'_>,
        scope: &str,
        name: String,
        syntax: ProtoSyntax,
        parent_idx: Option<usize>,
        depth: usize,
    ) -> Result<usize, ProtobufError> {
        if depth >= MAX_PROTO_DEPTH {
            return Err(ProtobufError::DepthExceeded(lex.pos as u64));
        }
        if self.schema.messages.len() >= MAX_PROTO_TYPES {
            return Err(ProtobufError::LimitExceeded(
                lex.pos as u64,
                "too many proto messages",
            ));
        }
        lex.expect_sym(b'{')?;
        let full_name = if scope.is_empty() {
            name.clone()
        } else {
            format!("{scope}.{name}")
        };
        self.register_type_name(&full_name, lex.pos)?;
        let msg_idx = self.schema.messages.len();
        self.schema.messages.push(ProtoMessage {
            full_name: full_name.clone(),
            name,
            fields: Vec::new(),
            oneofs: Vec::new(),
            nested_messages: Vec::new(),
            nested_enums: Vec::new(),
            reserved_numbers: Vec::new(),
            reserved_names: Vec::new(),
            number_index: BTreeMap::new(),
            name_index: BTreeMap::new(),
        });
        if let Some(p) = parent_idx {
            self.schema.messages[p].nested_messages.push(msg_idx);
        }

        let mut used_numbers = BTreeSet::new();
        let mut used_names = BTreeSet::new();
        loop {
            let Some(tok) = lex.peek()?.cloned() else {
                return Err(lex.err("unterminated message body"));
            };
            if tok.is_sym(b'}') {
                lex.next()?;
                break;
            }
            if tok.is_sym(b';') {
                lex.next()?;
                continue;
            }
            match tok.as_ident() {
                Some("message") => {
                    lex.next()?;
                    self.parse_message(lex, &full_name, syntax, Some(msg_idx), depth + 1)?;
                }
                Some("enum") => {
                    lex.next()?;
                    self.parse_enum(lex, &full_name, syntax, Some(msg_idx))?;
                }
                Some("option") => {
                    lex.next()?;
                    skip_option_stmt(lex)?;
                }
                Some("reserved") => {
                    lex.next()?;
                    self.parse_reserved(lex, msg_idx)?;
                }
                Some("extensions") => {
                    lex.next()?;
                    skip_until_semi(lex)?;
                }
                Some("extend") => {
                    lex.next()?;
                    let _ = lex.parse_type_name()?;
                    skip_brace_block(lex, depth + 1)?;
                }
                Some("oneof") => {
                    lex.next()?;
                    self.parse_oneof(lex, msg_idx, syntax, &mut used_numbers, &mut used_names)?;
                }
                Some("map") => {
                    lex.next()?;
                    let field = parse_map_field(lex, syntax)?;
                    validate_and_push_field(
                        &mut self.schema.messages[msg_idx],
                        field,
                        lex.pos,
                        &mut used_numbers,
                        &mut used_names,
                    )?;
                }
                Some("optional" | "required" | "repeated") => {
                    let lbl_tok = lex.expect_bare_ident()?;
                    let (label, explicit_opt) = match lbl_tok.as_str() {
                        "optional" => (ProtoFieldLabel::Optional, true),
                        "required" => {
                            if syntax == ProtoSyntax::Proto3 {
                                return Err(lex.err("'required' is not allowed in proto3"));
                            }
                            (ProtoFieldLabel::Required, true)
                        }
                        _ => (ProtoFieldLabel::Repeated, false),
                    };
                    if lex.peek()?.and_then(Tok::as_ident) == Some("group") {
                        if syntax == ProtoSyntax::Proto3 {
                            return Err(lex.err("'group' is not allowed in proto3"));
                        }
                        lex.next()?;
                        let gname = lex.expect_bare_ident()?;
                        if !gname.as_bytes().first().is_some_and(u8::is_ascii_uppercase) {
                            return Err(lex.err("group name must start with an uppercase letter"));
                        }
                        lex.expect_sym(b'=')?;
                        let number = lex.expect_u32()?;
                        let gmsg_idx = self.parse_message_body(
                            lex,
                            &full_name,
                            gname.clone(),
                            syntax,
                            Some(msg_idx),
                            depth + 1,
                        )?;
                        let field = ProtoField {
                            name: gname.to_ascii_lowercase(),
                            json_name: to_lower_camel(&gname.to_ascii_lowercase()),
                            number,
                            label,
                            ty: ProtoFieldType::Message(gmsg_idx),
                            packed: None,
                            default: None,
                            oneof_index: None,
                            syntax,
                            explicit_presence: true,
                            is_group: true,
                        };
                        validate_and_push_field(
                            &mut self.schema.messages[msg_idx],
                            field,
                            lex.pos,
                            &mut used_numbers,
                            &mut used_names,
                        )?;
                        continue;
                    }
                    let ty = parse_field_type(lex)?;
                    let field = parse_field_rest(
                        lex,
                        label,
                        ty,
                        None,
                        syntax,
                        syntax == ProtoSyntax::Proto2 || explicit_opt,
                    )?;
                    validate_and_push_field(
                        &mut self.schema.messages[msg_idx],
                        field,
                        lex.pos,
                        &mut used_numbers,
                        &mut used_names,
                    )?;
                }
                _ => {
                    if syntax == ProtoSyntax::Proto2 {
                        return Err(lex.err(
                            "proto2 fields require 'optional', 'required', or 'repeated' label",
                        ));
                    }
                    let ty = parse_field_type(lex)?;
                    let field =
                        parse_field_rest(lex, ProtoFieldLabel::Optional, ty, None, syntax, false)?;
                    validate_and_push_field(
                        &mut self.schema.messages[msg_idx],
                        field,
                        lex.pos,
                        &mut used_numbers,
                        &mut used_names,
                    )?;
                }
            }
        }

        // Validate reserved field numbers & names using BTreeSet lookups.
        let msg = &self.schema.messages[msg_idx];
        for &(lo, hi) in &msg.reserved_numbers {
            if let Some(&bad) = used_numbers.range(lo..=hi).next() {
                return Err(ProtobufError::InvalidFieldNumber(
                    lex.pos as u64,
                    u64::from(bad),
                ));
            }
        }
        for rn in &msg.reserved_names {
            if used_names.contains(rn) {
                return Err(lex.err(format!("field '{rn}' uses reserved name")));
            }
        }
        Ok(msg_idx)
    }

    fn parse_oneof(
        &mut self,
        lex: &mut Lexer<'_>,
        msg_idx: usize,
        syntax: ProtoSyntax,
        used_numbers: &mut BTreeSet<u32>,
        used_names: &mut BTreeSet<String>,
    ) -> Result<(), ProtobufError> {
        let name = lex.expect_bare_ident()?;
        lex.expect_sym(b'{')?;
        let oneof_idx = self.schema.messages[msg_idx].oneofs.len();
        self.schema.messages[msg_idx].oneofs.push(ProtoOneof {
            name,
            fields: Vec::new(),
        });
        loop {
            let Some(tok) = lex.peek()?.cloned() else {
                return Err(lex.err("unterminated oneof body"));
            };
            if tok.is_sym(b'}') {
                lex.next()?;
                break;
            }
            if tok.is_sym(b';') {
                lex.next()?;
                continue;
            }
            if tok.as_ident() == Some("option") {
                lex.next()?;
                skip_option_stmt(lex)?;
                continue;
            }
            let ty = parse_field_type(lex)?;
            let field = parse_field_rest(
                lex,
                ProtoFieldLabel::Optional,
                ty,
                Some(oneof_idx),
                syntax,
                true,
            )?;
            let f_idx = validate_and_push_field(
                &mut self.schema.messages[msg_idx],
                field,
                lex.pos,
                used_numbers,
                used_names,
            )?;
            self.schema.messages[msg_idx].oneofs[oneof_idx]
                .fields
                .push(f_idx);
        }
        Ok(())
    }

    fn parse_enum(
        &mut self,
        lex: &mut Lexer<'_>,
        scope: &str,
        syntax: ProtoSyntax,
        parent_msg: Option<usize>,
    ) -> Result<usize, ProtobufError> {
        if self.schema.enums.len() >= MAX_PROTO_TYPES {
            return Err(ProtobufError::LimitExceeded(
                lex.pos as u64,
                "too many proto enums",
            ));
        }
        let name = lex.expect_bare_ident()?;
        lex.expect_sym(b'{')?;
        let full_name = if scope.is_empty() {
            name.clone()
        } else {
            format!("{scope}.{name}")
        };
        self.register_type_name(&full_name, lex.pos)?;
        let mut values: Vec<(String, i32)> = Vec::new();
        let mut seen_names = BTreeSet::new();
        let mut allow_alias = false;
        loop {
            let Some(tok) = lex.peek()?.cloned() else {
                return Err(lex.err("unterminated enum"));
            };
            if tok.is_sym(b'}') {
                lex.next()?;
                break;
            }
            if tok.is_sym(b';') {
                lex.next()?;
                continue;
            }
            if tok.as_ident() == Some("option") {
                lex.next()?;
                let opt_name = lex.parse_option_name()?;
                lex.expect_sym(b'=')?;
                if opt_name == "allow_alias" {
                    let v = lex.expect_bare_ident()?;
                    allow_alias = match v.as_str() {
                        "true" => true,
                        "false" => false,
                        _ => {
                            return Err(lex.err("allow_alias option must be true or false"));
                        }
                    };
                } else {
                    skip_option_value(lex)?;
                }
                lex.expect_sym(b';')?;
                continue;
            }
            if tok.as_ident() == Some("reserved") {
                lex.next()?;
                skip_until_semi(lex)?;
                continue;
            }
            let vname = lex.expect_bare_ident()?;
            if !seen_names.insert(vname.clone()) {
                return Err(lex.err(format!("duplicate enum value name '{vname}'")));
            }
            lex.expect_sym(b'=')?;
            let vnum = lex.expect_i32()?;
            if lex.peek()?.is_some_and(|t| t.is_sym(b'[')) {
                skip_bracket_block(lex, 0)?;
            }
            lex.expect_sym(b';')?;
            values.push((vname, vnum));
        }
        if syntax == ProtoSyntax::Proto3 && values.first().is_some_and(|&(_, v)| v != 0) {
            return Err(lex.err("first enum value in proto3 must be zero"));
        }
        if !allow_alias {
            let mut seen = BTreeSet::new();
            for (_, v) in &values {
                if !seen.insert(*v) {
                    return Err(lex.err(format!("duplicate enum value {v} without allow_alias")));
                }
            }
        }
        let idx = self.schema.enums.len();
        self.schema.enums.push(ProtoEnum {
            full_name,
            name,
            values,
            allow_alias,
        });
        if let Some(p) = parent_msg {
            self.schema.messages[p].nested_enums.push(idx);
        }
        Ok(idx)
    }

    fn parse_reserved(&mut self, lex: &mut Lexer<'_>, msg_idx: usize) -> Result<(), ProtobufError> {
        let Some(first) = lex.peek()?.cloned() else {
            return Err(lex.err("expected reserved range or name"));
        };
        if matches!(first, Tok::Str(_)) {
            loop {
                let s = lex.expect_string()?;
                self.schema.messages[msg_idx].reserved_names.push(s);
                if lex.peek()?.is_some_and(|t| t.is_sym(b',')) {
                    lex.next()?;
                } else {
                    break;
                }
            }
        } else {
            loop {
                let lo = lex.expect_u32()?;
                let hi = if lex.peek()?.and_then(Tok::as_ident) == Some("to") {
                    lex.next()?;
                    if lex.peek()?.and_then(Tok::as_ident) == Some("max") {
                        lex.next()?;
                        MAX_FIELD_NUMBER
                    } else {
                        lex.expect_u32()?
                    }
                } else {
                    lo
                };
                if lo == 0 || hi < lo || hi > MAX_FIELD_NUMBER {
                    return Err(lex.err("invalid reserved field number range"));
                }
                self.schema.messages[msg_idx]
                    .reserved_numbers
                    .push((lo, hi));
                if lex.peek()?.is_some_and(|t| t.is_sym(b',')) {
                    lex.next()?;
                } else {
                    break;
                }
            }
        }
        lex.expect_sym(b';')
    }

    fn resolve_types(&mut self) -> Result<(), ProtobufError> {
        let msg_map: BTreeMap<String, usize> = self
            .schema
            .messages
            .iter()
            .enumerate()
            .map(|(i, m)| (m.full_name.clone(), i))
            .collect();
        let enum_map: BTreeMap<String, usize> = self
            .schema
            .enums
            .iter()
            .enumerate()
            .map(|(i, e)| (e.full_name.clone(), i))
            .collect();

        for i in 0..self.schema.messages.len() {
            let scope = self.schema.messages[i].full_name.clone();
            let mut fields = core::mem::take(&mut self.schema.messages[i].fields);
            for f in &mut fields {
                resolve_one_type(&mut f.ty, &scope, &msg_map, &enum_map)?;
            }
            self.schema.messages[i].fields = fields;
        }
        Ok(())
    }
}

fn resolve_one_type(
    ty: &mut ProtoFieldType,
    scope: &str,
    msg_map: &BTreeMap<String, usize>,
    enum_map: &BTreeMap<String, usize>,
) -> Result<(), ProtobufError> {
    match ty {
        ProtoFieldType::Map(_, val) => resolve_one_type(val, scope, msg_map, enum_map),
        ProtoFieldType::Unresolved(raw) => {
            if let Some(abs) = raw.strip_prefix('.') {
                if let Some(&idx) = msg_map.get(abs) {
                    *ty = ProtoFieldType::Message(idx);
                    return Ok(());
                }
                if let Some(&idx) = enum_map.get(abs) {
                    *ty = ProtoFieldType::Enum(idx);
                    return Ok(());
                }
                return Err(ProtobufError::SchemaSyntax(
                    0,
                    format!("unresolved type '.{abs}'"),
                ));
            }
            let mut cur = scope;
            loop {
                let candidate = if cur.is_empty() {
                    raw.clone()
                } else {
                    format!("{cur}.{raw}")
                };
                if let Some(&idx) = msg_map.get(&candidate) {
                    *ty = ProtoFieldType::Message(idx);
                    return Ok(());
                }
                if let Some(&idx) = enum_map.get(&candidate) {
                    *ty = ProtoFieldType::Enum(idx);
                    return Ok(());
                }
                if cur.is_empty() {
                    break;
                }
                cur = cur.rsplit_once('.').map_or("", |(p, _)| p);
            }
            Err(ProtobufError::SchemaSyntax(
                0,
                format!("unresolved type '{raw}' in scope '{scope}'"),
            ))
        }
        _ => Ok(()),
    }
}

fn validate_and_push_field(
    msg: &mut ProtoMessage,
    field: ProtoField,
    pos: usize,
    used_numbers: &mut BTreeSet<u32>,
    used_names: &mut BTreeSet<String>,
) -> Result<usize, ProtobufError> {
    if msg.fields.len() >= MAX_PROTO_FIELDS {
        return Err(ProtobufError::LimitExceeded(
            pos as u64,
            "too many fields in proto message",
        ));
    }
    if field.number == 0
        || field.number > MAX_FIELD_NUMBER
        || (RESERVED_RANGE_START..=RESERVED_RANGE_END).contains(&field.number)
    {
        return Err(ProtobufError::InvalidFieldNumber(
            pos as u64,
            u64::from(field.number),
        ));
    }
    if !used_numbers.insert(field.number) {
        return Err(ProtobufError::InvalidFieldNumber(
            pos as u64,
            u64::from(field.number),
        ));
    }
    if !used_names.insert(field.name.clone()) {
        return Err(ProtobufError::SchemaSyntax(
            pos as u64,
            format!("duplicate field name '{}'", field.name),
        ));
    }
    let idx = msg.fields.len();
    msg.fields.push(field);
    Ok(idx)
}

fn parse_field_type(lex: &mut Lexer<'_>) -> Result<ProtoFieldType, ProtobufError> {
    let raw = lex.parse_type_name()?;
    if !raw.contains('.')
        && let Some(sc) = ProtoScalarType::from_name(&raw)
    {
        return Ok(ProtoFieldType::Scalar(sc));
    }
    Ok(ProtoFieldType::Unresolved(raw))
}

fn parse_map_field(lex: &mut Lexer<'_>, syntax: ProtoSyntax) -> Result<ProtoField, ProtobufError> {
    lex.expect_sym(b'<')?;
    let key_name = lex.expect_bare_ident()?;
    let key_ty = ProtoScalarType::from_name(&key_name)
        .filter(|s| s.is_valid_map_key())
        .ok_or_else(|| lex.err(format!("invalid map key type '{key_name}'")))?;
    lex.expect_sym(b',')?;
    let val_ty = parse_field_type(lex)?;
    lex.expect_sym(b'>')?;
    parse_field_rest(
        lex,
        ProtoFieldLabel::Repeated,
        ProtoFieldType::Map(key_ty, Box::new(val_ty)),
        None,
        syntax,
        false,
    )
}

fn parse_field_rest(
    lex: &mut Lexer<'_>,
    label: ProtoFieldLabel,
    ty: ProtoFieldType,
    oneof_index: Option<usize>,
    syntax: ProtoSyntax,
    explicit_presence: bool,
) -> Result<ProtoField, ProtobufError> {
    let name = lex.expect_bare_ident()?;
    lex.expect_sym(b'=')?;
    let number = lex.expect_u32()?;
    let mut packed = None;
    let mut default = None;
    let mut json_name = to_lower_camel(&name);
    if lex.peek()?.is_some_and(|t| t.is_sym(b'[')) {
        lex.next()?;
        loop {
            let opt_name = lex.parse_option_name()?;
            lex.expect_sym(b'=')?;
            match opt_name.as_str() {
                "packed" => {
                    let v = lex.expect_bare_ident()?;
                    packed = match v.as_str() {
                        "true" => Some(true),
                        "false" => Some(false),
                        _ => return Err(lex.err("expected true or false for packed option")),
                    };
                }
                "json_name" => {
                    json_name = lex.expect_string()?;
                }
                "default" => {
                    if syntax == ProtoSyntax::Proto3 {
                        return Err(lex.err("explicit default values are not allowed in proto3"));
                    }
                    default = Some(parse_default_value(lex, &ty)?);
                }
                _ => {
                    skip_option_value(lex)?;
                }
            }
            if lex.peek()?.is_some_and(|t| t.is_sym(b',')) {
                lex.next()?;
            } else {
                break;
            }
        }
        lex.expect_sym(b']')?;
    }
    lex.expect_sym(b';')?;
    Ok(ProtoField {
        name,
        json_name,
        number,
        label,
        ty,
        packed,
        default,
        oneof_index,
        syntax,
        explicit_presence,
        is_group: false,
    })
}

fn parse_default_value(
    lex: &mut Lexer<'_>,
    ty: &ProtoFieldType,
) -> Result<ProtoDefaultValue, ProtobufError> {
    let Some(tok) = lex.peek()?.cloned() else {
        return Err(lex.err("expected default value"));
    };
    match ty {
        ProtoFieldType::Scalar(ProtoScalarType::Bool) => {
            let id = lex.expect_bare_ident()?;
            match id.as_str() {
                "true" => Ok(ProtoDefaultValue::Bool(true)),
                "false" => Ok(ProtoDefaultValue::Bool(false)),
                _ => Err(lex.err("invalid bool default")),
            }
        }
        ProtoFieldType::Scalar(ProtoScalarType::String) => {
            Ok(ProtoDefaultValue::String(lex.expect_string()?))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Bytes) => {
            Ok(ProtoDefaultValue::Bytes(lex.expect_bytes()?))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Float | ProtoScalarType::Double) => {
            let v = lex.expect_f64()?;
            Ok(ProtoDefaultValue::Float(v))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Uint32 | ProtoScalarType::Fixed32) => {
            let v = lex.expect_u64()?;
            u32::try_from(v).map_err(|_| lex.err("default overflows u32"))?;
            Ok(ProtoDefaultValue::Uint(v))
        }
        ProtoFieldType::Scalar(ProtoScalarType::Uint64 | ProtoScalarType::Fixed64) => {
            Ok(ProtoDefaultValue::Uint(lex.expect_u64()?))
        }
        ProtoFieldType::Scalar(
            ProtoScalarType::Int32 | ProtoScalarType::Sint32 | ProtoScalarType::Sfixed32,
        ) => {
            let v = lex.expect_i64()?;
            i32::try_from(v).map_err(|_| lex.err("default out of i32 range"))?;
            Ok(ProtoDefaultValue::Int(v))
        }
        ProtoFieldType::Scalar(_) => Ok(ProtoDefaultValue::Int(lex.expect_i64()?)),
        _ => match tok {
            Tok::Str(_) => Ok(ProtoDefaultValue::String(lex.expect_string()?)),
            Tok::Ident(_) => Ok(ProtoDefaultValue::Enum(lex.expect_bare_ident()?)),
            _ => Ok(ProtoDefaultValue::Int(lex.expect_i64()?)),
        },
    }
}

fn to_lower_camel(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut upper_next = false;
    for c in s.chars() {
        if c == '_' {
            upper_next = true;
        } else if upper_next {
            for uc in c.to_uppercase() {
                out.push(uc);
            }
            upper_next = false;
        } else {
            out.push(c);
        }
    }
    out
}

fn skip_option_stmt(lex: &mut Lexer<'_>) -> Result<(), ProtobufError> {
    let _ = lex.parse_option_name()?;
    lex.expect_sym(b'=')?;
    skip_option_value(lex)?;
    lex.expect_sym(b';')
}

fn skip_option_value(lex: &mut Lexer<'_>) -> Result<(), ProtobufError> {
    let Some(tok) = lex.peek()?.cloned() else {
        return Err(lex.err("expected option value"));
    };
    if tok.is_sym(b'{') {
        skip_delim_block(lex, b'{', b'}', 0)?;
        return Ok(());
    }
    if tok.is_sym(b'<') {
        skip_delim_block(lex, b'<', b'>', 0)?;
        return Ok(());
    }
    if tok.is_sym(b'[') {
        skip_bracket_block(lex, 0)?;
        return Ok(());
    }
    if matches!(tok, Tok::Str(_)) {
        // Consume concatenated string literals (`"a" "b"`).
        let _ = lex.next()?;
        while matches!(lex.peek()?, Some(Tok::Str(_))) {
            let _ = lex.next()?;
        }
        return Ok(());
    }
    if tok.is_sym(b'-') || tok.is_sym(b'+') {
        lex.next()?;
        let _ = lex
            .next()?
            .ok_or_else(|| lex.err("expected option value after sign"))?;
        return Ok(());
    }
    if tok.is_sym(b'.') || matches!(tok, Tok::Ident(_)) {
        // Qualified identifier (e.g. `foo.bar.Baz` or `.pkg.Val`).
        let _ = lex.parse_type_name()?;
        return Ok(());
    }
    let _ = lex
        .next()?
        .ok_or_else(|| lex.err("expected option value"))?;
    Ok(())
}

fn skip_brace_block(lex: &mut Lexer<'_>, base_depth: usize) -> Result<(), ProtobufError> {
    skip_delim_block(lex, b'{', b'}', base_depth)
}

fn skip_delim_block(
    lex: &mut Lexer<'_>,
    open: u8,
    close: u8,
    base_depth: usize,
) -> Result<(), ProtobufError> {
    lex.expect_sym(open)?;
    let mut depth = 1usize;
    while depth > 0 {
        let tok = lex
            .next()?
            .ok_or_else(|| lex.err(format!("unclosed '{}'", char::from(open))))?;
        if tok.is_sym(open) {
            depth += 1;
            if base_depth + depth > MAX_PROTO_DEPTH {
                return Err(ProtobufError::DepthExceeded(lex.pos as u64));
            }
        } else if tok.is_sym(close) {
            depth -= 1;
        }
    }
    Ok(())
}

fn skip_bracket_block(lex: &mut Lexer<'_>, base_depth: usize) -> Result<(), ProtobufError> {
    lex.expect_sym(b'[')?;
    let mut depth = 1usize;
    while depth > 0 {
        let tok = lex.next()?.ok_or_else(|| lex.err("unclosed '['"))?;
        if tok.is_sym(b'[') {
            depth += 1;
            if base_depth + depth > MAX_PROTO_DEPTH {
                return Err(ProtobufError::DepthExceeded(lex.pos as u64));
            }
        } else if tok.is_sym(b']') {
            depth -= 1;
        }
    }
    Ok(())
}

fn skip_until_semi(lex: &mut Lexer<'_>) -> Result<(), ProtobufError> {
    loop {
        let tok = lex.next()?.ok_or_else(|| lex.err("expected ';'"))?;
        if tok.is_sym(b';') {
            return Ok(());
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Tok {
    Ident(String),
    Number(String),
    Str(Vec<u8>),
    Sym(u8),
}

impl Tok {
    fn as_ident(&self) -> Option<&str> {
        match self {
            Self::Ident(s) => Some(s.as_str()),
            _ => None,
        }
    }
    fn is_sym(&self, b: u8) -> bool {
        matches!(self, Self::Sym(c) if *c == b)
    }
    fn desc(&self) -> String {
        match self {
            Self::Ident(s) | Self::Number(s) => s.clone(),
            Self::Str(b) => format!("{:?}", String::from_utf8_lossy(b)),
            Self::Sym(c) => format!("{}", char::from(*c)),
        }
    }
}

struct Lexer<'a> {
    b: &'a [u8],
    pos: usize,
    peeked: Option<Tok>,
}

impl<'a> Lexer<'a> {
    fn new(src: &'a str) -> Self {
        Self {
            b: src.as_bytes(),
            pos: 0,
            peeked: None,
        }
    }

    fn err(&self, msg: impl Into<String>) -> ProtobufError {
        ProtobufError::SchemaSyntax(self.pos as u64, msg.into())
    }

    fn skip_ws(&mut self) -> Result<(), ProtobufError> {
        while self.pos < self.b.len() {
            match self.b[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                b'/' if self.b.get(self.pos + 1) == Some(&b'/') => {
                    self.pos += 2;
                    while self.pos < self.b.len() && self.b[self.pos] != b'\n' {
                        self.pos += 1;
                    }
                }
                b'/' if self.b.get(self.pos + 1) == Some(&b'*') => {
                    self.pos += 2;
                    let mut closed = false;
                    while self.pos + 1 < self.b.len() {
                        if self.b[self.pos] == b'*' && self.b[self.pos + 1] == b'/' {
                            self.pos += 2;
                            closed = true;
                            break;
                        }
                        self.pos += 1;
                    }
                    if !closed {
                        return Err(self.err("unterminated block comment"));
                    }
                }
                _ => break,
            }
        }
        Ok(())
    }

    fn read_tok(&mut self) -> Result<Option<Tok>, ProtobufError> {
        self.skip_ws()?;
        if self.pos >= self.b.len() {
            return Ok(None);
        }
        let c = self.b[self.pos];
        if c == b'"' || c == b'\'' {
            let bytes = self.read_string_bytes(c)?;
            return Ok(Some(Tok::Str(bytes)));
        }
        if c.is_ascii_digit()
            || (c == b'.' && self.b.get(self.pos + 1).is_some_and(u8::is_ascii_digit))
        {
            let start = self.pos;
            while self.pos < self.b.len()
                && (self.b[self.pos].is_ascii_alphanumeric()
                    || matches!(self.b[self.pos], b'.' | b'_'))
            {
                if matches!(self.b[self.pos], b'e' | b'E')
                    && !(self.b[start..].starts_with(b"0x") || self.b[start..].starts_with(b"0X"))
                    && self
                        .b
                        .get(self.pos + 1)
                        .is_some_and(|&n| matches!(n, b'+' | b'-'))
                {
                    self.pos += 2;
                    continue;
                }
                self.pos += 1;
            }
            let s = core::str::from_utf8(&self.b[start..self.pos])
                .map_err(|_| self.err("invalid UTF-8"))?;
            return Ok(Some(Tok::Number(s.to_string())));
        }
        if c.is_ascii_alphabetic() || c == b'_' {
            let start = self.pos;
            while self.pos < self.b.len()
                && (self.b[self.pos].is_ascii_alphanumeric() || self.b[self.pos] == b'_')
            {
                self.pos += 1;
            }
            let s = core::str::from_utf8(&self.b[start..self.pos])
                .map_err(|_| self.err("invalid UTF-8"))?;
            return Ok(Some(Tok::Ident(s.to_string())));
        }
        self.pos += 1;
        Ok(Some(Tok::Sym(c)))
    }

    fn read_string_bytes(&mut self, q: u8) -> Result<Vec<u8>, ProtobufError> {
        self.pos += 1;
        let mut out = Vec::new();
        while self.pos < self.b.len() {
            let c = self.b[self.pos];
            self.pos += 1;
            if c == q {
                return Ok(out);
            }
            if c == b'\n' {
                return Err(self.err("unterminated string literal"));
            }
            if c == b'\\' {
                let esc = *self
                    .b
                    .get(self.pos)
                    .ok_or_else(|| self.err("unterminated escape"))?;
                self.pos += 1;
                match esc {
                    b'a' => out.push(0x07),
                    b'b' => out.push(0x08),
                    b'f' => out.push(0x0C),
                    b'n' => out.push(b'\n'),
                    b'r' => out.push(b'\r'),
                    b't' => out.push(b'\t'),
                    b'v' => out.push(0x0B),
                    b'\\' => out.push(b'\\'),
                    b'\'' => out.push(b'\''),
                    b'"' => out.push(b'"'),
                    b'?' => out.push(b'?'),
                    b'x' | b'X' => {
                        let (val, used) = parse_hex_run(&self.b[self.pos..], 2, false, self.pos)?;
                        self.pos += used;
                        out.push(val as u8);
                    }
                    b'u' => {
                        let (cp, used) = parse_hex_run(&self.b[self.pos..], 4, true, self.pos)?;
                        self.pos += used;
                        let full_cp = if (0xD800..=0xDBFF).contains(&cp) {
                            if self.b.get(self.pos) != Some(&b'\\')
                                || self.b.get(self.pos + 1) != Some(&b'u')
                            {
                                return Err(self.err("unpaired UTF-16 high surrogate"));
                            }
                            self.pos += 2;
                            let (lo, lo_used) =
                                parse_hex_run(&self.b[self.pos..], 4, true, self.pos)?;
                            self.pos += lo_used;
                            if !(0xDC00..=0xDFFF).contains(&lo) {
                                return Err(self.err("invalid UTF-16 low surrogate"));
                            }
                            0x10_000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                        } else {
                            cp
                        };
                        let ch = char::from_u32(full_cp)
                            .ok_or_else(|| self.err("invalid Unicode escape"))?;
                        let mut tmp = [0u8; 4];
                        out.extend_from_slice(ch.encode_utf8(&mut tmp).as_bytes());
                    }
                    b'U' => {
                        let (cp, used) = parse_hex_run(&self.b[self.pos..], 8, true, self.pos)?;
                        self.pos += used;
                        let ch = char::from_u32(cp)
                            .ok_or_else(|| self.err("invalid \\U Unicode escape"))?;
                        let mut tmp = [0u8; 4];
                        out.extend_from_slice(ch.encode_utf8(&mut tmp).as_bytes());
                    }
                    b'0'..=b'7' => {
                        let mut val = u32::from(esc - b'0');
                        for _ in 0..2 {
                            if let Some(&d @ b'0'..=b'7') = self.b.get(self.pos) {
                                val = val * 8 + u32::from(d - b'0');
                                self.pos += 1;
                            } else {
                                break;
                            }
                        }
                        if val > 255 {
                            return Err(self.err("octal escape out of range"));
                        }
                        out.push(val as u8);
                    }
                    _ => return Err(self.err(format!("invalid escape '\\{}'", char::from(esc)))),
                }
            } else {
                out.push(c);
            }
        }
        Err(self.err("unterminated string literal"))
    }

    fn peek(&mut self) -> Result<Option<&Tok>, ProtobufError> {
        if self.peeked.is_none() {
            self.peeked = self.read_tok()?;
        }
        Ok(self.peeked.as_ref())
    }

    fn next(&mut self) -> Result<Option<Tok>, ProtobufError> {
        if let Some(t) = self.peeked.take() {
            Ok(Some(t))
        } else {
            self.read_tok()
        }
    }

    fn expect_sym(&mut self, sym: u8) -> Result<(), ProtobufError> {
        match self.next()? {
            Some(Tok::Sym(c)) if c == sym => Ok(()),
            other => Err(self.err(format!(
                "expected '{}', got {}",
                char::from(sym),
                other.map_or_else(|| "EOF".into(), |t| t.desc())
            ))),
        }
    }

    fn expect_bare_ident(&mut self) -> Result<String, ProtobufError> {
        match self.next()? {
            Some(Tok::Ident(s)) => Ok(s),
            other => Err(self.err(format!(
                "expected identifier, got {}",
                other.map_or_else(|| "EOF".into(), |t| t.desc())
            ))),
        }
    }

    fn expect_num_raw(&mut self) -> Result<String, ProtobufError> {
        match self.next()? {
            Some(Tok::Number(s)) | Some(Tok::Ident(s)) => Ok(s),
            other => Err(self.err(format!(
                "expected number, got {}",
                other.map_or_else(|| "EOF".into(), |t| t.desc())
            ))),
        }
    }

    fn expect_bytes(&mut self) -> Result<Vec<u8>, ProtobufError> {
        let mut out = match self.next()? {
            Some(Tok::Str(b)) => b,
            other => {
                return Err(self.err(format!(
                    "expected string literal, got {}",
                    other.map_or_else(|| "EOF".into(), |t| t.desc())
                )));
            }
        };
        // Support adjacent concatenated string literals (`"a" "b"`).
        while matches!(self.peek()?, Some(Tok::Str(_))) {
            if let Some(Tok::Str(more)) = self.next()? {
                out.extend_from_slice(&more);
            }
        }
        Ok(out)
    }

    fn expect_string(&mut self) -> Result<String, ProtobufError> {
        let bytes = self.expect_bytes()?;
        String::from_utf8(bytes).map_err(|_| ProtobufError::InvalidUtf8(self.pos as u64))
    }

    fn parse_full_ident(&mut self) -> Result<String, ProtobufError> {
        let mut s = self.expect_bare_ident()?;
        while self.peek()?.is_some_and(|t| t.is_sym(b'.')) {
            self.next()?;
            s.push('.');
            s.push_str(&self.expect_bare_ident()?);
        }
        Ok(s)
    }

    fn parse_type_name(&mut self) -> Result<String, ProtobufError> {
        let mut s = String::new();
        if self.peek()?.is_some_and(|t| t.is_sym(b'.')) {
            self.next()?;
            s.push('.');
        }
        s.push_str(&self.expect_bare_ident()?);
        while self.peek()?.is_some_and(|t| t.is_sym(b'.')) {
            self.next()?;
            s.push('.');
            s.push_str(&self.expect_bare_ident()?);
        }
        Ok(s)
    }

    fn parse_option_name(&mut self) -> Result<String, ProtobufError> {
        let mut out = String::new();
        loop {
            if self.peek()?.is_some_and(|t| t.is_sym(b'(')) {
                self.next()?;
                out.push('(');
                out.push_str(&self.parse_type_name()?);
                self.expect_sym(b')')?;
                out.push(')');
            } else {
                out.push_str(&self.expect_bare_ident()?);
            }
            if self.peek()?.is_some_and(|t| t.is_sym(b'.')) {
                self.next()?;
                out.push('.');
            } else {
                break;
            }
        }
        Ok(out)
    }

    fn expect_u64(&mut self) -> Result<u64, ProtobufError> {
        let raw = self.expect_num_raw()?;
        parse_proto_u64(&raw).ok_or_else(|| self.err(format!("invalid unsigned integer '{raw}'")))
    }

    fn expect_u32(&mut self) -> Result<u32, ProtobufError> {
        let v = self.expect_u64()?;
        u32::try_from(v).map_err(|_| self.err(format!("integer {v} out of u32 range")))
    }

    fn expect_i64(&mut self) -> Result<i64, ProtobufError> {
        let neg = if self.peek()?.is_some_and(|t| t.is_sym(b'-')) {
            self.next()?;
            true
        } else {
            if self.peek()?.is_some_and(|t| t.is_sym(b'+')) {
                self.next()?;
            }
            false
        };
        let raw = self.expect_num_raw()?;
        let mag =
            parse_proto_u64(&raw).ok_or_else(|| self.err(format!("invalid integer '{raw}'")))?;
        if neg {
            if mag == (i64::MAX as u64) + 1 {
                Ok(i64::MIN)
            } else {
                i64::try_from(mag)
                    .map(|v| -v)
                    .map_err(|_| self.err("integer underflow"))
            }
        } else {
            i64::try_from(mag).map_err(|_| self.err("integer overflow"))
        }
    }

    fn expect_i32(&mut self) -> Result<i32, ProtobufError> {
        let v = self.expect_i64()?;
        i32::try_from(v).map_err(|_| self.err(format!("integer {v} out of i32 range")))
    }

    fn expect_f64(&mut self) -> Result<f64, ProtobufError> {
        let neg = if self.peek()?.is_some_and(|t| t.is_sym(b'-')) {
            self.next()?;
            true
        } else {
            if self.peek()?.is_some_and(|t| t.is_sym(b'+')) {
                self.next()?;
            }
            false
        };
        let raw = self.expect_num_raw()?;
        let trimmed = raw.strip_suffix(['f', 'F']).unwrap_or(&raw);
        let v = match raw.as_str() {
            "inf" | "infinity" => f64::INFINITY,
            "nan" => f64::NAN,
            _ => trimmed
                .parse::<f64>()
                .map_err(|_| self.err(format!("invalid float '{raw}'")))?,
        };
        Ok(if neg { -v } else { v })
    }
}

fn parse_proto_u64(s: &str) -> Option<u64> {
    if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        u64::from_str_radix(hex, 16).ok()
    } else if s.len() > 1 && s.starts_with('0') {
        if s.bytes().all(|b| (b'0'..=b'7').contains(&b)) {
            u64::from_str_radix(&s[1..], 8).ok()
        } else {
            None
        }
    } else {
        s.parse::<u64>().ok()
    }
}

fn parse_hex_run(
    b: &[u8],
    max: usize,
    exact: bool,
    offset: usize,
) -> Result<(u32, usize), ProtobufError> {
    let mut val = 0u32;
    let mut used = 0usize;
    while used < max {
        let Some(&c) = b.get(used) else { break };
        let d = hex_nibble(c);
        if d == 0xFF {
            break;
        }
        val = (val << 4) | u32::from(d);
        used += 1;
    }
    if used == 0 || (exact && used != max) {
        return Err(ProtobufError::SchemaSyntax(
            offset as u64,
            "invalid hex escape".into(),
        ));
    }
    Ok((val, used))
}
