package xsd_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:lib/schema/xsd"
import "stury:testkit/mock"
import "stury:formats/xml"

Compiled :: struct {
	description: rules.Description,
	plan:        check.Plan,
	meta:        xsd.Schema_Meta,
	allocator:   runtime.Allocator,
}

@(private = "file")
finish_compiled :: proc(d: rules.Description, meta: xsd.Schema_Meta, allocator: runtime.Allocator) -> (^Compiled, xsd.Error) {
	d := d
	meta := meta
	plan, cerr := check.compile(&d, allocator)
	if cerr.kind != .None {
		rules.description_destroy(&d)
		xsd.schema_meta_destroy(&meta)
		return nil, {kind = .No_Memory if cerr.kind == .No_Memory else .Bad_Check, message = "check.compile failed"}
	}
	c, aerr := new(Compiled, allocator)
	if aerr != nil {
		check.plan_destroy(&plan)
		rules.description_destroy(&d)
		xsd.schema_meta_destroy(&meta)
		return nil, {kind = .No_Memory, message = "out of memory"}
	}
	c^ = {description = d, plan = plan, meta = meta, allocator = allocator}
	return c, {}
}

compile_xsd :: proc(src: []u8, opts := xsd.Compile_Options{}, allocator := context.allocator) -> (^Compiled, xsd.Error) {
	doc, berr := xml.build(src, .Xml, {dups = .Group}, allocator)
	if berr != nil {
		#partial switch _ in berr {
		case runtime.Allocator_Error: return nil, {kind = .No_Memory, message = "out of memory"}
		case tape.Exceeded:           return nil, {kind = .Budget_Exceeded, message = "budget exceeded"}
		}
		return nil, {kind = .Syntax, message = "malformed XML"}
	}
	defer tape.destroy_document(&doc)
	meta: xsd.Schema_Meta
	d, err := xsd.compile_xsd(&doc, opts, allocator, &meta)
	if err.kind != .None { return nil, err }
	return finish_compiled(d, meta, allocator)
}

compile_dtd :: proc(src: []u8, opts := xsd.Compile_Options{}, allocator := context.allocator) -> (^Compiled, xsd.Error) {
	meta: xsd.Schema_Meta
	d, err := xsd.compile_dtd(src, opts, allocator, &meta)
	if err.kind != .None { return nil, err }
	return finish_compiled(d, meta, allocator)
}

destroy :: proc(c: ^Compiled) {
	if c == nil { return }
	check.plan_destroy(&c.plan)
	rules.description_destroy(&c.description)
	xsd.schema_meta_destroy(&c.meta)
	free(c, c.allocator)
}

must_compile_xsd :: proc(t: ^testing.T, src: string, opts := xsd.Compile_Options{}, loc := #caller_location) -> ^Compiled {
	c, err := compile_xsd(transmute([]u8)src, opts)
	if err.kind != .None {
		msg := fmt.tprintf("compile_xsd failed: %v at %d:%d: %q (name %q)", err.kind, err.line, err.col, err.message, err.name)
		xsd.error_destroy(&err)
		testing.fail_now(t, msg, loc)
	}
	return c
}

must_compile_dtd :: proc(t: ^testing.T, src: string, opts := xsd.Compile_Options{}, loc := #caller_location) -> ^Compiled {
	c, err := compile_dtd(transmute([]u8)src, opts)
	if err.kind != .None {
		msg := fmt.tprintf("compile_dtd failed: %v at %d:%d: %q (name %q)", err.kind, err.line, err.col, err.message, err.name)
		xsd.error_destroy(&err)
		testing.fail_now(t, msg, loc)
	}
	return c
}

xsd_compile_error :: proc(t: ^testing.T, src: string, opts := xsd.Compile_Options{}, loc := #caller_location) -> xsd.Error {
	c, err := compile_xsd(transmute([]u8)src, opts)
	if c != nil {
		destroy(c)
		testing.expectf(t, false, "expected XSD compile error, but succeeded", loc = loc)
	}
	return err
}

dtd_compile_error :: proc(t: ^testing.T, src: string, opts := xsd.Compile_Options{}, loc := #caller_location) -> xsd.Error {
	c, err := compile_dtd(transmute([]u8)src, opts)
	if c != nil {
		destroy(c)
		testing.expectf(t, false, "expected DTD compile error, but succeeded", loc = loc)
	}
	return err
}

