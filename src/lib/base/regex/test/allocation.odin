package regex_tests

import "core:mem"
import "core:strings"
import "core:testing"
import regex "stury:lib/base/regex"
import testkit "stury:testkit/util"

// A pattern, the syntax it is read under, and a text to search that makes the search grow its scratch.
Subject :: struct {
	pattern: string,
	mode:    Mode,
	text:    string,
}

subjects :: proc() -> [dynamic]Subject {
	rows := make([dynamic]Subject, context.temp_allocator)
	letters := strings.repeat("ab", 200, context.temp_allocator)
	append(&rows, Subject{`(a|b)*c\1`, {}, strings.concatenate({letters, "cb"}, context.temp_allocator)})
	append(
		&rows,
		Subject{
			`(?<x>[a-c]+)(?=d)(?:é|😀)?`,
			{ecma = true},
			strings.concatenate({letters, "d"}, context.temp_allocator),
		},
	)
	append(&rows, Subject{`^(?:a{1,9}){1,9}$`, {ecma = true}, strings.repeat("a", 60, context.temp_allocator)})
	append(
		&rows,
		Subject{
			`(?i)\p{L}+\d{2,3}(?:x|yy)*\X`,
			{fold = true},
			strings.concatenate({letters, "12x"}, context.temp_allocator),
		},
	)
	append(&rows, Subject{`^(a|a)*b`, {ecma = true}, strings.concatenate({letters[:100], "b"}, context.temp_allocator)})
	append(&rows, Subject{`(?<=a)b|(?<n>c)\k<n>*`, {}, letters})
	append(&rows, Subject{`(a+?)(b*+)(?!c)\w{2,50}?x`, {}, strings.concatenate({letters, "x"}, context.temp_allocator)})
	append(
		&rows,
		Subject{`(?:a|b)+?c(?=(d))(?<=b)`, {ecma = true}, strings.concatenate({letters, "cd"}, context.temp_allocator)},
	)
	append(&rows, Subject{`(a*)*(?>b|ab)+(?:c|\1)`, {}, strings.concatenate({letters, "bc"}, context.temp_allocator)})
	return rows
}

// Whichever allocation of a compile fails, it comes back as a memory error or as a program that answers as the one that
// no allocation failed for, and nothing crashes.
@(test)
test_compile_survives_a_failing_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for subject in subjects() {
		syntax, flags := split(subject.mode)
		for spans in ([?]bool{false, true}) {
			// The allocations of a compile that does not fail, which are those of the result and those of the scratch.
			counted := [2]testkit.Failing{{fail_at = -1}, {fail_at = -1}}
			arena, scratch_arena: mem.Dynamic_Arena
			ok_re, ok_err := regex.compile(
				subject.pattern,
				syntax,
				flags,
				failing_over(&counted[0], &arena),
				failing_over(&counted[1], &scratch_arena),
				spans = spans,
			)
			testing.expectf(t, ok_err == {}, "%q: %v", subject.pattern, ok_err)
			baseline := run_search(&ok_re, subject.text)
			Compile_Ctx :: struct {
				pattern, text: string,
				syntax:        regex.Syntax,
				flags:         regex.Flags,
				spans:         bool,
				baseline:      Answer,
			}
			sweep_fails(t, Compile_Ctx{subject.pattern, subject.text, syntax, flags, spans, baseline}, counted[0].count, counted[1].count, false, proc(t: ^testing.T, c: Compile_Ctx, fails: [2]testkit.Failing, side, at: int) {
				f := fails
				a, b: mem.Dynamic_Arena
				defer mem.dynamic_arena_destroy(&a)
				defer mem.dynamic_arena_destroy(&b)
				re, err := regex.compile(c.pattern, c.syntax, c.flags, failing_over(&f[0], &a), failing_over(&f[1], &b), spans = c.spans)
				if err.kind == .None {
					testing.expectf(t, run_search(&re, c.text) == c.baseline, "%q, allocation %d of %d failed, answers differ", c.pattern, at + 1, side)
				} else {
					testing.expectf(t, err.kind == .Memory, "%q, allocation %d of %d failed: %v", c.pattern, at + 1, side, err)
				}
			})
			mem.dynamic_arena_destroy(&arena)
			mem.dynamic_arena_destroy(&scratch_arena)
		}
	}
}

// An allocator that counts and fails through `f`, over a growing arena kept in `arena`, which the caller destroys.
failing_over :: proc(f: ^testkit.Failing, arena: ^mem.Dynamic_Arena) -> mem.Allocator {
	mem.dynamic_arena_init(arena)
	f.backing = mem.dynamic_arena_allocator(arena)
	return testkit.failing_allocator(f)
}

