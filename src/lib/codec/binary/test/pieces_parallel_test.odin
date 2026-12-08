package binary_test

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:testing"
import "core:thread"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import mt "stury:testkit/mock_tape"
import testkit "stury:testkit/util"

// Self-contained synthetic TLV binary mini-format for testing `lib/codec/binary` (`pieces.odin`, `records.odin`,
// `parallel.odin`) with zero format-package imports.
//
// Wire encoding:
//   0x01 <n:u8>          : Array of `n` items
//   0x02 <n:u8>          : Object of `n` key-value pairs (`2*n` items)
//   0x03 <n:u8> <bytes>  : String of `n` bytes
//   0x04 <v:u8>          : Number (1-byte scalar)
//   0x05 <hi:u8> <lo:u8> : Array of `u16_be` items
//   0x06 <hi:u8> <lo:u8> : Object of `u16_be` pairs
//   0x07                 : Tag wrapper (1 child item; exercises `FLAG_TAG`)

@(private = "file")
MAX_MOCK_WORKERS :: 4

@(private = "file")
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

@(private = "file")
mock_runner_init :: proc(mr: ^Mock_Runner, threads: int) -> tape.Runner {
	mr^ = {}
	return {
		data    = mr,
		threads = threads,
		start   = mock_runner_start,
		finish  = mock_runner_finish,
	}
}

@(private = "file")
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

@(private = "file")
TLV_OP_ARR8  :: u8(0x01)
@(private = "file")
TLV_OP_OBJ8  :: u8(0x02)
@(private = "file")
TLV_OP_STR   :: u8(0x03)
@(private = "file")
TLV_OP_NUM   :: u8(0x04)
@(private = "file")
TLV_OP_ARR16 :: u8(0x05)
@(private = "file")
TLV_OP_OBJ16 :: u8(0x06)
@(private = "file")
TLV_OP_TAG   :: u8(0x07)

@(private = "file")
TLV_COUNT_MASK  :: u64(0x0000_FFFF_FFFF_FFFF)
@(private = "file")
TLV_FLAG_OBJECT :: u64(1) << 48
@(private = "file")
TLV_FLAG_TAG    :: u64(1) << 50

@(private = "file")
TLV_DETAIL_NO_ITEM         :: u8(1)
@(private = "file")
TLV_DETAIL_COUNT_TOO_LARGE :: u8(2)
@(private = "file")
TLV_DETAIL_TRAILING        :: u8(3)
@(private = "file")
TLV_DETAILS :: binary.Detail_Codes{
	no_item         = TLV_DETAIL_NO_ITEM,
	count_too_large = TLV_DETAIL_COUNT_TOO_LARGE,
	trailing        = TLV_DETAIL_TRAILING,
}

@(private = "file")
TLV_RULES := tape.Rules{
	format = "tlv",
	details = {
		{},
		{"no_item", "No item"},
		{"count_too_large", "Count too large"},
		{"trailing", "Trailing bytes"},
	},
}

@(private = "file")
tlv_bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_, _ = src, t
	return 0, 0
}

@(private = "file")
TLV_FMT := tape.Format{
	name      = "tlv",
	id        = tape.Format_Id(110),
	caps      = {.Binary},
	dups      = .Last,
	bounds    = tlv_bounds,
	decode    = mt.decode_raw,
	room      = mt.room_raw,
	same_text = mt.same_text_raw,
	key_hash  = mt.key_hash_raw,
}

@(private = "file")
Tlv_Level :: struct {
	frame: u64,
}

#assert(size_of(Tlv_Level) == 8 && align_of(Tlv_Level) == 8)

@(private = "file")
Tlv_Piece :: struct {
	using base: binary.Piece,
}

@(private = "file")
Tlv_Walk_State :: struct {
	stack:              [^]Tlv_Level,
	depth, limit, room: u64,
	owned:              bool,
	allocator:          runtime.Allocator,
	ctx:                ^runtime.Context,
}

@(private = "file")
tlv_is_container :: proc "contextless" (b: u8) -> bool {
	return b == TLV_OP_ARR8 || b == TLV_OP_OBJ8 || b == TLV_OP_ARR16 || b == TLV_OP_OBJ16 || b == TLV_OP_TAG
}

// Decodes one TLV header at `src[i:]`. Returns `(op, arg, hl, ok)`; `!ok` means truncated header.
@(private = "file")
tlv_head :: proc "contextless" (src: []u8, i: u64) -> (op: u8, arg, hl: u64, ok: bool) {
	n := u64(len(src))
	if i >= n {
		return 0, 0, 0, false
	}
	op = src[i]
	switch op {
	case TLV_OP_ARR8, TLV_OP_OBJ8, TLV_OP_STR, TLV_OP_NUM:
		if i + 2 > n {
			return op, 0, 0, false
		}
		return op, u64(src[i + 1]), 2, true
	case TLV_OP_ARR16, TLV_OP_OBJ16:
		if i + 3 > n {
			return op, 0, 0, false
		}
		return op, u64(src[i + 1]) << 8 | u64(src[i + 2]), 3, true
	case TLV_OP_TAG:
		return op, 1, 1, true
	}
	return op, 0, 0, true
}

@(private = "file")
tlv_push_str :: proc(buf: ^[dynamic]u8, s: string) {
	append(buf, TLV_OP_STR, u8(len(s)))
	append(buf, ..transmute([]u8)s)
}

@(private = "file")
tlv_push_num :: proc(buf: ^[dynamic]u8, v: u8) {
	append(buf, TLV_OP_NUM, v)
}

@(private = "file")
tlv_push_arr16 :: proc(buf: ^[dynamic]u8, n: u16) {
	append(buf, TLV_OP_ARR16, u8(n >> 8), u8(n & 0xFF))
}

@(private = "file")
tlv_push_obj16 :: proc(buf: ^[dynamic]u8, n: u16) {
	append(buf, TLV_OP_OBJ16, u8(n >> 8), u8(n & 0xFF))
}

