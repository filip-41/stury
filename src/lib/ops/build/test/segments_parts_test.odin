package build_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:thread"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import testkit "stury:testkit/util"

// Format-free tests for `segments.odin`, `parts.odin`, and `dups_parallel.odin` (`segments_dups`).

@(private = "file")
MAX_MOCK_WORKERS :: 4

Mock_Runner :: struct {
	threads:  [MAX_MOCK_WORKERS]^thread.Thread,
	active:   int,
	starts:   int,
	finishes: int,
	task:     proc(arg: rawptr),
	arg:      rawptr,
}

@(private = "file")
mock_runner_entry :: proc(th: ^thread.Thread) {
	r := (^Mock_Runner)(th.data)
	r.task(r.arg)
}

@(private = "file")
mock_runner_start :: proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
	r := (^Mock_Runner)(data)
	r.starts += 1
	r.task = task
	r.arg = arg
	k := min(n, MAX_MOCK_WORKERS)
	r.active = k
	for i in 0 ..< k {
		th := thread.create(mock_runner_entry)
		th.data = r
		r.threads[i] = th
		thread.start(th)
	}
}

@(private = "file")
mock_runner_finish :: proc(data: rawptr) {
	r := (^Mock_Runner)(data)
	for i in 0 ..< r.active {
		thread.join(r.threads[i])
		thread.destroy(r.threads[i])
		r.threads[i] = nil
	}
	r.active = 0
	r.finishes += 1
}

mock_runner_init :: proc(mr: ^Mock_Runner, threads: int) -> tape.Runner {
	mr^ = {}
	return {
		data    = mr,
		threads = threads,
		start   = mock_runner_start,
		finish  = mock_runner_finish,
	}
}

// Seam-aware iterative walker for one `build.Part` into a `build.Segment` (allocates nothing on worker threads).
@(private = "file")
Seam_Expect :: enum u8 {
	Value,
	Key_Or_End,
	Colon,
	Obj_Sep_Or_End,
	Arr_First_Or_End,
	Arr_Sep_Or_End,
	Done,
}

