package regex_tests

import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import regex "stury:lib/base/regex"
import testkit "stury:testkit/util"

@(test)
test_ecma_search_is_linear :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Without the visited set each of these resumes exponentially or quadratically many alternatives. With it, on four
	// times the text the search resumes under six times as many.
	Case :: struct {
		pattern, tail: string,
		flags:         Mode,
	}
	cases := [?]Case {
		{`(a*)*b`, "c", {ecma = true}},
		{`(a|a)*b`, "c", {ecma = true}},
		{`^(a+)+$`, "!", {ecma = true}},
		{`(a|aa)+$`, "!", {ecma = true}},
		{`a*a*a*a*a*b`, "", {ecma = true}},
		{`(?=(a|aa)*b)c`, "c", {ecma = true}}, // a look-ahead is tried at every start
		{`(?=a*b)c`, "c", {ecma = true}},
		{`(?!(a|aa)*c)b`, "b", {ecma = true}},
		{`^(a|a)*b`, "xb", {}}, // a jq program of choices in a loop
		{`(a|aa)+$`, "!", {}},
	}
	for c in cases {
		small := search(
			c.pattern,
			strings.concatenate({strings.repeat("a", 2_000, context.temp_allocator), c.tail}, context.temp_allocator),
			flags = c.flags,
		)
		large := search(
			c.pattern,
			strings.concatenate({strings.repeat("a", 8_000, context.temp_allocator), c.tail}, context.temp_allocator),
			flags = c.flags,
		)
		testing.expectf(t, small.err == "" && large.err == "", "%q: %s %s", c.pattern, small.err, large.err)
		testing.expectf(
			t,
			large.spent < 6 * max(small.spent, 100),
			"%q: %d resumed on 2000 letters, %d on 8000",
			c.pattern,
			small.spent,
			large.spent,
		)
	}
}

@(test)
test_ecma_search_is_capped_by_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.repeat("x", 1 << 20, context.temp_allocator)
	testing.expect_value(t, search(`(?:a|b){1000}`, text).err, "fail to memory allocation")
}

// With and without the visited set the search finds the same match and groups, on texts over `a`, `b` and `c` of up
// to ten letters.
@(test)
test_ecma_visited_set_keeps_the_matches :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 1)
	for _ in 0 ..< 8000 {
		b := strings.builder_make(context.temp_allocator)
		generate(&b, 2)
		text := random_abc()
		pattern := strings.to_string(b)
		with, without := search(pattern, text), search(pattern, text, linear = false)
		with.spent, with.automaton, without.spent = 0, false, 0
		testing.expectf(
			t,
			with == without,
			"%q on %q: %v with the set, %v without",
			pattern,
			text,
			with,
			without,
		)
	}
}

// A search from past the end of the text finds nothing, with the automaton and without it.
@(test)
test_ecma_search_from_past_the_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	allocator := growing(&arena)
	scratch := scratch_of(context.allocator)
	defer regex.scratch_destroy(&scratch)
	for pattern in ([?]string{`a*`, `$`, `(?=a)|`}) {
		re, err := compile(pattern, {ecma = true}, allocator, context.allocator)
		testing.expect(t, err == "")
		for start in ([?]int{3, 5}) {
			found, search_err := regex.search(&re, "ab", start, nil, &scratch)
			testing.expectf(
				t,
				!found && search_err == {},
				"%q from %d on \"ab\": %v %s",
				pattern,
				start,
				found,
				search_err.message,
			)
		}
	}
}

