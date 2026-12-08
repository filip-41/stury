package query_test

import "core:fmt"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
a_pattern_compiles_once_per_dialect_and_flags :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	pattern := query.text_borrowed("a(?<n>b)")
	first, s1 := query.regex_compile(&x.h, &cache, pattern, .Oniguruma, {})
	again, s2 := query.regex_compile(&x.h, &cache, pattern, .Oniguruma, {})
	folded, s3 := query.regex_compile(&x.h, &cache, pattern, .Oniguruma, {fold = true})
	testing.expect(t, s1 == .Ok && s2 == .Ok && s3 == .Ok)
	testing.expect(t, first == again)
	testing.expect(t, first != folded)
	testing.expect_value(t, query.regex_groups(first), 1)
	testing.expect_value(t, query.regex_group_name(first, 1), "n")
}

@(test)
a_search_gives_byte_bounds_per_group :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	re, status := query.regex_compile(&x.h, &cache, query.text_borrowed("(é)(x)?"), .Oniguruma, {})
	testing.expect(t, status == .Ok)
	found: [6]int
	hit, s := query.regex_search(&x.h, &cache, re, "aé", 0, found[:])
	testing.expect(t, hit && s == .Ok)
	testing.expect_value(t, found, [6]int{1, 3, 1, 3, -1, -1})
	hit, _ = query.regex_search(&x.h, &cache, re, "aé", 3, found[:])
	testing.expect(t, !hit)
}

@(test)
a_pattern_that_does_not_compile_fails_with_the_matchers_words :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	_, status := query.regex_compile(&x.h, &cache, query.text_borrowed("("), .Oniguruma, {})
	testing.expect(t, status == .Error)
	e := query.take_error(&x.h)
	testing.expect_value(t, e.kind, query.Error_Kind.Pattern)
	testing.expect_value(t, e.detail, "end pattern with unmatched parenthesis")
	query.destroy_error(&x.h, &e)
}

@(test)
compiled_patterns_count_against_the_memory_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	for dialect in ([]query.Regex_Dialect{.Oniguruma, .Ecma}) {
		x.h.limit = 0
		_, status := query.regex_compile(&x.h, &cache, query.text_borrowed("(a+)+b[0-9]{1,5}c(d|e|f)+"), dialect, {})
		testing.expect(t, status == .Ok)
		testing.expect(t, x.h.used > 0)
		query.regex_cache_destroy(&cache)
		testing.expect_value(t, x.h.used, 0)
		x.h.limit = 64
		_, status = query.regex_compile(&x.h, &cache, query.text_borrowed("(a+)+b[0-9]{1,5}c(d|e|f)+"), dialect, {})
		testing.expect(t, status == .Error)
		testing.expect_value(t, x.h.err.kind, query.Error_Kind.Memory)
		query.clear_error(&x.h)
	}
}

@(test)
a_code_walk_turns_bytes_into_code_points_and_back :: proc(t: ^testing.T) {
	util.deadline(t)
	s := "aé€b"
	w: query.Code_Walk
	testing.expect_value(t, query.code_points_before(&w, s, 3), 2)
	testing.expect_value(t, query.code_points_before(&w, s, 6), 3)
	testing.expect_value(t, query.code_points_before(&w, s, 1), 1)
	testing.expect_value(t, query.code_point_start(&w, s, 2), 3)
	testing.expect_value(t, query.code_point_start(&w, s, 9), len(s))
}

@(test)
regex_search_respects_step_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	re, status := query.regex_compile(&x.h, &cache, query.text_borrowed(`^(a|a)*\1$`), .Oniguruma, {})
	testing.expect(t, status == .Ok)
	found: [4]int
	hit, s := query.regex_search(&x.h, &cache, re, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", 0, found[:], steps = 100)
	testing.expect(t, !hit && s == .Error)
	e := query.take_error(&x.h)
	testing.expect_value(t, e.kind, query.Error_Kind.Budget)
	testing.expect_value(t, e.budget, tape.Budget_Kind.Steps)
	query.destroy_error(&x.h, &e)
}

@(test)
a_compiled_pattern_stays_valid_until_the_cache_is_trimmed :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	first, _ := query.regex_compile(&x.h, &cache, query.text_borrowed("a(b)"), .Oniguruma, {})
	for i in 0 ..< 70 {
		_, s := query.regex_compile(&x.h, &cache, query.text_borrowed(fmt.tprintf("x%d", i)), .Oniguruma, {})
		testing.expect_value(t, s, query.Status.Ok)
	}
	found: [4]int
	hit, s := query.regex_search(&x.h, &cache, first, "zab", 0, found[:])
	testing.expect(t, hit && s == .Ok)
	testing.expect_value(t, found, [4]int{1, 3, 2, 3})
	again, _ := query.regex_compile(&x.h, &cache, query.text_borrowed("a(b)"), .Oniguruma, {})
	testing.expect(t, again == first)
	query.regex_cache_trim(&cache)
	fresh, fs := query.regex_compile(&x.h, &cache, query.text_borrowed("a(b)"), .Oniguruma, {})
	testing.expect_value(t, fs, query.Status.Ok)
	hit, s = query.regex_search(&x.h, &cache, fresh, "ab", 0, found[:])
	testing.expect(t, hit && s == .Ok)
}

