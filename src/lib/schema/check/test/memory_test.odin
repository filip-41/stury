package check_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"

import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/util"
import "stury:testkit/mock"

// `anyOf` over two objects, failing both arms with a sink.
@(private = "file")
ANY_OF_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","any_of":[1,3],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"s","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":2,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":4,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`

// `contains` beside `unevaluatedItems: false`.
@(private = "file")
CONTAINS_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"a","unevaluated_items":2,"array":0,"resource":0},
{"k":"i","resource":0},
{"k":"","resource":0}],
"arrays":[{"items":-1,"contains":1,"evaluates_contains":true}],
"objects":[],"anchors":[],"names":[],"bases":[]}`

// `uniqueItems` over patterned strings.
@(private = "file")
UNIQUE_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"a","unique":true,"array":0,"resource":0},
{"k":"s","pattern":"^[a-z]+$","resource":0}],
"arrays":[{"items":1}],
"objects":[],"anchors":[],"names":[],"bases":[]}`

// An object `const`.
@(private = "file")
CONST_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","const":{"a":[1,2],"b":"x"},"resource":0}],
"arrays":[],"objects":[],"anchors":[],"names":[],"bases":[]}`

// `oneOf` over required names beside an enum, a pattern and `additionalProperties: false`.
@(private = "file")
ONE_OF_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","one_of":[4,6],"object":2,"resource":0},
{"k":"nbifsao","enum":["a","b"],"resource":0,"has_enum":true},
{"k":"i","resource":0},
{"k":"","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0},
{"k":"nbifsao","object":1,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"k","node":5,"required":true,"only_required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"x1","node":5,"required":true,"only_required":true}]},
{"additional":3,"keys":-1,"members":[{"name":"k","node":1}],"patterns":[["^x",2]]}],
"anchors":[],"names":[],"bases":[]}`

// A `oneOf` over two objects beside a member, failing on the arms' member.
@(private = "file")
ONE_OF_FAIL_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","one_of":[2,4],"object":2,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"x","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"x","node":5}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":1}]}],
"anchors":[],"names":[],"bases":[]}`

// `anyOf` over two arrays of objects, one counting members and one requiring a name.
@(private = "file")
ANY_OF_ARRAYS_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"nbifsao","any_of":[1,3],"resource":0},
{"k":"nbifsao","array":0,"resource":0},
{"k":"nbifsao","min_members":1,"resource":0},
{"k":"nbifsao","array":1,"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"nbifsao","resource":0}],
"arrays":[{"items":2},{"items":4}],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":5,"required":true,"only_required":true}]}],
"anchors":[],"names":[],"bases":[]}`

// `{a: {b: integer}}`, whose failure lies two names deep.
@(private = "file")
NESTED_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":0,"resource":0},
{"k":"o","object":1,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":1}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":2}]}],
"anchors":[],"names":[],"bases":[]}`

// An object of integers under any name.
@(private = "file")
OPEN_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","object":0,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":1,"keys":-1,"members":[]}],
"anchors":[],"names":[],"bases":[]}`

// `anyOf` over two objects beside a counted, key-named object, with a dependent name and a member pattern.
@(private = "file")
DEPENDENT_KEYS_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","any_of":[1,3],"object":2,"min_members":1,"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"nbifsao","object":1,"resource":0},
{"k":"s","resource":0},
{"k":"nbifsao","pattern":"^[a-z]+$","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":2}],"dependents":[{"name":"a","required":["b","c"]}]},
{"additional":-1,"keys":5,"members":[{"name":"b","node":4,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"k","node":4}],"patterns":[["^x",2]]}],
"anchors":[],"names":[],"bases":[]}`

// An array `const` beside a counted `anyOf` over items.
@(private = "file")
ARRAY_CONST_IR :: `{"root":0,"uri":"",
"nodes":[{"k":"a","const":[1,"x",[2]],"any_of":[1,3],"min_items":1,"resource":0},
{"k":"a","array":0,"resource":0},
{"k":"i","resource":0},
{"k":"a","array":1,"resource":0},
{"k":"nbifsao","resource":0}],
"arrays":[{"items":2},{"items":4}],
"objects":[],"anchors":[],"names":[],"bases":[]}`

@(private = "file")
Memory_Case :: struct {
	ir, input: string,
	dups:      tape.Duplicates,
}

