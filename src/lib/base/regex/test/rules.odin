package regex_tests

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import regex "stury:lib/base/regex"
import testkit "stury:testkit/util"

@(private = "file")
Span_Case :: struct {
	pattern, text: string,
	lo, hi:        int, // -1 for no match
	g1, g1_end:    int,
}

@(test)
test_ecma_rules :: proc(t: ^testing.T) {
	testkit.deadline(t)
	letters := strings.repeat("a", 20_000, context.temp_allocator)
	cases := [?]Span_Case {
		{`b+`, "abbbc", 1, 4, -1, -1}, // a pattern is searched, not anchored
		{`^b`, "ab", -1, -1, -1, -1},
		{`a$`, "a\n", -1, -1, -1, -1}, // $ is the end of the text only
		{`a.c`, "a\rc", -1, -1, -1, -1}, // . excludes the line terminators
		{`a.c`, "a€c", 0, 5, -1, -1}, // . is a code point
		{`\d`, "٣", -1, -1, -1, -1}, // \d and \w are ASCII
		{`\w`, "é", -1, -1, -1, -1},
		{`\bb`, "ébc", 2, 3, -1, -1}, // \b is an ASCII boundary
		{`\s\s\s`, "\u00a0\ufeff\u2028", 0, 8, -1, -1}, // \s holds white space and line terminators
		{`\s`, "\u0085", -1, -1, -1, -1},
		{`\u{1F600}`, "x😀", 1, 5, -1, -1}, // \u{} and surrogate pairs name one code point
		{`😀`, "x😀", 1, 5, -1, -1},
		{`\ud83d`, "\ufffd", -1, -1, -1, -1}, // a lone surrogate, which no text holds
		{`[\ud800-\udfff]`, "\ufffd", -1, -1, -1, -1},
		{`\x41\cJ\0`, "A\n\x00", 0, 3, -1, -1},
		{`[\D\W]`, "5", -1, -1, -1, -1}, // a negated set inside a class
		{`[^]`, "\n", 0, 1, -1, -1},
		{`[]`, "a", -1, -1, -1, -1},
		{`\p{Lu}+`, "abCDe", 2, 4, -1, -1},
		{`\p{Script=Greek}\p{gc=L}`, "aβa", 1, 4, -1, -1},
		{`\P{L}`, "a1", 1, 2, -1, -1},
		{`a(?!b)`, "abac", 2, 3, -1, -1}, // look-ahead
		{`(?=(a|aa)*b)c`, "aaaaac", -1, -1, -1, -1},
		{`^a{2,3}?`, "aaaa", 0, 2, -1, -1},
		{`(?:a|ab)(?:c|bcd)`, "abcd", 0, 4, -1, -1}, // leftmost, first alternative first
		{`(a*)*b`, "aaac", -1, -1, -1, -1},
		{`^(?:(?=a)|a){2}$`, "a", 0, 1, -1, -1}, // a required iteration may match empty
		{`(?:|a)+`, "aa", 0, 2, -1, -1}, // an iteration past the least count may not
		{`(?:(a)|b)+`, "ab", 0, 2, -1, -1}, // an iteration unsets its groups
		{`(a?)?`, "b", 0, 0, -1, -1}, // an optional iteration may not match empty either
		{`^[a-z]{0,65535}$`, letters, 0, 20_000, -1, -1}, // a repeat of one character is compiled without copies
		{`(?=(a+))a\d`, "aaa1", 2, 4, 2, 3}, // a group in a look-ahead keeps its span past the visited set's shortcut
		{`(?=(a|aa)*(b))a.*c`, "aabc", 0, 4, 1, 2},
		{`(?<\u0061b>x)`, "x", 0, 1, 0, 1}, // a group name may be written with escapes
		{`\.\/[\/\-\.]`, "x./-", 1, 4, -1, -1}, // a syntax character and `/` are themselves, and `-` in a class
		{`^\/[^\*\?]*$`, "/a?", -1, -1, -1, -1},
		{`\p{Bidi_M}`, "(", 0, 1, -1, -1},
		{`\p{Bidi_M}`, "a", -1, -1, -1, -1},
		{`\p{Bidi_Mirrored}`, "\u2208", 0, 3, -1, -1},
		{`\p{CWKCF}`, "A", 0, 1, -1, -1},
		{`\p{CWKCF}`, "a", -1, -1, -1, -1},
		{`\p{CWKCF}`, "\u00a0", 0, 2, -1, -1},
		{`\p{scx=Common}`, "\u3001", -1, -1, -1, -1},
		{`\p{sc=Common}`, "\u3001", 0, 3, -1, -1},
		{`\p{scx=Hira}`, "\u3001", 0, 3, -1, -1},
		{`\p{Script_Extensions=Latin}`, "\u0363", 0, 2, -1, -1},
		{`^\p{sc=Beria_Erfe}+$`, "\U00016ea0\U00016ed3", 0, 8, -1, -1},
		{`\p{sc=Beria_Erfe}`, "\U00016e9f\U00016ed4", -1, -1, -1, -1},
		{`^\p{sc=Sidetic}+$`, "\U00010940\U00010959", 0, 8, -1, -1},
		{`\p{sc=Sidetic}`, "\U0001093f\U0001095a", -1, -1, -1, -1},
		{`^\p{sc=Tai_Yo}+$`, "\U0001e6c0\U0001e6ff", 0, 8, -1, -1},
		{`\p{sc=Tai_Yo}`, "\U0001e6bf\U0001e700", -1, -1, -1, -1},
		{`^\p{sc=Tolong_Siki}+$`, "\U00011db0\U00011de9", 0, 8, -1, -1},
		{`\p{sc=Tolong_Siki}`, "\U00011daf\U00011dea", -1, -1, -1, -1},
		{`\p{L}`, "\u0c5c", 0, 3, -1, -1}, // the property tables are Unicode 17's
		{`\p{sc=Han}`, "\U000323b0", 0, 4, -1, -1},
		{`\p{Ll}`, "\u0295", -1, -1, -1, -1},
		{`\p{Lo}`, "\u0295", 0, 2, -1, -1},
		{`\p{Extended_Pictographic}`, "\u2388", -1, -1, -1, -1},
		{`\p{Extended_Pictographic}`, "\U0001f600", 0, 4, -1, -1},
		{`(?<\u0c5c>x)`, "x", 0, 1, 0, 1},
	}
	for c in cases {
		f := search(c.pattern, c.text)
		testing.expectf(
			t,
			f.lo == c.lo && f.hi == c.hi && f.g1 == c.g1 && f.g1_end == c.g1_end,
			"%q on %.20q: got %d..%d (%d..%d) %s, want %d..%d (%d..%d)",
			c.pattern,
			c.text,
			f.lo,
			f.hi,
			f.g1,
			f.g1_end,
			f.err,
			c.lo,
			c.hi,
			c.g1,
			c.g1_end,
		)
	}
}

