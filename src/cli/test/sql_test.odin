package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_sql_queries_formats_and_routes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	orders := write_tmp_file(t, dir, "orders.ndjson", transmute([]u8)string(
		"{\"id\":1,\"uid\":10,\"dept\":\"eng\",\"total\":120,\"status\":\"paid\"}\n" +
		"{\"id\":2,\"uid\":20,\"dept\":\"ops\",\"total\":80,\"status\":\"open\"}\n" +
		"{\"id\":3,\"uid\":10,\"dept\":\"eng\",\"total\":200,\"status\":\"paid\"}\n",
	)); defer delete(orders)

	users := write_tmp_file(t, dir, "users.json", transmute([]u8)string(
		`[{"id":10,"name":"ada","role":"staff"},{"id":20,"name":"grace","role":"vp"}]`,
	)); defer delete(users)

	csv_file := write_tmp_file(t, dir, "scores.csv", transmute([]u8)string(
		"id,name,score\n1,ada,95\n2,bob,70\n3,cara,99\n",
	)); defer delete(csv_file)

	// 1. Null-input expression evaluation (`-n --sql`).
	{
		r := invoke({"-n", "-c", "--sql", `SELECT 1 + 2 AS ans, LOWER('HI') AS s`})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), `{"ans":3,"s":"hi"}`)
	}

	// 2. Narrow projection activates `projection_direct` on NDJSON & CSV!
	{
		r := invoke({"-c", "-M", "--explain", "--sql", `SELECT id, total FROM _`, orders})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "route: projection_direct"), r.stderr)
		testing.expect_value(t, r.stdout, "{\"id\":1,\"total\":120}\n{\"id\":2,\"total\":80}\n{\"id\":3,\"total\":200}\n")
	}
	{
		r := invoke({"-M", "--explain", "--to", "csv", "--sql", `SELECT id, total FROM _`, orders})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "route: projection_direct"), r.stderr)
		testing.expect_value(t, r.stdout, "id,total\n1,120\n2,80\n3,200\n")
	}

	// 3. `SELECT * WHERE status = 'paid'` activates `conditional_whole`!
	{
		r := invoke({"-c", "-M", "--explain", "--sql", `SELECT * FROM _ WHERE status = 'paid'`, orders})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "route: conditional_whole"), r.stderr)
		lines := strings.split(strings.trim_space(r.stdout), "\n"); defer delete(lines)
		testing.expect_value(t, len(lines), 2)
	}

	// 4. `--with` JOIN prunes BOTH main & aux demands and renders `--to markdown`.
	{
		with_arg := strings.concatenate({"users=", users}); defer delete(with_arg)
		r := invoke({
			"--explain",
			"--to", "markdown",
			"--with", with_arg,
			"--sql", `SELECT u.name, o.total FROM _ o JOIN users u ON o.uid = u.id WHERE o.status = 'paid' ORDER BY o.total DESC`,
			orders,
		})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "aux users: partial [[].id, [].name]") || strings.contains(r.stderr, "aux users: partial [[].name, [].id]"), r.stderr)
		testing.expect(t, strings.contains(r.stdout, "| ada  |   200 |"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "| ada  |   120 |"), r.stdout)
	}

	// 5. CSV with `--infer` + `GROUP BY` + `--to table`.
	{
		r := invoke({"--infer", "--to", "table", "--sql", `SELECT COUNT(*) AS n, SUM(score) AS sum_s FROM _ WHERE score > 90`, csv_file})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "194"), r.stdout)
	}

	// 6. `--plan-out` and `--plan-file` pin round-trip with `--sql`.
	{
		pin_path := write_tmp_file(t, dir, "pin.json", nil); defer delete(pin_path)
		r1 := invoke({"-c", "-M", "--plan-out", pin_path, "--sql", `SELECT id, total FROM _`, orders})
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)

		r2 := invoke({"-c", "-M", "--plan-file", pin_path, "--sql", `SELECT id, total FROM _`, orders})
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
	}

	// 7. Multi-file GROUP BY merges rows across files!
	{
		f2 := write_tmp_file(t, dir, "orders2.ndjson", transmute([]u8)string(
			"{\"id\":4,\"uid\":10,\"dept\":\"ops\",\"total\":250,\"status\":\"paid\"}\n",
		)); defer delete(f2)
		r := invoke({"-c", "--sql", `SELECT dept, SUM(total) AS s FROM _ GROUP BY dept ORDER BY dept`, orders, f2})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"dept\":\"eng\",\"s\":320}\n{\"dept\":\"ops\",\"s\":330}\n")
	}

	// 8. `check --sql --filter` validates SQL columns against SQL DDL schema!
	{
		ddl := write_tmp_file(t, dir, "users.sql", transmute([]u8)string(
			`CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL);`,
		)); defer delete(ddl)

		r_ok := invoke({"check", "--sql", "--filter", `SELECT id, email FROM users`, "--schema", ddl})
		defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_bad := invoke({"check", "--sql", "--filter", `SELECT emial FROM users`, "--schema", ddl})
		defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
		testing.expect(t, strings.contains(r_bad.stderr, `did you mean "email"?`), r_bad.stderr)
	}

	// 9. Mutual exclusion & unsupported verb combos rejected cleanly.
	{
		bad_cmds := [?][]string{
			{"--sql", "--jsonpath", `SELECT 1`},
			{"edit", "--sql", `SELECT * FROM _`, orders},
			{"fmt", "--sql", orders},
			{"diff", "--sql", orders, users},
			{"schema", "infer", "--sql", orders},
			{"--sql", "--raw-input", `SELECT * FROM _`, orders},
			{"--sql", "--stream", `SELECT * FROM _`, orders},
		}
		for args in bad_cmds {
			r := invoke(args)
			defer run_out_destroy(&r)
			testing.expectf(t, r.code != 0, "expected failure for %v", args)
		}
	}
}

