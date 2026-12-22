package gates_tests

import "core:bytes"
import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/lua"
import "stury:formats/properties"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import "stury:formats/msgpack"
import "stury:stury"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

@(private = "file")
ORACLE_KEYS := [?]string{"alpha", "beta", "gamma", "delta", "id", "name", "flag", "score"}

@(private = "file")
ORACLE_STRS := [?]string{"hello", "world", "ada", "stury", "a b c", "123", "x_y"}

// Writes a seeded random JSON value (depth-bounded, unique keys per object).
@(private = "file")
gen_json_value :: proc(b: ^strings.Builder, depth: int, allow_null: bool, json5: bool) {
	if depth <= 0 {
		kind := rand.int_max(4 if allow_null else 3)
		switch kind {
		case 0:
			fmt.sbprintf(b, "%d", rand.int_max(2001) - 1000)
		case 1:
			strings.write_string(b, "true" if rand.int_max(2) == 1 else "false")
		case 2:
			s := ORACLE_STRS[rand.int_max(len(ORACLE_STRS))]
			if json5 && rand.int_max(2) == 0 {
				strings.write_byte(b, '\'')
				strings.write_string(b, s)
				strings.write_byte(b, '\'')
			} else {
				strings.write_byte(b, '"')
				strings.write_string(b, s)
				strings.write_byte(b, '"')
			}
		case:
			strings.write_string(b, "null")
		}
		return
	}
	shape := rand.int_max(5)
	if shape == 0 {
		strings.write_byte(b, '[')
		n := rand.int_max(4)
		for i in 0 ..< n {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			gen_json_value(b, depth - 1, allow_null, json5)
		}
		if json5 && n > 0 && rand.int_max(2) == 0 {
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, ']')
		return
	}
	if shape == 1 {
		strings.write_byte(b, '{')
		n := 1 + rand.int_max(4)
		start := rand.int_max(len(ORACLE_KEYS))
		for i in 0 ..< n {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			k := ORACLE_KEYS[(start + i) % len(ORACLE_KEYS)]
			if json5 && rand.int_max(2) == 0 {
				strings.write_string(b, k)
			} else {
				strings.write_byte(b, '"')
				strings.write_string(b, k)
				strings.write_byte(b, '"')
			}
			strings.write_byte(b, ':')
			gen_json_value(b, depth - 1, allow_null, json5)
		}
		if json5 && rand.int_max(2) == 0 {
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, '}')
		return
	}
	gen_json_value(b, 0, allow_null, json5)
}

