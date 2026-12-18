package peg_tests

import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/base/peg"
import testkit "stury:testkit/util"

// Helper to compile a grammar expecting success.
compile_ok :: proc(t: ^testing.T, src: string) -> ^peg.Program {
	prog, err, ok := peg.compile(src, context.allocator)
	if !ok {
		defer peg.error_destroy(&err, context.allocator)
		testing.expectf(t, false, "expected compile success, got error at %d:%d: %s", err.line, err.col, err.message)
		return nil
	}
	return prog
}

// Helper to compile a grammar expecting failure containing `substr`.
expect_compile_err :: proc(t: ^testing.T, src: string, substr: string) {
	prog, err, ok := peg.compile(src, context.allocator)
	if ok {
		peg.destroy_program(prog)
		testing.expectf(t, false, "expected compile error containing %q, but succeeded", substr)
		return
	}
	defer peg.error_destroy(&err, context.allocator)
	testing.expectf(
		t,
		strings.contains(err.message, substr),
		"expected error containing %q, got %q (at %d:%d)",
		substr,
		err.message,
		err.line,
		err.col,
	)
}

// Renders `s.events` into a readable S-expression / JSON-like string for exact assertions.
format_events :: proc(p: ^peg.Program, input: string, events: []peg.Event, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	for ev, i in events {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		switch ev.kind {
		case .Open_Obj:
			strings.write_byte(&b, '{')
		case .Open_Arr:
			strings.write_byte(&b, '[')
		case .Close:
			strings.write_byte(&b, '}')
		case .Key:
			strings.write_string(&b, p.keys[ev.payload])
			strings.write_byte(&b, ':')
		case .Const:
			cv := p.consts[ev.payload]
			switch cv.kind {
			case .Null:
				strings.write_string(&b, "=null")
			case .Bool:
				strings.write_string(&b, "=true" if cv.bool_val else "=false")
			case .Int:
				strings.write_byte(&b, '=')
				strings.write_i64(&b, cv.int_val)
			case .Float:
				strings.write_string(&b, "=float")
			case .String:
				strings.write_string(&b, "='")
				strings.write_string(&b, cv.str_val)
				strings.write_byte(&b, '\'')
			}
		case .Scalar:
			text := input[ev.lo:ev.hi]
			switch ev.coerce {
			case .None:
				strings.write_byte(&b, '"')
				strings.write_string(&b, text)
				strings.write_byte(&b, '"')
			case .Str:
				strings.write_string(&b, "str(")
				strings.write_string(&b, text)
				strings.write_byte(&b, ')')
			case .Int:
				strings.write_string(&b, "int(")
				strings.write_string(&b, text)
				strings.write_byte(&b, ')')
			case .Float:
				strings.write_string(&b, "float(")
				strings.write_string(&b, text)
				strings.write_byte(&b, ')')
			case .Bool:
				strings.write_string(&b, "bool(")
				strings.write_string(&b, text)
				strings.write_byte(&b, ')')
			case .Null:
				strings.write_string(&b, "null(")
				strings.write_string(&b, text)
				strings.write_byte(&b, ')')
			}
		}
	}
	return strings.to_string(b)
}

@(test)
test_compile_errors_and_limits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_compile_err(t, "", "at least one non-%skip rule")
	expect_compile_err(t, "%skip := [ ]+", "at least one non-%skip rule")
	expect_compile_err(t, "%skip <- [ ]+\na <- 'x'", "%skip rule must use ':='")
	expect_compile_err(t, "a <- 'x'\na <- 'y'", "duplicate PEG rule 'a'")
	expect_compile_err(t, "%skip := ' '\n%skip := '\t'\na <- 'x'", "duplicate PEG rule '%skip'")
	expect_compile_err(t, "a <- missing_rule", "undefined PEG rule 'missing_rule'")
	expect_compile_err(t, "a := [0-9]+ :bogus", "unknown PEG coercion")
	expect_compile_err(t, "a := ~r/(unclosed/", "invalid PEG regex terminal")
	expect_compile_err(t, "a := ~r/abc/z", "unknown regex flag")
	expect_compile_err(t, "a := [z-a]", "invalid character class range")
	expect_compile_err(t, "a := []", "empty character class")
	expect_compile_err(t, "a <- 'x'{5,2}", "upper bound is less than lower bound")
	expect_compile_err(t, "a <- 'x'{2000}", "out of bounds")

	// Nesting > MAX_NESTING (64).
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "a <- ")
	for _ in 0 ..< 70 {
		strings.write_byte(&b, '(')
	}
	strings.write_string(&b, "'x'")
	for _ in 0 ..< 70 {
		strings.write_byte(&b, ')')
	}
	expect_compile_err(t, strings.to_string(b), "nesting depth exceeds limit")

	// Rules > MAX_RULES (512).
	rb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 515 {
		strings.write_string(&rb, "r")
		strings.write_int(&rb, i)
		strings.write_string(&rb, " <- 'a'\n")
	}
	expect_compile_err(t, strings.to_string(rb), "maximum rule limit")

	// Verify line:col reporting on multi-line error.
	_, err, ok := peg.compile("a <- 'x'\n  b <- nope", context.allocator)
	testing.expect(t, !ok)
	defer peg.error_destroy(&err, context.allocator)
	testing.expect_value(t, err.line, 2)
	testing.expect_value(t, err.col, 8)
}

@(test)
test_left_recursion_rejection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Direct left-recursion.
	expect_compile_err(t, `
		expr <- expr '+' num / num
		num  := [0-9]+
	`, "left-recursive PEG rule 'expr' (expr -> expr)")

	// Mutual left-recursion.
	expect_compile_err(t, `
		expr <- term '+' expr / term
		term <- expr '*' num / num
		num  := [0-9]+
	`, "left-recursive PEG rule 'expr' (expr -> term -> expr)")

	// Nullable prefix leading into left-recursion.
	expect_compile_err(t, `
		a <- 'x'? a / 'y'
	`, "left-recursive PEG rule 'a' (a -> a)")

	// Lookahead leading into left-recursion.
	expect_compile_err(t, `
		a <- !a 'x' / 'y'
	`, "left-recursive PEG rule 'a' (a -> a)")

	expect_compile_err(t, `
		a <- &b 'x'
		b <- a / 'y'
	`, "left-recursive PEG rule 'a' (a -> b -> a)")

	// Right-recursion is valid and must compile and match.
	p := compile_ok(t, "a <- 'x' a / 'y'")
	defer peg.destroy_program(p)
	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)
	res := peg.match_full(p, &s, "xxxxy", p.entry_rule, true)
	testing.expect_value(t, res.status, peg.Status.Ok)
	testing.expect_value(t, res.end_pos, 5)
}

@(test)
test_empty_loop_rejection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_compile_err(t, "a <- ('x'?)*", "repetition body can match empty string")
	expect_compile_err(t, "a <- ('x'*)+", "repetition body can match empty string")
	expect_compile_err(t, "a <- ('x'?){2,}", "repetition body can match empty string")
	expect_compile_err(t, "a <- (!'x')*", "repetition body can match empty string")
	expect_compile_err(t, "a <- (&'x')+", "repetition body can match empty string")
	expect_compile_err(t, "a <- (~r/a*/)*", "repetition body can match empty string")
	expect_compile_err(t, "a <- b*\nb <- 'x'?", "repetition body can match empty string")

	// Finite repetition of nullable expression is allowed.
	p := compile_ok(t, "a <- ('x'?){0,3}")
	defer peg.destroy_program(p)
	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)
	res := peg.match_full(p, &s, "xx", p.entry_rule, false)
	testing.expect_value(t, res.status, peg.Status.Ok)
}

@(test)
test_first_set_soundness :: proc(t: ^testing.T) {
	testkit.deadline(t)

	p := compile_ok(t, `
		root <- ('a' / 'b')? ('c' / [0-2] / [^a-zA-Z0-9\x00-\x20])
	`)
	defer peg.destroy_program(p)

	fs := p.rules[p.entry_rule].first
	testing.expect(t, !fs.nullable)
	testing.expect(t, peg.first_contains(fs, 'a'))
	testing.expect(t, peg.first_contains(fs, 'b'))
	testing.expect(t, peg.first_contains(fs, 'c'))
	testing.expect(t, peg.first_contains(fs, '0'))
	testing.expect(t, peg.first_contains(fs, '2'))
	testing.expect(t, !peg.first_contains(fs, '3'))
	testing.expect(t, !peg.first_contains(fs, 'z'))
	testing.expect(t, !peg.first_contains(fs, ' '))
	testing.expect(t, peg.first_contains(fs, '!'))

	// Soundness check: for every ASCII byte `b`, if `match_at` matches `string({b})`, `first_contains(fs, b)` must be true.
	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)
	for b in 0 ..< 128 {
		buf := [1]u8{u8(b)}
		res := peg.match_at(p, &s, string(buf[:]), 0, p.entry_rule, false)
		if res.status == .Ok && res.end_pos > 0 {
			testing.expectf(t, peg.first_contains(fs, u8(b)), "FIRST bitmap missed valid leading byte 0x%02x", b)
		}
	}
}

