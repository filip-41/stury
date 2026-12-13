// Compiles SQL `CREATE TABLE` DDL into a `stury:lib/schema/rules.Description`, keeping table metadata
// (primary key, unique column groups, foreign keys, uncompiled cross-column checks).
package ddl

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/schema/rules"

Compile_Options :: struct {
	table_name:       string,
	as_array:         bool,
	strict_columns:   Maybe(bool),
	default_optional: Maybe(bool),
	assert_format:    Maybe(bool),
	// When nil, defaults to true if `meta == nil` (refusing uncompiled CHECKs rather than dropping them silently)
	// and false if `meta != nil` (reporting them in `meta.uncompiled_checks`).
	strict_checks:    Maybe(bool),
}

// Table facts for the selected table, cloned from the description's
// `rules.Sql_Table_Ext`, the one derivation of the key facts: in both
// shapes `primary_key` is carried separately and `unique_columns` lists
// only the non-primary UNIQUE groups (canonical column-name spellings;
// groups naming an unknown column are dropped). An empty foreign-key
// `ref_columns` is resolved against the referenced table's primary key
// when that table is declared in the same DDL file; it stays empty when
// the referenced table (or its key) is not in the file, and foreign-key
// checking then skips that key.
Table_Meta :: struct {
	schema_name:       string,
	table_name:        string,
	primary_key:       []string,
	unique_columns:    [][]string,
	foreign_keys:      []Foreign_Key,
	uncompiled_checks: int,
	table_count:       int,
	arena:             mem.Dynamic_Arena, // holds the strings and lists above
}

// Compiles the table `opts.table_name` names, or the first, into the description of its rows. With `meta`, it also
// gives the table's keys and foreign keys, which `table_meta_destroy` frees.
@(require_results)
compile_description :: proc(
	src: []u8,
	opts := Compile_Options{},
	allocator := context.allocator,
	meta: ^Table_Meta = nil,
) -> (
	desc: rules.Description,
	err: Error,
) {
	parsed: Parsed
	perr := parse_ddl(&parsed, src, allocator)
	if perr.kind != .None {
		return {}, perr
	}
	defer parsed_destroy(&parsed)

	tbl, terr := select_table(&parsed, opts.table_name, allocator)
	if terr.kind != .None {
		return {}, terr
	}
	if meta == nil {
		return compile_table_description(&parsed, tbl, opts, nil, {}, allocator)
	}
	meta^ = {}
	mem.dynamic_arena_init(&meta.arena, allocator, allocator)
	desc, err = compile_table_description(&parsed, tbl, opts, meta, mem.dynamic_arena_allocator(&meta.arena), allocator)
	if err.kind != .None {
		table_meta_destroy(meta)
	}
	return
}

table_meta_destroy :: proc(m: ^Table_Meta) {
	if m == nil { return }
	mem.dynamic_arena_destroy(&m.arena)
	m^ = {}
}

@(private = "file")
select_table :: proc(parsed: ^Parsed, want: string, err_alloc: runtime.Allocator) -> (^Table_Def, Error) {
	if len(parsed.tables) == 0 {
		return nil, make_error(.No_Table, "no CREATE TABLE statement found in SQL DDL", err_alloc)
	}
	if want == "" {
		return &parsed.tables[0], {}
	}
	dot := strings.index_byte(want, '.')
	want_schema := want[:dot] if dot >= 0 else ""
	want_name := want[dot + 1:] if dot >= 0 else want
	for &t in parsed.tables {
		if ascii_eq_fold(t.name, want_name) && (want_schema == "" || ascii_eq_fold(t.schema_name, want_schema)) {
			return &t, {}
		}
	}
	return nil, make_error(.No_Table, "requested table not found in SQL DDL", err_alloc, table = want)
}

@(private)
Compiler :: struct {
	parsed:           ^Parsed,
	tbl:              ^Table_Def,
	d:                ^rules.Description,
	opts:             Compile_Options,
	strict_columns:   bool,
	default_optional: bool,
	assert_format:    bool,
	strict_checks:    bool,
	col_not_null:     []bool,
	col_non_null_k:   []rules.Kinds,
	allocator:        runtime.Allocator,
	scratch:          runtime.Allocator,
	work:             [dynamic]Expr_Index,
	col_conjuncts:    [dynamic]Expr_Index,
	single_stack:     [dynamic]Expr_Index,
	eval_stack:       [dynamic]Eval_Frame,
	eval_results:     [dynamic]Eval_Result,
	uncompiled:       int,
	err:              Error,
	oom:              bool,
}

