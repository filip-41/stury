//! Streaming OpenDocument Spreadsheet (`.ods`) `content.xml` reader with strict repeated-cell
//! expansion budget enforcement.

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::string::{String, ToString};
use alloc::vec::Vec;

use crate::formats::xml::scan::{
    XmlAttr, XmlEvent, append_xml_text, attr_opt, attr_str, attr_u32, find_attr, find_bytes,
    open_tag, scan_prefix_depth, trim_xml_ws_start, xml_local_name,
};
use crate::io::zip::ZipArchive;
use crate::model::columnar::parse_num::parse_f64_fast;
use crate::model::columnar::{BATCH_SIZE, OwnedBatch};

use super::dates::{OdsDuration, parse_iso_date_or_datetime, parse_ods_time_duration_days_checked};
use super::formula::normalize_formula;
use super::{
    CellCoord, CellData, CellValue, FastCol, SheetData, SheetError, SheetInfo, SheetLimits,
    SheetParseFlags, SheetSchema, apply_merge_ranges, charge_sheet_bytes, compact_hidden_ranges,
    finalize_fast_schema, scan_xml, scan_xml_filtered, sheet_to_batches_with_header_row,
};

const MAX_SPACE_REPEAT: usize = 4096;
const CELL_OVERHEAD_BYTES: usize = 112;

fn charge_ods_bytes(total: &mut usize, add: usize, limit: usize) -> Result<(), SheetError> {
    charge_sheet_bytes(total, add, limit, "ODS expansion exceeds budget")
}

fn cell_mem_bytes(val: &CellValue, formula: Option<&str>) -> usize {
    let vb = match val {
        CellValue::Str(s) | CellValue::Error(s) => s.len(),
        _ => 0,
    };
    CELL_OVERHEAD_BYTES
        .saturating_add(vb)
        .saturating_add(formula.map_or(0, str::len))
}

#[allow(clippy::too_many_arguments)]
fn check_ods_repeat(
    cur: u32,
    rep_u64: u64,
    dim_limit: usize,
    exp_cells: usize,
    extra_bytes: Option<usize>,
    total_expanded: &mut usize,
    total_mat_bytes: &mut usize,
    limits: &SheetLimits,
) -> Result<(usize, u32), SheetError> {
    let rep = usize::try_from(rep_u64)
        .map_err(|_| SheetError::LimitExceeded("ODS repeat count overflow"))?;
    let end = (cur as usize)
        .checked_add(rep)
        .filter(|&e| e <= dim_limit)
        .ok_or(SheetError::LimitExceeded("ODS grid exceeds row/col limit"))?;
    if rep > 1 {
        *total_expanded = total_expanded.saturating_add(exp_cells);
        if *total_expanded > limits.max_repeat_cells {
            return Err(SheetError::LimitExceeded(
                "ODS repeated expansion exceeds max_repeat_cells budget",
            ));
        }
    }
    let add = extra_bytes.ok_or(SheetError::LimitExceeded("ODS memory expansion overflow"))?;
    charge_ods_bytes(total_mat_bytes, add, limits.max_uncompressed_bytes)?;
    Ok((rep, end as u32))
}

fn read_content_xml(archive: &ZipArchive<'_>, limits: &SheetLimits) -> Result<Vec<u8>, SheetError> {
    archive
        .read_entry_by_name_bounded("content.xml", limits.max_uncompressed_bytes)?
        .ok_or(SheetError::InvalidFormat("ODS archive missing content.xml"))
}

/// Decompresses `content.xml` once and lists all `<table:table>` worksheets.
pub(crate) fn open_ods_content(
    archive: &ZipArchive<'_>,
    limits: &SheetLimits,
) -> Result<(Vec<u8>, Vec<SheetInfo>), SheetError> {
    let bytes = read_content_xml(archive, limits)?;
    if !crate::kern::utf8::validate_utf8(&bytes) {
        return Err(SheetError::InvalidXml("XML payload is not valid UTF-8"));
    }
    let sheets = match try_list_ods_sheets_fast(&bytes, limits) {
        Some(sheets) => sheets,
        None => list_ods_sheets_bytes(&bytes, limits)?,
    };
    Ok((bytes, sheets))
}

