//! Path 1: Zero-DOM `DemandSink` direct-to-Python decoder for JSON, NDJSON, and RFC 7464.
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
use super::plan::{ModelPlan, PlanNode, PlanNodeId, StructPlan, StructPlanId};
use super::spec::{DuplicateMode, ExtraMode, ValidatorKind};
use super::validators::{
    CapturedVal, ValCtx, absorb_validation_err, check_decimal_constraints, check_num_constraints,
    check_seq_constraints, check_str_constraints, decimal_from_text, fill_struct_defaults,
    float_to_exact_py_int, instantiate_struct, is_fatal_py_err, parse_date_py, parse_datetime_py,
    parse_path_py, parse_time_py, parse_timedelta_str, parse_uuid_py, run_validator_hooks, set_bit,
    validate_captured, validate_field_val_py_helper,
};

/// Pending slot value waiting for deferred finalization at `on_close` (required under
/// `duplicate_keys="last"` so overwritten keys never trigger spurious errors or double hooks).
enum PendingSlot {
    /// Already validated scalar/container PyObject with zero deferred errors or hooks.
    Ready(Py<PyAny>),
    /// Raw captured value awaiting validation/hooks at `on_close`.
    Deferred(CapturedVal),
    /// Fast-path direct scalar with deferred validation error location/details (cleared if overwritten).
    DeferredWithErr { errs: ErrorCollector },
}

enum CaptureTarget {
    /// Capture into a root/parent slot expecting validation against `node_id`.
    Node { node_id: PlanNodeId },
    /// Capture a struct field value (with deferred validation at struct `on_close`).
    StructField { field_idx: usize, priority: u8 },
    /// Capture an `AliasPath` prefix subtree (`alias_group_idx`), also optionally assigning `direct_field_idx`.
    AliasPrefix {
        alias_group_idx: u32,
        direct_field_idx: Option<usize>,
        priority: u8,
    },
    /// Capture an `extra="allow"` value under `key`.
    Extra { key: String },
    /// Capture a dict value under `key`.
    DictEntry { key: String },
    /// Capture a list/set/tuple element.
    SeqElem,
}

type DictEntrySlot = (
    String,
    Option<(Py<PyAny>, Py<PyAny>)>,
    Option<ErrorCollector>,
);

/// Active container frame for direct-to-slot streaming decode.
enum Frame {
    Struct {
        sid: StructPlanId,
        slots: Vec<Option<PendingSlot>>,
        best_prio: Vec<u8>,
        fields_set_lo: u64,
        fields_set_ovf: Option<Vec<u64>>,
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
        entries: Vec<DictEntrySlot>,
        key_index: HashMap<String, usize>,
        cur_key: Option<String>,
        constraints: super::spec::SeqConstraints,
        deferred_errs: ErrorCollector,
    },
    /// Capture frame accumulating a [`CapturedVal`] subtree under `SinkAction::Continue`.
    Capture {
        target: CaptureTarget,
        depth: usize,
        stack: Vec<CaptureContainer>,
        completed: Option<CapturedVal>,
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
        priority: u8,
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

    /// Checks whether decoding `node_id` as a streaming container requires `CaptureMode`.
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
        let Some(Frame::Capture {
            stack,
            completed,
            depth,
            ..
        }) = self.frames.last_mut()
        else {
            return SinkAction::Continue;
        };
        if let Some(top) = stack.last_mut() {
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
            SinkAction::Continue
        } else {
            *completed = Some(val);
            if *depth == 0 {
                // Finish scalar capture immediately.
                let frame = self.frames.pop().unwrap();
                self.finish_capture_frame(frame)
            } else {
                SinkAction::Continue
            }
        }
    }

