// Tests of what database dumps hold: the spellings `pg_dump` and `mysqldump` write, the statements around the tables,
// and table constraints that name their columns.
package ddl_test

import "core:strconv"
import "core:strings"
import "core:testing"
import "stury:lib/base/regex"
import "stury:lib/schema/ddl"
import "stury:testkit/util"

@(test)
test_table_check_not_null_makes_the_column_required :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, "CREATE TABLE t (x INT, y INT, CHECK (x IS NOT NULL), CONSTRAINT y_nn CHECK (y IS NOT NULL AND y > 0));")
	defer destroy(c)
	expect_row(t, c, `{"x": 1, "y": 1}`, true)
	expect_row(t, c, `{"y": 1}`, false)
	expect_row(t, c, `{"x": null, "y": 1}`, false)
	expect_row(t, c, `{"x": 1}`, false)
	expect_row(t, c, `{"x": 1, "y": 0}`, false)
}

@(test)
test_columns_named_like_index_keywords :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, "CREATE TABLE t (key mood, index mood, b INT, KEY k_b (b), INDEX (b));")
	defer destroy(c)
	expect_row(t, c, `{"key": "x", "index": "y", "b": 1}`, true)
	expect_row(t, c, `{"key": "x", "other": 1}`, false)
}

// The spellings `pg_dump` gives the checks it reads back from the catalog.
@(test)
test_pg_dump_checks :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, `
CREATE TABLE public.accounts (
    id integer NOT NULL,
    code character varying(16) NOT NULL,
    status character varying(10) NOT NULL,
    tier text,
    slug text,
    CONSTRAINT accounts_code_check CHECK (((code)::text <> ''::text)),
    CONSTRAINT accounts_status_check CHECK (((status)::text = ANY ((ARRAY['open'::character varying, 'closed'::character varying])::text[]))),
    CONSTRAINT accounts_tier_check CHECK ((tier = ANY (ARRAY['free'::text, 'pro'::text]))),
    CONSTRAINT accounts_slug_check CHECK ((slug ~ '^[a-z]+$'::text)),
    CONSTRAINT accounts_id_check CHECK ((id > 0))
);`)
	defer destroy(c)
	testing.expect_value(t, sql_ext(c).uncompiled_checks, 1)
	expect_row(t, c, `{"id": 1, "code": "a", "status": "open", "tier": "pro", "slug": "x"}`, true)
	expect_row(t, c, `{"id": 1, "code": "a", "status": "closed", "tier": null}`, true)
	expect_row(t, c, `{"id": 1, "code": "", "status": "open"}`, false)
	expect_row(t, c, `{"id": 1, "code": "a", "status": "gone"}`, false)
	expect_row(t, c, `{"id": 1, "code": "a", "status": "open", "tier": "gold"}`, false)
	expect_row(t, c, `{"id": 0, "code": "a", "status": "open"}`, false)
}

// A check the reader cannot express is counted, and refused only under `strict_checks`, whatever operators it holds.
@(test)
test_checks_of_other_operators_are_counted :: proc(t: ^testing.T) {
	util.deadline(t)
	sql := `CREATE TABLE t (
	a int CHECK (a % 2 = 0),
	tags text[] CHECK (tags @> ARRAY['x'::text]),
	b int CHECK (b & 1 = 0 OR b IS NULL),
	n text CHECK (n !~* '^admin'),
	j jsonb CHECK (jsonb_typeof(j) = 'object'),
	m int CHECK (m > 0 AND m < ALL (ARRAY[10, 20]))
);`
	c := must_compile(t, sql)
	defer destroy(c)
	testing.expect_value(t, sql_ext(c).uncompiled_checks, 6)
	expect_row(t, c, `{"a": 3, "tags": [], "b": 1, "n": "admin", "j": 1, "m": 30}`, true)
	expect_row(t, c, `{"m": 0}`, false)

	strict := compile_error(t, sql, {strict_checks = true})
	testing.expect_value(t, strict.kind, ddl.Error_Kind.Bad_Check)
	ddl.error_destroy(&strict)

	// A check that does not close is still a syntax error.
	open := compile_error(t, "CREATE TABLE t (a int CHECK (a > 0);")
	testing.expect_value(t, open.kind, ddl.Error_Kind.Syntax)
	ddl.error_destroy(&open)
}

