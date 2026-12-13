// Tests of the SQL DDL key facts carried on the description (`Sql_Table_Ext`),
// the standalone foreign-key pass, and schema comparison reporting key changes.
package ddl_test

import "core:strings"
import "core:testing"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:testkit/util"

@(private = "file")
find_change :: proc(cmp: ^schema.Comparison, keyword: string) -> (old_s, new_s: string, effect: schema.Effect, found: bool) {
	for ch in cmp.changes {
		if ch.keyword != keyword {
			continue
		}
		if ov, has := ch.old.?; has {
			if s, is_str := ov.(string); is_str {
				old_s = s
			}
		}
		if nv, has := ch.new.?; has {
			if s, is_str := nv.(string); is_str {
				new_s = s
			}
		}
		return old_s, new_s, ch.effect, true
	}
	return "", "", .None, false
}

@(private = "file")
compare_sql_pair :: proc(t: ^testing.T, old_sql, new_sql: string) -> (schema.Comparison, rules.Description, rules.Description) {
	old_d, oerr := ddl.compile_description(transmute([]u8)string(old_sql))
	testing.expect_value(t, oerr.kind, ddl.Error_Kind.None)
	new_d, nerr := ddl.compile_description(transmute([]u8)string(new_sql))
	testing.expect_value(t, nerr.kind, ddl.Error_Kind.None)
	cmp, cerr := schema.compare(&old_d, &new_d)
	testing.expect(t, cerr == nil)
	return cmp, old_d, new_d
}

// One foreign-key row from name/value pairs, in the temp allocator.
@(private = "file")
fk_row :: proc(pairs: [][2]string) -> map[string]string {
	m := make(map[string]string, len(pairs), context.temp_allocator)
	for p in pairs {
		m[p[0]] = p[1]
	}
	return m
}

@(test)
test_ext_keys_and_clone :: proc(t: ^testing.T) {
	util.deadline(t)
	sql := `
	CREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);
	CREATE TABLE users (
		id INT NOT NULL PRIMARY KEY,
		email TEXT UNIQUE,
		org_id INT REFERENCES orgs(id),
		UNIQUE (tenant_dummy)
	);
	`
	// The bogus group above names no column and is dropped from the ext.
	c := must_compile(t, sql, {table_name = "users"})
	defer destroy(c)
	ext, is_sql := c.description.ext.(rules.Sql_Table_Ext)
	testing.expect(t, is_sql)
	testing.expect_value(t, ext.table_name, "users")
	testing.expect_value(t, len(ext.primary_key), 1)
	testing.expect_value(t, ext.primary_key[0], "id")
	testing.expect_value(t, len(ext.unique_columns), 1)
	testing.expect_value(t, len(ext.unique_columns[0]), 1)
	testing.expect_value(t, ext.unique_columns[0][0], "email")
	testing.expect_value(t, len(ext.foreign_keys), 1)
	testing.expect_value(t, ext.foreign_keys[0].ref_table, "orgs")
	testing.expect_value(t, len(ext.foreign_keys[0].columns), 1)
	testing.expect_value(t, ext.foreign_keys[0].columns[0], "org_id")
	testing.expect_value(t, len(ext.foreign_keys[0].ref_columns), 1)
	testing.expect_value(t, ext.foreign_keys[0].ref_columns[0], "id")

	// A deep clone carries the key facts and frees cleanly.
	dst, cerr := rules.clone_description(&c.description)
	testing.expect(t, cerr == nil)
	defer rules.description_destroy(&dst)
	dext, dok := dst.ext.(rules.Sql_Table_Ext)
	testing.expect(t, dok)
	testing.expect_value(t, len(dext.primary_key), 1)
	testing.expect_value(t, dext.primary_key[0], "id")
	testing.expect_value(t, len(dext.unique_columns), 1)
	testing.expect_value(t, len(dext.foreign_keys), 1)
	testing.expect_value(t, dext.foreign_keys[0].ref_table, "orgs")

	// Selecting the other table by name picks its own keys.
	orgs_c := must_compile(t, sql, {table_name = "orgs"})
	defer destroy(orgs_c)
	oext, _ := orgs_c.description.ext.(rules.Sql_Table_Ext)
	testing.expect_value(t, oext.table_name, "orgs")
	testing.expect_value(t, len(oext.primary_key), 1)
	testing.expect_value(t, oext.primary_key[0], "id")
	testing.expect_value(t, len(oext.foreign_keys), 0)
	testing.expect_value(t, orgs_c.meta.table_count, 2)
}

