package render_tests

import "base:runtime"
import "core:bytes"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:render"
import "stury:testkit"
import "stury:formats/toml"

@(private = "file")
expect_tbl :: proc(t: ^testing.T, doc: ^tape.Document, want: string, opts := render.Options{}, loc := #caller_location) {
	got, err := render.write(doc, .Table, opts)
	defer delete(got)
	testing.expectf(t, err == nil && string(got) == want, "table: %v\ngot:\n%q\nwant:\n%q", err, got, want, loc = loc)
}

@(private = "file")
expect_md :: proc(t: ^testing.T, doc: ^tape.Document, want: string, opts := render.Options{}, loc := #caller_location) {
	got, err := render.write(doc, .Markdown, opts)
	defer delete(got)
	testing.expectf(t, err == nil && string(got) == want, "markdown: %v\ngot:\n%q\nwant:\n%q", err, got, want, loc = loc)
}

@(private = "file")
expect_json_tbl :: proc(t: ^testing.T, src, want: string, opts := render.Options{}, spec := json.Spec.Json, loc := #caller_location) {
	doc, err := json.build(transmute([]u8)src, spec)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil, loc = loc)
	expect_tbl(t, &doc, want, opts, loc)
}

@(private = "file")
expect_json_md :: proc(t: ^testing.T, src, want: string, opts := render.Options{}, spec := json.Spec.Json, loc := #caller_location) {
	doc, err := json.build(transmute([]u8)src, spec)
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil, loc = loc)
	expect_md(t, &doc, want, opts, loc)
}

// Mock format exercising non-string keys (`.Bytes` base64 keys, `.Number` float/inf/nan keys) and markup attributes.
@(private = "file", rodata)
MOCK_NONSTR_FMT := tape.Format {
	name = "mock-nonstr",
	caps = {.Json_Numbers},
	dups = .Last,
	room = proc "contextless" (_: []u8, n: tape.Node, _: ^tape.Format_Ext) -> int {
		if n.kind == .Bytes && n.role == .Key {
			r, _ := spell.base64_room(int(n.n))
			return r
		}
		return int(n.n)
	},
	decode = proc "contextless" (src: []u8, n: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
		raw := src[n.lo:][:n.n]
		if n.kind == .Bytes && n.role == .Key {
			need, ok := spell.base64_room(len(raw))
			if !ok || len(buf) < need {
				return "", false
			}
			return string(spell.base64_encode(buf, raw)), true
		}
		if len(buf) < len(raw) {
			return "", false
		}
		copy(buf, raw)
		return string(buf[:len(raw)]), true
	},
	number = proc "contextless" (src: []u8, n: tape.Node) -> spell.Number {
		s := string(src[n.lo:][:n.n])
		switch s {
		case ".inf":  return {kind = .Float, bits = transmute(u64)math.inf_f64(1)}
		case "-.inf": return {kind = .Float, bits = transmute(u64)math.inf_f64(-1)}
		case ".nan":  return {kind = .Float, bits = transmute(u64)math.nan_f64()}
		}
		num, _ := spell.number_strict(src, n.lo, n.lo + u64(n.n))
		return num
	},
	same_text = proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
		return a.n == b.n && string(src[a.lo:][:a.n]) == string(other[b.lo:][:b.n])
	},
	key_hash = proc "contextless" (src: []u8, a: tape.Token, seed: u64 = 0) -> u32 {
		return tape.text_hash(src[a.lo:][:a.n], seed)
	},
}

@(test)
render_table_styles_and_alignment :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[{"name":"alice","age":30,"active":true},{"name":"bob","age":7,"active":false}]`
	expect_json_tbl(t, src, "name   age  active\n-----  ---  ------\nalice   30  true\nbob      7  false\n")
	expect_json_tbl(t, src, "name   age  active\nalice   30  true\nbob      7  false\n", {compact = true})
	expect_json_tbl(t, src, "alice  30  true\nbob     7  false\n", {no_header = true})

	// Numeric column with null: numbers right-align while null left-aligns under auto alignment.
	expect_json_tbl(t, `[{"k":"a","v":10000},{"k":"b","v":null},{"k":"c","v":7}]`, "k      v\n-  -----\na  10000\nb  null\nc      7\n")
	expect_json_tbl(t, `[{"k":"a","v":10000},{"k":"b","v":null},{"k":"c","v":7}]`, "k      v\na  10000\nb  null\nc      7\n", {compact = true})
}

@(test)
render_markdown_tables_and_escaping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[{"col1":"val","col2":42},{"col1":"a|b\\c\nd\r\ne","col2":7}]`
	expect_json_md(t, src, "| col1 | col2 |\n| --- | ---: |\n| val | 42 |\n| a\\|b\\\\c<br>d<br>e | 7 |\n", {compact = true})
	expect_json_md(t, src, "| col1              | col2 |\n| ----------------- | ---: |\n| val               |   42 |\n| a\\|b\\\\c<br>d<br>e |    7 |\n")
	// `no_header` is ignored on Markdown so GFM tables always retain their header and divider rows.
	expect_json_md(t, src, "| col1 | col2 |\n| --- | ---: |\n| val | 42 |\n| a\\|b\\\\c<br>d<br>e | 7 |\n", {compact = true, no_header = true})
}