@(private = "file")
seam_part_walk :: proc(src: []u8, parts: []build.Part, k: int, seg: ^build.Segment, opts: tape.Options, data: rawptr) {
	_, _ = opts, data
	p := &parts[k]
	pos := u64(p.from)
	end := u64(p.to)
	last := k == len(parts) - 1

	stack: [64]tape.Kind
	sp := len(p.opens)
	for kind, i in p.opens {
		stack[i] = kind
	}

	expect: Seam_Expect
	if sp == 0 {
		expect = .Value
	} else if stack[sp - 1] == .Object {
		expect = .Key_Or_End
	} else {
		expect = .Value
	}

	emit :: proc(seg: ^build.Segment, t: tape.Token) -> bool {
		act: hook.Action
		seg.regs, act = build.builder_hook_facts(&seg.b, seg.regs, t)
		return act != .Stop
	}

	after_value :: proc(stack: []tape.Kind, sp: int, pos: u64, p: ^build.Part) -> Seam_Expect {
		if sp == 0 {
			p.close = pos
			return .Done
		}
		if stack[sp - 1] == .Object {
			return .Obj_Sep_Or_End
		}
		return .Arr_Sep_Or_End
	}

	// Inline comment right at the start of a seam belongs to the value completed before the seam (`s.before`).
	if sp > 0 {
		for pos < end && (src[pos] == ' ' || src[pos] == '\t') {
			pos += 1
		}
		if pos + 1 < end && src[pos] == '/' && src[pos + 1] == '/' {
			pos += 2
			lo := pos
			for pos < end && src[pos] != '\n' {
				pos += 1
			}
			if !emit(seg, {lo = lo, n = u32(pos - lo), kind = .Plain, role = .Comment_Inline}) {
				p.err = seg.b.err
				return
			}
		}
	}

	for {
		// Skip whitespace and facts.
		for {
			for pos < end && (src[pos] == ' ' || src[pos] == '\t' || src[pos] == '\n' || src[pos] == '\r') {
				pos += 1
			}
			if pos >= end {
				break
			}
			c := src[pos]
			if c == '/' && pos + 1 < end && src[pos + 1] == '*' {
				lo := pos + 2
				pos += 2
				for pos + 1 < end && !(src[pos] == '*' && src[pos + 1] == '/') {
					pos += 1
				}
				if pos + 1 >= end {
					p.err = tape.Fault{at = end, rules = &MOCK_RULES, kind = .Truncated}
					if !last {
						build.part_cut_short(p)
					}
					return
				}
				tok := tape.Token{lo = lo, n = u32(pos - lo), kind = .Plain, role = .Comment}
				pos += 2
				if !emit(seg, tok) {
					p.err = seg.b.err
					return
				}
				continue
			}
			if c == '/' && pos + 1 < end && src[pos + 1] == '/' {
				pos += 2
				lo := pos
				for pos < end && src[pos] != '\n' {
					pos += 1
				}
				if !emit(seg, {lo = lo, n = u32(pos - lo), kind = .Plain, role = .Comment_Inline}) {
					p.err = seg.b.err
					return
				}
				continue
			}
			if c == '@' {
				pos += 1
				lo := pos
				for pos < end && mock_is_ident(src[pos]) {
					pos += 1
				}
				if !emit(seg, {lo = lo, n = u32(pos - lo), kind = .Plain, role = .Tag}) {
					p.err = seg.b.err
					return
				}
				continue
			}
			if c == '!' {
				pos += 1
				lo := pos
				for pos < end && src[pos] != '!' {
					pos += 1
				}
				if pos >= end {
					p.err = tape.Fault{at = end, rules = &MOCK_RULES, kind = .Truncated}
					if !last {
						build.part_cut_short(p)
					}
					return
				}
				tok := tape.Token{lo = lo, n = u32(pos - lo), kind = .Plain, role = .Comment_Foot}
				pos += 1
				if !emit(seg, tok) {
					p.err = seg.b.err
					return
				}
				continue
			}
			break
		}

		if expect == .Done {
			if pos < end {
				p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
			}
			if !last {
				build.part_cut_short(p)
			}
			return
		}

		if pos >= end {
			p.err = tape.Fault{at = end, rules = &MOCK_RULES, kind = .Truncated}
			if !last {
				build.part_cut_short(p)
			}
			return
		}

		c := src[pos]
		switch expect {
		case .Key_Or_End:
			if c == '}' {
				close_lo := pos
				pos += 1
				sp -= 1
				if !emit(seg, {lo = close_lo, n = 1, kind = .End, role = .Value}) {
					p.err = seg.b.err
					return
				}
				expect = after_value(stack[:], sp, pos, p)
				continue
			}
			if c != '"' {
				p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
				return
			}
			pos += 1
			lo := pos
			for pos < end && src[pos] != '"' {
				pos += 1
			}
			if pos >= end {
				p.err = tape.Fault{at = end, rules = &MOCK_RULES, kind = .Truncated}
				if !last {
					build.part_cut_short(p)
				}
				return
			}
			tok := tape.Token{lo = lo, n = u32(pos - lo), kind = .String, role = .Key, spelling = tape.SPELLING_QUOTED}
			pos += 1
			expect = .Colon
			if !emit(seg, tok) {
				p.err = seg.b.err
				return
			}

		case .Colon:
			if c != ':' {
				p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
				return
			}
			pos += 1
			expect = .Value

		case .Obj_Sep_Or_End:
			if c == ',' {
				pos += 1
				expect = .Key_Or_End
			} else if c == '}' {
				close_lo := pos
				pos += 1
				sp -= 1
				if !emit(seg, {lo = close_lo, n = 1, kind = .End, role = .Value}) {
					p.err = seg.b.err
					return
				}
				expect = after_value(stack[:], sp, pos, p)
			} else {
				p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
				return
			}

		case .Arr_First_Or_End:
			if c == ']' {
				close_lo := pos
				pos += 1
				sp -= 1
				if !emit(seg, {lo = close_lo, n = 1, kind = .End, role = .Value}) {
					p.err = seg.b.err
					return
				}
				expect = after_value(stack[:], sp, pos, p)
			} else {
				expect = .Value
			}

		case .Arr_Sep_Or_End:
			if c == ',' {
				pos += 1
				expect = .Value
			} else if c == ']' {
				close_lo := pos
				pos += 1
				sp -= 1
				if !emit(seg, {lo = close_lo, n = 1, kind = .End, role = .Value}) {
					p.err = seg.b.err
					return
				}
				expect = after_value(stack[:], sp, pos, p)
			} else {
				p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
				return
			}

		case .Value:
			switch c {
			case '{':
				open_lo := pos
				pos += 1
				stack[sp] = .Object
				sp += 1
				expect = .Key_Or_End
				if !emit(seg, {lo = open_lo, n = 1, kind = .Object, role = .Value}) {
					p.err = seg.b.err
					return
				}
			case '[':
				open_lo := pos
				pos += 1
				stack[sp] = .Array
				sp += 1
				expect = .Arr_First_Or_End
				if !emit(seg, {lo = open_lo, n = 1, kind = .Array, role = .Value}) {
					p.err = seg.b.err
					return
				}
			case '"':
				pos += 1
				lo := pos
				for pos < end && src[pos] != '"' {
					pos += 1
				}
				if pos >= end {
					p.err = tape.Fault{at = end, rules = &MOCK_RULES, kind = .Truncated}
					if !last {
						build.part_cut_short(p)
					}
					return
				}
				tok := tape.Token{lo = lo, n = u32(pos - lo), kind = .String, role = .Value, spelling = tape.SPELLING_QUOTED}
				pos += 1
				expect = after_value(stack[:], sp, pos, p)
				if !emit(seg, tok) {
					p.err = seg.b.err
					return
				}
			case 't':
				if pos + 4 > end || string(src[pos:pos + 4]) != "true" {
					p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
					return
				}
				tok := tape.Token{lo = pos, n = 4, kind = .True, role = .Value}
				pos += 4
				expect = after_value(stack[:], sp, pos, p)
				if !emit(seg, tok) {
					p.err = seg.b.err
					return
				}
			case 'f':
				if pos + 5 > end || string(src[pos:pos + 5]) != "false" {
					p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
					return
				}
				tok := tape.Token{lo = pos, n = 5, kind = .False, role = .Value}
				pos += 5
				expect = after_value(stack[:], sp, pos, p)
				if !emit(seg, tok) {
					p.err = seg.b.err
					return
				}
			case 'n':
				if pos + 4 > end || string(src[pos:pos + 4]) != "null" {
					p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
					return
				}
				tok := tape.Token{lo = pos, n = 4, kind = .Null, role = .Value}
				pos += 4
				expect = after_value(stack[:], sp, pos, p)
				if !emit(seg, tok) {
					p.err = seg.b.err
					return
				}
			case '-', '0' ..= '9':
				lo := pos
				if src[pos] == '-' {
					pos += 1
				}
				digits := pos
				for pos < end && src[pos] >= '0' && src[pos] <= '9' {
					pos += 1
				}
				if pos == digits {
					p.err = tape.Fault{at = lo, rules = &MOCK_RULES, kind = .Bad_Number}
					return
				}
				tok := tape.Token{lo = lo, n = u32(pos - lo), kind = .Number, role = .Value}
				expect = after_value(stack[:], sp, pos, p)
				if !emit(seg, tok) {
					p.err = seg.b.err
					return
				}
			case:
				p.err = tape.Fault{at = pos, rules = &MOCK_RULES, kind = .Bad_Char}
				return
			}

		case .Done:
		}
	}
}

