//! Type/shape validation, casts, date-part extraction, object patching/pruning, markup traversal,
//! and source location provenance helpers for `EvalDialect::Sq`.

use alloc::string::String;
use alloc::{vec, vec::Vec};

use crate::engine::stdlib::{
    extract_date_part, extract_date_part_from_parts, parse_iso_date32, parse_iso_timestamp_us,
    ticks_to_us,
};
use crate::ir::{Op, SqPrimType, SqSpecs, SqTypeSpec};
use crate::model::columnar::TimeUnit;
use crate::model::datetime::valid_iso_time;
use crate::model::{NodeKind as NK, SPAN_OFFSET_MASK, node_flags, offset_to_line_col};

use super::super::jq::{EvalLimits, type_name_of};
use super::super::jq_exec::JqRuntimeHooks;
use super::super::store::{MAX_JSON_DEPTH, VmStore};
use super::super::value::{ArenaSlotKind as ASK, ValueHandle as VH, ValueTag as VT};
use super::{
    SqHostHook, as_f64, as_i64, check_sq_mem, find_entry, make_obj, raw_f64, raw_i64,
    tree_array_child_idxs, unwrap_anno, unwrap_val, vh_display_into_limited, vh_display_limited,
    vh_str, vh_to_arr, vh_to_obj,
};

pub(super) fn eval_cast_time(
    id: u16,
    args: &[VH],
    st: &mut VmStore<'_>,
    limits: EvalLimits<'_>,
) -> Result<VH, String> {
    let fallible = matches!(
        id,
        Op::SQ_BI_TRY_STRING
            | Op::SQ_BI_TRY_INT
            | Op::SQ_BI_TRY_FLOAT
            | Op::SQ_BI_TRY_NUMBER
            | Op::SQ_BI_TRY_BOOL
            | Op::SQ_BI_TRY_DATE
            | Op::SQ_BI_TRY_DATETIME
    );
    let u = unwrap_val(args[0], st);
    let u_ty = type_name_of(u, st);
    let ret = |opt: Option<VH>, what: &str| match opt {
        Some(v) => Ok(v),
        None if fallible => Ok(VH::ABSENT),
        None => Err(alloc::format!("cannot convert {u_ty} to {what}")),
    };
    let (u_i64, u_f64, s_ref) = (raw_i64(u), raw_f64(u, st), st.str_ref(&u).map(str::trim));
    match id {
        Op::SQ_BI_TO_STRING | Op::SQ_BI_TRY_STRING => {
            if matches!(u.tag(), VT::Absent | VT::Pattern | VT::Closure) {
                return ret(None, "string");
            }
            let s = vh_display_limited(u, st, limits, "to_string()")?;
            Ok(st.alloc_owned_str(s.as_bytes()))
        }
        Op::SQ_BI_TO_INT | Op::SQ_BI_TRY_INT => ret(
            u_i64
                .or_else(|| {
                    u_f64
                        .filter(|f| f.is_finite())
                        .map(|f| libm::trunc(f) as i64)
                })
                .or_else(|| u.as_bool().map(i64::from))
                .or_else(|| s_ref.and_then(|s| s.parse::<i64>().ok()))
                .map(VH::from_i64),
            "int",
        ),
        Op::SQ_BI_TO_FLOAT | Op::SQ_BI_TRY_FLOAT => ret(
            u_f64
                .or_else(|| {
                    s_ref
                        .and_then(|s| s.parse::<f64>().ok())
                        .filter(|f| f.is_finite())
                })
                .map(VH::from_f64),
            "float",
        ),
        Op::SQ_BI_TO_NUMBER | Op::SQ_BI_TRY_NUMBER => ret(
            u_i64
                .map(VH::from_i64)
                .or_else(|| u_f64.map(VH::from_f64))
                .or_else(|| {
                    let s = s_ref?;
                    s.parse::<i64>().ok().map(VH::from_i64).or_else(|| {
                        s.parse::<f64>()
                            .ok()
                            .filter(|f| f.is_finite())
                            .map(VH::from_f64)
                    })
                }),
            "number",
        ),
        Op::SQ_BI_TO_BOOL | Op::SQ_BI_TRY_BOOL => ret(
            u.as_bool()
                .or_else(|| (u.tag() == VT::Int).then(|| u.as_i64().unwrap_or(0) != 0))
                .or_else(|| match s_ref?.to_ascii_lowercase().as_str() {
                    "true" => Some(true),
                    "false" => Some(false),
                    _ => None,
                })
                .map(VH::from_bool),
            "bool",
        ),
        Op::SQ_BI_TO_DATE | Op::SQ_BI_TRY_DATE => ret(
            s_ref.and_then(parse_iso_date32).map(VH::from_date32),
            "date",
        ),
        Op::SQ_BI_TO_DATETIME | Op::SQ_BI_TRY_DATETIME => ret(
            s_ref
                .and_then(parse_iso_timestamp_us)
                .map(|us| VH::from_timestamp64(us, 0, TimeUnit::Microsecond)),
            "datetime",
        ),
        _ => {
            let unit =
                vh_str(args[1], st).ok_or_else(|| String::from("date_part unit must be string"))?;
            let part = match u.tag() {
                VT::Timestamp64 => {
                    let (t, _, unit_t) =
                        u.as_timestamp64().unwrap_or((0, 0, TimeUnit::Microsecond));
                    extract_date_part(ticks_to_us(t, unit_t), &unit)
                }
                VT::Date32 => {
                    extract_date_part_from_parts(u.as_date32().unwrap_or(0), 0, 0, 0, 0, &unit)
                }
                _ => return Err(String::from("date_part expects date or datetime")),
            };
            part.map(VH::from_i64)
                .ok_or_else(|| alloc::format!("unknown date_part unit '{unit}'"))
        }
    }
}

