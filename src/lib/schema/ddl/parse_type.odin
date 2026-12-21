// SQL type specifications, parameter/array suffixes, PostgreSQL cast skipping, and literal/default parsing.
package ddl

import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"

@(private = "file")
Type_Flag :: enum u8 { Params, Signed, Charset, Time_Zone, Zoned, Double_Prec, Char_Varying, Bit, Enum }

@(private = "file")
Type_Spec :: struct {
	name:  string,
	kind:  Sql_Type_Kind,
	flags: bit_set[Type_Flag],
}

// Sorted by first ASCII letter so `SQL_TYPE_BUCKETS` narrows every lookup to at most 9 entries.
@(private = "file", rodata)
SQL_TYPES := [?]Type_Spec{
	// B (0..9)
	{"BIGINT",      .BigInt,      {.Params, .Signed}},
	{"BIGSERIAL",   .BigSerial,   {}},
	{"BINARY",      .Bytes,       {.Params}},
	{"BIT",         .Bool,        {.Params, .Bit}},
	{"BLOB",        .Bytes,       {.Params}},
	{"BOOL",        .Bool,        {}},
	{"BOOLEAN",     .Bool,        {}},
	{"BPCHAR",      .Char,        {.Params, .Charset, .Char_Varying}},
	{"BYTEA",       .Bytes,       {.Params}},
	// C (9..13)
	{"CHAR",        .Char,        {.Params, .Charset, .Char_Varying}},
	{"CHARACTER",   .Char,        {.Params, .Charset, .Char_Varying}},
	{"CITEXT",      .Text,        {.Params, .Charset}},
	{"CLOB",        .Text,        {.Params, .Charset}},
	// D (13..18)
	{"DATE",        .Date,        {}},
	{"DATETIME",    .Timestamp,   {.Params, .Time_Zone}},
	{"DEC",         .Numeric,     {.Params, .Signed}},
	{"DECIMAL",     .Numeric,     {.Params, .Signed}},
	{"DOUBLE",      .Double,      {.Params, .Signed, .Double_Prec}},
	// E (18..19)
	{"ENUM",        .Enum,        {.Enum, .Charset}},
	// F (19..23)
	{"FIXED",       .Numeric,     {.Params, .Signed}},
	{"FLOAT",       .Float,       {.Params, .Signed}},
	{"FLOAT4",      .Float,       {.Params, .Signed}},
	{"FLOAT8",      .Double,      {.Params, .Signed}},
	// I (23..28)
	{"INT",         .Int,         {.Params, .Signed}},
	{"INT2",        .SmallInt,    {.Params, .Signed}},
	{"INT4",        .Int,         {.Params, .Signed}},
	{"INT8",        .BigInt,      {.Params, .Signed}},
	{"INTEGER",     .Int,         {.Params, .Signed}},
	// J (28..30)
	{"JSON",        .Json,        {}},
	{"JSONB",       .Json,        {}},
	// L (30..32)
	{"LONGBLOB",    .Bytes,       {.Params}},
	{"LONGTEXT",    .Text,        {.Params, .Charset}},
	// M (32..36)
	{"MEDIUMBLOB",  .Bytes,       {.Params}},
	{"MEDIUMINT",   .MediumInt,   {.Params, .Signed}},
	{"MEDIUMTEXT",  .Text,        {.Params, .Charset}},
	{"MONEY",       .Numeric,     {.Params, .Signed}},
	// N (36..39)
	{"NCHAR",       .Char,        {.Params, .Charset, .Char_Varying}},
	{"NUMERIC",     .Numeric,     {.Params, .Signed}},
	{"NVARCHAR",    .Varchar,     {.Params, .Charset}},
	// R (39..40)
	{"REAL",        .Float,       {.Params, .Signed}},
	// S (40..47)
	{"SERIAL",      .Serial,      {}},
	{"SERIAL2",     .SmallSerial, {}},
	{"SERIAL4",     .Serial,      {}},
	{"SERIAL8",     .BigSerial,   {}},
	{"SMALLINT",    .SmallInt,    {.Params, .Signed}},
	{"SMALLSERIAL", .SmallSerial, {}},
	{"STRING",      .Text,        {.Params, .Charset}},
	// T (47..55)
	{"TEXT",        .Text,        {.Params, .Charset}},
	{"TIME",        .Time,        {.Params, .Time_Zone}},
	{"TIMESTAMP",   .Timestamp,   {.Params, .Time_Zone}},
	{"TIMESTAMPTZ", .Timestamp,   {.Params, .Time_Zone, .Zoned}},
	{"TIMETZ",      .Time,        {.Params, .Time_Zone, .Zoned}},
	{"TINYBLOB",    .Bytes,       {.Params}},
	{"TINYINT",     .TinyInt,     {.Params, .Signed}},
	{"TINYTEXT",    .Text,        {.Params, .Charset}},
	// U (55..56)
	{"UUID",        .Uuid,        {}},
	// V (56..59)
	{"VARBINARY",   .Bytes,       {.Params}},
	{"VARCHAR",     .Varchar,     {.Params, .Charset}},
	{"VARCHAR2",    .Varchar,     {.Params, .Charset}},
}

