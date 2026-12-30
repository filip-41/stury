//! Linear-time `no_std + alloc` regex engine (`regex-automata`, zero `meta::Regex` spin-locks):
//! 128 KiB dense DFA -> lazy hybrid DFA -> `onepass`/PikeVM, SIMD prefilter, LRU cache, RFC 9485.

#![forbid(unsafe_code)]

use alloc::string::{String, ToString};
use alloc::sync::Arc;
use alloc::vec::Vec;
use core::fmt;

use regex_automata::dfa::{Automaton, dense, onepass};
use regex_automata::hybrid;
use regex_automata::nfa::thompson::{
    self,
    pikevm::{self, PikeVM},
};
use regex_automata::util::{captures::Captures, prefilter::Prefilter, syntax};
use regex_automata::{Anchored, Input, MatchKind, PatternID, Span};

use crate::host::{IoError, ReadAt};
use crate::ir::auto::RegexSpec;

/// Default dense DFA memory ceiling (`128 KiB`) before falling back to lazy `hybrid::dfa::DFA`.
pub(crate) const DEFAULT_DENSE_DFA_LIMIT: usize = 128 * 1024;
/// Default lazy hybrid DFA cache capacity (`256 KiB`) per caller-owned [`RegexScratch`].
pub(crate) const DEFAULT_HYBRID_CACHE_CAPACITY: usize = 256 * 1024;
/// Default one-pass capture DFA memory ceiling (`128 KiB`).
pub(crate) const DEFAULT_ONEPASS_LIMIT: usize = 128 * 1024;
/// Default Thompson NFA memory ceiling (`2 MiB`).
pub(crate) const DEFAULT_NFA_SIZE_LIMIT: usize = 2 * 1024 * 1024;
/// Default capacity of [`RegexCache`] (`100` compiled patterns).
pub(crate) const DEFAULT_REGEX_CACHE_CAPACITY: usize = 100;

/// Compilation and memory-cap options for [`CompiledRegex`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RegexOptions {
    /// Enables full Unicode mode (`false` = fast ASCII `(?-u)` default).
    pub unicode: bool,
    /// Case-insensitive matching (`(?i)`).
    pub case_insensitive: bool,
    /// Multi-line `^` and `$` anchors (`(?m)`).
    pub multi_line: bool,
    /// Allows `.` to match `\n` (`(?s)`).
    pub dot_matches_new_line: bool,
    /// Dense DFA size cap in bytes (default `128 KiB`).
    pub dense_dfa_limit: usize,
    /// Lazy hybrid DFA cache capacity per scratch (default `256 KiB`).
    pub hybrid_cache_capacity: usize,
    /// One-pass DFA size cap in bytes (default `128 KiB`).
    pub onepass_limit: usize,
    /// Thompson NFA size cap in bytes (default `2 MiB`).
    pub nfa_size_limit: usize,
    /// Maximum AST/HIR nesting depth.
    pub nest_limit: u32,
}

impl Default for RegexOptions {
    fn default() -> Self {
        Self {
            unicode: false,
            case_insensitive: false,
            multi_line: false,
            dot_matches_new_line: false,
            dense_dfa_limit: DEFAULT_DENSE_DFA_LIMIT,
            hybrid_cache_capacity: DEFAULT_HYBRID_CACHE_CAPACITY,
            onepass_limit: DEFAULT_ONEPASS_LIMIT,
            nfa_size_limit: DEFAULT_NFA_SIZE_LIMIT,
            nest_limit: 128,
        }
    }
}

impl RegexOptions {
    /// Builds [`RegexOptions`] from a [`RegexSpec`] embedded in a [`crate::ir::auto::PegProgram`].
    #[must_use]
    pub(crate) fn from_spec(s: &RegexSpec) -> Self {
        Self {
            unicode: s.unicode,
            case_insensitive: s.case_insensitive,
            multi_line: s.multiline,
            dot_matches_new_line: s.dot_all,
            ..Self::default()
        }
    }
}

/// Active forward-matching automaton tier chosen for a [`CompiledRegex`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RegexBackendKind {
    /// Pre-built dense DFA within `dense_dfa_limit` (`<= 128 KiB`).
    DenseDfa,
    /// Lazy bounded-cache `hybrid::dfa::DFA` fallback (dense DFA exceeded cap).
    HybridDfa,
    /// Direct bounded Thompson NFA `PikeVM` fallback.
    PikeVmOnly,
}

/// Active capture-extraction backend chosen for a [`CompiledRegex`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CaptureBackendKind {
    /// Linear-time single-pass `onepass::DFA` capture engine.
    OnePass,
    /// Linear-time bounded `PikeVM` capture engine.
    PikeVm,
}

/// Error returned while validating or compiling a regex, I-Regexp, or Grok pattern.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum RegexError {
    /// Invalid regex syntax.
    Syntax(String),
    /// Pattern failed strict RFC 9485 I-Regexp validation at `(offset, message)`.
    InvalidIRegexp(usize, &'static str),
    /// Pattern exceeded NFA or compilation resource limits.
    CompileLimit(String),
}

impl fmt::Display for RegexError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Syntax(m) => write!(f, "regex syntax error: {m}"),
            Self::InvalidIRegexp(o, m) => write!(f, "invalid RFC 9485 I-Regexp at byte {o}: {m}"),
            Self::CompileLimit(m) => write!(f, "regex compile limit exceeded: {m}"),
        }
    }
}
impl core::error::Error for RegexError {}

enum DfaTier {
    Dense(dense::DFA<Vec<u32>>),
    Hybrid(hybrid::dfa::DFA),
}

/// Caller-owned mutable scratch caches for executing [`CompiledRegex`] (zero global state).
#[derive(Default)]
pub struct RegexScratch {
    fwd_hybrid: (Option<hybrid::dfa::Cache>, u64),
    rev_hybrid: (Option<hybrid::dfa::Cache>, u64),
    onepass: (Option<onepass::Cache>, u64),
    pikevm: (Option<pikevm::Cache>, u64),
    caps: (Option<Captures>, u64),
}

impl RegexScratch {
    /// Creates an empty scratch that lazily initializes per-engine caches on first use.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            fwd_hybrid: (None, 0),
            rev_hybrid: (None, 0),
            onepass: (None, 0),
            pikevm: (None, 0),
            caps: (None, 0),
        }
    }
}

fn owned_cache<T>(
    slot: &mut (Option<T>, u64),
    owner: u64,
    make: impl FnOnce() -> T,
    reset: impl FnOnce(&mut T),
) -> &mut T {
    let c = slot.0.get_or_insert_with(|| {
        slot.1 = owner;
        make()
    });
    if slot.1 != owner {
        reset(c);
        slot.1 = owner;
    }
    c
}

/// Immutable, thread-safe (`Send + Sync`), linear-time compiled regular expression.
pub struct CompiledRegex {
    owner: u64,
    fwd: Option<DfaTier>,
    rev: Option<DfaTier>,
    onepass: Option<onepass::DFA>,
    pikevm: PikeVM,
    prefilter: Option<Prefilter>,
    inner_prefilter: Option<Prefilter>,
    pre_is_ascii: bool,
    matches_empty: bool,
    backend: RegexBackendKind,
    capture_backend: CaptureBackendKind,
}

