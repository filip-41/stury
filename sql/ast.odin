package sql

import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"
import "stury:lib/query"

// Package sql implements stateless SQL queries over `stury:lib/query` and `stury:engine`:
// - `ast.odin`: immutable compiled `Program`, AST nodes, error types, and arena ownership.
// - `lex.odin`: zero-alloc SQL lexer (`--`/`/* */` comments, `'...'`, `"..."`/`\`...\``, `~`, `$var`).
// - `parse.odin`: bounded-depth recursive-descent parser for `SELECT`/`FROM`/`JOIN`/`UNNEST`/`LATERAL`/subqueries/`~<lang>(...)`/`WHERE`/`GROUP BY`/`HAVING`/`ORDER BY`/`LIMIT`/`OFFSET`.
// - `plan.odin`: `query.Plan` demand extraction (main + aux + URIs + embeds), Hints 1/2/3 (`sql_nulls`), and `static_paths` for `check --filter`.
// - `expr.odin`: 3-valued NULL expression evaluator, scalar/math/string/date/JSON functions, CAST, LIKE/ILIKE, and embedded `~<lang>` calls.
// - `eval.odin`: streaming row fast path, frozen shared `Hash_Index` joins (`INNER`/`LEFT`/`RIGHT`/`FULL`/`CROSS`/`SEMI`/`ANTI`), `UNNEST`/`LATERAL`, grouped aggregates, sorting, and budgets.
// - `embed.odin`: `sql.embed_provider()` for cross-language `~sql(...)` invocation via `query.Embed_Registry`.

Compile_Options :: struct {
	// Maximum AST / expression nesting depth (0 defaults to `DEFAULT_MAX_DEPTH`).
	max_depth:       int,
	// Known external `--with` auxiliary source names so `FROM name` resolves as `.Aux` instead of aliasing main input.
	aux_names:       []string,
	// Outer lexical/global `$var` names visible when compiled via `~sql(...)` inside `jq`.
	visible_vars:    []string,
	// Compile-time registry for embedded `~jq(...)`, `~jsonpath(...)`, `~css(...)`, `~sql(...)` calls (never retained).
	embed:           ^query.Embed_Registry,
	embed_depth:     u8,
	max_embed_depth: u8,
}

DEFAULT_MAX_DEPTH :: 256

Error_Kind :: enum u8 {
	None,
	Syntax,
	Semantic,
	Depth,
	Memory,
}

Compile_Error :: struct {
	kind:          Error_Kind,
	offset:        int,
	message:       string,
	message_owned: bool,
	allocator:     runtime.Allocator,
}

destroy_compile_error :: proc(err: ^Compile_Error) {
	if err == nil {
		return
	}
	if err.message_owned && len(err.message) > 0 && err.allocator.procedure != nil {
		delete(err.message, err.allocator)
	}
	err^ = {}
}

Exec_Mode :: enum u8 {
	// Pure stateless per-row SELECT/WHERE (including per-row UNNEST/LATERAL/table-embed) with no aux joins, GROUP BY, aggregates, DISTINCT, ORDER BY, LIMIT/OFFSET, or CTEs.
	Row_Stream,
	// Streaming left rows joined (`INNER`/`LEFT`/`SEMI`/`ANTI`/`CROSS`) against pre-indexed aux sources (no RIGHT/FULL join, GROUP BY, aggregates, DISTINCT, ORDER BY, LIMIT/OFFSET, or CTEs).
	Row_Stream_With_Aux,
	// Full relational pipeline (RIGHT/FULL JOIN / GROUP BY / aggregates / DISTINCT / ORDER BY / LIMIT / OFFSET / CTEs / non-main FROM).
	Pipeline,
}

Source_Kind :: enum u8 {
	Main,
	Aux,
	Cte,
	Subquery,
	Unnest,
	Embed,
}

