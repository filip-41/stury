//! Guarded semistructured 3-way `(base, ours, theirs)` CST merge (`no_std + alloc`,
//! `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::collections::{BTreeMap, BTreeSet};
use alloc::{format, string::String, vec, vec::Vec};
use core::cmp::Reverse;

use crate::model::columnar::hash::DEFAULT_HASH_SEED;
use crate::model::cst::SyntaxKind;
use crate::model::cst::driver::{CstEditDriver, patch_caps};
use crate::model::cst::editor::{TapeProvenance, TextEdit};
use crate::model::cst::source::{SourceBuf, SourceEncoding};
use crate::model::cst::tree::{ChildId, CstTree};
use crate::ops::diff::patch::{
    PatchOptions, apply_patch_to_session, apply_patch_value, resolve_cst_steps,
};
use crate::ops::diff::{
    DEFAULT_MAX_DEPTH, DiffOp, DiffValue, IndexTable, KeyedIndex, MergeError, decode_pointer,
    encode_pointer, join_pointer, parse_array_index,
};
use crate::ops::edit::{EditOptions, EditSession, FormatId, driver_for_format};

/// Strategy controlling how detected 3-way merge conflicts are resolved.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ConflictStrategy {
    /// Leave conflicts unresolved, returning [`MergeResult::Conflicts`].
    #[default]
    Fail,
    /// Resolve every conflict in favor of `ours`, returning [`MergeResult::Clean`].
    Ours,
    /// Resolve every conflict in favor of `theirs`, returning [`MergeResult::Clean`].
    Theirs,
    /// Render git-style conflict markers into [`MergeResult::Conflicts::output`].
    Markers,
}

impl ConflictStrategy {
    /// Parses a canonical case-insensitive conflict strategy name (`fail`, `ours`, `theirs`,
    /// `markers`).
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "fail" => Some(Self::Fail),
            "ours" => Some(Self::Ours),
            "theirs" => Some(Self::Theirs),
            "markers" => Some(Self::Markers),
            _ => None,
        }
    }
}

/// Classification of a structural 3-way merge conflict.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ConflictKind {
    /// Both `ours` and `theirs` modified the same value differently.
    ModifyModify,
    /// One side deleted a member or item while the other side modified it.
    DeleteModify,
    /// Both sides added the same key or keyed item with different values.
    AddAdd,
    /// One or both sides changed the node's structural kind incompatibly.
    TypeChange,
    /// Both sides concurrently modified an unkeyed ordered array.
    ArrayConcurrentEdit,
}

/// Detailed description of one 3-way merge conflict at an exact RFC 6901 JSON Pointer path.
#[derive(Debug, Clone, PartialEq)]
pub struct MergeConflict {
    /// RFC 6901 JSON Pointer path where the conflict occurred.
    pub path: String,
    /// Conflict classification.
    pub kind: ConflictKind,
    /// Value present in `base`, if any.
    pub base: Option<DiffValue>,
    /// Value present in `ours`, if any.
    pub ours: Option<DiffValue>,
    /// Value present in `theirs`, if any.
    pub theirs: Option<DiffValue>,
    /// Human-readable conflict summary.
    pub message: String,
}

/// Options controlling guarded 3-way CST merging via [`merge_cst`] and [`merge_values`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MergeOptions<'a> {
    /// Conflict resolution strategy (default: [`ConflictStrategy::Fail`]).
    pub strategy: ConflictStrategy,
    /// Emit git `diff3` base section (`||||||| <base_label>`) inside conflict markers.
    pub diff3: bool,
    /// Custom label for the `base` section in `diff3` conflict markers (default: `"base"`).
    pub base_label: Option<&'a str>,
    /// Custom label for the `ours` section in conflict markers (default: `"ours"`).
    pub ours_label: Option<&'a str>,
    /// Custom label for the `theirs` section in conflict markers (default: `"theirs"`).
    pub theirs_label: Option<&'a str>,
    /// Number of repeated conflict-marker characters (`<`, `|`, `=`, `>`; default `7`, clamped `1..=64`).
    pub marker_size: usize,
    /// Optional primary-key field name enabling `O(N)` keyed object-array 3-way merging.
    pub array_key: Option<&'a str>,
    /// Refuse merge when any input or merged output contains duplicate object/mapping keys.
    pub guard_duplicate_keys: bool,
    /// Refuse silent unsharing or mutation across YAML anchors, aliases, or `<<` merge keys.
    pub guard_yaml_anchors: bool,
    /// Commit options passed to [`EditSession::commit`].
    pub edit_options: EditOptions,
    /// Maximum container nesting depth.
    pub max_depth: usize,
    /// Maximum cumulative nodes added or copied during merge patch lowering.
    pub max_nodes: usize,
}

impl Default for MergeOptions<'_> {
    #[inline]
    fn default() -> Self {
        Self {
            strategy: ConflictStrategy::Fail,
            diff3: false,
            base_label: None,
            ours_label: None,
            theirs_label: None,
            marker_size: 7,
            array_key: None,
            guard_duplicate_keys: true,
            guard_yaml_anchors: true,
            edit_options: EditOptions::default(),
            max_depth: DEFAULT_MAX_DEPTH,
            max_nodes: PatchOptions::default().max_nodes,
        }
    }
}

/// Outcome of a guarded 3-way lossless CST merge ([`merge_cst`]).
#[derive(Debug, Clone, PartialEq)]
pub enum MergeResult {
    /// Conflict-free merge producing valid, formatting- and comment-preserving bytes.
    Clean(Vec<u8>),
    /// One or more conflicts were detected.
    Conflicts {
        /// Best-effort merged bytes (or bytes containing git-style conflict markers).
        output: Vec<u8>,
        /// Ordered list of all detected conflicts.
        conflicts: Vec<MergeConflict>,
    },
}

fn check_value_duplicate_keys(
    root: &DiffValue,
    revision: &'static str,
    max_depth: usize,
) -> Result<(), MergeError> {
    enum Frame<'a> {
        Arr(&'a [DiffValue], usize, usize),
        Obj(&'a [(String, DiffValue)], usize, usize),
    }

    let mut path = String::new();
    let mut stack = Vec::<Frame<'_>>::new();
    let mut next = Some(root);
    let mut ibuf = [0u8; 20];

    loop {
        if let Some(cur) = next.take() {
            if stack.len() > max_depth {
                return Err(MergeError::DepthExceeded);
            }
            match cur {
                DiffValue::Object(entries) => {
                    let mut seen = BTreeSet::new();
                    for (k, _) in entries {
                        if !seen.insert(k.as_str()) {
                            return Err(MergeError::DuplicateKey {
                                revision,
                                path,
                                key: k.clone(),
                            });
                        }
                    }
                    if !entries.is_empty() {
                        stack.push(Frame::Obj(entries, 0, path.len()));
                    }
                }
                DiffValue::Array(items) if !items.is_empty() => {
                    stack.push(Frame::Arr(items, 0, path.len()));
                }
                _ => {}
            }
            continue;
        }
        match stack.last_mut() {
            None => return Ok(()),
            Some(Frame::Obj(entries, idx, base_len)) => {
                path.truncate(*base_len);
                if *idx < entries.len() {
                    let (k, v) = &entries[*idx];
                    *idx += 1;
                    push_seg(&mut path, k);
                    next = Some(v);
                } else {
                    stack.pop();
                }
            }
            Some(Frame::Arr(items, idx, base_len)) => {
                path.truncate(*base_len);
                if *idx < items.len() {
                    let i = *idx;
                    *idx += 1;
                    push_seg(&mut path, fmt_usize(i, &mut ibuf));
                    next = Some(&items[i]);
                } else {
                    stack.pop();
                }
            }
        }
    }
}

/// Performs a semantic 3-way merge over `(base, ours, theirs)` [`DiffValue`]s.
pub fn merge_values(
    base: &DiffValue,
    ours: &DiffValue,
    theirs: &DiffValue,
    opts: &MergeOptions<'_>,
) -> Result<(DiffValue, Vec<MergeConflict>), MergeError> {
    if opts.guard_duplicate_keys {
        check_value_duplicate_keys(base, "base", opts.max_depth)?;
        check_value_duplicate_keys(ours, "ours", opts.max_depth)?;
        check_value_duplicate_keys(theirs, "theirs", opts.max_depth)?;
    }
    let mut plan = MergePlan::new(opts);
    plan.merge_node("", Some(base), Some(ours), Some(theirs), 0)?;
    let (ops, unresolved, _) = plan.finalize(opts.strategy);
    let popts = PatchOptions {
        max_nodes: opts.max_nodes,
        max_depth: opts.max_depth,
    };
    Ok((apply_patch_value(ours, &ops, &popts)?, unresolved))
}

/// Performs a guarded, lossless semistructured 3-way CST merge of `(base, ours, theirs)`.
pub fn merge_cst(
    base: &[u8],
    ours: &[u8],
    theirs: &[u8],
    format: FormatId,
    opts: &MergeOptions<'_>,
) -> Result<MergeResult, MergeError> {
    let fast_path_ok = opts
        .edit_options
        .target_format
        .is_none_or(|tf| tf == format)
        && !opts.edit_options.reflow
        && !opts.guard_duplicate_keys;
    if fast_path_ok {
        if ours == theirs || base == theirs {
            return Ok(MergeResult::Clean(ours.to_vec()));
        }
        if base == ours {
            return Ok(MergeResult::Clean(theirs.to_vec()));
        }
    }
    let driver = driver_for_format(format)?;
    let mut base_s = EditSession::parse_encoded(base, None, format)?;
    let mut ours_s = EditSession::parse_encoded(ours, None, format)?;
    let mut theirs_s = EditSession::parse_encoded(theirs, None, format)?;

    #[cfg(feature = "fmt-yaml")]
    if format == FormatId::Yaml
        && (crate::formats::yaml::cst::document_nodes(base_s.tree()).len() > 1
            || crate::formats::yaml::cst::document_nodes(ours_s.tree()).len() > 1
            || crate::formats::yaml::cst::document_nodes(theirs_s.tree()).len() > 1)
    {
        return merge_yaml_multi_doc(&base_s, &ours_s, &theirs_s, opts);
    }

    let check_guards =
        opts.guard_yaml_anchors && (driver.patch_caps() & patch_caps::MERGE_GUARDS) != 0;
    let mut guards = Vec::new();
    let base_v = project_checked(
        driver,
        &base_s,
        "base",
        opts,
        check_guards,
        true,
        &mut guards,
    )?;
    let ours_v = project_checked(
        driver,
        &ours_s,
        "ours",
        opts,
        check_guards,
        true,
        &mut guards,
    )?;
    let theirs_v = project_checked(
        driver,
        &theirs_s,
        "theirs",
        opts,
        check_guards,
        true,
        &mut guards,
    )?;

    if opts
        .edit_options
        .target_format
        .is_none_or(|tf| tf == format)
        && !opts.edit_options.reflow
    {
        if ours == theirs || base == theirs {
            return Ok(MergeResult::Clean(ours.to_vec()));
        }
        if base == ours {
            return Ok(MergeResult::Clean(theirs.to_vec()));
        }
    }

    let strategy = opts.strategy;
    let mut plan = MergePlan::new(opts);
    plan.merge_node("", Some(&base_v), Some(&ours_v), Some(&theirs_v), 0)?;
    let (ops, unresolved, touched) = plan.finalize(strategy);

    if check_guards && !guards.is_empty() {
        let guard_set: BTreeSet<String> = guards.into_iter().collect();
        let find_guard_overlap = |t: &str| -> Option<&str> {
            if guard_set.contains("") {
                return Some("");
            }
            if t.is_empty() {
                return guard_set.first().map(String::as_str);
            }
            // Check exact match and every ancestor prefix of `t`.
            for (pos, _) in t.match_indices('/') {
                if pos > 0
                    && let Some(g) = guard_set.get(&t[..pos])
                {
                    return Some(g.as_str());
                }
            }
            if let Some(g) = guard_set.get(t) {
                return Some(g.as_str());
            }
            // Check strict descendants starting with `"{t}/"`.
            let prefix = format!("{t}/");
            if let Some(g) = guard_set
                .range::<str, _>((
                    core::ops::Bound::Included(prefix.as_str()),
                    core::ops::Bound::Unbounded,
                ))
                .next()
                && g.starts_with(prefix.as_str())
            {
                return Some(g.as_str());
            }
            None
        };
        if let Some((t, g)) = touched
            .iter()
            .find_map(|t| find_guard_overlap(t).map(|g| (t, g)))
        {
            return Err(MergeError::YamlAnchorGuard {
                path: if t.is_empty() { g } else { t }.into(),
                reason: "concurrent edit touches a YAML anchor, alias, or merge-key subtree",
            });
        }
    }

    ours_s.set_comment_policy(opts.edit_options.comment_policy);
    ours_s.set_edit_anchors(!check_guards && opts.edit_options.edit_anchors);
    let popts = PatchOptions {
        max_nodes: opts.max_nodes,
        max_depth: opts.max_depth,
    };
    let track_comments = opts.array_key.is_none()
        && !matches!(format, FormatId::Xml | FormatId::Html)
        && format
            .caps()
            .native_facts
            .contains(crate::model::facts::FactMask::COMMENT);
    let comment_triples = if track_comments && tree_has_comments(theirs_s.tree()) {
        let bc = collect_session_comments(&mut base_s, &base_v, opts.max_depth);
        let oc = collect_session_comments(&mut ours_s, &ours_v, opts.max_depth);
        let tc = collect_session_comments(&mut theirs_s, &theirs_v, opts.max_depth);
        Some((bc, oc, tc))
    } else {
        None
    };
    apply_patch_to_session(&mut ours_s, &ops, &popts)?;
    if let Some((bc, oc, tc)) = comment_triples {
        reconcile_theirs_comments(&mut ours_s, &bc, &oc, &tc, &unresolved, &ops);
    }

    let mut commit_opts = opts.edit_options;
    commit_opts.edit_anchors &= !check_guards;
    let committed = ours_s.commit(commit_opts)?;

    if opts.guard_duplicate_keys
        && unresolved.is_empty()
        && !ops.is_empty()
        && format != FormatId::Html
    {
        project_checked(
            driver,
            &ours_s,
            "merged",
            opts,
            false,
            false,
            &mut Vec::new(),
        )?;
    }

    let reencode = |utf8: Vec<u8>| -> Vec<u8> {
        if matches!(committed.encoding, SourceEncoding::Utf8 { has_bom: false }) {
            utf8
        } else {
            SourceBuf::encode_from_utf8(&utf8, committed.encoding).unwrap_or(utf8)
        }
    };
    Ok(if unresolved.is_empty() {
        MergeResult::Clean(reencode(committed.bytes))
    } else {
        let output = if strategy == ConflictStrategy::Markers {
            render_conflict_markers(
                &mut base_s,
                &mut ours_s,
                &mut theirs_s,
                &committed.bytes,
                &committed.edits,
                &unresolved,
                format,
                opts,
            )
        } else {
            committed.bytes
        };
        MergeResult::Conflicts {
            output: reencode(output),
            conflicts: unresolved,
        }
    })
}

#[cfg(feature = "fmt-yaml")]
fn extract_yaml_doc_key<'a>(v: &'a DiffValue, key: &str) -> Option<&'a DiffValue> {
    let mut cur = v;
    for seg in key.split('.') {
        let DiffValue::Object(entries) = cur else {
            return None;
        };
        cur = entries
            .iter()
            .rev()
            .find(|(k, _)| k == seg)
            .map(|(_, val)| val)?;
    }
    Some(cur)
}

