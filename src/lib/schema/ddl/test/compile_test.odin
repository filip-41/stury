// Tests of what a compiled table admits: SQL types, the compile options, `CHECK` expressions under SQL's three-valued
// logic, tables as arrays of rows, and rows read by other formats.
package ddl_test

import "core:fmt"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
TYPES :: `
CREATE TABLE records (
	id UUID PRIMARY KEY,
	tiny TINYINT NOT NULL,
	utiny TINYINT UNSIGNED NOT NULL,
	small SMALLINT NOT NULL,
	whole INTEGER NOT NULL,
	big BIGINT NOT NULL,
	ratio DOUBLE PRECISION,
	price DECIMAL(6, 2) NOT NULL,
	active BOOLEAN NOT NULL DEFAULT TRUE,
	country CHAR(2) NOT NULL,
	nick VARCHAR(8),
	created_date DATE NOT NULL,
	alarm_time TIME,
	updated_at TIMESTAMPTZ NOT NULL,
	payload JSONB,
	raw BYTEA,
	role ENUM('admin', 'editor', 'viewer') NOT NULL,
	opt_role ENUM('a', 'b'),
	tags TEXT[]
);
`

// A row of `TYPES` with every required column, `field` set to `value` when it is not empty.
@(private = "file")
types_row :: proc(field := "", value := "") -> string {
	columns := [?][2]string{
		{"id", `"550e8400-e29b-41d4-a716-446655440000"`},
		{"tiny", "0"}, {"utiny", "0"}, {"small", "0"}, {"whole", "0"}, {"big", "0"}, {"price", "1.00"},
		{"active", ""}, {"country", `"US"`}, {"nick", ""}, {"created_date", `"2026-11-26"`},
		{"updated_at", `"2026-11-26T18:00:00Z"`}, {"role", `"admin"`}, {"extra", ""},
	}
	out := "{"
	for &kv in columns {
		if kv[0] == field { kv[1] = value }
		if kv[1] == "" { continue }
		out = fmt.tprintf(`%s%s"%s":%s`, out, "" if out == "{" else ",", kv[0], kv[1])
	}
	return fmt.tprintf("%s}", out)
}

@(test)
test_sql_types_options_and_formats :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, TYPES)
	defer destroy(c)

	expect_row(t, c, `{
		"id": "550e8400-e29b-41d4-a716-446655440000",
		"tiny": -128, "utiny": 255, "small": 32767, "whole": 100000, "big": 9007199254740991,
		"ratio": 3.14159, "price": 9999.99, "country": "US", "nick": "filip",
		"created_date": "2026-11-26", "alarm_time": "08:30:00Z", "updated_at": "2026-11-26T18:00:00Z",
		"payload": {"nested": [1, true, "x"]}, "raw": "aGVsbG8=", "role": "admin", "opt_role": null,
		"tags": ["sql", "ddl"]
	}`, true)
	expect_row(t, c, types_row(), true)
	expect_row(t, c, types_row("tiny", "128"), false)
	expect_row(t, c, types_row("utiny", "-1"), false)
	expect_row(t, c, types_row("small", "40000"), false)
	expect_row(t, c, types_row("price", "10000.00"), false)
	expect_row(t, c, types_row("price", "1.001"), false)
	// `CHAR(2)` and `VARCHAR(8)` hold at most two and eight characters: a shorter `CHAR` value is padded.
	expect_row(t, c, types_row("country", `"U"`), true)
	expect_row(t, c, types_row("country", `"USA"`), false)
	expect_row(t, c, types_row("nick", `"123456789"`), false)
	// UUID, DATE and TIMESTAMPTZ assert their formats.
	expect_row(t, c, types_row("id", `"not-a-uuid"`), false)
	expect_row(t, c, types_row("created_date", `"2026-99-99"`), false)
	expect_row(t, c, types_row("updated_at", `"not-a-timestamp"`), false)
	// Columns are closed by default.
	expect_row(t, c, types_row("extra", "1"), false)

	open := must_compile(t, TYPES, {assert_format = false})
	defer destroy(open)
	expect_row(t, open, types_row("id", `"not-a-uuid"`), true)
}

