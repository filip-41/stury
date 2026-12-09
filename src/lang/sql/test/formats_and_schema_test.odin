package sql_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:engine"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/ddl"
import "stury:lib/schema/schema"
import "stury:formats/msgpack"
import "stury:lang/sql"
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
	testing.expect_value(t, cerr.kind, sql.Error_Kind.None)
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
		defer stury.sql_eval_result_destroy(&res)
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
		defer stury.sql_eval_result_destroy(&res)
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
		defer stury.sql_eval_result_destroy(&res)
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
		defer stury.sql_eval_result_destroy(&res)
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
		testing.expect_value(t, tcerr.kind, sql.Error_Kind.None)
		defer stury.sql_destroy(tprog)

		src := "[[server]]\nname = \"web\"\nport = 80\n\n[[server]]\nname = \"admin\"\nport = 9000\n\n[[server]]\nname = \"api\"\nport = 8080\n"
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(tprog, transmute([]u8)src, engine.spec_of_id(.Toml_1_0), str_buf_emit, &buf)
		defer stury.sql_eval_result_destroy(&res)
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
		testing.expect_value(t, xcerr.kind, sql.Error_Kind.None)
		defer stury.sql_destroy(xprog)

		src := `<config><server><name>web</name><port>80</port></server><server><name>admin</name><port>9000</port></server><server><name>api</name><port>8080</port></server></config>`
		buf := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf)
		res := stury.sql_eval(xprog, transmute([]u8)src, engine.spec_of_id(.Xml), str_buf_emit, &buf)
		defer stury.sql_eval_result_destroy(&res)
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
		defer stury.sql_eval_result_destroy(&res_cb)
		testing.expect_value(t, res_cb.err, stury.Query_Error.None)
		testing.expect_value(t, len(buf_cb.rows), len(want))

		mp_bytes, _, mp_err := msgpack.write(&jdoc)
		testing.expect(t, mp_err == nil)
		defer delete(mp_bytes)

		buf_mp := Str_Buf{rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_str_buf(&buf_mp)
		res_mp := stury.sql_eval(prog, mp_bytes, engine.spec_of_id(.Msgpack), str_buf_emit, &buf_mp)
		defer stury.sql_eval_result_destroy(&res_mp)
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
		testing.expect_value(t, ok_err.kind, sql.Error_Kind.None)
		defer stury.sql_destroy(ok_prog)

		r_ok, aerr := stury.check_sql_filter(ok_prog, compiled)
		testing.expect(t, aerr == nil)
		defer stury.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid)

		bad_prog, bad_err := stury.sql_compile(`SELECT user.nmae FROM _ WHERE user.age >= 18`)
		testing.expect_value(t, bad_err.kind, sql.Error_Kind.None)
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
		desc, derr := ddl.compile_description(transmute([]u8)ddl_src, {})
		testing.expect(t, derr.kind == .None)
		defer engine.destroy_schema_description(&desc)

		ok_prog, ok_err := stury.sql_compile(`SELECT id, email FROM users WHERE active = TRUE`, {allow_main_tables = {"users"}})
		testing.expect_value(t, ok_err.kind, sql.Error_Kind.None)
		defer stury.sql_destroy(ok_prog)

		r_ok, aerr := stury.check_sql_filter_description(ok_prog, &desc)
		testing.expect(t, aerr == nil)
		defer stury.filter_check_result_destroy(&r_ok)
		testing.expect(t, r_ok.valid)

		bad_prog, bad_err := stury.sql_compile(`SELECT emial FROM users WHERE active = TRUE`, {allow_main_tables = {"users"}})
		testing.expect_value(t, bad_err.kind, sql.Error_Kind.None)
		defer stury.sql_destroy(bad_prog)

		r_bad, berr := stury.check_sql_filter_description(bad_prog, &desc)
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
