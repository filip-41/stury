//! Streaming HTML5 rewriter bindings (`HtmlRewriter`, `HtmlElement`, `rewrite_html`).
//!
//! Declarative rule dicts execute 100% off-GIL. Python element callbacks receive a TOCTOU-safe
//! [`HtmlElement`] backed by `Arc<Mutex<Option<ElementPtr>>>` invalidated strictly *before* the
//! callback returns so retaining an element past its callback never causes use-after-free on
//! free-threaded Python (`3.13t`/`3.14t`).

use std::ptr::NonNull;
use std::sync::{Arc, Mutex};

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::{PyBytes, PyDict, PyList, PyMapping, PySequence};
use stury::host::{ByteWrite, IoError};
use stury::ops::html_rewrite::{
    ContentType, HtmlRewriter as CoreHtmlRewriter, RewriterConfig, RewriterElement, RewriterError,
};

use crate::convert::extract_input_bytes;
use crate::error::{
    SturyEditError, SturyError, SturyInvalidOptionError, SturyLimitError, SturySyntaxError,
};

const PY_ERR_SENTINEL: &str = "__stury_py_err__";

/// `Send`-wrapped non-null pointer to a live [`RewriterElement`] strictly valid inside one active
/// element callback invocation. Guarded by `Arc<Mutex<Option<ElementPtr>>>` and cleared to `None`
/// in [`ElementScopeGuard::drop`] *before* the callback returns.
struct ElementPtr(NonNull<RewriterElement>);

// SAFETY: Access is serialized by `Mutex<Option<ElementPtr>>` and cleared strictly before the
// borrowed `&mut RewriterElement` lifetime ends inside `on_element`.
unsafe impl Send for ElementPtr {}

struct ElementScopeGuard(Arc<Mutex<Option<ElementPtr>>>);
impl Drop for ElementScopeGuard {
    fn drop(&mut self) {
        let mut slot = self.0.lock().unwrap_or_else(|e| e.into_inner());
        *slot = None;
    }
}

/// TOCTOU-safe element handle passed to Python callbacks in [`HtmlRewriter`].
#[pyclass(frozen, module = "stury")]
pub struct HtmlElement {
    ptr: Arc<Mutex<Option<ElementPtr>>>,
}

impl HtmlElement {
    fn with_el<R>(&self, f: impl FnOnce(&mut RewriterElement) -> R) -> PyResult<R> {
        let mut guard = self
            .ptr
            .lock()
            .map_err(|_| SturyError::new_err("HtmlElement lock poisoned"))?;
        let ep = guard.as_mut().ok_or_else(|| {
            SturyEditError::new_err("HtmlElement handle expired outside its callback")
        })?;
        // SAFETY: `ElementPtr` is live while `Some(...)` under the mutex; the scope guard locks
        // and clears it to `None` strictly before the callback returns.
        Ok(f(unsafe { ep.0.as_mut() }))
    }
}

fn parse_content_type(html: bool) -> ContentType {
    if html {
        ContentType::Html
    } else {
        ContentType::Text
    }
}

#[pymethods]
impl HtmlElement {
    #[getter]
    fn tag_name(&self) -> PyResult<String> {
        self.with_el(|el| el.tag_name().to_owned())
    }

    fn set_tag_name(&self, name: &str) -> PyResult<()> {
        if name.is_empty() {
            return Err(PyValueError::new_err("tag name must not be empty"));
        }
        self.with_el(|el| el.set_tag_name(name))
    }

    #[getter]
    fn is_void(&self) -> PyResult<bool> {
        self.with_el(|el| el.is_void())
    }

    #[getter]
    fn is_self_closing(&self) -> PyResult<bool> {
        self.with_el(|el| el.is_self_closing())
    }

    #[getter]
    fn attributes(&self) -> PyResult<Vec<(String, String)>> {
        self.with_el(|el| el.attributes().to_vec())
    }

    fn get_attribute(&self, name: &str) -> PyResult<Option<String>> {
        self.with_el(|el| el.get_attribute(name).map(str::to_owned))
    }

    fn has_attribute(&self, name: &str) -> PyResult<bool> {
        self.with_el(|el| el.has_attribute(name))
    }

    fn set_attribute(&self, name: &str, value: &str) -> PyResult<()> {
        self.with_el(|el| el.set_attribute(name, value))
    }

