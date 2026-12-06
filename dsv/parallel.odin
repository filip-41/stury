package dsv

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// Parallel execution for `validate`, `build`, and typed `unmarshal` over seam-planned parts (`parallel_plan.odin`).
// Each part walks between record seams on worker threads, and segments are joined into the same document/error as a
// single-threaded walk; any part that ends astray falls back to one thread.

// Shared by every part's walk: the pass options, the width of the first record, and the header's keys, which the first
// part's walk fills. A part past the first gives each cell a key of no bytes, which the table hook drops. `widest`
// holds the most cells a record of each part had.
@(private = "file")
Part_Data :: struct {
	p:      Pass_Options,
	width:  int,
	keys:   []tape.Token,
	blank:  []tape.Token,
	widest: []int,
}

// The containers open at a seam: the root's array.
@(private = "file", rodata)
SEAM_OPENS := [1]tape.Kind{.Array}

// Plans record-boundary parts of `src` from `start`, with all seams past `head_end`. For non-CSV specs every LF ends
// a record so no quote-tracking chunk scan is needed; CSV scans chunks in parallel from both quote states.
@(private = "file")
plan_dsv_parts :: proc(src: []u8, start, head_end, header: int, $S: Spec, p: Pass_Options, runner: ^tape.Runner, allocator: runtime.Allocator) -> (parts: []build.Part, ok: bool) {
	want := dsv_chunk_count(runner, len(src) - start, 12)
	if want < 2 {
		return nil, false
	}
	chunks_buf: [tape.MAX_RECORD_CHUNKS]Chunk = ---
	chunks, heap, alloc_ok := alloc_chunks(want, chunks_buf[:], allocator)
	if !alloc_ok {
		return nil, false
	}
	defer if heap {
		delete(chunks, allocator)
	}
	when S == .Csv {
		scan_csv_chunks_into(src, start, S, p, runner, chunks, false)
		parts = seam_plan(src, chunks, head_end, header, allocator)
		return parts, len(parts) >= 2
	} else {
		cut_chunks(src, start, chunks)
		list, lerr := make([dynamic]build.Part, 0, len(chunks) + 1, allocator)
		if lerr != nil {
			return nil, false
		}
		if _, err := append(&list, build.Part{from = 0, levels = 2}); err != nil {
			delete(list)
			return nil, false
		}
		for c, k in chunks {
			if k > 0 && c.lo > head_end && c.lo > list[len(list) - 1].from && c.lo < len(src) {
				list[len(list) - 1].to = c.lo
				if _, err := append(&list, build.Part{from = c.lo, opens = SEAM_OPENS[:], levels = 2}); err != nil {
					delete(list)
					return nil, false
				}
			}
		}
		list[len(list) - 1].to = len(src)
		shrink(&list)
		return list[:], len(list) >= 2
	}
}

// Plans the parts of the text from the chunks' readings, taking in text order the reading that each chunk's place
// selects, from the first chunk's start at a line. A part ends at a seam past `head_end`, so the first part holds the
// header and a record past it, which tells the comment lines before the header apart from the root's foot. The
// header's line makes no row and counts as `header` nodes.
@(private = "file")
seam_plan :: proc(src: []u8, chunks: []Chunk, head_end, header: int, allocator: runtime.Allocator) -> []build.Part {
	parts, perr := make([dynamic]build.Part, 0, len(chunks) + 1, allocator)
	if perr != nil {
		return nil
	}
	// The root node, and two levels per part, the root's and a record's. A part that plans more nodes than it stores
	// has every part after it moved down when they are joined.
	if _, err := append(&parts, build.Part{nodes = 1 - header, levels = 2}); err != nil {
		delete(parts)
		return nil
	}
	place := Place.Line
	for &c, k in chunks {
		r := &c.runs[place]
		part := &parts[len(parts) - 1]
		part.nodes += r.pre.nodes
		part.comments += r.pre.comments
		if k > 0 && r.seam > head_end {
			part.to = r.seam
			if _, err := append(&parts, build.Part{from = r.seam, opens = SEAM_OPENS[:], levels = 2}); err != nil {
				delete(parts)
				return nil
			}
			part = &parts[len(parts) - 1]
		}
		part.nodes += r.post.nodes
		part.comments += r.post.comments
		place = .Quoted if r.in_quote != 0 else .Line
	}
	// The last record may end at the text's end with no LF.
	last := &parts[len(parts) - 1]
	last.to = len(src)
	last.nodes += 2
	// Shrunk to its length so that the caller's `delete` of the slice frees the whole block.
	shrink(&parts)
	return parts[:]
}

// `validate` on the threads of `opts.runner`, else on the calling thread.
@(private)
validate_parallel :: #force_no_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> tape.Error {
	err, done := validate_parts(src, S, opts, caller)
	if done {
		return err
	}
	one := opts
	one.runner = nil
	return validate_walk(src, S, false, one, caller)
}

@(private = "file")
part_astray :: #force_inline proc "contextless" (end: bool, r: hook.Walk_Result, held, rec_lo, part_end: int) -> bool {
	return !end && (u8(r) == u8(tape.Fault_Kind.Truncated) || u8(r) == 0 && (held != 0 || rec_lo != part_end))
}

