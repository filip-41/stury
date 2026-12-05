package engine

import "base:intrinsics"
import "base:runtime"
import "stury:dsv"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/query"

// Serial document/record execution (`.Whole`, `.Scan`, `.Records_Serial`, whole-record rerun helpers)
// and canonical fast-JSON serialization for identity/compact/pretty2 outputs.

@(private = "file")
Fast_Json_Frame :: struct {
	end_idx:    int,
	key_start:  int,
	key_bloom:  u64,
	is_obj:     bool,
	need_comma: bool,
	expect_val: bool,
}

// Rejects raw JSON bytes containing `\/`, `\uXXXX`, or literal DEL (0x7F) where canonical jq
// formatting normalizes or escapes differently from the authored source bytes.
@(private)
has_noncanonical_json_bytes :: proc "contextless" (b: []u8) -> bool {
	if len(b) == 0 {
		return false
	}
	if kernel.index_byte(b, 0x7f) >= 0 {
		return true
	}
	for pos := 0; pos < len(b); {
		rel := kernel.index_byte(b[pos:], '\\')
		if rel < 0 {
			return false
		}
		esc := pos + rel + 1
		if esc >= len(b) || b[esc] == 'u' || b[esc] == '/' {
			return true
		}
		pos = esc + 1
	}
	return false
}

@(private)
can_fast_json_doc :: proc "contextless" (dec: ^Decision, doc: ^tape.Document, mode: Fast_Json_Mode, opts: ^Exec_Options) -> bool {
	if mode == .None || .Fast_Json_Emit not_in dec.entry.caps || opts.read.tolerate != {} || opts.read.budget != {} || opts.max_bytes != 0 || opts.read.dups == .All {
		return false
	}
	if dec.keep_facts || dec.keep_origins || doc.format == nil || doc.flags & {.Tolerated, .Held, .Stopped, .Cut} != {} || len(doc.nodes) == 0 {
		return false
	}
	root := doc.nodes[0]
	if root.role != .Value || int(root.n) != len(doc.nodes) {
		return false
	}
	lo := root.lo - (1 if root.kind == .String && root.lo > 0 else 0)
	return doc.root_close <= u64(len(doc.src)) && lo <= doc.root_close && !has_noncanonical_json_bytes(doc.src[lo:doc.root_close])
}

@(private = "file")
append_spaces :: #force_inline proc(out: ^[dynamic]u8, n: int) -> runtime.Allocator_Error {
	spaces := "                                                                "
	for rem := n; rem > 0; {
		take := min(rem, len(spaces))
		append(out, spaces[:take]) or_return
		rem -= take
	}
	return nil
}

@(private = "file")
is_canonical_json_str :: #force_inline proc "contextless" (raw: []u8, spelling: u16) -> bool {
	if spelling & tape.SPELLING_DECODE != 0 {
		return !has_noncanonical_json_bytes(raw)
	}
	return kernel.index_byte(raw, 0x7f) < 0
}

