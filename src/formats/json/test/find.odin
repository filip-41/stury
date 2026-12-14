package json_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"

Find_Case :: struct {
	src:     string,
	path:    []tape.Step,
	dups:    tape.Duplicates,
	outcome: tape.Presence,
	text:    string, // the answer's span for `.Found` and `.Wrong_Kind`
	spec:    json.Spec,
}

// Checks that `find` gives the case's outcome and span with and without `stop_early`.
expect_find :: proc(t: ^testing.T, c: Find_Case, loc := #caller_location) {
	for stop in ([]bool{false, true}) {
		f, err := json.find(transmute([]u8)c.src, c.path, c.spec, {stop_early = stop}, {dups = c.dups})
		text := c.src[f.lo:f.hi] if f.hi <= u64(len(c.src)) else "?"
		testing.expectf(t, err == nil && f.outcome == c.outcome && text == c.text, "%q %v %v (%v) stop %v: %v %q, %v", c.src, c.path, c.dups, c.spec, stop, f.outcome, text, err, loc = loc)
	}
}

// Paths, missing/wrong-kind outcomes, duplicate policies, negative-index re-reads, specs, limits, and slices.
@(test)
find_paths_policies_and_slices :: proc(t: ^testing.T) {
	testkit.deadline(t)
	N :: proc(s: string) -> tape.Step { return tape.Name(s) }
	I :: proc(i: int) -> tape.Step { return tape.Index(i) }
	S :: proc(lo: i32, hi: Maybe(i32), limit: i32 = 0) -> tape.Step { return tape.Slice{lo, hi, limit} }
	A :: tape.All{}
	recs := `[{"a":1},{"a":2},{"b":3}]`
	nums := `[0,1,2,3,4]`
	cases := [?]Find_Case {
		// Paths & indexing
		{`{"a":1}`, {N("a")}, .Default, .Found, "1", .Json},
		{` [1, 2] `, {}, .Default, .Found, "[1, 2]", .Json},
		{`{"a":{"b":"x"}}`, {N("a"), N("b")}, .Default, .Found, `"x"`, .Json},
		{`{"a":{"x":[1,2]}}`, {N("a")}, .Default, .Found, `{"x":[1,2]}`, .Json},
		{`{"a":[1,2,3]}`, {N("a"), I(1)}, .Default, .Found, "2", .Json},
		{`{"a":[1,2,3]}`, {N("a"), I(-1)}, .Default, .Found, "3", .Json},
		{`{"a":[1,2,3]}`, {N("a"), I(-3)}, .Default, .Found, "1", .Json},
		{`{"a":[1,2,3]}`, {N("a"), I(-4)}, .Default, .Missing, "", .Json},
		{`{"a":[1,2,3]}`, {N("a"), I(3)}, .Default, .Missing, "", .Json},
		{`{"a":[1,{"b":2}]}`, {N("a"), I(-1), N("b")}, .Default, .Found, "2", .Json},
		{`[[],[5]]`, {A, A}, .Default, .Found, "5", .Json},
		{`[[5],[]]`, {I(-1), A}, .Default, .Missing, "", .Json},
		{`[]`, {A}, .Default, .Missing, "", .Json},
		{`{"x":7}`, {A}, .Default, .Found, "7", .Json},
		{`{"":1}`, {N("")}, .Default, .Found, "1", .Json},
		{`{"b":[1,2],"a":1}`, {N("a")}, .Default, .Found, "1", .Json},
		// Missing & wrong-kind outcomes
		{`{"a":1}`, {N("a"), N("b")}, .Default, .Wrong_Kind, "1", .Json},
		{`[1]`, {N("a")}, .Default, .Wrong_Kind, "[1]", .Json},
		{`{"a":1}`, {I(0)}, .Default, .Wrong_Kind, `{"a":1}`, .Json},
		{`{"a":null}`, {N("a"), N("b")}, .Default, .Missing, "", .Json},
		{`{"a":null}`, {N("a"), A}, .Default, .Wrong_Kind, "null", .Json},
		{`{}`, {N("a"), A}, .Default, .Wrong_Kind, "{}", .Json},
		{`{}`, {N("a")}, .Default, .Missing, "", .Json},
		// Duplicate-key policies
		{`{"a":1,"a":2}`, {N("a")}, .Default, .Found, "2", .Json},
		{`{"a":1,"a":2}`, {N("a")}, .First, .Found, "1", .Json},
		{`{"a":{"b":1},"a":{"c":2}}`, {N("a"), N("b")}, .Last, .Missing, "", .Json},
		{`{"a":{"b":1},"a":{"c":2}}`, {N("a"), N("b")}, .First, .Found, "1", .Json},
		// Negative index re-read for remaining path steps
		{recs, {I(-2), N("a")}, .Default, .Found, "2", .Json},
		{recs, {I(-3), N("a")}, .Default, .Found, "1", .Json},
		{recs, {I(-1), N("a")}, .Default, .Missing, "", .Json},
		{recs, {I(-4), N("a")}, .Default, .Missing, "", .Json},
		{`[1,{"a":5},2]`, {I(-2), N("a")}, .Default, .Found, "5", .Json},
		{`["x",{"a":1}]`, {I(-2), N("a")}, .Default, .Wrong_Kind, `"x"`, .Json},
		{`[[1,2],[3,4]]`, {I(-1), I(-2)}, .Default, .Found, "3", .Json},
		{`[[[1,2]],[[3,4],[5]]]`, {I(-1), I(-2), I(-1)}, .Default, .Found, "4", .Json},
		{`{"a":[{"b":1}],"a":[{"b":2},{"c":0}]}`, {N("a"), I(-2), N("b")}, .Default, .Found, "2", .Json},
		{"[/*c*/{\"a\":1},//x\n{\"a\":2}]", {I(-2), N("a")}, .Default, .Found, "1", .Jsonc},
		// JSONC & JSON5 specs
		{"{/*c*/\"a\"://x\n 1}", {N("a")}, .Default, .Found, "1", .Jsonc},
		{"{a:'s', b: [1,],}", {N("a")}, .Default, .Found, "'s'", .Json5},
		{"{a:'s', b: [1,],}", {N("b"), I(-1)}, .Default, .Found, "1", .Json5},
		// Limits & slices
		{nums, {S(1, 3)}, .Default, .Found, "1", .Json},
		{nums, {S(-2, nil)}, .Default, .Found, "3", .Json},
		{nums, {S(-3, -1)}, .Default, .Found, "2", .Json},
		{nums, {S(3, -1)}, .Default, .Found, "3", .Json},
		{nums, {S(4, -1)}, .Default, .Missing, "", .Json},
		{nums, {S(3, 1)}, .Default, .Missing, "", .Json},
		{nums, {S(-9, 1)}, .Default, .Found, "0", .Json},
		{nums, {S(9, nil)}, .Default, .Missing, "", .Json},
		{`[[],[],[5],[6]]`, {S(1, nil), A}, .Default, .Found, "5", .Json},
		{`[[],[],[5],[6]]`, {S(-3, nil), A}, .Default, .Found, "5", .Json},
		{`[[],[],[5],[6]]`, {S(0, -1), A}, .Default, .Found, "5", .Json},
		{`[[],[],[5],[6]]`, {S(0, -2), A}, .Default, .Missing, "", .Json},
		{`[[],[],[5],[6]]`, {S(1, nil, 1), A}, .Default, .Missing, "", .Json},
		{`[[],[],[5],[6]]`, {S(-4, nil, 2), A}, .Default, .Missing, "", .Json},
		{`[[],[],[5],[6]]`, {tape.All{2}, A}, .Default, .Missing, "", .Json},
		{`[[],[],[5],[6]]`, {tape.All{3}, A}, .Default, .Found, "5", .Json},
		{`[{"b":1},{"a":2}]`, {S(-1, nil), N("a")}, .Default, .Found, "2", .Json},
		{`{"x":[],"y":[1]}`, {tape.All{1}, A}, .First, .Missing, "", .Json},
		{`{"x":[],"y":[1]}`, {tape.All{1}, A}, .Default, .Found, "1", .Json},
		{`{"a":[1]}`, {S(0, nil)}, .Default, .Wrong_Kind, `{"a":[1]}`, .Json},
		{`{"a":null}`, {N("a"), S(0, nil)}, .Default, .Missing, "", .Json},
		{`{"a":1}`, {N("b"), S(-1, nil)}, .Default, .Missing, "", .Json},
		{"[1, /* x */ 2, 3,]", {S(-2, nil)}, .Default, .Found, "2", .Jsonc},
		{"[1, 2, 3,]", {S(1, -1)}, .Default, .Found, "2", .Json5},
	}
	for c in cases {
		expect_find(t, c)
	}
}

