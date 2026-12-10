package parquet_tests

import "base:intrinsics"
import "core:bytes"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/schema/rules"
import "stury:formats/parquet"
import "stury:testkit"

@(private = "file")
roundtrip_json_via_parquet :: proc(
	t: ^testing.T,
	src_json: string,
	expected_json: string,
	opts := parquet.Write_Options{},
	enc := parquet.Encode_Options{},
) -> []u8 {
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expectf(t, jerr == nil, "json.build failed: %v", jerr)
	defer tape.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, opts, enc)
	testing.expectf(t, werr == nil, "parquet.write failed: %v", werr)

	verr := parquet.validate(pq)
	testing.expectf(t, verr == nil, "parquet.validate failed: %v", verr)

	pdoc, berr := parquet.build(pq)
	testing.expectf(t, berr == nil, "parquet.build failed: %v", berr)
	defer tape.destroy(&pdoc)

	out_json, _, jwerr := json.write(&pdoc)
	testing.expectf(t, jwerr == nil, "json.write failed: %v", jwerr)
	defer delete(out_json)

	testing.expect_value(t, string(out_json), expected_json)
	return pq
}

@(private = "file")
has_encoding :: proc(encs: []parquet.Encoding, target: parquet.Encoding) -> bool {
	for e in encs {
		if e == target { return true }
	}
	return false
}

@(test)
parquet_write_nested_structs_and_heterogeneous_nulls :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[
		{"id":1,"user":{"name":"alice","addr":{"city":"Prague","zip":"11000"}}},
		{"id":2,"user":{"name":"bob","addr":null}},
		{"id":3,"user":null},
		{"id":4,"user":{"name":null,"addr":{"city":"Oslo","extra":true}}}
	]`
	expected := `[{"id":1,"user":{"name":"alice","addr":{"city":"Prague","zip":"11000","extra":null}}},{"id":2,"user":{"name":"bob","addr":null}},{"id":3,"user":null},{"id":4,"user":{"name":null,"addr":{"city":"Oslo","zip":null,"extra":true}}}]`

	for codec in ([?]parquet.Compression_Codec{.Uncompressed, .Snappy, .Gzip, .Lz4_Raw, .Zstd}) {
		pq := roundtrip_json_via_parquet(t, src, expected, {}, {row_group_rows = 2, codec = codec, use_dictionary = true})
		defer delete(pq)

		info, ierr := parquet.inspect(pq)
		testing.expect_value(t, ierr, nil)
		defer parquet.inspect_destroy(&info)

		testing.expect_value(t, info.num_rows, i64(4))
		testing.expect_value(t, info.num_row_groups, 2)
		testing.expect_value(t, len(info.columns), 5)
		testing.expect_value(t, info.columns[0].path, "id")
		testing.expect_value(t, info.columns[1].path, "user.name")
		testing.expect_value(t, info.columns[2].path, "user.addr.city")
		testing.expect_value(t, info.columns[3].path, "user.addr.zip")
		testing.expect_value(t, info.columns[4].path, "user.addr.extra")
		testing.expect(t, !info.columns[0].nullable && !info.columns[0].repeated)
		testing.expect(t, info.columns[1].nullable && !info.columns[1].repeated)
		testing.expect(t, info.columns[2].nullable && info.columns[2].max_def == 2) // user (opt) -> addr (opt) -> city (req)
		testing.expect(t, info.columns[3].nullable && info.columns[3].max_def == 3) // user (opt) -> addr (opt) -> zip (opt)
	}

	// Verify `sort_keys = true` sorts nested struct fields recursively.
	expected_sorted := `[{"id":1,"user":{"addr":{"city":"Prague","extra":null,"zip":"11000"},"name":"alice"}},{"id":2,"user":{"addr":null,"name":"bob"}},{"id":3,"user":null},{"id":4,"user":{"addr":{"city":"Oslo","extra":true,"zip":null},"name":null}}]`
	pq_sorted := roundtrip_json_via_parquet(t, src, expected_sorted, {sort_keys = true})
	delete(pq_sorted)
}

@(test)
parquet_write_nested_lists_empty_nulls_and_lists_of_lists :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[
		{"id":1,"nums":[10,20,30],"tags":["a","b","a"],"matrix":[[1,2],[],null,[3,null]]},
		{"id":2,"nums":[],"tags":null,"matrix":[]},
		{"id":3,"nums":null,"tags":[],"matrix":null},
		{"id":4,"nums":[1,null,3],"tags":[null,"a"],"matrix":[[null],[4,5,6]]}
	]`
	expected := `[{"id":1,"nums":[10,20,30],"tags":["a","b","a"],"matrix":[[1,2],[],null,[3,null]]},{"id":2,"nums":[],"tags":null,"matrix":[]},{"id":3,"nums":null,"tags":[],"matrix":null},{"id":4,"nums":[1,null,3],"tags":[null,"a"],"matrix":[[null],[4,5,6]]}]`

	for use_dict in ([?]bool{false, true}) {
		for use_delta in ([?]bool{false, true}) {
			pq := roundtrip_json_via_parquet(
				t,
				src,
				expected,
				{},
				{row_group_rows = 2, codec = .Lz4_Raw, use_dictionary = use_dict, use_delta = use_delta},
			)
			defer delete(pq)

			info, ierr := parquet.inspect(pq)
			testing.expect_value(t, ierr, nil)
			defer parquet.inspect_destroy(&info)

			testing.expect_value(t, len(info.columns), 4)
			testing.expect_value(t, info.columns[1].path, "nums.list.element")
			testing.expect(t, info.columns[1].repeated && info.columns[1].max_rep == 1 && info.columns[1].max_def == 3)
			testing.expect_value(t, info.columns[2].path, "tags.list.element")
			testing.expect(t, info.columns[2].repeated && info.columns[2].max_rep == 1 && info.columns[2].max_def == 3)
			testing.expect_value(t, info.columns[3].path, "matrix.list.element.list.element")
			testing.expect(t, info.columns[3].repeated && info.columns[3].max_rep == 2 && info.columns[3].max_def == 5)
		}
	}

	// Edge cases: all-empty list column & all-null-elements list column.
	edge_src := `[{"empty_list":[],"null_elems":[null,null]},{"empty_list":null,"null_elems":[]}]`
	pq_edge := roundtrip_json_via_parquet(t, edge_src, edge_src)
	delete(pq_edge)
}