@(test)
test_coercions_and_backtracking :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Direct helper checks.
	testing.expect(t, peg.coerce_valid("0", .Int))
	testing.expect(t, peg.coerce_valid("-42", .Int))
	testing.expect(t, peg.coerce_valid("+17", .Int))
	testing.expect(t, !peg.coerce_valid("007", .Int))
	testing.expect(t, !peg.coerce_valid("1.5", .Int))
	testing.expect(t, !peg.coerce_valid("123abc", .Int))
	testing.expect(t, !peg.coerce_valid("", .Int))

	testing.expect(t, peg.coerce_valid("42", .Float))
	testing.expect(t, peg.coerce_valid("-12.5", .Float))
	testing.expect(t, peg.coerce_valid("+1e-3", .Float))
	testing.expect(t, !peg.coerce_valid("abc", .Float))
	testing.expect(t, !peg.coerce_valid("", .Float))

	for tc in ([]struct { s: string, v: bool, ok: bool }{
		{"true", true, true},
		{"TRUE", true, true},
		{"on", true, true},
		{"Yes", true, true},
		{"false", false, true},
		{"OFF", false, true},
		{"no", false, true},
		{"maybe", false, false},
		{"", false, false},
	}) {
		v, ok := peg.coerce_bool(tc.s)
		testing.expect_value(t, ok, tc.ok)
		if ok {
			testing.expect_value(t, v, tc.v)
		}
	}

	testing.expect(t, peg.coerce_valid("null", .Null))
	testing.expect(t, peg.coerce_valid("NIL", .Null))
	testing.expect(t, peg.coerce_valid("None", .Null))
	testing.expect(t, peg.coerce_valid("~", .Null))
	testing.expect(t, !peg.coerce_valid("0", .Null))
	testing.expect(t, peg.coerce_valid("anything", .Str))

	// Coercion failure MUST backtrack to the next alternative in BOTH emit=true and emit=false modes.
	p := compile_ok(t, `
		val  <- as_int / as_float / as_bool / as_null / bare
		as_int   := [^\s]+ :int
		as_float := [^\s]+ :float
		as_bool  := [^\s]+ :bool
		as_null  := [^\s]+ :null
		bare     := [^\s]+
	`)
	defer peg.destroy_program(p)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	cases := []struct {
		input: string,
		want:  string,
	}{
		{"42", "int(42)"},
		{"-3.5", "float(-3.5)"},
		{"ON", "bool(ON)"},
		{"nil", "null(nil)"},
		{"123abc", `"123abc"`},
	}
	for tc in cases {
		r_emit := peg.match_full(p, &s, tc.input, p.entry_rule, true)
		testing.expect_value(t, r_emit.status, peg.Status.Ok)
		got := format_events(p, tc.input, s.events[:], context.temp_allocator)
		testing.expect_value(t, got, tc.want)

		r_noemit := peg.match_full(p, &s, tc.input, p.entry_rule, false)
		testing.expect_value(t, r_noemit.status, peg.Status.Ok)
		testing.expect_value(t, r_noemit.end_pos, r_emit.end_pos)
	}
}

@(test)
test_bounded_memo_and_exponential_backtracking :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Recursive backtracking grammar: memoization makes `s` linear instead of O(2^n).
	p := compile_ok(t, `
		root <- s '!'
		s    <- 'a' s 'a' / 'a' s / 'b'
		leaf := [a-z]+
	`)
	defer peg.destroy_program(p)

	s_id, s_ok := peg.find_rule(p, "s")
	leaf_id, leaf_ok := peg.find_rule(p, "leaf")
	testing.expect(t, s_ok && leaf_ok)
	testing.expect(t, p.rules[s_id].memo)
	testing.expect(t, !p.rules[leaf_id].memo)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// Input `a^24 + "b!"` would take exponential time without memo when failing the first branch `a s a`.
	in_b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 24 {
		strings.write_byte(&in_b, 'a')
	}
	strings.write_string(&in_b, "b!")
	input := strings.to_string(in_b)

	res_memo := peg.match_full(p, &s, input, p.entry_rule, true, peg.Limits{max_steps = 200_000})
	testing.expect_value(t, res_memo.status, peg.Status.Ok)
	testing.expect_value(t, res_memo.end_pos, len(input))
	ev_memo := format_events(p, input, s.events[:], context.temp_allocator)

	// Tiny memo slab (forces frequent slab resets & evictions) must still produce identical results.
	res_tiny := peg.match_full(
		p,
		&s,
		input,
		p.entry_rule,
		true,
		peg.Limits{max_steps = 200_000, max_memo_bytes = 64 * 1024 + 32},
	)
	testing.expect_value(t, res_tiny.status, peg.Status.Ok)
	ev_tiny := format_events(p, input, s.events[:], context.temp_allocator)
	testing.expect_value(t, ev_tiny, ev_memo)

	// Exponential DAG choice (`r0 -> r1 'x' / r1 'y'`, depth 18):
	// Selective memoization solves it in linear steps; with memo disabled, hits `.Steps_Limit` cleanly.
	exp_b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 18 {
		strings.write_string(&exp_b, "r")
		strings.write_int(&exp_b, i)
		strings.write_string(&exp_b, " <- r")
		strings.write_int(&exp_b, i + 1)
		strings.write_string(&exp_b, " 'x' / r")
		strings.write_int(&exp_b, i + 1)
		strings.write_string(&exp_b, " 'y'\n")
	}
	strings.write_string(&exp_b, "r18 <- 'a'\n")
	p_exp := compile_ok(t, strings.to_string(exp_b))
	defer peg.destroy_program(p_exp)

	// With selective memoization enabled, fails in linear steps.
	res_exp_memo := peg.match_full(p_exp, &s, "az", p_exp.entry_rule, false, peg.Limits{max_steps = 5_000})
	testing.expect_value(t, res_exp_memo.status, peg.Status.No_Match)
	testing.expect(t, res_exp_memo.steps_used < 5_000)

	// With memo disabled (`max_memo_bytes = -1`), exponential blowup is caught by `max_steps`.
	res_exp_nomemo := peg.match_full(
		p_exp,
		&s,
		"az",
		p_exp.entry_rule,
		false,
		peg.Limits{max_steps = 5_000, max_memo_bytes = -1},
	)
	testing.expect_value(t, res_exp_nomemo.status, peg.Status.Steps_Limit)
	testing.expect(t, res_exp_nomemo.steps_used >= 5_000)
}

@(test)
test_deep_nesting_no_stack_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	p := compile_ok(t, `
		expr <- '(' expr ')' / 'x'
	`)
	defer peg.destroy_program(p)

	depth := 2500
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< depth {
		strings.write_byte(&b, '(')
	}
	strings.write_byte(&b, 'x')
	for _ in 0 ..< depth {
		strings.write_byte(&b, ')')
	}
	deep_input := strings.to_string(b)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	res := peg.match_full(p, &s, deep_input, p.entry_rule, true)
	testing.expect_value(t, res.status, peg.Status.Ok)
	testing.expect_value(t, res.end_pos, len(deep_input))

	// Explicit tight depth limit returns `.Depth_Limit`.
	res_lim := peg.match_full(p, &s, deep_input, p.entry_rule, false, peg.Limits{max_depth = 100})
	testing.expect_value(t, res_lim.status, peg.Status.Depth_Limit)
}

@(test)
test_regex_terminal_and_step_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Anchoring test: `~r/foo/i` MUST only match at current cursor, never scan ahead.
	p := compile_ok(t, `
		root <- { tag: ~r/foo\/bar/i, ' ', num: ~r/\d+/ }
	`)
	defer peg.destroy_program(p)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	r1 := peg.match_full(p, &s, "FoO/BaR 99", p.entry_rule, true)
	testing.expect_value(t, r1.status, peg.Status.Ok)
	testing.expect_value(t, format_events(p, "FoO/BaR 99", s.events[:], context.temp_allocator), `{ tag: "FoO/BaR" num: "99" }`)

	// Leading prefix must NOT be skipped by embedded regex.
	r2 := peg.match_at(p, &s, "xxFoO/BaR 99", 0, p.entry_rule, false)
	testing.expect_value(t, r2.status, peg.Status.No_Match)

	// Starting at offset 2 matches.
	r3 := peg.match_at(p, &s, "xxFoO/BaR 99", 2, p.entry_rule, false)
	testing.expect_value(t, r3.status, peg.Status.Ok)
	testing.expect_value(t, r3.end_pos, 12)

	// Embedded regex respects step budget on backtracking pattern (backref forces VM backtracking).
	p_bt := compile_ok(t, `root := ~r/(a+)+\1b/`)
	defer peg.destroy_program(p_bt)
	evil := strings.concatenate({strings.repeat("a", 28, context.temp_allocator), "c"}, context.temp_allocator)
	r_bt := peg.match_full(p_bt, &s, evil, p_bt.entry_rule, false, peg.Limits{max_steps = 500})
	testing.expect_value(t, r_bt.status, peg.Status.Steps_Limit)
	testing.expect(t, r_bt.steps_used > 0)
}