@(test)
cli_sql_uris_unnest_lateral_joins_and_cross_lang :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	users := write_tmp_file(t, dir, "users.json", transmute([]u8)string(
		`[{"id":10,"name":"ada"},{"id":20,"name":"grace"},{"id":30,"name":"linus"}]`,
	)); defer delete(users)

	orders_csv := write_tmp_file(t, dir, "orders.csv", transmute([]u8)string(
		"oid,uid,total\n1,10,120\n2,20,80\n3,99,50\n",
	)); defer delete(orders_csv)

	nested_json := write_tmp_file(t, dir, "nested.json", transmute([]u8)string(
		`{"min":10,"orders":[{"id":1,"uid":10,"items":[{"sku":"A","p":15},{"sku":"B","p":5}]},{"id":2,"uid":20,"items":[{"sku":"C","p":25}]}],"users":[{"id":10,"name":"ada"},{"id":20,"name":"grace"}]}`,
	)); defer delete(nested_json)

	html_file := write_tmp_file(t, dir, "page.html", transmute([]u8)string(
		`<html><body><table><tr><td>k2</td><td>v2</td></tr><tr><td>k1</td><td>v1</td></tr></table></body></html>`,
	)); defer delete(html_file)

	yaml_file := write_tmp_file(t, dir, "cfg.yaml", transmute([]u8)string(
		"items:\n  - name: api\n    port: 8080\n  - name: db\n    port: 5432\n",
	)); defer delete(yaml_file)

	// 1. Quoted file URI in FROM & JOIN (works without -n / stdin!), plus `--infer` and `--to csv`.
	{
		q := strings.concatenate({`SELECT u.name, o.total FROM '`, users, `' AS u JOIN '`, orders_csv, `' AS o ON u.id = o.uid ORDER BY u.name`})
		defer delete(q)
		r := invoke({"--infer", "--to", "csv", "--sql", q})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "name,total\nada,120\ngrace,80\n")
	}

	// 2. RIGHT / FULL OUTER JOIN & USING + `--argjson` bind parameters.
	{
		q := strings.concatenate({`SELECT u.name, o.total FROM '`, orders_csv, `' AS o RIGHT OUTER JOIN '`, users, `' AS u ON o.uid = u.id ORDER BY u.name`})
		defer delete(q)
		r := invoke({"-c", "--infer", "--sql", q})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"name\":\"ada\",\"total\":120}\n{\"name\":\"grace\",\"total\":80}\n{\"name\":\"linus\",\"total\":null}\n")
	}
	{
		r := invoke({"-c", "--argjson", "min_port", "6000", "--sql", `SELECT name, port FROM input.items WHERE port >= $min_port`, yaml_file})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"name\":\"api\",\"port\":8080}\n")
	}

	// 3. UNNEST WITH ORDINALITY & correlated LATERAL over JSON.
	{
		r := invoke({
			"-c",
			"--sql",
			`SELECT o.id, top.sku, top.ord FROM input.orders o CROSS JOIN LATERAL (SELECT it.item.sku AS sku, it.ord FROM UNNEST(o.items) WITH ORDINALITY AS it(item, ord) WHERE it.item.p >= 10) AS top ORDER BY o.id, top.ord`,
			nested_json,
		})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"id\":1,\"sku\":\"A\",\"ord\":1}\n{\"id\":2,\"sku\":\"C\",\"ord\":1}\n")
	}

	// 4. Multi-threaded `--threads 4` streaming SQL JOIN using `Shared_Join_Cache`!
	{
		orders_nd := write_tmp_file(t, dir, "stream_orders.ndjson", transmute([]u8)string(
			"{\"oid\":1,\"uid\":10}\n{\"oid\":2,\"uid\":20}\n{\"oid\":3,\"uid\":99}\n",
		)); defer delete(orders_nd)
		with_u := strings.concatenate({"users=", users}); defer delete(with_u)
		r := invoke({"-c", "--threads", "4", "--with", with_u, "--sql", `SELECT o.oid, u.name FROM input o LEFT JOIN users u ON o.uid = u.id`, orders_nd})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"oid\":1,\"name\":\"ada\"}\n{\"oid\":2,\"name\":\"grace\"}\n{\"oid\":3,\"name\":null}\n")
	}

	// 5. Cross-language CLI: `jq` -> `~sql(...)` with 2nd-arg bindings & `--explain` embed lines!
	{
		r := invoke({
			"-c", "-M", "--explain",
			`~sql("SELECT o.id, u.name FROM orders o JOIN users u ON o.uid = u.id ORDER BY o.id"; {orders: .orders, users: .users})`,
			nested_json,
		})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "embed [transform _] ~sql("), r.stderr)
		testing.expect_value(t, r.stdout, "{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"grace\"}\n")
	}

	// 6. Cross-language CLI: `--sql` -> `FROM ~jq(...)`, `FROM ~css(...)` over HTML, and `check --sql --filter` with `FROM ~jq`!
	{
		r := invoke({
			"-c", "-M", "--explain",
			"--sql", `SELECT id, ARRAY(~jsonpath('$.items[*].sku', o)) AS skus FROM ~jq('.orders[]') AS o ORDER BY id`,
			nested_json,
		})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "embed [table main] ~jq("), r.stderr)
		testing.expect_value(t, r.stdout, "{\"id\":1,\"skus\":[\"A\",\"B\"]}\n{\"id\":2,\"skus\":[\"C\"]}\n")
	}
	{
		r := invoke({"-c", "--sql", `SELECT td[0] AS k, td[1] AS v FROM ~css('table tr') ORDER BY k`, html_file})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"k\":\"k1\",\"v\":\"v1\"}\n{\"k\":\"k2\",\"v\":\"v2\"}\n")
	}
	{
		sc := write_tmp_file(t, dir, "nested.schema.json", transmute([]u8)string(
			`{"type":"object","additionalProperties":false,"properties":{"orders":{"type":"array","items":{"type":"object","additionalProperties":false,"properties":{"id":{"type":"integer"}}}}}}`,
		)); defer delete(sc)
		r_bad := invoke({"check", "--sql", "--filter", `SELECT idd FROM ~jq('.orders[]')`, "--schema", sc})
		defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
		testing.expect(t, strings.contains(r_bad.stderr, `did you mean "id"?`), r_bad.stderr)
	}

	// 7. Pipeline document-lifetime safety (ASan): multi-file NDJSON `SELECT * ORDER BY`,
	// NDJSON `GROUP BY` + `ARRAY_AGG(nested)` + `MIN(str)`, and HTML `FROM ~css` with `AS t(item)` & CTE!
	{
		nd1 := write_tmp_file(t, dir, "p1.ndjson", transmute([]u8)string(
			"{\"id\":3,\"grp\":\"b\",\"meta\":{\"note\":\"from-file-one-long-text\"},\"label\":\"zebra-label-long\"}\n" +
			"{\"id\":1,\"grp\":\"a\",\"meta\":{\"note\":\"first-record-long-text\"},\"label\":\"alpha-label-long\"}\n",
		)); defer delete(nd1)
		nd2 := write_tmp_file(t, dir, "p2.ndjson", transmute([]u8)string(
			"{\"id\":2,\"grp\":\"b\",\"meta\":{\"note\":\"from-file-two-long-text\"},\"label\":\"beta-label-long\"}\n",
		)); defer delete(nd2)

		r_ord := invoke({"-c", "--sql", `SELECT * FROM _ ORDER BY id`, nd1, nd2})
		defer run_out_destroy(&r_ord)
		testing.expect_value(t, r_ord.code, 0)
		testing.expect_value(t, r_ord.stdout,
			"{\"id\":1,\"grp\":\"a\",\"meta\":{\"note\":\"first-record-long-text\"},\"label\":\"alpha-label-long\"}\n" +
			"{\"id\":2,\"grp\":\"b\",\"meta\":{\"note\":\"from-file-two-long-text\"},\"label\":\"beta-label-long\"}\n" +
			"{\"id\":3,\"grp\":\"b\",\"meta\":{\"note\":\"from-file-one-long-text\"},\"label\":\"zebra-label-long\"}\n",
		)

		r_grp := invoke({"-c", "--sql", `SELECT grp, ARRAY_AGG(meta) AS metas, MIN(label) AS first_lbl FROM _ GROUP BY grp ORDER BY grp`, nd1, nd2})
		defer run_out_destroy(&r_grp)
		testing.expect_value(t, r_grp.code, 0)
		testing.expect_value(t, r_grp.stdout,
			"{\"grp\":\"a\",\"metas\":[{\"note\":\"first-record-long-text\"}],\"first_lbl\":\"alpha-label-long\"}\n" +
			"{\"grp\":\"b\",\"metas\":[{\"note\":\"from-file-one-long-text\"},{\"note\":\"from-file-two-long-text\"}],\"first_lbl\":\"beta-label-long\"}\n",
		)

		ul_html := write_tmp_file(t, dir, "list.html", transmute([]u8)string(`<ul><li>alpha</li><li>beta</li></ul>`))
		defer delete(ul_html)

		r_css1 := invoke({"-c", "--sql", `SELECT item FROM ~css('li') AS t(item) ORDER BY item DESC`, ul_html})
		defer run_out_destroy(&r_css1)
		testing.expect_value(t, r_css1.code, 0)
		testing.expect_value(t, r_css1.stdout, "{\"item\":\"beta\"}\n{\"item\":\"alpha\"}\n")

		r_css2 := invoke({"-c", "--sql", `WITH items AS (SELECT value FROM ~css('li')) SELECT value FROM items ORDER BY value DESC`, ul_html})
		defer run_out_destroy(&r_css2)
		testing.expect_value(t, r_css2.code, 0)
		testing.expect_value(t, r_css2.stdout, "{\"value\":\"beta\"}\n{\"value\":\"alpha\"}\n")
	}
}

