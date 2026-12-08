package regex

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// The most bytes a sampled text may grow to.
@(private = "file")
SAMPLE_MAX :: 1 << 12

// The most characters `class_rune` collects from one class to choose among.
@(private = "file")
CHOICES :: 128

// A number of the splitmix64 generator below `n` (above 0), advancing `state`.
@(private = "file", require_results)
random_below :: proc "contextless" (state: ^u64, n: int) -> int {
	state^ += 0x9e3779b97f4a7c15
	z := state^
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return int((z ~ (z >> 31)) % u64(max(n, 1)))
}

@(private = "file")
Sampler :: struct {
	out:            strings.Builder,
	state:          ^u64,
	extra:          int,
	start_anchored: bool,
	end_anchored:   bool,
}

// A text that the ECMA pattern `pattern` may match, drawn by the splitmix64 generator that `state` holds, which each
// draw advances. A repeat with no upper bound takes up to `extra` more than its lower, capped at `SAMPLE_MAX` bytes.
// Assertions and look-arounds are passed over, so the text is a candidate whose match the caller checks, and a pattern
// with a backreference gives no text, an error of kind `.Syntax`. A pattern is a search, so a text of fewer than
// `least` characters grows by letters (up to `SAMPLE_MAX` bytes) after the match, or before it when the pattern ends
// with `$` and does not start with `^`. The text comes from `allocator`, and the parse tree from `scratch`, which it is
// freed to.
@(require_results)
sample :: proc(
	pattern: string,
	state: ^u64,
	extra,
	least: int,
	allocator,
	scratch: mem.Allocator,
) -> (text: string, err: Error) {
	ensure(state != nil, "regex.sample: state must not be nil")
	if scratch.procedure == nil {
		return "", MEMORY_OUT
	}
	spare: [SPARE_BYTES]byte = ---
	stack: [8192]byte = ---
	arena: Scratch_Arena
	scratch_arena_init(&arena, scratch, block_size = 4096, initial = stack[:])
	defer scratch_arena_destroy(&arena)
	tmp := Gate{inner = scratch_arena_allocator(&arena), spare = spare[:]}
	text, err = sample_in(pattern, state, extra, least, allocator, gate_allocator(&tmp))
	if tmp.failed {
		return "", MEMORY_OUT
	}
	return
}

@(private = "file")
sample_in :: proc(
	pattern: string,
	state: ^u64,
	extra,
	least: int,
	allocator,
	tree: mem.Allocator,
) -> (text: string, err: Error) {
	context.allocator = tree
	pat, message := parse(pattern, Options{ecma = true})
	if message != "" {
		// Return a static message so nothing references the scratch arena or stack buffer after `sample` returns.
		return "", {.Syntax, "invalid pattern"}
	}
	s := Sampler{out = strings.builder_make(tree), state = state, extra = extra}
	if !walk(&s, pat.root) {
		return "", {.Syntax, "pattern cannot be sampled"}
	}
	if gate_failed(tree) {
		return "", MEMORY_OUT
	}
	raw := strings.to_string(s.out)
	pad_len := min(max(max(least, 0) - utf8.rune_count_in_string(raw), 0), max(SAMPLE_MAX - len(raw), 0))
	off := 0
	if pad_len > 0 && s.end_anchored {
		off = 0 if s.start_anchored else pad_len
		pad_len = off
	}
	total := len(raw) + pad_len
	if total == 0 { return "", {} }
	if allocator.procedure == nil { return "", MEMORY_OUT }
	buf, aerr := make([]u8, total, allocator)
	if aerr != nil || buf == nil { return "", MEMORY_OUT }
	copy(buf[off:], raw)
	for &c in (buf[:off] if off > 0 else buf[len(raw):]) {
		c = u8('a' + random_below(state, 26))
	}
	return string(buf), {}
}

