//! Atomic RFC 6902 / [`DiffOp`] patch application for semantic values
//! and lossless CST [`crate::ops::edit::EditSession`]s (`no_std + alloc`,
//! `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::{string::String, vec, vec::Vec};

use crate::model::cst::SyntaxKind;
use crate::model::cst::driver::{InsertSpec, PatchPlan, PatchReq, PatchStep, Position, patch_caps};
use crate::model::cst::layout::{DelimitedFlow, EditError};
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, NodeId};
use crate::ops::diff::{
    DEFAULT_MAX_DEPTH, DiffOp, DiffValue, PatchError, decode_pointer, encode_pointer,
    from_tape_depth, join_pointer, parse_json_value, parse_rfc6901_index, to_value_spec_depth,
};
use crate::ops::edit::{
    CommitResult, EditOptions, EditSession, EditStep, EditTarget, FormatId, driver_for_format,
};

/// Default cumulative added/copied node budget enforced during patch application.
const DEFAULT_MAX_PATCH_NODES: usize = 262_144;

/// Resource limits controlling RFC 6902 / CST patch application.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PatchOptions {
    /// Maximum cumulative nodes added or copied across a single patch application.
    pub max_nodes: usize,
    /// Maximum resulting container nesting depth.
    pub max_depth: usize,
}

impl Default for PatchOptions {
    #[inline]
    fn default() -> Self {
        Self {
            max_nodes: DEFAULT_MAX_PATCH_NODES,
            max_depth: DEFAULT_MAX_DEPTH,
        }
    }
}

/// Applies `ops` atomically (all-or-nothing) to `base`, returning the patched [`DiffValue`].
pub fn apply_patch_value(base: &DiffValue, ops: &[DiffOp]) -> Result<DiffValue, PatchError> {
    apply_patch_value_with_options(base, ops, &PatchOptions::default())
}

/// Applies `ops` atomically to `base` with explicit [`PatchOptions`] resource bounds.
pub fn apply_patch_value_with_options(
    base: &DiffValue,
    ops: &[DiffOp],
    opts: &PatchOptions,
) -> Result<DiffValue, PatchError> {
    let (mut doc, mut budget) = (base.clone(), opts.max_nodes);
    for op in ops {
        apply_op_value(&mut doc, op, opts, &mut budget)?;
    }
    Ok(doc)
}

/// Applies `ops` atomically to a [`ScalarValue`](crate::model::columnar::ScalarValue).
#[cfg(feature = "__columnar")]
pub fn apply_patch_scalar(
    base: &crate::model::columnar::ScalarValue,
    ops: &[DiffOp],
) -> Result<crate::model::columnar::ScalarValue, PatchError> {
    if ops.is_empty() {
        return Ok(base.clone());
    }
    Ok(apply_patch_value(&DiffValue::from_scalar(base), ops)?.to_scalar())
}

/// Applies `ops` atomically onto a live lossless CST [`EditSession`], rolling back on any error.
pub fn apply_patch_to_session(session: &mut EditSession, ops: &[DiffOp]) -> Result<(), PatchError> {
    apply_patch_to_session_with_options(session, ops, &PatchOptions::default())
}

/// Applies `ops` atomically onto `session` with explicit [`PatchOptions`] resource bounds.
pub fn apply_patch_to_session_with_options(
    session: &mut EditSession,
    ops: &[DiffOp],
    opts: &PatchOptions,
) -> Result<(), PatchError> {
    if ops.is_empty() {
        return Ok(());
    }
    let mut budget = opts.max_nodes;
    let first_mut = ops
        .iter()
        .position(|op| !matches!(op, DiffOp::Test { .. }))
        .unwrap_or(ops.len());
    for op in &ops[..first_mut] {
        apply_op_session(session, op, opts, &mut budget)?;
    }
    let rest = &ops[first_mut..];
    if rest.is_empty() {
        return Ok(());
    }
    let caps = driver_for_format(session.format())?.patch_caps();
    let is_leaf_op = match &rest[0] {
        DiffOp::Add { value, .. } | DiffOp::Replace { value, .. } => value.is_scalar(),
        DiffOp::Remove { .. } => true,
        _ => false,
    };
    if rest.len() == 1
        && is_leaf_op
        && !session.edit_anchors()
        && (caps & patch_caps::MULTI_STEP) == 0
    {
        return apply_op_session(session, &rest[0], opts, &mut budget);
    }
    let snapshot = session.clone();
    for op in rest {
        if let Err(err) = apply_op_session(session, op, opts, &mut budget) {
            *session = snapshot;
            return Err(err);
        }
    }
    Ok(())
}

/// Parses `src` in `format`, applies `ops` losslessly via [`EditSession`], and commits the result.
pub fn apply_patch_cst(
    src: &[u8],
    format: FormatId,
    ops: &[DiffOp],
    opts: EditOptions,
) -> Result<CommitResult, PatchError> {
    let mut session = EditSession::parse_encoded(src, None, format)?;
    #[cfg(feature = "fmt-yaml")]
    if format == FormatId::Yaml
        && crate::formats::yaml::cst::document_nodes(session.tree()).len() > 1
    {
        return apply_patch_yaml_multi_doc(&session, ops, opts);
    }
    session.set_comment_policy(opts.comment_policy);
    session.set_edit_anchors(opts.edit_anchors);
    apply_patch_to_session(&mut session, ops)?;
    Ok(session.commit(opts)?)
}

#[cfg(feature = "fmt-yaml")]
fn render_yaml_doc_value(val: &DiffValue, opts: EditOptions) -> Result<Vec<u8>, PatchError> {
    let spec = to_value_spec_depth(val, 0, DEFAULT_MAX_DEPTH)?;
    let mut s = EditSession::parse_encoded(b"null\n", None, FormatId::Yaml)?;
    s.set(EditTarget::Path(&[]), spec)?;
    Ok(s.commit(opts)?.bytes)
}

