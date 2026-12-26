//! Owned byte buffer (`stury_bytes_t`) and raw C pointer validation helpers.

use std::ffi::c_char;
use std::mem::ManuallyDrop;
use std::ptr;

use crate::error::FfiError;
use crate::ffi_guard;

/// Owned byte buffer returned by `stury_*` functions and freed with [`stury_bytes_free`].
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct SturyBytes {
    /// Pointer to heap-allocated UTF-8 or binary bytes (`NULL` when empty with `cap == 0`).
    pub ptr: *mut u8,
    /// Valid byte length.
    pub len: usize,
    /// Allocated capacity owned by the Rust allocator.
    pub cap: usize,
}

impl Default for SturyBytes {
    #[inline]
    fn default() -> Self {
        Self::empty()
    }
}

impl SturyBytes {
    /// Returns an empty zero-allocation buffer (`ptr == NULL, len == 0, cap == 0`).
    #[inline]
    #[must_use]
    pub const fn empty() -> Self {
        Self {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        }
    }

    /// Transfers ownership of a Rust `Vec<u8>` into a C-owned [`SturyBytes`].
    #[must_use]
    pub fn from_vec(mut v: Vec<u8>) -> Self {
        if v.capacity() == 0 {
            return Self::empty();
        }
        v.shrink_to_fit();
        let mut md = ManuallyDrop::new(v);
        Self {
            ptr: md.as_mut_ptr(),
            len: md.len(),
            cap: md.capacity(),
        }
    }

    /// Borrows the contents as a byte slice (for Rust tests and internal callers).
    ///
    /// # Safety
    /// `self` must be a live, unfreed `SturyBytes` produced by `SturyBytes::from_vec` or `empty`.
    #[must_use]
    pub unsafe fn as_slice(&self) -> &[u8] {
        if self.ptr.is_null() || self.len == 0 {
            &[]
        } else {
            // SAFETY: Non-NULL `self.ptr` points to `self.len` initialized bytes owned by `self`.
            unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
        }
    }
}

/// Frees a [`SturyBytes`] buffer returned by a `stury_*` function. Safe to call on empty/NULL buffers.
///
/// # Safety
/// `buf` must have been returned by a `stury_*` API and must not be freed more than once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_bytes_free(buf: SturyBytes) {
    ffi_guard!(ret: (), {
        if !buf.ptr.is_null() && buf.cap > 0 {
            // SAFETY: `buf` originated from `SturyBytes::from_vec` (a `Vec<u8>` allocated with
            // the global allocator) with matching `(ptr, len, cap)` and is freed at most once.
            let _ = unsafe { Vec::from_raw_parts(buf.ptr, buf.len, buf.cap) };
        }
    })
}

/// Converts a required C byte buffer `(ptr, len)` to `&[u8]`.
///
/// Rejects `ptr == NULL` with `STURY_ERR_INVALID_ARG` (pass a non-NULL pointer with `len == 0`
/// for an empty slice, matching stury's strict NULL contract).
///
/// # Safety
/// If `ptr` is non-NULL, it must be valid for reads of `len` bytes for `'a`.
pub(crate) unsafe fn req_bytes<'a>(
    ptr: *const u8,
    len: usize,
    name: &str,
) -> Result<&'a [u8], FfiError> {
    if ptr.is_null() {
        return Err(FfiError::invalid_arg(format!(
            "required buffer `{name}` is NULL"
        )));
    }
    if len == 0 {
        return Ok(&[]);
    }
    if len > isize::MAX as usize {
        return Err(FfiError::invalid_arg(format!(
            "buffer `{name}` length overflows isize::MAX"
        )));
    }
    // SAFETY: Caller guarantees `ptr` is valid for `len` readable bytes (and `len <= isize::MAX`).
    Ok(unsafe { std::slice::from_raw_parts(ptr, len) })
}

/// Converts a required C UTF-8 string `(ptr, len)` to `&str`.
///
/// # Safety
/// If `ptr` is non-NULL, it must be valid for reads of `len` bytes for `'a`.
pub(crate) unsafe fn req_str<'a>(
    ptr: *const c_char,
    len: usize,
    name: &str,
) -> Result<&'a str, FfiError> {
    // SAFETY: Forwarding C pointer validity invariant from caller to `req_bytes`.
    let bytes = unsafe { req_bytes(ptr.cast::<u8>(), len, name)? };
    std::str::from_utf8(bytes)
        .map_err(|_| FfiError::invalid_arg(format!("string `{name}` is not valid UTF-8")))
}

/// Converts an optional C UTF-8 string `(ptr, len)` to `Option<&str>` (`NULL` -> `None`).
///
/// # Safety
/// If `ptr` is non-NULL, it must be valid for reads of `len` bytes for `'a`.
pub(crate) unsafe fn opt_str<'a>(
    ptr: *const c_char,
    len: usize,
    name: &str,
) -> Result<Option<&'a str>, FfiError> {
    if ptr.is_null() {
        return Ok(None);
    }
    // SAFETY: Non-NULL pointer validity is guaranteed by caller.
    unsafe { req_str(ptr, len, name).map(Some) }
}