@(test)
test_ecma_look_behind_and_back_references :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]Span_Case {
		{`(?<=\$)\d+`, "cost $10", 6, 8, -1, -1},
		{`(?<!a)b`, "abcb", 3, 4, -1, -1},
		{`(?<=a+)b`, "caaab", 4, 5, -1, -1}, // of any length
		{`(?<=(a+))b`, "aaab", 3, 4, 0, 3}, // matched leftwards, so a greedy repeat takes all it can to the left
		{`(?<=(a+?))b`, "aaab", 3, 4, 2, 3},
		{`(?<=(\d+)\d+)$`, "1053", 4, 4, 0, 1},
		{`(?<=(ab|b))c`, "abc", 2, 3, 0, 2},
		{`(?<=(b|ab))c`, "abc", 2, 3, 1, 2},
		{`(?<=\ud83d\ude00)a`, "\U0001f600a", 4, 5, -1, -1},
		{`(?<=.{2})a`, "\U0001f600\u00e9a", 6, 7, -1, -1},
		{`(?<=.{3})a`, "\U0001f600\u00e9a", -1, -1, -1, -1},
		{`(?<=(?<=a)b)c`, "bbcabc", 5, 6, -1, -1}, // nested
		{`(?<=a(?!b))..`, "acab", 1, 3, -1, -1}, // a look-ahead inside reads rightwards
		{`(?<=$)`, "a", 1, 1, -1, -1},
		{`(a)\1`, "abaa", 2, 4, 2, 3},
		{`(\ud83d\ude00)\1`, "\U0001f600\U0001f600", 0, 8, 0, 4},
		{`\1(a)`, "a", 0, 1, 0, 1}, // a group that has not matched matches empty
		{`(a\1)`, "a", 0, 1, 0, 1},
		{`(?:(a)|b)\1`, "b", 0, 1, -1, -1},
		{`(?:(a)|(b))+\1\2`, "abb", 0, 3, -1, -1}, // an iteration unsets the groups a reference reads
		{`(?<a>x)\k<a>`, "xx", 0, 2, 0, 1},
		{`\k<a>(?<a>x)`, "x", 0, 1, 0, 1},
		{`(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)\10`, "abcdefghijj", 0, 11, 0, 1},
		// a reference in a look-behind reads leftwards, after the group to its right
		{`(?<=\1(a))b`, "aab", 2, 3, 1, 2},
		{`(?<=\1(a))b`, "cab", -1, -1, -1, -1},
		{`(?<=(a)\1)b`, "ab", 1, 2, 0, 1},
		{`(.)(?<=\1\1)`, "abb", 2, 3, 2, 3},
		{`(?=(a+))a*b\1`, "baaabac", 3, 6, 3, 4},
	}
	for c in cases {
		for linear in ([2]bool{true, false}) {
			f := search(c.pattern, c.text, linear)
			testing.expectf(
				t,
				f.lo == c.lo && f.hi == c.hi && f.g1 == c.g1 && f.g1_end == c.g1_end,
				"%q on %.20q (linear %v): got %d..%d (%d..%d) %s, want %d..%d (%d..%d)",
				c.pattern,
				c.text,
				linear,
				f.lo,
				f.hi,
				f.g1,
				f.g1_end,
				f.err,
				c.lo,
				c.hi,
				c.g1,
				c.g1_end,
			)
		}
	}
	// A back reference keeps the search off the visited set, so an exponential search stops at the retry limit.
	testing.expect_value(
		t,
		search(
			`^(a|a)*\1$`,
			strings.concatenate({strings.repeat("a", 40, context.temp_allocator), "b"}, context.temp_allocator),
		).err,
		"retry-limit-in-match over",
	)
}

@(test)
test_ecma_group_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		pattern, name: string, // the name of group 1, "" for a pattern that is refused
	}
	cases := [?]Case {
		{`(?<a>x)`, "a"},
		{`(?<\u0061b>x)`, "ab"},
		{`(?<a\u{62}>x)`, "ab"},
		{`(?<\ud835\udc4ex>x)`, "\U0001d44ex"}, // a surrogate pair
		{`(?<\u{1d44e}>x)`, "\U0001d44e"},
		{`(?<\u0031>x)`, ""}, // a digit starts no name
		{`(?<a\u0020>x)`, ""},
		{`(?<\ud835>x)`, ""}, // a lone surrogate
		{`(?<a\x62>x)`, ""}, // only \u is a name escape
		{`(?<\u00>x)`, ""},
		{`(?<a\u0062>x)(?<ab>y)`, ""}, // the same name twice
	}
	for c in cases {
		arena: mem.Dynamic_Arena
		re, err := compile(c.pattern, {ecma = true}, growing(&arena), context.allocator)
		if c.name == "" {
			testing.expectf(t, err != "", "%q compiled", c.pattern)
		} else {
			testing.expectf(
				t,
				err == "" && len(re.names) == 2 && re.names[1] == c.name,
				"%q: %q, names %q",
				c.pattern,
				err,
				re.names,
			)
		}
	}
}

