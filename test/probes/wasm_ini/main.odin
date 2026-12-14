package wasm_ini_probe

import "stury:formats/ini"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Server :: struct {
	host: string `ini:"host"`,
	port: i64    `ini:"port"`,
}

@(private = "file")
Sample :: struct {
	app:    string `ini:"app"`,
	debug:  bool   `ini:"debug"`,
	server: Server `ini:"server"`,
}

// Freestanding WebAssembly runtime probe exercising `ini` under both `tail-call` and
// `tail-call,simd128`. Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(ini.validate, {
		{src = wu.bytes("# header\napp = stury\n[server]\nhost: 'localhost' ; inline\nport = 8080\n"), ok = true},
		{src = wu.bytes("[unclosed\na = 1\n")},
		{src = wu.bytes("missing_separator\n")},
		{src = wu.bytes("k = \"bad\\q\"\n")},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	src_find := wu.bytes("g = 1\n[server]\nhost = \"two\"\nport = 8080\n")
	path := [2]tape.Step{tape.Name("server"), tape.Name("host")}
	if rc := wu.check_find(ini.find, {
		{src = src_find, path = path[:], want_str = `"two"`},
		{src = src_find, path = path[:], read = {stop_early = true}, opts = {dups = .First}, want_str = `"two"`},
		{src = src_find, path = {tape.Name("server"), tape.Name("missing")}, want = .Missing},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(ini.scan, wu.bytes("app = stury\n[server]\nhost = localhost\nport = 8080\n"), .Ini, {tape.Name("server"), tape.Name("port")}, 40, want_text = "8080"); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(ini.build, ini.write, wu.bytes("# keep\napp = 'stury'\n\n[server]\nhost = localhost # inline\nport = 8080\n"), .Ini, .Ini, 60); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		ini.build, ini.commit_document,
		wu.bytes("# keep\n[server]\nhost: 'localhost'\nport = 8080 # inline\n"), .Ini, nil,
		{{path = {tape.Name("server"), tape.Name("port")}, val = edit.val_int(9090)}},
		{want_bytes = wu.bytes("# keep\n[server]\nhost: 'localhost'\nport = 9090 # inline\n"), check_path = {tape.Name("server"), tape.Name("port")}, want_int = 9090},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(ini.records_open, ini.records_validate, wu.bytes("g = 1\n[a]\nx = 10\n[b]\ny = 20\n"), .Members, .Ini, 3, 95)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := ini.build(wu.bytes("# head\napp = 'stury'\n[server]\nhost = \"a\\nb\"\n[server]\nport = 8080\nport = 9090\n"))
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	app_idx, apres := wu.path_node(&doc, tape.Name("app"))
	if apres != .Found || !wu.node_text_eq(&doc, app_idx, "stury") || ini.style(&doc, app_idx) != .Single { return 21 }
	if !wu.path_text_eq(&doc, "a\nb", tape.Name("server"), tape.Name("host")) { return 23 }
	if !wu.path_int_eq(&doc, 9090, tape.Name("server"), tape.Name("port")) { return 25 }
	if .Comment not_in doc.present || .Style not_in doc.present { return 26 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	s: Sample
	if ini.unmarshal(wu.bytes("app = \"stury\"\ndebug = true\n[server]\nhost = localhost\nport = 8080\n"), &s) != nil { return 50 }
	if s != {app = "stury", debug = true, server = {host = "localhost", port = 8080}} { return 51 }

	m := Sample{app = "wasm", debug = true, server = {host = "127.0.0.1", port = 9090}}
	out, err := ini.marshal(&m)
	if err != nil { return 70 }
	back: Sample
	if ini.unmarshal(out, &back) != nil { return 71 }
	if back != m { return 72 }
	return 0
}
