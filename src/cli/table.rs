//! Aligned terminal table renderer (`--table` / `--to table`) with Unicode/ASCII borders,
//! zero-dep CJK/emoji display width, right-aligned numbers, dimmed `null`, `COLUMNS` width
//! clamping, and bounded 256-row width sampling with streaming tail.

#![forbid(unsafe_code)]

use std::borrow::Cow;
use std::env;
use std::fmt::Write as _;

use stury::host::{ByteWrite, IoError};
use stury::model::columnar::{OwnedBatch, ScalarValue};

use super::input::batch_phys;
use super::out::compact_json_scalar;

const SAMPLE_ROWS: usize = 256;
const DEFAULT_COLUMNS: usize = 120;
const MIN_COL_WIDTH: usize = 4;

#[derive(Clone, Copy)]
struct Borders {
    top: (&'static str, &'static str, &'static str),
    mid: (&'static str, &'static str, &'static str),
    bot: (&'static str, &'static str, &'static str),
    h: &'static str,
    v: &'static str,
    ellip: &'static str,
}

const UNICODE_BORDERS: Borders = Borders {
    top: ("┌", "┬", "┐"),
    mid: ("├", "┼", "┤"),
    bot: ("└", "┴", "┘"),
    h: "─",
    v: "│",
    ellip: "…",
};
const ASCII_BORDERS: Borders = Borders {
    top: ("+", "+", "+"),
    mid: ("+", "+", "+"),
    bot: ("+", "+", "+"),
    h: "-",
    v: "|",
    ellip: "...",
};

fn use_unicode_borders() -> bool {
    for var in ["LC_ALL", "LC_CTYPE", "LANG"] {
        if let Ok(val) = env::var(var)
            && !val.is_empty()
        {
            let up = val.to_ascii_uppercase();
            return up.contains("UTF-8") || up.contains("UTF8");
        }
    }
    true
}

fn terminal_width() -> usize {
    env::var("COLUMNS")
        .ok()
        .and_then(|s| s.parse::<usize>().ok())
        .filter(|&w| w >= 20)
        .unwrap_or(DEFAULT_COLUMNS)
}

#[inline]
const fn char_width(ch: char) -> usize {
    match ch as u32 {
        0..=0x1F
        | 0x7F
        | 0x0300..=0x036F
        | 0x1AB0..=0x1AFF
        | 0x1DC0..=0x1DFF
        | 0x20D0..=0x20FF
        | 0xFE20..=0xFE2F
        | 0x200B..=0x200F
        | 0xFE00..=0xFE0F
        | 0xFEFF => 0,
        0x1100..=0x115F
        | 0x2329..=0x232A
        | 0x2E80..=0x303E
        | 0x3040..=0xA4CF
        | 0xAC00..=0xD7A3
        | 0xF900..=0xFAFF
        | 0xFE10..=0xFE19
        | 0xFE30..=0xFE6F
        | 0xFF00..=0xFF60
        | 0xFFE0..=0xFFE6
        | 0x1F300..=0x1FAFF
        | 0x20000..=0x3FFFD => 2,
        _ => 1,
    }
}

pub(crate) fn display_width(s: &str) -> usize {
    s.chars().map(char_width).sum()
}

fn truncate_to_width(s: &str, max_w: usize, ellip: &str) -> String {
    if display_width(s) <= max_w {
        return s.to_owned();
    }
    let ew = display_width(ellip);
    if max_w <= ew {
        return ellip.chars().take(max_w).collect();
    }
    let (target, mut out, mut w) = (max_w - ew, String::new(), 0usize);
    for ch in s.chars() {
        let cw = char_width(ch);
        if w + cw > target {
            break;
        }
        out.push(ch);
        w += cw;
    }
    out.push_str(ellip);
    out
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum CellKind {
    Null,
    Number,
    Bool,
    Text,
}

struct Cell {
    text: String,
    kind: CellKind,
}

fn format_decimal128(value: i128, scale: i8) -> String {
    if scale == 0 || value == 0 {
        return value.to_string();
    }
    if scale < 0 {
        return format!("{value}{}", "0".repeat(scale.unsigned_abs() as usize));
    }
    let (s, sign, digits) = (
        scale as usize,
        if value < 0 { "-" } else { "" },
        value.unsigned_abs().to_string(),
    );
    if digits.len() <= s {
        format!("{sign}0.{}{digits}", "0".repeat(s - digits.len()))
    } else {
        let (hi, lo) = digits.split_at(digits.len() - s);
        format!("{sign}{hi}.{lo}")
    }
}

fn format_cell(v: &ScalarValue) -> Cell {
    let cell = |text: String, kind| Cell { text, kind };
    match v {
        ScalarValue::Null | ScalarValue::Absent => cell("null".into(), CellKind::Null),
        ScalarValue::Bool(b) => cell(if *b { "true" } else { "false" }.into(), CellKind::Bool),
        ScalarValue::Int32(n) => cell(n.to_string(), CellKind::Number),
        ScalarValue::Int64(n) => cell(n.to_string(), CellKind::Number),
        ScalarValue::UInt64(n) => cell(n.to_string(), CellKind::Number),
        ScalarValue::Float64(f) if f.is_finite() => cell(format!("{f}"), CellKind::Number),
        ScalarValue::Float64(_) => cell("null".into(), CellKind::Null),
        ScalarValue::Decimal128 { value, scale, .. } => {
            cell(format_decimal128(*value, *scale), CellKind::Number)
        }
        ScalarValue::Utf8(s) => cell(s.replace('\n', "\\n").replace('\r', "\\r"), CellKind::Text),
        other => cell(compact_json_scalar(other), CellKind::Text),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TableStyle {
    Box,
    Markdown,
}

/// Streaming aligned table writer: buffers up to 256 rows to measure column widths, then
/// flushes header + sampled rows and streams remaining rows in O(1) RAM.
pub(crate) struct TableRenderer {
    headers: Vec<String>,
    widths: Vec<usize>,
    sample: Vec<Vec<Cell>>,
    started: bool,
    total_rows: u64,
    color: bool,
    borders: Borders,
    style: TableStyle,
    max_width: usize,
    show_header: bool,
}

impl TableRenderer {
    #[cfg(test)]
    pub(crate) fn new(headers: Vec<String>, color: bool) -> Self {
        Self::with_options(headers, color, TableStyle::Box, None, true)
    }

    pub(crate) fn with_options(
        headers: Vec<String>,
        color: bool,
        style: TableStyle,
        max_width: Option<usize>,
        show_header: bool,
    ) -> Self {
        let is_md = style == TableStyle::Markdown;
        let widths = headers
            .iter()
            .map(|h| {
                let esc;
                let w = display_width(if is_md {
                    esc = escape_md_cell(h);
                    &esc
                } else {
                    h.as_str()
                });
                if is_md { w.max(3) } else { w }
            })
            .collect();
        let borders = if is_md {
            Borders {
                ellip: "…",
                ..ASCII_BORDERS
            }
        } else if use_unicode_borders() {
            UNICODE_BORDERS
        } else {
            ASCII_BORDERS
        };
        Self {
            headers,
            widths,
            sample: Vec::new(),
            started: false,
            total_rows: 0,
            color: !is_md && color,
            borders,
            style,
            max_width: max_width.unwrap_or(if is_md { usize::MAX } else { terminal_width() }),
            show_header: is_md || show_header,
        }
    }

    pub(crate) fn set_headers(&mut self, headers: Vec<String>) {
        if self.started {
            return;
        }
        let is_md = self.style == TableStyle::Markdown;
        self.widths = headers
            .iter()
            .map(|h| {
                let esc;
                let w = display_width(if is_md {
                    esc = escape_md_cell(h);
                    &esc
                } else {
                    h.as_str()
                });
                if is_md { w.max(3) } else { w }
            })
            .collect();
        self.headers = headers;
    }

    pub(crate) fn push_row(
        &mut self,
        values: &[ScalarValue],
        out: &mut dyn ByteWrite,
    ) -> Result<(), IoError> {
        let is_md = self.style == TableStyle::Markdown;
        let cells: Vec<Cell> = values
            .iter()
            .map(|v| {
                let mut c = format_cell(v);
                if is_md {
                    c.text = escape_md_cell(&c.text).into_owned();
                }
                c
            })
            .collect();
        self.total_rows += 1;
        if self.started {
            return self.write_data_row(&cells, out);
        }
        for (i, c) in cells.iter().enumerate() {
            if i >= self.widths.len() {
                self.headers.push(format!("col_{i}"));
                let hw = display_width(&self.headers[i]);
                self.widths.push(if is_md { hw.max(3) } else { hw });
            }
            self.widths[i] = self.widths[i].max(display_width(&c.text));
        }
        self.sample.push(cells);
        if self.sample.len() >= SAMPLE_ROWS {
            self.flush_header_and_sample(out)?;
        }
        Ok(())
    }

    pub(crate) fn push_batch(
        &mut self,
        batch: &OwnedBatch,
        out: &mut dyn ByteWrite,
    ) -> Result<(), IoError> {
        let mut row = Vec::with_capacity(batch.columns.len());
        for r in 0..batch.len() {
            let p = batch_phys(batch, r);
            row.clear();
            row.extend(batch.columns.iter().map(|c| c.slice_row_typed_scalar(p)));
            self.push_row(&row, out)?;
        }
        Ok(())
    }

    pub(crate) fn finish(mut self, out: &mut dyn ByteWrite) -> Result<(), IoError> {
        let is_md = self.style == TableStyle::Markdown;
        if self.headers.is_empty() && self.sample.is_empty() {
            return if is_md {
                Ok(())
            } else {
                out.write_all(b"(0 rows)\n")
            };
        }
        if !self.started {
            self.flush_header_and_sample(out)?;
        }
        if is_md {
            return Ok(());
        }
        self.write_rule(self.borders.bot, out)?;
        let footer = format!(
            "({} {})\n",
            self.total_rows,
            if self.total_rows == 1 { "row" } else { "rows" }
        );
        if self.color {
            out.write_all(format!("\x1b[2m{footer}\x1b[0m").as_bytes())
        } else {
            out.write_all(footer.as_bytes())
        }
    }

    fn clamp_widths(&mut self) {
        let ncols = self.widths.len();
        if ncols == 0 {
            return;
        }
        let budget = self.max_width.saturating_sub(ncols * 3 + 1);
        let min_w = if budget >= ncols * MIN_COL_WIDTH {
            MIN_COL_WIDTH
        } else {
            (budget / ncols).max(1)
        };
        let mut excess = self
            .widths
            .iter()
            .sum::<usize>()
            .saturating_sub(budget.max(ncols * min_w));
        while excess > 0 {
            let Some((idx, &max_w)) = self.widths.iter().enumerate().max_by_key(|&(_, w)| *w)
            else {
                break;
            };
            if max_w <= min_w {
                break;
            }
            self.widths[idx] -= 1;
            excess -= 1;
        }
    }

    fn flush_header_and_sample(&mut self, out: &mut dyn ByteWrite) -> Result<(), IoError> {
        self.clamp_widths();
        self.started = true;
        if self.style == TableStyle::Markdown {
            self.write_header_row(out)?;
            let mut sep = String::from("|");
            for &w in &self.widths {
                let _ = write!(sep, " {} |", "-".repeat(w.max(3)));
            }
            sep.push('\n');
            out.write_all(sep.as_bytes())?;
        } else {
            self.write_rule(self.borders.top, out)?;
            if self.show_header {
                self.write_header_row(out)?;
                self.write_rule(self.borders.mid, out)?;
            }
        }
        for row in std::mem::take(&mut self.sample) {
            self.write_data_row(&row, out)?;
        }
        Ok(())
    }

    fn write_rule(
        &self,
        (left, mid, right): (&str, &str, &str),
        out: &mut dyn ByteWrite,
    ) -> Result<(), IoError> {
        let mut line = String::from(left);
        for (i, &w) in self.widths.iter().enumerate() {
            if i > 0 {
                line.push_str(mid);
            }
            line.push_str(&self.borders.h.repeat(w + 2));
        }
        let _ = writeln!(line, "{right}");
        out.write_all(line.as_bytes())
    }

    fn write_cells_line<'a>(
        &self,
        out: &mut dyn ByteWrite,
        mut cell_fn: impl FnMut(usize) -> (Cow<'a, str>, Option<&'static str>, bool),
    ) -> Result<(), IoError> {
        let mut line = String::from(self.borders.v);
        for (i, &w) in self.widths.iter().enumerate() {
            let (raw, ansi, right_align) = cell_fn(i);
            let txt = truncate_to_width(&raw, w, self.borders.ellip);
            let pad = " ".repeat(w.saturating_sub(display_width(&txt)));
            line.push(' ');
            if right_align {
                line.push_str(&pad);
            }
            match (self.color, ansi) {
                (true, Some(code)) => {
                    let _ = write!(line, "\x1b[{code}m{txt}\x1b[0m");
                }
                _ => line.push_str(&txt),
            }
            if !right_align {
                line.push_str(&pad);
            }
            let _ = write!(line, " {}", self.borders.v);
        }
        line.push('\n');
        out.write_all(line.as_bytes())
    }

    fn write_header_row(&self, out: &mut dyn ByteWrite) -> Result<(), IoError> {
        let is_md = self.style == TableStyle::Markdown;
        self.write_cells_line(out, |i| {
            let h = self.headers.get(i).map_or("", String::as_str);
            (
                if is_md {
                    escape_md_cell(h)
                } else {
                    Cow::Borrowed(h)
                },
                Some("1;36"),
                false,
            )
        })
    }

    fn write_data_row(&self, cells: &[Cell], out: &mut dyn ByteWrite) -> Result<(), IoError> {
        self.write_cells_line(out, |i| {
            let (text, kind) = cells
                .get(i)
                .map_or(("null", CellKind::Null), |c| (c.text.as_str(), c.kind));
            let ansi = match kind {
                CellKind::Number => Some("33"),
                CellKind::Null => Some("2"),
                CellKind::Bool => Some("35"),
                CellKind::Text => None,
            };
            (Cow::Borrowed(text), ansi, kind == CellKind::Number)
        })
    }
}

/// Projects a slice of [`ScalarValue`] rows into `(column_names, dense_rows)`.
pub(crate) fn project_scalar_rows(
    rows: &[ScalarValue],
    sort_keys: bool,
    expand_lists: bool,
) -> (Vec<String>, Vec<Vec<ScalarValue>>) {
    let items = match rows {
        [ScalarValue::List(es)]
            if !es.is_empty() && es.iter().all(|v| matches!(v, ScalarValue::Struct(_))) =>
        {
            es.as_slice()
        }
        other => other,
    };
    if items.is_empty() {
        return (Vec::new(), Vec::new());
    }
    let has_s = items.iter().any(|v| matches!(v, ScalarValue::Struct(_)));
    let mut names: Vec<String> = Vec::new();
    if has_s {
        for it in items {
            let ks: Vec<&str> = match it {
                ScalarValue::Struct(fs) => fs.iter().map(|(k, _)| k.as_ref()).collect(),
                _ => vec!["value"],
            };
            for k in ks {
                if !names.iter().any(|n| n == k) {
                    names.push(k.to_owned());
                }
            }
        }
        if sort_keys {
            names.sort();
        }
    } else if expand_lists && items.iter().all(|v| matches!(v, ScalarValue::List(_))) {
        let max_c = items
            .iter()
            .filter_map(|v| match v {
                ScalarValue::List(xs) => Some(xs.len()),
                _ => None,
            })
            .max()
            .unwrap_or(1);
        names.extend((0..max_c).map(|i| format!("col_{i}")));
    }
    if names.is_empty() {
        names.push("value".into());
    }
    let list_mode = !has_s && expand_lists && names.first().is_some_and(|n| n == "col_0");
    let projected = items
        .iter()
        .map(|it| match it {
            ScalarValue::Struct(fs) if has_s => names
                .iter()
                .map(|c| {
                    fs.iter()
                        .find(|(k, _)| k.as_ref() == c)
                        .map_or(ScalarValue::Null, |(_, v)| v.clone())
                })
                .collect(),
            other if has_s => names
                .iter()
                .map(|c| {
                    if c == "value" {
                        other.clone()
                    } else {
                        ScalarValue::Null
                    }
                })
                .collect(),
            ScalarValue::List(xs) if list_mode => (0..names.len())
                .map(|i| xs.get(i).cloned().unwrap_or(ScalarValue::Null))
                .collect(),
            other => vec![other.clone()],
        })
        .collect();
    (names, projected)
}

fn escape_md_cell(s: &str) -> Cow<'_, str> {
    if s.contains('|') {
        Cow::Owned(s.replace('|', "\\|"))
    } else {
        Cow::Borrowed(s)
    }
}

/// Renders an arbitrary slice of [`ScalarValue`] rows (structs, lists, or scalars) as an aligned
/// terminal table or GFM Markdown pipe table.
pub(crate) fn write_scalars_as_display_table_styled(
    rows: &[ScalarValue],
    sort_keys: bool,
    color: bool,
    style: TableStyle,
    max_width: Option<usize>,
    show_header: bool,
    out: &mut dyn ByteWrite,
) -> Result<(), IoError> {
    let (names, projected) = project_scalar_rows(rows, sort_keys, true);
    let mut renderer = TableRenderer::with_options(names, color, style, max_width, show_header);
    for row in &projected {
        renderer.push_row(row, out)?;
    }
    renderer.finish(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn table_p2_edge_cases_decimal_nan_clamp_and_ragged() {
        let nan = format_cell(&ScalarValue::Float64(f64::NAN));
        assert_eq!(nan.text, "null");
        assert!(nan.kind == CellKind::Null);

        let dec_neg_scale = format_cell(&ScalarValue::Decimal128 {
            value: 5,
            precision: 10,
            scale: -2,
        });
        assert_eq!(dec_neg_scale.text, "500");

        let dec_zero = format_cell(&ScalarValue::Decimal128 {
            value: 0,
            precision: 10,
            scale: -2,
        });
        assert_eq!(dec_zero.text, "0");

        // Clamping when budget < ncols * MIN_COL_WIDTH still clamps overly wide columns.
        let mut r = TableRenderer::new((0..10).map(|i| format!("c{i}")).collect(), false);
        r.max_width = 40;
        r.widths = vec![50; 10];
        r.clamp_widths();
        assert!(r.widths.iter().all(|&w| w <= 2), "{:?}", r.widths);

        // Ragged short row truncates "null" cleanly to narrow column width.
        let mut r2 = TableRenderer::new(vec!["a".into(), "b".into()], false);
        r2.borders = ASCII_BORDERS;
        r2.widths = vec![1, 1];
        r2.started = true;
        let mut buf = Vec::new();
        r2.write_data_row(&[format_cell(&ScalarValue::Int64(1))], &mut buf)
            .unwrap();
        let line = String::from_utf8(buf).unwrap();
        assert_eq!(line, "| 1 | . |\n");
    }

    #[test]
    fn markdown_table_and_max_width_truncation() {
        let rows = vec![
            ScalarValue::Struct(vec![
                (Box::from("name"), ScalarValue::Utf8("ada|lovelace".into())),
                (
                    Box::from("bio"),
                    ScalarValue::Utf8("first computer programmer".into()),
                ),
            ]),
            ScalarValue::Struct(vec![
                (Box::from("name"), ScalarValue::Utf8("grace".into())),
                (
                    Box::from("bio"),
                    ScalarValue::Utf8("compiler pioneer".into()),
                ),
            ]),
        ];

        let mut md = Vec::new();
        write_scalars_as_display_table_styled(
            &rows,
            false,
            true,
            TableStyle::Markdown,
            None,
            true,
            &mut md,
        )
        .unwrap();
        let md_str = String::from_utf8(md).unwrap();
        assert!(md_str.starts_with("| name"), "{md_str}");
        assert!(md_str.contains("| ---"), "{md_str}");
        assert!(md_str.contains("ada\\|lovelace"), "{md_str}");
        assert!(!md_str.contains("\x1b["), "markdown must not contain ANSI");
        assert!(
            !md_str.contains("rows)"),
            "markdown must not emit row footer"
        );

        // `--max-width` truncates cells on both markdown and box tables.
        let mut md_narrow = Vec::new();
        write_scalars_as_display_table_styled(
            &rows,
            false,
            false,
            TableStyle::Markdown,
            Some(22),
            true,
            &mut md_narrow,
        )
        .unwrap();
        let md_narrow_str = String::from_utf8(md_narrow).unwrap();
        assert!(md_narrow_str.contains('…'), "{md_narrow_str}");
        for line in md_narrow_str.lines() {
            assert!(
                display_width(line) <= 22,
                "markdown line exceeded max_width 22: {line:?}"
            );
        }

        let mut box_narrow = Vec::new();
        write_scalars_as_display_table_styled(
            &rows,
            false,
            false,
            TableStyle::Box,
            Some(22),
            true,
            &mut box_narrow,
        )
        .unwrap();
        let box_narrow_str = String::from_utf8(box_narrow).unwrap();
        assert!(
            box_narrow_str.contains('…') || box_narrow_str.contains("..."),
            "{box_narrow_str}"
        );
        for line in box_narrow_str.lines() {
            if !line.starts_with('(') {
                assert!(
                    display_width(line) <= 22,
                    "box table line exceeded max_width 22: {line:?}"
                );
            }
        }
    }
}