@(private)
c_failed :: proc "contextless" (c: ^Compiler) -> bool {
	return c.oom || c.err.kind != .None
}

@(private)
c_push :: proc(c: ^Compiler, arr: ^[dynamic]$T, vals: ..T) -> bool {
	if _, err := append(arr, ..vals); err != nil {
		c.oom = true
		return false
	}
	return true
}

@(private)
c_keep :: proc(c: ^Compiler, s: string) -> string {
	if c.oom || s == "" {
		return ""
	}
	cp, err := strings.clone(s, c.allocator)
	if err != nil || len(cp) != len(s) {
		delete(cp, c.allocator)
		c.oom = true
		return ""
	}
	if !c_push(c, &c.d.texts, cp) {
		delete(cp, c.allocator)
		return ""
	}
	return cp
}

@(private)
destroy_node_slices :: proc(n: ^rules.Node, a: runtime.Allocator) {
	delete(n.any_of, a)
	delete(n.enum_of, a)
	delete(n.all_of, a)
	n.any_of, n.enum_of, n.all_of = nil, nil, nil
}

@(private)
c_add_node :: proc(c: ^Compiler, n: rules.Node) -> rules.Node_Index {
	n := n
	if c.oom || !c_push(c, &c.d.nodes, n) {
		destroy_node_slices(&n, c.allocator)
		return rules.NONE
	}
	return rules.Node_Index(len(c.d.nodes) - 1)
}

@(private)
c_scalar :: proc(c: ^Compiler, n: rules.Node) -> rules.Node_Index {
	n := n
	n.array = -1
	n.object = -1
	return c_add_node(c, n)
}

@(private)
c_not :: proc(c: ^Compiler, inner: rules.Node_Index, kinds: rules.Kinds = rules.EVERY_KIND) -> rules.Node_Index {
	return c_scalar(c, rules.Node{kinds = kinds, not = inner})
}

@(private)
c_maybe_not :: proc(c: ^Compiler, inner: rules.Node_Index, negated: bool) -> (rules.Node_Index, bool, Null_Eval) {
	if c.oom || !negated {
		return inner, !c.oom, .Unknown
	}
	return c_not(c, inner), !c.oom, .Unknown
}

@(private)
c_add_object :: proc(c: ^Compiler, o: rules.Object) -> i32 {
	if c.oom || !c_push(c, &c.d.objects, o) {
		delete(o.members, c.allocator)
		delete(o.patterns, c.allocator)
		for x in o.dependents {
			delete(x.required, c.allocator)
		}
		delete(o.dependents, c.allocator)
		return -1
	}
	return i32(len(c.d.objects) - 1)
}

@(private)
c_add_array :: proc(c: ^Compiler, a: rules.Array) -> i32 {
	if c.oom || !c_push(c, &c.d.arrays, a) {
		delete(a.prefix, c.allocator)
		for k in a.keys {
			delete(k.members, c.allocator)
		}
		delete(a.keys, c.allocator)
		return -1
	}
	return i32(len(c.d.arrays) - 1)
}

@(private)
c_find_col :: proc(c: ^Compiler, name: string) -> int {
	return column_index(c.tbl, name)
}

@(private)
flatten_and :: proc(c: ^Compiler, root: Expr_Index, work, out: ^[dynamic]Expr_Index) {
	clear(work)
	clear(out)
	_ = c_push(c, work, root)
	for len(work) > 0 && !c.oom {
		idx := pop(work)
		if idx == NO_EXPR {
			continue
		}
		e := c.parsed.exprs[idx]
		if e.kind == .And {
			_ = c_push(c, work, e.rhs, e.lhs)
		} else {
			_ = c_push(c, out, idx)
		}
	}
}

@(private = "file")
oom_error :: proc(a: runtime.Allocator) -> Error {
	return make_error(.No_Memory, "out of memory", a)
}

@(private = "file")
c_final_error :: proc(c: ^Compiler) -> Error {
	if c.err.kind != .None {
		return c.err
	}
	return oom_error(c.allocator)
}

