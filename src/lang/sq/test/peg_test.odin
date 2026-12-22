package sq_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:formats/yaml"
import "stury:lang/sq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
peg_json_decode_hook :: proc(
	_: rawptr,
	h: ^query.Heap,
	fmt_name: string,
	input: query.Value,
	budget: tape.Budget,
) -> (query.Value, query.Status) {
	if fmt_name != "json" {
		return query.NULL, query.raise_text(h, "decode: unsupported format '", fmt_name, "'")
	}
	if query.type_of(input) != .String {
		st := query.raise_text(h, "decode(json): expected string or bytes input")
		h.err.op = .Format
		h.err.sub = u8(query.Codec_Fault.Bad_Input)
		return query.NULL, st
	}
	s := query.text_of(input)
	alloc := query.heap_allocator(h)
	doc, err := json.build(transmute([]u8)s, .Json, {budget = budget}, alloc)
	if err != nil {
		if b, ok := err.(tape.Exceeded); ok {
			if b.kind == .Memory {
				return query.NULL, query.fail(h, .Memory, .None)
			}
			query.clear_error(h)
			h.err = {kind = .Budget, budget = b.kind}
			return query.NULL, .Error
		}
		st := query.raise_text(h, "json decode failed")
		h.err.op = .Format
		h.err.sub = u8(query.Codec_Fault.Parse)
		return query.NULL, st
	}
	v, st := query.document_value(h, doc, owned = true)
	if st != .Ok {
		tape.destroy_document(&doc)
		return query.NULL, st
	}
	return v, .Ok
}

@(private = "file")
expect_eval_err_contains :: proc(
	t: ^testing.T,
	src: string,
	input_src: string,
	needle: string,
	opts := sq.Eval_Options{},
	loc := #caller_location,
) {
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	input: query.Value = query.NULL
	if input_src != "" {
		ok: bool
		input, ok = build_json_input(&h, input_src)
		testing.expect(t, ok, "failed to build input", loc = loc)
		if !ok { return }
	}
	defer query.release(&h, input)
	res := run_eval_src(t, src, &h, input, opts)
	defer release_result(&h, &res)
	testing.expect_value(t, res.status, query.Status.Error, loc = loc)
	if len(needle) > 0 {
		msg := query.text_of(h.err.a) if h.err.kind == .Raised && query.type_of(h.err.a) == .String else ""
		testing.expectf(t, strings.contains(msg, needle), "expected error containing %q, got %q (kind=%v)", needle, msg, h.err.kind, loc = loc)
	}
}

// ---------------------------------------------------------------------------
// 1. Lexing, raw delimiters, and compile error line:col remapping
// ---------------------------------------------------------------------------

@(test)
peg_lex_and_compile_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Balanced `~peg{...}` with strings, char classes (including `{}` and leading `]`/`^]`),
	// comments with `}`, regex terminals with `/` in char classes and `}`, and `@[...]` arrays.
	p := expect_ok(t, `
let g = ~peg{
	# comment with unbalanced } {
	root <- {
		a: 'raw''}quote',
		b: "esc\"}quote",
		c: [\]a-z{}]+,
		d: [^\]{}]+,
		e: ~r/[a/}]+{1,2}/i,
		f: @[ [0-9]+ ]
	}
};
type(g)
`)
	defer sq.destroy_program(p)
	testing.expect_value(t, len(p.pegs), 1)

	// Raw `#`-delimited `~peg#{...}#` and `~peg##{...}##` containing literal `}` and `}#`.
	expect_one(t, `
let g1 = ~peg#{
	blk <- '{' body: [^{}]+ '}'
}#;
let g2 = ~peg##{
	tag <- '}#' name: [a-z]+
}##;
[parse('{hi}', g1).body, parse('}#ok', g2).name]
`, `null`, `["hi","ok"]`)

	// Lexical errors for unterminated `~peg{`, `~peg#{`, string, class, and regex.
	expect_err_kind(t, `let g = ~peg{ a <- 'x'`, .Lexical)
	expect_err_kind(t, `let g = ~peg#{ a <- 'x' }`, .Lexical)
	expect_err_kind(t, `let g = ~peg##{ a <- 'x' }#`, .Lexical)
	expect_err_kind(t, `let g = ~peg{ a <- 'unterm }`, .Lexical)
	expect_err_kind(t, `let g = ~peg{ a <- "unterm }`, .Lexical)
	expect_err_kind(t, `let g = ~peg{ a <- [abc }`, .Lexical)
	expect_err_kind(t, `let g = ~peg{ a <- ~r/abc }`, .Lexical)

	// Empty grammar.
	expect_err_kind(t, `let g = ~peg{}; type(g)`, .Pattern)

	// Syntax error inside multi-line `~peg{...}` remaps exact `line:col` into `sq` source.
	{
		src := "let g = ~peg{\n  a <- 'ok'\n  b <- @@@\n};\ntype(g)"
		prog, errs := sq.compile(src, {}, context.allocator)
		testing.expect(t, prog == nil)
		testing.expect(t, len(errs) >= 1)
		if len(errs) >= 1 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Pattern)
			testing.expect_value(t, errs[0].line, 3)
			testing.expect_value(t, errs[0].col, 8)
		}
		sq.destroy_errors(errs, context.allocator)
		if prog != nil { sq.destroy_program(prog) }
	}

	// Direct left recursion -> `.Pattern` error with exact line.
	{
		src := "let g = ~peg{\n  expr <- expr '+' '1' / '1'\n};\ntype(g)"
		prog, errs := sq.compile(src, {}, context.allocator)
		testing.expect(t, prog == nil)
		testing.expect(t, len(errs) >= 1)
		if len(errs) >= 1 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Pattern)
			testing.expect_value(t, errs[0].line, 2)
			testing.expect(t, strings.contains(errs[0].message, "left-recursive"))
		}
		sq.destroy_errors(errs, context.allocator)
		if prog != nil { sq.destroy_program(prog) }
	}

	// Mutual left recursion -> `.Pattern` error.
	expect_err_kind(t, `let g = ~peg{ a <- b 'x'; b <- a 'y' / 'z' }; type(g)`, .Pattern)

	// Empty loop (nullable repetition body) -> `.Pattern` error.
	{
		src := "let g = ~peg{\n  a <- ('x'?)*\n};\ntype(g)"
		prog, errs := sq.compile(src, {}, context.allocator)
		testing.expect(t, prog == nil)
		testing.expect(t, len(errs) >= 1)
		if len(errs) >= 1 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Pattern)
			testing.expect_value(t, errs[0].line, 2)
		}
		sq.destroy_errors(errs, context.allocator)
		if prog != nil { sq.destroy_program(prog) }
	}

	// Unknown rule reference -> `.Pattern` error with remapped line.
	{
		src := "let g = ~peg{\n  a <- missing_rule\n};\ntype(g)"
		prog, errs := sq.compile(src, {}, context.allocator)
		testing.expect(t, prog == nil)
		testing.expect(t, len(errs) >= 1)
		if len(errs) >= 1 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Pattern)
			testing.expect_value(t, errs[0].line, 2)
			testing.expect(t, strings.contains(errs[0].message, "missing_rule"))
		}
		sq.destroy_errors(errs, context.allocator)
		if prog != nil { sq.destroy_program(prog) }
	}

	// Deduplication: identical `~peg` literals share one compiled entry.
	p_dup := expect_ok(t, `let a = ~peg{ r <- [0-9]+ :int }; let b = ~peg{ r <- [0-9]+ :int }; [parse('7', a), parse('8', b)]`)
	defer sq.destroy_program(p_dup)
	testing.expect_value(t, len(p_dup.pegs), 1)

	// Shared `scan_peg_literal` handles `\'` inside single-quoted PEG strings and POSIX `[:...:]` in `~r/.../`.
	expect_one(t, `
let g1 = ~peg{ r <- '\'' b; b <- '}' };
let g2 = ~peg{ r <- ~r/[[:alpha:]]+/ '}' };
[matches("'}", g1), matches('abc}', g2)]
`, `null`, `[true,true]`)
}

// ---------------------------------------------------------------------------
// 2. parse, try_parse, options, type(), raw(), and illegal grammar ops
// ---------------------------------------------------------------------------

