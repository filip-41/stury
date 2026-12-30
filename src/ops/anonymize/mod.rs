//! Keyed deterministic pseudonymization and heuristic sanitization (`#![no_std] + alloc`,
//! `#![forbid(unsafe_code)]`).
//!
//! Provides **keyed deterministic pseudonymization**, NOT formal FPE (FF1/FF3), NOT formal
//! Differential Privacy (ε-DP), and NOT k-anonymity/l-diversity.
//!
//! Zero ambient OS entropy is ever read inside this module: callers must inject an explicit
//! non-empty key via [`Anonymizer::new`] or a [`crate::host::Rng`] via [`Anonymizer::from_rng`].

#![forbid(unsafe_code)]

pub(crate) mod detect;
pub(crate) mod transform;

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

use crate::formats::json;
use crate::host::{Rng, SplitMix64};
use crate::model::cst::FormatId;
use crate::model::cst::driver::ValueSpec;
use crate::model::cst::editor::TapeProvenance;
use crate::model::write::{WriteOptions, write_json_escaped_str, write_json_escaped_str_sink};
use crate::model::{NodeKind, TreeTape};
use crate::ops::edit::{EditOptions, EditSession, EditTarget};

#[cfg(feature = "schema-validate")]
use crate::ops::schema::{Constraint, SchemaDoc, SchemaNodeId, StringFormat};

pub use detect::{DetectionFinding, Detector};
#[doc(hidden)]
pub use transform::derive_tag;
pub use transform::key_fingerprint;
use transform::{
    anon_date_shift, anon_email, anon_ipv4, anon_ipv6, anon_numeric_bucket, anon_numeric_jitter,
    anon_phone, anon_string_shape, anon_token, anon_uuid, canonicalize_number,
    derive_date_shift_days,
};

/// Operating mode recorded in the structured audit report.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum AnonMode {
    /// Keyed pseudonymization using a caller-supplied secret key.
    Pseudonymize,
    /// Deterministic non-secret `--seed` test run (emits `"seeded-test"` in report).
    SeededTest,
}

impl AnonMode {
    /// Returns the canonical JSON report string for this mode.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Pseudonymize => "pseudonymize",
            Self::SeededTest => "seeded-test",
        }
    }
}

/// Format-preserving anonymization / sanitization class.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum AnonClass {
    /// RFC 2606 safe `<local>@<domain>.invalid` pseudonym.
    Email,
    /// IPv4 pseudonym (RFC 5737 TEST-NET-1/2/3 by default).
    Ipv4 {
        /// Optional CIDR prefix length (`0..=32`) to preserve verbatim.
        preserve_prefix: Option<u8>,
        /// If `true`, map across the full IPv4 space instead of TEST-NET blocks.
        full_ip_space: bool,
    },
    /// IPv6 pseudonym in `2001:db8::/32` (RFC 3849).
    Ipv6,
    /// Valid RFC 4122/9562 v4-formatted UUID pseudonym.
    Uuid,
    /// Phone pseudonym preserving `+`, punctuation, and exact digit count.
    Phone {
        /// If `true`, hash all non-country-code digits instead of NA `555-01xx`.
        full_hash: bool,
    },
    /// Preserves character length and ASCII character classes.
    StringShape,
    /// Fixed-format keyed token `anon_<16-hex>`.
    Token,
    /// Deterministic floor bucketing `floor(x / width) * width`.
    NumericBucket {
        /// Positive finite bucket width.
        width: f64,
    },
    /// Canonicalized relative numeric jitter (heuristic, NOT formal ε-DP).
    NumericJitter {
        /// Non-negative relative jitter magnitude (e.g. `0.05` for ±5%).
        rel: f64,
    },
    /// Consistent ISO-8601 date/date-time shift clamped to `[0001-01-01, 9999-12-31]`.
    DateShift {
        /// Maximum absolute shift in days (`[-max_days, +max_days]`).
        max_days: i32,
    },
    /// Replace value with `"[REDACTED]"`.
    Redact,
    /// Remove the matching object member / field.
    Drop,
    /// Leave the matching value unchanged.
    Keep,
}

impl AnonClass {
    /// Canonical class name used in reports and rule files.
    #[must_use]
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Email => "email",
            Self::Ipv4 { .. } => "ipv4",
            Self::Ipv6 => "ipv6",
            Self::Uuid => "uuid",
            Self::Phone { .. } => "phone",
            Self::StringShape => "string-shape",
            Self::Token => "token",
            Self::NumericBucket { .. } => "numeric-bucket",
            Self::NumericJitter { .. } => "numeric-jitter",
            Self::DateShift { .. } => "date-shift",
            Self::Redact => "redact",
            Self::Drop => "drop",
            Self::Keep => "keep",
        }
    }

    /// Parses a class name and optional inline parameter (`bucket:10`, `jitter:0.05`, `date-shift:30`).
    pub fn parse(spec: &str) -> Result<Self, AnonymizeError> {
        let s = spec.trim();
        let (head, arg) = match s.split_once(':') {
            Some((h, a)) => (h.trim().to_ascii_lowercase(), Some(a.trim())),
            None => (s.to_ascii_lowercase(), None),
        };
        let reject_arg = |arg: Option<&str>| -> Result<(), AnonymizeError> {
            if arg.is_some() {
                return Err(AnonymizeError::InvalidRule(format!(
                    "anonymization class '{head}' does not accept a parameter: '{s}'"
                )));
            }
            Ok(())
        };
        match head.as_str() {
            "email" => {
                reject_arg(arg)?;
                Ok(Self::Email)
            }
            "ipv4" | "ip" => {
                reject_arg(arg)?;
                Ok(Self::Ipv4 {
                    preserve_prefix: None,
                    full_ip_space: false,
                })
            }
            "ipv6" => {
                reject_arg(arg)?;
                Ok(Self::Ipv6)
            }
            "uuid" | "guid" => {
                reject_arg(arg)?;
                Ok(Self::Uuid)
            }
            "phone" | "tel" => {
                reject_arg(arg)?;
                Ok(Self::Phone { full_hash: false })
            }
            "phone-full" => {
                reject_arg(arg)?;
                Ok(Self::Phone { full_hash: true })
            }
            "string-shape" | "shape" => {
                reject_arg(arg)?;
                Ok(Self::StringShape)
            }
            "token" => {
                reject_arg(arg)?;
                Ok(Self::Token)
            }
            "numeric-bucket" | "bucket" => {
                let w: f64 = arg.unwrap_or("10").parse().map_err(|_| {
                    AnonymizeError::InvalidRule(format!("invalid bucket width: {s}"))
                })?;
                if !w.is_finite() || w <= 0.0 {
                    return Err(AnonymizeError::InvalidRule(format!(
                        "bucket width must be finite and > 0: {s}"
                    )));
                }
                Ok(Self::NumericBucket { width: w })
            }
            "numeric-jitter" | "jitter" => {
                let r: f64 = arg
                    .unwrap_or("0.05")
                    .parse()
                    .map_err(|_| AnonymizeError::InvalidRule(format!("invalid jitter rel: {s}")))?;
                if !r.is_finite() || r < 0.0 {
                    return Err(AnonymizeError::InvalidRule(format!(
                        "jitter rel must be finite and >= 0: {s}"
                    )));
                }
                Ok(Self::NumericJitter { rel: r })
            }
            "date-shift" | "date" => {
                let d: i32 = arg.unwrap_or("30").parse().map_err(|_| {
                    AnonymizeError::InvalidRule(format!("invalid date-shift days: {s}"))
                })?;
                if !(0..=transform::MAX_DATE_SHIFT_DAYS).contains(&d) {
                    return Err(AnonymizeError::InvalidRule(format!(
                        "date-shift max_days must be in 0..={}: {s}",
                        transform::MAX_DATE_SHIFT_DAYS
                    )));
                }
                Ok(Self::DateShift { max_days: d })
            }
            "redact" => {
                reject_arg(arg)?;
                Ok(Self::Redact)
            }
            "drop" | "delete" => {
                reject_arg(arg)?;
                Ok(Self::Drop)
            }
            "keep" => {
                reject_arg(arg)?;
                Ok(Self::Keep)
            }
            _ => Err(AnonymizeError::InvalidRule(format!(
                "unknown anonymization class '{s}'"
            ))),
        }
    }
}

/// A single field-matching anonymization rule.
#[derive(Debug, Clone, PartialEq)]
pub struct AnonRule {
    /// Field name (`email`), dotted path (`user.email`, `items.*.email`), or JSON Pointer (`/user/email`).
    pub pattern: String,
    /// Transform class applied to matched values.
    pub class: AnonClass,
    /// If `true`, scope the HMAC tag to the exact field path (preventing cross-field linkage).
    pub per_field: bool,
}

impl AnonRule {
    /// Parses a CLI `--rule` specification formatted as `PATH=CLASS[:PARAM]`.
    #[doc(hidden)]
    pub fn parse_cli(spec: &str) -> Result<Self, AnonymizeError> {
        let (path, cls_str) = spec.split_once('=').ok_or_else(|| {
            AnonymizeError::InvalidRule(format!("rule must be PATH=CLASS, got '{spec}'"))
        })?;
        let pattern = path.trim();
        if pattern.is_empty() {
            return Err(AnonymizeError::InvalidRule(format!(
                "empty path in rule '{spec}'"
            )));
        }
        let class = AnonClass::parse(cls_str)?;
        Ok(Self {
            pattern: String::from(pattern),
            class,
            per_field: false,
        })
    }

    /// Returns `true` if this rule matches `path` (dotted/pointer segments with `*` wildcard)
    /// or bare leaf field name when `pattern` contains no `/` or `.`.
    #[must_use]
    pub fn matches(&self, path: &[String]) -> bool {
        if path.is_empty() {
            return false;
        }
        let pat = self.pattern.trim();
        if pat.is_empty() {
            return false;
        }
        if !pat.contains('/') && !pat.contains('.') {
            return path.last().is_some_and(|leaf| leaf == pat);
        }
        if let Some(rest) = pat.strip_prefix('/') {
            let pat_segs: Vec<String> = rest.split('/').map(unescape_json_pointer_seg).collect();
            if pat_segs.len() != path.len() {
                return false;
            }
            return pat_segs
                .iter()
                .zip(path.iter())
                .all(|(p, actual)| p == "*" || p == actual);
        }
        let pat_segs: Vec<&str> = pat.split('.').filter(|s| !s.is_empty()).collect();
        if pat_segs.len() != path.len() {
            return false;
        }
        pat_segs
            .iter()
            .zip(path.iter())
            .all(|(&p, actual)| p == "*" || p == actual)
    }
}

