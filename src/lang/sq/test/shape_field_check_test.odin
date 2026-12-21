package sq_tests

import "core:fmt"
import "core:testing"
import "stury:lang/sq"
import "stury:testkit"

@(private = "file")
expect_field_err :: proc(t: ^testing.T, src, want: string, loc := #caller_location) {
	prog, errs := sq.compile(src, {}, context.allocator)
	defer sq.destroy_errors(errs, context.allocator)
	if len(errs) == 0 {
		testing.expectf(t, false, "expected compile error for: %s", src, loc = loc)
		sq.destroy_program(prog)
		return
	}
	testing.expectf(t, errs[0].kind == .Type && errs[0].message == want, "got %v %q, want %q", errs[0].kind, errs[0].message, want, loc = loc)
}

@(test)
closed_shape_field_reads_checked_at_compile_time :: proc(t: ^testing.T) {
	testkit.deadline(t)
	SVC :: `shape Service { name: string, team?: string, labels: { [string]: string }, owner: { id: int }? } `
	expect_field_err(t, `input: { a: [int] }; input.nmae`, "type has no field 'nmae'")
	expect_field_err(t, `input: { name: int }; input.nmae`, "type has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: { services: [Service] }; input.services[0].nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: { services: [Service] }; for s in input.services { yield s.nmae }`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: { services: [Service] }; input.services[*]?.nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: [Service]; input[0]['nmae']`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: [Service]; input[0].owner.idd`, "type has no field 'idd'; did you mean 'id'?")
	expect_field_err(t, SVC + `input: [Service]; let x = input[1:][0]; x.nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `let x: Service = {name: 'a', labels: {}}; x.nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `source svcs: [Service] = 's.json'; sources.svcs[0].nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `source svcs: [Service] = 's.json'; for {name, owner} in svcs { yield owner.idd }`, "type has no field 'idd'; did you mean 'id'?")
	expect_field_err(t, SVC + `input: [Service]; group s in input by o = s.owner into rows { yield [o.idd, rows[*].nmae] }`, "type has no field 'idd'; did you mean 'id'?")
	expect_field_err(t, SVC + `input: [Service]; group s in input into rows { yield rows[*].nmae }`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: [Service]; (input[0] ?? {}).nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, `shape A { name: string } input: { a: A?, a2: A }; (input.a ?? null).nmae`, "shape 'A' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, `shape A { name: string } input: { a: A?, a2: A }; (input.a ?? input.a2).nmae`, "shape 'A' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: [Service]; check { for s in input { assert s.nmae != '' } }`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: [Service]; update { for s in input { set s.extra = s.nmae } }`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `def f(s: Service) = s.nmae; f(input)`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, `def f(p: { id: int }) = p.idd; f(input)`, "type has no field 'idd'; did you mean 'id'?")
	expect_field_err(t, `shape A { id: int } shape B { id: int, owner: string } input: { a: [A], b: [B] }; for x in input.a { join y in input.b on x.id == y.id; yield y.ownre }`, "shape 'B' has no field 'ownre'; did you mean 'owner'?")
	expect_field_err(t, SVC + `input: Service; match input { s -> s.nmae }`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: Service; match input { ~p{ owner } -> owner.idd }`, "type has no field 'idd'; did you mean 'id'?")
	expect_field_err(t, SVC + `source svcs: [Service] = 's.json'; sources["svcs"][0].nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: { flag: bool, a: Service, b: Service }; (if input.flag then input.a else input.b).nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: { k: int, a: Service, b: Service }; (if input.k == 1 then input.a elif input.k == 2 then input.b else input.a).nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: { k: int, a: Service, b: Service }; (match input.k { 1 -> input.a, _ -> input.b }).nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `input: Service; (match input { s -> s }).nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `def pick(x): Service = x; pick(input).nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")
	expect_field_err(t, SVC + `def get_svc(s: Service) = s; get_svc(input).nmae`, "shape 'Service' has no field 'nmae'; did you mean 'name'?")

	// Declared, open, map, any, unknown, facts, attributes, heterogeneous `??`, and update targets never error.
	ok_srcs := [?]string{
		SVC + `input: [Service]; [input[0].team, input[0].owner?.id, input[0].labels.anything, input[0].labels['x']]`,
		`shape A { x: int } shape B { y: int } input: { a: A?, b: B }; (input.a ?? input.b).y`,
		`shape A { x: int } input: { a: A? }; (input.a ?? { y: 1 }).y`,
		SVC + `def f(s: Service) = s.name; f(input)`,
		`shape Open { name: string, ... } def f(o: Open) = o.nmae; f(input)`,
		`def f(xs: seq) = count(xs); f(input)`,
		`shape Open { name: string, ... } input: [Open]; input[0].nmae`,
		`input: { [string]: { a: int } }; input.anything.a`,
		`input: { a: any }; input.a.b.c`,
		`input: { a: int }; let x = input.a; [input.@kind, input.&attr, x.y, args.z]`,
		SVC + `input: [Service]; update { for s in input { set s.newfield = 1; rename s.name -> n; drop s.zzz } }`,
		SVC + `input: [Service]; update { insert extra = 1 after input[0].nmae }`,
		`input: { a: int }; for x in [input] { yield x.b }`,
	}
	for src in ok_srcs { expect_compiles(t, src) }

	// G110-F01: 30-deep diamond shape compiles cleanly via named-shape memoization.
	diamond: [dynamic]u8; defer delete(diamond)
	append(&diamond, ..transmute([]u8)string("shape S0 { v: int } "))
	buf: [64]u8
	for i in 1 ..= 30 { append(&diamond, ..transmute([]u8)fmt.bprintf(buf[:], "shape S%d {{ a: S%d, b: S%d }} ", i, i - 1, i - 1)) }
	append(&diamond, ..transmute([]u8)string("input: S30; input.a.a"))
	expect_compiles(t, string(diamond[:]))
}
