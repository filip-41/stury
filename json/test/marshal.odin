package json_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:testkit"

// The typed write: a value written by its type's plan reads back as the value, through each option of the plan.

@(private = "file")
Mode :: enum u8 {
	Off,
	On,
	Auto = 5,
}

@(private = "file")
Flags :: bit_set[Mode]

@(private = "file")
Inner :: struct {
	a: int,
	b: string,
}

@(private = "file")
Either :: union {
	int,
	string,
}

@(private = "file")
Kitchen :: struct {
	name:    string,
	count:   i32,
	big:     u64,
	neg:     i8,
	ratio:   f64,
	small:   f32,
	ok:      bool,
	mode:    Mode,
	flags:   Flags,
	list:    []int,
	dyn:     [dynamic]string,
	fixed:   [3]u8,
	inner:   Inner,
	ptr:     ^Inner,
	maybe:   Maybe(int),
	either:  Either,
	table:   map[string]int,
	by_int:  map[int]bool,
	by_mode: map[Mode]string,
	renamed: int `json:"other"`,
	hidden:  int `json:"-"`,
	empty:   string `json:",omitempty"`,
	unset:   Maybe(int) `json:",omitunset"`,
	at:      time.Time,
	nested:  [][]Inner,
}

@(private = "file")
Chain :: struct {
	next: ^Chain,
}

@(private = "file")
marshal_text :: proc(t: ^testing.T, value: ^$T, opts := json.Write_Options{}, plan: ^json.Plan = nil) -> (text: string, ok: bool) {
	bytes, err := json.marshal(value, opts, plan, context.temp_allocator)
	testing.expectf(t, err == nil, "marshal: %v", err)
	return string(bytes), err == nil
}

@(test)
a_marshalled_value_reads_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	context.allocator = context.temp_allocator
	extra := Inner{7, "x\ny"}
	k := Kitchen{
		name = "kitchen \"sink\"", count = -5, big = max(u64), neg = -128, ratio = 0.1, small = 1.5, ok = true, mode = .Auto, flags = {.Off, .Auto},
		list = []int{1, 2, 3}, fixed = {9, 8, 7}, inner = {1, "in"}, ptr = &extra, maybe = 4, either = "s", renamed = 11, hidden = 99,
		at = time.unix(1_700_000_000, 5_000_000), nested = [][]Inner{{{1, "a"}}, {}},
	}
	append(&k.dyn, "p", "q")
	k.table["one"], k.table["two"] = 1, 2
	k.by_int[-3], k.by_int[40] = true, false
	k.by_mode[.On], k.by_mode[.Auto] = "on", "auto"
	plan, perr := json.plan_make(Kitchen)
	testing.expectf(t, perr == nil, "%v", perr)
	for opts in ([?]json.Write_Options{{}, {indent = 2}, {tab = true}, {ascii = true}}) {
		text, ok := marshal_text(t, &k, opts, &plan)
		if !ok {
			return
		}
		back: Kitchen
		err := json.unmarshal(transmute([]u8)text, &back, .Json, {plan = &plan})
		testing.expectf(t, err == nil, "%v: %s", err, text)
		testing.expectf(t, back.name == k.name && back.count == k.count && back.big == k.big && back.neg == k.neg && back.ratio == k.ratio && back.small == k.small, "scalars: %s", text)
		testing.expectf(t, back.ok && back.mode == .Auto && back.flags == k.flags && back.fixed == k.fixed && back.inner == k.inner && back.renamed == 11, "values: %s", text)
		testing.expectf(t, back.hidden == 0 && back.ptr != nil && back.ptr^ == extra && back.maybe == 4 && back.either == "s", "wrappers: %s", text)
		testing.expectf(t, len(back.list) == 3 && back.list[2] == 3 && len(back.dyn) == 2 && back.dyn[1] == "q" && len(back.nested) == 2 && len(back.nested[1]) == 0, "lists: %s", text)
		testing.expectf(t, back.table["two"] == 2 && back.by_int[-3] && !back.by_int[40] && back.by_mode[.On] == "on" && len(back.by_mode) == 2, "maps: %s", text)
		testing.expectf(t, time.diff(back.at, k.at) == 0, "time: %s", text)
		again, _ := marshal_text(t, &back, opts, &plan)
		testing.expectf(t, len(again) == len(text), "a second write differs in length:\n%s\n%s", text, again)
	}
	text, _ := marshal_text(t, &k)
	testing.expectf(t, !contains(text, `"hidden"`) && !contains(text, `"empty"`) && !contains(text, `"unset"`) && contains(text, `"other":11`), "tags: %s", text)
	testing.expectf(t, contains(text, `"flags":["Off","Auto"]`) && contains(text, `"mode":"Auto"`) && contains(text, `"by_int":{`), "enums: %s", text)
}

@(private = "file")
contains :: proc(s, sub: string) -> bool {
	for i in 0 ..= len(s) - len(sub) {
		if s[i:][:len(sub)] == sub {
			return true
		}
	}
	return false
}

@(test)
enums_by_value_read_back :: proc(t: ^testing.T) {
	testkit.deadline(t)
	context.allocator = context.temp_allocator
	plan, perr := json.plan_make(Mode, {enums = .Int})
	testing.expect(t, perr == nil)
	mode := Mode.Auto
	text, _ := marshal_text(t, &mode, {}, &plan)
	testing.expect_value(t, text, "5")
	back: Mode
	err := json.unmarshal(transmute([]u8)text, &back, .Json, {plan = &plan})
	testing.expect(t, err == nil && back == .Auto)
}

