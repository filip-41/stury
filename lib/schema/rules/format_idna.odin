package rules

import "stury:lib/base/regex"

// Enum ordinals match the little-endian bitfields packed in `tables/idna.bin` and `tables/idna_map.bin`
// (Unicode 12.0.0 IANA IDNA2008 / UTS 46 tables).
@(private = "file") Derived  :: enum u8 { Disallowed, Pvalid, Context_J, Context_O }
@(private = "file") Joining  :: enum u8 { U, L, R, D, T, C }
@(private = "file") Bidi     :: enum u8 { L, R, AL, AN, EN, ES, CS, ET, ON, BN, NSM }
@(private = "file") Map_Kind :: enum u8 { Keep, Drop, Refuse, Shift, String }

#assert(ODIN_ENDIAN == .Little, "idna tables are little-endian")

// Sorted run tables starting at U+0000:
// - `PROPERTY_RUNS`: `start << 10 | derived | joining << 2 | bidi << 5 | virama << 9`.
// - `MAP_RUNS`:      `start << 40 | kind << 32 | payload` (`payload` is i32 delta for `.Shift`, or `offset << 5 | len` into `MAP_POOL` for `.String`).
@(private = "file", rodata) PROPERTY_RUNS := #load("tables/idna.bin", []u32)
@(private = "file", rodata) MAP_RUNS      := #load("tables/idna_map.bin", []u64)
@(private = "file", rodata) MAP_POOL      := #load("tables/idna_pool.bin", []u32)

// Longest Unicode 12.0 UTS 46 single-codepoint expansion (U+3316 -> 6 runes).
@(private) MAX_MAPPED :: 6

// Branchless lower-bound lookup; requires `len(runs) > 0` and ascending starts with `runs[0] >> shift == 0`.
@(private = "file", require_results)
run_at :: proc "contextless" (runs: []$T, shift: uint, r: rune) -> T {
	base := 0
	#no_bounds_check for n := len(runs); n > 1; {
		half := n >> 1
		base = base + half if rune(runs[base + half] >> shift) <= r else base
		n -= half
	}
	#no_bounds_check return runs[base]
}

@(private = "file")
Properties :: struct { derived: Derived, joining: Joining, bidi: Bidi, virama: bool }

@(private = "file", require_results)
properties_of :: proc "contextless" (r: rune) -> Properties {
	if r < 0x80 {
		switch r {
		case 'a' ..= 'z': return {.Pvalid, .U, .L, false}
		case '0' ..= '9': return {.Pvalid, .U, .EN, false}
		case '-':         return {.Pvalid, .U, .ES, false}
		}
		return {.Disallowed, .U, .L, false}
	}
	run := run_at(PROPERTY_RUNS, 10, r)
	return {Derived(run & 3), Joining((run >> 2) & 7), Bidi((run >> 5) & 15), ((run >> 9) & 1) == 1}
}

@(private, require_results)
map_code_point :: proc "contextless" (r: rune, out: ^[MAX_MAPPED]rune) -> (n: int, ok: bool) {
	if r < 0x80 {
		switch r {
		case 'a' ..= 'z', '0' ..= '9', '-', '.': out[0] = r; return 1, true
		case 'A' ..= 'Z':                        out[0] = r + 32; return 1, true
		}
		return 0, false
	}
	run := run_at(MAP_RUNS, 40, r)
	payload := u32(run)
	switch Map_Kind((run >> 32) & 0xFF) {
	case .Keep:   out[0] = r; return 1, true
	case .Drop:   return 0, true
	case .Refuse: return 0, false
	case .Shift:  out[0] = r + rune(i32(payload)); return 1, true
	case .String:
		n = int(payload & 31)
		for k in 0 ..< n { out[k] = rune(MAP_POOL[int(payload >> 5) + k]) }
		return n, true
	}
	return 0, false
}

@(private = "file", require_results)
has_cjk_script :: proc "contextless" (cps: []rune) -> bool {
	for r in cps {
		// Smallest code point in Han/Hiragana/Katakana is U+2E80.
		if r >= 0x2E80 && (regex.in_property_table(regex.PROPERTY_HIRAGANA, r) || regex.in_property_table(regex.PROPERTY_KATAKANA, r) || regex.in_property_table(regex.PROPERTY_HAN, r)) {
			return true
		}
	}
	return false
}