/// Configuration options for [`Anonymizer`].
#[derive(Debug, Clone)]
pub struct AnonymizeOptions {
    /// Ordered anonymization rules (first matching rule wins).
    pub rules: Vec<AnonRule>,
    /// If `true`, default all rules to field-path-scoped HMAC tags.
    pub per_field: bool,
    /// Optional IPv4 CIDR prefix length preserved when rewriting IPv4 values.
    pub preserve_ipv4_prefix: Option<u8>,
    /// If `true`, map IPv4 values across the full IPv4 address space.
    pub full_ip_space: bool,
    /// If `true`, hash full phone digit strings instead of NA `555-01xx`.
    pub phone_full_hash: bool,
    /// Optional entity key field path used to scope per-entity date shifts.
    pub per_entity_shift: Option<String>,
    /// Soft memory ceiling in bytes for record rewriting.
    pub max_memory_bytes: usize,
    /// Optional salt tag mixed into the scope when rotating keys/salts.
    pub salt_tag: Option<String>,
}

impl Default for AnonymizeOptions {
    fn default() -> Self {
        Self {
            rules: Vec::new(),
            per_field: false,
            preserve_ipv4_prefix: None,
            full_ip_space: false,
            phone_full_hash: false,
            per_entity_shift: None,
            max_memory_bytes: 64 * 1024 * 1024,
            salt_tag: None,
        }
    }
}

/// Per-field aggregate counts in [`AnonymizeReport`] (contains zero raw values or tokens).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FieldReport {
    /// Field path touched.
    pub path: String,
    /// Transform class applied.
    pub class: String,
    /// Number of values transformed.
    pub transformed: u64,
    /// Number of values dropped.
    pub dropped: u64,
    /// Number of values where date clamping occurred.
    pub clamped: u64,
}

/// Structured audit report containing zero raw values, synthetic tokens, or keys.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AnonymizeReport {
    /// Report schema version.
    pub version: u32,
    /// Operating mode (`"pseudonymize"` or `"seeded-test"`).
    pub mode: AnonMode,
    /// First 8 bytes (16 hex chars) of `HMAC(key, "stury-anon-kfp/v1")`.
    pub key_fingerprint: String,
    /// Number of records / documents processed.
    pub records_processed: u64,
    /// Per-field transform counts sorted by field path.
    pub fields: Vec<FieldReport>,
    /// Non-fatal privacy/collision warnings (zero raw values).
    pub warnings: Vec<String>,
}

impl AnonymizeReport {
    /// Serializes the report as compact deterministic JSON (zero raw values or keys).
    #[must_use]
    pub fn to_json(&self) -> String {
        let mut out = String::new();
        out.push_str("{\"version\":");
        out.push_str(&format!("{}", self.version));
        out.push_str(",\"mode\":");
        push_json_str(&mut out, self.mode.as_str());
        out.push_str(",\"key_fingerprint\":");
        push_json_str(&mut out, &self.key_fingerprint);
        out.push_str(",\"records_processed\":");
        out.push_str(&format!("{}", self.records_processed));
        out.push_str(",\"fields\":[");
        for (i, f) in self.fields.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str("{\"path\":");
            push_json_str(&mut out, &f.path);
            out.push_str(",\"class\":");
            push_json_str(&mut out, &f.class);
            out.push_str(&format!(
                ",\"transformed\":{},\"dropped\":{},\"clamped\":{}}}",
                f.transformed, f.dropped, f.clamped
            ));
        }
        out.push_str("],\"warnings\":[");
        for (i, w) in self.warnings.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            push_json_str(&mut out, w);
        }
        out.push_str("]}");
        out
    }
}

/// Errors returned by `ops::anonymize`.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum AnonymizeError {
    /// Empty or malformed key material.
    InvalidKey(String),
    /// Malformed anonymization rule or TOML rules file.
    InvalidRule(String),
    /// Input parse failure (raw snippet intentionally suppressed).
    Parse(String),
    /// Duplicate object key encountered under `--dups refuse`.
    DuplicateKey(String),
    /// CST edit failure (raw snippet intentionally suppressed).
    Edit(String),
    /// Memory budget exceeded.
    BudgetExceeded(String),
    /// Unsupported format for the requested operation.
    UnsupportedFormat(String),
}

impl fmt::Display for AnonymizeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidKey(m) => write!(f, "invalid key: {m}"),
            Self::InvalidRule(m) => write!(f, "invalid rule: {m}"),
            Self::Parse(m) => write!(f, "parse error: {m}"),
            Self::DuplicateKey(p) => write!(f, "duplicate key refused at {p}"),
            Self::Edit(m) => write!(f, "edit error: {m}"),
            Self::BudgetExceeded(m) => write!(f, "memory budget exceeded: {m}"),
            Self::UnsupportedFormat(m) => write!(f, "unsupported format: {m}"),
        }
    }
}

/// Parses a key string supporting `hex:<digits>` (rejecting internal whitespace/odd length/empty)
/// or raw non-empty UTF-8 bytes.
pub fn parse_key_spec(raw: &str) -> Result<Vec<u8>, AnonymizeError> {
    if raw.is_empty() {
        return Err(AnonymizeError::InvalidKey(String::from(
            "key must not be empty",
        )));
    }
    if let Some(hex_part) = raw.strip_prefix("hex:") {
        if hex_part.is_empty() {
            return Err(AnonymizeError::InvalidKey(String::from(
                "hex: key must not be empty",
            )));
        }
        if hex_part.chars().any(char::is_whitespace) {
            return Err(AnonymizeError::InvalidKey(String::from(
                "hex: key must not contain whitespace",
            )));
        }
        if hex_part.len() % 2 != 0 {
            return Err(AnonymizeError::InvalidKey(String::from(
                "hex: key must have even number of hex digits",
            )));
        }
        let mut out = Vec::with_capacity(hex_part.len() / 2);
        let bytes = hex_part.as_bytes();
        for chunk in bytes.as_chunks::<2>().0 {
            let hi = hex_val(chunk[0]).ok_or_else(|| {
                AnonymizeError::InvalidKey(String::from("hex: key contains non-hex digit"))
            })?;
            let lo = hex_val(chunk[1]).ok_or_else(|| {
                AnonymizeError::InvalidKey(String::from("hex: key contains non-hex digit"))
            })?;
            out.push((hi << 4) | lo);
        }
        return Ok(out);
    }
    Ok(raw.as_bytes().to_vec())
}

#[inline]
const fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Expands a deterministic test `--seed` into a 32-byte key via [`SplitMix64`].
#[must_use]
pub fn derive_seed_key(seed: u64) -> [u8; 32] {
    let mut rng = SplitMix64::new(seed ^ 0x517c_c1b7_2722_0a95);
    let mut key = [0u8; 32];
    for chunk in key.as_chunks_mut::<8>().0 {
        chunk.copy_from_slice(&rng.next_word().to_le_bytes());
    }
    key
}

/// Parses a TOML rules document containing `[[rule]]` (or `[[rules]]`) entries.
pub fn parse_rules_toml(src: &str) -> Result<Vec<AnonRule>, AnonymizeError> {
    #[cfg(not(feature = "fmt-config"))]
    {
        let _ = src;
        Err(AnonymizeError::InvalidRule(String::from(
            "TOML rule parsing requires feature `fmt-config`",
        )))
    }
    #[cfg(feature = "fmt-config")]
    {
        let tape = crate::formats::toml::parse_toml_tape(src.as_bytes())
            .map_err(|e| AnonymizeError::InvalidRule(format!("invalid TOML rules: {e}")))?;
        let mut rules = Vec::new();
        if tape.nodes().is_empty() {
            return Ok(rules);
        }
        let root_end = tape.next_sibling(0);
        let mut cur = 1usize;
        while cur < root_end {
            let key = tape_str(&tape, cur).unwrap_or_default();
            let val_idx = cur + 1;
            if key != "rule" && key != "rules" {
                return Err(AnonymizeError::InvalidRule(format!(
                    "unsupported TOML section header '{key}'"
                )));
            }
            if tape.nodes()[val_idx].kind() != Some(NodeKind::Array) {
                return Err(AnonymizeError::InvalidRule(format!(
                    "expected [[{key}]] array-of-tables section"
                )));
            }
            let arr_end = tape.next_sibling(val_idx);
            let mut item = val_idx + 1;
            while item < arr_end {
                if tape.nodes()[item].kind() != Some(NodeKind::Object) {
                    return Err(AnonymizeError::InvalidRule(String::from(
                        "each [[rule]] entry must be a TOML table",
                    )));
                }
                rules.push(parse_rule_table(&tape, item)?);
                item = tape.next_sibling(item);
            }
            cur = tape.next_sibling(val_idx);
        }
        Ok(rules)
    }
}