@(test)
parquet_write_lists_of_structs_and_structs_of_lists_deep :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[
		{"order_id":101,"customer":{"name":"Ada","emails":["ada@ex.com","ada@work.com"]},"items":[{"sku":"A1","qty":2,"tags":["fast","vip"]},{"sku":"B2","qty":1,"tags":[]}]},
		{"order_id":102,"customer":{"name":"Linus","emails":[]},"items":[]},
		{"order_id":103,"customer":null,"items":[null,{"sku":"C3","qty":null,"tags":["fast",null]}]},
		{"order_id":104,"customer":{"name":"Grace","emails":null},"items":null}
	]`
	expected := `[{"order_id":101,"customer":{"name":"Ada","emails":["ada@ex.com","ada@work.com"]},"items":[{"sku":"A1","qty":2,"tags":["fast","vip"]},{"sku":"B2","qty":1,"tags":[]}]},{"order_id":102,"customer":{"name":"Linus","emails":[]},"items":[]},{"order_id":103,"customer":null,"items":[null,{"sku":"C3","qty":null,"tags":["fast",null]}]},{"order_id":104,"customer":{"name":"Grace","emails":null},"items":null}]`

	pq := roundtrip_json_via_parquet(t, src, expected, {}, {row_group_rows = 2, codec = .Gzip, use_dictionary = true, use_delta = true})
	defer delete(pq)

	// Verify `write_to` produces identical bytes to `write`.
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 256)
	defer bytes.buffer_destroy(&buf)
	_, wterr := parquet.write_to(bytes.buffer_to_stream(&buf), &jdoc, .Parquet, {}, {row_group_rows = 2, codec = .Gzip, use_dictionary = true, use_delta = true})
	testing.expect_value(t, wterr, nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&buf)), string(pq))

	// Verify parallel nested RowGroup writing matches serial bytes bit-for-bit!
	starts := 0
	par_runner := testkit.counting_runner(2, &starts)
	pq_par, _, perr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 2, codec = .Gzip, use_dictionary = true, use_delta = true, runner = &par_runner})
	testing.expect_value(t, perr, nil)
	defer delete(pq_par)
	testing.expect(t, starts > 0)
	testing.expect_value(t, string(pq_par), string(pq))
}

@(test)
parquet_write_map_columns_string_and_int_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. String-keyed MAP<STRING, INT64> and nested MAP<STRING, LIST<STRING>> via explicit schema.
	schema_str_map := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 3, has_children = true},
		{name = "id", has_type = true, phys_type = .Int64, repetition = .Required, converted = .None},
		// scores: OPTIONAL MAP -> key_value (REPEATED) -> key (REQ STRING), value (OPT INT64)
		{name = "scores", repetition = .Optional, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true},
		{name = "key_value", repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true},
		{name = "key", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
		{name = "value", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None},
		// labels: OPTIONAL MAP -> key_value (REPEATED) -> key (REQ STRING), value (OPT LIST -> list -> element STRING)
		{name = "labels", repetition = .Optional, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true},
		{name = "key_value", repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true},
		{name = "key", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
		{name = "value", repetition = .Optional, converted = .List, logical = {kind = .List}, num_children = 1, has_children = true},
		{name = "list", repetition = .Repeated, converted = .None, num_children = 1, has_children = true},
		{name = "element", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
	}
	src_str_map := `[{"id":1,"scores":{"math":95,"art":null},"labels":{"env":["prod","eu"],"empty":[]}},{"id":2,"scores":{},"labels":null},{"id":3,"scores":null,"labels":{"only":null}}]`
	pq1 := roundtrip_json_via_parquet(t, src_str_map, src_str_map, {}, {row_group_rows = 2, codec = .Lz4_Raw, use_dictionary = true, schema = schema_str_map})
	defer delete(pq1)

	info1, ierr1 := parquet.inspect(pq1)
	testing.expect_value(t, ierr1, nil)
	defer parquet.inspect_destroy(&info1)
	testing.expect_value(t, len(info1.columns), 5)
	testing.expect_value(t, info1.columns[1].path, "scores.key_value.key")
	testing.expect_value(t, info1.columns[2].path, "scores.key_value.value")
	testing.expect_value(t, info1.columns[3].path, "labels.key_value.key")
	testing.expect_value(t, info1.columns[4].path, "labels.key_value.value.list.element")
	testing.expect(t, info1.columns[4].repeated && info1.columns[4].max_rep == 2)

	// 2. Non-string-keyed MAP<INT32, STRING> represented as `[{"key": k, "value": v}]`.
	schema_int_map := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
		{name = "id", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		{name = "lut", repetition = .Optional, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true},
		{name = "key_value", repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true},
		{name = "key", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
		{name = "value", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
	}
	src_int_map := `[{"id":1,"lut":[{"key":10,"value":"ten"},{"key":20,"value":null}]},{"id":2,"lut":[]},{"id":3,"lut":null}]`
	pq2 := roundtrip_json_via_parquet(t, src_int_map, src_int_map, {}, {schema = schema_int_map})
	delete(pq2)
}

@(test)
parquet_write_dictionary_all_types_and_plain_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build 100 rows:
	// - `cat` (string, 3 unique) -> RLE_DICTIONARY
	// - `code` (i64, 4 unique) -> RLE_DICTIONARY
	// - `rate` (f64, 3 unique) -> RLE_DICTIONARY
	// - `uniq_str` (string, 100 unique) -> falls back cleanly to PLAIN
	// - `uniq_id` (i64, 100 unique) -> falls back cleanly to PLAIN (when use_delta = false)
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	cats := [3]string{"red", "green", "blue"}
	codes := [4]string{"100", "200", "300", "400"}
	rates := [3]string{"0.25", "0.5", "1.75"}

	strings.write_byte(&sb, '[')
	for i in 0 ..< 100 {
		if i > 0 { strings.write_byte(&sb, ',') }
		strings.write_string(&sb, `{"cat":"`)
		strings.write_string(&sb, cats[i % 3])
		strings.write_string(&sb, `","code":`)
		strings.write_string(&sb, codes[i % 4])
		strings.write_string(&sb, `,"rate":`)
		strings.write_string(&sb, rates[i % 3])
		strings.write_string(&sb, `,"uniq_str":"row_`)
		append_test_int(&sb, i)
		strings.write_string(&sb, `","uniq_id":`)
		append_test_int(&sb, i + 1000)
		strings.write_byte(&sb, '}')
	}
	strings.write_byte(&sb, ']')

	src := strings.to_string(sb)
	pq := roundtrip_json_via_parquet(t, src, src, {}, {use_dictionary = true})
	defer delete(pq)

	info, ierr := parquet.inspect(pq)
	testing.expect_value(t, ierr, nil)
	defer parquet.inspect_destroy(&info)

	testing.expect_value(t, len(info.columns), 5)
	testing.expect_value(t, len(info.row_groups), 1)
	rg0 := info.row_groups[0]

	// Low-cardinality string, int64, double columns MUST use RLE_DICTIONARY.
	testing.expect(t, rg0.columns[0].has_dictionary_page && has_encoding(info.columns[0].encodings, .Rle_Dictionary))
	testing.expect(t, rg0.columns[1].has_dictionary_page && has_encoding(info.columns[1].encodings, .Rle_Dictionary))
	testing.expect(t, rg0.columns[2].has_dictionary_page && has_encoding(info.columns[2].encodings, .Rle_Dictionary))

	// High-cardinality unique string and int64 columns MUST fall back cleanly to PLAIN!
	testing.expect(t, !rg0.columns[3].has_dictionary_page && has_encoding(info.columns[3].encodings, .Plain))
	testing.expect(t, !rg0.columns[4].has_dictionary_page && has_encoding(info.columns[4].encodings, .Plain))

	// Check min/max stats from dictionary & plain columns.
	testing.expect(t, info.columns[0].has_min && info.columns[0].min_value == "blue")
	testing.expect(t, info.columns[0].has_max && info.columns[0].max_value == "red")
	testing.expect(t, info.columns[1].has_min && info.columns[1].min_value == "100")
	testing.expect(t, info.columns[1].has_max && info.columns[1].max_value == "400")
	testing.expect(t, info.columns[2].has_min && info.columns[2].min_value == "0.25")
	testing.expect(t, info.columns[2].has_max && info.columns[2].max_value == "1.75")
	testing.expect(t, info.columns[4].has_min && info.columns[4].min_value == "1000")
	testing.expect(t, info.columns[4].has_max && info.columns[4].max_value == "1099")
}

@(test)
parquet_write_delta_binary_packed_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Test >128 rows (multiple blocks + partial miniblocks), monotonic ints, negative deltas,
	// optional ints with nulls, and INT32 via explicit schema.
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 300 {
		if i > 0 { strings.write_byte(&sb, ',') }
		strings.write_string(&sb, `{"seq":`)
		append_test_int(&sb, 1_700_000_000 + i * 7)
		strings.write_string(&sb, `,"osc":`)
		if i % 11 == 0 {
			strings.write_string(&sb, "null")
		} else {
			v := (i * 13) if (i % 2 == 0) else -(i * 5)
			append_test_int(&sb, v)
		}
		strings.write_string(&sb, `,"i32":`)
		append_test_int(&sb, i - 150)
		strings.write_byte(&sb, '}')
	}
	strings.write_byte(&sb, ']')
	src := strings.to_string(sb)

	// 1. Inferred INT64 with DELTA_BINARY_PACKED.
	pq := roundtrip_json_via_parquet(t, src, src, {}, {use_delta = true, codec = .Uncompressed})
	defer delete(pq)

	info, ierr := parquet.inspect(pq)
	testing.expect_value(t, ierr, nil)
	defer parquet.inspect_destroy(&info)
	testing.expect(t, has_encoding(info.columns[0].encodings, .Delta_Binary_Packed))
	testing.expect(t, has_encoding(info.columns[1].encodings, .Delta_Binary_Packed))
	testing.expect(t, has_encoding(info.columns[2].encodings, .Delta_Binary_Packed))
	testing.expect(t, info.columns[0].has_min && info.columns[0].min_value == "1700000000")
	testing.expect(t, info.columns[0].has_max && info.columns[0].max_value == "1700002093")
	testing.expect(t, info.columns[1].has_null_count && info.columns[1].null_count == 28)

	// 2. Explicit INT32 + INT64 + FLOAT with DELTA_BINARY_PACKED.
	schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 3, has_children = true},
		{name = "seq", has_type = true, phys_type = .Int64, repetition = .Required, converted = .None},
		{name = "osc", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None},
		{name = "i32", has_type = true, phys_type = .Int32, repetition = .Required, converted = .None},
	}
	pq32 := roundtrip_json_via_parquet(t, src, src, {}, {use_delta = true, codec = .Gzip, schema = schema})
	defer delete(pq32)
	info32, ierr32 := parquet.inspect(pq32)
	testing.expect_value(t, ierr32, nil)
	defer parquet.inspect_destroy(&info32)
	testing.expect(t, has_encoding(info32.columns[2].encodings, .Delta_Binary_Packed))
	testing.expect_value(t, info32.columns[2].phys_type, parquet.Physical_Type.Int32)
	testing.expect_value(t, info32.columns[2].min_value, "-150")
	testing.expect_value(t, info32.columns[2].max_value, "149")

	// 3. Extreme 64-bit signed delta values (min(i64) <-> max(i64), testing >56-bit bit-width packing!).
	extreme := `[{"x":-9223372036854775808},{"x":9223372036854775807},{"x":-9223372036854775808},{"x":0},{"x":42}]`
	pq_ext := roundtrip_json_via_parquet(t, extreme, extreme, {}, {use_delta = true})
	delete(pq_ext)
}

