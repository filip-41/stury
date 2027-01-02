//! Recursive-descent + Pratt parser for analytical SQL with strict nesting depth enforcement.

mod expr;
mod query;

use alloc::string::String;
use alloc::vec::Vec;

use crate::lang::CompileErrorKind;

use super::SqlError;
use super::ast::{ExprKind, SqlExpr, Stmt};
use super::lex::{Tok, Token};

const CLAUSE_KEYWORDS: &[&str] = &[
    "select",
    "from",
    "where",
    "group",
    "having",
    "window",
    "qualify",
    "order",
    "limit",
    "offset",
    "union",
    "intersect",
    "except",
    "join",
    "inner",
    "left",
    "right",
    "full",
    "cross",
    "semi",
    "anti",
    "asof",
    "natural",
    "on",
    "using",
    "into",
    "set",
    "when",
    "then",
    "else",
    "end",
    "as",
    "and",
    "or",
    "fetch",
    "for",
];

pub(super) fn parse_statement(tokens: &[Token], max_depth: usize) -> Result<Stmt, SqlError> {
    parse_statement_with_depths(tokens, 0, 0, max_depth.clamp(4, super::MAX_SQL_DEPTH))
}

pub(super) fn parse_statement_with_depths(
    tokens: &[Token],
    depth: usize,
    stmt_depth: usize,
    max_depth: usize,
) -> Result<Stmt, SqlError> {
    Parser::run_with_depths(tokens, depth, stmt_depth, max_depth, true, |p| {
        let s = p.parse_stmt()?;
        p.eat(Tok::Semicolon);
        Ok(s)
    })
}

pub(super) fn parse_single_expr_with_depths(
    tokens: &[Token],
    depth: usize,
    stmt_depth: usize,
    max_depth: usize,
) -> Result<SqlExpr, SqlError> {
    Parser::run_with_depths(tokens, depth, stmt_depth, max_depth, false, |p| {
        p.parse_expr(0)
    })
}

#[inline]
pub(super) fn expr(offset: usize, kind: ExprKind) -> SqlExpr {
    SqlExpr { kind, offset }
}

pub(super) struct Parser<'a> {
    tokens: &'a [Token],
    pub(super) pos: usize,
    pub(super) depth: usize,
    stmt_depth: usize,
    pub(super) max_depth: usize,
}

impl<'a> Parser<'a> {
    fn run_with_depths<T>(
        tokens: &'a [Token],
        depth: usize,
        stmt_depth: usize,
        max_depth: usize,
        is_stmt: bool,
        parse: impl FnOnce(&mut Self) -> Result<T, SqlError>,
    ) -> Result<T, SqlError> {
        let (dmsg, tmsg) = if is_stmt {
            ("SQL nesting depth exceeded", "unexpected trailing tokens")
        } else {
            (
                "SQL expression nesting depth exceeded",
                "unexpected trailing tokens in embed target expression",
            )
        };
        if depth >= max_depth || (is_stmt && stmt_depth >= max_depth) {
            return Err(Self::depth_err(
                tokens.first().map_or(0, |t| t.offset),
                dmsg,
            ));
        }
        let mut p = Self {
            tokens,
            pos: 0,
            depth,
            stmt_depth,
            max_depth: max_depth.min(super::MAX_SQL_DEPTH),
        };
        let out = parse(&mut p)?;
        if !p.is_eof() {
            return Err(p.err_here(tmsg));
        }
        Ok(out)
    }