@(test)
test_zero_alloc_recognize_mode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	p := compile_ok(t, `
		%skip     := ([ \t\r\n] / '#' [^\n]*)+
		file      <- @[ stmt* ] !.
		stmt      <- block / directive
		block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
		directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
		ident     := [a-zA-Z_][a-zA-Z0-9_-]*
		arg       <- num / bool_kw / quoted / bare
		num       := [0-9]+ ![^\s;{}#"] :int
		bool_kw   := ('on' / 'off') ![^\s;{}#"] :bool
		quoted    := '"' <~r/(?:[^"\\]|\\.)*/> '"'
		bare      := [^\s;{}#"]+
	`)
	defer peg.destroy_program(p)

	sample := `
		# nginx config
		server {
			listen 80;
			gzip on;
			location /api {
				proxy_pass "http://backend:8080";
			}
		}
	`

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	talloc := mem.tracking_allocator(&track)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, talloc))
	defer peg.scratch_destroy(&s)

	// Warm up Scratch buffers once.
	warm := peg.match_full(p, &s, sample, p.entry_rule, false)
	testing.expect_value(t, warm.status, peg.Status.Ok)

	before := track.total_allocation_count
	for _ in 0 ..< 50 {
		res := peg.match_full(p, &s, sample, p.entry_rule, false)
		testing.expect_value(t, res.status, peg.Status.Ok)
	}
	testing.expect_value(t, track.total_allocation_count, before)
}

@(test)
test_real_world_nginx :: proc(t: ^testing.T) {
	testkit.deadline(t)

	p := compile_ok(t, `
		%skip     := ([ \t\r\n] / '#' [^\n]*)+
		file      <- @[ stmt* ] !.
		stmt      <- block / directive
		block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
		directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
		ident     := [a-zA-Z_][a-zA-Z0-9_-]*
		arg       <- num / bool_kw / quoted / bare
		num       := [0-9]+ ![^\s;{}#"] :int
		bool_kw   := ('on' / 'off') ![^\s;{}#"] :bool
		quoted    := '"' <~r/(?:[^"\\]|\\.)*/> '"'
		bare      := [^\s;{}#"]+
	`)
	defer peg.destroy_program(p)

	input := `# header
server {
	listen 80;
	gzip on;
	location /api {
		proxy_pass "http://backend";
	}
}
# footer
`
	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	res := peg.match_full(p, &s, input, p.entry_rule, true)
	testing.expect_value(t, res.status, peg.Status.Ok)
	testing.expect_value(t, res.end_pos, len(input))

	want := `[ { kind: ='block' name: "server" args: [ } body: [ ` +
		`{ kind: ='directive' name: "listen" args: [ int(80) } } ` +
		`{ kind: ='directive' name: "gzip" args: [ bool(on) } } ` +
		`{ kind: ='block' name: "location" args: [ "/api" } body: [ ` +
		`{ kind: ='directive' name: "proxy_pass" args: [ "http://backend" } } ` +
		`} } ` +
		`} } }`
	got := format_events(p, input, s.events[:], context.temp_allocator)
	testing.expect_value(t, got, want)
}

@(test)
test_real_world_sexp :: proc(t: ^testing.T) {
	testkit.deadline(t)

	p := compile_ok(t, `
		%skip := ([ \t\r\n] / ';' [^\n]*)+
		expr  <- list / num / str / bool / sym
		list  <- '(' @[ expr* ] ')'
		num   := '-'? [0-9]+ ('.' [0-9]+)? :float
		str   := '"' <~r/(?:[^"\\]|\\.)*/> '"'
		bool  := ('#t' / '#f')
		sym   := [^()\s";]+
	`)
	defer peg.destroy_program(p)

	input := `  ( + 10 ( * -3.5 4 ) "hi\"there" #t ) ; trailing comment`
	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	res := peg.match_full(p, &s, input, p.entry_rule, true)
	testing.expect_value(t, res.status, peg.Status.Ok)
	testing.expect_value(t, res.end_pos, len(input))

	got := format_events(p, input, s.events[:], context.temp_allocator)
	want := `[ "+" float(10) [ "*" float(-3.5) float(4) } "hi\"there" "#t" }`
	testing.expect_value(t, got, want)
}

@(test)
test_real_world_git_diff_and_log_entry :: proc(t: ^testing.T) {
	testkit.deadline(t)

	p_diff := compile_ok(t, `
		diff     <- @[ file_blk+ ] !.
		file_blk <- {
			_hdr*
			'--- ' old: line_val _nl
			'+++ ' new: line_val _nl
			hunks: @[ hunk+ ]
		}
		_hdr      := !('--- ') [^\n]* '\n'
		hunk      <- {
			'@@ -' old_start: uint (',' old_len: uint)?
			' +'   new_start: uint (',' new_len: uint)?
			' @@' [^\n]* _nl
			lines: @[ hunk_line* ]
		}
		hunk_line <- { op: <[+\- ]>, text: line_val _nl }
		uint      := [0-9]+ :int
		line_val  := [^\n]*
		_nl       := '\r'? '\n'
	`)
	defer peg.destroy_program(p_diff)

	diff_input := "diff --git a/foo.txt b/foo.txt\n" +
		"index 123..456 100644\n" +
		"--- a/foo.txt\n" +
		"+++ b/foo.txt\n" +
		"@@ -1,2 +1 @@\n" +
		"-old\n" +
		"+new\n" +
		" keep\n"

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	res := peg.match_full(p_diff, &s, diff_input, p_diff.entry_rule, true)
	testing.expect_value(t, res.status, peg.Status.Ok)
	want_diff := `[ { old: "a/foo.txt" new: "b/foo.txt" hunks: [ ` +
		`{ old_start: int(1) old_len: int(2) new_start: int(1) lines: [ ` +
		`{ op: "-" text: "old" } { op: "+" text: "new" } { op: " " text: "keep" } ` +
		`} } } } }`
	testing.expect_value(t, format_events(p_diff, diff_input, s.events[:], context.temp_allocator), want_diff)

	// Embedded JSON log entry with optional recursive `json_obj`.
	p_log := compile_ok(t, `
		entry    <- { ts: ~r/\d{4}-\d{2}-\d{2}T\S+/, ' ', level: [A-Z]+, ' ', msg: <[^\n{]+>, payload: json_obj? }
		json_obj := '{' ([^{}] / json_obj)* '}'
	`)
	defer peg.destroy_program(p_log)

	line1 := `2026-01-02T03:04:05Z INFO request ok {"id":1,"meta":{"ok":true}}`
	r1 := peg.match_full(p_log, &s, line1, p_log.entry_rule, true)
	testing.expect_value(t, r1.status, peg.Status.Ok)
	testing.expect_value(
		t,
		format_events(p_log, line1, s.events[:], context.temp_allocator),
		`{ ts: "2026-01-02T03:04:05Z" level: "INFO" msg: "request ok " payload: "{"id":1,"meta":{"ok":true}}" }`,
	)

	// Without optional payload: `payload` key must be omitted.
	line2 := `2026-01-02T03:04:05Z WARN plain message`
	r2 := peg.match_full(p_log, &s, line2, p_log.entry_rule, true)
	testing.expect_value(t, r2.status, peg.Status.Ok)
	testing.expect_value(
		t,
		format_events(p_log, line2, s.events[:], context.temp_allocator),
		`{ ts: "2026-01-02T03:04:05Z" level: "WARN" msg: "plain message" }`,
	)
}

@(test)
test_entry_captures_and_runtime_limits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Entry captures extraction with required, optional, and choice branches.
	p := compile_ok(t, `
		entry <- { kind = 'a', x: [a-z]+, opt: [0-9]+? } / { kind = 'b', x: [0-9]+, extra: [a-z]+ }
	`)
	defer peg.destroy_program(p)

	caps := peg.entry_captures(p)
	testing.expect_value(t, len(caps), 4)
	if len(caps) == 4 {
		testing.expect_value(t, caps[0].name, "kind")
		testing.expect_value(t, caps[1].name, "x")
		testing.expect_value(t, caps[2].name, "opt")
		testing.expect_value(t, caps[3].name, "extra")
	}

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// Invalid rule ID.
	r_inv := peg.match_at(p, &s, "abc", 0, 99, false)
	testing.expect_value(t, r_inv.status, peg.Status.Invalid_Rule)

	// Events limit.
	r_ev := peg.match_full(p, &s, "abc123", p.entry_rule, true, peg.Limits{max_events = 2})
	testing.expect_value(t, r_ev.status, peg.Status.Events_Limit)

	// Atomic cancellation flag.
	cancel_flag: u32 = 1
	r_can := peg.match_full(p, &s, "abc123", p.entry_rule, false, peg.Limits{cancel = &cancel_flag})
	testing.expect_value(t, r_can.status, peg.Status.Cancelled)

	// Furthest failure tracking + UTF-8 char classes + counted repeats `{m,n}`.
	p_utf8 := compile_ok(t, `
		root <- [α-ω]{2,3} '-' .
	`)
	defer peg.destroy_program(p_utf8)

	ok_u := peg.match_full(p_utf8, &s, "αβγ-😀", p_utf8.entry_rule, true)
	testing.expect_value(t, ok_u.status, peg.Status.Ok)

	bad_u := peg.match_full(p_utf8, &s, "αβ!", p_utf8.entry_rule, false)
	testing.expect_value(t, bad_u.status, peg.Status.No_Match)
	testing.expect_value(t, bad_u.furthest_pos, 4) // byte offset of '!' after 2x2-byte Greek letters

	// Exercise `scratch_trim`.
	peg.scratch_trim(&s)
	ok_after_trim := peg.match_full(p_utf8, &s, "αβ-z", p_utf8.entry_rule, true)
	testing.expect_value(t, ok_after_trim.status, peg.Status.Ok)
}

