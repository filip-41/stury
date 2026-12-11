package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:math"
import "core:slice"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Reservoir sampling (`--sample N`, with optional `--seed N`) via Li's optimal Algorithm L.
// For framed text/binary streams (NDJSON, CSV/TSV, YAML multi-doc, CBOR, MessagePack, --seq, -R),
// skipped records are bypassed without parsing into documents; only the `<= N` winning records
// are parsed and evaluated at the end in original input order.

@(private = "file")
Sample_Slot_Kind :: enum u8 {
	Empty,
	Raw_Line,   // `-R` raw line bytes (owned)
	Raw_Record, // framed record bytes (owned) parsed only if retained in final reservoir
	Value,      // pre-built detached query.Value (single doc / JSON array / columnar row)
}

@(private = "file")
Sample_Slot :: struct {
	kind:     Sample_Slot_Kind,
	seq:      u64,
	line_no:  i64,
	file_idx: int,
	disp:     string,
	sp:       engine.Spec,
	header:   []u8, // non-empty for headed CSV/TSV Raw_Record (owned copy, includes trailing '\n' if from recs.pos)
	raw:      []u8, // owned raw bytes for Raw_Line / Raw_Record
	val:      query.Value,
	ro:       tape.Options,
	xml_desc: ^engine.Schema_Description,
	xml_arr:  tape.Xml_Arrays,
}

@(private = "file")
Reservoir :: struct {
	k:      int,
	seen:   u64,
	rng:    u64,
	w:      f64,
	skip:   u64,
	slots:  [dynamic]Sample_Slot,
	alloc:  runtime.Allocator,
	h:      ^query.Heap,
}

@(private = "file")
splitmix64 :: #force_inline proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9e3779b97f4a7c15
	z := state^
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

// Uniform float strictly inside [2^-53, 1 - 2^-53] (52-bit exact, never 0.0 or 1.0).
@(private = "file")
rng_unit :: #force_inline proc "contextless" (state: ^u64) -> f64 {
	return (f64(splitmix64(state) >> 12) + 0.5) * (1.0 / f64(u64(1) << 52))
}

// Unbiased uniform integer in `[0, bound)` via Lemire rejection sampling.
@(private = "file")
rng_below :: #force_inline proc "contextless" (state: ^u64, bound: u64) -> u64 {
	if bound <= 1 {
		return 0
	}
	t := (-bound) % bound
	for {
		x := splitmix64(state)
		m := u128(x) * u128(bound)
		lo := u64(m)
		if lo < bound {
			if lo < t {
				continue
			}
		}
		return u64(m >> 64)
	}
}

@(private = "file")
reservoir_advance_skip :: proc "contextless" (r: ^Reservoir) {
	if r.w <= 1e-300 {
		r.skip = max(u64)
		return
	}
	denom := math.ln(1.0 - r.w)
	if denom >= 0 || math.is_nan(denom) || math.is_inf(denom, 0) {
		r.skip = max(u64)
		return
	}
	s := math.floor(math.ln(rng_unit(&r.rng)) / denom)
	if s <= 0 || math.is_nan(s) {
		r.skip = 0
	} else if s >= f64(max(u64) / 2) {
		r.skip = max(u64)
	} else {
		r.skip = u64(s)
	}
}

@(private = "file")
reservoir_init :: proc(r: ^Reservoir, k: int, seed: u64, seed_set: bool, h: ^query.Heap, alloc: runtime.Allocator) -> bool {
	s := seed
	if !seed_set {
		buf: [8]u8
		runtime.rand_bytes(buf[:])
		s = transmute(u64)buf
	}
	// Grow lazily up to `k` so `--sample 100000000` on a tiny file never OOMs.
	slots, err := make([dynamic]Sample_Slot, 0, min(k, 256), alloc)
	if err != nil {
		return false
	}
	r^ = {
		k     = k,
		rng   = s,
		slots = slots,
		alloc = alloc,
		h     = h,
	}
	return true
}

@(private = "file")
slot_clear :: proc(r: ^Reservoir, s: ^Sample_Slot) {
	if len(s.raw) > 0 {
		delete(s.raw, r.alloc)
	}
	if len(s.header) > 0 {
		delete(s.header, r.alloc)
	}
	if s.kind == .Value {
		query.release(r.h, s.val)
	}
	s^ = {}
}

@(private = "file")
reservoir_destroy :: proc(r: ^Reservoir) {
	for &s in r.slots {
		slot_clear(r, &s)
	}
	delete(r.slots)
	r^ = {}
}

