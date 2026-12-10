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
	good := wu.bytes("# header\nexport APP_NAME=\"stury\"\nPORT=8080 # inline\nRAW='a\\nb'\nMULTI=`line1\nline2`\n")
	bad_eq := wu.bytes("NO_EQUALS\n")
	bad_open := wu.bytes("K=\"unterminated\n")
	bad_key := wu.bytes("1BAD=ok\n")

	if dotenv.validate(good) != nil {
		return 10
	}
	if dotenv.validate(bad_eq) == nil {
		return 11
	}
	if dotenv.validate(bad_open) == nil {
		return 12
	}
	if dotenv.validate(bad_key) == nil {
		return 13
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := wu.bytes("# head\nexport APP_NAME='stury'\nESC=\"a\\nb\"\nDUP=first\nDUP=second\n")
	doc, err := dotenv.build(src)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	name_idx, npres := tape.member(r, tape.ROOT, "APP_NAME")
	if npres != .Found || !wu.node_text_eq(&doc, name_idx, "stury") || dotenv.style(&doc, name_idx) != .Single {
		return 21
	}
	esc_idx, epres := tape.member(r, tape.ROOT, "ESC")
	if epres != .Found || !wu.node_text_eq(&doc, esc_idx, "a\nb") {
		return 22
	}
	dup_idx, dpres := tape.member(r, tape.ROOT, "DUP")
	if dpres != .Found || !wu.node_text_eq(&doc, dup_idx, "second") {
		return 23
	}
	if .Comment not_in doc.present || .Style not_in doc.present {
		return 24
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := wu.bytes("A=1\nB=\"two\"\nC=3\n")
	path := [1]tape.Step{tape.Name("B")}
	missing := [1]tape.Step{tape.Name("Z")}

	a1, e1 := dotenv.find(src, path[:])
	if e1 != nil || !wu.span_eq(src, a1, `"two"`) {
		return 30
	}
	a2, e2 := dotenv.find(src, path[:], .Dotenv, {stop_early = true}, {dups = .First})
	if e2 != nil || !wu.span_eq(src, a2, `"two"`) {
		return 31
	}
	am, em := dotenv.find(src, missing[:])
	if em != nil || am.outcome != .Missing {
		return 32
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	demand, derr := wu.demand_for(tape.Name("PORT"))
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := wu.bytes("APP_NAME=stury\nPORT=8080\nHOST=localhost\n")
	doc, err := dotenv.scan(src, &demand)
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
	src := wu.bytes("APP_NAME=\"stury\"\nPORT=8080\nHOST=localhost\n")
	s: Sample
	if dotenv.unmarshal(src, &s) != nil {
		return 50
	}
	if s.name != "stury" || s.port != "8080" || s.host != "localhost" {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := wu.bytes("# keep\nAPP_NAME='stury'\nPORT=8080 # inline\n")
	doc, err := dotenv.build(src)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := dotenv.write(&doc)
	if werr != nil || dropped != {} || !wu.eq(out, src) {
		return 61
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	s := Sample{
		name = "wasm",
		port = "9090",
		host = "127.0.0.1",
	}
	out, err := dotenv.marshal(&s)
	if err != nil {
		return 70
	}
	back: Sample
	if dotenv.unmarshal(out, &back) != nil {
		return 71
	}
	if back.name != "wasm" || back.port != "9090" || back.host != "127.0.0.1" {
		return 72
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	src := wu.bytes("# keep\nexport APP_NAME='stury'\nPORT=8080 # inline\n")
	doc, err := dotenv.build(src)
	if err != nil {
		return 80
	}
	defer tape.destroy(&doc)

	ov: dotenv.Overlay
	if dotenv.edit_init(&ov, &doc) != nil {
		return 81
	}
	defer dotenv.edit_destroy(&ov)
	if _, e := edit.set_path(&ov, {tape.Name("PORT")}, edit.val_string("9090")); e != nil {
		return 82
	}
	spliced, res, derr := dotenv.commit_document(&ov)
	if derr != nil {
		return 83
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	if !wu.eq(res.bytes, "# keep\nexport APP_NAME='stury'\nPORT=9090 # inline\n") {
		return 84
	}
	r := tape.Reader{doc = &spliced}
	p_idx, pres := tape.member(r, tape.ROOT, "PORT")
	if pres != .Found || !wu.node_text_eq(&spliced, p_idx, "9090") {
		return 85
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := wu.bytes("A=1\nB=2\nC=3\n")
	r := dotenv.records_open(src, .Members)
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := dotenv.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 95
	}
	return 0
}
