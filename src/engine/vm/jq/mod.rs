//! Complete jq 1.8.2 value operations, path/slice/fact engines, formatters (`@text`..`@base32d`),
//! linear-time regex (`_match_impl`), and native builtins (`no_std + alloc`, zero `unsafe`).

#![forbid(unsafe_code)]

mod builtins;
mod convert;
mod facts;
mod format;
mod json_ser;
mod ops;
mod paths;
mod regex;

use alloc::string::String;
use alloc::vec::Vec;

use crate::host::CancelToken;
use crate::model::NodeKind as NK;
use crate::model::columnar::{VariantRef, decode_variant_framed};

use super::arena_kind;
use super::exec::unbox_primitive;
use super::store::VmStore;
use super::value::{ArenaSlotKind as ASK, ValueHandle as VH, ValueHandle, ValueTag as VT};

pub(crate) use builtins::{BuiltinEnv, BuiltinOutcome, eval_native_builtin_id};
pub(in crate::engine::vm) use builtins::{array_child_handles, flatten_array_into};
pub use convert::handle_to_scalar;
pub(crate) use convert::handle_to_scalar_checked;
pub(crate) use facts::{apply_with_facts, canonical_fact_name, eval_fact_step};
pub(crate) use format::eval_jq_format;
pub(crate) use json_ser::{
    NodeKey, NodeRef, UnpackedNode, format_json_short, unpack_node,
    write_handle_json_bytes_checked, write_handle_json_with_work,
};
pub use json_ser::{handle_to_json, write_handle_json_checked, write_handle_json_into};
pub use ops::jq_equal;
pub(crate) use ops::{
    cmp_jq_checked, deep_merge_objects_iter, eval_binop_dialect, eval_jq_binop, eval_neg_dialect,
};
pub(crate) use paths::{
    eval_delpaths, eval_getpath, eval_jq_index, eval_jq_slice, eval_setpath, resolve_set_array_idx,
};

pub(crate) const MAX_GENERATED_STR_BYTES: usize = 16 * 1024 * 1024;
pub(crate) const MAX_BUILTIN_WORK: usize = 4_000_000;
pub(in crate::engine::vm) const MAX_FLATTEN_ELEMS: usize = 1_000_000;

#[derive(Clone, Copy)]
pub(crate) struct EvalLimits<'a> {
    pub max_mem_bytes: usize,
    pub max_work: usize,
    pub cancel: Option<&'a dyn CancelToken>,
    pub work_used: Option<&'a core::cell::Cell<usize>>,
}

impl EvalLimits<'_> {
    #[cfg(test)]
    pub(crate) const UNBOUNDED: Self = Self {
        max_mem_bytes: 0,
        max_work: MAX_BUILTIN_WORK,
        cancel: None,
        work_used: None,
    };

    #[inline]
    pub(crate) fn check_work(&self, local: &mut usize, msg: &'static str) -> Result<(), String> {
        if let Some(cell) = self.work_used {
            let mut total = cell.get();
            let res = check_work(&mut total, self.max_work, self.cancel, msg);
            cell.set(total);
            *local = total;
            res
        } else {
            check_work(local, self.max_work, self.cancel, msg)
        }
    }

    #[inline]
    pub(crate) fn charge_work(&self, used: usize) {
        if let Some(cell) = self.work_used {
            cell.set(cell.get().saturating_add(used));
        }
    }

    #[inline]
    pub(crate) const fn str_limit(&self) -> usize {
        if self.max_mem_bytes == 0 || self.max_mem_bytes >= MAX_GENERATED_STR_BYTES {
            MAX_GENERATED_STR_BYTES
        } else {
            self.max_mem_bytes
        }
    }

    #[inline]
    pub(crate) const fn elem_limit(&self, elem_bytes: usize) -> usize {
        if self.max_mem_bytes == 0 {
            MAX_FLATTEN_ELEMS
        } else {
            let cap = self.max_mem_bytes / elem_bytes;
            if cap == 0 {
                1
            } else if cap < MAX_FLATTEN_ELEMS {
                cap
            } else {
                MAX_FLATTEN_ELEMS
            }
        }
    }

    #[inline]
    pub(crate) const fn avail_elems(&self, owned_bytes: usize, elem_bytes: usize) -> usize {
        let max = self.elem_limit(elem_bytes);
        if self.max_mem_bytes == 0 {
            return max;
        }
        let rem = self.max_mem_bytes.saturating_sub(owned_bytes) / elem_bytes;
        if rem < max { rem } else { max }
    }
}

#[inline]
pub(crate) fn err_val(h: VH, store: &VmStore<'_>, tail: &str) -> String {
    let (ty, short) = (type_name_of(h, store), format_json_short(h, store));
    if tail.is_empty() {
        alloc::format!("{ty} ({short})")
    } else {
        alloc::format!("{ty} ({short}) {tail}")
    }
}

#[inline]
fn err_bin(a: VH, b: VH, store: &VmStore<'_>, tail: &str) -> String {
    alloc::format!(
        "{} and {} {tail}",
        err_val(a, store, ""),
        err_val(b, store, "")
    )
}

