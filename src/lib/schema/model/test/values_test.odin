// Values of a model: fixed-capacity lists, zero defaults, and freeing large or deep values.
package model_test

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:testkit/util"

@(private = "file")
Tagged :: struct {
	tags: [dynamic; 4]string,
	n:    int,
}

@(private = "file")
Floaty :: struct {
	f: f64,
	n: int,
}

@(private = "file")
Zero_Default :: struct {
	count: int `model:"optional"`,
	name:  string,
}

@(test)
fixed_capacity_list_frees_every_element :: proc(t: ^testing.T) {
	util.deadline(t)
	m, cerr := model.compile(&model.Registry{}, Tagged)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	v: Tagged
	testing.expect_value(t, doc_load(&m, `{"tags":["x","y"],"n":1}`, &v, allocator = a), nil)
	testing.expect_value(t, len(v.tags), 2)
	model.free_value(&v, type_info_of(Tagged), a)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
fixed_capacity_list_default_is_compared_by_content :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	def: [dynamic; 4]string
	append(&def, "a")
	testing.expect_value(t, model.register_default(&reg, Tagged, "tags", def), nil)
	m, cerr := model.compile(&reg, Tagged)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	other := strings.clone("a")
	defer delete(other)
	v: Tagged
	append(&v.tags, other)
	text, err := dumped(&m, &v, {exclude_defaults = true})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, text, `{"n":0}`)

	// A load that leaves the field absent holds an independent copy of the default.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	w: Tagged
	testing.expect_value(t, doc_load(&m, `{"n":2}`, &w, allocator = a), nil)
	testing.expect_value(t, len(w.tags), 1)
	model.free_value(&w, type_info_of(Tagged), a)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
negative_zero_equals_a_zero_default :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register_default(&reg, Floaty, "f", 0.0), nil)
	m, cerr := model.compile(&reg, Floaty)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v := Floaty{n = 1}
	text, err := dumped(&m, &v, {exclude_defaults = true})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, text, `{"n":1}`)

	neg := -1.0
	v.f = 0.0 * neg
	text, err = dumped(&m, &v, {exclude_defaults = true})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, text, `{"n":1}`)
}

@(test)
optional_field_without_default_is_omitted_at_zero :: proc(t: ^testing.T) {
	util.deadline(t)
	m, cerr := model.compile(&model.Registry{}, Zero_Default)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v: Zero_Default
	v.name = "n"
	text, err := dumped(&m, &v, {exclude_defaults = true})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, text, `{"name":"n"}`)

	v.count = 3
	text, err = dumped(&m, &v, {exclude_defaults = true})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, text, `{"count":3,"name":"n"}`)
}

@(private = "file")
Wide :: struct {
	names: []string,
}

// Freeing a large list of owning elements asks the allocator for memory in proportion to the depth of the value,
// not to the number of elements.
@(test)
free_of_a_large_list_needs_memory_per_depth :: proc(t: ^testing.T) {
	util.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	N :: 20_000
	v: Wide
	v.names = make([]string, N, a)
	for &s in v.names { s = strings.clone("element", a) }
	before := track.current_memory_allocated
	testing.expect_value(t, track.peak_memory_allocated, before)
	model.free_value(&v, type_info_of(Wide), a)
	testing.expectf(t, track.peak_memory_allocated - before < 16 * 1024, "peak grew by %d bytes while freeing", track.peak_memory_allocated - before)
	testing.expect_value(t, len(track.allocation_map), 0)

	ints := make([]int, N * 5, a)
	before = track.current_memory_allocated
	peak := track.peak_memory_allocated
	model.free_value(&ints, type_info_of([]int), a)
	testing.expectf(t, track.peak_memory_allocated == peak, "freeing plain data asked for %d more bytes", track.peak_memory_allocated - peak)
}

@(private = "file")
Node :: struct {
	name: string,
	next: ^Node,
}

// A failing scratch allocator must not make free_value lose the memory of a deep value.
@(test)
free_of_a_deep_value_with_a_refusing_allocator :: proc(t: ^testing.T) {
	util.deadline(t)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)

	// Allocation through `a` fails once `armed` is set, frees still pass to the tracked heap.
	Gate :: struct { backing: runtime.Allocator, armed: bool }
	gate := Gate{backing = tracked}
	a := runtime.Allocator{
		procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
			g := (^Gate)(data)
			if g.armed && mode != .Free { return nil, .Out_Of_Memory }
			return g.backing.procedure(g.backing.data, mode, size, align, old, old_size, loc)
		},
		data = &gate,
	}

	head: ^Node
	for _ in 0 ..< 100 {
		n := new(Node, tracked)
		n.name = strings.clone("x", tracked)
		n.next = head
		head = n
	}
	gate.armed = true
	model.free_value(&head, type_info_of(^Node), a)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
