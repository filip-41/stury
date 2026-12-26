//! SQL statement, query, `FROM`/`JOIN`, `GROUP BY`, `ORDER BY`, `PIVOT`, and `UNPIVOT` parsing.

use alloc::boxed::Box;
use alloc::string::String;
use alloc::{format, vec, vec::Vec};

use crate::ir::{JoinKind, SetOpKind};
use crate::model::columnar::ScalarValue;

use super::super::SqlError;
use super::super::ast::*;
use super::super::lex::Tok;
use super::Parser;

fn make_set_op(kind: SetOpKind, all: bool, left: Stmt, right: Stmt) -> Stmt {
    Stmt::SetOp(Box::new(SetOpStmt {
        kind,
        all,
        left,
        right,
        order_by: Vec::new(),
        limit: None,
        offset: 0,
    }))
}

impl<'a> Parser<'a> {
    pub(super) fn parse_stmt(&mut self) -> Result<Stmt, SqlError> {
        self.with_stmt_depth(|p| {
            if p.eat_kw("explain") {
                return Ok(Stmt::Explain(
                    p.eat_kw("analyze"),
                    Box::new(p.parse_stmt()?),
                ));
            }
            if p.eat_kw("describe") || p.eat_kw("desc") {
                return Ok(Stmt::Describe(Box::new(p.parse_table_or_stmt()?)));
            }
            if p.eat_kw("summarize") {
                return Ok(Stmt::Summarize(Box::new(p.parse_table_or_stmt()?)));
            }
            if p.eat_kw("with") {
                return p.parse_with();
            }
            if p.is_kw("pivot") {
                return Ok(Stmt::Pivot(Box::new(p.parse_pivot()?)));
            }
            if p.is_kw("unpivot") {
                return Ok(Stmt::Unpivot(Box::new(p.parse_unpivot()?)));
            }
            p.parse_set_op()
        })
    }

    fn parse_table_or_stmt(&mut self) -> Result<Stmt, SqlError> {
        if self.is_query_start()
            || self.is_any_kw(&["pivot", "unpivot"])
            || self.cur().kind == Tok::LParen
        {
            self.parse_stmt()
        } else {
            let tbl = self.parse_table_factor()?;
            Ok(Stmt::Select(Box::new(SelectStmt {
                items: vec![SelectItem::wildcard(None)],
                from: Some(tbl),
                ..SelectStmt::default()
            })))
        }
    }

    fn parse_with(&mut self) -> Result<Stmt, SqlError> {
        let recursive = self.eat_kw("recursive");
        let ctes = self.parse_comma_list(|p| {
            let (name, _) = p.parse_ident()?;
            let columns = if p.cur().kind == Tok::LParen {
                p.parse_paren_idents()?
            } else {
                Vec::new()
            };
            let using_key = if p.eat_kw("using") {
                p.expect_kw("key")?;
                p.parse_paren_idents()?
            } else {
                Vec::new()
            };
            p.expect_kw("as")?;
            let _ = p.eat_kw("not");
            let _ = p.eat_kw("materialized");
            let body = p.in_parens(Self::parse_stmt)?;
            Ok(Cte {
                name,
                columns,
                using_key,
                body,
            })
        })?;
        Ok(Stmt::With {
            recursive,
            ctes,
            body: Box::new(self.parse_stmt()?),
        })
    }

    fn eat_set_all(&mut self) -> bool {
        if self.eat_kw("all") {
            true
        } else {
            let _ = self.eat_kw("distinct");
            false
        }
    }