// Decoded keys, tail-check fast rejection boundaries, and keys longer than two machine words.
@(test)
find_decoded_escaped_and_long_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	N :: proc(s: string) -> tape.Step { return tape.Name(s) }
	cases := [?]Find_Case {
		// Decoded keys (JSON & JSON5)
		{`{"a\u0062":1}`, {N("ab")}, .Default, .Found, "1", .Json},
		{`{"\u00e9\n":1}`, {N("\u00e9\n")}, .Default, .Found, "1", .Json},
		{`{"\ud83d\ude00":1}`, {N("\U0001F600")}, .Default, .Found, "1", .Json},
		{`{"ab\u0063":1}`, {N("ab")}, .Default, .Missing, "", .Json},
		{`{"a\u0062":1}`, {N("abc")}, .Default, .Missing, "", .Json},
		{"{'a\\\nb':1}", {N("ab")}, .Default, .Found, "1", .Json5},
		{"{'\\x41\\q':1}", {N("Aq")}, .Default, .Found, "1", .Json5},
		// Escaped key tail-rejection boundaries
		{`{"a\u0061":1}`, {N("aa")}, .Default, .Found, "1", .Json},
		{`{"a\u0061":1}`, {N("ab")}, .Default, .Missing, "", .Json},
		{`{"a\u0061b":1}`, {N("aab")}, .Default, .Found, "1", .Json},
		{`{"a\u0061b":1}`, {N("aax")}, .Default, .Missing, "", .Json},
		{`{"\ud83d\ude00x":1}`, {N("\U0001F600x")}, .Default, .Found, "1", .Json},
		{`{"\ud83d\ude00x":1}`, {N("\U0001F600y")}, .Default, .Missing, "", .Json},
		{`{"\ud83d\ude00":1}`, {N("\U0001F600a")}, .Default, .Missing, "", .Json},
		{`{"a\\":1}`, {N(`a\`)}, .Default, .Found, "1", .Json},
		{`{"a\\":1}`, {N("ab")}, .Default, .Missing, "", .Json},
		{`{"a\n":1}`, {N("a\n")}, .Default, .Found, "1", .Json},
		{`{"a\n":1}`, {N("an")}, .Default, .Missing, "", .Json},
		{`{"a\"":1}`, {N(`a"`)}, .Default, .Found, "1", .Json},
		{`{"a\"":1}`, {N("a?")}, .Default, .Missing, "", .Json},
		{`{"a\u00e9":1}`, {N("a\u00e9")}, .Default, .Found, "1", .Json},
		{`{"a\u00e9x":1}`, {N("a\u00e9y")}, .Default, .Missing, "", .Json},
		{`{"\u0061\u0062c":1}`, {N("abc")}, .Default, .Found, "1", .Json},
		{`{"\u0061\u0062c":1}`, {N("abd")}, .Default, .Missing, "", .Json},
		{`{"k\u0061100000":1,"ka199999":2}`, {N("ka199999")}, .Default, .Found, "2", .Json},
		{`{"k\u0061100000":1,"ka199999":2}`, {N("ka199999")}, .Last, .Found, "2", .Json},
		{`{"ka199999":2,"k\u0061100000":1}`, {N("ka199999")}, .First, .Found, "2", .Json},
		{`{"k\u0061100009":1,"k\u0061199999":2}`, {N("ka199999")}, .Default, .Found, "2", .Json},
		{`{"k\u0061100009":1,"a\u0061199999":2}`, {N("za199999")}, .Default, .Missing, "", .Json},
		{`{"\ud83d\ude00abc":1}`, {N("\U0001F600abc")}, .Default, .Found, "1", .Json},
		{`{"\ud83d\ude00abc":1}`, {N("\U0001F600abd")}, .Default, .Missing, "", .Json},
		{`{"\ud83d\ude00abcd":1}`, {N("\U0001F600abcd")}, .Default, .Found, "1", .Json},
		{`{"\ud83d\ude00abcd":1}`, {N("\U0001F600abce")}, .Default, .Missing, "", .Json},
		{`{"abcdefg\\hi":1}`, {N(`abcdefg\hi`)}, .Default, .Found, "1", .Json},
		{`{"abcdefg\\hi":1}`, {N(`abcdefg\hj`)}, .Default, .Missing, "", .Json},
		{`{"abcdefgh\\n":1}`, {N(`abcdefgh\n`)}, .Default, .Found, "1", .Json},
		{`{"abcdefgh\\n":1}`, {N(`abcdefgh\m`)}, .Default, .Missing, "", .Json},
		{`{"abcdefgh\n":1}`, {N("abcdefgh\n")}, .Default, .Found, "1", .Json},
		{`{"abcdefgh\n":1}`, {N("abcdefghn")}, .Default, .Missing, "", .Json},
		{"{\"\\u00e9\\u0061\\u0062c\":1}", {N("\u00e9abc")}, .Default, .Found, "1", .Json},
		{"{\"\xc3\xa9\\u0061bcd\":1}", {N("\u00e9abcd")}, .Default, .Found, "1", .Json},
		{"{\"\xc3\xa9\\u0061bcd\":1}", {N("xabcd")}, .Default, .Missing, "", .Json},
		// Long keys (> 16 B) differing only in middle bytes
		{`{"0123456789abcdefghij":1}`, {N("01234567XXabcdefghij")}, .Default, .Missing, "", .Json},
		{`{"01234567XXabcdefghij":1}`, {N("01234567XXabcdefghij")}, .Default, .Found, "1", .Json},
		{`{"0123456789abcdefghij":1}`, {N("0123456789abcdefghij")}, .Default, .Found, "1", .Json},
		{`{"\u00610123456789abcdefghij":1}`, {N("a0123456789abcdefghij")}, .Default, .Found, "1", .Json},
		{`{"\u00610123456789abcdefghij":1}`, {N("a0123456789abcdefghik")}, .Default, .Missing, "", .Json},
	}
	for c in cases {
		expect_find(t, c)
	}
}

// Every byte is checked for validity, a skipped value's too, unless `stop_early` ends the read at a known answer.
@(test)
find_judges_the_text :: proc(t: ^testing.T) {
	testkit.deadline(t)
	path := []tape.Step{tape.Name("a")}
	f, err := json.find(transmute([]u8)string(`{"a":1,`), path, .Json, {stop_early = true}, {dups = .First})
	testing.expectf(t, err == nil && f.outcome == .Found, "%v %v", f, err)
	faults := [?]struct { src: string, path: []tape.Step, opts: json.Options, kind: tape.Fault_Kind, at: u64 } {
		{`{"a":1,`, path, {dups = .First}, .Truncated, 7},
		{`{"b":[1,2,x],"a":1}`, path, {}, .Bad_Char, 10},
		{`[{"id":1},{"id":2},[x]]`, {tape.Index(0), tape.Name("id")}, {}, .Bad_Char, 20},
	}
	for c in faults {
		_, ferr := json.find(transmute([]u8)c.src, c.path, .Json, {}, c.opts)
		kind, at := fault_of(ferr)
		testing.expectf(t, kind == c.kind && at == c.at, "%q: %v", c.src, ferr)
	}
}

// A path holds any number of steps, a negative index reaches any distance from the end, and skipped containers may nest deep.
@(test)
find_takes_any_path_and_deep_containers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	strings.write_byte(&b, '[')
	for i in 0 ..< 100 { fmt.sbprintf(&b, "%s%d", "," if i > 0 else "", i) }
	strings.write_byte(&b, ']')
	expect_find(t, {strings.to_string(b), {tape.Index(-70)}, .Default, .Found, "30", .Json})
	expect_find(t, {strings.to_string(b), {tape.Index(-101)}, .Default, .Missing, "", .Json})

	deep := strings.concatenate({strings.repeat("[", 70, context.temp_allocator), "7", strings.repeat("]", 70, context.temp_allocator)}, context.temp_allocator)
	ends := make([]tape.Step, 70, context.temp_allocator)
	starts := make([]tape.Step, 70, context.temp_allocator)
	for i in 0 ..< 70 { ends[i], starts[i] = tape.Index(-1), tape.Index(0) }
	expect_find(t, {deep, ends, .Default, .Found, "7", .Json})
	expect_find(t, {deep, starts, .Default, .Found, "7", .Json})
	expect_find(t, {deep, ends[:5], .Default, .Found, deep[5:len(deep) - 5], .Json})

	strings.builder_reset(&b)
	strings.write_byte(&b, '[')
	for i in 0 ..< 200 { fmt.sbprintf(&b, "%s[%d,%d]", "," if i > 0 else "", i, i + 1000) }
	strings.write_byte(&b, ']')
	expect_find(t, {strings.to_string(b), {tape.Index(-1), tape.Index(-1)}, .Default, .Found, "1199", .Json})
	expect_find(t, {strings.to_string(b), {tape.Index(-40), tape.Index(-40)}, .Default, .Missing, "", .Json})
	expect_find(t, {strings.to_string(b), {tape.Index(-40), tape.Index(-2)}, .Default, .Found, "160", .Json})

	// Skipped containers nesting past walk frame depth.
	deep1500 := strings.concatenate({strings.repeat("[", 1500, context.temp_allocator), strings.repeat("]", 1500, context.temp_allocator)}, context.temp_allocator)
	expect_find(t, {strings.concatenate({`{"a":`, deep1500, `,"b":7}`}, context.temp_allocator), {tape.Name("b")}, .Default, .Found, "7", .Json})
	steps := make([]tape.Step, 1200, context.temp_allocator)
	for i in 0 ..< 1200 { steps[i] = tape.Index(-1) }
	inner := strings.concatenate({strings.repeat("[", 1200, context.temp_allocator), "[", deep1500, "],7", strings.repeat("]", 1200, context.temp_allocator)}, context.temp_allocator)
	expect_find(t, {inner, steps[:1200], .Default, .Found, "7", .Json})
	bad := strings.concatenate({`{"a":`, deep1500[:2000], "x", deep1500[2000:], `,"b":7}`}, context.temp_allocator)
	_, err := json.find(transmute([]u8)bad, {tape.Name("b")})
	kind, at := fault_of(err)
	testing.expectf(t, kind == .Bad_Char && at == 2005, "%v", err)
}

// Every element counted from the end is found in arrays of every length around the elements a find reads as they pass.
@(test)
find_takes_every_element_from_the_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for length in 0 ..= 3 * 8 {
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< length {
			if i > 0 { strings.write_byte(&sb, ',') }
			fmt.sbprintf(&sb, `{{"a":%d}}`, i)
		}
		strings.write_byte(&sb, ']')
		src := strings.to_string(sb)
		for back in 1 ..= length + 1 {
			path := []tape.Step{tape.Index(-back), tape.Name("a")}
			if back > length {
				expect_find(t, {src, path, .Default, .Missing, "", .Json})
			} else {
				expect_find(t, {src, path, .Default, .Found, fmt.tprint(length - back), .Json})
				nested := fmt.tprintf("[0,%s]", src)
				expect_find(t, {nested, {tape.Index(-1), tape.Index(-back), tape.Name("a")}, .Default, .Found, fmt.tprint(length - back), .Json})
			}
		}
	}
}