sweep_fails :: proc(
	t: ^testing.T,
	ctx: $C,
	n0, n1: int,
	sticky_only: bool,
	check: proc(t: ^testing.T, ctx: C, fails: [2]testkit.Failing, side, at: int),
) {
	counts := [2]int{n0, n1}
	for side in 0 ..< 2 {
		for sticky in ([?]bool{false, true}) {
			if sticky_only && !sticky { continue }
			for at in 0 ..< counts[side] {
				fails := [2]testkit.Failing{{fail_at = -1}, {fail_at = -1}}
				fails[side].fail_at, fails[side].sticky = at, sticky
				check(t, ctx, fails, side, at)
			}
		}
	}
}

Answer :: struct {
	found: bool,
	caps:  [8]int,
	err:   regex.Error,
}

run_search :: proc(re: ^regex.Regex, text: string) -> (answer: Answer) {
	scratch := scratch_of(context.allocator)
	defer regex.scratch_destroy(&scratch)
	n := min(len(answer.caps), 2 * len(regex.group_names(re)))
	answer.found, answer.err = regex.search(re, text, 0, answer.caps[:n], &scratch)
	return
}

// Whichever allocation of a search fails, it answers as it would not have or says it ran out of memory.
@(test)
test_search_survives_a_failing_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for subject in subjects() {
		syntax, flags := split(subject.mode)
		arena: mem.Dynamic_Arena
		allocator := growing(&arena)
		re, err := regex.compile(subject.pattern, syntax, flags, allocator, allocator)
		testing.expect_value(t, err, regex.Error{})
		baseline := run_search(&re, subject.text)
		counted := testkit.Failing{backing = allocator, fail_at = -1}
		counting, make_err := regex.scratch_make(testkit.failing_allocator(&counted))
		testing.expect_value(t, make_err, regex.Error{})
		for _ in 0 ..< 2 {
			answer: Answer
			n := min(len(answer.caps), 2 * len(regex.group_names(&re)))
			_, _ = regex.search(&re, subject.text, 0, answer.caps[:n], &counting)
		}
		regex.scratch_destroy(&counting)
		for caps in ([?]bool{true, false}) {
			for sticky in ([?]bool{false, true}) {
				for at in 0 ..< counted.count {
					fail := testkit.Failing{backing = allocator, fail_at = at, sticky = sticky}
					scratch, scratch_err := regex.scratch_make(testkit.failing_allocator(&fail))
					if scratch_err.kind != .None {
						testing.expect_value(t, scratch_err.kind, regex.Error_Kind.Memory)
						continue
					}
					answer: Answer
					n := min(len(answer.caps), 2 * len(regex.group_names(&re)))
					answer.found, answer.err = regex.search(
						&re,
						subject.text,
						0,
						answer.caps[:n if caps else 0],
						&scratch,
					)
					regex.scratch_destroy(&scratch)
					if answer.err.kind == .None {
						if caps {
							testing.expectf(
								t,
								answer == baseline,
								"%q, allocation %d failed, answers differ",
								subject.pattern,
								at + 1,
							)
						} else {
							testing.expectf(
								t,
								answer.found == baseline.found,
								"%q, allocation %d failed, answers differ",
								subject.pattern,
								at + 1,
							)
						}
					} else {
						testing.expectf(
							t,
							answer.err.kind == .Memory,
							"%q, allocation %d failed: %v",
							subject.pattern,
							at + 1,
							answer.err,
						)
					}
				}
			}
		}
		mem.dynamic_arena_destroy(&arena)
	}
}

// A pattern of many classes compiles in time that grows with their number, not with its square.
@(test)
test_many_classes_compile_in_linear_time :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	allocator := growing(&arena)
	pattern := strings.repeat("[ab]", 100_000, context.temp_allocator)
	re, message := compile(pattern, {ecma = true}, allocator, allocator)
	testing.expect_value(t, message, "")
	testing.expect_value(t, len(re.classes), 100_000)
}

