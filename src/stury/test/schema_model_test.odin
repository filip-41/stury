package stury_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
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
	compiled, meta, err := stury.schema_compile_ddl_with_meta(ddl_src)
	testing.expect_value(t, err.kind, .None)
	testing.expect(t, compiled != nil)
	defer stury.destroy(compiled)
	defer stury.destroy(&meta)

	testing.expect_value(t, meta.schema_name, "app")
	testing.expect_value(t, meta.table_name, "orders")
	testing.expect_value(t, len(meta.primary_key), 1)
	if len(meta.primary_key) == 1 {
		testing.expect_value(t, meta.primary_key[0], "id")
	}
	testing.expect_value(t, len(meta.unique_columns), 1) // UNIQUE (code) only; PRIMARY KEY (id) is in primary_key
	testing.expect_value(t, len(meta.foreign_keys), 1)
	testing.expect_value(t, meta.uncompiled_checks, 0)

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
	bad_compiled, bad_meta, bad_err := stury.schema_compile_ddl_with_meta(ddl_src, {table_name = "missing_tbl"})
	testing.expect(t, bad_compiled == nil && bad_err.kind == .No_Table)
	stury.destroy(&bad_meta)
	stury.destroy(&bad_err)

	// Uncompiled CHECKs fail closed in `schema_compile_ddl` (where no meta is returned) and report via `schema_compile_ddl_with_meta`.
	uncomp_ddl := transmute([]u8)string("CREATE TABLE t (a INT, b INT, CHECK (a + b > 0));")
	uc_sc, uc_err := stury.schema_compile_ddl(uncomp_ddl)
	testing.expect(t, uc_sc == nil && uc_err.kind == .Bad_Check)
	stury.destroy(&uc_err)

	uc_m_sc, uc_meta, uc_m_err := stury.schema_compile_ddl_with_meta(uncomp_ddl)
	testing.expect(t, uc_m_sc != nil && uc_m_err.kind == .None)
	testing.expect_value(t, uc_meta.uncompiled_checks, 1)
	stury.destroy(uc_m_sc)
	stury.destroy(&uc_meta)
}