@(test)
test_jq_matches_where_oniguruma_does :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		pattern, text: string,
		flags:         Mode,
		lo, hi:        int,
	}
	cases := [?]Case {
		{`$`, "\n", {}, 0, 0}, // a newline that is the whole text ends a line at 0
		{`\Z`, "\n", {}, 0, 0},
		{`(?:)\Z`, "\n", {}, 0, 0},
		{`$`, "\n\n", {}, 1, 1},
		{`ss$`, "s\u017f", {fold = true}, 0, 3},
		{`ss$`, "\u017f\u017f", {fold = true}, 0, 4},
		{`ss\z`, "Ss\u017f", {fold = true}, 1, 4},
		{"\u00df$", "x\u017fs", {fold = true}, 1, 4},
		// jq 1.8.2 holds Oniguruma's Unicode 16.0, stury Unicode 17.0 under the same names.
		{`\p{L}`, "\u0c5c", {}, 0, 3},
		{`\w`, "\u0c5c", {}, 0, 3},
		{`\p{Lo}`, "\u0295", {}, 0, 2},
		{`\p{Ll}`, "\u0295", {}, -1, -1},
		{`\p{Extended_Pictographic}`, "\u2388", {}, -1, -1},
		{`\p{Unknown}`, "\U00010940", {}, -1, -1}, // Sidetic, a script with no name in Oniguruma 6.9.10
		{`\x{a7d2}`, "\ua7d3", {fold = true}, 0, 3},
	}
	for c in cases {
		f := search(c.pattern, c.text, flags = c.flags)
		testing.expectf(
			t,
			f.lo == c.lo && f.hi == c.hi,
			"%q on %q: %d..%d %s, want %d..%d",
			c.pattern,
			c.text,
			f.lo,
			f.hi,
			f.err,
			c.lo,
			c.hi,
		)
	}
	for pattern in ([?]string{`(?)`, `(?<=(?<=ab?)|)`, `(?<!(?<=ab?)|)`}) {
		testing.expectf(t, search(pattern, "", flags = {}).err != "", "%q compiled", pattern)
	}
	testing.expect(t, search(`(?<=(?<=a+)|)`, "", flags = {}).err == "")
}

@(test)
test_sample_ends_an_empty_repeat :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	allocator := growing(&arena)
	state := u64(1)
	for pattern in ([?]string{`(?:){2000000000}`, `(?:){9007199254740991}`, `(?:(?:){100000}){100000}`}) {
		text, ok := sample(pattern, &state, 3, 0, allocator)
		testing.expectf(t, ok && text == "", "%q: %v %q", pattern, ok, text)
	}
}

@(test)
test_regex_jq_group_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Group names as jq's Oniguruma reads them: a name starts with a word character, and a backslash in it is a
	// backslash.
	Case :: struct {
		pattern, want: string,
	}
	cases := [?]Case {
		{`(?<a\u0061>x)`, ""},
		{`(?<_a-b>x)`, ""},
		{`(?<é>x)`, ""},
		{`(?<\u0061>x)`, "invalid char in group name <\\u0061>"},
		{`(?<$a>x)`, "invalid char in group name <$a>"},
		{`(?<-a>x)`, "invalid group name <-a>"},
		{`(?<1a>x)`, "invalid group name <1a>"},
	}
	for c in cases {
		_, err := compile(c.pattern, {}, context.temp_allocator, context.temp_allocator)
		testing.expectf(t, err == c.want, "%q: %q, want %q", c.pattern, err, c.want)
	}
	// Pattern string may be freed after compile; group names must be cloned into the compile arena.
	buf := strings.clone(`(?<abc>x)`)
	re, err := compile(buf, {}, context.temp_allocator, context.temp_allocator)
	mem.zero_slice(raw_data(buf)[:len(buf)])
	delete(buf)
	testing.expect_value(t, err, "")
	testing.expect_value(t, regex.group_names(&re)[1], "abc")
}

@(test)
test_ecma_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	refused := [?]string {
		`\k<x>`, `(a)\2`, `(?<x>a)\k<x`, `(?<=a)*`, `(?<!a)+b`, `(?<=a){2}`, `a{`, `a{2,1}`, `]`, `}`, `\q`, `[b-a]`,
		`[\d-z]`,
		`\u{110000}`, `\p{Nope}`, `\p{scx=Nope}`, `\p{scx}`, `\p{letter}`, `\p{Greek}`, `\p{Word}`, `\p{gc=Greek}`,
		`(?<1>a)`,
		`(?<n>a)(?<n>b)`, `(?=a)*`, `^*`, `a**`, `(a`, `a)`, `(?x)`, `\c1`, `\00`, `\-?`, `a+?\-`,
		`\&`, `\%`, `[\&]`, `[\%]`, `\#`, `\ `, `\!`, `\"`, `\,`, `\:`, `\;`, `\<`, `\=`, `\>`, `\@`, `\~`, `\_`, `\'`,
		`[\_]`,
		`\p{=L}`, `\p{gc=}`,
	}
	for pattern in refused {
		testing.expectf(t, search(pattern, "").err != "", "%q compiled", pattern)
	}
	testing.expect(t, search(`a`, "", flags = {ecma = true, fold = true}).err != "")
	testing.expect_value(t, search(`a\&b`, "").err, "invalid escape \\& at offset 1")
	testing.expect_value(t, search(`[a\%]`, "").err, "invalid escape \\% at offset 2")
	testing.expect(t, search(`\&\%[\&\%]`, "", flags = {}).err == "") // jq's Oniguruma accepts these escapes
}