// Returns whether the current record enters the reservoir and which slot index to write.
@(private = "file")
reservoir_decide :: proc(r: ^Reservoir) -> (take: bool, slot: int, seq: u64, ok: bool) {
	seq = r.seen
	r.seen += 1
	if len(r.slots) < r.k {
		slot = len(r.slots)
		if _, aerr := append(&r.slots, Sample_Slot{}); aerr != nil {
			return false, -1, seq, false
		}
		if len(r.slots) == r.k {
			r.w = math.exp(math.ln(rng_unit(&r.rng)) / f64(r.k))
			reservoir_advance_skip(r)
		}
		return true, slot, seq, true
	}
	if r.skip > 0 {
		r.skip -= 1
		return false, -1, seq, true
	}
	slot = int(rng_below(&r.rng, u64(r.k)))
	r.w *= math.exp(math.ln(rng_unit(&r.rng)) / f64(r.k))
	reservoir_advance_skip(r)
	return true, slot, seq, true
}

@(private = "file")
reservoir_put_raw :: proc(
	r: ^Reservoir,
	slot_idx: int,
	kind: Sample_Slot_Kind,
	seq: u64,
	line_no: i64,
	fidx: int,
	disp: string,
	sp: engine.Spec,
	raw_bytes: []u8,
	header: []u8,
	ro: tape.Options,
	xml_desc: ^engine.Schema_Description,
	xml_arr: tape.Xml_Arrays,
) -> bool {
	slot := &r.slots[slot_idx]
	slot_clear(r, slot)
	cloned, cerr := slice.clone(raw_bytes, r.alloc)
	if cerr != nil {
		return false
	}
	hdr_copy: []u8
	if len(header) > 0 {
		hc, herr := slice.clone(header, r.alloc)
		if herr != nil {
			delete(cloned, r.alloc)
			return false
		}
		hdr_copy = hc
	}
	slot^ = {
		kind     = kind,
		seq      = seq,
		line_no  = line_no,
		file_idx = fidx,
		disp     = disp,
		sp       = sp,
		header   = hdr_copy,
		raw      = cloned,
		ro       = ro,
		xml_desc = xml_desc,
		xml_arr  = xml_arr,
	}
	return true
}

@(private = "file")
reservoir_put_value :: proc(
	r: ^Reservoir,
	slot_idx: int,
	seq: u64,
	line_no: i64,
	fidx: int,
	disp: string,
	sp: engine.Spec,
	val: query.Value,
) -> bool {
	slot := &r.slots[slot_idx]
	slot_clear(r, slot)
	slot^ = {
		kind     = .Value,
		seq      = seq,
		line_no  = line_no,
		file_idx = fidx,
		disp     = disp,
		sp       = sp,
		val      = val,
	}
	return true
}

@(private = "file")
is_ascii_blank :: #force_inline proc "contextless" (b: []u8) -> bool {
	if len(b) == 0 {
		return true
	}
	if b[0] > ' ' {
		return false
	}
	for c in b {
		if c != ' ' && c != '\t' && c != '\r' && c != '\n' {
			return false
		}
	}
	return true
}

@(private = "file")
strip_trailing_cr :: #force_inline proc "contextless" (b: []u8) -> []u8 {
	if len(b) > 0 && b[len(b) - 1] == '\r' {
		return b[:len(b) - 1]
	}
	return b
}

// Fast SIMD line-skipping scanner for raw lines (`-R`), NDJSON, and simple unquoted CSV/TSV.
// Uses ASCII-only blank checks (preserving strict RFC 8259 handling of non-ASCII whitespace)
// and tight `bytes.index_byte` skip loops when `r.skip > 0`.
@(private = "file")
sample_scan_lines :: proc(
	r: ^Reservoir,
	data: []u8,
	kind: Sample_Slot_Kind,
	is_ndjson: bool,
	is_dsv: bool,
	header: []u8,
	start_line: i64,
	fidx: int,
	disp: string,
	sp: engine.Spec,
	ro: tape.Options,
) -> bool {
	rem := data
	line_no := start_line
	for len(rem) > 0 {
		// Tight skip fast-path when reservoir is full and `r.skip > 0`.
		if len(r.slots) == r.k && r.skip > 0 {
			for r.skip > 0 && len(rem) > 0 {
				nl := bytes.index_byte(rem, '\n')
				line: []u8
				if nl < 0 {
					line = rem
					rem = nil
				} else {
					line = rem[:nl]
					rem = rem[nl + 1:]
				}
				if is_ndjson {
					if is_ascii_blank(line) {
						line_no += 1
						continue
					}
				} else if is_dsv {
					if len(strip_trailing_cr(line)) == 0 {
						line_no += 1
						continue
					}
				}
				r.seen += 1
				r.skip -= 1
				line_no += 1
			}
			if len(rem) == 0 {
				break
			}
		}

		nl := bytes.index_byte(rem, '\n')
		line: []u8
		if nl < 0 {
			line = rem
			rem = nil
		} else {
			line = rem[:nl]
			rem = rem[nl + 1:]
		}
		if kind == .Raw_Line {
			line = strip_trailing_cr(line)
		} else if is_ndjson {
			if is_ascii_blank(line) {
				line_no += 1
				continue
			}
		} else if is_dsv {
			line = strip_trailing_cr(line)
			if len(line) == 0 {
				line_no += 1
				continue
			}
		}
		take, slot, seq, dok := reservoir_decide(r)
		if !dok {
			return false
		}
		if take {
			if !reservoir_put_raw(r, slot, kind, seq, line_no, fidx, disp, sp, line, header, ro, nil, .Auto) {
				return false
			}
		}
		line_no += 1
	}
	return true
}

