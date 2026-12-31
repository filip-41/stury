//! Post-commit verifier enforcing lossless round-trip, clean idempotence, byte-preserving
//! minimal edits, and exact semantic tape equivalence when `EditOptions::verify` is enabled.

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::{string::String, vec, vec::Vec};
use core::cmp::Ordering;

use crate::model::columnar::hash::{cmp_i64_f64, cmp_u64_f64};
use crate::model::cst::FormatId;
use crate::model::cst::driver::CstEditDriver;
use crate::model::cst::editor::apply_edits;
use crate::model::cst::helpers::{canonical_decimal, next_tape_sibling};
use crate::model::cst::layout::EditError;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::CstTree;
use crate::model::write::{
    format_decimal128, write_f64_json_bytes, write_i64_bytes, write_u64_bytes,
};
use crate::model::{Node, NodeKind as NK, NodeRole as NR, TreeTape};
use crate::ops::edit::{CommitResult, driver_for_format};

fn parse_tree(driver: &dyn CstEditDriver, bytes: Vec<u8>) -> Result<CstTree, EditError> {
    driver
        .parse(SourceBuf::from_utf8(bytes).map_err(|_| EditError::InvalidResult)?)
        .map_err(|_| EditError::InvalidResult)
}

/// Verifies post-commit round-trip, clean idempotence, byte-preserving edits, and exact semantic
/// tape equivalence on `result`.
pub fn verify_commit(
    tree: &CstTree,
    effective_format: FormatId,
    result: &CommitResult,
    cross_spec: bool,
) -> Result<(), EditError> {
    let (src_len, mut prev_end) = (tree.source().len(), 0usize);
    for edit in &result.edits {
        if edit.start > edit.end || edit.end > src_len || edit.start < prev_end {
            return Err(EditError::InvalidResult);
        }
        prev_end = edit.end;
    }
    if apply_edits(tree.source().as_bytes(), &result.edits) != result.bytes {
        return Err(EditError::InvalidResult);
    }

    let eff_driver = driver_for_format(effective_format).map_err(|_| EditError::InvalidResult)?;
    let src_driver = driver_for_format(tree.format()).map_err(|_| EditError::InvalidResult)?;
    eff_driver.validate_bytes(&result.bytes)?;

    let reparsed = parse_tree(eff_driver, result.bytes.clone())?;
    if reparsed.render() != result.bytes
        || !reparsed.is_clean()
        || !reparsed.render_edits().is_empty()
    {
        return Err(EditError::InvalidResult);
    }
    let (reparsed_tape, _, _) = eff_driver
        .project_tape(&reparsed)
        .map_err(|_| EditError::InvalidResult)?;
    let (edited_tape, _, _) = src_driver
        .project_tape(tree)
        .map_err(|_| EditError::InvalidResult)?;
    let is_json = matches!(
        effective_format,
        FormatId::Json | FormatId::Jsonc | FormatId::Json5
    );
    if tapes_semantically_equal_mode(&edited_tape, &reparsed_tape, cross_spec && is_json) {
        return Ok(());
    }
    if !cross_spec {
        return Err(EditError::InvalidResult);
    }
    #[cfg(feature = "fmt-xml")]
    let expected = if tree.format() == FormatId::Xml && is_json {
        crate::formats::xml::cst::xml_tape_to_json_bytes(&edited_tape)
            .map_err(|_| EditError::InvalidResult)?
    } else {
        super::write_tape_to_format(&edited_tape, None, effective_format)
            .map_err(|_| EditError::InvalidResult)?
            .0
    };
    #[cfg(not(feature = "fmt-xml"))]
    let expected = super::write_tape_to_format(&edited_tape, None, effective_format)
        .map_err(|_| EditError::InvalidResult)?
        .0;
    let exp_tree = parse_tree(eff_driver, expected)?;
    let (exp_tape, _, _) = eff_driver
        .project_tape(&exp_tree)
        .map_err(|_| EditError::InvalidResult)?;
    tapes_semantically_equal_mode(&exp_tape, &reparsed_tape, true)
        .then_some(())
        .ok_or(EditError::InvalidResult)
}