#[cfg(feature = "fmt-config")]
fn parse_rule_table(tape: &TreeTape<'_>, obj_idx: usize) -> Result<AnonRule, AnonymizeError> {
    let mut pattern: Option<String> = None;
    let mut class: Option<AnonClass> = None;
    let mut per_field = false;
    let mut width: Option<f64> = None;
    let mut rel: Option<f64> = None;
    let mut max_days: Option<i32> = None;
    let mut preserve_prefix: Option<u8> = None;
    let mut full_ip_space: Option<bool> = None;
    let mut phone_full_hash: Option<bool> = None;

    let req_str = |idx: usize, key: &str| -> Result<String, AnonymizeError> {
        if tape.nodes()[idx].kind() != Some(NodeKind::String) {
            return Err(AnonymizeError::InvalidRule(format!(
                "expected string for '{key}'"
            )));
        }
        tape_str(tape, idx)
            .ok_or_else(|| AnonymizeError::InvalidRule(format!("invalid UTF-8 string for '{key}'")))
    };
    let req_bool = |idx: usize, key: &str| -> Result<bool, AnonymizeError> {
        match tape.nodes()[idx].kind() {
            Some(NodeKind::True) => Ok(true),
            Some(NodeKind::False) => Ok(false),
            _ => Err(AnonymizeError::InvalidRule(format!(
                "expected boolean for '{key}'"
            ))),
        }
    };
    let req_f64 = |idx: usize, key: &str| -> Result<f64, AnonymizeError> {
        tape_number_str(tape, idx)
            .and_then(|s| s.parse::<f64>().ok())
            .ok_or_else(|| AnonymizeError::InvalidRule(format!("invalid float for {key}")))
    };
    let req_int = |idx: usize, key: &str| -> Result<i64, AnonymizeError> {
        match tape.nodes()[idx].kind() {
            Some(NodeKind::Int) => Ok(tape.nodes()[idx].lo as i64),
            Some(NodeKind::Uint) => i64::try_from(tape.nodes()[idx].lo)
                .map_err(|_| AnonymizeError::InvalidRule(format!("integer overflow for {key}"))),
            Some(NodeKind::Number) => tape_number_str(tape, idx)
                .and_then(|s| s.parse::<i64>().ok())
                .ok_or_else(|| AnonymizeError::InvalidRule(format!("invalid integer for {key}"))),
            _ => Err(AnonymizeError::InvalidRule(format!(
                "invalid integer for {key}"
            ))),
        }
    };

    let end = tape.next_sibling(obj_idx);
    let mut cur = obj_idx + 1;
    while cur < end {
        let key = tape_str(tape, cur).unwrap_or_default();
        let val_idx = cur + 1;
        match key.as_str() {
            "path" | "field" | "pattern" => pattern = Some(req_str(val_idx, &key)?),
            "class" | "action" => class = Some(AnonClass::parse(&req_str(val_idx, &key)?)?),
            "per_field" => per_field = req_bool(val_idx, "per_field")?,
            "full_ip_space" => full_ip_space = Some(req_bool(val_idx, "full_ip_space")?),
            "phone_full_hash" => phone_full_hash = Some(req_bool(val_idx, "phone_full_hash")?),
            "width" => width = Some(req_f64(val_idx, "width")?),
            "rel" => rel = Some(req_f64(val_idx, "rel")?),
            "max_days" => {
                let v = req_int(val_idx, "max_days")?;
                max_days = Some(i32::try_from(v).map_err(|_| {
                    AnonymizeError::InvalidRule(format!("invalid integer for max_days: '{v}'"))
                })?);
            }
            "preserve_prefix" => {
                let v = req_int(val_idx, "preserve_prefix")?;
                let p = u8::try_from(v).map_err(|_| {
                    AnonymizeError::InvalidRule(format!(
                        "invalid prefix length for preserve_prefix: '{v}'"
                    ))
                })?;
                if p > 32 {
                    return Err(AnonymizeError::InvalidRule(String::from(
                        "preserve_prefix must be in 0..=32",
                    )));
                }
                preserve_prefix = Some(p);
            }
            other => {
                return Err(AnonymizeError::InvalidRule(format!(
                    "unknown rule key '{other}'"
                )));
            }
        }
        cur = tape.next_sibling(val_idx);
    }

    let pat = pattern
        .ok_or_else(|| AnonymizeError::InvalidRule(String::from("[[rule]] missing path/field")))?;
    if pat.trim().is_empty() {
        return Err(AnonymizeError::InvalidRule(String::from(
            "[[rule]] path/field must not be empty",
        )));
    }
    let mut cls = class
        .ok_or_else(|| AnonymizeError::InvalidRule(format!("[[rule]] '{pat}' missing class")))?;
    match &mut cls {
        AnonClass::NumericBucket { width: w } => {
            if let Some(ov) = width.take() {
                if !ov.is_finite() || ov <= 0.0 {
                    return Err(AnonymizeError::InvalidRule(String::from(
                        "width must be finite and > 0",
                    )));
                }
                *w = ov;
            }
        }
        AnonClass::NumericJitter { rel: r } => {
            if let Some(ov) = rel.take() {
                if !ov.is_finite() || ov < 0.0 {
                    return Err(AnonymizeError::InvalidRule(String::from(
                        "rel must be finite and >= 0",
                    )));
                }
                *r = ov;
            }
        }
        AnonClass::DateShift { max_days: d } => {
            if let Some(ov) = max_days.take() {
                if !(0..=transform::MAX_DATE_SHIFT_DAYS).contains(&ov) {
                    return Err(AnonymizeError::InvalidRule(format!(
                        "date-shift max_days must be in 0..={}: {ov}",
                        transform::MAX_DATE_SHIFT_DAYS
                    )));
                }
                *d = ov;
            }
        }
        AnonClass::Ipv4 {
            preserve_prefix: pp,
            full_ip_space: fis,
        } => {
            if let Some(ov) = preserve_prefix.take() {
                *pp = Some(ov);
            }
            if let Some(ov) = full_ip_space.take() {
                *fis = ov;
            }
        }
        AnonClass::Phone { full_hash } => {
            if let Some(ov) = phone_full_hash.take() {
                *full_hash = ov;
            }
        }
        _ => {}
    }
    for (unused, msg) in [
        (width.is_some(), "'width' is only valid for numeric-bucket"),
        (rel.is_some(), "'rel' is only valid for numeric-jitter"),
        (
            max_days.is_some(),
            "'max_days' is only valid for date-shift",
        ),
        (
            preserve_prefix.is_some() || full_ip_space.is_some(),
            "'preserve_prefix'/'full_ip_space' are only valid for ipv4",
        ),
        (
            phone_full_hash.is_some(),
            "'phone_full_hash' is only valid for phone",
        ),
    ] {
        if unused {
            return Err(AnonymizeError::InvalidRule(format!(
                "[[rule]] '{pat}': {msg}"
            )));
        }
    }
    Ok(AnonRule {
        pattern: pat,
        class: cls,
        per_field,
    })
}

/// Derives anonymization rules from a compiled [`SchemaDoc`] string-format annotations.
#[cfg(feature = "schema-validate")]
#[must_use]
pub fn rules_from_schema(doc: &SchemaDoc) -> Vec<AnonRule> {
    let mut rules = Vec::new();
    let mut visited = alloc::collections::BTreeSet::new();
    let mut path = Vec::new();
    if !doc.root.is_none() {
        collect_schema_rules(doc, doc.root, &mut path, &mut visited, &mut rules, 0);
    }
    rules
}

#[cfg(feature = "schema-validate")]
fn collect_schema_rules(
    doc: &SchemaDoc,
    node_id: SchemaNodeId,
    path: &mut Vec<String>,
    visited: &mut alloc::collections::BTreeSet<SchemaNodeId>,
    out: &mut Vec<AnonRule>,
    depth: usize,
) {
    if depth > 32 || !visited.insert(node_id) {
        return;
    }
    let resolved = doc.deref_static(node_id);
    match doc.constraint(resolved) {
        Constraint::String(spec) => {
            if let Some(fmt_id) = spec.format
                && let Some(fmt) = StringFormat::from_u16(fmt_id)
            {
                let cls = match fmt {
                    StringFormat::Email | StringFormat::IdnEmail => Some(AnonClass::Email),
                    StringFormat::Ipv4 => Some(AnonClass::Ipv4 {
                        preserve_prefix: None,
                        full_ip_space: false,
                    }),
                    StringFormat::Ipv6 => Some(AnonClass::Ipv6),
                    StringFormat::Uuid => Some(AnonClass::Uuid),
                    StringFormat::Date | StringFormat::DateTime => {
                        Some(AnonClass::DateShift { max_days: 30 })
                    }
                    _ => None,
                };
                if let Some(class) = cls
                    && !path.is_empty()
                {
                    let pattern = format_rule_path(path);
                    out.push(AnonRule {
                        pattern,
                        class,
                        per_field: false,
                    });
                }
            }
        }
        Constraint::Object(obj) => {
            for prop in &obj.props {
                if let Some(name) = doc.sym(prop.name) {
                    path.push(String::from(name));
                    collect_schema_rules(doc, prop.schema, path, visited, out, depth + 1);
                    path.pop();
                }
            }
        }
        Constraint::Array(arr) => {
            if let Some(items) = arr.items {
                path.push(String::from("*"));
                collect_schema_rules(doc, items, path, visited, out, depth + 1);
                path.pop();
            }
        }
        Constraint::AllOf(ids) | Constraint::AnyOf(ids) | Constraint::OneOf(ids) => {
            for &id in ids {
                collect_schema_rules(doc, id, path, visited, out, depth + 1);
            }
        }
        _ => {}
    }
    visited.remove(&node_id);
}

#[derive(Default)]
struct ReportAcc {
    records_processed: u64,
    fields: BTreeMap<String, (String, u64, u64, u64)>,
    warned_na_phone: bool,
    warned_date_clamp: bool,
}

impl ReportAcc {
    fn record_transform(&mut self, path: &str, class: &str, clamped: bool) {
        let entry = self
            .fields
            .entry(String::from(path))
            .or_insert_with(|| (String::from(class), 0, 0, 0));
        entry.1 = entry.1.saturating_add(1);
        if clamped {
            entry.3 = entry.3.saturating_add(1);
            self.warned_date_clamp = true;
        }
    }

    fn record_drop(&mut self, path: &str) {
        let entry = self
            .fields
            .entry(String::from(path))
            .or_insert_with(|| (String::from("drop"), 0, 0, 0));
        entry.2 = entry.2.saturating_add(1);
    }

    fn finish(self, mode: AnonMode, key_fp: String, extra_warnings: &[String]) -> AnonymizeReport {
        let mut warnings = extra_warnings.to_vec();
        if mode == AnonMode::SeededTest {
            warnings.push(String::from(
                "seeded-test mode uses a deterministic non-secret key; do not use for production data",
            ));
        }
        if self.warned_na_phone {
            warnings.push(String::from(
                "NA phone 555-01xx mode has only 100 unique subscriber values (collisions expected around ~12 inputs); use --phone-full-hash for join keys",
            ));
        }
        if self.warned_date_clamp {
            warnings.push(String::from(
                "one or more shifted dates were clamped to [0001-01-01, 9999-12-31]",
            ));
        }
        let fields = self
            .fields
            .into_iter()
            .map(
                |(path, (class, transformed, dropped, clamped))| FieldReport {
                    path,
                    class,
                    transformed,
                    dropped,
                    clamped,
                },
            )
            .collect();
        AnonymizeReport {
            version: 1,
            mode,
            key_fingerprint: key_fp,
            records_processed: self.records_processed,
            fields,
            warnings,
        }
    }
}

