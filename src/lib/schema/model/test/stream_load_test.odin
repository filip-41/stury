// Loads through the streaming walk: values, errors, fallbacks, budgets, duplicate keys and leaks.
package model_test

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
g_indirect_calls: [10]int

@(private = "file")
g_pointer_calls: int

@(test)
stream_indirect_skips_after_and_number_text_alloc_on_fail :: proc(t: ^testing.T) {
	util.deadline(t)

	Color :: enum u8 { Red = 1, Blue = 2 }
	S2 :: struct {
		cs:    cstring           `model:"len>=5"`,
		nt:    model.Number_Text `model:">=10"`,
		dec:   model.Decimal     `model:">=10"`,
		tm:    time.Time         `model:"optional"`,
		uid:   uuid.Identifier   `model:"optional"`,
		bs:    []u8              `model:"len>=4"`,
		b64:   model.Base64      `model:"optional"`,
		hx:    model.Hex         `model:"optional"`,
		ce:    Color             `model:"optional"`,
		p_str: ^string           `model:"optional"`,
		m_str: Maybe(string)     `model:"optional"`,
	}
	reg: model.Registry; defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Enum_Rule{type = Color, by_number = true}), nil)
	testing.expect_value(t, model.register(&reg, S2, "cs", proc(_: cstring, _r: ^model.Report) { g_indirect_calls[0] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "nt", proc(_: model.Number_Text, _r: ^model.Report) { g_indirect_calls[1] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "dec", proc(_: model.Decimal, _r: ^model.Report) { g_indirect_calls[2] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "tm", proc(_: time.Time, _r: ^model.Report) { g_indirect_calls[3] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "uid", proc(_: uuid.Identifier, _r: ^model.Report) { g_indirect_calls[4] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "bs", proc(_: []u8, _r: ^model.Report) { g_indirect_calls[5] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "b64", proc(_: model.Base64, _r: ^model.Report) { g_indirect_calls[6] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "hx", proc(_: model.Hex, _r: ^model.Report) { g_indirect_calls[7] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "ce", proc(_: Color, _r: ^model.Report) { g_indirect_calls[8] += 1 }), nil)
	testing.expect_value(t, model.register(&reg, S2, "m_str", proc(_: Maybe(string), _r: ^model.Report) { g_indirect_calls[9] += 1 }), nil)

	m, cerr := model.compile(&reg, S2)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	Ptr_After :: struct { p: ^i32 }
	rp: model.Registry; defer model.destroy(&rp)
	testing.expect_value(t, model.register(&rp, Ptr_After, "p", proc(v: ^i32, r: ^model.Report) { if v != nil && v^ == 7 { g_pointer_calls += 1 } }), nil)
	mp, mperr := model.compile(&rp, Ptr_After); defer model.destroy(&mp); testing.expect_value(t, mperr, nil)

	Nt_Only :: struct { nt: model.Number_Text `model:">=100"` }
	mnt, mnterr := model.compile(nil, Nt_Only)
	defer model.destroy(&mnt)
	testing.expect_value(t, mnterr, nil)

	for path in Load_Path {
		g_indirect_calls = {}
		sink: model.Sink; defer model.destroy(&sink)
		out: S2
		defer model.free_value(&out, type_info_of(S2), context.allocator)
		bad_text := `{"cs":"hi","nt":5,"dec":3,"tm":"not-a-time","uid":"bad-uuid","bs":"AQ","b64":"!!!","hx":"zz","ce":99,"p_str":123,"m_str":null}`
		err := load_by(path, &m, bad_text, &out, &sink)
		testing.expect(t, err != nil && len(sink.entries) == 10)
		for i in 0 ..< 9 { testing.expect_value(t, g_indirect_calls[i], 0) }
		testing.expect_value(t, g_indirect_calls[9], 1)

		g_pointer_calls = 0
		pa: Ptr_After; defer model.free_value(&pa, type_info_of(Ptr_After), context.allocator)
		testing.expect_value(t, load_by(path, &mp, `{"p":7}`, &pa), nil)
		testing.expect_value(t, g_pointer_calls, 1)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		alloc := mem.tracking_allocator(&track)

		nsink: model.Sink
		model.sink_init(&nsink, context.allocator)
		defer model.destroy(&nsink)
		nout: Nt_Only
		nerr := load_by(path, &mnt, `{"nt":42}`, &nout, &nsink, {scratch = context.allocator}, alloc)
		testing.expect(t, nerr != nil && len(nsink.entries) == 1)
		testing.expect_value(t, track.total_memory_allocated, 0)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

@(test)
walk_fail_silent_aborts_emit_without_phantom_too_few :: proc(t: ^testing.T) {
	util.deadline(t)

	Raw_Wrap :: struct { items: []typed.Raw }
	Nan_Wrap :: struct { items: []f64 }

	make_min2_desc :: proc(alloc: runtime.Allocator) -> rules.Description {
		d: rules.Description
		d.allocator, d.nodes.allocator, d.objects.allocator = alloc, alloc, alloc
		d.names = make(map[rules.Node_Index]string, 4, alloc)
		any_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
		arr_i := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Array}, rules = {min_items = 2}, array = -1, object = -1})
		mems := make([]rules.Member, 1, alloc)
		mems[0] = {name = "items", node = arr_i}
		append(&d.objects, rules.Object{members = mems, additional = any_n, keys = rules.NONE})
		d.root = rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
		return d
	}

	d := make_min2_desc(context.allocator)
	defer rules.description_destroy(&d)

	reg1: model.Registry; defer model.destroy(&reg1)
	testing.expect_value(t, model.register(&reg1, Raw_Wrap, &d), runtime.Allocator_Error.None)
	mr, mrc := model.compile(&reg1, Raw_Wrap); defer model.destroy(&mr)
	testing.expect_value(t, mrc, nil)
	rsink: model.Sink; defer model.destroy(&rsink)
	rv := Raw_Wrap{items = []typed.Raw{typed.Raw("1"), typed.Raw("2")}}
	testing.expect_value(t, model.validate(&mr, &rv, &rsink), nil)
	testing.expect_value(t, len(rsink.entries), 0)

	reg2: model.Registry; defer model.destroy(&reg2)
	testing.expect_value(t, model.register(&reg2, Nan_Wrap, &d), runtime.Allocator_Error.None)
	mn, mnc := model.compile(&reg2, Nan_Wrap); defer model.destroy(&mn)
	testing.expect_value(t, mnc, nil)
	nsink: model.Sink; defer model.destroy(&nsink)
	nv := Nan_Wrap{items = []f64{math.nan_f64(), 1.0}}
	verr := model.validate(&mn, &nv, &nsink)
	defer model.error_destroy(verr)
	testing.expect(t, verr != nil && len(nsink.entries) == 1 && nsink.entries[0].kind == .Non_Finite && nsink.entries[0].pointer == "/items/0")
}

@(test)
stream_out_of_order_nested_struct_step_pointer :: proc(t: ^testing.T) {
	util.deadline(t)

	Inner :: struct {
		x:   i32 `model:">=0,<=10"`,
		req: i32,
	}
	Outer :: struct {
		a: Inner `model:"optional"`,
		b: i32   `model:"optional"`,
		s: []i32 `model:"optional"`,
	}
	m, cerr := model.compile(nil, Outer); defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for policy in ([]tape.Duplicates{.Refuse, .Last}) {
		for path in Load_Path {
			sink: model.Sink; defer model.destroy(&sink)
			out: Outer; defer model.free_value(&out, type_info_of(Outer), context.allocator)
			src := `{"b":1,"a":{"x":999}}`
			err := load_by(path, &m, src, &out, &sink, {dups = policy})
			testing.expect(t, err != nil && len(sink.entries) == 2)
			if len(sink.entries) == 2 {
				testing.expect_value(t, sink.entries[0].kind, model.Error_Kind.Above_Maximum)
				testing.expect_value(t, sink.entries[0].pointer, "/a/x")
				testing.expect_value(t, sink.entries[1].kind, model.Error_Kind.Missing_Field)
				testing.expect_value(t, sink.entries[1].pointer, "/a/req")
			}

			model.sink_clear(&sink)
			out2: Outer; defer model.free_value(&out2, type_info_of(Outer), context.allocator)
			src2 := `{"b":1,"a":{"x":5,"req":2},"s":["bad"]}`
			err2 := load_by(path, &m, src2, &out2, &sink, {dups = policy})
			testing.expect(t, err2 != nil && len(sink.entries) == 1)
			if len(sink.entries) == 1 {
				testing.expect_value(t, sink.entries[0].kind, model.Error_Kind.Wrong_Kind)
				testing.expect_value(t, sink.entries[0].pointer, "/s/0")
			}
		}
	}
}

@(private = "file")
Stream_Color :: enum u8 {
	Red   = 1,
	Green = 2,
	Blue  = 3,
}

@(private = "file")
Stream_Code :: enum i32 {
	Ok  = 200,
	Bad = 400,
}

@(private = "file")
Stream_Inner :: struct {
	x: i64 `model:">=0"`,
	y: string `model:"len<=32,optional"`,
}

@(private = "file")
Stream_Rich :: struct {
	_set:     model.Fields_Set,
	flag:     bool,
	wflag:    b32 `model:"optional"`,
	i8v:      i8 `model:">=-10,<=10"`,
	u16v:     u16 `model:"optional"`,
	i64v:     i64 `model:">=1"`,
	u64v:     u64 `model:"optional"`,
	f32v:     f32 `model:"optional"`,
	f64v:     f64 `model:">=0,<=1000"`,
	text:     string `model:"len>=1,len<=256"`,
	pat:      string `model:"pattern=^req-[0-9a-f]{4}$"`,
	mail:     model.Email `model:"optional"`,
	cs:       cstring `model:"optional"`,
	raw_b:    []u8 `model:"optional"`,
	b64:      model.Base64 `model:"optional"`,
	hx:       model.Hex `model:"optional"`,
	dec:      model.Decimal `model:"optional"`,
	num:      model.Number_Text `model:"optional"`,
	when_t:   time.Time `model:"optional"`,
	uid:      uuid.Identifier `model:"optional"`,
	color:    Stream_Color `model:"optional"`,
	code:     Stream_Code `model:"optional"`,
	opt_i:    Maybe(i64) `model:"optional"`,
	ptr_s:    ^Stream_Inner `model:"optional"`,
	nums:     []i64 `model:"len<=5,optional"`,
	dyn_s:    [dynamic]string `model:"optional"`,
	arr:      [3]i32 `model:"optional"`,
	scores:   map[string]i64 `model:"optional"`,
	by_id:    map[i32]string `model:"optional"`,
	nested:   Stream_Inner,
	ro:       i64 `model:"read_only"`,
	wo:       string `model:"write_only,optional"`,
	om_empty: string `stury:",omitempty" model:"optional"`,
	om_unset: Maybe(string) `stury:",omitunset" model:"optional"`,
	def_str:  string `model:"optional"`,
	def_num:  i64 `model:"optional"`,
}

// Wide structs (over 128 fields): `Wide_140` with `Fields_Set`, bounds and a required field, `Wide_140_Plain` without
// any of them, which leaves the struct close on its cheapest path.
@(private = "file")
Wide_140 :: struct {
	set:                                                        model.Fields_Set,
	f000, f001, f002, f003, f004, f005, f006, f007, f008, f009: int `model:">=0,optional"`,
	f010, f011, f012, f013, f014, f015, f016, f017, f018, f019: int `model:">=0,optional"`,
	f020, f021, f022, f023, f024, f025, f026, f027, f028, f029: int `model:">=0,optional"`,
	f030, f031, f032, f033, f034, f035, f036, f037, f038, f039: int `model:">=0,optional"`,
	f040, f041, f042, f043, f044, f045, f046, f047, f048, f049: int `model:">=0,optional"`,
	f050, f051, f052, f053, f054, f055, f056, f057, f058, f059: int `model:">=0,optional"`,
	f060, f061, f062, f063, f064, f065, f066, f067, f068, f069: int `model:">=0,optional"`,
	f070, f071, f072, f073, f074, f075, f076, f077, f078, f079: int `model:">=0,optional"`,
	f080, f081, f082, f083, f084, f085, f086, f087, f088, f089: int `model:">=0,optional"`,
	f090, f091, f092, f093, f094, f095, f096, f097, f098, f099: int `model:">=0,optional"`,
	f100, f101, f102, f103, f104, f105, f106, f107, f108, f109: int `model:">=0,optional"`,
	f110, f111, f112, f113, f114, f115, f116, f117, f118, f119: int `model:">=0,optional"`,
	f120, f121, f122, f123, f124, f125, f126, f127, f128, f129: int `model:">=0,optional"`,
	f130, f131, f132, f133, f134, f135, f136, f137:             int `model:">=0,optional"`,
	f138:                                                       int `model:">=0"`,
	f139:                                                       string `model:"len>=2,optional"`,
}

@(private = "file")
Wide_140_Plain :: struct {
	f000, f001, f002, f003, f004, f005, f006, f007, f008, f009: i32 `model:"optional"`,
	f010, f011, f012, f013, f014, f015, f016, f017, f018, f019: i32 `model:"optional"`,
	f020, f021, f022, f023, f024, f025, f026, f027, f028, f029: i32 `model:"optional"`,
	f030, f031, f032, f033, f034, f035, f036, f037, f038, f039: i32 `model:"optional"`,
	f040, f041, f042, f043, f044, f045, f046, f047, f048, f049: i32 `model:"optional"`,
	f050, f051, f052, f053, f054, f055, f056, f057, f058, f059: i32 `model:"optional"`,
	f060, f061, f062, f063, f064, f065, f066, f067, f068, f069: i32 `model:"optional"`,
	f070, f071, f072, f073, f074, f075, f076, f077, f078, f079: i32 `model:"optional"`,
	f080, f081, f082, f083, f084, f085, f086, f087, f088, f089: i32 `model:"optional"`,
	f090, f091, f092, f093, f094, f095, f096, f097, f098, f099: i32 `model:"optional"`,
	f100, f101, f102, f103, f104, f105, f106, f107, f108, f109: i32 `model:"optional"`,
	f110, f111, f112, f113, f114, f115, f116, f117, f118, f119: i32 `model:"optional"`,
	f120, f121, f122, f123, f124, f125, f126, f127, f128, f129: i32 `model:"optional"`,
	f130, f131, f132, f133, f134, f135, f136, f137, f138, f139: i32 `model:"optional"`,
}

@(test)
model_streaming_load_and_dump_parity :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Enum_Rule{type = Stream_Color, by_number = false}), nil)
	testing.expect_value(t, model.register(&reg, model.Enum_Rule{type = Stream_Code, by_number = true}), nil)
	testing.expect_value(t, model.register(&reg, Stream_Rich, "def_str", "local"), nil)
	testing.expect_value(t, model.register(&reg, Stream_Rich, "def_num", i64(42)), nil)

	m, cerr := model.compile(&reg, Stream_Rich)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	src := `{` +
		`"flag":true,"wflag":true,"i8v":-5,"u16v":600,"i64v":9999999999,"u64v":123456,"f32v":1.5,"f64v":123.45,` +
		`"text":"hello \"world\" \\ \n\t 日本語 🚀 <a href=\"https://example.com\">link</a>",` +
		`"pat":"req-a1b2","mail":"a@b.co","cs":"cstr","raw_b":"YWJj","b64":"ZGVm","hx":"deadbeef",` +
		`"dec":"12.340","num":98765432109876543210,"when_t":"2026-05-01T12:30:00Z",` +
		`"uid":"550e8400-e29b-41d4-a716-446655440000","color":"Green","code":200,` +
		`"opt_i":77,"ptr_s":{"x":5,"y":"ptr"},"nums":[1,2,3],"dyn_s":["a","b"],"arr":[7,8,9],` +
		`"scores":{"b":2,"a":1},"by_id":{"10":"ten","2":"two"},"nested":{"x":3,"y":"in"},` +
		`"ro":999,"wo":"secret","om_empty":"","om_unset":null,"unknown_obj":{"k1":1,"k2":[1,2,3]}}`

	v_stream: Stream_Rich
	defer model.free_value(&v_stream, type_info_of(Stream_Rich), context.allocator)
	testing.expect_value(t, stream_load(&m, src, &v_stream), nil)

	v_doc: Stream_Rich
	defer model.free_value(&v_doc, type_info_of(Stream_Rich), context.allocator)
	testing.expect_value(t, doc_load(&m, src, &v_doc), nil)

	testing.expect_value(t, v_stream.flag, v_doc.flag)
	testing.expect_value(t, v_stream.i64v, v_doc.i64v)
	testing.expect_value(t, v_stream.text, v_doc.text)
	testing.expect_value(t, v_stream.pat, v_doc.pat)
	testing.expect_value(t, v_stream.ro, i64(0))
	testing.expect_value(t, v_stream.wo, "secret")
	testing.expect_value(t, v_stream.def_str, "local")
	testing.expect_value(t, v_stream.def_num, i64(42))
	testing.expect(t, model.was_set(&m, Stream_Rich, v_stream._set, "text"))
	testing.expect(t, !model.was_set(&m, Stream_Rich, v_stream._set, "def_str"))
	testing.expect(t, !model.was_set(&m, Stream_Rich, v_stream._set, "ro"))

	// The value the streaming load made dumps to the same text as the one the document load made, under every option.
	dump_cases := []model.Dump_Opts{
		{},
		{exclude_unset = true},
		{exclude_none = true},
		{exclude_defaults = true},
		{exclude_unset = true, exclude_none = true, exclude_defaults = true, check = true},
	}
	for opts, i in dump_cases {
		ref, rerr := dumped(&m, &v_doc, opts)
		testing.expect_value(t, rerr, nil)
		got, gerr := dumped(&m, &v_stream, opts)
		testing.expect_value(t, gerr, nil)
		testing.expectf(t, len(ref) > 0, "case %d dumped nothing", i)
		testing.expect_value(t, got, ref)
	}

	// Members dump in declaration order, the write-only member is left out, a member that never loaded keeps its default.
	full, ferr := dumped(&m, &v_stream)
	testing.expect_value(t, ferr, nil)
	testing.expect(t, strings.has_prefix(full, `{"flag":true,"wflag":true,"i8v":-5,"u16v":600,`), full)
	testing.expect(t, strings.contains(full, `"text":"hello \"world\" \\ \n\t 日本語 🚀 <a href=\"https://example.com\">link</a>"`), full)
	testing.expect(t, !strings.contains(full, `"wo"`), full)
	testing.expect(t, strings.contains(full, `"ro":0`), full)
	testing.expect(t, strings.contains(full, `"def_str":"local","def_num":42`), full)
	testing.expect(t, !strings.contains(full, "unknown_obj"), full)
	testing.expect(t, !strings.contains(full, `"om_empty"`), full)
	testing.expect(t, !strings.contains(full, `"om_unset"`), full)

	unset, uerr := dumped(&m, &v_stream, {exclude_unset = true})
	testing.expect_value(t, uerr, nil)
	testing.expect(t, !strings.contains(unset, `"def_str"`) && !strings.contains(unset, `"def_num"`), unset)
	testing.expect(t, strings.contains(unset, `"ro":0`), unset)
	testing.expect(t, strings.contains(unset, `"text":`), unset)
}

@(test)
model_streaming_wide_structs_and_fields_set :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Wide_140, "f135", 777), nil)
	testing.expect_value(t, model.register(&reg, Wide_140, "f139", "tail"), nil)

	m140, e140 := model.compile(&reg, Wide_140)
	defer model.destroy(&m140)
	testing.expect_value(t, e140, nil)

	// The schema description and the compiled check plan work on more than 128 fields.
	desc, serr := model.schema(&m140, .Load)
	defer rules.description_destroy(&desc)
	testing.expect_value(t, serr, nil)
	cp, cperr := check.compile(&desc)
	defer check.plan_destroy(&cp)
	testing.expect_value(t, cperr.kind, rules.Error_Kind.None)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	{
		// Across the 64-bit (`f063`, `f064`) and 128-bit (`f127`, `f128`) set boundaries, with the default of `f139`.
		w_stream: Wide_140
		defer model.free_value(&w_stream, type_info_of(Wide_140), a)
		stream_body := `{"f000":1,"f062":62,"f063":63,"f064":64,"f127":127,"f128":128,"f138":138}`
		testing.expect_value(t, stream_load(&m140, stream_body, &w_stream, allocator = a), nil)
		testing.expect(t, w_stream.f000 == 1 && w_stream.f062 == 62 && w_stream.f063 == 63 && w_stream.f064 == 64 && w_stream.f127 == 127 && w_stream.f128 == 128 && w_stream.f135 == 777 && w_stream.f138 == 138 && w_stream.f139 == "tail")
		for name in ([?]string{"f000", "f062", "f063", "f064", "f127", "f128", "f138"}) {
			testing.expect(t, model.was_set(&m140, Wide_140, w_stream.set, name))
		}
		testing.expect(t, !model.was_set(&m140, Wide_140, w_stream.set, "f135"))
		testing.expect(t, !model.was_set(&m140, Wide_140, w_stream.set, "f139"))

		d_stream, ds_err := dumped(&m140, &w_stream, {exclude_unset = true})
		testing.expect_value(t, ds_err, nil)
		testing.expect_value(t, d_stream, stream_body)

		// A duplicate at index 63 under `.Refuse`.
		dup63: Wide_140
		err_dup := stream_load(&m140, `{"f063":1,"f064":2,"f063":3,"f138":1}`, &dup63)
		defer model.error_destroy(err_dup)
		me_dup, ok_dup := err_dup.(model.Model_Error)
		testing.expect(t, ok_dup && me_dup.kind == .Duplicate_Key)

		// A missing required field past 128.
		w_miss: Wide_140
		miss_err := stream_load(&m140, `{"f000":1}`, &w_miss)
		defer model.error_destroy(miss_err)
		me_miss, ok_miss := miss_err.(model.Model_Error)
		testing.expect(t, ok_miss && me_miss.kind == .Missing_Field && me_miss.pointer == "/f138")

		// Load, dump, patch with rollback, validate and check on more than 128 fields.
		w: Wide_140
		defer model.free_value(&w, type_info_of(Wide_140), a)
		body := `{"f000":1,"f063":63,"f064":64,"f127":127,"f128":128,"f130":130,"f138":138,"f139":"hello"}`
		res := mock.check_text(body, &cp)
		defer check.result_destroy(&res)
		testing.expect(t, res.valid)

		testing.expect_value(t, stream_load(&m140, body, &w, allocator = a), nil)
		testing.expect(t, w.f000 == 1 && w.f063 == 63 && w.f064 == 64 && w.f127 == 127 && w.f128 == 128 && w.f130 == 130 && w.f135 == 777 && w.f138 == 138 && w.f139 == "hello")
		testing.expect(t, model.was_set(&m140, Wide_140, w.set, "f139") && !model.was_set(&m140, Wide_140, w.set, "f135"))

		text, derr := dumped(&m140, &w, {exclude_unset = true, check = true})
		testing.expect_value(t, derr, nil)
		testing.expect_value(t, text, body)

		patch_a := `{"f137":999,"f139":"world"}`
		testing.expect_value(t, model.patch(&m140, &w, transmute([]u8)patch_a, &mock.FMT, &mock.READS, allocator = a), nil)
		testing.expect(t, w.f000 == 1 && w.f128 == 128 && w.f130 == 130 && w.f135 == 777 && w.f137 == 999 && w.f139 == "world")
		testing.expect(t, model.was_set(&m140, Wide_140, w.set, "f137") && model.was_set(&m140, Wide_140, w.set, "f128"))

		patch_b := `{"f137":111,"f139":"x"}`
		perr := model.patch(&m140, &w, transmute([]u8)patch_b, &mock.FMT, &mock.READS, allocator = a)
		expect_kind(t, perr, .Too_Short)
		model.error_destroy(perr, a)
		testing.expect(t, w.f137 == 999 && w.f139 == "world")

		w.f137 = -5
		sink: model.Sink
		defer model.destroy(&sink)
		testing.expect(t, model.validate(&m140, &w, &sink) != nil)
		testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Below_Minimum && sink.entries[0].pointer == "/f137")
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(private = "file")
Strict_Rec :: struct {
	a:     string `model:"len<=5,pattern=^[a-z]{3}$"`,
	b:     i64 `model:">0,<=100"`,
	c:     f64 `model:">=0,<10"`,
	inner: Stream_Inner,
	extra: string `model:"optional"`,
}

@(test)
model_streaming_errors_sink_vs_first_and_rollback :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Strict_Rec, model.Extra.Forbid), nil)
	testing.expect_value(t, model.register_after(&reg, Strict_Rec, "b", proc(v: i64, rep: ^model.Report) {
		if v == 50 { model.fail(rep, "no fifty") }
	}), nil)
	testing.expect_value(t, model.register_validator(&reg, Strict_Rec, proc(v: Strict_Rec, rep: ^model.Report) {
		if v.a == "bad" { model.fail_at(rep, "a", "struct rejected") }
	}), nil)

	m, cerr := model.compile(&reg, Strict_Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	bad_cases := []string{
		`{"a":"123456","b":0,"c":10,"inner":{"x":-1},"rogue":1}`,
		`{"a":"abc","b":50,"c":5.0,"inner":{"x":1}}`,
		`{"a":"bad","b":10,"c":0.0,"inner":{"x":1}}`,
		`{"a":"abc","b":10,"c":1.5}`,
	}
	for raw in bad_cases {
		s_stream, s_doc: model.Sink
		defer model.destroy(&s_stream)
		defer model.destroy(&s_doc)

		v1, v2: Strict_Rec
		e1 := stream_load(&m, raw, &v1, &s_stream)
		e2 := doc_load(&m, raw, &v2, &s_doc)
		expect_same_kind(t, e1, e2)
		testing.expect_value(t, len(s_stream.entries), len(s_doc.entries))
		for i in 0 ..< min(len(s_stream.entries), len(s_doc.entries)) {
			testing.expect_value(t, s_stream.entries[i].kind, s_doc.entries[i].kind)
			testing.expect_value(t, s_stream.entries[i].pointer, s_doc.entries[i].pointer)
			testing.expect_value(t, s_stream.entries[i].operand, s_doc.entries[i].operand)
		}

		// With no sink the load stops at the first error and frees what it allocated.
		v3, v4: Strict_Rec
		f1 := stream_load(&m, raw, &v3)
		defer model.error_destroy(f1)
		f2 := doc_load(&m, raw, &v4)
		defer model.error_destroy(f2)
		me1, ok1 := f1.(model.Model_Error)
		me2, ok2 := f2.(model.Model_Error)
		testing.expect(t, ok1 && ok2)
		testing.expect_value(t, me1.kind, me2.kind)
		testing.expect_value(t, me1.pointer, me2.pointer)
		testing.expect_value(t, v3.a, "")
	}

	// `max_errors` truncates the sink.
	trunc_sink := model.Sink{max_errors = 2}
	defer model.destroy(&trunc_sink)
	vt: Strict_Rec
	testing.expect(t, stream_load(&m, `{"a":"123456","b":0,"c":10,"inner":{"x":-1}}`, &vt, &trunc_sink) != nil)
	testing.expect_value(t, len(trunc_sink.entries), 2)
	testing.expect(t, trunc_sink.truncated)
}