// `parts_opens`, `part_cut_short`, and `parts_validate` (multi-thread runner, middle fault, astray, and OOM fallback).
@(test)
parts_opens_cut_short_and_validate :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `parts_opens` slices `opens` out of `kinds`.
	kinds := [?]tape.Kind{.Object, .Object, .Array}
	ps := [?]build.Part{
		{from = 0, to = 10, opens_at = 0, opens_n = 0},
		{from = 10, to = 20, opens_at = 0, opens_n = 1},
		{from = 20, to = 30, opens_at = 1, opens_n = 2},
	}
	build.parts_opens(ps[:], kinds[:])
	testing.expect_value(t, len(ps[0].opens), 0)
	testing.expect_value(t, len(ps[1].opens), 1)
	testing.expect_value(t, ps[1].opens[0], tape.Kind.Object)
	testing.expect_value(t, len(ps[2].opens), 2)
	testing.expect_value(t, ps[2].opens[0], tape.Kind.Object)
	testing.expect_value(t, ps[2].opens[1], tape.Kind.Array)

	// 2. `part_cut_short`: `.Truncated` at `p.to` clears `err`; `err == nil` marks `astray`; other fault stays.
	p1 := build.Part{to = 12, err = tape.Fault{at = 12, kind = .Truncated}}
	build.part_cut_short(&p1)
	testing.expect(t, p1.err == nil && !p1.astray)

	p2 := build.Part{to = 12, err = nil}
	build.part_cut_short(&p2)
	testing.expect(t, p2.err == nil && p2.astray)

	p3 := build.Part{to = 12, err = tape.Fault{at = 8, kind = .Bad_Char}}
	build.part_cut_short(&p3)
	_, p3_fault := p3.err.(tape.Fault)
	testing.expect(t, p3_fault && !p3.astray)

	// 3. `parts_validate`: empty parts, multi-part success with threaded runner, middle fault, astray, and OOM fallback.
	mr: Mock_Runner
	runner := mock_runner_init(&mr, 2)
	src := transmute([]u8)string("0123456789")

	_, empty_done := build.parts_validate(src, nil, {runner = &runner}, nil, proc(s: []u8, pts: []build.Part, k: int, opts: tape.Options, data: rawptr) {})
	testing.expect(t, !empty_done)

	ok_parts := [3]build.Part{{from = 0, to = 3}, {from = 3, to = 7}, {from = 7, to = 10}}
	val_ok, done_ok := build.parts_validate(src, ok_parts[:], {runner = &runner}, nil, proc(s: []u8, pts: []build.Part, k: int, opts: tape.Options, data: rawptr) {
		_, _, _ = s, opts, data
		pts[k].err = nil
	})
	testing.expect(t, done_ok && val_ok == nil && mr.starts >= 1 && mr.finishes == mr.starts)

	fault_parts := [3]build.Part{{from = 0, to = 3}, {from = 3, to = 7}, {from = 7, to = 10}}
	val_f, done_f := build.parts_validate(src, fault_parts[:], {runner = &runner}, nil, proc(s: []u8, pts: []build.Part, k: int, opts: tape.Options, data: rawptr) {
		_, _, _ = s, opts, data
		if k == 1 {
			pts[k].err = tape.Fault{at = 5, rules = &MOCK_RULES, kind = .Bad_Char}
		}
	})
	f, is_f := val_f.(tape.Fault)
	testing.expect(t, done_f && is_f && f.at == 5)

	oom_parts := [2]build.Part{{from = 0, to = 5}, {from = 5, to = 10}}
	val_oom, done_oom := build.parts_validate(src, oom_parts[:], {runner = &runner}, nil, proc(s: []u8, pts: []build.Part, k: int, opts: tape.Options, data: rawptr) {
		_, _, _ = s, opts, data
		if k == 1 {
			pts[k].err = runtime.Allocator_Error.Out_Of_Memory
		}
	})
	testing.expect(t, !done_oom && val_oom == nil)
}

