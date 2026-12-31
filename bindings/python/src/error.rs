//! Python exception hierarchy and Rust-to-PyErr conversions.

use pyo3::create_exception;
use pyo3::exceptions::PyException;
use pyo3::prelude::*;
use pyo3::sync::PyOnceLock;
use pyo3::types::{PyDict, PyList, PyType};
use stury::ErrorKind;
use stury::engine::EngineError;
use stury::ops::query::QueryError;
use stury::ops::store::{DbError, TxError};
use stury_c::arrow::ArrowFfiError;

create_exception!(
    stury,
    SturyError,
    PyException,
    "Base exception for all stury errors."
);
create_exception!(
    stury,
    SturySyntaxError,
    SturyError,
    "Input syntax or structural parse error."
);
create_exception!(
    stury,
    SturyQueryError,
    SturyError,
    "Query compilation or execution error."
);
create_exception!(
    stury,
    SturySchemaError,
    SturyError,
    "Schema compilation or validation error."
);
create_exception!(
    stury,
    SturyIoError,
    SturyError,
    "Underlying I/O or filesystem error."
);
create_exception!(
    stury,
    SturyUnsupportedError,
    SturyError,
    "Unsupported format, feature, or operation."
);
create_exception!(
    stury,
    SturyInvalidOptionError,
    SturyError,
    "Invalid or incompatible option."
);
create_exception!(
    stury,
    SturyTypeError,
    SturyError,
    "Value or column type mismatch."
);
create_exception!(
    stury,
    SturyLimitError,
    SturyError,
    "Depth, node count, memory budget, or size limit exceeded."
);
create_exception!(
    stury,
    SturyCancelledError,
    SturyError,
    "Operation cancelled cooperatively."
);
create_exception!(
    stury,
    SturyDiffError,
    SturyError,
    "Semantic diff, patch, or merge error."
);
create_exception!(
    stury,
    SturyEditError,
    SturyError,
    "Lossless CST edit error."
);
create_exception!(
    stury,
    SturyStorageError,
    SturyError,
    "Embedded .dbsty/ storage or catalog error."
);
create_exception!(
    stury,
    SturyBusyError,
    SturyStorageError,
    "Exclusive .dbsty/ write transaction is already active."
);
create_exception!(
    stury,
    SturyConflictError,
    SturyStorageError,
    "Optimistic .dbsty/ transaction write conflict."
);

static VALIDATION_ERROR_CLS: PyOnceLock<Py<PyType>> = PyOnceLock::new();

/// Registers all stury exception types on the Python module.
pub fn register(m: &Bound<'_, PyModule>) -> PyResult<()> {
    let py = m.py();
    m.add("SturyError", py.get_type::<SturyError>())?;
    m.add("SturySyntaxError", py.get_type::<SturySyntaxError>())?;
    m.add("SturyQueryError", py.get_type::<SturyQueryError>())?;
    m.add("SturySchemaError", py.get_type::<SturySchemaError>())?;
    m.add("SturyIoError", py.get_type::<SturyIoError>())?;
    m.add(
        "SturyUnsupportedError",
        py.get_type::<SturyUnsupportedError>(),
    )?;
    m.add(
        "SturyInvalidOptionError",
        py.get_type::<SturyInvalidOptionError>(),
    )?;
    m.add("SturyTypeError", py.get_type::<SturyTypeError>())?;
    m.add("SturyLimitError", py.get_type::<SturyLimitError>())?;
    m.add("SturyCancelledError", py.get_type::<SturyCancelledError>())?;
    m.add("SturyDiffError", py.get_type::<SturyDiffError>())?;
    m.add("SturyEditError", py.get_type::<SturyEditError>())?;
    m.add("SturyStorageError", py.get_type::<SturyStorageError>())?;
    m.add("SturyBusyError", py.get_type::<SturyBusyError>())?;
    m.add("SturyConflictError", py.get_type::<SturyConflictError>())?;
    Ok(())
}

/// Builds a Python `SturyValidationError(message, errors)` instance (cached in `PyOnceLock`),
/// falling back to `SturySchemaError` if `_errors.py` cannot be imported.
pub fn validation_err(py: Python<'_>, msg: String, findings: &[(String, String, String)]) -> PyErr {
    let cls_res = VALIDATION_ERROR_CLS.get_or_try_init(py, || -> PyResult<Py<PyType>> {
        let mod_obj = py.import("stury._errors")?;
        let cls = mod_obj.getattr("SturyValidationError")?;
        Ok(cls.cast::<PyType>()?.clone().unbind())
    });
    let Ok(cls) = cls_res else {
        return SturySchemaError::new_err(msg);
    };
    let list = PyList::empty(py);
    for (path, schema_path, m) in findings {
        let d = PyDict::new(py);
        let _ = d.set_item("path", path.as_str());
        let _ = d.set_item("schema_path", schema_path.as_str());
        let _ = d.set_item("message", m.as_str());
        let _ = list.append(d);
    }
    match cls.bind(py).call1((msg.as_str(), list)) {
        Ok(exc) => PyErr::from_value(exc),
        Err(_) => SturySchemaError::new_err(msg),
    }
}

/// Attaches optional `.kind`, `.format`, and `.offset` attributes to a constructed `PyErr`.
fn attach_meta(
    py: Python<'_>,
    err: PyErr,
    kind: &str,
    fmt: Option<&str>,
    offset: Option<u64>,
) -> PyErr {
    let val = err.value(py);
    let _ = val.setattr("kind", kind);
    let _ = val.setattr("format", fmt);
    let _ = val.setattr("offset", offset);
    err
}

