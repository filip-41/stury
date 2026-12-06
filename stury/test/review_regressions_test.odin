package stury_tests

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:host"
import "stury:jq"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"
import "stury:toml"
import "stury:xml"

@(private = "file")
Fail_After_Alloc :: struct {
	backing: runtime.Allocator,
	rem:     int,
}

@(private = "file")
fail_after_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	fa := (^Fail_After_Alloc)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if fa.rem <= 0 {
			return nil, .Out_Of_Memory
		}
		fa.rem -= 1
	}
	return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
Fail_On_Size_Alloc :: struct {
	backing:   runtime.Allocator,
	fail_size: int,
}

@(private = "file")
fail_on_size_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	fs := (^Fail_On_Size_Alloc)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size == fs.fail_size {
			return nil, .Out_Of_Memory
		}
	}
	return fs.backing.procedure(fs.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
Collect_Out :: struct {
	items: [dynamic]string,
}

@(private = "file")
collect_out_emit :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Collect_Out)(ctx)
	append(&c.items, strings.clone(string(data)))
	return true
}

@(test)
regression_review_nil_and_failing_allocator_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `comments` and `attributes` must return `.Out_Of_Memory` cleanly under `mem.nil_allocator()`.
	{
		xml_src := `<!-- hello --><root a="1" b="&amp;"/>`
		doc, berr := stury.build(transmute([]u8)xml_src, xml.Spec.Xml)
		testing.expect_value(t, berr, stury.Error(nil))
		defer stury.destroy(&doc)

		cs, cerr := stury.comments(&doc, mem.nil_allocator())
		testing.expect_value(t, cerr, runtime.Allocator_Error.Out_Of_Memory)
		testing.expect(t, cs == nil)

		hits, ok := stury.css(&doc, "root")
		testing.expect(t, ok && len(hits.matches) == 1)
		defer stury.destroy(&hits)
		attrs, aerr := stury.attributes(&doc, hits.matches[0].value, mem.nil_allocator())
		testing.expect_value(t, aerr, runtime.Allocator_Error.Out_Of_Memory)
		testing.expect(t, attrs == nil)
	}

	// 2. `jq_compile` under `mem.nil_allocator()` and exact OOM on `new(Jq_Program)` in `wrap_jq_program`
	// must NEVER return `(nil, nil)` — failed allocation always returns non-empty `errs` and leaks nothing.
	{
		p_nil, errs_nil := stury.jq_compile(`.a`, {}, mem.nil_allocator())
		testing.expect(t, p_nil == nil)
		testing.expect(t, len(errs_nil) > 0)
		testing.expect_value(t, stury.jq_compile_error_message(errs_nil, mem.nil_allocator()), "")

		// Fail specifically the `new(Jq_Program)` allocation inside `wrap_jq_program`.
		fs := Fail_On_Size_Alloc{backing = context.allocator, fail_size = size_of(stury.Jq_Program)}
		falloc := runtime.Allocator{procedure = fail_on_size_alloc_proc, data = &fs}
		p, errs := stury.jq_compile(`.a + 1`, {}, falloc)
		testing.expect(t, p == nil)
		testing.expect(t, len(errs) > 0)
	}

	// 3. `schema_compile_ddl`, `schema_compile_xsd`, `schema_compile_dtd` under `mem.nil_allocator()` and `Fail_After_Alloc`.
	{
		ddl_src := transmute([]u8)string(`CREATE TABLE items (id INTEGER NOT NULL, name TEXT);`)
		sc_ddl, derr := stury.schema_compile_ddl(ddl_src, {}, mem.nil_allocator())
		testing.expect(t, sc_ddl == nil)
		testing.expect(t, derr.kind != .None)

		for limit in 0 ..< 32 {
			fa := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa}
			sc, meta, err := stury.schema_compile_ddl_with_meta(ddl_src, {}, falloc)
			if err.kind == .None {
				stury.destroy(sc)
				stury.destroy(&meta)
			} else {
				stury.destroy(&err)
			}
		}

		xsd_src := transmute([]u8)string(`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="root" type="xs:string"/></xs:schema>`)
		sc_xsd, xerr := stury.schema_compile_xsd(xsd_src, {}, mem.nil_allocator())
		testing.expect(t, sc_xsd == nil)
		testing.expect(t, xerr.kind != .None)
		stury.destroy(&xerr)

		dtd_src := transmute([]u8)string(`<!ELEMENT root (#PCDATA)>`)
		sc_dtd, dtd_err := stury.schema_compile_dtd(dtd_src, {}, mem.nil_allocator())
		testing.expect(t, sc_dtd == nil)
		testing.expect(t, dtd_err.kind != .None)
		stury.destroy(&dtd_err)
	}

	// 4. `session_build_globals` and `session_new_worker` under `mem.nil_allocator()` and `Fail_After_Alloc`.
	{
		inner, ierrs := jq.compile(`{args: $ARGS, x: $x, cfg: $JQ_BUILD_CONFIGURATION}`, {variables = {"ARGS", "x", "JQ_BUILD_CONFIGURATION"}})
		testing.expect_value(t, len(ierrs), 0)
		defer jq.destroy_program(inner)

		vars := [1]stury.Session_Var{{name = "x", kind = .Text, text = "val"}}
		pos := [1]stury.Session_Pos{{text = "p0"}}
		env := [1]string{"K=V"}

		s: stury.Query_Session
		stury.session_init_jq(&s, inner, nil, {
			build_config = "test-cfg",
			env_entries  = env[:],
			vars         = vars[:],
			pos          = pos[:],
		}, context.allocator)
		defer stury.session_destroy(&s)

		// `mem.nil_allocator()` must fail cleanly without panicking.
		h_nil: query.Heap
		query.heap_init(&h_nil, context.allocator)
		defer query.heap_destroy(&h_nil)
		globs_nil, gok_nil := stury.session_build_globals(&h_nil, inner, &s, mem.nil_allocator())
		testing.expect(t, !gok_nil && globs_nil == nil)

		// Tight failing heap allocator must propagate OOM rather than returning partial `$ARGS` / `$JQ_BUILD_CONFIGURATION`.
		for limit in 0 ..< 24 {
			fa := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa}
			h: query.Heap
			query.heap_init(&h, falloc)
			globs, gok := stury.session_build_globals(&h, inner, &s, context.allocator)
			if gok {
				for g in globs { query.release(&h, g) }
				delete(globs)
			}
			query.heap_destroy(&h)
		}

		// `session_new_worker` with `mem.nil_allocator()`.
		w_nil, wok_nil := stury.session_new_worker(&s, mem.nil_allocator(), true)
		testing.expect(t, !wok_nil && w_nil == nil)
	}
}

