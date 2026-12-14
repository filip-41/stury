package testkit_test

import "base:runtime"
import "core:io"
import "core:math/rand"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:thread"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit/mock"
import "stury:testkit"

@(test)
util_reexports :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Seeding and round scaling.
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 7)
	testing.expect_value(t, testkit.rounds(4), 4 * testkit.ROUNDS)
	testing.expect(t, testkit.TIMEOUT_SECONDS > 0)
	_ = testkit.SEED
	testing.expect(t, testkit.sampled(1))

	// Failing & unknown allocators.
	f := testkit.Failing{backing = context.allocator, fail_at = 0}
	fa := testkit.failing_allocator(&f)
	_, err := make([]u8, 16, fa)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, f.failed && f.count == 1)

	_, uerr := make([]u8, 8, testkit.unknown_allocator())
	testing.expect_value(t, uerr, runtime.Allocator_Error.Mode_Not_Implemented)

	// Sweep helper.
	sweep := testkit.sweep_failures(proc(_: rawptr, a: runtime.Allocator) {
		p, e := make([]u8, 32, a)
		if e == nil {
			delete(p, a)
		}
	}, nil)
	testing.expect(t, sweep.runs == 2 && sweep.refused == 1 && sweep.bad == 0 && sweep.first_bad == -1)

	// Poisoning allocator.
	p := testkit.Poisoning{backing = context.allocator}
	pa := testkit.poisoning_allocator(&p)
	buf, perr := make([]u8, 16, pa)
	testing.expect_value(t, perr, runtime.Allocator_Error.None)
	buf[0] = 0x42
	delete(buf, pa)
	testing.expect_value(t, testkit.POISON, 0xA5)

	// Thread instructions counter (may be unavailable on some hosts; when available it is non-zero).
	if insns, ok := testkit.thread_instructions(); ok {
		testing.expect(t, insns > 0)
	}
}

@(test)
guarded_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	g: testkit.Guarded
	testkit.guarded_init(&g, context.allocator)
	defer testkit.guarded_destroy(&g)
	ga := testkit.guarded_allocator(&g)

	// Normal alloc, resize up, resize down, resize to 0 (frees).
	s, err := make([]u8, 16, ga)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	slice.fill(s, 0x33)
	testing.expect(t, testkit.guarded_check(&g))

	resized, rerr := mem.resize_bytes(s, 48, allocator = ga)
	testing.expect_value(t, rerr, runtime.Allocator_Error.None)
	testing.expect(t, resized[0] == 0x33 && resized[15] == 0x33 && resized[47] == 0)
	testing.expect(t, testkit.guarded_check(&g))

	zeroed, zerr := mem.resize_bytes(resized, 0, allocator = ga)
	testing.expect_value(t, zerr, runtime.Allocator_Error.None)
	testing.expect_value(t, len(zeroed), 0)
	testing.expect_value(t, len(g.sizes), 0)

	// Write past end of block triggers `guarded_check`.
	corrupt, cerr := make([]u8, 8, ga)
	testing.expect_value(t, cerr, runtime.Allocator_Error.None)
	([^]u8)(raw_data(corrupt))[8] = 0x11
	testing.expect(t, !testkit.guarded_check(&g))
	testing.expect(t, g.broken >= 1)
	delete(corrupt, ga)

	// Double-free is detected instead of crashing.
	_, df_err := ga.procedure(ga.data, .Free, 0, 8, raw_data(corrupt), 8)
	testing.expect_value(t, df_err, runtime.Allocator_Error.Invalid_Pointer)
}

@(test)
fence_copy_and_grow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	f: testkit.Fence
	defer testkit.fence_release(&f)

	small := transmute([]u8)string(`{"a":1}`)
	a := testkit.fence_copy(&f, small)
	testing.expect_value(t, string(a), string(small))
	// End of `a` sits flush against the guard page.
	testing.expect_value(t, uintptr(raw_data(a)) + uintptr(len(a)), uintptr(f.base) + uintptr(f.span))

	// Reuse without remap for a shorter slice.
	prev_base := f.base
	b := testkit.fence_copy(&f, transmute([]u8)string("[]"))
	testing.expect_value(t, string(b), "[]")
	testing.expect_value(t, f.base, prev_base)

	// Grow past one page.
	big := make([]u8, mem.PAGE_SIZE + 37)
	defer delete(big)
	for &x, i in big {
		x = u8(i)
	}
	c := testkit.fence_copy(&f, big)
	testing.expect(t, slice.equal(c, big))
	testing.expect_value(t, uintptr(raw_data(c)) + uintptr(len(c)), uintptr(f.base) + uintptr(f.span))
}

