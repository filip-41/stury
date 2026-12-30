//! Single-pass UTF-8 lexer for `sq` (`no_std + alloc`, zero `unsafe`).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::ir::EmbedMode;
use crate::lang::lex_common::{
    Q_SQ, ScannedNum, decode_json_escape, is_ident_cont, is_ident_start, push_utf8_char,
    scan_balanced, scan_doubled_quote, scan_jq_sq_number, scan_while,
};
use crate::lang::scan_embed;

use super::ast::Span;
use super::{SqError, SqErrorKind};

/// Raw chunk of an interpolated `f"..."` / `f'...'` string token.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RawFStrPart {
    Lit(String),
    Expr { src: String, offset: usize },
}

/// Single lexical token produced by [`tokenize`].
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Token {
    pub kind: TokKind,
    pub span: Span,
    /// `true` when at least one `\n` occurred in trivia immediately preceding this token.
    pub newline_before: bool,
    /// `true` when zero whitespace/comments occurred immediately before this token.
    pub adjacent: bool,
}

/// Token discriminant.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum TokKind {
    Int(i64),
    BigInt(String),
    Float(f64),
    Str(String),
    FStr(Vec<RawFStrPart>),
    Regex {
        body: String,
        flags: String,
    },
    Glob(String),
    Peg {
        body: String,
        raw: bool,
    },
    StructPatPrefix,
    Embed {
        lang: String,
        target: Option<String>,
        target_offset: usize,
        mode: EmbedMode,
        raw: bool,
        body: String,
    },
    Ident(String),
    LParen,
    RParen,
    LBracket,
    RBracket,
    LBrace,
    RBrace,
    Comma,
    Semi,
    Colon,
    Dot,
    QDot,
    QBracket,
    DotAt,
    DotAmp,
    DotDotDot,
    Arrow,
    QQ,
    Question,
    Pipe,
    At,
    Amp,
    Eq,
    EqEq,
    BangEq,
    Lt,
    Le,
    Gt,
    Ge,
    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Eof,
}

const HARD_KW: &str = "absent and def elif else false for group if in input is let match not null or same then true where with yield";
const CTX_KW: &str = "order limit offset by into on before after join left_join right_join full_join semi_join anti_join shape source import include as update check nulls asc desc from to set drop rename insert append prepend move merge assert warn over partition rows range groups between unbounded preceding following current row exclude ties no others ignore respect rollup cube grouping_sets";

/// Hard keywords reserved in expression positions (usable after `.` and as object/shape keys).
pub(crate) fn is_hard_keyword(s: &str) -> bool {
    HARD_KW.split(' ').any(|k| k == s)
}

/// Contextual keywords (clause heads, declarations, update/check verbs).
pub(crate) fn is_contextual_keyword(s: &str) -> bool {
    CTX_KW.split(' ').any(|k| k == s)
}

/// Tokenizes `src` into a token vector ending with [`TokKind::Eof`].
pub(crate) fn tokenize(src: &str, file: &str, max_depth: usize) -> Result<Vec<Token>, SqError> {
    Lexer {
        src,
        bytes: src.as_bytes(),
        file,
        i: 0,
        max_depth,
    }
    .run()
}

struct Lexer<'a> {
    src: &'a str,
    bytes: &'a [u8],
    file: &'a str,
    i: usize,
    max_depth: usize,
}

impl<'a> Lexer<'a> {
    #[inline]
    fn err(&self, off: usize, msg: impl Into<String>) -> SqError {
        SqError::at(self.src, self.file, off, SqErrorKind::Syntax, msg)
    }

    #[inline]
    fn peek(&self, delta: usize) -> Option<u8> {
        self.bytes.get(self.i + delta).copied()
    }

    fn run(&mut self) -> Result<Vec<Token>, SqError> {
        let n = self.bytes.len();
        let mut tokens = Vec::with_capacity(n / 4 + 8);
        while self.i < n {
            let trivia_start = self.i;
            let mut newline_before = false;
            while let Some(b) = self.peek(0) {
                match b {
                    b' ' | b'\t' | b'\r' => self.i += 1,
                    b'\n' => {
                        newline_before = true;
                        self.i += 1;
                    }
                    b'#' => scan_while(self.bytes, &mut self.i, |c| c != b'\n'),
                    _ => break,
                }
            }
            if self.i >= n {
                break;
            }
            let (adjacent, start) = (self.i == trivia_start, self.i);
            let kind = self.next_token(start)?;
            tokens.push(Token {
                kind,
                span: Span::new(start, self.i),
                newline_before,
                adjacent,
            });
        }
        tokens.push(Token {
            kind: TokKind::Eof,
            span: Span::new(n, n),
            newline_before: true,
            adjacent: false,
        });
        Ok(tokens)
    }