#[cfg(feature = "fmt-yaml")]
fn format_doc_conflict_block(
    base: Option<&[u8]>,
    ours: Option<&[u8]>,
    theirs: Option<&[u8]>,
    opts: &MergeOptions<'_>,
) -> Vec<u8> {
    format_marker_sections(
        opts.marker_size.clamp(1, 64),
        opts.diff3,
        (opts.ours_label.unwrap_or("ours"), ""),
        opts.base_label.unwrap_or("base"),
        opts.theirs_label.unwrap_or("theirs"),
        (ours.unwrap_or(&[]), None),
        (base.unwrap_or(&[]), None),
        (theirs.unwrap_or(&[]), None),
        FormatId::Yaml,
    )
}

#[cfg(feature = "fmt-yaml")]
fn prefix_doc_conflicts(doc_idx: usize, mut cs: Vec<MergeConflict>) -> Vec<MergeConflict> {
    for c in &mut cs {
        c.path = if c.path.is_empty() {
            format!("/{doc_idx}")
        } else {
            format!("/{doc_idx}{}", c.path)
        };
    }
    cs
}

#[cfg(feature = "fmt-yaml")]
fn lcs_match_docs(base: &[DiffValue], side: &[DiffValue]) -> Vec<Option<usize>> {
    const MAX_LCS_CELLS: usize = 1_000_000;
    let (n, m) = (base.len(), side.len());
    let Some(cells) = (n + 1).checked_mul(m + 1).filter(|&c| c <= MAX_LCS_CELLS) else {
        return (0..n).map(|i| (i < m).then_some(i)).collect();
    };
    let bh: Vec<u64> = base
        .iter()
        .map(|v| v.content_hash(DEFAULT_HASH_SEED))
        .collect();
    let sh: Vec<u64> = side
        .iter()
        .map(|v| v.content_hash(DEFAULT_HASH_SEED))
        .collect();
    let mut dp = vec![0u32; cells];
    for i in (0..n).rev() {
        for j in (0..m).rev() {
            dp[i * (m + 1) + j] = if bh[i] == sh[j] && base[i].semantically_eq(&side[j]) {
                dp[(i + 1) * (m + 1) + (j + 1)] + 1
            } else {
                dp[(i + 1) * (m + 1) + j].max(dp[i * (m + 1) + (j + 1)])
            };
        }
    }
    let mut map = vec![None; n];
    let (mut i, mut j) = (0, 0);
    while i < n && j < m {
        if bh[i] == sh[j] && base[i].semantically_eq(&side[j]) {
            map[i] = Some(j);
            i += 1;
            j += 1;
        } else if dp[(i + 1) * (m + 1) + j] >= dp[i * (m + 1) + (j + 1)] {
            i += 1;
        } else {
            j += 1;
        }
    }
    map
}

#[cfg(feature = "fmt-yaml")]
fn project_yaml_slices(
    slices: &[Vec<u8>],
    rev: &'static str,
    opts: &MergeOptions<'_>,
) -> Result<Vec<DiffValue>, MergeError> {
    let driver = driver_for_format(FormatId::Yaml)?;
    let mut vals = Vec::with_capacity(slices.len());
    for slice in slices {
        let s = EditSession::parse_encoded(slice, None, FormatId::Yaml)?;
        let mut guards = Vec::new();
        vals.push(project_checked(
            driver,
            &s,
            rev,
            opts,
            false,
            true,
            &mut guards,
        )?);
    }
    Ok(vals)
}

#[cfg(feature = "fmt-yaml")]
fn merge_yaml_multi_doc(
    base_s: &EditSession,
    ours_s: &EditSession,
    theirs_s: &EditSession,
    opts: &MergeOptions<'_>,
) -> Result<MergeResult, MergeError> {
    use crate::formats::yaml::cst::{join_document_slices_encoded, split_document_slices};

    let (b_slices, b_tail) = split_document_slices(base_s.tree());
    let (o_slices, o_tail) = split_document_slices(ours_s.tree());
    let (t_slices, t_tail) = split_document_slices(theirs_s.tree());
    let out_tail = if o_tail != b_tail { &o_tail } else { &t_tail };
    let encoding = ours_s.tree().source().encoding();

    let mut merged_slices: Vec<Vec<u8>> = Vec::new();
    let mut all_conflicts: Vec<MergeConflict> = Vec::new();
    let strategy = opts.strategy;

    if opts.array_key.is_none()
        && b_slices.len() == o_slices.len()
        && o_slices.len() == t_slices.len()
    {
        for i in 0..b_slices.len() {
            match merge_cst(
                &b_slices[i],
                &o_slices[i],
                &t_slices[i],
                FormatId::Yaml,
                opts,
            )? {
                MergeResult::Clean(bytes) => merged_slices.push(bytes),
                MergeResult::Conflicts { output, conflicts } => {
                    merged_slices.push(output);
                    all_conflicts.extend(prefix_doc_conflicts(i, conflicts));
                }
            }
        }
    } else {
        let b_vals = project_yaml_slices(&b_slices, "base", opts)?;
        let o_vals = project_yaml_slices(&o_slices, "ours", opts)?;
        let t_vals = project_yaml_slices(&t_slices, "theirs", opts)?;

        // Build aligned document triples (base_idx, ours_idx, theirs_idx).
        let mut triples: Vec<(Option<usize>, Option<usize>, Option<usize>)> = Vec::new();
        let keyed_ok = opts.array_key.is_some_and(|k| {
            b_vals.iter().all(|v| extract_yaml_doc_key(v, k).is_some())
                && o_vals.iter().all(|v| extract_yaml_doc_key(v, k).is_some())
                && t_vals.iter().all(|v| extract_yaml_doc_key(v, k).is_some())
        });
        if keyed_ok && let Some(key) = opts.array_key {
            fn build_doc_idx<'a>(
                vals: &'a [DiffValue],
                key: &str,
            ) -> Option<KeyedIndex<&'a DiffValue>> {
                KeyedIndex::build_with(
                    vals,
                    |v| {
                        let kv = extract_yaml_doc_key(v, key)?;
                        Some((kv, kv.content_hash(DEFAULT_HASH_SEED)))
                    },
                    DiffValue::semantically_eq,
                )
            }
            let o_idx_opt = build_doc_idx(&o_vals, key);
            let t_idx_opt = build_doc_idx(&t_vals, key);
            let mut o_used = vec![false; o_vals.len()];
            let mut t_used = vec![false; t_vals.len()];
            let find_key = |vals: &[DiffValue],
                            kidx: Option<&KeyedIndex<&DiffValue>>,
                            used: &[bool],
                            target: &DiffValue|
             -> Option<usize> {
                if let Some(ki) = kidx {
                    let h = target.content_hash(DEFAULT_HASH_SEED);
                    return ki
                        .find_with(h, |ek| ek.semantically_eq(target))
                        .filter(|&i| !used[i]);
                }
                vals.iter().enumerate().position(|(idx, v)| {
                    !used[idx]
                        && extract_yaml_doc_key(v, key).is_some_and(|kv| kv.semantically_eq(target))
                })
            };
            for (bi, bv) in b_vals.iter().enumerate() {
                let bk = extract_yaml_doc_key(bv, key).unwrap();
                let oi = find_key(&o_vals, o_idx_opt.as_ref(), &o_used, bk);
                let ti = find_key(&t_vals, t_idx_opt.as_ref(), &t_used, bk);
                if let Some(i) = oi {
                    o_used[i] = true;
                }
                if let Some(i) = ti {
                    t_used[i] = true;
                }
                triples.push((Some(bi), oi, ti));
            }
            for oi in 0..o_vals.len() {
                if o_used[oi] {
                    continue;
                }
                o_used[oi] = true;
                let ok = extract_yaml_doc_key(&o_vals[oi], key).unwrap();
                let ti = find_key(&t_vals, t_idx_opt.as_ref(), &t_used, ok);
                if let Some(i) = ti {
                    t_used[i] = true;
                }
                triples.push((None, Some(oi), ti));
            }
            for (ti, &used) in t_used.iter().enumerate() {
                if !used {
                    triples.push((None, None, Some(ti)));
                }
            }
        } else {
            let bo = lcs_match_docs(&b_vals, &o_vals);
            let bt = lcs_match_docs(&b_vals, &t_vals);
            let mut o_pos = 0usize;
            let mut t_pos = 0usize;
            let mut b_pos = 0usize;
            let emit_gap = |triples: &mut Vec<(Option<usize>, Option<usize>, Option<usize>)>,
                            b_range: core::ops::Range<usize>,
                            o_range: core::ops::Range<usize>,
                            t_range: core::ops::Range<usize>| {
                let (bn, on, tn) = (b_range.len(), o_range.len(), t_range.len());
                let max_n = bn.max(on).max(tn);
                for k in 0..max_n {
                    triples.push((
                        (k < bn).then_some(b_range.start + k),
                        (k < on).then_some(o_range.start + k),
                        (k < tn).then_some(t_range.start + k),
                    ));
                }
            };
            for bi in 0..b_vals.len() {
                if let (Some(oi), Some(ti)) = (bo[bi], bt[bi]) {
                    emit_gap(&mut triples, b_pos..bi, o_pos..oi, t_pos..ti);
                    triples.push((Some(bi), Some(oi), Some(ti)));
                    b_pos = bi + 1;
                    o_pos = oi + 1;
                    t_pos = ti + 1;
                }
            }
            emit_gap(
                &mut triples,
                b_pos..b_vals.len(),
                o_pos..o_vals.len(),
                t_pos..t_vals.len(),
            );
        }

        for (bi, oi, ti) in triples {
            let out_idx = merged_slices.len();
            match (bi, oi, ti) {
                (Some(b), Some(o), Some(t)) => {
                    match merge_cst(
                        &b_slices[b],
                        &o_slices[o],
                        &t_slices[t],
                        FormatId::Yaml,
                        opts,
                    )? {
                        MergeResult::Clean(bytes) => merged_slices.push(bytes),
                        MergeResult::Conflicts { output, conflicts } => {
                            merged_slices.push(output);
                            all_conflicts.extend(prefix_doc_conflicts(out_idx, conflicts));
                        }
                    }
                }
                (None, Some(o), None) => merged_slices.push(o_slices[o].clone()),
                (None, None, Some(t)) => merged_slices.push(t_slices[t].clone()),
                (Some(_), None, None) | (None, None, None) => {}
                (None, Some(o), Some(t)) => {
                    if o_vals[o].semantically_eq(&t_vals[t]) {
                        merged_slices.push(o_slices[o].clone());
                    } else {
                        match strategy {
                            ConflictStrategy::Ours => merged_slices.push(o_slices[o].clone()),
                            ConflictStrategy::Theirs => merged_slices.push(t_slices[t].clone()),
                            ConflictStrategy::Markers | ConflictStrategy::Fail => {
                                let slice = if strategy == ConflictStrategy::Markers {
                                    format_doc_conflict_block(
                                        None,
                                        Some(&o_slices[o]),
                                        Some(&t_slices[t]),
                                        opts,
                                    )
                                } else {
                                    o_slices[o].clone()
                                };
                                merged_slices.push(slice);
                                all_conflicts.push(MergeConflict {
                                    path: format!("/{out_idx}"),
                                    kind: ConflictKind::AddAdd,
                                    base: None,
                                    ours: Some(o_vals[o].clone()),
                                    theirs: Some(t_vals[t].clone()),
                                    message: format!(
                                        "both sides added different YAML documents at /{out_idx}"
                                    ),
                                });
                            }
                        }
                    }
                }
                (Some(b), None, Some(t)) => {
                    if b_vals[b].semantically_eq(&t_vals[t]) {
                        // Cleanly deleted in ours.
                    } else {
                        match strategy {
                            ConflictStrategy::Ours => {}
                            ConflictStrategy::Theirs => merged_slices.push(t_slices[t].clone()),
                            ConflictStrategy::Markers | ConflictStrategy::Fail => {
                                if strategy == ConflictStrategy::Markers {
                                    merged_slices.push(format_doc_conflict_block(
                                        Some(&b_slices[b]),
                                        None,
                                        Some(&t_slices[t]),
                                        opts,
                                    ));
                                }
                                all_conflicts.push(MergeConflict {
                                    path: format!("/{out_idx}"),
                                    kind: ConflictKind::DeleteModify,
                                    base: Some(b_vals[b].clone()),
                                    ours: None,
                                    theirs: Some(t_vals[t].clone()),
                                    message: format!("ours deleted YAML document /{out_idx} while theirs modified it"),
                                });
                            }
                        }
                    }
                }
                (Some(b), Some(o), None) => {
                    if b_vals[b].semantically_eq(&o_vals[o]) {
                        // Cleanly deleted in theirs.
                    } else {
                        match strategy {
                            ConflictStrategy::Ours => merged_slices.push(o_slices[o].clone()),
                            ConflictStrategy::Theirs => {}
                            ConflictStrategy::Markers | ConflictStrategy::Fail => {
                                let slice = if strategy == ConflictStrategy::Markers {
                                    format_doc_conflict_block(
                                        Some(&b_slices[b]),
                                        Some(&o_slices[o]),
                                        None,
                                        opts,
                                    )
                                } else {
                                    o_slices[o].clone()
                                };
                                merged_slices.push(slice);
                                all_conflicts.push(MergeConflict {
                                    path: format!("/{out_idx}"),
                                    kind: ConflictKind::DeleteModify,
                                    base: Some(b_vals[b].clone()),
                                    ours: Some(o_vals[o].clone()),
                                    theirs: None,
                                    message: format!("theirs deleted YAML document /{out_idx} while ours modified it"),
                                });
                            }
                        }
                    }
                }
            }
        }
    }

    let joined = join_document_slices_encoded(&merged_slices, out_tail, encoding);
    Ok(if all_conflicts.is_empty() {
        MergeResult::Clean(joined)
    } else {
        MergeResult::Conflicts {
            output: joined,
            conflicts: all_conflicts,
        }
    })
}

