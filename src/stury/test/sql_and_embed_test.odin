package stury_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/dsv"
import "stury:host"
import "stury:formats/html"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:formats/parquet"
import "stury:stury"
import "stury:testkit"
import "stury:formats/yaml"

@(test)
stury_facade_sql_and_default_embed_registry :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Collect :: struct {
		rows: [dynamic]string,
	}
	emit_cb :: proc(ctx: rawptr, out_json: []u8) -> bool {
		c := (^Collect)(ctx)
		append(&c.rows, strings.clone(string(out_json)))
		return true
	}

	// 1. `stury.sql_compile` + `stury.sql_eval` with default `embed_registry()` (`FROM ~jq` + `ARRAY(~jsonpath)`).
	{
		sp, serr := stury.sql_compile(`SELECT id, ARRAY(~jsonpath('$.tags[*]', o)) AS tags FROM ~jq('.orders[]') AS o ORDER BY id`)
		testing.expect_value(t, serr.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp)

		col: Collect
		defer {
			for s in col.rows { delete(s) }
			delete(col.rows)
		}
		src := `{"orders":[{"id":2,"tags":["b"]},{"id":1,"tags":["a","x"]}]}`
		sres := stury.sql_eval(sp, transmute([]u8)src, json.Spec.Json, emit_cb, &col)
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"id":1,"tags":["a","x"]}`)
			testing.expect_value(t, col.rows[1], `{"id":2,"tags":["b"]}`)
		}
	}

	// 2. `stury.sql_eval` with `FROM ~css` over HTML and `Aux_Source` CSV join!
	{
		sp, serr := stury.sql_compile(`SELECT td[0] AS k, td[1] AS v FROM ~css('table tr') ORDER BY k`)
		testing.expect_value(t, serr.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp)

		col: Collect
		defer {
			for s in col.rows { delete(s) }
			delete(col.rows)
		}
		src := `<html><body><table><tr><td>b</td><td>2</td></tr><tr><td>a</td><td>1</td></tr></table></body></html>`
		sres := stury.sql_eval(sp, transmute([]u8)src, html.Spec.Html, emit_cb, &col)
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"k":"a","v":"1"}`)
			testing.expect_value(t, col.rows[1], `{"k":"b","v":"2"}`)
		}
	}

	// 3. `stury.jq_compile` + `stury.jq_run` automatically wires `embed_registry()` for `~sql(...)`!
	{
		jp, errs := stury.jq_compile(`~sql("SELECT dept, SUM(v) AS s FROM input GROUP BY dept ORDER BY dept")`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)

		col: Collect
		defer {
			for s in col.rows { delete(s) }
			delete(col.rows)
		}
		src := `[{"dept":"b","v":2},{"dept":"a","v":10},{"dept":"b","v":3}]`
		jres := stury.jq_run(jp, transmute([]u8)src, json.Spec.Json, emit_cb, &col)
		defer stury.jq_run_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"dept":"a","s":10}`)
			testing.expect_value(t, col.rows[1], `{"dept":"b","s":5}`)
		}
	}

	// 4. `stury.sql_eval` with CSV `--infer` + `stury.check_sql_filter_description` against SQL DDL!
	{
		sp, serr := stury.sql_compile(`SELECT name FROM input WHERE score >= 90 ORDER BY name`)
		testing.expect_value(t, serr.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp)

		col: Collect
		defer {
			for s in col.rows { delete(s) }
			delete(col.rows)
		}
		csv_src := "name,score\nbob,70\nada,95\n"
		sres := stury.sql_eval(sp, transmute([]u8)csv_src, dsv.Spec.Csv, emit_cb, &col, {
			read    = {format = tape.Dsv_Options{infer = true}},
			framing = .Lines,
		})
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"name":"ada"}`)
		}

		ddl_sc, ddl_err := stury.schema_compile_ddl(transmute([]u8)string(`CREATE TABLE t (name TEXT, score INTEGER);`))
		testing.expect(t, ddl_err.kind == .None)
		defer stury.schema_destroy(ddl_sc)
		cres, cerr := stury.check_sql_filter(sp, ddl_sc)
		testing.expect_value(t, cerr, nil)
		defer stury.filter_check_result_destroy(&cres)
		testing.expect(t, cres.valid)
	}

	// 5. Pipeline lifetime safety in `stury.sql_eval`: NDJSON `SELECT * ORDER BY` + HTML CTE `FROM ~css`.
	{
		sp_nd, serr1 := stury.sql_compile(`SELECT * FROM _ ORDER BY id`)
		testing.expect_value(t, serr1.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp_nd)
		col1: Collect
		defer {
			for s in col1.rows { delete(s) }
			delete(col1.rows)
		}
		nd := "{\"id\":2,\"meta\":{\"k\":\"two-long-value\"}}\n{\"id\":1,\"meta\":{\"k\":\"one-long-value\"}}\n"
		res1 := stury.sql_eval(sp_nd, transmute([]u8)nd, json.Spec.Json, emit_cb, &col1, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&res1)
		testing.expect_value(t, res1.err, stury.Query_Error.None)
		testing.expect_value(t, len(col1.rows), 2)
		if len(col1.rows) == 2 {
			testing.expect_value(t, col1.rows[0], `{"id":1,"meta":{"k":"one-long-value"}}`)
			testing.expect_value(t, col1.rows[1], `{"id":2,"meta":{"k":"two-long-value"}}`)
		}

		sp_html, serr2 := stury.sql_compile(`WITH items AS (SELECT value FROM ~css('li')) SELECT value FROM items ORDER BY value DESC`)
		testing.expect_value(t, serr2.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp_html)
		col2: Collect
		defer {
			for s in col2.rows { delete(s) }
			delete(col2.rows)
		}
		hsrc := `<ul><li>alpha</li><li>beta</li></ul>`
		res2 := stury.sql_eval(sp_html, transmute([]u8)hsrc, html.Spec.Html, emit_cb, &col2)
		defer stury.sql_eval_result_destroy(&res2)
		testing.expect_value(t, res2.err, stury.Query_Error.None)
		testing.expect_value(t, len(col2.rows), 2)
		if len(col2.rows) == 2 {
			testing.expect_value(t, col2.rows[0], `{"value":"beta"}`)
			testing.expect_value(t, col2.rows[1], `{"value":"alpha"}`)
		}
	}
}

