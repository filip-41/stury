//! Cut-bounded LPEG bytecode VM with fixed 256 KiB sliding-window Packrat cache, 2-phase
//! cut-reset diagnostic replay, L1 16-byte `CapSlot` tape, and `VectorBatch` + `TreeTape` sinks.

#![forbid(unsafe_code)]

use alloc::boxed::Box;
use alloc::format;
use alloc::string::{String, ToString};
use alloc::sync::Arc;
use alloc::vec;
use alloc::vec::Vec;
use core::fmt;
use core::sync::atomic::{AtomicUsize, Ordering};

use crate::host::CancelToken;
use crate::ir::auto::{
    CharClass, CoerceKind, ConstVal, MAX_MEMO_SLOTS, PegInstr, PegProgram, UNNAMED_FIELD,
};
use crate::model::columnar::MorselSource;
use crate::model::columnar::parse_num::{
    parse_bool_word, parse_date32_ymd, parse_f64_fast, parse_i64_fast, parse_timestamp64_iso8601,
};
use crate::model::columnar::{
    BATCH_SIZE, BufferBacking, ColumnData, ColumnVector, LogicalType, StringView, TimeUnit,
    VectorBatch,
};
use crate::model::{
    DemandSink, Node, NodeIdx, NodeKind, NodeRole, SinkAction, SourceError, SourceErrorKind,
    TapeSink, TreeTape, node_flags,
};

use super::regex::{CompiledRegex, RegexError, RegexOptions, RegexScratch};

/// Sliding-window byte width of the fixed-size Packrat ring cache (`W = 4096`).
pub(crate) const PACKRAT_WINDOW_BYTES: usize = 4096;
/// Maximum memoized nonterminals per position in the Packrat ring cache (`8`).
pub(crate) const PACKRAT_SLOTS_PER_POS: usize = MAX_MEMO_SLOTS;
/// Exact fixed byte ceiling of the Packrat sliding-window table (`4096 * 8 * 8 B = 256 KiB`).
pub const PACKRAT_TABLE_BYTES: usize = PACKRAT_WINDOW_BYTES * PACKRAT_SLOTS_PER_POS * 8;
/// Default VM instruction step budget per parse call.
pub(crate) const DEFAULT_MAX_STEPS: u64 = 10_000_000;
/// Default maximum call-stack depth.
pub(crate) const DEFAULT_MAX_DEPTH: usize = 4096;
/// Default maximum capture events per match.
pub(crate) const DEFAULT_MAX_CAPTURES: usize = 1_048_576;

const PACKRAT_CELLS: usize = PACKRAT_WINDOW_BYTES * PACKRAT_SLOTS_PER_POS;

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct MemoCell(u32, i32);
const _: () =
    assert!(core::mem::size_of::<MemoCell>() == 8 && PACKRAT_CELLS * 8 == PACKRAT_TABLE_BYTES);

/// Kind of event recorded in the L1 speculative [`CapSlot`] tape.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum CapEventKind {
    /// Named or unnamed scalar/typed capture (`lo..hi`, `payload = field_idx`).
    Capture = 0,
    /// Structured object open (`{ ... }`).
    OpenObj = 1,
    /// Structured array open (`@[ ... ]`).
    OpenArr = 2,
    /// Closes the innermost open object or array.
    CloseContainer = 3,
    /// Emits a constant field (`lo = byte_pos`, `hi = field_idx`, `payload = const_id`).
    Const = 4,
}

/// L1 speculative 16-byte capture event slot rolled back in O(1) on backtrack.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C)]
pub struct CapSlot {
    /// Inclusive start byte offset in input.
    pub lo: u32,
    /// Exclusive end byte offset in input (or `field_idx` for [`CapEventKind::Const`]).
    pub hi: u32,
    /// Field index (for `Capture`) or constant ID (for `Const`).
    pub payload: u32,
    /// [`CapEventKind`] discriminant.
    pub kind: u8,
    /// [`CoerceKind`] discriminant.
    pub coerce: u8,
    /// Reserved alignment padding.
    pub _pad: u16,
}
const _: () = assert!(core::mem::size_of::<CapSlot>() == 16);

impl CapSlot {
    const fn new(lo: u32, hi: u32, payload: u32, kind: CapEventKind, coerce: u8) -> Self {
        Self {
            lo,
            hi,
            payload,
            kind: kind as u8,
            coerce,
            _pad: 0,
        }
    }
}

/// Execution resource limits for [`PegEngine`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PegLimits {
    /// Maximum VM instruction steps (`0` = `DEFAULT_MAX_STEPS`).
    pub max_steps: u64,
    /// Maximum rule call-stack depth (`0` = `DEFAULT_MAX_DEPTH`).
    pub max_depth: usize,
    /// Maximum capture slots (`0` = `DEFAULT_MAX_CAPTURES`).
    pub max_captures: usize,
}
impl Default for PegLimits {
    fn default() -> Self {
        Self::DEFAULT
    }
}
impl PegLimits {
    const DEFAULT: Self = Self {
        max_steps: DEFAULT_MAX_STEPS,
        max_depth: DEFAULT_MAX_DEPTH,
        max_captures: DEFAULT_MAX_CAPTURES,
    };
    const fn resolved(self) -> Self {
        let d = Self::DEFAULT;
        Self {
            max_steps: if self.max_steps == 0 {
                d.max_steps
            } else {
                self.max_steps
            },
            max_depth: if self.max_depth == 0 {
                d.max_depth
            } else {
                self.max_depth
            },
            max_captures: if self.max_captures == 0 {
                d.max_captures
            } else {
                self.max_captures
            },
        }
    }
}

/// Terminal execution status of a `~peg` VM run.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PegStatus {
    /// Pattern matched cleanly.
    Ok,
    /// Input did not match the grammar.
    NoMatch,
    /// Step budget exceeded.
    StepsLimit,
    /// Call-stack depth budget exceeded.
    DepthLimit,
    /// Capture event budget exceeded.
    CapturesLimit,
    /// Unknown rule index requested.
    InvalidRule,
}

/// 1-based line/column source location paired with exact byte offset and length.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SourceLoc {
    /// Zero-based byte offset in the input buffer.
    pub offset: usize,
    /// Byte length of the span.
    pub len: usize,
    /// 1-based line number.
    pub line: usize,
    /// 1-based UTF-8 codepoint column number.
    pub col: usize,
}

/// Detailed diagnostic returned by Phase-2 cut-reset failure replay.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PegFailure {
    /// Zero-based farthest byte offset reached after the last committed cut.
    pub offset: usize,
    /// 1-based line number at `offset`.
    pub line: usize,
    /// 1-based UTF-8 codepoint column at `offset`.
    pub col: usize,
    /// Name of the active rule at `offset`.
    pub rule: String,
    /// Expected terminals attempted at `offset`.
    pub expected: Vec<String>,
}
impl fmt::Display for PegFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "PEG failure in '{}' at byte {} (line {}, col {})",
            self.rule, self.offset, self.line, self.col
        )?;
        if !self.expected.is_empty() {
            write!(f, ": expected {}", self.expected.join(" or "))?;
        }
        Ok(())
    }
}

/// Error returned by [`PegEngine`] execution or construction.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum PegError {
    /// Embedded anchored regex failed to compile.
    Regex(RegexError),
    /// Grammar failed to match input (with Phase-2 diagnostic replay).
    NoMatch(PegFailure),
    /// VM hit step, depth, or capture resource cap.
    LimitExceeded(PegStatus),
    /// Requested rule name or index does not exist.
    InvalidRule,
    /// Tape construction failed.
    Tape(&'static str),
}
impl fmt::Display for PegError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Regex(e) => fmt::Display::fmt(e, f),
            Self::NoMatch(fail) => fmt::Display::fmt(fail, f),
            Self::LimitExceeded(st) => write!(
                f,
                "PEG resource limit exceeded ({})",
                match st {
                    PegStatus::StepsLimit => "step budget",
                    PegStatus::DepthLimit => "call-stack depth",
                    PegStatus::CapturesLimit => "capture limit",
                    PegStatus::NoMatch => "no match",
                    PegStatus::InvalidRule => "unknown rule",
                    PegStatus::Ok => "ok",
                }
            ),
            Self::InvalidRule => f.write_str("unknown PEG rule"),
            Self::Tape(m) => write!(f, "PEG tape error: {m}"),
        }
    }
}
impl core::error::Error for PegError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Regex(e) => Some(e),
            _ => None,
        }
    }
}
impl From<RegexError> for PegError {
    fn from(e: RegexError) -> Self {
        Self::Regex(e)
    }
}

/// Result of a successful `~peg` match.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PegMatch {
    /// Exclusive end byte offset consumed by the match.
    pub end_pos: usize,
    /// VM steps executed.
    pub steps_used: u64,
}

/// Result of [`PegEngine::parse_to_tape`]: zero-copy [`TreeTape`] plus 1:1 per-node byte spans.
#[derive(Debug, Clone)]
pub struct PegTapeResult<'src> {
    /// Structured preorder tape borrowing `src`.
    pub tape: TreeTape<'src>,
    /// Per-node `(lo, hi)` byte spans in `src` (1:1 aligned with `tape.nodes()`).
    pub spans: Vec<(u32, u32)>,
    /// Exclusive end byte offset consumed by the match.
    pub end_pos: usize,
}
impl PegTapeResult<'_> {
    /// Returns the exact [`SourceLoc`] (`offset`, `len`, 1-based `line`, `col`) of `node_idx`.
    #[must_use]
    pub fn loc(&self, node_idx: NodeIdx) -> Option<SourceLoc> {
        let &(lo, hi) = self.spans.get(node_idx as usize)?;
        let (offset, len) = (lo as usize, (hi as usize).saturating_sub(lo as usize));
        let (line, col) = offset_to_line_col(self.tape.src(), offset);
        Some(SourceLoc {
            offset,
            len,
            line,
            col,
        })
    }
}

#[derive(Clone, Copy)]
struct CallFrame(u32, u32, u16, Option<u8>, bool);
const CHOICE_CUT: u8 = 0x80;
const CHOICE_PRED_MASK: u8 = 0x03;
#[derive(Clone, Copy)]
struct ChoiceFrame(u32, u32, u32, u32, u32, u16, u16, u8);
#[derive(Clone, Copy, PartialEq, Eq)]
enum CapMode {
    Emit,
    Validate,
    Container,
    Noop,
}
#[derive(Clone, Copy)]
struct OpenCap(u32, CapMode, CoerceKind);

#[derive(Clone, Copy, Default)]
enum ParsedCapVal {
    #[default]
    None,
    Int(i64),
    Float(f64),
    Bool(bool),
    Date(i32),
    Timestamp(i64),
}

const INLINE_COERCED_CAP: usize = 16;

/// Reusable caller-owned execution scratch for [`PegEngine`] (zero global state).
#[derive(Default)]
pub struct PegScratch {
    calls: Vec<CallFrame>,
    choices: Vec<ChoiceFrame>,
    caps: Vec<CapSlot>,
    cap_ends: Vec<u32>,
    coerced_vals: [(u32, ParsedCapVal); INLINE_COERCED_CAP],
    coerced_len: u8,
    open_caps: Vec<OpenCap>,
    memo: Vec<MemoCell>,
    memo_epoch: u16,
    regex_scratch: RegexScratch,
    batch_seen: Vec<Option<usize>>,
    batch_full_buf: Vec<Option<u32>>,
    lin_spans: [(u32, u32); MAX_LINEAR_FIELDS],
    lin_parsed: [ParsedCapVal; MAX_LINEAR_FIELDS],
    lin_lits: [u32; MAX_LINEAR_FIELDS],
}