fn push_nfa_succs(states: &[thompson::State], u: usize, out: &mut Vec<usize>) {
    match &states[u] {
        thompson::State::ByteRange { trans } => out.push(trans.next.as_usize()),
        thompson::State::Sparse(sp) => {
            out.extend(sp.transitions.iter().map(|t| t.next.as_usize()));
        }
        thompson::State::Dense(dn) => {
            for &nx in &dn.transitions {
                let v = nx.as_usize();
                if !matches!(states[v], thompson::State::Fail) && !out.contains(&v) {
                    out.push(v);
                }
            }
        }
        thompson::State::Look { next, .. } | thompson::State::Capture { next, .. } => {
            out.push(next.as_usize());
        }
        thompson::State::BinaryUnion { alt1, alt2 } => {
            out.push(alt2.as_usize());
            out.push(alt1.as_usize());
        }
        thompson::State::Union { alternates } => {
            out.extend(alternates.iter().rev().map(|s| s.as_usize()));
        }
        thompson::State::Fail | thompson::State::Match { .. } => {}
    }
}

/// Returns `true` if every byte transition reachable within `max_len` consumed bytes from
/// `nfa.start_anchored()` is strictly ASCII (`< 0x80`). Because every literal extracted by
/// `Prefilter::from_hir_prefix` has length `<= max_len`, this guarantees that no prefilter
/// needle contains any non-ASCII byte (so invalid-UTF-8 -> U+FFFD replacement can never create
/// a prefilter match on a line that lacked one in raw bytes).
fn nfa_prefix_is_ascii(nfa: &thompson::NFA, max_len: usize) -> bool {
    if max_len == 0 {
        return false;
    }
    let states = nfa.states();
    if states.is_empty() {
        return false;
    }
    let mut visited = alloc::vec![false; states.len()];
    let mut cur = alloc::vec![nfa.start_anchored().as_usize()];
    let mut next = Vec::new();
    let mut eps_stack = Vec::new();
    for _depth in 0..max_len {
        next.clear();
        eps_stack.append(&mut cur);
        while let Some(sid) = eps_stack.pop() {
            if visited[sid] {
                continue;
            }
            visited[sid] = true;
            match &states[sid] {
                thompson::State::ByteRange { trans } => {
                    if trans.end >= 0x80 {
                        return false;
                    }
                    next.push(trans.next.as_usize());
                }
                thompson::State::Sparse(sp) => {
                    for t in &sp.transitions {
                        if t.end >= 0x80 {
                            return false;
                        }
                        next.push(t.next.as_usize());
                    }
                }
                thompson::State::Dense(dn) => {
                    for (b, &nx) in dn.transitions.iter().enumerate() {
                        let v = nx.as_usize();
                        if !matches!(states[v], thompson::State::Fail) {
                            if b >= 0x80 {
                                return false;
                            }
                            next.push(v);
                        }
                    }
                }
                thompson::State::Look { next: nx, .. }
                | thompson::State::Capture { next: nx, .. } => {
                    eps_stack.push(nx.as_usize());
                }
                thompson::State::BinaryUnion { alt1, alt2 } => {
                    eps_stack.push(alt2.as_usize());
                    eps_stack.push(alt1.as_usize());
                }
                thompson::State::Union { alternates } => {
                    for s in alternates.iter().rev() {
                        eps_stack.push(s.as_usize());
                    }
                }
                thompson::State::Fail | thompson::State::Match { .. } => {}
            }
        }
        if next.is_empty() {
            break;
        }
        core::mem::swap(&mut cur, &mut next);
    }
    true
}

/// Extracts the longest required byte literal (`>= 3` bytes, no `\n`) from the compiled Thompson
/// NFA using dominators of `Match` from `start_anchored()`. Because the NFA is built from the
/// parsed HIR, all escapes (`\xHH`, `\uHHHH`, `\UHHHHHHHH`, `\pX`, `\PX`), flags (`(?i)`, `(?x)`),
/// character classes, and alternations are already resolved. Used to accelerate
/// [`CompiledRegex::count_matching_lines`] and [`CompiledRegex::for_each_matching_line`].
fn extract_required_inner_literal(
    nfa: &thompson::NFA,
    has_prefix_prefilter: bool,
) -> Option<(Prefilter, bool)> {
    const MAX_NFA_STATES: usize = 4096;
    const UNDEF: usize = usize::MAX;

    let states = nfa.states();
    let n_states = states.len();
    if n_states == 0 || n_states > MAX_NFA_STATES {
        return None;
    }
    let start = nfa.start_anchored().as_usize();

    // 1. Iterative postorder DFS from `start_anchored()` -> reverse postorder (`rpo`).
    let mut visited = alloc::vec![false; n_states];
    let mut rpo = Vec::new();
    let mut stack = alloc::vec![(start, false)];
    let mut succs = Vec::new();
    while let Some((u, expanded)) = stack.pop() {
        if expanded {
            rpo.push(u);
            continue;
        }
        if visited[u] {
            continue;
        }
        visited[u] = true;
        stack.push((u, true));
        succs.clear();
        push_nfa_succs(states, u, &mut succs);
        for &v in &succs {
            if !visited[v] && !matches!(states[v], thompson::State::Fail) {
                stack.push((v, false));
            }
        }
    }
    rpo.reverse();
    let m = rpo.len();
    let mut rpo_idx = alloc::vec![UNDEF; n_states];
    for (ri, &sid) in rpo.iter().enumerate() {
        rpo_idx[sid] = ri;
    }

    // 2. Build predecessor lists in RPO space with virtual sink `m` fed by all reachable `Match`es.
    let mut preds: Vec<Vec<usize>> = (0..=m).map(|_| Vec::new()).collect();
    for (ri, &sid) in rpo.iter().enumerate() {
        if matches!(states[sid], thompson::State::Match { .. }) {
            preds[m].push(ri);
        } else {
            succs.clear();
            push_nfa_succs(states, sid, &mut succs);
            for &nx in &succs {
                let nri = rpo_idx[nx];
                if nri != UNDEF {
                    preds[nri].push(ri);
                }
            }
        }
    }
    if preds[m].is_empty() {
        return None;
    }

    // 3. Cooper-Harvey-Kennedy iterative immediate dominators.
    let mut idom = alloc::vec![UNDEF; m + 1];
    idom[0] = 0;
    let intersect = |mut a: usize, mut b: usize, idom: &[usize]| -> usize {
        while a != b {
            while a > b {
                a = idom[a];
            }
            while b > a {
                b = idom[b];
            }
        }
        a
    };
    let mut changed = true;
    while changed {
        changed = false;
        for v in 1..=m {
            let mut new_idom = UNDEF;
            for &p in &preds[v] {
                if idom[p] != UNDEF {
                    new_idom = if new_idom == UNDEF {
                        p
                    } else {
                        intersect(p, new_idom, &idom)
                    };
                }
            }
            if new_idom != UNDEF && idom[v] != new_idom {
                idom[v] = new_idom;
                changed = true;
            }
        }
    }

    // 4. Collect dominators of the virtual sink in forward order (`start_anchored` -> `Match`).
    let mut doms = Vec::new();
    let mut cur_r = idom[m];
    while cur_r != UNDEF {
        doms.push(rpo[cur_r]);
        if cur_r == 0 {
            break;
        }
        cur_r = idom[cur_r];
    }
    doms.reverse();

    // 5. Follow forced deterministic single-byte chains from each dominator (splitting on `\n`).
    //    Track whether the best chain begins right at `start_anchored()` (skipping only Look/Capture),
    //    in which case `Prefilter::from_hir_prefix` already covers the exact required prefix.
    let mut prefix_start = start;
    let mut psteps = 0usize;
    while psteps < n_states {
        psteps += 1;
        match &states[prefix_start] {
            thompson::State::Capture { next, .. } | thompson::State::Look { next, .. } => {
                prefix_start = next.as_usize();
            }
            _ => break,
        }
    }
    let mut consumed = alloc::vec![false; n_states];
    let mut cur = Vec::new();
    let mut best = Vec::new();
    let mut best_is_prefix = false;
    for &dom_sid in &doms {
        if consumed[dom_sid] {
            continue;
        }
        let thompson::State::ByteRange { trans } = &states[dom_sid] else {
            continue;
        };
        if trans.start != trans.end || trans.start == b'\n' {
            continue;
        }
        cur.clear();
        let mut s = dom_sid;
        let mut steps = 0usize;
        while steps < n_states {
            steps += 1;
            match &states[s] {
                thompson::State::ByteRange { trans }
                    if trans.start == trans.end && trans.start != b'\n' =>
                {
                    if consumed[s] {
                        break;
                    }
                    consumed[s] = true;
                    cur.push(trans.start);
                    s = trans.next.as_usize();
                }
                thompson::State::Capture { next, .. } | thompson::State::Look { next, .. } => {
                    s = next.as_usize();
                }
                _ => break,
            }
        }
        if cur.len() > best.len() {
            best.clear();
            best.extend_from_slice(&cur);
            best_is_prefix = dom_sid == prefix_start;
        }
    }
    if best.len() < 3 || (best_is_prefix && has_prefix_prefilter) {
        return None;
    }
    let is_ascii = best.iter().all(|&b| b < 0x80);
    Prefilter::new(MatchKind::LeftmostFirst, &[best.as_slice()]).map(|p| (p, is_ascii))
}