expect_json :: proc(t: ^testing.T, c: ^Compiled, text: string, want: bool, loc := #caller_location) {
	r := mock.check_text(text, &c.plan)
	testing.expectf(t, r.valid == want, "json stream %s: valid=%v (%v), want %v", text, r.valid, r.err.kind, want, loc = loc)
	check.result_destroy(&r)

	doc, berr := mock.build_text(text)
	if !testing.expectf(t, berr == nil, "mock build %s: %v", text, berr, loc = loc) { return }
	defer tape.destroy(&doc)
	rd := check.check_document(&doc, &c.plan)
	defer check.result_destroy(&rd)
	testing.expectf(t, rd.valid == want, "json doc %s: valid=%v (%v), want %v", text, rd.valid, rd.err.kind, want, loc = loc)
}

expect_xml :: proc(t: ^testing.T, c: ^Compiled, text: string, want: bool, infer := false, arrays_schema := false, loc := #caller_location) {
	src := transmute([]u8)text
	if !arrays_schema {
		xopts := tape.Xml_Options{infer = infer}
		rs := xml.check(src, &c.plan, xml_opts = xopts)
		testing.expectf(t, rs.valid == want, "xml stream %s: valid=%v (%v), want %v", text, rs.valid, rs.err.kind, want, loc = loc)
		check.result_destroy(&rs)
	}
	opts := tape.Options{}
	if infer { opts.format = tape.Xml_Options{infer = true} }
	doc, berr := xml.build(src, .Xml, opts)
	if !testing.expectf(t, berr == nil, "xml build %s: %v", text, berr, loc = loc) { return }
	defer tape.destroy_document(&doc)
	check_dups := tape.Duplicates.Default
	if arrays_schema {
		nerr := engine.apply_xml_arrays(&doc, .Schema, &c.description)
		if !testing.expectf(t, nerr == nil, "apply_xml_arrays %s: %v", text, nerr, loc = loc) { return }
		check_dups = .All
	}
	rd := check.check_document(&doc, &c.plan, {dups = check_dups})
	defer check.result_destroy(&rd)
	testing.expectf(t, rd.valid == want, "xml doc %s: valid=%v (%v), want %v", text, rd.valid, rd.err.kind, want, loc = loc)
}

xml_normalized_json :: proc(t: ^testing.T, c: ^Compiled, text: string, infer := false, loc := #caller_location) -> string {
	opts := tape.Options{}
	if infer { opts.format = tape.Xml_Options{infer = true} }
	doc, berr := xml.build(transmute([]u8)text, .Xml, opts)
	if !testing.expectf(t, berr == nil, "xml build: %v", berr, loc = loc) { return "" }
	defer tape.destroy_document(&doc)
	nerr := engine.apply_xml_arrays(&doc, .Schema, &c.description)
	if !testing.expectf(t, nerr == nil, "apply_xml_arrays: %v", nerr, loc = loc) { return "" }
	out, _, werr := json.write(&doc, .Json)
	if !testing.expectf(t, werr == nil, "json.write: %v", werr, loc = loc) { return "" }
	return string(out)
}

expect_pattern :: proc(t: ^testing.T, pat: string, ok_vals, bad_vals: []string, loc := #caller_location) {
	src := strings.concatenate({
		`<?xml version="1.0"?><xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="v"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="`,
		pat,
		`"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`,
	})
	defer delete(src)
	c := must_compile_xsd(t, src, loc = loc)
	defer destroy(c)
	for v in ok_vals { expect_json(t, c, v, true, loc = loc) }
	for v in bad_vals { expect_json(t, c, v, false, loc = loc) }
}

expect_pattern_error :: proc(t: ^testing.T, pat: string, want: xsd.Error_Kind, loc := #caller_location) {
	src := strings.concatenate({
		`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="v"><xs:simpleType><xs:restriction base="xs:string"><xs:pattern value="`,
		pat,
		`"/></xs:restriction></xs:simpleType></xs:element></xs:schema>`,
	})
	defer delete(src)
	e := xsd_compile_error(t, src, loc = loc)
	testing.expectf(t, e.kind == want, "pattern %q: got %v, want %v", pat, e.kind, want, loc = loc)
	xsd.error_destroy(&e)
}

wrap_xsd :: proc(body: string, schema_attrs := "") -> string {
	if schema_attrs != "" {
		return strings.concatenate({`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema" `, schema_attrs, `>`, body, `</xs:schema>`})
	}
	return strings.concatenate({`<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">`, body, `</xs:schema>`})
}

wrap_xsd_root :: proc(body: string, root := "r", schema_attrs := "", elem_attrs := "", ct_attrs := "") -> string {
	sb := strings.builder_make()
	strings.write_string(&sb, `<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"`)
	if schema_attrs != "" { strings.write_byte(&sb, ' '); strings.write_string(&sb, schema_attrs) }
	strings.write_string(&sb, `><xs:element name="`)
	strings.write_string(&sb, root)
	strings.write_byte(&sb, '"')
	if elem_attrs != "" { strings.write_byte(&sb, ' '); strings.write_string(&sb, elem_attrs) }
	strings.write_string(&sb, `><xs:complexType`)
	if ct_attrs != "" { strings.write_byte(&sb, ' '); strings.write_string(&sb, ct_attrs) }
	strings.write_byte(&sb, '>')
	strings.write_string(&sb, body)
	strings.write_string(&sb, `</xs:complexType></xs:element></xs:schema>`)
	return strings.to_string(sb)
}

