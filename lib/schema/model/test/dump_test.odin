// Dumps: options, keys of every origin, defaults, cycles and stream round trips.
package model_test

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:test/util"

@(test)
defaults_constants_conversions_factories_and_isolation :: proc(t: ^testing.T) {
	util.deadline(t)
	Counter :: struct {
		count: i32,
		ratio: f64,
		nick:  Maybe(string),
		name:  string,
		small: u8,
		tags:  []string,
		id:    int,
		set:   model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Counter, "count", 5), nil)
	testing.expect_value(t, model.register(&reg, Counter, "ratio", 1), nil)
	testing.expect_value(t, model.register(&reg, Counter, "nick", "x"), nil)
	testing.expect_value(t, model.register(&reg, Counter, "small", 200), nil)
	testing.expect_value(t, model.register(&reg, Counter, "tags", []string{"new"}), nil)
	testing.expect_value(t, model.register(&reg, Counter, "id", proc(allocator: runtime.Allocator) -> int {
		return 42
	}), runtime.Allocator_Error.None)

	// Invalid defaults refused at registration.
	for bad_err in ([?]model.Error{
		model.register(&reg, Counter, "small", 300),
		model.register(&reg, Counter, "count", 1.5),
		model.register(&reg, Counter, "name", 5),
	}) {
		me, ok := bad_err.(model.Model_Error)
		testing.expect(t, ok && me.kind == .Wrong_Kind)
	}

	m, cerr := model.compile(&reg, Counter)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	c1, c2: Counter
	defer model.free_value(&c1, type_info_of(Counter), a)
	defer model.free_value(&c2, type_info_of(Counter), a)

	testing.expect_value(t, both_load(t, &m, `{"name": "ada"}`, &c1, allocator = a), nil)
	testing.expect(t, c1.count == 5 && c1.ratio == 1 && c1.nick.? == "x" && c1.small == 200 && c1.id == 42)
	testing.expect(t, len(c1.tags) == 1 && c1.tags[0] == "new")
	testing.expect(t, model.was_set(&m, Counter, c1.set, "name") && !model.was_set(&m, Counter, c1.set, "count"))

	testing.expect_value(t, both_load(t, &m, `{"name": "bob"}`, &c2, allocator = a), nil)
	testing.expect(t, raw_data(c1.tags) != raw_data(c2.tags))
	testing.expect_value(t, c2.tags[0], "new")
}

