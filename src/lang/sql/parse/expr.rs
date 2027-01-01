//! Pratt expression parser, `CASE`, function/window calls, `INTERVAL` literals, and SQL types.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{BinaryOp, FrameBound, FrameInterval, NullTreatment, UnaryOp};
use crate::model::columnar::{LogicalType, ScalarValue, TimeUnit};

use super::super::SqlError;
use super::super::ast::*;
use super::super::lex::Tok;
use super::{Parser, expr};

impl<'a> Parser<'a> {
    pub(super) fn parse_expr(&mut self, min_bp: u8) -> Result<SqlExpr, SqlError> {
        self.with_depth(|p| p.parse_expr_inner(min_bp))
    }

    pub(super) fn try_parse_scalar_lit(&mut self) -> Option<ScalarValue> {
        let v = match &self.cur().kind {
            Tok::Int(v) => ScalarValue::Int64(*v),
            Tok::BigInt(u) => ScalarValue::Float64(*u as f64),
            Tok::Float(v) => ScalarValue::Float64(*v),
            Tok::Str(s) => ScalarValue::Utf8(s.clone()),
            Tok::Ident(s) if s.eq_ignore_ascii_case("true") => ScalarValue::Bool(true),
            Tok::Ident(s) if s.eq_ignore_ascii_case("false") => ScalarValue::Bool(false),
            Tok::Ident(s) if s.eq_ignore_ascii_case("null") => ScalarValue::Null,
            _ => return None,
        };
        self.pos += 1;
        Some(v)
    }

