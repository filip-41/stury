package json_tests

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:testkit"

// The typed read: each field rule, each refusal with its place and path, and who owns what a failed read leaves.

@(private = "file")
Point :: struct {
	x, y: i32,
}

@(private = "file")
Color :: enum u8 {
	Red,
	Green,
	Blue = 7,
}

@(private = "file")
read :: proc(text: string, target: ^$T, spec := json.Spec.Json, r := json.Unmarshal_Options{}, opts := json.Options{}) -> tape.Error {
	return json.unmarshal(transmute([]u8)text, target, spec, r, opts, context.temp_allocator)
}

@(private = "file")
refusal_of :: proc(e: tape.Error) -> json.Typed_Refusal {
	f, is_fault := e.(tape.Fault)
	if !is_fault || f.kind != .Refused || f.rules == nil || f.rules.format != "typed" {
		return .None
	}
	return json.Typed_Refusal(f.detail)
}

@(private = "file")
at_of :: proc(e: tape.Error) -> u64 {
	f, _ := e.(tape.Fault)
	return f.at
}

@(private = "file")
expect_nil :: proc(t: ^testing.T, e: tape.Error, loc := #caller_location) -> bool {
	return testing.expectf(t, e == nil, "got the error %v", e, loc = loc)
}

@(private = "file")
expect_refusal :: proc(t: ^testing.T, e: tape.Error, want: json.Typed_Refusal, loc := #caller_location) -> bool {
	return testing.expectf(t, refusal_of(e) == want, "got %v, want the refusal %v", e, want, loc = loc)
}

@(private = "file")
expect_unmarshal_refusal :: proc(
	t: ^testing.T, text: string, target: ^$T, want: json.Typed_Refusal,
	want_path: []union { int, string } = nil, spec := json.Spec.Json, r := json.Unmarshal_Options{}, opts := json.Options{},
	loc := #caller_location,
) -> tape.Error {
	path := path_in()
	ro := r
	if want_path != nil && ro.path == nil {
		ro.path = &path
	}
	e := read(text, target, spec, ro, opts)
	expect_refusal(t, e, want, loc = loc)
	if want_path != nil {
		testkit.expect_path(t, ro.path[:], want_path, loc = loc)
	}
	return e
}

@(private = "file")
path_in :: proc() -> [dynamic]tape.Step {
	return make([dynamic]tape.Step, context.temp_allocator)
}

@(private = "file")
expect_bad_option :: proc(t: ^testing.T, e: tape.Error, loc := #caller_location) -> (option: string) {
	b, ok := e.(tape.Bad_Option)
	testing.expectf(t, ok, "got %v, want a Bad_Option", e, loc = loc)
	return b.option
}

@(private = "file")
track_init :: proc(track: ^mem.Tracking_Allocator) -> runtime.Allocator {
	mem.tracking_allocator_init(track, context.allocator)
	return mem.tracking_allocator(track)
}

@(private = "file")
expect_no_leaks :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, label := "", loc := #caller_location) {
	testing.expectf(t, len(track.allocation_map) == 0, "%s: %d blocks live", label, len(track.allocation_map), loc = loc)
	testing.expectf(t, len(track.bad_free_array) == 0, "%s: %d bad frees", label, len(track.bad_free_array), loc = loc)
	mem.tracking_allocator_clear(track)
}

@(test)
absent_and_repeated_members :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	p := Point{1, 2}
	expect_nil(t, read(`{"y":5}`, &p))
	testing.expect_value(t, p, Point{1, 5})

	S :: struct {
		a: Point,
		b: []i32,
		c: string,
	}
	s: S
	expect_nil(t, read(`{"c":"x","b":[1],"a":{"x":1},"b":[2,3],"a":{"y":2},"c":"y"}`, &s))
	// A later occurrence replaces the earlier one whole, so `a.x` does not survive.
	testing.expect_value(t, s.a, Point{0, 2})
	testing.expect_value(t, len(s.b), 2)
	testing.expect_value(t, s.b[1], 3)
	testing.expect_value(t, s.c, "y")
}

@(private = "file")
Keyed :: struct {
	a:                        i64,
	eight_ch:                 string,
	nine_char:                i64,
	sixteen_chars_ab:         string,
	seventeen_chars_a:        i64,
	twenty_four_characters_x: string,
	inner:                    Point,
	l:                        []i32,
}

@(private = "file")
KEYED_SHAPES := [?][]string {
	{"a", "eight_ch", "nine_char", "sixteen_chars_ab", "seventeen_chars_a", "twenty_four_characters_x", "inner", "l"},
	{"a", "eight_ch", "unknown_key", "nine_char", "sixteen_chars_ab", "seventeen_chars_a", "twenty_four_characters_x", "inner", "l"},
	{"l", "inner", "twenty_four_characters_x", "seventeen_chars_a", "sixteen_chars_ab", "nine_char", "eight_ch", "a"},
	{"a", "eight_ch", "nine_char", "sixteen_chars_ab", "a", "seventeen_chars_a", "twenty_four_characters_x", "inner", "l"},
	{"a", "nine_char", "seventeen_chars_a", "inner"},
}

@(private = "file")
keyed_text :: proc(n: int, pretty: bool) -> (text: string, objects: []string) {
	b := strings.builder_make(context.temp_allocator)
	spans := make([][2]int, n, context.temp_allocator)
	strings.write_byte(&b, '[')
	for k in 0 ..< n {
		if k > 0 { strings.write_byte(&b, ',') }
		shape := KEYED_SHAPES[0] if k % 7 < 3 else KEYED_SHAPES[k % len(KEYED_SHAPES)]
		from := strings.builder_len(b)
		strings.write_byte(&b, '{')
		for key, i in shape {
			if i > 0 { strings.write_byte(&b, ',') }
			if pretty { strings.write_string(&b, "\n    ") }
			fmt.sbprintf(&b, `"%s":`, key)
			switch key {
			case "inner": fmt.sbprintf(&b, `{{"x":%d,"y":%d}}`, k, -k)
			case "l":     fmt.sbprintf(&b, `[%d,%d]`, k, i)
			case "eight_ch", "sixteen_chars_ab", "twenty_four_characters_x":
				fmt.sbprintf(&b, `"%s%d"`, key[:3], k)
			case:         fmt.sbprintf(&b, `%d`, k * 10 + i)
			}
		}
		strings.write_byte(&b, '}')
		spans[k] = {from, strings.builder_len(b)}
	}
	strings.write_byte(&b, ']')
	text = strings.to_string(b)
	objects = make([]string, n, context.temp_allocator)
	for span, k in spans { objects[k] = text[span[0]:span[1]] }
	return
}

@(private = "file")
keyed_equal :: proc(x, y: Keyed) -> bool {
	if len(x.l) != len(y.l) { return false }
	for v, i in x.l {
		if y.l[i] != v { return false }
	}
	return x.a == y.a && x.eight_ch == y.eight_ch && x.nine_char == y.nine_char && x.sixteen_chars_ab == y.sixteen_chars_ab && x.seventeen_chars_a == y.seventeen_chars_a && x.twenty_four_characters_x == y.twenty_four_characters_x && x.inner == y.inner
}

// The objects of a long array read as each reads alone, where the walk matches their keys in the gaps it learned from
// the objects before: keys of each length class, a key the type lacks, members out of order, repeated and absent.
@(test)
keys_matched_in_gaps_read_as_an_object_alone :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for pretty in ([]bool{false, true}) {
		text, objects := keyed_text(96, pretty)
		for dups in ([]tape.Duplicates{.Last, .First}) {
			all: []Keyed
			if !expect_nil(t, read(text, &all, opts = {dups = dups})) || !testing.expect_value(t, len(all), len(objects)) {
				continue
			}
			for o, k in objects {
				alone: Keyed
				expect_nil(t, read(o, &alone, opts = {dups = dups}))
				testing.expectf(t, keyed_equal(all[k], alone), "object %d (pretty %v, %v): %v, alone %v", k, pretty, dups, all[k], alone)
			}
		}
	}
}

@(private = "file")
Nest :: struct {
	s: string,
	l: []string,
	d: [dynamic]string,
	m: map[string][]string,
	p: ^Nest,
	u: union {
		string,
		[]string,
	},
	o: Maybe([]string),
	a: [2]string,
}

@(private = "file")
Nests :: struct {
	n:    Nest,
	list: []Nest,
	m:    map[string]Nest,
	x:    string,
}

@(private = "file")
free_nest :: proc(n: ^Nest, text: []u8, allocator: runtime.Allocator) {
	context.allocator = allocator
	free_text :: proc(s: string, text: []u8) {
		if uintptr(raw_data(s)) - uintptr(raw_data(text)) >= uintptr(len(text)) {
			delete(s)
		}
	}
	free_list :: proc(l: []string, text: []u8) {
		for s in l { free_text(s, text) }
		delete(l)
	}
	free_text(n.s, text)
	free_list(n.l, text)
	free_list(n.d[:], text)
	for k, v in n.m {
		free_text(k, text)
		free_list(v, text)
	}
	delete(n.m)
	if n.p != nil {
		free_nest(n.p, text, allocator)
		free(n.p)
	}
	switch u in n.u {
	case string:   free_text(u, text)
	case []string: free_list(u, text)
	}
	if o, ok := n.o.?; ok { free_list(o, text) }
	for s in n.a { free_text(s, text) }
}