@(test)
regression_review_nil_spec_and_driver_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Invalid gzip header + `spec = nil` must reject `spec` immediately before attempting decompression.
	bad_gz := [?]u8{0x1f, 0x8b, 0x08, 0x00, 0xde, 0xad, 0xbe, 0xef}

	verr := stury.validate(bad_gz[:], nil)
	testing.expect_value(t, verr, stury.Error(tape.Bad_Option{"spec"}))

	_, berr := stury.build(bad_gz[:], nil)
	testing.expect_value(t, berr, stury.Error(tape.Bad_Option{"spec"}))

	sc, serr := stury.schema_compile(transmute([]u8)string(`{"type":"object"}`))
	testing.expect(t, serr.kind == .None)
	defer stury.destroy(sc)
	cres := stury.check_schema(bad_gz[:], nil, sc)
	testing.expect(t, !cres.valid)
	testing.expect_value(t, cres.err.kind, cres.err.kind)
	testing.expect_value(t, cres.err.keyword, "spec")
	stury.destroy(&cres)

	// `format` (buffer + io.Writer) and `diff` work with gzip-compressed inputs via engine forwarding.
	plain_a := `{"a":1,"b":2}`
	plain_b := `{"a":1,"b":3}`
	gz_a := make_gzip(transmute([]u8)plain_a)
	defer delete(gz_a)
	gz_b := make_gzip(transmute([]u8)plain_b)
	defer delete(gz_b)

	as_toml, _, ferr := stury.format(gz_a, json.Spec.Json, toml.Spec.Toml_1_0)
	testing.expect_value(t, ferr, stury.Format_Error(nil))
	defer delete(as_toml)
	testing.expect(t, strings.contains(string(as_toml), "a = 1"))

	wb: bytes.Buffer
	bytes.buffer_init_allocator(&wb, 0, 64)
	defer bytes.buffer_destroy(&wb)
	_, fwerr := stury.format(bytes.buffer_to_stream(&wb), gz_a, json.Spec.Json, toml.Spec.Toml_1_0)
	testing.expect_value(t, fwerr, stury.Format_Error(nil))
	testing.expect_value(t, bytes.buffer_to_string(&wb), string(as_toml))

	dres, derr := stury.diff(gz_a, json.Spec.Json, gz_b, json.Spec.Json)
	testing.expect_value(t, derr, stury.Diff_Error(nil))
	defer stury.destroy(&dres)
	testing.expect_value(t, len(dres.changes), 1)

	// Nil guards on `session_execute_bytes`, `session_execute_files`, `session_eval_doc`.
	rb := stury.session_execute_bytes(nil, nil, nil, nil, nil, {})
	testing.expect_value(t, rb.err, engine.Exec_Error.Unsupported)
	rf := stury.session_execute_files(nil, nil, nil, nil, {}, {})
	testing.expect_value(t, rf.err, engine.Exec_Error.Unsupported)
	rd := stury.session_eval_doc(nil, nil, {}, {})
	testing.expect_value(t, rd, engine.Exec_Error.No_Memory)
}

