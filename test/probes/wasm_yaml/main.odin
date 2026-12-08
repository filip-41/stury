package wasm_yaml_probe

import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"
import "stury:formats/yaml"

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
	return wu.run_checks(
		check_validate,
		check_build,
		check_find,
		check_scan,
		check_unmarshal,
		check_write,
		check_marshal,
		check_edit,
		check_records,
	)
}

@(private = "file")
check_validate :: proc() -> i32 {
	src := wu.bytes("name: stury\nn: 42\nflag: true\nvals:\n  - 1\n  - 2\n  - 3\n")
	merge := wu.bytes("base: &b\n  k: 1\nchild:\n  <<: *b\n  m: 2\n")
	bad_tab := wu.bytes("a:\n\tb: 1\n")
	bad_open := wu.bytes("vals: [1, 2\n")

	if yaml.validate(src, .Yaml_1_2) != nil {
		return 10
	}
	if yaml.validate(merge, .Yaml_Merge) != nil {
		return 11
	}
	if yaml.validate(bad_tab, .Yaml_1_2) == nil {
		return 12
	}
	if yaml.validate(bad_open, .Yaml_1_2) == nil {
		return 13
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := wu.bytes("# head\n\nname: 'stury'\nn: 0x2A\nlit: |2\n  hello\nflow: [1, 2]\n")
	doc, err := yaml.build(src, .Yaml_1_2)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	n_idx, pres := tape.member(r, tape.ROOT, "n")
	if pres != .Found {
		return 21
	}
	if !wu.node_int_eq(&doc, n_idx, 42) || yaml.style(&doc, n_idx) != .Hex {
		return 22
	}

	name_idx, npres := tape.member(r, tape.ROOT, "name")
	if npres != .Found || yaml.style(&doc, name_idx) != .Single {
		return 23
	}
	if !wu.node_text_eq(&doc, name_idx, "stury") {
		return 24
	}

	lit_idx, lpres := tape.member(r, tape.ROOT, "lit")
	if lpres != .Found || yaml.style(&doc, lit_idx) != .Literal {
		return 25
	}
	if !wu.node_text_eq(&doc, lit_idx, "hello\n") {
		return 26
	}

	flow_idx, fpres := tape.member(r, tape.ROOT, "flow")
	if fpres != .Found || yaml.style(&doc, flow_idx) != .Flow {
		return 27
	}
	if .Styles not_in doc.flags || .Style not_in doc.present || len(doc.facts) == 0 {
		return 28
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := wu.bytes("items:\n  - name: a\n    vals: [10, 20, 30]\n  - name: b\n    vals: [40, 50]\n")
	path := [?]tape.Step{tape.Name("items"), tape.Index(0), tape.Name("vals"), tape.Index(1)}
	missing := [?]tape.Step{tape.Name("absent")}

	a1, e1 := yaml.find(src, path[:], .Yaml_1_2)
	if e1 != nil || !wu.span_eq(src, a1, "20") {
		return 30
	}
	a2, e2 := yaml.find(src, path[:], .Yaml_1_2, {stop_early = true}, {dups = .First})
	if e2 != nil || !wu.span_eq(src, a2, "20") {
		return 31
	}
	am, em := yaml.find(src, missing[:], .Yaml_1_2)
	if em != nil || am.outcome != .Missing {
		return 32
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	demand, derr := wu.demand_for(tape.Name("vals"), tape.Index(2))
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := wu.bytes("skip:\n  deep: [1, 2, 3]\nvals:\n  - 10\n  - 20\n  - 30\n")
	doc, err := yaml.scan(src, &demand, .Yaml_1_2)
	if err != nil {
		return 41
	}
	defer tape.destroy(&doc)

	if !wu.answer_int_eq(&doc, 0, 0, 30) {
		return 42
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := wu.bytes("name: stury\nn: 42\nflag: true\nvals: [1, 2, 3]\n")
	s: Sample
	if yaml.unmarshal(src, &s, .Yaml_1_2) != nil {
		return 50
	}
	if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := wu.bytes("# keep\n\na: 1\ntbl:\n  b:\n    - true\n    - hi\n")
	doc, err := yaml.build(src, .Yaml_1_2)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2})
	if werr != nil || dropped != {} || !wu.contains(out, "# keep") || !wu.contains(out, "a: 1") {
		return 61
	}

	flow_out, _, ferr := yaml.write(&doc, .Yaml_1_2)
	if ferr != nil || !wu.contains(flow_out, "{a: 1") {
		return 62
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	vals := [3]int{7, 8, 9}
	s := Sample{
		name = "wasm",
		n    = 99,
		flag = true,
		vals = vals[:],
	}
	out, err := yaml.marshal(&s, .Yaml_1_2, {indent = 2})
	if err != nil {
		return 70
	}
	back: Sample
	if yaml.unmarshal(out, &back, .Yaml_1_2) != nil {
		return 71
	}
	if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 {
		return 72
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	src := wu.bytes("# keep\nname: 'lit'\nserver:\n  port: 8080\n")
	doc, err := yaml.build(src, .Yaml_1_2)
	if err != nil {
		return 80
	}
	defer tape.destroy(&doc)

	ov: yaml.Overlay
	if yaml.edit_init(&ov, &doc) != nil {
		return 81
	}
	defer yaml.edit_destroy(&ov)
	if _, e := edit.set_path(&ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090)); e != nil {
		return 82
	}
	spliced, res, derr := yaml.commit_document(&ov, .Yaml_1_2)
	if derr != nil {
		return 83
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	if !wu.contains(res.bytes, "# keep") || !wu.contains(res.bytes, "port: 9090") {
		return 84
	}
	if !wu.path_int_eq(&spliced, 9090, tape.Name("server"), tape.Name("port")) {
		return 85
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := wu.bytes("---\nid: 1\n---\nid: 2\n---\nid: 3\n")
	r := yaml.records_open(src, .Concatenated, .Yaml_1_2)
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := yaml.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 95
	}
	return 0
}
