package engine

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"
import "stury:render"

// Multi-format `decode($fmt)` and `encode($fmt)` host callbacks for `query.Embed_Host`.
// Allocates temporary documents and buffers on `query.heap_allocator(h)` and honors `budget`.

@(private = "file")
Codec_Target :: struct {
	entry:     Format_Entry,
	framing:   tape.Framing,
	is_framed: bool,
	is_table:  bool,
	is_md:     bool,
	ok:        bool,
}

@(private = "file")
resolve_codec_target :: proc "contextless" (name: string, for_encode: bool) -> Codec_Target {
	eq :: spell.ascii_eq_fold
	if for_encode {
		if eq(name, "table") {
			return {is_table = true, ok = true}
		}
		if eq(name, "markdown") || eq(name, "md") {
			return {is_md = true, ok = true}
		}
	}
	if eq(name, "yaml:stream") || eq(name, "yml:stream") {
		e, _ := entry_of_id(.Yaml)
		return {entry = e, framing = .Concatenated, is_framed = true, ok = true}
	}
	entry, fr, found := format_and_framing_by_name(name)
	if !found {
		return {}
	}
	// Reject columnar, spreadsheet, and plain-text formats in inline `decode`/`encode`.
	if entry.family == .Arrow || entry.family == .Parquet || entry.family == .Sheet || entry.id == .Plain {
		return {}
	}
	if fr == .Seq {
		if for_encode {
			return {}
		}
		return {entry = entry, framing = .Seq, is_framed = true, ok = true}
	}
	// JSON `.Lines` (`ndjson`/`jsonl`/`ldjson`/`jsonlines`) streams record-by-record;
	// CSV/TSV uses `dsv.build` directly (always returns an array of records).
	if fr == .Lines && entry.family == .Json {
		return {entry = entry, framing = .Lines, is_framed = true, ok = true}
	}
	return {entry = entry, ok = true}
}

@(private = "file")
fail_tape_err :: proc(h: ^query.Heap, fmt_name: string, err: tape.Error, src: []u8) -> query.Status {
	if b, ok := err.(tape.Exceeded); ok && b.kind == .Memory {
		return query.fail(h, .Memory, .None)
	}
	if b, ok := err.(tape.Exceeded); ok {
		query.clear_error(h)
		h.err = {kind = .Budget, budget = b.kind}
		return .Error
	}
	if _, is_oom := err.(runtime.Allocator_Error); is_oom {
		return query.fail(h, .Memory, .None)
	}
	buf: [256]u8
	return query.raise_text(h, "decode(", fmt_name, "): ", tape.error_message(buf[:], err, src))
}

@(private = "file")
fail_write_err :: proc(h: ^query.Heap, fmt_name: string, err: ops_write.Error) -> query.Status {
	if _, is_oom := err.(runtime.Allocator_Error); is_oom {
		return query.fail(h, .Memory, .None)
	}
	if r, ok := err.(ops_write.Refused); ok {
		why := "value cannot be represented in target format"
		switch r.why {
		case .No_Spelling: why = "value cannot be represented in target format"
		case .Not_A_Table: why = "format requires an array of flat objects or arrays"
		case .Row_Keys:    why = "row keys do not match table header"
		case .Partial:     why = "cannot encode partial container"
		case .Malformed:   why = "nesting depth exceeded or malformed structure"
		}
		return query.raise_text(h, "encode(", fmt_name, "): ", why)
	}
	return query.raise_text(h, "encode(", fmt_name, "): write failed")
}