    fn parse_set_op(&mut self) -> Result<Stmt, SqlError> {
        let (mut left, mut last_paren) = self.parse_intersect_op()?;
        let mut is_set_op = matches!(left, Stmt::SetOp(_));
        let mut chain_steps = 0usize;
        while let Some(ki) = self.eat_any_kw(&["union", "except"]) {
            self.step_chain(&mut chain_steps, self.offset())?;
            let kind = [SetOpKind::Union, SetOpKind::Except][ki];
            let all = self.eat_set_all();
            let (right, r_paren) = self.parse_intersect_op()?;
            (last_paren, is_set_op) = (r_paren, true);
            left = make_set_op(kind, all, left, right);
        }
        if is_set_op && let Stmt::SetOp(so) = &mut left {
            if !last_paren {
                let mut cur = &mut so.right;
                while let Stmt::SetOp(r) = cur {
                    cur = &mut r.right;
                }
                if let Stmt::Select(sel) = cur {
                    if !sel.order_by.is_empty() && so.order_by.is_empty() {
                        so.order_by = core::mem::take(&mut sel.order_by);
                    }
                    if sel.limit.is_some() && so.limit.is_none() {
                        so.limit = sel.limit.take();
                    }
                    if sel.offset != 0 && so.offset == 0 {
                        so.offset = core::mem::take(&mut sel.offset);
                    }
                }
            }
            if self.is_kw("order") {
                so.order_by = self.parse_order_by()?;
            }
            let (lim, off) = self.parse_limit_offset()?;
            if lim.is_some() {
                so.limit = lim;
            }
            if off != 0 {
                so.offset = off;
            }
        }
        Ok(left)
    }

    fn parse_intersect_op(&mut self) -> Result<(Stmt, bool), SqlError> {
        let (mut left, mut last_paren) = self.parse_query_term()?;
        let mut chain_steps = 0usize;
        while self.eat_kw("intersect") {
            self.step_chain(&mut chain_steps, self.offset())?;
            let all = self.eat_set_all();
            let (right, r_paren) = self.parse_query_term()?;
            last_paren = r_paren;
            left = make_set_op(SetOpKind::Intersect, all, left, right);
        }
        Ok((left, last_paren))
    }

    fn parse_query_term(&mut self) -> Result<(Stmt, bool), SqlError> {
        if self.cur().kind == Tok::LParen {
            return Ok((self.in_parens(Self::parse_stmt)?, true));
        }
        let stmt = if self.eat_kw("values") {
            Stmt::Values(self.parse_comma_list(Self::parse_expr_parens_list)?)
        } else if self.is_kw("pivot") {
            Stmt::Pivot(Box::new(self.parse_pivot()?))
        } else if self.is_kw("unpivot") {
            Stmt::Unpivot(Box::new(self.parse_unpivot()?))
        } else {
            self.parse_select()?
        };
        Ok((stmt, false))
    }

    fn parse_select(&mut self) -> Result<Stmt, SqlError> {
        let mut from = self
            .eat_kw("from")
            .then(|| self.parse_from_clause())
            .transpose()?;
        let (distinct, items) = if self.eat_kw("select") {
            let distinct = if self.eat_kw("distinct") {
                if self.eat_kw("on") {
                    DistinctClause::On(self.parse_expr_parens_list()?)
                } else {
                    DistinctClause::All
                }
            } else {
                let _ = self.eat_kw("all");
                DistinctClause::None
            };
            (distinct, self.parse_select_items()?)
        } else if from.is_some() {
            (DistinctClause::None, vec![SelectItem::wildcard(None)])
        } else {
            return Err(self.err_here("expected SELECT, VALUES, WITH, PIVOT, or FROM"));
        };
        if from.is_none() && self.eat_kw("from") {
            from = Some(self.parse_from_clause()?);
        }
        let where_expr = self.parse_opt_expr_kw("where", 0)?;
        let group_by = if self.eat_kw("group") {
            self.expect_kw("by")?;
            self.parse_group_by()?
        } else {
            GroupByClause::None
        };
        let having = self.parse_opt_expr_kw("having", 0)?;
        let windows = if self.eat_kw("window") {
            self.parse_comma_list(|p| {
                let (name, _) = p.parse_ident()?;
                p.expect_kw("as")?;
                Ok(NamedWindow {
                    name,
                    spec: p.parse_window_spec_parens()?,
                })
            })?
        } else {
            Vec::new()
        };
        let qualify = self.parse_opt_expr_kw("qualify", 0)?;
        let order_by = if self.is_kw("order") {
            self.parse_order_by()?
        } else {
            Vec::new()
        };
        let (limit, offset) = self.parse_limit_offset()?;
        Ok(Stmt::Select(Box::new(SelectStmt {
            distinct,
            items,
            from,
            where_expr,
            group_by,
            having,
            windows,
            qualify,
            order_by,
            limit,
            offset,
        })))
    }

