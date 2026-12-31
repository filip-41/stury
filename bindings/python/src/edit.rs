//! Lossless byte-preserving CST edit session (`EditSession`, `open_edit`).

use std::sync::Mutex;

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::{PyBytes, PyDict, PySequence};
use stury::formats::sheet::parse_cell_edits_scalars;
use stury::ops::edit::{OwnedStep, parse_json_pointer, with_owned_pointer_retry};
use stury::{EditOptions, EditTarget, InsertSpec, Position};

use crate::convert::{extract_bytes, parse_format, py_to_scalar, py_to_value_spec, resolve_format};
use crate::db::{pymethods_with_ctx, with_locked_mut};
use crate::error::{SturyInvalidOptionError, stury_err, stury_err_detached};

fn parse_ptr(ptr: &str) -> PyResult<Vec<OwnedStep>> {
    parse_json_pointer(ptr).map_err(|_| {
        SturyInvalidOptionError::new_err(format!("invalid RFC 6901 JSON Pointer `{ptr}`"))
    })
}

fn edit_err(e: stury::EditError) -> PyErr {
    stury_err_detached(stury::Error::from(e))
}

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
    let session = py
        .detach(move || {
            let fmt = resolve_format(&bytes, fmt_opt.as_deref())?;
            Ok::<_, PyErr>(stury::edit(&bytes, fmt))
        })?
        .map_err(|e| stury_err(py, e))?;
    Ok(EditSession {
        inner: Mutex::new(Some(session)),
    })
}

pymethods_with_ctx!(closeable EditSession {
    #[pyo3(signature = (ptr, value, *, raw_json=false))]
    fn set(&self, py: Python<'_>, ptr: &str, value: &Bound<'_, PyAny>, raw_json: bool) -> PyResult<()> {
        let (owned, spec) = (parse_ptr(ptr)?, py_to_value_spec(value, raw_json)?);
        py.detach(move || {
            self.with_session(|s| {
                with_owned_pointer_retry(&owned, |steps| s.set(EditTarget::Path(steps), spec.clone()))
                    .map_err(edit_err)
            })
        })
    }

    fn delete(&self, py: Python<'_>, ptr: &str) -> PyResult<()> {
        let owned = parse_ptr(ptr)?;
        py.detach(move || {
            self.with_session(|s| {
                with_owned_pointer_retry(&owned, |steps| s.delete(EditTarget::Path(steps)))
                    .map_err(edit_err)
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
            parse_ptr(ptr)?,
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
                ) -> Result<(), stury::EditError> {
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
                    return ins_member(sess, &owned, pos, k, &spec_val).map_err(edit_err);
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
                            .map_err(|_| edit_err(err))
                    }
                    Err(err) => Err(edit_err(err)),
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
        let out = py
            .detach(move || {
                self.with_session(|sess| {
                    let opts = EditOptions { reflow, edit_anchors, verify, target_format, ..EditOptions::default() };
                    Ok(sess.commit(opts).map(|r| r.bytes).map_err(stury::Error::from))
                })
            })?
            .map_err(|e| stury_err(py, e))?;
        Ok(PyBytes::new(py, &out))
    }
});

/// Surgically patches cells in an OOXML (`.xlsx`/`.xlsm`) or ODS (`.ods`) workbook.
///
/// Each item in `edits` is a dict with optional `"sheet"` (name or 0-based index, default `0`),
/// either `"cell"` (A1 reference like `"B2"`) or `"row"` + `"col"` (0-based ints), and one of
/// `"value"` (`None`, `bool`, `int`, `float`, `str`), `"formula"` (`str`), or `"clear": True`.
#[pyfunction]
#[pyo3(signature = (data, edits, *, recalculate=true))]
pub fn patch_workbook<'py>(
    py: Python<'py>,
    data: &Bound<'_, PyAny>,
    edits: &Bound<'_, PySequence>,
    recalculate: bool,
) -> PyResult<Bound<'py, PyBytes>> {
    let bytes = extract_bytes(data)?;
    let mut items = Vec::with_capacity(edits.len().unwrap_or(0));
    for item in edits.try_iter()? {
        let item = item?;
        let d = item
            .cast::<PyDict>()
            .map_err(|_| PyValueError::new_err("each edit must be a dict"))?;
        items.push(py_to_scalar(d.as_any()).map_err(|e| PyValueError::new_err(e.to_string()))?);
    }
    let parsed = parse_cell_edits_scalars(items).map_err(PyValueError::new_err)?;
    let out = py.detach(move || {
        let opts = stury::SheetPatchOptions {
            recalculate,
            ..Default::default()
        };
        stury::patch_workbook(&bytes, &parsed, &opts)
            .map_err(|e| crate::error::SturySyntaxError::new_err(e.to_string()))
    })?;
    Ok(PyBytes::new(py, &out))
}
