//! Dedicated 4-stage best-first utility-per-byte & sibling-folding Markdown outline engine
//! operating directly on [`MarkdownIndex`] (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

use alloc::collections::{BTreeSet, BinaryHeap};
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;
use core::cmp::Ordering;
use core::fmt::{self, Write as _};

use crate::formats::markdown::frontmatter::{FmValue, parse_frontmatter};
use crate::formats::markdown::{MarkdownIndex, MarkdownOptions, scan_markdown_bytes};
use crate::host::NeverCancel;

use super::{
    BYTES_PER_TOKEN, OutlineEntry, OutlineError, OutlineKind, OutlineOptions, OutlineReport,
    push_json_str, truncate_to_utf8_budget,
};

const FOLD_EST_BYTES: usize = 52;
const WIDE_SIBLING_THRESHOLD: usize = 32;
const WIDE_HEAD_COUNT: usize = 6;
const WIDE_TAIL_COUNT: usize = 2;
const WIDE_TOP_COUNT: usize = 24;
const MAX_FM_DIGEST_BYTES: usize = 120;

/// Zero-allocation [`fmt::Write`] sink that counts exact UTF-8 byte lengths.
struct LenWriter(usize);

impl fmt::Write for LenWriter {
    #[inline]
    fn write_str(&mut self, s: &str) -> fmt::Result {
        self.0 = self.0.saturating_add(s.len());
        Ok(())
    }
}

/// Precomputed structured payload for a 4-stage Markdown outline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MarkdownOutline {
    /// Optional Stage 1 compact frontmatter digest line (e.g. `fm: {title:"...", tags:list[2]}`).
    pub frontmatter_digest: Option<String>,
    /// Final rendered lines in strict document order (including fold range-pointer lines).
    pub lines: Vec<MarkdownOutlineLine>,
    /// Effective UTF-8 byte budget enforced.
    pub budget_bytes: usize,
    /// Exact UTF-8 byte length of the rendered text output (`<= budget_bytes`).
    pub used_bytes: usize,
    /// Total headings in the document.
    pub total_headings: usize,
    /// Number of headings expanded individually.
    pub shown_headings: usize,
    /// Number of headings collapsed into range-pointer fold lines.
    pub folded_headings: usize,
}

/// Single line/node emitted by the 4-stage Markdown outline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MarkdownOutlineLine {
    /// `true` for a range-pointer fold line (`⋯ +N H2 ...`), `false` for an expanded heading.
    pub is_fold: bool,
    /// Heading level (`1..=6`).
    pub level: u8,
    /// Display title (heading title or `[first..last]` label for folds).
    pub title: String,
    /// 1-based start line.
    pub line_start: u64,
    /// 1-based end line.
    pub line_end: u64,
    /// Subtree UTF-8 byte length covered by this heading or fold run.
    pub byte_len: u64,
    /// Number of collapsed headings (`1` for an expanded heading, `N` for a fold run).
    pub count: usize,
    /// Annotation tier achieved (`0..=3` for expanded headings, `0` for folds).
    pub tier: u8,
    /// Rendered single-line UTF-8 text (without trailing newline).
    pub text: String,
}

#[derive(Clone, Copy)]
struct HeapItem {
    /// Priority = `utility / estimated_marginal_bytes`.
    score: f64,
    h_idx: usize,
    parent_slot: usize,
    pos_in_parent: usize,
}