pub(super) fn vh_prune(
    v: VH,
    drop_empty: bool,
    st: &mut VmStore<'_>,
    limits: EvalLimits<'_>,
) -> Result<VH, String> {
    enum Frame {
        Obj {
            out: Vec<(String, VH)>,
            pend: Vec<(String, VH)>,
            cur_key: String,
        },
        Arr {
            out: Vec<VH>,
            pend: Vec<VH>,
        },
    }

    let is_empty_container = |cv: VH, st: &mut VmStore<'_>| -> bool {
        if !drop_empty {
            return false;
        }
        let u = unwrap_val(cv, st);
        match u.tag() {
            VT::ArenaArr => matches!(
                u.arena_slot().and_then(|s| st.arena.slot(s)).map(|s| &s.kind),
                Some(ASK::Array(v)) if v.is_empty()
            ),
            VT::ArenaObj => matches!(
                u.arena_slot().and_then(|s| st.arena.slot(s)).map(|s| &s.kind),
                Some(ASK::Object(o)) if o.entries.is_empty()
            ),
            VT::TreeNode => u.as_tree_node().is_some_and(|(tid, nidx)| {
                st.tape_view(tid).is_some_and(|tv| {
                    matches!(
                        tv.nodes.get(nidx as usize).and_then(|n| n.kind()),
                        Some(NK::Array | NK::Object)
                    ) && tv.container_len(nidx).unwrap_or(1) == 0
                })
            }),
            VT::VariantRef => {
                use crate::model::columnar::{VariantRef, decode_variant_framed};
                u.as_span()
                    .and_then(|(b, o, l)| st.get_span(b, o, l))
                    .and_then(decode_variant_framed)
                    .and_then(|(m, v)| VariantRef::decode(m, v))
                    .is_some_and(|vr| match vr {
                        VariantRef::Array(a) => a.is_empty(),
                        VariantRef::Object(o) => o.is_empty(),
                        _ => false,
                    })
            }
            _ => false,
        }
    };

    let mut stack: Vec<Frame> = Vec::new();
    let mut cur = v;
    let mut work = 0usize;
    loop {
        limits.check_work(&mut work, "prune work budget exceeded")?;
        check_sq_mem(st, limits, "prune exceeds memory limit")?;
        let u = unwrap_val(cur, st);
        let mut produced: Option<VH> = if let Ok(mut es) = vh_to_obj(u, st) {
            if stack.len() >= MAX_JSON_DEPTH {
                return Err(String::from("prune exceeds the depth limit"));
            }
            es.reverse();
            stack.push(Frame::Obj {
                out: Vec::with_capacity(es.len()),
                pend: es,
                cur_key: String::new(),
            });
            None
        } else if !matches!(u.tag(), VT::Null | VT::Absent)
            && let Ok(mut xs) = vh_to_arr(u, st)
        {
            if stack.len() >= MAX_JSON_DEPTH {
                return Err(String::from("prune exceeds the depth limit"));
            }
            xs.reverse();
            stack.push(Frame::Arr {
                out: Vec::with_capacity(xs.len()),
                pend: xs,
            });
            None
        } else {
            Some(cur)
        };

        loop {
            if let Some(cv) = produced.take() {
                match stack.last_mut() {
                    None => return Ok(cv),
                    Some(Frame::Obj { out, cur_key, .. }) => {
                        let key = core::mem::take(cur_key);
                        if !is_empty_container(cv, st) {
                            out.push((key, cv));
                        }
                    }
                    Some(Frame::Arr { out, .. }) => {
                        if !is_empty_container(cv, st) {
                            out.push(cv);
                        }
                    }
                }
            }
            limits.check_work(&mut work, "prune work budget exceeded")?;
            let next_val = match stack.last_mut() {
                None => return Ok(v),
                Some(Frame::Obj { pend, cur_key, .. }) => pend.pop().map(|(k, val)| {
                    *cur_key = k;
                    val
                }),
                Some(Frame::Arr { pend, .. }) => pend.pop(),
            };
            if let Some(val) = next_val {
                if !matches!(unwrap_val(val, st).tag(), VT::Null | VT::Absent) {
                    cur = val;
                    break;
                }
                continue;
            }
            produced = Some(match stack.pop().unwrap() {
                Frame::Obj { out, .. } => make_obj(out, st),
                Frame::Arr { out, .. } => st.alloc_array(out),
            });
            check_sq_mem(st, limits, "prune exceeds memory limit")?;
        }
    }
}