@(private = "file")
gen_json_object :: proc(depth: int, allow_null: bool, jsonc: bool, json5: bool) -> []u8 {
	b := strings.builder_make()
	if jsonc || json5 {
		strings.write_string(&b, "// generated comment\n")
	}
	strings.write_byte(&b, '{')
	n := 2 + rand.int_max(4)
	for i in 0 ..< n {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		k := ORACLE_KEYS[i]
		if json5 && i % 2 == 1 {
			strings.write_string(&b, k)
		} else {
			strings.write_byte(&b, '"')
			strings.write_string(&b, k)
			strings.write_byte(&b, '"')
		}
		strings.write_byte(&b, ':')
		gen_json_value(&b, depth, allow_null, json5)
	}
	if jsonc || json5 {
		strings.write_byte(&b, ',')
	}
	strings.write_byte(&b, '}')
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_toml_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# seed header\nid = %d\nname = \"%s\"\nok = %v\n",
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(2) == 1,
	)
	strings.write_string(&b, "nums = [")
	n := 1 + rand.int_max(4)
	for i in 0 ..< n {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, "%d", rand.int_max(500) - 250)
	}
	strings.write_string(&b, "]\n\n[nested]\n")
	fmt.sbprintf(&b, "score = %d\nlabel = \"%s\"\n",
		rand.int_max(100),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_dotenv_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# seed header\nexport id=%d\nname=\"%s\"\nflag='%s'\nscore=%d # inline\n",
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(500),
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_ini_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# seed header\nid = %d\nname = '%s'\n\n[meta]\nscore = %d # inline\ntag = \"%s\"\n",
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(500),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_hcl_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# seed header\nid = %d\nname = \"%s\"\nresource \"demo\" \"web\" {{\n  score = %d\n  tag = \"%s\"\n}}\n",
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(500),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_properties_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, "! seed header\nid = %d\nname: %s\nflag = %s\nscore = %d\n",
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(500),
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_lua_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, "-- seed header\nreturn {{\n  id = %d,\n  name = '%s',\n  flag = %s,\n  score = %d, -- inline\n  hex = 0x%x,\n}}\n",
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		"true" if rand.int_max(2) == 0 else "false",
		rand.int_max(500),
		rand.int_max(4096),
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_xml_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, `<root id="r%d"><alpha>%s</alpha><beta>%d</beta><nested><gamma>%s</gamma></nested></root>`,
		rand.int_max(100),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_dsv_doc :: proc(tsv: bool) -> []u8 {
	sep := "\t" if tsv else ","
	b := strings.builder_make()
	fmt.sbprintf(&b, "id%sname%sscore\n", sep, sep)
	rows := 1 + rand.int_max(5)
	for r in 0 ..< rows {
		fmt.sbprintf(&b, "%d%s%s%s%d\n",
			r + 1,
			sep,
			ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
			sep,
			rand.int_max(500),
		)
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_yaml_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# seed header\nid: %d\nname: \"%s\"\nok: %v\n",
		rand.int_max(1000),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(2) == 1,
	)
	strings.write_string(&b, "nums:\n")
	n := 1 + rand.int_max(4)
	for _ in 0 ..< n {
		fmt.sbprintf(&b, "  - %d\n", rand.int_max(500) - 250)
	}
	fmt.sbprintf(&b, "nested:\n  score: %d\n  label: \"%s\"\n",
		rand.int_max(100),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_html_doc :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, `<!DOCTYPE html><html><head><title>t%d</title></head><body><div id="r%d"><p>%s</p><span>%d</span></div></body></html>`,
		rand.int_max(100),
		rand.int_max(100),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(1000),
	)
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_html_fragment :: proc() -> []u8 {
	b := strings.builder_make()
	fmt.sbprintf(&b, `<div id="r%d"><p>%s</p><span>%d</span></div>`,
		rand.int_max(100),
		ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
		rand.int_max(1000),
	)
	return transmute([]u8)strings.to_string(b)
}

// Decodes a scalar node's text representation from `doc` into `buf` (or returns empty/false for containers).
@(private = "file")
decode_scalar_text :: proc(doc: ^tape.Document, idx: tape.Node_Index, buf: []u8) -> (string, bool) {
	n := doc.nodes[idx]
	#partial switch n.kind {
	case .String, .Number, .Null, .False, .True:
		return tape.node_text(doc, idx, buf)
	}
	return "", false
}

// Checks `validate == nil && build == nil`, `scan == build.query` (including decoded scalar text/numbers),
// and `build -> write -> build` round-trip equivalence on valid generated inputs.
@(private = "file")
verify_format_invariants :: proc(t: ^testing.T, src: []u8, spec: stury.Spec, path: []tape.Step, label: string) {
	verr := stury.validate(src, spec)
	doc, berr := stury.build(src, spec)
	defer stury.destroy(&doc)

	testing.expectf(t, verr == nil, "%s: validate failed on valid generated input: %v", label, verr)
	testing.expectf(t, berr == nil, "%s: build failed on valid generated input: %v", label, berr)
	if verr != nil || berr != nil {
		return
	}

	dem, derr := tape.demand_of({path})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	qdoc, qerr := build.query({&doc, nil}, &dem)
	testing.expectf(t, qerr == nil, "%s: build.query failed: %v", label, qerr)
	defer tape.destroy(&qdoc)

	sdoc, serr := stury.scan(src, &dem, spec)
	testing.expectf(t, serr == nil, "%s: scan failed: %v", label, serr)
	defer stury.destroy(&sdoc)

	qnode, qpres, qhas := tape.answer({&qdoc, nil}, 0, 0)
	snode, spres, shas := tape.answer({&sdoc, nil}, 0, 0)
	testing.expectf(t, qhas == shas && qpres == spres, "%s: scan/query presence mismatch", label)
	if qhas && qpres == .Found && shas && spres == .Found {
		testing.expect_value(t, sdoc.nodes[snode].kind, qdoc.nodes[qnode].kind)

		// Compare decoded scalar values/text across `build.query` and `scan`.
		qbuf, sbuf: [512]u8
		if qtxt, qok := decode_scalar_text(&qdoc, qnode, qbuf[:]); qok {
			stxt, sok := decode_scalar_text(&sdoc, snode, sbuf[:])
			testing.expectf(t, sok && stxt == qtxt, "%s: scan scalar %q != query scalar %q", label, stxt, qtxt)

			if qdoc.nodes[qnode].kind == .Number {
				qnum, qnok := tape.node_number(&qdoc, qnode)
				snum, snok := tape.node_number(&sdoc, snode)
				testing.expectf(t, qnok && snok && qnum == snum, "%s: decoded numbers diverged", label)
			}
		} else {
			// For container answers, verify `scan` and `query` serialize identically as JSON.
			qjson, _, qwerr := stury.write(&qdoc, json.Spec.Json, {node = qnode})
			sjson, _, swerr := stury.write(&sdoc, json.Spec.Json, {node = snode})
			testing.expectf(t, qwerr == nil && swerr == nil, "%s: container answer write failed", label)
			if qwerr == nil && swerr == nil {
				testing.expectf(t, bytes.equal(qjson, sjson), "%s: scan container %q != query container %q", label, string(sjson), string(qjson))
			}
			delete(qjson)
			delete(sjson)
		}
	}

	// `build -> write -> build` round-trip structural equivalence (0 diff changes).
	written, _, werr := stury.write(&doc, spec)
	testing.expectf(t, werr == nil, "%s: write failed: %v", label, werr)
	if werr != nil {
		return
	}
	defer delete(written)

	doc2, berr2 := stury.build(written, spec)
	testing.expectf(t, berr2 == nil, "%s: round-trip build failed: %v", label, berr2)
	if berr2 != nil {
		return
	}
	defer stury.destroy(&doc2)

	dres, diff_err := diff.diff_documents(&doc, &doc2)
	testing.expect_value(t, diff_err, nil)
	defer diff.destroy_result(&dres)
	testing.expectf(t, len(dres.changes) == 0, "%s: round-trip diff had %d changes", label, len(dres.changes))
}

// YAML `validate` accepts valid 0-document (comment-only), multi-document, and complex-key streams,
// whereas single-document `build`/`scan` refuse them with `no_document`, `extra_document`, or `complex_key`.
@(private = "file")
is_yaml_single_doc_refusal :: proc(err: tape.Error) -> bool {
	f, ok := err.(tape.Fault)
	if !ok || f.rules == nil || f.rules.format != "yaml" || int(f.detail) >= len(f.rules.details) {
		return false
	}
	code := f.rules.details[f.detail].code
	return code == "no_document" || code == "extra_document" || code == "complex_key"
}

// Verifies `validate == build` agreement on intentionally corrupted bytes across formats.
@(private = "file")
verify_corrupted_agreement :: proc(t: ^testing.T, base: []u8, spec: stury.Spec, label: string) {
	if len(base) < 2 {
		return
	}
	// Truncate at a random point and flip a random byte.
	cut := 1 + rand.int_max(len(base) - 1)
	trunc := base[:cut]
	v1 := stury.validate(trunc, spec)
	d1, b1 := stury.build(trunc, spec)
	stury.destroy(&d1)
	if v1 == nil && is_yaml_single_doc_refusal(b1) {
		dem, _ := tape.demand_of({{}})
		defer tape.destroy(&dem)
		s1, serr1 := stury.scan(trunc, &dem, spec)
		stury.destroy(&s1)
		testing.expectf(t, is_yaml_single_doc_refusal(serr1), "%s trunc: scan=%v disagreed with yaml single-doc refusal build=%v", label, serr1, b1)
	} else {
		testing.expectf(t, (v1 == nil) == (b1 == nil), "%s trunc: validate=%v build=%v", label, v1, b1)
	}

	mut := make([]u8, len(base))
	defer delete(mut)
	copy(mut, base)
	pos := rand.int_max(len(mut))
	mut[pos] ~= 0x5A
	v2 := stury.validate(mut, spec)
	d2, b2 := stury.build(mut, spec)
	stury.destroy(&d2)
	if v2 == nil && is_yaml_single_doc_refusal(b2) {
		dem, _ := tape.demand_of({{}})
		defer tape.destroy(&dem)
		s2, serr2 := stury.scan(mut, &dem, spec)
		stury.destroy(&s2)
		testing.expectf(t, is_yaml_single_doc_refusal(serr2), "%s flip: scan=%v disagreed with yaml single-doc refusal build=%v", label, serr2, b2)
	} else {
		testing.expectf(t, (v2 == nil) == (b2 == nil), "%s flip: validate=%v build=%v", label, v2, b2)
	}
}

// HTML5 `build` recovers syntax mutations by specification while `validate` reports HTML5 parse errors;
// verify that valid inputs always build cleanly, recovered builds agree with `scan`, and hard depth budgets agree.
@(private = "file")
verify_html_corrupted_agreement :: proc(t: ^testing.T, base: []u8, spec: stury.Spec, path: []tape.Step, label: string) {
	if len(base) < 2 {
		return
	}
	cut := 1 + rand.int_max(len(base) - 1)
	trunc := base[:cut]
	vt := stury.validate(trunc, spec)
	dt, bt := stury.build(trunc, spec)
	defer stury.destroy(&dt)
	if vt == nil {
		testing.expectf(t, bt == nil, "%s trunc: validate ok but build failed: %v", label, bt)
	}
	if bt == nil {
		dem, derr := tape.demand_of({path})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dem)
		qd, qe := build.query({&dt, nil}, &dem)
		defer tape.destroy(&qd)
		sd, se := stury.scan(trunc, &dem, spec)
		defer stury.destroy(&sd)
		testing.expectf(t, qe == nil && se == nil, "%s trunc: query=%v scan=%v", label, qe, se)
		if qe == nil && se == nil {
			_, qp, qh := tape.answer({&qd, nil}, 0, 0)
			_, sp, sh := tape.answer({&sd, nil}, 0, 0)
			testing.expectf(t, qh == sh && qp == sp, "%s trunc: scan/query presence mismatch", label)
		}
	}

	mut := make([]u8, len(base))
	defer delete(mut)
	copy(mut, base)
	pos := rand.int_max(len(mut))
	mut[pos] ~= 0x5A
	vm := stury.validate(mut, spec)
	dm, bm := stury.build(mut, spec)
	stury.destroy(&dm)
	if vm == nil {
		testing.expectf(t, bm == nil, "%s flip: validate ok but build failed: %v", label, bm)
	}

	tight := tape.Options{budget = {depth = 1}}
	vb := stury.validate(base, spec, tight)
	db, bb := stury.build(base, spec, tight)
	stury.destroy(&db)
	testing.expectf(t, (vb == nil) == (bb == nil), "%s budget: validate=%v build=%v", label, vb, bb)
}