@(test)
chunked_sink :: proc(t: ^testing.T) {
	testkit.deadline(t)

	c: testkit.Chunked
	w := testkit.chunked_sink(&c, 3)
	defer testkit.chunked_destroy(&c)

	payload := transmute([]u8)string("abcdefgh")
	off := 0
	for off < len(payload) {
		n, err := io.write(w, payload[off:])
		testing.expect_value(t, err, io.Error.None)
		testing.expect(t, n > 0 && n <= 3)
		off += n
	}
	testing.expect_value(t, string(c.taken[:]), "abcdefgh")
	testing.expect_value(t, c.calls, 3)

	// Non-positive limit clamps to 1.
	c2: testkit.Chunked
	w2 := testkit.chunked_sink(&c2, 0)
	defer testkit.chunked_destroy(&c2)
	n2, err2 := io.write(w2, transmute([]u8)string("xy"))
	testing.expect_value(t, err2, io.Error.None)
	testing.expect_value(t, n2, 1)
}

@(test)
runners_and_helpers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sr := testkit.serial_runner(4)
	testing.expect_value(t, sr.threads, 4)
	sr.start(sr.data, 2, nil, nil)
	sr.finish(sr.data)

	starts := 0
	cr := testkit.counting_runner(2, &starts)
	cr.start(cr.data, 1, nil, nil)
	cr.start(cr.data, 1, nil, nil)
	cr.finish(cr.data)
	testing.expect_value(t, starts, 2)

	// Hex decoding with whitespace.
	bytes := testkit.hex("00 ff\t1a\nBC\r\n")
	testing.expect(t, slice.equal(bytes, []u8{0x00, 0xff, 0x1a, 0xbc}))

	// Cuts helper including non-positive size.
	testing.expect(t, slice.equal(testkit.cuts_by(10, 3), []int{3, 6, 9}))
	testing.expect_value(t, len(testkit.cuts_by(10, 0)), 0)

	// Error code formatting.
	testing.expect_value(t, testkit.code_of(nil), "")
	testing.expect_value(t, testkit.code_of(tape.Fault{kind = .Truncated}), "truncated")
	testing.expect_value(t, testkit.code_of(tape.Exceeded{kind = .Steps}), "exceeded Steps")
	testing.expect_value(t, testkit.code_of(tape.Bad_Option{"dups"}), "bad option dups")
	testing.expect_value(t, testkit.code_of(tape.Piece_Gap{}), "piece gap")
	testing.expect_value(t, testkit.code_of(runtime.Allocator_Error.Out_Of_Memory), "memory")

	// Caller_Only detects cross-thread allocation safely under TSan.
	co: testkit.Caller_Only
	ca := testkit.caller_only(&co, context.allocator)
	p, err := make([]u8, 8, ca)
	testing.expect_value(t, err, runtime.Allocator_Error.None)
	delete(p, ca)
	testing.expect_value(t, co.strays, 0)

	worker := thread.create_and_start_with_poly_data(&ca, proc(a: ^runtime.Allocator) {
		b, e := make([]u8, 8, a^)
		if e == nil {
			delete(b, a^)
		}
	})
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, co.strays >= 2)
}

@(test)
stack_on_thread :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Intentionally unaligned stack size tests POSIX page rounding as well as non-POSIX fallback.
	text := transmute([]u8)string(`{"k":[1,2,3]}`)
	testkit.expect_reads_on_thread(t, 1024 * 1024 + 13, 2, text, "small-stack", proc(read: int, src: []u8) -> bool {
		doc, err := mock.build_text(string(src))
		defer tape.destroy(&doc)
		return err == nil && len(doc.nodes) > 0 && read >= 0
	})
	testing.expect(t, testkit.THREAD_START > 0 && testkit.DEEP_READS == 4 && testkit.DEEP_CORE_READS == 8)
}

