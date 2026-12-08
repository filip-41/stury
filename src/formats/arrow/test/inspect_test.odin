package arrow_tests

import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
arrow_inspect_file_and_stream_flat_and_nested :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[
		{"id":1,"name":"alice","score":9.5,"ok":true,"tags":["a","b"],"meta":{"x":10,"y":"hi"}},
		{"id":2,"name":null,"score":2.5,"ok":false,"tags":[],"meta":null},
		{"id":3,"name":"carol","score":null,"ok":true,"tags":null,"meta":{"x":20,"y":null}},
		{"id":4,"name":"dave","score":7.0,"ok":null,"tags":["c"],"meta":{"x":30,"y":"ok"}}
	]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for spec in ([?]arrow.Spec{.File, .Stream}) {
		for comp in ([?]arrow.Compression_Codec{.None, .LZ4_Frame}) {
			ipc, _, werr := arrow.write(&jdoc, spec, {}, {batch_rows = 2, compression = comp})
			testing.expectf(t, werr == nil, "spec=%v comp=%v werr=%v", spec, comp, werr)
			defer delete(ipc)

			info, ierr := arrow.inspect(ipc)
			testing.expectf(t, ierr == nil, "spec=%v comp=%v ierr=%v", spec, comp, ierr)
			defer arrow.inspect_destroy(&info)

			testing.expect_value(t, info.is_file, spec == .File)
			testing.expect_value(t, info.num_rows, i64(4))
			testing.expect_value(t, info.num_batches, 2)
			testing.expect_value(t, len(info.batches), 2)
			testing.expect_value(t, info.batches[0].index, 0)
			testing.expect_value(t, info.batches[0].num_rows, i64(2))
			testing.expect(t, info.batches[0].body_length > 0)
			testing.expect_value(t, info.batches[0].compression, comp)
			testing.expect_value(t, info.batches[1].index, 1)
			testing.expect_value(t, info.batches[1].num_rows, i64(2))

			testing.expect_value(t, len(info.columns), 6)
			testing.expect_value(t, info.columns[0].name, "id")
			testing.expect_value(t, info.columns[0].type_name, "int64")
			testing.expect_value(t, info.columns[0].nullable, false)
			testing.expect_value(t, info.columns[0].null_count, i64(0))
			testing.expect_value(t, info.columns[0].child_count, 0)

			testing.expect_value(t, info.columns[1].name, "name")
			testing.expect_value(t, info.columns[1].type_name, "utf8")
			testing.expect_value(t, info.columns[1].nullable, true)
			testing.expect_value(t, info.columns[1].null_count, i64(1))

			testing.expect_value(t, info.columns[2].name, "score")
			testing.expect_value(t, info.columns[2].type_name, "float64")
			testing.expect_value(t, info.columns[2].null_count, i64(1))

			testing.expect_value(t, info.columns[3].name, "ok")
			testing.expect_value(t, info.columns[3].type_name, "bool")
			testing.expect_value(t, info.columns[3].null_count, i64(1))

			testing.expect_value(t, info.columns[4].name, "tags")
			testing.expect_value(t, info.columns[4].type_name, "list<utf8>")
			testing.expect_value(t, info.columns[4].null_count, i64(1))
			testing.expect_value(t, info.columns[4].child_count, 1)

			testing.expect_value(t, info.columns[5].name, "meta")
			testing.expect_value(t, info.columns[5].type_name, "struct<x: int64, y: utf8>")
			testing.expect_value(t, info.columns[5].null_count, i64(1))
			testing.expect_value(t, info.columns[5].child_count, 2)
		}
	}
}