// The statements a `pg_dump` puts around its tables, with function bodies in dollar quotes.
@(test)
test_pg_dump_statements_around_tables :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, `
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
CREATE FUNCTION public.touch() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at := now(); -- it's
    RAISE NOTICE 'a ; b';
    RETURN NEW;
END;
$$;
CREATE FUNCTION public.f(x integer) RETURNS integer LANGUAGE sql AS $fn$ SELECT $1 + 1; $fn$;
CREATE TABLE public.items (
    id integer NOT NULL,
    price numeric(10,2) DEFAULT 0.00 NOT NULL,
    data bytea DEFAULT '\x00'::bytea,
    flags bit(8) DEFAULT B'00000000',
    mask binary(4) DEFAULT 0x00ff00ff,
    EXCLUDE USING gist (id WITH =)
);
ALTER TABLE ONLY public.items ADD CONSTRAINT items_pkey PRIMARY KEY (id);
`)
	defer destroy(c)
	testing.expect_value(t, sql_ext(c).table_name, "items")
	expect_row(t, c, `{"id": 1, "price": 2.5}`, true)
	expect_row(t, c, `{"id": 1, "price": 2.505}`, false)
}

// Rows as a database takes them: the values it fills in, the nulls it allows, and the spellings of times without a
// zone that exports write.
@(test)
test_rows_as_a_database_takes_them :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, `CREATE TABLE t (
	id SERIAL PRIMARY KEY,
	n INT NOT NULL AUTO_INCREMENT,
	g INT GENERATED ALWAYS AS IDENTITY,
	a INT NOT NULL DEFAULT 5,
	b INT NOT NULL,
	tags TEXT[],
	at TIMESTAMP NOT NULL,
	tz TIMESTAMP WITH TIME ZONE,
	clock TIME,
	code INT CHECK (code IN (1, NULL)),
	other INT CHECK (other NOT IN (1, NULL)),
	CHECK (a > 0 OR b > 0)
);`)
	defer destroy(c)
	expect_row(t, c, `{"b": -1, "at": "2024-03-01T10:00:00"}`, true)
	expect_row(t, c, `{"b": 1, "at": "2024-03-01 10:00:00.25", "clock": "10:00:00", "tz": "2024-03-01T10:00:00+02:00"}`, true)
	expect_row(t, c, `{"b": 1, "at": "2024-03-01T00:00:00", "tags": ["a", null]}`, true)
	expect_row(t, c, `{"b": 1, "at": "2024-03-01", "tags": ["a", null]}`, false)
	expect_row(t, c, `{"b": 1, "at": "2024-03-01T10:00:00", "code": 3, "other": 3}`, true)
	expect_row(t, c, `{"b": 1, "at": "2024-03-01T10:00:00", "other": 1}`, false)
	expect_row(t, c, `{"id": null, "b": 1, "at": "2024-03-01T10:00:00"}`, false)
	expect_row(t, c, `{"b": 1, "at": "yesterday"}`, false)
	expect_row(t, c, `{"b": 1, "at": "2024-03-01T10:00:00", "clock": "noon"}`, false)

	// Whole rows are unique only when a key of required columns makes them so.
	rows := must_compile(t, "CREATE TABLE r (id SERIAL PRIMARY KEY, email TEXT UNIQUE, n INT);", {as_array = true})
	defer destroy(rows)
	expect_row(t, rows, `[{"email": null, "n": 1}, {"email": null, "n": 1}]`, true)
	keyed := must_compile(t, "CREATE TABLE r (id INT PRIMARY KEY, n INT);", {as_array = true})
	defer destroy(keyed)
	expect_row(t, keyed, `[{"id": 1, "n": 1}, {"id": 1, "n": 1}]`, false)
}