@(test)
a_marshalled_chain_nests_without_recursion :: proc(t: ^testing.T) {
	testkit.deadline(t)
	context.allocator = context.temp_allocator
	head: Chain
	at := &head
	for _ in 0 ..< 4000 {
		at.next = new(Chain)
		at = at.next
	}
	text, ok := marshal_text(t, &head)
	if !ok {
		return
	}
	testing.expect_value(t, len(text), 4001 * len(`{"next":`) + len("null") + 4001)
	deep: Chain
	at = &deep
	for _ in 0 ..< 20000 {
		at.next = new(Chain)
		at = at.next
	}
	_, err := json.marshal(&deep, {}, nil, context.temp_allocator)
	refused, is_refused := err.(write.Refused)
	testing.expectf(t, is_refused && refused.why == .Malformed, "past the depth: %v", err)
}

@(test)
a_value_with_no_json_spelling_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	nan := math.nan_f64()
	_, err := json.marshal(&nan, {}, nil, context.temp_allocator)
	refused, ok := err.(write.Refused)
	testing.expectf(t, ok && refused.why == .No_Spelling, "%v", err)
	raw: struct {
		r: json.Raw,
	}
	_, err = json.marshal(&raw, {}, nil, context.temp_allocator)
	bad, is_bad := err.(tape.Bad_Option)
	testing.expectf(t, is_bad && bad.option == "raw", "%v", err)
}

@(private = "file")
High_Enum :: enum u64 {
	Low  = 1,
	High = 1 << 63,
}

@(private = "file")
Wide_Bits :: bit_set[0 ..= 127; u128]

@(private = "file")
Arr_Omit :: struct {
	zeros:   [3]int `json:",omitempty"`,
	nonzero: [3]int `json:",omitempty"`,
}

@(test)
marshal_edge_cases_plan_array_bits_enum_negzero :: proc(t: ^testing.T) {
	testkit.deadline(t)
	context.allocator = context.temp_allocator

	// 1. Mismatched or zero Plan is refused with Bad_Option{"plan"}.
	a := Inner{1, "x"}
	wrong_plan, perr := json.plan_make(Kitchen)
	testing.expect(t, perr == nil)
	_, err := json.marshal(&a, {}, &wrong_plan)
	testing.expect_value(t, err, json.Write_Error(json.Bad_Option{"plan"}))
	zero_plan: json.Plan
	_, err = json.marshal(&a, {}, &zero_plan)
	testing.expect_value(t, err, json.Write_Error(json.Bad_Option{"plan"}))

	// 2. Fixed array `omitempty` inspects ALL elements, not just element 0.
	ao := Arr_Omit{zeros = {0, 0, 0}, nonzero = {0, 1, 0}}
	atext, ok := marshal_text(t, &ao)
	testing.expectf(t, ok && atext == `{"nonzero":[0,1,0]}`, "array omitempty: %s", atext)

	// 3. 128-bit `bit_set` marshals and unmarshals bits past 63.
	wb := Wide_Bits{0, 63, 64, 127}
	wtext, wok := marshal_text(t, &wb)
	testing.expectf(t, wok && wtext == `[0,63,64,127]`, "128-bit bit_set: %s", wtext)
	wb_back: Wide_Bits
	testing.expect(t, json.unmarshal(transmute([]u8)wtext, &wb_back) == nil && wb_back == wb)

	// 4. Unsigned u64 enum >= 2^63 with `.Int` marshals as unsigned, not negative.
	eplan, eerr := json.plan_make(High_Enum, {enums = .Int})
	testing.expect(t, eerr == nil)
	he := High_Enum.High
	htext, hok := marshal_text(t, &he, {}, &eplan)
	testing.expectf(t, hok && htext == "9223372036854775808", "u64 enum: %s", htext)

	// 5. `-0.0` preserves its sign bit and `.0`.
	nz := -0.0
	nztext, nzok := marshal_text(t, &nz)
	testing.expectf(t, nzok && nztext == "-0.0", "neg zero: %s", nztext)
	nz_back: f64
	testing.expect(t, json.unmarshal(transmute([]u8)nztext, &nz_back) == nil && math.sign_bit(nz_back))
}

