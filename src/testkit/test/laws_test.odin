package testkit_test

import "base:intrinsics"
import "base:runtime"
import "core:math/rand"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit"

// Format handle sharing `mock.FMT` callbacks without `.Rewalk` so `build.read_find`/`read_scan` need no rewalk hook.
@(private = "file", rodata)
TEST_FMT := tape.Format {
	name      = "mock",
	id        = tape.FORMAT_ID_JSON,
	caps      = {.Walks_Alone, .Json_Numbers},
	dups      = .Last,
	bounds    = mock.bounds,
	decode    = mock.decode,
	room      = mock.room,
	number    = mock.number,
	same_text = mock.same_text,
	key_hash  = mock.key_hash,
}

// Minimal JSON walker supporting full hook protocol (`.Skips`, `.Levels`, `.Rooms`, `.Keeps`) so `testkit`'s
// hook, scan, find, and reader-agreement laws run end-to-end without importing any format package.
@(private = "file")
Keep_Walk :: struct($H: typeid) {
	src:        []u8,
	pos:        u64,
	h:          ^H,
	regs:       ^hook.Regs,
	depth:      u64,
	max_depth:  u64,
	steps_left: u64,
	resting:    bool,
	res:        hook.Walk_Result,
}

@(private = "file")
kw_ws :: proc "contextless" (p: ^Keep_Walk($H)) {
	for p.pos < u64(len(p.src)) {
		switch p.src[p.pos] {
		case ' ', '\t', '\r', '\n':
			p.pos += 1
		case:
			return
		}
	}
}

@(private = "file")
kw_fail :: proc "contextless" (p: ^Keep_Walk($H), kind: tape.Fault_Kind) -> bool {
	p.res = hook.walk_result(p.pos, u8(kind))
	return false
}

@(private = "file")
kw_string :: proc "contextless" (p: ^Keep_Walk($H), role: tape.Role) -> (tape.Token, bool) {
	p.pos += 1
	lo := p.pos
	sp := tape.SPELLING_QUOTED | tape.SPELLING_ASCII
	for p.pos < u64(len(p.src)) && p.src[p.pos] != '"' {
		c := p.src[p.pos]
		if c == '\\' {
			sp = (sp | tape.SPELLING_DECODE) &~ tape.SPELLING_ASCII
			p.pos += 1
		} else if c >= 0x80 {
			sp &~= tape.SPELLING_ASCII
		}
		p.pos += 1
	}
	if p.pos >= u64(len(p.src)) {
		return {}, kw_fail(p, .Truncated)
	}
	t := tape.Token{lo = lo, n = u32(p.pos - lo), kind = .String, role = role, spelling = sp}
	p.pos += 1
	return t, true
}

@(private = "file")
kw_skip_value :: proc "contextless" (p: ^Keep_Walk($H)) -> bool {
	inner: hook.No_Hooks
	regs: hook.Regs
	sub := Keep_Walk(hook.No_Hooks) {
		src        = p.src,
		pos        = p.pos,
		h          = &inner,
		regs       = &regs,
		depth      = p.depth,
		max_depth  = p.max_depth,
		steps_left = p.steps_left,
	}
	ok := kw_value(&sub, hook.no_hook)
	p.pos, p.steps_left, p.res = sub.pos, sub.steps_left, sub.res
	return ok
}