Table_Ref :: struct {
	source:          Source_Kind,
	name:            string,      // original table identifier (e.g. `_`, `input`, `users`, `'file.json'`, cte name)
	alias:           string,      // effective table qualifier name (`AS alias` or `name`)
	has_alias:       bool,        // explicit alias given
	path:            []tape.Step, // optional nested path inside the source document (e.g. `FROM input.items`)
	cte_idx:         int,         // index into `Select_Stmt.ctes` when `source == .Cte`, else -1
	is_uri:          bool,        // true for quoted file paths (`FROM 'users.json'`), resolved by Layer 7 CLI/host
	is_param:        bool,        // true for `$var` table references (`FROM $orders`)
	is_lateral:      bool,        // true for `LATERAL (...)` or `LATERAL UNNEST(...)`
	subquery:        ^Select_Stmt, // for `.Subquery`
	unnest_expr:     ^Expr,        // for `.Unnest`
	with_ordinality: bool,         // for `.Unnest` (`WITH ORDINALITY`)
	col_aliases:     []string,     // optional column aliases `AS t(col1 [, col2])` for `.Unnest` / derived tables
	embed_idx:       int,          // index into `Program.embeds` when `source == .Embed`, else -1
	embed_src:       ^Table_Ref,   // optional 2nd arg source to `FROM ~<lang>('...', src)` (nil = main `_`)
	embed_src_table: int,          // preceding table slot index for `JOIN LATERAL ~<lang>('...', alias[.path])`, else -1
	offset:          int,
}

Join_Kind :: enum u8 {
	Inner,
	Left,
	Right,
	Full,
	Cross,
	Semi,
	Anti,
}

// Pre-analyzed equi-join key pair `left_expr = right_expr` extracted from `JOIN ... ON ...`.
Equi_Key :: struct {
	left_expr:  ^Expr,
	right_expr: ^Expr,
}

Join_Clause :: struct {
	kind:       Join_Kind,
	table:      Table_Ref,
	on:         ^Expr,
	using_cols: []string,   // column names from `JOIN ... USING (a, b)` (desugared into `on` + coalesced in `SELECT *`)
	equi_keys:  []Equi_Key, // extracted equi-join pairs for `query.Hash_Index`
	residual:   ^Expr,      // remaining non-equi `ON` predicate (nil if fully covered by `equi_keys`)
	offset:     int,
}

Select_Item_Kind :: enum u8 {
	Expr,
	Star,
	Table_Star,
}

Select_Item :: struct {
	kind:      Select_Item_Kind,
	expr:      ^Expr,
	table:     string, // for `.Table_Star`
	table_idx: int,    // resolved table slot for `.Table_Star` (-1 if unresolved)
	alias:     string, // explicit `AS alias` or synthesized output column name
	has_alias: bool,
	offset:    int,
}

Order_Item :: struct {
	expr:        ^Expr,
	desc:        bool,
	nulls_first: Maybe(bool),
	ordinal:     int, // 1-based SELECT item ordinal when `ORDER BY 1`, else 0
	offset:      int,
}

Cte :: struct {
	name:   string,
	query:  ^Select_Stmt,
	offset: int,
}

Agg_Kind :: enum u8 {
	Count_Star,
	Count,
	Sum,
	Avg,
	Min,
	Max,
	Array_Agg,
	String_Agg,
}

Agg_Spec :: struct {
	kind:        Agg_Kind,
	arg:         ^Expr, // nil for `.Count_Star`
	delim:       ^Expr, // delimiter expr for `.String_Agg`
	is_distinct: bool,
}

Select_Stmt :: struct {
	ctes:              []Cte,
	is_distinct:       bool,
	items:             []Select_Item,
	has_from:          bool,
	from:              Table_Ref,
	joins:             []Join_Clause,
	where_expr:        ^Expr,
	group_by:          []^Expr,
	having:            ^Expr,
	order_by:          []Order_Item,
	limit:             i64,
	has_limit:         bool,
	offset:            i64,
	has_offset:        bool,
	// Analysis metadata populated during compilation.
	aggregates:        []Agg_Spec,
	has_aggregates:    bool,
	table_count:       int, // 1 (FROM) + len(joins)
	outer_table_count: int, // number of outer correlated tables visible inside a `LATERAL` subquery
	slot_demands:      []query.Source_Demand, // per-table-slot row-relative demands (arena-owned) for partial-row pipeline detach
}

