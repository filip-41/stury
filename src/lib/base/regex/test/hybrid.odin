package regex_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import regex "stury:lib/base/regex"
import testkit "stury:testkit/util"

// Exact captures, backtracking order, lazy semantics, and retry behavior across alternations and counted repeats.
@(test)
test_head_fail_captures_and_alternations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		pattern, text:  string,
		mode:           Mode,
		lo, hi, g1, g2: int,
	}
	cases := [?]Case {
		{`(foo|bar|baz)`, "xxxbazyyy", {ecma = true}, 3, 6, 3, 6},
		{`([0-9]+|[a-z]+)`, "!!abc123", {}, 2, 5, 2, 5},
		{`([0-9]+|[a-z]+)`, "!!987abc", {ecma = true}, 2, 5, 2, 5},
		{`([^"]+|"x")`, `"x"abc`, {}, 0, 3, 0, 3},
		{`(ab|cd)*\1`, "abab", {}, 0, 4, 0, 2},
		{`(a|b)(?:xy|zw)*\1`, "axyzwxya", {}, 0, 8, 0, 1},
		{`(a|b)(?:[0-9][a-z])*?\1`, "a1b2c3aa", {}, 0, 8, 0, 1},
		{`(?:[0-9]x){0,4}end`, "1x2xend", {ecma = true}, 0, 7, -1, -1},
		{`(?:foo|bar){1,3}?baz`, "foofoobaz", {}, 0, 9, -1, -1},
		{`(?<=a)(?:foo|bar)`, "bfoo afoo", {ecma = true}, 6, 9, -1, -1},
		{`(?:(?=a)b|a)`, "a", {ecma = true}, 0, 1, -1, -1},
		{`(?:é|😀|x)+`, "zz😀éx!", {}, 2, 9, -1, -1},
	}
	for c in cases {
		for linear in ([?]bool{true, false}) {
			got := search(c.pattern, c.text, linear = linear, flags = c.mode)
			testing.expectf(
				t,
				got.err == "" && got.lo == c.lo && got.hi == c.hi && got.g1 == c.g1 && got.g1_end == c.g2,
				"%q on %q linear=%v: got %v, want %d..%d g1=%d..%d",
				c.pattern,
				c.text,
				linear,
				got,
				c.lo,
				c.hi,
				c.g1,
				c.g2,
			)
		}
	}

	// `.Alt` head-fail capture group isolation: partial group 1 match before mismatch must not leak when falling back to group 2.
	for mode in ([?]Mode{{}, {ecma = true}}) {
		for txt in ([?]string{"123y", "123abcy", "abc123x", "abcy", "123x"}) {
			c_lin, c_plain: [6]int
			f_lin := search(`(?:([0-9]+)x|([a-z]+)y)`, txt, true, mode, caps_out = c_lin[:])
			f_plain := search(`(?:([0-9]+)x|([a-z]+)y)`, txt, false, mode, caps_out = c_plain[:])
			testing.expectf(
				t,
				f_lin.err == f_plain.err && c_lin == c_plain,
				"alt group isolation %q %v: lin=%v %v plain=%v %v",
				txt,
				mode,
				f_lin,
				c_lin,
				f_plain,
				c_plain,
			)
		}
	}
}