    fn next_token(&mut self, start: usize) -> Result<TokKind, SqError> {
        use TokKind as T;
        let (b, b1, b2) = (self.bytes[self.i], self.peek(1), self.peek(2));
        match (b, b1, b2) {
            (b'|', Some(b'>'), _) => Err(self.err(
                start,
                "'|>' pipe operator is not supported in sq; use nested calls or 'for' blocks",
            )),
            (b'f', Some(q @ (b'"' | b'\'')), _) => {
                self.i += 2;
                Ok(T::FStr(self.lex_fstring(q, start)?))
            }
            (b'~', _, _) => self.lex_tilde(),
            (q @ (b'"' | b'\''), _, _) => {
                self.i += 1;
                Ok(T::Str(self.lex_string(q, start)?))
            }
            (c, _, _) if c.is_ascii_digit() => self.lex_number(),
            (c, _, _) if is_ident_start(c) => {
                self.i += 1;
                scan_while(self.bytes, &mut self.i, is_ident_cont);
                Ok(T::Ident(String::from(&self.src[start..self.i])))
            }
            _ => {
                let (kind, len) = match (b, b1, b2) {
                    (b'.', Some(b'.'), Some(b'.')) => (T::DotDotDot, 3),
                    (b'.', Some(b'@'), _) => (T::DotAt, 2),
                    (b'.', Some(b'&'), _) => (T::DotAmp, 2),
                    (b'?', Some(b'?'), _) => (T::QQ, 2),
                    (b'?', Some(b'.'), _) => (T::QDot, 2),
                    (b'?', Some(b'['), _) => (T::QBracket, 2),
                    (b'-', Some(b'>'), _) => (T::Arrow, 2),
                    (b'=', Some(b'='), _) => (T::EqEq, 2),
                    (b'!', Some(b'='), _) => (T::BangEq, 2),
                    (b'<', Some(b'='), _) => (T::Le, 2),
                    (b'>', Some(b'='), _) => (T::Ge, 2),
                    (b'!', _, _) => {
                        return Err(self.err(
                            start,
                            "unexpected '!'; use 'not' for boolean negation or '!=' for inequality",
                        ));
                    }
                    (b'(', _, _) => (T::LParen, 1),
                    (b')', _, _) => (T::RParen, 1),
                    (b'[', _, _) => (T::LBracket, 1),
                    (b']', _, _) => (T::RBracket, 1),
                    (b'{', _, _) => (T::LBrace, 1),
                    (b'}', _, _) => (T::RBrace, 1),
                    (b',', _, _) => (T::Comma, 1),
                    (b';', _, _) => (T::Semi, 1),
                    (b':', _, _) => (T::Colon, 1),
                    (b'.', _, _) => (T::Dot, 1),
                    (b'?', _, _) => (T::Question, 1),
                    (b'|', _, _) => (T::Pipe, 1),
                    (b'@', _, _) => (T::At, 1),
                    (b'&', _, _) => (T::Amp, 1),
                    (b'=', _, _) => (T::Eq, 1),
                    (b'<', _, _) => (T::Lt, 1),
                    (b'>', _, _) => (T::Gt, 1),
                    (b'+', _, _) => (T::Plus, 1),
                    (b'-', _, _) => (T::Minus, 1),
                    (b'*', _, _) => (T::Star, 1),
                    (b'/', _, _) => (T::Slash, 1),
                    (b'%', _, _) => (T::Percent, 1),
                    _ => {
                        let ch = self.src[start..].chars().next().unwrap_or('?');
                        return Err(self.err(start, format!("unexpected character '{ch}'")));
                    }
                };
                self.i += len;
                Ok(kind)
            }
        }
    }

    fn lex_string(&mut self, quote: u8, start: usize) -> Result<String, SqError> {
        if quote == b'\'' {
            return scan_doubled_quote(self.src, &mut self.i, b'\'')
                .ok_or_else(|| self.err(start, "unterminated single-quoted string literal"));
        }
        let mut out = String::new();
        while let Some(b) = self.peek(0) {
            if b == b'"' {
                self.i += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.i += 1;
                let pos = self.i;
                out.push(
                    decode_json_escape(self.bytes, &mut self.i, false)
                        .map_err(|msg| self.err(pos, msg))?,
                );
            } else {
                push_utf8_char(self.src, &mut self.i, &mut out);
            }
        }
        Err(self.err(start, "unterminated double-quoted string literal"))
    }

