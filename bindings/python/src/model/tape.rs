//! TreeTape/CapturedVal path: Iterative `TreeTape` decoder across all non-JSON tree, markup, and config formats
//! (YAML, TOML, XML, HTML, CBOR, MsgPack, JSONC, JSON5, HCL, INI, CSV, Parquet, etc.) via
//! `stury::formats::dispatch::{with_doc_tape, for_each_doc_tape}`.
//!
//! Uses an explicit heap stack (100k+ depth safe — zero recursive Rust call-stack growth).
//! XML/HTML `Document`/`Element` trees match `src/serde_bridge.rs`: `Document` unwraps to its
//! root `Element`, attributes pair as `@name`, non-whitespace text collects into `#text` (or
//! plain text when an element has no attributes or child elements), and repeated child elements
//! with the same tag group into arrays.

use pyo3::prelude::*;
use stury::FormatId;
use stury::formats::dispatch::{ReadOptions, for_each_doc_tape, with_doc_tape};
use stury::model::{NodeKind, NodeRole, TreeTape, node_flags, unescape_json_string_append};

use super::errors::ErrorCollector;
use super::hooks::_CompiledModel;
use super::plan::ModelPlan;
use super::spec::DuplicateMode;
use super::validators::{CapturedVal, ValCtx, validate_captured};
use crate::convert::format_decimal;
use crate::error::{SturySyntaxError, stury_err};

enum BuildFrame {
    Array {
        items: Vec<CapturedVal>,
        end_idx: usize,
    },
    Object {
        entries: Vec<(String, CapturedVal)>,
        pending_key: Option<String>,
        end_idx: usize,
    },
    Element {
        tag: String,
        entries: Vec<(String, CapturedVal)>,
        kids: Vec<(String, Vec<CapturedVal>)>,
        raw_text: String,
        non_ws_text: String,
        end_idx: usize,
    },
}

fn decode_tape_str(
    tape: &TreeTape<'_>,
    node_idx: usize,
    scratch: &mut Vec<u8>,
) -> Result<String, ()> {
    let node = tape.nodes()[node_idx];
    let raw = tape.raw_bytes(node).ok_or(())?;
    if (node.flags() & node_flags::NEEDS_DECODE) != 0 {
        scratch.clear();
        unescape_json_string_append(raw, scratch).map_err(|_| ())?;
        std::str::from_utf8(scratch)
            .map(str::to_owned)
            .map_err(|_| ())
    } else {
        std::str::from_utf8(raw).map(str::to_owned).map_err(|_| ())
    }
}

fn lossy_node_str(tape: &TreeTape<'_>, node_idx: usize, scratch: &mut Vec<u8>) -> String {
    decode_tape_str(tape, node_idx, scratch).unwrap_or_else(|()| {
        let raw = tape.raw_bytes(tape.nodes()[node_idx]).unwrap_or(&[]);
        String::from_utf8_lossy(raw).into_owned()
    })
}

fn format_timestamp64_key(ticks: i64, meta: u32) -> String {
    let tz_id = (meta & 0xFFFF) as u16;
    let unit = (meta >> 16) & 3;
    let t = i128::from(ticks);
    let (us_i128, extra_ns) = match unit {
        0 => (t * 1_000_000, None),
        1 => (t * 1_000, None),
        2 => (t, None),
        _ => (t.div_euclid(1_000), Some(t.rem_euclid(1_000))),
    };
    let mut out = if let Ok(us) = i64::try_from(us_i128) {
        let base = stury::model::datetime::format_timestamp_us_iso(us);
        if let Some(ns) = extra_ns
            && ns != 0
        {
            let secs = base.split('.').next().unwrap_or(&base);
            let sub_us = us.rem_euclid(1_000_000);
            let frac = format!("{sub_us:06}{ns:03}");
            format!("{secs}.{}", frac.trim_end_matches('0'))
        } else {
            base
        }
    } else {
        ticks.to_string()
    };
    match tz_id {
        0 => {}
        1 => out.push('Z'),
        other => {
            out.push_str(";tz=");
            out.push_str(&other.to_string());
        }
    }
    out
}

fn finish_element(
    mut entries: Vec<(String, CapturedVal)>,
    kids: Vec<(String, Vec<CapturedVal>)>,
    raw_text: String,
    non_ws_text: String,
) -> CapturedVal {
    if entries.is_empty() && kids.is_empty() {
        return CapturedVal::Str(raw_text);
    }
    if !non_ws_text.is_empty() {
        entries.push((String::from("#text"), CapturedVal::Str(non_ws_text)));
    }
    for (tag, mut list) in kids {
        let child_val = if list.len() == 1 {
            list.pop().unwrap_or(CapturedVal::Null)
        } else {
            CapturedVal::Array(list)
        };
        entries.push((tag, child_val));
    }
    CapturedVal::Object(entries)
}