@(test)
dump_options_and_stream_round_trip :: proc(t: ^testing.T) {
	util.deadline(t)
	Note :: struct {
		id:    i64 `model:"read_only"`,
		title: string `model:"len>=2"`,
		body:  Maybe(string) `model:"optional"`,
		level: int,
		pass:  string `model:"write_only,optional"`,
		set:   model.Fields_Set,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Note, "level", 5), nil)

	m, cerr := model.compile(&reg, Note)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	n: Note
	defer model.free_value(&n, type_info_of(Note), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"title":"hi","pass":"secret"}`, &n), nil)
	n.id = 7

	d_all, e1 := dumped(&m, &n)
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, d_all, `{"id":7,"title":"hi","body":null,"level":5}`)

	d_none, e2 := dumped(&m, &n, {exclude_none = true})
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, d_none, `{"id":7,"title":"hi","level":5}`)

	d_def, e3 := dumped(&m, &n, {exclude_defaults = true})
	testing.expect_value(t, e3, nil)
	testing.expect_value(t, d_def, `{"id":7,"title":"hi"}`)

	// `dump` spells the document through the format's writer, and `dump_stream` writes the same bytes.
	bytes, e4 := model.dump(&m, &n, core_write_mock, {exclude_none = true})
	defer delete(bytes)
	testing.expect_value(t, e4, nil)
	testing.expect_value(t, string(bytes), d_none)

	b2 := strings.builder_make()
	defer strings.builder_destroy(&b2)
	serr2 := model.dump_stream(strings.to_writer(&b2), &m, &n, core_write_mock_to, {exclude_none = true})
	testing.expect_value(t, serr2, nil)
	testing.expect_value(t, strings.to_string(b2), d_none)

	// `dump` with `check = true` refuses an invalid value as `.Check_Failed` and writes nothing.
	bad := Note{title = "a"}
	sink: model.Sink
	defer model.destroy(&sink)
	d_bad, bad_err := model.dump(&m, &bad, core_write_mock, {check = true}, sink = &sink)
	testing.expect(t, d_bad == nil)
	me, ok := bad_err.(model.Model_Error)
	testing.expect(t, ok && me.kind == .Check_Failed && me.want.text == "too_short")
	testing.expect_value(t, len(sink.entries), 1)
}

@(test)
dump_cycle_depth_sink_and_nested_capture_pointer :: proc(t: ^testing.T) {
	util.deadline(t)

	// A cyclic pointer stops cleanly at `tape.DEFAULT_DEPTH` (`Exceeded{kind = .Depth}`) however the dump is spelled.
	Cycle :: struct { next: ^Cycle `model:"optional"` }
	mc, cerr := model.compile(nil, Cycle)
	defer model.destroy(&mc)
	testing.expect_value(t, cerr, nil)
	cyc: Cycle
	cyc.next = &cyc
	_, cderr := model.dump_document(&mc, &cyc)
	te1, is_te1 := cderr.(tape.Error)
	exc1, is_exc1 := te1.(tape.Exceeded)
	testing.expect(t, is_te1 && is_exc1 && exc1.kind == .Depth)
	_, jderr := dumped(&mc, &cyc)
	te2, is_te2 := jderr.(tape.Error)
	exc2, is_exc2 := te2.(tape.Exceeded)
	testing.expect(t, is_te2 && is_exc2 && exc2.kind == .Depth)

	Child_Cap :: struct {
		k:     i32,
		extra: map[string]i32 `stury:",unknown"`,
	}
	Child_Nan :: struct { f: f64 }
	Parent :: struct {
		child: Child_Cap `model:"optional"`,
		items: []Child_Cap `model:"optional"`,
		nan_c: Child_Nan `model:"optional"`,
	}
	mp, mperr := model.compile(nil, Parent)
	defer model.destroy(&mp)
	testing.expect_value(t, mperr, nil)

	ex := make(map[string]i32); defer delete(ex); ex["k"] = 99
	// A nested capture's duplicate key is reported under its struct field `"/child/k"`.
	p1 := Parent{child = {k = 1, extra = ex}}
	s1, s2: model.Sink; defer model.destroy(&s1); defer model.destroy(&s2)
	doc1, de1 := model.dump_document(&mp, &p1, {}, &s1)
	defer tape.destroy(&doc1)
	testing.expect(t, de1 != nil && len(s1.entries) == 1 && s1.entries[0].kind == .Duplicate_Key && s1.entries[0].pointer == "/child/k")
	_, je1 := dumped(&mp, &p1, {}, &s2)
	me1, _ := de1.(model.Model_Error); me2, _ := je1.(model.Model_Error)
	testing.expect(t, je1 != nil && me1.pointer == "/child/k" && me2.pointer == "/child/k")
	testing.expect(t, len(s2.entries) == 1 && s2.entries[0].pointer == "/child/k")

	// Under a slice element `"/items/1/k"`.
	p2 := Parent{items = []Child_Cap{{k = 1}, {k = 2, extra = ex}}}
	s3, s4: model.Sink; defer model.destroy(&s3); defer model.destroy(&s4)
	_, _ = model.dump_document(&mp, &p2, {}, &s3)
	_, je2 := dumped(&mp, &p2, {}, &s4)
	me3, _ := je2.(model.Model_Error)
	testing.expect(t, je2 != nil && me3.pointer == "/items/1/k")
	testing.expect(t, len(s3.entries) == 1 && s3.entries[0].pointer == "/items/1/k")
	testing.expect(t, len(s4.entries) == 1 && s4.entries[0].pointer == "/items/1/k")

	// A nested non-finite number is reported to the sink however the dump is spelled.
	p3 := Parent{nan_c = {f = math.nan_f64()}}
	s5, s6: model.Sink; defer model.destroy(&s5); defer model.destroy(&s6)
	_, de5 := model.dump_document(&mp, &p3, {}, &s5)
	testing.expect(t, de5 != nil && len(s5.entries) == 1 && s5.entries[0].kind == .Non_Finite && s5.entries[0].pointer == "/nan_c/f")
	p4 := Parent{nan_c = {f = math.inf_f64(1)}}
	_, je6 := dumped(&mp, &p4, {}, &s6)
	me6, is_me6 := je6.(model.Model_Error)
	testing.expect(t, is_me6 && me6.kind == .Non_Finite)
	testing.expect(t, len(s6.entries) == 1 && s6.entries[0].kind == .Non_Finite && s6.entries[0].pointer == "/nan_c/f")
}

@(private = "file")
Long_Tag_Arm :: struct {
	v: i32,
}

@(private = "file")
Long_Tag_Other :: struct {
	w: string,
}

@(private = "file")
Long_Tag_Union :: union {
	Long_Tag_Arm,
	Long_Tag_Other,
}

@(private = "file")
Dump_Key_Rec :: struct {
	pad:    string,
	cafe:   i32 `stury:"café_123456789012345678"`,
	scores: map[string]i32,
	u:      Long_Tag_Union,
	val:    rules.Value `model:"optional"`,
	extra:  map[string]i32 `stury:",unknown"`,
}

// A dump spells a struct key with non-ASCII bytes, a map key, a capture key, a union tag key and a `rules.Value` key,
// each 16 to 32 bytes long, whatever the length of the text before it.
@(test)
model_streaming_dump_keys_of_every_origin :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Long_Tag_Union, mode = .Tag, tag = "long_union_tag_key_24chr"}), nil)

	m, cerr := model.compile(&reg, Dump_Key_Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	scores := make(map[string]i32)
	defer delete(scores)
	scores["k16_123456789012"] = 1
	scores["k24_12345678901234567890"] = 2
	scores["k32_1234567890123456789012345678"] = 3

	extra := make(map[string]i32)
	defer delete(extra)
	extra["cap_key_20_123456789"] = 10
	extra["cap_key_32_123456789012345678901"] = 20

	val_members := []rules.Member_Value{
		{key = "val_key_16_12345", value = i64(1)},
		{key = "val_key_28_12345678901234567", value = i64(2)},
		{key = "val_key_32_123456789012345678901", value = i64(3)},
	}

	base_pad := strings.repeat("a", 4096)
	defer delete(base_pad)
	for pad_len in 3980 ..< 4080 {
		rec := Dump_Key_Rec{
			pad    = base_pad[:pad_len],
			cafe   = 7,
			scores = scores,
			u      = Long_Tag_Arm{v = 9},
			val    = rules.Value(val_members),
			extra  = extra,
		}
		text, err := dumped(&m, &rec)
		testing.expect_value(t, err, nil)
		for want in ([]string{
			`"café_123456789012345678":7`,
			`"k16_123456789012":1`,
			`"k24_12345678901234567890":2`,
			`"k32_1234567890123456789012345678":3`,
			`"long_union_tag_key_24chr":"Long_Tag_Arm"`,
			`"val_key_16_12345":1`,
			`"val_key_28_12345678901234567":2`,
			`"val_key_32_123456789012345678901":3`,
			`"cap_key_20_123456789":10`,
			`"cap_key_32_123456789012345678901":20`,
		}) {
			if !strings.contains(text, want) {
				testing.expectf(t, false, "pad %d: %s missing in %s", pad_len, want, text[pad_len:])
				return
			}
		}
	}
}

@(private = "file")
Named :: struct {
	name: string `model:"validate=not_registered"`,
}

@(test)
dump_check_keeps_the_kind_of_a_failure_that_is_not_a_refused_value :: proc(t: ^testing.T) {
	util.deadline(t)
	m, cerr := model.compile_with_opts(nil, Named, {defer_validators = true})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v := Named{name = "n"}
	_, err := dumped(&m, &v, {check = true})
	defer model.error_destroy(err)
	me, ok := err.(model.Model_Error)
	testing.expect(t, ok && me.kind == .Missing_Validator)
}

@(test)
compile_and_dump_document_free_all_plan_and_scratch_memory :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		a:      string,
		b:      i64 `model:"optional"`,
		hidden: string `model:"write_only,optional"`,
		secret: string `model:"secret"`,
		empty:  string `stury:",omitempty"`,
		set:    model.Fields_Set,
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	{
		reg: model.Registry
		defer model.destroy(&reg)
		testing.expect_value(t, model.register(&reg, Rec, "b", 7), nil)

		m, cerr := model.compile(&reg, Rec, allocator = a)
		defer model.destroy(&m)
		testing.expect_value(t, cerr, nil)

		v := Rec{a = "ok", b = 7, hidden = "no", secret = "shh"}
		for dopts in ([]model.Dump_Opts{{}, {exclude_defaults = true}, {exclude_unset = true}, {redact = true}}) {
			doc, derr := model.dump_document(&m, &v, dopts, nil, a)
			testing.expect_value(t, derr, nil)
			tape.destroy(&doc)
		}
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}