@(private = "file", rodata)
SQL_TYPE_BUCKETS := [26][2]u8{
	'B' - 'A' = {0, 9},
	'C' - 'A' = {9, 13},
	'D' - 'A' = {13, 18},
	'E' - 'A' = {18, 19},
	'F' - 'A' = {19, 23},
	'I' - 'A' = {23, 28},
	'J' - 'A' = {28, 30},
	'L' - 'A' = {30, 32},
	'M' - 'A' = {32, 36},
	'N' - 'A' = {36, 39},
	'R' - 'A' = {39, 40},
	'S' - 'A' = {40, 47},
	'T' - 'A' = {47, 55},
	'U' - 'A' = {55, 56},
	'V' - 'A' = {56, 59},
}

@(private)
is_param_sql_type :: proc "contextless" (s: string) -> bool {
	spec, known := lookup_sql_type(s)
	return known && (.Params in spec.flags || .Enum in spec.flags)
}

@(private = "file")
lookup_sql_type :: proc "contextless" (s: string) -> (Type_Spec, bool) {
	if len(s) == 0 {
		return {}, false
	}
	c := s[0] &~ u8(0x20)
	if c < 'A' || c > 'Z' {
		return {}, false
	}
	r := SQL_TYPE_BUCKETS[c - 'A']
	for i := int(r[0]); i < int(r[1]); i += 1 {
		if ascii_eq_upper(s, SQL_TYPES[i].name) {
			return SQL_TYPES[i], true
		}
	}
	return {}, false
}