/// Keyed deterministic pseudonymizer (`no_std + alloc`, zero ambient OS entropy).
#[derive(Clone)]
pub struct Anonymizer {
    key: Vec<u8>,
    mode: AnonMode,
    opts: AnonymizeOptions,
    key_fp: String,
    global_shift_days: BTreeMap<i32, i32>,
}

impl fmt::Debug for Anonymizer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Anonymizer")
            .field("key", &"<redacted>")
            .field("mode", &self.mode)
            .field("key_fingerprint", &self.key_fp)
            .field("rules_len", &self.opts.rules.len())
            .finish()
    }
}

impl Anonymizer {
    /// Creates a new [`Anonymizer`] from an explicit non-empty `key`.
    pub fn new(key: &[u8], mode: AnonMode, opts: AnonymizeOptions) -> Result<Self, AnonymizeError> {
        if key.is_empty() {
            return Err(AnonymizeError::InvalidKey(String::from(
                "key must not be empty",
            )));
        }
        let key_fp = key_fingerprint(key);
        Ok(Self {
            key: key.to_vec(),
            mode,
            opts,
            key_fp,
            global_shift_days: BTreeMap::new(),
        })
    }

    /// Creates a new [`Anonymizer`] drawing 32 bytes from an injected [`Rng`].
    pub fn from_rng(rng: &mut dyn Rng, opts: AnonymizeOptions) -> Self {
        let mut key = [0u8; 32];
        for chunk in key.as_chunks_mut::<8>().0 {
            chunk.copy_from_slice(&rng.next_u64().to_le_bytes());
        }
        let key_fp = key_fingerprint(&key);
        Self {
            key: key.to_vec(),
            mode: AnonMode::Pseudonymize,
            opts,
            key_fp,
            global_shift_days: BTreeMap::new(),
        }
    }

    /// Returns the non-secret 16-hex-char fingerprint of the configured key.
    #[must_use]
    pub fn key_fingerprint(&self) -> &str {
        &self.key_fp
    }

    /// Returns the configured [`AnonMode`].
    #[must_use]
    pub const fn mode(&self) -> AnonMode {
        self.mode
    }

    /// Finds the first matching rule for `path`.
    #[must_use]
    pub fn match_rule(&self, path: &[String]) -> Option<&AnonRule> {
        self.opts.rules.iter().find(|r| r.matches(path))
    }

    fn scope_for(&self, rule: &AnonRule, path: &[String]) -> String {
        build_scope(
            self.opts.salt_tag.as_deref(),
            rule.per_field || self.opts.per_field,
            path,
        )
    }

    fn date_shift_for(
        &mut self,
        rule: &AnonRule,
        path: &[String],
        max_days: i32,
        entity_val: Option<&str>,
    ) -> i32 {
        let per_field = rule.per_field || self.opts.per_field;
        if !per_field && entity_val.is_none() {
            if let Some(&cached) = self.global_shift_days.get(&max_days) {
                return cached;
            }
            let days = compute_date_shift(
                &self.key,
                self.opts.salt_tag.as_deref(),
                false,
                path,
                max_days,
                None,
            );
            self.global_shift_days.insert(max_days, days);
            return days;
        }
        compute_date_shift(
            &self.key,
            self.opts.salt_tag.as_deref(),
            per_field,
            path,
            max_days,
            entity_val,
        )
    }

    /// Transforms a single string value, additionally returning whether a transform was actually
    /// applied (`false` for `Keep` or unparseable numeric/date values).
    pub fn transform_str_with_status(
        &mut self,
        rule: &AnonRule,
        path: &[String],
        value: &str,
        entity_val: Option<&str>,
    ) -> (Option<String>, bool, bool, bool) {
        let scope = self.scope_for(rule, path);
        match &rule.class {
            AnonClass::Email => (
                Some(anon_email(&self.key, &scope, value)),
                false,
                false,
                true,
            ),
            AnonClass::Ipv4 {
                preserve_prefix,
                full_ip_space,
            } => (
                Some(anon_ipv4(
                    &self.key,
                    &scope,
                    value,
                    preserve_prefix.or(self.opts.preserve_ipv4_prefix),
                    *full_ip_space || self.opts.full_ip_space,
                )),
                false,
                false,
                true,
            ),
            AnonClass::Ipv6 => (
                Some(anon_ipv6(&self.key, &scope, value)),
                false,
                false,
                true,
            ),
            AnonClass::Uuid => (
                Some(anon_uuid(&self.key, &scope, value)),
                false,
                false,
                true,
            ),
            AnonClass::Phone { full_hash } => {
                let (s, na) = anon_phone(
                    &self.key,
                    &scope,
                    value,
                    *full_hash || self.opts.phone_full_hash,
                );
                (Some(s), na, false, true)
            }
            AnonClass::StringShape => (
                Some(anon_string_shape(&self.key, &scope, value)),
                false,
                false,
                true,
            ),
            AnonClass::Token => (
                Some(anon_token(&self.key, &scope, value)),
                false,
                false,
                true,
            ),
            AnonClass::NumericBucket { width } => {
                let out = canonicalize_number(value)
                    .parse::<f64>()
                    .ok()
                    .and_then(|v| anon_numeric_bucket(v, *width))
                    .map(format_float_clean);
                match out {
                    Some(v) => (Some(v), false, false, true),
                    None => (Some(String::from(value)), false, false, false),
                }
            }
            AnonClass::NumericJitter { rel } => {
                match anon_numeric_jitter(&self.key, &scope, value, *rel).map(format_float_clean) {
                    Some(v) => (Some(v), false, false, true),
                    None => (Some(String::from(value)), false, false, false),
                }
            }
            AnonClass::DateShift { max_days } => {
                let shift = self.date_shift_for(rule, path, *max_days, entity_val);
                match anon_date_shift(value, shift) {
                    Some((shifted, clamped)) => (Some(shifted), false, clamped, true),
                    None => (Some(String::from(value)), false, false, false),
                }
            }
            AnonClass::Redact => (Some(String::from("[REDACTED]")), false, false, true),
            AnonClass::Drop => (None, false, false, true),
            AnonClass::Keep => (Some(String::from(value)), false, false, false),
        }
    }

    fn salt_warnings(&self) -> Vec<String> {
        if self.opts.salt_tag.is_some() {
            alloc::vec![String::from(
                "salt tag configured; cross-run linkage with unsalted runs is broken",
            )]
        } else {
            Vec::new()
        }
    }

    /// Builds an empty [`AnonymizeReport`] carrying active mode and salt warnings.
    #[must_use]
    pub fn empty_report(&self) -> AnonymizeReport {
        ReportAcc::default().finish(self.mode, self.key_fp.clone(), &self.salt_warnings())
    }

    /// Anonymizes a single CST-backed document losslessly (preserving comments, whitespace,
    /// and formatting across JSON/JSONC/JSON5/YAML/TOML/HCL/XML/INI/Dotenv/Properties/Lua).
    pub fn anonymize_cst(
        &mut self,
        src: &[u8],
        fmt: FormatId,
        dups_refuse: bool,
    ) -> Result<(Vec<u8>, AnonymizeReport), AnonymizeError> {
        let mut session =
            EditSession::parse(src, fmt).map_err(|e| AnonymizeError::Edit(format!("{e:?}")))?;
        let mut acc = ReportAcc {
            records_processed: 1,
            ..Default::default()
        };
        let extra_warnings = self.salt_warnings();

        // Collect edit ops against the projected tape provenance before mutating CST.
        let mut path_buf: Vec<String> = Vec::new();
        let mut edit_steps: Vec<OwnedEditStep> = Vec::new();
        let mut ops: Vec<(AnonCstTarget, Option<ValueSpec>)> = Vec::new();
        #[allow(unused_mut)]
        let mut handled_md = false;
        #[cfg(feature = "fmt-markdown")]
        if fmt == FormatId::Markdown {
            use crate::formats::markdown::cst::{
                frontmatter_body_bytes, frontmatter_format, frontmatter_info,
            };
            handled_md = true;
            if let Some(fm_info) = frontmatter_info(session.tree()) {
                let fm_body = frontmatter_body_bytes(session.tree(), fm_info);
                path_buf.push(String::from("frontmatter"));
                edit_steps.push(OwnedEditStep::Key(String::from("frontmatter")));
                if let Some(rule) = self.match_rule(&path_buf).cloned() {
                    let pstr = format_rule_path(&path_buf);
                    match rule.class {
                        AnonClass::Drop => {
                            acc.record_drop(&pstr);
                            ops.push((AnonCstTarget::Path(edit_steps.clone()), None));
                        }
                        AnonClass::Redact => {
                            acc.record_transform(&pstr, rule.class.name(), false);
                            ops.push((
                                AnonCstTarget::Path(edit_steps.clone()),
                                Some(ValueSpec::String(String::from("[REDACTED]"))),
                            ));
                        }
                        AnonClass::Keep => {}
                        _ => {}
                    }
                } else if !fm_body.is_empty()
                    && let Some(inner_fmt) = frontmatter_format(fm_info.lang)
                {
                    let inner_session = EditSession::parse(&fm_body, inner_fmt)
                        .map_err(|e| AnonymizeError::Edit(format!("{e:?}")))?;
                    let (inner_tape, _, inner_prov) = inner_session
                        .project_tape_all_keys()
                        .map_err(|e| AnonymizeError::Edit(format!("{e:?}")))?;
                    if !inner_tape.nodes().is_empty() {
                        let entity_val = self
                            .opts
                            .per_entity_shift
                            .as_deref()
                            .and_then(|ep| {
                                ep.strip_prefix("frontmatter.")
                                    .or_else(|| ep.strip_prefix("/frontmatter/"))
                                    .or(Some(ep))
                            })
                            .and_then(|ep| find_entity_in_tape(&inner_tape, ep));
                        let empty_counts = BTreeMap::new();
                        walk_tape_anon(
                            self,
                            &inner_tape,
                            0,
                            dups_refuse,
                            entity_val.as_deref(),
                            &mut path_buf,
                            &mut acc,
                            &mut TapeWalkMode::Cst {
                                prov: &inner_prov,
                                cid_counts: &empty_counts,
                                fmt: FormatId::Markdown,
                                edit_steps: &mut edit_steps,
                                ops: &mut ops,
                            },
                        )?;
                    }
                }
            }
        }
        if !handled_md {
            let (tape, _facts, prov) = session
                .project_tape_all_keys()
                .map_err(|e| AnonymizeError::Edit(format!("{e:?}")))?;
            if tape.nodes().is_empty() {
                return Ok((
                    src.to_vec(),
                    acc.finish(self.mode, self.key_fp.clone(), &extra_warnings),
                ));
            }
            let mut cid_counts: BTreeMap<crate::model::cst::tree::ChildId, usize> = BTreeMap::new();
            for (i, p) in prov.iter().enumerate() {
                if let TapeProvenance::Direct(cid) = *p
                    && tape
                        .nodes()
                        .get(i)
                        .is_some_and(|n| n.role() == Some(crate::model::NodeRole::Value))
                {
                    *cid_counts.entry(cid).or_insert(0) += 1;
                }
            }
            let entity_val = self
                .opts
                .per_entity_shift
                .as_deref()
                .and_then(|ep| find_entity_in_tape(&tape, ep));
            walk_tape_anon(
                self,
                &tape,
                0,
                dups_refuse,
                entity_val.as_deref(),
                &mut path_buf,
                &mut acc,
                &mut TapeWalkMode::Cst {
                    prov: &prov,
                    cid_counts: &cid_counts,
                    fmt,
                    edit_steps: &mut edit_steps,
                    ops: &mut ops,
                },
            )?;
        }
        // Apply deletions and replacements in reverse document order to keep node IDs stable.
        // Fail closed on any CST edit error so matched sensitive fields are never silently left intact.
        for (target, replacement) in ops.into_iter().rev() {
            let res = match target {
                AnonCstTarget::Node(cid) => match replacement {
                    Some(spec) => session.set(EditTarget::Node(cid), spec),
                    None => session.delete(EditTarget::Node(cid)),
                },
                AnonCstTarget::Path(steps) => {
                    let est: Vec<crate::model::cst::driver::EditStep<'_>> = steps
                        .iter()
                        .map(|s| match s {
                            OwnedEditStep::Key(k) => crate::model::cst::driver::EditStep::Key(k),
                            OwnedEditStep::Index(i) => {
                                crate::model::cst::driver::EditStep::Index(*i)
                            }
                        })
                        .collect();
                    match replacement {
                        Some(spec) => session.set(EditTarget::Path(&est), spec),
                        None => session.delete(EditTarget::Path(&est)),
                    }
                }
            };
            res.map_err(|e| AnonymizeError::Edit(format!("{e:?}")))?;
        }
        let committed = session
            .commit(EditOptions::default())
            .map_err(|e| AnonymizeError::Edit(format!("{e:?}")))?;
        Ok((
            committed.bytes,
            acc.finish(self.mode, self.key_fp.clone(), &extra_warnings),
        ))
    }

