package msgpack_deep

import "core:testing"
import "stury:formats/msgpack"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"

// Small-stack thread tests proving zero native recursion across 100,000 nested containers
// inside a 1 MiB stack (`validate`, `build`, `scan`, `unmarshal`, and `deep_read`).

read_nested :: proc(read: int, text: []u8) -> bool {
	return testkit.deep_read_binary_nested(read, msgpack.reads(.Compact), msgpack.as(.Compact), text, proc(src: []u8, v: ^testkit.Value, opts: tape.Options) -> bool {
		return msgpack.unmarshal(src, v, opts = opts) == nil
	})
}

@(test)
reads_run_in_the_stack_they_state :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	testkit.expect_nested_bytes_on_thread(t, hook.READ_STACK + testkit.THREAD_START, 4 * msgpack.WALK_LEVELS, 0x91, read_nested)
}

@(test)
reads_nest_100000_levels_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	testkit.expect_nested_bytes_on_thread(t, 1 << 20, 100_000, 0x91, read_nested)
}