@(test)
peg_parse_try_parse_and_value_model :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Basic parse, rule override, partial match, type(g) == "grammar", raw(parsed_root).
	expect_one(t, `
let g = ~peg{
	pair <- { key: ident, '=', val: num }
	ident := [a-z_][a-z0-9_]*
	num := [0-9]+ :int
};
let p = parse('port=8080', g);
let pp = parse('port=9000 trailing', g, { partial: true });
{
	kind: type(g),
	parsed: p,
	only_num: parse('42', g, { rule: 'num' }),
	partial_val: pp,
	partial_raw: raw(pp),
	raw_back: raw(p),
}
`, `null`, `{"kind":"grammar","parsed":{"key":"port","val":8080},"only_num":42,"partial_val":{"key":"port","val":9000},"partial_raw":"port=9000","raw_back":"port=8080"}`)

	// Partial match on plain scalar grammar: `raw(p)` returns only the matched span.
	expect_one(t, `
let g = ~peg{ w <- [a-z]+ };
let p = parse('hello world', g, { partial: true });
[p, raw(p)]
`, `null`, `["hello","hello"]`)

	// try_parse: returns value on match, absent on mismatch or absent input, auto-maps over sequences.
	expect_one(t, `
let g = ~peg{ pair <- { k: [a-z]+, '=', v: [0-9]+ :int } };
{
	ok: try_parse('a=1', g),
	miss: present(try_parse('nope', g)),
	fallback: try_parse('nope', g) ?? { k: 'none', v: 0 },
	from_absent: present(try_parse(absent, g)),
	mapped: [for x in try_parse(['a=1', 'bad', 'b=2'][*], g) where present(x) { yield x }],
}
`, `null`, `{"ok":{"k":"a","v":1},"miss":false,"fallback":{"k":"none","v":0},"from_absent":false,"mapped":[{"k":"a","v":1},{"k":"b","v":2}]}`)

	// Parse failure error names line, col, and furthest rule.
	expect_eval_err_contains(t, `
let g = ~peg{
	doc <- line '\n' line
	line <- [a-z]+ '=' num
	num := [0-9]+ :int
};
parse("a=1\nb=xyz", g)
`, `null`, "line 2, col 3")
	expect_eval_err_contains(t, `
let g = ~peg{
	doc <- line '\n' line
	line <- [a-z]+ '=' num
	num := [0-9]+ :int
};
parse("a=1\nb=xyz", g)
`, `null`, "num")

	// Option & argument validation errors (for both parse and try_parse).
	expect_eval_err_contains(t, `parse('abc', ~r/abc/)`, `null`, "PEG grammar")
	expect_eval_err_contains(t, `try_parse('abc', 'not_a_grammar')`, `null`, "PEG grammar")
	expect_eval_err_contains(t, `parse('abc', ~peg{ a <- 'abc' }, 123)`, `null`, "options must be an object")
	expect_eval_err_contains(t, `parse('abc', ~peg{ a <- 'abc' }, { bogus: true })`, `null`, "unknown parse option 'bogus'")
	expect_eval_err_contains(t, `try_parse('abc', ~peg{ a <- 'abc' }, { bogus: true })`, `null`, "unknown try_parse option 'bogus'")
	expect_eval_err_contains(t, `parse('abc', ~peg{ a <- 'abc' }, { rule: 'nope' })`, `null`, "unknown PEG rule 'nope'")
	expect_eval_err_contains(t, `try_parse('abc', ~peg{ a <- 'abc' }, { rule: 'nope' })`, `null`, "unknown PEG rule 'nope'")
	expect_eval_err_contains(t, `parse('abc', ~peg{ a <- 'abc' }, { rule: 1 })`, `null`, "option 'rule' must be a string")
	expect_eval_err_contains(t, `parse('abc', ~peg{ a <- 'abc' }, { partial: 'yes' })`, `null`, "option 'partial' must be a boolean")
	expect_eval_err_contains(t, `parse(absent, ~peg{ a <- 'abc' })`, `null`, "absent")
	expect_eval_err_contains(t, `parse(42, ~peg{ a <- '42' })`, `null`, "string")

	// Illegal operations on grammar handles are cleanly rejected.
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; g + 1`, `null`, "pattern")
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; g == g`, `null`, "pattern")
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; g < g`, `null`, "pattern")
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; [g]`, `null`, "pattern")
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; { a: g }`, `null`, "pattern")
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; to_string(g)`, `null`, "pattern")
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; regex_match('x', g)`, `null`, "PEG grammar")
	expect_eval_err_contains(t, `let g = ~peg{ a <- 'x' }; g`, `null`, "pattern")
}

// ---------------------------------------------------------------------------
// 3. matches() builtin & zero-alloc recognize fast path
// ---------------------------------------------------------------------------

@(test)
peg_matches_builtin :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_one(t, `
let semver = ~peg{
	ver <- [0-9]+ '.' [0-9]+ '.' [0-9]+
};
[
	matches('1.2.3', semver),
	matches('1.2.3-rc1', semver),
	matches('v1.2.3', semver),
	matches('1.2', semver),
	matches(123, semver),
	matches(null, semver),
	matches(true, semver),
	matches({}, semver),
	matches([], semver),
	matches(absent, semver),
	matches('42', ~peg{ n <- [0-9]+ }),
]
`, `null`, `[true,false,false,false,false,false,false,false,false,false,true]`)

	// Zero heap growth across repeated `matches(s, g)` evaluations reusing `sq.Run`.
	prog := expect_ok(t, `let g = ~peg{ ver <- [0-9]+ '.' [0-9]+ '.' [0-9]+ }; matches(input, g)`)
	defer sq.destroy_program(prog)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	run: sq.Run
	testing.expect(t, sq.run_init(&run, prog, context.allocator))
	defer sq.run_destroy(&run)

	sval, sst := query.text_value(&h, "12.34.56")
	testing.expect_value(t, sst, query.Status.Ok)
	defer query.release(&h, sval)

	// Warm up lazy scratch initialization once.
	sink: Test_Sink
	st := sq.eval_with_run(&run, &h, {input = sval}, test_sink, &sink)
	testing.expect_value(t, st, query.Status.Ok)
	for v in sink.vals { query.release(&h, v) }
	clear(&sink.vals)
	used_after_warmup := h.used

	// Repeat 50 times: zero net heap growth.
	for _ in 0 ..< 50 {
		st = sq.eval_with_run(&run, &h, {input = sval}, test_sink, &sink)
		testing.expect_value(t, st, query.Status.Ok)
		for v in sink.vals { query.release(&h, v) }
		clear(&sink.vals)
	}
	delete(sink.vals)
	testing.expect_value(t, h.used, used_after_warmup)
}

// ---------------------------------------------------------------------------
// 4. match arms: inline ~peg{...}, captures, optional captures, guards, or-patterns
// ---------------------------------------------------------------------------

@(test)
peg_match_arms :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Named captures, coerced captures, optional captures, guards, absent & non-string fallthrough.
	expect_one(t, `
def classify(x) = match x {
	absent -> 'was_absent',
	~peg{ r <- { method: ('GET' / 'POST'), ' ', path: [^ ]+, (' ' code: [0-9]+ :int)? } } if present(code) and code >= 500 -> f'err:{method}:{path}:{code}',
	~peg{ r <- { method: ('GET' / 'POST'), ' ', path: [^ ]+, (' ' code: [0-9]+ :int)? } } -> f'ok:{method}:{path}:{code ?? 0}',
	~peg{ r <- 'PING' } -> 'pong',
	_ -> 'other',
};
[
	classify('GET /health 200'),
	classify('POST /pay 503'),
	classify('GET /ping'),
	classify('PING'),
	classify('unknown'),
	classify(42),
	classify(absent),
]
`, `null`, `["ok:GET:/health:200","err:POST:/pay:503","ok:GET:/ping:0","pong","other","other","was_absent"]`)

	// `or`-patterns with matching capture sets (PEG or PEG, and PEG or Regex).
	expect_one(t, `
def parse_id(s) = match s {
	~peg{ a <- { id: [0-9]+ :int } } or ~peg{ b <- 'id:' id: [0-9]+ :int } -> id,
	_ -> -1,
};
def parse_tag(s) = match s {
	~peg{ a <- { tag: [a-z]+ } } or ~r/^#(?<tag>[a-z]+)$/ -> tag,
	_ -> 'none',
};
[parse_id('42'), parse_id('id:99'), parse_id('bad'), parse_tag('alpha'), parse_tag('#beta')]
`, `null`, `[42,99,-1,"alpha","beta"]`)

	// Nested `~p{ ... }` containing a `~peg{...}` leaf pattern.
	expect_one(t, `
let p = ~p{ status: ~peg{ s <- '2' [0-9][0-9] } };
[matches({ status: '200' }, p), matches({ status: '404' }, p), matches({ status: 200 }, p)]
`, `null`, `[true,false,false]`)

	// Compile-time check: mismatched capture sets in `or`-pattern rejected.
	expect_err_kind(t, `
match input {
	~peg{ a <- { x: [a-z]+ } } or ~peg{ b <- { y: [a-z]+ } } -> x,
	_ -> null,
}
`, .Pattern)

	// Compile-time check: shadowing policy enforced on PEG match arm captures.
	{
		prog, errs := sq.compile(`
match input {
	~peg{ a <- { count: [0-9]+ :int } } -> count,
	_ -> 0,
}
`, {shadow_policy = .Enforce}, context.allocator)
		testing.expect(t, prog == nil)
		testing.expect(t, len(errs) >= 1)
		if len(errs) >= 1 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Scope)
		}
		sq.destroy_errors(errs, context.allocator)
		if prog != nil { sq.destroy_program(prog) }
	}
}

// ---------------------------------------------------------------------------
// 5. search() integration: strings, raw(input), trees, FIRST-skip, overlap, loc()
// ---------------------------------------------------------------------------

@(test)
peg_search_integration :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Plain string search with `let`-bound grammar, `captures`, `offset`, `length`, `max_matches`.
	expect_one(t, `
let kv = ~peg{ pair <- { k: [a-z]+, '=', v: [0-9]+ :int } };
let hits = [for m in search('noise foo=12 bar=345 baz=6', kv) {
	yield { kind: m.kind, v: m.value, cap_k: m.captures.k, cap_v: m.captures.v, off: m.offset, len: m.length }
}];
let capped = count(search('foo=1 bar=2 baz=3', kv, { max_matches: 2 }));
{ hits, capped }
`, `null`, `{"hits":[{"kind":"text","v":{"k":"foo","v":12},"cap_k":"foo","cap_v":12,"off":6,"len":6},{"kind":"text","v":{"k":"bar","v":345},"cap_k":"bar","cap_v":345,"off":13,"len":7},{"kind":"text","v":{"k":"baz","v":6},"cap_k":"baz","cap_v":6,"off":21,"len":5}],"capped":2}`)

	// Overlap & non-object parsed values (captures is `{}`).
	expect_one(t, `
let pair2 = ~peg{ p <- [a-z][a-z] };
let hits = [for m in search('abcd', pair2, { overlap: true }) {
	yield { v: m.value, off: m.offset, caps: m.captures }
}];
hits
`, `null`, `[{"v":"ab","off":0,"caps":{}},{"v":"bc","off":1,"caps":{}},{"v":"cd","off":2,"caps":{}}]`)

	// Zero-width nullable match terminates cleanly without infinite loop.
	expect_one(t, `
let opt_a = ~peg{ r <- 'a'? };
count(search('ba', opt_a, { max_matches: 10 }))
`, `null`, `3`)

	// `search(raw(input), g)` with accurate `m.loc`, `raw(m.value)` scoped to matched span,
	// AND `loc()` on subnodes INSIDE `m.value`!
	raw_doc := "header line\n  item alpha=10\n\n  item beta=20\n"
	expect_one(t, `