Path_Part_Kind :: enum u8 {
	Name,
	Index,
}

Path_Part :: struct {
	kind:  Path_Part_Kind,
	name:  string,
	index: i64,
}

Unary_Op :: enum u8 {
	Neg,
	Pos,
	Not,
}

Binary_Op :: enum u8 {
	Add,
	Sub,
	Mul,
	Div,
	Mod,
	Concat,
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	And,
	Or,
}

Cast_Type :: enum u8 {
	Int,
	Float,
	Text,
	Bool,
}

Func_Kind :: enum u8 {
	Unknown,
	// Null / conditional
	Coalesce,
	Nullif,
	Ifnull,
	Greatest,
	Least,
	// String
	Lower,
	Upper,
	Length,
	Substr,
	Trim,
	Ltrim,
	Rtrim,
	Concat,
	Concat_Ws,
	Replace,
	Split_Part,
	Starts_With,
	Ends_With,
	Contains,
	Left_Str,
	Right_Str,
	Instr,
	// Math
	Abs,
	Round,
	Floor,
	Ceil,
	Mod,
	Power,
	Sqrt,
	Ln,
	Log10,
	Sign,
	// JSON / document
	Typeof,
	Json_Keys,
	Array_Contains,
	// Date / time (ISO-8601 UTC, zero OS calls)
	Date_Part,
	Date_Trunc,
	Epoch_Seconds,
	To_Timestamp,
	// Aggregates (contiguous range checked by `is_agg_func`)
	Count,
	Sum,
	Avg,
	Min,
	Max,
	Array_Agg,
	String_Agg,
}

Case_When :: struct {
	cond: ^Expr,
	then: ^Expr,
}

Expr_Kind :: enum u8 {
	Literal,
	Param,
	Path,
	Unary,
	Binary,
	Is_Null,
	Is_Bool,
	In_List,
	Between,
	Like,
	Case,
	Cast,
	Call,
	Embed,
	Array_Embed,
	Exists_Embed,
}

Expr :: struct {
	kind:             Expr_Kind,
	offset:           int,
	literal:          query.Value,   // `.Literal` (frozen scalar or arena-backed borrowed string)
	lit_num_raw:      string,        // `.Literal` raw decimal text for wide integers past `i64` (parsed via `query.parse_number`)
	param_name:       string,        // `.Param` (`$name` without leading `$`)
	parts:            []Path_Part,   // `.Path` raw parsed path
	table_idx:        int,           // `.Path` resolved table slot (-1 = unqualified/alias, 0 = FROM, 1..N = JOIN)
	is_outer:         bool,          // `.Path` resolved against outer `LATERAL` scope (`ec.outer_rows[table_idx]`)
	whole_row:        bool,          // `.Path` bare table alias referencing the entire row (`rows[table_idx]`)
	steps:            []tape.Step,   // `.Path` resolved path steps inside the target table row
	alias_ref:        int,           // `.Path` SELECT-item index when resolved to a SELECT alias in HAVING/ORDER BY, else -1
	unary_op:         Unary_Op,      // `.Unary`
	binary_op:        Binary_Op,     // `.Binary`
	a, b, c:          ^Expr,         // operands (`.Unary`: a; `.Binary`: a,b; `.Between`: a,b,c; `.Like`: a,b; `.Cast`: a; `.Is_Null`/`.Is_Bool`: a; `.Embed`: optional target expr `a`)
	negated:          bool,          // `.Is_Null`, `.Is_Bool`, `.In_List`, `.Between`, `.Like`
	bool_target:      bool,          // `.Is_Bool` (`IS [NOT] TRUE` vs `IS [NOT] FALSE`)
	case_insensitive: bool,          // `.Like` (`ILIKE`)
	escape:           u8,            // `.Like` escape byte (0 = none)
	list:             []^Expr,       // `.In_List`, `.Call` args
	whens:            []Case_When,   // `.Case`
	cast_type:        Cast_Type,     // `.Cast`
	try_cast:         bool,          // `.Cast` (`TRY_CAST` returns NULL on parse failure)
	func_name:        string,        // `.Call` original name
	func_kind:        Func_Kind,     // `.Call`
	is_distinct:      bool,          // `.Call` (`COUNT(DISTINCT x)`, `ARRAY_AGG(DISTINCT x)`, `STRING_AGG(DISTINCT x, ',')`)
	star:             bool,          // `.Call` (`COUNT(*)`)
	agg_idx:          int,           // `.Call` index into `Select_Stmt.aggregates` (-1 if scalar)
	embed_idx:        int,           // `.Embed`, `.Array_Embed`, `.Exists_Embed` index into `Program.embeds`
}

