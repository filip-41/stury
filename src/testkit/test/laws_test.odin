package testkit_test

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
import mw "stury:testkit/mock_walk"
import "stury:testkit"

// Format handle sharing `mock.FMT` callbacks without `.Rewalk` so `build.read_scan` needs no rewalk hook.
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

@(private = "file")
TEST_GRAMMAR :: mw.Grammar{facts = .None, numbers = .Strict_Scan, strings = .Escaped_Ascii}

@(private = "file")
kw_run :: proc "contextless" (
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (u64, tape.Error, bool) {
	return mw.walk(src, opts, &mock.RULES, TEST_GRAMMAR, h, regs, on)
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

	// `scan_agrees_with_member` with duplicate keys.
	dup_src := transmute([]u8)string(`{"k":1,"other":2,"k":3}`)
	testing.expect(t, testkit.scan_agrees_with_member(t, &TEST_READS, &TEST_FMT, dup_src, {"k", "other", "missing"}, "dups"))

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