@(private = "file")
append_fast_json_impl :: #force_inline proc(
	buf: ^[dynamic]u8,
	doc: ^tape.Document,
	start_idx, end_idx: int,
	mode: Fast_Json_Mode,
	append_nl: bool,
	index: ^tape.Doc_Index,
	alloc: runtime.Allocator,
	$PRECHECKED: bool,
) -> bool #no_bounds_check {
	saved := len(buf)
	frames: [64]Fast_Json_Frame = ---
	depth := 0
	when PRECHECKED {
		_ = index
		_ = alloc
		obj_keys: [64]tape.Node = ---
		key_count := 0
	} else {
		reader := tape.Reader{doc = doc, index = index}
	}

	nodes := doc.nodes
	src := doc.src
	pretty := mode == .Pretty2
	for idx := start_idx; idx < end_idx; idx += 1 {
		for depth > 0 && idx >= frames[depth - 1].end_idx {
			depth -= 1
			f := &frames[depth]
			when PRECHECKED {
				if f.is_obj { key_count = f.key_start }
			}
			if pretty {
				if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
				if serr := append_spaces(buf, depth * 2); serr != nil { resize(buf, saved); return false }
			}
			if _, aerr := append(buf, '}' if f.is_obj else ']'); aerr != nil { resize(buf, saved); return false }
		}
		if depth > 0 {
			top := &frames[depth - 1]
			if top.expect_val {
				top.expect_val = false
			} else {
				if top.need_comma {
					if _, aerr := append(buf, ','); aerr != nil { resize(buf, saved); return false }
				}
				top.need_comma = true
				if pretty {
					if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
					if serr := append_spaces(buf, depth * 2); serr != nil { resize(buf, saved); return false }
				}
			}
		}

		t := nodes[idx]
		if t.role == .Key {
			if depth <= 0 || !frames[depth - 1].is_obj { resize(buf, saved); return false }
			top := &frames[depth - 1]
			when PRECHECKED {
				if intrinsics.expect(key_count >= len(obj_keys), false) { resize(buf, saved); return false }
				h := u32(t.n) * 0x9e3779b1
				if t.n > 0 {
					h ~= u32(src[t.lo]) * 0x85ebca6b ~ u32(src[t.lo + u64(t.n) - 1]) * 0xc2b2ae35
				}
				bit := u64(1) << (h & 63)
				if intrinsics.expect(top.key_bloom & bit != 0, false) {
					kraw := src[t.lo:][:t.n]
					for k in obj_keys[top.key_start:key_count] {
						if k.n == t.n && (t.n == 0 || runtime.memory_compare(raw_data(src[k.lo:]), raw_data(kraw), int(t.n)) == 0) {
							resize(buf, saved)
							return false
						}
					}
				}
				top.key_bloom |= bit
				obj_keys[key_count] = t
				key_count += 1
				raw := src[t.lo:][:t.n]
			} else {
				raw := src[t.lo:][:t.n]
				if !is_canonical_json_str(raw, t.spelling) { resize(buf, saved); return false }
			}
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, ..raw); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, "\": " if pretty else "\":"); aerr != nil { resize(buf, saved); return false }
			top.expect_val = true
			continue
		}
		if t.role != .Value { resize(buf, saved); return false }
		#partial switch t.kind {
		case .Null:
			if _, aerr := append(buf, "null"); aerr != nil { resize(buf, saved); return false }
		case .False:
			if _, aerr := append(buf, "false"); aerr != nil { resize(buf, saved); return false }
		case .True:
			if _, aerr := append(buf, "true"); aerr != nil { resize(buf, saved); return false }
		case .Number:
			when !PRECHECKED {
				if t.spelling & (tape.SPELLING_DECODE | tape.NUMBER_KIND) != 0 { resize(buf, saved); return false }
			}
			if _, aerr := append(buf, ..src[t.lo:][:t.n]); aerr != nil { resize(buf, saved); return false }
		case .String:
			raw := src[t.lo:][:t.n]
			when !PRECHECKED {
				if !is_canonical_json_str(raw, t.spelling) { resize(buf, saved); return false }
			}
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, ..raw); aerr != nil { resize(buf, saved); return false }
			if _, aerr := append(buf, '"'); aerr != nil { resize(buf, saved); return false }
		case .Array, .Object:
			if t.spelling & tape.CONTAINER_PARTIAL != 0 { resize(buf, saved); return false }
			is_obj := t.kind == .Object
			if t.n <= 1 {
				if _, aerr := append(buf, "{}" if is_obj else "[]"); aerr != nil { resize(buf, saved); return false }
			} else {
				when !PRECHECKED {
					if is_obj && (t.spelling & tape.MAX_CHILDREN) != 1 {
						c, p, cerr := tape.children(reader, tape.Node_Index(idx), alloc)
						unique := cerr == nil && p == .Found && c.once && c.keys_n == 0
						tape.destroy_children(&c)
						if !unique { resize(buf, saved); return false }
					}
				}
				if depth >= len(frames) { resize(buf, saved); return false }
				if _, aerr := append(buf, '{' if is_obj else '['); aerr != nil { resize(buf, saved); return false }
				frames[depth] = {end_idx = idx + int(t.n), key_start = key_count when PRECHECKED else 0, is_obj = is_obj}
				depth += 1
			}
		case:
			resize(buf, saved)
			return false
		}
	}
	for depth > 0 {
		depth -= 1
		f := &frames[depth]
		if pretty {
			if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
			if serr := append_spaces(buf, depth * 2); serr != nil { resize(buf, saved); return false }
		}
		if _, aerr := append(buf, '}' if f.is_obj else ']'); aerr != nil { resize(buf, saved); return false }
	}
	if append_nl {
		if _, aerr := append(buf, '\n'); aerr != nil { resize(buf, saved); return false }
	}
	return true
}