#[cfg(feature = "fmt-yaml")]
fn apply_patch_yaml_multi_doc(
    initial: &EditSession,
    ops: &[DiffOp],
    opts: EditOptions,
) -> Result<CommitResult, PatchError> {
    use crate::formats::yaml::cst::{join_document_slices_encoded, split_document_slices};

    let encoding = initial.tree().source().encoding();
    let (mut slices, trailing) = split_document_slices(initial.tree());
    let mut dropped = crate::model::facts::FactMask::NONE;
    let mut unshared = Vec::new();
    let popts = PatchOptions::default();

    let encode_segs = |segs: &[String]| -> String {
        let refs: Vec<&str> = segs.iter().map(String::as_str).collect();
        encode_pointer(&refs)
    };
    let split_doc_ptr = |ptr: &str| -> Result<(Option<usize>, bool, String), PatchError> {
        let segs = decode_pointer(ptr)?;
        let Some(first) = segs.first() else {
            return Ok((None, false, String::new()));
        };
        if first == "-" {
            return Ok((None, true, encode_segs(&segs[1..])));
        }
        let idx = parse_rfc6901_index(first).ok_or_else(|| PatchError::InvalidTarget {
            path: ptr.into(),
            reason: "multi-document YAML patch paths must start with a document index (e.g. /0/..., /1/..., or /-)",
        })?;
        Ok((Some(idx), false, encode_segs(&segs[1..])))
    };

    let project_doc = |slice: &[u8]| -> Result<DiffValue, PatchError> {
        let s = EditSession::parse_encoded(slice, None, FormatId::Yaml)?;
        let (tape, _, _) = s.project_tape()?;
        from_tape_depth(&tape, 0, 0, popts.max_depth).map_err(|()| PatchError::DepthExceeded)
    };

    let apply_sub_op = |slice: &mut Vec<u8>,
                        sub_op: DiffOp,
                        dropped: &mut crate::model::facts::FactMask,
                        unshared: &mut Vec<crate::ops::edit::UnshareEvent>|
     -> Result<(), PatchError> {
        let mut s = EditSession::parse_encoded(slice, None, FormatId::Yaml)?;
        s.set_comment_policy(opts.comment_policy);
        s.set_edit_anchors(opts.edit_anchors);
        apply_patch_to_session_with_options(&mut s, &[sub_op], &popts)?;
        let c = s.commit(opts)?;
        *slice = c.bytes;
        *dropped |= c.dropped;
        unshared.extend(c.unshared);
        Ok(())
    };

    for op in ops {
        match op {
            DiffOp::Add { path, value } => {
                let (idx_opt, is_dash, rest) = split_doc_ptr(path)?;
                if rest.is_empty() {
                    let rendered = render_yaml_doc_value(value, opts)?;
                    if is_dash {
                        slices.push(rendered);
                    } else if let Some(idx) = idx_opt {
                        if idx > slices.len() {
                            return Err(PatchError::IndexOutOfBounds {
                                path: path.clone(),
                            });
                        }
                        slices.insert(idx, rendered);
                    } else {
                        return Err(PatchError::InvalidTarget {
                            path: path.clone(),
                            reason: "cannot replace entire multi-document YAML stream via empty pointer",
                        });
                    }
                } else {
                    let idx = idx_opt.ok_or_else(|| not_found(path))?;
                    let slice = slices.get_mut(idx).ok_or_else(|| not_found(path))?;
                    apply_sub_op(
                        slice,
                        DiffOp::Add {
                            path: rest,
                            value: value.clone(),
                        },
                        &mut dropped,
                        &mut unshared,
                    )?;
                }
            }
            DiffOp::Remove { path } => {
                let (idx_opt, _, rest) = split_doc_ptr(path)?;
                let idx = idx_opt.ok_or_else(|| not_found(path))?;
                if idx >= slices.len() {
                    return Err(not_found(path));
                }
                if rest.is_empty() {
                    slices.remove(idx);
                } else {
                    apply_sub_op(
                        &mut slices[idx],
                        DiffOp::Remove { path: rest },
                        &mut dropped,
                        &mut unshared,
                    )?;
                }
            }
            DiffOp::Replace {
                path,
                value,
                old_value,
            } => {
                let (idx_opt, _, rest) = split_doc_ptr(path)?;
                let idx = idx_opt.ok_or_else(|| not_found(path))?;
                if idx >= slices.len() {
                    return Err(not_found(path));
                }
                if rest.is_empty() {
                    slices[idx] = render_yaml_doc_value(value, opts)?;
                } else {
                    apply_sub_op(
                        &mut slices[idx],
                        DiffOp::Replace {
                            path: rest,
                            value: value.clone(),
                            old_value: old_value.clone(),
                        },
                        &mut dropped,
                        &mut unshared,
                    )?;
                }
            }
            DiffOp::Test { path, value } => {
                let (idx_opt, _, rest) = split_doc_ptr(path)?;
                let idx = idx_opt.ok_or_else(|| not_found(path))?;
                let slice = slices.get(idx).ok_or_else(|| not_found(path))?;
                if rest.is_empty() {
                    let cur = project_doc(slice)?;
                    if !cur.semantically_eq(value) {
                        return Err(PatchError::TestFailed { path: path.clone() });
                    }
                } else {
                    let mut s = EditSession::parse_encoded(slice, None, FormatId::Yaml)?;
                    apply_patch_to_session_with_options(
                        &mut s,
                        &[DiffOp::Test {
                            path: rest,
                            value: value.clone(),
                        }],
                        &popts,
                    )?;
                }
            }
            DiffOp::Copy { from, path } | DiffOp::Move { from, path } => {
                if matches!(op, DiffOp::Move { .. })
                    && path.starts_with(from.as_str())
                    && path.as_bytes().get(from.len()) == Some(&b'/')
                {
                    return Err(PatchError::InvalidTarget {
                        path: path.clone(),
                        reason: "cannot move a value into a proper child of itself",
                    });
                }
                let (f_idx_opt, _, f_rest) = split_doc_ptr(from)?;
                let f_idx = f_idx_opt.ok_or_else(|| not_found(from))?;
                let f_slice = slices.get(f_idx).ok_or_else(|| not_found(from))?;
                let val = {
                    let doc_val = project_doc(f_slice)?;
                    if f_rest.is_empty() {
                        doc_val
                    } else {
                        let f_segs = decode_pointer(&f_rest)?;
                        let mut cur = &doc_val;
                        for seg in &f_segs {
                            cur = match cur {
                                DiffValue::Object(es) => es
                                    .iter()
                                    .rev()
                                    .find(|(k, _)| k == seg)
                                    .map(|(_, v)| v)
                                    .ok_or_else(|| not_found(from))?,
                                DiffValue::Array(items) => {
                                    let i = parse_rfc6901_index(seg)
                                        .ok_or_else(|| not_found(from))?;
                                    items.get(i).ok_or_else(|| not_found(from))?
                                }
                                _ => return Err(not_found(from)),
                            };
                        }
                        cur.clone()
                    }
                };
                if matches!(op, DiffOp::Move { .. }) {
                    if f_rest.is_empty() {
                        slices.remove(f_idx);
                    } else {
                        apply_sub_op(
                            &mut slices[f_idx],
                            DiffOp::Remove { path: f_rest },
                            &mut dropped,
                            &mut unshared,
                        )?;
                    }
                }
                let (t_idx_opt, is_dash, t_rest) = split_doc_ptr(path)?;
                if t_rest.is_empty() {
                    let rendered = render_yaml_doc_value(&val, opts)?;
                    if is_dash {
                        slices.push(rendered);
                    } else if let Some(idx) = t_idx_opt {
                        if idx > slices.len() {
                            return Err(PatchError::IndexOutOfBounds {
                                path: path.clone(),
                            });
                        }
                        slices.insert(idx, rendered);
                    } else {
                        return Err(not_found(path));
                    }
                } else {
                    let idx = t_idx_opt.ok_or_else(|| not_found(path))?;
                    let slice = slices.get_mut(idx).ok_or_else(|| not_found(path))?;
                    apply_sub_op(
                        slice,
                        DiffOp::Add {
                            path: t_rest,
                            value: val,
                        },
                        &mut dropped,
                        &mut unshared,
                    )?;
                }
            }
        }
    }

    Ok(CommitResult {
        bytes: join_document_slices_encoded(&slices, &trailing, encoding),
        edits: Vec::new(),
        dropped,
        unshared,
        encoding,
    })
}