expect_json_batch :: proc(t: ^testing.T, c: ^Compiled, ok_vals, bad_vals: []string, loc := #caller_location) {
	for v in ok_vals { expect_json(t, c, v, true, loc = loc) }
	for v in bad_vals { expect_json(t, c, v, false, loc = loc) }
}

expect_xml_batch :: proc(t: ^testing.T, c: ^Compiled, ok_vals, bad_vals: []string, infer := false, arrays_schema := false, loc := #caller_location) {
	for v in ok_vals { expect_xml(t, c, v, true, infer = infer, arrays_schema = arrays_schema, loc = loc) }
	for v in bad_vals { expect_xml(t, c, v, false, infer = infer, arrays_schema = arrays_schema, loc = loc) }
}

Xsd_Case :: struct {
	schema:        string,
	body:          string,
	root:          string,
	schema_attrs:  string,
	elem_attrs:    string,
	ct_attrs:      string,
	opts:          xsd.Compile_Options,
	ok_json:       []string,
	bad_json:      []string,
	ok_xml:        []string,
	bad_xml:       []string,
	infer:         bool,
	arrays_schema: bool,
}

expect_xsd_cases :: proc(t: ^testing.T, cases: []Xsd_Case, loc := #caller_location) {
	for tc in cases {
		owned := false
		src := tc.schema
		if src == "" {
			if tc.root != "" {
				src = wrap_xsd_root(tc.body, tc.root, tc.schema_attrs, tc.elem_attrs, tc.ct_attrs)
			} else {
				src = wrap_xsd(tc.body, tc.schema_attrs)
			}
			owned = true
		}
		defer if owned { delete(src) }
		c := must_compile_xsd(t, src, tc.opts, loc = loc)
		defer destroy(c)
		expect_json_batch(t, c, tc.ok_json, tc.bad_json, loc = loc)
		expect_xml_batch(t, c, tc.ok_xml, tc.bad_xml, tc.infer, tc.arrays_schema, loc = loc)
	}
}

Dtd_Case :: struct {
	dtd:           string,
	opts:          xsd.Compile_Options,
	ok_json:       []string,
	bad_json:      []string,
	ok_xml:        []string,
	bad_xml:       []string,
	infer:         bool,
	arrays_schema: bool,
}

expect_dtd_cases :: proc(t: ^testing.T, cases: []Dtd_Case, loc := #caller_location) {
	for tc in cases {
		c := must_compile_dtd(t, tc.dtd, tc.opts, loc = loc)
		defer destroy(c)
		expect_json_batch(t, c, tc.ok_json, tc.bad_json, loc = loc)
		expect_xml_batch(t, c, tc.ok_xml, tc.bad_xml, tc.infer, tc.arrays_schema, loc = loc)
	}
}

Compile_Err_Case :: struct {
	src:      string,
	body:     string,
	opts:     xsd.Compile_Options,
	want:     xsd.Error_Kind,
	want_line: u32,
	want_name: string,
}

expect_xsd_errors :: proc(t: ^testing.T, cases: []Compile_Err_Case, loc := #caller_location) {
	for tc in cases {
		owned := tc.src == ""
		src := wrap_xsd(tc.body) if owned else tc.src
		defer if owned { delete(src) }
		e := xsd_compile_error(t, src, tc.opts, loc = loc)
		defer xsd.error_destroy(&e)
		testing.expectf(t, e.kind == tc.want, "expected %v for %s, got %v (%q)", tc.want, src, e.kind, e.message, loc = loc)
		if tc.want_line != 0 { testing.expect_value(t, e.line, tc.want_line, loc = loc) }
		if tc.want_name != "" { testing.expect_value(t, e.name, tc.want_name, loc = loc) }
	}
}

expect_dtd_errors :: proc(t: ^testing.T, cases: []Compile_Err_Case, loc := #caller_location) {
	for tc in cases {
		e := dtd_compile_error(t, tc.src, tc.opts, loc = loc)
		defer xsd.error_destroy(&e)
		testing.expectf(t, e.kind == tc.want, "expected %v for %s, got %v (%q)", tc.want, tc.src, e.kind, e.message, loc = loc)
		if tc.want_name != "" { testing.expect_value(t, e.name, tc.want_name, loc = loc) }
	}
}