    fn parse_select_items(&mut self) -> Result<Vec<SelectItem>, SqlError> {
        let mut items = Vec::new();
        loop {
            if self.eat(Tok::Star) {
                items.push(self.parse_wildcard_modifiers(None)?);
            } else if matches!(self.cur().kind, Tok::Ident(_) | Tok::QuotedIdent(_))
                && self.peek(1).kind == Tok::Dot
                && self.peek(2).kind == Tok::Star
            {
                let (tbl, _) = self.parse_ident()?;
                self.pos += 2;
                items.push(self.parse_wildcard_modifiers(Some(tbl))?);
            } else {
                let expr = self.parse_expr(0)?;
                let alias = self.parse_optional_alias()?;
                items.push(SelectItem::Expr(expr, alias));
            }
            if !self.eat(Tok::Comma)
                || self.is_eof()
                || self.is_clause_keyword()
                || self.cur().kind == Tok::RParen
            {
                break;
            }
        }
        Ok(items)
    }

    fn parse_wildcard_modifiers(&mut self, table: Option<String>) -> Result<SelectItem, SqlError> {
        let (mut exclude, mut replace) = (Vec::new(), Vec::new());
        loop {
            if self.eat_kw("exclude") {
                if self.cur().kind == Tok::LParen {
                    exclude.extend(self.parse_paren_idents()?);
                } else {
                    exclude.push(self.parse_ident()?.0);
                }
            } else if self.eat_kw("replace") {
                replace.extend(self.parse_paren_list(|p| {
                    let e = p.parse_expr(0)?;
                    p.expect_kw("as")?;
                    Ok((e, p.parse_ident()?.0))
                })?);
            } else {
                break;
            }
        }
        Ok(SelectItem::Wildcard {
            table,
            exclude,
            replace,
        })
    }

    fn parse_group_by(&mut self) -> Result<GroupByClause, SqlError> {
        if self.eat_kw("all") {
            return Ok(GroupByClause::All);
        }
        Ok(GroupByClause::Items(self.parse_comma_list(|p| {
            if p.eat_kw("rollup") {
                Ok(GroupByItem::Rollup(p.parse_expr_parens_list()?))
            } else if p.eat_kw("cube") {
                Ok(GroupByItem::Cube(p.parse_expr_parens_list()?))
            } else if p.is_kw("grouping") && p.peek_is_kw(1, "sets") {
                p.pos += 2;
                let sets = p.parse_paren_list(|q| {
                    if q.cur().kind == Tok::LParen {
                        q.parse_expr_parens_list()
                    } else {
                        Ok(vec![q.parse_expr(0)?])
                    }
                })?;
                Ok(GroupByItem::GroupingSets(sets))
            } else {
                Ok(GroupByItem::Expr(p.parse_expr(0)?))
            }
        })?))
    }

    pub(super) fn parse_order_by(&mut self) -> Result<Vec<OrderByItem>, SqlError> {
        self.expect_kw("order")?;
        self.expect_kw("by")?;
        self.parse_comma_list(|p| {
            let expr = p.parse_expr(0)?;
            let descending = if p.eat_kw("desc") {
                true
            } else {
                let _ = p.eat_kw("asc");
                false
            };
            let nulls_first = if p.eat_kw("nulls") {
                if p.eat_kw("first") {
                    Some(true)
                } else if p.eat_kw("last") {
                    Some(false)
                } else {
                    return Err(p.err_here("expected FIRST or LAST after NULLS"));
                }
            } else {
                None
            };
            Ok(OrderByItem {
                expr,
                descending,
                nulls_first,
            })
        })
    }

    fn parse_nonneg_usize(&mut self, kw: &str) -> Result<usize, SqlError> {
        if let Tok::Int(n) = self.cur().kind
            && n >= 0
        {
            let v = usize::try_from(n)
                .map_err(|_| self.err_here(format!("{kw} value out of range")))?;
            self.pos += 1;
            Ok(v)
        } else {
            Err(self.err_here(format!("expected non-negative integer after {kw}")))
        }
    }