@(test)
render_shapes_heterogeneous_nested_and_empty :: proc(t: ^testing.T) {
	testkit.deadline(t)
	het := `[{"z":1,"a":"x"},{"a":"y","m":true},{"z":3,"b":null}]`
	expect_json_md(t, het, "| z | a | m | b |\n| ---: | --- | --- | --- |\n| 1 | x |  |  |\n|  | y | true |  |\n| 3 |  |  | null |\n", {compact = true})
	expect_json_md(t, het, "| a | b | m | z |\n| --- | --- | --- | ---: |\n| x |  |  | 1 |\n| y |  | true |  |\n|  | null |  | 3 |\n", {compact = true, sort_keys = true})

	expect_json_tbl(t, `[[1,"x"],[2,"y",true]]`, "0  1  2\n1  x\n2  y  true\n", {compact = true})
	expect_json_tbl(t, `{"b":2,"a":"hi"}`, "key  value\na    hi\nb    2\n", {compact = true, sort_keys = true})
	expect_json_md(t, `{"b":2,"a":"hi"}`, "| key | value |\n| --- | --- |\n| a | hi |\n| b | 2 |\n", {compact = true, sort_keys = true})
	expect_json_md(t, `42`, "| value |\n| ---: |\n| 42 |\n", {compact = true})
	expect_json_tbl(t, `[10,20,30]`, "value\n   10\n   20\n   30\n", {compact = true})
	expect_json_md(t, `[{"a":1},[2,3],"ok"]`, "| value |\n| --- |\n| {\"a\":1} |\n| [2,3] |\n| ok |\n", {compact = true})
	expect_json_md(t, `[{"id":1,"meta":{"z":true,"a":"p|q"},"tags":[1,2]}]`, "| id | meta | tags |\n| ---: | --- | --- |\n| 1 | {\"a\":\"p\\|q\",\"z\":true} | [1,2] |\n", {compact = true, sort_keys = true})

	for empty_src in ([?]string{"[]", "{}", "[{},{}]", "[[],[]]"}) {
		expect_json_tbl(t, empty_src, "")
		expect_json_md(t, empty_src, "")
	}
}

@(test)
render_utf8_width_and_control_chars :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, berr := json.build(transmute([]u8)string("[{\"label\":\"日本語\",\"note\":\"a\\nb\\tc\"},{\"label\":\"cafe\u0301\",\"note\":\"x\\u0000\\u001by\"}]"))
	defer tape.destroy(&doc)
	testing.expect_value(t, berr, nil)

	tbl, err := render.write(&doc)
	defer delete(tbl)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(tbl), "label   note\n------  ----------\n日本語  a\\nb\\tc\ncafe\u0301    x\\x00\\x1by\n")

	md, merr := render.write(&doc, .Markdown)
	defer delete(md)
	testing.expect_value(t, merr, nil)
	testing.expect(t, strings.contains(string(md), "| 日本語 | a<br>b c   |"))
	testing.expect(t, strings.contains(string(md), "| cafe\u0301   | x\\x00\\x1by |"))
}