@(test)
test_escapes_lookahead_atomic_and_nullable_skip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// String escapes (`''`, `\n`, `\xHH`, `\uXXXX`, `\u{H+}`), lookahead event suppression,
	// atomic `<...>` suppressing inner rule emits and `%skip`, and nullable `%skip`.
	p := compile_ok(t, `
		%skip := [ \t]*
		root  <- { q: 'it''s', esc: "\x41\u0042\u{1F600}", la: (&word word), atom: <word '-' word>, rep: [a-z]{2,} }
		word  := [a-z]+
	`)
	if p == nil {
		return
	}
	defer peg.destroy_program(p)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	input := "  it's  AB😀  foo  bar-baz  xyz  "
	res := peg.match_full(p, &s, input, p.entry_rule, true)
	testing.expect_value(t, res.status, peg.Status.Ok)
	testing.expect_value(
		t,
		format_events(p, input, s.events[:], context.temp_allocator),
		`{ q: "it's" esc: "AB😀" la: "foo" atom: "bar-baz" rep: "xyz" }`,
	)

	// Atomic `<...>` disables `%skip` inside: spaces around '-' must NOT match `<word '-' word>`.
	bad_atom := "it's AB😀 foo bar - baz xyz"
	res_bad := peg.match_full(p, &s, bad_atom, p.entry_rule, false)
	testing.expect_value(t, res_bad.status, peg.Status.No_Match)

	// Constant fields of all Const_Kind variants (string, int, float, bool, null).
	p_const := compile_ok(t, `
		root <- { s = 'hi', i = -7, f = 1.5, bt = true, bf = false, n = null, v: [a-z]+ }
	`)
	defer peg.destroy_program(p_const)
	rc := peg.match_full(p_const, &s, "ok", p_const.entry_rule, true)
	testing.expect_value(t, rc.status, peg.Status.Ok)
	testing.expect_value(
		t,
		format_events(p_const, "ok", s.events[:], context.temp_allocator),
		`{ s: ='hi' i: =-7 f: =float bt: =true bf: =false n: =null v: "ok" }`,
	)
}

@(test)
test_p0_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// P0 #1: `compute_first` must include `%skip` after nullable prefixes in `.Seq` and `.Repeat`.
	{
		p := compile_ok(t, "%skip := ' '\nstart <- a / ' '\na <- !'z' 'y'")
		defer peg.destroy_program(p)
		a_id, a_ok := peg.find_rule(p, "a")
		testing.expect(t, a_ok)
		testing.expect(t, peg.first_contains(p.rules[a_id].first, ' '))
		testing.expect(t, peg.first_contains(p.rules[a_id].first, 'y'))

		r := peg.match_at(p, &s, " y", 0, p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, r.end_pos, 2)
		testing.expect_value(t, format_events(p, " y", s.events[:], context.temp_allocator), `" y"`)
	}
	{
		p := compile_ok(t, "%skip := ' '\nstart <- a / ' '\na <- ('x'?){2} 'y'")
		defer peg.destroy_program(p)
		r := peg.match_at(p, &s, " y", 0, p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, r.end_pos, 2)
	}

	// P0 #2: `~r/.../` with zero-width assertions / lookarounds must be treated as nullable at compile time.
	expect_compile_err(t, `a <- (~r/\b/)*`, "repetition body can match empty string")
	expect_compile_err(t, `a <- ~r/(?=a)/ a`, "left-recursive PEG rule 'a'")
	expect_compile_err(t, `a <- (~r/(?!\z)/)*`, "repetition body can match empty string")

	// P0 #3: Nested finite `.Repeat` of zero-instruction bodies must compile in <5ms without hanging.
	for gram in ([]string{
		`a <- ''{1024}{1024}{1024}{1024}`,
		`a <- 'x'{0}{1024}{1024}{1024}{1024}`,
		`a <- ''{0,1024}{0,1024}{0,1024}{0,1024}`,
	}) {
		t0 := time.tick_now()
		p := compile_ok(t, gram)
		elapsed := time.tick_since(t0)
		testing.expectf(t, elapsed < 50 * time.Millisecond, "nested zero-inst repeat took %v", elapsed)
		if p != nil {
			defer peg.destroy_program(p)
			r := peg.match_full(p, &s, "", p.entry_rule, false)
			testing.expect_value(t, r.status, peg.Status.Ok)
		}
	}

	// P0 #4: `collect_leading_calls` must include `%skip` in `.Repeat` of nullable body.
	expect_compile_err(t, "%skip := a\na <- ('x'?){2}", "left-recursive PEG rule")

	// P0 #5: `,` after multi-term `:coerce` inside `{ ... }` must continue collecting object terms.
	{
		p := compile_ok(t, `a <- { 'p' [0-9]+ :int, y: [a-z]+ }`)
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "p42abc", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "p42abc", s.events[:], context.temp_allocator), `{ int(42) y: "abc" }`)

		r_bad := peg.match_full(p, &s, "p007abc", p.entry_rule, false)
		testing.expect_value(t, r_bad.status, peg.Status.No_Match)
	}

	// P0 #6: `Span_Class` UTF-8/negated branch must honor `max_steps` and `cancel`.
	{
		p := compile_ok(t, `a <- [^\n]+`)
		defer peg.destroy_program(p)
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, 'a')
		for _ in 0 ..< 5000 {
			strings.write_string(&b, "😀")
		}
		emoji_in := strings.to_string(b)

		r_steps := peg.match_full(p, &s, emoji_in, p.entry_rule, false, peg.Limits{max_steps = 50})
		testing.expect_value(t, r_steps.status, peg.Status.Steps_Limit)

		cancel_flag: u32 = 1
		r_can := peg.match_full(p, &s, emoji_in, p.entry_rule, false, peg.Limits{cancel = &cancel_flag})
		testing.expect_value(t, r_can.status, peg.Status.Cancelled)

		r_ok := peg.match_full(p, &s, emoji_in, p.entry_rule, false)
		testing.expect_value(t, r_ok.status, peg.Status.Ok)
		testing.expect_value(t, r_ok.end_pos, len(emoji_in))
	}

	// P0 #7: Compile-time OOM sweep — failing at EVERY allocation must return clean OOM with zero leaks/panics.
	{
		rich := `
			%skip := [ \t]+
			entry <- { k = 'v', x: [α-ω]+, n: num? :int, r: ~r/\d+/, rec: rec_r? }
			num   := [0-9]+ :int / 'NaN'
			rec_r <- '(' rec_r ')' / 'x'
		`
		for fail_at := 0; fail_at < 512; fail_at += 1 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			fail := testkit.Failing{backing = mem.tracking_allocator(&track), fail_at = fail_at, sticky = true}
			prog, err, ok := peg.compile(rich, testkit.failing_allocator(&fail))
			if ok {
				peg.destroy_program(prog)
				testing.expect_value(t, len(track.allocation_map), 0)
				mem.tracking_allocator_destroy(&track)
				break
			}
			peg.error_destroy(&err, testkit.failing_allocator(&fail))
			testing.expect_value(t, prog, nil)
			testing.expect_value(t, len(track.allocation_map), 0)
			mem.tracking_allocator_destroy(&track)
		}
	}
}

