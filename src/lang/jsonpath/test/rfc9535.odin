package jsonpath_tests

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private)
Collected :: struct {
	h:       ^query.Heap,
	vals:    [dynamic]string,
	paths:   [dynamic]string,
	alloc:   runtime.Allocator,
	stop_at: int, // > 0 stops after emitting this many items
}

@(private)
collect_cb :: proc(data: rawptr, v: query.Value, norm_path: string) -> bool {
	c := (^Collected)(data)
	defer query.release(c.h, v)
	buf := make([dynamic]u8, 0, 32, c.alloc)
	_ = query.write_json(c.h, &buf, v, {sort_keys = true})
	append(&c.vals, string(buf[:]))
	append(&c.paths, strings.clone(norm_path, c.alloc))
	if c.stop_at > 0 && len(c.vals) >= c.stop_at {
		return false
	}
	return true
}

@(private)
destroy_collected :: proc(c: ^Collected) {
	for s in c.vals {
		delete(s, c.alloc)
	}
	delete(c.vals)
	for p in c.paths {
		delete(p, c.alloc)
	}
	delete(c.paths)
}

@(private)
collected_init :: proc(h: ^query.Heap, stop_at := 0) -> Collected {
	return {
		h       = h,
		vals    = make([dynamic]string, context.allocator),
		paths   = make([dynamic]string, context.allocator),
		alloc   = context.allocator,
		stop_at = stop_at,
	}
}

@(private)
eval_jp :: proc(prog: ^jsonpath.Program, h: ^query.Heap, root: query.Value, emit: jsonpath.Emit_Proc, data: rawptr, opts := jsonpath.Eval_Options{}) -> query.Run_End {
	run: jsonpath.Run
	jsonpath.run_init(&run, prog, h, opts)
	defer jsonpath.run_destroy(&run)
	return jsonpath.run_value(&run, root, emit, data)
}

@(private)
eval_doc :: proc(
	t: ^testing.T,
	prog: ^jsonpath.Program,
	doc: tape.Document,
	opts := jsonpath.Eval_Options{},
	stop_at := 0,
	loc := #caller_location,
) -> (col: Collected, end: query.Run_End, tainted: bool) {
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}
	root, st := query.document_value(&h, doc, false)
	testing.expect_value(t, st, query.Status.Ok, loc = loc)
	if st != .Ok {
		return {}, .Failed, h.tainted
	}
	defer query.release(&h, root)

	col = collected_init(&h, stop_at)
	end = eval_jp(prog, &h, root, collect_cb, &col, opts)
	col.h = nil
	return col, end, h.tainted
}

@(private)
expect_collected :: proc(
	t: ^testing.T,
	label: string,
	col: ^Collected,
	end: query.Run_End,
	want_vals: []string,
	want_paths: []string = nil,
	check_paths := false,
	loc := #caller_location,
) {
	testing.expect_value(t, end, query.Run_End.Done, loc = loc)
	testing.expectf(t, len(col.vals) == len(want_vals), "%q: got %d values %v, want %d %v", label, len(col.vals), col.vals[:], len(want_vals), want_vals, loc = loc)
	for i in 0 ..< min(len(col.vals), len(want_vals)) {
		testing.expectf(t, col.vals[i] == want_vals[i], "%q val[%d]: got %s, want %s", label, i, col.vals[i], want_vals[i], loc = loc)
	}
	if check_paths || len(want_paths) > 0 {
		testing.expectf(t, len(col.paths) == len(want_paths), "%q: got %d paths %v, want %d %v", label, len(col.paths), col.paths[:], len(want_paths), want_paths, loc = loc)
		for i in 0 ..< min(len(col.paths), len(want_paths)) {
			testing.expectf(t, col.paths[i] == want_paths[i], "%q path[%d]: got %q, want %q", label, i, col.paths[i], want_paths[i], loc = loc)
		}
	}
}

@(private)
eval_json :: proc(
	t: ^testing.T,
	qsrc: string,
	jsrc: string,
	opts := jsonpath.Eval_Options{},
	stop_at := 0,
	loc := #caller_location,
) -> (col: Collected, end: query.Run_End) {
	prog, cerr := jsonpath.compile(qsrc)
	testing.expectf(t, cerr.kind == .None, "compile %q failed at %d: %s", qsrc, cerr.offset, cerr.message, loc = loc)
	if cerr.kind != .None {
		return {}, .Failed
	}
	defer jsonpath.destroy_program(prog)

	doc, jerr := json.build(transmute([]u8)jsrc, .Json)
	testing.expectf(t, jerr == nil, "json.build failed: %v", jerr, loc = loc)
	if jerr != nil {
		return {}, .Failed
	}
	defer tape.destroy(&doc)

	col, end, _ = eval_doc(t, prog, doc, opts, stop_at, loc)
	return col, end
}

@(private)
expect_vals :: proc(t: ^testing.T, qsrc, jsrc: string, want_vals: []string, want_paths: []string = nil, check_paths := false, loc := #caller_location) {
	want_p := check_paths || len(want_paths) > 0
	col, end := eval_json(t, qsrc, jsrc, {want_paths = want_p}, 0, loc)
	defer destroy_collected(&col)
	expect_collected(t, qsrc, &col, end, want_vals, want_paths, want_p, loc)
}

@(private = "file")
expect_compile_err :: proc(t: ^testing.T, qsrc: string, want_kind: query.Compile_Error_Kind, loc := #caller_location) {
	prog, err := jsonpath.compile(qsrc)
	if prog != nil {
		jsonpath.destroy_program(prog)
	}
	testing.expectf(t, err.kind == want_kind, "%q: got error kind %v (%s), want %v", qsrc, err.kind, err.message, want_kind, loc = loc)
}