// A repeat under `.Last` frees what the value it replaces holds, at every depth and in every container, and nothing
// the target held: a read and a free of what it gave leave nothing allocated and free no block twice.
@(test)
a_repeat_frees_what_it_replaces :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	alloc := track_init(&track)
	defer mem.tracking_allocator_destroy(&track)
	nest := `{"s":"ab","l":["c","d\n"],"d":["e"],"m":{"k":["f"],"k":["g\t"]},"p":{"s":"h","p":{"l":["i"],"l":["j"]},"p":{"s":"k"}},"u":"l","u":["m"],"o":["n"],"a":["o","p"],"s":"q","l":["r"],"d":["s"],"o":["t"],"a":["u","v"],"m":{"v":["w"]}}`
	text := transmute([]u8)strings.concatenate({`{"n":`, nest, `,"list":[`, nest, `,{"p":{"p":{"s":"x"}},"p":{"m":{"y":["z"],"y":["za"]}}}],"m":{"k":`, nest, `,"k":`, nest, `},"x":"zb","n":`, nest, `,"x":"zc","list":[`, nest, `],"m":{"j":{"s":"zd"},"j":{"s":"ze"}}}`}, context.temp_allocator)
	plan, err := json.plan_make(Nests, allocator = context.temp_allocator)
	expect_nil(t, err)
	for borrow in ([]bool{false, true}) {
		got: Nests
		expect_nil(t, json.unmarshal(text, &got, read = {borrow_strings = borrow, plan = &plan}, allocator = alloc))
		testing.expect_value(t, got.n.s, "q")
		testing.expect_value(t, got.x, "zc")
		testing.expect_value(t, len(got.list), 1)
		testing.expect_value(t, got.m["j"].s, "ze")
		spans := text if borrow else nil
		free_nest(&got.n, spans, alloc)
		for &n in got.list { free_nest(&n, spans, alloc) }
		delete(got.list, alloc)
		for k, &v in got.m {
			if !borrow { delete(k, alloc) }
			free_nest(&v, spans, alloc)
		}
		delete(got.m)
		if !borrow { delete(got.x, alloc) }
		expect_no_leaks(t, &track, "borrow")
	}
	// A value the target held stays allocated, and what the read put in it is freed.
	kept, pointee := strings.clone("kept", alloc), new(Nest, alloc)
	got := Nests{x = "literal", n = {s = kept, p = pointee}}
	got.m = make(map[string]Nest, alloc)
	got.m["held"] = {s = "literal"}
	expect_nil(t, json.unmarshal(transmute([]u8)string(`{"n":{"l":["a"],"p":{"s":"b"}},"n":{"l":["c"]},"m":{"held":{"s":"d"},"held":{"s":"e"},"new":{"s":"f"},"new":{"s":"g"}}}`), &got, read = {plan = &plan}, allocator = alloc))
	testing.expect_value(t, got.n.l[0], "c")
	testing.expect_value(t, got.m["held"].s, "e")
	testing.expect_value(t, got.m["new"].s, "g")
	testing.expect_value(t, got.x, "literal")
	testing.expect(t, raw_data(got.n.s) == raw_data(kept) && got.n.p == pointee)
	testing.expect_value(t, pointee.s, "")
	free(pointee, alloc)
	delete(kept, alloc)
	delete(got.n.l[0], alloc)
	delete(got.n.l, alloc)
	for k, v in got.m {
		if k != "held" { delete(k, alloc) }
		delete(v.s, alloc)
	}
	delete(got.m)
	expect_no_leaks(t, &track, "target-held")
}

// A repeat into a pointee or a map the target held frees what the read put there and sets back what the target held:
// the pointee's bytes, and the map's entries, the target's own kept and the read's taken out.
@(test)
a_repeat_into_a_block_the_target_held_keeps_the_targets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	context.allocator = track_init(&track)
	defer mem.tracking_allocator_destroy(&track)
	Held :: struct {
		p: ^Nest,
		m: map[string]string,
	}
	texts := [?]struct {
		text:   string,
		s:      string,
		listed: bool,
		m:      string,
	} {
		{`{"p":{"s":"x","s":"y"}}`, "y", true, "k0=v0"},
		{`{"p":{"s":"x","l":["a"]},"p":{"s":"y"}}`, "y", true, "k0=v0"},
		{`{"p":{"s":"x","l":["a"]},"p":{"d":["b"]}}`, "own", true, "k0=v0"},
		{`{"m":{"a":"1","b":"2"},"m":{"a":"3"}}`, "own", true, "a=3 k0=v0"},
		{`{"m":{"k0":"x","b":"2"},"m":{"c":"4"}}`, "own", true, "c=4 k0=v0"},
		{`{"m":{"k0":"x"},"p":{"s":"z"},"m":{"k0":"y","e":"5"},"p":null,"p":{}}`, "own", true, "e=5 k0=y"},
	}
	for c in texts {
		own, list := strings.clone("own"), make([]string, 1)
		list[0] = strings.clone("listed")
		pointee := new(Nest)
		pointee.s, pointee.l = own, list
		k0, v0 := strings.clone("k0"), strings.clone("v0")
		got := Held{p = pointee}
		got.m = make(map[string]string)
		got.m[k0] = v0
		expect_nil(t, json.unmarshal(transmute([]u8)c.text, &got))
		testing.expectf(t, got.p == pointee && pointee.s == c.s && raw_data(pointee.l) == raw_data(list) == c.listed, "%s: %v", c.text, pointee^)
		keys := make([dynamic]string, context.temp_allocator)
		for k, v in got.m {
			append(&keys, strings.concatenate({k, "=", v}, context.temp_allocator))
		}
		slice.sort(keys[:])
		testing.expectf(t, strings.join(keys[:], " ", context.temp_allocator) == c.m, "%s: %v", c.text, got.m)
		if raw_data(pointee.s) != raw_data(own) { delete(pointee.s) }
		if raw_data(pointee.l) != raw_data(list) { delete(pointee.l) }
		for e in pointee.d { delete(e) }
		delete(pointee.d)
		for k, v in got.m {
			if raw_data(k) != raw_data(k0) { delete(k) }
			if raw_data(v) != raw_data(v0) { delete(v) }
		}
		delete(got.m)
		delete(k0)
		delete(v0)
		delete(list[0])
		delete(list)
		delete(own)
		free(pointee)
		free_all(context.temp_allocator)
		expect_no_leaks(t, &track, c.text)
	}
}

@(test)
first_occurrence_is_kept_and_later_ones_judged_by_syntax_only :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		a: Point,
		m: map[string]i32,
		n: i32,
	}
	opts := json.Options{dups = .First}
	s: S
	expect_nil(t, read(`{"n":1,"a":{"x":1},"m":{"k":1,"k":2},"a":{"y":2},"n":2}`, &s, opts = opts))
	testing.expect_value(t, s.a, Point{1, 0})
	testing.expect_value(t, s.n, 1)
	testing.expect_value(t, s.m["k"], 1)
	s = {}
	expect_nil(t, read(`{"n":1,"n":"no","a":{"x":2},"a":{"x":"y"},"a":[1]}`, &s, opts = opts))
	testing.expect_value(t, s.n, 1)
	testing.expect_value(t, s.a.x, 2)
	text := `{"n":1,"n":01}`
	testing.expect_value(t, read(text, &s, opts = opts), json.validate(transmute([]u8)text))
}

