package engine

import "base:runtime"
import "core:bytes"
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
raise_codec_fault :: proc(h: ^query.Heap, fmt_name, msg: string, fault: query.Codec_Fault) -> query.Status {
	st := query.raise_text(h, "decode(", fmt_name, "): ", msg)
	h.err.op = .Format
	h.err.sub = u8(fault)
	return st
}

@(private = "file")
fail_tape_err :: proc(h: ^query.Heap, fmt_name: string, err: tape.Error, src: []u8) -> query.Status {
	if b, ok := err.(tape.Exceeded); ok {
		if b.kind == .Memory {
			return query.fail(h, .Memory, .None)
		}
		query.clear_error(h)
		h.err = {kind = .Budget, budget = b.kind}
		return .Error
	}
	if _, is_oom := err.(runtime.Allocator_Error); is_oom {
		return query.fail(h, .Memory, .None)
	}
	buf: [256]u8
	return raise_codec_fault(h, fmt_name, tape.error_message(buf[:], err, src), .Parse)
}

@(private = "file")
fail_write_err :: proc(h: ^query.Heap, fmt_name: string, err: ops_write.Error, doc: ^tape.Document = nil, spec: Spec = nil) -> query.Status {
	if _, is_oom := err.(runtime.Allocator_Error); is_oom {
		return query.fail(h, .Memory, .None)
	}
	if r, ok := err.(ops_write.Refused); ok {
		return query.raise_text(h, "encode(", fmt_name, "): ", write_refusal_message(r, doc, spec))
	}
	return query.raise_text(h, "encode(", fmt_name, "): write failed")
}

@(private = "file")
yaml_chunk_has_doc_start :: proc "contextless" (b: []u8) -> bool {
	i := 0
	for i < len(b) {
		for i < len(b) && (b[i] == ' ' || b[i] == '\t' || b[i] == '\r' || b[i] == '\n') { i += 1 }
		if i < len(b) && b[i] == '#' {
			for i < len(b) && b[i] != '\n' { i += 1 }
			continue
		}
		break
	}
	if i >= len(b) { return false }
	if b[i] == '%' { return true }
	return i + 3 <= len(b) && b[i] == '-' && b[i + 1] == '-' && b[i + 2] == '-' &&
		(i + 3 == len(b) || b[i + 3] == ' ' || b[i + 3] == '\t' || b[i + 3] == '\r' || b[i + 3] == '\n')
}

