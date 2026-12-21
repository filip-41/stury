package stury_tests

import "core:testing"
import "stury:formats/json"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:stury"
import "stury:testkit"

@(test)
ddl_compile_with_table_meta :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ddl_src := transmute([]u8)string(`
		CREATE TABLE app.orders (
			id INTEGER NOT NULL,
			code VARCHAR(16) NOT NULL,
			customer_id INTEGER NOT NULL,
			total INTEGER NOT NULL,
			discount INTEGER NOT NULL,
			PRIMARY KEY (id),
			UNIQUE (code),
			FOREIGN KEY (customer_id) REFERENCES customers(id),
			CHECK (discount <= total)
		);
	`)
	compiled, err := stury.schema_compile_ddl(ddl_src)
	testing.expect_value(t, err.kind, .None)
	testing.expect(t, compiled != nil)
	defer stury.destroy(compiled)

	sext, is_sql := compiled.description.ext.(rules.Sql_Table_Ext)
	testing.expect(t, is_sql)
	testing.expect_value(t, sext.schema_name, "app")
	testing.expect_value(t, sext.table_name, "orders")
	testing.expect_value(t, len(sext.primary_key), 1)
	if len(sext.primary_key) == 1 {
		testing.expect_value(t, sext.primary_key[0], "id")
	}
	testing.expect_value(t, len(sext.unique_columns), 1) // UNIQUE (code) only; PRIMARY KEY (id) is in primary_key
	testing.expect_value(t, len(sext.foreign_keys), 1)
	testing.expect_value(t, sext.uncompiled_checks, 0)
	testing.expect_value(t, sext.table_count, 1)

	ok_row := stury.check_schema(
		transmute([]u8)string(`{"id":1,"code":"ORD-1","customer_id":42,"total":100,"discount":10}`),
		json.Spec.Json,
		compiled,
	)
	defer stury.destroy(&ok_row)
	testing.expect(t, ok_row.valid)

	bad_check := stury.check_schema(
		transmute([]u8)string(`{"id":1,"code":"ORD-1","customer_id":42,"total":100,"discount":150}`),
		json.Spec.Json,
		compiled,
	)
	defer stury.destroy(&bad_check)
	testing.expect(t, !bad_check.valid)

	bad_row := stury.check_schema(
		transmute([]u8)string(`{"id":"not-int","code":"ORD-1","customer_id":42,"total":100,"discount":10}`),
		json.Spec.Json,
		compiled,
	)
	defer stury.destroy(&bad_row)
	testing.expect(t, !bad_row.valid)

	// Missing requested table returns error cleanly.
	bad_compiled, bad_err := stury.schema_compile_ddl(ddl_src, {table_name = "missing_tbl"})
	testing.expect(t, bad_compiled == nil && bad_err.kind == .No_Table)
	stury.destroy(&bad_err)

	// Uncompiled CHECKs report in `Sql_Table_Ext.uncompiled_checks`.
	uncomp_ddl := transmute([]u8)string("CREATE TABLE t (a INT, b INT, CHECK (a + b > 0));")
	uc_m_sc, uc_m_err := stury.schema_compile_ddl(uncomp_ddl)
	testing.expect(t, uc_m_sc != nil && uc_m_err.kind == .None)
	uc_ext, uc_is_sql := uc_m_sc.description.ext.(rules.Sql_Table_Ext)
	testing.expect(t, uc_is_sql)
	testing.expect_value(t, uc_ext.uncompiled_checks, 1)
	stury.destroy(uc_m_sc)
}