// A scalar answer's node is read by the format's readers.
@(test)
find_answers_read_as_nodes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`{"s":"x\u0041","n":-2.5}`)
	f, _ := json.find(src, {tape.Name("s")})
	buf: [8]u8
	s, ok := tape.node_text(json.as(.Json), src, tape.answer_node(f), buf[:])
	testing.expectf(t, ok && s == "xA", "%q %v", s, ok)

	num_cases := [?]struct { src: string, path: []tape.Step, spec: json.Spec, want: f64 } {
		{`{"s":"x\u0041","n":-2.5}`, {tape.Name("n")}, .Json, -2.5},
		{`[7,{"a":[1,25e-1]}]`, {tape.Index(-1), tape.Name("a"), tape.Index(-1)}, .Json, 2.5},
		{`{a: [.5, 5.]}`, {tape.Name("a"), tape.Index(0)}, .Json5, 0.5},
		{`{a: [.5, 5.]}`, {tape.Name("a"), tape.Index(1)}, .Json5, 5},
	}
	for c in num_cases {
		raw := transmute([]u8)c.src
		ans, _ := json.find(raw, c.path, c.spec)
		num, is_num := tape.node_number(json.as(c.spec), raw, tape.answer_node(ans))
		testing.expectf(t, is_num && transmute(f64)num.bits == c.want, "%q %v: %v", c.src, c.spec, num)
	}
}

