// Regression tests for `--table` selection in multi-table SQL DDL schemas,
// the CSV-of-rows workflow (each row against the selected table, primary-key
// and unique constraints across rows, foreign keys as a separate pass), and
// schema diff reporting primary/unique/foreign-key changes.
package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(private = "file")
DDL_MULTI :: `
CREATE TABLE users (id INT NOT NULL PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE);
CREATE TABLE orders (order_id INT NOT NULL PRIMARY KEY, total INT NOT NULL);
CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES employees(id));
`

@(test)
cli_table_selects_from_multi_table_ddl :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	ddl_p := write_tmp_file(t, dir, "multi.sql", transmute([]u8)string(DDL_MULTI)); defer delete(ddl_p)

	// Without --table the first table is used, with a warning naming it.
	{
		r := invoke_str({"check", "--schema", ddl_p}, `{"id":1,"name":"ada","email":"a@x"}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "defines 3 tables") && strings.contains(r.stderr, `"users"`) && strings.contains(r.stderr, "--table"), r.stderr)
	}
	// --table selects another table and silences the multi-table warning.
	{
		r := invoke_str({"check", "--schema", ddl_p, "--table", "orders"}, `{"order_id":1,"total":5}`); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "orders row failed: %s", r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "defines 3 tables"), r.stderr)
	}
	{
		r := invoke_str({"check", "--schema", ddl_p, "--table", "orders"}, `{"id":1,"name":"ada"}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
	}
	// Schema-qualified selection spelling also works.
	{
		r := invoke_str({"check", "--schema", ddl_p, "--table", "ignored.orders"}, `{"order_id":1,"total":5}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, `table "ignored.orders" not found`), r.stderr)
	}
	// A missing table is a usage error naming the table.
	{
		r := invoke_str({"check", "--schema", ddl_p, "--table", "nope"}, `{"id":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, `table "nope" not found in SQL DDL`), r.stderr)
	}
	// --table on a non-DDL schema and without any schema are usage errors.
	{
		js_p := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(js_p)
		r := invoke_str({"check", "--schema", js_p, "--table", "users"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "applies only to SQL DDL schemas"), r.stderr)
	}
	{
		r := invoke_str({"check", "--table", "users"}, `{"id":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--table requires --schema"), r.stderr)
	}
	// Case-insensitive table selection, as in the DDL reader.
	{
		r := invoke_str({"check", "--schema", ddl_p, "--table", "ORDERS"}, `{"order_id":1,"total":5}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
}

@(test)
cli_ddl_csv_rows_pk_unique_and_typed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	ddl_p := write_tmp_file(t, dir, "multi.sql", transmute([]u8)string(DDL_MULTI)); defer delete(ddl_p)
	csv_ok := write_tmp_file(t, dir, "users.csv", transmute([]u8)string("id,name,email\n1,ada,a@x\n2,bob,b@x\n")); defer delete(csv_ok)

	// The common workflow: a CSV of rows validated row by row against the
	// selected table (numeric cells typed with --infer, as documented).
	{
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", csv_ok}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "valid CSV failed: %s", r.stderr)
	}
	// Without --infer the cells stay strings and fail the INT column type.
	{
		r := invoke({"check", "--schema", ddl_p, "--table", "users", csv_ok}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "expected integer"), r.stderr)
	}
	// Duplicate primary key across rows.
	{
		p := write_tmp_file(t, dir, "dup_pk.csv", transmute([]u8)string("id,name,email\n1,ada,a@x\n1,bob,b@x\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "duplicate primary key"), r.stderr)
	}
	// Duplicate UNIQUE value across rows with distinct primary keys.
	{
		p := write_tmp_file(t, dir, "dup_uq.csv", transmute([]u8)string("id,name,email\n1,ada,same@x\n2,bob,same@x\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "duplicate unique key"), r.stderr)
	}
	// Header-to-table matching: a required column absent from the header
	// fails every row; an extra header column is an additional property.
	{
		p := write_tmp_file(t, dir, "noname.csv", transmute([]u8)string("id,email\n1,a@x\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, `"name"`), r.stderr)
	}
	{
		p := write_tmp_file(t, dir, "extra.csv", transmute([]u8)string("id,name,email,extra\n1,ada,a@x,x\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "additional property"), r.stderr)
	}
	// Typed failure in a cell.
	{
		p := write_tmp_file(t, dir, "badtype.csv", transmute([]u8)string("id,name,email\nabc,ada,a@x\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "expected integer"), r.stderr)
	}
	// Headerless CSV rows are arrays, not row objects: rejected (the header
	// is what maps cells to table columns).
	{
		p := write_tmp_file(t, dir, "nohdr.csv", transmute([]u8)string("1,ada,a@x\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", "--no-header", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "expected object"), r.stderr)
	}
	// The same workflow via stdin with --from csv.
	{
		r := invoke_str({"check", "--from", "csv", "--schema", ddl_p, "--table", "users", "--infer"}, "id,name,email\n1,ada,a@x\n"); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "stdin CSV failed: %s", r.stderr)
	}
	// fmt --schema takes the same path.
	{
		r := invoke({"fmt", "--to", "json", "-c", "--schema", ddl_p, "--table", "users", "--infer", csv_ok}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "fmt CSV failed: %s", r.stderr)
	}
}

@(test)
cli_ddl_csv_foreign_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	ddl_p := write_tmp_file(t, dir, "multi.sql", transmute([]u8)string(DDL_MULTI)); defer delete(ddl_p)

	// Self-referencing foreign key: NULL manager passes (MATCH SIMPLE) and
	// a manager present in the same file passes.
	{
		p := write_tmp_file(t, dir, "emp_ok.csv", transmute([]u8)string("id,manager_id\n1,\n2,1\n3,2\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "employees", "--infer", p}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "valid self-FK CSV failed: %s", r.stderr)
	}
	// A manager absent from the file fails the separate FK pass.
	{
		p := write_tmp_file(t, dir, "emp_bad.csv", transmute([]u8)string("id,manager_id\n1,\n3,99\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "employees", "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "foreign key constraint failed: manager_id -> employees(id): 99"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "/1/manager_id"), r.stderr)
	}
	// A foreign key to another table is skipped in a single-file check:
	// the parent rows are not in this dataset (documented behavior).
	{
		xddl := write_tmp_file(t, dir, "x.sql", transmute([]u8)string("CREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);\nCREATE TABLE orders (id INT NOT NULL PRIMARY KEY, org_id INT REFERENCES orgs(id));\n")); defer delete(xddl)
		p := write_tmp_file(t, dir, "ord.csv", transmute([]u8)string("id,org_id\n1,99\n")); defer delete(p)
		r := invoke({"check", "--schema", xddl, "--table", "orders", "--infer", p}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "cross-table FK should be skipped with no parent data: %s", r.stderr)
	}
	// Structured reports carry the dedicated foreign-key code.
	{
		p := write_tmp_file(t, dir, "emp_bad2.csv", transmute([]u8)string("id,manager_id\n1,\n3,99\n")); defer delete(p)
		r := invoke({"check", "--schema", ddl_p, "--table", "employees", "--infer", "--report", "json", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"code": "schema.foreign_key"`), r.stdout)
	}
	// Single-row inputs are not FK-checked against an absent parent row.
	{
		r := invoke_str({"check", "--schema", ddl_p, "--table", "employees"}, `{"id":3,"manager_id":99}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
}

@(test)
cli_schema_diff_reports_key_changes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	v1 := write_tmp_file(t, dir, "v1.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL, email TEXT, org_id INT);\n")); defer delete(v1)
	v2 := write_tmp_file(t, dir, "v2.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, org_id INT REFERENCES orgs(id));\n")); defer delete(v2)

	{
		r := invoke({"diff", "--old-schema", v1, "--new-schema", v2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "primaryKey"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "uniqueKeys"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "foreignKey"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "org_id->orgs(id)"), r.stdout)
	}
	{
		r := invoke({"schema", "diff", v1, v2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "foreignKey"), r.stdout)
	}
	{
		r := invoke({"schema", "diff", "--report", "ndjson", v1, v2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"keyword":"primaryKey"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"keyword":"foreignKey"`), r.stdout)
	}
	// Identical schemas report nothing and exit clean.
	{
		r := invoke({"diff", "--old-schema", v2, "--new-schema", v2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, !strings.contains(r.stdout, "foreignKey"), r.stdout)
	}
	// --table selects the compared table in both multi-table files.
	{
		m1 := write_tmp_file(t, dir, "m1.sql", transmute([]u8)string("CREATE TABLE a (id INT NOT NULL);\nCREATE TABLE b (id INT NOT NULL, code TEXT);\n")); defer delete(m1)
		m2 := write_tmp_file(t, dir, "m2.sql", transmute([]u8)string("CREATE TABLE a (id INT NOT NULL);\nCREATE TABLE b (id INT NOT NULL PRIMARY KEY, code TEXT UNIQUE);\n")); defer delete(m2)
		r := invoke({"diff", "--old-schema", m1, "--new-schema", m2, "--table", "b"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "primaryKey: none -> \"id\""), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "uniqueKeys: none -> \"code\""), r.stdout)
		testing.expect(t, !strings.contains(r.stderr, "defines 2 tables"), r.stderr)
	}
}

@(test)
cli_table_help_and_completions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	{
		r := invoke({"check", "--help"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "--table"), r.stdout)
	}
	for shell in ([?]string{"bash", "zsh"}) {
		r := invoke({"completions", shell}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "--table"), r.stdout)
	}
	{
		r := invoke({"completions", "fish"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "-l table"), r.stdout)
	}
	// --table does not apply to edit or inspect.
	{
		r := invoke_str({"edit", "--table", "users", "."}, `{"id":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
	}
}

@(test)
cli_ddl_sheet_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	ddl_p := write_tmp_file(t, dir, "multi.sql", transmute([]u8)string(DDL_MULTI)); defer delete(ddl_p)
	bad_csv := write_tmp_file(t, dir, "emp_bad.csv", transmute([]u8)string("id,manager_id\n1,\n3,99\n")); defer delete(bad_csv)
	dup_csv := write_tmp_file(t, dir, "emp_dup.csv", transmute([]u8)string("id,manager_id\n1,\n1,\n")); defer delete(dup_csv)

	// XLSX/ODS sheets with a header row compile the DDL table as an array
	// of rows (sheet entries are not `tabular`): duplicate PKs fail and
	// the self-FK pass runs, with or without --sheet.
	for pair in ([2]struct{ext, wb_name: string}{{"xlsx", "emp_bad.xlsx"}, {"ods", "emp_bad.ods"}}) {
		rg := invoke({"fmt", "--to", pair.ext, "--infer", bad_csv}); defer run_out_destroy(&rg)
		testing.expectf(t, rg.code == 0, "csv -> %s failed: %s", pair.ext, rg.stderr)
		wb := write_tmp_file(t, dir, pair.wb_name, transmute([]u8)rg.stdout); defer delete(wb)
		r := invoke({"check", "--schema", ddl_p, "--table", "employees", wb}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "foreign key constraint failed: manager_id -> employees(id): 99"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "/1/manager_id"), r.stderr)
	}
	{
		rg := invoke({"fmt", "--to", "xlsx", "--infer", dup_csv}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 0)
		wb := write_tmp_file(t, dir, "emp_dup.xlsx", transmute([]u8)rg.stdout); defer delete(wb)
		r := invoke({"check", "--schema", ddl_p, "--table", "employees", wb}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "duplicate primary key"), r.stderr)
	}
	// Named sheet selection takes the same array path.
	{
		src := write_tmp_file(t, dir, "emps.json", transmute([]u8)string(`{"Employees":[{"id":1,"manager_id":null},{"id":3,"manager_id":99}]}`)); defer delete(src)
		rg := invoke({"fmt", "--to", "xlsx", src}); defer run_out_destroy(&rg)
		testing.expect_value(t, rg.code, 0)
		wb := write_tmp_file(t, dir, "emps.xlsx", transmute([]u8)rg.stdout); defer delete(wb)
		r := invoke({"check", "--schema", ddl_p, "--table", "employees", "--sheet", "Employees", wb}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "foreign key constraint failed"), r.stderr)
	}
}

@(test)
cli_ddl_stdin_schema_real_pipe :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	json_f := write_tmp_file(t, dir, "one.json", transmute([]u8)string(`{"id":1,"name":"ada"}`)); defer delete(json_f)
	users_csv := write_tmp_file(t, dir, "users.csv", transmute([]u8)string("id,name\n1,ada\n")); defer delete(users_csv)

	// Mixed shapes over a real pipe: the DDL stdin schema compiles once
	// (row slot for the JSON input, array slot for the CSV) from the same
	// retained bytes instead of re-reading an exhausted pipe.
	ddl_text := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, name TEXT NOT NULL);\n"
	{
		r := invoke_pipe_stdin_async(t, {"check", "--schema", "-", "--table", "users", "--infer", json_f, users_csv}, transmute([]u8)string(ddl_text)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "mixed-shape stdin DDL (json,csv) failed: %s", r.stderr)
	}
	{
		r := invoke_pipe_stdin_async(t, {"check", "--schema", "-", "--table", "users", "--infer", users_csv, json_f}, transmute([]u8)string(ddl_text)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "reversed mixed-shape stdin DDL (csv,json) failed: %s", r.stderr)
	}
	// A plain JSON Schema on stdin also survives a mixed-shape run (the
	// slots compile identical documents, from retained bytes).
	{
		schema_text := `{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`
		r := invoke_pipe_stdin_async(t, {"check", "--schema", "-", "--infer", json_f}, transmute([]u8)string(schema_text)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "stdin JSON schema failed: %s", r.stderr)
	}
	// DDL over stdin is detected by content, so --table works with it.
	{
		r := invoke_pipe_stdin_async(t, {"check", "--schema", "-", "--table", "users", "--infer", users_csv}, transmute([]u8)string(ddl_text)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "DDL stdin --table failed: %s", r.stderr)
	}
	// A JSON stdin schema is still not a DDL schema for --table.
	{
		r := invoke_pipe_stdin_async(t, {"check", "--schema", "-", "--table", "users", "--infer", users_csv}, transmute([]u8)string(`{"type":"object"}`)); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "applies only to SQL DDL schemas"), r.stderr)
	}
}

@(test)
cli_ddl_review_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	ddl_p := write_tmp_file(t, dir, "multi.sql", transmute([]u8)string(DDL_MULTI)); defer delete(ddl_p)

	// Qualified self-reference to a table declared unqualified is enforced.
	{
		q := write_tmp_file(t, dir, "q.sql", transmute([]u8)string("CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES public.employees(id));\n")); defer delete(q)
		p := write_tmp_file(t, dir, "emp.csv", transmute([]u8)string("id,manager_id\n1,\n3,99\n")); defer delete(p)
		r := invoke({"check", "--schema", q, "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "foreign key constraint failed: manager_id -> public.employees(id): 99"), r.stderr)
	}
	// Composite self-FK through the CLI: whole tuple, NULL component passes.
	{
		c := write_tmp_file(t, dir, "nodes.sql", transmute([]u8)string("CREATE TABLE nodes (tenant_id INT NOT NULL, id INT NOT NULL, p_tenant INT, p_id INT, PRIMARY KEY (tenant_id, id), FOREIGN KEY (p_tenant, p_id) REFERENCES nodes(tenant_id, id));\n")); defer delete(c)
		good := write_tmp_file(t, dir, "nodes_ok.csv", transmute([]u8)string("tenant_id,id,p_tenant,p_id\n1,1,,\n1,2,1,1\n")); defer delete(good)
		bad := write_tmp_file(t, dir, "nodes_bad.csv", transmute([]u8)string("tenant_id,id,p_tenant,p_id\n1,1,,\n1,2,1,9\n")); defer delete(bad)
		rg := invoke({"check", "--schema", c, "--infer", good}); defer run_out_destroy(&rg)
		testing.expectf(t, rg.code == 0, "composite self-FK valid failed: %s", rg.stderr)
		rb := invoke({"check", "--schema", c, "--infer", bad}); defer run_out_destroy(&rb)
		testing.expect_value(t, rb.code, 1)
		testing.expect(t, strings.contains(rb.stderr, "foreign key constraint failed"), rb.stderr)
	}
	// FK column-count mismatch is a compile-time DDL error (exit 2).
	{
		m := write_tmp_file(t, dir, "mis.sql", transmute([]u8)string("CREATE TABLE pairs (a INT);\nCREATE TABLE t (a INT, b INT, FOREIGN KEY (a, b) REFERENCES pairs(a));\n")); defer delete(m)
		r := invoke_str({"check", "--schema", m, "--table", "t"}, `{"a":1,"b":2}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "column count mismatch"), r.stderr)
	}
	// Two inline PRIMARY KEY marks are a compile-time DDL error.
	{
		m := write_tmp_file(t, dir, "duppk.sql", transmute([]u8)string("CREATE TABLE t (a INT PRIMARY KEY, b INT PRIMARY KEY);\n")); defer delete(m)
		r := invoke_str({"check", "--schema", m}, `{"a":1,"b":2}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "multiple primary keys"), r.stderr)
	}
	// Identical duplicate FK declarations report one violation, not two.
	{
		d := write_tmp_file(t, dir, "dupfk.sql", transmute([]u8)string("CREATE TABLE employees (id INT NOT NULL PRIMARY KEY, manager_id INT REFERENCES employees(id), FOREIGN KEY (manager_id) REFERENCES employees(id));\n")); defer delete(d)
		p := write_tmp_file(t, dir, "emp.csv", transmute([]u8)string("id,manager_id\n1,\n3,99\n")); defer delete(p)
		r := invoke({"check", "--schema", d, "--infer", p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, strings.count(r.stderr, "foreign key constraint failed"), 1)
	}
	// Empty and header-only CSVs pass; quoted headers map to columns.
	{
		empty := write_tmp_file(t, dir, "empty.csv", transmute([]u8)string("")); defer delete(empty)
		hdr := write_tmp_file(t, dir, "hdr.csv", transmute([]u8)string("id,name,email\n")); defer delete(hdr)
		quoted := write_tmp_file(t, dir, "quoted.csv", transmute([]u8)string("\"id\",\"name\",\"email\"\n1,ada,a@x\n")); defer delete(quoted)
		for f in ([3]string{empty, hdr, quoted}) {
			r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", f}); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 0, "%s failed: %s", f, r.stderr)
		}
	}
	// A PK column with a DEFAULT may be omitted from every row.
	{
		d := write_tmp_file(t, dir, "def.sql", transmute([]u8)string("CREATE TABLE d (a INT PRIMARY KEY DEFAULT 0, b INT NOT NULL);\n")); defer delete(d)
		p := write_tmp_file(t, dir, "def.csv", transmute([]u8)string("b\n1\n2\n")); defer delete(p)
		r := invoke({"check", "--schema", d, "--table", "d", "--infer", p}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "PK-with-DEFAULT omission failed: %s", r.stderr)
	}
	// Positive schema-qualified selection.
	{
		s := write_tmp_file(t, dir, "qual.sql", transmute([]u8)string("CREATE TABLE public.users (id INT NOT NULL PRIMARY KEY);\nCREATE TABLE public.orders (order_id INT NOT NULL PRIMARY KEY, total INT NOT NULL);\n")); defer delete(s)
		r := invoke_str({"check", "--schema", s, "--table", "public.orders"}, `{"order_id":1,"total":5}`); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "public.orders selection failed: %s", r.stderr)
	}
	// Duplicate primary key across two files passes: keys are per file.
	{
		a := write_tmp_file(t, dir, "a.csv", transmute([]u8)string("id,name,email\n1,ada,a@x\n")); defer delete(a)
		b := write_tmp_file(t, dir, "b.csv", transmute([]u8)string("id,name,email\n1,bob,b@x\n")); defer delete(b)
		r := invoke({"check", "--schema", ddl_p, "--table", "users", "--infer", a, b}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "per-file PK scope failed: %s", r.stderr)
	}
}

@(test)
cli_ddl_compat_parallel_and_baseline :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	ddl_p := write_tmp_file(t, dir, "multi.sql", transmute([]u8)string(DDL_MULTI)); defer delete(ddl_p)
	v1 := write_tmp_file(t, dir, "v1.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL, email TEXT, org_id INT);\n")); defer delete(v1)
	v2 := write_tmp_file(t, dir, "v2.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, org_id INT REFERENCES orgs(id));\n")); defer delete(v2)

	// A key-only Narrows downgrades backward compat (and full), not forward.
	{
		r := invoke({"diff", "--old-schema", v1, "--new-schema", v2, "--compat", "full"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "backward: Unknown") && strings.contains(r.stdout, "not proven at primaryKey"), r.stdout)
	}
	{
		r := invoke({"diff", "--old-schema", v1, "--new-schema", v2, "--compat", "backward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
	}
	{
		r := invoke({"diff", "--old-schema", v1, "--new-schema", v2, "--compat", "forward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	// Reverse (key removal, Widens): backward holds, forward is downgraded.
	{
		r := invoke({"diff", "--old-schema", v2, "--new-schema", v1, "--compat", "backward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	{
		r := invoke({"diff", "--old-schema", v2, "--new-schema", v1, "--compat", "forward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
	}
	// Pure addition of a second UNIQUE group (key-only, existing column):
	// keys constrain datasets, not single rows, so backward is downgraded
	// to Unknown and exits 1, while the provable forward direction holds.
	// Pure removal is the mirror image.
	w1 := write_tmp_file(t, dir, "w1.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, code TEXT);\n")); defer delete(w1)
	w2 := write_tmp_file(t, dir, "w2.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL PRIMARY KEY, email TEXT UNIQUE, code TEXT UNIQUE);\n")); defer delete(w2)
	{
		r := invoke({"diff", "--old-schema", w1, "--new-schema", w2, "--compat", "backward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "backward: Unknown") && strings.contains(r.stdout, "not proven at uniqueKeys"), r.stdout)
	}
	{
		r := invoke({"diff", "--old-schema", w1, "--new-schema", w2, "--compat", "forward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	{
		r := invoke({"diff", "--old-schema", w2, "--new-schema", w1, "--compat", "backward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	{
		r := invoke({"diff", "--old-schema", w2, "--new-schema", w1, "--compat", "forward"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
	}
	// Identifier-case-only and empty-ref spellings are not FK changes.
	{
		a := write_tmp_file(t, dir, "fa.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES ORGS);\nCREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);\n")); defer delete(a)
		b := write_tmp_file(t, dir, "fb.sql", transmute([]u8)string("CREATE TABLE users (id INT NOT NULL, org_id INT REFERENCES orgs(ID));\nCREATE TABLE orgs (id INT NOT NULL PRIMARY KEY);\n")); defer delete(b)
		r := invoke({"diff", "--old-schema", a, "--new-schema", b, "--table", "users"}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "fold-case/empty-ref diff failed: %s (out=%s err=%s)", r.stdout, r.stdout, r.stderr)
		testing.expect(t, !strings.contains(r.stdout, "foreignKey"), r.stdout)
	}
	// Parallel multi-file check still runs the FK pass per file.
	good := write_tmp_file(t, dir, "emp_ok.csv", transmute([]u8)string("id,manager_id\n1,\n2,1\n")); defer delete(good)
	bad := write_tmp_file(t, dir, "emp_bad.csv", transmute([]u8)string("id,manager_id\n1,\n3,99\n")); defer delete(bad)
	{
		r := invoke({"check", "--threads", "4", "--schema", ddl_p, "--table", "employees", "--infer", good, bad}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "foreign key constraint failed"), r.stderr)
	}
	{
		r := invoke({"check", "--threads", "4", "--schema", ddl_p, "--table", "employees", "--infer", good, good}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "parallel valid FK failed: %s", r.stderr)
	}
	// Baseline suppression covers FK findings; a changed tuple is new.
	bl := join_path(t, dir, "bl.json"); defer delete(bl)
	{
		ru := invoke({"check", "--schema", ddl_p, "--table", "employees", "--infer", "--update-baseline", bl, bad}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)
		rb := invoke({"check", "--schema", ddl_p, "--table", "employees", "--infer", "--baseline", bl, bad}); defer run_out_destroy(&rb)
		testing.expectf(t, rb.code == 0, "baselined FK not suppressed: %s", rb.stderr)
		testing.expect(t, !strings.contains(rb.stderr, "foreign key constraint failed"), rb.stderr)
		bad2 := write_tmp_file(t, dir, "emp_bad2.csv", transmute([]u8)string("id,manager_id\n1,\n3,98\n")); defer delete(bad2)
		rn := invoke({"check", "--schema", ddl_p, "--table", "employees", "--infer", "--baseline", bl, bad2}); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 1)
	}
}

@(test)
cli_table_via_config_policy :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	ddl_p := write_tmp_file(t, dir, "multi.sql", transmute([]u8)string(DDL_MULTI)); defer delete(ddl_p)
	users_csv := write_tmp_file(t, dir, "users.csv", transmute([]u8)string("id,name,email\n1,ada,a@x\n")); defer delete(users_csv)

	// A matching rule supplies the schema; --table selects within it.
	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"*.csv\"]\nschema = \"multi.sql\"\n")); defer delete(cfg)
	{
		r := invoke({"check", "--config", cfg, "--table", "users", "--infer", users_csv}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "config-rule --table failed: %s", r.stderr)
	}
	// A file matching no rule gets no schema: --table is a usage error in
	// both check and fmt instead of being silently ignored.
	cfg2 := write_tmp_file(t, dir, "other.toml", transmute([]u8)string("version = 1\n[[rules]]\nfiles = [\"*.json\"]\nschema = \"multi.sql\"\n")); defer delete(cfg2)
	{
		r := invoke({"check", "--config", cfg2, "--table", "users", "--infer", users_csv}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--table"), r.stderr)
	}
	{
		r := invoke({"fmt", "--config", cfg2, "--table", "users", "--to", "json", users_csv}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--table"), r.stderr)
	}
}

@(test)
cli_ddl_stdin_parallel_csv_and_sniff_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Parallel `check --threads 4 --schema -` with SQL DDL (no `--table`) across multiple CSVs
	// must compile the array-of-rows variant per CSV file instead of failing against a row schema.
	ddl_text := "CREATE TABLE users (id INT NOT NULL PRIMARY KEY, name TEXT NOT NULL);\n"
	c1 := write_tmp_file(t, dir, "u1.csv", transmute([]u8)string("id,name\n1,ada\n2,bob\n")); defer delete(c1)
	c2 := write_tmp_file(t, dir, "u2.csv", transmute([]u8)string("id,name\n3,cat\n4,dan\n")); defer delete(c2)
	c_bad := write_tmp_file(t, dir, "u_bad.csv", transmute([]u8)string("id,name\n1,ada\n1,dup\n")); defer delete(c_bad)
	{
		r := invoke_pipe_stdin_async(t, {"check", "--threads", "4", "--schema", "-", "--infer", c1, c2}, transmute([]u8)ddl_text)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "parallel stdin DDL valid CSVs failed: %d %s", r.code, r.stderr)
	}
	{
		r := invoke_pipe_stdin_async(t, {"check", "--threads", "4", "--schema", "-", "--infer", c1, c_bad}, transmute([]u8)ddl_text)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "duplicate primary key"), r.stderr)
	}

	// JSON Schema on stdin containing escaped `\"CREATE TABLE foo\"` must NOT be sniffed as SQL DDL.
	j_f := write_tmp_file(t, dir, "ok.json", transmute([]u8)string(`{"a":1}`)); defer delete(j_f)
	js_schema := `{"type":"object","description":"Use \"CREATE TABLE foo\" here","required":["a"]}`
	{
		r := invoke_pipe_stdin_async(t, {"check", "--schema", "-", j_f}, transmute([]u8)js_schema)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "JSON schema with escaped CREATE TABLE failed: %d %s", r.code, r.stderr)
	}

	// YAML Schema on stdin mentioning `CREATE TABLE` in a `#` comment or unquoted mapping value
	// must NOT be sniffed as SQL DDL (with `--table`, must reject as non-DDL rather than parsing SQL).
	yaml_schema := "# CREATE TABLE fake (id INT)\ntype: object\ndescription: CREATE TABLE fake\nrequired:\n  - a\n"
	{
		r := invoke_pipe_stdin_async(t, {"check", "--schema", "-", "--table", "fake", j_f}, transmute([]u8)yaml_schema)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "applies only to SQL DDL schemas"), r.stderr)
	}
}
