package stury

import "base:runtime"
import "stury:engine"
import "stury:lib/core/tape"
import ops_diff "stury:lib/ops/diff"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"

// High-level RFC 6902 JSON Patch (`patch_apply`) and RFC 7396 JSON Merge Patch
// (`merge_patch_apply`, `merge_patch_diff`) over any registered format `Spec`, `Document`, or `query.Value`.

Patch_Fault :: struct {
	kind:   query.Error_Kind,
	detail: string,
}

Patch_Error :: union {
	tape.Error,
	ops_write.Error,
	Patch_Fault,
}

Diff_Patch :: ops_diff.Patch
diff_to_patch :: ops_diff.diff_to_patch
destroy_diff_patch :: ops_diff.destroy_patch

// Applies an RFC 6902 JSON Patch atomically over formatted bytes, `Document`s, `ops_diff.Patch_Op` slices,
// or `query.Value`s on a caller-managed `query.Heap`.
patch_apply :: proc {
	patch_apply_bytes,
	patch_apply_document,
	patch_apply_ops_document,
	query.apply_patch_ops,
	query.apply_patch_value,
}

// Applies an RFC 7396 JSON Merge Patch over formatted bytes, `Document`s, or `query.Value`s.
merge_patch_apply :: proc {
	merge_patch_apply_bytes,
	merge_patch_apply_document,
	query.apply_merge_patch,
}

// Computes an RFC 7396 JSON Merge Patch transforming `a` into `b` over formatted bytes, `Document`s, or `query.Value`s.
merge_patch_diff :: proc {
	merge_patch_diff_bytes,
	merge_patch_diff_document,
	query.diff_merge_patch,
}

@(private = "file")
resolve_patch_output_spec :: proc "contextless" (to: Spec, doc: ^Document) -> (Spec, bool) {
	if to != nil {
		_, ok := engine.entry_of_spec(to)
		return to, ok
	}
	if doc != nil && doc.format != nil {
		if s, ok := engine.spec_of(doc.format); ok {
			return s, true
		}
	}
	return engine.spec_of_id(.Json), true
}

@(private = "file")
write_patch_value :: proc(
	h: ^query.Heap,
	v: query.Value,
	spec: Spec,
	opts: ops_write.Options,
	allocator: runtime.Allocator,
) -> (
	text: []u8,
	err: Patch_Error,
) {
	doc, derr := engine.value_to_document(h, v, engine.is_binary_spec(spec), 0, nil, allocator)
	if derr != nil {
		return nil, derr
	}
	defer tape.destroy_document(&doc)
	out, _, werr := engine.write(&doc, spec, opts, allocator)
	if werr != nil {
		return nil, werr
	}
	return out, nil
}

@(private = "file")
patch_error_from_heap :: proc(h: ^query.Heap, budget: tape.Budget) -> Patch_Error {
	e := query.take_error(h)
	defer query.destroy_error(h, &e)
	#partial switch e.kind {
	case .Memory:
		if budget.memory > 0 {
			return tape.Error(tape.Exceeded{kind = .Memory})
		}
		return tape.Error(runtime.Allocator_Error.Out_Of_Memory)
	case .Depth:
		return tape.Error(tape.Exceeded{kind = .Depth})
	case .Budget:
		return tape.Error(tape.Exceeded{kind = e.budget})
	}
	return Patch_Fault{kind = e.kind, detail = e.detail}
}

@(private = "file")
Patch_Binary_Op :: #type proc(h: ^query.Heap, a, b: query.Value) -> (query.Value, query.Status)