// The memory a ring takes is bounded by the number of elements its array has, whatever the text's length or the
// index's reach, and a find frees each block at the size it allocated.
@(test)
find_rings_take_memory_by_elements :: proc(t: ^testing.T) {
	testkit.deadline(t)
	PAD :: 1 << 20
	array :: proc(count: int, element: proc(i: int) -> string) -> string {
		b: strings.Builder
		strings.builder_init(&b, context.temp_allocator)
		strings.write_byte(&b, '[')
		for i in 0 ..< count {
			strings.write_string(&b, "," if i > 0 else "")
			strings.write_string(&b, element(i))
		}
		strings.write_string(&b, strings.repeat(" ", PAD, context.temp_allocator))
		strings.write_byte(&b, ']')
		return strings.to_string(b)
	}
	record :: proc(i: int) -> string { return fmt.tprintf(`{{"x":%d}}`, i) }
	inner :: proc(i: int) -> string { return "[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29]" }
	N :: proc(s: string) -> tape.Step { return tape.Name(s) }
	deep := strings.concatenate({strings.repeat(`{"a":`, 70, context.temp_allocator), "1", strings.repeat("}", 70, context.temp_allocator)}, context.temp_allocator)
	deep_path := make([]tape.Step, 70, context.temp_allocator)
	for &step in deep_path { step = N("a") }
	ENTRY :: size_of(tape.Span_Answer)
	Case :: struct {
		src:     string,
		path:    []tape.Step,
		outcome: tape.Presence,
		text:    string,
		most:    int,
	}
	cases := []Case {
		{array(3, record), {tape.Index(-100000), N("x")}, .Missing, "", 0},
		{array(3, record), {tape.Slice{lo = -100000}, N("x")}, .Found, "0", 0},
		{array(200, record), {tape.Index(-100000), N("x")}, .Missing, "", 2 * 200 * ENTRY},
		{array(200, record), {tape.Index(-150), N("x")}, .Found, "50", 2 * 200 * ENTRY},
		{array(200, record), {tape.Slice{lo = -100000}, N("x")}, .Found, "0", 2 * 200 * ENTRY},
		{array(200, record), {tape.Slice{lo = -150}, N("x")}, .Found, "50", 2 * 200 * ENTRY},
		{array(200, record), {tape.Slice{lo = 0, hi = -100000}, N("x")}, .Missing, "", 2 * 200 * ENTRY},
		{array(100, inner), {tape.Index(-100), tape.Index(-30)}, .Found, "0", 2 * 2 * 100 * ENTRY},
		{array(100, inner), {tape.Index(-90), tape.Index(-20)}, .Found, "10", 2 * 2 * 100 * ENTRY},
		{deep, deep_path, .Found, "1", 70 * (size_of(u64) + 40)},
	}
	for c, i in cases {
		s: Sized
		sized_init(&s)
		allocator := sized_allocator(&s)
		for stop in ([]bool{false, true}) {
			f, err := json.find(transmute([]u8)c.src, c.path, .Json, {stop_early = stop}, allocator = allocator)
			text := c.src[f.lo:f.hi] if f.hi <= u64(len(c.src)) else "?"
			testing.expectf(t, err == nil && f.outcome == c.outcome && (c.text == "" || text == c.text), "case %d stop %v: %v %q, %v", i, stop, f.outcome, text, err)
			testing.expectf(t, s.live == 0 && s.mismatch == 0, "case %d: %d bytes live, %d sizes mismatched", i, s.live, s.mismatch)
			testing.expectf(t, s.peak <= c.most + 64, "case %d: %d bytes held at once, at most %d", i, s.peak, c.most)
		}
		sized_destroy(&s)
	}
}

