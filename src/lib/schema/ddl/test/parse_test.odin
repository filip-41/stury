// Tests of what the DDL reader accepts and refuses: dialects, statements it skips, table selection, the table facts
// it keeps, and its errors with their places.
package ddl_test

import "core:strings"
import "core:testing"
import "stury:lib/schema/ddl"
import "stury:testkit/util"

@(private = "file")
DIALECTS :: `
-- A line comment, and statements other than tables, are skipped.
SET client_encoding = 'UTF8';
DROP TABLE IF EXISTS legacy_users;
CREATE TYPE account_status AS ENUM ('pending', 'active', 'suspended');

/* An outer block comment
   /* nested */
   still inside */
create temporary table if not exists public.users (
	"user_id" BIGSERIAL PRIMARY KEY,
	` + "`email`" + ` VARCHAR(120) NOT NULL UNIQUE,
	[Display Name] TEXT DEFAULT 'it''s anonymous',
	status account_status NOT NULL DEFAULT 'pending'::account_status,
	parent_id BIGINT REFERENCES public.users("user_id") ON DELETE SET NULL NOT NULL,
	CONSTRAINT uq_email_status UNIQUE ("email", status),
	KEY idx_status (status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE UNIQUE INDEX idx_users_email ON public.users ("email");
COMMENT ON TABLE public.users IS 'Primary user accounts';

CREATE TABLE billing.orders (
	tenant_id INT NOT NULL,
	order_no INT NOT NULL,
	total NUMERIC(10, 2) NOT NULL DEFAULT 0.00,
	notes TEXT,
	PRIMARY KEY (tenant_id, order_no),
	FOREIGN KEY (tenant_id) REFERENCES public.users("user_id") ON DELETE CASCADE
) WITHOUT ROWID, STRICT;
`

@(test)
test_dialects_and_table_selection :: proc(t: ^testing.T) {
	util.deadline(t)

	users := must_compile(t, DIALECTS)
	defer destroy(users)
	uext := sql_ext(users)
	testing.expect_value(t, uext.schema_name, "public")
	testing.expect_value(t, uext.table_name, "users")
	testing.expect_value(t, len(uext.primary_key), 1)
	testing.expect_value(t, uext.primary_key[0], "user_id")
	testing.expect_value(t, len(uext.unique_columns), 2) // inline UNIQUE (email) + UNIQUE (email, status); the PK is separate
	testing.expect_value(t, len(uext.foreign_keys), 1)
	testing.expect_value(t, uext.foreign_keys[0].ref_table, "public.users")

	// `status` has a default and `Display Name` is nullable, so both may be absent. `NOT NULL` after `REFERENCES ...
	// ON DELETE SET NULL` still holds.
	expect_row(t, users, `{"user_id": 1, "email": "alice@example.com", "parent_id": 0}`, true)
	expect_row(t, users, `{"user_id": 1, "email": "a@b.c", "Display Name": null, "status": "active", "parent_id": 0}`, true)
	expect_row(t, users, `{"user_id": 1, "email": "alice@example.com"}`, false)
	expect_row(t, users, `{"user_id": 1, "email": "alice@example.com", "status": "deleted", "parent_id": 0}`, false)

	orders := must_compile(t, DIALECTS, {table_name = "ORDERS"})
	defer destroy(orders)
	oext := sql_ext(orders)
	testing.expect_value(t, oext.schema_name, "billing")
	testing.expect_value(t, oext.table_name, "orders")
	testing.expect_value(t, len(oext.primary_key), 2)
	testing.expect_value(t, oext.primary_key[0], "tenant_id")
	testing.expect_value(t, oext.primary_key[1], "order_no")
	testing.expect_value(t, len(oext.foreign_keys), 1)

	// Primary key columns are required and not null, and `total` has a default.
	expect_row(t, orders, `{"tenant_id": 1, "order_no": 42}`, true)
	expect_row(t, orders, `{"tenant_id": 1, "order_no": 42, "total": 19.99, "notes": null}`, true)
	expect_row(t, orders, `{"tenant_id": 1, "order_no": null}`, false)
	expect_row(t, orders, `{"tenant_id": 1, "order_no": 42, "total": 19.999}`, false)

	qualified := must_compile(t, DIALECTS, {table_name = "billing.orders"})
	defer destroy(qualified)
	testing.expect_value(t, sql_ext(qualified).table_name, "orders")

	missing := compile_error(t, DIALECTS, {table_name = "nonexistent"})
	defer ddl.error_destroy(&missing)
	testing.expect_value(t, missing.kind, ddl.Error_Kind.No_Table)
	testing.expect_value(t, missing.table, "nonexistent")
}