@(test)
render_across_all_source_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_json_md(t, "[{k: 'hex', v: 0xff}, {k: 'nan', v: NaN}, {k: 'inf', v: -Infinity}]", "| k | v |\n| --- | ---: |\n| hex | 255 |\n| nan | NaN |\n| inf | -Infinity |\n", {compact = true}, .Json5)

	csv_doc, csv_err := dsv.build(transmute([]u8)string("item,qty\nbolt,12\nnut,3\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	csv_dup, dup_err := dsv.build(transmute([]u8)string("b,a,b\n1,2,3\n"), .Csv, {dups = .Last})
	csv_hdr, hdr_err := dsv.build(transmute([]u8)string("x,y\n"), .Csv)
	tsv_doc, tsv_err := dsv.build(transmute([]u8)string("alpha\t10\nbeta\t20\n"), .Tsv, {format = tape.Dsv_Options{no_header = true, infer = true}})
	defer {
		tape.destroy(&csv_doc)
		tape.destroy(&csv_dup)
		tape.destroy(&csv_hdr)
		tape.destroy(&tsv_doc)
	}
	testing.expect(t, csv_err == nil && dup_err == nil && hdr_err == nil && tsv_err == nil)
	expect_tbl(t, &csv_doc, "item  qty\nbolt   12\nnut     3\n", {compact = true})
	expect_md(t, &csv_dup, "| a | b |\n| --- | --- |\n| 2 | 3 |\n", {compact = true, sort_keys = true})
	expect_md(t, &csv_hdr, "| x | y |\n| --- | --- |\n", {compact = true})
	expect_tbl(t, &csv_hdr, "", {no_header = true})
	expect_md(t, &tsv_doc, "| 0 | 1 |\n| --- | ---: |\n| alpha | 10 |\n| beta | 20 |\n", {compact = true})

	toml_doc, toml_err := toml.build(transmute([]u8)string("title = \"demo\"\n[[items]]\nname = \"a\"\ncount = 1\n[[items]]\nname = \"b\"\ncount = 25\n"))
	defer tape.destroy(&toml_doc)
	testing.expect(t, toml_err == nil)
	items_node, items_p := tape.member({&toml_doc, nil}, tape.ROOT, "items")
	testing.expect(t, items_p == .Found)
	expect_md(t, &toml_doc, "| name | count |\n| --- | ---: |\n| a | 1 |\n| b | 25 |\n", {node = items_node, compact = true})

	// Mock markup document with element attribute fact and repeated child keys (`<root id="1"><item>one</item><item>two</item></root>`).
	{
		src := transmute([]u8)string("rootitemoneitemtwoid1")
		nodes := [?]tape.Node{
			{kind = .Object, role = .Value, n = 7, spelling = 1},
			{kind = .String, role = .Key, lo = 0, n = 4},
			{kind = .Object, role = .Value, n = 5, spelling = 2},
			{kind = .String, role = .Key, lo = 4, n = 4},
			{kind = .String, role = .Value, lo = 8, n = 3},
			{kind = .String, role = .Key, lo = 11, n = 4},
			{kind = .String, role = .Value, lo = 15, n = 3},
		}
		facts := [?]tape.Fact{
			{node = 2, kind = .Attribute, lo = 18, n = 3, value_at = 2},
		}
		markup_doc := tape.Document{src = src, nodes = nodes[:], facts = facts[:], present = {.Attribute}, format = &MOCK_NONSTR_FMT}
		root_el, root_p := tape.member({&markup_doc, nil}, tape.ROOT, "root")
		testing.expect(t, root_p == .Found)
		expect_tbl(t, &markup_doc, "key   value\nitem  one\nitem  two\n", {node = root_el, compact = true})
	}

	// Token_Tape framed sequence of mappings (`[{name: "alice", score: 100}, {name: "bob", score: 85}]`).
	{
		tt: write.Token_Tape
		testing.expect_value(t, write.token_tape_start(&tt, true, 0, context.allocator), nil)
		defer write.token_tape_drop(&tt)
		for step in ([?]struct { kind: write.Token_Kind, text: string }{
			{.Object, ""}, {.Key, "name"}, {.String, "alice"}, {.Key, "score"}, {.Number, "100"}, {.Close, ""},
			{.Object, ""}, {.Key, "name"}, {.String, "bob"}, {.Key, "score"}, {.Number, "85"}, {.Close, ""},
		}) {
			testing.expect_value(t, write.token_tape_take(&tt, step.kind, step.text), nil)
		}
		seq_doc, seq_err := write.token_tape_document(&tt)
		testing.expect_value(t, seq_err, nil)
		expect_tbl(t, &seq_doc, "name   score\nalice    100\nbob       85\n", {compact = true})
	}

	j_doc, _ := json.build(transmute([]u8)string(`[{"id":1,"tag":"ok"},{"id":2,"tag":"done"}]`))
	defer tape.destroy(&j_doc)
	cbor_bytes, _, cwerr := cbor.write(&j_doc)
	defer delete(cbor_bytes)
	cbor_doc, cberr := cbor.build(cbor_bytes)
	raw_cbor_doc, rcerr := cbor.build([]u8{0xA1, 0x01, 0x42, 0x68, 0x69})
	defer {
		tape.destroy(&cbor_doc)
		tape.destroy(&raw_cbor_doc)
	}
	testing.expect(t, cwerr == nil && cberr == nil && rcerr == nil)
	expect_md(t, &cbor_doc, "| id | tag |\n| ---: | --- |\n| 1 | ok |\n| 2 | done |\n", {compact = true})
	expect_tbl(t, &raw_cbor_doc, "key  value\n1    aGk=\n", {compact = true})
}

@(test)
render_docs_batch_streaming_sinks_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	d1, _ := json.build(transmute([]u8)string(`{"id":1,"name":"alice"}`))
	d2, _ := json.build(transmute([]u8)string(`{"id":2,"name":"bob","role":"admin"}`))
	defer tape.destroy(&d1)
	defer tape.destroy(&d2)
	docs := [?]tape.Document{d1, d2}

	batch_tbl, bterr := render.write_docs(docs[:], .Table, {compact = true})
	batch_md, bmerr := render.write_docs(docs[:], .Markdown, {compact = true})
	empty_docs, ederr := render.write_docs(nil)
	defer {
		delete(batch_tbl)
		delete(batch_md)
		delete(empty_docs)
	}
	testing.expect(t, bterr == nil && string(batch_tbl) == "id  name   role\n 1  alice\n 2  bob    admin\n")
	testing.expect(t, bmerr == nil && string(batch_md) == "| id | name | role |\n| ---: | --- | --- |\n| 1 | alice |  |\n| 2 | bob | admin |\n")
	testing.expect(t, ederr == nil && len(empty_docs) == 0)

	buf: bytes.Buffer
	defer bytes.buffer_destroy(&buf)
	testing.expect_value(t, render.write_to(bytes.buffer_to_stream(&buf), &d1, .Table, {compact = true}), nil)
	testing.expect_value(t, bytes.buffer_to_string(&buf), "key   value\nid    1\nname  alice\n")
	bytes.buffer_reset(&buf)
	testing.expect_value(t, render.write_to(bytes.buffer_to_stream(&buf), &d1, .Markdown, {compact = true}), nil)
	testing.expect_value(t, bytes.buffer_to_string(&buf), "| key | value |\n| --- | --- |\n| id | 1 |\n| name | alice |\n")

	tt: write.Token_Tape
	testing.expect_value(t, write.token_tape_start(&tt, true, 0, context.allocator), nil)
	defer write.token_tape_drop(&tt)
	for step in ([?]struct { kind: write.Token_Kind, text: string }{
		{.Object, ""}, {.Key, "k"}, {.String, "v1"}, {.Close, ""},
		{.Object, ""}, {.Key, "k"}, {.String, "v2"}, {.Close, ""},
	}) {
		testing.expect_value(t, write.token_tape_take(&tt, step.kind, step.text), nil)
	}
	tt_doc, tt_derr := write.token_tape_document(&tt)
	testing.expect_value(t, tt_derr, nil)
	expect_tbl(t, &tt_doc, "k\nv1\nv2\n", {compact = true})
	bytes.buffer_reset(&buf)
	testing.expect_value(t, render.write_to(bytes.buffer_to_stream(&buf), &tt_doc, .Markdown, {compact = true}), nil)
	testing.expect_value(t, bytes.buffer_to_string(&buf), "| k |\n| --- |\n| v1 |\n| v2 |\n")

	// Error checks: nil doc, nil sink, invalid node, partial scan doc, format == nil number fallback.
	bad_doc := write.Error(tape.Bad_Option{"doc"})
	_, nil_tbl_err := render.write(nil, .Table)
	_, nil_md_err := render.write(nil, .Markdown)
	testing.expect_value(t, nil_tbl_err, bad_doc)
	testing.expect_value(t, nil_md_err, bad_doc)
	testing.expect_value(t, render.write_to(bytes.buffer_to_stream(&buf), nil, .Table), bad_doc)
	testing.expect_value(t, render.write_to(bytes.buffer_to_stream(&buf), nil, .Markdown), bad_doc)
	testing.expect_value(t, render.write_to({}, &d1, .Table), write.Error(tape.Bad_Option{"sink"}))
	testing.expect_value(t, render.write_to({}, &d1, .Markdown), write.Error(tape.Bad_Option{"sink"}))
	_, bad_node := render.write(&d1, .Markdown, {node = 999})
	testing.expect_value(t, bad_node, write.Error(tape.Bad_Option{"node"}))

	// Nil format with a non-JSON number node must refuse cleanly with `.No_Spelling` instead of nil-dereferencing `doc.format`.
	nil_fmt_nodes := [?]tape.Node{{kind = .Number, role = .Value, lo = 0, n = 3}}
	nil_fmt_doc := tape.Document{src = transmute([]u8)string("NaN"), nodes = nil_fmt_nodes[:], format = nil}
	_, nf_err := render.write(&nil_fmt_doc)
	nf_ref, nf_ok := nf_err.(write.Refused)
	testing.expect(t, nf_ok && nf_ref.why == .No_Spelling)

	// Nil format with `.Number` key (valid JSON number and invalid `"NaN"`) and `.Bytes` key (`role == .Key` -> base64).
	{
		k_nodes := [?]tape.Node{
			{kind = .Object, role = .Value, n = 5, spelling = 2},
			{kind = .Number, role = .Key, lo = 0, n = 2},
			{kind = .String, role = .Value, lo = 2, n = 1},
			{kind = .Bytes, role = .Key, lo = 3, n = 2},
			{kind = .String, role = .Value, lo = 5, n = 1},
		}
		k_doc := tape.Document{src = transmute([]u8)string("42ahib"), nodes = k_nodes[:], format = nil}
		expect_tbl(t, &k_doc, "key   value\n42    a\naGk=  b\n", {compact = true})

		bad_k_nodes := [?]tape.Node{
			{kind = .Object, role = .Value, n = 3, spelling = 1},
			{kind = .Number, role = .Key, lo = 0, n = 3},
			{kind = .String, role = .Value, lo = 3, n = 1},
		}
		bad_k_doc := tape.Document{src = transmute([]u8)string("NaNx"), nodes = bad_k_nodes[:], format = nil}
		_, bk_err := render.write(&bad_k_doc)
		bk_ref, bk_ok := bk_err.(write.Refused)
		testing.expect(t, bk_ok && bk_ref.why == .No_Spelling)
	}

	demand, _ := tape.demand_of([][]tape.Step{{tape.Index(0)}})
	defer tape.destroy(&demand)
	part, perr := json.scan(transmute([]u8)string(`[{"a":1},{"a":2}]`), &demand)
	defer tape.destroy(&part)
	testing.expect_value(t, perr, nil)
	_, p_terr := render.write(&part, .Table)
	_, p_merr := render.write(&part, .Markdown)
	r1, ok1 := p_terr.(write.Refused)
	r2, ok2 := p_merr.(write.Refused)
	testing.expect(t, ok1 && r1.why == .Partial && ok2 && r2.why == .Partial)
}