// Multi-format `decode($fmt)` callback for `query.Embed_Host`.
decode_hook :: proc(_: rawptr, h: ^query.Heap, fmt_name: string, input: query.Value, budget: tape.Budget) -> (res: query.Value, status: query.Status) {
	tgt := resolve_codec_target(fmt_name, for_encode = false)
	if !tgt.ok {
		return query.NULL, query.raise_text(h, "decode: unsupported format '", fmt_name, "'")
	}

	raw_in: []u8
	in_type := query.type_of(input)
	if in_type == .Bytes {
		raw_in = query.bytes_of(input)
	} else if !tgt.entry.binary && in_type == .String {
		raw_in = transmute([]u8)query.text_of(input)
	} else {
		msg := "binary format requires bytes input" if tgt.entry.binary else "expected string or bytes input"
		return query.NULL, raise_codec_fault(h, fmt_name, msg, .Bad_Input)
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
		out := query.make_array(h, 8) or_return
		defer if status != .Ok { query.release(h, out) }

		Dec_Ctx :: struct {
			h:   ^query.Heap,
			out: ^query.Value,
			st:  query.Status,
		}
		dctx := Dec_Ctx{h = h, out = &out, st = .Ok}
		on_doc :: proc(raw: rawptr, d: ^tape.Document) -> (bool, tape.Error) {
			c := (^Dec_Ctx)(raw)
			// Deep-detach every nested key, container, and scalar before `scan_all_records` destroys `d`.
			dv, dst := query.document_value(c.h, d^, owned = false, synthetic = true)
			if dst != .Ok {
				c.st = dst
				return true, nil
			}
			bv, bst := query.NULL, query.Status.Ok
			if dv.kind != .Absent {
				bv, bst = query.built_deep(c.h, dv)
			}
			query.release(c.h, dv)
			if bst != .Ok {
				c.st = bst
				return true, nil
			}
			if ast := query.append_owned(c.h, c.out, bv); ast != .Ok {
				c.st = ast
				return true, nil
			}
			return false, nil
		}
		if serr := scan_all_records(raw_in, tgt.entry.spec, tgt.framing, opts, alloc, &dctx, on_doc); serr != nil {
			return query.NULL, fail_tape_err(h, fmt_name, serr, raw_in)
		}
		if dctx.st != .Ok {
			return query.NULL, dctx.st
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
		tape.unadopt_src(&doc, src_copy)
		tape.destroy(&doc)
		delete(src_copy, alloc)
		return query.NULL, fail_tape_err(h, fmt_name, derr, raw_in)
	}
	if !tape.adopt_src(&doc, src_copy) {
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

	if tgt.is_framed && query.type_of(input) != .Array {
		return query.NULL, query.raise_text(h, "encode(", fmt_name, "): expected array input")
	}

	// YAML multi-document stream encodes an array of values as `---`-separated YAML documents.
	if tgt.is_framed && tgt.entry.family == .Yaml {
		xs := query.built(h, input) or_return
		defer query.release(h, xs)
		items := query.items_of(xs)
		if len(items) == 0 {
			return query.text_value(h, "")
		}
		buf, berr := make([dynamic]u8, 0, min(len(items), 1024) * 32, alloc)
		if berr != nil {
			return query.NULL, query.fail(h, .Memory, .None)
		}
		defer delete(buf)
		for it, idx in items {
			doc, derr := value_to_document(h, it, preserve_bytes = true, max_depth = depth_cap, allocator = alloc)
			if derr != nil {
				tape.destroy(&doc)
				return query.NULL, fail_write_err(h, fmt_name, derr)
			}
			out, _, werr := write(&doc, tgt.entry.spec, {indent = 2}, alloc)
			if werr != nil {
				status = fail_write_err(h, fmt_name, werr, &doc, tgt.entry.spec)
				tape.destroy(&doc)
				delete(out, alloc)
				return query.NULL, status
			}
			tape.destroy(&doc)
			if idx > 0 && !yaml_chunk_has_doc_start(out) {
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

	if tgt.is_framed && tgt.entry.family == .Json {
		sb: bytes.Buffer
		bytes.buffer_init_allocator(&sb, 0, 0, alloc)
		defer bytes.buffer_destroy(&sb)
		if _, werr := write_json_array_records_to(bytes.buffer_to_stream(&sb), &doc, tgt.entry.spec, {}, alloc); werr != nil {
			return query.NULL, fail_write_err(h, fmt_name, werr, &doc, tgt.entry.spec)
		}
		return query.text_value(h, bytes.buffer_to_string(&sb))
	}

	if tgt.is_table || tgt.is_md {
		mode: render.Mode = .Table if tgt.is_table else .Markdown
		out, werr := render.write(&doc, mode, {}, alloc)
		if werr != nil {
			delete(out, alloc)
			return query.NULL, fail_write_err(h, fmt_name, werr, &doc)
		}
		defer delete(out, alloc)
		return query.text_value(h, string(out))
	}

	indent := u8(2) if (tgt.entry.family == .Yaml || tgt.entry.family == .Xml || tgt.entry.family == .Html) else u8(0)
	out, _, werr := write(&doc, tgt.entry.spec, {indent = indent}, alloc)
	if werr != nil {
		delete(out, alloc)
		return query.NULL, fail_write_err(h, fmt_name, werr, &doc, tgt.entry.spec)
	}
	defer delete(out, alloc)
	if tgt.entry.binary {
		return query.bytes_value(h, out)
	}
	return query.text_value(h, string(out))
}
