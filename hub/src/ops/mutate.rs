use std::time::Instant;

use serde_json::{Value, json};
use similar::TextDiff;

use crate::config::AccessLevel;
use crate::ffi::{self, OverlayOp, SheetSelection};
use crate::sources::{MAX_FILE_BYTES, detect_format_for_file};
use crate::workspace::{Workspace, WorkspaceError, compute_etag};

use super::{OpError, SelectorParams, parse_schema_lang, resolve_rule_schema};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MutationKind {
    Edit,
    Save,
}

#[derive(Debug, Clone)]
pub struct MutationProposal<'a> {
    pub kind: MutationKind,
    pub actor: &'a str,
    pub path: &'a str,
    pub canonical_path: &'a str,
    pub source_id: &'a str,
    pub dry_run: bool,
    pub candidate_bytes: &'a [u8],
    pub diff: Option<&'a str>,
    pub dropped_facts: &'a [String],
}

#[derive(Debug, Clone)]
pub enum GateDecision {
    Allow,
    Deny {
        code: String,
        reason: String,
        details: Option<Value>,
    },
}

/// Extension point for write approval queues, audit policies, or external mutation gates.
/// Every file mutation (HTTP `/edit*`, HTTP `/files/save`, MCP `stury_edit`) flows through this trait.
pub trait MutationGate: Send + Sync {
    fn check(&self, proposal: &MutationProposal<'_>) -> GateDecision;
}

#[derive(Debug, Default)]
pub struct AutoApprove;

impl MutationGate for AutoApprove {
    fn check(&self, _proposal: &MutationProposal<'_>) -> GateDecision {
        GateDecision::Allow
    }
}

pub struct EditMutation {
    pub path: String,
    pub expected_etag: Option<String>,
    pub sel: SelectorParams,
    pub ops: Vec<OverlayOp>,
    pub jq_expr: Option<String>,
    pub reflow: bool,
    pub edit_anchors: bool,
    pub overwrite_formulas: bool,
    pub dry_run: bool,
}

pub struct SaveMutation {
    pub path: String,
    pub bytes: Vec<u8>,
    pub overwrite: bool,
}

pub enum MutationRequest {
    Edit(EditMutation),
    Save(SaveMutation),
}

pub struct MutationContext<'a> {
    pub actor: &'a str,
    pub gate: &'a dyn MutationGate,
    pub record_activity: bool,
}

pub struct MutationOutcome {
    pub path: String,
    pub dry_run: bool,
    pub created: bool,
    pub format: String,
    pub etag: String,
    pub new_etag: String,
    pub bytes_len: usize,
    pub diff: String,
    pub cell_diffs: Option<Vec<Value>>,
    pub dropped_facts: Vec<String>,
    pub summary: String,
}

pub fn parse_overlay_ops_value(ops_val: Option<&Value>) -> Result<Vec<OverlayOp>, OpError> {
    let Some(val) = ops_val else {
        return Ok(Vec::new());
    };
    if val.is_null() {
        return Ok(Vec::new());
    }
    let Some(arr) = val.as_array() else {
        return Err(OpError::BadRequest(
            "'ops' must be an array of edit operations".to_string(),
        ));
    };
    let mut overlay_ops = Vec::with_capacity(arr.len());
    for item in arr {
        let op = item
            .get("op")
            .and_then(Value::as_str)
            .ok_or_else(|| OpError::BadRequest("each edit op requires an 'op' field".to_string()))?;
        let pointer = item.get("pointer").and_then(Value::as_str).ok_or_else(|| {
            OpError::BadRequest("each edit op requires a 'pointer' field".to_string())
        })?;
        match op {
            "set" => {
                let v = item.get("value").ok_or_else(|| {
                    OpError::BadRequest(format!("set op at {pointer} requires a 'value'"))
                })?;
                match v {
                    Value::String(s) => overlay_ops.push(OverlayOp::SetString {
                        pointer: pointer.to_string(),
                        val: s.clone(),
                    }),
                    Value::Number(n) if n.is_i64() => overlay_ops.push(OverlayOp::SetInt {
                        pointer: pointer.to_string(),
                        val: n.as_i64().unwrap(),
                    }),
                    other => overlay_ops.push(OverlayOp::SetJson {
                        pointer: pointer.to_string(),
                        json: serde_json::to_string(other).unwrap_or_else(|_| "null".into()),
                    }),
                }
            }
            "set_raw" => {
                let v = item.get("value").ok_or_else(|| {
                    OpError::BadRequest(format!("set_raw op at {pointer} requires a 'value'"))
                })?;
                let raw_json = match v {
                    Value::String(s) => s.clone(),
                    other => serde_json::to_string(other).unwrap_or_else(|_| "null".into()),
                };
                overlay_ops.push(OverlayOp::SetRaw {
                    pointer: pointer.to_string(),
                    raw_json,
                });
            }
            "del" | "remove" => overlay_ops.push(OverlayOp::Del {
                pointer: pointer.to_string(),
            }),
            other => {
                return Err(OpError::BadRequest(format!(
                    "unsupported edit op: {other}"
                )));
            }
        }
    }
    Ok(overlay_ops)
}

