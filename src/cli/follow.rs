//! Budget-bound incremental file tailing (`-F` / `--follow`) across single or multiple
//! NDJSON, RFC 7464 JSON-seq, and raw-line files with truncation and Unix rotation detection.

#![forbid(unsafe_code)]

#[cfg(unix)]
use std::fs;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::time::Duration;

use stury::host::{ByteWrite, MonotonicClock};
use stury::model::columnar::ScalarValue;
use stury::model::format::FormatId as F;
use stury::model::write::WriteError;
use stury::ops::query::QueryEngine;

use super::RunExit;
use super::args::{CliOptions, OutputFormat};
use super::cancel;
use super::diag::{CliError as E, EXIT_OK};
use super::eval::{
    CompiledQuery, EvalError, QueryInput, compile_query, eval_compiled, write_scalars_to_format,
};
use super::input::{Res, map_write_err, resolve_filter};
use super::io::detect_format_from_path;
use super::out::{OutWriter, build_write_options, compact_json_scalar};

pub(super) const DEFAULT_POLL_MS: u64 = 25;
pub(super) const DEFAULT_MAX_CARRY_BYTES: usize = 64 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum FollowMode {
    Ndjson,
    Rfc7464,
    RawLines,
}

#[cfg(unix)]
fn file_id_of(meta: &fs::Metadata) -> (u64, u64) {
    use std::os::unix::fs::MetadataExt;
    (meta.dev(), meta.ino())
}

pub(super) struct CarryBuf {
    mode: FollowMode,
    pub(super) buf: Vec<u8>,
    pos: usize,
}

impl CarryBuf {
    pub(super) fn new(mode: FollowMode) -> Self {
        Self {
            mode,
            buf: Vec::new(),
            pos: 0,
        }
    }

    fn find_delim(&self, slice: &[u8]) -> Option<usize> {
        if self.mode == FollowMode::Rfc7464 {
            match (memchr::memchr(b'\n', slice), memchr::memchr(0x1E, slice)) {
                (Some(a), Some(b)) => Some(a.min(b)),
                (a, b) => a.or(b),
            }
        } else {
            memchr::memchr(b'\n', slice)
        }
    }

    pub(super) fn push_checked(
        &mut self,
        slice: &[u8],
        label: &str,
        max_carry: usize,
    ) -> Result<(), E> {
        let (mut seg_start, mut carry_prefix) = (0usize, self.buf.len().saturating_sub(self.pos));
        while seg_start < slice.len() {
            let rem = &slice[seg_start..];
            let d = self.find_delim(rem);
            let rec_len = carry_prefix.saturating_add(d.unwrap_or(rem.len()));
            if rec_len > max_carry {
                return Err(E::runtime(format!(
                    "stury: {label}: record exceeds --max-memory ({max_carry} bytes)"
                )));
            }
            match d {
                Some(pos) => {
                    seg_start += pos + 1;
                    carry_prefix = 0;
                }
                None => break,
            }
        }
        self.buf.extend_from_slice(slice);
        Ok(())
    }

    pub(super) fn next_record_range(&mut self) -> Option<(usize, usize)> {
        if self.mode == FollowMode::Rfc7464 {
            while self.buf.get(self.pos) == Some(&0x1E) {
                self.pos += 1;
            }
        }
        let d = self.find_delim(&self.buf[self.pos..])?;
        let start = self.pos;
        let mut end = start + d;
        if self.mode != FollowMode::Rfc7464 && end > start && self.buf[end - 1] == b'\r' {
            end -= 1;
        }
        self.pos = start + d + 1;
        Some((start, end))
    }

    pub(super) fn take_remaining(&mut self) -> Option<Vec<u8>> {
        if self.mode == FollowMode::Rfc7464 {
            while self.buf.get(self.pos) == Some(&0x1E) {
                self.pos += 1;
            }
        }
        if self.pos >= self.buf.len() {
            self.buf.clear();
            self.pos = 0;
            return None;
        }
        let mut end = self.buf.len();
        if self.mode != FollowMode::Rfc7464 && end > self.pos && self.buf[end - 1] == b'\r' {
            end -= 1;
        }
        let out = self.buf[self.pos..end].to_vec();
        self.buf.clear();
        self.pos = 0;
        Some(out)
    }

