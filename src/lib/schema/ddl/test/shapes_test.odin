// Tests over one column or table each: the bounds of every integer and numeric type, length and pattern checks, the
// rows a table read as an array keeps unique, descriptions without a plan, and a widened table admitting every row of
// the table it widens.
package ddl_test

import "core:fmt"
import "core:testing"
import "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
Case :: struct {
	sql:  string,
	rows: []Row,
}

@(private = "file")
Row :: struct {
	text: string,
	want: bool,
}

@(private = "file")
expect_cases :: proc(t: ^testing.T, cases: []Case, loc := #caller_location) {
	for cs in cases {
		c := must_compile(t, cs.sql, loc = loc)
		for r in cs.rows {
			expect_row(t, c, r.text, r.want, loc = loc)
		}
		destroy(c)
	}
}

@(test)
test_integer_and_numeric_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	ints := [?]struct { ty, lo, hi: string }{
		{"TINYINT", "-128", "127"},
		{"TINYINT UNSIGNED", "0", "255"},
		{"SMALLINT", "-32768", "32767"},
		{"SMALLINT UNSIGNED", "0", "65535"},
		{"MEDIUMINT", "-8388608", "8388607"},
		{"INT", "-2147483648", "2147483647"},
		{"INT UNSIGNED", "0", "4294967295"},
		{"BIGINT", "-9223372036854775808", "9223372036854775807"},
		{"BIGINT UNSIGNED", "0", "18446744073709551615"},
		{"SERIAL", "-2147483648", "2147483647"},
	}
	for b in ints {
		c := must_compile(t, fmt.tprintf("CREATE TABLE t (v %s NOT NULL);", b.ty))
		expect_row(t, c, fmt.tprintf(`{{"v": %s}}`, b.lo), true)
		expect_row(t, c, fmt.tprintf(`{{"v": %s}}`, b.hi), true)
		expect_row(t, c, fmt.tprintf(`{{"v": %s1}}`, b.hi), false)
		expect_row(t, c, fmt.tprintf(`{{"v": %s}}`, "-1" if b.lo == "0" else fmt.tprintf("%s1", b.lo)), false)
		expect_row(t, c, `{"v": 1.5}`, false)
		destroy(c)
	}
	expect_cases(t, {
		{"CREATE TABLE t (v NUMERIC(5) NOT NULL);", {{`{"v": 99999}`, true}, {`{"v": -99999}`, true}, {`{"v": 100000}`, false}, {`{"v": 1.5}`, false}}},
		{"CREATE TABLE t (v NUMERIC(3, 3) NOT NULL);", {{`{"v": 0.999}`, true}, {`{"v": -0.001}`, true}, {`{"v": 1}`, false}, {`{"v": 0.0005}`, false}}},
		{"CREATE TABLE t (v NUMERIC(40, 2) NOT NULL);", {{`{"v": 1e50}`, true}, {`{"v": 0.001}`, true}}},
		{"CREATE TABLE t (v DECIMAL(4, 1) UNSIGNED NOT NULL);", {{`{"v": 999.9}`, true}, {`{"v": -0.1}`, false}}},
		{"CREATE TABLE t (v REAL UNSIGNED NOT NULL, w FLOAT);", {{`{"v": 0.5, "w": -2}`, true}, {`{"v": -0.5}`, false}}},
	})
}

