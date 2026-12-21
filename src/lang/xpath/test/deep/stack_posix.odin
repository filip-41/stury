package xpath_deep

import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lang/xpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

// Verify deep compile & eval stay safely inside a 1 MiB thread stack (G122-F01).
// ASan adds per-frame redzone overhead to recursive-descent calls, so scale the stack under sanitizers.
@(private = "file")
TEST_STACK :: uint(4 << 20) when ODIN_SANITIZER_FLAGS != {} else uint(1 << 20)

@(test)
xpath_depth_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_reads_on_thread(t, TEST_STACK, 3, nil, "xpath_deep", proc(shape: int, _: []u8) -> bool {
		defer free_all(context.temp_allocator)
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		DEPTH :: 191
		switch shape {
		case 0:
			strings.write_bytes(&b, testkit.deep_nested_wrapped(DEPTH, "(", "1", ")"))
		case 1:
			for _ in 0 ..< DEPTH { strings.write_string(&b, "a[") }
			strings.write_string(&b, "1")
			for _ in 0 ..< DEPTH { strings.write_byte(&b, ']') }
		case 2:
			strings.write_byte(&b, '1')
			for _ in 0 ..< DEPTH - 1 { strings.write_string(&b, "+1") }
		}
		doc, derr := xml.build(transmute([]u8)string(`<r/>`))
		if derr != nil { return false }
		defer tape.destroy(&doc)
		prog, cerr := xpath.compile(strings.to_string(b))
		if cerr.kind != .None { return false }
		defer xpath.destroy_program(prog)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		end, _ := xpath.eval(prog, &h, &doc, nil, tape.ROOT, nil, nil)
		return end == .Done
	})
}