fn regex_owner_hash(pattern: &str, o: &RegexOptions, is_iregexp: bool) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mix = |h: &mut u64, v: u64| {
        *h ^= v;
        *h = h.wrapping_mul(0x0000_0100_0000_01b3);
    };
    let flags = u64::from(is_iregexp)
        | (u64::from(o.unicode) << 1)
        | (u64::from(o.case_insensitive) << 2)
        | (u64::from(o.multi_line) << 3)
        | (u64::from(o.dot_matches_new_line) << 4);
    mix(&mut h, flags);
    mix(&mut h, o.dense_dfa_limit as u64);
    mix(&mut h, o.hybrid_cache_capacity as u64);
    mix(&mut h, o.onepass_limit as u64);
    mix(&mut h, o.nfa_size_limit as u64);
    mix(&mut h, u64::from(o.nest_limit));
    mix(&mut h, pattern.len() as u64);
    for &b in pattern.as_bytes() {
        mix(&mut h, u64::from(b));
    }
    h ^= h >> 30;
    h = h.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    h ^= h >> 27;
    h = h.wrapping_mul(0x94d0_49bb_1331_11eb);
    h ^= h >> 31;
    if h == 0 { 1 } else { h }
}

impl fmt::Debug for CompiledRegex {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CompiledRegex")
            .field("backend", &self.backend)
            .field("capture_backend", &self.capture_backend)
            .field("has_prefilter", &self.prefilter.is_some())
            .finish()
    }
}

fn build_dfa_tier(
    nfa: &thompson::NFA,
    kind: MatchKind,
    pre: Option<Prefilter>,
    o: &RegexOptions,
) -> Option<DfaTier> {
    let dc = dense::Config::new()
        .match_kind(kind)
        .prefilter(pre.clone())
        .unicode_word_boundary(true)
        .dfa_size_limit(Some(o.dense_dfa_limit))
        .determinize_size_limit(Some(o.dense_dfa_limit.saturating_mul(2)));
    if let Ok(d) = dense::Builder::new().configure(dc).build_from_nfa(nfa) {
        return Some(DfaTier::Dense(d));
    }
    let hc = hybrid::dfa::Config::new()
        .match_kind(kind)
        .prefilter(pre)
        .unicode_word_boundary(true)
        .cache_capacity(o.hybrid_cache_capacity);
    hybrid::dfa::Builder::new()
        .configure(hc)
        .build_from_nfa(nfa.clone())
        .ok()
        .map(DfaTier::Hybrid)
}

impl CompiledRegex {
    /// Compiles `pattern` under `o` using dense DFA (`<= 128 KiB`) -> hybrid DFA -> `onepass`/PikeVM.
    pub fn compile(pattern: &str, o: &RegexOptions) -> Result<Self, RegexError> {
        Self::compile_inner(pattern, o, false, false)
    }

    /// Compiles `pattern` under `o` for match-only line/boolean queries (`is_match`,
    /// `for_each_matching_line*`, `count_matching_lines*`), skipping `onepass::DFA`, reverse
    /// Thompson NFA / reverse DFA, and inner-literal dominator extraction when a fast prefix
    /// prefilter is already present.
    pub fn compile_match_only(pattern: &str, o: &RegexOptions) -> Result<Self, RegexError> {
        Self::compile_inner(pattern, o, false, true)
    }

    fn compile_inner(
        pattern: &str,
        o: &RegexOptions,
        is_iregexp: bool,
        match_only: bool,
    ) -> Result<Self, RegexError> {
        let owner = regex_owner_hash(pattern, o, is_iregexp);
        let sc = syntax::Config::new()
            .unicode(o.unicode)
            .utf8(true)
            .case_insensitive(o.case_insensitive)
            .multi_line(o.multi_line)
            .dot_matches_new_line(o.dot_matches_new_line)
            .nest_limit(o.nest_limit);
        let hir =
            syntax::parse_with(pattern, &sc).map_err(|e| RegexError::Syntax(e.to_string()))?;
        let pre = Prefilter::from_hir_prefix(MatchKind::LeftmostFirst, &hir);
        let nc = thompson::Config::new()
            .utf8(true)
            .nfa_size_limit(Some(o.nfa_size_limit));
        let lim_err = |e: thompson::BuildError| RegexError::CompileLimit(e.to_string());
        let nfa = thompson::Compiler::new()
            .configure(nc.clone())
            .build_from_hir(&hir)
            .map_err(lim_err)?;
        let pre_fast = pre.as_ref().is_some_and(Prefilter::is_fast);
        let (inner_prefilter, inner_is_ascii) = if match_only && pre_fast {
            (None, false)
        } else {
            match extract_required_inner_literal(&nfa, pre.is_some()) {
                Some((p, ascii)) => (Some(p), ascii),
                None => (None, false),
            }
        };
        let pre_is_ascii = match (&inner_prefilter, &pre) {
            (Some(p), _) => p.is_fast() && inner_is_ascii,
            (None, Some(p)) => p.is_fast() && nfa_prefix_is_ascii(&nfa, p.max_needle_len()),
            (None, None) => false,
        };
        let pc = pikevm::Config::new().prefilter(pre.clone());
        let pikevm = PikeVM::builder()
            .configure(pc)
            .build_from_nfa(nfa.clone())
            .map_err(|e| RegexError::CompileLimit(e.to_string()))?;
        let onepass = if match_only {
            None
        } else {
            let oc = onepass::Config::new()
                .match_kind(MatchKind::LeftmostFirst)
                .size_limit(Some(o.onepass_limit));
            onepass::Builder::new()
                .configure(oc)
                .build_from_nfa(nfa.clone())
                .ok()
        };
        let capture_backend = if onepass.is_some() {
            CaptureBackendKind::OnePass
        } else {
            CaptureBackendKind::PikeVm
        };
        let fwd = build_dfa_tier(&nfa, MatchKind::LeftmostFirst, pre.clone(), o);
        let backend = match &fwd {
            Some(DfaTier::Dense(_)) => RegexBackendKind::DenseDfa,
            Some(DfaTier::Hybrid(_)) => RegexBackendKind::HybridDfa,
            None => RegexBackendKind::PikeVmOnly,
        };
        let rev = if match_only {
            None
        } else {
            fwd.as_ref().and_then(|_| {
                let rc = nc
                    .reverse(true)
                    .which_captures(thompson::WhichCaptures::None);
                let rnfa = thompson::Compiler::new()
                    .configure(rc)
                    .build_from_hir(&hir)
                    .ok()?;
                build_dfa_tier(&rnfa, MatchKind::All, None, o)
            })
        };
        let matches_empty = {
            let inp = Input::new(b"").earliest(true);
            match &fwd {
                Some(DfaTier::Dense(d)) => d.try_search_fwd(&inp).map_or_else(
                    |_| pikevm.is_match(&mut pikevm.create_cache(), inp),
                    |m| m.is_some(),
                ),
                _ => pikevm.is_match(&mut pikevm.create_cache(), inp),
            }
        };
        Ok(Self {
            owner,
            fwd,
            rev,
            onepass,
            pikevm,
            prefilter: pre,
            inner_prefilter,
            pre_is_ascii,
            matches_empty,
            backend,
            capture_backend,
        })
    }