// Multi-format `decode($fmt)` callback for `query.Embed_Host`.
decode_hook :: proc(_: rawptr, h: ^query.Heap, fmt_name: string, input: query.Value, budget: tape.Budget) -> (res: query.Value, status: query.Status) {
	tgt := resolve_codec_target(fmt_name, for_encode = false)
	if !tgt.ok {
		return query.NULL, query.raise_text(h, "decode: unsupported format '", fmt_name, "'")
	}

	raw_in: []u8
	if tgt.entry.binary {
		if query.type_of(input) != .Bytes {
			return query.NULL, query.raise_text(h, "decode(", fmt_name, "): binary format requires bytes input")
		}
		raw_in = query.bytes_of(input)
	} else {
		t := query.type_of(input)
		if t == .String {
			raw_in = transmute([]u8)query.text_of(input)
		} else if t == .Bytes {
			raw_in = query.bytes_of(input)
		} else {
			return query.NULL, query.raise_text(h, "decode(", fmt_name, "): expected string or bytes input")
		}
	}

	alloc := query.heap_allocator(h)
	opts := tape.Options{budget = budget}
	if tgt.entry.family == .Dsv {
		if len(raw_in) == 0 {
			return query.make_array(h, 0)
		}
		opts.format = tape.Dsv_Options{no_header = false, infer = false}
		opts.dups = .Refuse
	}

	if tgt.is_framed {
		if len(raw_in) == 0 {
			return query.make_array(h, 0)
		}
		dem, dem_owned, dem_err := prepare_demand(nil, true, alloc)
		if dem_err != nil {
			return query.NULL, query.fail(h, .Memory, .None)
		}
		defer if dem_owned { tape.destroy_demand(&dem) }

		recs, oerr := records_open(raw_in, tgt.entry.spec, tgt.framing, opts, nil, alloc)
		if oerr != nil {
			return query.NULL, fail_tape_err(h, fmt_name, oerr, raw_in)
		}
		defer tape.destroy_records(recs)

		out := query.make_array(h, 8) or_return
		defer if status != .Ok { query.release(h, out) }

		batch_r: [16]tape.Record
		batch_d: [16]tape.Document
		for {
			n := tape.records_scan(recs, &dem, batch_r[:], batch_d[:], allocator = alloc)
			for i in 0 ..< n {
				// Deep-detach every nested key, container, and scalar before destroying `batch_d[i]`.
				dv, dst := query.document_value(h, batch_d[i], owned = false, synthetic = true)
				if dst != .Ok {
					for j in i ..< n { tape.destroy(&batch_d[j]) }
					return query.NULL, dst
				}
				bv, bst := query.NULL, query.Status.Ok
				if dv.kind != .Absent {
					bv, bst = query.built_deep(h, dv)
				}
				query.release(h, dv)
				tape.destroy(&batch_d[i])
				if bst != .Ok {
					for j in i + 1 ..< n { tape.destroy(&batch_d[j]) }
					return query.NULL, bst
				}
				if ast := query.append_owned(h, &out, bv); ast != .Ok {
					for j in i + 1 ..< n { tape.destroy(&batch_d[j]) }
					return query.NULL, ast
				}
			}
			if recs.err != nil {
				return query.NULL, fail_tape_err(h, fmt_name, recs.err, raw_in)
			}
			if n == 0 {
				break
			}
		}
		return out, .Ok
	}

	// Single-value decode: copy `raw_in` onto `alloc` and attach `.Owns_Src` when `doc.src` still points at `src_copy`
	// (XML entity expansion may reallocate `doc.src` and set `.Owns_Src` itself, in which case `src_copy` is freed here).
	src_copy, cerr := make([]u8, len(raw_in), alloc)
	if cerr != nil {
		return query.NULL, query.fail(h, .Memory, .None)
	}
	copy(src_copy, raw_in)
	doc, derr := build(src_copy, tgt.entry.spec, opts, alloc)
	if derr != nil {
		if raw_data(doc.src) != raw_data(src_copy) || .Owns_Src not_in doc.flags {
			delete(src_copy, alloc)
		}
		tape.destroy(&doc)
		return query.NULL, fail_tape_err(h, fmt_name, derr, raw_in)
	}
	if raw_data(doc.src) == raw_data(src_copy) && .Owns_Src not_in doc.flags {
		doc.flags += {.Owns_Src}
	} else {
		delete(src_copy, alloc)
	}
	val, vst := query.document_value(h, doc, owned = true, synthetic = true)
	if vst != .Ok {
		tape.destroy(&doc)
		return query.NULL, vst
	}
	if val.kind == .Absent {
		return query.NULL, .Ok
	}
	return val, .Ok
}

