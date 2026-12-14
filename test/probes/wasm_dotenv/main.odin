package wasm_dotenv_probe

import "stury:formats/dotenv"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Sample :: struct {
	name: string `dotenv:"APP_NAME"`,
	port: string `dotenv:"PORT"`,
	host: string `dotenv:"HOST"`,
}

// Freestanding WebAssembly runtime probe exercising `dotenv` under both `tail-call` and
// `tail-call,simd128`. Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := wu.check_validate(dotenv.validate, {
		{src = wu.bytes("# header\nexport APP_NAME=\"stury\"\nPORT=8080 # inline\nRAW='a\\nb'\nMULTI=`line1\nline2`\n"), ok = true},
		{src = wu.bytes("NO_EQUALS\n")},
		{src = wu.bytes("K=\"unterminated\n")},
		{src = wu.bytes("1BAD=ok\n")},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	src_find := wu.bytes("A=1\nB=\"two\"\nC=3\n")
	path_b := [1]tape.Step{tape.Name("B")}
	if rc := wu.check_find(dotenv.find, {
		{src = src_find, path = path_b[:], want_str = `"two"`},
		{src = src_find, path = path_b[:], read = {stop_early = true}, opts = {dups = .First}, want_str = `"two"`},
		{src = src_find, path = {tape.Name("Z")}, want = .Missing},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(dotenv.scan, wu.bytes("APP_NAME=stury\nPORT=8080\nHOST=localhost\n"), .Dotenv, {tape.Name("PORT")}, 40, want_text = "8080"); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(dotenv.build, dotenv.write, wu.bytes("# keep\nAPP_NAME='stury'\nPORT=8080 # inline\n"), .Dotenv, .Dotenv, 60); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		dotenv.build, dotenv.commit_document,
		wu.bytes("# keep\nexport APP_NAME='stury'\nPORT=8080 # inline\n"), .Dotenv, nil,
		{{path = {tape.Name("PORT")}, val = edit.val_string("9090")}},
		{want_bytes = wu.bytes("# keep\nexport APP_NAME='stury'\nPORT=9090 # inline\n"), check_path = {tape.Name("PORT")}, want_text = "9090"},
		80,
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(dotenv.records_open, dotenv.records_validate, wu.bytes("A=1\nB=2\nC=3\n"), .Members, .Dotenv, 3, 95)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := dotenv.build(wu.bytes("# head\nexport APP_NAME='stury'\nESC=\"a\\nb\"\nDUP=first\nDUP=second\n"))
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	name_idx, npres := wu.path_node(&doc, tape.Name("APP_NAME"))
	if npres != .Found || !wu.node_text_eq(&doc, name_idx, "stury") || dotenv.style(&doc, name_idx) != .Single { return 21 }
	if !wu.path_text_eq(&doc, "a\nb", tape.Name("ESC")) { return 22 }
	if !wu.path_text_eq(&doc, "second", tape.Name("DUP")) { return 23 }
	if .Comment not_in doc.present || .Style not_in doc.present { return 24 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	s: Sample
	if dotenv.unmarshal(wu.bytes("APP_NAME=\"stury\"\nPORT=8080\nHOST=localhost\n"), &s) != nil { return 50 }
	if s != {name = "stury", port = "8080", host = "localhost"} { return 51 }

	m := Sample{name = "wasm", port = "9090", host = "127.0.0.1"}
	out, err := dotenv.marshal(&m)
	if err != nil { return 70 }
	back: Sample
	if dotenv.unmarshal(out, &back) != nil { return 71 }
	if back != m { return 72 }
	return 0
}