    pub(super) fn compact(&mut self) {
        if self.pos == 0 {
            return;
        }
        let rem = self.buf.len().saturating_sub(self.pos);
        if rem == 0 {
            self.buf.clear();
        } else {
            self.buf.copy_within(self.pos.., 0);
            self.buf.truncate(rem);
        }
        self.pos = 0;
    }

    pub(super) fn clear(&mut self) {
        self.buf.clear();
        self.pos = 0;
    }
}

pub(super) struct TrackedFile {
    path: String,
    file: File,
    pos: u64,
    #[cfg(unix)]
    id: (u64, u64),
    pub(super) mode: FollowMode,
    pub(super) carry: CarryBuf,
}

impl TrackedFile {
    pub(super) fn open(path: &str, o: &CliOptions) -> Result<Self, E> {
        let mut file = File::open(path).map_err(|e| E::usage(format!("stury: {path}: {e}")))?;
        let meta = file
            .metadata()
            .map_err(|e| E::usage(format!("stury: {path}: {e}")))?;
        if meta.is_dir() {
            return Err(E::usage(format!(
                "stury: {path}: cannot follow a directory"
            )));
        }
        let pos = if o.from_start {
            0
        } else {
            file.seek(SeekFrom::End(0))
                .map_err(|e| E::usage(format!("stury: {path}: {e}")))?
        };
        let mode = if o.raw_input {
            FollowMode::RawLines
        } else if o.seq
            || o.from == Some(F::Rfc7464)
            || (o.from.is_none() && detect_format_from_path(Some(path)) == Some(F::Rfc7464))
        {
            FollowMode::Rfc7464
        } else {
            FollowMode::Ndjson
        };
        Ok(Self {
            path: path.to_owned(),
            file,
            pos,
            #[cfg(unix)]
            id: file_id_of(&meta),
            mode,
            carry: CarryBuf::new(mode),
        })
    }