@(private = "file")
PRODUCTS :: `
CREATE TABLE products (
	sku VARCHAR(32) NOT NULL CHECK (LENGTH(sku) >= 3 AND LENGTH(sku) <= 16 AND sku <> '' AND sku LIKE 'PRD_%'),
	name TEXT NOT NULL CHECK (name != '' AND CHAR_LENGTH(name) >= 2),
	tier TEXT NOT NULL CHECK (tier IN ('free', 'pro', 'enterprise')),
	region CHAR(2) NOT NULL CHECK (region = 'EU'),
	rating INT NOT NULL CHECK (rating BETWEEN 1 AND 5),
	discount INT CHECK (discount > 0 AND 100 >= discount),
	band INT CHECK (band < 0 OR band > 10),
	code INT NOT NULL CHECK (NOT (code BETWEEN 10 AND 20) AND code <> 0),
	opt_tag TEXT CHECK (opt_tag IN ('alpha', 'beta')),
	kind TEXT NOT NULL,
	url TEXT,
	start_day INT NOT NULL,
	end_day INT NOT NULL,
	CHECK (kind = 'local' OR url IS NOT NULL),
	CHECK (end_day >= start_day),
	CHECK (end_day > start_day - 1)
);
`

@(private = "file")
PRODUCT :: `"sku":"PRD_100","name":"Widget","tier":"pro","region":"EU","rating":3,"code":1,"kind":"local","start_day":1,"end_day":2`

@(test)
test_check_expressions_under_three_valued_logic :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, PRODUCTS)
	defer destroy(c)
	// The arithmetic cross-column `CHECK (end_day > start_day - 1)` is counted, not compiled;
	// the simple binary comparison `CHECK (end_day >= start_day)` IS compiled and enforced.
	testing.expect_value(t, sql_ext(c).uncompiled_checks, 1)

	// A `CHECK` that is unknown on a null column passes.
	expect_row(t, c, `{"sku":"PRD_100","name":"Widget","tier":"pro","region":"EU","rating":5,"discount":null,"band":null,"code":25,"opt_tag":null,"kind":"local","start_day":1,"end_day":2}`, true)
	expect_row(t, c, `{"sku":"PRD_99","name":"Gadget","tier":"free","region":"EU","rating":1,"discount":50,"band":-5,"code":5,"opt_tag":"alpha","kind":"remote","url":"https://example.com","start_day":1,"end_day":5}`, true)
	expect_row(t, c, fmt.tprintf("{{%s}}", PRODUCT), true)

	fails := [?]string{
		`"sku":"ABC_100"`,
		`"name":""`,
		`"name":"A"`,
		`"tier":"vip"`,
		`"region":"US"`,
		`"rating":6`,
		`"discount":0`,
		`"discount":101`,
		`"band":5`,
		`"code":15`,
		`"code":0`,
		`"kind":"remote"`,
		`"kind":"remote","url":null`,
		`"start_day":10,"end_day":5`,
	}
	for f in fails {
		expect_row(t, c, fmt.tprintf("{{%s,%s}}", PRODUCT, f), false)
	}

	strict := compile_error(t, PRODUCTS, {strict_checks = true})
	testing.expect_value(t, strict.kind, ddl.Error_Kind.Bad_Check)
	testing.expect_value(t, strict.table, "products")
	ddl.error_destroy(&strict)
}

@(private = "file")
EMPLOYEES :: `
CREATE TABLE employees (
	id INT PRIMARY KEY,
	name VARCHAR(32) NOT NULL CHECK (name <> ''),
	age SMALLINT NOT NULL CHECK (age >= 18 AND age <= 120),
	active BOOLEAN NOT NULL
);
`

@(test)
test_rows_of_other_formats_and_tables_as_arrays :: proc(t: ^testing.T) {
	util.deadline(t)
	row := must_compile(t, EMPLOYEES)
	defer destroy(row)
	for f in ([?]^tape.Format{&mock.FMT, &mock.GROUP_FMT, &mock.BINARY_FMT, &mock.NAMES_FMT}) {
		expect_row(t, row, `{"id":1,"name":"Ada","age":36,"active":true}`, true, f)
		expect_row(t, row, `{"id":1,"name":"Ada","age":12,"active":true}`, false, f)
		expect_row(t, row, `{"id":2,"name":"","age":45,"active":false}`, false, f)
	}

	// A table read as an array of rows, whose primary key makes the rows unique.
	rows := must_compile(t, EMPLOYEES, {as_array = true})
	defer destroy(rows)
	expect_row(t, rows, `[{"id":1,"name":"Ada","age":36,"active":true},{"id":2,"name":"Bob","age":29,"active":false}]`, true)
	expect_row(t, rows, `[{"id":1,"name":"Ada","age":36,"active":true},{"id":1,"name":"Ada","age":36,"active":true}]`, false)

	doc, berr := mock.build_text(`[{"id":1,"name":"Ada","age":36,"active":true},{"id":2,"name":"Kid","age":15,"active":true}]`)
	testing.expect(t, berr == nil)
	defer tape.destroy(&doc)
	res := check.check_document(&doc, &rows.plan)
	defer check.result_destroy(&res)
	testing.expect(t, !res.valid)
	testing.expect_value(t, res.err.kind, rules.Error_Kind.Below_Minimum)
}