// Under `.Refuse` the read judges each object's keys in its walk, with no document: a repeat refuses as a build refuses
// it, in a value the read passes, past a refusal and before a later fault, and a fault before the repeat wins.
@(test)
refuse_duplicates_judges_the_keys_in_the_walk :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		a: i32,
		l: []Point,
		m: map[string]i32,
	}
	opts := json.Options{dups = .Refuse}
	wide := strings.builder_make(context.temp_allocator)
	strings.write_string(&wide, `{"m":{`)
	for i in 0 ..< 40 { fmt.sbprintf(&wide, `"k%d":%d,`, i, i) }
	strings.write_string(&wide, `"k17":1}}`)
	texts := []string {
		`{"a":{"b":1,"b":2}}`,
		`{"a":"x","a":2}`,
		`{"a":1,"skipped":{"k":1,"k":2},"l":[]}`,
		`{"l":[{"x":1,"y":2},{"x":1,"x":3}]}`,
		`{"a":"no","z":{"q":1,"q":2}}`,
		`{"a":1,"z":{"q":1,"q":2},"a":01}`,
		`{"a":01,"z":{"q":1,"q":2}}`,
		`{"z":{"q":1,"\u0071":2}}`,
		`{"z":[{"q":1},{"q":1}],"m":{"a":1,"b":2,"a":3}}`,
		`{"x":1,"y":2}`,
		`{"a":1,"l":[{"x":1,"y":2}]`,
		strings.to_string(wide),
	}
	for text in texts {
		_, built := json.build(transmute([]u8)text, opts = opts, allocator = context.temp_allocator)
		s: S
		e := read(text, &s, opts = opts)
		if built == nil {
			testing.expectf(t, refusal_of(e) != .None || e == nil, "%s: %v", text, e)
		} else {
			testing.expectf(t, e == built, "%s: %v, the build's %v", text, e, built)
		}
	}
	// Exact Duplicate_Key byte offsets inside skipped value and list, plus clean accept.
	dup_offsets := [?]struct { text: string, at: u64 } {
		{`{"a":1,"skipped":{"k":1,"k":2},"l":[]}`, 24},
		{`{"l":[{"x":1,"y":2},{"x":1,"x":3}]}`, 27},
	}
	for c in dup_offsets {
		s: S
		f, _ := read(c.text, &s, opts = opts).(tape.Fault)
		testing.expect_value(t, f.kind, tape.Fault_Kind.Duplicate_Key)
		testing.expect_value(t, f.at, c.at)
	}
	ok_s: S
	expect_nil(t, read(`{"l":[{"x":1,"y":2}]}`, &ok_s, opts = opts))
	testing.expect_value(t, len(ok_s.l), 1)

	// The read needs no document, so a budget a document passes still reads it.
	text := strings.builder_make(context.temp_allocator)
	strings.write_byte(&text, '[')
	for i in 0 ..< 100_000 {
		strings.write_string(&text, `{"x":1,"y":2},` if i < 99_999 else `{"x":1,"y":2}]`)
	}
	src := transmute([]u8)strings.to_string(text)
	budget := json.Options{dups = .Refuse, budget = {memory = 2 << 20}}
	_, built := json.build(src, opts = budget, allocator = context.temp_allocator)
	testing.expect(t, built != nil)
	points: []Point
	expect_nil(t, read(string(src), &points, opts = budget))
	testing.expect_value(t, len(points), 100_000)
}

@(test)
option_and_target_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	p: Point
	for policy in ([]tape.Duplicates{.All, .Group}) {
		testing.expect_value(t, expect_bad_option(t, read(`{"x":1}`, &p, opts = {dups = policy})), "dups")
	}
	var: ^Point
	testing.expect_value(t, expect_bad_option(t, read(`{}`, var)), "target")
	testing.expect_value(t, expect_bad_option(t, read(`{}`, &p, opts = {format = tape.Dsv_Options{}})), "format")

	// `unmarshal` with a runner must still refuse foreign `Options.format` on the parallel path.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 256 {
		if i > 0 { strings.write_byte(&sb, ',') }
		strings.write_string(&sb, `{"x":1,"y":2}`)
	}
	strings.write_byte(&sb, ']')
	runner := tape.Runner{threads = 2}
	out: []Point
	err := json.unmarshal(transmute([]u8)strings.to_string(sb), &out, .Json, {}, {runner = &runner, format = tape.Dsv_Options{}}, context.temp_allocator)
	testing.expect_value(t, expect_bad_option(t, err), "format")
}

@(private = "file")
Many :: struct {
	m0, m1, m2, m3, m4, m5, m6, m7, m8, m9:           i32,
	m10, m11, m12, m13, m14, m15, m16, m17, m18, m19: i32,
	m20, m21, m22, m23, m24, m25, m26, m27, m28, m29: i32,
	m30, m31, m32, m33, m34, m35, m36, m37, m38, m39: i32,
	m40, m41, m42, m43, m44, m45, m46, m47, m48, m49: i32,
	m50, m51, m52, m53, m54, m55, m56, m57, m58, m59: i32,
	m60, m61, m62, m63, m64, m65, m66, m67, m68, m69: i32,
}

@(private = "file")
Many_Required :: struct {
	m0, m1, m2, m3, m4, m5, m6, m7, m8, m9: i32 `json:",required"`,
	m10, m11, m12, m13, m14, m15, m16, m17, m18, m19: i32 `json:",required"`,
	m20, m21, m22, m23, m24, m25, m26, m27, m28, m29: i32 `json:",required"`,
	m30, m31, m32, m33, m34, m35, m36, m37, m38, m39: i32 `json:",required"`,
	m40, m41, m42, m43, m44, m45, m46, m47, m48, m49: i32 `json:",required"`,
	m50, m51, m52, m53, m54, m55, m56, m57, m58, m59: i32 `json:",required"`,
	m60, m61, m62, m63, m64, m65, m66, m67, m68, m69: i32 `json:",required"`,
}

@(private = "file")
reversed_members :: proc(tail: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '{')
	for i := 69; i >= 0; i -= 1 {
		fmt.sbprintf(&b, `"m%d":%d`, i, i)
		if i != 0 { strings.write_byte(&b, ',') }
	}
	strings.write_string(&b, tail)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(test)
members_past_62_and_tracked_word :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	text := reversed_members(`,"m65":-65,"m3":-3,"m69":-69`)
	last: Many
	expect_nil(t, read(text, &last))
	testing.expect_value(t, last.m0, 0)
	testing.expect_value(t, last.m62, 62)
	testing.expect_value(t, last.m63, 63)
	testing.expect_value(t, last.m65, -65)
	testing.expect_value(t, last.m69, -69)
	testing.expect_value(t, last.m3, -3)
	first: Many
	expect_nil(t, read(text, &first, opts = {dups = .First}))
	testing.expect_value(t, first.m65, 65)
	testing.expect_value(t, first.m69, 69)
	testing.expect_value(t, first.m3, 3)
	testing.expect_value(t, first.m0, 0)
	// A repeat of the wrong class past the 62nd member is skipped under `.First` and refused under `.Last`.
	wrong := reversed_members(`,"m68":"no"`)
	skipped: Many
	expect_nil(t, read(wrong, &skipped, opts = {dups = .First}))
	testing.expect_value(t, skipped.m68, 68)
	refused: Many
	expect_unmarshal_refusal(t, wrong, &refused, .Expected_Integer)

	// Struct past tracked word starts with no repeats across array elements.
	many_arr: []Many
	expect_nil(t, read(`[{"m64":1,"m64":2},{"m64":3}]`, &many_arr, opts = {dups = .First}))
	testing.expect_value(t, many_arr[0].m64, 1)
	testing.expect_value(t, many_arr[1].m64, 3)

	// Struct with Point fields past the 63rd bit, including a required tail field.
	W :: struct {
		f0, f1, f2, f3, f4, f5, f6, f7, f8, f9: i32,
		g0, g1, g2, g3, g4, g5, g6, g7, g8, g9: i32,
		h0, h1, h2, h3, h4, h5, h6, h7, h8, h9: i32,
		i0, i1, i2, i3, i4, i5, i6, i7, i8, i9: i32,
		j0, j1, j2, j3, j4, j5, j6, j7, j8, j9: i32,
		k0, k1, k2, k3, k4, k5, k6, k7, k8, k9: i32,
		l0, l1, l2:                             i32,
		last:                                   Point,
		tail:                                   Point `json:"tail,required"`,
	}
	w: W
	expect_nil(t, read(`{"last":{"x":1},"f0":1,"tail":{"x":2},"last":{"y":3}}`, &w))
	testing.expect_value(t, w.last, Point{0, 3})
	testing.expect_value(t, w.tail.x, 2)
	w = {}
	expect_unmarshal_refusal(t, `{"f0":1,"last":{}}`, &w, .Missing_Field, {"tail"})

	// Required members in any order past the 63rd bit.
	req_text := reversed_members("")
	v: Many_Required
	expect_nil(t, read(req_text, &v))
	testing.expect_value(t, v.m0, 0)
	testing.expect_value(t, v.m69, 69)
	for name in ([]string{"m69", "m64", "m0"}) {
		needle := fmt.tprintf(`"%s":%s,`, name, name[1:]) if name != "m0" else `,"m0":0`
		at := strings.index(req_text, needle)
		without := strings.concatenate({req_text[:at], req_text[at + len(needle):]}, context.temp_allocator)
		mr: Many_Required
		expect_unmarshal_refusal(t, without, &mr, .Missing_Field, {name})
	}
	again: Many_Required
	expect_nil(t, read(reversed_members(`,"m66":-1`), &again))
	testing.expect_value(t, again.m66, -1)
}

@(test)
tags_flatten_and_rename :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Base :: struct {
		base_id: i32,
	}
	S :: struct {
		using base: Base,
		long_name:  i32,
		out:        i32 `json:"-"`,
		shared:     i32 `stury:"common"`,
		own:        i32 `json:"mine"`,
	}
	s: S
	expect_nil(t, read(`{"base_id":1,"long_name":2,"out":3,"common":4,"mine":5}`, &s))
	testing.expect_value(t, s, S{base = {1}, long_name = 2, shared = 4, own = 5})

	plan, err := json.plan_make(S, {rename = .Camel}, context.temp_allocator)
	expect_nil(t, err)
	defer json.plan_destroy(&plan)
	s = {}
	expect_nil(t, read(`{"baseId":1,"longName":2,"long_name":9}`, &s, r = {plan = &plan}))
	testing.expect_value(t, s.long_name, 2)
	testing.expect_value(t, s.base_id, 1)
}