    fn parse_limit_offset(&mut self) -> Result<(Option<usize>, usize), SqlError> {
        let (mut limit, mut offset) = (None, 0usize);
        loop {
            if self.eat_kw("limit") {
                limit = (!self.eat_kw("all"))
                    .then(|| self.parse_nonneg_usize("LIMIT"))
                    .transpose()?;
            } else if self.eat_kw("offset") {
                offset = self.parse_nonneg_usize("OFFSET")?;
                let _ = self.eat_kw("rows") || self.eat_kw("row");
            } else {
                break;
            }
        }
        Ok((limit, offset))
    }

    fn parse_from_clause(&mut self) -> Result<TableRef, SqlError> {
        let mut left = self.parse_join_chain()?;
        let mut chain_steps = 0usize;
        while self.eat(Tok::Comma) {
            let offset = self.offset();
            self.step_chain(&mut chain_steps, offset)?;
            let right = self.parse_join_chain()?;
            left = TableRef::Join {
                left: Box::new(left),
                right: Box::new(right),
                kind: JoinKind::Inner,
                natural: false,
                cross: true,
                on: None,
                using: Vec::new(),
                offset,
            };
        }
        Ok(left)
    }

    fn parse_join_kind(&mut self) -> Option<(JoinKind, bool)> {
        let idx = self.eat_any_kw(&["cross", "inner", "semi", "anti", "left", "right", "full"])?;
        if idx == 4 {
            let k = if self.eat_kw("semi") {
                JoinKind::Semi
            } else if self.eat_kw("anti") {
                JoinKind::Anti
            } else {
                let _ = self.eat_kw("outer");
                JoinKind::Left
            };
            return Some((k, false));
        }
        if idx >= 5 {
            let _ = self.eat_kw("outer");
        }
        let kinds = [
            (JoinKind::Inner, true),
            (JoinKind::Inner, false),
            (JoinKind::Semi, false),
            (JoinKind::Anti, false),
            (JoinKind::Left, false),
            (JoinKind::Right, false),
            (JoinKind::Full, false),
        ];
        Some(kinds[idx])
    }

    fn parse_join_chain(&mut self) -> Result<TableRef, SqlError> {
        let mut left = self.parse_table_factor()?;
        let mut chain_steps = 0usize;
        loop {
            let offset = self.offset();
            let natural = self.eat_kw("natural");
            let (kind, cross) = if self.eat_kw("join") {
                (JoinKind::Inner, false)
            } else if let Some(pair) = self.parse_join_kind() {
                self.expect_kw("join")?;
                pair
            } else if natural {
                return Err(self.err_here("expected JOIN after NATURAL"));
            } else {
                break;
            };
            self.step_chain(&mut chain_steps, offset)?;
            let right = self.parse_table_factor()?;
            let on = self.parse_opt_expr_kw("on", 0)?;
            let using = if on.is_none() && self.eat_kw("using") {
                self.parse_paren_idents()?
            } else {
                Vec::new()
            };
            left = TableRef::Join {
                left: Box::new(left),
                right: Box::new(right),
                kind,
                natural,
                cross,
                on,
                using,
                offset,
            };
        }
        Ok(left)
    }

