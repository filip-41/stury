//! Pass-2 zero-AST CommonMark 0.31.2 + GFM inline engine using a reusable L1-resident
//! 16-byte [`Mark`] vector, bit-packed split stacks, 14-bucket `openers_bottom`, SIMD trigger
//! masking (`kern::markdown::scan_ascii_class_64`), and strict O(N) anti-DoS watermarks
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::boxed::Box;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;
use core::mem::size_of;

use crate::kern::markdown as kern_md;

use super::block::{MAX_REF_LABEL_SCALARS, find_subseq_bytes, slug_base};
use super::inline::{
    BacktickLastPos, FootnoteDefSet, RefLinkMap, decode_md_char_ref, normalize_ref_label,
    unescape_inline_cow,
};

// ---------------------------------------------------------------------------
// 16-byte Mark & bit-packed split tag stack
// ---------------------------------------------------------------------------

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum MarkKind {
    Escape = 0,
    DecodedEntity = 1,
    CodeSpan = 2,
    RawHtml = 3,
    Comment = 4,
    Autolink = 5,
    GfmAutolink = 6,
    LinkOpen = 7,
    LinkClose = 8,
    ImageOpen = 9,
    FootnoteRef = 10,
    Delim = 11,
    HardBreak = 12,
    NulChar = 13,
}

const MF_CAN_OPEN: u8 = 1 << 0;
const MF_CAN_CLOSE: u8 = 1 << 1;
const MF_DELIM_MASK: u8 = 0b11 << 2; // 0 = '*', 1 = '_', 2 = '~'
const MF_DELIM_STAR: u8 = 0 << 2;
const MF_DELIM_UNDER: u8 = 1 << 2;
const MF_DELIM_TILDE: u8 = 2 << 2;
const MF_SPACE_TRIMMED: u8 = 1 << 4;
/// On `MarkKind::Delim` (`_`), indicates a live opening `_` existed in scope when this closer
/// was pushed, preventing GFM email lookbehind from absorbing emphasis closers (`_a_@example.com`).
const MF_DELIM_PAIRED_CAND: u8 = 1 << 4;
const MF_SOFT_STRIP: u8 = 1 << 5;
const MF_TAG_OVERFLOW: u8 = 1 << 6;
const MF_ACTIVE: u8 = 1 << 7;

/// Bit-packed open/close split tags stored directly on [`Mark`] (up to 4 open + 4 close splits
/// without allocating; overflows to `InlineScratch::tag_overflow` beyond 4).
///
/// Layout of `tag_pack: u16`:
/// - bits `0..3`: `open_count` (0..=4)
/// - bits `3..6`: `close_count` (0..=4)
/// - bits `6..10`: `open_bits` (1 = Strong, 0 = Em/Del)
/// - bits `10..14`: `close_bits` (1 = Strong, 0 = Em/Del)
#[inline(always)]
fn tag_pack_open_count(tp: u16) -> usize {
    (tp & 0x7) as usize
}

#[inline(always)]
fn tag_pack_close_count(tp: u16) -> usize {
    ((tp >> 3) & 0x7) as usize
}

#[inline(always)]
fn tag_pack_push_open(tp: &mut u16, strong: bool) -> bool {
    let n = tag_pack_open_count(*tp);
    if n >= 4 {
        return false;
    }
    if strong {
        *tp |= 1u16 << (6 + n);
    }
    *tp = (*tp & !0x7) | ((n as u16) + 1);
    true
}

#[inline(always)]
fn tag_pack_push_close(tp: &mut u16, strong: bool) -> bool {
    let n = tag_pack_close_count(*tp);
    if n >= 4 {
        return false;
    }
    if strong {
        *tp |= 1u16 << (10 + n);
    }
    *tp = (*tp & !(0x7 << 3)) | (((n as u16) + 1) << 3);
    true
}

#[inline(always)]
fn tag_pack_open_is_strong(tp: u16, idx: usize) -> bool {
    ((tp >> (6 + idx)) & 1) != 0
}

#[inline(always)]
fn tag_pack_close_is_strong(tp: u16, idx: usize) -> bool {
    ((tp >> (10 + idx)) & 1) != 0
}

/// Pass-2 L1-resident inline mark record (exactly 16 bytes; 4 marks per 64-byte cache line).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
struct Mark {
    kind: MarkKind,
    flags: u8,
    tag_pack: u16,
    start: u32,
    end: u32,
    /// Kind-specific payload:
    /// - `Delim`: `(rem_len << 8) | orig_mod3` (overflow tags stored in `OverflowTags` keyed by mark index when `MF_TAG_OVERFLOW` is set)
    /// - `LinkOpen` / `ImageOpen`: index into `InlineScratch::links` (or `u32::MAX` while unresolved)
    /// - `DecodedEntity`: index into `InlineScratch::entity_spans`
    /// - `Autolink` / `GfmAutolink`: index into `InlineScratch::links`
    /// - `CodeSpan`: opening backtick run length
    /// - `Escape` / `HardBreak` / `LinkClose` / `FootnoteRef` / `RawHtml` / `Comment` / `NulChar`: unused (`0`)
    aux: u32,
}

const _: () = assert!(size_of::<Mark>() == 16);

#[derive(Clone, Copy, Debug)]
struct BracketEntry {
    mark_idx: u32,
    is_image: bool,
    active: bool,
    saved_under_open: u32,
}

#[derive(Clone, Debug)]
struct LinkPayload {
    href: Cow<'static, str>,
    /// Source slice range `(start, end)` when `href` is zero-copy borrowed from `input`.
    href_src: Option<(u32, u32)>,
    title: Option<String>,
    title_src: Option<(u32, u32)>,
    close_mark_idx: u32,
    /// For `Autolink` / `GfmAutolink`: `0` = none, `1` = `"http://"`, `2` = `"mailto:"`.
    scheme_prefix: u8,
}

const DELIM_NONE: u32 = u32::MAX;

#[derive(Clone, Copy)]
struct DelimNode {
    mark_idx: u32,
    prev: u32,
    next: u32,
}

/// 6 × `u32` failure watermarks preventing quadratic `<` scans (GHSL-2022-088 / GHSL-2022-120).
/// Each field holds the earliest byte offset at or after which no matching closing delimiter
/// exists (`u32::MAX` while unknown).
#[derive(Clone, Copy)]
struct HtmlScanGuard {
    no_comment_after: u32,
    no_pi_after: u32,
    no_cdata_after: u32,
    no_decl_after: u32,
    no_dquote_after: u32,
    no_squote_after: u32,
}

impl HtmlScanGuard {
    #[inline]
    const fn new() -> Self {
        Self {
            no_comment_after: u32::MAX,
            no_pi_after: u32::MAX,
            no_cdata_after: u32::MAX,
            no_decl_after: u32::MAX,
            no_dquote_after: u32::MAX,
            no_squote_after: u32::MAX,
        }
    }
}

impl Default for HtmlScanGuard {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

/// Zero-allocation-when-unused overflow storage for marks splitting > 4 times (eliminates md4c
/// Issue #36) with O(log K) lookup preventing O(N^2) DoS on long delimiter runs.
#[derive(Default)]
struct OverflowTags {
    entries: BTreeMap<u32, (Vec<bool>, Vec<bool>)>,
}

impl OverflowTags {
    fn clear(&mut self) {
        self.entries.clear();
    }

    fn push_open(&mut self, mark_idx: u32, strong: bool) {
        self.entries
            .entry(mark_idx)
            .or_insert_with(|| (Vec::new(), Vec::new()))
            .0
            .push(strong);
    }

    fn push_close(&mut self, mark_idx: u32, strong: bool) {
        self.entries
            .entry(mark_idx)
            .or_insert_with(|| (Vec::new(), Vec::new()))
            .1
            .push(strong);
    }