@(test)
test_ecma_valid_back_references :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// A back reference is valid when it names a group the pattern has, before or after it, and a name is an identifier.
	refused := [?]string{
		`\1`,
		`\5`,
		`(a)\2`,
		`(a)\10`,
		`\8`,
		`\k<a>`,
		`(?<a>x)\k<b>`,
		`\k<1>`,
		`\k<a>x`,
		`\k`,
		`\k<>`,
		`\ka`,
	}
	for pattern in refused {
		testing.expectf(t, compile_message(pattern, {ecma = true}) != "", "%q is valid", pattern)
	}
	accepted := [?]string{`(a)\1`, `\1(a)`, `\k<a>(?<a>x)`, `(?<a>x)\k<a>`, `(?<a>x)\k<\u0061>`, `(?<=a)b`, `(?<!a)b`}
	for pattern in accepted {
		testing.expectf(t, compile_message(pattern, {ecma = true}) == "", "%q does not compile", pattern)
		testing.expect_value(
			t,
			regex.refusal(pattern, .Ecma, {}, context.temp_allocator, context.temp_allocator),
			regex.Error{},
		)
	}
}

// Oniguruma's message for each number or character value near the edges of an int, as it gives them for the same
// patterns.
@(test)
test_numbers_at_the_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		pattern: string,
		ecma:    bool,
		message: string,
	}
	cases := [?]Case {
		{`(a)\g<18446744073709551617>`, false, "too big number"},
		{`(a)\g<+18446744073709551617>`, false, "too big number"},
		{`(a)\g<-18446744073709551617>`, false, "too big number"},
		{`\g<2147483647>(a)`, false, "undefined group <2147483647> reference"},
		{`\g<2147483648>(a)`, false, "too big number"},
		{`\g<+2147483647>(a)`, false, "undefined group <+2147483647> reference"},
		{`\g<-2147483647>(a)`, false, "undefined group <-2147483647> reference"},
		{`\g<-2147483648>(a)`, false, "too big number"},
		{`(a)\k<2147483647>`, false, "invalid backref number/name"},
		{`(a)\k<2147483648>`, false, "too big number"},
		{`(a)\k<18446744073709551617>`, false, "too big number"},
		{`(a)\g<0>`, false, "never ending recursion"},
		{`(a)\1000`, false, ""},
		{`(a)\k<2147483648>`, true, "invalid named reference"},
		{`\x{7FFFFFFF}`, false, ""},
		{`\x{110000}`, false, ""},
		{`\x{80000000}`, false, "too big wide-char value"},
		{`\x{FFFFFFFF}`, false, "too big wide-char value"},
		{`[\x{7FFFFFFF}-\x{80000000}]`, false, "too big wide-char value"},
		{`\x{123456789}`, false, "too long wide-char value"},
		{`\o{000000000001}`, false, "too long wide-char value"},
		{`\o{000000000000}`, false, "too long wide-char value"},
	}
	for c in cases {
		message := compile_message(c.pattern, {ecma = c.ecma})
		testing.expectf(t, message == c.message, "%q: %q, want %q", c.pattern, message, c.message)
	}
}

// Parser, look-behind, escape, property, and backref edge cases.
@(test)
test_parser_lookbehind_escape_and_backref_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Look-behind overflow & empty \Q\E.
	testing.expect(t, compile_message(`(?<=((((a{65536}){65536}){65536}){65536}))`, {}) != "")
	testing.expect(t, compile_message(`(?<=((a{50000}){50000}))`, {}) != "")
	testing.expect_value(t, compile_message(`(?<=\Q\E)`, {}), "")
	testing.expect(t, search(`(?<=\Q\E)`, "", true, {}).lo == 0)
	// \Q...\E emits .Str + trailing .Char outside (?i) so quantifiers bind to the last char.
	testing.expect_value(t, search(`\Qabc\E+`, "abccc", true, {}).hi, 5)
	testing.expect_value(t, search(`(?i)\Qab\E+`, "aBB", true, {}).hi, 3)
	// \y / \Y extended grapheme cluster boundaries.
	testing.expect_value(t, search(`\y`, "ab", true, {}).lo, 0)
	testing.expect_value(t, search(`\y`, "", true, {}).lo, 0)
	testing.expect_value(t, search(`\Y`, "\r\n", true, {}).lo, 1)
	testing.expect_value(t, search(`\Y`, "e\u0301", true, {}).lo, 1)
	testing.expect_value(t, search(`\y`, "Y", true, {}).lo, 0)
	// Backref \k<-0>, named group ')', Kelvin-sign property, [[:]], \xff / \xf5, ab(?#comment)*, (?i) p.head.
	testing.expect_value(t, compile_message(`(a)\k<-0>(b)`, {}), "invalid group name <-0>")
	testing.expect_value(t, compile_message(`(?<a)b>x)`, {}), "invalid group name <a>")
	testing.expect(t, compile_message(`\p{KataKana}`, {}) != "")
	testing.expect_value(t, compile_message(`[[:]]`, {}), "")
	testing.expect(t, search(`\xff`, "\u00ff", true, {}).lo < 0)
	testing.expect(t, search(`\xc0\x80`, "\ufffd", true, {}).lo < 0)
	testing.expect_value(t, compile_message(`\xf5\x80\x80\x80`, {}), "invalid code point value")
	testing.expect_value(t, compile_message(`\o{7777777777777}`, {}), "too big number")
	testing.expect(t, search(`ab(?#comment)*`, "a", true, {}).lo == 0)
	testing.expect(t, search(`(a)(?(1)(?i)(?:x|y))`, "ay", true, {}).lo == 0)
	// ECMA max(i32) repeat must not overflow or falsely match empty.
	testing.expect(t, search(`a{2147483647,}`, "aaa", true, {ecma = true}).lo < 0)
	// Wide case-folded look-behind class ranges must binary-search FOLDS (not iterate every code point).
	testing.expect_value(t, compile_message(`(?i)(?<=[\x{110000}-\x{7FFFFFFF}]*b)`, {}), "invalid pattern in look-behind")
	testing.expect_value(t, compile_message(`(?i)(?<=σ*s)`, {}), "")
	testing.expect_value(t, compile_message(`(?i)(?<=k*[st])`, {}), "")
	testing.expect(t, compile_message(`(?i)(?<=σ*[tu])`, {}) != "")
	testing.expect(t, compile_message(`(?i)(?<=x*s)`, {}) != "")
	testing.expect(t, compile_message(`(?i)(?<=[a-j]*[tu])`, {}) != "")
	testing.expect_value(t, compile_message(`(?i)(?<=[a-l]*[st])`, {}), "")
}

