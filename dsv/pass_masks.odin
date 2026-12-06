package dsv

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Pass state, capability flags, layout invariants, and 64-byte block mask helpers shared by `pass` (`pass.odin`),
// token emission (`tokens.odin`/`cells.odin`), and parallel chunk scanning (`parallel_plan.odin`).

// The state a pass carries from one block to the next, including the open record's. `rec_lo` is the first byte
// of the record that holds the cursor, `field_lo` the first byte of its open cell, `cells` the number of cells it has
// ended, and `width` the first record's cell count, 0 until a record sets it. A record opens at its first separator.
// An empty line, or a line holding only a CR, is no record, makes no tokens and sets no width.
@(private)
Pass :: struct($S: Spec, $H: typeid, $LAX: bool, $C: hook.Capabilities) {
	n:          int,
	h:          ^H,
	// Masks the last block left for this one. `in_quote` is all ones while a quoted cell is open, `start` has bit 0
	// set when byte 0 follows a separator, `close` bit 0 set after a closing quote, `cr` bit 0 set when the last byte
	// is a CR with no LF yet, and `esc` is 1 after an odd run of backslashes at the last byte. `line` has bit 0 set
	// when the last block ended with an LF, `in_comment` when it ended inside a comment line.
	in_quote:   u64,
	start:      u64,
	close:      u64,
	cr:         u64,
	esc:        u64,
	line:       u64,
	in_comment: u64,
	// The address one past the hook's room for nodes, for a hook with `.Rooms`.
	rooms:      uintptr,
	utf8:       kernel.Utf8_State,
	rec_lo:     int,
	field_lo:   int,
	cells:      int,
	width:      int,
	widest:     int, // the most cells a record had
	// The header's cells as the `Key` tokens a data cell names its column with.
	keys:       []tape.Token,
	// With `.Columns`, the columns whose keys the hook takes: bits 0..63 in `columns`, bits 64..254 and bit 255
	// (overflow) in `columns_hi`. Keeping the low 64 bits as a plain `u64` avoids array indexing on tables <= 64 cols.
	columns:    u64,
	taken:      u64,
	learnt:     bool,
	// One more than the containers the walk may still open, 0 once it opened one past `Budget.steps` (`max(u64)` when
	// no step budget is active). Kept unconditionally so `Pass(..., false, C)` and `Pass(..., true, C)` share layout.
	steps:      [1]u64,
	// The read of a text in pieces whose window the pass reads, nil for a whole text.
	piece:      [1]^Piece,
	tolerate:   tape.Tolerances,
	delim:      u8,
	keep:       Kept, // how the hook keeps the open record, or the text with `keep_root`
	keep_root:  bool,
	// Whether the cell open at the block's end holds a backslash in a TSV text, or a `""` in a CSV text.
	field_esc:  bool,
	// Whether the last block held a byte past 0x7F, whose sequence this block may continue.
	prev_high:  bool,
	in_header:  bool, // the header is the record being read
	open:       bool, // the open record has made its opening token
	muted:      bool, // the hook passed the open record over
	// Whether any block so far has held a quote byte. While it is false, a block with no quote runs the path that
	// judges no quotes and keeps no quoted-cell state.
	quoted:     bool,
	// Whether the cell open at the block's end holds an ill-formed sequence `.Invalid_Utf8` tolerated. Only a pass that
	// gives tokens sets it.
	open_ill:   bool,
	// The walk starts inside the text's `Array` and gives no opening of it, as a walk of one record as the root of a
	// text of its bytes, or of a part of a text past its first, does.
	opened:     bool,
	// The walk ends inside the text's `Array` and gives no `End` of it, as a walk of one record, or of a part of a text
	// before its last, does.
	unclosed:   bool,
	// With `opened`, the walk reads a record it passed again for its hook, from the record's first byte to its `End`.
	again:      bool,
	p:          Pass_Options, // the options the walk was started with, which a walk again reads under
	leveled:    bool, // the hook's levels hold a record's
	// One past the first byte of the comment lines no record has followed yet, so 0 means none is held.
	held:       int,
	// The comment lines before this byte precede the header and were given as the text's own.
	given:      int,
	tolerated:  bool, // the walk took a rule of `tolerate`
	// High 192 bits (columns 64..254, plus bit 255 overflow) of the `.Columns` masks, kept cold at the end of `Pass`.
	columns_hi: [3]u64,
	taken_hi:   [3]u64,
}

// The bit a read of one record sets in its pass's capabilities. Such a pass starts at the record's first byte in the
// whole text and ends after the first LF outside a quoted cell, which it finds as it reads, with the walk's result at
// the byte past it. The bytes of a block past that LF are not judged.
@(private)
ONE_RECORD :: transmute(hook.Capabilities)u32(1 << 31)

