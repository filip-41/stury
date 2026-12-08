#+private
package regex

// Distance-0 head extraction (`first_bytes`, `literal_prefix`), runtime search-start prefiltering, Oniguruma's
// forward_search, step-budgeted exact-prefix scanning, and anchor start bounds (regexec.c). Compile-time Oniguruma
// search optimization (`search_opt`) lives in optimize.odin.

import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

INFINITE_LEN :: max(int)

@(private = "file")
SKIP_BYTES_PER_STEP :: 64

// Tracks byte-scanning / exact-prefix verification work against a caller-supplied step budget (`steps > 0`).
Step_Budget :: struct {
	limit:    int,
	spent:    int,
	sub:      int, // byte-work remainder in [0, SKIP_BYTES_PER_STEP)
	exceeded: bool,
}

@(private = "file")
charge_skip_bytes :: #force_inline proc "contextless" (b: ^Step_Budget, work_bytes: int) {
	total := b.sub + work_bytes
	b.spent += total / SKIP_BYTES_PER_STEP
	b.sub = total % SKIP_BYTES_PER_STEP
	if b.spent > b.limit {
		b.exceeded = true
	}
}

@(private = "file")
Search_Kind :: enum u8 {
	None,
	Exact, // a match holds `exact` at a distance from its start
	Map, // a match holds a byte of `set` at a distance from its start
}

@(private = "file")
End_Anchor :: enum u8 {
	None,
	End_Buf, // every match ends at the text's end
	Semi_End_Buf, // or before a newline that ends the text
}

// The string or byte set the search skips by, and the anchors, as Oniguruma's regex_t keeps them.
Search_Opt :: struct {
	lead:               kernel.Byte_Set, // `set` as the kernel scans for it, filled in when kind == .Map
	set:                [4]u64,
	exact:              string,
	dist_min, dist_max: int, // least and greatest distance from the match start to the string or set, or INFINITE_LEN
	threshold:          int, // the fewest bytes past the search's start a match needs
	anc_min, anc_max:   int, // under `end`, a match's least and most bytes
	kind:               Search_Kind,
	anchored:           bool, // every match starts at \A
	end:                End_Anchor,
}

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
// the walk takes over. `at` must be a place the walk reaches.
next_head_byte :: #force_inline proc(h: ^Search_Opt, s: string, at: int) -> int {
	from := at
	if len(s) - at >= SHORT {
		near := at + NEAR
		for from < near {
			c := s[from]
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

@(private = "file")
walk_head_byte :: #force_inline proc(h: ^Search_Opt, s: string, from: int) -> int {
	at := from
	for at < len(s) && !has_bit(h.set[:], int(s[at])) {
		at += spell.lead_width(s[at])
	}
	return at if at < len(s) else -1
}

@(private = "file")
scan_to_head_byte :: #force_no_inline proc(h: ^Search_Opt, s: string, from: int) -> int {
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

// Like `skip_exact`, but when `budget != nil` bounds scanned bytes and exact-prefix verification comparisons against
// the caller's step limit (1 step per `SKIP_BYTES_PER_STEP` byte operations) and sets `budget.exceeded` on exhaustion.
skip_exact_budget :: proc "contextless" (haystack, needle: string, budget: ^Step_Budget) -> int {
	if budget == nil {
		return skip_exact(haystack, needle)
	}
	nlen := len(needle)
	if nlen == 0 {
		return 0
	}
	if nlen > len(haystack) {
		return -1
	}
	if budget.spent > budget.limit {
		budget.exceeded = true
		return -1
	}
	rem_steps := budget.limit - budget.spent
	max_work := SKIP_BYTES_PER_STEP - budget.sub
	if rem_steps > 0 {
		step_bytes := max(int) if rem_steps > max(int) / SKIP_BYTES_PER_STEP else rem_steps * SKIP_BYTES_PER_STEP
		max_work = max(int) if step_bytes > max(int) - max_work else step_bytes + max_work
	}
	if nlen == 1 {
		scan_end := min(len(haystack), max_work)
		k := skip_exact(haystack[:scan_end], needle)
		if k >= 0 {
			charge_skip_bytes(budget, k + 1)
			return -1 if budget.exceeded else k
		}
		charge_skip_bytes(budget, scan_end)
		if scan_end < len(haystack) {
			budget.exceeded = true
		}
		return -1
	}
	first := needle[0]
	last_off := nlen - 1
	last := needle[last_off]
	limit := len(haystack) - last_off
	work_bytes := 0
	i := 0
	for i < limit {
		rem := max_work - work_bytes
		if rem <= 0 {
			charge_skip_bytes(budget, work_bytes)
			budget.exceeded = true
			return -1
		}
		scan_end := i + min(limit - i, rem)
		rel := kernel.index_byte(transmute([]u8)haystack[i:scan_end], first)
		if rel < 0 {
			work_bytes += scan_end - i
			charge_skip_bytes(budget, work_bytes)
			if scan_end < limit {
				budget.exceeded = true
			}
			return -1
		}
		pos := i + rel
		work_bytes += rel + 1
		if haystack[pos + last_off] == last {
			rem_cmp := max_work - work_bytes
			stop := min(last_off, 1 + max(rem_cmp, 0))
			k := 1
			for k < stop && haystack[pos + k] == needle[k] {
				k += 1
			}
			work_bytes += k
			if k == last_off {
				charge_skip_bytes(budget, work_bytes)
				return -1 if budget.exceeded else pos
			}
			if work_bytes >= max_work {
				charge_skip_bytes(budget, work_bytes)
				budget.exceeded = true
				return -1
			}
		} else {
			work_bytes += 1
		}
		i = pos + 1
		if work_bytes >= max_work && i < limit {
			charge_skip_bytes(budget, work_bytes)
			budget.exceeded = true
			return -1
		}
	}
	charge_skip_bytes(budget, work_bytes)
	return -1
}

// The next byte at or after `at` where a match of head `h` can start, or -1 for none (or budget exhaustion).
skip_head :: #force_inline proc(h: ^Search_Opt, s: string, at: int, budget: ^Step_Budget = nil) -> int {
	if h.kind == .Exact {
		k := skip_exact(s[at:], h.exact) if budget == nil else skip_exact_budget(s[at:], h.exact, budget)
		return at + k if k >= 0 else -1
	}
	return next_head_byte(h, s, at) if h.kind == .Map else at
}