@(private = "file")
Render_Sweep_Run :: struct {
	doc:                           ^tape.Document,
	markdown, sink, sort, compact: bool,
}

@(private = "file")
render_sweep_one :: proc(data: rawptr, a: runtime.Allocator) {
	r := (^Render_Sweep_Run)(data)
	opts := render.Options{sort_keys = r.sort, compact = r.compact}
	mode: render.Mode = .Markdown if r.markdown else .Table
	err: write.Error
	if r.sink {
		taken: bytes.Buffer
		bytes.buffer_init_allocator(&taken, 0, 0, context.allocator)
		defer bytes.buffer_destroy(&taken)
		s := bytes.buffer_to_stream(&taken)
		err = render.write_to(s, r.doc, mode, opts, a)
	} else {
		text: []u8
		text, err = render.write(r.doc, mode, opts, a)
		if err == nil {
			delete(text, a)
		}
	}
	if err != nil {
		_ = err.(runtime.Allocator_Error)
	}
}

@(test)
render_table_markdown_oom_sweep_and_zero_temp :: proc(t: ^testing.T) {
	testkit.deadline(t)

	jdoc, jerr := json.build(transmute([]u8)string(`[{"z":1,"name":"日本語|a\\b\nc","meta":{"k":true,"arr":[1,2]}},{"name":"alice","extra":null,"z":200}]`))
	cdoc, cerr := dsv.build(transmute([]u8)string("b,a\n1,\"x|y\"\n20,z\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	obj_doc, oerr := json.build(transmute([]u8)string(`{"b":[1,2],"a":"hello\nworld"}`))
	defer {
		tape.destroy(&jdoc)
		tape.destroy(&cdoc)
		tape.destroy(&obj_doc)
	}
	testing.expect(t, jerr == nil && cerr == nil && oerr == nil)

	docs := [?]^tape.Document{&jdoc, &cdoc, &obj_doc}
	for d in docs {
		for md in ([?]bool{false, true}) {
			for sink in ([?]bool{false, true}) {
				for sort in ([?]bool{false, true}) {
					run := Render_Sweep_Run{doc = d, markdown = md, sink = sink, sort = sort, compact = !md && sort}
					s := testkit.sweep_failures(render_sweep_one, &run)
					testing.expectf(t, s.bad == 0 && s.refused >= 1, "oom sweep md=%v sink=%v sort=%v: %v", md, sink, sort, s)
				}
			}
		}
	}

	// Verify zero allocations on `context.temp_allocator`.
	f := testkit.Failing{backing = context.temp_allocator, fail_at = -1}
	prev_temp := context.temp_allocator
	context.temp_allocator = testkit.failing_allocator(&f)
	defer context.temp_allocator = prev_temp

	for d in docs {
		for cmp in ([?]bool{false, true}) {
			t_out, terr := render.write(d, .Table, {compact = cmp, sort_keys = true})
			delete(t_out)
			testing.expect_value(t, terr, nil)
			m_out, merr := render.write(d, .Markdown, {compact = cmp, sort_keys = !cmp})
			delete(m_out)
			testing.expect_value(t, merr, nil)
		}
	}
	batch := [?]tape.Document{jdoc, obj_doc}
	bt, bterr := render.write_docs(batch[:], .Table)
	bm, bmerr := render.write_docs(batch[:], .Markdown)
	delete(bt)
	delete(bm)
	testing.expect(t, bterr == nil && bmerr == nil && f.count == 0)
}

@(private = "file")
Token_Tape_Render_Sweep :: struct {
	markdown, framed: bool,
}

@(private = "file")
token_tape_render_sweep_one :: proc(data: rawptr, a: runtime.Allocator) {
	r := (^Token_Tape_Render_Sweep)(data)
	tt: write.Token_Tape
	if err := write.token_tape_start(&tt, r.framed, 0, a); err != nil {
		return
	}
	defer write.token_tape_drop(&tt)
	for step in ([?]struct { kind: write.Token_Kind, text: string }{{.Object, ""}, {.Key, "k"}, {.Number, "1"}, {.Close, ""}}) {
		if terr := write.token_tape_take(&tt, step.kind, step.text); terr != nil {
			_ = terr.(runtime.Allocator_Error)
			return
		}
	}
	doc, derr := write.token_tape_document(&tt)
	if derr != nil {
		return
	}
	mode: render.Mode = .Markdown if r.markdown else .Table
	text, eerr := render.write(&doc, mode, {compact = true}, a)
	if eerr == nil {
		delete(text, a)
	} else {
		_ = eerr.(runtime.Allocator_Error)
	}
}

@(test)
render_oom_dsv_row_and_non_string_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for md in ([?]bool{false, true}) {
		for framed in ([?]bool{false, true}) {
			run := Token_Tape_Render_Sweep{markdown = md, framed = framed}
			s := testkit.sweep_failures(token_tape_render_sweep_one, &run)
			testing.expectf(t, s.bad == 0 && s.refused >= 1, "token_tape render sweep md=%v framed=%v: %v", md, framed, s)
		}
	}

	sample_doc, serr := json.build(transmute([]u8)string(`[{"a":1,"b":"x"}]`))
	defer tape.destroy(&sample_doc)
	testing.expect_value(t, serr, nil)
	docs := [?]tape.Document{sample_doc}
	sink_buf: bytes.Buffer
	defer bytes.buffer_destroy(&sink_buf)
	sink := bytes.buffer_to_stream(&sink_buf)
	oom := write.Error(runtime.Allocator_Error.Out_Of_Memory)
	for bad_alloc in ([?]runtime.Allocator{mem.nil_allocator(), {}}) {
		_, e1 := render.write(&sample_doc, .Table, {}, bad_alloc)
		_, e2 := render.write_docs(docs[:], .Table, {}, bad_alloc)
		_, e3 := render.write(&sample_doc, .Markdown, {}, bad_alloc)
		_, e4 := render.write_docs(docs[:], .Markdown, {}, bad_alloc)
		testing.expect(t, e1 == oom && e2 == oom && e3 == oom && e4 == oom)
		testing.expect_value(t, render.write_to(sink, &sample_doc, .Table, {}, bad_alloc), oom)
		testing.expect_value(t, render.write_to(sink, &sample_doc, .Markdown, {}, bad_alloc), oom)
	}

	// `opts.node` pointing directly to a DSV row `.Object` (no key nodes; keys live in `Tabular_Ext.keys`).
	csv_doc, cerr := dsv.build(transmute([]u8)string("name,qty\nbolt,12\nnut,3\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&csv_doc)
	row0, row0_p := tape.element({&csv_doc, nil}, tape.ROOT, 0)
	testing.expect(t, cerr == nil && row0_p == .Found)
	expect_tbl(t, &csv_doc, "key   value\nname  bolt\nqty   12\n", {node = row0, compact = true})
	csv_docs := [?]tape.Document{csv_doc}
	batch_dsv_row, bderr := render.write_docs(csv_docs[:], .Markdown, {node = row0, compact = true})
	defer delete(batch_dsv_row)
	testing.expect(t, bderr == nil && string(batch_dsv_row) == "| name | qty |\n| --- | ---: |\n| bolt | 12 |\n")

	// CBOR `.Bytes` keys (single base64) + synthetic non-string keys (`.Bytes`, `.Number` `1e0`, `.inf`, `-.inf`, `.nan`).
	cbor_bkey_doc, cbk_err := cbor.build([]u8{0x81, 0xA1, 0x42, 0x68, 0x69, 0x18, 0x2A})
	cbor_nb_doc, cnb_err := cbor.build([]u8{0x81, 0xA1, 0x61, 0x6D, 0xA1, 0x42, 0x68, 0x69, 0x07})
	defer {
		tape.destroy(&cbor_bkey_doc)
		tape.destroy(&cbor_nb_doc)
	}
	testing.expect(t, cbk_err == nil && cnb_err == nil)
	expect_md(t, &cbor_bkey_doc, "| aGk= |\n| ---: |\n| 42 |\n", {compact = true})
	expect_md(t, &cbor_nb_doc, "| m |\n| --- |\n| {\"aGk=\":7} |\n", {compact = true})
	{
		// `[ { h'6869': 1, 1e0: 2, .inf: 3, -.inf: 4, .nan: 5 } ]`
		ns_src := transmute([]u8)string("hi1e0.inf-.inf.nan12345")
		ns_nodes := [?]tape.Node{
			{kind = .Array, role = .Value, n = 12, spelling = 1},
			{kind = .Object, role = .Value, n = 11, spelling = 5},
			{kind = .Bytes, role = .Key, lo = 0, n = 2, spelling = tape.SPELLING_DECODE},
			{kind = .Number, role = .Value, lo = 18, n = 1},
			{kind = .Number, role = .Key, lo = 2, n = 3},
			{kind = .Number, role = .Value, lo = 19, n = 1},
			{kind = .Number, role = .Key, lo = 5, n = 4, spelling = tape.NUMBER_TEXT},
			{kind = .Number, role = .Value, lo = 20, n = 1},
			{kind = .Number, role = .Key, lo = 9, n = 5, spelling = tape.NUMBER_TEXT},
			{kind = .Number, role = .Value, lo = 21, n = 1},
			{kind = .Number, role = .Key, lo = 14, n = 4, spelling = tape.NUMBER_TEXT},
			{kind = .Number, role = .Value, lo = 22, n = 1},
		}
		ns_doc := tape.Document{src = ns_src, nodes = ns_nodes[:], format = &MOCK_NONSTR_FMT}
		ns_md, ns_werr := render.write(&ns_doc, .Markdown, {compact = true})
		defer delete(ns_md)
		testing.expect(t, ns_werr == nil && strings.contains(string(ns_md), "| aGk= |") && strings.contains(string(ns_md), "| 1 | 2 | 3 | 4 | 5 |\n"))
	}

	// Synthetic `tape.Document` with container keys (`[1, 2]`) + duplicate container key (`.Last`) + OOM sweep.
	ck_nodes := [?]tape.Node{
		{kind = .Array, role = .Value, n = 10, spelling = 1},
		{kind = .Object, role = .Value, n = 9, spelling = 2},
		{kind = .Array, role = .Key, n = 3, spelling = 2},
		{kind = .Number, role = .Value, lo = 0, n = 1},
		{kind = .Number, role = .Value, lo = 1, n = 1},
		{kind = .String, role = .Value, lo = 2, n = 5},
		{kind = .Array, role = .Key, n = 3, spelling = 2},
		{kind = .Number, role = .Value, lo = 0, n = 1},
		{kind = .Number, role = .Value, lo = 1, n = 1},
		{kind = .String, role = .Value, lo = 7, n = 4},
	}
	ck_doc := tape.Document{src = transmute([]u8)string("12firstlast"), nodes = ck_nodes[:], format = json.as(.Json)}
	expect_md(t, &ck_doc, "| [1,2] |\n| --- |\n| last |\n", {compact = true})
	ck_run := Render_Sweep_Run{doc = &ck_doc, markdown = true}
	ck_sweep := testkit.sweep_failures(render_sweep_one, &ck_run)
	testing.expectf(t, ck_sweep.bad == 0 && ck_sweep.refused >= 1, "container key oom sweep: %v", ck_sweep)

	// `opts.node = tape.NO_NODE` returns `Bad_Option{"node"}`.
	bad_node_err := write.Error(tape.Bad_Option{"node"})
	_, no_node_tbl := render.write(&sample_doc, .Table, {node = tape.NO_NODE})
	_, no_node_md := render.write(&sample_doc, .Markdown, {node = tape.NO_NODE})
	_, no_node_docs := render.write_docs(docs[:], .Table, {node = tape.NO_NODE})
	testing.expect(t, no_node_tbl == bad_node_err && no_node_md == bad_node_err && no_node_docs == bad_node_err)

	// Plain underline alignment on empty col 0, repeated element tags (`Token_Tape`), ragged DSV `.Last`.
	expect_json_tbl(t, `[{"":"","b":1}]`, "   b\n-  -\n   1\n")

	{
		tt: write.Token_Tape
		testing.expect_value(t, write.token_tape_start(&tt, false, 0, context.allocator), nil)
		defer write.token_tape_drop(&tt)
		for step in ([?]struct { kind: write.Token_Kind, text: string }{
			{.Object, ""}, {.Key, "list"}, {.Object, ""},
			{.Key, "x"}, {.String, "1"},
			{.Key, "x"}, {.String, "2"},
			{.Key, "y"}, {.String, "3"},
			{.Key, "x"}, {.String, "4"},
			{.Close, ""}, {.Close, ""},
		}) {
			testing.expect_value(t, write.token_tape_take(&tt, step.kind, step.text), nil)
		}
		rep_doc, rerr := write.token_tape_document(&tt)
		testing.expect_value(t, rerr, nil)
		list_el, list_p := tape.member({&rep_doc, nil}, tape.ROOT, "list")
		testing.expect(t, list_p == .Found)
		expect_md(t, &rep_doc, "| key | value |\n| --- | --- |\n| x | 1 |\n| x | 2 |\n| y | 3 |\n| x | 4 |\n", {node = list_el, compact = true})
	}

	rag_doc, rag_err := dsv.build(transmute([]u8)string("a,b,a\n1,2\n"), .Csv, {dups = .Last, tolerate = {.Ragged}})
	defer tape.destroy(&rag_doc)
	testing.expect_value(t, rag_err, nil)
	expect_md(t, &rag_doc, "| b | a |\n| --- | --- |\n| 2 | 1 |\n", {compact = true})
}

@(test)
render_container_keys_unicode_and_wide_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Single root object with container keys (`{[1,2]: "a", "b": 42}`).
	kv_nodes := [?]tape.Node{
		{kind = .Object, role = .Value, n = 7, spelling = 2},
		{kind = .Array, role = .Key, n = 3, spelling = 2},
		{kind = .Number, role = .Value, lo = 0, n = 1},
		{kind = .Number, role = .Value, lo = 1, n = 1},
		{kind = .String, role = .Value, lo = 2, n = 1},
		{kind = .String, role = .Key, lo = 3, n = 1},
		{kind = .Number, role = .Value, lo = 4, n = 2},
	}
	kv_doc := tape.Document{src = transmute([]u8)string("12ab42"), nodes = kv_nodes[:], format = json.as(.Json)}
	expect_tbl(t, &kv_doc, "key    value\n[1,2]  a\nb      42\n", {compact = true})

	// Mixed scalar + container keys and `.Last` precedence between `"[1,2]"` and `[1,2]`.
	mix_nodes := [?]tape.Node{
		{kind = .Array, role = .Value, n = 10, spelling = 1},
		{kind = .Object, role = .Value, n = 9, spelling = 3},
		{kind = .String, role = .Key, lo = 0, n = 5},
		{kind = .String, role = .Value, lo = 5, n = 3},
		{kind = .Array, role = .Key, n = 3, spelling = 2},
		{kind = .Number, role = .Value, lo = 1, n = 1},
		{kind = .Number, role = .Value, lo = 3, n = 1},
		{kind = .String, role = .Value, lo = 8, n = 3},
		{kind = .String, role = .Key, lo = 11, n = 1},
		{kind = .Number, role = .Value, lo = 12, n = 2},
	}
	mix_doc := tape.Document{src = transmute([]u8)string("[1,2]strarrb42"), nodes = mix_nodes[:], format = json.as(.Json)}
	expect_md(t, &mix_doc, "| [1,2] | b |\n| --- | ---: |\n| arr | 42 |\n", {compact = true})

	// Japanese NFD combining marks (`か\u3099`, `U+302A`) have display width 0.
	expect_json_tbl(t, "[{\"s\":\"か\u3099\"},{\"s\":\"x\u302ay\"}]", "s\n--\nか\u3099\nx\u302ay\n")
	expect_json_md(t, "[{\"s\":\"か\u3099\"},{\"s\":\"x\u302ay\"}]", "| s   |\n| --- |\n| か\u3099  |\n| x\u302ay  |\n")

	// G233-F01: Markdown `max_width` must terminate when a right-aligned column sits at width 4 alongside another width-4 column.
	mw_doc, mw_err := json.build(transmute([]u8)string(`[{"name":"abcd","n":1234}]`))
	defer tape.destroy(&mw_doc)
	testing.expect_value(t, mw_err, nil)
	for mw in 1 ..= 14 {
		md, err := render.write(&mw_doc, .Markdown, {max_width = mw})
		delete(md)
		testing.expect_value(t, err, nil)
		tb, terr := render.write(&mw_doc, .Table, {max_width = mw, no_header = true})
		delete(tb)
		testing.expect_value(t, terr, nil)
	}

	// Raw invalid UTF-8 byte `0x9B` (8-bit C1 CSI) escapes as `\x9b` (width 4).
	raw_src := []u8{'a', 0x9B, 'b'}
	inv_nodes := [?]tape.Node{{kind = .String, role = .Value, lo = 0, n = 3}}
	inv_doc := tape.Document{src = raw_src, nodes = inv_nodes[:], format = json.as(.Json)}
	expect_tbl(t, &inv_doc, "value\n------\na\\x9bb\n")

	// Wide table (> 64 columns & > 32 sorted keys) exercises hash-table dedup, merge sort, and heap `Column_Metrics`.
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "[{")
	for i := 69; i >= 0; i -= 1 {
		if i < 69 {
			strings.write_byte(&sb, ',')
		}
		strings.write_byte(&sb, '"')
		strings.write_byte(&sb, 'k')
		strings.write_byte(&sb, '0' + u8(i / 10))
		strings.write_byte(&sb, '0' + u8(i % 10))
		strings.write_string(&sb, "\":")
		strings.write_int(&sb, i)
	}
	strings.write_string(&sb, "}]")
	wide_doc, werr := json.build(transmute([]u8)strings.to_string(sb))
	defer tape.destroy(&wide_doc)
	testing.expect_value(t, werr, nil)
	wide_md, wmerr := render.write(&wide_doc, .Markdown, {sort_keys = true})
	defer delete(wide_md)
	testing.expect(t, wmerr == nil && strings.has_prefix(string(wide_md), "|  k00 |  k01 |  k02 |"))
	wide_tbl, wterr := render.write(&wide_doc, .Table, {sort_keys = true})
	defer delete(wide_tbl)
	testing.expect(t, wterr == nil && strings.has_prefix(string(wide_tbl), "k00  k01  k02") && strings.contains(string(wide_tbl), " 69"))
}

// A short-returning resize allocator forces `write.Out` to drop `out.buf` to `nil` (`write.room` returns `nil`);
// `render`'s `put_repeat_byte` must check `out.err != nil || p == nil` before `runtime.memset` and return `.Out_Of_Memory`
// cleanly without segfaulting or leaking.
@(test)
render_short_resize_oom_does_not_segfault :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Wide first row (~5000 chars) + multiple short rows with a second column forces `put_repeat_byte` to emit
	// >20 KiB of dashes and padding spaces, exceeding `write.Out`'s `2 * len(text_buf)` hint in both table and markdown.
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `[{"col":"`)
	for _ in 0 ..< 5000 {
		strings.write_byte(&sb, 'a')
	}
	strings.write_string(&sb, `","tail":"1"}`)
	for _ in 0 ..< 6 {
		strings.write_string(&sb, `,{"col":"x","tail":"2"}`)
	}
	strings.write_byte(&sb, ']')
	doc, berr := json.build(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	Short_Alloc :: struct {
		backing: runtime.Allocator,
		resizes: int,
	}
	short_alloc :: proc(s: ^Short_Alloc) -> runtime.Allocator {
		return {
			data = s,
			procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
				s := (^Short_Alloc)(data)
				if (mode == .Resize || mode == .Resize_Non_Zeroed) && old_size >= write.ROOM_MAX {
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

	// 1. Table render under short-returning resize allocator.
	{
		sa := Short_Alloc{backing = context.allocator}
		out, err := render.write(&doc, .Table, {}, short_alloc(&sa))
		delete(out, context.allocator)
		testing.expect(t, sa.resizes > 0)
		testing.expect_value(t, err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
	}

	// 2. Markdown render under short-returning resize allocator.
	{
		sa := Short_Alloc{backing = context.allocator}
		out, err := render.write(&doc, .Markdown, {}, short_alloc(&sa))
		delete(out, context.allocator)
		testing.expect(t, sa.resizes > 0)
		testing.expect_value(t, err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
	}

	// 3. Progressive failing-allocator sweep on both table and markdown.
	for fail_at in 0 ..< 48 {
		f1 := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		a1 := testkit.failing_allocator(&f1)
		out1, err1 := render.write(&doc, .Table, {}, a1)
		if err1 == nil {
			delete(out1, a1)
			break
		}
		testing.expect_value(t, err1, write.Error(runtime.Allocator_Error.Out_Of_Memory))
	}
	for fail_at in 0 ..< 48 {
		f2 := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		a2 := testkit.failing_allocator(&f2)
		out2, err2 := render.write(&doc, .Markdown, {}, a2)
		if err2 == nil {
			delete(out2, a2)
			break
		}
		testing.expect_value(t, err2, write.Error(runtime.Allocator_Error.Out_Of_Memory))
	}
}

@(test)
render_write_empty_header_options :: proc(t: ^testing.T) {
	testkit.deadline(t)

	cols := [?]string{"z|b", "a"}
	// Plain table (default, compact, sort_keys, no_header, max_width, color)
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		err := render.write_empty_header(strings.to_writer(&sb), cols[:], .Table, {})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, strings.to_string(sb), "z|b  a\n---  -\n")
	}
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		err := render.write_empty_header(strings.to_writer(&sb), cols[:], .Table, {sort_keys = true, compact = true})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, strings.to_string(sb), "a  z|b\n")
	}
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		err := render.write_empty_header(strings.to_writer(&sb), cols[:], .Table, {no_header = true})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, strings.to_string(sb), "")
	}
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		err := render.write_empty_header(strings.to_writer(&sb), cols[:], .Table, {color = true})
		testing.expect_value(t, err, nil)
		testing.expect(t, strings.contains(strings.to_string(sb), "\x1b["), strings.to_string(sb))
	}
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		long_cols := [?]string{"very_long_header_one", "very_long_header_two"}
		err := render.write_empty_header(strings.to_writer(&sb), long_cols[:], .Table, {max_width = 16})
		testing.expect_value(t, err, nil)
		testing.expect(t, strings.contains(strings.to_string(sb), "…"), strings.to_string(sb))
	}
	// Markdown pipe table (GFM escaping, sort_keys, compact, ignores no_header/color)
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		err := render.write_empty_header(strings.to_writer(&sb), cols[:], .Markdown, {no_header = true})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, strings.to_string(sb), "| z\\|b | a   |\n| ---- | --- |\n")
	}
	{
		sb: strings.Builder
		defer strings.builder_destroy(&sb)
		err := render.write_empty_header(strings.to_writer(&sb), cols[:], .Markdown, {sort_keys = true, compact = true})
		testing.expect_value(t, err, nil)
		testing.expect_value(t, strings.to_string(sb), "| a | z\\|b |\n| --- | --- |\n")
	}
}
