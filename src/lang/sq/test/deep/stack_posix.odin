#+build darwin, linux, freebsd, openbsd, netbsd
package sq_deep

import "core:strings"
import "core:testing"
import "stury:lang/sq"
import "stury:testkit"

// Deep 40k-link postfix chains and lvalue chains must return a clean .Depth error
// without overflowing a 1 MiB pthread stack.
@(test)
deep_postfix_chain_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	LINKS :: 40_000
	testkit.expect_reads_on_thread(t, 1 << 20, 3, nil, "sq_deep", proc(shape: int, _: []u8) -> bool {
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		switch shape {
		case 0:
			strings.write_string(&b, "input")
			for _ in 0 ..< LINKS { strings.write_string(&b, ".a") }
		case 1:
			strings.write_string(&b, "shape S { a: S? }; input: S; input")
			for _ in 0 ..< LINKS { strings.write_string(&b, ".a") }
		case 2:
			strings.write_string(&b, "update { set input")
			for _ in 0 ..< LINKS { strings.write_string(&b, ".a") }
			strings.write_string(&b, " = 1 }")
		}
		prog, errs := sq.compile(strings.to_string(b), {}, context.allocator)
		defer sq.destroy_errors(errs, context.allocator)
		defer sq.destroy_program(prog)
		return prog == nil && len(errs) > 0 && errs[0].kind == .Depth
	})
}
