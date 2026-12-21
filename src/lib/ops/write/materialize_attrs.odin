package write

import "base:runtime"
import "core:slice"
import "stury:lib/core/docbuf"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Materializes `.Attribute` facts on XML/HTML elements into regular object members (`"@attr": "val"`),
// wrapping scalar elements that carry attributes as `{"@attr": "val", "#text": <scalar>}` and empty
// (`.Null`) elements that carry attributes as `{"@attr": "val"}`. Strips `.Attribute` from `doc.facts`
// and `doc.present`, remaps all remaining facts and `Doc_Ext` (`Markup_Ext` / `Html_Ext`) atomically.
// Preserves `.Held` documents by appending a new tail `Held_Span` (rejects `.Held` when `doc.ext == nil`).
// Returns `tape.Fault` on `.Undecodable` attribute names/values.
//
// Iterative (no recursion). On error, `doc` is left untouched.
@(require_results)
materialize_attrs :: proc(doc: ^tape.Document, allocator := context.allocator) -> (err: tape.Error) {
	if doc == nil || .Borrowed in doc.flags || doc.partial != nil || (.Held in doc.flags && doc.ext == nil) {
		return tape.Bad_Option{"document"}
	}
	if doc.format == nil || .Attribute not_in doc.format.facts {
		return nil
	}
	if len(doc.nodes) == 0 || .Attribute not_in doc.present || len(doc.facts) == 0 {
		return nil
	}

	attr_count := 0
	for f in doc.facts {
		if f.kind == .Attribute {
			attr_count += 1
		}
	}
	if attr_count == 0 {
		doc.present -= {.Attribute}
		return nil
	}

	is_held := .Held in doc.flags
	tail_at := u64(len(doc.src))
	tail_lo := tail_at
	if is_held && len(doc.ext.held) > 0 {
		last := doc.ext.held[len(doc.ext.held) - 1]
		span_len := tail_at - min(last.at, tail_at)
		if span_len == max(u64) || last.lo > max(u64) - span_len - 1 {
			return .Out_Of_Memory
		}
		tail_lo = max(tail_lo, last.lo + span_len + 1)
	}

	if attr_count > (max(int) - len(doc.nodes)) / 3 || u64(len(doc.nodes)) + u64(attr_count) * 3 >= u64(tape.NO_NODE) {
		return .Out_Of_Memory
	}

	doc_alloc := doc.allocator if doc.allocator.procedure != nil else allocator
	scratch := allocator

	old_to_new, oerr := make([]tape.Node_Index, len(doc.nodes), scratch)
	if oerr = hook.took(oerr, raw_data(old_to_new), len(doc.nodes)); oerr != nil {
		return oerr
	}
	defer delete(old_to_new, scratch)
	slice.fill(old_to_new, tape.NO_NODE)

	committed := false
	new_nodes: [dynamic]tape.Node
	new_nodes.allocator = doc_alloc
	defer if !committed {
		delete(new_nodes)
	}
	docbuf.grow_for(&new_nodes, len(doc.nodes) + attr_count * 3) or_return

	new_src: [dynamic]u8
	new_src.allocator = doc_alloc
	defer if !committed {
		delete(new_src)
	}
	src_extra := int(min(u64(attr_count) * 16 + u64(len(tape.TEXT_KEY)), u64(max(int) - len(doc.src))))
	docbuf.grow_for(&new_src, len(doc.src) + src_extra) or_return
	if len(doc.src) > 0 {
		append(&new_src, ..doc.src) or_return
	}

	sat_counts: [dynamic]tape.Child_Count
	sat_counts.allocator = scratch
	defer delete(sat_counts)

	Attr_Frame :: struct {
		new_idx:     tape.Node_Index,
		old_end:     tape.Node_Index,
		cur:         tape.Node_Index,
		child_count: u32,
		is_object:   bool,
	}
	frames: [dynamic]Attr_Frame
	frames.allocator = scratch
	defer delete(frames)

	text_key_off := u64(0)
	has_text_key := false

	src_off :: proc "contextless" (new_src_len: int, is_held: bool, tail_at, tail_lo: u64) -> (off: u64, err: runtime.Allocator_Error) {
		if !is_held {
			return u64(new_src_len), nil
		}
		delta := u64(new_src_len) - tail_at
		if delta > max(u64) - tail_lo {
			return 0, .Out_Of_Memory
		}
		return tail_lo + delta, nil
	}

	append_attr_pair :: proc(
		doc: ^tape.Document,
		new_nodes: ^[dynamic]tape.Node,
		new_src: ^[dynamic]u8,
		f: tape.Fact,
		is_held: bool,
		tail_at, tail_lo: u64,
		scratch: runtime.Allocator,
	) -> tape.Error {
		name_tok, val_tok := tape.attribute(doc, f)
		stack_name: [128]u8 = ---
		name_s, name_owned, nst := tape.decode_text(doc, name_tok, stack_name[:], scratch)
		defer if name_owned != nil {
			delete(name_owned, scratch)
		}
		if nst == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		if nst != .Ok {
			return tape.Fault{at = name_tok.lo, kind = .Bad_Escape}
		}
		if u64(len(name_s)) >= u64(max(u32)) {
			return .Out_Of_Memory
		}
		k_lo := src_off(len(new_src^), is_held, tail_at, tail_lo) or_return
		docbuf.push(new_src, u8('@')) or_return
		docbuf.append_bytes(new_src, transmute([]u8)name_s) or_return
		k_n := u32(len(name_s) + 1)

		stack_val: [256]u8 = ---
		val_s, val_owned, vst := tape.decode_text(doc, val_tok, stack_val[:], scratch)
		defer if val_owned != nil {
			delete(val_owned, scratch)
		}
		if vst == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		if vst != .Ok {
			return tape.Fault{at = val_tok.lo, kind = .Bad_Escape}
		}
		v_lo := src_off(len(new_src^), is_held, tail_at, tail_lo) or_return
		docbuf.append_bytes(new_src, transmute([]u8)val_s) or_return
		v_n := u32(len(val_s))

		docbuf.push(new_nodes, tape.Node{lo = k_lo, n = k_n, kind = .String, role = .Key, spelling = 0}) or_return
		docbuf.push(new_nodes, tape.Node{lo = v_lo, n = v_n, kind = .String, role = .Value, spelling = 0}) or_return
		return nil
	}

	append_attrs :: proc(
		doc: ^tape.Document,
		flo, fhi: int,
		new_nodes: ^[dynamic]tape.Node,
		new_src: ^[dynamic]u8,
		is_held: bool,
		tail_at, tail_lo: u64,
		scratch: runtime.Allocator,
	) -> tape.Error {
		for k := flo; k < fhi; k += 1 {
			if doc.facts[k].kind == .Attribute {
				append_attr_pair(doc, new_nodes, new_src, doc.facts[k], is_held, tail_at, tail_lo, scratch) or_return
			}
		}
		return nil
	}

	emit_value :: proc(
		doc: ^tape.Document,
		old_idx: tape.Node_Index,
		old_to_new: []tape.Node_Index,
		new_nodes: ^[dynamic]tape.Node,
		new_src: ^[dynamic]u8,
		sat_counts: ^[dynamic]tape.Child_Count,
		frames: ^[dynamic]Attr_Frame,
		text_key_off: ^u64,
		has_text_key: ^bool,
		is_held: bool,
		tail_at, tail_lo: u64,
		scratch: runtime.Allocator,
	) -> tape.Error {
		orig := doc.nodes[old_idx]
		flo := tape.facts_from(doc.facts, old_idx)
		fhi := flo
		attr_n := u32(0)
		for fhi < len(doc.facts) && doc.facts[fhi].node == old_idx {
			if doc.facts[fhi].kind == .Attribute {
				attr_n += 1
			}
			fhi += 1
		}

		if orig.kind >= .Array {
			is_obj := orig.kind == .Object
			new_idx := tape.Node_Index(len(new_nodes^))
			old_to_new[old_idx] = new_idx
			docbuf.push(new_nodes, orig) or_return
			if is_obj {
				append_attrs(doc, flo, fhi, new_nodes, new_src, is_held, tail_at, tail_lo, scratch) or_return
			}
			docbuf.push(frames, Attr_Frame{
				new_idx     = new_idx,
				old_end     = old_idx + tape.Node_Index(orig.n),
				cur         = old_idx + 1,
				child_count = attr_n if is_obj else 0,
				is_object   = is_obj,
			}) or_return
			return nil
		}

		if attr_n > 0 {
			new_idx := tape.Node_Index(len(new_nodes^))
			old_to_new[old_idx] = new_idx
			docbuf.push(new_nodes, tape.Node{lo = orig.lo, kind = .Object, role = .Value}) or_return
			append_attrs(doc, flo, fhi, new_nodes, new_src, is_held, tail_at, tail_lo, scratch) or_return
			children := attr_n
			if orig.kind != .Null {
				if !has_text_key^ {
					text_key_off^ = src_off(len(new_src^), is_held, tail_at, tail_lo) or_return
					docbuf.append_bytes(new_src, transmute([]u8)string(tape.TEXT_KEY)) or_return
					has_text_key^ = true
				}
				docbuf.push(new_nodes, tape.Node{
					lo       = text_key_off^,
					n        = u32(len(tape.TEXT_KEY)),
					kind     = .String,
					role     = .Key,
					spelling = tape.SPELLING_TEXT_KEY,
				}) or_return
				docbuf.push(new_nodes, orig) or_return
				children += 1
			}
			docbuf.close_container(new_nodes[:], sat_counts, new_idx, children) or_return
			return nil
		}

		old_to_new[old_idx] = tape.Node_Index(len(new_nodes^))
		docbuf.push(new_nodes, orig) or_return
		return nil
	}

	emit_value(doc, tape.ROOT, old_to_new, &new_nodes, &new_src, &sat_counts, &frames, &text_key_off, &has_text_key, is_held, tail_at, tail_lo, scratch) or_return

	for len(frames) > 0 {
		f := &frames[len(frames) - 1]
		if f.cur >= f.old_end {
			docbuf.close_container(new_nodes[:], &sat_counts, f.new_idx, f.child_count) or_return
			pop(&frames)
			continue
		}
		if f.is_object {
			k_old := f.cur
			v_old := k_old + 1
			f.cur = tape.node_after(doc, v_old)
			f.child_count += 1
			old_to_new[k_old] = tape.Node_Index(len(new_nodes))
			docbuf.push(&new_nodes, doc.nodes[k_old]) or_return
			emit_value(doc, v_old, old_to_new, &new_nodes, &new_src, &sat_counts, &frames, &text_key_off, &has_text_key, is_held, tail_at, tail_lo, scratch) or_return
		} else {
			v_old := f.cur
			f.cur = tape.node_after(doc, v_old)
			f.child_count += 1
			emit_value(doc, v_old, old_to_new, &new_nodes, &new_src, &sat_counts, &frames, &text_key_off, &has_text_key, is_held, tail_at, tail_lo, scratch) or_return
		}
	}

	// Remap all non-`.Attribute` facts preserving node order.
	fact_entries: [dynamic]Remapped_Fact
	fact_entries.allocator = scratch
	defer delete(fact_entries)
	new_facts, new_present := remap_facts(doc, tape.ROOT, tape.Node_Index(len(doc.nodes)), old_to_new, &fact_entries, doc_alloc, {.Attribute}) or_return
	defer if !committed {
		delete(new_facts, doc_alloc)
	}

	new_counts: []tape.Child_Count
	defer if !committed {
		delete(new_counts, doc_alloc)
	}
	new_counts = materialize_counts(sat_counts[:], doc_alloc) or_return

	new_ext: ^tape.Doc_Ext
	defer if !committed && new_ext != nil {
		free(new_ext, doc_alloc)
	}
	if doc.ext != nil {
		new_ext = remap_ext(doc, tape.ROOT, tape.Node_Index(len(doc.nodes)), old_to_new, new_nodes[:], fact_entries[:], doc_alloc, scratch) or_return
	}
	if is_held {
		base_ext := new_ext^ if new_ext != nil else doc.ext^
		held_buf := make([dynamic]tape.Held_Span, 0, len(base_ext.held) + 1, scratch) or_return
		defer delete(held_buf)
		append(&held_buf, ..base_ext.held) or_return
		append(&held_buf, tape.Held_Span{lo = tail_lo, at = tail_at}) or_return
		base_ext.held = held_buf[:]
		ext_with_held := tape.ext_make(base_ext, doc_alloc) or_return
		if new_ext != nil {
			free(new_ext, doc_alloc)
		}
		new_ext = ext_with_held
	}

	// Atomic commit into `doc`.
	if .Mapped_Nodes in doc.flags {
		tape.nodes_unmap(doc.nodes)
		doc.flags -= {.Mapped_Nodes}
	} else {
		free(raw_data(doc.nodes), doc_alloc)
	}
	free(raw_data(doc.facts), doc_alloc)
	free(raw_data(doc.counts), doc_alloc)
	if .Owns_Src in doc.flags && raw_data(doc.src) != nil {
		free(raw_data(doc.src), doc_alloc)
	}
	if new_ext != nil {
		free(doc.ext, doc_alloc)
		doc.ext = new_ext
	}
	doc.nodes = new_nodes[:]
	doc.src = new_src[:]
	doc.facts = new_facts
	doc.counts = new_counts
	doc.present = new_present
	doc.flags += {.Owns_Src}
	if doc.allocator.procedure == nil {
		doc.allocator = doc_alloc
	}
	committed = true
	return nil
}