@(test)
parquet_write_nested_marshal_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Typed `marshal` / `unmarshal` with nested structs & slices!
	Item :: struct {
		sku: string `parquet:"sku"`,
		qty: i64    `parquet:"qty"`,
	}
	Order :: struct {
		id:    i64    `parquet:"id"`,
		tags:  []string `parquet:"tags"`,
		items: []Item `parquet:"items"`,
	}
	orders := []Order{
		{id = 1, tags = {"fast", "vip"}, items = {{sku = "A", qty = 2}, {sku = "B", qty = 5}}},
		{id = 2, tags = {}, items = {}},
	}
	pq, merr := parquet.marshal(&orders, .Parquet, {}, {codec = .Lz4_Raw, use_dictionary = true})
	testing.expect_value(t, merr, nil)
	defer delete(pq)

	got: []Order
	uerr := parquet.unmarshal(pq, &got)
	testing.expect_value(t, uerr, nil)
	defer {
		for o in got {
			for tg in o.tags { delete(tg) }
			delete(o.tags)
			for it in o.items { delete(it.sku) }
			delete(o.items)
		}
		delete(got)
	}
	testing.expect_value(t, len(got), 2)
	testing.expect_value(t, got[0].id, i64(1))
	testing.expect_value(t, len(got[0].tags), 2)
	testing.expect_value(t, got[0].tags[1], "vip")
	testing.expect_value(t, len(got[0].items), 2)
	testing.expect_value(t, got[0].items[1].sku, "B")
	testing.expect_value(t, got[0].items[1].qty, i64(5))
	testing.expect_value(t, len(got[1].tags), 0)
	testing.expect_value(t, len(got[1].items), 0)

	// 2. Heterogeneous incompatible nested types must be refused cleanly with zero leaks.
	bad_cases := [?]string{
		`[{"a":[1,"two"]}]`,
		`[{"a":{"x":1}},{"a":2}]`,
		`[{"a":[1]},{"a":{"x":1}}]`,
	}
	for bc in bad_cases {
		jdoc, jerr := json.build(transmute([]u8)bc)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		_, _, werr := parquet.write(&jdoc)
		testing.expectf(t, werr != nil, "expected error for %s", bc)
	}

	// 3. Invalid explicit schema returns Bad_Option{"schema"}.
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a":1}]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	bad_schema := []parquet.Schema_Element{
		{name = "schema", num_children = 1, has_children = true},
		{name = "a", has_type = true, phys_type = .Int96, repetition = .Required},
	}
	_, _, serr := parquet.write(&jdoc, .Parquet, {}, {schema = bad_schema})
	bo, is_bo := serr.(tape.Bad_Option)
	testing.expect(t, is_bo && bo.option == "schema")

	// 4. Schema generated by `from_rules_description` works directly with `Encode_Options.schema`!
	orig_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
		{name = "k", has_type = true, phys_type = .Int64, repetition = .Required, converted = .Int_64, logical = {kind = .Integer, bit_width = 64, is_signed = true}},
		{name = "tags", repetition = .Optional, converted = .List, logical = {kind = .List}, num_children = 1, has_children = true},
		{name = "list", repetition = .Repeated, converted = .None, num_children = 1, has_children = true},
		{name = "element", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
	}
	desc, derr := parquet.to_rules_description(orig_schema)
	testing.expect_value(t, derr, nil)
	defer rules.description_destroy(&desc)
	rt_schema, rerr := parquet.from_rules_description(&desc)
	testing.expect_value(t, rerr, parquet.Schema_Map_Error.None)
	defer parquet.destroy_schema_elements(rt_schema)

	rsrc := `[{"k":1,"tags":["x","y"]},{"k":2,"tags":[]}]`
	pq_rules := roundtrip_json_via_parquet(t, rsrc, rsrc, {}, {schema = rt_schema})
	delete(pq_rules)
}

@(test)
parquet_inspect_footer_only_and_kv_metadata :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[
		{"id":10,"label":"alpha","flag":true},
		{"id":20,"label":null,"flag":false},
		{"id":30,"label":"zeta","flag":true},
		{"id":40,"label":"beta","flag":null}
	]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 2, codec = .Gzip, use_dictionary = true})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	// 1. Corrupt every byte between byte 4 and the footer to prove `inspect` NEVER reads data pages!
	flen := int(u32(intrinsics.unaligned_load((^u32le)(&pq[len(pq) - 8]))))
	footer_start := len(pq) - 8 - flen
	corrupted := make([]u8, len(pq))
	defer delete(corrupted)
	copy(corrupted, pq)
	for i in 4 ..< footer_start {
		corrupted[i] = 0xFF
	}

	// `validate` MUST fail on corrupted data pages, whereas `inspect` MUST succeed instantaneously!
	testing.expect(t, parquet.validate(corrupted) != nil)

	info, ierr := parquet.inspect(corrupted)
	testing.expect_value(t, ierr, nil)
	defer parquet.inspect_destroy(&info)

	testing.expect_value(t, info.format_version, i32(2))
	testing.expect_value(t, info.created_by, "stury")
	testing.expect_value(t, info.num_rows, i64(4))
	testing.expect_value(t, info.num_row_groups, 2)
	testing.expect(t, info.total_compressed_bytes > 0)
	testing.expect(t, info.total_uncompressed_bytes > 0)
	testing.expect_value(t, len(info.columns), 3)
	testing.expect_value(t, info.columns[0].path, "id")
	testing.expect_value(t, info.columns[0].min_value, "10")
	testing.expect_value(t, info.columns[0].max_value, "40")
	testing.expect_value(t, info.columns[0].null_count, i64(0))
	testing.expect_value(t, info.columns[1].path, "label")
	testing.expect_value(t, info.columns[1].logical_type, "STRING")
	testing.expect_value(t, info.columns[1].min_value, "alpha")
	testing.expect_value(t, info.columns[1].max_value, "zeta")
	testing.expect_value(t, info.columns[1].null_count, i64(1))
	testing.expect_value(t, info.columns[1].codec, parquet.Compression_Codec.Gzip)
	testing.expect_value(t, info.columns[2].path, "flag")
	testing.expect_value(t, info.columns[2].min_value, "false")
	testing.expect_value(t, info.columns[2].max_value, "true")
	testing.expect_value(t, info.columns[2].null_count, i64(1))
	testing.expect_value(t, len(info.row_groups), 2)
	testing.expect_value(t, info.row_groups[0].num_rows, i64(2))
	testing.expect_value(t, info.row_groups[1].num_rows, i64(2))
	testing.expect_value(t, info.row_groups[0].columns[0].max_value, "20")
	testing.expect_value(t, info.row_groups[1].columns[0].min_value, "30")

	// 2. Verify `key_value_metadata` decoding on a Parquet file with footer KV pairs.
	kv_pq := make_parquet_with_kv_metadata()
	defer delete(kv_pq)
	kv_info, kverr := parquet.inspect(kv_pq)
	testing.expect_value(t, kverr, nil)
	defer parquet.inspect_destroy(&kv_info)
	testing.expect_value(t, len(kv_info.key_value_metadata), 2)
	testing.expect_value(t, kv_info.key_value_metadata[0].key, "ARROW:schema")
	testing.expect_value(t, kv_info.key_value_metadata[0].value, "dummy_b64")
	testing.expect_value(t, kv_info.key_value_metadata[1].key, "author")
	testing.expect_value(t, kv_info.key_value_metadata[1].value, "stury")

	// 3. Invalid input returns fault cleanly.
	_, bad_err := parquet.inspect(transmute([]u8)string("NOT_PARQUET"))
	testing.expect(t, bad_err != nil)
}

