//! Pure-Rust Protocol Buffers (`.proto` proto2/proto3 schema parser, binary wire decoder/encoder)
//! and TextFormat (`.textproto` parser, writer, and optional lossless CST editor)
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

#[cfg(feature = "cst")]
pub(crate) mod cst;
pub(crate) mod proto;
pub(crate) mod textproto;
pub(crate) mod wire;

#[cfg(test)]
mod tests;

use alloc::format;
use alloc::string::String;
use core::fmt;

use crate::model::{ParseError, SourceError, SourceErrorKind};

pub use proto::{
    EmptyProtoResolver, MapProtoResolver, ProtoDefaultValue, ProtoEnum, ProtoField,
    ProtoFieldLabel, ProtoFieldType, ProtoMessage, ProtoOneof, ProtoResolver, ProtoScalarType,
    ProtoSchema, ProtoSyntax, extract_proto_imports, parse_proto,
};
pub use textproto::{TextprotoWriter, parse_textproto, validate_textproto};
pub use wire::{
    ProtobufWriter, encode_wire_schemaless, encode_wire_typed, parse_wire, parse_wire_typed,
    validate_wire,
};

#[cfg(feature = "cst")]
pub(crate) use cst::parse_textproto_cst_offset;
#[cfg(feature = "cst")]
pub use cst::{TextprotoCstAdapter, parse_textproto_cst, project_textproto_tape};

/// Default maximum nesting depth for wire binary and textproto decoding.
pub const DEFAULT_MAX_DEPTH: usize = 128;
/// Default maximum decoded payload byte limit (`256 MiB`).
pub const DEFAULT_MAX_BYTES: usize = 256 * 1024 * 1024;
/// Default maximum import recursion depth for `.proto` schemas.
pub const DEFAULT_MAX_IMPORT_DEPTH: usize = 32;
/// Default maximum number of imported `.proto` files per schema parse.
pub const DEFAULT_MAX_IMPORTS: usize = 64;

/// Default maximum nesting depth for `.proto` message/enum/block definitions.
pub const MAX_PROTO_DEPTH: usize = 64;
/// Default maximum number of messages or enums in a compiled `.proto` schema.
pub const MAX_PROTO_TYPES: usize = 4_096;
/// Default maximum number of fields inside a single `.proto` message.
pub const MAX_PROTO_FIELDS: usize = 16_384;

/// Configuration options controlling protobuf wire, schema, and textproto parsing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProtobufOptions {
    /// Maximum nested message/group depth (default `128`).
    pub max_depth: usize,
    /// Optional upper bound on emitted tree tape nodes (`0` = unlimited).
    pub max_nodes: usize,
    /// Maximum length-delimited payload byte count (default `256 MiB`, capped at `i32::MAX`).
    pub max_bytes: usize,
    /// Preserve unknown wire fields under decimal field-number keys (default `true`).
    pub preserve_unknown_fields: bool,
    /// Emit unset proto2 `[default = ...]` or proto3 zero defaults in typed mode (default `false`).
    pub emit_defaults: bool,
}

impl Default for ProtobufOptions {
    #[inline]
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_MAX_DEPTH,
            max_nodes: 0,
            max_bytes: DEFAULT_MAX_BYTES,
            preserve_unknown_fields: true,
            emit_defaults: false,
        }
    }
}

/// Error returned by `.proto` schema parsing, wire binary decoding/encoding, or textproto codecs.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum ProtobufError {
    /// Encountered unexpected end of input at `offset`.
    UnexpectedEof(u64),
    /// Malformed `.proto` schema definition or syntax error.
    SchemaSyntax(u64, String),
    /// Requested `.proto` message type was not found in the schema.
    UnknownMessage(String),
    /// Imported `.proto` file could not be resolved or formed a cycle.
    ImportError(String),
    /// Invalid wire type (such as `6` or `7`) or mismatched wire type for a typed field.
    InvalidWireType(u64, u8),
    /// Varint exceeded 10 bytes or overflowed 64 bits.
    InvalidVarint(u64),
    /// Field number was `0`, exceeded `536_870_911`, or collided with a reserved range.
    InvalidFieldNumber(u64, u64),
    /// Length-delimited payload length exceeded remaining input or limit.
    InvalidLength(u64),
    /// Unmatched or unclosed wire group (`start_group` / `end_group`).
    InvalidGroup(u64),
    /// Invalid UTF-8 encountered in a `string` field or textproto source.
    InvalidUtf8(u64),
    /// Nesting depth exceeded `max_depth`.
    DepthExceeded(u64),
    /// Node count, byte cap, or import count exceeded configured limit.
    LimitExceeded(u64, &'static str),
    /// Syntax error in `.textproto` input.
    TextprotoSyntax(u64, String),
    /// Value could not be encoded for the target protobuf field or wire type.
    EncodeError(String),
    /// Underlying tape builder error.
    Parse(ParseError),
}

impl fmt::Display for ProtobufError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnexpectedEof(o) => write!(f, "unexpected end of protobuf input at byte {o}"),
            Self::SchemaSyntax(o, m) => write!(f, "proto schema error at byte {o}: {m}"),
            Self::UnknownMessage(m) => write!(f, "unknown protobuf message '{m}'"),
            Self::ImportError(m) => write!(f, "proto import error: {m}"),
            Self::InvalidWireType(o, wt) => write!(f, "invalid wire type {wt} at byte {o}"),
            Self::InvalidVarint(o) => write!(f, "invalid varint at byte {o}"),
            Self::InvalidFieldNumber(o, n) => write!(f, "invalid field number {n} at byte {o}"),
            Self::InvalidLength(o) => write!(f, "invalid length-delimited field at byte {o}"),
            Self::InvalidGroup(o) => write!(f, "unmatched protobuf group delimiter at byte {o}"),
            Self::InvalidUtf8(o) => write!(f, "invalid UTF-8 at byte {o}"),
            Self::DepthExceeded(o) => write!(f, "protobuf nesting depth exceeded at byte {o}"),
            Self::LimitExceeded(o, m) => write!(f, "protobuf limit exceeded at byte {o}: {m}"),
            Self::TextprotoSyntax(o, m) => write!(f, "textproto syntax error at byte {o}: {m}"),
            Self::EncodeError(m) => write!(f, "protobuf encode error: {m}"),
            Self::Parse(e) => write!(f, "protobuf tape error: {e}"),
        }
    }
}

