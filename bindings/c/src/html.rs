//! Streaming HTML5 rewriter C ABI (`stury_html_rewriter_*`, `stury_html_el_*`).

use std::ffi::{c_char, c_void};
use std::sync::atomic::AtomicBool;
use stury::host::{ByteWrite, IoError};
use stury::ops::html_rewrite::{
    ContentType, HtmlRewriter, RewriterConfig, RewriterElement, RewriterError,
};

use crate::bytes::{check_out_ptr, opt_bytes, opt_str_empty, req_str, write_out};
use crate::error::{
    FfiError, STURY_ERR_CANCELLED, STURY_ERR_EDIT, STURY_ERR_LIMIT, STURY_ERR_SYNTAX, SturyErr,
};
use crate::{ffi_free_fn, ffi_guard, impl_poisonable};

pub type SturyEmitFn = unsafe extern "C" fn(*mut c_void, *const u8, usize) -> bool;
pub type SturyHtmlElFn = unsafe extern "C" fn(*mut c_void, *mut SturyHtmlEl) -> bool;
pub type SturyHtmlPos = u32;
pub const STURY_HTML_POS_BEFORE: SturyHtmlPos = 0;
pub const STURY_HTML_POS_AFTER: SturyHtmlPos = 1;
pub const STURY_HTML_POS_PREPEND: SturyHtmlPos = 2;
pub const STURY_HTML_POS_APPEND: SturyHtmlPos = 3;
pub const STURY_HTML_POS_SET_INNER: SturyHtmlPos = 4;
pub const STURY_HTML_POS_REPLACE: SturyHtmlPos = 5;
const STOP: &str = "__stury_c_stop__";

struct CallbackSink(SturyEmitFn, *mut c_void);
// SAFETY: `SturyHtmlRewriter` requires serialized access per C ABI handle contract.
unsafe impl Send for CallbackSink {}

struct SendCtx(*mut c_void);
// SAFETY: `SturyHtmlRewriter` requires serialized access per C ABI handle contract.
unsafe impl Send for SendCtx {}
impl ByteWrite for CallbackSink {
    fn write(&mut self, buf: &[u8]) -> Result<usize, IoError> {
        // SAFETY: Caller supplies a valid `stury_emit_fn` and context for rewriter lifetime.
        if buf.is_empty() || unsafe { (self.0)(self.1, buf.as_ptr(), buf.len()) } {
            Ok(buf.len())
        } else {
            Err(IoError::BrokenPipe)
        }
    }
    fn flush(&mut self) -> Result<(), IoError> {
        Ok(())
    }
}

fn map_err(e: RewriterError) -> FfiError {
    match e {
        RewriterError::InvalidSelector(m) => FfiError::new(STURY_ERR_SYNTAX, m),
        RewriterError::DepthExceeded | RewriterError::BufferExceeded => {
            FfiError::new(STURY_ERR_LIMIT, e.to_string())
        }
        RewriterError::Io(IoError::BrokenPipe) => FfiError::new(STURY_ERR_CANCELLED, "stopped"),
        RewriterError::Handler(ref m) if m == STOP => FfiError::new(STURY_ERR_CANCELLED, "stopped"),
        RewriterError::AlreadyEnded => FfiError::invalid_arg("HTML rewriter already ended"),
        other => FfiError::new(STURY_ERR_EDIT, other.to_string()),
    }
}

pub struct SturyHtmlRewriter {
    inner: Option<HtmlRewriter<'static, CallbackSink>>,
    poisoned: AtomicBool,
}
impl_poisonable!(SturyHtmlRewriter);

#[repr(transparent)]
pub struct SturyHtmlEl(RewriterElement);

#[inline]
unsafe fn el_mut<'a>(el: *mut SturyHtmlEl) -> Result<&'a mut RewriterElement, FfiError> {
    // SAFETY: Caller passes the live mutable `stury_html_el_t` from the active callback.
    (!el.is_null())
        .then(|| unsafe { &mut (*el).0 })
        .ok_or_else(|| FfiError::invalid_arg("NULL HTML element"))
}