/// Maps a unified [`stury::Error`] into the appropriate Python exception subclass.
pub fn stury_err(py: Python<'_>, err: stury::Error) -> PyErr {
    let msg = err.to_string();
    let kind = err.kind();
    let py_err = match kind {
        ErrorKind::Syntax => SturySyntaxError::new_err(msg),
        ErrorKind::Query => SturyQueryError::new_err(msg),
        ErrorKind::Schema => SturySchemaError::new_err(msg),
        ErrorKind::Io => SturyIoError::new_err(msg),
        ErrorKind::UnsupportedFormat | ErrorKind::UnsupportedFeature => {
            SturyUnsupportedError::new_err(msg)
        }
        ErrorKind::InvalidOption => SturyInvalidOptionError::new_err(msg),
        ErrorKind::TypeMismatch => SturyTypeError::new_err(msg),
        ErrorKind::LimitExceeded => SturyLimitError::new_err(msg),
        ErrorKind::Cancelled => SturyCancelledError::new_err(msg),
        ErrorKind::Diff => SturyDiffError::new_err(msg),
        ErrorKind::Edit => SturyEditError::new_err(msg),
        ErrorKind::Storage => SturyStorageError::new_err(msg),
        _ => SturyError::new_err(msg),
    };
    let fmt_name = err.format().map(|f| f.name());
    let off = err.offset();
    attach_meta(py, py_err, &format!("{kind:?}"), fmt_name, off)
}

/// Maps a unified [`stury::Error`] into the appropriate Python exception subclass without
/// requiring a `Python<'_>` token (safe inside `py.detach`).
pub fn stury_err_detached(err: stury::Error) -> PyErr {
    let msg = err.to_string();
    match err.kind() {
        ErrorKind::Syntax => SturySyntaxError::new_err(msg),
        ErrorKind::Query => SturyQueryError::new_err(msg),
        ErrorKind::Schema => SturySchemaError::new_err(msg),
        ErrorKind::Io => SturyIoError::new_err(msg),
        ErrorKind::UnsupportedFormat | ErrorKind::UnsupportedFeature => {
            SturyUnsupportedError::new_err(msg)
        }
        ErrorKind::InvalidOption => SturyInvalidOptionError::new_err(msg),
        ErrorKind::TypeMismatch => SturyTypeError::new_err(msg),
        ErrorKind::LimitExceeded => SturyLimitError::new_err(msg),
        ErrorKind::Cancelled => SturyCancelledError::new_err(msg),
        ErrorKind::Diff => SturyDiffError::new_err(msg),
        ErrorKind::Edit => SturyEditError::new_err(msg),
        ErrorKind::Storage => SturyStorageError::new_err(msg),
        _ => SturyError::new_err(msg),
    }
}

/// Maps an [`EngineError`] into the matching Python exception subclass.
pub fn engine_err(err: EngineError) -> PyErr {
    match err {
        EngineError::Source(src) => stury_err_detached(stury::Error::from(src)),
        EngineError::OutOfMemory => SturyLimitError::new_err(err.to_string()),
        EngineError::Cancelled => SturyCancelledError::new_err(err.to_string()),
        EngineError::Io(_) => SturyIoError::new_err(err.to_string()),
        EngineError::TypeMismatch(_) => SturyTypeError::new_err(err.to_string()),
        other => SturyQueryError::new_err(other.to_string()),
    }
}

/// Maps a [`QueryError`] into the matching Python exception subclass.
pub fn query_err(err: QueryError) -> PyErr {
    match err {
        QueryError::Engine(e) => engine_err(e),
        other => SturyQueryError::new_err(other.to_string()),
    }
}

/// Maps a `.dbsty/` [`DbError`] into a Python exception.
pub fn db_err(err: DbError) -> PyErr {
    let msg = err.to_string();
    match err {
        DbError::Locked => SturyBusyError::new_err(msg),
        DbError::Io(_) | DbError::IoPoisoned => SturyIoError::new_err(msg),
        DbError::InvalidArgument(_) => SturyInvalidOptionError::new_err(msg),
        DbError::SchemaMismatch(_) => SturyTypeError::new_err(msg),
        DbError::OutOfMemory => SturyLimitError::new_err(msg),
        DbError::Cancelled => SturyCancelledError::new_err(msg),
        _ => SturyStorageError::new_err(msg),
    }
}

/// Maps a `.dbsty/` [`TxError`] into a Python exception (`TxError::Busy` -> [`SturyBusyError`],
/// `TxError::WriteConflict` -> [`SturyConflictError`]).
pub fn tx_err(err: TxError) -> PyErr {
    match err {
        TxError::Busy => SturyBusyError::new_err("exclusive write transaction already active"),
        TxError::WriteConflict => SturyConflictError::new_err("transaction write conflict"),
        TxError::IoPoisoned => SturyIoError::new_err("database engine is I/O poisoned"),
        TxError::Db(d) => db_err(d),
        other => SturyStorageError::new_err(other.to_string()),
    }
}

/// Maps an [`ArrowFfiError`] from `stury-c` into a Python exception.
pub fn arrow_err(err: ArrowFfiError) -> PyErr {
    let msg = err.to_string();
    match err {
        ArrowFfiError::Runtime(_) => SturyQueryError::new_err(msg),
        ArrowFfiError::Unsupported(_) => SturyUnsupportedError::new_err(msg),
        ArrowFfiError::InvalidArgument(_) => SturyInvalidOptionError::new_err(msg),
    }
}