    fn get(&self, mark_idx: u32) -> Option<(&[bool], &[bool])> {
        self.entries
            .get(&mark_idx)
            .map(|(o, c)| (o.as_slice(), c.as_slice()))
    }
}

/// Monomorphized event sink fed by Pass 2 [`InlineScratch::parse_and_emit`].
pub(super) trait InlineEmitSink<'a> {
    fn on_text(&mut self, s: &'a str);
    fn on_text_bytes(&mut self, b: &[u8]);
    fn on_raw_html(&mut self, s: &'a str);
    fn on_comment(&mut self, body: &'a str);
    fn on_hard_break(&mut self);
    fn on_code_span(&mut self, raw: &'a str, space_trimmed: bool);
    fn on_open_em(&mut self, underscore: bool);
    fn on_close_em(&mut self);
    fn on_open_strong(&mut self, underscore: bool);
    fn on_close_strong(&mut self);
    fn on_open_del(&mut self, double: bool);
    fn on_close_del(&mut self);
    fn on_open_link(&mut self, href: &str, title: Option<&str>, is_autolink: bool);
    fn on_close_link(&mut self);
    fn on_image(&mut self, src: &str, alt: &str, title: Option<&str>);
    fn on_footnote_ref(&mut self, label: &'a str, slug: &str);
    /// Optional hook notified with the starting byte offset in `input` immediately before
    /// `on_open_link` or `on_image` (zero-cost no-op default for sinks that ignore byte offsets).
    #[inline(always)]
    fn on_link_offset(&mut self, _byte_off: usize) {}
}

// ---------------------------------------------------------------------------
// 256-byte ASCII flanking LUT (CommonMark 0.31.2: P ∪ S counted as punctuation)
// ---------------------------------------------------------------------------

const ASCII_WS: u8 = 1;
const ASCII_PUNCT: u8 = 2;

const ASCII_FLANK_LUT: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut i = 0usize;
    while i < 128 {
        let b = i as u8;
        if b == b' ' || b == b'\t' || b == b'\n' || b == b'\r' || b == 0x0B || b == 0x0C {
            t[i] = ASCII_WS;
        } else if (b >= 0x21 && b <= 0x2F)
            || (b >= 0x3A && b <= 0x40)
            || (b >= 0x5B && b <= 0x60)
            || (b >= 0x7B && b <= 0x7E)
        {
            t[i] = ASCII_PUNCT;
        }
        i += 1;
    }
    t
};

#[inline(always)]
fn flank_before(input: &str, pos: usize) -> (bool, bool) {
    if pos == 0 {
        return (true, false);
    }
    let b = input.as_bytes()[pos - 1];
    if b < 0x80 {
        let c = ASCII_FLANK_LUT[b as usize];
        return ((c & ASCII_WS) != 0, (c & ASCII_PUNCT) != 0);
    }
    match input[..pos].chars().next_back() {
        None => (true, false),
        Some(ch) => (ch.is_whitespace(), is_unicode_punct_or_symbol(ch)),
    }
}

#[inline(always)]
fn flank_after(input: &str, pos: usize) -> (bool, bool) {
    let bytes = input.as_bytes();
    if pos >= bytes.len() {
        return (true, false);
    }
    let b = bytes[pos];
    if b < 0x80 {
        let c = ASCII_FLANK_LUT[b as usize];
        return ((c & ASCII_WS) != 0, (c & ASCII_PUNCT) != 0);
    }
    match input[pos..].chars().next() {
        None => (true, false),
        Some(ch) => (ch.is_whitespace(), is_unicode_punct_or_symbol(ch)),
    }
}

/// CommonMark 0.31.2 punctuation + symbol classification (accepts Unicode `S` symbols such as
/// `¥`, `£`, `€`, math, and emoji!).
#[inline]
fn is_unicode_punct_or_symbol(ch: char) -> bool {
    if ch.is_ascii() {
        (ASCII_FLANK_LUT[ch as usize] & ASCII_PUNCT) != 0
    } else {
        !ch.is_alphanumeric() && !ch.is_whitespace()
    }
}

#[inline(always)]
fn compute_flanking(input: &str, start: usize, end: usize, ch: u8) -> (bool, bool) {
    let (ws_b, p_b) = flank_before(input, start);
    let (ws_a, p_a) = flank_after(input, end);
    let left_flanking = !ws_a && (!p_a || ws_b || p_b);
    let right_flanking = !ws_b && (!p_b || ws_a || p_a);
    match ch {
        b'*' | b'~' => (left_flanking, right_flanking),
        b'_' => (
            left_flanking && (!right_flanking || p_b),
            right_flanking && (!left_flanking || p_a),
        ),
        _ => (false, false),
    }
}

// ---------------------------------------------------------------------------
// Reusable L1-resident InlineScratch
// ---------------------------------------------------------------------------

/// Reusable per-parser inline resolution scratch buffer (`Vec<Mark>`, 16 B/mark).
pub(super) struct InlineScratch {
    marks: Vec<Mark>,
    brackets: Vec<BracketEntry>,
    links: Vec<LinkPayload>,
    overflow: OverflowTags,
    decode_buf: Vec<u8>,
    entity_spans: Vec<(u32, u32)>,
    openers_bottom: [u32; 14],
    delim_nodes: Vec<DelimNode>,
    /// Lazily populated last-occurrence backtick index built on the first failed backtick lookup
    /// in a paragraph so subsequent unmatched runs fail in O(1).
    bt_last: Option<Box<BacktickLastPos>>,
    bt_last_ready: bool,
    html_guard: HtmlScanGuard,
    www_fail_until: u32,
    email_left_bound: u32,
    no_rparen_after: u32,
    under_open_balance: u32,
    ref_expand_budget: usize,
    ref_expand_used: usize,
    ref_expand_exceeded: bool,
    tmp_str: String,
    text_coalesce: String,
    alt_buf: String,
    has_coalesce_mark: bool,
}

impl InlineScratch {
    /// Allocates a small L1-resident reusable scratch buffer (~2 KB baseline).
    pub(super) fn new() -> Self {
        Self {
            marks: Vec::with_capacity(64),
            brackets: Vec::with_capacity(16),
            links: Vec::with_capacity(16),
            overflow: OverflowTags::default(),
            decode_buf: Vec::with_capacity(64),
            entity_spans: Vec::with_capacity(16),
            openers_bottom: [0; 14],
            delim_nodes: Vec::with_capacity(16),
            bt_last: None,
            bt_last_ready: false,
            html_guard: HtmlScanGuard::new(),
            www_fail_until: 0,
            email_left_bound: 0,
            no_rparen_after: u32::MAX,
            under_open_balance: 0,
            ref_expand_budget: usize::MAX,
            ref_expand_used: 0,
            ref_expand_exceeded: false,
            tmp_str: String::new(),
            text_coalesce: String::new(),
            alt_buf: String::new(),
            has_coalesce_mark: false,
        }
    }

    /// Sets the cumulative expanded reference-link byte budget across the document.
    #[inline]
    pub(super) fn set_ref_expand_budget(&mut self, budget: usize) {
        self.ref_expand_budget = budget;
        self.ref_expand_used = 0;
        self.ref_expand_exceeded = false;
    }

    /// Cumulative expanded reference-link bytes consumed since [`Self::set_ref_expand_budget`].
    #[cfg(feature = "__columnar")]
    #[inline]
    pub(super) fn ref_expand_used(&self) -> usize {
        self.ref_expand_used
    }

    /// Whether a reference-link expansion exceeded [`Self::set_ref_expand_budget`].
    #[inline]
    pub(super) fn ref_expand_exceeded(&self) -> bool {
        self.ref_expand_exceeded
    }

    #[inline]
    fn reset(&mut self) {
        self.marks.clear();
        self.brackets.clear();
        self.links.clear();
        if !self.overflow.entries.is_empty() {
            self.overflow.clear();
        }
        if !self.decode_buf.is_empty() {
            self.decode_buf.clear();
        }
        if !self.entity_spans.is_empty() {
            self.entity_spans.clear();
        }
        self.openers_bottom = [0; 14];
        self.bt_last_ready = false;
        self.html_guard = HtmlScanGuard::new();
        self.www_fail_until = 0;
        self.email_left_bound = 0;
        self.no_rparen_after = u32::MAX;
        self.under_open_balance = 0;
        if !self.text_coalesce.is_empty() {
            self.text_coalesce.clear();
        }
        if !self.alt_buf.is_empty() {
            self.alt_buf.clear();
        }
        self.has_coalesce_mark = false;
    }

    /// Parses `input` and emits resolved inline events directly into `sink` with zero
    /// intermediate AST allocations.
    pub(super) fn parse_and_emit<'a, E: InlineEmitSink<'a>>(
        &mut self,
        input: &'a str,
        refs: Option<&RefLinkMap>,
        footnotes: Option<&FootnoteDefSet>,
        sink: &mut E,
    ) {
        if input.is_empty() {
            return;
        }
        let bytes = input.as_bytes();
        // Step 1: Zero-trigger SIMD fast exit!
        if bytes.len() <= 64 && kern_md::scan_ascii_class_64(bytes, &kern_md::LUT_INLINE_GFM) == 0 {
            sink.on_text(input);
            return;
        }

        self.reset();
        let n = bytes.len();
        let mut pos = 0usize;
        let mut has_delim = false;

        // Step 2: 64-byte SIMD trigger loop collecting 16-byte Marks.
        while pos < n {
            let chunk_end = (pos + 64).min(n);
            let mut mask =
                kern_md::scan_ascii_class_64(&bytes[pos..chunk_end], &kern_md::LUT_INLINE_GFM);
            if mask == 0 {
                pos = chunk_end;
                continue;
            }
            while mask != 0 {
                let rel = mask.trailing_zeros() as usize;
                mask &= mask - 1;
                let i = pos + rel;
                let b = bytes[i];
                let jumped = match b {
                    b'\\' => {
                        if i + 1 < n {
                            let nb = bytes[i + 1];
                            if nb == b'\n' {
                                let mut end = i + 2;
                                while end < n && matches!(bytes[end], b' ' | b'\t') {
                                    end += 1;
                                }
                                self.marks.push(Mark {
                                    kind: MarkKind::HardBreak,
                                    flags: MF_ACTIVE,
                                    tag_pack: 0,
                                    start: i as u32,
                                    end: end as u32,
                                    aux: 0,
                                });
                                end
                            } else if nb.is_ascii_punctuation() {
                                self.has_coalesce_mark = true;
                                self.marks.push(Mark {
                                    kind: MarkKind::Escape,
                                    flags: MF_ACTIVE,
                                    tag_pack: 0,
                                    start: i as u32,
                                    end: (i + 2) as u32,
                                    aux: 0,
                                });
                                i + 2
                            } else {
                                i + 1
                            }
                        } else {
                            i + 1
                        }
                    }
                    b'\0' => {
                        self.has_coalesce_mark = true;
                        self.marks.push(Mark {
                            kind: MarkKind::NulChar,
                            flags: MF_ACTIVE,
                            tag_pack: 0,
                            start: i as u32,
                            end: (i + 1) as u32,
                            aux: 0,
                        });
                        i + 1
                    }
                    b'\n' => {
                        // Two or more trailing spaces immediately before `\n` form a HardBreak;
                        // fewer trailing spaces/tabs before a soft break are stripped (CommonMark §6.8).
                        let mut sp = i;
                        let last_mark_end = self.marks.last().map_or(0, |m| m.end as usize);
                        while sp > last_mark_end && bytes[sp - 1] == b' ' {
                            sp -= 1;
                        }
                        if i - sp >= 2 {
                            let mut end = i + 1;
                            while end < n && matches!(bytes[end], b' ' | b'\t') {
                                end += 1;
                            }
                            self.marks.push(Mark {
                                kind: MarkKind::HardBreak,
                                flags: MF_ACTIVE,
                                tag_pack: 0,
                                start: sp as u32,
                                end: end as u32,
                                aux: 0,
                            });
                            end
                        } else {
                            let mut strip_start = sp;
                            while strip_start > last_mark_end
                                && matches!(bytes[strip_start - 1], b' ' | b'\t')
                            {
                                strip_start -= 1;
                            }
                            if strip_start < i {
                                self.has_coalesce_mark = true;
                                self.marks.push(Mark {
                                    kind: MarkKind::HardBreak,
                                    flags: MF_ACTIVE | MF_SOFT_STRIP,
                                    tag_pack: 0,
                                    start: strip_start as u32,
                                    end: i as u32,
                                    aux: 0,
                                });
                            }
                            i + 1
                        }
                    }
                    b'`' => {
                        let run = kern_md::count_byte_run(&bytes[i..], b'`');
                        let after = i + run;
                        if let Some(close) = self.find_closing_backtick(bytes, run, after) {
                            let body = &bytes[after..close];
                            let space_trimmed = body.len() >= 2
                                && matches!(body[0], b' ' | b'\n')
                                && matches!(body[body.len() - 1], b' ' | b'\n')
                                && body.iter().any(|&c| !matches!(c, b' ' | b'\n'));
                            let fl = MF_ACTIVE | if space_trimmed { MF_SPACE_TRIMMED } else { 0 };
                            self.marks.push(Mark {
                                kind: MarkKind::CodeSpan,
                                flags: fl,
                                tag_pack: 0,
                                start: i as u32,
                                end: (close + run) as u32,
                                aux: run as u32,
                            });
                            close + run
                        } else {
                            after
                        }
                    }
                    b'<' => self.handle_lt(input, i),
                    b'&' => self.handle_amp(bytes, i),
                    b'!' => {
                        if bytes.get(i + 1) == Some(&b'[') {
                            let mi = self.marks.len() as u32;
                            self.marks.push(Mark {
                                kind: MarkKind::ImageOpen,
                                flags: MF_ACTIVE,
                                tag_pack: 0,
                                start: i as u32,
                                end: (i + 2) as u32,
                                aux: u32::MAX,
                            });
                            self.brackets.push(BracketEntry {
                                mark_idx: mi,
                                is_image: true,
                                active: true,
                                saved_under_open: self.under_open_balance,
                            });
                            i + 2
                        } else {
                            i + 1
                        }
                    }
                    b'[' => {
                        // Footnote reference `[^label]` (when label exists in FootnoteDefSet and
                        // not immediately followed by `(` or `[`).
                        if let Some(fns) = footnotes
                            && bytes.get(i + 1) == Some(&b'^')
                            && let Some((_label, end)) = match_footnote_ref(input, i, fns)
                        {
                            self.marks.push(Mark {
                                kind: MarkKind::FootnoteRef,
                                flags: MF_ACTIVE,
                                tag_pack: 0,
                                start: i as u32,
                                end: end as u32,
                                aux: 0,
                            });
                            self.deactivate_non_image_brackets();
                            end
                        } else {
                            let mi = self.marks.len() as u32;
                            self.marks.push(Mark {
                                kind: MarkKind::LinkOpen,
                                flags: MF_ACTIVE,
                                tag_pack: 0,
                                start: i as u32,
                                end: (i + 1) as u32,
                                aux: u32::MAX,
                            });
                            self.brackets.push(BracketEntry {
                                mark_idx: mi,
                                is_image: false,
                                active: true,
                                saved_under_open: self.under_open_balance,
                            });
                            i + 1
                        }
                    }
                    b']' => self.handle_close_bracket(input, i, refs, &mut has_delim),
                    b'*' | b'_' | b'~' => {
                        let run = kern_md::count_byte_run(&bytes[i..], b);
                        let end = i + run;
                        if (b == b'~' && run > 2) || run >= (1 << 24) {
                            // GFM strikethrough matches only length 1 or 2; guard `aux` shift overflow.
                            end
                        } else {
                            let (can_open, can_close) = compute_flanking(input, i, end, b);
                            if can_open || can_close {
                                let dflag = match b {
                                    b'*' => MF_DELIM_STAR,
                                    b'_' => MF_DELIM_UNDER,
                                    _ => MF_DELIM_TILDE,
                                };
                                let mut fl = MF_ACTIVE | dflag;
                                if can_open {
                                    fl |= MF_CAN_OPEN;
                                }
                                if can_close {
                                    fl |= MF_CAN_CLOSE;
                                }
                                if b == b'_' {
                                    if can_close && self.under_open_balance > 0 {
                                        fl |= MF_DELIM_PAIRED_CAND;
                                        self.under_open_balance -=
                                            run.min(self.under_open_balance as usize) as u32;
                                    } else if can_open {
                                        self.under_open_balance =
                                            self.under_open_balance.saturating_add(run as u32);
                                    }
                                }
                                self.marks.push(Mark {
                                    kind: MarkKind::Delim,
                                    flags: fl,
                                    tag_pack: 0,
                                    start: i as u32,
                                    end: end as u32,
                                    aux: ((run as u32) << 8) | ((run % 3) as u32),
                                });
                                has_delim = true;
                            }
                            end
                        }
                    }
                    b':' => self.handle_gfm_scheme_autolink(bytes, i),
                    b'w' | b'W' => self.handle_gfm_www_autolink(bytes, i),
                    b'@' => self.handle_gfm_email_autolink(bytes, i),
                    _ => i + 1,
                };
                if jumped > i + 1 {
                    if jumped >= chunk_end {
                        pos = jumped;
                        break;
                    }
                    let shift = jumped - pos;
                    if shift >= 64 {
                        pos = jumped;
                        break;
                    }
                    mask &= !((1u64 << shift) - 1);
                }
            }
            if pos < chunk_end {
                pos = chunk_end;
            }
        }

        // Step 3: Resolve remaining top-level emphasis & strikethrough in strict O(N).
        if has_delim {
            self.resolve_emphasis_scope(0, self.marks.len());
        }

        // Step 4: Single forward emission sweep.
        self.emit_marks(input, sink);
    }

    #[inline]
    fn find_closing_backtick(&mut self, bytes: &[u8], run: usize, after: usize) -> Option<usize> {
        if self.bt_last_ready
            && let Some(ref bt) = self.bt_last
            && !bt.has_closing(after, run)
        {
            return None;
        }
        let mut p = after;
        while let Some(rel) = kern_md::memchr_byte(b'`', &bytes[p..]) {
            let st = p + rel;
            let len = kern_md::count_byte_run(&bytes[st..], b'`');
            if len == run {
                return Some(st);
            }
            p = st + len;
        }
        if !self.bt_last_ready {
            match self.bt_last {
                Some(ref mut bt) => bt.rebuild_from(bytes, after),
                None => {
                    self.bt_last = Some(Box::new(BacktickLastPos::build_from(bytes, after)));
                }
            }
            self.bt_last_ready = true;
        }
        None
    }

    fn handle_lt(&mut self, input: &str, i: usize) -> usize {
        let bytes = input.as_bytes();
        let n = bytes.len();
        if i + 2 >= n {
            return i + 1;
        }
        // Comment `<!--...-->` (CommonMark 0.31.2 #713 relaxed internal `-`).
        // Short comments `<!-->` and `<!--->` emit as `RawHtml` so HTML and Markdown writers
        // preserve them verbatim while standard `<!--...-->` emits as `NodeKind::Comment`.
        if bytes[i..].starts_with(b"<!--") {
            let after = i + 4;
            if bytes.get(after) == Some(&b'>') {
                self.marks.push(Mark {
                    kind: MarkKind::RawHtml,
                    flags: MF_ACTIVE,
                    tag_pack: 0,
                    start: i as u32,
                    end: (after + 1) as u32,
                    aux: 0,
                });
                return after + 1;
            }
            if bytes[after..].starts_with(b"->") {
                self.marks.push(Mark {
                    kind: MarkKind::RawHtml,
                    flags: MF_ACTIVE,
                    tag_pack: 0,
                    start: i as u32,
                    end: (after + 2) as u32,
                    aux: 0,
                });
                return after + 2;
            }
            if (after as u32) >= self.html_guard.no_comment_after {
                return i + 1;
            }
            if let Some(rel) = find_subseq_bytes(&bytes[after..], b"-->") {
                let end = after + rel + 3;
                self.marks.push(Mark {
                    kind: MarkKind::Comment,
                    flags: MF_ACTIVE,
                    tag_pack: 0,
                    start: i as u32,
                    end: end as u32,
                    aux: 0,
                });
                return end;
            }
            self.html_guard.no_comment_after = self.html_guard.no_comment_after.min(after as u32);
            return i + 1;
        }
        // Processing instruction `<?...?>`.
        if bytes[i + 1] == b'?' {
            if (i as u32) < self.html_guard.no_pi_after {
                if let Some(rel) = find_subseq_bytes(&bytes[i + 2..], b"?>") {
                    let end = i + 2 + rel + 2;
                    self.marks.push(Mark {
                        kind: MarkKind::RawHtml,
                        flags: MF_ACTIVE,
                        tag_pack: 0,
                        start: i as u32,
                        end: end as u32,
                        aux: 0,
                    });
                    return end;
                }
                self.html_guard.no_pi_after = self.html_guard.no_pi_after.min(i as u32);
            }
            return i + 1;
        }
        // CDATA `<![CDATA[...]]>`
        if bytes[i..].starts_with(b"<![CDATA[") {
            if (i as u32) < self.html_guard.no_cdata_after {
                if let Some(rel) = find_subseq_bytes(&bytes[i + 9..], b"]]>") {
                    let end = i + 9 + rel + 3;
                    self.marks.push(Mark {
                        kind: MarkKind::RawHtml,
                        flags: MF_ACTIVE,
                        tag_pack: 0,
                        start: i as u32,
                        end: end as u32,
                        aux: 0,
                    });
                    return end;
                }
                self.html_guard.no_cdata_after = self.html_guard.no_cdata_after.min(i as u32);
            }
            return i + 1;
        }
        // CommonMark §6.5 autolink `<scheme:...>` or `<email@host>`.
        if let Some((end, is_email)) = try_angle_autolink(bytes, i) {
            let idx = self.links.len() as u32;
            self.links.push(LinkPayload {
                href: Cow::Borrowed(""),
                href_src: Some(((i + 1) as u32, (end - 1) as u32)),
                title: None,
                title_src: None,
                close_mark_idx: u32::MAX,
                scheme_prefix: if is_email { 2 } else { 0 },
            });
            self.marks.push(Mark {
                kind: MarkKind::Autolink,
                flags: MF_ACTIVE,
                tag_pack: 0,
                start: i as u32,
                end: end as u32,
                aux: idx,
            });
            self.deactivate_non_image_brackets();
            return end;
        }
        // CommonMark §6.6 raw HTML tag or declaration.
        if let Some(end) = try_raw_html_tag(bytes, i, &mut self.html_guard) {
            self.marks.push(Mark {
                kind: MarkKind::RawHtml,
                flags: MF_ACTIVE,
                tag_pack: 0,
                start: i as u32,
                end: end as u32,
                aux: 0,
            });
            return end;
        }
        i + 1
    }

    fn handle_amp(&mut self, bytes: &[u8], i: usize) -> usize {
        if let Some(dec) = decode_md_char_ref(&bytes[i..]) {
            self.has_coalesce_mark = true;
            let off = self.decode_buf.len() as u32;
            self.decode_buf.extend_from_slice(&dec.buf[..dec.len]);
            let span_idx = self.entity_spans.len() as u32;
            self.entity_spans.push((off, dec.len as u32));
            self.marks.push(Mark {
                kind: MarkKind::DecodedEntity,
                flags: MF_ACTIVE,
                tag_pack: 0,
                start: i as u32,
                end: (i + dec.consumed) as u32,
                aux: span_idx,
            });
            return i + dec.consumed;
        }
        i + 1
    }

    fn deactivate_non_image_brackets(&mut self) {
        for br in self.brackets.iter_mut().rev() {
            if !br.is_image {
                if !br.active {
                    break;
                }
                br.active = false;
            }
        }
    }

    fn handle_close_bracket(
        &mut self,
        input: &str,
        close_pos: usize,
        refs: Option<&RefLinkMap>,
        has_delim: &mut bool,
    ) -> usize {
        let Some(br) = self.brackets.pop() else {
            return close_pos + 1;
        };
        if !br.active {
            return close_pos + 1;
        }
        let bytes = input.as_bytes();
        let open_mark = self.marks[br.mark_idx as usize];
        let label_start = open_mark.end as usize;
        let label_raw = &input[label_start..close_pos];

        // 1. Inline link/image: `](dest "title")`
        struct MatchedLink {
            href: Cow<'static, str>,
            href_src: Option<(u32, u32)>,
            title: Option<String>,
            title_src: Option<(u32, u32)>,
            tail_end: usize,
        }
        let mut matched: Option<MatchedLink> = None;
        if bytes.get(close_pos + 1) == Some(&b'(') && (close_pos as u32) < self.no_rparen_after {
            let tail_start = close_pos + 1;
            let mut failed_rparen = false;
            if let Some((dest_span, dest_owned, title_span, title_owned, tail_end)) =
                scan_inline_link_tail(input, tail_start, &mut failed_rparen)
            {
                matched = Some(MatchedLink {
                    href: dest_owned.map_or(Cow::Borrowed(""), Cow::Owned),
                    href_src: dest_span,
                    title: title_owned,
                    title_src: title_span,
                    tail_end,
                });
            } else if failed_rparen && kern_md::memchr_byte(b')', &bytes[close_pos..]).is_none() {
                self.no_rparen_after = close_pos as u32;
            }
        }

        // 2. Reference link/image: `[label][ref]`, `[label][]`, `[label]`
        if matched.is_none()
            && let Some(ref_map) = refs
        {
            let (key_src, tail_end) = if bytes.get(close_pos + 1) == Some(&b'[') {
                if let Some((ref_lbl, end)) = scan_ref_label_brackets(input, close_pos + 1) {
                    let k = if ref_lbl.is_empty() {
                        label_raw
                    } else {
                        ref_lbl
                    };
                    (k, end)
                } else {
                    // Incomplete `[...` does not suppress shortcut `[label]` fallback (CommonMark §6.5).
                    (label_raw, close_pos + 1)
                }
            } else {
                (label_raw, close_pos + 1)
            };
            if is_valid_ref_label(key_src) {
                let key = normalize_ref_label(key_src);
                if let Some((href, title)) = ref_map.get(&key) {
                    let cost = href
                        .len()
                        .saturating_add(title.as_deref().map_or(0, str::len));
                    if !self.ref_expand_exceeded
                        && cost <= self.ref_expand_budget.saturating_sub(self.ref_expand_used)
                    {
                        self.ref_expand_used += cost;
                        matched = Some(MatchedLink {
                            href: Cow::Owned(href.clone()),
                            href_src: None,
                            title: title.clone(),
                            title_src: None,
                            tail_end,
                        });
                    } else {
                        self.ref_expand_exceeded = true;
                    }
                }
            }
        }

        let Some(MatchedLink {
            href,
            href_src,
            title,
            title_src,
            tail_end,
        }) = matched
        else {
            return close_pos + 1;
        };

        let close_mark_idx = self.marks.len() as u32;
        self.marks.push(Mark {
            kind: MarkKind::LinkClose,
            flags: MF_ACTIVE,
            tag_pack: 0,
            start: close_pos as u32,
            end: tail_end as u32,
            aux: 0,
        });
        // Deactivate any GFM provisional autolinks inside an explicit link.
        if !br.is_image {
            for m in &mut self.marks[(br.mark_idx as usize + 1)..close_mark_idx as usize] {
                if m.kind == MarkKind::GfmAutolink {
                    m.flags &= !MF_ACTIVE;
                }
            }
        }

        // Resolve inner emphasis scope (CommonMark Rule 17) and restore outer `_` open balance.
        if *has_delim {
            self.resolve_emphasis_scope(br.mark_idx as usize + 1, close_mark_idx as usize);
        }
        self.under_open_balance = br.saved_under_open;

        let payload_idx = self.links.len() as u32;
        self.links.push(LinkPayload {
            href,
            href_src,
            title,
            title_src,
            close_mark_idx,
            scheme_prefix: 0,
        });
        self.marks[br.mark_idx as usize].aux = payload_idx;

        // Deactivate prior non-image `[` openers when a Link resolves (prevents nested `<a>`).
        if !br.is_image {
            self.deactivate_non_image_brackets();
        }
        tail_end
    }

    /// GFM extended scheme autolink (`http://`, `https://`, `ftp://`) with raw-byte lookbehind,
    /// left-to-right domain validation, running paren counts, and O(1) backward trim.
    fn handle_gfm_scheme_autolink(&mut self, bytes: &[u8], colon: usize) -> usize {
        if bytes.get(colon + 1) != Some(&b'/') || bytes.get(colon + 2) != Some(&b'/') {
            return colon + 1;
        }
        let scheme_start = if colon >= 5 && bytes[colon - 5..colon].eq_ignore_ascii_case(b"https") {
            colon - 5
        } else if colon >= 4 && bytes[colon - 4..colon].eq_ignore_ascii_case(b"http") {
            colon - 4
        } else if colon >= 3 && bytes[colon - 3..colon].eq_ignore_ascii_case(b"ftp") {
            colon - 3
        } else {
            return colon + 1;
        };
        if scheme_start < self.marks.last().map_or(0, |m| m.end as usize) {
            return colon + 1;
        }
        if !self.is_gfm_autolink_prev_ok_at(bytes, scheme_start, self.marks.len()) {
            return colon + 1;
        }
        let dom_start = colon + 3;
        let Ok(dom_end) = validate_gfm_domain(bytes, dom_start) else {
            return colon + 3;
        };
        let Ok(end) = finish_gfm_url_after_domain(bytes, dom_start, dom_end) else {
            return colon + 3;
        };
        if end <= dom_start {
            return colon + 3;
        }
        let idx = self.links.len() as u32;
        self.links.push(LinkPayload {
            href: Cow::Borrowed(""),
            href_src: Some((scheme_start as u32, end as u32)),
            title: None,
            title_src: None,
            close_mark_idx: u32::MAX,
            scheme_prefix: 0,
        });
        self.marks.push(Mark {
            kind: MarkKind::GfmAutolink,
            flags: MF_ACTIVE,
            tag_pack: 0,
            start: scheme_start as u32,
            end: end as u32,
            aux: idx,
        });
        end
    }

    fn handle_gfm_www_autolink(&mut self, bytes: &[u8], wpos: usize) -> usize {
        if bytes.len() < wpos + 4 || !bytes[wpos..wpos + 4].eq_ignore_ascii_case(b"www.") {
            return wpos + 1;
        }
        if (wpos as u32) < self.www_fail_until {
            return wpos + 1;
        }
        if !self.is_gfm_autolink_prev_ok_at(bytes, wpos, self.marks.len()) {
            return wpos + 1;
        }
        let dom_start = wpos + 4;
        let dom_end = match validate_gfm_domain(bytes, dom_start) {
            Ok(end) => end,
            Err(scanned_end) => {
                self.www_fail_until = self.www_fail_until.max(scanned_end as u32);
                return wpos + 4;
            }
        };
        let end = match finish_gfm_url_after_domain(bytes, wpos, dom_end) {
            Ok(end) => end,
            Err(scanned_end) => {
                self.www_fail_until = self.www_fail_until.max(scanned_end as u32);
                return wpos + 4;
            }
        };
        if end <= dom_start {
            self.www_fail_until = self.www_fail_until.max(dom_end as u32);
            return wpos + 4;
        }
        let idx = self.links.len() as u32;
        self.links.push(LinkPayload {
            href: Cow::Borrowed(""),
            href_src: Some((wpos as u32, end as u32)),
            title: None,
            title_src: None,
            close_mark_idx: u32::MAX,
            scheme_prefix: 1, // "http://"
        });
        self.marks.push(Mark {
            kind: MarkKind::GfmAutolink,
            flags: MF_ACTIVE,
            tag_pack: 0,
            start: wpos as u32,
            end: end as u32,
            aux: idx,
        });
        end
    }

    fn handle_gfm_email_autolink(&mut self, bytes: &[u8], at: usize) -> usize {
        let email_floor = self.email_left_bound as usize;
        let mut local_start = at;
        let mut mi = self.marks.len();
        let mut absorbed_open_under = 0u32;

        while local_start > email_floor {
            let prev_mark_end = if mi > 0 {
                self.marks[mi - 1].end as usize
            } else {
                0
            };
            if local_start == prev_mark_end {
                let m = self.marks[mi - 1];
                let ms = m.start as usize;
                // Allow scanning across unmatched `_` Delim marks preceded by another email-local
                // byte (e.g. `foo._bar@example.com`, `foo_bar_@example.com`), while stopping at
                // non-Delim marks (`Escape`/`CodeSpan`), emphasis closers paired with an earlier
                // `_` opener (`_a_@example.com`), or word-boundary openers (`_foo@bar.com_`).
                if m.kind == MarkKind::Delim
                    && (m.flags & MF_ACTIVE) != 0
                    && (m.flags & MF_DELIM_MASK) == MF_DELIM_UNDER
                    && (m.flags & MF_DELIM_PAIRED_CAND) == 0
                    && ms > email_floor
                    && is_email_local(bytes[ms - 1])
                {
                    if (m.flags & MF_CAN_OPEN) != 0 {
                        absorbed_open_under = absorbed_open_under.saturating_add(m.aux >> 8);
                    }
                    local_start = ms;
                    mi -= 1;
                    continue;
                }
                break;
            }
            if !is_email_local(bytes[local_start - 1]) {
                break;
            }
            local_start -= 1;
        }
        if local_start == at {
            return at + 1;
        }
        // Reject escaped char immediately preceding local part (`foo\_bar@x.com`).
        if local_start > 0 && bytes[local_start - 1] == b'\\' {
            self.email_left_bound = (at + 1) as u32;
            return at + 1;
        }
        let prev_mark_end = if mi > 0 {
            self.marks[mi - 1].end as usize
        } else {
            0
        };
        let mailto_bound = email_floor.max(prev_mark_end);
        // Bounds-safe protocol lookbehind (prevents cmark-gfm CVE-2023-22485 OOB on `to:a@b.com`).
        let mut full_start = local_start;
        let mut is_mailto_prefix = false;
        if local_start >= 7
            && local_start - 7 >= mailto_bound
            && bytes[local_start - 7..local_start].eq_ignore_ascii_case(b"mailto:")
        {
            full_start = local_start - 7;
            is_mailto_prefix = true;
        }
        let mut dom_end = at + 1;
        let mut dots = 0usize;
        while dom_end < bytes.len()
            && matches!(
                bytes[dom_end],
                b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'.' | b'-' | b'_'
            )
        {
            if bytes[dom_end] == b'.' {
                dots += 1;
            }
            dom_end += 1;
        }
        let preceded_by_under = full_start > 0 && bytes[full_start - 1] == b'_';
        let strip_trailing_under =
            preceded_by_under || self.under_open_balance > absorbed_open_under;
        while dom_end > at + 1
            && (bytes[dom_end - 1] == b'.' || (strip_trailing_under && bytes[dom_end - 1] == b'_'))
        {
            if bytes[dom_end - 1] == b'.' {
                dots = dots.saturating_sub(1);
            }
            dom_end -= 1;
        }
        self.email_left_bound = dom_end as u32;
        if dots == 0
            || dom_end <= at + 1
            || bytes[at + 1] == b'.'
            || bytes[at + 1..dom_end].windows(2).any(|w| w == b"..")
        {
            return at + 1;
        }
        let last = bytes[dom_end - 1];
        if last == b'-' || last == b'_' {
            return at + 1;
        }
        // Always enforce valid left boundary regardless of `mailto:` prefix.
        if full_start > 0 && !self.is_gfm_autolink_prev_ok_at(bytes, full_start, mi) {
            return at + 1;
        }
        // Commit: drop any absorbed `_` Delim marks inside `full_start..at` so `marks` stays
        // strictly ordered and non-overlapping.
        if mi < self.marks.len() {
            self.marks.truncate(mi);
            self.under_open_balance = self.under_open_balance.saturating_sub(absorbed_open_under);
        }
        let idx = self.links.len() as u32;
        self.links.push(LinkPayload {
            href: Cow::Borrowed(""),
            href_src: Some((full_start as u32, dom_end as u32)),
            title: None,
            title_src: None,
            close_mark_idx: u32::MAX,
            scheme_prefix: if is_mailto_prefix { 0 } else { 2 },
        });
        self.marks.push(Mark {
            kind: MarkKind::GfmAutolink,
            flags: MF_ACTIVE,
            tag_pack: 0,
            start: full_start as u32,
            end: dom_end as u32,
            aux: idx,
        });
        dom_end
    }

    #[inline]
    fn is_gfm_autolink_prev_ok_at(&self, bytes: &[u8], pos: usize, mark_count: usize) -> bool {
        if pos == 0 {
            return true;
        }
        if mark_count > 0 {
            let m = self.marks[mark_count - 1];
            if m.kind == MarkKind::Escape && m.end as usize == pos {
                return false;
            }
        }
        matches!(
            bytes[pos - 1],
            b' ' | b'\t' | b'\n' | b'*' | b'_' | b'~' | b'('
        )
    }

    /// Strict O(N) emphasis & strikethrough resolver using a scope-local doubly-linked active
    /// delimiter list and 14-bucket `openers_bottom` table:
    /// - slots `0..6`: `*` (`orig_len % 3` × `closer_can_open`)
    /// - slots `6..12`: `_` (`orig_len % 3` × `closer_can_open`)
    /// - slot `12`: `~` length 1
    /// - slot `13`: `~` length 2
    fn resolve_emphasis_scope(&mut self, scope_start: usize, scope_end: usize) {
        self.delim_nodes.clear();
        let mut any_close = false;
        let mut i = scope_start;
        while i < scope_end {
            let m = self.marks[i];
            // Skip already-resolved link/image interiors in O(1).
            if matches!(m.kind, MarkKind::LinkOpen | MarkKind::ImageOpen) && m.aux != u32::MAX {
                let close_idx = self.links[m.aux as usize].close_mark_idx as usize;
                if close_idx != u32::MAX as usize && close_idx >= i {
                    i = close_idx + 1;
                    continue;
                }
            }
            if m.kind == MarkKind::Delim
                && (m.flags & (MF_CAN_OPEN | MF_CAN_CLOSE)) != 0
                && (m.aux >> 8) > 0
            {
                if (m.flags & MF_CAN_CLOSE) != 0 {
                    any_close = true;
                }
                let idx = self.delim_nodes.len() as u32;
                let prev = if idx == 0 { DELIM_NONE } else { idx - 1 };
                self.delim_nodes.push(DelimNode {
                    mark_idx: i as u32,
                    prev,
                    next: DELIM_NONE,
                });
                if idx > 0 {
                    self.delim_nodes[(idx - 1) as usize].next = idx;
                }
            }
            i += 1;
        }
        if self.delim_nodes.is_empty() {
            return;
        }
        if !any_close {
            for dn in &self.delim_nodes {
                self.marks[dn.mark_idx as usize].flags &= !(MF_CAN_OPEN | MF_CAN_CLOSE);
            }
            return;
        }

        self.openers_bottom.fill(scope_start as u32);
        let mut head = 0u32;
        let mut closer_node = head;
        while closer_node != DELIM_NONE {
            let cm_idx = self.delim_nodes[closer_node as usize].mark_idx as usize;
            let cm = self.marks[cm_idx];
            let c_rem = (cm.aux >> 8) as usize;
            if (cm.flags & MF_CAN_CLOSE) == 0 || c_rem == 0 {
                closer_node = self.delim_nodes[closer_node as usize].next;
                continue;
            }
            let dchar = cm.flags & MF_DELIM_MASK;
            let c_orig_mod3 = (cm.aux & 0xFF) as usize;
            let c_can_open = (cm.flags & MF_CAN_OPEN) != 0;
            let bucket = match dchar {
                MF_DELIM_STAR => c_orig_mod3 * 2 + usize::from(c_can_open),
                MF_DELIM_UNDER => 6 + c_orig_mod3 * 2 + usize::from(c_can_open),
                _ => {
                    if c_rem == 1 {
                        12
                    } else {
                        13
                    }
                }
            };
            let bottom = self.openers_bottom[bucket];
            let mut opener_node = self.delim_nodes[closer_node as usize].prev;
            let mut found = None;
            while opener_node != DELIM_NONE {
                let om_idx = self.delim_nodes[opener_node as usize].mark_idx as usize;
                if (om_idx as u32) < bottom {
                    break;
                }
                let om = self.marks[om_idx];
                if (om.flags & MF_CAN_OPEN) == 0 || (om.flags & MF_DELIM_MASK) != dchar {
                    opener_node = self.delim_nodes[opener_node as usize].prev;
                    continue;
                }
                let o_rem = (om.aux >> 8) as usize;
                if o_rem == 0 {
                    opener_node = self.delim_nodes[opener_node as usize].prev;
                    continue;
                }
                if dchar == MF_DELIM_TILDE {
                    if o_rem == c_rem {
                        found = Some(opener_node);
                        break;
                    }
                    opener_node = self.delim_nodes[opener_node as usize].prev;
                    continue;
                }
                // CommonMark rule 9/10 interior multiple-of-3 guard.
                let o_orig_mod3 = (om.aux & 0xFF) as usize;
                let o_can_close = (om.flags & MF_CAN_CLOSE) != 0;
                if (c_can_open || o_can_close)
                    && (c_orig_mod3 + o_orig_mod3).is_multiple_of(3)
                    && (c_orig_mod3 != 0 || o_orig_mod3 != 0)
                {
                    opener_node = self.delim_nodes[opener_node as usize].prev;
                    continue;
                }
                found = Some(opener_node);
                break;
            }

            let Some(open_node) = found else {
                self.openers_bottom[bucket] = cm_idx as u32;
                let next_c = self.delim_nodes[closer_node as usize].next;
                if !c_can_open {
                    self.marks[cm_idx].flags &= !MF_CAN_CLOSE;
                    let prev = self.delim_nodes[closer_node as usize].prev;
                    if prev != DELIM_NONE {
                        self.delim_nodes[prev as usize].next = next_c;
                    } else {
                        head = next_c;
                    }
                    if next_c != DELIM_NONE {
                        self.delim_nodes[next_c as usize].prev = prev;
                    }
                }
                closer_node = next_c;
                continue;
            };

            let open_idx = self.delim_nodes[open_node as usize].mark_idx as usize;
            let o_rem = (self.marks[open_idx].aux >> 8) as usize;
            let take = if dchar == MF_DELIM_TILDE {
                c_rem
            } else if o_rem >= 2 && c_rem >= 2 {
                2
            } else {
                1
            };
            let is_strong = dchar != MF_DELIM_TILDE && take == 2;

            // Update remaining lengths.
            let new_o = o_rem - take;
            let new_c = c_rem - take;
            self.marks[open_idx].aux = ((new_o as u32) << 8) | (self.marks[open_idx].aux & 0xFF);
            self.marks[cm_idx].aux = ((new_c as u32) << 8) | (self.marks[cm_idx].aux & 0xFF);

            // Push tag onto bit-packed stack (spilling to OverflowTags only past 4 splits).
            if !tag_pack_push_open(&mut self.marks[open_idx].tag_pack, is_strong) {
                self.marks[open_idx].flags |= MF_TAG_OVERFLOW;
                self.overflow.push_open(open_idx as u32, is_strong);
            }
            if !tag_pack_push_close(&mut self.marks[cm_idx].tag_pack, is_strong) {
                self.marks[cm_idx].flags |= MF_TAG_OVERFLOW;
                self.overflow.push_close(cm_idx as u32, is_strong);
            }

            // Deactivate and unlink any unmatched delimiters strictly between open_node and closer_node.
            let mut mid = self.delim_nodes[open_node as usize].next;
            while mid != closer_node {
                let m_next = self.delim_nodes[mid as usize].next;
                let mid_mi = self.delim_nodes[mid as usize].mark_idx as usize;
                self.marks[mid_mi].flags &= !(MF_CAN_OPEN | MF_CAN_CLOSE);
                mid = m_next;
            }
            self.delim_nodes[open_node as usize].next = closer_node;
            self.delim_nodes[closer_node as usize].prev = open_node;

            if new_o == 0 {
                self.marks[open_idx].flags &= !(MF_CAN_OPEN | MF_CAN_CLOSE);
                let prev = self.delim_nodes[open_node as usize].prev;
                if prev != DELIM_NONE {
                    self.delim_nodes[prev as usize].next = closer_node;
                } else {
                    head = closer_node;
                }
                self.delim_nodes[closer_node as usize].prev = prev;
            }
            if new_c == 0 {
                self.marks[cm_idx].flags &= !(MF_CAN_OPEN | MF_CAN_CLOSE);
                let prev = self.delim_nodes[closer_node as usize].prev;
                let next_c = self.delim_nodes[closer_node as usize].next;
                if prev != DELIM_NONE {
                    self.delim_nodes[prev as usize].next = next_c;
                } else {
                    head = next_c;
                }
                if next_c != DELIM_NONE {
                    self.delim_nodes[next_c as usize].prev = prev;
                }
                closer_node = next_c;
            }
            // If `new_c > 0`, stay on `closer_node` to match its remaining characters!
        }
        // Seal this emphasis scope so outer scopes never pair across link/image boundaries.
        let mut cur = head;
        while cur != DELIM_NONE {
            let mi = self.delim_nodes[cur as usize].mark_idx as usize;
            self.marks[mi].flags &= !(MF_CAN_OPEN | MF_CAN_CLOSE);
            cur = self.delim_nodes[cur as usize].next;
        }
    }

    /// Materializes outermost image alt text in a single O(marks_in_range) forward pass directly
    /// into `self.alt_buf`, skipping nested link/image delimiters without quadratic intermediate
    /// string copying (`"![aaaaaaaaaa".repeat(N) + "](u)".repeat(N)` stays strictly O(N) CPU/RAM).
    fn extract_alt_from_marks(
        &mut self,
        input: &str,
        start_mi: usize,
        end_mi: usize,
        label_start: usize,
        label_end: usize,
    ) {
        self.alt_buf.clear();
        let mut cursor = label_start;
        let mut mi = start_mi;
        while mi < end_mi {
            let m = self.marks[mi];
            if (m.flags & MF_ACTIVE) == 0 {
                mi += 1;
                continue;
            }
            let ms = m.start as usize;
            let me = m.end as usize;
            if ms > label_end {
                break;
            }
            if ms < cursor {
                mi += 1;
                continue;
            }
            if ms > cursor {
                self.alt_buf.push_str(&input[cursor..ms]);
            }
            match m.kind {
                MarkKind::Escape => self.alt_buf.push_str(&input[ms + 1..me]),
                MarkKind::NulChar => self.alt_buf.push('\u{FFFD}'),
                MarkKind::HardBreak => {
                    if (m.flags & MF_SOFT_STRIP) == 0 {
                        self.alt_buf.push('\n');
                    }
                }
                MarkKind::DecodedEntity => {
                    let (off, len) = self.entity_spans[m.aux as usize];
                    if let Ok(s) =
                        core::str::from_utf8(&self.decode_buf[off as usize..(off + len) as usize])
                    {
                        self.alt_buf.push_str(s);
                    }
                }
                MarkKind::CodeSpan => {
                    let run = m.aux as usize;
                    let raw = &input[ms + run..me - run];
                    push_normalized_code_span(
                        &mut self.alt_buf,
                        raw,
                        (m.flags & MF_SPACE_TRIMMED) != 0,
                    );
                }
                MarkKind::Delim
                    if tag_pack_open_count(m.tag_pack) > 0
                        || tag_pack_close_count(m.tag_pack) > 0
                        || (m.flags & MF_TAG_OVERFLOW) != 0 =>
                {
                    let rem = (m.aux >> 8) as usize;
                    if rem > 0 {
                        self.alt_buf.push_str(&input[ms..ms + rem]);
                    }
                }
                MarkKind::Autolink => {
                    let p = &self.links[m.aux as usize];
                    let (hs, he) = p.href_src.unwrap_or((m.start, m.end));
                    self.alt_buf.push_str(&input[hs as usize..he as usize]);
                }
                MarkKind::ImageOpen | MarkKind::LinkOpen if m.aux != u32::MAX => {}
                MarkKind::LinkClose => {}
                MarkKind::RawHtml | MarkKind::Comment => {}
                MarkKind::FootnoteRef => {
                    self.alt_buf.push_str(&input[ms + 2..me - 1]);
                }
                _ => {
                    self.alt_buf.push_str(&input[ms..me]);
                }
            }
            cursor = me;
            mi += 1;
        }
        if cursor < label_end {
            self.alt_buf.push_str(&input[cursor..label_end]);
        }
    }

    fn emit_marks<'a, E: InlineEmitSink<'a>>(&mut self, input: &'a str, sink: &mut E) {
        let mut cursor = 0usize;
        let mut mi = 0usize;
        let nmarks = self.marks.len();
        self.text_coalesce.clear();
        macro_rules! flush_coalesce {
            () => {
                if !self.text_coalesce.is_empty() {
                    sink.on_text_bytes(self.text_coalesce.as_bytes());
                    self.text_coalesce.clear();
                }
            };
        }
        macro_rules! push_text_seg {
            ($s:expr) => {{
                let seg: &'a str = $s;
                if !seg.is_empty() {
                    if !self.has_coalesce_mark {
                        sink.on_text(seg);
                    } else if !self.text_coalesce.is_empty() {
                        self.text_coalesce.push_str(seg);
                    } else {
                        let next_merges = self.marks.get(mi).is_some_and(|nm| {
                            matches!(
                                nm.kind,
                                MarkKind::Escape | MarkKind::NulChar | MarkKind::DecodedEntity
                            ) || (nm.kind == MarkKind::HardBreak && (nm.flags & MF_SOFT_STRIP) != 0)
                        });
                        if next_merges {
                            self.text_coalesce.push_str(seg);
                        } else {
                            sink.on_text(seg);
                        }
                    }
                }
            }};
        }
        while mi < nmarks {
            let m = self.marks[mi];
            let mstart = m.start as usize;
            let mend = m.end as usize;
            if (m.flags & MF_ACTIVE) == 0 {
                mi += 1;
                continue;
            }
            if m.kind == MarkKind::Delim {
                let oc = tag_pack_open_count(m.tag_pack);
                let cc = tag_pack_close_count(m.tag_pack);
                let ov = if (m.flags & MF_TAG_OVERFLOW) != 0 {
                    self.overflow.get(mi as u32)
                } else {
                    None
                };
                if oc == 0 && cc == 0 && ov.is_none() {
                    mi += 1;
                    continue;
                }
                let rem = (m.aux >> 8) as usize;
                let underscore = (m.flags & MF_DELIM_MASK) == MF_DELIM_UNDER;
                let tilde = (m.flags & MF_DELIM_MASK) == MF_DELIM_TILDE;
                let double_tilde = (m.aux & 0xFF) == 2;
                if mstart > cursor {
                    push_text_seg!(&input[cursor..mstart]);
                }
                flush_coalesce!();
                // Always emit: (1) closes, (2) remaining literal chars, (3) opens reversed.
                for k in 0..cc {
                    if tag_pack_close_is_strong(m.tag_pack, k) {
                        sink.on_close_strong();
                    } else if tilde {
                        sink.on_close_del();
                    } else {
                        sink.on_close_em();
                    }
                }
                if let Some((_, closes)) = ov {
                    for &strong in closes {
                        if strong {
                            sink.on_close_strong();
                        } else if tilde {
                            sink.on_close_del();
                        } else {
                            sink.on_close_em();
                        }
                    }
                }
                if rem > 0 {
                    let seg = &input[mstart..mstart + rem];
                    if oc == 0
                        && ov.is_none_or(|(o, _)| o.is_empty())
                        && self.has_coalesce_mark
                        && self.marks.get(mi + 1).is_some_and(|nm| {
                            matches!(
                                nm.kind,
                                MarkKind::Escape | MarkKind::NulChar | MarkKind::DecodedEntity
                            ) || (nm.kind == MarkKind::HardBreak && (nm.flags & MF_SOFT_STRIP) != 0)
                        })
                    {
                        self.text_coalesce.push_str(seg);
                    } else {
                        sink.on_text(seg);
                    }
                }
                if let Some((opens, _)) = ov {
                    for &strong in opens.iter().rev() {
                        if strong {
                            sink.on_open_strong(underscore);
                        } else if tilde {
                            sink.on_open_del(double_tilde);
                        } else {
                            sink.on_open_em(underscore);
                        }
                    }
                }
                for k in (0..oc).rev() {
                    if tag_pack_open_is_strong(m.tag_pack, k) {
                        sink.on_open_strong(underscore);
                    } else if tilde {
                        sink.on_open_del(double_tilde);
                    } else {
                        sink.on_open_em(underscore);
                    }
                }
                cursor = mend;
                mi += 1;
                continue;
            }
            if matches!(m.kind, MarkKind::LinkOpen | MarkKind::ImageOpen) && m.aux == u32::MAX {
                mi += 1;
                continue;
            }

            if mstart > cursor {
                push_text_seg!(&input[cursor..mstart]);
            }
            match m.kind {
                MarkKind::Escape => {
                    self.text_coalesce.push_str(&input[mstart + 1..mend]);
                }
                MarkKind::NulChar => {
                    self.text_coalesce.push('\u{FFFD}');
                }
                MarkKind::DecodedEntity => {
                    let (off, len) = self.entity_spans[m.aux as usize];
                    if let Ok(s) =
                        core::str::from_utf8(&self.decode_buf[off as usize..(off + len) as usize])
                    {
                        self.text_coalesce.push_str(s);
                    }
                }
                MarkKind::HardBreak => {
                    if (m.flags & MF_SOFT_STRIP) == 0 {
                        flush_coalesce!();
                        sink.on_hard_break();
                    }
                }
                MarkKind::CodeSpan => {
                    flush_coalesce!();
                    let run = m.aux as usize;
                    let raw = &input[mstart + run..mend - run];
                    sink.on_code_span(raw, (m.flags & MF_SPACE_TRIMMED) != 0);
                }
                MarkKind::RawHtml => {
                    flush_coalesce!();
                    sink.on_raw_html(&input[mstart..mend]);
                }
                MarkKind::Comment => {
                    flush_coalesce!();
                    let body = if mend - mstart >= 7 && &input[mend - 3..mend] == "-->" {
                        &input[mstart + 4..mend - 3]
                    } else {
                        ""
                    };
                    sink.on_comment(body);
                }
                MarkKind::Autolink | MarkKind::GfmAutolink => {
                    flush_coalesce!();
                    let payload = &self.links[m.aux as usize];
                    let (hs, he) = payload.href_src.unwrap_or((m.start, m.end));
                    let label = &input[hs as usize..he as usize];
                    sink.on_link_offset(mstart);
                    match payload.scheme_prefix {
                        0 => sink.on_open_link(label, None, true),
                        1 => {
                            self.tmp_str.clear();
                            self.tmp_str.push_str("http://");
                            self.tmp_str.push_str(label);
                            sink.on_open_link(&self.tmp_str, None, true);
                        }
                        _ => {
                            self.tmp_str.clear();
                            self.tmp_str.push_str("mailto:");
                            self.tmp_str.push_str(label);
                            sink.on_open_link(&self.tmp_str, None, true);
                        }
                    }
                    sink.on_text(label);
                    sink.on_close_link();
                }
                MarkKind::LinkOpen => {
                    flush_coalesce!();
                    let payload = &self.links[m.aux as usize];
                    let href = match payload.href_src {
                        Some((s, e)) => &input[s as usize..e as usize],
                        None => payload.href.as_ref(),
                    };
                    let title = match payload.title_src {
                        Some((s, e)) => Some(&input[s as usize..e as usize]),
                        None => payload.title.as_deref(),
                    };
                    sink.on_link_offset(mstart);
                    sink.on_open_link(href, title, false);
                }
                MarkKind::LinkClose => {
                    flush_coalesce!();
                    sink.on_close_link();
                }
                MarkKind::ImageOpen => {
                    flush_coalesce!();
                    let payload_idx = m.aux as usize;
                    let close_idx = self.links[payload_idx].close_mark_idx as usize;
                    let close_start = self.marks[close_idx].start as usize;
                    let close_end = self.marks[close_idx].end as usize;
                    self.extract_alt_from_marks(input, mi + 1, close_idx, mend, close_start);
                    let payload = &self.links[payload_idx];
                    let src = match payload.href_src {
                        Some((s, e)) => &input[s as usize..e as usize],
                        None => payload.href.as_ref(),
                    };
                    let title = match payload.title_src {
                        Some((s, e)) => Some(&input[s as usize..e as usize]),
                        None => payload.title.as_deref(),
                    };
                    sink.on_link_offset(mstart);
                    sink.on_image(src, &self.alt_buf, title);
                    cursor = close_end;
                    mi = close_idx + 1;
                    continue;
                }
                MarkKind::FootnoteRef => {
                    flush_coalesce!();
                    let label = &input[mstart + 2..mend - 1];
                    let slug = slug_base(label);
                    sink.on_footnote_ref(label, &slug);
                }
                MarkKind::Delim => unreachable!("Delim marks handled above"),
            }
            cursor = mend;
            mi += 1;
        }
        if cursor < input.len() {
            push_text_seg!(&input[cursor..]);
        }
        flush_coalesce!();
    }
}

// ---------------------------------------------------------------------------
// Shared plain-text / code-span normalization & zero-allocation inline scanners
// ---------------------------------------------------------------------------

/// Appends a CommonMark code span to `out`, trimming optional single surrounding space/newline
/// and normalizing `\n` -> `' '` and `\0` -> `'\u{FFFD}'`.
pub(super) fn push_normalized_code_span(out: &mut String, raw: &str, space_trimmed: bool) {
    let inner = if space_trimmed && raw.len() >= 2 {
        &raw[1..raw.len() - 1]
    } else {
        raw
    };
    if !inner.contains(['\n', '\0']) {
        out.push_str(inner);
        return;
    }
    let ib = inner.as_bytes();
    let mut ci = 0usize;
    while ci < ib.len() {
        if ib[ci] == b'\n' {
            out.push(' ');
            ci += 1;
        } else if ib[ci] == b'\0' {
            out.push('\u{FFFD}');
            ci += 1;
        } else {
            let ch = inner[ci..].chars().next().unwrap();
            out.push(ch);
            ci += ch.len_utf8();
        }
    }
}

/// Extracts plain text (and optionally non-autolink link/image anchor text) from inline Markdown
/// via [`InlineScratch::parse_and_emit`].
pub(super) fn extract_plain_and_anchors(
    scratch: &mut InlineScratch,
    raw: &str,
    refs: Option<&RefLinkMap>,
    footnotes: Option<&FootnoteDefSet>,
    out: Option<&mut String>,
    anchors: Option<&mut String>,
) {
    if raw.is_empty() {
        return;
    }
    struct PlainSink<'a> {
        out: Option<&'a mut String>,
        anchors: Option<&'a mut String>,
        cur_anchor: String,
        in_link: usize,
    }
    impl PlainSink<'_> {
        #[inline]
        fn push_anchor(&mut self, s: &str) {
            let t = s.trim();
            if !t.is_empty()
                && let Some(a) = &mut self.anchors
            {
                if !a.is_empty() {
                    a.push(' ');
                }
                a.push_str(t);
            }
        }
    }
    impl<'b> InlineEmitSink<'b> for PlainSink<'_> {
        #[inline]
        fn on_text(&mut self, s: &'b str) {
            if let Some(o) = &mut self.out {
                o.push_str(s);
            }
            if self.in_link > 0 {
                self.cur_anchor.push_str(s);
            }
        }
        #[inline]
        fn on_text_bytes(&mut self, b: &[u8]) {
            if let Ok(s) = core::str::from_utf8(b) {
                self.on_text(s);
            }
        }
        fn on_raw_html(&mut self, _: &'b str) {}
        fn on_comment(&mut self, _: &'b str) {}
        fn on_hard_break(&mut self) {
            if let Some(o) = &mut self.out {
                o.push('\n');
            }
        }
        fn on_code_span(&mut self, raw: &'b str, space_trimmed: bool) {
            if let Some(o) = &mut self.out {
                push_normalized_code_span(o, raw, space_trimmed);
            }
            if self.in_link > 0 {
                push_normalized_code_span(&mut self.cur_anchor, raw, space_trimmed);
            }
        }
        fn on_open_em(&mut self, _: bool) {}
        fn on_close_em(&mut self) {}
        fn on_open_strong(&mut self, _: bool) {}
        fn on_close_strong(&mut self) {}
        fn on_open_del(&mut self, _: bool) {}
        fn on_close_del(&mut self) {}
        fn on_open_link(&mut self, _: &str, _: Option<&str>, is_autolink: bool) {
            if self.anchors.is_some() && !is_autolink {
                if self.in_link == 0 {
                    self.cur_anchor.clear();
                }
                self.in_link += 1;
            }
        }
        fn on_close_link(&mut self) {
            if self.in_link > 0 {
                self.in_link -= 1;
                if self.in_link == 0 {
                    let s = core::mem::take(&mut self.cur_anchor);
                    self.push_anchor(&s);
                }
            }
        }
        fn on_image(&mut self, _: &str, alt: &str, _: Option<&str>) {
            if let Some(o) = &mut self.out {
                o.push_str(alt);
            }
            self.push_anchor(alt);
        }
        fn on_footnote_ref(&mut self, label: &'b str, _: &str) {
            if let Some(o) = &mut self.out {
                o.push_str(label);
            }
        }
    }
    let mut sink = PlainSink {
        out,
        anchors,
        cur_anchor: String::new(),
        in_link: 0,
    };
    scratch.parse_and_emit(raw, refs, footnotes, &mut sink);
}

/// Extracts plain text from inline Markdown into `out` via [`InlineScratch::parse_and_emit`].
#[inline]
pub(super) fn extract_plain_text(
    scratch: &mut InlineScratch,
    raw: &str,
    refs: Option<&RefLinkMap>,
    footnotes: Option<&FootnoteDefSet>,
    out: &mut String,
) {
    extract_plain_and_anchors(scratch, raw, refs, footnotes, Some(out), None);
}

/// Returns `true` when `s` is a single complete CommonMark §6.6 open or close raw HTML tag.
#[inline]
pub(super) fn is_complete_raw_html_tag(s: &str) -> bool {
    let mut guard = HtmlScanGuard::new();
    try_raw_html_tag(s.as_bytes(), 0, &mut guard) == Some(s.len())
}

#[inline]
fn is_email_local(b: u8) -> bool {
    matches!(
        b,
        b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'.' | b'-' | b'_' | b'+'
    )
}

#[inline]
fn is_valid_ref_label(s: &str) -> bool {
    if s.len() > MAX_REF_LABEL_SCALARS * 4 {
        return false;
    }
    let bytes = s.as_bytes();
    let mut i = 0usize;
    let mut scalars = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if i + 1 < bytes.len() => {
                if matches!(bytes[i + 1], b'\\' | b'[' | b']') {
                    scalars += 2;
                    i += 2;
                } else {
                    scalars += 1;
                    i += 1;
                }
                if scalars > MAX_REF_LABEL_SCALARS {
                    return false;
                }
            }
            b'[' | b']' => return false,
            b => {
                if (b & 0xC0) != 0x80 {
                    scalars += 1;
                    if scalars > MAX_REF_LABEL_SCALARS {
                        return false;
                    }
                }
                i += 1;
            }
        }
    }
    true
}

/// Validates a GFM autolink domain left-to-right BEFORE scanning path bytes (GHSL-2022-120).
/// Returns `Ok(domain_end)` on success or `Err(scanned_end)` with the exclusive byte offset reached.
#[inline]
fn validate_gfm_domain(bytes: &[u8], start: usize) -> Result<usize, usize> {
    let n = bytes.len();
    let mut i = start;
    let mut seg_len = 0usize;
    let mut dot_count = 0usize;
    let mut last_seg_us = false;
    let mut prev_seg_us = false;
    while i < n {
        let b = bytes[i];
        match b {
            b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'-' => {
                seg_len += 1;
                i += 1;
            }
            b'_' => {
                last_seg_us = true;
                seg_len += 1;
                i += 1;
            }
            b'.' => {
                if seg_len == 0 {
                    // Reject `..` or leading `.` inside domain.
                    return Err(i);
                }
                // Trailing dot(s) before non-domain byte (or `...`) belong to punctuation trimming.
                if i + 1 >= n
                    || !matches!(
                        bytes[i + 1],
                        b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'-' | b'_'
                    )
                {
                    break;
                }
                dot_count += 1;
                prev_seg_us = last_seg_us;
                last_seg_us = false;
                seg_len = 0;
                i += 1;
            }
            _ => break,
        }
    }
    let scanned_end = i;
    // Trim trailing `_` punctuation (e.g. `_https://example.com_`) before checking the tail
    // underscore rule, but only when stopped at EOF, whitespace, or trailing punctuation.
    if i > start
        && bytes[i - 1] == b'_'
        && (i >= n
            || bytes[i].is_ascii_whitespace()
            || matches!(
                bytes[i],
                b'?' | b'!' | b'.' | b',' | b':' | b'*' | b'~' | b')' | b'<' | b'>' | b'"' | b'\''
            ))
    {
        while i > start && bytes[i - 1] == b'_' {
            i -= 1;
            seg_len = seg_len.saturating_sub(1);
        }
        // Recompute `last_seg_us` over the trimmed final segment.
        let seg_start = i - seg_len;
        last_seg_us = bytes[seg_start..i].contains(&b'_');
    }
    if seg_len == 0 || last_seg_us || prev_seg_us || dot_count == 0 {
        return Err(scanned_end);
    }
    Ok(i)
}

/// Completes GFM URL validation after `dom_end` in strict O(N) time:
/// - If `bytes[dom_end]` begins a path/query/fragment/port (`/`, `?`, `#`, `:`), scans and trims.
/// - Otherwise, accepts `dom_end` ONLY if every remaining byte up to the next URL terminator
///   (EOF, whitespace, `<`, or `\` + ASCII punctuation) is strippable GFM trailing punctuation.
///   Returns `Err(scanned_end)` with the rejecting byte offset on failure.
#[inline]
fn finish_gfm_url_after_domain(bytes: &[u8], start: usize, dom_end: usize) -> Result<usize, usize> {
    let n = bytes.len();
    if dom_end >= n {
        return Ok(dom_end);
    }
    let next = bytes[dom_end];
    if matches!(next, b'/' | b'?' | b'#' | b':') {
        return Ok(scan_gfm_path_and_trim(bytes, start, dom_end));
    }
    let mut k = dom_end;
    while k < n {
        let b = bytes[k];
        if b.is_ascii_whitespace()
            || b == b'<'
            || (b == b'\\' && k + 1 < n && bytes[k + 1].is_ascii_punctuation())
        {
            return Ok(dom_end);
        }
        if matches!(
            b,
            b'?' | b'!' | b'.' | b',' | b':' | b'*' | b'_' | b'~' | b')'
        ) {
            k += 1;
        } else if b == b'&' {
            let mut e = k + 1;
            while e < n && bytes[e].is_ascii_alphanumeric() {
                e += 1;
            }
            if e > k + 1 && e < n && bytes[e] == b';' {
                k = e + 1;
            } else {
                return Err(e);
            }
        } else {
            return Err(k);
        }
    }
    Ok(dom_end)
}

/// Scans the path tail forward while maintaining running `(open_parens, close_parens)`, then
/// trims trailing punctuation, `&alnum;` suffixes, and unbalanced `)` in O(1) per byte.
#[inline]
fn scan_gfm_path_and_trim(bytes: &[u8], start: usize, dom_end: usize) -> usize {
    let n = bytes.len();
    let mut end = dom_end;
    let mut open_parens = 0usize;
    let mut close_parens = 0usize;
    while end < n {
        let b = bytes[end];
        if b.is_ascii_whitespace() || b == b'<' {
            break;
        }
        if b == b'\\' && end + 1 < n && bytes[end + 1].is_ascii_punctuation() {
            break;
        }
        if b == b'(' {
            open_parens += 1;
        } else if b == b')' {
            close_parens += 1;
        }
        end += 1;
    }
    while end > start {
        let b = bytes[end - 1];
        if matches!(b, b'?' | b'!' | b'.' | b',' | b':' | b'*' | b'_' | b'~') {
            end -= 1;
        } else if b == b')' && close_parens > open_parens {
            close_parens -= 1;
            end -= 1;
        } else if b == b';' {
            let mut k = end - 1;
            while k > start && bytes[k - 1].is_ascii_alphanumeric() {
                k -= 1;
            }
            if k < end - 1 && k > start && bytes[k - 1] == b'&' {
                end = k - 1;
            } else {
                break;
            }
        } else {
            break;
        }
    }
    end
}

pub(super) fn try_angle_autolink(bytes: &[u8], start: usize) -> Option<(usize, bool)> {
    let full_rest = &bytes[start + 1..];
    let rest = &full_rest[..full_rest.len().min(2050)];
    let close_rel = kern_md::memchr2_byte(b'>', b'<', rest)?;
    if rest[close_rel] != b'>' {
        return None;
    }
    let bb = &bytes[start + 1..start + 1 + close_rel];
    if bb.is_empty() || bb.len() > 2048 {
        return None;
    }
    if bb.iter().any(|&c| c <= 0x20 || c == 0x7F) {
        return None;
    }
    if let Some(colon) = kern_md::memchr_byte(b':', bb)
        && (2..=32).contains(&colon)
        && bb[0].is_ascii_alphabetic()
        && bb[1..colon]
            .iter()
            .all(|&c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'.' | b'-'))
    {
        return Some((start + 1 + close_rel + 1, false));
    }
    if let Some(at) = kern_md::memchr_byte(b'@', bb)
        && at > 0
        && at + 1 < bb.len()
        && !bb[at + 1..].contains(&b'@')
        && bb[..at].iter().all(|&c| {
            c.is_ascii_alphanumeric()
                || matches!(
                    c,
                    b'.' | b'!'
                        | b'#'
                        | b'$'
                        | b'%'
                        | b'&'
                        | b'\''
                        | b'*'
                        | b'+'
                        | b'/'
                        | b'='
                        | b'?'
                        | b'^'
                        | b'_'
                        | b'`'
                        | b'{'
                        | b'|'
                        | b'}'
                        | b'~'
                        | b'-'
                )
        })
        && bb[at + 1..].split(|&c| c == b'.').all(|lbl| {
            !lbl.is_empty()
                && lbl.len() <= 63
                && lbl[0] != b'-'
                && lbl[lbl.len() - 1] != b'-'
                && lbl.iter().all(|&c| c.is_ascii_alphanumeric() || c == b'-')
        })
    {
        return Some((start + 1 + close_rel + 1, true));
    }
    None
}

