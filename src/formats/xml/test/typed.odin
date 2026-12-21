// Typed XML unmarshal tests: structs, attributes, `$text`/`#text`, repeated elements, maps, Maybe, unions, Raw,
// defaults, refusals, Budget, Options.scratch, OOM safety, deep nesting, and marshal -> unmarshal round-trip parity.
package xml_tests

import "core:math"
import "core:mem"
import "core:strconv"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:formats/xml"

@(private)
Color :: enum u8 {
	Red,
	Green,
	Blue,
}

@(private)
Perm :: enum u8 {
	Read,
	Write,
	Exec,
}

@(private)
Perms :: bit_set[Perm; u8]

@(test)
basic_and_nested_structs_and_primitives :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Primitives :: struct {
		flag:    bool,
		flag32:  b32,
		i8_v:    i8,
		i16_v:   i16,
		i32_v:   i32,
		i64_v:   i64,
		u8_v:    u8,
		u16_v:   u16,
		u32_v:   u32,
		u64_v:   u64,
		f32_v:   f32,
		f64_v:   f64,
		neg_z:   f64,
		text:    string,
		cdata:   string,
		ent:     string,
		bytes:   []u8,
		color:   Color,
		perms:   Perms,
		stamp:   time.Time,
		aliased: string `xml:"renamed"`,
		shared:  int    `stury:"shared_val"`,
		skipped: string `xml:"-"`,
		nested:  struct {
			k: string,
			n: int,
		},
	}
	Doc :: struct {
		root: Primitives,
	}

	src := `<!DOCTYPE root [<!ENTITY greet "hi &amp; bye">]>
<root>
	<flag>true</flag>
	<flag32>false</flag32>
	<i8_v>-128</i8_v>
	<i16_v>32767</i16_v>
	<i32_v>-2147483648</i32_v>
	<i64_v>-9223372036854775808</i64_v>
	<u8_v>255</u8_v>
	<u16_v>65535</u16_v>
	<u32_v>4294967295</u32_v>
	<u64_v>18446744073709551615</u64_v>
	<f32_v>1.5</f32_v>
	<f64_v>-2.25e2</f64_v>
	<neg_z>-0</neg_z>
	<text>a<!--c-->b &lt; c</text>
	<cdata><![CDATA[<raw>&]]></cdata>
	<ent>&greet;</ent>
	<bytes>1</bytes>
	<bytes>65</bytes>
	<bytes>255</bytes>
	<color>Green</color>
	<perms>Read</perms>
	<perms>Exec</perms>
	<stamp>2024-05-01T12:30:00Z</stamp>
	<renamed>custom</renamed>
	<shared_val>77</shared_val>
	<skipped>ignored</skipped>
	<nested><k>inner</k><n>9</n></nested>
</root>`

	for borrow in ([]bool{false, true}) {
		got: Doc
		err := xml.unmarshal(transmute([]u8)string(src), &got, read = {borrow_strings = borrow}, allocator = context.temp_allocator)
		testing.expect_value(t, err, nil)
		r := got.root
		testing.expect_value(t, r.flag, true)
		testing.expect_value(t, r.flag32, b32(false))
		testing.expect_value(t, r.i8_v, i8(-128))
		testing.expect_value(t, r.i16_v, i16(32767))
		testing.expect_value(t, r.i32_v, min(i32))
		testing.expect_value(t, r.i64_v, min(i64))
		testing.expect_value(t, r.u8_v, u8(255))
		testing.expect_value(t, r.u16_v, max(u16))
		testing.expect_value(t, r.u32_v, max(u32))
		testing.expect_value(t, r.u64_v, max(u64))
		testing.expect_value(t, r.f32_v, f32(1.5))
		testing.expect_value(t, r.f64_v, -225.0)
		testing.expect(t, r.neg_z == 0 && math.sign_bit(r.neg_z))
		testing.expect_value(t, r.text, "ab < c")
		testing.expect_value(t, r.cdata, "<raw>&")
		testing.expect_value(t, r.ent, "hi & bye")
		if testing.expect_value(t, len(r.bytes), 3) {
			testing.expect_value(t, r.bytes[0], u8(1))
			testing.expect_value(t, r.bytes[1], u8(65))
			testing.expect_value(t, r.bytes[2], u8(255))
		}
		testing.expect_value(t, r.color, Color.Green)
		testing.expect_value(t, r.perms, Perms{.Read, .Exec})
		testing.expect_value(t, time.to_unix_nanoseconds(r.stamp), 1_714_566_600_000_000_000)
		testing.expect_value(t, r.aliased, "custom")
		testing.expect_value(t, r.shared, 77)
		testing.expect_value(t, r.skipped, "")
		testing.expect_value(t, r.nested.k, "inner")
		testing.expect_value(t, r.nested.n, 9)
	}

	// Plan validation: matching plan succeeds, wrong type plan returns Bad_Option{"plan"}.
	plan, perr := xml.plan_make(Doc)
	testing.expect_value(t, perr, nil)
	defer xml.plan_destroy(&plan)
	planned: Doc
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(src), &planned, read = {plan = &plan}, allocator = context.temp_allocator), nil)
	testing.expect_value(t, planned.root.nested.n, 9)

	Other :: struct {
		x: int,
	}
	other: Other
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(`<x>1</x>`), &other, read = {plan = &plan}), tape.Error(tape.Bad_Option{"plan"}))

	// Copied empty strings are the zero string (no allocation to leak).
	Empty_S :: struct {
		r: struct {
			s: string,
			l: []string,
		},
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)
	es: Empty_S
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(`<r><s/><l/><l>a</l></r>`), &es, allocator = alloc), nil)
	testing.expect(t, raw_data(es.r.s) == nil && raw_data(es.r.l[0]) == nil && es.r.l[1] == "a")
	delete(es.r.s, alloc)
	for item in es.r.l {
		delete(item, alloc)
	}
	delete(es.r.l, alloc)
	testing.expect_value(t, len(track.bad_free_array), 0)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
