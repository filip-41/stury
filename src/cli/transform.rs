//! CLI duplicate-key policy, RFC 6901 redaction, and RFC 7396 merge-patch helpers.
//! - Duplicate-key policy enforcement (`--dups default|last|first|all|refuse`)
//! - RFC 6901 JSON Pointer redaction (`--redact /PTR`)
//! - RFC 7396 JSON Merge Patch generation & lossless CST conversion (`--emit-merge-patch`, `--merge-patch`)

#![forbid(unsafe_code)]

use std::collections::HashSet;

use stury::formats::dispatch::{ReadOptions, for_each_doc_tape};
use stury::formats::json as fjson;
use stury::model::columnar::ScalarValue as SV;
use stury::model::cst::source::SourceBuf;
use stury::model::format::{Duplicates, FormatId as F};
use stury::model::{NodeKind, SourceError, TreeTape};
use stury::ops::diff::{DiffOp, DiffValue as DV};

use super::args::CliDupsPolicy;
use super::diag::CliError as E;
use super::input::source_err_with_snippet;
use super::out::compact_json_scalar;

pub(crate) const REDACTED: &str = "[REDACTED]";

// ============================================================================
// Duplicate-Key Policy (`--dups`)
// ============================================================================

#[inline]
pub(crate) const fn to_duplicates(p: CliDupsPolicy) -> Duplicates {
    match p {
        CliDupsPolicy::Default | CliDupsPolicy::Last => Duplicates::Last,
        CliDupsPolicy::First => Duplicates::First,
        CliDupsPolicy::All => Duplicates::All,
        CliDupsPolicy::Refuse => Duplicates::Refuse,
    }
}

#[inline]
pub(crate) fn to_yaml_dup_policy(
    p: CliDupsPolicy,
) -> stury::formats::yaml::cst::DuplicateKeyPolicy {
    use stury::formats::yaml::cst::DuplicateKeyPolicy as YD;
    match p {
        CliDupsPolicy::Default | CliDupsPolicy::Refuse => YD::Refuse,
        CliDupsPolicy::Last => YD::Last,
        CliDupsPolicy::First => YD::First,
        CliDupsPolicy::All => YD::All,
    }
}

#[inline]
pub(crate) const fn yaml_dup_u8(p: CliDupsPolicy) -> u8 {
    match p {
        CliDupsPolicy::Last => 0,
        CliDupsPolicy::First => 1,
        CliDupsPolicy::Default | CliDupsPolicy::Refuse => 2,
        CliDupsPolicy::All => 3,
    }
}

/// Walks every `Object` node in `tape` and rejects duplicate decoded keys when `dups == Refuse`.
pub(crate) fn check_tape_dups(tape: &TreeTape<'_>, dups: CliDupsPolicy, nm: &str) -> Result<(), E> {
    if dups != CliDupsPolicy::Refuse {
        return Ok(());
    }
    let (ns, mut buf) = (tape.nodes(), Vec::new());
    for (idx, n) in ns.iter().enumerate() {
        if n.kind() != Some(NodeKind::Object) {
            continue;
        }
        let end = idx.saturating_add(n.n() as usize).min(ns.len());
        let (mut seen, mut ki) = (HashSet::new(), idx + 1);
        while ki < end {
            let k = tape.decode_string_lossy(ns[ki], &mut buf);
            if !seen.insert(k.clone()) {
                return Err(E::rt_at(nm, format!("duplicate key '{k}'")));
            }
            let vi = tape.next_sibling(ki);
            if vi >= end {
                break;
            }
            ki = tape.next_sibling(vi);
        }
    }
    Ok(())
}

fn dedup_entries<K: AsRef<str> + Eq + std::hash::Hash + Clone, V>(
    entries: Vec<(K, V)>,
    dups: CliDupsPolicy,
    nm: &str,
    mut rec: impl FnMut(V) -> Result<V, E>,
) -> Result<Vec<(K, V)>, E> {
    let mut index: std::collections::HashMap<K, usize> =
        std::collections::HashMap::with_capacity(entries.len());
    let mut out: Vec<(K, V)> = Vec::with_capacity(entries.len());
    for (k, v) in entries {
        let v = rec(v)?;
        match (index.get(&k).copied(), dups) {
            (Some(_), CliDupsPolicy::Refuse) => {
                return Err(E::rt_at(nm, format!("duplicate key '{}'", k.as_ref())));
            }
            (Some(_), CliDupsPolicy::First) => {}
            (Some(pos), CliDupsPolicy::Last) => out[pos].1 = v,
            (None, _) => {
                index.insert(k.clone(), out.len());
                out.push((k, v));
            }
            (Some(_), CliDupsPolicy::Default | CliDupsPolicy::All) => unreachable!(),
        }
    }
    Ok(out)
}

/// Applies `dups` recursively to a materialized [`SV`].
pub(crate) fn apply_dups_to_scalar(val: SV, dups: CliDupsPolicy, nm: &str) -> Result<SV, E> {
    if matches!(dups, CliDupsPolicy::Default | CliDupsPolicy::All) {
        return Ok(val);
    }
    match val {
        SV::List(xs) => xs
            .into_iter()
            .map(|x| apply_dups_to_scalar(x, dups, nm))
            .collect::<Result<_, _>>()
            .map(SV::List),
        SV::Struct(fs) => {
            dedup_entries(fs, dups, nm, |v| apply_dups_to_scalar(v, dups, nm)).map(SV::Struct)
        }
        other => Ok(other),
    }
}