struct MergeCheckHook<'a> {
    dup_rev: Option<&'static str>,
    guard_ctx: Option<(&'a dyn CstEditDriver, &'a CstTree, &'a [TapeProvenance])>,
    build_val: bool,
    path: String,
    guards: &'a mut Vec<String>,
}

struct MergeObjState {
    base_path_len: usize,
    seen_keys: Vec<DiffValue>,
    seen_strs: BTreeSet<String>,
    tbl: Option<IndexTable>,
}

struct MergeArrState {
    base_path_len: usize,
    elem_idx: usize,
}

#[inline]
fn fmt_usize(n: usize, buf: &mut [u8; 20]) -> &str {
    core::str::from_utf8(crate::model::write::format_u64_buf(n as u64, buf)).unwrap_or("0")
}

impl super::TapeVisitHook for MergeCheckHook<'_> {
    type Err = MergeError;
    type ObjState = MergeObjState;
    type ArrState = MergeArrState;

    fn depth_err() -> Self::Err {
        MergeError::DepthExceeded
    }

    fn build_val(&self) -> bool {
        self.build_val
    }

    fn on_enter_node(&mut self, idx: usize) -> Result<(), Self::Err> {
        if let Some((drv, tree, prov)) = self.guard_ctx
            && prov
                .get(idx)
                .is_some_and(|&p| drv.is_merge_guarded(tree, p, false))
        {
            self.guards.push(self.path.clone());
        }
        Ok(())
    }

    fn on_open_object(&mut self, cap_hint: usize) -> Self::ObjState {
        MergeObjState {
            base_path_len: self.path.len(),
            seen_keys: Vec::new(),
            seen_strs: BTreeSet::new(),
            tbl: self.dup_rev.map(|_| IndexTable::new(cap_hint, 0)),
        }
    }

    fn on_object_key(
        &mut self,
        state: &mut Self::ObjState,
        key_idx: usize,
        key_val: &DiffValue,
        key_str: &str,
    ) -> Result<(), Self::Err> {
        if let Some(revision) = self.dup_rev {
            let h = key_val.content_hash(DEFAULT_HASH_SEED);
            if !state.seen_strs.insert(String::from(key_str))
                || !state
                    .tbl
                    .as_mut()
                    .unwrap()
                    .insert_unique(state.seen_keys.len(), h, |j| {
                        state.seen_keys[j].semantically_eq(key_val)
                    })
            {
                return Err(MergeError::DuplicateKey {
                    revision,
                    path: self.path.clone(),
                    key: String::from(key_str),
                });
            }
            state.seen_keys.push(key_val.clone());
        }
        push_seg(&mut self.path, key_str);
        if let Some((drv, tree, prov)) = self.guard_ctx
            && prov
                .get(key_idx)
                .is_some_and(|&p| drv.is_merge_guarded(tree, p, true))
        {
            self.guards.push(self.path.clone());
        }
        Ok(())
    }

    fn on_object_val_done(&mut self, state: &mut Self::ObjState) {
        self.path.truncate(state.base_path_len);
    }

    fn on_open_array(&mut self) -> Self::ArrState {
        MergeArrState {
            base_path_len: self.path.len(),
            elem_idx: 0,
        }
    }

    fn on_array_elem_enter(&mut self, state: &mut Self::ArrState) {
        let mut ibuf = [0u8; 20];
        push_seg(&mut self.path, fmt_usize(state.elem_idx, &mut ibuf));
        state.elem_idx += 1;
    }

    fn on_array_elem_done(&mut self, state: &mut Self::ArrState) {
        self.path.truncate(state.base_path_len);
    }
}

fn project_checked(
    driver: &dyn CstEditDriver,
    session: &EditSession,
    rev: &'static str,
    opts: &MergeOptions<'_>,
    check_guards: bool,
    build_val: bool,
    guards: &mut Vec<String>,
) -> Result<DiffValue, MergeError> {
    let dup_rev = opts.guard_duplicate_keys.then_some(rev);
    let (tape, _, prov) = if dup_rev.is_some() {
        driver.project_tape_all_keys(session.tree())?
    } else {
        session.project_tape()?
    };
    if tape.nodes().is_empty() {
        return Ok(DiffValue::Null);
    }
    let mut hook = MergeCheckHook {
        dup_rev,
        guard_ctx: check_guards.then_some((driver, session.tree(), prov.as_slice())),
        build_val,
        path: String::new(),
        guards,
    };
    super::from_tape_depth_with_hook(&tape, 0, 0, opts.max_depth, &mut hook)
}

use crate::model::pointer::push_seg;

// Recursive 3-Way Structural Merge Planner

fn build_val_keyed<'a>(items: &'a [DiffValue], key: &str) -> Option<KeyedIndex<&'a DiffValue>> {
    KeyedIndex::build_with(
        items,
        |it| {
            it.get_field(key)
                .filter(|v| v.is_scalar())
                .map(|kv| (kv, kv.content_hash(DEFAULT_HASH_SEED)))
        },
        DiffValue::semantically_eq,
    )
}

type PlannedConflict = (MergeConflict, Option<DiffOp>, Option<(Vec<String>, usize)>);

struct MergePlan<'a> {
    opts: &'a MergeOptions<'a>,
    clean_ops: Vec<DiffOp>,
    clean_rems: Vec<(Vec<String>, usize)>,
    conflicts: Vec<PlannedConflict>,
}

impl<'a> MergePlan<'a> {
    fn new(opts: &'a MergeOptions<'a>) -> Self {
        Self {
            opts,
            clean_ops: Vec::new(),
            clean_rems: Vec::new(),
            conflicts: Vec::new(),
        }
    }

    fn finalize(
        self,
        strategy: ConflictStrategy,
    ) -> (Vec<DiffOp>, Vec<MergeConflict>, Vec<String>) {
        let rem_path =
            |(p, i): &(Vec<String>, usize)| join_pointer(&encode_pointer(p), &format!("{i}"));
        let all_touched: Vec<String> = self
            .clean_ops
            .iter()
            .map(|op| String::from(op.path()))
            .chain(self.clean_rems.iter().map(rem_path))
            .chain(self.conflicts.iter().map(|(c, _, _)| c.path.clone()))
            .collect();
        let (mut ops, mut rems, mut unresolved) = (self.clean_ops, self.clean_rems, Vec::new());
        for (conflict, theirs_op, theirs_rem) in self.conflicts {
            match strategy {
                ConflictStrategy::Ours => {}
                ConflictStrategy::Theirs => {
                    ops.extend(theirs_op);
                    rems.extend(theirs_rem);
                }
                ConflictStrategy::Fail | ConflictStrategy::Markers => unresolved.push(conflict),
            }
        }
        rems.sort_unstable_by(|a, b| {
            Reverse(a.0.len())
                .cmp(&Reverse(b.0.len()))
                .then_with(|| a.0.cmp(&b.0))
                .then_with(|| b.1.cmp(&a.1))
        });
        ops.extend(rems.iter().map(|r| DiffOp::Remove { path: rem_path(r) }));
        if !unresolved.is_empty() && !rems.is_empty() {
            for c in &mut unresolved {
                if let Ok(mut segs) = decode_pointer(&c.path) {
                    for (parent, r_idx) in &rems {
                        if segs.len() > parent.len()
                            && segs.starts_with(parent)
                            && let Some(idx) = parse_array_index(&segs[parent.len()])
                            && idx > *r_idx
                        {
                            segs[parent.len()] = format!("{}", idx - 1);
                        }
                    }
                    c.path = encode_pointer(&segs);
                }
            }
        }
        (ops, unresolved, all_touched)
    }

    fn push_conflict(
        &mut self,
        path: &str,
        kind: ConflictKind,
        [base, ours, theirs]: [Option<&DiffValue>; 3],
        message: String,
        theirs_rem: Option<(Vec<String>, usize)>,
    ) {
        let theirs_op = theirs_rem
            .is_none()
            .then(|| make_transition_op(path, ours, theirs))
            .flatten();
        self.push_conflict_with_op(
            path,
            kind,
            [base, ours, theirs],
            message,
            theirs_op,
            theirs_rem,
        );
    }

    fn push_conflict_with_op(
        &mut self,
        path: &str,
        kind: ConflictKind,
        [base, ours, theirs]: [Option<&DiffValue>; 3],
        message: String,
        theirs_op: Option<DiffOp>,
        theirs_rem: Option<(Vec<String>, usize)>,
    ) {
        self.conflicts.push((
            MergeConflict {
                path: path.into(),
                kind,
                base: base.cloned(),
                ours: ours.cloned(),
                theirs: theirs.cloned(),
                message,
            },
            theirs_op,
            theirs_rem,
        ));
    }