@(test)
test_errors_and_their_places :: proc(t: ^testing.T) {
	util.deadline(t)

	none := compile_error(t, "-- only comments\nCREATE INDEX i ON t(a);")
	testing.expect_value(t, none.kind, ddl.Error_Kind.No_Table)
	ddl.error_destroy(&none)

	dup := compile_error(t, "CREATE TABLE t (id INT, ID BIGINT);")
	testing.expect_value(t, dup.kind, ddl.Error_Kind.Duplicate_Column)
	testing.expect_value(t, dup.column, "ID")
	testing.expect_value(t, dup.table, "t")
	ddl.error_destroy(&dup)

	str := compile_error(t, "CREATE TABLE t (\n  a TEXT DEFAULT 'unterminated\n);")
	testing.expect_value(t, str.kind, ddl.Error_Kind.Syntax)
	testing.expect_value(t, str.line, u32(2))
	testing.expect_value(t, str.col, u32(18))
	testing.expect_value(t, str.table, "t")
	ddl.error_destroy(&str)

	// An error names the table it is in, and only that one.
	chk := compile_error(t, "CREATE TABLE t (a INT CHECK (a > ));")
	testing.expect_value(t, chk.table, "t")
	ddl.error_destroy(&chk)
	after := compile_error(t, "CREATE TABLE t (a INT);\nSELECT 'x")
	testing.expect_value(t, after.table, "")
	ddl.error_destroy(&after)

	cmt := compile_error(t, "/* never closed\nCREATE TABLE t (a INT);")
	testing.expect_value(t, cmt.kind, ddl.Error_Kind.Syntax)
	testing.expect_value(t, cmt.line, u32(1))
	ddl.error_destroy(&cmt)

	// A statement the reader skips still has to end its strings and comments.
	for sql in ([?]string{"INSERT INTO t VALUES ('x);\nCREATE TABLE t (a INT);", "SELECT 1 /* open;\nCREATE TABLE t (a INT);", "DO $x$ BEGIN; CREATE TABLE t (a INT);"}) {
		open := compile_error(t, sql)
		testing.expectf(t, open.kind == .Syntax && open.line == 1, "%q: %v at line %d", sql, open.kind, open.line)
		ddl.error_destroy(&open)
	}

	comma := compile_error(t, "CREATE TABLE t (a INT,);")
	testing.expect_value(t, comma.kind, ddl.Error_Kind.Syntax)
	ddl.error_destroy(&comma)

	// Nesting past depth limit (128) is refused without recursion.
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "CREATE TABLE deep (x INT CHECK (")
	for _ in 0 ..< 128 + 10 { strings.write_byte(&b, '(') }
	strings.write_string(&b, "x >= 0")
	for _ in 0 ..< 128 + 10 { strings.write_byte(&b, ')') }
	strings.write_string(&b, "));")
	depth := compile_error(t, strings.to_string(b))
	testing.expect_value(t, depth.kind, ddl.Error_Kind.Depth_Limit)
	ddl.error_destroy(&depth)

	// Chained `NOT` across `AND` must not reset the depth counter (C1 DoS bypass).
	strings.builder_reset(&b)
	strings.write_string(&b, "CREATE TABLE deep (a INT CHECK (")
	for _ in 0 ..< 127 { strings.write_string(&b, "NOT ") }
	strings.write_string(&b, "(a = 1 AND ")
	for _ in 0 ..< 126 { strings.write_string(&b, "NOT ") }
	strings.write_string(&b, "(a = 1))));")
	not_depth := compile_error(t, strings.to_string(b))
	testing.expect_value(t, not_depth.kind, ddl.Error_Kind.Depth_Limit)
	ddl.error_destroy(&not_depth)

	// `ESCAPE` reports the bad literal token and specifies single ASCII byte.
	esc := compile_error(t, "CREATE TABLE t (s TEXT CHECK (s LIKE 'a' ESCAPE 'ab'));")
	testing.expectf(t, esc.kind == .Syntax && esc.col == 50 && strings.contains(esc.message, "ASCII"), "%v col=%d %q", esc.kind, esc.col, esc.message)
	ddl.error_destroy(&esc)
}