// Streaming O(k)-memory stdin sampler for piped `-R` and NDJSON.
@(private = "file")
sample_scan_piped_lines :: proc(
	r: ^Reservoir,
	o: ^Options,
	sp: engine.Spec,
	is_raw: bool,
	is_ndjson: bool,
	is_dsv: bool,
	no_header: bool,
	seq_out: bool,
	ro: tape.Options,
	qw: ^Quarantine_Writer,
	skipped_bad: ^i64,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (handled: bool, ok: bool, data_err: bool) {
	bs, bok := byte_stream_open("-", nil, stderr_w, alloc)
	if !bok {
		return true, false, false
	}
	defer byte_stream_close(&bs)
	bs.flush_before_read = osink
	dok, cerr := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, false, "-", opts = o, spec_hint = sp)
	if !dok {
		return true, false, cerr
	}
	if !is_raw {
		_ = byte_stream_strip_leading_bom(&bs)
	}

	line_buf := make([dynamic]u8, 0, 256, alloc)
	defer delete(line_buf)
	hdr: []u8
	defer if len(hdr) > 0 { delete(hdr, alloc) }
	need_hdr := is_dsv && !no_header
	line_no := i64(1)
	rec_no := i64(0)
	kind := Sample_Slot_Kind.Raw_Line if is_raw else .Raw_Record

	for {
		clear(&line_buf)
		got_line := false
		for {
			rem := byte_stream_unread(&bs)
			if len(rem) == 0 {
				if bs.eof { break }
				if !byte_stream_fill(&bs) { break }
				rem = byte_stream_unread(&bs)
				if len(rem) == 0 { break }
			}
			got_line = true
			if nl := bytes.index_byte(rem, '\n'); nl >= 0 {
				if _, aerr := append(&line_buf, ..rem[:nl]); aerr != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return true, false, true
				}
				byte_stream_consume(&bs, nl + 1)
				break
			}
			if _, aerr := append(&line_buf, ..rem); aerr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, false, true
			}
			byte_stream_consume(&bs, len(rem))
		}
		if !got_line {
			break
		}
		line := line_buf[:]
		if is_raw {
			line = strip_trailing_cr(line)
		} else if is_ndjson {
			if is_ascii_blank(line) {
				line_no += 1
				continue
			}
			rec_no += 1
			err: tape.Error
			if has_utf8_bom(line) {
				err = tape.Fault{at = 0, kind = .Bad_Char}
			} else if ro.dups == .Refuse {
				doc, berr := engine.build(line, sp, ro, alloc)
				err = berr
				if berr == nil { tape.destroy_document(&doc) }
			} else {
				err = engine.validate(line, sp, ro, alloc)
			}
			if err != nil {
				_ = out_stream_flush(osink)
				_ = print_tape_error(stderr_w, "<stdin>", err, line, sp, ignoring = o.skip_bad, line_offset = line_no - 1)
				if qw != nil && qw.active {
					_ = quarantine_write_bad(qw, rec_no, "<stdin>", err, line, sp, alloc, line_offset = line_no - 1)
				}
				if inband_stream_errors(o) {
					_ = stream_error_write_bad(osink, rec_no, "<stdin>", err, line, sp, alloc, redact = len(o.redact_paths) > 0, seq = seq_out, line_offset = line_no - 1)
				}
				if o.skip_bad {
					if skipped_bad != nil { skipped_bad^ += 1 }
					line_no += 1
					continue
				}
				return true, false, true
			}
		} else if is_dsv {
			line = strip_trailing_cr(line)
			if len(line) == 0 {
				line_no += 1
				continue
			}
			if need_hdr {
				hc, herr := slice.clone(line, alloc)
				if herr != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return true, false, true
				}
				hdr = hc
				need_hdr = false
				line_no += 1
				continue
			}
		}
		take, slot, seq, rdok := reservoir_decide(r)
		if !rdok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return true, false, true
		}
		if take {
			if !reservoir_put_raw(r, slot, kind, seq, line_no, 0, "<stdin>", sp, line, hdr, ro, nil, .Auto) {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return true, false, true
			}
		}
		line_no += 1
	}
	if bs.budget_exceeded {
		fmt.wprintln(stderr_w, "stury: budget exceeded (<stdin>): input exceeds memory limit (--max-memory)")
		return true, false, true
	}
	if bs.err != nil {
		fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(bs.err))
		return true, false, false
	}
	return true, true, false
}