// Resumable TLV streaming/part walker driving any `hook.Protocol` hook (`hook.No_Hooks` or `build.Builder`).
@(private = "file")
tlv_walk_run :: proc "contextless" (
	src: []u8,
	whole: u64,
	i_in, d_in, top_in: u64,
	w: ^Tlv_Walk_State,
	piece: ^Tlv_Piece,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	i, d, top := i_in, d_in, top_in
	n := u64(len(src))
	more := piece != nil && piece.more

	emit :: proc "contextless" (
		h: ^H,
		regs: ^hook.Regs,
		piece: ^Tlv_Piece,
		ctx: ^runtime.Context,
		t: tape.Token,
		$on_fn: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	) -> (ok: bool, err_code: u8) {
		when .Levels in C {
			opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
			if opens && int(regs.c) >= hook.levels_held(h) {
				if !hook.levels_grow(h, int(regs.c) + 1, regs, t.lo) {
					return false, hook.WALK_STOPPED
				}
			}
		}
		when .Rooms in C {
			if t.role <= .Key && t.kind != .End && uintptr(regs.a) >= hook.rooms_end(h) {
				if !hook.rooms_grow(h, regs, t.lo) {
					return false, hook.WALK_STOPPED
				}
			}
		}
		if piece != nil && t.role <= .Key {
			if t.kind > .Plain || t.kind == .End {
				if !hook.piece_track_container(ctx, &piece.state, &piece.refused, t) {
					return false, hook.WALK_NO_MEMORY
				}
			} else {
				_ = hook.piece_track_scalar(&piece.state, t)
			}
		}
		act: hook.Action
		regs^, act = on_fn(h, regs^, t)
		if act == .Stop {
			return false, hook.WALK_STOPPED
		}
		return true, 0
	}

	for {
		// Close exhausted containers first.
		for d > 0 && (top & TLV_COUNT_MASK) == 0 {
			is_tag := top & TLV_FLAG_TAG != 0
			d -= 1
			top = w.stack[d].frame
			if !is_tag {
				if ok, code := emit(h, regs, piece, w.ctx, {lo = i, n = 0, kind = .End, role = .Value}, on); !ok {
					return hook.walk_result(i, code)
				}
			}
			if d == 0 {
				return hook.walk_result(i, 0)
			}
		}

		if i >= n {
			if more {
				return binary.piece_cut(&piece.base, w.stack, i, d, top, false)
			}
			return hook.walk_result(n, u8(tape.Fault_Kind.Truncated))
		}

		op, arg, hl, hok := tlv_head(src, i)
		if !hok {
			if more {
				return binary.piece_cut(&piece.base, w.stack, i, d, top, false)
			}
			return hook.walk_result(n, u8(tape.Fault_Kind.Truncated))
		}

		in_obj := d > 0 && top & TLV_FLAG_OBJECT != 0
		is_key := in_obj && (top & 1) == 0
		role := tape.Role.Key if is_key else tape.Role.Value

		switch op {
		case TLV_OP_STR:
			if i + hl + arg > n {
				if more {
					return binary.piece_cut(&piece.base, w.stack, i, d, top, false)
				}
				return hook.walk_result(n, u8(tape.Fault_Kind.Truncated))
			}
			tok := tape.Token{lo = i + hl, n = u32(arg), kind = .String, role = role}
			i += hl + arg
			if d > 0 {
				top -= 1
			}
			if ok, code := emit(h, regs, piece, w.ctx, tok, on); !ok {
				return hook.walk_result(tok.lo, code)
			}
			if d == 0 {
				return hook.walk_result(i, 0)
			}

		case TLV_OP_NUM:
			tok := tape.Token{lo = i + 1, n = 1, kind = .Number, role = role}
			i += hl
			if d > 0 {
				top -= 1
			}
			if ok, code := emit(h, regs, piece, w.ctx, tok, on); !ok {
				return hook.walk_result(tok.lo, code)
			}
			if d == 0 {
				return hook.walk_result(i, 0)
			}

		case TLV_OP_ARR8, TLV_OP_ARR16:
			if is_key {
				return hook.walk_result(i, u8(tape.Fault_Kind.Bad_Char))
			}
			// Enforce count claim: each item needs >= 1 byte (`pair = 0` -> `arg << 0`).
			if arg > whole - (i + hl) {
				if more {
					if r := binary.count_short(&piece.base, whole, i, hl, arg, 0, TLV_DETAILS); r != 0 {
						return r
					}
				} else {
					return hook.walk_result(i, u8(tape.Fault_Kind.Truncated), TLV_DETAIL_COUNT_TOO_LARGE)
				}
			}
			open_lo := i
			i += hl
			if d > 0 {
				top -= 1
			}
			if ok, code := emit(h, regs, piece, w.ctx, {lo = open_lo, n = 0, kind = .Array, role = .Value}, on); !ok {
				return hook.walk_result(open_lo, code)
			}
			if arg == 0 {
				if ok, code := emit(h, regs, piece, w.ctx, {lo = i, n = 0, kind = .End, role = .Value}, on); !ok {
					return hook.walk_result(i, code)
				}
				if d == 0 {
					return hook.walk_result(i, 0)
				}
				continue
			}
			if d >= w.limit {
				return hook.walk_result(open_lo, hook.WALK_TOO_DEEP)
			}
			if d >= w.room && !hook.levels_room(w, min(w.limit, max(w.room * 2, d + 1))) {
				return hook.walk_result(open_lo, hook.WALK_NO_MEMORY)
			}
			w.stack[d] = {frame = top}
			d += 1
			top = arg

		case TLV_OP_OBJ8, TLV_OP_OBJ16:
			if is_key {
				return hook.walk_result(i, u8(tape.Fault_Kind.Bad_Char))
			}
			if arg * 2 > whole - (i + hl) {
				if more {
					if r := binary.count_short(&piece.base, whole, i, hl, arg, 1, TLV_DETAILS); r != 0 {
						return r
					}
				} else {
					return hook.walk_result(i, u8(tape.Fault_Kind.Truncated), TLV_DETAIL_COUNT_TOO_LARGE)
				}
			}
			open_lo := i
			i += hl
			if d > 0 {
				top -= 1
			}
			if ok, code := emit(h, regs, piece, w.ctx, {lo = open_lo, n = 0, kind = .Object, role = .Value}, on); !ok {
				return hook.walk_result(open_lo, code)
			}
			if arg == 0 {
				if ok, code := emit(h, regs, piece, w.ctx, {lo = i, n = 0, kind = .End, role = .Value}, on); !ok {
					return hook.walk_result(i, code)
				}
				if d == 0 {
					return hook.walk_result(i, 0)
				}
				continue
			}
			if d >= w.limit {
				return hook.walk_result(open_lo, hook.WALK_TOO_DEEP)
			}
			if d >= w.room && !hook.levels_room(w, min(w.limit, max(w.room * 2, d + 1))) {
				return hook.walk_result(open_lo, hook.WALK_NO_MEMORY)
			}
			w.stack[d] = {frame = top}
			d += 1
			top = (arg * 2) | TLV_FLAG_OBJECT

		case TLV_OP_TAG:
			if is_key {
				return hook.walk_result(i, u8(tape.Fault_Kind.Bad_Char))
			}
			open_lo := i
			i += hl
			if d > 0 {
				top -= 1
			}
			if d >= w.limit {
				return hook.walk_result(open_lo, hook.WALK_TOO_DEEP)
			}
			if d >= w.room && !hook.levels_room(w, min(w.limit, max(w.room * 2, d + 1))) {
				return hook.walk_result(open_lo, hook.WALK_NO_MEMORY)
			}
			w.stack[d] = {frame = top}
			d += 1
			top = 1 | TLV_FLAG_TAG

		case:
			return hook.walk_result(i, u8(tape.Fault_Kind.Bad_Char))
		}
	}
}

@(private = "file")
Tlv_Piece_Walk :: struct($H: typeid) {
	src:                []u8,
	hooks:              ^H,
	stack:              [^]Tlv_Level,
	depth, limit, room: u64,
	owned:              bool,
	tolerated:          bool,
	rooms:              uintptr,
	steps:              [1]u64,
	piece:              [1]^Tlv_Piece,
	allocator:          runtime.Allocator,
	ctx:                ^runtime.Context,
}

@(private = "file")
tlv_piece_walk_init :: proc "contextless" (w: ^Tlv_Piece_Walk($H), src: []u8, h: ^H, stack: [^]Tlv_Level, limit, room: u64, opts: tape.Options) {
	_ = opts
	w.src, w.hooks, w.stack, w.limit, w.room = src, h, stack, limit, room
}

@(private = "file")
tlv_piece_walk_generic :: proc "contextless" (
	text: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	a: runtime.Allocator,
	ctx: ^runtime.Context,
	s: ^Tlv_Piece,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result {
	W :: Tlv_Piece_Walk(H)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs, passing: bool) -> hook.Walk_Result {
		_ = passing
		ws := Tlv_Walk_State{stack = w.stack, depth = w.depth, limit = w.limit, room = w.room, owned = w.owned, allocator = w.allocator, ctx = w.ctx}
		r := tlv_walk_run(w.src, u64(len(w.src)), i, d, top, &ws, w.piece[0], w.hooks, hs, on)
		w.stack, w.depth, w.room, w.owned = ws.stack, ws.depth, ws.room, ws.owned
		return r
	}
	rest_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64) -> hook.Walk_Result {
		none: hook.No_Hooks
		none_regs: hook.Regs
		ws := Tlv_Walk_State{stack = w.stack, depth = w.depth, limit = w.limit, room = w.room, owned = w.owned, allocator = w.allocator, ctx = w.ctx}
		r := tlv_walk_run(w.src, u64(len(w.src)), i, d, top, &ws, w.piece[0], &none, &none_regs, hook.no_hook)
		w.stack, w.depth, w.room, w.owned = ws.stack, ws.depth, ws.room, ws.owned
		return r
	}
	judge_fn :: #force_inline proc "contextless" (w: ^W, i, outer_d, d, top: u64) -> hook.Walk_Result {
		_, _, _, _, _ = w, i, outer_d, d, top
		return hook.walk_result(i, 0)
	}
	keep_fn :: #force_inline proc "contextless" (w: ^W, i, outer_d: u64, hs: ^hook.Regs, stubs: bool, d, top: u64) -> hook.Walk_Result {
		_, _, _, _, _, _, _ = w, i, outer_d, hs, stubs, d, top
		return hook.walk_result(i, 0)
	}
	give_end :: #force_inline proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64) -> hook.Action {
		_, _, _ = w, hs, end
		return .Next
	}
	cd_fn :: #force_inline proc "contextless" (w: ^W, hs: ^hook.Regs, end: u64, d, top: ^u64) -> hook.Walk_Result {
		_, _, _, _, _ = w, hs, end, d, top
		return 0
	}
	return binary.piece_walk(W, Tlv_Level, 8, 1024, text, opts, h, regs, a, ctx, s, tlv_piece_walk_init, run_fn, rest_fn, judge_fn, keep_fn, give_end, cd_fn)
}

@(private = "file")
tlv_piece_walk_val :: proc "contextless" (text: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^Tlv_Piece) -> hook.Walk_Result {
	return tlv_piece_walk_generic(text, opts, h, regs, a, ctx, s, hook.no_hook)
}

@(private = "file")
tlv_piece_walk_build :: proc "contextless" (text: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^Tlv_Piece) -> hook.Walk_Result {
	return tlv_piece_walk_generic(text, opts, h, regs, a, ctx, s, build.builder_hook)
}

@(private = "file")
tlv_piece_keep :: proc "contextless" (s: ^Tlv_Piece, to: u64) -> u64 {
	return to if s.ended || s.holding else s.cut.i
}