@(private = "file", require_results)
patch_two_docs_common :: proc(
	doc_a, doc_b: ^Document,
	name_a, name_b: string,
	to: Spec,
	fallback_to_doc: bool,
	op: Patch_Binary_Op,
	opts: ops_write.Options,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> (text: []u8, err: Patch_Error) {
	if doc_a == nil || len(doc_a.nodes) == 0 {
		return nil, tape.Error(tape.Bad_Option{name_a})
	}
	if doc_b == nil || len(doc_b.nodes) == 0 {
		return nil, tape.Error(tape.Bad_Option{name_b})
	}
	out_spec, ok := resolve_patch_output_spec(to, doc_a if fallback_to_doc else nil)
	if !ok {
		return nil, ops_write.Error(tape.Bad_Option{"to"})
	}

	h: query.Heap
	query.heap_init(&h, allocator, budget.memory, clamp_depth(budget.depth))
	defer query.heap_destroy(&h)

	va, sa := query.document_value(&h, doc_a^, owned = false)
	if sa != .Ok {
		return nil, patch_error_from_heap(&h, budget)
	}
	defer query.release(&h, va)

	vb, sb := query.document_value(&h, doc_b^, owned = false)
	if sb != .Ok {
		return nil, patch_error_from_heap(&h, budget)
	}
	defer query.release(&h, vb)

	out_v, os := op(&h, va, vb)
	if os != .Ok {
		return nil, patch_error_from_heap(&h, budget)
	}
	defer query.release(&h, out_v)

	return write_patch_value(&h, out_v, out_spec, opts, allocator)
}

@(private = "file", require_results)
patch_bytes_common :: proc(
	src_a: []u8,
	spec_a: Spec,
	spec_a_name: string,
	src_b: []u8,
	eff_spec_b, eff_to: Spec,
	read_a, read_b: tape.Options,
	fallback_to_doc: bool,
	op: Patch_Binary_Op,
	opts: ops_write.Options,
	allocator: runtime.Allocator,
) -> (text: []u8, err: Patch_Error) {
	if spec_a == nil {
		return nil, tape.Error(tape.Bad_Option{spec_a_name})
	}
	doc_a, err_a := engine.build(src_a, spec_a, read_a, allocator)
	if err_a != nil {
		return nil, err_a
	}
	defer tape.destroy_document(&doc_a)

	doc_b, err_b := engine.build(src_b, eff_spec_b, read_b, allocator)
	if err_b != nil {
		return nil, err_b
	}
	defer tape.destroy_document(&doc_b)

	budget := merge_budget(read_a.budget, read_b.budget)
	return patch_two_docs_common(&doc_a, &doc_b, "doc", "patch", eff_to, fallback_to_doc, op, opts, budget, allocator)
}

@(private = "file", require_results)
patch_apply_bytes :: proc(
	src: []u8, spec: Spec, patch_src: []u8, patch_spec: Spec = nil, to: Spec = nil,
	read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator,
) -> ([]u8, Patch_Error) {
	return patch_bytes_common(src, spec, "spec", patch_src, patch_spec if patch_spec != nil else engine.spec_of_id(.Json), to if to != nil else spec, read, read, true, query.apply_patch_value, opts, allocator)
}

@(private = "file", require_results)
patch_apply_document :: proc(
	doc, patch_doc: ^Document, to: Spec = nil, opts := ops_write.Options{}, budget := tape.Budget{}, allocator := context.allocator,
) -> ([]u8, Patch_Error) {
	return patch_two_docs_common(doc, patch_doc, "doc", "patch", to, true, query.apply_patch_value, opts, budget, allocator)
}

@(private = "file", require_results)
patch_apply_ops_document :: proc(
	doc: ^Document,
	ops: []ops_diff.Patch_Op,
	to: Spec = nil,
	opts := ops_write.Options{},
	budget := tape.Budget{},
	allocator := context.allocator,
) -> (
	text: []u8,
	err: Patch_Error,
) {
	if doc == nil || len(doc.nodes) == 0 {
		return nil, tape.Error(tape.Bad_Option{"doc"})
	}
	out_spec, ok := resolve_patch_output_spec(to, doc)
	if !ok {
		return nil, ops_write.Error(tape.Bad_Option{"to"})
	}

	h: query.Heap
	query.heap_init(&h, allocator, budget.memory, clamp_depth(budget.depth))
	defer query.heap_destroy(&h)

	target, ts := query.document_value(&h, doc^, owned = false)
	if ts != .Ok {
		return nil, patch_error_from_heap(&h, budget)
	}
	defer query.release(&h, target)

	patched, as := query.apply_patch_ops(&h, target, ops)
	if as != .Ok {
		return nil, patch_error_from_heap(&h, budget)
	}
	defer query.release(&h, patched)

	return write_patch_value(&h, patched, out_spec, opts, allocator)
}

@(private = "file", require_results)
merge_patch_apply_bytes :: proc(
	src: []u8, spec: Spec, patch_src: []u8, patch_spec: Spec = nil, to: Spec = nil,
	read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator,
) -> ([]u8, Patch_Error) {
	return patch_bytes_common(src, spec, "spec", patch_src, patch_spec if patch_spec != nil else spec, to if to != nil else spec, read, read, true, query.apply_merge_patch, opts, allocator)
}

@(private = "file", require_results)
merge_patch_apply_document :: proc(
	doc, patch_doc: ^Document, to: Spec = nil, opts := ops_write.Options{}, budget := tape.Budget{}, allocator := context.allocator,
) -> ([]u8, Patch_Error) {
	return patch_two_docs_common(doc, patch_doc, "doc", "patch", to, true, query.apply_merge_patch, opts, budget, allocator)
}

@(private = "file", require_results)
merge_patch_diff_bytes :: proc(
	src_a: []u8, spec_a: Spec, src_b: []u8, spec_b: Spec = nil, to: Spec = nil,
	read_a := tape.Options{}, read_b := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator,
) -> ([]u8, Patch_Error) {
	return patch_bytes_common(src_a, spec_a, "spec_a", src_b, spec_b if spec_b != nil else spec_a, to if to != nil else engine.spec_of_id(.Json), read_a, read_b, false, query.diff_merge_patch, opts, allocator)
}

@(private = "file", require_results)
merge_patch_diff_document :: proc(
	doc_a, doc_b: ^Document, to: Spec = nil, opts := ops_write.Options{}, budget := tape.Budget{}, allocator := context.allocator,
) -> ([]u8, Patch_Error) {
	return patch_two_docs_common(doc_a, doc_b, "doc_a", "doc_b", to, false, query.diff_merge_patch, opts, budget, allocator)
}