use stury::model::columnar::ScalarValue as SV;

/// Converts a C byte buffer `(ptr, len)` allowing `(NULL, 0)` as `&[]`, rejecting `(NULL, >0)`.
/// # Safety
/// Non-NULL `ptr` must be valid for reads of `len` bytes for `'a`.
pub(crate) unsafe fn opt_bytes<'a>(
    ptr: *const u8,
    len: usize,
    name: &str,
) -> Result<&'a [u8], FfiError> {
    if ptr.is_null() {
        return (len == 0)
            .then_some(&[][..])
            .ok_or_else(|| FfiError::invalid_arg(format!("NULL `{name}`")));
    }
    // SAFETY: Non-NULL pointer validity guaranteed by caller.
    unsafe { req_bytes(ptr, len, name) }
}

/// Converts a C UTF-8 buffer `(ptr, len)` allowing `(NULL, 0)` as `""`, rejecting `(NULL, >0)`.
/// # Safety
/// Non-NULL `ptr` must be valid for reads of `len` bytes for `'a`.
pub(crate) unsafe fn opt_str_empty<'a>(
    ptr: *const c_char,
    len: usize,
    name: &str,
) -> Result<&'a str, FfiError> {
    // SAFETY: Forwarding C pointer validity to `opt_bytes`.
    std::str::from_utf8(unsafe { opt_bytes(ptr.cast::<u8>(), len, name)? })
        .map_err(|_| FfiError::invalid_arg(format!("`{name}` is invalid UTF-8")))
}

/// Serializes `val` as compact UTF-8 JSON and writes it into required out-pointer `out`.
/// # Safety
/// Non-NULL `out` must be aligned and writable.
pub(crate) unsafe fn write_json_out(
    out: *mut SturyBytes,
    val: &SV,
    name: &str,
) -> Result<(), FfiError> {
    // SAFETY: Caller guarantees non-NULL `out` is aligned and writable.
    unsafe {
        write_out(
            out,
            SturyBytes::from_vec(crate::ops::scalar_to_json_bytes(val)?),
            name,
        )
    }
}

pub(crate) trait IntoSv {
    fn into_sv(self) -> SV;
}
macro_rules! impl_sv { ($($t:ty => $f:expr),* $(,)?) => {$( impl IntoSv for $t { #[inline] fn into_sv(self) -> SV { ($f)(self) } } )*}; }
impl_sv!(
    SV => |v| v, bool => SV::Bool, i64 => SV::Int64, u64 => SV::UInt64, f64 => SV::Float64,
    u32 => |v| SV::UInt64(u64::from(v)), usize => |v| SV::UInt64(v as u64),
    &str => |v: &str| SV::Utf8(v.to_owned()), String => SV::Utf8, Vec<SV> => SV::List,
);

pub(crate) fn push_u64s(fs: &mut Vec<(Box<str>, SV)>, pairs: &[(&str, u64)]) {
    fs.extend(pairs.iter().map(|&(k, v)| (Box::from(k), SV::UInt64(v))));
}

#[macro_export]
macro_rules! sv_obj {
    ($($k:expr => $v:expr),* $(,)?) => {
        stury::model::columnar::ScalarValue::Struct(vec![$((Box::from($k), $crate::bytes::IntoSv::into_sv($v))),*])
    };
}

#[macro_export]
macro_rules! ffi_free_fn {
    ($(#[$m:meta])* $f:ident, $ty:ty) => {
        $(#[$m])*
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(p: *mut $ty) {
            $crate::ffi_guard!(ret: (), {
                if !p.is_null() {
                    // SAFETY: `p` was created via `Box::into_raw` and is freed at most once.
                    let _ = unsafe { Box::from_raw(p) };
                }
            })
        }
    };
}

#[macro_export]
macro_rules! impl_poisonable {
    ($($ty:ty),+ $(,)?) => {$(
        impl $crate::error::PoisonableHandle for $ty {
            #[inline] fn poison_flag(&self) -> &std::sync::atomic::AtomicBool { &self.poisoned }
        }
    )+};
}

/// Writes `value` into a required out-pointer, rejecting `NULL`.
/// # Safety
/// If `out` is non-NULL, it must be properly aligned and writable.
pub(crate) unsafe fn write_out<T>(out: *mut T, value: T, name: &str) -> Result<(), FfiError> {
    check_out_ptr(out, name)?;
    // SAFETY: Caller guarantees non-NULL `out` is aligned and writable.
    unsafe { out.write(value) };
    Ok(())
}

/// Validates that a required out-pointer is non-NULL before executing fallible work.
pub(crate) fn check_out_ptr<T>(out: *mut T, name: &str) -> Result<(), FfiError> {
    (!out.is_null())
        .then_some(())
        .ok_or_else(|| FfiError::invalid_arg(format!("output pointer `{name}` is NULL")))
}