    /// Streams newline-delimited JSON (NDJSON) records, rewriting matching fields while enforcing
    /// `self.opts.max_memory_bytes` (zero CST overhead).
    pub fn anonymize_ndjson(
        &mut self,
        src: &[u8],
        dups_refuse: bool,
    ) -> Result<(Vec<u8>, AnonymizeReport), AnonymizeError> {
        self.anonymize_line_stream(src, dups_refuse, false, false)
    }

    /// Streams NDJSON input, writing either NDJSON (`out_rfc7464 = false`) or RFC 7464
    /// RS-prefixed records (`out_rfc7464 = true`).
    pub fn anonymize_ndjson_as(
        &mut self,
        src: &[u8],
        dups_refuse: bool,
        out_rfc7464: bool,
    ) -> Result<(Vec<u8>, AnonymizeReport), AnonymizeError> {
        self.anonymize_line_stream(src, dups_refuse, false, out_rfc7464)
    }

    /// Streams RFC 7464 (`application/json-seq`) RS-prefixed (`0x1e`) records, preserving `0x1e`
    /// record separators on output.
    pub fn anonymize_rfc7464(
        &mut self,
        src: &[u8],
        dups_refuse: bool,
    ) -> Result<(Vec<u8>, AnonymizeReport), AnonymizeError> {
        self.anonymize_line_stream(src, dups_refuse, true, true)
    }

    /// Streams RFC 7464 (`application/json-seq`) RS-prefixed (`0x1e`) input (including multi-line
    /// records), writing either RFC 7464 (`out_rfc7464 = true`) or NDJSON (`out_rfc7464 = false`).
    pub fn anonymize_rfc7464_as(
        &mut self,
        src: &[u8],
        dups_refuse: bool,
        out_rfc7464: bool,
    ) -> Result<(Vec<u8>, AnonymizeReport), AnonymizeError> {
        self.anonymize_line_stream(src, dups_refuse, true, out_rfc7464)
    }

    fn anonymize_line_stream(
        &mut self,
        src: &[u8],
        dups_refuse: bool,
        src_rfc7464: bool,
        out_rfc7464: bool,
    ) -> Result<(Vec<u8>, AnonymizeReport), AnonymizeError> {
        if src.len() > self.opts.max_memory_bytes {
            return Err(AnonymizeError::BudgetExceeded(format!(
                "input {} bytes exceeds max_memory_bytes {}",
                src.len(),
                self.opts.max_memory_bytes
            )));
        }
        let mut out = Vec::with_capacity(src.len());
        let mut acc = ReportAcc::default();
        let extra_warnings = self.salt_warnings();
        let sep = if src_rfc7464 { 0x1e } else { b'\n' };
        for raw_rec in src.split(|&b| b == sep) {
            let trimmed = raw_rec.trim_ascii();
            if trimmed.is_empty() {
                continue;
            }
            let line_out = self.anonymize_json_record(trimmed, dups_refuse, &mut acc)?;
            if out_rfc7464 {
                out.push(0x1e);
            }
            out.extend_from_slice(&line_out);
            out.push(b'\n');
            if out.len() > self.opts.max_memory_bytes {
                return Err(AnonymizeError::BudgetExceeded(format!(
                    "output exceeds max_memory_bytes {}",
                    self.opts.max_memory_bytes
                )));
            }
        }
        Ok((
            out,
            acc.finish(self.mode, self.key_fp.clone(), &extra_warnings),
        ))
    }

    fn anonymize_json_record(
        &mut self,
        record: &[u8],
        dups_refuse: bool,
        acc: &mut ReportAcc,
    ) -> Result<Vec<u8>, AnonymizeError> {
        let tape = json::build(record)
            .map_err(|_| AnonymizeError::Parse(String::from("invalid JSON record")))?;
        acc.records_processed = acc.records_processed.saturating_add(1);
        if tape.nodes().is_empty() {
            return Ok(Vec::new());
        }
        let entity_val = self
            .opts
            .per_entity_shift
            .as_deref()
            .and_then(|ep| find_entity_in_tape(&tape, ep));
        let mut out = Vec::with_capacity(record.len());
        let mut path = Vec::new();
        walk_tape_anon(
            self,
            &tape,
            0,
            dups_refuse,
            entity_val.as_deref(),
            &mut path,
            acc,
            &mut TapeWalkMode::Json { out: &mut out },
        )?;
        Ok(out)
    }

    /// Anonymizes tabular string records (`headers` + `rows`) in place into a new row vec.
    pub fn anonymize_records(
        &mut self,
        headers: &[String],
        rows: &[Vec<String>],
    ) -> Result<(Vec<Vec<String>>, AnonymizeReport), AnonymizeError> {
        let mut acc = ReportAcc::default();
        let mut out_rows = Vec::with_capacity(rows.len());
        let ent_idx = self.opts.per_entity_shift.as_deref().and_then(|ep| {
            if let Some(rest) = ep.strip_prefix('/') {
                (!rest.contains('/'))
                    .then(|| unescape_json_pointer_seg(rest))
                    .and_then(|seg| headers.iter().position(|h| h == &seg))
            } else {
                headers.iter().position(|h| h == ep)
            }
        });
        for row in rows {
            acc.records_processed = acc.records_processed.saturating_add(1);
            let entity_val = ent_idx.and_then(|i| row.get(i)).map(String::as_str);
            let mut out_row = Vec::with_capacity(row.len());
            for (ci, cell) in row.iter().enumerate() {
                let col_name = headers.get(ci).cloned().unwrap_or_default();
                let path = [col_name];
                if let Some(rule) = self.match_rule(&path).cloned() {
                    if rule.class == AnonClass::Drop {
                        acc.record_drop(&format_rule_path(&path));
                        continue;
                    }
                    let (rep, na, cl, changed) =
                        self.transform_str_with_status(&rule, &path, cell, entity_val);
                    if na {
                        acc.warned_na_phone = true;
                    }
                    if let Some(val) = rep {
                        if changed {
                            acc.record_transform(&format_rule_path(&path), rule.class.name(), cl);
                        }
                        out_row.push(val);
                    }
                } else {
                    out_row.push(cell.clone());
                }
            }
            out_rows.push(out_row);
        }
        let extra_warnings = self.salt_warnings();
        Ok((
            out_rows,
            acc.finish(self.mode, self.key_fp.clone(), &extra_warnings),
        ))
    }

    /// Scans a single JSON document (including pretty-printed multi-line JSON) using
    /// [`Detector`] and returns aggregate findings with zero raw values.
    pub fn detect_json(src: &[u8]) -> Result<Vec<DetectionFinding>, AnonymizeError> {
        let mut det = Detector::new();
        let tape = json::build(src)
            .map_err(|_| AnonymizeError::Parse(String::from("invalid JSON document")))?;
        if !tape.nodes().is_empty() {
            let mut path = Vec::new();
            detect_tape(&tape, 0, &mut path, &mut det);
        }
        Ok(det.findings())
    }

