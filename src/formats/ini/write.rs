//! Streaming INI `FormatWriter` emitting top-level scalars followed by `[section]` blocks.

#![forbid(unsafe_code)]

use alloc::{string::String, vec, vec::Vec};

use super::parse::is_ini_number;
use crate::model::NodeKind;
use crate::model::cst::helpers::{
    LINEAR_NAME_LIMIT, NameIndex, decode_tape_str, define_config_writer, finish_buf_write,
    format_kv_tape_scalar, is_hws,
};
use crate::model::cst::tree::token_flags as TF;
use crate::model::facts::{FactMask, FactStyle};
use crate::model::format::FormatId;
use crate::model::write::{
    collect_kv_entries, emit_comments_with, for_each_obj_pair, present_facts, write_f64_json_bytes,
    write_quoted_escaped_str,
};

pub(crate) fn is_valid_ini_name(name: &str, is_section: bool) -> bool {
    let b = name.as_bytes();
    !b.is_empty()
        && !is_hws(b[0])
        && !is_hws(b[b.len() - 1])
        && (is_section
            || (!matches!(b[0], b'[' | b'#' | b';') && !b.starts_with(&[0xEF, 0xBB, 0xBF])))
        && b.iter().all(|&c| {
            !(c < 0x20 && c != b'\t' || c == 0x7F)
                && if is_section {
                    c != b']'
                } else {
                    !matches!(c, b'=' | b':')
                }
        })
}

pub(crate) fn fmt_ini_f64_body(f: f64) -> Option<Vec<u8>> {
    if !f.is_finite() {
        return None;
    }
    let mut o = Vec::new();
    write_f64_json_bytes(f, &mut o);
    if o == b"-0" {
        o.remove(0);
    }
    Some(o)
}

pub(crate) fn fmt_ini_str_body(s: &str, style: Option<FactStyle>, ascii: bool) -> (u8, Vec<u8>) {
    let b = s.as_bytes();
    let can_sq = b.iter().all(|&c| {
        !(matches!(c, b'\'' | b'\r' | b'\n' | 0x7F)
            || (c < 0x20 && c != b'\t')
            || (ascii && c >= 0x80))
    });
    let need_q = !b.is_empty()
        && (is_hws(b[0])
            || is_hws(b[b.len() - 1])
            || matches!(b[0], b'"' | b'\'')
            || b.iter().any(|&c| {
                c < 0x20
                    || c == 0x7F
                    || matches!(c, b'#' | b';' | b'"' | b'\'' | b'\\')
                    || (ascii && c >= 0x80)
            })
            || matches!(s, "true" | "false")
            || is_ini_number(b).is_some());
    let mut o = Vec::with_capacity(b.len() + 2);
    if style == Some(FactStyle::Single) && can_sq {
        o.push(b'\'');
        o.extend_from_slice(b);
        o.push(b'\'');
        (TF::SINGLE_QUOTED, o)
    } else if style == Some(FactStyle::Double) || need_q {
        write_quoted_escaped_str(b, b'"', ascii, &mut o);
        (TF::DOUBLE_QUOTED, o)
    } else {
        o.extend_from_slice(b);
        (0, o)
    }
}

