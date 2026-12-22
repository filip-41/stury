package sql

import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"
import "stury:lib/query"

// Package sql implements stateless SQL queries over `stury:lib/query` and `stury:engine`.
// Compiled `Program`s are immutable and safe to share across concurrent worker runs.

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
	// When true, unknown bare table names resolve as `.Aux` for runtime dynamic bindings.
	dynamic_aux:       bool,
	// When true, missing columns evaluate to NULL (JSON absent-key semantics); unknown FROM/JOIN names still fail.
	permissive:        bool,
	// Additional table names that alias the main input document (e.g. DDL table name during `check --filter`).
	allow_main_tables: []string,
}

@(private)
DEFAULT_MAX_DEPTH :: 256

Exec_Mode :: enum u8 {
	// Pure stateless per-row SELECT/WHERE (including per-row UNNEST/LATERAL/table-embed) with no aux joins, GROUP BY, aggregates, DISTINCT, ORDER BY, LIMIT/OFFSET, or CTEs.
	Row_Stream,
	// Streaming left rows joined (`INNER`/`LEFT`/`SEMI`/`ANTI`/`CROSS`) against pre-indexed aux sources (no RIGHT/FULL join, GROUP BY, aggregates, DISTINCT, ORDER BY, LIMIT/OFFSET, or CTEs).
	Row_Stream_With_Aux,
	// Full relational pipeline (RIGHT/FULL JOIN / GROUP BY / aggregates / DISTINCT / ORDER BY / LIMIT / OFFSET / CTEs / non-main FROM).
	Pipeline,
}

@(private)
Source_Kind :: enum u8 {
	Main,
	Aux,
	Cte,
	Subquery,
	Unnest,
	Embed,
	Pivot,
	Unpivot,
	Describe,
	Summarize,
}

@(private)
Pivot_Agg :: struct {
	expr:      ^Expr, // aggregate `.Call` expression (e.g. `SUM(rev)`)
	alias:     string,
	has_alias: bool,
	offset:    int,
}

@(private)
Pivot_In_Item :: struct {
	expr:      ^Expr, // constant literal / value expression
	alias:     string,
	has_alias: bool,
	offset:    int,
}

@(private)
Pivot_Spec :: struct {
	input:        ^Table_Ref,
	on_expr:      ^Expr,
	in_items:     []Pivot_In_Item, // empty = auto-discover distinct values
	aggs:         []Pivot_Agg,
	group_by:     []^Expr,         // empty = auto group by remaining columns
	has_group_by: bool,
	offset:       int,
}

@(private)
Unpivot_Col :: struct {
	col:       string,
	alias:     string,
	has_alias: bool,
	offset:    int,
}

@(private)
Unpivot_Spec :: struct {
	input:         ^Table_Ref,
	value_col:     string,
	name_col:      string,
	cols:          []Unpivot_Col,
	include_nulls: bool,
	offset:        int,
}

@(private)
Table_Ref :: struct {
	source:          Source_Kind,
	name:            string,        // original table identifier (e.g. `_`, `input`, `users`, `'file.json'`, cte name)
	alias:           string,        // effective table qualifier name (`AS alias` or `name`)
	has_alias:       bool,          // explicit alias given
	path:            []tape.Step,   // optional nested path inside the source document (e.g. `FROM input.items`)
	cte_idx:         int,           // index into `Select_Stmt.ctes` when `source == .Cte`, else -1
	is_uri:          bool,          // true for quoted file paths (`FROM 'users.json'`), resolved by CLI/host
	is_param:        bool,          // true for `$var` table references (`FROM $orders`)
	is_lateral:      bool,          // true for `LATERAL (...)` or `LATERAL UNNEST(...)`
	subquery:        ^Select_Stmt,  // for `.Subquery`
	unnest_expr:     ^Expr,         // for `.Unnest`
	with_ordinality: bool,          // for `.Unnest` (`WITH ORDINALITY`)
	col_aliases:     []string,      // optional column aliases `AS t(col1 [, col2])` for `.Unnest` / derived tables
	embed_idx:       int,           // index into `Program.embeds` when `source == .Embed`, else -1
	embed_src:       ^Table_Ref,    // optional 2nd arg source to `FROM ~<lang>('...', src)` (nil = main `_`)
	embed_src_table: int,           // preceding table slot index for `JOIN LATERAL ~<lang>('...', alias[.path])`, else -1
	pivot:           ^Pivot_Spec,   // for `.Pivot`
	unpivot:         ^Unpivot_Spec, // for `.Unpivot`
	meta_src:        ^Table_Ref,    // for `.Describe` / `.Summarize`
	offset:          int,
}