    /// Scans an NDJSON (`src_rfc7464 = false`) or RFC 7464 `0x1e`-delimited (`src_rfc7464 = true`,
    /// supporting multi-line records) buffer using [`Detector`], emitting zero raw values.
    pub fn detect_line_stream(
        src: &[u8],
        src_rfc7464: bool,
    ) -> Result<Vec<DetectionFinding>, AnonymizeError> {
        let mut det = Detector::new();
        let sep = if src_rfc7464 { 0x1e } else { b'\n' };
        for raw_rec in src.split(|&b| b == sep) {
            let line = if src_rfc7464 {
                raw_rec
            } else {
                raw_rec.strip_prefix(&[0x1e]).unwrap_or(raw_rec)
            };
            let trimmed = line.trim_ascii();
            if trimmed.is_empty() {
                continue;
            }
            let tape = json::build(trimmed)
                .map_err(|_| AnonymizeError::Parse(String::from("invalid JSON record")))?;
            if !tape.nodes().is_empty() {
                let mut path = Vec::new();
                detect_tape(&tape, 0, &mut path, &mut det);
            }
        }
        Ok(det.findings())
    }
}

/// Formats an `f64` cleanly without trailing `.0` for exact small integers and normalizing `-0.0`.
fn format_float_clean(v: f64) -> String {
    if !v.is_finite() {
        return String::from("0");
    }
    if v == 0.0 {
        return String::from("0");
    }
    if transform::floor_f64(v) == v && v.abs() < 1e15 {
        format!("{}", v as i64)
    } else {
        format!("{v}")
    }
}

#[inline]
fn push_json_str(out: &mut String, s: &str) {
    write_json_escaped_str_sink(s.as_bytes(), false, out);
}

#[inline]
fn push_json_str_bytes(out: &mut Vec<u8>, s: &str) {
    write_json_escaped_str(s.as_bytes(), false, out);
}

fn tape_str(tape: &TreeTape<'_>, idx: usize) -> Option<String> {
    let node = tape.nodes()[idx];
    let mut scratch = Vec::new();
    match tape.decode_string(node, &mut scratch) {
        Some(Ok(())) => core::str::from_utf8(&scratch).ok().map(String::from),
        Some(Err(_)) => None,
        None => core::str::from_utf8(tape.raw_bytes(node)?)
            .ok()
            .map(String::from),
    }
}

fn tape_number_str(tape: &TreeTape<'_>, idx: usize) -> Option<String> {
    let node = tape.nodes()[idx];
    match node.kind() {
        Some(NodeKind::Number) => tape
            .raw_bytes(node)
            .and_then(|b| core::str::from_utf8(b).ok())
            .map(String::from),
        Some(NodeKind::Int) => Some(format!("{}", node.lo as i64)),
        Some(NodeKind::Uint) => Some(format!("{}", node.lo)),
        Some(NodeKind::Float) => Some(format_float_clean(f64::from_bits(node.lo))),
        _ => None,
    }
}

fn tape_temporal_str(tape: &TreeTape<'_>, idx: usize) -> Option<String> {
    let node = tape.nodes()[idx];
    match node.kind() {
        Some(NodeKind::Date32) => {
            let mut buf = String::new();
            crate::model::write::write_date32_bytes(node.lo() as i32, &mut buf);
            Some(buf)
        }
        Some(NodeKind::Timestamp64) => {
            let mut buf = String::new();
            let unit_code = ((node.n() >> 16) & 3) as u8;
            let tz_id = (node.n() & 0xFFFF) as u16;
            crate::model::write::write_timestamp64_raw_bytes(
                node.lo() as i64,
                unit_code,
                tz_id,
                &mut buf,
            );
            Some(buf)
        }
        _ => None,
    }
}

fn check_tape_dups(
    tape: &TreeTape<'_>,
    idx: usize,
    path: &mut Vec<String>,
) -> Result<(), AnonymizeError> {
    let node = tape.nodes()[idx];
    match node.kind() {
        Some(NodeKind::Object) => {
            let end = tape.next_sibling(idx);
            let mut cur = idx + 1;
            let mut seen_keys = alloc::collections::BTreeSet::new();
            while cur < end {
                let key = tape_str(tape, cur).unwrap_or_default();
                let val_idx = cur + 1;
                if !seen_keys.insert(key.clone()) {
                    path.push(key);
                    let dup = format_rule_path(path);
                    path.pop();
                    return Err(AnonymizeError::DuplicateKey(dup));
                }
                path.push(key);
                check_tape_dups(tape, val_idx, path)?;
                path.pop();
                cur = tape.next_sibling(val_idx);
            }
        }
        Some(NodeKind::Array) => {
            let end = tape.next_sibling(idx);
            let mut cur = idx + 1;
            path.push(String::from("*"));
            while cur < end {
                check_tape_dups(tape, cur, path)?;
                cur = tape.next_sibling(cur);
            }
            path.pop();
        }
        _ => {}
    }
    Ok(())
}

/// Formats a field path as dot notation, or as an RFC 6901 JSON Pointer when any segment
/// is empty or contains `.`, `/`, or `~`.
#[must_use]
#[doc(hidden)]
pub fn format_rule_path(path: &[String]) -> String {
    if path
        .iter()
        .any(|s| s.is_empty() || s.contains(['.', '/', '~']))
    {
        let mut ptr = String::new();
        for seg in path {
            crate::model::pointer::push_seg(&mut ptr, seg);
        }
        ptr
    } else {
        path.join(".")
    }
}

pub(crate) fn push_lp_str(out: &mut String, tag: char, s: &str) {
    out.push(tag);
    out.push_str(&format!("{}:", s.len()));
    out.push_str(s);
}

pub(crate) fn build_scope(salt_tag: Option<&str>, per_field: bool, path: &[String]) -> String {
    let mut scope = String::new();
    if let Some(salt) = salt_tag {
        push_lp_str(&mut scope, 'S', salt);
    }
    if per_field {
        scope.push('P');
        scope.push_str(&format!("{}:", path.len()));
        for seg in path {
            scope.push_str(&format!("{}:", seg.len()));
            scope.push_str(seg);
        }
    }
    scope
}

pub(crate) fn compute_date_shift(
    key: &[u8],
    salt_tag: Option<&str>,
    per_field: bool,
    path: &[String],
    max_days: i32,
    entity_val: Option<&str>,
) -> i32 {
    let mut scope = build_scope(salt_tag, per_field, path);
    if let Some(ent) = entity_val {
        push_lp_str(&mut scope, 'E', ent);
    }
    derive_date_shift_days(key, &scope, max_days)
}

fn unescape_json_pointer_seg(seg: &str) -> String {
    crate::model::pointer::decode_seg(seg)
        .unwrap_or_else(|| seg.replace("~1", "/").replace("~0", "~"))
}

fn find_entity_in_tape(tape: &TreeTape<'_>, entity_field: &str) -> Option<String> {
    let segs: Vec<String> = if let Some(rest) = entity_field.strip_prefix('/') {
        rest.split('/').map(unescape_json_pointer_seg).collect()
    } else if entity_field.contains('.') {
        entity_field
            .split('.')
            .filter(|s| !s.is_empty())
            .map(String::from)
            .collect()
    } else {
        alloc::vec![String::from(entity_field)]
    };
    if segs.is_empty() {
        return None;
    }
    let mut cur_idx = 0usize;
    for seg in &segs {
        let node = tape.nodes().get(cur_idx).copied()?;
        if node.kind() != Some(NodeKind::Object) {
            return None;
        }
        let end = tape.next_sibling(cur_idx);
        let mut child = cur_idx + 1;
        let mut found = None;
        while child < end {
            let key = tape_str(tape, child)?;
            let val_idx = child + 1;
            if key == *seg {
                found = Some(val_idx);
                break;
            }
            child = tape.next_sibling(val_idx);
        }
        cur_idx = found?;
    }
    tape_str(tape, cur_idx)
        .or_else(|| tape_number_str(tape, cur_idx))
        .or_else(|| tape_temporal_str(tape, cur_idx))
}

fn detect_tape(tape: &TreeTape<'_>, idx: usize, path: &mut Vec<String>, det: &mut Detector) {
    let node = tape.nodes()[idx];
    match node.kind() {
        Some(NodeKind::Object) => {
            let end = tape.next_sibling(idx);
            let mut cur = idx + 1;
            while cur < end {
                let k = tape_str(tape, cur).unwrap_or_default();
                let val_idx = cur + 1;
                path.push(k);
                detect_tape(tape, val_idx, path, det);
                path.pop();
                cur = tape.next_sibling(val_idx);
            }
        }
        Some(NodeKind::Array) => {
            let end = tape.next_sibling(idx);
            let mut cur = idx + 1;
            path.push(String::from("*"));
            while cur < end {
                detect_tape(tape, cur, path, det);
                cur = tape.next_sibling(cur);
            }
            path.pop();
        }
        Some(NodeKind::String) => {
            if !path.is_empty()
                && let Some(s) = tape_str(tape, idx)
            {
                det.observe_str(&format_rule_path(path), &s);
            }
        }
        _ => {}
    }
}

fn require_direct_prov(
    prov: &[TapeProvenance],
    idx: usize,
    pstr: &str,
) -> Result<crate::model::cst::tree::ChildId, AnonymizeError> {
    match prov.get(idx).copied() {
        Some(TapeProvenance::Direct(cid)) => Ok(cid),
        Some(TapeProvenance::YamlAlias { .. }) => Err(AnonymizeError::Edit(format!(
            "cannot anonymize aliased YAML node at '{pstr}' (fail-closed)"
        ))),
        Some(TapeProvenance::YamlInherited { .. }) => Err(AnonymizeError::Edit(format!(
            "cannot anonymize inherited YAML merge node at '{pstr}' (fail-closed)"
        ))),
        None => Err(AnonymizeError::Edit(format!(
            "missing CST provenance at '{pstr}' (fail-closed)"
        ))),
    }
}

#[derive(Clone)]
enum OwnedEditStep {
    Key(String),
    Index(usize),
}

enum AnonCstTarget {
    Node(crate::model::cst::tree::ChildId),
    Path(Vec<OwnedEditStep>),
}

fn resolve_cst_target(
    fmt: FormatId,
    prov: &[TapeProvenance],
    cid_counts: &alloc::collections::BTreeMap<crate::model::cst::tree::ChildId, usize>,
    idx: usize,
    edit_steps: &[OwnedEditStep],
    pstr: &str,
) -> Result<AnonCstTarget, AnonymizeError> {
    if fmt == FormatId::Markdown
        && matches!(edit_steps.first(), Some(OwnedEditStep::Key(k)) if k == "frontmatter")
    {
        return Ok(AnonCstTarget::Path(edit_steps.to_vec()));
    }
    let cid = require_direct_prov(prov, idx, pstr)?;
    if cid_counts.get(&cid).copied().unwrap_or(0) > 1 {
        return Err(AnonymizeError::Edit(format!(
            "cannot anonymize shared coarse CST node at '{pstr}' (fail-closed)"
        )));
    }
    Ok(AnonCstTarget::Node(cid))
}