    fn merge_node<'v>(
        &mut self,
        root_path: &str,
        base: Option<&'v DiffValue>,
        ours: Option<&'v DiffValue>,
        theirs: Option<&'v DiffValue>,
        root_depth: usize,
    ) -> Result<(), MergeError> {
        #[derive(Clone, Copy)]
        enum Seg<'v> {
            Key(&'v str),
            Index(usize),
        }
        struct KeyedConflictData<'v> {
            idx: usize,
            kind: ConflictKind,
            nodes: [Option<&'v DiffValue>; 3],
            message: String,
            theirs_rem: Option<(Vec<String>, usize)>,
        }
        struct KeyedTailData<'v> {
            base: &'v [DiffValue],
            bm: Option<KeyedIndex<&'v DiffValue>>,
            om: KeyedIndex<&'v DiffValue>,
            theirs: &'v [DiffValue],
            tm: KeyedIndex<&'v DiffValue>,
        }
        enum MergeTask<'v> {
            TruncPath(usize),
            Node {
                seg: Option<Seg<'v>>,
                base: Option<&'v DiffValue>,
                ours: Option<&'v DiffValue>,
                theirs: Option<&'v DiffValue>,
                depth: usize,
            },
            KeyedConflict(Box<KeyedConflictData<'v>>),
            KeyedTail(Box<KeyedTailData<'v>>),
        }

        let find = |idx: &KeyedIndex<&DiffValue>, k: &DiffValue, h: u64| {
            idx.find_with(h, |ek| ek.semantically_eq(k))
        };

        let mut ibuf = [0u8; 20];
        let mut path = String::from(root_path);
        let mut tasks = vec![MergeTask::Node {
            seg: None,
            base,
            ours,
            theirs,
            depth: root_depth,
        }];
        while let Some(task) = tasks.pop() {
            match task {
                MergeTask::TruncPath(len) => path.truncate(len),
                MergeTask::KeyedConflict(c) => {
                    let ep = join_pointer(&path, fmt_usize(c.idx, &mut ibuf));
                    self.push_conflict(&ep, c.kind, c.nodes, c.message, c.theirs_rem);
                }
                MergeTask::KeyedTail(t) => {
                    let bm_ref = t.bm.as_ref().unwrap_or(&t.om);
                    for (t_idx, &(tk, th)) in t.tm.keys.iter().enumerate() {
                        if find(&t.om, tk, th).is_some() {
                            continue;
                        }
                        let tv = &t.theirs[t_idx];
                        if let Some(bi) = find(bm_ref, tk, th) {
                            if !tv.semantically_eq(&t.base[bi]) {
                                let cpath = join_pointer(&path, fmt_usize(bi, &mut ibuf));
                                self.push_conflict_with_op(
                                    &cpath,
                                    ConflictKind::DeleteModify,
                                    [Some(&t.base[bi]), None, Some(tv)],
                                    format!(
                                        "ours deleted keyed item in {path:?} while theirs modified it"
                                    ),
                                    Some(DiffOp::Add {
                                        path: join_pointer(&path, "-"),
                                        value: tv.clone(),
                                    }),
                                    None,
                                );
                            }
                        } else {
                            self.clean_ops.push(DiffOp::Add {
                                path: join_pointer(&path, "-"),
                                value: tv.clone(),
                            });
                        }
                    }
                }
                MergeTask::Node {
                    seg,
                    base,
                    ours,
                    theirs,
                    depth,
                } => {
                    if depth > self.opts.max_depth {
                        return Err(MergeError::DepthExceeded);
                    }
                    if let Some(seg) = seg {
                        let saved = path.len();
                        match seg {
                            Seg::Key(k) => push_seg(&mut path, k),
                            Seg::Index(i) => push_seg(&mut path, fmt_usize(i, &mut ibuf)),
                        }
                        tasks.push(MergeTask::TruncPath(saved));
                    }
                    if opt_eq(ours, theirs) || opt_eq(theirs, base) {
                        continue;
                    }
                    let ours_unchanged = opt_eq(ours, base);
                    let (kind, msg) = match (base, ours, theirs) {
                        (
                            Some(DiffValue::Object(bo)),
                            Some(DiffValue::Object(oo)),
                            Some(DiffValue::Object(to)),
                        ) => {
                            let bo_eff = if ours_unchanged { oo } else { bo };
                            let mb: BTreeMap<_, _> =
                                bo_eff.iter().map(|(k, v)| (k.as_str(), v)).collect();
                            let mo: BTreeMap<_, _> =
                                oo.iter().map(|(k, v)| (k.as_str(), v)).collect();
                            let mt: BTreeMap<_, _> =
                                to.iter().map(|(k, v)| (k.as_str(), v)).collect();
                            let mut seen = BTreeSet::new();
                            let mark = tasks.len();
                            for (k, _) in oo.iter().chain(bo_eff).chain(to) {
                                let ks = k.as_str();
                                if seen.insert(ks) {
                                    let (bv, ov, tv) = (
                                        mb.get(ks).copied(),
                                        mo.get(ks).copied(),
                                        mt.get(ks).copied(),
                                    );
                                    if depth + 1 > self.opts.max_depth {
                                        return Err(MergeError::DepthExceeded);
                                    }
                                    if opt_eq(ov, tv) || opt_eq(tv, bv) {
                                        continue;
                                    }
                                    tasks.push(MergeTask::Node {
                                        seg: Some(Seg::Key(ks)),
                                        base: bv,
                                        ours: ov,
                                        theirs: tv,
                                        depth: depth + 1,
                                    });
                                }
                            }
                            tasks[mark..].reverse();
                            continue;
                        }
                        (
                            Some(DiffValue::Array(ba)),
                            Some(DiffValue::Array(oa)),
                            Some(DiffValue::Array(ta)),
                        ) => {
                            if let Some(k) = self.opts.array_key
                                && let (Some(om), Some(tm)) =
                                    (build_val_keyed(oa, k), build_val_keyed(ta, k))
                                && let Some(bm) = if ours_unchanged {
                                    Some(None)
                                } else {
                                    build_val_keyed(ba, k).map(Some)
                                }
                            {
                                let arr_segs = decode_pointer(&path)?;
                                let (b_slice, bm_ref) = bm
                                    .as_ref()
                                    .map_or((oa.as_slice(), &om), |m| (ba.as_slice(), m));
                                let mark = tasks.len();
                                for (o_idx, &(ok, oh)) in om.keys.iter().enumerate() {
                                    let (b, t, ov) = (
                                        find(bm_ref, ok, oh).map(|i| &b_slice[i]),
                                        find(&tm, ok, oh).map(|i| &ta[i]),
                                        &oa[o_idx],
                                    );
                                    match (b, t) {
                                        (Some(bv), Some(tv)) => {
                                            if depth + 1 > self.opts.max_depth {
                                                return Err(MergeError::DepthExceeded);
                                            }
                                            if opt_eq(Some(ov), Some(tv))
                                                || opt_eq(Some(tv), Some(bv))
                                            {
                                                continue;
                                            }
                                            tasks.push(MergeTask::Node {
                                                seg: Some(Seg::Index(o_idx)),
                                                base: Some(bv),
                                                ours: Some(ov),
                                                theirs: Some(tv),
                                                depth: depth + 1,
                                            });
                                        }
                                        (Some(bv), None) if ov.semantically_eq(bv) => {
                                            self.clean_rems.push((arr_segs.clone(), o_idx));
                                        }
                                        (Some(bv), None) => {
                                            let ep =
                                                join_pointer(&path, fmt_usize(o_idx, &mut ibuf));
                                            tasks.push(MergeTask::KeyedConflict(Box::new(
                                                KeyedConflictData {
                                                    idx: o_idx,
                                                    kind: ConflictKind::DeleteModify,
                                                    nodes: [Some(bv), Some(ov), None],
                                                    message: format!(
                                                        "ours modified keyed item at {ep:?} while theirs deleted it"
                                                    ),
                                                    theirs_rem: Some((arr_segs.clone(), o_idx)),
                                                },
                                            )));
                                        }
                                        (None, Some(tv)) if !ov.semantically_eq(tv) => {
                                            let ep =
                                                join_pointer(&path, fmt_usize(o_idx, &mut ibuf));
                                            tasks.push(MergeTask::KeyedConflict(Box::new(
                                                KeyedConflictData {
                                                    idx: o_idx,
                                                    kind: ConflictKind::AddAdd,
                                                    nodes: [None, Some(ov), Some(tv)],
                                                    message: format!(
                                                        "both sides added keyed item at {ep:?} with different values"
                                                    ),
                                                    theirs_rem: None,
                                                },
                                            )));
                                        }
                                        _ => {}
                                    }
                                }
                                tasks.push(MergeTask::KeyedTail(Box::new(KeyedTailData {
                                    base: b_slice,
                                    bm,
                                    om,
                                    theirs: ta,
                                    tm,
                                })));
                                tasks[mark..].reverse();
                                continue;
                            }
                            if ours_unchanged {
                                self.clean_ops
                                    .extend(make_transition_op(&path, ours, theirs));
                                continue;
                            }
                            (
                                ConflictKind::ArrayConcurrentEdit,
                                format!(
                                    "concurrent edits to ordered array at {path:?} (configure array_key for keyed merge)"
                                ),
                            )
                        }
                        _ if ours_unchanged => {
                            self.clean_ops
                                .extend(make_transition_op(&path, ours, theirs));
                            continue;
                        }
                        (Some(_), None, Some(_)) => (
                            ConflictKind::DeleteModify,
                            format!("ours deleted {path:?} while theirs modified it"),
                        ),
                        (Some(_), Some(_), None) => (
                            ConflictKind::DeleteModify,
                            format!("ours modified {path:?} while theirs deleted it"),
                        ),
                        (None, Some(_), Some(_)) => (
                            ConflictKind::AddAdd,
                            format!("both ours and theirs added {path:?} with different values"),
                        ),
                        (Some(bv), Some(ov), Some(tv))
                            if bv.kind_tag() != ov.kind_tag() || ov.kind_tag() != tv.kind_tag() =>
                        {
                            (
                                ConflictKind::TypeChange,
                                format!("conflicting structural type change at {path:?}"),
                            )
                        }
                        (Some(_), Some(_), Some(_)) => (
                            ConflictKind::ModifyModify,
                            format!("both ours and theirs modified {path:?} to different values"),
                        ),
                        _ => continue,
                    };
                    self.push_conflict(&path, kind, [base, ours, theirs], msg, None);
                }
            }
        }
        Ok(())
    }
}

fn make_transition_op(
    path: &str,
    ours: Option<&DiffValue>,
    theirs: Option<&DiffValue>,
) -> Option<DiffOp> {
    let path = String::from(path);
    match (ours, theirs) {
        (Some(ov), Some(tv)) => Some(DiffOp::Replace {
            path,
            old_value: Some(ov.clone()),
            value: tv.clone(),
        }),
        (None, Some(tv)) => Some(DiffOp::Add {
            path,
            value: tv.clone(),
        }),
        (Some(_), None) => Some(DiffOp::Remove { path }),
        (None, None) => None,
    }
}

#[inline]
fn opt_eq(a: Option<&DiffValue>, b: Option<&DiffValue>) -> bool {
    a.zip(b)
        .map_or(a.is_none() && b.is_none(), |(x, y)| x.semantically_eq(y))
}

// Git-Style Conflict Marker Rendering (zero extra CST parse via live ours_s + edit offset map)

fn remap_token_span(lo: usize, hi: usize, edits: &[TextEdit]) -> Option<(usize, usize)> {
    if lo >= hi {
        return None;
    }
    let mut lo_delta = 0isize;
    let mut idx = 0;
    for e in edits {
        if e.end <= lo {
            lo_delta += e.replacement.len() as isize - (e.end - e.start) as isize;
            idx += 1;
        } else if e.start <= lo {
            return None;
        } else {
            break;
        }
    }
    let mut hi_delta = lo_delta;
    for e in &edits[idx..] {
        if e.end < hi {
            hi_delta += e.replacement.len() as isize - (e.end - e.start) as isize;
        } else if e.start < hi {
            return None;
        } else {
            break;
        }
    }
    let rs = lo.checked_add_signed(lo_delta)?;
    let re = hi.checked_add_signed(hi_delta)?;
    (rs < re).then_some((rs, re))
}

fn build_token_render_offsets(tree: &CstTree) -> Vec<(usize, usize)> {
    let tlen = |ps: &[crate::model::cst::TriviaPiece]| -> usize {
        ps.iter().map(|p| p.as_span_ref().len() as usize).sum()
    };
    let mut offsets = vec![(0usize, 0usize); tree.tokens().len()];
    let mut pos = 0usize;
    let Ok(root) = ChildId::node(tree.root()) else {
        return offsets;
    };
    let mut stack = vec![root];
    while let Some(cid) = stack.pop() {
        if let Some(tid) = cid.as_token() {
            let (lead, body, trail) = (
                tlen(tree.leading_trivia(tid)),
                tree.token_bytes(tid).len(),
                tlen(tree.trailing_trivia(tid)),
            );
            let idx = tid.0 as usize;
            if idx < offsets.len() {
                offsets[idx] = (pos + lead, pos + lead + body);
            }
            pos += lead + body + trail;
        } else if let Some(nid) = cid.as_node() {
            stack.extend(tree.children_of(nid).iter().rev().copied());
        }
    }
    offsets
}