repeated_elements_slices_dynamic_and_fixed_arrays :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Item :: struct {
		id:   int,
		name: string,
	}
	Doc :: struct {
		r: struct {
			item:  []Item,
			tag:   [dynamic]string,
			fixed: [3]int,
			rgb:   [Color]int,
			mid:   string,
		},
	}

	// Non-adjacent repeated elements preserve document order.
	src := `<r><item id="1"><name>a</name></item><tag>t1</tag><mid>center</mid><item id="2"><name>b</name></item><tag>t2</tag><fixed>10</fixed><fixed>20</fixed><fixed>30</fixed><rgb>1</rgb><rgb>2</rgb><rgb>3</rgb></r>`
	for arr_mode in ([]tape.Xml_Arrays{.Auto, .Always}) {
		for infer in ([]bool{false, true}) {
			got: Doc
			err := xml.unmarshal(
				transmute([]u8)string(src),
				&got,
				opts = {format = tape.Xml_Options{infer = infer, arrays = arr_mode}},
				allocator = context.temp_allocator,
			)
			testing.expect_value(t, err, nil)
			testing.expect_value(t, got.r.mid, "center")
			if testing.expect_value(t, len(got.r.item), 2) {
				testing.expect_value(t, got.r.item[0], Item{1, "a"})
				testing.expect_value(t, got.r.item[1], Item{2, "b"})
			}
			if testing.expect_value(t, len(got.r.tag), 2) {
				testing.expect_value(t, got.r.tag[0], "t1")
				testing.expect_value(t, got.r.tag[1], "t2")
			}
			testing.expect_value(t, got.r.fixed, [3]int{10, 20, 30})
			testing.expect_value(t, got.r.rgb, [Color]int{.Red = 1, .Green = 2, .Blue = 3})
		}
	}

	// Duplicate policy: .Default/.First take first scalar, .Last takes last scalar, .Refuse rejects scalar dups but allows slice dups.
	Dup_Doc :: struct {
		r: struct {
			x:    int,
			list: []int,
		},
	}
	dup_src := transmute([]u8)string(`<r><x>1</x><x>2</x><list>10</list><list>20</list></r>`)
	d_def: Dup_Doc
	testing.expect_value(t, xml.unmarshal(dup_src, &d_def, allocator = context.temp_allocator), nil)
	testing.expect_value(t, d_def.r.x, 1)
	testing.expect_value(t, len(d_def.r.list), 2)

	d_last: Dup_Doc
	testing.expect_value(t, xml.unmarshal(dup_src, &d_last, opts = {dups = .Last}, allocator = context.temp_allocator), nil)
	testing.expect_value(t, d_last.r.x, 2)

	d_ref: Dup_Doc
	ref_err := xml.unmarshal(dup_src, &d_ref, opts = {dups = .Refuse}, allocator = context.temp_allocator)
	rf, is_rf := ref_err.(tape.Fault)
	testing.expect(t, is_rf && rf.kind == .Duplicate_Key)

	// Under .Refuse, repeated elements targeting a slice STILL succeed!
	d_ok: Dup_Doc
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(`<r><x>5</x><list>10</list><list>20</list></r>`), &d_ok, opts = {dups = .Refuse}, allocator = context.temp_allocator), nil)
	testing.expect_value(t, d_ok.r.x, 5)
	testing.expect_value(t, len(d_ok.r.list), 2)

	// Fixed array Too_Few and Too_Many.
	Fixed_Only :: struct {
		r: struct {
			a: [2]int,
		},
	}
	fo: Fixed_Only
	path := make([dynamic]tape.Step, context.temp_allocator)
	testkit.expect_typed_refusal(t, xml.unmarshal(transmute([]u8)string(`<r><a>1</a></r>`), &fo, read = {path = &path}, allocator = context.temp_allocator), .Too_Few, 6)
	testkit.expect_path(t, path[:], {"r", "a"})

	testkit.expect_typed_refusal(t, xml.unmarshal(transmute([]u8)string(`<r><a>1</a><a>2</a><a>3</a></r>`), &fo, read = {path = &path}, allocator = context.temp_allocator), .Too_Many, 22)
	testkit.expect_path(t, path[:], {"r", "a", 2})
}

