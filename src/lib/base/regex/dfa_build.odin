#+private
package regex

// The subset construction of the automaton in dfa.odin.
//
// A state is the program's threads after the characters read so far, with the class of the last character. A thread is
// a reading item, or an instruction whose closure is still to be followed. An assertion reads the class of the
// character after its place, so closures are followed as the next symbol is read, whose class the table knows.
//
// Every step of the build is charged to a single budget (`Builder.work`) and the build gives up past DFA_MAX_WORK. So
// its time and working memory are bounded by the budget whatever the pattern. The working memory is freed before the
// build returns and only the automaton is kept.

import "core:mem"
import "core:slice"

@(private = "file")
DFA_MAX_STATES :: 1024
@(private = "file")
DFA_INNER_MAX_STATES :: 256
@(private = "file")
DFA_MAX_TABLE :: 1 << 18 // entries of the table, its rows times their stride

// Set on an entry of a `first` or `last` table while it is built, as an offset. The automaton keeps it as FIRST_ENDS.
@(private = "file")
BUILD_FIRST_ENDS :: u32(1) << 31

// The states found so far. `ids` maps each state's key, its threads followed by the class before them, to its row.
// `sets` holds the keys and `table` the transitions.
@(private = "file")
States :: struct {
	ids:    map[string]u32,
	sets:   [dynamic][]u32, // in the order of their rows, after the rows that have no key
	table:  [dynamic]u32,
	stride: u32,
}