@(test)
test_fk_pass_self_supplied_missing_and_null :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// Self-reference: a NULL/missing manager passes (MATCH SIMPLE), a
	// present-but-absent manager fails.
	c := must_compile(t, "CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES employees(id));")
	defer destroy(c)
	rows := []map[string]string{
		fk_row({{"id", "1"}}),
		fk_row({{"id", "2"}, {"manager_id", "1"}}),
		fk_row({{"id", "3"}, {"manager_id", "99"}}),
		fk_row({{"id", "4"}, {"manager_id", "2"}}),
	}
	vs, verr := ddl.check_foreign_keys(c.meta.foreign_keys, c.meta.schema_name, c.meta.table_name, c.meta.primary_key, rows, nil)
	defer ddl.fk_violations_destroy(vs)
	testing.expect(t, verr == nil)
	testing.expect_value(t, len(vs), 1)
	if len(vs) == 1 {
		testing.expect_value(t, vs[0].row, 2)
		testing.expect_value(t, len(vs[0].values), 1)
		testing.expect_value(t, vs[0].values[0], "99")
		testing.expect_value(t, vs[0].ref_table, "employees")
	}

	// Supplied referenced rows for another table: pass and fail.
	c2 := must_compile(t, "CREATE TABLE orders (id INT NOT NULL PRIMARY KEY, org_id INT REFERENCES orgs(id));")
	defer destroy(c2)
	refd := make(map[string][]map[string]string, context.temp_allocator)
	refd["orgs"] = []map[string]string{fk_row({{"id", "1"}}), fk_row({{"id", "2"}})}
	orows := []map[string]string{
		fk_row({{"id", "10"}, {"org_id", "2"}}),
		fk_row({{"id", "11"}, {"org_id", "7"}}),
		fk_row({{"id", "12"}}),
	}
	vs2, verr2 := ddl.check_foreign_keys(c2.meta.foreign_keys, c2.meta.schema_name, c2.meta.table_name, c2.meta.primary_key, orows, refd)
	defer ddl.fk_violations_destroy(vs2)
	testing.expect(t, verr2 == nil)
	testing.expect_value(t, len(vs2), 1)
	if len(vs2) == 1 {
		testing.expect_value(t, vs2[0].row, 1)
		testing.expect_value(t, vs2[0].values[0], "7")
	}

	// Referenced data not supplied (missing table): skipped, no violations,
	// even for a value that would fail if the parent rows were present.
	vs3, verr3 := ddl.check_foreign_keys(c2.meta.foreign_keys, c2.meta.schema_name, c2.meta.table_name, c2.meta.primary_key, orows, nil)
	defer ddl.fk_violations_destroy(vs3)
	testing.expect(t, verr3 == nil)
	testing.expect_value(t, len(vs3), 0)

	// Empty ref_columns on a self-reference resolves to the primary key.
	c3 := must_compile(t, "CREATE TABLE nodes (id INT NOT NULL PRIMARY KEY, parent_id INT REFERENCES nodes);")
	defer destroy(c3)
	nrows := []map[string]string{
		fk_row({{"id", "1"}}),
		fk_row({{"id", "2"}, {"parent_id", "5"}}),
	}
	vs4, verr4 := ddl.check_foreign_keys(c3.meta.foreign_keys, c3.meta.schema_name, c3.meta.table_name, c3.meta.primary_key, nrows, nil)
	defer ddl.fk_violations_destroy(vs4)
	testing.expect(t, verr4 == nil)
	testing.expect_value(t, len(vs4), 1)
	if len(vs4) == 1 {
		testing.expect_value(t, vs4[0].row, 1)
		testing.expect_value(t, vs4[0].ref_columns[0], "id")
	}

	// Composite foreign key: the whole tuple must be present.
	c4 := must_compile(t, "CREATE TABLE shipments (id INT NOT NULL PRIMARY KEY, tenant_id INT NOT NULL, org_id INT NOT NULL, FOREIGN KEY (tenant_id, org_id) REFERENCES org_users(tenant_id, org_id));")
	defer destroy(c4)
	refd4 := make(map[string][]map[string]string, context.temp_allocator)
	refd4["org_users"] = []map[string]string{fk_row({{"tenant_id", "1"}, {"org_id", "9"}})}
	srows := []map[string]string{
		fk_row({{"id", "1"}, {"tenant_id", "1"}, {"org_id", "9"}}),
		fk_row({{"id", "2"}, {"tenant_id", "1"}, {"org_id", "8"}}),
	}
	vs5, verr5 := ddl.check_foreign_keys(c4.meta.foreign_keys, c4.meta.schema_name, c4.meta.table_name, c4.meta.primary_key, srows, refd4)
	defer ddl.fk_violations_destroy(vs5)
	testing.expect(t, verr5 == nil)
	testing.expect_value(t, len(vs5), 1)
	if len(vs5) == 1 {
		testing.expect_value(t, vs5[0].row, 1)
		testing.expect_value(t, len(vs5[0].values), 2)
	}
}