pub(super) fn vh_extract_text(
    h: VH,
    st: &mut VmStore<'_>,
    limits: EvalLimits<'_>,
) -> Result<String, String> {
    enum TextItem {
        Val(VH, usize),
        Sep,
    }

    let str_lim = limits.str_limit();
    let mut stack = vec![TextItem::Val(h, 0)];
    let (mut out, mut work) = (String::new(), 0usize);
    while let Some(item) = stack.pop() {
        limits.check_work(&mut work, "text() work budget exceeded")?;
        match item {
            TextItem::Sep => {
                if out.len().saturating_add(1) > str_lim {
                    return Err(String::from("text() exceeds memory limit"));
                }
                out.push('\n');
            }
            TextItem::Val(cur, depth) => {
                let inner = unwrap_anno(cur, st);
                if let Some((tid, nidx)) = inner.as_tree_node()
                    && let Some(tv) = st.tape_view(tid)
                    && let Some(&node) = tv
                        .nodes
                        .get(nidx as usize)
                        .filter(|n| n.kind() == Some(NK::Element))
                {
                    let end = (nidx as usize)
                        .saturating_add(node.n() as usize)
                        .min(tv.nodes.len());
                    let mut buf = Vec::new();
                    for &cn in tv.nodes[nidx as usize + 1..end]
                        .iter()
                        .filter(|n| n.kind() == Some(NK::Text))
                    {
                        limits.check_work(&mut work, "text() work budget exceeded")?;
                        let piece = String::from_utf8_lossy(tv.key_bytes(cn, &mut buf));
                        if out.len().saturating_add(piece.len()) > str_lim {
                            return Err(String::from("text() exceeds memory limit"));
                        }
                        out.push_str(&piece);
                    }
                    continue;
                }
                let u = unwrap_val(inner, st);
                if let Some(s) = st.str_ref(&u) {
                    if out.len().saturating_add(s.len()) > str_lim {
                        return Err(String::from("text() exceeds memory limit"));
                    }
                    out.push_str(s);
                } else if let Ok(xs) = vh_to_arr(u, st) {
                    if depth >= MAX_JSON_DEPTH {
                        return Err(String::from("text() exceeds the depth limit"));
                    }
                    for (i, x) in xs.into_iter().enumerate().rev() {
                        stack.push(TextItem::Val(x, depth + 1));
                        if i > 0 {
                            stack.push(TextItem::Sep);
                        }
                    }
                } else if !matches!(u.tag(), VT::Absent) {
                    vh_display_into_limited(u, st, &mut out, limits, "text()")?;
                }
            }
        }
    }
    Ok(out)
}