// `pieces.odin`: `piece_read` streaming across 1-byte and multi-byte windows, empty intermediate
// pieces, empty final input (`no_item_detail`), `s.ended` path, trailing byte (`trailing_detail`), `p.open` path
// tracking, and early `tape.destroy(&p)` (`piece_free`).
@(test)
binary_piece_read_streaming_and_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Encode `{"k":[10, "hello"], "t": <tag> 7}`.
	payload: [dynamic]u8
	defer delete(payload)
	append(&payload, TLV_OP_OBJ8, 2)
	tlv_push_str(&payload, "k")
	append(&payload, TLV_OP_ARR8, 2)
	tlv_push_num(&payload, 10)
	tlv_push_str(&payload, "hello")
	tlv_push_str(&payload, "t")
	append(&payload, TLV_OP_TAG)
	tlv_push_num(&payload, 7)

	// 1. Validate 1 byte at a time via `read_validate_pieces` -> `binary.piece_read`, with empty windows inserted.
	val_wrapper :: proc(src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return binary.piece_read(src, opts, h, regs, allocator, ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, tlv_piece_walk_val, tlv_piece_keep)
	}
	p: tape.Pieces
	defer tape.destroy(&p)
	win: [dynamic]u8
	defer delete(win)
	saw_open_path := false
	for end := u64(0); end <= u64(len(payload)); end += 1 {
		p.last = end == u64(len(payload))
		w := piece_window_copy(payload[:], p.from, end, &win)
		err := build.read_validate_pieces(w, &TLV_FMT, {pieces = &p}, context.allocator, Tlv_Piece, val_wrapper)
		testing.expectf(t, err == nil, "end=%d: %v", end, err)
		if p.more {
			if len(p.open) > 0 {
				saw_open_path = true
			}
			p.from = p.keep
		}
	}
	testing.expect(t, !p.more && saw_open_path)

	// 2. Build across 3-byte chunks via `read_build_pieces` -> `binary.piece_read`.
	build_wrapper :: proc(src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return binary.piece_read(src, opts, h, regs, allocator, ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, tlv_piece_walk_build, tlv_piece_keep)
	}
	pb: tape.Pieces
	defer tape.destroy(&pb)
	doc: tape.Document
	defer tape.destroy(&doc)
	pos := u64(0)
	for {
		pos = min(pos + 3, u64(len(payload)))
		pb.last = pos == u64(len(payload))
		d, err := build.read_build_pieces(payload[:pos], &TLV_FMT, &TLV_RULES, {pieces = &pb}, context.allocator, Tlv_Piece, build_wrapper, build.builder_finish_dups)
		testing.expect_value(t, err, nil)
		if !pb.more {
			doc = d
			break
		}
	}
	testing.expect_value(t, len(doc.nodes), 7) // root obj, "k", arr, 10, "hello", "t", 7
	testing.expect_value(t, doc.root_close, u64(len(payload)))

	// 3. Empty final input (`to == 0 && !s.more`) returns `Truncated` with `TLV_DETAIL_NO_ITEM`.
	p_empty := tape.Pieces{last = true}
	defer tape.destroy(&p_empty)
	e_empty := build.read_validate_pieces(nil, &TLV_FMT, {pieces = &p_empty}, context.allocator, Tlv_Piece, val_wrapper)
	f_empty, is_fe := e_empty.(tape.Fault)
	testing.expect(t, is_fe && f_empty.kind == .Truncated && f_empty.detail == TLV_DETAIL_NO_ITEM)

	// 4. `s.ended` path: root finishes while `p.last == false`, then final empty window completes cleanly.
	p_end: tape.Pieces
	defer tape.destroy(&p_end)
	testing.expect_value(t, build.read_validate_pieces(payload[:], &TLV_FMT, {pieces = &p_end}, context.allocator, Tlv_Piece, val_wrapper), nil)
	testing.expect(t, p_end.more)
	p_end.from = p_end.keep
	p_end.last = true
	testing.expect_value(t, build.read_validate_pieces(nil, &TLV_FMT, {pieces = &p_end}, context.allocator, Tlv_Piece, val_wrapper), nil)
	testing.expect(t, !p_end.more)

	// 5. Trailing byte (`end < to`) returns `Bad_Char` with `TLV_DETAIL_TRAILING`.
	trailing: [dynamic]u8
	defer delete(trailing)
	append(&trailing, ..payload[:])
	append(&trailing, 0x99)
	p_tr := tape.Pieces{last = true}
	defer tape.destroy(&p_tr)
	e_tr := build.read_validate_pieces(trailing[:], &TLV_FMT, {pieces = &p_tr}, context.allocator, Tlv_Piece, val_wrapper)
	f_tr, is_tr := e_tr.(tape.Fault)
	testing.expect(t, is_tr && f_tr.kind == .Bad_Char && f_tr.detail == TLV_DETAIL_TRAILING && f_tr.at == u64(len(payload)))

	// 6. Truncated string payload at `!s.more` returns `Truncated`; early `tape.destroy` invokes `piece_free`.
	trunc := []u8{TLV_OP_STR, 10, 'a', 'b'}
	p_trunc := tape.Pieces{last = true}
	defer tape.destroy(&p_trunc)
	e_trunc := build.read_validate_pieces(trunc, &TLV_FMT, {pieces = &p_trunc}, context.allocator, Tlv_Piece, val_wrapper)
	f_trunc, is_trunc := e_trunc.(tape.Fault)
	testing.expect(t, is_trunc && f_trunc.kind == .Truncated)

	p_abort: tape.Pieces
	testing.expect_value(t, build.read_validate_pieces(payload[:5], &TLV_FMT, {pieces = &p_abort}, context.allocator, Tlv_Piece, val_wrapper), nil)
	testing.expect(t, p_abort.more)
	tape.destroy(&p_abort) // calls `piece_free` with 0 leaks
}

// `pieces.odin`: `piece_cut`, `piece_nest` (`.Rest` vs `.Skip`/`.Keep`), `piece_load_frames`
// (stack spill via `hook.levels_room`, `limit` refusal), nil allocator OOM, exact-fit grow fallback under tight
// `Memory_Budget`, and `s.refused` -> `Out_Of_Memory`.
@(test)
binary_piece_cut_nest_load_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `piece_cut` + `piece_nest` + `piece_walk` with stack spill (`held > WALK_LEVELS = 4`), `piece_past`, and `limit` refusal.
	s: Tlv_Piece
	s.frames.allocator = context.allocator
	s.outer_frames.allocator = context.allocator
	defer {
		delete(s.frames)
		delete(s.outer_frames)
	}

	outer_stack := [3]Tlv_Level{{11}, {22}, {33}}
	inner_stack := [6]Tlv_Level{{101}, {102}, {103}, {104}, {105}, {106}}

	r_cut := binary.piece_cut(&s.base, raw_data(inner_stack[:]), 40, 6, 999, true)
	testing.expect_value(t, u8(r_cut), hook.WALK_MORE)
	testing.expect(t, s.cut.i == 40 && s.cut.d == 6 && s.cut.top == 999 && s.cut.passing)

	// `.Rest` does NOT copy `outer_frames`.
	r_rest := binary.piece_nest(&s.base, raw_data(outer_stack[:]), r_cut, .Rest, 10, 3, 77)
	testing.expect_value(t, r_rest, r_cut)
	testing.expect_value(t, len(s.outer_frames), 0)

	// `.Skip` copies `outer_frames`, and `piece_walk` loads `outer` + `inner` (9 > room 4 -> spills!) and finishes via `piece_past`.
	r_skip := binary.piece_nest(&s.base, raw_data(outer_stack[:]), r_cut, .Skip, 10, 3, 77)
	testing.expect_value(t, r_skip, r_cut)
	testing.expect_value(t, len(s.outer_frames), 3)

	ctx := context
	h_pw: hook.No_Hooks
	regs_pw: hook.Regs
	PW :: Tlv_Piece_Walk(hook.No_Hooks)
	pw_run :: proc "contextless" (w: ^PW, i, d, top: u64, hs: ^hook.Regs, passing: bool) -> hook.Walk_Result {
		_, _, _, _ = w, d, top, passing
		hs.a = u64(w.owned)
		return hook.walk_result(i + 5, 0)
	}
	pw_rest :: proc "contextless" (w: ^PW, i, d, top: u64) -> hook.Walk_Result {
		_, _, _ = w, d, top
		return hook.walk_result(i, 0)
	}
	pw_judge :: proc "contextless" (w: ^PW, i, outer_d, d, top: u64) -> hook.Walk_Result {
		// Verify both `outer` and `inner` frames were loaded onto the spilled stack.
		if !w.owned || w.depth != 9 || outer_d != 3 || d != 6 || top != 999 || w.stack[0].frame != 11 || w.stack[2].frame != 33 || w.stack[3].frame != 101 || w.stack[8].frame != 106 {
			return hook.walk_result(i, u8(tape.Fault_Kind.Bad_Char))
		}
		return hook.walk_result(i + 10, 0)
	}
	pw_keep :: proc "contextless" (w: ^PW, i, outer_d: u64, hs: ^hook.Regs, stubs: bool, d, top: u64) -> hook.Walk_Result {
		_, _, _, _, _, _, _ = w, i, outer_d, hs, stubs, d, top
		return hook.walk_result(i, 0)
	}
	pw_give_end :: proc "contextless" (w: ^PW, hs: ^hook.Regs, end: u64) -> hook.Action {
		_, _, _ = w, hs, end
		return .Next
	}
	pw_cd :: proc "contextless" (w: ^PW, hs: ^hook.Regs, end: u64, d, top: ^u64) -> hook.Walk_Result {
		_, _, _, _, _ = w, hs, end, d, top
		return 0
	}
	r_pw := binary.piece_walk(PW, Tlv_Level, 4, 16, nil, {budget = {depth = 16}}, &h_pw, &regs_pw, context.allocator, &ctx, &s, tlv_piece_walk_init, pw_run, pw_rest, pw_judge, pw_keep, pw_give_end, pw_cd)
	testing.expect(t, u8(r_pw) == 0 && u64(r_pw) >> 16 == 55 && s.nest == .None && regs_pw.a == 1)

	// `held > w.limit` returns `WALK_NO_MEMORY` cleanly without spilling.
	_ = binary.piece_nest(&s.base, raw_data(outer_stack[:]), r_cut, .Skip, 10, 3, 77)
	r_lim := binary.piece_walk(PW, Tlv_Level, 4, 16, nil, {budget = {depth = 5}}, &h_pw, &regs_pw, context.allocator, &ctx, &s, tlv_piece_walk_init, pw_run, pw_rest, pw_judge, pw_keep, pw_give_end, pw_cd)
	testing.expect_value(t, u8(r_lim), hook.WALK_NO_MEMORY)

	// 2. Nil allocator in `piece_cut` and `piece_nest` -> `WALK_NO_MEMORY`.
	s_nil: binary.Piece
	r_oom1 := binary.piece_cut(&s_nil, raw_data(inner_stack[:]), 5, 2, 1, false)
	testing.expect_value(t, u8(r_oom1), hook.WALK_NO_MEMORY)
	r_oom2 := binary.piece_nest(&s_nil, raw_data(outer_stack[:]), r_cut, .Skip, 7, 2, 1)
	testing.expect_value(t, u8(r_oom2), hook.WALK_NO_MEMORY)

	// 3. Exact-fit fallback in `piece_levels_grow` when doubled cap exceeds `Memory_Budget`, and OOM beyond it.
	mb := hook.Memory_Budget{backing = context.allocator, limit = 40} // room for 5 x u64 (40 B), NOT doubled 6 x u64 (48 B)
	s_mb: binary.Piece
	s_mb.frames.allocator = hook.memory_budget(&mb)
	defer delete(s_mb.frames)
	// First grow to 3 words (24 B <= 40 B).
	r_g1 := binary.piece_cut(&s_mb, raw_data(inner_stack[:]), 1, 3, 1, false)
	testing.expect_value(t, u8(r_g1), hook.WALK_MORE)
	// Next grow to 5 words: doubled cap = 6 (48 B > 40 B fails), exact-fit 5 words (40 B <= 40 B) succeeds!
	r_g2 := binary.piece_cut(&s_mb, raw_data(inner_stack[:]), 2, 5, 1, false)
	testing.expect_value(t, u8(r_g2), hook.WALK_MORE)
	testing.expect_value(t, len(s_mb.frames), 5)
	// Growing to 6 words (48 B > 40 B) fails cleanly with `WALK_NO_MEMORY`.
	r_g3 := binary.piece_cut(&s_mb, raw_data(inner_stack[:]), 3, 6, 1, false)
	testing.expect_value(t, u8(r_g3), hook.WALK_NO_MEMORY)

	// 4. `s.refused == true` in `piece_read` returns `Out_Of_Memory`.
	refuse_walk :: proc "contextless" (text: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^Tlv_Piece) -> hook.Walk_Result {
		_, _, _, _, _, _ = text, opts, h, regs, a, ctx
		s.refused = true
		return hook.walk_result(0, 0)
	}
	p_ref := tape.Pieces{last = true}
	defer tape.destroy(&p_ref)
	h_no: hook.No_Hooks
	regs_no: hook.Regs
	_, err_ref, _ := binary.piece_read([]u8{TLV_OP_NUM, 1}, {pieces = &p_ref}, &h_no, &regs_no, context.allocator, &ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, refuse_walk, tlv_piece_keep)
	testing.expect_value(t, err_ref, tape.Error(runtime.Allocator_Error.Out_Of_Memory))
}