@(test)
selectors_name_index_wildcard_and_multi :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := `{"a":1,"b":[10,20,30],"café":"ok","日本語":7,"a'b":2,"a\"b":3,"ctrl\n\t":"c","😀":9,"empty":""}`

	expect_vals(t, `$`, `42`, {"42"})
	expect_vals(t, `$.a`, doc, {"1"})
	expect_vals(t, `$ .a`, doc, {"1"})
	expect_vals(t, `$.café`, doc, {`"ok"`})
	expect_vals(t, `$.日本語`, doc, {"7"})
	expect_vals(t, `$['a\'b']`, doc, {"2"})
	expect_vals(t, `$["a'b"]`, doc, {"2"})
	expect_vals(t, `$["a\"b"]`, doc, {"3"})
	expect_vals(t, `$['a"b']`, doc, {"3"})
	expect_vals(t, `$["ctrl\n\t"]`, doc, {`"c"`})
	expect_vals(t, `$['\uD83D\uDE00']`, doc, {"9"})
	expect_vals(t, `$['\u0061']`, doc, {"1"})
	expect_vals(t, `$.b[0]`, doc, {"10"})
	expect_vals(t, `$.b[-1]`, doc, {"30"})
	expect_vals(t, `$.b[-3]`, doc, {"10"})
	expect_vals(t, `$.b[3]`, doc, {})
	expect_vals(t, `$.b[-4]`, doc, {})
	expect_vals(t, `$.a[0]`, doc, {})
	expect_vals(t, `$.b.x`, doc, {})

	// Wildcards & duplicate-preserving multi-selectors.
	expect_vals(t, `$.b[*]`, doc, {"10", "20", "30"})
	expect_vals(t, `$.b.*`, doc, {"10", "20", "30"})
	expect_vals(t, `$.b[0, 0, -1, 1]`, doc, {"10", "10", "30", "20"})
	expect_vals(t, `$['a', 'missing', "café"]`, doc, {"1", `"ok"`})
	expect_vals(t, `$[*]`, `{"x":1,"y":2}`, {"1", "2"})
	expect_vals(t, `$[*]`, `123`, {})
}

@(test)
slice_selector_rfc9535 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arr := `["a","b","c","d","e","f","g"]`

	expect_vals(t, `$[1:3]`, arr, {`"b"`, `"c"`})
	expect_vals(t, `$[5:]`, arr, {`"f"`, `"g"`})
	expect_vals(t, `$[:2]`, arr, {`"a"`, `"b"`})
	expect_vals(t, `$[:]`, arr, {`"a"`, `"b"`, `"c"`, `"d"`, `"e"`, `"f"`, `"g"`})
	expect_vals(t, `$[1:5:2]`, arr, {`"b"`, `"d"`})
	expect_vals(t, `$[5:1:-2]`, arr, {`"f"`, `"d"`})
	expect_vals(t, `$[::-1]`, arr, {`"g"`, `"f"`, `"e"`, `"d"`, `"c"`, `"b"`, `"a"`})
	expect_vals(t, `$[-1:-4:-1]`, arr, {`"g"`, `"f"`, `"e"`})
	expect_vals(t, `$[-3:-1]`, arr, {`"e"`, `"f"`})
	expect_vals(t, `$[1:3:-1]`, arr, {})
	expect_vals(t, `$[3:1:1]`, arr, {})
	expect_vals(t, `$[::0]`, arr, {})
	expect_vals(t, `$[0:5:0]`, arr, {})
	expect_vals(t, `$[0:100:3]`, arr, {`"a"`, `"d"`, `"g"`})
	expect_vals(t, `$[-100:2]`, arr, {`"a"`, `"b"`})
	expect_vals(t, `$[0:2]`, `{"a":1,"b":2}`, {})
	expect_vals(t, `$[0:2:9007199254740991]`, arr, {`"a"`})
	expect_vals(t, `$[5:0:-9007199254740991]`, arr, {`"f"`})
}

@(test)
descendant_preorder_and_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := `{"o":{"j":1,"k":2},"a":[5,3,[{"j":4},{"k":6}]]}`
	expect_vals(t, `$..j`, doc,
		{"1", "4"},
		{`$['o']['j']`, `$['a'][2][0]['j']`},
	)
	expect_vals(t, `$..[0]`, doc,
		{"5", `{"j":4}`},
		{`$['a'][0]`, `$['a'][2][0]`},
	)
	expect_vals(t, `$..*`, `{"a":[1,2]}`,
		{`[1,2]`, "1", "2"},
		{`$['a']`, `$['a'][0]`, `$['a'][1]`},
	)
	// Nested descendants: $..a..b
	expect_vals(t, `$..a..b`, `{"a":{"b":1,"a":{"b":2}}}`,
		{"1", "2", "2"},
		{`$['a']['b']`, `$['a']['a']['b']`, `$['a']['a']['b']`},
	)
}

