#+private
package regex

// Distance-0 head extraction (`first_bytes`, `literal_prefix`), runtime search-start prefiltering, Oniguruma's
// forward_search, step-budgeted exact-prefix scanning, and anchor start bounds (regexec.c). Compile-time Oniguruma
// search optimization (`search_opt`) lives in optimize.odin.

import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

INFINITE_LEN :: max(int)

SKIP_BYTES_PER_STEP :: 64

// Tracks byte-scanning / exact-prefix verification work against a caller-supplied step budget (`steps > 0`).
Step_Budget :: struct {
	limit:    int,
	spent:    int,
	sub:      int, // byte-work remainder in [0, SKIP_BYTES_PER_STEP)
	exceeded: bool,
}

charge_skip_bytes :: #force_inline proc "contextless" (b: ^Step_Budget, work_bytes: u64) {
	total := u64(b.sub) + work_bytes
	steps := total / SKIP_BYTES_PER_STEP
	b.sub = int(total % SKIP_BYTES_PER_STEP)
	if steps > u64(max(int) - b.spent) {
		b.spent = max(int)
	} else {
		b.spent += int(steps)
	}
	if b.spent > b.limit {
		b.exceeded = true
	}
}

// Computes the maximum byte-scanning work remaining under `budget` (`ok = false` when already exhausted).
@(require_results)
budget_max_work :: #force_inline proc "contextless" (budget: ^Step_Budget) -> (max_work: u64, ok: bool) {
	if budget.spent > budget.limit {
		budget.exceeded = true
		return 0, false
	}
	MAX_WORK :: max(u64) - SKIP_BYTES_PER_STEP
	rem_steps := u64(budget.limit - budget.spent)
	max_work = u64(SKIP_BYTES_PER_STEP - budget.sub)
	if rem_steps > (MAX_WORK - max_work) / SKIP_BYTES_PER_STEP {
		return MAX_WORK, true
	}
	return max_work + rem_steps * SKIP_BYTES_PER_STEP, true
}

// Bounded `.Map` head scan in `s[p:limit]`; charges scanned bytes to `budget` and returns -1 on miss or exhaustion.
@(private = "file", cold, require_results)
skip_map_budget :: #force_no_inline proc "contextless" (o: ^Search_Opt, s: string, p, limit: int, budget: ^Step_Budget) -> int {
	max_work, work_ok := budget_max_work(budget)
	if !work_ok { return -1 }
	scan_end := p + int(min(max_work, u64(limit - p)))
	res := next_head_byte(o, s[:scan_end], p)
	if res >= 0 {
		charge_skip_bytes(budget, u64(res - p + 1))
		return -1 if budget.exceeded else res
	}
	charge_skip_bytes(budget, u64(scan_end - p))
	return -1
}

@(private = "file")
Search_Kind :: enum u8 {
	None,
	Exact, // a match holds `exact` at a distance from its start
	Map, // a match holds a byte of `set` at a distance from its start
	Teddy, // a match holds one of `teddy`'s literals at distance 0
}

@(private = "file")
End_Anchor :: enum u8 {
	None,
	End_Buf, // every match ends at the text's end
	Semi_End_Buf, // or before a newline that ends the text
}

// The string or byte set the search skips by, and the anchors, as Oniguruma's regex_t keeps them.
// Hot dispatch fields stay in the first 64-byte cache line; `lead` sits at offset 96 (16-byte aligned).
Search_Opt :: struct {
	kind:               Search_Kind,
	anchored:           bool, // every match starts at \A
	end:                End_Anchor,
	exact:              string,
	set:                [4]u64,
	threshold:          int, // the fewest bytes past the search's start a match needs
	dist_min, dist_max: int, // least and greatest distance from the match start to the string or set, or INFINITE_LEN
	anc_min, anc_max:   int, // under `end`, a match's least and most bytes
	lead:               kernel.Byte_Set, // `set` as the kernel scans for it, filled in when kind == .Map
	teddy:              ^Teddy, // filled in when kind == .Teddy
}
#assert(size_of(int) != 8 || size_of(Search_Opt) == (160 when ODIN_ARCH != .arm64 && !kernel.NO_SIMD else 144))
#assert(size_of(int) != 8 || offset_of(Search_Opt, dist_min) == 64)
#assert(size_of(int) != 8 || offset_of(Search_Opt, lead) == 96)