@(test)
test_length_and_pattern_checks :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_cases(t, {
		{"CREATE TABLE t (v TEXT NOT NULL CHECK (LENGTH(v) < 3));", {{`{"v": "ab"}`, true}, {`{"v": "abc"}`, false}}},
		{"CREATE TABLE t (v TEXT NOT NULL CHECK (LENGTH(v) = 2));", {{`{"v": "ab"}`, true}, {`{"v": "a"}`, false}, {`{"v": "abc"}`, false}}},
		{"CREATE TABLE t (v TEXT NOT NULL CHECK (CHAR_LENGTH(v) <> 2));", {{`{"v": "a"}`, true}, {`{"v": "ab"}`, false}}},
		{"CREATE TABLE t (v TEXT CHECK (LENGTH(v) BETWEEN 2 AND 3));", {{`{"v": null}`, true}, {`{"v": "ab"}`, true}, {`{"v": "abcd"}`, false}}},
		{"CREATE TABLE t (v TEXT NOT NULL CHECK (3 > LENGTH(v)));", {{`{"v": "ab"}`, true}, {`{"v": "abc"}`, false}}},
		{"CREATE TABLE t (v TEXT NOT NULL, CHECK (v NOT LIKE 'a%'));", {{`{"v": "ba"}`, true}, {`{"v": "ab"}`, false}}},
		{"CREATE TABLE t (v TEXT NOT NULL CHECK (v LIKE 'a!%(b' ESCAPE '!'));", {{`{"v": "a%(b"}`, true}, {`{"v": "ax(b"}`, false}}},
		{"CREATE TABLE t (v TEXT NOT NULL CHECK (v LIKE 'a\\%b\\_'));", {{`{"v": "a%b_"}`, true}, {`{"v": "axby"}`, false}}},
		{"CREATE TABLE t (v TEXT NOT NULL CHECK (v LIKE 'a\\%' ESCAPE ''));", {{`{"v": "a\\x"}`, true}, {`{"v": "a%"}`, false}}},
		{"CREATE TABLE t (v TEXT CHECK (v = 'x'), w BOOLEAN CHECK (w = TRUE));", {{`{"v": null, "w": null}`, true}, {`{"v": "x", "w": true}`, true}, {`{"v": "y"}`, false}, {`{"w": false}`, false}}},
		{"CREATE TABLE t (v INT NOT NULL CHECK (v <> 3) CHECK (v BETWEEN -5 AND 5));", {{`{"v": 2}`, true}, {`{"v": 3}`, false}, {`{"v": 6}`, false}}},
	})
}

@(test)
test_unique_rows_of_a_table_array :: proc(t: ^testing.T) {
	util.deadline(t)
	two := `[{"a": 1, "b": 1}, {"a": 1, "b": 1}]`
	same_a_diff_b := `[{"a": 1, "b": 1}, {"a": 1, "b": 2}]`
	for cs in ([?]struct { sql: string, rejects_two, rejects_same_a: bool }{
		{"CREATE TABLE t (a INT, b INT);", false, false},
		{"CREATE TABLE t (a INT UNIQUE, b INT);", true, true},
		{"CREATE TABLE t (a INT NOT NULL UNIQUE, b INT);", true, true},
		{"CREATE TABLE t (a INT NOT NULL, b INT, UNIQUE (a, b));", true, false},
		{"CREATE TABLE t (a INT NOT NULL, b INT NOT NULL, UNIQUE (a, b));", true, false},
		{"CREATE TABLE t (a INT, b INT, PRIMARY KEY (a));", true, true},
		{"CREATE TABLE t (a INT DEFAULT 0, b INT, PRIMARY KEY (a));", true, true},
	}) {
		c := must_compile(t, cs.sql, {as_array = true})
		expect_row(t, c, `[{"a": 1, "b": 1}, {"a": 2, "b": 1}]`, true)
		expect_row(t, c, two, !cs.rejects_two)
		expect_row(t, c, same_a_diff_b, !cs.rejects_same_a)
		destroy(c)
	}

	// Regression: duplicate primary key with distinct non-key columns MUST fail with `.Not_Unique` / `"primaryKey"`.
	{
		c := must_compile(t, "CREATE TABLE users (id INT PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE);", {as_array = true})
		defer destroy(c)
		expect_row(t, c, `[{"id": 1, "name": "Ada", "email": "a@x"}, {"id": 2, "name": "Bob", "email": "b@x"}]`, true)
		// Duplicate PK with distinct non-key columns:
		res_pk := mock.check_text(`[{"id": 1, "name": "Ada", "email": "a@x"}, {"id": 1, "name": "Bob", "email": "b@x"}]`, &c.plan)
		defer check.result_destroy(&res_pk)
		testing.expect(t, !res_pk.valid)
		testing.expect_value(t, res_pk.err.kind, rules.Error_Kind.Not_Unique)
		testing.expect_value(t, res_pk.err.keyword, "primaryKey")
		// Duplicate UNIQUE email with distinct PK and name:
		res_uq := mock.check_text(`[{"id": 1, "name": "Ada", "email": "same@x"}, {"id": 2, "name": "Bob", "email": "same@x"}]`, &c.plan)
		defer check.result_destroy(&res_uq)
		testing.expect(t, !res_uq.valid)
		testing.expect_value(t, res_uq.err.kind, rules.Error_Kind.Not_Unique)
		testing.expect_value(t, res_uq.err.keyword, "uniqueKeys")
		// SQL NULLs in nullable UNIQUE column remain distinct:
		expect_row(t, c, `[{"id": 1, "name": "Ada", "email": null}, {"id": 2, "name": "Bob", "email": null}]`, true)
		expect_row(t, c, `[{"id": 1, "name": "Ada"}, {"id": 2, "name": "Bob"}]`, true)
	}

	// Composite key: duplicate (tenant_id, order_no) with distinct total fails; NULL in nullable key column passes.
	{
		c := must_compile(t, "CREATE TABLE orders (tenant_id INT NOT NULL, order_no INT NOT NULL, total INT, PRIMARY KEY (tenant_id, order_no));", {as_array = true})
		defer destroy(c)
		expect_row(t, c, `[{"tenant_id": 1, "order_no": 10, "total": 5}, {"tenant_id": 1, "order_no": 11, "total": 5}]`, true)
		expect_row(t, c, `[{"tenant_id": 1, "order_no": 10, "total": 5}, {"tenant_id": 1, "order_no": 10, "total": 99}]`, false)
	}
	{
		c := must_compile(t, "CREATE TABLE pairs (a INT NOT NULL, b INT, UNIQUE (a, b));", {as_array = true})
		defer destroy(c)
		expect_row(t, c, `[{"a": 1, "b": null}, {"a": 1, "b": null}]`, true)
	}
	{
		c := must_compile(t, "CREATE TABLE defaulted (a INT DEFAULT 0, b INT, PRIMARY KEY (a));", {as_array = true})
		defer destroy(c)
		expect_row(t, c, `[{"b": 1}, {"b": 1}]`, true)
	}
}