impl PegScratch {
    /// Creates an empty reusable [`PegScratch`].
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }
    /// Returns the committed 16-byte [`CapSlot`] slice produced by the most recent match.
    #[must_use]
    pub fn captures(&self) -> &[CapSlot] {
        &self.caps
    }
    /// Returns the current allocated byte size of the Packrat ring table (`0` or `262_144`).
    #[must_use]
    pub fn packrat_allocated_bytes(&self) -> usize {
        self.memo.len() * 8
    }

    fn reset(&mut self, use_memo: bool) {
        self.calls.clear();
        self.choices.clear();
        self.caps.clear();
        self.cap_ends.clear();
        self.coerced_len = 0;
        self.open_caps.clear();
        if !use_memo {
            return;
        }
        if self.memo.is_empty() {
            (self.memo, self.memo_epoch) = (vec![MemoCell::default(); PACKRAT_CELLS], 1);
        } else {
            self.memo_epoch = self.memo_epoch.wrapping_add(1) & 0x0FFF;
            if self.memo_epoch == 0 {
                self.memo.fill(MemoCell::default());
                self.memo_epoch = 1;
            }
        }
    }
    #[inline(always)]
    fn memo_tag(&self, pos: usize) -> Option<u32> {
        (!self.memo.is_empty() && pos <= i32::MAX as usize)
            .then_some((((pos >> 12) as u32) << 12) | u32::from(self.memo_epoch))
    }
    #[inline(always)]
    fn memo_get(&self, pos: usize, slot: u8) -> Option<i32> {
        let c = self.memo[((pos & 4095) << 3) | (slot as usize)];
        (c.0 == self.memo_tag(pos)?).then_some(c.1)
    }
    #[inline(always)]
    fn memo_put(&mut self, pos: usize, slot: u8, end_pos: i32) {
        if let Some(tag) = self.memo_tag(pos) {
            self.memo[((pos & 4095) << 3) | (slot as usize)] = MemoCell(tag, end_pos);
        }
    }
    #[inline(always)]
    fn record_lit(&mut self, slot: u8, pos: usize) {
        if slot != u8::MAX {
            self.lin_lits[slot as usize] = pos as u32;
        }
    }
    fn cached_coercion(&self, ci: usize, coerce: u8) -> ParsedCapVal {
        if !(CoerceKind::Int as u8..=CoerceKind::Timestamp as u8).contains(&coerce) {
            return ParsedCapVal::None;
        }
        self.coerced_vals[..self.coerced_len as usize]
            .iter()
            .rev()
            .find_map(|&(idx, v)| (idx == ci as u32).then_some(v))
            .unwrap_or(ParsedCapVal::None)
    }
    fn open_slot(
        &mut self,
        lim: usize,
        emit: bool,
        s: CapSlot,
        mode: CapMode,
        c: CoerceKind,
    ) -> bool {
        let oc = if emit {
            if self.caps.len() >= lim {
                return false;
            }
            self.caps.push(s);
            self.cap_ends.push(self.caps.len() as u32);
            OpenCap((self.caps.len() - 1) as u32, mode, c)
        } else if mode == CapMode::Emit && !matches!(c, CoerceKind::None | CoerceKind::Str) {
            OpenCap(s.lo, CapMode::Validate, c)
        } else {
            OpenCap(0, CapMode::Noop, CoerceKind::None)
        };
        self.open_caps.push(oc);
        true
    }
    fn pop_restore(
        &mut self,
        base: usize,
        pos: &mut usize,
        rule: &mut u16,
        sup: &mut u16,
    ) -> Option<ChoiceFrame> {
        if self.choices.len() <= base {
            return None;
        }
        let ch = self.choices.pop().unwrap();
        (*pos, *rule, *sup) = (ch.0 as usize, ch.6, ch.5);
        self.caps.truncate(ch.3 as usize);
        self.cap_ends.truncate(ch.3 as usize);
        while self.coerced_len > 0 && self.coerced_vals[self.coerced_len as usize - 1].0 >= ch.3 {
            self.coerced_len -= 1;
        }
        self.open_caps.truncate(ch.4 as usize);
        Some(ch)
    }
}

/// Precomputed 16-byte Shufti nibble lookup tables for an ASCII [`CharClass`].
#[derive(Debug, Clone, Copy)]
struct ShuftiLut {
    lo: [u8; 16],
    hi: [u8; 16],
    /// Optional single contiguous ASCII range `(lo, len)` (`b.wrapping_sub(lo) <= len`) for fast
    /// `< 16 B` tails (e.g. `[0-9]`, `[A-Z]`).
    range: Option<(u8, u8)>,
}

#[derive(Debug, Clone, Copy)]
enum ExecInstr {
    Raw(PegInstr),
    ShuftiSpan(u32, u8),
    SkipToBytes(u8, [u8; 3], u8, u32),
    SkipLoop(u8, [u8; 3], u32),
}

const MAX_LINEAR_FIELDS: usize = 32;

#[derive(Debug, Clone, Copy)]
enum LinearOp {
    Char(u8),
    Literal(u32, u32, u8),
    LitSmall([u8; 8], u8, u8),
    Lit8To16(u64, u64, u8, u8),
    ShuftiSpan(u32, u8),
    ShuftiSpanChar(u32, u8, u8),
    Skip(u8, [u8; 3], u8, u32),
    OpenCap,
    CloseCap(u16, CoerceKind),
    CapUint(u16, u8),
    CapShufti(u16, CoerceKind, u32, u8),
    CapSkip(u16, CoerceKind, u8, [u8; 3], u8, u32),
}

#[derive(Debug, Clone, Copy)]
enum LinearKeySrc {
    SrcLit {
        lit_slot: u8,
        sub_off: u32,
        len: u32,
        flags: u16,
    },
    Arena {
        off: u32,
        len: u32,
        flags: u16,
    },
}

#[derive(Debug, Clone, Copy)]
struct LinearFieldOut {
    field_idx: u16,
    coerce: CoerceKind,
    key: LinearKeySrc,
}

#[inline(always)]
fn match_lit_small(tail: &[u8], lit: &[u8; 8], len: usize) -> bool {
    if tail.len() < len {
        return false;
    }
    if len >= 4 {
        let a0 = u32::from_ne_bytes(tail[..4].try_into().unwrap());
        let b0 = u32::from_ne_bytes(lit[..4].try_into().unwrap());
        let a1 = u32::from_ne_bytes(tail[len - 4..len].try_into().unwrap());
        let b1 = u32::from_ne_bytes(lit[len - 4..len].try_into().unwrap());
        return (a0 ^ b0) | (a1 ^ b1) == 0;
    }
    if len >= 2 {
        let a0 = u16::from_ne_bytes(tail[..2].try_into().unwrap());
        let b0 = u16::from_ne_bytes(lit[..2].try_into().unwrap());
        let a1 = u16::from_ne_bytes(tail[len - 2..len].try_into().unwrap());
        let b1 = u16::from_ne_bytes(lit[len - 2..len].try_into().unwrap());
        return (a0 ^ b0) | (a1 ^ b1) == 0;
    }
    len == 0 || tail[0] == lit[0]
}

#[inline(always)]
fn match_lit_8_16(tail: &[u8], w0: u64, w1: u64, len: usize) -> bool {
    if tail.len() < len {
        return false;
    }
    let a0 = u64::from_ne_bytes(tail[..8].try_into().unwrap());
    let a1 = u64::from_ne_bytes(tail[len - 8..len].try_into().unwrap());
    (a0 ^ w0) | (a1 ^ w1) == 0
}

#[inline(always)]
fn scan_parse_uint(bytes: &[u8], min: usize) -> Option<(usize, i64)> {
    let mut i = 0usize;
    let mut val = 0u64;
    let len = bytes.len();
    while i < len {
        let d = bytes[i].wrapping_sub(b'0');
        if d > 9 {
            break;
        }
        if i < 18 {
            val = val * 10 + u64::from(d);
        }
        i += 1;
    }
    if i < min || i == 0 {
        return None;
    }
    let parsed = if i <= 18 {
        val as i64
    } else {
        parse_i64_fast(&bytes[..i])?
    };
    Some((i, parsed))
}

#[inline(always)]
fn memchr_small(n: u8, bs: [u8; 3], hay: &[u8]) -> Option<usize> {
    match n {
        1 => memchr::memchr(bs[0], hay),
        2 => memchr::memchr2(bs[0], bs[1], hay),
        _ => memchr::memchr3(bs[0], bs[1], bs[2], hay),
    }
}

/// Precompiled straight-line record plan bypassing VM stack/capture-slot overhead in tape and batch scans.
#[derive(Debug)]
struct LinearPlan {
    ops: Vec<LinearOp>,
    cap_order: Vec<LinearFieldOut>,
    key_arena: Vec<u8>,
    step_count: u64,
    cap_count: usize,
    depth_needed: usize,
    all_fields_present: bool,
}

impl LinearPlan {
    #[inline(always)]
    const fn fits(&self, lim: PegLimits) -> bool {
        self.step_count <= lim.max_steps
            && self.cap_count <= lim.max_captures
            && self.depth_needed <= lim.max_depth
    }
}

/// Immutable, thread-safe (`Send + Sync`) cut-bounded `~peg` execution engine.
#[derive(Debug)]
pub struct PegEngine {
    program: PegProgram,
    regexes: Vec<CompiledRegex>,
    shufti: Vec<ShuftiLut>,
    exec_insts: Vec<ExecInstr>,
    linear_plan: Option<LinearPlan>,
}

struct VmCfg {
    entry: u16,
    partial: bool,
    emit: bool,
    memo: bool,
    lim: PegLimits,
    base: (usize, usize),
}
struct VmOut(PegStatus, usize, usize, u16, u32, u64);
struct Replay {
    pos: usize,
    cuts: u32,
    exp: Vec<String>,
}
struct Tracker<'a> {
    far_pos: usize,
    far_rule: u16,
    cuts: u32,
    far_cuts: u32,
    steps: u64,
    rp: Option<&'a mut Replay>,
}

impl<'a> Tracker<'a> {
    fn new(pos: usize, rule: u16, rp: Option<&'a mut Replay>) -> Self {
        Self {
            far_pos: pos,
            far_rule: rule,
            cuts: 0,
            far_cuts: 0,
            steps: 0,
            rp,
        }
    }
    fn done(&self, st: PegStatus, end: usize) -> VmOut {
        VmOut(
            st,
            end,
            self.far_pos,
            self.far_rule,
            self.far_cuts,
            self.steps,
        )
    }
    fn fail_at(&mut self, sup: u16, pos: usize, rule: u16, label: impl FnOnce() -> String) {
        if sup > 0 {
            return;
        }
        if pos >= self.far_pos {
            (self.far_pos, self.far_rule, self.far_cuts) = (pos, rule, self.cuts);
        }
        if let Some(r) = self.rp.as_deref_mut()
            && pos == r.pos
            && self.cuts == r.cuts
            && r.exp.len() < 16
        {
            let t = label();
            if !r.exp.iter().any(|e| e == &t) {
                r.exp.push(t);
            }
        }
    }
}

type TapeStep<'src> = (<TapeSink<'src> as DemandSink>::Regs, SinkAction);

enum CoercedEmit {
    Typed(u64, u32, NodeKind),
    Span(NodeKind, u16),
}

#[inline(always)]
fn encode_coerced(c: CoerceKind, p: ParsedCapVal, sl: &[u8]) -> CoercedEmit {
    use CoercedEmit as E;
    use ParsedCapVal as P;
    const US_META: u32 = (TimeUnit::Microsecond as u32) << 16;
    match (c, p) {
        (CoerceKind::Int, P::Int(n)) => E::Typed(n as u64, 0, NodeKind::Int),
        (CoerceKind::Int, _) => E::Typed(0, 0, NodeKind::Int),
        (CoerceKind::Float, P::Float(f)) => E::Typed(f.to_bits(), 0, NodeKind::Float),
        (CoerceKind::Float, _) => E::Typed(0.0f64.to_bits(), 0, NodeKind::Float),
        (CoerceKind::Date, P::Date(d)) => E::Typed(i64::from(d) as u64, 0, NodeKind::Date32),
        (CoerceKind::Date, _) => E::Typed(0, 0, NodeKind::Date32),
        (CoerceKind::Timestamp, P::Timestamp(ts)) => {
            E::Typed(ts as u64, US_META, NodeKind::Timestamp64)
        }
        (CoerceKind::Timestamp, _) => E::Typed(0, US_META, NodeKind::Timestamp64),
        (CoerceKind::Bool, P::Bool(true)) => E::Span(NodeKind::True, 0),
        (CoerceKind::Bool, _) => E::Span(NodeKind::False, 0),
        (CoerceKind::Null, _) => E::Span(NodeKind::Null, 0),
        (CoerceKind::None | CoerceKind::Str, _) => E::Span(NodeKind::String, ascii_flag(sl)),
    }
}

struct TapeOut<'src> {
    sink: TapeSink<'src>,
    r: <TapeSink<'src> as DemandSink>::Regs,
    spans: Vec<(u32, u32)>,
}
impl<'src> TapeOut<'src> {
    fn new(inp: &'src [u8], cap: usize) -> Self {
        let mut sink = TapeSink::new(inp);
        let r = sink.init_regs();
        Self {
            sink,
            r,
            spans: Vec::with_capacity(cap),
        }
    }
    fn step(&mut self, out: TapeStep<'src>, sp: Option<(u32, u32)>) -> Result<(), PegError> {
        self.r = out.0;
        if out.1 != SinkAction::Continue {
            self.sink.finish_regs(self.r);
            return Err(PegError::Tape("sink aborted"));
        }
        if let Some(sp) = sp {
            self.spans.push(sp);
        }
        Ok(())
    }
    fn open(&mut self, pos: u32, hi: u32, nk: NodeKind) -> Result<(), PegError> {
        let o = self
            .sink
            .on_open(self.r, u64::from(pos), nk, NodeRole::Value);
        self.step(o, Some((pos, hi)))
    }
    fn close(&mut self, pos: u32, nk: NodeKind) -> Result<(), PegError> {
        let o = self.sink.on_close(self.r, u64::from(pos), nk);
        self.step(o, None)
    }
    fn bytes_node(&mut self, b: &[u8], role: NodeRole, sp: (u32, u32)) -> Result<(), PegError> {
        let o = self
            .sink
            .on_scalar_bytes(self.r, b, NodeKind::String, role, ascii_flag(b));
        self.step(o, Some(sp))
    }
    fn key(&mut self, kb: &[u8], sp: (u32, u32)) -> Result<(), PegError> {
        self.bytes_node(kb, NodeRole::Key, sp)
    }
    fn emit_typed(
        &mut self,
        payload: u64,
        meta: u32,
        nk: NodeKind,
        sp: (u32, u32),
    ) -> Result<(), PegError> {
        let o = self
            .sink
            .on_typed_scalar(self.r, payload, meta, nk, NodeRole::Value, 0);
        self.step(o, Some(sp))
    }
    fn emit_span(&mut self, lo: u32, hi: u32, nk: NodeKind, flags: u16) -> Result<(), PegError> {
        let o = self
            .sink
            .on_scalar(self.r, u64::from(lo), hi - lo, nk, NodeRole::Value, flags);
        self.step(o, Some((lo, hi)))
    }
    fn coerced(
        &mut self,
        inp: &'src [u8],
        lo: u32,
        hi: u32,
        c: CoerceKind,
    ) -> Result<(), PegError> {
        let sl = &inp[lo as usize..hi as usize];
        match encode_coerced(c, parse_coercion(sl, c).unwrap_or_default(), sl) {
            CoercedEmit::Typed(payload, meta, nk) => self.emit_typed(payload, meta, nk, (lo, hi)),
            CoercedEmit::Span(nk, flags) => self.emit_span(lo, hi, nk, flags),
        }
    }
    fn const_val(&mut self, cv: &ConstVal, pos: u32) -> Result<(), PegError> {
        let sp = (pos, pos);
        match cv {
            ConstVal::Int(n) => self.emit_typed(*n as u64, 0, NodeKind::Int, sp),
            ConstVal::Float(f) => self.emit_typed(f.to_bits(), 0, NodeKind::Float, sp),
            ConstVal::Str(s) => self.bytes_node(s.as_bytes(), NodeRole::Value, sp),
            ConstVal::Bool(b) => self.emit_span(
                pos,
                pos,
                if *b { NodeKind::True } else { NodeKind::False },
                0,
            ),
            ConstVal::Null => self.emit_span(pos, pos, NodeKind::Null, 0),
        }
    }
    fn finish(mut self, end_pos: usize) -> Result<PegTapeResult<'src>, PegError> {
        self.sink.finish_regs(self.r);
        let tape = self
            .sink
            .finish(end_pos as u64)
            .map_err(|_| PegError::Tape("finalize failed"))?;
        Ok(PegTapeResult {
            tape,
            spans: self.spans,
            end_pos,
        })
    }
}