enum TapeNum<'a> {
    Float(f64),
    Dec(Cow<'a, [u8]>),
}

fn extract_tape_num<'a>(tape: &'a TreeTape<'_>, n: Node, k: NK) -> Option<TapeNum<'a>> {
    let mut b = Vec::new();
    Some(match k {
        NK::Float => TapeNum::Float(f64::from_bits(n.lo())),
        NK::Number => TapeNum::Dec(Cow::Borrowed(tape.raw_bytes(n)?)),
        NK::Int => {
            write_i64_bytes(n.lo() as i64, &mut b);
            TapeNum::Dec(Cow::Owned(b))
        }
        NK::Uint => {
            write_u64_bytes(n.lo(), &mut b);
            TapeNum::Dec(Cow::Owned(b))
        }
        NK::Decimal64 => {
            let mut s = String::new();
            format_decimal128(
                i128::from(n.lo() as i64),
                ((n.n() >> 8) & 0xFF) as i8,
                &mut s,
            );
            TapeNum::Dec(Cow::Owned(s.into_bytes()))
        }
        _ => return None,
    })
}

fn dec_eq_f64(raw: &[u8], f: f64) -> bool {
    let (Some((neg, digs, exp)), true) = (canonical_decimal(raw), f.is_finite()) else {
        return false;
    };
    if f == 0.0 {
        return digs.is_empty();
    }
    if digs.is_empty() || neg != f.is_sign_negative() {
        return false;
    }
    if exp >= 0
        && (digs.len() as i128).saturating_add(exp) <= 20
        && let Some(acc) = 10u128.checked_pow(exp as u32).and_then(|p| {
            digs.iter()
                .fold(0u128, |a, &d| a * 10 + u128::from(d - b'0'))
                .checked_mul(p)
        })
    {
        let sv = if neg {
            (acc as i128).wrapping_neg()
        } else {
            acc as i128
        };
        if let Ok(i) = i64::try_from(sv) {
            return cmp_i64_f64(i, f) == Some(Ordering::Equal);
        }
        if !neg && let Ok(u) = u64::try_from(acc) {
            return cmp_u64_f64(u, f) == Some(Ordering::Equal);
        }
    }
    if !raw.iter().any(|b| matches!(b, b'.' | b'e' | b'E'))
        || exp > 22
        || core::str::from_utf8(raw)
            .ok()
            .and_then(|s| s.parse::<f64>().ok())
            != Some(f)
    {
        return false;
    }
    let mut fbuf = Vec::with_capacity(32);
    write_f64_json_bytes(f, &mut fbuf);
    canonical_decimal(&fbuf).is_some_and(|cf| cf == (neg, digs, exp))
}

fn tape_numbers_equal(
    a: &TreeTape<'_>,
    na: Node,
    ka: NK,
    b: &TreeTape<'_>,
    nb: Node,
    kb: NK,
) -> bool {
    match (extract_tape_num(a, na, ka), extract_tape_num(b, nb, kb)) {
        (Some(TapeNum::Float(x)), Some(TapeNum::Float(y))) => x == y || (x.is_nan() && y.is_nan()),
        (Some(TapeNum::Dec(ra)), Some(TapeNum::Dec(rb))) => {
            ra == rb
                || matches!((canonical_decimal(&ra), canonical_decimal(&rb)), (Some(x), Some(y)) if x == y)
        }
        (Some(TapeNum::Float(f)), Some(TapeNum::Dec(r)))
        | (Some(TapeNum::Dec(r)), Some(TapeNum::Float(f))) => dec_eq_f64(&r, f),
        _ => false,
    }
}

/// Iteratively compares two projected [`TreeTape`]s for semantic equality.
#[must_use]
pub fn tapes_semantically_equal(a: &TreeTape<'_>, b: &TreeTape<'_>) -> bool {
    tapes_semantically_equal_mode(a, b, false)
}