@(private)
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
@(private)
Equi_Key :: struct {
	left_expr:  ^Expr,
	right_expr: ^Expr,
}

@(private)
Join_Clause :: struct {
	kind:         Join_Kind,
	table:        Table_Ref,
	on:           ^Expr,
	using_cols:   []string,   // column names from `JOIN ... USING (a, b)` (desugared into `on` + coalesced in `SELECT *`)
	using_quoted: []bool,     // parallel to `using_cols` when any column name was double-quoted
	equi_keys:    []Equi_Key, // extracted equi-join pairs for `query.Hash_Index`
	residual:     ^Expr,      // remaining non-equi `ON` predicate (nil if fully covered by `equi_keys`)
	offset:       int,
}

@(private)
Select_Item_Kind :: enum u8 {
	Expr,
	Star,
	Table_Star,
}

@(private)
Select_Item :: struct {
	kind:      Select_Item_Kind,
	expr:      ^Expr,
	table:     string, // for `.Table_Star`
	table_idx: int,    // resolved table slot for `.Table_Star` (-1 if unresolved)
	alias:     string, // explicit `AS alias` or synthesized output column name
	has_alias: bool,
	offset:    int,
}

@(private)
Order_Item :: struct {
	expr:        ^Expr,
	desc:        bool,
	nulls_first: Maybe(bool),
	ordinal:     int, // 1-based SELECT item ordinal when `ORDER BY 1`, else 0
	offset:      int,
}

@(private)
Cte :: struct {
	name:         string,
	col_aliases:  []string,
	allow_self:   bool, // true when declared inside `WITH RECURSIVE`
	is_recursive: bool, // true when `query` actually self-references this CTE
	query:        ^Select_Stmt,
	offset:       int,
}

@(private)
Frame_Mode :: enum u8 {
	None,
	Rows,
	Range,
}

@(private)
Frame_Bound_Kind :: enum u8 {
	Unbounded_Preceding,
	Preceding,
	Current_Row,
	Following,
	Unbounded_Following,
}

@(private)
Frame_Bound :: struct {
	kind: Frame_Bound_Kind,
	expr: ^Expr,
}

@(private)
Window_Spec :: struct {
	ref_name:       string,
	partition_by:   []^Expr,
	order_by:       []Order_Item,
	frame_start:    Frame_Bound,
	frame_end:      Frame_Bound,
	offset:         int,
	frame_mode:     Frame_Mode,
	part_resolved:  bool,
	ord_resolved:   bool,
	frame_resolved: bool,
}

@(private)
Named_Window :: struct {
	name:   string,
	spec:   Window_Spec,
	offset: int,
}

@(private)
Win_Call_Spec :: struct {
	args:        []^Expr,
	over:        ^Window_Spec,
	filter:      ^Expr,
	func_kind:   Func_Kind,
	star:        bool,
	is_distinct: bool,
}

@(private)
Agg_Kind :: enum u8 {
	Count_Star,
	Count,
	Sum,
	Avg,
	Min,
	Max,
	Array_Agg,
	String_Agg,
	Median,
	Stddev_Samp,
	Stddev_Pop,
	Var_Samp,
	Var_Pop,
	Quantile,
}

@(private)
Set_Op_Kind :: enum u8 {
	None,
	Union,
	Union_All,
	Intersect,
	Intersect_All,
	Except,
	Except_All,
}

