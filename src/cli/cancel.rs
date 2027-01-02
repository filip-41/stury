//! Shared cooperative SIGINT/Ctrl-C and SIGTERM cancellation token for all CLI commands.

use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(any(unix, windows))]
use std::sync::atomic::{AtomicU8, AtomicUsize};

use stury::engine::EngineError;
use stury::host::CancelToken;
use stury::model::{SourceError, SourceErrorKind};
use stury::ops::query::QueryError;

use super::diag::{CliError, EXIT_SIGINT, EXIT_SIGTERM};

/// Resettable process-wide CLI [`CancelToken`] (supports REPL in-flight Ctrl-C recovery).
pub(crate) struct CliCancelToken(AtomicBool);

impl CliCancelToken {
    const fn new() -> Self {
        Self(AtomicBool::new(false))
    }

    #[cfg_attr(not(any(unix, windows)), allow(dead_code))]
    #[inline]
    pub(crate) fn cancel(&self) {
        #[cfg(not(test))]
        self.0.store(true, Ordering::Release);
        #[cfg(test)]
        TEST_CANCELLED.with(|c| c.set(true));
    }

    #[cfg(any(unix, windows))]
    #[inline]
    fn cancel_global(&self) {
        self.0.store(true, Ordering::Release);
    }

    #[inline]
    pub(crate) fn reset(&self) {
        #[cfg(not(test))]
        self.0.store(false, Ordering::Release);
        #[cfg(test)]
        TEST_CANCELLED.with(|c| c.set(false));
    }
}

impl CancelToken for CliCancelToken {
    #[inline]
    fn is_cancelled(&self) -> bool {
        #[cfg(not(test))]
        {
            self.0.load(Ordering::Acquire)
        }
        #[cfg(test)]
        {
            self.0.load(Ordering::Acquire) || TEST_CANCELLED.with(std::cell::Cell::get)
        }
    }
}

static CANCEL: CliCancelToken = CliCancelToken::new();
#[cfg(test)]
thread_local! {
    static TEST_CANCELLED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    #[cfg(any(unix, windows))]
    static TEST_SIGNAL_COUNT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    #[cfg(any(unix, windows))]
    static TEST_SIGNAL_EXIT_CODE: std::cell::Cell<u8> = const { std::cell::Cell::new(0) };
}
static REPL_MODE: AtomicBool = AtomicBool::new(false);
#[cfg(any(unix, windows))]
static SIGNAL_COUNT: AtomicUsize = AtomicUsize::new(0);
#[cfg(any(unix, windows))]
static SIGNAL_EXIT_CODE: AtomicU8 = AtomicU8::new(0);

/// Returns the process-wide CLI [`CancelToken`].
#[inline]
pub(crate) fn token() -> &'static CliCancelToken {
    &CANCEL
}

/// Returns `true` once `SIGTERM` has been received (cannot be cleared by [`reset`]).
#[inline]
pub(crate) fn is_terminated() -> bool {
    #[cfg(all(any(unix, windows), not(test)))]
    {
        SIGNAL_EXIT_CODE.load(Ordering::Acquire) == EXIT_SIGTERM
    }
    #[cfg(all(any(unix, windows), test))]
    {
        TEST_SIGNAL_EXIT_CODE.with(std::cell::Cell::get) == EXIT_SIGTERM
    }
    #[cfg(not(any(unix, windows)))]
    {
        false
    }
}

