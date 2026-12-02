package regex_probe

import "core:fmt"
import "core:mem"
import "core:strings"
import bench "bench:harness"
import regex "stury:lib/base/regex"

SKIP_LEN :: 64 * 1024

Probe_Data :: struct {
	arena:       mem.Dynamic_Arena,
	alloc:       mem.Allocator,
	scratch:     regex.Scratch,
	re_ecma:     regex.Regex,
	re_spans:    regex.Regex,
	re_skip:     regex.Regex,
	re_vm:       regex.Regex,
	re_backref:  regex.Regex,
	re_count:    regex.Regex,
	re_unicode:  regex.Regex,
	re_big:      regex.Regex,
	re_wide:     regex.Regex,
	re_words:    regex.Regex,
	hay_hit:     string,
	hay_miss:    string,
	hay_logs:    string,
	hay_skip:    string,
	hay_kv:      string,
	hay_backref: string,
	hay_count:   string,
	hay_unicode: string,
	hay_big:     string,
	hay_wide:    string,
	hay_words:   string,
	small_pats:  [64]string,
	compile_pats: [8]string,
}

bench_dfa_ecma_hit :: proc(d: ^Probe_Data) -> u64 {
	ok, err := regex.search(&d.re_ecma, d.hay_hit, 0, nil, &d.scratch)
	return (u64(1) if ok else u64(0)) + u64(err.kind)
}

bench_dfa_ecma_miss :: proc(d: ^Probe_Data) -> u64 {
	ok, err := regex.search(&d.re_ecma, d.hay_miss, 0, nil, &d.scratch)
	return (u64(1) if ok else u64(0)) + u64(err.kind)
}

bench_dfa_spans_jq :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	caps: [2]int
	pos := 0
	for pos < len(d.hay_logs) {
		ok, err := regex.search(&d.re_spans, d.hay_logs, pos, caps[:], &d.scratch)
		if !ok || err.kind != .None {
			break
		}
		sum = sum * 31 + u64(caps[0]) + u64(caps[1])
		pos = max(caps[1], pos + 1)
	}
	return sum
}

bench_head_skip_set :: proc(d: ^Probe_Data) -> u64 {
	caps: [2]int
	ok, err := regex.search(&d.re_skip, d.hay_skip, 0, caps[:], &d.scratch)
	if !ok || err.kind != .None {
		return 0
	}
	return u64(caps[0]) + u64(caps[1])
}

bench_vm_captures :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	caps: [6]int
	pos := 0
	for pos < len(d.hay_kv) {
		ok, err := regex.search(&d.re_vm, d.hay_kv, pos, caps[:], &d.scratch)
		if !ok || err.kind != .None {
			break
		}
		sum = sum * 31 + u64(caps[2]) + u64(caps[5])
		pos = max(caps[1], pos + 1)
	}
	return sum
}

bench_vm_backref :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	caps: [4]int
	pos := 0
	for pos < len(d.hay_backref) {
		ok, err := regex.search(&d.re_backref, d.hay_backref, pos, caps[:], &d.scratch)
		if !ok || err.kind != .None {
			break
		}
		sum = sum * 31 + u64(caps[0]) + u64(caps[1])
		pos = max(caps[1], pos + 1)
	}
	return sum
}

bench_counting_ecma :: proc(d: ^Probe_Data) -> u64 {
	ok, err := regex.search(&d.re_count, d.hay_count, 0, nil, &d.scratch)
	return (u64(1) if ok else u64(0)) + u64(err.kind)
}

bench_unicode_class :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	caps: [6]int
	pos := 0
	for pos < len(d.hay_unicode) {
		ok, err := regex.search(&d.re_unicode, d.hay_unicode, pos, caps[:], &d.scratch)
		if !ok || err.kind != .None {
			break
		}
		sum = sum * 31 + u64(caps[2]) + u64(caps[5])
		pos = max(caps[1], pos + 1)
	}
	return sum
}

