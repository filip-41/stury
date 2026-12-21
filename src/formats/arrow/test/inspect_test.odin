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
			testing.expect_value(t, len(info.batches), 2)
			testing.expect_value(t, info.batches[0].num_rows, i64(2))
			testing.expect(t, info.batches[0].body_length > 0)
			testing.expect_value(t, info.batches[0].compression, comp)
			testing.expect_value(t, info.batches[1].num_rows, i64(2))

			testing.expect_value(t, len(info.columns), 6)
			for cc, ci in ([?]struct {
				name, type_name: string,
				nullable:        bool,
				nulls:           i64,
				children:        int,
			}{
				{"id", "int64", false, 0, 0},
				{"name", "utf8", true, 1, 0},
				{"score", "float64", true, 1, 0},
				{"ok", "bool", true, 1, 0},
				{"tags", "list<utf8>", true, 1, 1},
				{"meta", "struct<x: int64, y: utf8>", true, 1, 2},
			}) {
				testing.expect_value(t, info.columns[ci].name, cc.name)
				testing.expect_value(t, info.columns[ci].type_name, cc.type_name)
				testing.expect_value(t, info.columns[ci].nullable, cc.nullable)
				testing.expect_value(t, info.columns[ci].null_count, cc.nulls)
				testing.expect_value(t, info.columns[ci].child_count, cc.children)
			}
		}
	}
}

@(private = "file")
expect_fault_code :: proc(t: ^testing.T, err: tape.Error, want: string, loc := #caller_location) {
	f, is_f := err.(tape.Fault)
	testing.expectf(t, is_f && f.rules != nil && int(f.detail) < len(f.rules.details) && f.rules.details[f.detail].code == want, "got %v, want %s", err, want, loc = loc)
}

@(private = "file")
write_empty_schema_ipc :: proc(t: ^testing.T, schema: ^arrow.Schema, loc := #caller_location) -> []u8 {
	jdoc, jerr := json.build(transmute([]u8)string(`[]`))
	testing.expect_value(t, jerr, nil, loc = loc)
	defer tape.destroy(&jdoc)
	ipc, _, werr := arrow.write(&jdoc, .File, {}, {schema = schema})
	testing.expect_value(t, werr, nil, loc = loc)
	return ipc
}

@(test)
arrow_inspect_explicit_types_zero_rows_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fields := []arrow.Field{
		{name = "a", kind = .Int, bit_width = 16, is_signed = false, nullable = false},
		{name = "b", kind = .Floating_Point, precision = .Single, nullable = true},
		{name = "c", kind = .Fixed_Size_Bin, bit_width = 8, nullable = true},
	}
	schema := arrow.Schema{fields = fields}
	ipc := write_empty_schema_ipc(t, &schema)
	defer delete(ipc)

	info, ierr := arrow.inspect(ipc)
	testing.expect_value(t, ierr, nil)
	defer arrow.inspect_destroy(&info)

	testing.expect_value(t, info.is_file, true)
	testing.expect_value(t, info.num_rows, i64(0))
	testing.expect_value(t, len(info.batches), 0)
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
	expect_fault_code(t, tf_err, "bad_magic")

	// 2. Memory and step budgets enforced on cloned names, `format_arrow_type`, and column * batch loop.
	long_name := strings.repeat("x", 2048)
	defer delete(long_name)
	nested_children := []arrow.Field{
		{name = long_name, kind = .Int, bit_width = 64, is_signed = true, nullable = true},
	}
	big_fields := []arrow.Field{
		{name = long_name, kind = .Struct, nullable = true, children = nested_children},
	}
	big_schema := arrow.Schema{fields = big_fields}
	ipc := write_empty_schema_ipc(t, &big_schema)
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
	utf8_ipc := write_empty_schema_ipc(t, &utf8_schema)
	defer delete(utf8_ipc)

	_, strict_err := arrow.inspect(utf8_ipc)
	expect_fault_code(t, strict_err, "invalid_utf8")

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
	nested_ipc := write_empty_schema_ipc(t, &nested_schema)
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

	// C7: inspect enforces `.Refuse` on duplicate columns.
	dup_fields := []arrow.Field{
		{name = "x", kind = .Int, bit_width = 64, is_signed = true},
		{name = "x", kind = .Int, bit_width = 64, is_signed = true},
	}
	dup_schema := arrow.Schema{fields = dup_fields}
	dup_ipc := write_empty_schema_ipc(t, &dup_schema)
	defer delete(dup_ipc)
	_, dup_err := arrow.inspect(dup_ipc, {dups = .Refuse})
	expect_fault_code(t, dup_err, "duplicate_column")
	// C9: step budget enforced inside metadata parsing.
	_, mstep_err := arrow.inspect(dup_ipc, {budget = {steps = 2}})
	mstep_ex, is_mstep_ex := mstep_err.(tape.Exceeded)
	testing.expectf(t, is_mstep_ex && mstep_ex.kind == .Steps, "got %v", mstep_err)
}

@(test)
arrow_text_decoded_rejects_oob_and_short_numeric_tokens :: proc(t: ^testing.T) {
	testkit.deadline(t)
	f := arrow.as(.File)
	src := [?]u8{1, 2, 3, 4}
	buf: [64]u8
	// Out-of-bounds offset for BIN_NUM_I32.
	_, ok_oob := f.decode(src[:], tape.Node{lo = 99, n = 4, kind = .Number, spelling = tape.BIN_NUM_I32}, buf[:], nil)
	testing.expect(t, !ok_oob)
	// Truncated byte count for BIN_NUM_I32 (n = 2 < 4).
	_, ok_short := f.decode(src[:], tape.Node{lo = 0, n = 2, kind = .Number, spelling = tape.BIN_NUM_I32}, buf[:], nil)
	testing.expect(t, !ok_short)
	// Valid BIN_NUM_I32 succeeds.
	s, ok_valid := f.decode(src[:], tape.Node{lo = 0, n = 4, kind = .Number, spelling = tape.BIN_NUM_I32}, buf[:], nil)
	testing.expect(t, ok_valid)
	testing.expect_value(t, s, "67305985")
}