// Directly serializes a strict canonical JSON document (`Compact` or `Pretty2`) into `buf`
// without `query.Heap` conversion. Returns false (restoring `len(buf)`) on partial/dup/OOM edge cases.
@(private)
append_fast_json_doc :: #force_no_inline proc(buf: ^[dynamic]u8, doc: ^tape.Document, mode: Fast_Json_Mode, append_nl: bool) -> bool #no_bounds_check {
	if mode == .None || len(doc.nodes) == 0 {
		return false
	}
	est := int(doc.root_close - doc.nodes[0].lo) + (len(doc.nodes) * 4 if mode == .Pretty2 else 8)
	if reserve(buf, len(buf) + max(est, 16)) != nil {
		return false
	}
	return append_fast_json_impl(buf, doc, 0, len(doc.nodes), mode, append_nl, nil, {}, true)
}

// Single-pass strict JSON serializer for a document subtree (`Compact` or `Pretty2`) without
// `query.Heap` conversion. Checks non-canonical escapes (`\/`, `\uXXXX`, DEL) per string/key node
// and falls back when any object contains duplicate keys; restores `buf` and returns false on fallback.
append_fast_json_node :: #force_no_inline proc(
	buf: ^[dynamic]u8,
	doc: ^tape.Document,
	root_idx: int,
	mode: Fast_Json_Mode,
	append_nl := false,
	index: ^tape.Doc_Index = nil,
	alloc := context.allocator,
) -> bool #no_bounds_check {
	if mode == .None || doc == nil || doc.format == nil || doc.format.id != tape.FORMAT_ID_JSON || doc.partial != nil ||
	   doc.flags & {.Tolerated, .Held, .Stopped, .Cut} != {} || root_idx < 0 || root_idx >= len(doc.nodes) {
		return false
	}
	root := doc.nodes[root_idx]
	if root.role != .Value {
		return false
	}
	end_idx := root_idx + (int(root.n) if root.kind == .Array || root.kind == .Object else 1)
	if end_idx > len(doc.nodes) || end_idx <= root_idx {
		return false
	}
	return append_fast_json_impl(buf, doc, root_idx, end_idx, mode, append_nl, index, alloc, false)
}

@(private)
emit_fast_json_doc :: proc(doc: ^tape.Document, mode: Fast_Json_Mode, emit: Emitter, alloc: runtime.Allocator) -> (res: Exec_Result, ok: bool) {
	buf, berr := make([dynamic]u8, 0, max(int(doc.root_close - doc.nodes[0].lo) + 16, 64), alloc)
	if berr != nil {
		return {err = .No_Memory, read_err = berr}, true
	}
	defer delete(buf)
	if !append_fast_json_doc(&buf, doc, mode, true) {
		return {}, false
	}
	if !emit_bytes(emit, buf[:]) {
		return {err = .Stopped}, true
	}
	return {emitted = 1}, true
}

@(private)
exec_whole :: proc(dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	ro := build_tape_opts(opts, allow_parallel = true)
	doc, err := build(src, dec.spec, ro, opts.allocator)
	if err != nil {
		return {err = .No_Memory if is_alloc_err(err) else .Read_Error, read_err = err}
	}
	defer tape.destroy(&doc)

	meta := Record_Meta{file_index = opts.file_index, file_path = opts.file_path, lo = 0, hi = u64(len(src)), raw_bytes = src}
	if opts.eval != nil && can_fast_json_doc(dec, &doc, opts.fast_json, opts) {
		if fres, ok := emit_fast_json_doc(&doc, opts.fast_json, opts.emit, opts.allocator); ok {
			return fres
		}
	}
	return eval_or_emit_doc(&doc, meta, opts)
}

