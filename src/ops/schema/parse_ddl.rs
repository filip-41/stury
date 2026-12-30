//! SQL DDL (`CREATE TABLE` / folded `ALTER TABLE`) and native `.sty` columnar metadata loaders
//! (`#![no_std] + alloc`, `#![forbid(unsafe_code)]`, reusing `lang::sql::lex` via `__sql_lex`).

#![forbid(unsafe_code)]

use alloc::collections::BTreeMap;
use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::lang::sql::lex::{LexBinOp, Tok, Token, tokenize_ddl};

#[cfg(all(test, feature = "fmt-sty"))]
use super::ir::ArraySpec;
use super::ir::{
    BinSpec, BinaryEncoding, Decimal128, NodeKind, NodeMeta, NumSpec, ObjectSpec, POW10_U128,
    PropEntry, RegexDialect, SchemaDoc, SchemaLiteral, SchemaNode, SchemaNodeId, SchemaType,
    StrSpec, StringFormat, WhiteSpaceMode, node_flags, normalize_pattern,
};
use super::{SchemaDialect, SchemaError, SchemaLoadOptions};

const MAX_CHECK_DEPTH: usize = 128;

fn ddl_syn(offset: usize, msg: impl Into<String>) -> SchemaError {
    SchemaError::Syntax {
        dialect: SchemaDialect::SqlDdl,
        offset,
        message: msg.into(),
    }
}

#[derive(Clone, Debug)]
enum SqlType {
    Bool,
    IntRange(i128, i128),
    Float,
    Numeric(Option<u8>, Option<u8>),
    Char(Option<u32>),
    Text,
    Binary(Option<u32>),
    Fmt(StringFormat),
    Json,
}

#[derive(Clone, Debug)]
struct ColDef {
    name: String,
    sql_type: SqlType,
    not_null: bool,
    primary_key: bool,
    unique: bool,
    has_default: bool,
    checks: Vec<(String, Vec<Token>)>,
}

#[derive(Clone, Debug)]
struct TableDef {
    name: String,
    columns: Vec<ColDef>,
    table_checks: Vec<(String, Vec<Token>)>,
    primary_key_cols: Vec<String>,
    unique_groups: Vec<Vec<String>>,
}

impl TableDef {
    fn find_col_mut(&mut self, name: &str) -> Option<&mut ColDef> {
        self.columns
            .iter_mut()
            .find(|c| c.name.eq_ignore_ascii_case(name))
    }

    fn resolve_key_col_list(&self, toks: &[Token]) -> Vec<String> {
        let mut cols = Vec::new();
        let mut expect_col = true;
        for t in toks {
            if t.kind == Tok::Comma {
                expect_col = true;
            } else if expect_col {
                if let Some(cn) = t.kind.ident_str()
                    && let Some(c) = self
                        .columns
                        .iter()
                        .find(|c| c.name.eq_ignore_ascii_case(cn))
                {
                    cols.push(c.name.clone());
                }
                expect_col = false;
            }
        }
        cols
    }

    fn key_constraints(&self) -> Vec<(bool, Vec<String>)> {
        let mut out: Vec<(bool, Vec<String>)> = Vec::new();
        let mut seen_sets: Vec<Vec<String>> = Vec::new();
        let mut push_unique = |is_pk: bool, cols: Vec<String>| {
            if cols.is_empty() {
                return;
            }
            let mut key: Vec<String> = cols.iter().map(|s| s.to_ascii_lowercase()).collect();
            key.sort();
            key.dedup();
            if !seen_sets.contains(&key) {
                seen_sets.push(key);
                out.push((is_pk, cols));
            }
        };
        let pk_cols = if !self.primary_key_cols.is_empty() {
            self.primary_key_cols.clone()
        } else {
            self.columns
                .iter()
                .filter(|c| c.primary_key)
                .map(|c| c.name.clone())
                .collect()
        };
        push_unique(true, pk_cols);
        for c in &self.columns {
            if c.unique {
                push_unique(false, vec![c.name.clone()]);
            }
        }
        for grp in &self.unique_groups {
            push_unique(false, grp.clone());
        }
        out
    }
}

struct TokCursor<'a> {
    toks: &'a [Token],
    pos: usize,
}

impl<'a> TokCursor<'a> {
    fn new(toks: &'a [Token]) -> Self {
        Self { toks, pos: 0 }
    }
    fn peek(&self) -> Option<&'a Tok> {
        self.toks.get(self.pos).map(|t| &t.kind)
    }
    fn is_kw(&self, kw: &str) -> bool {
        self.peek()
            .and_then(Tok::kw_str)
            .is_some_and(|s| s.eq_ignore_ascii_case(kw))
    }
    fn eat_tok(&mut self, t: &Tok) -> bool {
        let ok = self.peek() == Some(t);
        self.pos += usize::from(ok);
        ok
    }
    fn eat_kw(&mut self, kw: &str) -> bool {
        self.eat_kws(&[kw])
    }
    fn eat_kws(&mut self, kws: &[&str]) -> bool {
        let ok = kws.iter().enumerate().all(|(i, kw)| {
            self.toks
                .get(self.pos + i)
                .and_then(|t| t.kind.kw_str())
                .is_some_and(|s| s.eq_ignore_ascii_case(kw))
        });
        if ok {
            self.pos += kws.len();
        }
        ok
    }
}

struct DdlParser<'a> {
    sql: &'a str,
    cur: TokCursor<'a>,
}

