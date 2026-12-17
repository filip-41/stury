package engine_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:engine"
import "stury:host"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"
import "stury:formats/toml"
import "stury:formats/xml"

@(private = "file")
plan_for :: proc(t: ^testing.T, src: string, opts := jq.Analyze_Options{}) -> (^jq.Program, jq.Plan) {
	prog, errs := jq.compile(src)
	testing.expectf(t, len(errs) == 0, "compile %q failed: %v", src, errs)
	return prog, jq.analyze(prog, opts)
}

@(test)
route_decisions_all_kinds_and_whys :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Edit / fmt / in_place always forces `.Whole` with `.Edit_Needs_Layout` and `keep_facts = true`.
	{
		prog, plan := plan_for(t, `.user.name`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {edit = true, runner = runner})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, dec.primary_why, engine.Route_Why.Edit_Needs_Layout)
		testing.expect(t, dec.keep_facts)
		testing.expect(t, .Edit_Needs_Layout in dec.whys)
	}

	// 2. Explicit force_whole / slurp / raw / null overrides.
	{
		prog, plan := plan_for(t, `{a: .x}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		df := engine.decide(&plan.contract, json.Spec.Json, .Single, {force_whole = true})
		testing.expect_value(t, df.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, df.primary_why, engine.Route_Why.Force_Whole)

		ds := engine.decide(&plan.contract, json.Spec.Json, .Lines, {slurp = true})
		testing.expect_value(t, ds.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, ds.primary_why, engine.Route_Why.Slurp_Whole)

		dr := engine.decide(&plan.contract, json.Spec.Json, .Lines, {raw_input = true})
		testing.expect_value(t, dr.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, dr.primary_why, engine.Route_Why.Raw_Lines)

		dn := engine.decide(&plan.contract, json.Spec.Json, .Single, {null_input = true})
		testing.expect_value(t, dn.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, dn.primary_why, engine.Route_Why.Demand_None)
		testing.expect(t, .Demand_None in dn.whys)

		// XML Clark notation in a conditional filter must fall back to `.Whole` (not `.Conditional_Whole`),
		// and a partial XML Clark projection falls back to `.Whole` with `.Format_No_Scan` in `whys`.
		xp, xpl := plan_for(t, `select(.["{http://example.com}a"] == 1)`)
		defer jq.destroy_program(xp)
		defer jq.destroy_plan(&xpl)
		xd := engine.decide(&xpl.contract, xml.Spec.Xml, .Single)
		testing.expect_value(t, xd.kind, engine.Route_Kind.Whole)

		xp2, xpl2 := plan_for(t, `.["{http://example.com}a"]`)
		defer jq.destroy_program(xp2)
		defer jq.destroy_plan(&xpl2)
		xd2 := engine.decide(&xpl2.contract, xml.Spec.Xml, .Single)
		testing.expect_value(t, xd2.kind, engine.Route_Kind.Whole)
		testing.expect(t, .Format_No_Scan in xd2.whys)

		// `force_whole = true` on framed inputs keeps framed record iteration while forcing whole per-record build.
		df_lines := engine.decide(&plan.contract, json.Spec.Json, .Lines, {force_whole = true, runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, df_lines.kind, engine.Route_Kind.Records_Parallel)
		testing.expect_value(t, df_lines.demand_mode, query.Demand_Mode.Whole)
		testing.expect(t, .Force_Whole in df_lines.whys)
	}

	// 3. TOML forces `.Whole` with `.Format_No_Scan`.
	{
		prog, plan := plan_for(t, `.pkg.name`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, toml.Spec.Toml_1_0, .Single, {comments_out = true})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, dec.primary_why, engine.Route_Why.Format_No_Scan)
		testing.expect(t, .Format_No_Scan in dec.whys)
		testing.expect(t, .Facts_Need_Whole in dec.whys)
	}

	// 4. All_Unbounded (`.[]`) forces `.Whole` with `.All_Unbounded`.
	{
		prog, plan := plan_for(t, `.[]`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, dec.primary_why, engine.Route_Why.All_Unbounded)
		testing.expect(t, .All_Unbounded in dec.whys)
	}

	// 5. Partial non-projection query (arithmetic) selects `.Scan`; `--where` and `comments_out` stay `.Scan`.
	{
		prog, plan := plan_for(t, `.a + .b`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d1 := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d1.kind, engine.Route_Kind.Scan)
		testing.expect_value(t, d1.primary_why, engine.Route_Why.Partial_Demand)
		testing.expect(t, !d1.keep_facts)

		d2 := engine.decide(&plan.contract, json.Spec.Jsonc, .Single, {comments_out = true})
		testing.expect_value(t, d2.kind, engine.Route_Kind.Scan)
		testing.expect_value(t, d2.primary_why, engine.Route_Why.Facts_Need_Scan)
		testing.expect(t, d2.keep_facts)

		d3 := engine.decide(&plan.contract, json.Spec.Json, .Single, {where_mode = true})
		testing.expect_value(t, d3.kind, engine.Route_Kind.Scan)
		testing.expect(t, d3.keep_origins)
		testing.expect(t, .Where_Needs_Evaluator in d3.whys)
	}

	// 6. Hint 2 (`Projection_Direct`): hits on JSON/DSV/CBOR, falls back when `where_mode`, `comments_out`, `xml` (`groups_dups`), or `serial != {}`.
	{
		prog, plan := plan_for(t, `{a: .x, b: .y}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_json := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d_json.kind, engine.Route_Kind.Projection_Direct)
		testing.expect_value(t, d_json.primary_why, engine.Route_Why.Projection_Direct_Hit)

		d_csv := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_csv.kind, engine.Route_Kind.Projection_Direct)

		d_where := engine.decide(&plan.contract, json.Spec.Json, .Single, {where_mode = true})
		testing.expect_value(t, d_where.kind, engine.Route_Kind.Scan)
		testing.expect(t, .Where_Needs_Evaluator in d_where.whys)

		d_xml := engine.decide(&plan.contract, xml.Spec.Xml, .Single)
		testing.expect_value(t, d_xml.kind, engine.Route_Kind.Scan)

		d_facts := engine.decide(&plan.contract, json.Spec.Jsonc, .Single, {facts = true})
		testing.expect_value(t, d_facts.kind, engine.Route_Kind.Scan)
	}

	// 7. Hint 3 (`Conditional_Whole`): hits cleanly, blocked by `serial` and TOML.
	{
		prog, plan := plan_for(t, `select(.status == "ok")`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_hit := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner})
		testing.expect_value(t, d_hit.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, d_hit.primary_why, engine.Route_Why.Conditional_Whole_Hit)

		d_toml := engine.decide(&plan.contract, toml.Spec.Toml_1_0, .Single)
		testing.expect_value(t, d_toml.kind, engine.Route_Kind.Whole)
	}
	{
		prog, plan := plan_for(t, `def f: .; if (input_filename | length) > 0 then select(.a == 1) else select(.a == 1) end`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		// Any serial property forces serial execution even for framed inputs.
		prog_s, plan_s := plan_for(t, `debug | .a`)
		defer jq.destroy_program(prog_s)
		defer jq.destroy_plan(&plan_s)

		d_ser := engine.decide(&plan_s.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_ser.kind, engine.Route_Kind.Records_Serial)
		testing.expect(t, !d_ser.parallel)
		testing.expect(t, .Serial_Program in d_ser.whys)
		testing.expect(t, .Records_Framing in d_ser.whys)
	}

	// 8. `Records_Serial` vs `Records_Parallel` (and `Input_Too_Small` when `RECORDS_PARALLEL_FROM > 0`).
	{
		prog, plan := plan_for(t, `.x + 1`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_par := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_par.kind, engine.Route_Kind.Records_Parallel)
		testing.expect(t, d_par.parallel)
		testing.expect_value(t, d_par.primary_why, engine.Route_Why.Parallel_Worker_Pool)

		d_no_runner := engine.decide(&plan.contract, json.Spec.Json, .Lines, {input_bytes = 1 << 20})
		testing.expect_value(t, d_no_runner.kind, engine.Route_Kind.Records_Serial)
		testing.expect(t, .No_Runner in d_no_runner.whys)

		d_cbor := engine.decide(&plan.contract, cbor.Spec.Cbor, .Concatenated, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_cbor.kind, engine.Route_Kind.Records_Serial)

		when engine.RECORDS_PARALLEL_FROM > 0 {
			d_small := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = 16})
			testing.expect_value(t, d_small.kind, engine.Route_Kind.Records_Serial)
			testing.expect(t, .Input_Too_Small in d_small.whys)
		}
	}

	// 9. Hint 1 (`Spine_Parallel`) on JSON array elements with pool; falls back to `.Scan` without pool.
	{
		prog, plan := plan_for(t, `.items[] | .id`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_sp := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_sp.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect(t, d_sp.parallel)
		testing.expect_value(t, d_sp.primary_why, engine.Route_Why.Spine_Split_Hit)

		d_no_pool := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d_no_pool.kind, engine.Route_Kind.Scan)
	}

	// 10. `Files_Parallel`: multi-file fan-out when `file_count > 1`, `runner != nil`, and `!serial`.
	{
		prog, plan := plan_for(t, `.id`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_mf := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, file_count = 4})
		testing.expect_value(t, d_mf.kind, engine.Route_Kind.Files_Parallel)
		testing.expect_value(t, d_mf.primary_why, engine.Route_Why.Many_Files)

		prog_ser, plan_ser := plan_for(t, `halt`)
		defer jq.destroy_program(prog_ser)
		defer jq.destroy_plan(&plan_ser)
		d_mf_ser := engine.decide(&plan_ser.contract, json.Spec.Json, .Single, {runner = runner, file_count = 4})
		testing.expect(t, d_mf_ser.kind != .Files_Parallel)
		testing.expect(t, .Serial_Program in d_mf_ser.whys)
	}
}