// The bytes a head scan tests one at a time before it scans with the kernel: a candidate within a few bytes is common
// and the scan's setup costs more than testing them.
@(private = "file")
NEAR :: 8

// A rest of the text shorter than this is walked without the scan, whose setup costs more than it saves.
@(private = "file")
SHORT :: 128

// The first place from `at` whose byte is in the set of the head `h`, or -1. The places are those a walk by character
// reaches, stepping `lead_width` from each byte, as Oniguruma's map search does. Over invalid UTF-8 that steps past
// bytes that a scan for the set would stop at. So the scan stops at a byte of `h.lead`, which holds every byte from
// 0x80 too: the bytes before it are ASCII, which the walk reaches one by one, and where it stops at a byte from 0x80
// the walk takes over. Caller guarantees `0 <= at` and `at` is a place the walk reaches.
@(require_results)
next_head_byte :: #force_inline proc "contextless" (h: ^Search_Opt, s: string, at: int) -> int {
	from := at
	if len(s) - at >= SHORT {
		near := at + NEAR
		for from < near {
			#no_bounds_check c := s[from] // 0 <= at <= from < near <= len(s)
			if has_bit(h.set[:], int(c)) {
				return from
			}
			if c >= 0x80 {
				break
			}
			from += 1
		}
		if from == near {
			return scan_to_head_byte(h, s, near)
		}
	}
	return walk_head_byte(h, s, from)
}

// Caller guarantees `0 <= from`.
@(private = "file", require_results)
walk_head_byte :: #force_inline proc "contextless" (h: ^Search_Opt, s: string, from: int) -> int {
	at := from
	for at < len(s) {
		#no_bounds_check c := s[at] // 0 <= from <= at < len(s)
		if has_bit(h.set[:], int(c)) {
			return at
		}
		at += spell.lead_width(c)
	}
	return -1
}

@(private = "file", require_results)
scan_to_head_byte :: #force_no_inline proc "contextless" (h: ^Search_Opt, s: string, from: int) -> int {
	k := kernel.index_set(transmute([]u8)s[from:], h.lead)
	if k < 0 {
		return -1
	}
	at := from + k
	if s[at] >= 0x80 && !has_bit(h.set[:], int(s[at])) {
		return walk_head_byte(h, s, at)
	}
	return at
}

// Returns the index of the first occurrence of `needle` in `haystack`, or -1.
// For a 1-byte needle, tests the first `NEAR` bytes before invoking the 64-byte SIMD scan,
// matching `next_head_byte` so dense single-byte prefixes avoid SIMD setup overhead.
@(require_results)
skip_exact :: #force_no_inline proc "contextless" (haystack, needle: string) -> int {
	if len(needle) == 1 {
		c := needle[0]
		near := min(NEAR, len(haystack))
		for j := 0; j < near; j += 1 {
			if haystack[j] == c {
				return j
			}
		}
		if near == len(haystack) {
			return -1
		}
		k := kernel.index_byte(transmute([]u8)haystack[near:], c)
		return near + k if k >= 0 else -1
	}
	return kernel.index_bytes(transmute([]u8)haystack, transmute([]u8)needle)
}