/// Resets the process-wide cancellation flag (used by interactive REPL between queries).
/// Never clears a pending `SIGTERM`.
#[inline]
pub(crate) fn reset() {
    #[cfg(any(unix, windows))]
    {
        #[cfg(not(test))]
        let clear_sigint = || {
            let _ = SIGNAL_EXIT_CODE.compare_exchange(
                EXIT_SIGINT,
                0,
                Ordering::AcqRel,
                Ordering::Acquire,
            );
        };
        #[cfg(test)]
        let clear_sigint = || {
            TEST_SIGNAL_EXIT_CODE.with(|c| {
                if c.get() == EXIT_SIGINT {
                    c.set(0);
                }
            });
        };
        #[cfg(not(test))]
        let clear_count = || {
            #[allow(deprecated)] // MSRV 1.89: AtomicUsize::try_update was added after 1.89
            let _ = SIGNAL_COUNT.fetch_update(Ordering::AcqRel, Ordering::Acquire, |c| {
                (!is_terminated() && c > 0).then_some(0)
            });
        };
        #[cfg(test)]
        let clear_count = || {
            TEST_SIGNAL_COUNT.with(|c| {
                if !is_terminated() && c.get() > 0 {
                    c.set(0);
                }
            });
        };

        clear_sigint();
        if is_terminated() {
            CANCEL.cancel();
            return;
        }
        CANCEL.reset();
        if is_terminated() {
            CANCEL.cancel();
            return;
        }
        clear_count();
        if is_terminated() {
            CANCEL.cancel();
        }
    }
    #[cfg(not(any(unix, windows)))]
    CANCEL.reset();
}

/// Toggles REPL Ctrl-C mode so repeated Ctrl-C cancels queries instead of aborting the process.
/// Does not suppress `SIGTERM`.
#[inline]
pub(crate) fn set_repl_mode(enabled: bool) {
    REPL_MODE.store(enabled, Ordering::Release);
}

/// Returns `true` once SIGINT/Ctrl-C or SIGTERM has been received.
#[inline]
pub(crate) fn is_cancelled() -> bool {
    CANCEL.is_cancelled()
}

/// Returns `Err` with exit code 130 (SIGINT) or 143 (SIGTERM) if cancellation has been requested.
#[inline]
pub(crate) fn check_cancelled() -> Result<(), CliError> {
    if CANCEL.is_cancelled() {
        Err(cancelled_error())
    } else {
        Ok(())
    }
}

/// Checks both the process-wide signal token and a caller-supplied cooperative [`CancelToken`].
#[inline]
pub(crate) fn check_cancel_tok(tok: &dyn CancelToken) -> Result<(), CliError> {
    check_cancelled()?;
    if tok.is_cancelled() {
        return Err(CliError::runtime("stury: operation cancelled"));
    }
    Ok(())
}

/// Canonical CLI error for SIGINT (130) or SIGTERM (143) cancellation.
pub(crate) fn cancelled_error() -> CliError {
    if is_terminated() {
        CliError::with_code(EXIT_SIGTERM, "stury: terminated")
    } else {
        CliError::with_code(EXIT_SIGINT, "stury: interrupted")
    }
}

/// Returns `true` if `err` represents cooperative cancellation.
pub(crate) fn is_source_cancelled(err: &SourceError) -> bool {
    err.kind == SourceErrorKind::Cancelled
}

/// Returns `true` if an engine error represents cancellation.
pub(crate) fn is_engine_cancelled(err: &EngineError) -> bool {
    matches!(err, EngineError::Cancelled)
        || matches!(err, EngineError::Source(se) if se.kind == SourceErrorKind::Cancelled)
}

/// Returns `true` if a query error represents cancellation.
pub(crate) fn is_query_cancelled(err: &QueryError) -> bool {
    matches!(err, QueryError::Engine(ee) if is_engine_cancelled(ee))
}

#[cfg(any(unix, windows))]
#[inline]
fn bump_atomic_signal_count(counter: &AtomicUsize) -> usize {
    let mut prev = counter.load(Ordering::Relaxed);
    loop {
        let next = prev.saturating_add(1).min(2);
        match counter.compare_exchange_weak(prev, next, Ordering::AcqRel, Ordering::Relaxed) {
            Ok(_) => return prev,
            Err(cur) => prev = cur,
        }
    }
}

#[cfg(any(unix, windows))]
#[inline]
fn bump_signal_count() -> usize {
    bump_atomic_signal_count(&SIGNAL_COUNT)
}