@(private = "file")
Dup_Rec :: struct {
	a:      string `model:"pattern=^[a-z]+$"`,
	b:      i64 `model:">=0"`,
	nested: Stream_Inner `model:"optional"`,
	c:      string `model:"optional"`,
}

@(test)
model_streaming_duplicate_keys_and_policies :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Dup_Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	refuse_cases := []string{
		`{"a":"ok","a":"dup","b":1}`,
		`{"b":1,"a":"ok","b":2}`,
		`{"b":1,"nested":{"x":2},"a":"ok","b":3}`,
		`{"a":"BAD","b":1,"b":2}`,
		`{"a":"BAD","nested":{"x":1,"x":2},"b":1}`,
		`{"a":"ok","b":1,"skip":{"k":1,"k":2}}`,
		`{"a":"ok","b":1,"a":"esc"}`,
		`{"a":"ok","b":1,"c":"x","c":"y"}`,
	}
	for raw in refuse_cases {
		v1: Dup_Rec
		e1 := stream_load(&m, raw, &v1)
		defer model.error_destroy(e1)
		me1, ok1 := e1.(model.Model_Error)
		testing.expectf(t, ok1 && me1.kind == .Duplicate_Key, "first mode expected Duplicate_Key for %s, got %v", raw, e1)

		sink: model.Sink
		defer model.destroy(&sink)
		v2: Dup_Rec
		e2 := stream_load(&m, raw, &v2, &sink)
		me2, ok2 := e2.(model.Model_Error)
		testing.expectf(t, ok2 && me2.kind == .Duplicate_Key, "sink mode expected Duplicate_Key for %s, got %v", raw, e2)
		testing.expect_value(t, len(sink.entries), 1)
	}

	{
		// The duplicate is found before the syntax fault behind it.
		v: Dup_Rec
		e := stream_load(&m, `{"a":"ok","a":"dup",!}`, &v)
		defer model.error_destroy(e)
		me, ok := e.(model.Model_Error)
		testing.expect(t, ok && me.kind == .Duplicate_Key)
	}

	{
		v: Dup_Rec
		defer model.free_value(&v, type_info_of(Dup_Rec), context.allocator)
		testing.expect_value(t, stream_load(&m, `{"a":"first","nested":{"x":1},"nested":{"x":99},"a":"second","b":5}`, &v, nil, {dups = .First}), nil)
		testing.expect_value(t, v.a, "first")
		testing.expect_value(t, v.nested.x, i64(1))
	}

	{
		v: Dup_Rec
		defer model.free_value(&v, type_info_of(Dup_Rec), context.allocator)
		testing.expect_value(t, stream_load(&m, `{"a":"first","b":1,"a":"last","b":2}`, &v, nil, {dups = .Last}), nil)
		testing.expect_value(t, v.a, "last")
		testing.expect_value(t, v.b, i64(2))
	}
}