@(private)
exec_scan :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	main := &plan.main if plan != nil else nil
	if !dec.entry.supports_scan || (main != nil && main.mode == .Whole) || dups_needs_build(dec.entry, opts.read.dups) {
		return exec_whole(dec, src, opts)
	}
	dem, dem_owned, derr := prepare_demand(main, dec.keep_facts, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	doc, err := scan(src, &dem, dec.spec, {}, build_tape_opts(opts, allow_parallel = false), opts.allocator)
	if err != nil {
		return {err = .No_Memory if is_alloc_err(err) else .Read_Error, read_err = err}
	}
	if opts.eval == nil {
		tape.destroy(&doc)
		return {err = .Unsupported}
	}
	meta := Record_Meta{file_index = opts.file_index, file_path = opts.file_path, lo = 0, hi = u64(len(src)), raw_bytes = src}
	r := eval_or_emit_doc(&doc, meta, opts)
	tape.destroy(&doc)

	if r.err == .Tainted {
		if r.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
			notify_worker_fallback(opts, opts.file_index, 0)
			wres := exec_whole(dec, src, opts)
			wres.reran_whole = true
			return wres
		}
		r.tainted = true
	}
	return r
}

@(private)
eval_serial_batch :: proc(
	dec: ^Decision,
	src: []u8,
	out_recs: []tape.Record,
	docs: []tape.Document,
	clear_partial: bool,
	base_off: u64,
	dsv_header_end: u64,
	allow_fast_json: bool,
	dsv_row_buf: ^[dynamic]u8,
	fast_buf: ^[dynamic]u8,
	opts: ^Exec_Options,
	res: ^Exec_Result,
) -> bool {
	for i in 0 ..< len(out_recs) {
		r_info := adjust_rec_offset(out_recs[i], base_off)
		if r_info.err != nil {
			if !handle_bad_record(opts, src, r_info, res) {
				return false
			}
			continue
		}
		raw := record_slice(src, r_info)
		meta := make_record_meta(opts, res.records, r_info, raw)
		res.records += 1
		doc_ptr := &docs[i]
		whole_rec_doc: tape.Document
		if clear_partial && doc_ptr.partial != nil {
			whole_rec_doc = doc_ptr^
			whole_rec_doc.partial = nil
			doc_ptr = &whole_rec_doc
		}
		if opts.eval != nil && allow_fast_json && fast_buf != nil && can_fast_json_doc(dec, doc_ptr, opts.fast_json, opts) {
			clear(fast_buf)
			if append_fast_json_doc(fast_buf, doc_ptr, opts.fast_json, true) {
				if !emit_bytes(opts.emit, fast_buf[:]) {
					res.err = .Stopped
					return false
				}
				res.emitted += 1
				continue
			}
		}
		r := eval_or_emit_doc(doc_ptr, meta, opts)
		res.emitted += r.emitted
		if r.err == .Tainted {
			if res.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
				if sub, ok := rerun_record_whole(dec, src, dsv_header_end, raw, dsv_row_buf, meta, opts); ok {
					merge_result(res, sub)
					res.reran_whole = true
					if sub.err != .None {
						return false
					}
					continue
				}
			}
			res.err = .Tainted
			res.tainted = true
			return false
		}
		if r.err != .None {
			res.err = r.err
			res.read_err = r.read_err
			res.write_err = r.write_err
			return false
		}
	}
	return true
}