    fn parse_expr_inner(&mut self, min_bp: u8) -> Result<SqlExpr, SqlError> {
        let mut lhs = self.parse_prefix()?;
        let mut chain_steps = 0usize;
        loop {
            let off = self.offset();
            if self.cur().kind == Tok::DoubleColon && 90 >= min_bp {
                self.step_chain(&mut chain_steps, off)?;
                self.pos += 1;
                let to = self.parse_sql_type()?;
                lhs = expr(off, ExprKind::Cast(Box::new(lhs), to, false));
                continue;
            }
            if self.is_kw("is") && 30 >= min_bp {
                self.step_chain(&mut chain_steps, off)?;
                self.pos += 1;
                let neg = self.eat_kw("not");
                lhs = if self.eat_kw("null") {
                    let op = if neg {
                        UnaryOp::IsNotNull
                    } else {
                        UnaryOp::IsNull
                    };
                    expr(off, ExprKind::Unary(op, Box::new(lhs)))
                } else if self.eat_kw("distinct") {
                    self.expect_kw("from")?;
                    expr(
                        off,
                        ExprKind::IsDistinctFrom(
                            Box::new(lhs),
                            Box::new(self.parse_expr(31)?),
                            neg,
                        ),
                    )
                } else if let Some(bi) = self.eat_any_kw(&["true", "false"]) {
                    let lit = Box::new(expr(off, ExprKind::Lit(ScalarValue::Bool(bi == 0))));
                    expr(off, ExprKind::IsDistinctFrom(Box::new(lhs), lit, !neg))
                } else {
                    return Err(
                        self.err_here("expected NULL, DISTINCT FROM, TRUE, or FALSE after IS")
                    );
                };
                continue;
            }
            let pred_kw = usize::from(self.is_kw("not"));
            if 30 >= min_bp
                && self.peek_is_any_kw(pred_kw, &["between", "in", "like", "ilike", "similar"])
            {
                self.step_chain(&mut chain_steps, off)?;
                let neg = self.eat_kw("not");
                lhs = if self.eat_kw("between") {
                    let lo = Box::new(self.parse_expr(31)?);
                    self.expect_kw("and")?;
                    let hi = Box::new(self.parse_expr(31)?);
                    expr(off, ExprKind::Between(Box::new(lhs), lo, hi, neg))
                } else if self.eat_kw("in") {
                    let kind = if self.cur().kind == Tok::LParen
                        && self.peek_is_any_kw(1, &["select", "with", "values"])
                    {
                        let q = Box::new(self.in_parens(Self::parse_stmt)?);
                        ExprKind::InSubquery(Box::new(lhs), q, neg)
                    } else {
                        ExprKind::InList(Box::new(lhs), self.parse_expr_parens_list()?, neg)
                    };
                    expr(off, kind)
                } else {
                    let kind = if self.eat_kw("similar") {
                        self.expect_kw("to")?;
                        PatternKind::SimilarTo
                    } else if self.eat_kw("ilike") {
                        PatternKind::ILike
                    } else {
                        self.bump();
                        PatternKind::Like
                    };
                    let pat = Box::new(self.parse_expr(31)?);
                    let esc = self.parse_opt_expr_kw("escape", 31)?.map(Box::new);
                    expr(
                        off,
                        ExprKind::PatternPred(kind, Box::new(lhs), pat, esc, neg),
                    )
                };
                continue;
            }
            let Some((l_bp, r_bp, op_kind)) = self.peek_infix_op() else {
                break;
            };
            if l_bp < min_bp {
                break;
            }
            self.step_chain(&mut chain_steps, off)?;
            self.pos += 1;
            if let InfixOp::Bin(op) = op_kind
                && op.to_cmp_op().is_some()
                && let Some(qi) = self.eat_any_kw(&["all", "any", "some"])
            {
                let q = Box::new(self.in_parens(Self::parse_stmt)?);
                lhs = expr(off, ExprKind::Quantified(Box::new(lhs), op, qi == 0, q));
                continue;
            }
            let rhs = Box::new(self.parse_expr(r_bp)?);
            lhs = expr(
                off,
                match op_kind {
                    InfixOp::Bin(op) => ExprKind::Binary(op, Box::new(lhs), rhs),
                    InfixOp::Concat => ExprKind::Concat(Box::new(lhs), rhs),
                    InfixOp::Pow => ExprKind::Call {
                        name: String::from("pow"),
                        args: vec![lhs, *rhs],
                        star: false,
                        distinct: false,
                        order_by: None,
                        null_treatment: NullTreatment::RespectNulls,
                        filter: None,
                        over: None,
                    },
                    InfixOp::IntDiv => ExprKind::Call {
                        name: String::from("__int_div"),
                        args: vec![lhs, *rhs],
                        star: false,
                        distinct: false,
                        order_by: None,
                        null_treatment: NullTreatment::RespectNulls,
                        filter: None,
                        over: None,
                    },
                    InfixOp::JsonExtract => ExprKind::Call {
                        name: String::from("json_extract"),
                        args: vec![lhs, *rhs],
                        star: false,
                        distinct: false,
                        order_by: None,
                        null_treatment: NullTreatment::RespectNulls,
                        filter: None,
                        over: None,
                    },
                    InfixOp::JsonExtractStr => ExprKind::Call {
                        name: String::from("json_extract_string"),
                        args: vec![lhs, *rhs],
                        star: false,
                        distinct: false,
                        order_by: None,
                        null_treatment: NullTreatment::RespectNulls,
                        filter: None,
                        over: None,
                    },
                },
            );
        }
        Ok(lhs)
    }

    fn peek_infix_op(&self) -> Option<(u8, u8, InfixOp)> {
        use BinaryOp::*;
        Some(match &self.cur().kind {
            Tok::Ident(s) if s.eq_ignore_ascii_case("or") => (10, 11, InfixOp::Bin(Or)),
            Tok::Ident(s) if s.eq_ignore_ascii_case("and") => (20, 21, InfixOp::Bin(And)),
            Tok::BinOp(op @ (Eq | Ne | Lt | Le | Gt | Ge)) => (30, 31, InfixOp::Bin(*op)),
            Tok::Concat => (45, 46, InfixOp::Concat),
            Tok::Plus => (50, 51, InfixOp::Bin(Add)),
            Tok::Minus => (50, 51, InfixOp::Bin(Sub)),
            Tok::Star => (60, 61, InfixOp::Bin(Mul)),
            Tok::BinOp(op @ (Div | Mod)) => (60, 61, InfixOp::Bin(*op)),
            Tok::IntDiv => (60, 61, InfixOp::IntDiv),
            Tok::Arrow1 => (62, 63, InfixOp::JsonExtract),
            Tok::Arrow2 => (62, 63, InfixOp::JsonExtractStr),
            Tok::Caret => (65, 65, InfixOp::Pow),
            _ => return None,
        })
    }

