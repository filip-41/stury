package ddl_test

import "base:runtime"
import "core:fmt"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:testkit/mock"

// A table compiled as a user compiles it: its description from ddl, its plan from check.
Compiled :: struct {
	description: rules.Description,
	plan:        check.Plan,
	allocator:   runtime.Allocator,
}

sql_ext :: proc(c: ^Compiled) -> rules.Sql_Table_Ext {
	ext, _ := c.description.ext.(rules.Sql_Table_Ext)
	return ext
}

compile :: proc(src: []u8, opts := ddl.Compile_Options{}, allocator := context.allocator) -> (^Compiled, ddl.Error) {
	c, aerr := new(Compiled, allocator)
	if aerr != nil {
		return nil, {kind = .No_Memory}
	}
	c.allocator = allocator
	err: ddl.Error
	if c.description, err = ddl.compile_description(src, opts, allocator); err.kind != .None {
		free(c, allocator)
		return nil, err
	}
	plan, cerr := check.compile(&c.description, allocator)
	if cerr.kind != .None {
		destroy(c)
		return nil, {kind = .No_Memory if cerr.kind == .No_Memory else .Bad_Check, message = cerr.keyword}
	}
	c.plan = plan
	return c, {}
}

destroy :: proc(c: ^Compiled) {
	if c == nil {
		return
	}
	check.plan_destroy(&c.plan)
	rules.description_destroy(&c.description)
	free(c, c.allocator)
}

must_compile :: proc(t: ^testing.T, sql: string, opts := ddl.Compile_Options{}, loc := #caller_location) -> ^Compiled {
	c, err := compile(transmute([]u8)sql, opts)
	if err.kind != .None {
		msg := fmt.tprintf("compile: %v at %d:%d: %q (table %q, column %q)", err.kind, err.line, err.col, err.message, err.table, err.column)
		ddl.error_destroy(&err)
		testing.fail_now(t, msg, loc)
	}
	return c
}

// The error `compile` gives for `sql`, which must not compile.
compile_error :: proc(t: ^testing.T, sql: string, opts := ddl.Compile_Options{}, loc := #caller_location) -> ddl.Error {
	c, err := compile(transmute([]u8)sql, opts)
	if c != nil {
		testing.expectf(t, false, "compile of %q succeeded", sql, loc = loc)
		destroy(c)
	}
	return err
}

// Expects `row`, a mock text as `format` reads it, to be judged `want` streamed and as a built document.
expect_row :: proc(t: ^testing.T, c: ^Compiled, row: string, want: bool, format: ^tape.Format = nil, loc := #caller_location) {
	r := mock.check_text(row, &c.plan, format)
	testing.expectf(t, r.valid == want, "stream %s: valid=%v (%v), want %v", row, r.valid, r.err.kind, want, loc = loc)
	check.result_destroy(&r)
	doc, berr := mock.build_text(row, format)
	if !testing.expectf(t, berr == nil, "build of %s: %v", row, berr, loc = loc) {
		return
	}
	defer tape.destroy(&doc)
	rd := check.check_document(&doc, &c.plan)
	defer check.result_destroy(&rd)
	testing.expectf(t, rd.valid == want, "document %s: valid=%v (%v), want %v", row, rd.valid, rd.err.kind, want, loc = loc)
}
