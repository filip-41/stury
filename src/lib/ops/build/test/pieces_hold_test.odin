package build_test

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import mw "stury:testkit/mock_walk"
import testkit "stury:testkit/util"

// Synthetic streaming piece-by-piece walker for testing `piece_reads.odin` and `hold.odin`
// with zero format-package imports.

@(private = "file")
Stream_Expect :: enum u8 {
	Value,
	Key_Or_End,
	Colon,
	Obj_Sep_Or_End,
	Arr_First_Or_End,
	Arr_Sep_Or_End,
	Done,
}

@(private = "file")
Stream_Piece :: struct {
	using state: hook.Piece_State,
	pos:         u64,
	expect:      Stream_Expect,
	containers:  [dynamic]tape.Kind,
	nest_open:   int,
	root_close:  u64,
	stopped:     bool,
}

@(private = "file")
stream_piece_release :: proc(p: ^tape.Pieces) {
	s := (^Stream_Piece)(p.state)
	delete(s.containers)
	hook.piece_release(p)
}

@(private = "file")
stream_emit :: proc "contextless" (
	s: ^Stream_Piece,
	h: ^$H,
	regs: ^hook.Regs,
	ctx: ^runtime.Context,
	t: tape.Token,
	$on: proc "contextless" (h: ^H, regs: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (ok: bool, res: hook.Walk_Result) {
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)

	// Track `Piece_State.opened` for `Pieces.open`.
	if t.role <= .Key {
		if opens || t.kind == .End {
			refused := false
			if !hook.piece_track_container(ctx, &s.state, &refused, t) {
				return false, hook.walk_result(t.lo, hook.WALK_NO_MEMORY)
			}
		} else {
			_ = hook.piece_track_scalar(&s.state, t)
		}
	}

	ok, res = mw.emit(nil, h, regs, &s.nest, &s.nest_open, t, on)
	if !ok {
		s.stopped = true
	}
	return
}

@(private = "file")
stream_after_value :: proc "contextless" (s: ^Stream_Piece) {
	if len(s.containers) == 0 {
		s.expect = .Done
		s.root_close = s.pos
	} else if s.containers[len(s.containers) - 1] == .Object {
		s.expect = .Obj_Sep_Or_End
	} else {
		s.expect = .Arr_Sep_Or_End
	}
}

// Resumable streaming walker over our mock JSON-like grammar (plus `~` for an unquoted 0-byte string token).
@(private = "file")
stream_walk :: proc(
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, regs: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	format: ^tape.Format,
) -> (u64, tape.Error, bool) {
	_ = allocator
	p := opts.pieces
	s, text, to, berr := hook.piece_begin(p, Stream_Piece, stream_piece_release, src)
	if berr != nil {
		return 0, berr, false
	}
	if !s.started {
		s.started = true
		lists := hook.piece_lists(p)
		s.containers.allocator = lists
		s.opened.allocator = lists
		s.names.allocator = lists
		s.steps_buf.allocator = lists
	}
	more := !p.last

	need_more :: proc(p: ^tape.Pieces, s: ^Stream_Piece, regs: ^hook.Regs, text: []u8, to: u64, format: ^tape.Format) -> (u64, tape.Error, bool) {
		s.regs = regs^
		if e := hook.piece_path(p, text, format); e != nil {
			p.more, p.open = false, nil
			return 0, e, false
		}
		p.more, p.at, p.keep = true, to, s.pos
		return 0, nil, false
	}

	fail_walk :: proc(p: ^tape.Pieces, res: hook.Walk_Result) -> (u64, tape.Error, bool) {
		p.more, p.open = false, nil
		at, err, _ := hook.walk_error(res, &MOCK_RULES)
		return at, err, false
	}

	fault_at :: proc(p: ^tape.Pieces, at: u64, kind: tape.Fault_Kind) -> (u64, tape.Error, bool) {
		p.more, p.open = false, nil
		return at, tape.Fault{at = at, rules = &MOCK_RULES, kind = kind}, false
	}

	close_container :: proc(p: ^tape.Pieces, s: ^Stream_Piece, h: ^H, regs: ^hook.Regs, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, regs: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (u64, tape.Error, bool, bool) {
		close_lo := s.pos
		s.pos += 1
		pop(&s.containers)
		if ok, res := stream_emit(s, h, regs, ctx, {lo = close_lo, n = 1, kind = .End, role = .Value}, on); !ok {
			at, err, tol := fail_walk(p, res)
			return at, err, tol, false
		}
		stream_after_value(s)
		return 0, nil, false, true
	}

	open_container :: proc(p: ^tape.Pieces, s: ^Stream_Piece, h: ^H, regs: ^hook.Regs, ctx: ^runtime.Context, kind: tape.Kind, exp: Stream_Expect, $on: proc "contextless" (h: ^H, regs: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (u64, tape.Error, bool, bool) {
		if _, aerr := append(&s.containers, kind); aerr != nil {
			p.more, p.open = false, nil
			return s.pos, aerr, false, false
		}
		open_lo := s.pos
		s.pos += 1
		s.expect = exp
		if ok, res := stream_emit(s, h, regs, ctx, {lo = open_lo, n = 1, kind = kind, role = .Value}, on); !ok {
			at, err, tol := fail_walk(p, res)
			return at, err, tol, false
		}
		return 0, nil, false, true
	}

	scan_quoted :: proc(p: ^tape.Pieces, s: ^Stream_Piece, regs: ^hook.Regs, text: []u8, to: u64, more: bool, role: tape.Role, format: ^tape.Format) -> (tape.Token, u64, tape.Error, bool, bool) {
		q := s.pos + 1
		for q < to && text[q] != '"' {
			q += 1
		}
		if q >= to {
			if more {
				at, err, tol := need_more(p, s, regs, text, to, format)
				return {}, at, err, tol, false
			}
			at, err, tol := fault_at(p, to, .Truncated)
			return {}, at, err, tol, false
		}
		tok := tape.Token{lo = s.pos + 1, n = u32(q - (s.pos + 1)), kind = .String, role = role, spelling = tape.SPELLING_QUOTED}
		s.pos = q + 1
		return tok, 0, nil, false, true
	}

	match_lit :: proc(p: ^tape.Pieces, s: ^Stream_Piece, regs: ^hook.Regs, text: []u8, to: u64, more: bool, lit: string, kind: tape.Kind, format: ^tape.Format) -> (tape.Token, u64, tape.Error, bool, bool) {
		n := u64(len(lit))
		if s.pos + n > to {
			if more {
				at, err, tol := need_more(p, s, regs, text, to, format)
				return {}, at, err, tol, false
			}
			at, err, tol := fault_at(p, s.pos, .Bad_Char)
			return {}, at, err, tol, false
		}
		if string(text[s.pos:s.pos + n]) != lit {
			at, err, tol := fault_at(p, s.pos, .Bad_Char)
			return {}, at, err, tol, false
		}
		tok := tape.Token{lo = s.pos, n = u32(n), kind = kind, role = .Value}
		s.pos += n
		stream_after_value(s)
		return tok, 0, nil, false, true
	}

	for {
		// Skip whitespace and optional facts (`/*...*/`, `@tag`, `!foot!`, `//inline\n`).
		for {
			for s.pos < to && kernel.is_ws(text[s.pos]) {
				s.pos += 1
			}
			if s.pos >= to {
				break
			}
			c := text[s.pos]
			if c == '/' {
				if s.pos + 1 >= to {
					if more { return need_more(p, s, regs, text, to, format) }
					return fault_at(p, s.pos, .Bad_Char)
				}
				if text[s.pos + 1] == '*' {
					q := s.pos + 2
					for q + 1 < to && !(text[q] == '*' && text[q + 1] == '/') {
						q += 1
					}
					if q + 1 >= to {
						if more { return need_more(p, s, regs, text, to, format) }
						return fault_at(p, to, .Truncated)
					}
					tok := tape.Token{lo = s.pos + 2, n = u32(q - (s.pos + 2)), kind = .Plain, role = .Comment}
					s.pos = q + 2
					if ok, res := stream_emit(s, h, regs, ctx, tok, on); !ok {
						return fail_walk(p, res)
					}
					continue
				}
				if text[s.pos + 1] == '/' {
					q := s.pos + 2
					for q < to && text[q] != '\n' {
						q += 1
					}
					if q >= to && more {
						return need_more(p, s, regs, text, to, format)
					}
					tok := tape.Token{lo = s.pos + 2, n = u32(q - (s.pos + 2)), kind = .Plain, role = .Comment_Inline}
					s.pos = q + 1 if q < to else q
					if ok, res := stream_emit(s, h, regs, ctx, tok, on); !ok {
						return fail_walk(p, res)
					}
					continue
				}
			}
			if c == '@' {
				q := s.pos + 1
				for q < to && mock_is_ident(text[q]) {
					q += 1
				}
				if q >= to && more {
					return need_more(p, s, regs, text, to, format)
				}
				tok := tape.Token{lo = s.pos + 1, n = u32(q - (s.pos + 1)), kind = .Plain, role = .Tag}
				s.pos = q
				if ok, res := stream_emit(s, h, regs, ctx, tok, on); !ok {
					return fail_walk(p, res)
				}
				continue
			}
			if c == '!' {
				q := s.pos + 1
				for q < to && text[q] != '!' {
					q += 1
				}
				if q >= to {
					if more { return need_more(p, s, regs, text, to, format) }
					return fault_at(p, to, .Truncated)
				}
				tok := tape.Token{lo = s.pos + 1, n = u32(q - (s.pos + 1)), kind = .Plain, role = .Comment_Foot}
				s.pos = q + 1
				if ok, res := stream_emit(s, h, regs, ctx, tok, on); !ok {
					return fail_walk(p, res)
				}
				continue
			}
			break
		}

		if s.expect == .Done {
			if s.pos < to {
				return fault_at(p, s.pos, .Bad_Char)
			}
			if more {
				return need_more(p, s, regs, text, to, format)
			}
			p.more, p.open = false, nil
			return s.root_close, nil, false
		}

		if s.pos >= to {
			if more { return need_more(p, s, regs, text, to, format) }
			return fault_at(p, to, .Truncated)
		}

		c := text[s.pos]
		switch s.expect {
		case .Key_Or_End:
			if c == '}' {
				at, err, tol, ok := close_container(p, s, h, regs, ctx, on)
				if !ok {
					return at, err, tol
				}
				continue
			}
			if c != '"' {
				return fault_at(p, s.pos, .Bad_Char)
			}
			tok, at, err, tol, ok := scan_quoted(p, s, regs, text, to, more, .Key, format)
			if !ok {
				return at, err, tol
			}
			s.expect = .Colon
			if ok2, res := stream_emit(s, h, regs, ctx, tok, on); !ok2 {
				return fail_walk(p, res)
			}

		case .Colon:
			if c != ':' {
				return fault_at(p, s.pos, .Bad_Char)
			}
			s.pos += 1
			s.expect = .Value

		case .Obj_Sep_Or_End:
			if c == ',' {
				s.pos += 1
				s.expect = .Key_Or_End
			} else if c == '}' {
				if at, err, tol, ok := close_container(p, s, h, regs, ctx, on); !ok {
					return at, err, tol
				}
			} else {
				return fault_at(p, s.pos, .Bad_Char)
			}

		case .Arr_First_Or_End:
			if c == ']' {
				if at, err, tol, ok := close_container(p, s, h, regs, ctx, on); !ok {
					return at, err, tol
				}
			} else {
				s.expect = .Value
			}

		case .Arr_Sep_Or_End:
			if c == ',' {
				s.pos += 1
				s.expect = .Value
			} else if c == ']' {
				if at, err, tol, ok := close_container(p, s, h, regs, ctx, on); !ok {
					return at, err, tol
				}
			} else {
				return fault_at(p, s.pos, .Bad_Char)
			}

		case .Value:
			switch c {
			case '{':
				if at, err, tol, ok := open_container(p, s, h, regs, ctx, .Object, .Key_Or_End, on); !ok {
					return at, err, tol
				}
			case '[':
				if at, err, tol, ok := open_container(p, s, h, regs, ctx, .Array, .Arr_First_Or_End, on); !ok {
					return at, err, tol
				}
			case '"':
				tok, at, err, tol, ok := scan_quoted(p, s, regs, text, to, more, .Value, format)
				if !ok {
					return at, err, tol
				}
				stream_after_value(s)
				if ok2, res := stream_emit(s, h, regs, ctx, tok, on); !ok2 {
					return fail_walk(p, res)
				}
			case '~':
				// Synthetic 0-byte unquoted string (exercises `t.n == 0 && tail == 0` in `hold.odin`).
				tok := tape.Token{lo = s.pos, n = 0, kind = .String, role = .Value}
				s.pos += 1
				stream_after_value(s)
				if ok, res := stream_emit(s, h, regs, ctx, tok, on); !ok {
					return fail_walk(p, res)
				}
			case 't', 'f', 'n':
				lit := "true" if c == 't' else ("false" if c == 'f' else "null")
				kind := tape.Kind.True if c == 't' else (.False if c == 'f' else .Null)
				tok, at, err, tol, ok := match_lit(p, s, regs, text, to, more, lit, kind, format)
				if !ok {
					return at, err, tol
				}
				if ok2, res := stream_emit(s, h, regs, ctx, tok, on); !ok2 {
					return fail_walk(p, res)
				}
			case '-', '0' ..= '9':
				q := s.pos
				if text[q] == '-' {
					q += 1
				}
				digits := q
				for q < to && text[q] >= '0' && text[q] <= '9' {
					q += 1
				}
				if q >= to && more {
					return need_more(p, s, regs, text, to, format)
				}
				if q == digits {
					return fault_at(p, s.pos, .Bad_Number)
				}
				tok := tape.Token{lo = s.pos, n = u32(q - s.pos), kind = .Number, role = .Value}
				s.pos = q
				stream_after_value(s)
				if ok, res := stream_emit(s, h, regs, ctx, tok, on); !ok {
					return fail_walk(p, res)
				}
			case:
				return fault_at(p, s.pos, .Bad_Char)
			}

		case .Done:
		}
	}
}

@(private = "file")
stream_walk_validate :: proc(src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	return stream_walk(src, opts, h, regs, allocator, ctx, hook.no_hook, &MOCK_FMT)
}

@(private = "file")
stream_walk_build :: proc(src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	return stream_walk(src, opts, h, regs, allocator, ctx, build.builder_hook_facts, &MOCK_FMT)
}

@(private = "file")
stream_walk_scan :: proc(src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	return stream_walk(src, opts, h, regs, allocator, ctx, build.scanner_hook, &MOCK_NO_REWALK_FMT)
}

// Helper to feed `full` in chunks of `chunk` bytes (optionally inserting empty windows) while scrubbing dropped
// prefix bytes in a sliding copy buffer so any stale slice into old windows immediately corrupts reads.
piece_window_copy :: proc(full: []u8, from, end: u64, buf: ^[dynamic]u8) -> []u8 {
	for &b in buf^ {
		b = 0xAA
	}
	n := int(end - from)
	resize(buf, n)
	if n > 0 {
		copy(buf^[:n], full[from:end])
	}
	return buf^[:n]
}

// `read_validate_pieces`: 1-byte and multi-byte streaming, empty intermediate pieces, mid-stream faults,
// `Bad_Option{"dups"}`, `Piece_Gap`, `Budget.memory`, and `nil_allocator` OOM.
@(test)
piece_validate_streaming_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	full := transmute([]u8)string(`{"alpha":[1,true,false,null,"hi"],"beta":42}`)

	// 1. 1-byte streaming with empty intermediate windows and advancing `p.from`.
	p: tape.Pieces
	defer tape.destroy(&p)
	win: [dynamic]u8
	defer delete(win)
	pos := u64(0)
	step := 0
	for {
		if step % 3 == 1 && pos < u64(len(full)) {
			// Empty advance: no new bytes added.
			w := piece_window_copy(full, p.from, pos, &win)
			err := build.read_validate_pieces(w, &MOCK_FMT, {pieces = &p}, context.allocator, Stream_Piece, stream_walk_validate)
			testing.expect_value(t, err, nil)
			testing.expect(t, p.more)
			step += 1
			continue
		}
		if pos < u64(len(full)) {
			pos += 1
		}
		p.last = pos == u64(len(full))
		w := piece_window_copy(full, p.from, pos, &win)
		err := build.read_validate_pieces(w, &MOCK_FMT, {pieces = &p}, context.allocator, Stream_Piece, stream_walk_validate)
		testing.expect_value(t, err, nil)
		if !p.more {
			break
		}
		p.from = p.keep
		step += 1
	}
	testing.expect(t, !p.more)

	// 2. Error mid-stream stops cleanly with exact fault offset.
	bad := transmute([]u8)string(`{"ok":1,"bad":!unterminated`)
	p_bad: tape.Pieces
	defer tape.destroy(&p_bad)
	p_bad.last = false
	err_bad := build.read_validate_pieces(bad[:10], &MOCK_FMT, {pieces = &p_bad}, context.allocator, Stream_Piece, stream_walk_validate)
	testing.expect_value(t, err_bad, nil)
	testing.expect(t, p_bad.more)
	p_bad.from = p_bad.keep
	p_bad.last = true
	err_bad = build.read_validate_pieces(bad[p_bad.from:], &MOCK_FMT, {pieces = &p_bad}, context.allocator, Stream_Piece, stream_walk_validate)
	f_bad, is_fault := err_bad.(tape.Fault)
	testing.expect(t, is_fault && f_bad.kind == .Truncated && !p_bad.more)

	// 3. Refused `.Refuse` dups on format without `.Names_Ahead`.
	p_ref: tape.Pieces
	defer tape.destroy(&p_ref)
	p_ref.last = true
	err_ref := build.read_validate_pieces(full, &MOCK_FMT, {pieces = &p_ref, dups = .Refuse}, context.allocator, Stream_Piece, stream_walk_validate)
	bo, is_bo := err_ref.(tape.Bad_Option)
	testing.expect(t, is_bo && bo.option == "dups")

	// 4. `Piece_Gap` when window `from > keep`.
	p_gap := tape.Pieces{from = 5, keep = 2, at = 5, last = true}
	defer tape.destroy(&p_gap)
	err_gap := build.read_validate_pieces(full[5:], &MOCK_FMT, {pieces = &p_gap}, context.allocator, Stream_Piece, stream_walk_validate)
	_, is_gap := err_gap.(tape.Piece_Gap)
	testing.expect(t, is_gap)

	// 5. `nil_allocator` OOM on `p.allocator`.
	p_oom := tape.Pieces{allocator = mem.nil_allocator(), last = true}
	defer tape.destroy(&p_oom)
	err_oom := build.read_validate_pieces(full, &MOCK_FMT, {pieces = &p_oom}, mem.nil_allocator(), Stream_Piece, stream_walk_validate)
	testing.expect_value(t, err_oom, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
}

// `read_build_pieces`: multi-window build matching whole build, `so_far` snapshots (open container, trailing key drop,
// facts before/after cut, callback error, memory budget), calling again after done, early close, and OOM.
@(test)
piece_build_streaming_so_far_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := `/*head*/{"a":[1,2],"b":@t "hello"//inl` + "\n" + `,"a":99}`
	full := transmute([]u8)text

	whole, werr := mock_build_doc(text, {dups = .Last}, facts = true)
	testing.expect_value(t, werr, nil)
	defer tape.destroy(&whole)

	// 1. Multi-window streaming build with `so_far = true`, including a cut right after a trailing `.Key` (`"b"`).
	key_cut := u64(strings.index(text, `"b"`)) + 3 // right after `"b"`, before `:`
	cuts := [?]u64{0, 12, key_cut, key_cut + 5, u64(len(full))}
	p := tape.Pieces{so_far = true}
	defer tape.destroy(&p)
	final_doc: tape.Document
	defer tape.destroy(&final_doc)
	saw_trailing_key_cut := false
	for cut, i in cuts {
		p.last = i == len(cuts) - 1
		doc, err := build.read_build_pieces(full[:cut], &MOCK_FMT, &MOCK_RULES, {pieces = &p, dups = .Last}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups)
		testing.expectf(t, err == nil, "cut %d (%d): %v", i, cut, err)
		if p.more {
			testing.expect(t, .Cut in doc.flags)
			testing.expect_value(t, doc.root_close, cut)
			if cut == key_cut {
				// Trailing key `"b"` with no value yet must be dropped by `builder_so_far`.
				saw_trailing_key_cut = true
				for n in doc.nodes {
					if n.role == .Key {
						testing.expect(t, string(doc.src[n.lo:][:n.n]) != "b")
					}
				}
			}
			tape.destroy(&doc)
		} else {
			final_doc = doc
		}
	}
	testing.expect(t, saw_trailing_key_cut)
	testing.expect_value(t, len(final_doc.nodes), len(whole.nodes))
	testing.expect_value(t, len(final_doc.facts), len(whole.facts))
	for n, idx in whole.nodes {
		testing.expect_value(t, final_doc.nodes[idx], n)
	}

	// Calling `read_build_pieces` again after `done` (`s.started && s.hook == nil`) returns empty doc and nil error.
	again_doc, again_err := build.read_build_pieces(full, &MOCK_FMT, &MOCK_RULES, {pieces = &p}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups)
	testing.expect_value(t, again_err, nil)
	testing.expect_value(t, len(again_doc.nodes), 0)

	// 2. `so_far` callback returning an error destroys the snapshot without leaking.
	so_far_fail :: proc(doc: ^tape.Document, opts: tape.Options, rules: ^tape.Rules) -> tape.Error {
		_, _ = opts, rules
		tape.destroy(doc)
		return tape.Fault{at = 1, rules = &MOCK_RULES, kind = .Bad_Char}
	}
	p_sf := tape.Pieces{so_far = true}
	defer tape.destroy(&p_sf)
	sf_doc, sf_err := build.read_build_pieces(full[:14], &MOCK_FMT, &MOCK_RULES, {pieces = &p_sf}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups, so_far_fail)
	testing.expect_value(t, len(sf_doc.nodes), 0)
	_, sf_is_fault := sf_err.(tape.Fault)
	testing.expect(t, sf_is_fault && !p_sf.more && p_sf.open == nil)

	// 3. `so_far` under tight `Budget.memory` fails cleanly with `Exceeded{.Memory}`.
	p_sfb := tape.Pieces{so_far = true}
	defer tape.destroy(&p_sfb)
	sfb_doc, sfb_err := build.read_build_pieces(full[:18], &MOCK_FMT, &MOCK_RULES, {pieces = &p_sfb, budget = {memory = 48}}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups)
	tape.destroy(&sfb_doc)
	sfb_exc, sfb_is_exc := sfb_err.(tape.Exceeded)
	testing.expect(t, sfb_is_exc && sfb_exc.kind == .Memory)

	// 4. Mid-stream syntax error destroys builder cleanly; early `tape.destroy(&p)` calls `build_piece_free` cleanly.
	p_early: tape.Pieces
	d_e, e_e := build.read_build_pieces(full[:14], &MOCK_FMT, &MOCK_RULES, {pieces = &p_early}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups)
	testing.expect_value(t, e_e, nil)
	testing.expect(t, p_early.more && len(d_e.nodes) == 0)
	tape.destroy(&p_early) // must invoke `build_piece_free` with 0 leaks

	bad_src := transmute([]u8)string(`{"a":1,"b":?}`)
	p_err: tape.Pieces
	defer tape.destroy(&p_err)
	_, err1 := build.read_build_pieces(bad_src[:7], &MOCK_FMT, &MOCK_RULES, {pieces = &p_err}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups)
	testing.expect_value(t, err1, nil)
	p_err.last = true
	d_bad, err2 := build.read_build_pieces(bad_src, &MOCK_FMT, &MOCK_RULES, {pieces = &p_err}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups)
	tape.destroy(&d_bad)
	_, is_f := err2.(tape.Fault)
	testing.expect(t, is_f && !p_err.more)

	// 5. `nil_allocator` OOM on startup.
	p_oom := tape.Pieces{last = true}
	defer tape.destroy(&p_oom)
	d_oom, err_oom := build.read_build_pieces(full, &MOCK_FMT, &MOCK_RULES, {pieces = &p_oom}, mem.nil_allocator(), Stream_Piece, stream_walk_build, build.builder_finish_dups)
	tape.destroy(&d_oom)
	testing.expect_value(t, err_oom, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	// 6. C1: `builder_so_far` must not double-free `nodes`/`counts` when `resolve_wide_tags` fails.
	wtag_walk :: proc(src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
		_ = src
		p := opts.pieces
		regs^, _ = build.builder_hook_facts(h, regs^, {lo = 0, n = 11, kind = .Number, role = .Tag_Number})
		regs^, _ = build.builder_hook_facts(h, regs^, {lo = 11, n = 1, kind = .Number, role = .Value})
		p.more, p.at = true, 12
		return 0, nil, false
	}
	wfail := testkit.Failing{backing = context.allocator, fail_at = 4, sticky = true}
	p_wt := tape.Pieces{so_far = true}
	defer tape.destroy(&p_wt)
	wt_doc, wt_err := build.read_build_pieces(transmute([]u8)string("#42949672961"), &MOCK_FMT, &MOCK_RULES, {pieces = &p_wt}, testkit.failing_allocator(&wfail), Stream_Piece, wtag_walk)
	tape.destroy(&wt_doc)
	testing.expect(t, wt_err == runtime.Allocator_Error.Out_Of_Memory)

	// 7. C2: `read_build_pieces` forwards `opts.seed` to `builder_end` for `.Refuse` partial duplicate check.
	seed_src := transmute([]u8)string(`{"a":1,"a":2,?}`)
	p_sd := tape.Pieces{last = true}
	defer tape.destroy(&p_sd)
	_, sd_err := build.read_build_pieces(seed_src, &MOCK_FMT, &MOCK_RULES, {pieces = &p_sd, dups = .Refuse, seed = 0x1234}, context.allocator, Stream_Piece, stream_walk_build, build.builder_finish_dups)
	_, whole_sd_err := mock_build_doc(string(seed_src), {dups = .Refuse, seed = 0x1234})
	testing.expect_value(t, sd_err, whole_sd_err)
}

// `read_scan_pieces` + `hold.odin`: streaming `.Held` spans with scrubbed old windows, quoted key `bounds`,
// facts (comments/tags/inline/foot), empty 0-byte tokens (`~`), pending key across window boundary (`want_key`),
// trailing container-only windows, `scanner_so_far` snapshots (including settled partial containers and memory budget),
// early close, mid-stream error, and `nil_allocator` OOM.
@(test)
piece_scan_hold_spans_and_so_far :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Includes quoted keys, scalars, empty unquoted tokens (`~`), nested containers, and facts.
	text := `/*c0*/{"a":@t1 "hello"//i1` + "\n" + `,"e":[~,~],"b":[10,20,30],"c":[[[]]]!f0!}`
	full := transmute([]u8)text

	p0 := []tape.Step{tape.Name("a")}
	p1 := []tape.Step{tape.Name("e"), tape.All{}}
	p2 := []tape.Step{tape.Name("b"), tape.All{limit = 1}}
	p3 := []tape.Step{tape.Name("c")}
	dm, derr := tape.demand_of([][]tape.Step{p0, p1, p2, p3}, facts = true)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm)

	// Cut specifically right after key `"a"` (before `:`), right after `"e":[~`, and in container-only tail `]]]`!
	a_key_end := u64(strings.index(text, `"a"`)) + 3
	empty_mid := u64(strings.index(text, `[~,~]`)) + 2
	b_settled := u64(strings.index(text, `20`)) + 2
	c_open := u64(strings.index(text, `[[[]]]`)) + 2
	cuts := [?]u64{a_key_end, empty_mid, b_settled, c_open, u64(len(full))}

	p := tape.Pieces{so_far = true}
	defer tape.destroy(&p)
	win: [dynamic]u8
	defer delete(win)
	final_doc: tape.Document
	defer tape.destroy(&final_doc)
	so_far_count := 0

	for cut, i in cuts {
		p.last = i == len(cuts) - 1
		w := piece_window_copy(full, p.from, cut, &win)
		doc, err := build.read_scan_pieces(w, &dm, &MOCK_NO_REWALK_FMT, {}, {pieces = &p}, context.allocator, Stream_Piece, stream_walk_scan)
		testing.expectf(t, err == nil, "scan cut %d (%d): %v", i, cut, err)
		if p.more {
			so_far_count += 1
			testing.expect(t, .Cut in doc.flags)
			testing.expect(t, .Held in doc.flags)
			testing.expect(t, .Owns_Src in doc.flags)
			tape.destroy(&doc)
			p.from = p.keep
		} else {
			final_doc = doc
		}
	}
	testing.expect_value(t, so_far_count, len(cuts) - 1)
	testing.expect(t, .Held in final_doc.flags && .Owns_Src in final_doc.flags)
	testing.expect(t, final_doc.ext != nil && len(final_doc.ext.held) > 0)

	expect_answer_text :: proc(t: ^testing.T, doc: ^tape.Document, path, idx: int, want: string) {
		n, pr, ok := tape.answer({doc, nil}, path, idx)
		buf: [64]u8
		s, sok := tape.node_text(doc, n, buf[:])
		testing.expect(t, ok && pr == .Found && sok && s == want)
	}
	expect_answer_text(t, &final_doc, 0, 0, "hello")
	expect_answer_text(t, &final_doc, 1, 0, "")
	expect_answer_text(t, &final_doc, 1, 1, "")
	expect_answer_text(t, &final_doc, 2, 0, "10")
	_, _, more2 := tape.answer({&final_doc, nil}, 2, 1)
	testing.expect(t, !more2)

	// Facts were held too (check `span_bytes` of every retained fact matches `full`).
	testing.expect(t, len(final_doc.facts) > 0)
	for f in final_doc.facts {
		got := string(tape.span_bytes(&final_doc, f.lo, f.n))
		want := string(full[f.lo:][:f.n])
		testing.expect_value(t, got, want)
	}

	// Single-path settled `so_far` (hits `h.end_of == .Settled` in `scanner_so_far`).
	dm_settle, serr := tape.demand_of([][]tape.Step{{tape.All{limit = 1}}})
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&dm_settle)
	arr_src := transmute([]u8)string(`[10,20,30]`)
	p_st := tape.Pieces{so_far = true}
	defer tape.destroy(&p_st)
	st_doc, st_err := build.read_scan_pieces(arr_src[:7], &dm_settle, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_st}, context.allocator, Stream_Piece, stream_walk_scan)
	testing.expect_value(t, st_err, nil)
	testing.expect(t, p_st.more && .Cut in st_doc.flags && st_doc.nodes[0].spelling & tape.CONTAINER_PARTIAL != 0)
	tape.destroy(&st_doc)

	// Early `tape.destroy(&p)` invokes `scan_piece_free` with 0 leaks.
	p_early: tape.Pieces
	_, e_early := build.read_scan_pieces(full[:14], &dm, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_early}, context.allocator, Stream_Piece, stream_walk_scan)
	testing.expect_value(t, e_early, nil)
	testing.expect(t, p_early.more)
	tape.destroy(&p_early)

	// Mid-stream error & `nil_allocator` OOM.
	bad := transmute([]u8)string(`{"a":1,"b":?}`)
	p_bad, p_oom: tape.Pieces
	defer tape.destroy(&p_bad)
	defer tape.destroy(&p_oom)
	_, eb1 := build.read_scan_pieces(bad[:7], &dm, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_bad}, context.allocator, Stream_Piece, stream_walk_scan)
	p_bad.from, p_bad.last = p_bad.keep, true
	db, eb2 := build.read_scan_pieces(bad[p_bad.from:], &dm, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_bad}, context.allocator, Stream_Piece, stream_walk_scan)
	tape.destroy(&db)
	_, bad_is_fault := eb2.(tape.Fault)
	testing.expect(t, eb1 == nil && bad_is_fault && !p_bad.more)
	p_oom.last = true
	d_oom, e_oom := build.read_scan_pieces(full, &dm, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_oom}, mem.nil_allocator(), Stream_Piece, stream_walk_scan)
	tape.destroy(&d_oom)
	testing.expect_value(t, e_oom, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
}