impl PartialEq for HeapItem {
    fn eq(&self, other: &Self) -> bool {
        self.score.to_bits() == other.score.to_bits() && self.h_idx == other.h_idx
    }
}
impl Eq for HeapItem {}
impl PartialOrd for HeapItem {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for HeapItem {
    fn cmp(&self, other: &Self) -> Ordering {
        self.score
            .total_cmp(&other.score)
            .then_with(|| other.h_idx.cmp(&self.h_idx))
    }
}

struct HeadingMeta {
    line_start: u64,
    line_end: u64,
    subtree_bytes: u64,
    code_count: usize,
    code_langs: Vec<String>,
    table_count: usize,
    table_shape: Option<(u16, u32)>,
    table_cols: Vec<String>,
    task_done: u32,
    task_total: u32,
    link_count: u32,
    utility: f64,
}

#[inline]
fn total_rendered_bytes(fm_len: usize, line_count: usize, sum_line_bytes: usize) -> usize {
    if fm_len > 0 {
        fm_len
            .saturating_add(line_count)
            .saturating_add(sum_line_bytes)
    } else {
        line_count.saturating_sub(1).saturating_add(sum_line_bytes)
    }
}

/// Computes a 4-stage budget-constrained Markdown outline directly from raw UTF-8 bytes
/// without allocating a [`crate::model::TreeTape`].
pub fn outline_markdown_bytes(
    bytes: &[u8],
    opts: &OutlineOptions,
) -> Result<OutlineReport, OutlineError> {
    let md_opts = MarkdownOptions::default();
    let index = scan_markdown_bytes(bytes, &md_opts, &NeverCancel)
        .map_err(|e| OutlineError::Source(e.into()))?;
    Ok(outline_markdown_index(bytes, &index, opts))
}

/// Computes a 4-stage budget-constrained Markdown outline from a pre-scanned [`MarkdownIndex`].
#[must_use]
pub fn outline_markdown_index(
    bytes: &[u8],
    index: &MarkdownIndex,
    opts: &OutlineOptions,
) -> OutlineReport {
    let budget = opts.effective_budget_bytes();
    let token_mode = opts.budget_tokens.is_some();
    let total_headings = index.headings.len();

    // Stage 1: Compact frontmatter digest (capped at min(120, floor(0.15 * budget))).
    let fm_cap = MAX_FM_DIGEST_BYTES.min((budget.saturating_mul(15)) / 100);
    let fm_digest = if fm_cap >= 8 {
        build_frontmatter_digest(bytes, index, fm_cap)
    } else {
        None
    };

    if total_headings == 0 {
        let mut lines = Vec::new();
        let mut used = 0usize;
        let active_fm = fm_digest.filter(|fm| fm.len() <= budget);
        if let Some(ref fm) = active_fm {
            used = fm.len();
        }
        if budget > used.saturating_add(4) && bytes.iter().any(|b| !b.is_ascii_whitespace()) {
            let line_end = index.stats.lines.max(1);
            let mut txt = format!("(document) [L1-L{line_end}] (");
            write_size(&mut txt, bytes.len() as u64, token_mode);
            txt.push(')');
            let avail = if used > 0 {
                budget.saturating_sub(used + 1)
            } else {
                budget
            };
            let final_txt = if txt.len() <= avail {
                txt
            } else {
                truncate_to_utf8_budget(&format!("[L1-L{line_end}]"), avail)
            };
            if !final_txt.is_empty() {
                used = if used > 0 {
                    used + 1 + final_txt.len()
                } else {
                    final_txt.len()
                };
                lines.push(MarkdownOutlineLine {
                    is_fold: false,
                    level: 0,
                    title: String::from("(document)"),
                    line_start: 1,
                    line_end,
                    byte_len: bytes.len() as u64,
                    count: 1,
                    tier: 0,
                    text: final_txt,
                });
            }
        }
        return OutlineReport {
            format: String::from("markdown"),
            kind: OutlineKind::Tree,
            byte_len: Some(bytes.len() as u64),
            record_count: Some(1),
            record_count_partial: false,
            sampled_rows: None,
            root_type: Some(String::from("markdown")),
            column_count: None,
            entries: Vec::new(),
            columns: Vec::new(),
            omitted: 0,
            truncated: false,
            md_outline: Some(MarkdownOutline {
                frontmatter_digest: active_fm,
                lines,
                budget_bytes: budget,
                used_bytes: used,
                total_headings: 0,
                shown_headings: 0,
                folded_headings: 0,
            }),
        };
    }

    // Stage 2: Build hierarchy, per-heading metadata, prefix sums, utility scores, and priors.
    let line_ends = index.section_line_ends();
    let mut meta: Vec<HeadingMeta> = Vec::with_capacity(total_headings);
    let mut children: Vec<Vec<usize>> = vec![Vec::new(); total_headings + 1];
    let mut parent_slot_of: Vec<usize> = vec![0; total_headings];
    let mut pos_in_parent: Vec<usize> = vec![0; total_headings];

    for (hi, h) in index.headings.iter().enumerate() {
        let pslot = h.parent_idx.map_or(0, |pi| pi + 1);
        parent_slot_of[hi] = pslot;
        pos_in_parent[hi] = children[pslot].len();
        children[pslot].push(hi);

        let subtree_bytes = h.section_end.saturating_sub(h.byte_start);
        meta.push(HeadingMeta {
            line_start: u64::from(h.line_start),
            line_end: line_ends[hi],
            subtree_bytes,
            code_count: h.code_block_count as usize,
            code_langs: Vec::new(),
            table_count: h.table_count as usize,
            table_shape: None,
            table_cols: Vec::new(),
            task_done: h.task_checked_count,
            task_total: h.task_checked_count.saturating_add(h.task_unchecked_count),
            link_count: h.link_count,
            utility: 0.0,
        });
    }

    for cb in &index.code_blocks {
        if let Some(si) = cb.section_idx
            && let Some(m) = meta.get_mut(si)
            && !cb.lang.is_empty()
            && m.code_langs.len() < 4
            && !m.code_langs.iter().any(|l| l == &cb.lang)
        {
            m.code_langs.push(cb.lang.clone());
        }
    }
    for tbl in &index.tables {
        if let Some(si) = tbl.section_idx
            && let Some(m) = meta.get_mut(si)
        {
            if m.table_shape.is_none() {
                m.table_shape = Some((tbl.col_count, tbl.row_count));
            }
            if m.table_cols.is_empty() && !tbl.headers.is_empty() {
                m.table_cols = tbl
                    .headers
                    .iter()
                    .take(6)
                    .map(|c| c.trim())
                    .filter(|c| !c.is_empty())
                    .map(String::from)
                    .collect();
            }
        }
    }

    // Prefix sums of subtree bytes for O(1) fold-line size computation.
    let mut prefix_bytes: Vec<Vec<u64>> = Vec::with_capacity(total_headings + 1);
    for kids in &children {
        if kids.is_empty() {
            prefix_bytes.push(Vec::new());
            continue;
        }
        let mut psum = Vec::with_capacity(kids.len() + 1);
        psum.push(0u64);
        let mut acc = 0u64;
        for &hi in kids {
            acc = acc.saturating_add(meta[hi].subtree_bytes);
            psum.push(acc);
        }
        prefix_bytes.push(psum);
    }

    for (hi, h) in index.headings.iter().enumerate() {
        let pslot = parent_slot_of[hi];
        let sib_count = children[pslot].len();
        let sib_pos = pos_in_parent[hi];
        meta[hi].utility = compute_utility(h.level, &meta[hi], sib_pos, sib_count);
    }

    let max_depth = opts.max_depth;

    // Stage 3: Incremental O(log sibling_count) fold-delta-aware best-first BinaryHeap.
    let mut selected = vec![false; total_headings];
    let mut selected_children: Vec<BTreeSet<usize>> = vec![BTreeSet::new(); total_headings + 1];
    let mut deferred_children: Vec<Vec<usize>> = vec![Vec::new(); total_headings + 1];
    let mut parent_failed: Vec<bool> = vec![false; total_headings + 1];
    let mut heap: BinaryHeap<HeapItem> = BinaryHeap::new();

    let push_parent_children = |pslot: usize,
                                children: &[Vec<usize>],
                                meta: &[HeadingMeta],
                                selected_children: &[BTreeSet<usize>],
                                deferred: &mut Vec<Vec<usize>>,
                                heap: &mut BinaryHeap<HeapItem>| {
        let kids = &children[pslot];
        if kids.is_empty() {
            return;
        }
        let eligible: Vec<usize> = kids
            .iter()
            .enumerate()
            .filter_map(|(pos, &hi)| {
                max_depth
                    .is_none_or(|md| usize::from(index.headings[hi].level) <= md)
                    .then_some(pos)
            })
            .collect();
        if eligible.is_empty() {
            return;
        }
        if eligible.len() <= WIDE_SIBLING_THRESHOLD {
            for pos in eligible {
                let hi = kids[pos];
                let cost = marginal_cost_est(hi, index, pos, kids.len(), &selected_children[pslot]);
                heap.push(HeapItem {
                    score: meta[hi].utility / cost,
                    h_idx: hi,
                    parent_slot: pslot,
                    pos_in_parent: pos,
                });
            }
        } else {
            // Head(6) U Tail(2) U Top-24 by (code_count + 2*table_count, subtree_bytes).
            let mut keep = BTreeSet::new();
            for &pos in eligible.iter().take(WIDE_HEAD_COUNT) {
                keep.insert(pos);
            }
            for &pos in eligible
                .iter()
                .skip(eligible.len().saturating_sub(WIDE_TAIL_COUNT))
            {
                keep.insert(pos);
            }
            let mut ranked: Vec<(usize, usize, u64)> = eligible
                .iter()
                .map(|&pos| {
                    let hi = kids[pos];
                    let rich = meta[hi]
                        .code_count
                        .saturating_add(meta[hi].table_count.saturating_mul(2));
                    (pos, rich, meta[hi].subtree_bytes)
                })
                .collect();
            ranked.sort_by(|a, b| {
                b.1.cmp(&a.1)
                    .then_with(|| b.2.cmp(&a.2))
                    .then_with(|| a.0.cmp(&b.0))
            });
            for &(pos, _, _) in ranked.iter().take(WIDE_TOP_COUNT) {
                keep.insert(pos);
            }
            for &pos in &keep {
                let hi = kids[pos];
                let cost = marginal_cost_est(hi, index, pos, kids.len(), &selected_children[pslot]);
                heap.push(HeapItem {
                    score: meta[hi].utility / cost,
                    h_idx: hi,
                    parent_slot: pslot,
                    pos_in_parent: pos,
                });
            }
            // Store deferred indices in ascending priority (best at end for O(1) pop).
            let mut rem: Vec<usize> = ranked
                .into_iter()
                .map(|(pos, _, _)| pos)
                .filter(|pos| !keep.contains(pos))
                .collect();
            rem.reverse();
            deferred[pslot] = rem;
        }
    };

    let fold_len = |pslot: usize, start: usize, end: usize, include_size: bool| -> usize {
        let kids = &children[pslot];
        let total_b = prefix_bytes[pslot][end].saturating_sub(prefix_bytes[pslot][start]);
        let mut lw = LenWriter(0);
        write_fold_text(
            &mut lw,
            kids,
            start,
            end,
            total_b,
            index,
            &meta,
            token_mode,
            include_size,
        );
        lw.0
    };

    let heading_len_t0 = |hi: usize| -> usize {
        let mut lw = LenWriter(0);
        write_heading_line(&mut lw, index, &meta, hi, 0, token_mode);
        lw.0
    };

    // Reserve budget for frontmatter digest if present.
    let mut active_fm = fm_digest.filter(|fm| fm.len() < budget);
    let fm_len = active_fm.as_ref().map_or(0, String::len);

    // Push top-level children (parent slot 0).
    push_parent_children(
        0,
        &children,
        &meta,
        &selected_children,
        &mut deferred_children,
        &mut heap,
    );

    let mut tiers = vec![0u8; total_headings];
    let mut selected_count = 0usize;

    let root_count = children[0].len();
    let mut line_count = usize::from(root_count > 0);
    let mut include_fold_size = true;
    let mut sum_line_bytes = if root_count > 0 {
        fold_len(0, 0, root_count, true)
    } else {
        0
    };
    let mut cur_bytes = total_rendered_bytes(fm_len, line_count, sum_line_bytes);

    if fm_len > 0 && cur_bytes > budget {
        include_fold_size = false;
        sum_line_bytes = if root_count > 0 {
            fold_len(0, 0, root_count, false)
        } else {
            0
        };
        cur_bytes = total_rendered_bytes(fm_len, line_count, sum_line_bytes);
    }

    let delta_for_insert = |pslot: usize,
                            pos: usize,
                            hi: usize,
                            cur_lc: usize,
                            cur_sb: usize,
                            sel_sibs: &BTreeSet<usize>,
                            inc_size: bool|
     -> (usize, usize) {
        let sib_count = children[pslot].len();
        let run_start = sel_sibs.range(..pos).next_back().map_or(0, |&l| l + 1);
        let run_end = sel_sibs
            .range(pos + 1..)
            .next()
            .copied()
            .unwrap_or(sib_count);

        let mut lc = cur_lc;
        let mut sb = cur_sb;

        // Remove the old fold line covering [run_start..run_end).
        let old_fl = fold_len(pslot, run_start, run_end, inc_size);
        lc = lc.saturating_sub(1);
        sb = sb.saturating_sub(old_fl);

        // Add the heading line itself (tier 0).
        lc = lc.saturating_add(1);
        sb = sb.saturating_add(heading_len_t0(hi));

        // Add left split fold if non-empty.
        if pos > run_start {
            lc = lc.saturating_add(1);
            sb = sb.saturating_add(fold_len(pslot, run_start, pos, inc_size));
        }
        // Add right split fold if non-empty.
        if pos + 1 < run_end {
            lc = lc.saturating_add(1);
            sb = sb.saturating_add(fold_len(pslot, pos + 1, run_end, inc_size));
        }
        // Add initial all-folded child run if this heading has children.
        let child_slot = hi + 1;
        if !children[child_slot].is_empty() {
            lc = lc.saturating_add(1);
            sb = sb.saturating_add(fold_len(
                child_slot,
                0,
                children[child_slot].len(),
                inc_size,
            ));
        }
        (lc, sb)
    };

    let mut deferred_parents: Vec<usize> = vec![0];

    loop {
        if let Some(item) = heap.pop() {
            if selected[item.h_idx] {
                continue;
            }
            let (mut cand_lc, mut cand_sb) = delta_for_insert(
                item.parent_slot,
                item.pos_in_parent,
                item.h_idx,
                line_count,
                sum_line_bytes,
                &selected_children[item.parent_slot],
                include_fold_size,
            );
            let mut cand_bytes = total_rendered_bytes(fm_len, cand_lc, cand_sb);
            let mut accepted = cand_bytes <= budget;

            // If nothing fits yet and dropping fold sizes lets this first heading fit, retry.
            if !accepted && selected_count == 0 && include_fold_size {
                let base_lc = usize::from(root_count > 0);
                let base_sb = if root_count > 0 {
                    fold_len(0, 0, root_count, false)
                } else {
                    0
                };
                let (lc2, sb2) = delta_for_insert(
                    item.parent_slot,
                    item.pos_in_parent,
                    item.h_idx,
                    base_lc,
                    base_sb,
                    &selected_children[item.parent_slot],
                    false,
                );
                let b2 = total_rendered_bytes(fm_len, lc2, sb2);
                if b2 <= budget {
                    include_fold_size = false;
                    cand_lc = lc2;
                    cand_sb = sb2;
                    cand_bytes = b2;
                    accepted = true;
                }
            }

            if accepted {
                selected[item.h_idx] = true;
                selected_children[item.parent_slot].insert(item.pos_in_parent);
                line_count = cand_lc;
                sum_line_bytes = cand_sb;
                cur_bytes = cand_bytes;
                selected_count += 1;

                let child_slot = item.h_idx + 1;
                if !children[child_slot].is_empty() {
                    push_parent_children(
                        child_slot,
                        &children,
                        &meta,
                        &selected_children,
                        &mut deferred_children,
                        &mut heap,
                    );
                    if !deferred_children[child_slot].is_empty() {
                        deferred_parents.push(child_slot);
                    }
                }
                // Replenish one deferred sibling from the same wide parent while it still fits.
                if !parent_failed[item.parent_slot]
                    && let Some(next_pos) = deferred_children[item.parent_slot].pop()
                {
                    let next_hi = children[item.parent_slot][next_pos];
                    let cost = marginal_cost_est(
                        next_hi,
                        index,
                        next_pos,
                        children[item.parent_slot].len(),
                        &selected_children[item.parent_slot],
                    );
                    heap.push(HeapItem {
                        score: meta[next_hi].utility / cost,
                        h_idx: next_hi,
                        parent_slot: item.parent_slot,
                        pos_in_parent: next_pos,
                    });
                }
            } else {
                parent_failed[item.parent_slot] = true;
            }
        } else {
            // Replenish from parents that have not yet hit a reject while budget still has slack,
            // pruning exhausted or failed entries.
            let mut pushed_any = false;
            if cur_bytes.saturating_add(16) < budget {
                deferred_parents.retain(|&pslot| {
                    if parent_failed[pslot] {
                        return false;
                    }
                    if let Some(next_pos) = deferred_children[pslot].pop() {
                        let next_hi = children[pslot][next_pos];
                        let cost = marginal_cost_est(
                            next_hi,
                            index,
                            next_pos,
                            children[pslot].len(),
                            &selected_children[pslot],
                        );
                        heap.push(HeapItem {
                            score: meta[next_hi].utility / cost,
                            h_idx: next_hi,
                            parent_slot: pslot,
                            pos_in_parent: next_pos,
                        });
                        pushed_any = true;
                        !deferred_children[pslot].is_empty()
                    } else {
                        false
                    }
                });
            }
            if !pushed_any {
                break;
            }
        }
    }

    // Stage 4: Slack-budget micro-annotation upgrade Tiers 1 -> 2 -> 3 in descending utility order.
    if cur_bytes > budget && active_fm.is_some() {
        active_fm = None;
        cur_bytes = total_rendered_bytes(0, line_count, sum_line_bytes);
    }

    let mut sel_order: Vec<usize> = (0..total_headings).filter(|&i| selected[i]).collect();
    sel_order.sort_by(|&a, &b| {
        meta[b]
            .utility
            .total_cmp(&meta[a].utility)
            .then_with(|| a.cmp(&b))
    });

    if cur_bytes <= budget {
        let mut slack = budget - cur_bytes;
        for target_tier in [1u8, 2, 3] {
            for &hi in &sel_order {
                if tiers[hi] + 1 != target_tier {
                    continue;
                }
                let mut lw = LenWriter(0);
                write_tier_suffix(&mut lw, &meta[hi], target_tier, token_mode);
                let delta = lw.0;
                if delta == 0 {
                    continue;
                }
                if delta <= slack {
                    tiers[hi] = target_tier;
                    slack -= delta;
                }
            }
        }
    }

    let render_exact = |fm: Option<&str>, inc_size: bool| -> (Vec<MarkdownOutlineLine>, usize) {
        let mut lines = Vec::new();
        let mut used = fm.map_or(0, str::len);
        emit_children(
            0,
            index,
            &meta,
            &children,
            &prefix_bytes,
            &selected,
            &tiers,
            token_mode,
            inc_size,
            &mut lines,
        );
        for line in &lines {
            if used > 0 {
                used = used.saturating_add(1);
            }
            used = used.saturating_add(line.text.len());
        }
        (lines, used)
    };

    // Single final materialization pass after Stage 3/4.
    let (mut final_lines, mut final_used) = render_exact(active_fm.as_deref(), include_fold_size);

    // Final exact UTF-8 byte safety check (handles tiny budgets like 16..64 bytes cleanly).
    if final_used > budget {
        if include_fold_size {
            let (l2, u2) = render_exact(active_fm.as_deref(), false);
            final_lines = l2;
            final_used = u2;
        }
        if final_used > budget && active_fm.is_some() {
            let (l2, u2) = render_exact(None, false);
            final_lines = l2;
            final_used = u2;
            active_fm = None;
        }
        if final_used > budget {
            let summary = if let Some(first) = final_lines.first() {
                truncate_to_utf8_budget(&first.text, budget)
            } else {
                String::new()
            };
            final_used = summary.len();
            final_lines.truncate(usize::from(!summary.is_empty()));
            if let Some(first) = final_lines.first_mut() {
                first.text = summary;
            }
        }
    }

    let shown_headings = selected_count;
    let folded_headings = total_headings.saturating_sub(shown_headings);
    let truncated = folded_headings > 0;

    let entries: Vec<OutlineEntry> = final_lines
        .iter()
        .map(|l| OutlineEntry {
            path: if l.is_fold {
                format!("fold:L{}-L{}", l.line_start, l.line_end)
            } else {
                format!("L{}-L{}", l.line_start, l.line_end)
            },
            depth: usize::from(l.level.saturating_sub(1)),
            value_type: String::from(if l.is_fold { "fold" } else { "section" }),
            count: Some(l.count as u64),
            preview: Some(l.title.clone()),
            samples: Vec::new(),
            omitted_children: if l.is_fold { l.count as u64 } else { 0 },
        })
        .collect();

    OutlineReport {
        format: String::from("markdown"),
        kind: OutlineKind::Tree,
        byte_len: Some(bytes.len() as u64),
        record_count: Some(total_headings as u64),
        record_count_partial: false,
        sampled_rows: None,
        root_type: Some(String::from("markdown")),
        column_count: None,
        entries,
        columns: Vec::new(),
        omitted: folded_headings as u64,
        truncated,
        md_outline: Some(MarkdownOutline {
            frontmatter_digest: active_fm,
            lines: final_lines,
            budget_bytes: budget,
            used_bytes: final_used,
            total_headings,
            shown_headings,
            folded_headings,
        }),
    }
}

pub(super) fn render_markdown_text(md: &MarkdownOutline, budget: usize) -> (String, bool) {
    let mut out = String::with_capacity(md.used_bytes.min(budget));
    let mut extra_truncated = false;
    if let Some(ref fm) = md.frontmatter_digest {
        if fm.len() <= budget {
            out.push_str(fm);
        } else {
            out.push_str(&truncate_to_utf8_budget(fm, budget));
            return (out, true);
        }
    }
    for line in &md.lines {
        if !out.is_empty() {
            if out.len().saturating_add(1).saturating_add(line.text.len()) > budget {
                extra_truncated = true;
                break;
            }
            out.push('\n');
        } else if line.text.len() > budget {
            out.push_str(&truncate_to_utf8_budget(&line.text, budget));
            extra_truncated = true;
            break;
        }
        out.push_str(&line.text);
    }
    if out.len() > budget {
        out = truncate_to_utf8_budget(&out, budget);
        extra_truncated = true;
    }
    (out, md.folded_headings > 0 || extra_truncated)
}

pub(super) fn render_markdown_json(md: &MarkdownOutline, budget: usize) -> (String, bool) {
    let truncated = md.folded_headings > 0;
    if budget == 0 {
        return (String::new(), true);
    }
    if budget == 1 {
        return (String::from(" "), true);
    }
    let build = |keep: usize| -> String {
        let mut out = String::new();
        out.push_str("{\"view\":\"outline\",\"format\":\"markdown\"");
        let _ = write!(
            out,
            ",\"budget_bytes\":{},\"used_bytes\":{},\"total_headings\":{},\"shown_headings\":{},\"folded_headings\":{},\"truncated\":{}",
            md.budget_bytes,
            md.used_bytes,
            md.total_headings,
            md.shown_headings,
            md.folded_headings,
            truncated || keep < md.lines.len()
        );
        if let Some(ref fm) = md.frontmatter_digest {
            out.push_str(",\"frontmatter\":");
            push_json_str(&mut out, fm);
        }
        out.push_str(",\"entries\":[");
        for (i, l) in md.lines.iter().take(keep).enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(if l.is_fold {
                "{\"kind\":\"fold\""
            } else {
                "{\"kind\":\"section\""
            });
            let _ = write!(out, ",\"level\":{},\"title\":", l.level);
            push_json_str(&mut out, &l.title);
            let _ = write!(
                out,
                ",\"line_start\":{},\"line_end\":{},\"bytes\":{},\"count\":{},\"tier\":{}}}",
                l.line_start, l.line_end, l.byte_len, l.count, l.tier
            );
        }
        out.push_str("]}");
        out
    };
    let full = build(md.lines.len());
    if full.len() <= budget {
        return (full, truncated);
    }
    if !md.lines.is_empty() {
        let mut lo = 0usize;
        let mut hi = md.lines.len().saturating_sub(1);
        let mut best = None;
        while lo <= hi {
            let mid = lo + (hi - lo) / 2;
            let cand = build(mid);
            if cand.len() <= budget {
                best = Some(cand);
                lo = mid + 1;
            } else if mid == 0 {
                break;
            } else {
                hi = mid - 1;
            }
        }
        if let Some(s) = best {
            return (s, true);
        }
    }
    let tiny = format!(
        "{{\"view\":\"outline\",\"format\":\"markdown\",\"budget_bytes\":{},\"used_bytes\":{},\"truncated\":true}}",
        md.budget_bytes, md.used_bytes
    );
    if tiny.len() <= budget {
        return (tiny, true);
    }
    (String::from("{}"), true)
}