@(private)
exec_records :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	opts: ^Exec_Options,
	parallel: bool,
	start_pos: u64 = 0,
) -> Exec_Result {
	tf, framed := to_tape_framing(dec.framing)
	if !framed {
		return exec_scan(plan, dec, src, opts) if dec.demand_mode == .Partial else exec_whole(dec, src, opts)
	}
	ro := build_tape_opts(opts, allow_parallel = parallel && opts.runner != nil && opts.runner.threads > 0)
	is_columnar := .Columnar_Buffered_Write in dec.entry.caps
	force_whole_recs := false
	if dups_needs_build(dec.entry, ro.dups) {
		if .Tabular_Header in dec.entry.caps {
			return exec_whole(dec, src, opts)
		}
		if is_columnar {
			// Columnar rows cannot be sliced into standalone buffers; stream whole rows via `records_scan(..., nil)`.
			force_whole_recs = true
		} else {
			return exec_records_find_whole(plan, dec, src, tf, ro, opts, parallel)
		}
	}

	main := &plan.main if plan != nil else nil
	use_partial := !force_whole_recs && dec.demand_mode != .Whole && dec.entry.supports_scan && main != nil && (main.mode == .Partial || main.mode == .None)
	dem, dem_owned, derr := prepare_demand(main if use_partial else nil, dec.keep_facts || !use_partial, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}
	scan_dem := &dem if (!is_columnar || use_partial) else nil

	can_eval_par := parallel &&
		ro.runner != nil &&
		ro.runner.threads > 0 &&
		opts.eval != nil &&
		(plan == nil || len(plan.serial_why) == 0) &&
		can_parallel_eval(opts.workers.init != nil, opts.eval_ctx, true, opts.eval_ctx_thread_safe)

	res: Exec_Result
	cur_start := start_pos
	if cur_start == 0 && ro.pieces == nil {
		if can_eval_par && len(src) >= max(RECORDS_PARALLEL_FROM, 4096) {
			if (tf == .Lines && .Parallel_Lines in dec.entry.caps && .Tabular_Header not_in dec.entry.caps) || (tf == .Seq && .Parallel_Seq in dec.entry.caps) {
				if cres, handled := exec_records_coarse_parallel(dec, src, tf, ro, &dem, !use_partial, opts); handled {
					return cres
				}
			} else if .Tabular_Header in dec.entry.caps && tf == .Lines {
				if cres, tail_pos, handled := exec_dsv_records_coarse_parallel(dec, src, ro, &dem, !use_partial, opts); handled {
					if tail_pos == 0 {
						return cres
					}
					res = cres
					cur_start = tail_pos
				}
			}
		} else if .Tabular_Header in dec.entry.caps && tf == .Lines && !use_partial && opts.fast_json != .None && !dec.keep_facts && !dec.keep_origins && opts.coalesce_emit && !opts.need_record_index && (plan == nil || len(plan.serial_why) == 0) {
			if dspec, is_dsv := dec.spec.(dsv.Spec); is_dsv {
				sro := ro
				sro.runner = nil
				if cres, tail_pos, handled := exec_dsv_fast_json_parallel(src, dspec, sro, opts); handled {
					if tail_pos == 0 {
						return cres
					}
					res = cres
					cur_start = tail_pos
				}
			}
		}
	}
	if cur_start > 0 {
		ro.runner = nil
		can_eval_par = false
	}

	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, ro, nil, opts)
	if !open_ok {
		merge_result(&res, open_err_res)
		return res
	}
	defer tape.destroy_records(recs)

	dsv_header_end := dsv_header_end_of(dec, ro, recs)
	if cur_start > recs.pos {
		recs.pos, recs.at = cur_start, .Open
	}
	dsv_row_buf: [dynamic]u8
	dsv_row_buf.allocator = opts.allocator
	defer delete(dsv_row_buf)
	fast_buf: [dynamic]u8
	fast_buf.allocator = opts.allocator
	defer delete(fast_buf)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	for {
		n := tape.records_scan(recs, scan_dem, out_recs[:], docs[:], {}, opts.allocator)
		if n == 0 {
			break
		}
		if can_eval_par && n > 1 {
			sub := eval_record_batch_parallel(dec, src, out_recs[:n], docs[:n], !use_partial, res.records, res.emitted, true, dsv_header_end, opts)
			merge_result(&res, sub)
			if sub.err != .None {
				return res
			}
			continue
		}
		if !eval_serial_batch(dec, src, out_recs[:n], docs[:n], !use_partial, 0, dsv_header_end, true, &dsv_row_buf, &fast_buf, opts, &res) {
			return res
		}
	}
	if recs.err != nil {
		res.err = .No_Memory if is_alloc_err(recs.err) else .Read_Error
		res.read_err = recs.err
	}
	return res
}