/// Iteratively converts a [`TreeTape`] subtree starting at `root_idx` into [`CapturedVal`]
/// using an explicit heap stack (safe at 100k+ container nesting depth).
pub fn tape_to_captured(tape: &TreeTape<'_>, root_idx: usize) -> Result<CapturedVal, String> {
    let nodes = tape.nodes();
    if root_idx >= nodes.len() {
        return Err(String::from("empty document tape"));
    }

    // Unwrap XML/HTML `Document` wrapper to its first child `Element`.
    let mut start_idx = root_idx;
    if nodes[start_idx].kind() == Some(NodeKind::Document) {
        let doc_end = tape.next_sibling(start_idx);
        let mut cur = start_idx + 1;
        while cur < doc_end {
            if nodes[cur].kind() == Some(NodeKind::Element) {
                start_idx = cur;
                break;
            }
            cur = tape.next_sibling(cur);
        }
    }

    let root_end = tape.next_sibling(start_idx);
    let mut stack: Vec<BuildFrame> = Vec::new();
    let mut scratch: Vec<u8> = Vec::new();
    let mut idx = start_idx;
    let mut completed: Option<CapturedVal> = None;

    while idx < root_end || !stack.is_empty() {
        // Close any finished container frames whose end_idx <= idx.
        while let Some(top) = stack.last() {
            let end_idx = match top {
                BuildFrame::Array { end_idx, .. }
                | BuildFrame::Object { end_idx, .. }
                | BuildFrame::Element { end_idx, .. } => *end_idx,
            };
            if idx < end_idx {
                break;
            }
            let (finished, elem_tag) = match stack.pop().unwrap() {
                BuildFrame::Array { items, .. } => (CapturedVal::Array(items), None),
                BuildFrame::Object { entries, .. } => (CapturedVal::Object(entries), None),
                BuildFrame::Element {
                    tag,
                    entries,
                    kids,
                    raw_text,
                    non_ws_text,
                    ..
                } => (
                    finish_element(entries, kids, raw_text, non_ws_text),
                    Some(tag),
                ),
            };
            if let Some(parent) = stack.last_mut() {
                match parent {
                    BuildFrame::Array { items, .. } => items.push(finished),
                    BuildFrame::Object {
                        entries,
                        pending_key,
                        ..
                    } => {
                        if let Some(k) = pending_key.take() {
                            entries.push((k, finished));
                        }
                    }
                    BuildFrame::Element { kids, .. } => {
                        let tag = elem_tag.unwrap_or_default();
                        if let Some((_, list)) = kids.iter_mut().find(|(t, _)| *t == tag) {
                            list.push(finished);
                        } else {
                            kids.push((tag, vec![finished]));
                        }
                    }
                }
            } else {
                completed = Some(finished);
            }
        }
        if idx >= root_end {
            break;
        }

        let node = nodes[idx];
        let kind = node
            .kind()
            .ok_or_else(|| String::from("invalid tape node kind"))?;

        // Specialized handling inside XML/HTML `Element` frames matching `src/serde_bridge.rs`.
        if let Some(BuildFrame::Element { end_idx, .. }) = stack.last() {
            let elem_end = *end_idx;
            match kind {
                NodeKind::String
                    if idx + 1 < elem_end && nodes[idx + 1].kind() == Some(NodeKind::Attr) =>
                {
                    let name = lossy_node_str(tape, idx, &mut scratch);
                    let val = lossy_node_str(tape, idx + 1, &mut scratch);
                    if let Some(BuildFrame::Element { entries, .. }) = stack.last_mut() {
                        entries.push((format!("@{name}"), CapturedVal::Str(val)));
                    }
                    idx += 2;
                    continue;
                }
                NodeKind::Element => {
                    let end_idx = tape.next_sibling(idx);
                    let tag = if idx + 1 < end_idx {
                        lossy_node_str(tape, idx + 1, &mut scratch)
                    } else {
                        String::new()
                    };
                    stack.push(BuildFrame::Element {
                        tag,
                        entries: Vec::new(),
                        kids: Vec::new(),
                        raw_text: String::new(),
                        non_ws_text: String::new(),
                        end_idx,
                    });
                    idx = (idx + 2).min(end_idx);
                    continue;
                }
                NodeKind::Text => {
                    let s = lossy_node_str(tape, idx, &mut scratch);
                    if let Some(BuildFrame::Element {
                        raw_text,
                        non_ws_text,
                        ..
                    }) = stack.last_mut()
                    {
                        raw_text.push_str(&s);
                        if !node.is_ws_only() {
                            non_ws_text.push_str(&s);
                        }
                    }
                    idx += 1;
                    continue;
                }
                _ => {
                    // Skip non-content markup trivia (comments, PIs, doctypes).
                    idx = tape.next_sibling(idx);
                    continue;
                }
            }
        }

        let is_key = node.role() == Some(NodeRole::Key);
        if is_key {
            if kind.is_container() {
                if let Some(BuildFrame::Object { pending_key, .. }) = stack.last_mut() {
                    *pending_key = Some(String::from("<container-key>"));
                }
                idx = tape.next_sibling(idx);
                continue;
            }
            let key_s = match kind {
                NodeKind::String | NodeKind::Text | NodeKind::Attr | NodeKind::Pi => {
                    decode_tape_str(tape, idx, &mut scratch)
                        .map_err(|()| String::from("invalid UTF-8 key in document tape"))?
                }
                NodeKind::Null => String::from("null"),
                NodeKind::True => String::from("true"),
                NodeKind::False => String::from("false"),
                NodeKind::Int => (node.lo() as i64).to_string(),
                NodeKind::Uint => node.lo().to_string(),
                NodeKind::Float => f64::from_bits(node.lo()).to_string(),
                NodeKind::Date32 => (node.lo() as i32).to_string(),
                NodeKind::Timestamp64 => format_timestamp64_key(node.lo() as i64, node.n()),
                NodeKind::Decimal64 => {
                    let scale = ((node.n() >> 8) & 0xFF) as i8;
                    format_decimal(i128::from(node.lo() as i64), scale)
                }
                _ => {
                    let raw = tape.raw_bytes(node).unwrap_or(&[]);
                    String::from_utf8_lossy(raw).into_owned()
                }
            };
            if let Some(BuildFrame::Object { pending_key, .. }) = stack.last_mut() {
                *pending_key = Some(key_s);
            }
            idx += 1;
            continue;
        }

        match kind {
            NodeKind::Array => {
                let end_idx = tape.next_sibling(idx);
                stack.push(BuildFrame::Array {
                    items: Vec::new(),
                    end_idx,
                });
                idx += 1;
                continue;
            }
            NodeKind::Object => {
                let end_idx = tape.next_sibling(idx);
                stack.push(BuildFrame::Object {
                    entries: Vec::new(),
                    pending_key: None,
                    end_idx,
                });
                idx += 1;
                continue;
            }
            NodeKind::Element => {
                let end_idx = tape.next_sibling(idx);
                let tag = if idx + 1 < end_idx {
                    lossy_node_str(tape, idx + 1, &mut scratch)
                } else {
                    String::new()
                };
                stack.push(BuildFrame::Element {
                    tag,
                    entries: Vec::new(),
                    kids: Vec::new(),
                    raw_text: String::new(),
                    non_ws_text: String::new(),
                    end_idx,
                });
                idx = (idx + 2).min(end_idx);
                continue;
            }
            NodeKind::Document => {
                idx += 1;
                continue;
            }
            _ => {}
        }

        let val = match kind {
            NodeKind::Null => CapturedVal::Null,
            NodeKind::True => CapturedVal::Bool(true),
            NodeKind::False => CapturedVal::Bool(false),
            NodeKind::Int => CapturedVal::Int(node.lo() as i64),
            NodeKind::Uint => CapturedVal::Uint(node.lo()),
            NodeKind::Float => CapturedVal::Float(f64::from_bits(node.lo())),
            NodeKind::Date32 => CapturedVal::Date32(node.lo() as i32),
            NodeKind::Timestamp64 => CapturedVal::Timestamp64 {
                ticks: node.lo() as i64,
                tz_id: (node.n() & 0xFFFF) as u16,
                unit: ((node.n() >> 16) & 0xFF) as u8,
            },
            NodeKind::Decimal64 => {
                let scale = ((node.n() >> 8) & 0xFF) as i8;
                CapturedVal::NumText(format_decimal(i128::from(node.lo() as i64), scale))
            }
            NodeKind::Number => {
                let raw = tape.raw_bytes(node).unwrap_or(&[]);
                let txt = std::str::from_utf8(raw)
                    .map_err(|_| String::from("invalid number bytes in tape"))?;
                if (node.flags() & node_flags::HAS_FRAC_OR_EXP) != 0 {
                    CapturedVal::NumText(txt.to_owned())
                } else if let Ok(n) = txt.parse::<i64>() {
                    CapturedVal::Int(n)
                } else if let Ok(u) = txt.parse::<u64>() {
                    CapturedVal::Uint(u)
                } else {
                    CapturedVal::NumText(txt.to_owned())
                }
            }
            NodeKind::String | NodeKind::Text | NodeKind::Attr => {
                let s = decode_tape_str(tape, idx, &mut scratch)
                    .map_err(|()| String::from("invalid UTF-8 string in document tape"))?;
                CapturedVal::Str(s)
            }
            _ => {
                let raw = tape.raw_bytes(node).unwrap_or(&[]);
                CapturedVal::Bytes(raw.to_vec())
            }
        };

        if let Some(parent) = stack.last_mut() {
            match parent {
                BuildFrame::Array { items, .. } => items.push(val),
                BuildFrame::Object {
                    entries,
                    pending_key,
                    ..
                } => {
                    if let Some(k) = pending_key.take() {
                        entries.push((k, val));
                    }
                }
                BuildFrame::Element { .. } => {}
            }
        } else {
            completed = Some(val);
        }
        idx += 1;
    }

    completed.ok_or_else(|| String::from("document tape produced no root value"))
}