@(private = "file")
compile_table_description :: proc(
	parsed: ^Parsed,
	tbl: ^Table_Def,
	opts: Compile_Options,
	meta: ^Table_Meta,
	meta_alloc: runtime.Allocator,
	allocator: runtime.Allocator,
) -> (rules.Description, Error) {
	d := rules.Description {
		allocator = allocator,
		root      = rules.NONE,
	}
	d.nodes.allocator = allocator
	d.arrays.allocator = allocator
	d.objects.allocator = allocator
	d.texts.allocator = allocator
	d.anchors.allocator = allocator
	d.roots.allocator = allocator
	d.bases.allocator = allocator
	d.owned_values.allocator = allocator

	ok := false
	members: []rules.Member
	members_owned := false
	defer if !ok {
		if members_owned {
			delete(members, allocator)
		}
		rules.description_destroy(&d)
	}

	nm, nm_err := make(map[rules.Node_Index]string, 4, allocator)
	if nm_err != nil {
		return {}, oom_error(allocator)
	}
	d.names = nm
	// A column takes a node and its name a text, and the row and the array of rows a node each.
	if reserve(&d.nodes, len(tbl.columns) + 2) != nil || reserve(&d.texts, len(tbl.columns)) != nil {
		return {}, oom_error(allocator)
	}

	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	ncols := len(tbl.columns)
	col_nn, e1 := make([]bool, ncols, scratch)
	col_kinds, e2 := make([]rules.Kinds, ncols, scratch)
	col_extras, e3 := make([][dynamic]rules.Node_Index, ncols, scratch)
	col_node_ids, e4 := make([]rules.Node_Index, ncols, scratch)
	mem_err: runtime.Allocator_Error
	members, mem_err = make([]rules.Member, ncols, allocator)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || mem_err != nil ||
		len(col_nn) < ncols || len(col_kinds) < ncols || len(col_extras) < ncols || len(col_node_ids) < ncols || len(members) < ncols {
		delete(members, allocator)
		return {}, oom_error(allocator)
	}
	members_owned = true
	for i in 0 ..< ncols {
		col_extras[i].allocator = scratch
	}

	c := Compiler {
		parsed           = parsed,
		tbl              = tbl,
		d                = &d,
		opts             = opts,
		strict_columns   = opts.strict_columns.? or_else true,
		default_optional = opts.default_optional.? or_else true,
		assert_format    = opts.assert_format.? or_else true,
		strict_checks    = opts.strict_checks.? or_else (meta == nil),
		col_not_null     = col_nn,
		col_non_null_k   = col_kinds,
		allocator        = allocator,
		scratch          = scratch,
		work             = make([dynamic]Expr_Index, scratch),
		col_conjuncts    = make([dynamic]Expr_Index, scratch),
		single_stack     = make([dynamic]Expr_Index, scratch),
		eval_stack       = make([dynamic]Eval_Frame, scratch),
		eval_results     = make([dynamic]Eval_Result, scratch),
	}

	for col, i in tbl.columns {
		c.col_not_null[i] = col.not_null || col.primary_key
	}
	for pk_col in tbl.primary_key {
		if idx := c_find_col(&c, pk_col); idx >= 0 {
			c.col_not_null[idx] = true
		}
	}

	row_sql_checks := make([dynamic]rules.Sql_Check, scratch)
	for &col, i in tbl.columns {
		node_idx := build_column_node(&c, i, &col)
		if c_failed(&c) {
			return {}, c_final_error(&c)
		}
		col_node_ids[i] = node_idx
		c.col_non_null_k[i] = d.nodes[node_idx].kinds - {.Null}

		for chk in col.checks {
			apply_column_check(&c, i, node_idx, chk, &col_extras[i], &row_sql_checks)
			if c_failed(&c) {
				return {}, c_final_error(&c)
			}
		}

		members[i] = {name = c_keep(&c, col.name), node = node_idx}
		if c.oom {
			return {}, oom_error(allocator)
		}
	}

	row_all_of := make([dynamic]rules.Node_Index, scratch)
	tbl_conjuncts := make([dynamic]Expr_Index, scratch)
	for chk in tbl.checks {
		flatten_and(&c, chk, &c.work, &tbl_conjuncts)
		for conj in tbl_conjuncts {
			if c_failed(&c) {
				break
			}
			if target_col, is_single := check_single_column(&c, conj); is_single {
				apply_column_check(&c, target_col, col_node_ids[target_col], conj, &col_extras[target_col], &row_sql_checks)
			} else if sql_chk, is_cross := try_compile_cross_col_check(&c, conj); is_cross {
				_ = c_push(&c, &row_sql_checks, sql_chk)
			} else if obj_chk, compiled, _ := compile_bool_expr(&c, conj, -1, {}); compiled && obj_chk != rules.NONE {
				_ = c_push(&c, &row_all_of, obj_chk)
			}
		}
		if c_failed(&c) {
			return {}, c_final_error(&c)
		}
	}

	// A table check may make a column not null, so `required` waits for every check.
	for &m, i in members {
		m.required = c.col_not_null[i] && !(c.default_optional && tbl.columns[i].has_default)
	}
	for i in 0 ..< ncols {
		if len(col_extras[i]) == 0 {
			continue
		}
		n := &d.nodes[col_node_ids[i]]
		if len(col_extras[i]) == 1 && can_inline_single_all_of(n, &d.nodes[col_extras[i][0]]) {
			inline_into(n, &d.nodes[col_extras[i][0]], allocator, &c.oom)
		} else if sl, serr := slice.clone(col_extras[i][:], allocator); serr != nil || len(sl) < len(col_extras[i]) {
			delete(sl, allocator)
			c.oom = true
		} else {
			n.all_of = sl
		}
		if c.oom {
			return {}, oom_error(allocator)
		}
	}

	add_node := c_scalar(&c, rules.Node{kinds = {}}) if c.strict_columns else rules.NONE
	members_owned = false
	obj_idx := c_add_object(&c, rules.Object{members = members, additional = add_node, keys = rules.NONE})
	if c_failed(&c) {
		return {}, c_final_error(&c)
	}

	row_node := rules.Node{kinds = {.Object}, array = -1, object = obj_idx, title = c_keep(&c, tbl.name)}
	if len(row_all_of) > 0 {
		if sl, serr := slice.clone(row_all_of[:], allocator); serr != nil || len(sl) < len(row_all_of) {
			delete(sl, allocator)
			c.oom = true
		} else {
			row_node.all_of = sl
		}
	}
	row_idx := c_add_node(&c, row_node)
	epk: []string
	euniq: [][]string
	if !c.oom {
		if _, merr := map_insert(&d.names, row_idx, row_node.title); merr != nil {
			c.oom = true
		}
		checks_out: []rules.Sql_Check
		if !c.oom && len(row_sql_checks) > 0 {
			if cs, cerr := slice.clone(row_sql_checks[:], allocator); cerr != nil || len(cs) < len(row_sql_checks) {
				delete(cs, allocator)
				c.oom = true
			} else {
				checks_out = cs
			}
		}
		efks: []rules.Sql_Foreign_Key
		epk, euniq, efks = ext_keys_and_fks(&c, members)
		d.ext = rules.Sql_Table_Ext{
			schema_name    = c_keep(&c, tbl.schema_name),
			table_name     = row_node.title,
			checks         = checks_out,
			primary_key    = epk,
			unique_columns = euniq,
			foreign_keys   = efks,
		}
	}
	if c_failed(&c) {
		return {}, c_final_error(&c)
	}

	if opts.as_array {
		keys_slice := build_array_keys(&c, epk, euniq)
		if c.oom {
			return {}, oom_error(allocator)
		}
		arr_idx := c_add_array(&c, rules.Array{items = row_idx, keys = keys_slice})
		d.root = c_add_node(&c, rules.Node{kinds = {.Array}, array = arr_idx, object = -1})
		if c.oom {
			return {}, oom_error(allocator)
		}
	} else {
		d.root = row_idx
	}

	if meta != nil && !populate_meta(&c, meta, meta_alloc) {
		return {}, oom_error(allocator)
	}

	ok = true
	return d, {}
}

