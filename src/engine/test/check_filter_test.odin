package engine_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:stury"
import "stury:testkit"

@(private = "file")
compile_json_schema :: proc(t: ^testing.T, src: string) -> ^schema.Compiled {
	c, err := schema.compile_text(transmute([]u8)src, {reader = engine.schema_reader(.Json)})
	testing.expectf(t, err.kind == .None && c != nil, "schema compile failed: %v %s", err.kind, err.message)
	if err.kind != .None {
		schema.error_destroy(&err)
	}
	return c
}

@(private = "file")
check_jq_against_desc :: proc(t: ^testing.T, filter: string, desc: ^rules.Description, opts := engine.Filter_Check_Options{}) -> engine.Filter_Check_Result {
	prog, errs := jq.compile(filter)
	testing.expectf(t, len(errs) == 0 && prog != nil, "jq compile %q failed", filter)
	defer jq.destroy_program(prog)

	paths, perr := jq.static_paths(prog)
	testing.expect_value(t, perr, nil)
	defer query.destroy_demand_paths(paths, context.allocator)

	o := opts
	o.lang = .Jq
	res, cerr := engine.check_filter_paths(paths, desc, o)
	testing.expect_value(t, cerr, nil)
	return res
}

@(private = "file")
check_jp_against_desc :: proc(t: ^testing.T, expr: string, desc: ^rules.Description, opts := engine.Filter_Check_Options{}) -> engine.Filter_Check_Result {
	prog, cerr := jsonpath.compile(expr)
	testing.expectf(t, cerr.kind == .None && prog != nil, "jsonpath compile %q failed: %s", expr, cerr.message)
	defer jsonpath.destroy_program(prog)

	paths, perr := jsonpath.static_paths(prog)
	testing.expect_value(t, perr, nil)
	defer query.destroy_demand_paths(paths, context.allocator)

	o := opts
	o.lang = .Jsonpath
	res, ferr := engine.check_filter_paths(paths, desc, o)
	testing.expect_value(t, ferr, nil)
	return res
}

@(test)
check_filter_closed_open_objects_and_suggestions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	closed := compile_json_schema(t, `{
		"type": "object",
		"properties": {
			"user": {
				"type": "object",
				"properties": {
					"name": {"type": "string"},
					"email": {"type": "string"},
					"age": {"type": "integer"}
				},
				"additionalProperties": false
			},
			"active": {"type": "boolean"}
		},
		"additionalProperties": false
	}`)
	defer schema.destroy(closed)

	{
		r := check_jq_against_desc(t, `.user.name`, closed.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "valid nested property should pass")
	}
	{
		r := check_jq_against_desc(t, `.user.nmae`, closed.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "typo should fail")
		testing.expect_value(t, len(r.errors), 1)
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Unknown_Member)
		testing.expect_value(t, r.errors[0].path, ".user.nmae")
		testing.expect_value(t, r.errors[0].suggestion, "name")
		msg, merr := engine.check_filter_error_message(r.errors[0])
		testing.expect_value(t, merr, nil)
		defer delete(msg)
		testing.expect(t, strings.contains(msg, `did you mean "name"?`), msg)
	}
	{
		r := check_jq_against_desc(t, `.user.zzzzzzz`, closed.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "distant unknown member should fail")
		testing.expect_value(t, len(r.errors), 1)
		testing.expect_value(t, r.errors[0].suggestion, "")
	}
	{
		// Error deduplication: `.usre.a + .usre.b` reports `.usre` once with suggestion `user`.
		r := check_jq_against_desc(t, `.usre.a + .usre.b`, closed.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "duplicate typo should fail")
		testing.expect_value(t, len(r.errors), 1)
		testing.expect_value(t, r.errors[0].path, ".usre")
		testing.expect_value(t, r.errors[0].suggestion, "user")
	}

	// Open object allows arbitrary extra keys, but still catches wrong-type access on known fields.
	open := compile_json_schema(t, `{
		"type": "object",
		"properties": {
			"count": {"type": "integer"}
		}
	}`)
	defer schema.destroy(open)

	{
		r := check_jq_against_desc(t, `.arbitrary_extra.deep`, open.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "open object must not false-positive on extra properties")
	}
	{
		r := check_jq_against_desc(t, `.count.foo`, open.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "indexing known integer property must fail")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Wrong_Type)
		testing.expect_value(t, r.errors[0].expected, "object")
		testing.expect_value(t, r.errors[0].actual, "integer")
	}

	// `required` without `properties` (`only_required`) does not whitelist a property under `additionalProperties: false`.
	only_req := compile_json_schema(t, `{
		"type": "object",
		"required": ["ghost"],
		"properties": {"real": {"type": "string"}},
		"additionalProperties": false
	}`)
	defer schema.destroy(only_req)
	{
		r := check_jq_against_desc(t, `.ghost`, only_req.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "only_required key must not be allowed when additionalProperties is false")
	}
}