@(test)
stury_sql_lifetimes_and_spine_parallel :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Collect :: struct {
		rows: [dynamic]string,
	}
	emit_cb :: proc(ctx: rawptr, out_json: []u8) -> bool {
		c := (^Collect)(ctx)
		append(&c.rows, strings.clone(string(out_json)))
		return true
	}

	// 1. `stury.sql_eval` runtime error message is cloned (no UAF after `st.run` destroyed under ASan).
	{
		sp, serr := stury.sql_compile(`SELECT 1 / 0 AS bad FROM _`)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expect_value(t, serr.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		res := stury.sql_eval(sp, transmute([]u8)string(`[{"x":1}]`), json.Spec.Json, emit_cb, &col)
		defer stury.sql_eval_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.Failed)
		testing.expect(t, res.message_owned)
		testing.expect(t, len(res.message) > 0)
	}

	// 2. `FROM input.items`, `FROM ~jq('.items[] | select(.ok)')`, and `FROM ~jsonpath('$.items[?@.ok == true]')`.
	{
		doc := `{"items":[{"sku":"A","ok":true},{"sku":"B","ok":false},{"sku":"C","ok":true}]}`

		for tc in ([?][2]string{
			{`SELECT sku FROM input.items`, `{"sku":"A"}|{"sku":"B"}|{"sku":"C"}`},
			{`SELECT sku FROM ~jq('.items[] | select(.ok)')`, `{"sku":"A"}|{"sku":"C"}`},
			{`SELECT sku FROM ~jsonpath('$.items[?@.ok == true]')`, `{"sku":"A"}|{"sku":"C"}`},
		}) {
			sp, serr := stury.sql_compile(tc[0])
			defer stury.sql_destroy_compile_error(&serr)
			testing.expect_value(t, serr.kind, stury.Sql_Compile_Error{}.kind)
			defer stury.sql_destroy(sp)

			col: Collect
			defer { for s in col.rows { delete(s) }; delete(col.rows) }
			res := stury.sql_eval(sp, transmute([]u8)doc, json.Spec.Json, emit_cb, &col)
			defer stury.sql_eval_result_destroy(&res)
			testing.expect_value(t, res.err, stury.Query_Error.None)
			joined := strings.join(col.rows[:], "|")
			defer delete(joined)
			testing.expect_value(t, joined, tc[1])
		}
	}

	// 3. Hint 3 `Conditional_Whole` `!=` NaN parity on YAML `.nan` (returns NaN row, matching `sql/expr.odin`).
	{
		sp, serr := stury.sql_compile(`SELECT * FROM _ WHERE x != 1`)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expect_value(t, serr.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		ysrc := "x: .nan\nname: nan_row\n---\nx: 1\nname: one_row\n"
		res := stury.sql_eval(sp, transmute([]u8)ysrc, yaml.Spec.Yaml_1_2, emit_cb, &col, {framing = .Concatenated})
		defer stury.sql_eval_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect(t, strings.contains(col.rows[0], `"name":"nan_row"`), col.rows[0])
		}
	}

	// 4. 0-record NDJSON runs `run_finish` for CTE and aux-only SQL queries!
	{
		sp_cte, serr1 := stury.sql_compile(`WITH c AS (SELECT 42 AS ans) SELECT ans FROM c`)
		defer stury.sql_destroy_compile_error(&serr1)
		testing.expect_value(t, serr1.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp_cte)

		col1: Collect
		defer { for s in col1.rows { delete(s) }; delete(col1.rows) }
		res1 := stury.sql_eval(sp_cte, nil, json.Spec.Json, emit_cb, &col1, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&res1)
		testing.expect_value(t, res1.err, stury.Query_Error.None)
		testing.expect_value(t, len(col1.rows), 1)
		if len(col1.rows) == 1 {
			testing.expect_value(t, col1.rows[0], `{"ans":42}`)
		}

		sp_aux, serr2 := stury.sql_compile(`SELECT name FROM users ORDER BY name`, {aux_names = {"users"}})
		defer stury.sql_destroy_compile_error(&serr2)
		testing.expect_value(t, serr2.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp_aux)

		col2: Collect
		defer { for s in col2.rows { delete(s) }; delete(col2.rows) }
		ujson := `[{"name":"bob"},{"name":"ada"}]`
		res2 := stury.sql_eval(sp_aux, nil, json.Spec.Json, emit_cb, &col2, {
			framing = .Lines,
			aux     = {{name = "users", src = transmute([]u8)ujson, spec = json.Spec.Json}},
		})
		defer stury.sql_eval_result_destroy(&res2)
		testing.expect_value(t, res2.err, stury.Query_Error.None)
		testing.expect_value(t, len(col2.rows), 2)
		if len(col2.rows) == 2 {
			testing.expect_value(t, col2.rows[0], `{"name":"ada"}`)
			testing.expect_value(t, col2.rows[1], `{"name":"bob"}`)
		}
	}

	// 5. Streaming LIMIT completes with `.None` (not `.Stopped`), while caller stop returns `.Stopped`,
	//    and COUNT(*) over JSON arrays / nested paths returns exact row counts.
	{
		sp_lim, el := stury.sql_compile(`SELECT id FROM _ LIMIT 2`)
		defer stury.sql_destroy_compile_error(&el)
		testing.expect_value(t, el.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp_lim)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		src := `[{"id":1},{"id":2},{"id":3}]`
		res := stury.sql_eval(sp_lim, transmute([]u8)src, json.Spec.Json, emit_cb, &col)
		defer stury.sql_eval_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 2)

		stop_cb :: proc(_: rawptr, _: []u8) -> bool { return false }
		res_stop := stury.sql_eval(sp_lim, transmute([]u8)src, json.Spec.Json, stop_cb, nil)
		defer stury.sql_eval_result_destroy(&res_stop)
		testing.expect_value(t, res_stop.err, stury.Query_Error.Stopped)

		sp_cnt, ec := stury.sql_compile(`SELECT COUNT(*) AS n FROM _`)
		defer stury.sql_destroy_compile_error(&ec)
		testing.expect_value(t, ec.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp_cnt)

		col_c: Collect
		defer { for s in col_c.rows { delete(s) }; delete(col_c.rows) }
		res_c := stury.sql_eval(sp_cnt, transmute([]u8)src, json.Spec.Json, emit_cb, &col_c)
		defer stury.sql_eval_result_destroy(&res_c)
		testing.expect_value(t, res_c.err, stury.Query_Error.None)
		testing.expect_value(t, len(col_c.rows), 1)
		if len(col_c.rows) == 1 {
			testing.expect_value(t, col_c.rows[0], `{"n":3}`)
		}
	}
}

