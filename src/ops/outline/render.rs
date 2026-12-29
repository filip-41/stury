//! Budget-enforcing text and JSON renderers for [`OutlineReport`].

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::Write as _;

use super::{
    OutlineColumn, OutlineEntry, OutlineKind, OutlineReport, push_json_str, truncate_to_utf8_budget,
};

fn format_header(rep: &OutlineReport) -> String {
    let mut h = String::new();
    match rep.kind {
        OutlineKind::Table => {
            let rows = rep
                .record_count
                .map_or_else(|| String::from("?"), |r| format!("{r}"));
            let partial = if rep.record_count_partial { "+" } else { "" };
            let cols = rep.column_count.unwrap_or(rep.columns.len() as u64);
            let _ = write!(
                h,
                "{} table ({rows}{partial} rows, {cols} cols)",
                rep.format
            );
            if let Some(sr) = rep.sampled_rows {
                let _ = write!(h, " [sampled {sr}]");
            }
        }
        OutlineKind::Stream => {
            let docs = rep
                .record_count
                .map_or_else(|| String::from("?"), |d| format!("{d}"));
            let partial = if rep.record_count_partial { "+" } else { "" };
            let _ = write!(h, "{} stream ({docs}{partial} docs", rep.format);
            if let Some(rt) = &rep.root_type {
                let _ = write!(h, ", {rt}");
            }
            h.push(')');
        }
        OutlineKind::Tree => {
            h.push_str(&rep.format);
            h.push_str(" (");
            if let Some(b) = rep.byte_len {
                let _ = write!(h, "{b} B");
                if rep.root_type.is_some() {
                    h.push_str(", ");
                }
            }
            if let Some(rt) = &rep.root_type {
                h.push_str(rt);
            }
            h.push(')');
        }
    }
    if rep.truncated {
        h.push_str(" [truncated]");
    }
    h
}

fn format_entry_line(e: &OutlineEntry) -> String {
    let mut line = String::new();
    let indent = e.depth.min(6) * 2;
    for _ in 0..indent {
        line.push(' ');
    }
    line.push_str(&e.path);
    line.push_str(": ");
    line.push_str(&e.value_type);
    if let Some(c) = e.count {
        match e.value_type.as_str() {
            "object" => {
                let _ = write!(line, "{{{c}}}");
            }
            "array" => {
                let _ = write!(line, "[{c}]");
            }
            _ => {
                let _ = write!(line, " ({c})");
            }
        }
    }
    if let Some(pv) = &e.preview {
        line.push_str(" = ");
        line.push_str(pv);
    } else if !e.samples.is_empty() {
        line.push_str(" samples=[");
        line.push_str(&e.samples.join(", "));
        line.push(']');
    }
    if e.omitted_children > 0 {
        let _ = write!(line, " (+{} more)", e.omitted_children);
    }
    line
}

fn format_column_line(c: &OutlineColumn, denom: Option<u64>) -> String {
    let mut line = format!("  {}: {}", c.name, c.col_type);
    if let Some(r) = denom
        && r > 0
    {
        let pct = (c.null_count.saturating_mul(100)) / r;
        let _ = write!(line, " null={}/{r} ({pct}%)", c.null_count);
    } else if c.null_count > 0 {
        let _ = write!(line, " null={}", c.null_count);
    }
    if !c.samples.is_empty() {
        line.push_str(" samples=[");
        line.push_str(&c.samples.join(", "));
        line.push(']');
    }
    line
}

