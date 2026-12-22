package sq_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lang/sq"
import "stury:lib/query"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit"
import "stury:testkit/util"

@(private)
expect_ok :: proc(t: ^testing.T, src: string, opts := sq.Compile_Options{}, loc := #caller_location) -> ^sq.Program {
	prog, errs := sq.compile(src, opts, context.allocator)
	if len(errs) > 0 {
		testing.expectf(t, false, "compile failed: %v at %d:%d: %s", errs[0].kind, errs[0].line, errs[0].col, errs[0].message, loc = loc)
		sq.destroy_errors(errs, context.allocator)
		return nil
	}
	testing.expect(t, prog != nil, loc = loc)
	return prog
}

@(private)
expect_compiles :: proc(t: ^testing.T, src: string, opts := sq.Compile_Options{}, loc := #caller_location) {
	prog := expect_ok(t, src, opts, loc)
	sq.destroy_program(prog)
}

@(private)
expect_err_kind :: proc(t: ^testing.T, src: string, kind: sq.Compile_Error_Kind, opts := sq.Compile_Options{}, loc := #caller_location) -> sq.Compile_Error {
	prog, errs := sq.compile(src, opts, context.allocator)
	testing.expectf(t, len(errs) > 0, "expected compile error (%v) for: %s", kind, src, loc = loc)
	if len(errs) == 0 {
		sq.destroy_program(prog)
		return {}
	}
	first := errs[0]
	testing.expectf(t, prog == nil, "failed compile must return nil program", loc = loc)
	testing.expectf(t, first.kind == kind, "got error kind %v, want %v: %s", first.kind, kind, first.message, loc = loc)
	testing.expectf(t, len(first.message) > 0, "compile error must carry a message", loc = loc)
	sq.destroy_errors(errs, context.allocator)
	return first
}

@(private)
expect_err :: proc(t: ^testing.T, src: string, opts := sq.Compile_Options{}, loc := #caller_location) {
	prog, errs := sq.compile(src, opts, context.allocator)
	testing.expectf(t, len(errs) > 0, "expected compile error for: %s", src, loc = loc)
	if len(errs) == 0 {
		sq.destroy_program(prog)
		return
	}
	testing.expectf(t, prog == nil, "failed compile must return nil program", loc = loc)
	sq.destroy_errors(errs, context.allocator)
}

// ---------------------------------------------------------------------------
// Grammar and precedence
// ---------------------------------------------------------------------------

@(test)
precedence_coalesce_with :: proc(t: ^testing.T) {
	testkit.deadline(t)
	prog := expect_ok(t, `to_string(input.port ?? 8080) with { @style: 'double' }`)
	defer sq.destroy_program(prog)
	testing.expect_value(t, prog.body_kind, .Expr)
	root := prog.body
	testing.expect_value(t, root.kind, .With)
	base := root.base
	testing.expect_value(t, base.kind, .Call)
	testing.expect_value(t, base.call_name, "to_string")
	testing.expect_value(t, len(base.args), 1)
	arg := base.args[0]
	testing.expect_value(t, arg.kind, .Binary)
	testing.expect_value(t, arg.op, .Coalesce)
	testing.expect_value(t, arg.a.kind, .Member)
	testing.expect_value(t, arg.a.name, "port")
	testing.expect_value(t, arg.b.kind, .Int)
	testing.expect_value(t, arg.b.int_val, i64(8080))
	testing.expect_value(t, len(root.with_entries), 1)
	testing.expect_value(t, root.with_entries[0].name, "style")
	testing.expect_value(t, root.with_entries[0].value.text, "double")
	testing.expect_value(t, root.cat, .Value)

	// Left-associative chained with annotations and `??` binding tighter than `with`.
	p2 := expect_ok(t, `input.port ?? 8080 with { @comment: 'a' } with { &href: 'u' }`)
	defer sq.destroy_program(p2)
	outer := p2.body
	testing.expect_value(t, outer.kind, .With)
	inner := outer.base
	testing.expect_value(t, inner.kind, .With)
	coal := inner.base
	testing.expect_value(t, coal.kind, .Binary)
	testing.expect_value(t, coal.op, .Coalesce)

	// Comparisons bind looser than `with`.
	p3 := expect_ok(t, `lower(trim(input.name)) with { @comment: 'a' } == 'core'`)
	defer sq.destroy_program(p3)
	testing.expect_value(t, p3.body.kind, .Binary)
	testing.expect_value(t, p3.body.op, .Eq)
	testing.expect_value(t, p3.body.a.kind, .With)
	testing.expect_value(t, p3.body.a.base.kind, .Call)
	testing.expect_value(t, p3.body.a.base.call_name, "lower")

	// Pipe `|` is not an operator in sq.
	expect_err_kind(t, `input | count()`, .Lexical)
	expect_err_kind(t, `input.name | trim()`, .Lexical)
	expect_err_kind(t, `input | .a`, .Lexical)

	// Logical and/or/not and conditional precedence.
	p4 := expect_ok(t, `if not input.a == 1 and input.b != 2 or input.c then 10 else -20`)
	defer sq.destroy_program(p4)
	testing.expect_value(t, p4.body.kind, .If)
	cond := p4.body.cond
	testing.expect_value(t, cond.kind, .Binary)
	testing.expect_value(t, cond.op, .Or)
	left := cond.a
	testing.expect_value(t, left.op, .And)
	testing.expect_value(t, left.a.kind, .Unary)
	testing.expect_value(t, left.a.unop, .Not)
	testing.expect_value(t, left.a.a.op, .Eq)
	testing.expect_value(t, p4.body.else_expr.kind, .Unary)
	testing.expect_value(t, p4.body.else_expr.unop, .Neg)
	testing.expect_value(t, p4.body.else_expr.a.int_val, i64(20))
}

@(test)
comparisons_and_membership :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p := expect_ok(t, `input.a not in [1, 2, 3]`)
	defer sq.destroy_program(p)
	testing.expect_value(t, p.body.kind, .Binary)
	testing.expect_value(t, p.body.op, .Not_In)
	testing.expect_value(t, p.body.b.kind, .Array)
	testing.expect_value(t, len(p.body.b.items), 3)

	p2 := expect_ok(t, `input.a in input.b and input.a same input.b and input.a is input.b`)
	defer sq.destroy_program(p2)
	testing.expect_value(t, p2.body.op, .And)

	expect_err_kind(t, `input.a == 1 == 2`, .Syntax)
	expect_err_kind(t, `1 + if input.ok then 1 else 2`, .Syntax)
}

@(test)
lexer_strings_numbers_patterns_and_tokens :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Double-quoted JSON escapes, raw single quotes, f-strings with nested braces and nested strings.
	src := `
f"n={count(for x in input { yield x })} {if input.ok then 'yes' else 'no'} {{lit}}"
`
	p := expect_ok(t, src)
	defer sq.destroy_program(p)
	testing.expect_value(t, p.body.kind, .Interp)
	testing.expect_value(t, len(p.body.parts), 5)
	testing.expect_value(t, p.body.parts[0].text, "n=")
	testing.expect(t, p.body.parts[1].expr != nil)
	testing.expect_value(t, p.body.parts[1].expr.kind, .Call)
	testing.expect_value(t, p.body.parts[2].text, " ")
	testing.expect(t, p.body.parts[3].expr != nil)
	testing.expect_value(t, p.body.parts[3].expr.kind, .If)
	testing.expect_value(t, p.body.parts[4].text, " {lit}")

	p_raw := expect_ok(t, `'it''s \n raw {not interp}'`)
	defer sq.destroy_program(p_raw)
	testing.expect_value(t, p_raw.body.kind, .String)
	testing.expect_value(t, p_raw.body.text, "it's \\n raw {not interp}")

	p_json := expect_ok(t, `"A\t\"B\" \u0041 \uD83D\uDE00"`)
	defer sq.destroy_program(p_json)
	testing.expect_value(t, p_json.body.text, "A\t\"B\" A \U0001F600")

	p_fraw := expect_ok(t, `f'v={input.x} ''q'' {{lit}}'`)
	defer sq.destroy_program(p_fraw)
	testing.expect_value(t, p_fraw.body.kind, .Interp)
	testing.expect_value(t, len(p_fraw.body.parts), 3)
	testing.expect_value(t, p_fraw.body.parts[0].text, "v=")
	testing.expect(t, p_fraw.body.parts[1].expr != nil)
	testing.expect_value(t, p_fraw.body.parts[2].text, " 'q' {lit}")

	// Numbers, unary minus, compound tokens, adjacency accessors.
	p_num := expect_ok(t, `[-1, 2.5e2, 1?.x, 1.@style, 1.&a, input?.x, input.@comment, input.&"data-x"]`)
	defer sq.destroy_program(p_num)
	testing.expect_value(t, len(p_num.body.items), 8)
	testing.expect_value(t, p_num.body.items[0].expr.kind, .Unary)
	testing.expect_value(t, p_num.body.items[1].expr.kind, .Float)
	testing.expect_value(t, p_num.body.items[1].expr.float_val, 250.0)
	testing.expect_value(t, p_num.body.items[2].expr.kind, .Opt_Member)
	testing.expect_value(t, p_num.body.items[3].expr.kind, .Fact)
	testing.expect_value(t, p_num.body.items[4].expr.kind, .Attr)
	testing.expect_value(t, p_num.body.items[7].expr.name, "data-x")

	// v1 keywords intentionally not reserved: return/window are ordinary identifiers.
	p_kw := expect_ok(t, `let return = 1; let window = 2; def rollup(x) = x; return + window + rollup(1)`)
	defer sq.destroy_program(p_kw)
	testing.expect_value(t, len(p_kw.decls), 3)

	// Lexical errors.
	expect_err_kind(t, `1.foo`, .Lexical)
	expect_err_kind(t, `01`, .Lexical)
	expect_err_kind(t, `1e999`, .Syntax)
	expect_err_kind(t, `~r/a/q`, .Lexical)
	expect_err_kind(t, `input. field`, .Syntax)
	expect_err_kind(t, `input.@ comment`, .Syntax)
	expect_err_kind(t, `"unterminated`, .Lexical)
	expect_err_kind(t, `'unterminated`, .Lexical)
	expect_err_kind(t, `"bad \q escape"`, .Lexical)
	expect_err_kind(t, `1.5.foo`, .Lexical)
	expect_compiles(t, `1.5.@style`)

	// Nested interpolated strings keep their own mode/brace tracking.
	p_nested := expect_ok(t, `f"outer={f'inner={input.x}'}"`)
	defer sq.destroy_program(p_nested)
	testing.expect_value(t, p_nested.body.kind, .Interp)
	testing.expect_value(t, len(p_nested.body.parts), 2)
	inner := p_nested.body.parts[1].expr
	testing.expect_value(t, inner.kind, .Interp)
	testing.expect_value(t, len(inner.parts), 2)
	testing.expect_value(t, inner.parts[0].text, "inner=")
}

@(test)
paths_slices_projection_and_objects :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p := expect_ok(t, `input.users[:10][*].email`)
	defer sq.destroy_program(p)
	e := p.body
	testing.expect_value(t, e.kind, .Member)
	testing.expect_value(t, e.name, "email")
	proj := e.base
	testing.expect_value(t, proj.kind, .Projection)
	slice := proj.base
	testing.expect_value(t, slice.kind, .Slice)
	testing.expect(t, slice.lo == nil)
	testing.expect(t, slice.hi != nil)
	testing.expect_value(t, slice.hi.int_val, i64(10))
	testing.expect_value(t, slice.cat, .Value)
	testing.expect_value(t, proj.cat, .Sequence)
	testing.expect_value(t, e.cat, .Sequence)

	p2 := expect_ok(t, `[for u in input.users { yield u.email }]`)
	defer sq.destroy_program(p2)
	testing.expect_value(t, p2.body.kind, .Array)
	testing.expect_value(t, p2.body.items[0].expr.cat, .Sequence)
	testing.expect_value(t, p2.body.cat, .Value)

	p4 := expect_ok(t, `{ drop: true, order: input.order, input.id }`)
	defer sq.destroy_program(p4)
	testing.expect_value(t, p4.body.kind, .Object)
	testing.expect_value(t, len(p4.body.fields), 3)
	testing.expect_value(t, p4.body.fields[0].key, "drop")
	testing.expect_value(t, p4.body.fields[1].key, "order")
	testing.expect_value(t, p4.body.fields[2].key, "id")

	p5 := expect_ok(t, `[1, ...[2, 3], ...input.rest]`)
	defer sq.destroy_program(p5)
	testing.expect_value(t, p5.body.kind, .Array)
	testing.expect(t, p5.body.items[1].spread)
	testing.expect(t, p5.body.items[2].spread)

	// A sequence is allowed in a sole array slot and through spread, but not a mixed item.
	expect_compiles(t, `[input.users[*].email]`)
	expect_compiles(t, `[1, ...input.users[*].email]`)
	expect_err_kind(t, `[input.users[*].email, 1]`, .Type)
}