@(test)
test_compare_reports_key_changes :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	old_sql := "CREATE TABLE users (id INT NOT NULL, email TEXT, org_id INT);"
	new_sql := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, org_id INT REFERENCES orgs(id));"
	old_d, oerr := ddl.compile_description(transmute([]u8)string(old_sql))
	testing.expect_value(t, oerr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&old_d)
	new_d, nerr := ddl.compile_description(transmute([]u8)string(new_sql))
	testing.expect_value(t, nerr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&new_d)

	cmp, cerr := schema.compare(&old_d, &new_d)
	testing.expect(t, cerr == nil)
	defer schema.comparison_destroy(&cmp)

	opk, npk, epk, fpk := find_change(&cmp, "primaryKey")
	testing.expect(t, fpk)
	testing.expect_value(t, opk, "")
	testing.expect_value(t, npk, "id")
	testing.expect_value(t, epk, schema.Effect.Narrows)

	ouq, nuq, euq, fuq := find_change(&cmp, "uniqueKeys")
	testing.expect(t, fuq)
	testing.expect_value(t, ouq, "")
	testing.expect_value(t, nuq, "email")
	testing.expect_value(t, euq, schema.Effect.Narrows)

	ofk, nfk, efk, ffk := find_change(&cmp, "foreignKey")
	testing.expect(t, ffk)
	testing.expect_value(t, ofk, "")
	testing.expect_value(t, nfk, "org_id->orgs(id)")
	testing.expect_value(t, efk, schema.Effect.Narrows)

	// Reverse direction widens.
	cmp_r, cerr_r := schema.compare(&new_d, &old_d)
	testing.expect(t, cerr_r == nil)
	defer schema.comparison_destroy(&cmp_r)
	rpk, rpk_new, rth, frth := find_change(&cmp_r, "primaryKey")
	testing.expect(t, frth)
	testing.expect_value(t, rpk, "id")
	testing.expect_value(t, rpk_new, "")
	testing.expect_value(t, rth, schema.Effect.Widens)

	// Identical tables report no key changes.
	cmp_same, cerr_same := schema.compare(&new_d, &new_d)
	testing.expect(t, cerr_same == nil)
	defer schema.comparison_destroy(&cmp_same)
	_, _, _, same_pk := find_change(&cmp_same, "primaryKey")
	testing.expect(t, !same_pk)
	_, _, _, same_fk := find_change(&cmp_same, "foreignKey")
	testing.expect(t, !same_fk)
}