#[inline]
unsafe fn put_str(s: &str, p: *mut *const c_char, l: *mut usize) {
    // SAFETY: Caller guarantees non-NULL out-pointers are writable.
    unsafe {
        if !p.is_null() {
            p.write(s.as_ptr().cast());
        }
        if !l.is_null() {
            l.write(s.len());
        }
    }
}

macro_rules! rw_fns {
    (new $nf:ident($($na:ident: $nt:ty),*) => $nb:expr;
     $($f:ident($($a:ident: $t:ty),*) => |$r:ident| $b:expr;)*) => {
        /// # Safety
        /// `sink` and `out_rw` must be non-NULL; `sink_ctx` must outlive the rewriter.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $nf($($na: $nt),*) -> SturyErr { ffi_guard!({ $nb }) }
        $(
            /// # Safety
            /// `rw` and pointer arguments must satisfy the C ABI validity contract.
            #[unsafe(no_mangle)]
            pub unsafe extern "C" fn $f(rw: *mut SturyHtmlRewriter $(, $a: $t)*) -> SturyErr {
                ffi_guard!(mut rw, |$r| { $b })
            }
        )*
    };
}

rw_fns! {
    new stury_html_rewriter_new(sink: Option<SturyEmitFn>, sink_ctx: *mut c_void, out_rw: *mut *mut SturyHtmlRewriter) => {
        check_out_ptr(out_rw, "out_rw")?;
        let cb = sink.ok_or_else(|| FfiError::invalid_arg("sink callback is NULL"))?;
        let rw = HtmlRewriter::new(RewriterConfig::default(), CallbackSink(cb, sink_ctx));
        let h = Box::new(SturyHtmlRewriter { inner: Some(rw), poisoned: AtomicBool::new(false) });
        // SAFETY: `out_rw` validated non-NULL above.
        unsafe { write_out(out_rw, Box::into_raw(h), "out_rw") }
    };
    stury_html_rewriter_on_element(sel_p: *const c_char, sel_l: usize, fn_cb: Option<SturyHtmlElFn>, ctx: *mut c_void) => |r| {
        let cb = fn_cb.ok_or_else(|| FfiError::invalid_arg("element callback is NULL"))?;
        // SAFETY: Caller guarantees `sel_p[..sel_l]` is readable.
        let sel = unsafe { req_str(sel_p, sel_l, "selector")? };
        let inner = r.inner.as_mut().ok_or_else(|| FfiError::invalid_arg("rewriter ended"))?;
        let ctx = SendCtx(ctx);
        inner.on_element(sel, move |el: &mut RewriterElement| {
            let ctx = &ctx;
            // SAFETY: `SturyHtmlEl` is `#[repr(transparent)]` over `RewriterElement`.
            if unsafe { cb(ctx.0, (el as *mut RewriterElement).cast()) } { Ok(()) }
            else { Err(RewriterError::Handler(STOP.into())) }
        }).map_err(map_err)?;
        Ok(())
    };
    stury_html_rewriter_write(chunk: *const u8, len: usize) => |r| {
        // SAFETY: Caller guarantees non-NULL `chunk[..len]` is readable.
        let b = unsafe { opt_bytes(chunk, len, "chunk")? };
        r.inner.as_mut().ok_or_else(|| FfiError::invalid_arg("rewriter ended"))?.write(b).map_err(map_err)
    };
    stury_html_rewriter_end() => |r| {
        r.inner.take().ok_or_else(|| FfiError::invalid_arg("rewriter ended"))?.end().map(|_| ()).map_err(map_err)
    };
}
ffi_free_fn!(
    /// # Safety
    /// `p` must be NULL or returned by `stury_html_rewriter_new`, freed at most once.
    stury_html_rewriter_free,
    SturyHtmlRewriter
);