@(test)
filter_comparisons_and_existence_tests :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Existence tests: null, false, 0, "", [] are ALL present nodes => LogicalTrue!
	doc := `[{"a":false},{"a":null},{"a":0},{"a":""},{"a":[]},{"b":1}]`
	expect_vals(t, `$[?@.a]`, doc, {`{"a":false}`, `{"a":null}`, `{"a":0}`, `{"a":""}`, `{"a":[]}`})
	expect_vals(t, `$[?!@.a]`, doc, {`{"b":1}`})

	// RFC 9535 comparison edge cases:
	cmp_doc := `[{"id":1,"a":null,"b":null},{"id":2,"a":1,"b":1.0},{"id":3,"a":false,"b":true},{"id":4,"a":[1,2],"b":[1,2]},{"id":5,"a":[1],"b":[2]},{"id":6,"a":"a","b":"b"},{"id":7,"a":1,"b":"1"},{"id":8,"c":0}]`

	// Nothing == Nothing is TRUE, Nothing == null is FALSE!
	expect_vals(t, `$[?@.missing1 == @.missing2].id`, cmp_doc, {"1", "2", "3", "4", "5", "6", "7", "8"})
	expect_vals(t, `$[?@.missing1 != @.missing2].id`, cmp_doc, {})
	expect_vals(t, `$[?@.a == null].id`, cmp_doc, {"1"})
	expect_vals(t, `$[?@.missing == null].id`, cmp_doc, {})
	expect_vals(t, `$[?@.missing != null].id`, cmp_doc, {"1", "2", "3", "4", "5", "6", "7", "8"})
	expect_vals(t, `$[?@.missing <= @.missing2].id`, cmp_doc, {"1", "2", "3", "4", "5", "6", "7", "8"})
	expect_vals(t, `$[?@.missing < @.missing2].id`, cmp_doc, {})

	// Numbers: 1 == 1.0, -0 == 0, 1e2 == 100
	expect_vals(t, `$[?@.a == @.b].id`, cmp_doc, {"1", "2", "4", "8"})
	expect_vals(t, `$[?@.c == -0].id`, cmp_doc, {"8"})
	expect_vals(t, `$[?@.a == 1e0].id`, cmp_doc, {"2", "7"})

	// `<` ONLY on numbers and strings (NOT bools, NOT arrays, NOT null, NOT cross-type)!
	expect_vals(t, `$[?@.a < @.b].id`, cmp_doc, {"6"})
	// `<=` is `(<) || (==)` so null <= null, [1,2] <= [1,2], 1 <= 1.0, "a" <= "b", Nothing <= Nothing are TRUE,
	// while false <= true and [1] <= [2] and 1 <= "1" are FALSE!
	expect_vals(t, `$[?@.a <= @.b].id`, cmp_doc, {"1", "2", "4", "6", "8"})
	expect_vals(t, `$[?@.b > @.a].id`, cmp_doc, {"6"})
	expect_vals(t, `$[?@.b >= @.a].id`, cmp_doc, {"1", "2", "4", "6", "8"})

	// Precedence: && binds tighter than ||, plus parens and root `$` inside filter.
	// Remember: `@.ok` is an existence test (so `ok: false` IS present => LogicalTrue),
	// whereas `@.ok == true` tests boolean truth!
	store := `{"limit":15,"items":[{"n":"a","p":10,"ok":false},{"n":"b","p":20,"ok":true},{"n":"c","p":12,"ok":true}]}`
	expect_vals(t, `$.items[?@.p <= $.limit && @.ok].n`, store, {`"a"`, `"c"`})
	expect_vals(t, `$.items[?@.p <= $.limit && @.ok == true].n`, store, {`"c"`})
	expect_vals(t, `$.items[?@.n == "a" || @.p > 15 && @.ok == true].n`, store, {`"a"`, `"b"`})
	expect_vals(t, `$.items[?!(@.p > 15)].n`, store, {`"a"`, `"c"`})
}

@(test)
standard_functions_rfc9535 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// length(): Unicode scalar count for strings, element/member count for arrays/objects, Nothing otherwise.
	ldoc := `["abc","😀","e\u0301",[1,2],{"a":1,"b":2,"c":3},42,true,null]`
	expect_vals(t, `$[?length(@) == 1]`, ldoc, {`"😀"`})
	expect_vals(t, `$[?length(@) == 2]`, ldoc, {`"é"`, `[1,2]`})
	expect_vals(t, `$[?length(@) == 3]`, ldoc, {`"abc"`, `{"a":1,"b":2,"c":3}`})
	// Non-string/array/object -> Nothing, which == Nothing!
	expect_vals(t, `$[?length(@) == @.nope]`, ldoc, {"42", "true", "null"})

	// count(): number of nodes in nodelist.
	cdoc := `[{"xs":[1,2,3]},{"xs":[1]},{"xs":[]},{}]`
	expect_vals(t, `$[?count(@.xs[*]) >= 2]`, cdoc, {`{"xs":[1,2,3]}`})
	expect_vals(t, `$[?count(@.xs[*]) == 0]`, cdoc, {`{"xs":[]}`, `{}`})

	// value(): 1 node -> value; 0 or >=2 nodes -> Nothing.
	vdoc := `[{"xs":[10]},{"xs":[10,20]},{"xs":[]}]`
	expect_vals(t, `$[?value(@.xs[*]) == 10]`, vdoc, {`{"xs":[10]}`})
	expect_vals(t, `$[?value(@.xs[*]) == @.missing]`, vdoc, {`{"xs":[10,20]}`, `{"xs":[]}`})

	// match() & search(): strict RFC 9485 I-Regexp semantics!
	rdoc := `["abc","a\nc","a\rc","xabcy","^a$","A1","99",123]`
	expect_vals(t, `$[?match(@, "a.c")]`, rdoc, {`"abc"`})
	expect_vals(t, `$[?search(@, "a.c")]`, rdoc, {`"abc"`, `"xabcy"`})
	// `^` and `$` are literal in I-Regexp!
	expect_vals(t, `$[?match(@, "^a$")]`, rdoc, {`"^a$"`})
	// Unicode General Categories `\p{Lu}` and `\p{Nd}`:
	expect_vals(t, `$[?match(@, "\\p{Lu}\\p{Nd}")]`, rdoc, {`"A1"`})
	// Invalid I-Regexp (`\d`, lazy `*?`, lookahead, reversed range `[z-a]`) => LogicalFalse, NOT error!
	expect_vals(t, `$[?match(@, "\\d+")]`, rdoc, {})
	expect_vals(t, `$[?search(@, "a*?")]`, rdoc, {})
	expect_vals(t, `$[?match(@, "(?=a)abc")]`, rdoc, {})
	expect_vals(t, `$[?match(@, "[z-a]")]`, rdoc, {})
	expect_vals(t, `$[?match(@, "[]")]`, rdoc, {})
	// Dynamic pattern argument:
	ddoc := `[{"s":"hello","p":"h.*o"},{"s":"hello","p":"e.l"},{"s":"bad","p":"\\d+"},{"s":"ok","p":123}]`
	expect_vals(t, `$[?match(@.s, @.p)].s`, ddoc, {`"hello"`})
	expect_vals(t, `$[?search(@.s, @.p)].s`, ddoc, {`"hello"`, `"hello"`})
}