// `hold.odin` cold paths: `hold_drop` in-place compaction & `shrink` past `HOLD_SLACK`, `hold_whole` (`scattered = true`),
// and `h.head` / `hold_named` (delimited header held once + `SPELLING_PLACED` keys), plus `Budget.memory` refusal during hold.
@(test)
piece_scan_hold_drop_whole_and_head :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `hold_drop` compaction: stream 10 x 1024-byte strings (> 10 KiB > `HOLD_SLACK = 4096`) with `Index(-1)` on
	// non-rewalk format so earlier dropped elements trigger multiple `hold_drop` compactions + `shrink`.
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	fill_buf: [1024]u8
	strings.write_byte(&sb, '[')
	for i in 0 ..< 10 {
		if i > 0 { strings.write_byte(&sb, ',') }
		strings.write_byte(&sb, '"')
		mem.set(raw_data(fill_buf[:]), 'A' + u8(i), len(fill_buf))
		strings.write_bytes(&sb, fill_buf[:])
		strings.write_byte(&sb, '"')
	}
	strings.write_byte(&sb, ']')
	big_src := transmute([]u8)strings.to_string(sb)

	dm_last, derr := tape.demand_of([][]tape.Step{{tape.Index(-1)}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dm_last)

	p_drop: tape.Pieces
	defer tape.destroy(&p_drop)
	win: [dynamic]u8
	defer delete(win)
	doc_drop: tape.Document
	defer tape.destroy(&doc_drop)
	pos := u64(0)
	for {
		pos = min(pos + 900, u64(len(big_src)))
		p_drop.last = pos == u64(len(big_src))
		w := piece_window_copy(big_src, p_drop.from, pos, &win)
		d, err := build.read_scan_pieces(w, &dm_last, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_drop}, context.allocator, Stream_Piece, stream_walk_scan)
		testing.expect_value(t, err, nil)
		if !p_drop.more {
			doc_drop = d
			break
		}
		p_drop.from = p_drop.keep
	}
	testing.expect(t, .Held in doc_drop.flags)
	// Compaction must have reclaimed the dropped ~9 KiB of earlier elements!
	testing.expectf(t, len(doc_drop.src) < 3000, "expected hold_drop compaction, got len(doc.src)=%d", len(doc_drop.src))
	ans_n, ans_p, ans_ok := tape.answer({&doc_drop, nil}, 0, 0)
	testing.expect(t, ans_ok && ans_p == .Found)
	val_buf: [1024]u8
	got_s, got_ok := tape.node_text(&doc_drop, ans_n, val_buf[:])
	testing.expect(t, got_ok && len(got_s) == 1024 && got_s[0] == 'J' && got_s[1023] == 'J')

	// 2. `hold_whole` (`h.scattered = true`) across two windows.
	scat_walk :: proc(src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		h.scattered = true
		return stream_walk(src, opts, h, regs, allocator, ctx, build.scanner_hook, &MOCK_NO_REWALK_FMT)
	}
	scat_src := transmute([]u8)string(`{"x":"scattered_value"}`)
	dm_x, xerr := tape.demand_of([][]tape.Step{{tape.Name("x")}})
	testing.expect_value(t, xerr, nil)
	defer tape.destroy(&dm_x)

	p_sc: tape.Pieces
	defer tape.destroy(&p_sc)
	d_sc1, e_sc1 := build.read_scan_pieces(scat_src[:9], &dm_x, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_sc}, context.allocator, Stream_Piece, scat_walk)
	testing.expect_value(t, e_sc1, nil)
	testing.expect(t, p_sc.more && len(d_sc1.nodes) == 0)
	p_sc.last = true
	d_sc2, e_sc2 := build.read_scan_pieces(scat_src, &dm_x, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_sc}, context.allocator, Stream_Piece, scat_walk)
	testing.expect_value(t, e_sc2, nil)
	defer tape.destroy(&d_sc2)
	testing.expect(t, .Held in d_sc2.flags && d_sc2.ext != nil && len(d_sc2.ext.held) == 1)
	sn, sp, sok := tape.answer({&d_sc2, nil}, 0, 0)
	testing.expect(t, sok && sp == .Found)
	sb_buf: [32]u8
	sv, sv_ok := tape.node_text(&d_sc2, sn, sb_buf[:])
	testing.expect(t, sv_ok && sv == "scattered_value")

	// 3. `h.head` and `hold_named` (delimited header held once across windows + `SPELLING_PLACED` key).
	Head_Piece :: struct {
		using state: hook.Piece_State,
		step:        int,
		hdr:         [dynamic]u8,
	}
	head_piece_free :: proc(p: ^tape.Pieces) {
		s := (^Head_Piece)(p.state)
		delete(s.hdr)
		hook.piece_release(p)
	}
	head_walk :: proc(src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		_, _ = allocator, ctx
		p := opts.pieces
		s, text, to, berr := hook.piece_begin(p, Head_Piece, head_piece_free, src)
		if berr != nil {
			return 0, berr, false
		}
		if !s.started {
			s.started = true
			s.hdr.allocator = hook.piece_lists(p)
		}
		// Synthetic 2-window tabular stream:
		// Window 0 ("col\n"): header at [0, 3), opens root array + row object, sets `h.head = {0, 3}`.
		// Window 1 ("val\n" at offset 4..8): emits header key at offset 0 (inside `h.head`), value "val",
		// plus a `SPELLING_PLACED` key & scalar, then closes row + root.
		if s.step == 0 {
			if _, aerr := append(&s.hdr, ..text[0:3]); aerr != nil {
				p.more = false
				return 0, aerr, false
			}
			if !hook.levels_grow(h, 4, regs, 0) {
				p.more = false
				return 0, runtime.Allocator_Error.Out_Of_Memory, false
			}
			h.head = {0, 3}
			h.key_text = s.hdr[:]
			regs^, _ = build.scanner_hook(h, regs^, {lo = 0, n = 0, kind = .Array, role = .Value})
			regs^, _ = build.scanner_hook(h, regs^, {lo = 4, n = 0, kind = .Object, role = .Value})
			s.step = 1
			s.regs = regs^
			p.more, p.at, p.keep = true, to, to
			return 0, nil, false
		}
		h.key_text = s.hdr[:]
		// Key pointing into `h.head` (offset 0, len 3 -> "col")
		regs^, _ = build.scanner_hook(h, regs^, {lo = 0, n = 3, kind = .String, role = .Key})
		regs^, _ = build.scanner_hook(h, regs^, {lo = 4, n = 3, kind = .String, role = .Value})
		// Placed key (`SPELLING_PLACED`): held_named skips copying bytes for it.
		regs^, _ = build.scanner_hook(h, regs^, {lo = 2, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED})
		regs^, _ = build.scanner_hook(h, regs^, {lo = 4, n = 3, kind = .String, role = .Value})
		regs^, _ = build.scanner_hook(h, regs^, {lo = 7, n = 0, kind = .End, role = .Value})
		regs^, _ = build.scanner_hook(h, regs^, {lo = 8, n = 0, kind = .End, role = .Value})
		p.more, p.open = false, nil
		return to, nil, false
	}
	dm_col, cerr := tape.demand_of([][]tape.Step{{tape.All{}, tape.Name("col")}})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&dm_col)
	p_hd: tape.Pieces
	defer tape.destroy(&p_hd)
	w0 := transmute([]u8)string("col\n")
	w1 := transmute([]u8)string("val\n")
	d_h0, e_h0 := build.read_scan_pieces(w0, &dm_col, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_hd}, context.allocator, Head_Piece, head_walk)
	testing.expect_value(t, e_h0, nil)
	testing.expect(t, p_hd.more && len(d_h0.nodes) == 0)
	p_hd.from = p_hd.keep
	p_hd.last = true
	d_h1, e_h1 := build.read_scan_pieces(w1, &dm_col, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_hd}, context.allocator, Head_Piece, head_walk)
	testing.expect_value(t, e_h1, nil)
	defer tape.destroy(&d_h1)
	testing.expect(t, .Held in d_h1.flags)
	hn, hp, hok := tape.answer({&d_h1, nil}, 0, 0)
	testing.expect(t, hok && hp == .Found)
	hbuf: [16]u8
	hval, hval_ok := tape.node_text(&d_h1, hn, hbuf[:])
	testing.expect(t, hval_ok && hval == "val")

	// 4. Tight `Budget.memory` refusal during `scanner_hold` reports `Exceeded{.Memory}` with 0 leaks.
	p_mb: tape.Pieces
	defer tape.destroy(&p_mb)
	p_mb.last = true
	d_mb, e_mb := build.read_scan_pieces(big_src, &dm_last, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_mb, budget = {memory = 512}}, context.allocator, Stream_Piece, stream_walk_scan)
	tape.destroy(&d_mb)
	exc, is_exc := e_mb.(tape.Exceeded)
	testing.expect(t, is_exc && exc.kind == .Memory)

	// 5. B1 (G135-F01): gapped non-scattered window 0 then `h.scattered = true` in window 1 reads exact offset.
	mix_walk :: proc(src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		p := opts.pieces
		s, text, to, berr := hook.piece_begin(p, Stream_Piece, hook.piece_release, src)
		if berr != nil { return 0, berr, false }
		if !s.started {
			s.started = true
			if !hook.levels_grow(h, 4, regs, 0) { return 0, runtime.Allocator_Error.Out_Of_Memory, false }
			regs^, _ = build.scanner_hook(h, regs^, {lo = 0, n = 0, kind = .Array, role = .Value})
			regs^, _ = build.scanner_hook(h, regs^, {lo = 1, n = 2, kind = .String, role = .Value})
			regs^, _ = build.scanner_hook(h, regs^, {lo = 6, n = 2, kind = .String, role = .Value})
			s.regs, p.more, p.at, p.keep = regs^, true, 8, 8
			return 0, nil, false
		}
		h.scattered = true
		regs^, _ = build.scanner_hook(h, regs^, {lo = 12, n = 2, kind = .String, role = .Value})
		regs^, _ = build.scanner_hook(h, regs^, {lo = u64(len(text)), n = 0, kind = .End, role = .Value})
		p.more, p.open = false, nil
		return to, nil, false
	}
	mix_src := transmute([]u8)string("[aaXXXbbYYYYzz]")
	p_mix := tape.Pieces{}
	defer tape.destroy(&p_mix)
	_, em0 := build.read_scan_pieces(mix_src[:8], &dm_last, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_mix}, context.allocator, Stream_Piece, mix_walk)
	p_mix.from, p_mix.last = p_mix.keep, true
	d_mix, em1 := build.read_scan_pieces(mix_src[p_mix.from:], &dm_last, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_mix}, context.allocator, Stream_Piece, mix_walk)
	defer tape.destroy(&d_mix)
	mn, mp, mok := tape.answer({&d_mix, nil}, 0, 0)
	mbuf: [8]u8
	ms, msok := tape.node_text(&d_mix, mn, mbuf[:])
	testing.expect(t, em0 == nil && em1 == nil && mok && mp == .Found && msok && ms == "zz")

	// 6. B2 (G135-F02): `hold_drop` works with `bounds == nil` and never passes nil `src` to `bounds`.
	nil_bounds_fmt := MOCK_NO_REWALK_FMT
	nil_bounds_fmt.bounds = nil
	strict_bounds_fmt := MOCK_NO_REWALK_FMT
	strict_bounds_fmt.bounds = proc "contextless" (src: []u8, _: tape.Token) -> (u8, u8) { if raw_data(src) == nil { runtime.trap() }; return 0, 0 }
	for fm in ([2]^tape.Format{&nil_bounds_fmt, &strict_bounds_fmt}) {
		p_b2 := tape.Pieces{last = true}
		defer tape.destroy(&p_b2)
		d_b2, e_b2 := build.read_scan_pieces(big_src, &dm_last, fm, {}, {pieces = &p_b2}, context.allocator, Stream_Piece, stream_walk_scan)
		defer tape.destroy(&d_b2)
		testing.expect_value(t, e_b2, nil)
	}

	// 7. B3: `hold_push_span` allocates `h.bytes` before `h.held`, leaving no dangling span on OOM.
	held_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&held_track, context.allocator)
	defer mem.tracking_allocator_destroy(&held_track)
	b3_ctx := &held_track
	old_up := context.user_ptr
	context.user_ptr = b3_ctx
	defer { context.user_ptr = old_up }
	b3_walk :: proc(src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		h.held.allocator = mem.tracking_allocator((^mem.Tracking_Allocator)(ctx.user_ptr))
		h.bytes.allocator = mem.nil_allocator()
		return stream_walk(src, opts, h, regs, a, ctx, build.scanner_hook, &MOCK_NO_REWALK_FMT)
	}
	p_b3 := tape.Pieces{last = true}
	defer tape.destroy(&p_b3)
	d_b3, e_b3 := build.read_scan_pieces(scat_src, &dm_x, &MOCK_NO_REWALK_FMT, {}, {pieces = &p_b3}, context.allocator, Stream_Piece, b3_walk)
	tape.destroy(&d_b3)
	testing.expect(t, e_b3 == runtime.Allocator_Error.Out_Of_Memory && held_track.total_allocation_count == 0)
}