@(private = "file")
walk :: proc(s: ^Sampler, n: ^Node) -> bool {
	if n == nil { return true }
	switch n.kind {
	case .Empty, .Look, .Keep:
	case .Assert:
		if strings.builder_len(s.out) == 0 && n.assert == .Begin_Buf { s.start_anchored = true }
		if n.assert == .End_Buf { s.end_anchored = true }
	case .Char:
		if !utf8.valid_rune(n.r) || strings.builder_len(s.out) + utf8.rune_size(n.r) > SAMPLE_MAX { return false }
		strings.write_rune(&s.out, n.r)
		s.end_anchored = false
	case .Str:
		if strings.builder_len(s.out) + len(n.text) > SAMPLE_MAX { return false }
		strings.write_string(&s.out, n.text)
		s.end_anchored = false
	case .Class:
		r, ok := class_rune(s, n.class)
		if !ok || strings.builder_len(s.out) + utf8.rune_size(r) > SAMPLE_MAX { return false }
		strings.write_rune(&s.out, r)
		s.end_anchored = false
	case .Cat:
		for k in n.kids {
			if !walk(s, k) { return false }
		}
	case .Alt:
		return len(n.kids) > 0 && walk(s, n.kids[random_below(s.state, len(n.kids))])
	case .Group:
		return walk(s, n.kids[0])
	case .Repeat:
		lo := min(n.min, SAMPLE_MAX)
		span := s.extra if n.max < 0 else min(n.max - n.min, s.extra)
		room := max(SAMPLE_MAX - strings.builder_len(s.out), 0)
		// An iteration that wrote nothing can be taken for each one left, so a repeat of an empty body ends at once.
		for _ in 0 ..< lo + random_below(s.state, min(max(span, 0), max(room - lo, 0)) + 1) {
			at := strings.builder_len(s.out)
			if !walk(s, n.kids[0]) { return false }
			if strings.builder_len(s.out) == at { break }
		}
	case .Any, .Backref, .Cond, .Linebreak, .Grapheme, .Call, .Absent:
		return false
	}
	return true
}

// Picks a rune matching `cls`: printable ASCII first, then boundary runes of `cls.ranges` and `cls.props`
// (adjacent runes when negated), then a fallback scan below U+3000.
// `#force_no_inline` keeps the 512-byte `choices` buffer out of `walk`'s recursive stack frame.
@(private = "file")
class_rune :: #force_no_inline proc(s: ^Sampler, cls: ^Class) -> (rune, bool) {
	choices: [CHOICES]rune = ---
	n := 0
	#assert(0x7e - 0x20 + 1 <= CHOICES)
	for r in rune(0x20) ..= rune(0x7e) {
		if class_match_slow(cls, r) {
			choices[n] = r
			n += 1
		}
	}
	add_ends :: proc(cls: ^Class, choices: ^[CHOICES]rune, n: ^int, lo, hi: rune, neg: bool) {
		cand := [2]rune{
			0xD7FF if lo - 1 >= 0xD800 && lo - 1 <= 0xDFFF else lo - 1,
			0xE000 if hi + 1 >= 0xD800 && hi + 1 <= 0xDFFF else hi + 1,
		} if neg else [2]rune{lo, hi}
		for r in cand {
			if r > 0x7e && n^ < CHOICES && utf8.valid_rune(r) && class_match_slow(cls, r) {
				choices[n^] = r
				n^ += 1
			}
		}
	}
	for g in cls.ranges {
		add_ends(cls, &choices, &n, g[0], g[1], cls.negated)
	}
	SPAN :: 1 << RANGE_SPAN_BITS - 1
	for it in cls.props {
		t := TABLE_WORD if int(it.table) == TABLE_CLASS_WORD else int(it.table)
		if t < 0 || t + 1 >= len(PROPERTY_TABLES) { continue }
		for e in PROPERTY_RANGES[PROPERTY_TABLES[t]:PROPERTY_TABLES[t + 1]] {
			lo := rune(e >> RANGE_SPAN_BITS)
			add_ends(cls, &choices, &n, lo, lo + rune(e & SPAN), cls.negated != it.neg)
			if n >= CHOICES { break }
		}
	}
	for r := rune(0); n == 0 && r < 0x3000; r += 1 {
		if utf8.valid_rune(r) && class_match_slow(cls, r) {
			choices[n] = r
			n += 1
		}
	}
	if n == 0 { return 0, false }
	return choices[random_below(s.state, n)], true
}
