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
	defer tape.destroy(&doc)
	testing.expect_value(t, err, nil)

	r := tape.Reader{&doc, nil}
	at, p := tape.member(r, tape.ROOT, "name")
	buf: [16]u8
	name, ok := tape.node_text(&doc, at, buf[:])
	testing.expect(t, p == .Found && ok && name == "stury")

	tags, _ := tape.member(r, tape.ROOT, "tags")
	n, _, _ := tape.length(r, tags, context.allocator)
	testing.expect_value(t, n, 2)

	d, derr := tape.demand_of({{tape.Name("tags"), tape.Index(-1)}})
	defer tape.destroy(&d)
	s, serr := yaml.scan(src, &d)
	defer tape.destroy(&s)
	last, lp, has := tape.answer({&s, nil}, 0, 0)
	text, _ := tape.node_text(&s, last, buf[:])
	testing.expect(t, derr == nil && serr == nil && has && lp == .Found && text == "b")

	written, dropped, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2})
	defer delete(written)
	testing.expect(t, werr == nil && dropped == {} && yaml.validate(written) == nil)

	bad := transmute([]u8)string("a: 1\na: [2\n")
	_, berr := yaml.build(bad)
	fault, faulted := berr.(tape.Fault)
	testing.expect(t, faulted && fault.kind == .Truncated)
	msg: [96]u8
	testing.expect(t, len(yaml.error_message(msg[:], berr, bad)) > 0)

	_, refused := yaml.validate(src, .Yaml_1_2, {tolerate = {.Invalid_Utf8}}).(tape.Bad_Option)
	testing.expect(t, refused)
	_, bad_fmt := yaml.validate(src, .Yaml_1_2, {format = tape.Dsv_Options{}}).(tape.Bad_Option)
	testing.expect(t, bad_fmt)
	testing.expect(t, yaml.as(.Yaml_1_2) != nil && yaml.as(.Yaml_Merge) != nil && yaml.as(yaml.Spec(99)) == nil)
	testing.expect(t, yaml.reads(.Yaml_1_2) != nil && yaml.reads(.Yaml_Merge) != nil && yaml.reads(yaml.Spec(99)) == nil)
	bad_spec := yaml.Spec(99)
	testing.expect_value(t, yaml.validate(src, bad_spec), tape.Error(tape.Bad_Option{"spec"}))
	_, s_berr := yaml.build(src, bad_spec)
	testing.expect_value(t, s_berr, tape.Error(tape.Bad_Option{"spec"}))
	_, s_serr := yaml.scan(src, &d, bad_spec)
	testing.expect_value(t, s_serr, tape.Error(tape.Bad_Option{"spec"}))
	rec := yaml.records_open(src, .Concatenated, bad_spec)
	defer tape.destroy(&rec)
	testing.expect_value(t, rec.err, tape.Error(tape.Bad_Option{"spec"}))
}