    pub(super) fn read_chunk(&mut self, tmp: &mut [u8], max_carry: usize) -> Result<usize, E> {
        loop {
            match self.file.read(tmp) {
                Ok(0) => return Ok(0),
                Ok(n) => {
                    self.pos = self.pos.saturating_add(n as u64);
                    self.carry.push_checked(&tmp[..n], &self.path, max_carry)?;
                    return Ok(n);
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted && !cancel::is_cancelled() => {}
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {
                    return Err(cancel::cancelled_error());
                }
                Err(e) => return Err(E::rt_at(&self.path, e)),
            }
        }
    }

    pub(super) fn next_record_range(&mut self) -> Option<(usize, usize)> {
        self.carry.next_record_range()
    }

    pub(super) fn take_remaining(&mut self) -> Option<Vec<u8>> {
        self.carry.take_remaining()
    }

    pub(super) fn compact_carry(&mut self) {
        self.carry.compact();
    }

    fn reset_state(&mut self) {
        self.pos = 0;
        self.carry.clear();
    }

    pub(super) fn check_truncate(&mut self) -> bool {
        if let Ok(meta) = self.file.metadata()
            && meta.len() < self.pos
        {
            let _ = self.file.seek(SeekFrom::Start(0));
            self.reset_state();
            let _ = writeln!(io::stderr(), "stury: {}: file truncated", self.path);
            return true;
        }
        false
    }

    #[cfg(unix)]
    pub(super) fn check_rotate(&mut self) -> bool {
        use std::os::unix::fs::MetadataExt;
        let unlinked = self.file.metadata().is_ok_and(|m| m.nlink() == 0);
        let Ok(path_meta) = fs::metadata(&self.path) else {
            return false;
        };
        let new_id = file_id_of(&path_meta);
        if new_id == self.id && !unlinked {
            return false;
        }
        let Ok(new_file) = File::open(&self.path) else {
            return false;
        };
        self.id = new_file
            .metadata()
            .map(|m| file_id_of(&m))
            .unwrap_or(new_id);
        self.file = new_file;
        self.reset_state();
        let _ = writeln!(io::stderr(), "stury: {}: file replaced", self.path);
        true
    }

    #[cfg(not(unix))]
    pub(super) fn check_rotate(&mut self) -> bool {
        false
    }
}

fn emit_follow_value(
    v: &ScalarValue,
    o: &CliOptions,
    out_fmt: F,
    wo: &stury::model::write::WriteOptions,
    header_emitted: &mut bool,
    out: &mut OutWriter,
) -> Result<Option<RunExit>, E> {
    if o.raw_output || matches!(o.to, Some(OutputFormat::Raw)) {
        let w1 = match v {
            ScalarValue::Utf8(s) => out.write_all(s.as_bytes()),
            other => out.write_all(compact_json_scalar(other).as_bytes()),
        };
        let w2 = if o.raw_output0 {
            out.write_all(&[0])
        } else if o.join_output {
            Ok(())
        } else {
            out.write_all(b"\n")
        };
        return match w1.and(w2).and_then(|()| out.flush()) {
            Ok(()) => Ok(None),
            Err(e) => map_write_err(WriteError::Io(e)).map(Some),
        };
    }
    let mut eff_wo = wo.clone();
    if matches!(out_fmt, F::Csv | F::Tsv) && *header_emitted {
        eff_wo.write_header = false;
    }
    let mut buf = if matches!(out_fmt, F::Csv | F::Tsv) {
        let mut b = Vec::new();
        if let Err(e) =
            super::render::write_scalars_as_table(out_fmt, eff_wo, vec![v.clone()], o, &mut b)
        {
            return map_write_err(e).map(Some);
        }
        b
    } else {
        match write_scalars_to_format(std::slice::from_ref(v), out_fmt, eff_wo) {
            Ok(b) => b,
            Err(e) => return map_write_err(e).map(Some),
        }
    };
    if matches!(out_fmt, F::Csv | F::Tsv) && wo.write_header && !buf.is_empty() {
        *header_emitted = true;
    }
    if !buf.is_empty() && !buf.ends_with(b"\n") {
        buf.push(b'\n');
    }
    match out.write_all(&buf).and_then(|()| out.flush()) {
        Ok(()) => Ok(None),
        Err(e) => map_write_err(WriteError::Io(e)).map(Some),
    }
}

pub(crate) fn run_follow(o: &CliOptions) -> Res {
    if o.every_ns.is_some() {
        return super::follow_window::run_follow_window(o);
    }
    let (flt, _) = resolve_filter(o)?;
    let filter: CompiledQuery = compile_query(o.lang, &flt, o).map_err(|e| match e {
        EvalError::Compile(m, off) => E::compile(
            format!("stury: {} error: {m}", o.lang.name()),
            Some(&flt),
            off,
        ),
        EvalError::Runtime(m) => E::runtime(format!("stury: {m}")),
        EvalError::Cancelled => cancel::cancelled_error(),
    })?;
    let mut tracked: Vec<TrackedFile> = o
        .files
        .iter()
        .map(|p| TrackedFile::open(p, o))
        .collect::<Result<_, _>>()?;
    let poll_ms = o.follow_poll_ms.unwrap_or(DEFAULT_POLL_MS);
    let max_carry = o.max_memory.unwrap_or(DEFAULT_MAX_CARRY_BYTES);
    let mut tmp = vec![0u8; max_carry.clamp(1, 65_536)];

    let (out_fmt, mut wo) = build_write_options(o);
    if matches!(out_fmt, F::Json) && o.explicit_indent.is_none() && !o.tab {
        wo.compact = true;
    }
    let (mut out, eng, clock, mut events_emitted, mut header_emitted) = (
        OutWriter::for_options(o)?,
        QueryEngine::new(),
        MonotonicClock::new(),
        0u64,
        false,
    );

    loop {
        cancel::check_cancelled()?;
        let mut any_activity = false;
        for tf in &mut tracked {
            cancel::check_cancelled()?;
            let n = tf.read_chunk(&mut tmp, max_carry)?;
            if n > 0 {
                any_activity = true;
            }
            while let Some((start, end)) = tf.next_record_range() {
                cancel::check_cancelled()?;
                let raw_rec = if tf.mode == FollowMode::Rfc7464 {
                    tf.carry.buf[start..end].trim_ascii()
                } else {
                    &tf.carry.buf[start..end]
                };
                if tf.mode != FollowMode::RawLines && raw_rec.iter().all(u8::is_ascii_whitespace) {
                    continue;
                }
                let vals = match eval_compiled(
                    &filter,
                    QueryInput::raw(raw_rec, F::Json, tf.mode == FollowMode::RawLines),
                    o,
                    &eng,
                    &clock,
                ) {
                    Ok(v) => v,
                    Err(EvalError::Cancelled) => return Err(cancel::cancelled_error()),
                    Err(EvalError::Compile(m, _) | EvalError::Runtime(m)) if o.skip_bad => {
                        let _ = writeln!(io::stderr(), "stury: {m}");
                        continue;
                    }
                    Err(EvalError::Compile(m, _) | EvalError::Runtime(m)) => {
                        return Err(E::runtime(format!("stury: {m}")));
                    }
                };
                for v in &vals {
                    if let Some(exit) =
                        emit_follow_value(v, o, out_fmt, &wo, &mut header_emitted, &mut out)?
                    {
                        return Ok(exit);
                    }
                    events_emitted += 1;
                    if o.follow_max_events
                        .is_some_and(|limit| events_emitted >= limit)
                    {
                        let _ = out.flush_final();
                        return Ok(RunExit::Code(EXIT_OK));
                    }
                }
            }
            tf.compact_carry();
            if n == 0 && (tf.check_truncate() || tf.check_rotate()) {
                any_activity = true;
            }
        }
        if !any_activity {
            cancel::check_cancelled()?;
            std::thread::sleep(Duration::from_millis(poll_ms));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use stury::host::os_seed;

    #[test]
    fn emit_follow_value_emits_csv_header_once() {
        let dir = std::env::temp_dir().join(format!("stury-follow-csv-{:016x}", os_seed()));
        std::fs::create_dir_all(&dir).unwrap();
        let out_path = dir.join("out.csv");
        let o = CliOptions {
            to: Some(OutputFormat::Format(F::Csv)),
            output_file: Some(out_path.to_string_lossy().into_owned()),
            ..CliOptions::default()
        };
        let (out_fmt, wo) = build_write_options(&o);
        let mut out = OutWriter::for_options(&o).unwrap();
        let mut header_emitted = false;

        let ev1 = ScalarValue::Struct(vec![
            (Box::from("a"), ScalarValue::Int64(1)),
            (Box::from("b"), ScalarValue::Utf8("x".into())),
        ]);
        let ev2 = ScalarValue::Struct(vec![
            (Box::from("a"), ScalarValue::Int64(2)),
            (Box::from("b"), ScalarValue::Utf8("y".into())),
        ]);
        emit_follow_value(&ev1, &o, out_fmt, &wo, &mut header_emitted, &mut out).unwrap();
        emit_follow_value(&ev2, &o, out_fmt, &wo, &mut header_emitted, &mut out).unwrap();
        out.flush_final().unwrap();

        let csv = std::fs::read_to_string(&out_path).unwrap();
        let lines: Vec<&str> = csv.lines().collect();
        assert_eq!(lines, vec!["a,b", "1,x", "2,y"], "csv={csv:?}");

        let _ = std::fs::remove_dir_all(&dir);
    }
}