@(test)
check_filter_patterns_arrays_tuples_and_slicing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sc := compile_json_schema(t, `{
		"type": "object",
		"properties": {
			"meta": {
				"type": "object",
				"patternProperties": {
					"^x-": {"type": "string"}
				},
				"additionalProperties": false
			},
			"items": {
				"type": "array",
				"items": {
					"type": "object",
					"properties": {
						"id": {"type": "integer"},
						"title": {"type": "string"}
					},
					"additionalProperties": false
				}
			},
			"pair": {
				"type": "array",
				"prefixItems": [
					{"type": "string"},
					{"type": "integer"}
				],
				"items": false
			},
			"users_by_id": {
				"type": "object",
				"additionalProperties": {
					"type": "object",
					"properties": {"id": {"type": "integer"}},
					"additionalProperties": false
				}
			},
			"label": {"type": "string"},
			"count": {"type": "integer"}
		},
		"additionalProperties": false
	}`)
	defer schema.destroy(sc)

	// patternProperties matching + child type enforcement.
	{
		r := check_jq_against_desc(t, `.meta["x-trace"]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "patternProperties match should pass")
	}
	{
		r := check_jq_against_desc(t, `.meta["x-trace"].sub`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "patternProperties string value cannot be indexed as object")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Wrong_Type)
		testing.expect_value(t, r.errors[0].actual, "string")
	}
	{
		r := check_jq_against_desc(t, `.meta["y-trace"]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "non-matching key in closed patternProperties object should fail")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Unknown_Member)
	}

	// Array element stepping in both jq and jsonpath.
	{
		r := check_jq_against_desc(t, `.items[].titl`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "jq array element typo should fail")
		testing.expect_value(t, r.errors[0].path, ".items[].titl")
		testing.expect_value(t, r.errors[0].suggestion, "title")
	}
	{
		r := check_jp_against_desc(t, `$.items[*].titl`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "jsonpath array element typo should fail")
		testing.expect_value(t, r.errors[0].path, "$.items[*].titl")
		testing.expect_value(t, r.errors[0].suggestion, "title")
	}

	// Map object iteration (`additionalProperties` schema) advances into map value schema.
	{
		r := check_jq_against_desc(t, `.users_by_id[].di`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "iterating object map should validate value properties")
		testing.expect_value(t, r.errors[0].suggestion, "id")
	}

	// Closed tuple prefixItems bounds & element typing (positive and negative indices).
	{
		r := check_jq_against_desc(t, `.pair[0], .pair[1], .pair[-1], .pair[-2]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "in-bounds tuple indices should pass")
	}
	{
		r := check_jq_against_desc(t, `.pair[2]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "out-of-bounds tuple index should fail")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Index_Out_Of_Bounds)
		testing.expect_value(t, r.errors[0].index, 2)
		testing.expect_value(t, r.errors[0].tuple_len, 2)
	}
	{
		r := check_jq_against_desc(t, `.pair[-3]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "out-of-bounds negative tuple index should fail")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Index_Out_Of_Bounds)
		testing.expect_value(t, r.errors[0].index, -3)
		testing.expect_value(t, r.errors[0].tuple_len, 2)
	}
	{
		r := check_jp_against_desc(t, `$.pair[-3]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "jsonpath out-of-bounds negative tuple index should fail")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Index_Out_Of_Bounds)
		testing.expect_value(t, r.errors[0].index, -3)
		testing.expect_value(t, r.errors[0].tuple_len, 2)
	}
	{
		// Extreme negative index (`min(i32)`) must not overflow magnitude computation on 32-bit targets.
		steps := [2]tape.Step{tape.Name("pair"), tape.Index(int(min(i32)))}
		paths := [1]query.Demand_Path{{steps = steps[:], grain = .Whole}}
		r, cerr := engine.check_filter_paths(paths[:], sc.description, {lang = .Jq})
		testing.expect_value(t, cerr, nil)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "min(i32) negative tuple index should fail without overflow")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Index_Out_Of_Bounds)
		testing.expect_value(t, r.errors[0].tuple_len, 2)
	}
	{
		r := check_jq_against_desc(t, `.pair[0].bad`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "tuple element 0 is string, cannot access .bad")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Wrong_Type)
		testing.expect_value(t, r.errors[0].actual, "string")
	}

	// String slicing: valid in jq, invalid in JSONPath; integer slicing invalid in both.
	{
		r := check_jq_against_desc(t, `.label[0:2]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "jq allows slicing strings")
	}
	{
		r := check_jp_against_desc(t, `$.label[0:2]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "jsonpath does not slice strings")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Wrong_Type)
		testing.expect_value(t, r.errors[0].expected, "array")
	}
	{
		r := check_jq_against_desc(t, `.count[0:2]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "jq cannot slice integer")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Wrong_Type)
	}
	{
		r := check_jp_against_desc(t, `$.items[0:2].titl`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "jsonpath slice advances into element schema")
		testing.expect_value(t, r.errors[0].suggestion, "title")
	}

	// Wrong-type index/iterate checks.
	{
		r := check_jq_against_desc(t, `.label[0]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "cannot index string with integer")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Wrong_Type)
	}
	{
		r := check_jq_against_desc(t, `.count[]`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "cannot iterate integer")
		testing.expect_value(t, r.errors[0].kind, engine.Filter_Error_Kind.Wrong_Type)
		testing.expect_value(t, r.errors[0].expected, "array or object")
	}
}

