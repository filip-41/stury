package ddl_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:testkit/mock"

// `lib/schema/ddl` probe over SQL texts the probe writes: a PostgreSQL application schema with the statements a
// `pg_dump` puts around it, a MySQL dump whose rows the reader skips, a wide table, many tables with the last one
// picked, and a table of many `CHECK`s. Each is compiled to a description (`desc_*`) and to a plan (`plan_*`). The row
// cases check rows of the application's tables, streamed and as built documents, against the plans the tables compile
// to. Every text must compile, every valid row pass and every spoiled row fail, or the probe ends.

@(private = "file")
fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

// ---------------------------------------------------------------------------
// SQL texts
// ---------------------------------------------------------------------------

@(private = "file")
PG_PREAMBLE :: `--
-- PostgreSQL database dump
--

SET statement_timeout = 0;
SET lock_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;

CREATE SCHEMA app;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;
COMMENT ON EXTENSION pgcrypto IS 'cryptographic functions';

CREATE TYPE app.order_status AS ENUM ('draft', 'placed', 'paid', 'shipped', 'delivered', 'cancelled', 'refunded');
CREATE TYPE app.member_role AS ENUM ('owner', 'admin', 'member', 'viewer');

CREATE SEQUENCE app.invoice_no_seq START WITH 1000 INCREMENT BY 1 NO MINVALUE NO MAXVALUE CACHE 1;
`

@(private = "file")
PG_TABLES :: `
CREATE TABLE app.organizations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    slug character varying(64) NOT NULL,
    name text NOT NULL,
    plan text DEFAULT 'free'::text NOT NULL,
    seats integer DEFAULT 5 NOT NULL,
    billing_email character varying(254),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT organizations_pkey PRIMARY KEY (id),
    CONSTRAINT organizations_slug_key UNIQUE (slug),
    CONSTRAINT organizations_slug_check CHECK ((slug <> '' AND length(slug) <= 64)),
    CONSTRAINT organizations_plan_check CHECK ((plan IN ('free'::text, 'team'::text, 'enterprise'::text))),
    CONSTRAINT organizations_seats_check CHECK (seats > 0 AND seats <= 10000)
);

CREATE TABLE app.users (
    id bigint NOT NULL,
    org_id uuid NOT NULL REFERENCES app.organizations(id) ON DELETE CASCADE,
    email character varying(254) NOT NULL,
    display_name text,
    role app.member_role DEFAULT 'member'::app.member_role NOT NULL,
    locale character(5) DEFAULT 'en_US'::bpchar,
    age smallint,
    is_active boolean DEFAULT true NOT NULL,
    last_login_at timestamp without time zone,
    settings jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT CURRENT_TIMESTAMP NOT NULL,
    PRIMARY KEY (id),
    UNIQUE (org_id, email),
    CHECK (char_length(email) >= 3),
    CHECK (email LIKE '%_@_%'),
    CHECK (age IS NULL OR age BETWEEN 13 AND 130),
    CHECK (display_name <> '')
);

CREATE TABLE app.products (
    id integer NOT NULL,
    sku character varying(32) NOT NULL CHECK (sku LIKE 'SKU-%' AND length(sku) BETWEEN 5 AND 32),
    title text NOT NULL CHECK (title <> ''),
    description text,
    price numeric(12,2) NOT NULL CHECK (price >= 0),
    sale_price numeric(12,2) CHECK (sale_price >= 0),
    currency character(3) DEFAULT 'EUR'::bpchar NOT NULL CHECK (currency IN ('EUR', 'USD', 'GBP', 'PLN', 'CHF')),
    weight_grams integer CHECK (weight_grams > 0),
    tags text[] DEFAULT '{}'::text[],
    stock integer DEFAULT 0 NOT NULL CHECK (stock >= 0),
    published boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT products_pkey PRIMARY KEY (id),
    CONSTRAINT products_sku_key UNIQUE (sku),
    CONSTRAINT products_sale_check CHECK (sale_price IS NULL OR sale_price <= price)
);

CREATE TABLE app.orders (
    id bigint NOT NULL,
    org_id uuid NOT NULL,
    user_id bigint NOT NULL,
    invoice_no integer DEFAULT nextval('app.invoice_no_seq'::regclass) NOT NULL,
    status app.order_status DEFAULT 'draft'::app.order_status NOT NULL,
    total numeric(14,2) DEFAULT 0 NOT NULL,
    discount_pct smallint DEFAULT 0 NOT NULL,
    notes text,
    shipping_country character(2),
    placed_at timestamp with time zone,
    paid_at timestamp with time zone,
    CONSTRAINT orders_pkey PRIMARY KEY (id),
    CONSTRAINT orders_total_check CHECK (total >= 0),
    CONSTRAINT orders_discount_check CHECK (discount_pct BETWEEN 0 AND 100),
    CONSTRAINT orders_country_check CHECK (shipping_country IS NULL OR length(shipping_country) = 2),
    CONSTRAINT orders_paid_check CHECK (paid_at IS NULL OR placed_at IS NOT NULL),
    CONSTRAINT orders_org_fkey FOREIGN KEY (org_id) REFERENCES app.organizations(id),
    CONSTRAINT orders_user_fkey FOREIGN KEY (user_id) REFERENCES app.users(id) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED
);

CREATE TABLE app.order_items (
    order_id bigint NOT NULL,
    line_no smallint NOT NULL CHECK (line_no > 0),
    product_id integer NOT NULL,
    quantity integer DEFAULT 1 NOT NULL CHECK (quantity > 0 AND quantity <= 999),
    unit_price numeric(12,2) NOT NULL CHECK (unit_price >= 0),
    PRIMARY KEY (order_id, line_no),
    FOREIGN KEY (order_id) REFERENCES app.orders(id) ON DELETE CASCADE,
    FOREIGN KEY (product_id) REFERENCES app.products(id)
);

CREATE TABLE app.audit_log (
    id bigint NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_id bigint,
    action character varying(32) NOT NULL CHECK (action IN ('create', 'update', 'delete', 'login', 'logout', 'export')),
    entity text NOT NULL,
    entity_id text,
    ip inet,
    payload jsonb,
    PRIMARY KEY (id)
);
`