impl core::error::Error for ProtobufError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Parse(e) => Some(e),
            _ => None,
        }
    }
}

impl From<ParseError> for ProtobufError {
    #[inline]
    fn from(e: ParseError) -> Self {
        Self::Parse(e)
    }
}

impl ProtobufError {
    /// Converts this error into a [`SourceError`] tagged with `format_name`.
    #[must_use]
    pub fn into_source_error(self, format_name: &'static str) -> SourceError {
        let off = match &self {
            Self::UnexpectedEof(o)
            | Self::SchemaSyntax(o, _)
            | Self::InvalidWireType(o, _)
            | Self::InvalidVarint(o)
            | Self::InvalidFieldNumber(o, _)
            | Self::InvalidLength(o)
            | Self::InvalidGroup(o)
            | Self::InvalidUtf8(o)
            | Self::DepthExceeded(o)
            | Self::LimitExceeded(o, _)
            | Self::TextprotoSyntax(o, _) => Some(*o),
            _ => None,
        };
        let kind = match &self {
            Self::LimitExceeded(_, _) | Self::DepthExceeded(_) => SourceErrorKind::OutOfMemory,
            Self::EncodeError(_) => SourceErrorKind::TypeMismatch,
            _ => SourceErrorKind::Corrupt,
        };
        let mut se = SourceError::new(format_name, kind, format!("{self}"));
        if let Some(o) = off {
            se = se.with_offset(o);
        }
        se
    }
}

impl From<ProtobufError> for SourceError {
    fn from(e: ProtobufError) -> Self {
        e.into_source_error("protobuf")
    }
}

/// Shared zero-DOM [`TapeSink`] emitter used by both binary wire and textproto decoders.
pub(crate) struct TapeSinkEmitter<'a, 'src> {
    pub(crate) sink: &'a mut crate::model::TapeSink<'src>,
    pub(crate) regs: &'a mut <crate::model::TapeSink<'src> as crate::model::DemandSink>::Regs,
}

impl<'src> TapeSinkEmitter<'_, 'src> {
    #[inline(always)]
    pub(crate) fn check(
        &mut self,
        (nr, act): (
            <crate::model::TapeSink<'src> as crate::model::DemandSink>::Regs,
            crate::model::SinkAction,
        ),
    ) -> Result<(), ProtobufError> {
        *self.regs = nr;
        if act == crate::model::SinkAction::Continue {
            Ok(())
        } else {
            Err(ProtobufError::LimitExceeded(0, "tape node limit exceeded"))
        }
    }

    #[inline]
    pub(crate) fn open(&mut self, k: crate::model::NodeKind) -> Result<(), ProtobufError> {
        use crate::model::DemandSink;
        let r = self
            .sink
            .on_open(*self.regs, 0, k, crate::model::NodeRole::Value);
        self.check(r)
    }

    #[inline]
    pub(crate) fn close(&mut self, k: crate::model::NodeKind) -> Result<(), ProtobufError> {
        use crate::model::DemandSink;
        let r = self.sink.on_close(*self.regs, 0, k);
        self.check(r)
    }

    #[inline]
    pub(crate) fn i64(&mut self, v: i64) -> Result<(), ProtobufError> {
        use crate::model::DemandSink;
        let r = self.sink.on_typed_scalar(
            *self.regs,
            v as u64,
            0,
            crate::model::NodeKind::Int,
            crate::model::NodeRole::Value,
            0,
        );
        self.check(r)
    }

    #[inline]
    pub(crate) fn u64(&mut self, v: u64) -> Result<(), ProtobufError> {
        use crate::model::DemandSink;
        let r = self.sink.on_typed_scalar(
            *self.regs,
            v,
            0,
            crate::model::NodeKind::Uint,
            crate::model::NodeRole::Value,
            0,
        );
        self.check(r)
    }

    #[inline]
    pub(crate) fn f64(&mut self, v: f64) -> Result<(), ProtobufError> {
        use crate::model::DemandSink;
        let r = self.sink.on_typed_scalar(
            *self.regs,
            v.to_bits(),
            0,
            crate::model::NodeKind::Float,
            crate::model::NodeRole::Value,
            0,
        );
        self.check(r)
    }

    #[inline]
    pub(crate) fn bool_val(&mut self, v: bool) -> Result<(), ProtobufError> {
        use crate::model::DemandSink;
        let r = self.sink.on_scalar(
            *self.regs,
            0,
            0,
            if v {
                crate::model::NodeKind::True
            } else {
                crate::model::NodeKind::False
            },
            crate::model::NodeRole::Value,
            0,
        );
        self.check(r)
    }

    #[inline]
    pub(crate) fn bytes_val(&mut self, b: &[u8]) -> Result<(), ProtobufError> {
        use crate::model::DemandSink;
        let r = self.sink.on_scalar_bytes(
            *self.regs,
            b,
            crate::model::NodeKind::Bytes,
            crate::model::NodeRole::Value,
            0,
        );
        self.check(r)
    }
}