pub fn format_cell_diffs(changes: &[Value], scope_label: &str) -> (Vec<Value>, String) {
    let mut cell_diffs = Vec::new();
    let mut lines = Vec::new();
    for ch in changes {
        let op = ch.get("op").and_then(Value::as_str).unwrap_or("changed");
        let path_arr = ch.get("path").and_then(Value::as_array);
        let row_num = path_arr
            .and_then(|a| a.first())
            .and_then(Value::as_u64)
            .map(|r| r + 1);
        let col_name = path_arr
            .and_then(|a| a.get(1))
            .map(|v| match v {
                Value::String(s) => s.clone(),
                Value::Number(n) => format!("col_{}", n.as_u64().unwrap_or(0) + 1),
                other => other.to_string(),
            })
            .unwrap_or_else(|| "value".to_string());
        let pointer = path_arr
            .map(|a| {
                a.iter()
                    .map(|seg| match seg {
                        Value::String(s) => format!("/{}", s.replace('~', "~0").replace('/', "~1")),
                        Value::Number(n) => format!("/{n}"),
                        other => format!("/{other}"),
                    })
                    .collect::<String>()
            })
            .unwrap_or_default();

        let old_v = ch.get("old").cloned().unwrap_or(Value::Null);
        let new_v = ch.get("new").cloned().unwrap_or(Value::Null);
        let row_label = row_num
            .map(|r| format!("Row {r}"))
            .unwrap_or_else(|| "Root".to_string());
        let fmt_v = |v: &Value| match v {
            Value::Null => "null".to_string(),
            Value::String(s) => serde_json::to_string(s).unwrap_or_else(|_| s.clone()),
            other => other.to_string(),
        };
        let summary_line = match op {
            "added" => format!("+ {scope_label} · {row_label} · {col_name}: {}", fmt_v(&new_v)),
            "removed" => format!("- {scope_label} · {row_label} · {col_name}: {}", fmt_v(&old_v)),
            _ => format!(
                "~ {scope_label} · {row_label} · {col_name}: {} -> {}",
                fmt_v(&old_v),
                fmt_v(&new_v)
            ),
        };
        lines.push(summary_line);
        cell_diffs.push(json!({
            "sheet": scope_label,
            "row": row_num,
            "column": col_name,
            "pointer": pointer,
            "op": op,
            "old": old_v,
            "new": new_v,
        }));
    }
    (cell_diffs, lines.join("\n"))
}

