//! Parallel NDJSON, RFC 7464 (`0x1E`), and serial concatenated JSON streaming.

use alloc::vec::Vec;
use core::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

use crate::formats::json::common::{CANCEL_CHECK_INTERVAL, ParseOptions, is_ws};
use crate::formats::json::gaps::MemberGaps;
use crate::formats::json::parser::{parse_with_gaps, parse_with_tier, validate_ndjson_chunk};
use crate::host::{CancelToken, Executor, ReadAt, SyncLock};
use crate::io::{RecordFraming, snap_chunk_end as io_snap_chunk_end};
use crate::kern::{IsaTier, detect_tier};
use crate::model::{ParseError, ParseErrorKind, SourceError, SourceErrorKind, ValidateSink};

/// Default target chunk size (`1 MiB`) for parallel NDJSON / RFC 7464 streams.
pub(super) const DEFAULT_STREAM_CHUNK_SIZE: usize = 1 << 20;

/// Tail overhang read alongside each non-final `ReadAt` chunk so typical NDJSON lines terminate
/// inside the initial `pread` without a second syscall or buffer reallocation.
pub(super) const READ_AT_TAIL_OVERHANG: usize = 4096;

/// Maximum buffered bytes for one snapped NDJSON / RFC 7464 stream chunk (`64 MiB`).
pub(crate) const MAX_STREAM_RECORD_BYTES: usize = 64 * 1024 * 1024;

pub(crate) const RFC7464_RS: u8 = 0x1E;
const WAVE_CHUNKS_PER_WORKER: usize = 4;

/// Multi-record JSON stream framing format.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Framing {
    /// Newline-delimited JSON (NDJSON / JSON Lines): one JSON value per non-blank line.
    Ndjson,
    /// RFC 7464 JSON Text Sequences prefixed by `0x1E` (RS).
    Rfc7464,
    /// Whitespace- or delimiter-separated concatenated JSON values (processed serially).
    Concatenated,
}

/// Optional byte-level prefiltering policy for delimited streams ([`Framing::Ndjson`] and
/// [`Framing::Rfc7464`]).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum PrefilterMode<'a> {
    /// Validate every record strictly according to RFC 8259 before visiting (default).
    #[default]
    Strict,
    /// Skip any raw record slice that contains none of `needles` and no `\` escape byte.
    RelaxedSkip {
        /// Literal byte substrings that force a record to be parsed.
        needles: &'a [&'a [u8]],
    },
}

/// Configuration for streaming JSON validation and parallel chunk processing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StreamOptions<'a> {
    /// Per-record RFC 8259 parsing options (`allow_bom` applies strictly at byte offset `0`).
    pub parse: ParseOptions,
    /// Target byte chunk size for parallel delimited framing (clamped to `>= 1`).
    pub chunk_size: usize,
    /// Optional maximum number of emitted records, enforced deterministically in document order.
    pub limit: Option<u64>,
    /// Maximum number of workers to use (`0` uses `executor.parallelism()`).
    pub max_workers: usize,
    /// Byte-level prefiltering policy (defaults to [`PrefilterMode::Strict`]).
    pub prefilter: PrefilterMode<'a>,
}

impl Default for StreamOptions<'_> {
    #[inline]
    fn default() -> Self {
        Self {
            parse: ParseOptions::default(),
            chunk_size: DEFAULT_STREAM_CHUNK_SIZE,
            limit: None,
            max_workers: 0,
            prefilter: PrefilterMode::Strict,
        }
    }
}

/// Summary counters returned by [`validate_stream`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct StreamStats {
    /// Number of emitted records accepted within [`StreamOptions::limit`].
    pub emitted: u64,
    /// Number of records bypassed by [`PrefilterMode::RelaxedSkip`] in combined chunks.
    pub skipped_prefilter: u64,
}

#[inline(always)]
pub(crate) fn is_all_ws(bytes: &[u8]) -> bool {
    bytes.iter().all(|&b| is_ws(b))
}

#[inline]
fn next_delimited_record(buf: &[u8], pos: &mut usize, is_rs: bool) -> (usize, usize) {
    let delim = if is_rs { RFC7464_RS } else { b'\n' };
    let (s, e, next) = if is_rs {
        let body = *pos + 1;
        let end = memchr::memchr(delim, &buf[body..]).map_or(buf.len(), |r| body + r);
        (body, end, end)
    } else if let Some(rel) = memchr::memchr(delim, &buf[*pos..]) {
        let nl = *pos + rel;
        (
            *pos,
            nl - usize::from(nl > *pos && buf[nl - 1] == b'\r'),
            nl + 1,
        )
    } else {
        (*pos, buf.len(), buf.len())
    };
    *pos = next;
    (s, e)
}