// `pieces.odin`: `s.claims` pruning, `s.holding` / `s.held` when walk finishes early while a claim is still
// unsatisfied across windows, and `TLV_DETAIL_COUNT_TOO_LARGE` when a claim remains unsatisfied at `!s.more`.
@(test)
binary_piece_claims_holding_and_truncation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ctx := context

	// 1. Claim held (`s.holding = true`) when walk finishes early while `s.more`, then satisfied on next window.
	hold_walk :: proc "contextless" (text: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^Tlv_Piece) -> hook.Walk_Result {
		_, _, _, _, _ = opts, h, regs, a, ctx
		// Add a claim requiring total offset 6 (`0 + 2 + (4 << 0)`), while returning clean end at offset 2.
		if len(s.claims) == 0 && len(text) < 6 {
			_ = binary.count_short(&s.base, u64(len(text)), 0, 2, 4, 0, TLV_DETAILS)
		}
		return hook.walk_result(u64(len(text)), 0)
	}
	p: tape.Pieces
	defer tape.destroy(&p)
	h: hook.No_Hooks
	regs: hook.Regs
	data := [6]u8{TLV_OP_NUM, 1, 0, 0, 0, 0}
	_, e1, _ := binary.piece_read(data[:2], {pieces = &p}, &h, &regs, context.allocator, &ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, hold_walk, tlv_piece_keep)
	testing.expect_value(t, e1, nil)
	testing.expect(t, p.more)
	// Second window reaches 4 bytes (< 6): stays holding!
	_, e2, _ := binary.piece_read(data[:4], {pieces = &p}, &h, &regs, context.allocator, &ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, hold_walk, tlv_piece_keep)
	testing.expect_value(t, e2, nil)
	testing.expect(t, p.more)

	// Clean satisfaction when held end == 6:
	p2: tape.Pieces
	defer tape.destroy(&p2)
	hold_exact_walk :: proc "contextless" (text: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, s: ^Tlv_Piece) -> hook.Walk_Result {
		_, _, _, _, _ = opts, h, regs, a, ctx
		_ = binary.count_short(&s.base, u64(len(text)), 0, 2, 4, 0, TLV_DETAILS)
		return hook.walk_result(6, 0)
	}
	_, eh1, _ := binary.piece_read(data[:2], {pieces = &p2}, &h, &regs, context.allocator, &ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, hold_exact_walk, tlv_piece_keep)
	testing.expect_value(t, eh1, nil)
	testing.expect(t, p2.more)
	p2.last = true
	rc, eh2, _ := binary.piece_read(data[:6], {pieces = &p2}, &h, &regs, context.allocator, &ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, hold_exact_walk, tlv_piece_keep)
	testing.expect(t, eh2 == nil && !p2.more && rc == 6)

	// 2. Unsatisfied claim at `!s.more` fails with `Truncated` and `TLV_DETAIL_COUNT_TOO_LARGE` at `claims[0][0]`.
	val_wrapper :: proc(src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return binary.piece_read(src, opts, h, regs, allocator, ctx, &TLV_FMT, &TLV_RULES, TLV_DETAILS, Tlv_Piece, tlv_piece_walk_val, tlv_piece_keep)
	}
	too_big := []u8{TLV_OP_ARR16, 0x01, 0x00, TLV_OP_NUM, 1} // claims 256 items with only 1 item present
	p_big: tape.Pieces
	defer tape.destroy(&p_big)
	testing.expect_value(t, build.read_validate_pieces(too_big[:3], &TLV_FMT, {pieces = &p_big}, context.allocator, Tlv_Piece, val_wrapper), nil)
	testing.expect(t, p_big.more)
	p_big.last = true
	e_big := build.read_validate_pieces(too_big, &TLV_FMT, {pieces = &p_big}, context.allocator, Tlv_Piece, val_wrapper)
	f_big, is_fb := e_big.(tape.Fault)
	testing.expect(t, is_fb && f_big.kind == .Truncated && f_big.detail == TLV_DETAIL_COUNT_TOO_LARGE && f_big.at == 0)
}

