//! Structural metadata inspection (`stury_inspect`).

use std::sync::Arc;

use stury::host::OwnedReadAt;

use crate::bytes::{SturyBytes, check_out_ptr, req_bytes, write_out};
use crate::error::SturyErr;
use crate::ffi_guard;
use crate::ops::resolve_format;

/// # Safety
/// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_inspect(
    data: *const u8,
    len: usize,
    fmt: u32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let bytes = unsafe { req_bytes(data, len, "data")? };
        let format = resolve_format(bytes, fmt)?;
        let val = stury::ops::inspect::inspect_bytes_compact_with_read_at(bytes, format, || {
            Arc::new(OwnedReadAt::new(Arc::from(bytes)))
        });
        let res = crate::ops::scalar_to_json_bytes(&val)?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
    })
}