/// Determines whether `plan` (together with `dup_override`) enforces a single uniform
/// [`DuplicateMode`] across the root config and every compiled [`StructPlan`].
fn uniform_dup_mode(
    plan: &ModelPlan,
    dup_override: Option<DuplicateMode>,
) -> Option<DuplicateMode> {
    if let Some(mode) = dup_override {
        return Some(mode);
    }
    let root_mode = plan.config.duplicate_keys;
    if plan
        .struct_plans
        .iter()
        .all(|sp| sp.config.duplicate_keys == root_mode)
    {
        Some(root_mode)
    } else {
        None
    }
}

/// Selects the parser-level `ReadOptions::duplicates` mode for `TreeTape`/`CapturedVal` decoding.
///
/// Uniform `Last` (`Some(0)`) and uniform `First` (`Some(1)`) delegate directly to the format
/// parser so YAML `<<` merge keys deduplicate anchor mappings with the matching policy.
/// `Refuse` and mixed nested configs keep `All` (`Some(3)`) so `validators.rs` enforces each
/// struct's policy with structured `SturyValidationError(type="duplicate_key")` and respects
/// `extra="ignore"` on unvisited subtrees.
fn tape_read_options(
    read_opts: &ReadOptions,
    plan: &ModelPlan,
    dup_override: Option<DuplicateMode>,
) -> ReadOptions {
    let mut opts = read_opts.clone();
    opts.duplicates = Some(match uniform_dup_mode(plan, dup_override) {
        Some(DuplicateMode::Last) => 0,
        Some(DuplicateMode::First) => 1,
        Some(DuplicateMode::Refuse) | None => 3,
    });
    opts
}