#[cfg(unix)]
#[allow(unsafe_code)]
unsafe extern "C" fn handle_sigint(_sig: i32) {
    let prev = bump_signal_count();
    let _ = SIGNAL_EXIT_CODE.compare_exchange(0, EXIT_SIGINT, Ordering::AcqRel, Ordering::Acquire);
    CANCEL.cancel_global();
    if prev >= 1 && !REPL_MODE.load(Ordering::Relaxed) {
        unsafe extern "C" {
            fn _exit(status: i32) -> !;
        }
        let code = SIGNAL_EXIT_CODE.load(Ordering::Acquire);
        let status = if code == 0 { EXIT_SIGINT } else { code };
        // SAFETY: POSIX async-signal-safe immediate process termination on second signal.
        unsafe { _exit(i32::from(status)) };
    }
}

#[cfg(unix)]
#[allow(unsafe_code)]
unsafe extern "C" fn handle_sigterm(_sig: i32) {
    let prev = bump_signal_count();
    SIGNAL_EXIT_CODE.store(EXIT_SIGTERM, Ordering::Release);
    CANCEL.cancel_global();
    if prev >= 1 {
        unsafe extern "C" {
            fn _exit(status: i32) -> !;
        }
        // SAFETY: POSIX async-signal-safe immediate process termination on second SIGTERM.
        unsafe { _exit(i32::from(EXIT_SIGTERM)) };
    }
}

/// Installs the platform SIGINT/Ctrl-C and SIGTERM handlers that trip [`token()`].
///
/// Uses `sigaction` with `sa_flags = 0` (no `SA_RESTART`) so blocking reads return `EINTR`
/// on the first signal, and independently preserves `SIG_IGN` for `SIGINT` and `SIGTERM`.
#[cfg(unix)]
#[allow(unsafe_code)]
pub(crate) fn install_signal_handler() {
    const SIGINT: i32 = 2;
    const SIGTERM: i32 = 15;
    const SIG_IGN: usize = 1;

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "openbsd"))]
    #[repr(C)]
    struct SigAction {
        sa_handler: usize,
        sa_mask: u32,
        sa_flags: i32,
    }

    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    #[repr(C)]
    struct SigAction {
        sa_handler: usize,
        sa_mask: [usize; 128 / core::mem::size_of::<usize>()],
        sa_flags: i32,
        sa_restorer: usize,
    }

    #[cfg(all(target_os = "linux", target_env = "musl"))]
    #[repr(C)]
    struct SigAction {
        sa_handler: usize,
        sa_flags: usize,
        sa_restorer: usize,
        sa_mask: [usize; 128 / core::mem::size_of::<usize>()],
    }

    #[cfg(target_os = "freebsd")]
    #[repr(C)]
    struct SigAction {
        sa_handler: usize,
        sa_flags: i32,
        sa_mask: [u32; 4],
    }

    #[cfg(target_os = "netbsd")]
    #[repr(C)]
    struct SigAction {
        sa_handler: usize,
        sa_mask: [u32; 4],
        sa_flags: i32,
    }

    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "openbsd",
        all(target_os = "linux", any(target_env = "gnu", target_env = "musl")),
        target_os = "freebsd",
        target_os = "netbsd"
    ))]
    {
        unsafe extern "C" {
            fn sigaction(sig: i32, act: *const SigAction, oact: *mut SigAction) -> i32;
        }
        for (sig, handler) in [
            (SIGINT, handle_sigint as *const () as usize),
            (SIGTERM, handle_sigterm as *const () as usize),
        ] {
            // SAFETY: `SigAction` matches the platform POSIX `struct sigaction` ABI, zero-init
            // yields an empty `sa_mask` and `sa_flags = 0` (no `SA_RESTART`), and each handler
            // performs only async-signal-safe atomic ops and `_exit`.
            unsafe {
                let mut old: SigAction = core::mem::zeroed();
                if sigaction(sig, core::ptr::null(), &mut old) == 0 && old.sa_handler == SIG_IGN {
                    continue;
                }
                let mut act: SigAction = core::mem::zeroed();
                act.sa_handler = handler;
                let _ = sigaction(sig, &act, core::ptr::null_mut());
            }
        }
    }

    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "openbsd",
        all(target_os = "linux", any(target_env = "gnu", target_env = "musl")),
        target_os = "freebsd",
        target_os = "netbsd"
    )))]
    {
        unsafe extern "C" {
            fn signal(sig: i32, handler: usize) -> usize;
        }
        for (sig, handler) in [
            (SIGINT, handle_sigint as *const () as usize),
            (SIGTERM, handle_sigterm as *const () as usize),
        ] {
            // SAFETY: Fallback for other Unix targets; preserves `SIG_IGN` per signal.
            unsafe {
                let prev = signal(sig, handler);
                if prev == SIG_IGN {
                    let _ = signal(sig, SIG_IGN);
                }
            }
        }
    }
}

