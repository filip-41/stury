// The reads of a TOML text: the document a build gives, its node readers, a scan and the records.
package toml_tests

import "core:math"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:lib/base/spell"
import "stury:formats/toml"

@(test)
build_dumps_tables_strings_numbers_and_datetimes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	Dump_Case :: struct {
		src:  string,
		want: string,
		spec: toml.Spec,
	}
	for c in ([?]Dump_Case{
		// Paths and tables
		{"[a.b]\nx = 1\n[a]\ny = 2\n[a.b.c]\nz = 3\n", `{"a":{"b":{"x":1,"c":{"z":3}},"y":2}}`, .Toml_1_0},
		{"[[l]]\nn = 1\n[l.sub]\ns = 'a'\n[[l]]\nn = 2\n[[l.k]]\n", `{"l":[{"n":1,"sub":{"s":"a"}},{"n":2,"k":[{}]}]}`, .Toml_1_0},
		{"a.b.c = 1\na.d = {e = [1, {f = 2}]}\n", `{"a":{"b":{"c":1},"d":{"e":[1,{"f":2}]}}}`, .Toml_1_0},
		{"", `{}`, .Toml_1_0},
		{"a = 1\na = 2\n", "duplicate_key", .Toml_1_0},
		// Strings
		{"a = \"x\\ty\\u00e9\\U0001F600\"\nb = 'c:\\d'\n\"k\\n\" = 1\n'l\\' = 2\n", "{\"a\":\"x\\ty\u00e9\U0001F600\",\"b\":\"c:\\\\d\",\"k\\n\":1,\"l\\\\\":2}", .Toml_1_0},
		{"a = \"\"\"\nline\\\n   next\"\"\"\nb = '''\r\nraw\\'''\nc = \"\"\"q\"\"\"\"\"\n", `{"a":"linenext","b":"raw\\","c":"q\"\""}`, .Toml_1_0},
		{"a = \"\\e\\x41\"\n", "{\"a\":\"\\eA\"}", .Toml_1_1},
		// Numbers
		{"a = 0xff\nb = 0o17\nc = 0b101\nd = 1_000\ne = +3\nf = -0\ng = -9223372036854775808\nh = 0o7\n", `{"a":255,"b":15,"c":5,"d":1000,"e":3,"f":0,"g":-9223372036854775808,"h":7}`, .Toml_1_0},
		{"a = 1.5\nb = -2e3\nc = 6.626_070e-34\nd = +inf\ne = -inf\nf = nan\n", `{"a":1.5,"b":-2000,"c":6.62607e-34,"d":+Inf,"e":-Inf,"f":nan}`, .Toml_1_0},
		// Datetimes
		{"a = 1979-05-27T07:32:00Z\nb = 1979-05-27 07:32:00.999\nc = 1979-05-27\nd = 07:32:00\ne = 1979-05-27T00:32:00-07:00\n", `{"a":dt:1979-05-27T07:32:00Z,"b":dt:1979-05-27 07:32:00.999,"c":dt:1979-05-27,"d":dt:07:32:00,"e":dt:1979-05-27T00:32:00-07:00}`, .Toml_1_0},
		{"a = 07:32\n", `{"a":dt:07:32}`, .Toml_1_1},
		{"a = 07:32\n", "bad_datetime", .Toml_1_0},
	}) {
		testing.expect_value(t, dumped(c.src, c.spec), c.want)
	}

	// Node-level number metadata: -inf, exponent form, and wide floats.
	doc, err := toml.build(transmute([]u8)string("a = -inf\nb = 1e2\n"))
	defer tape.destroy(&doc)
	expect_nil(t, err)
	n, _ := tape.node_number(&doc, 2)
	testing.expect(t, n.kind == .Float && math.is_inf(transmute(f64)n.bits, -1))
	form, _ := tape.number_form(&doc, 4)
	testing.expect(t, form.exponent && form.int_digits == 1)
	wide, werr := toml.build(transmute([]u8)string("a = 1e400\nb = -1_0e400\n"))
	defer tape.destroy(&wide)
	expect_nil(t, werr)
	for at in ([]tape.Node_Index{2, 4}) {
		w, _ := tape.node_number(&wide, at)
		testing.expect(t, w.kind == .Wide)
	}
	// G051-F01: >4,224-byte decimals that underflow match `.Plain` (`{±0.0, .Float}`); large finite stays `.Wide`.
	z := strings.repeat("0", 4221, context.temp_allocator)
	uf, uferr := toml.build(transmute([]u8)strings.concatenate({"a = +0.", z, "1e-100\nb = -0.", z, "1e-100\nc = +1.", z, "000000000\n"}, context.temp_allocator))
	defer tape.destroy(&uf)
	expect_nil(t, uferr)
	ua, _ := tape.node_number(&uf, 2)
	ub, _ := tape.node_number(&uf, 4)
	uc, _ := tape.node_number(&uf, 6)
	testing.expect(t, ua == spell.Number{0, .Float} && ub == spell.Number{1 << 63, .Float} && uc.kind == .Wide)
}

