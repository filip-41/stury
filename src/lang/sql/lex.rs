//! Zero-panic SQL lexer shared by the analytical SQL compiler (`query-core`) and the SQL DDL
//! schema loader (`__sql_lex`).

use alloc::string::String;
use alloc::vec::Vec;

#[cfg(feature = "query-core")]
pub(crate) use crate::ir::BinaryOp as LexBinOp;
#[cfg(feature = "query-core")]
use crate::ir::EmbedMode;
use crate::lang::CompileErrorKind;
use crate::lang::lex_common::{
    is_ident_cont, is_ident_start, scan_doubled_quote, scan_number_span, scan_while,
    skip_block_comment,
};
#[cfg(feature = "query-core")]
use crate::lang::{DEFAULT_MAX_QUERY_DEPTH, scan_embed};

use super::SqlError;

#[cfg(not(feature = "query-core"))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LexBinOp {
    Div,
    Mod,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
}

#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Tok {
    Ident(String),
    QuotedIdent(String),
    Str(String),
    Int(i64),
    BigInt(u64),
    Float(f64),
    Param(String),
    Embed {
        lang: String,
        body: String,
        target: Option<(String, usize)>,
    },
    LParen,
    RParen,
    LBracket,
    RBracket,
    Comma,
    Dot,
    Semicolon,
    Plus,
    Minus,
    Star,
    Caret,
    IntDiv,
    Arrow1,
    Arrow2,
    FatArrow,
    Concat,
    DoubleColon,
    BinOp(LexBinOp),
    Other(char),
    Eof,
}