@(private = "file")
sample_scan_framed_records :: proc(
	r: ^Reservoir,
	o: ^Options,
	seq_out: bool,
	data: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	skip_bad: bool,
	is_tabular: bool,
	no_header: bool,
	fidx: int,
	disp: string,
	xml_desc: ^engine.Schema_Description,
	xml_arr: tape.Xml_Arrays,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	skipped_bad: ^i64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (ok: bool, data_err: bool) {
	if fr == .Seq && !skip_bad && !seq_has_valid_leading_rs(data) {
		if osink != nil { _ = out_stream_flush(osink) }
		_ = report_seq_missing_rs(stderr_w, disp)
		return false, false
	}

	eff_skip := skip_bad || fr == .Seq
	// Validate every framed record before admitting it into the reservoir so bad records
	// never poison `r.seen`/slots, always reach `--quarantine`, and fail without `--skip-bad`.
	rl, rok := rec_loop_open(data, sp, fr, ro, eff_skip, disp, io.Writer{}, alloc)
	if !rok {
		if osink != nil { _ = out_stream_flush(osink) }
		_ = print_tape_error(stderr_w, disp, rl.open_err, data, sp)
		return false, true
	}
	defer rec_loop_close(&rl)

	// `dsv.records_open` already consumed leading comments and the header row up to `rl.recs.pos`.
	// Extract the exact header bytes here so data row 1 from `rec_loop_next` is never dropped.
	hdr: []u8
	if is_tabular && !no_header && rl.recs != nil && rl.recs.pos > 0 {
		hdr = data[:rl.recs.pos]
	}

	rec_no := i64(0)
	file_last_nl := bytes.last_index_byte(data, '\n')
	scan_pos, scan_nl := u64(0), i64(0)
	for {
		rec, rinfo, nerr, more := rec_loop_next(&rl)
		if !more {
			break
		}
		rec_no += 1
		if nerr != nil {
			if osink != nil { _ = out_stream_flush(osink) }
			_ = print_tape_error(stderr_w, disp, nerr, data, sp, ignoring = eff_skip)
			if qw != nil && qw.active {
				_ = quarantine_write_bad(qw, rec_no, disp, nerr, rec, sp, alloc, data)
			}
			if inband_stream_errors(o) {
				_ = stream_error_write_bad(osink, rec_no, disp, nerr, rec, sp, alloc, redact = len(o.redact_paths) > 0, seq = seq_out, place_src = data)
			}
			if skip_bad {
				if skipped_bad != nil { skipped_bad^ += 1 }
				continue
			}
			if fr == .Seq {
				continue
			}
			return false, true
		}
		if ro.dups == .Refuse && !is_tabular {
			if doc, berr := engine.build(rec, sp, ro, alloc); berr != nil {
				if osink != nil { _ = out_stream_flush(osink) }
				_ = print_tape_error(stderr_w, disp, berr, rec, sp, ignoring = eff_skip, place_src = data, place_off = rinfo.lo)
				if qw != nil && qw.active {
					_ = quarantine_write_bad(qw, rec_no, disp, berr, rec, sp, alloc, data, rinfo.lo)
				}
				if inband_stream_errors(o) {
					_ = stream_error_write_bad(osink, rec_no, disp, berr, rec, sp, alloc, redact = len(o.redact_paths) > 0, seq = seq_out, place_src = data, place_off = rinfo.lo)
				}
				if skip_bad {
					if skipped_bad != nil { skipped_bad^ += 1 }
					continue
				}
				if fr == .Seq {
					continue
				}
				return false, true
			} else {
				tape.destroy_document(&doc)
			}
		}
		line_no := compute_input_line_number(data, rinfo.hi, file_last_nl, &scan_pos, &scan_nl)
		take, slot, seq, dok := reservoir_decide(r)
		if !dok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return false, true
		}
		if take {
			if !reservoir_put_raw(r, slot, .Raw_Record, seq, line_no, fidx, disp, sp, rec, hdr, ro, xml_desc, xml_arr) {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return false, true
			}
		}
	}
	if rl.tail_err != nil {
		if osink != nil { _ = out_stream_flush(osink) }
		_ = print_tape_error(stderr_w, disp, rl.tail_err, data, sp)
		return false, true
	}
	return true, false
}

