// Platform-independent small-stack read helpers for deep-nesting tests.
package testkit

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// The stack a thread spends before its first read, on its start and the job's call.
THREAD_START :: 16 * 1024

// The stack a sanitizer's build adds to a read's, whose frames keep a slot and a redzone for each local of the procs
// they inline, which the reads' stated stack does not count.
@(private)
SANITIZER_STACK :: 32 * 1024 when ODIN_SANITIZER_FLAGS != {} else 0

Stack_Read :: #type proc(read: int, text: []u8) -> bool

// The reads of a nested text past those every format's own deep test makes, `read` 0 to `DEEP_READS - 1`: a query of
// `paths` over its document, a scan of `paths`, the records of the container `at` reaches under `framing`, and a
// clone of its document. `paths` descend, so each read visits every level.
@(private = "file")
deep_read :: proc(read: int, reads: ^tape.Reads, f: ^tape.Format, text: []u8, opts: tape.Options, paths: [][]tape.Step, framing: tape.Framing, at: []tape.Step) -> bool {
	d, derr := tape.demand_of(paths)
	defer tape.destroy(&d)
	doc: tape.Document
	err: tape.Error
	if read == 0 || read == 3 {
		doc, err = reads.build(f, text, opts, context.allocator)
	}
	defer tape.destroy(&doc)
	if derr != nil || err != nil {
		return false
	}
	switch read {
	case 0:
		q, qerr := build.query({&doc, nil}, &d, opts)
		defer tape.destroy(&q)
		return qerr == nil && q.partial != nil && len(q.partial.answers) > 0
	case 1:
		s, serr := reads.scan(f, text, &d, {}, opts, context.allocator)
		defer tape.destroy(&s)
		return serr == nil
	case 2:
		r, rerr := reads.records(f, text, framing, opts, at, context.allocator)
		if rerr != nil {
			return false
		}
		defer tape.destroy_records(r)
		out: [4]tape.Record
		for tape.records_validate(r, out[:]) == len(out) {}
		return r.err == nil && r.index > 0
	case:
		c, cerr := tape.clone_document(&doc)
		defer tape.destroy(&c)
		return cerr == nil && len(c.nodes) == len(doc.nodes)
	}
}

DEEP_READS :: 4

// Runs the 4 basic reads (0: validate, 1: build, 2: find `find_path`, 3: scan `scan_paths`) followed by
// `deep_read` (4..7: query, scan `deep_paths`, records at `at`, clone).
deep_core_read :: proc(
	read: int, reads: ^tape.Reads, f: ^tape.Format, text: []u8, opts: tape.Options,
	find_path: []tape.Step, scan_paths, deep_paths: [][]tape.Step, framing: tape.Framing, at: []tape.Step,
) -> bool {
	switch read {
	case 0:
		return reads.validate(f, text, opts, context.allocator) == nil
	case 1:
		doc, err := reads.build(f, text, opts, context.allocator)
		tape.destroy(&doc)
		return err == nil
	case 2:
		answer, err := reads.find(f, text, find_path, {}, opts, context.allocator)
		return err == nil && answer.outcome == .Found
	case 3:
		d, derr := tape.demand_of(scan_paths)
		defer tape.destroy(&d)
		if derr != nil {
			return false
		}
		r, err := reads.scan(f, text, &d, {}, opts, context.allocator)
		tape.destroy(&r)
		return err == nil
	case:
		return deep_read(read - 4, reads, f, text, opts, deep_paths, framing, at)
	}
}

DEEP_CORE_READS :: 4 + DEEP_READS

// Builds `depth` copies of `open`, then `leaf`, then `depth` copies of `close`, in `context.temp_allocator`.
deep_nested_wrapped :: proc(depth: int, open, leaf, close: string) -> []u8 {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, depth * (len(open) + len(close)) + len(leaf), context.temp_allocator)
	for _ in 0 ..< depth {
		strings.write_string(&b, open)
	}
	strings.write_string(&b, leaf)
	for _ in 0 ..< depth {
		strings.write_string(&b, close)
	}
	return transmute([]u8)strings.to_string(b)
}

// Builds `depth` nested 1-element binary array prefixes (`prefix_byte`) terminating with a 0 byte.
deep_nested_byte_prefix :: proc(depth: int, prefix_byte: u8) -> []u8 {
	text := make([]u8, depth + 1, context.temp_allocator)
	for i in 0 ..< depth {
		text[i] = prefix_byte
	}
	return text
}

// Runs `deep_core_read` for nested 1-element binary arrays (e.g. CBOR `0x81`, MsgPack `0x91`), delegating
// `read == DEEP_CORE_READS` to `unmarshal_fn`.
deep_read_binary_nested :: proc(
	read: int,
	reads: ^tape.Reads,
	f: ^tape.Format,
	text: []u8,
	unmarshal_fn: proc(text: []u8, v: ^Value, opts: tape.Options) -> bool,
) -> bool {
	opts := tape.Options{budget = {depth = 200_000}}
	if read < DEEP_CORE_READS {
		at: []tape.Step
		if read == 6 {
			at = make([]tape.Step, len(text) - 2, context.temp_allocator)
			for &step in at {
				step = tape.Index(0)
			}
		}
		return deep_core_read(
			read, reads, f, text, opts,
			{tape.Index(0)}, {{tape.Index(0)}, {tape.Index(0), tape.Index(0)}},
			{{tape.Descend{}, tape.Index(0)}}, .Elements, at,
		)
	}
	v: Value
	ok := unmarshal_fn(text, &v, opts)
	value_free(v)
	return ok
}

// Runs `expect_reads_on_thread` for `depth` nested 1-element binary arrays prefixed with `prefix_byte`.
expect_nested_bytes_on_thread :: proc(t: ^testing.T, stack: uint, depth: int, prefix_byte: u8, run: Stack_Read, loc := #caller_location) {
	text := deep_nested_byte_prefix(depth, prefix_byte)
	expect_reads_on_thread(t, stack, DEEP_CORE_READS + 1, text, fmt.tprintf("depth %d", depth), run, loc)
}

// Runs `deep_core_read` for nested markup elements named `tag`, plus `close_end` check at `read == DEEP_CORE_READS`.
deep_read_markup_nested :: proc(read: int, reads: ^tape.Reads, f: ^tape.Format, text: []u8, tag: string) -> bool {
	opts := tape.Options{budget = {depth = 200_000}}
	if read < DEEP_CORE_READS {
		return deep_core_read(
			read, reads, f, text, opts,
			{tape.Name(tag), tape.Name(tag)},
			{{tape.Name(tag), tape.Name(tag)}},
			{{tape.Descend{}, tape.Name(tag)}},
			.Concatenated, nil,
		)
	}
	doc, err := reads.build(f, text, opts, context.allocator)
	defer tape.destroy(&doc)
	d, _ := tape.member({&doc, nil}, tape.ROOT, tag)
	end, ok := doc.format.close_end(&doc, d)
	return err == nil && ok && end == u64(len(text))
}
