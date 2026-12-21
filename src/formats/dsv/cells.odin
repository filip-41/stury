package dsv

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Tokens of cells and of their keys, and the column tracking of a `.Columns` walk.

// Empty value cell kind: null for TSV/Plain and for CSV under `infer`, otherwise empty string.
@(private, require_results)
empty_cell_kind :: #force_inline proc "contextless" (spec: Spec, infer: bool) -> tape.Kind {
	return .Null if (spec != .Csv || infer) else .String
}

// The token of the cell from `field_lo` to `hi` with role `role`: its span, kind and spelling. `esc` says the span
// holds a TSV backslash or a CSV `""`. `lax` says it holds an ill-formed sequence that `.Invalid_Utf8` tolerated,
// whose decode may be longer than its span. A CSV cell is quoted when its first byte is a quote. A quote at any other
// byte is refused or, under `.Bare_Quote`, is a cell byte. An empty value cell is null for TSV/Plain, and for CSV only
// under `infer` (otherwise unquoted empty CSV cells are empty strings `""`). Under `infer` a value cell that needs no
// decode and is `true`, `false` or a JSON number has that kind. With `quoted` false no quote has been read, so no cell
// is quoted.
@(private)
cell_token :: #force_inline proc "contextless" ($S: Spec, base: [^]u8, field_lo, hi: int, esc, lax: bool, role: tape.Role, infer, quoted: bool) -> tape.Token {
	spelling := tape.SPELLING_DECODE | tape.SPELLING_LAX if lax else 0
	if esc {
		spelling |= tape.SPELLING_DECODE
	}
	lo, n := field_lo, hi - field_lo
	when S == .Csv {
		if quoted {
			// Whether a cell is quoted follows no pattern a branch predicts, so the first byte becomes 0 or 1 and is
			// applied arithmetically.
			q := int(n > 0 && base[field_lo] == '"')
			lo, n = lo + q, n - 2 * q
			spelling |= -u16(q) & tape.SPELLING_QUOTED
		}
	}
	kind := tape.Kind.String
	if role == .Value {
		when S == .Csv {
			if !infer {
				return {u64(lo), u32(n), .String, .Value, spelling}
			}
		}
		if hi == field_lo {
			kind = .Null
		} else if infer && spelling == 0 {
			return tape.infer_token_out(base, u64(lo), u32(n))
		}
	}
	return {u64(lo), u32(n), kind, role, spelling}
}

// Gives the hook the `Key` token of the column `cells`, and returns the hook's action with the span of the record's
// cell from `field_lo` to `hi`, which a `Stop` at the key reports. With `PAST` the cell may lie past the header's last,
// which only `.Ragged` reads, and its key comes from `column_key`. Without it the caller has checked that the cell is
// below the header's width.
@(private)
put_key :: #force_inline proc "contextless" ($PAST: bool, w: ^Pass($S, $H, $LAX, $C), hs: ^hook.Regs, cells: int, field_lo, hi: int, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (a: hook.Action, lo: u64, n: u32) {
	k: tape.Token
	when PAST {
		when .Unkeyed in C {
			k = column_key(nil, w.keys, cells, S)
		} else {
			k = column_key(w.head_src, w.keys, cells, S, &w.placed_col, &w.placed_cand, &w.placed_first)
		}
	} else {
		k = key_at(w.keys, cells)
	}
	// The kind and role are constants, so a hook that tells tokens apart by them folds its whole call away for a key.
	return emit(w, hs, k.lo, k.n, .String, .Key, k.spelling, on), u64(field_lo), u32(hi - field_lo)
}

// Gives a cell as a value token, and returns the action with the cell's span.
@(private)
put_value :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, base: [^]u8, field_lo, hi: int, esc, lax, quoted: bool, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (a: hook.Action, lo: u64, n: u32) {
	t := cell_token(S, base, field_lo, hi, esc, lax, .Value, opts.infer, quoted)
	return emit(w, hs, t.lo, t.n, t.kind, .Value, t.spelling, on), u64(field_lo), u32(hi - field_lo)
}

// Stores the header cell from `field_lo` to `hi` at `w.keys[cells]` as a key token, when `cells` is below
// `len(w.keys)`. A buffer sized from `header_cells` holds every header cell. A walk in pieces appends the key to the
// read's list of keys instead, and returns false when the list cannot grow.
@(private)
put_header_key :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), cells: int, base: [^]u8, field_lo, hi: int, esc, lax: bool) -> bool {
	t := cell_token(S, base, field_lo, hi, esc, lax, .Key, false, true)
	when LAX {
		if w.piece[0] != nil {
			return piece_put_key(w, t)
		}
	}
	if cells < len(w.keys) {
		w.keys[cells] = t
	}
	return true
}