impl DdlParser<'_> {
    fn off(&self) -> usize {
        self.cur
            .toks
            .get(self.cur.pos)
            .map_or(self.sql.len(), |t| t.offset)
    }
    fn expect_ident(&mut self) -> Result<String, SchemaError> {
        let s = self
            .cur
            .peek()
            .and_then(Tok::ident_str)
            .ok_or_else(|| ddl_syn(self.off(), "expected SQL identifier"))?;
        let r = String::from(s);
        self.cur.pos += 1;
        Ok(r)
    }
    fn parse_table_name(&mut self) -> Result<String, SchemaError> {
        let mut name = self.expect_ident()?;
        while self.cur.eat_tok(&Tok::Dot) {
            name = self.expect_ident()?;
        }
        Ok(name)
    }
    fn parse_paren_tokens(&mut self) -> Result<(String, Vec<Token>), SchemaError> {
        let open_off = self.off();
        if !self.cur.eat_tok(&Tok::LParen) {
            return Err(ddl_syn(open_off, "expected '('"));
        }
        let (mut depth, mut inner) = (1usize, Vec::new());
        while let Some(t) = self.cur.toks.get(self.cur.pos) {
            if t.kind == Tok::LParen {
                depth += 1;
            } else if t.kind == Tok::RParen {
                depth -= 1;
                if depth == 0 {
                    self.cur.pos += 1;
                    let raw = self.sql.get(open_off + 1..t.offset).unwrap_or("").trim();
                    return Ok((String::from(raw), inner));
                }
            }
            inner.push(t.clone());
            self.cur.pos += 1;
        }
        Err(ddl_syn(open_off, "unclosed '(' in SQL DDL"))
    }
    fn parse_opt_parens(&mut self) -> Result<Option<Vec<Token>>, SchemaError> {
        if self.cur.peek() == Some(&Tok::LParen) {
            Ok(Some(self.parse_paren_tokens()?.1))
        } else {
            Ok(None)
        }
    }
    fn parse_sql_type(&mut self) -> Result<SqlType, SchemaError> {
        let up = self.expect_ident()?.to_ascii_uppercase();
        if up == "DOUBLE" {
            let _ = self.cur.eat_kw("PRECISION");
            return Ok(SqlType::Float);
        }
        if up == "CHARACTER" {
            let _ = self.cur.eat_kw("VARYING");
            return Ok(SqlType::Char(
                self.parse_opt_parens()?
                    .and_then(|v| parse_u32_tok(v.first())),
            ));
        }
        let args = self.parse_opt_parens()?;
        let (a, b) = match args.as_deref() {
            Some(v) => (
                parse_u32_tok(v.first()),
                v.get(1)
                    .is_some_and(|t| t.kind == Tok::Comma)
                    .then(|| parse_u32_tok(v.get(2)))
                    .flatten(),
            ),
            None => (None, None),
        };
        if matches!(
            up.as_str(),
            "TIME" | "TIMESTAMP" | "TIMESTAMPTZ" | "DATETIME"
        ) && (self.cur.eat_kw("WITH") || self.cur.eat_kw("WITHOUT"))
        {
            let _ = self.cur.eat_kws(&["TIME", "ZONE"]);
        }
        Ok(match up.as_str() {
            "BOOL" | "BOOLEAN" => SqlType::Bool,
            "TINYINT" | "INT1" => SqlType::IntRange(i8::MIN as i128, i8::MAX as i128),
            "SMALLINT" | "INT2" => SqlType::IntRange(i16::MIN as i128, i16::MAX as i128),
            "INT" | "INTEGER" | "INT4" | "SERIAL" => {
                SqlType::IntRange(i32::MIN as i128, i32::MAX as i128)
            }
            "BIGINT" | "INT8" | "BIGSERIAL" => {
                SqlType::IntRange(i64::MIN as i128, i64::MAX as i128)
            }
            "REAL" | "FLOAT" | "FLOAT4" | "FLOAT8" => SqlType::Float,
            "NUMERIC" | "DECIMAL" | "DEC" => parse_numeric_type(up, args.as_deref(), a, b)?,
            "CHAR" | "NCHAR" | "VARCHAR" | "NVARCHAR" => SqlType::Char(a),
            "BYTEA" | "BLOB" | "BINARY" | "VARBINARY" => SqlType::Binary(a),
            "DATE" => SqlType::Fmt(StringFormat::Date),
            "TIME" => SqlType::Fmt(StringFormat::Time),
            "TIMESTAMP" | "TIMESTAMPTZ" | "DATETIME" => SqlType::Fmt(StringFormat::DateTime),
            "UUID" => SqlType::Fmt(StringFormat::Uuid),
            "JSON" | "JSONB" => SqlType::Json,
            _ => SqlType::Text,
        })
    }
    fn parse_col_def(&mut self) -> Result<ColDef, SchemaError> {
        let mut col = ColDef {
            name: self.expect_ident()?,
            sql_type: self.parse_sql_type()?,
            not_null: false,
            primary_key: false,
            unique: false,
            has_default: false,
            checks: Vec::new(),
        };
        while self
            .cur
            .peek()
            .is_some_and(|t| !matches!(t, Tok::Comma | Tok::RParen | Tok::Semicolon))
        {
            if self.cur.eat_kw("CONSTRAINT") {
                let _ = self.expect_ident()?;
            } else if self.cur.eat_kws(&["NOT", "NULL"]) {
                col.not_null = true;
            } else if self.cur.eat_kw("NULL") {
                col.not_null = false;
            } else if self.cur.eat_kws(&["PRIMARY", "KEY"]) {
                (col.primary_key, col.not_null) = (true, true);
            } else if self.cur.eat_kw("UNIQUE") {
                col.unique = true;
            } else if self.cur.eat_kw("DEFAULT") {
                col.has_default = true;
                self.skip_default_expr()?;
            } else if self.cur.eat_kw("CHECK") {
                col.checks.push(self.parse_paren_tokens()?);
            } else if self.cur.eat_kw("REFERENCES") {
                let _ = self.parse_table_name()?;
                let _ = self.parse_opt_parens()?;
                while self.cur.eat_kw("ON") {
                    let (_, _) = (self.expect_ident(), self.expect_ident());
                    if ["NULL", "DEFAULT", "ACTION"]
                        .iter()
                        .any(|k| self.cur.is_kw(k))
                    {
                        self.cur.pos += 1;
                    }
                }
            } else {
                self.cur.pos += 1;
                let _ = self.parse_opt_parens()?;
            }
        }
        Ok(col)
    }
    fn skip_default_expr(&mut self) -> Result<(), SchemaError> {
        if self.parse_opt_parens()?.is_some() {
            return Ok(());
        }
        if matches!(self.cur.peek(), Some(Tok::Plus | Tok::Minus)) {
            self.cur.pos += 1;
        }
        if self.cur.pos < self.cur.toks.len() {
            self.cur.pos += 1;
            let _ = self.parse_opt_parens()?;
        }
        Ok(())
    }
    fn parse_all_tables(&mut self) -> Result<Vec<TableDef>, SchemaError> {
        let (mut tables, mut by_name): (Vec<TableDef>, BTreeMap<String, usize>) =
            (Vec::new(), BTreeMap::new());
        while self.cur.pos < self.cur.toks.len() {
            if self.cur.eat_tok(&Tok::Semicolon) {
                continue;
            }
            if self.cur.eat_kw("CREATE") {
                let _ = self.cur.eat_kw("TEMPORARY") || self.cur.eat_kw("TEMP");
                if !self.cur.eat_kw("TABLE") {
                    self.skip_to_semi();
                    continue;
                }
                let _ = self.cur.eat_kws(&["IF", "NOT", "EXISTS"]);
                let name = self.parse_table_name()?;
                let open_off = self.off();
                if !self.cur.eat_tok(&Tok::LParen) {
                    return Err(ddl_syn(open_off, "expected '(' after CREATE TABLE name"));
                }
                let mut table = TableDef {
                    name: name.clone(),
                    columns: Vec::new(),
                    table_checks: Vec::new(),
                    primary_key_cols: Vec::new(),
                    unique_groups: Vec::new(),
                };
                let mut closed = false;
                while let Some(tok) = self.cur.peek() {
                    if *tok == Tok::RParen {
                        self.cur.pos += 1;
                        closed = true;
                        break;
                    }
                    let save = self.cur.pos;
                    if !self.try_parse_table_constraint(&mut table, true)? {
                        self.cur.pos = save;
                        table.columns.push(self.parse_col_def()?);
                    }
                    self.cur.eat_tok(&Tok::Comma);
                }
                if !closed {
                    return Err(ddl_syn(open_off, "unclosed '(' in CREATE TABLE"));
                }
                self.skip_to_semi();
                by_name.insert(name.to_ascii_lowercase(), tables.len());
                tables.push(table);
            } else if self.cur.eat_kws(&["ALTER", "TABLE"]) {
                let _ = self.cur.eat_kws(&["IF", "EXISTS"]);
                let name = self.parse_table_name()?;
                let Some(&ti) = by_name.get(&name.to_ascii_lowercase()) else {
                    return Err(SchemaError::UnresolvedRef { uri: name });
                };
                loop {
                    self.parse_alter_action(&mut tables[ti])?;
                    if !self.cur.eat_tok(&Tok::Comma) {
                        break;
                    }
                }
                self.skip_to_semi();
            } else {
                self.skip_to_semi();
            }
        }
        Ok(tables)
    }
    fn try_parse_table_constraint(
        &mut self,
        table: &mut TableDef,
        stop_rparen: bool,
    ) -> Result<bool, SchemaError> {
        if self.cur.eat_kw("CONSTRAINT") {
            let _ = self.expect_ident()?;
        }
        if self.cur.eat_kws(&["PRIMARY", "KEY"]) {
            let toks = self.parse_paren_tokens()?.1;
            let cols = table.resolve_key_col_list(&toks);
            for cn in &cols {
                if let Some(c) = table.find_col_mut(cn) {
                    (c.primary_key, c.not_null) = (true, true);
                }
            }
            if !cols.is_empty() {
                table.primary_key_cols = cols;
            }
        } else if self.cur.eat_kw("UNIQUE") {
            if let Some(toks) = self.parse_opt_parens()? {
                let cols = table.resolve_key_col_list(&toks);
                if cols.len() == 1
                    && let Some(c) = table.find_col_mut(&cols[0])
                {
                    c.unique = true;
                }
                if !cols.is_empty() {
                    table.unique_groups.push(cols);
                }
            }
        } else if self.cur.eat_kw("CHECK") {
            table.table_checks.push(self.parse_paren_tokens()?);
        } else if self.cur.eat_kws(&["FOREIGN", "KEY"]) {
            let _ = self.parse_opt_parens()?;
            while self.cur.peek().is_some_and(|t| {
                !(matches!(t, Tok::Comma | Tok::Semicolon) || stop_rparen && *t == Tok::RParen)
            }) {
                if self.parse_opt_parens()?.is_none() {
                    self.cur.pos += 1;
                }
            }
        } else {
            return Ok(false);
        }
        Ok(true)
    }
    fn parse_alter_action(&mut self, table: &mut TableDef) -> Result<(), SchemaError> {
        if self.cur.eat_kw("ADD") {
            if self.try_parse_table_constraint(table, false)? {
                return Ok(());
            }
            let _ = self.cur.eat_kw("COLUMN");
            let if_not_exists = self.cur.eat_kws(&["IF", "NOT", "EXISTS"]);
            let col = self.parse_col_def()?;
            if !(if_not_exists && table.find_col_mut(&col.name).is_some()) {
                table.columns.push(col);
            }
        } else if self.cur.eat_kw("DROP") {
            if self.cur.eat_kw("COLUMN") || !self.cur.is_kw("CONSTRAINT") {
                let _ = self.cur.eat_kws(&["IF", "EXISTS"]);
                let cn = self.expect_ident()?;
                table.columns.retain(|c| !c.name.eq_ignore_ascii_case(&cn));
                if table
                    .primary_key_cols
                    .iter()
                    .any(|c| c.eq_ignore_ascii_case(&cn))
                {
                    table.primary_key_cols.clear();
                    for c in &mut table.columns {
                        c.primary_key = false;
                    }
                }
                table
                    .unique_groups
                    .retain(|g| !g.iter().any(|c| c.eq_ignore_ascii_case(&cn)));
            } else {
                self.cur.pos += 1;
                let _ = self.expect_ident();
            }
        } else if self.cur.eat_kw("ALTER") || self.cur.eat_kw("MODIFY") {
            let _ = self.cur.eat_kw("COLUMN");
            let cn = self.expect_ident()?;
            if let Some(col) = table.find_col_mut(&cn) {
                if self.cur.eat_kw("SET") {
                    if self.cur.eat_kws(&["NOT", "NULL"]) {
                        col.not_null = true;
                    } else if self.cur.eat_kw("DEFAULT") {
                        col.has_default = true;
                        self.skip_default_expr()?;
                    } else if self.cur.eat_kws(&["DATA", "TYPE"]) {
                        col.sql_type = self.parse_sql_type()?;
                    }
                } else if self.cur.eat_kw("DROP") {
                    if self.cur.eat_kws(&["NOT", "NULL"]) {
                        col.not_null = false;
                    } else if self.cur.eat_kw("DEFAULT") {
                        col.has_default = false;
                    }
                } else if self.cur.eat_kw("TYPE") {
                    col.sql_type = self.parse_sql_type()?;
                }
            }
        } else {
            while self
                .cur
                .peek()
                .is_some_and(|t| !matches!(t, Tok::Comma | Tok::Semicolon))
            {
                self.cur.pos += 1;
            }
        }
        Ok(())
    }
    fn skip_to_semi(&mut self) {
        while let Some(tok) = self.cur.peek() {
            let semi = *tok == Tok::Semicolon;
            self.cur.pos += 1;
            if semi {
                break;
            }
        }
    }
}