pub(crate) fn render_text_with_meta(rep: &OutlineReport, budget: usize) -> (String, bool) {
    #[cfg(feature = "fmt-markdown")]
    if let Some(ref md) = rep.md_outline {
        return super::markdown::render_markdown_text(md, budget);
    }
    if budget == 0 {
        let trunc =
            rep.truncated || rep.omitted > 0 || !rep.entries.is_empty() || !rep.columns.is_empty();
        return (String::new(), trunc);
    }
    let null_denom = rep.sampled_rows.or(rep.record_count);
    let mut lines: Vec<String> = Vec::new();
    lines.push(format_header(rep));
    match rep.kind {
        OutlineKind::Table => {
            for col in &rep.columns {
                lines.push(format_column_line(col, null_denom));
            }
        }
        OutlineKind::Tree | OutlineKind::Stream => {
            for e in &rep.entries {
                lines.push(format_entry_line(e));
            }
        }
    }

    let total_items = lines.len() - 1;
    let marker_for = |shown: usize| -> Option<String> {
        let omitted = (total_items.saturating_sub(shown) as u64).saturating_add(rep.omitted);
        if omitted > 0 || rep.truncated {
            if omitted > 0 {
                Some(format!("... +{omitted} more"))
            } else {
                Some(String::from("... truncated"))
            }
        } else {
            None
        }
    };

    // Cumulative byte lengths for O(N) + O(log N) prefix sizing (no quadratic rebuilds).
    let mut cum: Vec<usize> = Vec::with_capacity(lines.len());
    let mut acc = 0usize;
    for (i, line) in lines.iter().enumerate() {
        if i > 0 {
            acc = acc.saturating_add(1);
        }
        acc = acc.saturating_add(line.len());
        cum.push(acc);
    }

    let fits = |keep: usize| -> bool {
        let base = cum[keep];
        match marker_for(keep) {
            Some(m) => base.saturating_add(1).saturating_add(m.len()) <= budget,
            None => base <= budget,
        }
    };

    if fits(total_items) {
        let mut out = lines.join("\n");
        let mut trunc = rep.truncated || rep.omitted > 0;
        if let Some(m) = marker_for(total_items) {
            out.push('\n');
            out.push_str(&m);
            trunc = true;
        }
        return (out, trunc);
    }

    // Binary search largest `keep` in 0..=total_items that fits within `budget`.
    let mut lo = 0usize;
    let mut hi = total_items;
    let mut best: Option<usize> = None;
    while lo <= hi {
        let mid = lo + (hi - lo) / 2;
        if fits(mid) {
            best = Some(mid);
            if mid == total_items {
                break;
            }
            lo = mid + 1;
        } else if mid == 0 {
            break;
        } else {
            hi = mid - 1;
        }
    }

    if let Some(keep) = best {
        let mut out = String::with_capacity(cum[keep].min(budget));
        for (i, l) in lines[..=keep].iter().enumerate() {
            if i > 0 {
                out.push('\n');
            }
            out.push_str(l);
        }
        if let Some(m) = marker_for(keep) {
            out.push('\n');
            out.push_str(&m);
        }
        return (out, true);
    }

    let fallback_omitted = (total_items as u64).saturating_add(rep.omitted);
    let fallback = if fallback_omitted > 0 {
        format!("... +{fallback_omitted} more")
    } else {
        String::from("... truncated")
    };
    if fallback.len() <= budget {
        return (fallback, true);
    }
    (truncate_to_utf8_budget("...", budget), true)
}