@(test)
comments_are_facts_of_their_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("# head\n\na = 1 # one\n[t]\n# above\nb = [\n  1,\n  # last\n]\n")
	doc, err := toml.build(src)
	defer tape.destroy(&doc)
	expect_nil(t, err)
	Want :: struct {
		kind: tape.Fact_Kind,
		node: tape.Node_Index,
		text: string,
	}
	want := []Want{{.Comment, 0, "# head"}, {.Comment_Inline, 2, "# one"}, {.Comment, 6, "# above"}, {.Comment_Foot, 6, "# last"}}
	if testing.expect_value(t, len(doc.facts), len(want)) {
		for f, i in doc.facts {
			testing.expectf(t, f.kind == want[i].kind && f.node == want[i].node && string(tape.span_bytes(&doc, f.lo, f.n)) == want[i].text, "fact %d: %v", i, f)
		}
	}
}

// The comment above a header that defines a table other headers made is the table's, in a build and in a scan that
// keeps facts.
@(test)
comments_above_a_late_header_are_its_tables :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("[a.b]\n[c]\nx = 1\n# head of a\n[a]\n[d]\ny = 1\n")
	doc, err := toml.build(src)
	defer tape.destroy(&doc)
	expect_nil(t, err)
	a, _ := tape.member({&doc, nil}, tape.ROOT, "a")
	d, _ := tape.demand_of({{tape.Name("a")}}, facts = true)
	defer tape.destroy(&d)
	scan, serr := toml.scan(src, &d)
	defer tape.destroy(&scan)
	expect_nil(t, serr)
	kept, _, _ := tape.answer({&scan, nil}, 0, 0)
	for got, i in ([]^tape.Document{&doc, &scan}) {
		at := a if i == 0 else kept
		if testing.expectf(t, len(got.facts) == 1, "%d: %v", i, got.facts) {
			f := got.facts[0]
			testing.expectf(t, f.kind == .Comment && f.node == at && string(tape.span_bytes(got, f.lo, f.n)) == "# head of a", "%d: %v", i, f)
		}
	}
}

@(test)
reads_refuse_options_they_do_not_take :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("a = 1\n")
	testing.expect_value(t, testkit.code_of(toml.validate(src, opts = {format = tape.Dsv_Options{}})), "bad option format")
	_, err := toml.build(src, opts = {format = tape.Dsv_Options{}})
	testing.expect_value(t, testkit.code_of(err), "bad option format")
	_, err = toml.scan(src, nil, opts = {dups = .All})
	testing.expect_value(t, testkit.code_of(err), "bad option dups")
}

