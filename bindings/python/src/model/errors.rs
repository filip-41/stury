//! Structured validation error collector emitting Pydantic-compatible `{loc, type, msg, input}`
//! dicts inside `stury._errors.SturyValidationError`.

use std::borrow::Cow;

use pyo3::prelude::*;
use pyo3::sync::PyOnceLock;
use pyo3::types::{PyDict, PyList, PyTuple, PyType};

use crate::error::SturySchemaError;

/// Maximum number of errors retained per validation pass to bound memory on pathological inputs.
pub const MAX_ERRORS: usize = 100;

/// Maximum UTF-8 byte length kept for each error's `input` preview string.
const MAX_INPUT_PREVIEW_BYTES: usize = 128;

static MODEL_VALIDATION_ERROR_CLS: PyOnceLock<Py<PyType>> = PyOnceLock::new();

/// One segment in a validation error location path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocSegment {
    Field(String),
    Index(usize),
}

/// A single structured validation error entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelErrorEntry {
    pub loc: Vec<LocSegment>,
    pub err_type: Cow<'static, str>,
    pub msg: String,
    pub input: String,
}

/// Truncates `s` on a valid UTF-8 character boundary to at most `MAX_INPUT_PREVIEW_BYTES`.
pub fn truncate_preview(s: &str) -> String {
    if s.len() <= MAX_INPUT_PREVIEW_BYTES {
        return s.to_owned();
    }
    let mut end = MAX_INPUT_PREVIEW_BYTES;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    let mut out = String::with_capacity(end + 3);
    out.push_str(&s[..end]);
    out.push_str("...");
    out
}

/// Formats a Python object into a bounded preview string without propagating exceptions.
pub fn py_preview(obj: &Bound<'_, PyAny>) -> String {
    match obj.repr() {
        Ok(r) => match r.to_cow() {
            Ok(s) => truncate_preview(&s),
            Err(_) => String::from("<unprintable>"),
        },
        Err(_) => String::from("<unprintable>"),
    }
}

/// Formats a slice of [`LocSegment`]s into a human-readable dotted path.
pub fn format_loc(loc: &[LocSegment]) -> String {
    if loc.is_empty() {
        return String::from("$");
    }
    let mut out = String::new();
    for seg in loc {
        match seg {
            LocSegment::Field(name) => {
                if !out.is_empty() {
                    out.push('.');
                }
                out.push_str(name);
            }
            LocSegment::Index(idx) => {
                out.push('[');
                out.push_str(&idx.to_string());
                out.push(']');
            }
        }
    }
    out
}

/// Accumulates structured validation errors alongside a mutable location stack.
#[derive(Debug, Default)]
pub struct ErrorCollector {
    loc: Vec<LocSegment>,
    errors: Vec<ModelErrorEntry>,
    total_count: usize,
}

impl ErrorCollector {
    #[inline]
    pub fn new() -> Self {
        Self::default()
    }

    #[inline]
    pub fn push_field(&mut self, name: &str) {
        self.loc.push(LocSegment::Field(name.to_owned()));
    }

    #[inline]
    pub fn push_index(&mut self, idx: usize) {
        self.loc.push(LocSegment::Index(idx));
    }

    #[inline]
    pub fn pop(&mut self) {
        self.loc.pop();
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.total_count == 0
    }

    #[inline]
    pub fn error_count(&self) -> usize {
        self.total_count
    }

    pub fn push(&mut self, err_type: &'static str, msg: impl Into<String>, input: &str) {
        self.total_count += 1;
        if self.errors.len() < MAX_ERRORS {
            self.errors.push(ModelErrorEntry {
                loc: self.loc.clone(),
                err_type: Cow::Borrowed(err_type),
                msg: msg.into(),
                input: truncate_preview(input),
            });
        }
    }

    pub fn push_at(
        &mut self,
        loc: Vec<LocSegment>,
        err_type: &'static str,
        msg: impl Into<String>,
        input: &str,
    ) {
        self.total_count += 1;
        if self.errors.len() < MAX_ERRORS {
            self.errors.push(ModelErrorEntry {
                loc,
                err_type: Cow::Borrowed(err_type),
                msg: msg.into(),
                input: truncate_preview(input),
            });
        }
    }

    pub fn push_owned_at(
        &mut self,
        loc: Vec<LocSegment>,
        err_type: impl Into<Cow<'static, str>>,
        msg: impl Into<String>,
        input: &str,
    ) {
        self.total_count += 1;
        if self.errors.len() < MAX_ERRORS {
            self.errors.push(ModelErrorEntry {
                loc,
                err_type: err_type.into(),
                msg: msg.into(),
                input: truncate_preview(input),
            });
        }
    }

    pub fn extend_from(&mut self, other: ErrorCollector) {
        self.total_count += other.total_count;
        for entry in other.errors {
            if self.errors.len() >= MAX_ERRORS {
                break;
            }
            self.errors.push(entry);
        }
    }

    pub fn extend_prefixed(&mut self, other: ErrorCollector) {
        self.total_count += other.total_count;
        for mut entry in other.errors {
            if self.errors.len() >= MAX_ERRORS {
                break;
            }
            let mut full = self.loc.clone();
            full.append(&mut entry.loc);
            entry.loc = full;
            self.errors.push(entry);
        }
    }

    /// Converts collected errors into a Python `SturyValidationError` exception.
    pub fn into_py_err(self, py: Python<'_>, model_name: &str) -> PyErr {
        let count = self.total_count;
        let noun = if count == 1 { "error" } else { "errors" };
        let mut summary = format!("{count} validation {noun} for {model_name}");
        for entry in self.errors.iter().take(5) {
            summary.push_str("\n  ");
            summary.push_str(&format_loc(&entry.loc));
            summary.push_str(": ");
            summary.push_str(&entry.msg);
            summary.push_str(" [type=");
            summary.push_str(&entry.err_type);
            summary.push(']');
        }
        if count > 5 {
            summary.push_str(&format!("\n  ... and {} more", count - 5));
        }

        let cls_res = MODEL_VALIDATION_ERROR_CLS.get_or_try_init(py, || -> PyResult<Py<PyType>> {
            let mod_obj = py.import("stury._errors")?;
            let cls = mod_obj.getattr("SturyValidationError")?;
            Ok(cls.cast::<PyType>()?.clone().unbind())
        });
        let Ok(cls) = cls_res else {
            return SturySchemaError::new_err(summary);
        };
        let list = PyList::empty(py);
        for entry in &self.errors {
            let d = PyDict::new(py);
            let mut loc_items: Vec<Py<PyAny>> = Vec::with_capacity(entry.loc.len());
            for seg in &entry.loc {
                match seg {
                    LocSegment::Field(s) => {
                        let Ok(obj) = s.as_str().into_pyobject(py);
                        loc_items.push(obj.into_any().unbind());
                    }
                    LocSegment::Index(i) => {
                        let Ok(obj) = i.into_pyobject(py);
                        loc_items.push(obj.into_any().unbind());
                    }
                }
            }
            if let Ok(loc_tup) = PyTuple::new(py, &loc_items) {
                let _ = d.set_item("loc", loc_tup);
            }
            let _ = d.set_item("type", entry.err_type.as_ref());
            let _ = d.set_item("msg", entry.msg.as_str());
            let _ = d.set_item("input", entry.input.as_str());
            let _ = list.append(d);
        }
        match cls.bind(py).call1((summary.as_str(), list, count)) {
            Ok(exc) => PyErr::from_value(exc),
            Err(_) => SturySchemaError::new_err(summary),
        }
    }
}