enum TapeWalkMode<'a> {
    Cst {
        prov: &'a [TapeProvenance],
        cid_counts: &'a BTreeMap<crate::model::cst::tree::ChildId, usize>,
        fmt: FormatId,
        edit_steps: &'a mut Vec<OwnedEditStep>,
        ops: &'a mut Vec<(AnonCstTarget, Option<ValueSpec>)>,
    },
    Json {
        out: &'a mut Vec<u8>,
    },
}

#[allow(clippy::too_many_arguments)]
fn walk_tape_anon(
    anon: &mut Anonymizer,
    tape: &TreeTape<'_>,
    idx: usize,
    dups_refuse: bool,
    entity_val: Option<&str>,
    path: &mut Vec<String>,
    acc: &mut ReportAcc,
    mode: &mut TapeWalkMode<'_>,
) -> Result<(), AnonymizeError> {
    let node = tape.nodes()[idx];
    // Fail-closed rule check for Drop / Redact / Token / Keep across containers and scalars.
    if let Some(rule) = anon.match_rule(path).cloned() {
        let pstr = format_rule_path(path);
        match rule.class {
            AnonClass::Drop => {
                if let TapeWalkMode::Cst {
                    prov,
                    cid_counts,
                    fmt,
                    edit_steps,
                    ops,
                } = mode
                {
                    if dups_refuse {
                        check_tape_dups(tape, idx, path)?;
                    }
                    let tgt = resolve_cst_target(*fmt, prov, cid_counts, idx, edit_steps, &pstr)?;
                    acc.record_drop(&pstr);
                    ops.push((tgt, None));
                    return Ok(());
                }
            }
            AnonClass::Redact if !matches!(node.kind(), Some(NodeKind::String)) => {
                if dups_refuse {
                    check_tape_dups(tape, idx, path)?;
                }
                match mode {
                    TapeWalkMode::Cst {
                        prov,
                        cid_counts,
                        fmt,
                        edit_steps,
                        ops,
                    } => {
                        let tgt =
                            resolve_cst_target(*fmt, prov, cid_counts, idx, edit_steps, &pstr)?;
                        acc.record_transform(&pstr, rule.class.name(), false);
                        ops.push((tgt, Some(ValueSpec::String(String::from("[REDACTED]")))));
                    }
                    TapeWalkMode::Json { out } => {
                        acc.record_transform(&pstr, rule.class.name(), false);
                        out.extend_from_slice(b"\"[REDACTED]\"");
                    }
                }
                return Ok(());
            }
            AnonClass::Token if matches!(node.kind(), Some(NodeKind::Object | NodeKind::Array)) => {
                return Err(AnonymizeError::Edit(format!(
                    "cannot apply token class to container node at '{pstr}' (fail-closed)"
                )));
            }
            AnonClass::Keep => {
                if dups_refuse {
                    check_tape_dups(tape, idx, path)?;
                }
                if let TapeWalkMode::Json { out } = mode {
                    emit_raw_tape_json(tape, idx, out);
                }
                return Ok(());
            }
            _ => {}
        }
    }
    match node.kind() {
        Some(NodeKind::Object) => {
            if let TapeWalkMode::Json { out } = mode {
                out.push(b'{');
            }
            let end = tape.next_sibling(idx);
            let mut cur = idx + 1;
            let mut first = true;
            let mut seen_keys = dups_refuse.then(alloc::collections::BTreeSet::new);
            while cur < end {
                let key = tape_str(tape, cur).unwrap_or_default();
                let val_idx = cur + 1;
                if let Some(ref mut sk) = seen_keys
                    && !sk.insert(key.clone())
                {
                    path.push(key);
                    let dup = format_rule_path(path);
                    path.pop();
                    return Err(AnonymizeError::DuplicateKey(dup));
                }
                path.push(key.clone());
                match mode {
                    TapeWalkMode::Cst { edit_steps, .. } => {
                        edit_steps.push(OwnedEditStep::Key(key));
                        walk_tape_anon(
                            anon,
                            tape,
                            val_idx,
                            dups_refuse,
                            entity_val,
                            path,
                            acc,
                            mode,
                        )?;
                        if let TapeWalkMode::Cst { edit_steps, .. } = mode {
                            edit_steps.pop();
                        }
                    }
                    TapeWalkMode::Json { out } => {
                        if anon
                            .match_rule(path)
                            .is_some_and(|r| r.class == AnonClass::Drop)
                        {
                            if dups_refuse {
                                check_tape_dups(tape, val_idx, path)?;
                            }
                            acc.record_drop(&format_rule_path(path));
                            path.pop();
                            cur = tape.next_sibling(val_idx);
                            continue;
                        }
                        if !first {
                            out.push(b',');
                        }
                        first = false;
                        push_json_str_bytes(out, &key);
                        out.push(b':');
                        walk_tape_anon(
                            anon,
                            tape,
                            val_idx,
                            dups_refuse,
                            entity_val,
                            path,
                            acc,
                            mode,
                        )?;
                    }
                }
                path.pop();
                cur = tape.next_sibling(val_idx);
            }
            if let TapeWalkMode::Json { out } = mode {
                out.push(b'}');
            }
        }
        Some(NodeKind::Array) => {
            if let TapeWalkMode::Json { out } = mode {
                out.push(b'[');
            }
            let end = tape.next_sibling(idx);
            let mut cur = idx + 1;
            let mut arr_idx = 0usize;
            let mut first = true;
            path.push(String::from("*"));
            while cur < end {
                match mode {
                    TapeWalkMode::Cst { edit_steps, .. } => {
                        edit_steps.push(OwnedEditStep::Index(arr_idx));
                        walk_tape_anon(anon, tape, cur, dups_refuse, entity_val, path, acc, mode)?;
                        if let TapeWalkMode::Cst { edit_steps, .. } = mode {
                            edit_steps.pop();
                        }
                    }
                    TapeWalkMode::Json { out } => {
                        if anon
                            .match_rule(path)
                            .is_some_and(|r| r.class == AnonClass::Drop)
                        {
                            if dups_refuse {
                                check_tape_dups(tape, cur, path)?;
                            }
                            acc.record_drop(&format_rule_path(path));
                            cur = tape.next_sibling(cur);
                            continue;
                        }
                        if !first {
                            out.push(b',');
                        }
                        first = false;
                        walk_tape_anon(anon, tape, cur, dups_refuse, entity_val, path, acc, mode)?;
                    }
                }
                arr_idx += 1;
                cur = tape.next_sibling(cur);
            }
            path.pop();
            if let TapeWalkMode::Json { out } = mode {
                out.push(b']');
            }
        }
        Some(NodeKind::String) => {
            let rule = anon.match_rule(path).cloned();
            match mode {
                TapeWalkMode::Cst {
                    prov,
                    cid_counts,
                    fmt,
                    edit_steps,
                    ops,
                } => {
                    if let Some(rule) = rule {
                        let pstr = format_rule_path(path);
                        let tgt =
                            resolve_cst_target(*fmt, prov, cid_counts, idx, edit_steps, &pstr)?;
                        if let Some(s) = tape_str(tape, idx) {
                            let (rep, na, cl, changed) =
                                anon.transform_str_with_status(&rule, path, &s, entity_val);
                            if na {
                                acc.warned_na_phone = true;
                            }
                            if let Some(v) = rep
                                && changed
                            {
                                acc.record_transform(&pstr, rule.class.name(), cl);
                                ops.push((tgt, Some(ValueSpec::String(v))));
                            }
                        }
                    }
                }
                TapeWalkMode::Json { out } => {
                    let s = tape_str(tape, idx).unwrap_or_default();
                    if let Some(rule) = rule {
                        let (rep, na, cl, changed) =
                            anon.transform_str_with_status(&rule, path, &s, entity_val);
                        if na {
                            acc.warned_na_phone = true;
                        }
                        if let Some(v) = rep {
                            if changed {
                                acc.record_transform(
                                    &format_rule_path(path),
                                    rule.class.name(),
                                    cl,
                                );
                            }
                            push_json_str_bytes(out, &v);
                        } else {
                            out.extend_from_slice(b"null");
                        }
                    } else {
                        push_json_str_bytes(out, &s);
                    }
                }
            }
        }
        Some(NodeKind::Null | NodeKind::False | NodeKind::True) => {
            let lit = match node.kind() {
                Some(NodeKind::True) => "true",
                Some(NodeKind::False) => "false",
                _ => "null",
            };
            if let Some(rule) = anon.match_rule(path).cloned()
                && rule.class == AnonClass::Token
            {
                let pstr = format_rule_path(path);
                let tok = anon_token(&anon.key, &anon.scope_for(&rule, path), lit);
                match mode {
                    TapeWalkMode::Cst {
                        prov,
                        cid_counts,
                        fmt,
                        edit_steps,
                        ops,
                    } => {
                        let tgt =
                            resolve_cst_target(*fmt, prov, cid_counts, idx, edit_steps, &pstr)?;
                        acc.record_transform(&pstr, rule.class.name(), false);
                        ops.push((tgt, Some(ValueSpec::String(tok))));
                    }
                    TapeWalkMode::Json { out } => {
                        acc.record_transform(&pstr, rule.class.name(), false);
                        push_json_str_bytes(out, &tok);
                    }
                }
            } else if let TapeWalkMode::Json { out } = mode {
                out.extend_from_slice(lit.as_bytes());
            }
        }
        Some(NodeKind::Date32 | NodeKind::Timestamp64) => {
            if let TapeWalkMode::Cst {
                prov,
                cid_counts,
                fmt,
                edit_steps,
                ops,
            } = mode
            {
                if let Some(rule) = anon.match_rule(path).cloned()
                    && let Some(raw_dt) = tape_temporal_str(tape, idx)
                {
                    let pstr = format_rule_path(path);
                    let tgt = resolve_cst_target(*fmt, prov, cid_counts, idx, edit_steps, &pstr)?;
                    match rule.class {
                        AnonClass::DateShift { max_days } => {
                            let shift = anon.date_shift_for(&rule, path, max_days, entity_val);
                            if let Some((shifted, clamped)) = anon_date_shift(&raw_dt, shift) {
                                acc.record_transform(&pstr, rule.class.name(), clamped);
                                let spec = if *fmt == FormatId::Toml {
                                    ValueSpec::Raw(shifted)
                                } else {
                                    ValueSpec::String(shifted)
                                };
                                ops.push((tgt, Some(spec)));
                            }
                        }
                        AnonClass::Token => {
                            let tok = anon_token(&anon.key, &anon.scope_for(&rule, path), &raw_dt);
                            acc.record_transform(&pstr, rule.class.name(), false);
                            ops.push((tgt, Some(ValueSpec::String(tok))));
                        }
                        _ => {}
                    }
                }
            } else if let TapeWalkMode::Json { out } = mode {
                out.extend_from_slice(b"null");
            }
        }
        Some(NodeKind::Number | NodeKind::Int | NodeKind::Uint | NodeKind::Float) => {
            let rule = anon.match_rule(path).cloned();
            let raw_num = tape_number_str(tape, idx);
            let transformed =
                rule.as_ref()
                    .zip(raw_num.as_deref())
                    .and_then(|(r, raw)| match r.class {
                        AnonClass::NumericBucket { width } => canonicalize_number(raw)
                            .parse::<f64>()
                            .ok()
                            .and_then(|x| anon_numeric_bucket(x, width))
                            .map(Ok),
                        AnonClass::NumericJitter { rel } => {
                            anon_numeric_jitter(&anon.key, &anon.scope_for(r, path), raw, rel)
                                .map(Ok)
                        }
                        AnonClass::Token => Some(Err(anon_token(
                            &anon.key,
                            &anon.scope_for(r, path),
                            &canonicalize_number(raw),
                        ))),
                        _ => None,
                    });
            match mode {
                TapeWalkMode::Cst {
                    prov,
                    cid_counts,
                    fmt,
                    edit_steps,
                    ops,
                } => {
                    if let Some(rule) = rule {
                        let pstr = format_rule_path(path);
                        let tgt =
                            resolve_cst_target(*fmt, prov, cid_counts, idx, edit_steps, &pstr)?;
                        if let Some(res) = transformed {
                            let spec = match res {
                                Ok(v) => float_to_value_spec(v),
                                Err(tok) => ValueSpec::String(tok),
                            };
                            acc.record_transform(&pstr, rule.class.name(), false);
                            ops.push((tgt, Some(spec)));
                        }
                    }
                }
                TapeWalkMode::Json { out } => {
                    if let (Some(rule), Some(res)) = (rule, transformed) {
                        acc.record_transform(&format_rule_path(path), rule.class.name(), false);
                        match res {
                            Ok(v) => out.extend_from_slice(format_float_clean(v).as_bytes()),
                            Err(tok) => push_json_str_bytes(out, &tok),
                        }
                    } else {
                        out.extend_from_slice(raw_num.as_deref().unwrap_or("0").as_bytes());
                    }
                }
            }
        }
        _ => {
            if let TapeWalkMode::Json { out } = mode {
                out.extend_from_slice(b"null");
            }
        }
    }
    Ok(())
}