@(test)
explain_output_determinism_and_contents :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, plan := plan_for(t, `{a: .x, b: .y}`)
	defer jq.destroy_program(prog)
	defer jq.destroy_plan(&plan)

	dec := engine.decide(&plan.contract, json.Spec.Jsonc, .Lines, {comments_out = true})
	txt1 := engine.explain(&plan.contract, &dec)
	defer delete(txt1)
	txt2 := engine.explain(&plan.contract, &dec)
	defer delete(txt2)

	testing.expect_value(t, txt1, txt2)
	testing.expect(t, strings.contains(txt1, "format: JSON with comments (jsonc), framing: lines"))
	testing.expect(t, strings.contains(txt1, "route: records_serial"))
	testing.expect(t, strings.contains(txt1, "why: "))
	testing.expect(t, strings.contains(txt1, "facts=yes"))
	testing.expect(t, strings.contains(txt1, "output comments/facts keep facts along scanned paths"))
	testing.expect_value(t, engine.plan_pin_of(&engine.Decision{kind = .Projection_Direct}).route, "projection_direct")
}

@(test)
explain_plan_lists_main_and_aux_demands :: proc(t: ^testing.T) {
	testkit.deadline(t)

	p := query.Plan{allocator = context.allocator}
	p.main = query.finalize_source_demand({{steps = {tape.Name("id")}, grain = .Whole}}, false, context.allocator)
	defer query.destroy_plan(&p)
	d := engine.decide(&p, json.Spec.Json, .Single)
	single := engine.explain(&p, &d)
	defer delete(single)
	testing.expect(t, strings.contains(single, "source main: partial [.id]"))
	testing.expect(t, !strings.contains(single, "aux "))

	aux := query.finalize_source_demand({{steps = {tape.All{}, tape.Name("name")}, grain = .Whole}}, false, context.allocator)
	entries := []query.Named_Demand{{name = "users", demand = aux}, {name = "cfg", demand = query.whole_demand(false, .Whole_Op)}}
	testing.expect_value(t, query.set_aux_demands(&p, entries), nil)
	multi := engine.explain(&p, &d)
	defer delete(multi)
	testing.expect(t, strings.contains(multi, "aux users: partial [[].name]"))
	testing.expect(t, strings.contains(multi, "aux cfg: whole (whole-value operation)"))
}

