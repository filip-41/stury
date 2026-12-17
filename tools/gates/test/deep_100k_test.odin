package gates_tests

import "core:c"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:capi"
import "stury:formats/cbor"
import "stury:engine"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:formats/msgpack"
import "stury:stury"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

@(private = "file")
ONE_MIB :: uint(1 << 20)

// Sanitizer builds inflate stack frames with per-local redzones on cross-cutting entry points
// (schema, diff, edit, JSONPath, C API), and shadow memory scales with input depth.
// Keep `DEEP` > 4 * `tape.DEFAULT_DEPTH` (40,000) under sanitizers so both default-depth rejection
// (including JSONPath's 4x frame multiplier) and lifted-budget iterative traversal stay verified
// without OOMing or blowing the worker stack.
@(private = "file")
WORKER_STACK :: ONE_MIB + (ONE_MIB when ODIN_SANITIZER_FLAGS != {} else 0)

@(private = "file")
DEEP :: 50_000 when ODIN_SANITIZER_FLAGS != {} else 100_000

@(private = "file")
DEEP_LIMIT :: DEEP + 16

@(private = "file")
DEEP_BUDGET :: tape.Budget{depth = DEEP_LIMIT}

@(private = "file")
make_nested_delimited :: proc(depth: int, prefix, open, leaf, close, suffix: string, allocator := context.allocator) -> []u8 {
	b := strings.builder_make_len_cap(0, len(prefix) + depth * (len(open) + len(close)) + len(leaf) + len(suffix), allocator)
	strings.write_string(&b, prefix)
	for _ in 0 ..< depth {
		strings.write_string(&b, open)
	}
	strings.write_string(&b, leaf)
	for _ in 0 ..< depth {
		strings.write_string(&b, close)
	}
	strings.write_string(&b, suffix)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
make_nested_fixarray :: proc(depth: int, tag: u8, allocator := context.allocator) -> []u8 {
	buf := make([]u8, depth + 1, allocator)
	for i in 0 ..< depth {
		buf[i] = tag
	}
	buf[depth] = 0x01
	return buf
}

@(private = "file")
make_nested_json_array :: proc(depth: int, leaf: string, allocator := context.allocator) -> []u8 {
	return make_nested_delimited(depth, "", "[", leaf, "]", "", allocator)
}

@(private = "file")
make_nested_json_object :: proc(depth: int, leaf: string, allocator := context.allocator) -> []u8 {
	return make_nested_delimited(depth, "", `{"a":`, leaf, "}", "", allocator)
}

@(private = "file")
is_depth_exceeded :: proc(err: tape.Error) -> bool {
	exc, ok := err.(tape.Exceeded)
	return ok && exc.kind == .Depth
}

// Exercises cross-cutting JSON public entry points at 100k depth on a 1 MiB stack
// (validate/build/scan are covered by `json/test/stack_posix.odin`):
// 0: default depth rejection (validate, build, scan)
// 1: build -> write round-trip (100k)
// 2: build -> diff (identical & leaf-modified 100k docs)
// 3: build -> edit (init + set_path + commit + commit_document)
@(private = "file")
run_json_100k :: proc(op: int, text: []u8) -> bool {
	is_obj := len(text) > 0 && text[0] == '{'
	step0 := tape.Step(tape.Name("a")) if is_obj else tape.Step(tape.Index(0))
	path1 := [1]tape.Step{step0}
	opts := json.Options{budget = DEEP_BUDGET}

	switch op {
	case 0:
		// Default depth (10,000) must reject cleanly without stack overflow.
		if !is_depth_exceeded(json.validate(text)) {
			return false
		}
		doc, berr := json.build(text)
		tape.destroy(&doc)
		if !is_depth_exceeded(berr) {
			return false
		}
		dem, derr := tape.demand_of({path1[:]})
		defer tape.destroy(&dem)
		if derr != nil {
			return false
		}
		sdoc, serr := json.scan(text, &dem)
		tape.destroy(&sdoc)
		return is_depth_exceeded(serr)

	case 1:
		doc, err := json.build(text, .Json, opts)
		defer tape.destroy(&doc)
		if err != nil {
			return false
		}
		// 1. Compact dense writer at 100,000 depth.
		out, _, werr := json.write(&doc, .Json)
		defer delete(out)
		if werr != nil || len(out) != len(text) || string(out) != string(text) {
			return false
		}
		// 2. Non-dense `write_tree` writer (`sort_keys = true`) at 100,000 depth.
		out_tree, _, werr_tree := json.write(&doc, .Json, {sort_keys = true})
		defer delete(out_tree)
		if werr_tree != nil || len(out_tree) != len(text) || string(out_tree) != string(text) {
			return false
		}
		// 3. Pretty `write_tree` writer (`indent = 2`) at 2,000 depth (~8 MiB indented output;
		//    100k indented would emit ~20 GiB of O(D^2) indentation spaces).
		pretty_src := make_nested_json_object(2_000, "1") if is_obj else make_nested_json_array(2_000, "1")
		defer delete(pretty_src)
		pretty_doc, pberr := json.build(pretty_src, .Json, {budget = {depth = 2_016}})
		defer tape.destroy(&pretty_doc)
		if pberr != nil {
			return false
		}
		out_pretty, _, werr_pretty := json.write(&pretty_doc, .Json, {indent = 2})
		defer delete(out_pretty)
		return werr_pretty == nil && len(out_pretty) > len(pretty_src) && json.validate(out_pretty, .Json, {budget = {depth = 2_016}}) == nil

	case 2:
		doc_a, err_a := json.build(text, .Json, opts)
		defer tape.destroy(&doc_a)
		if err_a != nil {
			return false
		}
		// Identical 100k docs -> 0 changes.
		res_eq, derr_eq := diff.diff_documents(&doc_a, &doc_a, {max_depth = DEEP_LIMIT})
		defer diff.destroy_result(&res_eq)
		if derr_eq != nil || res_eq.too_deep || len(res_eq.changes) != 0 {
			return false
		}
		// Leaf-modified 100k doc -> 1 change at depth DEEP.
		alt := make_nested_json_object(DEEP, "2") if is_obj else make_nested_json_array(DEEP, "2")
		defer delete(alt)
		doc_b, err_b := json.build(alt, .Json, opts)
		defer tape.destroy(&doc_b)
		if err_b != nil {
			return false
		}
		res_neq, derr_neq := diff.diff_documents(&doc_a, &doc_b, {max_depth = DEEP_LIMIT})
		defer diff.destroy_result(&res_neq)
		return derr_neq == nil && !res_neq.too_deep && len(res_neq.changes) == 1 && len(res_neq.changes[0].path) == DEEP

	case 3:
		// Wrap the 100k-deep payload alongside a sibling scalar (`[0, <100k>]` or `{"k":0,"a":<100k>}`)
		// so we exercise BOTH `json.commit` (on the 100k-deep document) AND `json.commit_document`
		// incremental `walk_fragment` splicing at 100k depth with `DEEP_BUDGET`.
		wrapped_b := strings.builder_make_len_cap(0, len(text) + 16)
		defer strings.builder_destroy(&wrapped_b)
		if is_obj {
			strings.write_string(&wrapped_b, `{"k":0,"a":`)
			strings.write_bytes(&wrapped_b, text)
			strings.write_byte(&wrapped_b, '}')
		} else {
			strings.write_string(&wrapped_b, `[0,`)
			strings.write_bytes(&wrapped_b, text)
			strings.write_byte(&wrapped_b, ']')
		}
		wrapped := transmute([]u8)strings.to_string(wrapped_b)

		doc, err := json.build(wrapped, .Json, opts)
		defer tape.destroy(&doc)
		if err != nil {
			return false
		}
		ov: json.Overlay
		if json.edit_init(&ov, &doc) != nil {
			return false
		}
		defer json.edit_destroy(&ov)
		mut_step := tape.Step(tape.Name("k")) if is_obj else tape.Step(tape.Index(0))
		mut_path := [1]tape.Step{mut_step}
		if _, eerr := edit.set_path(&ov, mut_path[:], edit.val_int(99)); eerr != nil {
			return false
		}
		cres, cerr := json.commit(&ov, .Json, {budget = DEEP_BUDGET})
		defer edit.destroy_commit_result(&cres)
		if cerr != nil {
			return false
		}
		if json.validate(cres.bytes, .Json, opts) != nil {
			return false
		}
		spliced, sres, serr := json.commit_document(&ov, .Json, {budget = DEEP_BUDGET})
		defer tape.destroy(&spliced)
		defer edit.destroy_commit_result(&sres)
		return serr == nil && len(spliced.nodes) > DEEP
	}
	return false
}

@(test)
gate_100k_json_all_entries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arr := make_nested_json_array(DEEP, "1")
	defer delete(arr)
	testkit.expect_reads_on_thread(t, WORKER_STACK, 4, arr, "json_array_100k", run_json_100k)

	obj := make_nested_json_object(DEEP, "1")
	defer delete(obj)
	testkit.expect_reads_on_thread(t, WORKER_STACK, 4, obj, "json_object_100k", run_json_100k)
}