@(private = "file")
kw_emit :: proc "contextless" (
	p: ^Keep_Walk($H),
	t: tape.Token,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (hook.Action, bool) {
	if p.resting {
		return .Next, true
	}
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Levels in C {
		if t.kind > .Plain && t.kind != .End && int(p.regs.c) >= hook.levels_held(p.h) && !hook.levels_grow(p.h, int(p.regs.c) + 1, p.regs, t.lo) {
			p.res = hook.walk_result(t.lo, hook.WALK_NO_MEMORY)
			return .Stop, false
		}
	}
	when .Rooms in C {
		if t.role <= .Key && t.kind != .End && uintptr(p.regs.a) >= hook.rooms_end(p.h) && !hook.rooms_grow(p.h, p.regs, t.lo) {
			p.res = hook.walk_result(t.lo, hook.WALK_NO_MEMORY)
			return .Stop, false
		}
	}
	act: hook.Action
	p.regs^, act = on(p.h, p.regs^, t)
	if act == .Stop {
		p.res = hook.walk_result(t.lo, hook.WALK_STOPPED)
		return .Stop, false
	}
	return act, true
}

@(private = "file")
kw_container :: proc "contextless" (
	p: ^Keep_Walk($H),
	kind: tape.Kind,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	open_pos := p.pos
	if p.depth >= p.max_depth {
		p.res = hook.walk_result(open_pos, hook.WALK_TOO_DEEP)
		return false
	}
	if p.steps_left == 0 {
		p.res = hook.walk_result(open_pos, hook.WALK_STEPS)
		return false
	}
	p.steps_left -= 1
	p.depth += 1
	p.pos += 1
	act := kw_emit(p, {lo = open_pos, n = 1, kind = kind, role = .Value}, on) or_return
	_ = act

	when .Keeps in C {
		if act == .Keep || act == .Keep_Stubs {
			K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
			Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
			sub := Keep_Walk(Inner) {
				src        = p.src,
				pos        = open_pos,
				h          = (^Inner)(hook.keeps_inner(p.h)),
				regs       = p.regs,
				depth      = p.depth - 1,
				max_depth  = p.max_depth,
				steps_left = p.steps_left + 1,
			}
			wrap_whole :: #force_inline proc "contextless" (h: ^Inner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
				f := intrinsics.type_polymorphic_record_parameter_value(K, 2)
				return f(h, s, t)
			}
			wrap_stubs :: #force_inline proc "contextless" (h: ^Inner, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
				f := intrinsics.type_polymorphic_record_parameter_value(K, 3)
				return f(h, s, t)
			}
			ok := kw_container(&sub, kind, wrap_whole) if act == .Keep else kw_container(&sub, kind, wrap_stubs)
			p.pos, p.steps_left, p.res = sub.pos, sub.steps_left, sub.res
			p.depth -= 1
			if !ok {
				return false
			}
			_, ok_end := kw_emit(p, {lo = p.pos - 1, n = 1, kind = .End, role = .Value}, on)
			return ok_end
		}
	}

	skip_body := false
	rest_body := false
	when .Skips in C {
		skip_body = act == .Skip
		rest_body = act == .Rest
	}
	if rest_body {
		p.resting = true
	}
	if skip_body {
		p.pos = open_pos
		p.depth -= 1
		p.steps_left += 1
		if !kw_skip_value(p) {
			return false
		}
		_, ok_end := kw_emit(p, {lo = p.pos - 1, n = 1, kind = .End, role = .Value}, on)
		return ok_end
	}

	end := u64(len(p.src))
	close_ch := u8('}') if kind == .Object else u8(']')
	kw_ws(p)
	if p.pos < end && p.src[p.pos] == close_ch {
		lo := p.pos
		p.pos += 1
		p.depth -= 1
		_, ok_end := kw_emit(p, {lo = lo, n = 1, kind = .End, role = .Value}, on)
		return ok_end
	}
	for {
		if kind == .Object {
			kw_ws(p)
			if p.pos >= end || p.src[p.pos] != '"' {
				return kw_fail(p, .Bad_Char)
			}
			key := kw_string(p, .Key) or_return
			kact := kw_emit(p, key, on) or_return
			_ = kact
			kw_ws(p)
			if p.pos >= end || p.src[p.pos] != ':' {
				return kw_fail(p, .Bad_Char)
			}
			p.pos += 1
			skip_val := false
			when .Skips in C {
				skip_val = kact == .Skip
			}
			if skip_val {
				kw_skip_value(p) or_return
			} else {
				kw_value(p, on) or_return
			}
		} else {
			kw_value(p, on) or_return
		}
		kw_ws(p)
		if p.pos >= end {
			return kw_fail(p, .Truncated)
		}
		if p.src[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.src[p.pos] == close_ch {
			lo := p.pos
			p.pos += 1
			p.depth -= 1
			_, ok_end := kw_emit(p, {lo = lo, n = 1, kind = .End, role = .Value}, on)
			return ok_end
		}
		return kw_fail(p, .Bad_Char)
	}
}

