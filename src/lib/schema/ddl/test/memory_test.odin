// Tests of a compile under failing and poisoning allocators, and of one compiled table checked from several threads.
package ddl_test

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:thread"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
TASKS :: `
CREATE TYPE state_t AS ENUM ('new', 'done');
CREATE TABLE tasks (
	id UUID PRIMARY KEY,
	title VARCHAR(64) NOT NULL CHECK (LENGTH(title) >= 1 AND title <> ''),
	priority SMALLINT NOT NULL DEFAULT 1 CHECK (priority BETWEEN 1 AND 5),
	score NUMERIC(8, 2) CHECK (score < 0 OR score > 10),
	code INT NOT NULL CHECK (NOT (code IN (0, -1))),
	tag TEXT CHECK (tag LIKE 't_%'),
	state state_t NOT NULL DEFAULT 'new',
	owner TEXT,
	CHECK (state = 'done' OR owner IS NOT NULL),
	FOREIGN KEY (owner) REFERENCES users(name)
);
`

@(test)
test_compile_survives_each_failed_allocation :: proc(t: ^testing.T) {
	util.deadline(t)
	Ctx :: struct { src: []u8, other_errors: int }
	LIMIT :: 5000
	ctx := Ctx{src = transmute([]u8)string(TASKS)}
	for read in ([2]proc(data: rawptr, a: runtime.Allocator){
		proc(data: rawptr, a: runtime.Allocator) {
			p := (^Ctx)(data)
			c, err := compile(p.src, {as_array = true}, a)
			p.other_errors += int(err.kind != .None && err.kind != .No_Memory)
			ddl.error_destroy(&err)
			destroy(c)
		},
		proc(data: rawptr, a: runtime.Allocator) {
			p := (^Ctx)(data)
			d, err := ddl.compile_description(p.src, {}, a)
			p.other_errors += int(err.kind != .None && err.kind != .No_Memory)
			ddl.error_destroy(&err)
			rules.description_destroy(&d)
		},
	}) {
		sweep := util.sweep_failures(read, &ctx, limit = LIMIT)
		testing.expectf(t, sweep.bad == 0, "%d runs leaked or freed twice, the first at %d (%d runs, %d refused)", sweep.bad, sweep.first_bad, sweep.runs, sweep.refused)
		testing.expect(t, sweep.runs > 10 && sweep.runs < LIMIT)
	}
	testing.expect_value(t, ctx.other_errors, 0)
}

// A compile under an allocator that moves and poisons every block it outgrows reads nothing it moved, here over a table
// whose nullable `OR` checks grow the node list many times.
@(test)
test_compile_reads_no_moved_list :: proc(t: ^testing.T) {
	util.deadline(t)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "CREATE TABLE wide (\n")
	for i in 0 ..< 40 {
		fmt.sbprintf(&b, "%s  c%d INT CHECK (c%d < 0 OR c%d > 10)", ",\n" if i > 0 else "", i, i, i)
	}
	strings.write_string(&b, "\n);")
	for sql in ([?]string{strings.to_string(b), TASKS}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		p := util.Poisoning{backing = mem.tracking_allocator(&track)}
		c, err := compile(transmute([]u8)sql, {}, util.poisoning_allocator(&p))
		testing.expect_value(t, err.kind, ddl.Error_Kind.None)
		if sql == TASKS {
			expect_row(t, c, `{"id":"550e8400-e29b-41d4-a716-446655440000","title":"x","code":1,"state":"done"}`, true)
			expect_row(t, c, `{"id":"550e8400-e29b-41d4-a716-446655440000","title":"x","code":0,"state":"done"}`, false)
		} else {
			expect_row(t, c, `{"c0": null, "c39": 20}`, true)
			expect_row(t, c, `{"c0": 5}`, false)
		}
		destroy(c)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

// One compiled table checked from several threads at once, whose `LIKE` automaton the first search builds.
@(test)
test_compiled_table_shared_by_threads :: proc(t: ^testing.T) {
	util.deadline(t)
	c := must_compile(t, TASKS)
	defer destroy(c)

	Worker :: struct {
		c:  ^Compiled,
		ok: bool,
	}
	work :: proc(th: ^thread.Thread) {
		w := (^Worker)(th.data)
		w.ok = true
		for i in 0 ..< 100 {
			good := fmt.tprintf(`{{"id":"550e8400-e29b-41d4-a716-446655440000","title":"t%d","code":%d,"tag":"tx%d","state":"new","owner":"o"}}`, i, i + 1, i)
			bad := fmt.tprintf(`{{"id":"550e8400-e29b-41d4-a716-446655440000","title":"t%d","code":%d,"tag":"x%d","state":"new","owner":"o"}}`, i, i + 1, i)
			for row, want in ([2]string{bad, good}) {
				r := mock.check_text(row, &w.c.plan)
				if r.valid != (want == 1) { w.ok = false }
				check.result_destroy(&r)
				doc, berr := mock.build_text(row)
				rd := check.check_document(&doc, &w.c.plan)
				if berr != nil || rd.valid != (want == 1) { w.ok = false }
				check.result_destroy(&rd)
				tape.destroy(&doc)
			}
			free_all(context.temp_allocator)
		}
	}
	N :: 4
	workers: [N]Worker
	threads: [N]^thread.Thread
	for i in 0 ..< N {
		workers[i] = {c = c}
		threads[i] = thread.create(work)
		threads[i].data = &workers[i]
		thread.start(threads[i])
	}
	for i in 0 ..< N {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expectf(t, workers[i].ok, "worker %d", i)
	}
}

@(test)
test_compile_with_nil_allocator :: proc(t: ^testing.T) {
	util.deadline(t)
	meta: ddl.Table_Meta
	d, err := ddl.compile_description(transmute([]u8)string(TASKS), {as_array = true}, mem.nil_allocator(), &meta)
	testing.expect_value(t, err.kind, ddl.Error_Kind.No_Memory)
	ddl.error_destroy(&err)
	ddl.table_meta_destroy(&meta)
	rules.description_destroy(&d)

	d2, err2 := ddl.compile_description(transmute([]u8)string("CREATE TABLE t (x INT);"), {table_name = "missing"}, mem.nil_allocator())
	testing.expect_value(t, err2.kind, ddl.Error_Kind.No_Memory)
	ddl.error_destroy(&err2)
	rules.description_destroy(&d2)
}