@(test)
normalized_path_escaping_rfc9535 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc := `{"'":1,"\\":2,"\b\f\n\r\t":3,"\u0000\u000B\u001F":4,"\"/😀":5,"arr":[10,20,30]}`
	expect_vals(t, `$["'"]`, doc, {"1"}, {`$['\'']`})
	expect_vals(t, `$["\\"]`, doc, {"2"}, {`$['\\']`})
	expect_vals(t, `$["\b\f\n\r\t"]`, doc, {"3"}, {`$['\b\f\n\r\t']`})
	expect_vals(t, `$["\u0000\u000B\u001F"]`, doc, {"4"}, {`$['\u0000\u000b\u001f']`})
	expect_vals(t, `$["\"/😀"]`, doc, {"5"}, {`$['"/😀']`})
	expect_vals(t, `$.arr[-1]`, doc, {"30"}, {`$['arr'][2]`})
	expect_vals(t, `$`, doc, {`{"\u0000\u000b\u001f":4,"\b\f\n\r\t":3,"\"/😀":5,"'":1,"\\":2,"arr":[10,20,30]}`}, {`$`})
}

@(test)
rfc9535_syntax_and_type_rejections :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Syntax rejections:
	bad_syntax := [?]string{
		``,
		` $`,
		`$ `,
		`$.a `,
		`@.a`,
		`$. a`,
		`$.. a`,
		`$[]`,
		`$[0,]`,
		`$[-0]`,
		`$[-0:1]`,
		`$[0:-0]`,
		`$[0:1:-0]`,
		`$[01]`,
		`$[-01]`,
		`$[00]`,
		`$[9007199254740992]`,
		`$[-9007199254740992]`,
		`$['\"']`,
		`$["\'"]`,
		`$['\a']`,
		`$['\u123']`,
		`$['\uD800']`,
		`$['\uDC00']`,
		`$['\uD800\u0041']`,
		"$['\x00']",
		"$['\n']",
		"$['\t']",
		`$[?true]`,
		`$[?1]`,
		`$[?"str"]`,
		`$[?!@.a == 1]`,
		`$[?!!@.a]`,
		`$[?(@.a) == 1]`,
		`$[?@.a == @.b == @.c]`,
		`$[?@.a && 1]`,
		`$[?length(1 || @.a) == 1]`,
		`$[?@.a == 01]`,
		`$[?@.a == 1.]`,
		`$[?@.a == 1e]`,
		`$[?match (@.a, "x")]`,
		`$[?MATCH(@.a, "x")]`,
		`$.0`,
		`$.a-b`,
	}
	for q in bad_syntax {
		expect_compile_err(t, q, .Syntax)
	}

	// RFC 9535 §2.4 well-typedness rejections:
	bad_types := [?]string{
		`$[?@.* == 1]`,
		`$[?@[0,1] == 1]`,
		`$[?@..a == 1]`,
		`$[?@[ 'a' ] == 1]`,
		`$[?@[0:1] == 1]`,
		`$[?1 == @.*]`,
		`$[?length(@.a)]`,
		`$[?count(@.*)]`,
		`$[?value(@.a)]`,
		`$[?!length(@.a)]`,
		`$[?length(@.*) == 1]`,
		`$[?length(@[ 'a' ]) == 1]`,
		`$[?count(1) == 1]`,
		`$[?count(@.a == 1) == 1]`,
		`$[?count((@.a)) == 1]`,
		`$[?value(1) == 1]`,
		`$[?match(@.a, "x") == true]`,
		`$[?search(@.a, "x") == false]`,
		`$[?length(@.a, @.b) == 1]`,
		`$[?match(@.a)]`,
		`$[?unknown(@.a)]`,
		`$[?length(@.a) && @.b]`,
		`$[?@.a && length(@.b)]`,
	}
	for q in bad_types {
		expect_compile_err(t, q, .Semantic)
	}
}