@(test)
records_single_root_members_and_refuse_policy :: proc(t: ^testing.T) {
	testkit.deadline(t)
	out: [4]tape.Record

	// 1. Single-document records: valid, BOM, empty, duplicate key fault, and unsupported framings.
	src := transmute([]u8)string("a = 1\n[t]\nb = [1, 2]\n")
	r := toml.records_open(src)
	defer tape.destroy(&r)
	testing.expect_value(t, toml.records_next(&r, out[:]), 1)
	testing.expect(t, out[0].lo == 0 && out[0].hi == u64(len(src)) && out[0].err == nil && r.err == nil)

	v := toml.records_open(src)
	defer tape.destroy(&v)
	testing.expect(t, toml.records_validate(&v, out[:]) == 0 && v.index == 1 && v.err == nil)

	marked := toml.records_open(transmute([]u8)string("\xef\xbb\xbfa = 1\n"))
	defer tape.destroy(&marked)
	testing.expect_value(t, toml.records_next(&marked, out[:]), 1)
	testing.expect(t, out[0].lo == 3 && out[0].hi == 9 && out[0].err == nil)

	empty := toml.records_open(nil)
	defer tape.destroy(&empty)
	testing.expect_value(t, toml.records_validate(&empty, out[:]), 0)

	Refusal_Case :: struct {
		text:    string,
		framing: tape.Framing,
		code:    string,
	}
	for c in ([?]Refusal_Case{
		{"a = 1\na = 2\n", .Concatenated, "duplicate_key"},
		{"a = 1\n[a]\n", .Members, "duplicate_key"},
		{"a = 1\n[t]\nb = [1, 2]\n", .Lines, "bad option framing"},
		{"a = 1\n[t]\nb = [1, 2]\n", .Elements, "bad option framing"},
	}) {
		x := toml.records_open(transmute([]u8)c.text, c.framing)
		defer tape.destroy(&x)
		testing.expect_value(t, toml.records_validate(&x, out[:]), 0)
		testing.expect_value(t, testkit.code_of(x.err), c.code)
	}

	// 2. Root members are records with keys, spans, and nested scans.
	msrc := transmute([]u8)string("a = 'x'\n[t]\nb = [1, 2]\n[u.v]\nc = 3\n[t.w]\nd = 4\n")
	mr := toml.records_open(msrc, .Members)
	defer tape.destroy(&mr)
	md, _ := tape.demand_of({{tape.Name("b"), tape.Index(1)}})
	defer tape.destroy(&md)
	mdocs: [4]tape.Document
	n := toml.records_scan(&mr, &md, out[:], mdocs[:])
	defer for &doc in mdocs[:n] {
		tape.destroy(&doc)
	}
	expect_nil(t, mr.err)
	if testing.expect_value(t, n, 3) {
		keys := [3]string{"a", "t", "u"}
		for rec, i in out[:n] {
			testing.expectf(t, string(msrc[rec.key.lo:][:rec.key.n]) == keys[i] && rec.err == nil, "record %d: %v", i, rec)
		}
		testing.expect(t, out[0].lo == 4 && out[0].hi == 7)
		_, p0, _ := tape.answer({&mdocs[0], nil}, 0, 0)
		n1, p1, _ := tape.answer({&mdocs[1], nil}, 0, 0)
		_, p2, _ := tape.answer({&mdocs[2], nil}, 0, 0)
		testing.expect(t, p0 == .Wrong_Kind && p1 == .Found && p2 == .Missing)
		v1, ok1 := tape.node_number(&mdocs[1], n1)
		testing.expect(t, ok1 && v1 == spell.Number{2, .Int})
	}

	// 3. Records take `.Refuse` as every TOML read does, as a repeated key is a fault whatever the policy.
	rsrc := transmute([]u8)string("a = 1\n[t]\nb = 2\n")
	for framing in ([?]tape.Framing{.Concatenated, .Members}) {
		docs: [4]tape.Document
		d, _ := tape.demand_of({{tape.Name("b")}})
		defer tape.destroy(&d)
		rv := toml.records_open(rsrc, framing, opts = {dups = .Refuse})
		defer tape.destroy(&rv)
		rf := toml.records_open(rsrc, framing, opts = {dups = .Refuse})
		defer tape.destroy(&rf)
		rs := toml.records_open(rsrc, framing, opts = {dups = .Refuse})
		defer tape.destroy_records(&rs)
		want := 1 if framing == .Concatenated else 2
		testing.expect_value(t, toml.records_validate(&rv, out[:]), 0)
		testing.expect_value(t, rv.index, u64(want))
		testing.expect_value(t, toml.records_next(&rf, out[:]), want)
		sn := toml.records_scan(&rs, &d, out[:], docs[:])
		testing.expect_value(t, sn, want)
		for &doc in docs[:sn] {
			tape.destroy(&doc)
		}
		testing.expect(t, rv.err == nil && rf.err == nil && rs.err == nil)
	}
}

// The records at a path are the members of the table or the elements of the array it reaches, each as the build
// reads it, and a path to no such container holds none.
@(test)
records_at_a_path_are_the_children_of_the_container :: proc(t: ^testing.T) {
	testkit.deadline(t)
	texts := []string {
		"a = 'x'\n[t]\nb = [1, [2, 3], {c = 4}]\n[u.v]\nc = 3\n[t.w]\nd = 4\n",
		"[[p]]\nq = 1\n[[p]]\nq = [5, 6]\nr.s = 'z'\n[[p.n]]\nm = true\n",
		"x = { y = { z = [[], [1], { w = 2 }] } }\nk = 1979-05-27T07:32:00Z\n",
		"a = 1\na = 2\n",
	}
	read: int
	for text in texts {
		for spec in toml.Spec {
			read += testkit.records_at_agree(t, toml.reads(spec), toml.as(spec), transmute([]u8)text, {}, text)
		}
	}
	testing.expect(t, read > 0)
}