// Gives a cell's column key (unless `no_header`) and then the cell's value, unless the hook skips the key. For the last
// cell of a record, whose key index is the record's cell count.
@(private)
put_cell :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, base: [^]u8, cells: int, field_lo, hi: int, esc, lax: bool, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (a: hook.Action, lo: u64, n: u32) {
	if !opts.no_header {
		if passes, value := column_passes(w, base, cells, field_lo, hi, esc, lax, w.quoted); passes {
			if value {
				return put_value(w, opts, hs, base, field_lo, hi, esc, lax, w.quoted, on)
			}
			return .Skip, 0, 0
		}
		if k, klo, kn := put_key(true, w, hs, cells, field_lo, hi, on); k == .Stop || k == .Skip {
			return k, klo, kn
		}
		column_taken(w, cells)
	}
	return put_value(w, opts, hs, base, field_lo, hi, esc, lax, w.quoted, on)
}

// `keys[i]` with no bounds check, for a caller that has proven `i < len(keys)`.
@(private)
key_at :: #force_inline proc "contextless" (keys: []tape.Token, i: int) -> tape.Token #no_bounds_check {
	return keys[i]
}

// The `Key` token of column `c`: its header cell, or for a column past the header's last, which only `.Ragged` reads, a
// key whose `lo` is a 1-based position that avoids colliding with any numeric header name and holds no bytes of the text.
@(private)
column_key :: #force_inline proc "contextless" (head_src: []u8, keys: []tape.Token, c: int, spec: Spec, pcol: ^int = nil, pcand: ^u64 = nil, pfirst: ^u64 = nil) -> tape.Token {
	if c < len(keys) {
		return key_at(keys, c)
	}
	return placed_key_in(head_src, keys, c, spec, pcol, pcand, pfirst)
}

// Parses a positive base-10 integer without leading zeros from `s`, or returns `(0, false)`.
@(private = "file")
parse_pos_col_num :: #force_inline proc "contextless" (s: []u8) -> (u64, bool) #no_bounds_check {
	if len(s) == 0 || len(s) > 20 || s[0] < '1' || s[0] > '9' {
		return 0, false
	}
	v := u64(0)
	for b in s {
		if b < '0' || b > '9' {
			return 0, false
		}
		d := u64(b - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, true
}

// Builds a 256-bit mask of numeric header names in `[win_lo, win_lo + 256)` using a single pass over `keys`.
@(private = "file")
placed_window :: proc "contextless" (head_src: []u8, keys: []tape.Token, win_lo: u64, spec: Spec) -> (used: [4]u64) #no_bounds_check {
	buf: [24]u8 = ---
	for k in keys {
		if k.n == 0 || k.spelling & (tape.SPELLING_PLACED | tape.SPELLING_LAX) != 0 || int(k.n) > 20 {
			continue
		}
		if k.lo + u64(k.n) > u64(len(head_src)) {
			continue
		}
		raw := head_src[k.lo:][:k.n]
		if k.spelling & tape.SPELLING_DECODE != 0 {
			s, ok := FORMATS[spec].decode(head_src, k, buf[:], nil)
			if !ok {
				continue
			}
			raw = transmute([]u8)s
		}
		if v, ok := parse_pos_col_num(raw); ok && v >= win_lo && v - win_lo < 256 {
			off := v - win_lo
			used[off >> 6] |= u64(1) << (off & 63)
		}
	}
	return
}

// Writes `out` with placed keys starting at `cand^`, skipping any numeric header name in `keys` via 256-bit stack windows.
@(private)
placed_keys_advance :: proc "contextless" (head_src: []u8, keys: []tape.Token, cand: ^u64, spec: Spec, out: []tape.Node) {
	if raw_data(head_src) == nil {
		for &node in out {
			node = {cand^, 0, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_PLACED}
			cand^ += 1
		}
		return
	}
	win_lo := cand^
	used := placed_window(head_src, keys, win_lo, spec)
	for &node in out {
		v := cand^
		for {
			if v < win_lo || v - win_lo >= 256 {
				win_lo = v
				used = placed_window(head_src, keys, win_lo, spec)
			}
			off := v - win_lo
			if (used[off >> 6] >> (off & 63)) & 1 == 0 {
				break
			}
			v += 1
		}
		node = {v, 0, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_PLACED}
		cand^ = v + 1
	}
}