@(test)
attributes_text_content_and_mixed_content :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Both `$text` and `#text` tags work on leaf elements with attributes, empty elements, and mixed content.
	Price :: struct {
		currency: string,
		amount:   f64 `xml:"$text"`,
	}
	Hash_Node :: struct {
		code: int,
		body: Maybe(string) `xml:"#text"`,
	}
	Mixed :: struct {
		id:   int,
		b:    string,
		runs: []string `xml:"$text"`,
	}
	Empty_Attr :: struct {
		k:   string,
		opt: Maybe(int),
		ptr: ^int,
	}
	Doc :: struct {
		root: struct {
			price: Price,
			hash:  Hash_Node,
			mixed: Mixed,
			empty: Empty_Attr,
		},
	}

	src := `<root xmlns="http://example.com/ns">
		<price currency="USD">19.95</price>
		<hash code="&#45;&#55;">hello &amp; world</hash>
		<mixed id="3">left<b>mid</b>right</mixed>
		<empty k="v" opt="42" ptr="7"/>
	</root>`

	got: Doc
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(src), &got, read = {refuse_unknown = true}, allocator = context.temp_allocator), nil)
	testing.expect_value(t, got.root.price, Price{"USD", 19.95})
	testing.expect_value(t, got.root.hash.code, -7)
	testing.expect_value(t, got.root.hash.body, Maybe(string)("hello & world"))
	testing.expect_value(t, got.root.mixed.id, 3)
	testing.expect_value(t, got.root.mixed.b, "mid")
	if testing.expect_value(t, len(got.root.mixed.runs), 2) {
		testing.expect_value(t, got.root.mixed.runs[0], "left")
		testing.expect_value(t, got.root.mixed.runs[1], "right")
	}
	testing.expect_value(t, got.root.empty.k, "v")
	testing.expect_value(t, got.root.empty.opt, Maybe(int)(42))
	testing.expect(t, got.root.empty.ptr != nil && got.root.empty.ptr^ == 7)

	// Real unknown attribute fails refuse_unknown while xmlns did not.
	path := make([dynamic]tape.Step, context.temp_allocator)
	err := xml.unmarshal(transmute([]u8)string(`<root><empty k="v" extra="9"/></root>`), &got, read = {refuse_unknown = true, path = &path}, allocator = context.temp_allocator)
	testkit.expect_typed_refusal(t, err, .Unknown_Field, 19)
	testkit.expect_path(t, path[:], {"root", "empty", "extra"})
}

