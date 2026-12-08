#+build darwin, linux, freebsd, openbsd, netbsd
package css_test

import "base:runtime"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/css"
import "stury:testkit/util"

@(private = "file")
DEPTH :: 100_000

@(private = "file")
SANITIZER_STACK :: uint(32 * 1024) when ODIN_SANITIZER_FLAGS != {} else uint(0)

@(private = "file")
nested_markup :: proc() -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for _ in 0 ..< DEPTH - 1 {
		strings.write_string(&b, "<a>")
	}
	strings.write_string(&b, "<a/>")
	for _ in 0 ..< DEPTH - 1 {
		strings.write_string(&b, "</a>")
	}
	return strings.to_string(b)
}

@(private = "file")
Deep_Job :: struct {
	ctx:  runtime.Context,
	doc:  ^tape.Document,
	read: int,
	ok:   bool,
}

@(private = "file")
run_deep_job :: proc "c" (raw: rawptr) -> rawptr {
	job := (^Deep_Job)(raw)
	context = job.ctx
	selectors := [?]string{
		"a a:empty",
		"a > a:empty",
		"a:empty",
		"a:last-child:empty",
		"a:not(a a):first-child",
		"a:nth-last-of-type(1):empty",
	}
	sel, serr := css.compile(selectors[job.read])
	if serr != nil {
		return nil
	}
	defer css.destroy(&sel)
	found, err := css.select(job.doc, tape.ROOT, &sel, MOCK_OPTIONS)
	if err != nil {
		return nil
	}
	defer css.destroy_found(&found)
	if job.read == 4 {
		job.ok = len(found.matches) == 1 && len(css.steps_of(&found, found.matches[0])) == 1
	} else {
		job.ok = len(found.matches) == 1 && len(css.steps_of(&found, found.matches[0])) == DEPTH
	}
	return nil
}

@(test)
a_deep_document_costs_no_native_stack :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	md := mock_parse(nested_markup())
	defer mock_doc_destroy(&md)

	size := uint(128 * 1024) + SANITIZER_STACK
	if least := posix.sysconf(._THREAD_STACK_MIN); least > 0 {
		size = max(size, uint(least))
	}
	attr: posix.pthread_attr_t
	posix.pthread_attr_init(&attr)
	defer posix.pthread_attr_destroy(&attr)
	testing.expect_value(t, posix.pthread_attr_setstacksize(&attr, size), posix.Errno.NONE)

	for read in 0 ..< 6 {
		job := Deep_Job{ctx = context, doc = &md.doc, read = read}
		thread: posix.pthread_t
		testing.expect_value(t, posix.pthread_create(&thread, &attr, run_deep_job, &job), posix.Errno.NONE)
		posix.pthread_join(thread, nil)
		testing.expectf(t, job.ok, "read %d nested elements stack %d", read, size)
	}
}

@(private = "file")
run_max_compounds_job :: proc "c" (raw: rawptr) -> rawptr {
	job := (^Deep_Job)(raw)
	context = job.ctx
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	for _ in 0 ..< css.MAX_COMPOUNDS - 1 {
		strings.write_string(&b, "a ")
	}
	strings.write_byte(&b, 'b')
	sel, serr := css.compile(strings.to_string(b))
	if serr != nil {
		return nil
	}
	defer css.destroy(&sel)
	found, err := css.select(job.doc, tape.ROOT, &sel, {no_paths = true})
	if err != nil {
		return nil
	}
	defer css.destroy_found(&found)
	job.ok = len(found.matches) == 1
	return nil
}

@(test)
max_compounds_selector_fits_small_stack :: proc(t: ^testing.T) {
	util.deadline(t)
	defer free_all(context.temp_allocator)
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for _ in 0 ..< css.MAX_COMPOUNDS - 1 {
		strings.write_string(&b, "<a>")
	}
	strings.write_string(&b, "<b/>")
	for _ in 0 ..< css.MAX_COMPOUNDS - 1 {
		strings.write_string(&b, "</a>")
	}
	md := mock_parse(strings.to_string(b))
	defer mock_doc_destroy(&md)

	size := uint(128 * 1024) + SANITIZER_STACK
	if least := posix.sysconf(._THREAD_STACK_MIN); least > 0 {
		size = max(size, uint(least))
	}
	attr: posix.pthread_attr_t
	posix.pthread_attr_init(&attr)
	defer posix.pthread_attr_destroy(&attr)
	testing.expect_value(t, posix.pthread_attr_setstacksize(&attr, size), posix.Errno.NONE)

	job := Deep_Job{ctx = context, doc = &md.doc}
	thread: posix.pthread_t
	testing.expect_value(t, posix.pthread_create(&thread, &attr, run_max_compounds_job, &job), posix.Errno.NONE)
	posix.pthread_join(thread, nil)
	testing.expectf(t, job.ok, "MAX_COMPOUNDS selector on %d-byte stack", size)
}
