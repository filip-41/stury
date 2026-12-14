package stury_tests

import "core:testing"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:stury"
import "stury:testkit"

// Facade smoke for `stury.format` (full cross-format & DSV edge matrix lives in `src/engine/test/ops_test.odin`).
@(test)
stury_format_facade_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Text + binary multi-hop conversion through `stury.format`.
	mp, _, mperr := stury.format(transmute([]u8)string(`{"k":42}`), json.Spec.Json, msgpack.Spec.Compact)
	testing.expect_value(t, mperr, stury.Format_Error(nil))
	defer delete(mp)
	yml, _, yerr := stury.format(mp, msgpack.Spec.Compact, yaml.Spec.Yaml_1_2, opts = {indent = 2})
	testing.expect_value(t, yerr, stury.Format_Error(nil))
	defer delete(yml)
	back, _, berr := stury.format(yml, yaml.Spec.Yaml_1_2, json.Spec.Json)
	testing.expect_value(t, berr, stury.Format_Error(nil))
	defer delete(back)
	testing.expect_value(t, string(back), `{"k":42}`)

	// Fault and nil specs are refused cleanly.
	text, _, err := stury.format(transmute([]u8)string(`{"a":`), json.Spec.Json, toml.Spec.Toml_1_0)
	testing.expect(t, text == nil && err != nil)

	src := transmute([]u8)string(`{"a":1}`)
	t_nil_to, _, e_to := stury.format(src, json.Spec.Json, nil)
	testing.expectf(t, t_nil_to == nil && e_to == stury.Format_Error(write.Error(tape.Bad_Option{"to"})), "nil to: %v", e_to)
	t_nil_from, _, e_from := stury.format(src, nil, json.Spec.Json)
	testing.expectf(t, t_nil_from == nil && e_from == stury.Format_Error(tape.Error(tape.Bad_Option{"from"})), "nil from: %v", e_from)
}