@(test)
test_check_regressions :: proc(t: ^testing.T) {
	util.deadline(t)

	// A partial `AND` under `NOT` keeps its unsupported conjunct instead of rejecting more.
	{
		c := must_compile(t, `
		CREATE TABLE t (
			a INT NOT NULL CHECK (NOT (a > 10 AND a + 1 < 20)),
			b INT NOT NULL,
			CHECK (NOT (a = 1 AND a < b))
		);`)
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).uncompiled_checks, 2)
		expect_row(t, c, `{"a": 50, "b": 100}`, true)
		expect_row(t, c, `{"a": 1, "b": 0}`, true)
	}

	// Nullable columns: `FALSE OR UNKNOWN` is unknown and passes, `y IS NOT NULL AND y IN (1, 2)` keeps no null in
	// the enum.
	{
		c := must_compile(t, `
		CREATE TABLE three_vl (
			a INT NOT NULL,
			b INT,
			x INT CHECK (x IS NOT NULL OR x > 0),
			y INT CHECK (y IS NOT NULL AND y IN (1, 2)),
			CHECK (a = 1 OR b > 0)
		);`)
		defer destroy(c)
		expect_row(t, c, `{"a": 2, "b": null, "x": null, "y": 1}`, true)
		expect_row(t, c, `{"a": 2, "x": -5, "y": 2}`, true)
		expect_row(t, c, `{"a": 1, "b": -5, "y": 1}`, true)
		expect_row(t, c, `{"a": 2, "b": 5, "y": 1}`, true)
		expect_row(t, c, `{"a": 2, "b": -5, "y": 1}`, false)
		expect_row(t, c, `{"a": 1, "y": null}`, false)
		expect_row(t, c, `{"a": 1, "y": 3}`, false)
		row_obj := &c.description.objects[c.description.nodes[c.description.root].object]
		testing.expect_value(t, len(c.description.nodes[row_obj.members[3].node].enum_of), 2)
	}
	for cs in ([?]struct { sql, ok, bad: string }{
		{"CREATE TABLE t (a INT NOT NULL, b INT, CHECK (NOT (a = 1 AND b > 0)));", `{"a": 1, "b": -5}`, `{"a": 1, "b": 5}`},
		{"CREATE TABLE t (a INT NOT NULL, b INT, CHECK (NOT (a = 1 AND b NOT IN (1, 2))));", `{"a": 1, "b": 1}`, `{"a": 1, "b": 3}`},
		{"CREATE TABLE t (a INT NOT NULL, b TEXT, CHECK (NOT (a = 1 AND b <> 'admin')));", `{"a": 1, "b": "admin"}`, `{"a": 1, "b": "guest"}`},
	}) {
		c := must_compile(t, cs.sql)
		expect_row(t, c, `{"a": 1, "b": null}`, true)
		expect_row(t, c, cs.ok, true)
		expect_row(t, c, cs.bad, false)
		destroy(c)
	}
	// Type-mismatched CHECK predicates are left uncompiled (C1).
	{
		c := must_compile(t, "CREATE TABLE t (x INT CHECK (x = 'a'), y INT CHECK (y = TRUE), z INT CHECK (z LIKE 'a%'), w INT CHECK (LENGTH(w) > 1));")
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).uncompiled_checks, 4)
		expect_row(t, c, `{"x":1,"y":1,"z":1,"w":1}`, true)
	}
	{
		c := must_compile(t, "CREATE TABLE t (a INT, CHECK (NOT (a IN (1, NULL))));")
		defer destroy(c)
		expect_row(t, c, `{"a": 1}`, false)
		expect_row(t, c, `{"a": 2}`, true)
	}

	// `LIKE` matches newlines and escapes regex metacharacters, and `E'...'` decodes its escapes.
	{
		c := must_compile(t, `
		CREATE TABLE text_rules (
			bio TEXT NOT NULL CHECK (bio LIKE 'a.b%c_d'),
			quote TEXT NOT NULL CHECK (quote = E'it\'s\nline\\2\tend')
		);`)
		defer destroy(c)
		expect_row(t, c, `{"bio": "a.b\nmulti\nline\nc\nd", "quote": "it's\nline\\2\tend"}`, true)
		expect_row(t, c, `{"bio": "aXb\nc\nd", "quote": "it's\nline\\2\tend"}`, false)
		expect_row(t, c, `{"bio": "a.bcXd", "quote": "wrong"}`, false)
	}

	// An unsigned `BIGINT` default past `i64` is kept, and a check qualified by another table is not applied.
	{
		c := must_compile(t, `
		CREATE TABLE edge_t (
			big BIGINT UNSIGNED NOT NULL DEFAULT 18446744073709551615,
			val INT NOT NULL CHECK (edge_t.val >= 0),
			CHECK (other.val >= 100)
		);`)
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).uncompiled_checks, 1)
		row_obj := &c.description.objects[c.description.nodes[c.description.root].object]
		testing.expect(t, c.description.nodes[row_obj.members[0].node].default_of != nil)
		expect_row(t, c, `{"val": 5}`, true)
		expect_row(t, c, `{"val": -1}`, false)
	}

	// MySQL strings preceded by an identifier ending in `E` (`LIKE'a\%'`, `LIKE'a\01'`, `ELSE'a\0b'`) still use
	// MySQL backslash escapes rather than PG `E'...'`, and `N'a\'b'` respects MySQL backslash escapes.
	{
		c := must_compile(t, "CREATE TABLE `mysql_esc` (\n"+
			"  `a` TEXT NOT NULL CHECK (`a` LIKE'a\\%' ESCAPE '\\\\'),\n"+
			"  `b` TEXT NOT NULL CHECK (`b` LIKE'a\\01'),\n"+
			"  `c` TEXT NOT NULL CHECK (`c` = N'a\\'b')\n"+
			");")
		defer destroy(c)
		expect_row(t, c, "{\"a\": \"a%\", \"b\": \"a\\u00001\", \"c\": \"a'b\"}", true)
		// If `LIKE'a\%'` were misread as PG `E'a\%'`, `"a%"` would treat `%` as wildcard and wrongly admit `"ax"`.
		expect_row(t, c, "{\"a\": \"ax\", \"b\": \"a\\u00001\", \"c\": \"a'b\"}", false)
		// If `LIKE'a\01'` were misread as PG octal `E'a\01'`, `\01` would decode to U+0001 instead of NUL + `'1'`.
		expect_row(t, c, "{\"a\": \"a%\", \"b\": \"a\\u0001\", \"c\": \"a'b\"}", false)
		expect_row(t, c, "{\"a\": \"a%\", \"b\": \"a\\u00001\", \"c\": \"wrong\"}", false)
	}
}