@(private = "file")
Fb_A :: struct { x: i64 }

@(private = "file")
Fb_B :: struct { y: string }

@(private = "file")
Fb_Union :: union { Fb_A, Fb_B }

@(private = "file")
Fb_Bit :: enum u8 { Read, Write, Exec }

@(private = "file")
Fallback_Rec :: struct {
	u:     Fb_Union,
	bits:  bit_set[Fb_Bit],
	val:   rules.Value `model:"optional"`,
	extra: map[string]i64 `stury:",unknown"`,
}

@(test)
model_streaming_fallbacks_and_specs :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Fb_Union, mode = .Tag, tag = "kind"}), nil)
	testing.expect_value(t, model.register(&reg, model.Enum_Rule{type = Fb_Bit, by_number = false}), nil)

	m, cerr := model.compile(&reg, Fallback_Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	src := `{"u":{"kind":"Fb_B","y":"hi"},"bits":["Read","Exec"],"val":{"k":[1,true,"s",null]},"z":9,"a":1}`
	v: Fallback_Rec
	defer model.free_value(&v, type_info_of(Fallback_Rec), context.allocator)
	testing.expect_value(t, both_load(t, &m, src, &v), nil)
	b_arm, is_b := v.u.(Fb_B)
	testing.expect(t, is_b && b_arm.y == "hi")
	testing.expect_value(t, v.bits, bit_set[Fb_Bit]{.Read, .Exec})
	testing.expect_value(t, v.extra["a"], i64(1))
	testing.expect_value(t, v.extra["z"], i64(9))

	text, derr := dumped(&m, &v)
	testing.expect_value(t, derr, nil)
	testing.expect(t, strings.contains(text, `"u":{"kind":"Fb_B","y":"hi"}`), text)
	testing.expect(t, strings.contains(text, `"bits":["Read","Exec"]`), text)
	testing.expect(t, strings.contains(text, `"val":{"k":[1,true,"s",null]}`), text)

	mr: model.Model(Stream_Inner)
	mr, cerr = model.compile(&reg, Stream_Inner)
	defer model.destroy(&mr)
	testing.expect_value(t, cerr, nil)

	// A non-finite number is refused when loaded into a number, and when dumped.
	Float_Box :: struct { f: f64 }
	mf, ef := model.compile(&reg, Float_Box)
	defer model.destroy(&mf)
	testing.expect_value(t, ef, nil)
	fb: Float_Box
	nfe := stream_load(&mf, `{"f": NaN}`, &fb)
	defer model.error_destroy(nfe)
	nme, is_nme := nfe.(model.Model_Error)
	testing.expect(t, is_nme && nme.kind == .Non_Finite)

	nan_box := Float_Box{f = math.nan_f64()}
	_, dn_err := dumped(&mf, &nan_box)
	dn_me, is_dn := dn_err.(model.Model_Error)
	testing.expect(t, is_dn && dn_me.kind == .Non_Finite)

	// `check` on a dump refuses an invalid value with one sink entry.
	bad_inner := Stream_Inner{x = -5}
	chk_sink: model.Sink
	defer model.destroy(&chk_sink)
	_, chk_err := dumped(&mr, &bad_inner, {check = true}, &chk_sink)
	chk_me, is_chk := chk_err.(model.Model_Error)
	testing.expect(t, is_chk && chk_me.kind == .Check_Failed && len(chk_sink.entries) == 1)
}

