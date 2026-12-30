//! DemandSink JSON path: Zero-DOM direct-to-Python decoder for JSON, NDJSON, and RFC 7464.
//!
//! Uses `type Regs = ();` so `stury::formats::json::parse_with_options` routes to the shared cold
//! dynamic-sink loop (keeping `_stury.abi3.so` lean across all SIMD tiers).
//!
//! **Locked `SinkAction` compliance:**
//! - NEVER returns `SkipSubtree` from `on_scalar(Value)` or `on_close`.
//! - NEVER pushes a container frame when returning `SkipSubtree` from `on_open`.
//! - `CaptureMode` (used for `SmartUnion`, out-of-order `DiscriminatedUnion`, `AliasPath` prefix
//!   subtrees, and `before`/`wrap`/`plain` hooks) keeps `SinkAction::Continue` and buffers raw
//!   events until the matching `on_close`, guaranteeing side-effecting validators never run on
//!   discarded arms.
//! - Always checks `pending_py_err.take()` BEFORE mapping `ParseErrorKind::SinkAborted` to
//!   `SturySyntaxError`.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

use pyo3::prelude::*;
use pyo3::types::{PyBool, PyDict, PyFrozenSet, PyInt, PyList, PySet, PyString, PyTuple};
use stury::formats::json::{ParseOptions, parse_with_options};
use stury::model::{
    DemandSink, NodeKind, NodeRole, ParseErrorKind, SinkAction, node_flags,
    unescape_json_string_append,
};

use super::errors::{ErrorCollector, LocSegment};
use super::hooks::_CompiledModel;
use super::input::Exactness;
use super::plan::{FieldPlan, ModelPlan, PlanNode, PlanNodeId, StructPlan, StructPlanId};
use super::spec::{DuplicateMode, ExtraMode};
use super::validators::{
    CapturedVal, MAX_MODEL_DEPTH, ValCtx, accept_priority, check_decimal_constraints,
    check_num_constraints, check_seq_constraints, check_str_constraints, decimal_from_text,
    fill_struct_defaults, float_to_exact_py_int, instantiate_struct, parse_date_py,
    parse_datetime_py, parse_path_py, parse_time_py, parse_timedelta_str, parse_uuid_py, set_bit,
    validate_captured, validate_captured_str_key, validate_deferred_field,
};

/// Pending slot value waiting for deferred finalization at `on_close` (required under
/// `duplicate_keys="last"` so overwritten keys never trigger spurious errors or double hooks).
enum PendingSlot {
    /// Already validated scalar/container PyObject with zero deferred errors or hooks.
    Ready(Py<PyAny>),
    /// Raw captured value awaiting validation/hooks at `on_close`.
    Deferred(CapturedVal),
    /// Shared captured value when a direct field and an `AliasPath` prefix share the same key.
    DeferredShared(std::sync::Arc<CapturedVal>),
    /// Fast-path direct scalar with deferred validation error location/details (cleared if overwritten).
    DeferredWithErr { errs: ErrorCollector },
}

enum CaptureTarget {
    /// Capture into a root/parent slot expecting validation against `node_id`.
    Node { node_id: PlanNodeId },
    /// Capture a struct field value (with deferred validation at struct `on_close`).
    StructField { field_idx: usize, priority: u8 },
    /// Capture an `AliasPath` prefix subtree (`alias_group_idx`), also optionally assigning
    /// `(field_idx, priority)` for a direct field sharing the same key.
    AliasPrefix {
        alias_group_idx: u32,
        direct_field: Option<(usize, u8)>,
    },
    /// Capture an `extra="allow"` value under `key`.
    Extra { key: String },
    /// Capture a dict value under `key`.
    DictEntry { key: String },
    /// Capture a list/set/tuple element.
    SeqElem,
}

enum DictEntryValue {
    Ready(Py<PyAny>, Py<PyAny>),
    Deferred(CapturedVal),
    Error(ErrorCollector),
}

type DictEntrySlot = (String, DictEntryValue);

/// Active container frame for direct-to-slot streaming decode.
enum Frame {
    Struct {
        sid: StructPlanId,
        slots: Vec<Option<PendingSlot>>,
        best_prio: Vec<u8>,
        fields_set_lo: u64,
        fields_set_ovf: Option<Vec<u64>>,
        /// Per-`alias_group_idx` winning prefix subtree (`Vec::new()` when `sp.alias_groups` is empty).
        alias_winners: Vec<Option<std::sync::Arc<CapturedVal>>>,
        /// Per-struct seen unescaped keys (known + unknown) for `duplicate_keys="refuse"`.
        all_keys_seen: Option<HashSet<Box<str>>>,
        extra_dict: Option<Py<PyDict>>,
        /// Current key metadata waiting for its associated value.
        cur_key: PendingKey,
        /// Deferred error entries for unknown/duplicate/forbid keys.
        deferred_errs: ErrorCollector,
    },
    List {
        item_node: PlanNodeId,
        items: Vec<Py<PyAny>>,
        seen_len: usize,
        is_set: bool,
        is_frozenset: bool,
        is_tuple: bool,
        variadic: bool,
        tuple_items: Box<[PlanNodeId]>,
        constraints: super::spec::SeqConstraints,
        deferred_errs: ErrorCollector,
    },
    Dict {
        key_node: PlanNodeId,
        val_node: PlanNodeId,
        dup_mode: DuplicateMode,
        /// True only when `dup_mode == Last` and the key/value plan contains validator hooks, so
        /// raw values are deferred until `on_close` and overwritten duplicates never fire hooks.
        defer_last: bool,
        entries: Vec<DictEntrySlot>,
        key_index: HashMap<String, usize>,
        cur_key: Option<String>,
        constraints: super::spec::SeqConstraints,
        deferred_errs: ErrorCollector,
    },
    /// Capture frame accumulating a [`CapturedVal`] subtree under `SinkAction::Continue`.
    Capture {
        target: CaptureTarget,
        stack: Vec<CaptureContainer>,
    },
}

enum PendingKey {
    None,
    Field {
        field_idx: usize,
        priority: u8,
        alias_group: Option<u32>,
    },
    AliasOnly {
        alias_group: u32,
    },
    Extra {
        key: String,
    },
}

enum CaptureContainer {
    Array(Vec<CapturedVal>),
    Object {
        entries: Vec<(String, CapturedVal)>,
        pending_key: Option<String>,
    },
}

/// Zero-DOM streaming JSON decoder implementing [`DemandSink`].
pub struct PyModelSink<'a, 'py> {
    src: &'a [u8],
    ctx: ValCtx<'a, 'py>,
    frames: Vec<Frame>,
    root_result: Option<Py<PyAny>>,
    ec: ErrorCollector,
    pending_py_err: Option<PyErr>,
    key_scratch: Vec<u8>,
    str_scratch: Vec<u8>,
    root_node: PlanNodeId,
    cfg_strict: bool,
    dup_override: Option<DuplicateMode>,
}

impl<'a, 'py> PyModelSink<'a, 'py> {
    pub fn new(
        src: &'a [u8],
        py: Python<'py>,
        compiled: &'a Bound<'py, _CompiledModel>,
        plan: &'a ModelPlan,
        dup_override: Option<DuplicateMode>,
    ) -> Self {
        let mut ctx = ValCtx::new(py, compiled, plan);
        ctx.ro_dup_override = dup_override;
        Self {
            src,
            ctx,
            frames: Vec::with_capacity(16),
            root_result: None,
            ec: ErrorCollector::new(),
            pending_py_err: None,
            key_scratch: Vec::with_capacity(64),
            str_scratch: Vec::with_capacity(128),
            root_node: plan.root,
            cfg_strict: plan.config.strict,
            dup_override,
        }
    }

    #[inline]
    fn effective_dup_mode(&self, sp_mode: DuplicateMode) -> DuplicateMode {
        self.dup_override.unwrap_or(sp_mode)
    }

    #[inline]
    fn enclosing_struct_id(&self) -> Option<StructPlanId> {
        self.frames.iter().rev().find_map(|f| match f {
            Frame::Struct { sid, .. } => Some(*sid),
            _ => None,
        })
    }

    #[inline]
    fn enclosing_struct_plan(&self) -> Option<&StructPlan> {
        self.enclosing_struct_id()
            .map(|sid| self.ctx.plan.struct_plan(sid))
    }

    /// Resets per-record state while keeping reusable scratch buffers for NDJSON/RFC 7464 streams.
    pub fn reset_for_record(&mut self, src: &'a [u8]) {
        self.src = src;
        self.ctx.ro_dup_override = self.dup_override;
        self.ctx.active_struct = None;
        self.ctx.depth = 0;
        self.ctx.active_py_ids.clear();
        self.ctx.fields_set_count = 0;
        self.ctx.exactness = Exactness::Exact;
        self.ctx.strict_override = None;
        self.frames.clear();
        self.root_result = None;
        self.ec = ErrorCollector::new();
        self.pending_py_err = None;
        self.key_scratch.clear();
        self.str_scratch.clear();
    }