@(private = "file")
PG_POSTAMBLE :: `
CREATE FUNCTION app.touch_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;

CREATE VIEW app.active_users AS
 SELECT users.id, users.email FROM app.users WHERE users.is_active;

ALTER TABLE ONLY app.users ALTER COLUMN id SET DEFAULT nextval('app.users_id_seq'::regclass);
CREATE INDEX users_org_idx ON app.users USING btree (org_id);
CREATE UNIQUE INDEX products_title_idx ON app.products USING btree (lower(title));
CREATE INDEX orders_status_idx ON app.orders USING btree (status) WHERE (status <> 'cancelled'::app.order_status);
CREATE TRIGGER organizations_touch BEFORE UPDATE ON app.organizations FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
GRANT SELECT ON TABLE app.products TO reporting;
`

// A MySQL dump of one table's schema and `ROWS` rows of data, in `INSERT` statements of `PER_INSERT` rows.
@(private = "file")
mysql_dump :: proc() -> string {
	ROWS :: 20_000
	PER_INSERT :: 500
	sb := strings.builder_make()
	strings.write_string(&sb, "-- MySQL dump 10.13  Distrib 8.0.36, for Linux (x86_64)\n--\n-- Host: localhost    Database: shop\n\n")
	strings.write_string(&sb, "/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;\n/*!50503 SET NAMES utf8mb4 */;\n")
	strings.write_string(&sb, "/*!40014 SET @OLD_UNIQUE_CHECKS=@@UNIQUE_CHECKS, UNIQUE_CHECKS=0 */;\n\nDROP TABLE IF EXISTS `customers`;\n")
	strings.write_string(&sb, "/*!40101 SET @saved_cs_client     = @@character_set_client */;\n")
	strings.write_string(&sb, "CREATE TABLE `customers` (\n")
	strings.write_string(&sb, "  `id` int unsigned NOT NULL AUTO_INCREMENT,\n")
	strings.write_string(&sb, "  `email` varchar(191) COLLATE utf8mb4_unicode_ci NOT NULL,\n")
	strings.write_string(&sb, "  `first_name` varchar(64) DEFAULT NULL,\n")
	strings.write_string(&sb, "  `last_name` varchar(64) DEFAULT NULL,\n")
	strings.write_string(&sb, "  `status` enum('active','blocked','deleted') NOT NULL DEFAULT 'active',\n")
	strings.write_string(&sb, "  `balance` decimal(10,2) NOT NULL DEFAULT '0.00',\n")
	strings.write_string(&sb, "  `points` mediumint NOT NULL DEFAULT '0',\n")
	strings.write_string(&sb, "  `newsletter` tinyint(1) NOT NULL DEFAULT '0',\n")
	strings.write_string(&sb, "  `created_at` datetime NOT NULL DEFAULT CURRENT_TIMESTAMP,\n")
	strings.write_string(&sb, "  `updated_at` datetime DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP,\n")
	strings.write_string(&sb, "  PRIMARY KEY (`id`),\n  UNIQUE KEY `customers_email_unique` (`email`),\n  KEY `customers_status_index` (`status`),\n")
	strings.write_string(&sb, "  CONSTRAINT `customers_chk_1` CHECK ((`points` >= 0))\n")
	strings.write_string(&sb, ") ENGINE=InnoDB AUTO_INCREMENT=20001 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;\n")
	strings.write_string(&sb, "/*!40101 SET character_set_client = @saved_cs_client */;\n\nLOCK TABLES `customers` WRITE;\n")
	strings.write_string(&sb, "/*!40000 ALTER TABLE `customers` DISABLE KEYS */;\n")
	statuses := [?]string{"active", "blocked", "deleted"}
	for i in 0 ..< ROWS {
		if i % PER_INSERT == 0 {
			if i > 0 { strings.write_string(&sb, ";\n") }
			strings.write_string(&sb, "INSERT INTO `customers` VALUES ")
		} else {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "(%d,'user%d@example.com','First%d','O''Last%d','%s',%d.%02d,%d,%d,'2024-01-%02d 10:%02d:00',NULL)",
			i + 1, i, i, i, statuses[i % 3], (i * 37) % 10000, i % 100, i % 5000, i % 2, i % 28 + 1, i % 60)
	}
	strings.write_string(&sb, ";\n/*!40000 ALTER TABLE `customers` ENABLE KEYS */;\nUNLOCK TABLES;\n")
	return strings.to_string(sb)
}

