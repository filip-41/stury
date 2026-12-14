package fuzz_diff

import "base:runtime"
import "core:c"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/cbor"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/diff"
import "stury:lib/query"

// Engine-free harness: Structural diff (Sequence/Set/Position + facts) <-> RFC 6902 & RFC 7396
// patch round-trip verification + hostile untrusted patch application across JSON/YAML/TOML/CBOR.

@(private = "file")
is_query_budget_err :: proc(h: ^query.Heap) -> bool {
	e := query.take_error(h)
	defer query.destroy_error(h, &e)
	return e.kind == .Memory || e.kind == .Depth || e.kind == .Budget
}

@(private = "file")
value_to_json_doc :: proc(
	h: ^query.Heap,
	v: query.Value,
	label: string,
	alloc: runtime.Allocator,
) -> (doc: tape.Document, ok: bool) {
	// Materialize through `built_deep` so raw `.Node` literals (e.g. `21e309` overflowing f64 to +Inf,
	// or >17-digit decimals) normalize identically to `apply_patch_ops`'s materialized values.
	deep, dst := query.built_deep(h, v)
	if dst != .Ok {
		_ = is_query_budget_err(h)
		return {}, false
	}
	defer query.release(h, deep)

	buf := make([dynamic]u8, 0, 256, alloc)
	if query.write_json(h, &buf, deep, {}) != .Ok {
		_ = is_query_budget_err(h)
		delete(buf)
		return {}, false
	}
	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	jdoc, jerr := json.build(buf[:], .Json, reopts, alloc)
	if jerr != nil {
		delete(buf)
		if fc.is_syntax_err(jerr) {
			fc.fuzz_abort("%s: emitted invalid JSON: %v", label, jerr)
		}
		return {}, false
	}
	// Ownership of `buf` transfers to `jdoc.src` via `.Owns_Src` (`tape.destroy` frees `raw_data(jdoc.src)`).
	jdoc.flags += {.Owns_Src}
	return jdoc, true
}

@(private = "file")
build_fmt :: proc(src: []u8, fmt_id: u8, opts: tape.Options, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
	switch fmt_id {
	case 0: return json.build(src, .Json, opts, alloc)
	case 1: return yaml.build(src, .Yaml_1_2, opts, alloc)
	case 2: return toml.build(src, .Toml_1_1, opts, alloc)
	case 3: return cbor.build(src, .Cbor, opts, alloc)
	}
	return json.build(src, .Json, opts, alloc)
}

@(export)
stury_fuzz_diff_patch :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "diff_patch", run_diff_patch)
}

@(private = "file")
run_diff_patch :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	fmt_id := flags & 0x03
	// Binary-safe length-prefixed split for CBOR so 0x00 bytes don't truncate payloads.
	lhs, rhs: []u8
	if fmt_id == 3 {
		lhs, rhs = fc.cursor_split_len(cur)
	} else {
		lhs, rhs = fc.cursor_split_nul(cur)
	}
	if len(lhs) > 16384 || len(rhs) > 16384 {
		return
	}

	opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
	doc_a, ea := build_fmt(lhs, fmt_id, opts, alloc)
	if ea != nil {
		return
	}
	defer tape.destroy(&doc_a)

	doc_b, eb := build_fmt(rhs, fmt_id, opts, alloc)
	if eb != nil {
		return
	}
	defer tape.destroy(&doc_b)

	// 1. Structural diff across Sequence / Set / Position array modes + facts/attributes toggles.
	arr_modes := [3]diff.Arrays{.Sequence, .Set, .Position}
	dopts := diff.Options{
		arrays     = arr_modes[(flags >> 4) % 3],
		facts      = (flags & 0x04) != 0,
		attributes = (flags & 0x40) != 0,
	}
	if dres, derr := diff.diff_documents(&doc_a, &doc_b, dopts, alloc); derr == nil {
		diff.destroy_result(&dres)
	}

	h: query.Heap
	query.heap_init(&h, alloc, fc.REVALIDATE_BUDGET.memory, int(fc.REVALIDATE_BUDGET.depth))
	defer query.heap_destroy(&h)

	va, sa := query.document_value(&h, doc_a, owned = false)
	if sa != .Ok {
		return
	}
	defer query.release(&h, va)

	vb, sb := query.document_value(&h, doc_b, owned = false)
	if sb != .Ok {
		return
	}
	defer query.release(&h, vb)

	b_norm, has_b_norm := value_to_json_doc(&h, vb, "diff_patch(b_norm)", alloc)
	defer if has_b_norm { tape.destroy(&b_norm) }

	// 2. RFC 6902 patch round-trip: apply(A, diff_to_patch(A, B)) == B.
	patch, perr := diff.diff_to_patch(&doc_a, &doc_b, {}, alloc)
	if perr == nil {
		defer diff.destroy_patch(&patch)
		if !patch.truncated && !patch.too_deep && !patch.partial {
			patched, pst := query.apply_patch_ops(&h, va, patch.ops)
			if pst != .Ok {
				if !is_query_budget_err(&h) {
					fc.fuzz_abort("diff_patch(rfc6902): apply_patch_ops failed on complete diff_to_patch")
				}
			} else {
				defer query.release(&h, patched)
				if pdoc, pok := value_to_json_doc(&h, patched, "diff_patch(rfc6902)", alloc); pok {
					defer tape.destroy(&pdoc)
					if has_b_norm {
						chk.check_roundtrip_diff(&pdoc, &b_norm, "diff_patch(rfc6902)", alloc)
					}
				}
			}
		}
	}

	// 3. RFC 7396 Merge Patch round-trip: apply_merge_patch(A, diff_merge_patch(A, B)) == B.
	if mp, mst := query.diff_merge_patch(&h, va, vb); mst == .Ok {
		defer query.release(&h, mp)
		applied, ast := query.apply_merge_patch(&h, va, mp)
		if ast != .Ok {
			if !is_query_budget_err(&h) {
				fc.fuzz_abort("diff_patch(rfc7396): apply_merge_patch failed on generated merge patch")
			}
		} else {
			defer query.release(&h, applied)
			if mdoc, mok := value_to_json_doc(&h, applied, "diff_patch(rfc7396)", alloc); mok {
				defer tape.destroy(&mdoc)
				if has_b_norm {
					chk.check_roundtrip_diff(&mdoc, &b_norm, "diff_patch(rfc7396)", alloc)
				}
			}
		}
	}

	// 4. Hostile arbitrary patch application (treating `rhs` as an untrusted RFC 6902 / 7396 patch).
	if (flags & 0x08) != 0 {
		if hv, hst := query.apply_patch_value(&h, va, vb); hst == .Ok {
			query.release(&h, hv)
		} else {
			_ = is_query_budget_err(&h)
		}
		if mv, mst := query.apply_merge_patch(&h, va, vb); mst == .Ok {
			query.release(&h, mv)
		} else {
			_ = is_query_budget_err(&h)
		}
	}
}