@(private = "file")
kv_uvarint :: proc(buf: ^[dynamic]u8, v: u64) {
	u := v
	for {
		b := u8(u & 0x7F)
		u >>= 7
		if u != 0 {
			append(buf, b | 0x80)
		} else {
			append(buf, b)
			return
		}
	}
}

@(private = "file")
kv_fh :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, ft: u8) {
	d := fid - last^
	if d > 0 && d <= 15 {
		append(buf, (u8(d) << 4) | (ft & 0x0F))
	} else {
		append(buf, ft & 0x0F)
		kv_uvarint(buf, u64(u32(i32(fid) << 1) ~ u32(i32(fid) >> 31)))
	}
	last^ = fid
}

@(private = "file")
kv_i32 :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: i32) {
	kv_fh(buf, last, fid, 5)
	kv_uvarint(buf, u64(u32(v << 1) ~ u32(v >> 31)))
}

@(private = "file")
kv_i64 :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: i64) {
	kv_fh(buf, last, fid, 6)
	kv_uvarint(buf, u64(v << 1) ~ u64(v >> 63))
}

@(private = "file")
kv_fstr :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, s: string) {
	kv_fh(buf, last, fid, 8)
	kv_uvarint(buf, u64(len(s)))
	append(buf, ..transmute([]u8)s)
}

@(private = "file")
make_parquet_with_kv_metadata :: proc() -> []u8 {
	file := make([dynamic]u8)
	append(&file, 'P', 'A', 'R', '1')

	fmd := make([dynamic]u8)
	defer delete(fmd)
	last := i16(0)
	kv_i32(&fmd, &last, 1, 2) // version = 2
	// 2: schema [root, leaf]
	kv_fh(&fmd, &last, 2, 9)
	append(&fmd, (2 << 4) | 12)
	rl := i16(0)
	kv_fstr(&fmd, &rl, 4, "schema")
	kv_i32(&fmd, &rl, 5, 1)
	append(&fmd, 0)
	ll := i16(0)
	kv_i32(&fmd, &ll, 1, 2) // INT64
	kv_i32(&fmd, &ll, 3, 0) // REQUIRED
	kv_fstr(&fmd, &ll, 4, "x")
	append(&fmd, 0)
	// 3: num_rows = 0
	kv_i64(&fmd, &last, 3, 0)
	// 4: row_groups = []
	kv_fh(&fmd, &last, 4, 9)
	append(&fmd, 12)
	// 5: key_value_metadata
	kv_fh(&fmd, &last, 5, 9)
	append(&fmd, (2 << 4) | 12)
	k1 := i16(0)
	kv_fstr(&fmd, &k1, 1, "ARROW:schema")
	kv_fstr(&fmd, &k1, 2, "dummy_b64")
	append(&fmd, 0)
	k2 := i16(0)
	kv_fstr(&fmd, &k2, 1, "author")
	kv_fstr(&fmd, &k2, 2, "stury")
	append(&fmd, 0)
	// 6: created_by
	kv_fstr(&fmd, &last, 6, "stury-test")
	append(&fmd, 0)

	append(&file, ..fmd[:])
	flen: [4]u8
	intrinsics.unaligned_store((^u32le)(&flen[0]), u32le(u32(len(fmd))))
	append(&file, ..flen[:])
	append(&file, 'P', 'A', 'R', '1')
	return file[:]
}

@(private = "file")
append_test_int :: proc(sb: ^strings.Builder, v: int) {
	if v < 0 {
		strings.write_byte(sb, '-')
		append_test_int(sb, -v)
		return
	}
	digits: [20]u8
	k := len(digits)
	x := v
	for {
		k -= 1
		digits[k] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	strings.write_bytes(sb, digits[k:])
}

@(private = "file")
kv_fbytes :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, b: []u8) {
	kv_fh(buf, last, fid, 8)
	kv_uvarint(buf, u64(len(b)))
	append(buf, ..b)
}

@(private = "file")
wrap_thrift_footer :: proc(fmd: []u8) -> []u8 {
	file := make([dynamic]u8, 0, len(fmd) + 12)
	append(&file, 'P', 'A', 'R', '1')
	append(&file, ..fmd)
	flen: [4]u8
	intrinsics.unaligned_store((^u32le)(&flen[0]), u32le(u32(len(fmd))))
	append(&file, ..flen[:])
	append(&file, 'P', 'A', 'R', '1')
	return file[:]
}

@(test)
parquet_write_nested_schema_and_bounds_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty nested structs (`{}` and `[{}]`) must be rejected during schema inference.
	for empty_src in ([?]string{
		`[{"id":1,"meta":{}},{"id":2,"meta":null}]`,
		`[{"items":[{},{}]}]`,
	}) {
		jdoc, jerr := json.build(transmute([]u8)empty_src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		_, _, werr := parquet.write(&jdoc)
		testing.expectf(t, werr != nil, "expected refusal for %s", empty_src)
	}

	// 2. `validate_write_schema` rejects 0-child structs, duplicate sibling names, non-root `.None`, and optional MAP keys.
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a":1}]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	bad_schemas := [?][]parquet.Schema_Element{
		// Empty nested struct
		{
			{name = "schema", repetition = .None, num_children = 1, has_children = true},
			{name = "meta", repetition = .Optional, num_children = 0, has_children = true},
		},
		// Duplicate sibling field name
		{
			{name = "schema", repetition = .None, num_children = 2, has_children = true},
			{name = "a", has_type = true, phys_type = .Int64, repetition = .Required},
			{name = "a", has_type = true, phys_type = .Int64, repetition = .Required},
		},
		// Non-root repetition == .None
		{
			{name = "schema", repetition = .None, num_children = 1, has_children = true},
			{name = "a", has_type = true, phys_type = .Int64, repetition = .None},
		},
		// Optional MAP key
		{
			{name = "schema", repetition = .None, num_children = 1, has_children = true},
			{name = "m", repetition = .Optional, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true},
			{name = "key_value", repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true},
			{name = "key", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
			{name = "value", has_type = true, phys_type = .Int64, repetition = .Optional},
		},
	}
	for bs in bad_schemas {
		_, _, serr := parquet.write(&jdoc, .Parquet, {}, {schema = bs})
		bo, is_bo := serr.(tape.Bad_Option)
		testing.expectf(t, is_bo && bo.option == "schema", "got %v", serr)
	}

	// 3. Negative `enc.row_group_rows` returns `Bad_Option{"row_group_rows"}`.
	_, _, rg_err := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = -1})
	rg_bo, is_rg_bo := rg_err.(tape.Bad_Option)
	testing.expectf(t, is_rg_bo && rg_bo.option == "row_group_rows", "got %v", rg_err)

	// 4. Deep nesting (> 128 levels) succeeds via iterative stacks (no hardcoded 128 ceiling).
	deep_sb: strings.Builder
	strings.builder_init(&deep_sb)
	defer strings.builder_destroy(&deep_sb)
	DEPTH :: 140
	strings.write_string(&deep_sb, `[`)
	for _ in 0 ..< DEPTH {
		strings.write_string(&deep_sb, `{"a":`)
	}
	strings.write_string(&deep_sb, `7`)
	for _ in 0 ..< DEPTH {
		strings.write_byte(&deep_sb, '}')
	}
	strings.write_byte(&deep_sb, ']')
	deep_src := strings.to_string(deep_sb)
	pq_deep := roundtrip_json_via_parquet(t, deep_src, deep_src)
	delete(pq_deep)

	// 5. Wide nested struct (> 20 fields) with `sort_keys = true` round-trips cleanly.
	wide_sb: strings.Builder
	strings.builder_init(&wide_sb)
	defer strings.builder_destroy(&wide_sb)
	strings.write_string(&wide_sb, `[{"nest":{`)
	for i := 23; i >= 0; i -= 1 {
		if i < 23 { strings.write_byte(&wide_sb, ',') }
		strings.write_string(&wide_sb, `"k`)
		if i < 10 { strings.write_byte(&wide_sb, '0') }
		append_test_int(&wide_sb, i)
		strings.write_string(&wide_sb, `":`)
		append_test_int(&wide_sb, i)
	}
	strings.write_string(&wide_sb, `}}]`)
	wide_doc, wjerr := json.build(transmute([]u8)strings.to_string(wide_sb))
	testing.expect_value(t, wjerr, nil)
	defer tape.destroy(&wide_doc)
	pq_wide, _, wwerr := parquet.write(&wide_doc, .Parquet, {sort_keys = true})
	testing.expect_value(t, wwerr, nil)
	defer delete(pq_wide)
	wide_info, wierr := parquet.inspect(pq_wide)
	testing.expect_value(t, wierr, nil)
	defer parquet.inspect_destroy(&wide_info)
	testing.expect_value(t, len(wide_info.columns), 24)
	testing.expect_value(t, wide_info.columns[0].path, "nest.k00")
	testing.expect_value(t, wide_info.columns[23].path, "nest.k23")

	// 6. `.Uint` tokens accepted for signed `INT32`/`INT64` and 8-/16-bit logical bounds enforced.
	Uint_Row :: struct {
		a: u16 `parquet:"a"`,
		b: u64 `parquet:"b"`,
	}
	urows := []Uint_Row{{a = 42, b = 99}}
	signed_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, num_children = 2, has_children = true},
		{name = "a", has_type = true, phys_type = .Int32, repetition = .Required, logical = {kind = .Integer, bit_width = 8, is_signed = true}},
		{name = "b", has_type = true, phys_type = .Int64, repetition = .Required, logical = {kind = .Integer, bit_width = 64, is_signed = true}},
	}
	pq_u, uerr := parquet.marshal(&urows, .Parquet, {}, {schema = signed_schema})
	testing.expect_value(t, uerr, nil)
	delete(pq_u)

	// Value 200 exceeds `INT_8` max (127) and must be refused.
	urows_oob := []Uint_Row{{a = 200, b = 1}}
	_, oob_err := parquet.marshal(&urows_oob, .Parquet, {}, {schema = signed_schema})
	testing.expect(t, oob_err != nil)

	// 7. `DECIMAL` `BYTE_ARRAY` & `FIXED_LEN_BYTE_ARRAY` omit inverted unsigned min/max statistics.
	// CBOR: [{"d":h'ffff',"f":h'ffff'}, {"d":h'0001',"f":h'0001'}, {"d":h'ffff',"f":h'ffff'}]
	dec_cbor := testkit.hex("83 a2 61 64 42 ffff 61 66 42 ffff a2 61 64 42 0001 61 66 42 0001 a2 61 64 42 ffff 61 66 42 ffff")
	ddoc, dcerr := cbor.build(dec_cbor)
	testing.expect_value(t, dcerr, nil)
	defer tape.destroy(&ddoc)
	dec_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
		{name = "d", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .None, logical = {kind = .Decimal, precision = 4, scale = 2}},
		{name = "f", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 2, repetition = .Required, converted = .None, logical = {kind = .Decimal, precision = 4, scale = 2}},
	}
	for use_dict in ([?]bool{false, true}) {
		pq_dec, _, derr := parquet.write(&ddoc, .Parquet, {}, {use_dictionary = use_dict, schema = dec_schema})
		testing.expect_value(t, derr, nil)
		defer delete(pq_dec)
		dinfo, dierr := parquet.inspect(pq_dec)
		testing.expect_value(t, dierr, nil)
		defer parquet.inspect_destroy(&dinfo)
		testing.expect(t, !dinfo.columns[0].has_min && !dinfo.columns[0].has_max)
		testing.expect(t, !dinfo.columns[1].has_min && !dinfo.columns[1].has_max)
	}
}

