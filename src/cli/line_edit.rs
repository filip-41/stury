//! Zero-dependency interactive line editor and persistent history for `stury repl`.
//!
//! Uses POSIX `termios` raw mode on macOS and Linux (gracefully returning `None` on
//! unsupported platforms or non-TTY streams so the REPL falls back to line-buffered reads).

#![cfg_attr(
    not(any(
        target_os = "macos",
        all(
            target_os = "linux",
            any(
                target_arch = "x86_64",
                target_arch = "aarch64",
                target_arch = "x86",
                target_arch = "arm",
                target_arch = "riscv64"
            )
        )
    )),
    allow(dead_code)
)]

use std::env;
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use stury::model::format::{CapFlags as C, FormatId as F};

const MAX_HISTORY_FILE_BYTES: u64 = 4 * 1024 * 1024;

/// Outcome of one interactive line read.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum LineRead {
    Line(String),
    Eof,
    Interrupted { had_input: bool },
    TooLarge,
}

/// Resolves the persistent history file path.
///
/// - When `STURY_HISTORY` is explicitly set: empty disables persistence; non-empty uses that path
///   (honored even on non-TTY sessions so scripts and tests can verify persistence).
/// - Otherwise (TTY sessions only): `$XDG_STATE_HOME/stury/history`, falling back to
///   `$HOME/.stury_history` (or `%USERPROFILE%\.stury_history` on Windows).
pub(crate) fn resolve_history_path(is_tty: bool) -> Option<PathBuf> {
    if let Ok(explicit) = env::var("STURY_HISTORY") {
        let trimmed = explicit.trim();
        return (!trimmed.is_empty()).then(|| PathBuf::from(trimmed));
    }
    if !is_tty {
        return None;
    }
    if let Ok(xdg) = env::var("XDG_STATE_HOME")
        && !xdg.trim().is_empty()
    {
        return Some(PathBuf::from(xdg).join("stury").join("history"));
    }
    let home = env::var("HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            env::var("USERPROFILE")
                .ok()
                .filter(|s| !s.trim().is_empty())
        })?;
    Some(PathBuf::from(home).join(".stury_history"))
}

fn escape_history_entry(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            c => out.push(c),
        }
    }
    out
}

fn unescape_history_entry(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            match chars.next() {
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('\\') => out.push('\\'),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(ch);
        }
    }
    out
}

/// Loads up to `max_entries` history entries from `path` (bounded to 4 MiB). Missing or unreadable files yield empty.
pub(crate) fn load_history(path: &Path, max_entries: usize) -> Vec<String> {
    let Ok(file) = fs::File::open(path) else {
        return Vec::new();
    };
    let mut raw_bytes = Vec::new();
    if file
        .take(MAX_HISTORY_FILE_BYTES)
        .read_to_end(&mut raw_bytes)
        .is_err()
    {
        return Vec::new();
    }
    let raw = String::from_utf8_lossy(&raw_bytes);
    let mut entries = Vec::new();
    for line in raw.lines() {
        if line.is_empty() {
            continue;
        }
        let decoded = unescape_history_entry(line);
        if entries.last().is_some_and(|prev| prev == &decoded) {
            continue;
        }
        entries.push(decoded);
    }
    if entries.len() > max_entries {
        let drop_n = entries.len() - max_entries;
        entries.drain(..drop_n);
    }
    entries
}

/// Persists up to `max_entries` history entries to `path` (best-effort; ignores I/O failures).
pub(crate) fn save_history(path: &Path, entries: &[String], max_entries: usize) {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        let _ = fs::create_dir_all(parent);
    }
    let start = entries.len().saturating_sub(max_entries);
    let mut buf = String::new();
    let mut prev: Option<&str> = None;
    for entry in &entries[start..] {
        let trimmed = entry.trim();
        if trimmed.is_empty() || prev == Some(trimmed) {
            continue;
        }
        prev = Some(trimmed);
        buf.push_str(&escape_history_entry(trimmed));
        buf.push('\n');
    }
    let _ = fs::write(path, buf.as_bytes());
}

/// Pure-Rust UTF-8 line-editing buffer with history navigation and Tab completion.
#[derive(Debug, Default)]
pub(crate) struct LineBuf {
    buf: String,
    cursor: usize,
    hist_idx: Option<usize>,
    draft: String,
}