#[inline]
fn not_found(path: &str) -> PatchError {
    PatchError::NotFound { path: path.into() }
}
#[inline]
fn oob(path: &str) -> PatchError {
    PatchError::IndexOutOfBounds { path: path.into() }
}
#[inline]
fn invalid_target(path: &str, reason: &'static str) -> PatchError {
    PatchError::InvalidTarget {
        path: path.into(),
        reason,
    }
}
#[inline]
fn parse_arr_idx(seg: &str, path: &str) -> Result<usize, PatchError> {
    parse_rfc6901_index(seg).ok_or_else(|| oob(path))
}
#[inline]
fn parse_insert_idx(seg: &str, len: usize, path: &str) -> Result<usize, PatchError> {
    let idx = if seg == "-" {
        len
    } else {
        parse_arr_idx(seg, path)?
    };
    (idx <= len).then_some(idx).ok_or_else(|| oob(path))
}
#[inline]
fn node_target(nid: NodeId) -> Result<EditTarget<'static>, PatchError> {
    Ok(EditTarget::Node(
        ChildId::node(nid).map_err(EditError::Limit)?,
    ))
}

fn charge_subtree(
    val: &DiffValue,
    base_depth: usize,
    max_depth: usize,
    budget: &mut usize,
) -> Result<(), PatchError> {
    let mut stack = vec![(val, base_depth)];
    while let Some((cur, depth)) = stack.pop() {
        if depth > max_depth {
            return Err(PatchError::DepthExceeded);
        }
        *budget = budget.checked_sub(1).ok_or(PatchError::BudgetExceeded)?;
        match cur {
            DiffValue::Array(xs) => stack.extend(xs.iter().map(|it| (it, depth + 1))),
            DiffValue::Object(es) => stack.extend(es.iter().map(|(_, v)| (v, depth + 1))),
            _ => {}
        }
    }
    Ok(())
}

fn check_move_target(from: &[String], to: &[String], path: &str) -> Result<(), PatchError> {
    if to.len() > from.len() && to.starts_with(from) {
        return Err(invalid_target(
            path,
            "cannot move a value into its own descendant",
        ));
    }
    Ok(())
}

fn decode_and_charge(
    path: &str,
    value: &DiffValue,
    opts: &PatchOptions,
    budget: &mut usize,
) -> Result<Vec<String>, PatchError> {
    let segs = decode_pointer(path)?;
    charge_subtree(value, segs.len(), opts.max_depth, budget)?;
    Ok(segs)
}

// Semantic DiffValue RFC 6902 application

fn apply_op_value(
    doc: &mut DiffValue,
    op: &DiffOp,
    opts: &PatchOptions,
    budget: &mut usize,
) -> Result<(), PatchError> {
    match op {
        DiffOp::Add { path, value } | DiffOp::Replace { path, value, .. } => {
            let segs = decode_and_charge(path, value, opts, budget)?;
            mutate_value(
                doc,
                &segs,
                path,
                Some((value.clone(), matches!(op, DiffOp::Replace { .. }))),
            )?;
            Ok(())
        }
        DiffOp::Remove { path } => {
            mutate_value(doc, &decode_pointer(path)?, path, None).map(|_| ())
        }
        DiffOp::Move { from, path } => {
            let (from_segs, to_segs) = (decode_pointer(from)?, decode_pointer(path)?);
            check_move_target(&from_segs, &to_segs, path)?;
            if from_segs == to_segs {
                return doc.get_path(&from_segs, from).map(|_| ());
            }
            let moved = mutate_value(doc, &from_segs, from, None)?;
            charge_subtree(&moved, to_segs.len(), opts.max_depth, &mut { usize::MAX })?;
            mutate_value(doc, &to_segs, path, Some((moved, false))).map(|_| ())
        }
        DiffOp::Copy { from, path } => {
            let (from_segs, to_segs) = (decode_pointer(from)?, decode_pointer(path)?);
            let src = doc.get_path(&from_segs, from)?;
            charge_subtree(src, to_segs.len(), opts.max_depth, budget)?;
            let cloned = src.clone();
            mutate_value(doc, &to_segs, path, Some((cloned, false))).map(|_| ())
        }
        DiffOp::Test { path, value } => doc
            .get_path(&decode_pointer(path)?, path)?
            .semantically_eq(value)
            .then_some(())
            .ok_or_else(|| PatchError::TestFailed { path: path.clone() }),
    }
}