#[inline]
pub(crate) fn check_rfc7464_cut_number(
    rec: &[u8],
    abs_start: u64,
    abs_end: u64,
    tier: IsaTier,
    opts: ParseOptions,
) -> Result<(), ParseError> {
    if rec.last().is_none_or(|&b| is_ws(b)) {
        return Ok(());
    }
    let Some(first_idx) = rec.iter().position(|&b| !is_ws(b)) else {
        return Ok(());
    };
    let first = rec[first_idx];
    if (first != b'-' && !first.is_ascii_digit())
        || !rec[first_idx..]
            .iter()
            .all(|&b| b.is_ascii_digit() || matches!(b, b'-' | b'+' | b'.' | b'e' | b'E'))
    {
        return Ok(());
    }
    Err(match parse_with_tier(rec, &mut ValidateSink, tier, opts) {
        Ok(_) => ParseError::from_u64(abs_end, ParseErrorKind::InvalidNumber),
        Err(mut e) => {
            e.offset = e.offset.saturating_add(abs_start);
            e
        }
    })
}

#[inline(always)]
fn slice_contains_needle_with(
    haystack: &[u8],
    needle: &[u8],
    memchr_fn: impl Fn(&[u8], u8) -> Option<usize>,
) -> bool {
    if needle.is_empty() {
        return true;
    }
    if needle.len() > haystack.len() {
        return false;
    }
    let (first, limit, mut pos) = (needle[0], haystack.len() - needle.len() + 1, 0usize);
    while pos < limit {
        let Some(rel) = memchr_fn(&haystack[pos..limit], first) else {
            return false;
        };
        let at = pos + rel;
        if haystack[at..at + needle.len()] == *needle {
            return true;
        }
        pos = at + 1;
    }
    false
}

#[inline(always)]
fn prefilter_should_skip_with(
    rec: &[u8],
    prefilter: PrefilterMode<'_>,
    memchr_fn: impl Fn(&[u8], u8) -> Option<usize>,
) -> bool {
    let PrefilterMode::RelaxedSkip { needles } = prefilter else {
        return false;
    };
    !needles.is_empty()
        && memchr_fn(rec, b'\\').is_none()
        && !needles
            .iter()
            .any(|n| slice_contains_needle_with(rec, n, &memchr_fn))
}

#[inline]
fn prefilter_should_skip(rec: &[u8], prefilter: PrefilterMode<'_>) -> bool {
    prefilter_should_skip_with(rec, prefilter, |buf, b| memchr::memchr(b, buf))
}

#[cfg(feature = "__columnar")]
#[inline(always)]
pub(crate) unsafe fn prefilter_should_skip_kernel<K: crate::kern::json::JsonKernel>(
    rec: &[u8],
    prefilter: PrefilterMode<'_>,
) -> bool {
    // SAFETY: Caller verified `K`'s ISA features.
    prefilter_should_skip_with(rec, prefilter, |buf, b| unsafe { K::memchr_delim(buf, b) })
}

#[inline]
pub(crate) fn snap_chunk_end(
    src: &[u8],
    start: usize,
    chunk_size: usize,
    framing: Framing,
) -> usize {
    let target = start.saturating_add(chunk_size);
    match framing {
        Framing::Ndjson => io_snap_chunk_end(src, target, RecordFraming::Newline),
        Framing::Rfc7464 => io_snap_chunk_end(src, target, RecordFraming::RecordSeparator),
        Framing::Concatenated => src.len(),
    }
}

struct ChunkOutcome {
    chunk_seq: usize,
    end_offset: usize,
    emitted: u64,
    skipped_prefilter: u64,
    trailing_error: Option<ParseError>,
}

struct PrefixTracker {
    done: Vec<Option<(u64, usize)>>,
    next_rel: usize,
    prefix_emitted: u64,
}

impl PrefixTracker {
    fn new(wave_cap: usize) -> Self {
        Self {
            done: alloc::vec![None; wave_cap],
            next_rel: 0,
            prefix_emitted: 0,
        }
    }

    fn record(&mut self, rel: usize, emitted: u64, end_off: usize, rem_lim: u64) -> Option<usize> {
        if let Some(slot) = self.done.get_mut(rel) {
            *slot = Some((emitted, end_off));
        }
        while let Some(Some((cnt, end))) = self.done.get(self.next_rel).copied() {
            self.prefix_emitted = self.prefix_emitted.saturating_add(cnt);
            self.next_rel += 1;
            if self.prefix_emitted >= rem_lim {
                return Some(end);
            }
        }
        None
    }
}