// A search takes the caller's steps as its limit, in place of the engine's own, and says which kind it ran out of.
@(test)
test_regex_search_stops_at_the_callers_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.concatenate({strings.repeat("a", 40, context.temp_allocator), "b"}, context.temp_allocator)
	// A back reference keeps the search off the visited set, so it backtracks exponentially.
	for flags in ([?]Mode{{ecma = true}, {}}) {
		engine := search(`^(a|a)*\1$`, text, flags = flags, steps = 0)
		testing.expectf(t, engine.kind == .Steps && engine.err == "retry-limit-in-match over", "engine: %v", engine)
		small := search(`^(a|a)*\1$`, text, flags = flags, steps = 1000)
		testing.expect_value(t, small.kind, regex.Error_Kind.Steps)
		testing.expectf(t, small.spent <= 1001, "%d steps spent of 1000", small.spent)
		short := search(`^(a|a)*\1$`, text[:12], flags = flags, steps = 100_000)
		testing.expect_value(t, short.kind, regex.Error_Kind.None)
	}
	// The budget counts the work of all starts together, where the engine's limit counts it at one start.
	letters := strings.repeat("a", 200, context.temp_allocator)
	many := search(`(a)\1(?:b|c)`, letters, flags = {}, steps = 150)
	testing.expectf(t, many.kind == .Steps && many.spent <= 151, "%v", many)
	whole := search(`(a)\1(?:b|c)`, letters, flags = {}, steps = 0)
	testing.expectf(t, whole.kind == .None && whole.spent > 150, "%v", whole)
	// A branch the linear search pops back to is a step, so a budget of one stops it on a pattern whose every start
	// falls back through its alternatives.
	alternatives := strings.repeat("abcd", 50, context.temp_allocator)
	for flags in ([?]Mode{{ecma = true}, {}}) {
		popped := search(`(a|ab)(c|bcd)(d*)z`, alternatives, flags = flags, steps = 1, spans = false)
		testing.expectf(t, popped.kind == .Steps && popped.spent <= 2, "%v", popped)
		undone := search(`(a|ab)(c|bcd)(d*)z`, alternatives, flags = flags, steps = 0, spans = false)
		testing.expect_value(t, undone.kind, regex.Error_Kind.None)
	}
	// The automaton's set words are steps too, so a counted search that the engine decides can run out.
	counted := strings.concatenate({strings.repeat("a", 3_000, context.temp_allocator), "cbx"}, context.temp_allocator)
	decided := search(`((a{1,100}){1,100}){1,100}b`, counted, flags = {ecma = true}, whether = true, steps = 0)
	testing.expect_value(t, decided.kind, regex.Error_Kind.None)
	refused := search(`((a{1,100}){1,100}){1,100}b`, counted, flags = {ecma = true}, whether = true, steps = 1000)
	testing.expect_value(t, refused.kind, regex.Error_Kind.Steps)
	testing.expect(t, refused.spent > 1000)
}

// `.Rep` and `.Linebreak` charge the caller's step budget even when the backtrack stack stays empty.
@(test)
test_empty_stack_rep_and_linebreak_respect_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	text := strings.repeat("b", 1000, context.temp_allocator)
	for pattern in ([?]string{`ba{0,2}c`, `b\Rc`}) {
		res := search(pattern, text, flags = {}, steps = 5, spans = false)
		testing.expect_value(t, res.kind, regex.Error_Kind.Steps)
		testing.expectf(t, res.spent <= 6, "%q spent %d of 5", pattern, res.spent)
	}
}

@(private = "file")
doubling_dag :: proc(head, open, sep, close, tail: string, levels: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, head)
	for i in 1 ..= levels {
		strings.write_string(&b, open)
		strings.write_int(&b, i)
		strings.write_string(&b, sep)
		strings.write_int(&b, i)
		strings.write_string(&b, close)
	}
	strings.write_string(&b, tail)
	return strings.to_string(b)
}

// Backref and subexpression-call DAGs in look-behind fixed-length analysis compile in linear time rather than O(2^n).
@(test)
test_fixed_length_dag_memoized :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. 30-level backref doubling DAG: `(a)(\1\1)(\2\2)...(\29\29)(?<=\30)` has fixed length 2^29.
	testing.expect_value(t, compile_message(doubling_dag("(a)", "(\\", "\\", ")", `(?<=\30)`, 29), {}), "")
	// 2. 32-level backref doubling DAG overflows i32 (2^31) and is rejected cleanly in linear time.
	testing.expect_value(t, compile_message(doubling_dag("(a)", "(\\", "\\", ")", `(?<=\32)`, 31), {}), "invalid pattern in look-behind")
	// 3. 40-level zero-length backref DAG (never overflows i32) compiles and matches cleanly.
	got := search(doubling_dag("()", "(\\", "\\", ")", `(?<=\41)x`, 40), "x", flags = {})
	testing.expectf(t, got.err == "" && got.lo == 0 && got.hi == 1, "got %v", got)
	// 4. 30-level call doubling DAG inside look-behind compiles in linear time.
	testing.expect_value(t, compile_message(doubling_dag("(a)", `(\g<`, `>\g<`, ">)", `(?<=\g<30>)`, 29), {}), "")
	// 5. Mutual backref cycle is not mis-cached across differing open-group sets.
	testing.expect_value(t, compile_message(`(?<g1>a|\2)(?<g2>\1)(?<=\2\1)`, {}), "invalid pattern in look-behind")
}