@(private)
Set_Branch :: struct {
	op:   Set_Op_Kind,
	stmt: ^Select_Stmt,
}

@(private)
Agg_Spec :: struct {
	kind:        Agg_Kind,
	arg:         ^Expr, // nil for `.Count_Star`
	delim:       ^Expr, // delimiter expr for `.String_Agg` or quantile `p` expr for `.Quantile`
	filter:      ^Expr, // optional `FILTER (WHERE <expr>)` predicate
	is_distinct: bool,
}

@(private)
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
	named_windows:     []Named_Window,
	order_by:          []Order_Item,
	limit:             i64,
	limit_param:       string,
	has_limit:         bool,
	offset:            i64,
	offset_param:      string,
	has_offset:        bool,
	// Compound set-operation branches (`UNION [ALL]`) attached to the lead branch.
	set_branches:      []Set_Branch,
	set_order_by:      []Order_Item,
	set_limit:         i64,
	set_limit_param:   string,
	has_set_limit:     bool,
	set_offset:        i64,
	set_offset_param:  string,
	has_set_offset:    bool,
	// Analysis metadata populated during compilation.
	aggregates:            []Agg_Spec,
	has_aggregates:        bool,
	windows:               []Win_Call_Spec,
	has_windows:           bool,
	has_expr_subquery:     bool,
	select_aliases_unique: bool, // true iff all `items` are `.Expr` with distinct aliases (allows `object_put_fresh`)
	embed_where:           ^Expr, // prefix of pure table-0 `WHERE` conjuncts pushed into `FROM ~jq(...)` / `FROM ~jsonpath(...)`
	pre_where:             ^Expr, // pure table-0 `WHERE` conjuncts pushed down before `expand_joins` (nil if none/RIGHT/FULL)
	post_where:            ^Expr, // remaining `WHERE` conjuncts evaluated after joins (`== where_expr` when `pre_where == nil`)
	table_count:           int, // 1 (FROM) + len(joins)
	outer_table_count:     int, // number of outer correlated tables visible inside a `LATERAL` subquery
	slot_demands:          []query.Source_Demand, // per-table-slot row-relative demands (arena-owned) for partial-row pipeline detach
}

@(private)
Path_Part_Kind :: enum u8 {
	Name,
	Index,
}

@(private)
Path_Part :: struct {
	kind:   Path_Part_Kind,
	name:   string,
	index:  i64,
	quoted: bool, // true when parsed from a double-quoted identifier (exact case)
}

@(private)
Unary_Op :: enum u8 {
	Neg,
	Pos,
	Not,
}

@(private)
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

@(private)
Cast_Type :: enum u8 {
	Int,
	Float,
	Text,
	Bool,
	Date,
	Time,
	Timestamp,
	Timestamp_Tz,
}

@(private)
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
	Date,
	Date_Part,
	Date_Trunc,
	Date_Diff,
	Date_Add,
	Date_Sub,
	Strftime,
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
	Median,
	Stddev_Samp,
	Stddev_Pop,
	Var_Samp,
	Var_Pop,
	Quantile,
	// Window-only functions (contiguous range checked by `is_window_only_func`)
	Row_Number,
	Rank,
	Dense_Rank,
	Percent_Rank,
	Cume_Dist,
	Ntile,
	Lag,
	Lead,
	First_Value,
	Last_Value,
	Nth_Value,
}

@(private)
Case_When :: struct {
	cond: ^Expr,
	then: ^Expr,
}

@(private)
Interval_Unit :: enum u8 {
	Year,
	Month,
	Week,
	Day,
	Hour,
	Minute,
	Second,
}

@(private)
Interval_Lit :: struct {
	amount: i64,
	unit:   Interval_Unit,
}

@(private)
Expr_Kind :: enum u8 {
	Literal,
	Interval,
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
	Subquery,
	In_Subquery,
	Exists_Subquery,
}