// `records_init` framing/path/window validation and `count_short` `u64` overflow guard.
@(test)
binary_records_init_and_count_short :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Bin_Level :: struct {
		base: build.Frame_Level,
		head: u64,
		need: u64,
	}

	src := []u8{0x01, 0x02, 0x03, 0x04}

	// Valid binary framings: `.Concatenated`, `.Elements`, `.Members`.
	for framing in ([3]tape.Framing{.Concatenated, .Elements, .Members}) {
		r: tape.Records
		f: build.Frame(Bin_Level)
		binary.records_init(&r, &f, src, framing, 0, 0, &TLV_FMT, {}, nil, nil)
		defer build.frame_free(&f)
		testing.expect_value(t, r.err, nil)
		testing.expect(t, r.at != .Done)
	}

	// Unsupported framings `.Lines` and `.Seq` fail with `Bad_Option{"framing"}`.
	for bad_framing in ([2]tape.Framing{.Lines, .Seq}) {
		r: tape.Records
		f: build.Frame(Bin_Level)
		binary.records_init(&r, &f, src, bad_framing, 0, 0, &TLV_FMT, {}, nil, nil)
		defer build.frame_free(&f)
		testing.expect_value(t, r.err, tape.Error(tape.Bad_Option{"framing"}))
		testing.expect_value(t, r.at, tape.Records_At.Done)
	}

	// Non-empty path on `.Concatenated` fails with `Bad_Option{"path"}`.
	{
		r: tape.Records
		f: build.Frame(Bin_Level)
		p := []tape.Step{tape.Name("a")}
		binary.records_init(&r, &f, src, .Concatenated, 0, 0, &TLV_FMT, {}, p, nil)
		defer build.frame_free(&f)
		testing.expect_value(t, r.err, tape.Error(tape.Bad_Option{"path"}))
		testing.expect_value(t, r.at, tape.Records_At.Done)
	}

	// Bad `Pieces` window fails with `Piece_Gap`.
	{
		r: tape.Records
		f: build.Frame(Bin_Level)
		pieces := tape.Pieces{from = 10, keep = 4, at = 8}
		binary.records_init(&r, &f, src, .Concatenated, 0, 0, &TLV_FMT, {pieces = &pieces}, nil, nil)
		defer build.frame_free(&f)
		_, is_gap := r.err.(tape.Piece_Gap)
		testing.expect(t, is_gap && r.at == .Done)
	}

	// Deep path (>8) allocates `f.more` via `frame_init` and cleans up via `frame_free`.
	{
		deep: [10]tape.Step
		for i in 0 ..< len(deep) {
			deep[i] = tape.Name("k")
		}
		r: tape.Records
		f: build.Frame(Bin_Level)
		binary.records_init(&r, &f, src, .Elements, 0, 0, &TLV_FMT, {}, deep[:], nil)
		defer build.frame_free(&f)
		testing.expect_value(t, r.err, nil)
		testing.expect(t, f.more != nil)
	}

	// `count_short`: streaming mode (`s.more = true`) clamps overflowing `i + hl + (arg << pair)` to `max(u64)`.
	DETAIL :: u8(7)
	DETAIL_CODES :: binary.Detail_Codes{count_too_large = DETAIL}
	bp := binary.Piece{more = true}
	bp.claims.allocator = context.allocator
	defer delete(bp.claims)

	// Overflow case 1: `arg = max(u64)`, `pair = 0`.
	res_ov1 := binary.count_short(&bp, 0, 10, 9, max(u64), 0, DETAIL_CODES)
	testing.expect_value(t, res_ov1, hook.Walk_Result(0))
	testing.expect_value(t, len(bp.claims), 1)
	testing.expect_value(t, bp.claims[0], [2]u64{10, max(u64)})

	// Overflow case 2: `arg = (max(u64) - 10 - 9) >> 1 + 1`, `pair = 1` (map pairs: `arg << 1` would wrap!).
	huge_pairs := ((max(u64) - 19) >> 1) + 1
	res_ov2 := binary.count_short(&bp, 0, 10, 9, huge_pairs, 1, DETAIL_CODES)
	testing.expect_value(t, res_ov2, hook.Walk_Result(0))
	testing.expect_value(t, len(bp.claims), 2)
	testing.expect_value(t, bp.claims[1], [2]u64{10, max(u64)})

	// Non-overflowing claim records exact `i + hl + (arg << pair)`.
	res_ok := binary.count_short(&bp, 0, 10, 2, 5, 1, DETAIL_CODES)
	testing.expect_value(t, res_ok, hook.Walk_Result(0))
	testing.expect_value(t, len(bp.claims), 3)
	testing.expect_value(t, bp.claims[2], [2]u64{10, 22})

	// OOM on `s.claims` returns `WALK_NO_MEMORY`.
	bp_oom := binary.Piece{more = true}
	bp_oom.claims.allocator = mem.nil_allocator()
	res_oom := binary.count_short(&bp_oom, 0, 4, 1, 10, 0, DETAIL_CODES)
	testing.expect_value(t, u8(res_oom), hook.WALK_NO_MEMORY)

	// Non-streaming (`s == nil` or `!s.more`): fits within `whole` -> 0; exceeds `whole` -> `.Truncated` with detail.
	testing.expect_value(t, binary.count_short(nil, 100, 10, 2, 44, 1, DETAIL_CODES), hook.Walk_Result(0))
	res_short := binary.count_short(nil, 100, 10, 2, 45, 1, DETAIL_CODES)
	testing.expect_value(t, u8(res_short), u8(tape.Fault_Kind.Truncated))
	testing.expect_value(t, u8(u64(res_short) >> 8), DETAIL)
	testing.expect_value(t, u64(res_short) >> 16, u64(10))

	// Non-streaming with `arg = max(u64)` does not overflow and reports `.Truncated`.
	res_huge := binary.count_short(nil, 100, 10, 2, max(u64), 1, DETAIL_CODES)
	testing.expect_value(t, u8(res_huge), u8(tape.Fault_Kind.Truncated))
	testing.expect_value(t, u8(u64(res_huge) >> 8), DETAIL)
}

// --- Synthetic binary parallel header passes for `parallel.odin` ---

@(private = "file")
TLV_SEAM_LEVELS :: 32

@(private = "file")
Tlv_Counts :: struct {
	nodes:    int,
	comments: int,
	levels:   int,
}

@(private = "file")
Tlv_Rel_Pass :: struct {
	i, d, top: u64,
	stack:     [TLV_SEAM_LEVELS]Tlv_Level,
	counts:    [1]Tlv_Counts,
	completed: u64, // root-level items completed while `d == 0`
}

@(private = "file")
Tlv_Abs_Pass :: struct {
	i, d, top: u64,
	c:         int,
	stack:     [TLV_SEAM_LEVELS]Tlv_Level,
}

@(private = "file")
tlv_start_rel :: proc "contextless" (st: ^Tlv_Rel_Pass, i: u64) {
	st^ = {i = i}
}

@(private = "file")
tlv_start_abs :: proc "contextless" (st: ^Tlv_Abs_Pass, i: u64) {
	st^ = {i = i}
}

@(private = "file")
tlv_run_rel :: proc(src: []u8, st: ^Tlv_Rel_Pass, stop: u64) -> binary.Pass_End {
	n := u64(len(src))
	for st.i < stop {
		op, arg, hl, ok := tlv_head(src, st.i)
		if !ok {
			return .Ended
		}
		is_key := st.d > 0 && st.top & TLV_FLAG_OBJECT != 0 && (st.top & 1) == 0
		switch op {
		case TLV_OP_STR:
			if st.i + hl + arg > n {
				return .Ended
			}
			st.i += hl + arg
			st.counts[0].nodes += 1
		case TLV_OP_NUM:
			st.i += hl
			st.counts[0].nodes += 1
		case TLV_OP_ARR8, TLV_OP_ARR16:
			if is_key {
				return .Ended
			}
			st.i += hl
			st.counts[0].nodes += 1
			if arg > 0 {
				if st.d >= TLV_SEAM_LEVELS {
					return .Failed
				}
				st.stack[st.d] = {frame = st.top}
				st.d += 1
				st.top = arg
				st.counts[0].levels = max(st.counts[0].levels, int(st.d))
				continue
			}
		case TLV_OP_OBJ8, TLV_OP_OBJ16:
			if is_key {
				return .Ended
			}
			st.i += hl
			st.counts[0].nodes += 1
			if arg > 0 {
				if st.d >= TLV_SEAM_LEVELS {
					return .Failed
				}
				st.stack[st.d] = {frame = st.top}
				st.d += 1
				st.top = (arg * 2) | TLV_FLAG_OBJECT
				st.counts[0].levels = max(st.counts[0].levels, int(st.d))
				continue
			}
		case TLV_OP_TAG:
			if is_key {
				return .Ended
			}
			st.i += hl
			if st.d >= TLV_SEAM_LEVELS {
				return .Failed
			}
			st.stack[st.d] = {frame = st.top}
			st.d += 1
			st.top = 1 | TLV_FLAG_TAG
			continue
		case:
			return .Ended
		}
		// One item completed: decrement open frames and close exhausted ones; if `d == 0`, count it in `completed`.
		for st.d > 0 {
			st.top -= 1
			if (st.top & TLV_COUNT_MASK) != 0 {
				break
			}
			st.d -= 1
			st.top = st.stack[st.d].frame
		}
		if st.d == 0 {
			st.completed += 1
		}
	}
	return .Stopped
}