@(test)
route_dups_where_facts_and_serial_eval_ctx :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `dups == .All` forces `.Whole` on JSON single & `.Whole` demand on NDJSON (no Scan / Hint 1/2/3).
	{
		prog, plan := plan_for(t, `{a: .x}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_all := engine.decide(&plan.contract, json.Spec.Json, .Single, {dups = .All})
		testing.expect_value(t, d_all.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, d_all.primary_why, engine.Route_Why.Dups_Need_Build)
		testing.expect(t, .Dups_Need_Build in d_all.whys)

		d_ref := engine.decide(&plan.contract, json.Spec.Json, .Single, {dups = .Refuse})
		testing.expect_value(t, d_ref.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, d_ref.primary_why, engine.Route_Why.Dups_Need_Build)

		d_lines_ref := engine.decide(&plan.contract, json.Spec.Json, .Lines, {dups = .Refuse, runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_lines_ref.kind, engine.Route_Kind.Records_Parallel)
		testing.expect_value(t, d_lines_ref.demand_mode, query.Demand_Mode.Whole)
		testing.expect(t, .Dups_Need_Build in d_lines_ref.whys)

		d_bad := engine.decide(&plan.contract, nil, .Single)
		testing.expect_value(t, d_bad.kind, engine.Route_Kind.Unsupported)
		testing.expect_value(t, d_bad.primary_why, engine.Route_Why.Unknown_Spec)
		eres := engine.execute(&plan.contract, &d_bad, transmute([]u8)string(`{}`))
		testing.expect_value(t, eres.err, engine.Exec_Error.Unsupported)

		// CSV has `.Names_Ahead` so `dups == .Refuse` stays `.Projection_Direct`,
		// whereas `dups == .All` forces `.Whole` (since DSV `records_scan` refuses `.All`).
		d_csv_ref := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {dups = .Refuse})
		testing.expect_value(t, d_csv_ref.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, .Dups_Need_Build not_in d_csv_ref.whys)

		d_csv_all := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {dups = .All})
		testing.expect_value(t, d_csv_all.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, d_csv_all.demand_mode, query.Demand_Mode.Whole)
		testing.expect_value(t, d_csv_all.primary_why, engine.Route_Why.Dups_Need_Build)
	}

	// 2. Hint 3 (`Conditional_Whole`) is blocked by `where_mode`, `comments_out`, `facts`, and `dups == .All`.
	{
		prog, plan := plan_for(t, `select(.status == "ok")`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		for ro in ([?]engine.Route_Options{{where_mode = true}, {comments_out = true}, {facts = true}, {dups = .All}}) {
			d := engine.decide(&plan.contract, json.Spec.Json, .Single, ro)
			testing.expect_value(t, d.kind, engine.Route_Kind.Whole)
		}
	}

	// 3. `serial_eval_ctx = true` disables parallel routes cleanly and records `.Eval_Ctx_Serial` in `--explain`.
	{
		prog, plan := plan_for(t, `.x + 1`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_recs := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = 1 << 20, serial_eval_ctx = true})
		testing.expect_value(t, d_recs.kind, engine.Route_Kind.Records_Serial)
		testing.expect(t, !d_recs.parallel)
		testing.expect_value(t, d_recs.primary_why, engine.Route_Why.Eval_Ctx_Serial)

		exp := engine.explain(&plan.contract, &d_recs)
		defer delete(exp)
		testing.expect(t, strings.contains(exp, "unsynchronized evaluation context requires serial execution"))

		d_files := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, file_count = 4, serial_eval_ctx = true})
		testing.expect(t, d_files.kind != .Files_Parallel)
		testing.expect(t, .Eval_Ctx_Serial in d_files.whys)
	}
}

@(test)
plan_pin_json_roundtrip_and_comparison :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Canonical JSON determinism & roundtrip across routes.
	{
		prog, plan := plan_for(t, `{a: .x, b: .y}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		j1 := engine.explain_pin_json(&dec)
		defer delete(j1)
		j2 := engine.explain_pin_json(&dec)
		defer delete(j2)
		testing.expect_value(t, j1, j2)
		testing.expect_value(
			t,
			j1,
			"{\"route\":\"projection_direct\",\"framing\":\"single\",\"parallel\":false,\"hint\":\"projection_direct\",\"demand_kind\":\"partial\",\"format\":\"json\"}\n",
		)

		parsed, ok := engine.parse_plan_pin_json(j1)
		testing.expect(t, ok, j1)
		defer engine.destroy_plan_pin(&parsed)
		testing.expect(t, engine.compare_plan_pin(parsed, engine.plan_pin_of(&dec)))
	}

	// 2. Parallel spine split pin & diff detection when downgraded to serial scan or whole.
	{
		prog, plan := plan_for(t, `.items[] | .id`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		dec_par := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20})
		pin_json := engine.explain_pin_json(&dec_par)
		defer delete(pin_json)
		testing.expect(t, strings.contains(pin_json, `"route":"spine_parallel"`), pin_json)
		testing.expect(t, strings.contains(pin_json, `"parallel":true`), pin_json)
		testing.expect(t, strings.contains(pin_json, `"hint":"spine_split"`), pin_json)

		expected, pok := engine.parse_plan_pin_json(pin_json)
		testing.expect(t, pok)
		defer engine.destroy_plan_pin(&expected)

		dec_ser := engine.decide(&plan.contract, json.Spec.Json, .Single)
		diff_sb := strings.builder_make()
		defer strings.builder_destroy(&diff_sb)
		matched := engine.compare_plan_pin(expected, engine.plan_pin_of(&dec_ser), &diff_sb)
		testing.expect(t, !matched)
		diff_txt := strings.to_string(diff_sb)
		testing.expect(t, strings.contains(diff_txt, "expected route spine_parallel, got scan"), diff_txt)
		testing.expect(t, strings.contains(diff_txt, "expected parallel true, got false"), diff_txt)
		testing.expect(t, strings.contains(diff_txt, "expected hint spine_split, got none"), diff_txt)
	}

	// 3. Reordered keys and whitespace parse cleanly; missing fields / bad JSON are rejected.
	{
		reordered := "{\n  \"format\": \"toml\",\n  \"demand_kind\": \"whole\",\n  \"hint\": \"none\",\n  \"parallel\": false,\n  \"framing\": \"single\",\n  \"route\": \"whole\"\n}\n"
		pin, ok := engine.parse_plan_pin_json(reordered)
		testing.expect(t, ok)
		defer engine.destroy_plan_pin(&pin)
		testing.expect_value(t, pin.route, "whole")
		testing.expect_value(t, pin.format, "toml")
		testing.expect_value(t, pin.demand_kind, "whole")

		for bad in ([]string{
			"",
			"{}",
			`{"route":"whole"}`,
			`{"route":"whole","framing":"single","parallel":"false","hint":"none","demand_kind":"whole","format":"json"}`,
			`{"route":"whole","framing":"single","parallel":false,"hint":"none","demand_kind":"whole","format":"json","extra":"x"}`,
			`{"route":"whole","framing":"single","parallel":false,"hint":"none","demand_kind":"whole","format":"json"} trailing`,
			`{"route":"whole","framing":"single","parallel":false,"hint":"none","demand_kind":"whole","format":"\u00ZZ"}`,
			`{"route":"whole","framing":"single","parallel":false,"hint":"none","demand_kind":"whole","format":"\uD800"}`,
			`{"route":"whole","framing":"single","parallel":false,"hint":"none","demand_kind":"whole","format":"\uDC00"}`,
		}) {
			bp, bok := engine.parse_plan_pin_json(bad)
			engine.destroy_plan_pin(&bp)
			testing.expect(t, !bok, bad)
		}
	}

	// 4. `\uXXXX` escapes (including control byte `\u001f` emitted by `explain_pin_json` and UTF-16 surrogate pairs) round-trip cleanly.
	{
		dec := engine.Decision{
			kind        = .Whole,
			framing     = .Single,
			demand_mode = .Whole,
			entry       = {name = "f\x1fx"},
		}
		j := engine.explain_pin_json(&dec)
		defer delete(j)
		testing.expect(t, strings.contains(j, `"format":"f\u001fx"`), j)

		parsed, ok := engine.parse_plan_pin_json(j)
		testing.expect(t, ok, j)
		defer engine.destroy_plan_pin(&parsed)
		testing.expect(t, engine.compare_plan_pin(parsed, engine.plan_pin_of(&dec)))
		testing.expect_value(t, parsed.format, "f\x1fx")

		sur := `{"route":"whole","framing":"single","parallel":false,"hint":"none","demand_kind":"whole","format":"\u00e9\uD83D\uDE00"}`
		sp, sok := engine.parse_plan_pin_json(sur)
		testing.expect(t, sok)
		defer engine.destroy_plan_pin(&sp)
		testing.expect_value(t, sp.format, "é😀")
	}
}