// Every allocation comes from an allocator the caller passed: the ambient ones panic.
@(test)
test_regex_allocates_only_from_the_callers_allocators :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&arena)
	allocator := growing(&arena)
	scratch_arena: mem.Dynamic_Arena
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch_allocator := growing(&scratch_arena)
	context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
	scratch := scratch_of(allocator)
	defer regex.scratch_destroy(&scratch)
	state := u64(3)
	patterns := [?]struct {
		pattern: string,
		mode:    Mode,
	}{
		{`(a|b)*c\1`, {}},
		{`(?<x>[a-c]+)(?=d)`, {ecma = true}},
		{`(?:ab){3,40}\p{L}\X`, {}},
		{`^(?:a{1,9}){1,9}$`, {ecma = true}},
	}
	for c in patterns {
		syntax, flags := split(c.mode)
		testing.expect_value(t, regex.refusal(c.pattern, syntax, flags, allocator, scratch_allocator), regex.Error{})
		re, err := regex.compile(c.pattern, syntax, flags, allocator, scratch_allocator, spans = true)
		testing.expect_value(t, err, regex.Error{})
		caps := make([]int, 2 * len(regex.group_names(&re)), allocator)
		for text in ([?]string{"abacb", "abababababababababc", "dddd"}) {
			_, _ = regex.search(&re, text, 0, caps, &scratch)
			_, _ = regex.search(&re, text, 0, nil, &scratch)
		}
	}
	_, err := regex.sample(`[a-c]{2}x+`, &state, 3, 5, allocator, scratch_allocator)
	testing.expect_value(t, err, regex.Error{})
}

// Larger patterns (> 8 KiB spare), subroutines, `.Split_Head`, and `sample` survive failing and nil allocators cleanly.
@(test)
test_large_oom_and_sample_survive_failing_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Growing the translated I-Regexp buffer past an OOM must free the replaced block on non-arena scratch allocators.
	{
		dots := strings.repeat(".", 100, context.temp_allocator)
		for at in 0 ..< 6 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			fail := testkit.Failing{backing = mem.tracking_allocator(&track), fail_at = at, sticky = true}
			a: mem.Dynamic_Arena
			defer mem.dynamic_arena_destroy(&a)
			_, rerr := regex.compile(dots, .I_Regexp_Anchored, {}, growing(&a), failing_over(&fail, &a))
			testing.expectf(t, rerr.kind == .None || rerr.kind == .Memory, "iregexp resize OOM at=%d: %v", at, rerr)
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
		}
	}
	// Failing compile on > 8 KiB DFA, `.Split_Head`, `\Q...\E`, wide class, pipe run, quantifier run.
	patterns := [?]struct {
		pattern: string,
		mode:    Mode,
	}{
		{`(?:ab)*`, {}},
		{`(a|b)*a(a|b){9}`, {ecma = true}},
		{strings.concatenate({`\Q`, strings.repeat("a", 500, context.temp_allocator), `\E`}, context.temp_allocator), {}},
		{strings.concatenate({"[", strings.repeat("a", 2000, context.temp_allocator), "]*"}, context.temp_allocator), {}},
		{strings.repeat("|", 100, context.temp_allocator), {}},
		{strings.concatenate({"a", strings.repeat("*", 100, context.temp_allocator)}, context.temp_allocator), {}},
		{`(?i)[\x{0}-\x{ffff}]`, {}},
		{strings.concatenate({"(?i)", strings.repeat("\u00df", 60, context.temp_allocator)}, context.temp_allocator), {}},
		{strings.concatenate({"(?i)", strings.repeat("ss", 60, context.temp_allocator)}, context.temp_allocator), {}},
	}
	for p in patterns {
		syntax, flags := split(p.mode)
		Pat_Ctx :: struct {
			pattern: string,
			syntax:  regex.Syntax,
			flags:   regex.Flags,
		}
		sweep_fails(t, Pat_Ctx{p.pattern, syntax, flags}, 16, 16, true, proc(t: ^testing.T, c: Pat_Ctx, fails: [2]testkit.Failing, side, at: int) {
			f := fails
			a, b: mem.Dynamic_Arena
			defer mem.dynamic_arena_destroy(&a)
			defer mem.dynamic_arena_destroy(&b)
			_, err := regex.compile(c.pattern, c.syntax, c.flags, failing_over(&f[0], &a), failing_over(&f[1], &b))
			testing.expectf(t, err.kind == .None || err.kind == .Memory, "%q side=%d at=%d: %v", c.pattern[:min(len(c.pattern), 24)], side, at + 1, err)
		})
	}
	// Subroutine call search must survive OOM without trapping on missing `.Call_Frame`.
	{
		arena: mem.Dynamic_Arena
		defer mem.dynamic_arena_destroy(&arena)
		allocator := growing(&arena)
		re, err := regex.compile(`(?<a>x\g<a>|y)`, .Oniguruma, {}, allocator, allocator)
		testing.expect_value(t, err, regex.Error{})
		text := strings.concatenate({strings.repeat("x", 60, context.temp_allocator), "y"}, context.temp_allocator)
		for at in 0 ..< 12 {
			fail := testkit.Failing{backing = allocator, fail_at = at, sticky = true}
			scratch, serr := regex.scratch_make(testkit.failing_allocator(&fail))
			if serr.kind != .None {
				testing.expect_value(t, serr.kind, regex.Error_Kind.Memory)
				continue
			}
			caps: [4]int
			_, rerr := regex.search(&re, text, 0, caps[:], &scratch)
			regex.scratch_destroy(&scratch)
			testing.expectf(t, rerr.kind == .None || rerr.kind == .Memory, "call OOM at=%d: %v", at + 1, rerr)
		}
	}
	// `sample` under tracking + failing allocators (padded & unpadded) must never leak or crash.
	for least in ([?]int{0, 12}) {
		sweep_fails(t, least, 10, 10, true, proc(t: ^testing.T, least: int, fails: [2]testkit.Failing, _, _: int) {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			ta := mem.tracking_allocator(&track)
			f := [2]testkit.Failing{{backing = ta, fail_at = fails[0].fail_at, sticky = fails[0].sticky}, {backing = ta, fail_at = fails[1].fail_at, sticky = fails[1].sticky}}
			state := u64(19)
			drawn, serr := regex.sample(`^[a-z]{2,4}[0-9]+`, &state, 3, least, testkit.failing_allocator(&f[0]), testkit.failing_allocator(&f[1]))
			if serr.kind == .None {
				delete(drawn, testkit.failing_allocator(&f[0]))
			} else {
				testing.expect_value(t, serr.kind, regex.Error_Kind.Memory)
			}
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
		})
	}
}