pub fn compute_edit_diff(
    path: &str,
    fmt: u32,
    selection: SheetSelection<'_>,
    src_bytes: &[u8],
    new_bytes: &[u8],
) -> (String, Option<Vec<Value>>) {
    if fmt == ffi::STURY_FORMAT_XLSX || fmt == ffi::STURY_FORMAT_ODS {
        let scope_label = selection.name.unwrap_or("Sheet1");
        match ffi::diff_docs(src_bytes, new_bytes, fmt, selection, ffi::STURY_DIFF_VALUE) {
            Ok(Value::Array(changes)) => {
                let (structured, text) = format_cell_diffs(&changes, scope_label);
                (text, Some(structured))
            }
            _ => (
                format!(
                    "<workbook modified ({} -> {} bytes)>",
                    src_bytes.len(),
                    new_bytes.len()
                ),
                None,
            ),
        }
    } else if ffi::is_binary_format(fmt) {
        let project = |b: &[u8]| {
            ffi::convert_bytes(b, fmt, ffi::STURY_FORMAT_YAML, selection, false)
                .map(|(y, _)| String::from_utf8_lossy(&y).into_owned())
                .unwrap_or_else(|_| format!("<binary {} bytes>", b.len()))
        };
        let old_proj = project(src_bytes);
        let new_proj = project(new_bytes);
        let diff = TextDiff::from_lines(&old_proj, &new_proj)
            .unified_diff()
            .context_radius(3)
            .header(&format!("a/{path}"), &format!("b/{path}"))
            .to_string();
        (diff, None)
    } else {
        let old_txt = String::from_utf8_lossy(src_bytes);
        let new_txt = String::from_utf8_lossy(new_bytes);
        let diff = TextDiff::from_lines(old_txt.as_ref(), new_txt.as_ref())
            .unified_diff()
            .context_radius(3)
            .header(&format!("a/{path}"), &format!("b/{path}"))
            .to_string();
        (diff, None)
    }
}

fn validate_schema_on_write(
    ws: &Workspace,
    source_id: &str,
    virtual_path: &str,
    schema_path: &str,
    candidate_bytes: &[u8],
    fmt: u32,
    selection: SheetSelection<'_>,
) -> Result<(), OpError> {
    let (schema_bytes, resolved_sp) = resolve_rule_schema(ws, source_id, schema_path)
        .map_err(|e| OpError::BadRequest(format!("failed to load rule schema '{schema_path}': {e}")))?;
    let lang = parse_schema_lang(None, Some(&resolved_sp))?;
    let (valid, errors) =
        if fmt == ffi::STURY_FORMAT_JSON && ffi::is_ndjson_path(virtual_path) {
            ffi::schema_check_ndjson_errors(&schema_bytes, lang, candidate_bytes, 50)?
        } else {
            ffi::schema_check_errors(
                &schema_bytes,
                lang,
                candidate_bytes,
                fmt,
                selection,
                ffi::is_dsv_format(fmt),
                50,
            )?
        };
    if !valid {
        return Err(OpError::SchemaGateFailed {
            schema_path: resolved_sp,
            errors,
        });
    }
    Ok(())
}

/// Unified mutation pipeline for HTTP `/edit`, `/edit/preview`, `/edit/commit`,
/// HTTP `/files/save`, AND MCP `stury_edit`.
///
/// Enforces in strict order:
/// 1. Canonicalized virtual path + `evaluate_file_access` (blocks `Excluded` always;
///    blocks `ReadOnly` unless `dry_run`; enforces `--read-only`).
/// 2. Candidate bytes generation + `MAX_FILE_BYTES` check.
/// 3. Schema-on-write gate (handling NDJSON & sheet selection) BEFORE any disk write.
/// 4. Diff generation (unified diff or structured `cell_diffs`).
/// 5. `MutationGate::check` hook (pluggable approval queue / policy engine).
/// 6. Atomic checked write + coherent cache/index update + structured activity recording.
pub fn execute(
    ws: &Workspace,
    req: MutationRequest,
    ctx: MutationContext<'_>,
) -> Result<MutationOutcome, OpError> {
    let t0 = Instant::now();
    match req {
        MutationRequest::Edit(edit) => execute_edit(ws, edit, ctx, t0),
        MutationRequest::Save(save) => execute_save(ws, save, ctx, t0),
    }
}