// Returns the automaton for `re`, allocated through `out`, or nil when the program has an instruction it does not run
// or a cap is passed. With `spans` it also builds `first` and `last` when the program allows (if `first`/`last` hits a
// cap without OOM, the `whether` automaton is still returned with `first`/`last == nil`). The build's working memory
// comes from `tmp` and is freed before it returns. The build gives up when an allocation of either gate has failed.
@(require_results)
build_dfa :: proc(re: ^Regex, spans: bool, out, tmp: ^Gate) -> ^Dfa {
	if out.failed || out.inner.procedure == nil { out.failed = true; return nil }
	if tmp.failed || tmp.inner.procedure == nil { tmp.failed = true; return nil }
	allocator := gate_allocator(out)
	initial: [4096]byte = ---
	arena: Scratch_Arena
	scratch_arena_init(&arena, tmp.inner, block_size = 8192, initial = initial[:])
	defer scratch_arena_destroy(&arena)
	dfa_tmp := Gate{inner = scratch_arena_allocator(&arena), spare = tmp.spare[tmp.used:]}
	defer tmp.failed ||= dfa_tmp.failed
	context.allocator = gate_allocator(&dfa_tmp)

	b := Builder{atoms_ctx = {re = re, gate = &dfa_tmp}}
	if !leading_looks(&b) || !enumerate_items(&b) { return nil }
	n := len(b.items)
	b.pc_seen = make([]u32, len(re.insts))
	b.item_seen = make([]u32, n)
	b.in_set = make([]u32, n + len(re.insts))
	b.after = make([]After, n)
	if !charge(&b, 0) { return nil }
	for i in 0 ..< n {
		if b.items[i].atom != MATCH_ITEM {
			b.after[i] = after_read(&b, i)
		}
	}
	if !charge(&b, n) { return nil }
	alphabet, ok := build_alphabet(&b, b.lines, b.word, b.ascii_word, b.semi_end)
	if !ok { return nil }
	b.used[EDGE], b.used[alphabet.final] = true, true
	for c in alphabet.classes {
		b.used[c] = true
	}
	stride := u32(alphabet.syms + 2)
	b.restart_dies = true
	for before := NEWLINE; ok && b.restart_dies && before < CLASSES; before += 1 {
		if !b.used[before] { continue }
		for after := 0; ok && b.restart_dies && after < CLASSES; after += 1 {
			if !b.used[after] { continue }
			reach: []u32
			reach, ok = closure_of(&b, 0, before, after)
			b.restart_dies = len(reach) == 0
		}
	}
	if !ok { return nil }
	ac, ac_ok := atom_columns(&b, &alphabet)
	if !ac_ok { return nil }
	// A search starts with one thread at the program's start and adds another after each character it reads.
	st, starts, start_end, rows_ok := build_rows(&b, u32(n), true, false, &alphabet, &ac)
	if !rows_ok {
		if dfa_tmp.failed || len(b.looks) > 0 || re.counting != nil {
			return nil
		}
		context.allocator = allocator
		d := new(Dfa)
		if d == nil { return nil }
		l := new(Lazy_Dfa)
		if l == nil { return nil }
		l^ = {
			insts        = re.insts,
			items        = slice.clone(b.items[:]),
			after        = slice.clone(b.after),
			base         = slice.clone(b.base),
			atom_syms    = slice.clone(alphabet.atom_syms),
			used         = b.used,
			asserts      = b.asserts,
			lines        = b.lines,
			word         = b.word,
			ascii_word   = b.ascii_word,
			semi_end     = b.semi_end,
			restart_dies = b.restart_dies,
		}
		d^ = {
			stride   = stride,
			ascii    = alphabet.ascii,
			bounds   = slice.clone(alphabet.bounds),
			symbols  = raw_data(slice.clone(alphabet.symbols)),
			classes  = slice.clone(alphabet.classes),
			final    = alphabet.final,
			head     = re.head,
			anchored = b.restart_dies,
			lazy     = l,
		}
		if out.failed { return nil }
		if !re.ecma && !re.linear {
			set_retry_bound(d, re.insts, &dfa_tmp)
		}
		return d
	}
	if len(b.looks) > 0 {
		st, starts, ok = build_product(&b, st, starts, &alphabet, &ac)
		if !ok { return nil }
		start_end = 0
	}
	first, last: States
	first_starts, last_starts: [CLASSES]u32
	first_end: u32
	// Oniguruma ends an empty iteration by where it began and ECMA fails it, which the threads of a position do not
	// record. The threads of a leading look-ahead's product are not ordered.
	rev := re.reverse
	has_first := spans && !b.empty_loops && !b.keeps && len(b.looks) == 0
	has_last := false
	if has_first {
		first, first_starts, first_end, has_first = build_rows(&b, u32(n), true, true, &alphabet, &ac)
	}
	if has_first {
		last, last_starts, has_first = build_last(&b, &alphabet)
		has_last = has_first
	} else if rev != nil && rev.kind == .Suffix && len(b.looks) == 0 {
		last, last_starts, has_last = build_last(&b, &alphabet, -1, DFA_MAX_STATES)
	}
	fwd_suf, rev_pref: States
	fwd_suf_starts, rev_pref_starts: [CLASSES]u32
	has_inner := false
	if rev != nil && rev.kind == .Inner && len(b.looks) == 0 && rev.inner_pc >= 0 {
		inner_ok: bool
		fwd_suf, fwd_suf_starts, _, inner_ok = build_rows(&b, u32(n) + u32(rev.inner_pc), false, false, &alphabet, &ac, DFA_INNER_MAX_STATES, true)
		if inner_ok {
			rev_pref, rev_pref_starts, has_inner = build_last(&b, &alphabet, int(rev.inner_pc + 1), DFA_INNER_MAX_STATES)
		}
	}
	if dfa_tmp.failed { return nil }

	context.allocator = allocator
	d := new(Dfa)
	if d == nil { return nil }
	d^ = {
		table    = absolute_table(st.table[:]),
		stride   = stride,
		ascii    = alphabet.ascii,
		bounds   = slice.clone(alphabet.bounds),
		symbols  = raw_data(slice.clone(alphabet.symbols)),
		classes  = slice.clone(alphabet.classes),
		final    = alphabet.final,
		head     = re.head,
		anchored = b.restart_dies,
	}
	d.starts, d.start_end = absolute_rows(d.table, starts), absolute_row(d.table, start_end)
	if has_first {
		d.first = absolute_table(first.table[:])
		d.first_starts, d.first_end = absolute_rows(d.first, first_starts), absolute_row(d.first, first_end)
	}
	if has_last {
		d.last = absolute_table(last.table[:])
		d.last_starts = absolute_rows(d.last, last_starts)
	}
	// When `head` gives no first byte there is nothing to skip to, so no row is a start row and the search does not
	// check for a skip at each byte.
	if d.head.kind == .None {
		d.start_end, d.first_end = 0, 0
	}
	if has_last && rev != nil && rev.kind == .Suffix {
		r := new(Reverse_Dfa)
		if r != nil {
			r^ = {kind = .Suffix, lit = rev.lit}
			d.reverse = r
		}
	} else if has_inner {
		fwd := absolute_table(fwd_suf.table[:])
		rev_t := absolute_table(rev_pref.table[:])
		if fwd != nil && rev_t != nil {
			r := new(Reverse_Dfa)
			if r != nil {
				r^ = {
					kind            = .Inner,
					lit             = rev.lit,
					fwd_suf         = fwd,
					fwd_suf_starts  = absolute_rows(fwd, fwd_suf_starts),
					rev_pref        = rev_t,
					rev_pref_starts = absolute_rows(rev_t, rev_pref_starts),
				}
				d.reverse = r
			}
		}
	}
	if out.failed { return nil }
	if !re.ecma && !re.linear {
		set_retry_bound(d, re.insts, &dfa_tmp)
	}
	return d
}