    fn parse_prefix(&mut self) -> Result<SqlExpr, SqlError> {
        let off = self.offset();
        if self.eat(Tok::Minus) {
            if let Tok::BigInt(u) = self.cur().kind
                && u == (i64::MIN as u64)
            {
                self.pos += 1;
                return Ok(expr(off, ExprKind::Lit(ScalarValue::Int64(i64::MIN))));
            }
            return Ok(expr(
                off,
                ExprKind::Unary(UnaryOp::Neg, Box::new(self.parse_expr(70)?)),
            ));
        }
        if self.eat(Tok::Plus) {
            return self.parse_expr(70);
        }
        if (self.is_kw("not") && self.peek_is_kw(1, "exists")) || self.is_kw("exists") {
            let negated = self.eat_kw("not");
            self.expect_kw("exists")?;
            return Ok(expr(
                off,
                ExprKind::Exists(negated, Box::new(self.in_parens(Self::parse_stmt)?)),
            ));
        }
        if self.eat_kw("not") {
            return Ok(expr(
                off,
                ExprKind::Unary(UnaryOp::Not, Box::new(self.parse_expr(25)?)),
            ));
        }
        if self.eat_kw("case") {
            return self.parse_case(off);
        }
        if self.peek(1).kind == Tok::LParen
            && let Some(ci) = self.eat_any_kw(&["cast", "try_cast"])
        {
            let (arg, to) = self.in_parens(|p| {
                let a = Box::new(p.parse_expr(0)?);
                p.expect_kw("as")?;
                Ok((a, p.parse_sql_type()?))
            })?;
            return Ok(expr(off, ExprKind::Cast(arg, to, ci == 1)));
        }
        if self.is_kw("extract") && self.peek(1).kind == Tok::LParen {
            self.bump();
            let (field, arg) = self.in_parens(|p| {
                let (field, _) = p.parse_ident()?;
                p.expect_kw("from")?;
                Ok((field, Box::new(p.parse_expr(0)?)))
            })?;
            return Ok(expr(off, ExprKind::Extract(field, arg)));
        }
        if self.is_kw("position") && self.peek(1).kind == Tok::LParen {
            self.bump();
            let (needle, hay) = self.in_parens(|p| {
                let needle = p.parse_expr(31)?;
                p.expect_kw("in")?;
                let hay = p.parse_expr(0)?;
                Ok((needle, hay))
            })?;
            return Ok(expr(
                off,
                ExprKind::Call {
                    name: String::from("instr"),
                    args: vec![hay, needle],
                    star: false,
                    distinct: false,
                    order_by: None,
                    null_treatment: NullTreatment::RespectNulls,
                    filter: None,
                    over: None,
                },
            ));
        }
        if self.eat_kw("interval") {
            return Ok(expr(off, ExprKind::Interval(self.parse_interval_lit()?)));
        }
        if matches!(self.peek(1).kind, Tok::Str(_))
            && let Some(ti) = self.eat_any_kw(&["date", "timestamp"])
        {
            let to = if ti == 0 {
                LogicalType::Date32
            } else {
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Microsecond,
                    tz_id: 0,
                }
            };
            let Tok::Str(s) = self.bump().kind.clone() else {
                unreachable!()
            };
            let lit = Box::new(expr(off, ExprKind::Lit(ScalarValue::Utf8(s))));
            return Ok(expr(off, ExprKind::Cast(lit, to, false)));
        }
        if self.cur().kind == Tok::LBracket
            || (self.is_kw("array") && self.peek(1).kind == Tok::LBracket)
        {
            let _ = self.eat_kw("array");
            let items = self.parse_delim_list(Tok::LBracket, "'['", Tok::RBracket, "']'", |p| {
                p.parse_expr(0)
            })?;
            return Ok(expr(off, ExprKind::ListLit(items)));
        }
        if self.cur().kind == Tok::LParen {
            return self.in_parens(|p| {
                if p.is_query_start() {
                    Ok(expr(off, ExprKind::Subquery(Box::new(p.parse_stmt()?))))
                } else {
                    p.parse_expr(0)
                }
            });
        }
        if let Some(lit) = self.try_parse_scalar_lit() {
            return Ok(expr(off, ExprKind::Lit(lit)));
        }
        match &self.cur().kind {
            Tok::Param(n) => {
                let name = n.clone();
                self.pos += 1;
                Ok(expr(off, ExprKind::Param(name)))
            }
            Tok::Embed { lang, body, target } => {
                let (lang, body, target_raw) = (lang.clone(), body.clone(), target.clone());
                self.pos += 1;
                let target_expr = self.parse_embed_target(
                    target_raw,
                    true,
                    super::parse_single_expr_with_depths,
                )?;
                Ok(expr(off, ExprKind::Embed(lang, body, target_expr)))
            }
            Tok::Ident(_) | Tok::QuotedIdent(_) => {
                let (name, quoted) = self.parse_ident()?;
                if !quoted && self.eat(Tok::LParen) {
                    return self.parse_call_tail(name, off);
                }
                if self.cur().kind == Tok::Dot {
                    let mut parts = vec![(name, quoted)];
                    while self.eat(Tok::Dot) {
                        parts.push(self.parse_ident()?);
                    }
                    return Ok(expr(off, ExprKind::CompoundIdent(parts)));
                }
                Ok(expr(off, ExprKind::Ident(name, quoted)))
            }
            _ => Err(self.err_here("expected expression")),
        }
    }

    fn parse_case(&mut self, off: usize) -> Result<SqlExpr, SqlError> {
        let operand = (!self.is_kw("when"))
            .then(|| self.parse_expr(0).map(Box::new))
            .transpose()?;
        let mut when_then = Vec::new();
        while self.eat_kw("when") {
            let c = self.parse_expr(0)?;
            self.expect_kw("then")?;
            when_then.push((c, self.parse_expr(0)?));
        }
        if when_then.is_empty() {
            return Err(self.err_here("CASE requires at least one WHEN branch"));
        }
        let else_expr = self.parse_opt_expr_kw("else", 0)?.map(Box::new);
        self.expect_kw("end")?;
        Ok(expr(off, ExprKind::Case(operand, when_then, else_expr)))
    }

    fn parse_opt_null_treatment(&mut self, cur: &mut NullTreatment) -> Result<(), SqlError> {
        if self.eat_kw("ignore") {
            self.expect_kw("nulls")?;
            *cur = NullTreatment::IgnoreNulls;
        } else if self.eat_kw("respect") {
            self.expect_kw("nulls")?;
            *cur = NullTreatment::RespectNulls;
        }
        Ok(())
    }

    fn parse_call_tail(&mut self, name: String, off: usize) -> Result<SqlExpr, SqlError> {
        let (mut star, mut distinct, mut args, mut order_by) = (false, false, Vec::new(), None);
        let mut null_treatment = NullTreatment::RespectNulls;
        if !self.eat(Tok::RParen) {
            if self.eat(Tok::Star) {
                star = true;
            } else {
                distinct = self.eat_kw("distinct");
                args = self.parse_comma_list(|p| p.parse_expr(0))?;
                if self.is_kw("order") {
                    order_by = Some(Box::new(CallOrderBy(self.parse_order_by()?)));
                }
            }
            self.parse_opt_null_treatment(&mut null_treatment)?;
            self.expect(Tok::RParen, "')'")?;
        }
        self.parse_opt_null_treatment(&mut null_treatment)?;
        if self.is_kw("within") && self.peek_is_kw(1, "group") {
            if order_by.is_some() {
                return Err(self.err_here(
                    "cannot specify both inner ORDER BY and WITHIN GROUP (ORDER BY ...)",
                ));
            }
            self.pos += 2;
            order_by = Some(Box::new(CallOrderBy(
                self.in_parens(|p| p.parse_order_by())?,
            )));
        }
        let filter = self
            .eat_kw("filter")
            .then(|| {
                self.in_parens(|p| {
                    p.expect_kw("where")?;
                    p.parse_expr(0).map(Box::new)
                })
            })
            .transpose()?;
        let over = self
            .eat_kw("over")
            .then(|| {
                if self.cur().kind == Tok::LParen {
                    self.parse_window_spec_parens().map(Box::new)
                } else {
                    Ok(Box::new(WindowClause {
                        base_name: Some(self.parse_ident()?.0),
                        ..WindowClause::default()
                    }))
                }
            })
            .transpose()?;
        Ok(expr(
            off,
            ExprKind::Call {
                name,
                args,
                star,
                distinct,
                order_by,
                null_treatment,
                filter,
                over,
            },
        ))
    }

    pub(super) fn parse_window_spec_parens(&mut self) -> Result<WindowClause, SqlError> {
        self.in_parens(|p| {
            let mut clause = WindowClause::default();
            if p.cur().kind == Tok::RParen {
                return Ok(clause);
            }
            if matches!(p.cur().kind, Tok::Ident(_) | Tok::QuotedIdent(_))
                && !p.is_any_kw(&["partition", "order", "rows", "range", "groups"])
            {
                clause.base_name = Some(p.parse_ident()?.0);
            }
            if p.eat_kw("partition") {
                p.expect_kw("by")?;
                clause.partition_by = p.parse_comma_list(|q| q.parse_expr(0))?;
            }
            if p.is_kw("order") {
                clause.order_by = p.parse_order_by()?;
            }
            clause.frame = crate::lang::parse_window_frame(
                p,
                Self::eat_kw,
                Self::expect_kw,
                Self::parse_frame_bound,
                |p, m| p.err_here(m),
            )?;
            Ok(clause)
        })
    }

    fn parse_frame_bound(&mut self) -> Result<FrameBound, SqlError> {
        crate::lang::parse_frame_bound(
            self,
            Self::eat_kw,
            Self::expect_kw,
            |p| {
                if p.eat_kw("interval") {
                    let iv = p.parse_interval_lit()?;
                    Ok((
                        FrameBound::PrecedingInterval(iv),
                        FrameBound::FollowingInterval(iv),
                    ))
                } else if let Tok::Int(n) = p.cur().kind {
                    p.pos += 1;
                    Ok((FrameBound::Preceding(n), FrameBound::Following(n)))
                } else if matches!(p.cur().kind, Tok::Float(_)) {
                    Err(p.err_here("fractional float window frame bounds are not supported"))
                } else {
                    Err(p.err_here("expected integer or INTERVAL frame bound"))
                }
            },
            |p, m| p.err_here(m),
        )
    }

    fn parse_interval_lit(&mut self) -> Result<FrameInterval, SqlError> {
        let count = if let Tok::Str(s) = &self.cur().kind {
            let raw = s.clone();
            self.pos += 1;
            let mut toks = raw.split_whitespace();
            let Some(first) = toks.next() else {
                return Err(self.err_here("empty INTERVAL literal"));
            };
            if toks.next().is_some() {
                return FrameInterval::parse_str(&raw).map_err(|m| self.err_here(m));
            }
            first
                .parse::<i64>()
                .map_err(|_| self.err_here("invalid INTERVAL numeric value"))?
        } else {
            let sign = if self.eat(Tok::Minus) { -1i64 } else { 1 };
            let Tok::Int(n) = self.cur().kind else {
                return Err(self.err_here("expected string or integer after INTERVAL"));
            };
            self.pos += 1;
            n.checked_mul(sign)
                .ok_or_else(|| self.err_here("interval overflow"))?
        };
        let (unit, _) = self.parse_ident()?;
        let mut iv = FrameInterval::default();
        iv.add_unit(&unit, count).map_err(|m| self.err_here(m))?;
        Ok(iv)
    }

    fn parse_sql_type(&mut self) -> Result<LogicalType, SqlError> {
        let (name, _) = self.parse_ident()?;
        Ok(match name.to_ascii_lowercase().as_str() {
            "bool" | "boolean" => LogicalType::Bool,
            "int" | "int4" | "integer" | "signed" => LogicalType::Int32,
            "bigint" | "int8" | "long" => LogicalType::Int64,
            "ubigint" | "uint64" | "uint8" => LogicalType::UInt64,
            "float" | "float4" | "float8" | "double" | "real" => {
                let _ = self.eat_kw("precision");
                LogicalType::Float64
            }
            "varchar" | "text" | "string" | "char" | "character" => {
                let _ = self.eat_kw("varying");
                if self.eat(Tok::LParen) {
                    let _ = self.bump();
                    self.expect(Tok::RParen, "')'")?;
                }
                LogicalType::Utf8
            }
            "blob" | "bytea" | "binary" | "varbinary" => LogicalType::Binary,
            "date" => LogicalType::Date32,
            "timestamp" | "datetime" => {
                let _ = self.eat_kw("with") || self.eat_kw("without");
                let _ = self.eat_kw("time");
                let _ = self.eat_kw("zone");
                LogicalType::Timestamp64 {
                    unit: TimeUnit::Microsecond,
                    tz_id: 0,
                }
            }
            "decimal" | "numeric" => {
                let (mut precision, mut scale) = (18u8, 0i8);
                if self.eat(Tok::LParen) {
                    let pv = match self.cur().kind {
                        Tok::Int(v) => {
                            self.pos += 1;
                            v
                        }
                        _ => {
                            return Err(
                                self.err_here("DECIMAL precision must be an integer in 1..=38")
                            );
                        }
                    };
                    if !(1..=38).contains(&pv) {
                        return Err(self.err_here(format!(
                            "DECIMAL precision {pv} out of range (expected 1..=38)"
                        )));
                    }
                    precision = pv as u8;
                    if self.eat(Tok::Comma) {
                        let neg = self.eat(Tok::Minus);
                        let sv = match self.cur().kind {
                            Tok::Int(v) => {
                                self.pos += 1;
                                if neg { -i128::from(v) } else { i128::from(v) }
                            }
                            _ => {
                                return Err(self.err_here(
                                    "DECIMAL scale must be an integer in -38..=precision",
                                ));
                            }
                        };
                        if sv < -38 || sv > i128::from(precision) {
                            return Err(self.err_here(format!(
                                "DECIMAL scale {sv} out of range (expected -38..={precision})"
                            )));
                        }
                        scale = sv as i8;
                    }
                    self.expect(Tok::RParen, "')'")?;
                }
                LogicalType::Decimal { precision, scale }
            }
            "hugeint" | "int128" => LogicalType::Decimal {
                precision: 38,
                scale: 0,
            },
            "json" | "variant" | "any" => LogicalType::Variant,
            _ => return Err(self.err_here(format!("unknown SQL type '{name}'"))),
        })
    }
}

#[derive(Clone, Copy)]
enum InfixOp {
    Bin(BinaryOp),
    Concat,
    Pow,
    IntDiv,
    JsonExtract,
    JsonExtractStr,
}
