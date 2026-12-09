package stury_tests

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:engine"
import "stury:formats/xml"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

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

@(test)
nil_and_failing_allocator_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `comments` and `attributes` return `.Out_Of_Memory` cleanly under `mem.nil_allocator()`.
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
	// never returns `(nil, nil)` — failed allocation always returns non-empty `errs` and leaks nothing.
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

		// `mem.nil_allocator()` fails cleanly without panicking.
		h_nil: query.Heap
		query.heap_init(&h_nil, context.allocator)
		defer query.heap_destroy(&h_nil)
		globs_nil, gok_nil := stury.session_build_globals(&h_nil, inner, &s, mem.nil_allocator())
		testing.expect(t, !gok_nil && globs_nil == nil)

		// Tight failing heap allocator propagates OOM rather than returning partial `$ARGS` / `$JQ_BUILD_CONFIGURATION`.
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
nil_spec_and_session_driver_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Invalid gzip header + `spec = nil` rejects `spec` immediately before attempting decompression.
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
	testing.expect(t, cres.err.kind == .Bad_Option)
	testing.expect_value(t, cres.err.keyword, "spec")
	stury.destroy(&cres)

	// Nil guards on `session_execute_bytes`, `session_execute_files`, `session_eval_doc`.
	rb := stury.session_execute_bytes(nil, nil, nil, nil, nil, {})
	testing.expect_value(t, rb.err, engine.Exec_Error.Unsupported)
	rf := stury.session_execute_files(nil, nil, nil, nil, {}, {})
	testing.expect_value(t, rf.err, engine.Exec_Error.Unsupported)
	rd := stury.session_eval_doc(nil, nil, {}, {})
	testing.expect_value(t, rd, engine.Exec_Error.No_Memory)
}