    /// Default chunk size (`64 KiB`) for streaming [`ReadAt`] line scans.
    pub const READ_AT_CHUNK_BYTES: usize = 64 * 1024;
    /// Default tail overlap (`4 KiB`) for snapped [`ReadAt`] chunk scans.
    pub const READ_AT_OVERLAP_BYTES: usize = 4 * 1024;
    /// Maximum buffered bytes for one line-snapped `ReadAt` chunk or streamed line (`64 MiB`).
    pub const READ_AT_MAX_LINE_BYTES: usize = 64 * 1024 * 1024;

    /// Creates a lazy [`RegexScratch`] whose per-engine caches allocate only on first use.
    #[must_use]
    pub fn new_scratch(&self) -> RegexScratch {
        RegexScratch::new()
    }

    /// Returns which forward automaton tier was compiled for this regex.
    #[must_use]
    pub const fn backend_kind(&self) -> RegexBackendKind {
        self.backend
    }
    /// Returns which capture backend (`OnePass` vs `PikeVm`) is active for this regex.
    #[must_use]
    pub const fn capture_backend_kind(&self) -> CaptureBackendKind {
        self.capture_backend
    }
    /// Returns `true` if a SIMD literal prefilter (`memchr`/`memmem`/Teddy) was extracted.
    #[must_use]
    pub const fn has_prefilter(&self) -> bool {
        self.prefilter.is_some()
    }
    /// Looks up a named capture group's 0-based group index.
    #[must_use]
    pub fn group_name_index(&self, name: &str) -> Option<usize> {
        self.pikevm
            .get_nfa()
            .group_info()
            .to_index(PatternID::ZERO, name)
    }

    /// Returns the capture group name for 0-based group `index`, if named.
    #[must_use]
    pub fn group_name(&self, index: usize) -> Option<&str> {
        self.pikevm
            .get_nfa()
            .group_info()
            .pattern_names(PatternID::ZERO)
            .nth(index)
            .flatten()
    }

    fn try_dfa(
        owner: u64,
        tier: &Option<DfaTier>,
        cache: &mut (Option<hybrid::dfa::Cache>, u64),
        inp: &Input<'_>,
        rev: bool,
    ) -> Result<Option<usize>, ()> {
        let r = match tier {
            Some(DfaTier::Dense(d)) => {
                if rev {
                    d.try_search_rev(inp)
                } else {
                    d.try_search_fwd(inp)
                }
            }
            Some(DfaTier::Hybrid(h)) => {
                let c = owned_cache(cache, owner, || h.create_cache(), |c| c.reset(h));
                if rev {
                    h.try_search_rev(c, inp)
                } else {
                    h.try_search_fwd(c, inp)
                }
            }
            None => return Err(()),
        };
        r.map(|m| m.map(|h| h.offset())).map_err(|_| ())
    }

