//! Budget-bounded tumbling and sliding window aggregation for `--every` / `--follow --every`
//! over files and piped stdin.
//!
//! Uses [`stury::host::Clock`] (`SystemClock::new()` in production, `VirtualClock` in tests) so
//! monotonic tick scheduling never confuses wall-clock NTP adjustments with elapsed intervals.

#![forbid(unsafe_code)]

use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::Duration;

use stury::engine::BudgetPool;
use stury::host::{CancelToken, Clock, NeverCancel, SystemClock};
use stury::model::columnar::{BudgetAccount, ScalarValue};
use stury::model::datetime::civil_from_days_i64;
use stury::model::format::FormatId as F;
use stury::model::write::WriteOptions;

use super::RunExit;
use super::args::{CliOptions, OutputFormat};
use super::cancel;
use super::diag::{CliError as E, EXIT_OK};
use super::eval::{CompiledQuery, EvalError, QueryInput, eval_compiled_with_cancel, scalar_stats};
use super::follow::{
    CarryBuf, DEFAULT_MAX_CARRY_BYTES, DEFAULT_POLL_MS, FollowMode, TrackedFile,
    build_streaming_write_opts, compile_follow_query, emit_streaming_scalars,
};
use super::input::{Res, make_engine};
use super::out::OutWriter;

/// Maximum number of sliding panes (`--window / --every`).
pub(crate) const MAX_PANES: usize = 360;

/// Maximum number of consecutive empty catch-up windows emitted under `--emit-empty`.
const MAX_EMPTY_CATCHUP: u64 = 10;

/// Minimum allowed `--every` interval (`1ms`).
const MIN_EVERY_NS: u64 = 1_000_000;

const NS_PER_US: u64 = 1_000;
const NS_PER_MS: u64 = 1_000_000;
const NS_PER_SEC: u64 = 1_000_000_000;
const NS_PER_MIN: u64 = 60 * NS_PER_SEC;
const NS_PER_HOUR: u64 = 3_600 * NS_PER_SEC;
const NS_PER_DAY: u64 = 86_400 * NS_PER_SEC;

const STDIN_CHANNEL_CAP: usize = 16;
const STDIN_READ_BUF: usize = 64 * 1024;

/// Parses a strict compound duration string (e.g. `500ms`, `5s`, `1m30s`, `1500µs`, `1500μs`)
/// into nanoseconds with checked `u64` arithmetic.
///
/// Accepts `ns`, `us`, `µs` (U+00B5), `μs` (U+03BC), `µ`, `μ`, `ms`, `s`, `m`, `h`, `d`.
/// Rejects empty input, whitespace, signs, missing/unknown units, overflow, zero, and `< 1ms`.
pub(crate) fn parse_duration_ns(raw: &str) -> Result<u64, String> {
    if raw.is_empty() {
        return Err("duration cannot be empty".to_owned());
    }
    let mut rest = raw;
    let mut total = 0u64;
    let mut saw_part = false;
    while !rest.is_empty() {
        let digits_end = rest
            .bytes()
            .position(|b| !b.is_ascii_digit())
            .unwrap_or(rest.len());
        if digits_end == 0 {
            return Err(format!(
                "invalid duration '{raw}': expected integer followed by unit (ms, s, m, h, d, us/µs/μs, ns)"
            ));
        }
        let num_str = &rest[..digits_end];
        let val = num_str
            .parse::<u64>()
            .map_err(|_| format!("duration '{raw}' overflows u64"))?;
        rest = &rest[digits_end..];
        let unit_end = rest
            .char_indices()
            .find(|&(_, ch)| ch.is_ascii_digit())
            .map_or(rest.len(), |(idx, _)| idx);
        if unit_end == 0 {
            return Err(format!(
                "invalid duration '{raw}': missing unit after '{num_str}'"
            ));
        }
        let unit = &rest[..unit_end];
        let mult = match unit {
            "ns" => 1,
            "us" | "\u{00B5}s" | "\u{03BC}s" | "\u{00B5}" | "\u{03BC}" => NS_PER_US,
            "ms" => NS_PER_MS,
            "s" => NS_PER_SEC,
            "m" => NS_PER_MIN,
            "h" => NS_PER_HOUR,
            "d" => NS_PER_DAY,
            _ => {
                return Err(format!(
                    "invalid duration '{raw}': unknown unit '{unit}' (expected ns, us/µs/μs, ms, s, m, h, or d)"
                ));
            }
        };
        let part_ns = val
            .checked_mul(mult)
            .ok_or_else(|| format!("duration '{raw}' overflows u64 nanoseconds"))?;
        total = total
            .checked_add(part_ns)
            .ok_or_else(|| format!("duration '{raw}' overflows u64 nanoseconds"))?;
        rest = &rest[unit_end..];
        saw_part = true;
    }
    if !saw_part || total == 0 {
        return Err(format!("invalid duration '{raw}': must be > 0"));
    }
    if total < MIN_EVERY_NS {
        return Err(format!("invalid duration '{raw}': must be at least 1ms"));
    }
    Ok(total)
}