@(private = "file")
sample_ensure_owned_doc :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	view: ^Input_View,
	dv: ^query.Value,
	doc_taken: ^bool,
) -> bool {
	if dv.kind != .Absent {
		return true
	}
	if .Owns_Src not_in doc.flags && len(doc.src) > 0 {
		if view != nil && view.backing == .Heap && raw_data(doc.src) == raw_data(view.data) && len(doc.src) == len(view.data) && view.alloc == doc.allocator {
			doc.flags += {.Owns_Src}
			view.backing = .Borrowed
			view.data = nil
		} else {
			cloned, cerr := slice.clone(doc.src, doc.allocator)
			if cerr != nil {
				return false
			}
			doc.src = cloned
			doc.flags += {.Owns_Src}
		}
	}
	v, st := query.document_value(h, doc^, owned = true)
	if st != .Ok {
		return false
	}
	dv^ = v
	doc_taken^ = true
	return true
}

// Fast O(k * log(n/k)) element sampler for a single built document whose root is `.Array`
// (JSON arrays, Parquet, Arrow, XLSX, ODS), using tape child skips without decoding skipped items.
// Keeps sampled elements as owned `.Node` values so format provenance (e.g. non-finite guard) is preserved.
@(private = "file")
sample_scan_document :: proc(
	r: ^Reservoir,
	doc: ^tape.Document,
	view: ^Input_View,
	fidx: int,
	disp: string,
	sp: engine.Spec,
	h: ^query.Heap,
) -> (ok: bool, doc_taken: bool) {
	if len(doc.nodes) == 0 {
		return true, false
	}
	dv := query.ABSENT
	if doc.nodes[tape.ROOT].kind != .Array {
		take, slot, seq, dok := reservoir_decide(r)
		if !dok { return false, false }
		if !take {
			return true, false
		}
		if !sample_ensure_owned_doc(h, doc, view, &dv, &doc_taken) {
			return false, doc_taken
		}
		if !reservoir_put_value(r, slot, seq, 1, fidx, disp, sp, dv) {
			query.release(h, dv)
			return false, doc_taken
		}
		return true, doc_taken
	}

	defer if dv.kind != .Absent { query.release(h, dv) }

	tr := tape.Reader{doc = doc}
	ch, ch_pres, ch_err := tape.children(tr, tape.ROOT, r.alloc)
	if ch_err != nil || ch_pres != .Found {
		return ch_err == nil, false
	}
	defer tape.destroy_children(&ch)
	elem_idx := i64(0)
	for {
		_, cur, pres := tape.next_child(tr, &ch)
		if pres != .Found {
			break
		}
		take, slot, seq, dok := reservoir_decide(r)
		if !dok { return false, doc_taken }
		if take {
			if !sample_ensure_owned_doc(h, doc, view, &dv, &doc_taken) {
				return false, doc_taken
			}
			tr.doc = &(^query.Doc_Block)(dv.p).doc
			nv := query.retain(query.Value{p = dv.p, n = u32(cur), kind = .Node, held = dv.held})
			if !reservoir_put_value(r, slot, seq, elem_idx + 1, fidx, disp, sp, nv) {
				query.release(h, nv)
				return false, doc_taken
			}
		}
		elem_idx += 1
	}
	return true, doc_taken
}

@(private = "file")
build_slot_value :: proc(
	slot: ^Sample_Slot,
	h: ^query.Heap,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	with_attrs := false,
) -> (val: query.Value, ok: bool) {
	switch slot.kind {
	case .Empty:
		return query.ABSENT, false
	case .Value:
		v := slot.val
		slot.val = query.ABSENT
		slot.kind = .Empty
		return v, true
	case .Raw_Line:
		tv, st := query.text_value(h, string(slot.raw))
		if st != .Ok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return query.ABSENT, false
		}
		return tv, true
	case .Raw_Record:
		fe, _ := engine.entry_of_spec(slot.sp)
		src := slot.raw
		joined: []u8
		if len(slot.header) > 0 {
			need_nl := slot.header[len(slot.header) - 1] != '\n'
			jlen := len(slot.header) + (1 if need_nl else 0) + len(slot.raw)
			jbuf, jerr := make([]u8, jlen, alloc)
			if jerr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return query.ABSENT, false
			}
			copy(jbuf[:len(slot.header)], slot.header)
			pos := len(slot.header)
			if need_nl {
				jbuf[pos] = '\n'
				pos += 1
			}
			copy(jbuf[pos:], slot.raw)
			joined = jbuf
			src = joined
		}
		defer if len(joined) > 0 { delete(joined, alloc) }

		doc, berr := engine.build(src, slot.sp, slot.ro, alloc)
		if berr != nil {
			_ = print_tape_error(stderr_w, slot.disp, berr, src, slot.sp)
			return query.ABSENT, false
		}
		if slot.xml_arr == .Schema && slot.xml_desc != nil {
			if aerr := engine.apply_xml_arrays(&doc, .Schema, slot.xml_desc, alloc); aerr != nil {
				tape.destroy_document(&doc)
				_ = print_tape_error(stderr_w, slot.disp, aerr, src, slot.sp)
				return query.ABSENT, false
			}
		}
		if with_attrs && doc.format != nil && .Attribute in doc.format.facts {
			if aerr := engine.materialize_attrs(&doc, alloc); aerr != nil {
				tape.destroy_document(&doc)
				_ = print_tape_error(stderr_w, slot.disp, aerr, src, slot.sp)
				return query.ABSENT, false
			}
		}

		// Transfer `src` ownership to `doc` when borrowed so `dv` stays an owned `.Node`
		// (preserving format provenance for non-finite guards without deep-copy detachment).
		if .Owns_Src not_in doc.flags && len(src) > 0 && raw_data(doc.src) == raw_data(src) && len(doc.src) == len(src) {
			doc.flags += {.Owns_Src}
			if len(joined) > 0 {
				joined = nil
			} else {
				slot.raw = nil
			}
		} else if .Owns_Src not_in doc.flags && len(doc.src) > 0 {
			cloned, cerr := slice.clone(doc.src, doc.allocator)
			if cerr != nil {
				tape.destroy_document(&doc)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return query.ABSENT, false
			}
			doc.src = cloned
			doc.flags += {.Owns_Src}
		}
		is_arr := len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array
		dv, dst := query.document_value(h, doc, owned = true)
		if dst != .Ok {
			tape.destroy_document(&doc)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return query.ABSENT, false
		}
		// Tabular formats (headed OR `--no-header` CSV/TSV) build a 1-element array `[row]`.
		if fe.tabular && is_arr {
			row_v, es := query.element(h, dv, 0)
			if es != .Ok {
				query.release(h, dv)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return query.ABSENT, false
			}
			if row_v.kind != .Absent {
				query.release(h, dv)
				return row_v, true
			}
		}
		return dv, true
	}
	return query.ABSENT, false
}

