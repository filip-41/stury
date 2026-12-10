package wasm_hcl_probe

import "stury:formats/hcl"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Web_Inst :: struct {
	ami:   string `hcl:"ami"`,
	count: i64    `hcl:"count"`,
	tls:   bool   `hcl:"tls"`,
}

@(private = "file")
Sample :: struct {
	region: string   `hcl:"region"`,
	web:    Web_Inst `hcl:"web"`,
}

// Freestanding WebAssembly runtime probe exercising `hcl` under both `tail-call` and
// `tail-call,simd128`. Returns 0 on pass or a non-zero code identifying the first failure.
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
	good := wu.bytes("# header\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2 // inline\n  tags  = { env = \"prod\" }\n}\n")
	bad_brace := wu.bytes("resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n")
	bad_op := wu.bytes("a = 1 <<<EOF\nhi\nEOF\n")
	bad_esc := wu.bytes("k = \"bad\\q\"\n")

	if hcl.validate(good) != nil {
		return 10
	}
	if hcl.validate(bad_brace) == nil {
		return 11
	}
	if hcl.validate(bad_op) == nil {
		return 12
	}
	if hcl.validate(bad_esc) == nil {
		return 13
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := wu.bytes("# head\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-\\u0031\"\n  count = 3\n}\n")
	doc, err := hcl.build(src)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	res_n, p1 := tape.member(r, tape.ROOT, "resource")
	if p1 != .Found {
		return 21
	}
	aws_n, p2 := tape.member(r, res_n, "aws_instance")
	if p2 != .Found {
		return 22
	}
	web_n, p3 := tape.member(r, aws_n, "web")
	if p3 != .Found {
		return 23
	}
	ami_n, p4 := tape.member(r, web_n, "ami")
	if p4 != .Found || !wu.node_text_eq(&doc, ami_n, "ami-1") {
		return 24
	}
	cnt_n, p5 := tape.member(r, web_n, "count")
	if p5 != .Found {
		return 25
	}
	num, nok := hcl.node_number(&doc, cnt_n)
	if !nok || num.kind != .Int || i64(num.bits) != 3 {
		return 26
	}
	if .Comment not_in doc.present || .Style not_in doc.present {
		return 27
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := wu.bytes("resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n  count = 2\n}\n")
	path := [4]tape.Step{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ami")}
	missing := [4]tape.Step{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("nope")}

	a1, e1 := hcl.find(src, path[:])
	if e1 != nil || !wu.span_eq(src, a1, `"ami-123"`) {
		return 30
	}
	am, em := hcl.find(src, missing[:])
	if em != nil || am.outcome != .Missing {
		return 31
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	demand, derr := wu.demand_for(tape.Name("locals"), tape.Name("port"))
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := wu.bytes("locals {\n  host = \"localhost\"\n  port = 8080\n}\n")
	doc, err := hcl.scan(src, &demand)
	if err != nil {
		return 41
	}
	defer tape.destroy(&doc)

	if !wu.answer_text_eq(&doc, 0, 0, "8080") {
		return 42
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := wu.bytes("region = \"us-east-1\"\nweb {\n  ami = \"ami-999\"\n  count = 4\n  tls = true\n}\n")
	s: Sample
	if hcl.unmarshal(src, &s) != nil {
		return 50
	}
	if s.region != "us-east-1" || s.web.ami != "ami-999" || s.web.count != 4 || !s.web.tls {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := wu.bytes("# keep\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n  count = 2\n}\n")
	doc, err := hcl.build(src)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := hcl.write(&doc)
	if werr != nil || dropped != {} || !wu.eq(out, src) {
		return 61
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	s := Sample{
		region = "eu-west-1",
		web    = {ami = "ami-wasm", count = 2, tls = true},
	}
	out, err := hcl.marshal(&s)
	if err != nil {
		return 70
	}
	back: Sample
	if hcl.unmarshal(out, &back) != nil {
		return 71
	}
	if back.region != "eu-west-1" || back.web.ami != "ami-wasm" || back.web.count != 2 || !back.web.tls {
		return 72
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	src := wu.bytes("# keep\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2\n}\n")
	doc, err := hcl.build(src)
	if err != nil {
		return 80
	}
	defer tape.destroy(&doc)

	ov: hcl.Overlay
	if hcl.edit_init(&ov, &doc) != nil {
		return 81
	}
	defer hcl.edit_destroy(&ov)
	if _, e := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("count")}, edit.val_int(5)); e != nil {
		return 82
	}
	spliced, res, derr := hcl.commit_document(&ov)
	if derr != nil {
		return 83
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	if !wu.eq(res.bytes, "# keep\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 5\n}\n") {
		return 84
	}
	r := tape.Reader{doc = &spliced}
	res_n, _ := tape.member(r, tape.ROOT, "resource")
	aws_n, _ := tape.member(r, res_n, "aws_instance")
	web_n, _ := tape.member(r, aws_n, "web")
	cnt_n, p := tape.member(r, web_n, "count")
	if p != .Found {
		return 85
	}
	num, nok := hcl.node_number(&spliced, cnt_n)
	if !nok || num.kind != .Int || i64(num.bits) != 5 {
		return 86
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := wu.bytes("a = 1\nlocals {\n  x = 10\n}\nb = 2\n")
	r := hcl.records_open(src, .Members)
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := hcl.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 95
	}
	return 0
}
