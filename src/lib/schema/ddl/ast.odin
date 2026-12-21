// SQL DDL AST types, parsed output container, and case-insensitive column/enum lookup helpers.
package ddl

import "base:runtime"
import "core:mem"
import "stury:lib/schema/rules"

@(private)
MAX_EXPR_DEPTH :: 128

@(private)
Expr_Index :: distinct i32
@(private)
NO_EXPR :: Expr_Index(-1)

@(private)
Sql_Type_Kind :: enum u8 {
	Unknown,
	TinyInt, SmallInt, MediumInt, Int, BigInt,
	SmallSerial, Serial, BigSerial,
	Float, Double, Numeric, Bool,
	Text, Varchar, Char,
	Uuid, Date, Time, Timestamp,
	Json, Bytes, Enum, Named,
}

@(private)
Sql_Type :: struct {
	kind:          Sql_Type_Kind,
	has_len:       bool,
	has_scale:     bool,
	unsigned:      bool,
	is_array:      bool,
	zoned:         bool, // a time or timestamp with its time zone
	exact_integer: bool, // spelled `INTEGER` with no length, sign modifier, or array suffix (SQLite rowid alias)
	len:           u64,
	scale:         u64,
	enum_values:   []string,
	named:         string,
	named_schema:  string,
}

@(private)
Literal_Kind :: enum u8 { Null, Bool, Integer, Decimal, String }

@(private)
Literal :: struct {
	kind:     Literal_Kind,
	bool_val: bool,
	int_val:  i64,
	text:     string,
}

@(private)
Cmp_Op :: enum u8 { Eq, Neq, Lt, Lte, Gt, Gte }

@(private)
Expr_Kind :: enum u8 {
	Ident, Literal, Length_Call, Compare, Between, In_List, Is_Null, Is_Bool, Like, And, Or, Not, Unsupported,
}

@(private)
Expr :: struct {
	kind:        Expr_Kind,
	cmp:         Cmp_Op,
	negated:     bool,
	null_listed: bool, // an `IN` list held a NULL, which `literals` leaves out
	lhs:         Expr_Index,
	rhs:         Expr_Index,
	hi:          Expr_Index,
	ident:       string,
	table_qual:  string,
	lit:         Literal,
	literals:    []Literal,
	pattern:     string,
	escape:      u8,
}

@(private)
Foreign_Key :: rules.Sql_Foreign_Key

@(private)
Unique_Constraint :: struct {
	columns: []string,
	primary: bool,
}

@(private)
Column_Def :: struct {
	name:              string,
	type:              Sql_Type,
	not_null:          bool,
	explicit_not_null: bool,
	primary_key:       bool,
	pk_desc:           bool,
	unique:            bool,
	has_default:       bool,
	has_default_lit:   bool,
	default_lit:       Literal,
	checks:            []Expr_Index,
	references:        Maybe(Foreign_Key),
	offset:            u32,
}

// A table of fewer columns finds a name faster by a scan than through a map.
@(private)
INDEXED_COLUMNS :: 16

@(private)
Table_Def :: struct {
	schema_name:  string,
	name:         string,
	columns:      []Column_Def,
	by_name:      map[string]i32, // each column's index by its name in lower case, once there are `INDEXED_COLUMNS`
	primary_key:  []string,
	pk_desc:      bool,
	uniques:      [dynamic]Unique_Constraint,
	foreign_keys: [dynamic]Foreign_Key,
	checks:       [dynamic]Expr_Index,
	offset:       u32,
}

@(private)
Enum_Type_Def :: struct {
	schema_name: string,
	name:        string,
	values:      []string,
}

@(private)
Parsed :: struct {
	src:         []u8, // the text the parse read, which offsets index
	tables:      []Table_Def,
	enums:       []Enum_Type_Def,
	enum_index:  map[string]i32, // each enum type's first index by its name and by `schema.name`, in lower case
	exprs:       []Expr,
	arena:       mem.Dynamic_Arena,
	arena_ready: bool,
}

@(private)
parsed_destroy :: proc(p: ^Parsed) {
	if p == nil {
		return
	}
	if p.arena_ready {
		mem.dynamic_arena_destroy(&p.arena)
	}
	p^ = {}
}

// Lower-cased `schema_name.name` (or `name` when `schema_name` is empty) in `buf`, or `false` if it does not fit.
@(private)
qual_key :: proc(buf: []u8, schema_name, name: string) -> (string, bool) {
	need := len(name) + (len(schema_name) + 1 if schema_name != "" else 0)
	if need > len(buf) { return "", false }
	n := 0
	if schema_name != "" {
		n = copy(buf, schema_name)
		buf[n] = '.'
		n += 1
	}
	n += copy(buf[n:], name)
	k, _ := folded(string(buf[:n]), buf, {})
	return k, true
}

// The enum type `schema_name.name` names in any case, or `name` alone when `schema_name` is empty.
@(private)
find_enum :: proc(parsed: ^Parsed, schema_name, name: string) -> (values: []string, found: bool) {
	buf: [256]u8 = ---
	if key, ok := qual_key(buf[:], schema_name, name); ok {
		i := parsed.enum_index[key] or_return
		return parsed.enums[i].values, true
	}
	for e in parsed.enums {
		if ascii_eq_fold(e.name, name) && (schema_name == "" || ascii_eq_fold(e.schema_name, schema_name)) {
			return e.values, true
		}
	}
	return nil, false
}

// The table `schema_name.name` names in any case. When `allow_bare` is set and no exact schema match exists,
// falls back to the first table declared without a schema. When `schema_name` is empty and `prefer_schema` is set,
// prefers a table in `prefer_schema` before falling back to the first match.
@(private)
find_table :: proc(tables: []Table_Def, schema_name, name: string, allow_bare := false, prefer_schema := "") -> ^Table_Def {
	loose: ^Table_Def
	for &t in tables {
		if !ascii_eq_fold(t.name, name) { continue }
		if schema_name == "" {
			if prefer_schema == "" || ascii_eq_fold(t.schema_name, prefer_schema) { return &t }
			if loose == nil { loose = &t }
		} else if ascii_eq_fold(t.schema_name, schema_name) {
			return &t
		} else if allow_bare && t.schema_name == "" && loose == nil {
			loose = &t
		}
	}
	return loose
}

// The index of the column `name` names in any case, or -1.
@(private)
column_index :: proc(tbl: ^Table_Def, name: string) -> int {
	buf: [256]u8 = ---
	if len(tbl.by_name) > 0 && len(name) <= len(buf) {
		key, _ := folded(name, buf[:], {})
		return int(tbl.by_name[key] or_else -1)
	}
	for col, i in tbl.columns {
		if ascii_eq_fold(col.name, name) {
			return i
		}
	}
	return -1
}

// `s` in lower case ASCII, in `buf` when it fits, else from `a`.
@(private)
folded :: proc(s: string, buf: []u8, a: runtime.Allocator) -> (out_s: string, err: runtime.Allocator_Error) {
	out := buf[:len(s)] if len(s) <= len(buf) else nil
	if out == nil && len(s) > 0 {
		out = rules.make_slice_checked(u8, len(s), a) or_return
	}
	for c, i in transmute([]u8)s {
		out[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	}
	return string(out), nil
}
