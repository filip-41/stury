package xml_tests

import "core:strings"
import "core:testing"
import "stury:testkit"
import "stury:formats/xml"

// Typed writes: a value written as XML is the text of its element.

@(private = "file")
Document :: struct {
	r: struct {
		a: int,
		b: string,
	},
}

@(private = "file")
Bad_Name_Doc :: struct {
	x: int `xml:"123 bad>name"`,
}

@(test)
a_value_marshals_to_its_element :: proc(t: ^testing.T) {
	testkit.deadline(t)
	value := Document{r = {a = 1, b = "x<y"}}
	plan, perr := xml.plan_make(Document)
	testing.expect(t, perr == nil)
	defer xml.plan_destroy(&plan)
	text, err := xml.marshal(&value, .Xml, {}, &plan)
	defer delete(text)
	testing.expectf(t, err == nil && string(text) == "<r><a>1</a><b>x&lt;y</b></r>", "%v\n%s", err, text)

	// Invalid XML element name from struct tag is refused.
	bad := Bad_Name_Doc{x = 1}
	_, berr := xml.marshal(&bad)
	r, ok := berr.(xml.Refused)
	testing.expectf(t, ok && r.why == .No_Spelling, "bad marshal name: %v", berr)
}

@(private = "file")
Rich_Item :: struct {
	id:   i64,
	name: string,
	flag: bool,
	note: Maybe(string),
}

@(private = "file")
Rich_Body :: struct {
	items: []Rich_Item `xml:"item"`,
	opt:   ^int        `xml:"opt"`,
}

@(private = "file")
Rich_Doc :: struct {
	root: Rich_Body `xml:"root"`,
}

@(test)
marshal_direct_handles_slices_nulls_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan, perr := xml.plan_make(Rich_Doc)
	testing.expect(t, perr == nil)
	defer xml.plan_destroy(&plan)

	items := [?]Rich_Item{
		{id = 1, name = "a&b", flag = true, note = "ok"},
		{id = -2, name = "c>d", flag = false, note = nil},
	}
	doc := Rich_Doc{root = {items = items[:]}}
	text, err := xml.marshal(&doc, .Xml, {}, &plan)
	defer delete(text)
	want := "<root><item><id>1</id><name>a&amp;b</name><flag>true</flag><note>ok</note></item><item><id>-2</id><name>c&gt;d</name><flag>false</flag><note/></item><opt/></root>"
	testing.expectf(t, err == nil && string(text) == want, "got: %v %s", err, text)

	// Pretty-printed marshal falls back to Writer and stays valid XML.
	pretty, perr2 := xml.marshal(&doc, .Xml, {indent = 2}, &plan)
	defer delete(pretty)
	testing.expectf(t, perr2 == nil && xml.validate(pretty) == nil, "pretty: %v %s", perr2, pretty)

	// Empty slice under an element has no XML spelling and is refused.
	empty := Rich_Doc{root = {items = nil}}
	_, eerr := xml.marshal(&empty, .Xml, {}, &plan)
	er, eok := eerr.(xml.Refused)
	testing.expectf(t, eok && er.why == .No_Spelling, "empty slice: %v", eerr)

	// Invalid UTF-8 and forbidden control bytes are refused.
	bad_bytes := [?]u8{0xff, 0xfe}
	bad_utf8_items := [?]Rich_Item{{id = 1, name = string(bad_bytes[:])}}
	bad_utf8 := Rich_Doc{root = {items = bad_utf8_items[:]}}
	_, uerr := xml.marshal(&bad_utf8, .Xml, {}, &plan)
	ur, uok := uerr.(xml.Refused)
	testing.expectf(t, uok && ur.why == .No_Spelling, "bad utf8: %v", uerr)

	bad_ctl_items := [?]Rich_Item{{id = 1, name = "a\x00b"}}
	bad_ctl := Rich_Doc{root = {items = bad_ctl_items[:]}}
	_, cerr := xml.marshal(&bad_ctl, .Xml, {}, &plan)
	cr, cok := cerr.(xml.Refused)
	testing.expectf(t, cok && cr.why == .No_Spelling, "bad ctl: %v", cerr)
}