@(test)
plan_option_and_type_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Bad :: struct { a: i32 `json:"a,nonsense"` }
	Clash :: struct { a: i32 `json:"same"`, b: i32 `json:"same"` }
	Leaf :: struct { f: proc() }
	Mid :: struct { leaf: Leaf }
	Top :: struct { top: Mid }
	Arm :: struct { u: union { proc() } }
	Any_Field :: struct { a: any }
	Esc_Bad :: struct { a: proc() `json:"al\pha"` }
	Esc_Clash :: struct { a: i32 `json:"al\pha"`, b: i32 `json:"al\pha"` }
	Empty :: struct {}
	Bits :: bit_field u8 { a: u8 | 8 }

	// Poisoned allocator verifies error option names outlive the freed plan.
	poison := testkit.Poisoning{backing = context.temp_allocator}
	poisoned := testkit.poisoning_allocator(&poison)
	named_cases := [?]struct { T: typeid, want: string } {
		{Bad, "a"},
		{Clash, "b"},
		{Top, "f"},
		{Arm, "type"},
		{proc(), "type"},
		{Esc_Bad, "a"},
		{Esc_Clash, "b"},
	}
	for c in named_cases {
		_, e := typed.plan_make(c.T, "json", allocator = poisoned)
		testing.expect_value(t, expect_bad_option(t, e), c.want)
	}

	// Refused types table (including unions with two arms of one class, empty-element containers, any, etc.).
	refused := []typeid {
		union { i32, f64 }, union { Point, map[string]i32 },
		[]Empty, [dynamic]Empty, [2]Empty, rawptr, Maybe(rawptr), []Maybe(rawptr), [^]i32, proc(), typeid, Bits, #simd[4]f32,
		matrix[2, 2]f32, complex64, quaternion256, cstring, any, string16, #soa[]Point, [dynamic; 2]i32,
	}
	for T in refused {
		_, e := typed.plan_make(T, "json", allocator = context.temp_allocator)
		testing.expectf(t, e != nil, "%v is taken", T)
	}
	_, me := json.plan_make(map[string]Empty, allocator = context.temp_allocator)
	expect_nil(t, me)

	// Direct unmarshal into `any` and struct holding `any` are refused.
	for text in ([?]string{`{"a":[1,"s"]}`, `null`, `1`}) {
		v: any
		expect_bad_option(t, read(text, &v))
	}
	af: Any_Field
	testing.expect_value(t, expect_bad_option(t, read(`{"a":1}`, &af)), "a")

	// A plan for another type (or pointer to it) is refused.
	plan, err := json.plan_make(Point, allocator = context.temp_allocator)
	expect_nil(t, err)
	defer json.plan_destroy(&plan)
	wrong: Color
	testing.expect_value(t, expect_bad_option(t, read(`{}`, &wrong, r = {plan = &plan})), "plan")
	var: ^Point
	testing.expect_value(t, expect_bad_option(t, read(`{}`, &var, r = {plan = &plan})), "plan")
	p: Point
	expect_nil(t, read(`{"x":4}`, &p, r = {plan = &plan}))
	testing.expect_value(t, p.x, 4)

	// A refused plan or one-shot read leaves nothing allocated.
	track: mem.Tracking_Allocator
	alloc := track_init(&track)
	defer mem.tracking_allocator_destroy(&track)
	Refused_Plan :: struct {
		u:    union { i32, string },
		bad:  rawptr,
		need: i32 `json:",required"`,
	}
	_, pe := json.plan_make(Refused_Plan, allocator = alloc)
	testing.expect_value(t, expect_bad_option(t, pe), "bad")
	expect_no_leaks(t, &track, "refused plan")
	rp: Refused_Plan
	ue := json.unmarshal(transmute([]u8)string(`{}`), &rp, allocator = alloc)
	testing.expect_value(t, expect_bad_option(t, ue), "bad")
	expect_no_leaks(t, &track, "refused one-shot")
}

@(test)
refusal_places_and_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		l: []Point,
		m: map[string]Point,
	}
	s: S
	path := path_in()
	e := read(`{"l":[{"x":1},{"y":"no"}]}`, &s, r = {path = &path})
	testkit.expect_typed_refusal(t, e, .Expected_Integer, 19)
	testkit.expect_path(t, path[:], {"l", 1, "y"})

	src := `{"m":{"key":{"x":300000000000}}}`
	s = {}
	clear(&path)
	e = read(src, &s, r = {path = &path})
	testkit.expect_typed_refusal(t, e, .Above_Maximum, 17)
	testkit.expect_path(t, path[:], {"m", "key", "x"})
	buf: [128]u8
	testing.expect_value(t, tape.error_message(buf[:], e, transmute([]u8)src), "1:18: Number above the type's maximum")

	// Refusal inside struct in list in map has the whole path; success leaves path empty.
	Item :: struct { id: i32, tags: [2]string }
	Bag :: struct { by_name: map[string][]Item }
	bag_text := `{"by_name":{"a":[{"id":1,"tags":["p","q"]}],"bé":[{"id":2,"tags":["p","q"]},{"id":3,"tags":["p"]}]}}`
	bag: Bag
	e = expect_unmarshal_refusal(t, bag_text, &bag, .Too_Few, {"by_name", "bé", 1, "tags"})
	testing.expect_value(t, bag_text[at_of(e)], u8(']'))
	good: Bag
	clear(&path)
	expect_nil(t, read(`{"by_name":{"a":[{"id":1,"tags":["p","q"]}]}}`, &good, r = {path = &path}))
	testing.expect_value(t, len(path), 0)

	// Deep 10-level array path is kept whole.
	deep_v: [][][][][][][][][][]i32
	clear(&path)
	expect_refusal(t, read(`[[[[[[[[[["no"]]]]]]]]]]`, &deep_v, r = {path = &path}), .Expected_Integer)
	testing.expect_value(t, len(path), 10)
	for step in path { testing.expect_value(t, step, tape.Step(tape.Index(0))) }

	// Missing member keeps the path to its struct, placed at the closing brace.
	In :: struct { b: i32 `json:",required"` }
	Out :: struct { a: In }
	o: Out
	clear(&path)
	e = read(`{"a":{}}`, &o, r = {path = &path})
	testkit.expect_typed_refusal(t, e, .Missing_Field, 6)
	testkit.expect_path(t, path[:], {"a", "b"})

	// Required struct inside a list inside a required struct.
	Leaf :: struct { x: i32 `json:",required"` }
	Mid :: struct { leaves: []Leaf `json:",required"`, tag: string }
	Top :: struct { mids: []Mid `json:",required"` }
	top: Top
	expect_nil(t, read(`{"mids":[{"leaves":[{"x":1},{"x":2}],"tag":"a"},{"leaves":[],"tag":"b"}]}`, &top))
	testing.expect_value(t, len(top.mids), 2)
	testing.expect_value(t, top.mids[0].leaves[1].x, 2)
	req_cases := [?]struct { text: string, path: []union { int, string } } {
		{`{"mids":[{"leaves":[{"x":1},{}]}]}`, {"mids", 0, "leaves", 1, "x"}},
		{`{"mids":[{"tag":"a"}]}`, {"mids", 0, "leaves"}},
		{`{}`, {"mids"}},
	}
	for c in req_cases {
		w: Top
		expect_unmarshal_refusal(t, c.text, &w, .Missing_Field, c.path)
	}
}

@(test)
a_syntax_fault_is_the_validate_error_even_after_a_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	p: Point
	for text in ([]string{`{"x":1,}`, `{"x":"no","y":01}`, `{"x":"no"} 7`, `{"x":300000000000,"y":[}`, `{"x":"no"`}) {
		want := json.validate(transmute([]u8)text)
		testing.expectf(t, want != nil, "%s: validate accepts it", text)
		testing.expect_value(t, read(text, &p), want)
	}
	path := path_in()
	e := read(`{"x":"no","y":01}`, &p, r = {path = &path})
	testing.expect_value(t, refusal_of(e), json.Typed_Refusal.None)
}

@(test)
numbers_at_each_width_and_json5_non_finite :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		a: i8,
		b: u8,
		c: i64,
		d: u64,
		e: f32,
		f: f64,
	}
	s: S
	expect_nil(t, read(`{"a":-128,"b":255,"c":-9223372036854775808,"d":18446744073709551615,"e":0.1,"f":-0}`, &s))
	testing.expect_value(t, s.a, -128)
	testing.expect_value(t, s.b, 255)
	testing.expect_value(t, s.c, min(i64))
	testing.expect_value(t, s.d, max(u64))
	testing.expect_value(t, s.e, 0.1)
	testing.expect_value(t, transmute(u64)s.f, u64(1) << 63)

	width_refusals := [?]struct { text: string, want: json.Typed_Refusal } {
		{`{"a":128}`, .Above_Maximum},
		{`{"b":-1}`, .Below_Minimum},
		{`{"c":9223372036854775808}`, .Above_Maximum},
		{`{"d":18446744073709551616}`, .Above_Maximum},
		{`{"f":1e400}`, .Above_Maximum},
		{`{"e":1e39}`, .Above_Maximum},
		{`{"a":1.0}`, .Expected_Integer},
		{`{"a":null}`, .Expected_Integer},
		{`{"e":"1"}`, .Expected_Number},
	}
	for c in width_refusals {
		expect_unmarshal_refusal(t, c.text, &s, c.want)
	}

	// JSON5 non-finite floats and overflow refusals.
	F :: struct { f: f64, g: f32 }
	fl: F
	expect_nil(t, read(`{f: -Infinity, g: Infinity}`, &fl, .Json5))
	testing.expect_value(t, fl.f, math.inf_f64(-1))
	testing.expect_value(t, fl.g, math.inf_f32(1))
	expect_nil(t, read(`{f: NaN, g: -NaN}`, &fl, .Json5))
	testing.expect(t, math.is_nan(fl.f) && math.is_nan(f64(fl.g)))
	for text in ([]string{`{f: 1e400}`, `{g: 1e39}`, `{g: 0xffffffffffffffffffffffffffffffffffff}`}) {
		expect_unmarshal_refusal(t, text, &fl, .Above_Maximum, spec = .Json5)
	}
}