fn try_raw_html_tag(bytes: &[u8], start: usize, guard: &mut HtmlScanGuard) -> Option<usize> {
    let n = bytes.len();
    if start + 2 >= n || bytes[start] != b'<' {
        return None;
    }
    match bytes[start + 1] {
        b'!' => {
            if (start as u32) >= guard.no_decl_after || !bytes[start + 2].is_ascii_alphabetic() {
                return None;
            }
            if let Some(rel) = kern_md::memchr_byte(b'>', &bytes[start + 3..]) {
                return Some(start + 3 + rel + 1);
            }
            guard.no_decl_after = guard.no_decl_after.min(start as u32);
            None
        }
        b'/' => {
            let mut i = start + 2;
            if i >= n || !bytes[i].is_ascii_alphabetic() {
                return None;
            }
            i += 1;
            while i < n && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'-') {
                i += 1;
            }
            while i < n && matches!(bytes[i], b' ' | b'\t' | b'\n') {
                i += 1;
            }
            if i < n && bytes[i] == b'>' {
                Some(i + 1)
            } else {
                None
            }
        }
        c if c.is_ascii_alphabetic() => {
            let mut i = start + 1;
            i += 1;
            while i < n && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'-') {
                i += 1;
            }
            loop {
                let ws = i;
                while i < n && matches!(bytes[i], b' ' | b'\t' | b'\n') {
                    i += 1;
                }
                if i >= n {
                    return None;
                }
                if bytes[i] == b'>' {
                    return Some(i + 1);
                }
                if bytes[i] == b'/' {
                    return if i + 1 < n && bytes[i + 1] == b'>' {
                        Some(i + 2)
                    } else {
                        None
                    };
                }
                if i == ws {
                    return None;
                }
                if !(bytes[i].is_ascii_alphabetic() || matches!(bytes[i], b'_' | b':')) {
                    return None;
                }
                i += 1;
                while i < n
                    && (bytes[i].is_ascii_alphanumeric()
                        || matches!(bytes[i], b'_' | b'.' | b':' | b'-'))
                {
                    i += 1;
                }
                let save = i;
                while i < n && matches!(bytes[i], b' ' | b'\t' | b'\n') {
                    i += 1;
                }
                if i < n && bytes[i] == b'=' {
                    i += 1;
                    while i < n && matches!(bytes[i], b' ' | b'\t' | b'\n') {
                        i += 1;
                    }
                    if i >= n {
                        return None;
                    }
                    match bytes[i] {
                        b'"' => {
                            if (i as u32) >= guard.no_dquote_after {
                                return None;
                            }
                            if let Some(rel) = kern_md::memchr_byte(b'"', &bytes[i + 1..]) {
                                i = i + 1 + rel + 1;
                            } else {
                                guard.no_dquote_after = guard.no_dquote_after.min(i as u32);
                                return None;
                            }
                        }
                        b'\'' => {
                            if (i as u32) >= guard.no_squote_after {
                                return None;
                            }
                            if let Some(rel) = kern_md::memchr_byte(b'\'', &bytes[i + 1..]) {
                                i = i + 1 + rel + 1;
                            } else {
                                guard.no_squote_after = guard.no_squote_after.min(i as u32);
                                return None;
                            }
                        }
                        _ => {
                            let vs = i;
                            while i < n
                                && !matches!(
                                    bytes[i],
                                    b' ' | b'\t' | b'\n' | b'"' | b'\'' | b'=' | b'<' | b'>' | b'`'
                                )
                            {
                                i += 1;
                            }
                            if i == vs {
                                return None;
                            }
                        }
                    }
                } else {
                    i = save;
                }
            }
        }
        _ => None,
    }
}