@(test)
check_filter_refs_cycles_and_combinators :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Cyclic $ref linked list.
	cyclic := compile_json_schema(t, `{
		"$defs": {
			"node": {
				"type": "object",
				"properties": {
					"val": {"type": "integer"},
					"next": {"anyOf": [{"$ref": "#/$defs/node"}, {"type": "null"}]}
				},
				"additionalProperties": false
			}
		},
		"$ref": "#/$defs/node"
	}`)
	defer schema.destroy(cyclic)

	{
		r := check_jq_against_desc(t, `.next.next.next.val`, cyclic.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "recursive $ref valid chain should pass")
	}
	{
		r := check_jq_against_desc(t, `.next.next.vla`, cyclic.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "recursive $ref typo should fail")
		testing.expect_value(t, r.errors[0].path, ".next.next.vla")
		testing.expect_value(t, r.errors[0].suggestion, "val")
	}

	// oneOf / anyOf union: accept if ANY branch accepts, refuse only when NO branch accepts.
	union_sc := compile_json_schema(t, `{
		"oneOf": [
			{
				"type": "object",
				"properties": {"kind": {"const": "a"}, "alpha": {"type": "string"}},
				"additionalProperties": false
			},
			{
				"type": "object",
				"properties": {"kind": {"const": "b"}, "beta": {"type": "integer"}},
				"additionalProperties": false
			}
		]
	}`)
	defer schema.destroy(union_sc)

	{
		r := check_jq_against_desc(t, `.alpha, .beta`, union_sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "members valid in either oneOf branch must pass")
	}
	{
		r := check_jq_against_desc(t, `.alhpa`, union_sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "member valid in no oneOf branch must fail")
		testing.expect_value(t, r.errors[0].suggestion, "alpha")
	}

	// allOf + unevaluatedProperties: false.
	all_of_sc := compile_json_schema(t, `{
		"type": "object",
		"allOf": [
			{"properties": {"first": {"type": "string"}}},
			{"properties": {"second": {"type": "integer"}}}
		],
		"unevaluatedProperties": false
	}`)
	defer schema.destroy(all_of_sc)

	{
		r := check_jq_against_desc(t, `.first, .second`, all_of_sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "allOf properties evaluated across branches must pass")
	}
	{
		r := check_jq_against_desc(t, `.secnod`, all_of_sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "unevaluated property must fail")
		testing.expect_value(t, r.errors[0].suggestion, "second")
	}

	// Bounded budget degrades cleanly without false positives.
	{
		r := check_jq_against_desc(t, `.next.next.next.vla`, cyclic.description, {max_steps = 2})
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid && r.truncated, "budget exhaustion must degrade without false positive")
	}
}