/// Formats a Unix-epoch wall timestamp in nanoseconds as RFC 3339 UTC (`YYYY-MM-DDTHH:MM:SS.mmmZ`).
fn format_rfc3339_utc(wall_ns: u64) -> String {
    let secs = wall_ns / NS_PER_SEC;
    let ms = (wall_ns % NS_PER_SEC) / NS_PER_MS;
    let days = (secs / 86_400) as i64;
    let sod = secs % 86_400;
    let hour = sod / 3_600;
    let min = (sod % 3_600) / 60;
    let sec = sod % 60;
    let (year, month, day) = civil_from_days_i64(days);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{min:02}:{sec:02}.{ms:03}Z")
}

/// Computes the clamped poll sleep duration in milliseconds so a long `--follow-poll-ms`
/// never delays an imminent window tick.
#[inline]
fn clamp_sleep_ms(poll_ms: u64, remaining_ns: u64) -> u64 {
    poll_ms.min(remaining_ns.div_ceil(NS_PER_MS).max(1))
}

/// Single-storage pane holding records ingested during one `--every` interval.
struct WindowPane {
    start_wall_ns: u64,
    records: Vec<ScalarValue>,
    reserved: usize,
    pool: BudgetPool,
}

impl WindowPane {
    fn new(start_wall_ns: u64, pool: &BudgetPool) -> Self {
        Self {
            start_wall_ns,
            records: Vec::new(),
            reserved: 0,
            pool: pool.clone(),
        }
    }

    fn push(&mut self, value: ScalarValue, max_memory: usize) -> Result<(), E> {
        let (bytes, _) = scalar_stats(&value);
        if !self.pool.try_reserve(bytes) {
            return Err(E::runtime(format!(
                "stury: window buffer exceeds --max-memory ({max_memory} bytes)"
            )));
        }
        self.reserved = self.reserved.saturating_add(bytes);
        self.records.push(value);
        Ok(())
    }
}

impl Drop for WindowPane {
    fn drop(&mut self) {
        if self.reserved > 0 {
            self.pool.release(self.reserved);
            self.reserved = 0;
        }
    }
}

struct WindowMemGuard {
    pool: Option<BudgetPool>,
    reserved: usize,
}

impl WindowMemGuard {
    const fn empty() -> Self {
        Self {
            pool: None,
            reserved: 0,
        }
    }

    const fn new(pool: BudgetPool, reserved: usize) -> Self {
        Self {
            pool: Some(pool),
            reserved,
        }
    }
}

impl Drop for WindowMemGuard {
    fn drop(&mut self) {
        if self.reserved > 0
            && let Some(pool) = &self.pool
        {
            pool.release(self.reserved);
            self.reserved = 0;
        }
    }
}

/// Snapshot emitted when a tumbling or sliding window closes.
struct EmittedWindow {
    start_wall_ns: u64,
    end_wall_ns: u64,
    records: Vec<ScalarValue>,
    _mem: WindowMemGuard,
}

/// Tick outcome from advancing the window clock.
#[derive(Default)]
struct AdvanceOutcome {
    windows: Vec<EmittedWindow>,
    skipped_empty: u64,
}

/// Sliding/tumbling window buffer backed by [`BudgetPool`] with NTP rollback clamping and
/// sleep-wake catch-up bounding.
struct WindowState {
    every_ns: u64,
    max_panes: usize,
    emit_empty: bool,
    max_memory: usize,
    pool: BudgetPool,
    panes: VecDeque<WindowPane>,
    next_emit_ns: u64,
    last_wall_ns: u64,
}

impl WindowState {
    pub(crate) fn new(
        every_ns: u64,
        window_ns: u64,
        emit_empty: bool,
        max_memory: usize,
        clock: &dyn Clock,
    ) -> Self {
        let max_panes = (window_ns / every_ns).clamp(1, MAX_PANES as u64) as usize;
        let now_mono = clock.now_ns();
        let now_wall = clock.wall_ns();
        let pool = BudgetPool::new(max_memory, None);
        let mut panes = VecDeque::with_capacity(max_panes.min(16));
        panes.push_back(WindowPane::new(now_wall, &pool));
        Self {
            every_ns,
            max_panes,
            emit_empty,
            max_memory,
            pool,
            panes,
            next_emit_ns: now_mono.saturating_add(every_ns),
            last_wall_ns: now_wall,
        }
    }

    #[inline]
    pub(crate) fn remaining_ns(&self, now_mono: u64) -> u64 {
        self.next_emit_ns.saturating_sub(now_mono)
    }