fn tapes_semantically_equal_mode(
    a: &TreeTape<'_>,
    b: &TreeTape<'_>,
    allow_key_coercion: bool,
) -> bool {
    if a.nodes().is_empty() || b.nodes().is_empty() {
        return a.nodes().is_empty() && b.nodes().is_empty();
    }
    let (mut stack, mut buf_a, mut buf_b) = (vec![(0usize, 0usize)], Vec::new(), Vec::new());
    while let Some((ia, ib)) = stack.pop() {
        let (Some(&na), Some(&nb)) = (a.nodes().get(ia), b.nodes().get(ib)) else {
            return false;
        };
        let (Some(ka), Some(kb)) = (na.kind(), nb.kind()) else {
            return false;
        };
        if na.role() != nb.role() {
            return false;
        }
        match (ka, kb) {
            (NK::Null, NK::Null) | (NK::True, NK::True) | (NK::False, NK::False) => {}
            (NK::String, NK::String) => {
                if !matches!(a.decode_string(na, &mut buf_a), Some(Ok(())))
                    || !matches!(b.decode_string(nb, &mut buf_b), Some(Ok(())))
                    || buf_a != buf_b
                {
                    return false;
                }
            }
            (
                NK::Number | NK::Int | NK::Uint | NK::Float | NK::Decimal64,
                NK::Number | NK::Int | NK::Uint | NK::Float | NK::Decimal64,
            ) => {
                if !tape_numbers_equal(a, na, ka, b, nb, kb) {
                    return false;
                }
            }
            (NK::Date32, NK::Date32) => {
                if na.lo() != nb.lo() {
                    return false;
                }
            }
            (NK::Timestamp64, NK::Timestamp64) => {
                if na.lo() != nb.lo() || na.n() != nb.n() {
                    return false;
                }
            }
            (NK::Bytes, NK::Bytes)
            | (NK::Attr, NK::Attr)
            | (NK::Text, NK::Text)
            | (NK::Comment, NK::Comment)
            | (NK::Pi, NK::Pi)
            | (NK::Doctype, NK::Doctype) => {
                if a.raw_bytes(na)
                    .zip(b.raw_bytes(nb))
                    .is_none_or(|(ra, rb)| ra != rb)
                {
                    return false;
                }
            }
            (NK::Document, NK::Document)
            | (NK::Element, NK::Element)
            | (NK::Array, NK::Array)
            | (NK::Object, NK::Object) => {
                let Some((la, lb)) = a.container_len(ia as u32).zip(b.container_len(ib as u32))
                else {
                    return false;
                };
                if la != lb {
                    return false;
                }
                let (mut ca, mut cb) = if ka == NK::Element {
                    stack.push((ia + 1, ib + 1));
                    (ia + 2, ib + 2)
                } else {
                    (ia + 1, ib + 1)
                };
                for _ in 0..la {
                    let a_key = a.nodes().get(ca).and_then(|n| n.role()) == Some(NR::Key);
                    let b_key = b.nodes().get(cb).and_then(|n| n.role()) == Some(NR::Key);
                    if a_key != b_key {
                        return false;
                    }
                    if a_key {
                        stack.push((ca, cb));
                        (ca, cb) = (next_tape_sibling(a, ca), next_tape_sibling(b, cb));
                    }
                    stack.push((ca, cb));
                    (ca, cb) = (next_tape_sibling(a, ca), next_tape_sibling(b, cb));
                }
            }
            (NK::Number | NK::True | NK::False | NK::Null, NK::String)
                if allow_key_coercion && na.role() == Some(NR::Key) =>
            {
                if !matches!(b.decode_string(nb, &mut buf_b), Some(Ok(()))) {
                    return false;
                }
                let exp: Option<&[u8]> = match ka {
                    NK::Number => a.raw_bytes(na),
                    NK::True => Some(b"true"),
                    NK::False => Some(b"false"),
                    NK::Null => Some(b"null"),
                    _ => None,
                };
                if exp != Some(buf_b.as_slice()) {
                    return false;
                }
            }
            _ => return false,
        }
    }
    true
}