// `segments.odin`: multi-segment `parts_build` with nested containers crossing 3 seams, inline comment right at seam
// start (`s.before`), foot comment past root close (`tape.ROOT`), and wide container (`> tape.MAX_CHILDREN`) split
// across a seam, tested on both 1-thread and multi-thread `tape.Runner` and compared node-for-node to single-thread build.
@(test)
segments_join_nested_facts_and_wide :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Nested text with leading comment, tag, and trailing foot comment past root close:
	//   Part 0: `/*head*/{"outer":{"a":[1,`
	//   Part 1: `2,3],"b":@t [4,`
	//   Part 2: `5]},"tail":true}!root_foot!`
	part0 :: `/*head*/{"outer":{"a":[1,`
	part1 :: `2,3],"b":@t [4,`
	part2 :: `5]},"tail":true}!root_foot!`
	text :: part0 + part1 + part2
	src := transmute([]u8)string(text)

	ref, rerr := mock_build_doc(text, {}, facts = true)
	testing.expect_value(t, rerr, nil)
	defer tape.destroy(&ref)

	mr: Mock_Runner
	runner := mock_runner_init(&mr, 2)
	runners := [2]^tape.Runner{nil, &runner}
	for run in runners {
		kinds := [?]tape.Kind{
			.Object, .Object, .Array, // open at start of part 1
			.Object, .Object, .Array, // open at start of part 2 (different inner array `"b"`!)
		}
		parts := [3]build.Part{
			{from = 0, to = len(part0), opens_at = 0, opens_n = 0, levels = 8, nodes = 16, comments = 4},
			{from = len(part0), to = len(part0) + len(part1), opens_at = 0, opens_n = 3, levels = 8, nodes = 16, comments = 4},
			{from = len(part0) + len(part1), to = len(text), opens_at = 3, opens_n = 3, levels = 8, nodes = 16, comments = 4},
		}
		build.parts_opens(parts[:], kinds[:])

		doc, err, built := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, parts[:], {runner = run}, 0, context.allocator, context.allocator, seam_part_walk, nil, nil)
		testing.expectf(t, built && err == nil, "runner=%v built=%v err=%v", run != nil, built, err)
		defer tape.destroy(&doc)

		testing.expect_value(t, len(doc.nodes), len(ref.nodes))
		testing.expect_value(t, doc.root_close, ref.root_close)
		testing.expect_value(t, doc.present, ref.present)
		testing.expect_value(t, len(doc.facts), len(ref.facts))
		for n, i in ref.nodes {
			testing.expectf(t, doc.nodes[i] == n, "node %d mismatch: got %v want %v", i, doc.nodes[i], n)
		}
		for f, i in ref.facts {
			testing.expectf(t, doc.facts[i] == f, "fact %d mismatch: got %v want %v", i, doc.facts[i], f)
		}
	}

	// Inline comment right at the start of a segment attaches to `s.before` (the value completed before the seam).
	inl_p0 :: `[1,`
	inl_p1 :: "//before_seam\n2]"
	inl_text :: inl_p0 + inl_p1
	inl_src := transmute([]u8)string(inl_text)
	inl_kinds := [1]tape.Kind{.Array}
	inl_parts := [2]build.Part{
		{from = 0, to = len(inl_p0), opens_at = 0, opens_n = 0, levels = 4, nodes = 4, comments = 2},
		{from = len(inl_p0), to = len(inl_text), opens_at = 0, opens_n = 1, levels = 4, nodes = 4, comments = 2},
	}
	build.parts_opens(inl_parts[:], inl_kinds[:])
	inl_doc, inl_err, inl_built := build.parts_build(inl_src, &MOCK_FMT, &MOCK_RULES, inl_parts[:], {}, 0, context.allocator, context.allocator, seam_part_walk, nil, nil)
	testing.expect(t, inl_built && inl_err == nil)
	defer tape.destroy(&inl_doc)
	testing.expect_value(t, len(inl_doc.facts), 1)
	testing.expect_value(t, inl_doc.facts[0].kind, tape.Fact_Kind.Comment_Inline)
	testing.expect_value(t, inl_doc.facts[0].node, tape.Node_Index(1)) // attached to node `1` before the seam!

	// Wide container (`> tape.MAX_CHILDREN` = 8191): build `[0,1,...,8199]` split across 2 segments so `b.counts`
	// and `segments_join` cross-seam child-count summation + `doc.counts` are exercised!
	WIDE_N :: int(tape.MAX_CHILDREN) + 9
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	split_at := 0
	for i in 0 ..< WIDE_N {
		if i > 0 {
			strings.write_byte(&sb, ',')
			if i == WIDE_N / 2 {
				split_at = strings.builder_len(sb)
			}
		}
		fmt.sbprintf(&sb, "%d", i)
	}
	strings.write_byte(&sb, ']')
	wide_src := transmute([]u8)strings.to_string(sb)

	wide_kinds := [1]tape.Kind{.Array}
	wide_parts := [2]build.Part{
		{from = 0, to = split_at, opens_at = 0, opens_n = 0, levels = 4, nodes = WIDE_N / 2 + 4},
		{from = split_at, to = len(wide_src), opens_at = 0, opens_n = 1, levels = 4, nodes = WIDE_N - WIDE_N / 2 + 4},
	}
	build.parts_opens(wide_parts[:], wide_kinds[:])
	wdoc, werr, wbuilt := build.parts_build(wide_src, &MOCK_FMT, &MOCK_RULES, wide_parts[:], {runner = &runner}, 0, context.allocator, context.allocator, seam_part_walk, nil, nil)
	testing.expect(t, wbuilt && werr == nil)
	defer tape.destroy(&wdoc)
	testing.expect_value(t, len(wdoc.nodes), WIDE_N + 1)
	testing.expect_value(t, wdoc.nodes[0].spelling & tape.MAX_CHILDREN, tape.MAX_CHILDREN)
	testing.expect_value(t, len(wdoc.counts), 1)
	testing.expect_value(t, wdoc.counts[0].node, tape.ROOT)
	testing.expect_value(t, wdoc.counts[0].count, u32(WIDE_N))
}