@(test)
test_p1_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// P1 #8: Step budget off-by-one — `max_steps = 1` must execute 1 instruction, not 0.
	{
		p_empty := compile_ok(t, `_a <- ''`)
		defer peg.destroy_program(p_empty)
		r1 := peg.match_full(p_empty, &s, "", p_empty.entry_rule, false, peg.Limits{max_steps = 1})
		testing.expect_value(t, r1.status, peg.Status.Ok)
		testing.expect_value(t, r1.steps_used, u64(1))

		p_char := compile_ok(t, `_a <- 'x'`)
		defer peg.destroy_program(p_char)
		r_lim := peg.match_full(p_char, &s, "x", p_char.entry_rule, false, peg.Limits{max_steps = 1})
		testing.expect_value(t, r_lim.status, peg.Status.Steps_Limit)
		testing.expect_value(t, r_lim.steps_used, u64(1))
		r_ok := peg.match_full(p_char, &s, "x", p_char.entry_rule, false, peg.Limits{max_steps = 2})
		testing.expect_value(t, r_ok.status, peg.Status.Ok)
		testing.expect_value(t, r_ok.steps_used, u64(2))
	}

	// P1 #10: `~r/.../` lexer handles POSIX classes inside `[...]`.
	{
		p := compile_ok(t, `a := ~r/[[:alpha:]/]+/`)
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "foo/bar", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "foo/bar", s.events[:], context.temp_allocator), `"foo/bar"`)
	}

	// P1 #11: `~r/.../` anchoring via `\G` preserves `\b`, `\A`, and lookbehind context before `pos`.
	{
		p_wb := compile_ok(t, `a := ~r/\bfoo/`)
		defer peg.destroy_program(p_wb)
		testing.expect_value(t, peg.match_at(p_wb, &s, "barfoo", 3, p_wb.entry_rule, false).status, peg.Status.No_Match)
		r_ok := peg.match_at(p_wb, &s, "bar foo", 4, p_wb.entry_rule, false)
		testing.expect_value(t, r_ok.status, peg.Status.Ok)
		testing.expect_value(t, r_ok.end_pos, 7)

		p_lb := compile_ok(t, `a <- 'ab' ~r/(?<=b)c/`)
		defer peg.destroy_program(p_lb)
		testing.expect_value(t, peg.match_full(p_lb, &s, "abc", p_lb.entry_rule, false).status, peg.Status.Ok)

		p_lb_fail := compile_ok(t, `a <- 'ax' ~r/(?<=b)c/`)
		defer peg.destroy_program(p_lb_fail)
		testing.expect_value(t, peg.match_full(p_lb_fail, &s, "axc", p_lb_fail.entry_rule, false).status, peg.Status.No_Match)

		p_bol := compile_ok(t, `a <- 'x' ~r/\Ay/`)
		defer peg.destroy_program(p_bol)
		testing.expect_value(t, peg.match_full(p_bol, &s, "xy", p_bol.entry_rule, false).status, peg.Status.No_Match)
	}

	// P1 #12: Single-quoted string literals reject malformed/truncated escapes cleanly.
	expect_compile_err(t, `a <- '\x1'`, `invalid \xHH escape`)
	expect_compile_err(t, `a <- '\u12'`, `invalid \uXXXX escape`)
	expect_compile_err(t, `a <- '\q'`, "invalid escape sequence")

	// P1 #13a: Optional coerced field `k: num? :int` omits key when absent instead of failing `:int` on `""`.
	{
		p := compile_ok(t, `a <- { x: [a-z]+, k: [0-9]+? :int }`)
		defer peg.destroy_program(p)
		caps := peg.entry_captures(p)
		testing.expect_value(t, len(caps), 2)
		if len(caps) == 2 {
			testing.expect_value(t, caps[1].name, "k")
		}

		r_present := peg.match_full(p, &s, "abc42", p.entry_rule, true)
		testing.expect_value(t, r_present.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "abc42", s.events[:], context.temp_allocator), `{ x: "abc" k: int(42) }`)

		r_absent := peg.match_full(p, &s, "abc", p.entry_rule, true)
		testing.expect_value(t, r_absent.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "abc", s.events[:], context.temp_allocator), `{ x: "abc" }`)
	}

	// P1 #13b: `extract_entry_captures` ignores nested `.Obj` children and `{0}` repeats.
	{
		p := compile_ok(t, `entry <- { a: [a-z]+, { nested: [0-9]+ }, (skipped: [a-z]+){0} }`)
		defer peg.destroy_program(p)
		caps := peg.entry_captures(p)
		testing.expect_value(t, len(caps), 1)
		if len(caps) == 1 {
			testing.expect_value(t, caps[0].name, "a")
		}
	}

	// P1 #13c: Mixed-choice lexical rule emits non-coerced branches as string scalars.
	{
		p := compile_ok(t, `num := [0-9]+ :int / 'NaN'`)
		defer peg.destroy_program(p)

		r_int := peg.match_full(p, &s, "42", p.entry_rule, true)
		testing.expect_value(t, r_int.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "42", s.events[:], context.temp_allocator), `int(42)`)

		r_nan := peg.match_full(p, &s, "NaN", p.entry_rule, true)
		testing.expect_value(t, r_nan.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "NaN", s.events[:], context.temp_allocator), `"NaN"`)
	}

	// P1 #14: `match_full` clears `s.events` if trailing `%skip` fails (e.g. step limit).
	{
		p := compile_ok(t, "%skip := ' '\na <- { x: <[a-z]+> }")
		defer peg.destroy_program(p)
		spaces := strings.concatenate({"abc", strings.repeat(" ", 200, context.temp_allocator)}, context.temp_allocator)
		r := peg.match_full(p, &s, spaces, p.entry_rule, true, peg.Limits{max_steps = 40})
		testing.expect_value(t, r.status, peg.Status.Steps_Limit)
		testing.expect_value(t, len(s.events), 0)
	}
}