@(test)
parquet_inspect_security_and_stats_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `±Inf` double statistics format as `"-Infinity"` and `"Infinity"` (never `""`).
	// CBOR: [{"v": -Infinity}, {"v": 1.5}, {"v": +Infinity}]
	inf_cbor := testkit.hex("83 a1 61 76 fb fff0000000000000 a1 61 76 fb 3ff8000000000000 a1 61 76 fb 7ff0000000000000")
	idoc, icerr := cbor.build(inf_cbor)
	testing.expect_value(t, icerr, nil)
	defer tape.destroy(&idoc)
	pq_inf, _, iwerr := parquet.write(&idoc)
	testing.expect_value(t, iwerr, nil)
	defer delete(pq_inf)
	inf_info, iierr := parquet.inspect(pq_inf)
	testing.expect_value(t, iierr, nil)
	defer parquet.inspect_destroy(&inf_info)
	testing.expect(t, inf_info.columns[0].has_min && inf_info.columns[0].min_value == "-Infinity")
	testing.expect(t, inf_info.columns[0].has_max && inf_info.columns[0].max_value == "Infinity")

	// 2. `opts.budget.memory` and `opts.budget.steps` enforced in `inspect`.
	_, mem_err := parquet.inspect(pq_inf, {budget = {memory = 16}})
	mem_ex, is_mem_ex := mem_err.(tape.Exceeded)
	testing.expectf(t, is_mem_ex && mem_ex.kind == .Memory, "got %v", mem_err)

	_, step_err := parquet.inspect(pq_inf, {budget = {steps = 1}})
	step_ex, is_step_ex := step_err.(tape.Exceeded)
	testing.expectf(t, is_step_ex && step_ex.kind == .Steps, "got %v", step_err)

	// 3. `KeyValue` missing required field 1 (`key`) is rejected.
	{
		fmd := make([dynamic]u8)
		defer delete(fmd)
		last := i16(0)
		kv_i32(&fmd, &last, 1, 2)
		kv_fh(&fmd, &last, 2, 9)
		append(&fmd, (2 << 4) | 12)
		rl := i16(0); kv_fstr(&fmd, &rl, 4, "schema"); kv_i32(&fmd, &rl, 5, 1); append(&fmd, 0)
		ll := i16(0); kv_i32(&fmd, &ll, 1, 2); kv_i32(&fmd, &ll, 3, 0); kv_fstr(&fmd, &ll, 4, "x"); append(&fmd, 0)
		kv_i64(&fmd, &last, 3, 0)
		kv_fh(&fmd, &last, 4, 9); append(&fmd, 12)
		kv_fh(&fmd, &last, 5, 9); append(&fmd, (1 << 4) | 12)
		k1 := i16(0); kv_fstr(&fmd, &k1, 2, "val_without_key"); append(&fmd, 0)
		append(&fmd, 0)
		bad_kv := wrap_thrift_footer(fmd[:])
		defer delete(bad_kv)
		_, err := parquet.inspect(bad_kv)
		testing.expect(t, err != nil)
	}

	// 4. Multi-RG partial `null_count` and partial `min`/`max` do not fabricate file-level summaries,
	//    and single-RG legacy `min`/`max` on unsafe `DOUBLE` is suppressed.
	{
		fmd := make([dynamic]u8)
		defer delete(fmd)
		last := i16(0)
		kv_i32(&fmd, &last, 1, 2)
		// schema: root -> [x: OPT INT64, y: OPT DOUBLE]
		kv_fh(&fmd, &last, 2, 9); append(&fmd, (3 << 4) | 12)
		rl := i16(0); kv_fstr(&fmd, &rl, 4, "schema"); kv_i32(&fmd, &rl, 5, 2); append(&fmd, 0)
		l0 := i16(0); kv_i32(&fmd, &l0, 1, 2); kv_i32(&fmd, &l0, 3, 1); kv_fstr(&fmd, &l0, 4, "x"); append(&fmd, 0)
		l1 := i16(0); kv_i32(&fmd, &l1, 1, 5); kv_i32(&fmd, &l1, 3, 1); kv_fstr(&fmd, &l1, 4, "y"); append(&fmd, 0)
		kv_i64(&fmd, &last, 3, 4) // 4 rows total across 2 RGs
		// row_groups: 2 RGs
		kv_fh(&fmd, &last, 4, 9); append(&fmd, (2 << 4) | 12)
		// RG0: x has stats (null_count=1, min=10, max=20); y has legacy min/max (fields 1/2)
		rg0 := i16(0)
		kv_fh(&fmd, &rg0, 1, 9); append(&fmd, (2 << 4) | 12)
		// RG0 col 0 (x)
		c0 := i16(0); kv_fh(&fmd, &c0, 3, 12)
		m0 := i16(0)
		kv_i32(&fmd, &m0, 1, 2)
		kv_fh(&fmd, &m0, 2, 9); append(&fmd, (1 << 4) | 5); kv_uvarint(&fmd, 0)
		kv_i32(&fmd, &m0, 4, 0)
		kv_i64(&fmd, &m0, 5, 2)
		kv_i64(&fmd, &m0, 6, 16)
		kv_i64(&fmd, &m0, 7, 16)
		kv_fh(&fmd, &m0, 12, 12)
		s0 := i16(0)
		kv_i64(&fmd, &s0, 3, 1)
		b20, b10: [8]u8
		intrinsics.unaligned_store((^i64le)(&b20[0]), 20)
		intrinsics.unaligned_store((^i64le)(&b10[0]), 10)
		kv_fbytes(&fmd, &s0, 5, b20[:])
		kv_fbytes(&fmd, &s0, 6, b10[:])
		append(&fmd, 0) // end stats
		append(&fmd, 0) // end meta
		append(&fmd, 0) // end chunk 0
		// RG0 col 1 (y: legacy min/max)
		c1 := i16(0); kv_fh(&fmd, &c1, 3, 12)
		m1 := i16(0)
		kv_i32(&fmd, &m1, 1, 5)
		kv_i32(&fmd, &m1, 4, 0)
		kv_i64(&fmd, &m1, 5, 2)
		kv_i64(&fmd, &m1, 6, 16)
		kv_i64(&fmd, &m1, 7, 16)
		kv_fh(&fmd, &m1, 12, 12)
		s1 := i16(0)
		dmax, dmin: [8]u8
		intrinsics.unaligned_store((^u64le)(&dmax[0]), u64le(transmute(u64)f64(5.0)))
		intrinsics.unaligned_store((^u64le)(&dmin[0]), u64le(transmute(u64)f64(1.0)))
		kv_fbytes(&fmd, &s1, 1, dmax[:]) // legacy max
		kv_fbytes(&fmd, &s1, 2, dmin[:]) // legacy min
		kv_i64(&fmd, &s1, 3, 0)
		append(&fmd, 0); append(&fmd, 0); append(&fmd, 0)
		kv_i64(&fmd, &rg0, 2, 32)
		kv_i64(&fmd, &rg0, 3, 2)
		append(&fmd, 0) // end RG0

		// RG1: x has NO statistics at all (2 non-null/unknown values); y is all-null
		rg1 := i16(0)
		kv_fh(&fmd, &rg1, 1, 9); append(&fmd, (2 << 4) | 12)
		c2 := i16(0); kv_fh(&fmd, &c2, 3, 12)
		m2 := i16(0); kv_i32(&fmd, &m2, 1, 2); kv_i32(&fmd, &m2, 4, 0); kv_i64(&fmd, &m2, 5, 2); kv_i64(&fmd, &m2, 6, 16); kv_i64(&fmd, &m2, 7, 16)
		append(&fmd, 0); append(&fmd, 0)
		c3 := i16(0); kv_fh(&fmd, &c3, 3, 12)
		m3 := i16(0); kv_i32(&fmd, &m3, 1, 5); kv_i32(&fmd, &m3, 4, 0); kv_i64(&fmd, &m3, 5, 2); kv_i64(&fmd, &m3, 6, 16); kv_i64(&fmd, &m3, 7, 16)
		kv_fh(&fmd, &m3, 12, 12); s3 := i16(0); kv_i64(&fmd, &s3, 3, 2); append(&fmd, 0)
		append(&fmd, 0); append(&fmd, 0)
		kv_i64(&fmd, &rg1, 2, 32)
		kv_i64(&fmd, &rg1, 3, 2)
		append(&fmd, 0) // end RG1
		append(&fmd, 0) // end FileMetaData

		pq_mix := wrap_thrift_footer(fmd[:])
		defer delete(pq_mix)
		minfo, mierr := parquet.inspect(pq_mix)
		testing.expect_value(t, mierr, nil)
		defer parquet.inspect_destroy(&minfo)
		// x: RG1 lacks stats -> file-level has_null_count, has_min, has_max MUST all be false.
		testing.expect(t, !minfo.columns[0].has_null_count)
		testing.expect(t, !minfo.columns[0].has_min && !minfo.columns[0].has_max)
		// y: both RGs report null_count (0 + 2 = 2), but RG0 legacy DOUBLE stats MUST be suppressed.
		testing.expect(t, minfo.columns[1].has_null_count && minfo.columns[1].null_count == 2)
		testing.expect(t, !minfo.columns[1].has_min && !minfo.columns[1].has_max)
		testing.expect(t, !minfo.row_groups[0].columns[1].has_min && !minfo.row_groups[0].columns[1].has_max)
	}

	// 5. Negative `null_count` rejected in footer decoding.
	{
		fmd := make([dynamic]u8)
		defer delete(fmd)
		last := i16(0)
		kv_i32(&fmd, &last, 1, 2)
		kv_fh(&fmd, &last, 2, 9); append(&fmd, (2 << 4) | 12)
		rl := i16(0); kv_fstr(&fmd, &rl, 4, "schema"); kv_i32(&fmd, &rl, 5, 1); append(&fmd, 0)
		l0 := i16(0); kv_i32(&fmd, &l0, 1, 2); kv_i32(&fmd, &l0, 3, 1); kv_fstr(&fmd, &l0, 4, "x"); append(&fmd, 0)
		kv_i64(&fmd, &last, 3, 1)
		kv_fh(&fmd, &last, 4, 9); append(&fmd, (1 << 4) | 12)
		rg := i16(0)
		kv_fh(&fmd, &rg, 1, 9); append(&fmd, (1 << 4) | 12)
		cc := i16(0); kv_fh(&fmd, &cc, 3, 12)
		cm := i16(0); kv_i32(&fmd, &cm, 1, 2); kv_i32(&fmd, &cm, 4, 0); kv_i64(&fmd, &cm, 5, 1); kv_i64(&fmd, &cm, 6, 8); kv_i64(&fmd, &cm, 7, 8)
		kv_fh(&fmd, &cm, 12, 12); st := i16(0); kv_i64(&fmd, &st, 3, -5); append(&fmd, 0)
		append(&fmd, 0); append(&fmd, 0)
		kv_i64(&fmd, &rg, 2, 8); kv_i64(&fmd, &rg, 3, 1); append(&fmd, 0)
		append(&fmd, 0)
		bad_neg := wrap_thrift_footer(fmd[:])
		defer delete(bad_neg)
		_, nerr := parquet.inspect(bad_neg)
		testing.expect(t, nerr != nil)
	}
}