@(test)
budgets_and_early_stop :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arr := `[1,2,3,4,5,6,7,8,9,10]`

	// Early stop after 3 values.
	{
		col, end := eval_json(t, `$[*]`, arr, {want_paths = true}, stop_at = 3)
		defer destroy_collected(&col)
		testing.expect_value(t, end, query.Run_End.Stopped)
		testing.expect_value(t, len(col.vals), 3)
		if len(col.vals) == 3 && len(col.paths) == 3 {
			testing.expect_value(t, col.vals[2], "3")
			testing.expect_value(t, col.paths[2], `$[2]`)
		}
	}

	// Step budget exhaustion.
	{
		col, end := eval_json(t, `$[*]`, arr, {budget = {steps = 5}})
		defer destroy_collected(&col)
		testing.expect_value(t, end, query.Run_End.Exceeded)
	}

	// Compile max_depth enforcement.
	{
		prog, err := jsonpath.compile(`$[?((((((@.a))))))]`, {max_depth = 4})
		if prog != nil {
			jsonpath.destroy_program(prog)
		}
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.Depth)
	}

	// Small explicit runtime `budget.depth` is enforced (not floored to 256).
	{
		deep_obj := `{"a":{"a":{"a":{"a":{"a":{"a":{"a":{"a":{"a":{"a":{"v":1}}}}}}}}}}}`
		col, end := eval_json(t, `$..v`, deep_obj, {budget = {depth = 2}})
		defer destroy_collected(&col)
		testing.expect_value(t, end, query.Run_End.Exceeded)
	}

	// External cancellation (`cancel: ^u32`): pre-set flag aborts immediately, mid-run flag aborts within a chunk,
	// and unset flag preserves full evaluation and explicit `budget.steps`.
	{
		flag_set: u32 = 1
		col1, end1 := eval_json(t, `$..*`, `{"a":{"b":{"c":[1,2,3]}}}`, {cancel = &flag_set})
		defer destroy_collected(&col1)
		testing.expect_value(t, end1, query.Run_End.Exceeded)
		testing.expect_value(t, len(col1.vals), 0)

		// Build a 600-element array to exercise multiple 256-step safepoint chunks.
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< 600 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			strings.write_byte(&sb, '1')
		}
		strings.write_byte(&sb, ']')
		big_arr := strings.to_string(sb)

		// Unset flag completes normally across multiple chunks.
		flag_zero: u32 = 0
		col2, end2 := eval_json(t, `$[*]`, big_arr, {cancel = &flag_zero})
		defer destroy_collected(&col2)
		testing.expect_value(t, end2, query.Run_End.Done)
		testing.expect_value(t, len(col2.vals), 600)

		// Unset flag still respects explicit `budget.steps` across chunks.
		col3, end3 := eval_json(t, `$[*]`, big_arr, {budget = {steps = 300}, cancel = &flag_zero})
		defer destroy_collected(&col3)
		testing.expect_value(t, end3, query.Run_End.Exceeded)

		// Regex search/match with `cancel != nil`: unlimited steps (`budget.steps == 0`) must pass 0 to
		// `regex.search`, and bounded steps (`budget.steps > 256`) must pass `steps_left + steps_rem`.
		long_sb := strings.builder_make()
		defer strings.builder_destroy(&long_sb)
		strings.write_string(&long_sb, `["`)
		for _ in 0 ..< 250 {
			strings.write_string(&long_sb, "abcd")
		}
		strings.write_string(&long_sb, `"]`)
		long_str_doc := strings.to_string(long_sb)

		re_q := `$[?search(@, "(a|ab)(c|bcd)(d*)z")]`

		col_re_unlim, end_re_unlim := eval_json(t, re_q, long_str_doc, {cancel = &flag_zero})
		defer destroy_collected(&col_re_unlim)
		testing.expect_value(t, end_re_unlim, query.Run_End.Done)
		testing.expect_value(t, len(col_re_unlim.vals), 0)

		col_re_bound, end_re_bound := eval_json(t, re_q, long_str_doc, {budget = {steps = 5000}, cancel = &flag_zero})
		defer destroy_collected(&col_re_bound)
		testing.expect_value(t, end_re_bound, query.Run_End.Done)
		testing.expect_value(t, len(col_re_bound.vals), 0)

		col_re_tight, end_re_tight := eval_json(t, re_q, long_str_doc, {budget = {steps = 300}, cancel = &flag_zero})
		defer destroy_collected(&col_re_tight)
		testing.expect_value(t, end_re_tight, query.Run_End.Exceeded)

		// Mid-run cancel triggered during emit aborts cleanly with zero leaks.
		prog, perr := jsonpath.compile(`$[*]`)
		testing.expect_value(t, perr.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		doc, derr := json.build(transmute([]u8)big_arr, .Json)
		testing.expect(t, derr == nil)
		defer tape.destroy(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		root, rst := query.document_value(&h, doc, false)
		testing.expect_value(t, rst, query.Status.Ok)
		defer query.release(&h, root)

		Mid_Cancel :: struct {
			h:     ^query.Heap,
			flag:  ^u32,
			count: int,
		}
		emit_cb :: proc(data: rawptr, v: query.Value, _: string) -> bool {
			c := (^Mid_Cancel)(data)
			query.release(c.h, v)
			c.count += 1
			if c.count == 2 {
				intrinsics.atomic_store_explicit(c.flag, 1, .Relaxed)
			}
			return true
		}

		mid_flag: u32 = 0
		mc := Mid_Cancel{h = &h, flag = &mid_flag}
		end4 := eval_jp(prog, &h, root, emit_cb, &mc, {cancel = &mid_flag})
		testing.expect_value(t, end4, query.Run_End.Exceeded)
		testing.expect(t, mc.count >= 2 && mc.count < 600)
	}
}

@(private = "file")
Oom_Alloc_State :: struct {
	backing: runtime.Allocator,
	left:    int,
}