@(test)
test_round2_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// P0-1: Regex wrapping syntax injection & valid-regex edge cases.
	expect_compile_err(t, `a := ~r/a)|(b/`, "invalid PEG regex terminal")
	expect_compile_err(t, `a := ~r/a)(b/`, "invalid PEG regex terminal")
	{
		p := compile_ok(t, `a := ~r/(?x)a # comment/`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "a", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_at(p, &s, "xa", 0, p.entry_rule, false).status, peg.Status.No_Match)
	}
	{
		p := compile_ok(t, `a := ~r/(?x)a(?-x)b/`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "ab", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p, &s, "ab\n", p.entry_rule, false).status, peg.Status.No_Match)
	}
	{
		p := compile_ok(t, `a := ~r/(?-x)a/x`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "a", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p, &s, "a\n", p.entry_rule, false).status, peg.Status.No_Match)
	}
	{
		p := compile_ok(t, `a := ~r/\Qabc/`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "abc", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_at(p, &s, "xabc", 0, p.entry_rule, false).status, peg.Status.No_Match)
	}
	{
		p := compile_ok(t, `a := ~r/\Q(a|b/`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "(a|b", p.entry_rule, false).status, peg.Status.Ok)
	}
	{
		p := compile_ok(t, `a := ~r/a(?0)?b/`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "aabb", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p, &s, "aaabbb", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_at(p, &s, "xaabb", 0, p.entry_rule, false).status, peg.Status.No_Match)
		r_off := peg.match_at(p, &s, "xaabb", 1, p.entry_rule, false)
		testing.expect_value(t, r_off.status, peg.Status.Ok)
		testing.expect_value(t, r_off.end_pos, 5)
	}
	{
		p := compile_ok(t, `a := ~r/a\g<0>?b/`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "aabb", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_at(p, &s, "xaabb", 0, p.entry_rule, false).status, peg.Status.No_Match)
	}
	{
		p := compile_ok(t, `a := ~r/\ba(?0)?b/`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_at(p, &s, "xab", 1, p.entry_rule, false).status, peg.Status.No_Match)
		r_wb := peg.match_at(p, &s, "x ab", 2, p.entry_rule, false)
		testing.expect_value(t, r_wb.status, peg.Status.Ok)
		testing.expect_value(t, r_wb.end_pos, 4)
	}

	// P0-2: `Span_Class` `max_steps` overrun & 16 KiB boundary exactness.
	{
		p := compile_ok(t, `r <- [a]+ 'b' 'c' 'd' 'e' 'f'`)
		defer peg.destroy_program(p)
		in_640 := strings.concatenate({strings.repeat("a", 640, context.temp_allocator), "bcdef"}, context.temp_allocator)
		r_lim := peg.match_full(p, &s, in_640, p.entry_rule, false, peg.Limits{max_steps = 11})
		testing.expect_value(t, r_lim.status, peg.Status.Steps_Limit)

		p_sil := compile_ok(t, `_r <- [a]+ 'b' 'c' 'd' 'e' 'f'`)
		defer peg.destroy_program(p_sil)
		r_sil := peg.match_full(p_sil, &s, in_640, p_sil.entry_rule, false, peg.Limits{max_steps = 11})
		testing.expect_value(t, r_sil.status, peg.Status.Steps_Limit)
	}
	{
		p_16k := compile_ok(t, `_r <- [a]+`)
		defer peg.destroy_program(p_16k)
		in_16k := strings.repeat("a", 16384, context.temp_allocator)
		r_ok := peg.match_full(p_16k, &s, in_16k, p_16k.entry_rule, false, peg.Limits{max_steps = 257})
		testing.expect_value(t, r_ok.status, peg.Status.Ok)
		testing.expect_value(t, r_ok.steps_used, u64(257))

		r_short := peg.match_full(p_16k, &s, in_16k, p_16k.entry_rule, false, peg.Limits{max_steps = 256})
		testing.expect_value(t, r_short.status, peg.Status.Steps_Limit)
	}

	// P0-3: Mixed-choice syntax rules & `.Field` event-stream integrity.
	{
		p := compile_ok(t, "doc <- { x: val }\nval <- [0-9]+ :int / 'NaN'")
		defer peg.destroy_program(p)
		r_int := peg.match_full(p, &s, "42", p.entry_rule, true)
		testing.expect_value(t, r_int.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "42", s.events[:], context.temp_allocator), `{ x: int(42) }`)

		r_nan := peg.match_full(p, &s, "NaN", p.entry_rule, true)
		testing.expect_value(t, r_nan.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "NaN", s.events[:], context.temp_allocator), `{ x: "NaN" }`)
	}
	{
		p := compile_ok(t, "doc <- a: [a-z]+ / [0-9]+ :int / 'NaN'")
		defer peg.destroy_program(p)
		r_a := peg.match_full(p, &s, "abc", p.entry_rule, true)
		testing.expect_value(t, r_a.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "abc", s.events[:], context.temp_allocator), `{ a: "abc" }`)

		r_i := peg.match_full(p, &s, "7", p.entry_rule, true)
		testing.expect_value(t, r_i.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "7", s.events[:], context.temp_allocator), `int(7)`)

		r_n := peg.match_full(p, &s, "NaN", p.entry_rule, true)
		testing.expect_value(t, r_n.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "NaN", s.events[:], context.temp_allocator), `"NaN"`)
	}
	expect_compile_err(t, `doc <- { k: (a: 'x') }`, "nested field inside field value")
	expect_compile_err(t, `doc <- { k: (a = 1) }`, "nested field inside field value")
	expect_compile_err(t, `doc <- @[ a: 'x' ]`, "named field inside '@[ ... ]'")
	{
		p := compile_ok(t, "doc <- { k: opt, y: [a-z]+ }\nopt <- num?\nnum <- [0-9]+ :int")
		defer peg.destroy_program(p)
		r_empty := peg.match_full(p, &s, "abc", p.entry_rule, true)
		testing.expect_value(t, r_empty.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "abc", s.events[:], context.temp_allocator), `{ y: "abc" }`)

		r_some := peg.match_full(p, &s, "7abc", p.entry_rule, true)
		testing.expect_value(t, r_some.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "7abc", s.events[:], context.temp_allocator), `{ k: int(7) y: "abc" }`)
	}
	{
		p := compile_ok(t, "doc <- { k: num*, y: [a-z]+ }\nnum <- [0-9]+ :int")
		defer peg.destroy_program(p)
		r0 := peg.match_full(p, &s, "abc", p.entry_rule, true)
		testing.expect_value(t, r0.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "abc", s.events[:], context.temp_allocator), `{ y: "abc" }`)
	}
	{
		p := compile_ok(t, "doc <- { k: ([0-9]+ :int)??, y: [a-z]+ }")
		defer peg.destroy_program(p)
		r0 := peg.match_full(p, &s, "abc", p.entry_rule, true)
		testing.expect_value(t, r0.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "abc", s.events[:], context.temp_allocator), `{ y: "abc" }`)
		r1 := peg.match_full(p, &s, "5abc", p.entry_rule, true)
		testing.expect_value(t, r1.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "5abc", s.events[:], context.temp_allocator), `{ k: int(5) y: "abc" }`)
	}

	// P1-1: Exported `scan_regex_literal` & comment/nested-class-aware `regex_scan_features`.
	{
		lit := `~r/[a&&[^/]]/im rest`
		pl, ph, fl, fh, end, ok := peg.scan_regex_literal(lit, 0)
		testing.expect(t, ok)
		testing.expect_value(t, lit[pl:ph], `[a&&[^/]]`)
		testing.expect_value(t, lit[fl:fh], "im")
		testing.expect_value(t, end, 15)

		cmt := `x ~r/(?#a\/b\)c/d)foo/x`
		pl2, ph2, fl2, fh2, end2, ok2 := peg.scan_regex_literal(cmt, 2)
		testing.expect(t, ok2)
		testing.expect_value(t, cmt[pl2:ph2], `(?#a\/b\)c/d)foo`)
		testing.expect_value(t, cmt[fl2:fh2], "x")
		testing.expect_value(t, end2, len(cmt))

		_, _, _, _, _, bad_ok := peg.scan_regex_literal(`~r/(?#unclosed/`, 0)
		testing.expect(t, !bad_ok)
		_, _, _, _, _, bad_pfx := peg.scan_regex_literal(`abc`, 0)
		testing.expect(t, !bad_pfx)
	}
	expect_compile_err(t, `a <- (~r/(?#[)\b(?#])/)*`, "repetition body can match empty string")
	{
		p := compile_ok(t, `a := ~r/[a&&[^/]]/`)
		defer peg.destroy_program(p)
		testing.expect(t, p != nil)
	}
	{
		p := compile_ok(t, `a <- (~r/(?x)a # \b/)*`)
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "aaa", p.entry_rule, false).status, peg.Status.Ok)
	}

	// P1-2: Combined paren + quantifier nesting must not bypass `MAX_NESTING (64)`.
	{
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "a <- ")
		for _ in 0 ..< 40 { strings.write_byte(&b, '(') }
		strings.write_string(&b, "'x'")
		for _ in 0 ..< 30 { strings.write_byte(&b, '?') }
		for _ in 0 ..< 40 { strings.write_byte(&b, ')') }
		expect_compile_err(t, strings.to_string(b), "nesting depth exceeds limit")
	}

	// P2-2: Nullable `%skip := ' '?` skips multiple spaces cleanly via `Partial_Commit` loop.
	{
		p := compile_ok(t, "%skip := ' '?\na <- 'a' 'b'")
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "a  b", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p, &s, "a   b", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p, &s, "ab", p.entry_rule, false).status, peg.Status.Ok)
	}

	// `:str` coercion in both emit and recognize modes.
	{
		p := compile_ok(t, `a <- [a-z]+ :str`)
		defer peg.destroy_program(p)
		r_e := peg.match_full(p, &s, "hello", p.entry_rule, true)
		testing.expect_value(t, r_e.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "hello", s.events[:], context.temp_allocator), `str(hello)`)
		testing.expect_value(t, peg.match_full(p, &s, "hello", p.entry_rule, false).status, peg.Status.Ok)
	}
}

@(test)
test_silent_choice_arms :: proc(t: ^testing.T) {
	testkit.deadline(t)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// Silent `_rule` arms in a choice must not emit string scalars into `@[ line* ]`.
	{
		p := compile_ok(t, `
			doc    <- @[ line* ] !.
			line   <- _cmt / _blank / item
			_cmt   := '#' [^\n]* '\n'
			_blank := '\n'
			item   <- { k: [a-z]+, '\n' }
		`)
		defer peg.destroy_program(p)

		input := "# header\n\nfoo\n# mid\nbar\n\n"
		r := peg.match_full(p, &s, input, p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, input, s.events[:], context.temp_allocator), `[ { k: "foo" } { k: "bar" } }`)
	}

	// Non-silent terminal branch `'NaN'` (and `'NaN' ![a-z]`) must still emit `"NaN"`.
	{
		p := compile_ok(t, "doc <- { x: val }\nval <- [0-9]+ :int / 'NaN'")
		defer peg.destroy_program(p)

		r_nan := peg.match_full(p, &s, "NaN", p.entry_rule, true)
		testing.expect_value(t, r_nan.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "NaN", s.events[:], context.temp_allocator), `{ x: "NaN" }`)

		r_int := peg.match_full(p, &s, "42", p.entry_rule, true)
		testing.expect_value(t, r_int.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "42", s.events[:], context.temp_allocator), `{ x: int(42) }`)
	}
	{
		p := compile_ok(t, "doc <- { x: val }\nval <- [0-9]+ :int / 'NaN' ![a-z]")
		defer peg.destroy_program(p)

		r_nan := peg.match_full(p, &s, "NaN", p.entry_rule, true)
		testing.expect_value(t, r_nan.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "NaN", s.events[:], context.temp_allocator), `{ x: "NaN" }`)
	}

	// Diff hunk line with trailing `_noeol` silent choice arm and sequence of silent rules.
	{
		p := compile_ok(t, `
			hunk      <- @[ hunk_line* ] !.
			hunk_line <- { op: <[+\- ]>, text: line_val _nl } / _noeol _nl
			_noeol    := '\\' [^\n]*
			line_val  := [^\n]*
			_nl       := '\n'
		`)
		defer peg.destroy_program(p)

		input := "-old\n+new\n\\ No newline at end of file\n"
		r := peg.match_full(p, &s, input, p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, input, s.events[:], context.temp_allocator), `[ { op: "-" text: "old" } { op: "+" text: "new" } }`)
	}

	// Silent choice arm inside a `.Field` omits the key cleanly instead of leaving an orphaned key.
	{
		p := compile_ok(t, `
			doc  <- { k: (_cmt / 'NaN'), y: [a-z]+ }
			_cmt := '#' [^\n]* '\n'
		`)
		defer peg.destroy_program(p)

		r_sil := peg.match_full(p, &s, "# skip\nabc", p.entry_rule, true)
		testing.expect_value(t, r_sil.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "# skip\nabc", s.events[:], context.temp_allocator), `{ y: "abc" }`)

		r_val := peg.match_full(p, &s, "NaNabc", p.entry_rule, true)
		testing.expect_value(t, r_val.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "NaNabc", s.events[:], context.temp_allocator), `{ k: "NaN" y: "abc" }`)
	}

	// Lexical rule composed of silent helpers still emits its matched span as a string scalar.
	{
		p := compile_ok(t, `
			tok <- val
			val := _a / _b
			_a  := 'alpha'
			_b  := 'beta'
		`)
		defer peg.destroy_program(p)

		r := peg.match_full(p, &s, "beta", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "beta", s.events[:], context.temp_allocator), `"beta"`)
	}
}