@(test)
test_is_bool_and_not_null_three_valued_logic :: proc(t: ^testing.T) {
	util.deadline(t)

	// `IS TRUE` / `IS FALSE` reject NULL and omitted columns; `IS NOT TRUE` / `IS NOT FALSE` accept NULL.
	{
		c := must_compile(t, `CREATE TABLE flags (
			a BOOLEAN CHECK (a IS TRUE),
			b BOOLEAN CHECK (b IS FALSE),
			c BOOLEAN CHECK (c IS NOT TRUE),
			d BOOLEAN CHECK (d IS NOT FALSE)
		);`)
		defer destroy(c)
		expect_row(t, c, `{"a": true, "b": false}`, true)
		expect_row(t, c, `{"a": true, "b": false, "c": null, "d": null}`, true)
		expect_row(t, c, `{"a": true, "b": false, "c": false, "d": true}`, true)
		expect_row(t, c, `{"a": null, "b": false}`, false)
		expect_row(t, c, `{"b": false}`, false)
		expect_row(t, c, `{"a": true, "b": null}`, false)
		expect_row(t, c, `{"a": true}`, false)
		expect_row(t, c, `{"a": true, "b": false, "c": true}`, false)
		expect_row(t, c, `{"a": true, "b": false, "d": false}`, false)
	}

	// Compound `NOT (a = 1 AND b IS NOT TRUE)`: when b is NULL, `b IS NOT TRUE` is TRUE, so NOT(...) must reject.
	{
		c := must_compile(t, "CREATE TABLE t (a INT NOT NULL, b BOOLEAN, CHECK (NOT (a = 1 AND b IS NOT TRUE)));")
		defer destroy(c)
		expect_row(t, c, `{"a": 1, "b": true}`, true)
		expect_row(t, c, `{"a": 2, "b": null}`, true)
		expect_row(t, c, `{"a": 1, "b": false}`, false)
		expect_row(t, c, `{"a": 1, "b": null}`, false)
	}

	// `NOT NULL` intersected with `CHECK (x IS NULL)` is unsatisfiable (must not admit null).
	{
		c := must_compile(t, "CREATE TABLE t (x INT NOT NULL CHECK (x IS NULL));")
		defer destroy(c)
		expect_row(t, c, `{"x": null}`, false)
		expect_row(t, c, `{"x": 1}`, false)
	}

	// `CHECK (NOT (x IS NULL))` rejects both null and omitted `x`.
	{
		c := must_compile(t, "CREATE TABLE t (x INT CHECK (NOT (x IS NULL)));")
		defer destroy(c)
		expect_row(t, c, `{"x": 1}`, true)
		expect_row(t, c, `{"x": null}`, false)
		expect_row(t, c, `{}`, false)
	}

	// Under `NOT (...)`, an omitted column with DEFAULT NULL passes; non-null literal default requires presence (C7).
	{
		c := must_compile(t, "CREATE TABLE t (a INT NOT NULL, b INT DEFAULT NULL, CHECK (NOT (a = 1 AND b > 0)));")
		defer destroy(c)
		expect_row(t, c, `{"a": 1}`, true)
		expect_row(t, c, `{"a": 1, "b": null}`, true)
		expect_row(t, c, `{"a": 1, "b": -5}`, true)
		expect_row(t, c, `{"a": 1, "b": 5}`, false)
		c2 := must_compile(t, "CREATE TABLE t (a INT NOT NULL, b INT DEFAULT 5, CHECK (NOT (a = 1 AND b IS NULL)));")
		defer destroy(c2)
		expect_row(t, c2, `{"a": 1}`, true)
		expect_row(t, c2, `{"a": 1, "b": null}`, false)
	}
	// Negated bool CHECKs on mixed-kind JSON only exclude the boolean literal (G155-F01), and IS NULL clears non-null default (C11b).
	{
		c := must_compile(t, "CREATE TABLE t (a JSON CHECK (a <> TRUE), b JSON CHECK (b IS NOT TRUE), x INT DEFAULT 5 CHECK (x IS NULL));")
		defer destroy(c)
		expect_row(t, c, `{"a": "hi", "b": 5}`, true)
		expect_row(t, c, `{"a": true}`, false)
		expect_row(t, c, `{"b": true}`, false)
		row_obj := &c.description.objects[c.description.nodes[c.description.root].object]
		testing.expect(t, c.description.nodes[row_obj.members[2].node].default_of == nil)
	}
}