// `segments_dups` (via `parts_build` with `finish == nil`): duplicate keys crossing seams for BOTH small crossing
// count (`<= len(Small_Crossing{})`) and large bucketed crossing count (larger, exercising `DUP_BUCKETS` scatter + parallel
// `dup_check_buckets`), plus whole-segment object duplicates, across `.Last`, `.First`, `.Refuse`, `.All`, `.Default`.
@(test)
segments_dups_policies_small_and_bucketed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	mr: Mock_Runner
	runner := mock_runner_init(&mr, 3)

	// 1. Small crossing count (`<= 32` keys) across 3 segments, plus a whole-segment nested object with its own dup.
	s0 :: `{"a":1,"nested":{"x":1,"x":2},"b":2,`
	s1 :: `"a":10,"c":3,`
	s2 :: `"b":20,"a":100}`
	small_text :: s0 + s1 + s2
	small_src := transmute([]u8)string(small_text)

	for dups in ([5]tape.Duplicates{.Last, .First, .Refuse, .All, .Default}) {
		ref, rerr := mock_build_doc(small_text, {dups = dups})
		defer tape.destroy(&ref)

		kinds := [2]tape.Kind{.Object, .Object}
		parts := [3]build.Part{
			{from = 0, to = len(s0), opens_at = 0, opens_n = 0, levels = 6, nodes = 32},
			{from = len(s0), to = len(s0) + len(s1), opens_at = 0, opens_n = 1, levels = 6, nodes = 32},
			{from = len(s0) + len(s1), to = len(small_text), opens_at = 1, opens_n = 1, levels = 6, nodes = 32},
		}
		build.parts_opens(parts[:], kinds[:])
		doc, err, built := build.parts_build(small_src, &MOCK_FMT, &MOCK_RULES, parts[:], {dups = dups, runner = &runner}, 0, context.allocator, context.allocator, seam_part_walk, nil, nil)
		defer tape.destroy(&doc)

		testing.expectf(t, built, "small dups=%v must build", dups)
		if dups == .Refuse {
			rf, r_ok := rerr.(tape.Fault)
			df, d_ok := err.(tape.Fault)
			testing.expectf(t, r_ok && d_ok && df.kind == .Duplicate_Key && df.at == rf.at, "refuse mismatch: got %v want %v", err, rerr)
		} else {
			testing.expectf(t, err == nil && rerr == nil, "dups=%v err=%v", dups, err)
			testing.expect_value(t, len(doc.nodes), len(ref.nodes))
			for n, i in ref.nodes {
				testing.expectf(t, doc.nodes[i] == n, "small dups=%v node %d: got %v want %v", dups, i, doc.nodes[i], n)
			}
		}
	}

	// 2. Large crossing count (`> 64` keys across 3 segments -> hits `DUP_BUCKETS` scatter + parallel `dup_check_buckets`).
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	cut1, cut2 := 0, 0
	for i in 0 ..< 80 {
		if i > 0 {
			strings.write_byte(&sb, ',')
			if i == 25 {
				cut1 = strings.builder_len(sb)
			} else if i == 55 {
				cut2 = strings.builder_len(sb)
			}
		}
		// Repeat keys `k0..k19` across all 3 segments so duplicates cross every seam and hash bucket.
		fmt.sbprintf(&sb, `"k%d":%d`, i % 20, i)
	}
	strings.write_byte(&sb, '}')
	big_text := strings.to_string(sb)
	big_src := transmute([]u8)big_text

	for dups in ([4]tape.Duplicates{.Last, .First, .Refuse, .All}) {
		ref, rerr := mock_build_doc(big_text, {dups = dups})
		defer tape.destroy(&ref)

		kinds := [2]tape.Kind{.Object, .Object}
		parts := [3]build.Part{
			{from = 0, to = cut1, opens_at = 0, opens_n = 0, levels = 4, nodes = 64},
			{from = cut1, to = cut2, opens_at = 0, opens_n = 1, levels = 4, nodes = 70},
			{from = cut2, to = len(big_text), opens_at = 1, opens_n = 1, levels = 4, nodes = 64},
		}
		build.parts_opens(parts[:], kinds[:])
		doc, err, built := build.parts_build(big_src, &MOCK_FMT, &MOCK_RULES, parts[:], {dups = dups, runner = &runner}, 0, context.allocator, context.allocator, seam_part_walk, nil, nil)
		defer tape.destroy(&doc)

		testing.expectf(t, built, "bucketed dups=%v must build", dups)
		if dups == .Refuse {
			rf, r_ok := rerr.(tape.Fault)
			df, d_ok := err.(tape.Fault)
			testing.expectf(t, r_ok && d_ok && df.kind == .Duplicate_Key && df.at == rf.at, "bucketed refuse mismatch: got %v want %v", err, rerr)
		} else {
			testing.expectf(t, err == nil && rerr == nil, "bucketed dups=%v err=%v", dups, err)
			testing.expect_value(t, len(doc.nodes), len(ref.nodes))
			for n, i in ref.nodes {
				testing.expectf(t, doc.nodes[i] == n, "bucketed dups=%v node %d mismatch", dups, i)
			}
		}
	}
}