// The key of column `c` past the header's last, out of line because only `.Ragged` reads one. Its `lo` is a 1-based
// position (not an offset) chosen to never collide with any existing numeric header name. `SPELLING_PLACED` with `n` 0
// tells every reader this, so it never reads as text bytes.
@(private = "file", cold)
placed_key_in :: #force_no_inline proc "contextless" (head_src: []u8, keys: []tape.Token, c: int, spec: Spec, pcol: ^int, pcand: ^u64, pfirst: ^u64) -> tape.Token {
	if raw_data(head_src) == nil {
		return {u64(c + 1), 0, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_PLACED}
	}
	if pfirst != nil && c == len(keys) && pfirst^ != 0 {
		return {pfirst^, 0, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_PLACED}
	}
	if pcand != nil && pcol != nil && pcand^ != 0 && c == pcol^ {
		return {pcand^, 0, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_PLACED}
	}
	cand := u64(len(keys) + 1)
	steps := c - len(keys) + 1
	if pcand != nil && pcol != nil && pcand^ != 0 && c > pcol^ {
		cand = pcand^ + 1
		steps = c - pcol^
	}
	win_lo := cand
	used := placed_window(head_src, keys, win_lo, spec)
	v := cand
	for step := 0; step < steps; step += 1 {
		for {
			if v < win_lo || v - win_lo >= 256 {
				win_lo = v
				used = placed_window(head_src, keys, win_lo, spec)
			}
			off := v - win_lo
			if (used[off >> 6] >> (off & 63)) & 1 == 0 {
				break
			}
			v += 1
		}
		if step + 1 < steps {
			v += 1
		}
	}
	if pfirst != nil && c == len(keys) {
		pfirst^ = v
	}
	if pcol != nil && pcand != nil {
		pcol^, pcand^ = c, v
	}
	return {v, 0, .String, .Key, tape.SPELLING_DECODE | tape.SPELLING_PLACED}
}

// A run of a record's cells in the block at `pos` of the text at `base`. `d` holds the delimiters that end the run's
// cells, `esc_ends` the separators that end a cell holding an escape, and `lax_ends` those that end a cell holding an
// ill-formed sequence `.Invalid_Utf8` tolerated.
@(private)
Cell_Run :: struct {
	base:     [^]u8,
	pos:      int,
	d:        u64,
	esc_ends: u64,
	lax_ends: u64,
}

// Gives the cells of a record wider than `width` up to the one that ends at `width`'s delimiter, then returns the fault
// at that delimiter. With `keys` the record is headed, so each cell has a `Key` before it.
@(private, cold)
read_wide :: #force_no_inline proc "contextless" (keys: bool, w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, run: Cell_Run, field_lo, cells, width: int, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> hook.Walk_Result {
	// `last` is the delimiter that ends the cell numbered `width - 1`, the first cell past the width's delimiters.
	last := run.d
	for _ in 1 ..< width - cells {
		last &= last - 1
	}
	last &= -last
	dm := run.d & (last | (last - 1))
	sub := Cell_Run{run.base, run.pos, dm, run.esc_ends, run.lax_ends}
	r: hook.Walk_Result
	done: bool
	if keys {
		_, _, r, done = values_run(true, true, false, true, w, opts, hs, sub, field_lo, cells, on)
	} else {
		_, _, r, done = values_run(true, false, false, true, w, opts, hs, sub, field_lo, cells, on)
	}
	if done {
		return r
	}
	return hook.bad(run.pos + int(intrinsics.count_trailing_zeros(last)), .Bad_Width, Detail.Too_Many)
}

// Gives a run of a headed record's cells under `.Ragged` once it reaches the header's width, each after its column's
// key.
@(private, cold)
read_ragged :: #force_no_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, run: Cell_Run, field_lo, cells: int, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (next_lo, count: int, r: hook.Walk_Result, done: bool) {
	return values_run(true, true, true, true, w, opts, hs, run, field_lo, cells, on)
}

// Gives a run of an unheaded record's cells out of line so `pass_with` does not inline three extra `values_run` copies
// for `Dsv_Options.no_header`.
@(private, cold)
read_no_header :: #force_no_inline proc "contextless" (plain, quoted: bool, w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, run: Cell_Run, field_lo, cells: int, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (next_lo, count: int, r: hook.Walk_Result, done: bool) {
	return values_run_for(false, plain, quoted, w, opts, hs, run, field_lo, cells, on)
}