@(test)
marshal_utf8_escapes_floats_and_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap_alloc := context.allocator
	context.allocator = context.temp_allocator

	// Invalid UTF-8 refused across short (<16B), mid (16..4000B with clean prefix), long (>4096B), map keys, and struct keys.
	bad_strings := [?]string{
		"\xff",
		"abc\x80def",
		"0123456789abcdef\xff",
		"0123456789abcdef0123456789abcdef\xc3\x28",
		strings.concatenate({strings.repeat("a", 5000), "\xff"}),
	}
	for s in bad_strings {
		val := s
		for opts in ([?]json.Write_Options{{}, {ascii = true}}) {
			_, err := json.marshal(&val, opts)
			r, ok := err.(write.Refused)
			testing.expectf(t, ok && r.why == .No_Spelling, "bad utf8 len=%d opts=%v: %v", len(s), opts, err)
		}
	}
	bad_flat_map: map[string]i64
	bad_flat_map["ok_key_12345"] = 1
	bad_flat_map["bad\xffkey"] = 2
	_, fmerr := json.marshal(&bad_flat_map)
	fmr, fmok := fmerr.(write.Refused)
	testing.expectf(t, fmok && fmr.why == .No_Spelling, "flat map bad utf8 key: %v", fmerr)

	bad_str_map: map[string]string
	bad_str_map["ok"] = "0123456789abcdef\xfe"
	_, smerr := json.marshal(&bad_str_map)
	smr, smok := smerr.(write.Refused)
	testing.expectf(t, smok && smr.why == .No_Spelling, "str map bad utf8 val: %v", smerr)

	// Valid strings with escapes, control chars, DEL (0x7f), 2/3/4-byte UTF-8 across short, mid, and long lengths.
	Tricky_Strings :: struct {
		empty:                      string,
		short_esc:                  string,
		short_utf8:                 string,
		mid_clean_then_esc:         string,
		mid_utf8_astral:            string,
		long_with_utf8_and_escapes: string,
		del_char:                   string,
		very_long_field_name_over_16_bytes: i64,
		escaped_key:                i64 `json:"a\"b\nc"`,
		utf8_key:                   i64 `json:"café"`,
	}
	ts := Tricky_Strings{
		empty                      = "",
		short_esc                  = "a\"b\\c\n\t\x01",
		short_utf8                 = "é日😀",
		mid_clean_then_esc         = "0123456789abcdef0123456789\"\\\r\n\x00\x1f",
		mid_utf8_astral            = "prefix_0123456789_café_東京_🚀🎉_end",
		long_with_utf8_and_escapes = strings.concatenate({strings.repeat("x", 4200), "\"\n", "é😀", strings.repeat("y", 100)}),
		del_char                   = "before\x7fafter",
		very_long_field_name_over_16_bytes = 9_223_372_036_854_775_807,
		escaped_key                = -9_223_372_036_854_775_808,
		utf8_key                   = 42,
	}
	for opts in ([?]json.Write_Options{{}, {indent = 2}, {tab = true}, {ascii = true}, {indent = 2, ascii = true}}) {
		text, ok := marshal_text(t, &ts, opts)
		if !ok {
			return
		}
		// Must round-trip identically through json.unmarshal AND match json.write of the parsed document.
		back: Tricky_Strings
		uerr := json.unmarshal(transmute([]u8)text, &back)
		testing.expectf(t, uerr == nil && back == ts, "roundtrip opts=%v err=%v", opts, uerr)
		doc, berr := json.build(transmute([]u8)text)
		testing.expectf(t, berr == nil, "build opts=%v: %v", opts, berr)
		doc_text, _, werr := json.write(&doc, .Json, opts)
		testing.expectf(t, werr == nil && string(doc_text) == text, "write match opts=%v: werr=%v", opts, werr)
		json.destroy(&doc)
	}

	// Float formatting matches `strconv.write_float(..., 'g', -1, 64, {})` + `.0` across fast-path boundaries.
	floats := [?]f64{
		0.0, -0.0, 0.001, -0.001, 0.0001, 0.00009, 0.1, 0.2, 0.29, 0.3, 1.0, -1.0,
		190.476, 414.941, 456.867, 999999.999, 999999.9999, 1000000.0, -65.61361699999998,
		1e-5, 1e20, math.F64_MAX, math.F64_MIN,
	}
	for fv in floats {
		v := fv
		got, ok := marshal_text(t, &v)
		if !ok {
			continue
		}
		buf: [64]u8
		raw := strconv.write_float(buf[:62], fv, 'g', -1, 64, {})
		has_dot := false
		for c in transmute([]u8)raw {
			if c == '.' || c == 'e' || c == 'E' {
				has_dot = true
				break
			}
		}
		want := raw
		if !has_dot {
			buf[len(raw)], buf[len(raw) + 1] = '.', '0'
			want = string(buf[:len(raw) + 2])
		}
		testing.expectf(t, got == want, "float %v: got %q, want %q", fv, got, want)
	}
	for bad_f in ([?]f64{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		v := bad_f
		_, err := json.marshal(&v)
		r, ok := err.(write.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "non-finite f64 %v: %v", bad_f, err)
	}
	bad_f32 := f32(math.inf_f32(-1))
	_, f32err := json.marshal(&bad_f32)
	f32r, f32ok := f32err.(write.Refused)
	testing.expectf(t, f32ok && f32r.why == .No_Spelling, "non-finite f32: %v", f32err)

	// Framing (.Lines, .Seq) and marshal_to sink.
	item := Inner{7, "hi"}
	for framing in ([?]write.Record_Framing{.None, .Lines, .Seq}) {
		got, ok := marshal_text(t, &item, {framing = framing})
		if !ok {
			continue
		}
		want := `{"a":7,"b":"hi"}` if framing == .None else "{\"a\":7,\"b\":\"hi\"}\n" if framing == .Lines else "\x1e{\"a\":7,\"b\":\"hi\"}\n"
		testing.expectf(t, got == want, "framing %v: got %q, want %q", framing, got, want)
		sink: bytes.Buffer
		bytes.buffer_init_allocator(&sink, 0, 0, context.allocator)
		serr := json.marshal_to(bytes.buffer_to_stream(&sink), &item, {framing = framing})
		testing.expectf(t, serr == nil && bytes.buffer_to_string(&sink) == want, "marshal_to %v: %v %q", framing, serr, bytes.buffer_to_string(&sink))
	}

	// Deep pretty indent (> 1024 spaces) exercises `fast_put_line_long`.
	deep_head: Chain
	at := &deep_head
	for _ in 0 ..< 600 {
		at.next = new(Chain)
		at = at.next
	}
	deep_pretty, dpok := marshal_text(t, &deep_head, {indent = 2})
	if dpok {
		doc, berr := json.build(transmute([]u8)deep_pretty)
		testing.expectf(t, berr == nil, "deep pretty build: %v", berr)
		json.destroy(&doc)
	}

	// Failing allocator sweep: zero leaks and zero context.temp_allocator usage.
	context.allocator = heap_alloc
	Sweep_Data :: struct {
		k:    ^Tricky_Strings,
		opts: json.Write_Options,
	}
	sweep_marshal :: proc(data: rawptr, a: runtime.Allocator) {
		d := (^Sweep_Data)(data)
		context.allocator = a
		out, err := json.marshal(d.k, d.opts, nil, a)
		if err == nil {
			delete(out, a)
		} else {
			_ = err.(runtime.Allocator_Error)
		}
	}
	for opts in ([?]json.Write_Options{{}, {indent = 2}, {ascii = true}}) {
		sd := Sweep_Data{&ts, opts}
		s := testkit.sweep_failures(sweep_marshal, &sd)
		testing.expectf(t, s.bad == 0 && s.refused >= 1, "marshal sweep %v: %v", opts, s)
	}
	// Verify zero context.temp_allocator usage on marshal.
	tf := testkit.Failing{backing = context.temp_allocator, fail_at = -1}
	saved_temp := context.temp_allocator
	context.temp_allocator = testkit.failing_allocator(&tf)
	defer context.temp_allocator = saved_temp
	for opts in ([?]json.Write_Options{{}, {indent = 2}, {tab = true}, {ascii = true}, {sort_keys = true}, {indent = 2, sort_keys = true}}) {
		out, merr := json.marshal(&ts, opts, nil, heap_alloc)
		testing.expectf(t, merr == nil, "no-temp marshal %v: %v", opts, merr)
		delete(out, heap_alloc)
	}
	testing.expect_value(t, tf.count, 0)
}

