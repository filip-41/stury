package wasm_lua_probe

import "stury:formats/lua"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Sample :: struct {
	host: string `lua:"host"`,
	port: i64    `lua:"port"`,
}

@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(lua.validate, {
		{src = wu.bytes("-- head\nreturn { host = 'localhost', port = 8080, flags = { 1, 2 } }\n"), ok = true},
		{src = wu.bytes("local x = 1\n")},
		{src = wu.bytes("return foo()\n")},
		{src = wu.bytes("a = 1\nreturn {}\n")},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(lua.scan, wu.bytes("return { host = 'localhost', port = 8080 }\n"), .Lua, {tape.Name("host")}, 40, want_text = "localhost"); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(lua.build, lua.write, wu.bytes("-- keep\nreturn {\n  host = 'localhost',\n  port = 8080\n}\n"), .Lua, .Lua, 60, wopts = {indent = 2}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		lua.build, lua.commit_document,
		wu.bytes("-- keep\nreturn {\n  host = 'localhost',\n  port = 8080\n}\n"), .Lua, nil,
		{{path = {tape.Name("port")}, val = edit.val_int(9090)}},
		{want_bytes = wu.bytes("-- keep\nreturn {\n  host = 'localhost',\n  port = 9090\n}\n"), check_path = {tape.Name("port")}},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(lua.records_open, lua.records_validate, wu.bytes("return { a = 1 }\n"), .Concatenated, .Lua, 1, 95)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := lua.build(wu.bytes("-- head\nreturn { host = 'localhost', long = [[a\r\nb]], esc = \"\\u{41}\" }\n"))
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	if !wu.path_text_eq(&doc, "localhost", tape.Name("host")) { return 21 }
	if !wu.path_text_eq(&doc, "a\nb", tape.Name("long")) { return 22 }
	if !wu.path_text_eq(&doc, "A", tape.Name("esc")) { return 23 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	s: Sample
	if lua.unmarshal(wu.bytes("return { host = 'localhost', port = 8080 }\n"), &s) != nil { return 50 }
	if s != {host = "localhost", port = 8080} { return 51 }

	m := Sample{host = "127.0.0.1", port = 9090}
	out, err := lua.marshal(&m)
	if err != nil { return 70 }
	back: Sample
	if lua.unmarshal(out, &back) != nil { return 71 }
	if back != m { return 72 }
	return 0
}
