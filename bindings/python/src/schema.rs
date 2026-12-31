//! Unified Schema Engine bindings (`Schema`, `ValidationResult`, `compile_schema`, `infer_schema`).

use std::sync::Arc;

use pyo3::prelude::*;
use pyo3::types::{PyDict, PyList};
use stury::formats::dispatch::ReadOptions;
use stury::host::CancelToken;
use stury::ops::schema::driver::{infer_bytes, validate_bytes};
use stury::ops::schema::{
    CodegenOptions, CodegenTarget, EmptyResolver, InferOptions, SchemaDialect, SchemaDoc,
    SchemaLoadOptions, ValidateOptions, ValidateScratch, codegen_emit, load_schema,
    sniff_schema_dialect,
};

use crate::convert::{extract_bytes, resolve_format, run_detach_or_cancellable};
use crate::error::{
    SturyCancelledError, SturyError, stury_err, stury_err_detached, validation_err,
};

type Finding = (String, String, String);

/// Result of `Schema.check(data)` (truthy when valid; inspects `.valid` and `.errors`).
#[pyclass(frozen, module = "stury")]
pub struct ValidationResult {
    #[pyo3(get)]
    pub valid: bool,
    findings: Vec<Finding>,
}

#[pymethods]
impl ValidationResult {
    #[getter]
    fn errors(&self, py: Python<'_>) -> PyResult<Py<PyAny>> {
        let out = PyList::empty(py);
        for (path, schema_path, msg) in &self.findings {
            let d = PyDict::new(py);
            d.set_item("path", path.as_str())?;
            d.set_item("schema_path", schema_path.as_str())?;
            d.set_item("message", msg.as_str())?;
            out.append(d)?;
        }
        Ok(out.into_any().unbind())
    }
    fn __bool__(&self) -> bool {
        self.valid
    }
    fn __repr__(&self) -> String {
        format!(
            "ValidationResult(valid={}, errors={})",
            self.valid,
            self.findings.len()
        )
    }
}

/// Immutable compiled schema (JSON Schema, SQL DDL, XSD 1.0, or XML DTD), thread-safe.
#[pyclass(frozen, module = "stury")]
pub struct Schema {
    doc: Arc<SchemaDoc>,
}

fn resolve_dialect(src: &[u8], format: Option<&str>) -> PyResult<SchemaDialect> {
    let Some(name) = format else {
        return Ok(sniff_schema_dialect(src, None));
    };
    SchemaDialect::from_name(name)
        .or_else(|| match name.trim().to_ascii_lowercase().as_str() {
            "sqlddl" => Some(SchemaDialect::SqlDdl),
            "xml" => Some(SchemaDialect::Xsd10),
            _ => None,
        })
        .ok_or_else(|| SturyError::new_err(format!("unknown schema dialect `{name}`")))
}

/// Compiles a schema source (`json` / JSON Schema, `ddl` / SQL DDL, `xsd` / XML Schema, or `dtd`).
#[pyfunction]
#[pyo3(signature = (src, format=None))]
pub fn compile_schema(
    py: Python<'_>,
    src: &Bound<'_, PyAny>,
    format: Option<&str>,
) -> PyResult<Schema> {
    let (bytes, fmt_opt) = (extract_bytes(src)?, format.map(str::to_owned));
    let doc = py
        .detach(move || {
            let d = resolve_dialect(&bytes, fmt_opt.as_deref())?;
            Ok::<_, PyErr>(
                load_schema(&bytes, d, &SchemaLoadOptions::default(), &EmptyResolver)
                    .map_err(stury::Error::from),
            )
        })?
        .map_err(|e| stury_err(py, e))?;
    Ok(Schema { doc: Arc::new(doc) })
}

#[pymethods]
impl Schema {
    #[pyo3(signature = (data, format=None, *, raise_on_error=false))]
    fn check(
        &self,
        py: Python<'_>,
        data: &Bound<'_, PyAny>,
        format: Option<&str>,
        raise_on_error: bool,
    ) -> PyResult<ValidationResult> {
        let (bytes, fmt_opt, doc) = (
            extract_bytes(data)?,
            format.map(str::to_owned),
            Arc::clone(&self.doc),
        );
        let (valid, findings) = run_detach_or_cancellable(py, bytes.len(), move |cancel| {
            let fmt = resolve_format(&bytes, fmt_opt.as_deref())?;
            let mut scratch = ValidateScratch::default();
            let rep = validate_bytes(
                &doc,
                &bytes,
                fmt,
                &ValidateOptions::default(),
                &ReadOptions::default(),
                &mut scratch,
                Some(&*cancel),
            );
            if rep.cancelled {
                return Err(SturyCancelledError::new_err("operation cancelled"));
            }
            let findings: Vec<_> = rep
                .result
                .findings
                .into_iter()
                .zip(rep.details)
                .map(|(f, d)| (d.instance_path, d.schema_path, f.message))
                .collect();
            Ok((rep.valid, findings))
        })?;
        if !valid && raise_on_error {
            let msg = findings.first().map_or_else(
                || String::from("schema validation failed"),
                |(_, _, m)| m.clone(),
            );
            return Err(validation_err(py, msg, &findings));
        }
        Ok(ValidationResult { valid, findings })
    }
}

/// Infers a JSON Schema Draft 2020-12 string from `data`.
#[pyfunction]
#[pyo3(signature = (data, format=None))]
pub fn infer_schema(
    py: Python<'_>,
    data: &Bound<'_, PyAny>,
    format: Option<&str>,
) -> PyResult<String> {
    let (bytes, fmt_opt) = (extract_bytes(data)?, format.map(str::to_owned));
    run_detach_or_cancellable(py, bytes.len(), move |cancel| {
        let fmt = resolve_format(&bytes, fmt_opt.as_deref())?;
        let doc = infer_bytes(
            &bytes,
            fmt,
            InferOptions::default(),
            &ReadOptions::default(),
            Some(&*cancel),
        )
        .map_err(|e| {
            if cancel.is_cancelled() {
                SturyCancelledError::new_err("operation cancelled")
            } else {
                stury_err_detached(stury::Error::from(e))
            }
        })?;
        codegen_emit(
            &doc,
            CodegenTarget::JsonSchema202012,
            &CodegenOptions::default(),
        )
        .map_err(|e| stury_err_detached(stury::Error::from(e)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_dialect_autodetects_xml_dtd_after_prolog_and_comments() {
        let cases: &[(&[u8], SchemaDialect)] = &[
            (b"\xef\xbb\xbf<?xml version=\"1.0\" encoding=\"UTF-8\"?><!-- header -->\n<!ELEMENT root (#PCDATA)>", SchemaDialect::XmlDtd),
            (b"<!-- leading -->\n<!DOCTYPE note [<!ELEMENT note (#PCDATA)>]>", SchemaDialect::XmlDtd),
            (b"-- line comment\n/* outer /* inner */ still outer */\n<!ELEMENT a EMPTY>", SchemaDialect::XmlDtd),
            (b"/* a /* b */ c */ -- trailing\n<?xml version=\"1.0\"?><!doctype x SYSTEM \"x.dtd\">", SchemaDialect::XmlDtd),
            (b"/* outer /* inner */ */ -- note\n<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"/>", SchemaDialect::Xsd10),
        ];
        for &(src, expected) in cases {
            assert_eq!(resolve_dialect(src, None).unwrap(), expected);
        }
    }
}