// Call DAGs in `check_calls` / `recursion_of` compile or reject in linear time rather than O(2^n).
@(test)
test_recursion_check_dag_memoized :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Non-recursive 30-level call doubling DAG: `(a)(\g<1>\g<1>)...(\g<30>\g<30>)\g<31>`.
	testing.expect_value(t, compile_message(doubling_dag("(a)", `(\g<`, `>\g<`, ">)", `\g<31>`, 30), {}), "")
	// 2. Terminating recursive 30-level call doubling DAG compiles cleanly in linear time.
	testing.expect_value(t, compile_message(doubling_dag(`(a\g<31>|b)`, `(\g<`, `>\g<`, ">)", `\g<31>`, 30), {}), "")
	// 3. Left-recursive 30-level call DAG is rejected as endless recursion in linear time.
	testing.expect_value(t, compile_message(doubling_dag(`(a?\g<31>|b)`, `(\g<`, `>\g<`, ">)", `\g<31>`, 30), {}), "never ending recursion")
	// 4. Mutual call cycle: evaluating g2 while g2 is open must not cache g1={} for a later direct call to g1.
	testing.expect_value(
		t,
		compile_message(`(?<g1>\g<g2>)(?<g2>\g<g1>\g<g0>)(?<g0>a(?:\g<g2>|b)\g<g1>)\g<g0>`, {}),
		"never ending recursion",
	)
}

// Chained counted literals cap `literal_prefix` across `.Cat`, and `skip_exact` charges work against `steps` in both
// DFA and matcher paths.
@(test)
test_literal_prefix_cap_and_skip_exact_steps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Chained counted literal repeats in `.Cat` must not blow up compile memory or time.
	{
		pat := strings.repeat("a{50000}", 32, context.temp_allocator)
		arena: mem.Dynamic_Arena
		alloc := growing(&arena)
		re, err := regex.compile(pat, .Oniguruma, {}, alloc, context.allocator)
		testing.expect_value(t, err, regex.Error{})
		scratch := scratch_of(context.allocator)
		defer regex.scratch_destroy(&scratch)
		hit, serr := regex.search(&re, "aaa", 0, nil, &scratch, 100)
		testing.expect(t, !hit && serr == {})
	}
	// 2. Adversarial near-miss prefix charged against `steps` on DFA (`whether=true`), spans (`whether=false`), and
	// backtracker (`skip_head` with backref).
	text := strings.repeat("a", 200_000, context.temp_allocator)
	for whether in ([?]bool{true, false}) {
		for flags in ([?]Mode{{ecma = true}, {}}) {
			res := search(`a{127}ba{128}`, text, flags = flags, whether = whether, steps = 100)
			testing.expectf(t, res.kind == .Steps && res.spent >= 100, "dfa/spans whether=%v flags=%v: %v", whether, flags, res)
		}
	}
	{
		// Backref keeps search off the DFA so it exercises `search.odin:skip_head` and windowed/map budgets.
		for pat in ([?]string{`a{127}ba{128}(c)\1`, `.{2,10}a{127}ba{128}(c)\1`, `.{2,10}[xy]`, `[xy](a)\1`}) {
			res := search(pat, text, flags = {}, whether = false, steps = 100)
			testing.expectf(t, res.kind == .Steps && res.spent >= 100, "budget %q: %v", pat, res)
		}
		// Fat Teddy colliding bucket-verification work must count against `steps`.
		tb := strings.builder_make(context.temp_allocator)
		for i in 0 ..< 16 {
			if i > 0 { strings.write_byte(&tb, '|') }
			strings.write_string(&tb, strings.repeat("b" if i == 15 else "a", 23, context.temp_allocator))
			strings.write_byte(&tb, byte('c' + i))
		}
		collide := strings.repeat("a", 1024, context.temp_allocator)
		tres := search(strings.to_string(tb), collide, flags = {ecma = true}, whether = true, steps = 20)
		testing.expectf(t, tres.kind == .Steps && tres.spent >= 20, "fat teddy verify budget: %v", tres)
	}
	// 3. Normal matching with a long exact prefix still finds the right span.
	hay := strings.concatenate(
		{strings.repeat("a", 500, context.temp_allocator), "b", strings.repeat("a", 128, context.temp_allocator)},
		context.temp_allocator,
	)
	got := search(`a{127}ba{128}`, hay, flags = {})
	testing.expectf(t, got.err == "" && got.lo == 500 - 127 && got.hi == len(hay), "got %v", got)
}