@(test)
test_fk_qualified_ref_unqualified_table :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// Exported predicate: a qualified ref matches a table declared bare,
	// an unqualified ref matches any schema, a foreign schema does not.
	testing.expect(t, ddl.is_self_reference("public.employees", "", "employees"))
	testing.expect(t, ddl.is_self_reference("employees", "public", "employees"))
	testing.expect(t, ddl.is_self_reference("public.employees", "public", "employees"))
	testing.expect(t, !ddl.is_self_reference("other.employees", "public", "employees"))
	testing.expect(t, !ddl.is_self_reference("public.orders", "", "employees"))

	c := must_compile(t, "CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES public.employees(id));")
	defer destroy(c)
	rows := []map[string]string{
		fk_row({{"id", "1"}}),
		fk_row({{"id", "3"}, {"manager_id", "99"}}),
	}
	vs, verr := ddl.check_foreign_keys(c.meta.foreign_keys, c.meta.schema_name, c.meta.table_name, c.meta.primary_key, rows, nil)
	defer ddl.fk_violations_destroy(vs)
	testing.expect(t, verr == nil)
	testing.expect_value(t, len(vs), 1)
}

@(test)
test_fk_mismatch_and_duplicate_pk_errors :: proc(t: ^testing.T) {
	util.deadline(t)
	mis := compile_error(t, "CREATE TABLE pairs (a INT);\nCREATE TABLE t (a INT, b INT, FOREIGN KEY (a, b) REFERENCES pairs(a));", {table_name = "t"})
	testing.expect_value(t, mis.kind, ddl.Error_Kind.Syntax)
	testing.expect(t, strings.contains(mis.message, "column count mismatch"), mis.message)
	ddl.error_destroy(&mis)

	mis2 := compile_error(t, "CREATE TABLE t (a INT, b INT REFERENCES pairs(a, b));")
	testing.expect_value(t, mis2.kind, ddl.Error_Kind.Syntax)
	testing.expect(t, strings.contains(mis2.message, "column count mismatch"), mis2.message)
	ddl.error_destroy(&mis2)

	dup := compile_error(t, "CREATE TABLE t (a INT PRIMARY KEY, b INT PRIMARY KEY);")
	testing.expect_value(t, dup.kind, ddl.Error_Kind.Syntax)
	testing.expect(t, strings.contains(dup.message, "multiple primary keys"), dup.message)
	ddl.error_destroy(&dup)

	dup2 := compile_error(t, "CREATE TABLE t (a INT PRIMARY KEY, b INT, PRIMARY KEY (b));")
	testing.expect_value(t, dup2.kind, ddl.Error_Kind.Syntax)
	ddl.error_destroy(&dup2)
}