    fn remove_attribute(&self, name: &str) -> PyResult<()> {
        self.with_el(|el| el.remove_attribute(name))
    }

    #[pyo3(signature = (content, *, html=false))]
    fn before(&self, content: &str, html: bool) -> PyResult<()> {
        self.with_el(|el| el.before(content, parse_content_type(html)))
    }

    #[pyo3(signature = (content, *, html=false))]
    fn after(&self, content: &str, html: bool) -> PyResult<()> {
        self.with_el(|el| el.after(content, parse_content_type(html)))
    }

    #[pyo3(signature = (content, *, html=false))]
    fn prepend(&self, content: &str, html: bool) -> PyResult<()> {
        self.with_el(|el| el.prepend(content, parse_content_type(html)))
    }

    #[pyo3(signature = (content, *, html=false))]
    fn append(&self, content: &str, html: bool) -> PyResult<()> {
        self.with_el(|el| el.append(content, parse_content_type(html)))
    }

    #[pyo3(signature = (content, *, html=false))]
    fn set_inner_content(&self, content: &str, html: bool) -> PyResult<()> {
        self.with_el(|el| el.set_inner_content(content, parse_content_type(html)))
    }

    #[pyo3(signature = (content, *, html=false))]
    fn replace(&self, content: &str, html: bool) -> PyResult<()> {
        self.with_el(|el| el.replace(content, parse_content_type(html)))
    }

    fn remove(&self) -> PyResult<()> {
        self.with_el(|el| el.remove())
    }

    fn remove_and_keep_content(&self) -> PyResult<()> {
        self.with_el(|el| el.remove_and_keep_content())
    }
}