bench_dfa_big_table_256k :: proc(d: ^Probe_Data) -> u64 {
	ok, err := regex.search(&d.re_big, d.hay_big, 0, nil, &d.scratch)
	return (u64(1) if ok else u64(0)) + u64(err.kind)
}

bench_dfa_wide_alphabet_256k :: proc(d: ^Probe_Data) -> u64 {
	ok, err := regex.search(&d.re_wide, d.hay_wide, 0, nil, &d.scratch)
	return (u64(1) if ok else u64(0)) + u64(err.kind)
}

bench_dfa_many_alternatives_256k :: proc(d: ^Probe_Data) -> u64 {
	ok, err := regex.search(&d.re_words, d.hay_words, 0, nil, &d.scratch)
	return (u64(1) if ok else u64(0)) + u64(err.kind)
}

bench_compile_dfa_64small :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	pa, sa: mem.Dynamic_Arena
	mem.dynamic_arena_init(&pa)
	mem.dynamic_arena_init(&sa)
	defer mem.dynamic_arena_destroy(&pa)
	defer mem.dynamic_arena_destroy(&sa)
	palloc := mem.dynamic_arena_allocator(&pa)
	salloc := mem.dynamic_arena_allocator(&sa)
	for pat in d.small_pats {
		re, err := regex.compile(pat, .Ecma, {}, palloc, salloc, automaton = true)
		if err.kind == .None {
			sum = sum * 31 + u64(len(re.insts)) + (u64(1) if re.dfa != nil else u64(0))
		}
	}
	return sum
}

bench_compile_dfa :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	pa, sa: mem.Dynamic_Arena
	mem.dynamic_arena_init(&pa)
	mem.dynamic_arena_init(&sa)
	defer mem.dynamic_arena_destroy(&pa)
	defer mem.dynamic_arena_destroy(&sa)
	palloc := mem.dynamic_arena_allocator(&pa)
	salloc := mem.dynamic_arena_allocator(&sa)
	for pat in d.compile_pats {
		mem.dynamic_arena_reset(&pa)
		mem.dynamic_arena_reset(&sa)
		re, err := regex.compile(pat, .Ecma, {}, palloc, salloc, automaton = true, spans = true)
		if err.kind == .None {
			sum = sum * 31 + u64(len(re.insts)) + (u64(1) if re.dfa != nil else u64(0))
		}
	}
	return sum
}

must_compile :: proc(pat: string, syntax: regex.Syntax, flags: regex.Flags, alloc, scratch: mem.Allocator, spans := false) -> regex.Regex {
	re, err := regex.compile(pat, syntax, flags, alloc, scratch, automaton = true, spans = spans)
	assert(err.kind == .None)
	return re
}

search_text :: proc(re: ^regex.Regex, hay: string, d: ^Probe_Data) -> string {
	ok, err := regex.search(re, hay, 0, nil, &d.scratch)
	return fmt.tprint(ok, err.kind)
}

parity_dfa_ecma_hit :: proc(d: ^Probe_Data) -> string {
	return search_text(&d.re_ecma, d.hay_hit, d)
}

parity_dfa_ecma_miss :: proc(d: ^Probe_Data) -> string {
	return search_text(&d.re_ecma, d.hay_miss, d)
}

parity_counting_ecma :: proc(d: ^Probe_Data) -> string {
	return search_text(&d.re_count, d.hay_count, d)
}

parity_dfa_big_table_256k :: proc(d: ^Probe_Data) -> string {
	return search_text(&d.re_big, d.hay_big, d)
}

parity_dfa_wide_alphabet_256k :: proc(d: ^Probe_Data) -> string {
	return search_text(&d.re_wide, d.hay_wide, d)
}

parity_dfa_many_alternatives_256k :: proc(d: ^Probe_Data) -> string {
	return search_text(&d.re_words, d.hay_words, d)
}