let item_g = ~peg{
	item <- { 'item ', name: [a-z]+, '=', val: [0-9]+ :int }
};
[for m in search(raw(input), item_g) {
	yield {
		name: m.value.name,
		val: m.value.val,
		raw_hit: raw(m.value),
		hit_line: m.loc.line,
		hit_col: m.loc.column,
		hit_file: m.loc.file,
		val_line: loc(m.value.val).line,
		val_col: loc(m.value.val).column,
	}
}]
`, `null`, `[{"name":"alpha","val":10,"raw_hit":"item alpha=10","hit_line":2,"hit_col":3,"hit_file":"items.txt","val_line":2,"val_col":14},{"name":"beta","val":20,"raw_hit":"item beta=20","hit_line":4,"hit_col":3,"hit_file":"items.txt","val_line":4,"val_col":13}]`,
		{raw_source = raw_doc, source_file = "items.txt"})

	// UTF-8 multibyte text search skips non-ASCII characters by codepoint cleanly.
	expect_one(t, `
let kv = ~peg{ pair <- { k: [a-z]+, '=', v: [0-9]+ :int } };
[for m in search('héllo 世界 a=1 café b=2', kv) { yield { k: m.value.k, v: m.value.v, off: m.offset } }]
`, `null`, `[{"k":"a","v":1,"off":9},{"k":"b","v":2,"off":18}]`)

	// Document tree search (text mode on JSON string leaves + tree mode with `{ scope: 'tree' }`).
	expect_one(t, `
let kv = ~peg{ pair <- { k: [a-z]+, '=', v: [0-9]+ :int } };
let text_hits = [for m in search(input, kv) { yield { path: m.path, k: m.value.k, v: m.value.v } }];
let tree_hits = [for m in search(input, kv, { scope: 'tree' }) { yield { path: m.path, caps: m.captures } }];
{ text_hits, tree_hits }
`, `{"a": "x=1 and y=2", "b": "z=3"}`,
		`{"text_hits":[{"path":["a"],"k":"x","v":1},{"path":["a"],"k":"y","v":2},{"path":["b"],"k":"z","v":3}],"tree_hits":[{"path":["b"],"caps":{"k":"z","v":3}}]}`)
}

// ---------------------------------------------------------------------------
// 6. Real-world grammars: nginx, S-expressions, git diff, logs + decode('json')
// ---------------------------------------------------------------------------

@(test)
peg_real_world_grammars :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// (a) Nested nginx config with `~peg#{...}#`, `~p{}`, `loc(d).line`, `raw(cfg)`.
	nginx_src := strings.trim_left(`
server {
    listen 80;
    location /api {
        proxy_pass http://backend:8080;
    }
    location /static {
        root /var/www;
    }
}
`, "\n")
	expect_one(t, `
let nginx = ~peg##{
	%skip     := ([ \t\r\n] / '#' [^\n]*)+
	file      <- @[ stmt* ] !.
	stmt      <- block / directive
	block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
	directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
	ident     := [a-zA-Z_][a-zA-Z0-9_-]*
	arg       <- num / bool_kw / quoted / bare
	num       := [0-9]+ ![^ \t\r\n;{}#"] :int
	bool_kw   := ('on' / 'off') ![^ \t\r\n;{}#"] :bool
	quoted    := '"' <~r/(?:[^"\\]|\\.)*/> '"'
	bare      := [^ \t\r\n;{}#"]+
}##;
let cfg = parse(raw(input), nginx);
let proxies = [for srv in cfg[*] where matches(srv, ~p{ kind: 'block', name: 'server' }) {
	for loc_blk in srv.body[*] where loc_blk.name == 'location' {
		for d in loc_blk.body[*] where d.name == 'proxy_pass' {
			yield {
				route:  loc_blk.args[0],
				target: d.args[0],
				line:   loc(d).line,
			}
		}
	}
}];
{ proxies, raw_matches: raw(cfg) == raw(input) }
`, `null`, `{"proxies":[{"route":"/api","target":"http://backend:8080","line":4}],"raw_matches":true}`,
		{raw_source = nginx_src, source_file = "nginx.conf"})

	// (b) Recursive S-expressions parsed and queried (non-recursive sq expressions).
	expect_one(t, `
let sexp = ~peg{
	%skip := ([ \t\r\n] / ';' [^\n]*)+
	expr  <- list / num / str / bool / sym
	list  <- '(' @[ expr* ] ')'
	num   := '-'? [0-9]+ ('.' [0-9]+)? :float
	str   := '"' <~r/(?:[^"\\]|\\.)*/> '"'
	bool  := ('#t' / '#f')
	sym   := [^() \t\r\n";]+
};
let tree = parse('(+ 10 (* 3 4))', sexp);
match tree {
	['+', a, ['*', b, c]] -> a + b * c,
	_ -> null,
}
`, `null`, `22`)

	// (c) Multi-line unified git diff with hunks, line counts, and `loc(hunk).line`.
	diff_src := strings.trim_left(`
diff --git a/app.go b/app.go
--- a/app.go
+++ b/app.go
@@ -1,3 +1,4 @@
 line1
-old
+new1
+new2
 line3
`, "\n")
	expect_one(t, `
let git_diff = ~peg{
	diff      <- @[ file_blk+ ] !.
	file_blk  <- {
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
};
let files = parse(raw(input), git_diff);
[group f in files[*] by path = f.new into fs {
	let adds = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == '+' { yield l } } });
	let dels = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == '-' { yield l } } });
	yield { path, adds, dels, first_hunk_line: loc(first(fs).hunks[0]).line }
}]
`, `null`, `[{"path":"b/app.go","adds":2,"dels":1,"first_hunk_line":4}]`,
		{raw_source = diff_src, source_file = "patch.diff"})

	// (d) Multi-line log with embedded JSON payload decoded via `decode(m.value.payload, 'json')`.
	log_src := strings.trim_left(`
2026-01-01T10:00:00Z INFO startup {"port":8080,"tls":true}
2026-01-01T10:00:01Z ERROR crash {"code":500,"nested":{"ok":false}}
`, "\n")
	host := query.Embed_Host{decode = peg_json_decode_hook}
	expect_one(t, `
let log_entry = ~peg{
	entry    <- { ts: ~r/\d{4}-\d{2}-\d{2}T\S+/, ' ', level: [A-Z]+, ' ', msg: <[^\n{]+>, payload: json_obj? }
	json_obj := '{' ([^{}] / json_obj)* '}'
};
[for m in search(raw(input), log_entry) {
	yield {
		ts: m.value.ts,
		level: m.value.level,
		data: decode(m.value.payload, 'json'),
		line: m.loc.line,
	}
}]
`, `null`,
		`[{"ts":"2026-01-01T10:00:00Z","level":"INFO","data":{"port":8080,"tls":true},"line":1},{"ts":"2026-01-01T10:00:01Z","level":"ERROR","data":{"code":500,"nested":{"ok":false}},"line":2}]`,
		{raw_source = log_src, source_file = "app.log", host = &host})
}

// ---------------------------------------------------------------------------
// 7. check { assert on d: ... } findings & JSON origin propagation
// ---------------------------------------------------------------------------

@(test)
peg_check_findings_and_provenance :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `check` block with `assert on d:` over a PEG-parsed document emits exact line/col findings.
	nginx_src := strings.trim_left(`
server {
    listen 80;
    proxy_pass http://insecure;
}
`, "\n")
	check_src := `
let nginx = ~peg##{
	%skip     := ([ \t\r\n] / '#' [^\n]*)+
	file      <- @[ stmt* ] !.
	stmt      <- block / directive
	block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
	directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
	ident     := [a-zA-Z_][a-zA-Z0-9_-]*
	arg       := [^ \t\r\n;{}#"]+
}##;
let cfg = parse(raw(input), nginx);
check {
	for srv in cfg[*] where srv.name == 'server' {
		for d in srv.body[*] where d.name == 'proxy_pass' {
			assert on d: starts_with(d.args[0], 'https://') else 'proxy_pass must use https'
		}
	}
}
`
	prog := expect_ok(t, check_src)
	defer sq.destroy_program(prog)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	findings, st := sq.eval_check(prog, &h, {raw_source = nginx_src, source_file = "site.conf"}, context.allocator)
	defer sq.destroy_findings(findings, context.allocator)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect_value(t, len(findings), 1)
	if len(findings) == 1 {
		testing.expect_value(t, findings[0].severity, sq.Check_Severity.Error)
		testing.expect_value(t, findings[0].message, "proxy_pass must use https")
		testing.expect(t, findings[0].has_loc)
		testing.expect_value(t, findings[0].line, 3)
		testing.expect_value(t, findings[0].col, 5)
		testing.expect_value(t, findings[0].format, "peg")
		testing.expect_value(t, findings[0].file, "site.conf")
	}

	// Origin propagation when parsing a JSON string field (exact column inside quotes, not opening `"`).
	expect_one(t, `
let g = ~peg{ pair <- { k: [a-z]+, '=', v: [0-9]+ :int } };
let p = parse(input.msg, g);
{ k: p.k, v: p.v, line: loc(p.v).line }
`, "{\n  \"msg\": \"port=8080\"\n}", `{"k":"port","v":8080,"line":2}`)

	expect_one(t, `
let g = ~peg{ entry <- { lvl: [A-Z]+, ' ', code: [0-9]+ :int } };
let p = parse(input.msg, g);
{ lvl_col: loc(p.lvl).column, code_col: loc(p.code).column }
`, `{"msg": "ERR 500"}`, `{"lvl_col":10,"code_col":14}`)

	expect_eval_err_contains(t, `
let g = ~peg{ entry <- { lvl: [A-Z]+, ' ', code: [0-9]+ :int } };
parse(input.msg, g)
`, `{"msg": "ERR xyz"}`, "line 1, col 14")

	// Reusable `sq.Run` in `eval_check_with_run` produces identical findings with zero state bleed.
	{
		run: sq.Run
		testing.expect(t, sq.run_init(&run, prog, context.allocator))
		defer sq.run_destroy(&run)
		for _ in 0 ..< 3 {
			rf, rst := sq.eval_check_with_run(&run, &h, {raw_source = nginx_src, source_file = "site.conf"}, context.allocator)
			testing.expect_value(t, rst, query.Status.Ok)
			testing.expect_value(t, len(rf), 1)
			if len(rf) == 1 {
				testing.expect_value(t, rf[0].line, 3)
				testing.expect_value(t, rf[0].col, 5)
			}
			sq.destroy_findings(rf, context.allocator)
		}
	}
}