@(test)
cli_sql_embeds_parallel_and_check_filter :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	users := write_tmp_file(t, dir, "users.json", transmute([]u8)string(
		`[{"id":1,"name":"ada"},{"id":2,"name":"grace"}]`,
	)); defer delete(users)

	// 1. `Spine_Parallel` on large JSON with `FROM input.items`, `FROM ~jq('.items[] | select(.ok)')`,
	//    and `FROM ~jsonpath('$.items[?@.ok == true]')`.
	{
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"items":[`)
		for i in 0 ..< 600 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `{"id":`)
			strings.write_int(&sb, i)
			strings.write_string(&sb, `,"ok":`)
			strings.write_string(&sb, "true" if i % 2 == 0 else "false")
			strings.write_string(&sb, `,"pad":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}`)
		}
		strings.write_string(&sb, `]}`)
		big_nested := write_tmp_file(t, dir, "big_nested.json", transmute([]u8)strings.to_string(sb))
		defer delete(big_nested)

		r1 := invoke({"-c", "--threads", "2", "--sql", `SELECT id FROM input.items`, big_nested})
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		l1 := strings.split(strings.trim_space(r1.stdout), "\n"); defer delete(l1)
		testing.expect_value(t, len(l1), 600)
		testing.expect_value(t, l1[0], `{"id":0}`)
		testing.expect_value(t, l1[599], `{"id":599}`)

		r2 := invoke({"-c", "--threads", "2", "--sql", `SELECT id FROM ~jq('.items[] | select(.ok)')`, big_nested})
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		l2 := strings.split(strings.trim_space(r2.stdout), "\n"); defer delete(l2)
		testing.expect_value(t, len(l2), 300)

		r3 := invoke({"-c", "--threads", "2", "--sql", `SELECT id FROM ~jsonpath('$.items[?@.ok == true]')`, big_nested})
		defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 0)
		l3 := strings.split(strings.trim_space(r3.stdout), "\n"); defer delete(l3)
		testing.expect_value(t, len(l3), 300)
	}

	// 2. `jq -> ~sql` passes quoted URI and `--with` aux tables cleanly!
	{
		users_jq, users_jq_alloc := strings.replace_all(users, "\\", "\\\\"); defer if users_jq_alloc { delete(users_jq) }
		q_uri := strings.concatenate({`~sql("SELECT u.name FROM '`, users_jq, `' AS u ORDER BY u.id")`})
		defer delete(q_uri)
		r_uri := invoke({"-n", "-c", q_uri})
		defer run_out_destroy(&r_uri)
		testing.expect_value(t, r_uri.code, 0)
		testing.expect_value(t, r_uri.stdout, "{\"name\":\"ada\"}\n{\"name\":\"grace\"}\n")

		with_u := strings.concatenate({"users=", users}); defer delete(with_u)
		r_with := invoke({"-n", "-c", "--with", with_u, `~sql("SELECT name FROM users ORDER BY id")`})
		defer run_out_destroy(&r_with)
		testing.expect_value(t, r_with.code, 0)
		testing.expect_value(t, r_with.stdout, "{\"name\":\"ada\"}\n{\"name\":\"grace\"}\n")
	}

	// 3. Mixed `.json` + `.ndjson` multi-file SQL does not mismatch framing in parallel.
	{
		f_arr := write_tmp_file(t, dir, "mix1.json", transmute([]u8)string(`[{"id":1},{"id":2}]`))
		defer delete(f_arr)
		f_nd := write_tmp_file(t, dir, "mix2.ndjson", transmute([]u8)string("{\"id\":3}\n{\"id\":4}\n"))
		defer delete(f_nd)
		r_mix := invoke({"-c", "--threads", "2", "--sql", `SELECT id FROM _`, f_arr, f_nd})
		defer run_out_destroy(&r_mix)
		testing.expect_value(t, r_mix.code, 0)
		testing.expect_value(t, r_mix.stdout, "{\"id\":1}\n{\"id\":2}\n{\"id\":3}\n{\"id\":4}\n")
	}

	// 4. `WITH c AS (SELECT * FROM input) SELECT COUNT(*) FROM c` reads stdin via `sql.uses_main_input`.
	{
		r_cte := invoke({"-c", "--sql", `WITH c AS (SELECT * FROM input) SELECT COUNT(*) AS n FROM c`}, transmute([]u8)string(`[{"a":1},{"a":2},{"a":3}]`))
		defer run_out_destroy(&r_cte)
		testing.expect_value(t, r_cte.code, 0)
		testing.expect_value(t, strings.trim_space(r_cte.stdout), `{"n":3}`)
	}

	// 5. CLI verb & option edge cases:
	//    - `check --sql --filter` unwraps top-level JSON Schema `type: "array"` & forwards `--arg` `visible_vars`.
	//    - `--follow --sql` rejects blocking `.Pipeline` queries with usage error.
	//    - `--plan-out` works on no-main-input `--sql`.
	//    - `FROM '-'` reads stdin cleanly.
	{
		arr_sc := write_tmp_file(t, dir, "arr.schema.json", transmute([]u8)string(
			`{"type":"array","items":{"type":"object","additionalProperties":false,"properties":{"id":{"type":"integer"},"name":{"type":"string"}}}}`,
		)); defer delete(arr_sc)

		r_ok := invoke({"check", "--sql", "--arg", "target", "ada", "--filter", `SELECT id, name FROM input WHERE name = $target`, "--schema", arr_sc})
		defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_bad := invoke({"check", "--sql", "--filter", `SELECT nam FROM input`, "--schema", arr_sc})
		defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
		testing.expect(t, strings.contains(r_bad.stderr, `did you mean "name"?`), r_bad.stderr)

		log_f := write_tmp_file(t, dir, "tail.ndjson", transmute([]u8)string("{\"a\":1}\n"))
		defer delete(log_f)
		r_fol := invoke({"--follow", "--sql", `SELECT COUNT(*) FROM _`, log_f})
		defer run_out_destroy(&r_fol)
		testing.expect_value(t, r_fol.code, 2)
		testing.expect(t, strings.contains(r_fol.stderr, "blocking SQL"), r_fol.stderr)

		pin_p := write_tmp_file(t, dir, "nomain_pin.json", nil); defer delete(pin_p)
		r_pin := invoke({"-c", "--plan-out", pin_p, "--sql", `SELECT 1 + 2 AS s`})
		defer run_out_destroy(&r_pin)
		testing.expect_value(t, r_pin.code, 0)
		testing.expect_value(t, strings.trim_space(r_pin.stdout), `{"s":3}`)
		r_pin2 := invoke({"-c", "--plan-file", pin_p, "--sql", `SELECT 1 + 2 AS s`})
		defer run_out_destroy(&r_pin2)
		testing.expect_value(t, r_pin2.code, 0)

		r_dash := invoke({"-c", "--sql", `SELECT a FROM '-' ORDER BY a`}, transmute([]u8)string(`[{"a":2},{"a":1}]`))
		defer run_out_destroy(&r_dash)
		testing.expect_value(t, r_dash.code, 0)
		testing.expect_value(t, r_dash.stdout, "{\"a\":1}\n{\"a\":2}\n")
	}

	// 6. Multi-file `.Single` SQL pipeline (`ORDER BY`/`GROUP BY`) never wipes file 0 rows if file 1 runs.
	{
		mf1 := write_tmp_file(t, dir, "mf1.json", transmute([]u8)string(`[{"k":"a","v":10},{"k":"b","v":20}]`))
		defer delete(mf1)
		mf2 := write_tmp_file(t, dir, "mf2.json", transmute([]u8)string(`{"k":"a","v":5}`))
		defer delete(mf2)
		r_mf := invoke({"-c", "--sql", `SELECT k, SUM(v) AS s FROM _ GROUP BY k ORDER BY k`, mf1, mf2})
		defer run_out_destroy(&r_mf)
		testing.expect_value(t, r_mf.code, 0)
		testing.expect_value(t, r_mf.stdout, "{\"k\":\"a\",\"s\":15}\n{\"k\":\"b\",\"s\":20}\n")
	}

	// 7. Live CLI regressions: COUNT(*) / SELECT 1 over arrays, nested paths, `--with`, quoted URIs,
	//    `--threads 1` vs `--threads 2` parity, `eval_spine_collect` URI forwarding, `Embed_Var.is_aux`, and `halt_error`.
	{
		// COUNT(*) from quoted URI, `--with`, JSON array, and nested `input.items`.
		q_cnt_uri := strings.concatenate({`SELECT COUNT(*) AS n FROM '`, users, `'`})
		defer delete(q_cnt_uri)
		r_cu := invoke({"-c", "--sql", q_cnt_uri})
		defer run_out_destroy(&r_cu)
		testing.expect_value(t, r_cu.code, 0)
		testing.expect_value(t, strings.trim_space(r_cu.stdout), `{"n":2}`)

		with_u := strings.concatenate({"users=", users}); defer delete(with_u)
		r_cw := invoke({"-c", "--with", with_u, "--sql", `SELECT COUNT(*) AS n FROM users`})
		defer run_out_destroy(&r_cw)
		testing.expect_value(t, r_cw.code, 0)
		testing.expect_value(t, strings.trim_space(r_cw.stdout), `{"n":2}`)

		r_ca := invoke({"-c", "--sql", `SELECT COUNT(*) AS n FROM _`}, transmute([]u8)string(`[{"a":1},{"a":2},{"a":3}]`))
		defer run_out_destroy(&r_ca)
		testing.expect_value(t, r_ca.code, 0)
		testing.expect_value(t, strings.trim_space(r_ca.stdout), `{"n":3}`)

		nested_src := `{"items":[{"id":1},{"id":2},{"id":3},{"id":4}]}`
		r_cn := invoke({"-c", "--sql", `SELECT COUNT(*) AS n FROM input.items`}, transmute([]u8)nested_src)
		defer run_out_destroy(&r_cn)
		testing.expect_value(t, r_cn.code, 0)
		testing.expect_value(t, strings.trim_space(r_cn.stdout), `{"n":4}`)

		// Large nested JSON: `SELECT 1 FROM input.items` matches on `--threads 1` and `--threads 2`,
		// and `eval_spine_collect` forwards URI bindings into tail `~sql(...)` on `--threads 2`!
		big_sb := strings.builder_make(); defer strings.builder_destroy(&big_sb)
		strings.write_string(&big_sb, `{"items":[`)
		for i in 0 ..< 600 {
			if i > 0 { strings.write_byte(&big_sb, ',') }
			strings.write_string(&big_sb, `{"id":`)
			strings.write_int(&big_sb, i)
			strings.write_string(&big_sb, `,"pad":"yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy"}`)
		}
		strings.write_string(&big_sb, `]}`)
		big_p := write_tmp_file(t, dir, "big_spine_collect.json", transmute([]u8)strings.to_string(big_sb))
		defer delete(big_p)

		r_s1 := invoke({"-c", "--threads", "1", "--sql", `SELECT 1 AS k FROM input.items`, big_p})
		defer run_out_destroy(&r_s1)
		testing.expect_value(t, r_s1.code, 0)
		r_s2 := invoke({"-c", "--threads", "2", "--sql", `SELECT 1 AS k FROM input.items`, big_p})
		defer run_out_destroy(&r_s2)
		testing.expect_value(t, r_s2.code, 0)
		testing.expect_value(t, r_s1.stdout, r_s2.stdout)
		ls1 := strings.split(strings.trim_space(r_s1.stdout), "\n"); defer delete(ls1)
		testing.expect_value(t, len(ls1), 600)

		users_jq, users_jq_alloc := strings.replace_all(users, "\\", "\\\\"); defer if users_jq_alloc { delete(users_jq) }
		q_tail := strings.concatenate({`[.items[] | {id}] | ~sql("SELECT COUNT(id) AS n FROM '`, users_jq, `'")`})
		defer delete(q_tail)
		r_t1 := invoke({"-c", "--threads", "1", q_tail, big_p})
		defer run_out_destroy(&r_t1)
		testing.expect_value(t, r_t1.code, 0)
		testing.expect_value(t, strings.trim_space(r_t1.stdout), `{"n":2}`)

		r_t2 := invoke({"-c", "--threads", "2", q_tail, big_p})
		defer run_out_destroy(&r_t2)
		testing.expect_value(t, r_t2.code, 0)
		testing.expect_value(t, strings.trim_space(r_t2.stdout), `{"n":2}`)

		// Lexical `$x` and `--with x=...` do not collide across `jq -> ~sql`.
		with_x := strings.concatenate({"x=", users}); defer delete(with_x)
		r_ns := invoke({"-n", "-c", "--with", with_x, `1 as $x | ~sql("SELECT name, $x AS v FROM x ORDER BY id")`})
		defer run_out_destroy(&r_ns)
		testing.expect_value(t, r_ns.code, 0)
		testing.expect_value(t, r_ns.stdout, "{\"name\":\"ada\",\"v\":1}\n{\"name\":\"grace\",\"v\":1}\n")

		// Embedded `~jq('halt_error(3)')` surfaces non-zero exit code instead of succeeding with exit 0.
		r_he := invoke({"-c", "--sql", `SELECT ~jq('halt_error(3)') AS x FROM _`}, transmute([]u8)string(`[{"a":1}]`))
		defer run_out_destroy(&r_he)
		testing.expect(t, r_he.code != 0)

		// Streaming `LIMIT 2` across multiple JSON files and multiple NDJSON files stops at 2 rows total.
		lf1 := write_tmp_file(t, dir, "lim1.json", transmute([]u8)string(`[{"id":1},{"id":2},{"id":3}]`))
		defer delete(lf1)
		lf2 := write_tmp_file(t, dir, "lim2.json", transmute([]u8)string(`[{"id":4},{"id":5}]`))
		defer delete(lf2)
		lf3 := write_tmp_file(t, dir, "lim3.json", transmute([]u8)string(`[{"id":6}]`))
		defer delete(lf3)
		r_lj := invoke({"-c", "--sql", `SELECT id FROM _ LIMIT 2`, lf1, lf2, lf3})
		defer run_out_destroy(&r_lj)
		testing.expect_value(t, r_lj.code, 0)
		testing.expect_value(t, r_lj.stdout, "{\"id\":1}\n{\"id\":2}\n")

		ln1 := write_tmp_file(t, dir, "lim1.ndjson", transmute([]u8)string("{\"id\":10}\n"))
		defer delete(ln1)
		ln2 := write_tmp_file(t, dir, "lim2.ndjson", transmute([]u8)string("{\"id\":20}\n{\"id\":30}\n"))
		defer delete(ln2)
		r_ln := invoke({"-c", "--sql", `SELECT id FROM _ LIMIT 2`, ln1, ln2})
		defer run_out_destroy(&r_ln)
		testing.expect_value(t, r_ln.code, 0)
		testing.expect_value(t, r_ln.stdout, "{\"id\":10}\n{\"id\":20}\n")
	}
}

@(test)
cli_sql_join_embedded_jq_partial :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	users := write_tmp_file(t, dir, "users.json", transmute([]u8)string(
		`[{"id":1,"name":"Alice","extra":"unused"},{"id":2,"name":"Bob","extra":"unused"}]`,
	)); defer delete(users)

	events := write_tmp_file(t, dir, "events.json", transmute([]u8)string(
		`{"meta":"ignored","orders":[{"uid":1,"total":120,"note":"first"},{"uid":2,"total":80,"note":"second"},{"uid":1,"total":200,"note":"third"}]}`,
	)); defer delete(events)

	u_sql, u_alloc := strings.replace_all(users, "'", "''"); defer if u_alloc { delete(u_sql) }
	e_sql, e_alloc := strings.replace_all(events, "'", "''"); defer if e_alloc { delete(e_sql) }

	// README JOIN ~jq('.orders[]', 'events.json') query with partial-demand pruning on both aux files.
	{
		q := strings.concatenate({
			`SELECT u.name, o.total FROM '`, u_sql, `' AS u JOIN ~jq('.orders[]', '`, e_sql, `') AS o ON u.id = o.uid ORDER BY o.total`,
		})
		defer delete(q)
		re := invoke({"-c", "--explain", "--sql", q})
		defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 0)
		testing.expect(t, strings.contains(re.stderr, "partial"), re.stderr)

		r := invoke({"-c", "--sql", q})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"name\":\"Bob\",\"total\":80}\n{\"name\":\"Alice\",\"total\":120}\n{\"name\":\"Alice\",\"total\":200}\n")
	}

	// Fused streaming loop inside embedded ~jq (`.orders[] | select(...)`) on partial aux document.
	{
		q := strings.concatenate({
			`SELECT u.name, o.total FROM '`, u_sql, `' AS u JOIN ~jq('.orders[] | select(.total > 100)', '`, e_sql, `') AS o ON u.id = o.uid ORDER BY o.total`,
		})
		defer delete(q)
		r := invoke({"-c", "--sql", q})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"name\":\"Alice\",\"total\":120}\n{\"name\":\"Alice\",\"total\":200}\n")
	}
}

@(test)
cli_sql_embed_jq_error_and_slurp_csv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	cities := write_tmp_file(t, dir, "cities.csv", transmute([]u8)string(
		"city,pop\nOslo,700\nBergen,290\nTrondheim,210\n",
	)); defer delete(cities)

	// Non-slurped framed CSV passes each row object to `~jq('.[] | .city')`, so `.[]` yields string values.
	// The embedded jq error must format the real jq error message rather than the operand string `"Oslo"`.
	{
		r := invoke({"-c", "--sql", `SELECT * FROM ~jq('.[] | .city')`, cities})
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0)
		testing.expect(t, strings.contains(r.stderr, `Cannot index string with string ("city")`), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, ": Oslo"), r.stderr)
	}

	// With `-s`/`--slurp`, CSV rows are collected into one array before feeding `--sql`.
	{
		r := invoke({"-c", "-s", "--infer", "--sql", `SELECT city, pop FROM ~jq('.[] | select(.pop > 250)') ORDER BY pop DESC`, cities})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"city\":\"Oslo\",\"pop\":700}\n{\"city\":\"Bergen\",\"pop\":290}\n")
	}

	// Streaming (non-pipeline) `--sql -s` with `FROM ~jq('.[] | ...')` over CSV.
	{
		r := invoke({"-c", "-s", "--sql", `SELECT city FROM ~jq('.[] | {city: .city}')`, cities})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"city\":\"Oslo\"}\n{\"city\":\"Bergen\"}\n{\"city\":\"Trondheim\"}\n")
	}
}

@(test)
cli_sql_parallel_join_and_budget_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	users := write_tmp_file(t, dir, "users.json", transmute([]u8)string(
		`[{"id":1,"name":"Alice"},{"id":2,"name":"Bob"}]`,
	)); defer delete(users)

	sb := strings.builder_make(); defer strings.builder_destroy(&sb)
	for i in 0 ..< 1600 {
		uid := (i % 2) + 1
		strings.write_string(&sb, `{"uid":`)
		strings.write_int(&sb, uid)
		strings.write_string(&sb, `,"amount":`)
		strings.write_int(&sb, 10 + (i % 7))
		strings.write_string(&sb, `,"pad":"0123456789abcdef0123456789abcdef"}`)
		strings.write_byte(&sb, '\n')
	}
	orders := write_tmp_file(t, dir, "orders.ndjson", transmute([]u8)strings.to_string(sb))
	defer delete(orders)

	with_u := strings.concatenate({"users=", users}); defer delete(with_u)
	q_join := `SELECT u.name, COUNT(*) AS n, SUM(i.amount) AS total FROM input AS i JOIN users AS u ON i.uid = u.id GROUP BY u.name ORDER BY u.name`
	r1 := invoke({"-c", "--threads", "1", "--with", with_u, "--sql", q_join, orders})
	defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)

	r4 := invoke({"-c", "--threads", "4", "--with", with_u, "--sql", q_join, orders})
	defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, r1.stdout)

	// `--max-steps` on a parallel-eligible SQL pipeline must enforce the step budget deterministically (serial fallback).
	q_grp := `SELECT uid, COUNT(*) AS n, SUM(amount) AS total FROM input GROUP BY uid ORDER BY uid`
	rs1 := invoke({"-c", "--threads", "1", "--max-steps", "50", "--sql", q_grp, orders})
	defer run_out_destroy(&rs1)
	rs4 := invoke({"-c", "--threads", "4", "--max-steps", "50", "--sql", q_grp, orders})
	defer run_out_destroy(&rs4)
	testing.expect(t, rs1.code != 0)
	testing.expect_value(t, rs4.code, rs1.code)
}

@(test)
cli_sql_strictness_and_duckdb_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	emp_f := write_tmp_file(t, dir, "emp.csv", transmute([]u8)string("id,name,salary\n1,Ada,100\n2,Bob,200\n")); defer delete(emp_f)

	// 1. Unknown column & unknown table fail closed by default; `--null-missing-columns` restores JSON absent-key NULL.
	{
		r := invoke({"--sql", "SELECT nope FROM _", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "unknown column: nope"), r.stderr)
	}
	{
		r := invoke({"--sql", "SELECT * FROM ghost", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "unknown table"), r.stderr)
	}
	{
		r := invoke({"--sql", "SELECT _.* FROM _ JOIN ghost ON _.id = ghost.id", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "unknown table"), r.stderr)
	}
	{
		r := invoke_str({"-c", `~sql("SELECT id FROM nope")`}, `[{"id":1}]`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "unknown table"), r.stderr)
	}
	{
		r := invoke_str({"--sql", "--null-missing-columns", "-c", "SELECT nope FROM _"}, `{"id":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"nope\":null}\n")
	}
	{
		// The column-only opt-in must never make an unknown table read the main input.
		r := invoke_str({"--sql", "--null-missing-columns", "-c", "SELECT * FROM ghost"}, `{"id":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "unknown table"), r.stderr)
	}

	{
		// Removed `--permissive` suggests its replacement (with `--sql`), not a fuzzy near-match.
		r := invoke_str({"--sql", "--permissive", "-c", "SELECT nope FROM _"}, `{"id":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "Unknown option --permissive; did you mean --null-missing-columns with --sql?"), r.stderr)
	}

	// 2. Case-insensitive unquoted identifiers, alias visibility in WHERE, NULLS LAST default, round-on-cast.
	{
		r := invoke({"--sql", "-c", "SELECT ID, NAME FROM _ WHERE ID = '1'", emp_f}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "CI SELECT failed: code=%d stderr=%s", r.code, r.stderr)
		testing.expect_value(t, r.stdout, "{\"ID\":\"1\",\"NAME\":\"Ada\"}\n")
	}
	{
		r := invoke({"--sql", "--infer", "-c", "SELECT name, salary * 2 AS doubled FROM _ WHERE doubled > 300", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"name\":\"Bob\",\"doubled\":400}\n")
	}
	{
		nd := `{"x":2}` + "\n" + `{"x":null}` + "\n" + `{"x":1}` + "\n"
		r_asc := invoke_str({"--sql", "-c", "SELECT x FROM _ ORDER BY x ASC"}, nd); defer run_out_destroy(&r_asc)
		testing.expect_value(t, r_asc.code, 0)
		testing.expect_value(t, r_asc.stdout, "{\"x\":1}\n{\"x\":2}\n{\"x\":null}\n")

		r_desc := invoke_str({"--sql", "-c", "SELECT x FROM _ ORDER BY x DESC"}, nd); defer run_out_destroy(&r_desc)
		testing.expect_value(t, r_desc.code, 0)
		testing.expect_value(t, r_desc.stdout, "{\"x\":2}\n{\"x\":1}\n{\"x\":null}\n")
	}
	{
		r := invoke_str({"--sql", "-c", "SELECT CAST(12.9 AS INTEGER) AS n"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"n\":13}\n")
	}

	// 3. Exact integer SUM above 2^53 and 2^63, SELECT * duplicate disambiguation, SELECT 1 single row, LIMIT/OFFSET $param.
	{
		big := `{"v":9007199254740992}` + "\n" + `{"v":1}` + "\n"
		r := invoke_str({"--sql", "-c", "SELECT SUM(v) AS s FROM _"}, big); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"s\":9007199254740993}\n")
	}
	{
		huge := `{"v":9223372036854775807}` + "\n" + `{"v":1}` + "\n"
		r := invoke_str({"--sql", "-c", "SELECT SUM(v) AS s FROM _"}, huge); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"s\":9223372036854775808}\n")
	}
	{
		r := invoke({"--sql", "-c", "SELECT 1 AS one", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"one\":1}\n")
	}
	{
		r := invoke({"--sql", "--arg", "lim", "1", "-c", "SELECT id FROM _ LIMIT $lim", emp_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"id\":\"1\"}\n")
	}
	{
		r := invoke_str({"--sql", "-c", "--argjson", "lim", "2", "--argjson", "off", "1", "SELECT id FROM input ORDER BY id LIMIT $lim OFFSET $off"}, `[{"id":1},{"id":2},{"id":3},{"id":4}]`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"id\":2}\n{\"id\":3}\n")
	}
	{
		r := invoke_str({"--sql", "-c", "SELECT 1 AS a, 2 AS a"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":1,\"a_2\":2}\n")
	}

	// 4. Long (>126B) duplicate aliases, LEFT JOIN NULL row unqualified lookup, NDJSON duplicate aliases,
	//    mixed quoted/unquoted nested path, TO_TIMESTAMP truncation, `--null-missing-columns` without `--sql`, and `--no-file-refs`.
	{
		long_k := strings.repeat("k", 130); defer delete(long_k)
		q := strings.concatenate({"SELECT 1 AS ", long_k, ", 2 AS ", long_k}); defer delete(q)
		r := invoke_str({"--sql", "-c", q}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "_2\":2"), r.stdout)
	}
	{
		r_f := write_tmp_file(t, dir, "depts.json", transmute([]u8)string(`[{"id":1,"dept":"eng"}]`)); defer delete(r_f)
		with_arg := strings.concatenate({"depts=", r_f}); defer delete(with_arg)
		r := invoke_str({"--sql", "--with", with_arg, "-c", "SELECT _.id, dept FROM _ LEFT JOIN depts ON _.id = depts.id"}, `[{"id":1},{"id":2}]`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"id\":1,\"dept\":\"eng\"}\n{\"id\":2,\"dept\":null}\n")
	}
	{
		r := invoke_str({"--sql", "--from", "ndjson", "-c", "SELECT a AS x, b AS x FROM _"}, "{\"a\":1,\"b\":2}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"x\":1,\"x_2\":2}\n")
	}
	{
		// Mixed unquoted/quoted nested path (`meta."CITY"`): quoted nested step stays case-sensitive.
		r := invoke_str({"--sql", "--from", "ndjson", "-c", `SELECT * FROM _ WHERE meta."CITY" = 'nyc'`}, "{\"meta\":{\"city\":\"nyc\"}}\n{\"meta\":{\"CITY\":\"nyc\"}}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"meta\":{\"CITY\":\"nyc\"}}\n")
	}
	{
		r := invoke_str({"--sql", "--null-missing-columns", "--from", "ndjson", "-c", `SELECT * FROM _ WHERE meta."CITY" = 'nyc'`}, "{\"meta\":{\"city\":\"nyc\"}}\n{\"meta\":{\"CITY\":\"nyc\"}}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"meta\":{\"CITY\":\"nyc\"}}\n")
	}
	{
		r := invoke_str({"--sql", "-c", "SELECT TO_TIMESTAMP(0.9) AS ts"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"ts\":\"1970-01-01T00:00:00Z\"}\n")
	}
	{
		r := invoke_str({"--null-missing-columns", "."}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--null-missing-columns requires --sql"), r.stderr)
	}
	{
		// `--no-file-refs` disables SQL quoted file URI loading (direct SQL and jq `~sql(...)`).
		r1 := invoke({"--sql", "--no-file-refs", "SELECT a FROM 'u.json'"}, transmute([]u8)string(`[]`))
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 2)
		testing.expect(t, strings.contains(r1.stderr, "--no-file-refs"), r1.stderr)

		r2 := invoke({"--no-file-refs", `~sql("SELECT a FROM 'u.json'")`}, transmute([]u8)string(`[]`))
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 2)
		testing.expect(t, strings.contains(r2.stderr, "--no-file-refs"), r2.stderr)
	}
}

@(test)
cli_sql_window_recursive_subquery_pivot_describe :: proc(t: ^testing.T) {
	testkit.deadline(t)

	rows := `[{"dept":"eng","name":"ada","sal":100},{"dept":"eng","name":"grace","sal":120},{"dept":"ops","name":"linus","sal":90}]`

	// Window function OVER()
	rw := invoke_str({"-c", "--sql", "SELECT name, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY sal DESC) AS rn FROM input ORDER BY name"}, rows); defer run_out_destroy(&rw)
	testing.expectf(t, rw.code == 0, "SQL OVER() failed: %s", rw.stderr)
	testing.expect_value(t, rw.stdout, "{\"name\":\"ada\",\"rn\":2}\n{\"name\":\"grace\",\"rn\":1}\n{\"name\":\"linus\",\"rn\":1}\n")

	// WITH RECURSIVE
	rr := invoke_str({"-c", "-n", "--sql", "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 4) SELECT x FROM cnt"}, ""); defer run_out_destroy(&rr)
	testing.expectf(t, rr.code == 0, "SQL WITH RECURSIVE failed: %s", rr.stderr)
	testing.expect_value(t, rr.stdout, "{\"x\":1}\n{\"x\":2}\n{\"x\":3}\n{\"x\":4}\n")

	// Correlated subquery
	rsub := invoke_str({"-c", "--sql", "SELECT e.name FROM input e WHERE e.sal > (SELECT AVG(e2.sal) FROM input e2 WHERE e2.dept = e.dept)"}, rows); defer run_out_destroy(&rsub)
	testing.expectf(t, rsub.code == 0, "SQL correlated subquery failed: %s", rsub.stderr)
	testing.expect_value(t, rsub.stdout, "{\"name\":\"grace\"}\n")

	// PIVOT
	piv_in := `[{"dept":"eng","q":"Q1","v":10},{"dept":"eng","q":"Q2","v":20},{"dept":"ops","q":"Q1","v":5}]`
	rpiv := invoke_str({"-c", "--sql", "PIVOT input ON q USING SUM(v) GROUP BY dept"}, piv_in); defer run_out_destroy(&rpiv)
	testing.expectf(t, rpiv.code == 0, "SQL PIVOT failed: %s", rpiv.stderr)
	testing.expect(t, strings.contains(rpiv.stdout, `"dept":"eng"`), rpiv.stdout)
	testing.expect(t, strings.contains(rpiv.stdout, `"Q1":10`), rpiv.stdout)
	testing.expect(t, strings.contains(rpiv.stdout, `"Q2":20`), rpiv.stdout)

	// DESCRIBE & SUMMARIZE
	rdesc := invoke_str({"-c", "--sql", "DESCRIBE input"}, rows); defer run_out_destroy(&rdesc)
	testing.expectf(t, rdesc.code == 0, "SQL DESCRIBE failed: %s", rdesc.stderr)
	testing.expect(t, strings.contains(rdesc.stdout, `"column_name":"sal"`), rdesc.stdout)

	rsumm := invoke_str({"-c", "--sql", "SUMMARIZE input"}, rows); defer run_out_destroy(&rsumm)
	testing.expectf(t, rsumm.code == 0, "SQL SUMMARIZE failed: %s", rsumm.stderr)
	testing.expect(t, strings.contains(rsumm.stdout, `"column_name":"sal"`), rsumm.stdout)
	testing.expect(t, strings.contains(rsumm.stdout, `"max":120`), rsumm.stdout)
}

@(test)
cli_sql_csv_hint_uri_single_obj_and_error_filename :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. S1-02: SQL CSV string-vs-number hint for both FROM input and URI FROM 'cities.csv'.
	cities_csv := "city,pop\nA,100\nB,900\n"
	cities_f := write_tmp_file(t, dir, "cities.csv", transmute([]u8)cities_csv); defer delete(cities_f)

	r_in := invoke_str({"--from", "csv", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv); defer run_out_destroy(&r_in)
	testing.expect_value(t, r_in.code, 0)
	testing.expect(t, strings.contains(r_in.stderr, "pass --infer"), r_in.stderr)
	testing.expect_value(t, strings.count(r_in.stderr, "pass --infer"), 1)

	r_in_inf := invoke_str({"--from", "csv", "--infer", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv); defer run_out_destroy(&r_in_inf)
	testing.expect_value(t, r_in_inf.code, 0)
	testing.expect_value(t, r_in_inf.stderr, "")
	testing.expect_value(t, r_in_inf.stdout, "{\"n\":1}\n")

	q_cities := strings.concatenate({"SELECT city FROM '", cities_f, "' WHERE pop > 500"}); defer delete(q_cities)
	r_uri := invoke({"--sql", "-c", q_cities}); defer run_out_destroy(&r_uri)
	testing.expect_value(t, r_uri.code, 0)
	testing.expect(t, strings.contains(r_uri.stderr, "pass --infer"), r_uri.stderr)
	testing.expect_value(t, strings.count(r_uri.stderr, "pass --infer"), 1)

	r_uri_inf := invoke({"--infer", "--sql", "-c", q_cities}); defer run_out_destroy(&r_uri_inf)
	testing.expect_value(t, r_uri_inf.code, 0)
	testing.expect_value(t, r_uri_inf.stderr, "")
	testing.expect_value(t, r_uri_inf.stdout, "{\"city\":\"B\"}\n")

	// 2. Single-object YAML/JSON URI (`SELECT metadata.name FROM 'k8s.yaml'`).
	k8s_f := write_tmp_file(t, dir, "k8s.yaml", transmute([]u8)string("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: app-cfg\n")); defer delete(k8s_f)
	q_k8s := strings.concatenate({"SELECT metadata.name AS n FROM '", k8s_f, "'"}); defer delete(q_k8s)
	r_k8s := invoke({"--sql", "-c", q_k8s}); defer run_out_destroy(&r_k8s)
	testing.expectf(t, r_k8s.code == 0, "SQL single-object YAML URI failed: %s", r_k8s.stderr)
	testing.expect_value(t, r_k8s.stdout, "{\"n\":\"app-cfg\"}\n")

	// 3. S3-18: SQL runtime error on URI source reports the URI filename (not `<null>`).
	q_bad := strings.concatenate({"SELECT nope FROM '", k8s_f, "'"}); defer delete(q_bad)
	r_bad := invoke({"--sql", "-c", q_bad}); defer run_out_destroy(&r_bad)
	testing.expect_value(t, r_bad.code, 5)
	testing.expect(t, strings.contains(r_bad.stderr, "k8s.yaml"), r_bad.stderr)
	testing.expect(t, !strings.contains(r_bad.stderr, "<null>"), r_bad.stderr)

	// Without `-n` and without a URI, pure SQL error reports `<sql>` (not `<null>`).
	r_pure := invoke({"--sql", "-c", "SELECT CAST('abc' AS INT) AS n"}); defer run_out_destroy(&r_pure)
	testing.expect_value(t, r_pure.code, 5)
	testing.expect(t, strings.contains(r_pure.stderr, "<sql>"), r_pure.stderr)
	testing.expect(t, !strings.contains(r_pure.stderr, "<null>"), r_pure.stderr)
}

@(test)
cli_balanced_embeds_and_jq_embed_host :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	data_f := write_tmp_file(t, dir, "data.json", transmute([]u8)string(
		`{"services":[{"name":"api","env":"prod","cost":10},{"name":"api","env":"dev","cost":99},{"name":"db","env":"prod","cost":20}]}`,
	)); defer delete(data_f)

	// 1. jq -> `~sql{ ... }` without quote escaping.
	r1 := invoke({"-c", `.services | ~sql{ SELECT name, SUM(cost) AS c FROM _ WHERE env = 'prod' GROUP BY name ORDER BY name }`, data_f})
	defer run_out_destroy(&r1)
	testing.expectf(t, r1.code == 0, "jq ~sql{} failed: %s", r1.stderr)
	testing.expect_value(t, r1.stdout, "{\"name\":\"api\",\"c\":10}\n{\"name\":\"db\",\"c\":20}\n")

	// 2. `--sql` -> `FROM ~jq{ ... }` + `SELECT ~jq{ ... }(col)`.
	r2 := invoke({"-c", "--sql", `SELECT s.name, ~jq{ .cost * 2 }(s) AS doubled FROM ~jq{ .services[] | select(.env == "prod") } AS s ORDER BY s.name`, data_f})
	defer run_out_destroy(&r2)
	testing.expectf(t, r2.code == 0, "sql ~jq{} failed: %s", r2.stderr)
	testing.expect_value(t, r2.stdout, "{\"name\":\"api\",\"doubled\":20}\n{\"name\":\"db\",\"doubled\":40}\n")

	// 3. `~sql#{ ... }#` raw delimiter and `cli_worker_setup` `embed_host` forwarding (`now` + `stderr` in jq -> ~sql -> ~jq).
	r3 := invoke_str({"-c", `~sql#{ SELECT ~jq{ (now > 1000000000) } AS ok, 'C:\' AS p FROM _ }#`}, `{"x":1}`)
	defer run_out_destroy(&r3)
	testing.expectf(t, r3.code == 0, "jq ~sql#{} embed_host failed: %s", r3.stderr)
	testing.expect_value(t, r3.stdout, "{\"ok\":true,\"p\":\"C:\\\\\"}\n")
}

@(test)
cli_sql_group_dup_keys_last_wins :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	dup_src := "{\"a\":1,\"b\":2}\n" + "{\"a\":1,\"b\":2,\"a\":3}\n"
	f := write_tmp_file(t, dir, "dup.ndjson", transmute([]u8)dup_src); defer delete(f)
	// Last duplicate wins (query-mode default policy; `--dups all` is
	// rejected in query mode on this branch), exercised serial and parallel.
	for threads in ([2]bool{false, true}) {
		args := make([dynamic]string, 0, 9)
		defer delete(args)
		if threads {
			append(&args, "--threads", "1")
		}
		append(&args, "--sql", "-c", "SELECT a, COUNT(*) AS n, SUM(a) AS s FROM _ GROUP BY a ORDER BY a", f)
		r := invoke(args[:]); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":1,\"n\":1,\"s\":1}\n{\"a\":3,\"n\":1,\"s\":3}\n")
	}
}