@(private)
Expr :: struct {
	kind:             Expr_Kind,
	offset:           int,
	literal:          query.Value,   // `.Literal` (frozen scalar or arena-backed borrowed string)
	interval:         Interval_Lit,  // `.Interval` (`INTERVAL '5 days'`, `INTERVAL 5 DAY`)
	lit_num_raw:      string,        // `.Literal` raw decimal text for wide integers past `i64` (parsed via `query.parse_number`)
	param_name:       string,        // `.Param` (`$name` without leading `$`)
	parts:            []Path_Part,   // `.Path` raw parsed path
	table_idx:        int,           // `.Path` resolved table slot (-1 = unqualified/alias, 0 = FROM, 1..N = JOIN)
	is_outer:         bool,          // `.Path` resolved against outer `LATERAL`/correlated scope (`ec.outer_rows[table_idx]`)
	whole_row:        bool,          // `.Path` bare table alias referencing the entire row (`rows[table_idx]`)
	using_mask:       u64,           // `.Path` bit `j+1` set when join `j` coalesces `steps[0]` via `USING`
	steps:            []tape.Step,   // `.Path` resolved path steps inside the target table row
	step_ci:          []bool,        // `.Path` parallel to `steps`: true when the step is an unquoted case-insensitive name
	alias_ref:        int,           // `.Path` SELECT-item index when resolved to a SELECT alias in HAVING/ORDER BY, else -1
	unary_op:         Unary_Op,      // `.Unary`
	binary_op:        Binary_Op,     // `.Binary`
	a, b, c:          ^Expr,         // operands (`.Unary`: a; `.Binary`: a,b; `.Between`: a,b,c; `.Like`: a,b; `.Cast`: a; `.Is_Null`/`.Is_Bool`: a; `.Embed`: optional target expr `a`; `.In_Subquery`: lhs `a`)
	negated:          bool,          // `.Is_Null`, `.Is_Bool`, `.In_List`, `.In_Subquery`, `.Between`, `.Like`
	bool_target:      bool,          // `.Is_Bool` (`IS [NOT] TRUE` vs `IS [NOT] FALSE`)
	case_insensitive: bool,          // `.Like` (`ILIKE`)
	escape:           u8,            // `.Like` escape byte (0 = none)
	list:             []^Expr,       // `.In_List`, `.Call` args
	whens:            []Case_When,   // `.Case`
	cast_type:        Cast_Type,     // `.Cast`
	cast_scale:       i8,            // `.Cast` scale for DECIMAL(p,s) / NUMERIC(p,s) when `cast_has_scale` is true
	cast_has_scale:   bool,          // `.Cast`
	try_cast:         bool,          // `.Cast` (`TRY_CAST` returns NULL on parse failure)
	func_kind:        Func_Kind,     // `.Call`
	is_distinct:      bool,          // `.Call` (`COUNT(DISTINCT x)`, `ARRAY_AGG(DISTINCT x)`, `STRING_AGG(DISTINCT x, ',')`)
	star:             bool,          // `.Call` (`COUNT(*)`)
	agg_idx:          int,           // `.Call` index into `Select_Stmt.aggregates` (-1 if scalar/window)
	filter:           ^Expr,         // `.Call` optional `FILTER (WHERE <expr>)` predicate
	over:             ^Window_Spec,  // `.Call` non-nil when `OVER (...)` is attached
	win_idx:          int,           // `.Call` index into `Select_Stmt.windows` (-1 if not window)
	embed_idx:        int,           // `.Embed`, `.Array_Embed`, `.Exists_Embed` index into `Program.embeds`
	subquery:         ^Select_Stmt,  // `.Subquery`, `.In_Subquery`, `.Exists_Subquery`
}