fn execute_edit(
    ws: &Workspace,
    edit: EditMutation,
    ctx: MutationContext<'_>,
    t0: Instant,
) -> Result<MutationOutcome, OpError> {
    // 1. Validate edit payload & enforce exposure rules
    let jq_trimmed = edit
        .jq_expr
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if edit.ops.is_empty() && jq_trimmed.is_none() {
        return Err(OpError::BadRequest(
            "provide at least one op in 'ops' or a 'jq_expr'".to_string(),
        ));
    }

    let decision = ws.evaluate_file_access(&edit.path)?;
    match decision.access {
        AccessLevel::Excluded => {
            return Err(OpError::Workspace(WorkspaceError::AccessDenied(format!(
                "access denied: file '{}' is excluded by exposure rules",
                edit.path
            ))));
        }
        AccessLevel::ReadOnly if !edit.dry_run => {
            if ws.is_read_only() {
                return Err(OpError::Workspace(WorkspaceError::ReadOnly));
            }
            return Err(OpError::Workspace(WorkspaceError::AccessDenied(format!(
                "edit refused: file '{}' is read-only under current exposure rules",
                edit.path
            ))));
        }
        AccessLevel::ReadOnly | AccessLevel::ReadWrite => {}
    }

    // 2. Load current bytes, check ETag, generate candidate bytes, enforce MAX_FILE_BYTES
    let (src_bytes, fmt, current_etag) = ws.read_file_with_meta(&decision.virtual_path)?;
    let requested_etag = edit
        .expected_etag
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(exp) = requested_etag
        && exp != current_etag
    {
        return Err(OpError::Workspace(WorkspaceError::Conflict {
            current_etag,
        }));
    }

    let mut flags = 0u32;
    if edit.reflow {
        flags |= ffi::STURY_COMMIT_REFLOW;
    }
    if edit.edit_anchors {
        flags |= ffi::STURY_COMMIT_EDIT_ANCHORS;
    }
    if edit.overwrite_formulas {
        flags |= ffi::STURY_COMMIT_OVERWRITE_FORMULAS;
    }

    let selection = edit.sel.selection();
    let infer = jq_trimmed.is_some() && ffi::is_dsv_format(fmt);
    let (new_bytes, dropped_facts) = ffi::overlay_apply_and_commit(
        &src_bytes,
        fmt,
        selection,
        infer,
        &edit.ops,
        jq_trimmed,
        flags,
    )?;

    if new_bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(OpError::Workspace(WorkspaceError::TooLarge(
            new_bytes.len() as u64,
        )));
    }

    // 3. Schema-on-write gate BEFORE any disk write
    if let Some(ref schema_path) = decision.schema {
        validate_schema_on_write(
            ws,
            &decision.source_id,
            &decision.virtual_path,
            schema_path,
            &new_bytes,
            fmt,
            selection,
        )?;
    }

    // 4. Diff generation
    let (diff, cell_diffs) =
        compute_edit_diff(&decision.virtual_path, fmt, selection, &src_bytes, &new_bytes);
    let new_etag = compute_etag(&new_bytes);

    // 5. MutationGate hook
    let proposal = MutationProposal {
        kind: MutationKind::Edit,
        actor: ctx.actor,
        path: &decision.virtual_path,
        canonical_path: &decision.canonical_virtual_path,
        source_id: &decision.source_id,
        dry_run: edit.dry_run,
        candidate_bytes: &new_bytes,
        diff: Some(&diff),
        dropped_facts: &dropped_facts,
    };
    if let GateDecision::Deny {
        code,
        reason,
        details,
    } = ctx.gate.check(&proposal)
    {
        return Err(OpError::MutationRejected {
            code,
            reason,
            details,
        });
    }

    let ops_desc = if !edit.ops.is_empty() {
        format!("{} op(s)", edit.ops.len())
    } else {
        "jq update".to_string()
    };

    if edit.dry_run {
        return Ok(MutationOutcome {
            path: decision.virtual_path,
            dry_run: true,
            created: false,
            format: ffi::format_name(fmt).to_string(),
            etag: current_etag,
            new_etag,
            bytes_len: new_bytes.len(),
            diff,
            cell_diffs,
            dropped_facts,
            summary: format!("Dry-run surgical edit on {} ({ops_desc})", edit.path),
        });
    }

    // 6. Atomic checked write + coherent cache/index update + activity recording
    let expected = requested_etag.unwrap_or(&current_etag);
    let written_etag = ws.atomic_write_checked(&decision.virtual_path, Some(expected), &new_bytes)?;
    let summary = format!("Committed lossless edit to {} ({ops_desc})", decision.virtual_path);

    if ctx.record_activity {
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        ws.record_activity(
            ctx.actor,
            "stury_edit",
            Some(decision.virtual_path.clone()),
            format!("Committed surgical edit ({ops_desc})"),
            "ok",
            elapsed_ms,
        );
    }

    Ok(MutationOutcome {
        path: decision.virtual_path,
        dry_run: false,
        created: false,
        format: ffi::format_name(fmt).to_string(),
        etag: current_etag,
        new_etag: written_etag,
        bytes_len: new_bytes.len(),
        diff,
        cell_diffs,
        dropped_facts,
        summary,
    })
}

