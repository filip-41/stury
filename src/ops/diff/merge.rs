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
use crate::model::{NodeKind, TreeTape};
use crate::ops::diff::patch::{
    PatchOptions, apply_patch_to_session_with_options, apply_patch_value_with_options,
    resolve_cst_steps,
};
use crate::ops::diff::{
    DEFAULT_MAX_DEPTH, DiffOp, DiffValue, IndexTable, KeyedIndex, MergeError, decode_pointer,
    encode_pointer, from_tape_depth, join_pointer, parse_rfc6901_index,
};
use crate::ops::edit::{EditOptions, EditSession, FormatId, driver_for_format};

/// Conflict auto-resolution preference (`--ours` / `--theirs`), overriding [`ConflictStrategy`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum MergeFavor {
    /// No automatic preference; defer to [`MergeOptions::strategy`].
    #[default]
    None,
    /// Resolve conflicts automatically in favor of `ours`.
    Ours,
    /// Resolve conflicts automatically in favor of `theirs`.
    Theirs,
}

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
    /// Conflict auto-resolution preference (default: [`MergeFavor::None`]).
    pub favor: MergeFavor,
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
            favor: MergeFavor::None,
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

impl MergeOptions<'_> {
    #[inline]
    const fn effective_strategy(&self) -> ConflictStrategy {
        match self.favor {
            MergeFavor::None => self.strategy,
            MergeFavor::Ours => ConflictStrategy::Ours,
            MergeFavor::Theirs => ConflictStrategy::Theirs,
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
    let (ops, unresolved, _) = plan.finalize(opts.effective_strategy());
    let popts = PatchOptions {
        max_nodes: opts.max_nodes,
        max_depth: opts.max_depth,
    };
    Ok((
        apply_patch_value_with_options(ours, &ops, &popts)?,
        unresolved,
    ))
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

    let strategy = opts.effective_strategy();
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
    apply_patch_to_session_with_options(&mut ours_s, &ops, &popts)?;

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

// Single-Pass Fused Tape Projection + Duplicate-Key & Format Guard Checker

struct CheckCtx<'a> {
    tape: &'a TreeTape<'a>,
    max_depth: usize,
    dup_rev: Option<&'static str>,
    guard_ctx: Option<(&'a dyn CstEditDriver, &'a CstTree, &'a [TapeProvenance])>,
    build_val: bool,
    guards: &'a mut Vec<String>,
}

#[inline]
fn fmt_usize(mut n: usize, buf: &mut [u8; 20]) -> &str {
    if n == 0 {
        return "0";
    }
    let mut p = buf.len();
    while n > 0 {
        p -= 1;
        buf[p] = b'0' + (n % 10) as u8;
        n /= 10;
    }
    core::str::from_utf8(&buf[p..]).unwrap_or("0")
}

impl CheckCtx<'_> {
    fn walk(&mut self, root_idx: usize) -> Result<DiffValue, MergeError> {
        enum Frame {
            Obj {
                end: usize,
                ki: usize,
                base_path_len: usize,
                entries: Vec<(String, DiffValue)>,
                seen_keys: Vec<DiffValue>,
                seen_strs: BTreeSet<String>,
                tbl: Option<IndexTable>,
                pending_key: Option<String>,
            },
            Arr {
                end: usize,
                ci: usize,
                i: usize,
                base_path_len: usize,
                items: Vec<DiffValue>,
            },
        }

        let nodes = self.tape.nodes();
        let (mut path, mut stack, mut next, mut done) = (
            String::new(),
            Vec::<Frame>::new(),
            Some(root_idx),
            None::<DiffValue>,
        );
        loop {
            if let Some(idx) = next.take() {
                let depth = stack.len();
                if depth > self.max_depth {
                    return Err(MergeError::DepthExceeded);
                }
                let Some(&node) = nodes.get(idx) else {
                    done = Some(DiffValue::Null);
                    continue;
                };
                if let Some((drv, tree, prov)) = self.guard_ctx
                    && prov
                        .get(idx)
                        .is_some_and(|&p| drv.is_merge_guarded(tree, p, false))
                {
                    self.guards.push(path.clone());
                }
                let end = idx.saturating_add(node.n() as usize).min(nodes.len());
                match node.kind() {
                    Some(NodeKind::Object) => {
                        let tbl = self
                            .dup_rev
                            .map(|_| IndexTable::new(((end - idx) / 2).max(8), 0));
                        stack.push(Frame::Obj {
                            end,
                            ki: idx + 1,
                            base_path_len: path.len(),
                            entries: Vec::new(),
                            seen_keys: Vec::new(),
                            seen_strs: BTreeSet::new(),
                            tbl,
                            pending_key: None,
                        });
                    }
                    Some(NodeKind::Array) => {
                        stack.push(Frame::Arr {
                            end,
                            ci: idx + 1,
                            i: 0,
                            base_path_len: path.len(),
                            items: Vec::new(),
                        });
                    }
                    _ if !self.build_val => done = Some(DiffValue::Null),
                    _ => {
                        done = Some(
                            from_tape_depth(self.tape, idx, depth, self.max_depth)
                                .map_err(|()| MergeError::DepthExceeded)?,
                        );
                    }
                }
                continue;
            }
            let child_depth = stack.len();
            match stack.last_mut() {
                None => return Ok(done.unwrap_or(DiffValue::Null)),
                Some(Frame::Obj {
                    end,
                    ki,
                    base_path_len,
                    entries,
                    seen_keys,
                    seen_strs,
                    tbl,
                    pending_key,
                }) => {
                    if let Some(val) = done.take() {
                        path.truncate(*base_path_len);
                        if self.build_val
                            && let Some(ks) = pending_key.take()
                        {
                            entries.push((ks, val));
                        } else {
                            *pending_key = None;
                        }
                    }
                    if *ki < *end {
                        let kv = from_tape_depth(self.tape, *ki, child_depth, self.max_depth)
                            .map_err(|()| MergeError::DepthExceeded)?;
                        let ks = kv.to_key_string();
                        if let Some(revision) = self.dup_rev {
                            let h = kv.content_hash(DEFAULT_HASH_SEED);
                            if !seen_strs.insert(ks.clone())
                                || !tbl
                                    .as_mut()
                                    .unwrap()
                                    .insert_unique(seen_keys.len(), h, |j| {
                                        seen_keys[j].semantically_eq(&kv)
                                    })
                            {
                                return Err(MergeError::DuplicateKey {
                                    revision,
                                    path,
                                    key: ks,
                                });
                            }
                            seen_keys.push(kv);
                        }
                        push_seg(&mut path, &ks);
                        if let Some((drv, tree, prov)) = self.guard_ctx
                            && prov
                                .get(*ki)
                                .is_some_and(|&p| drv.is_merge_guarded(tree, p, true))
                        {
                            self.guards.push(path.clone());
                        }
                        let vi = self.tape.next_sibling(*ki);
                        if vi >= *end {
                            path.truncate(*base_path_len);
                            *ki = *end;
                        } else {
                            *ki = self.tape.next_sibling(vi);
                            if self.build_val {
                                *pending_key = Some(ks);
                            }
                            next = Some(vi);
                            continue;
                        }
                    }
                    if next.is_none()
                        && let Some(Frame::Obj { entries, .. }) = stack.pop()
                    {
                        done = Some(if self.build_val {
                            DiffValue::Object(entries)
                        } else {
                            DiffValue::Null
                        });
                    }
                }
                Some(Frame::Arr {
                    end,
                    ci,
                    i,
                    base_path_len,
                    items,
                }) => {
                    if let Some(val) = done.take() {
                        path.truncate(*base_path_len);
                        if self.build_val {
                            items.push(val);
                        }
                    }
                    if *ci < *end {
                        let mut ibuf = [0u8; 20];
                        push_seg(&mut path, fmt_usize(*i, &mut ibuf));
                        let cur = *ci;
                        *ci = self.tape.next_sibling(cur);
                        *i += 1;
                        next = Some(cur);
                    } else if let Some(Frame::Arr { items, .. }) = stack.pop() {
                        done = Some(if self.build_val {
                            DiffValue::Array(items)
                        } else {
                            DiffValue::Null
                        });
                    }
                }
            }
        }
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
    CheckCtx {
        tape: &tape,
        max_depth: opts.max_depth,
        dup_rev,
        guard_ctx: check_guards.then_some((driver, session.tree(), prov.as_slice())),
        build_val,
        guards,
    }
    .walk(0)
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
                            && let Some(idx) = parse_rfc6901_index(&segs[parent.len()])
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
                                self.push_conflict(
                                    &join_pointer(&path, "-"),
                                    ConflictKind::DeleteModify,
                                    [Some(&t.base[bi]), None, Some(tv)],
                                    format!(
                                        "ours deleted keyed item in {path:?} while theirs modified it"
                                    ),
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
    let base_bytes = if use_native_branch_lines && opts.diff3 {
        base_s.tree().source().as_bytes().to_vec()
    } else {
        Vec::new()
    };
    let theirs_bytes = if use_native_branch_lines {
        theirs_s.tree().source().as_bytes().to_vec()
    } else {
        Vec::new()
    };
    let mut base_offsets: Option<Vec<(usize, usize)>> = None;
    let mut ours_offsets: Option<Vec<(usize, usize)>> = None;
    let mut theirs_offsets: Option<Vec<(usize, usize)>> = None;
    let branch_slice = |sess: &mut EditSession,
                        bytes: &[u8],
                        cache: &mut Option<Vec<(usize, usize)>>,
                        path: &str|
     -> Vec<u8> {
        if !use_native_branch_lines {
            return Vec::new();
        }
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
            branch_slice(base_s, &base_bytes, &mut base_offsets, &c.path)
        } else {
            Vec::new()
        };
        let mut theirs_sl = if slice_native {
            branch_slice(theirs_s, &theirs_bytes, &mut theirs_offsets, &c.path)
        } else {
            Vec::new()
        };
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

fn locate_conflict_line_range(
    session: &mut EditSession,
    src: &[u8],
    edits: &[TextEdit],
    offset_cache: &mut Option<Vec<(usize, usize)>>,
    pointer: &str,
) -> Option<(usize, usize)> {
    let (_, cur) = resolve_cst_steps(session, &decode_pointer(pointer).ok()?, pointer).ok()?;
    let (t, p) = (session.tree(), session.tree().parent_of(cur));
    let target = if !p.is_none() && t.kind_of(p).is_some_and(SyntaxKind::is_entry_or_item) {
        p
    } else {
        cur
    };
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

fn format_marker_block(
    c: &MergeConflict,
    base_slice: &[u8],
    ours_slice: &[u8],
    theirs_slice: &[u8],
    format: FormatId,
    opts: &MergeOptions<'_>,
) -> Vec<u8> {
    let (mut b, n) = (Vec::new(), opts.marker_size.clamp(1, 64));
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
    push_hdr(&mut b, b'<', opts.ours_label.unwrap_or("ours"), &c.path);
    push_section(&mut b, ours_slice, c.ours.as_ref());
    if opts.diff3 {
        push_hdr(&mut b, b'|', opts.base_label.unwrap_or("base"), "");
        push_section(&mut b, base_slice, c.base.as_ref());
    }
    push_hdr(&mut b, b'=', "", "");
    push_section(&mut b, theirs_slice, c.theirs.as_ref());
    push_hdr(&mut b, b'>', opts.theirs_label.unwrap_or("theirs"), "");
    b
}

#[cfg(all(test, feature = "fmt-json"))]
mod tests {
    use super::*;

    #[test]
    fn merge_cst_preserves_utf8_bom_and_utf16le() {
        let bom = b"\xEF\xBB\xBF";
        let base = [bom.as_slice(), br#"{"a": 1, "b": 2}"#].concat();
        let ours = [bom.as_slice(), br#"{"a": 10, "b": 2}"#].concat();
        let theirs = [bom.as_slice(), br#"{"a": 1, "b": 20}"#].concat();
        let MergeResult::Clean(out) = merge_cst(
            &base,
            &ours,
            &theirs,
            FormatId::Json,
            &MergeOptions::default(),
        )
        .unwrap() else {
            panic!("expected clean BOM merge");
        };
        assert!(out.starts_with(bom), "must preserve UTF-8 BOM");
        assert_eq!(&out[3..], br#"{"a": 10, "b": 20}"#);

        let enc = SourceEncoding::Utf16Le { has_bom: true };
        let b16 = SourceBuf::encode_from_utf8(br#"{"a": 1, "b": 2}"#, enc).unwrap();
        let o16 = SourceBuf::encode_from_utf8(br#"{"a": 10, "b": 2}"#, enc).unwrap();
        let t16 = SourceBuf::encode_from_utf8(br#"{"a": 1, "b": 20}"#, enc).unwrap();
        let MergeResult::Clean(out16) =
            merge_cst(&b16, &o16, &t16, FormatId::Json, &MergeOptions::default()).unwrap()
        else {
            panic!("expected clean UTF-16LE merge");
        };
        let decoded = SourceBuf::from_encoded(&out16, enc).unwrap();
        assert_eq!(decoded.as_bytes(), br#"{"a": 10, "b": 20}"#);
    }

    #[test]
    fn merge_cst_short_circuits_byte_equal_before_parsing() {
        let raw = b"not valid json at all";
        let no_dup_guard = MergeOptions {
            guard_duplicate_keys: false,
            ..MergeOptions::default()
        };
        assert_eq!(
            merge_cst(raw, raw, raw, FormatId::Json, &no_dup_guard).unwrap(),
            MergeResult::Clean(raw.to_vec())
        );

        // With `guard_duplicate_keys: true` (default), byte-equal duplicate-key inputs must not bypass validation.
        let dup = br#"{"a":1,"a":2}"#;
        assert!(matches!(
            merge_cst(dup, dup, dup, FormatId::Json, &MergeOptions::default()),
            Err(MergeError::DuplicateKey { .. })
        ));

        // With `reflow: true`, byte-equal inputs must still be reflowed instead of returned verbatim.
        let compact = br#"{"a":1,"b":2}"#;
        let reflow_opts = MergeOptions {
            guard_duplicate_keys: false,
            edit_options: EditOptions {
                reflow: true,
                indent: Some(2),
                ..EditOptions::default()
            },
            ..MergeOptions::default()
        };
        let MergeResult::Clean(reflowed) =
            merge_cst(compact, compact, compact, FormatId::Json, &reflow_opts).unwrap()
        else {
            panic!("expected clean reflow merge");
        };
        assert_ne!(reflowed, compact);
        assert!(
            core::str::from_utf8(&reflowed)
                .unwrap()
                .contains("\n  \"a\": 1")
        );

        // With cross-format `target_format`, byte-equal inputs must still convert formats.
        #[cfg(feature = "fmt-yaml")]
        {
            let conv_opts = MergeOptions {
                guard_duplicate_keys: false,
                edit_options: EditOptions {
                    target_format: Some(FormatId::Yaml),
                    ..EditOptions::default()
                },
                ..MergeOptions::default()
            };
            let MergeResult::Clean(yaml_out) =
                merge_cst(compact, compact, compact, FormatId::Json, &conv_opts).unwrap()
            else {
                panic!("expected clean target_format merge");
            };
            let yaml_str = core::str::from_utf8(&yaml_out).unwrap();
            assert!(
                yaml_str.contains("a: 1") && !yaml_str.trim_start().starts_with('{'),
                "{yaml_str}"
            );
        }
    }

    #[test]
    fn merge_diff3_labels_marker_size_and_favor() {
        let base = b"{\n  \"host\": \"base.local\",\n  \"keep\": 1\n}\n";
        let ours = b"{\n  \"host\": \"ours.local\",\n  \"keep\": 1\n}\n";
        let theirs = b"{\n  \"host\": \"theirs.local\",\n  \"keep\": 1\n}\n";

        // Default markers omit diff3 base section.
        let std_opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output, conflicts } =
            merge_cst(base, ours, theirs, FormatId::Json, &std_opts).unwrap()
        else {
            panic!("expected conflict markers");
        };
        assert_eq!(conflicts.len(), 1);
        let std_text = core::str::from_utf8(&output).unwrap();
        assert!(std_text.contains("<<<<<<< ours (/host)\n"));
        assert!(!std_text.contains("|||||||"));
        assert!(std_text.contains("=======\n\"theirs.local\"\n>>>>>>> theirs\n"));

        // diff3 + custom labels + marker_size=10.
        let d3_opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            diff3: true,
            base_label: Some("ANCESTOR"),
            ours_label: Some("LOCAL"),
            theirs_label: Some("REMOTE"),
            marker_size: 10,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output: d3_out, .. } =
            merge_cst(base, ours, theirs, FormatId::Json, &d3_opts).unwrap()
        else {
            panic!("expected diff3 conflict markers");
        };
        let d3_text = core::str::from_utf8(&d3_out).unwrap();
        assert!(d3_text.contains("<<<<<<<<<< LOCAL (/host)\n"));
        assert!(d3_text.contains("|||||||||| ANCESTOR\n\"base.local\"\n"));
        assert!(d3_text.contains("==========\n\"theirs.local\"\n>>>>>>>>>> REMOTE\n"));

        // marker_size clamping: 0 -> 1, 999 -> 64.
        let min_opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            diff3: true,
            marker_size: 0,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts {
            output: min_out, ..
        } = merge_cst(base, ours, theirs, FormatId::Json, &min_opts).unwrap()
        else {
            panic!("expected min marker");
        };
        let min_text = core::str::from_utf8(&min_out).unwrap();
        assert!(min_text.contains("< ours (/host)\n"));
        assert!(min_text.contains("| base\n"));
        assert!(min_text.contains("=\n"));
        assert!(min_text.contains("> theirs\n"));

        let max_opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            marker_size: 999,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts {
            output: max_out, ..
        } = merge_cst(base, ours, theirs, FormatId::Json, &max_opts).unwrap()
        else {
            panic!("expected max marker");
        };
        let max_text = core::str::from_utf8(&max_out).unwrap();
        let eq64 = alloc::format!("{}\n", "=".repeat(64));
        assert!(max_text.contains(&eq64));
        assert!(!max_text.contains(&"=".repeat(65)));

        // MergeFavor::Ours and MergeFavor::Theirs auto-resolve conflicts in merge_cst & merge_values.
        let favor_ours = MergeOptions {
            strategy: ConflictStrategy::Markers,
            favor: MergeFavor::Ours,
            ..MergeOptions::default()
        };
        assert_eq!(
            merge_cst(base, ours, theirs, FormatId::Json, &favor_ours).unwrap(),
            MergeResult::Clean(ours.to_vec())
        );

        let favor_theirs = MergeOptions {
            strategy: ConflictStrategy::Fail,
            favor: MergeFavor::Theirs,
            ..MergeOptions::default()
        };
        let MergeResult::Clean(t_out) =
            merge_cst(base, ours, theirs, FormatId::Json, &favor_theirs).unwrap()
        else {
            panic!("expected clean MergeFavor::Theirs");
        };
        assert!(
            core::str::from_utf8(&t_out)
                .unwrap()
                .contains("\"theirs.local\"")
        );

        let bv = DiffValue::Object(vec![(String::from("k"), DiffValue::Int(1))]);
        let ov = DiffValue::Object(vec![(String::from("k"), DiffValue::Int(2))]);
        let tv = DiffValue::Object(vec![(String::from("k"), DiffValue::Int(3))]);
        let (mo, co) = merge_values(&bv, &ov, &tv, &favor_ours).unwrap();
        assert!(co.is_empty() && mo == ov);
        let (mt, ct) = merge_values(&bv, &ov, &tv, &favor_theirs).unwrap();
        assert!(ct.is_empty() && mt == tv);
    }

    #[test]
    fn merge_values_duplicate_key_guard_and_overlapping_conflict_markers() {
        let dup = DiffValue::Object(vec![
            (String::from("a"), DiffValue::Int(1)),
            (String::from("a"), DiffValue::Int(2)),
        ]);
        let clean = DiffValue::Object(vec![(String::from("a"), DiffValue::Int(1))]);
        assert!(matches!(
            merge_values(&dup, &clean, &clean, &MergeOptions::default()),
            Err(MergeError::DuplicateKey {
                revision: "base",
                ..
            })
        ));
        assert!(matches!(
            merge_values(&clean, &dup, &clean, &MergeOptions::default()),
            Err(MergeError::DuplicateKey {
                revision: "ours",
                ..
            })
        ));
        assert!(matches!(
            merge_values(&clean, &clean, &dup, &MergeOptions::default()),
            Err(MergeError::DuplicateKey {
                revision: "theirs",
                ..
            })
        ));
        let allow_dup = MergeOptions {
            guard_duplicate_keys: false,
            ..MergeOptions::default()
        };
        assert!(merge_values(&dup, &clean, &clean, &allow_dup).is_ok());

        // Overlapping conflict line ranges (single-line JSON object with two modified keys)
        // must never duplicate source bytes between markers.
        let base = br#"{"a": 1, "b": 2}"#;
        let ours = br#"{"a": 10, "b": 20}"#;
        let theirs = br#"{"a": 100, "b": 200}"#;
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output, conflicts } =
            merge_cst(base, ours, theirs, FormatId::Json, &opts).unwrap()
        else {
            panic!("expected conflicts");
        };
        assert_eq!(conflicts.len(), 2);
        let text = core::str::from_utf8(&output).unwrap();
        assert_eq!(text.matches("<<<<<<< ours").count(), 2, "{text}");
        // Ensure no trailing duplicated snippet from the overlapping span.
        assert!(!text.ends_with(r#"{"a": 10, "b": 20}"#), "{text}");
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_keyed_markers_do_not_slice_wrong_index() {
        let base = b"items:\n  - id: 1\n    v: a\n  - id: 2\n    v: b\n";
        let ours = b"items:\n  - id: 2\n    v: b_ours\n  - id: 1\n    v: a\n";
        let theirs = b"items:\n  - id: 1\n    v: a\n  - id: 2\n    v: b_theirs\n";
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            array_key: Some("id"),
            diff3: true,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output, conflicts } =
            merge_cst(base, ours, theirs, FormatId::Yaml, &opts).unwrap()
        else {
            panic!("expected keyed conflict");
        };
        assert_eq!(conflicts.len(), 1);
        let text = core::str::from_utf8(&output).unwrap();
        // With array_key set, branch_slice falls back to format_conflict_value
        // so `theirs` shows `b_theirs` (NOT index 0's `a`).
        assert!(text.contains("b_theirs"), "{text}");
        assert!(!text.contains("=======\n    v: a\n"), "{text}");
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
                DiffValue::Array(vec![
                    DiffValue::Int(1),
                    DiffValue::Int(2),
                    DiffValue::Int(3),
                    DiffValue::Int(4),
                ]),
            ),
        ]);

        let tight = MergeOptions {
            max_nodes: 3,
            ..MergeOptions::default()
        };
        assert_eq!(
            merge_values(&base, &ours, &theirs, &tight),
            Err(MergeError::Patch(PatchError::BudgetExceeded))
        );

        let base_bytes = br#"{"a": 1}"#;
        let ours_bytes = br#"{"a": 1, "b": 2}"#;
        let theirs_bytes = br#"{"a": 1, "arr": [1, 2, 3, 4]}"#;
        assert_eq!(
            merge_cst(base_bytes, ours_bytes, theirs_bytes, FormatId::Json, &tight),
            Err(MergeError::Patch(PatchError::BudgetExceeded))
        );

        // Exact node count for the added 4-element array (1 array + 4 ints = 5) succeeds.
        let exact = MergeOptions {
            max_nodes: 5,
            ..MergeOptions::default()
        };
        let (merged, conflicts) = merge_values(&base, &ours, &theirs, &exact).unwrap();
        assert!(conflicts.is_empty());
        assert!(merged.get_field("arr").is_some());
        assert!(matches!(
            merge_cst(base_bytes, ours_bytes, theirs_bytes, FormatId::Json, &exact),
            Ok(MergeResult::Clean(_))
        ));
    }

    #[test]
    fn conflict_markers_use_token_render_offsets_for_synthetic_tokens() {
        use crate::ops::edit::{EditStep, EditTarget, InsertSpec, Position, ValueSpec};

        let raw = b"{\n  \"before\": 1,\n  \"target\": 2,\n  \"after\": 3\n}\n";
        let mut ours_s = EditSession::parse(raw, FormatId::Json).unwrap();
        let mut base_s = EditSession::parse(raw, FormatId::Json).unwrap();
        let mut theirs_s = EditSession::parse(raw, FormatId::Json).unwrap();

        // Patch `before` (shifting offsets), rename `target` -> `renamed` (synthetic key +
        // original comma -> `lo.is_synth() && !hi.is_synth()`), update `after` and insert `synth`
        // (giving `after` an original key + synthetic value/comma -> `!lo.is_synth() && hi.is_synth()`,
        // and `synth` both synthetic -> `lo.is_synth() && hi.is_synth()`).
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

        // Verify `build_token_render_offsets` aligns every reachable token in the patched CST.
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

        // Verify all three synthetic-boundary combinations take the `build_token_render_offsets`
        // fallback path and resolve their exact rendered lines.
        let mut cache = None;
        for (ptr, want_line, want_lo_synth, want_hi_synth) in [
            ("/renamed", "  \"renamed\": 2,\n", true, false),
            ("/after", "  \"after\": 333333,\n", false, true),
            ("/synth", "  \"synth\": 777\n", true, true),
        ] {
            let (_, cur) =
                resolve_cst_steps(&mut ours_s, &decode_pointer(ptr).unwrap(), ptr).unwrap();
            let t = ours_s.tree();
            let p = t.parent_of(cur);
            let target = if !p.is_none() && t.kind_of(p).is_some_and(SyntaxKind::is_entry_or_item) {
                p
            } else {
                cur
            };
            let lo = t.token(t.first_token(target).unwrap()).unwrap().span;
            let hi = t.token(t.last_token(target).unwrap()).unwrap().span;
            assert_eq!(lo.is_synth(), want_lo_synth, "ptr={ptr}");
            assert_eq!(hi.is_synth(), want_hi_synth, "ptr={ptr}");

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

        // Exercise `render_conflict_markers` directly across synthetic-token conflicts.
        let conflicts = vec![
            MergeConflict {
                path: String::from("/renamed"),
                kind: ConflictKind::ModifyModify,
                base: Some(DiffValue::Int(2)),
                ours: Some(DiffValue::Int(2)),
                theirs: Some(DiffValue::Int(22)),
                message: String::from("both modified /renamed"),
            },
            MergeConflict {
                path: String::from("/after"),
                kind: ConflictKind::ModifyModify,
                base: Some(DiffValue::Int(3)),
                ours: Some(DiffValue::Int(333_333)),
                theirs: Some(DiffValue::Int(444_444)),
                message: String::from("both modified /after"),
            },
            MergeConflict {
                path: String::from("/synth"),
                kind: ConflictKind::AddAdd,
                base: None,
                ours: Some(DiffValue::Int(777)),
                theirs: Some(DiffValue::Int(888)),
                message: String::from("both added /synth"),
            },
        ];
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..MergeOptions::default()
        };
        let marked = render_conflict_markers(
            &mut base_s,
            &mut ours_s,
            &mut theirs_s,
            rendered,
            &committed.edits,
            &conflicts,
            FormatId::Json,
            &opts,
        );
        let text = core::str::from_utf8(&marked).unwrap();
        assert!(text.contains("  \"before\": 100000,\n"), "{text}");
        assert!(
            text.contains(
                "<<<<<<< ours (/renamed)\n  \"renamed\": 2,\n=======\n22\n>>>>>>> theirs\n"
            ),
            "{text}"
        );
        assert!(
            text.contains(
                "<<<<<<< ours (/after)\n  \"after\": 333333,\n=======\n444444\n>>>>>>> theirs\n"
            ),
            "{text}"
        );
        assert!(
            text.contains(
                "<<<<<<< ours (/synth)\n  \"synth\": 777\n=======\n888\n>>>>>>> theirs\n"
            ),
            "{text}"
        );

        // End-to-end `merge_cst` where inserting a new trailing key adds a synthetic comma onto
        // the conflicting previous last entry.
        let m_base = b"{\n  \"before\": 1,\n  \"conflict\": 2\n}\n";
        let m_ours = b"{\n  \"before\": 1,\n  \"conflict\": 10\n}\n";
        let m_theirs = b"{\n  \"before\": 100000,\n  \"conflict\": 20,\n  \"added\": 99\n}\n";
        let MergeResult::Conflicts {
            output: m_out,
            conflicts: m_conf,
        } = merge_cst(m_base, m_ours, m_theirs, FormatId::Json, &opts).unwrap()
        else {
            panic!("expected conflict markers");
        };
        assert_eq!(m_conf.len(), 1);
        let m_text = core::str::from_utf8(&m_out).unwrap();
        assert!(m_text.contains("  \"before\": 100000,\n"), "{m_text}");
        assert!(
            m_text.contains(
                "<<<<<<< ours (/conflict)\n  \"conflict\": 10,\n=======\n20\n>>>>>>> theirs\n"
            ),
            "{m_text}"
        );
        assert!(m_text.contains("  \"added\": 99\n"), "{m_text}");
    }

    #[test]
    fn conflict_markers_fall_back_to_render_offsets_when_remap_is_none() {
        use crate::ops::edit::EditTarget;

        let raw = b"{\n  \"conflict\": 2,\n  \"a\": 1,\n  \"b\": 3\n}\n";
        let mut ours_s = EditSession::parse(raw, FormatId::Json).unwrap();
        let mut base_s = EditSession::parse(raw, FormatId::Json).unwrap();
        let mut theirs_s = EditSession::parse(raw, FormatId::Json).unwrap();

        // Reordering `"a"` ahead of `"conflict"` produces a coarse dirty `TextEdit` covering
        // `"conflict"`'s original byte span while keeping `"conflict"`'s tokens non-synthetic.
        ours_s.reorder(EditTarget::Path(&[]), &[1, 0, 2]).unwrap();
        let committed = ours_s.commit(EditOptions::default()).unwrap();
        let rendered = &committed.bytes;

        let (_, cur) = resolve_cst_steps(
            &mut ours_s,
            &decode_pointer("/conflict").unwrap(),
            "/conflict",
        )
        .unwrap();
        let t = ours_s.tree();
        let p = t.parent_of(cur);
        let target = if !p.is_none() && t.kind_of(p).is_some_and(SyntaxKind::is_entry_or_item) {
            p
        } else {
            cur
        };
        let lo = t.token(t.first_token(target).unwrap()).unwrap().span;
        let hi = t.token(t.last_token(target).unwrap()).unwrap().span;
        assert!(!lo.is_synth() && !hi.is_synth());
        assert!(remap_token_span(lo.offset() as usize, hi.end(), &committed.edits).is_none());

        let mut cache = None;
        let (ls, le) = locate_conflict_line_range(
            &mut ours_s,
            rendered,
            &committed.edits,
            &mut cache,
            "/conflict",
        )
        .expect("must fall back to build_token_render_offsets instead of returning None");
        assert!(cache.is_some());
        assert_eq!(
            core::str::from_utf8(&rendered[ls..le]).unwrap(),
            "  \"conflict\": 2,\n"
        );

        let conflicts = vec![MergeConflict {
            path: String::from("/conflict"),
            kind: ConflictKind::ModifyModify,
            base: Some(DiffValue::Int(0)),
            ours: Some(DiffValue::Int(2)),
            theirs: Some(DiffValue::Int(20)),
            message: String::from("both modified /conflict"),
        }];
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..MergeOptions::default()
        };
        let marked = render_conflict_markers(
            &mut base_s,
            &mut ours_s,
            &mut theirs_s,
            rendered,
            &committed.edits,
            &conflicts,
            FormatId::Json,
            &opts,
        );
        let text = core::str::from_utf8(&marked).unwrap();
        // Marker must be placed inline between `"a"` and `"b"`, NOT dumped as unplaced after `}`.
        assert!(
            text.contains(
                "  \"a\": 1,\n<<<<<<< ours (/conflict)\n  \"conflict\": 2,\n=======\n20\n>>>>>>> theirs\n  \"b\": 3\n"
            ),
            "{text}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_without_trailing_newline_does_not_swallow_added_key_in_marker() {
        let base = b"conflict: 1";
        let ours = b"conflict: 10";
        let theirs = b"conflict: 20\nadded: 2";
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output, conflicts } =
            merge_cst(base, ours, theirs, FormatId::Yaml, &opts).unwrap()
        else {
            panic!("expected YAML conflict markers");
        };
        assert_eq!(conflicts.len(), 1);
        let text = core::str::from_utf8(&output).unwrap();
        let marker_end = text
            .find(">>>>>>> theirs\n")
            .expect("expected closing conflict marker");
        let added_pos = text.find("added: 2").expect("expected added key");
        assert!(
            text.contains(
                "<<<<<<< ours (/conflict)\nconflict: 10\n=======\nconflict: 20\n>>>>>>> theirs\n"
            ),
            "{text}"
        );
        assert!(
            added_pos > marker_end,
            "`added: 2` must stay outside conflict marker: {text}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_cross_spec_target_format_markers_preserve_untouched_sibling() {
        let base = br#"{"a": "base", "b": 2}"#;
        let ours = br#"{"a": "ours", "b": 2}"#;
        let theirs = br#"{"a": "theirs", "b": 2}"#;
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            edit_options: EditOptions {
                target_format: Some(FormatId::Yaml),
                ..EditOptions::default()
            },
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output, conflicts } =
            merge_cst(base, ours, theirs, FormatId::Json, &opts).unwrap()
        else {
            panic!("expected cross-spec conflict markers");
        };
        assert_eq!(conflicts.len(), 1);
        assert_eq!(conflicts[0].path, "/a");
        let text = core::str::from_utf8(&output).unwrap();
        let marker_start = text
            .find("<<<<<<< ours (/a)\n")
            .expect("expected conflict marker for /a");
        let marker_end = text
            .find(">>>>>>> theirs\n")
            .expect("expected closing conflict marker");
        let b_pos = text.find("b: 2").expect("expected untouched `b: 2`");
        assert!(
            b_pos < marker_start,
            "untouched `b: 2` must stay intact before trailing unplaced marker: {text}"
        );
        assert!(
            !text[marker_start..marker_end].contains("b: 2"),
            "`b: 2` must not be swallowed into `/a`'s conflict marker: {text}"
        );
        #[cfg(feature = "__columnar")]
        {
            assert!(
                text[marker_start..marker_end]
                    .contains("<<<<<<< ours (/a)\nours\n=======\ntheirs\n"),
                "marker block should format values using target_format (YAML): {text}"
            );
        }
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_cross_spec_yaml_to_json_diff3_markers_format_uniformly() {
        let base = b"a: base\nb: 2\n";
        let ours = b"a: ours\nb: 2\n";
        let theirs = b"a: theirs\nb: 2\n";
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            diff3: true,
            edit_options: EditOptions {
                target_format: Some(FormatId::Json),
                ..EditOptions::default()
            },
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output, conflicts } =
            merge_cst(base, ours, theirs, FormatId::Yaml, &opts).unwrap()
        else {
            panic!("expected cross-spec YAML->JSON conflict markers");
        };
        assert_eq!(conflicts.len(), 1);
        assert_eq!(conflicts[0].path, "/a");
        let text = core::str::from_utf8(&output).unwrap();
        let marker_start = text
            .find("<<<<<<< ours (/a)\n")
            .expect("expected conflict marker for /a");
        let marker_end = text
            .find(">>>>>>> theirs\n")
            .expect("expected closing conflict marker");
        let marker_block = &text[marker_start..marker_end + ">>>>>>> theirs\n".len()];
        assert_eq!(
            marker_block,
            "<<<<<<< ours (/a)\n\"ours\"\n||||||| base\n\"base\"\n=======\n\"theirs\"\n>>>>>>> theirs\n",
            "cross-spec diff3 marker block must format all branches uniformly as JSON: {text}"
        );
        assert!(
            !marker_block.contains("a: base") && !marker_block.contains("a: theirs"),
            "cross-spec marker block must not emit native YAML lines: {text}"
        );
        let b_pos = text
            .find("\"b\"")
            .expect("expected untouched JSON sibling `\"b\"`");
        assert!(
            b_pos < marker_start,
            "untouched JSON sibling must stay intact before trailing unplaced marker: {text}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_block_scalar_marker_does_not_swallow_following_sibling() {
        let base = b"msg: |\n  base\nkeep: 1\n";
        let ours = b"msg: |\n  ours\nkeep: 1\n";
        let theirs = b"msg: |\n  theirs\nkeep: 1\n";

        for diff3 in [false, true] {
            let opts = MergeOptions {
                strategy: ConflictStrategy::Markers,
                diff3,
                ..MergeOptions::default()
            };
            let MergeResult::Conflicts { output, conflicts } =
                merge_cst(base, ours, theirs, FormatId::Yaml, &opts).unwrap()
            else {
                panic!("expected YAML block scalar conflict markers");
            };
            assert_eq!(conflicts.len(), 1);
            assert_eq!(conflicts[0].path, "/msg");
            let text = core::str::from_utf8(&output).unwrap();
            let marker_start = text
                .find("<<<<<<< ours (/msg)\n")
                .expect("expected conflict marker for /msg");
            let marker_end = text
                .find(">>>>>>> theirs\n")
                .expect("expected closing conflict marker");
            assert!(
                !text[marker_start..marker_end].contains("keep: 1"),
                "`keep: 1` must not be swallowed inside conflict marker (diff3={diff3}): {text}"
            );
            assert_eq!(
                &text[marker_end + ">>>>>>> theirs\n".len()..],
                "keep: 1\n",
                "`keep: 1` must remain untouched outside conflict marker (diff3={diff3}): {text}"
            );
            assert!(
                text[marker_start..marker_end].contains("msg: |\n  ours\n"),
                "ours block scalar should stay intact inside marker: {text}"
            );
            assert!(
                text[marker_start..marker_end].contains("msg: |\n  theirs\n"),
                "theirs block scalar should stay intact inside marker: {text}"
            );
            if diff3 {
                assert!(
                    text[marker_start..marker_end].contains("||||||| base\nmsg: |\n  base\n"),
                    "base block scalar should stay intact inside diff3 marker: {text}"
                );
            }
        }
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn merge_yaml_merge_key_delete_modify_diff3_formats_uniformly() {
        let fmt_val = |s: &str| {
            String::from_utf8(format_conflict_value(
                &DiffValue::String(String::from(s)),
                FormatId::Yaml,
            ))
            .unwrap()
        };
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            diff3: true,
            guard_yaml_anchors: false,
            ..MergeOptions::default()
        };
        let expected_marker = alloc::format!(
            "<<<<<<< ours (/svc/k)\n||||||| base\n{}=======\n{}>>>>>>> theirs\n",
            fmt_val("base"),
            fmt_val("theirs"),
        );

        // Both directions where exactly one of `base`/`theirs` inherits `/svc/k` via `<<`:
        // neither branch may mix a bare formatted value with a native `k: ...` YAML line.
        type Case<'a> = (&'a str, &'a [u8], &'a [u8], &'a [u8]);
        let cases: &[Case<'_>] = &[
            (
                "base inherited via <<, theirs direct",
                b"defaults: &d\n  k: base\nsvc:\n  <<: *d\n  keep: 1\n",
                b"defaults: &d\n  k: base\nsvc:\n  keep: 1\n",
                b"defaults: &d\n  k: base\nsvc:\n  <<: *d\n  k: theirs\n  keep: 1\n",
            ),
            (
                "base direct, theirs inherited via <<",
                b"defaults: &d\n  k: theirs\nsvc:\n  k: base\n  keep: 1\n",
                b"defaults: &d\n  k: theirs\nsvc:\n  keep: 1\n",
                b"defaults: &d\n  k: theirs\nsvc:\n  <<: *d\n  keep: 1\n",
            ),
        ];

        for &(label, base, ours, theirs) in cases {
            let MergeResult::Conflicts { output, conflicts } =
                merge_cst(base, ours, theirs, FormatId::Yaml, &opts).unwrap()
            else {
                panic!("{label}: expected DeleteModify conflict markers");
            };
            assert_eq!(conflicts.len(), 1, "{label}");
            assert_eq!(conflicts[0].kind, ConflictKind::DeleteModify, "{label}");
            assert_eq!(conflicts[0].path, "/svc/k", "{label}");
            let text = core::str::from_utf8(&output).unwrap();
            let marker_pos = text
                .find("<<<<<<< ours (/svc/k)\n")
                .unwrap_or_else(|| panic!("{label}: missing marker in:\n{text}"));
            let marker_block = &text[marker_pos..];
            assert!(
                !marker_block.contains("k: base") && !marker_block.contains("k: theirs"),
                "{label}: marker block must not mix native YAML lines with formatted values:\n{marker_block}"
            );
            assert_eq!(marker_block, expected_marker, "{label}");
        }
    }

    #[cfg(feature = "fmt-xml")]
    #[test]
    fn merge_xml_does_not_swallow_added_sibling_in_marker() {
        let base = b"<r>\n  <c>1</c>\n</r>";
        let ours = b"<r>\n  <c>10</c>\n</r>";
        let theirs = b"<r>\n  <c>20</c>\n  <added>2</added>\n</r>";
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts { output, conflicts } =
            merge_cst(base, ours, theirs, FormatId::Xml, &opts).unwrap()
        else {
            panic!("expected XML conflict markers");
        };
        assert_eq!(conflicts.len(), 1);
        let text = core::str::from_utf8(&output).unwrap();
        let marker_start = text
            .find("<<<<<<< ours (/r/c)\n")
            .expect("expected XML conflict marker");
        let marker_end = text
            .find(">>>>>>> theirs\n")
            .expect("expected closing XML conflict marker");
        let added_pos = text
            .find("<added>2</added>")
            .expect("expected added element");
        assert!(
            !text[marker_start..marker_end].contains("<added>"),
            "`<added>` must not be swallowed inside conflict marker: {text}"
        );
        assert!(
            added_pos > marker_end,
            "`<added>2</added>` must appear after closing marker: {text}"
        );
    }

    #[cfg(feature = "fmt-html")]
    #[test]
    fn merge_html_markers_route_overlapping_splice_to_unplaced_without_stale_offsets() {
        // Unclosed `<p>` (implicitly closed by `<div>`) has `inner.end == outer.end`: editing
        // `#text` in `theirs` emits a non-conflicting splice touching `<p>`'s original exclusive
        // end while shifting preceding offsets in `<section>`. `locate_conflict_line_range` must
        // return `None` instead of slicing post-edit HTML with stale pre-edit CST offsets.
        let base = b"<html>\n<body>\n  <section id=\"pre\">short</section>\n  <p id=\"a\">base<div>tail</div>\n</body>\n</html>\n";
        let ours = b"<html>\n<body>\n  <section id=\"pre\">short</section>\n  <p id=\"ours\">base<div>tail</div>\n</body>\n</html>\n";
        let theirs = b"<html>\n<body>\n  <section id=\"pre\">much longer shifted prefix</section>\n  <p id=\"theirs\">updated<div>tail</div>\n</body>\n</html>\n";
        for diff3 in [false, true] {
            let opts = MergeOptions {
                strategy: ConflictStrategy::Markers,
                diff3,
                ..MergeOptions::default()
            };
            let MergeResult::Conflicts { output, conflicts } =
                merge_cst(base, ours, theirs, FormatId::Html, &opts).unwrap()
            else {
                panic!("expected HTML conflict markers");
            };
            assert_eq!(conflicts.len(), 1);
            assert_eq!(conflicts[0].path, "/html/body/p/@id");
            let text = core::str::from_utf8(&output).unwrap();
            assert!(
                text.contains("<section id=\"pre\">much longer shifted prefix</section>\n"),
                "preceding edited element must remain intact: {text}"
            );
            assert!(
                text.contains("<p id=\"ours\">updated<div>tail</div>\n"),
                "merged non-conflicting text edit must remain intact: {text}"
            );
            let close_html = text.find("</html>\n").expect("expected closing html");
            let marker_pos = text
                .find("<<<<<<< ours (/html/body/p/@id)\n")
                .expect("expected unplaced HTML conflict marker");
            assert!(
                marker_pos > close_html,
                "overlapping HTML conflict must be routed cleanly to trailing unplaced section: {text}"
            );
            let marker_block = &text[marker_pos..];
            assert!(
                !marker_block.contains("<p id=\"theirs\">")
                    && !marker_block.contains("<p id=\"a\">"),
                "unplaced marker sections must format uniformly without mixing native HTML lines: {marker_block}"
            );
            let fmt_val = |s: &str| {
                String::from_utf8(format_conflict_value(
                    &DiffValue::String(String::from(s)),
                    FormatId::Html,
                ))
                .unwrap()
            };
            let expected_block = if diff3 {
                alloc::format!(
                    "<<<<<<< ours (/html/body/p/@id)\n{}||||||| base\n{}=======\n{}>>>>>>> theirs\n",
                    fmt_val("ours"),
                    fmt_val("a"),
                    fmt_val("theirs"),
                )
            } else {
                alloc::format!(
                    "<<<<<<< ours (/html/body/p/@id)\n{}=======\n{}>>>>>>> theirs\n",
                    fmt_val("ours"),
                    fmt_val("theirs"),
                )
            };
            assert_eq!(marker_block, expected_block);
        }

        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            diff3: true,
            ..MergeOptions::default()
        };

        // Also exercise `locate_conflict_line_range` directly on an HTML `EditSession` whose
        // `reorder` produces a splice touching `<p>`'s pre-edit `hi - 1` byte (unclosed `<p>`
        // avoids common `>` suffix trimming).
        use crate::ops::edit::{EditStep, EditTarget};
        let html = b"<html>\n<body>\n  <p>first\n  <div>second</div>\n</body>\n</html>\n";
        let mut ours_s = EditSession::parse(html, FormatId::Html).unwrap();
        let mut base_s = EditSession::parse(html, FormatId::Html).unwrap();
        let mut theirs_s = EditSession::parse(html, FormatId::Html).unwrap();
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
                "/html/body/p",
            )
            .is_none()
        );
        assert!(
            cache.is_none(),
            "must not populate pre-edit HTML render offset cache"
        );

        let direct_conflicts = vec![MergeConflict {
            path: String::from("/html/body/p"),
            kind: ConflictKind::ModifyModify,
            base: Some(DiffValue::String(String::from("base"))),
            ours: Some(DiffValue::String(String::from("first"))),
            theirs: Some(DiffValue::String(String::from("theirs"))),
            message: String::from("both modified /html/body/p"),
        }];
        let marked = render_conflict_markers(
            &mut base_s,
            &mut ours_s,
            &mut theirs_s,
            &committed.bytes,
            &committed.edits,
            &direct_conflicts,
            FormatId::Html,
            &opts,
        );
        let direct_text = core::str::from_utf8(&marked).unwrap();
        let rendered_str = core::str::from_utf8(&committed.bytes).unwrap();
        assert!(
            direct_text.starts_with(rendered_str),
            "reordered HTML body must remain intact before unplaced marker: {direct_text}"
        );
        let direct_marker = &direct_text[rendered_str.len()..];
        let fmt_val = |s: &str| {
            String::from_utf8(format_conflict_value(
                &DiffValue::String(String::from(s)),
                FormatId::Html,
            ))
            .unwrap()
        };
        assert!(
            !direct_marker.contains("<p>"),
            "direct unplaced HTML marker must not mix native HTML lines with scalar values: {direct_marker}"
        );
        assert_eq!(
            direct_marker,
            alloc::format!(
                "<<<<<<< ours (/html/body/p)\n{}||||||| base\n{}=======\n{}>>>>>>> theirs\n",
                fmt_val("first"),
                fmt_val("base"),
                fmt_val("theirs"),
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
        let base = br#"{"a":1,"b":1}"#;
        let ours = br#"{"a":2,"b":20}"#;
        let theirs = br#"{"a":3,"b":30}"#;
        let opts = MergeOptions {
            strategy: ConflictStrategy::Markers,
            ..MergeOptions::default()
        };
        let MergeResult::Conflicts {
            output: rendered,
            conflicts,
        } = merge_cst(base, ours, theirs, FormatId::Json, &opts).unwrap()
        else {
            panic!("expected conflict");
        };
        assert_eq!(conflicts.len(), 2);
        let text = core::str::from_utf8(&rendered).unwrap();
        assert_eq!(
            text.matches(r#"{"a":2,"b":20}"#).count(),
            1,
            "overlapping same-line conflict must not duplicate source line:\n{text}"
        );
        assert_eq!(text.matches("<<<<<<< ours").count(), 2, "{text}");
    }
}