@(test)
for_blocks_clauses_multiline_and_joins :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `
for o in input.orders {
	where o.paid
		and o.total > 10
	let label = o.name + '-' + o.id
	left_join c in sources.customers on o.cid == c.id
	order by o.total desc, o.name asc nulls last
	limit 5
	offset 1
	yield { o.id, label, customer: c.name }
}
`
	p := expect_ok(t, src)
	defer sq.destroy_program(p)
	fb := p.body.for_block
	testing.expect(t, fb != nil)
	testing.expect_value(t, fb.terminal, .Yield)
	testing.expect_value(t, fb.cat, .Sequence)
	testing.expect_value(t, len(fb.clauses), 6)
	testing.expect_value(t, fb.clauses[0].kind, .Where)
	testing.expect_value(t, fb.clauses[1].kind, .Let)
	testing.expect_value(t, fb.clauses[2].kind, .Join)
	testing.expect_value(t, fb.clauses[2].join_kind, .Left)
	testing.expect_value(t, fb.clauses[3].kind, .Order)
	testing.expect_value(t, len(fb.clauses[3].order_items), 2)
	testing.expect(t, fb.clauses[3].order_items[0].descending)
	testing.expect(t, fb.clauses[3].order_items[1].has_nulls)
	testing.expect(t, !fb.clauses[3].order_items[1].nulls_first)
	testing.expect_value(t, fb.clauses[4].kind, .Limit)
	testing.expect_value(t, fb.clauses[5].kind, .Offset)

	// Same-line clauses require ';'.
	p_semi := expect_ok(t, `for x in input { where x.a; let y = 1; yield y }`)
	defer sq.destroy_program(p_semi)
	expect_err_kind(t, `for x in input { where x.a let y = 1 yield y }`, .Syntax)

	// Ordering violations.
	expect_err_kind(t, `for x in input { order by x.a; where x.b; yield x }`, .Syntax)
	expect_err_kind(t, `for x in input { limit 1; order by x.a; yield x }`, .Syntax)
	expect_err_kind(t, `for x in input { offset 1; limit 2; yield x }`, .Syntax)

	// limit/offset evaluate in the enclosing scope and cannot see the row pattern.
	expect_err_kind(t, `for x in input { limit x.n; yield x }`, .Scope)
	expect_compiles(t, `let n = 2; for x in input { limit n; yield x }`)

	// All join kinds parse and bind right-side names.
	pj := expect_ok(t, `
for a in input.a {
	join b in input.b on a.id == b.id
	left_join c in input.c on a.id == c.id
	semi_join d in input.d on a.id == d.id
	anti_join e in input.e on a.id == e.id
	yield a.id + b.id + c.id + d.id + e.id
}
`)
	defer sq.destroy_program(pj)
	testing.expect_value(t, len(pj.body.for_block.clauses), 4)

	// `first` of a yield is a single Value; `break` is not a terminal.
	pb := expect_ok(t, `first(for x in input { where x.ok; yield x })`)
	defer sq.destroy_program(pb)
	testing.expect_value(t, pb.body.args[0].for_block.cat, .Sequence)
	testing.expect_value(t, pb.body.cat, .Value)
	expect_err_kind(t, `for x in input { where x.ok; break x }`, .Syntax)
	expect_err_kind(t, `group o in input by k = o.k into rows { break k }`, .Syntax)

	// Sequence in scalar operator / if branch is an error.
	expect_err_kind(t, `for x in input { yield x } + 1`, .Type)
	expect_err_kind(t, `if input.ok then (for x in input { yield x }) else 0`, .Type)
}

@(test)
group_blocks_standalone_and_nested :: proc(t: ^testing.T) {
	testkit.deadline(t)
	nested := `
for o in input.orders {
	where o.paid
	group o by k = o.region into rows {
		order by k
		yield { region: k, n: count(rows), amount: sum(rows[*].amt) }
	}
}
`
	p := expect_ok(t, nested)
	defer sq.destroy_program(p)
	fb := p.body.for_block
	testing.expect_value(t, fb.terminal, .Nested)
	testing.expect_value(t, fb.cat, .Sequence)
	gb := fb.nested.group_block
	testing.expect(t, gb != nil)
	testing.expect(t, gb.is_nested)
	testing.expect_value(t, gb.cat, .Sequence)
	testing.expect_value(t, len(gb.keys), 1)
	testing.expect_value(t, gb.keys[0].name, "k")
	testing.expect(t, gb.keys[0].slot >= 0)
	testing.expect(t, gb.into_slot >= 0)

	standalone := `
group o in input.orders by k = o.region into rows {
	where count(rows) > 0
	yield { region: k, n: count(rows) }
}
`
	p2 := expect_ok(t, standalone)
	defer sq.destroy_program(p2)
	gb2 := p2.body.group_block
	testing.expect(t, gb2 != nil)
	testing.expect(t, !gb2.is_nested)
	testing.expect_value(t, gb2.cat, .Sequence)
	testing.expect_value(t, len(gb2.clauses), 1)

	// Enclosing for row variables are out of scope inside the group body.
	expect_err_kind(t, `
for o in input.orders {
	group o by k = o.region into rows {
		yield o.id
	}
}
`, .Scope)

	// `rows` is a Sequence: sequence-consuming aggregates accept it, scalar operators do not.
	expect_err_kind(t, `
group o in input.orders by k = o.region into rows {
	yield rows + 1
}
`, .Type)

	p3 := expect_ok(t, `group o in input.items by k = o.kind into rows { yield k }`)
	defer sq.destroy_program(p3)
	testing.expect_value(t, p3.body.group_block.cat, .Sequence)

	// Per-row for-block lets do not leak into nested group bodies.
	expect_err_kind(t, `
for o in input.orders {
	let label = o.region
	group o by k = label into rows {
		yield { k, label, n: count(rows) }
	}
}
`, .Scope)

	// Non-row outer bindings (top-level let) remain visible in the group body.
	p4 := expect_ok(t, `
let label = 'x';
group o in input.orders by k = o.region into rows {
	yield { k, label }
}
`)
	defer sq.destroy_program(p4)
	testing.expect(t, p4.body.group_block != nil)

	// Limit/offset inside a group body cannot reference enclosing for row bindings.
	expect_err_kind(t, `
for o in input.orders {
	group o by k = o.region into rows {
		limit o.n
		yield k
	}
}
`, .Scope)

	// limit/offset cannot reference group key/rows bindings.
	expect_err_kind(t, `
group o in input.items by k = o.kind into rows {
	limit k
	yield k
}
`, .Scope)
}

@(test)
match_patterns_and_captures :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `
match input {
	null -> 'none',
	true -> 'yes',
	42 -> 'answer',
	-1 -> 'neg',
	'a' -> 'letter',
	{ type: 'svc', value: v } if v > 0 -> v,
	~r/(?<year>[0-9]{4})-(?<month>[0-9]{2})/ -> f"{year}-{month}",
	[head, ...rest] -> head,
	_ -> 'other',
}
`
	p := expect_ok(t, src)
	defer sq.destroy_program(p)
	e := p.body
	testing.expect_value(t, e.kind, .Match)
	testing.expect_value(t, len(e.arms), 9)
	testing.expect_value(t, e.arms[5].pattern.kind, .Record)
	testing.expect(t, e.arms[5].has_guard)
	regex_pat := e.arms[6].pattern
	testing.expect_value(t, regex_pat.kind, .Regex)
	testing.expect(t, regex_pat.pattern_index >= 0)
	testing.expect_value(t, len(regex_pat.captures), 2)
	testing.expect_value(t, regex_pat.captures[0].name, "year")
	testing.expect(t, regex_pat.captures[0].slot >= 0)
	testing.expect_value(t, len(e.arms[7].pattern.items), 1)
	testing.expect(t, e.arms[7].pattern.has_rest)
	testing.expect_value(t, e.arms[7].pattern.rest_name, "rest")
	testing.expect_value(t, e.arms[8].pattern.kind, .Wildcard)

	// Structural pattern literal compiles nested globs/regexes.
	p2 := expect_ok(t, `search(input, ~p{ env: ~g/prod-*/, image: ~r/:latest$/ })`)
	defer sq.destroy_program(p2)
	testing.expect_value(t, len(p2.patterns), 2)
	found_regex := false
	found_glob := false
	for pat in p2.patterns {
		if pat.kind == .Regex { found_regex = true }
		if pat.kind == .Glob { found_glob = true }
	}
	testing.expect(t, found_regex)
	testing.expect(t, found_glob)

	// Named capture that is not declared in the regex is an unknown identifier.
	expect_err_kind(t, `match input { ~r/(?<year>[0-9]{4})/ -> month }`, .Scope)
	// Pattern binders cannot shadow `input`; shadowing a builtin emits a warning (or error under Enforce/Strict_Enforce).
	expect_err_kind(t, `match input { input -> 1 }`, .Syntax)
	{
		p_sh := expect_ok(t, `match input { lower -> 1 }`)
		defer sq.destroy_program(p_sh)
		testing.expect(t, len(p_sh.warnings) > 0)
	}
	expect_err_kind(t, `match input { lower -> 1 }`, .Scope, {shadow_policy = .Enforce})
}

@(test)
update_block_all_verbs_and_scope_rejections :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `
update {
	for s in input.services {
		where s.replicas > 1
		let n = s.replicas
		set s.replicas = 3
		set s.replicas.@style = 'plain'
		set s = absent
	}
	set input.services[0].replicas = 5
	set input.title.&"data-kind" = 'title'
	drop input.temp
	rename input.old -> new_name
	rename input.old2 -> "new-name"
	insert 1 before input.first
	insert 2 after input.last
	append input.tags = 'x'
	prepend input.tags = 'y'
	move input.a before input.b
	move input.c after input.d
	merge input.patch = { a: 1 }
}
`
	p := expect_ok(t, src)
	defer sq.destroy_program(p)
	testing.expect_value(t, p.body_kind, .Update)
	testing.expect_value(t, len(p.update.items), 13)
	testing.expect_value(t, p.update.items[0].kind, .For)
	testing.expect_value(t, p.update.items[0].clauses[0].kind, .Where)
	testing.expect_value(t, p.update.items[0].clauses[1].kind, .Let)
	ch := p.update.items[1].change
	testing.expect_value(t, ch.kind, .Set)
	testing.expect_value(t, p.update.items[2].change.lvalue.kind, .Attr)

	// Root set/drop/insert/move refused; root merge allowed; root fact/attr allowed.
	expect_err_kind(t, `update { set input = 1 }`, .Scope)
	expect_err_kind(t, `update { drop input }`, .Scope)
	expect_err_kind(t, `update { append input = 1 }`, .Scope)
	expect_err_kind(t, `update { move input before input.x }`, .Scope)
	expect_compiles(t, `update { merge input = { a: 1 } }`)
	expect_compiles(t, `update { set input.@comment = [] }`)

	// Update verbs are reserved outside update blocks.
	expect_err(t, `set input.a = 1`)
	expect_err(t, `for x in input { set x.a = 1; yield x }`)
	expect_err(t, `update { assert true }`)
	expect_err_kind(t, `update { where input.ok; set input.a = 1 }`, .Syntax)
	expect_err_kind(t, `update { rename input.@comment -> x }`, .Scope)
	expect_err_kind(t, `update { set unknown.a = 1 }`, .Scope)
}

@(test)
check_block_rules_and_scope_rejections :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `
check {
	assert input.port > 0 else 'bad port'
	warn on input.name: present(input.name)
	for s in input.services {
		where present(s.name)
		let n = s.replicas
		assert n >= 1 else f"bad {s.name}"
		warn on s: s.replicas > 0
		for p in s.ports {
			assert p > 0 and p < 65536
		}
	}
}
`
	p := expect_ok(t, src)
	defer sq.destroy_program(p)
	testing.expect_value(t, p.body_kind, .Check)
	testing.expect_value(t, len(p.check.items), 3)
	testing.expect_value(t, p.check.items[0].kind, .Assert)
	testing.expect(t, p.check.items[0].has_else)
	testing.expect_value(t, p.check.items[1].kind, .Warn)
	testing.expect(t, p.check.items[1].has_on)
	testing.expect_value(t, p.check.items[2].kind, .For)
	testing.expect_value(t, len(p.check.items[2].items), 3)

	// Check verbs outside their scope and update verbs inside check are rejected.
	expect_err(t, `assert true`)
	expect_err(t, `for x in input { assert x.ok; yield x }`)
	expect_err(t, `check { set input.a = 1 }`)
	expect_err(t, `update { warn input.ok }`)
	expect_err_kind(t, `check { where input.ok; assert true }`, .Syntax)
	expect_err_kind(t, `check { assert unknown == 1 }`, .Scope)
}