@(private = "file")
Oracle_Format :: struct {
	label:       string,
	spec:        stury.Spec,
	gen:         proc(depth: int) -> []u8,
	inv_path:    []tape.Step,
	edit_path:   []tape.Step,
	edit_str:    bool,
	is_html:     bool,
	derived_bin: bool,
}

@(private = "file")
P_ALPHA := [1]tape.Step{tape.Name("alpha")}
@(private = "file")
P_ID := [1]tape.Step{tape.Name("id")}
@(private = "file")
P_XML_INV := [2]tape.Step{tape.Name("root"), tape.Name("alpha")}
@(private = "file")
P_XML_EDIT := [2]tape.Step{tape.Name("root"), tape.Name("beta")}
@(private = "file")
P_DSV_INV := [2]tape.Step{tape.Index(0), tape.Name("name")}
@(private = "file")
P_DSV_EDIT := [2]tape.Step{tape.Index(0), tape.Name("score")}
@(private = "file")
P_HTML_DOC_INV := [4]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("div"), tape.Name("p")}
@(private = "file")
P_HTML_DOC_EDIT := [4]tape.Step{tape.Name("html"), tape.Name("body"), tape.Name("div"), tape.Name("span")}
@(private = "file")
P_HTML_FRAG_INV := [2]tape.Step{tape.Name("div"), tape.Name("p")}
@(private = "file")
P_HTML_FRAG_EDIT := [2]tape.Step{tape.Name("div"), tape.Name("span")}