// A plain `pg_dump`: psql meta-commands, `COPY` data, and the keys and defaults its `ALTER TABLE` statements add.
@(test)
test_pg_dump_alters_and_data :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, `\restrict 3kFzB1
SET statement_timeout = 0;
CREATE TABLE public.users (
    id integer NOT NULL,
    email character varying(254) NOT NULL,
    org_id integer,
    note text
);
CREATE SEQUENCE public.users_id_seq AS integer START WITH 1 INCREMENT BY 1 NO MINVALUE NO MAXVALUE CACHE 1;
ALTER SEQUENCE public.users_id_seq OWNED BY public.users.id;
COPY public.users (id, email, org_id, note) FROM stdin;
1	it's;	\N	CREATE TABLE x (y int);
\.
ALTER TABLE ONLY public.users ALTER COLUMN id SET DEFAULT nextval('public.users_id_seq'::regclass);
ALTER TABLE ONLY public.users ALTER COLUMN note SET NOT NULL;
ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);
ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_email_key UNIQUE (email);
ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_org_id_fkey FOREIGN KEY (org_id) REFERENCES public.orgs(id) ON DELETE CASCADE;
ALTER TABLE public.users ADD CONSTRAINT users_email_check CHECK (((email)::text <> ''::text));
\unrestrict 3kFzB1
`)
	defer destroy(c)
	ext := sql_ext(c)
	testing.expect_value(t, ext.table_name, "users")
	testing.expect_value(t, len(ext.primary_key), 1)
	testing.expect_value(t, len(ext.foreign_keys), 1)
	testing.expect_value(t, len(ext.unique_columns), 1) // ALTER-added UNIQUE (email); the ALTER-added PK is separate
	expect_row(t, c, `{"email": "a@b.c", "note": "n"}`, true)
	expect_row(t, c, `{"email": "a@b.c"}`, false)
	expect_row(t, c, `{"email": "", "note": "n"}`, false)
}

// SQLite's `.schema`: columns without a type, and checks of its own operators.
@(test)
test_sqlite_schema :: proc(t: ^testing.T) {
	util.deadline(t)
	sql := `CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL CHECK (name GLOB '[A-Za-z]*'), score REAL CHECK (score >= 0));
CREATE TABLE sqlite_sequence(name,seq);
CREATE TABLE tags(a, b, CHECK (a IS NOT DISTINCT FROM b), CHECK (CASE WHEN a = 1 THEN b IS NOT NULL ELSE 1 END));
CREATE INDEX ix ON users(name);
CREATE TRIGGER tr AFTER INSERT ON users BEGIN UPDATE users SET score = 0 WHERE id = new.id; END;`
	users := must_compile(t, sql)
	defer destroy(users)
	testing.expect_value(t, sql_ext(users).uncompiled_checks, 1)
	expect_row(t, users, `{"name": "x", "score": 1}`, true)
	expect_row(t, users, `{"name": "x", "score": -1}`, false)
	seq := must_compile(t, sql, {table_name = "sqlite_sequence"})
	defer destroy(seq)
	expect_row(t, seq, `{"name": "users", "seq": 3}`, true)
	tags := must_compile(t, sql, {table_name = "tags"})
	defer destroy(tags)
	testing.expect_value(t, sql_ext(tags).uncompiled_checks, 2)
	expect_row(t, tags, `{"a": [1], "b": "x"}`, true)
}

@(test)
test_partitions_enum_schemas_and_defaults :: proc(t: ^testing.T) {
	util.deadline(t)
	sql := `CREATE TYPE a.status AS ENUM ('open', 'closed');
CREATE TYPE b.status AS ENUM ('draft', 'live');
CREATE TABLE b.posts (s b.status NOT NULL, n INT DEFAULT 10 % 3, m INT CHECK (-m < 10), l TEXT CHECK (l LIKE 'a%' ESCAPE ''));
CREATE TABLE measurement (city_id int NOT NULL, logdate date NOT NULL) PARTITION BY RANGE (logdate);
CREATE TABLE measurement_y2006m02 PARTITION OF measurement FOR VALUES FROM ('2006-02-01') TO ('2006-03-01');
CREATE TABLE typed OF some_type;`
	posts := must_compile(t, sql)
	defer destroy(posts)
	expect_row(t, posts, `{"s": "live", "m": 50, "l": "ab"}`, true)
	expect_row(t, posts, `{"s": "open"}`, false)
	expect_row(t, posts, `{"s": "live", "l": "b"}`, false)
	part := must_compile(t, sql, {table_name = "measurement"})
	defer destroy(part)
	expect_row(t, part, `{"city_id": 1, "logdate": "2006-02-03"}`, true)
	missing := compile_error(t, sql, {table_name = "measurement_y2006m02"})
	testing.expect_value(t, missing.kind, ddl.Error_Kind.No_Table)
	ddl.error_destroy(&missing)
}

@(test)
test_array_dimensions :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, "CREATE TABLE t (a int[3], b int ARRAY[2], c text[][], [d e] int);")
	defer destroy(c)
	expect_row(t, c, `{"a": [1], "b": [2, 3], "c": ["x"], "d e": 1}`, true)
	expect_row(t, c, `{"a": 1}`, false)
}