impl Tok {
    #[allow(dead_code)]
    #[inline]
    pub(crate) fn ident_str(&self) -> Option<&str> {
        match self {
            Self::Ident(s) | Self::QuotedIdent(s) => Some(s),
            _ => None,
        }
    }
    #[allow(dead_code)]
    #[inline]
    pub(crate) fn kw_str(&self) -> Option<&str> {
        match self {
            Self::Ident(s) => Some(s),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Token {
    pub kind: Tok,
    pub offset: usize,
    #[allow(dead_code)]
    pub end: usize,
}

#[inline]
fn syn(offset: usize, msg: impl Into<String>) -> SqlError {
    SqlError::new(offset, CompileErrorKind::Syntax, msg)
}

#[cfg(feature = "query-core")]
pub(super) fn tokenize(src: &str) -> Result<Vec<Token>, SqlError> {
    tokenize_with_depth(src, DEFAULT_MAX_QUERY_DEPTH)
}

#[cfg(feature = "query-core")]
pub(super) fn tokenize_with_depth(src: &str, max_depth: usize) -> Result<Vec<Token>, SqlError> {
    tokenize_inner(src, false, max_depth)
}

#[allow(dead_code)]
pub(crate) fn tokenize_ddl(src: &str) -> Result<Vec<Token>, SqlError> {
    tokenize_inner(src, true, 0)
}

fn tokenize_inner(src: &str, ddl: bool, _max_depth: usize) -> Result<Vec<Token>, SqlError> {
    let (bytes, n, mut i, mut out) = (src.as_bytes(), src.len(), 0usize, Vec::new());
    while i < n {
        let (b, next) = (bytes[i], bytes.get(i + 1).copied().unwrap_or(0));
        if b.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if b == b'-' && next == b'-' {
            i += 2;
            scan_while(bytes, &mut i, |c| c != b'\n');
            continue;
        }
        if b == b'/' && next == b'*' {
            let start = i;
            i += 2;
            if !skip_block_comment(bytes, &mut i) {
                return Err(syn(start, "unterminated block comment"));
            }
            continue;
        }
        let start = i;
        let kind = if matches!(b, b'\'' | b'"' | b'`') || (ddl && b == b'[') {
            i += 1;
            let s = scan_doubled_quote(src, &mut i, if b == b'[' { b']' } else { b }).ok_or_else(
                || {
                    let w = if b == b'\'' {
                        "string literal"
                    } else {
                        "quoted identifier"
                    };
                    syn(start, alloc::format!("unterminated {w}"))
                },
            )?;
            if b == b'\'' {
                Tok::Str(s)
            } else {
                Tok::QuotedIdent(s)
            }
        } else if b.is_ascii_digit() || (b == b'.' && next.is_ascii_digit()) {
            lex_number(src, bytes, &mut i, start, ddl)?
        } else if is_ident_start(b) {
            i += 1;
            scan_while(bytes, &mut i, is_ident_cont);
            Tok::Ident(String::from(&src[start..i]))
        } else if !ddl && b == b'$' {
            i += 1;
            let pstart = i;
            if bytes.get(i).is_some_and(|&c| is_ident_start(c)) {
                i += 1;
                scan_while(bytes, &mut i, is_ident_cont);
            }
            if bytes.get(i) == Some(&b'$') {
                // Dollar-quoted string literal: `$$...$$` or `$tag$...$tag$`.
                i += 1;
                let delim = &src[start..i];
                let body_start = i;
                let Some(rel) = src[body_start..].find(delim) else {
                    return Err(syn(start, "unterminated dollar-quoted string literal"));
                };
                let body = String::from(&src[body_start..body_start + rel]);
                i = body_start + rel + delim.len();
                Tok::Str(body)
            } else {
                // Positional/named `$param` (including `$1`, `$foo`).
                scan_while(bytes, &mut i, is_ident_cont);
                if i == pstart {
                    return Err(syn(start, "expected parameter name after '$'"));
                } else {
                    Tok::Param(String::from(&src[pstart..i]))
                }
            }
        } else {
            #[cfg(feature = "query-core")]
            if !ddl && b == b'~' {
                let sc = scan_embed(src, start, _max_depth).map_err(|e| {
                    let k = e.kind.map(
                        CompileErrorKind::Syntax,
                        CompileErrorKind::Semantic,
                        CompileErrorKind::Depth,
                    );
                    SqlError::new(e.offset, k, e.message)
                })?;
                let sfx = match sc.explicit_mode {
                    Some(EmbedMode::Scalar) => ":scalar",
                    Some(EmbedMode::Table) => ":table",
                    Some(EmbedMode::Text) => ":text",
                    None => "",
                };
                let lang = if sfx.is_empty() {
                    sc.spec.lang
                } else {
                    alloc::format!("{}{sfx}", sc.spec.lang)
                };
                i = sc.next_pos;
                out.push(Token {
                    kind: Tok::Embed {
                        lang,
                        body: sc.spec.body,
                        target: sc.target_expr.map(|t| (t, sc.target_offset)),
                    },
                    offset: start,
                    end: i,
                });
                continue;
            }
            let (tok, step) = match (b, next) {
                (b'|', b'|') => (Tok::Concat, 2),
                (b':', b':') => (Tok::DoubleColon, 2),
                (b'-', b'>') if bytes.get(i + 2) == Some(&b'>') => (Tok::Arrow2, 3),
                (b'-', b'>') => (Tok::Arrow1, 2),
                (b'/', b'/') => (Tok::IntDiv, 2),
                (b'!', b'=') | (b'<', b'>') => (Tok::BinOp(LexBinOp::Ne), 2),
                (b'<', b'=') => (Tok::BinOp(LexBinOp::Le), 2),
                (b'>', b'=') => (Tok::BinOp(LexBinOp::Ge), 2),
                (b'=', b'=') => (Tok::BinOp(LexBinOp::Eq), 2),
                (b'=', b'>') => (Tok::FatArrow, 2),
                (b'(', _) => (Tok::LParen, 1),
                (b')', _) => (Tok::RParen, 1),
                (b'[', _) => (Tok::LBracket, 1),
                (b']', _) => (Tok::RBracket, 1),
                (b',', _) => (Tok::Comma, 1),
                (b'.', _) => (Tok::Dot, 1),
                (b';', _) => (Tok::Semicolon, 1),
                (b'+', _) => (Tok::Plus, 1),
                (b'-', _) => (Tok::Minus, 1),
                (b'*', _) => (Tok::Star, 1),
                (b'^', _) => (Tok::Caret, 1),
                (b'/', _) => (Tok::BinOp(LexBinOp::Div), 1),
                (b'%', _) => (Tok::BinOp(LexBinOp::Mod), 1),
                (b'=', _) => (Tok::BinOp(LexBinOp::Eq), 1),
                (b'<', _) => (Tok::BinOp(LexBinOp::Lt), 1),
                (b'>', _) => (Tok::BinOp(LexBinOp::Gt), 1),
                _ if ddl => {
                    let ch = src[i..].chars().next().unwrap();
                    (Tok::Other(ch), ch.len_utf8())
                }
                _ => {
                    return Err(syn(
                        start,
                        alloc::format!("unexpected character '{}'", b as char),
                    ));
                }
            };
            i += step;
            tok
        };
        out.push(Token {
            kind,
            offset: start,
            end: i,
        });
    }
    if !ddl {
        out.push(Token {
            kind: Tok::Eof,
            offset: n,
            end: n,
        });
    }
    Ok(out)
}

fn lex_number(
    src: &str,
    bytes: &[u8],
    i: &mut usize,
    start: usize,
    ddl: bool,
) -> Result<Tok, SqlError> {
    if !ddl && bytes[*i] == b'0' && matches!(bytes.get(*i + 1), Some(b'x' | b'X')) {
        *i += 2;
        let hstart = *i;
        scan_while(bytes, i, |c| c.is_ascii_hexdigit());
        return i64::from_str_radix(&src[hstart..*i], 16)
            .map(Tok::Int)
            .map_err(|_| syn(start, "invalid hex integer literal"));
    }
    let is_float = scan_number_span(bytes, i, ddl, !ddl, false).map_err(|msg| syn(start, msg))?;
    let text = &src[start..*i];
    if !is_float && let Ok(v) = text.parse::<i64>() {
        return Ok(Tok::Int(v));
    }
    if !is_float && let Ok(u) = text.parse::<u64>() {
        return Ok(Tok::BigInt(u));
    }
    let msg = if is_float {
        "invalid float literal"
    } else {
        "invalid numeric literal"
    };
    text.parse().map(Tok::Float).map_err(|_| syn(start, msg))
}