// Gives a run of a record's cells as values, from the cell at `field_lo` numbered `cells`, and returns the first byte
// and number of the cell past the run. `ESC` compiles the escape test and the ill-formed UTF-8 test in or out, chosen
// per block. With `KEYS` the record is headed, so each cell's column key precedes its value and the cell's own number
// is that key's index. `PAST` lets that index pass the header's last cell, for `.Ragged`. `QUOTES` compiles in the test
// of a quoted cell, which a text with no quote so far does not need.
@(private = "file")
values_run :: #force_inline proc "contextless" ($ESC, $KEYS, $PAST, $QUOTES: bool, w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, run: Cell_Run, field_lo, cells: int, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (next_lo, count: int, r: hook.Walk_Result, done: bool) {
	dm := run.d
	next_lo, count = field_lo, cells
	// Batched upfront room check for `build.Rows_Builder` so all cells in `dm` fit without per-cell room tests.
	when H == build.Rows_Builder && !LAX && .Keeps not_in C && .Columns not_in C {
		need := u64(intrinsics.count_ones(dm)) * size_of(tape.Node)
		if intrinsics.expect(u64(w.rooms) - hs.a >= need, true) {
			for dm != 0 {
				k := intrinsics.count_trailing_zeros(dm)
				at := run.pos + int(k)
				dm &= dm - 1
				esc, lax := false, false
				when ESC {
					esc = run.esc_ends & (u64(1) << k) != 0
					lax = run.lax_ends & (u64(1) << k) != 0
				}
				t := cell_token(S, run.base, next_lo, at, esc, lax, .Value, opts.infer, QUOTES)
				a: hook.Action
				hs^, a = on(w.h, hs^, t)
				if intrinsics.expect(a == .Stop, false) {
					return next_lo, count, stopped(u64(next_lo), u32(at - next_lo)), true
				}
				count += 1
				next_lo = at + 1
			}
			return
		}
	}
	for dm != 0 {
		k := intrinsics.count_trailing_zeros(dm)
		at := run.pos + int(k)
		dm &= dm - 1
		esc, lax := false, false
		when ESC {
			esc = run.esc_ends & (u64(1) << k) != 0
			lax = run.lax_ends & (u64(1) << k) != 0
		}
		when KEYS {
			// A key the hook skips has its cell passed with no token.
			if passes, value := column_passes(w, run.base, count, next_lo, at, esc, lax, QUOTES); passes {
				if value {
					if a, lo, n := put_value(w, opts, hs, run.base, next_lo, at, esc, lax, QUOTES, on); a == .Stop {
						return next_lo, count, stopped(lo, n), true
					}
				}
				count += 1
				next_lo = at + 1
				continue
			}
			ka, klo, kn := put_key(PAST, w, hs, count, next_lo, at, on)
			if ka == .Stop {
				return next_lo, count, stopped(klo, kn), true
			}
			if ka == .Skip {
				count += 1
				next_lo = at + 1
				continue
			}
			column_taken(w, count)
		}
		if a, lo, n := put_value(w, opts, hs, run.base, next_lo, at, esc, lax, QUOTES, on); a == .Stop {
			return next_lo, count, stopped(lo, n), true
		}
		count += 1
		next_lo = at + 1
	}
	return
}

// The fewest cells a header has for a walk to take the cells of its learnt columns by mask, as `MASK_COLUMNS` says. A
// narrower record costs less cell by cell.
@(private)
MASKED_WIDTH :: 12