@(private = "file")
Deep_Node :: struct {
	v:    i32,
	next: ^Deep_Node `model:"optional"`,
}

@(test)
model_streaming_budget_deep_nesting_and_long_strings :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Deep_Node)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 40 {
		fmt.sbprintf(&sb, `{{"v":%d,"next":`, i)
	}
	strings.write_string(&sb, `{"v":40}`)
	for _ in 0 ..< 40 {
		strings.write_byte(&sb, '}')
	}
	deep_src := strings.to_string(sb)

	limited: Deep_Node
	dep_err := stream_load(&m, deep_src, &limited, nil, {budget = {depth = 10}})
	_, is_tape_err := dep_err.(tape.Error)
	testing.expect(t, is_tape_err)

	node_err := stream_load(&m, deep_src, &limited, nil, {budget = {nodes = 5}})
	_, is_node_err := node_err.(tape.Error)
	testing.expect(t, is_node_err)

	deep: Deep_Node
	defer model.free_value(&deep, type_info_of(Deep_Node), context.allocator)
	testing.expect_value(t, stream_load(&m, deep_src, &deep), nil)
	text, derr := dumped(&m, &deep, {exclude_none = true})
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, deep_src)

	Str_Box :: struct { s: string }
	ms, es := model.compile(&reg, Str_Box)
	defer model.destroy(&ms)
	testing.expect_value(t, es, nil)

	long_sb := strings.builder_make()
	defer strings.builder_destroy(&long_sb)
	for _ in 0 ..< 300 {
		strings.write_string(&long_sb, `hello "escaped" 日本語 0123456789 `)
	}
	long_box := Str_Box{s = strings.to_string(long_sb)}
	long_text, lerr := dumped(&ms, &long_box)
	testing.expect_value(t, lerr, nil)
	testing.expect(t, strings.has_prefix(long_text, `{"s":"hello \"escaped\" 日本語 0123456789 hello`), long_text[:min(len(long_text), 60)])

	reloaded: Str_Box
	defer model.free_value(&reloaded, type_info_of(Str_Box), context.allocator)
	testing.expect_value(t, stream_load(&ms, long_text, &reloaded), nil)
	testing.expect_value(t, reloaded.s, long_box.s)

	// A string that is not UTF-8 is not spelled.
	bad_bytes := [3]u8{0xff, 0xfe, 'a'}
	bad_utf8 := Str_Box{s = string(bad_bytes[:])}
	bad_text, uerr := dumped(&ms, &bad_utf8)
	testing.expectf(t, uerr != nil || bad_text == "", "dumped %q", bad_text)
}

