package wasm_properties_probe

import "stury:formats/properties"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Sample :: struct {
	host: string `properties:"server.host"`,
	port: string `properties:"server.port"`,
}

@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(properties.validate, {
		{src = wu.bytes("# hash\n! bang\nserver.host = localhost\nserver.port: 8080\ncont = a \\\n  b\n"), ok = true},
		{src = wu.bytes("bad = \\u123g\n")},
		{src = wu.bytes("cut = \\u12")},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(properties.scan, wu.bytes("server.host=localhost\nserver.port=8080\n"), .Properties, {tape.Name("server.port")}, 40, want_text = "8080"); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(properties.build, properties.write, wu.bytes("# keep\n! bang\nserver.host=localhost\nserver.port=8080\n"), .Properties, .Properties, 60); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		properties.build, properties.commit_document,
		wu.bytes("# keep\nserver.host : localhost\nserver.port = 8080\n"), .Properties, nil,
		{{path = {tape.Name("server.port")}, val = edit.val_string("9090")}},
		{want_bytes = wu.bytes("# keep\nserver.host : localhost\nserver.port = 9090\n"), check_path = {tape.Name("server.port")}, want_text = "9090"},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(properties.records_open, properties.records_validate, wu.bytes("a=1\nb=2\nc=3\n"), .Members, .Properties, 3, 95)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := properties.build(wu.bytes("# head\n! bang\na.b = hello \\\n  world\nuni = \\u00e9\ndup=first\ndup=second\n"))
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	if !wu.path_text_eq(&doc, "hello world", tape.Name("a.b")) { return 21 }
	if !wu.path_text_eq(&doc, "é", tape.Name("uni")) { return 22 }
	if !wu.path_text_eq(&doc, "second", tape.Name("dup")) { return 23 }
	if .Comment not_in doc.present { return 24 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	s: Sample
	if properties.unmarshal(wu.bytes("server.host=localhost\nserver.port=8080\n"), &s) != nil { return 50 }
	if s != {host = "localhost", port = "8080"} { return 51 }

	m := Sample{host = "127.0.0.1", port = "9090"}
	out, err := properties.marshal(&m)
	if err != nil { return 70 }
	back: Sample
	if properties.unmarshal(out, &back) != nil { return 71 }
	if back != m { return 72 }
	return 0
}