@(test)
arrow_inspect_explicit_types_zero_rows_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`[]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	fields := []arrow.Field{
		{name = "a", kind = .Int, bit_width = 16, is_signed = false, nullable = false},
		{name = "b", kind = .Floating_Point, precision = .Single, nullable = true},
		{name = "c", kind = .Fixed_Size_Bin, bit_width = 8, nullable = true},
	}
	schema := arrow.Schema{fields = fields}
	ipc, _, werr := arrow.write(&jdoc, .File, {}, {schema = &schema})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	info, ierr := arrow.inspect(ipc)
	testing.expect_value(t, ierr, nil)
	defer arrow.inspect_destroy(&info)

	testing.expect_value(t, info.is_file, true)
	testing.expect_value(t, info.num_rows, i64(0))
	testing.expect_value(t, info.num_batches, 0)
	testing.expect_value(t, len(info.columns), 3)
	testing.expect_value(t, info.columns[0].type_name, "uint16")
	testing.expect_value(t, info.columns[1].type_name, "float32")
	testing.expect_value(t, info.columns[2].type_name, "fixed_size_binary[8]")

	// Invalid / truncated inputs return clean faults.
	_, bad_err := arrow.inspect(transmute([]u8)string("not arrow"))
	testing.expect(t, bad_err != nil)
	_, empty_err := arrow.inspect(nil)
	testing.expect(t, empty_err != nil)
}

@(test)
arrow_inspect_budgets_utf8_and_truncated_file :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Truncated Arrow IPC File header (`ARROW1\x00\x00`) must dispatch to `.File` -> `bad_magic`, not `.Stream` `truncated`.
	trunc_file := []u8{'A', 'R', 'R', 'O', 'W', '1', 0, 0, 1, 2, 3, 4}
	_, tf_err := arrow.inspect(trunc_file)
	tf_fault, is_tf_fault := tf_err.(tape.Fault)
	testing.expectf(t, is_tf_fault && tf_fault.rules != nil && int(tf_fault.detail) < len(tf_fault.rules.details) && tf_fault.rules.details[tf_fault.detail].code == "bad_magic", "got %v", tf_err)

	// 2. Memory and step budgets enforced on cloned names, `format_arrow_type`, and column * batch loop.
	jdoc, jerr := json.build(transmute([]u8)string(`[]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	long_name := strings.repeat("x", 2048)
	defer delete(long_name)
	nested_children := []arrow.Field{
		{name = long_name, kind = .Int, bit_width = 64, is_signed = true, nullable = true},
	}
	big_fields := []arrow.Field{
		{name = long_name, kind = .Struct, nullable = true, children = nested_children},
	}
	big_schema := arrow.Schema{fields = big_fields}
	ipc, _, werr := arrow.write(&jdoc, .File, {}, {schema = &big_schema})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	_, mem_err := arrow.inspect(ipc, {budget = {memory = 1024}})
	mem_ex, is_mem_ex := mem_err.(tape.Exceeded)
	testing.expectf(t, is_mem_ex && mem_ex.kind == .Memory, "got %v", mem_err)

	_, step_err := arrow.inspect(ipc, {budget = {steps = 1}})
	step_ex, is_step_ex := step_err.(tape.Exceeded)
	testing.expectf(t, is_step_ex && step_ex.kind == .Steps, "got %v", step_err)

	// 3. Invalid UTF-8 field name rejected in strict mode, accepted with `.Invalid_Utf8` tolerance.
	bad_bytes := [?]u8{'b', 'a', 'd', 0xFF}
	bad_utf8_name := string(bad_bytes[:])
	utf8_fields := []arrow.Field{
		{name = bad_utf8_name, kind = .Int, bit_width = 32, is_signed = true, nullable = false},
	}
	utf8_schema := arrow.Schema{fields = utf8_fields}
	utf8_ipc, _, uwerr := arrow.write(&jdoc, .File, {}, {schema = &utf8_schema})
	testing.expect_value(t, uwerr, nil)
	defer delete(utf8_ipc)

	_, strict_err := arrow.inspect(utf8_ipc)
	sf, is_sf := strict_err.(tape.Fault)
	testing.expectf(t, is_sf && sf.rules != nil && int(sf.detail) < len(sf.rules.details) && sf.rules.details[sf.detail].code == "invalid_utf8", "got %v", strict_err)

	lax_info, lax_err := arrow.inspect(utf8_ipc, {tolerate = {.Invalid_Utf8}})
	testing.expect_value(t, lax_err, nil)
	defer arrow.inspect_destroy(&lax_info)
	testing.expect_value(t, len(lax_info.columns), 1)

	// 4. Nested schema formatting and cumulative memory budget across metadata decode + inspect allocations.
	leaf := []arrow.Field{{name = "v", kind = .Int, bit_width = 64, is_signed = true, nullable = true}}
	layers := make([][]arrow.Field, 20)
	defer {
		for l in layers { delete(l) }
		delete(layers)
	}
	cur := leaf
	for i in 0 ..< len(layers) {
		layer := make([]arrow.Field, 1)
		layer[0] = {name = "item", kind = .List, nullable = true, children = cur}
		layers[i] = layer
		cur = layer
	}
	nested_schema := arrow.Schema{fields = cur}
	nested_ipc, _, nwerr := arrow.write(&jdoc, .File, {}, {schema = &nested_schema})
	testing.expect_value(t, nwerr, nil)
	defer delete(nested_ipc)

	nested_info, nierr := arrow.inspect(nested_ipc)
	testing.expect_value(t, nierr, nil)
	defer arrow.inspect_destroy(&nested_info)
	if len(nested_info.columns) == 1 {
		testing.expect(t, strings.has_prefix(nested_info.columns[0].type_name, "list<list<"))
		testing.expect(t, strings.contains(nested_info.columns[0].type_name, "int64"))
	}

	// Cumulative budget: large enough for metadata parsing alone, too small once inspect clones names/type_name.
	_, cum_err := arrow.inspect(ipc, {budget = {memory = 4800}})
	cum_ex, is_cum_ex := cum_err.(tape.Exceeded)
	testing.expectf(t, is_cum_ex && cum_ex.kind == .Memory, "got %v", cum_err)
}