    #[inline]
    pub(crate) fn clamp_wall(&mut self, wall_ns: u64) -> u64 {
        let clamped = wall_ns.max(self.last_wall_ns);
        self.last_wall_ns = clamped;
        clamped
    }

    pub(crate) fn push_record(&mut self, value: ScalarValue) -> Result<(), E> {
        let Some(active) = self.panes.back_mut() else {
            return Err(E::runtime(
                "stury: internal window state missing active pane",
            ));
        };
        active.push(value, self.max_memory)
    }

    fn total_records(&self) -> usize {
        self.panes.iter().map(|p| p.records.len()).sum()
    }

    fn snapshot_current(&mut self, end_wall_ns: u64) -> Result<EmittedWindow, E> {
        let start_wall_ns = self
            .panes
            .front()
            .map_or(end_wall_ns, |p| p.start_wall_ns.min(end_wall_ns));
        if self.max_panes == 1
            && let Some(pane) = self.panes.front_mut()
        {
            let records = std::mem::take(&mut pane.records);
            let reserved = std::mem::take(&mut pane.reserved);
            return Ok(EmittedWindow {
                start_wall_ns,
                end_wall_ns,
                records,
                _mem: WindowMemGuard::new(self.pool.clone(), reserved),
            });
        }
        let total_bytes = self
            .panes
            .iter()
            .fold(0usize, |acc, p| acc.saturating_add(p.reserved));
        if total_bytes > 0 && !self.pool.try_reserve(total_bytes) {
            return Err(E::runtime(format!(
                "stury: window snapshot exceeds --max-memory ({} bytes)",
                self.max_memory
            )));
        }
        let mut records = Vec::with_capacity(self.total_records());
        for pane in &self.panes {
            records.extend(pane.records.iter().cloned());
        }
        Ok(EmittedWindow {
            start_wall_ns,
            end_wall_ns,
            records,
            _mem: WindowMemGuard::new(self.pool.clone(), total_bytes),
        })
    }

    fn rotate_pane(&mut self, wall_ns: u64) {
        while self.panes.len() >= self.max_panes {
            self.panes.pop_front();
        }
        self.panes.push_back(WindowPane::new(wall_ns, &self.pool));
    }

    /// Advances the scheduler to `clock.now_ns()`, closing the active window and handling idle
    /// sleep-wake catch-up gaps with `MAX_EMPTY_CATCHUP`.
    fn advance(&mut self, clock: &dyn Clock) -> Result<AdvanceOutcome, E> {
        let now_mono = clock.now_ns();
        let mut out = AdvanceOutcome::default();
        if now_mono < self.next_emit_ns {
            return Ok(out);
        }
        let now_wall = self.clamp_wall(clock.wall_ns());
        let ticks_due =
            (now_mono.saturating_sub(self.next_emit_ns) / self.every_ns).saturating_add(1);

        // Close the pane that collected records before this tick.
        let first_count = self.total_records();
        if first_count > 0 || self.emit_empty {
            out.windows.push(self.snapshot_current(now_wall)?);
        }

        let extra_ticks = ticks_due.saturating_sub(1);
        if extra_ticks == 0 {
            self.rotate_pane(now_wall);
            self.next_emit_ns = self.next_emit_ns.saturating_add(self.every_ns);
            return Ok(out);
        }

        // Sleep-wake / idle gap: emit empty sliding catch-up ticks up to MAX_EMPTY_CATCHUP,
        // and jump `next_emit_ns` forward via division so long sleeps never loop millions of times.
        let mut emit_budget = if self.emit_empty {
            MAX_EMPTY_CATCHUP.saturating_sub(u64::from(!out.windows.is_empty()))
        } else {
            0
        };
        let sim_steps = extra_ticks.min(self.max_panes as u64);
        for _ in 0..sim_steps {
            self.rotate_pane(now_wall);
            if self.emit_empty {
                if emit_budget > 0 {
                    out.windows.push(self.snapshot_current(now_wall)?);
                    emit_budget -= 1;
                } else {
                    out.skipped_empty = out.skipped_empty.saturating_add(1);
                }
            }
        }
        if extra_ticks > sim_steps {
            let tail = extra_ticks - sim_steps;
            self.panes.clear();
            self.panes.push_back(WindowPane::new(now_wall, &self.pool));
            if self.emit_empty {
                let tail_emit = tail.min(emit_budget);
                for _ in 0..tail_emit {
                    out.windows.push(EmittedWindow {
                        start_wall_ns: now_wall,
                        end_wall_ns: now_wall,
                        records: Vec::new(),
                        _mem: WindowMemGuard::empty(),
                    });
                }
                out.skipped_empty = out.skipped_empty.saturating_add(tail - tail_emit);
            }
        } else {
            // Rotate once more so the fresh active pane corresponds to the upcoming interval
            // rather than leaving the last closed tick's pane active.
            self.rotate_pane(now_wall);
        }
        self.next_emit_ns = self
            .next_emit_ns
            .saturating_add(ticks_due.saturating_mul(self.every_ns));
        Ok(out)
    }