fn float_to_value_spec(v: f64) -> ValueSpec {
    if v == 0.0 {
        ValueSpec::Int(0)
    } else if transform::floor_f64(v) == v
        && v >= (i64::MIN as f64)
        && v <= (i64::MAX as f64)
        && v.abs() < 1e15
    {
        ValueSpec::Int(v as i64)
    } else {
        ValueSpec::Float(v)
    }
}

fn emit_raw_tape_json(tape: &TreeTape<'_>, idx: usize, out: &mut Vec<u8>) {
    let wo = WriteOptions {
        compact: true,
        ..WriteOptions::default()
    };
    let _ = crate::model::write::write_tape_json_at(tape, idx, &wo, out);
    if out.last() == Some(&b'\n') {
        out.pop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn length_prefixed_hmac_prevents_delimiter_ambiguity() {
        let k = b"test-secret-key-at-least-32-bytes!";
        let a = derive_tag(k, "a\0b", "c", b"d");
        let b = derive_tag(k, "a", "b\0c", b"d");
        assert_ne!(a, b);
    }

    #[test]
    fn canonical_number_equates_100_100_0_and_neg_zero() {
        assert_eq!(canonicalize_number("100"), "100");
        assert_eq!(canonicalize_number("100.0"), "100");
        assert_eq!(canonicalize_number("100.000"), "100");
        assert_eq!(canonicalize_number("1e2"), "100");
        assert_eq!(canonicalize_number("-0.0"), "0");
        assert_eq!(canonicalize_number("0.00"), "0");
        assert_eq!(canonicalize_number("0"), "0");
        assert_eq!(canonicalize_number("1.50"), "1.5");
        let k = b"0123456789abcdef0123456789abcdef";
        assert_eq!(
            anon_numeric_jitter(k, "", "100", 0.1),
            anon_numeric_jitter(k, "", "100.0", 0.1)
        );
        assert_eq!(anon_numeric_jitter(k, "", "-0.0", 0.1), Some(0.0));
    }

    #[test]
    fn date_shift_leap_day_and_clamp() {
        // 2024-02-29 + 365 days -> 2025-02-28 (non-leap year).
        let (s, clamped) = anon_date_shift("2024-02-29T12:34:56.789Z", 365).unwrap();
        assert_eq!(s, "2025-02-28T12:34:56.789Z");
        assert!(!clamped);
        let (lo, lc) = anon_date_shift("0001-01-05", -30).unwrap();
        assert_eq!(lo, "0001-01-01");
        assert!(lc);
        let (hi, hc) = anon_date_shift("9999-12-20", 30).unwrap();
        assert_eq!(hi, "9999-12-31");
        assert!(hc);
    }

    #[test]
    fn key_spec_rejects_bad_hex_and_empty() {
        assert!(parse_key_spec("").is_err());
        assert!(parse_key_spec("hex:").is_err());
        assert!(parse_key_spec("hex:ab cd").is_err());
        assert!(parse_key_spec("hex:abc").is_err());
        assert!(parse_key_spec("hex:zzzz").is_err());
        assert_eq!(parse_key_spec("hex:0a0b").unwrap(), vec![0x0a, 0x0b]);
        assert_eq!(parse_key_spec("raw-key").unwrap(), b"raw-key");
    }

    #[test]
    fn phone_preserves_international_lengths_and_flags_na_555() {
        let k = b"0123456789abcdef0123456789abcdef";
        let (intl, is_na) = anon_phone(k, "", "+44 20 7946 0958", false);
        assert!(intl.starts_with('+'));
        assert!(!is_na);
        assert_eq!(
            intl.bytes().filter(|b| b.is_ascii_digit()).count(),
            "+44 20 7946 0958"
                .bytes()
                .filter(|b| b.is_ascii_digit())
                .count()
        );
        let (na, used_na) = anon_phone(k, "", "(415) 555-1234", false);
        assert!(used_na);
        assert!(na.contains("555-01"), "{na}");
        let (na_full, used_na2) = anon_phone(k, "", "(415) 555-1234", true);
        assert!(!used_na2);
        assert_eq!(na_full.len(), "(415) 555-1234".len());
    }

    #[test]
    fn report_never_contains_raw_values_or_keys() {
        let key = b"super-secret-production-key-9999";
        let opts = AnonymizeOptions {
            rules: vec![AnonRule::parse_cli("email=email").unwrap()],
            ..Default::default()
        };
        let mut anon = Anonymizer::new(key, AnonMode::Pseudonymize, opts).unwrap();
        let src = br#"{"email":"alice@secretcorp.com"}"#;
        let (out, rep) = anon.anonymize_ndjson(src, false).unwrap();
        let out_s = core::str::from_utf8(&out).unwrap();
        assert!(out_s.contains(".invalid"), "{out_s}");
        assert!(!out_s.contains("alice@secretcorp.com"), "{out_s}");
        let json = rep.to_json();
        assert!(!json.contains("alice@secretcorp.com"), "{json}");
        assert!(!json.contains("super-secret"), "{json}");
    }

    #[cfg(all(feature = "fmt-markdown", feature = "fmt-yaml"))]
    #[test]
    fn anonymize_cst_markdown_frontmatter_preserves_siblings_and_fails_closed_on_coarse_nodes() {
        let md = concat!(
            "---\n",
            "# doc header\n",
            "title: Public Title\n",
            "email: alice@corp.com\n",
            "secret: dropme\n",
            "---\n\n",
            "# Hello\n\nProse body.\n",
        );
        let opts = AnonymizeOptions {
            rules: vec![
                AnonRule::parse_cli("frontmatter.email=email").unwrap(),
                AnonRule::parse_cli("frontmatter.secret=drop").unwrap(),
            ],
            ..Default::default()
        };
        let mut anon = Anonymizer::new(&derive_seed_key(42), AnonMode::SeededTest, opts).unwrap();
        let (out, _rep) = anon
            .anonymize_cst(md.as_bytes(), FormatId::Markdown, false)
            .unwrap();
        let s = core::str::from_utf8(&out).unwrap();
        assert!(s.contains("# doc header"), "lost comment:\n{s}");
        assert!(s.contains("title: Public Title"), "corrupted sibling:\n{s}");
        assert!(s.contains(".invalid"), "email not anonymized:\n{s}");
        assert!(!s.contains("alice@corp.com"), "raw email leaked:\n{s}");
        assert!(!s.contains("secret:"), "secret not dropped:\n{s}");
        assert!(s.contains("# Hello\n\nProse body.\n"), "lost prose:\n{s}");

        // Shared coarse `ChildId` (multiple value nodes mapping to same ChildId) must fail closed.
        let shared_cid = crate::model::cst::tree::ChildId(42);
        let prov = vec![
            TapeProvenance::Direct(shared_cid),
            TapeProvenance::Direct(shared_cid),
        ];
        let mut counts = alloc::collections::BTreeMap::new();
        counts.insert(shared_cid, 2usize);
        let err = resolve_cst_target(
            FormatId::Json,
            &prov,
            &counts,
            0,
            &[OwnedEditStep::Key(String::from("a"))],
            "a",
        );
        assert!(matches!(err, Err(AnonymizeError::Edit(_))));
    }
}