// `segments.odin` & `parts.odin` error/fallback paths: mismatched seam depth/kind, unclosed container, `astray`,
// `Budget.steps` across segments, fault under `.Last` vs `.Refuse`, `finish` fault vs OOM, and `nil_allocator`/budget OOM.
@(test)
segments_errors_steps_mismatches_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`[1,[2,3],[4,5]]`)

	// 1. Mismatched seam kind (part 0 leaves `.Array` open, part 1 claims `.Object` and closes cleanly) -> `segments_join` rejects (`built = false`, 0 leaks).
	mismatch_walk :: proc(s: []u8, ps: []build.Part, k: int, seg: ^build.Segment, opts: tape.Options, data: rawptr) {
		_, _, _ = s, opts, data
		if k == 0 {
			seg.regs, _ = build.builder_hook(&seg.b, seg.regs, {lo = 0, n = 1, kind = .Array, role = .Value})
			seg.regs, _ = build.builder_hook(&seg.b, seg.regs, {lo = 1, n = 1, kind = .Number, role = .Value})
			ps[k].err = nil
		} else {
			for _ in 0 ..< len(ps[k].opens) {
				seg.regs, _ = build.builder_hook(&seg.b, seg.regs, {lo = u64(ps[k].to - 1), n = 1, kind = .End, role = .Value})
			}
			ps[k].close = u64(ps[k].to)
			ps[k].err = nil
		}
	}
	bad_kinds := [1]tape.Kind{.Object}
	bad_parts := [2]build.Part{
		{from = 0, to = 3, opens_at = 0, opens_n = 0, levels = 4, nodes = 8},
		{from = 3, to = len(src), opens_at = 0, opens_n = 1, levels = 4, nodes = 16},
	}
	build.parts_opens(bad_parts[:], bad_kinds[:])
	d1, e1, b1 := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, bad_parts[:], {}, 0, context.allocator, context.allocator, mismatch_walk, nil, nil)
	tape.destroy(&d1)
	testing.expect(t, !b1 && e1 == nil)

	// 2. Mismatched seam depth (part 0 leaves depth 1, part 1 claims depth 2) -> `segments_join` rejects (`built = false`, 0 leaks).
	bad_depth_kinds := [2]tape.Kind{.Array, .Array}
	bad_depth_parts := [2]build.Part{
		{from = 0, to = 3, opens_at = 0, opens_n = 0, levels = 4, nodes = 8},
		{from = 3, to = len(src), opens_at = 0, opens_n = 2, levels = 4, nodes = 16},
	}
	build.parts_opens(bad_depth_parts[:], bad_depth_kinds[:])
	d2, e2, b2 := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, bad_depth_parts[:], {}, 0, context.allocator, context.allocator, mismatch_walk, nil, nil)
	tape.destroy(&d2)
	testing.expect(t, !b2 && e2 == nil)

	// 3. `Budget.steps` exceeded across segments -> returns `Exceeded{kind = .Steps}` at container `lo + opened`, `built = true`.
	ok_kinds := [1]tape.Kind{.Array}
	ok_parts := [2]build.Part{
		{from = 0, to = 3, opens_at = 0, opens_n = 0, levels = 4, nodes = 8},
		{from = 3, to = len(src), opens_at = 0, opens_n = 1, levels = 4, nodes = 16},
	}
	build.parts_opens(ok_parts[:], ok_kinds[:])
	d3, e3, b3 := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, ok_parts[:], {budget = {steps = 2}}, 1, context.allocator, context.allocator, seam_part_walk, nil, nil)
	tape.destroy(&d3)
	exc3, is_exc3 := e3.(tape.Exceeded)
	testing.expect(t, b3 && is_exc3 && exc3.kind == .Steps && exc3.at == 10) // `[4,5]` opens at offset 9, + opened(1) = 10

	// 4. Fault in second part under `.Last` returns fault (`built = true`), under `.Refuse` falls back (`built = false`).
	bad_src := transmute([]u8)string(`[1,?]`)
	fp := [2]build.Part{
		{from = 0, to = 3, opens_at = 0, opens_n = 0, levels = 4, nodes = 8},
		{from = 3, to = len(bad_src), opens_at = 0, opens_n = 1, levels = 4, nodes = 8},
	}
	build.parts_opens(fp[:], ok_kinds[:])
	d4, e4, b4 := build.parts_build(bad_src, &MOCK_FMT, &MOCK_RULES, fp[:], {dups = .Last}, 0, context.allocator, context.allocator, seam_part_walk, nil, nil)
	tape.destroy(&d4)
	_, is_f4 := e4.(tape.Fault)
	testing.expect(t, b4 && is_f4)

	fp2 := [2]build.Part{
		{from = 0, to = 3, opens_at = 0, opens_n = 0, levels = 4, nodes = 8},
		{from = 3, to = len(bad_src), opens_at = 0, opens_n = 1, levels = 4, nodes = 8},
	}
	build.parts_opens(fp2[:], ok_kinds[:])
	d5, e5, b5 := build.parts_build(bad_src, &MOCK_FMT, &MOCK_RULES, fp2[:], {dups = .Refuse}, 0, context.allocator, context.allocator, seam_part_walk, nil, nil)
	tape.destroy(&d5)
	testing.expect(t, !b5 && e5 == nil)

	// 5. `finish` callback returning fault (`built = true`) vs `Allocator_Error` (`built = false`).
	finish_fault :: proc(doc: ^tape.Document, segs: []build.Segment, opts: tape.Options, data: rawptr) -> tape.Error {
		_, _, _, _ = doc, segs, opts, data
		return tape.Fault{at = 2, rules = &MOCK_RULES, kind = .Bad_Char}
	}
	finish_oom :: proc(doc: ^tape.Document, segs: []build.Segment, opts: tape.Options, data: rawptr) -> tape.Error {
		_, _, _, _ = doc, segs, opts, data
		return runtime.Allocator_Error.Out_Of_Memory
	}
	build.parts_opens(ok_parts[:], ok_kinds[:])
	d6, e6, b6 := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, ok_parts[:], {}, 0, context.allocator, context.allocator, seam_part_walk, finish_fault, nil)
	tape.destroy(&d6)
	_, is_f6 := e6.(tape.Fault)
	testing.expect(t, b6 && is_f6)

	build.parts_opens(ok_parts[:], ok_kinds[:])
	d7, e7, b7 := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, ok_parts[:], {}, 0, context.allocator, context.allocator, seam_part_walk, finish_oom, nil)
	tape.destroy(&d7)
	testing.expect(t, !b7 && e7 == nil)

	// 6. `nil_allocator` OOM in `parts_build` and tight `Memory_Budget` OOM inside `segments_dups` -> clean fallback, 0 leaks.
	d8, e8, b8 := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, ok_parts[:], {}, 0, mem.nil_allocator(), mem.nil_allocator(), seam_part_walk, nil, nil)
	tape.destroy(&d8)
	testing.expect(t, !b8 && e8 == nil)

	// Tight memory budget that allows rooms to allocate, then triggers OOM inside `segments_dups` (`dup_scan_part`/`dup_check_buckets`).
	obj_src := transmute([]u8)string(`{"a":1,"b":2,"c":3,"a":4}`)
	obj_kinds := [1]tape.Kind{.Object}
	obj_parts := [2]build.Part{
		{from = 0, to = 13, opens_at = 0, opens_n = 0, levels = 4, nodes = 8},
		{from = 13, to = len(obj_src), opens_at = 0, opens_n = 1, levels = 4, nodes = 8},
	}
	build.parts_opens(obj_parts[:], obj_kinds[:])
	for limit in ([4]u64{16, 128, 320, 480}) {
		m := hook.Memory_Budget{backing = context.allocator, limit = limit}
		a := hook.memory_budget(&m)
		dm, em, bm := build.parts_build(obj_src, &MOCK_FMT, &MOCK_RULES, obj_parts[:], {dups = .Last}, 0, a, a, seam_part_walk, nil, nil)
		tape.destroy(&dm)
		testing.expect(t, !bm || em == nil)
	}
}

