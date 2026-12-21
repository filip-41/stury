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
compare_sql_pair :: proc(t: ^testing.T, old_sql, new_sql: string, opts := ddl.Compile_Options{}) -> (schema.Comparison, rules.Description, rules.Description) {
	old_d, oerr := ddl.compile_description(transmute([]u8)string(old_sql), opts)
	testing.expect_value(t, oerr.kind, ddl.Error_Kind.None)
	new_d, nerr := ddl.compile_description(transmute([]u8)string(new_sql), opts)
	testing.expect_value(t, nerr.kind, ddl.Error_Kind.None)
	cmp, cerr := schema.compare(&old_d, &new_d)
	testing.expect(t, cerr == nil)
	return cmp, old_d, new_d
}

@(private = "file")
expect_fk_rows :: proc(t: ^testing.T, sql: string, cols: []string, cells: []Maybe(string), want_len: int, loc := #caller_location) -> (^Compiled, []ddl.Fk_Violation) {
	c := must_compile(t, sql, loc = loc)
	ext := sql_ext(c)
	vs, verr := ddl.check_self_foreign_keys_flat(ext.foreign_keys, ext.schema_name, ext.table_name, ext.primary_key, cols, cells)
	testing.expect(t, verr == nil, loc = loc)
	testing.expect_value(t, len(vs), want_len, loc = loc)
	return c, vs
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
		UNIQUE (tenant_dummy),
		FOREIGN KEY (tenant_dummy) REFERENCES orgs(id)
	);
	`
	// The bogus group above names no column and is dropped from the ext.
	c := must_compile(t, sql, {table_name = "users"})
	defer destroy(c)
	ext, is_sql := c.description.ext.(rules.Sql_Table_Ext)
	testing.expect(t, is_sql)
	testing.expect_value(t, ext.table_name, "users")
	testing.expect_value(t, ext.table_count, 2)
	testing.expect_value(t, ext.uncompiled_checks, 0)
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

	// A deep clone carries the key facts and counts and frees cleanly.
	dst, cerr := rules.clone_description(&c.description)
	testing.expect(t, cerr == nil)
	defer rules.description_destroy(&dst)
	dext, dok := dst.ext.(rules.Sql_Table_Ext)
	testing.expect(t, dok)
	testing.expect_value(t, dext.table_count, 2)
	testing.expect_value(t, dext.uncompiled_checks, 0)
	testing.expect_value(t, len(dext.primary_key), 1)
	testing.expect_value(t, dext.primary_key[0], "id")
	testing.expect_value(t, len(dext.unique_columns), 1)
	testing.expect_value(t, len(dext.foreign_keys), 1)
	testing.expect_value(t, dext.foreign_keys[0].ref_table, "orgs")

	// Selecting the other table by name picks its own keys.
	orgs_c := must_compile(t, sql, {table_name = "orgs"})
	defer destroy(orgs_c)
	oext := sql_ext(orgs_c)
	testing.expect_value(t, oext.table_name, "orgs")
	testing.expect_value(t, len(oext.primary_key), 1)
	testing.expect_value(t, oext.primary_key[0], "id")
	testing.expect_value(t, len(oext.foreign_keys), 0)
	testing.expect_value(t, oext.table_count, 2)
}

@(test)
test_self_fk_flat_pass_missing_and_null :: proc(t: ^testing.T) {
	util.deadline(t)
	// Self-reference: a NULL/missing manager passes (MATCH SIMPLE), a present-but-absent manager fails.
	c, vs := expect_fk_rows(t,
		"CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES employees(id));",
		{"id", "manager_id"}, {"1", nil, "2", "1", "3", "99", "4", "2"}, 1)
	defer destroy(c)
	defer ddl.fk_violations_destroy(vs)
	if len(vs) == 1 {
		testing.expect_value(t, vs[0].row, 2)
		testing.expect_value(t, len(vs[0].values), 1)
		testing.expect_value(t, vs[0].values[0], Maybe(string)("99"))
		testing.expect_value(t, vs[0].ref_table, "employees")
	}
	// Partial `col_names` omitting `manager_id` skips the FK instead of reporting false violations (C5).
	ext := sql_ext(c)
	vs_p, verr_p := ddl.check_self_foreign_keys_flat(ext.foreign_keys, ext.schema_name, ext.table_name, ext.primary_key, {"id"}, {"1", "2"})
	defer ddl.fk_violations_destroy(vs_p)
	testing.expect(t, verr_p == nil && len(vs_p) == 0)

	// Non-self foreign key is skipped, never a violation.
	c2, vs2 := expect_fk_rows(t,
		"CREATE TABLE orders (id INT NOT NULL PRIMARY KEY, org_id INT REFERENCES orgs(id));",
		{"id", "org_id"}, {"10", "2", "11", "7", "12", nil}, 0)
	defer destroy(c2)
	defer ddl.fk_violations_destroy(vs2)

	// Empty ref_columns on a self-reference resolves to the primary key.
	c3, vs3 := expect_fk_rows(t,
		"CREATE TABLE nodes (id INT NOT NULL PRIMARY KEY, parent_id INT REFERENCES nodes);",
		{"ID", "PARENT_ID"}, {"1", nil, "2", "5"}, 1)
	defer destroy(c3)
	defer ddl.fk_violations_destroy(vs3)
	if len(vs3) == 1 {
		testing.expect_value(t, vs3[0].row, 1)
		testing.expect_value(t, vs3[0].ref_columns[0], "id")
	}

	// Composite self-referencing foreign key: the whole tuple must be present; partial NULL passes under MATCH SIMPLE.
	c4, vs4 := expect_fk_rows(t,
		"CREATE TABLE nodes (tenant_id INT NOT NULL, node_id INT NOT NULL, parent_tenant INT, parent_node INT, PRIMARY KEY (tenant_id, node_id), FOREIGN KEY (parent_tenant, parent_node) REFERENCES nodes(tenant_id, node_id));",
		{"tenant_id", "node_id", "parent_tenant", "parent_node"},
		{"1", "9", nil, nil, "1", "10", "1", "9", "1", "11", "1", nil, "1", "12", "1", "8"}, 1)
	defer destroy(c4)
	defer ddl.fk_violations_destroy(vs4)
	if len(vs4) == 1 {
		testing.expect_value(t, vs4[0].row, 3)
		testing.expect_value(t, len(vs4[0].values), 2)
		testing.expect_value(t, vs4[0].values[0], Maybe(string)("1"))
		testing.expect_value(t, vs4[0].values[1], Maybe(string)("8"))
	}
}

@(test)
test_compare_reports_key_changes :: proc(t: ^testing.T) {
	util.deadline(t)
	old_sql := "CREATE TABLE users (id INT NOT NULL, email TEXT, org_id INT);"
	new_sql := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, org_id INT REFERENCES orgs(id));"
	cmp, old_d, new_d := compare_sql_pair(t, old_sql, new_sql)
	defer rules.description_destroy(&old_d)
	defer rules.description_destroy(&new_d)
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
	// Exported predicate: a qualified ref matches a table declared bare,
	// an unqualified ref matches any schema, a foreign schema does not.
	testing.expect(t, ddl.is_self_reference("public.employees", "", "employees"))
	testing.expect(t, ddl.is_self_reference("employees", "public", "employees"))
	testing.expect(t, ddl.is_self_reference("public.employees", "public", "employees"))
	testing.expect(t, !ddl.is_self_reference("other.employees", "public", "employees"))
	testing.expect(t, !ddl.is_self_reference("public.orders", "", "employees"))

	c, vs := expect_fk_rows(t,
		"CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES public.employees(id));",
		{"id", "manager_id"}, {"1", nil, "3", "99"}, 1)
	defer destroy(c)
	defer ddl.fk_violations_destroy(vs)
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
	// Identical duplicate declarations (including bare vs qualified self-FK, C9) collapse to one on `Sql_Table_Ext`.
	c, vs := expect_fk_rows(t,
		"CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES employees(id), FOREIGN KEY (manager_id) REFERENCES public.employees(id));",
		{"id", "manager_id"}, {"1", nil, "3", "99"}, 1)
	defer destroy(c)
	defer ddl.fk_violations_destroy(vs)
	testing.expect_value(t, len(sql_ext(c).foreign_keys), 1)

	// An empty ref list resolves against the same-file referenced PK.
	c2 := must_compile(t, "CREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);\nCREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs);", {table_name = "users"})
	defer destroy(c2)
	ext2 := sql_ext(c2)
	testing.expect_value(t, len(ext2.foreign_keys), 1)
	testing.expect_value(t, len(ext2.foreign_keys[0].ref_columns), 1)
	testing.expect_value(t, ext2.foreign_keys[0].ref_columns[0], "id")

	// Forward reference with a composite table-level PK: an empty ref list
	// on a table-level FK resolves against the referenced table declared
	// later in the same file.
	cf := must_compile(t, "CREATE TABLE shipments (tenant_id INT NOT NULL, org_id INT NOT NULL, FOREIGN KEY (tenant_id, org_id) REFERENCES org_users);\nCREATE TABLE org_users (tenant_id INT NOT NULL, org_id INT NOT NULL, PRIMARY KEY (tenant_id, org_id));", {table_name = "shipments"})
	defer destroy(cf)
	extf := sql_ext(cf)
	testing.expect_value(t, len(extf.foreign_keys), 1)
	testing.expect_value(t, len(extf.foreign_keys[0].ref_columns), 2)
	testing.expect_value(t, extf.foreign_keys[0].ref_columns[0], "tenant_id")
	testing.expect_value(t, extf.foreign_keys[0].ref_columns[1], "org_id")

	// A qualified ref to a table declared bare resolves too; unqualified prefers caller's schema (C6).
	cq := must_compile(t, "CREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);\nCREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES public.orgs);", {table_name = "users"})
	defer destroy(cq)
	extq := sql_ext(cq)
	testing.expect_value(t, len(extq.foreign_keys), 1)
	testing.expect_value(t, len(extq.foreign_keys[0].ref_columns), 1)
	testing.expect_value(t, extq.foreign_keys[0].ref_columns[0], "id")
	cs := must_compile(t, "CREATE TABLE a.orgs (id INT PRIMARY KEY);\nCREATE TABLE b.orgs (k INT PRIMARY KEY);\nCREATE TABLE b.users (org_id INT REFERENCES orgs);", {table_name = "b.users"})
	defer destroy(cs)
	testing.expect_value(t, sql_ext(cs).foreign_keys[0].ref_columns[0], "k")

	// A genuinely absent referenced table keeps the empty ref list.
	ca := must_compile(t, "CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs);", {table_name = "users"})
	defer destroy(ca)
	exta := sql_ext(ca)
	testing.expect_value(t, len(exta.foreign_keys), 1)
	testing.expect_value(t, len(exta.foreign_keys[0].ref_columns), 0)

	// `Sql_Table_Ext` carries the PK separately and lists only the
	// non-primary UNIQUE group in unique_columns.
	c3 := must_compile(t, "CREATE TABLE t (id INT NOT NULL PRIMARY KEY, code TEXT UNIQUE);")
	defer destroy(c3)
	ext3 := sql_ext(c3)
	testing.expect_value(t, len(ext3.primary_key), 1)
	testing.expect_value(t, ext3.primary_key[0], "id")
	testing.expect_value(t, len(ext3.unique_columns), 1)
	testing.expect_value(t, ext3.unique_columns[0][0], "code")
}

@(test)
test_compare_key_changes_downgrade_verdicts :: proc(t: ^testing.T) {
	util.deadline(t)
	cmp, old_d, new_d := compare_sql_pair(t, "CREATE TABLE users (id INT NOT NULL);", "CREATE TABLE users (id INT NOT NULL PRIMARY KEY);")
	defer rules.description_destroy(&old_d)
	defer rules.description_destroy(&new_d)
	defer schema.comparison_destroy(&cmp)

	// Tightening (Narrows): backward downgraded, forward still proven.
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
	cmp_f, a_d, b_d := compare_sql_pair(t,
		"CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES ORGS);\nCREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);",
		"CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs(ID));\nCREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);",
		{table_name = "users"})
	defer rules.description_destroy(&a_d)
	defer rules.description_destroy(&b_d)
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

	// Cross-schema non-collision: billing.invoices referencing auth.invoices is not a self-reference.
	c, vs_auth := expect_fk_rows(t,
		"CREATE TABLE billing.invoices (id INT NOT NULL PRIMARY KEY, parent_id INT REFERENCES auth.invoices(id));",
		{"id", "parent_id"}, {"1", "99"}, 0)
	defer destroy(c)
	defer ddl.fk_violations_destroy(vs_auth)

	// Same schema or unqualified self-reference is enforced.
	c_same, vs_same := expect_fk_rows(t,
		"CREATE TABLE billing.invoices (id INT NOT NULL PRIMARY KEY, parent_id INT REFERENCES billing.invoices(id));",
		{"id", "parent_id"}, {"1", "99"}, 1)
	defer destroy(c_same)
	defer ddl.fk_violations_destroy(vs_same)

	// Composite self-FK with 0x1f inside component values must not collide.
	c_comp, vs_comp := expect_fk_rows(t,
		"CREATE TABLE nodes (a TEXT NOT NULL, b TEXT NOT NULL, pa TEXT, pb TEXT, PRIMARY KEY (a, b), FOREIGN KEY (pa, pb) REFERENCES nodes(a, b));",
		{"a", "b", "pa", "pb"},
		{"x\x1fy", "z", nil, nil, "k1", "v1", "x\x1fy", "z", "k2", "v2", "x", "y\x1fz"}, 1)
	defer destroy(c_comp)
	defer ddl.fk_violations_destroy(vs_comp)
	if len(vs_comp) == 1 {
		testing.expect_value(t, vs_comp[0].row, 2)
	}
}

@(test)
test_fk_match_full_omitted_ref_arity_and_unique_dedup :: proc(t: ^testing.T) {
	util.deadline(t)

	// MATCH FULL: all-NULL passes, partial NULL fails, complete matching passes, complete non-matching fails.
	c_mf, vs_mf := expect_fk_rows(t,
		"CREATE TABLE nodes (tenant_id INT NOT NULL, org_id INT NOT NULL, p_tenant INT, p_org INT, PRIMARY KEY (tenant_id, org_id), FOREIGN KEY (p_tenant, p_org) REFERENCES nodes(tenant_id, org_id) MATCH FULL);",
		{"tenant_id", "org_id", "p_tenant", "p_org"},
		{"1", "9", nil, nil, "1", "10", "1", nil, "1", "11", "1", "9", "1", "12", "1", "8"}, 2)
	defer destroy(c_mf)
	defer ddl.fk_violations_destroy(vs_mf)
	ext_mf := sql_ext(c_mf)
	testing.expect(t, len(ext_mf.foreign_keys) == 1 && ext_mf.foreign_keys[0].match_full)
	if len(vs_mf) == 2 {
		testing.expect_value(t, vs_mf[0].row, 1)
		testing.expect_value(t, vs_mf[0].values[0], Maybe(string)("1"))
		testing.expect_value(t, vs_mf[0].values[1], nil)
		testing.expect_value(t, vs_mf[1].row, 3)
	}

	// Omitted ref_columns against a same-file composite PK of different arity is rejected.
	mis_pk := compile_error(t, "CREATE TABLE orgs (a INT, b INT, PRIMARY KEY (a, b));\nCREATE TABLE users (id INT, org_id INT REFERENCES orgs);", {table_name = "users"})
	testing.expect_value(t, mis_pk.kind, ddl.Error_Kind.Syntax)
	testing.expect(t, strings.contains(mis_pk.message, "column count mismatch"), mis_pk.message)
	ddl.error_destroy(&mis_pk)

	// Duplicate UNIQUE constraints (including UNIQUE matching PK, G156-F01) collapse in ext and array keys.
	c_uq := must_compile(t, "CREATE TABLE t (id INT PRIMARY KEY, email TEXT UNIQUE, UNIQUE (id), UNIQUE (email), UNIQUE (EMAIL));", {as_array = true})
	defer destroy(c_uq)
	ext_uq, is_sql := c_uq.description.ext.(rules.Sql_Table_Ext)
	testing.expect(t, is_sql)
	testing.expect_value(t, len(ext_uq.unique_columns), 1)
	root_arr := c_uq.description.arrays[c_uq.description.nodes[c_uq.description.root].array]
	testing.expect_value(t, len(root_arr.keys), 2)
}
