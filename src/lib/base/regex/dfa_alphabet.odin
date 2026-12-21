#+private
package regex

// Atoms, the character sets that the program's tests accept, and the symbols that divide the characters by which atoms
// accept them.

import "base:intrinsics"
import "core:slice"
import "core:unicode/utf8"

// Build caps. A program past any of them gets no automaton and falls back to the other search tiers.
DFA_MAX_ITEMS :: 2048
@(private = "file")
DFA_MAX_SYMBOLS :: 255
@(private = "file")
DFA_MAX_WORK :: 1 << 18 // instructions visited, set entries moved, ranges and cuts swept
@(private = "file", rodata)
NON_ASCII_RUN := [1][2]rune{{0x80, utf8.MAX_RUNE}}

// The characters a character test of the program accepts: ASCII characters as bits, non-ASCII ones as sorted runs
// with `0x80 <= g[0] <= g[1] <= utf8.MAX_RUNE` that neither overlap nor touch.
@(private = "file")
Atom :: struct {
	ascii: [2]u64,
	runs:  [][2]rune,
}

// Atom interning state and shared build budget, embedded in `Builder`.
Atoms :: struct {
	re:       ^Regex,
	atoms:    [dynamic]Atom,
	atom_ids: map[string]i32, // each atom by the test it was made from
	key:      [dynamic]u8,
	work:     int,
	gate:     ^Gate, // the build's scratch allocator
}

// What the automaton reads: the class of each symbol (`classes`) and of a trailing newline (`final`), which reads
// `newline_sym` at column `syms` (column `syms + 1` is `EDGE`, the text's end), and the symbols each atom takes.
Alphabet :: struct {
	classes:     []u8,
	final:       u8,
	syms:        int,
	newline_sym: int,
	atom_syms:   [][4]u64,
	ascii:       [128]u8,
	bounds:      []rune,
	symbols:     []u8,
}

// The symbol and class that column `col` of a row reads: columns `0..<syms` are the symbols, and `syms` is a
// newline that ends the text (column `syms + 1` is the text's end).
column :: #force_inline proc "contextless" (a: ^Alphabet, col: int) -> (sym, class: int) {
	if col < a.syms {
		#no_bounds_check return col, int(a.classes[col])
	}
	return a.newline_sym, int(a.final)
}

// Adds `steps` to the build's work, false once it passes DFA_MAX_WORK or a scratch allocation has failed.
charge :: #force_inline proc(b: ^Atoms, steps: int) -> bool {
	b.work += steps
	return b.work <= DFA_MAX_WORK && !b.gate.failed
}

// Returns the atom of a one-character test, false for a test the automaton does not run.
inst_atom :: proc(b: ^Atoms, ins: Inst) -> (i32, bool) {
	#partial switch ins.op {
	case .Class:
		return class_atom(b, b.re.classes[ins.a])
	case .Str:
		r, w := utf8.decode_rune_in_string(b.re.bytes[ins.a:][:ins.b])
		if w != int(ins.b) {
			return 0, false
		}
		return rune_atom(b, r)
	case .Any, .Any_All:
		clear(&b.key)
		append(&b.key, 'a' if ins.op == .Any else 'A')
		if at, seen := b.atom_ids[string(b.key[:])]; seen {
			return at, true
		}
		a := Atom{ascii = {max(u64), max(u64)}, runs = NON_ASCII_RUN[:]}
		if ins.op == .Any {
			a.ascii[0] &~= 1 << '\n'
		}
		return add_atom(b, a)
	case .Char_Fold:
		return fold_atom(b, rune(ins.a))
	}
	return 0, false
}

@(private = "file")
rune_key_lookup :: proc(b: ^Atoms, tag: u8, r: rune) -> (id: i32, seen: bool) {
	clear(&b.key)
	x := transmute([4]u8)r
	append(&b.key, tag)
	append(&b.key, ..x[:])
	return b.atom_ids[string(b.key[:])]
}

rune_atom :: proc(b: ^Atoms, r: rune) -> (i32, bool) {
	if at, seen := rune_key_lookup(b, 'r', r); seen {
		return at, true
	}
	a: Atom
	if r < 0x80 {
		add_bit(a.ascii[:], int(r))
	} else if r <= utf8.MAX_RUNE {
		a.runs = slice.clone([][2]rune{{r, r}})
	}
	return add_atom(b, a)
}

