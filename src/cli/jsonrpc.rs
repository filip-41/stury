//! Shared JSON-RPC 2.0 wire framing and envelope helpers for `stury mcp` and `stury lsp`.

#![forbid(unsafe_code)]

use std::io::{self, BufRead, Read, Write};

use stury::model::columnar::ScalarValue as SV;

use super::input::{ReadLineOutcome, read_bounded_line, s_obj, sf, ss};
use super::out::compact_json_scalar;

pub(crate) const MAX_RPC_HEADERS: usize = 64;
pub(crate) const MAX_HEADER_LINE_BYTES: usize = 8192;

pub(crate) const RPC_PARSE_ERROR: i64 = -32700;
pub(crate) const RPC_INVALID_REQUEST: i64 = -32600;
pub(crate) const RPC_METHOD_NOT_FOUND: i64 = -32601;
pub(crate) const RPC_INVALID_PARAMS: i64 = -32602;
pub(crate) const RPC_INTERNAL_ERROR: i64 = -32603;
pub(crate) const RPC_SERVER_OVERLOADED: i64 = -32000;
pub(crate) const RPC_REQUEST_TIMEOUT: i64 = -32001;
pub(crate) const RPC_RESOURCE_NOT_FOUND: i64 = -32002;
pub(crate) const RPC_REQUEST_CANCELLED: i64 = -32800;

#[derive(Debug)]
pub(crate) enum RpcRead {
    Eof,
    Msg(Vec<u8>),
    Err(String),
}

pub(crate) fn s_get<'a>(v: &'a SV, key: &str) -> Option<&'a SV> {
    let SV::Struct(fs) = v else { return None };
    fs.iter()
        .rev()
        .find_map(|(k, val)| (k.as_ref() == key).then_some(val))
}

pub(crate) fn s_str<'a>(v: &'a SV, key: &str) -> Option<&'a str> {
    match s_get(v, key)? {
        SV::Utf8(s) => Some(s),
        _ => None,
    }
}

pub(crate) fn s_i64(v: &SV, key: &str) -> Option<i64> {
    match s_get(v, key)? {
        SV::Int64(n) => Some(*n),
        SV::UInt64(n) => i64::try_from(*n).ok(),
        _ => None,
    }
}

pub(crate) fn s_usize(v: &SV, key: &str) -> Option<usize> {
    s_i64(v, key).and_then(|n| usize::try_from(n).ok())
}

pub(crate) fn s_bool(v: &SV, key: &str) -> Option<bool> {
    match s_get(v, key)? {
        SV::Bool(b) => Some(*b),
        _ => None,
    }
}

pub(crate) fn rpc_ok(id: SV, result: SV) -> String {
    compact_json_scalar(&s_obj(vec![
        ss("jsonrpc", "2.0"),
        sf("id", id),
        sf("result", result),
    ]))
}

pub(crate) fn rpc_err(id: SV, code: i64, msg: &str) -> String {
    let err = s_obj(vec![sf("code", SV::Int64(code)), ss("message", msg)]);
    compact_json_scalar(&s_obj(vec![
        ss("jsonrpc", "2.0"),
        sf("id", id),
        sf("error", err),
    ]))
}

pub(crate) fn rpc_notify(method: &str, params: SV) -> String {
    compact_json_scalar(&s_obj(vec![
        ss("jsonrpc", "2.0"),
        ss("method", method),
        sf("params", params),
    ]))
}

pub(crate) fn write_content_length(w: &mut impl Write, body: &str) -> io::Result<()> {
    write!(w, "Content-Length: {}\r\n\r\n{body}", body.len())?;
    w.flush()
}

/// Trims strictly ASCII optional whitespace (`' '` and `'\t'`), rejecting `'\x0C'` and Unicode spaces.
#[inline]
fn trim_ascii_ows(mut b: &[u8]) -> &[u8] {
    while let Some(&first) = b.first() {
        if first == b' ' || first == b'\t' {
            b = &b[1..];
        } else {
            break;
        }
    }
    while let Some(&last) = b.last() {
        if last == b' ' || last == b'\t' {
            b = &b[..b.len() - 1];
        } else {
            break;
        }
    }
    b
}