struct VecSink(Vec<u8>);
impl ByteWrite for VecSink {
    fn write(&mut self, buf: &[u8]) -> Result<usize, IoError> {
        self.0.extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> Result<(), IoError> {
        Ok(())
    }
}

fn map_rw_err(err: RewriterError, stashed: &Mutex<Option<PyErr>>) -> PyErr {
    if let Ok(mut slot) = stashed.lock()
        && let Some(py_err) = slot.take()
    {
        return py_err;
    }
    match err {
        RewriterError::InvalidSelector(m) => SturySyntaxError::new_err(m),
        RewriterError::DepthExceeded | RewriterError::BufferExceeded => {
            SturyLimitError::new_err(err.to_string())
        }
        RewriterError::AlreadyEnded => SturyEditError::new_err("HtmlRewriter already ended"),
        other => SturyEditError::new_err(other.to_string()),
    }
}

#[derive(Clone)]
enum DeclarativeOp {
    SetTag(String),
    SetAttr(String, String),
    RemoveAttr(String),
    Before(String, ContentType),
    After(String, ContentType),
    Prepend(String, ContentType),
    Append(String, ContentType),
    SetInner(String, ContentType),
    Replace(String, ContentType),
    Remove,
    RemoveKeepContent,
}

fn apply_ops(el: &mut RewriterElement, ops: &[DeclarativeOp]) {
    for op in ops {
        match op {
            DeclarativeOp::SetTag(s) => el.set_tag_name(s),
            DeclarativeOp::SetAttr(k, v) => el.set_attribute(k, v),
            DeclarativeOp::RemoveAttr(k) => el.remove_attribute(k),
            DeclarativeOp::Before(s, c) => el.before(s, *c),
            DeclarativeOp::After(s, c) => el.after(s, *c),
            DeclarativeOp::Prepend(s, c) => el.prepend(s, *c),
            DeclarativeOp::Append(s, c) => el.append(s, *c),
            DeclarativeOp::SetInner(s, c) => el.set_inner_content(s, *c),
            DeclarativeOp::Replace(s, c) => el.replace(s, *c),
            DeclarativeOp::Remove => el.remove(),
            DeclarativeOp::RemoveKeepContent => el.remove_and_keep_content(),
        }
    }
}

fn parse_declarative_ops(spec: &Bound<'_, PyDict>) -> PyResult<Vec<DeclarativeOp>> {
    let mut ops = Vec::new();
    for (k_any, v) in spec.iter() {
        let key: String = k_any.extract()?;
        match key.as_str() {
            "set_tag" | "tag_name" => {
                let tag: String = v.extract()?;
                if tag.is_empty() {
                    return Err(PyValueError::new_err("tag name must not be empty"));
                }
                ops.push(DeclarativeOp::SetTag(tag));
            }
            "set_attrs" => {
                let d = v.cast::<PyDict>()?;
                for (ak, av) in d.iter() {
                    ops.push(DeclarativeOp::SetAttr(ak.extract()?, av.extract()?));
                }
            }
            "remove_attrs" => {
                let lst = v.cast::<PyList>()?;
                for ak in lst.iter() {
                    ops.push(DeclarativeOp::RemoveAttr(ak.extract()?));
                }
            }
            "remove" => {
                if v.extract::<bool>()? {
                    ops.push(DeclarativeOp::Remove);
                }
            }
            "remove_and_keep_content" => {
                if v.extract::<bool>()? {
                    ops.push(DeclarativeOp::RemoveKeepContent);
                }
            }
            "before" | "after" | "prepend" | "append" | "set_inner_content" | "replace" => {
                let (s, ct) = if let Ok(st) = v.extract::<String>() {
                    (st, ContentType::Text)
                } else if let Ok(d) = v.cast::<PyDict>() {
                    let text: String = d
                        .get_item("content")?
                        .ok_or_else(|| {
                            SturyInvalidOptionError::new_err(format!(
                                "'{key}' dict requires 'content'"
                            ))
                        })?
                        .extract()?;
                    let is_html = d
                        .get_item("html")?
                        .map(|h| h.extract::<bool>())
                        .transpose()?
                        .unwrap_or(false);
                    (text, parse_content_type(is_html))
                } else {
                    return Err(SturyInvalidOptionError::new_err(format!(
                        "'{key}' must be a str or {{'content': str, 'html': bool}}"
                    )));
                };
                ops.push(match key.as_str() {
                    "before" => DeclarativeOp::Before(s, ct),
                    "after" => DeclarativeOp::After(s, ct),
                    "prepend" => DeclarativeOp::Prepend(s, ct),
                    "append" => DeclarativeOp::Append(s, ct),
                    "set_inner_content" => DeclarativeOp::SetInner(s, ct),
                    _ => DeclarativeOp::Replace(s, ct),
                });
            }
            other => {
                return Err(SturyInvalidOptionError::new_err(format!(
                    "unknown declarative HTML rewrite op `{other}`"
                )));
            }
        }
    }
    Ok(ops)
}

struct RewriterState {
    rw: Option<CoreHtmlRewriter<'static, VecSink>>,
    has_callbacks: bool,
    stashed_err: Arc<Mutex<Option<PyErr>>>,
}

/// Streaming HTML5 rewriter supporting declarative rules (off-GIL) and TOCTOU-safe callbacks.
#[pyclass(frozen, module = "stury")]
pub struct HtmlRewriter {
    inner: Mutex<RewriterState>,
}

impl HtmlRewriter {
    fn try_lock_state(&self) -> PyResult<std::sync::MutexGuard<'_, RewriterState>> {
        self.inner.try_lock().map_err(|e| match e {
            std::sync::TryLockError::WouldBlock => {
                SturyEditError::new_err("HtmlRewriter cannot be used re-entrantly")
            }
            std::sync::TryLockError::Poisoned(_) => {
                SturyError::new_err("HtmlRewriter lock poisoned")
            }
        })
    }
}

#[pymethods]
impl HtmlRewriter {
    #[new]
    #[pyo3(signature = (*, max_depth=None, max_buffer_bytes=None))]
    fn new(max_depth: Option<usize>, max_buffer_bytes: Option<usize>) -> Self {
        let mut cfg = RewriterConfig::default();
        if let Some(d) = max_depth {
            cfg.max_depth = d;
        }
        if let Some(b) = max_buffer_bytes {
            cfg.max_buffer_bytes = b;
        }
        Self {
            inner: Mutex::new(RewriterState {
                rw: Some(CoreHtmlRewriter::new(cfg, VecSink(Vec::new()))),
                has_callbacks: false,
                stashed_err: Arc::new(Mutex::new(None)),
            }),
        }
    }

