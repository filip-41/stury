package cbor_deep

import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"

// Reads the nested text via `deep_core_read` plus `cbor.unmarshal`.
read_nested :: proc(read: int, text: []u8) -> bool {
	return testkit.deep_read_binary_nested(read, cbor.reads(.Cbor), cbor.as(.Cbor), text, proc(src: []u8, v: ^testkit.Value, opts: tape.Options) -> bool {
		return cbor.unmarshal(src, v, opts = opts) == nil
	})
}

// Each read runs on a thread with the stack it states, over an item nesting past the frame's levels.
@(test)
reads_run_in_the_stack_they_state :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	testkit.expect_nested_bytes_on_thread(t, hook.READ_STACK + testkit.THREAD_START, 4 * cbor.WALK_LEVELS, 0x81, read_nested)
}

// A thread of one MiB reads an item of 100,000 levels, which the levels past the frame take from the allocator and not
// from the stack. The makefile runs it at every optimization level, as a frame's size depends on it.
@(test)
reads_nest_100000_levels_in_one_mib :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	testkit.expect_nested_bytes_on_thread(t, 1 << 20, 100_000, 0x81, read_nested)
}