    fn decode_str_slice<'s>(
        src: &'s [u8],
        lo: u64,
        len: u32,
        flags: u16,
        scratch: &'s mut Vec<u8>,
    ) -> Result<&'s str, ()> {
        let start = lo as usize;
        let end = start.checked_add(len as usize).ok_or(())?;
        let raw = src.get(start..end).ok_or(())?;
        if (flags & node_flags::NEEDS_DECODE) != 0 {
            scratch.clear();
            unescape_json_string_append(raw, scratch).map_err(|_| ())?;
            std::str::from_utf8(scratch).map_err(|_| ())
        } else {
            std::str::from_utf8(raw).map_err(|_| ())
        }
    }

    fn raw_slice(&self, lo: u64, len: u32) -> &[u8] {
        let start = lo as usize;
        let end = start.saturating_add(len as usize).min(self.src.len());
        &self.src[start..end]
    }

    /// Checks whether decoding `node_id` unconditionally requires `CaptureMode`.
    /// Note: `PlanNode::Enum` intentionally stays off this list so scalar enums remain on the
    /// direct fast path; container inputs to `PlanNode::Enum` enter `Frame::Capture` in `on_open`.
    fn needs_capture_for_node(&self, node_id: PlanNodeId) -> bool {
        match self.ctx.plan.node(node_id) {
            PlanNode::Union(_) | PlanNode::DiscriminatedUnion { .. } | PlanNode::Any => true,
            PlanNode::Struct(sid) => {
                let sp = self.ctx.plan.struct_plan(*sid);
                sp.has_pre_or_wrap_model_validator
            }
            _ => false,
        }
    }

    /// Returns `true` when a `Frame::Struct` field must buffer its value until `on_close`.
    #[inline]
    fn struct_field_must_capture(
        &self,
        sp: &StructPlan,
        fp: &FieldPlan,
        priority: u8,
        alias_group: Option<u32>,
    ) -> bool {
        let eff_dup = self.effective_dup_mode(sp.config.duplicate_keys);
        let can_be_overwritten = eff_dup == DuplicateMode::Last || priority > 0;
        alias_group.is_some()
            || fp.has_validators
            || self.needs_capture_for_node(fp.node)
            || (can_be_overwritten && self.ctx.plan.can_have_hooks(fp.node))
    }

    /// Determines which `PlanNodeId` is expected for the incoming value (at root or inside top frame).
    fn peek_expected_node(&self) -> Option<PlanNodeId> {
        match self.frames.last() {
            None => Some(self.root_node),
            Some(Frame::Struct { sid, cur_key, .. }) => match cur_key {
                PendingKey::Field { field_idx, .. } => {
                    Some(self.ctx.plan.struct_plan(*sid).fields[*field_idx].node)
                }
                _ => None,
            },
            Some(Frame::List {
                item_node,
                seen_len,
                variadic,
                tuple_items,
                is_tuple,
                ..
            }) => {
                if *is_tuple && !*variadic {
                    tuple_items.get(*seen_len).copied()
                } else {
                    Some(*item_node)
                }
            }
            Some(Frame::Dict { val_node, .. }) => Some(*val_node),
            Some(Frame::Capture { .. }) => None,
        }
    }

    fn push_capture_val(&mut self, val: CapturedVal) -> SinkAction {
        if let Some(Frame::Capture { stack, .. }) = self.frames.last_mut()
            && let Some(top) = stack.last_mut()
        {
            match top {
                CaptureContainer::Array(arr) => arr.push(val),
                CaptureContainer::Object {
                    entries,
                    pending_key,
                } => {
                    if let Some(k) = pending_key.take() {
                        entries.push((k, val));
                    }
                }
            }
        }
        SinkAction::Continue
    }

    fn finish_capture_frame(&mut self, target: CaptureTarget, cap: CapturedVal) -> SinkAction {
        let enclosing_sid = self.enclosing_struct_id();
        let cur_depth = self.frames.len();
        let eff_strict = enclosing_sid.map_or(self.cfg_strict, |sid| {
            self.ctx.plan.struct_plan(sid).config.strict
        });
        match target {
            CaptureTarget::Node { node_id } => {
                let prev_active = self.ctx.active_struct;
                let prev_depth = self.ctx.depth;
                self.ctx.active_struct = enclosing_sid;
                self.ctx.depth = cur_depth;
                let mut local_ec = ErrorCollector::new();
                let res =
                    validate_captured(&mut self.ctx, node_id, &cap, eff_strict, &mut local_ec);
                self.ctx.active_struct = prev_active;
                self.ctx.depth = prev_depth;
                match res {
                    Ok(Some(v)) if local_ec.is_empty() => {
                        return self.deliver_value(v.unbind(), None);
                    }
                    Ok(_) => {
                        return self.deliver_value(self.ctx.py.None(), Some(local_ec));
                    }
                    Err(e) => {
                        self.pending_py_err = Some(e);
                        return SinkAction::Abort;
                    }
                }
            }
            CaptureTarget::StructField {
                field_idx,
                priority,
            } => {
                if let Some(Frame::Struct {
                    slots,
                    best_prio,
                    fields_set_lo,
                    fields_set_ovf,
                    ..
                }) = self.frames.last_mut()
                {
                    slots[field_idx] = Some(PendingSlot::Deferred(cap));
                    best_prio[field_idx] = priority;
                    set_bit(fields_set_lo, fields_set_ovf, field_idx);
                }
            }
            CaptureTarget::AliasPrefix {
                alias_group_idx,
                direct_field,
            } => {
                let dup_override = self.dup_override;
                if let Some(Frame::Struct {
                    sid,
                    slots,
                    best_prio,
                    fields_set_lo,
                    fields_set_ovf,
                    alias_winners,
                    deferred_errs,
                    ..
                }) = self.frames.last_mut()
                {
                    let sp = self.ctx.plan.struct_plan(*sid);
                    let eff_dup = dup_override.unwrap_or(sp.config.duplicate_keys);
                    let ag_idx = alias_group_idx as usize;
                    let store_alias = ag_idx < alias_winners.len()
                        && (eff_dup != DuplicateMode::First || alias_winners[ag_idx].is_none());
                    let mut cap_opt = Some(cap);
                    let mut shared_opt: Option<std::sync::Arc<CapturedVal>> = None;
                    if let Some((fi, priority)) = direct_field {
                        let (accept, is_dup) = accept_priority(eff_dup, priority, best_prio[fi]);
                        if is_dup {
                            deferred_errs.push_at(
                                vec![LocSegment::Field(sp.fields[fi].name.as_ref().to_owned())],
                                "duplicate_key",
                                format!("Duplicate key for field '{}'", sp.fields[fi].name),
                                sp.fields[fi].name.as_ref(),
                            );
                        } else if accept && let Some(c) = cap_opt.take() {
                            let slot = if store_alias {
                                let shared = std::sync::Arc::new(c);
                                shared_opt = Some(std::sync::Arc::clone(&shared));
                                PendingSlot::DeferredShared(shared)
                            } else {
                                PendingSlot::Deferred(c)
                            };
                            slots[fi] = Some(slot);
                            best_prio[fi] = priority;
                            set_bit(fields_set_lo, fields_set_ovf, fi);
                        }
                    }
                    if store_alias {
                        alias_winners[ag_idx] =
                            shared_opt.or_else(|| cap_opt.map(std::sync::Arc::new));
                    }
                }
            }
            CaptureTarget::Extra { key } => {
                let py = self.ctx.py;
                let dup_override = self.dup_override;
                let Some(Frame::Struct {
                    sid,
                    extra_dict,
                    deferred_errs,
                    ..
                }) = self.frames.last_mut()
                else {
                    return SinkAction::Continue;
                };
                let dup_mode =
                    dup_override.unwrap_or(self.ctx.plan.struct_plan(*sid).config.duplicate_keys);
                let dict = extra_dict.get_or_insert_with(|| PyDict::new(py).unbind());
                let db = dict.bind(py);
                debug_assert!(
                    dup_mode != DuplicateMode::First || !db.contains(key.as_str()).unwrap_or(false)
                );
                let errs_before = deferred_errs.error_count();
                deferred_errs.push_field(&key);
                let py_res = cap.to_py_depth_with_dup(py, cur_depth, None, dup_mode, deferred_errs);
                deferred_errs.pop();
                match py_res {
                    Ok(py_v) => {
                        if deferred_errs.error_count() == errs_before
                            && let Err(e) = db.set_item(key.as_str(), py_v)
                        {
                            self.pending_py_err = Some(e);
                            return SinkAction::Abort;
                        }
                    }
                    Err(e) => {
                        self.pending_py_err = Some(e);
                        return SinkAction::Abort;
                    }
                }
            }
            CaptureTarget::DictEntry { key } => {
                if let Some(Frame::Dict {
                    key_node,
                    val_node,
                    dup_mode,
                    defer_last,
                    entries,
                    key_index,
                    ..
                }) = self.frames.last_mut()
                {
                    let (existing_idx, dm, kn, vn, is_deferred) = (
                        key_index.get(&key).copied(),
                        *dup_mode,
                        *key_node,
                        *val_node,
                        *defer_last,
                    );
                    if existing_idx.is_some() {
                        debug_assert_eq!(dm, DuplicateMode::Last);
                    }
                    if is_deferred {
                        let entry = (key.clone(), DictEntryValue::Deferred(cap));
                        if let Some(idx) = existing_idx {
                            entries[idx] = entry;
                        } else {
                            let idx = entries.len();
                            entries.push(entry);
                            key_index.insert(key, idx);
                        }
                        return SinkAction::Continue;
                    }
                    let prev_active = self.ctx.active_struct;
                    let prev_depth = self.ctx.depth;
                    self.ctx.active_struct = enclosing_sid;
                    self.ctx.depth = cur_depth;
                    let mut local_ec = ErrorCollector::new();
                    let kv = validate_captured_str_key(
                        &mut self.ctx,
                        kn,
                        &key,
                        eff_strict,
                        &mut local_ec,
                    );
                    let vv = match kv {
                        Ok(ko) => {
                            validate_captured(&mut self.ctx, vn, &cap, eff_strict, &mut local_ec)
                                .map(|vo| (ko, vo))
                        }
                        Err(e) => Err(e),
                    };
                    self.ctx.active_struct = prev_active;
                    self.ctx.depth = prev_depth;
                    let entry = match vv {
                        Ok((Some(ko), Some(vo))) if local_ec.is_empty() => {
                            (key.clone(), DictEntryValue::Ready(ko.unbind(), vo.unbind()))
                        }
                        Err(e) => {
                            self.pending_py_err = Some(e);
                            return SinkAction::Abort;
                        }
                        _ => (key.clone(), DictEntryValue::Error(local_ec)),
                    };
                    if let Some(idx) = existing_idx {
                        entries[idx] = entry;
                    } else {
                        let idx = entries.len();
                        entries.push(entry);
                        key_index.insert(key, idx);
                    }
                }
            }
            CaptureTarget::SeqElem => {
                if let Some(Frame::List {
                    item_node,
                    items,
                    seen_len,
                    tuple_items,
                    is_tuple,
                    variadic,
                    deferred_errs,
                    ..
                }) = self.frames.last_mut()
                {
                    let pos = *seen_len;
                    *seen_len += 1;
                    let expected = if *is_tuple && !*variadic {
                        tuple_items.get(pos).copied().unwrap_or(*item_node)
                    } else {
                        *item_node
                    };
                    if *is_tuple && !*variadic && pos >= tuple_items.len() {
                        return SinkAction::Continue;
                    }
                    let prev_active = self.ctx.active_struct;
                    let prev_depth = self.ctx.depth;
                    self.ctx.active_struct = enclosing_sid;
                    self.ctx.depth = cur_depth;
                    let mut local_ec = ErrorCollector::new();
                    let res =
                        validate_captured(&mut self.ctx, expected, &cap, eff_strict, &mut local_ec);
                    self.ctx.active_struct = prev_active;
                    self.ctx.depth = prev_depth;
                    match res {
                        Ok(Some(v)) if local_ec.is_empty() => {
                            items.push(v.unbind());
                        }
                        Ok(_) => {
                            deferred_errs.push_index(pos);
                            deferred_errs.extend_prefixed(local_ec);
                            deferred_errs.pop();
                        }
                        Err(e) => {
                            self.pending_py_err = Some(e);
                            return SinkAction::Abort;
                        }
                    }
                }
            }
        }
        SinkAction::Continue
    }

    fn deliver_value(&mut self, val: Py<PyAny>, errs: Option<ErrorCollector>) -> SinkAction {
        let enclosing_sid = self.enclosing_struct_id();
        let cur_depth = self.frames.len();
        let eff_strict = enclosing_sid.map_or(self.cfg_strict, |sid| {
            self.ctx.plan.struct_plan(sid).config.strict
        });
        match self.frames.last_mut() {
            None => {
                self.root_result = Some(val);
                if let Some(e) = errs {
                    self.ec.extend_from(e);
                }
            }
            Some(Frame::Struct {
                slots,
                best_prio,
                fields_set_lo,
                fields_set_ovf,
                cur_key,
                ..
            }) => {
                if let PendingKey::Field {
                    field_idx,
                    priority,
                    ..
                } = std::mem::replace(cur_key, PendingKey::None)
                {
                    let slot = match errs {
                        Some(ec) if !ec.is_empty() => PendingSlot::DeferredWithErr { errs: ec },
                        _ => PendingSlot::Ready(val),
                    };
                    slots[field_idx] = Some(slot);
                    best_prio[field_idx] = priority;
                    set_bit(fields_set_lo, fields_set_ovf, field_idx);
                } else if let Some(e) = errs {
                    self.ec.extend_from(e);
                }
            }
            Some(Frame::List {
                items,
                seen_len,
                deferred_errs,
                ..
            }) => {
                let pos = *seen_len;
                *seen_len += 1;
                if let Some(e) = errs
                    && !e.is_empty()
                {
                    deferred_errs.push_index(pos);
                    deferred_errs.extend_prefixed(e);
                    deferred_errs.pop();
                } else {
                    items.push(val);
                }
            }
            Some(Frame::Dict {
                key_node,
                dup_mode,
                entries,
                key_index,
                cur_key,
                deferred_errs,
                ..
            }) => {
                let (kn, dm) = (*key_node, *dup_mode);
                if let Some(k) = cur_key.take() {
                    let existing_idx = key_index.get(&k).copied();
                    if existing_idx.is_some() {
                        debug_assert_eq!(dm, DuplicateMode::Last);
                    }
                    let prev_active = self.ctx.active_struct;
                    let prev_depth = self.ctx.depth;
                    self.ctx.active_struct = enclosing_sid;
                    self.ctx.depth = cur_depth;
                    let mut k_ec = ErrorCollector::new();
                    let k_res =
                        validate_captured_str_key(&mut self.ctx, kn, &k, eff_strict, &mut k_ec);
                    self.ctx.active_struct = prev_active;
                    self.ctx.depth = prev_depth;
                    let entry = match k_res {
                        Ok(Some(ko)) if k_ec.is_empty() => {
                            if let Some(e) = errs
                                && !e.is_empty()
                            {
                                (k.clone(), DictEntryValue::Error(e))
                            } else {
                                (k.clone(), DictEntryValue::Ready(ko.unbind(), val))
                            }
                        }
                        Err(e) => {
                            self.pending_py_err = Some(e);
                            return SinkAction::Abort;
                        }
                        _ => {
                            if let Some(e) = errs {
                                k_ec.extend_from(e);
                            }
                            (k.clone(), DictEntryValue::Error(k_ec))
                        }
                    };
                    if let Some(idx) = existing_idx {
                        entries[idx] = entry;
                    } else {
                        let idx = entries.len();
                        entries.push(entry);
                        key_index.insert(k, idx);
                    }
                } else if let Some(e) = errs {
                    deferred_errs.extend_from(e);
                }
            }
            Some(Frame::Capture { .. }) => {}
        }
        if self.pending_py_err.is_some() {
            SinkAction::Abort
        } else {
            SinkAction::Continue
        }
    }

    fn scalar_to_captured(
        &mut self,
        lo: u64,
        len: u32,
        kind: NodeKind,
        flags: u16,
    ) -> Result<CapturedVal, ()> {
        Ok(match kind {
            NodeKind::Null => CapturedVal::Null,
            NodeKind::True => CapturedVal::Bool(true),
            NodeKind::False => CapturedVal::Bool(false),
            NodeKind::String => {
                let s = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)?;
                CapturedVal::Str(s.to_owned())
            }
            NodeKind::Number => {
                let raw = self.raw_slice(lo, len);
                let txt = std::str::from_utf8(raw).map_err(|_| ())?;
                if (flags & node_flags::HAS_FRAC_OR_EXP) != 0 {
                    // Store exact text so Decimal / big int precision is never lost.
                    CapturedVal::NumText(txt.to_owned())
                } else if (flags & node_flags::INT_FAST) != 0 {
                    if let Ok(n) = txt.parse::<i64>() {
                        CapturedVal::Int(n)
                    } else {
                        CapturedVal::NumText(txt.to_owned())
                    }
                } else if let Ok(n) = txt.parse::<i64>() {
                    CapturedVal::Int(n)
                } else if let Ok(u) = txt.parse::<u64>() {
                    CapturedVal::Uint(u)
                } else {
                    CapturedVal::NumText(txt.to_owned())
                }
            }
            _ => return Err(()),
        })
    }

    fn handle_struct_key(&mut self, lo: u64, len: u32, flags: u16) -> SinkAction {
        let key_res = Self::decode_str_slice(self.src, lo, len, flags, &mut self.key_scratch);
        let Ok(key_str) = key_res else {
            return SinkAction::Abort;
        };

        let dup_override = self.dup_override;
        let Some(Frame::Struct {
            sid,
            best_prio,
            alias_winners,
            all_keys_seen,
            extra_dict,
            cur_key,
            deferred_errs,
            ..
        }) = self.frames.last_mut()
        else {
            return SinkAction::Continue;
        };
        let sp = self.ctx.plan.struct_plan(*sid);
        let eff_dup = dup_override.unwrap_or(sp.config.duplicate_keys);
        let kt = self.ctx.plan.key_table(sp.key_table_id);

        // Under `duplicate_keys="refuse"`, track every unescaped key (known + alias + unknown)
        // so `{"a": 1, "b": 2, "b": 3}` with `AliasChoices("a", "b")` catches duplicate `"b"`.
        if let Some(all_seen) = all_keys_seen.as_mut()
            && !all_seen.insert(key_str.into())
        {
            let loc_name = kt
                .lookup(key_str.as_bytes())
                .filter(|km| km.has_direct_field())
                .map(|km| sp.fields[km.field_idx as usize].name.as_ref().to_owned())
                .unwrap_or_else(|| key_str.to_owned());
            deferred_errs.push_at(
                vec![LocSegment::Field(loc_name)],
                "duplicate_key",
                format!("Duplicate key '{key_str}'"),
                key_str,
            );
            *cur_key = PendingKey::None;
            return SinkAction::SkipSubtree;
        }

        if let Some(km) = kt.lookup(key_str.as_bytes()) {
            if km.is_alias_path_prefix {
                // Capture prefix subtree via `SinkAction::Continue` so nested AliasPath targets
                // extract cleanly from the single winning prefix value at struct close.
                let ag_idx = km.alias_group_idx as usize;
                let direct_fi = km.has_direct_field().then_some(km.field_idx as usize);
                let alias_already_won = eff_dup == DuplicateMode::First
                    && alias_winners.get(ag_idx).is_some_and(Option::is_some);
                if let Some(fi) = direct_fi {
                    let (accept_direct, _) = accept_priority(eff_dup, km.priority, best_prio[fi]);
                    if alias_already_won && !accept_direct {
                        *cur_key = PendingKey::None;
                        return SinkAction::SkipSubtree;
                    }
                    *cur_key = PendingKey::Field {
                        field_idx: fi,
                        priority: km.priority,
                        alias_group: Some(km.alias_group_idx),
                    };
                } else {
                    if alias_already_won {
                        *cur_key = PendingKey::None;
                        return SinkAction::SkipSubtree;
                    }
                    *cur_key = PendingKey::AliasOnly {
                        alias_group: km.alias_group_idx,
                    };
                }
                return SinkAction::Continue;
            }
            if km.has_direct_field() {
                let fi = km.field_idx as usize;
                let fp = &sp.fields[fi];
                let (accept, is_dup) = accept_priority(eff_dup, km.priority, best_prio[fi]);
                if is_dup {
                    deferred_errs.push_at(
                        vec![LocSegment::Field(fp.name.as_ref().to_owned())],
                        "duplicate_key",
                        format!("Duplicate key '{key_str}'"),
                        key_str,
                    );
                }
                if !accept {
                    *cur_key = PendingKey::None;
                    return SinkAction::SkipSubtree;
                }
                *cur_key = PendingKey::Field {
                    field_idx: fi,
                    priority: km.priority,
                    alias_group: None,
                };
                return SinkAction::Continue;
            }
        }

        // Unknown / extra key.
        match sp.config.extra {
            ExtraMode::Ignore => {
                *cur_key = PendingKey::None;
                SinkAction::SkipSubtree
            }
            ExtraMode::Forbid => {
                deferred_errs.push_at(
                    vec![LocSegment::Field(key_str.to_owned())],
                    "extra_forbidden",
                    "Extra inputs are not permitted",
                    key_str,
                );
                *cur_key = PendingKey::None;
                SinkAction::SkipSubtree
            }
            ExtraMode::Allow => {
                if eff_dup == DuplicateMode::First
                    && let Some(ed) = extra_dict.as_ref()
                    && ed.bind(self.ctx.py).contains(key_str).unwrap_or(false)
                {
                    *cur_key = PendingKey::None;
                    return SinkAction::SkipSubtree;
                }
                *cur_key = PendingKey::Extra {
                    key: key_str.to_owned(),
                };
                SinkAction::Continue
            }
        }
    }

    fn handle_scalar_value(&mut self, lo: u64, len: u32, kind: NodeKind, flags: u16) -> SinkAction {
        // Check if parent wants CaptureMode for this single scalar value.
        if let Some(Frame::Struct { sid, cur_key, .. }) = self.frames.last_mut() {
            let sid = *sid;
            match std::mem::replace(cur_key, PendingKey::None) {
                PendingKey::AliasOnly { alias_group } => {
                    let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                        return SinkAction::Abort;
                    };
                    let target = CaptureTarget::AliasPrefix {
                        alias_group_idx: alias_group,
                        direct_field: None,
                    };
                    return self.finish_capture_frame(target, cap);
                }
                PendingKey::Field {
                    field_idx,
                    priority,
                    alias_group,
                } => {
                    let sp = self.ctx.plan.struct_plan(sid);
                    let fp = &sp.fields[field_idx];
                    let must_capture =
                        self.struct_field_must_capture(sp, fp, priority, alias_group);
                    if must_capture {
                        let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                            return SinkAction::Abort;
                        };
                        let target = if let Some(ag_idx) = alias_group {
                            CaptureTarget::AliasPrefix {
                                alias_group_idx: ag_idx,
                                direct_field: Some((field_idx, priority)),
                            }
                        } else {
                            CaptureTarget::StructField {
                                field_idx,
                                priority,
                            }
                        };
                        return self.finish_capture_frame(target, cap);
                    }
                    // Restore `cur_key` so normal scalar handling below sees `Field`.
                    if let Some(Frame::Struct { cur_key, .. }) = self.frames.last_mut() {
                        *cur_key = PendingKey::Field {
                            field_idx,
                            priority,
                            alias_group: None,
                        };
                    }
                }
                PendingKey::Extra { key } => {
                    let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                        return SinkAction::Abort;
                    };
                    return self.finish_capture_frame(CaptureTarget::Extra { key }, cap);
                }
                PendingKey::None => return SinkAction::Continue,
            }
        }

        if let Some(Frame::Dict {
            defer_last: true,
            cur_key,
            ..
        }) = self.frames.last_mut()
        {
            let Some(k) = cur_key.take() else {
                return SinkAction::Continue;
            };
            let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                return SinkAction::Abort;
            };
            return self.finish_capture_frame(CaptureTarget::DictEntry { key: k }, cap);
        }

        if self.frames.len() > MAX_MODEL_DEPTH {
            self.pending_py_err = Some(crate::error::SturyLimitError::new_err(
                "maximum validation nesting depth exceeded",
            ));
            return SinkAction::Abort;
        }

        let Some(node_id) = self.peek_expected_node() else {
            // Fixed-length tuple overflow: count trailing element so `on_close` emits `tuple_length`.
            if let Some(Frame::List {
                seen_len,
                is_tuple: true,
                variadic: false,
                ..
            }) = self.frames.last_mut()
            {
                *seen_len += 1;
            }
            return SinkAction::Continue;
        };

        // Respect enclosing struct's own `config` flags (strict / str_strip_whitespace / allow_inf_nan).
        let enclosing_sid = self.enclosing_struct_id();
        let (eff_cfg_strict, eff_strip, eff_allow_inf_nan) = enclosing_sid.map_or(
            (
                self.cfg_strict,
                self.ctx.plan.config.str_strip_whitespace,
                self.ctx.plan.config.allow_inf_nan,
            ),
            |sid| {
                let c = &self.ctx.plan.struct_plan(sid).config;
                (c.strict, c.str_strip_whitespace, c.allow_inf_nan)
            },
        );

        if self.needs_capture_for_node(node_id) {
            let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                return SinkAction::Abort;
            };
            let prev_active = self.ctx.active_struct;
            let prev_depth = self.ctx.depth;
            self.ctx.active_struct = enclosing_sid;
            self.ctx.depth = self.frames.len();
            let mut local_ec = ErrorCollector::new();
            let res =
                validate_captured(&mut self.ctx, node_id, &cap, eff_cfg_strict, &mut local_ec);
            self.ctx.active_struct = prev_active;
            self.ctx.depth = prev_depth;
            match res {
                Ok(Some(v)) if local_ec.is_empty() => {
                    return self.deliver_value(v.unbind(), None);
                }
                Ok(_) => {
                    let py = self.ctx.py;
                    return self.deliver_value(py.None(), Some(local_ec));
                }
                Err(e) => {
                    self.pending_py_err = Some(e);
                    return SinkAction::Abort;
                }
            }
        }

        // Direct zero-intermediate scalar decoding straight into Python object!
        let py = self.ctx.py;
        let mut local_ec = ErrorCollector::new();
        let plan = self.ctx.plan;
        let val_res: PyResult<Py<PyAny>> = match (plan.node(node_id), kind) {
            (PlanNode::None, NodeKind::Null) => Ok(py.None()),
            (PlanNode::Bool { .. }, NodeKind::True) => {
                Ok(PyBool::new(py, true).to_owned().into_any().unbind())
            }
            (PlanNode::Bool { .. }, NodeKind::False) => {
                Ok(PyBool::new(py, false).to_owned().into_any().unbind())
            }
            (
                PlanNode::Int {
                    constraints,
                    strict,
                },
                NodeKind::Number,
            ) => {
                let raw = self.raw_slice(lo, len);
                let txt = std::str::from_utf8(raw).unwrap_or("");
                let is_strict = self.ctx.is_strict(*strict, eff_cfg_strict);
                let parsed: Option<Py<PyAny>> = if (flags & node_flags::HAS_FRAC_OR_EXP) == 0 {
                    if (flags & node_flags::INT_FAST) != 0 {
                        txt.parse::<i64>()
                            .ok()
                            .and_then(|n| n.into_pyobject(py).ok().map(|o| o.into_any().unbind()))
                    } else {
                        py.get_type::<PyInt>()
                            .call1((txt,))
                            .ok()
                            .map(|o| o.into_any().unbind())
                    }
                } else if !is_strict && let Ok(f) = txt.parse::<f64>() {
                    float_to_exact_py_int(py, f).map(Bound::unbind)
                } else {
                    None
                };
                match parsed {
                    Some(v) => {
                        if (constraints.gt.is_some()
                            || constraints.ge.is_some()
                            || constraints.lt.is_some()
                            || constraints.le.is_some()
                            || constraints.multiple_of.is_some())
                            && let Ok(f) = txt.parse::<f64>()
                        {
                            check_num_constraints(constraints, f, txt, &mut local_ec);
                        }
                        Ok(v)
                    }
                    None => {
                        local_ec.push("int_type", "Input should be a valid integer", txt);
                        Ok(py.None())
                    }
                }
            }
            (
                PlanNode::Float {
                    constraints,
                    allow_inf_nan,
                    ..
                },
                NodeKind::Number,
            ) => {
                let raw = self.raw_slice(lo, len);
                let txt = std::str::from_utf8(raw).unwrap_or("");
                let allow_nonfin = allow_inf_nan.unwrap_or(eff_allow_inf_nan);
                match txt.parse::<f64>() {
                    Ok(f) => {
                        if !f.is_finite() && !allow_nonfin {
                            local_ec.push("finite_number", "Input should be a finite number", txt);
                        } else {
                            check_num_constraints(constraints, f, txt, &mut local_ec);
                        }
                        Ok(f.into_pyobject(py)
                            .map(|o| o.into_any().unbind())
                            .unwrap_or_else(|_| py.None()))
                    }
                    Err(_) => {
                        local_ec.push("float_type", "Input should be a valid number", txt);
                        Ok(py.None())
                    }
                }
            }
            (
                PlanNode::Decimal {
                    constraints,
                    max_digits,
                    decimal_places,
                    allow_inf_nan,
                    ..
                },
                NodeKind::Number,
            ) => {
                let raw = self.raw_slice(lo, len);
                let txt = std::str::from_utf8(raw).unwrap_or("");
                let allow_nonfin = allow_inf_nan.unwrap_or(eff_allow_inf_nan);
                // Construct Decimal strictly from raw RFC 8259 text — NEVER via f64!
                match decimal_from_text(py, txt) {
                    Ok(dec) => {
                        check_decimal_constraints(
                            &dec,
                            constraints,
                            *max_digits,
                            *decimal_places,
                            allow_nonfin,
                            &mut local_ec,
                        );
                        Ok(dec.unbind())
                    }
                    Err(_) => {
                        local_ec.push("decimal_parsing", "Input should be a valid decimal", txt);
                        Ok(py.None())
                    }
                }
            }
            (PlanNode::Str { constraints, .. }, NodeKind::String) => {
                let Ok(s) = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)
                else {
                    return SinkAction::Abort;
                };
                let cleaned = check_str_constraints(
                    plan,
                    constraints,
                    s,
                    eff_strip,
                    &mut self.ctx.scratch,
                    &mut local_ec,
                );
                Ok(PyString::new(py, cleaned).into_any().unbind())
            }
            (PlanNode::Date { .. }, NodeKind::String) => {
                let Ok(s) = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)
                else {
                    return SinkAction::Abort;
                };
                match parse_date_py(py, s) {
                    Ok(d) => Ok(d.unbind()),
                    Err(m) => {
                        local_ec.push("date_from_datetime_parsing", m, s);
                        Ok(py.None())
                    }
                }
            }
            (PlanNode::DateTime { .. }, NodeKind::String) => {
                let Ok(s) = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)
                else {
                    return SinkAction::Abort;
                };
                match parse_datetime_py(py, s) {
                    Ok(d) => Ok(d.unbind()),
                    Err(m) => {
                        local_ec.push("datetime_from_date_parsing", m, s);
                        Ok(py.None())
                    }
                }
            }
            (PlanNode::Time { .. }, NodeKind::String) => {
                let Ok(s) = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)
                else {
                    return SinkAction::Abort;
                };
                match parse_time_py(py, s) {
                    Ok(t) => Ok(t.unbind()),
                    Err(m) => {
                        local_ec.push("time_parsing", m, s);
                        Ok(py.None())
                    }
                }
            }
            (PlanNode::TimeDelta { .. }, NodeKind::String) => {
                let Ok(s) = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)
                else {
                    return SinkAction::Abort;
                };
                match parse_timedelta_str(py, s) {
                    Ok(td) => Ok(td.unbind()),
                    Err(m) => {
                        local_ec.push("time_delta_parsing", m, s);
                        Ok(py.None())
                    }
                }
            }
            (PlanNode::Uuid { .. }, NodeKind::String) => {
                let Ok(s) = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)
                else {
                    return SinkAction::Abort;
                };
                match parse_uuid_py(py, s) {
                    Ok(u) => Ok(u.unbind()),
                    Err(m) => {
                        local_ec.push("uuid_parsing", m, s);
                        Ok(py.None())
                    }
                }
            }
            (PlanNode::Path { .. }, NodeKind::String) => {
                let Ok(s) = Self::decode_str_slice(self.src, lo, len, flags, &mut self.str_scratch)
                else {
                    return SinkAction::Abort;
                };
                match parse_path_py(py, s) {
                    Ok(p) => Ok(p.unbind()),
                    Err(m) => {
                        local_ec.push("path_type", m, s);
                        Ok(py.None())
                    }
                }
            }
            _ => {
                let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                    return SinkAction::Abort;
                };
                let prev_active = self.ctx.active_struct;
                let prev_depth = self.ctx.depth;
                self.ctx.active_struct = enclosing_sid;
                self.ctx.depth = self.frames.len();
                let res =
                    validate_captured(&mut self.ctx, node_id, &cap, eff_cfg_strict, &mut local_ec);
                self.ctx.active_struct = prev_active;
                self.ctx.depth = prev_depth;
                match res {
                    Ok(Some(v)) => Ok(v.unbind()),
                    Ok(None) => Ok(py.None()),
                    Err(e) => Err(e),
                }
            }
        };

        match val_res {
            Ok(v) => {
                let errs = (!local_ec.is_empty()).then_some(local_ec);
                // NEVER return SkipSubtree from on_scalar(Value)!
                self.deliver_value(v, errs)
            }
            Err(e) => {
                self.pending_py_err = Some(e);
                SinkAction::Abort
            }
        }
    }
}

