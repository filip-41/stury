package jsonpath_deep

import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

// Iterative parse and eval verification: 100,000-deep queries and documents on a 1 MiB thread stack.
@(private = "file")
DEEP_LEVELS :: 100_000

@(private = "file")
Count_Only :: struct {
	h:     ^query.Heap,
	count: int,
	last:  i64,
}

@(private = "file")
count_cb :: proc(data: rawptr, v: query.Value, _: string) -> bool {
	c := (^Count_Only)(data)
	if i, ok := query.as_i64(v); ok {
		c.last = i
	}
	c.count += 1
	query.release(c.h, v)
	return true
}

@(private = "file")
eval_jp :: proc(prog: ^jsonpath.Program, h: ^query.Heap, root: query.Value, emit: jsonpath.Emit_Proc, data: rawptr, opts := jsonpath.Eval_Options{}) -> query.Run_End {
	run: jsonpath.Run
	jsonpath.run_init(&run, prog, h, opts)
	defer jsonpath.run_destroy(&run)
	return jsonpath.run_value(&run, root, emit, data)
}

@(private = "file")
eval_deep_doc :: proc(text: []u8, qsrc: string, want_count: int, want_last: i64, check_default_exceeded: bool) -> bool {
	doc, derr := json.build(text, .Json, {budget = {depth = DEEP_LEVELS + 16}})
	if derr != nil {
		return false
	}
	defer tape.destroy(&doc)

	prog, cerr := jsonpath.compile(qsrc)
	if cerr.kind != .None {
		return false
	}
	defer jsonpath.destroy_program(prog)

	if check_default_exceeded {
		h_def: query.Heap
		query.heap_init(&h_def, context.allocator)
		defer query.heap_destroy(&h_def)
		root_def, st_def := query.document_value(&h_def, doc, false)
		if st_def != .Ok {
			return false
		}
		cnt_def := Count_Only{h = &h_def}
		end_def := eval_jp(prog, &h_def, root_def, count_cb, &cnt_def)
		query.release(&h_def, root_def)
		if end_def != .Exceeded || query.heap_live(&h_def) != 0 {
			return false
		}
	}

	h: query.Heap
	query.heap_init(&h, context.allocator, depth = DEEP_LEVELS + 16)
	defer query.heap_destroy(&h)
	root, st := query.document_value(&h, doc, false)
	if st != .Ok {
		return false
	}
	cnt := Count_Only{h = &h}
	end := eval_jp(prog, &h, root, count_cb, &cnt, {budget = {depth = DEEP_LEVELS + 16}})
	query.release(&h, root)
	return end == .Done && cnt.count == want_count && cnt.last == want_last && query.heap_live(&h) == 0
}

@(test)
deep_parse_and_eval_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 4 cases on a 1 MiB thread stack (0: chained `.a`, 1: nested filter parens, 2: `$..v` object, 3: `$..[0]` array).
	testkit.expect_reads_on_thread(t, 1 << 20, 4, nil, "jsonpath_deep", proc(shape: int, _: []u8) -> bool {
		defer free_all(context.temp_allocator)
		switch shape {
		case 0:
			b := strings.builder_make()
			defer strings.builder_destroy(&b)
			strings.write_byte(&b, '$')
			for _ in 0 ..< DEEP_LEVELS {
				strings.write_string(&b, ".a")
			}
			prog, err := jsonpath.compile(strings.to_string(b), {max_depth = DEEP_LEVELS * 4})
			defer jsonpath.destroy_program(prog)
			return err.kind == .None

		case 1:
			b := strings.builder_make()
			defer strings.builder_destroy(&b)
			strings.write_string(&b, "$[?")
			strings.write_bytes(&b, testkit.deep_nested_wrapped(DEEP_LEVELS, "(", "@.a == 1", ")"))
			strings.write_byte(&b, ']')
			src := strings.to_string(b)
			p_def, err_def := jsonpath.compile(src)
			jsonpath.destroy_program(p_def)
			if err_def.kind != .Depth {
				return false
			}
			prog, err := jsonpath.compile(src, {max_depth = DEEP_LEVELS * 8})
			defer jsonpath.destroy_program(prog)
			return err.kind == .None

		case 2:
			return eval_deep_doc(testkit.deep_nested_wrapped(DEEP_LEVELS, `{"a":`, `{"v":42}`, `}`), `$..v`, 1, 42, true)

		case 3:
			return eval_deep_doc(testkit.deep_nested_wrapped(DEEP_LEVELS, `[`, `99`, `]`), `$..[0]`, DEEP_LEVELS, 99, false)
		}
		return false
	})
}