@(test)
test_layered_ir_scalar_bytes_and_ext :: proc(t: ^testing.T) {
	util.deadline(t)
	sql := `
	CREATE TABLE analytics.metrics (
		t8 TINYINT NOT NULL,
		u8 TINYINT UNSIGNED NOT NULL,
		i16 SMALLINT NOT NULL,
		u32 INT UNSIGNED NOT NULL,
		i64 BIGINT NOT NULL,
		f32 REAL NOT NULL,
		f64 DOUBLE PRECISION NOT NULL,
		amt NUMERIC(12, 2) NOT NULL,
		d DATE NOT NULL,
		tm TIME NOT NULL,
		tmz TIMETZ NOT NULL,
		ts TIMESTAMP NOT NULL,
		tsz TIMESTAMPTZ NOT NULL,
		raw BYTEA NOT NULL
	);`
	d, err := ddl.compile_description(transmute([]u8)sql)
	testing.expect_value(t, err.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&d)

	// Dialect_Ext preserves schema + table name cleanly.
	ext, has_ext := d.ext.(rules.Sql_Table_Ext)
	testing.expect(t, has_ext)
	testing.expect_value(t, ext.schema_name, "analytics")
	testing.expect_value(t, ext.table_name, "metrics")

	members := d.objects[d.nodes[d.root].object].members
	testing.expect_value(t, len(members), 14)
	want_scalars := [14]rules.Scalar_Type{
		{kind = .Int8},
		{kind = .UInt8},
		{kind = .Int16},
		{kind = .UInt32},
		{kind = .Int64},
		{kind = .F32},
		{kind = .F64},
		{kind = .Decimal, precision = 12, scale = 2},
		{kind = .Date},
		{kind = .Time, with_tz = false},
		{kind = .Time, with_tz = true},
		{kind = .Timestamp, with_tz = false},
		{kind = .Timestamp, with_tz = true},
		{},
	}
	for w, i in want_scalars {
		testing.expect_value(t, d.nodes[members[i].node].scalar, w)
	}
	raw_node := d.nodes[members[13].node]
	testing.expect_value(t, raw_node.kinds, rules.Kinds{.Bytes, .String})

	// BYTEA validates both base64 text AND native binary rules.Bytes directly via check.check_value.
	bd, berr := ddl.compile_description(transmute([]u8)string("CREATE TABLE blobs (raw BYTEA NOT NULL);"))
	testing.expect_value(t, berr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&bd)
	plan, perr := check.compile(&bd)
	testing.expect_value(t, perr.kind, rules.Error_Kind.None)
	defer check.plan_destroy(&plan)

	bin_row := []rules.Member_Value{{key = "raw", value = rules.Bytes(transmute([]u8)string("hello"))}}
	r_bin := check.check_value(bin_row, &plan)
	defer check.result_destroy(&r_bin)
	testing.expect(t, r_bin.valid)

	str_row := []rules.Member_Value{{key = "raw", value = "aGVsbG8="}}
	r_str := check.check_value(str_row, &plan)
	defer check.result_destroy(&r_str)
	testing.expect(t, r_str.valid)

	bad_row := []rules.Member_Value{{key = "raw", value = i64(42)}}
	r_bad := check.check_value(bad_row, &plan)
	defer check.result_destroy(&r_bad)
	testing.expect(t, !r_bad.valid)
}