@(private = "file")
Map_Leaks_Rec :: struct {
	ms:   map[string]string `model:"optional"`,
	mi:   map[i64]string `model:"optional"`,
	mn:   map[string]i64 `model:"optional"`,
	mobj: map[string]Stream_Inner `model:"optional"`,
}

// Map duplicate and collision overwrites leave nothing live, a `Wrong_Kind` container is skipped under `.Refuse`, a wide
// struct with nothing to check closes without a leak, and a syntax fault inside a map entry frees the entry.
@(test)
model_streaming_leak_regressions :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)

	mm, em := model.compile(&reg, Map_Leaks_Rec)
	defer model.destroy(&mm)
	testing.expect_value(t, em, nil)

	{
		v: Map_Leaks_Rec
		e := stream_load(&mm, `{"ms":{"a":"v1","a":"v2"}}`, &v)
		defer model.error_destroy(e)
		me, ok := e.(model.Model_Error)
		testing.expect(t, ok && me.kind == .Duplicate_Key)
	}
	{
		sink: model.Sink
		defer model.destroy(&sink)
		v: Map_Leaks_Rec
		e := stream_load(&mm, `{"ms":{"a":"v1","a":"v2"}}`, &v, &sink)
		me, ok := e.(model.Model_Error)
		testing.expect(t, ok && me.kind == .Duplicate_Key)
	}

	{
		// A repeated integer key under `.Last` replaces the value it held, which is freed. `01` spells no key.
		v: Map_Leaks_Rec
		defer model.free_value(&v, type_info_of(Map_Leaks_Rec), context.allocator)
		testing.expect_value(t, stream_load(&mm, `{"mi":{"1":"v1","1":"v2"}}`, &v, opts = {dups = .Last}), nil)
		testing.expect_value(t, v.mi[1], "v2")
		w: Map_Leaks_Rec
		bad := stream_load(&mm, `{"mi":{"01":"v1"}}`, &w)
		expect_kind(t, bad, .Wrong_Kind)
		model.error_destroy(bad)
	}

	for bad_val in ([]string{`{"mn":{"k_obj":{"nested":1}}}`, `{"mn":{"k_arr":[1,2,3],"ok":5}}`}) {
		sink: model.Sink
		defer model.destroy(&sink)
		v: Map_Leaks_Rec
		e := stream_load(&mm, bad_val, &v, &sink)
		expect_kind(t, e, .Wrong_Kind)
		testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Wrong_Kind)
	}

	{
		mp, ep := model.compile(&reg, Wide_140_Plain)
		defer model.destroy(&mp)
		testing.expect_value(t, ep, nil)
		vp: Wide_140_Plain
		testing.expect_value(t, stream_load(&mp, `{"f000":1,"f139":139}`, &vp), nil)
		testing.expect_value(t, vp.f000, i32(1))
		testing.expect_value(t, vp.f139, i32(139))
	}

	for truncated in ([]string{
		`{"ms":{"allocated_key":"val`,
		`{"mobj":{"allocated_key":{"x":5,"y":"partial_str`,
	}) {
		v: Map_Leaks_Rec
		e := stream_load(&mm, truncated, &v)
		_, is_tape := e.(tape.Error)
		testing.expect(t, is_tape)
	}
}