// Computes the starts onig_search tries from `start`: `first` to `last`. `limit` is how far a string or map that the
// optimizer finds may reach. `high` is the last start of the first window, or -1 when the windows are found one at a
// time with `next_window`. Returns ok false when no start can match. Kept out of line so that the matcher inlined into
// `search` keeps its registers.
search_starts :: #force_no_inline proc(
	o: ^Search_Opt,
	s: string,
	start: int,
) -> (
	first, last, limit, high: int,
	ok: bool,
) {
	first, last, limit, high = start, len(s), len(s), INFINITE_LEN
	if o.anchored {
		if start != 0 {
			return
		}
		last = min(1, len(s))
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
		return first, last, limit, high, next_window(o, s, first, limit, nil) >= 0
	}
	if len(s) - last >= o.dist_max {
		limit = last + o.dist_max
	}
	return first, last, limit, -1, true
}

// Oniguruma's forward_search: returns the next start at or past `at`, in a window of starts from low to high that a
// string or map found at a bounded distance gives, and sets `high^` to that window's last start. Returns -1 when there
// is none.
next_window :: #force_no_inline proc(o: ^Search_Opt, s: string, at, limit: int, high: ^int) -> int {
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
		if len(o.exact) == 0 {
			return at
		}
		end := limit + min(len(s) - limit, len(o.exact) - 1)
		k := skip_exact(s[p:end], o.exact)
		if k < 0 {
			return -1
		}
		p += k
	} else {
		p = next_head_byte(o, s[:limit], p)
		if p < 0 {
			return -1
		}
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
@(private = "file")
end_bounds :: proc(o: ^Search_Opt, s: string, start: int) -> (first, last: int) {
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
		if max_end + 1 < o.anc_min {
			return 1, 0
		}
		last = max_end - o.anc_min + 1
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
		if !ascii_only(n.class) || folds_out_of_ascii(n.class) {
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
			if e, o := first_bytes(n.kids[0], set); o && !e {
				return false, true // the match starts where the look-ahead's does
			}
		}
		return true, true // consumes no bytes, so what follows starts the match
	case .Backref, .Cond, .Grapheme, .Call, .Absent:
	}
	return false, false
}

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
		one: [dynamic]byte
		defer delete(one)
		whole := literal_prefix(n.kids[0], &one)
		if len(one) == 0 {
			return false
		}
		rem := PREFIX_MAXLEN - len(out)
		if !whole {
			take := min(len(one), rem)
			append(out, ..one[:take])
			return false
		}
		reps := min(n.min, rem / len(one))
		for _ in 0 ..< reps {
			append(out, ..one[:])
		}
		return reps == n.min && n.max == n.min
	}
	return false
}

// The most bytes of a literal prefix kept for exact-prefix prefiltering.
@(private = "file")
PREFIX_MAXLEN :: 256