@(private = "file")
sort_reservoir_by_seq :: proc "contextless" (slots: []Sample_Slot) {
	n := len(slots)
	for gap := n / 2; gap > 0; gap /= 2 {
		for i := gap; i < n; i += 1 {
			tmp := slots[i]
			j := i
			for j >= gap && slots[j - gap].seq > tmp.seq {
				slots[j] = slots[j - gap]
				j -= gap
			}
			slots[j] = tmp
		}
	}
}

@(private)
run_sampled_query :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	paths: []string,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	xml_sc_cache: ^Schema_Cache,
	want_csv_hint: bool,
	csv_hint_emitted: ^bool,
) -> int {
	resv: Reservoir
	if !reservoir_init(&resv, o.sample, o.seed, o.seed_set, &worker.h, alloc) {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer reservoir_destroy(&resv)

	has_cfg_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0
	has_open_err := false
	skipped_bad := i64(0)

	for p, fidx in paths {
		disp := "<stdin>" if p == "-" else p
		file_o := o^
		fp: File_Policy
		if has_cfg_rules {
			fp = resolve_file_policy(o, p, alloc)
			file_o = options_with_policy(o, &fp)
		}
		defer if has_cfg_rules { file_policy_destroy(&fp) }

		explicit_spec := file_spec_is_explicit(&file_o, p, alloc)
		sp, fr := detect_file_spec(&file_o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)

		// O(k)-memory streaming path for piped stdin on line-framed inputs (`-R`, NDJSON).
		if p == "-" && stdin_override == nil && !stdin_is_regular(alloc) && (o.raw_input || (fe.id == .Json && fr == .Lines)) {
			if want_csv_hint && !csv_hint_emitted^ {
				maybe_emit_csv_infer_hint(&file_o, sp, true, csv_hint_emitted, stderr_w)
			}
			ro := read_opts_of(&file_o, sp, nil)
			if handled, sok, derr := sample_scan_piped_lines(&resv, &file_o, sp, o.raw_input, fe.id == .Json && fr == .Lines, false, false, cfg.seq, ro, qw, &skipped_bad, osink, stderr_w, alloc); handled {
				if !sok {
					return EXIT_RUNTIME if derr else EXIT_USAGE
				}
				continue
			}
		}

		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe), opts = &file_o, spec_hint = sp if explicit_spec else nil)
		if !rok {
			if v.data_err {
				return EXIT_RUNTIME
			}
			has_open_err = true
			continue
		}
		if !explicit_spec && !o.raw_input {
			sp, fr, _ = resolve_input_spec(&file_o, p, v.data, alloc)
			fe, _ = engine.entry_of_spec(sp)
		}
		if want_csv_hint && !csv_hint_emitted^ {
			maybe_emit_csv_infer_hint(&file_o, sp, true, csv_hint_emitted, stderr_w)
		}

		if o.raw_input {
			ok := sample_scan_lines(&resv, v.data, .Raw_Line, false, false, nil, 1, fidx, disp, sp, {})
			input_view_release(&v)
			if !ok {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
			continue
		}

		if !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
			input_view_release(&v)
			return EXIT_USAGE
		}
		file_xml_desc: ^engine.Schema_Description
		if file_o.xml_arrays == .Schema && file_o.schema_file != "" && .Xml_Arrays in fe.caps && xml_sc_cache != nil {
			fsc, fsc_ok := schema_cache_get(xml_sc_cache, &file_o, file_o.schema_file, stderr_w, stdin_override, strict_ddl_checks = false)
			if !fsc_ok {
				input_view_release(&v)
				return EXIT_USAGE
			}
			file_xml_desc = fsc.description
		}
		ro := read_opts_of(&file_o, sp, nil, xml_transcoded = v.transcoded)

		is_framed := fr == .Lines || fr == .Seq || fr == .Concatenated || fe.tabular
		if is_framed {
			ok, derr := sample_scan_framed_records(&resv, &file_o, cfg.seq, v.data, sp, fr, ro, file_o.skip_bad, fe.tabular, file_o.dsv_in.no_header, fidx, disp, file_xml_desc, file_o.xml_arrays, qw, osink, &skipped_bad, stderr_w, alloc)
			input_view_release(&v)
			if !ok {
				return EXIT_RUNTIME if derr else EXIT_USAGE
			}
			continue
		}

		// Single-document or columnar format (JSON array/object, Parquet, Arrow, XLSX, ODS, TOML, XML, HTML).
		// If the format supports `.Concat_Promote` (e.g. default JSON / YAML) and `engine.build` fails
		// due to concatenated JSON objects or multi-doc YAML (`---`), fall back to `.Concatenated` framed sampling.
		doc, berr := engine.build(v.data, sp, ro, alloc)
		if berr != nil {
			if promoted := promote_single_framing(fe, fr); promoted == .Concatenated {
				ok, derr := sample_scan_framed_records(&resv, &file_o, cfg.seq, v.data, sp, .Concatenated, ro, file_o.skip_bad, false, false, fidx, disp, file_xml_desc, file_o.xml_arrays, qw, osink, &skipped_bad, stderr_w, alloc)
				input_view_release(&v)
				if !ok {
					return EXIT_RUNTIME if derr else EXIT_USAGE
				}
				continue
			}
			_ = print_tape_error(stderr_w, disp, berr, v.data, sp)
			input_view_release(&v)
			return EXIT_RUNTIME
		}
		if file_o.xml_arrays == .Schema && file_xml_desc != nil {
			if aerr := engine.apply_xml_arrays(&doc, .Schema, file_xml_desc, alloc); aerr != nil {
				tape.destroy_document(&doc)
				_ = print_tape_error(stderr_w, disp, aerr, v.data, sp)
				input_view_release(&v)
				return EXIT_RUNTIME
			}
		}
		if file_o.with_attrs && doc.format != nil && .Attribute in doc.format.facts {
			if aerr := engine.materialize_attrs(&doc, alloc); aerr != nil {
				tape.destroy_document(&doc)
				_ = print_tape_error(stderr_w, disp, aerr, v.data, sp)
				input_view_release(&v)
				return EXIT_RUNTIME
			}
		}
		if wdf := watch_facts_for(&file_o, cfg, sp, aux_set_source_facts(sh)); wdf != {} {
			if doc_dr := doc.present - cfg.target_facts; (doc_dr & wdf) != {} {
				maybe_write_dropped_facts(&file_o, nil, stderr_w, disp, doc_dr)
			}
		}
		sok, doc_taken := sample_scan_document(&resv, &doc, &v, fidx, disp, sp, &worker.h)
		if !doc_taken {
			tape.destroy_document(&doc)
		}
		input_view_release(&v)
		if !sok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	}

	filled := len(resv.slots)
	sort_reservoir_by_seq(resv.slots[:filled])

	ex := cw_extra(worker)
	if o.slurp {
		arr, ast := query.make_array(&worker.h, filled)
		if ast != .Ok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		for i in 0 ..< filled {
			v, vok := build_slot_value(&resv.slots[i], &worker.h, stderr_w, alloc, o.with_attrs)
			if !vok {
				if o.skip_bad {
					skipped_bad += 1
					continue
				}
				query.release(&worker.h, arr)
				return EXIT_RUNTIME
			}
			if pst := query.append_owned(&worker.h, &arr, v); pst != .Ok {
				query.release(&worker.h, arr)
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
		}
		disp := resv.slots[0].disp if filled > 0 else "<stdin>"
		ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, 1
		meta := engine.Record_Meta{file_index = 0, file_path = disp, record_index = 0}
		ee: engine.Exec_Error
		if sh.lang == .Sql {
			ee = stury.session_eval_sql_value(worker, arr, false, meta, emit)
			query.release(&worker.h, arr)
			if ee == .None && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline {
				if cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, osink, alloc) {
					return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_RUNTIME, false)
				}
				_, ee = stury.session_finish_sql_pipeline(worker, emit, disp)
			}
		} else {
			ee = stury.session_run_jq_value(worker, &worker.run, arr, meta, emit, true)
			if ee == .Failed {
				report_jq_record_error(sh, worker, meta, true)
			} else {
				stury.session_merge_outcome(&sh.session, worker, stury.order_key_of(meta), ee, true, rec_failed = false)
			}
		}
		if ee == .Halted {
			code := emit_halt_outcome(sh, worker, osink, stderr_w)
			return flush_and_teardown(worker, osink, stderr_w, alloc, code, code == EXIT_OK && !has_open_err)
		}
		if osink.failed { return report_out_stream_error(osink, stderr_w) }
		if ee != .None && ee != .Stopped {
			_ = out_stream_flush(osink)
			fcode := handle_shared_result(o, sh, {err = ee}, disp, nil, engine.spec_of_id(.Json), stderr_w, alloc)
			return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false)
		}
		had_bad := skipped_bad > 0
		if had_bad && stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", skipped_bad, "" if skipped_bad == 1 else "s")
		}
		flush_end := !has_open_err && !had_bad && !(qw != nil && qw.write_failed)
		if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_end); tcode != EXIT_OK {
			if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
			return tcode
		}
		if !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
		if has_open_err || (qw != nil && qw.write_failed) { return EXIT_USAGE }
		if had_bad { return EXIT_RUNTIME }
		return finalize_shared_status(o, sh, osink, stderr_w)
	}

	has_exec_err := false
	for i in 0 ..< filled {
		slot := &resv.slots[i]
		v, vok := build_slot_value(slot, &worker.h, stderr_w, alloc, o.with_attrs)
		if !vok {
			if o.skip_bad {
				skipped_bad += 1
				continue
			}
			return flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_RUNTIME, false)
		}
		ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = slot.disp, slot.disp, slot.line_no
		meta := engine.Record_Meta{file_index = slot.file_idx, file_path = slot.disp, record_index = u64(i)}
		ee: engine.Exec_Error
		if sh.lang == .Jsonpath {
			ee = stury.session_eval_jp_value(worker, v, meta, emit)
			query.release(&worker.h, v)
		} else if sh.lang == .Sql {
			ee = stury.session_eval_sql_value(worker, v, true, meta, emit)
			query.release(&worker.h, v)
		} else {
			ee = stury.session_run_jq_value(worker, &worker.run, v, meta, emit, true)
			if ee == .Failed {
				report_jq_record_error(sh, worker, meta, true)
				has_exec_err = true
				ee = .None
			} else {
				stury.session_merge_outcome(&sh.session, worker, stury.order_key_of(meta), ee, true, rec_failed = false)
			}
		}
		if ee == .Halted {
			code := emit_halt_outcome(sh, worker, osink, stderr_w)
			return flush_and_teardown(worker, osink, stderr_w, alloc, code, code == EXIT_OK && !has_open_err)
		}
		if osink.failed { return report_out_stream_error(osink, stderr_w) }
		if ee == .Stopped {
			break
		}
		if ee != .None {
			_ = out_stream_flush(osink)
			fcode := handle_shared_result(o, sh, {err = ee}, slot.disp, nil, slot.sp, stderr_w, alloc)
			return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false)
		}
	}

	if o.sql && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline && !has_open_err && !has_exec_err && !osink.failed {
		if cfg.to_tabular && !ensure_tab_writer(o, cfg, worker, osink, alloc) {
			has_exec_err = true
		} else {
			wfn := ex.file_name if ex != nil else ""
			if _, fee := stury.session_finish_sql_pipeline(worker, emit, wfn); fee != .None && fee != .Stopped {
				_ = out_stream_flush(osink)
				fcode := handle_shared_result(o, sh, {err = fee}, wfn if wfn != "" else "<sql>", nil, engine.spec_of_id(.Json), stderr_w, alloc)
				return flush_and_teardown(worker, osink, stderr_w, alloc, fcode, false)
			}
		}
	}

	had_bad := skipped_bad > 0
	if had_bad && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", skipped_bad, "" if skipped_bad == 1 else "s")
	}
	flush_end := !has_open_err && !has_exec_err && !had_bad && !(qw != nil && qw.write_failed)
	if tcode := finish_query_writers(worker, osink, stderr_w, alloc, flush_render = flush_end); tcode != EXIT_OK {
		if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
		return tcode
	}
	if !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
	if has_open_err || (qw != nil && qw.write_failed) { return EXIT_USAGE }
	if has_exec_err || had_bad { return EXIT_RUNTIME }
	return finalize_shared_status(o, sh, osink, stderr_w)
}
