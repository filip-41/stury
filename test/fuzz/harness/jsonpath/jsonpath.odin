package fuzz_jsonpath

import "base:runtime"
import "core:bytes"
import "core:c"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"

// Engine-free harness: Direct RFC 9535 JSONPath fuzzer across JSON/YAML/TOML/CBOR.
// Enforces:
// - strict RFC 8259 JSON validity on emitted values
// - RFC 9535 singular normalized-path recompilation invariant
// - fast-shape (`steps == 0`) vs general-evaluator (`steps > 0`) byte-for-byte differential parity!

@(private = "file")
Jp_Emit_Ctx :: struct {
	h:         ^query.Heap,
	tmp:       [dynamic]u8,
	stream:    [dynamic]u8,
	count:     int,
	cap_limit: int,
	alloc:     runtime.Allocator,
	check_np:  bool,
	record:    bool,
	hit_cap:   bool,
}

@(private = "file")
jp_emit_cb :: proc(data: rawptr, v: query.Value, norm_path: string) -> bool {
	c_ctx := (^Jp_Emit_Ctx)(data)
	defer query.release(c_ctx.h, v)
	c_ctx.count += 1
	if c_ctx.check_np {
		if len(norm_path) == 0 {
			fc.fuzz_abort("jsonpath: want_paths=true but emitted empty normalized path")
		}
		p, cerr := jsonpath.compile(norm_path, {}, c_ctx.alloc)
		if cerr.kind != .None {
			if cerr.kind != .Memory {
				fc.fuzz_abort("jsonpath: emitted invalid normalized path %q: %v", norm_path, cerr)
			}
		} else {
			defer jsonpath.destroy_program(p)
			if !p.root.is_singular {
				fc.fuzz_abort("jsonpath: emitted non-singular normalized path %q", norm_path)
			}
		}
	}
	clear(&c_ctx.tmp)
	if query.write_json(c_ctx.h, &c_ctx.tmp, v, {}) == .Ok {
		if len(c_ctx.tmp) == 0 {
			fc.fuzz_abort("jsonpath: emitted 0-byte JSON value")
		}
		if len(c_ctx.tmp) <= 8192 {
			chk.check_json_valid(c_ctx.tmp[:], "jsonpath", c_ctx.alloc)
		}
		if c_ctx.record && len(c_ctx.stream) + len(c_ctx.tmp) + 1 <= 65536 {
			_, _ = append(&c_ctx.stream, ..c_ctx.tmp[:])
			_, _ = append(&c_ctx.stream, '\n')
		}
	}
	if c_ctx.count >= c_ctx.cap_limit {
		c_ctx.hit_cap = true
		return false
	}
	return true
}

@(export)
stury_fuzz_jsonpath :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "jsonpath", run_jsonpath)
}

@(private = "file")
run_jsonpath :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	fmt_id := flags & 0x03
	jp_b, src: []u8
	if fmt_id == 3 {
		jp_b, src = fc.cursor_split_len(cur)
	} else {
		jp_b, src = fc.cursor_split_nul(cur)
	}
	if len(jp_b) > 2048 || len(src) > 16384 {
		return
	}

	prog, cerr := jsonpath.compile(string(jp_b), {}, alloc)
	if cerr.kind != .None || prog == nil {
		return
	}
	defer jsonpath.destroy_program(prog)

	budget := fc.fuzz_budget(flags, query_mode = true)
	opts := tape.Options{budget = budget, scratch = alloc}
	doc: tape.Document
	berr: tape.Error
	switch fmt_id {
	case 0: doc, berr = json.build(src, .Json, opts, alloc)
	case 1: doc, berr = yaml.build(src, .Yaml_1_2, opts, alloc)
	case 2: doc, berr = toml.build(src, .Toml_1_1, opts, alloc)
	case 3: doc, berr = cbor.build(src, .Cbor, opts, alloc)
	}
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)

	h: query.Heap
	query.heap_init(&h, alloc, budget.memory, int(budget.depth))
	defer query.heap_destroy(&h)

	root, st := query.document_value(&h, doc, owned = false)
	if st != .Ok {
		return
	}
	defer query.release(&h, root)

	want_np := (flags & 0x40) != 0

	// 1. General evaluator (`steps > 0`).
	ctx_gen := Jp_Emit_Ctx{
		h         = &h,
		tmp       = make([dynamic]u8, 0, 256, alloc),
		stream    = make([dynamic]u8, 0, 256, alloc),
		cap_limit = 16,
		alloc     = alloc,
		check_np  = want_np,
		record    = len(src) <= 4096,
	}
	defer delete(ctx_gen.tmp)
	defer delete(ctx_gen.stream)
	run_gen: jsonpath.Run
	jsonpath.run_init(&run_gen, prog, &h, {want_paths = want_np, budget = budget})
	defer jsonpath.run_destroy(&run_gen)
	end_gen := jsonpath.run_value(&run_gen, root, jp_emit_cb, &ctx_gen)

	// 2. Fast-shape evaluator (`steps == 0`) differential check on small inputs.
	if len(src) <= 4096 && end_gen == .Done && !ctx_gen.hit_cap {
		ctx_fast := Jp_Emit_Ctx{
			h         = &h,
			tmp       = make([dynamic]u8, 0, 256, alloc),
			stream    = make([dynamic]u8, 0, 256, alloc),
			cap_limit = 16,
			alloc     = alloc,
			check_np  = false,
			record    = true,
		}
		defer delete(ctx_fast.tmp)
		defer delete(ctx_fast.stream)
		run_fast: jsonpath.Run
		jsonpath.run_init(&run_fast, prog, &h, {want_paths = want_np, budget = {depth = 64}})
		defer jsonpath.run_destroy(&run_fast)
		end_fast := jsonpath.run_value(&run_fast, root, jp_emit_cb, &ctx_fast)
		if end_fast == .Done && !ctx_fast.hit_cap && !bytes.equal(ctx_gen.stream[:], ctx_fast.stream[:]) {
			fc.fuzz_abort("jsonpath: fast-shape vs general evaluator mismatch (fast=%d vs gen=%d bytes)", len(ctx_fast.stream), len(ctx_gen.stream))
		}
	}
}