pub(super) fn tree_node_loc_parts(
    h: VH,
    st: &VmStore<'_>,
    hooks: &mut JqRuntimeHooks<'_>,
) -> Option<(usize, usize, usize, usize)> {
    let (tid, nidx) = unwrap_anno(h, st).as_tree_node()?;
    let tv = st.tape_view(tid)?;
    let (nodes, src) = (tv.nodes, tv.src);
    let (node, src_len) = (*nodes.get(nidx as usize)?, src.len());
    let is_elem = node.kind() == Some(NK::Element);
    let in_arena = |n: crate::model::Node| (n.flags() & node_flags::IN_ARENA) != 0;
    let off = |n: crate::model::Node| ((n.lo() & SPAN_OFFSET_MASK) as usize).min(src_len);
    let start = if is_elem {
        nodes
            .get(nidx as usize + 1)
            .filter(|&&t| !in_arena(t))
            .map_or(0, |&t| {
                let lo = off(t);
                lo - usize::from(lo > 0 && src.get(lo - 1) == Some(&b'<'))
            })
    } else if in_arena(node) {
        0
    } else {
        off(node)
    };
    let is_json = hooks
        .sq_host
        .as_deref()
        .and_then(SqHostHook::doc_meta)
        .is_some_and(|(_, fmt, _)| fmt == "json");
    let end = if node.is_container() {
        let lim = (nidx as usize)
            .saturating_add(node.n() as usize)
            .min(nodes.len());
        let leaf_end = |n: crate::model::Node| off(n).saturating_add(n.n() as usize).min(src_len);
        let sub = &nodes[nidx as usize + 1..lim];
        let mut max_end = if is_json && !is_elem {
            sub.iter()
                .rev()
                .find(|&&n| !n.is_container() && !in_arena(n))
                .map_or(start, |&n| leaf_end(n))
        } else {
            sub.iter()
                .filter(|&&n| !n.is_container() && !in_arena(n))
                .map(|&n| leaf_end(n))
                .max()
                .unwrap_or(start)
        };
        if is_elem && let Some(rel) = src[max_end.min(src_len)..].iter().position(|&b| b == b'>') {
            max_end = (max_end + rel + 1).min(src_len);
        }
        max_end.max(start)
    } else {
        start.saturating_add(node.n() as usize).min(src_len)
    };
    let (ln, cl) = hooks
        .sq_host
        .as_deref_mut()
        .and_then(|h| h.line_col(src, start))
        .unwrap_or_else(|| offset_to_line_col(src, start));
    Some((start, end.saturating_sub(start), ln, cl))
}

pub(super) fn tree_node_loc(
    h: VH,
    st: &mut VmStore<'_>,
    hooks: &mut JqRuntimeHooks<'_>,
) -> Option<VH> {
    let (off, len, line, col) = tree_node_loc_parts(h, st, hooks)?;
    let mut rec = vec![
        (String::from("offset"), VH::from_i64(off as i64)),
        (String::from("length"), VH::from_i64(len as i64)),
        (String::from("line"), VH::from_i64(line as i64)),
        (String::from("column"), VH::from_i64(col as i64)),
    ];
    if let Some((_, fmt, file)) = hooks.sq_host.as_deref().and_then(SqHostHook::doc_meta) {
        rec.push((String::from("format"), st.alloc_owned_str(fmt.as_bytes())));
        if let Some(f) = file {
            rec.push((String::from("file"), st.alloc_owned_str(f.as_bytes())));
        }
    }
    Some(make_obj(rec, st))
}

