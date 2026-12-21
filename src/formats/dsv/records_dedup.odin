package dsv

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// O(W) header duplicate detection and per-batch row-document key deduplication for `records_*`.

// Detects whether any two non-placed header keys match in O(W) time using a stack buffer up to 128 columns.
// Propagates allocation/overflow errors cleanly rather than falling back to quadratic scans.
@(private)
detect_dup_headers :: proc(head: []u8, $S: Spec, keys: []tape.Token, alloc: runtime.Allocator, seed: u64 = 0) -> (has_dup: bool, err: tape.Error) #no_bounds_check {
	if len(keys) < 2 {
		return false, nil
	}
	need, ok := tape.tabular_slots_len(len(keys))
	if !ok {
		return false, runtime.Allocator_Error.Out_Of_Memory
	}
	stack_slots: [256]u32
	slots := stack_slots[:need] if need <= len(stack_slots) else nil
	slots_heap: []u32
	if need > len(stack_slots) {
		aerr: runtime.Allocator_Error
		slots_heap, aerr = make([]u32, need, alloc)
		if aerr = hook.took(aerr, raw_data(slots_heap), need * size_of(u32)); aerr != nil {
			return false, aerr
		}
		slots = slots_heap
	}
	defer if slots_heap != nil {
		delete(slots_heap, alloc)
	}
	return tape.fill_tabular_slots(head, &FORMATS[S], keys, slots, seed) >= 0, nil
}

// Deduplicates repeated header keys across a scanned batch of whole-root row documents in O(W) per row.
// On overflow or OOM, destroys `docs`, terminates `r`, records the translated error, and returns `false`.
@(private)
dedup_scanned_rows :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, caller: runtime.Allocator) -> bool {
	if len(out) == 0 || r.p.no_header || !r.has_dup_headers || !build.demand_is_whole(demand) {
		return true
	}
	resolved := tape.read_dups(&FORMATS[S], r.opts.dups)
	if resolved != .First && resolved != .Last {
		return true
	}
	keys := r.held[:min(r.width, len(r.held))]
	w := len(keys)
	if w < 2 {
		return true
	}

	rb: hook.Read_Budget
	_, scratch := hook.read_budget(&rb, r.opts, caller)
	fail :: proc(r: ^Records, docs: []tape.Document, rb: ^hook.Read_Budget, err: tape.Error) -> bool {
		terr := hook.memory_budget_error(&rb.main, err) if r.opts.budget.memory != 0 else err
		for &d in docs {
			tape.destroy(&d)
		}
		tape.records_window_end(r)
		r.err, r.at = terr, .Done
		return false
	}

	// Precompute per-column duplicate links once per batch in O(W):
	// - `.First`: `link[col] = prev_col >= 0` when `col` repeats an earlier column.
	// - `.Last`:  `link[col] = next_col >= 0` when a later column repeats `col`.
	stack_links: [FRAME_KEYS]i32 = ---
	stack_slots: [256]u32
	links: []i32
	links_heap: []i32
	if w <= len(stack_links) {
		links = stack_links[:w]
	} else {
		lerr: runtime.Allocator_Error
		links_heap, lerr = make([]i32, w, scratch)
		if lerr = hook.took(lerr, raw_data(links_heap), w * size_of(i32)); lerr != nil {
			return fail(r, docs, &rb, lerr)
		}
		links = links_heap
	}
	defer if links_heap != nil {
		delete(links_heap, scratch)
	}
	need, sok := tape.tabular_slots_len(max(w, tape.SMALL_OBJECT))
	if !sok {
		return fail(r, docs, &rb, runtime.Allocator_Error.Out_Of_Memory)
	}
	slots := stack_slots[:need] if need <= len(stack_slots) else nil
	slots_heap: []u32
	if need > len(stack_slots) {
		serr: runtime.Allocator_Error
		slots_heap, serr = make([]u32, need, scratch)
		if serr = hook.took(serr, raw_data(slots_heap), need * size_of(u32)); serr != nil {
			return fail(r, docs, &rb, serr)
		}
		slots = slots_heap
	}
	defer if slots_heap != nil {
		delete(slots_heap, scratch)
	}

	for j in 0 ..< w {
		links[j] = -1
	}
	f := &FORMATS[S]
	head := r.head
	mask := u32(len(slots) - 1)
	next_col: for k, col in keys {
		if k.spelling & tape.SPELLING_PLACED != 0 {
			continue
		}
		i := f.key_hash(head, k, r.opts.seed) & mask
		for ; slots[i] != 0; i = (i + 1) & mask {
			prev := int(slots[i] - 1)
			if tape.same_keys(f, head, k, head, keys[prev]) {
				if resolved == .First {
					links[col] = i32(prev)
				} else {
					links[prev] = i32(col)
				}
				slots[i] = u32(col + 1)
				continue next_col
			}
		}
		slots[i] = u32(col + 1)
	}
	for i in 0 ..< len(out) {
		if out[i].err == nil {
			dedup_row_doc_indexed(&docs[i], resolved, links)
		}
	}
	return true
}

@(private = "file")
dedup_row_doc_finish :: #force_inline proc(doc: ^tape.Document, kept, cells: int) #no_bounds_check {
	if kept == cells {
		return
	}
	new_len := 1 + 2 * kept
	doc.nodes[0].n = u32(new_len)
	doc.nodes[0].spelling = (doc.nodes[0].spelling & ~tape.MAX_CHILDREN) | u16(min(kept, int(tape.MAX_CHILDREN)))
	if len(doc.counts) > 0 && doc.counts[0].node == 0 {
		if kept >= int(tape.MAX_CHILDREN) {
			doc.counts[0].count = u32(kept)
		} else {
			if doc.allocator.procedure != nil {
				delete(doc.counts, doc.allocator)
			}
			doc.counts = nil
		}
	}
	doc.nodes = doc.nodes[:new_len]
}

// O(W) per-row deduplication using precomputed header `links` (zero key compares per row).
@(private = "file")
dedup_row_doc_indexed :: proc(doc: ^tape.Document, dups: tape.Duplicates, links: []i32) #no_bounds_check {
	if len(doc.nodes) < 5 {
		return
	}
	root := doc.nodes[0]
	if root.kind != .Object || root.spelling & tape.CONTAINER_PARTIAL != 0 {
		return
	}
	cells := (len(doc.nodes) - 1) / 2
	if cells < 2 || 1 + 2 * cells != len(doc.nodes) {
		return
	}
	kept := 0
	for j in 0 ..< cells {
		dropped := false
		if j < len(links) {
			ln := links[j]
			if ln >= 0 {
				dropped = (dups == .First) || (int(ln) < cells)
			}
		}
		if !dropped {
			if kept != j {
				doc.nodes[1 + 2 * kept] = doc.nodes[1 + 2 * j]
				doc.nodes[2 + 2 * kept] = doc.nodes[2 + 2 * j]
			}
			kept += 1
		}
	}
	dedup_row_doc_finish(doc, kept, cells)
}
