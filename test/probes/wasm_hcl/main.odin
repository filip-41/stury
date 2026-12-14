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
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(hcl.validate, {
		{src = wu.bytes("# header\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2 // inline\n  tags  = { env = \"prod\" }\n}\n"), ok = true},
		{src = wu.bytes("resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n")},
		{src = wu.bytes("a = 1 <<<EOF\nhi\nEOF\n")},
		{src = wu.bytes("k = \"bad\\q\"\n")},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	src_find := wu.bytes("resource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n  count = 2\n}\n")
	if rc := wu.check_find(hcl.find, {
		{src = src_find, path = {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ami")}, want_str = `"ami-123"`},
		{src = src_find, path = {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("nope")}, want = .Missing},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(hcl.scan, wu.bytes("locals {\n  host = \"localhost\"\n  port = 8080\n}\n"), .Hcl, {tape.Name("locals"), tape.Name("port")}, 40, want_text = "8080"); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(hcl.build, hcl.write, wu.bytes("# keep\nresource \"aws_instance\" \"web\" {\n  ami = \"ami-123\"\n  count = 2\n}\n"), .Hcl, .Hcl, 60); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		hcl.build, hcl.commit_document,
		wu.bytes("# keep\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2\n}\n"), .Hcl, nil,
		{{path = {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("count")}, val = edit.val_int(5)}},
		{
			want_bytes = wu.bytes("# keep\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 5\n}\n"),
			check_path = {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("count")},
			want_int   = 5,
		},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(hcl.records_open, hcl.records_validate, wu.bytes("a = 1\nlocals {\n  x = 10\n}\nb = 2\n"), .Members, .Hcl, 3, 95)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := hcl.build(wu.bytes("# head\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-\\u0031\"\n  count = 3\n}\n"))
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	if !wu.path_text_eq(&doc, "ami-1", tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("ami")) { return 24 }
	if !wu.path_int_eq(&doc, 3, tape.Name("resource"), tape.Name("aws_instance"), tape.Name("web"), tape.Name("count")) { return 26 }
	if .Comment not_in doc.present || .Style not_in doc.present { return 27 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	s: Sample
	if hcl.unmarshal(wu.bytes("region = \"us-east-1\"\nweb {\n  ami = \"ami-999\"\n  count = 4\n  tls = true\n}\n"), &s) != nil { return 50 }
	if s != {region = "us-east-1", web = {ami = "ami-999", count = 4, tls = true}} { return 51 }

	m := Sample{region = "eu-west-1", web = {ami = "ami-wasm", count = 2, tls = true}}
	out, err := hcl.marshal(&m)
	if err != nil { return 70 }
	back: Sample
	if hcl.unmarshal(out, &back) != nil { return 71 }
	if back != m { return 72 }
	return 0
}