fn parse_u32_tok(tok: Option<&Token>) -> Option<u32> {
    match tok?.kind {
        Tok::Int(n) => u32::try_from(n).ok(),
        _ => None,
    }
}

fn parse_numeric_type(
    up: String,
    args: Option<&[Token]>,
    a: Option<u32>,
    b: Option<u32>,
) -> Result<SqlType, SchemaError> {
    let Some(raw) = args else {
        return Ok(SqlType::Numeric(None, None));
    };
    let ok_len = raw.len() == 1 || (raw.len() == 3 && raw[1].kind == Tok::Comma);
    if !ok_len || a.is_none() || (raw.len() == 3 && b.is_none()) {
        return Err(SchemaError::invalid(
            up,
            "NUMERIC/DECIMAL requires non-negative integer precision and scale",
        ));
    }
    let p = a.unwrap();
    if p == 0 || p > 38 {
        return Err(SchemaError::invalid(
            up,
            format!("NUMERIC precision `{p}` out of supported range 1..=38"),
        ));
    }
    if let Some(s) = b
        && s > p
    {
        return Err(SchemaError::invalid(
            up,
            format!("NUMERIC scale `{s}` exceeds precision `{p}`"),
        ));
    }
    Ok(SqlType::Numeric(Some(p as u8), b.map(|v| v as u8)))
}

/// Parses SQL DDL (`CREATE TABLE` + folded `ALTER TABLE` statements) and returns a compiled [`SchemaDoc`].
pub fn parse_ddl_schema(sql: &str) -> Result<SchemaDoc, SchemaError> {
    parse_ddl_schema_with_options(sql, &SchemaLoadOptions::default())
}

/// Parses SQL DDL with explicit [`SchemaLoadOptions`] (recursion depth, node caps, and optional `root_name`).
pub fn parse_ddl_schema_with_options(
    sql: &str,
    opts: &SchemaLoadOptions,
) -> Result<SchemaDoc, SchemaError> {
    let tables = parse_ddl_tables_with_options(sql, opts)?;
    if tables.is_empty() {
        return Err(ddl_syn(0, "no CREATE TABLE statement found in SQL DDL"));
    }
    if let Some(root) = opts.root_name.as_deref() {
        return tables
            .into_iter()
            .find(|(name, _)| name.eq_ignore_ascii_case(root))
            .map(|(_, d)| d)
            .ok_or_else(|| SchemaError::UnresolvedRef {
                uri: String::from(root),
            });
    }
    Ok(tables.into_iter().next().unwrap().1)
}