#[inline]
fn is_valid_header_line(t: &[u8]) -> bool {
    memchr::memchr(b':', t).is_some_and(|c| {
        c > 0
            && t[..c]
                .iter()
                .all(|&b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    })
}

/// Parses a strict `Content-Length` header value (ASCII digits + optional `' '`/`'\t'` OWS only).
pub(crate) fn parse_cl_header(line: &[u8]) -> Option<Result<usize, ()>> {
    let c = memchr::memchr(b':', line)?;
    line[..c].eq_ignore_ascii_case(b"content-length").then(|| {
        let s = std::str::from_utf8(&line[c + 1..]).map_err(|_| ())?;
        let trimmed = s.trim_matches([' ', '\t']);
        if trimmed.is_empty() || !trimmed.bytes().all(|b| b.is_ascii_digit()) {
            return Err(());
        }
        trimmed.parse::<usize>().map_err(|_| ())
    })
}

/// Reads one JSON-RPC message using strict LSP `Content-Length` framing.
pub(crate) fn read_rpc_message<R: BufRead>(r: &mut R, max_bytes: usize) -> io::Result<RpcRead> {
    let err = |m: String| Ok(RpcRead::Err(m));
    let bad_hdr = || err("Invalid Content-Length header".into());
    loop {
        let line = match read_bounded_line(r, MAX_HEADER_LINE_BYTES, false)? {
            ReadLineOutcome::Eof => return Ok(RpcRead::Eof),
            ReadLineOutcome::TooLarge => return bad_hdr(),
            ReadLineOutcome::Line(l) => l,
        };
        let t = trim_ascii_ows(&line);
        if t.is_empty() {
            continue;
        }
        if !is_valid_header_line(t) {
            return err("Invalid LSP framing: expected header line".into());
        }
        let (mut cl, mut bad, mut hdrs) = (None, false, 1usize);
        let apply = |h: &[u8], cl: &mut Option<usize>, bad: &mut bool| {
            if let Some(res) = parse_cl_header(h) {
                match res {
                    Ok(n) if cl.is_none() || *cl == Some(n) => *cl = Some(n),
                    _ => *bad = true,
                }
            }
        };
        apply(t, &mut cl, &mut bad);
        loop {
            match read_bounded_line(r, MAX_HEADER_LINE_BYTES, false)? {
                ReadLineOutcome::Eof => return Ok(RpcRead::Eof),
                ReadLineOutcome::TooLarge => return bad_hdr(),
                ReadLineOutcome::Line(h) => {
                    let ht = trim_ascii_ows(&h);
                    if ht.is_empty() {
                        break;
                    }
                    hdrs += 1;
                    if hdrs > MAX_RPC_HEADERS || !is_valid_header_line(ht) {
                        return bad_hdr();
                    }
                    apply(ht, &mut cl, &mut bad);
                }
            }
        }
        let Some(clen) = cl.filter(|_| !bad) else {
            return bad_hdr();
        };
        if clen > max_bytes {
            return err(format!("Request exceeds max request bytes ({max_bytes})"));
        }
        let mut body = Vec::with_capacity(clen.min(4096));
        r.take(clen as u64).read_to_end(&mut body)?;
        return Ok(if body.len() < clen {
            RpcRead::Eof
        } else {
            RpcRead::Msg(body)
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn strict_content_length_rejects_plus_and_formfeed() {
        assert_eq!(parse_cl_header(b"Content-Length: 42"), Some(Ok(42)));
        assert_eq!(parse_cl_header(b"Content-Length:\t 0 \t"), Some(Ok(0)));
        assert_eq!(parse_cl_header(b"Content-Length: +5"), Some(Err(())));
        assert_eq!(parse_cl_header(b"Content-Length: -5"), Some(Err(())));
        assert_eq!(parse_cl_header(b"Content-Length: \x0c5"), Some(Err(())));
        assert_eq!(parse_cl_header(b"Content-Length: 1 2"), Some(Err(())));
        assert_eq!(parse_cl_header(b"Content-Length: "), Some(Err(())));
        assert_eq!(parse_cl_header(b"Content-Type: application/json"), None);
    }

    #[test]
    fn lsp_strict_framing_rejects_newline_bad_headers_and_oversized_without_drain() {
        // Reject raw newline JSON under strict LSP mode.
        let mut c = Cursor::new(b"{\"jsonrpc\":\"2.0\"}\n");
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Err(_)
        ));

        // Reject header line 1 exceeding 8192 B immediately.
        let mut huge_hdr = vec![b'X'; 8200];
        huge_hdr.extend_from_slice(b": 1\r\n\r\n");
        let mut c = Cursor::new(huge_hdr);
        assert!(matches!(
            read_rpc_message(&mut c, 1024 * 1024).unwrap(),
            RpcRead::Err(_)
        ));

        // Reject malformed subsequent header line.
        let mut c = Cursor::new(b"Content-Length: 2\r\nnot-a-header\r\n\r\n{}");
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Err(_)
        ));

        // Reject oversized Content-Length immediately without draining body.
        let payload = b"Content-Length: 999999\r\n\r\nhello";
        let mut c = Cursor::new(&payload[..]);
        assert!(matches!(
            read_rpc_message(&mut c, 64).unwrap(),
            RpcRead::Err(_)
        ));
        assert_eq!(
            c.position() as usize,
            b"Content-Length: 999999\r\n\r\n".len(),
            "must NOT drain oversized body under LSP strict mode"
        );

        // Valid Content-Length message succeeds.
        let mut c = Cursor::new(b"Content-Length: 17\r\n\r\n{\"jsonrpc\":\"2.0\"}");
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Msg(_)
        ));

        // Duplicate conflicting Content-Length headers must fail.
        let mut c = Cursor::new(b"Content-Length: 2\r\nContent-Length: 5\r\n\r\n{}");
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Err(_)
        ));

        // Integer overflow in Content-Length must fail cleanly.
        let mut c = Cursor::new(b"Content-Length: 99999999999999999999999999999\r\n\r\n{}");
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Err(_)
        ));

        // Truncated body under Content-Length must not panic or return partial message.
        let mut c = Cursor::new(b"Content-Length: 10\r\n\r\n{}");
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Eof | RpcRead::Err(_)
        ));

        // Too many headers (> MAX_RPC_HEADERS) must fail.
        let mut many_hdrs = Vec::new();
        for i in 0..=MAX_RPC_HEADERS {
            many_hdrs.extend_from_slice(format!("X-H{i}: v\r\n").as_bytes());
        }
        many_hdrs.extend_from_slice(b"Content-Length: 2\r\n\r\n{}");
        let mut c = Cursor::new(many_hdrs);
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Err(_)
        ));

        // Non-UTF-8 Content-Length header value must fail.
        let mut c = Cursor::new(&b"Content-Length: \xff\xfe\r\n\r\n{}"[..]);
        assert!(matches!(
            read_rpc_message(&mut c, 1024).unwrap(),
            RpcRead::Err(_)
        ));
    }
}