@(test)
check_filter_jq_and_jsonpath_constructs_and_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sc := compile_json_schema(t, `{
		"type": "object",
		"properties": {
			"user": {
				"type": "object",
				"properties": {
					"name": {"type": "string"},
					"score": {"type": "integer"}
				},
				"additionalProperties": false
			},
			"items": {
				"type": "array",
				"items": {
					"type": "object",
					"properties": {
						"a": {"type": "integer"},
						"b": {"type": "integer"},
						"c": {"type": "integer"},
						"d": {"type": "integer"},
						"e": {"type": "integer"},
						"price": {"type": "number"},
						"qty": {"type": "integer"}
					},
					"additionalProperties": false
				}
			}
		},
		"additionalProperties": false
	}`)
	defer schema.destroy(sc)

	// Whole-op jq queries that drop demand paths in `jq.analyze` still catch typos.
	for bad_q in ([]string{
		`select(.usre == 1)`,
		`{a: .usre, b: .}`,
		`.usre.name + .`,
		`.user as $u | $u.nmae`,
		`def get_u: .user; get_u | .nmae`,
		`.items | map(.prcie)`,
		`.items | sort_by(.prcie)`,
		`.items[] | select(.prcie > 10) | .qty`,
		`.total = .usre`,
		`.extra //= .usre`,
		`.count += .usre`,
		`.a[.usre] = 1`,
		`del(.user[.usre])`,
		`.user as $u | .x |= $u.nmae`,
		`if .user then .user.nmae else .user.name end`,
	}) {
		r := check_jq_against_desc(t, bad_q, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, !r.valid, "expected jq filter %q to fail", bad_q)
	}

	// Guarded/optional accesses, del, auto-vivifying/compound updates, Kind_Filter, type guards, and constructed outputs must never false-positive.
	for ok_q in ([]string{
		`.maybe_missing?`,
		`try .usre`,
		`(.usre.name)?`,
		`try .usre catch "none"`,
		`has("maybe_missing")`,
		`{foo: 1} | .foo`,
		`[1, 2] | .[0]`,
		`[1, 2] | .[2:]`,
		`del(.deprecated)`,
		`del(.user.deprecated)`,
		`.total = .user.score + 1`,
		`.meta.version = "1"`,
		`.extra //= "default"`,
		`.count += 1`,
		`.new |= 42`,
		`.items[] | .total = .price * .qty`,
		`def first_or_self: (arrays | .[0]) // .; first_or_self`,
		`if type == "array" then .[0] else . end`,
		`if type == "object" then .user.name else .[0] end`,
		`select(type == "array") | .[0]`,
		`if has("extra") then .extra else "none" end`,
		`to_entries | from_entries`,
		`with_entries(.key)`,
		`walk(if type == "object" then . else . end)`,
	}) {
		r := check_jq_against_desc(t, ok_q, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, r.valid, "expected jq filter %q to pass without false positive", ok_q)
	}

	// JSONPath filter predicates, wide fanout, and descendant segments.
	for bad_jp in ([]string{
		`$.items[?@.prcie > 5]`,
		`$.items[*]['a','b','c','d','e','prcie']`,
		`$.usre..name`,
	}) {
		r := check_jp_against_desc(t, bad_jp, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, !r.valid, "expected jsonpath %q to fail", bad_jp)
	}
	{
		r := check_jp_against_desc(t, `$..anything`, sc.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "root descendant $..anything must not false-positive")
	}
}

