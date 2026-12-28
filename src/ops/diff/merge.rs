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
use crate::model::cst::tree::{ChildId, CstTree, NodeId};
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

/// Performs a semantic 3-way merge over `(base, ours, theirs)` [`DiffValue`]s.
pub fn merge_values(
    base: &DiffValue,
    ours: &DiffValue,
    theirs: &DiffValue,
    opts: &MergeOptions<'_>,
) -> Result<(DiffValue, Vec<MergeConflict>), MergeError> {
    let mut plan = MergePlan::new(opts);
    plan.merge_node("", Some(base), Some(ours), Some(theirs), 0)?;
    let (ops, unresolved, _) = plan.finalize(opts.effective_strategy());
    let popts = PatchOptions {
        max_depth: opts.max_depth,
        ..PatchOptions::default()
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
    if ours == theirs || base == theirs {
        return Ok(MergeResult::Clean(ours.to_vec()));
    }
    if base == ours {
        return Ok(MergeResult::Clean(theirs.to_vec()));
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

    if check_guards {
        let guards: BTreeSet<String> = guards.into_iter().collect();
        if let Some((t, g)) = touched.iter().find_map(|t| {
            guards
                .iter()
                .find(|g| pointer_overlaps(g, t))
                .map(|g| (t, g))
        }) {
            return Err(MergeError::YamlAnchorGuard {
                path: if t.is_empty() { g } else { t }.clone(),
                reason: "concurrent edit touches a YAML anchor, alias, or merge-key subtree",
            });
        }
    }

    ours_s.set_comment_policy(opts.edit_options.comment_policy);
    ours_s.set_edit_anchors(!check_guards && opts.edit_options.edit_anchors);
    let popts = PatchOptions {
        max_depth: opts.max_depth,
        ..PatchOptions::default()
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

use crate::model::pointer::{overlaps as pointer_overlaps, push_seg};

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

fn remap_offset(orig: usize, edits: &[TextEdit]) -> Option<usize> {
    let mut delta = 0isize;
    for e in edits {
        if e.end <= orig {
            delta += e.replacement.len() as isize - (e.end - e.start) as isize;
        } else if e.start < orig {
            return None;
        } else {
            break;
        }
    }
    usize::try_from(orig as isize + delta).ok()
}

fn rendered_node_byte_range(tree: &CstTree, target: NodeId) -> Option<(usize, usize)> {
    let (ft, lt) = (tree.first_token(target)?, tree.last_token(target)?);
    let tlen = |ps: &[crate::model::cst::TriviaPiece]| -> usize {
        ps.iter().map(|p| p.as_span_ref().len() as usize).sum()
    };
    let (mut pos, mut start, mut end) = (0usize, None, None);
    let mut stack = vec![ChildId::node(tree.root()).ok()?];
    while let Some(cid) = stack.pop() {
        if let Some(tid) = cid.as_token() {
            let (lead, body, trail) = (
                tlen(tree.leading_trivia(tid)),
                tree.token_bytes(tid).len(),
                tlen(tree.trailing_trivia(tid)),
            );
            if tid == ft {
                start = Some(pos + lead);
            }
            if tid == lt {
                end = Some(pos + lead + body);
                break;
            }
            pos += lead + body + trail;
        } else if let Some(nid) = cid.as_node() {
            stack.extend(tree.children_of(nid).iter().rev().copied());
        }
    }
    start.zip(end)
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
    let use_native_branch_lines =
        !matches!(format, FormatId::Json | FormatId::Jsonc | FormatId::Json5);
    let base_bytes = base_s.tree().source().as_bytes().to_vec();
    let theirs_bytes = theirs_s.tree().source().as_bytes().to_vec();
    let branch_slice = |sess: &mut EditSession, bytes: &[u8], path: &str| -> Vec<u8> {
        if !use_native_branch_lines {
            return Vec::new();
        }
        locate_conflict_line_range(sess, bytes, &[], path)
            .map(|(s, e)| bytes[s..e].to_vec())
            .unwrap_or_default()
    };
    let (mut repls, mut unplaced) = (Vec::new(), Vec::new());
    for c in conflicts {
        let base_sl = if opts.diff3 {
            branch_slice(base_s, &base_bytes, &c.path)
        } else {
            Vec::new()
        };
        let theirs_sl = branch_slice(theirs_s, &theirs_bytes, &c.path);
        match locate_conflict_line_range(ours_s, src, edits, &c.path) {
            Some((s, e)) => repls.push((
                s,
                e,
                format_marker_block(c, &base_sl, &src[s..e], &theirs_sl, format, opts),
            )),
            None => unplaced.push((c, base_sl, theirs_sl)),
        }
    }
    repls.sort_unstable_by_key(|&(s, e, _)| (s, e));
    let (mut out, mut cursor) = (Vec::with_capacity(src.len() + conflicts.len() * 96), 0usize);
    for (s, e, block) in repls {
        if s >= cursor {
            out.extend_from_slice(&src[cursor..s]);
            cursor = e;
        }
        out.extend_from_slice(&block);
    }
    out.extend_from_slice(&src[cursor..]);
    if !unplaced.is_empty() && !out.is_empty() && !out.ends_with(b"\n") {
        out.push(b'\n');
    }
    for (c, base_sl, theirs_sl) in unplaced {
        out.extend_from_slice(&format_marker_block(
            c, &base_sl, b"", &theirs_sl, format, opts,
        ));
    }
    out
}

fn locate_conflict_line_range(
    session: &mut EditSession,
    src: &[u8],
    edits: &[TextEdit],
    pointer: &str,
) -> Option<(usize, usize)> {
    let (_, cur) = resolve_cst_steps(session, &decode_pointer(pointer).ok()?, pointer).ok()?;
    let (t, p) = (session.tree(), session.tree().parent_of(cur));
    let target = if !p.is_none() && t.kind_of(p).is_some_and(SyntaxKind::is_entry_or_item) {
        p
    } else {
        cur
    };
    let (lo, hi) = (
        t.token(t.first_token(target)?)?.span,
        t.token(t.last_token(target)?)?.span,
    );
    let (s, e) = if !lo.is_synth() && !hi.is_synth() {
        (
            remap_offset(lo.offset() as usize, edits)?,
            remap_offset(hi.end(), edits)?,
        )
    } else {
        rendered_node_byte_range(t, target)?
    };
    let (s, e) = (s.min(src.len()), e.min(src.len()));
    let ls = src[..s]
        .iter()
        .rposition(|&b| b == b'\n')
        .map_or(0, |i| i + 1);
    let le = src[e..]
        .iter()
        .position(|&b| b == b'\n')
        .map_or(src.len(), |r| e + r + 1);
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
        assert_eq!(
            merge_cst(raw, raw, raw, FormatId::Json, &MergeOptions::default()).unwrap(),
            MergeResult::Clean(raw.to_vec())
        );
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
}