// Counts two-way choices and variable-count repeats in a loop-free program, and caches `d.safe_left`.
@(private = "file")
set_retry_bound :: proc(d: ^Dfa, insts: []Inst, tmp: ^Gate) {
	d.splits, d.safe_left = -1, -1
	reps := make([dynamic]i32, gate_allocator(tmp))
	splits := 0
	for ins, pc in insts {
		#partial switch ins.op {
		case .Split:
			if int(ins.a) <= pc || int(ins.b) <= pc || splits >= 63 {
				return
			}
			splits += 1
		case .Split_Head:
			if int(ins.b) <= pc || splits >= 63 {
				return
			}
			splits += 1
		case .Jmp:
			if int(ins.a) <= pc {
				return
			}
		case .Rep, .Rep_Lazy:
			if ins.a != ins.b {
				append(&reps, -1 if ins.b < 0 else ins.b - ins.a + 1)
			}
		}
	}
	if tmp.failed {
		return
	}
	d.splits = i16(splits)
	if len(reps) > 0 {
		d.reps = slice.clone(reps[:])
	}
	d.safe_left = compute_safe_left(d)
}

// Returns `rows`' entries as the addresses of the rows they name, in a table of its own. An entry with FIRST_ENDS
// keeps it as the address's low bit.
@(private = "file", require_results)
absolute_table :: proc(rows: []u32) -> [^]uintptr {
	if len(rows) == 0 {
		return nil
	}
	raw, err := mem.alloc_bytes_non_zeroed(len(rows) * size_of(uintptr), align_of(uintptr))
	if err != nil {
		return nil
	}
	table := slice.reinterpret([]uintptr, raw)
	base := uintptr(raw_data(table))
	for e, i in rows {
		table[i] = base + uintptr(e &~ BUILD_FIRST_ENDS) * size_of(uintptr) | uintptr(e >> 31)
	}
	return raw_data(table)
}

// Returns the address in `table` of the row at offset `row`, 0 for the offset 0 of a boundary that is not known.
@(private = "file", require_results)
absolute_row :: proc(table: [^]uintptr, row: u32) -> uintptr {
	return uintptr(table) + uintptr(row) * size_of(uintptr) if row > 0 else 0
}