@(test)
lists_arrays_and_their_lengths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		a: [2]i32,
		f: [dynamic]i32,
		d: [dynamic]string,
	}
	s: S
	expect_nil(t, read(`{"a":[1,2],"f":[3],"d":["x","y"]}`, &s))
	testing.expect_value(t, s.a, [2]i32{1, 2})
	testing.expect_value(t, len(s.f), 1)
	testing.expect_value(t, s.f[0], 3)
	testing.expect_value(t, s.d[1], "y")
	expect_unmarshal_refusal(t, `{"a":[1]}`, &s, .Too_Few)
	expect_unmarshal_refusal(t, `{"a":[1,2,3]}`, &s, .Too_Many)
	expect_nil(t, read(`{"f":[1,2,3]}`, &s))
	testing.expect_value(t, len(s.f), 3)
	one: [1]string
	testkit.expect_typed_refusal(t, read(`["a","b"]`, &one), .Too_Many, 5)
	Weekday :: enum u8 { Mon, Tue }
	days: [Weekday]i32
	expect_nil(t, read(`[1,2]`, &days))
	testing.expect_value(t, days[.Tue], 2)
	expect_unmarshal_refusal(t, `[1]`, &days, .Too_Few)
}

@(test)
enums_bit_sets_and_map_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		e:  Color,
		s:  bit_set[Color; u8],
		b:  bit_set[0 ..< 10],
		mi: map[i16]bool,
		me: map[Color]bool,
	}
	s: S
	expect_nil(t, read(`{"e":"Blue","s":["Red","Blue"],"b":[1,9],"mi":{"-3":true},"me":{"Green":true}}`, &s))
	testing.expect_value(t, s.e, Color.Blue)
	testing.expect(t, .Blue in s.s && .Green not_in s.s)
	testing.expect(t, 9 in s.b)
	testing.expect(t, s.mi[-3])
	testing.expect(t, s.me[.Green])
	refusals := [?]struct { text: string, want: json.Typed_Refusal } {
		{`{"e":"Pink"}`, .Not_A_Member},
		{`{"e":1}`, .Expected_Name},
		{`{"b":[10]}`, .Above_Maximum},
		{`{"b":[99999999999999999999]}`, .Above_Maximum},
		{`{"b":[1.0]}`, .Expected_Integer},
		{`{"mi":{"x":true}}`, .Expected_Integer},
	}
	for c in refusals { expect_unmarshal_refusal(t, c.text, &s, c.want) }
	narrow: map[i8]i32
	expect_unmarshal_refusal(t, `{"300":1}`, &narrow, .Above_Maximum)
	ints, err := json.plan_make(Color, {enums = .Int}, context.temp_allocator)
	expect_nil(t, err)
	defer json.plan_destroy(&ints)
	c: Color
	expect_nil(t, read(`7`, &c, r = {plan = &ints}))
	testing.expect_value(t, c, Color.Blue)
	expect_unmarshal_refusal(t, `3`, &c, .Not_A_Member, r = {plan = &ints})

	// Wide bit_set (u128) + required/omitempty/omitunset tag combination.
	Wide_Bits :: struct { b: bit_set[0 ..= 127; u128] }
	w: Wide_Bits
	expect_nil(t, read(`{"b":[0,127]}`, &w))
	testing.expect_value(t, w.b, bit_set[0 ..= 127; u128]{0, 127})
	Flags :: struct { a: i32 `json:"a,required,omitempty,omitunset"` }
	fl: Flags
	expect_nil(t, read(`{"a":1}`, &fl))
	testing.expect_value(t, fl.a, 1)
	expect_unmarshal_refusal(t, `{}`, &fl, .Missing_Field)

	// Enum map key past i64 is refused; valid negative i64 enum key accepted.
	E64 :: enum i64 { A = -1 }
	eplan, eperr := json.plan_make(map[E64]i32, {enums = .Int}, context.temp_allocator)
	expect_nil(t, eperr)
	em: map[E64]i32
	testing.expect(t, refusal_of(read(`{"18446744073709551615":1}`, &em, r = {plan = &eplan})) != .None)
	expect_nil(t, read(`{"-1":1}`, &em, r = {plan = &eplan}))
	testing.expect_value(t, em[.A], 1)
}

@(test)
pointers_and_maybes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		p: ^Point,
		l: ^[]i32,
		m: Maybe(i32),
	}
	held := Point{1, 2}
	s := S{p = &held}
	expect_nil(t, read(`{"p":{"y":9},"l":[1,2],"m":4}`, &s))
	testing.expect(t, s.p == &held)
	testing.expect_value(t, held, Point{1, 9})
	testing.expect_value(t, len(s.l^), 2)
	testing.expect_value(t, s.m.?, 4)
	expect_nil(t, read(`{"p":null,"m":null}`, &s))
	testing.expect(t, s.p == nil && s.m == nil)
	fresh: S
	expect_nil(t, read(`{"p":{"x":3}}`, &fresh))
	testing.expect(t, fresh.p != nil && fresh.p.x == 3)
}

@(test)
unions_by_class :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	U :: union { i64, string, []i32 }
	us: []U
	expect_nil(t, read(`[1,"s",[2],null]`, &us))
	testing.expect_value(t, us[0].(i64), 1)
	testing.expect_value(t, us[1].(string), "s")
	testing.expect_value(t, us[2].([]i32)[0], 2)
	testing.expect(t, us[3] == nil)
	expect_unmarshal_refusal(t, `[true]`, &us, .No_Arm)
	expect_unmarshal_refusal(t, `[{"a":1}]`, &us, .No_Arm)
	B :: union { bool, Point, f64 }
	bs: []B
	expect_nil(t, read(`[true,{"x":1},2.5]`, &bs))
	testing.expect_value(t, bs[0].(bool), true)
	testing.expect_value(t, bs[1].(Point), Point{1, 0})
	testing.expect_value(t, bs[2].(f64), 2.5)
}

@(test)
raw_holds_the_span :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct {
		a: json.Raw,
		b: []json.Raw,
		c: Point,
	}
	s: S
	text := `{"a":{"k": [1, {}]},"b":["s\n",2,[3],null],"c":{"x":1}}`
	expect_nil(t, read(text, &s))
	testing.expect_value(t, s.a, json.Raw(`{"k": [1, {}]}`))
	testing.expect_value(t, s.b[0], json.Raw(`"s\n"`))
	testing.expect_value(t, s.b[2], json.Raw(`[3]`))
	testing.expect_value(t, s.b[3], json.Raw(`null`))
	testing.expect_value(t, s.c.x, 1)
	testing.expect(t, raw_data(string(s.a)) != raw_data(text)[5:])
	broken := `{"a":{"k":01}}`
	testing.expect_value(t, read(broken, &s), json.validate(transmute([]u8)broken))
	s = {}
	expect_nil(t, read(text, &s, r = {borrow_strings = true}))
	testing.expect(t, raw_data(string(s.a)) == raw_data(text)[5:])
	testing.expect(t, raw_data(string(s.b[2])) == raw_data(text)[(strings.index(text, "[3]")):])
	var: json.Raw
	for each in ([]string{`1`, `"x"`, `[]`, `{}`, `true`, `null`}) {
		expect_nil(t, read(each, &var))
		testing.expect_value(t, var, json.Raw(each))
	}
}

@(test)
unknown_and_required_members :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	p: Point
	expect_nil(t, read(`{"x":1,"nope":[2,{"a":1}],"y":3}`, &p))
	testing.expect_value(t, p, Point{1, 3})
	expect_unmarshal_refusal(t, `{"x":1,"nope":2}`, &p, .Unknown_Field, {"nope"}, r = {refuse_unknown = true})
	expect_unmarshal_refusal(t, `{"":1}`, &p, .Unknown_Field, r = {refuse_unknown = true})
	expect_nil(t, read(`{"x":5}`, &p, r = {refuse_unknown = true}))
	testing.expect_value(t, p.x, 5)
	Omitted :: struct { a: i32, b: i32 `json:"-"` }
	om: Omitted
	expect_unmarshal_refusal(t, `{"a":1,"b":2}`, &om, .Unknown_Field, r = {refuse_unknown = true})
	l: []Point
	expect_unmarshal_refusal(t, `[{"x":1},{"z":1}]`, &l, .Unknown_Field, {1, "z"}, r = {refuse_unknown = true})

	// Unknown members between required members are skipped.
	Req :: struct { a: i32 `json:",required"`, b: i32 `json:",required"` }
	rq: Req
	expect_nil(t, read(`{"z":1,"a":1,"b":2,"y":3}                `, &rq))
	testing.expect_value(t, rq, Req{1, 2})
	expect_nil(t, read(`{"z":{"q":[1]},"b":4,"y":[],"a":3}`, &rq))
	testing.expect_value(t, rq, Req{3, 4})
	expect_unmarshal_refusal(t, `{"z":1,"a":1,"y":3}`, &rq, .Missing_Field)
}