@(test)
text_and_markup :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc, err := mock.build_text(`{"a":{"b":"hello\nworld"},"n":42}`)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	testkit.expect_valid_text(t, &doc)

	at, found := testkit.member_at(&doc, {"a", "b"})
	testing.expect(t, found)
	testing.expect_value(t, testkit.scalar_text(&doc, at), "hello\nworld")

	s, k := testkit.text_at(&doc, "a", "b")
	testing.expect_value(t, s, "hello\nworld")
	testing.expect_value(t, k, tape.Kind.String)

	_, missing_k := testkit.text_at(&doc, "a", "missing")
	testing.expect_value(t, missing_k, tape.Kind.Null)

	// Attach a synthetic attribute fact via `tape.attribute_fact` and verify `attributes_of` / `attribute_value`.
	attr_src := transmute([]u8)string(`id="v1"`)
	attr_fact, ok := tape.attribute_fact(tape.ROOT, 0, 2, u64(len(attr_src)))
	testing.expect(t, ok)
	attr_doc := tape.Document {
		src    = attr_src,
		nodes  = {{lo = 0, n = 1, kind = .Object, role = .Value}},
		facts  = {attr_fact},
		format = &mock.FMT,
	}
	attrs := testkit.attributes_of(&attr_doc, tape.ROOT)
	testing.expect_value(t, len(attrs), 1)
	testing.expect_value(t, attrs[0].name, "id")
	testing.expect_value(t, attrs[0].value, "v1")
	av, afound := testkit.attribute_value(&attr_doc, tape.ROOT, "id")
	testing.expect(t, afound && av == "v1")

	// Token_Log across all 3 modes including `.Tag_Number` and `.Namespace`.
	log_src := transmute([]u8)string(`k#42v`)
	for mode in testkit.Token_Log_Mode {
		tl := testkit.Token_Log {
			text = log_src,
			out  = strings.builder_make(),
			mode = mode,
			ctx  = context,
		}
		defer strings.builder_destroy(&tl.out)
		regs: hook.Regs
		act: hook.Action
		regs, act = testkit.log_token(&tl, regs, {lo = 0, n = 1, kind = .String, role = .Key})
		testing.expect_value(t, act, hook.Action.Next)
		regs, act = testkit.log_token(&tl, regs, {lo = 1, n = 3, kind = .Number, role = .Tag_Number})
		testing.expect_value(t, act, hook.Action.Next)
		regs, act = testkit.log_token(&tl, regs, {lo = 0, n = 0, kind = .Null, role = .Namespace, spelling = u16(tape.Known_Namespace.Svg)})
		testing.expect_value(t, act, hook.Action.Next)
		regs, act = testkit.log_token(&tl, regs, {lo = 4, n = 1, kind = .String, role = .Value, spelling = tape.SPELLING_QUOTED})
		testing.expect_value(t, act, hook.Action.Next)
		testing.expect(t, len(strings.to_string(tl.out)) > 0)
	}
}

@(test)
edit_harness_helpers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	ops := testkit.Edit_Ops{
		build = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return mock.build_text(string(src), allocator = a)
		},
		commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			if opts.reflow {
				return {}, edit.refuse(.Unspellable_Value, "mock refusal")
			}
			out := make([]u8, len(ov.base.src), a)
			copy(out, ov.base.src)
			return {bytes = out, allocator = a}, nil
		},
		commit_document = proc(_: rawptr, ov: ^edit.Overlay, _: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			out := make([]u8, len(ov.base.src), a)
			copy(out, ov.base.src)
			doc, berr := mock.build_text(string(out), allocator = a)
			if berr != nil {
				delete(out, a)
				return {}, {}, edit.refuse(.Invalid_Result, "rebuild")
			}
			return doc, {bytes = out, allocator = a}, nil
		},
	}

	// `expect_edit` (string and bytes, with and without user data).
	testing.expect(t, testkit.expect_edit(t, ops, `{"a":1}`, `{"a":1}`, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Name("a")}, edit.val_int(2))
		testing.expect_value(t, err, nil)
	}, {}, alloc))

	target_val := i64(99)
	testing.expect(t, testkit.expect_edit(t, ops, transmute([]u8)string(`{"a":1}`), transmute([]u8)string(`{"a":1}`), &target_val, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, user: rawptr) {
		v := (^i64)(user)^
		_, err := edit.set_path(ov, {tape.Name("a")}, edit.val_int(v))
		testing.expect_value(t, err, nil)
	}, {}, alloc))

	// `run_edit_doc` returns owned spliced doc + Commit_Result.
	spliced, res, ok := testkit.run_edit_doc(t, ops, `{"a":1}`, nil, {}, alloc)
	testing.expect(t, ok)
	defer tape.destroy_document(&spliced)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), `{"a":1}`)
	testing.expect(t, len(spliced.nodes) > 0)

	// `expect_edit_refusal` checks group and kind.
	ref, rok := testkit.expect_edit_refusal(t, ops, `{"a":1}`, nil, .Format_Impossible, .Unspellable_Value, {reflow = true}, alloc)
	testing.expect(t, rok && ref.kind == .Unspellable_Value)
}