@(test)
route_projection_direct_parallel_and_length_each :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	{
		prog, plan := plan_for(t, `.id`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_par := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_par.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, d_par.parallel)
		testing.expect(t, .Parallel_Worker_Pool in d_par.whys)

		d_seq := engine.decide(&plan.contract, json.Spec.Json, .Seq, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_seq.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, d_seq.parallel)

		d_single := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_single.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, !d_single.parallel)

		d_serial_ctx := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = 1 << 20, serial_eval_ctx = true})
		testing.expect_value(t, d_serial_ctx.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, !d_serial_ctx.parallel)

		d_csv := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_csv.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, d_csv.parallel)
		testing.expect(t, .Parallel_Worker_Pool in d_csv.whys)

		d_csv_ser := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = 1 << 20, serial_eval_ctx = true})
		testing.expect_value(t, d_csv_ser.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, !d_csv_ser.parallel)
	}

	{
		prog, plan := plan_for(t, `[.items[].msg | splits(" +")] | length`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_len := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_len.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect(t, d_len.parallel)
	}

	{
		prog, plan := plan_for(t, `reduce .items[] as $x (0; . + $x.id)`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		testing.expect_value(t, plan.hints.split.kind, query.Split_Kind.Reduce)
		d_red := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20})
		testing.expect_value(t, d_red.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect_value(t, d_red.primary_why, engine.Route_Why.Spine_Split_Hit)
		testing.expect(t, d_red.parallel)

		d_no_pool := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d_no_pool.kind, engine.Route_Kind.Scan)
	}
}