@(test)
declarations_sources_defs_and_typed_lets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `
shape Customer { id: string, name: string }
shape Order { id: string, customer: Customer, ... }
input: [Order];
source customers: [Customer] = 'customers.csv';
source remote = csv('remote.csv');
let paid = for o in input { where o.paid; yield o };
def n(xs: seq) = count(xs)
def low(s: string) = lower(s)
let total = n(paid);
let first_name = low(input[0].customer.name);
for o in paid {
	yield { id: o.id, first_name, total, c: customers[0] }
}
`
	p := expect_ok(t, src)
	defer sq.destroy_program(p)
	testing.expect_value(t, len(p.decls), 10)
	testing.expect(t, p.input_type != nil)
	testing.expect_value(t, p.input_type.kind, .Array)
	testing.expect_value(t, p.input_type.element.kind, .Named)
	testing.expect_value(t, p.input_type.element.name, "Order")
	testing.expect_value(t, len(p.shapes), 2)

	// A `seq` parameter takes a Sequence directly.
	p2 := expect_ok(t, `def n(xs: seq) = count(xs); n(for x in input { yield x })`)
	defer sq.destroy_program(p2)
	testing.expect_value(t, p2.body.kind, .Call)
	testing.expect_value(t, p2.body.cat, .Value)

	// Value defs auto-map element-wise when given a Sequence argument.
	expect_compiles(t, `def low(s) = lower(s); low('A')`)
	{
		p_map := expect_ok(t, `def low(s) = lower(s); low(for x in input { yield x })`)
		defer sq.destroy_program(p_map)
		testing.expect_value(t, p_map.body.cat, .Sequence)
		testing.expect_value(t, p_map.body.map_arg_idx, 0)
	}

	// No recursion / forward references; host bindings cannot be shadowed; builtin shadowing warns (errors under Enforce).
	expect_err_kind(t, `def f(x) = f(x); f(1)`, .Scope)
	expect_err_kind(t, `let x = y; let y = 1; x`, .Scope)
	{
		p_sh1 := expect_ok(t, `let lower = 1; lower`)
		defer sq.destroy_program(p_sh1)
		testing.expect(t, len(p_sh1.warnings) > 0)
	}
	expect_err_kind(t, `let lower = 1; lower`, .Scope, {shadow_policy = .Enforce})
	expect_err_kind(t, `let input = 1; input`, .Syntax)
	expect_err_kind(t, `let args = 1; args`, .Scope)
	expect_err_kind(t, `let inputs = 1; inputs`, .Scope)
	expect_err_kind(t, `def f(x, x) = x; f(1, 2)`, .Scope)
	expect_err_kind(t, `def f(x) = x; f()`, .Type)
	{
		p_sh2 := expect_ok(t, `source lower = 'a'; lower`)
		defer sq.destroy_program(p_sh2)
		testing.expect(t, len(p_sh2.warnings) > 0)
	}
	expect_err_kind(t, `source lower = 'a'; lower`, .Scope, {shadow_policy = .Enforce})
	expect_err_kind(t, `input: Missing; input`, .Scope)
	expect_err_kind(t, `let x: Missing = 1; x`, .Scope)
	expect_err_kind(t, `input: int; input: int; input`, .Scope)
	expect_err_kind(t, `shape S { a: int }; shape S { b: int }; input`, .Shape)
}

// ---------------------------------------------------------------------------
// Static category checking
// ---------------------------------------------------------------------------

@(test)
sequence_vs_value_categories :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p := expect_ok(t, `input.users[*].email`)
	defer sq.destroy_program(p)
	testing.expect_value(t, p.body.cat, .Sequence)

	// Scalar builtins auto-map element-wise over a single Sequence argument in any parameter position.
	{
		pm := expect_ok(t, `lower(input.users[*].email)`)
		defer sq.destroy_program(pm)
		testing.expect_value(t, pm.body.cat, .Sequence)
		testing.expect_value(t, pm.body.map_arg_idx, 0)
	}
	{
		pm_pos1 := expect_ok(t, `replace('a b', input.pats[*], '-')`)
		defer sq.destroy_program(pm_pos1)
		testing.expect_value(t, pm_pos1.body.cat, .Sequence)
		testing.expect_value(t, pm_pos1.body.map_arg_idx, 1)
	}
	expect_err_kind(t, `input.users[*].email + 'x'`, .Type)
	expect_err_kind(t, `{ emails: input.users[*].email }`, .Type)
	expect_err_kind(t, `input.users[*].email with { @comment: 'x' }`, .Type)
	{
		pm2 := expect_ok(t, `lower(input.users[*].email[0])`)
		defer sq.destroy_program(pm2)
		testing.expect_value(t, pm2.body.cat, .Sequence)
		testing.expect_value(t, pm2.body.map_arg_idx, 0)
	}
	// Passing more than one sequence to single-value parameters is a compile error.
	{
		p_err, errs := sq.compile(`replace(input.a[*], input.b[*], '-')`, {}, context.allocator)
		testing.expect(t, p_err == nil && len(errs) > 0 && errs[0].kind == .Type)
		if len(errs) > 0 {
			testing.expect(t, strings.contains(errs[0].message, "cannot map a call over more than one sequence argument"))
		}
		sq.destroy_errors(errs, context.allocator)
		sq.destroy_program(p_err)
	}
	{
		p_err, errs := sq.compile(`def add(a, b) = a + b; add(input.a[*], input.b[*])`, {}, context.allocator)
		testing.expect(t, p_err == nil && len(errs) > 0 && errs[0].kind == .Type)
		if len(errs) > 0 {
			testing.expect(t, strings.contains(errs[0].message, "cannot map a call over more than one sequence argument"))
		}
		sq.destroy_errors(errs, context.allocator)
		sq.destroy_program(p_err)
	}

	// Sequence-consuming builtins accept sequences.
	expect_compiles(t, `count(input.users[*].email)`)
	expect_compiles(t, `sum(for x in input.nums { yield x })`)
	expect_compiles(t, `str_join(input.users[*].email, ',')`)
	expect_compiles(t, `let emails = input.users[*].email; count(emails)`)
	expect_compiles(t, `zip(for x in input.a { yield x }, for y in input.b { yield y })`)
	expect_compiles(t, `count(inputs)`)
	expect_compiles(t, `lower(inputs)`)
	expect_compiles(t, `count(search(input, ~r/x/))`)

	// Walrus/f-string/interp and array rules.
	expect_err_kind(t, `f"{input.users[*].email}"`, .Type)
	expect_err_kind(t, `[1, input.users[*].email]`, .Type)
	expect_compiles(t, `[input.users[*].email]`)
	expect_compiles(t, `[1, ...input.users[*].email]`)
	expect_err_kind(t, `count(for x in input { yield x }, 1)`, .Type)

	// Sequence-bound let aliases preserve their category.
	p2 := expect_ok(t, `
let paid = for o in input { where o.paid; yield o };
for o in paid { yield o.id }
`)
	defer sq.destroy_program(p2)
	testing.expect_value(t, p2.decls[0].expr.cat, .Sequence)
	testing.expect_value(t, p2.body.for_block.cat, .Sequence)

	// Nested terminal category propagates.
	p3 := expect_ok(t, `for a in input { for b in input { yield b } }`)
	defer sq.destroy_program(p3)
	testing.expect_value(t, p3.body.for_block.cat, .Sequence)

	// Object field values, index/slice bounds, unary operands require values.
	expect_err_kind(t, `input.users[input.users[*].id]`, .Type)
	expect_err_kind(t, `input.users[0:input.users[*].n]`, .Type)
	expect_err_kind(t, `-input.users[*].id`, .Type)
	expect_compiles(t, `input.users[*].id`)
}

// ---------------------------------------------------------------------------
// Pattern and shape compilation
// ---------------------------------------------------------------------------

@(test)
pattern_compilation_and_invalid_patterns :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p := expect_ok(t, `
let a = ~r/^a+$/i;
let b = ~g/prod-*/;
let c = ~r/(?<x>a)(?<y>b)/;
[matches('aaa', a), matches('prod-1', b), present(c)]
`)
	defer sq.destroy_program(p)
	testing.expect_value(t, len(p.patterns), 3)
	regex_count := 0
	glob_count := 0
	for pat in p.patterns {
		testing.expect(t, pat.regex != nil)
		testing.expect(t, len(pat.pattern) > 0)
		switch pat.kind {
		case .Regex:
			regex_count += 1
		case .Glob:
			glob_count += 1
			testing.expect(t, strings.has_prefix(pat.pattern, `\A(?s:`))
			testing.expect(t, strings.has_suffix(pat.pattern, `)\z`))
		case .Structural, .Peg:
		}
	}
	testing.expect_value(t, regex_count, 2)
	testing.expect_value(t, glob_count, 1)

	// Deduplication: two equal regex literals share one compiled entry.
	p3 := expect_ok(t, `let a = ~r/x/; let b = ~r/x/; [a, b]`)
	defer sq.destroy_program(p3)
	testing.expect_value(t, len(p3.patterns), 1)

	// Invalid regex and glob syntax are compile-time pattern errors.
	expect_err_kind(t, `~r/(/`, .Pattern)
	expect_err_kind(t, `~r/[z-a]/`, .Pattern)
	expect_err_kind(t, `~r/[/`, .Lexical)
	expect_err_kind(t, `~g/[abc/`, .Pattern)
	expect_err_kind(t, `~g/{a,b/`, .Pattern)
	expect_err_kind(t, `let p = ~g/[/; p`, .Pattern)
	expect_err_kind(t, `match input { ~r/(/ -> 1, _ -> 0 }`, .Pattern)

	// Flags are mapped onto the regex engine without overflow for long flag runs.
	long_flags := strings.repeat("i", 300)
	defer delete(long_flags)
	flag_src := strings.concatenate({`let p = ~r/abc/`, long_flags, `; present(p)`})
	defer delete(flag_src)
	pf := expect_ok(t, flag_src)
	defer sq.destroy_program(pf)
	testing.expect_value(t, len(pf.patterns), 1)
	testing.expect(t, pf.patterns[0].flags.fold)
}