impl PegEngine {
    /// Builds a [`PegEngine`] from a compiled [`PegProgram`], precompiling embedded anchored DFAs,
    /// Shufti nibble lookup tables for ASCII character classes, and `memchr` skip instructions.
    pub fn new(program: PegProgram) -> Result<Self, PegError> {
        let regexes = program
            .regexes
            .iter()
            .map(|s| CompiledRegex::compile(&s.pattern, &RegexOptions::from_spec(s)))
            .collect::<Result<Vec<_>, _>>()?;
        let shufti: Vec<ShuftiLut> = program.classes.iter().map(build_shufti_lut).collect();
        let exec_insts = compile_exec_insts(&program);
        let linear_plan = (!program.has_embeds())
            .then(|| compile_linear_plan(&program, &exec_insts))
            .flatten();
        Ok(Self {
            program,
            regexes,
            shufti,
            exec_insts,
            linear_plan,
        })
    }
    /// Returns the immutable compiled [`PegProgram`] backing this engine.
    #[inline]
    #[must_use]
    pub const fn program(&self) -> &PegProgram {
        &self.program
    }
    /// Returns `true` if `input` matches the entry rule in full with zero capture materialization.
    pub fn matches(&self, input: &[u8], sc: &mut PegScratch) -> bool {
        let def = PegLimits::default();
        if let Some(ref plan) = self.linear_plan
            && input.len() <= u32::MAX as usize
            && plan.fits(def)
        {
            return self.exec_linear_line(plan, input, false, sc).is_some();
        }
        self.run_rule(
            input,
            self.program.entry_rule,
            false,
            false,
            false,
            &def,
            sc,
        )
        .is_ok()
    }
    /// Runs the entry rule on `input`, returning [`PegMatch`] or [`PegError::NoMatch`] with Phase-2 diagnostics.
    pub fn parse(
        &self,
        input: &[u8],
        partial: bool,
        lim: &PegLimits,
        sc: &mut PegScratch,
    ) -> Result<PegMatch, PegError> {
        self.run_rule(input, self.program.entry_rule, partial, true, true, lim, sc)
    }
    /// Runs a specific rule (by name) on `input`.
    pub fn parse_with_rule(
        &self,
        input: &[u8],
        rule: &str,
        partial: bool,
        lim: &PegLimits,
        sc: &mut PegScratch,
    ) -> Result<PegMatch, PegError> {
        let rid = self.program.find_rule(rule).ok_or(PegError::InvalidRule)?;
        self.run_rule(input, rid, partial, true, true, lim, sc)
    }
    /// Executes the grammar on `input` and flushes captures into a zero-copy [`TreeTape`] with `loc()` spans.
    pub fn parse_to_tape<'src>(
        &self,
        input: &'src [u8],
        partial: bool,
        lim: &PegLimits,
        sc: &mut PegScratch,
    ) -> Result<PegTapeResult<'src>, PegError> {
        if let Some(ref plan) = self.linear_plan
            && plan.fits(lim.resolved())
            && let Some(res) = self.exec_linear_to_tape(plan, input, partial, sc)
        {
            return Ok(res);
        }
        let m = self.parse(input, partial, lim, sc)?;
        self.caps_to_tape(input, m.end_pos, &sc.caps, &sc.cap_ends)
    }
    /// Executes a specific grammar rule (by name) on `input` and flushes captures into a
    /// zero-copy [`TreeTape`] with `loc()` spans.
    pub fn parse_to_tape_with_rule<'src>(
        &self,
        input: &'src [u8],
        rule: &str,
        partial: bool,
        lim: &PegLimits,
        sc: &mut PegScratch,
    ) -> Result<PegTapeResult<'src>, PegError> {
        let rid = self.program.find_rule(rule).ok_or(PegError::InvalidRule)?;
        if rid == self.program.entry_rule {
            return self.parse_to_tape(input, partial, lim, sc);
        }
        let m = self.run_rule(input, rid, partial, true, true, lim, sc)?;
        self.caps_to_tape(input, m.end_pos, &sc.caps, &sc.cap_ends)
    }
    /// Parses newline-delimited records in `input` directly into typed columnar [`VectorBatch`]es.
    pub fn parse_lines_to_batches<'src>(
        &self,
        input: &'src [u8],
        opts: &PegBatchOptions,
        sc: &mut PegScratch,
    ) -> Result<Vec<VectorBatch<'src>>, PegError> {
        let (bsz, schema) = (
            opts.batch_size.clamp(1, BATCH_SIZE),
            self.batch_schema(opts.include_loc),
        );
        let (mut out, mut cur, mut seq) = (Vec::new(), LineCursor::new(0, input.len(), 1), 0u64);
        while cur.pos < cur.end {
            let mut b = VectorBatch::new_with_schema(&schema, bsz);
            self.fill_lines_batch(
                input,
                &mut cur,
                bsz,
                opts,
                sc,
                &mut b,
                &crate::host::NeverCancel,
            )
            .map_err(|e| match e {
                ScanErr::Peg(p) => p,
                ScanErr::Cancel => PegError::LimitExceeded(PegStatus::StepsLimit),
            })?;
            if b.raw_len > 0 {
                (b.batch_seq, seq) = (seq, seq + 1);
                out.push(b);
            }
        }
        Ok(out)
    }
    /// Returns the columnar output schema for [`Self::parse_lines_to_batches`] / [`PegBatchSource`].
    #[must_use]
    pub fn batch_schema(&self, include_loc: bool) -> Vec<LogicalType> {
        let mut s = self.program.schema();
        if include_loc {
            s.push(loc_struct_type());
        }
        s
    }

    #[allow(clippy::too_many_arguments)]
    fn run_rule(
        &self,
        inp: &[u8],
        rid: u16,
        partial: bool,
        emit: bool,
        diagnose: bool,
        lim: &PegLimits,
        sc: &mut PegScratch,
    ) -> Result<PegMatch, PegError> {
        if (rid as usize) >= self.program.rules.len() {
            return Err(PegError::InvalidRule);
        }
        let p1 = self.vm_exec(inp, rid, partial, emit, lim, sc, None);
        match p1.0 {
            PegStatus::Ok => Ok(PegMatch {
                end_pos: p1.1,
                steps_used: p1.5,
            }),
            PegStatus::NoMatch => {
                let mut fail = PegFailure {
                    offset: p1.2,
                    line: 0,
                    col: 0,
                    rule: String::new(),
                    expected: Vec::new(),
                };
                if diagnose {
                    let mut rp = Replay {
                        pos: p1.2,
                        cuts: p1.4,
                        exp: Vec::new(),
                    };
                    let _ = self.vm_exec(inp, rid, partial, false, lim, sc, Some(&mut rp));
                    (fail.line, fail.col) = offset_to_line_col(inp, p1.2);
                    if let Some(r) = self.program.rules.get(p1.3 as usize) {
                        fail.rule = r.name.clone();
                    }
                    fail.expected = rp.exp;
                }
                Err(PegError::NoMatch(fail))
            }
            st => Err(PegError::LimitExceeded(st)),
        }
    }

    fn run_skip(
        &self,
        inp: &[u8],
        pos: usize,
        spc: u32,
        lim: PegLimits,
        sc: &mut PegScratch,
    ) -> usize {
        let base = (sc.calls.len(), sc.choices.len());
        let cfg = VmCfg {
            entry: 0,
            partial: true,
            emit: false,
            memo: false,
            lim,
            base,
        };
        let r = self.vm_loop(inp, pos, spc, 1, &cfg, sc, &mut Tracker::new(0, 0, None));
        sc.calls.truncate(base.0);
        sc.choices.truncate(base.1);
        if r.0 == PegStatus::Ok { r.1 } else { pos }
    }

    #[allow(clippy::too_many_arguments)]
    fn vm_exec(
        &self,
        inp: &[u8],
        entry: u16,
        partial: bool,
        emit: bool,
        lim: &PegLimits,
        sc: &mut PegScratch,
        rp: Option<&mut Replay>,
    ) -> VmOut {
        if inp.len() > u32::MAX as usize {
            return VmOut(PegStatus::StepsLimit, 0, 0, entry, 0, 0);
        }
        let cfg = VmCfg {
            entry,
            partial,
            emit,
            memo: self.program.memo_count > 0,
            lim: lim.resolved(),
            base: (0, 0),
        };
        sc.reset(cfg.memo);
        let mut pos = 0usize;
        if !self.program.rules[entry as usize].is_lexical
            && let Some(spc) = self.program.skip_pc
        {
            pos = self.run_skip(inp, pos, spc, cfg.lim, sc);
        }
        sc.calls
            .push(CallFrame(u32::MAX, pos as u32, entry, None, false));
        let mut tr = Tracker::new(pos, entry, rp);
        self.vm_loop(
            inp,
            pos,
            self.program.rules[entry as usize].entry_pc,
            0,
            &cfg,
            sc,
            &mut tr,
        )
    }

    #[inline(always)]
    fn match_term(
        &self,
        inst: PegInstr,
        inp: &[u8],
        pos: usize,
        rs: &mut RegexScratch,
    ) -> Option<usize> {
        match inst {
            PegInstr::TestChar(b, _) => (inp.get(pos) == Some(&b)).then_some(pos + 1),
            PegInstr::Charset(c) | PegInstr::TestCharset(c, _) => {
                match_class_at(inp, pos, &self.program.classes[c as usize]).map(|w| pos + w)
            }
            PegInstr::Span(c, m) => self.scan_class_span(c, m, inp, pos),
            PegInstr::Any => utf8_char_width(inp, pos).map(|w| pos + w),
            PegInstr::RegexMatch(r) => self.regexes[r as usize].match_anchored_end(inp, pos, rs),
            _ => None,
        }
    }

    #[cold]
    fn inst_label(&self, inst: PegInstr) -> String {
        match inst {
            PegInstr::Char(b) | PegInstr::TestChar(b, _) => format!("'{}'", esc_byte(b)),
            PegInstr::Charset(c) | PegInstr::TestCharset(c, _) | PegInstr::Span(c, _) => {
                self.program.classes[c as usize].raw.clone()
            }
            PegInstr::Literal(o, l) => {
                format!(
                    "'{}'",
                    String::from_utf8_lossy(self.program.literal_bytes(o, l))
                )
            }
            PegInstr::Any => String::from("any character"),
            PegInstr::RegexMatch(r) => format!("/{}/", self.program.regexes[r as usize].pattern),
            _ => String::new(),
        }
    }

    #[inline(always)]
    fn scan_shufti(&self, c: u32, inp: &[u8], pos: usize) -> usize {
        let lut = &self.shufti[c as usize];
        let tail = &inp[pos..];
        if tail.len() >= 16 {
            return pos + crate::kern::utf8::scan_ascii_shufti(tail, &lut.lo, &lut.hi);
        }
        if let Some((lo, span)) = lut.range {
            let mut i = 0usize;
            while i < tail.len() && tail[i].wrapping_sub(lo) <= span {
                i += 1;
            }
            return pos + i;
        }
        pos + crate::kern::utf8::scan_ascii_shufti(tail, &lut.lo, &lut.hi)
    }

    #[inline(always)]
    fn scan_class_span(&self, c: u32, min: u8, inp: &[u8], pos: usize) -> Option<usize> {
        let (cls, mut cur, mut cnt) = (&self.program.classes[c as usize], pos, 0usize);
        while let Some(w) = match_class_at(inp, cur, cls) {
            (cur, cnt) = (cur + w, cnt + 1);
        }
        (cnt >= usize::from(min)).then_some(cur)
    }

    #[inline(always)]
    fn scan_skip_bytes(
        &self,
        rel_opt: Option<usize>,
        inp: &[u8],
        pos: usize,
        min: u8,
        cls_idx: u32,
    ) -> Option<usize> {
        let tail = &inp[pos..];
        let rel = rel_opt.unwrap_or(tail.len());
        if tail[..rel].is_ascii() {
            return (rel >= usize::from(min)).then_some(pos + rel);
        }
        self.scan_class_span(cls_idx, min, inp, pos)
    }

    #[inline(always)]
    fn scan_skip_loop(rel_opt: Option<usize>, inp: &[u8], pos: usize) -> usize {
        let tail = &inp[pos..];
        let rel = rel_opt.unwrap_or(tail.len());
        if tail[..rel].is_ascii() {
            return pos + rel;
        }
        let limit = pos + rel;
        let mut cur = pos;
        while cur < limit {
            let Some(w) = utf8_char_width(inp, cur) else {
                break;
            };
            cur += w;
        }
        cur
    }

    #[allow(clippy::too_many_arguments)]
    fn vm_loop(
        &self,
        inp: &[u8],
        mut pos: usize,
        mut pc: u32,
        mut sup: u16,
        cfg: &VmCfg,
        sc: &mut PegScratch,
        tr: &mut Tracker<'_>,
    ) -> VmOut {
        use ExecInstr as E;
        use PegInstr as I;
        let (exec_insts, rules, (bc, bch)) = (&self.exec_insts, &self.program.rules, cfg.base);
        let (mut rule, mut fail) = (cfg.entry, false);
        loop {
            if fail {
                fail = false;
                let Some(ch) = sc.pop_restore(bch, &mut pos, &mut rule, &mut sup) else {
                    return tr.done(PegStatus::NoMatch, pos);
                };
                while sc.calls.len() > ch.2 as usize {
                    if let Some(CallFrame(_, sp, _, Some(sl), _)) = sc.calls.pop() {
                        sc.memo_put(sp as usize, sl, -1);
                    }
                }
                if (ch.7 & CHOICE_CUT) != 0 {
                    fail = true;
                } else {
                    pc = ch.1;
                }
                continue;
            }
            tr.steps += 1;
            if tr.steps > cfg.lim.max_steps {
                return tr.done(PegStatus::StepsLimit, pos);
            }
            let Some(&einst) = exec_insts.get(pc as usize) else {
                return tr.done(PegStatus::InvalidRule, pos);
            };
            let (p32, emit) = (pos as u32, cfg.emit && sup == 0);
            match einst {
                E::ShuftiSpan(c, m) => {
                    let end = self.scan_shufti(c, inp, pos);
                    if end - pos >= usize::from(m) {
                        (pos, pc) = (end, pc + 1);
                    } else {
                        tr.fail_at(sup, pos, rule, || {
                            self.program.classes[c as usize].raw.clone()
                        });
                        fail = true;
                    }
                }
                E::SkipToBytes(n, bs, m, c) => {
                    let rel = memchr_small(n, bs, &inp[pos..]);
                    if let Some(next) = self.scan_skip_bytes(rel, inp, pos, m, c) {
                        (pos, pc) = (next, pc + 1);
                    } else {
                        tr.fail_at(sup, pos, rule, || {
                            self.program.classes[c as usize].raw.clone()
                        });
                        fail = true;
                    }
                }
                E::SkipLoop(n, bs, next_pc) => {
                    pos = Self::scan_skip_loop(memchr_small(n, bs, &inp[pos..]), inp, pos);
                    pc = next_pc;
                }
                E::Raw(I::Char(b)) => {
                    if inp.get(pos) == Some(&b) {
                        (pos, pc) = (pos + 1, pc + 1);
                    } else {
                        tr.fail_at(sup, pos, rule, || format!("'{}'", esc_byte(b)));
                        fail = true;
                    }
                }
                E::Raw(I::Literal(o, l)) => {
                    let lit = self.program.literal_bytes(o, l);
                    if inp[pos..].starts_with(lit) {
                        (pos, pc) = (pos + lit.len(), pc + 1);
                    } else {
                        tr.fail_at(sup, pos, rule, || {
                            format!("'{}'", String::from_utf8_lossy(lit))
                        });
                        fail = true;
                    }
                }
                E::Raw(inst @ (I::TestChar(_, alt) | I::TestCharset(_, alt))) => {
                    if self
                        .match_term(inst, inp, pos, &mut sc.regex_scratch)
                        .is_some()
                    {
                        pc += 1;
                    } else {
                        tr.fail_at(sup, pos, rule, || self.inst_label(inst));
                        pc = alt;
                    }
                }
                E::Raw(inst @ (I::Charset(_) | I::Span(..) | I::Any | I::RegexMatch(_))) => {
                    if let Some(next) = self.match_term(inst, inp, pos, &mut sc.regex_scratch) {
                        (pos, pc) = (next, pc + 1);
                    } else {
                        tr.fail_at(sup, pos, rule, || self.inst_label(inst));
                        fail = true;
                    }
                }
                E::Raw(I::Choice(alt, pred)) => {
                    if sc.choices.len() >= cfg.lim.max_depth * 4 {
                        return tr.done(PegStatus::DepthLimit, pos);
                    }
                    let s = sup;
                    sup = sup.saturating_add(u16::from(pred > 0));
                    sc.choices.push(ChoiceFrame(
                        p32,
                        alt,
                        sc.calls.len() as u32,
                        sc.caps.len() as u32,
                        sc.open_caps.len() as u32,
                        s,
                        rule,
                        pred,
                    ));
                    pc += 1;
                }
                E::Raw(I::Commit(t)) => {
                    if sc.choices.len() > bch {
                        sup = sc.choices.pop().unwrap().5;
                    }
                    pc = t;
                }
                E::Raw(I::PartialCommit(t)) => {
                    if sc.choices.len() > bch
                        && let Some(ch) = sc.choices.last_mut()
                        && pos > ch.0 as usize
                    {
                        ch.7 &= !CHOICE_CUT;
                        (ch.0, ch.3, ch.4, pc) =
                            (p32, sc.caps.len() as u32, sc.open_caps.len() as u32, t);
                    } else {
                        fail = true;
                    }
                }
                E::Raw(I::BackCommit(t)) => {
                    let _ = sc.pop_restore(bch, &mut pos, &mut rule, &mut sup);
                    pc = t;
                }
                E::Raw(I::FailTwice) => {
                    let _ = sc.pop_restore(bch, &mut pos, &mut rule, &mut sup);
                    fail = true;
                }
                E::Raw(I::Fail) => fail = true,
                E::Raw(I::Cut) => {
                    let d = sc.calls.len() as u32;
                    if sc.choices.len() > bch
                        && let Some(ch) = sc.choices.last_mut()
                        && ch.2 == d
                        && (ch.7 & CHOICE_PRED_MASK) == 0
                    {
                        ch.7 |= CHOICE_CUT;
                    }
                    if sup == 0 {
                        tr.cuts = tr.cuts.wrapping_add(1);
                        (tr.far_pos, tr.far_rule, tr.far_cuts) = (pos, rule, tr.cuts);
                    }
                    pc += 1;
                }
                E::Raw(I::Jump(t)) => pc = t,
                E::Raw(I::Call(rid)) => {
                    let info = &rules[rid as usize];
                    let allow_memo = cfg.memo && tr.rp.as_deref().is_none_or(|r| pos < r.pos);
                    let memo = allow_memo.then_some(info.memo_slot).flatten();
                    let ok_m = !info.emits_captures || !cfg.emit || sup > 0;
                    if let Some(sl) = memo
                        && let Some(c) = sc.memo_get(pos, sl)
                    {
                        if c < 0 {
                            fail = true;
                            continue;
                        }
                        if ok_m {
                            (pos, pc) = (c as usize, pc + 1);
                            continue;
                        }
                    }
                    if sc.calls.len() >= cfg.lim.max_depth {
                        return tr.done(PegStatus::DepthLimit, pos);
                    }
                    sc.calls.push(CallFrame(pc + 1, p32, rule, memo, ok_m));
                    (rule, pc) = (rid, info.entry_pc);
                }
                E::Raw(I::Return) => {
                    if sc.calls.len() <= bc {
                        return tr.done(PegStatus::NoMatch, pos);
                    }
                    let cf = sc.calls.pop().unwrap();
                    if let Some(sl) = cf.3
                        && cf.4
                        && pos <= i32::MAX as usize
                    {
                        sc.memo_put(cf.1 as usize, sl, pos as i32);
                    }
                    rule = cf.2;
                    if cf.0 == u32::MAX {
                        if !rules[cfg.entry as usize].is_lexical
                            && let Some(spc) = self.program.skip_pc
                        {
                            pos = self.run_skip(inp, pos, spc, cfg.lim, sc);
                        }
                        if !cfg.partial && pos != inp.len() {
                            tr.fail_at(sup, pos, rule, || String::from("<eof>"));
                            if sc.choices.len() > bch {
                                sc.calls.push(cf);
                            }
                            fail = true;
                            continue;
                        }
                        return tr.done(PegStatus::Ok, pos);
                    }
                    pc = cf.0;
                }
                E::Raw(I::OpenCap(fi, c)) => {
                    let s = CapSlot::new(p32, p32, u32::from(fi), CapEventKind::Capture, c as u8);
                    if !sc.open_slot(cfg.lim.max_captures, emit, s, CapMode::Emit, c) {
                        return tr.done(PegStatus::CapturesLimit, pos);
                    }
                    pc += 1;
                }
                E::Raw(I::CloseCap) => {
                    if let Some(OpenCap(idx, mode, c)) = sc.open_caps.pop() {
                        let (lo, coerce) = match mode {
                            CapMode::Emit => {
                                sc.cap_ends[idx as usize] = sc.caps.len() as u32;
                                let s = &mut sc.caps[idx as usize];
                                s.hi = p32;
                                (s.lo as usize, c)
                            }
                            CapMode::Validate => (idx as usize, c),
                            CapMode::Noop | CapMode::Container => (pos, CoerceKind::None),
                        };
                        if !matches!(coerce, CoerceKind::None | CoerceKind::Str) {
                            let Some(parsed) = parse_coercion(&inp[lo..pos], coerce) else {
                                tr.fail_at(sup, lo, rule, || format!(":{coerce:?}"));
                                fail = true;
                                continue;
                            };
                            if mode == CapMode::Emit
                                && (sc.coerced_len as usize) < INLINE_COERCED_CAP
                            {
                                sc.coerced_vals[sc.coerced_len as usize] = (idx, parsed);
                                sc.coerced_len += 1;
                            }
                        }
                    }
                    pc += 1;
                }
                E::Raw(I::OpenObj | I::OpenArr) => {
                    let k = if matches!(einst, E::Raw(I::OpenObj)) {
                        CapEventKind::OpenObj
                    } else {
                        CapEventKind::OpenArr
                    };
                    let s = CapSlot::new(p32, p32, 0, k, 0);
                    if !sc.open_slot(
                        cfg.lim.max_captures,
                        emit,
                        s,
                        CapMode::Container,
                        CoerceKind::None,
                    ) {
                        return tr.done(PegStatus::CapturesLimit, pos);
                    }
                    pc += 1;
                }
                E::Raw(I::CloseContainer) => {
                    if let Some(OpenCap(idx, CapMode::Container, _)) = sc.open_caps.pop() {
                        if sc.caps.len() >= cfg.lim.max_captures {
                            return tr.done(PegStatus::CapturesLimit, pos);
                        }
                        sc.caps[idx as usize].hi = p32;
                        sc.caps
                            .push(CapSlot::new(p32, p32, 0, CapEventKind::CloseContainer, 0));
                        let end_idx = sc.caps.len() as u32;
                        sc.cap_ends.push(end_idx);
                        sc.cap_ends[idx as usize] = end_idx;
                    }
                    pc += 1;
                }
                E::Raw(I::EmitConst(fi, cid)) => {
                    if emit {
                        if sc.caps.len() >= cfg.lim.max_captures {
                            return tr.done(PegStatus::CapturesLimit, pos);
                        }
                        sc.caps.push(CapSlot::new(
                            p32,
                            u32::from(fi),
                            cid,
                            CapEventKind::Const,
                            0,
                        ));
                        sc.cap_ends.push(sc.caps.len() as u32);
                    }
                    pc += 1;
                }
                E::Raw(I::End | I::SimdSpan(..)) => return tr.done(PegStatus::Ok, pos),
            }
        }
    }

    fn caps_to_tape<'src>(
        &self,
        inp: &'src [u8],
        end_pos: usize,
        caps: &[CapSlot],
        ends: &[u32],
    ) -> Result<PegTapeResult<'src>, PegError> {
        let mut tb = TapeBuilder {
            prog: &self.program,
            out: TapeOut::new(inp, caps.len() * 2 + 2),
            inp,
            caps,
            ends,
        };
        tb.build(end_pos as u32)?;
        tb.out.finish(end_pos)
    }

    #[inline(always)]
    fn record_linear_cap(
        line: &[u8],
        lo: usize,
        hi: usize,
        fi: u16,
        coerce: CoerceKind,
        sc: &mut PegScratch,
    ) -> Option<()> {
        let f = fi as usize;
        sc.lin_spans[f] = (lo as u32, hi as u32);
        if !matches!(coerce, CoerceKind::None | CoerceKind::Str) {
            sc.lin_parsed[f] = parse_coercion(&line[lo..hi], coerce)?;
        }
        Some(())
    }

    #[inline]
    fn exec_linear_line(
        &self,
        plan: &LinearPlan,
        line: &[u8],
        partial: bool,
        sc: &mut PegScratch,
    ) -> Option<usize> {
        let (mut pos, mut cap_lo) = (0usize, 0usize);
        for op in &plan.ops {
            match *op {
                LinearOp::Char(b) => {
                    if line.get(pos) != Some(&b) {
                        return None;
                    }
                    pos += 1;
                }
                LinearOp::Lit8To16(w0, w1, len, slot) => {
                    let l = usize::from(len);
                    if !match_lit_8_16(&line[pos..], w0, w1, l) {
                        return None;
                    }
                    sc.record_lit(slot, pos);
                    pos += l;
                }
                LinearOp::LitSmall(ref bytes, len, slot) => {
                    let l = usize::from(len);
                    if !match_lit_small(&line[pos..], bytes, l) {
                        return None;
                    }
                    sc.record_lit(slot, pos);
                    pos += l;
                }
                LinearOp::Literal(o, l, slot) => {
                    let lit = self.program.literal_bytes(o, l);
                    if !line[pos..].starts_with(lit) {
                        return None;
                    }
                    sc.record_lit(slot, pos);
                    pos += lit.len();
                }
                LinearOp::ShuftiSpan(c, m) => {
                    let end = self.scan_shufti(c, line, pos);
                    if end - pos < usize::from(m) {
                        return None;
                    }
                    pos = end;
                }
                LinearOp::ShuftiSpanChar(c, m, delim) => {
                    let end = self.scan_shufti(c, line, pos);
                    if end - pos < usize::from(m) || line.get(end) != Some(&delim) {
                        return None;
                    }
                    pos = end + 1;
                }
                LinearOp::Skip(n, bs, m, c) => {
                    pos =
                        self.scan_skip_bytes(memchr_small(n, bs, &line[pos..]), line, pos, m, c)?;
                }
                LinearOp::OpenCap => cap_lo = pos,
                LinearOp::CloseCap(fi, coerce) => {
                    Self::record_linear_cap(line, cap_lo, pos, fi, coerce, sc)?;
                }
                LinearOp::CapUint(fi, m) => {
                    let (n, val) = scan_parse_uint(&line[pos..], usize::from(m))?;
                    let f = fi as usize;
                    sc.lin_spans[f] = (pos as u32, (pos + n) as u32);
                    sc.lin_parsed[f] = ParsedCapVal::Int(val);
                    pos += n;
                }
                LinearOp::CapShufti(fi, coerce, c, m) => {
                    let (lo, end) = (pos, self.scan_shufti(c, line, pos));
                    if end - lo < usize::from(m) {
                        return None;
                    }
                    Self::record_linear_cap(line, lo, end, fi, coerce, sc)?;
                    pos = end;
                }
                LinearOp::CapSkip(fi, coerce, n, bs, m, c) => {
                    let lo = pos;
                    let end =
                        self.scan_skip_bytes(memchr_small(n, bs, &line[lo..]), line, lo, m, c)?;
                    Self::record_linear_cap(line, lo, end, fi, coerce, sc)?;
                    pos = end;
                }
            }
        }
        (partial || pos == line.len()).then_some(pos)
    }

    #[inline(always)]
    fn build_linear_field_nodes(
        input: &[u8],
        f: LinearFieldOut,
        sp: (u32, u32),
        parsed: ParsedCapVal,
        lit_offsets: &[u32; MAX_LINEAR_FIELDS],
    ) -> (Node, Node) {
        let key_node = match f.key {
            LinearKeySrc::SrcLit {
                lit_slot,
                sub_off,
                len,
                flags,
            } => Node::new_raw(
                u64::from(lit_offsets[lit_slot as usize]) + u64::from(sub_off),
                len,
                NodeKind::String,
                NodeRole::Key,
                flags,
            ),
            LinearKeySrc::Arena { off, len, flags } => {
                Node::new_raw(u64::from(off), len, NodeKind::String, NodeRole::Key, flags)
            }
        };
        let sl = &input[sp.0 as usize..sp.1 as usize];
        let val_node = match encode_coerced(f.coerce, parsed, sl) {
            CoercedEmit::Typed(payload, meta, nk) => {
                Node::new_raw(payload, meta, nk, NodeRole::Value, 0)
            }
            CoercedEmit::Span(nk, flags) => {
                Node::new_raw(u64::from(sp.0), sp.1 - sp.0, nk, NodeRole::Value, flags)
            }
        };
        (key_node, val_node)
    }

    #[inline]
    fn exec_linear_to_tape<'src>(
        &self,
        plan: &LinearPlan,
        input: &'src [u8],
        partial: bool,
        sc: &mut PegScratch,
    ) -> Option<PegTapeResult<'src>> {
        if input.len() > u32::MAX as usize {
            return None;
        }
        let end_pos = self.exec_linear_line(plan, input, partial, sc)?;
        let root_sp = (0, end_pos as u32);
        let pair = |f: LinearFieldOut| {
            let i = f.field_idx as usize;
            let sp = sc.lin_spans[i];
            (
                sp,
                Self::build_linear_field_nodes(input, f, sp, sc.lin_parsed[i], &sc.lin_lits),
            )
        };
        let (nodes, spans) = match plan.cap_order.as_slice() {
            &[f0] => {
                let (sp0, (k0, v0)) = pair(f0);
                let root = Node::new_raw(0, 3, NodeKind::Object, NodeRole::Value, 1);
                (vec![root, k0, v0], vec![root_sp, sp0, sp0])
            }
            &[f0, f1] => {
                let ((sp0, (k0, v0)), (sp1, (k1, v1))) = (pair(f0), pair(f1));
                let root = Node::new_raw(0, 5, NodeKind::Object, NodeRole::Value, 2);
                (
                    vec![root, k0, v0, k1, v1],
                    vec![root_sp, sp0, sp0, sp1, sp1],
                )
            }
            fields => {
                let (nf, total) = (fields.len(), 1 + 2 * fields.len());
                let (mut nodes, mut spans) = (Vec::with_capacity(total), Vec::with_capacity(total));
                nodes.push(Node::new_raw(
                    0,
                    total as u32,
                    NodeKind::Object,
                    NodeRole::Value,
                    nf as u16,
                ));
                spans.push(root_sp);
                for &f in fields {
                    let (sp, (k, v)) = pair(f);
                    nodes.extend_from_slice(&[k, v]);
                    spans.extend_from_slice(&[sp, sp]);
                }
                (nodes, spans)
            }
        };
        let tape = TreeTape::from_parallel_parts(
            input,
            nodes,
            plan.key_arena.clone(),
            Vec::new(),
            end_pos as u64,
        );
        Some(PegTapeResult {
            tape,
            spans,
            end_pos,
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn fill_lines_batch<'out>(
        &self,
        src: &'out [u8],
        cur: &mut LineCursor,
        bsz: usize,
        opts: &PegBatchOptions,
        sc: &mut PegScratch,
        out: &mut VectorBatch<'out>,
        cancel: &dyn CancelToken,
    ) -> Result<(), ScanErr> {
        let nf = self.program.fields.len();
        sc.batch_full_buf.clear();
        sc.batch_full_buf.resize(nf, None);
        let lim = opts.limits.resolved();
        let linear = self
            .linear_plan
            .as_ref()
            .filter(|p| p.all_fields_present && p.fits(lim));
        if linear.is_none() {
            sc.batch_seen.resize(nf, None);
        }
        while cur.pos < cur.end && out.raw_len < bsz {
            if cancel.is_cancelled() {
                return Err(ScanErr::Cancel);
            }
            let st = cur.pos;
            let nl = memchr::memchr(b'\n', &src[st..cur.end]).map_or(cur.end, |r| st + r);
            let line = &src[st..nl - usize::from(nl > st && src[nl - 1] == b'\r')];
            let cur_lno = cur.line_no;
            (cur.line_no, cur.pos) = (cur_lno + 1, (nl + 1).min(cur.end));
            if line.is_empty() {
                continue;
            }
            let row = out.raw_len;
            let matched_end = if let Some(plan) = linear {
                if line.len() <= u32::MAX as usize
                    && let Some(ep) = self.exec_linear_line(plan, line, opts.partial, sc)
                {
                    for (fi, col) in out.columns.iter_mut().take(nf).enumerate() {
                        let (lo, hi) = sc.lin_spans[fi];
                        append_slice_col(
                            col,
                            row,
                            src,
                            st + lo as usize..st + hi as usize,
                            sc.lin_parsed[fi],
                            &mut sc.batch_full_buf[fi],
                        );
                    }
                    Some(ep)
                } else if !opts.skip_unmatched {
                    self.run_rule(
                        line,
                        self.program.entry_rule,
                        opts.partial,
                        true,
                        true,
                        &opts.limits,
                        sc,
                    )
                    .map_err(ScanErr::Peg)?;
                    None
                } else {
                    None
                }
            } else {
                match self.run_rule(
                    line,
                    self.program.entry_rule,
                    opts.partial,
                    true,
                    !opts.skip_unmatched,
                    &opts.limits,
                    sc,
                ) {
                    Ok(m) => {
                        sc.batch_seen.fill(None);
                        for (ci, &s) in sc.caps.iter().enumerate() {
                            if let Some(i) = named_field_idx(s).filter(|&i| i < nf) {
                                sc.batch_seen[i] = Some(ci);
                            }
                        }
                        for (fi, col) in out.columns.iter_mut().take(nf).enumerate() {
                            match sc.batch_seen[fi] {
                                Some(ci) if sc.caps[ci].kind == CapEventKind::Const as u8 => {
                                    append_const_col(
                                        col,
                                        row,
                                        &self.program.consts[sc.caps[ci].payload as usize],
                                    );
                                }
                                Some(ci) => {
                                    let s = sc.caps[ci];
                                    let cached = sc.cached_coercion(ci, s.coerce);
                                    append_slice_col(
                                        col,
                                        row,
                                        src,
                                        st + s.lo as usize..st + s.hi as usize,
                                        cached,
                                        &mut sc.batch_full_buf[fi],
                                    );
                                }
                                None => append_null_col(col, row),
                            }
                        }
                        Some(m.end_pos)
                    }
                    Err(PegError::NoMatch(_)) if opts.skip_unmatched => None,
                    Err(e) => return Err(ScanErr::Peg(e)),
                }
            };
            if let Some(end_pos) = matched_end {
                if opts.include_loc {
                    push_loc_row(out, nf, row, st as u64, end_pos, cur_lno);
                }
                out.raw_len = row + 1;
            }
        }
        Ok(())
    }
}