/// Applies `dups` recursively to a [`DV`].
pub(crate) fn apply_dups_to_diff_value(
    mut val: DV,
    dups: CliDupsPolicy,
    nm: &str,
) -> Result<DV, E> {
    if matches!(dups, CliDupsPolicy::Default | CliDupsPolicy::All) {
        return Ok(val);
    }
    match &mut val {
        DV::Array(xs) => std::mem::take(xs)
            .into_iter()
            .map(|x| apply_dups_to_diff_value(x, dups, nm))
            .collect::<Result<_, _>>()
            .map(DV::Array),
        DV::Object(fs) => dedup_entries(std::mem::take(fs), dups, nm, |v| {
            apply_dups_to_diff_value(v, dups, nm)
        })
        .map(DV::Object),
        _ => Ok(val),
    }
}

/// Parses one or more documents from `raw` in format `fmt`, enforcing `dups` (including
/// format-native duplicate handling for YAML, INI, Dotenv, and Properties).
pub(crate) fn parse_docs_with_dups(
    raw: &[u8],
    fmt: F,
    nm: &str,
    ro: &ReadOptions,
    dups: CliDupsPolicy,
) -> Result<Vec<SV>, E> {
    if dups != CliDupsPolicy::Default {
        let (duplicates, max_nodes) = (to_duplicates(dups), ro.max_nodes.unwrap_or(0));
        macro_rules! cst_doc {
            ($parse:path, $proj:path, $opts:expr) => {{
                let sb = SourceBuf::from_utf8(raw.to_vec()).map_err(|e| E::rt_at(nm, e))?;
                let opts = $opts;
                let tree = $parse(sb, opts).map_err(|e| E::rt_at(nm, e))?;
                let (t, _, _) = $proj(&tree, opts).map_err(|e| E::rt_at(nm, e))?;
                return Ok(vec![t.to_scalar(0)]);
            }};
        }
        match fmt {
            F::Yaml => {
                let mut yro = ro.clone();
                yro.duplicates = Some(yaml_dup_u8(dups));
                let mut docs = Vec::new();
                for_each_doc_tape::<SourceError>(raw, F::Yaml, &yro, |t, _| {
                    docs.push(t.to_scalar(0));
                    Ok(())
                })
                .map_err(|s| source_err_with_snippet(nm, raw, s, None))?;
                return Ok(docs);
            }
            F::Ini => cst_doc!(
                stury::formats::ini::parse_ini_cst_with_options,
                stury::formats::ini::project_ini_tape_with_options,
                stury::formats::ini::IniOptions {
                    duplicates,
                    max_nodes
                }
            ),
            F::Dotenv => cst_doc!(
                stury::formats::dotenv::parse_dotenv_cst_with_options,
                stury::formats::dotenv::project_dotenv_tape_with_options,
                stury::formats::dotenv::DotenvOptions {
                    duplicates,
                    expand: ro.dotenv_expand,
                    max_nodes
                }
            ),
            F::Properties => cst_doc!(
                stury::formats::properties::parse_properties_cst_with_options,
                stury::formats::properties::project_properties_tape_with_options,
                stury::formats::properties::PropertiesOptions {
                    duplicates,
                    max_nodes
                }
            ),
            _ => {}
        }
    }

    enum W {
        Src(SourceError),
        Cli(E),
    }
    impl From<SourceError> for W {
        fn from(e: SourceError) -> Self {
            Self::Src(e)
        }
    }
    let mut out = Vec::new();
    for_each_doc_tape::<W>(raw, fmt, ro, |t, _| {
        check_tape_dups(t, dups, nm).map_err(W::Cli)?;
        out.push(apply_dups_to_scalar(t.to_scalar(0), dups, nm).map_err(W::Cli)?);
        Ok(())
    })
    .map_err(|e| match e {
        W::Src(s) => source_err_with_snippet(nm, raw, s, None),
        W::Cli(c) => c,
    })?;
    Ok(out)
}

pub(crate) fn validate_dups_bytes(
    raw: &[u8],
    fmt: F,
    nm: &str,
    ro: &ReadOptions,
    dups: CliDupsPolicy,
) -> Result<(), E> {
    parse_docs_with_dups(raw, fmt, nm, ro, dups).map(|_| ())
}

/// Rejects duplicate header column names in CSV/TSV inputs when `--dups refuse` is active.
pub(crate) fn check_dsv_duplicate_headers(
    raw: &[u8],
    delim: u8,
    quote: u8,
    comment: Option<u8>,
    nm: &str,
) -> Result<(), E> {
    let body = raw.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(raw);
    let Some(line) = body
        .split(|&b| b == b'\n')
        .map(|l| l.strip_suffix(b"\r").unwrap_or(l))
        .find(|l| !l.is_empty() && comment.is_none_or(|cm| l[0] != cm))
    else {
        return Ok(());
    };
    let (mut seen, mut cur, mut in_q, mut i) = (HashSet::new(), Vec::new(), false, 0);
    let mut check = |col: Vec<u8>| -> Result<(), E> {
        if !seen.insert(col.clone()) {
            return Err(E::rt_at(
                nm,
                format!(
                    "duplicate header column '{}'",
                    String::from_utf8_lossy(&col)
                ),
            ));
        }
        Ok(())
    };
    while i < line.len() {
        let b = line[i];
        if in_q {
            if b == quote && line.get(i + 1) == Some(&quote) {
                cur.push(quote);
                i += 2;
                continue;
            }
            if b == quote {
                in_q = false;
            } else {
                cur.push(b);
            }
        } else if b == quote && cur.is_empty() {
            in_q = true;
        } else if b == delim {
            check(core::mem::take(&mut cur))?;
        } else {
            cur.push(b);
        }
        i += 1;
    }
    check(cur)
}

// ============================================================================
// RFC 6901 JSON Pointer Redaction (`--redact /PTR`)
// ============================================================================

