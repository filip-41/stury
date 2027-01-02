//! Incremental partial JSON parser (`stury_partial_*`).

use std::sync::atomic::AtomicBool;

use stury::formats::json::partial::{PartialError, PartialJsonParser};

use crate::bytes::{SturyBytes, check_out_ptr, opt_bytes, write_out};
use crate::error::{FfiError, STURY_ERR_LIMIT, STURY_ERR_SYNTAX, SturyErr};
use crate::{ffi_free_fn, ffi_guard, impl_poisonable};

pub struct SturyPartial {
    parser: PartialJsonParser,
    poisoned: AtomicBool,
}
impl_poisonable!(SturyPartial);

fn map_partial_err(e: PartialError) -> FfiError {
    match e {
        PartialError::MaxBytesExceeded(_)
        | PartialError::DepthExceeded(_)
        | PartialError::OutOfMemory(_) => FfiError::new(STURY_ERR_LIMIT, e.to_string()),
        _ => FfiError::new(STURY_ERR_SYNTAX, e.to_string()),
    }
}

/// # Safety
/// `out_partial` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_partial_new(
    max_bytes: usize,
    out_partial: *mut *mut SturyPartial,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out_partial, "out_partial")?;
        let parser = if max_bytes == 0 {
            PartialJsonParser::default()
        } else {
            PartialJsonParser::new(max_bytes, stury::model::DEFAULT_MAX_DEPTH)
        };
        let h = Box::new(SturyPartial {
            parser,
            poisoned: AtomicBool::new(false),
        });
        // SAFETY: `out_partial` validated non-NULL above.
        unsafe { write_out(out_partial, Box::into_raw(h), "out_partial") }
    })
}

/// # Safety
/// `ps` and pointer args must satisfy the C ABI validity contract.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_partial_feed(
    ps: *mut SturyPartial,
    chunk: *const u8,
    chunk_len: usize,
    is_last: bool,
    out_complete_opt: *mut bool,
    out_consumed_opt: *mut u64,
) -> SturyErr {
    ffi_guard!(mut ps, |p| {
        p.parser
            // SAFETY: Caller guarantees non-NULL `chunk[..chunk_len]` is readable.
            .feed(unsafe { opt_bytes(chunk, chunk_len, "chunk")? })
            .map_err(map_partial_err)?;
        if is_last {
            p.parser.finish().map_err(map_partial_err)?;
        }
        // SAFETY: Caller guarantees non-NULL out-pointers are writable.
        unsafe {
            if !out_complete_opt.is_null() {
                out_complete_opt.write(p.parser.is_complete());
            }
            if !out_consumed_opt.is_null() {
                out_consumed_opt.write(p.parser.consumed_bytes() as u64);
            }
        }
        Ok(())
    })
}

/// # Safety
/// `ps` and pointer args must satisfy the C ABI validity contract.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_partial_snapshot_json(
    ps: *const SturyPartial,
    out_json: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!(ref ps, |p| {
        check_out_ptr(out_json, "out_json")?;
        let json = p.parser.snapshot_json().map_err(map_partial_err)?;
        // SAFETY: `out_json` validated non-NULL above.
        unsafe { write_out(out_json, SturyBytes::from_vec(json), "out_json") }
    })
}

ffi_free_fn!(
    /// # Safety
    /// `p` must be NULL or returned by `stury_partial_new`, freed at most once.
    stury_partial_free,
    SturyPartial
);