    #[inline]
    pub(super) fn cur(&self) -> &'a Token {
        self.tokens
            .get(self.pos)
            .unwrap_or_else(|| self.tokens.last().unwrap())
    }
    #[inline]
    pub(super) fn peek(&self, ahead: usize) -> &'a Token {
        self.tokens
            .get(self.pos + ahead)
            .unwrap_or_else(|| self.tokens.last().unwrap())
    }
    #[inline]
    pub(super) fn offset(&self) -> usize {
        self.cur().offset
    }
    #[inline]
    pub(super) fn is_eof(&self) -> bool {
        matches!(self.cur().kind, Tok::Eof)
    }
    pub(super) fn err_here(&self, msg: impl Into<String>) -> SqlError {
        SqlError::new(self.offset(), CompileErrorKind::Syntax, msg)
    }
    fn depth_err(offset: usize, msg: &str) -> SqlError {
        SqlError::new(offset, CompileErrorKind::Depth, msg)
    }
    pub(super) fn parse_embed_target<T>(
        &self,
        target: Option<(String, usize)>,
        reject_empty: bool,
        parse_fn: impl FnOnce(&[Token], usize, usize, usize) -> Result<T, SqlError>,
    ) -> Result<Option<alloc::boxed::Box<T>>, SqlError> {
        crate::lang::parse_embed_target_with(
            target,
            reject_empty,
            |src| {
                let rem = self.max_depth.saturating_sub(self.depth);
                let toks = super::lex::tokenize_with_depth(src, rem)?;
                let val = parse_fn(&toks, self.depth, self.stmt_depth, self.max_depth)?;
                Ok((alloc::boxed::Box::new(val), None))
            },
            |off, msg| SqlError::new(off, CompileErrorKind::Syntax, msg),
            |mut e, toff| {
                e.offset = e.offset.saturating_add(toff);
                e
            },
        )
    }
    pub(super) fn with_depth<T>(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<T, SqlError>,
    ) -> Result<T, SqlError> {
        self.depth += 1;
        if self.depth > self.max_depth {
            self.depth -= 1;
            return Err(Self::depth_err(
                self.offset(),
                "maximum SQL nesting depth exceeded",
            ));
        }
        let res = f(self);
        self.depth = self.depth.saturating_sub(1);
        res
    }
    pub(super) fn with_stmt_depth<T>(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<T, SqlError>,
    ) -> Result<T, SqlError> {
        self.stmt_depth += 1;
        if self.stmt_depth > self.max_depth.min(super::MAX_SQL_STMT_DEPTH) {
            self.stmt_depth -= 1;
            return Err(Self::depth_err(
                self.offset(),
                "maximum SQL subquery nesting depth exceeded",
            ));
        }
        let res = self.with_depth(f);
        self.stmt_depth = self.stmt_depth.saturating_sub(1);
        res
    }
    pub(super) fn step_chain(&self, steps: &mut usize, offset: usize) -> Result<(), SqlError> {
        *steps += 1;
        if self.depth + *steps > self.max_depth {
            return Err(Self::depth_err(
                offset,
                "maximum SQL nesting depth exceeded",
            ));
        }
        Ok(())
    }
    pub(super) fn bump(&mut self) -> &'a Token {
        let t = self.cur();
        if !matches!(t.kind, Tok::Eof) {
            self.pos += 1;
        }
        t
    }
    pub(super) fn eat(&mut self, expected: Tok) -> bool {
        if self.cur().kind == expected {
            self.pos += 1;
            true
        } else {
            false
        }
    }
    pub(super) fn expect(&mut self, expected: Tok, label: &str) -> Result<(), SqlError> {
        if self.eat(expected) {
            Ok(())
        } else {
            Err(self.err_here(alloc::format!("expected {label}")))
        }
    }
    pub(super) fn is_kw(&self, kw: &str) -> bool {
        matches!(&self.cur().kind, Tok::Ident(s) if s.eq_ignore_ascii_case(kw))
    }
    pub(super) fn is_any_kw(&self, kws: &[&str]) -> bool {
        self.peek_is_any_kw(0, kws)
    }
    pub(super) fn peek_is_kw(&self, ahead: usize, kw: &str) -> bool {
        matches!(&self.peek(ahead).kind, Tok::Ident(s) if s.eq_ignore_ascii_case(kw))
    }
    pub(super) fn peek_is_any_kw(&self, ahead: usize, kws: &[&str]) -> bool {
        matches!(&self.peek(ahead).kind, Tok::Ident(s) if kws.iter().any(|k| s.eq_ignore_ascii_case(k)))
    }
    pub(super) fn is_query_start(&self) -> bool {
        self.is_any_kw(&["select", "with", "values"])
    }
    pub(super) fn eat_any_kw(&mut self, kws: &[&str]) -> Option<usize> {
        let idx = match &self.cur().kind {
            Tok::Ident(s) => kws.iter().position(|k| s.eq_ignore_ascii_case(k))?,
            _ => return None,
        };
        self.pos += 1;
        Some(idx)
    }
    pub(super) fn eat_kw(&mut self, kw: &str) -> bool {
        if self.is_kw(kw) {
            self.pos += 1;
            true
        } else {
            false
        }
    }
    pub(super) fn expect_kw(&mut self, kw: &str) -> Result<(), SqlError> {
        if self.eat_kw(kw) {
            Ok(())
        } else {
            Err(self.err_here(alloc::format!("expected keyword {kw}")))
        }
    }
    pub(super) fn parse_opt_expr_kw(
        &mut self,
        kw: &str,
        min_bp: u8,
    ) -> Result<Option<SqlExpr>, SqlError> {
        if self.eat_kw(kw) {
            Ok(Some(self.parse_expr(min_bp)?))
        } else {
            Ok(None)
        }
    }
    pub(super) fn in_parens<T>(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<T, SqlError>,
    ) -> Result<T, SqlError> {
        self.expect(Tok::LParen, "'('")?;
        let v = f(self)?;
        self.expect(Tok::RParen, "')'")?;
        Ok(v)
    }
    pub(super) fn parse_ident(&mut self) -> Result<(String, bool), SqlError> {
        match &self.cur().kind {
            Tok::Ident(s) => {
                self.pos += 1;
                Ok((s.clone(), false))
            }
            Tok::QuotedIdent(s) => {
                self.pos += 1;
                Ok((s.clone(), true))
            }
            _ => Err(self.err_here("expected identifier")),
        }
    }
    pub(super) fn parse_comma_list<T>(
        &mut self,
        mut f: impl FnMut(&mut Self) -> Result<T, SqlError>,
    ) -> Result<Vec<T>, SqlError> {
        let mut out = Vec::new();
        loop {
            out.push(f(self)?);
            if !self.eat(Tok::Comma) {
                break;
            }
        }
        Ok(out)
    }
    pub(super) fn parse_delim_list<T>(
        &mut self,
        open: Tok,
        open_label: &str,
        close: Tok,
        close_label: &str,
        f: impl FnMut(&mut Self) -> Result<T, SqlError>,
    ) -> Result<Vec<T>, SqlError> {
        self.expect(open, open_label)?;
        if self.eat(close.clone()) {
            return Ok(Vec::new());
        }
        let v = self.parse_comma_list(f)?;
        self.expect(close, close_label)?;
        Ok(v)
    }
    pub(super) fn parse_paren_list<T>(
        &mut self,
        f: impl FnMut(&mut Self) -> Result<T, SqlError>,
    ) -> Result<Vec<T>, SqlError> {
        self.parse_delim_list(Tok::LParen, "'('", Tok::RParen, "')'", f)
    }
    pub(super) fn parse_paren_idents(&mut self) -> Result<Vec<String>, SqlError> {
        self.parse_paren_list(|p| Ok(p.parse_ident()?.0))
    }
    pub(super) fn parse_expr_parens_list(&mut self) -> Result<Vec<SqlExpr>, SqlError> {
        self.parse_paren_list(|p| p.parse_expr(0))
    }

    pub(super) fn is_clause_keyword(&self) -> bool {
        matches!(
            &self.cur().kind,
            Tok::Ident(s) if CLAUSE_KEYWORDS.iter().any(|k| s.eq_ignore_ascii_case(k))
        )
    }

    pub(super) fn parse_optional_alias(&mut self) -> Result<Option<String>, SqlError> {
        if self.eat_kw("as") {
            return Ok(Some(self.parse_ident()?.0));
        }
        match &self.cur().kind {
            Tok::QuotedIdent(s) => {
                self.pos += 1;
                Ok(Some(s.clone()))
            }
            Tok::Ident(_) if !self.is_clause_keyword() => Ok(Some(self.parse_ident()?.0)),
            _ => Ok(None),
        }
    }

    pub(super) fn parse_optional_table_alias(
        &mut self,
    ) -> Result<(Option<String>, Vec<String>), SqlError> {
        let alias = self.parse_optional_alias()?;
        let cols = if alias.is_some() && self.cur().kind == Tok::LParen {
            self.parse_paren_idents()?
        } else {
            Vec::new()
        };
        Ok((alias, cols))
    }
}