impl DemandSink for PyModelSink<'_, '_> {
    const IS_NOOP: bool = false;
    const CAN_SKIP: bool = true;
    // Cold sink: keeps cursor state on `&mut self` and routes through shared dynamic-sink loop.
    type Regs = ();

    fn init_regs(&mut self) -> Self::Regs {}

    fn finish_regs(&mut self, _regs: Self::Regs) {}

    fn on_scalar(
        &mut self,
        _regs: Self::Regs,
        lo: u64,
        len: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> (Self::Regs, SinkAction) {
        // Inside CaptureMode: record scalar strictly under SinkAction::Continue.
        if let Some(Frame::Capture { stack, .. }) = self.frames.last_mut() {
            if role == NodeRole::Key {
                let Ok(ks) =
                    Self::decode_str_slice(self.src, lo, len, flags, &mut self.key_scratch)
                else {
                    return ((), SinkAction::Abort);
                };
                if let Some(CaptureContainer::Object { pending_key, .. }) = stack.last_mut() {
                    *pending_key = Some(ks.to_owned());
                }
                return ((), SinkAction::Continue);
            }
            let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                return ((), SinkAction::Abort);
            };
            return ((), self.push_capture_val(cap));
        }

        if role == NodeRole::Key {
            if let Some(Frame::Dict {
                dup_mode,
                key_index,
                cur_key,
                deferred_errs,
                ..
            }) = self.frames.last_mut()
            {
                let Ok(ks) =
                    Self::decode_str_slice(self.src, lo, len, flags, &mut self.key_scratch)
                else {
                    return ((), SinkAction::Abort);
                };
                if key_index.contains_key(ks) {
                    match *dup_mode {
                        DuplicateMode::First => {
                            *cur_key = None;
                            return ((), SinkAction::SkipSubtree);
                        }
                        DuplicateMode::Refuse => {
                            deferred_errs.push_field(ks);
                            deferred_errs.push(
                                "duplicate_key",
                                format!("Duplicate key '{ks}'"),
                                ks,
                            );
                            deferred_errs.pop();
                            *cur_key = None;
                            return ((), SinkAction::SkipSubtree);
                        }
                        DuplicateMode::Last => {}
                    }
                }
                *cur_key = Some(ks.to_owned());
                return ((), SinkAction::Continue);
            }
            return ((), self.handle_struct_key(lo, len, flags));
        }

        ((), self.handle_scalar_value(lo, len, kind, flags))
    }

