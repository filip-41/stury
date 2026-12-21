package wasm_sq_probe

import "core:strings"
import "stury:formats/json"
import "stury:lang/sq"
import "stury:lib/query"
import wu "stury:testkit/wasmutil"

// Freestanding zero-import WebAssembly runtime probe exercising `sq` (`compile`, `eval`,
// closed `shape` checking, regex typed captures, `update`, `check`, `search`, and deep-chain
// `.Depth` error handling) under both `tail-call` and `tail-call,simd128`.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_checks(
		check_compile_eval_shape,
		check_regex_and_search,
		check_update_and_check,
		check_deep_chain_depth,
	)
}

@(private = "file")
Emit_Buf :: struct {
	h:   ^query.Heap,
	buf: [dynamic]u8,
	cnt: int,
}

@(private = "file")
emit_ndjson :: proc(data: rawptr, v: query.Value) -> (bool, query.Status) {
	eb := (^Emit_Buf)(data)
	defer query.release(eb.h, v)
	if eb.cnt > 0 {
		if _, err := append(&eb.buf, '\n'); err != nil {
			return false, query.fail_memory(eb.h)
		}
	}
	if st := query.write_json(eb.h, &eb.buf, v); st != .Ok {
		return false, st
	}
	eb.cnt += 1
	return true, .Ok
}

@(private = "file")
eval_sq_expect :: proc(src, input_json, want: string, opts := sq.Compile_Options{}) -> bool {
	prog, errs := sq.compile(src, opts, context.allocator)
	defer sq.destroy_errors(errs, context.allocator)
	if prog == nil || len(errs) > 0 { return false }
	defer sq.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	doc, berr := json.build(wu.bytes(input_json), .Json)
	if berr != nil { return false }
	root, dst := query.document_value(&h, doc, true)
	if dst != .Ok { return false }
	defer query.release(&h, root)

	eb := Emit_Buf{h = &h, buf = make([dynamic]u8, 0, 128)}
	defer delete(eb.buf)

	st := sq.eval(prog, &h, {input = root}, emit_ndjson, &eb)
	if st != .Ok { return false }
	return wu.eq(eb.buf[:], want)
}

@(private = "file")
check_compile_eval_shape :: proc() -> i32 {
	if !eval_sq_expect(
		`shape Item { name: string, qty: int }
input: [Item]
[for x in input { where x.qty > 1; order by x.qty desc; yield { name: upper(x.name), qty: x.qty } }]`,
		`[{"name":"a","qty":1},{"name":"b","qty":3},{"name":"c","qty":2}]`,
		`[{"name":"B","qty":3},{"name":"C","qty":2}]`,
	) {
		return 10
	}
	// Closed shape typo rejected at compile time.
	prog, errs := sq.compile(`shape S { name: string }; input: S; input.nmae`, {}, context.allocator)
	defer sq.destroy_errors(errs, context.allocator)
	defer sq.destroy_program(prog)
	if prog != nil || len(errs) == 0 || errs[0].kind != .Type {
		return 11
	}
	return 0
}

@(private = "file")
check_regex_and_search :: proc() -> i32 {
	if !eval_sq_expect(
		`let num = ~r/\d+/; match input.line { ~r/^code=%{num:c:int}$/ -> c + 1, _ -> -1 }`,
		`{"line":"code=41"}`,
		`42`,
	) {
		return 20
	}
	if !eval_sq_expect(
		`[for m in search(input.text, ~r/[a-z]+=[0-9]+/) { yield m.value }]`,
		`{"text":"a=1 skip b=22"}`,
		`["a=1","b=22"]`,
	) {
		return 21
	}
	return 0
}

@(private = "file")
check_update_and_check :: proc() -> i32 {
	if !eval_sq_expect(
		`update { set input.b = input.a + 1; drop input.old }`,
		`{"a":10,"old":true}`,
		`{"a":10,"b":11}`,
	) {
		return 30
	}
	if !eval_sq_expect(
		`check { assert input.a > 0 else "must be positive" }`,
		`{"a":5}`,
		``,
	) {
		return 31
	}
	if !eval_sq_expect(
		`check { assert input.a > 0 else "must be positive" }`,
		`{"a":0}`,
		`{"severity":"error","message":"must be positive","loc":{"offset":0,"line":1,"column":1,"format":"json","length":7}}`,
	) {
		return 32
	}
	return 0
}

@(private = "file")
check_deep_chain_depth :: proc() -> i32 {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "input")
	for _ in 0 ..< 40_000 { strings.write_string(&b, ".a") }
	prog, errs := sq.compile(strings.to_string(b), {}, context.allocator)
	defer sq.destroy_errors(errs, context.allocator)
	defer sq.destroy_program(prog)
	if prog != nil || len(errs) == 0 || errs[0].kind != .Depth {
		return 40
	}
	return 0
}