/// Validates a single document in any tree/config format `fmt` via `with_doc_tape`.
pub fn validate_via_tape(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    src: &[u8],
    fmt: FormatId,
    read_opts: &ReadOptions,
    dup_override: Option<DuplicateMode>,
) -> PyResult<Py<PyAny>> {
    let plan = compiled.get().plan();
    let tape_opts = tape_read_options(read_opts, plan, dup_override);
    let cap: CapturedVal = with_doc_tape(src, fmt, &tape_opts, |tape, _facts| {
        tape_to_captured(tape, 0).map_err(|msg| {
            stury::model::SourceError::new(fmt.name(), stury::model::SourceErrorKind::Corrupt, msg)
        })
    })
    .map_err(|e| stury_err(py, stury::Error::from(e)))?;

    let mut ctx = ValCtx::new(py, compiled, plan);
    ctx.ro_dup_override = dup_override;
    let mut ec = ErrorCollector::new();
    let res = validate_captured(&mut ctx, plan.root, &cap, plan.config.strict, &mut ec)?;
    if !ec.is_empty() {
        return Err(ec.into_py_err(py, &plan.config.name));
    }
    Ok(res.map(Bound::unbind).unwrap_or_else(|| py.None()))
}

/// Validates every element of a top-level JSON array against `compiled`.
pub fn validate_json_array_via_tape(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    src: &[u8],
    read_opts: &ReadOptions,
    dup_override: Option<DuplicateMode>,
) -> PyResult<Vec<Py<PyAny>>> {
    let plan = compiled.get().plan();
    let tape_opts = tape_read_options(read_opts, plan, dup_override);
    let cap: CapturedVal = with_doc_tape(src, FormatId::Json, &tape_opts, |tape, _facts| {
        tape_to_captured(tape, 0).map_err(|msg| {
            stury::model::SourceError::new(
                FormatId::Json.name(),
                stury::model::SourceErrorKind::Corrupt,
                msg,
            )
        })
    })
    .map_err(|e| stury_err(py, stury::Error::from(e)))?;

    let CapturedVal::Array(ref elems) = cap else {
        return Err(SturySyntaxError::new_err("expected top-level JSON array"));
    };
    let mut ctx = ValCtx::new(py, compiled, plan);
    ctx.ro_dup_override = dup_override;
    let mut out = Vec::with_capacity(elems.len());
    for (i, el) in elems.iter().enumerate() {
        if (i & 63) == 0 {
            py.check_signals()?;
        }
        let mut ec = ErrorCollector::new();
        let res = validate_captured(&mut ctx, plan.root, el, plan.config.strict, &mut ec)?;
        if !ec.is_empty() {
            return Err(ec.into_py_err(py, &plan.config.name));
        }
        out.push(res.map(Bound::unbind).unwrap_or_else(|| py.None()));
    }
    Ok(out)
}