@(private = "file")
first_record_head :: proc "contextless" (src: []u8, $S: Spec, p: Pass_Options) -> (start: int, head: Record_Scan, ok: bool) {
	start = int(text_start(src, 0))
	first := record_start(src, start, p.comment)
	if first >= len(src) {
		return 0, {}, false
	}
	return start, scan_record(src, first, 0, S, p.delim), true
}

// Validates `src` in parts on the threads of `opts.runner`, returning `done` false to fall back to one thread.
@(private = "file")
validate_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (err: tape.Error, done: bool) {
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return e, true
	}
	if !tape.validate_dups(&FORMATS[S], opts) {
		return tape.Bad_Option{"dups"}, true
	}
	m: hook.Read_Budget
	allocator := hook.read_budget(&m, opts, caller)
	p := options_resolved(S, opts)
	start, head, ok := first_record_head(src, S, p)
	if !ok {
		return nil, false
	}
	parts, planned := plan_dsv_parts(src, start, head.line_end + 1, head.cells + 1 if !p.no_header else 0, S, p, opts.runner, allocator)
	defer delete(parts, allocator)
	if !planned || len(parts) < 2 {
		return nil, false
	}
	Ctx :: struct {
		p:     Pass_Options,
		width: int,
	}
	walk :: proc(src: []u8, parts: []build.Part, k: int, _: Options, data: rawptr) {
		c := (^Ctx)(data)
		part := &parts[k]
		w: Pass(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
		none: hook.No_Hooks
		regs: hook.Regs
		pass_start(&w, part.to, &none, c.p, 0)
		w.p = c.p
		if k == 0 {
			w.in_header = !c.p.no_header
		} else {
			w.opened, w.width = true, c.width
		}
		end := k == len(parts) - 1
		w.unclosed = !end
		r := run(&w, src[:part.to], u64(part.from), c.p, &regs, hook.no_hook)
		part.astray = part_astray(end, r, w.held, w.rec_lo, part.to)
		part.close, part.err, _ = hook.walk_error(r, &RULES)
	}
	ctx := Ctx{p = p, width = head.cells}
	return build.parts_validate(src, parts, opts, &ctx, walk)
}

// `build` on the threads of `opts.runner`, else on the calling thread.
@(private)
build_parallel :: #force_no_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	doc, err, built := build_parts(src, S, opts, caller)
	if built {
		return doc, err
	}
	one := opts
	one.runner = nil
	return build_as(src, S, one, caller)
}

// Builds `src` in parts and returns its document and error, or `built` false for a text built on one thread.
@(private = "file")
build_parts :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (doc: tape.Document, err: tape.Error, built: bool) {
	m: hook.Read_Budget
	allocator := hook.read_budget(&m, opts, caller)
	p := options_resolved(S, opts)
	start, head, ok := first_record_head(src, S, p)
	if !ok {
		return {}, nil, false
	}
	want := dsv_chunk_count(opts.runner, len(src) - start, 10)
	if want < 2 {
		return {}, nil, false
	}
	chunks_buf: [tape.MAX_RECORD_CHUNKS]Chunk = ---
	chunks, heap, alloc_ok := alloc_chunks(want, chunks_buf[:], allocator)
	if !alloc_ok {
		return {}, nil, false
	}
	defer if heap {
		delete(chunks, allocator)
	}
	scan_csv_chunks_into(src, start, S, p, opts.runner, chunks, true)
	parts := seam_plan(src, chunks, head.line_end + 1 if !p.no_header else 0, head.cells + 1 if !p.no_header else 0, allocator)
	defer delete(parts, allocator)
	if len(parts) < 2 {
		return {}, nil, false
	}
	count := 0 if p.no_header else head.cells
	keys, kerr := make([]tape.Token, 2 * count, allocator)
	if kerr != nil || count > 0 && raw_data(keys) == nil {
		return {}, nil, false
	}
	defer delete(keys, allocator)
	widest, werr := make([]int, len(parts), allocator)
	if werr != nil || raw_data(widest) == nil {
		return {}, nil, false
	}
	defer delete(widest, allocator)
	data := Part_Data{p = p, width = head.cells, keys = keys[:count], blank = keys[count:], widest = widest}
	walk :: proc(src: []u8, parts: []build.Part, k: int, s: ^build.Segment, opts: Options, data: rawptr) {
		d := (^Part_Data)(data)
		p := &parts[k]
		r: hook.Walk_Result
		from := 0 if k == 0 else p.from
		pkeys := d.keys if k == 0 else d.blank
		width := 0 if k == 0 else d.width
		r, d.widest[k], p.tolerated, p.astray = walk_part(src[:p.to], S, d.p, &s.b, &s.regs, from, pkeys, width, k == len(parts) - 1)
		p.close, p.err, _ = hook.walk_error(r, &RULES)
	}
	finish :: proc(doc: ^tape.Document, segs: []build.Segment, opts: Options, data: rawptr) -> tape.Error {
		d := (^Part_Data)(data)
		wide := 0
		for w in d.widest {
			wide = max(wide, w)
		}
		return attach_and_finish_table(doc, d.keys, wide, opts)
	}
	doc, err, built = build.parts_build(src, &FORMATS[S], &RULES, parts, opts, 0, allocator, caller, walk, finish, &data)
	err = repeat_first(err, src, S, p, data.keys, opts, allocator)
	return
}