// RFC 9485 I-Regexp syntax (unanchored and anchored) and public `in_property` lookup.
@(test)
test_iregexp_and_in_property :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	alloc := growing(&arena)
	scratch := scratch_of(context.allocator)
	defer regex.scratch_destroy(&scratch)

	// Unanchored vs anchored, `.` excluding \r and \n, `^`/`$` as literals, Unicode general categories, and edge cases.
	for c in ([?]struct{ pat: string, syn: regex.Syntax, text: string, want: bool }{
		{`a.b`, .I_Regexp, "xxaxbyy", true},
		{`a.b`, .I_Regexp, "a\rb", false},
		{`a.b`, .I_Regexp, "a\nb", false},
		{`a.b`, .I_Regexp_Anchored, "axb", true},
		{`a.b`, .I_Regexp_Anchored, "xxaxbyy", false},
		{`^\p{Lu}[\-\p{Nd}]+$`, .I_Regexp_Anchored, "^A-42$", true},
		{`^\p{Lu}[\-\p{Nd}]+$`, .I_Regexp_Anchored, "A-42", false},
		{`[--]`, .I_Regexp_Anchored, "-", true},
		{`a`, .I_Regexp_Anchored, "a\n", false},
	}) {
		re_i, ierr := regex.compile(c.pat, c.syn, {}, alloc, alloc)
		testing.expect_value(t, ierr, regex.Error{})
		ok, serr := regex.search(&re_i, c.text, 0, nil, &scratch)
		testing.expectf(t, ok == c.want && serr == {}, "%q (%v) on %q: got %v %v, want %v", c.pat, c.syn, c.text, ok, serr, c.want)
	}
	// Unrolled ECMA repeats must not set `re.counting` and disable `conjunction_included`.
	inc, _, _ := regex.conjunction_included({"^(?:ab){2}$"}, "^abab", alloc, alloc)
	testing.expect_value(t, inc, regex.Inclusion.Included)

	// Flags are refused under I-Regexp, as are non-RFC-9485 constructs (backrefs, \d, non-category \p, empty [], invalid ranges).
	testing.expect_value(t, regex.refusal(`a`, .I_Regexp, {fold = true}, alloc, alloc).kind, regex.Error_Kind.Syntax)
	for bad in ([?]string{`\d`, `(?:a)`, `[]`, `[z-a]`, `\p{Greek}`, `a{2,1}`, `a{100001}`, `*a`, `a**`, `(a`, `[---]`, `[--a]`, `[--`, "\xff", "\xed\xa0\x80"}) {
		testing.expectf(t, regex.refusal(bad, .I_Regexp, {}, alloc, alloc).kind == .Syntax, "expected syntax error for %q", bad)
	}
	// RFC 9485 edge cases: [--], [^-], [^--], empty pattern, anchored trailing newline.
	for good in ([?]string{"", `[-]`, `[--]`, `[^-]`, `[^--]`, `()*`, `[&]`}) {
		testing.expectf(t, regex.refusal(good, .I_Regexp, {}, alloc, alloc).kind == .None, "expected valid I-Regexp for %q", good)
	}

	// `in_property` rejects out-of-range casts; the loop below checks all valid enum values against `\p{Name}`.
	testing.expect(t, !regex.in_property(regex.Property(0xFFFF), 'a'))

	// Each `Property` enum value agrees with the corresponding `\p{Name}` pattern across Unicode.
	for n in ([?]struct{ pat: string, prop: regex.Property }{
		{`^\p{Han}$`, .Han},
		{`^\p{Hiragana}$`, .Hiragana},
		{`^\p{Katakana}$`, .Katakana},
		{`^\p{Greek}$`, .Greek},
		{`^\p{Hebrew}$`, .Hebrew},
		{`^\p{Mark}$`, .Mark},
	}) {
		re_p, perr := regex.compile(n.pat, .Oniguruma, {}, alloc, alloc)
		testing.expect_value(t, perr, regex.Error{})
		for r := rune(0); r <= 0x10FFFF; r += 1009 {
			if r >= 0xD800 && r <= 0xDFFF { continue }
			buf, w := utf8.encode_rune(r)
			hit, pserr := regex.search(&re_p, string(buf[:w]), 0, nil, &scratch)
			testing.expect_value(t, pserr, regex.Error{})
			if hit != regex.in_property(n.prop, r) {
				testing.expectf(t, false, "%s differs at %U", n.pat, r)
				break
			}
		}
	}
}