@(test)
test_fk_dedup_and_empty_ref_resolution :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	// Identical duplicate declarations collapse to one in both derivations.
	c := must_compile(t, "CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES employees(id), FOREIGN KEY (manager_id) REFERENCES employees(id));")
	defer destroy(c)
	testing.expect_value(t, len(c.meta.foreign_keys), 1)
	ext, is_sql := c.description.ext.(rules.Sql_Table_Ext)
	testing.expect(t, is_sql)
	testing.expect_value(t, len(ext.foreign_keys), 1)
	rows := []map[string]string{fk_row({{"id", "1"}}), fk_row({{"id", "3"}, {"manager_id", "99"}})}
	vs, verr := ddl.check_foreign_keys(c.meta.foreign_keys, c.meta.schema_name, c.meta.table_name, c.meta.primary_key, rows, nil)
	defer ddl.fk_violations_destroy(vs)
	testing.expect(t, verr == nil)
	testing.expect_value(t, len(vs), 1)

	// An empty ref list resolves against the same-file referenced PK.
	c2 := must_compile(t, "CREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);\nCREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs);", {table_name = "users"})
	defer destroy(c2)
	testing.expect_value(t, len(c2.meta.foreign_keys), 1)
	testing.expect_value(t, len(c2.meta.foreign_keys[0].ref_columns), 1)
	testing.expect_value(t, c2.meta.foreign_keys[0].ref_columns[0], "id")
	ext2, _ := c2.description.ext.(rules.Sql_Table_Ext)
	testing.expect_value(t, len(ext2.foreign_keys), 1)
	testing.expect_value(t, ext2.foreign_keys[0].ref_columns[0], "id")

	// Forward reference with a composite table-level PK: an empty ref list
	// on a table-level FK resolves against the referenced table declared
	// later in the same file, in both derivations, and the checker then
	// enforces it against supplied referenced rows.
	cf := must_compile(t, "CREATE TABLE shipments (tenant_id INT NOT NULL, org_id INT NOT NULL, FOREIGN KEY (tenant_id, org_id) REFERENCES org_users);\nCREATE TABLE org_users (tenant_id INT NOT NULL, org_id INT NOT NULL, PRIMARY KEY (tenant_id, org_id));", {table_name = "shipments"})
	defer destroy(cf)
	testing.expect_value(t, len(cf.meta.foreign_keys), 1)
	testing.expect_value(t, len(cf.meta.foreign_keys[0].ref_columns), 2)
	testing.expect_value(t, cf.meta.foreign_keys[0].ref_columns[0], "tenant_id")
	testing.expect_value(t, cf.meta.foreign_keys[0].ref_columns[1], "org_id")
	extf, _ := cf.description.ext.(rules.Sql_Table_Ext)
	testing.expect_value(t, len(extf.foreign_keys), 1)
	testing.expect_value(t, len(extf.foreign_keys[0].ref_columns), 2)
	testing.expect_value(t, extf.foreign_keys[0].ref_columns[1], "org_id")
	refd_f := make(map[string][]map[string]string, context.temp_allocator)
	refd_f["org_users"] = []map[string]string{fk_row({{"tenant_id", "1"}, {"org_id", "9"}})}
	srows_f := []map[string]string{
		fk_row({{"tenant_id", "1"}, {"org_id", "9"}}),
		fk_row({{"tenant_id", "1"}, {"org_id", "8"}}),
	}
	vsf, verr_f := ddl.check_foreign_keys(cf.meta.foreign_keys, cf.meta.schema_name, cf.meta.table_name, cf.meta.primary_key, srows_f, refd_f)
	defer ddl.fk_violations_destroy(vsf)
	testing.expect(t, verr_f == nil)
	testing.expect_value(t, len(vsf), 1)

	// A qualified ref to a table declared bare resolves too.
	cq := must_compile(t, "CREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);\nCREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES public.orgs);", {table_name = "users"})
	defer destroy(cq)
	testing.expect_value(t, len(cq.meta.foreign_keys), 1)
	testing.expect_value(t, len(cq.meta.foreign_keys[0].ref_columns), 1)
	testing.expect_value(t, cq.meta.foreign_keys[0].ref_columns[0], "id")

	// A genuinely absent referenced table (or a different schema) keeps the
	// empty ref list, in both derivations, and checking skips the key.
	ca := must_compile(t, "CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs);", {table_name = "users"})
	defer destroy(ca)
	testing.expect_value(t, len(ca.meta.foreign_keys), 1)
	testing.expect_value(t, len(ca.meta.foreign_keys[0].ref_columns), 0)
	exta, _ := ca.description.ext.(rules.Sql_Table_Ext)
	testing.expect_value(t, len(exta.foreign_keys), 1)
	testing.expect_value(t, len(exta.foreign_keys[0].ref_columns), 0)

	// Meta and ext agree: both carry the PK separately and list only the
	// non-primary UNIQUE group in unique_columns.
	c3 := must_compile(t, "CREATE TABLE t (id INT NOT NULL PRIMARY KEY, code TEXT UNIQUE);")
	defer destroy(c3)
	testing.expect_value(t, len(c3.meta.primary_key), 1)
	testing.expect_value(t, c3.meta.primary_key[0], "id")
	testing.expect_value(t, len(c3.meta.unique_columns), 1)
	testing.expect_value(t, c3.meta.unique_columns[0][0], "code")
	ext3, _ := c3.description.ext.(rules.Sql_Table_Ext)
	testing.expect_value(t, len(ext3.unique_columns), 1)
	testing.expect_value(t, ext3.unique_columns[0][0], "code")
}