#[cfg(windows)]
#[allow(unsafe_code)]
extern "system" fn handle_ctrl_c(ctrl_type: u32) -> i32 {
    const CTRL_C_EVENT: u32 = 0;
    const CTRL_BREAK_EVENT: u32 = 1;
    if ctrl_type == CTRL_C_EVENT || ctrl_type == CTRL_BREAK_EVENT {
        let prev = bump_signal_count();
        let _ =
            SIGNAL_EXIT_CODE.compare_exchange(0, EXIT_SIGINT, Ordering::AcqRel, Ordering::Acquire);
        CANCEL.cancel_global();
        return if prev == 0 || REPL_MODE.load(Ordering::Relaxed) {
            1
        } else {
            0
        };
    }
    0
}

/// Installs the Windows console Ctrl-C handler that trips [`token()`].
#[cfg(windows)]
#[allow(unsafe_code)]
pub(crate) fn install_signal_handler() {
    type CtrlHandler = Option<extern "system" fn(u32) -> i32>;
    unsafe extern "system" {
        fn SetConsoleCtrlHandler(handler: CtrlHandler, add: i32) -> i32;
    }
    // SAFETY: `handle_ctrl_c` only updates process-wide atomics and returns a Win32 BOOL.
    unsafe {
        let _ = SetConsoleCtrlHandler(Some(handle_ctrl_c), 1);
    }
}

/// No-op signal installation on targets without POSIX/Win32 console signals (e.g. WASI).
#[cfg(not(any(unix, windows)))]
pub(crate) fn install_signal_handler() {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reset_does_not_clear_sigterm() {
        // Restore thread-local test state cleanly after testing.
        CANCEL.reset();
        #[cfg(any(unix, windows))]
        {
            TEST_SIGNAL_COUNT.with(|c| c.set(0));
            TEST_SIGNAL_EXIT_CODE.with(|c| c.set(0));
        }

        #[cfg(any(unix, windows))]
        {
            let counter = AtomicUsize::new(0);
            assert_eq!(bump_atomic_signal_count(&counter), 0);
            assert_eq!(bump_atomic_signal_count(&counter), 1);
            assert_eq!(bump_atomic_signal_count(&counter), 2);
            assert_eq!(counter.load(Ordering::Acquire), 2);

            TEST_SIGNAL_COUNT.with(|c| c.set(2));
            TEST_SIGNAL_EXIT_CODE.with(|c| c.set(EXIT_SIGINT));
            CANCEL.cancel();
            assert!(!is_terminated());
            assert_eq!(cancelled_error().exit_code, EXIT_SIGINT);
            reset();
            assert!(!is_cancelled());
            assert_eq!(TEST_SIGNAL_EXIT_CODE.with(std::cell::Cell::get), 0);
            assert_eq!(TEST_SIGNAL_COUNT.with(std::cell::Cell::get), 0);

            TEST_SIGNAL_EXIT_CODE.with(|c| c.set(EXIT_SIGTERM));
            CANCEL.cancel();
            assert!(is_terminated());
            assert_eq!(cancelled_error().exit_code, EXIT_SIGTERM);
            reset();
            assert!(is_terminated());
            assert!(is_cancelled());

            TEST_SIGNAL_COUNT.with(|c| c.set(0));
            TEST_SIGNAL_EXIT_CODE.with(|c| c.set(0));
            CANCEL.reset();
        }
    }
}