// Flat patterns with thousands of chained `.Call` and look-behind `.Backref`/`.Call` hops use iterative work stacks
// and compile, match, or reject cleanly without stack overflow or leaks.
@(test)
test_deep_call_and_lookbehind_chains :: proc(t: ^testing.T) {
	testkit.deadline(t)
	CHAIN :: 2500
	BACKREF_CHAIN :: 2000
	chain_pat :: proc(head, open, close, tail: string, count: int, offset := 0) -> string {
		b := strings.builder_make(context.temp_allocator)
		buf: [16]byte
		strings.write_string(&b, head)
		for i in 1 ..= count {
			strings.write_string(&b, open)
			strings.write_string(&b, strconv.write_int(buf[:], i64(i + offset), 10))
			strings.write_string(&b, close)
		}
		strings.write_string(&b, tail)
		return strings.to_string(b)
	}

	// 1. Valid 2,500-hop `.Call` chain: `(a)((?1))((?2))...((?2500))`.
	{
		pat := chain_pat("(a)", "((?", "))", "", CHAIN)
		text := strings.repeat("a", CHAIN + 1, context.temp_allocator)
		arena: mem.Dynamic_Arena
		alloc := growing(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		re, err := regex.compile(pat, .Oniguruma, {}, alloc, alloc)
		testing.expect_value(t, err, regex.Error{})
		scratch := scratch_of(context.allocator)
		defer regex.scratch_destroy(&scratch)
		// Runtime call nesting exceeds Oniguruma's MAX_CALL_NEST (20), so search fails cleanly without error.
		ok, serr := regex.search(&re, text, 0, nil, &scratch)
		testing.expect(t, !ok && serr == {})
	}

	// 2. 2,500-hop cyclic `.Call` chain must report endless recursion cleanly.
	testing.expect_value(t, compile_message(chain_pat("", "((?", "))", "((?1))", CHAIN, 1), {}), "never ending recursion")

	// 3. 2,500-hop nullable `.Call` chain preceding a recursive call exercises iterative `can_be_empty`.
	testing.expect_value(t, compile_message(chain_pat("(a?)", "((?", "))", `(?<r>(?2501)\g<r>|b)`, CHAIN), {}), "never ending recursion")

	// 4. 2,500-hop `.Call` chain inside look-behind (`fixed_length`): fixed-length accepted, variable-length rejected.
	for fixed in ([?]bool{true, false}) {
		pat := chain_pat("(a)" if fixed else "(a?)", "((?", "))", "(?<=(?2501))b", CHAIN)
		if fixed {
			arena: mem.Dynamic_Arena
			alloc := growing(&arena)
			defer mem.dynamic_arena_destroy(&arena)
			re, err := regex.compile(pat, .Oniguruma, {}, alloc, alloc)
			testing.expect_value(t, err, regex.Error{})
			text := strings.concatenate({strings.repeat("a", CHAIN + 1, context.temp_allocator), "b"}, context.temp_allocator)
			scratch := scratch_of(context.allocator)
			defer regex.scratch_destroy(&scratch)
			ok, serr := regex.search(&re, text, 0, nil, &scratch)
			testing.expect(t, !ok && serr == {})
		} else {
			testing.expect_value(t, compile_message(pat, {}), "invalid pattern in look-behind")
		}
	}

	// 5. 2,000-hop named `.Backref` chain inside look-behind (`fixed_length`): fixed-length accepted, variable rejected.
	for fixed in ([?]bool{true, false}) {
		b := strings.builder_make(context.temp_allocator)
		buf: [16]byte
		strings.write_string(&b, "(?<g0>a)" if fixed else "(?<g0>a?)")
		for i in 1 ..= BACKREF_CHAIN {
			strings.write_string(&b, "(?<g")
			strings.write_string(&b, strconv.write_int(buf[:], i64(i), 10))
			strings.write_string(&b, ">\\k<g")
			strings.write_string(&b, strconv.write_int(buf[:], i64(i - 1), 10))
			strings.write_string(&b, ">)")
		}
		strings.write_string(&b, "(?<=\\k<g2000>)b")
		pat := strings.to_string(b)
		if fixed {
			arena: mem.Dynamic_Arena
			alloc := growing(&arena)
			defer mem.dynamic_arena_destroy(&arena)
			re, err := regex.compile(pat, .Oniguruma, {}, alloc, alloc)
			testing.expect_value(t, err, regex.Error{})
			text := strings.concatenate({strings.repeat("a", BACKREF_CHAIN + 1, context.temp_allocator), "b"}, context.temp_allocator)
			scratch := scratch_of(context.allocator)
			defer regex.scratch_destroy(&scratch)
			ok, serr := regex.search(&re, text, 0, nil, &scratch)
			testing.expect(t, ok && serr == {})
		} else {
			testing.expect_value(t, compile_message(pat, {}), "invalid pattern in look-behind")
		}
	}
	// 6. Oniguruma call+repeat uses counter loops / .Rep(n,n) without OOM, while unrolling recursive calls that re-enter.
	testing.expect_value(t, search(`(a)(?:x|y){100000}\g<1>`, strings.concatenate({"a", strings.repeat("x", 100000, context.temp_allocator), "a"}, context.temp_allocator), false, {}).lo, 0)
	testing.expect_value(t, search(`(b)a{100000}\g<1>`, strings.concatenate({"b", strings.repeat("a", 100000, context.temp_allocator), "b"}, context.temp_allocator), false, {}).lo, 0)
	testing.expect_value(t, search(`(?<a>(?:x|y){100000}\g<a>|z)`, "z", false, {}).lo, 0)
	testing.expect_value(t, search(`(?<a>x(?:y|\g<a>){300}|z)`, strings.concatenate({"x", strings.repeat("y", 299, context.temp_allocator), "z"}, context.temp_allocator), false, {}).hi, 301)
}

// Direct coverage for Oniguruma callouts, \X grapheme clusters, (?~...) absent operators, and Flags.{longest,not_empty}.
@(test)
test_callouts_graphemes_absent_and_search_flags :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Callouts: FAIL, MISMATCH, SKIP, COUNT/MAX/CMP, ERROR.
	testing.expect_value(t, search(`a(*FAIL)|ab`, "ab", false, {}).hi, 2)
	testing.expect_value(t, search(`a(*MISMATCH)|ab`, "ab", false, {}).lo, -1)
	testing.expect_value(t, search(`ab(*SKIP)x|b`, "ab b", false, {}).lo, 3)
	testing.expect_value(t, search(`(?:a(*MAX{2}))+`, "aaaa", false, {}).hi, 2)
	testing.expect_value(t, search(`(?:a(*COUNT[c]))+(*CMP{c,==,3})`, "aaa", false, {}).hi, 3)
	testing.expect_value(t, search(`(?:a(*COUNT[c]))+(*CMP{c,==,3})`, "aa", false, {}).lo, -1)
	err_res := search(`a(*ERROR{-3})`, "a", false, {})
	testing.expect_value(t, err_res.kind, regex.Error_Kind.Callout)

	// Grapheme clusters (\X): CRLF, combining mark, Hangul jamo, regional indicator pair, ZWJ emoji.
	for text in ([?]string{"\r\n", "e\u0301", "\u1100\u1161\u11A8", "\U0001F1FA\U0001F1F8", "\U0001F469\u200D\U0001F680"}) {
		g := search(`^\X$`, text, false, {})
		testing.expectf(t, g.err == "" && g.lo == 0 && g.hi == len(text), "grapheme %q: %v", text, g)
	}

	// Absent operators: repeater `(?~...)` and expression `(?~|absent|exp)`.
	testing.expect_value(t, search(`/\*(?~\*/)\*/`, "/*a*/ /*b*/", false, {}).hi, 5)
	testing.expect_value(t, search(`(?~|ab|[a-z]+)`, "xxabyy", false, {}).hi, 2)

	// Search flags: longest and not_empty.
	testing.expect_value(t, search(`a|ab`, "ab", false, {longest = true}).hi, 2)
	testing.expect_value(t, search(`a*`, "ba", false, {not_empty = true}).lo, 1)
	// Exact prefix merged from search_opt before Teddy preserves match semantics.
	testing.expect_value(t, search(`(?=abcdef)(?:abc|abd)`, "abcdef", true, {}).hi, 3)
	testing.expect_value(t, search(`(?=abcdef)(?:abc|abd)`, "abc", true, {}).lo, -1)

	// Forward tag ref, FAIL/ERROR tags read 0, duplicate tag, non-ASCII type deferred, 128-byte arg cap (G322-F01/F02/F03).
	testing.expect_value(t, search(`(?:(*CMP{t,==,1})a|b(*COUNT[t]))+`, "ba", false, {}).hi, 2)
	testing.expect_value(t, search(`(*FAIL[t])|(*CMP{t,==,0})a`, "a", false, {}).hi, 1)
	testing.expect_value(t, search(`a(*ERROR[t])|(*CMP{t,==,0})b`, "b", false, {}).hi, 1)
	testing.expect_value(t, compile_message(`(*COUNT[t])(*COUNT[t])`, {}), "multiplex defined name <t>")
	testing.expect_value(t, compile_message(`(*MAX{no_such,X})`, {}), "invalid callout tag name")
	testing.expect_value(t, search(`(*COUNT{á})a`, "a", false, {}).kind, regex.Error_Kind.Callout)
	fwd := strings.concatenate({strings.repeat(`(*MAX{t,X})`, 256, context.temp_allocator), `(*COUNT[t])`}, context.temp_allocator)
	testing.expect_value(t, compile_message(fwd, {}), "")
	a128 := strings.repeat("a", 128, context.temp_allocator)
	a129 := strings.repeat("a", 129, context.temp_allocator)
	testing.expect_value(t, compile_message(strings.concatenate({`(*COUNT[`, a129, `])`}, context.temp_allocator), {}), "")
	testing.expect_value(t, compile_message(strings.concatenate({`(*MAX{`, a128, `,X})`}, context.temp_allocator), {}), "invalid callout tag name")
	testing.expect_value(t, compile_message(strings.concatenate({`(*MAX{`, a129, `,X})`}, context.temp_allocator), {}), "invalid callout arg")
	testing.expect_value(t, compile_message(strings.concatenate({`(*FOO{`, a129, `})`}, context.temp_allocator), {}), "undefined callout name")
}

