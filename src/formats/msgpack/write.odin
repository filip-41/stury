package msgpack

import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// MessagePack encoder: writes a `tape.Document` (from MessagePack or any other format) under `.Msgpack` or `.Compact`,
// converting timestamps (`"datetime"` / CBOR tag 0 & 1 / `ext -1`), binaries (`.Bytes`), and `ext` facts.

Write_Options :: write.Options
Write_Error :: write.Error
Token_Kind :: write.Token_Kind
Refused :: write.Refused

// Writes value `opts.node` of `doc` as MessagePack of `spec` in a buffer from `allocator`.
write :: proc(doc: ^tape.Document, spec := Spec.Msgpack, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// Writes value `opts.node` of `doc` into `sink` as MessagePack of `spec`.
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Msgpack, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
check_write_opts :: #force_inline proc "contextless" (spec: u8, opts: Write_Options) -> Write_Error {
	return write.check_options(spec, u8(max(Spec)), opts, {.Sort_Keys, .Node})
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if err := check_write_opts(spec, opts); err != nil {
		return {}, err
	}
	strict := Spec(spec) == .Compact
	if !strict || doc.format == as(.Compact) {
		if text, whole := verbatim_item(doc, opts); whole {
			write.put(out, text)
			return doc.present - {.Tag, .Tag_Number}, out.err
		}
	}
	is_msgpack := read_as_msgpack(doc)
	tabular := doc.ext != nil && doc.ext.format != nil
	has_facts := doc.present & {.Tag, .Tag_Number} != {} || (!is_msgpack && .Dates in doc.flags)
	if !opts.sort_keys && !tabular && .Held not_in doc.flags && (opts.node == tape.ROOT || doc.present == {}) && (is_msgpack || (doc.format != nil && doc.format.number != nil)) {
		if is_msgpack {
			if has_facts {
				return write_preorder_plain(out, doc, opts.node, strict, true, true, false, allocator)
			}
			return write_preorder_plain(out, doc, opts.node, strict, true, false, false, allocator)
		}
		if !has_facts {
			if .Json_Numbers in doc.format.caps {
				return write_preorder_plain(out, doc, opts.node, strict, false, false, true, allocator)
			}
			return write_preorder_plain(out, doc, opts.node, strict, false, false, false, allocator)
		}
	}
	w: write.Tree
	frames: write.Tree_Frames = ---
	if e := write.tree_start(&w, doc, opts, {.Tag, .Tag_Number}, allocator, frames[:]); e != nil {
		return {}, e
	}
	facts, tables := write.tree_facts(&w) || (!is_msgpack && .Dates in doc.flags), write.tree_tables(&w)
	lost: tape.Facts
	switch {
	case facts && tables: write_steps(out, &w, strict, is_msgpack, &lost, true, true)
	case facts: write_steps(out, &w, strict, is_msgpack, &lost, true, false)
	case tables: write_steps(out, &w, strict, is_msgpack, &lost, false, true)
	case: write_steps(out, &w, strict, is_msgpack, &lost, false, false)
	}
	dropped := write.tree_end(&w) + lost
	if w.err == nil {
		w.err = out.err
	}
	return dropped, w.err
}

@(private = "file")
verbatim_item :: proc "contextless" (doc: ^tape.Document, opts: Write_Options) -> (text: []u8, whole: bool) {
	if !read_as_msgpack(doc) || opts.node != tape.ROOT || opts.sort_keys || len(doc.nodes) == 0 {
		return nil, false
	}
	root := doc.nodes[0]
	needs_root_tag := is_timestamp(root) || (root.kind == .Bytes && root.spelling & STR_EXT != 0)
	return binary.verbatim_root(doc, {.Owns_Src, .Mapped_Nodes, .Dates}, needs_root_tag, bounds)
}

@(private)
read_as_msgpack :: #force_inline proc "contextless" (doc: ^tape.Document) -> bool {
	return doc.format != nil && doc.format.id >= ID && doc.format.id < ID + tape.Format_Id(len(Spec))
}

