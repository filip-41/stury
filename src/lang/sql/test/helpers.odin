package sql_tests

import "base:runtime"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import sql_pkg "stury:lang/sql"

@(private)
Collected :: struct {
	h:     ^query.Heap,
	rows:  [dynamic]string,
	alloc: runtime.Allocator,
}

@(private)
destroy_collected :: proc(c: ^Collected) {
	for s in c.rows {
		delete(s, c.alloc)
	}
	delete(c.rows)
}

@(private)
collect_cb :: proc(data: rawptr, v: query.Value) -> bool {
	c := (^Collected)(data)
	defer query.release(c.h, v)
	buf := make([dynamic]u8, 0, 32, c.alloc)
	_ = query.write_json(c.h, &buf, v, {})
	append(&c.rows, string(buf[:]))
	return true
}

@(private)
eval_sql :: proc(
	prog: ^sql_pkg.Program,
	h: ^query.Heap,
	root: query.Value,
	emit: query.Emit_Proc,
	data: rawptr,
	aux: []sql_pkg.Aux_Table = nil,
	opts := sql_pkg.Eval_Options{},
) -> query.Run_End {
	run: sql_pkg.Run
	if init_end := sql_pkg.run_init(&run, prog, h, aux, opts); init_end != .Done {
		sql_pkg.run_destroy(&run)
		return init_end
	}
	defer sql_pkg.run_destroy(&run)
	if feed_end := sql_pkg.run_doc(&run, root, is_framed_row = false, emit = emit, data = data); feed_end != .Done {
		if feed_end == .Stopped && run.limit_reached {
			return .Done
		}
		return feed_end
	}
	fin_end := sql_pkg.run_finish(&run, emit, data)
	if fin_end == .Stopped && run.limit_reached {
		return .Done
	}
	return fin_end
}

@(private)
Sql_Case :: struct {
	sql:          string,
	doc:          string,
	want:         []string,
	copts:        sql_pkg.Compile_Options,
	aux_names:    []string,
	aux_jsons:    []string,
	params_names: []string,
	params_jsons: []string,
	is_framed:    bool,
	permissive:   bool,
	uri_aux:      bool,
	budget:       tape.Budget,
	cancel:       ^u32,
	want_end:     query.Run_End,
	want_err_msg: string,
}

@(private)
eval_sql_case :: proc(t: ^testing.T, c: Sql_Case, loc := #caller_location) {
	copts := c.copts
	if copts.aux_names == nil && len(c.aux_names) > 0 && !c.uri_aux {
		copts.aux_names = c.aux_names
	}
	if c.permissive {
		copts.permissive = true
	}

	prog, cerr := sql_pkg.compile(c.sql, copts)
	defer query.destroy_compile_error(&cerr)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None, loc = loc)
	if cerr.kind != .None {
		return
	}
	defer sql_pkg.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator, c.budget.memory, int(c.budget.depth))
	defer {
		if c.want_end != .Done {
			query.clear_error(&h)
		}
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}

	aux_tables := make([]sql_pkg.Aux_Table, len(c.aux_names))
	defer {
		for at in aux_tables {
			if at.name != "" {
				query.release(&h, at.value)
			}
		}
		delete(aux_tables)
	}
	for aname, i in c.aux_names {
		adoc, aerr := json.build(transmute([]u8)c.aux_jsons[i], .Json)
		testing.expect(t, aerr == nil, loc = loc)
		if aerr != nil {
			return
		}
		aval, ast := query.document_value(&h, adoc, true)
		testing.expect_value(t, ast, query.Status.Ok, loc = loc)
		aux_tables[i] = {name = aname, value = aval}
	}

	params := make([]query.Embed_Var, len(c.params_names))
	defer {
		for pv in params {
			query.release(&h, pv.value)
		}
		delete(params)
	}
	for pname, i in c.params_names {
		pdoc, perr := json.build(transmute([]u8)c.params_jsons[i], .Json)
		testing.expect(t, perr == nil, loc = loc)
		if perr != nil {
			return
		}
		pval, pst := query.document_value(&h, pdoc, true)
		testing.expect_value(t, pst, query.Status.Ok, loc = loc)
		params[i] = {name = pname, value = pval}
	}

	root := query.NULL
	has_root := false
	if c.doc != "" {
		doc, derr := json.build(transmute([]u8)c.doc, .Json)
		testing.expect(t, derr == nil, loc = loc)
		if derr != nil {
			return
		}
		rst: query.Status
		root, rst = query.document_value(&h, doc, true)
		testing.expect_value(t, rst, query.Status.Ok, loc = loc)
		has_root = true
	}
	defer if has_root {
		query.release(&h, root)
	}

	col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
	defer destroy_collected(&col)

	run: sql_pkg.Run
	opts := sql_pkg.Eval_Options{budget = c.budget, cancel = c.cancel, params = params}
	end := sql_pkg.run_init(&run, prog, &h, aux_tables, opts)
	defer sql_pkg.run_destroy(&run)
	if end == .Done {
		end = sql_pkg.run_doc(&run, root, is_framed_row = c.is_framed, emit = collect_cb, data = &col)
		if end == .Done || (end == .Stopped && run.limit_reached) {
			end = sql_pkg.run_finish(&run, collect_cb, &col)
		}
	}
	testing.expect_value(t, end, c.want_end, loc = loc)
	if c.want_err_msg != "" {
		testing.expect_value(t, sql_pkg.run_error_message(&run), c.want_err_msg, loc = loc)
	}
	if c.want_end != .Done {
		return
	}
	testing.expect_value(t, len(col.rows), len(c.want), loc = loc)
	for i in 0 ..< min(len(col.rows), len(c.want)) {
		testing.expect_value(t, col.rows[i], c.want[i], loc = loc)
	}
}

@(private)
expect_sql_cases :: proc(
	t: ^testing.T,
	cases: []Sql_Case,
	default_doc := "",
	default_aux_names: []string = nil,
	default_aux_jsons: []string = nil,
	default_copts: sql_pkg.Compile_Options = {},
	loc := #caller_location,
) {
	for raw in cases {
		c := raw
		if c.doc == "" && default_doc != "" {
			c.doc = default_doc
		}
		if len(c.aux_names) == 0 && len(default_aux_names) > 0 {
			c.aux_names = default_aux_names
			c.aux_jsons = default_aux_jsons
		}
		if c.copts.embed == nil {
			c.copts.embed = default_copts.embed
		}
		if len(c.copts.aux_names) == 0 {
			c.copts.aux_names = default_copts.aux_names
		}
		if len(c.copts.visible_vars) == 0 {
			c.copts.visible_vars = default_copts.visible_vars
		}
		if !c.copts.permissive {
			c.copts.permissive = default_copts.permissive
		}
		eval_sql_case(t, c, loc = loc)
	}
}

@(private)
expect_sql_compile_err :: proc(
	t: ^testing.T,
	queries: []string,
	want_kind: query.Compile_Error_Kind = .Semantic,
	copts: sql_pkg.Compile_Options = {},
	want_msg := "",
	any_error := false,
	loc := #caller_location,
) {
	for q in queries {
		p, cerr := sql_pkg.compile(q, copts)
		defer query.destroy_compile_error(&cerr)
		defer sql_pkg.destroy_program(p)
		if any_error {
			testing.expect(t, cerr.kind != .None, q, loc = loc)
		} else {
			testing.expectf(t, cerr.kind == want_kind, "query %q: expected %v, got %v", q, want_kind, cerr.kind, loc = loc)
		}
		if want_msg != "" {
			testing.expect_value(t, cerr.message, want_msg, loc = loc)
		}
	}
}