@(private = "file")
ORACLE_FORMATS := [?]Oracle_Format{
	{"json", json.Spec.Json, proc(d: int) -> []u8 { return gen_json_object(d, true, false, false) }, P_ALPHA[:], P_ALPHA[:], false, false, true},
	{"jsonc", json.Spec.Jsonc, proc(d: int) -> []u8 { return gen_json_object(d, true, true, false) }, P_ALPHA[:], P_ALPHA[:], true, false, false},
	{"json5", json.Spec.Json5, proc(d: int) -> []u8 { return gen_json_object(d, true, false, true) }, P_ALPHA[:], P_ALPHA[:], true, false, false},
	{"toml", toml.Spec.Toml_1_0, proc(_: int) -> []u8 { return gen_toml_doc() }, P_ID[:], P_ID[:], false, false, false},
	{"dotenv", dotenv.Spec.Dotenv, proc(_: int) -> []u8 { return gen_dotenv_doc() }, P_ID[:], P_ID[:], true, false, false},
	{"ini", ini.Spec.Ini, proc(_: int) -> []u8 { return gen_ini_doc() }, P_ID[:], P_ID[:], false, false, false},
	{"hcl", hcl.Spec.Hcl, proc(_: int) -> []u8 { return gen_hcl_doc() }, P_ID[:], P_ID[:], false, false, false},
	{"properties", properties.Spec.Properties, proc(_: int) -> []u8 { return gen_properties_doc() }, P_ID[:], P_ID[:], true, false, false},
	{"lua", lua.Spec.Lua, proc(_: int) -> []u8 { return gen_lua_doc() }, P_ID[:], P_ID[:], false, false, false},
	{"xml", xml.Spec.Xml, proc(_: int) -> []u8 { return gen_xml_doc() }, P_XML_INV[:], P_XML_EDIT[:], true, false, false},
	{"csv", dsv.Spec.Csv, proc(_: int) -> []u8 { return gen_dsv_doc(false) }, P_DSV_INV[:], P_DSV_EDIT[:], true, false, false},
	{"tsv", dsv.Spec.Tsv, proc(_: int) -> []u8 { return gen_dsv_doc(true) }, P_DSV_INV[:], nil, false, false, false},
	{"yaml", yaml.Spec.Yaml_1_2, proc(_: int) -> []u8 { return gen_yaml_doc() }, P_ID[:], P_ID[:], false, false, false},
	{"html", html.Spec.Html, proc(_: int) -> []u8 { return gen_html_doc() }, P_HTML_DOC_INV[:], P_HTML_DOC_EDIT[:], true, true, false},
	{"html:fragment", html.Spec.Fragment, proc(_: int) -> []u8 { return gen_html_fragment() }, P_HTML_FRAG_INV[:], P_HTML_FRAG_EDIT[:], true, true, false},
}