#[allow(clippy::too_many_arguments)]
fn render_conflict_markers(
    base_s: &mut EditSession,
    ours_s: &mut EditSession,
    theirs_s: &mut EditSession,
    src: &[u8],
    edits: &[TextEdit],
    conflicts: &[MergeConflict],
    format: FormatId,
    opts: &MergeOptions<'_>,
) -> Vec<u8> {
    let effective_fmt = opts.edit_options.target_format.unwrap_or(format);
    let cross_spec = effective_fmt != format;
    let use_native_branch_lines = !cross_spec
        && opts.array_key.is_none()
        && !matches!(format, FormatId::Json | FormatId::Jsonc | FormatId::Json5);
    let mut base_bytes: Option<Vec<u8>> = None;
    let mut theirs_bytes: Option<Vec<u8>> = None;
    let mut base_offsets: Option<Vec<(usize, usize)>> = None;
    let mut ours_offsets: Option<Vec<(usize, usize)>> = None;
    let mut theirs_offsets: Option<Vec<(usize, usize)>> = None;
    let branch_slice = |sess: &mut EditSession,
                        bytes_slot: &mut Option<Vec<u8>>,
                        cache: &mut Option<Vec<(usize, usize)>>,
                        path: &str|
     -> Vec<u8> {
        if !use_native_branch_lines {
            return Vec::new();
        }
        let bytes = bytes_slot.get_or_insert_with(|| sess.tree().source().as_bytes().to_vec());
        locate_conflict_line_range(sess, bytes, &[], cache, path)
            .map(|(s, e)| bytes[s..e].to_vec())
            .unwrap_or_default()
    };
    let (mut placed_items, mut unplaced) = (Vec::new(), Vec::new());
    for c in conflicts {
        let placed = if cross_spec {
            None
        } else {
            locate_conflict_line_range(ours_s, src, edits, &mut ours_offsets, &c.path)
        };
        let slice_native = placed.is_some() || c.ours.is_none();
        let mut base_sl = if opts.diff3 && slice_native {
            branch_slice(base_s, &mut base_bytes, &mut base_offsets, &c.path)
        } else {
            Vec::new()
        };
        let mut theirs_sl = if slice_native {
            branch_slice(theirs_s, &mut theirs_bytes, &mut theirs_offsets, &c.path)
        } else {
            Vec::new()
        };
        if placed.is_none()
            && !cross_spec
            && c.ours.is_none()
            && opts.array_key.is_some()
            && effective_fmt == FormatId::Yaml
            && let Some(parent_ptr) = parent_pointer(&c.path)
            && let Some((_, pe)) =
                locate_conflict_line_range(ours_s, src, edits, &mut ours_offsets, &parent_ptr)
        {
            let indent = detect_yaml_seq_item_indent(src, pe);
            if base_sl.is_empty()
                && opts.diff3
                && let Some(bv) = &c.base
            {
                base_sl = format_yaml_seq_item(bv, &indent);
            }
            if theirs_sl.is_empty()
                && let Some(tv) = &c.theirs
            {
                theirs_sl = format_yaml_seq_item(tv, &indent);
            }
            placed_items.push((pe, pe, c, base_sl, theirs_sl));
            continue;
        }
        if c.ours.is_none()
            && opts.diff3
            && c.base.is_some()
            && c.theirs.is_some()
            && base_sl.is_empty() != theirs_sl.is_empty()
        {
            base_sl.clear();
            theirs_sl.clear();
        }
        match placed {
            Some((s, e)) => placed_items.push((s, e, c, base_sl, theirs_sl)),
            None => unplaced.push((c, base_sl, theirs_sl)),
        }
    }
    placed_items.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| b.1.cmp(&a.1)));
    let (mut out, mut cursor) = (Vec::with_capacity(src.len() + conflicts.len() * 96), 0usize);
    let mut prev_emitted_empty: Option<usize> = None;
    for (s, e, c, base_sl, theirs_sl) in placed_items {
        if s < cursor || (s == e && prev_emitted_empty == Some(s)) {
            unplaced.push((c, Vec::new(), Vec::new()));
            continue;
        }
        out.extend_from_slice(&src[cursor..s]);
        out.extend_from_slice(&format_marker_block(
            c,
            &base_sl,
            &src[s..e],
            &theirs_sl,
            effective_fmt,
            opts,
        ));
        cursor = e;
        if s == e {
            prev_emitted_empty = Some(s);
        }
    }
    out.extend_from_slice(&src[cursor..]);
    if !unplaced.is_empty() && !out.is_empty() && !out.ends_with(b"\n") {
        out.push(b'\n');
    }
    for (c, base_sl, theirs_sl) in unplaced {
        out.extend_from_slice(&format_marker_block(
            c,
            &base_sl,
            b"",
            &theirs_sl,
            effective_fmt,
            opts,
        ));
    }
    out
}

#[inline]
fn entry_or_self(tree: &CstTree, cur: crate::model::cst::NodeId) -> crate::model::cst::NodeId {
    let p = tree.parent_of(cur);
    if !p.is_none() && tree.kind_of(p).is_some_and(SyntaxKind::is_entry_or_item) {
        p
    } else {
        cur
    }
}

fn locate_conflict_line_range(
    session: &mut EditSession,
    src: &[u8],
    edits: &[TextEdit],
    offset_cache: &mut Option<Vec<(usize, usize)>>,
    pointer: &str,
) -> Option<(usize, usize)> {
    let (_, cur) = resolve_cst_steps(session, &decode_pointer(pointer).ok()?, pointer).ok()?;
    let t = session.tree();
    let target = entry_or_self(t, cur);
    let (ft, lt) = (t.first_token(target)?, t.last_token(target)?);
    let (lo, hi) = (t.token(ft)?.span, t.token(lt)?.span);
    let (s, e) = if !lo.is_synth()
        && !hi.is_synth()
        && let Some((rs, re)) = remap_token_span(lo.offset() as usize, hi.end(), edits)
    {
        (rs, re)
    } else if session.format() == FormatId::Html && !edits.is_empty() {
        return None;
    } else {
        let offsets = offset_cache.get_or_insert_with(|| build_token_render_offsets(t));
        (offsets.get(ft.0 as usize)?.0, offsets.get(lt.0 as usize)?.1)
    };
    let (s, e) = (s.min(src.len()), e.min(src.len()));
    let ls = src[..s]
        .iter()
        .rposition(|&b| b == b'\n')
        .map_or(0, |i| i + 1);
    let le = if e > s && src.get(e - 1) == Some(&b'\n') {
        e
    } else {
        src[e..]
            .iter()
            .position(|&b| b == b'\n')
            .map_or(src.len(), |r| e + r + 1)
    };
    Some((ls, le))
}

fn parent_pointer(ptr: &str) -> Option<String> {
    let segs = decode_pointer(ptr).ok()?;
    if segs.is_empty() {
        return None;
    }
    Some(encode_pointer(&segs[..segs.len() - 1]))
}

fn detect_yaml_seq_item_indent(src: &[u8], container_end: usize) -> Vec<u8> {
    let before = &src[..container_end.min(src.len())];
    let trimmed = before.strip_suffix(b"\n").unwrap_or(before);
    let line_start = trimmed
        .iter()
        .rposition(|&b| b == b'\n')
        .map_or(0, |i| i + 1);
    let last_line = &trimmed[line_start..];
    let ws_len = last_line.iter().take_while(|&&b| b == b' ').count();
    if last_line[ws_len..].starts_with(b"- ") || last_line[ws_len..] == *b"-" {
        return vec![b' '; ws_len];
    }
    // Walk up lines inside the container to find an existing `- ` item indent.
    for line in trimmed.split(|&b| b == b'\n').rev().take(32) {
        let w = line.iter().take_while(|&&b| b == b' ').count();
        if line[w..].starts_with(b"- ") {
            return vec![b' '; w];
        }
    }
    vec![b' '; ws_len.saturating_add(2)]
}

fn format_yaml_seq_item(v: &DiffValue, indent: &[u8]) -> Vec<u8> {
    let raw = format_conflict_value(v, FormatId::Yaml);
    let body = raw.strip_suffix(b"\n").unwrap_or(&raw);
    let mut out = Vec::with_capacity(body.len() + indent.len() * 4 + 4);
    for (i, line) in body.split(|&b| b == b'\n').enumerate() {
        out.extend_from_slice(indent);
        if i == 0 {
            out.extend_from_slice(b"- ");
        } else {
            out.extend_from_slice(b"  ");
        }
        out.extend_from_slice(line);
        out.push(b'\n');
    }
    out
}

type CommentMap = BTreeMap<String, (Option<String>, Option<String>)>;

fn strip_comment_delim(raw: &[u8]) -> Option<String> {
    let s = core::str::from_utf8(raw)
        .ok()?
        .trim_end_matches(['\r', '\n']);
    let body = s
        .strip_prefix("//")
        .or_else(|| s.strip_prefix('#'))
        .or_else(|| s.strip_prefix(';'))
        .or_else(|| s.strip_prefix("--"))
        .map(|rest| rest.strip_prefix(' ').unwrap_or(rest))
        .or_else(|| s.strip_prefix("/*")?.strip_suffix("*/").map(str::trim))?;
    Some(String::from(body))
}

fn tree_has_comments(tree: &CstTree) -> bool {
    (0..tree.tokens().len() as u32).any(|i| {
        let tid = crate::model::cst::tree::TokenId(i);
        tree.leading_trivia(tid)
            .iter()
            .chain(tree.trailing_trivia(tid))
            .any(|p| p.kind().is_comment())
    })
}

fn extract_node_comments(
    tree: &CstTree,
    cur: crate::model::cst::NodeId,
) -> (Option<String>, Option<String>) {
    use crate::model::cst::trivia::{classify_inline_trailing, classify_item_leading};
    let target = entry_or_self(tree, cur);
    let head = tree.first_token(target).and_then(|ft| {
        let lead = tree.leading_trivia(ft);
        let sp = classify_item_leading(lead);
        if !sp.has_attached_comment {
            return None;
        }
        let mut lines = Vec::new();
        for piece in &lead[sp.detached_end..] {
            if piece.kind().is_comment()
                && let Some(text) = strip_comment_delim(tree.trivia_bytes(*piece))
            {
                lines.push(text);
            }
        }
        (!lines.is_empty()).then(|| lines.join("\n"))
    });
    let inline = tree.last_token(target).and_then(|lt| {
        let trail = tree.trailing_trivia(lt);
        let sp = classify_inline_trailing(trail);
        let ci = sp.inline_comment_start?;
        strip_comment_delim(tree.trivia_bytes(trail[ci]))
    });
    (head, inline)
}

fn collect_session_comments(
    session: &mut EditSession,
    val: &DiffValue,
    max_depth: usize,
) -> CommentMap {
    let mut map = CommentMap::new();
    if !tree_has_comments(session.tree()) {
        return map;
    }
    let Ok(driver) = driver_for_format(session.format()) else {
        return map;
    };
    let Ok(root_nid) = session.resolve(crate::ops::edit::EditTarget::Path(&[])) else {
        return map;
    };
    let Some(root_nid) = root_nid.as_node() else {
        return map;
    };
    let mut stack: Vec<(String, crate::model::cst::NodeId, &DiffValue, usize)> =
        vec![(String::new(), root_nid, val, 0)];
    while let Some((path, nid, v, depth)) = stack.pop() {
        if depth > max_depth {
            continue;
        }
        if !path.is_empty() {
            let c = extract_node_comments(session.tree(), nid);
            if c.0.is_some() || c.1.is_some() {
                map.insert(path.clone(), c);
            }
        }
        match v {
            DiffValue::Object(entries) => {
                for (k, cv) in entries {
                    let step = crate::ops::edit::EditStep::Key(k.as_str());
                    if let Ok(cnid) = driver.resolve_step(session.tree_mut(), nid, step) {
                        let mut np = path.clone();
                        push_seg(&mut np, k);
                        stack.push((np, cnid, cv, depth + 1));
                    }
                }
            }
            DiffValue::Array(items) => {
                let mut ibuf = [0u8; 20];
                for (i, cv) in items.iter().enumerate() {
                    let step = crate::ops::edit::EditStep::Index(i);
                    if let Ok(cnid) = driver.resolve_step(session.tree_mut(), nid, step) {
                        let mut np = path.clone();
                        push_seg(&mut np, fmt_usize(i, &mut ibuf));
                        stack.push((np, cnid, cv, depth + 1));
                    }
                }
            }
            _ => {}
        }
    }
    map
}

