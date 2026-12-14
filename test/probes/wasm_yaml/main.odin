package wasm_yaml_probe

import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Sample :: struct {
	name: string `yaml:"name"`,
	n:    int    `yaml:"n"`,
	flag: bool   `yaml:"flag"`,
	vals: []int  `yaml:"vals"`,
}

// Freestanding WebAssembly runtime probe exercising `yaml` across `.Yaml_1_2` and `.Yaml_Merge`
// under both `tail-call` and `tail-call,simd128`. Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(yaml.validate, {
		{src = wu.bytes("name: stury\nn: 42\nflag: true\nvals:\n  - 1\n  - 2\n  - 3\n"), spec = .Yaml_1_2, ok = true},
		{src = wu.bytes("base: &b\n  k: 1\nchild:\n  <<: *b\n  m: 2\n"), spec = .Yaml_Merge, ok = true},
		{src = wu.bytes("a:\n\tb: 1\n"), spec = .Yaml_1_2},
		{src = wu.bytes("vals: [1, 2\n"), spec = .Yaml_1_2},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	src_find := wu.bytes("items:\n  - name: a\n    vals: [10, 20, 30]\n  - name: b\n    vals: [40, 50]\n")
	path := [?]tape.Step{tape.Name("items"), tape.Index(0), tape.Name("vals"), tape.Index(1)}
	if rc := wu.check_find(yaml.find, {
		{src = src_find, path = path[:], spec = .Yaml_1_2, want_str = "20"},
		{src = src_find, path = path[:], spec = .Yaml_1_2, read = {stop_early = true}, opts = {dups = .First}, want_str = "20"},
		{src = src_find, path = {tape.Name("absent")}, spec = .Yaml_1_2, want = .Missing},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(yaml.scan, wu.bytes("skip:\n  deep: [1, 2, 3]\nvals:\n  - 10\n  - 20\n  - 30\n"), .Yaml_1_2, {tape.Name("vals"), tape.Index(2)}, 40, want_int = 30); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	src_w := wu.bytes("# keep\n\na: 1\ntbl:\n  b:\n    - true\n    - hi\n")
	if rc := wu.check_write(yaml.build, yaml.write, src_w, .Yaml_1_2, .Yaml_1_2, 60, needles = {"# keep", "a: 1"}, wopts = {indent = 2}); rc != 0 { return rc }
	if rc := wu.check_write(yaml.build, yaml.write, src_w, .Yaml_1_2, .Yaml_1_2, 61, needles = {"{a: 1"}, no_drop = false); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		yaml.build, yaml.commit_document,
		wu.bytes("# keep\nname: 'lit'\nserver:\n  port: 8080\n"), .Yaml_1_2, .Yaml_1_2,
		{{path = {tape.Name("server"), tape.Name("port")}, val = edit.val_int(9090)}},
		{want_contains = {"# keep", "port: 9090"}, check_path = {tape.Name("server"), tape.Name("port")}, want_int = 9090},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(yaml.records_open, yaml.records_validate, wu.bytes("---\nid: 1\n---\nid: 2\n---\nid: 3\n"), .Concatenated, .Yaml_1_2, 3, 95)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := yaml.build(wu.bytes("# head\n\nname: 'stury'\nn: 0x2A\nlit: |2\n  hello\nflow: [1, 2]\n"), .Yaml_1_2)
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	n_idx, pres := tape.member(r, tape.ROOT, "n")
	if pres != .Found { return 21 }
	if !wu.node_int_eq(&doc, n_idx, 42) || yaml.style(&doc, n_idx) != .Hex { return 22 }
	name_idx, npres := tape.member(r, tape.ROOT, "name")
	if npres != .Found || yaml.style(&doc, name_idx) != .Single { return 23 }
	if !wu.node_text_eq(&doc, name_idx, "stury") { return 24 }
	lit_idx, lpres := tape.member(r, tape.ROOT, "lit")
	if lpres != .Found || yaml.style(&doc, lit_idx) != .Literal { return 25 }
	if !wu.node_text_eq(&doc, lit_idx, "hello\n") { return 26 }
	flow_idx, fpres := tape.member(r, tape.ROOT, "flow")
	if fpres != .Found || yaml.style(&doc, flow_idx) != .Flow { return 27 }
	if .Styles not_in doc.flags || .Style not_in doc.present || len(doc.facts) == 0 { return 28 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	s: Sample
	if yaml.unmarshal(wu.bytes("name: stury\nn: 42\nflag: true\nvals: [1, 2, 3]\n"), &s, .Yaml_1_2) != nil { return 50 }
	if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 { return 51 }

	vals := [3]int{7, 8, 9}
	m := Sample{name = "wasm", n = 99, flag = true, vals = vals[:]}
	out, err := yaml.marshal(&m, .Yaml_1_2, {indent = 2})
	if err != nil { return 70 }
	back: Sample
	if yaml.unmarshal(out, &back, .Yaml_1_2) != nil { return 71 }
	if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 { return 72 }
	return 0
}