    fn pv_cache<'a>(&self, sc: &'a mut RegexScratch) -> &'a mut pikevm::Cache {
        owned_cache(
            &mut sc.pikevm,
            self.owner,
            || self.pikevm.create_cache(),
            |c| c.reset(&self.pikevm),
        )
    }

    /// Forward-only `Anchored::Yes` match at `start`, returning exclusive end offset.
    pub fn match_anchored_end(
        &self,
        hay: &[u8],
        start: usize,
        sc: &mut RegexScratch,
    ) -> Option<usize> {
        if start > hay.len() {
            return None;
        }
        let inp = Input::new(hay)
            .span(start..hay.len())
            .anchored(Anchored::Yes);
        Self::try_dfa(self.owner, &self.fwd, &mut sc.fwd_hybrid, &inp, false)
            .unwrap_or_else(|()| self.pikevm.find(self.pv_cache(sc), inp).map(|m| m.end()))
    }

    /// Returns `true` if the pattern matches anywhere in `hay`.
    pub fn is_match(&self, hay: &[u8], sc: &mut RegexScratch) -> bool {
        self.is_match_from(hay, 0, sc)
    }

    #[inline(always)]
    fn is_match_from(&self, hay: &[u8], start: usize, sc: &mut RegexScratch) -> bool {
        let inp = Input::new(hay).span(start..hay.len()).earliest(true);
        Self::try_dfa(self.owner, &self.fwd, &mut sc.fwd_hybrid, &inp, false).map_or_else(
            |()| self.pikevm.is_match(self.pv_cache(sc), inp),
            |m| m.is_some(),
        )
    }

    /// Invokes `f` on each `\n`-delimited line in `buf` matching this regex with exact parity
    /// against line-by-line [`Self::is_match`], using SIMD literal prefilters to jump directly to
    /// candidate lines (`memrchr`/`memchr` for line bounds only on prefilter hits).
    ///
    /// Stops immediately and propagates the error if `f` returns `Err(e)`.
    ///
    /// # Errors
    ///
    /// Propagates any error returned by `f`.
    pub fn for_each_matching_line<E>(
        &self,
        buf: &[u8],
        scratch: &mut RegexScratch,
        mut f: impl FnMut(&[u8]) -> Result<(), E>,
    ) -> Result<(), E> {
        if buf.is_empty() {
            return Ok(());
        }
        let pre_choice = match (self.inner_prefilter.as_ref(), self.prefilter.as_ref()) {
            (Some(p), _) => Some((p, false)),
            (None, Some(p)) => Some((p, true)),
            (None, None) => None,
        };
        if let Some((pre, is_prefix)) = pre_choice
            && !self.matches_empty
        {
            let mut pos = 0usize;
            while pos < buf.len() {
                let Some(span) = pre.find(buf, Span::from(pos..buf.len())) else {
                    break;
                };
                let line_start =
                    memchr::memrchr(b'\n', &buf[pos..span.start]).map_or(pos, |r| pos + r + 1);
                let line_end =
                    memchr::memchr(b'\n', &buf[span.start..]).map_or(buf.len(), |r| span.start + r);
                let line = &buf[line_start..line_end];
                let verify_start = if is_prefix {
                    span.start - line_start
                } else {
                    0
                };
                if self.is_match_from(line, verify_start, scratch) {
                    f(line)?;
                }
                if line_end == buf.len() {
                    break;
                }
                pos = line_end + 1;
            }
            return Ok(());
        }
        let mut pos = 0usize;
        while pos < buf.len() {
            let nl = memchr::memchr(b'\n', &buf[pos..]).map_or(buf.len(), |r| pos + r);
            let line = &buf[pos..nl];
            if self.is_match(line, scratch) {
                f(line)?;
            }
            if nl == buf.len() {
                break;
            }
            pos = nl + 1;
        }
        Ok(())
    }

    /// Invokes `f` on each `\n`-delimited line in raw `buf` after stripping an optional trailing
    /// `\r` and applying lossy UTF-8 replacement (`U+FFFD`) to any invalid UTF-8 bytes, matching
    /// `jq -R -r 'select(test(...))'` semantics without a full-buffer `\r` or UTF-8 pre-pass when
    /// an ASCII-only fast prefilter is active.
    ///
    /// # Errors
    ///
    /// Propagates any error returned by `f`.
    pub fn for_each_matching_line_raw<E>(
        &self,
        buf: &[u8],
        scratch: &mut RegexScratch,
        mut f: impl FnMut(&[u8]) -> Result<(), E>,
    ) -> Result<(), E> {
        if buf.is_empty() {
            return Ok(());
        }
        let pre_choice = match (self.inner_prefilter.as_ref(), self.prefilter.as_ref()) {
            (Some(p), _) => Some((p, false)),
            (None, Some(p)) => Some((p, true)),
            (None, None) => None,
        };
        if self.pre_is_ascii
            && !self.matches_empty
            && let Some((pre, is_prefix)) = pre_choice
        {
            let mut pos = 0usize;
            while pos < buf.len() {
                let Some(span) = pre.find(buf, Span::from(pos..buf.len())) else {
                    break;
                };
                let line_start =
                    memchr::memrchr(b'\n', &buf[pos..span.start]).map_or(pos, |r| pos + r + 1);
                let line_end =
                    memchr::memchr(b'\n', &buf[span.start..]).map_or(buf.len(), |r| span.start + r);
                let raw_line = &buf[line_start..line_end];
                let trimmed = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
                if crate::kern::utf8::is_all_ascii(trimmed)
                    || crate::kern::utf8::validate_utf8(trimmed)
                {
                    let verify_start = if is_prefix {
                        span.start - line_start
                    } else {
                        0
                    };
                    if verify_start < trimmed.len()
                        && self.is_match_from(trimmed, verify_start, scratch)
                    {
                        f(trimmed)?;
                    }
                } else {
                    let lossy = String::from_utf8_lossy(trimmed);
                    if self.is_match(lossy.as_bytes(), scratch) {
                        f(lossy.as_bytes())?;
                    }
                }
                if line_end == buf.len() {
                    break;
                }
                pos = line_end + 1;
            }
            return Ok(());
        }
        if memchr::memchr(b'\r', buf).is_none()
            && (crate::kern::utf8::is_all_ascii(buf) || crate::kern::utf8::validate_utf8(buf))
        {
            return self.for_each_matching_line(buf, scratch, f);
        }
        let mut pos = 0usize;
        while pos < buf.len() {
            let nl = memchr::memchr(b'\n', &buf[pos..]).map_or(buf.len(), |r| pos + r);
            let raw_line = &buf[pos..nl];
            let trimmed = raw_line.strip_suffix(b"\r").unwrap_or(raw_line);
            if crate::kern::utf8::is_all_ascii(trimmed) || crate::kern::utf8::validate_utf8(trimmed)
            {
                if self.is_match(trimmed, scratch) {
                    f(trimmed)?;
                }
            } else {
                let lossy = String::from_utf8_lossy(trimmed);
                if self.is_match(lossy.as_bytes(), scratch) {
                    f(lossy.as_bytes())?;
                }
            }
            if nl == buf.len() {
                break;
            }
            pos = nl + 1;
        }
        Ok(())
    }

    /// Reads and line-snaps the chunk owning every line starting in `[start, end)` from `reader`
    /// using a `4 KiB` initial overhang and doubling growth capped at [`Self::READ_AT_MAX_LINE_BYTES`].
    ///
    /// Returns `Ok(None)` when a single line started before `start` spans all of `[start, end)`.
    ///
    /// # Errors
    ///
    /// Returns [`IoError`] on `ReadAt` failure or allocation/line-cap OOM.
    pub fn read_at_line_chunk<'a>(
        reader: &'a dyn ReadAt,
        start: u64,
        end: u64,
        buf: &'a mut Vec<u8>,
    ) -> Result<Option<&'a [u8]>, IoError> {
        if let Some(full) = reader.as_slice() {
            return Ok(
                crate::io::snap_line_chunk_slice(full, start, end)?.map(|sp| {
                    let base = sp.read_base as usize;
                    &full[base + sp.start..base + sp.end]
                }),
            );
        }
        Ok(crate::io::read_line_snapped_chunk(
            reader,
            start,
            end,
            Self::READ_AT_OVERLAP_BYTES,
            Self::READ_AT_MAX_LINE_BYTES,
            buf,
            |_| Ok(()),
            core::convert::identity,
        )?
        .map(|sp| &buf[sp.start..sp.end]))
    }

    /// Returns `true` if the pattern matches the entire `hay` (`0..hay.len()`).
    pub fn is_full_match(&self, hay: &[u8], sc: &mut RegexScratch) -> bool {
        match self.match_anchored_end(hay, 0, sc) {
            None => false,
            Some(end) if end == hay.len() => true,
            Some(_) => {
                let ri = Input::new(hay).span(0..hay.len()).anchored(Anchored::Yes);
                match Self::try_dfa(self.owner, &self.rev, &mut sc.rev_hybrid, &ri, true) {
                    Ok(m) => m == Some(0),
                    Err(()) => nfa_full_match(self.pikevm.get_nfa(), hay),
                }
            }
        }
    }

    /// Finds the leftmost-first match `(start, end)` anywhere in `hay`.
    pub fn find(&self, hay: &[u8], sc: &mut RegexScratch) -> Option<(usize, usize)> {
        self.find_at(hay, 0, sc)
    }

    /// Finds the leftmost-first match `(start, end)` in `hay[start..]`.
    pub fn find_at(
        &self,
        hay: &[u8],
        start: usize,
        sc: &mut RegexScratch,
    ) -> Option<(usize, usize)> {
        if start > hay.len() {
            return None;
        }
        let fi = Input::new(hay).span(start..hay.len());
        let pv = |s: &mut RegexScratch| {
            self.pikevm
                .find(self.pv_cache(s), fi.clone())
                .map(|m| (m.start(), m.end()))
        };
        let Ok(end_opt) = Self::try_dfa(self.owner, &self.fwd, &mut sc.fwd_hybrid, &fi, false)
        else {
            return pv(sc);
        };
        let end = end_opt?;
        let ri = Input::new(hay).span(start..end).anchored(Anchored::Yes);
        match Self::try_dfa(self.owner, &self.rev, &mut sc.rev_hybrid, &ri, true) {
            Ok(s) => Some((s.unwrap_or(start), end)),
            Err(()) => pv(sc),
        }
    }

    /// Extracts all capture group spans into `out`, preferring `onepass::DFA` and falling back to `PikeVM`.
    pub fn captures_at(
        &self,
        hay: &[u8],
        start: usize,
        anchored: bool,
        sc: &mut RegexScratch,
        out: &mut Vec<Option<(usize, usize)>>,
    ) -> bool {
        out.clear();
        if start > hay.len() {
            return false;
        }
        let span = if anchored {
            start..hay.len()
        } else {
            let Some((s, e)) = self.find_at(hay, start, sc) else {
                return false;
            };
            s..e
        };
        if sc.caps.0.is_none() || sc.caps.1 != self.owner {
            sc.caps = (Some(self.pikevm.create_captures()), self.owner);
        }
        let mut caps = sc.caps.0.take().unwrap();
        caps.clear();
        let inp = Input::new(hay).span(span).anchored(Anchored::Yes);
        let ran = self.onepass.as_ref().is_some_and(|op| {
            let c = owned_cache(
                &mut sc.onepass,
                self.owner,
                || op.create_cache(),
                |c| c.reset(op),
            );
            op.try_search(c, &inp, &mut caps).is_ok()
        });
        if !ran {
            self.pikevm.search(self.pv_cache(sc), &inp, &mut caps);
        }
        let hit = caps.is_match();
        if hit {
            out.extend((0..caps.group_len()).map(|i| caps.get_group(i).map(|s| (s.start, s.end))));
        }
        sc.caps.0 = Some(caps);
        hit
    }
}