main :: proc() {
	d := new(Probe_Data)
	mem.dynamic_arena_init(&d.arena)
	d.alloc = mem.dynamic_arena_allocator(&d.arena)

	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena)
	salloc := mem.dynamic_arena_allocator(&scratch_arena)

	serr: regex.Error
	d.scratch, serr = regex.scratch_make(context.allocator)
	assert(serr.kind == .None)
	defer {
		regex.scratch_destroy(&d.scratch)
		mem.dynamic_arena_destroy(&scratch_arena)
		mem.dynamic_arena_destroy(&d.arena)
		free(d)
	}

	d.re_ecma = must_compile(`[a-z]+-[0-9]{4}-[A-Z]{2}`, .Ecma, {}, d.alloc, salloc)
	d.re_spans = must_compile(`[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z`, .Oniguruma, {}, d.alloc, salloc, spans = true)
	d.re_skip = must_compile(`[QXZ][a-z]{3}`, .Oniguruma, {}, d.alloc, salloc, spans = true)
	d.re_vm = must_compile(`([a-z]+)=([0-9]+);`, .Oniguruma, {}, d.alloc, salloc)
	d.re_backref = must_compile(`([a-z]{3,6})-\1`, .Oniguruma, {}, d.alloc, salloc)
	d.re_count = must_compile(`(?:[a-z]{12,24}|[0-9]{4,8}){40,60}`, .Ecma, {}, d.alloc, salloc)
	d.re_unicode = must_compile(`(\p{Letter}+)\s+(\p{Nd}+)`, .Oniguruma, {}, d.alloc, salloc)

	// Automata of a few hundred states over 256 KiB of text that never matches, so the search reads every byte.
	d.re_big = must_compile(`[a-z]*[a-d][a-z0-9]{7}!`, .Ecma, {}, d.alloc, salloc)
	d.re_wide = must_compile(`\p{Letter}*\p{Lu}[\p{Letter}\p{Nd}]{4}!`, .Ecma, {}, d.alloc, salloc)
	big := make([]u8, 256 * 1024, d.alloc)
	seed := u32(12345)
	alphabet := "abcdefghijklmnopqrstuvwxyz0123456789"
	for i in 0 ..< len(big) {
		seed = seed * 1664525 + 1013904223
		big[i] = alphabet[(seed >> 16) % 36]
	}
	d.hay_big = string(big)
	// 30 words of 5 characters from 62, the most the build's work budget takes over a 64-symbol alphabet.
	letters := "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	words := strings.builder_make(d.alloc)
	strings.write_string(&words, "(?:")
	for w in 0 ..< 30 {
		if w > 0 {
			strings.write_byte(&words, '|')
		}
		for _ in 0 ..< 5 {
			seed = seed * 1664525 + 1013904223
			strings.write_byte(&words, letters[(seed >> 16) % 62])
		}
	}
	strings.write_byte(&words, ')')
	d.re_words = must_compile(strings.to_string(words), .Ecma, {}, d.alloc, salloc)
	text := make([]u8, len(big), d.alloc)
	for i in 0 ..< len(text) {
		seed = seed * 1664525 + 1013904223
		text[i] = letters[(seed >> 16) % 62]
	}
	d.hay_words = string(text)
	d.hay_wide = strings.repeat("Hello wörld Żółć 東京 abc123 Ünï ", 8192, d.alloc)

	// 16 KiB haystacks for ECMA DFA hit (near end) & miss.
	base_miss := strings.repeat("alpha-beta-gamma-delta-12345678 ", 512, d.alloc)
	d.hay_miss = base_miss
	d.hay_hit = strings.concatenate({base_miss[:len(base_miss) - 32], "order-2026-PL tail"}, d.alloc)

	// ~16 KiB log text with embedded ISO timestamps.
	d.hay_logs = strings.repeat("INFO 2026-11-28T17:52:01Z request_id=abc123 status=200 ok\n", 280, d.alloc)

	// 64 KiB lowercase ASCII with one `[QXZ][a-z]{3}` match near the end (exercises SIMD `index_set` head skip).
	skip_buf := make([]u8, SKIP_LEN, d.alloc)
	for i in 0 ..< SKIP_LEN {
		skip_buf[i] = u8('a' + (i % 26))
	}
	skip_buf[SKIP_LEN - 19] = 'Q'
	skip_buf[SKIP_LEN - 18] = 'z'
	skip_buf[SKIP_LEN - 17] = 'x'
	skip_buf[SKIP_LEN - 16] = 'y'
	d.hay_skip = string(skip_buf)

	// ~4 KiB key-value text for VM captures.
	d.hay_kv = strings.repeat("host=42;port=8080;timeout=1500;retries=3; ", 96, d.alloc)

	// ~4 KiB text with periodic repeated tokens for backreference VM.
	d.hay_backref = strings.repeat("abc-def ghi-jkl mno-mno pqr-stu vwx-yz ", 100, d.alloc)

	// ~4 KiB text with a 44-repeat match near the end to exercise the ECMA counting automaton.
	d.hay_count = strings.concatenate({
		strings.repeat("short123 ", 400, d.alloc),
		strings.repeat("abcdefghijkl2026", 22, d.alloc),
	}, d.alloc)

	// ~4 KiB mixed UTF-8 for Unicode property classes.
	d.hay_unicode = strings.repeat("hello 123 café 456 żółć 789 東京 012 ", 96, d.alloc)

	d.compile_pats = {
		`^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$`,
		`[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z`,
		`[a-z]{12,24}[0-9]{4,8}`,
		`(?:foo|bar|baz|qux)+[0-9]+`,
		`[A-Z][a-z0-9_]{2,31}`,
		`\p{Letter}+[\p{Nd}_-]*`,
		`https?://[a-z0-9.-]+(?:/[a-z0-9._~:/?#\[\]@!$&'()*+,;=-]*)?`,
		`^v[0-9]+\.[0-9]+\.[0-9]+(?:-[a-z0-9.]+)?$`,
	}

	for i in 0 ..< len(d.small_pats) {
		d.small_pats[i] = strings.concatenate({"^k", strings.repeat("[a-f]", i % 5 + 1, d.alloc), "[0-9]+x?$"}, d.alloc)
	}

	bench.run_with("dfa_ecma_hit_16k", len(d.hay_hit), d, bench_dfa_ecma_hit, parity_dfa_ecma_hit)
	bench.run_with("dfa_ecma_miss_16k", len(d.hay_miss), d, bench_dfa_ecma_miss, parity_dfa_ecma_miss)
	bench.run_with("dfa_spans_jq_16k", len(d.hay_logs), d, bench_dfa_spans_jq)
	bench.run_with("head_skip_set_64k", len(d.hay_skip), d, bench_head_skip_set)
	bench.run_with("vm_captures_4k", len(d.hay_kv), d, bench_vm_captures)
	bench.run_with("vm_backref_4k", len(d.hay_backref), d, bench_vm_backref)
	bench.run_with("counting_ecma_4k", len(d.hay_count), d, bench_counting_ecma, parity_counting_ecma)
	bench.run_with("unicode_class_4k", len(d.hay_unicode), d, bench_unicode_class)
	bench.run_with("compile_dfa_8pats", 0, d, bench_compile_dfa)
	bench.run_with("dfa_big_table_256k", len(d.hay_big), d, bench_dfa_big_table_256k, parity_dfa_big_table_256k)
	bench.run_with("dfa_wide_alphabet_256k", len(d.hay_wide), d, bench_dfa_wide_alphabet_256k, parity_dfa_wide_alphabet_256k)
	bench.run_with("dfa_many_alternatives_256k", len(d.hay_words), d, bench_dfa_many_alternatives_256k, parity_dfa_many_alternatives_256k)
	bench.run_with("compile_dfa_64small", 0, d, bench_compile_dfa_64small)
}
