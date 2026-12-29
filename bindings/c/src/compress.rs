//! Compression and decompression (`stury_compress`, `stury_decompress`, `stury_zstd_*`).

use stury::io::compress::{
    CompressError, DEFAULT_MAX_DECOMPRESSED_BYTES, OutputCodec, compress_bytes, decompress_auto,
    decompress_stream,
};

use crate::bytes::{SturyBytes, check_out_ptr, req_bytes, write_out};
use crate::error::{
    FfiError, STURY_ERR_IO, STURY_ERR_LIMIT, STURY_ERR_SYNTAX, STURY_ERR_UNSUPPORTED, SturyErr,
};
use crate::ffi_guard;

pub type SturyCodec = u32;
pub const STURY_CODEC_NONE: SturyCodec = 0;
pub const STURY_CODEC_GZIP: SturyCodec = 1;
pub const STURY_CODEC_ZSTD: SturyCodec = 2;
pub const STURY_CODEC_LZ4: SturyCodec = 3;
pub const STURY_CODEC_AUTO: SturyCodec = 255;

fn map_compress_err(e: CompressError) -> FfiError {
    match e {
        CompressError::Corrupt(m) => FfiError::new(STURY_ERR_SYNTAX, m),
        CompressError::Unsupported(m) => FfiError::new(STURY_ERR_UNSUPPORTED, m),
        CompressError::OutOfMemory => FfiError::new(STURY_ERR_LIMIT, e.to_string()),
        other => FfiError::new(STURY_ERR_IO, other.to_string()),
    }
}

fn codec_out(c: SturyCodec) -> Result<OutputCodec, FfiError> {
    match c {
        STURY_CODEC_NONE => Ok(OutputCodec::None),
        STURY_CODEC_GZIP => Ok(OutputCodec::Gzip),
        STURY_CODEC_ZSTD => Ok(OutputCodec::Zstd),
        STURY_CODEC_LZ4 => Ok(OutputCodec::Lz4),
        o => Err(FfiError::invalid_arg(format!("unknown codec {o}"))),
    }
}

fn do_compress(b: &[u8], c: SturyCodec, lvl: i32) -> Result<Vec<u8>, FfiError> {
    let mut d = Vec::new();
    compress_bytes(codec_out(c)?, (lvl != 0).then_some(lvl), b, &mut d)
        .map_err(map_compress_err)?;
    Ok(d)
}

fn do_decompress(b: &[u8], c: SturyCodec, max: usize) -> Result<Vec<u8>, FfiError> {
    let (cap, mut d) = (
        if max == 0 {
            DEFAULT_MAX_DECOMPRESSED_BYTES
        } else {
            max
        },
        Vec::new(),
    );
    let r = if c == STURY_CODEC_AUTO {
        decompress_auto(b, &mut d, cap).map(|_| ())
    } else {
        decompress_stream(codec_out(c)?, b, &mut d, cap)
    };
    r.map_err(map_compress_err)?;
    Ok(d)
}

/// # Safety
/// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_compress(
    data: *const u8,
    len: usize,
    codec: SturyCodec,
    level: i32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let b = unsafe { req_bytes(data, len, "data")? };
        let res = do_compress(b, codec, level)?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
    })
}

/// # Safety
/// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_decompress(
    data: *const u8,
    len: usize,
    codec: SturyCodec,
    max_bytes: usize,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let b = unsafe { req_bytes(data, len, "data")? };
        let res = do_decompress(b, codec, max_bytes)?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
    })
}

/// # Safety
/// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_zstd_compress(
    data: *const u8,
    len: usize,
    level: i32,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let b = unsafe { req_bytes(data, len, "data")? };
        let res = do_compress(b, STURY_CODEC_ZSTD, level)?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
    })
}

/// # Safety
/// `data[..len]` must be readable; `out` must be a valid non-NULL pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn stury_zstd_decompress(
    data: *const u8,
    len: usize,
    max_bytes: usize,
    out: *mut SturyBytes,
) -> SturyErr {
    ffi_guard!({
        check_out_ptr(out, "out")?;
        // SAFETY: Caller guarantees `data[..len]` is readable.
        let b = unsafe { req_bytes(data, len, "data")? };
        let res = do_decompress(b, STURY_CODEC_ZSTD, max_bytes)?;
        // SAFETY: `out` validated non-NULL above.
        unsafe { write_out(out, SturyBytes::from_vec(res), "out") }
    })
}