/// Fast `<table:table>` sheet discovery for standard single/multi-table ODS files without
/// `<style:style>` hidden-table rules or nested tables. Falls back to [`list_ods_sheets_bytes`]
/// whenever anything outside the canonical structure is seen.
fn try_list_ods_sheets_fast(bytes: &[u8], limits: &SheetLimits) -> Option<Vec<SheetInfo>> {
    let ss_pos = find_bytes(bytes, b"<office:spreadsheet>")?;
    let prefix = &bytes[..ss_pos];
    if find_bytes(prefix, b"style:style").is_some() {
        return None;
    }
    let prefix_depth = scan_prefix_depth(prefix, limits.max_xml_depth, |name| {
        !matches!(xml_local_name(name), "table" | "style" | "table-properties")
    })?;
    if prefix_depth.saturating_add(2) > limits.max_xml_depth {
        return None;
    }
    let mut s = trim_xml_ws_start(&bytes[ss_pos + 20..]);
    let mut sheets = Vec::new();
    while !s.starts_with(b"</office:spreadsheet>") {
        let mut sname: Option<&[u8]> = None;
        let mut complex = false;
        let after_open = open_tag(s, b"<table:table", true, |k, v| {
            match k {
                b"table:name" => {
                    if memchr::memchr(b'&', v).is_some() {
                        complex = true;
                    } else {
                        sname = Some(v);
                    }
                }
                b"table:display" | b"table:style-name" => complex = true,
                _ => {}
            }
            Some(())
        })?;
        if complex {
            return None;
        }
        let close_rel = find_bytes(after_open, b"</table:table>")?;
        let index = sheets.len();
        let name = match sname {
            Some(v) => String::from(core::str::from_utf8(v).ok()?),
            None => alloc::format!("Sheet{}", index + 1),
        };
        sheets.push(SheetInfo {
            name,
            path: String::from("content.xml"),
            index,
            hidden: false,
        });
        s = trim_xml_ws_start(&after_open[close_rel + 14..]);
    }
    let tail = trim_xml_ws_start(s.strip_prefix(b"</office:spreadsheet>")?);
    let tail = trim_xml_ws_start(tail.strip_prefix(b"</office:body>")?);
    let tail = trim_xml_ws_start(tail.strip_prefix(b"</office:document-content>")?);
    tail.is_empty().then_some(sheets)
}

/// Zero-per-cell-allocation XML well-formedness & `<table:table>` sheet-discovery scanner over
/// `content.xml`, including hidden-table detection via `<style:table-properties table:display="false"/>`.
fn list_ods_sheets_bytes(bytes: &[u8], limits: &SheetLimits) -> Result<Vec<SheetInfo>, SheetError> {
    let (mut sheets, mut hidden_styles) = (Vec::new(), Vec::<String>::new());
    let (mut table_depth, mut style_depth, mut cur_table_style) = (0usize, 0usize, None::<String>);

    scan_xml_filtered(
        bytes,
        limits.max_xml_depth,
        |name| matches!(xml_local_name(name), "table" | "style" | "table-properties"),
        |ev, depth| {
            match ev {
                XmlEvent::Start {
                    name,
                    attrs,
                    self_closing,
                    ..
                } => match xml_local_name(name) {
                    "style" if style_depth == 0 && !self_closing => {
                        if attr_opt(attrs, "family")?.as_deref() == Some("table")
                            && let Some(sn) = attr_opt(attrs, "name")?
                        {
                            (style_depth, cur_table_style) = (depth, Some(sn));
                        }
                    }
                    "table-properties" if style_depth > 0 => {
                        if attr_opt(attrs, "display")?.as_deref() == Some("false")
                            && let Some(sn) = cur_table_style.take()
                        {
                            hidden_styles.push(sn);
                        }
                    }
                    "table" if table_depth == 0 => {
                        let index = sheets.len();
                        let sname = attr_opt(attrs, "name")?
                            .unwrap_or_else(|| alloc::format!("Sheet{}", index + 1));
                        let hidden = attr_opt(attrs, "display")?.as_deref() == Some("false")
                            || attr_opt(attrs, "style-name")?
                                .is_some_and(|sn| hidden_styles.iter().any(|h| h == &sn));
                        sheets.push(SheetInfo {
                            name: sname,
                            path: String::from("content.xml"),
                            index,
                            hidden,
                        });
                        if !self_closing {
                            table_depth = depth;
                        }
                    }
                    _ => {}
                },
                XmlEvent::End { .. } => {
                    if style_depth > 0 && depth < style_depth {
                        (style_depth, cur_table_style) = (0, None);
                    }
                    if table_depth > 0 && depth < table_depth {
                        table_depth = 0;
                    }
                }
                XmlEvent::Text { .. } => {}
            }
            Ok(())
        },
    )?;
    Ok(sheets)
}