fn build_json(
    rep: &OutlineReport,
    keep: usize,
    include_samples: bool,
    include_preview: bool,
    force_truncated: bool,
) -> String {
    let total_items = if rep.kind == OutlineKind::Table {
        rep.columns.len()
    } else {
        rep.entries.len()
    };
    let omitted = (total_items.saturating_sub(keep) as u64).saturating_add(rep.omitted);
    let truncated = force_truncated || rep.truncated || omitted > 0;

    let mut out = String::new();
    out.push_str("{\"format\":");
    push_json_str(&mut out, &rep.format);
    out.push_str(",\"kind\":");
    push_json_str(&mut out, rep.kind.as_str());
    if let Some(b) = rep.byte_len {
        let _ = write!(out, ",\"bytes\":{b}");
    }
    if let Some(r) = rep.record_count {
        let key = if rep.kind == OutlineKind::Table {
            "rows"
        } else {
            "docs"
        };
        let _ = write!(out, ",\"{key}\":{r}");
    }
    if rep.record_count_partial {
        out.push_str(",\"partial\":true");
    }
    if let Some(sr) = rep.sampled_rows {
        let _ = write!(out, ",\"sampled_rows\":{sr}");
    }
    if let Some(ref rt) = rep.root_type {
        out.push_str(",\"root_type\":");
        push_json_str(&mut out, rt);
    }
    if let Some(cc) = rep.column_count {
        let _ = write!(out, ",\"column_count\":{cc}");
    }
    if rep.kind == OutlineKind::Table {
        out.push_str(",\"columns\":[");
        for (i, c) in rep.columns.iter().take(keep).enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str("{\"name\":");
            push_json_str(&mut out, &c.name);
            out.push_str(",\"type\":");
            push_json_str(&mut out, &c.col_type);
            let _ = write!(out, ",\"nulls\":{}", c.null_count);
            if include_samples && !c.samples.is_empty() {
                out.push_str(",\"samples\":[");
                for (si, s) in c.samples.iter().enumerate() {
                    if si > 0 {
                        out.push(',');
                    }
                    push_json_str(&mut out, s);
                }
                out.push(']');
            }
            out.push('}');
        }
        out.push(']');
    } else {
        out.push_str(",\"entries\":[");
        for (i, e) in rep.entries.iter().take(keep).enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str("{\"path\":");
            push_json_str(&mut out, &e.path);
            out.push_str(",\"type\":");
            push_json_str(&mut out, &e.value_type);
            if let Some(c) = e.count {
                let _ = write!(out, ",\"count\":{c}");
            }
            if include_preview && let Some(ref pv) = e.preview {
                out.push_str(",\"preview\":");
                push_json_str(&mut out, pv);
            }
            if include_samples && !e.samples.is_empty() {
                out.push_str(",\"samples\":[");
                for (si, s) in e.samples.iter().enumerate() {
                    if si > 0 {
                        out.push(',');
                    }
                    push_json_str(&mut out, s);
                }
                out.push(']');
            }
            if e.omitted_children > 0 {
                let _ = write!(out, ",\"omitted\":{}", e.omitted_children);
            }
            out.push('}');
        }
        out.push(']');
    }
    let _ = write!(out, ",\"omitted\":{omitted},\"truncated\":{truncated}}}");
    out
}

pub(crate) fn render_json_with_meta(rep: &OutlineReport, budget: usize) -> (String, bool) {
    #[cfg(feature = "fmt-markdown")]
    if let Some(ref md) = rep.md_outline {
        return super::markdown::render_markdown_json(md, budget);
    }
    if budget == 0 {
        let trunc =
            rep.truncated || rep.omitted > 0 || !rep.entries.is_empty() || !rep.columns.is_empty();
        return (String::new(), trunc);
    }
    if budget == 1 {
        return (String::from(" "), true);
    }

    let total_items = if rep.kind == OutlineKind::Table {
        rep.columns.len()
    } else {
        rep.entries.len()
    };

    let full = build_json(rep, total_items, true, true, false);
    if full.len() <= budget {
        return (full, rep.truncated || rep.omitted > 0);
    }

    let mut fallback_empty: Option<String> = None;
    for (inc_samples, inc_preview) in [(true, true), (false, true), (false, false)] {
        let mut lo = 0usize;
        let mut hi = total_items;
        let mut best: Option<(usize, String)> = None;
        while lo <= hi {
            let mid = lo + (hi - lo) / 2;
            let force_trunc = !inc_samples || !inc_preview || mid < total_items;
            let cand = build_json(rep, mid, inc_samples, inc_preview, force_trunc);
            if cand.len() <= budget {
                best = Some((mid, cand));
                if mid == total_items {
                    break;
                }
                lo = mid + 1;
            } else if mid == 0 {
                break;
            } else {
                hi = mid - 1;
            }
        }
        if let Some((mid, s)) = best {
            if mid > 0 {
                return (s, true);
            }
            fallback_empty = Some(s);
        }
    }
    if let Some(s) = fallback_empty {
        return (s, true);
    }

    let mut small = String::from("{\"format\":");
    push_json_str(&mut small, &rep.format);
    small.push_str(",\"truncated\":true}");
    if small.len() <= budget {
        return (small, true);
    }
    let tiny = "{\"truncated\":true}";
    if tiny.len() <= budget {
        return (String::from(tiny), true);
    }
    (String::from("{}"), true)
}