@(test)
maps_maybe_pointers_unions_and_raw :: proc(t: ^testing.T) {
	testkit.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	Val_U :: union {
		int,
		bool,
		string,
	}
	Pair_A :: struct {
		items: [dynamic]int,
		label: string,
		count: int,
	}
	Pair_B :: struct {
		items: [dynamic]int,
		label: string,
	}
	Box_U :: union {
		Pair_A,
		Pair_B,
	}
	Item :: struct {
		id: int,
	}
	Doc :: struct {
		r: struct {
			scores:  map[string]int,
			grouped: map[string][]int,
			opt_hit: Maybe(int),
			opt_nil: Maybe(int),
			opt_att: Maybe(Item),
			ptr_hit: ^int,
			ptr_nil: ^int,
			scalar:  Val_U,
			box:     Box_U,
			raw_el:  xml.Raw,
			raw_txt: xml.Raw,
		},
	}

	src := `<r>
		<scores><alice>10</alice><bob>20</bob></scores>
		<grouped><a>1</a><a>2</a><b>3</b></grouped>
		<opt_hit>99</opt_hit>
		<opt_nil/>
		<opt_att id="5"/>
		<ptr_hit>123</ptr_hit>
		<ptr_nil/>
		<scalar>hello</scalar>
		<box><items>10</items><items>20</items><label>win</label><count>not_int</count></box>
		<raw_el k="1"><b>x</b></raw_el>
		<raw_txt>a &amp; b</raw_txt>
	</r>`

	got: Doc
	path := make([dynamic]tape.Step, alloc)
	defer delete(path)
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string(src), &got, read = {path = &path}, allocator = alloc), nil)
	// Path must remain empty even though Pair_A failed inside Box_U before Pair_B succeeded!
	testing.expect_value(t, len(path), 0)

	testing.expect_value(t, got.r.scores["alice"], 10)
	testing.expect_value(t, got.r.scores["bob"], 20)
	if testing.expect_value(t, len(got.r.grouped["a"]), 2) {
		testing.expect_value(t, got.r.grouped["a"][0], 1)
		testing.expect_value(t, got.r.grouped["a"][1], 2)
	}
	testing.expect_value(t, len(got.r.grouped["b"]), 1)
	testing.expect_value(t, got.r.grouped["b"][0], 3)
	testing.expect_value(t, got.r.opt_hit, Maybe(int)(99))
	testing.expect_value(t, got.r.opt_nil, Maybe(int)(nil))
	testing.expect_value(t, got.r.opt_att, Maybe(Item)(Item{id = 5}))
	testing.expect(t, got.r.ptr_hit != nil && got.r.ptr_hit^ == 123)
	testing.expect(t, got.r.ptr_nil == nil)
	testing.expect_value(t, got.r.scalar, Val_U("hello"))
	pb, is_pb := got.r.box.(Pair_B)
	if testing.expect(t, is_pb) {
		testing.expect_value(t, pb.label, "win")
		if testing.expect_value(t, len(pb.items), 2) {
			testing.expect_value(t, pb.items[0], 10)
			testing.expect_value(t, pb.items[1], 20)
		}
		// Returned container allocator works for caller mutations!
		append(&pb.items, 30)
		testing.expect_value(t, len(pb.items), 3)
		delete(pb.items)
		delete(pb.label, alloc)
	}
	testing.expect_value(t, string(got.r.raw_el), `<raw_el k="1"><b>x</b></raw_el>`)
	testing.expect_value(t, string(got.r.raw_txt), `a &amp; b`)

	// Free all caller-owned allocations and verify zero leaks!
	for k in got.r.scores {
		delete(k, alloc)
	}
	delete(got.r.scores)
	for k, v in got.r.grouped {
		delete(k, alloc)
		delete(v, alloc)
	}
	delete(got.r.grouped)
	free(got.r.ptr_hit, alloc)
	if sv, is_s := got.r.scalar.(string); is_s {
		delete(sv, alloc)
	}
	delete(string(got.r.raw_el), alloc)
	delete(string(got.r.raw_txt), alloc)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