@(private = "file")
Write_Check_100k :: enum {
	Exact_Bytes,
	Exact_Len,
	Revalidate,
}

@(private = "file")
Format_100k :: struct {
	spec:      stury.Spec,
	alt_write: stury.Spec,
	check:     Write_Check_100k,
	make_src:  proc(depth: int) -> []u8,
}

@(private = "file")
FORMAT_100K_TABLE := [?]Format_100k{
	{cbor.Spec.Cbor, cbor.Spec.Preferred, .Exact_Len, proc(d: int) -> []u8 { return make_nested_fixarray(d, 0x81) }},
	{toml.Spec.Toml_1_0, nil, .Revalidate, proc(d: int) -> []u8 { return make_nested_delimited(d, "a = ", "[", "1", "]", "\n") }},
	{toml.Spec.Toml_1_0, nil, .Revalidate, proc(d: int) -> []u8 { return make_nested_delimited(d - 1, "a", ".a", "", "", " = 1\n") }},
	{xml.Spec.Xml, nil, .Exact_Bytes, proc(d: int) -> []u8 { return make_nested_delimited(d, "", "<a>", "1", "</a>", "") }},
	{yaml.Spec.Yaml_1_2, nil, .Revalidate, proc(d: int) -> []u8 { return make_nested_delimited(d, "a: ", "[", "1", "]", "\n") }},
	{html.Spec.Fragment, nil, .Exact_Bytes, proc(d: int) -> []u8 { return make_nested_delimited(d, "", "<div>", "1", "</div>", "") }},
	{msgpack.Spec.Msgpack, msgpack.Spec.Compact, .Exact_Len, proc(d: int) -> []u8 { return make_nested_fixarray(d, 0x91) }},
}