@(test)
shape_compilation_into_schema_check_plan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `
shape Address {
	street: string,
	zip: string,
}
shape Service {
	name: string,
	team: string,
	replicas: int,
	note?: string?,
	labels: { [string]: string },
	addr: Address,
	when: date,
	at: datetime,
	t: time,
	score: float,
	...
}
shape Closed {
	name: string,
	score: float,
	count: int,
}
input: [Service];
input
`
	p := expect_ok(t, src)
	defer sq.destroy_program(p)
	testing.expect_value(t, len(p.shapes), 3)

	service := &p.shapes[1]
	testing.expect_value(t, service.name, "Service")
	testing.expect(t, service.description.root != rules.NONE)
	testing.expect(t, len(service.description.objects) > 0)

	// Open shape accepts extra fields; optional+nullable note accepts missing/null/string.
	{
		labels := [?]rules.Member_Value{{key = "env", value = "prod"}}
		addr := [?]rules.Member_Value{{key = "street", value = "1 Main"}, {key = "zip", value = "12345"}}
		members := [?]rules.Member_Value{
			{key = "name", value = "api"},
			{key = "team", value = "core"},
			{key = "replicas", value = i64(3)},
			{key = "note", value = rules.Null{}},
			{key = "labels", value = rules.Value(labels[:])},
			{key = "addr", value = rules.Value(addr[:])},
			{key = "when", value = "2026-12-18"},
			{key = "at", value = "2026-12-18T12:30:00Z"},
			{key = "t", value = "12:30:00"},
			{key = "score", value = i64(7)},
			{key = "extra_field", value = "ignored by open shape"},
		}
		res := check.check_value(rules.Value(members[:]), &service.plan)
		defer check.result_destroy(&res)
		testing.expect(t, res.valid)
	}
	{
		// Invalid date format is refused; missing optional note is accepted.
		addr := [?]rules.Member_Value{{key = "street", value = "1 Main"}, {key = "zip", value = "12345"}}
		labels := [?]rules.Member_Value{{key = "env", value = "prod"}}
		members := [?]rules.Member_Value{
			{key = "name", value = "api"},
			{key = "team", value = "core"},
			{key = "replicas", value = i64(3)},
			{key = "labels", value = rules.Value(labels[:])},
			{key = "addr", value = rules.Value(addr[:])},
			{key = "when", value = "not-a-date"},
			{key = "at", value = "2026-12-18T12:30:00Z"},
			{key = "t", value = "12:30:00"},
			{key = "score", value = f64(2.5)},
		}
		res := check.check_value(rules.Value(members[:]), &service.plan)
		defer check.result_destroy(&res)
		testing.expect(t, !res.valid)
	}
	// Time is Local_Time (rejects offset 'Z'); Datetime accepts both offset and local forms.
	{
		p2 := expect_ok(t, `shape T { t: time, dt: datetime }; input: T; input`)
		defer sq.destroy_program(p2)
		tp := &p2.shapes[0].plan
		ok_local := [?]rules.Member_Value{{key = "t", value = "12:30"}, {key = "dt", value = "2026-12-18 12:30"}}
		r1 := check.check_value(rules.Value(ok_local[:]), tp)
		defer check.result_destroy(&r1)
		testing.expect(t, r1.valid)

		bad_zoned_time := [?]rules.Member_Value{{key = "t", value = "12:30:00Z"}, {key = "dt", value = "2026-12-18T12:30:00Z"}}
		r2 := check.check_value(rules.Value(bad_zoned_time[:]), tp)
		defer check.result_destroy(&r2)
		testing.expect(t, !r2.valid)

		bad_dt := [?]rules.Member_Value{{key = "t", value = "12:30:00"}, {key = "dt", value = "2026-12-18"}}
		r3 := check.check_value(rules.Value(bad_dt[:]), tp)
		defer check.result_destroy(&r3)
		testing.expect(t, !r3.valid)
	}

	// Closed shape: float accepts integers, int rejects fractions, extra fields rejected.
	closed := &p.shapes[2]
	testing.expect_value(t, closed.name, "Closed")
	{
		members := [?]rules.Member_Value{
			{key = "name", value = "x"},
			{key = "score", value = i64(42)},
			{key = "count", value = i64(3)},
		}
		res := check.check_value(rules.Value(members[:]), &closed.plan)
		defer check.result_destroy(&res)
		testing.expect(t, res.valid)
	}
	{
		members := [?]rules.Member_Value{
			{key = "name", value = "x"},
			{key = "score", value = f64(42.5)},
			{key = "count", value = i64(3)},
		}
		res := check.check_value(rules.Value(members[:]), &closed.plan)
		defer check.result_destroy(&res)
		testing.expect(t, res.valid)
	}
	{
		members := [?]rules.Member_Value{
			{key = "name", value = "x"},
			{key = "score", value = f64(42.5)},
			{key = "count", value = f64(3.5)},
		}
		res := check.check_value(rules.Value(members[:]), &closed.plan)
		defer check.result_destroy(&res)
		testing.expect(t, !res.valid)
	}
	{
		members := [?]rules.Member_Value{
			{key = "name", value = "x"},
			{key = "score", value = i64(42)},
			{key = "count", value = i64(3)},
			{key = "extra", value = true},
		}
		res := check.check_value(rules.Value(members[:]), &closed.plan)
		defer check.result_destroy(&res)
		testing.expect(t, !res.valid)
	}
	{
		// Missing required member.
		members := [?]rules.Member_Value{
			{key = "name", value = "x"},
			{key = "score", value = i64(42)},
		}
		res := check.check_value(rules.Value(members[:]), &closed.plan)
		defer check.result_destroy(&res)
		testing.expect(t, !res.valid)
	}

	// Shape errors.
	expect_err_kind(t, `shape S { a: int, a: string }; 1`, .Shape)
	expect_err_kind(t, `shape S { a: Missing }; 1`, .Scope)
	expect_err_kind(t, `shape S { a: { [int]: string } }; 1`, .Shape)
	expect_err_kind(t, `shape S { a: int } shape Outer { s: Later } shape Later { x: int } input: Outer; input`, .Scope)
}

// ---------------------------------------------------------------------------
// Depth safety
// ---------------------------------------------------------------------------

@(test)
deep_nesting_returns_clean_depth_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Nested parentheses.
	open_p := strings.repeat("(", 600)
	defer delete(open_p)
	close_p := strings.repeat(")", 600)
	defer delete(close_p)
	paren_src := strings.concatenate({open_p, "1", close_p})
	defer delete(paren_src)
	expect_err_kind(t, paren_src, .Depth)

	// Deep nested array literals.
	open_a := strings.repeat("[", 600)
	defer delete(open_a)
	close_a := strings.repeat("]", 600)
	defer delete(close_a)
	arr_src := strings.concatenate({open_a, "1", close_a})
	defer delete(arr_src)
	expect_err_kind(t, arr_src, .Depth)

	// Deep left-associated operator chain.
	bin_sb := strings.builder_make()
	defer strings.builder_destroy(&bin_sb)
	strings.write_string(&bin_sb, "1")
	for _ in 0 ..< 600 { strings.write_string(&bin_sb, " + 1") }
	bin_src := strings.to_string(bin_sb)
	expect_err_kind(t, bin_src, .Depth)

	// Deep postfix member chain.
	dot_sb := strings.builder_make()
	defer strings.builder_destroy(&dot_sb)
	strings.write_string(&dot_sb, "input")
	for _ in 0 ..< 600 { strings.write_string(&dot_sb, ".a") }
	dot_src := strings.to_string(dot_sb)
	expect_err_kind(t, dot_src, .Depth)

	// Deep nested object literals return Depth (never stack overflow).
	open_o := strings.repeat("{", 1000)
	defer delete(open_o)
	expect_err_kind(t, open_o, .Depth)

	// Explicit max_depth option.
	expect_err_kind(t, `((((((1))))))`, .Depth, {max_depth = 4})

	// A depth-comfortable expression still compiles.
	expect_compiles(t, `((((1 + 2) * 3) - 4))`)
}

@(test)
review_fixes_lexer_parser_checker_and_limits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// min(i64) parses as a single Int literal when wrapped by unary minus.
	p := expect_ok(t, `-9223372036854775808`)
	defer sq.destroy_program(p)
	testing.expect_value(t, p.body.kind, .Int)
	testing.expect_value(t, p.body.int_val, min(i64))
	expect_err(t, `9223372036854775808`)
	expect_err(t, `--9223372036854775808`)

	// Unescaped control characters are rejected in f-strings like normal strings.
	expect_err_kind(t, "f\"a\nb\"", .Lexical)
	expect_compiles(t, `f"a\tb"`)

	// A def returning its `seq` parameter is a Sequence; a `seq` parameter refuses a non-array literal.
	expect_err_kind(t, `def id(xs: seq) = xs; id(input[*]) + 1`, .Type)
	expect_err_kind(t, `def id(xs: seq) = xs; id([1]) + 1`, .Type)
	expect_compiles(t, `def id(xs: seq) = xs; count(id(input[*]))`)
	expect_compiles(t, `def id(xs: seq) = xs; count(id([1]))`)
	expect_err_kind(t, `def id(xs: seq) = xs; id(1)`, .Type)
	expect_err_kind(t, `def id(xs: seq) = xs; id({a: 1})`, .Type)
	expect_err_kind(t, `def f(k, xs: seq) = count(xs); f(1, 'abc')`, .Type)

	// Per-row let bindings inside a for block do not leak into limit/offset or
	// nested group bodies.
	expect_err_kind(t, `for x in input { let n = x.n; limit n; yield x }`, .Scope)
	expect_err_kind(t, `for x in input { let n = x.n; offset n; yield x }`, .Scope)

	// Nested `for` allows `limit`/`offset` to reference enclosing `for` row bindings.
	expect_compiles(t, `for g in input { for x in g.items { limit g.n; offset g.off; yield x } }`)

	// Typed `let` and nested `group` element require single values (not sequences).
	expect_err_kind(t, `let xs: [int] = input[*]; xs`, .Type)
	expect_err_kind(t, `for x in input { let ys: int = x[*]; yield ys }`, .Type)
	expect_err_kind(t, `update { for x in input { let ys: int = x[*]; set x.a = 1 } }`, .Type)
	expect_err_kind(t, `for g in input { group g.items[*] by k = g.k into rows { yield k } }`, .Type)

	// Nullable map keys are rejected in type refs and shapes.
	expect_err_kind(t, `input: { [string?]: int }; input`, .Shape)
	expect_err_kind(t, `shape Bad { m: { [string?]: int } }; input`, .Shape)

	// `seq` param category propagation through `[x, 1]` and `x.a`.
	expect_err_kind(t, `def f(xs: seq) = [xs, 1]; f(input[*])`, .Type)
	expect_err_kind(t, `def f(xs: seq) = xs.a + 1; f(input[*])`, .Type)
	expect_err_kind(t, `def f(xs: seq) = xs.a; f(input[*]) + 1`, .Type)
	expect_compiles(t, `def f(xs: seq) = xs.a; count(f(input[*]))`)
	expect_compiles(t, `def f(xs: seq) = [xs]; f(input[*])`)

	// Default order clause has nulls_first = false when `!has_nulls`.
	{
		p_ord := expect_ok(t, `for x in input { order by x.a; yield x }`)
		defer sq.destroy_program(p_ord)
		testing.expect(t, !p_ord.body.for_block.clauses[0].order_items[0].has_nulls)
		testing.expect(t, !p_ord.body.for_block.clauses[0].order_items[0].nulls_first)
	}

	// Cumulative depth check for `not` and unary `-` under tight max_depth.
	{
		p_d, errs_d := sq.compile(`((not not not true))`, {max_depth = 4})
		testing.expect(t, p_d == nil && len(errs_d) > 0 && errs_d[0].kind == .Depth)
		sq.destroy_errors(errs_d)
		sq.destroy_program(p_d)
		p_u, errs_u := sq.compile(`((---1))`, {max_depth = 4})
		testing.expect(t, p_u == nil && len(errs_u) > 0 && errs_u[0].kind == .Depth)
		sq.destroy_errors(errs_u)
		sq.destroy_program(p_u)
	}
	expect_err_kind(t, `
for x in input {
	let n = x.n
	group x by k = x.k into rows { yield n }
}
`, .Scope)

	// Nested for/update/check and unary chains hit parser depth caps cleanly.
	deep_for: [dynamic]u8
	defer delete(deep_for)
	for _ in 0 ..< 64 { append(&deep_for, "for a in input { ") }
	append(&deep_for, "yield a")
	for _ in 0 ..< 64 { append(&deep_for, " }") }
	expect_err_kind(t, string(deep_for[:]), .Depth, {max_depth = 32})

	deep_update: [dynamic]u8
	defer delete(deep_update)
	append(&deep_update, "update { ")
	for _ in 0 ..< 64 { append(&deep_update, "for a in input { ") }
	append(&deep_update, "set input.a = 1")
	for _ in 0 ..< 64 { append(&deep_update, " }") }
	append(&deep_update, " }")
	expect_err_kind(t, string(deep_update[:]), .Depth, {max_depth = 32})

	deep_check: [dynamic]u8
	defer delete(deep_check)
	append(&deep_check, "check { ")
	for _ in 0 ..< 64 { append(&deep_check, "for a in input { ") }
	append(&deep_check, "assert true")
	for _ in 0 ..< 64 { append(&deep_check, " }") }
	append(&deep_check, " }")
	expect_err_kind(t, string(deep_check[:]), .Depth, {max_depth = 32})

	not_src := strings.repeat("not ", 100)
	defer delete(not_src)
	expect_err_kind(t, not_src, .Depth, {max_depth = 32})

	minus_src := strings.repeat("-", 100)
	defer delete(minus_src)
	expect_err_kind(t, minus_src, .Depth, {max_depth = 32})

	// Deep lvalue chains hit the checker depth cap.
	lv_sb := strings.builder_make()
	defer strings.builder_destroy(&lv_sb)
	strings.write_string(&lv_sb, "update { set input")
	for _ in 0 ..< 100 { strings.write_string(&lv_sb, ".a") }
	strings.write_string(&lv_sb, " = 1 }")
	expect_err_kind(t, strings.to_string(lv_sb), .Depth, {max_depth = 32})

	// P1-5: let aliases of def parameters propagate param_id for value checks and disable simple filter-map on polymorphic yield.
	expect_err_kind(t, `def f(xs: seq) = for r in [1] { let y = xs; yield y + 1 }; f(input[*])`, .Type)
	expect_err_kind(t, `def f(xs: seq) = for r in [1] { let y = xs.a; let z = y.b; yield z + 1 }; f(input[*])`, .Type)
	expect_compiles(t, `def f(xs: seq) = for r in [1] { let y = xs; yield count(y) }; f(input[*])`)
	{
		p_poly := expect_ok(t, `def f(xs: seq) = for r in [1] { yield xs.name }; f(input.items[*])`)
		defer sq.destroy_program(p_poly)
		testing.expect(t, !p_poly.defs[0].expr.for_block.is_simple_filter_map)
	}
	{
		p_poly2 := expect_ok(t, `def f(xs: seq) = for r in [1] { let y = xs; yield y.name }; f(input.items[*])`)
		defer sq.destroy_program(p_poly2)
		testing.expect(t, !p_poly2.defs[0].expr.for_block.is_simple_filter_map)
	}
}