@(test)
test_skip_does_not_hijack_furthest_rule :: proc(t: ^testing.T) {
	testkit.deadline(t)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// Basic `%skip` grammar: failure after whitespace must report `num`, not `%skip`.
	{
		p := compile_ok(t, `
			%skip := [ \t\n]+
			doc   <- { a: num, b: num }
			num   <- [0-9]+ :int
		`)
		defer peg.destroy_program(p)

		num_id, ok_num := peg.find_rule(p, "num")
		testing.expect(t, ok_num)

		for emit in ([2]bool{true, false}) {
			r := peg.match_full(p, &s, "10\n  abc", p.entry_rule, emit)
			testing.expect_value(t, r.status, peg.Status.No_Match)
			testing.expect_value(t, r.furthest_pos, 5)
			testing.expect_value(t, r.furthest_rule, num_id)
			testing.expect_value(t, p.rules[r.furthest_rule].name, "num")
		}
	}

	// Nginx missing `;`: must report a real grammar rule (`directive`/`stmt`/`arg`), never `%skip`.
	{
		p := compile_ok(t, `
			%skip     := ([ \t\r\n] / '#' [^\n]*)+
			file      <- @[ stmt* ] !.
			stmt      <- directive / block
			directive <- { kind = 'directive', name: ident, val: ident, ';' }
			block     <- { kind = 'block', name: ident, '{' body: @[ stmt* ] '}' }
			ident     := [a-zA-Z0-9_/-]+
		`)
		defer peg.destroy_program(p)

		r := peg.match_full(p, &s, "server {\n  listen 80\n}", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.No_Match)
		rule_name := p.rules[r.furthest_rule].name
		testing.expectf(t, rule_name != "%skip", "expected real failing rule, got %q", rule_name)
		testing.expectf(t, rule_name == "directive" || rule_name == "stmt", "expected directive/stmt, got %q", rule_name)
	}

	// Nested S-expr `"(a (b"`: must report `form` or `prog`, never `%skip`.
	{
		p := compile_ok(t, `
			%skip := [ \t\r\n]+
			prog  <- @[ form* ]
			form  <- '(' @[ form* ] ')' / [a-z]+
		`)
		defer peg.destroy_program(p)

		r := peg.match_full(p, &s, "(a (b", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.No_Match)
		testing.expect_value(t, r.furthest_pos, 5)
		rule_name := p.rules[r.furthest_rule].name
		testing.expectf(t, rule_name == "form" || rule_name == "prog", "expected form/prog, got %q", rule_name)
	}

	// Leading and trailing `wrap_skip` in `match_full` preserve the real rule (never `%skip`).
	{
		p := compile_ok(t, `
			%skip := _ws / _cmt
			doc   <- 'ok'
			_ws   := [ \t\n]+
			_cmt  := '#' [^\n]* '\n'
		`)
		defer peg.destroy_program(p)

		// Trailing garbage after trailing `%skip` reports `doc`.
		r_trail := peg.match_full(p, &s, "  ok  # note\n  bad", p.entry_rule, true)
		testing.expect_value(t, r_trail.status, peg.Status.No_Match)
		testing.expect_value(t, r_trail.furthest_pos, 15)
		testing.expect_value(t, p.rules[r_trail.furthest_rule].name, "doc")
	}
	{
		p := compile_ok(t, `
			%skip := ' '
			doc   <- 'ok'
		`)
		defer peg.destroy_program(p)

		// Step limit during leading `wrap_skip` reports `doc`, not `%skip`.
		lead_spaces := strings.concatenate({strings.repeat(" ", 200, context.temp_allocator), "ok"}, context.temp_allocator)
		r_lead_lim := peg.match_full(p, &s, lead_spaces, p.entry_rule, false, peg.Limits{max_steps = 20})
		testing.expect_value(t, r_lead_lim.status, peg.Status.Steps_Limit)
		testing.expect_value(t, p.rules[r_lead_lim.furthest_rule].name, "doc")

		// Step limit during trailing `wrap_skip` reports `doc`, not `%skip`.
		trail_spaces := strings.concatenate({"ok", strings.repeat(" ", 200, context.temp_allocator)}, context.temp_allocator)
		r_trail_lim := peg.match_full(p, &s, trail_spaces, p.entry_rule, true, peg.Limits{max_steps = 30})
		testing.expect_value(t, r_trail_lim.status, peg.Status.Steps_Limit)
		testing.expect_value(t, p.rules[r_trail_lim.furthest_rule].name, "doc")
	}
}

@(test)
test_diagnostics_and_class_brace_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// P1: Duplicate rule error includes rule name and is OOM-safe with zero leaks.
	expect_compile_err(t, "a <- 'x'\na <- 'y'", "duplicate PEG rule 'a'")
	expect_compile_err(t, "foo <- 'x'\nbar <- 'y'\nfoo <- 'z'", "duplicate PEG rule 'foo'")
	{
		dup := "a <- 'x'\na <- 'y'"
		for fail_at := 0; fail_at < 64; fail_at += 1 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			fail := testkit.Failing{backing = mem.tracking_allocator(&track), fail_at = fail_at, sticky = true}
			prog, err, ok := peg.compile(dup, testkit.failing_allocator(&fail))
			testing.expect(t, !ok)
			testing.expect_value(t, prog, nil)
			peg.error_destroy(&err, testkit.failing_allocator(&fail))
			testing.expect_value(t, len(track.allocation_map), 0)
			mem.tracking_allocator_destroy(&track)
		}
	}

	// P1: Helpful hint for `tok:int` vs `tok :int`.
	expect_compile_err(
		t,
		"item <- tok:int",
		"undefined PEG rule 'int' (for type coercion, add a space before ':': 'tok :int')",
	)
	expect_compile_err(
		t,
		"item <- { x: float }",
		"undefined PEG rule 'float' (for type coercion, add a space before ':': 'x :float')",
	)
	expect_compile_err(
		t,
		"item <- flag:bool",
		"undefined PEG rule 'bool' (for type coercion, add a space before ':': 'flag :bool')",
	)
	expect_compile_err(
		t,
		"item <- v:null",
		"undefined PEG rule 'null' (for type coercion, add a space before ':': 'v :null')",
	)
	expect_compile_err(
		t,
		"item <- s:str",
		"undefined PEG rule 'str' (for type coercion, add a space before ':': 's :str')",
	)
	// Non-coercion undefined rule in field gets standard error without coercion hint.
	{
		_, err, ok := peg.compile("item <- tok:missing", context.allocator)
		testing.expect(t, !ok)
		defer peg.error_destroy(&err, context.allocator)
		testing.expect_value(t, err.message, "undefined PEG rule 'missing'")
	}
	// If a rule named `int` IS defined, `n: int` resolves to it normally.
	{
		p := compile_ok(t, "item <- { n: int }\nint := [0-9]+ :int")
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "99", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "99", s.events[:], context.temp_allocator), `{ n: int(99) }`)
	}

	// P1: Allow harmless `\{` and `\}` escapes inside `[...]` character classes.
	{
		p := compile_ok(t, `tok := [^\s,\}\]]+`)
		defer peg.destroy_program(p)
		r := peg.match_at(p, &s, "hello}world", 0, p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, r.end_pos, 5)
		testing.expect_value(t, format_events(p, "hello}world", s.events[:], context.temp_allocator), `"hello"`)
	}
	{
		p := compile_ok(t, `braces := [\{\}]+`)
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "{}{}", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "{}{}", s.events[:], context.temp_allocator), `"{}{}"`)
		testing.expect_value(t, peg.match_full(p, &s, "a", p.entry_rule, false).status, peg.Status.No_Match)
	}
	// String literals still reject `\{` as an invalid escape.
	expect_compile_err(t, `a <- '\{'`, "invalid escape sequence")
}