@(test)
test_cross_column_checks_and_table_count :: proc(t: ^testing.T) {
	util.deadline(t)

	// Simple cross-column comparison: `CHECK (a < b)`.
	{
		c := must_compile(t, "CREATE TABLE t (a INT, b INT, CHECK (a < b));")
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).uncompiled_checks, 0)
		testing.expect_value(t, sql_ext(c).table_count, 1)

		expect_row(t, c, `{"a": 1, "b": 5}`, true)
		expect_row(t, c, `{"a": 5, "b": 1}`, false)
		expect_row(t, c, `{"a": 5, "b": 5}`, false)
		// SQL NULL / missing column semantics: UNKNOWN passes CHECK.
		expect_row(t, c, `{"a": 5, "b": null}`, true)
		expect_row(t, c, `{"a": null, "b": 1}`, true)
		expect_row(t, c, `{"a": 5}`, true)
		expect_row(t, c, `{}`, true)

		// Also enforced on built `tape.Document` (`check_document`).
		bad_doc, berr := mock.build_text(`{"a": 5, "b": 1}`)
		testing.expect(t, berr == nil)
		defer tape.destroy(&bad_doc)
		res := check.check_document(&bad_doc, &c.plan)
		defer check.result_destroy(&res)
		testing.expect(t, !res.valid)
		testing.expect_value(t, res.err.keyword, "check")

		// G303-F02 / R1-C1: `check_value([]rules.Value{Node_Ref})` with SQL CHECK.
		ca := must_compile(t, "CREATE TABLE t (a INT, b INT, CHECK (a < b));", {as_array = true})
		defer destroy(ca)
		rv_doc := check.check_value(rules.Value([]rules.Value{rules.Node_Ref{doc = &bad_doc, node = tape.ROOT}}), &ca.plan)
		defer check.result_destroy(&rv_doc)
		testing.expect(t, !rv_doc.valid && rv_doc.err.keyword == "check")

		// R1-C3: `.First` duplicate container value must not overwrite earlier scalar column.
		cj := must_compile(t, "CREATE TABLE t (a JSON, b JSON, CHECK (a < b));")
		defer destroy(cj)
		r_c3 := mock.check_text(`{"a": 5, "b": 1, "a": {}}`, &cj.plan, opts = {dups = .First})
		defer check.result_destroy(&r_c3)
		testing.expect(t, !r_c3.valid && r_c3.err.keyword == "check")

		// R1-C8: `.Group` duplicate SQL column collapses to `.Other` (UNKNOWN -> pass).
		r_c8 := check.check_value(rules.Value([]rules.Member_Value{{key = "a", value = i64(5)}, {key = "a", value = i64(1)}, {key = "b", value = i64(2)}}), &cj.plan, {dups = .Group})
		defer check.result_destroy(&r_c8)
		testing.expect(t, r_c8.valid)

		// R1-C7: held array row SQL CHECK emits `/items/check`.
		r_c7 := mock.check_text(`[{"a": 5, "b": 1}]`, &ca.plan)
		defer check.result_destroy(&r_c7)
		testing.expectf(t, !r_c7.valid && r_c7.err.keyword_location == "/0/items/check" || r_c7.err.keyword_location == "/items/check", "R1-C7 got %q", r_c7.err.keyword_location)
	}

	// `AND` combinations of cross-column comparisons on numbers and ISO dates, plus `as_array = true`.
	{
		sql := `CREATE TABLE ranges (
			a INT,
			b INT,
			start_date DATE,
			end_date DATE,
			tag_a TEXT,
			tag_b TEXT,
			CHECK (a < b AND start_date <= end_date AND tag_a <> tag_b)
		);`
		c := must_compile(t, sql)
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).uncompiled_checks, 0)
		expect_row(t, c, `{"a": 1, "b": 2, "start_date": "2024-01-01", "end_date": "2024-01-01", "tag_a": "x", "tag_b": "y"}`, true)
		expect_row(t, c, `{"a": 1, "b": 2, "start_date": "2024-06-01", "end_date": "2024-01-01", "tag_a": "x", "tag_b": "y"}`, false)
		expect_row(t, c, `{"a": 1, "b": 2, "start_date": "2024-01-01", "end_date": "2024-06-01", "tag_a": "x", "tag_b": "x"}`, false)

		arr := must_compile(t, sql, {as_array = true})
		defer destroy(arr)
		expect_row(t, arr, `[{"a": 1, "b": 2}, {"a": 3, "b": 4}]`, true)
		expect_row(t, arr, `[{"a": 1, "b": 2}, {"a": 5, "b": 4}]`, false)
	}

	// Unsupported complex CHECKs still count in `uncompiled_checks`, and multi-table DDL reports `table_count == 2`.
	{
		sql := `
		CREATE TABLE first_t (a INT, b INT, CHECK (a < b), CHECK (a + b > 0));
		CREATE TABLE second_t (id INT PRIMARY KEY);
		`
		c := must_compile(t, sql)
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).table_count, 2)
		testing.expect_value(t, sql_ext(c).uncompiled_checks, 1)
		expect_row(t, c, `{"a": 5, "b": 1}`, false)
		expect_row(t, c, `{"a": 1, "b": 5}`, true)

		strict := compile_error(t, sql, {strict_checks = true})
		testing.expect_value(t, strict.kind, ddl.Error_Kind.Bad_Check)
		ddl.error_destroy(&strict)
	}

	// Negated cross-column comparison: `CHECK (NOT (a >= b))` lowers to `a < b`.
	{
		c := must_compile(t, "CREATE TABLE t (a INT, b INT, CHECK (NOT (a >= b)));")
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).uncompiled_checks, 0)
		expect_row(t, c, `{"a": 1, "b": 5}`, true)
		expect_row(t, c, `{"a": 5, "b": 1}`, false)
		expect_row(t, c, `{"a": 5, "b": 5}`, false)
	}
}