@(test)
call_automap_and_typed_def_params :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Typed parameters: `seq`, any `let` type, on any parameter; `with { @accepts }` is gone.
	expect_compiles(t, `def f(x: int) = x + 1; f(1)`)
	expect_compiles(t, `def f(xs: seq) = count(xs); f(input[*])`)
	expect_compiles(t, `shape P { x: int }; def f(p: P, q: { y: [string?] }?, n: any) = [p.x, q, n]; f(input, null, 1)`)
	expect_compiles(t, `def f(k: int, xs: seq, ys: seq) = count(xs) + count(ys) + k; f(1, input[*], [2, 3])`)
	expect_err_kind(t, `def f(x) with { @accepts: value } = x; f(1)`, .Syntax)
	expect_err_kind(t, `def f(x: seq?) = x; f(1)`, .Syntax)
	expect_err_kind(t, `def f(x: Missing) = x; f(1)`, .Scope)

	// A single-value parameter (typed or untyped, in any position) auto-maps over a Sequence argument.
	{
		p := expect_ok(t, `def f(x: int) = x; f(input[*])`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.map_arg_idx, 0)
		testing.expect_value(t, p.body.cat, .Sequence)
	}
	{
		p := expect_ok(t, `def f(k, x: int) = k + x; f(1, input[*])`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.map_arg_idx, 1)
		testing.expect_value(t, p.body.cat, .Sequence)
	}
	{
		p := expect_ok(t, `def biggest(x) = max(x); biggest(input[*])`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.map_arg_idx, 0)
		testing.expect_value(t, p.body.cat, .Sequence)
	}

	// A `seq` parameter takes a Sequence or array whole, and refuses a non-array literal.
	expect_compiles(t, `def biggest(xs: seq) = max(xs); biggest([1, 2])`)
	{
		p, errs := sq.compile(`def biggest(xs: seq) = max(xs); biggest('ab')`, {}, context.allocator)
		testing.expect(t, p == nil && len(errs) > 0 && errs[0].kind == .Type)
		if len(errs) > 0 {
			testing.expect(t, strings.contains(errs[0].message, "parameter 'xs' of 'biggest'"))
		}
		sq.destroy_errors(errs, context.allocator)
		sq.destroy_program(p)
	}

	// Overloading on the first parameter's kind: one value and one `seq` overload; same kinds rejected.
	{
		p := expect_ok(t, `
def biggest(x) = max(x)
def biggest(xs: seq) = count(xs);
[biggest([1, 9]), biggest([1, 9][*])]
`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.defs), 2)
		testing.expect_value(t, p.body.items[0].expr.call_def, 0)
		testing.expect_value(t, p.body.items[0].expr.map_arg_idx, -1)
		testing.expect_value(t, p.body.items[1].expr.call_def, 1)
		testing.expect_value(t, p.body.items[1].expr.map_arg_idx, -1)
	}
	expect_err_kind(t, `def f(x) = x; def f(y: int) = y; f(1)`, .Scope)
	expect_err_kind(t, `def f(xs: seq) = count(xs); def f(ys: seq, n) = count(ys); f(input[*])`, .Scope)
	expect_compiles(t, `def f(x, ys: seq) = x; def f(xs: seq) = count(xs); [f(1, [2]), f(input[*])]`)
}

@(test)
destructuring_let_or_patterns_contextual_keywords_and_warnings :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Destructuring let at top-level and inside for/group/update/check.
	expect_compiles(t, `let { host, port, ...extra } = input.db; [host, port, extra]`)
	expect_compiles(t, `let [first, ...rest] = input.items; [first, rest]`)
	expect_compiles(t, `for x in input { let { a, b } = x; yield a + b }`)
	expect_compiles(t, `update { for x in input { let { a } = x; set x.b = a } }`)
	expect_compiles(t, `check { for x in input { let { a } = x; assert a > 0 } }`)
	expect_err_kind(t, `let { a } = input[*]; a`, .Type)
	expect_err_kind(t, `for x in input { let [a] = x[*]; yield a }`, .Type)

	// `match` `or`-patterns unify slots across alternatives and reject mismatched variable sets.
	{
		p := expect_ok(t, `match input { 200 or 201 or 204 -> 'ok', { a: v } or { b: v } -> v, _ -> 'err' }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.arms[0].pattern.kind, .Or)
		testing.expect_value(t, len(p.body.arms[0].pattern.alts), 3)
		or1 := p.body.arms[1].pattern
		testing.expect_value(t, or1.kind, .Or)
		testing.expect_value(t, or1.alts[0].fields[0].pattern.slot, or1.alts[1].fields[0].pattern.slot)
	}
	expect_err_kind(t, `match input { { a: x } or { b: y } -> x, _ -> 0 }`, .Pattern)
	expect_err_kind(t, `match input { { a: x } or 1 -> 0, _ -> 0 }`, .Pattern)

	// Contextual keywords are silent under Warn and Enforce, and error under Strict_Enforce.
	{
		p := expect_ok(t, `let order = 1; let limit = 2; let set = 3; let update = 4; let check = 5; let source = 6; let shape = 7; let on = 8; order + limit + set + update + check + source + shape + on`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 0)
	}
	{
		p := expect_ok(t, `let order = 1; order`, {shadow_policy = .Enforce})
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 0)
	}
	expect_err_kind(t, `let order = 1; order`, .Scope, {shadow_policy = .Strict_Enforce})
	{
		p := expect_ok(t, `let count = 10; count + 1`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 1)
		if len(p.warnings) == 1 {
			testing.expect(t, strings.contains(p.warnings[0].message, "shadows builtin 'count'"))
		}
	}
	{
		p := expect_ok(t, `let count = 10; count + 1`, {shadow_policy = .Disabled})
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 0)
	}
	expect_err_kind(t, `let count = 10; count + 1`, .Scope, {shadow_policy = .Enforce})
	expect_err_kind(t, `let count = 10; count + 1`, .Scope, {shadow_policy = .Strict_Enforce})
	// Calling a shadowed variable emits "'<name>' is a variable, not a function" in ALL 4 modes including Disabled.
	for pol in ([4]sq.Shadow_Policy{.Warn, .Disabled, .Enforce, .Strict_Enforce}) {
		p, errs := sq.compile(`let count = 10; count(input)`, {shadow_policy = pol}, context.allocator)
		testing.expect(t, p == nil && len(errs) > 0 && errs[0].kind == .Scope)
		sq.destroy_errors(errs, context.allocator)
		sq.destroy_program(p)
	}

	// Option B object and array insert syntax; legacy `insert before lv = val` is rejected.
	expect_compiles(t, `update { insert replicas = 3 before input.host; insert "x-new" = 1 after input.host; insert [input.k] = 2 before input.host; insert 99 before input.tags[0] }`)
	expect_err_kind(t, `update { insert before input.tags[0] = 99 }`, .Syntax)
}

@(test)
header_where_on_for_and_group_parse_and_check :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Basic header `where` on `for`.
	{
		p := expect_ok(t, `for x in input where x.active { yield x.id }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.kind, .For)
		testing.expect_value(t, len(p.body.for_block.clauses), 1)
		if len(p.body.for_block.clauses) == 1 {
			testing.expect_value(t, p.body.for_block.clauses[0].kind, .Where)
		}
	}

	// Object literal inside header `where` before `{`.
	{
		p := expect_ok(t, `for x in input where x == { a: 1 } { yield x }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.kind, .For)
		testing.expect_value(t, len(p.body.for_block.clauses), 1)
		if len(p.body.for_block.clauses) == 1 {
			cl := p.body.for_block.clauses[0]
			testing.expect_value(t, cl.kind, .Where)
			testing.expect_value(t, cl.expr.kind, .Binary)
			testing.expect_value(t, cl.expr.b.kind, .Object)
		}
	}

	// Header `where` composes before body `where` clauses.
	{
		p := expect_ok(t, `for x in input where x.a > 0 { where x.b > 0; yield x }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.body.for_block.clauses), 2)
		if len(p.body.for_block.clauses) == 2 {
			testing.expect_value(t, p.body.for_block.clauses[0].kind, .Where)
			testing.expect_value(t, p.body.for_block.clauses[1].kind, .Where)
		}
	}

	// Header `where` on top-level `group` (with and without `by`).
	{
		p := expect_ok(t, `group r in input by k = r.k into rows where count(rows) > 1 { yield { k, n: count(rows) } }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.kind, .Group)
		testing.expect_value(t, len(p.body.group_block.clauses), 1)
		if len(p.body.group_block.clauses) == 1 {
			testing.expect_value(t, p.body.group_block.clauses[0].kind, .Where)
		}
	}
	expect_compiles(t, `group r in input into rows where count(rows) > 0 { yield count(rows) }`)

	// Pre-group header `where` on `for` + post-group header `where` on nested `group`.
	{
		p := expect_ok(t, `for r in input where r.ok { group r by k = r.k into rows where count(rows) > 1 { yield k } }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.kind, .For)
		testing.expect_value(t, len(p.body.for_block.clauses), 1)
		testing.expect_value(t, p.body.for_block.clauses[0].kind, .Where)
		testing.expect_value(t, p.body.for_block.terminal, .Nested)
		ng := p.body.for_block.nested
		testing.expect(t, ng != nil && ng.kind == .Group)
		if ng != nil && ng.kind == .Group {
			testing.expect_value(t, len(ng.group_block.clauses), 1)
			testing.expect_value(t, ng.group_block.clauses[0].kind, .Where)
		}
	}

	// Header `where` on `update` and `check` `for` loops (including composing with inner clauses).
	expect_compiles(t, `update { for b in input.items where b.active { where b.v > 0; set b.v = 1 } }`)
	expect_compiles(t, `check { for s in input.services where s.env == "prod" { let min_r = 2; assert s.replicas >= min_r else "too few" } }`)

	// Missing condition after header `where` and duplicate header `where` fail cleanly with syntax errors.
	expect_err_kind(t, `for x in input where { yield x }`, .Syntax)
	expect_err_kind(t, `group r in input by k = r.k into rows where { yield k }`, .Syntax)
	expect_err_kind(t, `update { for x in input where { set x.a = 1 } }`, .Syntax)
	expect_err_kind(t, `check { for x in input where { assert x.ok } }`, .Syntax)
	expect_err_kind(t, `for x in input where x.a > 0 where x.b > 0 { yield x }`, .Syntax)
}