@(test)
test_neg_lookahead_col_and_lexical_struct_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	s: peg.Scratch
	testing.expect(t, peg.scratch_init(&s, context.allocator))
	defer peg.scratch_destroy(&s)

	// Negative lookahead `!e` / `!.` failure reports predicate-start offset/col, matching `&e`.
	{
		p := compile_ok(t, `a <- 'a' !'b'`)
		defer peg.destroy_program(p)
		for emit in ([2]bool{false, true}) {
			r := peg.match_full(p, &s, "ab", p.entry_rule, emit)
			testing.expect_value(t, r.status, peg.Status.No_Match)
			line, col := peg.offset_to_line_col("ab", r.furthest_pos)
			testing.expect_value(t, r.furthest_pos, 1)
			testing.expect_value(t, line, 1)
			testing.expect_value(t, col, 2)
		}
	}
	{
		p := compile_ok(t, `doc <- 'ab' !.`)
		defer peg.destroy_program(p)
		for emit in ([2]bool{false, true}) {
			r := peg.match_full(p, &s, "abc", p.entry_rule, emit)
			testing.expect_value(t, r.status, peg.Status.No_Match)
			line, col := peg.offset_to_line_col("abc", r.furthest_pos)
			testing.expect_value(t, r.furthest_pos, 2)
			testing.expect_value(t, line, 1)
			testing.expect_value(t, col, 3)
		}
	}
	{
		p := compile_ok(t, `a <- 'a' &'c'`)
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "ab", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.No_Match)
		line, col := peg.offset_to_line_col("ab", r.furthest_pos)
		testing.expect_value(t, line, 1)
		testing.expect_value(t, col, 2)
	}
	{
		// Inner choice failure inside `!e` must not advance `furthest_pos` past predicate start.
		p := compile_ok(t, `a <- 'a' !(('b' 'x') / 'b')`)
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "ab", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.No_Match)
		_, col := peg.offset_to_line_col("ab", r.furthest_pos)
		testing.expect_value(t, col, 2)
	}
	{
		// Passing `!('b' 'c')` must not pollute `furthest_pos` for a subsequent failure at col 2.
		p := compile_ok(t, `a <- 'a' !('b' 'c') 'd'`)
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "ab", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.No_Match)
		_, col := peg.offset_to_line_col("ab", r.furthest_pos)
		testing.expect_value(t, col, 2)
	}

	// Field captures and `{ ... }` object constructors inside `:=` or `<...>` report a clear error.
	want_lex_err := "field captures and '{ ... }' object constructors require a syntax rule ('<-'), not ':=' or '<...>'"
	expect_compile_err(t, `r := { k: [a-z]+ }`, want_lex_err)
	expect_compile_err(t, `r := k: 'x'`, want_lex_err)
	expect_compile_err(t, `r := k = 'x'`, want_lex_err)
	expect_compile_err(t, `r <- <{ a: 'x' }>`, want_lex_err)
	expect_compile_err(t, `r <- <a: 'x'>`, want_lex_err)

	// Coercions and repeat quantifiers inside `:=` continue to work normally.
	{
		p := compile_ok(t, "num := digits :int\ndigits := [0-9]{1,4}")
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "42", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "42", s.events[:], context.temp_allocator), `int(42)`)
	}

	// Nullable `%skip := [ \t]*` must not poison `furthest_pos`/`furthest_rule` before the next rule runs.
	for skip_def in ([2]string{`%skip := [ \t]*`, `%skip := [ \t]+`}) {
		gsrc := strings.concatenate({skip_def, "; file <- stmt; stmt <- 'let' ident '=' num ';'; ident := [a-z]+; num := [0-9]+ :int"}, context.allocator)
		defer delete(gsrc)
		p := compile_ok(t, gsrc)
		defer peg.destroy_program(p)
		for emit in ([2]bool{false, true}) {
			r := peg.match_full(p, &s, "let x = ;", p.entry_rule, emit)
			testing.expect_value(t, r.status, peg.Status.No_Match)
			testing.expect_value(t, r.furthest_pos, 8)
			line, col := peg.offset_to_line_col("let x = ;", r.furthest_pos)
			testing.expect_value(t, line, 1)
			testing.expect_value(t, col, 9)
			testing.expect_value(t, p.rules[r.furthest_rule].name, "num")
		}
	}

	// `scan_regex_literal` handles `/`, `[...]`, inline `(?x)` `#` comments, scoped `(?x:...)`, and `\Q...\E`.
	{
		cls_src := `~r/[/]+/i rest`
		plo, phi, flo, fhi, end_p, ok := peg.scan_regex_literal(cls_src, 0)
		testing.expect(t, ok)
		testing.expect_value(t, cls_src[plo:phi], `[/]+`)
		testing.expect_value(t, cls_src[flo:fhi], `i`)
		testing.expect_value(t, end_p, 9)

		ext_src := "~r/(?x)a # [ c\nb/ tail"
		plo2, phi2, _, _, _, ok2 := peg.scan_regex_literal(ext_src, 0)
		testing.expect(t, ok2)
		testing.expect_value(t, ext_src[plo2:phi2], "(?x)a # [ c\nb")

		scoped_src := "~r/(?x: a # [ c\n b ) [x/]/ tail"
		plo3, phi3, _, _, _, ok3 := peg.scan_regex_literal(scoped_src, 0)
		testing.expect(t, ok3)
		testing.expect_value(t, scoped_src[plo3:phi3], "(?x: a # [ c\n b ) [x/]")

		q_src := `~r/\Q[\E/ tail`
		plo4, phi4, _, _, _, ok4 := peg.scan_regex_literal(q_src, 0)
		testing.expect(t, ok4)
		testing.expect_value(t, q_src[plo4:phi4], `\Q[\E`)

		// `\Q\\E` closes the quote after the literal backslash so the following `[/]` is scanned as a class.
		q_bs_src := `~r/\Q\\E[/]/ tail`
		plo5, phi5, _, _, end5, ok5 := peg.scan_regex_literal(q_bs_src, 0)
		testing.expect(t, ok5)
		testing.expect_value(t, q_bs_src[plo5:phi5], `\Q\\E[/]`)
		testing.expect_value(t, end5, len(`~r/\Q\\E[/]/`))
		p_qbs := compile_ok(t, `r <- ~r/\Q\\E[/]/`)
		defer peg.destroy_program(p_qbs)
		testing.expect_value(t, peg.match_full(p_qbs, &s, `\/`, p_qbs.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p_qbs, &s, `\\`, p_qbs.entry_rule, false).status, peg.Status.No_Match)

		p := compile_ok(t, "r <- ~r/(?x)a # [ c\nb/")
		defer peg.destroy_program(p)
		testing.expect_value(t, peg.match_full(p, &s, "ab", p.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p, &s, "a", p.entry_rule, false).status, peg.Status.No_Match)
	}

	// Bare character-class and `.` loops in `<-` rules stay contiguous; `%skip` still runs between sequence terms and compound repeats.
	{
		p := compile_ok(t, "%skip := [ \\t]+\ne <- { ip: [0-9.]+, ms: [0-9]+ :int }")
		defer peg.destroy_program(p)
		r := peg.match_full(p, &s, "10.0.0.1   42", p.entry_rule, true)
		testing.expect_value(t, r.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p, "10.0.0.1   42", s.events[:], context.temp_allocator), `{ ip: "10.0.0.1" ms: int(42) }`)
		testing.expect_value(t, peg.match_full(p, &s, "10.0.0.1 4 2", p.entry_rule, false).status, peg.Status.No_Match)

		p_bound := compile_ok(t, "%skip := ' '+\nyear <- [0-9]{4}")
		defer peg.destroy_program(p_bound)
		testing.expect_value(t, peg.match_full(p_bound, &s, "2026", p_bound.entry_rule, false).status, peg.Status.Ok)
		testing.expect_value(t, peg.match_full(p_bound, &s, "20 26", p_bound.entry_rule, false).status, peg.Status.No_Match)

		p_any := compile_ok(t, "%skip := ' '+\nline <- { tag: [a-z]+, rest: .+ }")
		defer peg.destroy_program(p_any)
		r_any := peg.match_full(p_any, &s, "msg   hello world", p_any.entry_rule, true)
		testing.expect_value(t, r_any.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p_any, "msg   hello world", s.events[:], context.temp_allocator), `{ tag: "msg" rest: "hello world" }`)

		p_compound := compile_ok(t, "%skip := ' '+\npair <- @[ ([0-9]+ :int){2} ]")
		defer peg.destroy_program(p_compound)
		r_cmp := peg.match_full(p_compound, &s, "12  34", p_compound.entry_rule, true)
		testing.expect_value(t, r_cmp.status, peg.Status.Ok)
		testing.expect_value(t, format_events(p_compound, "12  34", s.events[:], context.temp_allocator), `[ int(12) int(34) }`)
	}

	// `offset_to_line_col` counts UTF-8 codepoints rather than raw bytes.
	{
		utf8_src := "\"\U0001f600\" ]" // `"` (1) + `😀` (4 bytes, 1 cp) + `"` (1) + ` ` (1) + `]` (at byte 7, col 5)
		line, col := peg.offset_to_line_col(utf8_src, 7)
		testing.expect_value(t, line, 1)
		testing.expect_value(t, col, 5)

		multi := "é\n\U0001f600x" // `é` (2B) `\n` (1B) -> byte 3; `😀` (4B) -> `x` at byte 7, line 2 col 2
		l2, c2 := peg.offset_to_line_col(multi, 7)
		testing.expect_value(t, l2, 2)
		testing.expect_value(t, c2, 2)
	}

	// `Entry_Capture.offset` points at the exact byte offset of each field name in the grammar source.
	{
		gsrc := "a <- {\n  x: .,\n  count: .,\n  tag = 'v'\n}"
		p := compile_ok(t, gsrc)
		defer peg.destroy_program(p)
		caps := peg.entry_captures(p)
		testing.expect_value(t, len(caps), 3)
		testing.expect_value(t, caps[0].name, "x")
		testing.expect_value(t, gsrc[caps[0].offset:caps[0].offset + len("x")], "x")
		testing.expect_value(t, caps[1].name, "count")
		testing.expect_value(t, gsrc[caps[1].offset:caps[1].offset + len("count")], "count")
		testing.expect_value(t, caps[2].name, "tag")
		testing.expect_value(t, gsrc[caps[2].offset:caps[2].offset + len("tag")], "tag")
	}
}