patch_capture_map_copy_oom_no_leak :: proc(t: ^testing.T) {
	util.deadline(t)
	Pair :: struct { a, b: string }
	Holder :: struct {
		extra: map[string]Pair `stury:",unknown"`,
		set:   model.Fields_Set,
	}
	m, cerr := model.compile(nil, Holder)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	patch_doc := built(t, `{"k3":{"a":"v3a","b":"v3b"}}`)
	defer tape.destroy(&patch_doc)

	for fail_at in 0 ..< 48 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		tracked := mem.tracking_allocator(&track)

		existing: Holder
		existing.extra = make(map[string]Pair, 2, tracked)
		existing.extra[strings.clone("k1", tracked)] = {strings.clone("v1a", tracked), strings.clone("v1b", tracked)}
		existing.extra[strings.clone("k2", tracked)] = {strings.clone("v2a", tracked), strings.clone("v2b", tracked)}

		f := util.Failing{backing = tracked, fail_at = fail_at}
		fa := util.failing_allocator(&f)
		err := model.patch_document(&m, &existing, &patch_doc, allocator = fa)
		model.error_destroy(err, fa)
		model.free_value(&existing, type_info_of(Holder), tracked)
		testing.expectf(t, len(track.allocation_map) == 0, "fail_at=%d leaked %d allocations", fail_at, len(track.allocation_map))
		if !f.failed { break }
	}
}

@(test)
utf16_strings_rejected_cleanly_in_plan_validators_and_values :: proc(t: ^testing.T) {
	util.deadline(t)

	With_S16 :: struct { s: string16 }
	With_C16 :: struct { s: cstring16 }
	Distinct_S16 :: distinct string16

	// 1. Plan compilation rejects `string16`, `cstring16`, and distinct `string16` as `.Unsupported`.
	for ti_case in ([?]struct { name: string, err: model.Error }{
		{"string16",  func_compile_s16()},
		{"cstring16", func_compile_c16()},
		{"distinct string16", func_compile_ds16()},
	}) {
		me, is_me := ti_case.err.(model.Model_Error)
		testing.expectf(t, is_me && me.kind == .Unsupported, "%s: want Model_Error.Unsupported, got %v", ti_case.name, ti_case.err)
	}

	// 2. Named `string` validator rejects `string16` (type mismatch) instead of reading UTF-16 bytes as UTF-8.
	vr: model.Validator_Registry
	model.validator_registry_init(&vr)
	defer model.validator_registry_destroy(&vr)
	check_str :: proc(v: string, r: ^model.Report) {
		if len(v) == 0 { model.fail(r, "empty") }
	}
	testing.expect_value(t, model.register_named_validator(&vr, "is_str", string, check_str), nil)
	entry := vr.entries["is_str"]
	s16_val := string16("hi")
	rep := model.Report{allocator = context.allocator}
	rep.failures.allocator = context.allocator
	defer delete(rep.failures)
	entry.fn(s16_val, &rep, entry.data)
	testing.expectf(t, rep.failed && len(rep.failures) == 1 && rep.failures[0].message == "validator type mismatch", "expected type mismatch, got %v", rep.failures)

	// And `register_named_validator` for `string16` must NOT attach a UTF-8 `vfn` scalar extractor.
	check_s16 :: proc(v: string16, r: ^model.Report) { _ = v; _ = r }
	testing.expect_value(t, model.register_named_validator(&vr, "s16_v", string16, check_s16), nil)
	testing.expect(t, vr.entries["s16_v"].vfn == nil)

	// 3. `values`: `free_value` on structs holding `string16`/`cstring16` (e.g. skipped fields) is a safe no-op without
	// freeing UTF-16 literals as UTF-8, and `register_default` (`copy_value`) rejects `string16` cleanly.
	a16 := With_S16{s = string16("ab")}
	model.free_value(&a16, type_info_of(With_S16), context.allocator)

	u1 := [3]u16{'o', 'k', 0}
	ca := With_C16{s = cstring16(&u1[0])}
	model.free_value(&ca, type_info_of(With_C16), context.allocator)

	With_Skipped_S16 :: struct {
		keep: string,
		skip: string16 `stury:"-"`,
	}
	m_skip, merr := model.compile(nil, With_Skipped_S16)
	defer model.destroy(&m_skip)
	testing.expect_value(t, merr, nil)
	doc := built(t, `{"keep":"ok"}`)
	defer tape.destroy(&doc)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)

	loaded: With_Skipped_S16
	testing.expect_value(t, model.load_document(&m_skip, &doc, &loaded, allocator = tracked), nil)
	testing.expect_value(t, loaded.keep, "ok")
	loaded.skip = string16("stay")
	model.free_value(&loaded, type_info_of(With_Skipped_S16), tracked)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)

	reg: model.Registry
	defer model.destroy(&reg)
	def_s16 := string16("def")
	testing.expect_value(t, model.register_default(&reg, With_S16, "s", def_s16), runtime.Allocator_Error.Invalid_Argument)

	func_compile_s16 :: proc() -> model.Error {
		m, err := model.compile(nil, With_S16)
		if err == nil { model.destroy(&m) }
		return err
	}
	func_compile_c16 :: proc() -> model.Error {
		m, err := model.compile(nil, With_C16)
		if err == nil { model.destroy(&m) }
		return err
	}
	func_compile_ds16 :: proc() -> model.Error {
		m, err := model.compile(nil, Distinct_S16)
		if err == nil { model.destroy(&m) }
		return err
	}
}
