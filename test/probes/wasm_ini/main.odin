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
	good := wu.bytes("# header\napp = stury\n[server]\nhost: 'localhost' ; inline\nport = 8080\n")
	bad_sec := wu.bytes("[unclosed\na = 1\n")
	bad_sep := wu.bytes("missing_separator\n")
	bad_esc := wu.bytes("k = \"bad\\q\"\n")

	if ini.validate(good) != nil {
		return 10
	}
	if ini.validate(bad_sec) == nil {
		return 11
	}
	if ini.validate(bad_sep) == nil {
		return 12
	}
	if ini.validate(bad_esc) == nil {
		return 13
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := wu.bytes("# head\napp = 'stury'\n[server]\nhost = \"a\\nb\"\n[server]\nport = 8080\nport = 9090\n")
	doc, err := ini.build(src)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	app_idx, apres := tape.member(r, tape.ROOT, "app")
	if apres != .Found || !wu.node_text_eq(&doc, app_idx, "stury") || ini.style(&doc, app_idx) != .Single {
		return 21
	}
	sec_idx, spres := tape.member(r, tape.ROOT, "server")
	if spres != .Found {
		return 22
	}
	host_idx, hpres := tape.member(r, sec_idx, "host")
	if hpres != .Found || !wu.node_text_eq(&doc, host_idx, "a\nb") {
		return 23
	}
	port_idx, ppres := tape.member(r, sec_idx, "port")
	if ppres != .Found {
		return 24
	}
	num, nok := ini.node_number(&doc, port_idx)
	if !nok || num.kind != .Int || i64(num.bits) != 9090 {
		return 25
	}
	if .Comment not_in doc.present || .Style not_in doc.present {
		return 26
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := wu.bytes("g = 1\n[server]\nhost = \"two\"\nport = 8080\n")
	path := [2]tape.Step{tape.Name("server"), tape.Name("host")}
	missing := [2]tape.Step{tape.Name("server"), tape.Name("missing")}

	a1, e1 := ini.find(src, path[:])
	if e1 != nil || !wu.span_eq(src, a1, `"two"`) {
		return 30
	}
	a2, e2 := ini.find(src, path[:], .Ini, {stop_early = true}, {dups = .First})
	if e2 != nil || !wu.span_eq(src, a2, `"two"`) {
		return 31
	}
	am, em := ini.find(src, missing[:])
	if em != nil || am.outcome != .Missing {
		return 32
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	demand, derr := wu.demand_for(tape.Name("server"), tape.Name("port"))
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := wu.bytes("app = stury\n[server]\nhost = localhost\nport = 8080\n")
	doc, err := ini.scan(src, &demand)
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
	src := wu.bytes("app = \"stury\"\ndebug = true\n[server]\nhost = localhost\nport = 8080\n")
	s: Sample
	if ini.unmarshal(src, &s) != nil {
		return 50
	}
	if s.app != "stury" || !s.debug || s.server.host != "localhost" || s.server.port != 8080 {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := wu.bytes("# keep\napp = 'stury'\n\n[server]\nhost = localhost # inline\nport = 8080\n")
	doc, err := ini.build(src)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := ini.write(&doc)
	if werr != nil || dropped != {} || !wu.eq(out, src) {
		return 61
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	s := Sample{
		app    = "wasm",
		debug  = true,
		server = {host = "127.0.0.1", port = 9090},
	}
	out, err := ini.marshal(&s)
	if err != nil {
		return 70
	}
	back: Sample
	if ini.unmarshal(out, &back) != nil {
		return 71
	}
	if back.app != "wasm" || !back.debug || back.server.host != "127.0.0.1" || back.server.port != 9090 {
		return 72
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	src := wu.bytes("# keep\n[server]\nhost: 'localhost'\nport = 8080 # inline\n")
	doc, err := ini.build(src)
	if err != nil {
		return 80
	}
	defer tape.destroy(&doc)

	ov: ini.Overlay
	if ini.edit_init(&ov, &doc) != nil {
		return 81
	}
	defer ini.edit_destroy(&ov)
	if _, e := edit.set_path(&ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090)); e != nil {
		return 82
	}
	spliced, res, derr := ini.commit_document(&ov)
	if derr != nil {
		return 83
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	if !wu.eq(res.bytes, "# keep\n[server]\nhost: 'localhost'\nport = 9090 # inline\n") {
		return 84
	}
	r := tape.Reader{doc = &spliced}
	s_idx, spres := tape.member(r, tape.ROOT, "server")
	if spres != .Found {
		return 85
	}
	p_idx, ppres := tape.member(r, s_idx, "port")
	if ppres != .Found {
		return 86
	}
	num, nok := ini.node_number(&spliced, p_idx)
	if !nok || num.kind != .Int || i64(num.bits) != 9090 {
		return 87
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := wu.bytes("g = 1\n[a]\nx = 10\n[b]\ny = 20\n")
	r := ini.records_open(src, .Members)
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := ini.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 95
	}
	return 0
}