fn mutate_value(
    doc: &mut DiffValue,
    segs: &[String],
    full_path: &str,
    op: Option<(DiffValue, bool)>,
) -> Result<DiffValue, PatchError> {
    let Some((last, parent_segs)) = segs.split_last() else {
        return match op {
            Some((v, _)) => {
                *doc = v;
                Ok(DiffValue::Null)
            }
            None => Err(invalid_target(full_path, "cannot remove document root")),
        };
    };
    let mut parent = doc;
    for seg in parent_segs {
        parent = match parent {
            DiffValue::Object(es) => es
                .iter_mut()
                .rev()
                .find(|(k, _)| k == seg)
                .map(|(_, v)| v)
                .ok_or_else(|| not_found(full_path))?,
            DiffValue::Array(xs) => xs
                .get_mut(parse_arr_idx(seg, full_path)?)
                .ok_or_else(|| oob(full_path))?,
            _ => return Err(not_found(full_path)),
        };
    }
    match (parent, op) {
        (DiffValue::Object(es), op) => match (es.iter().rposition(|(k, _)| k == last), op) {
            (Some(pos), Some((v, _))) => {
                es[pos].1 = v;
                let mut i = 0;
                es.retain(|(k, _)| {
                    i += 1;
                    i - 1 == pos || k != last
                });
                Ok(DiffValue::Null)
            }
            (None, Some((v, false))) => {
                es.push((last.clone(), v));
                Ok(DiffValue::Null)
            }
            (Some(pos), None) => {
                let removed = es.remove(pos).1;
                es.retain(|(k, _)| k != last);
                Ok(removed)
            }
            _ => Err(not_found(full_path)),
        },
        (DiffValue::Array(xs), Some((v, false))) => {
            let idx = parse_insert_idx(last, xs.len(), full_path)?;
            xs.insert(idx, v);
            Ok(DiffValue::Null)
        }
        (DiffValue::Array(xs), Some((v, true))) => {
            *xs.get_mut(parse_arr_idx(last, full_path)?)
                .ok_or_else(|| oob(full_path))? = v;
            Ok(DiffValue::Null)
        }
        (DiffValue::Array(xs), None) => {
            let idx = parse_arr_idx(last, full_path)?;
            (idx < xs.len())
                .then(|| xs.remove(idx))
                .ok_or_else(|| oob(full_path))
        }
        (_, Some((_, false))) => Err(invalid_target(
            full_path,
            "parent is not an object or array",
        )),
        _ => Err(not_found(full_path)),
    }
}

// Format-neutral lossless CST EditSession lowering (O(D) path resolution & local subtree decode)

fn resolve_node(
    session: &mut EditSession,
    steps: &[EditStep<'_>],
    full_path: &str,
    mutating: bool,
) -> Result<NodeId, PatchError> {
    let res = if mutating {
        session.resolve_for_edit(EditTarget::Path(steps))
    } else {
        session.resolve(EditTarget::Path(steps))
    };
    res.map_err(|e| match e {
        EditError::NotFound => not_found(full_path),
        other => PatchError::CstEdit(other),
    })?
    .as_node()
    .ok_or_else(|| invalid_target(full_path, "resolved CST target is not a branch node"))
}

pub(crate) fn resolve_cst_steps<'a>(
    session: &mut EditSession,
    segs: &'a [String],
    full_path: &str,
) -> Result<(Vec<EditStep<'a>>, NodeId), PatchError> {
    resolve_cst_steps_mode(session, segs, full_path, false)
}

fn resolve_cst_steps_mut<'a>(
    session: &mut EditSession,
    segs: &'a [String],
    full_path: &str,
) -> Result<(Vec<EditStep<'a>>, NodeId), PatchError> {
    resolve_cst_steps_mode(session, segs, full_path, true)
}

fn resolve_cst_steps_mode<'a>(
    session: &mut EditSession,
    segs: &'a [String],
    full_path: &str,
    mutating: bool,
) -> Result<(Vec<EditStep<'a>>, NodeId), PatchError> {
    let driver = driver_for_format(session.format())?;
    let special = (driver.patch_caps() & patch_caps::SPECIAL_SEG) != 0;
    let is_ambig =
        |s: &str| parse_rfc6901_index(s).is_some() || s == "-" || (special && s.starts_with('@'));
    if !segs.iter().any(|s| is_ambig(s)) {
        let steps: Vec<_> = segs.iter().map(|s| EditStep::Key(s.as_str())).collect();
        let nid = resolve_node(session, &steps, full_path, mutating)?;
        return Ok((steps, nid));
    }
    let (mut steps, mut cur_nid) = (
        Vec::with_capacity(segs.len()),
        Some(resolve_node(session, &[], full_path, mutating)?),
    );
    for seg in segs {
        if !is_ambig(seg) {
            steps.push(EditStep::Key(seg.as_str()));
            cur_nid = None;
            continue;
        }
        let nid = cur_nid.map_or_else(|| resolve_node(session, &steps, full_path, mutating), Ok)?;
        if driver.is_array_container(session.tree(), nid, steps.last().copied(), None) {
            let idx = parse_arr_idx(seg, full_path)?;
            steps.push(EditStep::Index(idx));
            let t = session.tree();
            let fast = matches!(
                t.kind_of(nid),
                Some(SyntaxKind::ARRAY | SyntaxKind::SEQUENCE)
            )
            .then(|| {
                DelimitedFlow::nth_item_index(t, nid, idx)
                    .and_then(|ci| t.child_node(nid, ci))
                    .and_then(|it| t.children_of(it).iter().find_map(|c| c.as_node()))
                    .filter(|&v| t.kind_of(v) != Some(SyntaxKind::YAML_ALIAS))
            })
            .flatten();
            cur_nid = Some(match fast {
                Some(v) => v,
                None => {
                    resolve_node(session, &steps, full_path, mutating).map_err(|e| match e {
                        PatchError::NotFound { .. } => oob(full_path),
                        other => other,
                    })?
                }
            });
            continue;
        }
        match driver.patch_step_override(session.tree(), nid, seg.as_str()) {
            Some(PatchStep::Exact(st)) => steps.push(st),
            Some(PatchStep::IndexOrKey(idx)) => {
                steps.push(EditStep::Index(idx));
                let probe = if mutating {
                    session.resolve_for_edit(EditTarget::Path(&steps))
                } else {
                    session.resolve(EditTarget::Path(&steps))
                };
                if probe.is_err() {
                    *steps.last_mut().unwrap() = EditStep::Key(seg.as_str());
                }
            }
            None => steps.push(EditStep::Key(seg.as_str())),
        }
        cur_nid = Some(resolve_node(session, &steps, full_path, mutating)?);
    }
    let final_nid =
        cur_nid.map_or_else(|| resolve_node(session, &steps, full_path, mutating), Ok)?;
    Ok((steps, final_nid))
}