// `E'...'` spells a byte in hex or octal and a code point in hex.
@(test)
test_escape_string_numbers :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, `CREATE TABLE t (a text CHECK (a = E'\x41\102é\U0001F600\xg'));`)
	defer destroy(c)
	expect_row(t, c, `{"a": "ABé😀xg"}`, true)
	expect_row(t, c, `{"a": "x41102u00e9U0001F600xg"}`, false)
}

// A number compared with a column that holds none is not modelled, alone or inside an expression.
@(test)
test_number_compared_with_text :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, "CREATE TABLE t (s TEXT CHECK (s > 5), u TEXT CHECK (u > 5 OR u = 'q'), v TEXT CHECK (v BETWEEN 1 AND 2));")
	defer destroy(c)
	testing.expect_value(t, sql_ext(c).uncompiled_checks, 3)
	expect_row(t, c, `{"s": "abc", "u": "abc", "v": "abc"}`, true)
}

// A `mysqldump` escapes the quotes of its data with a backslash, and the backticks of its names give its dialect away.
@(test)
test_mysqldump_backslash_quotes :: proc(t: ^testing.T) {
	util.deadline(t)
	sql := "CREATE TABLE `t` (`a` varchar(9) CHECK (`a` <> 'x\\'y'));\nINSERT INTO `t` VALUES ('it\\'s; x'),('\\\\');\nCREATE TABLE `u` (`b` int NOT NULL);\n"
	c := must_compile(t, sql, {table_name = "u"})
	defer destroy(c)
	expect_row(t, c, `{"b": 1}`, true)
	d := must_compile(t, sql, {table_name = "t"})
	defer destroy(d)
	expect_row(t, d, `{"a": "x'y"}`, false)
	expect_row(t, d, `{"a": "x\\'y"}`, true)
}

// MySQL keeps the backslash of `\%` and `\_` in a string, so a `LIKE` reads them as literal, while `E'\%'` is `%`.
// MySQL has no numeric escapes but `\0`, and `\Z` is Control-Z.
@(test)
test_backslash_percent_in_a_like :: proc(t: ^testing.T) {
	util.deadline(t)
	my := must_compile(t, "CREATE TABLE `t` (`a` text CHECK (`a` LIKE 'a\\%'), `b` text CHECK (`b` LIKE 'b\\_'), `c` text CHECK (`c` = 'x\\x41\\Z'));")
	defer destroy(my)
	expect_row(t, my, `{"a": "a%", "b": "b_", "c": "xx41\u001a"}`, true)
	expect_row(t, my, `{"c": "xA"}`, false)
	expect_row(t, my, `{"a": "ab"}`, false)
	expect_row(t, my, `{"b": "bc"}`, false)
	pg := must_compile(t, "CREATE TABLE t (a text CHECK (a LIKE E'a\\%'));")
	defer destroy(pg)
	expect_row(t, pg, `{"a": "ab"}`, true)
}

@(test)
test_zoneless_datetime_timestamp_and_time_reject_impossible_values :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, `CREATE TABLE events (
		dt DATETIME NOT NULL,
		ts TIMESTAMP NOT NULL,
		tm TIME NOT NULL
	);`)
	defer destroy(c)

	// Valid calendar/clock values (with required time, optional fractional seconds, and offset).
	expect_row(t, c, `{"dt": "2026-03-15T00:00:00", "ts": "2026-12-31T23:59:59.125Z", "tm": "00:00"}`, true)
	expect_row(t, c, `{"dt": "2026-01-01 08:30:05+02:00", "ts": "2026-06-30t12:00-0500", "tm": "23:59:59.5"}`, true)
	expect_row(t, c, `{"dt": "2024-02-29T00:00:00", "ts": "2024-02-29T00:00:00", "tm": "00:00"}`, true)

	// Impossible dates, non-leap Feb 29, bare dates, and impossible clock times are rejected.
	expect_row(t, c, `{"dt": "2024-02-30T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2023-02-29T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2024-04-31T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "6353-08-31", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-14-35T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-00-10T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-01-00T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-01-32T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01T24:00:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01 12:60:00", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01 12:00:60", "tm": "12:00"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "31:13"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "24:00"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:60"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01T00:00:00", "tm": "12:00:60"}`, false)
	expect_row(t, c, `{"dt": "2026-01-01T00:00:00", "ts": "2026-01-01T12:00+25:00", "tm": "12:00"}`, false)

	// Sampling from the compiled patterns produces valid calendar/clock values across seeds.
	root := c.description.nodes[c.description.root]
	members := c.description.objects[root.object].members
	state := u64(1)
	for m in members {
		pat := c.description.nodes[m.node].rules.pattern
		testing.expect(t, pat != "")
		for _ in 0 ..< 25 {
			s, rerr := regex.sample(pat, &state, 0, 0, context.allocator, context.allocator)
			testing.expect_value(t, rerr.kind, regex.Error_Kind.None)
			if m.name == "tm" {
				colon := strings.index_byte(s, ':')
				testing.expectf(t, colon == 2, "bad sampled time %q", s)
				hh, hok := strconv.parse_int(s[:2], 10)
				mm, mok := strconv.parse_int(s[3:5], 10)
				testing.expectf(t, hok && mok && hh >= 0 && hh <= 23 && mm >= 0 && mm <= 59, "impossible sampled time %q", s)
			} else {
				testing.expectf(t, len(s) >= 10 && s[4] == '-' && s[7] == '-', "bad sampled timestamp %q", s)
				mo, mok := strconv.parse_int(s[5:7], 10)
				dy, dok := strconv.parse_int(s[8:10], 10)
				testing.expectf(t, mok && dok && mo >= 1 && mo <= 12 && dy >= 1 && dy <= 31, "impossible sampled date %q", s)
			}
			delete(s)
		}
	}
}