// A slice's limit is printed, and a name that is no identifier is quoted as a string.
@(test)
explain_prints_slice_limits_and_quotes_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p := query.Plan{allocator = context.allocator}
	p.main = query.finalize_source_demand({{steps = {tape.Name("a b"), tape.Slice{lo = 1, hi = 9, limit = 3}, tape.Name("q\"x")}, grain = .Whole}}, false, context.allocator)
	defer query.destroy_plan(&p)
	d := engine.decide(&p, json.Spec.Json, .Single)
	text := engine.explain(&p, &d)
	defer delete(text)
	testing.expectf(t, strings.contains(text, `[."a b"[1:9][:3]."q\"x"]`), "got %q", text)
}

@(test)
route_hint_disable_options_preserve_explain_and_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Disabling projection_direct on NDJSON respects `serial_eval_ctx` (e.g. `--to yaml`) and `dups == .All` on DSV.
	{
		prog, plan := plan_for(t, `{a: .x, b: .y}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_serial := engine.decide(&plan.contract, json.Spec.Json, .Lines, {
			runner                    = runner,
			input_bytes               = 1 << 20,
			serial_eval_ctx           = true,
			disable_projection_direct = true,
		})
		testing.expect_value(t, d_serial.kind, engine.Route_Kind.Records_Serial)
		testing.expect(t, !d_serial.parallel)
		testing.expect(t, .Projection_Direct_Hit not_in d_serial.whys)

		d_dsv_all := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {
			runner                    = runner,
			input_bytes               = 1 << 20,
			dups                      = .All,
			disable_projection_direct = true,
		})
		testing.expect_value(t, d_dsv_all.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, d_dsv_all.primary_why, engine.Route_Why.Dups_Need_Build)
		testing.expect(t, !d_dsv_all.parallel)
	}

	// 2. Omitting `.Eval_Each` via `avail_callbacks` declines spine_parallel and falls back cleanly to `.Scan`.
	{
		prog, plan := plan_for(t, `.items[] | .id`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d := engine.decide(&plan.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect_value(t, d.kind, engine.Route_Kind.Scan)
		testing.expect(t, !d.parallel)
		testing.expect(t, .Spine_Split_Hit not_in d.whys)
		testing.expect(t, .Hint_No_Eval_Each in d.whys)
	}

	// 3. Omitting `.Eval_Pred` for a non-fast predicate declines conditional_whole and falls back cleanly.
	{
		prog, plan := plan_for(t, `select((.x | length) > 1)`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_lines := engine.decide(&plan.contract, json.Spec.Json, .Lines, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect_value(t, d_lines.kind, engine.Route_Kind.Records_Parallel)
		testing.expect(t, .Conditional_Whole_Hit not_in d_lines.whys)
		testing.expect(t, .Hint_No_Eval_Pred in d_lines.whys)

		d_single := engine.decide(&plan.contract, json.Spec.Json, .Single, {
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect_value(t, d_single.kind, engine.Route_Kind.Whole)
		testing.expect(t, .Hint_No_Eval_Pred in d_single.whys)
	}
}

@(test)
spine_parallel_rejects_where_and_serial_and_iterative_explain_embeds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `can_use_spine_parallel` rejects `where_mode = true` and `plan.serial != {}`.
	{
		p_wh, pl_wh := plan_for(t, `.logs[] | .a`)
		defer jq.destroy_program(p_wh)
		defer jq.destroy_plan(&pl_wh)
		dw := engine.decide(&pl_wh.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20, where_mode = true})
		testing.expect(t, dw.kind != .Spine_Parallel)
		testing.expect_value(t, dw.kind, engine.Route_Kind.Scan)

		p_ln, pl_ln := plan_for(t, `.logs[] | input_line_number`)
		defer jq.destroy_program(p_ln)
		defer jq.destroy_plan(&pl_ln)
		dl := engine.decide(&pl_ln.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20})
		testing.expect(t, dl.kind != .Spine_Parallel)
	}

	// 2. `explain_to` formats nested `Embed_Plan_Summary` chains iteratively without native recursion.
	{
		DEPTH :: 16
		nodes: [DEPTH]query.Embed_Plan_Summary
		names: [DEPTH]string
		for i := DEPTH - 1; i >= 0; i -= 1 {
			names[i] = fmt.aprintf("lvl_%d", i)
			nodes[i] = query.Embed_Plan_Summary{
				role      = .Transform,
				lang      = .Jq,
				target    = names[i],
				src_brief = names[i],
				demand    = {mode = .Whole},
				children  = nodes[i + 1 : i + 2] if i + 1 < DEPTH else nil,
			}
		}
		defer for s in names {
			delete(s)
		}
		p := query.Plan{
			main   = {mode = .Whole},
			embeds = nodes[0:1],
		}
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		dec := engine.decide(&p, json.Spec.Json, .Single, {})
		engine.explain_to(&sb, &p, &dec)
		out := strings.to_string(sb)
		testing.expect(t, strings.contains(out, "embed [transform lvl_0]"))
		testing.expect(t, strings.contains(out, "  embed [transform lvl_1]"))
		testing.expect(t, strings.contains(out, "embed [transform lvl_15]"))
	}
}

@(test)
explain_analyze_stats_and_pin_json_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `explain_analyze_to` formats all required actuals and optional fallback reason.
	stats := engine.Exec_Stats{
		source          = "events.ndjson",
		bytes_in        = 4096,
		bytes_scanned   = 2048,
		nodes_built     = 18,
		records_scanned = 100,
		records_matched = 7,
		rows_pruned     = 93,
		elapsed_ms      = 1.250,
		read_ms         = 0.120,
		plan_ms         = 0.080,
		parse_ms        = 0.450,
		eval_ms         = 0.500,
		write_ms        = 0.100,
		fallback_reason = "partial_scan_tainted",
	}
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	engine.explain_analyze_to(&sb, &stats)
	line := strings.to_string(sb)
	testing.expect(t, strings.contains(line, "analyze (events.ndjson):"), line)
	testing.expect(t, strings.contains(line, "bytes_in=4096"), line)
	testing.expect(t, strings.contains(line, "bytes_scanned=2048"), line)
	testing.expect(t, strings.contains(line, "nodes_built=18"), line)
	testing.expect(t, strings.contains(line, "records_scanned=100"), line)
	testing.expect(t, strings.contains(line, "records_matched=7"), line)
	testing.expect(t, strings.contains(line, "rows_pruned=93"), line)
	testing.expect(t, strings.contains(line, "elapsed_ms=1.250"), line)
	testing.expect(t, strings.contains(line, "read_ms=0.120"), line)
	testing.expect(t, strings.contains(line, "plan_ms=0.080"), line)
	testing.expect(t, strings.contains(line, "parse_ms=0.450"), line)
	testing.expect(t, strings.contains(line, "eval_ms=0.500"), line)
	testing.expect(t, strings.contains(line, "write_ms=0.100"), line)
	testing.expect(t, strings.contains(line, "fallback=partial_scan_tainted"), line)

	// 2. `explain_pin_json` with `stats != nil` includes `"analyze"` + `"stages_ms"` AND `parse_plan_pin_json` still verifies cleanly.
	p, pl := plan_for(t, `.a`)
	defer jq.destroy_program(p)
	defer jq.destroy_plan(&pl)
	dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {})
	pin_json := engine.explain_pin_json(&dec, context.allocator, &stats)
	defer delete(pin_json)
	testing.expect(t, strings.contains(pin_json, `"analyze":{`), pin_json)
	testing.expect(t, strings.contains(pin_json, `"nodes_built":18`), pin_json)
	testing.expect(t, strings.contains(pin_json, `"stages_ms":{"read":0.120,"plan":0.080,"parse":0.450,"eval":0.500,"write":0.100}`), pin_json)
	testing.expect(t, strings.contains(pin_json, `"fallback_reason":"partial_scan_tainted"`), pin_json)

	parsed, pok := engine.parse_plan_pin_json(pin_json)
	defer engine.destroy_plan_pin(&parsed)
	testing.expect(t, pok, "parse_plan_pin_json must accept pin JSON with analyze object")
	borrowed_pin := engine.plan_pin_of(&dec)
	testing.expect(t, engine.compare_plan_pin(parsed, borrowed_pin))
	// `destroy_plan_pin` on a borrowed `plan_pin_of` value must be a safe no-op.
	engine.destroy_plan_pin(&borrowed_pin)
}

@(test)
exec_stats_stage_breakdown_routes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	eval_doc_id :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = ctx
		_ = meta
		b, _, werr := json.write(doc, .Json, {}, context.allocator)
		if werr != nil { return .Write_Error }
		defer delete(b)
		if !engine.emit_bytes(emit, b) { return .Stopped }
		return .None
	}
	noop_emit :: proc(ctx: rawptr, b: []u8) -> bool {
		cnt := (^u64)(ctx)
		cnt^ += 1
		_ = b
		return true
	}

	// 1. `.Whole` populates `parse_ms` and `eval_ms` (and `write_ms` when `fast_json` is active).
	{
		p, pl := plan_for(t, `.`)
		defer jq.destroy_program(p)
		defer jq.destroy_plan(&pl)
		src := transmute([]u8)string(`{"a":1,"b":[1,2,3]}`)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {input_bytes = len(src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Whole)
		st: engine.Exec_Stats
		cnt := u64(0)
		res := engine.execute(&pl.contract, &dec, src, {
			eval  = eval_doc_id,
			emit  = {fn = noop_emit, data = &cnt},
			stats = &st,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, cnt, u64(1))
		testing.expect(t, st.parse_ms > 0 && st.eval_ms > 0, fmt.tprintf("expected non-zero parse/eval: %#v", st))
		testing.expect_value(t, st.nodes_built > 0, true)
	}

	// 2. `.Projection_Direct` populates `parse_ms` and `write_ms`.
	{
		p, pl := plan_for(t, `.a`)
		defer jq.destroy_program(p)
		defer jq.destroy_plan(&pl)
		src := transmute([]u8)string(`{"a":42,"b":"skip"}`)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {input_bytes = len(src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)
		st: engine.Exec_Stats
		cnt := u64(0)
		res := engine.execute(&pl.contract, &dec, src, {
			eval  = eval_doc_id,
			emit  = {fn = noop_emit, data = &cnt},
			stats = &st,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, cnt, u64(1))
		testing.expect(t, st.parse_ms > 0 && st.write_ms > 0, fmt.tprintf("expected non-zero parse/write: %#v", st))
	}

	// 3. `.Records_Serial` populates `parse_ms`, `eval_ms`, and `records_scanned`.
	{
		p, pl := plan_for(t, `.x + 1`)
		defer jq.destroy_program(p)
		defer jq.destroy_plan(&pl)
		nd := transmute([]u8)string("{\"x\":1}\n{\"x\":2}\n")
		dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {input_bytes = len(nd)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Serial)
		st: engine.Exec_Stats
		cnt := u64(0)
		res := engine.execute(&pl.contract, &dec, nd, {
			eval  = eval_doc_id,
			emit  = {fn = noop_emit, data = &cnt},
			stats = &st,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, st.records_scanned, u64(2))
		testing.expect(t, st.parse_ms > 0 && st.eval_ms > 0, fmt.tprintf("expected non-zero parse/eval: %#v", st))
	}
}

@(test)
avail_callbacks_ignored_hints_and_explain :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `.Stream` without `.Eval_Each` records `.Hint_No_Eval_Each` even without a runner.
	{
		prog, plan := plan_for(t, `.items[] | .id`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_no_runner := engine.decide(&plan.contract, json.Spec.Json, .Single, {
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect_value(t, d_no_runner.kind, engine.Route_Kind.Scan)
		testing.expect(t, .Hint_No_Eval_Each in d_no_runner.whys)
		txt := engine.explain(&plan.contract, &d_no_runner)
		defer delete(txt)
		testing.expect(t, strings.contains(txt, "split hint ignored: no eval_each"), txt)

		d_ok := engine.decide(&plan.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = {.Specified, .Eval_Each},
		})
		testing.expect_value(t, d_ok.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect(t, .Hint_No_Eval_Each not_in d_ok.whys)
	}

	// 2. `.Collect` checks both `.Eval_Each` and `.Spine_Collect`.
	{
		prog, plan := plan_for(t, `[.items[] | .id]`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&plan)

		d_none := engine.decide(&plan.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect(t, d_none.kind != .Spine_Parallel)
		testing.expect(t, .Hint_No_Eval_Each in d_none.whys)
		testing.expect(t, .Hint_No_Spine_Collect in d_none.whys)
		txt := engine.explain(&plan.contract, &d_none)
		defer delete(txt)
		testing.expect(t, strings.contains(txt, "split hint ignored: no eval_each"), txt)
		testing.expect(t, strings.contains(txt, "split hint ignored: no spine_collect"), txt)

		d_no_collect := engine.decide(&plan.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = {.Specified, .Eval_Each},
		})
		testing.expect(t, d_no_collect.kind != .Spine_Parallel)
		testing.expect(t, .Hint_No_Eval_Each not_in d_no_collect.whys)
		testing.expect(t, .Hint_No_Spine_Collect in d_no_collect.whys)

		d_ok := engine.decide(&plan.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = {.Specified, .Eval_Each, .Spine_Collect},
		})
		testing.expect_value(t, d_ok.kind, engine.Route_Kind.Spine_Parallel)
	}

	// 3. `.Length` without `has_each` requires `.Emit_Total`; with `has_each` requires `.Eval_Each_Count` + `.Emit_Total`.
	{
		p_len, pl_len := plan_for(t, `.items | length`)
		defer jq.destroy_program(p_len)
		defer jq.destroy_plan(&pl_len)

		d_no_tot := engine.decide(&pl_len.contract, json.Spec.Json, .Single, {
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect(t, d_no_tot.kind != .Spine_Parallel)
		testing.expect(t, .Hint_No_Emit_Total in d_no_tot.whys)
		testing.expect(t, .Hint_No_Eval_Each_Count not_in d_no_tot.whys)
		txt := engine.explain(&pl_len.contract, &d_no_tot)
		defer delete(txt)
		testing.expect(t, strings.contains(txt, "hint ignored: no emit_total"), txt)

		d_len_ok := engine.decide(&pl_len.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = {.Specified, .Emit_Total},
		})
		testing.expect_value(t, d_len_ok.kind, engine.Route_Kind.Spine_Parallel)

		p_cnt, pl_cnt := plan_for(t, `[.items[].msg | splits(" +")] | length`)
		defer jq.destroy_program(p_cnt)
		defer jq.destroy_plan(&pl_cnt)

		d_no_cnt := engine.decide(&pl_cnt.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = {.Specified, .Emit_Total},
		})
		testing.expect(t, d_no_cnt.kind != .Spine_Parallel)
		testing.expect(t, .Hint_No_Eval_Each_Count in d_no_cnt.whys)
		testing.expect(t, .Hint_No_Emit_Total not_in d_no_cnt.whys)
		txt2 := engine.explain(&pl_cnt.contract, &d_no_cnt)
		defer delete(txt2)
		testing.expect(t, strings.contains(txt2, "split hint ignored: no eval_each_count"), txt2)

		d_cnt_ok := engine.decide(&pl_cnt.contract, json.Spec.Json, .Single, {
			runner          = runner,
			input_bytes     = 1 << 20,
			avail_callbacks = {.Specified, .Eval_Each_Count, .Emit_Total},
		})
		testing.expect_value(t, d_cnt_ok.kind, engine.Route_Kind.Spine_Parallel)
	}

	// 4. `Conditional_Whole`: non-fast predicate requires `.Eval_Pred`; fast predicate runs natively under `AVAIL_EVAL_ONLY`.
	{
		p_slow, pl_slow := plan_for(t, `select((.x | length) > 1)`)
		defer jq.destroy_program(p_slow)
		defer jq.destroy_plan(&pl_slow)

		d_slow_no := engine.decide(&pl_slow.contract, json.Spec.Json, .Lines, {
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect(t, d_slow_no.kind != .Conditional_Whole)
		testing.expect(t, .Hint_No_Eval_Pred in d_slow_no.whys)
		txt := engine.explain(&pl_slow.contract, &d_slow_no)
		defer delete(txt)
		testing.expect(t, strings.contains(txt, "conditional_whole hint ignored: no eval_pred"), txt)

		d_slow_ok := engine.decide(&pl_slow.contract, json.Spec.Json, .Lines, {
			avail_callbacks = {.Specified, .Eval_Pred},
		})
		testing.expect_value(t, d_slow_ok.kind, engine.Route_Kind.Conditional_Whole)

		p_fast, pl_fast := plan_for(t, `select(.x == 1)`)
		defer jq.destroy_program(p_fast)
		defer jq.destroy_plan(&pl_fast)

		d_fast_ok := engine.decide(&pl_fast.contract, json.Spec.Json, .Lines, {
			avail_callbacks = engine.AVAIL_EVAL_ONLY,
		})
		testing.expect_value(t, d_fast_ok.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect(t, .Hint_No_Eval_Pred not_in d_fast_ok.whys)
	}

	// 5. Negative `tape.Index` in `split.prefix` declines `.Spine_Parallel`.
	{
		neg_prefix := [1]tape.Step{tape.Index(-1)}
		p := query.Plan{
			main = {mode = .Whole},
			hints = {
				split = {kind = .Stream, prefix = neg_prefix[:]},
			},
		}
		d := engine.decide(&p, json.Spec.Json, .Single, {
			runner      = runner,
			input_bytes = 1 << 20,
		})
		testing.expect(t, d.kind != .Spine_Parallel)
	}
}

@(test)
conditional_whole_parallel_jsonc_json5 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	prog, plan := plan_for(t, `select(.x == 1)`)
	defer jq.destroy_program(prog)
	defer jq.destroy_plan(&plan)

	specs := [2]engine.Spec{json.Spec.Jsonc, json.Spec.Json5}
	framings := [2]engine.Framing{.Lines, .Seq}
	for sp in specs {
		for fr in framings {
			dec := engine.decide(&plan.contract, sp, fr, {
				runner      = runner,
				input_bytes = 1 << 20,
			})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)
			testing.expect(t, dec.parallel, fmt.tprintf("expected parallel conditional_whole for %v %v", sp, fr))
			testing.expect(t, .Parallel_Worker_Pool in dec.whys)
		}
	}
}