    fn parse_table_factor(&mut self) -> Result<TableRef, SqlError> {
        self.with_depth(|p| {
            let offset = p.offset();
            let lateral = p.eat_kw("lateral");
            let (kind, allows_cols) = if p.eat_kw("unnest") {
                let expr = p.in_parens(|q| q.parse_expr(0))?;
                let with_ordinality = p.is_kw("with") && p.peek_is_kw(1, "ordinality");
                if with_ordinality {
                    p.pos += 2;
                }
                (TableFactor::Unnest(expr, with_ordinality), true)
            } else if let Tok::Embed { lang, body, target } = &p.cur().kind {
                let (lang, body, target_raw) = (lang.clone(), body.clone(), target.clone());
                p.pos += 1;
                let target = target_raw
                    .map(|(sql_src, toff)| -> Result<Box<Stmt>, SqlError> {
                        let shift = |mut e: SqlError| {
                            e.offset = e.offset.saturating_add(toff);
                            e
                        };
                        let toks = super::super::lex::tokenize(&sql_src).map_err(shift)?;
                        let rem = p.max_depth.saturating_sub(p.depth);
                        super::parse_statement(&toks, rem)
                            .map(Box::new)
                            .map_err(shift)
                    })
                    .transpose()?;
                (TableFactor::Embed(lang, body, target), false)
            } else if p.is_kw("pivot") {
                (TableFactor::Pivot(Box::new(p.parse_pivot()?)), false)
            } else if p.is_kw("unpivot") {
                (TableFactor::Unpivot(Box::new(p.parse_unpivot()?)), false)
            } else if p.cur().kind == Tok::LParen {
                let f = p.in_parens(|q| {
                    if q.eat_kw("values") {
                        Ok(TableFactor::Values(
                            q.parse_comma_list(Self::parse_expr_parens_list)?,
                        ))
                    } else {
                        Ok(TableFactor::Subquery(Box::new(q.parse_stmt()?), lateral))
                    }
                })?;
                (f, true)
            } else if lateral {
                return Err(p.err_here("expected subquery or UNNEST after LATERAL"));
            } else if let Some(name) = match &p.cur().kind {
                Tok::Str(s) => Some(s.clone()),
                Tok::Param(param) => Some(format!("${param}")),
                _ => None,
            } {
                p.pos += 1;
                (TableFactor::Table(name, Vec::new()), false)
            } else {
                let (name, _) = p.parse_ident()?;
                let mut path = Vec::new();
                while p.eat(Tok::Dot) {
                    path.push(p.parse_ident()?.0);
                }
                (TableFactor::Table(name, path), false)
            };
            let (alias, col_aliases) = if allows_cols {
                p.parse_optional_table_alias()?
            } else {
                (p.parse_optional_alias()?, Vec::new())
            };
            Ok(TableRef::Factor {
                kind,
                alias,
                col_aliases,
                offset,
            })
        })
    }

    fn parse_pivot(&mut self) -> Result<PivotStmt, SqlError> {
        self.with_depth(|p| {
            let offset = p.offset();
            p.expect_kw("pivot")?;
            let input = p.parse_table_factor()?;
            p.expect_kw("on")?;
            let on_expr = p.parse_expr(31)?;
            let in_values = if p.eat_kw("in") {
                p.parse_paren_list(Self::parse_literal_value)?
            } else {
                Vec::new()
            };
            p.expect_kw("using")?;
            let aggs = p.parse_comma_list(|q| {
                let e = q.parse_expr(0)?;
                Ok((e, q.parse_optional_alias()?))
            })?;
            let group_by = if p.eat_kw("group") {
                p.expect_kw("by")?;
                p.parse_comma_list(|q| q.parse_expr(0))?
            } else {
                Vec::new()
            };
            Ok(PivotStmt {
                input,
                on_expr,
                in_values,
                aggs,
                group_by,
                offset,
            })
        })
    }

    fn parse_unpivot(&mut self) -> Result<UnpivotStmt, SqlError> {
        self.with_depth(|p| {
            let offset = p.offset();
            p.expect_kw("unpivot")?;
            let input = p.parse_table_factor()?;
            p.expect_kw("on")?;
            let on_cols = p.parse_comma_list(|q| Ok(q.parse_ident()?.0))?;
            p.expect_kw("into")?;
            p.expect_kw("name")?;
            let (name_col, _) = p.parse_ident()?;
            p.expect_kw("value")?;
            let (value_col, _) = p.parse_ident()?;
            let include_nulls = if p.eat_kw("include") {
                p.expect_kw("nulls")?;
                true
            } else {
                false
            };
            Ok(UnpivotStmt {
                input,
                on_cols,
                name_col,
                value_col,
                include_nulls,
                offset,
            })
        })
    }

    fn parse_literal_value(&mut self) -> Result<ScalarValue, SqlError> {
        if let Some(lit) = self.try_parse_scalar_lit() {
            return Ok(lit);
        }
        if self.eat(Tok::Minus) {
            let v = match self.cur().kind {
                Tok::Int(n) => ScalarValue::Int64(-n),
                Tok::BigInt(u) if u == (i64::MIN as u64) => ScalarValue::Int64(i64::MIN),
                Tok::BigInt(u) => ScalarValue::Float64(-(u as f64)),
                Tok::Float(f) => ScalarValue::Float64(-f),
                _ => return Err(self.err_here("expected numeric literal after '-'")),
            };
            self.pos += 1;
            return Ok(v);
        }
        Err(self.err_here("expected constant literal"))
    }
}