@(test)
check_filter_sql_ddl_and_input_shapes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// SQL DDL schema.
	sql_src := `CREATE TABLE users (
		id INTEGER PRIMARY KEY,
		email TEXT NOT NULL,
		age INTEGER
	);`
	desc, derr := ddl.compile_description(transmute([]u8)sql_src)
	testing.expect_value(t, derr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&desc)

	{
		r := check_jq_against_desc(t, `select(.age > 18) | .email`, &desc)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "valid SQL DDL columns should pass")
	}
	{
		r := check_jq_against_desc(t, `.emial`, &desc)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "typo against SQL DDL should fail")
		testing.expect_value(t, r.errors[0].suggestion, "email")
	}
	{
		r := check_jp_against_desc(t, `$.emial`, &desc)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "jsonpath typo against SQL DDL should fail")
		testing.expect_value(t, r.errors[0].path, "$.emial")
		testing.expect_value(t, r.errors[0].suggestion, "email")
	}

	// CSV / DSV table schema (`cells = true`, `--no-header`, `--infer`, `-s`, `-R`, `-n`).
	csv_table := compile_json_schema(t, `{
		"type": "array",
		"items": {
			"type": "object",
			"properties": {
				"id": {"type": "integer"},
				"name": {"type": "string"}
			},
			"additionalProperties": false
		}
	}`)
	defer schema.destroy(csv_table)

	{
		r := check_jq_against_desc(t, `.name`, csv_table.description, {cells = true})
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, r.valid, "CSV cells unwraps root array to row object")
	}
	{
		r := check_jq_against_desc(t, `.nmae`, csv_table.description, {cells = true})
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid, "CSV row typo should fail")
		testing.expect_value(t, r.errors[0].suggestion, "name")
	}
	{
		// Without `--infer`, CSV cells are strings, so jq string slicing `.id[0:2]` passes; with `--infer` it fails.
		r1 := check_jq_against_desc(t, `.id[0:2]`, csv_table.description, {cells = true, infer = false})
		defer engine.filter_check_result_destroy(&r1)
		testing.expect(t, r1.valid, "CSV cell without --infer is string (sliceable in jq)")

		r2 := check_jq_against_desc(t, `.id[0:2]`, csv_table.description, {cells = true, infer = true})
		defer engine.filter_check_result_destroy(&r2)
		testing.expect(t, !r2.valid, "CSV integer cell with --infer is not sliceable")
	}
	{
		// `--from csv --no-header` treats each row as an array of cells.
		r_ok := check_jq_against_desc(t, `.[0]`, csv_table.description, {cells = true, no_header = true})
		defer engine.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid, "no-header CSV row accepts index")

		r_bad := check_jq_against_desc(t, `.name`, csv_table.description, {cells = true, no_header = true})
		defer engine.filter_check_result_destroy(&r_bad)
		testing.expect(t, !r_bad.valid, "no-header CSV row rejects object member access")
	}
	{
		// `-s` (`slurp`) wraps root schema as array.
		r_ok := check_jq_against_desc(t, `.[0].email`, &desc, {slurp = true})
		defer engine.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid, "slurp wraps row object in array")

		r_bad_root := check_jq_against_desc(t, `.email`, &desc, {slurp = true})
		defer engine.filter_check_result_destroy(&r_bad_root)
		testing.expect(t, !r_bad_root.valid, "slurp root is array, not object")

		r_bad_typo := check_jq_against_desc(t, `.[0].emial`, &desc, {slurp = true})
		defer engine.filter_check_result_destroy(&r_bad_typo)
		testing.expect(t, !r_bad_typo.valid && r_bad_typo.errors[0].suggestion == "email", "slurp checks inner element")
	}
	{
		// `-R` (`raw_input`) root is string.
		r_ok := check_jq_against_desc(t, `.[0:4]`, &desc, {raw_input = true})
		defer engine.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid, "raw_input root is string")

		r_bad := check_jq_against_desc(t, `.email`, &desc, {raw_input = true})
		defer engine.filter_check_result_destroy(&r_bad)
		testing.expect(t, !r_bad.valid && r_bad.errors[0].actual == "string", "raw_input rejects object member access")
	}
	{
		// `-n` (`null_input`) root is null.
		r_ok := check_jq_against_desc(t, `{a: 1} | .a`, &desc, {null_input = true})
		defer engine.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid, "null_input allows constructed values")

		r_bad := check_jq_against_desc(t, `.email`, &desc, {null_input = true})
		defer engine.filter_check_result_destroy(&r_bad)
		testing.expect(t, !r_bad.valid && r_bad.errors[0].actual == "null", "null_input rejects root member access")
	}
}