// Exercises default depth rejection and lifted-budget build+write at 100k depth across CBOR, TOML, XML, YAML, HTML, and MessagePack.
@(private = "file")
run_format_100k :: proc(op: int, _: []u8) -> bool {
	if op < 0 || op >= len(FORMAT_100K_TABLE) {
		return false
	}
	f := FORMAT_100K_TABLE[op]
	text := f.make_src(DEEP)
	defer delete(text)

	if !is_depth_exceeded(stury.validate(text, f.spec)) {
		return false
	}
	d0, berr0 := stury.build(text, f.spec)
	tape.destroy(&d0)
	if !is_depth_exceeded(berr0) {
		return false
	}

	opts := tape.Options{budget = DEEP_BUDGET}
	doc, err := stury.build(text, f.spec, opts)
	defer tape.destroy(&doc)
	if err != nil {
		return false
	}
	out, _, werr := stury.write(&doc, f.spec)
	defer delete(out)
	if werr != nil {
		return false
	}
	switch f.check {
	case .Exact_Bytes:
		if len(out) != len(text) || string(out) != string(text) {
			return false
		}
	case .Exact_Len:
		if len(out) != len(text) {
			return false
		}
	case .Revalidate:
		if len(out) == 0 || stury.validate(out, f.spec, opts) != nil {
			return false
		}
	}
	if f.alt_write != nil {
		out2, _, werr2 := stury.write(&doc, f.alt_write)
		defer delete(out2)
		if werr2 != nil || len(out2) != len(text) {
			return false
		}
	}
	return true
}