// Whole-record framing fallback when `dups` (`All`, or `Refuse` without `.Names_Ahead`) prevents `records_scan`.
@(private)
exec_records_find_whole :: proc(
	plan: ^query.Plan,
	dec: ^Decision,
	src: []u8,
	tf: tape.Framing,
	ro: tape.Options,
	opts: ^Exec_Options,
	parallel: bool,
) -> Exec_Result {
	frame_ro := ro
	frame_ro.dups = .Default
	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, frame_ro, nil, opts)
	if !open_ok {
		return open_err_res
	}
	defer tape.destroy_records(recs)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	answers: [RECORD_BATCH_SIZE]tape.Span_Answer
	res: Exec_Result
	can_eval_par := parallel &&
		ro.runner != nil &&
		ro.runner.threads > 0 &&
		opts.eval != nil &&
		(plan == nil || len(plan.serial_why) == 0) &&
		can_parallel_eval(opts.workers.init != nil, opts.eval_ctx, true, opts.eval_ctx_thread_safe)

	rec_ro := ro
	rec_ro.runner = nil
	for {
		n := tape.records_find(recs, nil, out_recs[:], answers[:], {}, opts.allocator)
		if n == 0 {
			break
		}
		if can_eval_par && n > 1 {
			sub := eval_record_batch_whole_parallel(dec, src, out_recs[:n], rec_ro, res.records, opts)
			merge_result(&res, sub)
			if sub.err != .None {
				return res
			}
			continue
		}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, &res) {
					return res
				}
				continue
			}
			raw := record_slice(src, r_info)
			doc, berr := build(raw, dec.spec, rec_ro, opts.allocator)
			if berr != nil {
				bad := r_info
				bad.err = berr
				if !handle_bad_record(opts, src, bad, &res) {
					return res
				}
				continue
			}
			meta := make_record_meta(opts, res.records, r_info, raw)
			res.records += 1
			r := eval_or_emit_doc(&doc, meta, opts)
			tape.destroy(&doc)
			merge_result(&res, r)
			if r.err != .None {
				return res
			}
		}
	}
	if recs.err != nil {
		res.err = .No_Memory if is_alloc_err(recs.err) else .Read_Error
		res.read_err = recs.err
	}
	return res
}

@(private)
can_build_single_record :: proc "contextless" (dec: ^Decision, raw: []u8) -> bool {
	return len(raw) > 0 && .Tabular_Header not_in dec.entry.caps && .Columnar_Buffered_Write not_in dec.entry.caps && dec.framing != .Members
}

@(private)
exec_single_record_whole :: proc(dec: ^Decision, raw: []u8, meta: Record_Meta, opts: ^Exec_Options) -> Exec_Result {
	doc, err := build(raw, dec.spec, build_tape_opts(opts, allow_parallel = false), opts.allocator)
	if err != nil {
		return {err = .No_Memory if is_alloc_err(err) else .Read_Error, read_err = err}
	}
	defer tape.destroy(&doc)
	return eval_or_emit_doc(&doc, meta, opts)
}

// Reusable per-file DSV single-row rebuilder: opens `dsv.Records` once over `src` and scans matching rows
// directly from `src[:r_info.hi]` at `pos = r_info.lo` (reusing its header keys and `Record_Block` without
// copying `header + row` or re-parsing the header per match). Falls back to `buf` for `no_header` / `--facts`.
@(private)
Dsv_Row_Rebuilder :: struct {
	recs:    dsv.Records,
	dem:     tape.Demand,
	buf:     [dynamic]u8,
	ready:   bool,
	use_src: bool,
}

@(private)
dsv_row_rebuilder_destroy :: proc(reb: ^Dsv_Row_Rebuilder) {
	if reb.use_src {
		tape.destroy_records(&reb.recs)
	}
	if reb.ready {
		tape.destroy_demand(&reb.dem)
	}
	delete(reb.buf)
	reb^ = {}
}