@(test)
marshal_respects_using_and_plan_rename :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Root struct with `using` embedded multi-field struct has two roots -> must be refused (not emit invalid multi-root XML!).
	Two_Fields :: struct {
		a: int,
		b: int,
	}
	Multi_Root :: struct {
		using inner: Two_Fields,
	}
	mr := Multi_Root{inner = {a = 1, b = 2}}
	_, merr := xml.marshal(&mr)
	mref, mok := merr.(xml.Refused)
	testing.expectf(t, mok && mref.why == .No_Spelling, "using multi-root: %v", merr)

	// 2. Child struct with `using` flattens inner fields properly.
	Child_Body :: struct {
		using inner: Two_Fields,
	}
	Wrap_Using :: struct {
		root: Child_Body,
	}
	wu := Wrap_Using{root = {inner = {a = 1, b = 2}}}
	wout, werr := xml.marshal(&wu)
	defer delete(wout)
	testing.expectf(t, werr == nil && string(wout) == "<root><a>1</a><b>2</b></root>", "using child: err=%v out=%q", werr, string(wout))
	testing.expect_value(t, xml.validate(wout), nil)

	// 3. `plan.options.rename` must be honored even on compact structs eligible for `xml_can_direct`.
	Rename_Inner :: struct {
		first_name: string,
		item_count: int,
	}
	Rename_Doc :: struct {
		my_root: Rename_Inner,
	}
	rplan, rperr := xml.plan_make(Rename_Doc, {rename = .Camel})
	testing.expect_value(t, rperr, nil)
	defer xml.plan_destroy(&rplan)
	rd := Rename_Doc{my_root = {first_name = "alice", item_count = 3}}
	rout, rerr := xml.marshal(&rd, .Xml, {}, &rplan)
	defer delete(rout)
	testing.expectf(t, rerr == nil && string(rout) == "<myRoot><firstName>alice</firstName><itemCount>3</itemCount></myRoot>", "rename: err=%v out=%q", rerr, string(rout))
	testing.expect_value(t, xml.validate(rout), nil)
}

@(test)
marshal_long_field_name_and_sink_flush_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Direct marshaler with a >600 B field name (exceeding `XML_FAST_KEY_MAX`) followed by a 192 B inline string
	// and a fast-key sibling must keep `XML_SLOP` headroom in `xml_ensure` (ASan catches any OOB write).
	Long_Body :: struct {
		pad: string,
		long_field: string `xml:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"`,
		after: int,
	}
	Long_Wrap :: struct {
		root: struct {
			item: []Long_Body,
		},
	}
	val190 := strings.repeat("x", 190, context.temp_allocator)
	items := make([]Long_Body, 12, context.temp_allocator)
	for &it, i in items {
		it = {pad = strings.repeat("p", 10 + i * 7, context.temp_allocator), long_field = val190, after = i}
	}
	lw := Long_Wrap{root = {item = items}}
	lout, lerr := xml.marshal(&lw)
	defer delete(lout)
	testing.expect_value(t, lerr, nil)
	testing.expect_value(t, xml.validate(lout), nil)

	// 2. Streaming `marshal_to` across sink flush boundaries (`write.SINK_BYTES`) with `nil` pointer fields must
	// never emit `<opt/></opt>` when the sink flushes right after `xml_put_null`.
	Row_Nil :: struct {
		pad: string,
		opt: ^int,
		end: int,
	}
	Stream_Doc :: struct {
		root: struct {
			row: []Row_Nil,
		},
	}
	rows := make([]Row_Nil, 2400, context.temp_allocator)
	for &r, i in rows {
		r = {pad = strings.repeat("z", 1 + (i % 31), context.temp_allocator), opt = nil, end = i}
	}
	sd := Stream_Doc{root = {row = rows}}
	var_b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&var_b)
	sw := strings.to_writer(&var_b)
	serr := xml.marshal_to(sw, &sd)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, xml.validate(var_b.buf[:]), nil)
	testing.expect(t, !strings.contains(string(var_b.buf[:]), "<opt/></opt>"))

	// 3. Streaming `marshal_to` with an empty slice positioned across sink flush boundaries must still return
	// `Refused{.No_Spelling}` (not flush a raw NUL byte).
	Row_Empty :: struct {
		pad: string,
		xs:  []int,
		end: int,
	}
	Empty_Stream_Doc :: struct {
		root: struct {
			row: []Row_Empty,
		},
	}
	one := [1]int{7}
	for pad_len in ([]int{0, 1, 7, 13, 29}) {
		erows := make([]Row_Empty, 1600, context.temp_allocator)
		for &r, i in erows {
			r = {pad = strings.repeat("q", 24 + (i % 7), context.temp_allocator), xs = one[:], end = i}
		}
		// Place the empty slice near every flush alignment around 64 KiB `SINK_BYTES`.
		erows[1200].pad = strings.repeat("q", pad_len, context.temp_allocator)
		erows[1200].xs = nil
		esd := Empty_Stream_Doc{root = {row = erows}}
		eb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&eb)
		eerr := xml.marshal_to(strings.to_writer(&eb), &esd)
		ref, is_ref := eerr.(xml.Refused)
		testing.expectf(t, is_ref && ref.why == .No_Spelling, "pad_len=%d: got %v", pad_len, eerr)
		testing.expectf(t, !strings.contains(string(eb.buf[:]), "\x00"), "pad_len=%d: NUL leaked to sink", pad_len)
	}
	free_all(context.temp_allocator)
}
