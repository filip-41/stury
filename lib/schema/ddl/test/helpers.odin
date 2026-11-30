package ddl_test

import "core:fmt"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:test/mock"

must_compile :: proc(t: ^testing.T, sql: string, opts := ddl.Compile_Options{}, loc := #caller_location) -> ^ddl.Compiled {
	c, err := ddl.compile_ddl(transmute([]u8)sql, opts)
	if err.kind != .None {
		msg := fmt.tprintf("compile_ddl: %v at %d:%d: %q (table %q, column %q)", err.kind, err.line, err.col, err.message, err.table, err.column)
		ddl.error_destroy(&err)
		testing.fail_now(t, msg, loc)
	}
	return c
}

// The error `compile_ddl` gives for `sql`, which must not compile.
compile_error :: proc(t: ^testing.T, sql: string, opts := ddl.Compile_Options{}, loc := #caller_location) -> ddl.Error {
	c, err := ddl.compile_ddl(transmute([]u8)sql, opts)
	if c != nil {
		testing.expectf(t, false, "compile_ddl of %q succeeded", sql, loc = loc)
		ddl.destroy(c)
	}
	return err
}

// Expects `row`, a mock text as `format` reads it, to be judged `want` streamed and as a built document.
expect_row :: proc(t: ^testing.T, c: ^ddl.Compiled, row: string, want: bool, format: ^tape.Format = nil, loc := #caller_location) {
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