@(test)
test_type_modifiers_and_parameters :: proc(t: ^testing.T) {
	util.deadline(t)

	// A repeated leading `UNSIGNED` is refused, one is kept.
	many := compile_error(t, "CREATE TABLE t (x UNSIGNED UNSIGNED INT);")
	testing.expect_value(t, many.kind, ddl.Error_Kind.Syntax)
	ddl.error_destroy(&many)

	one := must_compile(t, "CREATE TABLE t (x UNSIGNED INT NOT NULL);")
	defer destroy(one)
	expect_row(t, one, `{"x": 0}`, true)
	expect_row(t, one, `{"x": 4294967295}`, true)
	expect_row(t, one, `{"x": -1}`, false)

	// A scale past the precision leaves the number unbounded.
	huge := must_compile(t, "CREATE TABLE t (v DECIMAL(38, 18446744073709551516) NOT NULL);")
	defer destroy(huge)
	expect_row(t, huge, `{"v": 12.34}`, true)

	for sql in ([?]string{
		"CREATE TABLE t (v DECIMAL(10, -2));",
		"CREATE TABLE t (v DECIMAL(10, 99999999999999999999));",
		"CREATE TABLE t (v VARCHAR(10.5));",
		"CREATE TABLE t (v VARCHAR(99999999999999999999));",
		"CREATE TABLE t (v BIT(99999999999999999999));",
		"CREATE TABLE t (v \"foo\"[3);",
	}) {
		err := compile_error(t, sql)
		testing.expectf(t, err.kind == .Syntax, "%q: %v, want Syntax", sql, err.kind)
		ddl.error_destroy(&err)
	}

	// Dialect extensions (C4-C9), nested default literals (G156-F03), loose ALTER TABLE (G304-F02),
	// and uncompiled-not-syntax CHECKs (C3, C12, C13).
	ext_c := must_compile(t, `
	CREATE TABLE ref_t (id INT PRIMARY KEY);
	CREATE TABLE users (
		id INT PRIMARY KEY INITIALLY DEFERRED,
		b INT AS (id * 2) STORED,
		d1 INT DEFAULT ((1)),
		d2 INT DEFAULT ((-1)),
		iv1 INTERVAL DAY TO SECOND,
		iv2 INTERVAL YEAR(4) TO MONTH,
		vb VARCHAR(10) BINARY,
		en ENUM('x', 'y') CHARACTER SET utf8mb4,
		bi UNSIGNED BIG INT,
		vc VARYING CHARACTER(255),
		tz TIMESTAMP(6) WITH LOCAL TIME ZONE,
		u INT CHECK (u IN (arr[1], 2)) CHECK (CASE WHEN x.end = 1 THEN 1 END > 0) CHECK (u = ANY (ARRAY[1, 2] || ARRAY[3])),
		LIKE ref_t INCLUDING ALL,
		KEY USING BTREE (id),
		FOREIGN KEY (id) REFERENCES ref_t(id) COMMENT 'fk'
	);
	ALTER TABLE public.users ALTER COLUMN b SET NOT NULL;`, {table_name = "users"})
	defer destroy(ext_c)
	testing.expect_value(t, sql_ext(ext_c).uncompiled_checks, 3)
	expect_row(t, ext_c, `{"id": 1, "b": 2}`, true)
	expect_row(t, ext_c, `{"id": 1, "b": null}`, false)
}

// Token offsets are 32 bits, so a longer text is refused before a byte of it is read.
@(test)
test_text_past_four_gib_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	when size_of(int) == 8 {
		text := "CREATE TABLE t (a INT);"
		long := ([^]u8)(raw_data(text))[:1 << 32 + 1]
		c, err := compile(long)
		testing.expect(t, c == nil)
		testing.expect_value(t, err.kind, ddl.Error_Kind.Too_Large)
		ddl.error_destroy(&err)
	}
}

// Skipped MySQL statements align `"` handling with `lexer_next`.
@(test)
test_mysql_skip_quotes :: proc(t: ^testing.T) {
	util.deadline(t)

	// In MySQL mode (activated by a backticked name), `"` is a quoted identifier without backslash escapes,
	// so `\"` closes the identifier in `lexer_skip_statement` instead of swallowing the following `CREATE TABLE`.
	sql := "CREATE INDEX `idx` ON `t` (\"col\\\");\nSELECT CASE WHEN 1=1 THEN 'x' ELSE'a\\0b' END;\nCREATE TABLE `t` (`id` INT NOT NULL);"
	c := must_compile(t, sql)
	defer destroy(c)
	expect_row(t, c, `{"id": 42}`, true)
	expect_row(t, c, `{"id": "bad"}`, false)
}