@(private = "file")
tlv_run_abs :: proc(src: []u8, st: ^Tlv_Abs_Pass, stop: u64, plan: ^binary.Plan) -> binary.Pass_End {
	n := u64(len(src))
	scratch_part: build.Part
	cut := binary.seam_cut(plan, n)
	for st.i < stop {
		// Place a seam at a clean item boundary (never between object key & value, never inside a tag) once `st.i >= cut`.
		if st.i >= cut && st.d > 0 && (st.top & TLV_FLAG_OBJECT == 0 || (st.top & 1) == 0) && st.top & TLV_FLAG_TAG == 0 {
			plan.parts[len(plan.parts) - 1].to = int(st.i)
			if !binary.plan_seam(plan, st.i, st.top, st.c, st.stack[:st.d], TLV_FLAG_OBJECT, TLV_FLAG_TAG) {
				return .Failed
			}
			cut = binary.seam_cut(plan, n)
		}
		op, arg, hl, ok := tlv_head(src, st.i)
		if !ok {
			return .Ended
		}
		part := &plan.parts[len(plan.parts) - 1] if plan != nil else &scratch_part
		is_key := st.d > 0 && st.top & TLV_FLAG_OBJECT != 0 && (st.top & 1) == 0
		switch op {
		case TLV_OP_STR:
			if st.i + hl + arg > n {
				return .Ended
			}
			st.i += hl + arg
			part.nodes += 1
		case TLV_OP_NUM:
			st.i += hl
			part.nodes += 1
		case TLV_OP_ARR8, TLV_OP_ARR16:
			if is_key {
				return .Ended
			}
			st.i += hl
			part.nodes += 1
			if arg > 0 {
				if st.d >= TLV_SEAM_LEVELS {
					return .Failed
				}
				st.stack[st.d] = {frame = st.top}
				st.d += 1
				st.top = arg
				st.c += 1
				part.levels = max(part.levels, st.c)
				continue
			}
		case TLV_OP_OBJ8, TLV_OP_OBJ16:
			if is_key {
				return .Ended
			}
			st.i += hl
			part.nodes += 1
			if arg > 0 {
				if st.d >= TLV_SEAM_LEVELS {
					return .Failed
				}
				st.stack[st.d] = {frame = st.top}
				st.d += 1
				st.top = (arg * 2) | TLV_FLAG_OBJECT
				st.c += 1
				part.levels = max(part.levels, st.c)
				continue
			}
		case TLV_OP_TAG:
			if is_key {
				return .Ended
			}
			st.i += hl
			if st.d >= TLV_SEAM_LEVELS {
				return .Failed
			}
			st.stack[st.d] = {frame = st.top}
			st.d += 1
			st.top = 1 | TLV_FLAG_TAG
			continue
		case:
			return .Ended
		}
		for st.d > 0 {
			st.top -= 1
			if (st.top & TLV_COUNT_MASK) != 0 {
				break
			}
			if st.top & TLV_FLAG_TAG == 0 {
				st.c -= 1
			}
			st.d -= 1
			st.top = st.stack[st.d].frame
		}
		if st.d == 0 {
			return .Ended
		}
	}
	return .Stopped
}

// Reconciles `sm.completed` items from a relative chunk onto `st` via `binary.pass_complete`.
@(private = "file")
tlv_carry :: proc(st: ^Tlv_Abs_Pass, sm: ^Tlv_Rel_Pass) -> bool {
	if sm.completed == 0 {
		return false
	}
	return binary.pass_complete(st, sm.completed, TLV_COUNT_MASK, TLV_FLAG_TAG).closed
}

@(private = "file")
tlv_plan_parts :: proc(src: []u8, want: int, plan: ^binary.Plan, runner: ^tape.Runner) -> bool {
	return binary.plan_chunks(
		src,
		want,
		plan,
		runner,
		Tlv_Rel_Pass,
		Tlv_Abs_Pass,
		TLV_SEAM_LEVELS,
		TLV_FLAG_TAG,
		tlv_is_container,
		tlv_start_rel,
		tlv_start_abs,
		tlv_run_rel,
		tlv_run_abs,
		tlv_carry,
	)
}

// `parallel.odin`: `seam_cut`, `pass_complete` (with and without `FLAG_TAG`), and
// `typed_part_verdict` (all non-final and final outcomes).
@(test)
binary_parallel_seam_cut_complete_and_verdict :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `seam_cut`.
	testing.expect_value(t, binary.seam_cut(nil, 1000), max(u64))
	plan := binary.Plan{want = 4}
	defer delete(plan.parts)
	append(&plan.parts, build.Part{})
	testing.expect_value(t, binary.seam_cut(&plan, 1000), u64(250))
	append(&plan.parts, build.Part{})
	testing.expect_value(t, binary.seam_cut(&plan, 1000), u64(500))
	append(&plan.parts, build.Part{}, build.Part{})
	testing.expect_value(t, binary.seam_cut(&plan, 1000), max(u64))

	// 2. `pass_complete`: partial decrement, cascading multi-frame close, root close, `FLAG_TAG` vs `0`.
	st := Tlv_Abs_Pass{
		d   = 3,
		c   = 2, // level 1 is a tag, levels 0 and 2 are containers
		top = 3,
	}
	st.stack[0] = {frame = 0}
	st.stack[1] = {frame = 2} // outer container waiting for 2 items
	st.stack[2] = {frame = 1 | TLV_FLAG_TAG} // tag wrapper waiting for 1 item

	r1 := binary.pass_complete(&st, 2, TLV_COUNT_MASK, TLV_FLAG_TAG)
	testing.expect(t, !r1.closed && !r1.child && r1.wait0 == 3 && r1.items == 2 && st.d == 3 && st.top == 1 && st.c == 2)

	// Completing 1 item closes level 2 (container: c->1), feeds +1 into tag (closes tag: c stays 1!), feeds +1 into level 0 (2->1).
	r2 := binary.pass_complete(&st, 1, TLV_COUNT_MASK, TLV_FLAG_TAG)
	testing.expect(t, !r2.closed && r2.child && st.d == 1 && st.top == 1 && st.c == 1)

	// Completing 1 more closes root!
	r3 := binary.pass_complete(&st, 1, TLV_COUNT_MASK, TLV_FLAG_TAG)
	testing.expect(t, r3.closed && st.d == 0 && st.c == 0)

	// `FLAG_TAG == 0` decrements `st.c` for every closed frame.
	st0 := Tlv_Abs_Pass{d = 1, c = 1, top = 1}
	r0 := binary.pass_complete(&st0, 1, TLV_COUNT_MASK, 0)
	testing.expect(t, r0.closed && st0.d == 0 && st0.c == 0)

	// 3. `walk_part_typed` verdict outcomes (non-final and final).
	Verdict_Hook :: struct {
		sp:  int,
		res: hook.Walk_Result,
	}
	Verdict_Walk :: struct {
		h:     ^Verdict_Hook,
		limit: u64,
		depth: u64,
		whole: u64,
	}
	v_init :: proc "contextless" (w: ^Verdict_Walk, _: []u8, h: ^Verdict_Hook, _: [^]Tlv_Level, limit, _: u64, _: tape.Options) {
		w.h, w.limit = h, limit
	}
	v_run :: proc "contextless" (w: ^Verdict_Walk, _, _, _: u64, _: ^hook.Regs) -> hook.Walk_Result {
		return w.h.res
	}
	v_src: [100]u8
	v_regs: hook.Regs
	check_verdict :: proc(res: hook.Walk_Result, to: int, end: bool, sp: int, src: []u8, regs: ^hook.Regs) -> (tape.Error, bool) {
		hk := Verdict_Hook{sp = sp, res = res}
		return binary.walk_part_typed(Verdict_Walk, Tlv_Level, 8, 64, src, 0, to, end, 0, 0, {}, &hk, regs, &hk.sp, &TLV_RULES, TLV_DETAILS, v_init, v_run)
	}
	// Non-final `.Truncated` at `to` -> `(nil, false)`.
	e_nf1, a_nf1 := check_verdict(hook.walk_result(50, u8(tape.Fault_Kind.Truncated)), 50, false, 1, v_src[:], &v_regs)
	testing.expect(t, e_nf1 == nil && !a_nf1)
	// Non-final clean finish (`err == nil`) -> astray!
	e_nf2, a_nf2 := check_verdict(hook.walk_result(50, 0), 50, false, 1, v_src[:], &v_regs)
	testing.expect(t, e_nf2 == nil && a_nf2)
	// Non-final syntax fault -> propagated fault, not astray.
	e_nf3, a_nf3 := check_verdict(hook.walk_result(20, u8(tape.Fault_Kind.Bad_Char)), 50, false, 1, v_src[:], &v_regs)
	f_nf3, is_nf3 := e_nf3.(tape.Fault)
	testing.expect(t, is_nf3 && f_nf3.at == 20 && !a_nf3)
	// Final valid (`pos == to == src_len` and `sp == 1`) -> `(nil, false)`.
	e_f1, a_f1 := check_verdict(hook.walk_result(100, 0), 100, true, 1, v_src[:], &v_regs)
	testing.expect(t, e_f1 == nil && !a_f1)
	// Final trailing bytes (`pos < src_len`) -> `Bad_Char` with `TLV_DETAIL_TRAILING`.
	e_f2, a_f2 := check_verdict(hook.walk_result(80, 0), 100, true, 1, v_src[:], &v_regs)
	f_f2, is_f2 := e_f2.(tape.Fault)
	testing.expect(t, is_f2 && f_f2.kind == .Bad_Char && f_f2.detail == TLV_DETAIL_TRAILING && !a_f2)
	// Final wrong `sp` (`sp != 1`) -> astray!
	e_f3, a_f3 := check_verdict(hook.walk_result(100, 0), 100, true, 2, v_src[:], &v_regs)
	testing.expect(t, e_f3 == nil && a_f3)
}