fn read_session_value_at(
    session: &mut EditSession,
    segs: &[String],
    full_path: &str,
    max_depth: usize,
) -> Result<DiffValue, PatchError> {
    if segs.len() > max_depth {
        return Err(PatchError::DepthExceeded);
    }
    let driver = driver_for_format(session.format())?;
    if !segs.is_empty() && !segs.iter().any(|s| driver.is_virtual_leaf_seg(s)) {
        match resolve_cst_steps(session, segs, full_path) {
            Ok((steps, nid)) => {
                if session.format() == FormatId::Json
                    && session.tree().kind_of(nid) == Some(SyntaxKind::SCALAR)
                    && let Some(tid) = session.tree().first_token(nid)
                    && let Ok(val) = parse_json_value(session.tree().token_bytes(tid))
                {
                    return Ok(val);
                }
                if let Some((buf, unwrap_single)) =
                    driver.extract_subtree_doc(session.tree(), nid, steps.last().copied())
                    && let Ok(sb) = SourceBuf::from_utf8(buf)
                    && let Ok(sub_tree) = driver.parse(sb)
                    && let Ok((sub_tape, _, _)) = driver.project_tape(&sub_tree)
                    && !sub_tape.nodes().is_empty()
                {
                    let base_d = segs.len() - usize::from(unwrap_single);
                    let mut val = from_tape_depth(&sub_tape, 0, base_d, max_depth)
                        .map_err(|()| PatchError::DepthExceeded)?;
                    if !unwrap_single {
                        return Ok(val);
                    }
                    if let DiffValue::Object(ref mut es) = val
                        && es.len() == 1
                    {
                        return Ok(es.pop().unwrap().1);
                    }
                }
            }
            Err(err) if (driver.patch_caps() & patch_caps::MERGE_GUARDS) == 0 => return Err(err),
            Err(_) => {}
        }
    }
    let (tape, _, _) = session.project_tape()?;
    if tape.nodes().is_empty() {
        return Err(not_found(full_path));
    }
    from_tape_depth(&tape, 0, 0, max_depth)
        .map_err(|()| PatchError::DepthExceeded)?
        .get_path(segs, full_path)
        .cloned()
}

fn delete_nodes_rev(session: &mut EditSession, nodes: &[NodeId]) -> Result<(), PatchError> {
    for &nid in nodes.iter().rev() {
        session.delete(node_target(nid)?)?;
    }
    Ok(())
}

fn delete_extra_siblings(
    session: &mut EditSession,
    target_nid: NodeId,
    last: Option<EditStep<'_>>,
) -> Result<(), PatchError> {
    if let PatchPlan::DeleteNodes { nodes, .. } = driver_for_format(session.format())?.plan_patch(
        session.tree(),
        target_nid,
        PatchReq::Remove { last },
    )? {
        delete_nodes_rev(session, &nodes)?;
    }
    Ok(())
}

fn try_plan_leaf(
    session: &mut EditSession,
    segs: &[String],
    full_path: &str,
    op_val: Option<(&DiffValue, bool)>,
    max_depth: usize,
) -> Result<bool, PatchError> {
    let driver = driver_for_format(session.format())?;
    let Some((last, parent_segs)) = ((driver.patch_caps() & patch_caps::SPECIAL_SEG) != 0)
        .then(|| segs.split_last())
        .flatten()
        .filter(|(l, _)| l.starts_with('@') || driver.is_virtual_leaf_seg(l))
    else {
        return Ok(false);
    };
    let (parent_steps, parent_nid) = resolve_cst_steps_mut(session, parent_segs, full_path)?;
    let spec = op_val
        .map(|(v, _)| to_value_spec_depth(v, 0, max_depth.saturating_add(1)))
        .transpose()?;
    let value = spec.as_ref().zip(op_val).map(|(s, (_, m))| (s, m));
    let map_nf = |e| match e {
        EditError::NotFound => not_found(full_path),
        EditError::InvalidTarget => invalid_target(full_path, "parent is not an object or array"),
        other => PatchError::CstEdit(other),
    };
    let plan = driver
        .plan_patch(
            session.tree(),
            parent_nid,
            PatchReq::Leaf { seg: last, value },
        )
        .map_err(map_nf)?;
    match plan {
        PatchPlan::SetFact(f) => session.set_fact(EditTarget::Path(&parent_steps), f)?,
        PatchPlan::DeleteFact(s) => session
            .delete_fact(EditTarget::Path(&parent_steps), s)
            .map_err(map_nf)?,
        PatchPlan::ReplaceRaw { raw, .. } => {
            session.replace_raw(EditTarget::Path(&parent_steps), &raw)?;
        }
        _ => return Ok(false),
    }
    Ok(true)
}

enum SessionTask {
    Add {
        segs: Vec<String>,
        path: String,
        value: DiffValue,
    },
    Replace {
        segs: Vec<String>,
        path: String,
        value: DiffValue,
        check_leaf: bool,
    },
}

fn drain_session_tasks(
    session: &mut EditSession,
    initial: SessionTask,
    opts: &PatchOptions,
) -> Result<(), PatchError> {
    let mut stack = vec![initial];
    while let Some(task) = stack.pop() {
        match task {
            SessionTask::Add { segs, path, value } => {
                if let Some(next) = add_to_session(session, &segs, &path, &value, opts)? {
                    stack.push(next);
                }
            }
            SessionTask::Replace {
                segs,
                path,
                value,
                check_leaf,
            } => {
                if check_leaf
                    && try_plan_leaf(session, &segs, &path, Some((&value, true)), opts.max_depth)?
                {
                    continue;
                }
                let (steps, nid) = resolve_cst_steps_mut(session, &segs, &path)?;
                replace_target(session, &segs, &steps, nid, &path, &value, opts, &mut stack)?;
            }
        }
    }
    Ok(())
}

fn apply_op_session(
    session: &mut EditSession,
    op: &DiffOp,
    opts: &PatchOptions,
    budget: &mut usize,
) -> Result<(), PatchError> {
    match op {
        DiffOp::Add { path, value } => {
            let segs = decode_and_charge(path, value, opts, budget)?;
            drain_session_tasks(
                session,
                SessionTask::Add {
                    segs,
                    path: path.clone(),
                    value: value.clone(),
                },
                opts,
            )
        }
        DiffOp::Remove { path } => {
            remove_from_session(session, &decode_pointer(path)?, path, opts.max_depth)
        }
        DiffOp::Replace { path, value, .. } => {
            let segs = decode_and_charge(path, value, opts, budget)?;
            drain_session_tasks(
                session,
                SessionTask::Replace {
                    segs,
                    path: path.clone(),
                    value: value.clone(),
                    check_leaf: true,
                },
                opts,
            )
        }
        DiffOp::Move { from, path } => move_in_session(session, from, path, opts),
        DiffOp::Copy { from, path } => {
            let (from_segs, to_segs) = (decode_pointer(from)?, decode_pointer(path)?);
            let val = read_session_value_at(session, &from_segs, from, opts.max_depth)?;
            charge_subtree(&val, to_segs.len(), opts.max_depth, budget)?;
            drain_session_tasks(
                session,
                SessionTask::Add {
                    segs: to_segs,
                    path: path.clone(),
                    value: val,
                },
                opts,
            )
        }
        DiffOp::Test { path, value } => {
            read_session_value_at(session, &decode_pointer(path)?, path, opts.max_depth)?
                .semantically_eq(value)
                .then_some(())
                .ok_or_else(|| PatchError::TestFailed { path: path.clone() })
        }
    }
}