@(private)
parse_sql_type :: proc(p: ^Parser, col_name: string) -> (t: Sql_Type, ok: bool) {
	leading_unsigned := false
	had_sign := false
	if p_eat_kw(p, "UNSIGNED") {
		leading_unsigned = true
		had_sign = true
		if p_is_kw(p, "UNSIGNED") {
			p_fail(p, .Syntax, "duplicate UNSIGNED modifier in SQL type", p.cur, column = col_name)
			return {}, false
		}
	} else if p_eat_kw(p, "SIGNED") {
		had_sign = true
		if p_is_any_kw(p, "SIGNED", "UNSIGNED") {
			p_fail(p, .Syntax, "duplicate signedness modifier in SQL type", p.cur, column = col_name)
			return {}, false
		}
	}

	tok := p.cur
	// SQLite lets a column have no type.
	if !had_sign && (tok.kind == .Comma || tok.kind == .RParen || is_col_constraint_kw(p)) {
		return {kind = .Unknown}, true
	}
	if tok.kind != .Ident && tok.kind != .Quoted_Ident {
		p_fail(p, .Syntax, "expected SQL type name for column", tok, column = col_name)
		return {}, false
	}

	first_raw := token_raw(p.src, tok)
	first_quoted := tok.kind == .Quoted_Ident
	first_name, nok := p_read_ident(p)
	if !nok {
		return {}, false
	}

	if p.cur.kind == .Dot {
		p_advance(p)
		second_name, sok := p_read_ident(p)
		if !sok {
			p_fail(p, .Syntax, "expected type name after '.'", p.cur, column = col_name)
			return {}, false
		}
		t = {kind = .Named, named = second_name, named_schema = first_name}
		skip_balanced_parens(p)
	} else if first_quoted {
		t = {kind = .Named, named = first_name}
		skip_balanced_parens(p)
	} else if spec, found := lookup_sql_type(first_raw); found {
		t.kind = spec.kind
		t.exact_integer = spec.name == "INTEGER"
		if .Double_Prec in spec.flags {
			_ = p_eat_kw(p, "PRECISION")
		}
		if .Char_Varying in spec.flags && p_eat_kw(p, "VARYING") {
			t.kind = .Varchar
		}
		if .Bit in spec.flags && p_eat_kw(p, "VARYING") {
			t.kind = .Bytes
		}
		if .Enum in spec.flags {
			vals, vok := parse_enum_values(p, col_name)
			if !vok {
				return {}, false
			}
			t.enum_values = vals
		}
		if .Params in spec.flags {
			parse_type_params(p, &t)
			if p.err.kind != .None {
				return {}, false
			}
		}
		if .Bit in spec.flags && t.has_len && t.len != 1 {
			t.kind = .Bytes
		}
		if .Signed in spec.flags {
			for {
				if p_eat_kw(p, "UNSIGNED") {
					t.unsigned = true
				} else if p_eat_any_kw(p, "SIGNED", "ZEROFILL") {
					had_sign = true
				} else {
					break
				}
			}
		}
		if .Charset in spec.flags {
			had_cs := (p_eat_kw(p, "CHARACTER") && p_eat_kw(p, "SET")) || p_eat_kw(p, "CHARSET")
			if had_cs && (p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident) {
				p_advance(p)
			}
			if p_eat_kw(p, "BINARY") && !had_cs && ((p_eat_kw(p, "CHARACTER") && p_eat_kw(p, "SET")) || p_eat_kw(p, "CHARSET")) {
				if p.cur.kind == .Ident || p.cur.kind == .Quoted_Ident {
					p_advance(p)
				}
			}
		}
		if .Time_Zone in spec.flags {
			t.zoned = skip_time_zone(p) || .Zoned in spec.flags
		}
	} else if ascii_eq_upper(first_raw, "INTERVAL") {
		t = {kind = .Named, named = first_name}
		if p_eat_any_kw(p, "YEAR", "MONTH", "DAY", "HOUR", "MINUTE", "SECOND") {
			skip_balanced_parens(p)
			if p_eat_kw(p, "TO") && p_eat_any_kw(p, "YEAR", "MONTH", "DAY", "HOUR", "MINUTE", "SECOND") {
				skip_balanced_parens(p)
			}
		} else {
			skip_balanced_parens(p)
		}
	} else if leading_unsigned && ascii_eq_upper(first_raw, "BIG") && p_eat_kw(p, "INT") {
		t = {kind = .BigInt}
	} else if ascii_eq_upper(first_raw, "VARYING") && p_eat_kw(p, "CHARACTER") {
		t = {kind = .Varchar}
		parse_type_params(p, &t)
	} else if ascii_eq_upper(first_raw, "NATIVE") && p_eat_kw(p, "CHARACTER") {
		t = {kind = .Char}
		parse_type_params(p, &t)
	} else {
		t = {kind = .Named, named = first_name}
		skip_balanced_parens(p)
	}

	if p.err.kind != .None {
		return {}, false
	}
	if leading_unsigned {
		t.unsigned = true
	}
	parse_array_suffix(p, &t)
	if t.has_len || t.unsigned || t.is_array || had_sign {
		t.exact_integer = false
	}
	return t, true
}

@(private = "file")
parse_nonneg_int_param :: proc(p: ^Parser, msg: string) -> (u64, bool) {
	if p.cur.kind != .Number {
		p_fail(p, .Syntax, msg, p.cur)
		return 0, false
	}
	raw := token_raw(p.src, p.cur)
	if strings.contains_any(raw, ".eExX") {
		p_fail(p, .Syntax, msg, p.cur)
		return 0, false
	}
	n, nok := strconv.parse_u64(raw, 10)
	if !nok {
		p_fail(p, .Syntax, msg, p.cur)
		return 0, false
	}
	p_advance(p)
	return n, true
}

@(private = "file")
parse_type_params :: proc(p: ^Parser, t: ^Sql_Type) {
	if p.cur.kind != .LParen {
		return
	}
	p_advance(p)
	if !p_eat_kw(p, "MAX") {
		n, nok := parse_nonneg_int_param(p, "invalid integer length/precision in SQL type parameter")
		if !nok {
			return
		}
		t.has_len = true
		t.len = n
	}
	if p.cur.kind == .Comma {
		p_advance(p)
		sc, sok := parse_nonneg_int_param(p, "invalid integer scale in SQL type parameter")
		if !sok {
			return
		}
		t.has_scale = true
		t.scale = sc
	}
	_ = p_eat_any_kw(p, "CHAR", "BYTE")
	_ = p_expect(p, .RParen, "expected ')' closing type parameters")
}