@(private = "file")
Fixed_Len_Rec :: struct {
	arr: [2]i32 `model:"len>=2,len<=2"`,
}

@(private = "file")
Forbid_Extra_Rec :: struct {
	a:  i32 `model:"optional"`,
	ro: i32 `model:"read_only"`,
}

@(private = "file")
Lax_Num_Rec :: struct {
	mul:  i64 `model:"multiple_of=4,optional"`,
	flt:  f64 `model:"multiple_of=0.5,optional"`,
	code: Stream_Code `model:"optional"`,
	num:  model.Number_Text `model:"optional"`,
	dec:  model.Decimal `model:"optional"`,
}

@(private = "file")
Min_I64_Bound_Rec :: struct {
	x: f64 `model:">=-9223372036854775808"`,
}

@(private = "file")
parity_registry :: proc(t: ^testing.T, reg: ^model.Registry) {
	testing.expect_value(t, model.register(reg, model.Enum_Rule{type = Stream_Code, by_number = true}), nil)
	testing.expect_value(t, model.register(reg, Forbid_Extra_Rec, model.Extra.Forbid), nil)
}

// A memory budget refuses with `Exceeded{kind = .Memory}` and reads nothing uninitialised.
@(test)
memory_budget_refuses_with_a_memory_exceeded_error :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	Str_Box :: struct { s: string }
	ms, es := model.compile(&reg, Str_Box)
	defer model.destroy(&ms)
	testing.expect_value(t, es, nil)
	big := strings.repeat("x", 512)
	defer delete(big)
	payload := fmt.aprintf(`{{"s":"%s"}}`, big)
	defer delete(payload)
	v: Str_Box
	err := stream_load(&ms, payload, &v, nil, {budget = {memory = 64}})
	te, is_te := err.(tape.Error)
	exc, is_exc := te.(tape.Exceeded)
	testing.expect(t, is_te && is_exc && exc.kind == .Memory)
}

