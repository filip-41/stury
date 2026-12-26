//! Full jq 1.8.2 lexer with UTF-8 BOM stripping, `\`-continued `#` comments, nested string
//! interpolation `"\(expr)"`, `@format`, `.@fact`/`.&attr`, and `~lang{...}` / `~lang#{...}#`.

use alloc::string::String;
use alloc::{format, vec::Vec};

use crate::ir::{EmbedMode, JqBinOp};
use crate::lang::lex_common::{
    ScannedNum, decode_json_escape, is_ident_cont, is_ident_start, push_utf8_char,
    scan_jq_sq_number, scan_while,
};
use crate::lang::scan_embed;

use super::ast::UpdateOp;
use super::{JqError, JqErrorKind};

/// Lexer token with starting and ending byte offsets.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Token {
    pub kind: Tok,
    pub offset: usize,
    pub end: usize,
}

/// Token discriminant.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Tok {
    LParen,
    RParen,
    LBracket,
    RBracket,
    LBrace,
    RBrace,
    Pipe,
    Comma,
    Semi,
    Colon,
    Dot,
    DotDot,
    Question,
    Alt,
    AltPattern,
    Update(UpdateOp),
    Op(JqBinOp),
    Minus,
    As,
    Def,
    If,
    Then,
    Elif,
    Else,
    End,
    And,
    Or,
    Reduce,
    Foreach,
    Try,
    Catch,
    Label,
    Break,
    Import,
    Include,
    Module,
    True,
    False,
    Null,
    Int(i64),
    BigInt(String),
    Float(f64),
    Str(String),
    StrStart(String),
    StrMid(String),
    StrEnd(String),
    Ident(String),
    Field(String),
    FactField(String),
    FactDynOpen,
    AttrField(String),
    AttrDynOpen,
    Var(String),
    Loc,
    Format(String),
    Embed(String, String, EmbedMode, bool),
    Eof,
}

const KEYWORDS: &[(&str, Tok)] = &[
    ("as", Tok::As),
    ("def", Tok::Def),
    ("if", Tok::If),
    ("then", Tok::Then),
    ("elif", Tok::Elif),
    ("else", Tok::Else),
    ("end", Tok::End),
    ("and", Tok::And),
    ("or", Tok::Or),
    ("reduce", Tok::Reduce),
    ("foreach", Tok::Foreach),
    ("try", Tok::Try),
    ("catch", Tok::Catch),
    ("label", Tok::Label),
    ("break", Tok::Break),
    ("import", Tok::Import),
    ("include", Tok::Include),
    ("module", Tok::Module),
    ("true", Tok::True),
    ("false", Tok::False),
    ("null", Tok::Null),
];

impl Tok {
    pub(crate) fn as_keyword(&self) -> Option<&'static str> {
        KEYWORDS.iter().find(|(_, t)| t == self).map(|(k, _)| *k)
    }
}

struct Lexer<'a> {
    src: &'a str,
    bytes: &'a [u8],
    file: &'a str,
    i: usize,
    max_depth: usize,
    interp_depths: Vec<usize>,
}

impl<'a> Lexer<'a> {
    #[inline]
    fn syn(&self, off: usize, msg: impl Into<String>) -> JqError {
        JqError::at(self.src, self.file, off, JqErrorKind::Syntax, msg)
    }

    #[inline]
    fn byte(&self, delta: usize) -> u8 {
        self.bytes.get(self.i + delta).copied().unwrap_or(0)
    }

    fn take_qualified_ident(&mut self) -> String {
        let start = self.i;
        scan_while(self.bytes, &mut self.i, is_ident_cont);
        while self.i + 2 < self.bytes.len()
            && self.bytes[self.i] == b':'
            && self.bytes[self.i + 1] == b':'
            && is_ident_start(self.bytes[self.i + 2])
        {
            self.i += 2;
            scan_while(self.bytes, &mut self.i, is_ident_cont);
        }
        String::from(&self.src[start..self.i])
    }

    fn interp_piece(
        &mut self,
        start: usize,
        on_cont: fn(String) -> Tok,
        on_end: fn(String) -> Tok,
    ) -> Result<Tok, JqError> {
        let (piece, continued) = self.lex_string_piece(start)?;
        if !continued {
            return Ok(on_end(piece));
        }
        if self.interp_depths.len() >= self.max_depth {
            return Err(JqError::at(
                self.src,
                self.file,
                start,
                JqErrorKind::Depth,
                "string interpolation nesting limit exceeded",
            ));
        }
        self.interp_depths.push(0);
        Ok(on_cont(piece))
    }

