// Tests that a compile grows linearly with the table: its columns, the checks naming them, and the enum types they use.
package ddl_test

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:test/util"

// A compile of `make(n)` costs under this many times one of `make(n / 4)`.
@(private = "file")
GROWTH_LIMIT :: 8

// The least of three compiles of `sql`, in the thread's retired instructions where the machine counts them, else in
// nanoseconds.
@(private = "file")
compile_cost :: proc(t: ^testing.T, sql: string) -> (best: u64) {
	for i in 0 ..< 3 {
		start, counted := util.thread_instructions()
		tick := time.tick_now()
		d, err := ddl.compile_description(transmute([]u8)sql)
		end, _ := util.thread_instructions()
		cost := end - start if counted else u64(time.tick_since(tick))
		rules.description_destroy(&d)
		testing.expectf(t, err.kind == .None, "compile failed: %v %q", err.kind, err.message)
		ddl.error_destroy(&err)
		if i == 0 || cost < best { best = cost }
	}
	return
}

@(private = "file")
expect_linear :: proc(t: ^testing.T, make: proc(n: int) -> string, n: int, loc := #caller_location) {
	small, large := make(n / 4), make(n)
	defer delete(small)
	defer delete(large)
	c_small, c_large := compile_cost(t, small), compile_cost(t, large)
	testing.expectf(t, c_large < GROWTH_LIMIT * max(c_small, 1000), "compile cost %d at %d and %d at %d", c_small, n / 4, c_large, n, loc = loc)
}

@(test)
test_compile_grows_linearly :: proc(t: ^testing.T) {
	util.deadline(t)
	expect_linear(t, proc(n: int) -> string {
		sb := strings.builder_make()
		strings.write_string(&sb, "CREATE TABLE w (id INT")
		for i in 0 ..< n { fmt.sbprintf(&sb, ", Column_%d INT", i) }
		fmt.sbprintf(&sb, ", PRIMARY KEY (column_%d)", n - 1)
		for i in 0 ..< n / 4 { fmt.sbprintf(&sb, ", CHECK (COLUMN_%d > 0)", i * 3) }
		strings.write_string(&sb, ");")
		return strings.to_string(sb)
	}, 8000)
	expect_linear(t, proc(n: int) -> string {
		sb := strings.builder_make()
		for i in 0 ..< n { fmt.sbprintf(&sb, "CREATE TYPE s.e%d AS ENUM ('a');\n", i) }
		strings.write_string(&sb, "CREATE TABLE t (id INT")
		for i in 0 ..< n { fmt.sbprintf(&sb, ", c%d %se%d", i, "s." if i % 2 == 0 else "", i) }
		strings.write_string(&sb, ");")
		return strings.to_string(sb)
	}, 4000)
}
