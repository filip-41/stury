//! Lossless byte-preserving CST edit session (`EditSession`, `open_edit`).

use std::sync::Mutex;

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::{PyBytes, PyDict, PySequence};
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
    use stury::{CellCoord, CellEdit, CellValue, SheetPatchOptions, SheetTarget};
    let bytes = extract_bytes(data)?;
    let mut parsed = Vec::with_capacity(edits.len().unwrap_or(0));
    for item in edits.try_iter()? {
        let item = item?;
        let d = item
            .cast::<PyDict>()
            .map_err(|_| PyValueError::new_err("each edit must be a dict"))?;
        let sheet = match d.get_item("sheet")? {
            None => SheetTarget::Index(0),
            Some(v) => {
                if v.is_instance_of::<pyo3::types::PyBool>() {
                    return Err(PyValueError::new_err(
                        "'sheet' must be a str or non-negative int (not bool)",
                    ));
                } else if let Ok(s) = v.extract::<String>() {
                    SheetTarget::Name(s)
                } else if let Ok(i) = v.extract::<usize>() {
                    SheetTarget::Index(i)
                } else {
                    return Err(PyValueError::new_err(
                        "'sheet' must be a str or non-negative int",
                    ));
                }
            }
        };
        let cell_opt = d.get_item("cell")?;
        let row_opt = d.get_item("row")?;
        let col_opt = d.get_item("col")?;
        let coord = match (cell_opt, row_opt, col_opt) {
            (Some(c), None, None) => {
                let a1: String = c.extract()?;
                stury::parse_a1(&a1)
                    .ok_or_else(|| PyValueError::new_err(format!("invalid A1 cell ref '{a1}'")))?
            }
            (None, Some(r), Some(c)) => {
                if r.is_instance_of::<pyo3::types::PyBool>()
                    || c.is_instance_of::<pyo3::types::PyBool>()
                {
                    return Err(PyValueError::new_err(
                        "'row' and 'col' must be non-negative ints (not bool)",
                    ));
                }
                CellCoord {
                    row: r.extract()?,
                    col: c.extract()?,
                }
            }
            (Some(_), _, _) => {
                return Err(PyValueError::new_err(
                    "sheet edit cannot specify both 'cell' and 'row'/'col'",
                ));
            }
            _ => {
                return Err(PyValueError::new_err(
                    "sheet edit requires 'cell' or both 'row' and 'col'",
                ));
            }
        };
        let clear = match d.get_item("clear")? {
            None => false,
            Some(cl) => {
                if !cl.is_instance_of::<pyo3::types::PyBool>() {
                    return Err(PyValueError::new_err("'clear' must be a bool"));
                }
                cl.extract::<bool>()?
            }
        };
        let formula_opt = d.get_item("formula")?;
        let value_opt = d.get_item("value")?;
        let action_count = usize::from(clear)
            + usize::from(formula_opt.is_some())
            + usize::from(value_opt.is_some());
        if action_count != 1 {
            return Err(PyValueError::new_err(
                "sheet edit requires exactly one of 'value', 'formula', or 'clear': True",
            ));
        }
        if clear {
            parsed.push(CellEdit::ClearCell { sheet, coord });
        } else if let Some(f) = formula_opt {
            parsed.push(CellEdit::SetFormula {
                sheet,
                coord,
                formula: f.extract()?,
            });
        } else if let Some(v) = value_opt {
            let cv = if v.is_none() {
                CellValue::Empty
            } else if v.is_instance_of::<pyo3::types::PyBool>() {
                CellValue::Bool(v.extract::<bool>()?)
            } else if v.is_instance_of::<pyo3::types::PyInt>() {
                let i = v
                    .extract::<i64>()
                    .map_err(|_| PyValueError::new_err("integer cell value out of i64 range"))?;
                CellValue::Int(i)
            } else if let Ok(f) = v.extract::<f64>() {
                if !f.is_finite() {
                    return Err(PyValueError::new_err("float cell value must be finite"));
                }
                CellValue::Float(f)
            } else if let Ok(s) = v.extract::<String>() {
                CellValue::Str(s)
            } else {
                return Err(PyValueError::new_err(
                    "cell value must be None, bool, int, float, or str",
                ));
            };
            parsed.push(CellEdit::SetValue {
                sheet,
                coord,
                value: cv,
            });
        }
    }
    let out = py.detach(move || {
        let opts = SheetPatchOptions {
            recalculate,
            ..Default::default()
        };
        stury::patch_workbook(&bytes, &parsed, &opts)
            .map_err(|e| crate::error::SturySyntaxError::new_err(e.to_string()))
    })?;
    Ok(PyBytes::new(py, &out))
}