// Walks the part of a text `src` from `from`, a seam or the text's start, to its end, for the builder `h` from its
// registers `regs`. A part past the first starts inside the root's array with `width` the records' width. Each cell's
// key comes from `keys`, which the first part fills with the header's keys. A part before the last, which does not
// `end` the text, gives no `End` of the root. Returns the walk's result, the most cells a record had, whether the walk
// used a tolerance, and whether a part before the last ended other than between two records with no comment line
// held, which a seam the plan misread gives.
@(private = "file")
walk_part :: proc "contextless" (src: []u8, $S: Spec, p: Pass_Options, h: ^build.Builder, regs: ^hook.Regs, from: int, keys: []tape.Token, width: int, end: bool) -> (r: hook.Walk_Result, widest: int, tolerated, astray: bool) {
	w: Pass(S, build.Rows_Builder, false, build.BUILDER_CAPS + {.Unkeyed})
	pass_start(&w, len(src), build.rows_of(h), p, 0)
	w.p, w.keys, w.width, w.in_header = p, keys, width, !p.no_header && from == 0
	w.opened, w.unclosed = from > 0, !end
	r = run(&w, src, u64(from), p, regs, build.builder_hook_rows)
	return r, w.widest, w.tolerated, part_astray(end, r, w.held, w.rec_lo, len(src))
}

// Parallel typed unmarshal of a delimited text into a slice or dynamic array of rows.
@(private)
unmarshal_parallel :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $S: Spec, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> bool {
	if !typed.parallel_list_ready(target, T, &FORMATS[S], TAG, opts, read, caller) {
		return false
	}
	p := options_resolved(S, opts)
	start, head, ok := first_record_head(src, S, p)
	if !ok {
		return false
	}
	mb: hook.Memory_Budget
	scratch := hook.scratch(opts, caller, &mb)
	frame: [FRAME_KEYS]tape.Token = ---
	keys: []tape.Token
	data_start := u64(start)
	if !p.no_header {
		ctx := context
		kerr: tape.Error
		if keys, kerr = header_keys(head.cells, frame[:], scratch, &ctx); kerr != nil {
			return false
		}
		hi := min(head.line_end + 1, len(src))
		if walk_header(src[:hi], S, p, keys) != nil {
			if len(keys) > len(frame) {
				delete(keys, scratch)
			}
			return false
		}
		data_start = u64(hi)
	}
	defer if len(keys) > len(frame) {
		delete(keys, scratch)
	}
	raw_chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk
	nc := plan_dsv_records_chunks(src, data_start, S, p, opts.runner, raw_chunks[:], scratch)
	if nc < 2 || mb.refused {
		return false
	}
	parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
	for k in 0 ..< nc {
		parts[k] = {from = int(raw_chunks[k].lo), to = int(raw_chunks[k].hi)}
	}
	Typed_Data :: struct {
		src:     []u8,
		p:       Pass_Options,
		keys:    []tape.Token,
		width:   int,
		n_parts: int,
	}
	walk_part_typed :: proc(k: int, part: typed.Parallel_Part, hk: ^typed.Cells_Reader, regs: ^hook.Regs, data: rawptr) -> typed.Part_Result {
		d := (^Typed_Data)(data)
		C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(typed.Cells_Reader, hook.PROTOCOL_FIELD), 0)
		w: Pass(S, typed.Cells_Reader, false, C)
		pass_start(&w, part.to, hk, d.p, 0)
		w.p, w.keys, w.width = d.p, d.keys, d.width
		w.in_header, w.opened, w.unclosed = false, true, k != d.n_parts - 1
		cells: [hook.COLUMN_BITS]tape.Token = ---
		hk.replay.fixed, hk.replay.cells = .Ragged not_in d.p.tolerate, cells[:]
		r: hook.Walk_Result
		if hk.alike && len(w.keys) >= MASKED_WIDTH {
			r = run((^Pass(S, typed.Cells_Reader, false, C + MASK_COLUMNS))(&w), d.src[:part.to], u64(part.from), d.p, regs, cells_reader_hook)
		} else {
			r = run(&w, d.src[:part.to], u64(part.from), d.p, regs, cells_reader_hook)
		}
		hk.replay.cells = nil
		_, err, _ := hook.walk_error(r, &RULES)
		return {err = err, astray = part_astray(k == d.n_parts - 1, r, w.held, w.rec_lo, part.to)}
	}
	td := Typed_Data{src = src, p = p, keys = keys, width = head.cells, n_parts = nc}
	return typed.read_parallel_list(src, target, T, &FORMATS[S], &RULES, TAG, opts, read, caller, parts[:nc], typed.Cells_Reader, walk_part_typed, &td, mb.held)
}