fn match_footnote_ref<'a>(
    input: &'a str,
    start: usize,
    footnotes: &FootnoteDefSet,
) -> Option<(&'a str, usize)> {
    let bytes = input.as_bytes();
    let mut i = start + 2;
    let mut scalars = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b']' => {
                if i == start + 2 {
                    return None;
                }
                if matches!(bytes.get(i + 1), Some(b'(' | b'[')) {
                    return None;
                }
                let lbl = &input[start + 2..i];
                let norm = normalize_ref_label(lbl);
                if footnotes.contains(&norm) {
                    return Some((lbl, i + 1));
                }
                return None;
            }
            b' ' | b'\t' | b'\n' | b'\r' | b'[' => return None,
            b => {
                if (b & 0xC0) != 0x80 {
                    scalars += 1;
                    if scalars > MAX_REF_LABEL_SCALARS {
                        return None;
                    }
                }
                i += 1;
            }
        }
    }
    None
}

fn scan_ref_label_brackets(input: &str, open_pos: usize) -> Option<(&str, usize)> {
    let bytes = input.as_bytes();
    let mut i = open_pos + 1;
    let mut scalars = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' if i + 1 < bytes.len() => {
                scalars += 1;
                if (bytes[i + 1] & 0xC0) != 0x80 {
                    scalars += 1;
                }
                i += 2;
                if scalars > MAX_REF_LABEL_SCALARS {
                    return None;
                }
            }
            b'[' => return None,
            b']' => {
                let lbl = &input[open_pos + 1..i];
                if !lbl.is_empty()
                    && lbl
                        .bytes()
                        .all(|b| matches!(b, b' ' | b'\t' | b'\n' | b'\r'))
                {
                    return None;
                }
                return Some((lbl, i + 1));
            }
            b => {
                if (b & 0xC0) != 0x80 {
                    scalars += 1;
                    if scalars > MAX_REF_LABEL_SCALARS {
                        return None;
                    }
                }
                i += 1;
            }
        }
    }
    None
}