// Verifies parallel columnar SQL execution over Parquet & Arrow: metadata `COUNT(*)`,
// parallel `GROUP BY`, parallel `ORDER BY ... LIMIT K` (with stable tie-breaking), and pushed-down `WHERE`.
@(test)
stury_parallel_columnar_sql_parquet_and_arrow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Collect :: struct {
		rows: [dynamic]string,
	}
	emit_cb :: proc(ctx: rawptr, out_json: []u8) -> bool {
		c := (^Collect)(ctx)
		append(&c.rows, strings.clone(string(out_json)))
		return true
	}

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 120 {
		if i > 0 { strings.write_byte(&sb, ',') }
		// Deliberate ties on `score` (every 20 rows share score = i % 20) to verify stable Top-K tie-breaking!
		fmt.sbprintf(&sb, `{{"id":%d,"cat":"c%d","score":%d}}`, i, i % 4, i % 20)
	}
	strings.write_byte(&sb, ']')
	jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)

	pq_bytes, _, pwerr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 30})
	testing.expect_value(t, pwerr, nil)
	defer delete(pq_bytes)

	ar_bytes, _, awerr := arrow.write(&jdoc, .File, {}, {batch_rows = 30})
	testing.expect_value(t, awerr, nil)
	defer delete(ar_bytes)

	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	queries := [?]string{
		`SELECT COUNT(*) AS n FROM _`,
		`SELECT cat, COUNT(*) AS n, SUM(score) AS s FROM _ GROUP BY cat ORDER BY cat`,
		`SELECT id, score FROM _ ORDER BY score DESC LIMIT 5`,
		`SELECT * FROM _ ORDER BY score DESC, id ASC LIMIT 5`,
		`SELECT id, cat FROM _ WHERE id >= 95`,
	}

	Case :: struct {
		bytes: []u8,
		spec:  stury.Spec,
	}
	cases := [?]Case{
		{pq_bytes, parquet.Spec.Parquet},
		{ar_bytes, arrow.Spec.File},
	}

	for q in queries {
		sp, cerr := stury.sql_compile(q)
		defer stury.sql_destroy_compile_error(&cerr)
		testing.expect_value(t, cerr.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp)

		for c in cases {
			ser, par: Collect
			defer {
				for s in ser.rows { delete(s) }; delete(ser.rows)
				for s in par.rows { delete(s) }; delete(par.rows)
			}
			r_ser := stury.sql_eval(sp, c.bytes, c.spec, emit_cb, &ser, {framing = .Elements})
			defer stury.sql_eval_result_destroy(&r_ser)
			testing.expect_value(t, r_ser.err, stury.Query_Error.None)

			r_par := stury.sql_eval(sp, c.bytes, c.spec, emit_cb, &par, {framing = .Elements, read = {runner = &pool.runner}})
			defer stury.sql_eval_result_destroy(&r_par)
			testing.expect_value(t, r_par.err, stury.Query_Error.None)

			testing.expect_value(t, len(par.rows), len(ser.rows))
			for i in 0 ..< min(len(ser.rows), len(par.rows)) {
				testing.expect_value(t, par.rows[i], ser.rows[i])
			}
		}
	}
}