    fn on_element(&self, selector: &str, handler: &Bound<'_, PyAny>) -> PyResult<()> {
        let mut guard = self.try_lock_state()?;
        let stashed = Arc::clone(&guard.stashed_err);
        let rw = guard
            .rw
            .as_mut()
            .ok_or_else(|| SturyEditError::new_err("HtmlRewriter already ended"))?;
        if let Ok(spec) = handler.cast::<PyDict>() {
            let ops = parse_declarative_ops(spec)?;
            rw.on_element(selector, move |el| {
                apply_ops(el, &ops);
                Ok(())
            })
            .map_err(|e| map_rw_err(e, &stashed))?;
            return Ok(());
        }
        if !handler.is_callable() {
            return Err(SturyInvalidOptionError::new_err(
                "handler must be a callable or declarative rule dict",
            ));
        }
        let cb: Py<PyAny> = handler.clone().unbind();
        let stashed_cb = Arc::clone(&stashed);
        rw.on_element(selector, move |el| {
            let shared_ptr = Arc::new(Mutex::new(Some(ElementPtr(NonNull::from(el)))));
            let _scope = ElementScopeGuard(Arc::clone(&shared_ptr));
            let res = Python::attach(|py| -> PyResult<()> {
                let py_el = Py::new(
                    py,
                    HtmlElement {
                        ptr: Arc::clone(&shared_ptr),
                    },
                )?;
                cb.bind(py).call1((py_el,))?;
                Ok(())
            });
            match res {
                Ok(()) => Ok(()),
                Err(py_err) => {
                    if let Ok(mut slot) = stashed_cb.lock() {
                        *slot = Some(py_err);
                    }
                    Err(RewriterError::Handler(String::from(PY_ERR_SENTINEL)))
                }
            }
        })
        .map_err(|e| map_rw_err(e, &stashed))?;
        guard.has_callbacks = true;
        Ok(())
    }

    fn write(&self, py: Python<'_>, chunk: &Bound<'_, PyAny>) -> PyResult<()> {
        let input = extract_input_bytes(chunk)?;
        let slice = input.as_slice();
        let mut guard = self.try_lock_state()?;
        let has_cb = guard.has_callbacks;
        let stashed = Arc::clone(&guard.stashed_err);
        let rw = guard
            .rw
            .as_mut()
            .ok_or_else(|| SturyEditError::new_err("HtmlRewriter already ended"))?;
        if has_cb {
            // Execute with the Python thread attached so callbacks can re-enter cleanly,
            // while releasing only on pure declarative pipelines.
            rw.write(slice).map_err(|e| map_rw_err(e, &stashed))
        } else {
            py.detach(|| rw.write(slice))
                .map_err(|e| map_rw_err(e, &stashed))
        }
    }

    fn finish<'py>(&self, py: Python<'py>) -> PyResult<Bound<'py, PyBytes>> {
        let (rw, has_cb, stashed) = {
            let mut guard = self.try_lock_state()?;
            let rw = guard
                .rw
                .take()
                .ok_or_else(|| SturyEditError::new_err("HtmlRewriter already ended"))?;
            (rw, guard.has_callbacks, Arc::clone(&guard.stashed_err))
        };
        let sink = if has_cb {
            rw.end().map_err(|e| map_rw_err(e, &stashed))?
        } else {
            py.detach(|| rw.end())
                .map_err(|e| map_rw_err(e, &stashed))?
        };
        Ok(PyBytes::new(py, &sink.0))
    }
}

/// Rewrites an HTML document according to a mapping or sequence of `(selector, handler)` rules.
#[pyfunction]
#[pyo3(signature = (data, handlers, *, max_depth=None, max_buffer_bytes=None))]
pub fn rewrite_html<'py>(
    py: Python<'py>,
    data: &Bound<'py, PyAny>,
    handlers: &Bound<'py, PyAny>,
    max_depth: Option<usize>,
    max_buffer_bytes: Option<usize>,
) -> PyResult<Bound<'py, PyBytes>> {
    let rw = HtmlRewriter::new(max_depth, max_buffer_bytes);
    if let Ok(m) = handlers.cast::<PyMapping>() {
        for item in m.items()?.iter() {
            let (sel, h): (String, Bound<'_, PyAny>) = item.extract()?;
            rw.on_element(&sel, &h)?;
        }
    } else if let Ok(seq) = handlers.cast::<PySequence>() {
        for i in 0..seq.len()? {
            let (sel, h): (String, Bound<'_, PyAny>) = seq.get_item(i)?.extract()?;
            rw.on_element(&sel, &h)?;
        }
    } else {
        return Err(SturyInvalidOptionError::new_err(
            "handlers must be a Mapping[selector, handler] or Sequence[(selector, handler)]",
        ));
    }
    rw.write(py, data)?;
    rw.finish(py)
}