// Multi-format `encode($fmt)` callback for `query.Embed_Host`.
encode_hook :: proc(_: rawptr, h: ^query.Heap, fmt_name: string, input: query.Value, budget: tape.Budget) -> (res: query.Value, status: query.Status) {
	tgt := resolve_codec_target(fmt_name, for_encode = true)
	if !tgt.ok {
		return query.NULL, query.raise_text(h, "encode: unsupported format '", fmt_name, "'")
	}

	alloc := query.heap_allocator(h)
	depth_cap := int(budget.depth) if budget.depth > 0 else query.depth_limit(h)

	// NDJSON / JSONL encodes an array of values as compact `\n`-terminated JSON lines.
	if tgt.is_framed && tgt.entry.family == .Json {
		if query.type_of(input) != .Array {
			return query.NULL, query.raise_text(h, "encode(", fmt_name, "): expected array input")
		}
		xs := query.built(h, input) or_return
		defer query.release(h, xs)
		items := query.items_of(xs)
		if len(items) == 0 {
			return query.text_value(h, "")
		}
		buf := make([dynamic]u8, 0, len(items) * 32, alloc)
		defer delete(buf)
		for it in items {
			if st := query.write_json(h, &buf, it); st != .Ok {
				return query.NULL, st
			}
			if _, aerr := append(&buf, '\n'); aerr != nil {
				return query.NULL, query.fail(h, .Memory, .None)
			}
		}
		return query.text_value(h, string(buf[:]))
	}

	// YAML multi-document stream encodes an array of values as `---`-separated YAML documents.
	if tgt.is_framed && tgt.entry.family == .Yaml {
		if query.type_of(input) != .Array {
			return query.NULL, query.raise_text(h, "encode(", fmt_name, "): expected array input")
		}
		xs := query.built(h, input) or_return
		defer query.release(h, xs)
		items := query.items_of(xs)
		if len(items) == 0 {
			return query.text_value(h, "")
		}
		buf := make([dynamic]u8, 0, len(items) * 32, alloc)
		defer delete(buf)
		for it, idx in items {
			doc, derr := value_to_document(h, it, preserve_bytes = true, max_depth = depth_cap, allocator = alloc)
			if derr != nil {
				tape.destroy(&doc)
				return query.NULL, fail_write_err(h, fmt_name, derr)
			}
			out, _, werr := write(&doc, tgt.entry.spec, {indent = 2}, alloc)
			tape.destroy(&doc)
			if werr != nil {
				delete(out, alloc)
				return query.NULL, fail_write_err(h, fmt_name, werr)
			}
			if idx > 0 {
				if _, aerr := append(&buf, "---\n"); aerr != nil {
					delete(out, alloc)
					return query.NULL, query.fail(h, .Memory, .None)
				}
			}
			_, aerr := append(&buf, ..out)
			delete(out, alloc)
			if aerr != nil {
				return query.NULL, query.fail(h, .Memory, .None)
			}
			if len(buf) > 0 && buf[len(buf) - 1] != '\n' {
				if _, nl_err := append(&buf, '\n'); nl_err != nil {
					return query.NULL, query.fail(h, .Memory, .None)
				}
			}
		}
		return query.text_value(h, string(buf[:]))
	}

	preserve_bytes := tgt.entry.binary || tgt.entry.family == .Yaml
	doc, derr := value_to_document(h, input, preserve_bytes = preserve_bytes, max_depth = depth_cap, allocator = alloc)
	if derr != nil {
		tape.destroy(&doc)
		return query.NULL, fail_write_err(h, fmt_name, derr)
	}
	defer tape.destroy(&doc)

	if tgt.is_table || tgt.is_md {
		out: []u8
		werr: ops_write.Error
		if tgt.is_table {
			out, werr = render.write_table(&doc, {}, alloc)
		} else {
			out, werr = render.write_markdown(&doc, {}, alloc)
		}
		if werr != nil {
			delete(out, alloc)
			return query.NULL, fail_write_err(h, fmt_name, werr)
		}
		defer delete(out, alloc)
		return query.text_value(h, string(out))
	}

	indent := u8(2) if (tgt.entry.family == .Yaml || tgt.entry.family == .Xml || tgt.entry.family == .Html) else u8(0)
	out, _, werr := write(&doc, tgt.entry.spec, {indent = indent}, alloc)
	if werr != nil {
		delete(out, alloc)
		return query.NULL, fail_write_err(h, fmt_name, werr)
	}
	defer delete(out, alloc)
	if tgt.entry.binary {
		return query.bytes_value(h, out)
	}
	return query.text_value(h, string(out))
}