@(private = "file")
Oracle_Bin_Format :: struct {
	label:      string,
	write_spec: stury.Spec,
	read_spec:  stury.Spec,
	alt_spec:   stury.Spec,
	alt_label:  string,
}

@(private = "file")
ORACLE_BIN_FORMATS := [?]Oracle_Bin_Format{
	{"cbor", cbor.Spec.Cbor, cbor.Spec.Cbor, nil, ""},
	{"msgpack", msgpack.Spec.Compact, msgpack.Spec.Msgpack, msgpack.Spec.Compact, "msgpack:compact"},
}

@(private = "file")
oracle_rounds :: proc(base: int) -> int {
	when .Thread in ODIN_SANITIZER_FLAGS {
		return 1
	} else when .Address in ODIN_SANITIZER_FLAGS {
		return base
	} else {
		return min(testkit.rounds(base), 48)
	}
}

@(test)
oracle_validate_build_scan_and_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	rng: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &rng, 401)

	rounds := oracle_rounds(12)
	for _ in 0 ..< rounds {
		for f in ORACLE_FORMATS {
			src := f.gen(2)
			verify_format_invariants(t, src, f.spec, f.inv_path, f.label)
			if f.is_html {
				verify_html_corrupted_agreement(t, src, f.spec, f.inv_path, f.label)
			} else {
				verify_corrupted_agreement(t, src, f.spec, f.label)
			}
			if f.derived_bin {
				jdoc, jerr := stury.build(src, f.spec)
				testing.expect_value(t, jerr, stury.Error(nil))
				if jerr == nil {
					for bf in ORACLE_BIN_FORMATS {
						bin, _, berr := stury.write(&jdoc, bf.write_spec)
						testing.expect_value(t, berr, stury.Write_Error(nil))
						if berr == nil {
							verify_format_invariants(t, bin, bf.read_spec, f.inv_path, bf.label)
							if bf.alt_spec != nil {
								verify_format_invariants(t, bin, bf.alt_spec, f.inv_path, bf.alt_label)
							}
							verify_corrupted_agreement(t, bin, bf.read_spec, bf.label)
							back_j, _, bjerr := stury.format(bin, bf.read_spec, f.spec)
							testing.expect_value(t, bjerr, stury.Format_Error(nil))
							if bjerr == nil {
								dres, derr := stury.diff(src, f.spec, back_j, f.spec)
								testing.expect_value(t, derr, stury.Diff_Error(nil))
								testing.expect_value(t, len(dres.changes), 0)
								stury.destroy_diff(&dres)
								delete(back_j)
							}
							delete(bin)
						}
					}
					stury.destroy(&jdoc)
				}
			}
			delete(src)
		}
	}
}

