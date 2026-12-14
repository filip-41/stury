package yaml_tests

import "core:testing"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:testkit"

// A program that reads, checks, marshals, writes, and edits YAML imports `yaml` alone.
@(test)
yaml_alone_serves_a_program :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("name: stury\ntags:\n  - a\n  - b\nsize: 12\n")
	testing.expect_value(t, yaml.validate(src), nil)

	doc, err := yaml.build(src)
	defer yaml.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := yaml.Reader{&doc, nil}
	at, p := yaml.member(r, yaml.ROOT, "name")
	buf: [16]u8
	name, ok := yaml.node_text(&doc, at, buf[:])
	testing.expect(t, p == .Found && ok && name == "stury")

	tags, _ := yaml.member(r, yaml.ROOT, "tags")
	n, _, _ := yaml.length(r, tags, context.allocator)
	testing.expect_value(t, n, 2)

	path := []yaml.Step{yaml.Name("size")}
	a, ferr := yaml.find(src, path)
	size, is_number := yaml.node_number(yaml.as(.Yaml_1_2), src, yaml.answer_node(a))
	testing.expect(t, ferr == nil && a.outcome == .Found && is_number && size == yaml.Number{12, .Int})

	d, derr := yaml.demand_of({{yaml.Name("tags"), yaml.Index(-1)}})
	defer yaml.destroy(&d)
	s, serr := yaml.scan(src, &d)
	defer yaml.destroy(&s)
	last, lp, has := yaml.answer({&s, nil}, 0, 0)
	text, _ := yaml.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && text == "b")

	written, dropped, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2})
	defer delete(written)
	testing.expect(t, werr == nil && dropped == {} && yaml.validate(written) == nil)

	bad := transmute([]u8)string("a: 1\na: [2\n")
	_, berr := yaml.build(bad)
	fault, faulted := berr.(yaml.Fault)
	testing.expect(t, faulted && fault.kind == .Truncated)
	msg: [96]u8
	testing.expect(t, len(yaml.error_message(msg[:], berr, bad)) > 0)

	_, refused := yaml.validate(src, .Yaml_1_2, {tolerate = {.Invalid_Utf8}}).(yaml.Bad_Option)
	testing.expect(t, refused)
	_, bad_fmt := yaml.validate(src, .Yaml_1_2, {format = tape.Dsv_Options{}}).(yaml.Bad_Option)
	testing.expect(t, bad_fmt)
	testing.expect(t, yaml.as(.Yaml_1_2) != nil && yaml.as(.Yaml_Merge) != nil && yaml.as(yaml.Spec(99)) == nil)
	testing.expect(t, yaml.reads(.Yaml_1_2) != nil && yaml.reads(.Yaml_Merge) != nil && yaml.reads(yaml.Spec(99)) == nil)
}