#[derive(Clone, Copy)]
struct LineCursor {
    pos: usize,
    end: usize,
    line_no: usize,
}
impl LineCursor {
    const fn new(pos: usize, end: usize, line_no: usize) -> Self {
        Self { pos, end, line_no }
    }
}

enum ScanErr {
    Peg(PegError),
    Cancel,
}

/// Options for line-oriented columnar `~peg` parsing into [`VectorBatch`]es.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PegBatchOptions {
    /// Target rows per [`VectorBatch`] (clamped to `1..=2048`).
    pub batch_size: usize,
    /// When `true`, appends a trailing `_loc` `Struct { offset, len, line, col }` column.
    pub include_loc: bool,
    /// When `true`, skips unmatched lines instead of returning an error.
    pub skip_unmatched: bool,
    /// When `true`, allows partial line prefix matches.
    pub partial: bool,
    /// Per-line VM resource limits.
    pub limits: PegLimits,
}
impl Default for PegBatchOptions {
    fn default() -> Self {
        Self {
            batch_size: BATCH_SIZE,
            include_loc: false,
            skip_unmatched: false,
            partial: false,
            limits: PegLimits::default(),
        }
    }
}

fn push_loc_row(
    out: &mut VectorBatch<'_>,
    nf: usize,
    row: usize,
    st: u64,
    end_pos: usize,
    cur_lno: usize,
) {
    if let Some(lc) = out.columns.get_mut(nf)
        && let ColumnData::Struct { fields, len } = &mut lc.data
    {
        for (i, v) in [st as i64, end_pos as i64, cur_lno as i64, 1]
            .into_iter()
            .enumerate()
        {
            if let ColumnData::FlatI64(col) = &mut fields[i].1.data {
                col.push(v);
            }
        }
        *len = row + 1;
    }
}