// Immutable compiled stateless SQL program. Safe to share across concurrent runs.
Program :: struct {
	arena:           mem.Dynamic_Arena,
	allocator:       runtime.Allocator,     // arena allocator
	backing:         runtime.Allocator,     // caller allocator for freeing `Program`, `embeds`, and plans
	stmt:            ^Select_Stmt,
	plan:            query.Plan,            // record-level plan (framed NDJSON, CSV, TSV, single-object rows)
	doc_plan:        query.Plan,            // document-level plan (single JSON/YAML/CBOR array, with Spine_Parallel)
	embeds:          []query.Embed_Program, // compiled embedded `~<lang>(...)` programs owned by `backing`
	referenced_vars: []string,              // distinct `$var` param/table names (slices into arena)
	exec_mode:       Exec_Mode,
	is_select_star:  bool, // true iff `SELECT *` with no joins/transforms
	uses_where:      bool,
	uses_facts:      bool,
	reads_main:      bool, // true iff any table, CTE, subquery, join, or embed reads primary main input
	permissive:      bool, // true iff missing columns evaluate to NULL instead of erroring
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

// True when `prog` reads from the primary main input (`_`/`input`/omitted FROM, including inside CTEs, subqueries, joins, or embeds).
uses_main_input :: proc "contextless" (prog: ^Program) -> bool {
	if prog == nil {
		return false
	}
	return prog.reads_main
}

// Query plan for the given framing: framed streams (`.Lines`, `.Seq`, `.Elements`, `.Members`) use
// row-level `prog.plan`, while unframed single documents (e.g. a JSON array) use `prog.doc_plan`.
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
	return k >= .Count && k <= .Quantile
}

@(private)
is_window_only_func :: #force_inline proc "contextless" (k: Func_Kind) -> bool {
	return k >= .Row_Number && k <= .Nth_Value
}

@(private)
is_window_capable_func :: #force_inline proc "contextless" (k: Func_Kind) -> bool {
	return is_agg_func(k) || is_window_only_func(k)
}

@(private)
compile_depth_limit :: #force_inline proc "contextless" (opts: Compile_Options) -> int {
	return opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
}

@(private)
is_sql_null :: #force_inline proc "contextless" (v: query.Value) -> bool {
	return query.is_null_or_absent(v)
}

// Generic bounded-depth AST predicate walker used across compile-time analyses.
// `pred(node, ctx)` returns `(hit, stop_children)`; returns `on_depth` if `depth > max_depth`.
@(private)
expr_any :: proc(
	e: ^Expr,
	pred: proc(e: ^Expr, ctx: rawptr) -> (hit, stop_children: bool),
	ctx: rawptr,
	max_depth: int,
	on_depth := false,
	depth := 0,
) -> bool {
	if e == nil {
		return false
	}
	if depth > max_depth {
		return on_depth
	}
	hit, stop := pred(e, ctx)
	if hit {
		return true
	}
	if stop {
		return false
	}
	switch e.kind {
	case .Literal, .Interval, .Param, .Path:
		return false
	case .Unary, .Is_Null, .Is_Bool, .Cast, .Embed, .Array_Embed, .Exists_Embed:
		return expr_any(e.a, pred, ctx, max_depth, on_depth, depth + 1)
	case .Binary, .Like:
		return expr_any(e.a, pred, ctx, max_depth, on_depth, depth + 1) ||
			expr_any(e.b, pred, ctx, max_depth, on_depth, depth + 1)
	case .Between:
		return expr_any(e.a, pred, ctx, max_depth, on_depth, depth + 1) ||
			expr_any(e.b, pred, ctx, max_depth, on_depth, depth + 1) ||
			expr_any(e.c, pred, ctx, max_depth, on_depth, depth + 1)
	case .In_List:
		if expr_any(e.a, pred, ctx, max_depth, on_depth, depth + 1) { return true }
		for item in e.list {
			if expr_any(item, pred, ctx, max_depth, on_depth, depth + 1) { return true }
		}
		return false
	case .Case:
		if expr_any(e.a, pred, ctx, max_depth, on_depth, depth + 1) ||
		   expr_any(e.b, pred, ctx, max_depth, on_depth, depth + 1) {
			return true
		}
		for w in e.whens {
			if expr_any(w.cond, pred, ctx, max_depth, on_depth, depth + 1) ||
			   expr_any(w.then, pred, ctx, max_depth, on_depth, depth + 1) {
				return true
			}
		}
		return false
	case .Call:
		for arg in e.list {
			if expr_any(arg, pred, ctx, max_depth, on_depth, depth + 1) { return true }
		}
		if e.filter != nil && expr_any(e.filter, pred, ctx, max_depth, on_depth, depth + 1) { return true }
		if e.over != nil {
			for pe in e.over.partition_by {
				if expr_any(pe, pred, ctx, max_depth, on_depth, depth + 1) { return true }
			}
			for oi in e.over.order_by {
				if expr_any(oi.expr, pred, ctx, max_depth, on_depth, depth + 1) { return true }
			}
			if expr_any(e.over.frame_start.expr, pred, ctx, max_depth, on_depth, depth + 1) { return true }
			if expr_any(e.over.frame_end.expr, pred, ctx, max_depth, on_depth, depth + 1) { return true }
		}
		return false
	case .Subquery, .Exists_Subquery:
		return false
	case .In_Subquery:
		return expr_any(e.a, pred, ctx, max_depth, on_depth, depth + 1)
	}
	return false
}