@(private = "file")
build_array_keys :: proc(c: ^Compiler, pk: []string, uniq: [][]string) -> []rules.Key_Constraint {
	n := (1 if len(pk) > 0 else 0) + len(uniq)
	if n == 0 { return nil }
	out, err := make([]rules.Key_Constraint, n, c.allocator)
	if err != nil || len(out) < n {
		delete(out, c.allocator)
		c.oom = true
		return nil
	}
	at := 0
	clone_group :: proc(c: ^Compiler, out: []rules.Key_Constraint, at: ^int, cols: []string, primary: bool) -> bool {
		cl, cerr := slice.clone(cols, c.allocator)
		if cerr != nil || len(cl) < len(cols) {
			delete(cl, c.allocator)
			c.oom = true
			return false
		}
		out[at^] = {members = cl, primary = primary}
		at^ += 1
		return true
	}
	if len(pk) > 0 && !clone_group(c, out, &at, pk, true) {
		delete(out, c.allocator)
		return nil
	}
	for g in uniq {
		if !clone_group(c, out, &at, g, false) {
			for k in out[:at] { delete(k.members, c.allocator) }
			delete(out, c.allocator)
			return nil
		}
	}
	return out
}

@(private)
expr_matches_col :: proc "contextless" (c: ^Compiler, e: Expr, col_name: string) -> bool {
	return (e.table_qual == "" || ascii_eq_fold(e.table_qual, c.tbl.name)) && ascii_eq_fold(e.ident, col_name)
}
