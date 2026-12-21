package yaml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit"
import "stury:formats/yaml"

// Streaming `yaml.check` vs `check.check_document(yaml.build)` parity across Core Schema types, aliases, tags,
// `!!binary`, `.Refuse` duplicate keys, and `Yaml_Merge`.
@(test)
yaml_check_matches_document_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan := testkit.rules_compile_object_plan(t, {
		{name = "name", kinds = {.String}, rules = {min_length = 2}, required = true},
		{name = "port", kinds = {.Integer}, rules = {minimum = "1", maximum = "65535"}, required = true},
		{name = "ratio", kinds = {.Number}},
		{name = "tags", item_kinds = {.String}, unique = true},
		{name = "home", kinds = {.String, .Null}},
	})
	defer check.plan_destroy(&plan)

	Case :: struct {
		input:    string,
		valid:    bool,
		dups:     tape.Duplicates,
		walk_err: check.Error_Kind,
	}
	cases := [?]Case {
		{"name: web\nport: 0x1F\nratio: .5\ntags: [a, 'b']\nhome: ~\n", true, .Default, .None},
		{"{name: 'yes', port: !!int \"7\", tags: &t [x], home: /srv}\n", true, .Default, .None},
		{"# head\nport: 8080 # inline\nname: |\n  block\n", true, .Default, .None},
		{"name: web\nport: 0o17\n\"1\": ignored_num_is_diff_wait\n", false, .Default, .None},
		{"name: \"x\"\nport: 70000\ntags: [a, 3]\nextra: ~\n", false, .Default, .None},
		{"name: yes\nport: 1.5\n", false, .Default, .None},
		{"port: 1\ntags: [a, a]\n", false, .Default, .None},
		{"- name\n- port\n", false, .Default, .None},
		{"name: &n 5\nport: *n\nhome: *n\n", false, .Default, .None},
		{"name: \"ab\"\nname: web\nport: 80\n", false, .Refuse, .Duplicate_Key},
		{"name: \"x\"\nname: web\nport: 80\n", true, .Last, .None},
		{"name: web\nname: \"x\"\nport: 80\n", true, .First, .None},
		{"name: [unclosed\n", false, .Default, .Walk},
	}

	for c in cases {
		src := transmute([]u8)c.input
		opts := check.Options{dups = c.dups}

		r_stream := yaml.check(src, &plan, .Yaml_1_2, opts)
		sink_s: check.Sink
		check.sink_init(&sink_s)
		r_ss := yaml.check(src, &plan, .Yaml_1_2, opts, &sink_s)

		if c.walk_err != .None {
			testing.expectf(t, !r_stream.valid && r_stream.err.kind == c.walk_err, "%q: got err %v want %v", c.input, r_stream.err.kind, c.walk_err)
			testing.expectf(t, !r_ss.valid && r_ss.err.kind == c.walk_err, "%q: got err %v want %v", c.input, r_ss.err.kind, c.walk_err)
			check.result_destroy(&r_stream)
			check.result_destroy(&r_ss)
			check.sink_destroy(&sink_s)
			continue
		}

		testkit.check_parity(t, &plan, yaml.reads(.Yaml_1_2), yaml.as(.Yaml_1_2), src, c.valid, r_stream, r_ss, &sink_s, opts, {dups = c.dups})
	}

	// Merge keys schema parity.
	merge_in := transmute([]u8)string("def: &d {name: web, port: 80}\nbase:\n  <<: *d\n")
	d2: rules.Description
	d2.allocator = context.allocator
	defer rules.description_destroy(&d2)
	any_n := testkit.rules_add_scalar(&d2, rules.EVERY_KIND)
	base_n := testkit.rules_add_object(&d2, {{name = "name", node = any_n, required = true}, {name = "port", node = any_n, required = true}}, any_n)
	d2.root = testkit.rules_add_object(&d2, {{name = "def", node = any_n}, {name = "base", node = base_n, required = true}}, any_n)
	plan2, _ := check.compile(&d2)
	defer check.plan_destroy(&plan2)

	res_plain := yaml.check(merge_in, &plan2, .Yaml_1_2)
	defer check.result_destroy(&res_plain)
	testing.expect(t, !res_plain.valid)

	res_merge := yaml.check(merge_in, &plan2, .Yaml_Merge)
	defer check.result_destroy(&res_merge)
	testing.expect(t, res_merge.valid)

	// G299-F01: YAML numeric keys decode to canonical decimals (`0x10` matches `"16"`, not `"0x10"`).
	p_numk := testkit.rules_compile_object_plan(t, {{name = "16", kinds = {.Integer}, required = true}})
	defer check.plan_destroy(&p_numk)
	r_nk_ok := yaml.check(transmute([]u8)string("0x10: 1\n"), &p_numk, .Yaml_1_2)
	defer check.result_destroy(&r_nk_ok)
	testing.expect(t, r_nk_ok.valid)
	p_rawk := testkit.rules_compile_object_plan(t, {{name = "0x10", kinds = {.Integer}, required = true}})
	defer check.plan_destroy(&p_rawk)
	r_nk_bad := yaml.check(transmute([]u8)string("0x10: 1\n"), &p_rawk, .Yaml_1_2)
	defer check.result_destroy(&r_nk_bad)
	testing.expect(t, !r_nk_bad.valid)

	// R1-C2: YAML `0x10` against `type: "string", enum: [16, "a"]` fails only Wrong_Kind (not Not_A_Member).
	d3: rules.Description; d3.allocator = context.allocator; defer rules.description_destroy(&d3)
	en_vals := make([]rules.Value, 2); en_vals[0], en_vals[1] = i64(16), "a"
	en := rules.Node{kinds = {.String}, has_enum = true, enum_of = en_vals, array = -1, object = -1}
	append(&d3.nodes, en); d3.root = 0
	p_c2, _ := check.compile(&d3); defer check.plan_destroy(&p_c2)
	sc2: check.Sink; check.sink_init(&sc2); defer check.sink_destroy(&sc2)
	rc2 := yaml.check(transmute([]u8)string("0x10\n"), &p_c2, .Yaml_1_2, {}, &sc2); defer check.result_destroy(&rc2)
	testing.expect(t, !rc2.valid && len(sc2.entries) == 1 && sc2.entries[0].kind == .Wrong_Kind)
}