// Duplicate-key policies and foreign format options are refused consistently across every JSON read, walk, and records path.
@(test)
find_and_reads_option_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`{"a":1,"a":2}`)
	demand, _ := tape.demand_of([][]tape.Step{{tape.Name("a")}}, allocator = context.temp_allocator)
	doc, _ := json.build(src, allocator = context.temp_allocator)
	bad_dups := tape.Error(tape.Bad_Option{"dups"})
	for dups in ([]tape.Duplicates{.Refuse, .All}) {
		_, ferr := json.find(src, []tape.Step{tape.Name("a")}, .Json, {}, {dups = dups})
		_, serr := json.scan(src, &demand, .Json, {}, {dups = dups})
		_, qerr := json.query({doc = &doc}, &demand, {dups = dups})
		testing.expect_value(t, ferr, bad_dups)
		testing.expect_value(t, serr, bad_dups)
		testing.expect_value(t, qerr, bad_dups)
	}
	for dups in tape.Duplicates {
		err := json.validate(src, .Json, {dups = dups})
		r := json.records_open(src, .Lines, .Json, {dups = dups})
		out: [1]tape.Record
		n := json.records_validate(&r, out[:])
		if dups == .Refuse {
			testing.expectf(t, err == bad_dups && n == 0 && r.err == bad_dups, "%v: %v / %d %v", dups, err, n, r.err)
		} else {
			testing.expectf(t, err == nil && n == 0 && r.err == nil && r.index == 1, "%v: %v / %d %v", dups, err, n, r.err)
		}
	}

	// Foreign format options refused everywhere before reading.
	one := transmute([]u8)string(`{"a":1}`)
	want := tape.Error(tape.Bad_Option{"format"})
	opts := json.Options{format = tape.Dsv_Options{delimiter = ';'}}
	testing.expect_value(t, json.validate(one, .Json, opts), want)
	testing.expect_value(t, json.validate(one, .Json, {format = tape.Dsv_Options{}}), want)
	_, berr := json.build(one, .Json, opts)
	testing.expect_value(t, berr, want)
	_, ferr := json.find(one, []tape.Step{tape.Name("a")}, .Json, {}, opts)
	testing.expect_value(t, ferr, want)
	_, serr := json.scan(one, &demand, .Json, {}, opts)
	testing.expect_value(t, serr, want)
	rec := json.records_open(one, .Lines, .Json, opts)
	rec_out: [1]tape.Record
	rec_n := json.records_validate(&rec, rec_out[:])
	testing.expectf(t, rec_n == 0 && rec.err == want, "records: %d %v", rec_n, rec.err)

	other := tape.Format_Options(tape.Dsv_Options{})
	regs: hook.Regs
	h: hook.No_Hooks
	_, werr, _ := json.walk(one, .Json, {format = other}, &h, &regs, hook.no_hook)
	testing.expect_value(t, werr, want)
	pieces := tape.Pieces{allocator = context.allocator}
	testing.expect_value(t, json.validate(one, .Json, {format = other, pieces = &pieces}), want)
	runner: tape.Runner
	_, rberr := json.build(one, .Json, {format = other, runner = &runner})
	testing.expect_value(t, rberr, want)
}

// A key that matches the path's name at its first and last words but not between them is not the member the path takes,
// at every key length where the words do not cover the key, and a key that matches is taken under each policy of
// repeated keys.
@(test)
find_takes_a_key_by_every_byte :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for width in ([]int{1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 24, 40}) {
		name := strings.repeat("k", width, context.temp_allocator)
		near := make([]u8, width, context.temp_allocator)
		copy(near, name)
		near[width / 2] = 'j'
		for dups in ([]tape.Duplicates{.First, .Last, .Group}) {
			src := strings.concatenate({`{"`, string(near), `":1,"`, name, `":2,"`, string(near), `":3,"`, name, `":4}`}, context.temp_allocator)
			text := "4" if dups == .Last else "2"
			expect_find(t, {src, {tape.Name(name)}, dups, .Found, text, .Json})
			nested := strings.concatenate({`{"`, name, `":{"`, string(near), `":5,"`, name, `":6}}`}, context.temp_allocator)
			expect_find(t, {nested, {tape.Name(name), tape.Name(name)}, dups, .Found, "6", .Json})
		}
	}
}