@(test)
gate_100k_formats_all_entries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_reads_on_thread(t, WORKER_STACK, len(FORMAT_100K_TABLE), nil, "formats_100k", run_format_100k)
}

@(private = "file")
Deep_Jp_Count :: struct {
	h:     ^query.Heap,
	count: int,
	last:  i64,
}

@(private = "file")
deep_jp_count_cb :: proc(data: rawptr, v: query.Value, _: string) -> bool {
	c := (^Deep_Jp_Count)(data)
	if i, ok := query.as_i64(v); ok {
		c.last = i
	}
	c.count += 1
	query.release(c.h, v)
	return true
}

// Exercises RFC 9535 JSONPath compilation and evaluation at 100k depth on a 1 MiB stack:
// 0: compile 100,000 chained `.a` segments
// 1: compile 100,000 nested `((((...))))` parens in filter (default rejects with .Depth; lifted succeeds)
// 2: eval `$..v` on a 100,000-deep nested object (default rejects with .Exceeded; lifted succeeds)
// 3: eval `$..[0]` on a 100,000-deep nested array
@(private = "file")
run_jsonpath_100k :: proc(op: int, _: []u8) -> bool {
	switch op {
	case 0:
		b := strings.builder_make_len_cap(0, DEEP * 2 + 1)
		defer strings.builder_destroy(&b)
		strings.write_byte(&b, '$')
		for _ in 0 ..< DEEP {
			strings.write_string(&b, ".a")
		}
		prog, err := jsonpath.compile(strings.to_string(b), {max_depth = DEEP * 4})
		defer jsonpath.destroy_program(prog)
		return err.kind == .None

	case 1:
		b := strings.builder_make_len_cap(0, DEEP * 2 + 16)
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "$[?")
		for _ in 0 ..< DEEP {
			strings.write_byte(&b, '(')
		}
		strings.write_string(&b, "@.a == 1")
		for _ in 0 ..< DEEP {
			strings.write_byte(&b, ')')
		}
		strings.write_byte(&b, ']')
		src := strings.to_string(b)
		p_def, err_def := jsonpath.compile(src)
		jsonpath.destroy_program(p_def)
		if err_def.kind != .Depth {
			return false
		}
		prog, err := jsonpath.compile(src, {max_depth = DEEP * 8})
		defer jsonpath.destroy_program(prog)
		return err.kind == .None

	case 2:
		obj := make_nested_json_object(DEEP, `{"v":42}`)
		defer delete(obj)
		doc, derr := json.build(obj, .Json, {budget = DEEP_BUDGET})
		if derr != nil {
			return false
		}
		prog, cerr := jsonpath.compile(`$..v`)
		if cerr.kind != .None {
			tape.destroy(&doc)
			return false
		}
		defer jsonpath.destroy_program(prog)

		h_def: query.Heap
		query.heap_init(&h_def, context.allocator)
		defer query.heap_destroy(&h_def)
		root_def, st_def := query.document_value(&h_def, doc, false)
		if st_def != .Ok {
			tape.destroy(&doc)
			return false
		}
		cnt_def := Deep_Jp_Count{h = &h_def}
		run_def: jsonpath.Run
		jsonpath.run_init(&run_def, prog, &h_def)
		end_def := jsonpath.run_value(&run_def, root_def, deep_jp_count_cb, &cnt_def)
		jsonpath.run_destroy(&run_def)
		query.release(&h_def, root_def)
		if end_def != .Exceeded {
			tape.destroy(&doc)
			return false
		}

		h: query.Heap
		query.heap_init(&h, context.allocator, depth = DEEP_LIMIT)
		defer query.heap_destroy(&h)
		root, st := query.document_value(&h, doc, true)
		if st != .Ok {
			return false
		}
		defer query.release(&h, root)
		cnt := Deep_Jp_Count{h = &h}
		run: jsonpath.Run
		jsonpath.run_init(&run, prog, &h, {budget = {depth = DEEP_LIMIT}})
		defer jsonpath.run_destroy(&run)
		end := jsonpath.run_value(&run, root, deep_jp_count_cb, &cnt)
		return end == .Done && cnt.count == 1 && cnt.last == 42

	case 3:
		arr := make_nested_json_array(DEEP, "99")
		defer delete(arr)
		doc, derr := json.build(arr, .Json, {budget = DEEP_BUDGET})
		if derr != nil {
			return false
		}
		prog, cerr := jsonpath.compile(`$..[0]`)
		if cerr.kind != .None {
			tape.destroy(&doc)
			return false
		}
		defer jsonpath.destroy_program(prog)
		h: query.Heap
		query.heap_init(&h, context.allocator, depth = DEEP_LIMIT)
		defer query.heap_destroy(&h)
		root, st := query.document_value(&h, doc, true)
		if st != .Ok {
			return false
		}
		defer query.release(&h, root)
		cnt := Deep_Jp_Count{h = &h}
		run: jsonpath.Run
		jsonpath.run_init(&run, prog, &h, {budget = {depth = DEEP_LIMIT}})
		defer jsonpath.run_destroy(&run)
		end := jsonpath.run_value(&run, root, deep_jp_count_cb, &cnt)
		return end == .Done && cnt.count == DEEP && cnt.last == 99
	}
	return false
}