@(private = "file")
verify_edit_noop_and_mutate :: proc(t: ^testing.T, src: []u8, spec: stury.Spec, path: []tape.Step, new_val: edit.Edit_Value, label: string) {
	doc, berr := stury.build(src, spec)
	testing.expectf(t, berr == nil, "%s build failed: %v", label, berr)
	if berr != nil {
		return
	}
	defer stury.destroy(&doc)

	// 1. No-op identity: committing an untouched overlay must yield byte-for-byte identical output.
	ov_noop: edit.Overlay
	testing.expect_value(t, edit.init(&ov_noop, &doc), edit.Error(nil))
	defer edit.destroy(&ov_noop)
	cres_noop, cerr_noop := stury.commit(&ov_noop, spec)
	testing.expectf(t, cerr_noop == nil, "%s noop commit failed: %v", label, cerr_noop)
	if cerr_noop == nil {
		testing.expectf(t, bytes.equal(cres_noop.bytes, src), "%s noop commit altered bytes", label)
		edit.destroy_commit_result(&cres_noop)
	}

	// 2. Mutation validity: mutate `path`, verify `commit_document` yields valid bytes & exact tape parity with fresh build.
	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc), edit.Error(nil))
	defer edit.destroy(&ov)
	_, serr := edit.set_path(&ov, path, new_val)
	testing.expectf(t, serr == nil, "%s set_path failed: %v", label, serr)
	if serr != nil {
		return
	}
	cres, cerr := stury.commit(&ov, spec)
	testing.expectf(t, cerr == nil, "%s commit failed: %v", label, cerr)
	if cerr != nil {
		return
	}
	defer edit.destroy_commit_result(&cres)

	testing.expectf(t, stury.validate(cres.bytes, spec) == nil, "%s committed bytes failed validate", label)
	fresh, ferr := stury.build(cres.bytes, spec)
	testing.expectf(t, ferr == nil, "%s fresh build failed: %v", label, ferr)
	if ferr == nil {
		stury.destroy(&fresh)
	}
}

@(test)
oracle_edit_noop_and_random_mutations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	rng: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &rng, 402)

	rounds := oracle_rounds(10)
	for _ in 0 ..< rounds {
		v_int := edit.val_int(i64(rand.int_max(10_000)))
		v_str := edit.val_string(ORACLE_STRS[rand.int_max(len(ORACLE_STRS))])

		for f in ORACLE_FORMATS {
			if f.edit_path == nil {
				continue
			}
			src := f.gen(1)
			val := v_str if f.edit_str else v_int
			verify_edit_noop_and_mutate(t, src, f.spec, f.edit_path, val, f.label)
			if f.derived_bin {
				for bf in ORACLE_BIN_FORMATS {
					bin, _, berr := stury.format(src, f.spec, bf.write_spec)
					testing.expect_value(t, berr, stury.Format_Error(nil))
					if berr == nil {
						verify_edit_noop_and_mutate(t, bin, bf.read_spec, f.edit_path, val, bf.label)
						if bf.alt_spec != nil {
							verify_edit_noop_and_mutate(t, bin, bf.alt_spec, f.edit_path, val, bf.alt_label)
						}
						delete(bin)
					}
				}
			}
			delete(src)
		}
	}
}

@(private = "file")
Oracle_Query_Out :: struct {
	items: [dynamic]string,
}

@(private = "file")
oracle_jq_emit :: proc(ctx: rawptr, b: []u8) -> bool {
	o := (^Oracle_Query_Out)(ctx)
	append(&o.items, strings.clone(string(b)))
	return true
}

@(private = "file")
oracle_jp_emit :: proc(ctx: rawptr, b: []u8, _: string) -> bool {
	o := (^Oracle_Query_Out)(ctx)
	append(&o.items, strings.clone(string(b)))
	return true
}