@(test)
test_sqlite_integer_primary_key_not_required_unless_not_null_or_composite :: proc(t: ^testing.T) {
	util.deadline(t)

	// SQLite `INTEGER PRIMARY KEY` is a rowid alias, auto-generated if omitted.
	rowid := must_compile(t, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL);")
	defer destroy(rowid)
	expect_row(t, rowid, `{"name": "Ada"}`, true)
	expect_row(t, rowid, `{"id": 1, "name": "Ada"}`, true)
	expect_row(t, rowid, `{"id": null, "name": "Ada"}`, false)

	// Single-column table-level `PRIMARY KEY (id)` on `INTEGER` is also a rowid alias.
	tbl_pk := must_compile(t, "CREATE TABLE t (id INTEGER, name TEXT NOT NULL, PRIMARY KEY (id));")
	defer destroy(tbl_pk)
	expect_row(t, tbl_pk, `{"name": "Ada"}`, true)
	expect_row(t, tbl_pk, `{"id": 1, "name": "Ada"}`, true)

	// Explicit `NOT NULL` (either order) keeps `id` required.
	nn_before := must_compile(t, "CREATE TABLE t (id INTEGER NOT NULL PRIMARY KEY, name TEXT NOT NULL);")
	defer destroy(nn_before)
	expect_row(t, nn_before, `{"name": "Ada"}`, false)
	expect_row(t, nn_before, `{"id": 1, "name": "Ada"}`, true)

	nn_after := must_compile(t, "CREATE TABLE t (id INTEGER PRIMARY KEY NOT NULL, name TEXT NOT NULL);")
	defer destroy(nn_after)
	expect_row(t, nn_after, `{"name": "Ada"}`, false)
	expect_row(t, nn_after, `{"id": 1, "name": "Ada"}`, true)

	// Composite primary key keeps `id` required.
	comp := must_compile(t, "CREATE TABLE t (id INTEGER, tenant INT, name TEXT NOT NULL, PRIMARY KEY (id, tenant));")
	defer destroy(comp)
	expect_row(t, comp, `{"tenant": 1, "name": "Ada"}`, false)
	expect_row(t, comp, `{"id": 1, "tenant": 1, "name": "Ada"}`, true)

	// `INT PRIMARY KEY` (not `INTEGER`) and `WITHOUT ROWID` keep `id` required.
	int_pk := must_compile(t, "CREATE TABLE t (id INT PRIMARY KEY, name TEXT NOT NULL);")
	defer destroy(int_pk)
	expect_row(t, int_pk, `{"name": "Ada"}`, false)
	expect_row(t, int_pk, `{"id": 1, "name": "Ada"}`, true)

	no_rowid := must_compile(t, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL) WITHOUT ROWID;")
	defer destroy(no_rowid)
	expect_row(t, no_rowid, `{"name": "Ada"}`, false)
	expect_row(t, no_rowid, `{"id": 1, "name": "Ada"}`, true)
}

