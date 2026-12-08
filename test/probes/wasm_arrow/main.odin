package wasm_arrow_probe

import "stury:formats/arrow"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Row :: struct {
	id:   i64 `arrow:"id"`,
	name: string `arrow:"name"`,
	ok:   bool `arrow:"ok"`,
}

// Freestanding WebAssembly runtime probe exercising `arrow` (`.File` and `.Stream`) and `zstd`.
// Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_checks(
		check_zstd,
		check_arrow_file,
		check_arrow_stream,
		check_arrow_commit_refusal,
	)
}

@(private = "file")
check_zstd :: proc() -> i32 {
	// Single-frame RFC 8878 Zstandard stream containing Raw_Block "hello" (5 bytes).
	frame := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, // magic
		0x20,                   // single_segment=1, fcs_flag=0 (1-byte fcs)
		0x05,                   // fcs = 5
		0x29, 0x00, 0x00,       // last=1, raw=0, size=5 -> (5<<3)|1 = 41 = 0x29
		'h', 'e', 'l', 'l', 'o',
	}
	out, zerr := zstd.decompress(frame[:])
	if zerr != .None {
		return 10
	}
	defer delete(out)
	if string(out) != "hello" {
		return 11
	}
	// Limit exceeded check.
	_, lerr := zstd.decompress(frame[:], {max_output_size = 3})
	if lerr != .Output_Limit_Exceeded {
		return 12
	}
	return 0
}

@(private = "file")
check_arrow_file :: proc() -> i32 {
	rows := [2]Row{
		{id = 10, name = "ada", ok = true},
		{id = 20, name = "bob", ok = false},
	}
	s := rows[:]
	ipc, merr := arrow.marshal(&s, .File)
	if merr != nil {
		return 20
	}
	defer delete(ipc)

	if arrow.validate(ipc, .File) != nil {
		return 21
	}
	doc, berr := arrow.build(ipc, .File)
	if berr != nil {
		return 22
	}
	defer tape.destroy(&doc)

	if !wu.path_int_eq(&doc, 20, tape.Index(1), tape.Name("id")) {
		return 23
	}

	path := [?]tape.Step{tape.Index(0), tape.Name("id")}
	ans, ferr := arrow.find(ipc, path[:], .File)
	if ferr != nil || !wu.span_int_eq(arrow.as(.File), ipc, ans, 10) {
		return 24
	}

	dem, derr := wu.demand_for(tape.All{}, tape.Name("id"))
	if derr != nil {
		return 25
	}
	defer tape.destroy(&dem)
	sdoc, serr := arrow.scan(ipc, &dem, .File)
	if serr != nil {
		return 26
	}
	defer tape.destroy(&sdoc)
	if !wu.answer_int_eq(&sdoc, 0, 1, 20) {
		return 27
	}

	back: []Row
	if arrow.unmarshal(ipc, &back, .File) != nil {
		return 28
	}
	defer {
		for r in back { delete(r.name) }
		delete(back)
	}
	if len(back) != 2 || back[0].id != 10 || back[0].name != "ada" || !back[0].ok || back[1].id != 20 || back[1].ok {
		return 29
	}
	return 0
}

@(private = "file")
check_arrow_stream :: proc() -> i32 {
	rows := [2]Row{
		{id = 1, name = "x", ok = true},
		{id = 2, name = "y", ok = false},
	}
	s := rows[:]
	ipc, merr := arrow.marshal(&s, .Stream)
	if merr != nil {
		return 30
	}
	defer delete(ipc)
	if arrow.validate(ipc, .Stream) != nil {
		return 31
	}
	doc, berr := arrow.build(ipc, .Stream)
	if berr != nil {
		return 32
	}
	defer tape.destroy(&doc)
	if !wu.path_int_eq(&doc, 1, tape.Index(0), tape.Name("id")) {
		return 33
	}
	return 0
}

@(private = "file")
check_arrow_commit_refusal :: proc() -> i32 {
	rows := [1]Row{{id = 7, name = "z", ok = true}}
	s := rows[:]
	ipc, merr := arrow.marshal(&s, .File)
	if merr != nil {
		return 40
	}
	defer delete(ipc)
	doc, berr := arrow.build(ipc, .File)
	if berr != nil {
		return 41
	}
	defer tape.destroy(&doc)

	ov: edit.Overlay
	if edit.init(&ov, &doc) != nil {
		return 42
	}
	defer edit.destroy(&ov)
	_, cerr := arrow.commit(&ov, .File)
	ref, ok := cerr.(edit.Refusal)
	if !ok || ref.kind != .Unsupported {
		return 43
	}
	return 0
}
