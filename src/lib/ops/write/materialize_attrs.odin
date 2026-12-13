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
//
// Iterative (no recursion). On error, `doc` is left untouched.
@(require_results)
materialize_attrs :: proc(doc: ^tape.Document, allocator := context.allocator) -> (err: tape.Error) {
	if doc == nil || .Borrowed in doc.flags || doc.partial != nil {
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
	docbuf.grow_for(&new_src, len(doc.src) + attr_count * 16 + len(tape.TEXT_KEY)) or_return
	if len(doc.src) > 0 {
		append(&new_src, ..doc.src)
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

	ma_push :: #force_inline proc(arr: ^[dynamic]$T, elem: T) -> runtime.Allocator_Error {
		if len(arr^) == cap(arr^) {
			docbuf.grow_for(arr, 1) or_return
		}
		append(arr, elem)
		return nil
	}

	push_str :: proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
		if len(s) == 0 {
			return nil
		}
		// `grow_for` doubles capacity, so it must only run when the string does not fit:
		// calling it unconditionally per attribute pair made `new_src` capacity explode
		// exponentially (2x per push) and OOM once an element carried ~19 attributes.
		if cap(dst^) - len(dst^) < len(s) {
			docbuf.grow_for(dst, len(s)) or_return
		}
		append(dst, s)
		return nil
	}

	append_attr_pair :: proc(
		doc: ^tape.Document,
		new_nodes: ^[dynamic]tape.Node,
		new_src: ^[dynamic]u8,
		f: tape.Fact,
		scratch: runtime.Allocator,
	) -> runtime.Allocator_Error {
		name_tok, val_tok := tape.attribute(doc, f)
		stack_name: [128]u8 = ---
		name_s, name_owned, nst := tape.decode_text(doc, name_tok, stack_name[:], scratch)
		defer if name_owned != nil {
			delete(name_owned, scratch)
		}
		if nst == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		k_lo := u64(len(new_src^))
		ma_push(new_src, u8('@')) or_return
		push_str(new_src, name_s) or_return
		k_n := u32(u64(len(new_src^)) - k_lo)

		stack_val: [256]u8 = ---
		val_s, val_owned, vst := tape.decode_text(doc, val_tok, stack_val[:], scratch)
		defer if val_owned != nil {
			delete(val_owned, scratch)
		}
		if vst == .Out_Of_Memory {
			return .Out_Of_Memory
		}
		v_lo := u64(len(new_src^))
		push_str(new_src, val_s) or_return
		v_n := u32(len(val_s))

		ma_push(new_nodes, tape.Node{lo = k_lo, n = k_n, kind = .String, role = .Key, spelling = 0}) or_return
		ma_push(new_nodes, tape.Node{lo = v_lo, n = v_n, kind = .String, role = .Value, spelling = 0}) or_return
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
		scratch: runtime.Allocator,
	) -> runtime.Allocator_Error {
		orig := doc.nodes[old_idx]
		flo := docbuf.facts_from(doc.facts, old_idx)
		fhi := flo
		attr_n := u32(0)
		for fhi < len(doc.facts) && doc.facts[fhi].node == old_idx {
			if doc.facts[fhi].kind == .Attribute {
				attr_n += 1
			}
			fhi += 1
		}

		if orig.kind == .Object {
			new_idx := tape.Node_Index(len(new_nodes^))
			old_to_new[old_idx] = new_idx
			ma_push(new_nodes, orig) or_return
			for k := flo; k < fhi; k += 1 {
				if doc.facts[k].kind == .Attribute {
					append_attr_pair(doc, new_nodes, new_src, doc.facts[k], scratch) or_return
				}
			}
			ma_push(frames, Attr_Frame{
				new_idx     = new_idx,
				old_end     = old_idx + tape.Node_Index(orig.n),
				cur         = old_idx + 1,
				child_count = attr_n,
				is_object   = true,
			}) or_return
			return nil
		}

		if orig.kind == .Array {
			new_idx := tape.Node_Index(len(new_nodes^))
			old_to_new[old_idx] = new_idx
			ma_push(new_nodes, orig) or_return
			ma_push(frames, Attr_Frame{
				new_idx     = new_idx,
				old_end     = old_idx + tape.Node_Index(orig.n),
				cur         = old_idx + 1,
				child_count = 0,
				is_object   = false,
			}) or_return
			return nil
		}

		if attr_n > 0 {
			new_idx := tape.Node_Index(len(new_nodes^))
			old_to_new[old_idx] = new_idx
			ma_push(new_nodes, tape.Node{lo = orig.lo, kind = .Object, role = .Value}) or_return
			for k := flo; k < fhi; k += 1 {
				if doc.facts[k].kind == .Attribute {
					append_attr_pair(doc, new_nodes, new_src, doc.facts[k], scratch) or_return
				}
			}
			children := attr_n
			if orig.kind != .Null {
				if !has_text_key^ {
					text_key_off^ = u64(len(new_src^))
					push_str(new_src, tape.TEXT_KEY) or_return
					has_text_key^ = true
				}
				ma_push(new_nodes, tape.Node{
					lo       = text_key_off^,
					n        = u32(len(tape.TEXT_KEY)),
					kind     = .String,
					role     = .Key,
					spelling = tape.SPELLING_TEXT_KEY,
				}) or_return
				ma_push(new_nodes, orig) or_return
				children += 1
			}
			new_nodes[new_idx].n = u32(len(new_nodes^)) - u32(new_idx)
			new_nodes[new_idx].spelling = u16(min(children, u32(tape.MAX_CHILDREN)))
			if children >= u32(tape.MAX_CHILDREN) {
				ma_push(sat_counts, tape.Child_Count{node = new_idx, count = children}) or_return
			}
			return nil
		}

		old_to_new[old_idx] = tape.Node_Index(len(new_nodes^))
		ma_push(new_nodes, orig) or_return
		return nil
	}

	emit_value(doc, tape.ROOT, old_to_new, &new_nodes, &new_src, &sat_counts, &frames, &text_key_off, &has_text_key, scratch) or_return

	for len(frames) > 0 {
		f := &frames[len(frames) - 1]
		if f.cur >= f.old_end {
			new_nodes[f.new_idx].n = u32(len(new_nodes)) - u32(f.new_idx)
			new_nodes[f.new_idx].spelling = u16(min(f.child_count, u32(tape.MAX_CHILDREN)))
			if f.child_count >= u32(tape.MAX_CHILDREN) {
				ma_push(&sat_counts, tape.Child_Count{node = f.new_idx, count = f.child_count}) or_return
			}
			pop(&frames)
			continue
		}
		if f.is_object {
			k_old := f.cur
			v_old := k_old + 1
			f.cur = tape.node_after(doc, v_old)
			f.child_count += 1
			old_to_new[k_old] = tape.Node_Index(len(new_nodes))
			ma_push(&new_nodes, doc.nodes[k_old]) or_return
			emit_value(doc, v_old, old_to_new, &new_nodes, &new_src, &sat_counts, &frames, &text_key_off, &has_text_key, scratch) or_return
		} else {
			v_old := f.cur
			f.cur = tape.node_after(doc, v_old)
			f.child_count += 1
			emit_value(doc, v_old, old_to_new, &new_nodes, &new_src, &sat_counts, &frames, &text_key_off, &has_text_key, scratch) or_return
		}
	}

	// Remap all non-`.Attribute` facts preserving node order.
	fact_entries: [dynamic]docbuf.Remapped_Fact
	fact_entries.allocator = scratch
	defer delete(fact_entries)
	new_present := doc.present - {.Attribute}
	if len(doc.facts) > 0 {
		for f, k in doc.facts {
			if f.kind == .Attribute {
				continue
			}
			mapped := old_to_new[f.node]
			if mapped == tape.NO_NODE {
				continue
			}
			nf := f
			nf.node = mapped
			ma_push(&fact_entries, docbuf.Remapped_Fact{fact = nf, order = u32(k)}) or_return
		}
	}
	new_facts: []tape.Fact
	defer if !committed {
		delete(new_facts, doc_alloc)
	}
	if len(fact_entries) > 0 {
		raw_f := tape.alloc_exact(len(fact_entries) * size_of(tape.Fact), align_of(tape.Fact), doc_alloc) or_return
		out_f := ([^]tape.Fact)(raw_data(raw_f))[:len(fact_entries)]
		for e, idx in fact_entries {
			out_f[idx] = e.fact
		}
		new_facts = out_f
	}

	new_counts: []tape.Child_Count
	defer if !committed {
		delete(new_counts, doc_alloc)
	}
	if len(sat_counts) > 0 {
		docbuf.sort_counts(sat_counts[:])
		raw_c := tape.alloc_exact(len(sat_counts) * size_of(tape.Child_Count), align_of(tape.Child_Count), doc_alloc) or_return
		out_c := ([^]tape.Child_Count)(raw_data(raw_c))[:len(sat_counts)]
		copy(out_c, sat_counts[:])
		new_counts = out_c
	}

	new_ext: ^tape.Doc_Ext
	defer if !committed && new_ext != nil {
		free(new_ext, doc_alloc)
	}
	if doc.ext != nil {
		new_ext = docbuf.remap_ext(doc, tape.ROOT, tape.Node_Index(len(doc.nodes)), old_to_new, new_nodes[:], fact_entries[:], doc_alloc, scratch) or_return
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