@(test)
check_filter_stury_facade :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sc, serr := stury.schema_compile(transmute([]u8)string(`{
		"type": "object",
		"properties": {"name": {"type": "string"}},
		"additionalProperties": false
	}`))
	testing.expect_value(t, serr.kind, schema.Error_Kind.None)
	defer stury.destroy(sc)

	jqp, jqerrs := stury.jq_compile(`.nmae`)
	testing.expect_value(t, len(jqerrs), 0)
	defer stury.destroy(jqp)

	r1, e1 := stury.check_jq_filter(jqp, sc)
	testing.expect_value(t, e1, nil)
	defer stury.destroy(&r1)
	testing.expect(t, !r1.valid && len(r1.errors) == 1 && r1.errors[0].suggestion == "name", "stury.check_jq_filter catches typo")

	jpp, jperr := stury.jsonpath_compile(`$.nmae`)
	testing.expect_value(t, jperr.kind, query.Compile_Error_Kind.None)
	defer stury.destroy(jpp)

	r2, e2 := stury.check_jsonpath_filter(jpp, sc)
	testing.expect_value(t, e2, nil)
	defer stury.destroy(&r2)
	testing.expect(t, !r2.valid && len(r2.errors) == 1 && r2.errors[0].suggestion == "name", "stury.check_jsonpath_filter catches typo")

	// Path depth truncation propagates `truncated = true` cleanly without false positives.
	open_sc, oserr := stury.schema_compile(transmute([]u8)string(`{"type": "object"}`))
	testing.expect_value(t, oserr.kind, schema.Error_Kind.None)
	defer stury.destroy(open_sc)
	deep_jq, djq_errs := stury.jq_compile(`.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a.a`)
	testing.expect_value(t, len(djq_errs), 0)
	defer stury.destroy(deep_jq)
	r5, e5 := stury.check_jq_filter(deep_jq, open_sc)
	testing.expect_value(t, e5, nil)
	defer stury.destroy(&r5)
	testing.expect(t, r5.valid && r5.truncated, "exceeding static depth cap sets truncated without false positive")
}