@(test)
model_migrations_compat_and_named_schema_validators :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Cfg_V1 :: struct {
		schema_version: int    `stury:"schema_version"`,
		host:           string `stury:"host"`,
	}
	Cfg_V2 :: struct {
		schema_version: int    `stury:"schema_version"`,
		endpoint:       string `stury:"endpoint"`,
		port:           int    `stury:"port"`,
	}

	m1, e1 := stury.model_compile(nil, Cfg_V1)
	testing.expect_value(t, e1, nil)
	defer stury.destroy(&m1)
	m2, e2 := stury.model_compile(nil, Cfg_V2)
	testing.expect_value(t, e2, nil)
	defer stury.destroy(&m2)

	plan: stury.Migration_Plan
	testing.expect_value(t, stury.migration_plan_init(&plan, 2), nil)
	defer stury.destroy(&plan)

	testing.expect_value(t, stury.register_version_model(&plan, 1, &m1), nil)
	testing.expect_value(t, stury.register_version_model(&plan, 2, &m2), nil)

	// Breaking rename (host -> endpoint) fails compatibility verification without a registered migration step.
	incompat_err := stury.verify_migration_plan_compat(&plan)
	testing.expect(t, incompat_err != nil)
	stury.destroy(incompat_err)

	// Direct `check_schema_compat` reports `requires_migration = true`.
	compat, cerr := stury.check_version_compat(&plan, 1, 2)
	testing.expect_value(t, cerr, nil)
	defer stury.destroy(&compat)
	testing.expect(t, !compat.backward_compatible && compat.requires_migration)

	// Also exercise `check_schema_compat` directly on two descriptions.
	sc_direct, sc_err := stury.check_schema_compat(&plan.schemas[0].desc, &plan.schemas[1].desc, 1, 2)
	testing.expect_value(t, sc_err, nil)
	defer stury.destroy(&sc_direct)
	testing.expect(t, sc_direct.requires_migration)

	migrate_v1_to_v2 :: proc(ov: ^stury.Overlay, _: rawptr, _: runtime.Allocator) -> stury.Model_Error {
		root, rerr := stury.ensure_root(ov)
		if rerr != nil {
			return nil
		}
		_ = stury.rename_member(ov, root, "host", "endpoint")
		_, _ = stury.set_path(ov, {tape.Name("port")}, stury.val_int(8080))
		_, _ = stury.set_path(ov, {tape.Name("schema_version")}, stury.val_int(2))
		return nil
	}
	testing.expect_value(t, stury.register_migration(&plan, 1, 2, migrate_v1_to_v2), nil)
	testing.expect_value(t, stury.verify_migration_plan_compat(&plan), nil)

	v1_doc, d1_err := stury.build(transmute([]u8)string(`{"schema_version":1,"host":"api.local"}`), json.Spec.Json)
	testing.expect_value(t, d1_err, stury.Error(nil))
	defer stury.destroy(&v1_doc)

	// `migrate_document` rewrites v1 -> v2 document.
	mig_doc, mres, merr := stury.migrate_document(&plan, &v1_doc)
	testing.expect_value(t, merr, nil)
	defer stury.destroy(&mig_doc)
	testing.expect(t, mres.migrated && mres.from_version == 1 && mres.to_version == 2 && mres.steps_run == 1)

	// `versioned_load_document` migrates and loads into `Cfg_V2`.
	vm := stury.Versioned_Model(Cfg_V2){target = &m2, plan = &plan}
	loaded: Cfg_V2
	vl_res, vl_err := stury.versioned_load_document(&vm, &v1_doc, &loaded)
	testing.expect_value(t, vl_err, nil)
	defer delete(loaded.endpoint)
	testing.expect(t, vl_res.migrated && loaded.schema_version == 2 && loaded.endpoint == "api.local" && loaded.port == 8080)

	// Custom version extractor via `set_version_extractor`.
	custom_extract :: proc(_: ^stury.Document, _: rawptr) -> (int, bool) { return 1, true }
	stury.set_version_extractor(&plan, custom_extract)
	no_ver_doc, nv_err := stury.build(transmute([]u8)string(`{"host":"custom.local"}`), json.Spec.Json)
	testing.expect_value(t, nv_err, stury.Error(nil))
	defer stury.destroy(&no_ver_doc)
	loaded2: Cfg_V2
	_, vl2_err := stury.versioned_load_document(&vm, &no_ver_doc, &loaded2, migrate_opts = {skip_source_validation = true})
	testing.expect_value(t, vl2_err, nil)
	defer delete(loaded2.endpoint)
	testing.expect_value(t, loaded2.endpoint, "custom.local")

	// Named schema validators (`x-stury-validators`): export, extract, register, and validate.
	Account :: struct {
		email: string `stury:"email" model:"validate=is_email"`,
	}
	Account_Plain :: struct {
		email: string `stury:"email"`,
	}

	vr: stury.Validator_Registry
	stury.validator_registry_init(&vr)
	defer stury.destroy(&vr)

	check_email :: proc(val: rules.Value, r: ^stury.Validator_Report, _: rawptr) {
		buf: [128]u8
		s, owned, ok := rules.value_string(val, buf[:], r.allocator)
		defer if owned {
			delete(s, r.allocator)
		}
		if !ok || !strings.contains(s, "@") {
			stury.validator_fail(r, "must contain @")
		}
	}
	testing.expect_value(t, stury.register_named_validator(&vr, "is_email", check_email), nil)

	ma, ma_err := stury.model_compile_with_opts(nil, Account, {validators = &vr})
	testing.expect_value(t, ma_err, nil)
	defer stury.destroy(&ma)

	sv, sv_err := stury.model_validators(&ma)
	testing.expect_value(t, sv_err, nil)
	defer stury.destroy(&sv)
	testing.expect_value(t, len(sv.bindings), 1)
	if len(sv.bindings) == 1 {
		testing.expect_value(t, sv.bindings[0].pointer, "/email")
		testing.expect_value(t, len(sv.bindings[0].validators), 1)
	}

	sdoc, sd_err := stury.schema_document(&ma)
	testing.expect_value(t, sd_err, nil)
	defer stury.destroy(&sdoc)

	sv2, sv2_err := stury.extract_schema_validators(&sdoc)
	testing.expect_value(t, sv2_err, nil)
	defer stury.destroy(&sv2)
	testing.expect_value(t, len(sv2.bindings), 1)

	// Register extracted validators onto a plain struct registry.
	reg: stury.Model_Registry
	defer stury.destroy(&reg)
	testing.expect_value(t, stury.register_schema_validators(&reg, Account_Plain, &sdoc), nil)
	mp, mp_err := stury.model_compile_with_opts(&reg, Account_Plain, {validators = &vr})
	testing.expect_value(t, mp_err, nil)
	defer stury.destroy(&mp)

	good_acc, ga_err := stury.build(transmute([]u8)string(`{"email":"ada@example.test"}`), json.Spec.Json)
	bad_acc, ba_err := stury.build(transmute([]u8)string(`{"email":"not-an-email"}`), json.Spec.Json)
	testing.expect(t, ga_err == nil && ba_err == nil)
	defer stury.destroy(&good_acc)
	defer stury.destroy(&bad_acc)

	testing.expect_value(t, stury.validate_schema_validators(&good_acc, &sv2, &vr), nil)
	bad_val_err := stury.validate_schema_validators(&bad_acc, &sv2, &vr)
	testing.expect(t, bad_val_err != nil)
	stury.destroy(bad_val_err)

	acc_out: Account_Plain
	testing.expect_value(t, stury.model_load_document(&mp, &good_acc, &acc_out), nil)
	delete(acc_out.email)
	bad_load_err := stury.model_load_document(&mp, &bad_acc, &acc_out)
	testing.expect(t, bad_load_err != nil)
	stury.destroy(bad_load_err)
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
}