// RFC 5892 Appendix A.1: `(L|D) T* ZWNJ T* (R|D)`.
@(private = "file", require_results)
joins_across :: proc "contextless" (cps: []rune, at: int) -> bool {
	left_ok := false
	for i := at - 1; i >= 0; i -= 1 {
		jt := properties_of(cps[i]).joining
		if jt == .T { continue }
		left_ok = jt == .L || jt == .D
		break
	}
	if !left_ok { return false }
	for j := at + 1; j < len(cps); j += 1 {
		jt := properties_of(cps[j]).joining
		if jt == .T { continue }
		return jt == .R || jt == .D
	}
	return false
}

// RFC 5892 Appendix A contextual rules (U+30FB is handled once per label in `ulabel_valid`).
@(private = "file", require_results)
in_context :: proc "contextless" (cps: []rune, i: int) -> bool {
	before := cps[i - 1] if i > 0 else rune(0)
	after := cps[i + 1] if i + 1 < len(cps) else rune(0)
	switch cps[i] {
	case 0xB7:           return before == 'l' && after == 'l'
	case 0x375:          return after >= 0x0370 && regex.in_property_table(regex.PROPERTY_GREEK, after)
	case 0x5F3, 0x5F4:   return before >= 0x0591 && regex.in_property_table(regex.PROPERTY_HEBREW, before)
	case 0x200D:         return properties_of(before).virama
	case 0x200C:         return properties_of(before).virama || joins_across(cps, i)
	case 0x660 ..= 0x669: return !any_between(cps, 0x6F0, 0x6F9)
	case 0x6F0 ..= 0x6F9: return !any_between(cps, 0x660, 0x669)
	}
	return false
}

@(private = "file", require_results)
any_between :: proc "contextless" (cps: []rune, lo, hi: rune) -> bool {
	for r in cps { if r >= lo && r <= hi { return true } }
	return false
}

// RFC 5893 §2 Bidi Rule state shared by `ulabel_valid` and `bidi_valid`.
@(private = "file")
Bidi_State :: struct {
	first:   Bidi,
	last:    Bidi,
	numbers: bit_set[Bidi],
	started: bool,
	ok:      bool,
}

@(private = "file")
bidi_step :: proc "contextless" (st: ^Bidi_State, c: Bidi) {
	if !st.started {
		st.started, st.first, st.last = true, c, c
		st.ok = c == .L || c == .R || c == .AL
		return
	}
	if st.first == .L && (c == .R || c == .AL || c == .AN) || st.first != .L && c == .L {
		st.ok = false
	}
	if c != .NSM { st.last = c }
	st.numbers += {c} & {.EN, .AN}
}

@(private = "file", require_results)
bidi_finish :: proc "contextless" (st: Bidi_State) -> bool {
	if !st.ok { return false }
	if st.first == .L { return st.last == .L || st.last == .EN }
	return st.numbers != {.EN, .AN} && (st.last == .R || st.last == .AL || st.last == .EN || st.last == .AN)
}

// RFC 5891 / 5892 / 5893 U-label validator.
@(private, require_results)
ulabel_valid :: proc "contextless" (cps: []rune, bidi: bool) -> (rtl, ok: bool) {
	n := len(cps)
	if n == 0 || cps[0] == '-' || cps[n - 1] == '-' || (cps[0] >= 0x0300 && regex.in_property_table(regex.PROPERTY_MARK, cps[0])) { return }
	need_cjk := false
	st: Bidi_State
	for r, i in cps {
		p := properties_of(r)
		switch p.derived {
		case .Disallowed: return
		case .Pvalid:
		case .Context_J, .Context_O:
			if r == 0x30FB { need_cjk = true } else { in_context(cps, i) or_return }
		}
		rtl ||= p.bidi == .R || p.bidi == .AL || p.bidi == .AN
		if bidi {
			bidi_step(&st, p.bidi)
			if !st.ok { return }
		}
	}
	if need_cjk && !has_cjk_script(cps) { return }
	return rtl, !bidi || bidi_finish(st)
}

// Standalone RFC 5893 §2 Bidi Rule check for plain-ASCII labels inside Bidi domains; requires `len(cps) > 0`.
@(private, require_results)
bidi_valid :: proc "contextless" (cps: []rune) -> bool {
	st: Bidi_State
	for r in cps {
		bidi_step(&st, properties_of(r).bidi)
		if !st.ok { return false }
	}
	return bidi_finish(st)
}