/// Linear-time anchored full-match (`0..hay.len()`) directly on a compiled Thompson NFA.
/// Used only when the reverse DFA is absent (`PikeVmOnly`) or quits (Unicode `\b` / cache overflow).
fn nfa_full_match(nfa: &thompson::NFA, hay: &[u8]) -> bool {
    let lm = nfa.look_matcher();
    let mut seen = alloc::vec![0usize; nfa.states().len()];
    let (mut curr, mut next, mut stack) =
        (alloc::vec![nfa.start_anchored()], Vec::new(), Vec::new());
    for at in 0..=hay.len() {
        let stamp = at + 1;
        stack.append(&mut curr);
        while let Some(sid) = stack.pop() {
            if seen[sid.as_usize()] == stamp {
                continue;
            }
            seen[sid.as_usize()] = stamp;
            match nfa.state(sid) {
                thompson::State::Match { .. } if at == hay.len() => return true,
                thompson::State::Look { look, next: nx } if lm.matches(*look, hay, at) => {
                    stack.push(*nx);
                }
                thompson::State::Union { alternates } => stack.extend_from_slice(alternates),
                thompson::State::BinaryUnion { alt1, alt2 } => {
                    stack.push(*alt2);
                    stack.push(*alt1);
                }
                thompson::State::Capture { next: nx, .. } => stack.push(*nx),
                thompson::State::ByteRange { trans } if trans.matches(hay, at) => {
                    next.push(trans.next);
                }
                thompson::State::Sparse(sp) => {
                    if let Some(nx) = sp.matches(hay, at) {
                        next.push(nx);
                    }
                }
                thompson::State::Dense(dn) => {
                    if let Some(nx) = dn.matches(hay, at) {
                        next.push(nx);
                    }
                }
                _ => {}
            }
        }
        if at == hay.len() || next.is_empty() {
            return false;
        }
        core::mem::swap(&mut curr, &mut next);
    }
    false
}

/// Caller/context-owned LRU cache of compiled [`CompiledRegex`] automata (default 100 entries).
pub struct RegexCache {
    entries: Vec<(String, RegexOptions, Arc<CompiledRegex>, u64)>,
    capacity: usize,
    tick: u64,
    hits: u64,
    misses: u64,
}

impl RegexCache {
    /// Creates an LRU cache holding up to `capacity` compiled regexes (clamped to `>= 1`).
    #[must_use]
    pub fn new(capacity: usize) -> Self {
        let cap = capacity.max(1);
        Self {
            entries: Vec::with_capacity(cap.min(DEFAULT_REGEX_CACHE_CAPACITY)),
            capacity: cap,
            tick: 0,
            hits: 0,
            misses: 0,
        }
    }

    /// Returns a cached [`Arc<CompiledRegex>`] or compiles, inserts (evicting LRU when full), and returns it.
    pub fn get_or_compile(
        &mut self,
        pat: &str,
        opts: &RegexOptions,
    ) -> Result<Arc<CompiledRegex>, RegexError> {
        self.tick = self.tick.wrapping_add(1);
        for (p, o, v, last) in &mut self.entries {
            if o == opts && p == pat {
                (*last, self.hits) = (self.tick, self.hits + 1);
                return Ok(Arc::clone(v));
            }
        }
        self.misses += 1;
        let val = Arc::new(CompiledRegex::compile(pat, opts)?);
        let ent = (pat.to_string(), *opts, Arc::clone(&val), self.tick);
        if self.entries.len() < self.capacity {
            self.entries.push(ent);
        } else if let Some((idx, _)) = self.entries.iter().enumerate().min_by_key(|(_, e)| e.3) {
            self.entries[idx] = ent;
        }
        Ok(val)
    }

    /// Returns the number of cached entries currently stored.
    #[must_use]
    pub fn len(&self) -> usize {
        self.entries.len()
    }
    /// Returns `true` if no entries are cached.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
    /// Returns total cache hits recorded.
    #[must_use]
    pub const fn hits(&self) -> u64 {
        self.hits
    }
    /// Returns total cache misses recorded.
    #[must_use]
    pub const fn misses(&self) -> u64 {
        self.misses
    }
}

impl Default for RegexCache {
    fn default() -> Self {
        Self::new(DEFAULT_REGEX_CACHE_CAPACITY)
    }
}

fn parse_iregexp_inner(pattern: &str, enforce_quant_cap: bool) -> Result<String, RegexError> {
    crate::engine::iregexp_syntax::parse_iregexp(pattern, enforce_quant_cap).map_err(|e| match e {
        crate::engine::iregexp_syntax::IRegexpSyntaxError::Invalid(pos, msg) => {
            RegexError::InvalidIRegexp(pos, msg)
        }
        crate::engine::iregexp_syntax::IRegexpSyntaxError::QuantLimit => {
            RegexError::CompileLimit(String::from("quantifier exceeds expansion cap"))
        }
    })
}

/// Validates `pattern` against RFC 9485 I-Regexp ABNF and translates it to `regex-automata` syntax.
pub(crate) fn validate_and_translate_iregexp(pattern: &str) -> Result<String, RegexError> {
    parse_iregexp_inner(pattern, true)
}