@(test)
gate_100k_jsonpath_parse_and_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_reads_on_thread(t, WORKER_STACK, 4, nil, "jsonpath_100k", run_jsonpath_100k)
}

// Exercises recursive `$ref` schema checking (both streaming `check_schema` and `check_document`) at 100k depth:
// 0: default depth rejects 100k deep JSON cleanly (.Exceeded)
// 1: streaming `stury.check_schema` accepts valid 100k nested array against recursive `$ref` schema
// 2: streaming `stury.check_schema` rejects invalid leaf in 100k nested array against recursive `$ref` schema
// 3: document `stury.check_document` accepts valid 100k nested array against recursive `$ref` schema
@(private = "file")
run_schema_100k :: proc(op: int, text: []u8) -> bool {
	schema_src := `{"anyOf":[{"type":"integer"},{"type":"array","items":{"$ref":"#"}}]}`
	compiled, scerr := stury.schema_compile(transmute([]u8)schema_src)
	if scerr.kind != .None {
		stury.schema_error_destroy(&scerr)
		return false
	}
	defer stury.schema_destroy(compiled)

	switch op {
	case 0:
		r := stury.check_schema(text, json.Spec.Json, compiled)
		defer stury.destroy_check_result(&r)
		return !r.valid && (r.err.kind == .Exceeded || is_depth_exceeded(r.err.walk_err))

	case 1:
		r := stury.check_schema(text, json.Spec.Json, compiled, {budget = DEEP_BUDGET})
		defer stury.destroy_check_result(&r)
		return r.valid

	case 2:
		bad := make_nested_json_array(DEEP, `"not_int"`)
		defer delete(bad)
		r := stury.check_schema(bad, json.Spec.Json, compiled, {budget = DEEP_BUDGET})
		defer stury.destroy_check_result(&r)
		return !r.valid && r.err.walk_err == nil && r.err.kind != .Exceeded

	case 3:
		doc, berr := json.build(text, .Json, {budget = DEEP_BUDGET})
		defer tape.destroy(&doc)
		if berr != nil {
			return false
		}
		r := stury.check_document(&doc, compiled, {budget = DEEP_BUDGET})
		defer stury.destroy_check_result(&r)
		return r.valid
	}
	return false
}