// One table of `COLUMNS` columns of rotating types, constraints and defaults.
@(private = "file")
wide_table :: proc() -> string {
	COLUMNS :: 1500
	types := [?]string{"INT NOT NULL", "VARCHAR(40)", "NUMERIC(10, 2) DEFAULT 0", "BOOLEAN NOT NULL DEFAULT FALSE", "TIMESTAMP", "TEXT CHECK (LENGTH(c%d) <= 200)", "BIGINT CHECK (c%d >= 0)", "DATE"}
	sb := strings.builder_make()
	strings.write_string(&sb, "CREATE TABLE wide (\n  id BIGINT PRIMARY KEY")
	for i in 0 ..< COLUMNS {
		fmt.sbprintf(&sb, ",\n  c%d ", i)
		ty := types[i % len(types)]
		if strings.contains(ty, "%d") { fmt.sbprintf(&sb, ty, i) } else { strings.write_string(&sb, ty) }
	}
	strings.write_string(&sb, "\n);\n")
	return strings.to_string(sb)
}

// `TABLES` small tables, of which the probe picks the last.
@(private = "file")
many_tables :: proc() -> string {
	TABLES :: 400
	sb := strings.builder_make()
	for i in 0 ..< TABLES {
		fmt.sbprintf(&sb, "CREATE TABLE IF NOT EXISTS public.t%d (\n  id SERIAL PRIMARY KEY,\n  parent_id INTEGER REFERENCES public.t%d(id),\n", i, max(i - 1, 0))
		fmt.sbprintf(&sb, "  name VARCHAR(80) NOT NULL UNIQUE,\n  kind TEXT NOT NULL DEFAULT 'k%d' CHECK (kind IN ('a', 'b', 'k%d')),\n", i, i)
		strings.write_string(&sb, "  score REAL CHECK (score BETWEEN 0 AND 1),\n  created TIMESTAMPTZ NOT NULL DEFAULT now()\n);\n")
		fmt.sbprintf(&sb, "CREATE INDEX t%d_parent_idx ON public.t%d (parent_id);\n\n", i, i)
	}
	return strings.to_string(sb)
}

