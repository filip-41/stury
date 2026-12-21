package dsv

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The columns a hook of `.Columns` takes, which the pass learns from the first record it reads whole and passes with no
// token in the records after it. Narrow passes (`MASK_COLUMNS not_in C`) use the low 64-bit `Pass.columns` mask
// directly (bit 63 = overflow); masked wide passes (`MASK_COLUMNS <= C`) use all 256 bits (`Pass.columns` +
// `Pass.columns_hi`, bit 255 = overflow).

@(private)
PASS_COLUMN_BITS :: 255

// The bit of column `c` in the 64-bit narrow mask: its own below `hook.COLUMN_BITS` (63), and bit 63 for >= 63.
@(private = "file")
column_bit :: #force_inline proc "contextless" (c: int) -> u64 {
	return u64(1) << u64(min(uint(c), uint(hook.COLUMN_BITS)))
}

@(private = "file")
hi_index :: #force_inline proc "contextless" (c: int) -> int {
	return min(c, PASS_COLUMN_BITS) - 64
}

// Appends a value token for a replayed record's cell to `w.h.replay.cells`.
@(private)
replay_cell :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), base: [^]u8, field_lo, hi: int, esc, lax, quoted: bool) #no_bounds_check {
	w.h.replay.cells[w.h.replay.given] = cell_token(S, base, field_lo, hi, esc, lax, .Value, false, quoted)
	w.h.replay.given += 1
}

// Cold out-of-line lookup for columns >= 64 in wide masked passes (`columns_hi` holds bits 64..255).
@(private = "file", cold)
column_has_hi :: #force_no_inline proc "contextless" (hi: ^[3]u64, c: int) -> bool #no_bounds_check {
	idx := hi_index(c)
	return (hi[idx >> 6] >> (u64(idx) & 63)) & 1 != 0
}

// Whether every bit of the 256-bit column mask is set (every column is taken).
@(private)
column_all_taken :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C)) -> bool {
	return (w.columns & w.columns_hi[0] & w.columns_hi[1] & w.columns_hi[2]) == ~u64(0)
}

// Whether the cell of column `c` of the open record, from `field_lo` to `hi` of the text at `base`, passes with no
// token: the hook of `.Columns` skipped that column's key in the record the pass learnt its columns from, or the hook
// replays the record, and the cell's value token is stored in the hook's `cells`, as `infer` leaves it for
// `columns_close`, or for a hook of `.Cell_Values` is `value`, given with no key, a cell of a replayed record whose
// column it took. A record the hook keeps gives every cell. `esc`, `lax` and `quoted` are as `cell_token` reads them.
@(private)
column_passes :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), base: [^]u8, c, field_lo, hi: int, esc, lax, quoted: bool) -> (passes, value: bool) #no_bounds_check {
	when .Columns in C {
		has: bool
		when MASK_COLUMNS <= C || LAX {
			has = ((w.columns >> u64(c)) & 1 != 0) if intrinsics.expect(uint(c) < 64, true) else column_has_hi(&w.columns_hi, c)
		} else {
			has = (w.columns >> u64(min(uint(c), uint(hook.COLUMN_BITS)))) & 1 != 0
		}
		if !has && w.keep == .None {
			return true, false
		}
		if !w.h.replay.replays {
			return false, false
		}
		when .Cell_Values in C {
			return true, has
		} else {
			// A replayed record has the first record's width, at most `hook.COLUMN_BITS`, the length of `cells`, and a
			// wider one gives no cell past that width (`read_wide`).
			replay_cell(w, base, field_lo, hi, esc, lax, quoted)
			return true, false
		}
	} else {
		return false, false
	}
}