@(private = "file")
kw_value :: proc "contextless" (
	p: ^Keep_Walk($H),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	kw_ws(p)
	end := u64(len(p.src))
	if p.pos >= end {
		return kw_fail(p, .Truncated)
	}
	switch p.src[p.pos] {
	case '{':
		return kw_container(p, .Object, on)
	case '[':
		return kw_container(p, .Array, on)
	case '"':
		t := kw_string(p, .Value) or_return
		_, ok := kw_emit(p, t, on)
		return ok
	case 't', 'f', 'n':
		words := [3]string{"true", "false", "null"}
		kinds := [3]tape.Kind{.True, .False, .Null}
		for w, i in words {
			if p.pos + u64(len(w)) <= end && string(p.src[p.pos:][:len(w)]) == w {
				lo := p.pos
				p.pos += u64(len(w))
				_, ok := kw_emit(p, {lo = lo, n = u32(len(w)), kind = kinds[i], role = .Value}, on)
				return ok
			}
		}
		return kw_fail(p, .Bad_Char)
	case:
		lo := p.pos
		for p.pos < end {
			switch p.src[p.pos] {
			case ',', ']', '}', ' ', '\t', '\r', '\n':
			case:
				p.pos += 1
				continue
			}
			break
		}
		if p.pos == lo {
			return kw_fail(p, .Bad_Char)
		}
		q, spelled, fault := tape.number_scan(raw_data(p.src)[lo:], raw_data(p.src)[p.pos:], true, false)
		if fault != .None || intrinsics.ptr_sub(q, raw_data(p.src)[lo:]) != int(p.pos - lo) {
			return kw_fail(p, .Bad_Number)
		}
		_, ok := kw_emit(p, {lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value, spelling = u16(spelled)}, on)
		return ok
	}
}

@(private = "file")
kw_run :: proc "contextless" (
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (u64, tape.Error, bool) {
	p := Keep_Walk(H) {
		src        = src,
		h          = h,
		regs       = regs,
		max_depth  = tape.read_depth(opts),
		steps_left = opts.budget.steps if opts.budget.steps != 0 else max(u64),
	}
	if !kw_value(&p, on) {
		return hook.walk_error(p.res, &mock.RULES)
	}
	root_close := p.pos
	kw_ws(&p)
	if p.pos < u64(len(src)) {
		return p.pos, tape.Fault{at = p.pos, rules = &mock.RULES, kind = .Bad_Char}, false
	}
	return root_close, nil, false
}

@(private = "file")
probe_walk :: proc(src: []u8, opts: tape.Options, h: ^testkit.Probe, regs: ^hook.Regs) -> (u64, tape.Error) {
	at, err, _ := kw_run(src, opts, h, regs, testkit.probe_hook)
	return at, err
}

@(private = "file")
bare_walk :: proc(src: []u8, opts: tape.Options, h: ^testkit.Probe_Bare, regs: ^hook.Regs) -> (u64, tape.Error) {
	at, err, _ := kw_run(src, opts, h, regs, testkit.bare_hook)
	return at, err
}

@(private = "file")
kw_validate :: proc "contextless" (src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return kw_run(src, opts, h, regs, hook.no_hook)
}

@(private = "file")
kw_builder :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return kw_run(src, opts, h, regs, build.builder_hook)
}

@(private = "file")
kw_finder :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Finder, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return kw_run(src, opts, h, regs, build.finder_hook)
}

@(private = "file")
kw_scanner :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return kw_run(src, opts, h, regs, build.scanner_hook)
}

@(private = "file")
kw_typed_cb :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.text_hook(h, s, t, mock.number)
}

@(private = "file")
kw_typed :: proc "contextless" (src: []u8, opts: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return kw_run(src, opts, h, regs, kw_typed_cb)
}

@(private = "file", rodata)
TEST_READS := tape.Reads {
	validate = proc(f: ^tape.Format, src: []u8, opts: tape.Options, a: runtime.Allocator) -> tape.Error {
		return build.read_validate(src, f, opts, a, 0, kw_validate)
	},
	build = proc(f: ^tape.Format, src: []u8, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build.read_build(src, f, &mock.RULES, opts, a, mock.bound, kw_builder, build.builder_finish_dups, reserve = false)
	},
	find = proc(f: ^tape.Format, src: []u8, path: []tape.Step, read: tape.Read_Options, opts: tape.Options, a: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
		return build.read_find(src, path, f, read, opts, a, nil, nil, kw_finder)
	},
	scan = proc(f: ^tape.Format, src: []u8, demand: ^tape.Demand, read: tape.Read_Options, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build.read_scan(src, demand, f, read, opts, a, nil, mock.bound, kw_scanner)
	},
}