@(test)
test_descriptions_and_table_names :: proc(t: ^testing.T) {
	util.deadline(t)
	sql := "CREATE TABLE a.t (id UUID NOT NULL, n VARCHAR(4)); CREATE TABLE b.t (id INT NOT NULL);"
	d, err := ddl.compile_description(transmute([]u8)sql, {table_name = "b.t"})
	testing.expect_value(t, err.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&d)
	root := d.nodes[d.root]
	testing.expect_value(t, root.title, "t")
	testing.expect_value(t, d.names[d.root], "t")
	members := d.objects[root.object].members
	testing.expect_value(t, len(members), 1)
	testing.expect_value(t, d.nodes[members[0].node].kinds, rules.Kinds{.Integer})

	first, ferr := ddl.compile_description(transmute([]u8)sql, {table_name = "t"})
	testing.expect_value(t, ferr.kind, ddl.Error_Kind.None)
	defer rules.description_destroy(&first)
	fm := first.objects[first.nodes[first.root].object].members
	testing.expect_value(t, len(fm), 2)
	testing.expect_value(t, first.nodes[fm[0].node].rules.format, "uuid")
	testing.expect_value(t, first.nodes[fm[1].node].rules.max_length, u64(4))

	wrong := compile_error(t, sql, {table_name = "c.t"})
	testing.expect_value(t, wrong.kind, ddl.Error_Kind.No_Table)
	ddl.error_destroy(&wrong)
}

// A table widened by a migration admits every row of the table it widens, and a narrowing one refuses a row the
// original admits.
@(test)
test_widened_table_admits_the_rows_it_widens :: proc(t: ^testing.T) {
	util.deadline(t)
	v1 := must_compile(t, `CREATE TABLE accounts (
		id UUID PRIMARY KEY, username VARCHAR(50) NOT NULL CHECK (LENGTH(username) >= 3), tier SMALLINT NOT NULL CHECK (tier >= 0),
		balance NUMERIC(10, 2) NOT NULL, status ENUM('open', 'closed') NOT NULL DEFAULT 'open');`)
	defer destroy(v1)
	wide := must_compile(t, `CREATE TABLE accounts (
		id UUID PRIMARY KEY, username VARCHAR(100) NOT NULL CHECK (LENGTH(username) >= 3), tier INT NOT NULL CHECK (tier >= 0),
		balance NUMERIC(12, 4) NOT NULL, status ENUM('open', 'closed', 'frozen') NOT NULL DEFAULT 'open', bio TEXT);`)
	defer destroy(wide)
	narrow := must_compile(t, `CREATE TABLE accounts (
		id UUID PRIMARY KEY, username VARCHAR(20) NOT NULL CHECK (LENGTH(username) >= 3), tier SMALLINT NOT NULL CHECK (tier >= 10),
		balance NUMERIC(10, 2) NOT NULL, status ENUM('open', 'closed') NOT NULL DEFAULT 'open', org_id INT NOT NULL);`)
	defer destroy(narrow)
	name := "user_with_a_rather_long_name"
	statuses := [?]string{"", `, "status": "open"`, `, "status": "closed"`}
	for i in 0 ..< 64 {
		row := fmt.tprintf(`{{"id": "550e8400-e29b-41d4-a716-4466554400%02d", "username": "%s", "tier": %d, "balance": %d.%02d%s}}`,
			i, name[:3 + i % 24], i * 511 % 32768, i * 7919 % 100000000, i % 100,
			statuses[i % 3])
		expect_row(t, v1, row, true)
		expect_row(t, wide, row, true)
	}
	expect_row(t, wide, `{"id": "550e8400-e29b-41d4-a716-446655440000", "username": "abc", "tier": 1, "balance": 1, "status": "frozen"}`, true)
	expect_row(t, v1, `{"id": "550e8400-e29b-41d4-a716-446655440000", "username": "abc", "tier": 1, "balance": 1, "status": "frozen"}`, false)
	expect_row(t, narrow, `{"id": "550e8400-e29b-41d4-a716-446655440000", "username": "abc", "tier": 1, "balance": 1}`, false)
}