// Returns the atom of the characters whose case fold is `f`.
@(private = "file")
fold_atom :: proc(b: ^Atoms, f: rune) -> (id: i32, ok: bool) {
	if at, seen := rune_key_lookup(b, 'f', f); seen {
		return at, true
	}
	a: Atom
	runs := make([dynamic][2]rune)
	for r := f; true; {
		if r < 0x80 {
			add_bit(a.ascii[:], int(r))
		} else if r <= utf8.MAX_RUNE {
			append(&runs, [2]rune{r, r})
		}
		if r = fold_next(r); r == f {
			break
		}
		charge(b, 1) or_return
	}
	a.runs = merge_runs(runs[:])
	return add_atom(b, a)
}

// Returns the atom of the word characters `\b` reads: ASCII ones only if `ascii_only`, else Unicode ones.
@(private = "file")
word_atom :: proc(b: ^Atoms, ascii_only: bool) -> (id: i32, ok: bool) {
	a: Atom
	for r in rune(0) ..< 0x80 {
		if is_word(r) {
			add_bit(a.ascii[:], int(r))
		}
	}
	if !ascii_only {
		runs := make([dynamic][2]rune)
		table_runs(b, &runs, TABLE_WORD, 0x80) or_return
		a.runs = runs[:]
	}
	append(&b.atoms, a)
	return i32(len(b.atoms) - 1), charge(b, 0)
}

// Appends the runs of property table `t` at or above `floor`, coalescing touching entries inline.
@(private = "file")
table_runs :: proc(b: ^Atoms, runs: ^[dynamic][2]rune, t: int, floor: rune) -> bool {
	entries := PROPERTY_RANGES[PROPERTY_TABLES[t]:PROPERTY_TABLES[t + 1]]
	charge(b, len(entries)) or_return
	start := len(runs^)
	for e in entries {
		lo := rune(e >> RANGE_SPAN_BITS)
		hi := lo + rune(e & RANGE_SPAN_MASK)
		if hi < floor {
			continue
		}
		lo = max(lo, floor)
		if len(runs^) > start && runs^[len(runs^) - 1][1] + 1 >= lo {
			runs^[len(runs^) - 1][1] = max(runs^[len(runs^) - 1][1], hi)
		} else {
			append(runs, [2]rune{lo, hi})
		}
	}
	return true
}

// Returns the atom of class `cls`. Classes with the same ranges, properties and folding share an atom.
@(private = "file")
class_atom :: proc(b: ^Atoms, cls: ^Class) -> (id: i32, ok: bool) {
	clear(&b.key)
	count := transmute([4]u8)u32(len(cls.ranges))
	append(&b.key, 'c', u8(cls.negated) | u8(cls.fold) << 1)
	append(&b.key, ..count[:])
	for g in cls.ranges {
		x := transmute([8]u8)g
		append(&b.key, ..x[:])
	}
	for it in cls.props {
		x := transmute([4]u8)(u32(it.table) << 1 | u32(it.neg))
		append(&b.key, ..x[:])
	}
	charge(b, len(b.key)) or_return
	if at, seen := b.atom_ids[string(b.key[:])]; seen {
		return at, true
	}
	// A folding class accepts a character when one that folds alike with it is in the class, so ASCII ranges are
	// collected too.
	floor := rune(0) if cls.fold else 0x80
	runs := make([dynamic][2]rune)
	for g in cls.ranges {
		if g[1] >= floor && g[0] <= utf8.MAX_RUNE {
			append(&runs, [2]rune{max(g[0], floor), min(g[1], utf8.MAX_RUNE)})
		}
	}
	for it in cls.props {
		from := len(runs)
		t := int(it.table)
		table_runs(b, &runs, TABLE_WORD if t == TABLE_CLASS_WORD else t, floor) or_return
		if t == TABLE_CLASS_WORD || it.neg {
			// In a class `\w` lacks the digits ²³¹ and the fractions ¼½¾.
			sub := complement_runs(runs[from:], floor)
			if t == TABLE_CLASS_WORD {
				append(&sub, [2]rune{0xB2, 0xB3}, [2]rune{0xB9, 0xB9}, [2]rune{0xBC, 0xBE})
				if !it.neg {
					sub = complement_runs(merge_runs(sub[:]), floor)
				}
			}
			charge(b, len(sub)) or_return
			resize(&runs, from)
			append(&runs, ..sub[:])
		}
	}
	charge(b, len(runs)) or_return
	merged := merge_runs(runs[:])
	if cls.fold {
		merged = fold_runs(b, merged) or_return
		k := 0
		for k < len(merged) && merged[k][1] < 0x80 {
			k += 1
		}
		merged = merged[k:]
		if len(merged) > 0 && merged[0][0] < 0x80 {
			merged[0][0] = 0x80
		}
	}
	return add_atom(b, {ascii = cls.ascii, runs = complement_runs(merged, 0x80)[:] if cls.negated else merged})
}