// Slim (2-8) and Fat (9-64) Teddy multi-literal prefilters handle alternations, prefixes, short/long texts,
// anchored patterns, invalid UTF-8 parity, and step budgets cleanly.
@(test)
test_teddy_multi_literal_prefilter :: proc(t: ^testing.T) {
	testkit.deadline(t)
	noise := strings.repeat("info ok debug trace ", 30, context.temp_allocator)

	for flags in ([?]Mode{{}, {ecma = true}}) {
		for whether in ([?]bool{true, false}) {
			for offset in ([?]int{0, 1, 7, 15, 16, 17, 18, 63, len(noise)}) {
				hay := strings.concatenate({noise[:min(offset, len(noise))], "FATAL: disk full", noise}, context.temp_allocator)
				expect_parity(t, `ERROR|WARN|FATAL`, hay, flags, whether)
			}
			miss := search(`ERROR|WARN|FATAL`, noise, linear = true, flags = flags, whether = whether)
			testing.expectf(t, miss.err == "" && miss.lo == -1, "slim teddy miss: %v", miss)
		}
	}

	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 20 {
		if i > 0 {
			strings.write_byte(&b, '|')
		}
		fmt.sbprintf(&b, "LIT_%02d_KEY", i)
	}
	fat_pat := strings.to_string(b)
	for idx in ([?]int{0, 8, 15, 16, 19}) {
		target := fmt.tprintf("LIT_%02d_KEY", idx)
		hay := strings.concatenate({noise, target, noise}, context.temp_allocator)
		r := search(fat_pat, hay, linear = true, flags = {ecma = true}, whether = true)
		testing.expectf(t, r.err == "" && r.lo == 0, "fat teddy hit %s: %v", target, r)
		r_spans := search(fat_pat, hay, linear = true, flags = {ecma = true}, whether = false)
		testing.expectf(t, r_spans.err == "" && r_spans.lo == len(noise) && r_spans.hi == len(noise) + len(target), "fat teddy spans %s: %v", target, r_spans)
	}
	near_miss := strings.repeat("LIT_99_KXX ", 40, context.temp_allocator)
	testing.expect_value(t, search(fat_pat, near_miss, flags = {ecma = true}, whether = true).lo, -1)

	testing.expect_value(t, search(`^(?:ERROR|WARN|FATAL)`, "WARN: ok", flags = {ecma = true}).lo, 0)
	testing.expect_value(t, search(`^(?:ERROR|WARN|FATAL)`, "xWARN: ok", flags = {ecma = true}).lo, -1)
	testing.expect_value(t, search(`(?i)(?:error|warn|fatal)`, strings.concatenate({noise, "WaRn"}, context.temp_allocator), flags = {}, whether = true).lo, 0)
	testing.expect_value(t, search(`ER|WARN|FATAL`, strings.concatenate({noise, "ER"}, context.temp_allocator)).lo, len(noise))

	long_miss := strings.repeat("a", 200_000, context.temp_allocator)
	res := search(`ERROR|WARN|FATAL`, long_miss, flags = {ecma = true}, whether = true, steps = 100)
	testing.expectf(t, res.kind == .Steps && res.spent >= 100, "teddy budget: %v", res)
}

// ReverseSuffix strategy matches exact leftmost/whether semantics, handles `$` anchors,
// overlapping literal occurrences, step budgets, invalid UTF-8, and O(n^2) bailout.
@(test)
test_reverse_suffix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pad := strings.repeat("abcdef0123456789 ", 40, context.temp_allocator)
	Case :: struct {
		pattern, text: string,
		mode:          Mode,
	}
	cases := [?]Case {
		{`.*\.log`, strings.concatenate({pad, "access.log"}, context.temp_allocator), {dotall = true}},
		{`.*\.log`, strings.concatenate({pad, "plain.txt"}, context.temp_allocator), {dotall = true}},
		{`[^\n]*\.log$`, strings.concatenate({pad, "a.log\n", pad, "b.log"}, context.temp_allocator), {}},
		{`[^\n]*\.log$`, strings.concatenate({pad, "a.log\n", pad, "b.txt"}, context.temp_allocator), {}},
		{`[a-z]+\.log`, strings.concatenate({pad, "123 .log app.log"}, context.temp_allocator), {}},
		{`(?:x.{7}|y.{1})aba`, "x123y4ababa", {}},
		{`(?:x.{7}|y.{1})aba`, "x123y4ababa", {ecma = true}},
		{`(?:x.{4}|y.{1})aba`, "x123y4ababa", {ecma = true}},
		{`[a-z]+X[a-z.]*\.log`, strings.repeat("aaa.log", 400, context.temp_allocator), {}},
		{`x.*\.log`, "\xE2x.log", {}},
	}
	for c in cases {
		for whether in ([?]bool{true, false}) {
			expect_parity(t, c.pattern, c.text, c.mode, whether)
		}
	}
	past_end := search(`.*\.log`, "a.log", true, {dotall = true}, false, start = 6)
	testing.expectf(t, past_end.err == "" && past_end.lo == -1, "start > len(s): %v", past_end)
	// C1 regression: rev_from > start with len(caps) == 4 and unknown dfa_start must not underflow m.seen.
	c1_lin := search(`([a-z]+)\.log`, "zzz\xFFaaa.log", true, {}, false, start = 1)
	c1_bt := search(`([a-z]+)\.log`, "zzz\xFFaaa.log", false, {}, false, start = 1)
	c1_lin.spent, c1_lin.automaton, c1_bt.spent = 0, false, 0
	testing.expectf(t, c1_lin == c1_bt, "rev_from > start caps=4: got %v want %v", c1_lin, c1_bt)

	tail_pad := strings.repeat("q", 40_000, context.temp_allocator)
	pat := `(?:x.{4}|y.{1})aba`
	hit_tail := strings.concatenate({"zzzy4aba", tail_pad, "9"}, context.temp_allocator)
	res := search(pat, hit_tail, true, {ecma = true}, false, steps = 50)
	testing.expectf(t, res.kind == .Steps && res.spent >= 50, "%q rem_k budget: %v", pat, res)
	res_miss := search(pat, tail_pad, true, {ecma = true}, false, steps = 50)
	testing.expectf(t, res_miss.kind == .Steps && res_miss.spent >= 50, "%q miss budget: %v", pat, res_miss)
	res_whether := search(`(?:x.{7}|y.{1})aba`, tail_pad, true, {ecma = true}, true, steps = 50)
	testing.expectf(t, res_whether.kind == .Steps && res_whether.spent >= 50, "whether budget: %v", res_whether)
}