/// Validates and parses an RFC 6901 JSON Pointer (`""` or leading `'/'`).
pub(crate) fn parse_redact_pointer(raw: &str) -> Result<Vec<String>, E> {
    if !raw.is_empty() && !raw.starts_with('/') {
        return Err(E::usage(format!(
            "stury: --redact: expected RFC 6901 JSON Pointer starting with '/', got '{raw}'"
        )));
    }
    stury::model::pointer::parse_segments(raw).ok_or_else(|| {
        E::usage(format!(
            "stury: --redact: invalid escape sequence in JSON Pointer '{raw}'"
        ))
    })
}

pub(crate) fn compile_redact_pointers(ptrs: &[String]) -> Vec<Vec<String>> {
    ptrs.iter()
        .filter_map(|p| parse_redact_pointer(p).ok())
        .collect()
}

#[inline]
pub(crate) fn pointer_matches(target_ptr: &str, redact_ptr: &str) -> bool {
    stury::model::pointer::matches_prefix(target_ptr, redact_ptr)
}

pub(crate) fn any_pointer_matches(target_ptr: &str, redact_ptrs: &[String]) -> bool {
    redact_ptrs.iter().any(|r| pointer_matches(target_ptr, r))
}

fn redact_walk(val: SV, cur: &mut Vec<String>, ptrs: &[Vec<String>], force: bool) -> SV {
    let force = force
        || ptrs
            .iter()
            .any(|p| p.len() <= cur.len() && cur[..p.len()] == p[..]);
    let mut step = |seg: String, v: SV| {
        if !force {
            cur.push(seg);
        }
        let nv = redact_walk(v, cur, ptrs, force);
        if !force {
            cur.pop();
        }
        nv
    };
    match val {
        SV::Struct(fs) => SV::Struct(
            fs.into_iter()
                .map(|(k, v)| {
                    let nv = step(k.as_ref().into(), v);
                    (k, nv)
                })
                .collect(),
        ),
        SV::List(xs) => SV::List(
            xs.into_iter()
                .enumerate()
                .map(|(i, v)| step(i.to_string(), v))
                .collect(),
        ),
        SV::Absent => SV::Absent,
        other if !force => other,
        _ => SV::Utf8(REDACTED.to_owned()),
    }
}

pub(crate) fn redact_scalar(val: SV, redact_ptrs: &[Vec<String>]) -> SV {
    if redact_ptrs.is_empty() {
        val
    } else {
        redact_walk(val, &mut Vec::new(), redact_ptrs, false)
    }
}

pub(crate) fn redact_json_record(raw: &[u8], redact_ptrs: &[Vec<String>]) -> String {
    if redact_ptrs.is_empty() {
        return String::from_utf8_lossy(raw).into_owned();
    }
    fjson::build(raw).map_or_else(
        |_| REDACTED.to_owned(),
        |t| compact_json_scalar(&redact_scalar(t.to_scalar(0), redact_ptrs)),
    )
}

// ============================================================================
// RFC 7396 JSON Merge Patch (`--emit-merge-patch` & `--merge-patch`)
// ============================================================================

/// Builds an RFC 7396 merge patch transforming `old` into `new` in O(n) time without recursion.
pub(crate) fn diff_to_merge_patch(old: &DV, new: &DV) -> DV {
    enum Frame<'a> {
        Enter(&'a DV, &'a DV),
        Build {
            out: Vec<Option<(String, DV)>>,
            pending: Vec<(usize, &'a DV, &'a DV)>,
        },
        Attach {
            idx: usize,
        },
    }
    let mut stack = vec![Frame::Enter(old, new)];
    let mut result: Option<DV> = None;

    while let Some(frame) = stack.pop() {
        match frame {
            Frame::Enter(o, n) => {
                let (DV::Object(o_es), DV::Object(n_es)) = (o, n) else {
                    result = Some(n.clone());
                    continue;
                };
                let n_keys: HashSet<&str> = n_es.iter().map(|(k, _)| k.as_str()).collect();
                let mut o_map: std::collections::HashMap<&str, &DV> =
                    std::collections::HashMap::with_capacity(o_es.len());
                for (k, v) in o_es {
                    o_map.entry(k.as_str()).or_insert(v);
                }
                let mut deleted_seen: HashSet<&str> = HashSet::new();
                let mut out: Vec<Option<(String, DV)>> = o_es
                    .iter()
                    .filter(|(k, _)| {
                        !n_keys.contains(k.as_str()) && deleted_seen.insert(k.as_str())
                    })
                    .map(|(k, _)| Some((k.clone(), DV::Null)))
                    .collect();
                let mut pending = Vec::new();
                for (k, nv) in n_es {
                    match o_map.get(k.as_str()).copied() {
                        Some(ov) => {
                            if matches!((ov, nv), (DV::Object(_), DV::Object(_))) {
                                // Descend unconditionally to avoid O(D^2) equality checks on deep objects.
                                let idx = out.len();
                                out.push(Some((k.clone(), DV::Null)));
                                pending.push((idx, ov, nv));
                            } else if ov != nv {
                                // `DV::eq` delegates to iterative `semantically_eq_iter`.
                                out.push(Some((k.clone(), nv.clone())));
                            }
                        }
                        None => out.push(Some((k.clone(), nv.clone()))),
                    }
                }
                pending.reverse();
                stack.push(Frame::Build { out, pending });
            }
            Frame::Attach { idx } => {
                let child = result.take().unwrap_or(DV::Null);
                if let Some(Frame::Build { out, .. }) = stack.last_mut() {
                    if matches!(&child, DV::Object(es) if es.is_empty()) {
                        out[idx] = None;
                    } else if let Some((_, slot)) = out[idx].as_mut() {
                        *slot = child;
                    }
                } else {
                    result = Some(child);
                }
            }
            Frame::Build { out, mut pending } => {
                if let Some((idx, ov, nv)) = pending.pop() {
                    stack.push(Frame::Build { out, pending });
                    stack.push(Frame::Attach { idx });
                    stack.push(Frame::Enter(ov, nv));
                } else {
                    result = Some(DV::Object(out.into_iter().flatten().collect()));
                }
            }
        }
    }
    result.unwrap_or_else(|| new.clone())
}