@(test)
test_skip_statement_and_copy_edge_cases :: proc(t: ^testing.T) {
	util.deadline(t)

	// Identifiers containing `$` and bracket-quoted names holding `'` or `;` in skipped statements must not open strings.
	{
		c := must_compile(t, `SELECT foo$bar$baz FROM v$session;
CREATE INDEX [user's; idx] ON t (a);
COPY other (stdin) TO '/tmp/out.tsv';
COPY other (a, b) FROM stdin;
\.not_end	CREATE TABLE fake (x int);
\.
CREATE TABLE real_t (id INT NOT NULL);
`)
		defer destroy(c)
		testing.expect_value(t, sql_ext(c).table_name, "real_t")
		expect_row(t, c, `{"id": 1}`, true)
		expect_row(t, c, `{"id": "x"}`, false)
	}

	// Unterminated PG `E'...'` with `\'` inside a skipped statement must fail with Syntax, not close early on `\'`.
	{
		err := compile_error(t, "SELECT E'foo\\'bar;\nCREATE TABLE t (a INT);")
		testing.expect_value(t, err.kind, ddl.Error_Kind.Syntax)
		testing.expect_value(t, err.line, u32(1))
		ddl.error_destroy(&err)
	}

	// Long skipped INSERT (> 128 bytes) with doubled `''` across 64-byte block boundary followed by `\'` in MySQL mode.
	{
		pad := strings.repeat("a", 58)
		defer delete(pad)
		sql := strings.concatenate({
			"CREATE TABLE `t` (`id` INT NOT NULL);\n",
			"INSERT INTO `t` VALUES (1,'", pad, "''b\\'c; CREATE TABLE `bad` (`z` INT);'), (2,'ok');\n",
			"CREATE TABLE `u` (`x` INT NOT NULL);\n",
		})
		defer delete(sql)
		c := must_compile(t, sql, {table_name = "u"})
		defer destroy(c)
		expect_row(t, c, `{"x": 7}`, true)
		bad := compile_error(t, sql, {table_name = "bad"})
		testing.expect_value(t, bad.kind, ddl.Error_Kind.No_Table)
		ddl.error_destroy(&bad)
	}
}

@(test)
test_dialect_ddl_extensions_and_check_parsing :: proc(t: ^testing.T) {
	util.deadline(t)

	// pg_dump schema-qualified COLLATE, MySQL USING BTREE keys, BIT VARYING, qualified/quoted parameterized types,
	// index named after a parameterless SQL type (`KEY date (a)`), compound parenthesized DEFAULT, cast-wrapped LENGTH,
	// arithmetic inside IN/BETWEEN, and cast after LIKE ESCAPE.
	sql := `
	CREATE TABLE public.ext (
		id INT NOT NULL,
		slug VARCHAR(32) COLLATE pg_catalog."default" NOT NULL CHECK (length((slug)::text) BETWEEN 2 AND 10),
		code TEXT COLLATE pg_catalog."default" CHECK (char_length(code::text) >= 1),
		bits BIT VARYING(8),
		flag BIT(1),
		custom pg_catalog.varchar(64),
		qcustom "my_type"(8)[],
		n INT DEFAULT (1) + 2,
		ts TIMESTAMP DEFAULT (now()) + interval '1 day',
		pat TEXT CHECK (pat LIKE 'a!%' ESCAPE '!'::text),
		a INT CHECK (a IN (1 + 2, 3)) CHECK (a BETWEEN 1 + 2 AND 10),
		PRIMARY KEY USING BTREE (id),
		UNIQUE KEY idx_slug USING BTREE (slug COLLATE pg_catalog."default"),
		UNIQUE KEY USING HASH (code),
		KEY date (id)
	);`
	c := must_compile(t, sql)
	defer destroy(c)
	testing.expect_value(t, sql_ext(c).uncompiled_checks, 2)
	expect_row(t, c, `{"id": 1, "slug": "ab", "code": "x", "bits": "AA==", "flag": true, "qcustom": [1], "pat": "a%"}`, true)
	expect_row(t, c, `{"id": 1, "slug": "a"}`, false)
	expect_row(t, c, `{"id": 1, "slug": "ab", "pat": "ax"}`, false)
	expect_row(t, c, `{"id": 1, "slug": "ab", "flag": "not_bool"}`, false)

	// Hex type parameter and bare SIGNED without a type name are syntax errors.
	for bad_sql in ([?]string{"CREATE TABLE t (x VARCHAR(0x10));", "CREATE TABLE t (x SIGNED);"}) {
		err := compile_error(t, bad_sql)
		testing.expectf(t, err.kind == .Syntax, "%q: got %v, want Syntax", bad_sql, err.kind)
		ddl.error_destroy(&err)
	}
}