/// Returns `true` iff `pattern` conforms strictly to RFC 9485 I-Regexp.
#[must_use]
pub fn is_valid_iregexp(pattern: &str) -> bool {
    parse_iregexp_inner(pattern, false).is_ok()
}

/// Validates an RFC 9485 I-Regexp and compiles it onto a Unicode-enabled [`CompiledRegex`].
pub fn compile_iregexp(pattern: &str) -> Result<CompiledRegex, RegexError> {
    let body = validate_and_translate_iregexp(pattern)?;
    let anchored = alloc::format!(r"\A(?:{body})\z");
    CompiledRegex::compile_inner(
        &anchored,
        &RegexOptions {
            unicode: true,
            ..RegexOptions::default()
        },
        true,
        false,
    )
}

/// Shared regex replacement template expansion (`$1`, `$12`, `$$`, optional `${name}` and `\1`/`\\`).
#[allow(clippy::too_many_arguments)]
pub(crate) fn expand_replacement_template<'a, E>(
    repl: &str,
    allow_backslash: bool,
    allow_named: bool,
    group_len: usize,
    mut resolve_index: impl FnMut(usize) -> Option<&'a str>,
    mut resolve_name: impl FnMut(&str) -> Option<&'a str>,
    mut emit: impl FnMut(&str) -> Result<(), E>,
) -> Result<(), E> {
    let rb = repl.as_bytes();
    let mut i = 0usize;
    while i < rb.len() {
        let b = rb[i];
        let is_esc = b == b'$' || (allow_backslash && b == b'\\');
        if is_esc && i + 1 < rb.len() {
            let next = rb[i + 1];
            if next == b {
                emit(&repl[i..i + 1])?;
                i += 2;
                continue;
            }
            if allow_named
                && b == b'$'
                && next == b'{'
                && let Some(rel) = repl[i + 2..].find('}')
            {
                if let Some(piece) = resolve_name(&repl[i + 2..i + 2 + rel]) {
                    emit(piece)?;
                }
                i += 3 + rel;
                continue;
            }
            if next.is_ascii_digit() {
                let mut g = (next - b'0') as usize;
                let mut next_i = i + 2;
                if next_i < rb.len() && rb[next_i].is_ascii_digit() {
                    let cand = g * 10 + (rb[next_i] - b'0') as usize;
                    if cand < group_len {
                        g = cand;
                        next_i += 1;
                    }
                }
                if let Some(piece) = resolve_index(g) {
                    emit(piece)?;
                }
                i = next_i;
                continue;
            }
        }
        let step = repl[i..].chars().next().map_or(1, char::len_utf8);
        emit(&repl[i..i + step])?;
        i += step;
    }
    Ok(())
}