/// Streams and validates all documents in a multi-doc format via `for_each_doc_tape`.
pub fn validate_many_via_tape(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    src: &[u8],
    fmt: FormatId,
    read_opts: &ReadOptions,
    dup_override: Option<DuplicateMode>,
) -> PyResult<Vec<Py<PyAny>>> {
    let plan = compiled.get().plan();
    let tape_opts = tape_read_options(read_opts, plan, dup_override);
    let mut captured_docs: Vec<CapturedVal> = Vec::new();
    for_each_doc_tape(src, fmt, &tape_opts, |tape, _facts| {
        let cap = tape_to_captured(tape, 0).map_err(|msg| {
            stury::model::SourceError::new(fmt.name(), stury::model::SourceErrorKind::Corrupt, msg)
        })?;
        captured_docs.push(cap);
        Ok::<(), stury::model::SourceError>(())
    })
    .map_err(|e| stury_err(py, stury::Error::from(e)))?;

    let mut ctx = ValCtx::new(py, compiled, plan);
    ctx.ro_dup_override = dup_override;
    let mut out = Vec::with_capacity(captured_docs.len());
    for (i, cap) in captured_docs.iter().enumerate() {
        if (i & 63) == 0 {
            py.check_signals()?;
        }
        let mut ec = ErrorCollector::new();
        let res = validate_captured(&mut ctx, plan.root, cap, plan.config.strict, &mut ec)?;
        if !ec.is_empty() {
            return Err(ec.into_py_err(py, &plan.config.name));
        }
        out.push(res.map(Bound::unbind).unwrap_or_else(|| py.None()));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::format_timestamp64_key;

    #[test]
    fn timestamp64_nanosecond_key_zero_pads_microseconds() {
        // 1970-01-01T00:00:01.500000123Z -> meta: tz_id=1 (UTC) | (unit=3 << 16)
        let meta = 1u32 | (3u32 << 16);
        assert_eq!(
            format_timestamp64_key(1_500_000_123, meta),
            "1970-01-01T00:00:01.500000123Z"
        );
        // 1970-01-01T00:00:01.000005007Z
        assert_eq!(
            format_timestamp64_key(1_000_005_007, meta),
            "1970-01-01T00:00:01.000005007Z"
        );
        // Exact second + ns -> 000000 padded, trailing zeros trimmed
        assert_eq!(
            format_timestamp64_key(1_000_000_042, meta),
            "1970-01-01T00:00:01.000000042Z"
        );
        assert_eq!(
            format_timestamp64_key(1_500_000_100, meta),
            "1970-01-01T00:00:01.5000001Z"
        );
        assert_eq!(
            format_timestamp64_key(1_000_000_040, meta),
            "1970-01-01T00:00:01.00000004Z"
        );
        // Pre-epoch negative timestamps
        assert_eq!(
            format_timestamp64_key(-1, meta),
            "1969-12-31T23:59:59.999999999Z"
        );
        assert_eq!(
            format_timestamp64_key(-999, meta),
            "1969-12-31T23:59:59.999999001Z"
        );
        assert_eq!(
            format_timestamp64_key(-999_999_999, meta),
            "1969-12-31T23:59:59.000000001Z"
        );
    }
}