// The bit of the pass's capabilities of a walk of a header of `MASKED_WIDTH` cells or more for an `alike` hook of
// `.Columns` in a CSV text, whose pass takes the cells of the columns it learnt by mask (`values_masked`). It is a pass
// of its own so that a narrow text's pass has none of its code.
@(private)
MASK_COLUMNS :: transmute(hook.Capabilities)u32(1 << 30)

// The bit of the pass's capabilities of a validate's floor pass over a window of a text in pieces: it bounds its block
// loop once per window at `stop` and counts whole-window validate records without keeping the `LAX` pass live.
@(private)
PIECE_WINDOW :: transmute(hook.Capabilities)u32(1 << 29)

// The pass's own bits lie past the hook's capabilities, and no field of `Pass` depends on its capabilities, so a walk
// reads one pass as another of the same walk with other bits (`walk_text`, `values_masked`, piece window validate).
#assert(int(max(hook.Capability)) < 29)
#assert(size_of(Pass(.Csv, hook.No_Hooks, false, {})) == size_of(Pass(.Csv, hook.No_Hooks, true, ONE_RECORD + MASK_COLUMNS + PIECE_WINDOW)))
#assert(offset_of(Pass(.Csv, hook.No_Hooks, false, {}), steps) == offset_of(Pass(.Csv, hook.No_Hooks, true, ONE_RECORD + MASK_COLUMNS + PIECE_WINDOW), steps))
#assert(offset_of(Pass(.Csv, hook.No_Hooks, false, {}), piece) == offset_of(Pass(.Csv, hook.No_Hooks, true, ONE_RECORD + MASK_COLUMNS + PIECE_WINDOW), piece))
#assert(offset_of(Pass(.Csv, hook.No_Hooks, false, {}), tolerated) == offset_of(Pass(.Csv, hook.No_Hooks, true, ONE_RECORD + MASK_COLUMNS + PIECE_WINDOW), tolerated))

// Strips `MASK_COLUMNS` for `values_masked` while keeping `LAX`.
@(private)
unmasked :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C)) -> ^Pass(S, H, LAX, C - MASK_COLUMNS) {
	return (^Pass(S, H, LAX, C - MASK_COLUMNS))(w)
}

// Views `w` as `LAX=true` without `MASK_COLUMNS` or `PIECE_WINDOW` so `pass_with` and cold out-of-line helpers share
// one instance across `LAX`, `MASK_COLUMNS`, and `PIECE_WINDOW` without changing `pass_default`'s specialized hot path.
@(private)
as_lax :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C)) -> ^Pass(S, H, true, C - MASK_COLUMNS - PIECE_WINDOW) {
	return (^Pass(S, H, true, C - MASK_COLUMNS - PIECE_WINDOW))(w)
}

// How a hook keeps a record or the text, from its answer at the opening token.
@(private)
Kept :: enum u8 {
	None,
	Whole, // `Keep`
	Stubs, // `Keep_Stubs`
}

// Returns the CR bytes with no LF after them in `bad`, leaving out bit 63, whose CR the next block judges. `carried` is
// true when a CR from the block before, `last` bit 0, has no LF at byte 0 here, and the fault is then at `pos - 1`.
@(private = "file")
cr_fault :: #force_inline proc "contextless" (last, cr, nl: u64) -> (bad: u64, carried: bool) {
	return cr & ~(nl >> 1) & ~(u64(1) << 63), last & ~nl != 0
}

// Checks CR-without-LF faults for a block and returns the fault offset (or -1) plus the carried CR bit for the next block.
@(private)
check_cr_fault :: #force_inline proc "contextless" (last_cr, crm, nl: u64, pos: int) -> (fault: int, next_cr: u64) {
	bad, carried := cr_fault(last_cr, crm, nl)
	fault = -1
	if carried {
		fault = pos - 1
	} else if bad != 0 {
		fault = pos + int(intrinsics.count_trailing_zeros(bad))
	}
	return fault, crm >> 63
}

// Evaluates an unquoted CSV block's separators, CR faults, and carry bits.
@(private)
csv_unquoted_block :: #force_inline proc "contextless" (d, nl, crm, last_cr: u64, pos: int) -> (seps, lfs, start, next_cr: u64, fault: int) {
	seps = d | nl
	lfs = nl
	fault, next_cr = check_cr_fault(last_cr, crm, nl, pos)
	start = seps >> 63
	return
}