    /// Flushes the currently active window immediately if it contains any records (or if
    /// `--emit-empty` is set and `include_empty` is requested).
    fn flush_final(
        &mut self,
        clock: &dyn Clock,
        include_empty: bool,
    ) -> Result<Option<EmittedWindow>, E> {
        let now_wall = self.clamp_wall(clock.wall_ns());
        let has_active = self.panes.back().is_some_and(|p| !p.records.is_empty());
        if !(has_active || (include_empty && self.total_records() == 0)) {
            return Ok(None);
        }
        let win = self.snapshot_current(now_wall)?;
        self.panes.clear();
        self.panes.push_back(WindowPane::new(now_wall, &self.pool));
        Ok(Some(win))
    }
}

enum StdinEvent {
    Bytes(Vec<u8>),
    Eof,
    Err(io::Error),
}

fn spawn_stdin_reader() -> Result<mpsc::Receiver<StdinEvent>, E> {
    let (tx, rx) = mpsc::sync_channel::<StdinEvent>(STDIN_CHANNEL_CAP);
    thread::Builder::new()
        .name("stury-stdin-window".to_owned())
        .spawn(move || {
            let mut stdin = io::stdin();
            let mut buf = vec![0u8; STDIN_READ_BUF];
            loop {
                match stdin.read(&mut buf) {
                    Ok(0) => {
                        let _ = tx.send(StdinEvent::Eof);
                        break;
                    }
                    Ok(n) => {
                        if tx.send(StdinEvent::Bytes(buf[..n].to_vec())).is_err() {
                            break;
                        }
                    }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted && !cancel::is_cancelled() => {
                        continue;
                    }
                    Err(e) => {
                        let _ = tx.send(StdinEvent::Err(e));
                        break;
                    }
                }
            }
        })
        .map_err(|e| E::rt_at("stdin reader", e))?;
    // Intentionally drop JoinHandle so exit/cancel never blocks on a stalled stdin read.
    Ok(rx)
}

fn parse_record_scalar(
    raw_rec: &[u8],
    mode: FollowMode,
    o: &CliOptions,
) -> Result<Option<ScalarValue>, E> {
    let trimmed = if mode == FollowMode::Rfc7464 {
        raw_rec.trim_ascii()
    } else {
        raw_rec
    };
    if mode != FollowMode::RawLines && trimmed.iter().all(u8::is_ascii_whitespace) {
        return Ok(None);
    }
    if mode == FollowMode::RawLines {
        return Ok(Some(ScalarValue::Utf8(
            String::from_utf8_lossy(trimmed).into_owned(),
        )));
    }
    let fmt = match o.from {
        Some(F::Rfc7464 | F::Ndjson) | None => F::Json,
        Some(other) => other,
    };
    match super::eval::decode_doc_bytes(trimmed, fmt, o) {
        Ok((sc, _)) => Ok(Some(sc)),
        Err(m) if o.skip_bad => {
            let _ = writeln!(io::stderr(), "stury: {m}");
            Ok(None)
        }
        Err(m) => Err(E::runtime(format!("stury: {m}"))),
    }
}

fn attach_window_meta(
    v: ScalarValue,
    start_wall_ns: u64,
    end_wall_ns: u64,
    count: usize,
) -> ScalarValue {
    let ws = ScalarValue::Utf8(format_rfc3339_utc(start_wall_ns));
    let we = ScalarValue::Utf8(format_rfc3339_utc(end_wall_ns));
    let wc = ScalarValue::Int64(count.min(i64::MAX as usize) as i64);
    match v {
        ScalarValue::Struct(mut fields) => {
            let mut set = |key: &str, val: ScalarValue| {
                if let Some((_, existing)) = fields.iter_mut().find(|(k, _)| k.as_ref() == key) {
                    *existing = val;
                } else {
                    fields.push((key.into(), val));
                }
            };
            set("_window_start", ws);
            set("_window_end", we);
            set("_window_count", wc);
            ScalarValue::Struct(fields)
        }
        other => ScalarValue::Struct(vec![
            ("_window_start".into(), ws),
            ("_window_end".into(), we),
            ("_window_count".into(), wc),
            ("value".into(), other),
        ]),
    }
}

fn ingest_record(
    raw_rec: &[u8],
    mode: FollowMode,
    o: &CliOptions,
    state: &mut WindowState,
) -> Result<(), E> {
    if let Some(sc) = parse_record_scalar(raw_rec, mode, o)? {
        state.push_record(sc)?;
    }
    Ok(())
}