// Skips `WITH [LOCAL] TIME ZONE` or `WITHOUT TIME ZONE`, reporting the first.
@(private = "file")
skip_time_zone :: proc(p: ^Parser) -> (with: bool) {
	with = p_is_kw(p, "WITH")
	if p_eat_any_kw(p, "WITH", "WITHOUT") {
		if with { _ = p_eat_kw(p, "LOCAL") }
		_ = p_eat_kw(p, "TIME")
		_ = p_eat_kw(p, "ZONE")
	}
	return
}

@(private = "file")
parse_array_suffix :: proc(p: ^Parser, t: ^Sql_Type) {
	strict := t != nil
	for {
		if p.cur.kind == .LBracket {
			p_advance(p)
			if p.cur.kind == .Number {
				p_advance(p)
			}
			if strict {
				if !p_expect(p, .RBracket, "expected ']' closing an array dimension") {
					return
				}
			} else if p.cur.kind == .RBracket {
				p_advance(p)
			}
		} else if p.cur.kind == .Empty_Brackets || (strict && p_is_kw(p, "ARRAY")) {
			p_advance(p)
		} else {
			return
		}
		if strict {
			t.is_array = true
		}
	}
}

@(private)
is_arith_op :: proc "contextless" (k: Token_Kind) -> bool {
	#partial switch k {
	case .Plus, .Minus, .Star, .Slash, .Percent, .Concat, .Op:
		return true
	}
	return false
}

@(private)
parse_default_value :: proc(p: ^Parser) -> (Literal, bool) {
	depth := 0
	for p.cur.kind == .LParen {
		p_advance(p)
		depth += 1
	}
	l, ok := try_parse_literal(p)
	if ok { skip_pg_cast(p) }
	for ok && depth > 0 {
		if p.cur.kind != .RParen {
			ok = false
			break
		}
		p_advance(p)
		skip_pg_cast(p)
		depth -= 1
	}
	if depth > 0 {
		skip_open_parens(p, depth)
		skip_pg_cast(p)
		if is_arith_op(p.cur.kind) { skip_default_expr_tail(p) }
		return {}, false
	}
	if !ok || is_arith_op(p.cur.kind) {
		skip_default_expr_tail(p)
		return {}, false
	}
	return l, true
}

@(private)
skip_pg_cast :: proc(p: ^Parser) {
	for p.cur.kind == .Cast {
		p_advance(p)
		if skip_qualified_name(p) {
			_ = p_eat_any_kw(p, "VARYING", "PRECISION")
			skip_balanced_parens(p)
			_ = skip_time_zone(p)
			parse_array_suffix(p, nil)
		}
	}
}

@(private)
try_parse_literal :: proc(p: ^Parser) -> (Literal, bool) {
	if p_eat_kw(p, "NULL") {
		return {kind = .Null}, true
	}
	if p_eat_kw(p, "TRUE") {
		return {kind = .Bool, bool_val = true}, true
	}
	if p_eat_kw(p, "FALSE") {
		return {kind = .Bool, bool_val = false}, true
	}
	if p.cur.kind == .String {
		s, sok := p_read_string(p)
		return {kind = .String, text = s}, sok
	}
	neg := false
	if p.cur.kind == .Minus || p.cur.kind == .Plus {
		if p_peek(p).kind != .Number {
			return {}, false
		}
		neg = p.cur.kind == .Minus
		p_advance(p)
	}
	// A hexadecimal number names bytes, not a number.
	if p.cur.kind != .Number || (p.cur.hi - p.cur.lo > 1 && p.src[p.cur.lo + 1] | 0x20 == 'x') {
		return {}, false
	}
	raw := token_raw(p.src, p_advance(p))
	text: string
	if neg {
		joined, jerr := strings.concatenate({"-", raw}, p.a)
		if jerr != nil {
			p_oom(p)
			return {}, false
		}
		text = joined
	} else {
		text = raw
	}
	if !spell.valid_decimal_text(text) || strings.has_prefix(text, ".") || strings.has_prefix(text, "-.") || strings.has_suffix(text, ".") {
		norm, _, nst := spell.normalize_decimal_text(text, nil, p.a)
		if nst != .Ok {
			if nst == .Out_Of_Memory { p_oom(p) }
			return {}, false
		}
		text = norm
	}
	if !strings.contains_any(text, ".eE") {
		if iv, iok := strconv.parse_i64(text, 10); iok {
			return {kind = .Integer, int_val = iv, text = text}, true
		}
	}
	return {kind = .Decimal, text = text}, true
}