// Parallel `parts_build` / `segments_join` (`segment_facts`) with a trailing `.Instruction` past root must reclassify
// it to `.Instruction_Foot` in `doc.present` without retaining a stale `.Instruction` bit.
@(test)
segments_join_trailing_instruction_present :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string(`[1,2]<?pi?>`)
	walk_pi :: proc(src: []u8, parts: []build.Part, k: int, seg: ^build.Segment, opts: tape.Options, data: rawptr) {
		_, _ = opts, data
		p := &parts[k]
		if k == 0 {
			seg.regs, _ = build.builder_hook_facts(&seg.b, seg.regs, {lo = 0, n = 1, kind = .Array, role = .Value})
			seg.regs, _ = build.builder_hook_facts(&seg.b, seg.regs, {lo = 1, n = 1, kind = .Number, role = .Value})
		} else {
			seg.regs, _ = build.builder_hook_facts(&seg.b, seg.regs, {lo = 3, n = 1, kind = .Number, role = .Value})
			seg.regs, _ = build.builder_hook_facts(&seg.b, seg.regs, {lo = 4, n = 1, kind = .End, role = .Value})
			seg.regs, _ = build.builder_hook_facts(&seg.b, seg.regs, {lo = 5, n = 6, kind = .String, role = .Instruction})
			p.close = 5
		}
		_ = src
	}
	kinds := [1]tape.Kind{.Array}
	parts := [2]build.Part{
		{from = 0, to = 3, opens_at = 0, opens_n = 0, levels = 4, nodes = 4, comments = 0},
		{from = 3, to = len(src), opens_at = 0, opens_n = 1, levels = 4, nodes = 4, comments = 1},
	}
	build.parts_opens(parts[:], kinds[:])
	doc, err, built := build.parts_build(src, &MOCK_FMT, &MOCK_RULES, parts[:], {}, 0, context.allocator, context.allocator, walk_pi, nil, nil)
	testing.expect(t, built && err == nil)
	defer tape.destroy(&doc)
	testing.expect_value(t, len(doc.facts), 1)
	testing.expect_value(t, doc.facts[0].kind, tape.Fact_Kind.Instruction_Foot)
	testing.expect(t, .Instruction_Foot in doc.present)
	testing.expect(t, .Instruction not_in doc.present)
}
