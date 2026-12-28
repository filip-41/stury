//! `sqlite_schema` reader and pure-Rust `CREATE TABLE` DDL parser (`no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::host::ReadAt;
use crate::model::hex_nibble;

use super::btree::BtreeCursor;
use super::header::SqliteHeader;
use super::record::decode_record;
use super::{SqliteError, SqliteValue};

/// SQLite 3 column type affinity per SQLite docs §3.1.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SqliteAffinity {
    /// `INTEGER` affinity (declared type contains `INT`).
    Integer,
    /// `TEXT` affinity (declared type contains `CHAR`, `CLOB`, or `TEXT`).
    Text,
    /// `BLOB` / `NONE` affinity (declared type contains `BLOB` or is empty).
    Blob,
    /// `REAL` affinity (declared type contains `REAL`, `FLOA`, or `DOUB`).
    Real,
    /// `NUMERIC` affinity (all other declared types).
    Numeric,
}

impl SqliteAffinity {
    /// Determines SQLite column affinity from a declared column type string (SQLite §3.1 order).
    #[must_use]
    pub fn from_declared_type(ty: &str) -> Self {
        let up = ty.trim().to_ascii_uppercase();
        if up.contains("INT") {
            Self::Integer
        } else if up.contains("CHAR") || up.contains("CLOB") || up.contains("TEXT") {
            Self::Text
        } else if up.is_empty() || up.contains("BLOB") {
            Self::Blob
        } else if up.contains("REAL") || up.contains("FLOA") || up.contains("DOUB") {
            Self::Real
        } else {
            Self::Numeric
        }
    }

    /// Short lowercase affinity label.
    #[inline]
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Integer => "integer",
            Self::Text => "text",
            Self::Blob => "blob",
            Self::Real => "real",
            Self::Numeric => "numeric",
        }
    }
}

/// Column definition extracted from a table's `CREATE TABLE` DDL.
#[derive(Debug, Clone, PartialEq)]
pub struct SqliteColumnInfo {
    /// Unquoted column name.
    pub name: String,
    /// Raw declared SQL type (may be empty).
    pub declared_type: String,
    /// Derived SQLite type affinity.
    pub affinity: SqliteAffinity,
    /// `true` if `NOT NULL` constraint is declared.
    pub not_null: bool,
    /// `true` if part of the table's `PRIMARY KEY`.
    pub is_primary_key: bool,
    /// `true` if this column is a rowid alias (`INTEGER PRIMARY KEY` on a rowid table).
    pub is_rowid_alias: bool,
    /// `true` if this column is a `VIRTUAL` generated column (not stored in the on-disk record).
    pub is_virtual_generated: bool,
    /// Pre-parsed simple literal default value for `ALTER TABLE ADD COLUMN` backfills.
    pub default_literal: SqliteValue,
}

/// Table metadata parsed from `sqlite_schema` and its `CREATE TABLE` DDL.
#[derive(Debug, Clone, PartialEq)]
pub struct SqliteTableInfo {
    /// Table name from `sqlite_schema.tbl_name`.
    pub name: String,
    /// Root B-tree page number (1-based; 0 for virtual tables).
    pub root_page: u32,
    /// Declared columns in table definition order.
    pub columns: Vec<SqliteColumnInfo>,
    /// `true` if created with `WITHOUT ROWID`.
    pub without_rowid: bool,
    /// `true` if created with `STRICT`.
    pub strict: bool,
    /// `true` for internal SQLite tables (`sqlite_*`).
    pub is_internal: bool,
    /// `true` for virtual tables (`CREATE VIRTUAL TABLE ... USING ...`).
    pub is_virtual: bool,
    /// Logical column index that aliases the B-tree `rowid`, if any.
    pub rowid_alias_col: Option<usize>,
    /// Maps each on-disk record slot index to its logical DDL column index.
    ///
    /// For rowid tables this is the identity map; for `WITHOUT ROWID` tables, SQLite places the
    /// primary key columns first (in PK declaration order) followed by non-PK columns in DDL
    /// order.
    pub storage_to_ddl: Vec<usize>,
}

/// Index metadata parsed from `sqlite_schema`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqliteIndexInfo {
    /// Index name.
    pub name: String,
    /// Target table name.
    pub table_name: String,
    /// Root B-tree page number (0 for virtual/unused).
    pub root_page: u32,
    /// Original `CREATE INDEX` SQL statement (`None` for autoindexes).
    pub sql: Option<String>,
}