#[allow(clippy::too_many_arguments)]
fn emit_children(
    pslot: usize,
    index: &MarkdownIndex,
    meta: &[HeadingMeta],
    children: &[Vec<usize>],
    prefix_bytes: &[Vec<u64>],
    selected: &[bool],
    tiers: &[u8],
    token_mode: bool,
    include_fold_size: bool,
    out: &mut Vec<MarkdownOutlineLine>,
) {
    let kids = &children[pslot];
    let mut i = 0usize;
    while i < kids.len() {
        let hi = kids[i];
        if selected[hi] {
            let h = &index.headings[hi];
            let m = &meta[hi];
            let mut text = String::new();
            write_heading_line(&mut text, index, meta, hi, tiers[hi], token_mode);
            out.push(MarkdownOutlineLine {
                is_fold: false,
                level: h.level,
                title: h.title.clone(),
                line_start: m.line_start,
                line_end: m.line_end,
                byte_len: m.subtree_bytes,
                count: 1,
                tier: tiers[hi],
                text,
            });
            emit_children(
                hi + 1,
                index,
                meta,
                children,
                prefix_bytes,
                selected,
                tiers,
                token_mode,
                include_fold_size,
                out,
            );
            i += 1;
        } else {
            let start = i;
            while i < kids.len() && !selected[kids[i]] {
                i += 1;
            }
            let count = i - start;
            let first_hi = kids[start];
            let last_hi = kids[i - 1];
            let level = index.headings[first_hi].level;
            let l_start = meta[first_hi].line_start;
            let l_end = meta[last_hi].line_end;
            let total_bytes = prefix_bytes[pslot][i].saturating_sub(prefix_bytes[pslot][start]);
            let first_lbl = short_fold_label(&index.headings[first_hi].title);
            let range_lbl = if count == 1 {
                String::from(first_lbl)
            } else {
                format!(
                    "{first_lbl}..{}",
                    short_fold_label(&index.headings[last_hi].title)
                )
            };
            let mut text = String::new();
            write_fold_text(
                &mut text,
                kids,
                start,
                i,
                total_bytes,
                index,
                meta,
                token_mode,
                include_fold_size,
            );
            out.push(MarkdownOutlineLine {
                is_fold: true,
                level,
                title: range_lbl,
                line_start: l_start,
                line_end: l_end,
                byte_len: total_bytes,
                count,
                tier: 0,
                text,
            });
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn write_fold_text<W: fmt::Write>(
    w: &mut W,
    kids: &[usize],
    start: usize,
    end: usize,
    total_bytes: u64,
    index: &MarkdownIndex,
    meta: &[HeadingMeta],
    token_mode: bool,
    include_fold_size: bool,
) {
    let count = end - start;
    let first_hi = kids[start];
    let last_hi = kids[end - 1];
    let level = index.headings[first_hi].level;
    let l_start = meta[first_hi].line_start;
    let l_end = meta[last_hi].line_end;
    let first_lbl = short_fold_label(&index.headings[first_hi].title);
    if count == 1 {
        let _ = write!(w, "⋯ +1 H{level} [");
        write_single_line(w, first_lbl);
        let _ = write!(w, "] [L{l_start}-L{l_end}]");
    } else {
        let last_lbl = short_fold_label(&index.headings[last_hi].title);
        let _ = write!(w, "⋯ +{count} H{level} [");
        write_single_line(w, first_lbl);
        let _ = w.write_str("..");
        write_single_line(w, last_lbl);
        let _ = write!(w, "] [L{l_start}-L{l_end}]");
    }
    if include_fold_size {
        let _ = w.write_str(" (");
        write_size(w, total_bytes, token_mode);
        let _ = w.write_char(')');
    }
}

fn write_tier_suffix<W: fmt::Write>(w: &mut W, m: &HeadingMeta, tier: u8, token_mode: bool) {
    match tier {
        1 => {
            let _ = w.write_str(" (");
            write_size(w, m.subtree_bytes, token_mode);
            let _ = w.write_char(')');
        }
        2 => {
            let mut wrote_any = false;
            let mut sep = |dst: &mut W| {
                if wrote_any {
                    let _ = dst.write_str(" · ");
                } else {
                    let _ = dst.write_char(' ');
                }
                wrote_any = true;
            };
            if m.code_count > 0 {
                sep(w);
                if m.code_langs.is_empty() {
                    let _ = write!(w, "code:{}", m.code_count);
                } else {
                    let _ = write!(w, "code:{}(", m.code_count);
                    for (i, lang) in m.code_langs.iter().enumerate() {
                        if i > 0 {
                            let _ = w.write_char(',');
                        }
                        let _ = w.write_str(lang);
                    }
                    let _ = w.write_char(')');
                }
            }
            if m.table_count > 0 {
                sep(w);
                if let Some((cols, rows)) = m.table_shape {
                    let _ = write!(w, "tbl:{}({cols}x{rows})", m.table_count);
                } else {
                    let _ = write!(w, "tbl:{}", m.table_count);
                }
            }
            if m.task_total > 0 {
                sep(w);
                let _ = write!(w, "tasks:{}/{}", m.task_done, m.task_total);
            }
        }
        3 if !m.table_cols.is_empty() => {
            let _ = w.write_str(" cols:[");
            for (i, col) in m.table_cols.iter().enumerate() {
                if i > 0 {
                    let _ = w.write_char(',');
                }
                let _ = w.write_str(col);
            }
            let _ = w.write_char(']');
        }
        _ => {}
    }
}

fn write_heading_line<W: fmt::Write>(
    w: &mut W,
    index: &MarkdownIndex,
    meta: &[HeadingMeta],
    hi: usize,
    tier: u8,
    token_mode: bool,
) {
    let h = &index.headings[hi];
    let m = &meta[hi];
    let hashes = &"######"[..usize::from(h.level.clamp(1, 6))];
    let _ = write!(w, "{hashes} ");
    write_single_line(w, &h.title);
    let _ = write!(w, " [L{}-L{}]", m.line_start, m.line_end);
    for t in 1..=tier {
        write_tier_suffix(w, m, t, token_mode);
    }
}

fn marginal_cost_est(
    hi: usize,
    index: &MarkdownIndex,
    pos: usize,
    sib_count: usize,
    sel_sibs: &BTreeSet<usize>,
) -> f64 {
    let h = &index.headings[hi];
    let line_est = usize::from(h.level) + 1 + h.title.len() + 10;
    let fold_delta: isize = if sib_count <= 1 {
        0
    } else {
        let left_sel = pos > 0 && sel_sibs.contains(&(pos - 1));
        let right_sel = pos + 1 < sib_count && sel_sibs.contains(&(pos + 1));
        match (left_sel, right_sel) {
            (true, true) => -(FOLD_EST_BYTES as isize),
            (false, false) => {
                if pos > 0 && pos + 1 < sib_count {
                    FOLD_EST_BYTES as isize
                } else {
                    0
                }
            }
            (true, false) | (false, true) => 0,
        }
    };
    (line_est as isize + fold_delta).max(8) as f64
}

fn compute_utility(level: u8, m: &HeadingMeta, sib_pos: usize, sib_count: usize) -> f64 {
    let rank_w = match level {
        1 => 3.0,
        2 => 2.2,
        3 => 1.6,
        4 => 1.3,
        5 => 1.1,
        _ => 1.0,
    };
    let size_score = if m.subtree_bytes == 0 {
        0.5
    } else {
        1.0 + (64 - m.subtree_bytes.leading_zeros()) as f64 * 0.45
    };
    let struct_bonus = (m.code_count as f64) * 1.4
        + (m.table_count as f64) * 2.4
        + (m.task_total as f64) * 0.6
        + (m.link_count as f64).min(12.0) * 0.12;
    let pos_bonus = if sib_count > WIDE_SIBLING_THRESHOLD {
        if sib_pos < 2 {
            1.2
        } else if sib_pos + 1 == sib_count {
            0.5
        } else {
            0.0
        }
    } else {
        0.0
    };
    rank_w * size_score + struct_bonus + pos_bonus
}

#[inline]
fn short_fold_label(title: &str) -> &str {
    let t = title.trim();
    let mut end = t.len().min(18);
    while end > 0 && !t.is_char_boundary(end) {
        end -= 1;
    }
    let slice = &t[..end];
    if let Some(sp) = slice.find(' ')
        && sp >= 3
    {
        &slice[..sp]
    } else {
        slice
    }
}

#[inline]
fn div_round_tenths(val: u64, unit: u64) -> (u64, u64) {
    let whole = val / unit;
    let rem = val % unit;
    let tenths = (u128::from(rem) * 10 + u128::from(unit) / 2) / u128::from(unit);
    let carry = (tenths / 10) as u64;
    (whole.saturating_add(carry), (tenths % 10) as u64)
}

fn write_size<W: fmt::Write>(w: &mut W, bytes: u64, token_mode: bool) {
    if token_mode {
        let toks = bytes.div_ceil(BYTES_PER_TOKEN as u64);
        if toks >= 1000 {
            let (whole, frac) = div_round_tenths(toks, 1000);
            let _ = write!(w, "~{whole}.{frac}Kt");
        } else {
            let _ = write!(w, "~{toks}t");
        }
    } else if bytes >= 1024 * 1024 {
        let (whole, frac) = div_round_tenths(bytes, 1024 * 1024);
        let _ = write!(w, "{whole}.{frac}MB");
    } else if bytes >= 1024 {
        let (whole, frac) = div_round_tenths(bytes, 1024);
        let _ = write!(w, "{whole}.{frac}KB");
    } else {
        let _ = write!(w, "{bytes}B");
    }
}

fn build_frontmatter_digest(bytes: &[u8], index: &MarkdownIndex, cap: usize) -> Option<String> {
    let fm = index.frontmatter.as_ref()?;
    let start = usize::try_from(fm.body_start).ok()?;
    let end = usize::try_from(fm.body_end).ok()?;
    let raw = core::str::from_utf8(bytes.get(start..end)?).ok()?;
    let entries = parse_frontmatter(raw, Some(fm.lang));
    if entries.is_empty() {
        return None;
    }

    let mut out = String::from("fm: {");
    let mut added = 0usize;
    for entry in entries {
        let prev_len = out.len();
        if added > 0 {
            out.push_str(", ");
        }
        write_single_line(&mut out, &entry.key);
        out.push(':');
        write_fm_value_summary(&mut out, &entry.value);
        if out.len().saturating_add(1) > cap {
            out.truncate(prev_len);
            break;
        }
        added += 1;
    }
    if added == 0 {
        return None;
    }
    out.push('}');
    Some(out)
}

fn write_single_line<W: fmt::Write>(w: &mut W, s: &str) {
    let bytes = s.as_bytes();
    if !bytes.iter().any(|&b| b == b'\r' || b == b'\n') {
        let _ = w.write_str(s);
        return;
    }
    let mut last = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\r' || bytes[i] == b'\n' {
            if i > last {
                let _ = w.write_str(&s[last..i]);
            }
            let _ = w.write_char(' ');
            if bytes[i] == b'\r' && bytes.get(i + 1) == Some(&b'\n') {
                i += 1;
            }
            last = i + 1;
        }
        i += 1;
    }
    if last < s.len() {
        let _ = w.write_str(&s[last..]);
    }
}

fn write_fm_value_summary<W: fmt::Write>(w: &mut W, val: &FmValue) {
    match val {
        FmValue::List(items) => {
            let _ = write!(w, "list[{}]", items.len());
        }
        FmValue::Map(n) => {
            let _ = write!(w, "map[{n}]");
        }
        FmValue::Scalar { text, raw_quoted } => {
            if !raw_quoted
                && (text.parse::<f64>().is_ok_and(f64::is_finite)
                    || matches!(text.as_str(), "true" | "false" | "null"))
            {
                let _ = w.write_str(text);
            } else {
                let _ = w.write_char('"');
                let mut end = text.len().min(20);
                while end > 0 && !text.is_char_boundary(end) {
                    end -= 1;
                }
                write_single_line(w, &text[..end]);
                if end < text.len() {
                    let _ = w.write_str("..");
                }
                let _ = w.write_char('"');
            }
        }
    }
}