/// Parses all tables from SQL DDL (folding `ALTER TABLE` statements) into `(table_name, SchemaDoc)` pairs.
pub fn parse_ddl_tables(sql: &str) -> Result<Vec<(String, SchemaDoc)>, SchemaError> {
    parse_ddl_tables_with_options(sql, &SchemaLoadOptions::default())
}

/// Parses all tables from SQL DDL with explicit [`SchemaLoadOptions`].
pub fn parse_ddl_tables_with_options(
    sql: &str,
    opts: &SchemaLoadOptions,
) -> Result<Vec<(String, SchemaDoc)>, SchemaError> {
    let toks = tokenize_ddl(sql).map_err(|e| ddl_syn(e.offset, e.message))?;
    DdlParser {
        sql,
        cur: TokCursor::new(&toks),
    }
    .parse_all_tables()?
    .into_iter()
    .map(|t| Ok((t.name.clone(), lower_table_to_schema(sql, &t, opts)?)))
    .collect()
}

impl SchemaDoc {
    /// Returns table-level `PRIMARY KEY` (`true`) and `UNIQUE` (`false`) column constraints
    /// recorded when compiling a SQL DDL schema (including composite keys and folded `ALTER TABLE`).
    #[doc(hidden)]
    #[must_use]
    pub fn ddl_key_constraints(&self) -> &[(bool, Vec<String>)] {
        &self.ddl_keys
    }
}

fn lower_table_to_schema(
    sql: &str,
    table: &TableDef,
    opts: &SchemaLoadOptions,
) -> Result<SchemaDoc, SchemaError> {
    let max_depth = opts.max_depth.min(MAX_CHECK_DEPTH);
    let (mut doc, mut obj, mut opaque) = (
        SchemaDoc::new(SchemaDialect::SqlDdl),
        ObjectSpec::default(),
        Vec::new(),
    );
    let mut col_extra: BTreeMap<String, (Vec<SchemaNodeId>, bool)> = BTreeMap::new();
    let push_opaque = |doc: &mut SchemaDoc, opaque: &mut Vec<SchemaNodeId>, raw: &str| {
        let sym = doc.intern(raw);
        opaque.push(doc.push_node(SchemaNode::new(
            NodeKind::OpaqueCheck,
            SchemaType::OBJECT,
            sym.0,
            0,
        ))?);
        Ok::<(), SchemaError>(())
    };
    for (raw, toks) in &table.table_checks {
        match try_lower_check(&mut doc, sql, toks, None, &table.columns, max_depth)? {
            CheckLower::Column(cn, nid, rn) => {
                let e = col_extra.entry(cn.to_ascii_lowercase()).or_default();
                e.0.push(nid);
                e.1 |= rn;
            }
            CheckLower::Opaque => push_opaque(&mut doc, &mut opaque, raw)?,
        }
    }
    for col in &table.columns {
        doc.check_node_budget(opts.max_nodes)?;
        let mut cs = vec![lower_sql_type(&mut doc, &col.sql_type)?];
        let mut rejects_null = col.not_null;
        for (raw, toks) in &col.checks {
            match try_lower_check(
                &mut doc,
                sql,
                toks,
                Some(&col.name),
                &table.columns,
                max_depth,
            )? {
                CheckLower::Column(_, nid, rn) => {
                    cs.push(nid);
                    rejects_null |= rn;
                }
                CheckLower::Opaque => push_opaque(&mut doc, &mut opaque, raw)?,
            }
        }
        if let Some((extra, rn)) = col_extra.remove(&col.name.to_ascii_lowercase()) {
            cs.extend(extra);
            rejects_null |= rn;
        }
        let core_ty = if rejects_null {
            SchemaType::ANY_JSON.without(SchemaType::NULL)
        } else {
            SchemaType::ANY_JSON
        };
        let core_id = if cs.len() == 1 {
            cs[0]
        } else {
            doc.push_list_node(NodeKind::AllOf, core_ty, &cs)?
        };
        let col_id = if rejects_null {
            core_id
        } else {
            let nl = doc.push_type(SchemaType::NULL)?;
            doc.push_list_node(NodeKind::AnyOf, SchemaType::ANY_JSON, &[nl, core_id])?
        };
        doc.nodes[col_id.0 as usize].flags |= (u32::from(col.primary_key)
            * node_flags::PRIMARY_KEY)
            | (u32::from(col.unique) * node_flags::UNIQUE_COLUMN);
        let sym = doc.intern(&col.name);
        obj.props.push(PropEntry {
            name: sym,
            schema: col_id,
        });
        if col.not_null && !col.has_default {
            obj.required.push(sym);
        }
    }
    obj.additional_props = Some(doc.push_false()?);
    let obj_node = doc.push_obj(SchemaType::OBJECT, obj)?;
    let root = if opaque.is_empty() {
        obj_node
    } else {
        opaque.insert(0, obj_node);
        doc.push_list_node(NodeKind::AllOf, SchemaType::OBJECT, &opaque)?
    };
    let t_sym = doc.intern(&table.name);
    doc.meta.insert(
        root,
        NodeMeta {
            name_hint: Some(t_sym),
            ..NodeMeta::default()
        },
    );
    doc.ddl_keys = table.key_constraints();
    doc.root = root;
    doc.compile()?;
    Ok(doc)
}

fn push_fmt(
    doc: &mut SchemaDoc,
    ty: SchemaType,
    f: StringFormat,
) -> Result<SchemaNodeId, SchemaError> {
    doc.push_str(
        ty,
        StrSpec {
            format: Some(f as u16),
            assert_format: true,
            whitespace: WhiteSpaceMode::Preserve,
            ..StrSpec::default()
        },
    )
}

fn lower_sql_type(doc: &mut SchemaDoc, ty: &SqlType) -> Result<SchemaNodeId, SchemaError> {
    match *ty {
        SqlType::Bool => doc.push_type(SchemaType::BOOL),
        SqlType::IntRange(lo, hi) => doc.push_int_range(SchemaType::SEMANTIC_INT, lo, hi),
        SqlType::Float | SqlType::Numeric(None, None) => doc.push_type(SchemaType::JSON_NUM),
        SqlType::Numeric(p, sc) => {
            doc.push_num(SchemaType::JSON_NUM, numeric_spec(p, sc.unwrap_or(0)))
        }
        SqlType::Char(Some(n)) => doc.push_str(
            SchemaType::STRING,
            StrSpec {
                max_len_chars: Some(n),
                ..StrSpec::default()
            },
        ),
        SqlType::Char(None) | SqlType::Text => doc.push_type(SchemaType::STRING),
        SqlType::Binary(max_bytes) => doc.push_bin(
            SchemaType::BINARY,
            BinSpec {
                min_bytes: 0,
                max_bytes,
                encoding: BinaryEncoding::Raw,
            },
        ),
        SqlType::Fmt(f) => push_fmt(doc, SchemaType::STRING, f),
        SqlType::Json => doc.push_true(),
    }
}