@(private = "file")
oom_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_ptr: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	s := (^Oom_Alloc_State)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		// `lib/query/plan.odin` (`finalize_source_demand`) falls back to `.Whole` on OOM instead of failing `compile`;
		// skip it here so every injected failure hits a `jsonpath` path that must return `.Memory`.
		if !strings.has_suffix(loc.file_path, "lib/query/plan.odin") {
			if s.left <= 0 {
				return nil, .Out_Of_Memory
			}
			s.left -= 1
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_ptr, old_size, loc)
}

@(test)
jsonpath_big_nan_oom_and_iregexp_depth :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Big-integer filter literal (`> max(i64)`) must NOT leak `big.Int.digit` on `prog.backing`.
	{
		big_doc := `[{"id":1,"x":99999999999999999999},{"id":2,"x":99999999999999999998},{"id":3,"x":42}]`
		expect_vals(t, `$[?@.x == 99999999999999999999].id`, big_doc, {"1"})
		expect_vals(t, `$[?@.x < 99999999999999999999].id`, big_doc, {"2", "3"})
	}

	// 2. JSON5 `NaN` `.Node` values must return `false` for `<`, `<=`, `>`, `>=`, `==` and `true` for `!=`.
	{
		doc, jerr := json.build(transmute([]u8)string(`[NaN, 0, 1]`), .Json5)
		testing.expect(t, jerr == nil)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		root, st := query.document_value(&h, doc, true)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(&h, root)

		check_nan :: proc(t: ^testing.T, h: ^query.Heap, root: query.Value, qsrc: string, want: []string, loc := #caller_location) {
			prog, cerr := jsonpath.compile(qsrc)
			testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None, loc = loc)
			defer jsonpath.destroy_program(prog)
			col := collected_init(h)
			defer destroy_collected(&col)
			end := eval_jp(prog, h, root, collect_cb, &col)
			expect_collected(t, qsrc, &col, end, want, nil, false, loc)
		}

		check_nan(t, &h, root, `$[?@ < 1]`, {"0"})
		check_nan(t, &h, root, `$[?@ <= 1]`, {"0", "1"})
		check_nan(t, &h, root, `$[?@ > 0]`, {"1"})
		check_nan(t, &h, root, `$[?@ >= 0]`, {"0", "1"})
		check_nan(t, &h, root, `$[?@ == @]`, {"0", "1"})
		check_nan(t, &h, root, `$[?@ != @]`, {"null"})
	}

	// 3. I-Regexp with >500 nested parens is rejected cleanly (evaluates to LogicalFalse, no stack overflow).
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, `$[?match(@, "`)
		for _ in 0 ..< 600 {
			strings.write_byte(&b, '(')
		}
		strings.write_byte(&b, 'a')
		for _ in 0 ..< 600 {
			strings.write_byte(&b, ')')
		}
		strings.write_string(&b, `")]`)
		expect_vals(t, strings.to_string(b), `["a"]`, {})
	}

	// 4. OOM injection during `compile` (including long string literals and `build_plan`) fails cleanly with `.Memory` and zero leaks.
	{
		oom_queries := [?]string{
			`$.items[?@.status >= 500].id`,
			`$.a['x', 'y']`,
			`$.a.b[0].c`,
			`$['aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa']`,
		}
		for q in oom_queries {
			saw_oom := false
			saw_ok := false
			for limit in 0 ..< 80 {
				state := Oom_Alloc_State{backing = context.allocator, left = limit}
				oom_alloc := runtime.Allocator{procedure = oom_alloc_proc, data = &state}
				prog, err := jsonpath.compile(q, {}, oom_alloc)
				if err.kind == .None {
					jsonpath.destroy_program(prog)
					saw_ok = true
					break
				}
				testing.expect_value(t, prog, (^jsonpath.Program)(nil))
				testing.expect_value(t, err.kind, query.Compile_Error_Kind.Memory)
				saw_oom = true
			}
			testing.expect(t, saw_oom && saw_ok)
		}
	}

	// 5. OOM during `format_norm_path` returns `.Exceeded` instead of emitting a truncated normalized path.
	{
		LONG_KEY :: "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk"
		doc_src := `{"` + LONG_KEY + `":1}`
		prog, cerr := jsonpath.compile(`$['` + LONG_KEY + `']`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)

		doc, jerr := json.build(transmute([]u8)doc_src, .Json)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&doc)

		saw_exceeded, saw_done := false, false
		for limit in 0 ..< 20 {
			f := testkit.Failing{backing = context.allocator, fail_at = limit, sticky = true}
			h: query.Heap
			query.heap_init(&h, testkit.failing_allocator(&f))
			root, rst := query.document_value(&h, doc, false)
			if rst != .Ok {
				query.heap_destroy(&h)
				continue
			}
			col := collected_init(&h)
			defer destroy_collected(&col)
			end := eval_jp(prog, &h, root, collect_cb, &col, {want_paths = true})
			query.release(&h, root)
			query.heap_destroy(&h)
			if end == .Exceeded {
				saw_exceeded = true
				testing.expect_value(t, len(col.paths), 0)
			} else {
				testing.expect_value(t, end, query.Run_End.Done)
				testing.expect_value(t, len(col.paths), 1)
				if len(col.paths) == 1 {
					testing.expect_value(t, col.paths[0], `$['` + LONG_KEY + `']`)
				}
				saw_done = true
				break
			}
		}
		testing.expect(t, saw_exceeded && saw_done)
	}
}