macro_rules! el_fns {
    (@void $($f:ident => |$e:ident| $b:expr;)*) => {$(
        /// # Safety
        /// `el` must be live during an active element callback.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(el: *mut SturyHtmlEl) {
            ffi_guard!(ret: (), {
                // SAFETY: Active callback handle guaranteed by caller.
                if let Ok($e) = unsafe { el_mut(el) } { $b; }
            })
        }
    )*};
    (@err $($f:ident($($a:ident: $t:ty),*) => |$e:ident| $b:expr;)*) => {$(
        /// # Safety
        /// `el` and pointer args must be valid during an active element callback.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(el: *mut SturyHtmlEl $(, $a: $t)*) -> SturyErr {
            ffi_guard!({
                // SAFETY: Active callback handle guaranteed by caller.
                let $e = unsafe { el_mut(el)? };
                $b
            })
        }
    )*};
    (@ro $f:ident($($a:ident: $t:ty),*) => |$e:ident| $b:expr) => {
        /// # Safety
        /// `el` and pointer args must be valid during an active element callback.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(el: *const SturyHtmlEl $(, $a: $t)*) {
            ffi_guard!(ret: (), {
                if el.is_null() { return; }
                // SAFETY: Non-NULL `el` is live for this callback.
                let $e = unsafe { &(*el).0 };
                $b
            })
        }
    };
    (@ro $f:ident($($a:ident: $t:ty),*) -> $r:ty = $def:expr => |$e:ident| $b:expr) => {
        /// # Safety
        /// `el` and pointer args must be valid during an active element callback.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn $f(el: *const SturyHtmlEl $(, $a: $t)*) -> $r {
            ffi_guard!(ret: $def, {
                if el.is_null() { return $def; }
                // SAFETY: Non-NULL `el` is live for this callback.
                let $e = unsafe { &(*el).0 };
                $b
            })
        }
    };
}
el_fns!(@void
    stury_html_el_remove => |e| e.remove();
    stury_html_el_remove_and_keep_content => |e| e.remove_and_keep_content();
);
el_fns!(@ro stury_html_el_tag_name(out_p: *mut *const c_char, out_l: *mut usize) => |e| {
    // SAFETY: Non-NULL out-pointers guaranteed writable by caller.
    unsafe { put_str(e.tag_name(), out_p, out_l) };
});
el_fns!(@ro stury_html_el_get_attr(name: *const c_char, nlen: usize, out_v: *mut *const c_char, out_l: *mut usize) -> bool = false => |e| {
    // SAFETY: Readable `name[..nlen]` and writable out-pointers guaranteed by caller.
    let Ok(k) = (unsafe { req_str(name, nlen, "name") }) else { return false };
    let Some(v) = e.get_attribute(k) else { return false };
    // SAFETY: Writable out-pointers guaranteed by caller.
    unsafe { put_str(v, out_v, out_l) };
    true
});
el_fns!(@err
    stury_html_el_set_tag_name(name: *const c_char, len: usize) => |e| {
        // SAFETY: Readable `name[..len]` guaranteed by caller.
        let s = unsafe { req_str(name, len, "name")? };
        if s.is_empty() { return Err(FfiError::invalid_arg("empty HTML tag name")); }
        e.set_tag_name(s); Ok(())
    };
    stury_html_el_set_attr(name: *const c_char, nlen: usize, val: *const c_char, vlen: usize) => |e| {
        // SAFETY: Readable `name` and optional `val` slices guaranteed by caller.
        e.set_attribute(unsafe { req_str(name, nlen, "name")? }, unsafe { opt_str_empty(val, vlen, "val")? });
        Ok(())
    };
    stury_html_el_remove_attr(name: *const c_char, nlen: usize) => |e| {
        // SAFETY: Readable `name[..nlen]` guaranteed by caller.
        e.remove_attribute(unsafe { req_str(name, nlen, "name")? }); Ok(())
    };
    stury_html_el_insert(pos: SturyHtmlPos, content: *const c_char, len: usize, is_html: bool) => |e| {
        // SAFETY: Optional `content[..len]` guaranteed by caller.
        let s = unsafe { opt_str_empty(content, len, "content")? };
        let k = if is_html { ContentType::Html } else { ContentType::Text };
        match pos {
            STURY_HTML_POS_BEFORE => e.before(s, k), STURY_HTML_POS_AFTER => e.after(s, k),
            STURY_HTML_POS_PREPEND => e.prepend(s, k), STURY_HTML_POS_APPEND => e.append(s, k),
            STURY_HTML_POS_SET_INNER => e.set_inner_content(s, k), STURY_HTML_POS_REPLACE => e.replace(s, k),
            o => return Err(FfiError::invalid_arg(format!("unknown HTML insert pos {o}"))),
        }
        Ok(())
    };
);