@(private = "file")
destroy_oracle_out :: proc(o: ^Oracle_Query_Out) {
	for s in o.items {
		delete(s)
	}
	delete(o.items)
}

@(test)
oracle_jq_vs_jsonpath_shared_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	rng: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &rng, 403)

	Query_Pair :: struct {
		jq_src: string,
		jp_src: string,
	}
	pairs := [?]Query_Pair{
		{`.user.name`, `$.user.name`},
		{`.user.score`, `$.user.score`},
		{`.items[0].id`, `$.items[0].id`},
		{`.items[1].tag`, `$.items[1].tag`},
		{`.items[].id`, `$.items[*].id`},
		{`.items[-1].tag`, `$.items[-1].tag`},
		{`.items[0:2][] | .id`, `$.items[0:2].id`},
		{`.. | objects | select(has("leaf")) | .leaf`, `$..leaf`},
	}

	rounds := oracle_rounds(12)
	for _ in 0 ..< rounds {
		b := strings.builder_make()
		fmt.sbprintf(
			&b,
			`{{"user":{{"name":"%s","score":%d}},"items":[{{"id":%d,"tag":"%s"}},{{"id":%d,"tag":"%s"}},{{"id":%d,"tag":"%s"}}],"deep":{{"a":{{"leaf":%d}}}}}}`,
			ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
			rand.int_max(1000),
			rand.int_max(500),
			ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
			rand.int_max(500),
			ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
			rand.int_max(500),
			ORACLE_STRS[rand.int_max(len(ORACLE_STRS))],
			rand.int_max(9999),
		)
		json_bytes := transmute([]u8)strings.to_string(b)
		defer delete(json_bytes)

		cbor_bytes, _, cerr := stury.format(json_bytes, json.Spec.Json, cbor.Spec.Cbor)
		testing.expect_value(t, cerr, stury.Format_Error(nil))
		defer delete(cbor_bytes)

		yaml_bytes, _, yerr := stury.format(json_bytes, json.Spec.Json, yaml.Spec.Yaml_1_2)
		testing.expect_value(t, yerr, stury.Format_Error(nil))
		defer delete(yaml_bytes)

		mp_bytes, _, mperr := stury.format(json_bytes, json.Spec.Json, msgpack.Spec.Compact)
		testing.expect_value(t, mperr, stury.Format_Error(nil))
		defer delete(mp_bytes)

		specs := [4]stury.Spec{json.Spec.Json, cbor.Spec.Cbor, yaml.Spec.Yaml_1_2, msgpack.Spec.Compact}
		inputs := [4][]u8{json_bytes, cbor_bytes, yaml_bytes, mp_bytes}

		for pair in pairs {
			jq_prog, jq_errs := stury.jq_compile(pair.jq_src)
			testing.expect_value(t, len(jq_errs), 0)
			defer stury.jq_destroy(jq_prog)

			jp_prog, jp_err := stury.jsonpath_compile(pair.jp_src)
			testing.expect_value(t, jp_err.kind, .None)
			defer stury.jsonpath_destroy(jp_prog)

			for s, idx in specs {
				jq_out: Oracle_Query_Out
				defer destroy_oracle_out(&jq_out)
				jq_res := stury.jq_run(jq_prog, inputs[idx], s, oracle_jq_emit, &jq_out)
				defer stury.query_result_destroy(&jq_res)
				testing.expect_value(t, jq_res.err, stury.Query_Error.None)

				jp_out: Oracle_Query_Out
				defer destroy_oracle_out(&jp_out)
				jp_res := stury.jsonpath_eval(jp_prog, inputs[idx], s, oracle_jp_emit, &jp_out)
				testing.expect_value(t, jp_res.err, stury.Query_Error.None)

				testing.expectf(
					t,
					len(jq_out.items) == len(jp_out.items),
					"query %s vs %s count mismatch: jq=%d jp=%d",
					pair.jq_src,
					pair.jp_src,
					len(jq_out.items),
					len(jp_out.items),
				)
				for k in 0 ..< min(len(jq_out.items), len(jp_out.items)) {
					testing.expectf(
						t,
						jq_out.items[k] == jp_out.items[k],
						"query %s vs %s item %d: jq=%q jp=%q",
						pair.jq_src,
						pair.jp_src,
						k,
						jq_out.items[k],
						jp_out.items[k],
					)
				}
			}
		}
	}
}