// `parallel.odin`: `plan_seam`, `plan_chunks` (multi-chunk reconciliation, `FLAG_TAG`, failure & OOM),
// and `depth1_parts` (unwinding from `s.d > 1`, `FLAG_SKIP`, and fallback cases).
@(test)
binary_parallel_plan_chunks_and_depth1 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a root array of 40 nested sub-arrays (including tagged sub-arrays) so seams land at both `d == 1` and `d > 1`.
	buf: [dynamic]u8
	defer delete(buf)
	tlv_push_arr16(&buf, 40)
	for i in 0 ..< 40 {
		if i % 5 == 0 {
			append(&buf, TLV_OP_TAG)
		}
		append(&buf, TLV_OP_ARR8, 6)
		for j in 0 ..< 6 {
			tlv_push_num(&buf, u8(i + j))
		}
	}

	mr: Mock_Runner
	runner := mock_runner_init(&mr, 2)

	// 1. `plan_chunks` produces 4 parts with valid open kinds (tags excluded from `plan.kinds`).
	plan: binary.Plan
	plan.parts.allocator = context.allocator
	plan.seams.allocator = context.allocator
	plan.levels.allocator = context.allocator
	plan.kinds.allocator = context.allocator
	defer {
		delete(plan.parts)
		delete(plan.seams)
		delete(plan.levels)
		delete(plan.kinds)
	}
	pok := tlv_plan_parts(buf[:], 4, &plan, &runner)
	testing.expect(t, pok && len(plan.parts) >= 2)
	testing.expect_value(t, plan.parts[0].from, 0)
	testing.expect_value(t, plan.parts[len(plan.parts) - 1].to, len(buf))
	for k in 1 ..< len(plan.parts) {
		testing.expect(t, plan.parts[k].from == plan.parts[k - 1].to)
		testing.expect(t, len(plan.parts[k].opens) >= 1)
	}

	// 2. `plan_chunks` OOM under `nil_allocator` returns false with 0 leaks.
	oom_plan: binary.Plan
	oom_plan.parts.allocator = mem.nil_allocator()
	oom_plan.seams.allocator = mem.nil_allocator()
	oom_plan.levels.allocator = mem.nil_allocator()
	oom_plan.kinds.allocator = mem.nil_allocator()
	testing.expect(t, !tlv_plan_parts(buf[:], 4, &oom_plan, &runner))

	// 3. `plan_chunks` propagates `.Failed` from `run_rel` and `run_abs`.
	fail_rel :: proc(src: []u8, st: ^Tlv_Rel_Pass, stop: u64) -> binary.Pass_End {
		_, _, _ = src, st, stop
		return .Failed
	}
	fail_plan: binary.Plan
	fail_plan.parts.allocator = context.allocator
	fail_plan.seams.allocator = context.allocator
	fail_plan.levels.allocator = context.allocator
	fail_plan.kinds.allocator = context.allocator
	defer {
		delete(fail_plan.parts)
		delete(fail_plan.seams)
		delete(fail_plan.levels)
		delete(fail_plan.kinds)
	}
	testing.expect(t, !binary.plan_chunks(buf[:], 2, &fail_plan, nil, Tlv_Rel_Pass, Tlv_Abs_Pass, TLV_SEAM_LEVELS, TLV_FLAG_TAG, tlv_is_container, tlv_start_rel, tlv_start_abs, fail_rel, tlv_run_abs, tlv_carry))
	// `want <= 0` returns false without dividing by zero.
	testing.expect(t, !tlv_plan_parts(buf[:], 0, &fail_plan, nil))

	// 4. `depth1_parts`: unwinds nested `s.d > 1` seams to depth-1 element boundaries of the root array.
	D1_Part :: struct {
		from, to: int,
	}
	out: [8]D1_Part
	n_parts, last_top, dok := binary.depth1_parts(buf[:], 4, {runner = &runner}, context.allocator, 3, out[:], Tlv_Level, Tlv_Abs_Pass, TLV_FLAG_OBJECT | TLV_FLAG_TAG, tlv_plan_parts, tlv_run_abs)
	testing.expect(t, dok && n_parts >= 2 && last_top > 0)
	testing.expect_value(t, out[0].from, 3)
	testing.expect_value(t, out[n_parts - 1].to, len(buf))
	for k in 1 ..< n_parts {
		testing.expect(t, out[k].from == out[k - 1].to && out[k].from < out[k].to)
	}

	// `depth1_parts` returns `ok = false` when `want < 2` or nil backing.
	_, _, dok_one := binary.depth1_parts(buf[:], 1, {}, context.allocator, 3, out[:], Tlv_Level, Tlv_Abs_Pass, TLV_FLAG_OBJECT | TLV_FLAG_TAG, tlv_plan_parts, tlv_run_abs)
	testing.expect(t, !dok_one)
	_, _, dok_nil := binary.depth1_parts(buf[:], 4, {}, {}, 3, out[:], Tlv_Level, Tlv_Abs_Pass, TLV_FLAG_OBJECT | TLV_FLAG_TAG, tlv_plan_parts, tlv_run_abs)
	testing.expect(t, !dok_nil)
}