// Negated character-class DFA parity in both `whether` and `first` (`spans`) paths (ASCII/UTF-8/invalid bytes).
@(test)
test_negated_class_dfa_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	body := strings.repeat("abcd1234", 500, context.temp_allocator)
	cases := [?]struct {
		pattern, text: string,
	}{
		{`"[^"]*"`, strings.concatenate({`prefix "`, body, `" suffix`}, context.temp_allocator)},
		{`"[^"]*"`, strings.concatenate({`prefix "`, body}, context.temp_allocator)},
		{`"[^"]*"`, strings.concatenate({`prefix "`, body, `é`, body, `"`}, context.temp_allocator)},
		{`"[^"]*"`, strings.concatenate({`prefix "`, body, "\xFF", body, `"`}, context.temp_allocator)},
		{`a[^\n]*\n`, strings.concatenate({"xxa", body, "\nyy"}, context.temp_allocator)},
		{`a[^xy]*[xy]`, strings.concatenate({"zza", body, "y"}, context.temp_allocator)},
	}
	for c in cases {
		for whether in ([?]bool{true, false}) {
			expect_parity(t, c.pattern, c.text, {ecma = true}, whether)
		}
	}
}

// `Tracking_Allocator` zero-leak check across Teddy and ReverseSuffix.
@(test)
test_hybrid_features_zero_leaks :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track_prog, track_scratch: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track_prog, context.allocator)
	defer mem.tracking_allocator_destroy(&track_prog)
	mem.tracking_allocator_init(&track_scratch, context.allocator)
	defer mem.tracking_allocator_destroy(&track_scratch)

	prog_alloc := mem.tracking_allocator(&track_prog)
	scratch_alloc := mem.tracking_allocator(&track_scratch)

	{
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, prog_alloc)
		defer mem.dynamic_arena_destroy(&arena)
		re_alloc := mem.dynamic_arena_allocator(&arena)

		scratch, serr := regex.scratch_make(scratch_alloc)
		testing.expect_value(t, serr, regex.Error{})
		defer regex.scratch_destroy(&scratch)

		patterns := [?]struct {
			pat, text: string,
		}{
			{`ERROR|WARN|FATAL`, "ok ok WARN: x"},
			{`.*\.log`, "path/app.log"},
			{`"[^"]*"`, `"hello world"`},
		}
		caps: [2]int
		for p in patterns {
			re, err := regex.compile(p.pat, .Ecma, {}, re_alloc, scratch_alloc, automaton = true, spans = true)
			testing.expect_value(t, err, regex.Error{})
			_, rerr1 := regex.search(&re, p.text, 0, nil, &scratch)
			testing.expect_value(t, rerr1, regex.Error{})
			_, rerr2 := regex.search(&re, p.text, 0, caps[:], &scratch)
			testing.expect_value(t, rerr2, regex.Error{})
		}
	}

	testing.expect_value(t, len(track_prog.allocation_map), 0)
	testing.expect_value(t, len(track_prog.bad_free_array), 0)
	testing.expect_value(t, len(track_scratch.allocation_map), 0)
	testing.expect_value(t, len(track_scratch.bad_free_array), 0)
}

@(test)
test_teddy_anchored_short_haystack_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for flags in ([?]Mode{{}, {ecma = true}}) {
		for whether in ([?]bool{true, false}) {
			for steps in ([?]u64{0, 64}) {
				for hay in ([?]string{"", "o", "o["}) {
					r := search(`^(?:o  |ll` + "\x02)", hay, linear = true, flags = flags, whether = whether, steps = steps)
					testing.expectf(t, r.err == "" && r.lo == -1, "pat=o  |ll hay=%q steps=%d: %v", hay, steps, r)
				}
				r2 := search(`^(?:ERROR|WARN|FATAL)`, "ER", linear = true, flags = flags, whether = whether, steps = steps)
				testing.expectf(t, r2.err == "" && r2.lo == -1, "anchored short ER steps=%d: %v", steps, r2)
			}
		}
	}
}