@(test)
string_borrowing_decoding_and_poisoned_plan_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	inside :: proc(s: string, src: []u8) -> bool {
		lo := uintptr(raw_data(src))
		at := uintptr(raw_data(s))
		return at >= lo && at + uintptr(len(s)) <= lo + uintptr(len(src))
	}

	// Plain strings copied unless borrowed; escaped strings decoded.
	text := `["plain","a\nb"]`
	src := transmute([]u8)text
	v, w: []string
	expect_nil(t, read(text, &v))
	testing.expect(t, raw_data(v[0]) != raw_data(src[2:]) && v[0] == "plain")
	expect_nil(t, read(text, &w, r = {borrow_strings = true}))
	testing.expect(t, raw_data(w[0]) == raw_data(src[2:]))
	testing.expect_value(t, w[1], "a\nb")
	testing.expect(t, !inside(w[1], src))

	// Borrowed strings point into the text in every place; copied strings never do.
	S :: struct {
		name: string,
		list: [dynamic]string,
		m:    map[string]string,
		fix:  [1]string,
		opt:  Maybe(string),
	}
	all_text := `{"name":"alpha","list":["b","c"],"m":{"key":"val"},"fix":["fixed"],"opt":"maybe"}`
	all_src := transmute([]u8)all_text
	s: S
	expect_nil(t, read(all_text, &s, r = {borrow_strings = true}))
	testing.expect(t, inside(s.name, all_src) && inside(s.list[1], all_src) && inside(s.fix[0], all_src) && inside(s.opt.?, all_src))
	for k, val in s.m {
		testing.expect(t, inside(val, all_src))
		testing.expect_value(t, k, "key")
	}
	testing.expect_value(t, s.name, "alpha")
	c: S
	expect_nil(t, read(all_text, &c))
	testing.expect(t, !inside(c.name, all_src) && !inside(c.list[1], all_src) && !inside(c.fix[0], all_src) && c.name == "alpha")

	// A tolerated string may decode longer than it is.
	tol: string
	expect_nil(t, read("\"\xff\xff\"", &tol, opts = {tolerate = {.Invalid_Utf8}}))
	testing.expect_value(t, tol, "\uFFFD\uFFFD")

	// One-shot read names a tag-escaped member by its Odin field after freeing its plan.
	Esc :: struct { a: i32 `json:"al\pha"`, b: i32 `json:"be\ta"` }
	poison := testkit.Poisoning{backing = context.temp_allocator}
	poisoned := testkit.poisoning_allocator(&poison)
	esc: Esc
	expect_nil(t, json.unmarshal(transmute([]u8)string(`{"alpha":1,"beta":2}`), &esc, allocator = poisoned))
	testing.expect_value(t, esc, Esc{1, 2})
	path := path_in()
	e := json.unmarshal(transmute([]u8)string(`{"alpha":"x"}`), &esc, read = {path = &path}, allocator = poisoned)
	expect_refusal(t, e, .Expected_Integer)
	testkit.expect_path(t, path[:], {"a"})
}

// A copied empty string is the zero string, so a caller deleting each string frees nothing of the text.
@(test)
copied_empty_strings_are_the_zero_string :: proc(t: ^testing.T) {
	testkit.deadline(t)
	S :: struct {
		s:  string,
		l:  []string,
		m:  map[string]string,
		q:  Maybe(string),
		ps: ^string,
	}
	track: mem.Tracking_Allocator
	context.allocator = track_init(&track)
	defer mem.tracking_allocator_destroy(&track)
	s: S
	expect_nil(t, json.unmarshal(transmute([]u8)string(`{"s":"","l":["","a"],"m":{"":""},"q":"","ps":""}`), &s))
	testing.expect(t, raw_data(s.s) == nil && raw_data(s.l[0]) == nil && raw_data(s.q.?) == nil && raw_data(s.ps^) == nil)
	delete(s.s)
	for e in s.l { delete(e) }
	delete(s.l)
	for k, v in s.m {
		delete(k)
		delete(v)
	}
	delete(s.m)
	delete(s.q.?)
	delete(s.ps^)
	free(s.ps)
	expect_no_leaks(t, &track, "empty strings")
}

@(test)
what_a_refused_read_allocated_stays_reachable :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Row :: struct {
		s: string,
		l: []string,
		m: map[string]string,
		p: ^Point,
	}
	free_row :: proc(r: Row) {
		delete(r.s)
		for s in r.l { delete(s) }
		delete(r.l)
		for k, v in r.m {
			delete(k)
			delete(v)
		}
		delete(r.m)
		free(r.p)
	}
	track: mem.Tracking_Allocator
	alloc := track_init(&track)
	defer mem.tracking_allocator_destroy(&track)
	plan, _ := json.plan_make([]Row, allocator = context.temp_allocator)
	defer free_all(context.temp_allocator)
	texts := []string {
		`[{"s":"a","l":["b","c"],"m":{"k":"v"},"p":{"x":1}},{"s":"d","l":["e",1]}]`,
		`[{"s":"a","l":["b","c","d","e","f","g","h","i","j"]`,
		`[{"m":{"k":"v","j":2}}]`,
		`[{"p":{"x":"no"}}]`,
		`[{"s":"a"},7]`,
	}
	for text in texts {
		rows: []Row
		e := json.unmarshal(transmute([]u8)text, &rows, read = {plan = &plan}, allocator = alloc)
		testing.expect(t, e != nil)
		for r in rows {
			context.allocator = alloc
			free_row(r)
		}
		delete(rows, alloc)
		expect_no_leaks(t, &track, text)
	}
}

@(test)
json5_and_jsonc_read_alike :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	S :: struct { a: i32, b: f64, c: string }
	want := S{5, 16, "x"}
	s: S
	expect_nil(t, read(`{a:+5,'b':0x10,c:'x',/*c*/}`, &s, .Json5))
	testing.expect_value(t, s, want)
	s = {}
	expect_nil(t, read(`{"a":5,"b":16,/*c*/"c":"x",}`, &s, .Jsonc))
	testing.expect_value(t, s, want)
	s = {}
	expect_nil(t, read(`{a:1,zz:-0x10,b:2,zz:1.,c:'y'}`, &s, .Json5))
	testing.expect_value(t, s, S{1, 2, "y"})
	for text in ([]string{`{a:1e9999}`, `{a:+1e9999}`, `{a:.5e9999}`, `{a:5.}`}) {
		expect_unmarshal_refusal(t, text, &s, .Expected_Integer, spec = .Json5)
	}
	B :: struct { b: bit_set[0 ..< 10] }
	bits: B
	expect_nil(t, read(`{b:[0,0x5,+7]}`, &bits, .Json5))
	testing.expect_value(t, bits.b, bit_set[0 ..< 10]{0, 5, 7})
	expect_nil(t, read(`{"a":1}`, &s, .Json))
	testing.expect_value(t, read(`{"a":1,}`, &s, .Json), json.validate(transmute([]u8)string(`{"a":1,}`)))
}

@(private = "file")
nested_text :: proc(depth: int) -> []u8 {
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< depth { strings.write_string(&b, `{"d":`) }
	strings.write_string(&b, "null")
	for _ in 0 ..< depth { strings.write_byte(&b, '}') }
	return transmute([]u8)strings.to_string(b)
}

@(test)
max_depth_past_the_stack_form :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Deep :: struct { d: ^Deep }
	depth := tape.DEFAULT_DEPTH + 100
	d: Deep
	src := nested_text(depth)
	expect_nil(t, json.unmarshal(src, &d, opts = json.Options{budget = {depth = u32(depth)}}, allocator = context.temp_allocator))
	e := json.unmarshal(src, &d, allocator = context.temp_allocator)
	testing.expect_value(t, e, json.validate(src))
	testing.expect(t, e != nil)
}

@(test)
recursive_types_through_slices_and_pointers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Tree :: struct {
		v:    i32,
		kids: []Tree,
		next: ^Tree,
		by:   map[string]Tree,
	}
	tree: Tree
	text := `{"v":1,"kids":[{"v":2,"kids":[{"v":3}]},{"v":4,"next":{"v":5}}],"next":{"v":6,"by":{"k":{"v":7}}}}`
	expect_nil(t, read(text, &tree))
	testing.expect_value(t, tree.v, 1)
	testing.expect_value(t, len(tree.kids), 2)
	testing.expect_value(t, tree.kids[0].kids[0].v, 3)
	testing.expect_value(t, tree.kids[1].next.v, 5)
	testing.expect_value(t, tree.next.v, 6)
	testing.expect_value(t, tree.next.by["k"].v, 7)
	bad: Tree
	expect_unmarshal_refusal(t, `{"kids":[{"v":1},{"next":{"kids":[{"v":"no"}]}}]}`, &bad, .Expected_Integer, {"kids", 1, "next", "kids", 0, "v"})
	plan, err := json.plan_make(Tree, allocator = context.temp_allocator)
	expect_nil(t, err)
	defer json.plan_destroy(&plan)
	again: Tree
	expect_nil(t, read(text, &again, r = {plan = &plan}))
	testing.expect_value(t, again.next.by["k"].v, 7)
}