// Generic bounded-depth walker over `Select_Stmt` and `Table_Ref` trees (including CTEs,
// joins, named windows, PIVOT/UNPIVOT/DESCRIBE/SUMMARIZE, and set branches).
// Returns `true` on first callback hit (or `on_depth` when `depth > max_depth`).
@(private)
Stmt_Walker :: struct {
	ctx:       rawptr,
	max_depth: int,
	on_depth:  bool,
	on_stmt:   proc(s: ^Select_Stmt, depth: int, ctx: rawptr) -> (hit, stop_children: bool),
	on_table:  proc(tbl: ^Table_Ref, s: ^Select_Stmt, is_join: bool, depth: int, ctx: rawptr) -> (hit, stop_children: bool),
	on_expr:   proc(e: ^Expr, s: ^Select_Stmt, depth: int, ctx: rawptr) -> bool,
}

@(private)
table_ref_walk :: proc(w: ^Stmt_Walker, tbl: ^Table_Ref, s: ^Select_Stmt, is_join: bool, depth: int) -> bool {
	if tbl == nil {
		return false
	}
	if depth > w.max_depth {
		return w.on_depth
	}
	if w.on_table != nil {
		hit, stop := w.on_table(tbl, s, is_join, depth, w.ctx)
		if hit { return true }
		if stop { return false }
	}
	switch tbl.source {
	case .Subquery:
		return stmt_walk(w, tbl.subquery, include_branches = true, depth = depth + 1)
	case .Unnest:
		return w.on_expr != nil && w.on_expr(tbl.unnest_expr, s, depth + 1, w.ctx)
	case .Embed:
		return table_ref_walk(w, tbl.embed_src, s, false, depth + 1)
	case .Pivot:
		if tbl.pivot == nil { return false }
		if table_ref_walk(w, tbl.pivot.input, s, false, depth + 1) { return true }
		if w.on_expr != nil {
			if w.on_expr(tbl.pivot.on_expr, s, depth + 1, w.ctx) { return true }
			for ii in tbl.pivot.in_items {
				if w.on_expr(ii.expr, s, depth + 1, w.ctx) { return true }
			}
			for pa in tbl.pivot.aggs {
				if w.on_expr(pa.expr, s, depth + 1, w.ctx) { return true }
			}
			for ge in tbl.pivot.group_by {
				if w.on_expr(ge, s, depth + 1, w.ctx) { return true }
			}
		}
	case .Unpivot:
		return tbl.unpivot != nil && table_ref_walk(w, tbl.unpivot.input, s, false, depth + 1)
	case .Describe, .Summarize:
		return table_ref_walk(w, tbl.meta_src, s, false, depth + 1)
	case .Main, .Aux, .Cte:
	}
	return false
}