fn loc_struct_type() -> LogicalType {
    LogicalType::Struct(Arc::from(
        ["offset", "len", "line", "col"].map(|n| (Box::<str>::from(n), LogicalType::Int64)),
    ))
}

#[inline(always)]
fn push_opt<T: Copy + Default>(v: &mut Vec<T>, val: Option<T>) -> bool {
    v.push(val.unwrap_or_default());
    val.is_some()
}

fn append_slice_col<'out>(
    col: &mut ColumnVector<'out>,
    row: usize,
    src: &'out [u8],
    span: core::ops::Range<usize>,
    cached: ParsedCapVal,
    full_buf_idx: &mut Option<u32>,
) {
    use ColumnData as D;
    use LogicalType as T;
    use ParsedCapVal as P;
    let sl = &src[span.clone()];
    let ok = match &mut col.data {
        D::FlatI64(v) => push_opt(
            v,
            match (&col.logical_type, cached) {
                (T::Int64, P::Int(n)) => Some(n),
                (T::Int64, _) => parse_i64_fast(sl),
                (
                    T::Timestamp64 {
                        unit: TimeUnit::Microsecond,
                        ..
                    },
                    P::Timestamp(ts),
                ) => Some(ts),
                (T::Timestamp64 { unit, .. }, _) => parse_timestamp64_iso8601(sl, *unit, false),
                _ => None,
            },
        ),
        D::FlatI32(v) => push_opt(
            v,
            match cached {
                P::Date(d) => Some(d),
                _ => parse_date32_ymd(sl),
            },
        ),
        D::FlatF64(v) => push_opt(
            v,
            match cached {
                P::Float(f) => Some(f),
                _ => parse_f64_fast(sl),
            },
        ),
        D::FlatBool(v) => push_opt(
            v,
            match cached {
                P::Bool(b) => Some(b),
                _ => parse_bool_word(sl),
            }
            .map(u8::from),
        ),
        D::StringView { views, buffers } => {
            let sv = StringView::try_new_inline(sl).unwrap_or_else(|| {
                let bi =
                    *full_buf_idx.get_or_insert_with(|| buffers.push(BufferBacking::Borrowed(src)));
                u32::try_from(span.start)
                    .ok()
                    .and_then(|off| StringView::try_new_outline(sl, bi, off))
                    .unwrap_or_else(|| {
                        let obi = buffers.push(BufferBacking::from_vec(sl.to_vec()));
                        StringView::new_outline(sl, obi, 0)
                    })
            });
            views.push(sv);
            true
        }
        D::Constant { len, .. } => {
            *len = row + 1;
            return;
        }
        _ => {
            append_null_col(col, row);
            return;
        }
    };
    if ok {
        col.push_valid_row();
    } else {
        col.set_null(row);
    }
}

