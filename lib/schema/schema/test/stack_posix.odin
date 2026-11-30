#+build darwin, linux, freebsd, openbsd, netbsd
// `infer_document`, `write_schema`, `read` and `compare` on deep documents inside a 1 MiB
// thread stack. The mock text reads by recursion, so each document is built on the test's own thread and only the
// schema work runs on the small stack.
package schema_test

import "base:runtime"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:test/mock"
import "stury:test/util"

@(private = "file")
STACK :: uint(1 << 20)

@(private = "file")
SANITIZER_STACK :: uint(32 * 1024) when ODIN_SANITIZER_FLAGS != {} else uint(0)

@(private = "file")
Stack_Job :: struct {
	ctx: runtime.Context,
	run: proc(doc: ^tape.Document) -> bool,
	doc: ^tape.Document,
	ok:  bool,
}

@(private = "file")
stack_job :: proc "c" (arg: rawptr) -> rawptr {
	job := (^Stack_Job)(arg)
	context = job.ctx
	job.ok = job.run(job.doc)
	return nil
}

// Runs `run(doc)` on a thread of `STACK` bytes and expects it to give true.
@(private = "file")
expect_on_thread :: proc(t: ^testing.T, doc: ^tape.Document, what: string, run: proc(doc: ^tape.Document) -> bool, loc := #caller_location) {
	size := STACK + SANITIZER_STACK
	if least := posix.sysconf(._THREAD_STACK_MIN); least > 0 {
		size = max(size, uint(least))
	}
	attr: posix.pthread_attr_t
	posix.pthread_attr_init(&attr)
	defer posix.pthread_attr_destroy(&attr)
	testing.expect_value(t, posix.pthread_attr_setstacksize(&attr, size), posix.Errno.NONE, loc = loc)
	job := Stack_Job{context, run, doc, false}
	thread: posix.pthread_t
	testing.expect_value(t, posix.pthread_create(&thread, &attr, stack_job, &job), posix.Errno.NONE, loc = loc)
	posix.pthread_join(thread, nil)
	testing.expectf(t, job.ok, "%s stack %d", what, size, loc = loc)
}

@(private = "file")
run_deep_infer :: proc(doc: ^tape.Document) -> bool {
	inf := schema.Inferred{ranges = true}
	defer schema.inferred_destroy(&inf)
	if schema.infer_document(&inf, doc) != .None {
		return false
	}
	desc, ierr := schema.inferred(&inf)
	if ierr != .None {
		return false
	}
	defer rules.description_destroy(&desc)
	return len(desc.nodes) == 10_001
}

@(test)
infer_10000_levels_in_one_mib_stack :: proc(t: ^testing.T) {
	util.deadline(t)
	DEPTH :: 10_000
	// Nested arrays
	ba := strings.builder_make(0, DEPTH * 2 + 4)
	defer strings.builder_destroy(&ba)
	for _ in 0 ..< DEPTH {
		strings.write_byte(&ba, '[')
	}
	strings.write_byte(&ba, '1')
	for _ in 0 ..< DEPTH {
		strings.write_byte(&ba, ']')
	}
	arrays := built(t, strings.to_string(ba), nil, {budget = {depth = 10_016}})
	defer tape.destroy_document(&arrays)
	expect_on_thread(t, &arrays, "infer 10k arrays", run_deep_infer)

	// Nested objects
	bo := strings.builder_make(0, DEPTH * 6 + 4)
	defer strings.builder_destroy(&bo)
	for _ in 0 ..< DEPTH {
		strings.write_string(&bo, `{"k":`)
	}
	strings.write_byte(&bo, '1')
	for _ in 0 ..< DEPTH {
		strings.write_byte(&bo, '}')
	}
	objects := built(t, strings.to_string(bo), nil, {budget = {depth = 10_016}})
	defer tape.destroy_document(&objects)
	expect_on_thread(t, &objects, "infer 10k objects", run_deep_infer)
}

@(private = "file")
deep_schema :: proc(t: ^testing.T, b: ^strings.Builder) -> tape.Document {
	DEPTH :: 2_000
	for _ in 0 ..< DEPTH {
		strings.write_string(b, `{"type":"object","properties":{"a":`)
	}
	strings.write_string(b, `{"type":"integer"}`)
	for _ in 0 ..< DEPTH {
		strings.write_string(b, `}}`)
	}
	return built(t, strings.to_string(b^), nil, {budget = {depth = 5000}})
}

@(private = "file")
run_deep_write :: proc(doc: ^tape.Document) -> bool {
	converted, werr := schema.convert_to_2020_12(doc)
	if werr.kind != .None {
		schema.error_destroy(&werr)
		return false
	}
	defer tape.destroy_document(&converted)
	text := mock.text_of(&converted)
	defer delete(text)
	return len(text) > 20_000
}

@(test)
write_schema_deep_2000_levels_in_one_mib_stack :: proc(t: ^testing.T) {
	util.deadline(t)
	b := strings.builder_make(0, 2_000 * 36 + 32)
	defer strings.builder_destroy(&b)
	doc := deep_schema(t, &b)
	defer tape.destroy_document(&doc)
	expect_on_thread(t, &doc, "write_schema 2k deep", run_deep_write)
}

@(private = "file")
run_deep_compare :: proc(doc: ^tape.Document) -> bool {
	res: schema.Resolver
	defer schema.resolver_destroy(&res)
	d, rerr := schema.read(doc, tape.ROOT, &res)
	if rerr.kind != .None {
		schema.error_destroy(&rerr)
		return false
	}
	defer rules.description_destroy(&d)

	cmp, cerr := schema.compare(&d, &d)
	if cerr != .None {
		return false
	}
	defer schema.comparison_destroy(&cmp)
	return cmp.old_in_new.verdict == .Yes && cmp.new_in_old.verdict == .Yes && len(cmp.changes) == 0
}

@(test)
compare_deep_2000_levels_in_one_mib_stack :: proc(t: ^testing.T) {
	util.deadline(t)
	b := strings.builder_make(0, 2_000 * 36 + 32)
	defer strings.builder_destroy(&b)
	doc := deep_schema(t, &b)
	defer tape.destroy_document(&doc)
	expect_on_thread(t, &doc, "compare 2k deep", run_deep_compare)
}