@(private)
stmt_walk :: proc(w: ^Stmt_Walker, s: ^Select_Stmt, include_branches := true, skip_where := false, depth := 0) -> bool {
	if s == nil {
		return false
	}
	if depth > w.max_depth {
		return w.on_depth
	}
	if w.on_stmt != nil {
		hit, stop := w.on_stmt(s, depth, w.ctx)
		if hit { return true }
		if stop { return false }
	}
	for cte in s.ctes {
		if stmt_walk(w, cte.query, include_branches = true, depth = depth + 1) { return true }
	}
	if s.has_from && table_ref_walk(w, &s.from, s, false, depth) {
		return true
	}
	for &j in s.joins {
		if table_ref_walk(w, &j.table, s, true, depth) { return true }
		if w.on_expr != nil && w.on_expr(j.on, s, depth + 1, w.ctx) { return true }
	}
	if w.on_expr != nil {
		for item in s.items {
			if item.kind == .Expr && w.on_expr(item.expr, s, depth + 1, w.ctx) { return true }
		}
		if !skip_where && w.on_expr(s.where_expr, s, depth + 1, w.ctx) { return true }
		for ge in s.group_by {
			if w.on_expr(ge, s, depth + 1, w.ctx) { return true }
		}
		if w.on_expr(s.having, s, depth + 1, w.ctx) { return true }
		for oi in s.order_by {
			if oi.ordinal == 0 && w.on_expr(oi.expr, s, depth + 1, w.ctx) { return true }
		}
		for &nw in s.named_windows {
			for pe in nw.spec.partition_by {
				if w.on_expr(pe, s, depth + 1, w.ctx) { return true }
			}
			for oi in nw.spec.order_by {
				if w.on_expr(oi.expr, s, depth + 1, w.ctx) { return true }
			}
			if w.on_expr(nw.spec.frame_start.expr, s, depth + 1, w.ctx) { return true }
			if w.on_expr(nw.spec.frame_end.expr, s, depth + 1, w.ctx) { return true }
		}
	}
	if include_branches {
		for br in s.set_branches {
			if stmt_walk(w, br.stmt, include_branches = true, depth = depth + 1) { return true }
		}
	}
	return false
}

@(private)
items_have_star :: proc "contextless" (items: []Select_Item, any_star := true) -> bool {
	for item in items {
		if item.kind == .Star || (any_star && item.kind != .Expr) {
			return true
		}
	}
	return false
}

@(private)
agg_spec_from_call :: proc "contextless" (fk: Func_Kind, args: []^Expr, star, is_distinct: bool, filter: ^Expr) -> Agg_Spec {
	spec := Agg_Spec{is_distinct = is_distinct, filter = filter}
	#partial switch fk {
	case .Count:
		if star {
			spec.kind = .Count_Star
		} else {
			spec.kind = .Count
			spec.arg = args[0]
		}
	case .Sum:         spec.kind, spec.arg = .Sum, args[0]
	case .Avg:         spec.kind, spec.arg = .Avg, args[0]
	case .Min:         spec.kind, spec.arg = .Min, args[0]
	case .Max:         spec.kind, spec.arg = .Max, args[0]
	case .Array_Agg:   spec.kind, spec.arg = .Array_Agg, args[0]
	case .String_Agg:  spec.kind, spec.arg, spec.delim = .String_Agg, args[0], args[1]
	case .Median:      spec.kind, spec.arg = .Median, args[0]
	case .Stddev_Samp: spec.kind, spec.arg = .Stddev_Samp, args[0]
	case .Stddev_Pop:  spec.kind, spec.arg = .Stddev_Pop, args[0]
	case .Var_Samp:    spec.kind, spec.arg = .Var_Samp, args[0]
	case .Var_Pop:     spec.kind, spec.arg = .Var_Pop, args[0]
	case .Quantile:    spec.kind, spec.arg, spec.delim = .Quantile, args[0], args[1]
	}
	return spec
}