fn append_const_col<'src>(col: &mut ColumnVector<'src>, row: usize, cv: &ConstVal) {
    match (&mut col.data, cv) {
        (ColumnData::FlatI64(v), ConstVal::Int(n)) => v.push(*n),
        (ColumnData::FlatF64(v), ConstVal::Float(f)) => v.push(*f),
        (ColumnData::FlatBool(v), ConstVal::Bool(b)) => v.push(u8::from(*b)),
        (ColumnData::StringView { views, buffers }, ConstVal::Str(s)) => {
            let b = s.as_bytes();
            views.push(StringView::try_new_inline(b).unwrap_or_else(|| {
                let bi = buffers.push(BufferBacking::from_vec(b.to_vec()));
                StringView::new_outline(b, bi, 0)
            }));
        }
        (ColumnData::Constant { len, .. }, ConstVal::Null) => {
            *len = row + 1;
            return;
        }
        _ => {
            append_null_col(col, row);
            return;
        }
    }
    col.push_valid_row();
}

fn append_null_col(col: &mut ColumnVector<'_>, row: usize) {
    match &mut col.data {
        ColumnData::FlatI32(v) => v.push(0),
        ColumnData::FlatI64(v) => v.push(0),
        ColumnData::FlatU64(v) => v.push(0),
        ColumnData::FlatI128(v) => v.push(0),
        ColumnData::FlatF64(v) => v.push(0.0),
        ColumnData::FlatBool(v) => v.push(0),
        ColumnData::StringView { views, .. } => views.push(StringView::EMPTY),
        ColumnData::Constant { len, .. } => {
            *len = row + 1;
            return;
        }
        _ => {}
    }
    col.set_null(row);
}

/// Lock-free parallel [`MorselSource`] scanning line-delimited text with a compiled [`PegEngine`].
pub struct PegBatchSource<'src> {
    engine: Arc<PegEngine>,
    src: &'src [u8],
    opts: PegBatchOptions,
    schema: Vec<LogicalType>,
    morsels: Vec<(usize, usize, usize)>,
    next_morsel: AtomicUsize,
}

impl<'src> PegBatchSource<'src> {
    /// Creates a parallel [`PegBatchSource`] partitioning `src` into line-aligned ~256 KiB morsels.
    #[must_use]
    pub fn new(engine: Arc<PegEngine>, src: &'src [u8], opts: PegBatchOptions) -> Self {
        let (schema, mut morsels, mut pos, mut lno) = (
            engine.batch_schema(opts.include_loc),
            Vec::new(),
            0usize,
            1usize,
        );
        while pos < src.len() {
            let g = (pos + 256 * 1024).min(src.len());
            let end = if g >= src.len() {
                src.len()
            } else {
                memchr::memchr(b'\n', &src[g..]).map_or(src.len(), |r| g + r + 1)
            };
            morsels.push((pos, end, lno));
            if opts.include_loc {
                lno += memchr::memchr_iter(b'\n', &src[pos..end]).count();
            }
            pos = end;
        }
        Self {
            engine,
            src,
            opts,
            schema,
            morsels,
            next_morsel: AtomicUsize::new(0),
        }
    }
}

/// Per-morsel scan cursor for [`PegBatchSource`].
pub struct PegMorsel(LineCursor, u64, u32);
/// Reusable worker-local scratch for [`PegBatchSource`].
pub struct PegWorkerState(PegScratch);

impl<'src> MorselSource<'src> for PegBatchSource<'src> {
    type Morsel = PegMorsel;
    type WorkerState = PegWorkerState;
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    fn suggested_parallelism(&self) -> usize {
        self.morsels.len().max(1)
    }
    fn claim_morsel(&self) -> Option<Self::Morsel> {
        let i = self.next_morsel.fetch_add(1, Ordering::Relaxed);
        self.morsels
            .get(i)
            .map(|&(p, e, l)| PegMorsel(LineCursor::new(p, e, l), i as u64, 0))
    }
    fn new_worker_state(&self) -> Self::WorkerState {
        PegWorkerState(PegScratch::new())
    }
    fn next_batch(
        &self,
        m: &mut Self::Morsel,
        st: &mut Self::WorkerState,
        out: &mut VectorBatch<'src>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, crate::model::SourceError> {
        let bsz = self.opts.batch_size.clamp(1, BATCH_SIZE);
        prepare_batch(out, &self.schema, bsz);
        self.engine
            .fill_lines_batch(self.src, &mut m.0, bsz, &self.opts, &mut st.0, out, cancel)
            .map_err(map_peg_scan_err)?;
        if out.raw_len == 0 {
            return Ok(false);
        }
        out.batch_seq = (m.1 << 32) | u64::from(m.2);
        m.2 += 1;
        Ok(true)
    }
}

fn prepare_batch<'src>(out: &mut VectorBatch<'src>, schema: &[LogicalType], bsz: usize) {
    if out.columns.len() == schema.len()
        && out
            .columns
            .iter()
            .zip(schema)
            .all(|(c, t)| c.logical_type == *t)
    {
        out.clear_for_reuse();
    } else {
        *out = VectorBatch::new_with_schema(schema, bsz);
    }
}

fn map_peg_scan_err(e: ScanErr) -> SourceError {
    match e {
        ScanErr::Cancel => SourceError::new("peg", SourceErrorKind::Cancelled, "scan cancelled"),
        ScanErr::Peg(p) => SourceError::new("peg", SourceErrorKind::Corrupt, p.to_string()),
    }
}

enum TapeWork {
    Val(usize, usize, u32, u32),
    Items(usize, usize, NodeKind, usize),
    CapVal(usize, usize),
    Close(u32, NodeKind),
}

struct TapeBuilder<'a, 'src> {
    prog: &'a PegProgram,
    out: TapeOut<'src>,
    inp: &'src [u8],
    caps: &'a [CapSlot],
    ends: &'a [u32],
}
impl TapeBuilder<'_, '_> {
    fn next_end(&self, k: usize, hi: usize) -> usize {
        (self.ends[k] as usize).min(hi).max(k + 1)
    }

    fn open_container(
        &mut self,
        stack: &mut Vec<TapeWork>,
        s: CapSlot,
        inner_lo: usize,
        inner_hi: usize,
    ) -> Result<(), PegError> {
        let nk = container_kind(s.kind);
        self.out.open(s.lo, s.hi, nk)?;
        stack.push(TapeWork::Close(s.hi, nk));
        stack.push(TapeWork::Items(inner_lo, inner_hi, nk, 0));
        Ok(())
    }

    fn build(&mut self, end_pos: u32) -> Result<(), PegError> {
        let mut stack = vec![TapeWork::Val(0, self.caps.len(), 0, end_pos)];
        while let Some(task) = stack.pop() {
            match task {
                TapeWork::Val(lo, hi, lo_b, hi_b) => {
                    if lo >= hi {
                        self.out.coerced(self.inp, lo_b, hi_b, CoerceKind::None)?;
                        continue;
                    }
                    let (s0, e0) = (self.caps[lo], self.next_end(lo, hi));
                    if is_open_cap(s0.kind)
                        && e0 == hi
                        && self.caps[e0 - 1].kind == CapEventKind::CloseContainer as u8
                    {
                        self.open_container(&mut stack, s0, lo + 1, e0 - 1)?;
                    } else if s0.kind == CapEventKind::Capture as u8
                        && s0.payload == u32::from(UNNAMED_FIELD)
                        && e0 == hi
                    {
                        stack.push(TapeWork::CapVal(lo, e0));
                    } else {
                        let (mut named, mut k) = (false, lo);
                        while k < hi && !named {
                            named = is_named_slot(self.caps[k]);
                            k = self.next_end(k, hi);
                        }
                        let wk = if named {
                            NodeKind::Object
                        } else {
                            NodeKind::Array
                        };
                        self.out.open(lo_b, hi_b, wk)?;
                        stack.push(TapeWork::Close(hi_b, wk));
                        stack.push(TapeWork::Items(lo, hi, wk, 0));
                    }
                }
                TapeWork::Items(mut lo, hi, parent, mut anon) => {
                    while lo < hi {
                        let (s, next) = (self.caps[lo], self.next_end(lo, hi));
                        if s.kind == CapEventKind::CloseContainer as u8 {
                            lo += 1;
                            continue;
                        }
                        if let Some(fi) = named_field_idx(s) {
                            let is_const = s.kind == CapEventKind::Const as u8;
                            let sp = if is_const { (s.lo, s.lo) } else { (s.lo, s.hi) };
                            if parent == NodeKind::Array {
                                self.out.open(sp.0, sp.1, NodeKind::Object)?;
                            }
                            self.out.key(self.prog.fields[fi].name.as_bytes(), sp)?;
                            if is_const {
                                self.out
                                    .const_val(&self.prog.consts[s.payload as usize], s.lo)?;
                                if parent == NodeKind::Array {
                                    self.out.close(sp.1, NodeKind::Object)?;
                                }
                                lo = next;
                                continue;
                            }
                            if next < hi {
                                stack.push(TapeWork::Items(next, hi, parent, anon));
                            }
                            if parent == NodeKind::Array {
                                stack.push(TapeWork::Close(sp.1, NodeKind::Object));
                            }
                            stack.push(TapeWork::CapVal(lo, next));
                            break;
                        }
                        if parent == NodeKind::Object {
                            let ak = format!("_{anon}");
                            anon += 1;
                            self.out.key(ak.as_bytes(), (s.lo, s.hi))?;
                        }
                        if next < hi {
                            stack.push(TapeWork::Items(next, hi, parent, anon));
                        }
                        if is_open_cap(s.kind) {
                            let ih = next
                                - usize::from(
                                    self.caps[next - 1].kind == CapEventKind::CloseContainer as u8,
                                );
                            self.open_container(&mut stack, s, lo + 1, ih)?;
                        } else {
                            stack.push(TapeWork::CapVal(lo, next));
                        }
                        break;
                    }
                }
                TapeWork::CapVal(idx, next) => {
                    let s = self.caps[idx];
                    if self.caps[idx + 1..next]
                        .iter()
                        .any(|&c| is_open_cap(c.kind) || is_named_slot(c))
                    {
                        stack.push(TapeWork::Val(idx + 1, next, s.lo, s.hi));
                        continue;
                    }
                    let mut c = CoerceKind::from_u8(s.coerce).unwrap_or(CoerceKind::None);
                    if c == CoerceKind::None
                        && let Some(&inner) = self.caps.get(idx + 1).filter(|_| idx + 1 < next)
                        && inner.kind == CapEventKind::Capture as u8
                        && inner.payload == u32::from(UNNAMED_FIELD)
                        && (inner.lo, inner.hi) == (s.lo, s.hi)
                    {
                        c = CoerceKind::from_u8(inner.coerce).unwrap_or(CoerceKind::None);
                    }
                    self.out.coerced(self.inp, s.lo, s.hi, c)?;
                }
                TapeWork::Close(hi_b, kind) => self.out.close(hi_b, kind)?,
            }
        }
        Ok(())
    }
}

fn is_open_cap(k: u8) -> bool {
    k == CapEventKind::OpenObj as u8 || k == CapEventKind::OpenArr as u8
}
fn container_kind(k: u8) -> NodeKind {
    if k == CapEventKind::OpenObj as u8 {
        NodeKind::Object
    } else {
        NodeKind::Array
    }
}
fn named_field_idx(s: CapSlot) -> Option<usize> {
    if s.kind == CapEventKind::Const as u8 {
        Some(s.hi as usize)
    } else if s.kind == CapEventKind::Capture as u8 && s.payload != u32::from(UNNAMED_FIELD) {
        Some(s.payload as usize)
    } else {
        None
    }
}
fn is_named_slot(s: CapSlot) -> bool {
    named_field_idx(s).is_some()
}
fn ascii_flag(b: &[u8]) -> u16 {
    if b.is_ascii() {
        node_flags::PURE_ASCII
    } else {
        0
    }
}