@(test)
marshal_sort_keys_fast_paths_and_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap_alloc := context.allocator
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	Big_Enum :: enum u64 {
		Low  = 1,
		High = 1 << 63,
	}
	Sorted_Inner :: struct {
		zeta:  []f64,
		alpha: [3]i64,
		beta:  string `json:",omitempty"`,
	}
	Sorted_Doc :: struct {
		z_field:                    i64,
		a_field:                    string,
		m_thirty_two_byte_key_name_:  [2]f64,
		b_inner:                    Sorted_Inner,
		empty_all:                  struct {
			x: string `json:",omitempty"`,
			y: Maybe(int) `json:",omitunset"`,
		},
		nested_empty:               []struct {
			k: string `json:",omitempty"`,
		},
		dict_str:                   map[string]string,
		dict_int:                   map[int]string,
		dict_enum:                  map[Big_Enum]i64,
	}

	sd := Sorted_Doc{
		z_field = -42,
		a_field = "0123456789abcdef0123456789abcdef", // exact 32 B clean ASCII
		m_thirty_two_byte_key_name_ = {-123.5, 45.0},
		b_inner = {zeta = {1e-5, 0.25, -0.0, 999999.9999}, alpha = {10, -20, 30}},
		nested_empty = {{}, {k = "live"}, {}},
	}
	sd.dict_str["b"] = "é"
	sd.dict_str["aa"] = "clean_string_over_thirty_two_bytes_long!"
	sd.dict_str["a"] = "x\"y\\z\n"
	sd.dict_int[10] = "ten"
	sd.dict_int[2] = "two"
	sd.dict_int[-1] = "neg"
	sd.dict_enum[.High] = 99
	sd.dict_enum[.Low] = 1

	for opts in ([?]json.Write_Options{
		{sort_keys = true},
		{sort_keys = true, indent = 2},
		{sort_keys = true, tab = true},
		{sort_keys = true, ascii = true},
		{sort_keys = true, indent = 2, ascii = true},
	}) {
		text, ok := marshal_text(t, &sd, opts)
		if !ok {
			continue
		}
		back: Sorted_Doc
		uerr := json.unmarshal(transmute([]u8)text, &back)
		testing.expectf(t, uerr == nil, "sort_keys unmarshal %v: %v\n%s", opts, uerr, text)
		testing.expectf(t, back.z_field == -42 && back.a_field == sd.a_field && len(back.b_inner.zeta) == 4, "sort_keys roundtrip %v", opts)
		testing.expectf(t, back.dict_str["aa"] == sd.dict_str["aa"] && back.dict_enum[.High] == 99 && back.dict_int[2] == "two", "sort_keys maps %v", opts)

		doc, berr := json.build(transmute([]u8)text)
		testing.expectf(t, berr == nil, "sort_keys build %v: %v", opts, berr)
		doc_text, _, werr := json.write(&doc, .Json, opts)
		testing.expectf(t, werr == nil && string(doc_text) == text, "sort_keys matches json.write %v: %v\ngot:  %s\nwant: %s", opts, werr, text, doc_text)
		json.destroy(&doc)
	}

	// `[]f64` and `[]i64` tight loops: empty, mixed, pretty, and NaN refusal mid-slice.
	empty_floats := []f64{}
	ef_text, ef_ok := marshal_text(t, &empty_floats, {indent = 2})
	testing.expect(t, ef_ok && ef_text == "[]")

	bad_slice := []f64{1.0, 2.5, math.nan_f64(), 3.0}
	_, bserr := json.marshal(&bad_slice, {indent = 2})
	bsr, bsok := bserr.(write.Refused)
	testing.expectf(t, bsok && bsr.why == .No_Spelling, "nan mid-slice: %v", bserr)

	// Invalid UTF-8 across inline (<=32), short, boundary (15,16,31,32,33), and multi-segment (512+) offsets.
	for bad_off in ([?]int{0, 1, 14, 15, 16, 17, 30, 31, 32, 33, 511, 512, 513}) {
		buf := make([]u8, max(bad_off + 4, 16))
		for k in 0 ..< len(buf) {
			buf[k] = 'a'
		}
		buf[bad_off] = 0x80
		s := string(buf[:bad_off + 2])
		for opts in ([?]json.Write_Options{{}, {ascii = true}}) {
			_, serr := json.marshal(&s, opts)
			sr, sok := serr.(write.Refused)
			testing.expectf(t, sok && sr.why == .No_Spelling, "bad utf8 @%d opts=%v: %v", bad_off, opts, serr)
		}
	}
	// Truncated lead byte at block boundary 15 followed by ASCII at 16, and exact 16-byte string ending in lead byte.
	for lead_case in ([?]string{"0123456789abcde\xe3x", "0123456789abcde\xe3"}) {
		lc := lead_case
		_, lerr := json.marshal(&lc)
		lr, lok := lerr.(write.Refused)
		testing.expectf(t, lok && lr.why == .No_Spelling, "truncated utf8 %q: %v", lc, lerr)
	}

	// `zmij` edge-case parity against `strconv.write_float` + `.0` for both f64 and f32.
	f64_edges := [?]f64{
		5e-324, 2.2250738585072009e-308, 2.2250738585072014e-308, 1e-4, 9.999999999999999e-5,
		0.5, 0.25, 1e-1, 1e5, 999999.0, 999999.5, 999999.9999999999, 1000000.0, 1e6, 1e23, 1.7976931348623157e308,
	}
	for fv in f64_edges {
		v := fv
		got, gok := marshal_text(t, &v)
		if !gok {
			continue
		}
		buf: [64]u8
		raw := strconv.write_float(buf[:62], fv, 'g', -1, 64, {})
		has_dot := false
		for c in transmute([]u8)raw {
			if c == '.' || c == 'e' || c == 'E' {
				has_dot = true
				break
			}
		}
		want := raw
		if !has_dot {
			buf[len(raw)], buf[len(raw) + 1] = '.', '0'
			want = string(buf[:len(raw) + 2])
		}
		testing.expectf(t, got == want, "zmij f64 %v: got %q, want %q", fv, got, want)
	}
	for f32v in ([?]f32{0.0, -0.0, 1.40129846e-45, 1.1754942e-38, 1e-4, 9.999999e-5, 999999.5, 1e6, 3.4028235e38}) {
		v := f32v
		got, gok := marshal_text(t, &v)
		if !gok {
			continue
		}
		buf: [64]u8
		raw := strconv.write_float(buf[:62], f64(f32v), 'g', -1, 32, {})
		has_dot := false
		for c in transmute([]u8)raw {
			if c == '.' || c == 'e' || c == 'E' {
				has_dot = true
				break
			}
		}
		want := raw
		if !has_dot {
			buf[len(raw)], buf[len(raw) + 1] = '.', '0'
			want = string(buf[:len(raw) + 2])
		}
		testing.expectf(t, got == want, "zmij f32 %v: got %q, want %q", f32v, got, want)
	}

	// Failing-allocator OOM sweep for `sort_keys = true` (covers both combined output+scratch and scratch-only failures).
	context.allocator = heap_alloc
	Sort_Sweep :: struct {
		d:          ^Sorted_Doc,
		opts:       json.Write_Options,
		out_alloc:  runtime.Allocator,
		split_mode: bool,
	}
	sweep_sorted :: proc(data: rawptr, a: runtime.Allocator) {
		ss := (^Sort_Sweep)(data)
		context.allocator = a
		out_a := ss.out_alloc if ss.split_mode else a
		out, err := json.marshal(ss.d, ss.opts, nil, out_a)
		if err == nil {
			delete(out, out_a)
		} else {
			_ = err.(runtime.Allocator_Error)
		}
	}
	for opts in ([?]json.Write_Options{{sort_keys = true}, {sort_keys = true, indent = 2}}) {
		ss_both := Sort_Sweep{d = &sd, opts = opts}
		sw_both := testkit.sweep_failures(sweep_sorted, &ss_both)
		testing.expectf(t, sw_both.bad == 0 && sw_both.refused >= 1, "sort_keys sweep %v: %v", opts, sw_both)

		ss_scratch := Sort_Sweep{d = &sd, opts = opts, out_alloc = heap_alloc, split_mode = true}
		sw_scratch := testkit.sweep_failures(sweep_sorted, &ss_scratch)
		testing.expectf(t, sw_scratch.bad == 0 && sw_scratch.refused >= 1, "sort_keys scratch sweep %v: %v", opts, sw_scratch)
	}
}