fn reconcile_theirs_comments(
    ours_s: &mut EditSession,
    base_c: &CommentMap,
    ours_c: &CommentMap,
    theirs_c: &CommentMap,
    unresolved: &[MergeConflict],
    ops: &[DiffOp],
) {
    use crate::model::cst::driver::FactEdit;
    use crate::ops::edit::EditTarget;
    let conflict_paths: BTreeSet<&str> = unresolved.iter().map(|c| c.path.as_str()).collect();
    // Skip reconciling comments under arrays whose element indices shifted via Add/Remove/Move.
    let shifted_arrays: BTreeSet<&str> = ops
        .iter()
        .filter_map(|op| match op {
            DiffOp::Add { path, .. } | DiffOp::Remove { path } | DiffOp::Move { path, .. } => {
                let (parent, tail) = path.rsplit_once('/')?;
                (tail == "-" || tail.bytes().all(|b| b.is_ascii_digit())).then_some(parent)
            }
            _ => None,
        })
        .collect();
    let mut all_paths: BTreeSet<&str> = BTreeSet::new();
    all_paths.extend(base_c.keys().map(String::as_str));
    all_paths.extend(ours_c.keys().map(String::as_str));
    all_paths.extend(theirs_c.keys().map(String::as_str));
    for path in all_paths {
        if conflict_paths.contains(path)
            || shifted_arrays
                .iter()
                .any(|arr| path.starts_with(arr) && path.as_bytes().get(arr.len()) == Some(&b'/'))
        {
            continue;
        }
        let (bh, bi) = base_c
            .get(path)
            .map_or((None, None), |(h, i)| (h.as_deref(), i.as_deref()));
        let (oh, oi) = ours_c
            .get(path)
            .map_or((None, None), |(h, i)| (h.as_deref(), i.as_deref()));
        let (th, ti) = theirs_c
            .get(path)
            .map_or((None, None), |(h, i)| (h.as_deref(), i.as_deref()));
        let target_cid = |s: &mut EditSession| -> Option<crate::model::cst::ChildId> {
            let segs = decode_pointer(path).ok()?;
            let (_, nid) = resolve_cst_steps(s, &segs, path).ok()?;
            crate::model::cst::ChildId::node(nid).ok()
        };
        if oh == bh
            && let Some(txt) = th
            && th != bh
            && let Some(cid) = target_cid(ours_s)
        {
            let _ = ours_s.set_fact(
                EditTarget::Node(cid),
                FactEdit::HeadComment(String::from(txt)),
            );
        }
        if oi == bi
            && let Some(txt) = ti
            && ti != bi
            && let Some(cid) = target_cid(ours_s)
        {
            let _ = ours_s.set_fact(
                EditTarget::Node(cid),
                FactEdit::InlineComment(String::from(txt)),
            );
        }
    }
}

fn format_conflict_value(v: &DiffValue, format: FormatId) -> Vec<u8> {
    #[cfg(not(feature = "__columnar"))]
    let _ = format;
    #[cfg(feature = "__columnar")]
    if !matches!(format, FormatId::Json | FormatId::Jsonc | FormatId::Json5)
        && let Ok(mut w) = crate::formats::dispatch::make_tree_writer(
            format,
            crate::model::write::WriteOptions::default(),
        )
    {
        let mut buf = Vec::new();
        if w.write_scalar(&v.to_scalar(), &mut buf).is_ok() && w.finish(&mut buf).is_ok() {
            if !buf.ends_with(b"\n") {
                buf.push(b'\n');
            }
            return buf;
        }
    }
    let mut out = v.to_display_json().into_bytes();
    out.push(b'\n');
    out
}

#[allow(clippy::too_many_arguments)]
fn format_marker_sections(
    n: usize,
    diff3: bool,
    (ours_label, ours_path): (&str, &str),
    base_label: &str,
    theirs_label: &str,
    (ours_slice, ours_val): (&[u8], Option<&DiffValue>),
    (base_slice, base_val): (&[u8], Option<&DiffValue>),
    (theirs_slice, theirs_val): (&[u8], Option<&DiffValue>),
    format: FormatId,
) -> Vec<u8> {
    let mut b = Vec::new();
    let push_section = |out: &mut Vec<u8>, slice: &[u8], val: Option<&DiffValue>| {
        if !slice.is_empty() {
            out.extend_from_slice(slice);
            if !slice.ends_with(b"\n") {
                out.push(b'\n');
            }
        } else if let Some(v) = val {
            out.extend_from_slice(&format_conflict_value(v, format));
        }
    };
    let push_hdr = |out: &mut Vec<u8>, ch: u8, label: &str, path: &str| {
        out.extend(core::iter::repeat_n(ch, n));
        if !label.is_empty() {
            out.push(b' ');
            out.extend_from_slice(label.as_bytes());
        }
        if !path.is_empty() {
            out.extend_from_slice(b" (");
            out.extend_from_slice(path.as_bytes());
            out.push(b')');
        }
        out.push(b'\n');
    };
    push_hdr(&mut b, b'<', ours_label, ours_path);
    push_section(&mut b, ours_slice, ours_val);
    if diff3 {
        push_hdr(&mut b, b'|', base_label, "");
        push_section(&mut b, base_slice, base_val);
    }
    push_hdr(&mut b, b'=', "", "");
    push_section(&mut b, theirs_slice, theirs_val);
    push_hdr(&mut b, b'>', theirs_label, "");
    b
}

fn format_marker_block(
    c: &MergeConflict,
    base_slice: &[u8],
    ours_slice: &[u8],
    theirs_slice: &[u8],
    format: FormatId,
    opts: &MergeOptions<'_>,
) -> Vec<u8> {
    format_marker_sections(
        opts.marker_size.clamp(1, 64),
        opts.diff3,
        (opts.ours_label.unwrap_or("ours"), &c.path),
        opts.base_label.unwrap_or("base"),
        opts.theirs_label.unwrap_or("theirs"),
        (ours_slice, c.ours.as_ref()),
        (base_slice, c.base.as_ref()),
        (theirs_slice, c.theirs.as_ref()),
        format,
    )
}

#[cfg(all(test, feature = "fmt-json"))]
mod tests {
    use super::*;