fn parse_coercion(sl: &[u8], c: CoerceKind) -> Option<ParsedCapVal> {
    match c {
        CoerceKind::None | CoerceKind::Str => Some(ParsedCapVal::None),
        CoerceKind::Int => parse_i64_fast(sl).map(ParsedCapVal::Int),
        CoerceKind::Float => parse_f64_fast(sl).map(ParsedCapVal::Float),
        CoerceKind::Bool => parse_bool_word(sl).map(ParsedCapVal::Bool),
        CoerceKind::Date => parse_date32_ymd(sl).map(ParsedCapVal::Date),
        CoerceKind::Timestamp => {
            parse_timestamp64_iso8601(sl, TimeUnit::Microsecond, false).map(ParsedCapVal::Timestamp)
        }
        CoerceKind::Null => (sl == b"null").then_some(ParsedCapVal::None),
    }
}

fn build_shufti_lut(cls: &CharClass) -> ShuftiLut {
    let mut lo = [0u8; 16];
    let hi: [u8; 16] = [1, 2, 4, 8, 16, 32, 64, 128, 0, 0, 0, 0, 0, 0, 0, 0];
    let (mut first, mut last, mut count) = (128u8, 0u8, 0u8);
    if cls.is_ascii_only() {
        for b in 0u8..128 {
            if cls.matches_ascii(b) {
                lo[(b & 0x0F) as usize] |= 1u8 << (b >> 4);
                if first == 128 {
                    first = b;
                }
                last = b;
                count += 1;
            }
        }
    }
    let range = (count > 0 && last - first + 1 == count).then(|| (first, last - first));
    ShuftiLut { lo, hi, range }
}

/// Extracts up to 3 raw ASCII bytes set in `cls.ascii` (ignoring `negated`), returning `None` if
/// `cls.ranges` is non-empty or the ASCII bitset has 0 or > 3 bytes.
fn extract_small_ascii_set(cls: &CharClass) -> Option<(u8, [u8; 3])> {
    if !cls.ranges.is_empty() {
        return None;
    }
    let mut out = [0u8; 3];
    let mut n = 0usize;
    for (word_idx, &mut_w) in cls.ascii.iter().enumerate() {
        let mut w = mut_w;
        while w != 0 {
            if n == 3 {
                return None;
            }
            let bit = w.trailing_zeros() as usize;
            out[n] = (word_idx * 64 + bit) as u8;
            n += 1;
            w &= w - 1;
        }
    }
    (n > 0).then_some((n as u8, out))
}

fn compile_exec_insts(prog: &PegProgram) -> Vec<ExecInstr> {
    let insts = &prog.insts;
    let mut out: Vec<ExecInstr> = insts
        .iter()
        .map(|&inst| match inst {
            PegInstr::SimdSpan(c, m) => ExecInstr::ShuftiSpan(c, m),
            PegInstr::Span(c, m) => {
                let cls = &prog.classes[c as usize];
                if cls.negated
                    && let Some((n, bs)) = extract_small_ascii_set(cls)
                {
                    ExecInstr::SkipToBytes(n, bs, m, c)
                } else {
                    ExecInstr::Raw(inst)
                }
            }
            other => ExecInstr::Raw(other),
        })
        .collect();

    let len = insts.len();
    for pc in 0..len.saturating_sub(5) {
        let p = pc as u32;
        if insts[pc] == PegInstr::Choice(p + 6, 0)
            && insts[pc + 1] == PegInstr::Choice(p + 4, 2)
            && insts[pc + 3] == PegInstr::FailTwice
            && insts[pc + 4] == PegInstr::Any
            && insts[pc + 5] == PegInstr::PartialCommit(p + 1)
        {
            match insts[pc + 2] {
                PegInstr::Char(b0) if b0 < 128 => {
                    out[pc] = ExecInstr::SkipLoop(1, [b0, 0, 0], p + 6)
                }
                PegInstr::Charset(c) => {
                    let cls = &prog.classes[c as usize];
                    if !cls.negated
                        && let Some((n, bs)) = extract_small_ascii_set(cls)
                    {
                        out[pc] = ExecInstr::SkipLoop(n, bs, p + 6);
                    }
                }
                _ => {}
            }
        }
    }
    out
}

fn is_ascii_digit_class(cls: &CharClass) -> bool {
    cls.is_ascii_only() && cls.ascii == [0x03FF_0000_0000_0000, 0]
}

fn compile_linear_plan(prog: &PegProgram, exec_insts: &[ExecInstr]) -> Option<LinearPlan> {
    use ExecInstr as E;
    use PegInstr as I;
    const MAX_INLINE_DEPTH: usize = 8;

    let nf = prog.fields.len();
    if prog.skip_pc.is_some()
        || prog.memo_count > 0
        || nf == 0
        || nf > MAX_LINEAR_FIELDS
        || (prog.entry_rule as usize) >= prog.rules.len()
    {
        return None;
    }

    let (mut raw_ops, mut cap_fields) = (Vec::new(), Vec::new());
    let (mut step_count, mut cap_count, mut depth_needed, mut seen_mask) =
        (0u64, 0usize, 1usize, 0u32);
    let (mut in_obj, mut obj_closed) = (false, false);
    let mut open_field: Option<(u16, CoerceKind, usize)> = None;
    let mut inner_unnamed: Option<(CoerceKind, Option<usize>)> = None;
    let mut inline_stack: Vec<(u16, usize)> = Vec::new();
    let mut cur_rule = prog.entry_rule;
    let mut pc = prog.rules[cur_rule as usize].entry_pc as usize;

    while pc < exec_insts.len() {
        step_count += 1;
        if step_count > 2048 {
            return None;
        }
        let inst = exec_insts[pc];
        if (obj_closed && !matches!(inst, E::Raw(I::Return)))
            || (matches!(inner_unnamed, Some((_, Some(_))))
                && !matches!(inst, E::Raw(I::Return | I::CloseCap)))
        {
            return None;
        }
        match inst {
            E::Raw(I::Return) => {
                if let Some((prev_rule, ret_pc)) = inline_stack.pop() {
                    (cur_rule, pc) = (prev_rule, ret_pc);
                    continue;
                }
                if open_field.is_some() || inner_unnamed.is_some() || (in_obj && !obj_closed) {
                    return None;
                }
                break;
            }
            E::Raw(I::Call(rid)) => {
                if inline_stack.len() >= MAX_INLINE_DEPTH
                    || (rid as usize) >= prog.rules.len()
                    || rid == cur_rule
                    || inline_stack.iter().any(|&(r, _)| r == rid)
                {
                    return None;
                }
                inline_stack.push((cur_rule, pc + 1));
                depth_needed = depth_needed.max(1 + inline_stack.len());
                (cur_rule, pc) = (rid, prog.rules[rid as usize].entry_pc as usize);
                continue;
            }
            E::Raw(I::OpenObj) => {
                if in_obj || !raw_ops.is_empty() || open_field.is_some() || !inline_stack.is_empty()
                {
                    return None;
                }
                (in_obj, cap_count) = (true, cap_count + 1);
            }
            E::Raw(I::CloseContainer) => {
                if !in_obj || obj_closed || open_field.is_some() || !inline_stack.is_empty() {
                    return None;
                }
                (obj_closed, cap_count) = (true, cap_count + 1);
            }
            E::Raw(I::OpenCap(fi, coerce)) => {
                if fi == UNNAMED_FIELD {
                    let (_, _, ops_at_open) = open_field?;
                    if inner_unnamed.is_some() || raw_ops.len() != ops_at_open {
                        return None;
                    }
                    inner_unnamed = Some((coerce, None));
                } else {
                    if open_field.is_some()
                        || (fi as usize) >= nf
                        || (seen_mask & (1u32 << fi)) != 0
                    {
                        return None;
                    }
                    seen_mask |= 1u32 << fi;
                    raw_ops.push(LinearOp::OpenCap);
                    open_field = Some((fi, coerce, raw_ops.len()));
                }
                cap_count += 1;
            }
            E::Raw(I::CloseCap) => {
                if let Some((inner_c, None)) = inner_unnamed {
                    inner_unnamed = Some((inner_c, Some(raw_ops.len())));
                } else {
                    let (fi, outer_c, _) = open_field.take()?;
                    let eff_c = match inner_unnamed.take() {
                        None => outer_c,
                        Some((ic, Some(cl))) if cl == raw_ops.len() => match (outer_c, ic) {
                            (CoerceKind::None, c) | (c, CoerceKind::None) => c,
                            (a, b) if a == b => a,
                            _ => return None,
                        },
                        _ => return None,
                    };
                    cap_fields.push((fi, eff_c));
                    raw_ops.push(LinearOp::CloseCap(fi, eff_c));
                }
            }
            E::Raw(I::Char(b)) => raw_ops.push(LinearOp::Char(b)),
            E::Raw(I::Literal(o, l)) => {
                let lit = prog.literal_bytes(o, l);
                raw_ops.push(if (8..=16).contains(&lit.len()) {
                    LinearOp::Lit8To16(
                        u64::from_ne_bytes(lit[..8].try_into().unwrap()),
                        u64::from_ne_bytes(lit[lit.len() - 8..].try_into().unwrap()),
                        lit.len() as u8,
                        u8::MAX,
                    )
                } else if lit.len() < 8 {
                    let mut buf = [0u8; 8];
                    buf[..lit.len()].copy_from_slice(lit);
                    LinearOp::LitSmall(buf, lit.len() as u8, u8::MAX)
                } else {
                    LinearOp::Literal(o, l, u8::MAX)
                });
            }
            E::ShuftiSpan(c, m) => raw_ops.push(LinearOp::ShuftiSpan(c, m)),
            E::SkipToBytes(n, bs, m, c) => raw_ops.push(LinearOp::Skip(n, bs, m, c)),
            _ => return None,
        }
        pc += 1;
    }

    if cap_fields.is_empty() || !inline_stack.is_empty() {
        return None;
    }

    // Pass 2: Peephole-fuse capture spans, ASCII digit ints, and span+delimiter pairs.
    use LinearOp as L;
    let (mut ops, mut i) = (Vec::with_capacity(raw_ops.len()), 0usize);
    while i < raw_ops.len() {
        let (fused, step) = match raw_ops[i..] {
            [L::OpenCap, L::ShuftiSpan(c, m), L::CloseCap(fi, coerce), ..] => (
                if coerce == CoerceKind::Int && is_ascii_digit_class(&prog.classes[c as usize]) {
                    L::CapUint(fi, m)
                } else {
                    L::CapShufti(fi, coerce, c, m)
                },
                3,
            ),
            [
                L::OpenCap,
                L::Skip(n, bs, m, c),
                L::CloseCap(fi, coerce),
                ..,
            ] => (L::CapSkip(fi, coerce, n, bs, m, c), 3),
            [L::ShuftiSpan(c, m), L::Char(delim), ..] => (L::ShuftiSpanChar(c, m, delim), 2),
            [op, ..] => (op, 1),
            [] => break,
        };
        ops.push(fused);
        i += step;
    }

    // Pass 3: Resolve each captured field key to zero-copy `SrcLit` or packed `key_arena`.
    let (mut key_arena, mut cap_order, mut next_lit_slot) =
        (Vec::new(), Vec::with_capacity(cap_fields.len()), 0u8);
    for &(fi, coerce) in &cap_fields {
        let kb = prog.fields[fi as usize].name.as_bytes();
        let flags = ascii_flag(kb);
        let key_src = ops.iter_mut().find_map(|op| {
            let mut tmp16 = [0u8; 16];
            let (lit_bytes, slot_ref): (&[u8], &mut u8) = match op {
                L::Lit8To16(w0, w1, len, slot) => {
                    let l = usize::from(*len);
                    tmp16[..8].copy_from_slice(&w0.to_ne_bytes());
                    tmp16[l - 8..l].copy_from_slice(&w1.to_ne_bytes());
                    (&tmp16[..l], slot)
                }
                L::LitSmall(buf, len, slot) => (&buf[..usize::from(*len)], slot),
                L::Literal(o, l, slot) => (prog.literal_bytes(*o, *l), slot),
                _ => return None,
            };
            let sub_off = (!kb.is_empty())
                .then(|| lit_bytes.windows(kb.len()).position(|w| w == kb))
                .flatten()?;
            let lit_slot = if *slot_ref != u8::MAX {
                *slot_ref
            } else if (next_lit_slot as usize) < MAX_LINEAR_FIELDS {
                let s = next_lit_slot;
                (next_lit_slot, *slot_ref) = (s + 1, s);
                s
            } else {
                return None;
            };
            Some(LinearKeySrc::SrcLit {
                lit_slot,
                sub_off: sub_off as u32,
                len: kb.len() as u32,
                flags,
            })
        });
        let key = key_src.unwrap_or_else(|| {
            let off = key_arena.len() as u32;
            key_arena.extend_from_slice(kb);
            LinearKeySrc::Arena {
                off,
                len: kb.len() as u32,
                flags: flags | node_flags::IN_ARENA,
            }
        });
        cap_order.push(LinearFieldOut {
            field_idx: fi,
            coerce,
            key,
        });
    }

    let full_mask = if nf == 32 { u32::MAX } else { (1u32 << nf) - 1 };
    Some(LinearPlan {
        ops,
        cap_order,
        key_arena,
        step_count,
        cap_count,
        depth_needed,
        all_fields_present: seen_mask == full_mask,
    })
}