#[allow(clippy::too_many_arguments)]
fn validate_delimited_chunk(
    src: &[u8],
    chunk_seq: usize,
    chunk_start: usize,
    chunk_end: usize,
    framing: Framing,
    record_opts: ParseOptions,
    limit: Option<u64>,
    prefilter: PrefilterMode<'_>,
    tier: IsaTier,
    gaps: &mut MemberGaps,
    cancel: &dyn CancelToken,
) -> ChunkOutcome {
    gaps.reset();
    let chunk_slice = &src[chunk_start..chunk_end];
    let (mut emitted, mut skipped_prefilter, mut iters, mut trailing_error) = (0, 0, 0u64, None);
    let (mut pos, is_rs) = (0usize, framing == Framing::Rfc7464);

    while pos < chunk_slice.len() {
        if (iters & (CANCEL_CHECK_INTERVAL - 1)) == 0 && cancel.is_cancelled() {
            trailing_error = Some(ParseError::new(
                chunk_start + pos,
                ParseErrorKind::Cancelled,
            ));
            break;
        }
        iters += 1;
        let (rel_s, rel_e) = next_delimited_record(chunk_slice, &mut pos, is_rs);
        let rec = &chunk_slice[rel_s..rel_e];
        if is_all_ws(rec) {
            continue;
        }
        if prefilter_should_skip(rec, prefilter) {
            skipped_prefilter += 1;
            continue;
        }
        let abs_s = (chunk_start + rel_s) as u64;
        if is_rs
            && let Err(e) = check_rfc7464_cut_number(
                rec,
                abs_s,
                (chunk_start + rel_e) as u64,
                tier,
                record_opts,
            )
        {
            trailing_error = Some(e);
            break;
        }
        match parse_with_gaps(
            chunk_slice,
            rel_s,
            rel_e,
            gaps,
            &mut ValidateSink,
            tier,
            record_opts,
        ) {
            Ok(_) => {
                emitted += 1;
                if limit.is_some_and(|lim| emitted >= lim) {
                    break;
                }
            }
            Err(mut e) => {
                e.offset = e.offset.saturating_add(abs_s);
                trailing_error = Some(e);
                break;
            }
        }
    }

    ChunkOutcome {
        chunk_seq,
        end_offset: chunk_end,
        emitted,
        skipped_prefilter,
        trailing_error,
    }
}

fn validate_concatenated(
    src: &[u8],
    start_off: usize,
    opts: StreamOptions<'_>,
    tier: IsaTier,
    cancel: &dyn CancelToken,
) -> Result<StreamStats, ParseError> {
    let (mut emitted, mut iters, mut pos) = (0u64, 0u64, start_off);
    let rec_opts = ParseOptions {
        max_depth: opts.parse.max_depth,
        allow_bom: false,
        allow_trailing: true,
    };

    loop {
        while pos < src.len() && is_ws(src[pos]) {
            pos += 1;
        }
        if pos >= src.len() {
            return Ok(StreamStats {
                emitted,
                skipped_prefilter: 0,
            });
        }
        if (iters & (CANCEL_CHECK_INTERVAL - 1)) == 0 && cancel.is_cancelled() {
            return Err(ParseError::new(pos, ParseErrorKind::Cancelled));
        }
        iters += 1;
        match parse_with_tier(&src[pos..], &mut ValidateSink, tier, rec_opts) {
            Ok(consumed) => {
                let Some(step) = usize::try_from(consumed)
                    .ok()
                    .filter(|&s| s > 0 && s <= src.len() - pos)
                else {
                    return Err(ParseError::new(pos, ParseErrorKind::UnexpectedByte));
                };
                pos += step;
                emitted += 1;
                if opts.limit.is_some_and(|lim| emitted >= lim) {
                    return Ok(StreamStats {
                        emitted,
                        skipped_prefilter: 0,
                    });
                }
            }
            Err(mut e) => {
                e.offset = e.offset.saturating_add(pos as u64);
                return Err(e);
            }
        }
    }
}

const PAR_STREAM_MIN_BYTES: usize = 256 * 1024;

fn wave_chunking(
    rem_len: usize,
    opts: StreamOptions<'_>,
    exec: &dyn Executor,
    div_mult: usize,
) -> (usize, usize) {
    let (base, avail) = (opts.chunk_size.max(1), exec.parallelism().max(1));
    let workers = if opts.max_workers == 0 {
        avail
    } else {
        opts.max_workers.min(avail).max(1)
    };
    if workers > 1 && base == DEFAULT_STREAM_CHUNK_SIZE && rem_len < PAR_STREAM_MIN_BYTES {
        return (1, base);
    }
    let chunk_size = if workers > 1 && base == DEFAULT_STREAM_CHUNK_SIZE {
        rem_len
            .div_ceil(workers.saturating_mul(div_mult).max(1))
            .clamp(64 * 1024, base)
    } else {
        base
    };
    (workers, chunk_size)
}