fn numeric_spec(precision: Option<u8>, s: u8) -> NumSpec {
    let mut spec = NumSpec {
        multiple_of: Decimal128::new(1, s),
        max_total_digits: precision,
        max_fraction_digits: Some(s),
        ..NumSpec::default()
    };
    if let Some(p) = precision
        && (1..=38).contains(&p)
    {
        let lim = (POW10_U128[usize::from(p)] - 1) as i128;
        (spec.min, spec.max) = (Decimal128::new(-lim, s), Decimal128::new(lim, s));
    }
    spec
}

#[derive(Copy, Clone, PartialEq, Eq)]
enum NullEval {
    True,
    False,
    Unknown,
}

impl NullEval {
    const fn not(self) -> Self {
        match self {
            Self::True => Self::False,
            Self::False => Self::True,
            Self::Unknown => Self::Unknown,
        }
    }
    const fn combine(self, other: Self, is_or: bool) -> Self {
        let (dom, id) = if is_or {
            (Self::True, Self::False)
        } else {
            (Self::False, Self::True)
        };
        match (self, other) {
            (a, b) if a as u8 == dom as u8 || b as u8 == dom as u8 => dom,
            (a, b) if a as u8 == id as u8 && b as u8 == id as u8 => id,
            _ => Self::Unknown,
        }
    }
}

enum CheckLower {
    Column(String, SchemaNodeId, bool),
    Opaque,
}

struct CheckExprParser<'a> {
    sql: &'a str,
    cur: TokCursor<'a>,
    known_cols: &'a [ColDef],
    target_col: Option<String>,
    opaque: bool,
    depth: usize,
    max_depth: usize,
}

type CheckExprResult = Result<Option<(SchemaNodeId, NullEval)>, SchemaError>;

impl CheckExprParser<'_> {
    fn fail(&mut self) -> CheckExprResult {
        self.opaque = true;
        Ok(None)
    }
    fn bind_col(&mut self, name: &str) -> bool {
        let Some(col) = self
            .known_cols
            .iter()
            .find(|c| c.name.eq_ignore_ascii_case(name))
        else {
            self.opaque = true;
            return false;
        };
        match &self.target_col {
            None => {
                self.target_col = Some(col.name.clone());
                true
            }
            Some(prev) if prev.eq_ignore_ascii_case(&col.name) => true,
            Some(_) => {
                self.opaque = true;
                false
            }
        }
    }
    fn parse_binop(
        &mut self,
        doc: &mut SchemaDoc,
        kw: &str,
        kind: NodeKind,
        is_or: bool,
        next: fn(&mut Self, &mut SchemaDoc) -> CheckExprResult,
    ) -> CheckExprResult {
        let Some((first, mut ne)) = next(self, doc)? else {
            return Ok(None);
        };
        let mut items = vec![first];
        while self.cur.eat_kw(kw) {
            let Some((n, rne)) = next(self, doc)? else {
                return Ok(None);
            };
            ne = ne.combine(rne, is_or);
            items.push(n);
        }
        let nid = if items.len() == 1 {
            items[0]
        } else {
            doc.push_list_node(kind, SchemaType::ANY_JSON, &items)?
        };
        Ok(Some((nid, ne)))
    }
    fn parse_or(&mut self, doc: &mut SchemaDoc) -> CheckExprResult {
        self.parse_binop(doc, "OR", NodeKind::AnyOf, true, Self::parse_and)
    }
    fn parse_and(&mut self, doc: &mut SchemaDoc) -> CheckExprResult {
        self.parse_binop(doc, "AND", NodeKind::AllOf, false, Self::parse_not)
    }
    fn parse_not(&mut self, doc: &mut SchemaDoc) -> CheckExprResult {
        if self.depth >= self.max_depth {
            return Err(SchemaError::LimitExceeded {
                limit: "SQL CHECK expression nesting depth",
            });
        }
        if self.cur.eat_kw("NOT") {
            self.depth += 1;
            let res = self.parse_not(doc);
            self.depth -= 1;
            return match res? {
                Some((i, ne)) => Ok(Some((wrap_neg(doc, i, true)?, ne.not()))),
                None => Ok(None),
            };
        }
        if self.cur.eat_tok(&Tok::LParen) {
            self.depth += 1;
            let inner = self.parse_or(doc);
            self.depth -= 1;
            let inner = inner?;
            return if self.cur.eat_tok(&Tok::RParen) {
                Ok(inner)
            } else {
                self.fail()
            };
        }
        self.parse_atom(doc)
    }
    fn num_slice(&self, pos: usize) -> Option<&str> {
        let t = self.cur.toks.get(pos)?;
        matches!(t.kind, Tok::Int(_) | Tok::BigInt(_) | Tok::Float(_))
            .then(|| &self.sql[t.offset..t.end])
    }
    fn parse_lit(&mut self) -> Option<SchemaLiteral> {
        let lit = match self.cur.peek()? {
            Tok::Str(s) => SchemaLiteral::String(s.clone()),
            Tok::Int(_) | Tok::BigInt(_) | Tok::Float(_) => {
                SchemaLiteral::Number(Decimal128::from_str_exact(self.num_slice(self.cur.pos)?)?)
            }
            Tok::Minus | Tok::Plus => {
                let neg = self.cur.peek() == Some(&Tok::Minus);
                self.cur.pos += 1;
                let raw = self.num_slice(self.cur.pos)?;
                let signed = if neg {
                    format!("-{raw}")
                } else {
                    String::from(raw)
                };
                SchemaLiteral::Number(Decimal128::from_str_exact(&signed)?)
            }
            Tok::Ident(s) if s.eq_ignore_ascii_case("TRUE") => SchemaLiteral::Bool(true),
            Tok::Ident(s) if s.eq_ignore_ascii_case("FALSE") => SchemaLiteral::Bool(false),
            Tok::Ident(s) if s.eq_ignore_ascii_case("NULL") => SchemaLiteral::Null,
            _ => return None,
        };
        self.cur.pos += 1;
        Some(lit)
    }
    fn parse_length_check(&mut self, doc: &mut SchemaDoc) -> CheckExprResult {
        self.cur.pos += 2;
        let Some(cn) = self.cur.peek().and_then(Tok::ident_str).map(String::from) else {
            return self.fail();
        };
        self.cur.pos += 1;
        if !self.cur.eat_tok(&Tok::RParen) || !self.bind_col(&cn) {
            return self.fail();
        }
        let Some(&Tok::BinOp(op)) = self.cur.peek() else {
            return self.fail();
        };
        self.cur.pos += 1;
        let Some(SchemaLiteral::Number(d)) = self.parse_lit() else {
            return self.fail();
        };
        let d = d.normalize();
        let Some(n) = (d.scale == 0)
            .then(|| u32::try_from(d.mantissa).ok())
            .flatten()
        else {
            return self.fail();
        };
        let mut spec = StrSpec::default();
        match op {
            LexBinOp::Ge => spec.min_len_chars = n,
            LexBinOp::Gt => spec.min_len_chars = n.saturating_add(1),
            LexBinOp::Le => spec.max_len_chars = Some(n),
            LexBinOp::Lt if n == 0 => return Ok(Some((doc.push_false()?, NullEval::Unknown))),
            LexBinOp::Lt => spec.max_len_chars = Some(n - 1),
            LexBinOp::Eq => (spec.min_len_chars, spec.max_len_chars) = (n, Some(n)),
            _ => return self.fail(),
        }
        Ok(Some((
            doc.push_str(SchemaType::STRING, spec)?,
            NullEval::Unknown,
        )))
    }
    fn parse_atom(&mut self, doc: &mut SchemaDoc) -> CheckExprResult {
        let Some(ident) = self.cur.peek().and_then(Tok::ident_str).map(String::from) else {
            return self.fail();
        };
        if (ident.eq_ignore_ascii_case("LENGTH") || ident.eq_ignore_ascii_case("CHAR_LENGTH"))
            && self
                .cur
                .toks
                .get(self.cur.pos + 1)
                .is_some_and(|t| t.kind == Tok::LParen)
        {
            return self.parse_length_check(doc);
        }
        self.cur.pos += 1;
        if !self.bind_col(&ident) {
            return Ok(None);
        }
        if self.cur.eat_kw("IS") {
            let neg = self.cur.eat_kw("NOT");
            if !self.cur.eat_kw("NULL") {
                return self.fail();
            }
            let (ty, ne) = if neg {
                (
                    SchemaType::ANY_JSON.without(SchemaType::NULL),
                    NullEval::False,
                )
            } else {
                (SchemaType::NULL, NullEval::True)
            };
            return Ok(Some((doc.push_type(ty)?, ne)));
        }
        let negated = self.cur.eat_kw("NOT");
        let inner = if self.cur.eat_kw("BETWEEN") {
            let (Some(SchemaLiteral::Number(lo)), true, Some(SchemaLiteral::Number(hi))) =
                (self.parse_lit(), self.cur.eat_kw("AND"), self.parse_lit())
            else {
                return self.fail();
            };
            doc.push_num(
                SchemaType::JSON_NUM,
                NumSpec {
                    min: Some(lo),
                    max: Some(hi),
                    ..NumSpec::default()
                },
            )?
        } else if self.cur.eat_kw("IN") {
            if !self.cur.eat_tok(&Tok::LParen) {
                return self.fail();
            }
            let mut lits = Vec::new();
            while self.cur.peek() != Some(&Tok::RParen) {
                let Some(lit) = self.parse_lit() else {
                    return self.fail();
                };
                lits.push(lit);
                if !self.cur.eat_tok(&Tok::Comma) {
                    break;
                }
            }
            if !self.cur.eat_tok(&Tok::RParen) {
                return self.fail();
            }
            doc.push_enum(SchemaType::ANY_JSON, lits)?
        } else if let Some(rd) = if self.cur.eat_kw("LIKE") {
            Some(RegexDialect::SqlLike)
        } else if self.cur.eat_kw("ILIKE") {
            Some(RegexDialect::SqlILike)
        } else if self.cur.eat_kws(&["SIMILAR", "TO"]) {
            Some(RegexDialect::SqlSimilarTo)
        } else {
            None
        } {
            let Some(SchemaLiteral::String(pat_raw)) = self.parse_lit() else {
                return self.fail();
            };
            let esc = if self.cur.eat_kw("ESCAPE") {
                match self.parse_lit() {
                    Some(SchemaLiteral::String(s)) if s.chars().count() == 1 => s.chars().next(),
                    _ => return self.fail(),
                }
            } else {
                None
            };
            let rid = doc.push_regex(normalize_pattern(&pat_raw, rd, esc)?)?;
            doc.push_str(
                SchemaType::STRING,
                StrSpec {
                    regex_id: Some(rid),
                    ..StrSpec::default()
                },
            )?
        } else if negated {
            return self.fail();
        } else {
            use LexBinOp as B;
            let Some(&Tok::BinOp(op @ (B::Eq | B::Ne | B::Lt | B::Le | B::Gt | B::Ge))) =
                self.cur.peek()
            else {
                return self.fail();
            };
            self.cur.pos += 1;
            let Some(lit) = self.parse_lit() else {
                return self.fail();
            };
            match (op, lit) {
                (B::Eq | B::Ne, lit) => {
                    let c = doc.push_const(SchemaType::ANY_JSON, lit)?;
                    return Ok(Some((wrap_neg(doc, c, op == B::Ne)?, NullEval::Unknown)));
                }
                (B::Lt | B::Le | B::Gt | B::Ge, SchemaLiteral::Number(d)) => {
                    let mut spec = NumSpec::default();
                    if matches!(op, B::Gt | B::Ge) {
                        (spec.min, spec.min_exclusive) = (Some(d), op == B::Gt);
                    } else {
                        (spec.max, spec.max_exclusive) = (Some(d), op == B::Lt);
                    }
                    doc.push_num(SchemaType::JSON_NUM, spec)?
                }
                _ => return self.fail(),
            }
        };
        Ok(Some((wrap_neg(doc, inner, negated)?, NullEval::Unknown)))
    }
}

