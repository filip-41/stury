package regex_tests

import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import regex "stury:lib/base/regex"
import testkit "stury:testkit/util"

@(private = "file")
expect_parity :: proc(
	t: ^testing.T,
	pattern, text: string,
	mode: Mode,
	whether: bool,
	require_dfa := false,
	loc := #caller_location,
) {
	got := search(pattern, text, linear = true, flags = mode, whether = whether)
	plain := search(pattern, text, linear = false, flags = mode, whether = whether)
	if require_dfa {
		testing.expectf(t, got.automaton, "%q expected DFA/Lazy_DFA, got nil", pattern, loc = loc)
	}
	got.spent, got.automaton, plain.spent = 0, false, 0
	testing.expectf(
		t,
		got == plain,
		"%q on len=%d whether=%v: got %v want %v",
		pattern,
		len(text),
		whether,
		got,
		plain,
		loc = loc,
	)
}

@(private = "file")
search_at :: proc(
	pattern, text: string,
	start: int,
	mode: Mode,
	linear, whether: bool,
	steps: u64 = 0,
	caps_out: []int = nil,
) -> (
	f: Found,
) {
	f = {-1, -1, -1, -1, "", .None, 0, false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	re, err := compile(pattern, mode, mem.dynamic_arena_allocator(&arena), context.allocator, automaton = linear, spans = linear)
	if err != "" {
		f.err = strings.clone(err, context.temp_allocator)
		return
	}
	re.linear &&= linear
	f.automaton = re.dfa != nil
	scratch := scratch_of(context.allocator)
	defer regex.scratch_destroy(&scratch)
	local_caps: [6]int
	caps := caps_out if caps_out != nil else local_caps[:0 if whether else min(6, 2 * len(re.names))]
	found, search_err := regex.search(&re, text, start, caps, &scratch, steps)
	f.err = strings.clone(search_err.message, context.temp_allocator)
	f.kind = search_err.kind
	f.spent = int(scratch.spent)
	if found && len(caps) >= 2 {
		f.lo, f.hi = caps[0], caps[1]
		if len(caps) >= 4 {
			f.g1, f.g1_end = caps[2], caps[3]
		}
	}
	return
}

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
			f_lin := search_at(`(?:([0-9]+)x|([a-z]+)y)`, txt, 0, mode, true, false, caps_out = c_lin[:])
			f_plain := search_at(`(?:([0-9]+)x|([a-z]+)y)`, txt, 0, mode, false, false, caps_out = c_plain[:])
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

// `[R5 §4]` Slim (2-8) and Fat (9-64) Teddy multi-literal prefilters handle alternations, prefixes, short/long texts,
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
	err, spent := steps_of(`ERROR|WARN|FATAL`, long_miss, {ecma = true}, 100, whether = true)
	testing.expectf(t, err.kind == .Steps && spent >= 100, "teddy budget: err=%v spent=%d", err, spent)
}

// `[R10 §1]` ReverseSuffix and ReverseInner strategies match exact leftmost/whether semantics, handle `$` anchors,
// overlapping literal occurrences, step budgets, invalid UTF-8, and O(n^2) bailout.
@(test)
test_reverse_suffix_and_inner :: proc(t: ^testing.T) {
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
		{`.*CRITICAL.*`, strings.concatenate({pad, "CRITICAL failure"}, context.temp_allocator), {dotall = true}},
		{`.*CRITICAL.*`, pad, {dotall = true}},
		{`[a-z]+CRITICAL[0-9]+`, strings.concatenate({pad, "xCRITICALy okCRITICAL42"}, context.temp_allocator), {}},
		{`.*\bCRITICAL\b.*`, strings.concatenate({pad, "NONCRITICAL CRITICALIZED CRITICAL"}, context.temp_allocator), {}},
		{`a.*CRITICAL.*b`, strings.concatenate({"cCRITICALb ", pad, "a1CRITICAL2b"}, context.temp_allocator), {}},
		{`(?:x.{7}|y.{1})aba`, "x123y4ababa", {}},
		{`(?:x.{7}|y.{1})aba.*z`, "x123y4ababaz", {}},
		{`(?:x.{7}|y.{1})aba`, "x123y4ababa", {ecma = true}},
		{`(?:x.{7}|y.{1})aba.*z`, "x123y4ababaz", {ecma = true}},
		{`(?:x.{4}|y.{1})aba`, "x123y4ababa", {ecma = true}},
		{`(?:x.{4}|y.{1})aba[0-9]+`, "x123y4ababa9", {ecma = true}},
		{`[a-z]+X[a-z.]*\.log`, strings.repeat("aaa.log", 400, context.temp_allocator), {}},
		{`[a-z]+X.*CRITICAL.*Y`, strings.repeat("aaaCRITICALbbb", 400, context.temp_allocator), {}},
		{`x.*CRITICAL.*`, "\xE2xCRITICAL", {}},
		{`x.*\.log`, "\xE2x.log", {}},
	}
	for c in cases {
		for whether in ([?]bool{true, false}) {
			expect_parity(t, c.pattern, c.text, c.mode, whether)
		}
	}

	tail_pad := strings.repeat("q", 40_000, context.temp_allocator)
	for pat in ([?]string{`(?:x.{4}|y.{1})aba`, `(?:x.{4}|y.{1})aba[0-9]+`}) {
		hit_tail := strings.concatenate({"zzzy4aba", tail_pad, "9"}, context.temp_allocator)
		res := search_at(pat, hit_tail, 0, {ecma = true}, true, false, steps = 50)
		testing.expectf(t, res.kind == .Steps && res.spent >= 50, "%q rem_k budget: %v", pat, res)
		res_miss := search_at(pat, tail_pad, 0, {ecma = true}, true, false, steps = 50)
		testing.expectf(t, res_miss.kind == .Steps && res_miss.spent >= 50, "%q miss budget: %v", pat, res_miss)
	}
	res_whether := search_at(`(?:x.{7}|y.{1})aba`, tail_pad, 0, {ecma = true}, true, true, steps = 50)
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