fn execute_save(
    ws: &Workspace,
    save: SaveMutation,
    ctx: MutationContext<'_>,
    t0: Instant,
) -> Result<MutationOutcome, OpError> {
    // 1. Global read-only & canonicalized ancestor + exposure rules check
    if ws.is_read_only() {
        return Err(OpError::Workspace(WorkspaceError::ReadOnly));
    }
    if save.bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(OpError::Workspace(WorkspaceError::TooLarge(
            save.bytes.len() as u64,
        )));
    }

    let decision = ws.evaluate_file_access_for_write(&save.path)?;
    if decision.access != AccessLevel::ReadWrite {
        return Err(OpError::Workspace(WorkspaceError::AccessDenied(format!(
            "write access denied for '{}'",
            decision.virtual_path
        ))));
    }

    // 2 & 3. Detect format + schema-on-write gate BEFORE any disk write
    let fmt = detect_format_for_file(&decision.virtual_path, &save.bytes);
    if let Some(ref schema_path) = decision.schema {
        validate_schema_on_write(
            ws,
            &decision.source_id,
            &decision.virtual_path,
            schema_path,
            &save.bytes,
            fmt,
            SheetSelection::default(),
        )?;
    }

    // 4 & 5. MutationGate hook
    let empty_dropped: [String; 0] = [];
    let proposal = MutationProposal {
        kind: MutationKind::Save,
        actor: ctx.actor,
        path: &decision.virtual_path,
        canonical_path: &decision.canonical_virtual_path,
        source_id: &decision.source_id,
        dry_run: false,
        candidate_bytes: &save.bytes,
        diff: None,
        dropped_facts: &empty_dropped,
    };
    if let GateDecision::Deny {
        code,
        reason,
        details,
    } = ctx.gate.check(&proposal)
    {
        return Err(OpError::MutationRejected {
            code,
            reason,
            details,
        });
    }

    // 6. Atomic save + cache/index update + activity recording
    let (norm_path, created, fmt_str, new_etag) =
        ws.save_file_checked(&decision.virtual_path, &save.bytes, save.overwrite)?;
    let summary = format!(
        "{} {} ({} bytes)",
        if created { "Created" } else { "Saved" },
        norm_path,
        save.bytes.len()
    );

    if ctx.record_activity {
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        ws.record_activity(
            ctx.actor,
            "stury_save",
            Some(norm_path.clone()),
            summary.clone(),
            "ok",
            elapsed_ms,
        );
    }

    Ok(MutationOutcome {
        path: norm_path,
        dry_run: false,
        created,
        format: fmt_str,
        etag: new_etag.clone(),
        new_etag,
        bytes_len: save.bytes.len(),
        diff: String::new(),
        cell_diffs: None,
        dropped_facts: Vec::new(),
        summary,
    })
}