fn run_wave<A>(
    ctx: (
        &[u8],
        Framing,
        usize,
        usize,
        &dyn Executor,
        &dyn CancelToken,
    ),
    wave_start: usize,
    spans_buf: &mut [(usize, usize)],
    init: impl Fn() -> A + Sync,
    run_one: impl Fn(usize, usize, usize, &mut MemberGaps, &mut usize, &mut A, &AtomicUsize) -> bool
    + Sync,
    finish: impl Fn(A) + Sync,
) -> (usize, usize) {
    let (src, framing, chunk_size, workers, exec, cancel) = ctx;
    let (mut n, mut cut_pos) = (0usize, wave_start);
    while cut_pos < src.len() && n < spans_buf.len() {
        let cut_end = snap_chunk_end(src, cut_pos, chunk_size, framing);
        spans_buf[n] = (cut_pos, cut_end);
        n += 1;
        cut_pos = cut_end;
    }
    let spans = &spans_buf[..n];
    let (next_idx, stop_offset) = (AtomicUsize::new(0), AtomicUsize::new(usize::MAX));
    exec.run_parallel(workers.min(n), &|_, _| {
        let (mut gaps, mut prev_end, mut acc) = (MemberGaps::new(), wave_start, init());
        while !cancel.is_cancelled() {
            let rel = next_idx.fetch_add(1, Ordering::Relaxed);
            if rel >= n || spans[rel].0 >= stop_offset.load(Ordering::Relaxed) {
                break;
            }
            let (s, e) = spans[rel];
            if !run_one(rel, s, e, &mut gaps, &mut prev_end, &mut acc, &stop_offset) {
                break;
            }
        }
        finish(acc);
    });
    (n, cut_pos)
}

#[allow(clippy::too_many_arguments)]
fn run_delimited_stream<R>(
    src: &[u8],
    framing: Framing,
    start_off: usize,
    opts: StreamOptions<'_>,
    fast_ndjson_validate: bool,
    executor: &dyn Executor,
    cancel: &dyn CancelToken,
    run_chunk: R,
) -> Result<StreamStats, ParseError>
where
    R: Fn(usize, usize, usize, Option<u64>, &mut MemberGaps, &mut usize) -> ChunkOutcome + Sync,
{
    let rem_len = src.len().saturating_sub(start_off);
    let (workers, chunk_size) = wave_chunking(
        rem_len,
        opts,
        executor,
        1 + usize::from(opts.limit.is_some()),
    );
    let (mut stats, mut covered_end) = (StreamStats::default(), start_off);
    let apply = |chunk: ChunkOutcome, stats: &mut StreamStats, covered: &mut usize| {
        if let Some(lim) = opts.limit {
            let rem = lim.saturating_sub(stats.emitted);
            if chunk.emitted >= rem {
                stats.emitted += rem;
                stats.skipped_prefilter += chunk.skipped_prefilter;
                return Some(Ok(*stats));
            }
        }
        stats.emitted += chunk.emitted;
        stats.skipped_prefilter += chunk.skipped_prefilter;
        *covered = chunk.end_offset;
        chunk.trailing_error.map(Err)
    };

    if workers == 1 || rem_len <= chunk_size {
        let (mut gaps, mut prev_end, mut pos, mut seq) =
            (MemberGaps::new(), start_off, start_off, 0usize);
        while pos < src.len() {
            if cancel.is_cancelled() {
                return Err(ParseError::new(pos, ParseErrorKind::Cancelled));
            }
            let end = if fast_ndjson_validate && workers == 1 {
                src.len()
            } else {
                snap_chunk_end(src, pos, chunk_size, framing)
            };
            let rem = opts.limit.map(|lim| lim.saturating_sub(stats.emitted));
            if let Some(res) = apply(
                run_chunk(seq, pos, end, rem, &mut gaps, &mut prev_end),
                &mut stats,
                &mut covered_end,
            ) {
                return res;
            }
            (pos, seq) = (end, seq + 1);
        }
        return Ok(stats);
    }

    let wave_cap = workers.saturating_mul(WAVE_CHUNKS_PER_WORKER).max(4);
    let (mut wave_start, mut wave_seq, mut wave_spans) =
        (start_off, 0usize, alloc::vec![(0usize, 0usize); wave_cap]);
    while wave_start < src.len() {
        if cancel.is_cancelled() {
            return Err(ParseError::new(covered_end, ParseErrorKind::Cancelled));
        }
        let rem_limit = opts.limit.map(|lim| lim.saturating_sub(stats.emitted));
        let prefix = rem_limit.map(|_| SyncLock::new(PrefixTracker::new(wave_cap)));
        let completed = SyncLock::new(Vec::with_capacity(wave_cap));
        let (num_chunks, next_start) = run_wave(
            (src, framing, chunk_size, workers, executor, cancel),
            wave_start,
            &mut wave_spans,
            || Vec::with_capacity(WAVE_CHUNKS_PER_WORKER),
            |rel, s, e, gaps, prev_end, local, stop| {
                let outcome = run_chunk(wave_seq + rel, s, e, rem_limit, gaps, prev_end);
                if let Some(err) = outcome.trailing_error {
                    stop.fetch_min(usize::try_from(err.offset).unwrap_or(e), Ordering::Relaxed);
                } else if let Some(lim) = rem_limit {
                    let cut = if outcome.emitted >= lim {
                        Some(e)
                    } else {
                        prefix
                            .as_ref()
                            .and_then(|t| t.with(|t| t.record(rel, outcome.emitted, e, lim)))
                    };
                    if let Some(c) = cut {
                        stop.fetch_min(c, Ordering::Relaxed);
                    }
                }
                local.push(outcome);
                true
            },
            |local| {
                if !local.is_empty() {
                    completed.with(|all| all.extend(local));
                }
            },
        );
        let mut chunks = completed.into_inner();
        if chunks.is_empty() {
            return Err(ParseError::new(covered_end, ParseErrorKind::Cancelled));
        }
        crate::model::sort_by_cold(&mut chunks, &mut |a, b| a.chunk_seq.cmp(&b.chunk_seq));
        for chunk in chunks {
            if let Some(res) = apply(chunk, &mut stats, &mut covered_end) {
                return res;
            }
        }
        if covered_end < next_start {
            return Err(ParseError::new(covered_end, ParseErrorKind::Cancelled));
        }
        (wave_start, wave_seq) = (next_start, wave_seq + num_chunks);
    }
    Ok(stats)
}

