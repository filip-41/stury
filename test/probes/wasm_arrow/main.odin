package wasm_arrow_probe

import "stury:formats/arrow"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import wu "stury:testkit/wasmutil"

@(private = "file")
Row :: struct {
	id:   i64    `arrow:"id"`,
	name: string `arrow:"name"`,
	ok:   bool   `arrow:"ok"`,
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
	if zerr != .None { return 10 }
	defer delete(out)
	if string(out) != "hello" { return 11 }
	if _, lerr := zstd.decompress(frame[:], {max_output_size = 3}); lerr != .Output_Limit_Exceeded { return 12 }
	return 0
}

@(private = "file")
check_arrow_file :: proc() -> i32 {
	rows := [2]Row{{id = 10, name = "ada", ok = true}, {id = 20, name = "bob", ok = false}}
	s := rows[:]
	ipc, merr := arrow.marshal(&s, .File)
	if merr != nil { return 20 }
	defer delete(ipc)

	if arrow.validate(ipc, .File) != nil { return 21 }
	if rc := wu.check_build(arrow.build, ipc, .File, 22, {tape.Index(1), tape.Name("id")}, want_int = 20); rc != 0 { return rc }
	if rc := wu.check_find(arrow.find, {{src = ipc, path = {tape.Index(0), tape.Name("id")}, spec = .File, want = .Int, want_int = 10, fmt = arrow.as(.File)}}, 24); rc != 0 { return rc }
	if rc := wu.check_scan(arrow.scan, ipc, .File, {tape.All{}, tape.Name("id")}, 25, hit = 1, want_int = 20); rc != 0 { return rc }

	back: []Row
	if arrow.unmarshal(ipc, &back, .File) != nil { return 28 }
	defer {
		for r in back { delete(r.name) }
		delete(back)
	}
	if len(back) != 2 || back[0].id != 10 || back[0].name != "ada" || !back[0].ok || back[1].id != 20 || back[1].ok { return 29 }
	return 0
}

@(private = "file")
check_arrow_stream :: proc() -> i32 {
	rows := [2]Row{{id = 1, name = "x", ok = true}, {id = 2, name = "y", ok = false}}
	s := rows[:]
	ipc, merr := arrow.marshal(&s, .Stream)
	if merr != nil { return 30 }
	defer delete(ipc)
	if arrow.validate(ipc, .Stream) != nil { return 31 }
	return wu.check_build(arrow.build, ipc, .Stream, 32, {tape.Index(0), tape.Name("id")}, want_int = 1)
}

@(private = "file")
check_arrow_commit_refusal :: proc() -> i32 {
	rows := [1]Row{{id = 7, name = "z", ok = true}}
	s := rows[:]
	ipc, merr := arrow.marshal(&s, .File)
	if merr != nil { return 40 }
	defer delete(ipc)
	return wu.check_commit_refusal(arrow.build, arrow.commit, ipc, .File, 41)
}