    fn finish_capture_frame(&mut self, frame: Frame) -> SinkAction {
        let Frame::Capture {
            target, completed, ..
        } = frame
        else {
            return SinkAction::Continue;
        };
        let Some(cap) = completed else {
            return SinkAction::Continue;
        };
        let enclosing_sid = self.enclosing_struct_id();
        let eff_strict = enclosing_sid.map_or(self.cfg_strict, |sid| {
            self.ctx.plan.struct_plan(sid).config.strict
        });
        match target {
            CaptureTarget::Node { node_id } => {
                let prev_active = self.ctx.active_struct;
                self.ctx.active_struct = enclosing_sid;
                let mut local_ec = ErrorCollector::new();
                let res =
                    validate_captured(&mut self.ctx, node_id, &cap, eff_strict, &mut local_ec);
                self.ctx.active_struct = prev_active;
                match res {
                    Ok(Some(v)) if local_ec.is_empty() => {
                        return self.deliver_value(v.unbind(), None);
                    }
                    Ok(_) => {
                        self.ec.extend_from(local_ec);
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
                direct_field_idx,
                priority,
            } => {
                let dup_override = self.dup_override;
                if let Some(Frame::Struct {
                    sid,
                    slots,
                    best_prio,
                    fields_set_lo,
                    fields_set_ovf,
                    deferred_errs,
                    ..
                }) = self.frames.last_mut()
                {
                    let sp = self.ctx.plan.struct_plan(*sid);
                    let eff_dup = dup_override.unwrap_or(sp.config.duplicate_keys);
                    if let Some(fi) = direct_field_idx {
                        let accept = match eff_dup {
                            DuplicateMode::Last => priority <= best_prio[fi],
                            DuplicateMode::First => {
                                best_prio[fi] == u8::MAX || priority < best_prio[fi]
                            }
                            DuplicateMode::Refuse => {
                                if best_prio[fi] != u8::MAX && priority == best_prio[fi] {
                                    deferred_errs.push_at(
                                        vec![LocSegment::Field(
                                            sp.fields[fi].name.as_ref().to_owned(),
                                        )],
                                        "duplicate_key",
                                        format!("Duplicate key for field '{}'", sp.fields[fi].name),
                                        sp.fields[fi].name.as_ref(),
                                    );
                                    false
                                } else {
                                    priority <= best_prio[fi]
                                }
                            }
                        };
                        if accept {
                            slots[fi] = Some(PendingSlot::Deferred(cap.clone()));
                            best_prio[fi] = priority;
                            set_bit(fields_set_lo, fields_set_ovf, fi);
                        }
                    }
                    if let Some(grp) = sp.alias_groups.get(alias_group_idx as usize) {
                        for tgt in grp.targets.iter() {
                            let extracted = match cap.follow_alias_path(&tgt.rest, eff_dup) {
                                Ok(Some(ex)) => ex,
                                Ok(None) => continue,
                                Err(dup_k) => {
                                    deferred_errs.push_at(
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
                            let accept = match eff_dup {
                                DuplicateMode::Last => {
                                    best_prio[fi] == u8::MAX || tgt.priority <= best_prio[fi]
                                }
                                DuplicateMode::First => {
                                    best_prio[fi] == u8::MAX || tgt.priority < best_prio[fi]
                                }
                                DuplicateMode::Refuse => {
                                    if best_prio[fi] != u8::MAX && tgt.priority == best_prio[fi] {
                                        deferred_errs.push_at(
                                            vec![LocSegment::Field(
                                                sp.fields[fi].name.as_ref().to_owned(),
                                            )],
                                            "duplicate_key",
                                            format!(
                                                "Duplicate key for field '{}'",
                                                sp.fields[fi].name
                                            ),
                                            sp.fields[fi].name.as_ref(),
                                        );
                                        false
                                    } else {
                                        best_prio[fi] == u8::MAX || tgt.priority <= best_prio[fi]
                                    }
                                }
                            };
                            if accept {
                                slots[fi] = Some(PendingSlot::Deferred(extracted.clone()));
                                best_prio[fi] = tgt.priority;
                                set_bit(fields_set_lo, fields_set_ovf, fi);
                            }
                        }
                    }
                }
            }
            CaptureTarget::Extra { key } => {
                let py = self.ctx.py;
                let dup_override = self.dup_override;
                match cap.to_py(py) {
                    Ok(py_v) => {
                        if let Some(Frame::Struct {
                            sid, extra_dict, ..
                        }) = self.frames.last_mut()
                        {
                            let dup_mode = dup_override
                                .unwrap_or(self.ctx.plan.struct_plan(*sid).config.duplicate_keys);
                            let dict = extra_dict.get_or_insert_with(|| PyDict::new(py).unbind());
                            let db = dict.bind(py);
                            let should_set = match dup_mode {
                                DuplicateMode::First => !db.contains(key.as_str()).unwrap_or(false),
                                _ => true,
                            };
                            if should_set && let Err(e) = db.set_item(key.as_str(), py_v) {
                                self.pending_py_err = Some(e);
                                return SinkAction::Abort;
                            }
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
                    entries,
                    key_index,
                    deferred_errs,
                    ..
                }) = self.frames.last_mut()
                {
                    if let Some(&existing_idx) = key_index.get(&key) {
                        match *dup_mode {
                            DuplicateMode::First => return SinkAction::Continue,
                            DuplicateMode::Refuse => {
                                deferred_errs.push_field(&key);
                                deferred_errs.push(
                                    "duplicate_key",
                                    format!("Duplicate key '{key}'"),
                                    &key,
                                );
                                deferred_errs.pop();
                                return SinkAction::Continue;
                            }
                            DuplicateMode::Last => {
                                let (kn, vn) = (*key_node, *val_node);
                                let prev_active = self.ctx.active_struct;
                                self.ctx.active_struct = enclosing_sid;
                                let mut local_ec = ErrorCollector::new();
                                let kv = validate_captured(
                                    &mut self.ctx,
                                    kn,
                                    &CapturedVal::Str(key.clone()),
                                    eff_strict,
                                    &mut local_ec,
                                );
                                let vv = validate_captured(
                                    &mut self.ctx,
                                    vn,
                                    &cap,
                                    eff_strict,
                                    &mut local_ec,
                                );
                                self.ctx.active_struct = prev_active;
                                match (kv, vv) {
                                    (Ok(Some(ko)), Ok(Some(vo))) if local_ec.is_empty() => {
                                        entries[existing_idx] =
                                            (key, Some((ko.unbind(), vo.unbind())), None);
                                    }
                                    (Err(e), _) | (_, Err(e)) => {
                                        self.pending_py_err = Some(e);
                                        return SinkAction::Abort;
                                    }
                                    _ => {
                                        entries[existing_idx] = (key, None, Some(local_ec));
                                    }
                                }
                                return SinkAction::Continue;
                            }
                        }
                    }
                    let (kn, vn) = (*key_node, *val_node);
                    let prev_active = self.ctx.active_struct;
                    self.ctx.active_struct = enclosing_sid;
                    let mut local_ec = ErrorCollector::new();
                    let kv = validate_captured(
                        &mut self.ctx,
                        kn,
                        &CapturedVal::Str(key.clone()),
                        eff_strict,
                        &mut local_ec,
                    );
                    let vv = validate_captured(&mut self.ctx, vn, &cap, eff_strict, &mut local_ec);
                    self.ctx.active_struct = prev_active;
                    match (kv, vv) {
                        (Ok(Some(ko)), Ok(Some(vo))) if local_ec.is_empty() => {
                            let idx = entries.len();
                            entries.push((key.clone(), Some((ko.unbind(), vo.unbind())), None));
                            key_index.insert(key, idx);
                        }
                        (Err(e), _) | (_, Err(e)) => {
                            self.pending_py_err = Some(e);
                            return SinkAction::Abort;
                        }
                        _ => {
                            let idx = entries.len();
                            entries.push((key.clone(), None, Some(local_ec)));
                            key_index.insert(key, idx);
                        }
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
                    self.ctx.active_struct = enclosing_sid;
                    let mut local_ec = ErrorCollector::new();
                    let res =
                        validate_captured(&mut self.ctx, expected, &cap, eff_strict, &mut local_ec);
                    self.ctx.active_struct = prev_active;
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
                let kn = *key_node;
                if let Some(k) = cur_key.take() {
                    let existing = key_index.get(&k).copied();
                    if let Some(existing_idx) = existing {
                        match *dup_mode {
                            DuplicateMode::First => return SinkAction::Continue,
                            DuplicateMode::Refuse => {
                                deferred_errs.push_field(&k);
                                deferred_errs.push(
                                    "duplicate_key",
                                    format!("Duplicate key '{k}'"),
                                    &k,
                                );
                                deferred_errs.pop();
                                return SinkAction::Continue;
                            }
                            DuplicateMode::Last => {
                                let prev_active = self.ctx.active_struct;
                                self.ctx.active_struct = enclosing_sid;
                                let mut k_ec = ErrorCollector::new();
                                let k_res = validate_captured(
                                    &mut self.ctx,
                                    kn,
                                    &CapturedVal::Str(k.clone()),
                                    eff_strict,
                                    &mut k_ec,
                                );
                                self.ctx.active_struct = prev_active;
                                match k_res {
                                    Ok(Some(ko)) if k_ec.is_empty() => {
                                        if let Some(e) = errs
                                            && !e.is_empty()
                                        {
                                            entries[existing_idx] = (k, None, Some(e));
                                        } else {
                                            entries[existing_idx] =
                                                (k, Some((ko.unbind(), val)), None);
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
                                        entries[existing_idx] = (k, None, Some(k_ec));
                                    }
                                }
                                return SinkAction::Continue;
                            }
                        }
                    }
                    let prev_active = self.ctx.active_struct;
                    self.ctx.active_struct = enclosing_sid;
                    let mut k_ec = ErrorCollector::new();
                    let k_res = validate_captured(
                        &mut self.ctx,
                        kn,
                        &CapturedVal::Str(k.clone()),
                        eff_strict,
                        &mut k_ec,
                    );
                    self.ctx.active_struct = prev_active;
                    match k_res {
                        Ok(Some(ko)) if k_ec.is_empty() => {
                            let idx = entries.len();
                            if let Some(e) = errs
                                && !e.is_empty()
                            {
                                entries.push((k.clone(), None, Some(e)));
                            } else {
                                entries.push((k.clone(), Some((ko.unbind(), val)), None));
                            }
                            key_index.insert(k, idx);
                        }
                        Err(e) => {
                            self.pending_py_err = Some(e);
                            return SinkAction::Abort;
                        }
                        _ => {
                            if let Some(e) = errs {
                                k_ec.extend_from(e);
                            }
                            let idx = entries.len();
                            entries.push((k.clone(), None, Some(k_ec)));
                            key_index.insert(k, idx);
                        }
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

    fn deliver_struct_errs(&mut self, frame_ec: ErrorCollector) {
        match self.frames.last_mut() {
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
                    slots[field_idx] = Some(PendingSlot::DeferredWithErr { errs: frame_ec });
                    best_prio[field_idx] = priority;
                    set_bit(fields_set_lo, fields_set_ovf, field_idx);
                } else {
                    self.ec.extend_from(frame_ec);
                }
            }
            Some(Frame::List {
                seen_len,
                deferred_errs,
                ..
            }) => {
                let pos = *seen_len;
                *seen_len += 1;
                deferred_errs.push_index(pos);
                deferred_errs.extend_prefixed(frame_ec);
                deferred_errs.pop();
            }
            Some(Frame::Dict {
                dup_mode,
                entries,
                key_index,
                cur_key,
                deferred_errs,
                ..
            }) => {
                if let Some(k) = cur_key.take() {
                    if let Some(&existing_idx) = key_index.get(&k) {
                        match *dup_mode {
                            DuplicateMode::First => {}
                            DuplicateMode::Refuse => {
                                deferred_errs.push_field(&k);
                                deferred_errs.push(
                                    "duplicate_key",
                                    format!("Duplicate key '{k}'"),
                                    &k,
                                );
                                deferred_errs.pop();
                            }
                            DuplicateMode::Last => {
                                entries[existing_idx] = (k, None, Some(frame_ec));
                            }
                        }
                    } else {
                        let idx = entries.len();
                        entries.push((k.clone(), None, Some(frame_ec)));
                        key_index.insert(k, idx);
                    }
                } else {
                    deferred_errs.extend_from(frame_ec);
                }
            }
            _ => {
                self.ec.extend_from(frame_ec);
            }
        }
    }

    fn handle_struct_key(&mut self, lo: u64, len: u32, flags: u16) -> SinkAction {
        let key_res = Self::decode_str_slice(self.src, lo, len, flags, &mut self.key_scratch);
        let Ok(key_str) = key_res else {
            return SinkAction::Abort;
        };
        let key_owned = key_str.to_owned();

        let dup_override = self.dup_override;
        let Some(Frame::Struct {
            sid,
            best_prio,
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
            && !all_seen.insert(key_owned.as_str().into())
        {
            let loc_name = kt
                .lookup(key_owned.as_bytes())
                .filter(|km| km.has_direct_field())
                .map(|km| sp.fields[km.field_idx as usize].name.as_ref().to_owned())
                .unwrap_or_else(|| key_owned.clone());
            deferred_errs.push_at(
                vec![LocSegment::Field(loc_name)],
                "duplicate_key",
                format!("Duplicate key '{key_owned}'"),
                &key_owned,
            );
            *cur_key = PendingKey::None;
            return SinkAction::SkipSubtree;
        }

        if let Some(km) = kt.lookup(key_owned.as_bytes()) {
            if km.is_alias_path_prefix {
                // Capture prefix subtree via `SinkAction::Continue` so nested AliasPath targets
                // extract cleanly without double-parsing sibling fields.
                let direct_fi = km.has_direct_field().then_some(km.field_idx as usize);
                *cur_key = if let Some(fi) = direct_fi {
                    PendingKey::Field {
                        field_idx: fi,
                        priority: km.priority,
                        alias_group: Some(km.alias_group_idx),
                    }
                } else {
                    PendingKey::AliasOnly {
                        alias_group: km.alias_group_idx,
                        priority: km.priority,
                    }
                };
                return SinkAction::Continue;
            }
            if km.has_direct_field() {
                let fi = km.field_idx as usize;
                let fp = &sp.fields[fi];
                let accept = match eff_dup {
                    DuplicateMode::Last => km.priority <= best_prio[fi],
                    DuplicateMode::First => best_prio[fi] == u8::MAX || km.priority < best_prio[fi],
                    DuplicateMode::Refuse => {
                        if best_prio[fi] != u8::MAX && km.priority == best_prio[fi] {
                            deferred_errs.push_at(
                                vec![LocSegment::Field(fp.name.as_ref().to_owned())],
                                "duplicate_key",
                                format!("Duplicate key '{key_owned}'"),
                                &key_owned,
                            );
                            false
                        } else {
                            km.priority <= best_prio[fi]
                        }
                    }
                };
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
                    vec![LocSegment::Field(key_owned.clone())],
                    "extra_forbidden",
                    "Extra inputs are not permitted",
                    &key_owned,
                );
                *cur_key = PendingKey::None;
                SinkAction::SkipSubtree
            }
            ExtraMode::Allow => {
                if eff_dup == DuplicateMode::First
                    && let Some(ed) = extra_dict.as_ref()
                    && ed
                        .bind(self.ctx.py)
                        .contains(key_owned.as_str())
                        .unwrap_or(false)
                {
                    *cur_key = PendingKey::None;
                    return SinkAction::SkipSubtree;
                }
                *cur_key = PendingKey::Extra { key: key_owned };
                SinkAction::Continue
            }
        }
    }

    fn handle_scalar_value(&mut self, lo: u64, len: u32, kind: NodeKind, flags: u16) -> SinkAction {
        // Check if parent wants CaptureMode for this single scalar value.
        if let Some(Frame::Struct { sid, cur_key, .. }) = self.frames.last() {
            match cur_key {
                PendingKey::AliasOnly {
                    alias_group,
                    priority,
                } => {
                    let (ag, pr) = (*alias_group, *priority);
                    if let Some(Frame::Struct { cur_key, .. }) = self.frames.last_mut() {
                        *cur_key = PendingKey::None;
                    }
                    let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                        return SinkAction::Abort;
                    };
                    let target = CaptureTarget::AliasPrefix {
                        alias_group_idx: ag,
                        direct_field_idx: None,
                        priority: pr,
                    };
                    let frame = Frame::Capture {
                        target,
                        depth: 0,
                        stack: Vec::new(),
                        completed: Some(cap),
                    };
                    return self.finish_capture_frame(frame);
                }
                PendingKey::Field {
                    field_idx,
                    priority,
                    alias_group,
                } => {
                    let (fi, pr, ag) = (*field_idx, *priority, *alias_group);
                    let sp = self.ctx.plan.struct_plan(*sid);
                    let fp = &sp.fields[fi];
                    let must_capture =
                        ag.is_some() || fp.has_validators || self.needs_capture_for_node(fp.node);
                    if must_capture {
                        if let Some(Frame::Struct { cur_key, .. }) = self.frames.last_mut() {
                            *cur_key = PendingKey::None;
                        }
                        let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                            return SinkAction::Abort;
                        };
                        let target = if let Some(ag_idx) = ag {
                            CaptureTarget::AliasPrefix {
                                alias_group_idx: ag_idx,
                                direct_field_idx: Some(fi),
                                priority: pr,
                            }
                        } else {
                            CaptureTarget::StructField {
                                field_idx: fi,
                                priority: pr,
                            }
                        };
                        let frame = Frame::Capture {
                            target,
                            depth: 0,
                            stack: Vec::new(),
                            completed: Some(cap),
                        };
                        return self.finish_capture_frame(frame);
                    }
                }
                PendingKey::Extra { key } => {
                    let k = key.clone();
                    if let Some(Frame::Struct { cur_key, .. }) = self.frames.last_mut() {
                        *cur_key = PendingKey::None;
                    }
                    let Ok(cap) = self.scalar_to_captured(lo, len, kind, flags) else {
                        return SinkAction::Abort;
                    };
                    let frame = Frame::Capture {
                        target: CaptureTarget::Extra { key: k },
                        depth: 0,
                        stack: Vec::new(),
                        completed: Some(cap),
                    };
                    return self.finish_capture_frame(frame);
                }
                PendingKey::None => return SinkAction::Continue,
            }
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
            self.ctx.active_struct = enclosing_sid;
            let mut local_ec = ErrorCollector::new();
            let res =
                validate_captured(&mut self.ctx, node_id, &cap, eff_cfg_strict, &mut local_ec);
            self.ctx.active_struct = prev_active;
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
        let node = self.ctx.plan.node(node_id).clone();
        let val_res: PyResult<Py<PyAny>> = match (node, kind) {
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
                let is_strict = self.ctx.is_strict(strict, eff_cfg_strict);
                let parsed: PyResult<Option<Py<PyAny>>> =
                    if (flags & node_flags::HAS_FRAC_OR_EXP) == 0 {
                        if (flags & node_flags::INT_FAST) != 0 {
                            Ok(txt.parse::<i64>().ok().and_then(|n| {
                                n.into_pyobject(py).ok().map(|o| o.into_any().unbind())
                            }))
                        } else {
                            py.get_type::<PyInt>()
                                .call1((txt,))
                                .ok()
                                .map(|o| Ok(o.into_any().unbind()))
                                .transpose()
                        }
                    } else if !is_strict && let Ok(f) = txt.parse::<f64>() {
                        Ok(float_to_exact_py_int(py, f).map(Bound::unbind))
                    } else {
                        Ok(None)
                    };
                match parsed {
                    Err(e) => Err(e),
                    Ok(Some(v)) => {
                        if (constraints.gt.is_some()
                            || constraints.ge.is_some()
                            || constraints.lt.is_some()
                            || constraints.le.is_some()
                            || constraints.multiple_of.is_some())
                            && let Ok(f) = txt.parse::<f64>()
                        {
                            check_num_constraints(&constraints, f, txt, &mut local_ec);
                        }
                        Ok(v)
                    }
                    Ok(None) => {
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
                            check_num_constraints(&constraints, f, txt, &mut local_ec);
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
                            &constraints,
                            max_digits,
                            decimal_places,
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
                    self.ctx.plan,
                    &constraints,
                    s,
                    eff_strip,
                    &mut self.ctx.scratch,
                    &mut local_ec,
                );
                Ok(PyString::new(py, &cleaned).into_any().unbind())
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
                self.ctx.active_struct = enclosing_sid;
                let res =
                    validate_captured(&mut self.ctx, node_id, &cap, eff_cfg_strict, &mut local_ec);
                self.ctx.active_struct = prev_active;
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
        if let Some(Frame::Capture { stack, depth, .. }) = self.frames.last_mut() {
            let cont = match kind {
                NodeKind::Array => CaptureContainer::Array(Vec::new()),
                _ => CaptureContainer::Object {
                    entries: Vec::new(),
                    pending_key: None,
                },
            };
            stack.push(cont);
            *depth += 1;
            return ((), SinkAction::Continue);
        }

        // Check if parent struct frame requested CaptureMode for this opening container.
        if let Some(Frame::Struct { sid, cur_key, .. }) = self.frames.last_mut() {
            let pending = std::mem::replace(cur_key, PendingKey::None);
            match pending {
                PendingKey::AliasOnly {
                    alias_group,
                    priority,
                } => {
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
                            direct_field_idx: None,
                            priority,
                        },
                        depth: 1,
                        stack: vec![cont],
                        completed: None,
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
                        depth: 1,
                        stack: vec![cont],
                        completed: None,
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
                    let must_capture = alias_group.is_some()
                        || fp.has_validators
                        || self.needs_capture_for_node(fp.node);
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
                                direct_field_idx: Some(field_idx),
                                priority,
                            }
                        } else {
                            CaptureTarget::StructField {
                                field_idx,
                                priority,
                            }
                        };
                        self.frames.push(Frame::Capture {
                            target,
                            depth: 1,
                            stack: vec![cont],
                            completed: None,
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

        if self.needs_capture_for_node(node_id) {
            let cont = match kind {
                NodeKind::Array => CaptureContainer::Array(Vec::new()),
                _ => CaptureContainer::Object {
                    entries: Vec::new(),
                    pending_key: None,
                },
            };
            let target = match self.frames.last() {
                None => CaptureTarget::Node { node_id },
                Some(Frame::Dict { cur_key, .. }) => CaptureTarget::DictEntry {
                    key: cur_key.clone().unwrap_or_default(),
                },
                Some(Frame::List { .. }) => CaptureTarget::SeqElem,
                _ => CaptureTarget::Node { node_id },
            };
            // Clear parent's pending key so it isn't reused.
            if let Some(Frame::Dict { cur_key, .. }) = self.frames.last_mut() {
                *cur_key = None;
            }
            self.frames.push(Frame::Capture {
                target,
                depth: 1,
                stack: vec![cont],
                completed: None,
            });
            return ((), SinkAction::Continue);
        }

        let node = self.ctx.plan.node(node_id).clone();
        match (node, kind) {
            (PlanNode::Struct(sid), NodeKind::Object) => {
                let sp = self.ctx.plan.struct_plan(sid);
                let n = sp.fields.len();
                let is_refuse =
                    self.effective_dup_mode(sp.config.duplicate_keys) == DuplicateMode::Refuse;
                let all_keys_seen = is_refuse.then(HashSet::new);
                self.frames.push(Frame::Struct {
                    sid,
                    slots: (0..n).map(|_| None).collect(),
                    best_prio: vec![u8::MAX; n],
                    fields_set_lo: 0,
                    fields_set_ovf: None,
                    all_keys_seen,
                    extra_dict: None,
                    cur_key: PendingKey::None,
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (PlanNode::List { item, constraints }, NodeKind::Array) => {
                self.frames.push(Frame::List {
                    item_node: item,
                    items: Vec::new(),
                    seen_len: 0,
                    is_set: false,
                    is_frozenset: false,
                    is_tuple: false,
                    variadic: true,
                    tuple_items: Box::new([]),
                    constraints,
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (PlanNode::Set { item, constraints }, NodeKind::Array) => {
                self.frames.push(Frame::List {
                    item_node: item,
                    items: Vec::new(),
                    seen_len: 0,
                    is_set: true,
                    is_frozenset: false,
                    is_tuple: false,
                    variadic: true,
                    tuple_items: Box::new([]),
                    constraints,
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            (PlanNode::FrozenSet { item, constraints }, NodeKind::Array) => {
                self.frames.push(Frame::List {
                    item_node: item,
                    items: Vec::new(),
                    seen_len: 0,
                    is_set: false,
                    is_frozenset: true,
                    is_tuple: false,
                    variadic: true,
                    tuple_items: Box::new([]),
                    constraints,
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
                    variadic,
                    tuple_items: items,
                    constraints,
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
                    || self.effective_dup_mode(self.ctx.plan.config.duplicate_keys),
                    |sp| self.effective_dup_mode(sp.config.duplicate_keys),
                );
                self.frames.push(Frame::Dict {
                    key_node: key,
                    val_node: value,
                    dup_mode,
                    entries: Vec::new(),
                    key_index: HashMap::new(),
                    cur_key: None,
                    constraints,
                    deferred_errs: ErrorCollector::new(),
                });
                ((), SinkAction::Continue)
            }
            _ => {
                // Wrong container type: store deferred error on the parent struct slot (so
                // `duplicate_keys="last"` can overwrite `{"x": [1, 2], "x": 42}` and wrong-type
                // fields report `type_error` rather than spurious `missing`), and return
                // `SkipSubtree` WITHOUT pushing a frame!
                let expected_msg = match kind {
                    NodeKind::Array => "Unexpected array value",
                    _ => "Unexpected object value",
                };
                match self.frames.last_mut() {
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
                            let mut err_ec = ErrorCollector::new();
                            err_ec.push("type_error", expected_msg, "");
                            slots[field_idx] = Some(PendingSlot::DeferredWithErr { errs: err_ec });
                            best_prio[field_idx] = priority;
                            set_bit(fields_set_lo, fields_set_ovf, field_idx);
                        } else {
                            self.ec.push("type_error", expected_msg, "");
                        }
                    }
                    Some(Frame::List {
                        seen_len,
                        deferred_errs,
                        ..
                    }) => {
                        let pos = *seen_len;
                        *seen_len += 1;
                        deferred_errs.push_index(pos);
                        deferred_errs.push("type_error", expected_msg, "");
                        deferred_errs.pop();
                    }
                    Some(Frame::Dict {
                        dup_mode,
                        entries,
                        key_index,
                        cur_key,
                        deferred_errs,
                        ..
                    }) => {
                        if let Some(k) = cur_key.take() {
                            let mut err_ec = ErrorCollector::new();
                            err_ec.push("type_error", expected_msg, "");
                            if let Some(&existing_idx) = key_index.get(&k) {
                                match *dup_mode {
                                    DuplicateMode::First => {}
                                    DuplicateMode::Refuse => {
                                        deferred_errs.push_field(&k);
                                        deferred_errs.push(
                                            "duplicate_key",
                                            format!("Duplicate key '{k}'"),
                                            &k,
                                        );
                                        deferred_errs.pop();
                                    }
                                    DuplicateMode::Last => {
                                        entries[existing_idx] = (k, None, Some(err_ec));
                                    }
                                }
                            } else {
                                let idx = entries.len();
                                entries.push((k.clone(), None, Some(err_ec)));
                                key_index.insert(k, idx);
                            }
                        } else {
                            deferred_errs.push("type_error", expected_msg, "");
                        }
                    }
                    _ => {
                        self.ec.push("type_error", expected_msg, "");
                    }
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
            Frame::Capture {
                target,
                mut depth,
                mut stack,
                mut completed,
            } => {
                let closed = stack.pop();
                depth = depth.saturating_sub(1);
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
                    self.frames.push(Frame::Capture {
                        target,
                        depth,
                        stack,
                        completed,
                    });
                    ((), SinkAction::Continue)
                } else {
                    completed = Some(val);
                    let act = self.finish_capture_frame(Frame::Capture {
                        target,
                        depth: 0,
                        stack,
                        completed,
                    });
                    ((), act)
                }
            }
            Frame::Struct {
                sid,
                slots,
                fields_set_lo,
                fields_set_ovf,
                extra_dict,
                deferred_errs,
                ..
            } => {
                let sp = self.ctx.plan.struct_plan(sid).clone();
                let model_cls = sp
                    .class_id
                    .and_then(|cid| self.ctx.compiled.get().model_class(py, cid));
                let model_cls_b = model_cls.as_ref().map(|c| c.bind(py));

                // Collect errors in a frame-local collector so nested struct errors receive their
                // enclosing field/index prefix on `loc` (e.g. `("inner", "age")`).
                let mut frame_ec = ErrorCollector::new();
                frame_ec.extend_from(deferred_errs);

                let mut finalized: Vec<Option<Py<PyAny>>> =
                    (0..sp.fields.len()).map(|_| None).collect();
                for (fi, slot_opt) in slots.into_iter().enumerate() {
                    let Some(slot) = slot_opt else {
                        continue;
                    };
                    let fp = &sp.fields[fi];
                    match slot {
                        PendingSlot::Ready(v) => finalized[fi] = Some(v),
                        PendingSlot::DeferredWithErr { errs } => {
                            frame_ec.push_field(&fp.name);
                            frame_ec.extend_prefixed(errs);
                            frame_ec.pop();
                        }
                        PendingSlot::Deferred(cap) => {
                            frame_ec.push_field(&fp.name);
                            let res = if fp.has_pre_or_wrap_validator {
                                let prev_active = self.ctx.active_struct;
                                self.ctx.active_struct = Some(sid);
                                let out = match cap.to_py(py) {
                                    Ok(py_v) => validate_field_val_py_helper(
                                        &mut self.ctx,
                                        &sp,
                                        fp,
                                        &py_v,
                                        model_cls_b,
                                        &mut frame_ec,
                                    ),
                                    Err(e) => Err(e),
                                };
                                self.ctx.active_struct = prev_active;
                                out
                            } else {
                                let prev_active = self.ctx.active_struct;
                                self.ctx.active_struct = Some(sid);
                                let errs_before = frame_ec.error_count();
                                let inner_res = validate_captured(
                                    &mut self.ctx,
                                    fp.node,
                                    &cap,
                                    sp.config.strict,
                                    &mut frame_ec,
                                );
                                self.ctx.active_struct = prev_active;
                                match inner_res {
                                    Ok(Some(v))
                                        if fp.has_validators
                                            && frame_ec.error_count() == errs_before =>
                                    {
                                        match run_validator_hooks(
                                            py,
                                            self.ctx.compiled,
                                            &fp.validators,
                                            ValidatorKind::After,
                                            v,
                                            model_cls_b,
                                        ) {
                                            Ok(after_v) => Ok(Some(after_v)),
                                            Err(e) if is_fatal_py_err(py, &e) => Err(e),
                                            Err(e)
                                                if absorb_validation_err(py, &e, &mut frame_ec) =>
                                            {
                                                Ok(None)
                                            }
                                            Err(e) => {
                                                let msg = e
                                                    .value(py)
                                                    .str()
                                                    .map(|s| s.to_string())
                                                    .unwrap_or_default();
                                                frame_ec.push("value_error", msg, &cap.preview());
                                                Ok(None)
                                            }
                                        }
                                    }
                                    other => other,
                                }
                            };
                            frame_ec.pop();
                            match res {
                                Ok(Some(vo)) => finalized[fi] = Some(vo.unbind()),
                                Ok(None) => {}
                                Err(e) => {
                                    self.pending_py_err = Some(e);
                                    return ((), SinkAction::Abort);
                                }
                            }
                        }
                    }
                }

                if let Err(e) = fill_struct_defaults(
                    &mut self.ctx,
                    &sp,
                    &mut finalized,
                    Some((fields_set_lo, fields_set_ovf.as_deref())),
                    &mut frame_ec,
                ) {
                    self.pending_py_err = Some(e);
                    return ((), SinkAction::Abort);
                }

                if !frame_ec.is_empty() {
                    self.deliver_struct_errs(frame_ec);
                    return ((), SinkAction::Continue);
                }
                let final_slots: Vec<Py<PyAny>> = finalized
                    .into_iter()
                    .map(|o| o.unwrap_or_else(|| py.None()))
                    .collect();
                match instantiate_struct(
                    &mut self.ctx,
                    &sp,
                    final_slots,
                    fields_set_lo,
                    fields_set_ovf,
                    extra_dict,
                    &mut frame_ec,
                ) {
                    Ok(Some(inst)) if frame_ec.is_empty() => {
                        return ((), self.deliver_value(inst.unbind(), None));
                    }
                    Ok(_) => {
                        self.deliver_struct_errs(frame_ec);
                    }
                    Err(e) => {
                        self.pending_py_err = Some(e);
                        return ((), SinkAction::Abort);
                    }
                }
                ((), SinkAction::Continue)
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
                        if is_tuple && !variadic && actual_len != tuple_items.len() {
                            deferred_errs.push(
                                "tuple_length",
                                format!(
                                    "Tuple should have {} items, got {actual_len}",
                                    tuple_items.len(),
                                ),
                                "",
                            );
                        } else {
                            check_seq_constraints(&constraints, check_len, "", &mut deferred_errs);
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
                entries,
                constraints,
                mut deferred_errs,
                ..
            } => {
                let d = PyDict::new(py);
                for (k, pair, err_opt) in entries {
                    if let Some(e) = err_opt {
                        deferred_errs.push_field(&k);
                        deferred_errs.extend_prefixed(e);
                        deferred_errs.pop();
                    }
                    if let Some((ko, vo)) = pair
                        && let Err(e) = d.set_item(ko, vo)
                    {
                        self.pending_py_err = Some(e);
                        return ((), SinkAction::Abort);
                    }
                }
                check_seq_constraints(&constraints, d.len(), "", &mut deferred_errs);
                let errs = (!deferred_errs.is_empty()).then_some(deferred_errs);
                ((), self.deliver_value(d.into_any().unbind(), errs))
            }
        }
    }
}

/// Validates a single strict RFC 8259 JSON document directly into Python objects via Path 1.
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