@(private = "file")
Memory_Run :: struct {
	plan:     ^check.Plan,
	doc:      ^tape.Document,
	input:    string,
	dups:     tape.Duplicates,
	sink:     bool,
	arms:     bool,
	valid:    bool,
	ref:      check.Sink,
	first:    check.Result,
	wrong:    int,
}

@(private = "file")
same_locations :: proc(a, b: check.Check_Error) -> bool {
	return a.instance_location == b.instance_location && a.keyword_location == b.keyword_location
}

@(private = "file")
run_under :: proc(data: rawptr, a: runtime.Allocator) {
	run := (^Memory_Run)(data)
	sink: check.Sink
	if run.sink { check.sink_init(&sink, a) }
	defer if run.sink { check.sink_destroy(&sink) }
	opts := check.Options{dups = run.dups, arm_errors = run.arms, scratch = a}
	r: check.Result
	if run.doc != nil {
		r = check.check_document(run.doc, run.plan, opts, &sink if run.sink else nil, a)
	} else {
		r = mock.check_text(run.input, run.plan, opts = opts, sink = &sink if run.sink else nil, allocator = a)
	}
	defer check.result_destroy(&r)
	if r.err.kind == .No_Memory || (run.sink && sink.oom) { return }
	if r.valid != run.valid {
		run.wrong += 1
	} else if !run.sink {
		if !same_locations(r.err, run.first.err) { run.wrong += 1 }
	} else if len(sink.entries) != len(run.ref.entries) {
		run.wrong += 1
	} else {
		for e, i in sink.entries {
			if !same_locations(e, run.ref.entries[i]) { run.wrong += 1 }
		}
	}
}

@(private = "file")
reference :: proc(run: ^Memory_Run) {
	check.sink_init(&run.ref)
	r: check.Result
	if run.doc != nil {
		r = check.check_document(run.doc, run.plan, {dups = run.dups, arm_errors = run.arms}, &run.ref)
		run.first = check.check_document(run.doc, run.plan, {dups = run.dups})
	} else {
		r = mock.check_text(run.input, run.plan, opts = {dups = run.dups, arm_errors = run.arms}, sink = &run.ref)
		run.first = mock.check_text(run.input, run.plan, opts = {dups = run.dups})
	}
	run.valid = r.valid
	check.result_destroy(&r)
}

// Every allocation a check makes may fail: the check then ends with `No_Memory` or the verdict and errors it gives
// with room, frees what it took, and never loops.
@(test)
test_check_survives_each_failed_allocation :: proc(t: ^testing.T) {
	util.deadline(t)
	long := strings.builder_make()
	defer strings.builder_destroy(&long)
	strings.write_byte(&long, '[')
	for i in 0 ..< 300 {
		strings.write_string(&long, `1,`)
		if i % 7 == 0 { strings.write_string(&long, `"x",`) }
	}
	strings.write_string(&long, `2]`)
	names := strings.builder_make()
	defer strings.builder_destroy(&names)
	strings.write_byte(&names, '[')
	for i in 0 ..< 40 {
		strings.write_string(&names, `"`)
		for j := i; ; j /= 26 {
			strings.write_byte(&names, u8('a' + j % 26))
			if j < 26 { break }
		}
		strings.write_string(&names, `",`)
	}
	strings.write_string(&names, `"a"]`)
	repeated := strings.builder_make()
	defer strings.builder_destroy(&repeated)
	strings.write_string(&repeated, `{"k0":"x"`)
	for i in 1 ..< 20 { fmt.sbprintf(&repeated, `,"k%d":1`, i) }
	strings.write_string(&repeated, `,"k0":1}`)
	cases := [?]Memory_Case{
		{ANY_OF_IR, `{"a":"x","b":1}`, .Default},
		{ANY_OF_IR, `{"a":1}`, .Default},
		{CONTAINS_IR, strings.to_string(long), .Default},
		{CONTAINS_IR, `[1,2,3]`, .Default},
		{UNIQUE_IR, strings.to_string(names), .Default},
		{UNIQUE_IR, `["a","b","B"]`, .Default},
		{CONST_IR, `{"b":"x","a":[1,2]}`, .Default},
		{CONST_IR, `{"a":[2,1],"b":"x"}`, .Default},
		{ONE_OF_IR, `{"k":"a","x2":1}`, .Default},
		{ONE_OF_IR, `{"k":"c","x1":"y","z":null}`, .Default},
		{NESTED_IR, `{"a":{"b":"x"}}`, .Default},
		{OPEN_IR, strings.to_string(repeated), .Last},
		{OPEN_IR, strings.to_string(repeated), .Group},
		{ONE_OF_FAIL_IR, `{"x":true}`, .Default},
		{ONE_OF_FAIL_IR, `{"k":1,"x":1.5}`, .Default},
	}
	for c in cases {
		plan := mock.ir_compile(t, c.ir)
		defer check.plan_destroy(&plan)
		doc, derr := mock.build_text(c.input, opts = {dups = c.dups})
		testing.expect_value(t, derr, tape.Error{})
		defer tape.destroy(&doc)
		for mode in 0 ..< 8 {
			if mode & 4 != 0 && mode & 1 == 0 { continue }
			run := Memory_Run{plan = &plan, input = c.input, dups = c.dups, sink = mode & 1 != 0, doc = &doc if mode & 2 != 0 else nil, arms = mode & 4 != 0}
			reference(&run)
			defer check.sink_destroy(&run.ref)
			defer check.result_destroy(&run.first)
			s := sweep_both(run_under, &run)
			testing.expectf(t, run.wrong == 0, "%s mode %d: %d failed allocations changed the answer or its locations", c.input, mode, run.wrong)
			testing.expectf(t, s.bad == 0, "%s mode %d: %d runs leaked or double freed, first at %d", c.input, mode, s.bad, s.first_bad)
		}
	}
}