#[inline]
pub(crate) fn stream_start_offset(
    src: &[u8],
    framing: Framing,
    opts: StreamOptions<'_>,
    cancel: &dyn CancelToken,
) -> Result<Option<usize>, ParseError> {
    if opts.limit == Some(0) {
        return Ok(None);
    }
    let mut start = if opts.parse.allow_bom && src.starts_with(&[0xEF, 0xBB, 0xBF]) {
        3
    } else {
        0
    };
    if start >= src.len() {
        return Ok(None);
    }
    if cancel.is_cancelled() {
        return Err(ParseError::new(start, ParseErrorKind::Cancelled));
    }
    if framing == Framing::Rfc7464 {
        while start < src.len() && is_ws(src[start]) {
            start += 1;
        }
        if start >= src.len() {
            return Ok(None);
        }
        if src[start] != RFC7464_RS {
            return Err(ParseError::new(start, ParseErrorKind::UnexpectedByte));
        }
    }
    Ok(Some(start))
}

#[inline]
pub(crate) fn per_record_parse_options(opts: StreamOptions<'_>) -> ParseOptions {
    ParseOptions {
        max_depth: opts.parse.max_depth,
        allow_bom: false,
        allow_trailing: false,
    }
}

#[inline]
#[allow(clippy::too_many_arguments)]
fn validate_ndjson_span(
    src: &[u8],
    c_start: usize,
    c_end: usize,
    gaps: &mut MemberGaps,
    prev_end: &mut usize,
    tier: IsaTier,
    record_opts: ParseOptions,
    limit: Option<u64>,
    cancel: &dyn CancelToken,
) -> (u64, Option<ParseError>) {
    let (slice, range, base) = if src.len() <= u32::MAX as usize {
        gaps.prepare_chunk(*prev_end, c_start);
        *prev_end = c_end;
        (src, c_start..c_end, 0)
    } else {
        gaps.reset();
        (&src[c_start..c_end], 0..(c_end - c_start), c_start)
    };
    validate_ndjson_chunk(slice, range, base, gaps, tier, record_opts, limit, cancel)
}