struct WindowEmitter<'a> {
    filter: &'a CompiledQuery,
    o: &'a CliOptions,
    eng: &'a stury::ops::query::QueryEngine,
    eval_clock: &'a SystemClock,
    out_fmt: F,
    wo: WriteOptions,
    csv_header: Option<Vec<String>>,
    events_emitted: u64,
}

impl<'a> WindowEmitter<'a> {
    fn new(
        filter: &'a CompiledQuery,
        o: &'a CliOptions,
        eng: &'a stury::ops::query::QueryEngine,
        eval_clock: &'a SystemClock,
    ) -> Self {
        let (out_fmt, wo) = build_streaming_write_opts(o);
        Self {
            filter,
            o,
            eng,
            eval_clock,
            out_fmt,
            wo,
            csv_header: None,
            events_emitted: 0,
        }
    }

    fn advance_and_emit(
        &mut self,
        state: &mut WindowState,
        clock: &dyn Clock,
        out: &mut OutWriter,
    ) -> Result<Option<RunExit>, E> {
        let adv = state.advance(clock)?;
        report_skipped_empty(adv.skipped_empty);
        for win in adv.windows {
            if let Some(exit) = self.emit_window(win, cancel::token(), out)? {
                return Ok(Some(exit));
            }
        }
        Ok(None)
    }

    fn flush_and_finish(
        &mut self,
        state: &mut WindowState,
        clock: &dyn Clock,
        include_empty: bool,
        out: &mut OutWriter,
    ) -> Res {
        if let Some(win) = state.flush_final(clock, include_empty)?
            && let Some(exit) = self.emit_window(win, cancel::token(), out)?
        {
            return Ok(exit);
        }
        let _ = out.flush_final();
        Ok(RunExit::Code(EXIT_OK))
    }

    fn emit_window(
        &mut self,
        win: EmittedWindow,
        cancel_tok: &dyn CancelToken,
        out: &mut OutWriter,
    ) -> Result<Option<RunExit>, E> {
        let EmittedWindow {
            start_wall_ns,
            end_wall_ns,
            records,
            _mem: mem_guard,
        } = win;
        let count = records.len();
        let input_scalar = ScalarValue::List(records);
        let inp = QueryInput {
            raw: &[],
            format: F::Ndjson,
            scalar: Some(&input_scalar),
            ndjson_rows: None,
            raw_line: false,
        };
        let vals = eval_compiled_with_cancel(
            self.filter,
            inp,
            self.o,
            self.eng,
            self.eval_clock,
            cancel_tok,
        );
        drop(input_scalar);
        drop(mem_guard);
        let vals = match vals {
            Ok(v) => v,
            Err(EvalError::Cancelled) => return Err(cancel::cancelled_error()),
            Err(EvalError::Compile(m, _) | EvalError::Runtime(m)) => {
                return Err(E::runtime(format!("stury: {m}")));
            }
        };
        if vals.is_empty() {
            return Ok(None);
        }
        let is_raw = self.o.raw_output || matches!(self.o.to, Some(OutputFormat::Raw));
        let rendered: Vec<ScalarValue> = if !is_raw && !self.o.no_window_meta {
            vals.into_iter()
                .map(|v| attach_window_meta(v, start_wall_ns, end_wall_ns, count))
                .collect()
        } else {
            vals
        };

        if let Some(exit) = emit_streaming_scalars(
            &rendered,
            self.o,
            self.out_fmt,
            &self.wo,
            &mut self.csv_header,
            out,
        )? {
            return Ok(Some(exit));
        }
        self.events_emitted = self.events_emitted.saturating_add(1);
        if self
            .o
            .follow_max_events
            .is_some_and(|limit| self.events_emitted >= limit)
        {
            let _ = out.flush_final();
            return Ok(Some(RunExit::Code(EXIT_OK)));
        }
        Ok(None)
    }
}

fn report_skipped_empty(skipped: u64) {
    if skipped > 0 {
        let _ = writeln!(
            io::stderr(),
            "stury: skipped {skipped} empty catch-up window(s) (cap: {MAX_EMPTY_CATCHUP})"
        );
    }
}

