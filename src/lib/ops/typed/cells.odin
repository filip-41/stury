package typed

import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Delimited-text reader hook (`Cells_Reader`): maps row 0's header columns onto struct members and replays
// fixed-width rows directly by column index without per-cell key matching.

// The hook of a read of a delimited text, whose records hold cells by the header's places. Once row 0's keys map
// its columns to members, every later fixed-width record is replayed as each cell arrives with no key, with `b` at its
// column.
Cells_Reader :: struct {
	using reader: Reader,
	replay:       hook.Replay,
	taken:        int,
	learn:        Learn,
	cols:         u8, // saturating count of keys seen in row 0 (caps replay at `hook.COLUMN_BITS`)
	columns:      [hook.COLUMN_BITS]Column, // each column the first record took, in its order
	row:          [2]Record, // the records of a target that is one row, which `one_row` reads its records by
	protocol:     hook.Protocol({.Skips, .Columns, .Cell_Values}, hook.Unused, hook.Unused, hook.Unused),
}

// A column of a replayed record: the record that reads its cell, the member's place, and how a cell with nothing to
// decode is read with no call.
@(private = "file")
Column :: struct {
	rec:    ^Record,
	offset: u32,
	kind:   Read_Kind,
	read:   Cell_Read,
}

when size_of(uintptr) == 8 {
	#assert(size_of(Column) == 16)
}

// How a replayed record reads a cell with nothing to decode.
@(private = "file")
Cell_Read :: enum u8 {
	Hook, // through the hook, as a kind the replay has no read of its own for
	String,
	I64,
	F64,
	Number, // another number kind, through `store_number`
	Bool,
}

// Where a `Cells_Reader` stands in learning its columns.
@(private = "file")
Learn :: enum u8 {
	Before, // no record opened yet
	Learning, // in the first record
	Ready, // the first record mapped every column it took
	Off, // the columns are read by their keys
}

// The open frames while a delimited text's record is open: the read's own, the root list's and the record's.
@(private = "file")
RECORD_SP :: 3

// The delimited reader's hook: `reader_hook` for cells, which learns the columns in the first record and replays the
// records after it as each cell arrives.
cells_hook :: #force_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	if h.replay.replays {
		return replay_cell(h, s, t, number)
	}
	if h.learn == .Ready && t.kind == .Object && t.role == .Value && h.sp == RECORD_SP - 1 && h.replay.fixed {
		// `t.kind == .Object` is constant here so LLVM folds `reader_hook` to only the struct open path.
		r, a := reader_hook(&h.reader, s, t, number, true)
		if a == .Next && h.sp == RECORD_SP {
			// The record's cells come with no keys, each read by its column.
			h.replay.replays = true
			r.b = u64(uintptr(&h.columns[0]))
		}
		return r, a
	}
	return learn_columns(h, s, t, number)
}

// `cells_hook` before columns are mapped: intercepts single-row targets (`one_row`), maps row 0's columns for struct
// targets, and disables replay on non-object rows, non-struct targets, taken columns at index >= `hook.COLUMN_BITS`,
// repeated struct columns, or refusals.
@(private = "file")
learn_columns :: #force_no_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	#partial switch h.learn {
	case .Before:
		if t.kind == .Array && h.sp == 1 {
			#partial switch (^Record)(uintptr(s.b) - size_of(Record)).kind {
			case .Struct, .Required, .Map:
				return one_row(h, s, t)
			}
		}
		if t.role == .Value && h.sp == RECORD_SP - 1 {
			if t.kind == .Object {
				kind := (^Record)(uintptr(s.b) - size_of(Record)).kind
				h.learn = .Learning if kind == .Struct || kind == .Required else .Off
				h.cols = 0
			} else if t.kind == .Array {
				h.learn = .Off
			}
		}
	case .Learning:
		r, a := reader_hook(&h.reader, s, t, number, true)
		if .Dead in h.flags {
			h.learn = .Off
		} else if t.role == .Key {
			col := h.cols
			if h.cols < hook.COLUMN_BITS {
				h.cols += 1
			}
			if a == .Next {
				column := (^Record)(uintptr(r.b) - size_of(Record))
				// Disable replay if a taken column lies at/past `COLUMN_BITS` (bit 63 collapses all trailing columns)
				// or repeats a member under `.Last` (compare `meta`, catching solo record copies on `a,b,a`).
				repeated := col >= hook.COLUMN_BITS
				for taken in h.columns[:h.taken] {
					repeated ||= taken.rec.meta == column.meta
				}
				if repeated {
					h.learn = .Off
				} else {
					read := Cell_Read.Hook
					#partial switch column.kind {
					case .String: read = .String
					case .I64: read = .I64
					case .F64: read = .F64
					case .I8 ..= .I32, .U8 ..= .F32: read = .Number
					case .Bool: read = .Bool
					}
					h.columns[h.taken] = {column, column.offset, column.kind, read}
					h.taken += 1
				}
			}
		} else if t.kind == .End && h.sp == RECORD_SP - 1 {
			h.learn = .Ready
		}
		return r, a
	}
	return reader_hook(&h.reader, s, t, number, true)
}