// `[R10 §1]` Non-counting patterns exceeding the eager 1,024-state cap run via the bounded Lazy DFA in `whether`
// mode (handling `start > 0`, invalid UTF-8, trailing `\n` with `$`/`\Z`, and step budgets) and bail out cleanly on
// cache thrashing; ECMA counted-repeat patterns continue dispatching to the counting engine.
@(test)
test_lazy_dfa_and_thrash_bailout :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dots11 := "a...........b"
	dots12 := "a............b"
	dots13_thrash := "a[ab][ab][ab][ab][ab][ab][ab][ab][ab][ab][ab][ab][ab]c"
	patterns := [?]struct {
		pat:         string,
		require_dfa: bool,
	}{
		{dots11, true},
		{dots12, true},
		{`^[a-j]{1500}$`, false},
		{`(?:ab|cd){400}`, false},
	}
	texts := [?]string {
		strings.repeat("a", 1500, context.temp_allocator),
		strings.concatenate({strings.repeat("x", 100, context.temp_allocator), "a", strings.repeat("z", 11, context.temp_allocator), "b"}, context.temp_allocator),
		strings.concatenate({strings.repeat("x", 50, context.temp_allocator), "a", strings.repeat("z", 12, context.temp_allocator), "b"}, context.temp_allocator),
		strings.repeat("abcd", 300, context.temp_allocator),
		strings.repeat("x", 2000, context.temp_allocator),
	}
	for p in patterns {
		for txt in texts {
			expect_parity(t, p.pat, txt, {ecma = true}, true, require_dfa = p.require_dfa)
		}
	}

	edge_cases := [?]struct {
		pat, txt: string,
		start:    int,
		mode:     Mode,
	}{
		{"a...........b$", strings.concatenate({"zz", "a", strings.repeat("z", 11, context.temp_allocator), "b\n"}, context.temp_allocator), 2, {ecma = true}},
		{"a...........b\\Z", strings.concatenate({"zz", "a", strings.repeat("z", 11, context.temp_allocator), "b\n"}, context.temp_allocator), 2, {}},
		{dots11, strings.concatenate({"xxxxa", strings.repeat("z", 11, context.temp_allocator), "b"}, context.temp_allocator), 4, {ecma = true}},
		{dots11, strings.concatenate({"prefix ", "a\xFF", strings.repeat("z", 10, context.temp_allocator), "b"}, context.temp_allocator), 3, {}},
		{dots11, strings.concatenate({"prefix ", "a\xFF", strings.repeat("z", 10, context.temp_allocator), "b"}, context.temp_allocator), 3, {ecma = true}},
	}
	for ec in edge_cases {
		got := search_at(ec.pat, ec.txt, ec.start, ec.mode, true, true)
		plain := search_at(ec.pat, ec.txt, ec.start, ec.mode, false, true)
		testing.expectf(
			t,
			got.automaton && got.err == plain.err && (got.lo >= 0) == (plain.lo >= 0),
			"lazy edge %q start=%d %v: got=%v want=%v",
			ec.pat,
			ec.start,
			ec.mode,
			got,
			plain,
		)
	}

	// Step budget (`steps > 0`) on Lazy DFA with head skip (`a...........b` skipping long non-matching text).
	long_skip := strings.repeat("z", 100_000, context.temp_allocator)
	budget_res := search_at(dots11, long_skip, 0, {ecma = true}, true, true, steps = 50)
	testing.expectf(t, budget_res.kind == .Steps && budget_res.spent >= 50, "lazy budget: %v", budget_res)

	// Thrash bailout: 13-bit sliding window (8,192 DFA states > 2,048 Lazy cache).
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 42)
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 20_000 {
		strings.write_byte(&b, 'a' if rand.int_max(2) == 0 else 'b')
	}
	no_match := strings.to_string(b)
	with_match := strings.concatenate({no_match, "c"}, context.temp_allocator)
	for txt in ([?]string{no_match, with_match}) {
		expect_parity(t, dots13_thrash, txt, {ecma = true}, true, require_dfa = true)
	}
}

// `Tracking_Allocator` zero-leak check across Teddy, ReverseSuffix, ReverseInner, and Lazy DFA.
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
			{`.*CRITICAL.*`, "sys CRITICAL err"},
			{`"[^"]*"`, `"hello world"`},
			{`a[ab][ab][ab][ab][ab][ab][ab][ab][ab][ab][ab][ab][ab]c`, strings.repeat("ab", 5000, context.temp_allocator)},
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