// A sink's `truncated` flag is restored when the load falls back to a built document.
@(test)
sink_truncation_is_restored_when_the_load_falls_back_to_a_document :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	md, ed := model.compile(&reg, Dup_Rec)
	defer model.destroy(&md)
	testing.expect_value(t, ed, nil)
	sink := model.Sink{max_errors = 1}
	defer model.destroy(&sink)
	v: Dup_Rec
	defer model.free_value(&v, type_info_of(Dup_Rec), context.allocator)
	err := stream_load(&md, `{"a":"BAD","b":-1,"a":"good","b":5}`, &v, &sink, {dups = .Last})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(sink.entries), 0)
	testing.expect(t, !sink.truncated)
}

// Under `.First` a duplicate map entry whose first occurrence is invalid and second valid fails as a document load does.
@(test)
first_duplicate_map_entry_that_is_invalid_fails_as_a_document_load_does :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	mm, em := model.compile(&reg, Map_Leaks_Rec)
	defer model.destroy(&mm)
	testing.expect_value(t, em, nil)
	src := `{"mn":{"k":"bad","k":42}}`
	s1, s2: model.Sink
	defer model.destroy(&s1)
	defer model.destroy(&s2)
	v1, v2: Map_Leaks_Rec
	e1 := stream_load(&mm, src, &v1, &s1, {dups = .First})
	e2 := doc_load(&mm, src, &v2, &s2, {dups = .First})
	expect_same_kind(t, e1, e2)
	testing.expect_value(t, len(s1.entries), len(s2.entries))
	if len(s1.entries) > 0 && len(s2.entries) > 0 {
		testing.expect_value(t, s1.entries[0].kind, s2.entries[0].kind)
		testing.expect_value(t, s1.entries[0].pointer, s2.entries[0].pointer)
	}
}

// A fixed `[2]i32` with `len>=2,len<=2` emits one `Too_Few` or `Too_Many`.
@(test)
fixed_array_length_rules_emit_one_too_few_or_too_many :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	mf, ef := model.compile(&reg, Fixed_Len_Rec)
	defer model.destroy(&mf)
	testing.expect_value(t, ef, nil)
	for raw in ([]string{`{"arr":[1]}`, `{"arr":[1,2,3]}`}) {
		s1, s2: model.Sink
		defer model.destroy(&s1)
		defer model.destroy(&s2)
		v1, v2: Fixed_Len_Rec
		_ = stream_load(&mf, raw, &v1, &s1)
		_ = doc_load(&mf, raw, &v2, &s2)
		testing.expect_value(t, len(s1.entries), 1)
		testing.expect_value(t, len(s1.entries), len(s2.entries))
		if len(s1.entries) == 1 && len(s2.entries) == 1 { testing.expect_value(t, s1.entries[0].kind, s2.entries[0].kind) }
	}
}

// `Budget.depth` counts the same through the streaming walk and the document, with a pointer at the root.
@(test)
depth_budget_counts_alike_through_the_walk_and_the_document :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	mp1, _ := model.compile(&reg, ^i64)
	defer model.destroy(&mp1)
	p1a, p1b: ^i64
	defer model.free_value(&p1a, type_info_of(^i64), context.allocator)
	defer model.free_value(&p1b, type_info_of(^i64), context.allocator)
	e1a := stream_load(&mp1, `42`, &p1a, nil, {budget = {depth = 1}})
	e1b := doc_load(&mp1, `42`, &p1b, nil, {budget = {depth = 1}})
	testing.expect_value(t, e1a, nil)
	testing.expect_value(t, e1b, nil)
	testing.expect(t, p1a != nil && p1a^ == 42)

	mp2, _ := model.compile(&reg, ^Stream_Inner)
	defer model.destroy(&mp2)
	p2a, p2b: ^Stream_Inner
	e2a := stream_load(&mp2, `{"x":1}`, &p2a, nil, {budget = {depth = 1}})
	e2b := doc_load(&mp2, `{"x":1}`, &p2b, nil, {budget = {depth = 1}})
	_, t2a := e2a.(tape.Error)
	_, t2b := e2b.(tape.Error)
	testing.expect(t, t2a && t2b)

	mp3, _ := model.compile(&reg, ^^Stream_Inner)
	defer model.destroy(&mp3)
	p3a, p3b: ^^Stream_Inner
	e3a := stream_load(&mp3, `{"x":1}`, &p3a, nil, {budget = {depth = 2}})
	e3b := doc_load(&mp3, `{"x":1}`, &p3b, nil, {budget = {depth = 2}})
	_, t3a := e3a.(tape.Error)
	_, t3b := e3b.(tape.Error)
	testing.expect(t, t3a && t3b)
}

// Numbers a format spells loosely (`.5`, `+200`, `1_000.25`) load alike under `multiple_of`, an integer enum,
// `Number_Text` and `Decimal`.
@(test)
loosely_spelled_numbers_load_alike_through_the_walk_and_the_document :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	mj, ej := model.compile(&reg, Lax_Num_Rec)
	defer model.destroy(&mj)
	testing.expect_value(t, ej, nil)
	src := `{"mul": 16, "flt": .5, "code": +200, "num": 1_000.25, "dec": +5}`
	v1, v2: Lax_Num_Rec
	defer model.free_value(&v1, type_info_of(Lax_Num_Rec), context.allocator)
	defer model.free_value(&v2, type_info_of(Lax_Num_Rec), context.allocator)
	e1 := stream_load(&mj, src, &v1)
	e2 := doc_load(&mj, src, &v2)
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, v1.mul, v2.mul)
	testing.expect_value(t, v1.flt, v2.flt)
	testing.expect_value(t, v1.code, v2.code)
	testing.expect_value(t, v1.num.text, v2.num.text)
	testing.expect_value(t, v1.dec.text, v2.dec.text)
}