@(test)
cli_sql_parquet_groupby_long_col_name :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := `[` +
		`{"country_code":"DE","v":1},` +
		`{"country_code":"PL","v":2},` +
		`{"country_code":"US","v":3},` +
		`{"country_code":"DE","v":4},` +
		`{"country_code":"US","v":5},` +
		`{"country_code":"US","v":6}` +
		`]`
	rpq := invoke_str({"fmt", "--from", "json", "--to", "parquet"}, src); defer run_out_destroy(&rpq)
	testing.expectf(t, rpq.code == 0, "fmt to parquet failed: %s", rpq.stderr)
	pq_f := write_tmp_file(t, dir, "countries.parquet", transmute([]u8)rpq.stdout); defer delete(pq_f)

	want := "{\"country_code\":\"DE\",\"n\":2}\n{\"country_code\":\"PL\",\"n\":1}\n{\"country_code\":\"US\",\"n\":3}\n"
	for nmc in ([2]bool{false, true}) {
		args := [?]string{"--sql", "-c", "SELECT country_code, COUNT(*) AS n FROM _ GROUP BY country_code ORDER BY country_code", pq_f}
		nmc_args := [?]string{"--null-missing-columns", "--sql", "-c", "SELECT country_code, COUNT(*) AS n FROM _ GROUP BY country_code ORDER BY country_code", pq_f}
		r := invoke(nmc_args[:] if nmc else args[:]); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "nmc=%v failed: %s", nmc, r.stderr)
		testing.expect_value(t, r.stdout, want)
	}
}