@(test)
gate_100k_schema_recursive_ref :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arr := make_nested_json_array(DEEP, "1")
	defer delete(arr)
	testkit.expect_reads_on_thread(t, WORKER_STACK, 4, arr, "schema_recursive_100k", run_schema_100k)
}

@(private = "file")
Facade_Capi_100k :: struct {
	spec:        stury.Spec,
	fid:         engine.Format_Id,
	exact_nodes: bool,
	make_src:    proc(depth: int) -> []u8,
}

@(private = "file")
FACADE_CAPI_100K_TABLE := [?]Facade_Capi_100k{
	{json.Spec.Json, .Json, true, proc(d: int) -> []u8 { return make_nested_json_array(d, "1") }},
	{cbor.Spec.Cbor, .Cbor, true, proc(d: int) -> []u8 { return make_nested_fixarray(d, 0x81) }},
	{yaml.Spec.Yaml_1_2, .Yaml, false, proc(d: int) -> []u8 { return make_nested_delimited(d, "a: ", "[", "1", "]", "\n") }},
	{html.Spec.Fragment, .Html_Fragment, false, proc(d: int) -> []u8 { return make_nested_delimited(d, "", "<div>", "1", "</div>", "") }},
	{msgpack.Spec.Msgpack, .Msgpack, true, proc(d: int) -> []u8 { return make_nested_fixarray(d, 0x91) }},
}

// Exercises `stury` universal facade and `capi` (`stury_validate` / `stury_build`) at 100k depth on 1 MiB stack.
@(private = "file")
run_facade_and_capi_100k :: proc(op: int, _: []u8) -> bool {
	if op < 0 || op >= len(FACADE_CAPI_100K_TABLE) {
		return false
	}
	f := FACADE_CAPI_100K_TABLE[op]
	data := f.make_src(DEEP)
	defer delete(data)

	if !is_depth_exceeded(stury.validate(data, f.spec)) || stury.validate(data, f.spec, {budget = DEEP_BUDGET}) != nil {
		return false
	}
	sdoc, serr := stury.build(data, f.spec, {budget = DEEP_BUDGET})
	defer stury.destroy(&sdoc)
	if serr != nil || (len(sdoc.nodes) != DEEP + 1 if f.exact_nodes else len(sdoc.nodes) <= DEEP) {
		return false
	}

	a := capi.stury_arena_new()
	if a == nil {
		return false
	}
	defer capi.stury_arena_free(a)
	if capi.stury_validate(a, raw_data(data), c.size_t(len(data)), u32(f.fid), nil).code != .Budget {
		return false
	}
	bo := capi.Build_Opts{budget = {depth = DEEP_LIMIT}}
	if capi.stury_validate(a, raw_data(data), c.size_t(len(data)), u32(f.fid), &bo).code != .Ok {
		return false
	}
	doc: ^tape.Document
	if capi.stury_build(a, raw_data(data), c.size_t(len(data)), u32(f.fid), &bo, &doc).code != .Ok || doc == nil {
		return false
	}
	nodes := capi.stury_doc_node_count(doc)
	capi.stury_doc_free(doc)
	return nodes == c.size_t(DEEP + 1) if f.exact_nodes else nodes > c.size_t(DEEP)
}

@(test)
gate_100k_stury_facade_and_capi :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_reads_on_thread(t, WORKER_STACK, len(FACADE_CAPI_100K_TABLE), nil, fmt.tprintf("facade_capi_%d", DEEP), run_facade_and_capi_100k)
}