fn match_class_at(inp: &[u8], pos: usize, cls: &CharClass) -> Option<usize> {
    let &b = inp.get(pos)?;
    if b < 128 {
        return cls.matches_ascii(b).then_some(1);
    }
    let w = utf8_char_width(inp, pos)?;
    let c = core::str::from_utf8(&inp[pos..pos + w])
        .ok()?
        .chars()
        .next()?;
    cls.matches_char(c).then_some(w)
}

fn utf8_char_width(inp: &[u8], pos: usize) -> Option<usize> {
    let w = match *inp.get(pos)? {
        0..=127 => return Some(1),
        0xC0..=0xDF => 2,
        0xE0..=0xEF => 3,
        0xF0..=0xF7 => 4,
        _ => return None,
    };
    core::str::from_utf8(inp.get(pos..pos + w)?).ok().map(|_| w)
}

pub use crate::model::offset_to_line_col;

fn esc_byte(b: u8) -> String {
    match b {
        b'\n' => String::from("\\n"),
        b'\r' => String::from("\\r"),
        b'\t' => String::from("\\t"),
        0x20..=0x7E => String::from(b as char),
        _ => format!("\\x{b:02X}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::NeverCancel;
    use crate::ir::auto::{CapField, FirstSet, PegRuleInfo};
    use crate::model::columnar::BufferBackingList;

    #[test]
    fn mixed_const_str_and_outline_capture_preserves_buffer_indices() {
        // Row 0 emits a >12B ConstVal::Str on 'A'; row 1 captures a >12B slice on 'B'.
        let long_const = "constant_string_exceeding_inline_len";
        let prog = PegProgram {
            rules: vec![PegRuleInfo {
                name: String::from("entry"),
                entry_pc: 0,
                is_lexical: true,
                is_silent: false,
                emits_captures: true,
                memo_slot: None,
                first: FirstSet::EMPTY,
            }],
            entry_rule: 0,
            skip_rule: None,
            skip_pc: None,
            insts: vec![
                PegInstr::Choice(4, 0),
                PegInstr::Char(b'A'),
                PegInstr::EmitConst(0, 0),
                PegInstr::Commit(10),
                PegInstr::Char(b'B'),
                PegInstr::OpenCap(0, CoerceKind::Str),
                PegInstr::Choice(9, 0),
                PegInstr::Any,
                PegInstr::PartialCommit(7),
                PegInstr::CloseCap,
                PegInstr::Return,
            ],
            bytes: Vec::new(),
            classes: Vec::new(),
            regexes: Vec::new(),
            fields: vec![CapField {
                name: String::from("v"),
                ty: LogicalType::Utf8,
                coerce: CoerceKind::Str,
                embed: None,
            }],
            consts: vec![ConstVal::Str(String::from(long_const))],
            memo_count: 0,
            auto_cuts: 0,
            embeds: Vec::new(),
            post_embeds: Vec::new(),
            embed_fields: Box::new([]),
        };
        let eng = Arc::new(PegEngine::new(prog).unwrap());
        let src = b"A\nBcaptured_slice_exceeding_inline_len\n";
        let bs = PegBatchSource::new(eng, src, PegBatchOptions::default());
        let mut m = bs.claim_morsel().unwrap();
        let mut st = bs.new_worker_state();
        let mut batch = VectorBatch::new_with_schema(bs.schema(), 16);
        assert!(
            bs.next_batch(&mut m, &mut st, &mut batch, &NeverCancel)
                .unwrap()
        );
        assert_eq!(batch.raw_len, 2);
        let ColumnData::StringView { views, buffers } = &batch.columns[0].data else {
            panic!("expected StringView");
        };
        let bufs: &[BufferBacking<'_>] = match buffers {
            BufferBackingList::Empty => &[],
            BufferBackingList::One(b) => core::slice::from_ref(b),
            BufferBackingList::Many(v) => v.as_slice(),
        };
        assert_eq!(views[0].as_bytes(bufs), long_const.as_bytes());
        assert_eq!(
            views[1].as_bytes(bufs),
            b"captured_slice_exceeding_inline_len"
        );
    }

    #[test]
    fn parse_to_tape_handles_deep_nesting_without_stack_overflow() {
        // Grammar: expr <- '(' @[ expr ] ')' / 'x'
        let prog = PegProgram {
            rules: vec![PegRuleInfo {
                name: String::from("expr"),
                entry_pc: 0,
                is_lexical: true,
                is_silent: false,
                emits_captures: true,
                memo_slot: None,
                first: FirstSet::EMPTY,
            }],
            entry_rule: 0,
            skip_rule: None,
            skip_pc: None,
            insts: vec![
                PegInstr::Choice(7, 0),
                PegInstr::Char(b'('),
                PegInstr::OpenArr,
                PegInstr::Call(0),
                PegInstr::CloseContainer,
                PegInstr::Char(b')'),
                PegInstr::Commit(8),
                PegInstr::Char(b'x'),
                PegInstr::Return,
            ],
            bytes: Vec::new(),
            classes: Vec::new(),
            regexes: Vec::new(),
            fields: Vec::new(),
            consts: Vec::new(),
            memo_count: 0,
            auto_cuts: 0,
            embeds: Vec::new(),
            post_embeds: Vec::new(),
            embed_fields: Box::new([]),
        };
        let eng = PegEngine::new(prog).unwrap();
        let depth = 3_000usize;
        let mut input = Vec::with_capacity(depth * 2 + 1);
        input.resize(depth, b'(');
        input.push(b'x');
        input.resize(depth * 2 + 1, b')');
        let mut sc = PegScratch::new();
        let res = eng
            .parse_to_tape(&input, false, &PegLimits::default(), &mut sc)
            .unwrap();
        assert_eq!(res.end_pos, input.len());
        assert_eq!(res.tape.nodes()[0].kind(), Some(NodeKind::Array));
    }

    #[test]
    fn peg_error_source_and_display() {
        let re_err = PegError::Regex(RegexError::Syntax(String::from("bad")));
        assert!(core::error::Error::source(&re_err).is_some());
        let lim_err = PegError::LimitExceeded(PegStatus::StepsLimit);
        assert!(core::error::Error::source(&lim_err).is_none());
        let msg = alloc::format!("{lim_err}");
        assert!(msg.contains("step budget"), "unexpected display: {msg}");
    }

    fn kv_test_engine() -> Arc<PegEngine> {
        // Grammar: k: [^=]+ '=' v: [0-9]+ :int
        let mut eq_cls = CharClass {
            negated: true,
            ..CharClass::default()
        };
        eq_cls.ascii[(b'=' >> 6) as usize] |= 1u64 << (b'=' & 63);
        let mut dig_cls = CharClass::default();
        for b in b'0'..=b'9' {
            dig_cls.ascii[(b >> 6) as usize] |= 1u64 << (b & 63);
        }
        let prog = PegProgram {
            rules: vec![PegRuleInfo {
                name: String::from("line"),
                entry_pc: 0,
                is_lexical: true,
                is_silent: false,
                emits_captures: true,
                memo_slot: None,
                first: FirstSet::EMPTY,
            }],
            entry_rule: 0,
            skip_rule: None,
            skip_pc: None,
            insts: vec![
                PegInstr::OpenCap(0, CoerceKind::Str),
                PegInstr::Span(0, 1),
                PegInstr::CloseCap,
                PegInstr::Char(b'='),
                PegInstr::OpenCap(1, CoerceKind::Int),
                PegInstr::SimdSpan(1, 1),
                PegInstr::CloseCap,
                PegInstr::Return,
            ],
            bytes: Vec::new(),
            classes: vec![eq_cls, dig_cls],
            regexes: Vec::new(),
            fields: vec![
                CapField {
                    name: String::from("k"),
                    ty: LogicalType::Utf8,
                    coerce: CoerceKind::Str,
                    embed: None,
                },
                CapField {
                    name: String::from("v"),
                    ty: LogicalType::Int64,
                    coerce: CoerceKind::Int,
                    embed: None,
                },
            ],
            consts: Vec::new(),
            memo_count: 0,
            auto_cuts: 0,
            embeds: Vec::new(),
            post_embeds: Vec::new(),
            embed_fields: Box::new([]),
        };
        Arc::new(PegEngine::new(prog).unwrap())
    }

    #[test]
    fn push_loc_row_preserves_64bit_file_offset() {
        let eng = kv_test_engine();
        let schema = eng.batch_schema(true);
        let mut batch = VectorBatch::new_with_schema(&schema, 4);
        let big_off = (1u64 << 32) + 123;
        push_loc_row(&mut batch, 2, 0, big_off, 10, 7);
        let ColumnData::Struct { fields, len } = &batch.columns[2].data else {
            panic!("expected _loc Struct");
        };
        assert_eq!(*len, 1);
        let ColumnData::FlatI64(offs) = &fields[0].1.data else {
            panic!("expected FlatI64 offset");
        };
        assert_eq!(offs[0], big_off as i64);
    }

    #[test]
    fn linear_plan_obj_call_and_direct_tape_match_vm_exactly() {
        // Simulates `{ [0-9]+ ' status=' status: num ' latency_ms=' lat: num }; num := [0-9]+ :int`
        let mut dig_cls = CharClass::default();
        for b in b'0'..=b'9' {
            dig_cls.ascii[(b >> 6) as usize] |= 1u64 << (b & 63);
        }
        let mut bytes = Vec::new();
        let o0 = bytes.len() as u32;
        bytes.extend_from_slice(b" status=");
        let o1 = bytes.len() as u32;
        bytes.extend_from_slice(b" latency_ms=");
        let prog = PegProgram {
            rules: vec![
                PegRuleInfo {
                    name: String::from("line"),
                    entry_pc: 0,
                    is_lexical: false,
                    is_silent: false,
                    emits_captures: true,
                    memo_slot: None,
                    first: FirstSet::EMPTY,
                },
                PegRuleInfo {
                    name: String::from("num"),
                    entry_pc: 11,
                    is_lexical: true,
                    is_silent: false,
                    emits_captures: true,
                    memo_slot: None,
                    first: FirstSet::EMPTY,
                },
            ],
            entry_rule: 0,
            skip_rule: None,
            skip_pc: None,
            insts: vec![
                PegInstr::OpenObj,
                PegInstr::SimdSpan(0, 1),
                PegInstr::Literal(o0, 8),
                PegInstr::OpenCap(0, CoerceKind::Int),
                PegInstr::Call(1),
                PegInstr::CloseCap,
                PegInstr::Literal(o1, 12),
                PegInstr::OpenCap(1, CoerceKind::Int),
                PegInstr::Call(1),
                PegInstr::CloseCap,
                PegInstr::CloseContainer,
                PegInstr::Return,
                // rule 1 (`num`)
                PegInstr::OpenCap(UNNAMED_FIELD, CoerceKind::Int),
                PegInstr::SimdSpan(0, 1),
                PegInstr::CloseCap,
                PegInstr::Return,
            ],
            bytes,
            classes: vec![dig_cls],
            regexes: Vec::new(),
            fields: vec![
                CapField {
                    name: String::from("status"),
                    ty: LogicalType::Int64,
                    coerce: CoerceKind::Int,
                    embed: None,
                },
                CapField {
                    name: String::from("lat"),
                    ty: LogicalType::Int64,
                    coerce: CoerceKind::Int,
                    embed: None,
                },
            ],
            consts: Vec::new(),
            memo_count: 0,
            auto_cuts: 0,
            embeds: Vec::new(),
            post_embeds: Vec::new(),
            embed_fields: Box::new([]),
        };
        let mut prog_fixed = prog;
        prog_fixed.rules[1].entry_pc = 12;
        let eng = PegEngine::new(prog_fixed).unwrap();
        let plan = eng.linear_plan.as_ref().expect("linear plan compiled");
        assert!(plan.key_arena.is_empty(), "keys should be zero-copy SrcLit");
        assert!(
            plan.ops
                .iter()
                .any(|op| matches!(op, LinearOp::CapUint(..)))
        );

        let line = b"42 status=503 latency_ms=142";
        let mut sc = PegScratch::new();
        let lim = PegLimits::default();
        let fast = eng.parse_to_tape(line, false, &lim, &mut sc).unwrap();
        let m = eng.parse(line, false, &lim, &mut sc).unwrap();
        let slow = eng
            .caps_to_tape(line, m.end_pos, &sc.caps, &sc.cap_ends)
            .unwrap();
        assert_eq!(fast.end_pos, slow.end_pos);
        assert_eq!(fast.spans, slow.spans);
        assert_eq!(fast.tape.to_scalar(0), slow.tape.to_scalar(0));
        assert!(fast.tape.arena().is_empty());

        // Overflow (> i64::MAX) must fail identically via fallback diagnostics.
        let bad = b"42 status=99999999999999999999 latency_ms=1";
        assert!(eng.parse_to_tape(bad, false, &lim, &mut sc).is_err());

        // Arena-key fallback (`kv_test_engine` has no literals matching "k"/"v") must match VM too.
        let kv = kv_test_engine();
        assert!(kv.linear_plan.is_some());
        let kv_in = b"alpha=987654321012345678";
        let kv_fast = kv.parse_to_tape(kv_in, false, &lim, &mut sc).unwrap();
        let kv_m = kv.parse(kv_in, false, &lim, &mut sc).unwrap();
        let kv_slow = kv
            .caps_to_tape(kv_in, kv_m.end_pos, &sc.caps, &sc.cap_ends)
            .unwrap();
        assert_eq!(kv_fast.spans, kv_slow.spans);
        assert_eq!(kv_fast.tape.to_scalar(0), kv_slow.tape.to_scalar(0));
    }
}