// Like `skip_exact`, bounding scanned bytes and exact-prefix verification comparisons against the caller's step
// limit (1 step per `SKIP_BYTES_PER_STEP` byte operations) and setting `budget.exceeded` on exhaustion.
// Callers guarantee `budget != nil` and `len(needle) > 0`.
@(cold, require_results)
skip_exact_budget :: #force_no_inline proc "contextless" (haystack, needle: string, budget: ^Step_Budget) -> int {
	nlen := len(needle)
	if nlen > len(haystack) {
		return -1
	}
	max_work, work_ok := budget_max_work(budget)
	if !work_ok {
		return -1
	}
	if nlen == 1 {
		scan_end := len(haystack) if max_work >= u64(len(haystack)) else int(max_work)
		k := skip_exact(haystack[:scan_end], needle)
		if k >= 0 {
			charge_skip_bytes(budget, u64(k + 1))
			return -1 if budget.exceeded else k
		}
		charge_skip_bytes(budget, u64(scan_end))
		return -1
	}
	first := needle[0]
	last_off := nlen - 1
	last := needle[last_off]
	limit := len(haystack) - last_off
	work_bytes := u64(0)
	i := 0
	for i < limit {
		rem := max_work - work_bytes
		scan_len := limit - i if rem >= u64(limit - i) else int(rem)
		rel := kernel.index_byte(transmute([]u8)haystack[i:i + scan_len], first)
		if rel < 0 {
			work_bytes += u64(scan_len)
			break
		}
		pos := i + rel
		work_bytes += u64(rel + 1)
		if haystack[pos + last_off] == last {
			rem_cmp := max_work - work_bytes
			stop := last_off if rem_cmp >= u64(last_off) else 1 + int(rem_cmp)
			k := 1
			for k < stop && haystack[pos + k] == needle[k] {
				k += 1
			}
			work_bytes += u64(k)
			if k == last_off {
				charge_skip_bytes(budget, work_bytes)
				return -1 if budget.exceeded else pos
			}
		} else {
			work_bytes += 1
		}
		i = pos + 1
		if work_bytes >= max_work {
			break
		}
	}
	charge_skip_bytes(budget, work_bytes)
	return -1
}

// The next byte at or after `at` where a match of head `h` can start, or -1 for none (or budget exhaustion).
@(require_results)
skip_head :: #force_inline proc "contextless" (h: ^Search_Opt, s: string, at: int, budget: ^Step_Budget) -> int {
	switch h.kind {
	case .Exact:
		k := skip_exact(s[at:], h.exact) if budget == nil else skip_exact_budget(s[at:], h.exact, budget)
		return at + k if k >= 0 else -1
	case .Teddy:
		k := skip_teddy(h.teddy, s[at:]) if budget == nil else skip_teddy_budget(h.teddy, s[at:], budget)
		return at + k if k >= 0 else -1
	case .Map:
		return next_head_byte(h, s, at) if budget == nil else skip_map_budget(h, s, at, len(s), budget)
	case .None:
		return at
	}
	return at
}

// Computes the starts onig_search tries from `start`: `first` to `last`. `limit` is how far a string or map that the
// optimizer finds may reach. `high` is the last start of the first window, or -1 when the windows are found one at a
// time with `next_window`. Returns ok false when no start can match. Kept out of line so that the matcher inlined into
// `search` keeps its registers.
@(require_results)
search_starts :: #force_no_inline proc "contextless" (
	o: ^Search_Opt,
	s: string,
	start: int,
	budget: ^Step_Budget = nil,
) -> (
	first, last, limit, high: int,
	ok: bool,
) {
	first, last, limit, high = start, len(s), len(s), INFINITE_LEN
	if o.anchored {
		if start != 0 {
			return
		}
		last = min(1, len(s)) // +1 past byte 0 matches Oniguruma's inclusive range (callout parity & `limit`)
	} else if o.end != .None && len(s) > 0 {
		if first, last = end_bounds(o, s, start); first > last {
			return
		}
	}
	if len(s) - first < o.threshold {
		return
	}
	if o.kind == .None {
		return first, last, limit, high, true
	}
	if o.dist_max == INFINITE_LEN {
		return first, last, limit, high, next_window(o, s, first, limit, nil, budget) >= 0
	}
	if len(s) - last >= o.dist_max {
		limit = last + o.dist_max
	}
	return first, last, limit, -1, true
}