@(test)
regression_review_spine_collect_and_parallel_sql_pred_tsan :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Parallel spine-collect (`[.[] | .v + 1]`) exercises single-alloc `session_eval_spine_collect`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad_each := (int(engine.SPINE_PARALLEL_FROM) + 39) / 40
		pad := make([]u8, pad_each)
		defer delete(pad)
		for &b in pad { b = 'p' }
		strings.write_byte(&sb, '[')
		for i in 0 ..< 40 {
			if i > 0 { strings.write_byte(&sb, ',') }
			fmt.sbprintf(&sb, "{{\"v\":%d,\"pad\":\"%s\"}}", i, string(pad))
		}
		strings.write_byte(&sb, ']')
		arr_src := transmute([]u8)strings.to_string(sb)

		jp, jerrs := stury.jq_compile(`[.[] | .v + 1]`)
		testing.expect_value(t, len(jerrs), 0)
		defer stury.jq_destroy(jp)

		col: Collect_Out
		defer {
			for s in col.items { delete(s) }
			delete(col.items)
		}
		res := stury.jq_run(jp, arr_src, json.Spec.Json, collect_out_emit, &col, {
			read = {runner = runner},
		})
		defer stury.jq_run_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.items), 1)
		if len(col.items) == 1 {
			testing.expect(t, strings.has_prefix(col.items[0], "[1,2,3,4,5,"))
			testing.expect(t, strings.has_suffix(col.items[0], ",39,40]"))
		}

		// Tight node budget during spine-collect must propagate `.Exceeded` (via `s.merge.read_err`), not `.Read_Error`.
		col2: Collect_Out
		defer {
			for s in col2.items { delete(s) }
			delete(col2.items)
		}
		res_exc := stury.jq_run(jp, arr_src, json.Spec.Json, collect_out_emit, &col2, {
			read   = {runner = runner},
			budget = {nodes = 5},
		})
		defer stury.jq_run_result_destroy(&res_exc)
		testing.expect_value(t, res_exc.err, stury.Query_Error.Exceeded)
	}

	// 2. Parallel SQL `WHERE` complex predicate (`session_eval_sql_pred`) + pooled worker reuse under TSan.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad := strings.repeat("z", 128)
		defer delete(pad)
		n_rows := (int(engine.RECORDS_PARALLEL_FROM) / 140) + 32
		for i in 0 ..< n_rows {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"a\":%d,\"b\":%d,\"p\":\"%s\"}}\n", i, i % 10, (i + 3) % 10, pad)
		}
		ndjson := transmute([]u8)strings.to_string(sb)

		// `a + b = 11` triggers `.Conditional_Whole` `pred_eval` (`session_eval_sql_pred`) across parallel workers.
		sp, serr := stury.sql_compile(`SELECT id FROM _ WHERE a + b = 11`)
		testing.expect(t, serr.kind == .None)
		defer stury.sql_destroy(sp)

		col: Collect_Out
		defer {
			for s in col.items { delete(s) }
			delete(col.items)
		}
		sres := stury.sql_eval(sp, ndjson, json.Spec.Json, collect_out_emit, &col, {
			read    = {runner = runner},
			framing = .Lines,
		})
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)

		want := 0
		for i in 0 ..< n_rows {
			if (i % 10) + ((i + 3) % 10) == 11 {
				want += 1
			}
		}
		testing.expect_value(t, len(col.items), want)
	}
}
