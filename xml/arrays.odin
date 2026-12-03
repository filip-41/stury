package xml

import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Predicate deciding whether a single element at `path` (decoded element names from the document root, e.g.
// `["root", "item"]`) should be wrapped in a 1-element array under `Xml_Arrays.Schema`.
Array_Predicate :: ops_write.Group_Predicate

// Normalizes `doc` in place according to `mode`, using a strictly iterative pass (explicit heap stack; safe at
// arbitrary nesting depths without recursion, zero `context.temp_allocator`, WASM-clean).
//
// - `.Auto` (or empty document): immediate no-op (`nil`).
// - `.Always`: every non-`#text` child element at depth >= 1 becomes an `.Array` node (even when single).
//   The unique XML document root element (depth 0) is never wrapped under `.Always`. Single `#text` members stay
//   unwrapped; 2+ `#text` members under one element are grouped into an `.Array` to preserve unique keys.
// - `.Schema`: repeated sibling elements (2+ occurrences, adjacent or non-adjacent) are grouped into one `.Array`
//   in document order; a single non-`#text` element is wrapped in a 1-element `.Array` when `pred != nil` and
//   `pred(pred_ctx, path)` returns `true`.
//
// All `tape.Document` invariants are preserved. On any error (including OOM), `doc` is left untouched and leak-free.
@(require_results)
normalize_arrays :: proc(
	doc: ^tape.Document,
	mode: tape.Xml_Arrays,
	pred: Array_Predicate = nil,
	pred_ctx: rawptr = nil,
	allocator := context.allocator,
	budget := tape.Budget{},
) -> (err: tape.Error) {
	if mode > max(tape.Xml_Arrays) { return tape.Bad_Option{"format"} }
	if mode == .Auto { return nil }
	if doc == nil || .Borrowed in doc.flags || doc.partial != nil { return tape.Bad_Option{"document"} }
	if doc.format == nil || doc.format.id != tape.FORMAT_ID_XML { return tape.Bad_Option{"format"} }
	if len(doc.nodes) == 0 || doc.nodes[0].kind <= .Plain { return nil }

	doc_alloc := doc.allocator if doc.allocator.procedure != nil else allocator
	scratch := allocator

	rb: hook.Read_Budget
	eff_doc_alloc, eff_scratch := doc_alloc, scratch
	if budget.memory > 0 {
		// Existing document slices remain live until atomic commit, so charge them against `budget.memory`.
		live := u64(len(doc.nodes)) * u64(size_of(tape.Node)) +
			u64(len(doc.facts)) * u64(size_of(tape.Fact)) +
			u64(len(doc.counts)) * u64(size_of(tape.Child_Count))
		if live > budget.memory {
			return tape.Exceeded{kind = .Memory, at = tape.NO_BYTE}
		}
		rb.main = {backing = doc_alloc, limit = budget.memory, held = live, peer = &rb.scratch}
		rb.scratch = {backing = scratch, limit = budget.memory, peer = &rb.main}
		eff_doc_alloc = hook.memory_budget(&rb.main)
		eff_scratch = hook.memory_budget(&rb.scratch)
	}
	defer if err != nil && budget.memory > 0 {
		err = hook.memory_budget_error(&rb.main, err)
	}

	gopts := ops_write.Group_Options{
		node_limit   = u64(budget.nodes),
		wrap_singles = mode == .Always,
		pred         = pred if mode == .Schema else nil,
		pred_ctx     = pred_ctx,
	}
	res := ops_write.group_members(doc, gopts, eff_doc_alloc, eff_scratch) or_return
	committed := false
	defer if !committed {
		free(raw_data(res.nodes), eff_doc_alloc)
		delete(res.facts, eff_doc_alloc)
		delete(res.counts, eff_doc_alloc)
	}

	// Rebuild `Markup_Ext` namespace scopes/URIs when namespace declarations are present.
	new_ext: ^tape.Doc_Ext
	defer if !committed && new_ext != nil { free(new_ext, eff_doc_alloc) }
	if doc.ext != nil {
		if m, ok := doc.ext.format.(tape.Markup_Ext); ok && len(m.scopes) > 0 {
			new_ext = build_markup_ext(doc, res.nodes, res.facts, m.whole, true, m.dtd, doc.ext.held, doc.ext.origin, eff_doc_alloc, eff_scratch) or_return
		}
	}

	// Commit atomically: release old slices using `doc_alloc` (or unmap if OS-reserved) and install the new ones.
	if .Mapped_Nodes in doc.flags {
		tape.nodes_unmap(doc.nodes)
		doc.flags -= {.Mapped_Nodes}
	} else {
		free(raw_data(doc.nodes), doc_alloc)
	}
	free(raw_data(doc.facts), doc_alloc)
	free(raw_data(doc.counts), doc_alloc)
	doc.nodes, doc.facts, doc.counts = res.nodes, res.facts, res.counts
	if new_ext != nil {
		free(doc.ext, doc_alloc)
		doc.ext = new_ext
	}
	if doc.allocator.procedure == nil {
		doc.allocator = doc_alloc
	}
	committed = true
	return nil
}