@(test)
check_filter_prefix_false_and_tuple_bounds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Root Draft 2020-12 prefixItems with false slot: [0] ok, [1], [2], [-2] rejected, [-1] ok.
	s_root := `{"type": "array", "prefixItems": [{"type": "string"}, false]}`
	sc_root, err_root := stury.schema_compile(transmute([]u8)string(s_root))
	testing.expect_value(t, err_root.kind, schema.Error_Kind.None)
	defer stury.destroy(sc_root)

	for ok_jq in ([?]string{`.[0]`, `.[-1]`}) {
		r := check_jq_against_desc(t, ok_jq, sc_root.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, r.valid, "expected valid for %s", ok_jq)
	}
	for bad_jq in ([?]string{`.[1]`, `.[2]`, `.[-2]`}) {
		r := check_jq_against_desc(t, bad_jq, sc_root.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, !r.valid && r.errors[0].kind == .Index_Out_Of_Bounds, "expected OOB for jq %s, got valid=%v errs=%v", bad_jq, r.valid, r.errors)
	}
	for ok_jp in ([?]string{`$[0]`, `$[-1]`}) {
		r := check_jp_against_desc(t, ok_jp, sc_root.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, r.valid, "expected valid for jsonpath %s", ok_jp)
	}
	for bad_jp in ([?]string{`$[1]`, `$[2]`, `$[-2]`}) {
		r := check_jp_against_desc(t, bad_jp, sc_root.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, !r.valid && r.errors[0].kind == .Index_Out_Of_Bounds, "expected OOB for jsonpath %s, got valid=%v errs=%v", bad_jp, r.valid, r.errors)
	}

	// Nested prefixItems + items: false, unevaluatedItems: false, maxItems, and Draft-07 tuple items + additionalItems: false.
	s_nested := `{
		"type": "object",
		"properties": {
			"pfalse": {"type": "array", "prefixItems": [{"type": "string"}, false]},
			"pclosed": {"type": "array", "prefixItems": [{"type": "string"}], "items": false},
			"puneval": {"type": "array", "prefixItems": [{"type": "string"}], "unevaluatedItems": false},
			"pmax": {"type": "array", "maxItems": 1}
		}
	}`
	sc_n, err_n := stury.schema_compile(transmute([]u8)string(s_nested))
	testing.expect_value(t, err_n.kind, schema.Error_Kind.None)
	defer stury.destroy(sc_n)
	for bad in ([?]string{`.pfalse[1]`, `.pfalse[2]`, `.pfalse[-2]`, `.pclosed[1]`, `.pclosed[-2]`, `.puneval[1]`, `.puneval[-2]`, `.pmax[1]`, `.pmax[-2]`}) {
		r := check_jq_against_desc(t, bad, sc_n.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, !r.valid && r.errors[0].kind == .Index_Out_Of_Bounds, "expected OOB for %s", bad)
	}
	for bad_jp in ([?]string{`$.pfalse[1]`, `$.pfalse[-2]`, `$.pclosed[1]`, `$.pclosed[-2]`, `$.puneval[1]`, `$.puneval[-2]`, `$.pmax[1]`, `$.pmax[-2]`}) {
		r := check_jp_against_desc(t, bad_jp, sc_n.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expectf(t, !r.valid && r.errors[0].kind == .Index_Out_Of_Bounds, "expected OOB for %s", bad_jp)
	}

	s_d7 := `{
		"$schema": "http://json-schema.org/draft-07/schema#",
		"type": "array",
		"items": [{"type": "string"}, {"type": "integer"}],
		"additionalItems": false
	}`
	sc_d7, err_d7 := stury.schema_compile(transmute([]u8)string(s_d7))
	testing.expect_value(t, err_d7.kind, schema.Error_Kind.None)
	defer stury.destroy(sc_d7)
	{
		r := check_jq_against_desc(t, `.[2]`, sc_d7.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid && r.errors[0].kind == .Index_Out_Of_Bounds)
	}
	{
		r := check_jp_against_desc(t, `$[-3]`, sc_d7.description)
		defer engine.filter_check_result_destroy(&r)
		testing.expect(t, !r.valid && r.errors[0].kind == .Index_Out_Of_Bounds)
	}
}