@(test)
wrapper_paths_repeats_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// 1. A value a wrapper refuses has the wrapper's path.
	Wrap :: struct {
		m: Maybe(i32),
		p: ^i32,
		u: union { i32, string },
		w: Maybe(^Maybe(i32)),
	}
	plan, err := json.plan_make(Wrap, allocator = context.temp_allocator)
	expect_nil(t, err)
	for name in ([]string{"m", "p", "u", "w"}) {
		s: Wrap
		path := path_in()
		e := read(strings.concatenate({`{"`, name, `":1.5}`}, context.temp_allocator), &s, r = {path = &path, plan = &plan})
		testing.expect_value(t, refusal_of(e) != .None, true)
		testkit.expect_path(t, path[:], {name})
	}
	l: []^i32
	list_plan, list_err := json.plan_make([]^i32, allocator = context.temp_allocator)
	expect_nil(t, list_err)
	expect_unmarshal_refusal(t, `[1,2,1.5]`, &l, .Expected_Integer, {2}, r = {plan = &list_plan})

	// 2. Maybe(^Point) reads repeats and marshals within its bytes without leaks.
	track: mem.Tracking_Allocator
	alloc := track_init(&track)
	defer mem.tracking_allocator_destroy(&track)
	MP :: struct { w: Maybe(^Point) }
	mp: MP
	expect_nil(t, json.unmarshal(transmute([]u8)string(`{"w":{"x":1,"y":2},"w":{"x":3,"y":4}}`), &mp, opts = {dups = .Last}, allocator = alloc))
	p, ok := mp.w.?
	testing.expect_value(t, ok, true)
	testing.expect_value(t, p^, Point{3, 4})
	out, merr := json.marshal(&mp, allocator = context.temp_allocator)
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, string(out), `{"w":{"x":3,"y":4}}`)
	free(p, alloc)
	mp.w = nil
	expect_nil(t, json.unmarshal(transmute([]u8)string(`{"w":{"x":5,"y":6},"w":null}`), &mp, opts = {dups = .Last}, allocator = alloc))
	testing.expect_value(t, mp.w == nil, true)
	out_nil, merr_nil := json.marshal(&mp, allocator = context.temp_allocator)
	testing.expect_value(t, merr_nil, nil)
	testing.expect_value(t, string(out_nil), `{"w":null}`)
	expect_no_leaks(t, &track, "Maybe(^Point)")

	// 3. A refused wrapper element leaves the rest as it was and nothing leaked.
	S :: struct {
		m: Maybe(i32),
		p: ^Point,
		w: Maybe(^i32),
		u: union { i32, string },
		l: []Maybe(i32),
		q: []^i32,
	}
	kept := i32(3)
	for text in ([]string{`{"m":1.5}`, `{"p":[1]}`, `{"w":"x"}`, `{"u":2.5}`, `{"l":[1,2.5]}`, `{"q":[1,"x"]}`}) {
		s := S{m = 5, w = &kept, u = "keep"}
		e := json.unmarshal(transmute([]u8)text, &s, allocator = alloc)
		testing.expectf(t, refusal_of(e) != .None, "%s: %v", text, e)
		testing.expect_value(t, s.m, 5)
		testing.expect(t, s.w == &kept)
		testing.expect_value(t, s.u.(string), "keep")
		free(s.p, alloc)
		testing.expectf(t, len(s.q) <= 2 && len(s.l) <= 2, "%s: lists of %d and %d", text, len(s.q), len(s.l))
		if len(s.q) <= 2 {
			for item in s.q { free(item, alloc) }
		}
		if len(s.q) <= 2 && len(s.l) <= 2 {
			delete(s.q, alloc)
			delete(s.l, alloc)
		}
		expect_no_leaks(t, &track, text)
	}
	Nil :: struct {
		m: Maybe(i32),
		u: union { i64, string },
		t: Maybe(time.Time),
	}
	for text in ([]string{`{"m":"x"}`, `{"u":1.5}`, `{"t":true}`}) {
		s: Nil
		e := json.unmarshal(transmute([]u8)text, &s, allocator = alloc)
		testing.expectf(t, refusal_of(e) != .None, "%s: %v", text, e)
		testing.expectf(t, s.m == nil && s.u == nil && s.t == nil, "%s: %v", text, s)
	}
}

// Numbers read into f32 with one rounding. The cases sit on or next to an f32 midpoint where the binary64 lands on
// the midpoint.
@(test)
f32_rounds_once :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	OUT :: 0x7f800000
	cases := []struct { text: string, want: u32 } {
		{"1.000000059604644775390625", 0x3f800000},
		{"1000000059604644775390625000001000000059e-39", 0x3f800001},
		{"1000000059604644775390624999998999999940e-39", 0x3f800000},
		{"1.000000178813934326171875", 0x3f800002},
		{"1000000178813934326171875000001000000178e-39", 0x3f800002},
		{"1000000178813934326171874999998999999821e-39", 0x3f800001},
		{"2101947696487225606385594374934874196920392912814773657635602425834686624028790902229957282543182373046875e-150", 0x00000002},
		{"2101947696487225606385594374936976144616e-84", 0x00000002},
		{"2101947696487225606385594374932772249223e-84", 0x00000001},
		{"700649232162408535461864791644958065640130970938257885878534141944895541342930300743319094181060791015625e-150", 0x00000000},
		{"7006492321624085354618647916456587148722e-85", 0x00000001},
		{"7006492321624085354618647916442574164079e-85", 0x00000000},
		{"340282356779733661637539395458142568448", OUT},
		{"3402823567797336616375393954578022860912e-1", 0x7f7fffff},
		{"0xe5c9908000000001", 0x5f65c991},
		{"0x2633b3dffffffff", 0x5c18cecf},
		{"0x100000100000000000000001", 0x6d800001},
		{"-0x100000100000000000000001", 0xed800001},
		{"0x1000000fffffffffffffffff", 0x6d800000},
		{"0x1000000000000000000000000000000000", OUT},
	}
	plan, _ := json.plan_make([]f32, allocator = context.temp_allocator)
	for c in cases {
		text := strings.concatenate({"[", c.text, "]"}, context.temp_allocator)
		got: []f32
		e := read(text, &got, .Json5, {plan = &plan})
		if c.want == OUT {
			testing.expectf(t, refusal_of(e) == .Above_Maximum, "%s: %v, want Above_Maximum", c.text, e)
		} else {
			ok := e == nil && len(got) == 1 && transmute(u32)got[0] == c.want
			testing.expectf(t, ok, "%s: %v %v, want %08x", c.text, got, e, c.want)
		}
	}
}

// Odin's Windows build refuses the array counts these types take (1 << 29 and more).
when ODIN_OS != .Windows {
	@(test)
	types_past_4_gib :: proc(t: ^testing.T) {
		testkit.deadline(t)
		defer free_all(context.temp_allocator)
		Huge :: struct { big: [1 << 29]u64, x: i32 }
		Past_4_Gib :: [1 << 32 + 8]u8
		for T in ([]typeid{Huge, []Past_4_Gib, ^Huge, map[string]Past_4_Gib}) {
			_, e := typed.plan_make(T, "json", allocator = context.temp_allocator)
			testing.expect_value(t, expect_bad_option(t, e), "type")
		}
		_, e := json.plan_make([1 << 32 - 1]u8, allocator = context.temp_allocator)
		expect_nil(t, e)
	}
}

// A syntax fault past `FRAME_ROOM` (64 levels) settles open frames before freeing the frame buffer (no UAF under ASan),
// and frame growth accounts to the caller's allocator and `Budget.memory`.
@(test)
deep_syntax_fault_past_frame_room_settles_before_freeing_frames :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Node :: struct { kids: []Node }
	free_node :: proc(n: Node, a: runtime.Allocator) {
		for child in n.kids { free_node(child, a) }
		delete(n.kids, a)
	}
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 80 { strings.write_string(&b, `{"kids":[`) }
	strings.write_string(&b, `{"kids":[!`)
	src := transmute([]u8)strings.to_string(b)

	plan, perr := json.plan_make(Node, allocator = context.temp_allocator)
	expect_nil(t, perr)
	track: mem.Tracking_Allocator
	alloc := track_init(&track)
	defer mem.tracking_allocator_destroy(&track)

	root: Node
	e := json.unmarshal(src, &root, read = {plan = &plan}, allocator = alloc)
	_, is_fault := e.(tape.Fault)
	testing.expectf(t, is_fault && refusal_of(e) == .None, "expected syntax fault, got %v", e)
	free_node(root, alloc)
	expect_no_leaks(t, &track, "deep syntax fault")

	Deep :: struct { d: ^Deep }
	deep_plan, dperr := json.plan_make(Deep, allocator = context.temp_allocator)
	expect_nil(t, dperr)
	deep: Deep
	be := json.unmarshal(nested_text(80), &deep, read = {plan = &deep_plan}, opts = {budget = {memory = 512}}, allocator = alloc)
	ex, is_ex := be.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Memory, "expected memory budget exceeded, got %v", be)
	for cur := deep.d; cur != nil; {
		next := cur.d
		free(cur, alloc)
		cur = next
	}
	expect_no_leaks(t, &track, "deep memory budget")
}