/// Applies an RFC 7396 merge patch to `target` in O(n) time without recursion.
pub(crate) fn apply_merge_patch_value(target: DV, patch: &DV) -> DV {
    enum KeySlots {
        One(usize),
        Many(Vec<usize>),
    }
    impl KeySlots {
        fn first(&self) -> usize {
            match self {
                Self::One(i) => *i,
                Self::Many(vs) => *vs.first().unwrap_or(&0),
            }
        }
        fn push(&mut self, idx: usize) {
            match self {
                Self::One(first) => {
                    *self = Self::Many(vec![*first, idx]);
                }
                Self::Many(vs) => vs.push(idx),
            }
        }
        fn mark_removed(&self, removed: &mut [bool]) {
            match self {
                Self::One(i) => removed[*i] = true,
                Self::Many(vs) => {
                    for &i in vs {
                        removed[i] = true;
                    }
                }
            }
        }
    }
    enum Frame<'a> {
        Enter(DV, &'a DV),
        Build {
            out: Vec<(String, DV)>,
            index: std::collections::HashMap<String, KeySlots>,
            removed: Vec<bool>,
            iter: std::slice::Iter<'a, (String, DV)>,
        },
        Attach {
            key: String,
        },
    }
    let mut stack = vec![Frame::Enter(target, patch)];
    let mut result: Option<DV> = None;

    'outer: while let Some(frame) = stack.pop() {
        match frame {
            Frame::Enter(mut tgt, p) => {
                let DV::Object(p_es) = p else {
                    result = Some(p.clone());
                    continue;
                };
                let es = match &mut tgt {
                    DV::Object(es) => std::mem::take(es),
                    _ => Vec::new(),
                };
                let mut index: std::collections::HashMap<String, KeySlots> =
                    std::collections::HashMap::with_capacity(es.len());
                for (i, (k, _)) in es.iter().enumerate() {
                    match index.get_mut(k) {
                        Some(slots) => slots.push(i),
                        None => {
                            index.insert(k.clone(), KeySlots::One(i));
                        }
                    }
                }
                let removed = vec![false; es.len()];
                stack.push(Frame::Build {
                    out: es,
                    index,
                    removed,
                    iter: p_es.iter(),
                });
            }
            Frame::Attach { key } => {
                let child = result.take().unwrap_or(DV::Null);
                if let Some(Frame::Build {
                    out,
                    index,
                    removed,
                    ..
                }) = stack.last_mut()
                {
                    if let Some(slots) = index.get(&key) {
                        out[slots.first()].1 = child;
                    } else {
                        index.insert(key.clone(), KeySlots::One(out.len()));
                        out.push((key, child));
                        removed.push(false);
                    }
                } else {
                    result = Some(child);
                }
            }
            Frame::Build {
                mut out,
                mut index,
                mut removed,
                mut iter,
            } => {
                while let Some((k, pv)) = iter.next() {
                    if *pv == DV::Null {
                        if let Some(slots) = index.remove(k) {
                            slots.mark_removed(&mut removed);
                        }
                    } else if let Some(slots) = index.get(k) {
                        let pos = slots.first();
                        if matches!(pv, DV::Object(_)) {
                            let prev = core::mem::replace(&mut out[pos].1, DV::Null);
                            stack.push(Frame::Build {
                                out,
                                index,
                                removed,
                                iter,
                            });
                            stack.push(Frame::Attach { key: k.clone() });
                            stack.push(Frame::Enter(prev, pv));
                            continue 'outer;
                        }
                        out[pos].1 = pv.clone();
                    } else if matches!(pv, DV::Object(_)) {
                        stack.push(Frame::Build {
                            out,
                            index,
                            removed,
                            iter,
                        });
                        stack.push(Frame::Attach { key: k.clone() });
                        stack.push(Frame::Enter(DV::Object(Vec::new()), pv));
                        continue 'outer;
                    } else {
                        index.insert(k.clone(), KeySlots::One(out.len()));
                        out.push((k.clone(), pv.clone()));
                        removed.push(false);
                    }
                }
                let filtered = out
                    .into_iter()
                    .zip(removed)
                    .filter_map(|(entry, is_rm)| (!is_rm).then_some(entry))
                    .collect();
                result = Some(DV::Object(filtered));
            }
        }
    }
    result.unwrap_or_else(|| patch.clone())
}

