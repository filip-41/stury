// Regression tests for Wave 4 OOM / `mem.nil_allocator()` guards, container layout/dedup paths,
// and direct coverage of token writer `json.put` / `json.writer_drop`.
package json_tests

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import "stury:testkit"

@(test)
token_writer_put_and_drop :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string(`{"a":[1,true,null],"b":{"nested":"ok"}}`)
	doc, berr := json.build(src)
	defer tape.destroy(&doc)
	testing.expect_value(t, berr, nil)

	// Buffer writer: `json.put` whole root and subnode inside a wrapper object.
	w: json.Writer
	testing.expect_value(t, json.writer_start(&w), nil)
	testing.expect_value(t, json.token(&w, .Object), nil)
	testing.expect_value(t, json.token(&w, .Key, "whole"), nil)
	testing.expect_value(t, json.put(&w, &doc), nil)
	testing.expect_value(t, json.token(&w, .Key, "sub"), nil)
	r := tape.Reader{&doc, nil}
	sub, p := tape.member(r, tape.ROOT, "b")
	testing.expect_value(t, p, tape.Presence.Found)
	testing.expect_value(t, json.put(&w, &doc, sub), nil)
	testing.expect_value(t, json.token(&w, .Close), nil)
	text, err := json.writer_end(&w)
	defer delete(text)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(text), `{"whole":{"a":[1,true,null],"b":{"nested":"ok"}},"sub":{"nested":"ok"}}`)

	// Sink writer: `json.put` into a strings.Builder sink.
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	sw: json.Writer
	testing.expect_value(t, json.writer_start(&sw, {indent = 2}, strings.to_writer(&sb)), nil)
	testing.expect_value(t, json.put(&sw, &doc, sub), nil)
	_, serr := json.writer_end(&sw)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, strings.to_string(sb), "{\n  \"nested\": \"ok\"\n}")

	// `json.writer_drop` aborts mid-stream cleanly with zero leaks.
	dw: json.Writer
	testing.expect_value(t, json.writer_start(&dw), nil)
	testing.expect_value(t, json.token(&dw, .Object), nil)
	testing.expect_value(t, json.token(&dw, .Key, "aborted"), nil)
	testing.expect_value(t, json.token(&dw, .Array), nil)
	json.writer_drop(&dw)
}

@(test)
pieces_nil_allocator_no_crash :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Opening a container with `Pieces{allocator = mem.nil_allocator()}` hits `piece_open_grow`.
	{
		p := tape.Pieces{allocator = mem.nil_allocator(), more = true}
		defer tape.destroy(&p)
		err := json.validate(transmute([]u8)string(`[1, 2`), .Json, {pieces = &p}, mem.nil_allocator())
		testing.expect(t, err == runtime.Allocator_Error.Out_Of_Memory)
	}

	// 2. JSONC comment run cut across a piece boundary with `mem.nil_allocator()` hits `s.comments` append.
	{
		p := tape.Pieces{allocator = mem.nil_allocator(), more = true}
		defer tape.destroy(&p)
		doc, err := json.build(transmute([]u8)string(`/* c1 */ /* c2`), .Jsonc, {pieces = &p})
		defer tape.destroy(&doc)
		testing.expect(t, err == runtime.Allocator_Error.Out_Of_Memory)
	}
}

@(test)
write_rows_facts_nil_allocator_no_crash :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string("{\n  // foot comment\n  \"a\": 1\n  // inside foot\n}\n")
	doc, berr := json.build(src, .Jsonc)
	defer tape.destroy(&doc)
	testing.expect_value(t, berr, nil)

	// Sink writer with `mem.nil_allocator()` must fail cleanly with OOM without corrupting `f.frames`.
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	_, werr := json.write_to(strings.to_writer(&sb), &doc, .Jsonc, {indent = 2}, mem.nil_allocator())
	testing.expect(t, werr != nil)
}

@(test)
model_dump_nil_allocator_and_oom_scratch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Item :: struct {
		name:  string,
		count: i64,
		extra: map[string]i32 `stury:",unknown"`,
	}
	m, cerr := model.compile(nil, Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	extra := make(map[string]i32)
	defer delete(extra)
	extra["k1"] = 1
	extra["k2"] = 2
	v := Item{name = "hello", count = 42, extra = extra}

	// `mem.nil_allocator()` must return clean OOM and clear `oom_scratch` on return.
	text, err := json.dump(&m, &v, {}, {}, nil, mem.nil_allocator())
	testing.expect(t, text == nil)
	testing.expect(t, err == runtime.Allocator_Error.Out_Of_Memory)
}

@(test)
parallel_nil_scratch_falls_back_cleanly :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a payload larger than `tape.PARALLEL_FROM` so parallel paths engage,
	// then pass `scratch = mem.nil_allocator()` to verify clean fallback to single-thread.
	sb: strings.Builder
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 8000 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		strings.write_string(&sb, `{"id":12345,"name":"alpha","ok":true}`)
	}
	strings.write_byte(&sb, ']')
	payload := transmute([]u8)strings.to_string(sb)

	pool: host.Pool
	if host.pool_init(&pool, 2) != nil {
		return
	}
	defer host.pool_destroy(&pool)

	verr := json.validate(payload, .Json, {runner = &pool.runner, scratch = mem.nil_allocator()})
	testing.expect_value(t, verr, nil)

	doc, berr := json.build(payload, .Json, {runner = &pool.runner, scratch = mem.nil_allocator()})
	defer tape.destroy(&doc)
	testing.expect_value(t, berr, nil)
	testing.expect(t, len(doc.nodes) > 0)
}

@(test)
edit_layout_and_dups_oom_and_tail_insert :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multiline tail insert after inline comment (exercises deduplicated `append_json_tail_multiline`).
	{
		src := transmute([]u8)string("{\n  \"a\": 1 // keep\n}\n")
		doc, berr := json.build(src, .Jsonc)
		defer tape.destroy(&doc)
		testing.expect_value(t, berr, nil)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc), nil)
		defer json.edit_destroy(&ov)

		_, serr := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(t, serr, nil)

		res, cerr := json.commit(&ov, .Jsonc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "{\n  \"a\": 1, // keep\n  \"b\": 2\n}\n")
	}

	// 2. Empty multiline container insert under OOM fails cleanly without corrupting layout.
	{
		Fail_After :: struct {
			backing: runtime.Allocator,
			left:    int,
		}
		fail_proc :: proc(
			data: rawptr,
			mode: runtime.Allocator_Mode,
			size, alignment: int,
			old_memory: rawptr,
			old_size: int,
			location := #caller_location,
		) -> ([]byte, runtime.Allocator_Error) {
			f := (^Fail_After)(data)
			if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
				if f.left <= 0 {
					return nil, .Out_Of_Memory
				}
				f.left -= 1
			}
			return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
		}

		src := transmute([]u8)string("{\n}\n")
		doc, berr := json.build(src)
		defer tape.destroy(&doc)
		testing.expect_value(t, berr, nil)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc), nil)
		defer json.edit_destroy(&ov)

		_, serr := edit.set_path(&ov, {tape.Name("k")}, edit.val_int(7))
		testing.expect_value(t, serr, nil)

		for limit in 0 ..= 6 {
			fa := Fail_After{backing = context.allocator, left = limit}
			alloc := runtime.Allocator{procedure = fail_proc, data = &fa}
			res, cerr := json.commit(&ov, .Json, {}, alloc)
			if cerr == nil {
				edit.destroy_commit_result(&res)
				break
			}
			testing.expect(t, res.bytes == nil)
			testing.expect(t, cerr == runtime.Allocator_Error.Out_Of_Memory)
		}
	}
}