    fn on_open(
        &mut self,
        _regs: Self::Regs,
        _lo: u64,
        kind: NodeKind,
        _role: NodeRole,
    ) -> (Self::Regs, SinkAction) {
        // Already inside CaptureMode: push nested container.
        let enclosing_depth = self.frames.len().saturating_sub(1);
        if let Some(Frame::Capture { stack, .. }) = self.frames.last_mut() {
            if enclosing_depth + stack.len() > MAX_MODEL_DEPTH + 1 {
                self.pending_py_err = Some(crate::error::SturyLimitError::new_err(
                    "maximum validation nesting depth exceeded",
                ));
                return ((), SinkAction::Abort);
            }
            let cont = match kind {
                NodeKind::Array => CaptureContainer::Array(Vec::new()),
                _ => CaptureContainer::Object {
                    entries: Vec::new(),
                    pending_key: None,
                },
            };
            stack.push(cont);
            return ((), SinkAction::Continue);
        }

        // Enforce `MAX_MODEL_DEPTH` before pushing any new container frame (matching the
        // `TreeTape`/`CapturedVal` path's `ctx.depth > MAX_MODEL_DEPTH` check).
        if self.frames.len() > MAX_MODEL_DEPTH {
            self.pending_py_err = Some(crate::error::SturyLimitError::new_err(
                "maximum validation nesting depth exceeded",
            ));
            return ((), SinkAction::Abort);
        }

        // Check if parent struct frame requested CaptureMode for this opening container.
        if let Some(Frame::Struct { sid, cur_key, .. }) = self.frames.last_mut() {
            let pending = std::mem::replace(cur_key, PendingKey::None);
            match pending {
                PendingKey::AliasOnly { alias_group } => {
                    let cont = match kind {
                        NodeKind::Array => CaptureContainer::Array(Vec::new()),
                        _ => CaptureContainer::Object {
                            entries: Vec::new(),
                            pending_key: None,
                        },
                    };
                    self.frames.push(Frame::Capture {
                        target: CaptureTarget::AliasPrefix {
                            alias_group_idx: alias_group,
                            direct_field: None,
                        },
                        stack: vec![cont],
                    });
                    return ((), SinkAction::Continue);
                }
                PendingKey::Extra { key } => {
                    let cont = match kind {
                        NodeKind::Array => CaptureContainer::Array(Vec::new()),
                        _ => CaptureContainer::Object {
                            entries: Vec::new(),
                            pending_key: None,
                        },
                    };
                    self.frames.push(Frame::Capture {
                        target: CaptureTarget::Extra { key },
                        stack: vec![cont],
                    });
                    return ((), SinkAction::Continue);
                }
                PendingKey::Field {
                    field_idx,
                    priority,
                    alias_group,
                } => {
                    let sp = self.ctx.plan.struct_plan(*sid);
                    let fp = &sp.fields[field_idx];
                    let must_capture =
                        self.struct_field_must_capture(sp, fp, priority, alias_group);
                    if must_capture {
                        let cont = match kind {
                            NodeKind::Array => CaptureContainer::Array(Vec::new()),
                            _ => CaptureContainer::Object {
                                entries: Vec::new(),
                                pending_key: None,
                            },
                        };
                        let target = if let Some(ag_idx) = alias_group {
                            CaptureTarget::AliasPrefix {
                                alias_group_idx: ag_idx,
                                direct_field: Some((field_idx, priority)),
                            }
                        } else {
                            CaptureTarget::StructField {
                                field_idx,
                                priority,
                            }
                        };
                        self.frames.push(Frame::Capture {
                            target,
                            stack: vec![cont],
                        });
                        return ((), SinkAction::Continue);
                    }
                    // Restore `cur_key` so normal container opening below sees `Field`.
                    if let Some(Frame::Struct { cur_key, .. }) = self.frames.last_mut() {
                        *cur_key = PendingKey::Field {
                            field_idx,
                            priority,
                            alias_group: None,
                        };
                    }
                }
                PendingKey::None => {}
            }
        }

        if let Some(Frame::Dict {
            defer_last: true,
            cur_key,
            ..
        }) = self.frames.last_mut()
        {
            let key = cur_key.take().unwrap_or_default();
            let cont = match kind {
                NodeKind::Array => CaptureContainer::Array(Vec::new()),
                _ => CaptureContainer::Object {
                    entries: Vec::new(),
                    pending_key: None,
                },
            };
            self.frames.push(Frame::Capture {
                target: CaptureTarget::DictEntry { key },
                stack: vec![cont],
            });
            return ((), SinkAction::Continue);
        }

        let Some(node_id) = self.peek_expected_node() else {
            // Fixed-length tuple container overflow: increment `seen_len` before skipping.
            if let Some(Frame::List {
                seen_len,
                is_tuple: true,
                variadic: false,
                ..
            }) = self.frames.last_mut()
            {
                *seen_len += 1;
            }
            // Unexpected container: skip cleanly WITHOUT pushing a frame!
            return ((), SinkAction::SkipSubtree);
        };

        if self.needs_capture_for_node(node_id)
            || matches!(self.ctx.plan.node(node_id), PlanNode::Enum { .. })
        {
            let cont = match kind {
                NodeKind::Array => CaptureContainer::Array(Vec::new()),
                _ => CaptureContainer::Object {
                    entries: Vec::new(),
                    pending_key: None,
                },
            };
            let target = match self.frames.last_mut() {
                Some(Frame::Struct { cur_key, .. }) => {
                    match std::mem::replace(cur_key, PendingKey::None) {
                        PendingKey::Field {
                            field_idx,
                            priority,
                            ..
                        } => CaptureTarget::StructField {
                            field_idx,
                            priority,
                        },
                        // `AliasOnly` and `Extra` returned above, and `None` exited via
                        // `peek_expected_node() == None`.
                        PendingKey::None
                        | PendingKey::AliasOnly { .. }
                        | PendingKey::Extra { .. } => {
                            unreachable!("only PendingKey::Field reaches struct capture dispatch")
                        }
                    }
                }
                Some(Frame::Dict { cur_key, .. }) => CaptureTarget::DictEntry {
                    key: cur_key.take().unwrap_or_default(),
                },
                Some(Frame::List { .. }) => CaptureTarget::SeqElem,
                None => CaptureTarget::Node { node_id },
                Some(Frame::Capture { .. }) => {
                    unreachable!("Frame::Capture returned at top of on_open")
                }
            };
            self.frames.push(Frame::Capture {
                target,
                stack: vec![cont],
            });
            return ((), SinkAction::Continue);
        }

        let plan = self.ctx.plan;
        match (plan.node(node_id), kind) {
            (&PlanNode::Struct(sid), NodeKind::Object) => {
                let sp = plan.struct_plan(sid);
                let n = sp.fields.len();
                let is_refuse =
                    self.effective_dup_mode(sp.config.duplicate_keys) == DuplicateMode::Refuse;
                let all_keys_seen = is_refuse.then(HashSet::new);
                let alias_winners = if sp.alias_groups.is_empty() {
                    Vec::new()
                } else {
                    vec![None; sp.alias_groups.len()]
                };
                self.frames.push(Frame::Struct {
                    sid,
                    slots: (0..n).map(|_| None).collect(),
                    best_prio: vec![u8::MAX; n],
                    fields_set_lo: 0,
                    fields_set_ovf: None,
                    alias_winners,
                    all_keys_seen,
                    extra_dict: None,
                    cur_key: PendingKey::None,
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (PlanNode::List { item, constraints }, NodeKind::Array) => {
                self.frames.push(Frame::List {
                    item_node: *item,
                    items: Vec::new(),
                    seen_len: 0,
                    is_set: false,
                    is_frozenset: false,
                    is_tuple: false,
                    variadic: true,
                    tuple_items: Box::new([]),
                    constraints: constraints.clone(),
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (PlanNode::Set { item, constraints }, NodeKind::Array) => {
                self.frames.push(Frame::List {
                    item_node: *item,
                    items: Vec::new(),
                    seen_len: 0,
                    is_set: true,
                    is_frozenset: false,
                    is_tuple: false,
                    variadic: true,
                    tuple_items: Box::new([]),
                    constraints: constraints.clone(),
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (PlanNode::FrozenSet { item, constraints }, NodeKind::Array) => {
                self.frames.push(Frame::List {
                    item_node: *item,
                    items: Vec::new(),
                    seen_len: 0,
                    is_set: false,
                    is_frozenset: true,
                    is_tuple: false,
                    variadic: true,
                    tuple_items: Box::new([]),
                    constraints: constraints.clone(),
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (
                PlanNode::Tuple {
                    items,
                    variadic,
                    constraints,
                },
                NodeKind::Array,
            ) => {
                let first = items.first().copied().unwrap_or(0);
                self.frames.push(Frame::List {
                    item_node: first,
                    items: Vec::new(),
                    seen_len: 0,
                    is_set: false,
                    is_frozenset: false,
                    is_tuple: true,
                    variadic: *variadic,
                    tuple_items: items.clone(),
                    constraints: constraints.clone(),
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (
                PlanNode::Dict {
                    key,
                    value,
                    constraints,
                },
                NodeKind::Object,
            ) => {
                let dup_mode = self.enclosing_struct_plan().map_or_else(
                    || self.effective_dup_mode(plan.config.duplicate_keys),
                    |sp| self.effective_dup_mode(sp.config.duplicate_keys),
                );
                let defer_last = dup_mode == DuplicateMode::Last
                    && (plan.can_have_hooks(*key) || plan.can_have_hooks(*value));
                self.frames.push(Frame::Dict {
                    key_node: *key,
                    val_node: *value,
                    dup_mode,
                    defer_last,
                    entries: Vec::new(),
                    key_index: HashMap::new(),
                    cur_key: None,
                    constraints: constraints.clone(),
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            _ => {
                // Wrong container type: delegate to `deliver_value` so `Frame::Dict` validates
                // keys alongside value errors, `duplicate_keys="last"` can overwrite, and
                // wrong-type fields report the expected node's Pydantic error code rather than `missing`.
                let (err_code, err_msg) = wrong_container_error(plan, node_id);
                let preview = match kind {
                    NodeKind::Array => "[...]",
                    _ => "{...}",
                };
                let mut err_ec = ErrorCollector::new();
                err_ec.push(err_code, err_msg, preview);
                let act = self.deliver_value(self.ctx.py.None(), Some(err_ec));
                if act == SinkAction::Abort {
                    return ((), SinkAction::Abort);
                }
                ((), SinkAction::SkipSubtree)
            }
        }
    }

    fn on_close(
        &mut self,
        _regs: Self::Regs,
        _close_offset: u64,
        _kind: NodeKind,
    ) -> (Self::Regs, SinkAction) {
        let Some(frame) = self.frames.pop() else {
            return ((), SinkAction::Continue);
        };
        let py = self.ctx.py;
        match frame {
            Frame::Capture { target, mut stack } => {
                let closed = stack.pop();
                let val = match closed {
                    Some(CaptureContainer::Array(arr)) => CapturedVal::Array(arr),
                    Some(CaptureContainer::Object { entries, .. }) => CapturedVal::Object(entries),
                    None => CapturedVal::Null,
                };
                if let Some(parent) = stack.last_mut() {
                    match parent {
                        CaptureContainer::Array(arr) => arr.push(val),
                        CaptureContainer::Object {
                            entries,
                            pending_key,
                        } => {
                            if let Some(k) = pending_key.take() {
                                entries.push((k, val));
                            }
                        }
                    }
                    self.frames.push(Frame::Capture { target, stack });
                    ((), SinkAction::Continue)
                } else {
                    ((), self.finish_capture_frame(target, val))
                }
            }
            Frame::Struct {
                sid,
                mut slots,
                mut best_prio,
                mut fields_set_lo,
                mut fields_set_ovf,
                alias_winners,
                extra_dict,
                deferred_errs,
                ..
            } => {
                let plan = self.ctx.plan;
                let sp = plan.struct_plan(sid);
                let model_cls = sp
                    .class_id
                    .and_then(|cid| self.ctx.compiled.get().model_class(py, cid));
                let model_cls_b = model_cls.as_ref().map(|c| c.bind(py));

                // Collect errors in a frame-local collector so nested struct errors receive their
                // enclosing field/index prefix on `loc` (e.g. `("inner", "age")`).
                let mut frame_ec = ErrorCollector::new();
                frame_ec.extend_from(deferred_errs);

                let mut alias_extracted: Vec<Option<&CapturedVal>> = if alias_winners.is_empty() {
                    Vec::new()
                } else {
                    vec![None; sp.fields.len()]
                };
                if !alias_winners.is_empty() {
                    let eff_dup = self.effective_dup_mode(sp.config.duplicate_keys);
                    for (ag_idx, winner_opt) in alias_winners.iter().enumerate() {
                        let Some(winner) = winner_opt.as_deref() else {
                            continue;
                        };
                        let Some(grp) = sp.alias_groups.get(ag_idx) else {
                            continue;
                        };
                        for tgt in grp.targets.iter() {
                            let extracted = match winner.follow_alias_path(&tgt.rest, eff_dup) {
                                Ok(Some(ex)) => ex,
                                Ok(None) => continue,
                                Err(dup_k) => {
                                    frame_ec.push_at(
                                        vec![LocSegment::Field(
                                            sp.fields[tgt.field_idx as usize]
                                                .name
                                                .as_ref()
                                                .to_owned(),
                                        )],
                                        "duplicate_key",
                                        format!("Duplicate key '{dup_k}'"),
                                        &dup_k,
                                    );
                                    continue;
                                }
                            };
                            let fi = tgt.field_idx as usize;
                            let (accept, is_dup) =
                                accept_priority(eff_dup, tgt.priority, best_prio[fi]);
                            if is_dup {
                                frame_ec.push_at(
                                    vec![LocSegment::Field(sp.fields[fi].name.as_ref().to_owned())],
                                    "duplicate_key",
                                    format!("Duplicate key for field '{}'", sp.fields[fi].name),
                                    sp.fields[fi].name.as_ref(),
                                );
                            } else if accept {
                                slots[fi] = None;
                                alias_extracted[fi] = Some(extracted);
                                best_prio[fi] = tgt.priority;
                                set_bit(&mut fields_set_lo, &mut fields_set_ovf, fi);
                            }
                        }
                    }
                }

                let mut finalized: Vec<Option<Py<PyAny>>> =
                    (0..sp.fields.len()).map(|_| None).collect();
                for (fi, slot_opt) in slots.into_iter().enumerate() {
                    let alias_cap = alias_extracted.get(fi).copied().flatten();
                    let fp = &sp.fields[fi];
                    let owned_cap: CapturedVal;
                    let shared_cap: std::sync::Arc<CapturedVal>;
                    let deferred_cap: &CapturedVal = if let Some(c) = alias_cap {
                        c
                    } else {
                        match slot_opt {
                            Some(PendingSlot::Ready(v)) => {
                                finalized[fi] = Some(v);
                                continue;
                            }
                            Some(PendingSlot::DeferredWithErr { errs }) => {
                                frame_ec.push_field(&fp.name);
                                frame_ec.extend_prefixed(errs);
                                frame_ec.pop();
                                continue;
                            }
                            Some(PendingSlot::Deferred(cap)) => {
                                owned_cap = cap;
                                &owned_cap
                            }
                            Some(PendingSlot::DeferredShared(arc)) => {
                                shared_cap = arc;
                                &shared_cap
                            }
                            None => continue,
                        }
                    };
                    let prev_depth = self.ctx.depth;
                    self.ctx.depth = self.frames.len() + 1;
                    frame_ec.push_field(&fp.name);
                    let res = validate_deferred_field(
                        &mut self.ctx,
                        sid,
                        sp,
                        fp,
                        deferred_cap,
                        model_cls_b,
                        &mut frame_ec,
                    );
                    frame_ec.pop();
                    self.ctx.depth = prev_depth;
                    match res {
                        Ok(Some(vo)) => finalized[fi] = Some(vo.unbind()),
                        Ok(None) => {}
                        Err(e) => {
                            self.pending_py_err = Some(e);
                            return ((), SinkAction::Abort);
                        }
                    }
                }

                if let Err(e) = fill_struct_defaults(
                    &mut self.ctx,
                    sp,
                    &mut finalized,
                    Some((fields_set_lo, fields_set_ovf.as_deref())),
                    0,
                    &mut frame_ec,
                ) {
                    self.pending_py_err = Some(e);
                    return ((), SinkAction::Abort);
                }

                if !frame_ec.is_empty() {
                    return ((), self.deliver_value(py.None(), Some(frame_ec)));
                }
                let final_slots: Vec<Py<PyAny>> = finalized
                    .into_iter()
                    .map(|o| o.unwrap_or_else(|| py.None()))
                    .collect();
                match instantiate_struct(
                    &mut self.ctx,
                    sp,
                    final_slots,
                    fields_set_lo,
                    fields_set_ovf,
                    extra_dict,
                    &mut frame_ec,
                ) {
                    Ok(Some(inst)) if frame_ec.is_empty() => {
                        ((), self.deliver_value(inst.unbind(), None))
                    }
                    Ok(_) => ((), self.deliver_value(py.None(), Some(frame_ec))),
                    Err(e) => {
                        self.pending_py_err = Some(e);
                        ((), SinkAction::Abort)
                    }
                }
            }
            Frame::List {
                items,
                seen_len,
                is_set,
                is_frozenset,
                is_tuple,
                variadic,
                tuple_items,
                constraints,
                mut deferred_errs,
                ..
            } => {
                let actual_len = seen_len.max(items.len());
                let res: PyResult<(Py<PyAny>, usize)> = (|| {
                    if is_set {
                        let s = PySet::empty(py)?;
                        for it in items {
                            s.add(it)?;
                        }
                        let len = s.len();
                        Ok((s.into_any().unbind(), len))
                    } else if is_frozenset {
                        let fs = PyFrozenSet::new(py, &items)?;
                        let len = fs.len();
                        Ok((fs.into_any().unbind(), len))
                    } else if is_tuple {
                        let t = PyTuple::new(py, &items)?;
                        Ok((t.into_any().unbind(), actual_len))
                    } else {
                        let l = PyList::new(py, &items)?;
                        Ok((l.into_any().unbind(), actual_len))
                    }
                })();
                match res {
                    Ok((obj, check_len)) => {
                        if is_tuple && !variadic {
                            if actual_len != tuple_items.len() {
                                deferred_errs.push(
                                    "tuple_length",
                                    format!(
                                        "Tuple should have {} items, got {actual_len}",
                                        tuple_items.len(),
                                    ),
                                    "",
                                );
                            }
                        } else {
                            let eff_len = if deferred_errs.is_empty() {
                                check_len
                            } else {
                                actual_len
                            };
                            check_seq_constraints(&constraints, eff_len, "", &mut deferred_errs);
                        }
                        let errs = (!deferred_errs.is_empty()).then_some(deferred_errs);
                        ((), self.deliver_value(obj, errs))
                    }
                    Err(e) => {
                        self.pending_py_err = Some(e);
                        ((), SinkAction::Abort)
                    }
                }
            }
            Frame::Dict {
                key_node,
                val_node,
                entries,
                constraints,
                mut deferred_errs,
                ..
            } => {
                let d = PyDict::new(py);
                let seen_len = entries.len();
                let enclosing_sid = self.enclosing_struct_id();
                let eff_strict = enclosing_sid.map_or(self.cfg_strict, |sid| {
                    self.ctx.plan.struct_plan(sid).config.strict
                });
                let prev_active = self.ctx.active_struct;
                let prev_depth = self.ctx.depth;
                self.ctx.active_struct = enclosing_sid;
                self.ctx.depth = self.frames.len() + 1;
                for (k, val) in entries {
                    match val {
                        DictEntryValue::Ready(ko, vo) => {
                            if let Err(e) = d.set_item(ko, vo) {
                                self.ctx.active_struct = prev_active;
                                self.ctx.depth = prev_depth;
                                self.pending_py_err = Some(e);
                                return ((), SinkAction::Abort);
                            }
                        }
                        DictEntryValue::Error(e) => {
                            deferred_errs.push_field(&k);
                            deferred_errs.extend_prefixed(e);
                            deferred_errs.pop();
                        }
                        DictEntryValue::Deferred(cap) => {
                            let mut local_ec = ErrorCollector::new();
                            let kv = validate_captured_str_key(
                                &mut self.ctx,
                                key_node,
                                &k,
                                eff_strict,
                                &mut local_ec,
                            );
                            let vv = match kv {
                                Ok(ko) => validate_captured(
                                    &mut self.ctx,
                                    val_node,
                                    &cap,
                                    eff_strict,
                                    &mut local_ec,
                                )
                                .map(|vo| (ko, vo)),
                                Err(e) => Err(e),
                            };
                            match vv {
                                Ok((Some(ko), Some(vo))) if local_ec.is_empty() => {
                                    if let Err(e) = d.set_item(ko, vo) {
                                        self.ctx.active_struct = prev_active;
                                        self.ctx.depth = prev_depth;
                                        self.pending_py_err = Some(e);
                                        return ((), SinkAction::Abort);
                                    }
                                }
                                Err(e) => {
                                    self.ctx.active_struct = prev_active;
                                    self.ctx.depth = prev_depth;
                                    self.pending_py_err = Some(e);
                                    return ((), SinkAction::Abort);
                                }
                                _ => {
                                    deferred_errs.push_field(&k);
                                    deferred_errs.extend_prefixed(local_ec);
                                    deferred_errs.pop();
                                }
                            }
                        }
                    }
                }
                self.ctx.active_struct = prev_active;
                self.ctx.depth = prev_depth;
                let check_len = if deferred_errs.is_empty() {
                    d.len()
                } else {
                    seen_len
                };
                check_seq_constraints(&constraints, check_len, "", &mut deferred_errs);
                let errs = (!deferred_errs.is_empty()).then_some(deferred_errs);
                ((), self.deliver_value(d.into_any().unbind(), errs))
            }
        }
    }
}

/// Maps a mismatched opening container (`{` or `[`) against `node_id` to the exact Pydantic
/// error code and message emitted by `validators.rs`.
fn wrong_container_error(
    plan: &ModelPlan,
    node_id: PlanNodeId,
) -> (&'static str, Cow<'static, str>) {
    match plan.node(node_id) {
        PlanNode::None => ("none_required", Cow::Borrowed("Input should be None")),
        PlanNode::Bool { .. } => (
            "bool_type",
            Cow::Borrowed("Input should be a valid boolean"),
        ),
        PlanNode::Int { .. } => ("int_type", Cow::Borrowed("Input should be a valid integer")),
        PlanNode::Float { .. } => (
            "float_type",
            Cow::Borrowed("Input should be a valid number"),
        ),
        PlanNode::Str { .. } => (
            "string_type",
            Cow::Borrowed("Input should be a valid string"),
        ),
        PlanNode::Bytes { .. } => ("bytes_type", Cow::Borrowed("Input should be a valid bytes")),
        PlanNode::Decimal { .. } => (
            "decimal_type",
            Cow::Borrowed("Input should be a valid decimal"),
        ),
        PlanNode::Date { .. } => ("date_type", Cow::Borrowed("Input should be a valid date")),
        PlanNode::DateTime { .. } => (
            "datetime_type",
            Cow::Borrowed("Input should be a valid datetime"),
        ),
        PlanNode::Time { .. } => ("time_type", Cow::Borrowed("Input should be a valid time")),
        PlanNode::TimeDelta { .. } => (
            "time_delta_type",
            Cow::Borrowed("Input should be a valid timedelta"),
        ),
        PlanNode::Uuid { .. } => ("uuid_type", Cow::Borrowed("Input should be a valid UUID")),
        PlanNode::Path { .. } => ("path_type", Cow::Borrowed("Input should be a valid path")),
        PlanNode::Literal(_) => (
            "literal_error",
            Cow::Borrowed("Input does not match allowed literal values"),
        ),
        PlanNode::List { .. } => ("list_type", Cow::Borrowed("Input should be a valid list")),
        PlanNode::Set { .. } => ("set_type", Cow::Borrowed("Input should be a valid set")),
        PlanNode::FrozenSet { .. } => (
            "frozen_set_type",
            Cow::Borrowed("Input should be a valid frozenset"),
        ),
        PlanNode::Tuple { .. } => ("tuple_type", Cow::Borrowed("Input should be a valid tuple")),
        PlanNode::Dict { .. } => (
            "dict_type",
            Cow::Borrowed("Input should be a valid dictionary"),
        ),
        PlanNode::Struct(sid) => (
            "model_type",
            Cow::Owned(format!(
                "Input should be a valid object for {}",
                plan.struct_plan(*sid).name
            )),
        ),
        PlanNode::Any
        | PlanNode::Union(_)
        | PlanNode::DiscriminatedUnion { .. }
        | PlanNode::Enum { .. } => {
            unreachable!("captured before container dispatch in on_open")
        }
    }
}

/// Validates a single strict RFC 8259 JSON document directly into Python objects via the `DemandSink` JSON path.
pub fn validate_json_bytes(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    src: &[u8],
    dup_override: Option<DuplicateMode>,
) -> PyResult<Py<PyAny>> {
    let plan = compiled.get().plan();
    let mut sink = PyModelSink::new(src, py, compiled, plan, dup_override);
    let opts = ParseOptions::default();
    let parse_res = parse_with_options(src, &mut sink, opts);
    // Check `pending_py_err` STRICTLY BEFORE mapping `SinkAborted` to `SturySyntaxError`!
    if let Some(py_err) = sink.pending_py_err.take() {
        return Err(py_err);
    }
    if let Err(err) = parse_res {
        if err.kind == ParseErrorKind::SinkAborted {
            return Err(crate::error::SturySyntaxError::new_err(format!(
                "JSON decode aborted at byte {}: {:?}",
                err.offset, err.kind
            )));
        }
        return Err(crate::error::SturySyntaxError::new_err(format!(
            "invalid JSON at byte {}: {:?}",
            err.offset, err.kind
        )));
    }
    if !sink.ec.is_empty() {
        return Err(sink.ec.into_py_err(py, &plan.config.name));
    }
    Ok(sink.root_result.unwrap_or_else(|| py.None()))
}

/// Validates an NDJSON or RFC 7464 stream record-by-record using `rec[lo..]` offset base while
/// holding the caller's `Python<'py>` token directly (zero per-record `Python::attach` overhead).
pub fn validate_json_stream(
    py: Python<'_>,
    compiled: &Bound<'_, _CompiledModel>,
    src: &[u8],
    is_rfc7464: bool,
    dup_override: Option<DuplicateMode>,
) -> PyResult<Vec<Py<PyAny>>> {
    let plan = compiled.get().plan();
    let mut sink = PyModelSink::new(&[], py, compiled, plan, dup_override);
    let mut results = Vec::new();
    let sep = if is_rfc7464 { b'\x1e' } else { b'\n' };
    let mut pos = 0usize;
    let total = src.len();
    let mut rec_idx = 0usize;
    let opts = ParseOptions::default();

    while pos < total {
        // Check Python signals (Ctrl-C) periodically on large streams.
        if (rec_idx & 63) == 0 {
            py.check_signals()?;
        }
        let slice = &src[pos..];
        let next_sep = slice.iter().position(|&b| b == sep);
        let raw_rec = match next_sep {
            Some(off) => {
                pos += off + 1;
                &slice[..off]
            }
            None => {
                pos = total;
                slice
            }
        };
        let trimmed = raw_rec
            .iter()
            .position(|&b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'));
        let Some(lo) = trimmed else {
            continue;
        };
        let rec = &raw_rec[lo..];
        if rec.is_empty() {
            continue;
        }
        sink.reset_for_record(rec);
        let parse_res = parse_with_options(rec, &mut sink, opts);
        if let Some(py_err) = sink.pending_py_err.take() {
            return Err(py_err);
        }
        if let Err(err) = parse_res {
            return Err(crate::error::SturySyntaxError::new_err(format!(
                "invalid JSON at byte {}: {:?}",
                err.offset, err.kind
            )));
        }
        if !sink.ec.is_empty() {
            let ec = std::mem::take(&mut sink.ec);
            return Err(ec.into_py_err(py, &plan.config.name));
        }
        results.push(sink.root_result.take().unwrap_or_else(|| py.None()));
        rec_idx += 1;
    }
    Ok(results)
}