// Immutable compiled stateless SQL program. Safe to share across concurrent runs.
Program :: struct {
	arena:           mem.Dynamic_Arena,
	allocator:       runtime.Allocator,     // arena allocator
	backing:         runtime.Allocator,     // caller allocator for freeing `Program`, `embeds`, and plans
	stmt:            ^Select_Stmt,
	plan:            query.Plan,            // record-level plan (framed NDJSON, CSV, TSV, single-object rows)
	doc_plan:        query.Plan,            // document-level plan (single JSON/YAML/CBOR array, with Hint 1 Spine_Parallel)
	embeds:          []query.Embed_Program, // compiled embedded `~<lang>(...)` programs owned by `backing`
	referenced_vars: []string,              // distinct `$var` param/table names (slices into arena)
	exec_mode:       Exec_Mode,
	is_select_star:  bool, // true iff `SELECT *` with no joins/transforms
	uses_where:      bool,
	uses_facts:      bool,
	reads_main:      bool, // true iff any table, CTE, subquery, join, or embed reads primary main input
}

destroy_program :: proc(prog: ^Program) {
	if prog == nil {
		return
	}
	backing := prog.backing
	for &ep in prog.embeds {
		query.destroy_embed_program(&ep)
	}
	delete(prog.embeds, backing)
	delete(prog.referenced_vars, backing)
	query.destroy_plan(&prog.plan)
	query.destroy_plan(&prog.doc_plan)
	mem.dynamic_arena_destroy(&prog.arena)
	free(prog, backing)
}

// Reports whether `prog` reads from the primary main input (`_`/`input`/omitted FROM, including inside CTEs/subqueries/joins/embeds).
uses_main_input :: proc "contextless" (prog: ^Program) -> bool {
	if prog == nil {
		return false
	}
	return prog.reads_main
}

// Returns the appropriate `query.Plan` for a given framing:
// framed streams (`.Lines`, `.Seq`, `.Elements`, `.Members`) use row-level `prog.plan`,
// while unframed single documents (e.g. a JSON array `[{...}, ...]`) use `prog.doc_plan`.
plan_for_framing :: proc "contextless" (prog: ^Program, is_framed: bool) -> ^query.Plan {
	if prog == nil {
		return nil
	}
	if is_framed {
		return &prog.plan
	}
	return &prog.doc_plan
}

@(private)
is_agg_func :: #force_inline proc "contextless" (k: Func_Kind) -> bool {
	return k >= .Count && k <= .String_Agg
}

@(private)
compile_depth_limit :: #force_inline proc "contextless" (opts: Compile_Options) -> int {
	return opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
}

@(private)
is_sql_null :: #force_inline proc "contextless" (v: query.Value) -> bool {
	return query.is_null_or_absent(v)
}