@(test)
jsonpath_compile_allocator_fast_descend_and_slices :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `compile` must use ONLY its explicit `allocator` argument, never `context.allocator`
	// (even for parser `Parse_Frame` dynamic arrays `segs`, `sels`, `args` on both valid and invalid queries).
	{
		explicit_alloc := context.allocator
		defer {
			context.allocator = explicit_alloc
		}
		good_queries := [?]string{
			`$.a.b[0, 1].c`,
			`$.logs[?@.status >= 500 && (@.service == "payments" || search(@.msg, "refused|timeout"))].id`,
			`$[?length(@.name) > 20 && count(@.tags[*]) == 6].id`,
			`$..['a\'b']`,
		}
		for q in good_queries {
			context.allocator = mem.nil_allocator()
			prog, err := jsonpath.compile(q, {}, explicit_alloc)
			jsonpath.destroy_program(prog)
			context.allocator = explicit_alloc
			testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		}
		bad_queries := [?]string{
			`$[?length(@.a, @.b) == 1]`,
			`$[0, 1, ]`,
			`$[?unknown(@.a)]`,
		}
		for q in bad_queries {
			context.allocator = mem.nil_allocator()
			prog, err := jsonpath.compile(q, {}, explicit_alloc)
			context.allocator = explicit_alloc
			testing.expect(t, err.kind != .None)
			testing.expect_value(t, prog, (^jsonpath.Program)(nil))
		}
	}

	// 2. Fast preorder descendant scan edge cases: duplicate keys (small & wide >8-key objects), escaped keys,
	// empty key, >16B key, nested self-matching containers, and static suffix.
	{
		// Duplicate keys in small and wide (>8 keys) objects.
		dup_doc := `{"c":1,"c":2,"sub":{"c":10},"sub":{"c":20}}`
		expect_vals(t, `$..c`, dup_doc, {"2", "20"})
		expect_vals(t, `$..c`, dup_doc, {"2", "20"}, {`$['c']`, `$['sub']['c']`})
		wide_dup := `{"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"c":10,"c":20}`
		expect_vals(t, `$..c`, wide_dup, {"20"}, {`$['c']`})

		// Escaped key, empty key, long (>16B) key, and wide (>8 keys) object.
		edge_doc := `{"a\nb":1,"":10,"very_long_member_name_past_16_bytes":100,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"k9":{"a\nb":2,"":20,"very_long_member_name_past_16_bytes":200}}`
		expect_vals(t, `$..["a\nb"]`, edge_doc, {"1", "2"})
		expect_vals(t, `$..[""]`, edge_doc, {"10", "20"})
		expect_vals(t, `$..very_long_member_name_past_16_bytes`, edge_doc, {"100", "200"})

		// Preorder self-matching nested containers + static suffix.
		nest_doc := `{"c":{"c":{"d":1},"d":2},"x":[{"b":{"c":{"d":3}}}]}`
		expect_vals(t, `$..c`, nest_doc, {`{"c":{"d":1},"d":2}`, `{"d":1}`, `{"d":3}`})
		expect_vals(t, `$..c.d`, nest_doc, {"2", "1", "3"})
		expect_vals(t, `$.x..c.d`, nest_doc, {"3"})
	}

	// 3. Fast slice chain with static prefix/suffix and normalized paths (forward, reverse, step=0, negative bounds).
	{
		sdoc := `{"items":[{"id":0},{"id":1},{"id":2},{"id":3},{"id":4},{"id":5}]}`
		expect_vals(t, `$.items[1:5:2].id`, sdoc, {"1", "3"}, {`$['items'][1]['id']`, `$['items'][3]['id']`})
		expect_vals(t, `$.items[4:0:-2].id`, sdoc, {"4", "2"}, {`$['items'][4]['id']`, `$['items'][2]['id']`})
		expect_vals(t, `$.items[-3:-1].id`, sdoc, {"3", "4"}, {`$['items'][3]['id']`, `$['items'][4]['id']`})
		expect_vals(t, `$.items[::0].id`, sdoc, {}, nil, check_paths = true)
	}

	// 4. Fast normalized path formatting with escaped suffix, indexed suffix, and >128B suffix fallback.
	{
		pdoc := `{"items":[{"a'b":1,"arr":[10,20]}]}`
		expect_vals(t, `$.items[*]["a'b"]`, pdoc, {"1"}, {`$['items'][0]['a\'b']`})
		expect_vals(t, `$.items[*].arr[1]`, pdoc, {"20"}, {`$['items'][0]['arr'][1]`})
		LONG_K :: "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk"
		ldoc := `{"items":[{"` + LONG_K + `":7}]}`
		expect_vals(t, `$.items[*]['` + LONG_K + `']`, ldoc, {"7"}, {`$['items'][0]['` + LONG_K + `']`})
	}
}