// Edge cases for expression conditionals, invalid UTF-8, look-behind, callouts, and sampling.
@(test)
test_conditional_utf8_callout_sample_and_spill_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Dynamic_Arena
	alloc := growing(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := scratch_of(context.allocator)
	defer regex.scratch_destroy(&scratch)

	// 1. Expression conditional DAG DoS (28 levels deep compiles & matches quickly, evaluates cond once, works in look-behind).
	{
		b := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< 28 {
			strings.write_string(&b, "(?(")
		}
		strings.write_string(&b, "a")
		for _ in 0 ..< 28 {
			strings.write_string(&b, ")b|c)")
		}
		re, err := regex.compile(strings.to_string(b), .Oniguruma, {}, alloc, alloc)
		testing.expect_value(t, err, regex.Error{})
		ok, serr := regex.search(&re, "cb", 0, nil, &scratch)
		testing.expect(t, ok && serr == {})
	}
	testing.expect_value(t, search(`(?((*COUNT[c])a)x|(*CMP{c,==,1})y)`, "y", false, {}).hi, 1)
	testing.expect_value(t, search(`(?<=(?(a)b|cd))e`, "abe", false, {}).lo, 2)
	testing.expect_value(t, search(`(?<=(?(a)b|cd))e`, "cde", false, {}).lo, 2)
	testing.expect_value(t, search(`^(a)?(?(1))$`, "", false, {}).lo, -1)
	testing.expect_value(t, search(`^(a)?(?(1))$`, "a", false, {}).hi, 1)
	testing.expect_value(t, compile_message(`(?(a))`, {}), "invalid if-else syntax")
	testing.expect_value(t, search(`^(a)?(?(-1)x|y)$`, "ax", false, {}).hi, 2)
	testing.expect_value(t, search(`^(a)?(?(-1)x|y)$`, "y", false, {}).hi, 1)
	testing.expect_value(t, search(`^(a)?(?(<1>)x|y)$`, "ax", false, {}).hi, 2)
	testing.expect_value(t, search(`^(?<a>x)?(?<a>y)?(?(<a>)1|0)$`, "x1", false, {}).hi, 2)
	testing.expect_value(t, search(`^(?<a>x)?(?<a>y)?(?(<a>)1|0)$`, "y1", false, {}).hi, 2)
	testing.expect_value(t, search(`^(?:(?<a>x)|\k<a>|(?<a>y)){2}$`, "yy", false, {}).hi, 2)
	testing.expect_value(t, search(`^(?:a\k<+1>|(b)){2}$`, "bab", false, {}).hi, 3)

	// 2. Invalid UTF-8 matching: multi_lanes DFA, .Char_Fold continuation byte, folded backref raw bytes, .Back.
	{
		re_dfa, err := regex.compile(`a+z|bc`, .Ecma, {}, alloc, alloc, automaton = false)
		testing.expect_value(t, err, regex.Error{})
		testing.expect(t, regex.build_automaton(&re_dfa, alloc, alloc))
		// 4-lane split at 648 and 2-lane split at 1248 across invalid 3-byte UTF-8 lead 0xE2.
		bad4 := strings.concatenate({strings.repeat("a", 646, context.temp_allocator), "\xE2abc", strings.repeat("d", 1798, context.temp_allocator)}, context.temp_allocator)
		ok, serr := regex.search(&re_dfa, bad4, 0, nil, &scratch)
		testing.expect(t, !ok && serr == {})
		bad2 := strings.concatenate({strings.repeat("a", 1246, context.temp_allocator), "\xE2abc", strings.repeat("d", 1198, context.temp_allocator)}, context.temp_allocator)
		ok, serr = regex.search(&re_dfa, bad2, 0, nil, &scratch)
		testing.expect(t, !ok && serr == {})
	}
	testing.expect_value(t, search(`(?i)μ`, "\xC3\xB5", false, {}).lo, -1) // 0xB5 inside U+00F5 "õ"
	testing.expect_value(t, search(`(?i)(.)\1`, "\xFF\xFE", false, {}).lo, -1)
	testing.expect_value(t, search(`(?i)(.)\1`, "\xFF\uFFFD", false, {}).lo, -1)
	testing.expect_value(t, search(`(?<=a)b`, "\x80b", false, {}).lo, -1)

	// 3. Oniguruma runes > utf8.MAX_RUNE do not break DFA bounds/matching.
	{
		re, err := regex.compile(`[\x{110000}-\x{110010}a]`, .Oniguruma, {}, alloc, alloc)
		testing.expect_value(t, err, regex.Error{})
		ok, serr := regex.search(&re, "a", 0, nil, &scratch)
		testing.expect(t, ok && serr == {})
		ok, serr = regex.search(&re, "b", 0, nil, &scratch)
		testing.expect(t, !ok && serr == {})
	}

	// 4. fold_alternation panic & false negatives (`(?i)\Q\E|a`).
	testing.expect_value(t, search(`(?i)\Q\E|a`, "a", false, {}).lo, 0)
	testing.expect_value(t, search(`(?i)ss|ß`, "SS", false, {}).hi, 2)

	// 5. Look-behind parity (`(?<!(?<!a*))`).
	testing.expect_value(t, search(`(?<!(?<!a*))b`, "b", false, {}).lo, -1)
	testing.expect_value(t, search(`(?<!(?<!a))b`, "ab", false, {}).lo, 1)
	testing.expect_value(t, search(`(?<!(?<!a))b`, "xb", false, {}).lo, -1)

	// 6. Escape, callout, and grapheme parity fixes.
	testing.expect_value(t, search(`\x{}`, "x{}", false, {}).hi, 3)
	testing.expect_value(t, search(`\o{}`, "o{}", false, {}).hi, 3)
	testing.expect_value(t, compile_message(`[\400]`, {}), "too big number")
	testing.expect_value(t, compile_message(`(?<+a>x)`, {}), "invalid group name <+a>")
	testing.expect_value(t, compile_message(`(?x)\v`, {}), "")
	testing.expect_value(t, search(`(?#a\))b`, "b", false, {}).hi, 1)
	testing.expect_value(t, compile_message(`(*MAX{1,2,3,4,5})`, {}), "invalid callout pattern")
	testing.expect_value(t, search(`^\X$`, "\x80", false, {}).hi, 1)
	testing.expect_value(t, search(`^\X$`, "\r\x80", false, {}).lo, -1)

	// 7. Search start > len(s) returns not-found without error; lazy .Take_More respects step budget.
	{
		re, err := regex.compile(`a`, .Ecma, {}, alloc, alloc)
		testing.expect_value(t, err, regex.Error{})
		ok, serr := regex.search(&re, "abc", 10, nil, &scratch)
		testing.expect(t, !ok && serr == {})
	}
	{
		re, err := regex.compile(`^(.)a*?\1$`, .Oniguruma, {}, alloc, alloc)
		testing.expect_value(t, err, regex.Error{})
		text := strings.concatenate({"x", strings.repeat("a", 500, context.temp_allocator), "y"}, context.temp_allocator)
		_, serr := regex.search(&re, text, 0, nil, &scratch, 50)
		testing.expect_value(t, serr.kind, regex.Error_Kind.Steps)
	}

	// 8. Sample: static error message (no UAR), ECMA properties >= U+3000.
	{
		seed := u64(42)
		_, serr := regex.sample(`[`, &seed, 4, 0, context.allocator, context.allocator)
		testing.expect_value(t, serr.kind, regex.Error_Kind.Syntax)
		testing.expect(t, len(serr.message) > 0)
		s, ok_err := regex.sample(`^\p{sc=Han}+$`, &seed, 4, 0, context.allocator, context.allocator)
		defer delete(s)
		testing.expect_value(t, ok_err, regex.Error{})
		testing.expect(t, len(s) > 0)
		re_han, herr := regex.compile(`^\p{sc=Han}+$`, .Ecma, {}, alloc, alloc)
		testing.expect_value(t, herr, regex.Error{})
		hit, hserr := regex.search(&re_han, s, 0, nil, &scratch)
		testing.expect(t, hit && hserr == {})
	}

	// 9. Unlimited Oniguruma search caps total non-linear retries across start positions at MAX_RETRIES.
	{
		re, err := regex.compile(`^(a|a)*\1b`, .Oniguruma, {multiline = true}, alloc, alloc)
		testing.expect_value(t, err, regex.Error{})
		line := strings.concatenate({strings.repeat("a", 21, context.temp_allocator), "x"}, context.temp_allocator)
		parts := [12]string{line, line, line, line, line, line, line, line, line, line, line, line}
		body := strings.join(parts[:], "\n", context.temp_allocator)
		text := strings.concatenate({body, "\nb"}, context.temp_allocator)
		_, serr := regex.search(&re, text, 0, nil, &scratch)
		testing.expect_value(t, serr.kind, regex.Error_Kind.Steps)
		testing.expect_value(t, serr.message, "retry-limit-in-match over")
	}
}