@(test)
ddl_self_fk_wide_dups_and_nil_sink :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 10-column self-FK table (exceeds initial map cap 8) plus extra non-FK columns.
	wide_ddl := transmute([]u8)string(`
		CREATE TABLE wide (
			id INT NOT NULL PRIMARY KEY,
			p1 INT REFERENCES wide(id),
			p2 INT REFERENCES wide(id),
			p3 INT REFERENCES wide(id),
			p4 INT REFERENCES wide(id),
			p5 INT REFERENCES wide(id),
			p6 INT REFERENCES wide(id),
			p7 INT REFERENCES wide(id),
			p8 INT REFERENCES wide(id),
			p9 INT REFERENCES wide(id),
			extra1 TEXT,
			extra2 TEXT,
			extra3 TEXT
		);
	`)
	wide_sc, werr := stury.schema_compile_ddl(wide_ddl, {as_array = true})
	testing.expect_value(t, werr.kind, .None)
	testing.expect(t, wide_sc != nil)
	defer stury.destroy(wide_sc)

	wide_json := transmute([]u8)string(`[
		{"id":1,"p1":1,"p2":1,"p3":1,"p4":1,"p5":1,"p6":1,"p7":1,"p8":1,"p9":1,"extra1":"a","extra2":"b","extra3":"c"},
		{"id":2,"p1":1,"p2":1,"p3":1,"p4":1,"p5":1,"p6":1,"p7":1,"p8":1,"p9":999,"extra1":"x","extra2":"y","extra3":"z"}
	]`)
	wide_doc, wd_err := stury.build(wide_json, json.Spec.Json)
	testing.expect_value(t, wd_err, stury.Error(nil))
	defer stury.destroy(&wide_doc)

	// Zero-initialized sink (exercises sink_push_error fallback allocator) and map growth past cap 8.
	sink: schema_check.Sink
	defer schema_check.sink_destroy(&sink)
	n_viol, oom := stury.check_ddl_foreign_keys(&wide_doc, wide_sc.description, &sink, context.allocator)
	testing.expect(t, !oom)
	testing.expect_value(t, n_viol, 1)
	testing.expect_value(t, len(sink.entries), 1)
	if len(sink.entries) == 1 {
		testing.expect_value(t, sink.entries[0].kind, rules.Error_Kind.Foreign_Key)
		testing.expect_value(t, sink.entries[0].instance_location, "/1/p9")
	}

	// nil sink must count violations cleanly without misreporting OOM.
	n_nil, oom_nil := stury.check_ddl_foreign_keys(&wide_doc, wide_sc.description, nil, context.allocator)
	testing.expect(t, !oom_nil)
	testing.expect_value(t, n_nil, 1)

	// Duplicate keys and case-distinct duplicate keys: last wins, deterministic, leak-free.
	emp_ddl := transmute([]u8)string(`
		CREATE TABLE emps (
			id INT NOT NULL PRIMARY KEY,
			manager_id INT REFERENCES emps(id)
		);
	`)
	emp_sc, eerr := stury.schema_compile_ddl(emp_ddl, {as_array = true})
	testing.expect_value(t, eerr.kind, .None)
	testing.expect(t, emp_sc != nil)
	defer stury.destroy(emp_sc)

	case_ok_doc, cok_err := stury.build(transmute([]u8)string(`[{"id":1},{"id":2,"MANAGER_ID":999,"manager_id":1}]`), json.Spec.Json)
	testing.expect_value(t, cok_err, stury.Error(nil))
	defer stury.destroy(&case_ok_doc)
	v_ok, o_ok := stury.check_ddl_foreign_keys(&case_ok_doc, emp_sc.description, nil, context.allocator)
	testing.expect(t, !o_ok && v_ok == 0)

	case_bad_doc, cbad_err := stury.build(transmute([]u8)string(`[{"id":1},{"id":2,"manager_id":1,"MANAGER_ID":999}]`), json.Spec.Json)
	testing.expect_value(t, cbad_err, stury.Error(nil))
	defer stury.destroy(&case_bad_doc)
	v_bad, o_bad := stury.check_ddl_foreign_keys(&case_bad_doc, emp_sc.description, nil, context.allocator)
	testing.expect(t, !o_bad && v_bad == 1)

	case_null_doc, cnull_err := stury.build(transmute([]u8)string(`[{"id":1},{"id":2,"manager_id":999,"MANAGER_ID":null}]`), json.Spec.Json)
	testing.expect_value(t, cnull_err, stury.Error(nil))
	defer stury.destroy(&case_null_doc)
	v_null, o_null := stury.check_ddl_foreign_keys(&case_null_doc, emp_sc.description, nil, context.allocator)
	testing.expect(t, !o_null && v_null == 0)

	dup_doc, dup_err := stury.build(transmute([]u8)string(`[{"id":1},{"id":2,"manager_id":999,"manager_id":1}]`), json.Spec.Json, {dups = .All})
	testing.expect_value(t, dup_err, stury.Error(nil))
	defer stury.destroy(&dup_doc)
	v_dup, o_dup := stury.check_ddl_foreign_keys(&dup_doc, emp_sc.description, nil, context.allocator)
	testing.expect(t, !o_dup && v_dup == 0)

	// G235-F01: canonical decimal equality (1 vs 1.0/1e0, 0 vs -0.0).
	num_doc, num_err := stury.build(transmute([]u8)string(`[{"id":1},{"id":0},{"id":2,"manager_id":1.0},{"id":3,"manager_id":1e0},{"id":4,"manager_id":-0.0}]`), json.Spec.Json)
	testing.expect_value(t, num_err, stury.Error(nil))
	defer stury.destroy(&num_doc)
	v_num, o_num := stury.check_ddl_foreign_keys(&num_doc, emp_sc.description, nil, context.allocator)
	testing.expect(t, !o_num && v_num == 0)
}