// Evaluates a quoted CSV block via `prefix_xor`, handling `.Bare_Quote` tolerance, CR faults, and carry masks.
@(private)
csv_quoted_block :: #force_inline proc "contextless" (
	$T: kernel.Tier, $EMIT: bool,
	q0, d, nl, crm, valid, in_quote0, start0, close0, last_cr0: u64,
	pos: int, tolerate: tape.Tolerances, tolerated: ^bool,
) -> (seps, lfs, cr, bs, in_quote, start, close, last_cr: u64, fault: int) {
	q := q0
	instr, closing, bad, bare: u64
	carried: bool
	for {
		instr = kernel.prefix_xor(T, q) ~ in_quote0
		open := q & instr
		closing = q & ~instr
		seps = (d | nl) & ~instr
		lfs = nl & ~instr
		cr = crm & ~instr
		after := closing << 1 | close0
		bare = open & ~(seps << 1 | start0 | after)
		bad = bare | after & ~(q | d | nl | crm | ~valid)
		cr_bad, c := cr_fault(last_cr0, cr, nl)
		bad |= cr_bad
		carried = c
		first := bad & -bad
		if bare & first == 0 || .Bare_Quote not_in tolerate {
			break
		}
		q &~= first
		tolerated^ = true
	}
	when EMIT {
		bs = (closing << 1 | close0) & q
	}
	fault = -1
	if carried {
		fault = pos - 1
	} else if bad != 0 {
		fault = pos + int(intrinsics.count_trailing_zeros(bad))
	}
	in_quote = u64(0) - (instr >> 63)
	start = seps >> 63
	close = closing >> 63
	last_cr = cr >> 63
	return
}

// Returns the masks of a CSV block's quotes `q` and separators `seps`: the bytes inside quoted cells, the closing
// quotes, the separators outside quoted cells, and the bare quotes. A quote opens a cell only at a cell's first byte,
// and one that opens a run anywhere else is bare. `in_quote` is all ones when the block starts inside a quoted cell,
// and `start` and `close` have bit 0 set when its byte 0 follows a separator or a closing quote.
@(private)
quote_masks :: #force_inline proc "contextless" ($T: kernel.Tier, q, seps, in_quote, start, close: u64) -> (instr, closing, outside, bare: u64) {
	instr = kernel.prefix_xor(T, q) ~ in_quote
	closing = q & ~instr
	outside = seps & ~instr
	bare = q & instr & ~(outside << 1 | start | closing << 1 | close)
	return
}

// Returns the block's bytes that are inside a comment line, and the LFs that end such a line. `starts` has a bit at
// each comment byte that begins a line outside a quoted cell, and `in_comment` says the block starts inside a comment
// line. The LF that ends a comment line is not a comment byte, it is returned in `lfs`.
@(private)
comment_span :: #force_inline proc "contextless" (nl, starts: u64, in_comment: bool) -> (bytes: u64, lfs: u64) {
	if in_comment {
		if nl == 0 {
			return ~u64(0), 0
		}
		first := nl & -nl
		bytes |= first - 1
		lfs |= first
	}
	for s := starts; s != 0; s &= s - 1 {
		k := u64(intrinsics.count_trailing_zeros(s))
		rest := nl & (~u64(0) << k)
		if rest == 0 {
			bytes |= ~u64(0) << k
		} else {
			first := rest & -rest
			bytes |= (first - 1) & ~((u64(1) << k) - 1)
			lfs |= first
		}
	}
	return
}

// Returns the walk's result for a hook that stopped on the token at `lo` of `n` bytes.
@(private)
stopped :: #force_inline proc "contextless" (lo: u64, n: u32) -> hook.Walk_Result {
	return hook.walk_result(lo + u64(n), hook.WALK_STOPPED)
}

// Returns the walk's result for a fault of `kind` at `at` with `detail`.
@(private)
fault_at :: #force_inline proc "contextless" (at: u64, kind: tape.Fault_Kind, detail := Detail.None) -> hook.Walk_Result {
	return hook.walk_result(at, u8(kind), u8(detail))
}

// Starts walk `w` of a text of `n` bytes for hook `h` under `p`: at the first line and offset, with the steps
// `Budget.steps` leaves, and the room and the columns the hook's capabilities ask for.
@(private)
pass_start :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), n: int, h: ^H, p: Pass_Options, steps: u64) {
	w.n, w.h, w.delim, w.tolerate, w.start, w.line = n, h, p.delim, p.tolerate, 1, 1
	w.steps[0] = steps_left(steps)
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	when .Columns in C {
		w.columns = ~u64(0)
		w.columns_hi = {~u64(0), ~u64(0), ~u64(0)}
	}
}

// What `Pass.steps` starts with for `Budget.steps` `steps`: one more, so that 0 says the walk opened one past them, and
// every container for a budget of none.
@(private = "file")
steps_left :: #force_inline proc "contextless" (steps: u64) -> u64 {
	return steps + 1 if steps != 0 && steps < max(u64) else max(u64)
}

// The result `r` of walk `w`, as `WALK_STEPS` at the byte it stopped when its hook was stopped by the steps run out.
@(private)
steps_ended :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), r: hook.Walk_Result) -> hook.Walk_Result {
	when LAX {
		return hook.steps_result(r, w.steps[0])
	}
	return r
}