fn wrap_neg(
    doc: &mut SchemaDoc,
    inner: SchemaNodeId,
    negated: bool,
) -> Result<SchemaNodeId, SchemaError> {
    if negated {
        doc.push_not(inner)
    } else {
        Ok(inner)
    }
}

fn try_lower_check(
    doc: &mut SchemaDoc,
    sql: &str,
    toks: &[Token],
    hint: Option<&str>,
    cols: &[ColDef],
    max_depth: usize,
) -> Result<CheckLower, SchemaError> {
    macro_rules! doc_vecs {
        ($($f:ident),+) => {{
            let ($($f,)+) = ($(doc.$f.len(),)+);
            let mut p = CheckExprParser {
                sql,
                cur: TokCursor::new(toks),
                known_cols: cols,
                target_col: hint.map(String::from),
                opaque: false,
                depth: 0,
                max_depth,
            };
            let res = p.parse_or(doc)?;
            if !p.opaque
                && p.cur.pos == toks.len()
                && let (Some(col), Some((nid, ne))) = (p.target_col, res)
            {
                return Ok(CheckLower::Column(col, nid, ne == NullEval::False));
            }
            $(doc.$f.truncate($f);)+
            Ok(CheckLower::Opaque)
        }};
    }
    doc_vecs!(
        nodes,
        node_lists,
        literals,
        literal_sets,
        num_specs,
        str_specs,
        bin_specs,
        regex_specs
    )
}

#[cfg(all(test, feature = "fmt-sty"))]
fn from_sty_meta(meta: &crate::formats::sty::StyFileMeta) -> Result<SchemaDoc, SchemaError> {
    let (names, types) = (meta.column_names(), meta.logical_types());
    let cols: Vec<(&str, crate::model::columnar::LogicalType)> =
        names.iter().map(String::as_str).zip(types).collect();
    from_logical_columns(&cols)
}

/// Converts a list of `(column_name, LogicalType)` pairs into a compiled [`SchemaDoc`].
#[cfg(all(test, feature = "fmt-sty"))]
fn from_logical_columns(
    cols: &[(&str, crate::model::columnar::LogicalType)],
) -> Result<SchemaDoc, SchemaError> {
    let (mut doc, mut obj) = (
        SchemaDoc::new(SchemaDialect::StyMeta),
        ObjectSpec::default(),
    );
    for (name, ty) in cols {
        let sid = lower_logical_type(&mut doc, ty)?;
        let sym = doc.intern(name);
        obj.props.push(PropEntry {
            name: sym,
            schema: sid,
        });
    }
    obj.additional_props = Some(doc.push_false()?);
    doc.root = doc.push_obj(SchemaType::OBJECT, obj)?;
    doc.compile()?;
    Ok(doc)
}