markup_unmarshal_f32_double_round_enum_int_escaped_tag_and_using :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `f32` single-rounding on midpoint decimal (`1.0000001788139343` rounds differently if cast through `f64`).
	F32_Doc :: struct {
		r: struct {
			v: f32,
		},
	}
	f32_str := "1.0000001788139343"
	want_f32, fok := strconv.parse_f32(f32_str)
	testing.expect(t, fok)
	f32_got: F32_Doc
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string("<r><v>1.0000001788139343</v></r>"), &f32_got, allocator = context.temp_allocator), nil)
	testing.expect_value(t, transmute(u32)f32_got.r.v, transmute(u32)want_f32)
	when ODIN_ENDIAN == .Little {
		Le_Doc :: struct { r: struct { a: f64le, b: f32le } }
		le_got: Le_Doc
		testing.expect_value(t, xml.unmarshal(transmute([]u8)string("<r><a>1.5</a><b>2.25</b></r>"), &le_got, allocator = context.temp_allocator), nil)
		testing.expect(t, le_got.r.a == 1.5 && le_got.r.b == 2.25)
	}

	// 2. `enums = .Int` rejects non-member integers for both scalar enums and `bit_set[Enum]`.
	Sparse_Enum :: enum u8 {
		Two  = 2,
		Five = 5,
	}
	Enum_Doc :: struct {
		r: struct {
			e:  Sparse_Enum,
			bs: bit_set[Sparse_Enum],
		},
	}
	eplan, eperr := xml.plan_make(Enum_Doc, {enums = .Int}, context.temp_allocator)
	testing.expect_value(t, eperr, nil)
	egot: Enum_Doc
	testing.expect_value(t, xml.unmarshal(transmute([]u8)string("<r><e>2</e><bs>2</bs><bs>5</bs></r>"), &egot, read = {plan = &eplan}, allocator = context.temp_allocator), nil)
	testing.expect_value(t, egot.r.e, Sparse_Enum.Two)
	testing.expect_value(t, egot.r.bs, bit_set[Sparse_Enum]{.Two, .Five})
	testkit.expect_typed_refusal(t, xml.unmarshal(transmute([]u8)string("<r><e>3</e></r>"), &egot, read = {plan = &eplan}, allocator = context.temp_allocator), .Not_A_Member, 6)
	testkit.expect_typed_refusal(t, xml.unmarshal(transmute([]u8)string("<r><bs>3</bs></r>"), &egot, read = {plan = &eplan}, allocator = context.temp_allocator), .Not_A_Member, 7)

	// 3. Without a prebuilt `Plan` (`plan == nil`), escaped tags (`xml:"a\-b"`) unescape cleanly and `using` structs flatten.
	Embedded :: struct {
		a: int,
		b: string,
	}
	No_Plan_Doc :: struct {
		r: struct {
			using emb: Embedded,
			dash:      string `xml:"a\-b"`,
			ignored:   string `xml:"-"`,
		},
	}
	np_got: No_Plan_Doc
	np_src := `<r a-b="yes"><a>7</a><b>hi</b><ignored>skip</ignored></r>`
	testing.expect_value(t, xml.unmarshal(transmute([]u8)np_src, &np_got, allocator = context.temp_allocator), nil)
	testing.expect_value(t, np_got.r.a, 7)
	testing.expect_value(t, np_got.r.b, "hi")
	testing.expect_value(t, np_got.r.dash, "yes")
	testing.expect_value(t, np_got.r.ignored, "")
}