// ---------------------------------------------------------------------------
// 8. Planner assertions: raw_only, .Partial demand, zero PEG serial_why
// ---------------------------------------------------------------------------

@(test)
peg_planner_assertions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `program_raw_only` for parse / try_parse / matches / search over `raw(input)`.
	raw_cases := []string{
		`let g = ~peg{ r <- [a-z]+ }; parse(raw(input), g)`,
		`let g = ~peg{ r <- [a-z]+ }; try_parse(raw(input), g)`,
		`let g = ~peg{ r <- [a-z]+ }; matches(raw(input), g)`,
		`let g = ~peg{ r <- [a-z]+ }; search(raw(input), g)`,
	}
	for src in raw_cases {
		prog, plan := plan_of(t, src)
		testing.expectf(t, sq.program_raw_only(prog), "expected program_raw_only for %s", src)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect_value(t, plan.main.facts, true)
		testing.expect(t, path_with_grain(plan.main.paths, nil, .Exists))
		testing.expect_value(t, len(plan.serial_why), 0)
		destroy_plan_prog(prog, &plan)
	}

	// Framed `inputs`: keeps `.Partial` demand `[.msg]` and adds zero PEG serial blockers.
	{
		prog, plan := plan_of(t, `
let g = ~peg{ log <- { status: [0-9]+ :int } };
for r in inputs { let p = parse(r.msg, g); yield p.status }
`)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect_value(t, plan.main.facts, false)
		testing.expect_value(t, len(plan.main.paths), 1)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("msg")}))
		testing.expect(t, !has_serial(&plan, "parse"))
		destroy_plan_prog(prog, &plan)
	}

	// Per-record `input` and array `for r in input`: `.Partial` demand and empty `serial_why` (parallel-eligible).
	{
		prog, plan := plan_of(t, `
let g = ~peg{ log <- { status: [0-9]+ :int } };
parse(input.msg, g).status
`)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect_value(t, plan.main.facts, false)
		testing.expect_value(t, len(plan.main.paths), 1)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.Name("msg")}))
		testing.expect_value(t, len(plan.serial_why), 0)
		destroy_plan_prog(prog, &plan)
	}
	{
		prog, plan := plan_of(t, `
let g = ~peg{ log <- { status: [0-9]+ :int } };
for r in input { let p = parse(r.msg, g); yield p.status }
`)
		testing.expect_value(t, plan.main.mode, query.Demand_Mode.Partial)
		testing.expect(t, has_path(plan.main.paths, []tape.Step{tape.All{}, tape.Name("msg")}))
		testing.expect_value(t, len(plan.serial_why), 0)
		destroy_plan_prog(prog, &plan)
	}
}

// ---------------------------------------------------------------------------
// 9. Budget enforcement: max_steps, max_memory, max_depth
// ---------------------------------------------------------------------------

@(test)
peg_budget_enforcement :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. max_steps (both parse and try_parse propagate fatal .Budget / .Steps).
	for fn_name in ([]string{"parse", "try_parse"}) {
		src := strings.concatenate({`let g = ~peg{ r <- ([a-z] / [0-9])+ }; `, fn_name, `(input, g)`})
		defer delete(src)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		big := strings.repeat("a", 4096)
		defer delete(big)
		inp, ist := query.text_value(&h, big)
		testing.expect_value(t, ist, query.Status.Ok)
		defer query.release(&h, inp)
		budget := query.step_budget_init(200, nil)
		res := run_eval_src(t, src, &h, inp, {steps = &budget})
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Error)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
		testing.expect_value(t, res.err_budget, tape.Budget_Kind.Steps)
	}

	// 2. max_depth (both parse and try_parse propagate fatal .Depth).
	for fn_name in ([]string{"parse", "try_parse"}) {
		src := strings.concatenate({`let g = ~peg{ expr <- '(' @[ expr ] ')' / 'x' }; `, fn_name, `(input, g)`})
		defer delete(src)
		h: query.Heap
		query.heap_init(&h, context.allocator, depth = 8)
		defer query.heap_destroy(&h)
		deep := "(((((((((((((((x)))))))))))))))"
		inp, ist := query.text_value(&h, deep)
		testing.expect_value(t, ist, query.Status.Ok)
		defer query.release(&h, inp)
		res := run_eval_src(t, src, &h, inp)
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Error)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Depth)
	}

	// 3. max_memory (both parse and try_parse propagate fatal .Memory).
	for fn_name in ([]string{"parse", "try_parse"}) {
		src := strings.concatenate({`let g = ~peg{ r <- @[ (<[a-z]> ',')* <[a-z]> ] }; `, fn_name, `(input, g)`})
		defer delete(src)
		h: query.Heap
		query.heap_init(&h, context.allocator, memory_limit = 4096)
		defer query.heap_destroy(&h)
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		for i in 0 ..< 512 {
			if i > 0 { strings.write_byte(&b, ',') }
			strings.write_byte(&b, 'a')
		}
		// Borrowed string so input itself does not exhaust the heap before `parse` runs.
		inp := query.text_borrowed(strings.to_string(b))
		res := run_eval_src(t, src, &h, inp)
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Error)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Memory)
	}

	// 4. max_nodes enforced across parse, try_parse, match, and search.
	for src in ([]string{
		`let g = ~peg{ %skip := ' '+; a <- @[ num* ]; num := [0-9]+ }; parse(input, g)`,
		`let g = ~peg{ %skip := ' '+; a <- @[ num* ]; num := [0-9]+ }; try_parse(input, g)`,
		`match input { ~peg{ %skip := ' '+; a <- { items: @[ num* ] }; num := [0-9]+ } -> items, _ -> [] }`,
		`[search(input, ~peg{ %skip := ' '+; a <- @[ num+ ]; num := [0-9]+ })]`,
	}) {
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp := query.text_borrowed("1 2 3 4 5 6 7 8 9 10")
		res := run_eval_src(t, src, &h, inp, {max_nodes = 3})
		defer release_result(&h, &res)
		testing.expectf(t, res.status == .Error, "expected budget error for %s", src)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
		testing.expect_value(t, res.err_budget, tape.Budget_Kind.Nodes)
	}

	// 5. FIRST-skip loop in PEG search charges step budget / cancel on large non-matching input.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		big := strings.repeat("a", 65536)
		defer delete(big)
		inp := query.text_borrowed(big)
		budget := query.step_budget_init(5, nil)
		res := run_eval_src(t, `[search(input, ~peg{ z <- 'z' })]`, &h, inp, {steps = &budget})
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Error)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
		testing.expect_value(t, res.err_budget, tape.Budget_Kind.Steps)
	}
}