// Returns `runs`, sorted and merged, plus every character that folds alike with one in them.
@(private = "file")
fold_runs :: proc(b: ^Atoms, runs: [][2]rune) -> (res: [][2]rune, ok: bool) {
	out := make([dynamic][2]rune)
	append(&out, ..runs)
	for g in runs {
		lo, _ := slice.binary_search_by(FOLDS, u64(g[0]), fold_order)
		for k := lo; k < len(FOLDS) && rune(FOLDS[k] >> (2 * FOLD_BITS)) <= g[1]; k += 1 {
			c := rune(FOLDS[k] >> (2 * FOLD_BITS))
			for r := fold_next(c); r != c; r = fold_next(r) {
				charge(b, 1) or_return
				append(&out, [2]rune{r, r})
			}
		}
	}
	return merge_runs(out[:]), charge(b, 0)
}

// Stores atom `a` and maps the key being built to its id.
@(private = "file")
add_atom :: proc(b: ^Atoms, a: Atom) -> (i32, bool) {
	at := i32(len(b.atoms))
	append(&b.atoms, a)
	b.atom_ids[string(slice.clone(b.key[:]))] = at
	return at, charge(b, 0)
}

// Builds the automaton's alphabet from the collected atoms plus the assertion classes (newline, word). False past the
// symbol cap or the budget.
build_alphabet :: proc(b: ^Atoms, lines, word_flag, ascii_word, semi_end: bool) -> (a: Alphabet, ok: bool) {
	// The atoms of the classes the assertions read, which split the alphabet as an item's atom does.
	newline, word := i32(-1), i32(-1)
	if lines {
		newline = rune_atom(b, '\n') or_return
	}
	if word_flag || ascii_word {
		word = word_atom(b, ascii_word) or_return
	}
	ascii, bounds, symbols, atom_syms, syms := alphabet(b) or_return
	classes := make([]u8, syms)
	charge(b, 0) or_return
	for &c, s in classes {
		is_nl := newline >= 0 && has_bit(atom_syms[newline][:], s)
		is_word_sym := word >= 0 && has_bit(atom_syms[word][:], s)
		c = NEWLINE if is_nl else WORD if is_word_sym else OTHER
	}
	newline_sym := int(ascii['\n'])
	final := u8(FINAL) if lines || semi_end else classes[newline_sym]
	return Alphabet{classes, final, syms, newline_sym, atom_syms, ascii, bounds, symbols}, true
}

@(private = "file")
symbol64 :: proc(b: ^Atoms, ids: ^map[u64]u8, atom_syms: [][4]u64, mask: u64) -> (s: u8, ok: bool) {
	charge(b, 1) or_return
	if known, seen := ids[mask]; seen {
		return known, true
	}
	if len(ids) >= DFA_MAX_SYMBOLS || !charge(b, len(atom_syms)) {
		return 0, false
	}
	s = u8(len(ids))
	ids[mask] = s
	for x := mask; x != 0; x &= x - 1 {
		add_bit(atom_syms[intrinsics.count_trailing_zeros(x)][:], int(s))
	}
	return s, true
}

@(private = "file")
symbol :: proc(b: ^Atoms, ids: ^map[string]u8, atom_syms: [][4]u64, accepting: []u64) -> (s: u8, ok: bool) {
	charge(b, len(accepting)) or_return
	if known, seen := ids[string(slice.to_bytes(accepting))]; seen {
		return known, true
	}
	if len(ids) >= DFA_MAX_SYMBOLS || !charge(b, len(atom_syms)) {
		return 0, false
	}
	s = u8(len(ids))
	ids[string(slice.to_bytes(slice.clone(accepting)))] = s
	for a in 0 ..< len(atom_syms) {
		if has_bit(accepting, a) {
			add_bit(atom_syms[a][:], int(s))
		}
	}
	return s, true
}