@(test)
balanced_embeds_raw_hashes_offsets_and_bugfixes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Collect :: struct {
		rows: [dynamic]string,
	}
	emit_cb :: proc(ctx: rawptr, out_json: []u8) -> bool {
		c := (^Collect)(ctx)
		append(&c.rows, strings.clone(string(out_json)))
		return true
	}

	// 1. jq -> `~sql{ ... }` with single-quoted SQL literals (zero quote escaping) and `~jq{{a: .x}}` object literal.
	{
		jp, errs := stury.jq_compile(`.services | ~sql{ SELECT name, SUM(cost) AS c FROM _ WHERE env = 'prod' GROUP BY name ORDER BY name }`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		src := `{"services":[{"name":"api","env":"prod","cost":10},{"name":"api","env":"dev","cost":99},{"name":"api","env":"prod","cost":5},{"name":"db","env":"prod","cost":20}]}`
		jres := stury.jq_run(jp, transmute([]u8)src, json.Spec.Json, emit_cb, &col)
		defer stury.jq_run_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"name":"api","c":15}`)
			testing.expect_value(t, col.rows[1], `{"name":"db","c":20}`)
		}
	}
	{
		jp, errs := stury.jq_compile(`~jq{{a: .x}}`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		jres := stury.jq_run(jp, transmute([]u8)string(`{"x":42}`), json.Spec.Json, emit_cb, &col)
		defer stury.jq_run_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"a":42}`)
		}
	}

	// 2. jq -> `~sql#{ ... }#` raw delimiter (Windows backslash path + unbalanced `}`) & nested embeds & jq interpolation.
	{
		jp, errs := stury.jq_compile(`~sql#{ SELECT name FROM _ WHERE path = 'C:\' }#`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		src := `[{"name":"win","path":"C:\\"},{"name":"unix","path":"/"}]`
		jres := stury.jq_run(jp, transmute([]u8)src, json.Spec.Json, emit_cb, &col)
		defer stury.jq_run_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"name":"win"}`)
		}
	}
	{
		// Nested `~jq{ . | ~sql#{ ... }# }` and `"\( ~sql{ ... } )"`.
		jp, errs := stury.jq_compile(`~jq{ . | ~sql#{ SELECT 'a}b' AS v FROM _ }# } | "val=\( ~sql{ SELECT v FROM _ }.v )"`)
		testing.expect_value(t, len(errs), 0)
		defer stury.jq_destroy(jp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		jres := stury.jq_run(jp, transmute([]u8)string(`{"x":1}`), json.Spec.Json, emit_cb, &col)
		defer stury.jq_run_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `"val=a}b"`)
		}
	}

	// 3. SQL -> `FROM ~jq{ ... }`, `SELECT ~jq{ ... }(col)`, `ARRAY(~jsonpath{ ... }(o))`, and `FROM ~jq{ ... }($aux) AS x`.
	{
		sp, serr := stury.sql_compile(`SELECT o.id, ~jq{ .user.name + "}" }(o) AS uname, ARRAY(~jsonpath{ $.tags[*] }(o)) AS tags FROM ~jq{ .orders[] | select(.active) } AS o ORDER BY o.id`)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expectf(t, serr.kind == stury.Sql_Compile_Error{}.kind, "sql_compile failed: kind=%v off=%d msg=%q", serr.kind, serr.offset, serr.message)
		defer stury.sql_destroy(sp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		src := `{"orders":[{"id":2,"active":false,"user":{"name":"skip"},"tags":[]},{"id":1,"active":true,"user":{"name":"ada"},"tags":["a","b"]}]}`
		sres := stury.sql_eval(sp, transmute([]u8)src, json.Spec.Json, emit_cb, &col)
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"id":1,"uname":"ada}","tags":["a","b"]}`)
		}
	}
	{
		sp, serr := stury.sql_compile(`SELECT x.v FROM ~jq{ .items[] }($aux) AS x ORDER BY x.v`, {aux_names = {"aux"}})
		defer stury.sql_destroy_compile_error(&serr)
		testing.expect_value(t, serr.kind, stury.Sql_Compile_Error{}.kind)
		defer stury.sql_destroy(sp)

		col: Collect
		defer { for s in col.rows { delete(s) }; delete(col.rows) }
		aux := [1]stury.Aux_Source{{name = "aux", src = transmute([]u8)string(`{"items":[{"v":2},{"v":1}]}`), spec = json.Spec.Json}}
		sres := stury.sql_eval(sp, transmute([]u8)string(`{}`), json.Spec.Json, emit_cb, &col, {aux = aux[:]})
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.rows), 2)
		if len(col.rows) == 2 {
			testing.expect_value(t, col.rows[0], `{"v":1}`)
			testing.expect_value(t, col.rows[1], `{"v":2}`)
		}
	}

	// 4. Exact error offset remapping (both raw `~lang{...}` and quoted `~lang("...")`) + `~xpath` in error strings + `~sql::foo` tag stop.
	{
		q_raw := `~sql{ SELECT @ }`
		p1, errs1 := stury.jq_compile(q_raw)
		defer stury.jq_destroy(p1)
		testing.expect(t, len(errs1) > 0)
		if len(errs1) > 0 {
			want_at := strings.index_byte(q_raw, '@')
			testing.expect_value(t, errs1[0].loc.start, want_at)
		}

		q_str := `~sql("SELECT @")`
		p2, errs2 := stury.jq_compile(q_str)
		defer stury.jq_destroy(p2)
		testing.expect(t, len(errs2) > 0)
		if len(errs2) > 0 {
			want_at := strings.index_byte(q_str, '@')
			testing.expect_value(t, errs2[0].loc.start, want_at)
		}

		p_fmt, errs_fmt := stury.jq_compile(`~json{ . }`)
		defer stury.jq_destroy(p_fmt)
		testing.expect(t, len(errs_fmt) > 0 && strings.contains(errs_fmt[0].msg, "~xpath"))

		p_unk, errs_unk := stury.jq_compile(`~bogus{ . }`)
		defer stury.jq_destroy(p_unk)
		testing.expect(t, len(errs_unk) > 0 && strings.contains(errs_unk[0].msg, "~xpath"))

		p_unterm, errs_unterm := stury.jq_compile(`~sql{ SELECT 1`)
		defer stury.jq_destroy(p_unterm)
		testing.expect_value(t, len(errs_unterm), 1)
		if len(errs_unterm) == 1 {
			testing.expect(t, strings.contains(errs_unterm[0].msg, "unterminated ~sql{...}"), errs_unterm[0].msg)
		}

		// `~sql::foo` stops tag before `::` (no module-colon capture).
		p_colon, errs_colon := stury.jq_compile(`~sql::foo("SELECT 1")`)
		defer stury.jq_destroy(p_colon)
		testing.expect(t, len(errs_colon) > 0)
		if len(errs_colon) > 0 {
			testing.expect(t, !strings.contains(errs_colon[0].msg, "~sql::foo"), errs_colon[0].msg)
		}

		// SQL error offset + `~xpath` in unknown language message.
		sq_bad := `SELECT ~sql{ SELECT @ } FROM _`
		sp1, serr1 := stury.sql_compile(sq_bad)
		defer stury.sql_destroy_compile_error(&serr1)
		defer stury.sql_destroy(sp1)
		testing.expect(t, serr1.kind != .None)
		testing.expect_value(t, serr1.offset, strings.index_byte(sq_bad, '@'))

		sp2, serr2 := stury.sql_compile(`SELECT * FROM ~bogus{ . }`)
		defer stury.sql_destroy_compile_error(&serr2)
		defer stury.sql_destroy(sp2)
		testing.expect(t, serr2.kind == .Semantic && strings.contains(serr2.message, "~xpath"))
	}
}