const REPL_COMMANDS: &[(&str, bool)] = &[
    (":clear", false),
    (":from", true),
    (":help", false),
    (":history", false),
    (":lang", true),
    (":load", true),
    (":quit", false),
    (":schema", false),
    (":to", true),
];

const REPL_LANGS: &[&str] = &["css", "jq", "jsonpath", "sq", "sql", "xpath"];

fn repl_to_candidates() -> Vec<&'static str> {
    let mut out = vec!["markdown", "raw", "table"];
    for &n in super::args::KNOWN_FORMATS {
        if !matches!(n, "jsonl" | "yml" | "toml:1.0" | "toml:1.1" | "md")
            && let Some(f) = F::from_name(n)
            && !super::out::is_batch_only(f)
            && !super::io::is_binary_format(f)
            && f.caps().flags.contains(C::WRITE_TREE)
            && !out.contains(&n)
        {
            out.push(n);
        }
    }
    out.sort_unstable();
    out
}

fn repl_from_candidates() -> Vec<&'static str> {
    let mut out = vec!["auto"];
    for &n in super::args::KNOWN_FORMATS {
        if !matches!(n, "yml" | "arrow:stream" | "arrow:file" | "raw" | "table")
            && F::from_name(n).is_some()
            && !out.contains(&n)
        {
            out.push(n);
        }
    }
    out.sort_unstable();
    out
}

impl LineBuf {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn as_str(&self) -> &str {
        &self.buf
    }

    pub(crate) fn into_string(self) -> String {
        self.buf
    }

    pub(crate) fn set(&mut self, s: &str) {
        self.buf.clear();
        for ch in s.chars() {
            match ch {
                '\r' => {}
                '\n' => self.buf.push(' '),
                c => self.buf.push(c),
            }
        }
        self.cursor = self.buf.len();
    }

    pub(crate) fn cursor_chars(&self) -> usize {
        self.buf[..self.cursor].chars().count()
    }

    pub(crate) fn insert_char(&mut self, ch: char, max_bytes: usize) -> bool {
        if self.buf.len() + ch.len_utf8() > max_bytes {
            return false;
        }
        self.buf.insert(self.cursor, ch);
        self.cursor += ch.len_utf8();
        true
    }

    pub(crate) fn backspace(&mut self) {
        if self.cursor == 0 {
            return;
        }
        if let Some((prev, _)) = self.buf[..self.cursor].char_indices().next_back() {
            self.buf.drain(prev..self.cursor);
            self.cursor = prev;
        }
    }

    pub(crate) fn delete_forward(&mut self) {
        if self.cursor >= self.buf.len() {
            return;
        }
        if let Some(ch) = self.buf[self.cursor..].chars().next() {
            self.buf.drain(self.cursor..self.cursor + ch.len_utf8());
        }
    }

    pub(crate) fn move_left(&mut self) {
        if let Some((prev, _)) = self.buf[..self.cursor].char_indices().next_back() {
            self.cursor = prev;
        }
    }

    pub(crate) fn move_right(&mut self) {
        if let Some(ch) = self.buf[self.cursor..].chars().next() {
            self.cursor += ch.len_utf8();
        }
    }

    pub(crate) fn move_home(&mut self) {
        self.cursor = 0;
    }

    pub(crate) fn move_end(&mut self) {
        self.cursor = self.buf.len();
    }

    pub(crate) fn move_word_left(&mut self) {
        let mut idx = self.cursor;
        let bytes = self.buf.as_bytes();
        while idx > 0 && bytes[idx - 1].is_ascii_whitespace() {
            idx -= 1;
        }
        while idx > 0 && !bytes[idx - 1].is_ascii_whitespace() {
            idx -= 1;
        }
        while idx > 0 && !self.buf.is_char_boundary(idx) {
            idx -= 1;
        }
        self.cursor = idx;
    }

    pub(crate) fn move_word_right(&mut self) {
        let mut idx = self.cursor;
        let bytes = self.buf.as_bytes();
        while idx < bytes.len() && bytes[idx].is_ascii_whitespace() {
            idx += 1;
        }
        while idx < bytes.len() && !bytes[idx].is_ascii_whitespace() {
            idx += 1;
        }
        while idx < bytes.len() && !self.buf.is_char_boundary(idx) {
            idx += 1;
        }
        self.cursor = idx;
    }

