package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:math"
import "core:os"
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

// Fast SIMD line-skipping scanner for raw lines (`-R`), using tight `bytes.index_byte`
// skip loops when `r.skip > 0`.
@(private = "file")
sample_scan_lines :: proc(r: ^Reservoir, data: []u8, fidx: int, disp: string, sp: engine.Spec) -> bool {
	rem := data
	line_no := i64(1)
	for len(rem) > 0 {
		// Tight skip fast-path when reservoir is full and `r.skip > 0`.
		if len(r.slots) == r.k && r.skip > 0 {
			for r.skip > 0 && len(rem) > 0 {
				nl := bytes.index_byte(rem, '\n')
				rem = nil if nl < 0 else rem[nl + 1:]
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
		line = strip_trailing_cr(line)
		take, slot, seq, dok := reservoir_decide(r)
		if !dok {
			return false
		}
		if take {
			if !reservoir_put_raw(r, slot, .Raw_Line, seq, line_no, fidx, disp, sp, line, nil, {}, nil, .Auto) {
				return false
			}
		}
		line_no += 1
	}
	return true
}

@(private = "file")
Sample_Pipe_Mode :: enum u8 {
	Raw_Lines,
	Ndjson,
	Dsv,
	Seq,
	Json_Values,
}

@(private = "file")
Sample_Pipe_Ctx :: struct {
	r:           ^Reservoir,
	o:           ^Options,
	sp:          engine.Spec,
	ro:          tape.Options,
	fidx:        int,
	seq_out:     bool,
	qw:          ^Quarantine_Writer,
	skipped_bad: ^i64,
	osink:       ^Out_Stream,
	stderr_w:    io.Writer,
	alloc:       runtime.Allocator,
}

@(private = "file")
sample_open_stdin_stream :: proc(
	o: ^Options,
	sp: engine.Spec,
	strip_bom: bool,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (bs: Byte_Stream, ok: bool, data_err: bool) {
	bs, ok = byte_stream_open("-", nil, stderr_w, alloc)
	if !ok {
		return {}, false, false
	}
	bs.flush_before_read = osink
	if o.budget.memory > 0 { bs.max_buf = o.budget.memory }
	dok, cerr := byte_stream_decompress_if_needed(&bs, "<stdin>", o.budget.memory, stderr_w, false, "-", opts = o, spec_hint = sp)
	if !dok {
		byte_stream_close(&bs)
		return {}, false, cerr
	}
	if strip_bom {
		_ = byte_stream_strip_leading_bom(&bs)
	}
	return bs, true, false
}

@(private = "file")
sample_check_read_err :: proc(bs: ^Byte_Stream, rerr: os.Error, stderr_w: io.Writer) -> (ok: bool, data_err: bool) {
	if rerr != nil {
		if _, is_oom := rerr.(runtime.Allocator_Error); is_oom {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return false, true
		}
		fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(rerr))
		return false, false
	}
	if bs.budget_exceeded {
		fmt.wprintln(stderr_w, "stury: budget exceeded (<stdin>): input exceeds memory limit (--max-memory)")
		return false, true
	}
	return true, false
}

@(private = "file")
sample_report_bad :: proc(
	p: ^Sample_Pipe_Ctx,
	rec_no: i64,
	err: tape.Error,
	rec: []u8,
	line_offset: i64,
	ignoring: bool,
	seq: bool,
	located_msg := "",
	located_off: u64 = 0,
	err_src: []u8 = nil,
	err_line_offset_override: Maybe(i64) = nil,
) {
	report_stream_bad_record(
		p.o, p.osink, p.qw, p.stderr_w, "<stdin>", rec_no, err, rec, p.sp, p.alloc,
		ignoring = ignoring, seq_out = seq, line_offset = line_offset,
		located_msg = located_msg, located_off = located_off,
		err_src = err_src, err_line_offset_override = err_line_offset_override,
	)
	if p.o.skip_bad && p.skipped_bad != nil {
		p.skipped_bad^ += 1
	}
}

@(private = "file")
sample_admit_raw :: proc(
	r: ^Reservoir,
	kind: Sample_Slot_Kind,
	line_no: i64,
	fidx: int,
	disp: string,
	sp: engine.Spec,
	raw, hdr: []u8,
	ro: tape.Options,
	stderr_w: io.Writer,
	xml_desc: ^engine.Schema_Description = nil,
	xml_arr: tape.Xml_Arrays = .Auto,
) -> bool {
	take, slot, seq, dok := reservoir_decide(r)
	if !dok || (take && !reservoir_put_raw(r, slot, kind, seq, line_no, fidx, disp, sp, raw, hdr, ro, xml_desc, xml_arr)) {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return false
	}
	return true
}

@(private = "file")
sample_validate_json_record :: proc(span: []u8, sp: engine.Spec, ro: tape.Options, alloc: runtime.Allocator) -> tape.Error {
	if has_utf8_bom(span) {
		return tape.Fault{at = 0, kind = .Bad_Char}
	}
	if ro.dups == .Refuse {
		doc, berr := engine.build(span, sp, ro, alloc)
		if berr == nil { tape.destroy_document(&doc) }
		return berr
	}
	return engine.validate(span, sp, ro, alloc)
}

@(private = "file")
sample_piped_json_record :: proc(p: ^Sample_Pipe_Ctx, span: []u8, line_no, rec_no: i64, always_skip := false) -> (ok: bool, data_err: bool) {
	if err := sample_validate_json_record(span, p.sp, p.ro, p.alloc); err != nil {
		sample_report_bad(p, rec_no, err, span, line_no - 1, ignoring = always_skip || p.o.skip_bad, seq = always_skip || p.seq_out)
		if always_skip || p.o.skip_bad {
			return true, false
		}
		return false, true
	}
	if !sample_admit_raw(p.r, .Raw_Record, line_no, p.fidx, "<stdin>", p.sp, span, nil, p.ro, p.stderr_w) {
		return false, true
	}
	return true, false
}

// Streaming O(k)-memory stdin sampler for `-R`, NDJSON, DSV rows, RFC 7464 `--seq`, and
// top-level JSON values. Stdin is consumed record-by-record into the reservoir instead of
// draining whole; for `.Json_Values` a probed non-JSON format hands the drained bytes back
// via `fallback_view` (`handled = false, ok = true`).
@(private = "file")
sample_scan_piped_stdin :: proc(
	p: ^Sample_Pipe_Ctx,
	mode: Sample_Pipe_Mode,
	fallback_view: ^Input_View,
) -> (handled: bool, ok: bool, data_err: bool) {
	bs, bok, oerr := sample_open_stdin_stream(p.o, p.sp, mode != .Raw_Lines, p.osink, p.stderr_w, p.alloc)
	if !bok {
		return true, false, oerr
	}
	defer byte_stream_close(&bs)

	buf := make([dynamic]u8, 0, 256 if (mode == .Raw_Lines || mode == .Ndjson) else 1024, p.alloc)
	defer delete(buf)
	rec_no := i64(0)

	switch mode {
	case .Raw_Lines, .Ndjson:
		line_no := i64(1)
		for {
			line: []u8
			has, _, rerr := byte_stream_next_delim_span(&bs, '\n', &line, &buf, false)
			if rok, derr := sample_check_read_err(&bs, rerr, p.stderr_w); !rok {
				return true, false, derr
			}
			if !has { break }
			if mode == .Raw_Lines {
				line = strip_trailing_cr(line)
				out_stream_note_input(p.osink, u64(len(line)))
				if !sample_admit_raw(p.r, .Raw_Line, line_no, p.fidx, "<stdin>", p.sp, line, nil, p.ro, p.stderr_w) {
					return true, false, true
				}
			} else if !is_ascii_blank(line) {
				rec_no += 1
				out_stream_note_input(p.osink, u64(len(line)))
				if jok, jderr := sample_piped_json_record(p, line, line_no, rec_no); !jok {
					return true, false, jderr
				}
			}
			line_no += 1
		}

	case .Dsv:
		fe, _ := engine.entry_of_spec(p.sp)
		is_csv := fe.id == .Csv
		comb_buf := make([dynamic]u8, 0, 1024, p.alloc)
		defer delete(comb_buf)
		hdr: []u8
		defer if len(hdr) > 0 { delete(hdr, p.alloc) }
		need_hdr := !p.o.dsv_in.no_header
		lines_before := i64(0)
		for {
			has, start_line, rerr := byte_stream_next_dsv_row(&bs, is_csv, &buf, &lines_before, lazy_quotes = .Bare_Quote in p.o.dsv_tolerate, delim = p.o.dsv_in.delimiter if p.o.dsv_in.delimiter != 0 else (u8('\t') if fe.id == .Tsv else u8(',')), comment = p.o.dsv_in.comment)
			if rok, derr := sample_check_read_err(&bs, rerr, p.stderr_w); !rok {
				return true, false, derr
			}
			if !has { break }
			out_stream_note_input(p.osink, u64(len(buf)))
			if len(bytes.trim_space(buf[:])) == 0 { continue }
			if p.o.dsv_in.comment != 0 && len(buf) > 0 && buf[0] == p.o.dsv_in.comment { continue }
			if need_hdr {
				if p.ro.dups == .Refuse {
					if hdoc, hberr := engine.build(buf[:], p.sp, p.ro, p.alloc); hberr != nil {
						_ = out_stream_flush(p.osink)
						_ = print_tape_error(p.stderr_w, "<stdin>", hberr, buf[:], p.sp, line_offset = start_line)
						return true, false, true
					} else {
						tape.destroy_document(&hdoc)
					}
				}
				hc, herr := slice.clone(buf[:], p.alloc)
				if herr != nil {
					fmt.wprintln(p.stderr_w, "stury: error: out of memory")
					return true, false, true
				}
				hdr = hc
				need_hdr = false
				continue
			}
			rec_no += 1
			clear(&comb_buf)
			if len(hdr) > 0 {
				if _, aerr := append(&comb_buf, ..hdr); aerr != nil {
					fmt.wprintln(p.stderr_w, "stury: error: out of memory")
					return true, false, true
				}
			}
			if _, aerr := append(&comb_buf, ..buf[:]); aerr != nil {
				fmt.wprintln(p.stderr_w, "stury: error: out of memory")
				return true, false, true
			}
			doc, berr := engine.build(comb_buf[:], p.sp, p.ro, p.alloc)
			if berr != nil {
				adj_err, in_row := adjust_dsv_hdr_err(berr, u64(len(hdr)))
				sample_report_bad(p, rec_no, adj_err, buf[:], start_line, ignoring = p.o.skip_bad, seq = false, err_src = buf[:] if in_row else hdr, err_line_offset_override = start_line if in_row else i64(0))
				if p.o.skip_bad { continue }
				return true, false, true
			}
			tape.destroy_document(&doc)
			if !sample_admit_raw(p.r, .Raw_Record, start_line + 1, p.fidx, "<stdin>", p.sp, buf[:], hdr, p.ro, p.stderr_w) {
				return true, false, true
			}
		}

	case .Seq:
		seen_first := false
		cur_line := i64(1)
		for {
			span: []u8
			has, had_delim, rerr := byte_stream_next_delim_span(&bs, 0x1e, &span, &buf, false)
			if rok, derr := sample_check_read_err(&bs, rerr, p.stderr_w); !rok {
				return true, false, derr
			}
			if !has { break }
			out_stream_note_input(p.osink, u64(len(span)))
			if !seen_first {
				seen_first = true
				if !had_delim && !p.o.skip_bad {
					_ = out_stream_flush(p.osink)
					_ = report_seq_missing_rs(p.stderr_w, "<stdin>")
					return true, false, false
				}
			}
			line_no := cur_line
			cur_line += count_newlines(span)
			if len(bytes.trim_space(span)) == 0 { continue }
			rec_no += 1
			if seq_is_cut_number(span, p.sp, p.ro, p.alloc) {
				f := tape.Fault{at = u64(len(span)), kind = .Bad_Number}
				sample_report_bad(p, rec_no, f, span, line_no - 1, ignoring = true, seq = true, located_msg = "Number in a text sequence has no whitespace after it", located_off = u64(len(span)))
				continue
			}
			if jok, jderr := sample_piped_json_record(p, span, line_no, rec_no, always_skip = true); !jok {
				return true, false, jderr
			}
		}

	case .Json_Values:
		if !file_spec_is_explicit(p.o, "-", p.alloc) {
			pe, _, was_probed, perr := byte_stream_probe_format(&bs, p.alloc)
			if rok, derr := sample_check_read_err(&bs, perr, p.stderr_w); !rok {
				return true, false, derr
			}
			if was_probed && pe.id != .Json {
				data, dok2, derr2 := byte_stream_take_drained(&bs, "<stdin>", p.o.budget.memory, p.stderr_w, p.alloc)
				if !dok2 {
					return true, false, derr2
				}
				fallback_view^ = {
					data       = data,
					backing    = .Heap,
					alloc      = p.alloc,
					transcoded = bs.transcoded,
				}
				return false, true, false
			}
		}

		pending: []u8
		defer if len(pending) > 0 { delete(pending, p.alloc) }
		pending_line := i64(0)
		have_pending := false
		lines_before, col_before := i64(0), i64(0)
		seen_any := false
		for {
			span: []u8
			start_line := i64(0)
			own_span := false
			if have_pending {
				have_pending, span, pending, start_line, own_span = false, pending, nil, pending_line, true
			} else {
				has, sl, _, rerr := byte_stream_next_json_value(&bs, &buf, &lines_before, &col_before)
				if rok, derr := sample_check_read_err(&bs, rerr, p.stderr_w); !rok {
					return true, false, derr
				}
				if !has { break }
				span, start_line = buf[:], sl
			}
			defer if own_span { delete(span, p.alloc) }
			out_stream_note_input(p.osink, u64(len(span)))

			if !seen_any {
				seen_any = true
				if len(span) > 0 && span[0] == '[' {
					// Peek the next value: a lone array samples its elements (single-doc
					// semantics); further values make this a framed record instead. Clone
					// first: the peek reuses `buf`, which `span` currently aliases.
					fc, fcerr := slice.clone(span, p.alloc)
					if fcerr != nil {
						fmt.wprintln(p.stderr_w, "stury: error: out of memory")
						return true, false, true
					}
					span, own_span = fc, true
					has2, sl2, _, rerr2 := byte_stream_next_json_value(&bs, &buf, &lines_before, &col_before)
					if rok, derr := sample_check_read_err(&bs, rerr2, p.stderr_w); !rok {
						return true, false, derr
					}
					if !has2 {
						doc, berr := engine.build(span, p.sp, p.ro, p.alloc)
						if berr != nil {
							_ = print_tape_error(p.stderr_w, "<stdin>", berr, span, p.sp, line_offset = start_line)
							return true, false, true
						}
						sok, doc_taken := sample_scan_document(p.r, &doc, nil, p.fidx, "<stdin>", p.sp, p.r.h)
						if !doc_taken { tape.destroy_document(&doc) }
						if !sok {
							fmt.wprintln(p.stderr_w, "stury: error: out of memory")
							return true, false, true
						}
						break
					}
					pc, pcerr := slice.clone(buf[:], p.alloc)
					if pcerr != nil {
						fmt.wprintln(p.stderr_w, "stury: error: out of memory")
						return true, false, true
					}
					pending, pending_line, have_pending = pc, sl2, true
				}
			}

			rec_no += 1
			if jok, jderr := sample_piped_json_record(p, span, start_line + 1, rec_no); !jok {
				return true, false, jderr
			}
		}
	}

	if bs.err != nil {
		fmt.wprintf(p.stderr_w, "stury: error: reading stdin: %s\n", format_os_error(bs.err))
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
			report_stream_bad_record(o, osink, qw, stderr_w, disp, rec_no, nerr, rec, sp, alloc, ignoring = eff_skip, seq_out = seq_out, place_src = data, err_src = data)
			if skip_bad {
				if skipped_bad != nil { skipped_bad^ += 1 }
				continue
			}
			if fr == .Seq { continue }
			return false, true
		}
		if ro.dups == .Refuse && !is_tabular {
			if doc, berr := engine.build(rec, sp, ro, alloc); berr != nil {
				report_stream_bad_record(o, osink, qw, stderr_w, disp, rec_no, berr, rec, sp, alloc, ignoring = eff_skip, seq_out = seq_out, place_src = data, place_off = rinfo.lo)
				if skip_bad {
					if skipped_bad != nil { skipped_bad^ += 1 }
					continue
				}
				if fr == .Seq { continue }
				return false, true
			} else {
				tape.destroy_document(&doc)
			}
		}
		line_no := compute_input_line_number(data, rinfo.hi, file_last_nl, &scan_pos, &scan_nl)
		if !sample_admit_raw(r, .Raw_Record, line_no, fidx, disp, sp, rec, hdr, ro, stderr_w, xml_desc, xml_arr) {
			return false, true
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
	if view != nil && view.backing == .Heap && view.alloc == doc.allocator && tape.adopt_src(doc, view.data) {
		view.backing = .Borrowed
		view.data = nil
	} else {
		tape.clear_borrowed_archive(doc)
	}
	if .Owns_Src not_in doc.flags && len(doc.src) > 0 {
		cloned, cerr := slice.clone(doc.src, doc.allocator)
		if cerr != nil {
			return false
		}
		doc.src = cloned
		doc.flags += {.Owns_Src}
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
		if tape.adopt_src(&doc, src) {
			if len(joined) > 0 {
				joined = nil
			} else {
				slot.raw = nil
			}
		} else {
			tape.clear_borrowed_archive(&doc, src)
			if .Owns_Src not_in doc.flags && len(doc.src) > 0 {
				cloned, cerr := slice.clone(doc.src, doc.allocator)
				if cerr != nil {
					tape.destroy_document(&doc)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return query.ABSENT, false
				}
				doc.src = cloned
				doc.flags += {.Owns_Src}
			}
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
		if walk_report_unlisted(o, p, stderr_w) {
			has_open_err = true
			continue
		}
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

		// O(k)-memory streaming path for stdin (pipe or redirected file) on record-framed
		// inputs (`-R`, NDJSON, DSV rows, `--seq`, top-level JSON values): stdin is consumed
		// record-by-record into the reservoir and never drained whole. Single-document
		// formats (TOML/XML/HTML, JSON arrays) keep the build-based path below.
		v: Input_View
		has_preloaded := false
		if p == "-" && stdin_override == nil {
			mode: Sample_Pipe_Mode
			use_pipe := true
			if o.raw_input {
				mode = .Raw_Lines
			} else if fe.id == .Json && fr == .Lines {
				mode = .Ndjson
			} else if fe.tabular && fr == .Lines {
				if want_csv_hint && !csv_hint_emitted^ {
					maybe_emit_csv_infer_hint(&file_o, sp, true, csv_hint_emitted, stderr_w)
				}
				mode = .Dsv
			} else if fr == .Seq {
				mode = .Seq
			} else if fe.id == .Json && fr == .Single {
				mode = .Json_Values
			} else {
				use_pipe = false
			}
			if use_pipe {
				pctx := Sample_Pipe_Ctx{
					r           = &resv,
					o           = &file_o,
					sp          = engine.spec_of_id(.Json) if mode == .Json_Values else sp,
					ro          = read_opts_of(&file_o, sp, nil),
					fidx        = fidx,
					seq_out     = cfg.seq,
					qw          = qw,
					skipped_bad = &skipped_bad,
					osink       = osink,
					stderr_w    = stderr_w,
					alloc       = alloc,
				}
				handled, sok, derr := sample_scan_piped_stdin(&pctx, mode, &v)
				if handled {
					if !sok {
						return EXIT_RUNTIME if derr else EXIT_USAGE
					}
					continue
				}
				if sok {
					has_preloaded = true
				}
			}
		}

		if !has_preloaded {
			rok: bool
			v, rok = read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(fe), opts = &file_o, spec_hint = sp if explicit_spec else nil)
			if !rok {
				if v.data_err {
					return EXIT_RUNTIME
				}
				has_open_err = true
				continue
			}
		}
		out_stream_note_input(osink, u64(len(v.data)))
		if !explicit_spec && !o.raw_input {
			sp, fr, _ = resolve_input_spec(&file_o, p, v.data, alloc)
			fe, _ = engine.entry_of_spec(sp)
		}
		if want_csv_hint && !csv_hint_emitted^ {
			maybe_emit_csv_infer_hint(&file_o, sp, true, csv_hint_emitted, stderr_w)
		}

		if o.raw_input {
			ok := sample_scan_lines(&resv, v.data, fidx, disp, sp)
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
			if doc_dr := doc_subtree_dropped_facts(&doc, tape.ROOT, cfg.target_facts); (doc_dr & wdf) != {} {
				to_sp: engine.Spec = cfg.to_spec if file_o.has_to else nil
				maybe_write_dropped_facts(&file_o, nil, stderr_w, disp, doc_dr, to_sp)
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