    fn lex_fstring(&mut self, quote: u8, start: usize) -> Result<Vec<RawFStrPart>, SqError> {
        let (mut parts, mut lit) = (Vec::new(), String::new());
        while let Some(b) = self.peek(0) {
            if b == quote {
                if quote == b'\'' && self.peek(1) == Some(b'\'') {
                    lit.push('\'');
                    self.i += 2;
                    continue;
                }
                self.i += 1;
                if !lit.is_empty() {
                    parts.push(RawFStrPart::Lit(lit));
                }
                return Ok(parts);
            }
            if quote == b'"' && b == b'\\' {
                self.i += 1;
                let pos = self.i;
                lit.push(
                    decode_json_escape(self.bytes, &mut self.i, false)
                        .map_err(|msg| self.err(pos, msg))?,
                );
            } else if matches!(b, b'{' | b'}') && self.peek(1) == Some(b) {
                lit.push(b as char);
                self.i += 2;
            } else if b == b'}' {
                return Err(self.err(
                    self.i,
                    "unescaped '}' in f-string (use '}}' for a literal brace)",
                ));
            } else if b == b'{' {
                if !lit.is_empty() {
                    parts.push(RawFStrPart::Lit(core::mem::take(&mut lit)));
                }
                self.i += 1;
                let es = self.i;
                scan_balanced(self.bytes, &mut self.i, (b'{', b'}'), usize::MAX, Q_SQ)
                    .map_err(|_| self.err(es, "unterminated '{...}' interpolation in f-string"))?;
                let expr_src = String::from(&self.src[es..self.i]);
                if expr_src.trim().is_empty() {
                    return Err(self.err(es, "empty interpolation '{}' in f-string"));
                }
                parts.push(RawFStrPart::Expr {
                    src: expr_src,
                    offset: es,
                });
                self.i += 1;
            } else {
                push_utf8_char(self.src, &mut self.i, &mut lit);
            }
        }
        Err(self.err(start, "unterminated f-string literal"))
    }

    fn lex_number(&mut self) -> Result<TokKind, SqError> {
        let start = self.i;
        match scan_jq_sq_number(self.src, &mut self.i, true).map_err(|m| self.err(start, m))? {
            ScannedNum::Int(v) => Ok(TokKind::Int(v)),
            ScannedNum::BigInt(s) => Ok(TokKind::BigInt(s)),
            ScannedNum::Float(f) => Ok(TokKind::Float(f)),
        }
    }

    fn lex_tilde(&mut self) -> Result<TokKind, SqError> {
        let start = self.i;
        match (self.peek(1), self.peek(2)) {
            (Some(kind @ (b'r' | b'g')), Some(b'/')) => self.lex_regex_or_glob(kind, start),
            (Some(b'p'), Some(b'{')) => {
                self.i += 3;
                Ok(TokKind::StructPatPrefix)
            }
            _ => {
                let is_peg = self.src[start..].starts_with("~peg")
                    && matches!(self.peek(4), Some(b'{' | b'#'));
                let sc = scan_embed(self.src, start, self.max_depth).map_err(|e| {
                    let k = e
                        .kind
                        .map(SqErrorKind::Syntax, SqErrorKind::Embed, SqErrorKind::Depth);
                    SqError::at(self.src, self.file, e.offset, k, e.message)
                })?;
                self.i = sc.next_pos;
                Ok(if is_peg {
                    TokKind::Peg {
                        body: sc.spec.body,
                        raw: sc.spec.raw,
                    }
                } else {
                    TokKind::Embed {
                        lang: sc.spec.lang,
                        target: sc.target_expr,
                        target_offset: sc.target_offset,
                        mode: sc.spec.mode,
                        raw: sc.spec.raw,
                        body: sc.spec.body,
                    }
                })
            }
        }
    }

    fn lex_regex_or_glob(&mut self, kind: u8, start: usize) -> Result<TokKind, SqError> {
        self.i += 3;
        let (mut body, mut in_class, mut class_start, mut closed) =
            (String::new(), false, None::<usize>, false);
        while let Some(b) = self.peek(0) {
            if b == b'\\' && self.peek(1).is_some() {
                if self.peek(1) == Some(b'/') {
                    body.push('/');
                    self.i += 2;
                } else {
                    if kind == b'r' {
                        body.push('\\');
                        self.i += 1;
                    }
                    push_utf8_char(self.src, &mut self.i, &mut body);
                }
                continue;
            }
            if b == b'/' && !in_class {
                self.i += 1;
                closed = true;
                break;
            }
            if kind == b'r' {
                if !in_class && b == b'[' {
                    in_class = true;
                    class_start = Some(body.len());
                } else if in_class && b == b']' {
                    let is_literal_first = class_start.is_some_and(|cs| {
                        body.len() == cs + 1
                            || (body.len() == cs + 2 && body.as_bytes().get(cs + 1) == Some(&b'^'))
                    });
                    if !is_literal_first {
                        in_class = false;
                        class_start = None;
                    }
                }
            }
            push_utf8_char(self.src, &mut self.i, &mut body);
        }
        if !closed {
            return Err(self.err(
                start,
                if kind == b'r' {
                    "unterminated ~r/.../ regex literal"
                } else {
                    "unterminated ~g/.../ glob literal"
                },
            ));
        }
        if kind == b'g' {
            return Ok(TokKind::Glob(body));
        }
        let fstart = self.i;
        while let Some(f) = self.peek(0).filter(u8::is_ascii_alphabetic) {
            if !matches!(f, b'i' | b'm' | b's' | b'x') {
                return Err(self.err(
                    self.i,
                    format!(
                        "unknown regex flag '{}'; valid flags are i, m, s, x",
                        f as char
                    ),
                ));
            }
            self.i += 1;
        }
        Ok(TokKind::Regex {
            body,
            flags: String::from(&self.src[fstart..self.i]),
        })
    }
}