    fn lex_dot(&mut self, start: usize, next: u8, after: u8) -> Result<Tok, JqError> {
        if next == b'.' {
            self.i += 2;
            return Ok(Tok::DotDot);
        }
        if next == b'@' {
            if after == b'(' {
                self.i += 3;
                return Ok(Tok::FactDynOpen);
            }
            if is_ident_cont(after) {
                let mut j = self.i + 2;
                scan_while(self.bytes, &mut j, is_ident_cont);
                let name = &self.src[self.i + 2..j];
                if self.bytes[j..].iter().find(|&&c| !c.is_ascii_whitespace()) == Some(&b'"') {
                    self.i += 1;
                    return Ok(Tok::Dot);
                }
                if !super::is_known_fact(name) {
                    return Err(self.syn(start, format!("unknown fact .@{name}")));
                }
                self.i = j;
                return Ok(Tok::FactField(String::from(name)));
            }
        }
        if next == b'&' {
            if after == b'[' {
                self.i += 3;
                return Ok(Tok::AttrDynOpen);
            }
            if after == b'"' {
                self.i += 3;
                let (name, continued) = self.lex_string_piece(start)?;
                if continued {
                    return Err(self.syn(
                        start,
                        "string interpolation is not allowed in .&\"attr\" (use .&[...])",
                    ));
                }
                return Ok(Tok::AttrField(name));
            }
            if is_ident_start(after) {
                self.i += 2;
                let s = self.i;
                scan_while(self.bytes, &mut self.i, |c| {
                    is_ident_cont(c) || c == b':' || c == b'-'
                });
                return Ok(Tok::AttrField(String::from(&self.src[s..self.i])));
            }
        }
        self.i += 1;
        if is_ident_start(next) {
            let s = self.i;
            scan_while(self.bytes, &mut self.i, is_ident_cont);
            return Ok(Tok::Field(String::from(&self.src[s..self.i])));
        }
        Ok(Tok::Dot)
    }

    fn lex_number(&mut self, start: usize) -> Result<Tok, JqError> {
        match scan_jq_sq_number(self.src, &mut self.i, false).map_err(|m| self.syn(start, m))? {
            ScannedNum::Int(v) => Ok(Tok::Int(v)),
            ScannedNum::BigInt(s) => Ok(Tok::BigInt(s)),
            ScannedNum::Float(f) => Ok(Tok::Float(f)),
        }
    }

    fn lex_string_piece(&mut self, str_start: usize) -> Result<(String, bool), JqError> {
        let mut out = String::new();
        while self.i < self.bytes.len() {
            match self.bytes[self.i] {
                b'"' => {
                    self.i += 1;
                    return Ok((out, false));
                }
                0..=0x1F => {
                    return Err(self.syn(
                        self.i,
                        "Invalid string: control characters from U+0000 through U+001F must be escaped",
                    ));
                }
                b'\\' => {
                    let esc_off = self.i;
                    self.i += 1;
                    if self.bytes.get(self.i) == Some(&b'(') {
                        self.i += 1;
                        return Ok((out, true));
                    }
                    let ch = decode_json_escape(self.bytes, &mut self.i, true)
                        .map_err(|msg| self.syn(esc_off, msg))?;
                    out.push(ch);
                }
                _ => push_utf8_char(self.src, &mut self.i, &mut out),
            }
        }
        Err(self.syn(str_start, "unterminated string literal"))
    }

    fn lex_embed(&mut self) -> Result<Tok, JqError> {
        let sc = scan_embed(self.src, self.i, self.max_depth).map_err(|e| {
            let k = e
                .kind
                .map(JqErrorKind::Syntax, JqErrorKind::Embed, JqErrorKind::Depth);
            JqError::at(self.src, self.file, e.offset, k, e.message)
        })?;
        if sc.target_expr.is_some() {
            return Err(self.syn(
                sc.target_offset,
                format!(
                    "~{}(target){{...}} is not supported in jq; use `expr | ~{}{{...}}`",
                    sc.lang, sc.lang
                ),
            ));
        }
        self.i = sc.next_pos;
        Ok(Tok::Embed(sc.lang, sc.body, sc.mode, sc.raw))
    }