// The starts `search` tries from `at`, up to `end` in the window of starts it is in, up to `last` in all.
Starts :: struct {
	at, end, last, limit, high: int,
	windowed:                   bool,
}

@(require_results)
advance_window :: #force_inline proc "contextless" (st: ^Starts, o: ^Search_Opt, s: string, budget: ^Step_Budget = nil) -> bool {
	if st.at > st.end {
		if !st.windowed {
			return false
		}
		if st.at = next_window(o, s, st.at, st.limit, &st.high, budget); st.at < 0 {
			return false
		}
		st.end = min(st.high, st.last)
	}
	return true
}

// Oniguruma's forward_search: returns the next start at or past `at`, in a window of starts from low to high that a
// string or map found at a bounded distance gives, and sets `high^` to that window's last start. Returns -1 when there
// is none (or `budget` is exhausted).
@(require_results)
next_window :: #force_no_inline proc "contextless" (o: ^Search_Opt, s: string, at, limit: int, high: ^int, budget: ^Step_Budget = nil) -> int {
	p := at
	if o.dist_min != 0 {
		if len(s) - p <= o.dist_min {
			return -1
		}
		for q := p + o.dist_min; p < q; {
			p += spell.lead_width(s[p])
		}
	}
	if p >= limit {
		return -1
	}
	if o.kind == .Exact {
		end := limit + min(len(s) - limit, len(o.exact) - 1)
		k := skip_exact(s[p:end], o.exact) if budget == nil else skip_exact_budget(s[p:end], o.exact, budget)
		if k < 0 {
			return -1
		}
		p += k
	} else if budget == nil {
		p = next_head_byte(o, s[:limit], p)
		if p < 0 {
			return -1
		}
	} else if p = skip_map_budget(o, s, p, limit, budget); p < 0 {
		return -1
	}
	if o.dist_max == INFINITE_LEN {
		return at
	}
	high^ = max(p - o.dist_min, 0)
	low := max(p - o.dist_max, 0)
	if low > at {
		low = skip_continuations(s, low)
	}
	return max(at, low)
}

// Returns the first and last start of a match that ends at the text's end, or before a newline that ends it, as
// onig_search's end_buf bounds them. `first` is past `last` when there is none. When the text's final newline is also
// its first byte, or lies before `start`, the starts stay unbounded, as onig_search then skips end_buf.
@(private = "file", require_results)
end_bounds :: proc "contextless" (o: ^Search_Opt, s: string, start: int) -> (first, last: int) {
	first, last = start, len(s)
	min_end, max_end := len(s), len(s)
	if o.end == .Semi_End_Buf && s[len(s) - 1] == '\n' {
		if len(s) == 1 || start > len(s) - 1 {
			return
		}
		min_end = len(s) - 1
	}
	if max_end < o.anc_min {
		return 1, 0
	}
	if o.anc_max != INFINITE_LEN && min_end - first > o.anc_max {
		first = min_end - o.anc_max
		first = skip_continuations(s, first)
	}
	if max_end - (last - 1) < o.anc_min {
		last = max_end - o.anc_min + 1 // +1 past last matching start matches Oniguruma's inclusive range
	}
	return
}

@(private = "file", require_results)
skip_continuations :: #force_inline proc "contextless" (s: string, i: int) -> int {
	j := max(i, 0)
	for j < len(s) && spell.is_continuation(s[j]) {
		j += 1
	}
	return j
}