// A `oneOf` of `arms` objects beside a member, each arm with a `const`, a required name and an `enum`.
@(private = "file")
wide_one_of_ir :: proc(arms: int) -> string {
	b := strings.builder_make()
	fmt.sbprintf(&b, `{{"root":0,"uri":"","nodes":[{{"k":"nbifsao","one_of":[`)
	for i in 0 ..< arms { fmt.sbprintf(&b, "%s%d", "," if i > 0 else "", 2 + 4 * i) }
	fmt.sbprintf(&b, `],"object":%d,"resource":0}},{{"k":"s","resource":0}}`, arms)
	for i in 0 ..< arms {
		fmt.sbprintf(&b, `,{{"k":"nbifsao","object":%d,"resource":0}},{{"k":"nbifsao","const":"v%d","resource":0}}`, i, i)
		fmt.sbprintf(&b, `,{{"k":"s","min_length":2,"resource":0}},{{"k":"nbifsao","enum":[%d,"x%d"],"resource":0,"has_enum":true}}`, i, i)
	}
	fmt.sbprintf(&b, `],"arrays":[],"objects":[`)
	for i in 0 ..< arms {
		base := 2 + 4 * i
		fmt.sbprintf(&b, `{{"additional":-1,"keys":-1,"members":[{{"name":"k","node":%d,"required":true}},{{"name":"f%d","node":%d,"required":true}},{{"name":"g","node":%d}}]}},`, base + 1, i, base + 2, base + 3)
	}
	fmt.sbprintf(&b, `{{"additional":-1,"keys":-1,"members":[{{"name":"k","node":1}}]}}],"anchors":[],"names":[],"bases":[]}}`)
	return strings.to_string(b)
}