@(private = "file")
write_steps :: proc(out: ^write.Out, w: ^write.Tree, strict, is_msgpack: bool, lost: ^tape.Facts, $FACTS, $TABLES: bool) {
	for {
		s := write.tree_next(w, FACTS, TABLES)
		if w.err != nil {
			return
		}
		if s.kind == .Done {
			return
		}
		if s.kind == .Close {
			continue
		}
		when TABLES {
			if s.cell {
				if !put_cell_key(out, w) {
					return
				}
			}
		}
		if s.key != tape.NO_NODE {
			if !put_key(out, w, s.key, strict, is_msgpack) {
				return
			}
		}
		if s.kind == .Open {
			when FACTS {
				for f in s.facts {
					if f.kind == .Tag || f.kind == .Tag_Number {
						lost^ += {f.kind}
					}
				}
				if tape.date_kind(w.doc, s.node) != .None {
					lost^ += {.Tag}
				}
			}
			node := w.nodes[s.node]
			count := write.tree_open_count(w, s.node, node)
			if count < 0 {
				w.err = write.Refused{s.node, .Partial}
				return
			}
			if u64(count) > u64(max(u32)) {
				w.err = write.Refused{s.node, .No_Spelling}
				return
			}
			put_container_head(out, node.kind == .Object, u32(count))
			continue
		}
		when FACTS {
			handled, ok := try_put_tagged_scalar(out, w, s, strict, is_msgpack, lost)
			if !ok {
				return
			}
			if handled {
				continue
			}
		}
		if !put_scalar(out, w, s.node, strict, is_msgpack) {
			return
		}
	}
}

@(private = "file")
try_put_tagged_scalar :: proc(out: ^write.Out, w: ^write.Tree, s: write.Step, strict, is_msgpack: bool, lost: ^tape.Facts) -> (handled, ok: bool) {
	doc := w.doc
	t := w.nodes[s.node]
	if is_msgpack || (doc.format != nil && .Ext_Tags in doc.format.caps && t.kind == .Bytes) {
		tag_fact, ext_type, found, err := mp_ext_fact(doc, s.node, s.facts, lost)
		if !found {
			return false, true
		}
		if err != nil {
			w.err = err
			return true, false
		}
		if perr := put_mp_ext_out(out, doc, s.node, t, tag_fact, ext_type, is_msgpack && !strict); perr != nil {
			w.err = perr
			return true, false
		}
		return true, true
	}

	// Foreign document tags: convert date-time tags (`tape.date_kind` / `"datetime"` / `"!!timestamp"` / numeric tag 0 & 1) to Timestamp `ext -1`.
	is_dt_tag := false
	is_dt_num := false
	epoch_num := false
	unknown: tape.Facts
	if dk := tape.date_kind(doc, s.node); dk != .None {
		if dk == .Datetime {
			is_dt_tag = true
		} else {
			unknown += {.Tag}
		}
	}
	for f in s.facts {
		#partial switch f.kind {
		case .Tag_Number:
			if num, fok := tape.fact_number(doc, f); fok && (num.kind == .Uint || num.kind == .Int) {
				if is_dt_tag && num.kind == .Int && i64(num.bits) == -1 {
					continue
				}
				if num.bits == 0 {
					is_dt_num = true
					continue
				}
				if num.bits == 1 {
					epoch_num = true
					continue
				}
			}
			unknown += {.Tag_Number}
		case .Tag:
			if f.n == 0 {
				continue
			}
			name := string(tape.span_bytes(doc, f.lo, f.n))
			if is_datetime_tag_name(name) {
				is_dt_tag = true
			} else {
				unknown += {.Tag}
			}
		}
	}
	if epoch_num && t.kind == .Number {
		if n, nok := tape.node_number(doc, s.node); nok {
			if sec, nsec, eok := spell.epoch_to_sec_nsec(n, f64(min(i64)), f64(max(i64))); eok {
				if is_dt_tag {
					unknown += {.Tag}
				}
				lost^ += unknown
				put_timestamp(out, sec, nsec)
				return true, true
			}
		}
		unknown += {.Tag_Number}
	}
	if (is_dt_tag || is_dt_num) && (t.kind == .String || t.kind == .Plain) {
		if text, tok := write.text_of(w, s.node); tok {
			sec, nsec, ts_ok := spell.date_time_utc(text)
			if !ts_ok && is_dt_tag {
				nbuf: [128]u8 = ---
				if nn, ht, ho, nok := spell.normalize_yaml_timestamp(nbuf[:], text); nok && ht && ho {
					sec, nsec, ts_ok = spell.date_time_utc(string(nbuf[:nn]))
				}
			}
			if ts_ok {
				if epoch_num {
					unknown += {.Tag_Number}
				}
				lost^ += unknown
				put_timestamp(out, sec, nsec)
				return true, true
			}
		} else {
			return true, false
		}
		if is_dt_tag {
			unknown += {.Tag}
		}
		if is_dt_num {
			unknown += {.Tag_Number}
		}
	} else {
		if is_dt_tag {
			unknown += {.Tag}
		}
		if is_dt_num || epoch_num {
			unknown += {.Tag_Number}
		}
	}
	lost^ += unknown
	return false, true
}