    pub(crate) fn kill_to_end(&mut self) {
        self.buf.truncate(self.cursor);
    }

    pub(crate) fn kill_to_start(&mut self) {
        self.buf.drain(..self.cursor);
        self.cursor = 0;
    }

    pub(crate) fn kill_prev_word(&mut self) {
        let old = self.cursor;
        self.move_word_left();
        if self.cursor < old {
            self.buf.drain(self.cursor..old);
        }
    }

    pub(crate) fn history_prev(&mut self, history: &[String]) {
        if history.is_empty() {
            return;
        }
        let next_idx = match self.hist_idx {
            None => {
                self.draft.clone_from(&self.buf);
                history.len() - 1
            }
            Some(0) => return,
            Some(i) => i - 1,
        };
        self.hist_idx = Some(next_idx);
        self.set(&history[next_idx]);
    }

    pub(crate) fn history_next(&mut self, history: &[String]) {
        let Some(cur) = self.hist_idx else {
            return;
        };
        if cur + 1 < history.len() {
            let next_idx = cur + 1;
            self.hist_idx = Some(next_idx);
            self.set(&history[next_idx]);
        } else {
            self.hist_idx = None;
            let draft = std::mem::take(&mut self.draft);
            self.set(&draft);
        }
    }

    /// Completes REPL `:commands` and their language/format arguments when the cursor is at EOL.
    /// Returns matching candidates when multiple completions share a prefix.
    pub(crate) fn complete(&mut self) -> Vec<&'static str> {
        if self.cursor != self.buf.len() || !self.buf.starts_with(':') {
            return Vec::new();
        }
        let Some(space) = self.buf.find(' ') else {
            let matches: Vec<(&'static str, bool)> = REPL_COMMANDS
                .iter()
                .copied()
                .filter(|(c, _)| c.starts_with(self.buf.as_str()))
                .collect();
            return self.apply_completion(0, &matches);
        };
        let cmd = &self.buf[..space];
        let arg_start = space + 1;
        let arg = &self.buf[arg_start..];
        let dynamic_pool;
        let pool: &[&'static str] = match cmd {
            ":lang" => REPL_LANGS,
            ":to" => {
                dynamic_pool = repl_to_candidates();
                &dynamic_pool
            }
            ":from" => {
                dynamic_pool = repl_from_candidates();
                &dynamic_pool
            }
            _ => return Vec::new(),
        };
        let matches: Vec<(&'static str, bool)> = pool
            .iter()
            .copied()
            .filter(|cand| cand.starts_with(arg))
            .map(|cand| (cand, false))
            .collect();
        self.apply_completion(arg_start, &matches)
    }

    fn apply_completion(
        &mut self,
        replace_from: usize,
        matches: &[(&'static str, bool)],
    ) -> Vec<&'static str> {
        match matches {
            [] => Vec::new(),
            [(only, add_space)] => {
                self.buf.truncate(replace_from);
                self.buf.push_str(only);
                if *add_space {
                    self.buf.push(' ');
                }
                self.cursor = self.buf.len();
                Vec::new()
            }
            many => {
                let lcp = longest_common_prefix(many);
                if lcp.len() > self.buf.len() - replace_from {
                    self.buf.truncate(replace_from);
                    self.buf.push_str(lcp);
                    self.cursor = self.buf.len();
                }
                many.iter().map(|(s, _)| *s).collect()
            }
        }
    }
}

fn longest_common_prefix(items: &[(&'static str, bool)]) -> &'static str {
    let first = items[0].0;
    let mut len = first.len();
    for &(s, _) in &items[1..] {
        len = len.min(s.len());
        for (i, (a, b)) in first.bytes().zip(s.bytes()).enumerate() {
            if a != b {
                len = len.min(i);
                break;
            }
        }
    }
    while len > 0 && !first.is_char_boundary(len) {
        len -= 1;
    }
    &first[..len]
}

/// Finds the latest history entry at or before `from_idx` containing `query`.
pub(crate) fn reverse_search_history(
    history: &[String],
    query: &str,
    from_idx: Option<usize>,
) -> Option<usize> {
    if history.is_empty() || query.is_empty() {
        return None;
    }
    let start = from_idx.unwrap_or(history.len() - 1).min(history.len() - 1);
    (0..=start).rev().find(|&i| history[i].contains(query))
}

#[cfg(any(
    target_os = "macos",
    all(
        target_os = "linux",
        any(
            target_arch = "x86_64",
            target_arch = "aarch64",
            target_arch = "x86",
            target_arch = "arm",
            target_arch = "riscv64"
        )
    )
))]
mod tty {
    use super::*;

    #[cfg(target_os = "macos")]
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Termios {
        c_iflag: u64,
        c_oflag: u64,
        c_cflag: u64,
        c_lflag: u64,
        c_cc: [u8; 20],
        c_ispeed: u64,
        c_ospeed: u64,
    }

    #[cfg(target_os = "linux")]
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Termios {
        c_iflag: u32,
        c_oflag: u32,
        c_cflag: u32,
        c_lflag: u32,
        c_line: u8,
        c_cc: [u8; 32],
        c_ispeed: u32,
        c_ospeed: u32,
    }

    #[cfg(target_os = "macos")]
    const IXON: u64 = 0x200;
    #[cfg(target_os = "macos")]
    const ICRNL: u64 = 0x100;
    #[cfg(target_os = "macos")]
    const ECHO: u64 = 0x8;
    #[cfg(target_os = "macos")]
    const ICANON: u64 = 0x100;
    #[cfg(target_os = "macos")]
    const IEXTEN: u64 = 0x400;
    #[cfg(target_os = "macos")]
    const ISIG: u64 = 0x80;
    #[cfg(target_os = "macos")]
    const VMIN: usize = 16;
    #[cfg(target_os = "macos")]
    const VTIME: usize = 17;

    #[cfg(target_os = "linux")]
    const IXON: u32 = 0x400;
    #[cfg(target_os = "linux")]
    const ICRNL: u32 = 0x100;
    #[cfg(target_os = "linux")]
    const ECHO: u32 = 0x8;
    #[cfg(target_os = "linux")]
    const ICANON: u32 = 0x2;
    #[cfg(target_os = "linux")]
    const IEXTEN: u32 = 0x8000;
    #[cfg(target_os = "linux")]
    const ISIG: u32 = 0x1;
    #[cfg(target_os = "linux")]
    const VMIN: usize = 6;
    #[cfg(target_os = "linux")]
    const VTIME: usize = 5;

    const TCSANOW: i32 = 0;
    const STDIN_FD: i32 = 0;

    #[allow(unsafe_code)]
    unsafe extern "C" {
        fn tcgetattr(fd: i32, termios_p: *mut Termios) -> i32;
        fn tcsetattr(fd: i32, optional_actions: i32, termios_p: *const Termios) -> i32;
    }

    struct RawModeGuard {
        orig: Termios,
    }

    impl RawModeGuard {
        #[allow(unsafe_code)]
        fn enter() -> Option<Self> {
            let mut orig = std::mem::MaybeUninit::<Termios>::uninit();
            // SAFETY: `tcgetattr` initializes `orig` on success (return value 0).
            if unsafe { tcgetattr(STDIN_FD, orig.as_mut_ptr()) } != 0 {
                return None;
            }
            // SAFETY: `tcgetattr` succeeded above.
            let orig = unsafe { orig.assume_init() };
            let mut raw = orig;
            raw.c_iflag &= !(IXON | ICRNL);
            raw.c_lflag &= !(ECHO | ICANON | IEXTEN | ISIG);
            raw.c_cc[VMIN] = 1;
            raw.c_cc[VTIME] = 0;
            // SAFETY: `raw` is a valid initialized `Termios` derived from `orig`.
            if unsafe { tcsetattr(STDIN_FD, TCSANOW, &raw) } != 0 {
                return None;
            }
            Some(Self { orig })
        }
    }

    impl Drop for RawModeGuard {
        #[allow(unsafe_code)]
        fn drop(&mut self) {
            // SAFETY: Restores the original terminal attributes saved in `enter`.
            unsafe {
                let _ = tcsetattr(STDIN_FD, TCSANOW, &self.orig);
            }
        }
    }

    fn read_byte(stdin: &mut io::StdinLock<'_>) -> io::Result<Option<u8>> {
        let mut b = [0u8; 1];
        loop {
            match stdin.read(&mut b) {
                Ok(0) => return Ok(None),
                Ok(_) => return Ok(Some(b[0])),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {
                    if super::super::cancel::is_terminated() {
                        return Err(e);
                    }
                }
                Err(e) => return Err(e),
            }
        }
    }

    fn render_line(prompt: &str, line: &LineBuf, err: &mut impl Write) -> io::Result<()> {
        let col = prompt.chars().count() + line.cursor_chars();
        write!(err, "\r{}{}\x1b[K\r", prompt, line.as_str())?;
        if col > 0 {
            write!(err, "\x1b[{col}C")?;
        }
        err.flush()
    }

    fn render_search(query: &str, matched: Option<&str>, err: &mut impl Write) -> io::Result<()> {
        let shown = matched.unwrap_or("");
        write!(err, "\r(reverse-i-search)`{query}': {shown}\x1b[K")?;
        err.flush()
    }

    fn decode_utf8_char(first: u8, stdin: &mut io::StdinLock<'_>) -> io::Result<Option<char>> {
        let len = if first < 0x80 {
            return Ok(Some(first as char));
        } else if first & 0xE0 == 0xC0 {
            2
        } else if first & 0xF0 == 0xE0 {
            3
        } else if first & 0xF8 == 0xF0 {
            4
        } else {
            return Ok(None);
        };
        let mut bytes = [first, 0, 0, 0];
        for slot in &mut bytes[1..len] {
            let Some(b) = read_byte(stdin)? else {
                return Ok(None);
            };
            *slot = b;
        }
        Ok(std::str::from_utf8(&bytes[..len])
            .ok()
            .and_then(|s| s.chars().next()))
    }

    fn handle_escape(
        stdin: &mut io::StdinLock<'_>,
        line: &mut LineBuf,
        history: &[String],
    ) -> io::Result<()> {
        let Some(b1) = read_byte(stdin)? else {
            return Ok(());
        };
        match b1 {
            b'[' => {
                let Some(b2) = read_byte(stdin)? else {
                    return Ok(());
                };
                match b2 {
                    b'A' => line.history_prev(history),
                    b'B' => line.history_next(history),
                    b'C' => line.move_right(),
                    b'D' => line.move_left(),
                    b'H' => line.move_home(),
                    b'F' => line.move_end(),
                    b'0'..=b'9' => {
                        let mut seq = vec![b2];
                        while seq.len() < 8 {
                            let Some(bn) = read_byte(stdin)? else {
                                break;
                            };
                            seq.push(bn);
                            if (0x40..=0x7E).contains(&bn) {
                                break;
                            }
                        }
                        match seq.as_slice() {
                            b"3~" => line.delete_forward(),
                            b"1~" | b"7~" => line.move_home(),
                            b"4~" | b"8~" => line.move_end(),
                            b"1;5C" | b"1;3C" => line.move_word_right(),
                            b"1;5D" | b"1;3D" => line.move_word_left(),
                            _ => {}
                        }
                    }
                    _ => {}
                }
            }
            b'O' => match read_byte(stdin)? {
                Some(b'H') => line.move_home(),
                Some(b'F') => line.move_end(),
                _ => {}
            },
            b'b' | b'B' => line.move_word_left(),
            b'f' | b'F' => line.move_word_right(),
            0x7F | 0x08 => line.kill_prev_word(),
            _ => {}
        }
        Ok(())
    }

    /// Runs interactive `Ctrl+R` reverse history search. Returns `Some(true)` to immediately submit
    /// the matched line, `Some(false)` to keep editing it, or `None` if cancelled/EOF.
    fn run_reverse_search(
        stdin: &mut io::StdinLock<'_>,
        history: &[String],
        line: &mut LineBuf,
        err: &mut impl Write,
    ) -> io::Result<Option<bool>> {
        let mut query = String::new();
        let mut match_idx: Option<usize> = None;
        render_search(&query, None, err)?;
        loop {
            let Some(b) = read_byte(stdin)? else {
                return Ok(None);
            };
            match b {
                b'\r' | b'\n' => {
                    if let Some(i) = match_idx {
                        line.set(&history[i]);
                    }
                    return Ok(Some(true));
                }
                0x03 | 0x07 => return Ok(None), // Ctrl-C / Ctrl-G cancels search
                0x1B => {
                    if let Some(i) = match_idx {
                        line.set(&history[i]);
                    }
                    handle_escape(stdin, line, history)?;
                    return Ok(Some(false));
                }
                0x12 => {
                    // Ctrl-R again: search earlier entry
                    if let Some(cur) = match_idx
                        && cur > 0
                    {
                        if let Some(prev) = reverse_search_history(history, &query, Some(cur - 1)) {
                            match_idx = Some(prev);
                        }
                    } else {
                        match_idx = reverse_search_history(history, &query, None);
                    }
                }
                0x7F | 0x08 => {
                    query.pop();
                    match_idx = reverse_search_history(history, &query, None);
                }
                b if b >= 0x20 => {
                    if let Some(ch) = decode_utf8_char(b, stdin)? {
                        query.push(ch);
                        match_idx = reverse_search_history(history, &query, None);
                    }
                }
                _ => {
                    if let Some(i) = match_idx {
                        line.set(&history[i]);
                    }
                    return Ok(Some(false));
                }
            }
            render_search(&query, match_idx.map(|i| history[i].as_str()), err)?;
        }
    }

    pub(super) fn read_interactive(
        prompt: &str,
        history: &[String],
        max_bytes: usize,
        err: &mut impl Write,
    ) -> io::Result<Option<LineRead>> {
        let Some(_raw) = RawModeGuard::enter() else {
            return Ok(None);
        };
        let stdin_handle = io::stdin();
        let mut stdin = stdin_handle.lock();
        let mut line = LineBuf::new();
        let mut last_was_tab = false;
        render_line(prompt, &line, err)?;
        loop {
            let Some(b) = read_byte(&mut stdin)? else {
                writeln!(err)?;
                err.flush()?;
                return Ok(Some(LineRead::Eof));
            };
            let tab_pressed = b == b'\t';
            match b {
                b'\r' | b'\n' => {
                    writeln!(err)?;
                    err.flush()?;
                    return Ok(Some(LineRead::Line(line.into_string())));
                }
                0x03 => {
                    return Ok(Some(LineRead::Interrupted {
                        had_input: !line.as_str().is_empty(),
                    }));
                }
                0x04 => {
                    if line.as_str().is_empty() {
                        writeln!(err)?;
                        err.flush()?;
                        return Ok(Some(LineRead::Eof));
                    }
                    line.delete_forward();
                }
                0x01 => line.move_home(),
                0x05 => line.move_end(),
                0x02 => line.move_left(),
                0x06 => line.move_right(),
                0x10 => line.history_prev(history),
                0x0E => line.history_next(history),
                0x0B => line.kill_to_end(),
                0x15 => line.kill_to_start(),
                0x17 => line.kill_prev_word(),
                0x0C => {
                    write!(err, "\x1b[2J\x1b[H")?;
                }
                0x12 => {
                    if let Some(true) = run_reverse_search(&mut stdin, history, &mut line, err)? {
                        render_line(prompt, &line, err)?;
                        writeln!(err)?;
                        err.flush()?;
                        return Ok(Some(LineRead::Line(line.into_string())));
                    }
                }
                b'\t' => {
                    let cands = line.complete();
                    if !cands.is_empty() && last_was_tab {
                        writeln!(err, "\n{}", cands.join("  "))?;
                    }
                }
                0x7F | 0x08 => line.backspace(),
                0x1B => handle_escape(&mut stdin, &mut line, history)?,
                b if b >= 0x20 => {
                    if let Some(ch) = decode_utf8_char(b, &mut stdin)?
                        && !line.insert_char(ch, max_bytes)
                    {
                        writeln!(err)?;
                        err.flush()?;
                        return Ok(Some(LineRead::TooLarge));
                    }
                }
                _ => {}
            }
            last_was_tab = tab_pressed;
            render_line(prompt, &line, err)?;
        }
    }
}

#[cfg(not(any(
    target_os = "macos",
    all(
        target_os = "linux",
        any(
            target_arch = "x86_64",
            target_arch = "aarch64",
            target_arch = "x86",
            target_arch = "arm",
            target_arch = "riscv64"
        )
    )
)))]
mod tty {
    use super::*;