    fn run(mut self) -> Result<Vec<Token>, JqError> {
        let mut out = Vec::with_capacity((self.bytes.len() / 3).max(8));
        while self.i < self.bytes.len() {
            if self.bytes[self.i].is_ascii_whitespace() {
                self.i += 1;
                continue;
            }
            if self.bytes[self.i] == b'#' {
                self.i += 1;
                while self.i < self.bytes.len() {
                    match (self.byte(0), self.byte(1), self.byte(2)) {
                        (b'\n', _, _) => {
                            self.i += 1;
                            break;
                        }
                        (b'\r', b'\n', _) => {
                            self.i += 2;
                            break;
                        }
                        (b'\\', b'\\' | b'\n', _) => self.i += 2,
                        (b'\\', b'\r', b'\n') => self.i += 3,
                        _ => self.i += 1,
                    }
                }
                continue;
            }

            let start = self.i;
            let (b, next, after) = (self.byte(0), self.byte(1), self.byte(2));
            let kind = if b == b')'
                && let Some(depth) = self.interp_depths.last_mut()
            {
                self.i += 1;
                if *depth == 0 {
                    self.interp_depths.pop();
                    self.interp_piece(start, Tok::StrMid, Tok::StrEnd)?
                } else {
                    *depth -= 1;
                    Tok::RParen
                }
            } else if b == b'('
                && let Some(depth) = self.interp_depths.last_mut()
            {
                *depth += 1;
                self.i += 1;
                Tok::LParen
            } else if b == b'"' {
                self.i += 1;
                self.interp_piece(start, Tok::StrStart, Tok::Str)?
            } else if b.is_ascii_digit() || (b == b'.' && next.is_ascii_digit()) {
                self.lex_number(start)?
            } else if b == b'~' && is_ident_start(next) {
                self.lex_embed()?
            } else if b == b'.' {
                self.lex_dot(start, next, after)?
            } else if b == b'@' && is_ident_cont(next) {
                self.i += 1;
                let s = self.i;
                scan_while(self.bytes, &mut self.i, is_ident_cont);
                Tok::Format(String::from(&self.src[s..self.i]))
            } else if b == b'$' && is_ident_start(next) {
                self.i += 1;
                let name = self.take_qualified_ident();
                if name == "__loc__" {
                    Tok::Loc
                } else {
                    Tok::Var(name)
                }
            } else if is_ident_start(b) {
                let name = self.take_qualified_ident();
                KEYWORDS
                    .iter()
                    .find(|(k, _)| *k == name)
                    .map_or(Tok::Ident(name), |(_, t)| t.clone())
            } else {
                use {JqBinOp as B, UpdateOp as U};
                let (tok, len) = match (b, next, after) {
                    (b'?', b'/', b'/') => (Tok::AltPattern, 3),
                    (b'/', b'/', b'=') => (Tok::Update(U::Alt), 3),
                    (b'/', b'/', _) => (Tok::Alt, 2),
                    (b'|', b'=', _) => (Tok::Update(U::Modify), 2),
                    (b'+', b'=', _) => (Tok::Update(U::Add), 2),
                    (b'-', b'=', _) => (Tok::Update(U::Sub), 2),
                    (b'*', b'=', _) => (Tok::Update(U::Mul), 2),
                    (b'/', b'=', _) => (Tok::Update(U::Div), 2),
                    (b'%', b'=', _) => (Tok::Update(U::Mod), 2),
                    (b'=', b'=', _) => (Tok::Op(B::Eq), 2),
                    (b'!', b'=', _) => (Tok::Op(B::Ne), 2),
                    (b'<', b'=', _) => (Tok::Op(B::Le), 2),
                    (b'>', b'=', _) => (Tok::Op(B::Ge), 2),
                    (b'(', _, _) => (Tok::LParen, 1),
                    (b')', _, _) => (Tok::RParen, 1),
                    (b'[', _, _) => (Tok::LBracket, 1),
                    (b']', _, _) => (Tok::RBracket, 1),
                    (b'{', _, _) => (Tok::LBrace, 1),
                    (b'}', _, _) => (Tok::RBrace, 1),
                    (b'|', _, _) => (Tok::Pipe, 1),
                    (b',', _, _) => (Tok::Comma, 1),
                    (b';', _, _) => (Tok::Semi, 1),
                    (b':', _, _) => (Tok::Colon, 1),
                    (b'?', _, _) => (Tok::Question, 1),
                    (b'=', _, _) => (Tok::Update(U::Assign), 1),
                    (b'+', _, _) => (Tok::Op(B::Add), 1),
                    (b'-', _, _) => (Tok::Minus, 1),
                    (b'*', _, _) => (Tok::Op(B::Mul), 1),
                    (b'/', _, _) => (Tok::Op(B::Div), 1),
                    (b'%', _, _) => (Tok::Op(B::Mod), 1),
                    (b'<', _, _) => (Tok::Op(B::Lt), 1),
                    (b'>', _, _) => (Tok::Op(B::Gt), 1),
                    _ => {
                        return Err(self.syn(
                            start,
                            format!(
                                "unexpected character '{}'",
                                self.src[start..].chars().next().unwrap_or('?')
                            ),
                        ));
                    }
                };
                self.i += len;
                tok
            };
            out.push(Token {
                kind,
                offset: start,
                end: self.i,
            });
        }
        if !self.interp_depths.is_empty() {
            return Err(self.syn(self.bytes.len(), "unterminated string interpolation"));
        }
        out.push(Token {
            kind: Tok::Eof,
            offset: self.bytes.len(),
            end: self.bytes.len(),
        });
        Ok(out)
    }
}

pub(crate) fn lex(src: &str, file: &str, max_depth: usize) -> Result<Vec<Token>, JqError> {
    let bytes = src.as_bytes();
    Lexer {
        src,
        bytes,
        file,
        i: if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
            3
        } else {
            0
        },
        max_depth,
        interp_depths: Vec::new(),
    }
    .run()
}