/// Parsed database catalog from `sqlite_schema` (page 1).
#[derive(Debug, Clone, Default)]
pub struct SqliteCatalog {
    /// All tables in `sqlite_schema` order.
    pub tables: Vec<SqliteTableInfo>,
    /// All indexes in `sqlite_schema` order.
    pub indexes: Vec<SqliteIndexInfo>,
}

#[inline]
fn is_sqlite_internal(name: &str) -> bool {
    name.get(..7)
        .is_some_and(|p| p.eq_ignore_ascii_case("sqlite_"))
}

fn is_create_virtual_table(ddl: &str) -> bool {
    let toks = Lexer::tokenize_with_spans(ddl);
    toks.first().is_some_and(|t| is_kw(&t.0, "CREATE"))
        && toks.get(1).is_some_and(|t| is_kw(&t.0, "VIRTUAL"))
        && toks.get(2).is_some_and(|t| is_kw(&t.0, "TABLE"))
}

/// Reads and parses `sqlite_schema` from page 1 of a SQLite 3 database.
pub fn read_catalog<R: ReadAt + ?Sized>(
    reader: &R,
    header: &SqliteHeader,
    max_pages: u32,
) -> Result<SqliteCatalog, SqliteError> {
    let mut cursor = BtreeCursor::open(reader, *header, max_pages, 1, false)?;
    let mut catalog = SqliteCatalog::default();
    while let Some(cell) = cursor.next_cell_ref()? {
        let vals = decode_record(cell.payload, header.text_encoding)?;
        if vals.len() < 5 {
            return Err(SqliteError::Corrupt(format!(
                "sqlite_schema row has {} columns, expected 5",
                vals.len()
            )));
        }
        let kind = match &vals[0] {
            SqliteValue::Text(s) => s.as_str(),
            _ => continue,
        };
        let name = match &vals[1] {
            SqliteValue::Text(s) => s.clone(),
            _ => continue,
        };
        let tbl_name = match &vals[2] {
            SqliteValue::Text(s) => s.clone(),
            _ => name.clone(),
        };
        let sql = match &vals[4] {
            SqliteValue::Text(s) => Some(s.clone()),
            SqliteValue::Null => None,
            _ => {
                return Err(SqliteError::Corrupt(
                    "sqlite_schema sql column is not TEXT or NULL".into(),
                ));
            }
        };
        let is_virtual_tbl = sql.as_deref().is_some_and(is_create_virtual_table);
        let root_page = match &vals[3] {
            SqliteValue::Integer(1) => {
                return Err(SqliteError::Corrupt(format!(
                    "sqlite_schema entry '{name}' cannot use page 1 as rootpage"
                )));
            }
            SqliteValue::Integer(v) if *v >= 0 && *v <= i64::from(max_pages) => *v as u32,
            SqliteValue::Null if matches!(kind, "view" | "trigger") || is_virtual_tbl => 0,
            _ => {
                return Err(SqliteError::Corrupt(format!(
                    "invalid sqlite_schema rootpage for '{name}'"
                )));
            }
        };
        match kind {
            "table" => {
                let is_internal = is_sqlite_internal(&tbl_name);
                if root_page == 0 && !is_virtual_tbl && !is_internal {
                    return Err(SqliteError::Corrupt(format!(
                        "sqlite_schema table '{tbl_name}' has rootpage 0"
                    )));
                }
                let mut info = if let Some(ref ddl) = sql {
                    if is_virtual_tbl {
                        SqliteTableInfo {
                            name: tbl_name,
                            root_page,
                            columns: Vec::new(),
                            without_rowid: false,
                            strict: false,
                            is_internal,
                            is_virtual: true,
                            rowid_alias_col: None,
                            storage_to_ddl: Vec::new(),
                        }
                    } else {
                        parse_create_table_ddl(&tbl_name, root_page, ddl)?
                    }
                } else {
                    SqliteTableInfo {
                        name: tbl_name,
                        root_page,
                        columns: Vec::new(),
                        without_rowid: false,
                        strict: false,
                        is_internal,
                        is_virtual: false,
                        rowid_alias_col: None,
                        storage_to_ddl: Vec::new(),
                    }
                };
                info.is_internal = is_internal;
                info.is_virtual = is_virtual_tbl;
                catalog.tables.push(info);
            }
            "index" => {
                catalog.indexes.push(SqliteIndexInfo {
                    name,
                    table_name: tbl_name,
                    root_page,
                    sql,
                });
            }
            _ => {}
        }
    }
    Ok(catalog)
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Tok {
    Ident { text: String, quoted: bool },
    LParen,
    RParen,
    Comma,
    Dot,
    Semicolon,
    Other(String),
}

struct Lexer<'a> {
    src: &'a str,
    b: &'a [u8],
    pos: usize,
}