/// Advances cursor after a regex replacement match `(start, end)`, emitting the skipped UTF-8
/// scalar when a global zero-length match occurs and returning `None` when scanning should stop.
pub(crate) fn step_after_replace_match<E>(
    hay: &str,
    start: usize,
    end: usize,
    global: bool,
    mut emit: impl FnMut(&str) -> Result<(), E>,
) -> Result<(usize, Option<usize>), E> {
    if !global {
        return Ok((end, None));
    }
    if start == end {
        if end >= hay.len() {
            return Ok((hay.len(), None));
        }
        let next = end + hay[end..].chars().next().map_or(1, char::len_utf8);
        emit(&hay[end..next])?;
        Ok((next, Some(next)))
    } else {
        Ok((end, Some(end)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn count_lines_via_for_each(re: &CompiledRegex, buf: &[u8], sc: &mut RegexScratch) -> usize {
        let mut count = 0usize;
        let _ = re.for_each_matching_line::<core::convert::Infallible>(buf, sc, |_| {
            count += 1;
            Ok(())
        });
        count
    }

    fn line_by_line_count(re: &CompiledRegex, buf: &[u8]) -> usize {
        let mut sc = re.new_scratch();
        let (mut cnt, mut p) = (0usize, 0usize);
        while p < buf.len() {
            let nl = memchr::memchr(b'\n', &buf[p..]).map_or(buf.len(), |r| p + r);
            if re.is_match(&buf[p..nl], &mut sc) {
                cnt += 1;
            }
            p = (nl + 1).min(buf.len());
        }
        cnt
    }

    #[test]
    fn for_each_matching_line_matches_line_by_line_is_match_all_edge_cases() {
        let corpora: &[&[u8]] = &[
            b"",
            b"\n",
            b"\n\n",
            b"foo",
            b"foo\n",
            b"foo\r\nbar\r\nfoo\r\n",
            b"alpha\n\"GET /api/v2/checkout/42 HTTP/1.1\" 502 \n\"POST /api/v2/checkout/7 HTTP/1.1\" 200 \n\"PUT /api/v2/checkout/9 HTTP/1.1\" 504 ",
            b"abc\ndef\r\n\n12345\nERROR-1\nerror-2\nab?cdef\nacdef\nabcdef\n",
        ];
        let specs: &[(&str, RegexOptions)] = &[
            (
                r#""[A-Z]+ /api/v2/checkout/[0-9]+ HTTP/1\.1" 50[0234] "#,
                RegexOptions::default(),
            ),
            (r"^$", RegexOptions::default()),
            (r"a*", RegexOptions::default()),
            (r"foo$", RegexOptions::default()),
            (r"foo\r?$", RegexOptions::default()),
            (r"foo|bar", RegexOptions::default()),
            (r"ab?cdef", RegexOptions::default()),
            (r"a{0,2}cdef", RegexOptions::default()),
            (r"[0-9]{3}", RegexOptions::default()),
            (
                r"error-[0-9]",
                RegexOptions {
                    case_insensitive: true,
                    ..RegexOptions::default()
                },
            ),
            (r"(?i)error-[0-9]", RegexOptions::default()),
            (r"foo\x20bar", RegexOptions::default()),
            (r"\x41bc", RegexOptions::default()),
            (r"\u0041bc", RegexOptions::default()),
            (r"\U00000041bc", RegexOptions::default()),
            (
                r"\pLabc",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
            ),
            (
                r"\PNabc",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
            ),
            (r"(?i)foo\x20bar", RegexOptions::default()),
            (r"(?i)foo(?-i)bar", RegexOptions::default()),
        ];
        let active_specs = if cfg!(miri) { &specs[1..3] } else { specs };
        let active_corpora = if cfg!(miri) { &corpora[..4] } else { corpora };
        for (pat, opts) in active_specs {
            if cfg!(miri) && opts.unicode {
                continue;
            }
            let re = CompiledRegex::compile(pat, opts).unwrap();
            let mut sc = re.new_scratch();
            for &buf in active_corpora {
                let got = count_lines_via_for_each(&re, buf, &mut sc);
                let want = line_by_line_count(&re, buf);
                assert_eq!(got, want, "parity mismatch for pat={pat:?}, buf={buf:?}");
            }
        }
    }

    #[test]
    fn for_each_matching_line_escapes_and_case_insensitivity() {
        let cases: &[(&str, RegexOptions, &[u8], usize)] = &[
            (
                r"foo\x20bar",
                RegexOptions::default(),
                b"foo bar\nfoo20bar\n",
                1,
            ),
            (r"\x41bc", RegexOptions::default(), b"Abc\n41bc\n", 1),
            (r"\u0041bc", RegexOptions::default(), b"Abc\n0041bc\n", 1),
            (
                r"\U00000041bc",
                RegexOptions::default(),
                b"Abc\n00000041bc\n",
                1,
            ),
            (
                r"\pLabc",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                b"xabc\n1abc\nLabc\n",
                2,
            ),
            (
                r"\PNabc",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                b"xabc\n1abc\nNabc\n",
                2,
            ),
            (
                r"(?i)foo\x20bar",
                RegexOptions::default(),
                b"FOO BAR\nfoo bar\nfoo20bar\n",
                2,
            ),
            (
                r"foo\x20bar",
                RegexOptions {
                    case_insensitive: true,
                    ..RegexOptions::default()
                },
                b"FOO BAR\nFoo Bar\n",
                2,
            ),
            (
                r"(?i)foo(?-i)bar",
                RegexOptions::default(),
                b"FOObar\nFOOBAR\nfoobar\n",
                2,
            ),
        ];
        let active_cases = if cfg!(miri) { &cases[..2] } else { cases };
        for (pat, opts, buf, want) in active_cases {
            if cfg!(miri) && opts.unicode {
                continue;
            }
            let re = CompiledRegex::compile(pat, opts).unwrap();
            let mut sc = re.new_scratch();
            let got = count_lines_via_for_each(&re, buf, &mut sc);
            assert_eq!(got, *want, "count mismatch for pat={pat:?}");
            assert_eq!(got, line_by_line_count(&re, buf));
        }
    }

    #[test]
    fn new_scratch_is_lazy_on_line_scan() {
        let opts = RegexOptions {
            dense_dfa_limit: 64,
            ..RegexOptions::default()
        };
        let re = CompiledRegex::compile(r"([a-z]+)-([0-9]{2,4})-(foo|bar)", &opts).unwrap();
        let mut sc = re.new_scratch();
        assert!(sc.fwd_hybrid.0.is_none());
        assert!(sc.rev_hybrid.0.is_none());
        assert!(sc.onepass.0.is_none());
        assert!(sc.pikevm.0.is_none());
        assert_eq!(
            count_lines_via_for_each(&re, b"abc-123-foo\nzzz\n", &mut sc),
            1
        );
        assert!(sc.rev_hybrid.0.is_none());
        assert!(sc.onepass.0.is_none());
    }

    #[test]
    fn read_at_line_chunk_handles_concurrent_truncation_without_panic() {
        struct TruncatedReadAt {
            reported_len: u64,
            actual: Vec<u8>,
        }
        impl ReadAt for TruncatedReadAt {
            fn len(&self) -> u64 {
                self.reported_len
            }
            fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize, IoError> {
                let off = usize::try_from(offset).unwrap_or(self.actual.len());
                if off >= self.actual.len() || buf.is_empty() {
                    return Ok(0);
                }
                let n = (self.actual.len() - off).min(buf.len());
                buf[..n].copy_from_slice(&self.actual[off..off + n]);
                Ok(n)
            }
            fn read_exact_at(&self, _offset: u64, _buf: &mut [u8]) -> Result<(), IoError> {
                Err(IoError::UnexpectedEof)
            }
        }

        // Case 1: 0-byte read when start > 0 (previously panicked on &buf[1..0]).
        let mut buf = Vec::new();
        let zero = TruncatedReadAt {
            reported_len: 1000,
            actual: Vec::new(),
        };
        assert_eq!(
            CompiledRegex::read_at_line_chunk(&zero, 500, 1000, &mut buf).unwrap(),
            None
        );
        // Case 2: 1-byte read at read_base = start - 1.
        let one_nl = TruncatedReadAt {
            reported_len: 1000,
            actual: alloc::vec![b'\n'; 500],
        };
        assert_eq!(
            CompiledRegex::read_at_line_chunk(&one_nl, 500, 1000, &mut buf).unwrap(),
            None
        );
        // Case 3: partial read shorter than chunk window [501, 800) with newline inside.
        let mut partial_data = alloc::vec![b'a'; 500];
        partial_data.extend_from_slice(b"\nhello\nrest");
        let partial = TruncatedReadAt {
            reported_len: 2000,
            actual: partial_data,
        };
        assert_eq!(
            CompiledRegex::read_at_line_chunk(&partial, 501, 800, &mut buf).unwrap(),
            Some(&b"hello\nrest"[..])
        );
    }

    #[test]
    fn compile_match_only_and_for_each_matching_line_raw_parity() {
        let naive_raw = |re: &CompiledRegex, buf: &[u8]| -> Vec<Vec<u8>> {
            let mut sc = re.new_scratch();
            let mut out = Vec::new();
            let mut pos = 0usize;
            while pos < buf.len() {
                let nl = memchr::memchr(b'\n', &buf[pos..]).map_or(buf.len(), |r| pos + r);
                let raw = &buf[pos..nl];
                let trimmed = raw.strip_suffix(b"\r").unwrap_or(raw);
                let lossy = String::from_utf8_lossy(trimmed);
                if re.is_match(lossy.as_bytes(), &mut sc) {
                    out.push(lossy.as_bytes().to_vec());
                }
                if nl == buf.len() {
                    break;
                }
                pos = nl + 1;
            }
            out
        };

        let corpora: &[&[u8]] = &[
            b"",
            b"\n\r\n",
            b"status=200\nstatus=502\r\nstatus=504",
            b"bad\xFFline\nstatus=500\xFFtail\r\n\xFFstatus=503\nplain\xC0\xAF\n",
            b"foo\r\nbar\r\nfoo\rbar\r\n\r\r\n",
            b"a\xFF\na\xEF\xBF\xBD\nok\n",
            b"status=5xx status=502\r\n",
        ];
        let specs: &[(&str, RegexOptions, bool)] = &[
            (
                r"status=5[0-9]{2}",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                true,
            ),
            (
                r"foo$",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                true,
            ),
            (
                r"^status=50[0-9]",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                true,
            ),
            (
                r"\u{FFFD}",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                false,
            ),
            (
                r"a\u{FFFD}",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                false,
            ),
            (
                r"^$",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                false,
            ),
            (
                r"foo\rbar",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                true,
            ),
            (
                r"status=5[0-9]{2}.*",
                RegexOptions {
                    unicode: true,
                    ..RegexOptions::default()
                },
                true,
            ),
        ];

        for &(pat, opts, expect_ascii_pre) in specs {
            if cfg!(miri) && opts.unicode {
                continue;
            }
            let re = CompiledRegex::compile_match_only(pat, &opts).unwrap();
            assert!(re.onepass.is_none());
            assert!(re.rev.is_none());
            if cfg!(feature = "std") {
                assert_eq!(
                    re.pre_is_ascii, expect_ascii_pre,
                    "unexpected pre_is_ascii for {pat:?}"
                );
            } else if !expect_ascii_pre {
                assert!(!re.pre_is_ascii, "unexpected pre_is_ascii for {pat:?}");
            }
            let mut sc = re.new_scratch();
            for &buf in corpora {
                let mut got = Vec::new();
                re.for_each_matching_line_raw::<core::convert::Infallible>(buf, &mut sc, |l| {
                    got.push(l.to_vec());
                    Ok(())
                })
                .unwrap();
                let want = naive_raw(&re, buf);
                assert_eq!(got, want, "raw parity mismatch for pat={pat:?} buf={buf:?}");
            }
        }
    }
}