// Under `.First`, a target larger than `BEFORE_ROOM` (128 B) allocates no snapshot, so scalar/borrowed reads succeed
// under `mem.nil_allocator()` and tight memory budgets. Also verifies `path` is cleared before early option errors.
@(test)
first_policy_skips_before_snapshot_and_path_clears_early :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Big :: struct { a: i64, s: string, pad: [32]u64 }
	#assert(size_of(Big) > 128)
	plan, perr := json.plan_make(Big, allocator = context.temp_allocator)
	expect_nil(t, perr)
	dst := Big{a = 9, s = "keep"}
	dst.pad[31] = 77
	src := transmute([]u8)string(`{"a":1,"s":"ok","a":2,"s":"ignored"}`)
	expect_nil(t, json.unmarshal(src, &dst, read = {plan = &plan, borrow_strings = true}, opts = {dups = .First}, allocator = mem.nil_allocator()))
	testing.expect_value(t, dst.a, 1)
	testing.expect_value(t, dst.s, "ok")
	testing.expect_value(t, dst.pad[31], 77)

	path := path_in()
	append(&path, tape.Name("stale"))
	e := json.unmarshal(src, &dst, read = {plan = &plan, path = &path}, opts = {dups = .All}, allocator = context.temp_allocator)
	testing.expect_value(t, expect_bad_option(t, e), "dups")
	testing.expect_value(t, len(path), 0)
}

// Plain `0`, `-0`, `0.0`, `-0.0`, and `f32` boundary/special values keep bit-exact IEEE-754 results, and deep map paths
// record and free cleanly.
@(test)
float_zero_f32_edges_long_keys_and_map_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	f64s: []f64
	expect_nil(t, read(`[0,-0,0.0,-0.0]`, &f64s))
	want64 := [?]u64{0, 0x8000_0000_0000_0000, 0, 0x8000_0000_0000_0000}
	if testing.expect_value(t, len(f64s), len(want64)) {
		for w, i in want64 { testing.expect_value(t, transmute(u64)f64s[i], w) }
	}
	f32s: []f32
	expect_nil(t, read(`[0,-0,0.0,-0.0,1.17549435e-38,1.1754942e-38,3.4028234663852886e+38,-3.4028234663852886e+38]`, &f32s))
	want32 := [?]u32{0, 0x8000_0000, 0, 0x8000_0000, 0x0080_0000, 0x007f_ffff, 0x7f7f_ffff, 0xff7f_ffff}
	if testing.expect_value(t, len(f32s), len(want32)) {
		for w, i in want32 { testing.expect_value(t, transmute(u32)f32s[i], w) }
	}
	special: []f32
	expect_nil(t, read(`[Infinity,-Infinity,NaN]`, &special, .Json5))
	if testing.expect_value(t, len(special), 3) {
		testing.expect(t, math.is_inf(special[0], 1) && math.is_inf(special[1], -1) && math.is_nan(special[2]))
	}
	// Long keys (> 16 B): same first 8 + last 8 bytes, differing only in middle [8:n-8].
	Long :: struct { abcdefgh_MID1_12345678, abcdefgh_MID2_12345678: i64 }
	lg: Long
	expect_nil(t, read(`{"abcdefgh_MID1_12345678":11,"abcdefgh_XXXX_12345678":99,"abcdefgh_MID2_12345678":22}`, &lg))
	testing.expect_value(t, lg, Long{11, 22})

	// Deep nested maps (> 16 levels) record map keys in cold side array and free cleanly.
	Map_Node :: struct { m: map[string]Map_Node, v: i64 }
	free_mnode :: proc(n: Map_Node, a: runtime.Allocator) {
		for k, val in n.m {
			delete(k, a)
			free_mnode(val, a)
		}
		delete(n.m)
	}
	mb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 20 { fmt.sbprintf(&mb, `{{"m":{{"k%d":`, i) }
	strings.write_string(&mb, `{"v":"bad"}`)
	for _ in 0 ..< 20 { strings.write_string(&mb, `}}`) }
	track: mem.Tracking_Allocator
	alloc := track_init(&track)
	defer mem.tracking_allocator_destroy(&track)
	mpath := make([dynamic]tape.Step, alloc)
	defer delete(mpath)
	mplan, mperr := json.plan_make(Map_Node, allocator = context.temp_allocator)
	expect_nil(t, mperr)
	mroot: Map_Node
	me := json.unmarshal(transmute([]u8)strings.to_string(mb), &mroot, read = {plan = &mplan, path = &mpath}, allocator = alloc)
	expect_refusal(t, me, .Expected_Integer)
	testing.expect_value(t, len(mpath), 41)
	testing.expect_value(t, mpath[0], tape.Step(tape.Name("m")))
	testing.expect_value(t, mpath[1], tape.Step(tape.Name("k0")))
	testing.expect_value(t, mpath[39], tape.Step(tape.Name("k19")))
	testing.expect_value(t, mpath[40], tape.Step(tape.Name("v")))
	free_mnode(mroot, alloc)
	delete(mpath)
	mpath = {}
	expect_no_leaks(t, &track, "deep maps")
}

// Deep typed unmarshal routes frames and walk levels through `hook.scratch` so the caller's arena holds only target
// allocations, explicit `Options.scratch` receives scratch with no leaks, and `Budget.memory` caps both together.
@(test)
deep_unmarshal_scratch_and_peak_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Chain :: struct { v: i64, kid: ^Chain }
	DEPTH :: 2048
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< DEPTH - 1 { strings.write_string(&b, `{"v":1,"kid":`) }
	strings.write_string(&b, `{"v":1}`)
	for _ in 0 ..< DEPTH - 1 { strings.write_byte(&b, '}') }
	src := transmute([]u8)strings.to_string(b)
	plan, perr := json.plan_make(Chain, allocator = context.temp_allocator)
	expect_nil(t, perr)
	want_target_bytes := (DEPTH - 1) * size_of(Chain)

	words := make([]u64, (want_target_bytes + 4096) / size_of(u64), context.temp_allocator)
	buf := ([^]u8)(raw_data(words))[:len(words) * size_of(u64)]
	ar: mem.Arena
	mem.arena_init(&ar, buf)
	root: Chain
	expect_nil(t, json.unmarshal(src, &root, read = {plan = &plan}, opts = {budget = {depth = DEPTH + 16}}, allocator = mem.arena_allocator(&ar)))
	testing.expect_value(t, ar.peak_used, want_target_bytes)

	mem.arena_free_all(&ar)
	scratch_track: mem.Tracking_Allocator
	scratch_alloc := track_init(&scratch_track)
	defer mem.tracking_allocator_destroy(&scratch_track)
	root = {}
	expect_nil(t, json.unmarshal(src, &root, read = {plan = &plan}, opts = {budget = {depth = DEPTH + 16}, scratch = scratch_alloc}, allocator = mem.arena_allocator(&ar)))
	testing.expect_value(t, ar.peak_used, want_target_bytes)
	testing.expect(t, scratch_track.peak_memory_allocated > 0)
	expect_no_leaks(t, &scratch_track, "explicit scratch")

	mem.arena_free_all(&ar)
	root = {}
	err := json.unmarshal(src, &root, read = {plan = &plan}, opts = {budget = {depth = DEPTH + 16, memory = u64(want_target_bytes + 1024)}}, allocator = mem.arena_allocator(&ar))
	ex, is_ex := err.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Memory, "got %v, want Exceeded(.Memory)", err)
}

// The typed read law over the suites' files and random texts of every grammar, strict and tolerant: a read into a
// `testkit.Value` is what the build converts to, and a text the build refuses is refused alike.
@(test)
unmarshal_agrees_with_the_build :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x7ed)
	read_value :: proc(f: ^tape.Format, src: []u8, v: ^testkit.Value, opts: tape.Options, allocator: runtime.Allocator) -> tape.Error {
		return json.unmarshal(src, v, json.Spec(f.id - 1), opts = opts, allocator = allocator)
	}
	a: testkit.Typed_Agreement
	files := corpus_files()
	defer delete(files)
	for file in files {
		for dups in ([]tape.Duplicates{.Default, .First}) {
			testkit.unmarshal_agrees(t, json.reads(file.spec), json.as(file.spec), read_value, file.data, {dups = dups}, file.name, &a)
		}
	}
	for f in FLAVORS {
		for _ in 0 ..< testkit.rounds(200) {
			src := random_text(f)
			if rand.int_max(5) == 0 { corrupt(src) }
			testkit.unmarshal_agrees(t, json.reads(f.spec), json.as(f.spec), read_value, src, flavor_options(f), "generated", &a)
			free_all(context.temp_allocator)
		}
	}
	testing.expectf(t, a.read > 500 && a.refused > 500, "%v", a)
}