@(test)
peg_regressions_r2 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// P0-1: Empty 0-byte input with `has_raw_source = true` returns `""` from `raw(input)`.
	expect_one(t, `parse(raw(input), ~peg{ f <- @[ [a-z]+ * ] !. })`, `null`, `[]`, {raw_source = "", has_raw_source = true})
	expect_one(t, `[search(raw(input), ~peg{ a <- 'x' })]`, `null`, `[]`, {raw_source = "", has_raw_source = true})
	{
		prog := expect_ok(t, `let f = parse(raw(input), ~peg{ f <- @[ [a-z]+ * ] !. }); check { assert count(f) == 0 }`)
		defer sq.destroy_program(prog)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		findings, st := sq.eval_check(prog, &h, {raw_source = "", has_raw_source = true, source_file = "empty.txt"}, context.allocator)
		defer sq.destroy_findings(findings, context.allocator)
		testing.expect_value(t, st, query.Status.Ok)
		testing.expect_value(t, len(findings), 0)
	}

	// P0-2: Anchors/lookbehind in PEG `~r/.../` terminals during `search()` and exact `raw(m.value)` slice.
	expect_one(t, `[for m in search('barfoo', ~peg{ bol <- ~r/^foo/ }) { yield m.value }]`, `null`, `[]`)
	expect_one(t, `[for m in search('barfoo', ~peg{ w <- ~r/\bfoo\b/ }) { yield m.value }]`, `null`, `[]`)
	expect_one(t, `[for m in search('ab', ~peg{ x <- ~r/(?<=a)b/ }) { yield m.value }]`, `null`, `["b"]`)
	expect_one(t, `[for m in search('prefix key=42 suffix', ~peg{ p <- { k: [a-z]+, '=', v: [0-9]+ :int } }) { yield { raw: raw(m.value), k: m.value.k, v: m.value.v, off: m.offset, len: m.length } }]`,
		`null`, `[{"raw":"key=42","k":"key","v":42,"off":7,"len":6}]`)

	// P1-3: YAML block scalar (`.` Literal `|` and Folded `>`, plus leading blank line) provenance.
	{
		yaml_src := "apiVersion: v1\nkind: ConfigMap\ndata:\n  nginx.conf: |\n    server {\n      listen 80;\n      proxy_pass http://insecure;\n    }\n"
		doc, yerr := yaml.build(transmute([]u8)yaml_src, .Yaml_1_2, {}, context.allocator)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, ist := query.document_value(&h, doc, owned = false)
		testing.expect_value(t, ist, query.Status.Ok)
		defer query.release(&h, inp)

		check_src := `
let nginx = ~peg##{
	%skip     := ([ \t\r\n] / '#' [^\n]*)+
	file      <- @[ stmt* ] !.
	stmt      <- block / directive
	block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
	directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
	ident     := [a-zA-Z_][a-zA-Z0-9_-]*
	arg       := [^\s;{}#"]+
}##;
let cfg = parse(input.data['nginx.conf'], nginx);
check {
	for srv in cfg[*] where srv.name == 'server' {
		for d in srv.body[*] where d.name == 'proxy_pass' {
			assert on d: starts_with(d.args[0], 'https://') else 'proxy_pass must use https'
		}
	}
}`
		prog := expect_ok(t, check_src)
		defer sq.destroy_program(prog)
		findings, fst := sq.eval_check(prog, &h, {input = inp, raw_source = yaml_src, has_raw_source = true, source_file = "cm.yaml"}, context.allocator)
		defer sq.destroy_findings(findings, context.allocator)
		testing.expect_value(t, fst, query.Status.Ok)
		testing.expect_value(t, len(findings), 1)
		if len(findings) == 1 {
			testing.expect_value(t, findings[0].line, 7)
			testing.expect_value(t, findings[0].col, 7)
		}

		// Also verify first line of block scalar reports exact line 5, col 5.
		res := run_eval_src(t, `let g = ~peg{ s <- 'server' [^\n]* }; let p = parse(input.data['nginx.conf'], g, { partial: true }); { line: loc(p).line, col: loc(p).column }`, &h, inp)
		defer release_result(&h, &res)
		expect_json_values(t, &h, &res, {`{"line":5,"col":5}`})
	}
	{
		// Leading blank line in YAML literal block: "hello" is on YAML line 3.
		yaml_blank := "key: |\n\n  hello\n"
		doc, yerr := yaml.build(transmute([]u8)yaml_blank, .Yaml_1_2, {}, context.allocator)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy_document(&doc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, ist := query.document_value(&h, doc, owned = false)
		testing.expect_value(t, ist, query.Status.Ok)
		defer query.release(&h, inp)

		res := run_eval_src(t, `let g = ~peg{ %skip := [ \t\r\n]+; doc <- { w: [a-z]+ } }; let p = parse(input.key, g); loc(p.w).line`, &h, inp)
		defer release_result(&h, &res)
		expect_json_values(t, &h, &res, {`3`})
	}

	// P1-6: `match` `.Int`/`.Float` arms do NOT leak `SQ_PATTERN_MARK` integer encoding.
	expect_one(t, `let g = ~peg{ r <- 'a' }; match g { 8589934592 -> 'leaked', _ -> 'ok' }`, `null`, `"ok"`)
	expect_one(t, `let g = ~peg{ r <- 'a' }; match g { 8589934592.0 -> 'leaked', _ -> 'ok' }`, `null`, `"ok"`)

	// P2-9: `search(raw(parsed_block), inner_g)` preserves outer PEG document's `origin` line/offset.
	{
		src_txt := "header line\nblock {\n  target = 42;\n}\n"
		expect_one(t, `
let outer_g = ~peg{ blk <- 'block {' [^{}]+ '}' };
let inner_g = ~peg{ kv <- { k: 'target', ' = ', v: [0-9]+ :int } };
let hit = first(search(raw(input), outer_g));
let inner = first(search(raw(hit.value), inner_g));
{ line: inner.loc.line, col: inner.loc.column, v_line: loc(inner.value.v).line, v_col: loc(inner.value.v).column }
`, `null`, `{"line":3,"col":3,"v_line":3,"v_col":12}`, {raw_source = src_txt, has_raw_source = true, source_file = "cfg.txt"})
	}
}