@(test)
json_marshal_wave2b_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap_alloc := context.allocator
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	// 1. Cyclic wrapper union (`U :: union { ^U }`) refuses cleanly as `.Malformed` across compact/pretty/sorted.
	Cyclic_Union :: union {
		^Cyclic_Union,
	}
	cyc: Cyclic_Union
	cyc = &cyc
	for opts in ([?]json.Write_Options{{}, {indent = 2}, {sort_keys = true}}) {
		_, cerr := json.marshal(&cyc, opts)
		r, rok := cerr.(write.Refused)
		testing.expectf(t, rok && r.why == .Malformed, "cyclic %v: %v", opts, cerr)
	}

	// 2. `is_empty` ignores dirty struct padding bytes, empty non-nil views, cleared containers, and `-` fields.
	Padded :: struct {
		a: u8,
		b: u64,
	}
	Skip_Only :: struct {
		secret: i64 `json:"-"`,
		zero:   i64,
	}
	Views :: struct {
		s:   string,
		xs:  []i64,
		dyn: [dynamic]i64,
		m:   map[string]i64,
	}
	Box :: struct {
		p:   Padded `json:",omitempty"`,
		sk:  Skip_Only `json:",omitempty"`,
		v:   Views `json:",omitempty"`,
		arr: [2]string `json:",omitempty"`,
		nz:  f64 `json:",omitempty"`,
	}
	bx: Box
	mem.set(&bx.p, 0xFF, size_of(Padded))
	bx.p.a, bx.p.b = 0, 0
	bx.sk = {secret = 777, zero = 0}
	buf := [4]u8{'a', 'b', 'c', 'd'}
	es := string(buf[0:0])
	nums := [2]i64{1, 2}
	bx.v.s = es
	bx.v.xs = nums[0:0]
	append(&bx.v.dyn, 1)
	clear(&bx.v.dyn)
	bx.v.m["k"] = 1
	clear(&bx.v.m)
	bx.arr = {es, es}
	bx.nz = math.copy_sign_f64(0.0, -1.0)
	text, ok := marshal_text(t, &bx)
	testing.expectf(t, ok && text == `{"nz":-0.0}`, "got: %s", text)

	// 3. `map[Long_Enum]string` into a failing sink exercises `put_string_sync` + sticky `out.err` without OOB.
	Long_Enum :: enum i64 {
		A                                              = 1,
		Very_Long_Enum_Key_Name_Over_Thirty_Two_Bytes_ = 2,
	}
	em := make(map[Long_Enum]string)
	em[.A] = strings.repeat("x", write.SINK_BYTES + 256)
	em[.Very_Long_Enum_Key_Name_Over_Thirty_Two_Bytes_] = "tail"
	fail_sink := io.Writer{
		procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
			return 0, .EOF
		},
	}
	serr := json.marshal_to(fail_sink, &em)
	io_err, is_io := serr.(io.Error)
	testing.expectf(t, is_io && io_err == .EOF, "failing sink enum map: %v", serr)

	// 4. `PRETTY` deeper than `JSON_LINE_MAX` (1024) containing a `[]i64` tight list, both succeeding and with failing sink.
	Deep_List :: struct {
		next: ^Deep_List `json:",omitempty"`,
		nums: []i64 `json:",omitempty"`,
	}
	head: Deep_List
	cur := &head
	for _ in 0 ..< 160 {
		cur.next = new(Deep_List)
		cur = cur.next
	}
	cur.nums = make([]i64, 512)
	for i in 0 ..< len(cur.nums) {
		cur.nums[i] = i64(i)
	}
	deep_bytes, derr := json.marshal(&head, {indent = 8})
	testing.expectf(t, derr == nil && len(deep_bytes) > 100_000, "deep pretty: %v", derr)
	back_deep: Deep_List
	testing.expect(t, json.unmarshal(deep_bytes, &back_deep) == nil)
	dserr := json.marshal_to(fail_sink, &head, {indent = 8})
	dio, is_dio := dserr.(io.Error)
	testing.expectf(t, is_dio && dio == .EOF, "deep pretty failing sink: %v", dserr)

	// 5. `mem.nil_allocator()` and zero `runtime.Allocator{}` return `.Out_Of_Memory` cleanly under `sort_keys`.
	pplan, pperr := json.plan_make(Inner, {}, heap_alloc)
	testing.expect(t, pperr == nil)
	defer json.plan_destroy(&pplan)
	in_v := Inner{a = 1, b = "x"}
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, aerr := json.marshal(&in_v, {sort_keys = true}, &pplan, bad_alloc)
		ae, is_ae := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_ae && ae == .Out_Of_Memory, "nil/zero alloc: %v", aerr)
	}

	// 6. Short-returning resize allocator forces `write.room` to drop `out.buf` to `nil`; must return `.Out_Of_Memory` without NULL deref.
	Short_Marshal_Alloc :: struct {
		backing: runtime.Allocator,
		resizes: int,
	}
	make_short :: proc(s: ^Short_Marshal_Alloc) -> runtime.Allocator {
		return {
			data = s,
			procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
				s := (^Short_Marshal_Alloc)(data)
				if mode == .Resize || mode == .Resize_Non_Zeroed {
					s.resizes += 1
					if old_memory != nil {
						runtime.mem_free_with_size(old_memory, old_size, s.backing, loc)
					}
					return runtime.mem_alloc(64, max(alignment, 1), s.backing, loc)
				}
				return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
			},
		}
	}
	Row :: struct {
		long_s: string,
		utf8_s: string,
		n:      i64,
	}
	rows := make([]Row, 200, heap_alloc)
	defer delete(rows, heap_alloc)
	for i in 0 ..< len(rows) {
		rows[i] = {
			long_s = "0123456789abcdef0123456789abcdef0123456789abcdef",
			utf8_s = "café-🚀-quote\"-newline\n-0123456789abcdef",
			n      = i64(i),
		}
	}
	rplan, rperr := json.plan_make([]Row, {}, heap_alloc)
	testing.expect(t, rperr == nil)
	defer json.plan_destroy(&rplan)
	for opts in ([?]json.Write_Options{{}, {indent = 2}, {ascii = true}, {indent = 2, ascii = true}, {sort_keys = true}}) {
		sa := Short_Marshal_Alloc{backing = heap_alloc}
		_, aerr := json.marshal(&rows, opts, &rplan, make_short(&sa))
		ae, is_ae := aerr.(runtime.Allocator_Error)
		testing.expectf(t, is_ae && ae == .Out_Of_Memory && sa.resizes > 0, "short-resize marshal opts=%v: %v (resizes=%d)", opts, aerr, sa.resizes)
	}
}

