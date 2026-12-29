//! Unified Schema Engine bindings (`Schema`, `ValidationResult`, `compile_schema`, `infer_schema`).

use std::sync::Arc;

use pyo3::prelude::*;
use pyo3::types::{PyDict, PyList};
use stury::ops::schema::{EmptyResolver, SchemaDialect, SchemaDoc, SchemaLoadOptions, load_schema};
use stury_c::schema::{check_schema_doc, infer_schema_doc};

use crate::convert::{extract_bytes, resolve_format, run_detach_or_cancellable};
use crate::error::{SturyError, ffi_err, stury_err, validation_err};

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

/// Immutable compiled schema (JSON Schema, SQL DDL, XSD 1.0, or XML DTD), safe to share across threads.
#[pyclass(frozen, module = "stury")]
pub struct Schema {
    doc: Arc<SchemaDoc>,
}

fn skip_leading_bom_ws_and_comments(mut s: &[u8]) -> &[u8] {
    if let Some(rest) = s.strip_prefix(&[0xEF, 0xBB, 0xBF]) {
        s = rest;
    }
    loop {
        s = s.trim_ascii_start();
        if let Some(rest) = s.strip_prefix(b"<!--") {
            match rest.windows(3).position(|w| w == b"-->") {
                Some(pos) => s = &rest[pos + 3..],
                None => break,
            }
        } else if let Some(rest) = s.strip_prefix(b"<?") {
            match rest.windows(2).position(|w| w == b"?>") {
                Some(pos) => s = &rest[pos + 2..],
                None => break,
            }
        } else if let Some(mut rest) = s.strip_prefix(b"/*") {
            let mut depth = 1usize;
            while depth > 0 {
                let Some(next) = rest.windows(2).position(|w| w == b"/*" || w == b"*/") else {
                    rest = b"";
                    break;
                };
                if &rest[next..next + 2] == b"/*" {
                    depth += 1;
                } else {
                    depth -= 1;
                }
                rest = &rest[next + 2..];
            }
            if depth > 0 {
                break;
            }
            s = rest;
        } else if let Some(rest) = s.strip_prefix(b"--") {
            match rest.iter().position(|&b| matches!(b, b'\n' | b'\r')) {
                Some(pos) => s = &rest[pos + 1..],
                None => {
                    s = b"";
                    break;
                }
            }
        } else {
            break;
        }
    }
    s
}

fn resolve_dialect(src: &[u8], format: Option<&str>) -> PyResult<SchemaDialect> {
    if let Some(name) = format {
        return match name.to_ascii_lowercase().as_str() {
            "json" | "jsonschema" | "json-schema" => Ok(SchemaDialect::JsonDraft202012),
            "ddl" | "sql" | "sqlddl" => Ok(SchemaDialect::SqlDdl),
            "xsd" | "xml" => Ok(SchemaDialect::Xsd10),
            "dtd" | "xml-dtd" => Ok(SchemaDialect::XmlDtd),
            other => Err(SturyError::new_err(format!(
                "unknown schema dialect `{other}`"
            ))),
        };
    }
    let trimmed = skip_leading_bom_ws_and_comments(src);
    if trimmed.starts_with(b"<!") {
        let upper_prefix: Vec<u8> = trimmed
            .iter()
            .take(10)
            .map(u8::to_ascii_uppercase)
            .collect();
        if upper_prefix.starts_with(b"<!DOCTYPE")
            || upper_prefix.starts_with(b"<!ELEMENT")
            || upper_prefix.starts_with(b"<!ATTLIST")
            || upper_prefix.starts_with(b"<!ENTITY")
            || upper_prefix.starts_with(b"<!NOTATION")
        {
            return Ok(SchemaDialect::XmlDtd);
        }
    }
    if trimmed.starts_with(b"<") {
        Ok(SchemaDialect::Xsd10)
    } else if trimmed.starts_with(b"{")
        || trimmed.starts_with(b"true")
        || trimmed.starts_with(b"false")
    {
        Ok(SchemaDialect::JsonDraft202012)
    } else {
        Ok(SchemaDialect::SqlDdl)
    }
}

/// Compiles a schema source (`json` / JSON Schema, `ddl` / SQL DDL, `xsd` / XML Schema, or `dtd` / XML DTD).
#[pyfunction]
#[pyo3(signature = (src, format=None))]
pub fn compile_schema(
    py: Python<'_>,
    src: &Bound<'_, PyAny>,
    format: Option<&str>,
) -> PyResult<Schema> {
    let bytes = extract_bytes(src)?;
    let fmt_opt = format.map(str::to_owned);
    let doc = py
        .detach(move || {
            let dialect = resolve_dialect(&bytes, fmt_opt.as_deref())?;
            Ok::<_, PyErr>(
                load_schema(
                    &bytes,
                    dialect,
                    &SchemaLoadOptions::default(),
                    &EmptyResolver,
                )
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
        let bytes = extract_bytes(data)?;
        let fmt_opt = format.map(str::to_owned);
        let doc = Arc::clone(&self.doc);

        let (valid, findings) = run_detach_or_cancellable(py, bytes.len(), move |cancel| {
            let fmt = resolve_format(&bytes, fmt_opt.as_deref())?;
            check_schema_doc(&doc, &bytes, fmt, false, &*cancel).map_err(ffi_err)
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
    let bytes = extract_bytes(data)?;
    let fmt_opt = format.map(str::to_owned);
    run_detach_or_cancellable(py, bytes.len(), move |cancel| {
        let fmt = resolve_format(&bytes, fmt_opt.as_deref())?;
        infer_schema_doc(&bytes, fmt, &*cancel).map_err(ffi_err)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_dialect_autodetects_xml_dtd_after_prolog_and_comments() {
        let dtd_decl =
            b"\xef\xbb\xbf<?xml version=\"1.0\" encoding=\"UTF-8\"?><!-- header -->\n<!ELEMENT root (#PCDATA)>";
        assert_eq!(
            resolve_dialect(dtd_decl, None).unwrap(),
            SchemaDialect::XmlDtd
        );

        let doctype = b"<!-- leading -->\n<!DOCTYPE note [<!ELEMENT note (#PCDATA)>]>";
        assert_eq!(
            resolve_dialect(doctype, None).unwrap(),
            SchemaDialect::XmlDtd
        );

        let sql_and_nested_comments =
            b"-- line comment\n/* outer /* inner */ still outer */\n<!ELEMENT a EMPTY>";
        assert_eq!(
            resolve_dialect(sql_and_nested_comments, None).unwrap(),
            SchemaDialect::XmlDtd
        );

        let nested_before_sql =
            b"/* a /* b */ c */ -- trailing\n<?xml version=\"1.0\"?><!doctype x SYSTEM \"x.dtd\">";
        assert_eq!(
            resolve_dialect(nested_before_sql, None).unwrap(),
            SchemaDialect::XmlDtd
        );

        let xsd_after_nested =
            b"/* outer /* inner */ */ -- note\n<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"/>";
        assert_eq!(
            resolve_dialect(xsd_after_nested, None).unwrap(),
            SchemaDialect::Xsd10
        );
    }
}