@(test)
test_compare_key_changes_downgrade_verdicts :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	old_d, oerr := ddl.compile_description(transmute([]u8)string("CREATE TABLE users (id INT NOT NULL);"))
	testing.expect_value(t, oerr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&old_d)
	new_d, nerr := ddl.compile_description(transmute([]u8)string("CREATE TABLE users (id INT NOT NULL PRIMARY KEY);"))
	testing.expect_value(t, nerr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&new_d)

	// Tightening (Narrows): backward downgraded, forward still proven.
	cmp, cerr := schema.compare(&old_d, &new_d)
	testing.expect(t, cerr == nil)
	defer schema.comparison_destroy(&cmp)
	testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.Unknown)
	testing.expect_value(t, cmp.old_in_new.reason, "primaryKey")
	testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.Yes)

	// Loosening (Widens): forward downgraded, backward still proven.
	cmp_r, cerr_r := schema.compare(&new_d, &old_d)
	testing.expect(t, cerr_r == nil)
	defer schema.comparison_destroy(&cmp_r)
	testing.expect_value(t, cmp_r.new_in_old.verdict, schema.Verdict.Unknown)
	testing.expect_value(t, cmp_r.old_in_new.verdict, schema.Verdict.Yes)

	// Case-only ref spelling and an empty-vs-explicit ref list are no change.
	a_d, aerr := ddl.compile_description(transmute([]u8)string("CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES ORGS);\nCREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);"), {table_name = "users"})
	testing.expect_value(t, aerr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&a_d)
	b_d, berr := ddl.compile_description(transmute([]u8)string("CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs(ID));\nCREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);"), {table_name = "users"})
	testing.expect_value(t, berr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&b_d)
	cmp_f, cerr_f := schema.compare(&a_d, &b_d)
	testing.expect(t, cerr_f == nil)
	defer schema.comparison_destroy(&cmp_f)
	_, _, _, has_fk := find_change(&cmp_f, "foreignKey")
	testing.expect(t, !has_fk)
}

@(test)
test_compare_key_group_add_remove_keeps_provable_direction :: proc(t: ^testing.T) {
	util.deadline(t)
	// Keys constrain whole datasets, not single rows, so a key-only change
	// can never prove the contradicted direction false (no single-row
	// witness; the added key may be redundant): it downgrades that
	// direction from Yes to Unknown. Purely adding a group only shrinks
	// the valid datasets, so the forward direction stays proven; purely
	// removing one only grows them, so backward stays proven.
	base_uq := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, code TEXT);"
	more_uq := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, code TEXT UNIQUE);"
	cmp, old_d, new_d := compare_sql_pair(t, base_uq, more_uq)
	defer rules.description_destroy(&old_d)
	defer rules.description_destroy(&new_d)
	defer schema.comparison_destroy(&cmp)
	_, _, eff_uq, found_uq := find_change(&cmp, "uniqueKeys")
	testing.expect(t, found_uq)
	testing.expect_value(t, eff_uq, schema.Effect.Narrows)
	testing.expect_value(t, cmp.old_in_new.verdict, schema.Verdict.Unknown)
	testing.expect_value(t, cmp.old_in_new.reason, "uniqueKeys")
	testing.expect_value(t, cmp.new_in_old.verdict, schema.Verdict.Yes)

	cmp_r, old_r, new_r := compare_sql_pair(t, more_uq, base_uq)
	defer rules.description_destroy(&old_r)
	defer rules.description_destroy(&new_r)
	defer schema.comparison_destroy(&cmp_r)
	_, _, eff_r, found_r := find_change(&cmp_r, "uniqueKeys")
	testing.expect(t, found_r)
	testing.expect_value(t, eff_r, schema.Effect.Widens)
	testing.expect_value(t, cmp_r.old_in_new.verdict, schema.Verdict.Yes)
	testing.expect_value(t, cmp_r.new_in_old.verdict, schema.Verdict.Unknown)
	testing.expect_value(t, cmp_r.new_in_old.reason, "uniqueKeys")

	// The same monotonicity holds for a pure foreign-key addition.
	cmp_fk, old_fk, new_fk := compare_sql_pair(
		t,
		"CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs(id), mgr_id INT);",
		"CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs(id), mgr_id INT REFERENCES orgs(id));",
	)
	defer rules.description_destroy(&old_fk)
	defer rules.description_destroy(&new_fk)
	defer schema.comparison_destroy(&cmp_fk)
	_, _, eff_fk, found_fk := find_change(&cmp_fk, "foreignKey")
	testing.expect(t, found_fk)
	testing.expect_value(t, eff_fk, schema.Effect.Narrows)
	testing.expect_value(t, cmp_fk.old_in_new.verdict, schema.Verdict.Unknown)
	testing.expect_value(t, cmp_fk.new_in_old.verdict, schema.Verdict.Yes)

	// Replacing a group with an incomparable one proves neither direction.
	cmp_b, old_b, new_b := compare_sql_pair(
		t,
		"CREATE TABLE users (id INT NOT NULL, email TEXT UNIQUE, code TEXT);",
		"CREATE TABLE users (id INT NOT NULL, email TEXT, code TEXT UNIQUE);",
	)
	defer rules.description_destroy(&old_b)
	defer rules.description_destroy(&new_b)
	defer schema.comparison_destroy(&cmp_b)
	_, _, eff_b, found_b := find_change(&cmp_b, "uniqueKeys")
	testing.expect(t, found_b)
	testing.expect_value(t, eff_b, schema.Effect.Both)
	testing.expect_value(t, cmp_b.old_in_new.verdict, schema.Verdict.Unknown)
	testing.expect_value(t, cmp_b.new_in_old.verdict, schema.Verdict.Unknown)
}

