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

type OrderByAllDir = (bool, Option<bool>);
type ParsedOrderBy = (Vec<OrderByItem>, Option<OrderByAllDir>);

fn make_set_op(kind: SetOpKind, all: bool, by_name: bool, left: Stmt, right: Stmt) -> Stmt {
    Stmt::SetOp(Box::new(SetOpStmt {
        kind,
        all,
        by_name,
        left,
        right,
        order_limit: OrderLimit::default(),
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
            let by_name = if kind == SetOpKind::Union && self.eat_kw("by") {
                self.expect_kw("name")?;
                true
            } else {
                false
            };
            let (right, r_paren) = self.parse_intersect_op()?;
            (last_paren, is_set_op) = (r_paren, true);
            left = make_set_op(kind, all, by_name, left, right);
        }
        if is_set_op && let Stmt::SetOp(so) = &mut left {
            if !last_paren {
                let mut cur = &mut so.right;
                while let Stmt::SetOp(r) = cur {
                    cur = &mut r.right;
                }
                if let Stmt::Select(sel) = cur {
                    let (src, dst) = (&mut sel.order_limit, &mut so.order_limit);
                    if (!src.order_by.is_empty() || src.order_by_all.is_some())
                        && dst.order_by.is_empty()
                        && dst.order_by_all.is_none()
                    {
                        dst.order_by = core::mem::take(&mut src.order_by);
                        dst.order_by_all = src.order_by_all.take();
                    }
                    if src.limit.is_some() && dst.limit.is_none() {
                        dst.limit = src.limit.take();
                    }
                    if src.offset != 0 && dst.offset == 0 {
                        dst.offset = core::mem::take(&mut src.offset);
                    }
                }
            }
            let tail = self.parse_order_limit()?;
            if !tail.order_by.is_empty() || tail.order_by_all.is_some() {
                so.order_limit.order_by = tail.order_by;
                so.order_limit.order_by_all = tail.order_by_all;
            }
            if tail.limit.is_some() {
                so.order_limit.limit = tail.limit;
            }
            if tail.offset != 0 {
                so.order_limit.offset = tail.offset;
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
            left = make_set_op(SetOpKind::Intersect, all, false, left, right);
        }
        Ok((left, last_paren))
    }

    fn parse_query_term(&mut self) -> Result<(Stmt, bool), SqlError> {
        if self.cur().kind == Tok::LParen {
            return Ok((self.in_parens(Self::parse_stmt)?, true));
        }
        let stmt = if self.eat_kw("values") {
            let off = self.offset();
            let rows = self.parse_comma_list(Self::parse_expr_parens_list)?;
            let tail = self.parse_order_limit()?;
            if !tail.order_by.is_empty()
                || tail.order_by_all.is_some()
                || tail.limit.is_some()
                || tail.offset != 0
            {
                Stmt::Select(Box::new(SelectStmt {
                    items: vec![SelectItem::wildcard(None)],
                    from: Some(TableRef::Factor {
                        kind: TableFactor::Values(rows),
                        alias: Some(String::from("_values")),
                        col_aliases: Vec::new(),
                        offset: off,
                    }),
                    order_limit: tail,
                    ..SelectStmt::default()
                }))
            } else {
                Stmt::Values(rows)
            }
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
        let order_limit = self.parse_order_limit()?;
        Ok(Stmt::Select(Box::new(SelectStmt {
            distinct,
            items,
            from,
            where_expr,
            group_by,
            having,
            windows,
            qualify,
            order_limit,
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
        let (mut exclude, mut replace, mut rename) = (Vec::new(), Vec::new(), Vec::new());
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
            } else if self.eat_kw("rename") {
                rename.extend(self.parse_paren_list(|p| {
                    let off = p.offset();
                    let (old, _) = p.parse_ident()?;
                    p.expect_kw("as")?;
                    let (new_name, _) = p.parse_ident()?;
                    Ok((old, new_name, off))
                })?);
            } else {
                break;
            }
        }
        Ok(SelectItem::Wildcard {
            table,
            exclude,
            replace,
            rename,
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

    fn parse_order_dir(&mut self) -> Result<(bool, Option<bool>), SqlError> {
        let descending = if self.eat_kw("desc") {
            true
        } else {
            let _ = self.eat_kw("asc");
            false
        };
        let nulls_first = if self.eat_kw("nulls") {
            if self.eat_kw("first") {
                Some(true)
            } else if self.eat_kw("last") {
                Some(false)
            } else {
                return Err(self.err_here("expected FIRST or LAST after NULLS"));
            }
        } else {
            None
        };
        Ok((descending, nulls_first))
    }

    pub(super) fn parse_order_by_clause(&mut self) -> Result<ParsedOrderBy, SqlError> {
        self.expect_kw("order")?;
        self.expect_kw("by")?;
        if self.eat_kw("all") {
            let dir = self.parse_order_dir()?;
            if self.cur().kind == Tok::Comma {
                return Err(
                    self.err_here("ORDER BY ALL cannot be combined with other ORDER BY items")
                );
            }
            return Ok((Vec::new(), Some(dir)));
        }
        let items = self.parse_comma_list(|p| {
            let expr = p.parse_expr(0)?;
            let (descending, nulls_first) = p.parse_order_dir()?;
            Ok(OrderByItem {
                expr,
                descending,
                nulls_first,
            })
        })?;
        Ok((items, None))
    }

    pub(super) fn parse_order_by(&mut self) -> Result<Vec<OrderByItem>, SqlError> {
        let (items, ord_all) = self.parse_order_by_clause()?;
        if ord_all.is_some() {
            return Err(self.err_here("ORDER BY ALL is not supported in this clause"));
        }
        Ok(items)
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

    fn parse_order_limit(&mut self) -> Result<OrderLimit, SqlError> {
        let (order_by, order_by_all) = if self.is_kw("order") {
            self.parse_order_by_clause()?
        } else {
            (Vec::new(), None)
        };
        let (limit, offset) = self.parse_limit_offset()?;
        Ok(OrderLimit {
            order_by,
            order_by_all,
            limit,
            offset,
        })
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
                asof_tolerance: None,
                offset,
            };
        }
        Ok(left)
    }

    fn parse_join_kind(&mut self) -> Result<Option<(JoinKind, bool)>, SqlError> {
        if self.eat_kw("asof") {
            if self.is_kw("right") || self.is_kw("full") {
                return Err(self.err_here("ASOF JOIN only supports INNER and LEFT variants"));
            }
            if self.eat_kw("left") {
                let _ = self.eat_kw("outer");
                return Ok(Some((JoinKind::AsofLeft, false)));
            }
            let _ = self.eat_kw("inner");
            return Ok(Some((JoinKind::AsofInner, false)));
        }
        let Some(idx) =
            self.eat_any_kw(&["cross", "inner", "semi", "anti", "left", "right", "full"])
        else {
            return Ok(None);
        };
        if idx == 1 && self.eat_kw("asof") {
            return Ok(Some((JoinKind::AsofInner, false)));
        }
        if idx == 4 {
            let k = if self.eat_kw("semi") {
                JoinKind::Semi
            } else if self.eat_kw("anti") {
                JoinKind::Anti
            } else if self.eat_kw("asof") {
                JoinKind::AsofLeft
            } else {
                let _ = self.eat_kw("outer");
                if self.eat_kw("asof") {
                    JoinKind::AsofLeft
                } else {
                    JoinKind::Left
                }
            };
            return Ok(Some((k, false)));
        }
        if idx >= 5 {
            let _ = self.eat_kw("outer");
            if self.is_kw("asof") {
                return Err(self.err_here("ASOF JOIN only supports INNER and LEFT variants"));
            }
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
        Ok(Some(kinds[idx]))
    }

    fn parse_join_chain(&mut self) -> Result<TableRef, SqlError> {
        let mut left = self.parse_table_factor()?;
        let mut chain_steps = 0usize;
        loop {
            let offset = self.offset();
            let natural = self.eat_kw("natural");
            let (kind, cross) = if self.eat_kw("join") {
                (JoinKind::Inner, false)
            } else if let Some(pair) = self.parse_join_kind()? {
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
            let asof_tolerance = if matches!(kind, JoinKind::AsofInner | JoinKind::AsofLeft)
                && self.eat_kw("tolerance")
            {
                Some(self.parse_expr(0)?)
            } else {
                None
            };
            left = TableRef::Join {
                left: Box::new(left),
                right: Box::new(right),
                kind,
                natural,
                cross,
                on,
                using,
                asof_tolerance,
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
            } else if p.is_kw("generate_series") && p.peek(1).kind == Tok::LParen {
                p.pos += 1;
                let args = p.parse_expr_parens_list()?;
                (TableFactor::GenerateSeries(args), true)
            } else if let Tok::Embed { lang, body, target } = &p.cur().kind {
                let (lang, body, target_raw) = (lang.clone(), body.clone(), target.clone());
                p.pos += 1;
                let target =
                    p.parse_embed_target(target_raw, false, super::parse_statement_with_depths)?;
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
            } else if let Some((name, is_str_lit)) = match &p.cur().kind {
                Tok::Str(s) => Some((s.clone(), true)),
                Tok::Param(param) => Some((format!("${param}"), false)),
                _ => None,
            } {
                p.pos += 1;
                (TableFactor::Table(name, Vec::new(), is_str_lit), true)
            } else if matches!(&p.cur().kind, Tok::Ident(_)) && p.peek(1).kind == Tok::LParen {
                let (name, _) = p.parse_ident()?;
                let mut seen_named = false;
                let args = p.parse_paren_list(|q| {
                    let arg_off = q.offset();
                    let next = q.peek(1);
                    let is_eq = next.kind == Tok::BinOp(super::super::lex::LexBinOp::Eq)
                        && next.end - next.offset == 1;
                    let is_named = match &q.cur().kind {
                        Tok::Ident(s) => {
                            next.kind == Tok::FatArrow
                                || (is_eq
                                    && !s.eq_ignore_ascii_case("true")
                                    && !s.eq_ignore_ascii_case("false")
                                    && !s.eq_ignore_ascii_case("null"))
                        }
                        Tok::QuotedIdent(_) => next.kind == Tok::FatArrow || is_eq,
                        _ => false,
                    };
                    if is_named {
                        seen_named = true;
                        let (arg_name, _) = q.parse_ident()?;
                        q.bump(); // consume `=>` or single-char `=`
                        let value = q.parse_expr(0)?;
                        Ok(TableFuncArg {
                            name: Some(arg_name),
                            value,
                            offset: arg_off,
                        })
                    } else {
                        let value = q.parse_expr(0)?;
                        if seen_named {
                            return Err(SqlError::new(
                                arg_off,
                                crate::lang::CompileErrorKind::Syntax,
                                "positional argument cannot follow a named argument in table function call",
                            ));
                        }
                        Ok(TableFuncArg {
                            name: None,
                            value,
                            offset: arg_off,
                        })
                    }
                })?;
                (
                    TableFactor::TableFunc {
                        name,
                        args,
                        offset,
                    },
                    true,
                )
            } else {
                let (name, _) = p.parse_ident()?;
                let mut path = Vec::new();
                while p.eat(Tok::Dot) {
                    path.push(p.parse_ident()?.0);
                }
                if !path.is_empty() && p.cur().kind == Tok::LParen {
                    let full = format!("{name}.{}", path.join("."));
                    return Err(p.err_here(format!(
                        "qualified table functions ('{full}(...)') are not supported"
                    )));
                }
                (TableFactor::Table(name, path, false), true)
            };
            let is_postfix_piv =
                |p: &Self| (p.is_kw("pivot") || p.is_kw("unpivot")) && p.peek(1).kind == Tok::LParen;
            let (alias, col_aliases) = if is_postfix_piv(p) {
                (None, Vec::new())
            } else if allows_cols {
                p.parse_optional_table_alias()?
            } else {
                (p.parse_optional_alias()?, Vec::new())
            };
            let mut cur = TableRef::Factor {
                kind,
                alias,
                col_aliases,
                offset,
            };
            // SQL-standard / Snowflake / DuckDB postfix table-modifier `tbl PIVOT (...)` / `UNPIVOT (...)`.
            let mut chain_steps = 0usize;
            while is_postfix_piv(p) {
                let mod_off = p.offset();
                p.step_chain(&mut chain_steps, mod_off)?;
                let kind = if p.eat_kw("pivot") {
                    let (aggs, on_expr, in_values) = p.in_parens(|q| {
                        let aggs = q.parse_comma_list(|r| {
                            let e = r.parse_expr(0)?;
                            let alias = if r.is_kw("for") {
                                None
                            } else {
                                r.parse_optional_alias()?
                            };
                            Ok((e, alias))
                        })?;
                        q.expect_kw("for")?;
                        let on_expr = q.parse_expr(31)?;
                        q.expect_kw("in")?;
                        let in_values = q.parse_paren_list(Self::parse_literal_value)?;
                        Ok((aggs, on_expr, in_values))
                    })?;
                    TableFactor::Pivot(Box::new(PivotStmt {
                        input: cur,
                        on_expr,
                        in_values,
                        aggs,
                        group_by: Vec::new(),
                        offset: mod_off,
                    }))
                } else {
                    p.pos += 1; // consume `unpivot`
                    let (value_col, name_col, on_cols) = p.in_parens(|q| {
                        let (val_col, _) = q.parse_ident()?;
                        q.expect_kw("for")?;
                        let (nm_col, _) = q.parse_ident()?;
                        q.expect_kw("in")?;
                        let cols = q.parse_paren_list(|r| Ok(r.parse_ident()?.0))?;
                        Ok((val_col, nm_col, cols))
                    })?;
                    TableFactor::Unpivot(Box::new(UnpivotStmt {
                        input: cur,
                        on_cols,
                        name_col,
                        value_col,
                        include_nulls: false,
                        offset: mod_off,
                    }))
                };
                let post_alias = if is_postfix_piv(p) {
                    None
                } else {
                    p.parse_optional_alias()?
                };
                cur = TableRef::Factor {
                    kind,
                    alias: post_alias,
                    col_aliases: Vec::new(),
                    offset: mod_off,
                };
            }
            Ok(cur)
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