fn collect_merge_patch_ops(prefix: &str, cur: &DV, patch: &DV, ops: &mut Vec<DiffOp>) {
    struct Frame<'a> {
        prev_len: usize,
        c_map: std::collections::HashMap<&'a str, &'a DV>,
        iter: std::slice::Iter<'a, (String, DV)>,
    }
    fn enter_frame<'a>(
        buf: &str,
        prev_len: usize,
        c: &'a DV,
        p: &'a DV,
        ops: &mut Vec<DiffOp>,
    ) -> Option<Frame<'a>> {
        let (DV::Object(c_es), DV::Object(p_es)) = (c, p) else {
            let value = apply_merge_patch_value(c.clone(), p);
            if value != *c {
                ops.push(DiffOp::Replace {
                    path: buf.to_owned(),
                    old_value: None,
                    value,
                });
            }
            return None;
        };
        let mut c_map = std::collections::HashMap::with_capacity(c_es.len());
        for (ck, v) in c_es {
            c_map.entry(ck.as_str()).or_insert(v);
        }
        Some(Frame {
            prev_len,
            c_map,
            iter: p_es.iter(),
        })
    }
    let mut buf = prefix.to_owned();
    let mut stack = Vec::new();
    if let Some(root) = enter_frame(&buf, buf.len(), cur, patch, ops) {
        stack.push(root);
    }
    while let Some(mut frame) = stack.pop() {
        let Some((k, pv)) = frame.iter.next() else {
            buf.truncate(frame.prev_len);
            continue;
        };
        let seg_start = buf.len();
        buf.push('/');
        if k.contains(['~', '/']) {
            for ch in k.chars() {
                match ch {
                    '~' => buf.push_str("~0"),
                    '/' => buf.push_str("~1"),
                    _ => buf.push(ch),
                }
            }
        } else {
            buf.push_str(k);
        }
        let child = frame.c_map.get(k.as_str()).copied();
        let next = if *pv == DV::Null {
            if child.is_some() {
                ops.push(DiffOp::Remove { path: buf.clone() });
            }
            buf.truncate(seg_start);
            None
        } else if matches!(pv, DV::Object(_))
            && let Some(cc @ DV::Object(_)) = child
        {
            let child_frame = enter_frame(&buf, seg_start, cc, pv, ops);
            if child_frame.is_none() {
                buf.truncate(seg_start);
            }
            child_frame
        } else {
            let base = child.cloned().unwrap_or_else(|| DV::Object(Vec::new()));
            let value = apply_merge_patch_value(base, pv);
            match child {
                Some(cc) if *cc == value => {}
                Some(_) => ops.push(DiffOp::Replace {
                    path: buf.clone(),
                    old_value: None,
                    value,
                }),
                None => ops.push(DiffOp::Add {
                    path: buf.clone(),
                    value,
                }),
            }
            buf.truncate(seg_start);
            None
        };
        stack.push(frame);
        if let Some(child_frame) = next {
            stack.push(child_frame);
        }
    }
}