@(test)
marshal_scratch_allocator_and_sorted_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	heap_alloc := context.allocator

	// Single-buffer output allocator: only supports one live output buffer (alloc once, resize in place).
	// Any transient scratch allocated from this allocator would either increment `allocs > 1` or overwrite the buffer.
	Single_Buf_Alloc :: struct {
		buf:     []u8,
		allocs:  int,
		resizes: int,
		frees:   int,
	}
	single_buf_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		s := (^Single_Buf_Alloc)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			s.allocs += 1
			if size > len(s.buf) {
				return nil, .Out_Of_Memory
			}
			return s.buf[:size], nil
		case .Resize, .Resize_Non_Zeroed:
			s.resizes += 1
			if size > len(s.buf) {
				return nil, .Out_Of_Memory
			}
			return s.buf[:size], nil
		case .Free:
			s.frees += 1
		}
		return nil, nil
	}

	// Struct with > 64 fields in reverse alphabetical order so `Json_Sort_Prep` and `Direct_Sorted_Structs` spill past inline capacity.
	Wide_Struct :: struct {
		z01, z02, z03, z04, z05, z06, z07, z08, z09, z10: i64,
		y01, y02, y03, y04, y05, y06, y07, y08, y09, y10: i64,
		x01, x02, x03, x04, x05, x06, x07, x08, x09, x10: i64,
		w01, w02, w03, w04, w05, w06, w07, w08, w09, w10: i64,
		v01, v02, v03, v04, v05, v06, v07, v08, v09, v10: i64,
		u01, u02, u03, u04, u05, u06, u07, u08, u09, u10: i64,
		t01, t02, t03, t04, t05, t06, t07, t08, t09, t10: i64,
		a_tail:                                            string,
	}
	Omit_Row :: struct {
		zeta:  i64 `json:",omitempty"`,
		alpha: string `json:",omitempty"`,
		mid:   bool `json:",omitempty"`,
	}
	Big_Sorted :: struct {
		z_wide:   Wide_Struct,
		m_str:    map[string]string,
		m_int:    map[string]i64,
		m_struct: map[string]Inner,
		a_rows:   []Omit_Row,
	}

	data_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&data_arena, heap_alloc, heap_alloc, 64 * 1024)
	defer mem.dynamic_arena_destroy(&data_arena)
	da := mem.dynamic_arena_allocator(&data_arena)

	bs: Big_Sorted
	bs.z_wide.z01 = 1
	bs.z_wide.t01 = 70
	bs.z_wide.a_tail = "end"
	bs.a_rows = make([]Omit_Row, 4, da)
	bs.a_rows[0] = {zeta = 9, alpha = "first"}
	bs.a_rows[1] = {}
	bs.a_rows[2] = {mid = true}
	bs.a_rows[3] = {zeta = 1, alpha = "last", mid = true}

	bs.m_str = make(map[string]string, 400, da)
	bs.m_int = make(map[string]i64, 400, da)
	bs.m_struct = make(map[string]Inner, 400, da)

	// Populate >= 300 entries to exercise radix sort, shared >8-byte prefixes, exact 8-byte boundaries, and embedded NULs.
	edge_keys := [?]string{
		"",
		"a",
		"a\x00",
		"a\x00a",
		"a\x00b",
		"1234567",
		"1234567\x00x",
		"1234567\x00y",
		"12345678",
		"12345678\x00",
		"12345678\x00a",
		"12345678\x00b",
		"12345678\x00\x00\x00\x00\x00\x00\x00\x00a",
		"12345678\x00\x00\x00\x00\x00\x00\x00\x00b",
		"123456789",
		"123456780",
		"same_prefix_over_sixteen_bytes_001",
		"same_prefix_over_sixteen_bytes_002",
		"same_prefix_over_sixteen_bytes_000",
	}
	for ek, idx in edge_keys {
		bs.m_str[ek] = ek
		bs.m_int[ek] = i64(idx)
		bs.m_struct[ek] = {a = idx, b = "e"}
	}
	for i in 0 ..< 320 {
		nbuf: [32]u8
		d := strconv.write_int(nbuf[:], i64(1000 + i), 10)
		// Reverse insert order with shared 12-byte prefix to force multi-pass radix + equal-word sub-runs.
		k := strings.concatenate({"shared_pfx_0", d}, da)
		bs.m_str[k] = d
		bs.m_int[k] = i64(i)
		bs.m_struct[k] = {a = i, b = d}
	}

	plan, perr := json.plan_make(Big_Sorted, {}, heap_alloc)
	testing.expect(t, perr == nil)
	defer json.plan_destroy(&plan)

	out_backing := make([]u8, 256 * 1024, heap_alloc)
	defer delete(out_backing, heap_alloc)

	tf := testkit.Failing{backing = context.temp_allocator, fail_at = -1}
	saved_temp := context.temp_allocator
	context.temp_allocator = testkit.failing_allocator(&tf)
	defer context.temp_allocator = saved_temp

	for opts in ([?]json.Write_Options{{sort_keys = true}, {sort_keys = true, indent = 2}}) {
		sba := Single_Buf_Alloc{buf = out_backing}
		out_alloc := runtime.Allocator{single_buf_proc, &sba}

		scratch_track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&scratch_track, heap_alloc)
		defer mem.tracking_allocator_destroy(&scratch_track)

		context.allocator = mem.tracking_allocator(&scratch_track)
		text, merr := json.marshal(&bs, opts, &plan, out_alloc)
		context.allocator = heap_alloc
		testing.expectf(t, merr == nil && len(text) > 0, "single-buf sorted marshal opts=%v: %v", opts, merr)
		// Output allocator must receive ONLY the single output buffer allocation and zero sort-scratch allocations.
		testing.expectf(t, sba.allocs == 1 && sba.frees == 0, "output alloc got scratch opts=%v: allocs=%d resizes=%d frees=%d", opts, sba.allocs, sba.resizes, sba.frees)
		// Scratch allocator must have served transient sort/prep allocations and freed all of them cleanly.
		testing.expectf(t, scratch_track.total_allocation_count > 0 && len(scratch_track.allocation_map) == 0 && len(scratch_track.bad_free_array) == 0,
			"scratch tracking opts=%v: total=%d leaked=%d bad_frees=%d", opts, scratch_track.total_allocation_count, len(scratch_track.allocation_map), len(scratch_track.bad_free_array))

		// Output must parse cleanly and match `json.write(..., opts)` byte-for-byte.
		doc, berr := json.build(text, .Json, {}, heap_alloc)
		testing.expectf(t, berr == nil, "build sorted big opts=%v: %v", opts, berr)
		defer json.destroy(&doc)
		want, _, werr := json.write(&doc, .Json, opts, heap_alloc)
		testing.expectf(t, werr == nil && string(want) == string(text), "sorted parity mismatch opts=%v: werr=%v len=%d/%d", opts, werr, len(text), len(want))
		delete(want, heap_alloc)
	}
	testing.expect_value(t, tf.count, 0)

	// Zero `context.allocator = {}` falls back cleanly to the caller's output `allocator`.
	{
		saved := context.allocator
		context.allocator = {}
		text, merr := json.marshal(&bs, {sort_keys = true}, &plan, heap_alloc)
		context.allocator = saved
		testing.expectf(t, merr == nil && len(text) > 0, "zero context.allocator fallback: %v", merr)
		delete(text, heap_alloc)
	}

	// Sorted flat string maps: invalid UTF-8 key/value refusal and failing sink propagation.
	{
		bad_k := make(map[string]string, 4, da)
		bad_k["ok"] = "v"
		bad_k["bad\xff"] = "v"
		_, err := json.marshal(&bad_k, {sort_keys = true}, nil, heap_alloc)
		r, ok := err.(write.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]string bad key: %v", err)

		bad_v := make(map[string]string, 4, da)
		bad_v["a"] = "ok"
		bad_v["b"] = "bad\xfe"
		_, err = json.marshal(&bad_v, {sort_keys = true}, nil, heap_alloc)
		r, ok = err.(write.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]string bad val: %v", err)

		bad_ik := make(map[string]i64, 4, da)
		bad_ik["bad\x80"] = 1
		_, err = json.marshal(&bad_ik, {sort_keys = true}, nil, heap_alloc)
		r, ok = err.(write.Refused)
		testing.expectf(t, ok && r.why == .No_Spelling, "sorted map[string]i64 bad key: %v", err)

		fail_sink := io.Writer{
			procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
				return 0, .EOF
			},
		}
		serr := json.marshal_to(fail_sink, &bs.m_str, {sort_keys = true}, nil, heap_alloc)
		io_err, is_io := serr.(io.Error)
		testing.expectf(t, is_io && io_err == .EOF, "sorted flat map failing sink: %v", serr)
	}

	// OOM sweep on the large spilled-struct + large-map document (both scratch-only and combined).
	Big_Sweep :: struct {
		bs:         ^Big_Sorted,
		plan:       ^json.Plan,
		out_alloc:  runtime.Allocator,
		split_mode: bool,
	}
	sweep_big :: proc(data: rawptr, a: runtime.Allocator) {
		s := (^Big_Sweep)(data)
		context.allocator = a
		out_a := s.out_alloc if s.split_mode else a
		out, err := json.marshal(s.bs, {sort_keys = true}, s.plan, out_a)
		if err == nil {
			delete(out, out_a)
		} else {
			_ = err.(runtime.Allocator_Error)
		}
	}
	b_both := Big_Sweep{bs = &bs, plan = &plan}
	sw_both := testkit.sweep_failures(sweep_big, &b_both)
	testing.expectf(t, sw_both.bad == 0 && sw_both.refused >= 1, "big sorted sweep: %v", sw_both)

	b_scratch := Big_Sweep{bs = &bs, plan = &plan, out_alloc = heap_alloc, split_mode = true}
	sw_scratch := testkit.sweep_failures(sweep_big, &b_scratch)
	testing.expectf(t, sw_scratch.bad == 0 && sw_scratch.refused >= 1, "big sorted scratch sweep: %v", sw_scratch)
}