/// Raw byte spans parsed from a CommonMark inline link tail `(dest "title")`.
pub(super) struct RawLinkTail {
    pub href: (usize, usize),
    pub angle_bracketed: bool,
    pub title: Option<(usize, usize, u8)>,
    pub end: usize,
    pub dest_needs_unescape: bool,
    pub title_needs_unescape: bool,
}

/// Scans a CommonMark inline link tail starting at `bytes[paren_pos] == b'('`, returning exact
/// raw byte spans for destination and optional title (shared by `InlineScratch` and Markdown CST).
#[inline(always)]
pub(super) fn scan_inline_link_tail_raw(
    bytes: &[u8],
    paren_pos: usize,
    failed_rparen: &mut bool,
) -> Option<RawLinkTail> {
    let n = bytes.len();
    let mut i = paren_pos + 1;
    while i < n && matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n') {
        i += 1;
    }
    if i >= n {
        *failed_rparen = true;
        return None;
    }
    if bytes[i] == b')' {
        return Some(RawLinkTail {
            href: (i, i),
            angle_bracketed: false,
            title: None,
            end: i + 1,
            dest_needs_unescape: false,
            title_needs_unescape: false,
        });
    }
    let (ds, de, angle_bracketed, dest_needs_unescape, had_ws) = if bytes[i] != b'<' {
        let ds = i;
        let mut parens = 0usize;
        let mut needs_unescape = false;
        while i < n {
            let b = bytes[i];
            if b <= 0x1F && !matches!(b, b'\t' | b'\r' | b'\n') || b == 0x7F {
                return None;
            }
            if b == b')' {
                if parens == 0 {
                    return Some(RawLinkTail {
                        href: (ds, i),
                        angle_bracketed: false,
                        title: None,
                        end: i + 1,
                        dest_needs_unescape: needs_unescape,
                        title_needs_unescape: false,
                    });
                }
                parens -= 1;
                i += 1;
            } else if b == b'(' {
                if parens >= 32 {
                    return None;
                }
                parens += 1;
                i += 1;
            } else if b == b'\\' {
                if i + 1 < n && bytes[i + 1].is_ascii_punctuation() {
                    needs_unescape = true;
                    i += 2;
                } else {
                    i += 1;
                }
            } else if b == b'&' {
                needs_unescape = true;
                i += 1;
            } else if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
                if parens != 0 {
                    return None;
                }
                break;
            } else {
                i += 1;
            }
        }
        if i >= n {
            *failed_rparen = true;
            return None;
        }
        let de = i;
        while i < n && matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n') {
            i += 1;
        }
        if i >= n {
            *failed_rparen = true;
            return None;
        }
        (ds, de, false, needs_unescape, true)
    } else {
        let ds = i + 1;
        i = ds;
        let mut needs_unescape = false;
        while i < n {
            match bytes[i] {
                b'\\' if i + 1 < n && bytes[i + 1].is_ascii_punctuation() => {
                    needs_unescape = true;
                    i += 2;
                }
                b'&' => {
                    needs_unescape = true;
                    i += 1;
                }
                b'>' => break,
                b'\n' | b'\r' | b'<' => return None,
                _ => i += 1,
            }
        }
        if i >= n {
            return None;
        }
        let de = i;
        i += 1;
        let ws_start = i;
        while i < n && matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n') {
            i += 1;
        }
        if i >= n {
            return None;
        }
        (ds, de, true, needs_unescape, i > ws_start)
    };
    if bytes[i] == b')' {
        return Some(RawLinkTail {
            href: (ds, de),
            angle_bracketed,
            title: None,
            end: i + 1,
            dest_needs_unescape,
            title_needs_unescape: false,
        });
    }
    if !had_ws {
        return None;
    }
    let (ts, te, open_q, title_needs_unescape, close_pos) = scan_inline_title_raw(bytes, i)?;
    Some(RawLinkTail {
        href: (ds, de),
        angle_bracketed,
        title: Some((ts, te, open_q)),
        end: close_pos,
        dest_needs_unescape,
        title_needs_unescape,
    })
}

