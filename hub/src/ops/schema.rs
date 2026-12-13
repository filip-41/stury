use std::sync::Arc;

use serde_json::{Value, json};

use crate::ffi;
use crate::workspace::Workspace;

use super::{
    OpError, SelectorParams, check_read_access, effective_ndjson_bytes, parse_schema_lang,
    resolve_rule_schema,
};

pub struct SchemaCheckParams {
    pub path: String,
    pub schema_path: Option<String>,
    pub schema_text: Option<String>,
    pub schema_lang: Option<String>,
    pub sel: SelectorParams,
    pub allow_rule_schema_fallback: bool,
}

pub struct SchemaCheckOutcome {
    pub valid: bool,
    pub errors: Vec<Value>,
}

pub fn check(ws: &Workspace, req: SchemaCheckParams) -> Result<SchemaCheckOutcome, OpError> {
    let decision = check_read_access(ws, &req.path)?;
    let (data_bytes, data_fmt, _) = ws.read_file_with_meta(&decision.virtual_path)?;

    let schema_path_arg = req
        .schema_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let schema_text_arg = req
        .schema_text
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let schema_lang_arg = req.schema_lang.as_deref();

    let (schema_bytes, lang): (Arc<[u8]>, u32) = if let Some(sp) = schema_path_arg {
        let s_dec = check_read_access(ws, sp)?;
        let (sb, _, _) = ws.read_file_with_meta(&s_dec.virtual_path)?;
        let l = parse_schema_lang(schema_lang_arg, Some(&s_dec.virtual_path))?;
        (sb, l)
    } else if let Some(st) = schema_text_arg {
        let l = parse_schema_lang(schema_lang_arg, None)?;
        (Arc::from(st.as_bytes().to_vec()), l)
    } else if req.allow_rule_schema_fallback
        && let Some(ref sp) = decision.schema
    {
        let (sb, resolved_sp) = resolve_rule_schema(ws, &decision.source_id, sp)?;
        let l = parse_schema_lang(schema_lang_arg, Some(&resolved_sp))?;
        (sb, l)
    } else {
        return Err(OpError::BadRequest(if req.allow_rule_schema_fallback {
            "provide either schema_path or schema_text (or attach a schema to an exposure rule)"
                .to_string()
        } else {
            "provide either schema_path or schema_text".to_string()
        }));
    };

    let (valid, errors) =
        if data_fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(&decision.virtual_path) {
            ffi::schema_check_ndjson_errors(&schema_bytes, lang, &data_bytes, 200)?
        } else {
            ffi::schema_check_errors(
                &schema_bytes,
                lang,
                &data_bytes,
                data_fmt,
                req.sel.selection(),
                ffi::is_dsv_format(data_fmt),
                200,
            )?
        };
    Ok(SchemaCheckOutcome { valid, errors })
}

pub struct SchemaInferParams {
    pub path: String,
    pub sel: SelectorParams,
    pub target_lang: Option<String>,
}

pub fn infer(ws: &Workspace, req: SchemaInferParams) -> Result<Value, OpError> {
    let decision = check_read_access(ws, &req.path)?;
    let (data_bytes, data_fmt, _) = ws.read_file_with_meta(&decision.virtual_path)?;
    let target_lang = parse_schema_lang(req.target_lang.as_deref(), None)?;
    let effective = effective_ndjson_bytes(&decision.virtual_path, data_fmt, &data_bytes);
    let schema = ffi::schema_infer(
        effective.as_ref(),
        data_fmt,
        req.sel.selection(),
        ffi::is_dsv_format(data_fmt),
        target_lang,
    )?;
    let lang_name = if target_lang == ffi::STURY_SCHEMA_DDL {
        "ddl"
    } else {
        "json"
    };
    Ok(json!({ "lang": lang_name, "schema": schema }))
}

pub fn diff_raw(
    old_schema: &[u8],
    new_schema: &[u8],
    schema_lang: Option<&str>,
    path_hint: Option<&str>,
) -> Result<Value, OpError> {
    let lang = parse_schema_lang(schema_lang, path_hint)?;
    Ok(ffi::schema_diff(old_schema, new_schema, lang)?)
}