/// Zero-allocation parallel NDJSON validator for unbounded streams (`opts.limit.is_none()`).
fn validate_ndjson_unbounded(
    src: &[u8],
    start_off: usize,
    opts: StreamOptions<'_>,
    record_opts: ParseOptions,
    tier: IsaTier,
    executor: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<StreamStats, ParseError> {
    let rem_len = src.len().saturating_sub(start_off);
    let (workers, chunk_size) = wave_chunking(rem_len, opts, executor, WAVE_CHUNKS_PER_WORKER);
    if workers == 1 || rem_len <= chunk_size {
        let (mut gaps, mut prev_end) = (MemberGaps::new(), start_off);
        let (emitted, err) = validate_ndjson_span(
            src,
            start_off,
            src.len(),
            &mut gaps,
            &mut prev_end,
            tier,
            record_opts,
            None,
            cancel,
        );
        return err.map_or(
            Ok(StreamStats {
                emitted,
                skipped_prefilter: 0,
            }),
            Err,
        );
    }

    const MAX_SPANS: usize = 128;
    let wave_cap = workers
        .saturating_mul(WAVE_CHUNKS_PER_WORKER)
        .clamp(4, MAX_SPANS);
    let (mut spans, mut wave_start, mut total_emitted) =
        ([(0usize, 0usize); MAX_SPANS], start_off, 0u64);
    while wave_start < src.len() {
        if cancel.is_cancelled() {
            return Err(ParseError::new(wave_start, ParseErrorKind::Cancelled));
        }
        let (done, wave_emitted) = (AtomicUsize::new(0), AtomicU64::new(0));
        let earliest_err: SyncLock<Option<ParseError>> = SyncLock::new(None);
        let (num_chunks, cut_pos) = run_wave(
            (src, Framing::Ndjson, chunk_size, workers, executor, cancel),
            wave_start,
            &mut spans[..wave_cap],
            || (0u64, 0usize),
            |_, s, e, gaps, prev_end, (em_acc, dn_acc), stop| {
                let (em, err) = validate_ndjson_span(
                    src,
                    s,
                    e,
                    gaps,
                    prev_end,
                    tier,
                    record_opts,
                    None,
                    cancel,
                );
                if let Some(err) = err {
                    stop.fetch_min(usize::try_from(err.offset).unwrap_or(e), Ordering::Relaxed);
                    earliest_err.with(|slot| {
                        if slot.is_none_or(|cur| {
                            err.offset < cur.offset
                                || (err.offset == cur.offset
                                    && cur.kind == ParseErrorKind::Cancelled
                                    && err.kind != ParseErrorKind::Cancelled)
                        }) {
                            *slot = Some(err);
                        }
                    });
                    return false;
                }
                *em_acc += em;
                *dn_acc += 1;
                true
            },
            |(em, dn)| {
                if em > 0 {
                    wave_emitted.fetch_add(em, Ordering::Relaxed);
                }
                if dn > 0 {
                    done.fetch_add(dn, Ordering::Relaxed);
                }
            },
        );
        if let Some(err) = earliest_err.into_inner() {
            return Err(err);
        }
        if done.load(Ordering::Relaxed) < num_chunks {
            return Err(ParseError::new(wave_start, ParseErrorKind::Cancelled));
        }
        total_emitted += wave_emitted.load(Ordering::Relaxed);
        wave_start = cut_pos;
    }
    Ok(StreamStats {
        emitted: total_emitted,
        skipped_prefilter: 0,
    })
}

/// Validates an NDJSON, RFC 7464, or concatenated JSON stream using an explicit [`IsaTier`].
#[doc(hidden)]
#[inline]
pub fn validate_stream_with_tier(
    src: &[u8],
    framing: Framing,
    opts: StreamOptions<'_>,
    tier: IsaTier,
    executor: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<StreamStats, ParseError> {
    let tier = tier.clamp_supported();
    let Some(start_off) = stream_start_offset(src, framing, opts, cancel)? else {
        return Ok(StreamStats::default());
    };
    if framing == Framing::Concatenated {
        return validate_concatenated(src, start_off, opts, tier, cancel);
    }
    let record_opts = per_record_parse_options(opts);
    let no_prefilter = matches!(
        opts.prefilter,
        PrefilterMode::Strict | PrefilterMode::RelaxedSkip { needles: &[] }
    );
    if framing == Framing::Ndjson && no_prefilter {
        if opts.limit.is_none() {
            return validate_ndjson_unbounded(
                src,
                start_off,
                opts,
                record_opts,
                tier,
                executor,
                cancel,
            );
        }
        return run_delimited_stream(
            src,
            Framing::Ndjson,
            start_off,
            opts,
            true,
            executor,
            cancel,
            |chunk_seq, c_start, c_end, limit, gaps, prev_end| {
                let (emitted, trailing_error) = validate_ndjson_span(
                    src,
                    c_start,
                    c_end,
                    gaps,
                    prev_end,
                    tier,
                    record_opts,
                    limit,
                    cancel,
                );
                ChunkOutcome {
                    chunk_seq,
                    end_offset: c_end,
                    emitted,
                    skipped_prefilter: 0,
                    trailing_error,
                }
            },
        );
    }
    run_delimited_stream(
        src,
        framing,
        start_off,
        opts,
        false,
        executor,
        cancel,
        |chunk_seq, c_start, c_end, limit, gaps, _| {
            validate_delimited_chunk(
                src,
                chunk_seq,
                c_start,
                c_end,
                framing,
                record_opts,
                limit,
                opts.prefilter,
                tier,
                gaps,
                cancel,
            )
        },
    )
}

/// Validates an NDJSON, RFC 7464, or concatenated JSON stream according to strict RFC 8259.
#[inline]
pub fn validate_stream(
    src: &[u8],
    framing: Framing,
    opts: StreamOptions<'_>,
    executor: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<StreamStats, ParseError> {
    validate_stream_with_tier(src, framing, opts, detect_tier(), executor, cancel)
}

/// Shared `ReadAt` chunk boundary snapper used by both `validate_stream_read_at` and
/// `NdjsonReadAtSource::load_snapped_chunk`.
#[allow(clippy::too_many_arguments)]
pub(super) fn find_read_at_chunk_bounds<B>(
    raw_start: u64,
    raw_end: u64,
    file_len: u64,
    lead: usize,
    want: usize,
    framing: Framing,
    opts: StreamOptions<'_>,
    cancel: &dyn CancelToken,
    buf_state: &mut B,
    slice_of: impl Fn(&B) -> &[u8],
    mut grow: impl FnMut(&mut B) -> Result<bool, SourceError>,
) -> Result<Option<(usize, usize)>, SourceError> {
    let is_rs = framing == Framing::Rfc7464;
    let (delim, skip) = (if is_rs { RFC7464_RS } else { b'\n' }, usize::from(!is_rs));
    let start_in = if raw_start == 0 {
        loop {
            if let Some(s) = stream_start_offset(slice_of(buf_state), framing, opts, cancel)? {
                break s;
            }
            if !grow(buf_state)? {
                return Ok(None);
            }
        }
    } else {
        let buf = slice_of(buf_state);
        let end = (if is_rs { lead + want } else { want }).min(buf.len());
        let Some(p) = memchr::memchr(delim, &buf[..end]) else {
            return Ok(None);
        };
        p + skip
    };
    let mut from = (lead + want).saturating_sub(skip);
    let end_in = if raw_end >= file_len {
        slice_of(buf_state).len()
    } else {
        loop {
            let buf = slice_of(buf_state);
            if let Some(rel) = memchr::memchr(delim, &buf[from..]) {
                break from + rel + skip;
            }
            from = buf.len();
            if !grow(buf_state)? {
                break from;
            }
        }
    };
    Ok((end_in > start_in).then_some((start_in, end_in)))
}

/// Reads and snaps one `[raw_start, raw_end)` delimited (`\n` / `0x1E`) chunk from `reader` into
/// reusable `buf`, returning `Some((read_base, start_in, end_in))` when the chunk owns >= 1 byte.
#[doc(hidden)]
#[allow(clippy::too_many_arguments)]
pub fn read_at_delimited_chunk(
    reader: &dyn ReadAt,
    raw_start: u64,
    raw_end: u64,
    file_len: u64,
    framing: Framing,
    opts: StreamOptions<'_>,
    cancel: &dyn CancelToken,
    buf: &mut Vec<u8>,
) -> Result<Option<(u64, usize, usize)>, SourceError> {
    if raw_start >= file_len {
        return Ok(None);
    }
    let skip = usize::from(framing != Framing::Rfc7464);
    let read_base = raw_start.saturating_sub(skip as u64);
    let lead = (raw_start - read_base) as usize;
    let want = (raw_end - raw_start) as usize;
    let max_avail = usize::try_from(file_len - read_base).unwrap_or(usize::MAX);
    let overhang = (usize::from(raw_end < file_len) * READ_AT_TAIL_OVERHANG)
        .min(MAX_STREAM_RECORD_BYTES.saturating_sub(lead.saturating_add(want)));
    let init_len = lead
        .saturating_add(want)
        .saturating_add(overhang)
        .min(max_avail);

    let mut state = (buf, 0usize);
    let mut step = 8192usize;
    let mut grow_to =
        |st: &mut (&mut Vec<u8>, usize), target: Option<usize>| -> Result<bool, SourceError> {
            let raw_next = target
                .unwrap_or_else(|| {
                    let n = st.1.saturating_add(step);
                    step = step.saturating_mul(2);
                    n
                })
                .min(max_avail);
            if raw_next <= st.1 {
                return Ok(false);
            }
            if raw_next > MAX_STREAM_RECORD_BYTES
                && (target.is_some() || st.1 >= MAX_STREAM_RECORD_BYTES)
            {
                return Err(SourceError::new(
                    "json",
                    SourceErrorKind::OutOfMemory,
                    "NDJSON record exceeds MAX_STREAM_RECORD_BYTES",
                ));
            }
            let next = raw_next.min(MAX_STREAM_RECORD_BYTES);
            let old = st.1;
            if next > st.0.len() {
                st.0.try_reserve(next - st.0.len()).map_err(|_| {
                    SourceError::new("json", SourceErrorKind::OutOfMemory, "NDJSON chunk OOM")
                })?;
                st.0.resize(next, 0);
            }
            reader
                .read_exact_at(read_base + old as u64, &mut st.0[old..next])
                .map_err(|e| SourceError::new("json", SourceErrorKind::Io(e), "ReadAt failed"))?;
            st.1 = next;
            Ok(true)
        };
    grow_to(&mut state, Some(init_len))?;
    Ok(find_read_at_chunk_bounds(
        raw_start,
        raw_end,
        file_len,
        lead,
        want,
        framing,
        opts,
        cancel,
        &mut state,
        |st| &st.0[..st.1],
        |st| grow_to(st, None),
    )?
    .map(|(s, e)| (read_base, s, e)))
}

/// Bounded-RAM parallel NDJSON / RFC 7464 validator reading chunks directly from [`ReadAt`]
/// without materializing the entire file in memory.
#[doc(hidden)]
pub fn validate_stream_read_at(
    reader: &dyn ReadAt,
    framing: Framing,
    opts: StreamOptions<'_>,
    executor: &dyn Executor,
    cancel: &dyn CancelToken,
) -> Result<StreamStats, SourceError> {
    if framing == Framing::Concatenated {
        return Err(SourceError::new(
            "json",
            SourceErrorKind::Unsupported,
            "ReadAt parallel validation requires NDJSON or RFC 7464 framing",
        ));
    }
    if opts.limit == Some(0) {
        return Ok(StreamStats::default());
    }
    if opts.limit.is_some() {
        return Err(SourceError::new(
            "json",
            SourceErrorKind::Unsupported,
            "ReadAt parallel validation does not support record limits",
        ));
    }
    if let Some(slice) = reader.as_slice() {
        return validate_stream(slice, framing, opts, executor, cancel).map_err(SourceError::from);
    }
    let file_len = reader.len();
    if file_len == 0 {
        return Ok(StreamStats::default());
    }
    let tier = detect_tier().clamp_supported();
    let record_opts = per_record_parse_options(opts);
    let no_prefilter = matches!(
        opts.prefilter,
        PrefilterMode::Strict | PrefilterMode::RelaxedSkip { needles: &[] }
    );
    let chunk_bytes = if opts.chunk_size == DEFAULT_STREAM_CHUNK_SIZE {
        (file_len / 128).clamp(120 * 1024, 512 * 1024)
    } else {
        opts.chunk_size.clamp(4096, MAX_STREAM_RECORD_BYTES - 1) as u64
    };
    let num_chunks = usize::try_from(file_len.div_ceil(chunk_bytes)).unwrap_or(usize::MAX);
    let max_w = if opts.max_workers == 0 {
        executor.parallelism()
    } else {
        opts.max_workers.min(executor.parallelism())
    };
    let workers = max_w.min(num_chunks).max(1);
    let (next_chunk, stop_off, total_emitted, total_skipped) = (
        AtomicUsize::new(0),
        AtomicU64::new(u64::MAX),
        AtomicU64::new(0),
        AtomicU64::new(0),
    );
    let first_err: SyncLock<Option<SourceError>> = SyncLock::new(None);
    let record_err = |err: SourceError, off: u64| {
        let err = if err.offset.is_some() {
            err
        } else {
            err.with_offset(off)
        };
        let eff_off = err.offset.unwrap_or(off);
        stop_off.fetch_min(eff_off, Ordering::Relaxed);
        first_err.with(|slot| {
            let replace = match slot.as_ref() {
                None => true,
                Some(cur) => {
                    let cur_off = cur.offset.unwrap_or(u64::MAX);
                    eff_off < cur_off
                        || (eff_off == cur_off
                            && matches!(cur.kind, SourceErrorKind::Cancelled)
                            && !matches!(err.kind, SourceErrorKind::Cancelled))
                }
            };
            if replace {
                *slot = Some(err);
            }
        });
    };

    executor.run_parallel(workers, &|_, _| {
        let init_cap = (chunk_bytes.min(file_len) as usize)
            .saturating_add(READ_AT_TAIL_OVERHANG + 1)
            .min(usize::try_from(file_len).unwrap_or(usize::MAX));
        let mut buf: Vec<u8> = Vec::with_capacity(init_cap);
        let mut gaps = MemberGaps::new();
        let (mut local_emitted, mut local_skipped) = (0u64, 0u64);
        loop {
            let idx = next_chunk.fetch_add(1, Ordering::Relaxed);
            if idx >= num_chunks {
                break;
            }
            let raw_start = (idx as u64).saturating_mul(chunk_bytes);
            if raw_start >= file_len || raw_start >= stop_off.load(Ordering::Relaxed) {
                break;
            }
            if cancel.is_cancelled() {
                record_err(
                    SourceError::from(ParseError::from_u64(raw_start, ParseErrorKind::Cancelled)),
                    raw_start,
                );
                break;
            }
            let raw_end = raw_start.saturating_add(chunk_bytes).min(file_len);
            let (read_base, start_in, end_in) = match read_at_delimited_chunk(
                reader, raw_start, raw_end, file_len, framing, opts, cancel, &mut buf,
            ) {
                Ok(Some(b)) => b,
                Ok(None) => continue,
                Err(e) => {
                    record_err(e, raw_start);
                    break;
                }
            };
            gaps.reset();
            let slice = &buf[start_in..end_in];
            let abs_base = read_base.saturating_add(start_in as u64);
            let (em, sk, err) = if framing == Framing::Ndjson && no_prefilter {
                let (e, er) = validate_ndjson_chunk(
                    slice,
                    0..slice.len(),
                    0,
                    &mut gaps,
                    tier,
                    record_opts,
                    None,
                    cancel,
                );
                (e, 0, er)
            } else {
                let out = validate_delimited_chunk(
                    slice,
                    idx,
                    0,
                    slice.len(),
                    framing,
                    record_opts,
                    None,
                    opts.prefilter,
                    tier,
                    &mut gaps,
                    cancel,
                );
                (out.emitted, out.skipped_prefilter, out.trailing_error)
            };
            if let Some(mut e) = err {
                e.offset = e.offset.saturating_add(abs_base);
                let off = e.offset;
                record_err(SourceError::from(e), off);
                break;
            }
            local_emitted = local_emitted.saturating_add(em);
            local_skipped = local_skipped.saturating_add(sk);
        }
        if local_emitted > 0 {
            total_emitted.fetch_add(local_emitted, Ordering::Relaxed);
        }
        if local_skipped > 0 {
            total_skipped.fetch_add(local_skipped, Ordering::Relaxed);
        }
    });

    if let Some(err) = first_err.into_inner() {
        return Err(err);
    }
    Ok(StreamStats {
        emitted: total_emitted.load(Ordering::Relaxed),
        skipped_prefilter: total_skipped.load(Ordering::Relaxed),
    })
}