// An `anyOf` over two arms beside an object of `members` names, each requiring the next two, with the first arm's
// names under a pattern.
@(private = "file")
wide_dependents_ir :: proc(members: int) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"root":0,"uri":"","nodes":[{"k":"o","any_of":[1,2],"object":2,"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"nbifsao","object":1,"resource":0},{"k":"s","resource":0},{"k":"s","pattern":"^[a-z]+$","resource":0}],"arrays":[],"objects":[`)
	strings.write_string(&b, `{"additional":-1,"keys":4,"members":[{"name":"m0","node":3,"required":true}]},`)
	strings.write_string(&b, `{"additional":-1,"keys":-1,"members":[{"name":"m1","node":3,"required":true}]},`)
	strings.write_string(&b, `{"additional":-1,"keys":-1,"members":[`)
	for j in 0 ..< members { fmt.sbprintf(&b, `%s{{"name":"m%d","node":3}}`, "," if j > 0 else "", j) }
	strings.write_string(&b, `],"dependents":[`)
	for j in 0 ..< members - 2 { fmt.sbprintf(&b, `%s{{"name":"m%d","required":["m%d","m%d"]}}`, "," if j > 0 else "", j, j + 1, j + 2) }
	strings.write_string(&b, `]}],"anchors":[],"names":[],"bases":[]}`)
	return strings.to_string(b)
}

// `anyOf` of a `const` object whose member `mJ` is `"vJ"` and an object needing `m0` as an integer.
@(private = "file")
wide_const_ir :: proc(members: int) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"root":0,"uri":"","nodes":[{"k":"o","any_of":[1,2],"resource":0},{"k":"nbifsao","const":{`)
	for j in 0 ..< members { fmt.sbprintf(&b, `%s"m%d":"v%d"`, "," if j > 0 else "", j, j) }
	strings.write_string(&b, `},"resource":0},{"k":"nbifsao","object":0,"resource":0},{"k":"i","resource":0}],"arrays":[],"objects":[`)
	strings.write_string(&b, `{"additional":-1,"keys":-1,"members":[{"name":"m0","node":3,"required":true}]}],"anchors":[],"names":[],"bases":[]}`)
	return strings.to_string(b)
}

@(private = "file")
all_members_json :: proc(members: int, numbered := false) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '{')
	for j in 0 ..< members {
		if numbered {
			fmt.sbprintf(&b, `%s"m%d":"v%d"`, "," if j > 0 else "", j, j)
		} else {
			fmt.sbprintf(&b, `%s"m%d":"x"`, "," if j > 0 else "", j)
		}
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "file")
Compile_Run :: struct {
	text:  string,
	input: string,
	valid: bool,
	wrong: int,
}

@(private = "file")
compile_under :: proc(data: rawptr, a: runtime.Allocator) {
	run := (^Compile_Run)(data)
	l, ok := mock.load_ir(run.text)
	if !ok {
		run.wrong += 1
		return
	}
	defer mock.loaded_destroy(&l)
	plan, err := check.compile(&l.d, a)
	if err.kind == .No_Memory { return }
	defer check.plan_destroy(&plan)
	if err.kind != .None {
		run.wrong += 1
		return
	}
	r := mock.check_text(run.input, &plan)
	defer check.result_destroy(&r)
	if r.valid != run.valid { run.wrong += 1 }
}

// Every allocation a compile makes may fail: the compile then refuses with `No_Memory` or gives a plan that answers
// as one compiled with room.
@(test)
test_compile_survives_each_failed_allocation :: proc(t: ^testing.T) {
	util.deadline(t)
	wide := wide_one_of_ir(40)
	defer delete(wide)
	dependents := wide_dependents_ir(300)
	defer delete(dependents)
	every := all_members_json(300)
	defer delete(every)
	consts := wide_const_ir(300)
	defer delete(consts)
	numbered := all_members_json(300, numbered = true)
	defer delete(numbered)
	cases := [?]struct {
		ir, input: string,
		valid:     bool,
	}{
		{wide, `{"k":"v3","f3":"ab","g":4}`, false},
		{wide, `{"k":"v3","f3":"ab","g":3}`, true},
		{ANY_OF_IR, `{"b":"x"}`, true},
		{CONTAINS_IR, `["x",1]`, false},
		{UNIQUE_IR, `["a","b"]`, true},
		{CONST_IR, `{"b":"x","a":[1,2]}`, true},
		{CONST_IR, `{"a":[1,2],"b":"y"}`, false},
		{ONE_OF_IR, `{"k":"b"}`, true},
		{ONE_OF_FAIL_IR, `{"x":true}`, false},
		{ONE_OF_FAIL_IR, `{"x":"s"}`, true},
		{ANY_OF_ARRAYS_IR, `[{"x":1}]`, true},
		{ANY_OF_ARRAYS_IR, `[{}]`, false},
		{dependents, every, true},
		{dependents, `{"m0":"x","m1":1}`, false},
		{DEPENDENT_KEYS_IR, `{"b":"x","a":1}`, true},
		{DEPENDENT_KEYS_IR, `{"b":"x"}`, true},
		{ARRAY_CONST_IR, `[1,"x",[2]]`, true},
		{ARRAY_CONST_IR, `[1,"x",[3]]`, false},
		{consts, numbered, true},
		{consts, every, false},
		{consts, `{"m0":"y"}`, false},
	}
	for c in cases {
		run := Compile_Run{text = c.ir, input = c.input, valid = c.valid}
		s := sweep_both(compile_under, &run)
		testing.expectf(t, run.wrong == 0, "%s: %d failed allocations changed the plan", c.input, run.wrong)
		testing.expectf(t, s.bad == 0, "%s: %d compiles leaked or double freed, first at %d", c.input, s.bad, s.first_bad)
	}
}

// A compile whose every grown or freed block is overwritten gives the plan of one whose blocks stay, so no compile
// list is read through a pointer taken before it grew.
@(test)
test_compile_reads_no_moved_list :: proc(t: ^testing.T) {
	util.deadline(t)
	cases := [?]struct {
		ir, input: string,
		valid:     bool,
	}{
		{ONE_OF_IR, `{"k":"b"}`, true},
		{DEPENDENT_KEYS_IR, `{"b":"x","a":1}`, true},
		{ARRAY_CONST_IR, `[1,"x",[3]]`, false},
		{ANY_OF_ARRAYS_IR, `[{}]`, false},
	}
	for c in cases {
		run := Compile_Run{text = c.ir, input = c.input, valid = c.valid}
		p := util.Poisoning{backing = context.allocator}
		compile_under(&run, util.poisoning_allocator(&p))
		testing.expectf(t, run.wrong == 0, "%s: the plan answered wrong", c.input)
	}
}

@(private = "file")
Shape_Run :: struct {
	shape: ^Shape,
	wrong: int,
}

@(private = "file")
shape_under :: proc(data: rawptr, a: runtime.Allocator) {
	run := (^Shape_Run)(data)
	plan, err := check.compile(&run.shape.b.d, a)
	if err.kind == .No_Memory { return }
	defer check.plan_destroy(&plan)
	if err.kind != .None {
		run.wrong += 1
		return
	}
	if run.shape.valid == "" { return }
	inputs := [2]string{run.shape.valid, run.shape.invalid}
	for text, i in inputs {
		r := mock.check_text(text, &plan)
		if r.valid != (i == 0) { run.wrong += 1 }
		check.result_destroy(&r)
	}
}

// The same sweep over compiles whose tables and plan span many arena blocks.
@(test)
test_compile_shapes_survive_each_failed_allocation :: proc(t: ^testing.T) {
	util.deadline(t)
	shapes := [?]Shape{
		shape_dependent_required(3000),
		shape_all_of_chain(60),
		shape_all_of_chain(60, clash = true, inputs = false),
		shape_unevaluated_ref(600),
		shape_anchors(40),
		shape_ref_chain(60, 60),
		shape_wide_merge(150),
	}
	defer for &s in shapes { shape_destroy(&s) }
	for &s, i in shapes {
		run := Shape_Run{shape = &s}
		r := sweep_both(shape_under, &run)
		testing.expectf(t, run.wrong == 0, "shape %d: %d failed allocations changed the plan", i, run.wrong)
		testing.expectf(t, r.bad == 0, "shape %d: %d compiles leaked or double freed, first at %d", i, r.bad, r.first_bad)
	}
}

// `util.sweep_failures`, then the same sweep refusing every allocation from the refused one on, whose runs that went
// wrong count from -1 down in `first_bad`.
@(private = "file")
sweep_both :: proc(read: proc(data: rawptr, a: runtime.Allocator), data: rawptr) -> (s: util.Sweep) {
	s = util.sweep_failures(read, data)
	for n in 0 ..< 4000 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		f := util.Failing{backing = mem.tracking_allocator(&track), fail_at = n, sticky = true}
		read(data, util.failing_allocator(&f))
		if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
			if s.bad == 0 { s.first_bad = -n - 1 }
			s.bad += 1
		}
		mem.tracking_allocator_destroy(&track)
		s.runs += 1
		if !f.failed { break }
		s.refused += 1
	}
	return
}

// An `anyOf` arm whose member is an object of more than 64 members frees the wide seen set it takes on the arm's
// close.
@(test)
test_choice_close_frees_wide_seen :: proc(t: ^testing.T) {
	util.deadline(t)
	ir := strings.builder_make()
	defer strings.builder_destroy(&ir)
	strings.write_string(&ir, `{"root":0,"uri":"",
"nodes":[{"k":"o","any_of":[1,3],"resource":0},
{"k":"nbifsao","object":0,"resource":0},
{"k":"o","object":1,"resource":0},
{"k":"nbifsao","object":2,"resource":0},
{"k":"i","resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"p","node":2}]},
{"additional":-1,"keys":-1,"members":[`)
	for i in 0 ..< 65 {
		if i > 0 { strings.write_byte(&ir, ',') }
		strings.write_string(&ir, `{"name":"x`)
		strings.write_int(&ir, i)
		strings.write_string(&ir, `","node":4}`)
	}
	strings.write_string(&ir, `]},
{"additional":-1,"keys":-1,"members":[{"name":"a","node":4,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`)
	plan := mock.ir_compile(t, strings.to_string(ir))
	defer check.plan_destroy(&plan)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	r := mock.check_text(`{"p":{"x0":1,"x1":2},"a":1}`, &plan, allocator = mem.tracking_allocator(&track))
	testing.expect(t, r.valid)
	check.result_destroy(&r)
	testing.expect_value(t, len(track.allocation_map), 0)
}

// A pointer the allocator cannot hold is refused, never cut short.
@(test)
test_pointer_the_allocator_cannot_hold_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	steps := [?]tape.Step{tape.Index(123456789)}
	f := util.Failing{backing = context.allocator, fail_at = 0}
	ptr, err := tape.pointer_of(steps[:], util.failing_allocator(&f))
	defer delete(ptr)
	testing.expect(t, f.failed)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
}

// A `const` array longer than the factored limit still judges every element.
@(test)
test_array_const_beyond_factor_limit :: proc(t: ^testing.T) {
	util.deadline(t)
	n := 3000
	items := strings.builder_make()
	defer strings.builder_destroy(&items)
	for i in 0 ..< n { fmt.sbprintf(&items, "%s%d", "," if i > 0 else "", i) }
	ir := fmt.aprintf(`{{"root":0,"uri":"","nodes":[{{"k":"a","const":[%s],"unique":true,"resource":0}}],"arrays":[],"objects":[],"anchors":[],"names":[],"bases":[]}}`, strings.to_string(items))
	defer delete(ir)
	plan := mock.ir_compile(t, ir)
	defer check.plan_destroy(&plan)
	same := fmt.aprintf("[%s]", strings.to_string(items))
	defer delete(same)
	expect_check(t, &plan, same, true)
	expect_check(t, &plan, fmt.tprintf("[%s,0]", strings.to_string(items)), false)
	expect_check(t, &plan, fmt.tprintf("[%s]", strings.to_string(items)[2:]), false)
}

// Compiling a factored `oneOf` where each arm has `additionalProperties: false` and disjoint members hits the
// `add_false` refusal-site allocation in `build_factor_member`; every failed allocation must refuse with `No_Memory`.
@(test)
test_compile_factored_add_false_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","one_of":[1,3],"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"o","object":1,"resource":0},
{"k":"s","resource":0},
{"k":"","resource":0}],
"arrays":[],
"objects":[{"additional":5,"keys":-1,"members":[{"name":"a","node":2,"required":true}]},
{"additional":5,"keys":-1,"members":[{"name":"b","node":4,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`
	for c in ([?]struct { input: string, valid: bool }{{`{"a":1}`, true}, {`{"b":"x"}`, true}, {`{"a":1,"b":"x"}`, false}}) {
		run := Compile_Run{text = IR, input = c.input, valid = c.valid}
		s := sweep_both(compile_under, &run)
		testing.expectf(t, run.wrong == 0, "%s: %d failed allocations changed the plan", c.input, run.wrong)
		testing.expectf(t, s.bad == 0, "%s: %d compiles leaked or double freed, first at %d", c.input, s.bad, s.first_bad)
	}
}

// Format validation OOM inside `not` (e.g. `{"not": {"type": "string", "format": "regex"}}`) must return `.No_Memory`
// or `.Exceeded`, never be swallowed as a normal format failure turning `not` into `valid = true`.
@(test)
test_not_regex_format_oom_never_valid :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	inner := mock.db_node(&b, mock.make_node({.String}, {format = "regex", assert_format = true}))
	root := mock.make_node(rules.EVERY_KIND)
	root.not = inner
	b.d.root = mock.db_node(&b, root)
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	expect_check(t, &plan, `"[a-z]+"`, false)
	expect_check(t, &plan, `"[unclosed"`, true)

	// Tight memory budget must end with `.Exceeded`, never `valid = true`.
	r_budget := mock.check_text(`"[a-z]+"`, &plan, opts = {budget = {memory = 64}})
	defer check.result_destroy(&r_budget)
	testing.expect(t, !r_budget.valid)
	testing.expect_value(t, r_budget.err.kind, check.Error_Kind.Exceeded)

	// Failing scratch allocator at every allocation point must either return `.No_Memory` or the true `valid = false`.
	doc, derr := mock.build_text(`"[a-z]+"`)
	testing.expect_value(t, derr, tape.Error{})
	defer tape.destroy(&doc)
	for fail_at in 0 ..< 40 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at, sticky = true}
		fa := util.failing_allocator(&f)
		rs := mock.check_text(`"[a-z]+"`, &plan, opts = {scratch = fa})
		testing.expectf(t, !rs.valid, "stream fail_at=%d: format OOM inverted `not` to valid=true", fail_at)
		testing.expectf(t, rs.err.kind == .No_Memory || rs.err.kind == .Not_Allowed, "stream fail_at=%d: unexpected err %v", fail_at, rs.err.kind)
		check.result_destroy(&rs)

		rd := check.check_document(&doc, &plan, {scratch = fa})
		testing.expectf(t, !rd.valid, "doc fail_at=%d: format OOM inverted `not` to valid=true", fail_at)
		testing.expectf(t, rd.err.kind == .No_Memory || rd.err.kind == .Not_Allowed, "doc fail_at=%d: unexpected err %v", fail_at, rd.err.kind)
		check.result_destroy(&rd)
		if !f.failed { break }
	}
}

// A factored object member combining a held array choice (`uniqueItems`) and an array count leaf (`minItems`)
// checks `tape.length` and `finish_choice_leaf_counts` on document walks and propagates scratch OOM cleanly.
@(test)
test_factored_choice_leaf_count_doc_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","one_of":[1,3],"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"a","unique":true,"resource":0},
{"k":"o","object":1,"resource":0},
{"k":"a","min_items":2,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"m","node":2,"required":true}]},
{"additional":-1,"keys":-1,"members":[{"name":"m","node":4,"required":true}]}],
"anchors":[],"names":[],"bases":[]}`
	plan := mock.ir_compile(t, IR)
	defer check.plan_destroy(&plan)
	for input in ([?]string{`{"m":[1]}`, `{"m":[1,1]}`, `{"m":[1,2]}`}) {
		doc, derr := mock.build_text(input)
		testing.expect_value(t, derr, tape.Error{})
		defer tape.destroy(&doc)
		run := Memory_Run{plan = &plan, input = input, doc = &doc}
		reference(&run)
		defer check.sink_destroy(&run.ref)
		defer check.result_destroy(&run.first)
		s := sweep_both(run_under, &run)
		testing.expectf(t, run.wrong == 0, "%s: %d failed allocations changed verdict", input, run.wrong)
		testing.expectf(t, s.bad == 0, "%s: %d runs leaked or double freed, first at %d", input, s.bad, s.first_bad)
	}
}

// Repeated checks under tight `opts.budget.memory` or failing `opts.scratch` must never leak permanently into `Plan.arena`.
@(test)
test_ready_automaton_no_plan_arena_leak_on_tight_scratch :: proc(t: ^testing.T) {
	util.deadline(t)
	IR :: `{"root":0,"uri":"",
"nodes":[{"k":"s","pattern":"^(ab|cd|ef|gh){4}[0-9]{2,5}$","resource":0}],
"arrays":[],"objects":[],"anchors":[],"names":[],"bases":[]}`
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	l, loaded := mock.load_ir(IR)
	testing.expect(t, loaded)
	defer mock.loaded_destroy(&l)
	plan, err := check.compile(&l.d, mem.tracking_allocator(&track))
	testing.expect_value(t, err.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	fail_scratch := util.Failing{backing = context.allocator, fail_at = 0, sticky = true}
	r0 := mock.check_text(`"abababab12"`, &plan, opts = {scratch = util.failing_allocator(&fail_scratch)})
	check.result_destroy(&r0)
	after_first := track.total_memory_allocated

	for _ in 0 ..< 100 {
		f := util.Failing{backing = context.allocator, fail_at = 0, sticky = true}
		r := mock.check_text(`"abababab12"`, &plan, opts = {scratch = util.failing_allocator(&f)})
		check.result_destroy(&r)
		rb := mock.check_text(`"abababab12"`, &plan, opts = {budget = {memory = 32}})
		check.result_destroy(&rb)
	}
	testing.expect_value(t, track.total_memory_allocated, after_first)

	expect_check(t, &plan, `"abababab12"`, true)
	expect_check(t, &plan, `"nope"`, false)
}

// `uniqueItems` and `primaryKey` hash-table inserts must not drop entries on OOM (never falsely accept a duplicate).
@(test)
test_unique_and_keys_value_oom_soundness :: proc(t: ^testing.T) {
	util.deadline(t)
	b1 := mock.db_init()
	b1.d.root = mock.db_node(&b1, mock.make_node({.Array}, {unique = true}))
	plan_u := mock.db_compile(t, &b1)
	defer check.plan_destroy(&plan_u)

	elems: [20]rules.Value
	for i in 0 ..< 19 { elems[i] = i64(i) }
	elems[19] = i64(0)

	for fail_at in 0 ..< 60 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at, sticky = true}
		fa := util.failing_allocator(&f)
		r := check.check_value(elems[:], &plan_u, {scratch = fa})
		testing.expectf(t, !r.valid, "uniqueItems value OOM fail_at=%d falsely accepted duplicate", fail_at)
		testing.expectf(t, r.err.kind == .No_Memory || r.err.kind == .Not_Unique, "uniqueItems value OOM fail_at=%d unexpected %v", fail_at, r.err.kind)
		check.result_destroy(&r)
		if !f.failed { break }
	}

	b2 := mock.db_init()
	k_cons := slice.clone([]rules.Key_Constraint{{members = slice.clone([]string{"id"}), primary = true}})
	k_node := mock.make_node({.Array})
	k_node.array = mock.db_arr(&b2, rules.Array{items = rules.NONE, keys = k_cons})
	b2.d.root = mock.db_node(&b2, k_node)
	plan_k := mock.db_compile(t, &b2)
	defer check.plan_destroy(&plan_k)

	rows_mem: [20][1]rules.Member_Value
	rows: [20]rules.Value
	for i in 0 ..< 19 {
		rows_mem[i][0] = {key = "id", value = i64(i)}
		rows[i] = rows_mem[i][:]
	}
	rows_mem[19][0] = {key = "id", value = i64(0)}
	rows[19] = rows_mem[19][:]

	for fail_at in 0 ..< 80 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at, sticky = true}
		fa := util.failing_allocator(&f)
		r := check.check_value(rows[:], &plan_k, {scratch = fa})
		testing.expectf(t, !r.valid, "primaryKey value OOM fail_at=%d falsely accepted duplicate", fail_at)
		testing.expectf(t, r.err.kind == .No_Memory || r.err.kind == .Not_Unique, "primaryKey value OOM fail_at=%d unexpected %v", fail_at, r.err.kind)
		check.result_destroy(&r)
		if !f.failed { break }
	}
}

// `check_stream` `.Last` fallback preserves the budgeted scratch allocator when `opts.scratch` is nil.
@(test)
test_stream_last_fallback_preserves_budgeted_scratch :: proc(t: ^testing.T) {
	util.deadline(t)
	b := mock.db_init()
	m := [1]rules.Member{{name = "a", node = mock.db_node(&b, mock.make_node({.Integer}))}}
	b.d.root = mock.db_node(&b, mock.db_object(&b, {members = m[:], additional = rules.NONE, keys = rules.NONE}, kinds = {.Object}))
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	r := mock.check_text(`{"a":"bad","a":42}`, &plan, nil, {dups = .Last, budget = {memory = 1 << 20}})
	defer check.result_destroy(&r)
	testing.expect(t, r.valid, "expected .Last duplicate override to pass under memory budget")
}

// Factored object compile with `patternProperties` handles OOM in `regex.scratch_make` / `regex.search` cleanly.
@(test)
test_factor_compile_patterns_oom :: proc(t: ^testing.T) {
	util.deadline(t)
	IR :: `{"root":0,"uri":"",
"nodes":[{"k":"o","any_of":[1,4],"resource":0},
{"k":"o","object":0,"resource":0},
{"k":"i","resource":0},
{"k":"s","resource":0},
{"k":"o","object":1,"resource":0}],
"arrays":[],
"objects":[{"additional":-1,"keys":-1,"members":[{"name":"a","node":2}],"patterns":[{"expression":"^x_","node":3}]},
{"additional":-1,"keys":-1,"members":[{"name":"b","node":3}]}],
"anchors":[],"names":[],"bases":[]}`
	l, loaded := mock.load_ir(IR)
	testing.expect(t, loaded)
	defer mock.loaded_destroy(&l)
	for fail_at in 0 ..< 120 {
		f := util.Failing{backing = context.allocator, fail_at = fail_at, sticky = true}
		p, err := check.compile(&l.d, util.failing_allocator(&f))
		if err.kind == .None {
			check.plan_destroy(&p)
		} else {
			testing.expect_value(t, err.kind, check.Error_Kind.No_Memory)
		}
		if !f.failed { break }
	}
}