@(private = "file")
test_value_read :: proc(f: ^tape.Format, src: []u8, v: ^testkit.Value, opts: tape.Options, allocator: runtime.Allocator) -> tape.Error {
	return typed.read(src, v, testkit.Value, f, "json", opts, {}, allocator, typed.Text_Reader, kw_typed)
}

@(test)
hooks_protocol_and_cancel :: proc(t: ^testing.T) {
	testkit.deadline(t)

	texts := []string{
		`{"a":[1,{"b":true,"c":null}],"d":"x"}`,
		`[[1,2],{},[]]`,
	}
	testkit.hook_protocol(t, probe_walk, texts)
	testkit.hook_inner_rooms(t, bare_walk, texts)
	testkit.hook_cancel(t, probe_walk, `{"a":[1,2,3],"b":4}`, 3)
}

@(test)
laws_readers_and_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 19)

	// `readers_agree` + `expect_agreement` across valid (with duplicate keys, arrays, null) and invalid inputs.
	a: testkit.Agreement
	defer delete(a.shapes)
	samples := []string{
		`{"a":1,"b":[10,{"c":"hi"},null],"a":2}`,
		`[{"x":true},{"x":false},123]`,
		`{"bad":`,
	}
	for s, i in samples {
		testkit.readers_agree(t, &TEST_READS, &TEST_FMT, transmute([]u8)s, {}, "sample", &a)
		_ = i
	}
	testkit.expect_agreement(t, &a, {texts = 2, refused = 1, scans = 10, on_path = 10, shapes = 5})

	// `find_agrees_with_member` with duplicate keys.
	dup_src := transmute([]u8)string(`{"k":1,"other":2,"k":3}`)
	testing.expect(t, testkit.find_agrees_with_member(t, &TEST_READS, &TEST_FMT, dup_src, {"k", "other", "missing"}, "dups"))

	// `steps_budget_agree` on 3 containers (root object + nested array + nested object).
	budget_src := transmute([]u8)string(`{"a":[{"b":1}]}`)
	testkit.steps_budget_agree(t, &TEST_READS, &TEST_FMT, budget_src, {tape.Name("a"), tape.Index(0), tape.Name("b")}, 3, 11)

	// `threads_agree` and `threads_fit` with serial runner.
	runner := testkit.serial_runner(4)
	ok, built := testkit.threads_agree(t, &TEST_READS, &TEST_FMT, budget_src, {}, &runner, "serial")
	testing.expect(t, ok && built)
	testing.expect(t, testkit.threads_fit(t, &TEST_READS, &TEST_FMT, budget_src, {budget = {memory = 4096}}, &runner, "fit"))

	// `reference_answers` preserves `context.user_ptr` even on `.Descend` sorting.
	doc, derr := TEST_READS.build(&TEST_FMT, dup_src, {}, context.allocator)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&doc)
	sentinel := 12345
	saved_user := context.user_ptr
	context.user_ptr = &sentinel
	defer context.user_ptr = saved_user
	ref_out := make([dynamic]testkit.Ref_Answer)
	defer delete(ref_out)
	testkit.reference_answers(&doc, {tape.Descend{}, tape.Name("k")}, .Last, &ref_out)
	testing.expect_value(t, context.user_ptr, rawptr(&sentinel))
	testing.expect(t, len(ref_out) > 0)

	// `render_doc`, `same_documents`, `mutate`.
	testing.expect_value(t, testkit.render_doc(&doc), `{"k":1,"other":2,"k":3}`)
	testing.expect(t, testkit.same_documents(doc, doc))
	mutated := testkit.mutate(dup_src, "{}")
	testing.expect(t, len(mutated) <= len(dup_src) + 1)
}