// Passing a zero `mem.Allocator{}` (nil procedure) to `compile`, `refusal`, `sample`, or `scratch_make` returns
// `.Memory` cleanly without crashing.
@(test)
test_zero_allocator_returns_oom_without_crashing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	valid := growing(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	zero: mem.Allocator
	for syntax in ([?]regex.Syntax{.Oniguruma, .Ecma, .I_Regexp, .I_Regexp_Anchored}) {
		_, err := regex.compile(`[a-z]+`, syntax, {}, zero, zero)
		testing.expectf(t, err.kind == .Memory, "compile(%v, zero, zero): %v", syntax, err)
		_, err = regex.compile(`[a-z]+`, syntax, {}, zero, valid)
		testing.expectf(t, err.kind == .Memory, "compile(%v, zero, valid): %v", syntax, err)
		_, err = regex.compile(`[a-z]+`, syntax, {}, valid, zero)
		testing.expectf(t, err.kind == .Memory, "compile(%v, valid, zero): %v", syntax, err)
	}
	for syntax in ([?]regex.Syntax{.Oniguruma, .I_Regexp_Anchored}) {
		_, err := regex.compile(`[a-z]+(\p{Nd}{1,4})`, syntax, {}, mem.nil_allocator(), mem.nil_allocator())
		testing.expectf(t, err.kind == .Memory, "compile(%v, nil, nil): %v", syntax, err)
	}
	testing.expect_value(t, regex.refusal(`[a-z]+`, .Oniguruma, {}, zero, zero).kind, regex.Error_Kind.Memory)
	testing.expect_value(t, regex.refusal(`[a-z]+`, .Oniguruma, {}, valid, zero).kind, regex.Error_Kind.Memory)
	testing.expect_value(t, regex.refusal(`(`, .Oniguruma, {}, zero, valid).kind, regex.Error_Kind.Memory)
	testing.expect_value(t, regex.refusal(`(`, .Oniguruma, {}, mem.nil_allocator(), valid).kind, regex.Error_Kind.Memory)

	state := u64(11)
	for bad in ([?]mem.Allocator{zero, mem.nil_allocator()}) {
		_, serr := regex.sample(`[a-z]+`, &state, 2, 4, bad, bad)
		testing.expect_value(t, serr.kind, regex.Error_Kind.Memory)
		_, merr := regex.scratch_make(bad)
		testing.expect_value(t, merr.kind, regex.Error_Kind.Memory)
	}
	_, serr := regex.sample(`[a-z]+`, &state, 2, 4, valid, zero)
	testing.expect_value(t, serr.kind, regex.Error_Kind.Memory)
	_, serr = regex.sample(`[a-z]+`, &state, 2, 4, zero, valid)
	testing.expect_value(t, serr.kind, regex.Error_Kind.Memory)

	// Deeply nested look-arounds unwinding under OOM must never exhaust SPARE_BYTES into a nil-deref.
	nested_look := strings.concatenate(
		{strings.repeat("(?=", 80, context.temp_allocator), "a|b", strings.repeat(")", 80, context.temp_allocator)},
		context.temp_allocator,
	)
	for at in 0 ..< 24 {
		fail := testkit.Failing{fail_at = at, sticky = true}
		a: mem.Dynamic_Arena
		_, lerr := regex.compile(nested_look, .Oniguruma, {}, failing_over(&fail, &a), valid)
		mem.dynamic_arena_destroy(&a)
		testing.expectf(t, lerr.kind == .None || lerr.kind == .Memory, "nested_look OOM at=%d: %v", at, lerr)
	}
}