// `parallel.odin`: `validate_parallel` and `build_parallel` on a >64 KiB synthetic TLV payload
// (so `tape.chunk_count(runner, len(src)) >= 2` runs real parallel parts!), covering 1-thread fallback, multi-thread
// validate & build matching 1-thread node-for-node, duplicate keys across parallel binary parts, error propagation,
// trailing bytes, astray fallback, `Budget.steps` fallback, and tight `Budget.memory` OOM.
@(test)
binary_parallel_validate_and_build :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a ~72 KiB TLV root object with 12,000 key-value pairs (repeated keys `"k0".."k31"` across seams):
	// Each pair is `0x03 0x02 'k' <ch>` (4 B) + `0x04 <v>` (2 B) = 6 bytes -> 12,000 * 6 = 72,000 bytes > 64 KiB!
	PAIRS :: 12_000
	src_buf: [dynamic]u8
	defer delete(src_buf)
	reserve(&src_buf, PAIRS * 6 + 16)
	tlv_push_obj16(&src_buf, PAIRS)
	for i in 0 ..< PAIRS {
		k0 := u8('a' + (i % 16))
		k1 := u8('0' + ((i / 16) % 2))
		append(&src_buf, TLV_OP_STR, 2, k0, k1, TLV_OP_NUM, u8(i & 0xFF))
	}
	src := src_buf[:]

	// Shared single-thread reference validate & build fallbacks (with counters to prove parallel path actually ran!).
	@(static) val_fallback_calls: int
	@(static) build_fallback_calls: int
	val_fallback_calls = 0
	build_fallback_calls = 0

	tlv_validate_one :: proc(s: []u8, opts: tape.Options, caller: runtime.Allocator) -> tape.Error {
		val_fallback_calls += 1
		stack: [32]Tlv_Level
		ctx := context
		w := Tlv_Walk_State{stack = raw_data(stack[:]), limit = tape.read_depth(opts), room = len(stack), allocator = caller, ctx = &ctx}
		defer if w.owned {
			hook.levels_free(&w)
		}
		h: hook.No_Hooks
		regs: hook.Regs
		r := tlv_walk_run(s, u64(len(s)), 0, 0, 0, &w, nil, &h, &regs, hook.no_hook)
		if u8(r) == 0 && u64(r) >> 16 < u64(len(s)) {
			r = hook.walk_result(u64(r) >> 16, u8(tape.Fault_Kind.Bad_Char), TLV_DETAIL_TRAILING)
		}
		_, err, _ := hook.walk_error(r, &TLV_RULES)
		return err
	}

	tlv_build_one :: proc(s: []u8, opts: tape.Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
		build_fallback_calls += 1
		walk_one :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			stack: [32]Tlv_Level
			w := Tlv_Walk_State{stack = raw_data(stack[:]), limit = tape.read_depth(opts), room = len(stack), allocator = a, ctx = ctx}
			defer if w.owned {
				hook.levels_free(&w)
			}
			r := tlv_walk_run(src, u64(len(src)), 0, 0, 0, &w, nil, h, regs, build.builder_hook)
			if u8(r) == 0 && u64(r) >> 16 < u64(len(src)) {
				r = hook.walk_result(u64(r) >> 16, u8(tape.Fault_Kind.Bad_Char), TLV_DETAIL_TRAILING)
			}
			rc, err, _ := hook.walk_error(r, &TLV_RULES)
			return rc, err, false
		}
		return build.read_build(s, &TLV_FMT, &TLV_RULES, opts, caller, mt.bound, walk_one, build.builder_finish_dups, reserve = false)
	}

	tlv_part_val :: proc "contextless" (s: []u8, from, to: int, opts: tape.Options, plan: ^binary.Plan, k: int, h: ^hook.No_Hooks, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		stack: [TLV_SEAM_LEVELS]Tlv_Level
		w := Tlv_Walk_State{stack = raw_data(stack[:]), limit = tape.read_depth(opts), room = len(stack)}
		seam := plan.seams[k]
		if seam.d > 0 {
			intrinsics.mem_copy_non_overlapping(w.stack, raw_data(plan.levels[seam.at:]), int(seam.d) * size_of(Tlv_Level))
		}
		return tlv_walk_run(s[:to], u64(len(s)), u64(from), seam.d, seam.top, &w, nil, h, regs, hook.no_hook), false
	}

	tlv_part_build :: proc "contextless" (s: []u8, from, to: int, opts: tape.Options, plan: ^binary.Plan, k: int, h: ^build.Builder, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		stack: [TLV_SEAM_LEVELS]Tlv_Level
		w := Tlv_Walk_State{stack = raw_data(stack[:]), limit = tape.read_depth(opts), room = len(stack)}
		seam := plan.seams[k]
		if seam.d > 0 {
			intrinsics.mem_copy_non_overlapping(w.stack, raw_data(plan.levels[seam.at:]), int(seam.d) * size_of(Tlv_Level))
		}
		return tlv_walk_run(s[:to], u64(len(s)), u64(from), seam.d, seam.top, &w, nil, h, regs, build.builder_hook), false
	}

	mr: Mock_Runner
	runner := mock_runner_init(&mr, 2)
	testing.expect(t, tape.chunk_count(&runner, len(src)) >= 2)

	// 1. 1-thread (`runner == nil`) falls back to `fallback_fn`.
	testing.expect_value(t, binary.validate_parallel(src, {}, &TLV_RULES, context.allocator, tlv_plan_parts, tlv_part_val, tlv_validate_one, TLV_DETAILS), nil)
	testing.expect_value(t, val_fallback_calls, 1)

	ref_doc, ref_err := binary.build_parallel(src, &TLV_FMT, &TLV_RULES, {dups = .Last}, context.allocator, tlv_plan_parts, tlv_part_build, tlv_build_one, TLV_DETAILS)
	testing.expect_value(t, ref_err, nil)
	defer tape.destroy(&ref_doc)
	testing.expect_value(t, build_fallback_calls, 1)

	// 2. Multi-thread `validate_parallel` & `build_parallel` succeed WITHOUT calling fallback!
	val_fallback_calls = 0
	build_fallback_calls = 0
	testing.expect_value(t, binary.validate_parallel(src, {runner = &runner}, &TLV_RULES, context.allocator, tlv_plan_parts, tlv_part_val, tlv_validate_one, TLV_DETAILS), nil)
	testing.expect_value(t, val_fallback_calls, 0)
	testing.expect(t, mr.starts >= 1 && mr.finishes == mr.starts)

	par_doc, par_err := binary.build_parallel(src, &TLV_FMT, &TLV_RULES, {runner = &runner, dups = .Last}, context.allocator, tlv_plan_parts, tlv_part_build, tlv_build_one, TLV_DETAILS)
	testing.expect_value(t, par_err, nil)
	defer tape.destroy(&par_doc)
	testing.expect_value(t, build_fallback_calls, 0)
	testing.expect_value(t, len(par_doc.nodes), len(ref_doc.nodes))
	for n, i in ref_doc.nodes {
		testing.expectf(t, par_doc.nodes[i] == n, "parallel binary node %d mismatch", i)
	}

	// Duplicate policy `.Refuse` on parallel binary build detects earliest duplicate across segments.
	ref_refuse_doc, ref_refuse_err := tlv_build_one(src, {dups = .Refuse}, context.allocator)
	tape.destroy(&ref_refuse_doc)
	build_fallback_calls = 0
	par_refuse_doc, par_refuse_err := binary.build_parallel(src, &TLV_FMT, &TLV_RULES, {runner = &runner, dups = .Refuse}, context.allocator, tlv_plan_parts, tlv_part_build, tlv_build_one, TLV_DETAILS)
	tape.destroy(&par_refuse_doc)
	testing.expect_value(t, build_fallback_calls, 0)
	rf, rf_ok := ref_refuse_err.(tape.Fault)
	pf, pf_ok := par_refuse_err.(tape.Fault)
	testing.expect(t, rf_ok && pf_ok && pf.kind == .Duplicate_Key && pf.at == rf.at)

	// 3. Error propagation in a middle part (corrupt opcode at byte offset ~40,000).
	bad_buf := make([]u8, len(src))
	defer delete(bad_buf)
	copy(bad_buf, src)
	corrupt_at := 3 + 7000 * 6 + 4 // opcode byte of value in pair 7000 (TLV_OP_NUM -> invalid 0xEE)
	bad_buf[corrupt_at] = 0xEE
	val_fallback_calls = 0
	e_mid := binary.validate_parallel(bad_buf, {runner = &runner}, &TLV_RULES, context.allocator, tlv_plan_parts, tlv_part_val, tlv_validate_one, TLV_DETAILS)
	f_mid, is_mid := e_mid.(tape.Fault)
	testing.expect(t, is_mid && f_mid.kind == .Bad_Char && f_mid.at == u64(corrupt_at))

	d_mid, eb_mid := binary.build_parallel(bad_buf, &TLV_FMT, &TLV_RULES, {runner = &runner, dups = .Last}, context.allocator, tlv_plan_parts, tlv_part_build, tlv_build_one, TLV_DETAILS)
	tape.destroy(&d_mid)
	fb_mid, is_bmid := eb_mid.(tape.Fault)
	testing.expect(t, is_bmid && fb_mid.kind == .Bad_Char && fb_mid.at == u64(corrupt_at))

	// 4. Trailing byte in last part propagates `Bad_Char` with `TLV_DETAIL_TRAILING`.
	tr_buf := make([]u8, len(src) + 1)
	defer delete(tr_buf)
	copy(tr_buf, src)
	tr_buf[len(src)] = 0xFF
	e_tr := binary.validate_parallel(tr_buf, {runner = &runner}, &TLV_RULES, context.allocator, tlv_plan_parts, tlv_part_val, tlv_validate_one, TLV_DETAILS)
	f_tr, is_tr := e_tr.(tape.Fault)
	testing.expect(t, is_tr && f_tr.kind == .Bad_Char && f_tr.detail == TLV_DETAIL_TRAILING && f_tr.at == u64(len(src)))

	// 5. `Budget.steps != 0` falls back cleanly to 1-thread `fallback_fn` in both `validate_parallel` and `build_parallel`.
	val_fallback_calls = 0
	testing.expect_value(t, binary.validate_parallel(src, {runner = &runner, budget = {steps = 100}}, &TLV_RULES, context.allocator, tlv_plan_parts, tlv_part_val, tlv_validate_one, TLV_DETAILS), nil)
	testing.expect_value(t, val_fallback_calls, 1)

	build_fallback_calls = 0
	d_steps, e_steps := binary.build_parallel(src, &TLV_FMT, &TLV_RULES, {runner = &runner, budget = {steps = 100}}, context.allocator, tlv_plan_parts, tlv_part_build, tlv_build_one, TLV_DETAILS)
	defer tape.destroy(&d_steps)
	testing.expect(t, e_steps == nil && build_fallback_calls == 1)

	// 6. Tight `Budget.memory` OOM in `build_parallel` falls back cleanly and reports `Exceeded{.Memory}` with 0 leaks.
	d_oom, e_oom := binary.build_parallel(src, &TLV_FMT, &TLV_RULES, {runner = &runner, budget = {memory = 512}}, context.allocator, tlv_plan_parts, tlv_part_build, tlv_build_one, TLV_DETAILS)
	tape.destroy(&d_oom)
	exc_oom, is_exc := e_oom.(tape.Exceeded)
	testing.expect(t, is_exc && exc_oom.kind == .Memory)
}

@(test)
walk_part_typed_reads_post_walk_stack_depth :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Dummy_Hook :: struct {
		sp: int,
	}
	Dummy_Walk :: struct {
		h:     ^Dummy_Hook,
		limit: u64,
		depth: u64,
		whole: u64,
	}
	init_fn :: proc "contextless" (w: ^Dummy_Walk, _: []u8, h: ^Dummy_Hook, _: [^]Tlv_Level, limit, _: u64, _: tape.Options) {
		w.h = h
		w.limit = limit
	}
	run_end_ok :: proc "contextless" (w: ^Dummy_Walk, _, _, _: u64, _: ^hook.Regs) -> hook.Walk_Result {
		// Simulates popping the root array frame during the final part walk (2 -> 1).
		w.h.sp -= 1
		return hook.walk_result(w.whole, 0)
	}
	run_mid_ok :: proc "contextless" (w: ^Dummy_Walk, _, _, _: u64, _: ^hook.Regs) -> hook.Walk_Result {
		// Non-final part ends at `to` with `.Truncated` while still inside the root array (`sp == 2`).
		return hook.walk_result(4, u8(tape.Fault_Kind.Truncated))
	}

	src := [8]u8{1, 2, 3, 4, 5, 6, 7, 8}
	regs: hook.Regs

	hk_end := Dummy_Hook{sp = 2}
	err_end, astray_end := binary.walk_part_typed(Dummy_Walk, Tlv_Level, 8, 64, src[:], 4, 8, true, 0, 0, {}, &hk_end, &regs, &hk_end.sp, &TLV_RULES, TLV_DETAILS, init_fn, run_end_ok)
	testing.expectf(t, err_end == nil && !astray_end && hk_end.sp == 1, "end part: err=%v astray=%v sp=%d", err_end, astray_end, hk_end.sp)

	hk_mid := Dummy_Hook{sp = 2}
	err_mid, astray_mid := binary.walk_part_typed(Dummy_Walk, Tlv_Level, 8, 64, src[:], 0, 4, false, 0, 0, {}, &hk_mid, &regs, &hk_mid.sp, &TLV_RULES, TLV_DETAILS, init_fn, run_mid_ok)
	testing.expectf(t, err_mid == nil && !astray_mid && hk_mid.sp == 2, "mid part: err=%v astray=%v sp=%d", err_mid, astray_mid, hk_mid.sp)
}