// Opens the text `t` for a single-row target (a struct or map): copies the target's record into `h.row[0]` with
// `stride = 1` and limit `a = s.c + 1` so row 0 advances `c` to `a`, and any second row hits `grow_list` -> `.Too_Many`
// via `POSITION_BLOCK`.
@(private = "file")
one_row :: #force_no_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.learn = .Off
	h.row[0] = (^Record)(uintptr(s.b) - size_of(Record))^
	h.row[1] = {word = NO_KEY, kind = .End}
	h.row[0].stride = 1
	f, ok := push(&h.reader, s, nil)
	if !ok {
		return refuse_memory(&h.reader, s, t)
	}
	f.b, f.owner, f.seen = u64(uintptr(&POSITION_BLOCK[1])), &POSITION_BLOCK[0], h.frames[0].seen & SEEN_TARGET
	return {s.c + 1, u64(uintptr(&h.row[1])), s.c}, .Next
}

// Reads one token of a replayed fixed-width record: each cell by the column at `b`, and `.End` closing the record.
// Invariants for `#no_bounds_check`: `h.replay.replays` is true only while a fixed-width record is open
// (`h.sp == RECORD_SP >= 1`), no `.Key` or fact tokens arrive inside a replayed record, `s.b` points within
// `h.columns[:h.taken]`, and for plain string cells `t.lo + u64(t.n) <= h.len`.
@(private = "file")
replay_cell :: #force_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) #no_bounds_check {
	if t.kind == .End {
		h.replay.replays = false
		h.sp -= 1
		f := &h.frames[h.sp]
		return {f.a, f.b, f.c + u64((^Record)(uintptr(f.b) - size_of(Record)).stride)}, .Next
	}
	column := (^Column)(uintptr(s.b))
	next := hook.Regs{s.a, s.b + size_of(Column), s.c}
	if t.kind == .String && t.spelling & tape.SPELLING_DECODE == 0 {
		dest := uintptr(s.c) + uintptr(column.offset)
		src := h.base[:h.len]
		switch column.read {
		case .Hook:
		case .String:
			if h.borrow {
				(^string)(dest)^ = string(src[t.lo:][:t.n])
			} else if !copy_span(h, dest, t.lo, int(t.n)) {
				return replay_refuse_memory(h, column.rec, s.c, t)
			}
			return next, .Next
		case .I64:
			if v, ok := spell.integer_short(src, t.lo, t.lo + u64(t.n)); ok {
				(^i64)(dest)^ = v
				return next, .Next
			}
		case .F64:
			if n, ok := spell.number_short(src, t.lo, t.lo + u64(t.n)); ok {
				v := transmute(f64)n.bits if n.kind == .Float else (-0.0 if n.bits == 0 && src[t.lo] == '-' else f64(i64(n.bits)))
				(^f64)(dest)^ = v
				return next, .Next
			}
		case .Number:
			if v, ok := spell.number_short(src, t.lo, t.lo + u64(t.n)); ok && store_number(column.kind, v, dest, t.n) {
				return next, .Next
			}
		case .Bool:
			if bval, bok := match_bool_word(raw_data(src), t.lo, u64(len(src)), t.n); bok {
				(^bool)(dest)^ = bval
				return next, .Next
			}
		}
	}
	return replay_cold(h, s, t, number)
}

// Ends replay and refuses on allocation failure inside a replayed string cell without perturbing `replay_cell`'s CFG.
@(private = "file")
replay_refuse_memory :: #force_no_inline proc "contextless" (h: ^Cells_Reader, rec: ^Record, c: u64, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.replay.replays = false
	return refuse_memory(h, {NO_LIMIT, u64(uintptr(rec)) + size_of(Record), c}, t)
}

// A replayed record's cell its column does not read in place, read through the hook by the column's record. A refusal
// ends the replay, so the record's other tokens reach the refused read's state.
@(private = "file")
replay_cold :: #force_no_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	column := (^Column)(uintptr(s.b))
	r, a := reader_hook(&h.reader, {NO_LIMIT, u64(uintptr(column.rec)) + size_of(Record), s.c}, t, number, true)
	if .Dead in h.flags {
		h.replay.replays = false
		return r, a
	}
	return {s.a, s.b + size_of(Column), s.c}, a
}