#[inline]
fn check_work(
    work: &mut usize,
    limit: usize,
    cancel: Option<&dyn CancelToken>,
    msg: &'static str,
) -> Result<(), String> {
    *work = work.saturating_add(1);
    if *work > limit {
        return Err(String::from(msg));
    }
    if (*work & 255) == 0 && cancel.is_some_and(CancelToken::is_cancelled) {
        return Err(String::from("cancelled"));
    }
    Ok(())
}

/// Returns the jq `type` name of `h`.
#[must_use]
pub fn type_name_of(h: ValueHandle, store: &VmStore<'_>) -> &'static str {
    match h.tag() {
        VT::Null => "null",
        VT::Absent => "absent",
        VT::Bool => "boolean",
        VT::Int | VT::UInt | VT::Float | VT::Decimal64 | VT::ArenaDecimal128 | VT::ArenaBigInt => {
            "number"
        }
        VT::StrInline | VT::StrSpan | VT::Date32 | VT::Timestamp64 => "string",
        VT::BytesInline | VT::BytesSpan => "bytes",
        VT::ArenaArr => "array",
        VT::ArenaObj => "object",
        VT::Closure => "function",
        VT::Pattern => {
            if h.as_pattern()
                .is_some_and(|(k, _)| k == crate::ir::SqPatternKind::Peg as u8)
            {
                "grammar"
            } else {
                "pattern"
            }
        }
        VT::Annotated => type_name_of(store.unwrap_annotated(h), store),
        VT::TreeNode => h
            .as_tree_node()
            .and_then(|(tid, nidx)| store.tape_view(tid)?.nodes.get(nidx as usize)?.kind())
            .map_or("null", |k| match k {
                NK::Null => "null",
                NK::False | NK::True => "boolean",
                NK::Int | NK::Uint | NK::Float | NK::Number | NK::Decimal64 => "number",
                NK::Bytes => "bytes",
                NK::Array => "array",
                NK::Object => "object",
                _ => "string",
            }),
        VT::VariantRef => decode_variant_framed(store.str_bytes(&h))
            .and_then(|(m, v)| VariantRef::decode(m, v))
            .map_or("null", |v| match v {
                VariantRef::Null => "null",
                VariantRef::Bool(_) => "boolean",
                VariantRef::Binary(_) => "bytes",
                VariantRef::Array(_) => "array",
                VariantRef::Object(_) => "object",
                VariantRef::Str(_) | VariantRef::Date32(_) | VariantRef::Timestamp64 { .. } => {
                    "string"
                }
                _ => "number",
            }),
    }
}

/// Returns `true` if `h` is jq-truthy (anything other than `false`, `null`, or `absent`).
#[inline]
#[must_use]
pub(crate) fn is_truthy(mut h: ValueHandle, store: &VmStore<'_>) -> bool {
    if h.tag() == VT::Annotated {
        h = store.unwrap_annotated(h);
    }
    match h.tag() {
        VT::Null | VT::Absent => false,
        VT::Bool => h.as_bool().unwrap_or(false),
        VT::TreeNode => h
            .as_tree_node()
            .and_then(|(tid, nidx)| store.tape_view(tid)?.nodes.get(nidx as usize)?.kind())
            .is_some_and(|k| !matches!(k, NK::Null | NK::False)),
        _ => true,
    }
}

#[inline]
pub(crate) fn array_elements(h: VH, store: &VmStore<'_>) -> Option<Vec<VH>> {
    match arena_kind(h, store)? {
        ASK::Array(v) => Some(v.clone()),
        _ => None,
    }
}

#[inline]
pub(super) fn array_elements_shared(h: VH, store: &mut VmStore<'_>) -> Option<Vec<VH>> {
    let slot = h.arena_slot()?;
    let shared = store.arena.is_shared(slot);
    let elems = match &store.arena.slot(slot)?.kind {
        ASK::Array(v) => v.clone(),
        _ => return None,
    };
    if shared {
        elems.iter().for_each(|&e| store.mark_shared(e));
    }
    Some(elems)
}

#[inline]
pub(super) fn object_entries_shared(h: VH, store: &mut VmStore<'_>) -> Option<Vec<(VH, VH)>> {
    let slot = h.arena_slot()?;
    let shared = store.arena.is_shared(slot);
    let entries = match &store.arena.slot(slot)?.kind {
        ASK::Object(o) => o.entries.clone(),
        _ => return None,
    };
    if shared {
        entries.iter().for_each(|&(_, v)| store.mark_shared(v));
    }
    Some(entries)
}

/// Promotes any `TreeNode` or `VariantRef` container into owned `ValueArena` storage iteratively.
pub(crate) fn promote_container(h: VH, store: &mut VmStore<'_>) -> Result<VH, String> {
    let h = unbox_primitive(h, store);
    match h.tag() {
        VT::TreeNode => store.promote_tree_node_owned(h).map_err(String::from),
        VT::VariantRef => store.promote_variant_owned(h).map_err(String::from),
        _ => Ok(h),
    }
}
