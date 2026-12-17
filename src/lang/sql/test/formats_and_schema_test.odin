package sql_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/schema"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:stury"
import "stury:testkit"

@(private = "file")
Str_Buf :: struct {
	rows:  [dynamic]string,
	alloc: runtime.Allocator,
}

@(private = "file")
destroy_str_buf :: proc(b: ^Str_Buf) {
	for s in b.rows {
		delete(s, b.alloc)
	}
	delete(b.rows)
}

@(private = "file")
str_buf_emit :: proc(ctx: rawptr, bytes: []u8) -> bool {
	b := (^Str_Buf)(ctx)
	append(&b.rows, strings.clone(string(bytes), b.alloc))
	return true
}

@(test)
cross_format_stury_sql_eval :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, cerr := stury.sql_compile(`SELECT name, CAST(port AS INT) AS port FROM _ WHERE CAST(port AS INT) >= 8000 ORDER BY port`)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer stury.sql_destroy(prog)

	want := [?]string{
		`{"name":"api","port":8080}`,
		`{"name":"admin","port":9000}`,
	}

	// 1. JSON array
	{
		src := `[{"name":"web","port":80},{"name":"admin","port":9000},{"name":"api","port":8080}]`
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(prog, transmute([]u8)src, engine.spec_of_id(.Json), str_buf_emit, &buf)
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf.rows), len(want))
		for w, i in want {
			if i < len(buf.rows) {
				testing.expect_value(t, buf.rows[i], w)
			}
		}
	}

	// 2. NDJSON
	{
		src := "{\"name\":\"web\",\"port\":80}\n{\"name\":\"admin\",\"port\":9000}\n{\"name\":\"api\",\"port\":8080}\n"
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(prog, transmute([]u8)src, engine.spec_of_id(.Json), str_buf_emit, &buf, {framing = .Lines})
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf.rows), len(want))
		for w, i in want {
			if i < len(buf.rows) {
				testing.expect_value(t, buf.rows[i], w)
			}
		}
	}

	// 3. CSV (with header + string-to-int CAST)
	{
		src := "name,port\nweb,80\nadmin,9000\napi,8080\n"
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(prog, transmute([]u8)src, engine.spec_of_id(.Csv), str_buf_emit, &buf, {framing = .Lines})
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf.rows), len(want))
		for w, i in want {
			if i < len(buf.rows) {
				testing.expect_value(t, buf.rows[i], w)
			}
		}
	}

	// 4. YAML
	{
		src := "- name: web\n  port: 80\n- name: admin\n  port: 9000\n- name: api\n  port: 8080\n"
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(prog, transmute([]u8)src, engine.spec_of_id(.Yaml), str_buf_emit, &buf)
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf.rows), len(want))
		for w, i in want {
			if i < len(buf.rows) {
				testing.expect_value(t, buf.rows[i], w)
			}
		}
	}

	// 5. TOML (nested table array `[[server]]` via `FROM _.server`)
	{
		tprog, tcerr := stury.sql_compile(`SELECT name, port FROM _.server WHERE port >= 8000 ORDER BY port`)
		testing.expect_value(t, tcerr.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(tprog)

		src := "[[server]]\nname = \"web\"\nport = 80\n\n[[server]]\nname = \"admin\"\nport = 9000\n\n[[server]]\nname = \"api\"\nport = 8080\n"
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(tprog, transmute([]u8)src, engine.spec_of_id(.Toml_1_0), str_buf_emit, &buf)
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf.rows), len(want))
		for w, i in want {
			if i < len(buf.rows) {
				testing.expect_value(t, buf.rows[i], w)
			}
		}
	}

	// 6. XML (nested `<config><server>...` via `FROM _.config.server`)
	{
		xprog, xcerr := stury.sql_compile(`SELECT name, CAST(port AS INT) AS port FROM _.config.server WHERE CAST(port AS INT) >= 8000 ORDER BY port`)
		testing.expect_value(t, xcerr.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(xprog)

		src := `<config><server><name>web</name><port>80</port></server><server><name>admin</name><port>9000</port></server><server><name>api</name><port>8080</port></server></config>`
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(xprog, transmute([]u8)src, engine.spec_of_id(.Xml), str_buf_emit, &buf)
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf.rows), len(want))
		for w, i in want {
			if i < len(buf.rows) {
				testing.expect_value(t, buf.rows[i], w)
			}
		}
	}

	// 7. CBOR & MessagePack (encoded from JSON tape, queried directly via stury.sql_eval).
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"name":"web","port":80},{"name":"admin","port":9000},{"name":"api","port":8080}]`), .Json)
		testing.expect(t, jerr == nil)
		defer tape.destroy(&jdoc)

		cb_bytes, _, cb_err := cbor.write(&jdoc)
		testing.expect(t, cb_err == nil)
		defer delete(cb_bytes)

		buf_cb := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf_cb)
		res_cb := stury.sql_eval(prog, cb_bytes, engine.spec_of_id(.Cbor), str_buf_emit, &buf_cb)
		defer stury.query_result_destroy(&res_cb)
		testing.expect_value(t, res_cb.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf_cb.rows), len(want))

		mp_bytes, _, mp_err := msgpack.write(&jdoc)
		testing.expect(t, mp_err == nil)
		defer delete(mp_bytes)

		buf_mp := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf_mp)
		res_mp := stury.sql_eval(prog, mp_bytes, engine.spec_of_id(.Msgpack), str_buf_emit, &buf_mp)
		defer stury.query_result_destroy(&res_mp)
		testing.expect_value(t, res_mp.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf_mp.rows), len(want))
	}
}

@(test)
static_check_sql_against_json_schema_and_ddl :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSON Schema
	{
		sch_src := `{
			"type": "object",
			"properties": {
				"user": {
					"type": "object",
					"properties": {"name": {"type": "string"}, "age": {"type": "integer"}},
					"additionalProperties": false
				}
			},
			"additionalProperties": false
		}`
		sdoc, serr := json.build(transmute([]u8)sch_src, .Json)
		testing.expect(t, serr == nil)
		defer tape.destroy(&sdoc)

		compiled, cerr := schema.compile_document(&sdoc, tape.ROOT)
		testing.expect(t, cerr.kind == .None)
		defer schema.destroy(compiled)

		ok_prog, ok_err := stury.sql_compile(`SELECT user.name FROM _ WHERE user.age >= 18`)
		testing.expect_value(t, ok_err.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(ok_prog)

		r_ok, aerr := stury.check_sql_filter(ok_prog, compiled)
		testing.expect(t, aerr == nil)
		defer stury.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid)

		bad_prog, bad_err := stury.sql_compile(`SELECT user.nmae FROM _ WHERE user.age >= 18`)
		testing.expect_value(t, bad_err.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(bad_prog)

		r_bad, berr := stury.check_sql_filter(bad_prog, compiled)
		testing.expect(t, berr == nil)
		defer stury.filter_check_result_destroy(&r_bad)
		testing.expect(t, !r_bad.valid)
		testing.expect(t, len(r_bad.errors) == 1)
		if len(r_bad.errors) == 1 {
			msg, merr := stury.check_filter_error_message(r_bad.errors[0])
			testing.expect(t, merr == nil)
			defer delete(msg)
			testing.expect(t, strings.contains(msg, `did you mean "name"?`), msg)
		}
	}

	// 2. SQL DDL (`CREATE TABLE`) -> static check of SQL query column names for free!
	{
		ddl_src := `CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL, active BOOLEAN);`
		ddl_sc, derr := stury.schema_compile_ddl(transmute([]u8)ddl_src)
		testing.expect(t, derr.kind == .None)
		defer stury.schema_destroy(ddl_sc)

		ok_prog, ok_err := stury.sql_compile(`SELECT id, email FROM users WHERE active = TRUE`, {allow_main_tables = {"users"}})
		testing.expect_value(t, ok_err.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(ok_prog)

		r_ok, aerr := stury.check_sql_filter(ok_prog, ddl_sc)
		testing.expect(t, aerr == nil)
		defer stury.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid)

		bad_prog, bad_err := stury.sql_compile(`SELECT emial FROM users WHERE active = TRUE`, {allow_main_tables = {"users"}})
		testing.expect_value(t, bad_err.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(bad_prog)

		r_bad, berr := stury.check_sql_filter(bad_prog, ddl_sc)
		testing.expect(t, berr == nil)
		defer stury.filter_check_result_destroy(&r_bad)
		testing.expect(t, !r_bad.valid)
		testing.expect(t, len(r_bad.errors) == 1)
		if len(r_bad.errors) == 1 {
			msg, merr := stury.check_filter_error_message(r_bad.errors[0])
			testing.expect(t, merr == nil)
			defer delete(msg)
			testing.expect(t, strings.contains(msg, `did you mean "email"?`), msg)
		}
	}
}

@(test)
sql_columnar_agg_ci_errors_float_exact_and_unpivot_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Col_Case :: struct {
		data: []u8,
		spec: engine.Spec,
	}

	// 1. Case-insensitive grouped SQL agg over Arrow and Parquet (fused columnar agg path).
	{
		src := `[{"Dept":"eng","Amount":10},{"Dept":"eng","Amount":20},{"Dept":"ops","Amount":5}]`
		jdoc, jerr := json.build(transmute([]u8)src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		ipc, _, awerr := arrow.write(&jdoc, .File, {}, {batch_rows = 2})
		testing.expect_value(t, awerr, nil)
		defer delete(ipc)
		pq, _, pwerr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 2, codec = .Uncompressed})
		testing.expect_value(t, pwerr, nil)
		defer delete(pq)

		prog, cerr := stury.sql_compile(`SELECT dept, SUM(amount) AS total FROM _ GROUP BY dept ORDER BY dept`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(prog)

		want := [?]string{
			`{"dept":"eng","total":30}`,
			`{"dept":"ops","total":5}`,
		}
		for item in ([2]Col_Case{{ipc, engine.spec_of_id(.Arrow)}, {pq, engine.spec_of_id(.Parquet)}}) {
			buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_str_buf(&buf)
			res := stury.sql_eval(prog, item.data, item.spec, str_buf_emit, &buf, {framing = .Elements})
			defer stury.query_result_destroy(&res)
			testing.expect_value(t, res.err, stury.Query_Error.None)
			testing.expect_value(t, len(buf.rows), len(want))
			for w, i in want {
				if i < len(buf.rows) {
					testing.expect_value(t, buf.rows[i], w)
				}
			}
		}
	}

	// 2. Worker error message propagation from `session_agg_batch_sql` (SUM on string column).
	{
		src := `[{"Dept":"eng","Amount":"oops"},{"Dept":"ops","Amount":"bad"}]`
		jdoc, jerr := json.build(transmute([]u8)src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		ipc, _, awerr := arrow.write(&jdoc, .File, {}, {batch_rows = 1})
		testing.expect_value(t, awerr, nil)
		defer delete(ipc)
		pq, _, pwerr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 1, codec = .Uncompressed})
		testing.expect_value(t, pwerr, nil)
		defer delete(pq)

		prog, cerr := stury.sql_compile(`SELECT Dept, SUM(Amount) AS total FROM _ GROUP BY Dept`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(prog)

		for item in ([2]Col_Case{{ipc, engine.spec_of_id(.Arrow)}, {pq, engine.spec_of_id(.Parquet)}}) {
			buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_str_buf(&buf)
			res := stury.sql_eval(prog, item.data, item.spec, str_buf_emit, &buf, {framing = .Elements})
			defer stury.query_result_destroy(&res)
			testing.expect_value(t, res.err, stury.Query_Error.Failed)
			testing.expectf(t, strings.contains(res.message, "SUM/AVG requires numeric values"), "got message %q", res.message)
		}
	}

	// 3. Float/Double vs 2^53 + 1 exact WHERE predicate over Arrow and Parquet.
	{
		src := `[{"id":1,"x":9007199254740992.0},{"id":2,"x":1.5}]`
		jdoc, jerr := json.build(transmute([]u8)src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		ipc, _, awerr := arrow.write(&jdoc, .File)
		testing.expect_value(t, awerr, nil)
		defer delete(ipc)
		pq, _, pwerr := parquet.write(&jdoc, .Parquet, {}, {codec = .Uncompressed})
		testing.expect_value(t, pwerr, nil)
		defer delete(pq)

		prog_eq, cerr_eq := stury.sql_compile(`SELECT id FROM _ WHERE x = 9007199254740993`)
		testing.expect_value(t, cerr_eq.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(prog_eq)

		prog_lt, cerr_lt := stury.sql_compile(`SELECT id FROM _ WHERE x < 9007199254740993 ORDER BY id`)
		testing.expect_value(t, cerr_lt.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(prog_lt)

		for item in ([2]Col_Case{{ipc, engine.spec_of_id(.Arrow)}, {pq, engine.spec_of_id(.Parquet)}}) {
			buf_eq := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_str_buf(&buf_eq)
			res_eq := stury.sql_eval(prog_eq, item.data, item.spec, str_buf_emit, &buf_eq, {framing = .Elements})
			defer stury.query_result_destroy(&res_eq)
			testing.expect_value(t, res_eq.err, stury.Query_Error.None)
			testing.expect_value(t, len(buf_eq.rows), 0)

			buf_lt := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_str_buf(&buf_lt)
			res_lt := stury.sql_eval(prog_lt, item.data, item.spec, str_buf_emit, &buf_lt, {framing = .Elements})
			defer stury.query_result_destroy(&res_lt)
			testing.expect_value(t, res_lt.err, stury.Query_Error.None)
			testing.expect_value(t, len(buf_lt.rows), 2)
		}
	}

	// 4. UNPIVOT unknown-column pre-scan honors step budget.
	{
		src := `[{"a":1},{"a":2},{"a":3},{"a":4},{"a":5},{"a":6},{"a":7},{"a":8},{"a":9},{"a":10}]`
		prog, cerr := stury.sql_compile(`UNPIVOT _ ON a, missing1, missing2, missing3`)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer stury.sql_destroy(prog)

		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(prog, transmute([]u8)src, engine.spec_of_id(.Json), str_buf_emit, &buf, {budget = {steps = 5}})
		defer stury.query_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.Exceeded)
	}

	// 5. Fused columnar GROUP BY when `group_idx[i] != i` (duplicate/reordered group keys).
	{
		src := `[{"a":"x","b":1,"v":10},{"a":"x","b":2,"v":20},{"a":"y","b":1,"v":5},{"a":"x","b":1,"v":7}]`
		jdoc, jerr := json.build(transmute([]u8)src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		ipc, _, awerr := arrow.write(&jdoc, .File, {}, {batch_rows = 2})
		testing.expect_value(t, awerr, nil)
		defer delete(ipc)
		pq, _, pwerr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 2, codec = .Uncompressed})
		testing.expect_value(t, pwerr, nil)
		defer delete(pq)

		queries := [?]string{
			`SELECT a, a, COUNT(*) FROM _ GROUP BY a, a ORDER BY 1`,
			`SELECT b, a, SUM(v) FROM _ GROUP BY b, a ORDER BY b, a`,
		}
		for q in queries {
			prog, cerr := stury.sql_compile(q)
			testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
			defer stury.sql_destroy(prog)

			want_buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_str_buf(&want_buf)
			jres := stury.sql_eval(prog, transmute([]u8)src, engine.spec_of_id(.Json), str_buf_emit, &want_buf)
			defer stury.query_result_destroy(&jres)
			testing.expect_value(t, jres.err, stury.Query_Error.None)
			testing.expect(t, len(want_buf.rows) >= 2)

			for item in ([2]Col_Case{{ipc, engine.spec_of_id(.Arrow)}, {pq, engine.spec_of_id(.Parquet)}}) {
				got_buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
				defer destroy_str_buf(&got_buf)
				res := stury.sql_eval(prog, item.data, item.spec, str_buf_emit, &got_buf, {framing = .Elements})
				defer stury.query_result_destroy(&res)
				testing.expect_value(t, res.err, stury.Query_Error.None)
				testing.expect_value(t, len(got_buf.rows), len(want_buf.rows))
				for w, i in want_buf.rows {
					if i < len(got_buf.rows) {
						testing.expect_value(t, got_buf.rows[i], w)
					}
				}
			}
		}
	}
}