// Records at a path under `Budget.steps` end with the verdict `validate` gives, which counts the containers outside the
// one the path reaches too.
@(test)
records_at_a_path_keep_the_steps_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("a = [{b = 1}, [2]]\n[t]\nc = [3, [4, {d = 5}]]\n[u.v]\nw = {x = [6]}\n")
	path := []tape.Step{tape.Name("t"), tape.Name("c")}
	over := 0
	for steps in 1 ..= 12 {
		opts := toml.Options{budget = {steps = u64(steps)}}
		want := toml.validate(src, opts = opts)
		r := toml.records_open(src, .Elements, opts = opts, path = path)
		defer tape.destroy(&r)
		out: [4]tape.Record
		for toml.records_validate(&r, out[:]) == len(out) {}
		_, past := want.(tape.Exceeded)
		over += int(past)
		testing.expectf(t, r.err == want, "%d steps: records end with %v, validate %v", steps, r.err, want)
	}
	testing.expect(t, over > 0 && over < 12)
}

// A build of a text that holds a node per byte or close to it fits the bound its nodes are reserved by.
@(test)
dense_texts_fit_the_node_bound :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for text in ([]string{"a.b.c.d.e.f.g=1", "[a.b.c.d]\n[a.b.c.e]", "a=[[],[],[[]]]", "a={}\nb={}", "[[a]]\n[[a]]\n[[a]]"}) {
		doc, err := toml.build(transmute([]u8)text, opts = {budget = {nodes = u32(len(text)) + 1}})
		expect_nil(t, err)
		testing.expectf(t, len(doc.nodes) <= len(text) + 1, "%q: %d nodes", text, len(doc.nodes))
		tape.destroy(&doc)
	}
}

@(test)
validate_and_build_agree_on_budget_nodes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	for text in ([]string{
		"",
		"a = 1\n",
		"a = [1, 2, 3, 4, 5]\n",
		"[[a]]\nx = 1\n[[a]]\nx = 2\n[[a]]\nx = 3\n",
		"a = [{x = 1}, {x = 2}, {x = 3}]\n",
	}) {
		src := transmute([]u8)text
		full, ferr := toml.build(src)
		expect_nil(t, ferr)
		exact := u32(len(full.nodes))
		tape.destroy(&full)

		// At exact node count, both `validate` and `build` succeed.
		expect_nil(t, toml.validate(src, opts = {budget = {nodes = exact}}))
		ok_doc, ok_err := toml.build(src, opts = {budget = {nodes = exact}})
		expect_nil(t, ok_err)
		tape.destroy(&ok_doc)

		// One node below exact (when > 1), both `validate` and `build` fail with `Exceeded{.Nodes}`.
		if exact > 1 {
			verr := toml.validate(src, opts = {budget = {nodes = exact - 1}})
			_, berr := toml.build(src, opts = {budget = {nodes = exact - 1}})
			ve, vok := verr.(tape.Exceeded)
			be, bok := berr.(tape.Exceeded)
			testing.expectf(t, vok && ve.kind == .Nodes, "%q validate budget=%d: got %v", text, exact - 1, verr)
			testing.expectf(t, bok && be.kind == .Nodes, "%q build budget=%d: got %v", text, exact - 1, berr)
		}
	}
	// R1-C2: comment-heavy validate with `budget.nodes` skips comment/notes allocation.
	comments_src := transmute([]u8)strings.repeat("# comment line\n", 1000, context.temp_allocator)
	expect_nil(t, toml.validate(comments_src, opts = {budget = {nodes = 1000, memory = 4096}}))
	// R1-C3: large single-string TOML succeeds without upfront 64 MiB reservation.
	big_src := transmute([]u8)strings.concatenate({"s = \"", strings.repeat("x", 1 << 20, context.temp_allocator), "\"\n"}, context.temp_allocator)
	expect_nil(t, toml.validate(big_src, opts = {budget = {memory = 64 * 1024}}))
	// R1-C1: distinct `opts.seed` values preserve duplicate-key refusal on a >16-key table.
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 24 { strings.write_string(&b, "k"); strings.write_int(&b, i); strings.write_string(&b, " = 1\n") }
	strings.write_string(&b, "k0 = 2\n")
	wide_src := transmute([]u8)strings.to_string(b)
	for seed in ([]u64{1, 0x9e3779b97f4a7c15}) {
		testing.expect_value(t, testkit.code_of(toml.validate(wide_src, opts = {seed = seed})), "duplicate_key")
	}
}