// Gives each cell of `cells` that `infer` reads, of the text at `base`, the token `cell_token` gives it under `infer`:
// an unquoted cell that needs no decode. Out of line, so that a pass holds one copy of `infer_token`'s code.
@(private = "file")
infer_kept :: #force_no_inline proc "contextless" (base: [^]u8, cells: []tape.Token) #no_bounds_check {
	for &t in cells {
		if t.kind == .String && t.spelling == 0 {
			if t.n == 0 {
				t.kind = .Null
			} else {
				t = tape.infer_token(base, t.lo, t.n)
			}
		}
	}
}

// Records that the hook took the key of column `c`, while the pass learns its columns from a record it does not keep.
@(private)
column_taken :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), c: int) #no_bounds_check {
	when .Columns in C {
		if !w.learnt && w.keep == .None {
			when MASK_COLUMNS <= C || LAX {
				if intrinsics.expect(uint(c) < 64, true) {
					w.taken |= u64(1) << u64(c)
				} else {
					idx := hi_index(c)
					w.taken_hi[idx >> 6] |= u64(1) << (u64(idx) & 63)
				}
			} else {
				w.taken |= column_bit(c)
			}
		}
	}
}

// Called before the `End` of a record of `cells` cells that the hook read, of the text at `base`. Adds the cells that
// passed with no token to the hook's `dropped`, or, for a record the hook replays, makes the value tokens of the cells
// `column_passes` kept. In the first record it sets `columns` from the keys the hook took, when the hook's steps are
// `alike` in every record. Columns past that record's last count as taken.
@(private)
columns_close :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, base: [^]u8, cells: int) #no_bounds_check {
	when .Columns in C {
		if w.keep != .None {
			return
		}
		if w.h.replay.replays {
			if opts.infer {
				infer_kept(base, w.h.replay.cells[:w.h.replay.given])
			}
			return
		}
		when MASK_COLUMNS <= C || LAX {
			if w.learnt {
				when intrinsics.type_has_field(H, "dropped") {
					passed: int
					if cells <= 64 {
						mask := (~u64(0) >> u64(64 - cells)) if cells > 0 else 0
						passed = int(intrinsics.count_ones(~w.columns & mask))
					} else {
						passed = int(intrinsics.count_ones(~w.columns))
						limit := hi_index(cells)
						full := limit >> 6
						for i in 0 ..< full {
							passed += int(intrinsics.count_ones(~w.columns_hi[i]))
						}
						if rem := limit & 63; rem != 0 {
							passed += int(intrinsics.count_ones(~w.columns_hi[full] & ((u64(1) << u64(rem)) - 1)))
						}
						if (w.columns_hi[2] >> 63) == 0 && cells > PASS_COLUMN_BITS {
							passed += cells - PASS_COLUMN_BITS
						}
					}
					w.h.dropped += u64(passed)
				}
				return
			}
			// A hook whose steps differ from record to record takes every column of every record.
			if hook_alike(w.h) {
				w.columns = w.taken
				w.columns_hi = w.taken_hi
				if cells < 64 {
					w.columns |= ~u64(0) << u64(cells)
					w.columns_hi = {~u64(0), ~u64(0), ~u64(0)}
				} else if cells <= PASS_COLUMN_BITS {
					hi_c := cells - 64
					word := hi_c >> 6
					w.columns_hi[word] |= ~u64(0) << u64(hi_c & 63)
					for i := word + 1; i < 3; i += 1 {
						w.columns_hi[i] = ~u64(0)
					}
				}
			}
			w.learnt = true
		} else {
			if w.learnt {
				when intrinsics.type_has_field(H, "dropped") {
					passed := int(intrinsics.count_ones(~w.columns & (column_bit(cells) - 1)))
					if w.columns >> 63 == 0 && cells > hook.COLUMN_BITS {
						passed += cells - hook.COLUMN_BITS
					}
					w.h.dropped += u64(passed)
				}
				return
			}
			// A hook whose steps differ from record to record takes every column of every record.
			if hook_alike(w.h) {
				w.columns = w.taken | ~(column_bit(cells) - 1) if cells <= hook.COLUMN_BITS else w.taken
			}
			w.learnt = true
		}
	}
}