#[inline(always)]
fn scan_inline_title_raw(bytes: &[u8], start: usize) -> Option<(usize, usize, u8, bool, usize)> {
    let n = bytes.len();
    let open = *bytes.get(start)?;
    let close = match open {
        b'"' => b'"',
        b'\'' => b'\'',
        b'(' => b')',
        _ => return None,
    };
    let mut i = start + 1;
    let mut needs_unescape = false;
    while i < n {
        let b = bytes[i];
        if b == b'\\' && i + 1 < n && bytes[i + 1].is_ascii_punctuation() {
            needs_unescape = true;
            i += 2;
            continue;
        }
        if b == b'&' {
            needs_unescape = true;
        }
        if open == b'(' && b == b'(' {
            return None;
        }
        if b == close {
            let te = i;
            let mut j = i + 1;
            while j < n && matches!(bytes[j], b' ' | b'\t' | b'\r' | b'\n') {
                j += 1;
            }
            if bytes.get(j) != Some(&b')') {
                return None;
            }
            return Some((start + 1, te, open, needs_unescape, j + 1));
        }
        i += 1;
    }
    None
}

#[allow(clippy::type_complexity)]
fn scan_inline_link_tail(
    input: &str,
    paren_pos: usize,
    failed_rparen: &mut bool,
) -> Option<(
    Option<(u32, u32)>,
    Option<String>,
    Option<(u32, u32)>,
    Option<String>,
    usize,
)> {
    let raw = scan_inline_link_tail_raw(input.as_bytes(), paren_pos, failed_rparen)?;
    let decode = |s: usize, e: usize, needs: bool| {
        if !needs {
            (Some((s as u32, e as u32)), None)
        } else {
            match unescape_inline_cow(&input[s..e]) {
                Cow::Borrowed(_) => (Some((s as u32, e as u32)), None),
                Cow::Owned(o) => (None, Some(o)),
            }
        }
    };
    let (dest_span, dest_owned) = if raw.href.0 == raw.href.1 && !raw.angle_bracketed {
        (Some((0, 0)), None)
    } else {
        decode(raw.href.0, raw.href.1, raw.dest_needs_unescape)
    };
    let (title_span, title_owned) = match raw.title {
        Some((ts, te, _)) => decode(ts, te, raw.title_needs_unescape),
        None => (None, None),
    };
    Some((dest_span, dest_owned, title_span, title_owned, raw.end))
}