impl<'a> Lexer<'a> {
    fn new(src: &'a str) -> Self {
        Self {
            src,
            b: src.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws_and_comments(&mut self) {
        while self.pos < self.b.len() {
            match self.b[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' | b'\x0C' => self.pos += 1,
                b'-' if self.b.get(self.pos + 1) == Some(&b'-') => {
                    self.pos += 2;
                    while self.pos < self.b.len() && self.b[self.pos] != b'\n' {
                        self.pos += 1;
                    }
                }
                b'/' if self.b.get(self.pos + 1) == Some(&b'*') => {
                    self.pos += 2;
                    while self.pos + 1 < self.b.len()
                        && !(self.b[self.pos] == b'*' && self.b[self.pos + 1] == b'/')
                    {
                        self.pos += 1;
                    }
                    self.pos = (self.pos + 2).min(self.b.len());
                }
                _ => break,
            }
        }
    }

    fn read_quoted(&mut self, close: u8) -> (String, usize) {
        self.pos += 1; // opening delimiter
        let mut s = String::new();
        while self.pos < self.b.len() {
            let ch = self.b[self.pos];
            if ch == close {
                if close != b']' && self.b.get(self.pos + 1) == Some(&close) {
                    s.push(close as char);
                    self.pos += 2;
                    continue;
                }
                self.pos += 1;
                break;
            }
            if let Some(ch_char) = self.src[self.pos..].chars().next() {
                self.pos += ch_char.len_utf8();
                s.push(ch_char);
            } else {
                break;
            }
        }
        (s, self.pos)
    }

    fn tokenize_with_spans(src: &'a str) -> Vec<(Tok, usize, usize)> {
        let mut lx = Self::new(src);
        let mut out = Vec::new();
        while lx.pos < lx.b.len() {
            lx.skip_ws_and_comments();
            if lx.pos >= lx.b.len() {
                break;
            }
            let start = lx.pos;
            let ch = lx.b[lx.pos];
            let tok = match ch {
                b'(' => {
                    lx.pos += 1;
                    Tok::LParen
                }
                b')' => {
                    lx.pos += 1;
                    Tok::RParen
                }
                b',' => {
                    lx.pos += 1;
                    Tok::Comma
                }
                b'.' => {
                    lx.pos += 1;
                    Tok::Dot
                }
                b';' => {
                    lx.pos += 1;
                    Tok::Semicolon
                }
                b'"' => Tok::Ident {
                    text: lx.read_quoted(b'"').0,
                    quoted: true,
                },
                b'`' => Tok::Ident {
                    text: lx.read_quoted(b'`').0,
                    quoted: true,
                },
                b'[' => Tok::Ident {
                    text: lx.read_quoted(b']').0,
                    quoted: true,
                },
                b'\'' => {
                    let _ = lx.read_quoted(b'\'');
                    Tok::Other(String::from(&src[start..lx.pos]))
                }
                c if c.is_ascii_alphabetic() || c == b'_' || c == b'$' || c >= 0x80 => {
                    while lx.pos < lx.b.len() {
                        let b = lx.b[lx.pos];
                        if b.is_ascii_alphanumeric() || b == b'_' || b == b'$' || b >= 0x80 {
                            lx.pos += 1;
                        } else {
                            break;
                        }
                    }
                    Tok::Ident {
                        text: String::from(&src[start..lx.pos]),
                        quoted: false,
                    }
                }
                c if c.is_ascii_digit() => {
                    while lx.pos < lx.b.len() {
                        let b = lx.b[lx.pos];
                        if matches!(b, b'e' | b'E')
                            && lx.b.get(lx.pos + 1).is_some_and(|n| {
                                matches!(n, b'+' | b'-')
                                    && lx.b.get(lx.pos + 2).is_some_and(u8::is_ascii_digit)
                            })
                        {
                            lx.pos += 2;
                        } else if b.is_ascii_alphanumeric() || b == b'.' || b == b'_' {
                            lx.pos += 1;
                        } else {
                            break;
                        }
                    }
                    Tok::Other(String::from(&src[start..lx.pos]))
                }
                _ => {
                    lx.pos += 1;
                    Tok::Other(String::from(&src[start..lx.pos]))
                }
            };
            out.push((tok, start, lx.pos));
        }
        out
    }
}

fn is_kw(tok: &Tok, kw: &str) -> bool {
    matches!(tok, Tok::Ident { text, quoted: false } if text.eq_ignore_ascii_case(kw))
}

fn ident_text(tok: &Tok) -> Option<&str> {
    match tok {
        Tok::Ident { text, .. } => Some(text.as_str()),
        _ => None,
    }
}

fn split_top_level_commas(tokens: &[(Tok, usize, usize)]) -> Vec<&[(Tok, usize, usize)]> {
    let mut parts = Vec::new();
    let mut depth = 0usize;
    let mut start = 0usize;
    for (i, (tok, _, _)) in tokens.iter().enumerate() {
        match tok {
            Tok::LParen => depth += 1,
            Tok::RParen => depth = depth.saturating_sub(1),
            Tok::Comma if depth == 0 => {
                if start < i {
                    parts.push(&tokens[start..i]);
                }
                start = i + 1;
            }
            _ => {}
        }
    }
    if start < tokens.len() {
        parts.push(&tokens[start..]);
    }
    parts
}

/// Parses a single SQL single-quoted string literal (`'...'` with `''` escapes), succeeding
/// only when the closing quote is the exact last byte of `t`.
fn parse_single_sql_string(t: &str) -> Option<String> {
    let b = t.as_bytes();
    if b.first() != Some(&b'\'') {
        return None;
    }
    let mut i = 1usize;
    let mut out = String::new();
    while i < b.len() {
        if b[i] == b'\'' {
            if b.get(i + 1) == Some(&b'\'') {
                out.push('\'');
                i += 2;
                continue;
            }
            return (i + 1 == b.len()).then_some(out);
        }
        let ch = t[i..].chars().next()?;
        out.push(ch);
        i += ch.len_utf8();
    }
    None
}

fn parse_simple_default_literal(raw: &str) -> SqliteValue {
    let mut t = raw.trim();
    // Strip balanced outer parentheses, respecting single-quoted string literals so
    // `DEFAULT ('a)b')` and `DEFAULT ('(')` unwrap cleanly.
    while let Some(inner) = t.strip_prefix('(').and_then(|s| s.strip_suffix(')')) {
        let mut depth = 0i32;
        let mut wraps_whole = true;
        let mut in_quote = false;
        let bytes = inner.as_bytes();
        let mut i = 0usize;
        while i < bytes.len() {
            let ch = bytes[i];
            if in_quote {
                if ch == b'\'' {
                    if bytes.get(i + 1) == Some(&b'\'') {
                        i += 2;
                        continue;
                    }
                    in_quote = false;
                }
            } else {
                match ch {
                    b'\'' => in_quote = true,
                    b'(' => depth += 1,
                    b')' => {
                        depth -= 1;
                        if depth < 0 {
                            wraps_whole = false;
                            break;
                        }
                    }
                    _ => {}
                }
            }
            i += 1;
        }
        if wraps_whole && depth == 0 && !in_quote {
            t = inner.trim();
        } else {
            break;
        }
    }
    if t.eq_ignore_ascii_case("NULL") {
        return SqliteValue::Null;
    }
    if t.eq_ignore_ascii_case("TRUE") {
        return SqliteValue::Integer(1);
    }
    if t.eq_ignore_ascii_case("FALSE") {
        return SqliteValue::Integer(0);
    }
    if let Some(hex_body) = t
        .strip_prefix("X'")
        .or_else(|| t.strip_prefix("x'"))
        .and_then(|s| s.strip_suffix('\''))
        && (hex_body.len() & 1) == 0
    {
        let mut out = Vec::with_capacity(hex_body.len() / 2);
        let bytes = hex_body.as_bytes();
        let mut ok = true;
        for pair in bytes.as_chunks::<2>().0 {
            let (hi, lo) = (hex_nibble(pair[0]), hex_nibble(pair[1]));
            if hi == 0xFF || lo == 0xFF {
                ok = false;
                break;
            }
            out.push((hi << 4) | lo);
        }
        if ok {
            return SqliteValue::Blob(out);
        }
    }
    if t.starts_with('\'') {
        return parse_single_sql_string(t).map_or(SqliteValue::Null, SqliteValue::Text);
    }
    // Handle signed literals with optional whitespace between sign and digits (`- 5`, `+ 3`).
    let (neg, body) = if let Some(rest) = t.strip_prefix('-') {
        (true, rest.trim_start())
    } else if let Some(rest) = t.strip_prefix('+') {
        (false, rest.trim_start())
    } else {
        (false, t)
    };
    if let Some(hex) = body.strip_prefix("0x").or_else(|| body.strip_prefix("0X"))
        && let Ok(v) = u64::from_str_radix(hex, 16)
    {
        let signed = if neg {
            0i64.wrapping_sub(v as i64)
        } else {
            v as i64
        };
        return SqliteValue::Integer(signed);
    }
    let normalized = if neg {
        alloc::format!("-{body}")
    } else {
        String::from(body)
    };
    if let Ok(i) = normalized.parse::<i64>() {
        return SqliteValue::Integer(i);
    }
    if let Ok(f) = normalized.parse::<f64>() {
        return SqliteValue::Float(f);
    }
    SqliteValue::Null
}

fn is_column_constraint_start(tok: &Tok) -> bool {
    is_kw(tok, "CONSTRAINT")
        || is_kw(tok, "PRIMARY")
        || is_kw(tok, "NOT")
        || is_kw(tok, "NULL")
        || is_kw(tok, "UNIQUE")
        || is_kw(tok, "CHECK")
        || is_kw(tok, "DEFAULT")
        || is_kw(tok, "COLLATE")
        || is_kw(tok, "REFERENCES")
        || is_kw(tok, "GENERATED")
        || is_kw(tok, "AS")
}

fn is_table_constraint_start(tok: &Tok) -> bool {
    is_kw(tok, "CONSTRAINT")
        || is_kw(tok, "PRIMARY")
        || is_kw(tok, "UNIQUE")
        || is_kw(tok, "CHECK")
        || is_kw(tok, "FOREIGN")
}

fn skip_balanced_parens(slice: &[(Tok, usize, usize)], start: usize) -> Result<usize, SqliteError> {
    if !matches!(slice.get(start).map(|t| &t.0), Some(Tok::LParen)) {
        return Ok(start);
    }
    let mut depth = 0usize;
    let mut i = start;
    while i < slice.len() {
        match slice[i].0 {
            Tok::LParen => depth += 1,
            Tok::RParen => {
                depth -= 1;
                if depth == 0 {
                    return Ok(i + 1);
                }
            }
            _ => {}
        }
        i += 1;
    }
    Err(SqliteError::Corrupt(
        "unclosed '(' in SQLite CREATE TABLE DDL".into(),
    ))
}

/// Parses a SQLite `CREATE TABLE` DDL statement into [`SqliteTableInfo`].
pub fn parse_create_table_ddl(
    fallback_name: &str,
    root_page: u32,
    ddl: &str,
) -> Result<SqliteTableInfo, SqliteError> {
    let tokens = Lexer::tokenize_with_spans(ddl);
    let is_virtual = tokens.first().is_some_and(|t| is_kw(&t.0, "CREATE"))
        && tokens.get(1).is_some_and(|t| is_kw(&t.0, "VIRTUAL"))
        && tokens.get(2).is_some_and(|t| is_kw(&t.0, "TABLE"));
    let mut info = SqliteTableInfo {
        name: String::from(fallback_name),
        root_page,
        columns: Vec::new(),
        without_rowid: false,
        strict: false,
        is_internal: is_sqlite_internal(fallback_name),
        is_virtual,
        rowid_alias_col: None,
        storage_to_ddl: Vec::new(),
    };
    if is_virtual {
        return Ok(info);
    }

    // Find the opening '(' of the column/constraint list.
    let Some(open_idx) = tokens.iter().position(|(t, _, _)| *t == Tok::LParen) else {
        return Ok(info);
    };
    let close_idx = skip_balanced_parens(&tokens, open_idx)?;
    if close_idx <= open_idx + 1 {
        return Ok(info);
    }
    let body = &tokens[open_idx + 1..close_idx - 1];
    let tail = &tokens[close_idx..];

    // Parse table options after closing ')'.
    let mut ti = 0usize;
    while ti < tail.len() {
        if is_kw(&tail[ti].0, "WITHOUT") && tail.get(ti + 1).is_some_and(|t| is_kw(&t.0, "ROWID")) {
            info.without_rowid = true;
            ti += 2;
        } else if is_kw(&tail[ti].0, "STRICT") {
            info.strict = true;
            ti += 1;
        } else {
            ti += 1;
        }
    }

    let mut table_pk_cols: Vec<String> = Vec::new();
    let mut inline_pk_cols: Vec<(usize, bool)> = Vec::new();

    for part in split_top_level_commas(body) {
        if part.is_empty() {
            continue;
        }
        // Table-level constraints start with an unquoted constraint keyword.
        if is_table_constraint_start(&part[0].0) {
            let mut k = 0usize;
            if is_kw(&part[k].0, "CONSTRAINT") {
                k += 2;
            }
            if part.get(k).is_some_and(|t| is_kw(&t.0, "PRIMARY"))
                && part.get(k + 1).is_some_and(|t| is_kw(&t.0, "KEY"))
                && let Some(pstart) = part
                    .get(k + 2..)
                    .and_then(|s| s.iter().position(|t| t.0 == Tok::LParen))
            {
                let abs_open = k + 2 + pstart;
                let abs_close = skip_balanced_parens(part, abs_open)?;
                if abs_close > abs_open + 1 {
                    for pk_part in split_top_level_commas(&part[abs_open + 1..abs_close - 1]) {
                        if let Some(col_name) = pk_part.first().and_then(|t| ident_text(&t.0)) {
                            // Per SQLite quirk, table-level `PRIMARY KEY (id DESC)` IS a rowid alias
                            // (unlike column-level `id INTEGER PRIMARY KEY DESC`).
                            table_pk_cols.push(String::from(col_name));
                        }
                    }
                }
            }
            continue;
        }

        let Some(col_name) = ident_text(&part[0].0) else {
            continue;
        };
        let mut idx = 1usize;
        let type_start_idx = idx;
        while idx < part.len() && !is_column_constraint_start(&part[idx].0) {
            if part[idx].0 == Tok::LParen {
                idx = skip_balanced_parens(part, idx)?;
            } else {
                idx += 1;
            }
        }
        let declared_type = if idx > type_start_idx {
            let s = part[type_start_idx].1;
            let e = part[idx - 1].2;
            ddl.get(s..e).unwrap_or("").trim()
        } else {
            ""
        };
        let affinity = SqliteAffinity::from_declared_type(declared_type);

        let mut not_null = false;
        let mut is_pk = false;
        let mut pk_desc = false;
        let mut is_virtual_generated = false;
        let mut default_literal = SqliteValue::Null;

        while idx < part.len() {
            let tok = &part[idx].0;
            if is_kw(tok, "CONSTRAINT") {
                idx += 2;
                continue;
            }
            if is_kw(tok, "GENERATED") {
                idx += 1;
                if part.get(idx).is_some_and(|t| is_kw(&t.0, "ALWAYS")) {
                    idx += 1;
                }
                if part.get(idx).is_some_and(|t| is_kw(&t.0, "AS")) {
                    idx += 1;
                    if part.get(idx).is_some_and(|t| t.0 == Tok::LParen) {
                        idx = skip_balanced_parens(part, idx)?;
                    }
                    if part.get(idx).is_some_and(|t| is_kw(&t.0, "STORED")) {
                        is_virtual_generated = false;
                        idx += 1;
                    } else {
                        is_virtual_generated = true;
                        if part.get(idx).is_some_and(|t| is_kw(&t.0, "VIRTUAL")) {
                            idx += 1;
                        }
                    }
                }
                continue;
            }
            if is_kw(tok, "AS") && part.get(idx + 1).is_some_and(|t| t.0 == Tok::LParen) {
                idx = skip_balanced_parens(part, idx + 1)?;
                if part.get(idx).is_some_and(|t| is_kw(&t.0, "STORED")) {
                    is_virtual_generated = false;
                    idx += 1;
                } else {
                    is_virtual_generated = true;
                    if part.get(idx).is_some_and(|t| is_kw(&t.0, "VIRTUAL")) {
                        idx += 1;
                    }
                }
                continue;
            }
            if is_kw(tok, "PRIMARY") && part.get(idx + 1).is_some_and(|t| is_kw(&t.0, "KEY")) {
                is_pk = true;
                idx += 2;
                if part.get(idx).is_some_and(|t| is_kw(&t.0, "DESC")) {
                    pk_desc = true;
                    idx += 1;
                } else if part.get(idx).is_some_and(|t| is_kw(&t.0, "ASC")) {
                    idx += 1;
                }
                continue;
            }
            if is_kw(tok, "NOT") && part.get(idx + 1).is_some_and(|t| is_kw(&t.0, "NULL")) {
                not_null = true;
                idx += 2;
                continue;
            }
            if is_kw(tok, "DEFAULT") && idx + 1 < part.len() {
                idx += 1;
                let ds = part[idx].1;
                let de = if part[idx].0 == Tok::LParen {
                    let end_i = skip_balanced_parens(part, idx)?;
                    let e = part[end_i.saturating_sub(1)].2;
                    idx = end_i;
                    e
                } else if (matches!(&part[idx].0, Tok::Other(o) if o == "-" || o == "+")
                    && idx + 1 < part.len())
                    || (matches!(&part[idx].0, Tok::Ident { text, quoted: false } if text.eq_ignore_ascii_case("X"))
                        && part
                            .get(idx + 1)
                            .is_some_and(|t| matches!(&t.0, Tok::Other(s) if s.starts_with('\''))))
                {
                    let e = part[idx + 1].2;
                    idx += 2;
                    e
                } else {
                    let e = part[idx].2;
                    idx += 1;
                    e
                };
                if let Some(raw) = ddl.get(ds..de) {
                    default_literal = parse_simple_default_literal(raw);
                }
                continue;
            }
            if part[idx].0 == Tok::LParen {
                idx = skip_balanced_parens(part, idx)?;
            } else {
                idx += 1;
            }
        }

        let col_idx = info.columns.len();
        if is_pk {
            inline_pk_cols.push((col_idx, pk_desc));
        }
        info.columns.push(SqliteColumnInfo {
            name: String::from(col_name),
            declared_type: String::from(declared_type),
            affinity,
            not_null,
            is_primary_key: is_pk,
            is_rowid_alias: false,
            is_virtual_generated,
            default_literal,
        });
    }

    // Apply table-level PRIMARY KEY markers and determine PK order for WITHOUT ROWID.
    let mut pk_order: Vec<(usize, bool)> = inline_pk_cols;
    for pk_name in table_pk_cols {
        if let Some(ci) = info
            .columns
            .iter()
            .position(|c| c.name.eq_ignore_ascii_case(&pk_name))
        {
            info.columns[ci].is_primary_key = true;
            if !pk_order.iter().any(|&(existing, _)| existing == ci) {
                // Table-level PRIMARY KEY ignores DESC for rowid aliasing.
                pk_order.push((ci, false));
            }
        }
    }

    // SQLite rowid alias rule: not WITHOUT ROWID, single-column PRIMARY KEY, exact declared type
    // "INTEGER" (case-insensitive), and not DESC.
    if !info.without_rowid && pk_order.len() == 1 {
        let (ci, is_desc) = pk_order[0];
        if !is_desc
            && info.columns[ci]
                .declared_type
                .trim()
                .eq_ignore_ascii_case("INTEGER")
        {
            info.columns[ci].is_rowid_alias = true;
            info.rowid_alias_col = Some(ci);
        }
    }

    // Map on-disk record slot index -> logical DDL column index.
    // Virtual generated columns are NOT stored on disk and are excluded so subsequent columns stay
    // aligned with their actual record slots.
    if info.without_rowid && !pk_order.is_empty() {
        info.storage_to_ddl.reserve(info.columns.len());
        for &(ci, _) in &pk_order {
            if !info.columns[ci].is_virtual_generated {
                info.storage_to_ddl.push(ci);
            }
        }
        for ci in 0..info.columns.len() {
            if !info.columns[ci].is_virtual_generated && !info.storage_to_ddl.contains(&ci) {
                info.storage_to_ddl.push(ci);
            }
        }
    } else {
        info.storage_to_ddl = (0..info.columns.len())
            .filter(|&ci| !info.columns[ci].is_virtual_generated)
            .collect();
    }

    Ok(info)
}
