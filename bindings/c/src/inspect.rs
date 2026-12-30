//! Structural metadata inspection (`stury_inspect`).

use std::sync::Arc;

use stury::FormatId;
use stury::host::{NeverCancel, OwnedReadAt, ReadAt};
use stury::model::columnar::ScalarValue;
use stury::ops::inspect::{InspectOptions, InspectScalarStyle, inspect_header};

use crate::bytes::{SturyBytes, check_out_ptr, req_bytes, write_out};
use crate::error::SturyErr;
use crate::ffi_guard;
use crate::ops::resolve_format;

/// Pure safe format/metadata inspection returning a structured [`ScalarValue::Struct`].
pub fn inspect_bytes(bytes: &[u8], format: FormatId) -> ScalarValue {
    inspect_bytes_with_read_at(bytes, format, || {
        Arc::new(OwnedReadAt::new(Arc::from(bytes)))
    })
}

/// Pure safe format/metadata inspection using a caller-supplied [`stury::host::ReadAt`] factory
/// so bindings owning a reference-counted buffer avoid copying `bytes`.
pub fn inspect_bytes_with_read_at(
    bytes: &[u8],
    format: FormatId,
    make_read_at: impl FnOnce() -> Arc<dyn ReadAt>,
) -> ScalarValue {
    let sn = stury::sniff(bytes);
    let opts = InspectOptions {
        compression: Some(sn.compression),
        sniff: Some(sn),
        ..Default::default()
    };
    stury::ops::inspect::inspect_bytes_with_read_at(
        bytes,
        format,
        &opts,
        InspectScalarStyle::Compact,
        &NeverCancel,
        make_read_at,
    )
    .unwrap_or_else(|_| {
        inspect_header(
            format,
            Some(bytes.len() as u64),
            &opts,
            InspectScalarStyle::Compact,
        )
    })
}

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
        let res = crate::ops::scalar_to_json_bytes(&inspect_bytes(bytes, format))?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
    })
}
