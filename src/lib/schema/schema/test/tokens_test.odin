// `value_document`: a schema value as a document any format's writer can spell.
package schema_test

import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/util"

@(test)
value_document_spells_every_value_kind :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	members := []rules.Member_Value {
		{key = "n", value = rules.Null{}},
		{key = "b", value = true},
		{key = "i", value = i64(-7)},
		{key = "u", value = u64(18446744073709551615)},
		{key = "f", value = 0.5},
		{key = "d", value = rules.Number_Text{text = "1.50"}},
		{key = "s", value = "a\"b\\c\n"},
		{key = "a", value = []rules.Value{i64(1), "x", []rules.Value{}}},
		{key = "o", value = []rules.Member_Value{}},
	}
	doc, ok := schema.value_document(members)
	testing.expect(t, ok)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, written(t, &doc), `{"n":null,"b":true,"i":-7,"u":18446744073709551615,"f":0.5,"d":1.50,"s":"a\"b\\c\n","a":[1,"x",[]],"o":{}}`)
}

@(test)
value_document_respells_decimal_text_in_json_grammar :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	members := []rules.Member_Value {
		{key = "a", value = rules.Number_Text{text = ".5"}},
		{key = "b", value = rules.Number_Text{text = "5."}},
		{key = "c", value = rules.Number_Text{text = "01"}},
		{key = "d", value = rules.Number_Text{text = "+5"}},
		{key = "e", value = rules.Number_Text{text = "+1.50"}},
		{key = "f", value = []rules.Value{rules.Number_Text{text = "1.50"}}},
	}
	doc, ok := schema.value_document(members)
	testing.expect(t, ok)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, written(t, &doc), `{"a":0.5,"b":5,"c":1,"d":5,"e":1.50,"f":[1.50]}`)

	// A number nested in an array that no token can spell refuses the whole value.
	_, bad := schema.value_document([]rules.Value{[]rules.Value{rules.Number_Text{text = "1e"}}})
	testing.expect(t, !bad)

	// A >128-byte Number_Text needing normalization must not UAF when aliasing scratch (ASan).
	long_mid := strings.repeat("234567890_", 14, context.temp_allocator)
	long_num := strings.concatenate({"1_", long_mid, "1"}, context.temp_allocator)
	long_doc, long_ok := schema.value_document([]rules.Value{rules.Number_Text{text = long_num}})
	testing.expect(t, long_ok)
	defer tape.destroy_document(&long_doc)
	want_digits, _ := strings.remove_all(long_num, "_", context.temp_allocator)
	testing.expect_value(t, written(t, &long_doc), strings.concatenate({"[", want_digits, "]"}, context.temp_allocator))
}

@(test)
value_document_round_trips_through_text :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	source := `{"a":[1,2.5,{"b":null}],"c":"d","e":false}`
	read := built(t, source)
	defer tape.destroy_document(&read)

	// A view of a document's node is spelled as the text it was read from.
	doc, ok := schema.value_document(rules.Node_Ref{doc = &read, node = tape.ROOT})
	testing.expect(t, ok)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, written(t, &doc), source)

	// A number no token can spell is refused, with no document made.
	_, bad := schema.value_document(rules.Number_Text{text = "not a number"})
	testing.expect(t, !bad)
}
