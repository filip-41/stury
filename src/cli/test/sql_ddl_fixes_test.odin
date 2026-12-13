package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_sql_and_ddl_bugfix_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Unbound SQL `$param` fails with a named error instead of silently returning NULL.
	{
		r := invoke({"-n", "--sql", `SELECT $x AS x`}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "unbound SQL parameter '$x'"), r.stderr)

		r_lim := invoke({"-n", "--sql", `SELECT 1 LIMIT $lim`}); defer run_out_destroy(&r_lim)
		testing.expect_value(t, r_lim.code, 5)
		testing.expect(t, strings.contains(r_lim.stderr, "unbound SQL parameter '$lim'"), r_lim.stderr)

		r_ok := invoke({"-n", "-c", "--argjson", "x", "42", "--sql", `SELECT $x AS x`}); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)
		testing.expect_value(t, strings.trim_space(r_ok.stdout), `{"x":42}`)
	}

	// 2. `--null-missing-columns` on framed NDJSON + unqualified column existing only in right joined table.
	{
		r1 := invoke_str({"--from", "ndjson", "--sql", "--null-missing-columns", "-c", `SELECT a`}, "{\"a\":1}\n{\"b\":2}\n")
		defer run_out_destroy(&r1)
		testing.expectf(t, r1.code == 0, "permissive ndjson failed: %s", r1.stderr)
		testing.expect_value(t, r1.stdout, "{\"a\":1}\n{\"a\":null}\n")

		r2 := invoke_str({"--from", "ndjson", "--sql", "--null-missing-columns", "-c", `SELECT a`}, "{\"a\":1}\n{\"A\":2}\n")
		defer run_out_destroy(&r2)
		testing.expectf(t, r2.code == 0, "permissive ndjson ci failed: %s", r2.stderr)
		testing.expect_value(t, r2.stdout, "{\"a\":1}\n{\"a\":2}\n")

		l_csv := write_tmp_file(t, dir, "l.csv", transmute([]u8)string("id,x\n1,10\n")); defer delete(l_csv)
		rw_csv := write_tmp_file(t, dir, "rw.csv", transmute([]u8)string("id,w\n1,99\n")); defer delete(rw_csv)
		q_join := fmt.aprintf("SELECT w FROM '%s' l JOIN '%s' r ON l.id = r.id", l_csv, rw_csv); defer delete(q_join)
		rj := invoke({"-n", "--sql", "-c", q_join}); defer run_out_destroy(&rj)
		testing.expectf(t, rj.code == 0, "unqualified right-join col failed: %s", rj.stderr)
		testing.expect_value(t, strings.trim_space(rj.stdout), `{"w":"99"}`)
	}

	// 3. Ambiguous unqualified columns in joins fail cleanly (exact, case-insensitive, nested, 3-way) while USING merges cleanly.
	{
		l_json := write_tmp_file(t, dir, "l.json", transmute([]u8)string(`[{"id":1,"v":"a"}]`)); defer delete(l_json)
		r_json := write_tmp_file(t, dir, "r.json", transmute([]u8)string(`[{"id":1,"v":"b"}]`)); defer delete(r_json)
		rc_json := write_tmp_file(t, dir, "rc.json", transmute([]u8)string(`[{"id":1,"V":"b"}]`)); defer delete(rc_json)
		m_json := write_tmp_file(t, dir, "m.json", transmute([]u8)string(`[{"id":1,"k":7}]`)); defer delete(m_json)

		q_amb := fmt.aprintf("SELECT v FROM '%s' l JOIN '%s' r ON l.id = r.id", l_json, r_json); defer delete(q_amb)
		ra := invoke({"-n", "--sql", q_amb}); defer run_out_destroy(&ra)
		testing.expect_value(t, ra.code, 5)
		testing.expect(t, strings.contains(ra.stderr, "ambiguous column: v"), ra.stderr)

		q_ci := fmt.aprintf("SELECT v FROM '%s' l JOIN '%s' r ON l.id = r.id", l_json, rc_json); defer delete(q_ci)
		rci := invoke({"-n", "--sql", q_ci}); defer run_out_destroy(&rci)
		testing.expect_value(t, rci.code, 5)
		testing.expect(t, strings.contains(rci.stderr, "ambiguous column: v"), rci.stderr)

		q_3way := fmt.aprintf("SELECT v FROM '%s' l JOIN '%s' m ON l.id = m.id JOIN '%s' r ON l.id = r.id", l_json, m_json, r_json); defer delete(q_3way)
		r3 := invoke({"-n", "--sql", q_3way}); defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 5)
		testing.expect(t, strings.contains(r3.stderr, "ambiguous column: v"), r3.stderr)

		r_same := write_tmp_file(t, dir, "r_same.json", transmute([]u8)string(`[{"id":1,"v":"a"}]`)); defer delete(r_same)
		q_using := fmt.aprintf("SELECT v FROM '%s' l JOIN '%s' r USING (v)", l_json, r_same); defer delete(q_using)
		ru := invoke({"-n", "--sql", "-c", q_using}); defer run_out_destroy(&ru)
		testing.expectf(t, ru.code == 0, "USING(v) failed: %s", ru.stderr)
		testing.expect_value(t, strings.trim_space(ru.stdout), `{"v":"a"}`)
	}

	// 4. Static filter checking covers `FROM 'emp.csv'` and `--with` named tables.
	{
		emp_ddl := write_tmp_file(t, dir, "emp.ddl", transmute([]u8)string("CREATE TABLE emp (id INT, name TEXT);\n")); defer delete(emp_ddl)
		emp_csv := write_tmp_file(t, dir, "emp.csv", transmute([]u8)string("id,name\n1,ada\n")); defer delete(emp_csv)

		r_bad := invoke({"check", "--filter", "SELECT nmae FROM 'emp.csv'", "--sql", "--schema", emp_ddl}); defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
		testing.expect(t, strings.contains(r_bad.stderr, `did you mean "name"?`), r_bad.stderr)

		r_ok := invoke({"check", "--filter", "SELECT name FROM 'emp.csv'", "--sql", "--schema", emp_ddl}); defer run_out_destroy(&r_ok)
		testing.expectf(t, r_ok.code == 0, "valid file-table filter failed: %s", r_ok.stderr)

		with_emp := strings.concatenate({"emp_tbl=", emp_csv}); defer delete(with_emp)
		r_with_bad := invoke({"check", "--filter", "SELECT nmae FROM emp_tbl", "--with", with_emp, "--sql", "--schema", emp_ddl}); defer run_out_destroy(&r_with_bad)
		testing.expect_value(t, r_with_bad.code, 1)
		testing.expect(t, strings.contains(r_with_bad.stderr, `did you mean "name"?`), r_with_bad.stderr)
	}

	// 5. DDL cross-column CHECK enforced in `check` (with constraint message) and `schema sample`.
	{
		t_ddl := write_tmp_file(t, dir, "t.ddl", transmute([]u8)string("CREATE TABLE t (a INT, b INT, CHECK (a < b));\n")); defer delete(t_ddl)
		r_fail := invoke_str({"check", "--schema", t_ddl}, `{"a":5,"b":1}`); defer run_out_destroy(&r_fail)
		testing.expect_value(t, r_fail.code, 1)
		testing.expect(t, strings.contains(r_fail.stderr, "check constraint failed: a < b"), r_fail.stderr)

		r_pass := invoke_str({"check", "--schema", t_ddl}, `{"a":1,"b":5}`); defer run_out_destroy(&r_pass)
		testing.expectf(t, r_pass.code == 0, "valid DDL row failed: %s", r_pass.stderr)

		eq_ddl := write_tmp_file(t, dir, "t_eq.ddl", transmute([]u8)string("CREATE TABLE t (a INT NOT NULL, b INT NOT NULL, CHECK (a = b));\n")); defer delete(eq_ddl)
		r_eq := invoke({"schema", "sample", "--count", "5", "--seed", "1", eq_ddl}); defer run_out_destroy(&r_eq)
		testing.expectf(t, r_eq.code == 0, "schema sample a = b failed: %s", r_eq.stderr)
		r_eq_chk := invoke_str({"check", "--from", "ndjson", "--schema", eq_ddl}, r_eq.stdout); defer run_out_destroy(&r_eq_chk)
		testing.expectf(t, r_eq_chk.code == 0, "sampled rows violated CHECK (a = b): %s", r_eq_chk.stderr)

		lt_ddl := write_tmp_file(t, dir, "t_lt.ddl", transmute([]u8)string("CREATE TABLE t (a INT NOT NULL, b INT NOT NULL, CHECK (a < b));\n")); defer delete(lt_ddl)
		r_lt := invoke({"schema", "sample", "--count", "10", "--seed", "1", lt_ddl}); defer run_out_destroy(&r_lt)
		testing.expectf(t, r_lt.code == 0, "schema sample a < b failed: %s", r_lt.stderr)
		r_lt_chk := invoke_str({"check", "--from", "ndjson", "--schema", lt_ddl}, r_lt.stdout); defer run_out_destroy(&r_lt_chk)
		testing.expectf(t, r_lt_chk.code == 0, "sampled rows violated CHECK (a < b): %s", r_lt_chk.stderr)
	}
}