@(test)
plan_branching_caps_and_embed_provider :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Exponential selector fan-out caps cleanly in both `build_plan` (root_only scan) and `static_paths`.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "$")
		for _ in 0 ..< 24 {
			strings.write_string(&b, "[0,1]")
		}
		prog, err := jsonpath.compile(strings.to_string(b))
		testing.expect_value(t, err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog)
		testing.expect_value(t, prog.plan.main.mode, query.Demand_Mode.Whole)
		trunc := false
		paths, perr := jsonpath.static_paths(prog, context.allocator, &trunc)
		defer query.destroy_demand_paths(paths, context.allocator)
		testing.expect_value(t, perr, runtime.Allocator_Error.None)
		testing.expect(t, trunc)
		testing.expect(t, len(paths) > 0)

		strings.builder_reset(&b)
		strings.write_string(&b, "$.a..[?@")
		for _ in 0 ..< 24 {
			strings.write_string(&b, "[0,1]")
		}
		strings.write_string(&b, "]")
		prog2, err2 := jsonpath.compile(strings.to_string(b))
		testing.expect_value(t, err2.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(prog2)

		// Out-of-i32 indices stay clamped `tape.Index` in `static_paths` (never degrade to `tape.All{}`).
		big_idx_prog, bi_err := jsonpath.compile(`$[3000000000, -3000000000]`)
		testing.expect_value(t, bi_err.kind, query.Compile_Error_Kind.None)
		defer jsonpath.destroy_program(big_idx_prog)
		bi_paths, bip_err := jsonpath.static_paths(big_idx_prog, context.allocator)
		defer query.destroy_demand_paths(bi_paths, context.allocator)
		testing.expect_value(t, bip_err, runtime.Allocator_Error.None)
		testing.expect_value(t, len(bi_paths), 2)
		if len(bi_paths) == 2 {
			has_hi := tape.steps_equal(bi_paths[0].steps, {tape.Index(int(max(i32)))}) || tape.steps_equal(bi_paths[1].steps, {tape.Index(int(max(i32)))})
			has_lo := tape.steps_equal(bi_paths[0].steps, {tape.Index(int(min(i32)))}) || tape.steps_equal(bi_paths[1].steps, {tape.Index(int(min(i32)))})
			testing.expect(t, has_hi && has_lo)
		}
	}

	// 2. `embed_provider`: compile errors, `steps_remaining` debit/exhaustion, `max_outputs`, `allow_partial_output` (fast + VM).
	{
		p := jsonpath.embed_provider()
		_, cerr := p.compile({src = `$[?@.* == 1]`, allocator = context.allocator})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.Semantic)
		query.destroy_compile_error(&cerr)

		res, ok_err := p.compile({src = `$..missing`, allocator = context.allocator})
		testing.expect_value(t, ok_err.kind, query.Compile_Error_Kind.None)
		defer p.destroy(res.handle, context.allocator)

		doc, jerr := json.build(transmute([]u8)string(`{"a":[1,2,3,4,5],"b":{"c":6,"d":7}}`), .Json)
		testing.expect(t, jerr == nil)
		defer tape.destroy(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		root, st := query.document_value(&h, doc, false)
		testing.expect_value(t, st, query.Status.Ok)
		defer query.release(&h, root)

		Emit_Count :: struct {
			h:     ^query.Heap,
			count: int,
		}
		emit_count :: proc(data: rawptr, v: query.Value) -> bool {
			ec := (^Emit_Count)(data)
			ec.count += 1
			query.release(ec.h, v)
			return true
		}

		steps: u64 = 100
		ec := Emit_Count{h = &h}
		end := p.run({handle = res.handle, h = &h, input = root, steps_remaining = &steps}, emit_count, &ec)
		testing.expect_value(t, end, query.Run_End.Done)
		testing.expect_value(t, ec.count, 0)
		testing.expect(t, steps < 100)

		zero_steps: u64 = 0
		testing.expect_value(t, p.run({handle = res.handle, h = &h, input = root, steps_remaining = &zero_steps}, emit_count, &ec), query.Run_End.Exceeded)
		tight_steps: u64 = 2
		testing.expect_value(t, p.run({handle = res.handle, h = &h, input = root, steps_remaining = &tight_steps}, emit_count, &ec), query.Run_End.Exceeded)
		testing.expect_value(t, tight_steps, u64(0))

		// `max_outputs` caps emitted items and returns `.Stopped`.
		res_arr, _ := p.compile({src = `$.a[*]`, allocator = context.allocator})
		defer p.destroy(res_arr.handle, context.allocator)
		ec_cap := Emit_Count{h = &h}
		testing.expect_value(t, p.run({handle = res_arr.handle, h = &h, input = root, max_outputs = 2}, emit_count, &ec_cap), query.Run_End.Stopped)
		testing.expect_value(t, ec_cap.count, 2)

		// `allow_partial_output`: partial document emitted when allowed, `.Tainted` when disallowed (both fast path and VM).
		res_id, _ := p.compile({src = `$`, allocator = context.allocator})
		defer p.destroy(res_id.handle, context.allocator)
		d, _ := tape.demand_of({{tape.Name("a")}}, {.Whole})
		defer tape.destroy_demand(&d)
		pdoc, perr := json.scan(transmute([]u8)string(`{"a":1,"b":2}`), &d, .Json)
		testing.expect(t, perr == nil)
		defer tape.destroy(&pdoc)
		proot, _ := query.document_value(&h, pdoc, false)
		defer query.release(&h, proot)

		ec1 := Emit_Count{h = &h}
		testing.expect_value(t, p.run({handle = res_id.handle, h = &h, input = proot, allow_partial_output = false}, emit_count, &ec1), query.Run_End.Tainted)
		h.tainted = false
		ec2 := Emit_Count{h = &h}
		testing.expect_value(t, p.run({handle = res_id.handle, h = &h, input = proot, allow_partial_output = true}, emit_count, &ec2), query.Run_End.Done)
		testing.expect_value(t, ec2.count, 1)
		vm_steps: u64 = 100
		ec3 := Emit_Count{h = &h}
		testing.expect_value(t, p.run({handle = res_id.handle, h = &h, input = proot, allow_partial_output = true, steps_remaining = &vm_steps}, emit_count, &ec3), query.Run_End.Done)
		testing.expect_value(t, ec3.count, 1)
	}
}