@(test)
test_fk_cross_schema_no_collision_and_delimiter_safe_composite :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// Cross-schema non-collision: billing.users must never match auth.users.
	c := must_compile(t, "CREATE TABLE billing.invoices (id INT NOT NULL PRIMARY KEY, user_id INT REFERENCES billing.users(id));")
	defer destroy(c)
	rows := []map[string]string{
		fk_row({{"id", "1"}, {"user_id", "99"}}),
	}
	auth_only := make(map[string][]map[string]string, context.temp_allocator)
	auth_only["auth.users"] = []map[string]string{fk_row({{"id", "1"}})}
	vs_auth, err_auth := ddl.check_foreign_keys(c.meta.foreign_keys, c.meta.schema_name, c.meta.table_name, c.meta.primary_key, rows, auth_only)
	defer ddl.fk_violations_destroy(vs_auth)
	testing.expect(t, err_auth == nil)
	testing.expect_value(t, len(vs_auth), 0)

	// Matching schema or bare table name in `referenced` still enforces the FK.
	billing_ref := make(map[string][]map[string]string, context.temp_allocator)
	billing_ref["billing.users"] = []map[string]string{fk_row({{"id", "1"}})}
	vs_bill, err_bill := ddl.check_foreign_keys(c.meta.foreign_keys, c.meta.schema_name, c.meta.table_name, c.meta.primary_key, rows, billing_ref)
	defer ddl.fk_violations_destroy(vs_bill)
	testing.expect(t, err_bill == nil)
	testing.expect_value(t, len(vs_bill), 1)

	bare_ref := make(map[string][]map[string]string, context.temp_allocator)
	bare_ref["users"] = []map[string]string{fk_row({{"id", "1"}})}
	vs_bare, err_bare := ddl.check_foreign_keys(c.meta.foreign_keys, c.meta.schema_name, c.meta.table_name, c.meta.primary_key, rows, bare_ref)
	defer ddl.fk_violations_destroy(vs_bare)
	testing.expect(t, err_bare == nil)
	testing.expect_value(t, len(vs_bare), 1)

	// Composite FK with 0x1f inside component values must not collide.
	c_comp := must_compile(t, "CREATE TABLE child (id INT PRIMARY KEY, a TEXT, b TEXT, FOREIGN KEY (a, b) REFERENCES parent(a, b));")
	defer destroy(c_comp)
	ref_comp := make(map[string][]map[string]string, context.temp_allocator)
	ref_comp["parent"] = []map[string]string{
		fk_row({{"a", "x\x1fy"}, {"b", "z"}}),
	}
	c_rows := []map[string]string{
		fk_row({{"id", "1"}, {"a", "x\x1fy"}, {"b", "z"}}),
		fk_row({{"id", "2"}, {"a", "x"}, {"b", "y\x1fz"}}),
	}
	vs_comp, err_comp := ddl.check_foreign_keys(c_comp.meta.foreign_keys, c_comp.meta.schema_name, c_comp.meta.table_name, c_comp.meta.primary_key, c_rows, ref_comp)
	defer ddl.fk_violations_destroy(vs_comp)
	testing.expect(t, err_comp == nil)
	testing.expect_value(t, len(vs_comp), 1)
	if len(vs_comp) == 1 {
		testing.expect_value(t, vs_comp[0].row, 1)
	}
}