    fn marker_opts(diff3: bool) -> MergeOptions<'static> {
        MergeOptions {
            strategy: ConflictStrategy::Markers,
            diff3,
            ..MergeOptions::default()
        }
    }

    fn merge_clean(
        b: &[u8],
        o: &[u8],
        t: &[u8],
        fmt: FormatId,
        opts: &MergeOptions<'_>,
    ) -> Vec<u8> {
        match merge_cst(b, o, t, fmt, opts).unwrap() {
            MergeResult::Clean(out) => out,
            other => panic!("expected Clean merge, got {other:?}"),
        }
    }

    fn merge_conflicts(
        b: &[u8],
        o: &[u8],
        t: &[u8],
        fmt: FormatId,
        opts: &MergeOptions<'_>,
    ) -> (String, Vec<MergeConflict>) {
        match merge_cst(b, o, t, fmt, opts).unwrap() {
            MergeResult::Conflicts { output, conflicts } => {
                (String::from_utf8(output).unwrap(), conflicts)
            }
            other => panic!("expected Conflicts merge, got {other:?}"),
        }
    }

    fn render_markers_for_test(
        raw: &[u8],
        ours_s: &mut EditSession,
        rendered: &[u8],
        edits: &[TextEdit],
        conflicts: &[MergeConflict],
        fmt: FormatId,
        opts: &MergeOptions<'_>,
    ) -> String {
        let mut base_s = EditSession::parse(raw, fmt).unwrap();
        let mut theirs_s = EditSession::parse(raw, fmt).unwrap();
        let marked = render_conflict_markers(
            &mut base_s,
            ours_s,
            &mut theirs_s,
            rendered,
            edits,
            conflicts,
            fmt,
            opts,
        );
        String::from_utf8(marked).unwrap()
    }

    fn marker_span<'a>(text: &'a str, path: &str) -> (usize, usize, &'a str) {
        let hdr = format!("<<<<<<< ours ({path})\n");
        let start = text
            .find(&hdr)
            .unwrap_or_else(|| panic!("missing `{hdr}` in:\n{text}"));
        let tail = ">>>>>>> theirs\n";
        let end = text[start..]
            .find(tail)
            .map(|r| start + r)
            .unwrap_or_else(|| panic!("missing `{tail}` in:\n{text}"));
        (start, end, &text[start..end + tail.len()])
    }

    #[cfg(any(feature = "fmt-yaml", feature = "fmt-html"))]
    fn fmt_str_val(s: &str, fmt: FormatId) -> String {
        String::from_utf8(format_conflict_value(
            &DiffValue::String(String::from(s)),
            fmt,
        ))
        .unwrap()
    }

    fn make_conflict(
        path: &str,
        kind: ConflictKind,
        b: Option<DiffValue>,
        o: DiffValue,
        t: DiffValue,
    ) -> MergeConflict {
        MergeConflict {
            path: String::from(path),
            kind,
            base: b,
            ours: Some(o),
            theirs: Some(t),
            message: format!("conflict at {path}"),
        }
    }

    fn resolve_target_spans(session: &mut EditSession, ptr: &str) -> (bool, bool) {
        let (_, cur) = resolve_cst_steps(session, &decode_pointer(ptr).unwrap(), ptr).unwrap();
        let t = session.tree();
        let target = entry_or_self(t, cur);
        let lo = t.token(t.first_token(target).unwrap()).unwrap().span;
        let hi = t.token(t.last_token(target).unwrap()).unwrap().span;
        (lo.is_synth(), hi.is_synth())
    }

    #[test]
    fn merge_cst_preserves_utf8_bom_and_utf16le() {
        let bom = b"\xEF\xBB\xBF";
        let base = [bom.as_slice(), br#"{"a": 1, "b": 2}"#].concat();
        let ours = [bom.as_slice(), br#"{"a": 10, "b": 2}"#].concat();
        let theirs = [bom.as_slice(), br#"{"a": 1, "b": 20}"#].concat();
        let out = merge_clean(
            &base,
            &ours,
            &theirs,
            FormatId::Json,
            &MergeOptions::default(),
        );
        assert!(out.starts_with(bom) && &out[3..] == br#"{"a": 10, "b": 20}"#);

        let enc = SourceEncoding::Utf16Le { has_bom: true };
        let enc_s = |b: &[u8]| SourceBuf::encode_from_utf8(b, enc).unwrap();
        let out16 = merge_clean(
            &enc_s(br#"{"a": 1, "b": 2}"#),
            &enc_s(br#"{"a": 10, "b": 2}"#),
            &enc_s(br#"{"a": 1, "b": 20}"#),
            FormatId::Json,
            &MergeOptions::default(),
        );
        assert_eq!(
            SourceBuf::from_encoded(&out16, enc).unwrap().as_bytes(),
            br#"{"a": 10, "b": 20}"#
        );
    }

    #[test]
    fn merge_cst_short_circuits_byte_equal_before_parsing() {
        let raw = b"not valid json at all";
        let no_dup = MergeOptions {
            guard_duplicate_keys: false,
            ..MergeOptions::default()
        };
        assert_eq!(merge_clean(raw, raw, raw, FormatId::Json, &no_dup), raw);

        let dup = br#"{"a":1,"a":2}"#;
        assert!(matches!(
            merge_cst(dup, dup, dup, FormatId::Json, &MergeOptions::default()),
            Err(MergeError::DuplicateKey { .. })
        ));

        let compact = br#"{"a":1,"b":2}"#;
        let reflowed = merge_clean(
            compact,
            compact,
            compact,
            FormatId::Json,
            &MergeOptions {
                edit_options: EditOptions {
                    reflow: true,
                    indent: Some(2),
                    ..EditOptions::default()
                },
                ..no_dup
            },
        );
        assert!(
            reflowed != compact
                && core::str::from_utf8(&reflowed)
                    .unwrap()
                    .contains("\n  \"a\": 1")
        );

        #[cfg(feature = "fmt-yaml")]
        {
            let yaml_out = merge_clean(
                compact,
                compact,
                compact,
                FormatId::Json,
                &MergeOptions {
                    edit_options: EditOptions {
                        target_format: Some(FormatId::Yaml),
                        ..EditOptions::default()
                    },
                    ..no_dup
                },
            );
            let ys = core::str::from_utf8(&yaml_out).unwrap();
            assert!(
                ys.contains("a: 1") && !ys.trim_start().starts_with('{'),
                "{ys}"
            );
        }
    }

    #[test]
    fn merge_diff3_labels_marker_size_and_favor() {
        let base = b"{\n  \"host\": \"base.local\",\n  \"keep\": 1\n}\n";
        let ours = b"{\n  \"host\": \"ours.local\",\n  \"keep\": 1\n}\n";
        let theirs = b"{\n  \"host\": \"theirs.local\",\n  \"keep\": 1\n}\n";

        let (std_text, conflicts) =
            merge_conflicts(base, ours, theirs, FormatId::Json, &marker_opts(false));
        assert!(
            conflicts.len() == 1
                && std_text.contains("<<<<<<< ours (/host)\n")
                && !std_text.contains("|||||||")
        );
        assert!(std_text.contains("=======\n\"theirs.local\"\n>>>>>>> theirs\n"));

        let (d3_text, _) = merge_conflicts(
            base,
            ours,
            theirs,
            FormatId::Json,
            &MergeOptions {
                base_label: Some("ANCESTOR"),
                ours_label: Some("LOCAL"),
                theirs_label: Some("REMOTE"),
                marker_size: 10,
                ..marker_opts(true)
            },
        );
        for needle in [
            "<<<<<<<<<< LOCAL (/host)\n",
            "|||||||||| ANCESTOR\n\"base.local\"\n",
            "==========\n\"theirs.local\"\n>>>>>>>>>> REMOTE\n",
        ] {
            assert!(
                d3_text.contains(needle),
                "missing {needle:?} in:\n{d3_text}"
            );
        }

        let (min_text, _) = merge_conflicts(
            base,
            ours,
            theirs,
            FormatId::Json,
            &MergeOptions {
                marker_size: 0,
                ..marker_opts(true)
            },
        );
        assert!(
            min_text.contains("< ours (/host)\n")
                && min_text.contains("| base\n")
                && min_text.contains("=\n")
                && min_text.contains("> theirs\n")
        );

        let (max_text, _) = merge_conflicts(
            base,
            ours,
            theirs,
            FormatId::Json,
            &MergeOptions {
                marker_size: 999,
                ..marker_opts(false)
            },
        );
        assert!(
            max_text.contains(&format!("{}\n", "=".repeat(64)))
                && !max_text.contains(&"=".repeat(65))
        );

        let favor_ours = MergeOptions {
            strategy: ConflictStrategy::Ours,
            ..marker_opts(false)
        };
        let favor_theirs = MergeOptions {
            strategy: ConflictStrategy::Theirs,
            ..MergeOptions::default()
        };
        assert_eq!(
            merge_clean(base, ours, theirs, FormatId::Json, &favor_ours),
            ours
        );
        assert!(
            core::str::from_utf8(&merge_clean(
                base,
                ours,
                theirs,
                FormatId::Json,
                &favor_theirs
            ))
            .unwrap()
            .contains("\"theirs.local\"")
        );

        let obj = |n| DiffValue::Object(vec![(String::from("k"), DiffValue::Int(n))]);
        let (bv, ov, tv) = (obj(1), obj(2), obj(3));
        assert_eq!(
            merge_values(&bv, &ov, &tv, &favor_ours).unwrap(),
            (ov.clone(), vec![])
        );
        assert_eq!(
            merge_values(&bv, &ov, &tv, &favor_theirs).unwrap(),
            (tv, vec![])
        );
    }

    #[test]
    fn merge_values_duplicate_key_guard_and_overlapping_conflict_markers() {
        let dup = DiffValue::Object(vec![
            (String::from("a"), DiffValue::Int(1)),
            (String::from("a"), DiffValue::Int(2)),
        ]);
        let clean = DiffValue::Object(vec![(String::from("a"), DiffValue::Int(1))]);
        for (b, o, t, rev) in [
            (&dup, &clean, &clean, "base"),
            (&clean, &dup, &clean, "ours"),
            (&clean, &clean, &dup, "theirs"),
        ] {
            assert!(
                matches!(merge_values(b, o, t, &MergeOptions::default()), Err(MergeError::DuplicateKey { revision, .. }) if revision == rev)
            );
        }
        assert!(
            merge_values(
                &dup,
                &clean,
                &clean,
                &MergeOptions {
                    guard_duplicate_keys: false,
                    ..MergeOptions::default()
                }
            )
            .is_ok()
        );

        let (text, conflicts) = merge_conflicts(
            br#"{"a": 1, "b": 2}"#,
            br#"{"a": 10, "b": 20}"#,
            br#"{"a": 100, "b": 200}"#,
            FormatId::Json,
            &marker_opts(false),
        );
        assert!(
            conflicts.len() == 2
                && text.matches("<<<<<<< ours").count() == 2
                && !text.ends_with(r#"{"a": 10, "b": 20}"#),
            "{text}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_keyed_markers_do_not_slice_wrong_index() {
        let (text, conflicts) = merge_conflicts(
            b"items:\n  - id: 1\n    v: a\n  - id: 2\n    v: b\n",
            b"items:\n  - id: 2\n    v: b_ours\n  - id: 1\n    v: a\n",
            b"items:\n  - id: 1\n    v: a\n  - id: 2\n    v: b_theirs\n",
            FormatId::Yaml,
            &MergeOptions {
                array_key: Some("id"),
                ..marker_opts(true)
            },
        );
        assert!(
            conflicts.len() == 1
                && text.contains("b_theirs")
                && !text.contains("=======\n    v: a\n"),
            "{text}"
        );
    }

    #[test]
    fn merge_options_max_nodes_triggers_patch_budget_exceeded() {
        use crate::ops::diff::PatchError;

        let base = DiffValue::Object(vec![(String::from("a"), DiffValue::Int(1))]);
        let ours = DiffValue::Object(vec![
            (String::from("a"), DiffValue::Int(1)),
            (String::from("b"), DiffValue::Int(2)),
        ]);
        let theirs = DiffValue::Object(vec![
            (String::from("a"), DiffValue::Int(1)),
            (
                String::from("arr"),
                DiffValue::Array((1..=4).map(DiffValue::Int).collect()),
            ),
        ]);
        let (bb, ob, tb) = (
            br#"{"a": 1}"#.as_slice(),
            br#"{"a": 1, "b": 2}"#.as_slice(),
            br#"{"a": 1, "arr": [1, 2, 3, 4]}"#.as_slice(),
        );

        let tight = MergeOptions {
            max_nodes: 3,
            ..MergeOptions::default()
        };
        assert_eq!(
            merge_values(&base, &ours, &theirs, &tight),
            Err(MergeError::Patch(PatchError::BudgetExceeded))
        );
        assert_eq!(
            merge_cst(bb, ob, tb, FormatId::Json, &tight),
            Err(MergeError::Patch(PatchError::BudgetExceeded))
        );

        let exact = MergeOptions {
            max_nodes: 5,
            ..MergeOptions::default()
        };
        let (merged, conflicts) = merge_values(&base, &ours, &theirs, &exact).unwrap();
        assert!(conflicts.is_empty() && merged.get_field("arr").is_some());
        let _ = merge_clean(bb, ob, tb, FormatId::Json, &exact);
    }

    #[test]
    fn conflict_markers_use_token_render_offsets_for_synthetic_tokens() {
        use crate::ops::edit::{EditStep, EditTarget, InsertSpec, Position, ValueSpec};

        let raw = b"{\n  \"before\": 1,\n  \"target\": 2,\n  \"after\": 3\n}\n";
        let mut ours_s = EditSession::parse(raw, FormatId::Json).unwrap();
        ours_s
            .set(
                EditTarget::Path(&[EditStep::Key("before")]),
                ValueSpec::Int(100_000),
            )
            .unwrap();
        ours_s
            .rename(EditTarget::Path(&[EditStep::Key("target")]), "renamed")
            .unwrap();
        ours_s
            .set(
                EditTarget::Path(&[EditStep::Key("after")]),
                ValueSpec::Int(333_333),
            )
            .unwrap();
        ours_s
            .insert(
                EditTarget::Path(&[]),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("synth"),
                    value: ValueSpec::Int(777),
                },
            )
            .unwrap();
        let committed = ours_s.commit(EditOptions::default()).unwrap();
        let rendered = &committed.bytes;

        let offsets = build_token_render_offsets(ours_s.tree());
        let mut stack = vec![ChildId::node(ours_s.tree().root()).unwrap()];
        while let Some(cid) = stack.pop() {
            if let Some(tid) = cid.as_token() {
                let (s, e) = offsets[tid.0 as usize];
                assert_eq!(&rendered[s..e], ours_s.tree().token_bytes(tid));
            } else if let Some(nid) = cid.as_node() {
                stack.extend(ours_s.tree().children_of(nid).iter().rev().copied());
            }
        }

        let mut cache = None;
        for (ptr, want_line, want_synth) in [
            ("/renamed", "  \"renamed\": 2,\n", (true, false)),
            ("/after", "  \"after\": 333333,\n", (false, true)),
            ("/synth", "  \"synth\": 777\n", (true, true)),
        ] {
            assert_eq!(
                resolve_target_spans(&mut ours_s, ptr),
                want_synth,
                "ptr={ptr}"
            );
            let (ls, le) = locate_conflict_line_range(
                &mut ours_s,
                rendered,
                &committed.edits,
                &mut cache,
                ptr,
            )
            .expect("locate synthetic conflict line");
            assert_eq!(core::str::from_utf8(&rendered[ls..le]).unwrap(), want_line);
        }
        assert!(cache.is_some());

        let conflicts = vec![
            make_conflict(
                "/renamed",
                ConflictKind::ModifyModify,
                Some(DiffValue::Int(2)),
                DiffValue::Int(2),
                DiffValue::Int(22),
            ),
            make_conflict(
                "/after",
                ConflictKind::ModifyModify,
                Some(DiffValue::Int(3)),
                DiffValue::Int(333_333),
                DiffValue::Int(444_444),
            ),
            make_conflict(
                "/synth",
                ConflictKind::AddAdd,
                None,
                DiffValue::Int(777),
                DiffValue::Int(888),
            ),
        ];
        let opts = marker_opts(false);
        let text = render_markers_for_test(
            raw,
            &mut ours_s,
            rendered,
            &committed.edits,
            &conflicts,
            FormatId::Json,
            &opts,
        );
        for needle in [
            "  \"before\": 100000,\n",
            "<<<<<<< ours (/renamed)\n  \"renamed\": 2,\n=======\n22\n>>>>>>> theirs\n",
            "<<<<<<< ours (/after)\n  \"after\": 333333,\n=======\n444444\n>>>>>>> theirs\n",
            "<<<<<<< ours (/synth)\n  \"synth\": 777\n=======\n888\n>>>>>>> theirs\n",
        ] {
            assert!(text.contains(needle), "missing {needle:?} in:\n{text}");
        }

        let (m_text, m_conf) = merge_conflicts(
            b"{\n  \"before\": 1,\n  \"conflict\": 2\n}\n",
            b"{\n  \"before\": 1,\n  \"conflict\": 10\n}\n",
            b"{\n  \"before\": 100000,\n  \"conflict\": 20,\n  \"added\": 99\n}\n",
            FormatId::Json,
            &opts,
        );
        assert_eq!(m_conf.len(), 1);
        for needle in [
            "  \"before\": 100000,\n",
            "<<<<<<< ours (/conflict)\n  \"conflict\": 10,\n=======\n20\n>>>>>>> theirs\n",
            "  \"added\": 99\n",
        ] {
            assert!(m_text.contains(needle), "missing {needle:?} in:\n{m_text}");
        }
    }

    #[test]
    fn conflict_markers_fall_back_to_render_offsets_when_remap_is_none() {
        use crate::ops::edit::EditTarget;

        let raw = b"{\n  \"conflict\": 2,\n  \"a\": 1,\n  \"b\": 3\n}\n";
        let mut ours_s = EditSession::parse(raw, FormatId::Json).unwrap();
        ours_s.reorder(EditTarget::Path(&[]), &[1, 0, 2]).unwrap();
        let committed = ours_s.commit(EditOptions::default()).unwrap();
        let rendered = &committed.bytes;

        assert_eq!(
            resolve_target_spans(&mut ours_s, "/conflict"),
            (false, false)
        );
        let (_, cur) = resolve_cst_steps(
            &mut ours_s,
            &decode_pointer("/conflict").unwrap(),
            "/conflict",
        )
        .unwrap();
        let t = ours_s.tree();
        let target = t.parent_of(cur);
        let lo = t.token(t.first_token(target).unwrap()).unwrap().span;
        let hi = t.token(t.last_token(target).unwrap()).unwrap().span;
        assert!(remap_token_span(lo.offset() as usize, hi.end(), &committed.edits).is_none());

        let mut cache = None;
        let (ls, le) = locate_conflict_line_range(
            &mut ours_s,
            rendered,
            &committed.edits,
            &mut cache,
            "/conflict",
        )
        .expect("must fall back to build_token_render_offsets");
        assert!(
            cache.is_some()
                && core::str::from_utf8(&rendered[ls..le]).unwrap() == "  \"conflict\": 2,\n"
        );

        let conflicts = vec![make_conflict(
            "/conflict",
            ConflictKind::ModifyModify,
            Some(DiffValue::Int(0)),
            DiffValue::Int(2),
            DiffValue::Int(20),
        )];
        let text = render_markers_for_test(
            raw,
            &mut ours_s,
            rendered,
            &committed.edits,
            &conflicts,
            FormatId::Json,
            &marker_opts(false),
        );
        assert!(text.contains("  \"a\": 1,\n<<<<<<< ours (/conflict)\n  \"conflict\": 2,\n=======\n20\n>>>>>>> theirs\n  \"b\": 3\n"), "{text}");
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_without_trailing_newline_does_not_swallow_added_key_in_marker() {
        let (text, conflicts) = merge_conflicts(
            b"conflict: 1",
            b"conflict: 10",
            b"conflict: 20\nadded: 2",
            FormatId::Yaml,
            &marker_opts(false),
        );
        assert_eq!(conflicts.len(), 1);
        let (_, marker_end, block) = marker_span(&text, "/conflict");
        assert_eq!(
            block,
            "<<<<<<< ours (/conflict)\nconflict: 10\n=======\nconflict: 20\n>>>>>>> theirs\n"
        );
        assert!(text.find("added: 2").unwrap() > marker_end, "{text}");
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_cross_spec_target_format_markers_preserve_untouched_sibling() {
        let opts = MergeOptions {
            edit_options: EditOptions {
                target_format: Some(FormatId::Yaml),
                ..EditOptions::default()
            },
            ..marker_opts(false)
        };
        let (text, conflicts) = merge_conflicts(
            br#"{"a": "base", "b": 2}"#,
            br#"{"a": "ours", "b": 2}"#,
            br#"{"a": "theirs", "b": 2}"#,
            FormatId::Json,
            &opts,
        );
        assert_eq!((conflicts.len(), conflicts[0].path.as_str()), (1, "/a"));
        let (ms, _, block) = marker_span(&text, "/a");
        assert!(
            text.find("b: 2").unwrap() < ms && !block.contains("b: 2"),
            "{text}"
        );
        #[cfg(feature = "__columnar")]
        assert!(
            block.contains("<<<<<<< ours (/a)\nours\n=======\ntheirs\n"),
            "{text}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_cross_spec_yaml_to_json_diff3_markers_format_uniformly() {
        let opts = MergeOptions {
            edit_options: EditOptions {
                target_format: Some(FormatId::Json),
                ..EditOptions::default()
            },
            ..marker_opts(true)
        };
        let (text, conflicts) = merge_conflicts(
            b"a: base\nb: 2\n",
            b"a: ours\nb: 2\n",
            b"a: theirs\nb: 2\n",
            FormatId::Yaml,
            &opts,
        );
        assert_eq!((conflicts.len(), conflicts[0].path.as_str()), (1, "/a"));
        let (ms, _, block) = marker_span(&text, "/a");
        assert_eq!(
            block,
            "<<<<<<< ours (/a)\n\"ours\"\n||||||| base\n\"base\"\n=======\n\"theirs\"\n>>>>>>> theirs\n"
        );
        assert!(
            !block.contains("a: base")
                && !block.contains("a: theirs")
                && text.find("\"b\"").unwrap() < ms,
            "{text}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_block_scalar_marker_does_not_swallow_following_sibling() {
        for diff3 in [false, true] {
            let (text, conflicts) = merge_conflicts(
                b"msg: |\n  base\nkeep: 1\n",
                b"msg: |\n  ours\nkeep: 1\n",
                b"msg: |\n  theirs\nkeep: 1\n",
                FormatId::Yaml,
                &marker_opts(diff3),
            );
            assert_eq!((conflicts.len(), conflicts[0].path.as_str()), (1, "/msg"));
            let (_, me, block) = marker_span(&text, "/msg");
            assert!(
                !block.contains("keep: 1") && &text[me + ">>>>>>> theirs\n".len()..] == "keep: 1\n",
                "diff3={diff3}: {text}"
            );
            assert!(block.contains("msg: |\n  ours\n") && block.contains("msg: |\n  theirs\n"));
            if diff3 {
                assert!(block.contains("||||||| base\nmsg: |\n  base\n"));
            }
        }
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_merge_key_delete_modify_diff3_formats_uniformly() {
        let opts = MergeOptions {
            guard_yaml_anchors: false,
            ..marker_opts(true)
        };
        let expected_marker = format!(
            "<<<<<<< ours (/svc/k)\n||||||| base\n{}=======\n{}>>>>>>> theirs\n",
            fmt_str_val("base", FormatId::Yaml),
            fmt_str_val("theirs", FormatId::Yaml)
        );
        for &(label, base, ours, theirs) in &[
            (
                "base inherited via <<, theirs direct",
                b"defaults: &d\n  k: base\nsvc:\n  <<: *d\n  keep: 1\n".as_slice(),
                b"defaults: &d\n  k: base\nsvc:\n  keep: 1\n".as_slice(),
                b"defaults: &d\n  k: base\nsvc:\n  <<: *d\n  k: theirs\n  keep: 1\n".as_slice(),
            ),
            (
                "base direct, theirs inherited via <<",
                b"defaults: &d\n  k: theirs\nsvc:\n  k: base\n  keep: 1\n".as_slice(),
                b"defaults: &d\n  k: theirs\nsvc:\n  keep: 1\n".as_slice(),
                b"defaults: &d\n  k: theirs\nsvc:\n  <<: *d\n  keep: 1\n".as_slice(),
            ),
        ] {
            let (text, conflicts) = merge_conflicts(base, ours, theirs, FormatId::Yaml, &opts);
            assert_eq!(
                (
                    conflicts.len(),
                    conflicts[0].kind,
                    conflicts[0].path.as_str()
                ),
                (1, ConflictKind::DeleteModify, "/svc/k"),
                "{label}"
            );
            let (mp, _, _) = marker_span(&text, "/svc/k");
            let block = &text[mp..];
            assert!(
                !block.contains("k: base")
                    && !block.contains("k: theirs")
                    && block == expected_marker,
                "{label}:\n{block}"
            );
        }
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn merge_xml_does_not_swallow_added_sibling_in_marker() {
        let (text, conflicts) = merge_conflicts(
            b"<r>\n  <c>1</c>\n</r>",
            b"<r>\n  <c>10</c>\n</r>",
            b"<r>\n  <c>20</c>\n  <added>2</added>\n</r>",
            FormatId::Xml,
            &marker_opts(false),
        );
        assert_eq!(conflicts.len(), 1);
        let (_, me, block) = marker_span(&text, "/r/c");
        assert!(
            !block.contains("<added>") && text.find("<added>2</added>").unwrap() > me,
            "{text}"
        );
    }

    #[cfg(feature = "fmt-html")]
    #[test]
    fn merge_html_markers_route_overlapping_splice_to_unplaced_without_stale_offsets() {
        let base = b"<html>\n<body>\n  <section id=\"pre\">short</section>\n  <p id=\"a\">base<div>tail</div>\n</body>\n</html>\n";
        let ours = b"<html>\n<body>\n  <section id=\"pre\">short</section>\n  <p id=\"ours\">base<div>tail</div>\n</body>\n</html>\n";
        let theirs = b"<html>\n<body>\n  <section id=\"pre\">much longer shifted prefix</section>\n  <p id=\"theirs\">updated<div>tail</div>\n</body>\n</html>\n";
        for diff3 in [false, true] {
            let (text, conflicts) =
                merge_conflicts(base, ours, theirs, FormatId::Html, &marker_opts(diff3));
            assert_eq!(
                (conflicts.len(), conflicts[0].path.as_str()),
                (1, "/html/body/p/@id")
            );
            assert!(
                text.contains("<section id=\"pre\">much longer shifted prefix</section>\n")
                    && text.contains("<p id=\"ours\">updated<div>tail</div>\n")
            );
            let (mp, _, _) = marker_span(&text, "/html/body/p/@id");
            assert!(mp > text.find("</html>\n").unwrap(), "{text}");
            let block = &text[mp..];
            assert!(!block.contains("<p id=\"theirs\">") && !block.contains("<p id=\"a\">"));
            let (vo, vb, vt) = (
                fmt_str_val("ours", FormatId::Html),
                fmt_str_val("a", FormatId::Html),
                fmt_str_val("theirs", FormatId::Html),
            );
            let expected = if diff3 {
                format!(
                    "<<<<<<< ours (/html/body/p/@id)\n{vo}||||||| base\n{vb}=======\n{vt}>>>>>>> theirs\n"
                )
            } else {
                format!("<<<<<<< ours (/html/body/p/@id)\n{vo}=======\n{vt}>>>>>>> theirs\n")
            };
            assert_eq!(block, expected);
        }

        use crate::ops::edit::{EditStep, EditTarget};
        let html = b"<html>\n<body>\n  <p>first\n  <div>second</div>\n</body>\n</html>\n";
        let mut ours_s = EditSession::parse(html, FormatId::Html).unwrap();
        ours_s
            .reorder(
                EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("body")]),
                &[1, 0],
            )
            .unwrap();
        let committed = ours_s.commit(EditOptions::default()).unwrap();
        assert!(!committed.edits.is_empty());

        let mut cache = None;
        assert!(
            locate_conflict_line_range(
                &mut ours_s,
                &committed.bytes,
                &committed.edits,
                &mut cache,
                "/html/body/p"
            )
            .is_none()
                && cache.is_none()
        );

        let direct_conflicts = vec![make_conflict(
            "/html/body/p",
            ConflictKind::ModifyModify,
            Some(DiffValue::String(String::from("base"))),
            DiffValue::String(String::from("first")),
            DiffValue::String(String::from("theirs")),
        )];
        let direct_text = render_markers_for_test(
            html,
            &mut ours_s,
            &committed.bytes,
            &committed.edits,
            &direct_conflicts,
            FormatId::Html,
            &marker_opts(true),
        );
        let rendered_str = core::str::from_utf8(&committed.bytes).unwrap();
        assert!(direct_text.starts_with(rendered_str));
        let direct_marker = &direct_text[rendered_str.len()..];
        assert!(!direct_marker.contains("<p>"));
        assert_eq!(
            direct_marker,
            format!(
                "<<<<<<< ours (/html/body/p)\n{}||||||| base\n{}=======\n{}>>>>>>> theirs\n",
                fmt_str_val("first", FormatId::Html),
                fmt_str_val("base", FormatId::Html),
                fmt_str_val("theirs", FormatId::Html)
            )
        );
    }

    #[test]
    fn remap_token_span_boundary_cases() {
        type EditSpec<'a> = (usize, usize, &'a [u8]);
        type Case<'a> = (
            &'a str,
            usize,
            usize,
            &'a [EditSpec<'a>],
            Option<(usize, usize)>,
        );
        let cases: &[Case<'_>] = &[
            ("empty span lo == hi", 5, 5, &[], None),
            ("inverted span lo > hi", 8, 5, &[], None),
            ("no edits", 10, 20, &[], Some((10, 20))),
            (
                "pure insertion at lo shifts both",
                10,
                20,
                &[(10, 10, b"abc")],
                Some((13, 23)),
            ),
            (
                "pure insertion at hi shifts neither",
                10,
                20,
                &[(20, 20, b"abc")],
                Some((10, 20)),
            ),
            (
                "edit ending at lo shifts both",
                10,
                20,
                &[(5, 10, b"x")],
                Some((6, 16)),
            ),
            (
                "interior pure insertion shifts only hi",
                10,
                20,
                &[(15, 15, b"abcd")],
                Some((10, 24)),
            ),
            (
                "interior replacement shifts only hi",
                10,
                20,
                &[(12, 18, b"x")],
                Some((10, 15)),
            ),
            (
                "combined before interior and trailing edits",
                10,
                20,
                &[(0, 2, b"abcd"), (12, 15, b"x"), (20, 25, b"zzzz")],
                Some((12, 20)),
            ),
            (
                "replacement overlapping lo returns None",
                10,
                20,
                &[(8, 11, b"x")],
                None,
            ),
            (
                "replacement starting at lo returns None",
                10,
                20,
                &[(10, 11, b"x")],
                None,
            ),
            (
                "replacement touching hi - 1 returns None",
                10,
                20,
                &[(19, 20, b"x")],
                None,
            ),
            (
                "replacement spanning hi returns None",
                10,
                20,
                &[(19, 22, b"x")],
                None,
            ),
            (
                "shrinking edits collapsing rs == re returns None",
                10,
                15,
                &[(11, 14, b""), (12, 14, b"")],
                None,
            ),
            (
                "shrinking edits inverting rs > re returns None",
                10,
                15,
                &[(11, 14, b""), (11, 14, b"")],
                None,
            ),
            (
                "shrinking edits underflowing lo returns None",
                4,
                10,
                &[(0, 4, b""), (0, 4, b"")],
                None,
            ),
            (
                "shrinking edits underflowing hi returns None",
                2,
                8,
                &[(3, 7, b""), (3, 7, b""), (3, 7, b"")],
                None,
            ),
        ];
        for &(name, lo, hi, specs, want) in cases {
            let edits: Vec<TextEdit> = specs
                .iter()
                .map(|&(start, end, rep)| TextEdit {
                    start,
                    end,
                    replacement: rep.to_vec(),
                })
                .collect();
            assert_eq!(remap_token_span(lo, hi, &edits), want, "{name}");
        }
    }

    #[test]
    fn overlapping_same_line_conflicts_do_not_duplicate_source_line() {
        let (text, conflicts) = merge_conflicts(
            br#"{"a":1,"b":1}"#,
            br#"{"a":2,"b":20}"#,
            br#"{"a":3,"b":30}"#,
            FormatId::Json,
            &marker_opts(false),
        );
        assert!(
            conflicts.len() == 2
                && text.matches(r#"{"a":2,"b":20}"#).count() == 1
                && text.matches("<<<<<<< ours").count() == 2,
            "{text}"
        );
    }
}
