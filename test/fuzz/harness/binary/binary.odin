package fuzz_binary

import "base:runtime"
import "core:c"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/cbor"
import "stury:formats/msgpack"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Engine-free harness: CBOR (all 4 specs) and MessagePack (2 specs) + cross-format CBOR <-> MsgPack.

@(export)
stury_fuzz_cbor :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "cbor", run_cbor)
}

@(private = "file")
run_cbor :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	specs := [4]cbor.Spec{.Cbor, .Preferred, .Deterministic, .Length_First}
	spec_id := flags & 0x03
	opts := tape.Options{
		budget  = fc.fuzz_budget(flags),
		dups    = fc.cycle_dups(flags >> 2),
		scratch = alloc,
	}
	cf := chk.Format_Check_Flags{
		check_roundtrip_diff = true,
		check_idempotence    = spec_id == 2 || spec_id == 3,
		forbid_write_refusal = spec_id == 0 || spec_id == 1,
		skip_secondary       = (flags & 0x10) != 0,
	}
	doc: tape.Document
	if chk.fuzz_format(src, specs[spec_id], cbor.validate, cbor.build, cbor.write, opts, write.Options{}, cf, "cbor", alloc, &doc) {
		defer tape.destroy(&doc)
		if (flags & 0x20) != 0 {
			chk.check_cross_facts(&doc, msgpack.Spec.Msgpack, msgpack.write, msgpack.validate, msgpack.as(.Msgpack).facts, "cbor->msgpack", alloc)
		}
	}
}

@(export)
stury_fuzz_msgpack :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "msgpack", run_msgpack)
}

@(private = "file")
run_msgpack :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	spec := msgpack.Spec.Compact if (flags & 0x01) != 0 else msgpack.Spec.Msgpack
	opts := tape.Options{
		budget  = fc.fuzz_budget(flags),
		dups    = fc.cycle_dups(flags >> 1),
		scratch = alloc,
	}
	cf := chk.Format_Check_Flags{
		check_roundtrip_diff = true,
		check_idempotence    = spec == .Compact,
		forbid_write_refusal = true,
		skip_secondary       = (flags & 0x10) != 0,
	}
	doc: tape.Document
	if chk.fuzz_format(src, spec, msgpack.validate, msgpack.build, msgpack.write, opts, write.Options{}, cf, "msgpack", alloc, &doc) {
		defer tape.destroy(&doc)
		if (flags & 0x20) != 0 {
			chk.check_cross_facts(&doc, cbor.Spec.Cbor, cbor.write, cbor.validate, cbor.as(.Cbor).facts + {.Tag}, "msgpack->cbor", alloc)
		}
	}
}