@(test)
a_pattern_that_does_not_compile_is_remembered :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	BAD :: 40
	for pass in 0 ..< 2 {
		used := x.h.used
		for i in 0 ..< BAD {
			_, s := query.regex_compile(&x.h, &cache, query.text_borrowed(fmt.tprintf("(%d", i)), .Oniguruma, {})
			testing.expect_value(t, s, query.Status.Error)
			testing.expect_value(t, x.h.err.kind, query.Error_Kind.Pattern)
			testing.expect_value(t, x.h.err.detail, "end pattern with unmatched parenthesis")
			query.clear_error(&x.h)
		}
		if pass == 1 {
			testing.expect_value(t, x.h.used, used)
		}
	}
}

@(test)
an_ecma_search_reads_its_own_dialect :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	re, status := query.regex_compile(&x.h, &cache, query.text_borrowed(`(\d+)-(?<w>[a-z]+)`), .Ecma, {})
	testing.expect_value(t, status, query.Status.Ok)
	testing.expect_value(t, query.regex_groups(re), 2)
	testing.expect_value(t, query.regex_group_name(re, 2), "w")
	found: [6]int
	hit, s := query.regex_search(&x.h, &cache, re, "ab 12-xy", 0, found[:])
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect(t, hit)
	testing.expect_value(t, found, [6]int{3, 8, 3, 5, 6, 8})
	onig, _ := query.regex_compile(&x.h, &cache, query.text_borrowed(`(\d+)-(?<w>[a-z]+)`), .Oniguruma, {})
	testing.expect(t, onig != re)
}

@(test)
a_failed_pattern_is_cached_and_fails_again_the_same_way :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	for _ in 0 ..< 2 {
		_, status := query.regex_compile(&x.h, &cache, query.text_borrowed("("), .Oniguruma, {})
		testing.expect_value(t, status, query.Status.Error)
		e := query.take_error(&x.h)
		testing.expect_value(t, e.kind, query.Error_Kind.Pattern)
		query.destroy_error(&x.h, &e)
	}
	testing.expect_value(t, len(cache.entries), 1)
}

@(test)
the_cache_starts_over_when_trimmed_full :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	found: [2]int
	for i in 0 ..< 70 {
		query.regex_cache_trim(&cache)
		pattern := fmt.tprintf("x%d", i)
		re, status := query.regex_compile(&x.h, &cache, query.text_borrowed(pattern), .Oniguruma, {})
		testing.expect_value(t, status, query.Status.Ok)
		hit, s := query.regex_search(&x.h, &cache, re, fmt.tprintf("a%sb", pattern), 0, found[:])
		testing.expect(t, hit && s == .Ok)
		testing.expect_value(t, found, [2]int{1, 1 + len(pattern)})
	}
	testing.expect(t, len(cache.entries) < 64)
	query.regex_cache_destroy(&cache)
	testing.expect_value(t, x.h.used, 0)
}

@(test)
a_search_starts_at_any_byte_and_reads_bad_utf8_as_bytes :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	cache: query.Regex_Cache
	defer query.regex_cache_destroy(&cache)
	re, _ := query.regex_compile(&x.h, &cache, query.text_borrowed("b"), .Oniguruma, {})
	found: [2]int
	hit, s := query.regex_search(&x.h, &cache, re, "abab", 2, found[:])
	testing.expect(t, hit && s == .Ok)
	testing.expect_value(t, found, [2]int{3, 4})
	hit, s = query.regex_search(&x.h, &cache, re, "abab", 4, found[:])
	testing.expect(t, !hit && s == .Ok)
	hit, s = query.regex_search(&x.h, &cache, re, "a\xffb", 0, found[:])
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect(t, hit)
	testing.expect_value(t, found, [2]int{2, 3})
	hit, s = query.regex_search(&x.h, &cache, re, "abab", 0, nil)
	testing.expect(t, hit && s == .Ok)
}

@(test)
code_walk_converts_between_bytes_and_code_points_in_any_order :: proc(t: ^testing.T) {
	util.deadline(t)
	s := "aé€𝄞z"
	w: query.Code_Walk
	testing.expect_value(t, query.code_points_before(&w, s, 1), 1)
	testing.expect_value(t, query.code_points_before(&w, s, 6), 3)
	testing.expect_value(t, query.code_points_before(&w, s, 2), 2)
	testing.expect_value(t, query.code_points_before(&w, s, len(s)), 5)
	testing.expect_value(t, query.code_points_before(&w, s, 0), 0)
	testing.expect_value(t, query.code_point_start(&w, s, 3), 6)
	testing.expect_value(t, query.code_point_start(&w, s, 1), 1)
	testing.expect_value(t, query.code_point_start(&w, s, 4), 10)
	testing.expect_value(t, query.code_point_start(&w, s, 99), len(s))
}