define_config_writer!(
    IniWriter,
    FormatId::Ini,
    true,
    true,
    |w: &mut IniWriter, tape, facts, out| {
        let nodes = tape.nodes();
        if nodes.first().and_then(|n| n.kind()) != Some(NodeKind::Object) {
            return Err(WriteError::UnsupportedValue("INI root must be an object"));
        }
        let dropped = present_facts(tape, facts) - FactMask::STYLE.union(FactMask::COMMENT);
        type IniEntry = (String, usize, usize, Vec<u8>);
        let (ascii, sort) = (w.opts.ascii, w.opts.sort_keys);
        let (mut sc, mut scalars, mut secs) = (
            Vec::new(),
            Vec::<IniEntry>::new(),
            Vec::<(String, usize, usize, Vec<IniEntry>)>::new(),
        );
        let fmt_v = |vn: usize, sc: &mut Vec<u8>| {
            format_kv_tape_scalar(tape, facts, vn, false, true, sc, |s, st, o| {
                o.extend_from_slice(&fmt_ini_str_body(s, st, ascii).1);
            })
        };
        for_each_obj_pair(tape, 0, |ki, vi| -> Result<(), WriteError> {
            let k = decode_tape_str(tape, ki, &mut sc)?;
            if nodes[vi].kind() == Some(NodeKind::Object) {
                let es = collect_kv_entries(tape, vi, sort, &mut sc, fmt_v)?;
                secs.push((k, ki, vi, es));
            } else {
                scalars.push((k, ki, vi, fmt_v(vi, &mut sc)?));
            }
            Ok(())
        })?;
        let mut sec_idx: Option<NameIndex> = None;
        let has_sec = |idx: &Option<NameIndex>, limit: usize, name: &str| match idx {
            Some(ni) => ni
                .find(name.as_bytes(), |j| secs[j as usize].0.as_bytes())
                .is_some(),
            None => secs[..limit].iter().any(|(p, _, _, _)| p == name),
        };
        for (i, (sn, _, _, es)) in secs.iter().enumerate() {
            if !is_valid_ini_name(sn, true)
                || es.iter().any(|(ek, _, _, _)| !is_valid_ini_name(ek, false))
                || has_sec(&sec_idx, i, sn)
            {
                return Err(WriteError::UnsupportedValue(
                    "invalid or colliding INI key/section",
                ));
            }
            if let Some(ref mut ni) = sec_idx {
                if (i + 1) * 2 > ni.len() {
                    *ni = NameIndex::build(0, i + 1, |j| secs[j as usize].0.as_bytes());
                } else {
                    ni.insert_slot(i as u32, sn.as_bytes());
                }
            } else if i + 1 > LINEAR_NAME_LIMIT {
                sec_idx = Some(NameIndex::build(0, i + 1, |j| {
                    secs[j as usize].0.as_bytes()
                }));
            }
        }
        if scalars
            .iter()
            .any(|(k, _, _, _)| !is_valid_ini_name(k, false) || has_sec(&sec_idx, secs.len(), k))
        {
            return Err(WriteError::UnsupportedValue(
                "invalid or colliding INI key/section",
            ));
        }
        if sort {
            crate::model::sort_by_cold(&mut scalars, &mut |a, b| a.0.cmp(&b.0));
            crate::model::sort_by_cold(&mut secs, &mut |a, b| a.0.cmp(&b.0));
        }
        let sec_ind = if w.opts.compact {
            Vec::new()
        } else if w.opts.tab {
            vec![b'\t']
        } else {
            vec![b' '; usize::from(w.opts.indent)]
        };
        let emit_c = |buf: &mut Vec<u8>, idx: usize, inline: bool, ind: &[u8]| {
            emit_comments_with(
                tape,
                facts,
                idx,
                b"# ",
                &[b"#", b";"],
                inline,
                |o| o.extend_from_slice(ind),
                buf,
            );
        };
        let emit_kv = |buf: &mut Vec<u8>, ind: &[u8], k: &str, ki: usize, vi: usize, v: &[u8]| {
            emit_c(buf, ki, false, ind);
            buf.extend_from_slice(ind);
            buf.extend_from_slice(k.as_bytes());
            buf.extend_from_slice(if v.is_empty() { b" =" } else { b" = " });
            buf.extend_from_slice(v);
            emit_c(buf, vi, true, ind);
            buf.push(b'\n');
        };
        let mut buf = Vec::new();
        emit_c(&mut buf, 0, false, &[]);
        for (k, ki, vi, v) in &scalars {
            emit_kv(&mut buf, &[], k, *ki, *vi, v);
        }
        for (sn, ski, svi, es) in &secs {
            if !buf.is_empty() {
                buf.push(b'\n');
            }
            emit_c(&mut buf, *ski, false, &[]);
            emit_c(&mut buf, *svi, false, &[]);
            buf.push(b'[');
            buf.extend_from_slice(sn.as_bytes());
            buf.extend_from_slice(b"]\n");
            for (ek, eki, evi, ev) in es {
                emit_kv(&mut buf, &sec_ind, ek, *eki, *evi, ev);
            }
        }
        finish_buf_write(&buf, out, &mut w.bytes_written, dropped)
    }
);