pub(crate) fn run_follow_window(o: &CliOptions) -> Res {
    let every_ns = o
        .every_ns
        .ok_or_else(|| E::usage("stury: --every duration is required"))?;
    let window_ns = o.window_ns.unwrap_or(every_ns);
    let filter = compile_follow_query(o)?;

    let poll_ms = o.follow_poll_ms.unwrap_or(DEFAULT_POLL_MS);
    let max_memory = o.max_memory.unwrap_or(DEFAULT_MAX_CARRY_BYTES);
    let clock = SystemClock::new();
    let eng = make_engine(o);
    let mut out = OutWriter::for_options(o)?;
    let mut state = WindowState::new(every_ns, window_ns, o.emit_empty, max_memory, &clock);
    let mut emitter = WindowEmitter::new(&filter, o, &eng, &clock);

    let use_stdin = o.files.is_empty() || (o.files.len() == 1 && o.files[0] == "-");
    let flush_on_cancel =
        |state: &mut WindowState, emitter: &mut WindowEmitter<'_>, out: &mut OutWriter| -> Res {
            if let Ok(Some(win)) = state.flush_final(&clock, false) {
                let _ = emitter.emit_window(win, &NeverCancel, out);
            }
            let _ = out.flush_final();
            Err(cancel::cancelled_error())
        };

    if use_stdin {
        let mode = FollowMode::from_options(o, None);
        let mut carry = CarryBuf::new(mode);
        let rx = spawn_stdin_reader()?;
        loop {
            if cancel::is_cancelled() {
                return flush_on_cancel(&mut state, &mut emitter, &mut out);
            }
            let rem_ns = state.remaining_ns(clock.now_ns());
            let wait = Duration::from_millis(clamp_sleep_ms(poll_ms, rem_ns.max(1)));
            match rx.recv_timeout(wait) {
                Ok(StdinEvent::Bytes(chunk)) => {
                    carry.push_checked(&chunk, "<stdin>", max_memory)?;
                    while let Some((start, end)) = carry.next_record_range() {
                        ingest_record(&carry.buf[start..end], mode, o, &mut state)?;
                    }
                    carry.compact();
                }
                Ok(StdinEvent::Eof) => {
                    if let Some(tail) = carry.take_remaining() {
                        ingest_record(&tail, mode, o, &mut state)?;
                    }
                    return emitter.flush_and_finish(&mut state, &clock, o.emit_empty, &mut out);
                }
                Ok(StdinEvent::Err(e)) => {
                    if cancel::is_cancelled() {
                        return flush_on_cancel(&mut state, &mut emitter, &mut out);
                    }
                    return Err(E::rt_at("<stdin>", e));
                }
                Err(RecvTimeoutError::Disconnected) => {
                    return emitter.flush_and_finish(&mut state, &clock, false, &mut out);
                }
                Err(RecvTimeoutError::Timeout) => {}
            }
            if let Some(exit) = emitter.advance_and_emit(&mut state, &clock, &mut out)? {
                return Ok(exit);
            }
        }
    }

    // Named file(s): tail continuously if `--follow`, or read from byte 0 and flush on EOF.
    let mut file_opts = o.clone();
    if !o.follow {
        file_opts.from_start = true;
    }
    let mut tracked: Vec<TrackedFile> = o
        .files
        .iter()
        .map(|p| TrackedFile::open(p, &file_opts))
        .collect::<Result<_, _>>()?;
    let mut tmp = vec![0u8; max_memory.clamp(1, STDIN_READ_BUF)];

    loop {
        if cancel::is_cancelled() {
            return flush_on_cancel(&mut state, &mut emitter, &mut out);
        }
        let mut any_activity = false;
        for tf in &mut tracked {
            if cancel::is_cancelled() {
                return flush_on_cancel(&mut state, &mut emitter, &mut out);
            }
            let n = match tf.read_chunk(&mut tmp, max_memory) {
                Ok(n) => n,
                Err(_) if cancel::is_cancelled() => {
                    return flush_on_cancel(&mut state, &mut emitter, &mut out);
                }
                Err(e) => return Err(e),
            };
            if n > 0 {
                any_activity = true;
            }
            while let Some((start, end)) = tf.next_record_range() {
                ingest_record(&tf.carry.buf[start..end], tf.mode, o, &mut state)?;
            }
            tf.compact_carry();
            if n == 0 && o.follow && (tf.check_truncate() || tf.check_rotate()) {
                any_activity = true;
            }
        }

        if let Some(exit) = emitter.advance_and_emit(&mut state, &clock, &mut out)? {
            return Ok(exit);
        }

        if !any_activity {
            if !o.follow {
                for tf in &mut tracked {
                    if let Some(tail) = tf.take_remaining() {
                        ingest_record(&tail, tf.mode, o, &mut state)?;
                    }
                }
                return emitter.flush_and_finish(&mut state, &clock, o.emit_empty, &mut out);
            }
            if cancel::is_cancelled() {
                return flush_on_cancel(&mut state, &mut emitter, &mut out);
            }
            let rem_ns = state.remaining_ns(clock.now_ns());
            thread::sleep(Duration::from_millis(clamp_sleep_ms(
                poll_ms,
                rem_ns.max(1),
            )));
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicU64, Ordering};

    use super::*;

    struct VirtualClock {
        mono_ns: AtomicU64,
        wall_ns: AtomicU64,
    }

    impl VirtualClock {
        fn new(wall_ns: u64) -> Self {
            Self {
                mono_ns: AtomicU64::new(0),
                wall_ns: AtomicU64::new(wall_ns),
            }
        }
        fn advance_ms(&self, ms: u64) {
            let ns = ms * NS_PER_MS;
            self.mono_ns.fetch_add(ns, Ordering::Release);
            self.wall_ns.fetch_add(ns, Ordering::Release);
        }
        fn set_wall_ns(&self, ns: u64) {
            self.wall_ns.store(ns, Ordering::Release);
        }
    }

    impl Clock for VirtualClock {
        fn now_ns(&self) -> u64 {
            self.mono_ns.load(Ordering::Acquire)
        }
        fn wall_ns(&self) -> u64 {
            self.wall_ns.load(Ordering::Acquire)
        }
    }

    #[test]
    fn duration_parser_strict_and_unicode_micro() {
        assert_eq!(parse_duration_ns("1ms").unwrap(), NS_PER_MS);
        assert_eq!(parse_duration_ns("500ms").unwrap(), 500 * NS_PER_MS);
        assert_eq!(parse_duration_ns("5s").unwrap(), 5 * NS_PER_SEC);
        assert_eq!(parse_duration_ns("1m30s").unwrap(), 90 * NS_PER_SEC);
        assert_eq!(parse_duration_ns("1500us").unwrap(), 1_500_000);
        // U+00B5 micro sign and U+03BC Greek mu.
        assert_eq!(parse_duration_ns("1500\u{00B5}s").unwrap(), 1_500_000);
        assert_eq!(parse_duration_ns("1500\u{03BC}s").unwrap(), 1_500_000);
        assert_eq!(parse_duration_ns("2000\u{00B5}").unwrap(), 2_000_000);
        assert_eq!(parse_duration_ns("2000\u{03BC}").unwrap(), 2_000_000);
        assert_eq!(parse_duration_ns("1000000ns").unwrap(), NS_PER_MS);

        for bad in [
            "",
            "0",
            "0s",
            "-5s",
            "+5s",
            "5",
            "999us",
            "500\u{00B5}s",
            "5x",
            "1s ",
            " 1s",
            "999999999999999999999999s",
        ] {
            assert!(
                parse_duration_ns(bad).is_err(),
                "expected error for {bad:?}"
            );
        }
    }

    #[test]
    fn tumbling_and_sliding_windows_virtual_clock() {
        let base_wall = 1_700_000_000 * NS_PER_SEC;
        let clock = VirtualClock::new(base_wall);
        let mut st = WindowState::new(5 * NS_PER_SEC, 15 * NS_PER_SEC, false, 1024 * 1024, &clock);

        st.push_record(ScalarValue::Int64(1)).unwrap();
        assert!(st.advance(&clock).unwrap().windows.is_empty());

        clock.advance_ms(5_000);
        let a1 = st.advance(&clock).unwrap();
        assert_eq!(a1.windows.len(), 1);
        assert_eq!(a1.windows[0].records, vec![ScalarValue::Int64(1)]);

        st.push_record(ScalarValue::Int64(2)).unwrap();
        clock.advance_ms(5_000);
        let a2 = st.advance(&clock).unwrap();
        assert_eq!(a2.windows.len(), 1);
        assert_eq!(
            a2.windows[0].records,
            vec![ScalarValue::Int64(1), ScalarValue::Int64(2)]
        );

        st.push_record(ScalarValue::Int64(3)).unwrap();
        clock.advance_ms(5_000);
        let a3 = st.advance(&clock).unwrap();
        assert_eq!(
            a3.windows[0].records,
            vec![
                ScalarValue::Int64(1),
                ScalarValue::Int64(2),
                ScalarValue::Int64(3)
            ]
        );

        // Pane containing `1` drops out after pushing pane 4.
        st.push_record(ScalarValue::Int64(4)).unwrap();
        clock.advance_ms(5_000);
        let a4 = st.advance(&clock).unwrap();
        assert_eq!(
            a4.windows[0].records,
            vec![
                ScalarValue::Int64(2),
                ScalarValue::Int64(3),
                ScalarValue::Int64(4)
            ]
        );
    }

    #[test]
    fn sliding_window_rotates_after_multi_tick_catchup_gap() {
        let base_wall = 1_700_000_000 * NS_PER_SEC;
        let clock = VirtualClock::new(base_wall);
        let mut st = WindowState::new(5 * NS_PER_SEC, 15 * NS_PER_SEC, false, 1024 * 1024, &clock);

        st.push_record(ScalarValue::Int64(1)).unwrap();
        // Jump 15s (3 ticks due, extra_ticks = 2 <= max_panes = 3).
        clock.advance_ms(15_000);
        let gap = st.advance(&clock).unwrap();
        assert_eq!(gap.windows.len(), 1);
        assert_eq!(gap.windows[0].records, vec![ScalarValue::Int64(1)]);

        // A new record after the gap belongs to tick 4; pane containing `1` must have expired.
        st.push_record(ScalarValue::Int64(2)).unwrap();
        clock.advance_ms(5_000);
        let next = st.advance(&clock).unwrap();
        assert_eq!(next.windows.len(), 1);
        assert_eq!(next.windows[0].records, vec![ScalarValue::Int64(2)]);
    }

    #[test]
    fn ntp_rollback_clamps_and_idle_catchup_caps() {
        let base_wall = 1_700_000_000 * NS_PER_SEC;
        let clock = VirtualClock::new(base_wall);
        let mut st = WindowState::new(NS_PER_SEC, NS_PER_SEC, true, 1024 * 1024, &clock);

        st.push_record(ScalarValue::Int64(42)).unwrap();
        clock.advance_ms(25_000);
        // Simulate NTP jumping wall clock backwards by 1 hour.
        clock.set_wall_ns(base_wall.saturating_sub(3_600 * NS_PER_SEC));

        let adv = st.advance(&clock).unwrap();
        assert_eq!(adv.windows.len() as u64, MAX_EMPTY_CATCHUP);
        assert_eq!(adv.skipped_empty, 15);
        assert_eq!(adv.windows[0].records, vec![ScalarValue::Int64(42)]);
        assert!(adv.windows[0].end_wall_ns >= adv.windows[0].start_wall_ns);
        assert!(adv.windows[0].start_wall_ns >= base_wall);
        assert_eq!(clamp_sleep_ms(500, 10 * NS_PER_MS), 10);
        assert_eq!(clamp_sleep_ms(25, 500 * NS_PER_MS), 25);
    }

    #[test]
    fn budget_pool_enforces_max_memory() {
        let clock = VirtualClock::new(0);
        let mut st = WindowState::new(NS_PER_SEC, NS_PER_SEC, false, 64, &clock);
        let big = ScalarValue::Utf8("x".repeat(200));
        assert!(st.push_record(big).is_err());

        // Sliding window snapshot must also respect the pool limit.
        let c2 = VirtualClock::new(0);
        let mut sliding = WindowState::new(NS_PER_SEC, 2 * NS_PER_SEC, false, 128, &c2);
        let rec = ScalarValue::Utf8("y".repeat(40));
        sliding.push_record(rec).unwrap();
        c2.advance_ms(1_000);
        assert!(sliding.advance(&c2).is_err());

        // Tumbling window moves records without double-charging the pool.
        let c3 = VirtualClock::new(0);
        let mut tumbling = WindowState::new(NS_PER_SEC, NS_PER_SEC, false, 128, &c3);
        let rec3 = ScalarValue::Utf8("z".repeat(40));
        tumbling.push_record(rec3).unwrap();
        c3.advance_ms(1_000);
        assert_eq!(tumbling.advance(&c3).unwrap().windows.len(), 1);
    }

    #[test]
    fn format_rfc3339_epoch_and_sample() {
        assert_eq!(format_rfc3339_utc(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(
            format_rfc3339_utc(1_700_000_000 * NS_PER_SEC + 123 * NS_PER_MS),
            "2023-11-14T22:13:20.123Z"
        );
    }

    #[test]
    fn binary_window_output_does_not_append_newline() {
        let dir = crate::cli::test_util::TempDir::new("window-cbor");
        let out_path = dir.join("out.cbor");
        let o = CliOptions {
            to: Some(OutputFormat::Format(F::Cbor)),
            output_file: Some(out_path.to_str().unwrap().to_owned()),
            no_window_meta: true,
            ..CliOptions::default()
        };
        let filter = match super::super::eval::compile_query(o.lang, ".", &o) {
            Ok(f) => f,
            Err(_) => panic!("compile_query failed"),
        };
        let eng = make_engine(&o);
        let eval_clock = SystemClock::new();
        let mut out = OutWriter::for_options(&o).unwrap();
        let mut emitter = WindowEmitter::new(&filter, &o, &eng, &eval_clock);
        let win = EmittedWindow {
            start_wall_ns: 0,
            end_wall_ns: NS_PER_SEC,
            records: vec![ScalarValue::Int64(7)],
            _mem: WindowMemGuard::empty(),
        };
        assert!(
            emitter
                .emit_window(win, &NeverCancel, &mut out)
                .unwrap()
                .is_none()
        );
        let _ = out.flush_final();
        drop(out);
        let bytes = std::fs::read(&out_path).unwrap();
        // CBOR encoding of `[7]` is `[0x81, 0x07]`; must NOT end with `0x0A`.
        assert_eq!(bytes, b"\x81\x07");
    }
}
