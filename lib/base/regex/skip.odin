#+private
package regex

// Runtime search-start prefiltering, Oniguruma's forward_search and anchor start bounds (regexec.c). Compile-time head
// extraction (`first_bytes`, `literal_prefix`) and search optimization live in optimize.odin. The search tries only the
// starts these leave, so a hopeless search fails at once where Oniguruma's does, and a start that Oniguruma tries runs
// into the retry limit as it does.

import "stury:lib/base/kernel"
import "stury:lib/base/spell"

INFINITE_LEN :: max(int)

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
		low = spell.skip_continuations(s, low)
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
		first = spell.skip_continuations(s, first)
	}
	if max_end - (last - 1) < o.anc_min {
		if max_end + 1 < o.anc_min {
			return 1, 0
		}
		last = max_end - o.anc_min + 1
	}
	return
}