@(test)
typed_laws_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: testkit.Typed_Agreement
	cases := []string{
		`{"n":42,"s":"ok","b":true,"a":[1,null,-0.5]}`,
		`{"k":1,"k":2}`,
		`{"bad":`,
		`1e500`,
	}
	for c in cases {
		testing.expect(t, testkit.unmarshal_agrees(t, &TEST_READS, &TEST_FMT, test_value_read, transmute([]u8)c, {}, c, &ta))
	}
	testing.expect(t, ta.read == 2 && ta.refused == 1 && ta.typed == 1)

	// `value_free` and `values_equal`.
	v1: testkit.Value
	err1 := test_value_read(&TEST_FMT, transmute([]u8)string(`{"x":[1,"hi",false]}`), &v1, {}, context.allocator)
	testing.expect_value(t, err1, nil)
	defer testkit.value_free(v1)
	v2: testkit.Value
	err2 := test_value_read(&TEST_FMT, transmute([]u8)string(`{"x":[1,"hi",false]}`), &v2, {}, context.allocator)
	testing.expect_value(t, err2, nil)
	defer testkit.value_free(v2)
	testing.expect(t, testkit.values_equal(v1, v2))

	// `expect_typed_refusal` and `expect_path`.
	S :: struct {
		x: int,
	}
	dst: S
	path := make([dynamic]tape.Step)
	defer delete(path)
	rerr := typed.read(transmute([]u8)string(`{"x":"nope"}`), &dst, S, &TEST_FMT, "json", {}, {path = &path}, context.allocator, typed.Text_Reader, kw_typed)
	testing.expect(t, testkit.expect_typed_refusal(t, rerr, .Expected_Integer, 5))
	testkit.expect_path(t, path[:], {"x"})
}

@(test)
writes_values_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)

	doc, err := mock.build_text(`{"a":1.0,"b":[true,false,null,"hi\n"]}`)
	testing.expect_value(t, err, nil)
	defer tape.destroy(&doc)

	written := mock.text_of(&doc)
	defer delete(written)
	back, berr := mock.build_text(written)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&back)

	testing.expect(t, testkit.values_agree(t, &doc, tape.ROOT, &back, tape.ROOT, {number_values = true}, "round-trip"))

	// `.Bytes` nodes compare their payload bytes (not just kind).
	b1, _ := mock.build_text(`"abcd"`)
	defer tape.destroy(&b1)
	b2, _ := mock.build_text(`"abcd"`)
	defer tape.destroy(&b2)
	mock.mark_bytes(&b1, tape.ROOT)
	mock.mark_bytes(&b2, tape.ROOT)
	testing.expect(t, testkit.values_agree(t, &b1, tape.ROOT, &b2, tape.ROOT, {}, "equal bytes"))

	// Facts comparison via `tape.attribute` and `tape.fact_number`.
	src_a := transmute([]u8)string(`k="v"`)
	af_a, ok_a := tape.attribute_fact(tape.ROOT, 0, 1, u64(len(src_a)))
	testing.expect(t, ok_a)
	src_b := transmute([]u8)string(`k = 'v'`)
	af_b, ok_b := tape.attribute_fact(tape.ROOT, 0, 1, u64(len(src_b)))
	testing.expect(t, ok_b)
	tn := tape.Fact{node = tape.ROOT, kind = .Tag_Number, value_at = 99}
	fa_doc := tape.Document{src = src_a, nodes = {{lo = 0, n = 1, kind = .Object, role = .Value}}, facts = {af_a, tn}, format = &TEST_FMT}
	fb_doc := tape.Document{src = src_b, nodes = {{lo = 0, n = 1, kind = .Object, role = .Value}}, facts = {af_b, tn}, format = &TEST_FMT}
	testing.expect(t, testkit.values_agree(t, &fa_doc, tape.ROOT, &fb_doc, tape.ROOT, {facts = {.Attribute, .Tag_Number}}, "facts"))
}

@(test)
check_parity_law :: proc(t: ^testing.T) {
	testkit.deadline(t)

	b := mock.db_init()
	int_node := mock.db_node(&b, mock.make_node({.Integer}))
	b.d.root = mock.db_node(&b, mock.db_object(&b, {
		members    = {{name = "a", node = int_node, required = true}},
		additional = rules.NONE,
		keys       = rules.NONE,
	}))
	plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&plan)

	for tc in ([]struct{text: string, valid: bool}{
		{`{"a":1}`, true},
		{`{"a":"nope"}`, false},
	}) {
		sink: check.Sink
		check.sink_init(&sink)
		r_s := mock.check_text(tc.text, &plan)
		r_ss := mock.check_text(tc.text, &plan, sink = &sink)
		testkit.check_parity(t, &plan, &mock.READS, &mock.FMT, transmute([]u8)tc.text, tc.valid, r_s, r_ss, &sink, check_err = true)
	}
}