@(test)
test_inclusion_survives_a_failing_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Measure baseline allocations on a non-inclusion witness pair (`^a` vs `^ab`) and an inclusion pair (`^ab` vs `^a`).
	for tc in ([?]struct {
		a, b:      string,
		want_res:  regex.Inclusion,
		want_wit:  string,
		want_hasw: bool,
	}{
		{"^a", "^ab", .Not_Included, "a", true},
		{"^ab", "^a", .Included, "", false},
	}) {
		counted := [2]testkit.Failing{{fail_at = -1}, {fail_at = -1}}
		wa, sa: mem.Dynamic_Arena
		res0, wit0, has0 := regex.conjunction_included(
			{tc.a}, tc.b,
			failing_over(&counted[0], &wa),
			failing_over(&counted[1], &sa),
		)
		testing.expect_value(t, res0, tc.want_res)
		testing.expect_value(t, has0, tc.want_hasw)
		if tc.want_hasw {
			testing.expect_value(t, wit0, tc.want_wit)
		}
		mem.dynamic_arena_destroy(&wa)
		mem.dynamic_arena_destroy(&sa)

		Inc_Case :: struct {
			a, b:      string,
			want_res:  regex.Inclusion,
			want_wit:  string,
			want_hasw: bool,
		}
		sweep_fails(t, Inc_Case{tc.a, tc.b, tc.want_res, tc.want_wit, tc.want_hasw}, counted[0].count, counted[1].count, false, proc(t: ^testing.T, c: Inc_Case, fails: [2]testkit.Failing, _, _: int) {
			f := fails
			a, b: mem.Dynamic_Arena
			defer mem.dynamic_arena_destroy(&a)
			defer mem.dynamic_arena_destroy(&b)
			res, wit, has_w := regex.conjunction_included({c.a}, c.b, failing_over(&f[0], &a), failing_over(&f[1], &b))
			if res == .Included || res == .Not_Included {
				testing.expect_value(t, res, c.want_res)
				if res == .Not_Included && has_w {
					testing.expect_value(t, wit, c.want_wit)
				}
			}
		})
	}
	// Shortest-witness BFS order (no trailing-\n shortcut) and product-edge DoS cap.
	arena: mem.Dynamic_Arena
	alloc := growing(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	r1, w1, ok1 := regex.conjunction_included({"^(a\\n|b)$"}, "^$", alloc, alloc)
	testing.expect(t, r1 == .Not_Included && ok1 && w1 == "b")
	r2, w2, ok2 := regex.conjunction_included({"^a\\n$"}, "^a$", alloc, alloc)
	testing.expect(t, r2 == .Not_Included && ok2 && w2 == "a\n")
	bits: [11]string
	for b in 0 ..< 11 {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "^[")
		for x in 0 ..< 2048 {
			if x & (1 << uint(b)) != 0 { strings.write_rune(&sb, rune(0x0100 + x)) }
		}
		strings.write_string(&sb, "]$")
		bits[b] = strings.to_string(sb)
	}
	r3, _, _ := regex.conjunction_included(bits[:], "^$", alloc, alloc)
	testing.expect_value(t, r3, regex.Inclusion.Unknown)
}

@(test)
test_teddy_scratch_oom_no_false_negatives :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pattern := "alpha|beta|gamma|delta|epsilon|zeta|eta|theta|iota|kappa"
	haystack := "prefix kappa suffix"
	for at in 0 ..< 64 {
		out_arena: mem.Dynamic_Arena
		defer mem.dynamic_arena_destroy(&out_arena)
		arena: mem.Dynamic_Arena
		defer mem.dynamic_arena_destroy(&arena)
		f := testkit.Failing{fail_at = at}
		scratch := failing_over(&f, &arena)
		re, err := regex.compile(pattern, .Oniguruma, {}, growing(&out_arena), scratch)
		if err.kind != .None {
			testing.expect_value(t, err.kind, regex.Error_Kind.Memory)
			continue
		}
		ans := run_search(&re, haystack)
		testing.expectf(t, ans.err.kind == .None && ans.found, "at=%d: teddy OOM caused false negative found=%v err=%v", at, ans.found, ans.err)
	}
}
