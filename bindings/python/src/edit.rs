//! Lossless byte-preserving CST edit session (`EditSession`, `open_edit`).

use std::sync::Mutex;

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::PyBytes;
use stury::{EditOptions, EditTarget, InsertSpec, Position};
use stury_c::edit::{OwnedStep, parse_json_pointer, with_owned_pointer_retry};

use crate::convert::{extract_bytes, parse_format, py_to_value_spec, resolve_format};
use crate::db::{pymethods_with_ctx, with_locked_mut};
use crate::error::{ffi_err, stury_err};

/// Thread-safe lossless CST edit session preserving comments, formatting, and untouched bytes.
#[pyclass(frozen, module = "stury")]
pub struct EditSession {
    inner: Mutex<Option<stury::EditSession>>,
}

impl EditSession {
    fn with_session<T>(
        &self,
        f: impl FnOnce(&mut stury::EditSession) -> PyResult<T>,
    ) -> PyResult<T> {
        with_locked_mut(
            &self.inner,
            "EditSession lock poisoned",
            "EditSession is closed",
            f,
        )
    }
}

/// Opens a lossless byte-preserving CST edit session over `data`.
#[pyfunction]
#[pyo3(signature = (data, format=None))]
pub fn open_edit(
    py: Python<'_>,
    data: &Bound<'_, PyAny>,
    format: Option<&str>,
) -> PyResult<EditSession> {
    let (bytes, fmt_opt) = (extract_bytes(data)?, format.map(str::to_owned));
    let session = py.detach(move || {
        stury::edit(&bytes, resolve_format(&bytes, fmt_opt.as_deref())?).map_err(stury_err)
    })?;
    Ok(EditSession {
        inner: Mutex::new(Some(session)),
    })
}

pymethods_with_ctx!(closeable EditSession {
    #[pyo3(signature = (ptr, value, *, raw_json=false))]
    fn set(&self, py: Python<'_>, ptr: &str, value: &Bound<'_, PyAny>, raw_json: bool) -> PyResult<()> {
        let (owned, spec) = (parse_json_pointer(ptr).map_err(ffi_err)?, py_to_value_spec(value, raw_json)?);
        py.detach(move || {
            self.with_session(|s| {
                with_owned_pointer_retry(&owned, |steps| s.set(EditTarget::Path(steps), spec.clone()))
                    .map_err(ffi_err)
            })
        })
    }

    fn delete(&self, py: Python<'_>, ptr: &str) -> PyResult<()> {
        let owned = parse_json_pointer(ptr).map_err(ffi_err)?;
        py.detach(move || {
            self.with_session(|s| {
                with_owned_pointer_retry(&owned, |steps| s.delete(EditTarget::Path(steps)))
                    .map_err(ffi_err)
            })
        })
    }

    #[pyo3(signature = (ptr, value, *, key=None, index=None, raw_json=false))]
    fn insert(
        &self,
        py: Python<'_>,
        ptr: &str,
        value: &Bound<'_, PyAny>,
        key: Option<&str>,
        index: Option<i64>,
        raw_json: bool,
    ) -> PyResult<()> {
        let pos = match index {
            None | Some(-1) => Position::Last,
            Some(0) => Position::First,
            Some(i) if i > 0 => Position::At(i as usize),
            Some(i) => return Err(PyValueError::new_err(format!("insert index must be >= -1, got {i}"))),
        };
        let (owned, spec_val, key_owned) = (
            parse_json_pointer(ptr).map_err(ffi_err)?,
            py_to_value_spec(value, raw_json)?,
            key.map(str::to_owned),
        );
        py.detach(move || {
            self.with_session(|sess| {
                fn ins_member(
                    sess: &mut stury::EditSession,
                    path: &[OwnedStep],
                    pos: Position,
                    k: String,
                    spec_val: &stury::ValueSpec,
                ) -> Result<(), stury_c::error::FfiError> {
                    with_owned_pointer_retry(path, |steps| {
                        sess.insert(
                            EditTarget::Path(steps),
                            pos,
                            InsertSpec::Member {
                                key: k.clone(),
                                value: spec_val.clone(),
                            },
                        )
                    })
                    .map(|_| ())
                }
                if let Some(k) = key_owned {
                    return ins_member(sess, &owned, pos, k, &spec_val).map_err(ffi_err);
                }
                match with_owned_pointer_retry(&owned, |steps| {
                    sess.insert(
                        EditTarget::Path(steps),
                        pos,
                        InsertSpec::Item(spec_val.clone()),
                    )
                }) {
                    Ok(_) => Ok(()),
                    Err(err) if index.is_none() && !owned.is_empty() => {
                        let (parent, last) = owned.split_at(owned.len() - 1);
                        let k = match &last[0] {
                            OwnedStep::Key(k) => k.clone(),
                            OwnedStep::Index(i) => i.to_string(),
                        };
                        ins_member(sess, parent, Position::Last, k, &spec_val)
                            .map_err(|_| ffi_err(err))
                    }
                    Err(err) => Err(ffi_err(err)),
                }
            })
        })
    }

    #[pyo3(signature = (target_format=None, *, reflow=false, edit_anchors=false, verify=false))]
    fn commit<'py>(
        &self,
        py: Python<'py>,
        target_format: Option<&str>,
        reflow: bool,
        edit_anchors: bool,
        verify: bool,
    ) -> PyResult<Bound<'py, PyBytes>> {
        let target_format = target_format.map(parse_format).transpose()?;
        let out = py.detach(move || {
            self.with_session(|sess| {
                let opts = EditOptions { reflow, edit_anchors, verify, target_format, ..EditOptions::default() };
                Ok(sess.commit(opts).map_err(|e| stury_err(stury::Error::from(e)))?.bytes)
            })
        })?;
        Ok(PyBytes::new(py, &out))
    }
});