// Gives the characters that every atom accepts or rejects alike one symbol. Returns `ascii`, the ASCII characters'
// symbols, `bounds`, the first character of each run of non-ASCII characters with one symbol, `symbols`, the symbol of
// each run, `atom_syms`, for each atom the bit set of the symbols it accepts, and `syms`, the symbol count. False past
// the symbol cap or the budget.
@(private = "file")
alphabet :: proc(b: ^Atoms) -> (ascii: [128]u8, bounds: []rune, symbols: []u8, atom_syms: [][4]u64, syms: int, ok: bool) {
	n := len(b.atoms)
	charge(b, 128 * n) or_return
	// An edge holds the character where it falls above ATOM_BITS, and the atom it turns on or off in the low ATOM_BITS.
	// Note: enumerate_items caps len(b.items) at DFA_MAX_ITEMS (2048), and build_alphabet appends up to 2 assertion
	// atoms (newline, word); patterns at DFA_MAX_ITEMS with both line and word assertions safely fall back here.
	ATOM_BITS :: 11
	#assert(DFA_MAX_ITEMS <= 1 << ATOM_BITS && utf8.MAX_RUNE < 1 << (32 - ATOM_BITS))
	if n > 1 << ATOM_BITS {
		return
	}
	atom_syms = make([][4]u64, n)
	edges := make([dynamic]u32)
	for &a, i in b.atoms {
		charge(b, len(a.runs)) or_return
		for g in a.runs {
			if g[0] > utf8.MAX_RUNE {
				continue
			}
			hi := min(g[1], utf8.MAX_RUNE)
			append(&edges, u32(g[0]) << ATOM_BITS | u32(i))
			if hi < utf8.MAX_RUNE {
				append(&edges, u32(hi + 1) << ATOM_BITS | u32(i))
			}
		}
	}
	sort_keys(edges[:])
	runs := make([dynamic]rune)
	run_syms := make([dynamic]u8)
	if n <= 64 {
		// Fast path for <= 64 atoms: u64 bitmask keys avoid per-symbol slice clones and string hashing,
		// and ctz-scattered ASCII masks avoid an O(128 * n) inner loop.
		ids := make(map[u64]u8)
		ascii_masks: [128]u64
		for &a, i in b.atoms {
			bit := u64(1) << uint(i)
			for x := a.ascii[0]; x != 0; x &= x - 1 {
				ascii_masks[intrinsics.count_trailing_zeros(x)] |= bit
			}
			for x := a.ascii[1]; x != 0; x &= x - 1 {
				ascii_masks[64 + intrinsics.count_trailing_zeros(x)] |= bit
			}
		}
		for r in 0 ..< 128 {
			if r > 0 && ascii_masks[r] == ascii_masks[r - 1] {
				charge(b, 1) or_return
				ascii[r] = ascii[r - 1]
			} else {
				ascii[r] = symbol64(b, &ids, atom_syms, ascii_masks[r]) or_return
			}
		}
		mask := u64(0)
		for at, k := rune(0x80), 0; ; at = rune(edges[k] >> ATOM_BITS) {
			for k < len(edges) && rune(edges[k] >> ATOM_BITS) == at {
				mask ~= u64(1) << uint(edges[k] & (1 << ATOM_BITS - 1))
				k += 1
			}
			s := symbol64(b, &ids, atom_syms, mask) or_return
			if len(run_syms) == 0 || run_syms[len(run_syms) - 1] != s {
				append(&runs, at)
				append(&run_syms, s)
			}
			if k == len(edges) {
				break
			}
		}
		return ascii, runs[:], run_syms[:], atom_syms, len(ids), true
	}
	ids := make(map[string]u8)
	accepting := make([]u64, (n + 63) / 64)
	charge(b, 0) or_return
	for r in 0 ..< 128 {
		slice.zero(accepting)
		for &a, i in b.atoms {
			if has_bit(a.ascii[:], r) {
				add_bit(accepting, i)
			}
		}
		ascii[r] = symbol(b, &ids, atom_syms, accepting) or_return
	}
	slice.zero(accepting)
	for at, k := rune(0x80), 0; ; at = rune(edges[k] >> ATOM_BITS) {
		for k < len(edges) && rune(edges[k] >> ATOM_BITS) == at {
			i := edges[k] & (1 << ATOM_BITS - 1)
			accepting[i >> 6] ~= 1 << (u64(i) & 63)
			k += 1
		}
		s := symbol(b, &ids, atom_syms, accepting) or_return
		if len(run_syms) == 0 || run_syms[len(run_syms) - 1] != s {
			append(&runs, at)
			append(&run_syms, s)
		}
		if k == len(edges) {
			break
		}
	}
	return ascii, runs[:], run_syms[:], atom_syms, len(ids), true
}