// Under `Extra.Forbid`, repeated unknown and read-only keys give the entries a document load gives, under `.First` and `.Last`.
@(test)
forbidden_extra_keys_repeated_give_the_entries_a_document_load_gives :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	mfe, efe := model.compile(&reg, Forbid_Extra_Rec)
	defer model.destroy(&mfe)
	testing.expect_value(t, efe, nil)
	src := `{"x":1,"ro":2,"x":3,"ro":4}`
	for pol in ([]tape.Duplicates{.First, .Last}) {
		s1, s2: model.Sink
		defer model.destroy(&s1)
		defer model.destroy(&s2)
		v1, v2: Forbid_Extra_Rec
		_ = stream_load(&mfe, src, &v1, &s1, {dups = pol})
		_ = doc_load(&mfe, src, &v2, &s2, {dups = pol})
		testing.expect_value(t, len(s1.entries), len(s2.entries))
		for i in 0 ..< min(len(s1.entries), len(s2.entries)) {
			testing.expect_value(t, s1.entries[i].kind, s2.entries[i].kind)
			testing.expect_value(t, s1.entries[i].pointer, s2.entries[i].pointer)
			testing.expect_value(t, s1.entries[i].at, s2.entries[i].at)
		}
	}
}

// A `min(i64)` bound on an `f64` does not overflow.
@(test)
min_i64_bound_on_a_float_does_not_overflow :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	parity_registry(t, &reg)
	mmn, emn := model.compile(&reg, Min_I64_Bound_Rec)
	defer model.destroy(&mmn)
	testing.expect_value(t, emn, nil)
	v: Min_I64_Bound_Rec
	testing.expect_value(t, stream_load(&mmn, `{"x":0.0}`, &v), nil)
	testing.expect_value(t, v.x, 0.0)
}

@(private = "file")
Replaced_Rec :: struct {
	n:   Stream_Inner `model:"optional"`,
	arr: [2]i32 `model:"optional"`,
	w:   Wide_140 `model:"optional"`,
}

// Under `.Last` with no sink, a struct or list that fails at its close and is then replaced by a later repeat of its
// key loads as the document load does.
@(test)
model_streaming_last_replaces_failed_close :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	m, err := model.compile(&reg, Replaced_Rec)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	for text in ([]string{`{"n":{},"n":{"x":1}}`, `{"arr":[1],"arr":[1,2]}`, `{"w":{"f000":1},"w":{"f138":1}}`}) {
		v: Replaced_Rec
		defer model.free_value(&v, type_info_of(Replaced_Rec), context.allocator)
		e := both_load(t, &m, text, &v, {dups = .Last})
		testing.expectf(t, e == nil, "%q: %v", text, e)
		model.error_destroy(e)
	}
}

@(private = "file")
Unstreamed_Rec :: struct {
	x: i64 `model:"optional"`,
	u: union { i64, string } `model:"optional"`,
}

// A type the walk cannot stream loads through a built document, which under `.Refuse` refuses a repeated key inside an
// unknown member as the document load does.
@(test)
model_streaming_built_refuses_repeat_in_unknown :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	m, err := model.compile(&reg, Unstreamed_Rec)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	for text in ([]string{`{"zz":{"q":1,"q":2},"x":1}`, `{"zz":[{"q":1,"q":2}],"x":1}`, `{"zz":{"q":1},"x":1}`}) {
		for path in Load_Path {
			v: Unstreamed_Rec
			e := load_by(path, &m, text, &v, opts = {dups = .Refuse})
			me, is_me := e.(model.Model_Error)
			if strings.contains(text, `"q":2`) {
				testing.expectf(t, is_me && me.kind == .Duplicate_Key, "%v %q: %v", path, text, e)
			} else {
				testing.expectf(t, e == nil && v.x == 1, "%v %q: %v", path, text, e)
			}
			model.error_destroy(e)
		}
	}
}

@(test)
stream_escaped_map_key_pointer_asan :: proc(t: ^testing.T) {
	util.deadline(t)
	// Escaped map key <= 128 B whose value fails validation must not leave a dangling stack pointer in `f.cur_key`.
	m, cerr := model.compile(nil, map[string]i64)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	out: map[string]i64
	defer model.free_value(&out, type_info_of(map[string]i64), context.allocator)
	err := stream_load(&m, `{"a\nb":"not_an_int"}`, &out)
	defer model.error_destroy(err)
	me, ok := err.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Wrong_Kind && me.pointer == "/a\nb", "got %v", err)

	sink: model.Sink
	defer model.destroy(&sink)
	err2 := stream_load(&m, `{"k\/1":"bad","k~2":"also_bad"}`, &out, &sink)
	defer model.error_destroy(err2)
	testing.expect_value(t, len(sink.entries), 2)
	if len(sink.entries) == 2 {
		testing.expect_value(t, sink.entries[0].pointer, "/k~11")
		testing.expect_value(t, sink.entries[1].pointer, "/k~02")
	}
}

@(test)
stream_oom_regex_format_and_long_number :: proc(t: ^testing.T) {
	util.deadline(t)
	Re_Holder :: struct {
		pat: string `model:"format=regex"`,
	}
	m, cerr := model.compile(nil, Re_Holder)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	out: Re_Holder
	defer model.free_value(&out, type_info_of(Re_Holder), context.allocator)
	// Pattern large enough to spill regex.refusal's 4 KiB stack scratch into the failing allocator.
	big_re := strings.repeat("(?:[a-z0-9]+)", 128)
	defer delete(big_re)
	doc := strings.concatenate({`{"pat":"`, big_re, `"}`})
	defer delete(doc)
	f := util.Failing{backing = context.allocator, fail_at = 0}
	err := stream_load(&m, doc, &out, opts = {scratch = util.failing_allocator(&f)})
	defer model.error_destroy(err)
	_, is_oom := err.(runtime.Allocator_Error)
	testing.expectf(t, is_oom, "expected Out_Of_Memory for regex format OOM, got %v", err)
}

@(test)
high_field_zero_default_stream_load :: proc(t: ^testing.T) {
	util.deadline(t)
	Wide :: struct {
		f00, f01, f02, f03, f04, f05, f06, f07: i64 `model:"optional"`,
		f08, f09, f10, f11, f12, f13, f14, f15: i64 `model:"optional"`,
		f16, f17, f18, f19, f20, f21, f22, f23: i64 `model:"optional"`,
		f24, f25, f26, f27, f28, f29, f30, f31: i64 `model:"optional"`,
		f32, f33, f34, f35, f36, f37, f38, f39: i64 `model:"optional"`,
		f40, f41, f42, f43, f44, f45, f46, f47: i64 `model:"optional"`,
		f48, f49, f50, f51, f52, f53, f54, f55: i64 `model:"optional"`,
		f56, f57, f58, f59, f60, f61, f62, f63: i64 `model:"optional"`,
		hi_zero:    i64 `model:"optional"`,
		hi_nonzero: i64,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Wide, "hi_zero", i64(0)), nil)
	testing.expect_value(t, model.register(&reg, Wide, "hi_nonzero", i64(42)), nil)
	m, cerr := model.compile(&reg, Wide)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	out: Wide
	testing.expect_value(t, both_load(t, &m, `{}`, &out), nil)
	testing.expect_value(t, out.hi_zero, i64(0))
	testing.expect_value(t, out.hi_nonzero, i64(42))
}