@(test)
peg_number_spelling_provenance_and_builtins :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. PEG `.Number` spelling: float arithmetic, scientific notation, const floats, and `plain(parse(...))`.
	expect_one(t, `
let g = ~peg{ n := [+-]? [0-9]+ ('.' [0-9]+)? ([eE] [+-]? [0-9]+)? :float };
parse('-3.5e2', g) + 1
`, `null`, `-349`)

	expect_one(t, `
let g = ~peg{
	%skip := [ \t]+
	file  <- @[ row+ ] !.
	row   <- { name: word, port: uint, ratio: flt, ok: flag, ver = 2.5 } '\n'?
	word  := [a-z]+
	uint  := [0-9]+ :int
	flt   := [0-9]+ '.' [0-9]+ :float
	flag  := ('true' / 'false') :bool
};
plain(parse("api 8080 0.75 true\nworker 9090 1.0 false", g))
`, `null`, `[{"name":"api","port":8080,"ratio":0.75,"ok":true,"ver":2.5},{"name":"worker","port":9090,"ratio":1,"ok":false,"ver":2.5}]`)

	// 2. `Program.uses_provenance` flag tracks provenance consumers (`loc`, `facts`, `search`, `raw`, `check`).
	{
		p_plain := expect_ok(t, `let g = ~peg{ r <- { v: [0-9]+ :int } }; parse(input.msg, g).v`)
		defer sq.destroy_program(p_plain)
		testing.expect_value(t, p_plain.uses_provenance, false)

		for src in ([]string{
			`let g = ~peg{ r <- { v: [0-9]+ :int } }; loc(parse(input.msg, g).v)`,
			`let g = ~peg{ r <- { v: [0-9]+ :int } }; raw(parse(input.msg, g))`,
			`let g = ~peg{ r <- { v: [0-9]+ :int } }; [search(input.msg, g)]`,
			`let g = ~peg{ r <- { v: [0-9]+ :int } }; facts(parse(input.msg, g))`,
			`let g = ~peg{ r <- { v: [0-9]+ :int } }; let p = parse(input.msg, g); check { assert on p: p.v > 0 }`,
		}) {
			p := expect_ok(t, src)
			testing.expectf(t, p.uses_provenance, "expected uses_provenance=true for %s", src)
			sq.destroy_program(p)
		}
	}

	// Lazy origin computation on `.No_Match` error even when `uses_provenance == false`.
	expect_eval_err_contains(t, `
let g = ~peg{ entry <- { lvl: [A-Z]+, ' ', code: [0-9]+ :int } };
parse(input.msg, g)
`, `{"msg": "ERR xyz"}`, "line 1, col 14")

	// Amortized `Run.origin_lines` cache across multi-record NDJSON sharing one `doc.src`.
	{
		ndjson := "{\"msg\":\"a=1\"}\n{\"msg\":\"b=22\"}\n{\"msg\":\"c=333\"}\n"
		nd_bytes := transmute([]u8)ndjson
		prog := expect_ok(t, `let g = ~peg{ p <- { k: [a-z]+, '=', v: [0-9]+ :int } }; let r = parse(input.msg, g); { k: r.k, v: r.v, line: loc(r.v).line, col: loc(r.v).column }`)
		defer sq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		run: sq.Run
		testing.expect(t, sq.run_init(&run, prog, context.allocator))
		defer sq.run_destroy(&run)

		// Build three separate Documents referencing the SAME backing `nd_bytes` slice (as `records_serial` does).
		offsets := [3][2]int{{0, 13}, {14, 28}, {29, 44}}
		want := [3]string{
			`{"k":"a","v":1,"line":1,"col":11}`,
			`{"k":"b","v":22,"line":2,"col":11}`,
			`{"k":"c","v":333,"line":3,"col":11}`,
		}
		for rec, i in offsets {
			doc, derr := json.build(nd_bytes[rec[0]:rec[1]], .Json, {}, context.allocator)
			testing.expect_value(t, derr, nil)
			defer tape.destroy_document(&doc)
			// Rebase nodes onto the full `nd_bytes` slice to mirror framed `records_serial` layout.
			doc.src = nd_bytes
			for &n in doc.nodes { n.lo += u64(rec[0]) }

			inp, ist := query.document_value(&h, doc, owned = false)
			testing.expect_value(t, ist, query.Status.Ok)
			defer query.release(&h, inp)

			sink: Test_Sink
			st := sq.eval_with_run(&run, &h, {input = inp}, test_sink, &sink)
			res := Test_Result{vals = sink.vals, status = st}
			defer release_result(&h, &res)
			expect_json_values(t, &h, &res, {want[i]})
		}
	}

	// 3. Reject `{ rule: '%skip' }` as an entry rule for both `parse` and `try_parse`.
	expect_eval_err_contains(t, `let g = ~peg{ %skip := ' '+; a <- 'x' }; parse(' ', g, { rule: '%skip' })`, `null`, "cannot use '%skip' as a parse entry rule")
	expect_eval_err_contains(t, `let g = ~peg{ %skip := ' '+; a <- 'x' }; try_parse(' ', g, { rule: '%skip' })`, `null`, "cannot use '%skip' as a parse entry rule")

	// 4. `search()` PEG hits/nodes count cumulatively against `--max-nodes`.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp := query.text_borrowed("a b c d e f")
		res := run_eval_src(t, `[search(input, ~peg{ w <- [a-z]+ })]`, &h, inp, {max_nodes = 3})
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Error)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
		testing.expect_value(t, res.err_budget, tape.Budget_Kind.Nodes)
	}
	{
		// Exactly 3 single-node hits fits within `max_nodes = 3`.
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp := query.text_borrowed("a b c")
		res := run_eval_src(t, `[for m in search(input, ~peg{ w <- [a-z]+ }) { yield m.value }]`, &h, inp, {max_nodes = 3})
		defer release_result(&h, &res)
		expect_json_values(t, &h, &res, {`["a","b","c"]`})
	}
	{
		// Cumulative node cap also applies across multiple leaves in tree search.
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, ok := build_json_input(&h, `{"a":"x y","b":"z w"}`)
		testing.expect(t, ok)
		defer query.release(&h, inp)
		res := run_eval_src(t, `[search(input, ~peg{ w <- [a-z]+ })]`, &h, inp, {max_nodes = 3})
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Error)
		testing.expect_value(t, res.err_kind, query.Error_Kind.Budget)
		testing.expect_value(t, res.err_budget, tape.Budget_Kind.Nodes)
	}

	// 5. `decode()` propagates scalar `absent` cleanly (matching auto-mapped sequences).
	{
		host := query.Embed_Host{decode = peg_json_decode_hook}
		expect_one(t, `
let g = ~peg{
	r   <- { 'OK ', payload: obj }
	obj := '{' [^{}]* '}'
};
{
	scalar_absent: present(decode(try_parse("bad", g).payload, "json")),
	scalar_default: decode(try_parse("bad", g).payload, "json") ?? { fallback: true },
	scalar_ok: decode(try_parse('OK {"x":1}', g).payload, "json"),
	seq_absent: collect(decode(try_parse(["bad"][*], g).payload, "json")),
}
`, `null`, `{"scalar_absent":false,"scalar_default":{"fallback":true},"scalar_ok":{"x":1},"seq_absent":[]}`, {host = &host})
	}

	// 6. Negative lookahead `!e` / `!.` error column matches `&e` (predicate start, not +1).
	expect_eval_err_contains(t, `parse('ab', ~peg{ a <- 'a' !'b' })`, `null`, "line 1, col 2")
	expect_eval_err_contains(t, `parse('abc', ~peg{ doc <- 'ab' !. })`, `null`, "line 1, col 3")
	expect_eval_err_contains(t, `parse('ab', ~peg{ a <- 'a' &'c' })`, `null`, "line 1, col 2")

	// 7. Origin-less / computed strings and `-n` (`<null>`) do not fabricate file provenance,
	//    while `raw(input)` and document fields preserve exact `loc()`.
	{
		expect_one(t, `
let g = ~peg{ n := [0-9]+ :int };
{
	computed: present(loc(parse("5" + "00", g))),
	literal: present(loc(parse("42", g))),
	via_raw_syn: present(loc(parse(raw(parse("5" + "00", g)), g))),
	via_search: present(loc(first(search("5" + "00", g)).value)),
	via_match: present(match ("5" + "00") { ~peg{ r <- { v: [0-9]+ :int } } -> loc(v), _ -> absent }),
	from_field: loc(parse(input.msg, g)),
}
`, `{"msg": "500"}`,
			`{"computed":false,"literal":false,"via_raw_syn":false,"via_search":false,"via_match":false,"from_field":{"offset":9,"line":1,"column":10,"format":"peg","file":"in.json"}}`,
			{source_file = "in.json"})

		expect_one(t, `
let g = ~peg{ n := [0-9]+ :int };
loc(parse(raw(input), g))
`, `null`, `{"offset":0,"line":1,"column":1,"format":"peg","file":"in.txt"}`,
			{raw_source = "500", has_raw_source = true, source_file = "in.txt"})

		expect_one(t, `
let g = ~peg{ n := [0-9]+ :int };
{
	lit_absent: present(loc(parse("42", g))),
	null_file_omitted: present(loc(input).file),
}
`, `{"a":1}`, `{"lit_absent":false,"null_file_omitted":false}`,
			{source_file = "<null>"})
	}

	// Reserved literal capture names in `match` arms are rejected for both `~peg` and `~r`,
	// while `parse()` object keys with those names continue to work.
	for kw in ([4]string{"absent", "null", "true", "false"}) {
		peg_q := strings.concatenate({`match "hi" { ~peg{ r <- { `, kw, `: [a-z]+ } } -> type(`, kw, `) }`}, context.allocator)
		defer delete(peg_q)
		rx_q := strings.concatenate({`match "hi" { ~r/(?<`, kw, `>[a-z]+)/ -> type(`, kw, `) }`}, context.allocator)
		defer delete(rx_q)
		want := strings.concatenate({"cannot bind capture named '", kw, "' (reserved literal)"}, context.allocator)
		defer delete(want)
		for q in ([2]string{peg_q, rx_q}) {
			prog, errs := sq.compile(q, {}, context.allocator)
			testing.expect(t, prog == nil)
			testing.expect(t, len(errs) > 0)
			if len(errs) > 0 {
				testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Scope)
				testing.expect(t, strings.contains(errs[0].message, want), errs[0].message)
			}
			sq.destroy_errors(errs, context.allocator)
			sq.destroy_program(prog)
		}
	}
	expect_one(t, `parse("hi", ~peg{ r <- { absent: [a-z]+ } })`, `null`, `{"absent":"hi"}`)

	// Nullable `%skip := [ \t]*` reports the innermost failing rule (same as `%skip := [ \t]+`).
	expect_eval_err_contains(t, `let g = ~peg{ %skip := [ \t]*; file <- stmt; stmt <- 'let' ident '=' num ';'; ident := [a-z]+; num := [0-9]+ :int }; parse('let x = ;', g)`, `null`, `PEG parse failed at line 1, col 9 (rule 'num')`)
	expect_eval_err_contains(t, `let g = ~peg{ %skip := [ \t]+; file <- stmt; stmt <- 'let' ident '=' num ';'; ident := [a-z]+; num := [0-9]+ :int }; parse('let x = ;', g)`, `null`, `PEG parse failed at line 1, col 9 (rule 'num')`)

	// Unified `~r/.../` scanning handles `/` inside `[...]` and inline `(?x)` `#` comments.
	expect_one(t, `matches("/x", ~r/[/]+/)`, `null`, `true`)
	expect_one(t, `matches("ab", ~peg{ r <- ~r/(?x)a # [ c` + "\n" + `b/ })`, `null`, `true`)
	expect_one(t, `matches("ab", ~r/(?x)a # [ c` + "\n" + `b/)`, `null`, `true`)

	// `eval_check` populates RFC 6901 JSON pointers on `assert on <node>` findings (document + PEG).
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		inp, ok := build_json_input(&h, `{"services":[{"replicas":0}]}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			prog, errs := sq.compile(`check { for s in input.services { assert on s.replicas: s.replicas > 0 else "bad" } }`, {}, context.allocator)
			testing.expect_value(t, len(errs), 0)
			if len(errs) == 0 {
				defer sq.destroy_program(prog)
				findings, st := sq.eval_check(prog, &h, sq.Eval_Options{input = inp}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expect_value(t, len(findings), 1)
				if len(findings) == 1 {
					testing.expect_value(t, findings[0].path, "/services/0/replicas")
				}
				sq.destroy_findings(findings, context.allocator)
			} else {
				sq.destroy_errors(errs, context.allocator)
			}
		}

		// PEG-parsed document node pointer.
		peg_chk_src := `
let g = ~peg{
	%skip := [ \t\r\n]+
	file  <- @[ item+ ] !.
	item  <- { name: [a-z]+, '=', val: [0-9]+ :int } ';'
};
let cfg = parse(raw(input), g);
check {
	for it in cfg[*] {
		assert on it.val: it.val > 0 else "zero val"
	}
}
`
		p2, e2 := sq.compile(peg_chk_src, {}, context.allocator)
		testing.expect_value(t, len(e2), 0)
		if len(e2) == 0 {
			defer sq.destroy_program(p2)
			findings, st := sq.eval_check(p2, &h, sq.Eval_Options{input = query.NULL, raw_source = "a=1;\nb=0;\n", has_raw_source = true, source_file = "cfg.txt"}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 1)
			if len(findings) == 1 {
				testing.expect_value(t, findings[0].path, "/1/val")
				testing.expect_value(t, findings[0].line, 2)
			}
			sq.destroy_findings(findings, context.allocator)
		} else {
			sq.destroy_errors(e2, context.allocator)
		}
	}

	// Bare class repetitions inside `<-` rules do not interleave `%skip` between characters.
	expect_one(t, `let g = ~peg{ %skip := [ \t]+; e <- { ip: [0-9.]+, ms: [0-9]+ :int } }; parse("10.0.0.1 42", g)`, `null`, `{"ip":"10.0.0.1","ms":42}`)
	expect_eval_err_contains(t, `let g = ~peg{ %skip := [ \t]+; e <- { ip: [0-9.]+, ms: [0-9]+ :int } }; parse("10.0.0.1 4 2", g)`, `null`, `PEG parse failed at line 1, col 12`)
}

@(test)
sq_try_decode_utf8_cols_capture_shadow_and_check_let_shape :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `try_decode`: valid, malformed, absent, wrong input type, sequence auto-mapping, and fatal errors.
	{
		host := query.Embed_Host{decode = peg_json_decode_hook}
		expect_one(t, `{
			ok: try_decode('{"a":1}', 'json'),
			bad: present(try_decode('{bad', 'json')),
			fallback: try_decode('{bad', 'json') ?? { fallback: true },
			from_absent: present(try_decode(absent, 'json')),
			from_int: present(try_decode(123, 'json')),
			from_null: present(try_decode(null, 'json')),
			mapped: collect(try_decode(['{"a":1}', '{bad', 42, '{"b":2}'][*], 'json')),
		}`, `null`, `{"ok":{"a":1},"bad":false,"fallback":{"fallback":true},"from_absent":false,"from_int":false,"from_null":false,"mapped":[{"a":1},{"b":2}]}`, {host = &host})
		expect_eval_err_contains(t, `try_decode('{}', 'bogus')`, `null`, "unsupported format", {host = &host})
		expect_eval_err_contains(t, `try_decode('{}', 123)`, `null`, "format name", {host = &host})
	}
	{
		// Depth budget error must NOT be swallowed by `try_decode`.
		h: query.Heap
		query.heap_init(&h, context.allocator, depth = 2)
		defer query.heap_destroy(&h)
		host := query.Embed_Host{decode = peg_json_decode_hook}
		res := run_eval_src(t, `try_decode('[[[[1]]]]', 'json')`, &h, query.NULL, {host = &host})
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Error)
		testing.expect(t, res.err_kind == .Budget || res.err_kind == .Depth, "depth budget error should not be swallowed")
	}

	// 2. UTF-8 codepoint columns on PEG parse errors (`"😀" ]` -> col 5, not col 8).
	expect_eval_err_contains(
		t,
		`let g = ~peg{ s <- '"' [^"]* '"' ' ' '[' }; parse("\"` + "\U0001f600" + `\" ]", g)`,
		`null`,
		"PEG parse failed at line 1, col 5",
	)

	// 3. Match-arm capture shadowing diagnostic points at exact capture identifier `line:col`.
	{
		// Single-line PEG capture shadowing a builtin (`count`).
		src1 := `match "ab" { ~peg{ a <- { x: ., count: . } } -> x, _ -> 0 }`
		want_off1 := strings.index(src1, "count")
		p1, e1 := sq.compile(src1, {shadow_policy = .Strict_Enforce}, context.allocator)
		defer if p1 != nil { sq.destroy_program(p1) }
		defer sq.destroy_errors(e1, context.allocator)
		testing.expect_value(t, len(e1), 1)
		if len(e1) == 1 {
			testing.expect_value(t, e1[0].offset, want_off1)
			testing.expect_value(t, e1[0].line, 1)
			testing.expect_value(t, e1[0].col, want_off1 + 1)
		}

		// Multi-line PEG capture shadowing `count` on line 5, col 7.
		src2 := "match \"ab\" {\n  ~peg{\n    a <- {\n      x: .,\n      count: .\n    }\n  } -> x,\n  _ -> 0\n}"
		p2, e2 := sq.compile(src2, {shadow_policy = .Strict_Enforce}, context.allocator)
		defer if p2 != nil { sq.destroy_program(p2) }
		defer sq.destroy_errors(e2, context.allocator)
		testing.expect_value(t, len(e2), 1)
		if len(e2) == 1 {
			testing.expect_value(t, e2[0].line, 5)
			testing.expect_value(t, e2[0].col, 7)
		}

		// Regex match-arm capture shadowing `count` (single-line and multi-line).
		src3 := `match "ab" { ~r/(?<x>.)(?<count>.)/ -> x, _ -> 0 }`
		want_off3 := strings.index(src3, "count")
		p3, e3 := sq.compile(src3, {shadow_policy = .Strict_Enforce}, context.allocator)
		defer if p3 != nil { sq.destroy_program(p3) }
		defer sq.destroy_errors(e3, context.allocator)
		testing.expect_value(t, len(e3), 1)
		if len(e3) == 1 {
			testing.expect_value(t, e3[0].offset, want_off3)
			testing.expect_value(t, e3[0].line, 1)
			testing.expect_value(t, e3[0].col, want_off3 + 1)
		}

		src4 := "match \"ab\" {\n  ~r/(?<x>.)\n     (?<count>.)/x -> x,\n  _ -> 0\n}"
		p4, e4 := sq.compile(src4, {shadow_policy = .Strict_Enforce}, context.allocator)
		defer if p4 != nil { sq.destroy_program(p4) }
		defer sq.destroy_errors(e4, context.allocator)
		testing.expect_value(t, len(e4), 1)
		if len(e4) == 1 {
			testing.expect_value(t, e4[0].line, 3)
			testing.expect_value(t, e4[0].col, 9)
		}
	}

	// 4. `let x: Shape = ...` inside `check { ... }` emits structured `Check_Finding` with location metadata.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		chk_src := `
shape Stmt { kind: string, name: string, port: int }
let g = ~peg{
	%skip := [ \t\r\n]+
	file  <- @[ item+ ] !.
	item  <- { kind = 'directive', name: [a-z]+, '=', port: [a-z]+ } ';'
};
let cfg = parse(raw(input), g);
check {
	let x: Stmt = cfg[0];
	assert true
}
`
		prog, errs := sq.compile(chk_src, {}, context.allocator)
		testing.expect_value(t, len(errs), 0)
		if len(errs) == 0 {
			defer sq.destroy_program(prog)
			findings, st := sq.eval_check(prog, &h, sq.Eval_Options{
				input          = query.NULL,
				raw_source     = "listen = bad;\n",
				has_raw_source = true,
				source_file    = "app.conf",
			}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 1)
			if len(findings) == 1 {
				testing.expect_value(t, findings[0].severity, sq.Check_Severity.Error)
				testing.expect_value(t, findings[0].has_loc, true)
				testing.expect_value(t, findings[0].line, 1)
				testing.expect_value(t, findings[0].col, 10)
				testing.expect_value(t, findings[0].path, "/port")
				testing.expect_value(t, findings[0].format, "peg")
				testing.expect(t, findings[0].length > 0, "expected positive length")
			}
			sq.destroy_findings(findings, context.allocator)
		} else {
			sq.destroy_errors(errs, context.allocator)
		}
	}
}

@(test)
peg_tree_search_rule_warning_propagation_and_expected :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `{scope: 'tree', rule: 'name'}` uses the specified PEG entry rule.
	{
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		inp, iok := build_json_input(&h, `{"a":"123","b":"abc","c":{"d":"456"}}`)
		testing.expect(t, iok)
		defer query.release(&h, inp)
		res := run_eval_src(t, `[for m in search(input, ~peg{ root <- [a-z]+; num <- [0-9]+ }, {scope: 'tree', rule: 'num'}) { yield m.value }]`, &h, inp)
		defer release_result(&h, &res)
		testing.expect_value(t, res.status, query.Status.Ok)
		testing.expect_value(t, len(res.vals), 1)
		if len(res.vals) == 1 {
			testing.expect_value(t, query.length_of(&h, res.vals[0]), 2)
		}
	}

	// 2. PEG warnings propagate into `sq.Program.warnings` with grammar-relative offset shifted to sq source.
	{
		p := expect_ok(t, "let g = ~peg{\n  e <- { k: [a-z]+':' }\n};\n1")
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 1)
		if len(p.warnings) == 1 {
			testing.expect(t, strings.contains(p.warnings[0].message, "adjacent uncaptured"), p.warnings[0].message)
			testing.expect_value(t, p.warnings[0].line, 2)
		}
	}

	// 3. `parse` failure appends `: expected ...` after `(rule '...')`.
	expect_eval_err_contains(t, `parse('abc', ~peg{ num <- [0-9]+ })`, `null`, `PEG parse failed at line 1, col 1 (rule 'num'): expected [0-9]`)
}

@(test)
peg_cookbook_nginx_and_git_diff_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Nginx cookbook grammar: valid config parses with typed args & quotes; missing `;` fails cleanly.
	nginx_prog := `
let nginx = ~peg##{
  %skip     := [ \t]+
  file      <- _ws @[ (stmt _ws)* ] !.
  stmt      <- block / directive
  block     <- { kind = "block", name: ident, args: @[ arg* ], "{" _ws body: @[ (stmt _ws)* ] "}" }
  directive <- { kind = "directive", name: ident, args: @[ arg+ ] ";" }
  ident     := [a-zA-Z_][a-zA-Z0-9_-]*
  arg       <- num / bool_kw / dquoted / squoted / bare
  num       := [0-9]+ ![^\s;{}#"'] :int
  bool_kw   := ("on" / "off") ![^\s;{}#"'] :bool
  dquoted   := "\"" <~r/(?:[^"\\]|\\.)*/> "\""
  squoted   := "'" <~r/(?:[^'\\]|\\.)*/> "'"
  bare      := [^\s;{}#"']+
  _ws       := ([ \t\r\n] / "#" [^\n]*)*
}##;
parse(input, nginx)`

	ok_cfg, ok_ok := query.text_value(&h, "# comment\nserver {\n  listen 8080;\n  server_name \"api.example\" 'internal';\n  gzip on;\n}\n")
	testing.expect(t, ok_ok == .Ok)
	defer query.release(&h, ok_cfg)
	r_ok := run_eval_src(t, nginx_prog, &h, ok_cfg)
	defer release_result(&h, &r_ok)
	testing.expect_value(t, r_ok.status, query.Status.Ok)
	testing.expect_value(t, len(r_ok.vals), 1)
	if len(r_ok.vals) == 1 {
		srv, _ := query.element(&h, r_ok.vals[0], 0); defer query.release(&h, srv)
		body, _ := query.member(&h, srv, "body"); defer query.release(&h, body)
		testing.expect_value(t, query.length_of(&h, body), 3)
		d1, _ := query.element(&h, body, 1); defer query.release(&h, d1)
		args1, _ := query.member(&h, d1, "args"); defer query.release(&h, args1)
		a0, _ := query.element(&h, args1, 0); defer query.release(&h, a0)
		a1, _ := query.element(&h, args1, 1); defer query.release(&h, a1)
		testing.expect_value(t, query.text_of(a0), "api.example")
		testing.expect_value(t, query.text_of(a1), "internal")
	}

	// Missing semicolon must NOT merge `listen 8080` and `gzip on;` into one directive.
	bad_cfg, bad_ok := query.text_value(&h, "server {\n  listen 8080\n  gzip on;\n}\n")
	testing.expect(t, bad_ok == .Ok)
	defer query.release(&h, bad_cfg)
	r_bad := run_eval_src(t, nginx_prog, &h, bad_cfg)
	defer release_result(&h, &r_bad)
	testing.expect_value(t, r_bad.status, query.Status.Error)

	// 2. Git-diff cookbook grammar preserves text, binary, mode-only, rename-only, empty, and no-trailing-NL entries.
	diff_prog := `
let git_diff = ~peg{
  diff      <- @[ file_blk* ] !.
  file_blk  <- {
    "diff --git " old: path_tok " " new: path_tok _nl_eof
    _meta*
    ("--- " [^\r\n]* _nl_eof "+++ " [^\r\n]* _nl_eof hunks: @[ hunk* ])?
  }
  _meta     := !("diff --git " / "--- ") ([^\r\n]+ _nl_eof / _nl)
  hunk      <- {
    "@@ -" old_start: uint ("," old_len: uint)?
    " +"   new_start: uint ("," new_len: uint)?
    " @@" [^\r\n]* _nl_eof
    lines: @[ hunk_line* ]
  }
  hunk_line <- { op: <[+\- ]>, text: line_val _nl_eof } / _noeol
  _noeol    := "\\ No newline at end of file" _nl_eof
  path_tok  := [^\r\n ]+
  uint      := [0-9]+ :int
  line_val  := [^\r\n]*
  _nl       := "\r"? "\n"
  _nl_eof   := _nl / !.
};
let files = parse(input, git_diff);
[group f in files[*] by path = f.new into fs {
  let adds = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "+" { yield l } } });
  let dels = count(for x in fs[*] { for h in x.hunks[*] { for l in h.lines[*] where l.op == "-" { yield l } } });
  yield { path, adds, dels, first_hunk_line: loc(first(fs).hunks[0]).line ?? null }
}]`
	diff_text := strings.concatenate({
		"diff --git a/app.go b/app.go\n--- a/app.go\n+++ b/app.go\n@@ -1,2 +1,2 @@\n-old\n+new\n",
		"diff --git a/img.png b/img.png\nBinary files a/img.png and b/img.png differ\n",
		"diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n",
		"diff --git a/old.txt b/new.txt\nsimilarity index 100%\nrename from old.txt\nrename to new.txt\n",
		"diff --git a/empty.txt b/empty.txt\n",
		"diff --git a/tail.sh b/tail.sh\nold mode 100644\nnew mode 100755",
	})
	defer delete(diff_text)
	dv, dok := query.text_value(&h, diff_text)
	testing.expect(t, dok == .Ok)
	defer query.release(&h, dv)
	r_diff := run_eval_src(t, diff_prog, &h, dv)
	defer release_result(&h, &r_diff)
	testing.expect_value(t, r_diff.status, query.Status.Ok)
	testing.expect_value(t, len(r_diff.vals), 1)
	if len(r_diff.vals) == 1 {
		testing.expect_value(t, query.length_of(&h, r_diff.vals[0]), 6)
		e0, _ := query.element(&h, r_diff.vals[0], 0); defer query.release(&h, e0)
		hl0, _ := query.member(&h, e0, "first_hunk_line"); defer query.release(&h, hl0)
		testing.expect_value(t, hl0.kind, query.Kind.Int)
		e1, _ := query.element(&h, r_diff.vals[0], 1); defer query.release(&h, e1)
		hl1, _ := query.member(&h, e1, "first_hunk_line"); defer query.release(&h, hl1)
		testing.expect_value(t, hl1.kind, query.Kind.Null)
		e5, _ := query.element(&h, r_diff.vals[0], 5); defer query.release(&h, e5)
		p5, _ := query.member(&h, e5, "path"); defer query.release(&h, p5)
		testing.expect_value(t, query.text_of(p5), "b/tail.sh")
	}
}

@(test)
sq_include_module_expansion_errors_and_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Mem_Resolver :: struct {
		files: map[string]string,
	}
	mem_resolve :: proc(user: rawptr, from_file, include_path: string, alloc: runtime.Allocator) -> (canon_id, disp_name, source_text, err_msg: string, ok: bool) {
		_ = from_file
		mr := (^Mem_Resolver)(user)
		if text, found := mr.files[include_path]; found {
			return strings.clone(include_path, alloc), strings.clone(include_path, alloc), strings.clone(text, alloc), "", true
		}
		return "", "", "", strings.clone("not found", alloc), false
	}

	mr := Mem_Resolver{files = make(map[string]string)}
	defer delete(mr.files)
	mr.files["common.sq"] = "let BASE = 10;\ndef add_base(x) = x + BASE\n"
	mr.files["left.sq"] = "include \"common.sq\"\ndef from_left(x) = add_base(x) + 1\n"
	mr.files["right.sq"] = "include \"common.sq\";\ndef from_right(x) = add_base(x) + 2;\n"
	mr.files["cyc_a.sq"] = "include \"cyc_b.sq\"\n"
	mr.files["cyc_b.sq"] = "include \"cyc_a.sq\"\n"
	mr.files["bad_input.sq"] = "input: int;\n"
	mr.files["bad_body.sq"] = "def f() = 1;\n1 + 2\n"
	mr.files["bad_update.sq"] = "update { set input.a = 1 }\n"
	mr.files["bad_check.sq"] = "check { assert true }\n"
	mr.files["bad_err.sq"] = "let ok = 1;\nlet bad = unknown_sym;\n"
	mr.files["warn_mod.sq"] = "let g = ~peg{ e <- { k: [a-z]+':' } };\n"
	mr.files["rt_err.sq"] = "def boom(x) =\n  x / 0\n"
	res := sq.Module_Resolver{user = &mr, resolve = mem_resolve}

	// 1. Diamond dedup + source-order splicing + contextual variable named `include`.
	{
		p, errs := sq.compile("include \"left.sq\"\ninclude \"right.sq\";\nlet include = 100;\nfrom_left(include) + from_right(0)", {source_name = "main.sq", resolver = res})
		testing.expect_value(t, len(errs), 0)
		defer sq.destroy_program(p)
		testing.expect(t, p != nil)
		if p != nil {
			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer query.heap_destroy(&h)
			out: [dynamic]query.Value
			defer {
				for v in out { query.release(&h, v) }
				delete(out)
			}
			Cap :: struct { h: ^query.Heap, out: ^[dynamic]query.Value }
			cap := Cap{h = &h, out = &out}
			st := sq.eval(p, &h, {input = query.NULL}, proc(u: rawptr, v: query.Value) -> (bool, query.Status) {
				c := (^Cap)(u)
				append(c.out, v)
				return true, .Ok
			}, &cap)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(out), 1)
			if len(out) == 1 {
				testing.expect_value(t, out[0].i, i64(123))
			}
		}
	}

	// 2. Cycle detection reports full cycle chain.
	{
		p, errs := sq.compile("include \"cyc_a.sq\"\n1", {source_name = "main.sq", resolver = res})
		defer sq.destroy_errors(errs)
		testing.expect(t, p == nil)
		testing.expect(t, len(errs) > 0)
		if len(errs) > 0 {
			testing.expect(t, strings.contains(errs[0].message, "cyclic include: cyc_a.sq -> cyc_b.sq -> cyc_a.sq"), errs[0].message)
		}
	}

	// 3. Nil resolver rejects `include`.
	{
		p, errs := sq.compile("include \"common.sq\"\n1")
		defer sq.destroy_errors(errs)
		testing.expect(t, p == nil)
		testing.expect(t, len(errs) > 0)
		if len(errs) > 0 {
			testing.expect(t, strings.contains(errs[0].message, "no module resolver"), errs[0].message)
		}
	}

	// 4. Library-only mode rejects `input:`, body expressions, `update`, and `check`.
	for inc in ([?]string{"bad_input.sq", "bad_body.sq", "bad_update.sq", "bad_check.sq"}) {
		src := fmt.aprintf("include \"%s\"\n1", inc)
		defer delete(src)
		p, errs := sq.compile(src, {source_name = "main.sq", resolver = res})
		defer sq.destroy_errors(errs)
		testing.expectf(t, p == nil && len(errs) > 0, "expected rejection for %s", inc)
		if len(errs) > 0 {
			testing.expect_value(t, errs[0].file, inc)
		}
	}

	// 5. Compile errors, warnings, and runtime errors attribute file, line, and source text.
	{
		p, errs := sq.compile("include \"bad_err.sq\"\n1", {source_name = "main.sq", resolver = res})
		defer sq.destroy_errors(errs)
		testing.expect(t, p == nil && len(errs) > 0)
		if len(errs) > 0 {
			testing.expect_value(t, errs[0].file, "bad_err.sq")
			testing.expect_value(t, errs[0].line, 2)
			testing.expect(t, strings.contains(errs[0].source, "unknown_sym"), errs[0].source)
		}
	}
	{
		p, errs := sq.compile("include \"warn_mod.sq\"\n1", {source_name = "main.sq", resolver = res})
		defer sq.destroy_errors(errs)
		testing.expect_value(t, len(errs), 0)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 1)
		if len(p.warnings) == 1 {
			testing.expect_value(t, p.warnings[0].file, "warn_mod.sq")
			testing.expect_value(t, p.warnings[0].line, 1)
		}
	}
	{
		p, errs := sq.compile("include \"rt_err.sq\"\nboom(5)", {source_name = "main.sq", resolver = res})
		defer sq.destroy_errors(errs)
		testing.expect_value(t, len(errs), 0)
		defer sq.destroy_program(p)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		st := sq.eval(p, &h, {input = query.NULL}, proc(_: rawptr, _: query.Value) -> (bool, query.Status) { return true, .Ok }, nil)
		testing.expect_value(t, st, query.Status.Error)
		e := query.take_error(&h)
		defer query.destroy_error(&h, &e)
		testing.expect(t, strings.contains(query.error_summary(&e, ""), "rt_err.sq:2:5"), query.error_summary(&e, ""))
	}

	// 6. Included `source` declarations record the declaring file's path in `plan.aux`.
	{
		mr.files["sub/lib.sq"] = "source data = \"data.csv\"\ndef first_row() = data[0]\n"
		p, errs := sq.compile("include \"sub/lib.sq\"\nfirst_row()", {source_name = "main.sq", resolver = res})
		defer sq.destroy_errors(errs)
		testing.expect_value(t, len(errs), 0)
		if p != nil {
			defer sq.destroy_program(p)
			plan := sq.analyze_plan(p, context.allocator)
			defer query.destroy_plan(&plan)
			testing.expect_value(t, len(plan.aux), 1)
			if len(plan.aux) == 1 {
				testing.expect_value(t, plan.aux[0].name, "data")
				testing.expect_value(t, plan.aux[0].path, "data.csv")
				testing.expect_value(t, plan.aux[0].source_file, "sub/lib.sq")
			}
		}
	}
}

@(test)
sq_peg_search_cumulative_step_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p, errs := sq.compile(`search(input, ~peg{ start <- ('a' / 'b')* '!' })`)
	defer sq.destroy_errors(errs)
	testing.expect_value(t, len(errs), 0)
	if p == nil { return }
	defer sq.destroy_program(p)

	big := strings.repeat("a", 20_000)
	defer delete(big)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, tst := query.text_value(&h, big)
	testing.expect_value(t, tst, query.Status.Ok)
	defer query.release(&h, inp)

	st := sq.eval(p, &h, {input = inp}, proc(_: rawptr, _: query.Value) -> (bool, query.Status) { return true, .Ok }, nil)
	testing.expect_value(t, st, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
	testing.expect_value(t, h.err.budget, tape.Budget_Kind.Steps)
	query.clear_error(&h)
}