#[cfg(all(test, feature = "fmt-sty"))]
fn lower_logical_type(
    doc: &mut SchemaDoc,
    ty: &crate::model::columnar::LogicalType,
) -> Result<SchemaNodeId, SchemaError> {
    use crate::model::columnar::LogicalType;
    let opt = |t: SchemaType| t.union(SchemaType::NULL);
    let si = opt(SchemaType::SEMANTIC_INT);
    match ty.unwrap_dict() {
        LogicalType::Null => doc.push_type(SchemaType::NULL),
        LogicalType::Bool => doc.push_type(opt(SchemaType::BOOL)),
        LogicalType::Int32 => doc.push_int_range(si, i128::from(i32::MIN), i128::from(i32::MAX)),
        LogicalType::Int64 => doc.push_int_range(si, i128::from(i64::MIN), i128::from(i64::MAX)),
        LogicalType::UInt64 => doc.push_int_range(si, 0, i128::from(u64::MAX)),
        LogicalType::Float64 => doc.push_type(opt(SchemaType::JSON_NUM)),
        LogicalType::Decimal { precision, scale } => {
            let s = u8::try_from((*scale).max(0)).unwrap_or(0).min(38);
            doc.push_num(opt(SchemaType::JSON_NUM), numeric_spec(Some(*precision), s))
        }
        LogicalType::Date32 => push_fmt(doc, opt(SchemaType::STRING), StringFormat::Date),
        LogicalType::Timestamp64 { .. } => {
            push_fmt(doc, opt(SchemaType::STRING), StringFormat::DateTime)
        }
        LogicalType::Utf8 => doc.push_type(opt(SchemaType::STRING)),
        LogicalType::Binary => doc.push_type(opt(SchemaType::BINARY)),
        LogicalType::List(elem) => {
            let elem_id = lower_logical_type(doc, elem)?;
            doc.push_arr(
                opt(SchemaType::ARRAY),
                ArraySpec {
                    items: Some(elem_id),
                    ..ArraySpec::default()
                },
                0,
            )
        }
        LogicalType::Struct(fields) => {
            let mut obj = ObjectSpec::default();
            for (fname, fty) in fields.iter() {
                let schema = lower_logical_type(doc, fty)?;
                let name = doc.intern(fname);
                obj.props.push(PropEntry { name, schema });
            }
            obj.additional_props = Some(doc.push_false()?);
            doc.push_obj(opt(SchemaType::OBJECT), obj)
        }
        _ => doc.push_true(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::schema::{Constraint, ExecTier};

    #[test]
    fn sql_ddl_create_alter_numeric_and_checks() {
        let sql = r#"
            CREATE TABLE orders (
                id BIGINT PRIMARY KEY,
                amount NUMERIC(10, 2) NOT NULL CHECK (amount >= 0 AND amount <= 999999.99),
                status VARCHAR(16) NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'paid', 'void')),
                code VARCHAR(32) CHECK (code LIKE 'ORD_%' AND LENGTH(code) >= 5),
                score INT CHECK (score BETWEEN 1 AND 100),
                obsolete TEXT,
                start_day INT NOT NULL,
                end_day INT NOT NULL,
                CHECK (end_day >= start_day)
            );
            ALTER TABLE orders ADD COLUMN email VARCHAR(128) NOT NULL UNIQUE;
            ALTER TABLE orders ALTER COLUMN code SET NOT NULL;
            ALTER TABLE orders DROP COLUMN obsolete;
        "#;
        let doc = parse_ddl_schema(sql).unwrap();
        assert_eq!(doc.dialect, SchemaDialect::SqlDdl);
        let Constraint::AllOf(parts) = doc.constraint(doc.root) else {
            panic!("expected AllOf");
        };
        assert_eq!(parts.len(), 2);
        assert!(matches!(
            doc.constraint(parts[1]),
            Constraint::OpaqueCheck { .. }
        ));
        let Constraint::Object(obj) = doc.constraint(parts[0]) else {
            panic!("expected Object");
        };
        assert!(doc.symbols.lookup("obsolete").is_none());
        assert_eq!(obj.required.len(), 6);
        assert!(
            !obj.required
                .contains(&doc.symbols.lookup("status").unwrap())
        );
        let amount_id = obj
            .find_prop(doc.symbols.lookup("amount").unwrap())
            .unwrap()
            .schema;
        assert_eq!(doc.node_tier(amount_id), ExecTier::Tier1Stream);
        let Constraint::Numeric(ns) = doc.constraint(amount_id) else {
            panic!("expected Numeric");
        };
        assert_eq!(ns.min, Some(Decimal128::ZERO));
        assert_eq!(ns.max_total_digits, Some(10));
        assert_eq!(ns.max_fraction_digits, Some(2));
        assert_eq!(ns.multiple_of, Decimal128::new(1, 2));
    }

    #[test]
    fn deep_check_expression_hits_depth_limit_without_overflow() {
        let deep_not = format!(
            "CREATE TABLE t (x INT CHECK ({}x > 0));",
            "NOT ".repeat(300)
        );
        assert!(matches!(
            parse_ddl_schema(&deep_not),
            Err(SchemaError::LimitExceeded { .. })
        ));
        let deep_paren = format!(
            "CREATE TABLE t (x INT CHECK ({}x > 0{}));",
            "(".repeat(300),
            ")".repeat(300)
        );
        assert!(matches!(
            parse_ddl_schema(&deep_paren),
            Err(SchemaError::LimitExceeded { .. })
        ));
    }

    #[test]
    fn check_is_not_null_bare_numeric_and_invalid_precision() {
        let sql = r#"
            CREATE TABLE t (
                a INT CHECK (a IS NOT NULL),
                b INT CHECK (NOT (b IS NULL)),
                c INT CHECK (c > 0),
                d NUMERIC NOT NULL,
                e DECIMAL NOT NULL
            );
        "#;
        let doc = parse_ddl_schema(sql).unwrap();
        let Constraint::Object(obj) = doc.constraint(doc.root) else {
            panic!("expected Object");
        };
        let node_for = |k: &str| {
            let id = obj
                .find_prop(doc.symbols.lookup(k).unwrap())
                .unwrap()
                .schema;
            doc.node(id).unwrap()
        };
        assert!(!node_for("a").types.contains(SchemaType::NULL));
        assert!(!node_for("b").types.contains(SchemaType::NULL));
        assert!(node_for("c").types.contains(SchemaType::NULL));
        assert_eq!(node_for("d").kind, NodeKind::TypeGuard);
        assert_eq!(node_for("d").types, SchemaType::JSON_NUM);
        assert_eq!(node_for("e").kind, NodeKind::TypeGuard);

        for bad in [
            "CREATE TABLE t (x NUMERIC(39, 2));",
            "CREATE TABLE t (x NUMERIC(5, 6));",
            "CREATE TABLE t (x NUMERIC(0));",
            "CREATE TABLE t (x INT",
        ] {
            assert!(parse_ddl_schema(bad).is_err(), "expected error for `{bad}`");
        }
    }

    #[test]
    fn quoted_ident_escapes_and_alter_table_add_clauses() {
        let sql = r#"
            CREATE TABLE "my""tbl" (
                "col""1" INT,
                `col``2` TEXT,
                [col]]3] BOOL
            );
            ALTER TABLE "my""tbl" ADD CONSTRAINT uq_1 UNIQUE ("col""1");
            ALTER TABLE "my""tbl" ADD FOREIGN KEY ("col""1") REFERENCES other(id);
            ALTER TABLE "my""tbl" ADD COLUMN IF NOT EXISTS extra TEXT;
            ALTER TABLE "my""tbl" ADD COLUMN IF NOT EXISTS extra TEXT;
        "#;
        let doc = parse_ddl_schema(sql).unwrap();
        let Constraint::Object(obj) = doc.constraint(doc.root) else {
            panic!("expected Object");
        };
        assert_eq!(obj.props.len(), 4);
        assert!(doc.symbols.lookup("col\"1").is_some());
        assert!(doc.symbols.lookup("col`2").is_some());
        assert!(doc.symbols.lookup("col]3").is_some());
        assert!(doc.symbols.lookup("extra").is_some());
        assert!(doc.symbols.lookup("UNIQUE").is_none());
        assert!(doc.symbols.lookup("FOREIGN").is_none());
        assert!(doc.symbols.lookup("IF").is_none());
        let c1 = obj
            .find_prop(doc.symbols.lookup("col\"1").unwrap())
            .unwrap()
            .schema;
        assert_ne!(doc.node(c1).unwrap().flags & node_flags::UNIQUE_COLUMN, 0);
    }

    #[test]
    fn ddl_key_constraints_single_composite_and_alter() {
        let sql = r#"
            CREATE TABLE memberships (
                tenant_id INT NOT NULL,
                user_id INT NOT NULL,
                email TEXT UNIQUE,
                code TEXT,
                tag TEXT,
                obsolete TEXT UNIQUE,
                PRIMARY KEY (tenant_id ASC, user_id DESC),
                UNIQUE (code, tag)
            );
            ALTER TABLE memberships ADD CONSTRAINT uq_email UNIQUE (email);
            ALTER TABLE memberships ADD COLUMN handle TEXT UNIQUE;
            ALTER TABLE memberships DROP COLUMN obsolete;
        "#;
        let doc = parse_ddl_schema(sql).unwrap();
        assert_eq!(
            doc.ddl_key_constraints(),
            &[
                (true, vec!["tenant_id".into(), "user_id".into()]),
                (false, vec!["email".into()]),
                (false, vec!["handle".into()]),
                (false, vec!["code".into(), "tag".into()]),
            ]
        );

        let single_sql = "CREATE TABLE t (id INT PRIMARY KEY UNIQUE, name TEXT UNIQUE);";
        let single_doc = parse_ddl_schema(single_sql).unwrap();
        assert_eq!(
            single_doc.ddl_key_constraints(),
            &[(true, vec!["id".into()]), (false, vec!["name".into()])]
        );
    }

    #[test]
    fn alter_drop_column_on_composite_pk_clears_remaining_pk_flag() {
        let sql = r#"
            CREATE TABLE pairs (
                a INT NOT NULL,
                b INT NOT NULL,
                v TEXT,
                PRIMARY KEY (a, b)
            );
            ALTER TABLE pairs DROP COLUMN a;
        "#;
        let doc = parse_ddl_schema(sql).unwrap();
        assert!(
            doc.ddl_key_constraints().is_empty(),
            "dropping a composite PK column must not promote surviving column to standalone PK: {:?}",
            doc.ddl_key_constraints()
        );
        let Constraint::Object(obj) = doc.constraint(doc.root) else {
            panic!("expected Object");
        };
        let b_id = obj
            .find_prop(doc.symbols.lookup("b").unwrap())
            .unwrap()
            .schema;
        assert_eq!(
            doc.node(b_id).unwrap().flags & node_flags::PRIMARY_KEY,
            0,
            "surviving column b must not retain PRIMARY_KEY node flag"
        );
    }

    #[cfg(feature = "fmt-sty")]
    #[test]
    fn sty_meta_and_nested_logical_types_convert_to_schema_doc() {
        use crate::formats::sty::{StyWriteOptions, validate_sty, write_sty_batches};
        use crate::host::{InlineExecutor, NeverCancel, OwnedReadAt, ReadAt};
        use crate::model::columnar::{ColumnData, ColumnVector, LogicalType, VectorBatch};
        use alloc::boxed::Box;
        use alloc::sync::Arc;

        let batch = VectorBatch::dense(
            vec![
                ColumnVector::new(LogicalType::Int64, ColumnData::FlatI64(vec![1, 2])),
                ColumnVector::new(
                    LogicalType::Decimal {
                        precision: 8,
                        scale: 2,
                    },
                    ColumnData::FlatI32(vec![100, 250]),
                ),
            ],
            2,
            0,
        );
        let bytes = write_sty_batches(
            &["id", "price"],
            &[
                LogicalType::Int64,
                LogicalType::Decimal {
                    precision: 8,
                    scale: 2,
                },
            ],
            core::slice::from_ref(&batch),
            StyWriteOptions::default().with_uncompressed(),
            &InlineExecutor,
            &NeverCancel,
        )
        .unwrap();
        let ra: Arc<dyn ReadAt> = Arc::new(OwnedReadAt::from_vec(bytes));
        let meta = validate_sty(ra, &InlineExecutor, &NeverCancel).unwrap();
        let doc = from_sty_meta(&meta).unwrap();
        assert_eq!(doc.dialect, SchemaDialect::StyMeta);
        assert_eq!(doc.node_tier(doc.root), ExecTier::Tier1Stream);

        let nested = from_logical_columns(&[
            (
                "tags",
                LogicalType::List(Box::new(LogicalType::Dict {
                    key_bits: 16,
                    value_type: Box::new(LogicalType::Utf8),
                })),
            ),
            (
                "meta",
                LogicalType::Struct(Arc::from([("ok".into(), LogicalType::Bool)])),
            ),
        ])
        .unwrap();
        let Constraint::Object(obj) = nested.constraint(nested.root) else {
            panic!("expected Object");
        };
        assert_eq!(obj.props.len(), 2);
    }

    #[test]
    fn load_schema_sql_ddl_honors_root_name_and_options() {
        use crate::ops::schema::{EmptyResolver, load_schema};
        let sql = b"
            CREATE TABLE users (id INT NOT NULL);
            CREATE TABLE orders (order_id INT NOT NULL, total NUMERIC(10, 2));
        ";
        let mut opts = SchemaLoadOptions {
            root_name: Some(String::from("ORDERS")),
            ..SchemaLoadOptions::default()
        };
        let doc = load_schema(sql, SchemaDialect::SqlDdl, &opts, &EmptyResolver).unwrap();
        let Constraint::Object(obj) = doc.constraint(doc.root) else {
            panic!("expected Object");
        };
        let names: Vec<&str> = obj.props.iter().filter_map(|p| doc.sym(p.name)).collect();
        assert_eq!(names, vec!["order_id", "total"]);

        opts.root_name = Some(String::from("missing_table"));
        assert!(matches!(
            load_schema(sql, SchemaDialect::SqlDdl, &opts, &EmptyResolver),
            Err(SchemaError::UnresolvedRef { .. })
        ));
    }
}