@(test)
round2_implicit_modes_absent_pattern_and_with_precedence :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Implicit `.Check` mode: shape-only, unwrapped assert/warn/for, bare boolean expr, explicit check, update rejected.
	{
		p := expect_ok(t, `shape S { id: string, port: int } input: S;`, {implicit_mode = .Check})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Check)
		testing.expect(t, p.check != nil && len(p.check.items) == 0)
	}
	{
		p := expect_ok(t, `assert input.port > 0; warn input.tls else "no tls"`, {implicit_mode = .Check})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Check)
		testing.expect_value(t, len(p.check.items), 2)
		testing.expect_value(t, p.check.items[0].kind, .Assert)
		testing.expect_value(t, p.check.items[1].kind, .Warn)
	}
	{
		p := expect_ok(t, `for s in input.services where s.env == "prod" { assert s.replicas >= 2 }`, {implicit_mode = .Check})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Check)
		testing.expect_value(t, len(p.check.items), 1)
		testing.expect_value(t, p.check.items[0].kind, .For)
	}
	{
		p := expect_ok(t, `input.port > 0`, {implicit_mode = .Check})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Check)
		testing.expect_value(t, len(p.check.items), 1)
		testing.expect_value(t, p.check.items[0].kind, .Assert)
		testing.expect_value(t, p.check.items[0].offset, 0)
	}
	{
		p := expect_ok(t, `check { assert input.port > 0 }`, {implicit_mode = .Check})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Check)
		testing.expect_value(t, len(p.check.items), 1)
	}
	expect_err_kind(t, `update { set input.a = 1 }`, .Syntax, {implicit_mode = .Check})

	// 2. Implicit `.Update` mode: unwrapped verbs, for loops, decls + verbs, explicit update, check/expr rejected.
	{
		p := expect_ok(t, `set input.a = 2; insert b = 3 after input.a`, {implicit_mode = .Update})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Update)
		testing.expect_value(t, len(p.update.items), 2)
		testing.expect_value(t, p.update.items[0].change.kind, .Set)
		testing.expect_value(t, p.update.items[1].change.kind, .Insert)
	}
	{
		p := expect_ok(t, `let v = 2; for b in input.items where b.ok { set b.v = v; drop b.old }`, {implicit_mode = .Update})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Update)
		testing.expect_value(t, len(p.decls), 1)
		testing.expect_value(t, len(p.update.items), 1)
		testing.expect_value(t, p.update.items[0].kind, .For)
	}
	{
		p := expect_ok(t, `update { set input.a = 2 }`, {implicit_mode = .Update})
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body_kind, sq.Body_Kind.Update)
		testing.expect_value(t, len(p.update.items), 1)
	}
	expect_err_kind(t, `check { assert true }`, .Syntax, {implicit_mode = .Update})
	expect_err_kind(t, `input.a + 1`, .Syntax, {implicit_mode = .Update})
	expect_err_kind(t, `let x = 1;`, .Syntax, {implicit_mode = .Update})

	// 3. Explicit `absent` pattern in `match`, `or`-patterns, record patterns, and `~p{...}`.
	{
		p := expect_ok(t, `match input.missing { absent -> "m", absent or null -> "e", { host: h, tls: absent } -> h, _ -> "p" }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.arms[0].pattern.kind, .Absent)
		testing.expect_value(t, p.body.arms[1].pattern.kind, .Or)
		testing.expect_value(t, p.body.arms[1].pattern.alts[0].kind, .Absent)
		testing.expect_value(t, p.body.arms[1].pattern.alts[1].kind, .Null)
		testing.expect_value(t, p.body.arms[2].pattern.kind, .Record)
		testing.expect_value(t, p.body.arms[2].pattern.fields[1].pattern.kind, .Absent)
	}
	{
		p := expect_ok(t, `matches(input.missing, ~p{ absent }) and matches(input, ~p{ host: _, tls: absent }) and matches(input.x, ~p{ absent or null })`)
		defer sq.destroy_program(p)
	}

	// 4. `with { ... }` left-associative, tighter than comparisons and looser than `??` and arithmetic.
	{
		p1 := expect_ok(t, `(input with { @comment: "a" }).@comment`)
		defer sq.destroy_program(p1)
		testing.expect_value(t, p1.body.kind, .Fact)
		testing.expect_value(t, p1.body.base.kind, .With)

		p2 := expect_ok(t, `trim(input.name) with { @comment: "a" }`)
		defer sq.destroy_program(p2)
		testing.expect_value(t, p2.body.kind, .With)
		testing.expect_value(t, p2.body.base.kind, .Call)

		p3 := expect_ok(t, `(trim(input.name) with { @comment: "a" }).@comment`)
		defer sq.destroy_program(p3)
		testing.expect_value(t, p3.body.kind, .Fact)
		testing.expect_value(t, p3.body.base.kind, .With)
		testing.expect_value(t, p3.body.base.base.kind, .Call)

		p4 := expect_ok(t, `1 + 2 with { @comment: "sum" }`)
		defer sq.destroy_program(p4)
		testing.expect_value(t, p4.body.kind, .With)
		testing.expect_value(t, p4.body.base.kind, .Binary)

		p5 := expect_ok(t, `input with { @comment: "a" } == input`)
		defer sq.destroy_program(p5)
		testing.expect_value(t, p5.body.kind, .Binary)
		testing.expect_value(t, p5.body.op, .Eq)
		testing.expect_value(t, p5.body.a.kind, .With)
	}
}

@(test)
regex_fragment_composition_compile :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Basic %{frag}, %{frag:name}, and %{frag:name:int|float|bool}.
	{
		p := expect_ok(t, `
			let uint = ~r/\d+/;
			let flt = ~r/-?\d+(?:\.\d+)?/;
			let flag = ~r/true|false/i;
			let line = ~r/^%{uint} %{uint:status:int} %{flt:ms:float} %{flag:ok:bool}$/;
			matches(input, line)
		`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.patterns), 4)
		cp := p.patterns[3]
		testing.expect_value(t, cp.pattern, `^(?:\d+) (?<status>\d+) (?<ms>-?\d+(?:\.\d+)?) (?<ok>(?i:true|false))$`)
		testing.expect_value(t, len(cp.capture_types), 4)
		testing.expect_value(t, cp.capture_types[0], .String)
		testing.expect_value(t, cp.capture_types[1], .Int)
		testing.expect_value(t, cp.capture_types[2], .Float)
		testing.expect_value(t, cp.capture_types[3], .Bool)
		// Plain fragments without typed captures keep capture_types == nil.
		testing.expect(t, p.patterns[0].capture_types == nil)
	}

	// 2. Untyped and typed patterns with identical expanded regex are kept distinct.
	{
		p := expect_ok(t, `
			let uint = ~r/\d+/;
			let a = ~r/^%{uint:n}$/;
			let b = ~r/^%{uint:n:int}$/;
			[matches(input, a), matches(input, b)]
		`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.patterns), 3)
		testing.expect(t, p.patterns[1].capture_types == nil)
		testing.expect_value(t, len(p.patterns[2].capture_types), 2)
		testing.expect_value(t, p.patterns[2].capture_types[1], .Int)
	}

	// 3. Nested / transitive composition (a -> b -> c) including inherited typed captures.
	{
		p := expect_ok(t, `
			let oct = ~r/\d+/;
			let ver = ~r/%{oct}\.%{oct}/;
			let tag = ~r/^v%{ver:version}$/;
			matches(input, tag)
		`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.patterns[2].pattern, `^v(?<version>(?:\d+)\.(?:\d+))$`)
	}
	{
		p := expect_ok(t, `
			let host = ~r/[a-z]+/;
			let uint = ~r/\d+/;
			let hp = ~r/%{host:h}:%{uint:port:int}/;
			let full = ~r/^%{hp} %{uint:status:int}$/;
			matches(input, full)
		`)
		defer sq.destroy_program(p)
		cp := p.patterns[len(p.patterns) - 1]
		testing.expect_value(t, len(cp.capture_types), 4)
		testing.expect_value(t, cp.capture_types[1], .String)
		testing.expect_value(t, cp.capture_types[2], .Int)
		testing.expect_value(t, cp.capture_types[3], .Int)
	}

	// 4. Escaping `\%{`, `\\%{a}`, and bare `%`.
	{
		p := expect_ok(t, `
			let a = ~r/\d+/;
			let lit = ~r/\%{not_a_frag}/;
			let bs = ~r/\\%{a}/;
			let pct = ~r/100%/;
			[matches(input, lit), matches(input, bs), matches(input, pct)]
		`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.patterns[1].pattern, `%{not_a_frag}`)
		testing.expect_value(t, p.patterns[2].pattern, `\\(?:\d+)`)
		testing.expect_value(t, p.patterns[3].pattern, `100%`)
	}

	// 5. Match arm binding of named captures from %{frag:name} and %{frag:name:int}.
	expect_compiles(t, `
		let word = ~r/\w+/;
		match input {
			~r/^%{word:k}=%{word:v:int}$/ -> { k, v: v + 1 },
			_ -> null,
		}
	`)

	// 6. Block-level `let` regex fragments and shadowing.
	expect_compiles(t, `
		let a = ~r/\d+/;
		for x in input {
			let b = ~r/[a-z]+/;
			let a = ~r/%{b}:%{a}/;
			yield matches(x, ~r/^%{a}$/)
		}
	`)
	// Shadowing a regex binding with a non-regex binding in an inner scope fails.
	expect_err_kind(t, `
		let a = ~r/\d+/;
		for x in input {
			let a = 1;
			yield matches(x, ~r/^%{a}$/)
		}
	`, .Type)

	// 7. Flagged fragments & /x interaction compile cleanly.
	expect_compiles(t, `
		let phrase = ~r/hello world/;
		let xfrag = ~r/\d+ # comment/x;
		let p1 = ~r/ %{phrase:p} /x;
		let p2 = ~r/^%{xfrag:n:int}$/;
		[matches(input, p1), matches(input, p2)]
	`)

	// 8. Compile-time validation errors.
	expect_err_kind(t, `~r/foo%{unterminated/`, .Pattern)
	expect_err_kind(t, `~r/%{}/`, .Pattern)
	expect_err_kind(t, `~r/%{123}/`, .Pattern)
	expect_err_kind(t, `~r/%{a-b}/`, .Pattern)
	expect_err_kind(t, `~r/%{unknown_frag}/`, .Scope)
	expect_err_kind(t, `let x = 1; ~r/%{x}/`, .Type)
	expect_err_kind(t, `let x = input.pat; ~r/%{x}/`, .Type)
	expect_err_kind(t, `let g = ~g/*.txt/; ~r/%{g}/`, .Type)
	expect_err_kind(t, `def f(p) = ~r/%{p}/; f('a')`, .Type)
	expect_err_kind(t, `~r/%{input}/`, .Type)
	expect_err_kind(t, `let a = ~r/\d+/; ~r/%{a:}/`, .Pattern)
	expect_err_kind(t, `let a = ~r/\d+/; ~r/%{a:123}/`, .Pattern)
	expect_err_kind(t, `let a = ~r/\d+/; ~r/%{a:_}/`, .Pattern)
	expect_err_kind(t, `let a = ~r/\d+/; ~r/%{a:n:str}/`, .Pattern)
	expect_err_kind(t, `let a = ~r/\d+/; ~r/%{a:n:int:extra}/`, .Pattern)

	// 9. Exponential expansion size cap returns a clean .Pattern error.
	expect_err_kind(t, `
		let a = ~r/0123456789abcdef/;
		let b = ~r/%{a}%{a}%{a}%{a}/;
		let c = ~r/%{b}%{b}%{b}%{b}/;
		let d = ~r/%{c}%{c}%{c}%{c}/;
		let e = ~r/%{d}%{d}%{d}%{d}/;
		let f = ~r/%{e}%{e}%{e}%{e}/;
		let g = ~r/%{f}%{f}%{f}%{f}/;
		matches(input, g)
	`, .Pattern)
}

@(test)
inline_object_types_parse_compile_and_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. `input: { services: [Svc] };` parses, compiles, and validates via `eval_check`.
	{
		q := `
shape Svc { name: string, replicas: int }
input: { services: [Svc] };
check { assert count(input.services) > 0 }
`
		p := expect_ok(t, q)
		defer sq.destroy_program(p)
		testing.expect(t, p.input_type != nil && p.input_type.is_inline)
		testing.expect(t, !p.input_type.open)
		testing.expect_value(t, len(p.input_type.fields), 1)
		testing.expect_value(t, p.input_type.fields[0].name, "services")
		testing.expect_value(t, len(p.shapes), 2)

		ok_inp, ok1 := build_jsonc_input(&h, `{"services":[{"name":"api","replicas":2}]}`)
		testing.expect(t, ok1)
		if ok1 {
			defer query.release(&h, ok_inp)
			findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = ok_inp}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 0)
			sq.destroy_findings(findings, context.allocator)
		}

		bad_inp, ok2 := build_jsonc_input(&h, `{"services":[{"name":"api","replicas":"bad"}],"extra":1}`)
		testing.expect(t, ok2)
		if ok2 {
			defer query.release(&h, bad_inp)
			findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = bad_inp}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expectf(t, len(findings) >= 2, "expected >= 2 findings, got %d", len(findings))
			saw_rep, saw_extra := false, false
			for f in findings {
				if f.path == "/services/0/replicas" { saw_rep = true }
				if f.path == "/extra" { saw_extra = true }
			}
			testing.expect(t, saw_rep && saw_extra)
			sq.destroy_findings(findings, context.allocator)
		}
	}

	// 2. Nested inline object inside a named shape: `shape S { meta: { env: string, tags?: { [string]: string } } }`.
	{
		q := `shape S { meta: { env: string, tags?: { [string]: string } } } input: S; check {}`
		p := expect_ok(t, q)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.shapes), 1)

		for valid_src in ([]string{
			`{"meta":{"env":"prod"}}`,
			`{"meta":{"env":"prod","tags":{"team":"core"}}}`,
		}) {
			inp, ok := build_jsonc_input(&h, valid_src)
			testing.expect(t, ok)
			if ok {
				defer query.release(&h, inp)
				findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = inp}, context.allocator)
				testing.expect_value(t, st, query.Status.Ok)
				testing.expectf(t, len(findings) == 0, "expected 0 findings for %s, got %d", valid_src, len(findings))
				sq.destroy_findings(findings, context.allocator)
			}
		}

		bad_inp, ok := build_jsonc_input(&h, `{"meta":{"env":42,"tags":{"k":99}}}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, bad_inp)
			findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = bad_inp}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expectf(t, len(findings) >= 2, "expected >= 2 nested findings, got %d", len(findings))
			saw_env, saw_tag := false, false
			for f in findings {
				if f.path == "/meta/env" { saw_env = true }
				if f.path == "/meta/tags/k" { saw_tag = true }
			}
			testing.expect(t, saw_env && saw_tag)
			sq.destroy_findings(findings, context.allocator)
		}
	}

	// 3. Open inline object `{ id: int, opt?: string, ... }`, nullable `{ id: int }?`, and array of inline objects.
	{
		p_open := expect_ok(t, `input: { id: int, opt?: string, ... }; check {}`)
		defer sq.destroy_program(p_open)
		testing.expect(t, p_open.input_type.is_inline && p_open.input_type.open)
		inp, ok := build_jsonc_input(&h, `{"id":1,"extra":true}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			findings, st := sq.eval_check(p_open, &h, sq.Eval_Options{input = inp}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 0)
			sq.destroy_findings(findings, context.allocator)
		}
		bad, ok2 := build_jsonc_input(&h, `{"id":1,"opt":99}`)
		testing.expect(t, ok2)
		if ok2 {
			defer query.release(&h, bad)
			findings, st := sq.eval_check(p_open, &h, sq.Eval_Options{input = bad}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 1)
			if len(findings) == 1 { testing.expect_value(t, findings[0].path, "/opt") }
			sq.destroy_findings(findings, context.allocator)
		}
	}
	{
		p_null := expect_ok(t, `input: { id: int }?; check {}`)
		defer sq.destroy_program(p_null)
		findings, st := sq.eval_check(p_null, &h, sq.Eval_Options{input = query.NULL}, context.allocator)
		testing.expect_value(t, st, query.Status.Ok)
		testing.expect_value(t, len(findings), 0)
		sq.destroy_findings(findings, context.allocator)
	}
	{
		p_arr := expect_ok(t, `input: [{ id: int, ... }]; check {}`)
		defer sq.destroy_program(p_arr)
		bad, ok := build_jsonc_input(&h, `[{"id":1},{"id":"oops"}]`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, bad)
			findings, st := sq.eval_check(p_arr, &h, sq.Eval_Options{input = bad}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 1)
			if len(findings) == 1 { testing.expect_value(t, findings[0].path, "/1/id") }
			sq.destroy_findings(findings, context.allocator)
		}
	}
	expect_compiles(t, `input: {}; input`)
	expect_compiles(t, `input: { ... }; input`)

	// 4. Invalid inline object types fail with clear compile errors.
	expect_err_kind(t, `input: { a: int, a: string }; input`, .Shape)
	expect_err_kind(t, `input: { s: Missing }; input`, .Scope)
	expect_err_kind(t, `input: { m: { [int]: string } }; input`, .Shape)
	expect_err_kind(t, `input: { ..., a: int }; input`, .Syntax)
	expect_err_kind(t, `input: { a int }; input`, .Syntax)
	expect_err_kind(t, `input: { 123: int }; input`, .Syntax)
}

@(test)
check_block_let_and_continue_after_shape_err :: proc(t: ^testing.T) {
	testkit.deadline(t)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	// 1. Top-level `let` inside `check { ... }` (including before `for` and interleaved between `assert`s).
	{
		q := `check {
			let max_r = 5
			for s in input.services {
				assert s.replicas <= max_r else f"{s.name} too many"
			}
			let { min_r } = input.limits
			assert min_r >= 1 else "min_r too low"
		}`
		p := expect_ok(t, q)
		defer sq.destroy_program(p)
		inp, ok := build_jsonc_input(&h, `{"services":[{"name":"api","replicas":3},{"name":"worker","replicas":8}],"limits":{"min_r":0}}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = inp}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 2)
			if len(findings) == 2 {
				testing.expect_value(t, findings[0].message, "worker too many")
				testing.expect_value(t, findings[1].message, "min_r too low")
			}
			sq.destroy_findings(findings, context.allocator)
		}
	}

	// 2. Unwrapped `check --sq` with top-level `let` (semicolon, newline, and interleaved after `assert`).
	for q in ([]string{
		`let max_r = 5; assert input.r <= max_r else "too high"`,
		"let max_r = 5\nassert input.r <= max_r else \"too high\"",
		`assert input.ok; let max_r = 5; assert input.r <= max_r else "too high"`,
	}) {
		p := expect_ok(t, q, {implicit_mode = .Check})
		defer sq.destroy_program(p)
		inp, ok := build_jsonc_input(&h, `{"ok":true,"r":9}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = inp}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			testing.expect_value(t, len(findings), 1)
			if len(findings) == 1 {
				testing.expect_value(t, findings[0].message, "too high")
			}
			sq.destroy_findings(findings, context.allocator)
		}
	}

	// `let` scope checks inside `check { ... }` and `where` still rejected at check block top level.
	expect_err_kind(t, `check { assert x == 1; let x = 1 }`, .Scope)
	expect_err_kind(t, `check { let x = 1; let x = 2; assert x == 2 }`, .Scope)
	expect_err_kind(t, `check { where input.ok; assert true }`, .Syntax)

	// 3. Continue running `check { ... }` findings even after `input: Shape` violations.
	{
		q := `
shape Svc { name: string, replicas: int }
input: { services: [Svc], secret: string };
let bad_pw = "hunter2";
check {
	for s in input.services {
		assert s.replicas >= 2 else f"{s.name} low"
	}
	assert input.secret != bad_pw else "leaked secret"
}
`
		p := expect_ok(t, q)
		defer sq.destroy_program(p)
		inp, ok := build_jsonc_input(&h, `{"services":[{"name":"api","replicas":"bad"},{"name":"web","replicas":1}],"secret":"hunter2"}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = inp}, context.allocator)
			testing.expect_value(t, st, query.Status.Ok)
			saw_shape, saw_low, saw_secret := false, false, false
			for f in findings {
				testing.expect_value(t, f.severity, sq.Check_Severity.Error)
				if f.path == "/services/0/replicas" { saw_shape = true }
				if f.message == "web low" { saw_low = true }
				if f.message == "leaked secret" { saw_secret = true }
			}
			testing.expectf(t, saw_shape && saw_low && saw_secret,
				"expected shape + web low + leaked secret findings, got %d findings (shape=%v low=%v secret=%v)",
				len(findings), saw_shape, saw_low, saw_secret)
			sq.destroy_findings(findings, context.allocator)
		}
	}

	// 4. Continue running `check { ... }` after `source: Shape` violation; shape error preserved when assertions pass.
	{
		q := `
shape Row { count: int }
source owners: [Row] = "owners.csv";
check {
	assert input.ok else "input not ok"
}
`
		p := expect_ok(t, q)
		defer sq.destroy_program(p)
		main_bad, ok1 := build_jsonc_input(&h, `{"ok":false}`)
		main_ok, ok2 := build_jsonc_input(&h, `{"ok":true}`)
		src_bad, ok3 := build_jsonc_input(&h, `[{"count":"oops"}]`)
		testing.expect(t, ok1 && ok2 && ok3)
		if ok1 && ok2 && ok3 {
			defer query.release(&h, main_bad)
			defer query.release(&h, main_ok)
			defer query.release(&h, src_bad)
			srcs := make(map[string]query.Value, 1, context.allocator)
			defer delete(srcs)
			srcs["owners"] = src_bad
			sfiles := make(map[string]string, 1, context.allocator)
			defer delete(sfiles)
			sfiles["owners"] = "owners.csv"

			// Both source shape error and failing input assertion are emitted.
			f1, st1 := sq.eval_check(p, &h, sq.Eval_Options{
				input = main_bad, sources = srcs, source_files = sfiles, source_file = "app.json",
			}, context.allocator)
			testing.expect_value(t, st1, query.Status.Ok)
			testing.expect_value(t, len(f1), 2)
			if len(f1) == 2 {
				testing.expect_value(t, f1[0].file, "owners.csv")
				testing.expect_value(t, f1[0].path, "/0/count")
				testing.expect_value(t, f1[1].file, "app.json")
				testing.expect_value(t, f1[1].message, "input not ok")
			}
			sq.destroy_findings(f1, context.allocator)

			// Even when assertions pass, source shape error finding is still returned with `.Error` severity.
			f2, st2 := sq.eval_check(p, &h, sq.Eval_Options{
				input = main_ok, sources = srcs, source_files = sfiles, source_file = "app.json",
			}, context.allocator)
			testing.expect_value(t, st2, query.Status.Ok)
			testing.expect_value(t, len(f2), 1)
			if len(f2) == 1 {
				testing.expect_value(t, f2[0].severity, sq.Check_Severity.Error)
				testing.expect_value(t, f2[0].file, "owners.csv")
			}
			sq.destroy_findings(f2, context.allocator)
		}
	}

	// 5. Required `let` runtime error still aborts `eval_check` even after a shape violation.
	{
		p := expect_ok(t, `input: { n: int }; let bad = 1 / 0; check { assert bad > 0 }`)
		defer sq.destroy_program(p)
		inp, ok := build_jsonc_input(&h, `{"n":"oops"}`)
		testing.expect(t, ok)
		if ok {
			defer query.release(&h, inp)
			findings, st := sq.eval_check(p, &h, sq.Eval_Options{input = inp}, context.allocator)
			testing.expect(t, st != .Ok)
			testing.expect_value(t, len(findings), 0)
			sq.destroy_findings(findings, context.allocator)
			query.clear_error(&h)
		}
	}
}

@(test)
clearer_compile_errors_and_match_pattern_warn :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Self-recursive `def` emits a clear non-recursive `.Scope` error.
	{
		p, errs := sq.compile(`def f(x) = f(x); f(1)`, {}, context.allocator)
		defer sq.destroy_program(p)
		defer sq.destroy_errors(errs, context.allocator)
		testing.expect(t, p == nil && len(errs) > 0)
		if len(errs) > 0 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Scope)
			testing.expectf(t, strings.contains(errs[0].message, "def functions are non-recursive ('f' cannot call itself)"),
				"got %q", errs[0].message)
		}
	}

	// 2. `del` in update blocks and unwrapped edit mode suggests `drop`; `let del = 1` still works.
	for tc in ([]struct{ src: string, opts: sq.Compile_Options }{
		{`update { del input.a }`, {}},
		{`update { for x in input.items { del x.a } }`, {}},
		{`del input.a`, {implicit_mode = .Update}},
		{`set input.a = 1; del input.b`, {implicit_mode = .Update}},
	}) {
		p, errs := sq.compile(tc.src, tc.opts, context.allocator)
		defer sq.destroy_program(p)
		defer sq.destroy_errors(errs, context.allocator)
		testing.expect(t, p == nil && len(errs) > 0)
		if len(errs) > 0 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Syntax)
			testing.expectf(t, strings.contains(errs[0].message, "unknown update verb 'del' (use 'drop' to remove a member or element)"),
				"got %q for %s", errs[0].message, tc.src)
		}
	}
	expect_compiles(t, `let del = 1; del + 2`)

	// 3. Missing header `where` condition fails cleanly at `{` instead of pointing at `yield`.
	{
		src := `for x in input where { yield x }`
		p, errs := sq.compile(src, {}, context.allocator)
		defer sq.destroy_program(p)
		defer sq.destroy_errors(errs, context.allocator)
		testing.expect(t, p == nil && len(errs) > 0)
		if len(errs) > 0 {
			testing.expect_value(t, errs[0].kind, sq.Compile_Error_Kind.Syntax)
			testing.expect_value(t, errs[0].message, "expected condition expression after 'where'")
			brace_off := strings.index(src, "{")
			testing.expect_value(t, errs[0].offset, brace_off)
		}
	}

	// 4. Shadowing warning points at the identifier token offset (not `let`/`def`/`source`).
	{
		src := `let count = 5; count`
		p := expect_ok(t, src)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 1)
		if len(p.warnings) == 1 {
			testing.expect_value(t, p.warnings[0].offset, strings.index(src, "count"))
			testing.expect_value(t, p.warnings[0].col, 5)
		}
	}
	{
		src := `def f(count) = count; f(1)`
		p := expect_ok(t, src)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 1)
		if len(p.warnings) == 1 {
			testing.expect_value(t, p.warnings[0].offset, strings.index(src, "count"))
			testing.expect_value(t, p.warnings[0].col, 7)
		}
	}
	{
		src := `def count(x) = x; count(1)`
		p := expect_ok(t, src)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 1)
		if len(p.warnings) == 1 {
			testing.expect_value(t, p.warnings[0].offset, strings.index(src, "count"))
		}
	}
	{
		src := `let first = 1; first`
		p := expect_ok(t, src)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 1)
		if len(p.warnings) == 1 {
			testing.expect(t, strings.contains(p.warnings[0].message, "shadows builtin 'first'"))
			testing.expect_value(t, p.warnings[0].offset, strings.index(src, "first"))
		}
	}

	// 5. `match` arm bare ident shadowing a `let`-bound pattern (`~r`, `~g`, `~p`, and alias) warns unless Disabled.
	for src in ([]string{
		`let pat = ~r/^foo/; match input { pat -> 1 }`,
		`let pat = ~g/*.yaml/; match input { pat -> 1 }`,
		`let pat = ~p{ a: 1 }; match input { pat -> 1 }`,
		`let base = ~r/abc/; let pat = base; match input { pat -> 1 }`,
	}) {
		p := expect_ok(t, src)
		defer sq.destroy_program(p)
		testing.expectf(t, len(p.warnings) == 1, "expected 1 match-pattern warning for %s, got %d", src, len(p.warnings))
		if len(p.warnings) == 1 {
			testing.expect_value(t, p.warnings[0].message,
				"match arm pattern 'pat' binds a new variable rather than matching pattern 'pat' (use 'if matches(x, pat)' or inline the pattern literal)")
			testing.expect_value(t, p.warnings[0].offset, strings.last_index(src, "pat"))
		}

		p_dis := expect_ok(t, src, {shadow_policy = .Disabled})
		defer sq.destroy_program(p_dis)
		testing.expect_value(t, len(p_dis.warnings), 0)
	}

	// Non-pattern outer `let` does NOT trigger the match-pattern warning.
	{
		p := expect_ok(t, `let val = 42; match input { val -> val + 1 }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.warnings), 0)
	}
}

@(test)
program_facts_args_and_string_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `prog.uses_facts` recorded during static checking.
	for src in ([]string{
		`input.a + 1`,
		`lower(trim(input.items[*]))`,
		`count(input.items[*])`,
		`plain(input)`,
	}) {
		p := expect_ok(t, src)
		testing.expectf(t, !p.uses_facts, "expected uses_facts=false for %s", src)
		sq.destroy_program(p)
	}
	for src in ([]string{
		`input.@style`,
		`input.&href`,
		`input with { @style: 'double' }`,
		`input.a == 1`,
		`input.a != 2`,
		`input.a same input.b`,
		`input.a is input.b`,
		`facts(input)`,
		`fact(input, 'style')`,
		`attr(input, 'href')`,
		`copy_facts(input.a, input.b)`,
		`loc()`,
		`source_format()`,
		`raw(input)`,
		`type(input)`,
		`update { set input.a = 1 }`,
		`check { assert input.a > 0 }`,
	}) {
		p := expect_ok(t, src)
		testing.expectf(t, p.uses_facts, "expected uses_facts=true for %s", src)
		sq.destroy_program(p)
	}

	// 2. `prog.referenced_args` deduplicated across member/index/decls/update/check.
	{
		p := expect_ok(t, `
			let x = args.env;
			def f(v) = v + args["suffix"] + args.env;
			f(args?.prefix ?? args?["fallback"] ?? args[input.k])
		`)
		defer sq.destroy_program(p)
		testing.expect(t, p.uses_args)
		want := []string{"env", "suffix", "prefix", "fallback"}
		testing.expect_value(t, len(p.referenced_args), len(want))
		for i in 0 ..< min(len(p.referenced_args), len(want)) {
			testing.expect_value(t, p.referenced_args[i], want[i])
		}
	}
	{
		p := expect_ok(t, `update { set input.items[args.idx] = args["val"] }`)
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.referenced_args), 2)
		if len(p.referenced_args) == 2 {
			testing.expect_value(t, p.referenced_args[0], "idx")
			testing.expect_value(t, p.referenced_args[1], "val")
		}
	}

	// 3. String escape edge cases via spell.string_escape + utf8.encode_rune.
	{
		p := expect_ok(t, `"\b\f\n\r\t\"\\\/\u0041\u00e9\u4e2d\uD83D\uDE00"`)
		defer sq.destroy_program(p)
		testing.expect_value(t, p.body.text, "\b\f\n\r\t\"\\/A\u00e9\u4e2d\U0001F600")
	}
	expect_err_kind(t, `"\uD800"`, .Lexical)
	expect_err_kind(t, `"\uDC00"`, .Lexical)
	expect_err_kind(t, `"\uD800\u0041"`, .Lexical)
	expect_err_kind(t, `"\u12"`, .Lexical)
	expect_err_kind(t, `"\q"`, .Lexical)
}

@(test)
top_level_statements_end_at_semicolon_or_newline :: proc(t: ^testing.T) {
	testkit.deadline(t)
	{
		p := expect_ok(t, "let x = 1\nlet y = 2\nx + y")
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.decls), 2)
	}
	expect_compiles(t, "input: { a: int }\nsource s = 'x.json'\ndef f(v: int) = v + 1\nlet y = f(input.a)\n{ y, s }")
	expect_compiles(t, "let x = 1;; let y = 2;\n\nx + y")
	expect_compiles(t, "shape S { a: int } input: S\ninput.a")
	// `.field` and binary operators bind across newlines; `[`, `(`, and `{` on a new line start a new statement.
	expect_compiles(t, "let xs = input\n.a\n+ 1\nxs")
	expect_compiles(t, "let x = 1\n[x]")
	expect_compiles(t, "let a = 2\nlet b = a\n(a + b) * 2")
	expect_compiles(t, "let update = 1\nlet y = update\n{ val: y }")
	expect_err_kind(t, "let x = 1 let y = 2; x + y", .Syntax)
	expect_err_kind(t, "def f(v) = v def g(v) = v; f(1)", .Syntax)
	expect_err_kind(t, "let x = 1 x", .Syntax)
	// Unwrapped `check --sq` and `edit --sq` programs follow the same rule.
	expect_compiles(t, "shape S { a: int }\ninput: S\nlet lim = 3\nassert input.a < lim\nwarn input.a > 0", {implicit_mode = .Check})
	expect_compiles(t, "let lim = 3\ninput.a < lim", {implicit_mode = .Check})
	expect_err_kind(t, "let lim = 3 assert input.a < lim", .Syntax, {implicit_mode = .Check})
	expect_compiles(t, "let v = 2\nset input.a = v\ndrop input.b", {implicit_mode = .Update})
	expect_err_kind(t, "let v = 2 set input.a = v", .Syntax, {implicit_mode = .Update})
	// Separators inside literals, patterns, and shapes stay commas.
	expect_compiles(t, "match input {\n1 -> 'a',\n_ -> 'b'\n}")
	expect_err_kind(t, "match input {\n1 -> 'a'\n_ -> 'b'\n}", .Syntax)
	expect_err_kind(t, "[1\n2]", .Syntax)
	expect_err_kind(t, "{a: 1\nb: 2}", .Syntax)
	expect_err_kind(t, "shape S { a: int\nb: int }; 1", .Syntax)
}

@(test)
arity_messages_and_compile_oom_sweep :: proc(t: ^testing.T) {
	testkit.deadline(t)
	e1 := expect_err_kind(t, `def f(a, b) = a + b; f(1)`, .Type)
	testing.expect_value(t, e1.message, "function 'f' expects 2 arguments, got 1")
	e2 := expect_err_kind(t, `trim()`, .Type)
	testing.expect_value(t, e2.message, "function 'trim' expects 1 to 2 arguments, got 0")
	e3 := expect_err_kind(t, `zip()`, .Type)
	testing.expect_value(t, e3.message, "function 'zip' expects at least 1 argument, got 0")
	e4 := expect_err_kind(t, `lower(1, 2)`, .Type)
	testing.expect_value(t, e4.message, "function 'lower' expects 1 argument, got 2")

	// Refusing allocator never returns (nil, nil).
	rp, re := sq.compile(`input.a + 1`, {}, util.refusing_allocator())
	testing.expect(t, rp == nil && len(re) == 1 && re[0].kind == .Memory)
	sq.destroy_errors(re, util.refusing_allocator())

	// Full OOM sweep over sq.compile has zero leaks and never returns (nil, nil).
	src := `shape S { name: string, xs: [int] }
input: S
let k = [1, 2, 3]
def f(x: int): int = x + 1
[for v in input.xs { where v > 0; yield { n: input.name, v: f(v), k: k[0] } }]`
	sw := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		s := (^string)(data)^
		prog, errs := sq.compile(s, {}, a)
		if prog != nil { sq.destroy_program(prog) }
		if len(errs) > 0 { sq.destroy_errors(errs, a) }
	}, &src)
	testing.expectf(t, sw.bad == 0 && sw.refused > 0, "compile OOM sweep: runs=%d refused=%d bad=%d first_bad=%d", sw.runs, sw.refused, sw.bad, sw.first_bad)
}

@(test)
span_sources_unclosed_blocks_match_exhaustiveness_and_def_shadow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `Program.sources`, `source_name`, `program_source_for`, `span_line_col`, and `referenced_source_spans`.
	{
		src := "let x = sources.cfg;\nx"
		p := expect_ok(t, src, {source_name = "test.sq"})
		defer sq.destroy_program(p)
		testing.expect_value(t, len(p.sources), 1)
		testing.expect_value(t, p.sources[0].name, "test.sq")
		testing.expect_value(t, p.sources[0].text, p.source)
		testing.expect_value(t, len(p.referenced_sources), 1)
		testing.expect_value(t, len(p.referenced_source_spans), 1)
		if len(p.referenced_source_spans) == 1 {
			sp := p.referenced_source_spans[0]
			sf, ok := sq.program_source_for(p, sp)
			testing.expect(t, ok && sf.name == "test.sq")
			l, c := sq.span_line_col(p, sp)
			testing.expect_value(t, l, 1)
			testing.expect_value(t, c, 9)
			testing.expect_value(t, src[sp.lo:sp.hi], "sources.cfg")
		}
	}

	// 2. Missing `}` before non-EOF delimiters reports unclosed `{` block.
	for bad in ([?]string{
		`[for x in input { yield x ]`,
		`count(for x in input { let y = x )`,
		`[for x in input { yield x , 1]`,
		`for x in input { let y = x`,
	}) {
		e := expect_err_kind(t, bad, .Syntax)
		testing.expect_value(t, e.message, "unclosed '{' block (expected '}')")
	}

	// 3. `match` exhaustiveness warnings.
	{
		p_warn := expect_ok(t, `match input { 1 -> 'a', 2 -> 'b' }`)
		defer sq.destroy_program(p_warn)
		testing.expect(t, len(p_warn.warnings) == 1 && strings.contains(p_warn.warnings[0].message, "non-exhaustive match"))

		p_wild := expect_ok(t, `match input { 1 -> 'a', _ -> 'b' }`)
		defer sq.destroy_program(p_wild)
		testing.expect_value(t, len(p_wild.warnings), 0)

		p_bind := expect_ok(t, `match input { 1 -> 'a', other -> other }`)
		defer sq.destroy_program(p_bind)
		testing.expect_value(t, len(p_bind.warnings), 0)

		p_bool := expect_ok(t, `input: bool; match input { true -> 1, false -> 0 }`)
		defer sq.destroy_program(p_bool)
		testing.expect_value(t, len(p_bool.warnings), 0)

		p_nb := expect_ok(t, `input: bool?; match input { true -> 1, false -> 0 }`)
		defer sq.destroy_program(p_nb)
		testing.expect(t, len(p_nb.warnings) == 1 && strings.contains(p_nb.warnings[0].message, "non-exhaustive match"))

		p_nb_ok := expect_ok(t, `input: bool?; match input { true -> 1, false -> 0, null -> -1 }`)
		defer sq.destroy_program(p_nb_ok)
		testing.expect_value(t, len(p_nb_ok.warnings), 0)
	}

	// 4. `def`-shadows-builtin messages and no spurious builtin wrong-arity cascade under Enforce.
	{
		p_warn := expect_ok(t, `def count(a, b) = a + b; count(1, 2)`)
		defer sq.destroy_program(p_warn)
		testing.expect(t, len(p_warn.warnings) == 1 && strings.contains(p_warn.warnings[0].message, "function 'count' shadows builtin 'count'"))

		p_rec, r_errs := sq.compile(`def lower(x) = lower(x); lower('A')`, {}, context.allocator)
		testing.expect(t, p_rec == nil)
		defer sq.destroy_errors(r_errs, context.allocator)
		found_rec_hint := false
		for e in r_errs {
			if strings.contains(e.message, "rename this def") { found_rec_hint = true }
		}
		testing.expect(t, found_rec_hint)

		p_enf, e_errs := sq.compile(`def count(a, b) = a + b; count(1, 2)`, {shadow_policy = .Enforce}, context.allocator)
		testing.expect(t, p_enf == nil)
		defer sq.destroy_errors(e_errs, context.allocator)
		testing.expect_value(t, len(e_errs), 1)
		if len(e_errs) == 1 {
			testing.expect(t, strings.contains(e_errs[0].message, "function 'count' shadows builtin 'count'"), e_errs[0].message)
		}

		p_arity, a_errs := sq.compile(`def count(a, b) = a + b; count(1)`, {shadow_policy = .Warn}, context.allocator)
		testing.expect(t, p_arity == nil)
		defer sq.destroy_errors(a_errs, context.allocator)
		testing.expect_value(t, len(a_errs), 1)
		if len(a_errs) == 1 {
			testing.expect(t, strings.contains(a_errs[0].message, "shadows builtin 'count'"), a_errs[0].message)
		}
	}
}