// `values_run` of a headed record's cells for a hook of `.Columns` whose columns are learnt: the cells of columns it
// takes are read one by one, and the cells between them pass with no token and no test. Bits 0..254 of `columns` track
// individual columns and bit 255 covers every column from 255 on.
@(private = "file")
values_masked :: #force_inline proc "contextless" (plain, quoted: bool, w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, run: Cell_Run, field_lo, cells: int, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (next_lo, count: int, r: hook.Walk_Result, done: bool) #no_bounds_check {
	v := unmasked(w)
	dm := run.d
	next_lo, count = field_lo, cells
	n_cells := int(intrinsics.count_ones(dm))
	high := u64(0) - (w.columns_hi[2] >> 63)
	taken := high
	if count < PASS_COLUMN_BITS {
		word := count >> 6
		shift := u64(count & 63)
		cur := w.columns if word == 0 else w.columns_hi[word - 1]
		lo := cur >> shift
		if shift != 0 {
			nxt := w.columns_hi[word] if word < 3 else high
			lo |= nxt << (64 - shift)
		}
		taken = lo
	}
	taken &= ~u64(0) >> u64(64 - n_cells)
	if intrinsics.expect(taken == 0, true) {
		return run.pos + 64 - int(intrinsics.count_leading_zeros(dm)), count + n_cells, 0, false
	}
	for taken != 0 {
		for skip := intrinsics.count_trailing_zeros(taken); skip != 0; skip -= 1 {
			next_lo = run.pos + int(intrinsics.count_trailing_zeros(dm)) + 1
			dm &= dm - 1
			count += 1
			taken >>= 1
		}
		taken >>= 1
		k := intrinsics.count_trailing_zeros(dm)
		at := run.pos + int(k)
		dm &= dm - 1
		esc, lax := false, false
		if !plain {
			esc = run.esc_ends & (u64(1) << k) != 0
			lax = run.lax_ends & (u64(1) << k) != 0
		}
		// Enforced by scan_learn_record (scan_record.odin:123): replays only when record width <= hook.COLUMN_BITS (63).
		if w.h.replay.replays {
			when .Cell_Values in C {
				if a, lo, n := put_value(v, opts, hs, run.base, next_lo, at, esc, lax, quoted, on); a == .Stop {
					return next_lo, count, stopped(lo, n), true
				}
			} else {
				replay_cell(w, run.base, next_lo, at, esc, lax, quoted)
			}
			count += 1
			next_lo = at + 1
			continue
		}
		ka, klo, kn := put_key(false, v, hs, count, next_lo, at, on)
		if ka == .Stop {
			return next_lo, count, stopped(klo, kn), true
		}
		if ka == .Skip {
			count += 1
			next_lo = at + 1
			continue
		}
		if a, lo, n := put_value(v, opts, hs, run.base, next_lo, at, esc, lax, quoted, on); a == .Stop {
			return next_lo, count, stopped(lo, n), true
		}
		count += 1
		next_lo = at + 1
	}
	if dm != 0 {
		count += int(intrinsics.count_ones(dm))
		next_lo = run.pos + 64 - int(intrinsics.count_leading_zeros(run.d))
	}
	return
}

// `values_run` with the tests the block needs: no escape or ill-formed UTF-8 test in a `plain` block, where no cell
// holding either ends, and no quoted-cell test while the text has held no quote.
@(private)
values_run_for :: #force_inline proc "contextless" ($KEYS: bool, plain, quoted: bool, w: ^Pass($S, $H, $LAX, $C), opts: Pass_Options, hs: ^hook.Regs, run: Cell_Run, field_lo, cells: int, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (next_lo, count: int, r: hook.Walk_Result, done: bool) {
	when KEYS && MASK_COLUMNS <= C {
		// A record the hook keeps gives every cell.
		if w.learnt && w.keep == .None && !column_all_taken(w) {
			return values_masked(plain, quoted, w, opts, hs, run, field_lo, cells, on)
		}
	}
	when S == .Csv {
		if plain && !quoted {
			return values_run(false, KEYS, false, false, w, opts, hs, run, field_lo, cells, on)
		}
		if plain {
			return values_run(false, KEYS, false, true, w, opts, hs, run, field_lo, cells, on)
		}
		return values_run(true, KEYS, false, true, w, opts, hs, run, field_lo, cells, on)
	} else {
		if plain {
			return values_run(false, KEYS, false, false, w, opts, hs, run, field_lo, cells, on)
		}
		return values_run(true, KEYS, false, false, w, opts, hs, run, field_lo, cells, on)
	}
}

// Stores the header's cells that the delimiters `run.d` end as the `Key` tokens that name its columns' cells, from the
// cell at `field_lo` numbered `cells`, and returns the first byte and number of the cell past them. `done` is true
// when a walk in pieces cannot grow its list of keys.
@(private)
header_run :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), run: Cell_Run, plain: bool, field_lo, cells: int) -> (next_lo, count: int, r: hook.Walk_Result, done: bool) {
	dm := run.d
	next_lo, count = field_lo, cells
	for dm != 0 {
		k := intrinsics.count_trailing_zeros(dm)
		at := run.pos + int(k)
		dm &= dm - 1
		esc, lax := false, false
		if !plain {
			esc = run.esc_ends & (u64(1) << k) != 0
			lax = run.lax_ends & (u64(1) << k) != 0
		}
		if !put_header_key(w, count, run.base, next_lo, at, esc, lax) {
			return next_lo, count, hook.walk_result(u64(at), hook.WALK_NO_MEMORY), true
		}
		count += 1
		next_lo = at + 1
	}
	return
}