// Adds to `set` every byte a match of `n` can start with. `ok` is false when that is not known, and `empty` is true
// when `n` can match without a byte, so what follows it starts the match too.
first_bytes :: proc(n: ^Node, set: ^[4]u64) -> (empty: bool, ok: bool) {
	add_rune :: proc(set: ^[4]u64, r: rune) {
		if !utf8.valid_rune(r) {
			return
		}
		buf, _ := utf8.encode_rune(r)
		add_bit(set[:], int(buf[0]))
		if r >= 0x80 && r < 0xC0 { // a search that starts inside a character reads the byte r itself
			add_bit(set[:], int(r))
		}
	}
	switch n.kind {
	case .Empty, .Assert, .Keep:
		return true, true
	case .Char:
		add_rune(set, n.r)
		if n.fold {
			for x := fold_next(n.r); x != n.r; x = fold_next(x) {
				add_rune(set, x)
			}
		}
		return false, true
	case .Str:
		add_rune(set, n.r)
		return false, true
	case .Any:
		if n.dotall {
			return false, false
		}
		set[0] |= ~u64(1 << '\n')
		set[1], set[2], set[3] = max(u64), max(u64), max(u64)
		return false, true
	case .Class:
		set[0] |= n.class.ascii[0] // filled when the class was emitted
		set[1] |= n.class.ascii[1]
		if !ascii_only(n.class) {
			set[2], set[3] = max(u64), max(u64)
		}
		return false, true
	case .Linebreak:
		for b in ([]byte{'\n', '\v', '\f', '\r', 0xC2, 0xE2}) {
			add_bit(set[:], int(b))
		}
		return false, true
	case .Cat:
		for k in n.kids {
			empty, ok = first_bytes(k, set)
			if !ok || !empty {
				return
			}
		}
		return true, true
	case .Alt:
		for k in n.kids {
			e, o := first_bytes(k, set)
			if !o {
				return false, false
			}
			empty ||= e
		}
		return empty, true
	case .Group:
		return first_bytes(n.kids[0], set)
	case .Repeat:
		if n.max == 0 {
			return true, true
		}
		empty, ok = first_bytes(n.kids[0], set)
		return empty || n.min == 0, ok
	case .Look:
		if n.look == .Atomic {
			return first_bytes(n.kids[0], set)
		}
		if n.look == .Ahead {
			tmp: [4]u64
			if e, o := first_bytes(n.kids[0], &tmp); o && !e {
				set^ |= tmp
				return false, true // the match starts where the look-ahead's does
			}
		}
		return true, true // consumes no bytes, so what follows starts the match
	case .Backref, .Cond, .Grapheme, .Call, .Absent:
	}
	return false, false
}

// The most bytes of a literal prefix kept for exact-prefix prefiltering.
@(private = "file")
PREFIX_MAXLEN :: 256

// Appends to `out` the literal every match of `n` starts with, capped at `PREFIX_MAXLEN` bytes total.
// Returns whether `n` is wholly that literal (and fit within the cap).
literal_prefix :: proc(n: ^Node, out: ^[dynamic]byte) -> bool {
	if len(out) >= PREFIX_MAXLEN {
		return false
	}
	#partial switch n.kind {
	case .Char, .Str:
		if !literal(n) {
			return false
		}
		buf: [4]byte
		text := literal_text(n, &buf)
		rem := PREFIX_MAXLEN - len(out)
		if len(text) > rem {
			append(out, text[:rem])
			return false
		}
		append(out, text)
		return true
	case .Cat:
		for k in n.kids {
			if !literal_prefix(k, out) || len(out) >= PREFIX_MAXLEN {
				return false
			}
		}
		return true
	case .Group:
		return literal_prefix(n.kids[0], out)
	case .Repeat:
		// A counted literal is searched as the text it spells, bounded so total prefix length never blows up.
		if n.min == 0 {
			return false
		}
		start := len(out)
		whole := literal_prefix(n.kids[0], out)
		unit := len(out) - start
		if unit == 0 || !whole {
			return false
		}
		rem := PREFIX_MAXLEN - len(out)
		extra := min(n.min - 1, rem / unit)
		if extra > 0 {
			if non_zero_resize(out, len(out) + extra * unit) != nil {
				return false
			}
			for j in 0 ..< extra {
				copy(out[start + (j + 1) * unit:], out[start:start + unit])
			}
		}
		return extra + 1 == n.min && n.max == n.min
	}
	return false
}