// One table whose columns carry `CHECKS` checks under SQL's three-valued logic, single-column and across columns.
@(private = "file")
checks_table :: proc() -> string {
	CHECKS :: 300
	sb := strings.builder_make()
	strings.write_string(&sb, "CREATE TABLE rules_t (\n  id INT PRIMARY KEY,\n  a INT NOT NULL,\n  b INT,\n  s TEXT,\n  k TEXT NOT NULL")
	forms := [?]string{
		"CHECK (a > %d OR a < -%d)",
		"CHECK (b IS NULL OR b BETWEEN %d AND %d)",
		"CHECK (NOT (a = %d AND b > %d))",
		"CHECK (s LIKE 'p%d%%' OR LENGTH(s) > %d)",
		"CHECK (k IN ('x%d', 'y%d', 'z') OR b IS NOT NULL)",
		"CHECK (a <> %d AND (b IS NULL OR b <> %d))",
	}
	for i in 0 ..< CHECKS {
		strings.write_string(&sb, ",\n  ")
		fmt.sbprintf(&sb, forms[i % len(forms)], i, i + 7)
	}
	strings.write_string(&sb, "\n);\n")
	return strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// Compile cases
// ---------------------------------------------------------------------------

Compile_Case :: struct {
	src:   []u8,
	table: string,
}

bench_desc :: proc(c: ^Compile_Case) -> u64 {
	d, err := ddl.compile_description(c.src, {table_name = c.table})
	n := u64(len(d.nodes)) << 8 + u64(err.kind)
	ddl.error_destroy(&err)
	rules.description_destroy(&d)
	return n
}

bench_plan :: proc(c: ^Compile_Case) -> u64 {
	d, err := ddl.compile_description(c.src, {table_name = c.table})
	n := u64(err.kind)
	if err.kind == .None {
		plan, cerr := check.compile(&d)
		n += u64(len(plan.records)) << 8 + u64(cerr.kind) << 4
		check.plan_destroy(&plan)
	}
	ddl.error_destroy(&err)
	rules.description_destroy(&d)
	return n
}

// ---------------------------------------------------------------------------
// Row cases
// ---------------------------------------------------------------------------

Rows :: struct {
	description: rules.Description,
	plan:     check.Plan,
	valid:    []string,
	invalid:  []string,
	docs:     []tape.Document,
	bytes:    int,
}

rows_stream :: proc(r: ^Rows) -> u64 {
	n: u64
	for row in r.valid {
		res := mock.check_text(row, &r.plan)
		n += u64(res.valid)
		check.result_destroy(&res)
	}
	return n
}

rows_first :: proc(r: ^Rows) -> u64 {
	n: u64
	for row in r.invalid {
		res := mock.check_text(row, &r.plan)
		n += u64(res.valid)
		check.result_destroy(&res)
	}
	return n
}

rows_errors :: proc(r: ^Rows) -> u64 {
	sum: u64
	sink: check.Sink
	check.sink_init(&sink)
	defer check.sink_destroy(&sink)
	for row in r.invalid {
		res := mock.check_text(row, &r.plan, sink = &sink)
		sum = sum * 31 + u64(res.valid) + u64(len(sink.entries)) << 1
		check.result_destroy(&res)
		check.sink_clear(&sink)
	}
	return sum
}

rows_doc :: proc(r: ^Rows) -> u64 {
	n: u64
	for &doc in r.docs {
		res := check.check_document(&doc, &r.plan)
		n += u64(res.valid)
		check.result_destroy(&res)
	}
	return n
}

// A table of the application schema, `N` rows written by `row` (valid, then spoiled), and their documents.
@(private = "file")
rows_load :: proc(table: string, row: proc(i: int, spoil: bool) -> string) -> ^Rows {
	N :: 2048
	r := new(Rows)
	err: ddl.Error
	if r.description, err = ddl.compile_description(transmute([]u8)string(PG_PREAMBLE + PG_TABLES + PG_POSTAMBLE), {table_name = table}); err.kind != .None {
		fail("%s: %v %q", table, err.kind, err.message)
	}
	cerr: check.Compile_Error
	if r.plan, cerr = check.compile(&r.description); cerr.kind != .None {
		fail("%s: %v %q", table, cerr.kind, cerr.keyword)
	}
	r.valid = make([]string, N)
	r.invalid = make([]string, N)
	r.docs = make([]tape.Document, N)
	for i in 0 ..< N {
		r.valid[i] = row(i, false)
		r.invalid[i] = row(i, true)
		r.bytes += len(r.valid[i])
		berr: tape.Error
		if r.docs[i], berr = mock.build_text(r.valid[i]); berr != nil { fail("%s: build of %s: %v", table, r.valid[i], berr) }
		if rows_one(r, r.valid[i]) != true { fail("%s: valid row rejected: %s", table, r.valid[i]) }
		if rows_one(r, r.invalid[i]) != false { fail("%s: spoiled row accepted: %s", table, r.invalid[i]) }
	}
	return r
}

@(private = "file")
rows_one :: proc(r: ^Rows, row: string) -> bool {
	res := mock.check_text(row, &r.plan)
	defer check.result_destroy(&res)
	return res.valid
}

@(private = "file")
user_row :: proc(i: int, spoil: bool) -> string {
	age := fmt.tprintf("%d", 13 + i % 100) if i % 3 != 0 else "null"
	email := fmt.tprintf("user%d@example.com", i) if !(spoil && i % 2 == 0) else "x"
	roles := [?]string{"owner", "admin", "member", "viewer"}
	role := roles[i % 4] if !(spoil && i % 2 == 1) else "guest"
	return fmt.aprintf(`{{"id":%d,"org_id":"6f1c2d3e-4a5b-4c6d-8e9f-%012d","email":"%s","display_name":"User %d","role":"%s","locale":"en_US","age":%s,"is_active":true,"settings":{{"theme":"dark","n":%d}},"created_at":"2024-03-%02dT10:00:00Z"}}`,
		i, i, email, i, role, age, i, i % 28 + 1)
}

@(private = "file")
product_row :: proc(i: int, spoil: bool) -> string {
	sale := fmt.tprintf("%d.50", i % 50) if i % 2 == 0 else "null"
	stock := i % 1000 if !spoil else -1
	currencies := [?]string{"EUR", "USD", "PLN"}
	return fmt.aprintf(`{{"id":%d,"sku":"SKU-%06d","title":"Product %d","description":"Some text for item %d","price":%d.99,"sale_price":%s,"currency":"%s","weight_grams":%d,"tags":["a","b%d"],"stock":%d,"published":%v,"created_at":"2024-02-%02dT08:30:00Z"}}`,
		i, i, i, i, 50 + i % 900, sale, currencies[i % 3], 100 + i, i % 7, stock, i % 2 == 0, i % 28 + 1)
}

@(private = "file")
order_row :: proc(i: int, spoil: bool) -> string {
	discount := i % 101 if !spoil else 150
	statuses := [?]string{"draft", "placed", "paid", "shipped"}
	return fmt.aprintf(`{{"id":%d,"org_id":"6f1c2d3e-4a5b-4c6d-8e9f-%012d","user_id":%d,"invoice_no":%d,"status":"%s","total":%d.25,"discount_pct":%d,"notes":null,"shipping_country":"PL","placed_at":"2024-04-01T12:00:00Z","paid_at":null}}`,
		i, i % 97, i % 500, 1000 + i, statuses[i % 4], i * 3, discount)
}

main :: proc() {
	compiles := [?]struct {
		name:  string,
		text:  proc() -> string,
		table: string,
	}{
		{"pg_app", proc() -> string { return PG_PREAMBLE + PG_TABLES + PG_POSTAMBLE }, "app.orders"},
		{"pg_first", proc() -> string { return PG_PREAMBLE + PG_TABLES + PG_POSTAMBLE }, ""},
		{"mysql_dump", mysql_dump, "customers"},
		{"wide", wide_table, ""},
		{"many_tables", many_tables, "t399"},
		{"checks", checks_table, ""},
	}
	for c in compiles {
		if !bench.selected(fmt.tprintf("desc_%s", c.name), fmt.tprintf("plan_%s", c.name)) { continue }
		data := new(Compile_Case)
		data^ = {src = transmute([]u8)c.text(), table = c.table}
		d, err := ddl.compile_description(data.src, {table_name = data.table})
		if err.kind != .None { fail("%s: %v %q at %d:%d", c.name, err.kind, err.message, err.line, err.col) }
		rules.description_destroy(&d)
		bench.run_with(fmt.aprintf("desc_%s", c.name), len(data.src), data, bench_desc)
		bench.run_with(fmt.aprintf("plan_%s", c.name), len(data.src), data, bench_plan)
	}
	tables := [?]struct {
		name:  string,
		table: string,
		row:   proc(i: int, spoil: bool) -> string,
	}{
		{"users", "app.users", user_row},
		{"products", "app.products", product_row},
		{"orders", "app.orders", order_row},
	}
	for tb in tables {
		names := [4]string{fmt.aprintf("rows_%s_stream", tb.name), fmt.aprintf("rows_%s_first", tb.name), fmt.aprintf("rows_%s_errors", tb.name), fmt.aprintf("rows_%s_doc", tb.name)}
		if !bench.selected(..names[:]) { continue }
		r := rows_load(tb.table, tb.row)
		bench.run_with(names[0], r.bytes, r, rows_stream)
		bench.run_with(names[1], r.bytes, r, rows_first)
		bench.run_with(names[2], r.bytes, r, rows_errors)
		bench.run_with(names[3], r.bytes, r, rows_doc)
	}
}