@(private)
exec_single_dsv_row_reused :: proc(
	reb: ^Dsv_Row_Rebuilder,
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	r_info: tape.Record,
	raw: []u8,
	meta: Record_Meta,
	opts: ^Exec_Options,
) -> Exec_Result {
	if !reb.ready {
		wd, _, werr := prepare_demand(nil, dec.keep_facts, opts.allocator)
		if werr != nil {
			return {err = .No_Memory, read_err = werr}
		}
		reb.dem = wd
		reb.buf.allocator = opts.allocator
		reb.ready = true
		ro := build_tape_opts(opts, false)
		if dsv_header_end > 0 && ro.pieces == nil && !dec.keep_facts && r_info.lo >= dsv_header_end && r_info.hi <= u64(len(src)) {
			r := dsv.records_open(src, .Lines, dec.spec.(dsv.Spec), ro)
			if r.err == nil && r.at != .Done {
				reb.recs = r
				reb.use_src = true
			} else {
				tape.destroy_records(&r)
			}
		}
	}
	if reb.use_src && r_info.lo >= dsv_header_end && r_info.hi <= u64(len(src)) {
		reb.recs.src = src[:r_info.hi]
		reb.recs.pos = r_info.lo
		reb.recs.at = .Open
		reb.recs.err = nil
		reb.recs.index = 0
		rec: [1]tape.Record
		doc: [1]tape.Document
		n := dsv.records_scan(&reb.recs, &reb.dem, rec[:], doc[:], {}, opts.allocator)
		if n == 0 || rec[0].err != nil {
			rerr := rec[0].err if n > 0 else reb.recs.err
			return {err = .No_Memory if is_alloc_err(rerr) else .Read_Error, read_err = rerr}
		}
		row_doc := doc[0]
		row_doc.partial = nil
		return eval_or_emit_doc(&row_doc, meta, opts)
	}
	return exec_single_dsv_row_from_raw(dec, src, dsv_header_end, raw, &reb.buf, meta, opts, &reb.dem)
}

@(private)
exec_single_dsv_row_from_raw :: proc(
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	raw: []u8,
	buf: ^[dynamic]u8,
	meta: Record_Meta,
	opts: ^Exec_Options,
	cached_dem: ^tape.Demand = nil,
) -> Exec_Result {
	dem_ptr := cached_dem
	local_dem: tape.Demand
	if dem_ptr == nil {
		wd, _, werr := prepare_demand(nil, dec.keep_facts, opts.allocator)
		if werr != nil {
			return {err = .No_Memory, read_err = werr}
		}
		local_dem = wd
		dem_ptr = &local_dem
	}
	defer if cached_dem == nil {
		tape.destroy_demand(&local_dem)
	}

	clear(buf)
	if dsv_header_end > 0 {
		if _, aerr := append(buf, ..src[:dsv_header_end]); aerr != nil {
			return {err = .No_Memory, read_err = aerr}
		}
	}
	if _, aerr := append(buf, ..raw); aerr != nil {
		return {err = .No_Memory, read_err = aerr}
	}
	r := dsv.records_open(buf[:], .Lines, dec.spec.(dsv.Spec), build_tape_opts(opts, false))
	defer tape.destroy_records(&r)
	if r.err != nil {
		return {err = .No_Memory if is_alloc_err(r.err) else .Read_Error, read_err = r.err}
	}
	rec: [1]tape.Record
	doc: [1]tape.Document
	n := dsv.records_scan(&r, dem_ptr, rec[:], doc[:], {}, opts.allocator)
	if n == 0 || rec[0].err != nil {
		rerr := rec[0].err if n > 0 else r.err
		return {err = .No_Memory if is_alloc_err(rerr) else .Read_Error, read_err = rerr}
	}
	row_doc := doc[0]
	row_doc.partial = nil
	return eval_or_emit_doc(&row_doc, meta, opts)
}

// Re-builds and evaluates one record whole (handles single non-DSV records and DSV rows with header).
@(private)
rerun_record_whole :: proc(
	dec: ^Decision,
	src: []u8,
	dsv_header_end: u64,
	raw: []u8,
	dsv_row_buf: ^[dynamic]u8,
	meta: Record_Meta,
	opts: ^Exec_Options,
	cached_dem: ^tape.Demand = nil,
) -> (
	Exec_Result,
	bool,
) {
	if can_build_single_record(dec, raw) {
		return exec_single_record_whole(dec, raw, meta, opts), true
	}
	if .Tabular_Header in dec.entry.caps && len(raw) > 0 && dsv_row_buf != nil {
		return exec_single_dsv_row_from_raw(dec, src, dsv_header_end, raw, dsv_row_buf, meta, opts, cached_dem), true
	}
	return {}, false
}