@(test)
parquet_nested_depth_and_row_group_stat_filters :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. 5,001 nested JSON arrays exceed Parquet schema depth (2 schema groups per list) and fail cleanly with Refused{.Malformed}, not Bad_Option{"schema"}.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `[{"a":`)
		for _ in 0 ..< 5001 {
			strings.write_byte(&sb, '[')
		}
		strings.write_byte(&sb, '1')
		for _ in 0 ..< 5001 {
			strings.write_byte(&sb, ']')
		}
		strings.write_string(&sb, `}]`)
		jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		pq, _, werr := parquet.write(&jdoc)
		defer delete(pq)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.why == .Malformed, "expected Refused{.Malformed}, got %v", werr)
	}

	// 2. 9,999 nested structs (leaf at depth 10,000) align across inference, schema validation, and shredding; 10,000 nested structs (leaf at 10,001) fail cleanly with Refused{.Malformed}.
	build_nested_struct_json :: proc(leaf_depth: int) -> string {
		sb := strings.builder_make()
		strings.write_string(&sb, `{"a":`)
		for _ in 1 ..< leaf_depth {
			strings.write_string(&sb, `{"a":`)
		}
		strings.write_byte(&sb, '1')
		for _ in 0 ..< leaf_depth {
			strings.write_byte(&sb, '}')
		}
		return strings.to_string(sb)
	}
	{
		s_ok := build_nested_struct_json(10_000)
		defer delete(s_ok)
		jdoc, jerr := json.build(transmute([]u8)s_ok, .Json, {budget = {depth = 20_000}})
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		pq, _, werr := parquet.write(&jdoc)
		testing.expectf(t, werr == nil, "9999-nested struct should write cleanly, got %v", werr)
		defer delete(pq)
		pinfo, pierr := parquet.inspect(pq)
		testing.expect_value(t, pierr, nil)
		defer parquet.inspect_destroy(&pinfo)
		testing.expect_value(t, parquet.validate(pq, .Parquet, {budget = {depth = 10_001}}), nil)
	}
	{
		s_deep := build_nested_struct_json(10_001)
		defer delete(s_deep)
		jdoc, jerr := json.build(transmute([]u8)s_deep, .Json, {budget = {depth = 20_000}})
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		pq, _, werr := parquet.write(&jdoc)
		defer delete(pq)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.why == .Malformed, "expected Refused.Malformed, got %v", werr)
	}

	// 3. Per-row-group column chunk statistics reject NaN float bounds and wrong-length FLBA bounds, matching file-level columns.
	{
		fmd := make([dynamic]u8)
		defer delete(fmd)
		last := i16(0)
		kv_i32(&fmd, &last, 1, 2) // version = 2
		// schema: root + Double `f` + Fixed_Len_Byte_Array(4) `b`
		kv_fh(&fmd, &last, 2, 9); append(&fmd, (3 << 4) | 12)
		rl := i16(0); kv_fstr(&fmd, &rl, 4, "schema"); kv_i32(&fmd, &rl, 5, 2); append(&fmd, 0)
		l0 := i16(0); kv_i32(&fmd, &l0, 1, 5); kv_i32(&fmd, &l0, 3, 1); kv_fstr(&fmd, &l0, 4, "f"); append(&fmd, 0) // DOUBLE (5)
		l1 := i16(0); kv_i32(&fmd, &l1, 1, 7); kv_i32(&fmd, &l1, 2, 4); kv_i32(&fmd, &l1, 3, 1); kv_fstr(&fmd, &l1, 4, "b"); append(&fmd, 0) // FLBA (7), type_length = 4
		kv_i64(&fmd, &last, 3, 1) // num_rows = 1
		kv_fh(&fmd, &last, 4, 9); append(&fmd, (1 << 4) | 12) // 1 RowGroup
		rg := i16(0)
		kv_fh(&fmd, &rg, 1, 9); append(&fmd, (2 << 4) | 12) // 2 ColumnChunks
		// Chunk 0: Double with NaN min_value & max_value (fields 5 & 6)
		c0 := i16(0); kv_fh(&fmd, &c0, 3, 12)
		m0 := i16(0); kv_i32(&fmd, &m0, 1, 5); kv_i32(&fmd, &m0, 4, 0); kv_i64(&fmd, &m0, 5, 1); kv_i64(&fmd, &m0, 6, 8); kv_i64(&fmd, &m0, 7, 8)
		kv_fh(&fmd, &m0, 12, 12)
		s0 := i16(0)
		kv_i64(&fmd, &s0, 3, 0)
		nan_b: [8]u8
		intrinsics.unaligned_store((^u64le)(&nan_b[0]), u64le(0x7ff8_0000_0000_0000))
		kv_fbytes(&fmd, &s0, 5, nan_b[:])
		kv_fbytes(&fmd, &s0, 6, nan_b[:])
		append(&fmd, 0); append(&fmd, 0); append(&fmd, 0)
		// Chunk 1: FLBA(4) with wrong-length 2-byte min_value & max_value
		c1 := i16(0); kv_fh(&fmd, &c1, 3, 12)
		m1 := i16(0); kv_i32(&fmd, &m1, 1, 7); kv_i32(&fmd, &m1, 4, 0); kv_i64(&fmd, &m1, 5, 1); kv_i64(&fmd, &m1, 6, 4); kv_i64(&fmd, &m1, 7, 4)
		kv_fh(&fmd, &m1, 12, 12)
		s1 := i16(0)
		kv_i64(&fmd, &s1, 3, 0)
		short_b := [2]u8{0xAA, 0xBB}
		kv_fbytes(&fmd, &s1, 5, short_b[:])
		kv_fbytes(&fmd, &s1, 6, short_b[:])
		append(&fmd, 0); append(&fmd, 0); append(&fmd, 0)
		kv_i64(&fmd, &rg, 2, 12); kv_i64(&fmd, &rg, 3, 1); append(&fmd, 0)
		append(&fmd, 0)

		pq_bad_stats := wrap_thrift_footer(fmd[:])
		defer delete(pq_bad_stats)
		sinfo, sierr := parquet.inspect(pq_bad_stats)
		testing.expect_value(t, sierr, nil)
		defer parquet.inspect_destroy(&sinfo)
		testing.expect(t, !sinfo.columns[0].has_min && !sinfo.columns[0].has_max)
		testing.expect(t, !sinfo.columns[1].has_min && !sinfo.columns[1].has_max)
		testing.expect(t, !sinfo.row_groups[0].columns[0].has_min && !sinfo.row_groups[0].columns[0].has_max)
		testing.expect(t, !sinfo.row_groups[0].columns[1].has_min && !sinfo.row_groups[0].columns[1].has_max)
	}
}