pub(crate) fn merge_patch_to_diff_ops(cur: &DV, patch: &DV) -> Vec<DiffOp> {
    let mut ops = Vec::new();
    collect_merge_patch_ops("", cur, patch, &mut ops);
    ops
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_j(s: &str) -> DV {
        let t = fjson::build(s.as_bytes()).unwrap();
        DV::from_tape(&t, 0)
    }

    #[test]
    fn dups_policy_refuse_first_last_all() {
        let t = fjson::build(br#"{"a":1,"b":2,"a":3}"#).unwrap();
        assert!(check_tape_dups(&t, CliDupsPolicy::Refuse, "test.json").is_err());
        assert!(check_tape_dups(&t, CliDupsPolicy::First, "test.json").is_ok());

        let first =
            apply_dups_to_scalar(t.to_scalar(0), CliDupsPolicy::First, "test.json").unwrap();
        assert_eq!(compact_json_scalar(&first), r#"{"a":1,"b":2}"#);

        let last = apply_dups_to_scalar(t.to_scalar(0), CliDupsPolicy::Last, "test.json").unwrap();
        assert_eq!(compact_json_scalar(&last), r#"{"a":3,"b":2}"#);

        let all = apply_dups_to_scalar(t.to_scalar(0), CliDupsPolicy::All, "test.json").unwrap();
        assert_eq!(compact_json_scalar(&all), r#"{"a":1,"b":2,"a":3}"#);
    }

    #[test]
    fn redact_pointer_validation_and_scalar_redaction() {
        assert!(parse_redact_pointer("no-slash").is_err());
        assert!(parse_redact_pointer("/bad~2escape").is_err());
        assert_eq!(
            parse_redact_pointer("/a~1b/c~0d").unwrap(),
            vec!["a/b", "c~d"]
        );

        assert!(pointer_matches("/secret", "/secret"));
        assert!(pointer_matches("/secret/token", "/secret"));
        assert!(!pointer_matches("/secret2", "/secret"));

        let t =
            fjson::build(br#"{"user":"ada","auth":{"token":"xyz","pin":1234},"ok":true}"#).unwrap();
        let ptrs = compile_redact_pointers(&["/auth".into()]);
        let red = redact_scalar(t.to_scalar(0), &ptrs);
        assert_eq!(
            compact_json_scalar(&red),
            r#"{"user":"ada","auth":{"token":"[REDACTED]","pin":"[REDACTED]"},"ok":true}"#
        );
    }

    #[test]
    fn merge_patch_handles_deep_nesting_and_large_objects() {
        // 1. Deeply nested objects and arrays (depth 5,000) must not stack-overflow.
        const DEPTH: usize = 5_000;
        let mut old_obj = DV::Int(0);
        let mut new_obj = DV::Int(1);
        let mut old_arr = DV::Int(0);
        let mut new_arr = DV::Int(1);
        for _ in 0..DEPTH {
            old_obj = DV::Object(vec![("n".into(), old_obj)]);
            new_obj = DV::Object(vec![("n".into(), new_obj)]);
            old_arr = DV::Array(vec![old_arr]);
            new_arr = DV::Array(vec![new_arr]);
        }
        assert_ne!(old_obj, new_obj);
        assert_ne!(old_arr, new_arr);
        assert_eq!(old_arr, old_arr);

        let patch_obj = diff_to_merge_patch(&old_obj, &new_obj);
        let mut cur = &patch_obj;
        for _ in 0..DEPTH {
            match cur {
                DV::Object(es) => {
                    assert_eq!(es.len(), 1);
                    cur = &es[0].1;
                }
                other => panic!("expected nested object, got {other:?}"),
            }
        }
        assert_eq!(cur, &DV::Int(1));

        let applied = apply_merge_patch_value(old_obj.clone(), &patch_obj);
        assert_eq!(applied, new_obj);
        let ops = merge_patch_to_diff_ops(&old_obj, &patch_obj);
        assert_eq!(ops.len(), 1);
        assert!(matches!(&ops[0], DiffOp::Replace { value, .. } if *value == DV::Int(1)));

        let patch_arr = diff_to_merge_patch(&old_arr, &new_arr);
        assert_eq!(patch_arr, new_arr);

        // 2. Large flat object (4,000 keys) runs linearly and preserves exact semantics.
        let n = 4_000usize;
        let old_big = DV::Object(
            (0..n)
                .map(|i| (format!("k{i}"), DV::Int(i as i64)))
                .collect(),
        );
        let mut new_entries: Vec<(String, DV)> = (0..n)
            .filter(|i| *i % 4 != 0)
            .map(|i| {
                let v = if i % 5 == 0 {
                    DV::Int((i as i64) + 100_000)
                } else {
                    DV::Int(i as i64)
                };
                (format!("k{i}"), v)
            })
            .collect();
        new_entries.push(("added".into(), DV::Bool(true)));
        let new_big = DV::Object(new_entries);
        let patch_big = diff_to_merge_patch(&old_big, &new_big);
        let applied_big = apply_merge_patch_value(old_big, &patch_big);
        let DV::Object(ref ae) = applied_big else {
            panic!("expected object");
        };
        let DV::Object(ref ne) = new_big else {
            panic!("expected object");
        };
        let amap: std::collections::BTreeMap<_, _> =
            ae.iter().map(|(k, v)| (k.as_str(), v)).collect();
        let nmap: std::collections::BTreeMap<_, _> =
            ne.iter().map(|(k, v)| (k.as_str(), v)).collect();
        assert_eq!(amap, nmap);
    }

    #[test]
    fn merge_patch_duplicate_keys_and_first_occurrence() {
        let tgt = DV::Object(vec![
            ("a".into(), DV::Int(1)),
            ("b".into(), DV::Int(9)),
            ("a".into(), DV::Int(2)),
        ]);
        let del = DV::Object(vec![("a".into(), DV::Null)]);
        let patched = apply_merge_patch_value(tgt.clone(), &del);
        assert_eq!(patched, DV::Object(vec![("b".into(), DV::Int(9))]));

        let same_first = DV::Object(vec![("a".into(), DV::Int(1))]);
        let diff_patch = diff_to_merge_patch(&tgt, &same_first);
        assert_eq!(
            diff_patch,
            DV::Object(vec![("b".into(), DV::Null)]),
            "expected first-occurrence match for duplicate key 'a'"
        );

        let op_patch = DV::Object(vec![("a".into(), DV::Int(1))]);
        let ops = merge_patch_to_diff_ops(&tgt, &op_patch);
        assert!(
            ops.is_empty(),
            "expected first-occurrence match in collect_merge_patch_ops, got {ops:?}"
        );

        let dup_nested = DV::Object(vec![
            ("a".into(), DV::Object(vec![("x".into(), DV::Int(1))])),
            ("a".into(), DV::Int(2)),
        ]);
        let nested_patch = DV::Object(vec![(
            "a".into(),
            DV::Object(vec![("y".into(), DV::Int(2))]),
        )]);
        assert_eq!(
            apply_merge_patch_value(dup_nested, &nested_patch),
            DV::Object(vec![
                (
                    "a".into(),
                    DV::Object(vec![("x".into(), DV::Int(1)), ("y".into(), DV::Int(2))]),
                ),
                ("a".into(), DV::Int(2)),
            ])
        );
    }

    #[test]
    fn collect_merge_patch_ops_emits_true_dfs_order() {
        let cur = parse_j(r#"{"a":{"x":0},"b":0}"#);
        let patch = parse_j(r#"{"a":{"x":1},"b":2}"#);
        let ops = merge_patch_to_diff_ops(&cur, &patch);
        let paths: Vec<&str> = ops
            .iter()
            .map(|op| match op {
                DiffOp::Add { path, .. }
                | DiffOp::Remove { path }
                | DiffOp::Replace { path, .. } => path.as_str(),
                _ => "",
            })
            .collect();
        assert_eq!(paths, vec!["/a/x", "/b"]);
    }

    #[test]
    fn rfc7396_merge_patch_generate_and_apply_round_trip() {
        let old = parse_j(r#"{"a":"b","c":{"d":"e","f":"g"},"keep":1}"#);
        let new = parse_j(r#"{"a":"z","c":{"d":"e"},"keep":1,"add":{"x":2}}"#);
        let mp = diff_to_merge_patch(&old, &new);
        assert_eq!(
            compact_json_scalar(&mp.to_scalar()),
            r#"{"a":"z","c":{"f":null},"add":{"x":2}}"#
        );
        let applied = apply_merge_patch_value(old.clone(), &mp);
        assert_eq!(applied, new);

        // Lossless CST round-trip preserves comments on untouched keys.
        let src = b"// top\n{\n  \"a\": \"b\",\n  \"keep\": 1,\n  \"drop\": true\n}\n";
        let patch = parse_j(r#"{"a":"z","drop":null,"added":42}"#);
        let mut sess = stury::ops::edit::EditSession::parse_encoded(src, None, F::Jsonc).unwrap();
        let (tape, _, _) = sess.project_tape().unwrap();
        let cur = DV::from_tape(&tape, 0);
        let ops = merge_patch_to_diff_ops(&cur, &patch);
        stury::ops::diff::apply_patch_to_session(&mut sess, &ops).unwrap();
        let committed = sess
            .commit(stury::ops::edit::EditOptions::default())
            .unwrap();
        let out_str = String::from_utf8(committed.bytes).unwrap();
        assert!(out_str.contains("// top"), "{out_str}");
        assert!(out_str.contains("\"a\": \"z\""), "{out_str}");
        assert!(out_str.contains("\"keep\": 1"), "{out_str}");
        assert!(!out_str.contains("\"drop\""), "{out_str}");
        assert!(out_str.contains("\"added\": 42"), "{out_str}");
    }

    fn mk_tmp(tag: &str) -> std::path::PathBuf {
        use std::sync::atomic::{AtomicU64, Ordering};
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "stury-merge-patch-{}-{}-{}",
            std::process::id(),
            tag,
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn run_parsed(args: &[&str]) -> Result<super::super::RunExit, E> {
        let o =
            super::super::args::parse_args_from(lexopt::Parser::from_args(args.iter().copied()))?;
        match o.subcommand {
            super::super::args::Subcommand::Validate => {
                if o.schema_path.is_some() {
                    super::super::schema::run_check_schema(&o, None)
                } else {
                    super::super::input::run_validate(&o, None)
                }
            }
            super::super::args::Subcommand::Fmt => super::super::subcmd::run_fmt(&o, None),
            super::super::args::Subcommand::Diff => super::super::subcmd::run_diff(&o),
            super::super::args::Subcommand::Edit => {
                if o.merge_patch.is_some() {
                    super::super::edit::run_merge_patch(&o, None)
                } else {
                    let (script, _) = super::super::edit::validate_edit_lang(&o)?;
                    super::super::edit::run_edit_cst_ops(&o, &script, None)
                }
            }
            super::super::args::Subcommand::Query => super::super::run_query(&o, None),
            _ => panic!("unexpected subcommand in test"),
        }
    }

    #[test]
    fn cli_dups_end_to_end_check_fmt_query_edit_diff() {
        let dir = mk_tmp("dups");
        let dup_json = dir.join("dup.json");
        let other_json = dir.join("other.json");
        let out = dir.join("out.json");
        std::fs::write(&dup_json, r#"{"a":1,"a":2}"#).unwrap();
        std::fs::write(&other_json, r#"{"a":1}"#).unwrap();

        let dup_s = dup_json.to_str().unwrap();
        let other_s = other_json.to_str().unwrap();
        let out_s = out.to_str().unwrap();

        let err = run_parsed(&["check", "--dups", "refuse", dup_s]).unwrap_err();
        assert!(err.message.contains("duplicate key 'a'"), "{}", err.message);

        assert!(run_parsed(&["--jq", "--dups", "refuse", ".a", dup_s, "-o", out_s]).is_err());

        run_parsed(&["--jq", "-c", "--dups", "first", ".a", dup_s, "-o", out_s]).unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), "1");

        run_parsed(&["--jq", "-c", "--dups", "last", ".a", dup_s, "-o", out_s]).unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), "2");

        run_parsed(&["fmt", "-c", "--dups", "first", dup_s, "-o", out_s]).unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), r#"{"a":1}"#);
        run_parsed(&["fmt", "-c", "--dups", "last", dup_s, "-o", out_s]).unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), r#"{"a":2}"#);
        assert!(run_parsed(&["fmt", "--dups", "refuse", dup_s, "-o", out_s]).is_err());

        assert!(run_parsed(&["edit", "--dups", "refuse", ".a = 9", dup_s, "-o", out_s]).is_err());

        assert_eq!(
            run_parsed(&["diff", "--dups", "first", dup_s, other_s, "-o", out_s]).unwrap(),
            super::super::RunExit::Code(0)
        );
        assert_eq!(
            run_parsed(&["diff", "--dups", "last", dup_s, other_s, "-o", out_s]).unwrap(),
            super::super::RunExit::Code(1)
        );
        assert!(run_parsed(&["diff", "--dups", "refuse", dup_s, other_s, "-o", out_s]).is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cli_markdown_max_width_each_no_filename_and_redact() {
        let dir = mk_tmp("md-each-redact");
        let f1 = dir.join("a.json");
        let f2 = dir.join("b.json");
        let out = dir.join("out.txt");
        std::fs::write(
            &f1,
            r#"[{"name":"ada","secret":"topsecret123","note":"very long description here"}]"#,
        )
        .unwrap();
        std::fs::write(
            &f2,
            r#"[{"name":"grace","secret":"hidden456","note":"short"}]"#,
        )
        .unwrap();
        let (f1s, f2s, outs) = (
            f1.to_str().unwrap(),
            f2.to_str().unwrap(),
            out.to_str().unwrap(),
        );

        run_parsed(&[
            "--jq",
            "--to",
            "markdown",
            "--max-width",
            "36",
            "--redact",
            "/secret",
            ".[]",
            f1s,
            "-o",
            outs,
        ])
        .unwrap();
        let md = std::fs::read_to_string(&out).unwrap();
        assert!(md.contains("| name"), "{md}");
        assert!(md.contains("| ---"), "{md}");
        assert!(!md.contains("topsecret123"), "{md}");
        assert!(md.contains('…'), "{md}");

        run_parsed(&["--jq", "-c", "-s", "--each", "length", f1s, f2s, "-o", outs]).unwrap();
        let each_out = std::fs::read_to_string(&out).unwrap();
        assert_eq!(each_out, format!("{f1s}:1\n{f2s}:1\n"));

        run_parsed(&[
            "--jq",
            "-c",
            "-s",
            "--each",
            "--no-filename",
            "length",
            f1s,
            f2s,
            "-o",
            outs,
        ])
        .unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap(), "1\n1\n");

        run_parsed(&["--jq", "-c", "--redact", "/secret", ".[]", f1s, "-o", outs]).unwrap();
        let red_out = std::fs::read_to_string(&out).unwrap();
        assert!(red_out.contains("\"[REDACTED]\""), "{red_out}");
        assert!(!red_out.contains("topsecret123"), "{red_out}");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cli_xml_root_csv_knobs_schema_knobs_and_merge_patch() {
        let dir = mk_tmp("knobs");
        let data_json = dir.join("data.json");
        let csv_in = dir.join("in.csv");
        let old_json = dir.join("old.json");
        let new_json = dir.join("new.json");
        let patch_json = dir.join("mp.json");
        let target_jsonc = dir.join("target.jsonc");
        let out = dir.join("out.txt");

        std::fs::write(&data_json, r#"{"id":1,"name":"ada"}"#).unwrap();
        std::fs::write(&csv_in, "id,name\n1,ada\n2,bob\n").unwrap();
        std::fs::write(&old_json, r#"{"a":1,"b":2,"c":3}"#).unwrap();
        std::fs::write(&new_json, r#"{"a":1,"b":20,"d":4}"#).unwrap();
        std::fs::write(
            &target_jsonc,
            "// keep comment\n{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n",
        )
        .unwrap();

        let (djs, cis, old_s, new_s, patch_s, tgt_s, outs) = (
            data_json.to_str().unwrap(),
            csv_in.to_str().unwrap(),
            old_json.to_str().unwrap(),
            new_json.to_str().unwrap(),
            patch_json.to_str().unwrap(),
            target_jsonc.to_str().unwrap(),
            out.to_str().unwrap(),
        );

        run_parsed(&["fmt", "--to", "xml", "--root", "record", djs, "-o", outs]).unwrap();
        let xml = std::fs::read_to_string(&out).unwrap();
        assert!(
            xml.contains("<record>") && xml.contains("</record>"),
            "{xml}"
        );

        run_parsed(&[
            "fmt",
            "--to",
            "csv",
            "--out-delimiter",
            ";",
            "--out-no-header",
            "--crlf",
            cis,
            "-o",
            outs,
        ])
        .unwrap();
        let csv_out = std::fs::read(&out).unwrap();
        assert_eq!(csv_out, b"1;ada\r\n2;bob\r\n");

        assert_eq!(
            run_parsed(&["diff", "--emit-merge-patch", old_s, new_s, "-o", patch_s]).unwrap(),
            super::super::RunExit::Code(1)
        );
        let mp_txt = std::fs::read_to_string(&patch_json).unwrap();
        assert!(mp_txt.contains("\"b\":20"), "{mp_txt}");
        assert!(mp_txt.contains("\"c\":null"), "{mp_txt}");
        assert!(mp_txt.contains("\"d\":4"), "{mp_txt}");

        run_parsed(&["edit", "--merge-patch", patch_s, tgt_s, "-o", outs]).unwrap();
        let edited = std::fs::read_to_string(&out).unwrap();
        assert!(edited.contains("// keep comment"), "{edited}");
        assert!(edited.contains("\"b\": 20"), "{edited}");
        assert!(!edited.contains("\"c\""), "{edited}");
        assert!(edited.contains("\"d\": 4"), "{edited}");

        let email_schema = dir.join("email.schema.json");
        let email_bad = dir.join("bad_email.json");
        std::fs::write(
            &email_schema,
            r#"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"email":{"type":"string","format":"email"}}}"#,
        )
        .unwrap();
        std::fs::write(&email_bad, r#"{"email":"not-an-email"}"#).unwrap();

        assert_eq!(
            run_parsed(&[
                "check",
                "--schema",
                email_schema.to_str().unwrap(),
                "--format-assert",
                "--redact",
                "/email",
                "--format",
                "json",
                email_bad.to_str().unwrap(),
                "-o",
                outs,
            ])
            .unwrap(),
            super::super::RunExit::Code(1)
        );
        let rep_json = std::fs::read_to_string(&out).unwrap();
        assert!(rep_json.contains("[REDACTED]"), "{rep_json}");

        assert_eq!(
            run_parsed(&[
                "check",
                "--schema",
                email_schema.to_str().unwrap(),
                "--no-format",
                email_bad.to_str().unwrap(),
                "-o",
                outs,
            ])
            .unwrap(),
            super::super::RunExit::Code(0)
        );

        let sub_schema = dir.join("sub.schema.json");
        let ref_schema = dir.join("ref.schema.json");
        let ref_data = dir.join("ref_data.json");
        std::fs::write(&sub_schema, r#"{"type":"integer"}"#).unwrap();
        std::fs::write(
            &ref_schema,
            r#"{"type":"object","properties":{"n":{"$ref":"sub.schema.json"}}}"#,
        )
        .unwrap();
        std::fs::write(&ref_data, r#"{"n":42}"#).unwrap();

        assert_eq!(
            run_parsed(&[
                "check",
                "--schema",
                ref_schema.to_str().unwrap(),
                "--allow-files",
                ref_data.to_str().unwrap(),
            ])
            .unwrap(),
            super::super::RunExit::Code(0)
        );
        assert!(
            run_parsed(&[
                "check",
                "--schema",
                ref_schema.to_str().unwrap(),
                "--no-file-refs",
                ref_data.to_str().unwrap(),
            ])
            .is_err()
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn diff_to_merge_patch_deduplicates_deleted_duplicate_keys() {
        let old = DV::Object(vec![
            ("a".into(), DV::Int(1)),
            ("a".into(), DV::Int(2)),
            ("b".into(), DV::Int(3)),
            ("a".into(), DV::Int(4)),
            ("keep".into(), DV::Int(5)),
        ]);
        let new = DV::Object(vec![("keep".into(), DV::Int(5))]);
        let patch = diff_to_merge_patch(&old, &new);
        assert_eq!(
            patch,
            DV::Object(vec![("a".into(), DV::Null), ("b".into(), DV::Null)])
        );
    }
}