pub(super) fn validate_vh_type(
    val: VH,
    tid: u32,
    sq_specs: &SqSpecs,
    path: &str,
    st: &mut VmStore<'_>,
    depth: usize,
) -> Result<(), String> {
    if depth > 64 {
        return Err(String::from("shape validation depth limit exceeded"));
    }
    let Some(spec) = sq_specs.types.get(tid as usize) else {
        return Ok(());
    };
    let u = unwrap_val(val, st);
    let loc_s = if path.is_empty() { "/" } else { path };
    let exp = |w: &str, st: &VmStore<'_>| {
        alloc::format!("at {loc_s}: expected {w}, got {}", type_name_of(u, st))
    };
    match spec {
        SqTypeSpec::Any => Ok(()),
        SqTypeSpec::Union(alts) => alts
            .iter()
            .any(|&a| validate_vh_type(u, a, sq_specs, path, st, depth + 1).is_ok())
            .then_some(())
            .ok_or_else(|| alloc::format!("at {loc_s}: value does not match union")),
        SqTypeSpec::Nullable(_) if matches!(u.tag(), VT::Null | VT::Absent) => Ok(()),
        SqTypeSpec::Nullable(inner) => validate_vh_type(u, *inner, sq_specs, path, st, depth + 1),
        SqTypeSpec::Prim(p) => {
            let ok = match p {
                SqPrimType::Bool => u.tag() == VT::Bool,
                SqPrimType::Int => as_i64(u, st).is_some(),
                SqPrimType::Float | SqPrimType::Number => as_f64(u, st).is_some(),
                SqPrimType::String => st.str_ref(&u).is_some(),
                SqPrimType::Bytes => matches!(u.tag(), VT::BytesInline | VT::BytesSpan),
                SqPrimType::Date => {
                    u.tag() == VT::Date32
                        || st
                            .str_ref(&u)
                            .is_some_and(|s| parse_iso_date32(s).is_some())
                }
                SqPrimType::Time => st.str_ref(&u).is_some_and(valid_iso_time),
                SqPrimType::DateTime => {
                    u.tag() == VT::Timestamp64
                        || st
                            .str_ref(&u)
                            .is_some_and(|s| parse_iso_timestamp_us(s).is_some())
                }
            };
            ok.then_some(()).ok_or_else(|| exp(p.name(), st))
        }
        SqTypeSpec::List(elem) => vh_to_arr(u, st)
            .map_err(|_| exp("array", st))?
            .into_iter()
            .enumerate()
            .try_for_each(|(i, el)| {
                validate_vh_type(
                    el,
                    *elem,
                    sq_specs,
                    &alloc::format!("{path}/{i}"),
                    st,
                    depth + 1,
                )
            }),
        SqTypeSpec::Map(val_ty) => vh_to_obj(u, st)
            .map_err(|_| exp("object", st))?
            .into_iter()
            .try_for_each(|(k, v)| {
                validate_vh_type(
                    v,
                    *val_ty,
                    sq_specs,
                    &alloc::format!("{path}/{k}"),
                    st,
                    depth + 1,
                )
            }),
        SqTypeSpec::Object(fields, open) => {
            let es = vh_to_obj(u, st).map_err(|_| exp("object", st))?;
            for (fname, opt, fty) in fields {
                match find_entry(&es, fname) {
                    Some(fv) => validate_vh_type(
                        fv,
                        *fty,
                        sq_specs,
                        &alloc::format!("{path}/{fname}"),
                        st,
                        depth + 1,
                    )?,
                    None if *opt => {}
                    None => {
                        return Err(alloc::format!(
                            "at {loc_s}: missing required field '{fname}'"
                        ));
                    }
                }
            }
            if !*open
                && let Some((ek, _)) = es
                    .iter()
                    .find(|(ek, _)| !fields.iter().any(|(f, _, _)| f == ek))
            {
                return Err(alloc::format!("at {loc_s}: unexpected field '{ek}'"));
            }
            Ok(())
        }
        SqTypeSpec::Named(named) => match sq_specs.shapes.iter().find(|(sn, _)| sn == named) {
            Some((_, def_tid)) => validate_vh_type(u, *def_tid, sq_specs, path, st, depth + 1),
            None => Err(alloc::format!("at {loc_s}: unknown shape '{named}'")),
        },
    }
}

/// Preserves `TreeNode` provenance for array integer indexing in `EvalDialect::Sq`.
pub(crate) fn tree_index_preserve(
    tid: u32,
    nidx: u32,
    key: VH,
    st: &mut VmStore<'_>,
) -> Option<VH> {
    let idx = as_i64(key, st)?;
    let elems = tree_array_child_idxs(tid, nidx, st)?;
    let pos = if idx < 0 {
        usize::try_from(elems.len() as i64 + idx).ok()
    } else {
        Some(idx as usize)
    };
    Some(
        pos.and_then(|p| elems.get(p).copied())
            .map_or(VH::ABSENT, |ei| VH::from_tree_node(tid, ei)),
    )
}

/// Resolves an XML `NodeKind::Document` or `NodeKind::Element` field step directly on a [`crate::model::TreeTape`].
pub(crate) fn tree_markup_field(
    tid: u32,
    nidx: u32,
    kb: &[u8],
    missing: VH,
    st: &mut VmStore<'_>,
) -> Option<VH> {
    let att = st.clone_attached_tape(tid)?;
    let tape = att.as_tape();
    let (nodes, node) = (tape.nodes(), *tape.nodes().get(nidx as usize)?);
    let kind = node
        .kind()
        .filter(|k| matches!(k, NK::Document | NK::Element))?;
    let end = (nidx as usize)
        .saturating_add(node.n() as usize)
        .min(nodes.len());
    let mut cur = if kind == NK::Element {
        tape.first_content(nidx)
    } else {
        nidx as usize + 1
    };
    let mut matches = Vec::new();
    while cur < end {
        if nodes[cur].kind() == Some(NK::Element)
            && crate::engine::nav::index::elem_tag_qname(tape, cur as u32) == kb
        {
            matches.push(cur as u32);
        }
        cur = tape.next_sibling(cur);
    }
    Some(match matches.as_slice() {
        [] => missing,
        &[ci] => VH::from_tree_node(tid, ci),
        _ => st.alloc_array(
            matches
                .into_iter()
                .map(|ci| VH::from_tree_node(tid, ci))
                .collect(),
        ),
    })
}
