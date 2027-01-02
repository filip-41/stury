//! CLI duplicate-key policy, RFC 6901 redaction, and RFC 7396 merge-patch helpers.
//! - Duplicate-key policy enforcement (`--dups default|last|first|all|refuse`)
//! - RFC 6901 JSON Pointer redaction (`--redact /PTR`)
//! - RFC 7396 JSON Merge Patch generation & lossless CST conversion (`--emit-merge-patch`, `--merge-patch`)

#![forbid(unsafe_code)]

use std::collections::{HashMap, HashSet};

use stury::formats::dispatch::{ReadOptions, for_each_doc_tape};
use stury::formats::json as fjson;
use stury::model::columnar::ScalarValue as SV;
use stury::model::cst::source::SourceBuf;
use stury::model::format::{Duplicates, FormatId as F};
use stury::model::pointer::push_seg;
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
const fn to_duplicates(p: CliDupsPolicy) -> Duplicates {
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
                stury::formats::ini::parse_ini_cst,
                stury::formats::ini::project_ini_tape,
                stury::formats::ini::IniOptions {
                    duplicates,
                    max_nodes
                }
            ),
            F::Dotenv => cst_doc!(
                stury::formats::dotenv::parse_dotenv_cst,
                stury::formats::dotenv::project_dotenv_tape,
                stury::formats::dotenv::DotenvOptions {
                    duplicates,
                    expand: ro.dotenv_expand,
                    max_nodes
                }
            ),
            F::Properties => cst_doc!(
                stury::formats::properties::parse_properties_cst,
                stury::formats::properties::project_properties_tape,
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

pub(crate) fn any_pointer_matches(target_ptr: &str, redact_ptrs: &[String]) -> bool {
    redact_ptrs
        .iter()
        .any(|r| stury::model::pointer::matches_prefix(target_ptr, r))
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
    fjson::build(raw, fjson::ParseOptions::default()).map_or_else(
        |_| REDACTED.to_owned(),
        |t| compact_json_scalar(&redact_scalar(t.to_scalar(0), redact_ptrs)),
    )
}

// ============================================================================
// RFC 7396 JSON Merge Patch (`--emit-merge-patch` & `--merge-patch`)
// ============================================================================

/// Builds a first-occurrence key -> value map for duplicate-preserving `DiffValue::Object` slices.
fn first_occ_map(entries: &[(String, DV)]) -> HashMap<&str, &DV> {
    let mut map = HashMap::with_capacity(entries.len());
    for (k, v) in entries {
        map.entry(k.as_str()).or_insert(v);
    }
    map
}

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
                let o_map = first_occ_map(o_es);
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
                        Some(ov) if matches!((ov, nv), (DV::Object(_), DV::Object(_))) => {
                            let idx = out.len();
                            out.push(Some((k.clone(), DV::Null)));
                            pending.push((idx, ov, nv));
                        }
                        Some(ov) if ov == nv => {}
                        _ => out.push(Some((k.clone(), nv.clone()))),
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
fn apply_merge_patch_value(target: DV, patch: &DV) -> DV {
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
                Self::One(first) => *self = Self::Many(vec![*first, idx]),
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
            index: HashMap<String, KeySlots>,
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
                let mut index: HashMap<String, KeySlots> = HashMap::with_capacity(es.len());
                for (i, (k, _)) in es.iter().enumerate() {
                    index
                        .entry(k.clone())
                        .and_modify(|s| s.push(i))
                        .or_insert(KeySlots::One(i));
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
                    } else if matches!(pv, DV::Object(_)) {
                        let prev = index.get(k).map_or_else(
                            || DV::Object(Vec::new()),
                            |s| core::mem::replace(&mut out[s.first()].1, DV::Null),
                        );
                        stack.push(Frame::Build {
                            out,
                            index,
                            removed,
                            iter,
                        });
                        stack.push(Frame::Attach { key: k.clone() });
                        stack.push(Frame::Enter(prev, pv));
                        continue 'outer;
                    } else if let Some(slots) = index.get(k) {
                        out[slots.first()].1 = pv.clone();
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
        c_map: HashMap<&'a str, &'a DV>,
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
        Some(Frame {
            prev_len,
            c_map: first_occ_map(c_es),
            iter: p_es.iter(),
        })
    }
    let mut buf = prefix.to_owned();
    let mut stack: Vec<Frame<'_>> = enter_frame(&buf, buf.len(), cur, patch, ops)
        .into_iter()
        .collect();
    while let Some(mut frame) = stack.pop() {
        let Some((k, pv)) = frame.iter.next() else {
            buf.truncate(frame.prev_len);
            continue;
        };
        let seg_start = buf.len();
        push_seg(&mut buf, k);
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
    use crate::cli::test_util::{TempDir, parse_cli_res};

    fn parse_j(s: &str) -> DV {
        DV::from_tape(
            &fjson::build(s.as_bytes(), stury::formats::json::ParseOptions::default()).unwrap(),
            0,
        )
    }

    fn run_parsed(args: &[&str]) -> Result<super::super::RunExit, E> {
        let o = parse_cli_res(args)?;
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
    fn dups_policy_and_redact_pointer() {
        let t = fjson::build(
            br#"{"a":1,"b":2,"a":3}"#,
            stury::formats::json::ParseOptions::default(),
        )
        .unwrap();
        assert!(check_tape_dups(&t, CliDupsPolicy::Refuse, "test.json").is_err());
        assert!(check_tape_dups(&t, CliDupsPolicy::First, "test.json").is_ok());
        for (pol, want) in [
            (CliDupsPolicy::First, r#"{"a":1,"b":2}"#),
            (CliDupsPolicy::Last, r#"{"a":3,"b":2}"#),
            (CliDupsPolicy::All, r#"{"a":1,"b":2,"a":3}"#),
        ] {
            assert_eq!(
                compact_json_scalar(
                    &apply_dups_to_scalar(t.to_scalar(0), pol, "test.json").unwrap()
                ),
                want
            );
        }

        assert!(parse_redact_pointer("no-slash").is_err());
        assert!(parse_redact_pointer("/bad~2escape").is_err());
        assert_eq!(
            parse_redact_pointer("/a~1b/c~0d").unwrap(),
            vec!["a/b", "c~d"]
        );
        assert!(
            stury::model::pointer::matches_prefix("/secret", "/secret")
                && stury::model::pointer::matches_prefix("/secret/token", "/secret")
                && !stury::model::pointer::matches_prefix("/secret2", "/secret")
        );

        let t2 = fjson::build(
            br#"{"user":"ada","auth":{"token":"xyz","pin":1234},"ok":true}"#,
            stury::formats::json::ParseOptions::default(),
        )
        .unwrap();
        let red = redact_scalar(t2.to_scalar(0), &compile_redact_pointers(&["/auth".into()]));
        assert_eq!(
            compact_json_scalar(&red),
            r#"{"user":"ada","auth":{"token":"[REDACTED]","pin":"[REDACTED]"},"ok":true}"#
        );
    }

    #[test]
    fn merge_patch_deep_large_dups_dfs_and_cst_roundtrip() {
        const DEPTH: usize = 5_000;
        let (mut old_obj, mut new_obj, mut old_arr, mut new_arr) =
            (DV::Int(0), DV::Int(1), DV::Int(0), DV::Int(1));
        for _ in 0..DEPTH {
            old_obj = DV::Object(vec![("n".into(), old_obj)]);
            new_obj = DV::Object(vec![("n".into(), new_obj)]);
            old_arr = DV::Array(vec![old_arr]);
            new_arr = DV::Array(vec![new_arr]);
        }
        assert!(old_obj != new_obj && old_arr != new_arr && old_arr == old_arr);
        let patch_obj = diff_to_merge_patch(&old_obj, &new_obj);
        let mut cur = &patch_obj;
        for _ in 0..DEPTH {
            let DV::Object(es) = cur else {
                panic!("expected nested object")
            };
            assert_eq!(es.len(), 1);
            cur = &es[0].1;
        }
        assert_eq!(cur, &DV::Int(1));
        assert_eq!(
            apply_merge_patch_value(old_obj.clone(), &patch_obj),
            new_obj
        );
        let ops = merge_patch_to_diff_ops(&old_obj, &patch_obj);
        assert!(
            ops.len() == 1
                && matches!(&ops[0], DiffOp::Replace { value, .. } if *value == DV::Int(1))
        );
        assert_eq!(diff_to_merge_patch(&old_arr, &new_arr), new_arr);

        // Large flat object (4,000 keys).
        let n = 4_000usize;
        let old_big = DV::Object(
            (0..n)
                .map(|i| (format!("k{i}"), DV::Int(i as i64)))
                .collect(),
        );
        let mut new_entries: Vec<_> = (0..n)
            .filter(|i| *i % 4 != 0)
            .map(|i| {
                (
                    format!("k{i}"),
                    DV::Int(if i % 5 == 0 {
                        i as i64 + 100_000
                    } else {
                        i as i64
                    }),
                )
            })
            .collect();
        new_entries.push(("added".into(), DV::Bool(true)));
        let new_big = DV::Object(new_entries);
        let applied_big =
            apply_merge_patch_value(old_big.clone(), &diff_to_merge_patch(&old_big, &new_big));
        let (DV::Object(ae), DV::Object(ne)) = (&applied_big, &new_big) else {
            panic!("expected object")
        };
        let amap: std::collections::BTreeMap<_, _> =
            ae.iter().map(|(k, v)| (k.as_str(), v)).collect();
        let nmap: std::collections::BTreeMap<_, _> =
            ne.iter().map(|(k, v)| (k.as_str(), v)).collect();
        assert_eq!(amap, nmap);

        // Duplicate keys & first-occurrence semantics + deleted dup dedup.
        let tgt = DV::Object(vec![
            ("a".into(), DV::Int(1)),
            ("b".into(), DV::Int(9)),
            ("a".into(), DV::Int(2)),
        ]);
        assert_eq!(
            apply_merge_patch_value(tgt.clone(), &DV::Object(vec![("a".into(), DV::Null)])),
            DV::Object(vec![("b".into(), DV::Int(9))])
        );
        assert_eq!(
            diff_to_merge_patch(&tgt, &DV::Object(vec![("a".into(), DV::Int(1))])),
            DV::Object(vec![("b".into(), DV::Null)])
        );
        assert!(
            merge_patch_to_diff_ops(&tgt, &DV::Object(vec![("a".into(), DV::Int(1))])).is_empty()
        );
        let dup_nested = DV::Object(vec![
            ("a".into(), DV::Object(vec![("x".into(), DV::Int(1))])),
            ("a".into(), DV::Int(2)),
        ]);
        assert_eq!(
            apply_merge_patch_value(
                dup_nested,
                &DV::Object(vec![(
                    "a".into(),
                    DV::Object(vec![("y".into(), DV::Int(2))])
                )])
            ),
            DV::Object(vec![
                (
                    "a".into(),
                    DV::Object(vec![("x".into(), DV::Int(1)), ("y".into(), DV::Int(2))])
                ),
                ("a".into(), DV::Int(2))
            ])
        );
        let old_dups = DV::Object(vec![
            ("a".into(), DV::Int(1)),
            ("a".into(), DV::Int(2)),
            ("b".into(), DV::Int(3)),
            ("a".into(), DV::Int(4)),
            ("keep".into(), DV::Int(5)),
        ]);
        assert_eq!(
            diff_to_merge_patch(&old_dups, &DV::Object(vec![("keep".into(), DV::Int(5))])),
            DV::Object(vec![("a".into(), DV::Null), ("b".into(), DV::Null)])
        );

        // True DFS op order.
        let dfs_ops = merge_patch_to_diff_ops(
            &parse_j(r#"{"a":{"x":0},"b":0}"#),
            &parse_j(r#"{"a":{"x":1},"b":2}"#),
        );
        let paths: Vec<&str> = dfs_ops
            .iter()
            .map(|op| match op {
                DiffOp::Add { path, .. }
                | DiffOp::Remove { path }
                | DiffOp::Replace { path, .. } => path.as_str(),
                _ => "",
            })
            .collect();
        assert_eq!(paths, vec!["/a/x", "/b"]);

        // RFC 7396 round-trip + lossless JSONC CST commit.
        let (old, new) = (
            parse_j(r#"{"a":"b","c":{"d":"e","f":"g"},"keep":1}"#),
            parse_j(r#"{"a":"z","c":{"d":"e"},"keep":1,"add":{"x":2}}"#),
        );
        let mp = diff_to_merge_patch(&old, &new);
        assert_eq!(
            compact_json_scalar(&mp.to_scalar()),
            r#"{"a":"z","c":{"f":null},"add":{"x":2}}"#
        );
        assert_eq!(apply_merge_patch_value(old, &mp), new);

        let src = b"// top\n{\n  \"a\": \"b\",\n  \"keep\": 1,\n  \"drop\": true\n}\n";
        let mut sess = stury::ops::edit::EditSession::parse_encoded(src, None, F::Jsonc).unwrap();
        let (tape, _, _) = sess.project_tape().unwrap();
        let cst_ops = merge_patch_to_diff_ops(
            &DV::from_tape(&tape, 0),
            &parse_j(r#"{"a":"z","drop":null,"added":42}"#),
        );
        stury::ops::diff::apply_patch_to_session(
            &mut sess,
            &cst_ops,
            &stury::ops::diff::PatchOptions::default(),
        )
        .unwrap();
        let out_str = String::from_utf8(
            sess.commit(stury::ops::edit::EditOptions::default())
                .unwrap()
                .bytes,
        )
        .unwrap();
        assert!(
            out_str.contains("// top")
                && out_str.contains("\"a\": \"z\"")
                && out_str.contains("\"keep\": 1")
                && !out_str.contains("\"drop\"")
                && out_str.contains("\"added\": 42"),
            "{out_str}"
        );
    }

    #[test]
    fn cli_dups_markdown_each_redact_and_knobs_end_to_end() {
        let dir = TempDir::new("transform-e2e");
        let dup_s = dir
            .write("dup.json", r#"{"a":1,"a":2}"#)
            .to_string_lossy()
            .into_owned();
        let other_s = dir
            .write("other.json", r#"{"a":1}"#)
            .to_string_lossy()
            .into_owned();
        let out = dir.join("out.txt");
        let out_s = out.to_string_lossy().into_owned();

        assert!(
            run_parsed(&["validate", "--dups", "refuse", &dup_s])
                .unwrap_err()
                .message
                .contains("duplicate key 'a'")
        );
        for bad in [
            &["--jq", "--dups", "refuse", ".a", &dup_s, "-o", &out_s][..],
            &["fmt", "--dups", "refuse", &dup_s, "-o", &out_s],
            &["edit", "--dups", "refuse", ".a = 9", &dup_s, "-o", &out_s],
            &["diff", "--dups", "refuse", &dup_s, &other_s, "-o", &out_s],
        ] {
            assert!(run_parsed(bad).is_err(), "{bad:?}");
        }
        for (argv, want) in [
            (
                &["--jq", "-c", "--dups", "first", ".a", &dup_s, "-o", &out_s][..],
                "1",
            ),
            (
                &["--jq", "-c", "--dups", "last", ".a", &dup_s, "-o", &out_s],
                "2",
            ),
            (
                &["fmt", "-c", "--dups", "first", &dup_s, "-o", &out_s],
                r#"{"a":1}"#,
            ),
            (
                &["fmt", "-c", "--dups", "last", &dup_s, "-o", &out_s],
                r#"{"a":2}"#,
            ),
        ] {
            run_parsed(argv).unwrap();
            assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), want);
        }
        assert_eq!(
            run_parsed(&["diff", "--dups", "first", &dup_s, &other_s, "-o", &out_s]).unwrap(),
            super::super::RunExit::Code(0)
        );
        assert_eq!(
            run_parsed(&["diff", "--dups", "last", &dup_s, &other_s, "-o", &out_s]).unwrap(),
            super::super::RunExit::Code(1)
        );

        // Markdown max-width, --each, --no-filename, --redact.
        let f1s = dir
            .write(
                "a.json",
                r#"[{"name":"ada","secret":"topsecret123","note":"very long description here"}]"#,
            )
            .to_string_lossy()
            .into_owned();
        let f2s = dir
            .write(
                "b.json",
                r#"[{"name":"grace","secret":"hidden456","note":"short"}]"#,
            )
            .to_string_lossy()
            .into_owned();
        run_parsed(&[
            "--jq",
            "--to",
            "markdown",
            "--max-width",
            "36",
            "--redact",
            "/secret",
            ".[]",
            &f1s,
            "-o",
            &out_s,
        ])
        .unwrap();
        let md = std::fs::read_to_string(&out).unwrap();
        assert!(
            md.contains("| name")
                && md.contains("| ---")
                && !md.contains("topsecret123")
                && md.contains('…'),
            "{md}"
        );
        run_parsed(&[
            "--jq", "-c", "-s", "--each", "length", &f1s, &f2s, "-o", &out_s,
        ])
        .unwrap();
        assert_eq!(
            std::fs::read_to_string(&out).unwrap(),
            format!("{f1s}:1\n{f2s}:1\n")
        );
        run_parsed(&[
            "--jq",
            "-c",
            "-s",
            "--each",
            "--no-filename",
            "length",
            &f1s,
            &f2s,
            "-o",
            &out_s,
        ])
        .unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap(), "1\n1\n");
        run_parsed(&[
            "--jq", "-c", "--redact", "/secret", ".[]", &f1s, "-o", &out_s,
        ])
        .unwrap();
        let red_out = std::fs::read_to_string(&out).unwrap();
        assert!(red_out.contains("\"[REDACTED]\"") && !red_out.contains("topsecret123"));

        // XML --root, CSV knobs, merge-patch, schema format-assert & file-refs.
        let djs = dir
            .write("data.json", r#"{"id":1,"name":"ada"}"#)
            .to_string_lossy()
            .into_owned();
        let cis = dir
            .write("in.csv", "id,name\n1,ada\n2,bob\n")
            .to_string_lossy()
            .into_owned();
        let old_s = dir
            .write("old.json", r#"{"a":1,"b":2,"c":3}"#)
            .to_string_lossy()
            .into_owned();
        let new_s = dir
            .write("new.json", r#"{"a":1,"b":20,"d":4}"#)
            .to_string_lossy()
            .into_owned();
        let patch_p = dir.join("mp.json");
        let patch_s = patch_p.to_string_lossy().into_owned();
        let tgt_s = dir
            .write(
                "target.jsonc",
                "// keep comment\n{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n",
            )
            .to_string_lossy()
            .into_owned();

        run_parsed(&["fmt", "--to", "xml", "--root", "record", &djs, "-o", &out_s]).unwrap();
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
            &cis,
            "-o",
            &out_s,
        ])
        .unwrap();
        assert_eq!(std::fs::read(&out).unwrap(), b"1;ada\r\n2;bob\r\n");

        assert_eq!(
            run_parsed(&["diff", "--emit-merge-patch", &old_s, &new_s, "-o", &patch_s]).unwrap(),
            super::super::RunExit::Code(1)
        );
        let mp_txt = std::fs::read_to_string(&patch_p).unwrap();
        assert!(
            mp_txt.contains("\"b\":20")
                && mp_txt.contains("\"c\":null")
                && mp_txt.contains("\"d\":4")
        );

        run_parsed(&["edit", "--merge-patch", &patch_s, &tgt_s, "-o", &out_s]).unwrap();
        let edited = std::fs::read_to_string(&out).unwrap();
        assert!(
            edited.contains("// keep comment")
                && edited.contains("\"b\": 20")
                && !edited.contains("\"c\"")
                && edited.contains("\"d\": 4")
        );

        let em_s = dir.write("email.schema.json", r#"{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","properties":{"email":{"type":"string","format":"email"}}}"#).to_string_lossy().into_owned();
        let em_b = dir
            .write("bad_email.json", r#"{"email":"not-an-email"}"#)
            .to_string_lossy()
            .into_owned();
        assert_eq!(
            run_parsed(&[
                "validate",
                "--schema",
                &em_s,
                "--format-assert",
                "--redact",
                "/email",
                "--to",
                "json",
                &em_b,
                "-o",
                &out_s
            ])
            .unwrap(),
            super::super::RunExit::Code(1)
        );
        assert!(
            std::fs::read_to_string(&out)
                .unwrap()
                .contains("[REDACTED]")
        );
        assert_eq!(
            run_parsed(&[
                "validate",
                "--schema",
                &em_s,
                "--no-format",
                &em_b,
                "-o",
                &out_s
            ])
            .unwrap(),
            super::super::RunExit::Code(0)
        );

        dir.write("sub.schema.json", r#"{"type":"integer"}"#);
        let ref_s = dir
            .write(
                "ref.schema.json",
                r#"{"type":"object","properties":{"n":{"$ref":"sub.schema.json"}}}"#,
            )
            .to_string_lossy()
            .into_owned();
        let ref_d = dir
            .write("ref_data.json", r#"{"n":42}"#)
            .to_string_lossy()
            .into_owned();
        assert_eq!(
            run_parsed(&["validate", "--schema", &ref_s, &ref_d]).unwrap(),
            super::super::RunExit::Code(0)
        );
        assert!(run_parsed(&["validate", "--schema", &ref_s, "--no-file-refs", &ref_d]).is_err());
    }
}