@(test)
test_fk_match_full_omitted_ref_arity_and_unique_dedup :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)

	// MATCH FULL: all-NULL passes, partial NULL fails, complete non-matching fails.
	c_mf := must_compile(t, "CREATE TABLE shipments (id INT PRIMARY KEY, tenant_id INT, org_id INT, FOREIGN KEY (tenant_id, org_id) REFERENCES org_users(tenant_id, org_id) MATCH FULL);")
	defer destroy(c_mf)
	testing.expect_value(t, len(c_mf.meta.foreign_keys), 1)
	if len(c_mf.meta.foreign_keys) == 1 {
		testing.expect(t, c_mf.meta.foreign_keys[0].match_full)
	}
	ref_mf := make(map[string][]map[string]string, context.temp_allocator)
	ref_mf["org_users"] = []map[string]string{fk_row({{"tenant_id", "1"}, {"org_id", "9"}})}
	mf_rows := []map[string]string{
		fk_row({{"id", "1"}}),
		fk_row({{"id", "2"}, {"tenant_id", "1"}}),
		fk_row({{"id", "3"}, {"tenant_id", "1"}, {"org_id", "9"}}),
		fk_row({{"id", "4"}, {"tenant_id", "1"}, {"org_id", "8"}}),
	}
	vs_mf, err_mf := ddl.check_foreign_keys(c_mf.meta.foreign_keys, c_mf.meta.schema_name, c_mf.meta.table_name, c_mf.meta.primary_key, mf_rows, ref_mf)
	defer ddl.fk_violations_destroy(vs_mf)
	testing.expect(t, err_mf == nil)
	testing.expect_value(t, len(vs_mf), 2)
	if len(vs_mf) == 2 {
		testing.expect_value(t, vs_mf[0].row, 1)
		testing.expect_value(t, vs_mf[1].row, 3)
	}

	// Omitted ref_columns against a same-file composite PK of different arity is rejected.
	mis_pk := compile_error(t, "CREATE TABLE orgs (a INT, b INT, PRIMARY KEY (a, b));\nCREATE TABLE users (id INT, org_id INT REFERENCES orgs);", {table_name = "users"})
	testing.expect_value(t, mis_pk.kind, ddl.Error_Kind.Syntax)
	testing.expect(t, strings.contains(mis_pk.message, "column count mismatch"), mis_pk.message)
	ddl.error_destroy(&mis_pk)

	// Duplicate UNIQUE constraints collapse in ext, meta, and array keys.
	c_uq := must_compile(t, "CREATE TABLE t (id INT PRIMARY KEY, email TEXT UNIQUE, UNIQUE (email), UNIQUE (EMAIL));", {as_array = true})
	defer destroy(c_uq)
	testing.expect_value(t, len(c_uq.meta.unique_columns), 1)
	ext_uq, is_sql := c_uq.description.ext.(rules.Sql_Table_Ext)
	testing.expect(t, is_sql)
	testing.expect_value(t, len(ext_uq.unique_columns), 1)
	root_arr := c_uq.description.arrays[c_uq.description.nodes[c_uq.description.root].array]
	testing.expect_value(t, len(root_arr.keys), 2)
}