@(test)
parquet_logical_types_and_extract_schema_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Comprehensive schema covering Int8/16/32, Float32, Date, Time, Timestamp (UTC & local),
	// Uuid, Decimal128(17,4), Decimal(Int32), Decimal(Byte_Array), Binary, and Map<String, Int64>.
	full_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 14, has_children = true},
		{name = "i8", has_type = true, phys_type = .Int32, repetition = .Required, converted = .Int_8, logical = {kind = .Integer, bit_width = 8, is_signed = true}},
		{name = "i16", has_type = true, phys_type = .Int32, repetition = .Required, converted = .Int_16, logical = {kind = .Integer, bit_width = 16, is_signed = true}},
		{name = "i32", has_type = true, phys_type = .Int32, repetition = .Required, converted = .Int_32, logical = {kind = .Integer, bit_width = 32, is_signed = true}},
		{name = "f32", has_type = true, phys_type = .Float, repetition = .Required, converted = .None},
		{name = "dt", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .Date, logical = {kind = .Date}},
		{name = "tm", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None, logical = {kind = .Time, is_utc = false, time_unit = .Micros}},
		{name = "ts_utc", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .Timestamp_Micros, logical = {kind = .Timestamp, is_utc = true, time_unit = .Micros}},
		{name = "ts_loc", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None, logical = {kind = .Timestamp, is_utc = false, time_unit = .Millis}},
		{name = "uid", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 16, repetition = .Optional, converted = .None, logical = {kind = .Uuid}},
		{name = "dec128", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 16, repetition = .Optional, converted = .Decimal, precision = 17, scale = 4, logical = {kind = .Decimal, precision = 17, scale = 4}},
		{name = "dec32", has_type = true, phys_type = .Int32, repetition = .Required, converted = .Decimal, precision = 7, scale = 2, logical = {kind = .Decimal, precision = 7, scale = 2}},
		{name = "dec_ba", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Decimal, precision = 20, scale = 4, logical = {kind = .Decimal, precision = 20, scale = 4}},
		{name = "bin", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .None},
		{name = "mp", repetition = .Optional, converted = .Map, logical = {kind = .Map}, num_children = 1, has_children = true},
		{name = "key_value", repetition = .Repeated, converted = .Map_Key_Value, num_children = 2, has_children = true},
		{name = "key", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
		{name = "value", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None},
	}

	// Build initial document from JSON (with Binary via string bytes for initial seed; second pass has real `.Bytes`!).
	seed_json := `[` +
		`{"i8":-12,"i16":3200,"i32":-99999,"f32":1.5,"dt":"2026-12-09","tm":"09:30:15.125","ts_utc":"2026-12-09T22:55:07.123456Z","ts_loc":"2026-12-09T08:15:30.5","uid":"550e8400-e29b-41d4-a716-446655440000","dec128":1234567890123.4567,"dec32":-42.75,"dec_ba":9999999999999999.1234,"bin":"raw1","mp":{"a":1,"b":null}},` +
		`{"i8":127,"i16":-32000,"i32":42,"f32":-2.25,"dt":"1969-12-31","tm":"00:00:00","ts_utc":"1969-12-31T23:59:59.5Z","ts_loc":"2000-01-01T00:00:00","uid":"01234567-89ab-cdef-0123-456789abcdef","dec128":-0.0001,"dec32":0.00,"dec_ba":-1234567890123456.0005,"bin":"raw2","mp":{}},` +
		`{"i8":-12,"i16":3200,"i32":-99999,"f32":1.5,"dt":null,"tm":null,"ts_utc":null,"ts_loc":null,"uid":null,"dec128":null,"dec32":123.45,"dec_ba":0.0000,"bin":null,"mp":null}` +
		`]`
	jdoc, jerr := json.build(transmute([]u8)seed_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq0, _, werr0 := parquet.write(&jdoc, .Parquet, {}, {schema = full_schema})
	testing.expectf(t, werr0 == nil, "initial write failed: %v", werr0)
	defer delete(pq0)

	// Extract schema directly from the Parquet footer and verify Parquet -> Parquet rewrite
	// across all combinations of dictionary & delta encoding.
	src_schema, serr := parquet.extract_schema(pq0)
	testing.expectf(t, serr == nil, "extract_schema failed: %v", serr)
	defer parquet.destroy_schema_elements(src_schema)
	testing.expect_value(t, len(src_schema), len(full_schema))

	pdoc0, berr0 := parquet.build(pq0)
	testing.expectf(t, berr0 == nil, "build pq0 failed: %v", berr0)
	defer tape.destroy(&pdoc0)

	// Verify temporal `tape.date_kind` facts on Parquet read.
	testing.expect(t, .Dates in pdoc0.flags)
	testing.expect(t, .Tag in pdoc0.present)
	r0 := tape.Reader{doc = &pdoc0}
	row0, _ := tape.element(r0, tape.ROOT, 0)
	dt_n, _ := tape.member(r0, row0, "dt")
	tm_n, _ := tape.member(r0, row0, "tm")
	tsu_n, _ := tape.member(r0, row0, "ts_utc")
	tsl_n, _ := tape.member(r0, row0, "ts_loc")
	uid_n, _ := tape.member(r0, row0, "uid")
	bin_n, _ := tape.member(r0, row0, "bin")
	testing.expect_value(t, tape.date_kind(&pdoc0, dt_n), tape.Date_Kind.Local_Date)
	testing.expect_value(t, tape.date_kind(&pdoc0, tm_n), tape.Date_Kind.Local_Time)
	testing.expect_value(t, tape.date_kind(&pdoc0, tsu_n), tape.Date_Kind.Datetime)
	testing.expect_value(t, tape.date_kind(&pdoc0, tsl_n), tape.Date_Kind.Local_Datetime)
	testing.expect_value(t, tape.date_kind(&pdoc0, uid_n), tape.Date_Kind.None)
	testing.expect_value(t, pdoc0.nodes[bin_n].kind, tape.Kind.Bytes)

	for use_dict in ([?]bool{false, true}) {
		for use_delta in ([?]bool{false, true}) {
			pq1, _, werr1 := parquet.write(&pdoc0, .Parquet, {}, {
				schema         = src_schema,
				use_dictionary = use_dict,
				use_delta      = use_delta,
				codec          = .Zstd,
			})
			testing.expectf(t, werr1 == nil, "rewrite dict=%v delta=%v failed: %v", use_dict, use_delta, werr1)
			defer delete(pq1)

			testing.expect_value(t, parquet.validate(pq1), nil)

			info, ierr := parquet.inspect(pq1)
			testing.expect_value(t, ierr, nil)
			defer parquet.inspect_destroy(&info)
			testing.expect_value(t, len(info.columns), 15)
			testing.expect_value(t, info.columns[0].logical_type, "INT(8)")
			testing.expect_value(t, info.columns[1].logical_type, "INT(16)")
			testing.expect_value(t, info.columns[2].logical_type, "INT(32)")
			testing.expect_value(t, info.columns[3].phys_type, parquet.Physical_Type.Float)
			testing.expect_value(t, info.columns[4].logical_type, "DATE")
			testing.expect_value(t, info.columns[5].logical_type, "TIME(MICROS, LOCAL)")
			testing.expect_value(t, info.columns[6].logical_type, "TIMESTAMP(MICROS, UTC)")
			testing.expect_value(t, info.columns[7].logical_type, "TIMESTAMP(MILLIS, LOCAL)")
			testing.expect_value(t, info.columns[8].logical_type, "UUID")
			testing.expect_value(t, info.columns[9].logical_type, "DECIMAL(17, 4)")
			testing.expect_value(t, info.columns[10].logical_type, "DECIMAL(7, 2)")
			testing.expect_value(t, info.columns[11].logical_type, "DECIMAL(20, 4)")
			testing.expect_value(t, info.columns[12].phys_type, parquet.Physical_Type.Byte_Array)
			testing.expect_value(t, info.columns[12].logical_type, "")
			testing.expect_value(t, info.columns[13].path, "mp.key_value.key")
			testing.expect_value(t, info.columns[14].path, "mp.key_value.value")

			pdoc1, berr1 := parquet.build(pq1)
			testing.expect_value(t, berr1, nil)
			defer tape.destroy(&pdoc1)

			j0, _, je0 := json.write(&pdoc0)
			j1, _, je1 := json.write(&pdoc1)
			testing.expect(t, je0 == nil && je1 == nil)
			defer delete(j0)
			defer delete(j1)
			testing.expect_value(t, string(j1), string(j0))
		}
	}

	// Verify inferred Parquet writing (NO explicit schema) preserves Date, Time, Timestamp (UTC & local)
	// from `tape.date_kind` facts in both flat and nested documents!
	flat_temp_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 5, has_children = true},
		{name = "dt", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .Date, logical = {kind = .Date}},
		{name = "tm", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None, logical = {kind = .Time, is_utc = false, time_unit = .Micros}},
		{name = "tsu", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .Timestamp_Micros, logical = {kind = .Timestamp, is_utc = true, time_unit = .Micros}},
		{name = "tsl", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .None, logical = {kind = .Timestamp, is_utc = false, time_unit = .Micros}},
		{name = "txt", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8, logical = {kind = .String}},
	}
	flat_json := `[{"dt":"2026-01-15","tm":"12:34:56.789","tsu":"2026-01-15T12:34:56.5Z","tsl":"2026-01-15T12:34:56","txt":"plain"},{"dt":null,"tm":null,"tsu":null,"tsl":null,"txt":"2026-01-15"}]`
	fjdoc, fjerr := json.build(transmute([]u8)flat_json)
	testing.expect_value(t, fjerr, nil)
	defer tape.destroy(&fjdoc)

	fpq0, _, fwerr0 := parquet.write(&fjdoc, .Parquet, {}, {schema = flat_temp_schema})
	testing.expect_value(t, fwerr0, nil)
	defer delete(fpq0)
	fpdoc0, fberr0 := parquet.build(fpq0)
	testing.expect_value(t, fberr0, nil)
	defer tape.destroy(&fpdoc0)

	// Write WITHOUT explicit schema: must infer Date, Time, Timestamp(UTC), Timestamp(local), and plain STRING!
	fpq_inf, _, fierr := parquet.write(&fpdoc0)
	testing.expectf(t, fierr == nil, "inferred temporal write failed: %v", fierr)
	defer delete(fpq_inf)

	finfo, finfo_err := parquet.inspect(fpq_inf)
	testing.expect_value(t, finfo_err, nil)
	defer parquet.inspect_destroy(&finfo)
	testing.expect_value(t, finfo.columns[0].logical_type, "DATE")
	testing.expect_value(t, finfo.columns[1].logical_type, "TIME(MICROS, LOCAL)")
	testing.expect_value(t, finfo.columns[2].logical_type, "TIMESTAMP(MICROS, UTC)")
	testing.expect_value(t, finfo.columns[3].logical_type, "TIMESTAMP(MICROS, LOCAL)")
	testing.expect_value(t, finfo.columns[4].logical_type, "STRING")

	fpdoc1, fberr1 := parquet.build(fpq_inf)
	testing.expect_value(t, fberr1, nil)
	defer tape.destroy(&fpdoc1)
	fjson1, _, fjwe1 := json.write(&fpdoc1)
	testing.expect_value(t, fjwe1, nil)
	defer delete(fjson1)
	testing.expect_value(t, string(fjson1), flat_json)

	// Also verify nested-schema inference (struct containing temporal fields) preserves Date/Time/Timestamp!
	nested_temp_schema := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 2, has_children = true},
		{name = "id", has_type = true, phys_type = .Int64, repetition = .Required, converted = .None},
		{name = "meta", repetition = .Optional, converted = .None, num_children = 2, has_children = true},
		{name = "created", has_type = true, phys_type = .Int64, repetition = .Optional, converted = .Timestamp_Micros, logical = {kind = .Timestamp, is_utc = true, time_unit = .Micros}},
		{name = "day", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .Date, logical = {kind = .Date}},
	}
	nested_json := `[{"id":1,"meta":{"created":"2026-12-09T10:20:30.25Z","day":"2026-12-09"}},{"id":2,"meta":null}]`
	njdoc, njerr := json.build(transmute([]u8)nested_json)
	testing.expect_value(t, njerr, nil)
	defer tape.destroy(&njdoc)
	npq0, _, nwerr0 := parquet.write(&njdoc, .Parquet, {}, {schema = nested_temp_schema})
	testing.expect_value(t, nwerr0, nil)
	defer delete(npq0)
	npdoc0, nberr0 := parquet.build(npq0)
	testing.expect_value(t, nberr0, nil)
	defer tape.destroy(&npdoc0)
	npq_inf, _, nierr := parquet.write(&npdoc0)
	testing.expectf(t, nierr == nil, "inferred nested temporal write failed: %v", nierr)
	defer delete(npq_inf)
	ninfo, ninfo_err := parquet.inspect(npq_inf)
	testing.expect_value(t, ninfo_err, nil)
	defer parquet.inspect_destroy(&ninfo)
	testing.expect_value(t, ninfo.columns[1].logical_type, "TIMESTAMP(MICROS, UTC)")
	testing.expect_value(t, ninfo.columns[2].logical_type, "DATE")
}