    pub(super) fn read_interactive(
        _prompt: &str,
        _history: &[String],
        _max_bytes: usize,
        _err: &mut impl Write,
    ) -> io::Result<Option<LineRead>> {
        Ok(None)
    }
}

/// Attempts raw-mode interactive line reading. Returns `Ok(None)` when raw mode is unavailable.
pub(crate) fn read_interactive_line(
    prompt: &str,
    history: &[String],
    max_bytes: usize,
    err: &mut impl Write,
) -> io::Result<Option<LineRead>> {
    tty::read_interactive(prompt, history, max_bytes, err)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn line_buf_utf8_editing_word_moves_and_kills() {
        let mut lb = LineBuf::new();
        for ch in "hello café world".chars() {
            assert!(lb.insert_char(ch, 1024));
        }
        assert_eq!(lb.as_str(), "hello café world");
        lb.move_word_left();
        assert_eq!(lb.cursor_chars(), 11);
        lb.kill_prev_word();
        assert_eq!(lb.as_str(), "hello world");
        lb.move_home();
        lb.delete_forward();
        assert_eq!(lb.as_str(), "ello world");
        lb.move_end();
        lb.move_left();
        lb.insert_char('!', 1024);
        assert_eq!(lb.as_str(), "ello worl!d");
        lb.kill_to_end();
        assert_eq!(lb.as_str(), "ello worl!");
        lb.kill_to_start();
        assert_eq!(lb.as_str(), "");
    }

    #[test]
    fn line_buf_history_preserves_draft_and_reverse_search() {
        let hist = vec![
            "SELECT 1".to_owned(),
            ".users[] | .name".to_owned(),
            "SELECT count(*) FROM _".to_owned(),
        ];
        let mut lb = LineBuf::new();
        lb.set(".draft");
        lb.history_prev(&hist);
        assert_eq!(lb.as_str(), "SELECT count(*) FROM _");
        lb.history_prev(&hist);
        assert_eq!(lb.as_str(), ".users[] | .name");
        lb.history_next(&hist);
        assert_eq!(lb.as_str(), "SELECT count(*) FROM _");
        lb.history_next(&hist);
        assert_eq!(lb.as_str(), ".draft");

        assert_eq!(reverse_search_history(&hist, "SELECT", None), Some(2));
        assert_eq!(reverse_search_history(&hist, "SELECT", Some(1)), Some(0));
        assert_eq!(reverse_search_history(&hist, "missing", None), None);
    }

    #[test]
    fn line_buf_tab_completion_commands_and_args() {
        let mut lb = LineBuf::new();
        lb.set(":la");
        assert!(lb.complete().is_empty());
        assert_eq!(lb.as_str(), ":lang ");

        lb.set(":lang sq");
        let cands = lb.complete();
        assert_eq!(cands, vec!["sq", "sql"]);

        lb.set(":to ya");
        assert!(lb.complete().is_empty());
        assert_eq!(lb.as_str(), ":to yaml");

        lb.set(":from par");
        assert!(lb.complete().is_empty());
        assert_eq!(lb.as_str(), ":from parquet");
    }

    #[test]
    fn history_roundtrip_multiline_dedup_and_bound() {
        let dir = env::temp_dir().join(format!("stury_hist_test_{}", std::process::id()));
        let path = dir.join("history");
        let entries = vec![
            "a".to_owned(),
            "a".to_owned(),
            "{\n  k: \"v\\\\1\"\n}".to_owned(),
            "b".to_owned(),
            "c".to_owned(),
        ];
        save_history(&path, &entries, 3);
        let loaded = load_history(&path, 3);
        assert_eq!(
            loaded,
            vec![
                "{\n  k: \"v\\\\1\"\n}".to_owned(),
                "b".to_owned(),
                "c".to_owned()
            ]
        );
        let _ = fs::remove_dir_all(&dir);
    }
}