@(private = "file", require_results)
absolute_rows :: proc(table: [^]uintptr, rows: [CLASSES]u32) -> (abs: [CLASSES]uintptr) {
	for row, c in rows {
		abs[c] = uintptr(table) + uintptr(row) * size_of(uintptr)
	}
	return abs
}

// Largest `left <= max(i32)` for which `retries_bounded(d, left, MAX_RETRIES)` holds, or -1 if none.
@(private = "file", require_results)
compute_safe_left :: proc(d: ^Dfa) -> i32 {
	if d.splits < 0 || !retries_bounded(d, 0, MAX_RETRIES) {
		return -1
	}
	if retries_bounded(d, int(max(i32)), MAX_RETRIES) {
		return max(i32)
	}
	lo, hi := 0, min(MAX_RETRIES, int(max(i32)))
	for lo < hi {
		mid := lo + (hi - lo + 1) / 2
		if retries_bounded(d, mid, MAX_RETRIES) {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return i32(lo)
}

// Initializes a state table with row 0 as DEAD and, with `with_matched`, row 1 as MATCHED.
@(private = "file", require_results)
init_states :: proc(b: ^Builder, stride: u32, with_matched: bool) -> (st: States, ok: bool) {
	st.stride = stride
	head := 2 if with_matched else 1
	resize(&st.table, head * int(stride))
	charge(b, 0) or_return
	if with_matched {
		slice.fill(st.table[stride:2 * stride], MATCHED * stride)
	}
	return st, true
}

// The columns each atom reads, `cols[at[atom]:at[atom + 1]]`, so a state hands each reached item to the columns it
// reads instead of testing it at every column. Uncharged, so the build's work and the patterns it gives up on stay
// those of a test at every column.
@(private = "file")
Atom_Columns :: struct {
	cols: []u16,
	at:   []u32,
}

@(private = "file", require_results)
atom_columns :: proc(b: ^Builder, a: ^Alphabet) -> (ac: Atom_Columns, ok: bool) {
	n := len(a.atom_syms)
	cols := make([dynamic]u16)
	ac.at = make([]u32, n + 1)
	charge(b, 0) or_return
	for atom in 0 ..< n {
		ac.at[atom] = u32(len(cols))
		for col in 0 ..= a.syms {
			if sym, _ := column(a, col); has_bit(a.atom_syms[atom][:], sym) {
				append(&cols, u16(col))
			}
		}
	}
	ac.at[n] = u32(len(cols))
	return {cols[:], ac.at}, charge(b, 0)
}

// Builds the whether automaton from one thread at `start`. With `restart`, a thread at the program's start is added
// after each character. The rows before `start_end` are those of `start` alone.
//
// With `$first` it builds the automaton of the first match in the backtracker's order. A state is the threads after
// the characters read so far, in the order the backtracker tries them, with the class of the last character and
// whether a match has ended. It follows every path of the backtracker's search at once. A thread that reaches Match
// ends a match there and drops every thread after it, which the backtracker would try only if that match failed. The
// thread at the program's start that each character adds comes last, and only until a match has ended. The last match
// end the search sees is the backtracker's: the first in its order to end, at the earliest start that has a match.
@(private = "file", require_results)
build_rows :: proc(b: ^Builder, start: u32, restart: bool, $first: bool, a: ^Alphabet, ac: ^Atom_Columns, max_states := DFA_MAX_STATES, all_starts := false) -> (st: States, starts: [CLASSES]u32, start_end: u32, ok: bool) {
	n := len(b.items)
	stride := u32(a.syms + 2)
	head := 1 when first else 2
	st = init_states(b, stride, !first) or_return
	if restart || all_starts {
		for c in 0 ..< CLASSES {
			starts[c] = first_row(b, &st, {start}, c, false, max_states) or_return
		}
	} else {
		starts[EDGE] = first_row(b, &st, {start}, EDGE, false, max_states) or_return
	}
	start_end = u32(len(st.table))
	matched_row := BUILD_FIRST_ENDS when first else MATCHED * stride
	bucket := make([dynamic]u32)
	reached: [CLASSES][dynamic]u32
	readers := make([][dynamic]u32, a.syms + 1)
	charge(b, 0) or_return
	for k := 0; k < len(st.sets); k += 1 {
		set := st.sets[k]
		threads, before, ended := set[:len(set) - 1], int(set[len(set) - 1] & 0xFF), set[len(set) - 1] >> 8 != 0
		at := (head + k) * int(stride)
		matched: [CLASSES]bool
		for &r in readers {
			clear(&r)
		}
		if !b.asserts {
			m := expand(b, &reached[OTHER], threads, before, OTHER, first) or_return
			slice.fill(matched[:], m)
			for it in reached[OTHER] {
				atom := b.items[it].atom
				for col in ac.cols[ac.at[atom]:ac.at[atom + 1]] {
					append(&readers[col], it)
				}
			}
		} else {
			for c in 0 ..< CLASSES {
				if !b.used[c] { continue }
				matched[c] = expand(b, &reached[c], threads, before, c, first) or_return
				for it in reached[c] {
					atom := b.items[it].atom
					for col in ac.cols[ac.at[atom]:ac.at[atom + 1]] {
						if _, cc := column(a, int(col)); cc == c {
							append(&readers[col], it)
						}
					}
				}
			}
		}
		// A column no reached item reads goes where every such column of its class goes.
		unread: [CLASSES]Maybe(u32)
		for col in 0 ..= a.syms {
			_, c := column(a, col)
			when !first {
				if matched[c] { st.table[at + col] = matched_row; continue }
			}
			charge(b, 1 + len(reached[c if b.asserts else OTHER])) or_return
			target, known := unread[c].?
			if !known || len(readers[col]) > 0 {
				b.stamp += 1
				clear(&bucket)
				for it in readers[col] {
					af := b.after[it]
					charge(b, int(af.len)) or_return
					for x in af.vals[:af.len] {
						add_item(b, &bucket, x)
					}
				}
				now_ended := ended || matched[c]
				if restart && !b.restart_dies && !now_ended {
					add_item(b, &bucket, u32(n))
				}
				// With `$first` the threads keep the backtracker's order. Without it they are a set and are sorted.
				when !first { sort_runs(bucket[:]) }
				target = first_row(b, &st, bucket[:], c, now_ended, max_states) or_return
				if len(readers[col]) == 0 {
					unread[c] = target
				}
			}
			st.table[at + col] = target | (BUILD_FIRST_ENDS if matched[c] else 0) when first else target
		}
		st.table[at + a.syms + 1] = matched_row if matched[EDGE] else DEAD
	}
	return st, starts, start_end, true
}

// Builds the whether automaton of a program that begins with look-aheads at the text's start. `main` is the program's
// own automaton with each look-ahead skipped. A state is a row of each part: the program, and each look-ahead's body
// read from the text's start to its end. A state matches once the program and every positive body have matched and no
// negative body has a thread left. It is dead once the program or a positive body has no thread left, or a negative
// body has matched.
@(private = "file", require_results)
build_product :: proc(b: ^Builder, main: States, main_starts: [CLASSES]u32, a: ^Alphabet, ac: ^Atom_Columns) -> (st: States, starts: [CLASSES]u32, ok: bool) {
	n := len(b.items)
	parts := make([]States, 1 + len(b.looks))
	part_starts := make([][CLASSES]u32, len(parts))
	rows := make([]u32, len(parts))
	charge(b, 0) or_return
	parts[0], part_starts[0] = main, main_starts
	for look, k in b.looks {
		parts[1 + k], part_starts[1 + k], _ = build_rows(b, u32(n + int(look.body)), false, false, a, ac) or_return
	}
	stride := main.stride
	st = init_states(b, stride, true) or_return
	for &r, k in rows {
		r = part_starts[k][EDGE]
	}
	starts[EDGE] = product_row(b, &st, rows) or_return
	for k := 0; k < len(st.sets); k += 1 {
		at := (2 + k) * int(stride)
		charge(b, int(stride) * len(parts)) or_return
		for col in 0 ..< stride {
			for &r, j in rows {
				r = parts[j].table[st.sets[k][j] + col]
			}
			target := product_row(b, &st, rows) or_return
			st.table[at + int(col)] = target
		}
	}
	return st, starts, true
}

// Returns the row of the state with `key`. A new state is queued for its transitions when none has the key. False past
// a cap.
@(private = "file", require_results)
intern_row :: proc(b: ^Builder, st: ^States, key: []u32, max_states := DFA_MAX_STATES) -> (row: u32, ok: bool) {
	if known, seen := st.ids[string(slice.to_bytes(key))]; seen {
		return known, true
	}
	stride := int(st.stride)
	if len(st.sets) >= max_states || len(st.table) + stride > DFA_MAX_TABLE || !charge(b, len(key) + stride) {
		return 0, false
	}
	owned := slice.clone(key)
	row = u32(len(st.table))
	st.ids[string(slice.to_bytes(owned))] = row
	append(&st.sets, owned)
	// The table grows by doubling, clamped to DFA_MAX_TABLE so copies left in the arena stay bounded.
	if len(st.table) + stride > cap(st.table) {
		non_zero_reserve(&st.table, min(max(2 * cap(st.table), len(st.table) + stride), DFA_MAX_TABLE))
	}
	non_zero_resize(&st.table, len(st.table) + stride)
	return row, charge(b, 0)
}

// Returns the row of the state whose parts are in `rows`. A new state is queued when none has them. False past a cap.
@(private = "file", require_results)
product_row :: proc(b: ^Builder, st: ^States, rows: []u32) -> (row: u32, ok: bool) {
	matched := MATCHED * st.stride
	done := rows[0] == matched
	if rows[0] == DEAD {
		return DEAD, true
	}
	for look, k in b.looks {
		r := rows[1 + k]
		if r == (matched if look.negative else DEAD) {
			return DEAD, true
		}
		done &&= r == (DEAD if look.negative else matched)
	}
	if done {
		return matched, true
	}
	return intern_row(b, st, rows)
}

// Returns the row of the state of `threads`, in their order, after a character of class `read`. `ended` is whether a
// match has ended, always false for the whether automaton. A new state is queued when none has the key. False past a
// cap. A thread whose closure reaches nothing whatever comes next is left out, and so is the thread at the program's
// start when it reaches nothing past the text's start. A state with no thread left is the dead row.
@(private = "file", require_results)
first_row :: proc(b: ^Builder, st: ^States, threads: []u32, read: int, ended: bool, max_states := DFA_MAX_STATES) -> (row: u32, ok: bool) {
	before := seen_class(b, read)
	n := len(b.items)
	clear(&b.row_key)
	for x in threads {
		if int(x) >= n && (int(x) > n || b.restart_dies) {
			live := false
			for c := 0; !live && c < CLASSES; c += 1 {
				if !b.used[c] { continue }
				reach := closure_of(b, int(x) - n, before, c) or_return
				live = len(reach) > 0
			}
			if !live {
				continue
			}
		}
		append(&b.row_key, x)
	}
	if len(b.row_key) == 0 {
		return DEAD, true
	}
	append(&b.row_key, u32(before) | u32(ended) << 8)
	return intern_row(b, st, b.row_key[:], max_states)
}

// Builds the automaton read backwards from a match's end (or from `end_pc` when >= 0). A state is the items that, at
// the place it has read back to, read on to the end and reach Match there, with the class of the character after that
// place. An item is in the state after a character when it reads that character and one item its next threads reach is
// in the previous state. A match starts at a place when the program's start reaches one of the state's items there.
@(private = "file", require_results)
build_last :: proc(b: ^Builder, a: ^Alphabet, end_pc := -1, max_states := DFA_MAX_STATES) -> (st: States, starts: [CLASSES]u32, ok: bool) {
	n := len(b.items)
	stride := u32(a.syms + 2)
	st = init_states(b, stride, false) or_return
	ends := make([dynamic]u32)
	if end_pc >= 0 {
		append(&ends, u32(n + end_pc))
	} else {
		for it in 0 ..< n {
			if b.items[it].atom == MATCH_ITEM {
				append(&ends, u32(it))
			}
		}
	}
	for c in 0 ..< CLASSES {
		starts[c] = last_row(b, &st, ends[:], c, max_states) or_return
	}
	bucket := make([dynamic]u32)
	reading: [CLASSES][dynamic]u32
	for k := 0; k < len(st.sets); k += 1 {
		set := st.sets[k]
		items, after := set[:len(set) - 1], int(set[len(set) - 1])
		at := (1 + k) * int(stride)
		b.stamp += 1
		for it in items {
			b.in_set[it] = b.stamp
		}
		mark := b.stamp
		// For each class of the character read back, the items whose next threads reach the state, and whether the
		// program's start does.
		starts_here: [CLASSES]bool
		lo_c := 0 if b.asserts else OTHER
		hi_c := CLASSES if b.asserts else OTHER + 1
		for c in lo_c ..< hi_c {
			if b.asserts && !b.used[c] { continue }
			found := &reading[c]
			clear(found)
			for it in 0 ..< n {
				if b.items[it].atom == MATCH_ITEM { continue }
				af := b.after[it]
				charge(b, 1 + int(af.len)) or_return
				hit := false
				for x in af.vals[:af.len] {
					if b.in_set[x] == mark {
						hit = true
						break
					}
					if int(x) >= n {
						reach := closure_of(b, int(x) - n, c, after) or_return
						charge(b, len(reach)) or_return
						for y in reach {
							if hit = b.in_set[y] == mark; hit { break }
						}
						if hit { break }
					}
				}
				if hit {
					append(found, u32(it))
				}
			}
			reach := closure_of(b, 0, c, after) or_return
			for y in reach {
				if b.in_set[y] == mark {
					starts_here[c] = true
					break
				}
			}
		}
		if !b.asserts {
			slice.fill(starts_here[:], starts_here[OTHER])
		}
		for col in 0 ..= a.syms {
			sym, c := column(a, col)
			rc := c if b.asserts else OTHER
			charge(b, 1 + len(reading[rc])) or_return
			clear(&bucket)
			for it in reading[rc] {
				if has_bit(a.atom_syms[b.items[it].atom][:], sym) {
					append(&bucket, it)
				}
			}
			target := last_row(b, &st, bucket[:], c, max_states) or_return
			st.table[at + col] = target | (BUILD_FIRST_ENDS if starts_here[rc] else 0)
		}
		st.table[at + a.syms + 1] = BUILD_FIRST_ENDS if starts_here[EDGE] else DEAD
	}
	return st, starts, true
}

// Returns the row of the state of sorted `items` before a character of class `after`. A new state is queued when none
// has it. False past a cap. A state with no item is the dead row.
@(private = "file", require_results)
last_row :: proc(b: ^Builder, st: ^States, items: []u32, after: int, max_states := DFA_MAX_STATES) -> (row: u32, ok: bool) {
	if len(items) == 0 {
		return DEAD, true
	}
	key_after := OTHER
	if b.asserts && (after == EDGE || after == NEWLINE && b.lines || after == WORD && (b.word || b.ascii_word) || after == FINAL && (b.lines || b.semi_end)) {
		key_after = after
	}
	clear(&b.row_key)
	append(&b.row_key, ..items)
	append(&b.row_key, u32(key_after))
	return intern_row(b, st, b.row_key[:], max_states)
}