/// Reconciles entries of a mapping section in place.
///
/// Precondition: currently reached only via TOML `PatchPlan::ReconcileObject` and
/// `PatchPlan::ReconcileAot`, where duplicate keys within a table are forbidden by the TOML spec.
/// `seen_old`/`seen_new` guard defensively against duplicate entries if a future caller allows them.
fn reconcile_object_entries(
    session: &mut EditSession,
    base_segs: &[String],
    base_path: &str,
    old_entries: &[(String, DiffValue)],
    new_entries: &[(String, DiffValue)],
    max_depth: usize,
    stack: &mut Vec<SessionTask>,
) -> Result<(), PatchError> {
    use alloc::collections::{BTreeMap, BTreeSet};
    let old_map: BTreeMap<&str, &DiffValue> =
        old_entries.iter().map(|(k, v)| (k.as_str(), v)).collect();
    let new_keys: BTreeSet<&str> = new_entries.iter().map(|(k, _)| k.as_str()).collect();
    let mut segs = base_segs.to_vec();
    let mut seen_old = BTreeSet::new();
    for (k, _) in old_entries {
        if seen_old.insert(k.as_str()) && !new_keys.contains(k.as_str()) {
            segs.push(k.clone());
            remove_from_session(session, &segs, &join_pointer(base_path, k), max_depth)?;
            segs.pop();
        }
    }
    let mut seen_new = BTreeSet::new();
    // Push in reverse so LIFO pops from `stack` apply `new_entries` in forward order.
    for (k, new_v) in new_entries.iter().rev() {
        if !seen_new.insert(k.as_str()) {
            continue;
        }
        let child_path = join_pointer(base_path, k);
        if let Some(&old_v) = old_map.get(k.as_str()) {
            if !old_v.semantically_eq(new_v) {
                segs.push(k.clone());
                stack.push(SessionTask::Replace {
                    segs: segs.clone(),
                    path: child_path,
                    value: new_v.clone(),
                    check_leaf: true,
                });
                segs.pop();
            }
        } else {
            segs.push(k.clone());
            stack.push(SessionTask::Add {
                segs: segs.clone(),
                path: child_path,
                value: new_v.clone(),
            });
            segs.pop();
        }
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn replace_target(
    session: &mut EditSession,
    segs: &[String],
    steps: &[EditStep<'_>],
    target_nid: NodeId,
    full_path: &str,
    value: &DiffValue,
    opts: &PatchOptions,
    stack: &mut Vec<SessionTask>,
) -> Result<(), PatchError> {
    let driver = driver_for_format(session.format())?;
    let (spec, last) = (
        to_value_spec_depth(value, 0, opts.max_depth.saturating_add(1))?,
        steps.last().copied(),
    );
    match driver.plan_patch(
        session.tree(),
        target_nid,
        PatchReq::Replace { last, value: &spec },
    )? {
        PatchPlan::ReconcileAot { nodes } => {
            let old_val = read_session_value_at(session, segs, full_path, opts.max_depth)?;
            if let (DiffValue::Array(old_items), DiffValue::Array(new_items)) = (&old_val, value)
                && !new_items.is_empty()
                && new_items.len() <= old_items.len()
                && nodes.len() == old_items.len()
                && old_items[..new_items.len()]
                    .iter()
                    .chain(new_items)
                    .all(|v| matches!(v, DiffValue::Object(_)))
            {
                delete_nodes_rev(session, &nodes[new_items.len()..])?;
                let mut item_segs = segs.to_vec();
                for (i, (old_it, new_it)) in old_items.iter().zip(new_items).enumerate().rev() {
                    let (DiffValue::Object(old_es), DiffValue::Object(new_es)) = (old_it, new_it)
                    else {
                        unreachable!()
                    };
                    let idx_str = alloc::format!("{i}");
                    item_segs.push(idx_str.clone());
                    reconcile_object_entries(
                        session,
                        &item_segs,
                        &join_pointer(full_path, &idx_str),
                        old_es,
                        new_es,
                        opts.max_depth,
                        stack,
                    )?;
                    item_segs.pop();
                }
                return Ok(());
            }
            delete_nodes_rev(session, &nodes)?;
            stack.push(SessionTask::Add {
                segs: segs.to_vec(),
                path: String::from(full_path),
                value: value.clone(),
            });
            return Ok(());
        }
        PatchPlan::ReconcileObject => {
            if let DiffValue::Object(new_es) = value
                && let DiffValue::Object(ref old_es) =
                    read_session_value_at(session, segs, full_path, opts.max_depth)?
            {
                return reconcile_object_entries(
                    session,
                    segs,
                    full_path,
                    old_es,
                    new_es,
                    opts.max_depth,
                    stack,
                );
            }
        }
        PatchPlan::DeleteNodes { nodes, then_add } => {
            delete_nodes_rev(session, &nodes)?;
            if then_add {
                stack.push(SessionTask::Add {
                    segs: segs.to_vec(),
                    path: String::from(full_path),
                    value: value.clone(),
                });
                return Ok(());
            }
        }
        PatchPlan::ReplaceRaw { target, raw } => {
            if !matches!(value, DiffValue::Array(_)) {
                delete_extra_siblings(session, target_nid, last)?;
            }
            return session
                .replace_raw(node_target(target)?, &raw)
                .map_err(Into::into);
        }
        _ => {}
    }
    if !matches!(value, DiffValue::Array(_)) {
        delete_extra_siblings(session, target_nid, last)?;
    }
    session.set(EditTarget::Path(steps), spec)?;
    Ok(())
}

fn add_to_session(
    session: &mut EditSession,
    segs: &[String],
    full_path: &str,
    value: &DiffValue,
    opts: &PatchOptions,
) -> Result<Option<SessionTask>, PatchError> {
    if try_plan_leaf(
        session,
        segs,
        full_path,
        Some((value, false)),
        opts.max_depth,
    )? {
        return Ok(None);
    }
    let max_d = opts.max_depth.saturating_add(1);
    let Some((last, parent_segs)) = segs.split_last() else {
        return session
            .set(EditTarget::Path(&[]), to_value_spec_depth(value, 0, max_d)?)
            .map(|()| None)
            .map_err(Into::into);
    };
    let (parent_steps, parent_nid) = resolve_cst_steps_mut(session, parent_segs, full_path)?;
    let driver = driver_for_format(session.format())?;
    let (spec, p_last) = (
        to_value_spec_depth(value, 0, max_d)?,
        parent_steps.last().copied(),
    );
    if let PatchPlan::ReconcileAot { nodes } =
        driver.plan_patch(session.tree(), parent_nid, PatchReq::Add { last: p_last })?
    {
        let mut old_val = read_session_value_at(session, parent_segs, full_path, opts.max_depth)?;
        let DiffValue::Array(items) = &mut old_val else {
            return Err(invalid_target(full_path, "parent CST node is not an array"));
        };
        let idx = parse_insert_idx(last, items.len(), full_path)?;
        items.insert(idx, value.clone());
        let new_arr = DiffValue::Array(core::mem::take(items));
        delete_nodes_rev(session, &nodes)?;
        return Ok(Some(SessionTask::Add {
            segs: parent_segs.to_vec(),
            path: String::from(full_path),
            value: new_arr,
        }));
    }
    if driver.is_array_container(session.tree(), parent_nid, p_last, Some(last)) {
        let pos = if last == "-" {
            Position::Last
        } else {
            Position::At(parse_arr_idx(last, full_path)?)
        };
        session
            .insert(EditTarget::Path(&parent_steps), pos, InsertSpec::Item(spec))
            .map_err(|e| match e {
                EditError::NotFound => oob(full_path),
                other => PatchError::CstEdit(other),
            })?;
        return Ok(None);
    }
    if !driver.is_mutable_map_container(session.tree(), parent_nid) {
        return Err(invalid_target(
            full_path,
            "parent CST node is not a mutable container",
        ));
    }
    let mut full = parent_steps.clone();
    full.push(EditStep::Key(last.as_str()));
    match session.resolve_for_edit(EditTarget::Path(&full)) {
        Ok(existing) => {
            if existing.as_node().is_some() {
                return Ok(Some(SessionTask::Replace {
                    segs: segs.to_vec(),
                    path: String::from(full_path),
                    value: value.clone(),
                    check_leaf: false,
                }));
            }
        }
        Err(EditError::NotFound) => {}
        Err(other) => return Err(PatchError::CstEdit(other)),
    }
    session.insert(
        EditTarget::Path(&parent_steps),
        Position::Last,
        InsertSpec::Member {
            key: last.clone(),
            value: spec,
        },
    )?;
    Ok(None)
}

fn remove_from_session(
    session: &mut EditSession,
    segs: &[String],
    full_path: &str,
    max_depth: usize,
) -> Result<(), PatchError> {
    if segs.is_empty() {
        return Err(invalid_target(full_path, "cannot remove document root"));
    }
    if !try_plan_leaf(session, segs, full_path, None, max_depth)? {
        let (full_steps, target_nid) = resolve_cst_steps_mut(session, segs, full_path)?;
        delete_extra_siblings(session, target_nid, full_steps.last().copied())?;
        session.delete(EditTarget::Path(&full_steps))?;
    }
    Ok(())
}

fn check_cst_move_depth(
    session: &mut EditSession,
    src_nid: NodeId,
    from_segs: &[String],
    from: &str,
    base_depth: usize,
    max_depth: usize,
) -> Result<(), PatchError> {
    let fallback = {
        let (t, mut stack) = (session.tree(), vec![(src_nid, base_depth)]);
        let mut fb = false;
        'walk: while let Some((nid, depth)) = stack.pop() {
            if depth > max_depth {
                return Err(PatchError::DepthExceeded);
            }
            match t.kind_of(nid) {
                Some(SyntaxKind::YAML_ALIAS | SyntaxKind::YAML_MERGE_KEY) => {
                    fb = true;
                    break;
                }
                Some(k) if k.is_collection() => {
                    for child in t.children_of(nid).iter().filter_map(|c| c.as_node()) {
                        let vn = match t.kind_of(child) {
                            Some(SyntaxKind::YAML_MERGE_KEY) => {
                                fb = true;
                                break 'walk;
                            }
                            Some(
                                k @ (SyntaxKind::MEMBER | SyntaxKind::ITEM | SyntaxKind::ENTRY),
                            ) => t
                                .children_of(child)
                                .iter()
                                .filter_map(|c| c.as_node())
                                .nth(usize::from(k == SyntaxKind::ENTRY)),
                            _ => continue,
                        };
                        match vn {
                            Some(vn) => stack.push((vn, depth + 1)),
                            None if depth + 1 > max_depth => return Err(PatchError::DepthExceeded),
                            None => {}
                        }
                    }
                }
                _ => {}
            }
        }
        fb
    };
    if fallback {
        let val = read_session_value_at(session, from_segs, from, max_depth)?;
        return charge_subtree(&val, base_depth, max_depth, &mut { usize::MAX });
    }
    Ok(())
}

fn try_cst_move(
    session: &mut EditSession,
    from_segs: &[String],
    to_segs: &[String],
    from: &str,
    path: &str,
    max_depth: usize,
) -> Result<bool, PatchError> {
    let (Some((src_last, src_parent)), Some((dst_last, dst_parent))) =
        (from_segs.split_last(), to_segs.split_last())
    else {
        return Ok(false);
    };
    let (src_steps, src_nid) = resolve_cst_steps_mut(session, from_segs, from)?;
    let (_, src_parent_nid) = resolve_cst_steps_mut(session, src_parent, from)?;
    let src_kind = session.tree().kind_of(src_parent_nid);
    if matches!(
        src_kind,
        Some(SyntaxKind::ARRAY | SyntaxKind::SEQUENCE | SyntaxKind::XML_ELEMENT)
    ) && dst_parent.len() > src_parent.len()
        && dst_parent.starts_with(src_parent)
    {
        return Ok(false);
    }
    let (dst_parent_steps, dst_parent_nid) = resolve_cst_steps_mut(session, dst_parent, path)?;
    let dst_kind = session.tree().kind_of(dst_parent_nid);
    let is_map = |k| matches!(k, Some(SyntaxKind::OBJECT | SyntaxKind::MAPPING));
    let is_seq = |k| matches!(k, Some(SyntaxKind::ARRAY | SyntaxKind::SEQUENCE));
    let (map_pair, seq_pair) = (
        is_map(src_kind) && is_map(dst_kind),
        is_seq(src_kind) && is_seq(dst_kind),
    );
    if !map_pair && !seq_pair {
        return Ok(false);
    }
    check_cst_move_depth(session, src_nid, from_segs, from, to_segs.len(), max_depth)?;
    let pos = if map_pair {
        let mut dst_full = dst_parent_steps.clone();
        dst_full.push(EditStep::Key(dst_last.as_str()));
        let dst_exists = session.resolve(EditTarget::Path(&dst_full)).is_ok();
        if src_parent == dst_parent {
            if dst_exists {
                session.delete(EditTarget::Path(&dst_full))?;
            }
            session.rename(EditTarget::Path(&src_steps), dst_last)?;
            return Ok(true);
        }
        (src_last == dst_last && !dst_exists).then_some(Position::Last)
    } else if dst_last == "-" {
        Some(Position::Last)
    } else {
        let bump = usize::from(
            src_parent == dst_parent
                && parse_rfc6901_index(src_last)
                    .is_some_and(|f| parse_rfc6901_index(dst_last).is_some_and(|i| i > f)),
        );
        Some(Position::At(parse_arr_idx(dst_last, path)? + bump))
    };
    Ok(pos.is_some_and(|p| {
        session
            .move_node(
                EditTarget::Path(&src_steps),
                EditTarget::Path(&dst_parent_steps),
                p,
            )
            .is_ok()
    }))
}

fn move_in_session(
    session: &mut EditSession,
    from: &str,
    path: &str,
    opts: &PatchOptions,
) -> Result<(), PatchError> {
    let (from_segs, to_segs) = (decode_pointer(from)?, decode_pointer(path)?);
    check_move_target(&from_segs, &to_segs, path)?;
    let driver = driver_for_format(session.format())?;
    let virtual_leaf = from_segs
        .iter()
        .chain(to_segs.iter())
        .any(|s| driver.is_virtual_leaf_seg(s));
    if from_segs == to_segs {
        return if virtual_leaf {
            read_session_value_at(session, &from_segs, from, opts.max_depth).map(|_| ())
        } else {
            resolve_cst_steps(session, &from_segs, from).map(|_| ())
        };
    }
    if !virtual_leaf && try_cst_move(session, &from_segs, &to_segs, from, path, opts.max_depth)? {
        return Ok(());
    }
    let val = read_session_value_at(session, &from_segs, from, opts.max_depth)?;
    charge_subtree(&val, to_segs.len(), opts.max_depth, &mut { usize::MAX })?;
    remove_from_session(session, &from_segs, from, opts.max_depth)?;
    drain_session_tasks(
        session,
        SessionTask::Add {
            segs: to_segs,
            path: String::from(path),
            value: val,
        },
        opts,
    )
}

#[cfg(all(test, feature = "fmt-json"))]
mod tests {
    use super::*;

    #[test]
    fn patch_session_local_test_copy_and_single_op_atomicity() {
        let n = if cfg!(miri) { 16 } else { 200 };
        let mut raw = String::from("{");
        for i in 0..n {
            if i > 0 {
                raw.push(',');
            }
            raw.push_str(&alloc::format!("\"k{i}\":{i}"));
        }
        raw.push('}');
        let mut sess = EditSession::parse(raw.as_bytes(), FormatId::Json).unwrap();
        let mut ops = Vec::with_capacity(n + 2);
        for i in 0..n {
            ops.push(DiffOp::Test {
                path: alloc::format!("/k{i}"),
                value: DiffValue::Int(i as i64),
            });
        }
        ops.push(DiffOp::Copy {
            from: String::from("/k0"),
            path: String::from("/copied"),
        });
        apply_patch_to_session(&mut sess, &ops).unwrap();
        let out = sess.commit(EditOptions::default()).unwrap().bytes;
        assert!(core::str::from_utf8(&out).unwrap().contains("\"copied\":0"));

        // Single failing op leaves session untouched without snapshot clone.
        let mut s2 = EditSession::parse(br#"{"a": 1}"#, FormatId::Json).unwrap();
        assert!(
            apply_patch_to_session(
                &mut s2,
                &[DiffOp::Replace {
                    path: String::from("/a"),
                    old_value: None,
                    value: DiffValue::Float(f64::NAN),
                }]
            )
            .is_err()
        );
        assert_eq!(
            s2.commit(EditOptions::default()).unwrap().bytes,
            br#"{"a": 1}"#
        );
    }

    #[cfg(feature = "fmt-config")]
    #[test]
    fn reconcile_object_entries_preserves_forward_insertion_order() {
        let mut sess = EditSession::parse(b"[obj]\nold = 0\n", FormatId::Toml).unwrap();
        let new_obj = DiffValue::Object(vec![
            (String::from("a"), DiffValue::Int(1)),
            (String::from("b"), DiffValue::Int(2)),
            (String::from("c"), DiffValue::Int(3)),
        ]);
        apply_patch_to_session(
            &mut sess,
            &[DiffOp::Replace {
                path: String::from("/obj"),
                old_value: None,
                value: new_obj,
            }],
        )
        .unwrap();
        let out = sess.commit(EditOptions::default()).unwrap().bytes;
        let out_str = core::str::from_utf8(&out).unwrap();
        let pos_a = out_str.find("a = 1").unwrap();
        let pos_b = out_str.find("b = 2").unwrap();
        let pos_c = out_str.find("c = 3").unwrap();
        assert!(pos_a < pos_b && pos_b < pos_c, "got: {out_str}");
    }

    #[cfg(feature = "fmt-config")]
    #[test]
    fn reconcile_aot_entries_preserves_forward_insertion_order() {
        let mut sess = EditSession::parse(
            b"[[items]]\nold = 0\n\n[[items]]\nold = 1\n",
            FormatId::Toml,
        )
        .unwrap();
        let new_items = DiffValue::Array(vec![
            DiffValue::Object(vec![
                (String::from("a"), DiffValue::Int(1)),
                (String::from("b"), DiffValue::Int(2)),
                (String::from("c"), DiffValue::Int(3)),
            ]),
            DiffValue::Object(vec![
                (String::from("x"), DiffValue::Int(10)),
                (String::from("y"), DiffValue::Int(20)),
            ]),
        ]);
        apply_patch_to_session(
            &mut sess,
            &[DiffOp::Replace {
                path: String::from("/items"),
                old_value: None,
                value: new_items,
            }],
        )
        .unwrap();
        let out = sess.commit(EditOptions::default()).unwrap().bytes;
        let out_str = core::str::from_utf8(&out).unwrap();
        let pos_a = out_str.find("a = 1").unwrap();
        let pos_b = out_str.find("b = 2").unwrap();
        let pos_c = out_str.find("c = 3").unwrap();
        let pos_x = out_str.find("x = 10").unwrap();
        let pos_y = out_str.find("y = 20").unwrap();
        assert!(
            pos_a < pos_b && pos_b < pos_c && pos_c < pos_x && pos_x < pos_y,
            "got: {out_str}"
        );
    }
}