#[inline(always)]
fn strip_quoted_attr<'a>(s: &'a [u8], pfx: &[u8]) -> Option<(&'a [u8], &'a [u8])> {
    let rest = s.strip_prefix(pfx)?;
    let q = memchr::memchr(b'"', rest)?;
    (rest.get(q + 1) == Some(&b'>')).then(|| (&rest[..q], &rest[q + 2..]))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum OdsCellKind {
    None,
    Float,
    Bool,
    Str,
}

fn try_read_ods_batches_fast(
    xml_bytes: &[u8],
    sheet_idx: usize,
    sheet_name: &str,
    hdr: bool,
    lim: &SheetLimits,
    utf8_checked: bool,
) -> Result<Option<(SheetSchema, Vec<OwnedBatch>)>, SheetError> {
    if !utf8_checked && !crate::kern::utf8::validate_utf8(xml_bytes) {
        return Err(SheetError::InvalidXml("XML payload is not valid UTF-8"));
    }
    if lim.max_xml_depth < 5 || sheet_idx != 0 {
        return Ok(None);
    }
    let Some(ss_pos) = find_bytes(xml_bytes, b"<office:spreadsheet>") else {
        return Ok(None);
    };
    let Some(prefix_depth) = scan_prefix_depth(&xml_bytes[..ss_pos], lim.max_xml_depth, |name| {
        xml_local_name(name) != "table"
    }) else {
        return Ok(None);
    };
    if prefix_depth.saturating_add(5) > lim.max_xml_depth {
        return Ok(None);
    }
    let mut s = trim_xml_ws_start(&xml_bytes[ss_pos + 20..]);
    let Some(after_tbl) = open_tag(s, b"<table:table", true, |_, _| Some(())) else {
        return Ok(None);
    };
    s = after_tbl;

    let mut headers: Vec<String> = Vec::new();
    let mut cols: Vec<FastCol> = Vec::new();
    let mut batches: Vec<OwnedBatch> = Vec::new();
    let (mut row, mut len, mut mat) = (0u32, 0usize, 0usize);

    loop {
        s = trim_xml_ws_start(s);
        if let Some(after_tbl_end) = s.strip_prefix(b"</table:table>") {
            let tail = trim_xml_ws_start(after_tbl_end);
            let ok_tail = tail
                .strip_prefix(b"</office:spreadsheet>")
                .map(trim_xml_ws_start)
                .and_then(|t| t.strip_prefix(b"</office:body>"))
                .map(trim_xml_ws_start)
                .and_then(|t| t.strip_prefix(b"</office:document-content>"))
                .map(trim_xml_ws_start)
                .is_some_and(<[u8]>::is_empty);
            if !ok_tail {
                return Ok(None);
            }
            break;
        }
        let mut bad_row_attr = false;
        let after_row = if let Some(rest) = s.strip_prefix(b"<table:table-row>") {
            rest
        } else {
            let Some(rest) = open_tag(s, b"<table:table-row", true, |k, v| {
                if k == b"table:number-rows-repeated" && v != b"1" {
                    bad_row_attr = true;
                }
                Some(())
            }) else {
                return Ok(None);
            };
            rest
        };
        if bad_row_attr || row as usize >= lim.max_rows {
            return Ok(None);
        }
        s = after_row;
        let mut col = 0u32;
        let init = len == 0 && batches.is_empty();
        loop {
            s = trim_xml_ws_start(s);
            if let Some(after_end) = s.strip_prefix(b"</table:table-row>") {
                s = after_end;
                break;
            }
            let (mut kind, mut val_a, mut bool_a) =
                (OdsCellKind::None, b"".as_slice(), b"".as_slice());
            let ci = if let Some(rest) =
                s.strip_prefix(b"<table:table-cell office:value-type=\"string\">")
            {
                kind = OdsCellKind::Str;
                rest
            } else if let Some((v, rest)) = strip_quoted_attr(
                s,
                b"<table:table-cell office:value-type=\"float\" office:value=\"",
            ) {
                (kind, val_a) = (OdsCellKind::Float, v);
                rest
            } else if let Some((v, rest)) = strip_quoted_attr(
                s,
                b"<table:table-cell office:value-type=\"boolean\" office:boolean-value=\"",
            ) {
                (kind, bool_a) = (OdsCellKind::Bool, v);
                rest
            } else {
                let Some(ci) = open_tag(s, b"<table:table-cell", true, |k, v| {
                    match k {
                        b"office:value-type" => {
                            kind = match v {
                                b"float" => OdsCellKind::Float,
                                b"string" => OdsCellKind::Str,
                                b"boolean" => OdsCellKind::Bool,
                                _ => return None,
                            };
                        }
                        b"office:value" => val_a = v,
                        b"office:boolean-value" => bool_a = v,
                        b"table:formula" | b"office:date-value" | b"office:time-value" => {
                            return None;
                        }
                        b"table:number-columns-repeated" if v != b"1" => return None,
                        _ => {}
                    }
                    Some(())
                }) else {
                    return Ok(None);
                };
                ci
            };
            if col as usize >= lim.max_cols {
                return Ok(None);
            }
            let Some(p_body) = ci.strip_prefix(b"<text:p>") else {
                return Ok(None);
            };
            let Some(e) = memchr::memchr2(b'<', b'&', p_body) else {
                return Ok(None);
            };
            let text_raw = &p_body[..e];
            let Some(after_cell) = p_body[e..].strip_prefix(b"</text:p></table:table-cell>") else {
                return Ok(None);
            };
            let ci_idx = col as usize;
            match kind {
                OdsCellKind::Str => {
                    charge_ods_bytes(&mut mat, text_raw.len(), lim.max_uncompressed_bytes)?;
                    if hdr && row == 0 {
                        headers.push(core::str::from_utf8(text_raw).unwrap_or("").into());
                    } else if !FastCol::push_str(&mut cols, ci_idx, init, text_raw) {
                        return Ok(None);
                    }
                }
                OdsCellKind::Bool => {
                    if (hdr && row == 0)
                        || !FastCol::push_bool(&mut cols, ci_idx, init, bool_a.trim_ascii())
                    {
                        return Ok(None);
                    }
                }
                OdsCellKind::Float => {
                    if (hdr && row == 0)
                        || !FastCol::push_num(
                            &mut cols,
                            ci_idx,
                            init,
                            batches.is_empty(),
                            val_a.trim_ascii(),
                            |b| parse_f64_fast(b).filter(|x| x.is_finite()),
                        )
                    {
                        return Ok(None);
                    }
                }
                OdsCellKind::None => return Ok(None),
            }
            col += 1;
            s = after_cell;
        }
        let exp = [cols.len(), headers.len()][usize::from(hdr)];
        if col == 0 || (row > 0 && col as usize != exp) {
            return Ok(None);
        }
        if !(hdr && row == 0) {
            let dr = u64::from((row + 1).saturating_sub(u32::from(hdr)));
            if dr.saturating_mul(cols.len() as u64) > lim.max_dense_cells as u64 {
                return Err(SheetError::LimitExceeded(
                    "dense worksheet grid exceeds max_dense_cells budget",
                ));
            }
            len += 1;
            if len == BATCH_SIZE {
                FastCol::flush_batch(&mut cols, &mut len, &mut batches, BATCH_SIZE, None);
            }
        }
        row += 1;
    }

    if len > 0 {
        FastCol::flush_batch(&mut cols, &mut len, &mut batches, 0, None);
    }
    Ok(Some((
        finalize_fast_schema(sheet_name, hdr, &headers, cols.len(), &batches),
        batches,
    )))
}

/// Reads an ODS sheet from already-decompressed `content.xml` directly into Arrow batches,
/// falling back to full DOM parsing on sparse/repeated/formula/complex cells.
#[allow(clippy::too_many_arguments)]
pub(crate) fn read_ods_batches_bytes_checked(
    xml_bytes: &[u8],
    sheet_idx: usize,
    sheet_name: &str,
    hdr: bool,
    header_row: Option<u32>,
    flags: SheetParseFlags,
    lim: &SheetLimits,
    utf8_checked: bool,
) -> Result<(SheetSchema, Vec<OwnedBatch>), SheetError> {
    if header_row.unwrap_or(0) == 0
        && !flags.any_transform()
        && let Some(res) =
            try_read_ods_batches_fast(xml_bytes, sheet_idx, sheet_name, hdr, lim, utf8_checked)?
    {
        return Ok(res);
    }
    let sheet = parse_ods_content_xml(xml_bytes, Some(sheet_idx), flags, lim)?
        .pop()
        .ok_or_else(|| SheetError::SheetNotFound(alloc::format!("index {sheet_idx}")))?;
    sheet_to_batches_with_header_row(&sheet, hdr, header_row, lim)
}

#[derive(Default)]
struct OdsCellBuf {
    is_covered: bool,
    repeat: u64,
    row_span: u32,
    col_span: u32,
    vtype: String,
    val_a: String,
    date_a: String,
    time_a: String,
    bool_a: String,
    formula: Option<String>,
    paragraphs: Vec<String>,
    cur_p: String,
}

impl OdsCellBuf {
    fn from_attrs(
        attrs: &[XmlAttr<'_>],
        repeat: u64,
        is_covered: bool,
        flags: SheetParseFlags,
    ) -> Result<Self, SheetError> {
        if is_covered {
            return Ok(Self {
                is_covered: true,
                repeat,
                row_span: 1,
                col_span: 1,
                ..Self::default()
            });
        }
        Ok(Self {
            repeat,
            row_span: if flags.fill_merged {
                attr_u32(attrs, "number-rows-spanned").unwrap_or(1).max(1)
            } else {
                1
            },
            col_span: if flags.fill_merged {
                attr_u32(attrs, "number-columns-spanned")
                    .unwrap_or(1)
                    .max(1)
            } else {
                1
            },
            vtype: attr_str(attrs, "value-type")?,
            val_a: attr_str(attrs, "value")?,
            date_a: attr_str(attrs, "date-value")?,
            time_a: attr_str(attrs, "time-value")?,
            bool_a: attr_str(attrs, "boolean-value")?,
            formula: if flags.values_only {
                None
            } else {
                attr_opt(attrs, "formula")?.map(|f| normalize_formula(&f))
            },
            ..Self::default()
        })
    }
}

#[inline]
fn is_ods_hidden_vis(attrs: &[XmlAttr<'_>]) -> Result<bool, SheetError> {
    Ok(matches!(
        attr_opt(attrs, "visibility")?.as_deref(),
        Some("collapse" | "filter")
    ))
}

/// Parses raw ODS `content.xml` bytes into one or all [`SheetData`] sheets honoring `flags`.
pub(crate) fn parse_ods_content_xml(
    xml_bytes: &[u8],
    only_sheet_index: Option<usize>,
    flags: SheetParseFlags,
    limits: &SheetLimits,
) -> Result<Vec<SheetData>, SheetError> {
    let (mut sheets, mut sheet_counter) = (Vec::new(), 0usize);
    let (mut total_expanded, mut total_mat_bytes) = (0usize, 0usize);
    let (mut table_depth, mut table_active) = (0usize, false);
    let (mut cur_name, mut cur_cells) = (String::new(), BTreeMap::<CellCoord, CellData>::new());
    let (mut cur_max_row, mut cur_max_col, mut cur_row) = (0u32, 0u32, 0u32);
    let (mut merges, mut hidden_rows, mut hidden_cols) = (Vec::new(), Vec::new(), Vec::new());
    let (mut col_def_cur, mut col_grp_hid_d, mut row_grp_hid_d) = (0u32, 0usize, 0usize);
    let (mut row_depth, mut row_repeat, mut row_hidden, mut cur_col) = (0usize, 1u64, false, 0u32);
    let (mut row_cells, mut cell_depth, mut cell) = (Vec::new(), 0usize, OdsCellBuf::default());
    let (mut p_depth, mut ann_depth) = (0usize, 0usize);

    scan_xml(xml_bytes, limits.max_xml_depth, |ev, depth| {
        match ev {
            XmlEvent::Start {
                name,
                attrs,
                self_closing,
                ..
            } => {
                let loc = xml_local_name(name);
                if table_depth == 0 {
                    if loc == "table" {
                        let sname = attr_opt(attrs, "name")?
                            .unwrap_or_else(|| alloc::format!("Sheet{}", sheet_counter + 1));
                        let active = only_sheet_index.is_none_or(|w| w == sheet_counter);
                        sheet_counter += 1;
                        if self_closing {
                            if active {
                                sheets.push(SheetData::new(sname));
                            }
                        } else {
                            (table_depth, table_active, cur_name) = (depth, active, sname);
                            cur_cells.clear();
                            merges.clear();
                            hidden_rows.clear();
                            hidden_cols.clear();
                            (cur_max_row, cur_max_col, cur_row) = (0, 0, 0);
                            (col_def_cur, col_grp_hid_d, row_grp_hid_d) = (0, 0, 0);
                        }
                    }
                    return Ok(());
                }
                if !table_active {
                    return Ok(());
                }
                if row_depth == 0 {
                    match loc {
                        "table-column-group" if !self_closing && col_grp_hid_d == 0 => {
                            if attr_opt(attrs, "display")?.as_deref() == Some("false") {
                                col_grp_hid_d = depth;
                            }
                        }
                        "table-row-group" if !self_closing && row_grp_hid_d == 0 => {
                            if attr_opt(attrs, "display")?.as_deref() == Some("false") {
                                row_grp_hid_d = depth;
                            }
                        }
                        "table-column" => {
                            let rep = parse_repeat_attr(attrs, "number-columns-repeated")?;
                            let end_col = advance_empty(col_def_cur, rep, limits.max_cols);
                            if flags.skip_hidden_cols
                                && end_col > col_def_cur
                                && (col_grp_hid_d > 0 || is_ods_hidden_vis(attrs)?)
                            {
                                hidden_cols.push((col_def_cur, end_col - 1));
                            }
                            col_def_cur = end_col;
                        }
                        "table-row" => {
                            let rep = parse_repeat_attr(attrs, "number-rows-repeated")?;
                            let is_hidden = row_grp_hid_d > 0 || is_ods_hidden_vis(attrs)?;
                            if self_closing {
                                let end_row = advance_empty(cur_row, rep, limits.max_rows);
                                if flags.skip_hidden_rows && is_hidden && end_row > cur_row {
                                    hidden_rows.push((cur_row, end_row - 1));
                                }
                                cur_row = end_row;
                            } else {
                                (row_depth, row_repeat, row_hidden, cur_col) =
                                    (depth, rep, is_hidden, 0);
                                row_cells.clear();
                            }
                        }
                        _ => {}
                    }
                    return Ok(());
                }
                if cell_depth == 0 {
                    if loc == "table-cell" || loc == "covered-table-cell" {
                        let rep = parse_repeat_attr(attrs, "number-columns-repeated")?;
                        let cb =
                            OdsCellBuf::from_attrs(attrs, rep, loc == "covered-table-cell", flags)?;
                        if self_closing {
                            finish_ods_cell(
                                &cb,
                                cb.formula.clone(),
                                &mut row_cells,
                                &mut cur_col,
                                &mut total_expanded,
                                &mut total_mat_bytes,
                                limits,
                            )?;
                        } else {
                            (cell_depth, cell) = (depth, cb);
                        }
                    }
                    return Ok(());
                }
                if cell.is_covered || ann_depth > 0 {
                    return Ok(());
                }
                if loc == "annotation" && !self_closing {
                    ann_depth = depth;
                } else if p_depth == 0 && loc == "p" {
                    if self_closing {
                        charge_ods_bytes(
                            &mut total_mat_bytes,
                            core::mem::size_of::<String>(),
                            limits.max_uncompressed_bytes,
                        )?;
                        cell.paragraphs.push(String::new());
                    } else {
                        p_depth = depth;
                        cell.cur_p.clear();
                    }
                } else if p_depth > 0 {
                    match loc {
                        "s" => {
                            let cnt =
                                (attr_u32(attrs, "c").unwrap_or(1) as usize).min(MAX_SPACE_REPEAT);
                            charge_ods_bytes(
                                &mut total_mat_bytes,
                                cnt,
                                limits.max_uncompressed_bytes,
                            )?;
                            for _ in 0..cnt {
                                cell.cur_p.push(' ');
                            }
                        }
                        "tab" => {
                            charge_ods_bytes(
                                &mut total_mat_bytes,
                                1,
                                limits.max_uncompressed_bytes,
                            )?;
                            cell.cur_p.push('\t');
                        }
                        "line-break" => {
                            charge_ods_bytes(
                                &mut total_mat_bytes,
                                1,
                                limits.max_uncompressed_bytes,
                            )?;
                            cell.cur_p.push('\n');
                        }
                        _ => {}
                    }
                }
            }
            XmlEvent::Text { raw, is_cdata }
                if cell_depth > 0 && !cell.is_covered && p_depth > 0 && ann_depth == 0 =>
            {
                let prev = cell.cur_p.len();
                append_xml_text(raw, is_cdata, &mut cell.cur_p)?;
                charge_ods_bytes(
                    &mut total_mat_bytes,
                    cell.cur_p.len().saturating_sub(prev),
                    limits.max_uncompressed_bytes,
                )?;
            }
            XmlEvent::End { .. } => {
                if ann_depth > 0 && depth < ann_depth {
                    ann_depth = 0;
                }
                if p_depth > 0 && depth < p_depth {
                    p_depth = 0;
                    charge_ods_bytes(
                        &mut total_mat_bytes,
                        core::mem::size_of::<String>(),
                        limits.max_uncompressed_bytes,
                    )?;
                    cell.paragraphs.push(core::mem::take(&mut cell.cur_p));
                }
                if cell_depth > 0 && depth < cell_depth {
                    cell_depth = 0;
                    let formula = cell.formula.take();
                    finish_ods_cell(
                        &cell,
                        formula,
                        &mut row_cells,
                        &mut cur_col,
                        &mut total_expanded,
                        &mut total_mat_bytes,
                        limits,
                    )?;
                }
                if row_depth > 0 && depth < row_depth {
                    row_depth = 0;
                    let start_row = cur_row;
                    if row_cells.is_empty() {
                        cur_row = advance_empty(cur_row, row_repeat, limits.max_rows);
                    } else {
                        let rep_m1 =
                            usize::try_from(row_repeat.saturating_sub(1)).unwrap_or(usize::MAX);
                        let row_bytes: usize = row_cells
                            .iter()
                            .map(|(_, cd, _, _)| cell_mem_bytes(&cd.value, cd.formula.as_deref()))
                            .fold(0, usize::saturating_add);
                        let exp_cells = row_cells
                            .len()
                            .checked_mul(rep_m1)
                            .ok_or(SheetError::LimitExceeded("ODS repeated-row overflow"))?;
                        let (rep, end_row) = check_ods_repeat(
                            cur_row,
                            row_repeat,
                            limits.max_rows,
                            exp_cells,
                            row_bytes.checked_mul(rep_m1),
                            &mut total_expanded,
                            &mut total_mat_bytes,
                            limits,
                        )?;
                        for r_off in 0..rep {
                            let r = cur_row + r_off as u32;
                            for (c, cd, rs, cs) in &row_cells {
                                cur_max_row =
                                    cur_max_row.max(r.checked_add(1).ok_or(
                                        SheetError::LimitExceeded("ODS row index overflow"),
                                    )?);
                                cur_max_col = cur_max_col.max(c.checked_add(1).ok_or(
                                    SheetError::LimitExceeded("ODS column index overflow"),
                                )?);
                                cur_cells.insert(CellCoord::new(r, *c), cd.clone());
                                if flags.fill_merged && (*rs > 1 || *cs > 1) {
                                    let br_r = r.saturating_add(*rs - 1);
                                    let br_c = c.saturating_add(*cs - 1);
                                    merges
                                        .push((CellCoord::new(r, *c), CellCoord::new(br_r, br_c)));
                                }
                            }
                        }
                        cur_row = end_row;
                    }
                    if flags.skip_hidden_rows && row_hidden && cur_row > start_row {
                        hidden_rows.push((start_row, cur_row - 1));
                    }
                }
                for dep in [&mut col_grp_hid_d, &mut row_grp_hid_d] {
                    if *dep > 0 && depth < *dep {
                        *dep = 0;
                    }
                }
                if table_depth > 0 && depth < table_depth {
                    table_depth = 0;
                    if table_active {
                        if flags.fill_merged && !merges.is_empty() {
                            apply_merge_ranges(
                                &mut cur_cells,
                                &mut cur_max_row,
                                &mut cur_max_col,
                                &merges,
                                &mut total_mat_bytes,
                                limits.max_uncompressed_bytes,
                                limits,
                            )?;
                        }
                        compact_hidden_ranges(
                            &mut cur_cells,
                            &mut cur_max_row,
                            &mut cur_max_col,
                            &mut hidden_rows,
                            &mut hidden_cols,
                        );
                        sheets.push(SheetData {
                            name: core::mem::take(&mut cur_name),
                            cells: core::mem::take(&mut cur_cells),
                            num_rows: cur_max_row,
                            num_cols: cur_max_col,
                        });
                    }
                }
            }
            XmlEvent::Text { .. } => {}
        }
        Ok(())
    })?;
    Ok(sheets)
}

fn parse_repeat_attr(attrs: &[XmlAttr<'_>], local: &str) -> Result<u64, SheetError> {
    let Some(a) = find_attr(attrs, local) else {
        return Ok(1);
    };
    let n = a
        .decode()?
        .trim()
        .parse::<u64>()
        .map_err(|_| SheetError::InvalidFormat("invalid ODS repeat count"))?;
    (n > 0)
        .then_some(n)
        .ok_or(SheetError::InvalidFormat("ODS repeat count must be >= 1"))
}

#[inline]
fn advance_empty(cur: u32, rep: u64, limit: usize) -> u32 {
    u64::from(cur).saturating_add(rep).min(limit as u64) as u32
}

#[allow(clippy::too_many_arguments)]
fn finish_ods_cell(
    cb: &OdsCellBuf,
    formula: Option<String>,
    row_cells: &mut Vec<(u32, CellData, u32, u32)>,
    cur_col: &mut u32,
    total_expanded: &mut usize,
    total_mat_bytes: &mut usize,
    limits: &SheetLimits,
) -> Result<(), SheetError> {
    if cb.is_covered {
        *cur_col = advance_empty(*cur_col, cb.repeat, limits.max_cols);
        return Ok(());
    }
    let val = decode_ods_cell_value(cb)?;
    if matches!(val, CellValue::Empty) && formula.is_none() {
        *cur_col = advance_empty(*cur_col, cb.repeat, limits.max_cols);
        return Ok(());
    }
    let rep_m1 = usize::try_from(cb.repeat.saturating_sub(1)).unwrap_or(usize::MAX);
    let extra_bytes = cell_mem_bytes(&val, formula.as_deref())
        .checked_mul(rep_m1)
        .and_then(|b| b.checked_add(CELL_OVERHEAD_BYTES));
    let (rep, end_col) = check_ods_repeat(
        *cur_col,
        cb.repeat,
        limits.max_cols,
        usize::try_from(cb.repeat).unwrap_or(usize::MAX),
        extra_bytes,
        total_expanded,
        total_mat_bytes,
        limits,
    )?;
    let cd = CellData {
        value: val,
        formula,
        style_id: None,
    };
    for off in 0..rep {
        row_cells.push((*cur_col + off as u32, cd.clone(), cb.row_span, cb.col_span));
    }
    *cur_col = end_col;
    Ok(())
}

fn decode_ods_cell_value(cb: &OdsCellBuf) -> Result<CellValue, SheetError> {
    let non_empty = |raw: &str, f: fn(&str) -> CellValue| {
        let t = raw.trim();
        if t.is_empty() { CellValue::Empty } else { f(t) }
    };
    match cb.vtype.as_str() {
        "float" | "percentage" | "currency" => {
            let t = cb.val_a.trim();
            if t.is_empty() {
                return Ok(CellValue::Empty);
            }
            if cb.vtype == "float"
                && !t.contains(['.', 'e', 'E'])
                && let Ok(iv) = t.parse::<i64>()
            {
                return Ok(CellValue::Int(iv));
            }
            let f = t
                .parse::<f64>()
                .map_err(|_| SheetError::InvalidFormat("invalid ODS numeric value"))?;
            Ok(if f.is_finite() {
                CellValue::Float(f)
            } else {
                CellValue::Error(String::from("#NUM!"))
            })
        }
        "boolean" => Ok(non_empty(&cb.bool_a, |t| {
            CellValue::Bool(t.eq_ignore_ascii_case("true") || t == "1")
        })),
        "date" => Ok(non_empty(&cb.date_a, |t| {
            parse_iso_date_or_datetime(t).unwrap_or_else(|| CellValue::Str(t.to_string()))
        })),
        "time" => Ok(non_empty(
            &cb.time_a,
            |t| match parse_ods_time_duration_days_checked(t) {
                OdsDuration::Days(d) => CellValue::Float(d),
                OdsDuration::Overflow => CellValue::Error(String::from("#NUM!")),
                OdsDuration::Invalid => CellValue::Str(t.to_string()),
            },
        )),
        "string" => Ok(CellValue::Str(cb.paragraphs.join("\n"))),
        _ if cb.paragraphs.is_empty() => Ok(CellValue::Empty),
        _ => Ok(CellValue::Str(cb.paragraphs.join("\n"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::columnar::ScalarValue;

    #[test]
    fn comment_spoofed_office_spreadsheet_does_not_hijack_sheet_0() {
        let xml = br#"<?xml version="1.0" encoding="UTF-8"?>
<office:document-content>
<!-- <office:spreadsheet><table:table table:name="Fake"><table:table-row><table:table-cell office:value-type="string"><text:p>SPOOFED</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet> -->
<office:body><office:spreadsheet><table:table table:name="Real"><table:table-row><table:table-cell office:value-type="string"><text:p>REAL</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet></office:body>
</office:document-content>"#;
        let lim = SheetLimits::default();
        let (_, batches) = read_ods_batches_bytes_checked(
            xml,
            0,
            "Real",
            false,
            None,
            SheetParseFlags::default(),
            &lim,
            false,
        )
        .unwrap();
        assert_eq!(batches.len(), 1);
        assert_eq!(
            batches[0].columns[0].slice_row_typed_scalar(0),
            ScalarValue::Utf8(String::from("REAL"))
        );
    }

    #[test]
    fn ods_fast_path_enforces_max_xml_depth_and_utf8() {
        let deep_xml = br#"<office:document-content><w1><w2><w3><office:body><office:spreadsheet><table:table table:name="S"><table:table-row><table:table-cell office:value-type="string"><text:p>ok</text:p></table:table-cell></table:table-row></table:table></office:spreadsheet></office:body></w3></w2></w1></office:document-content>"#;
        let lim = SheetLimits {
            max_xml_depth: 8,
            ..SheetLimits::default()
        };
        let res = read_ods_batches_bytes_checked(
            deep_xml,
            0,
            "S",
            false,
            None,
            SheetParseFlags::default(),
            &lim,
            false,
        );
        assert!(matches!(res, Err(SheetError::LimitExceeded(_))));

        let bad_utf8 = b"<office:spreadsheet>\xFF</office:spreadsheet>";
        let res2 = read_ods_batches_bytes_checked(
            bad_utf8,
            0,
            "S",
            false,
            None,
            SheetParseFlags::default(),
            &SheetLimits::default(),
            false,
        );
        assert!(matches!(res2, Err(SheetError::InvalidXml(_))));
    }

    #[test]
    fn ods_open_tag_rejects_missing_ws_and_duplicate_attrs() {
        assert!(
            open_tag(
                br#"<table:table-cell office:value-type="float"office:value="1">"#,
                b"<table:table-cell",
                true,
                |_, _| Some(())
            )
            .is_none()
        );
        assert!(
            open_tag(
                br#"<table:table-cell office:value-type="float" office:value-type="string">"#,
                b"<table:table-cell",
                true,
                |_, _| Some(())
            )
            .is_none()
        );
        assert!(
            open_tag(
                br#"<table:table-cell office:value-type="float" office:value="1">"#,
                b"<table:table-cell",
                true,
                |_, _| Some(())
            )
            .is_some()
        );
    }
}