@(private = "file")
put_cell_key :: proc(out: ^write.Out, w: ^write.Tree) -> bool {
	s, ok := write.text_of_token(w, w.cell)
	if !ok {
		return false
	}
	if u64(len(s)) > u64(max(u32)) {
		at := write.tree_parent(w)
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
	put_str_head(out, u32(len(s)))
	write.put(out, transmute([]u8)s)
	return true
}

@(private = "file")
put_key :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, strict, is_msgpack: bool) -> bool {
	t := w.nodes[at]
	#partial switch t.kind {
	case .Number:
		if is_msgpack && !strict {
			write.put(out, tape.span_bytes(w.doc, t.lo, t.n))
			return true
		}
		n, ok := tape.node_number(w.doc, at)
		if !ok {
			if w.err == nil {
				w.err = write.Refused{at, .No_Spelling}
			}
			return false
		}
		#partial switch n.kind {
		case .Int:
			put_i64(out, i64(n.bits))
			return true
		case .Uint:
			put_u64(out, n.bits)
			return true
		case:
			w.err = write.Refused{at, .No_Spelling}
			return false
		}
	case .Bytes, .String, .Plain:
		return put_scalar(out, w, at, strict, is_msgpack)
	case:
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
}

@(private = "file")
put_scalar :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, strict, is_msgpack: bool) -> bool {
	t := w.nodes[at]
	#partial switch t.kind {
	case .Null:
		write.put_byte(out, 0xc0)
	case .False:
		write.put_byte(out, 0xc2)
	case .True:
		write.put_byte(out, 0xc3)
	case .Number:
		return put_number(out, w, at, t, strict, is_msgpack)
	case .Bytes:
		// Read raw binary payload directly so `.Bytes` map keys (whose `decode` emits base64) preserve raw bytes;
		// foreign chunked binary values (`SPELLING_DECODE`) decode through `write.text_of`.
		raw: []u8
		if t.role == .Value && !is_msgpack && t.spelling & tape.SPELLING_DECODE != 0 {
			s, ok := write.text_of(w, at)
			if !ok {
				return false
			}
			raw = transmute([]u8)s
		} else {
			raw = tape.span_bytes(w.doc, t.lo, t.n)
		}
		if u64(len(raw)) > u64(max(u32)) {
			w.err = write.Refused{at, .No_Spelling}
			return false
		}
		put_bin_head(out, u32(len(raw)))
		write.put(out, raw)
	case .String, .Plain:
		s, ok := write.text_of(w, at)
		if !ok {
			return false
		}
		if u64(len(s)) > u64(max(u32)) {
			w.err = write.Refused{at, .No_Spelling}
			return false
		}
		put_str_head(out, u32(len(s)))
		write.put(out, transmute([]u8)s)
	case:
		w.err = write.Refused{at, .No_Spelling}
		return false
	}
	return true
}

@(private = "file")
put_number :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, t: tape.Node, strict, is_msgpack: bool) -> bool {
	if is_msgpack && !strict {
		write.put(out, tape.span_bytes(w.doc, t.lo, t.n))
		return true
	}
	n, ok := tape.node_number(w.doc, at)
	if !ok {
		if w.err == nil {
			w.err = write.Refused{at, .No_Spelling}
		}
		return false
	}
	#partial switch n.kind {
	case .Int:
		put_i64(out, i64(n.bits))
		return true
	case .Uint:
		put_u64(out, n.bits)
		return true
	case .Float:
		put_float_bits(out, n.bits)
		return true
	}
	if w.err == nil {
		w.err = write.Refused{at, .No_Spelling}
	}
	return false
}
