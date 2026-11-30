// Values of a model: fixed-capacity lists, zero defaults, and freeing large or deep values.
package model_test

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:test/util"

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
