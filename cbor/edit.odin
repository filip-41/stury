package cbor

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving CBOR editing over `edit.Overlay`, reusing `cbor.write` for modified/upgraded
// leaves and untouched base subtrees (binary16 subnormals, bignums, canonical heads, sorted maps,
// child tags) and `walk_fragment` incremental splicing.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Value :: edit.Edit_Value
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	same_family := ov != nil && ov.base != nil && ov.base.format != nil && read_as_cbor(ov.base)
	ctx := Cbor_Edit_Ctx{
		spec        = resolved,
		verbatim_ok = same_family && (resolved == .Cbor || ov.base.format == as(resolved)),
		allocator   = allocator,
	}
	flags: edit.Binary_Flags
	if same_family {
		flags += {.Same_Family}
	}
	if resolved != .Cbor {
		flags += {.Strict}
	}
	if resolved == .Deterministic || resolved == .Length_First {
		flags += {.Sorted_Maps}
	}
	if resolved == .Length_First {
		flags += {.Length_First}
	}
	bspec := edit.Binary_Spec{
		target         = as(resolved),
		flags          = flags,
		head_len       = cbor_head_len,
		is_indefinite  = cbor_is_indefinite,
		put_indefinite = cbor_put_indefinite,
		put_break      = cbor_put_break,
		put_head       = cbor_put_container_head,
		put_key        = cbor_put_key_dyn,
		put_base_key   = cbor_put_base_key,
		emit_tags      = cbor_emit_tags,
		spell_value    = cbor_spell_value,
		validate       = cbor_edit_validate,
		data           = &ctx,
	}
	return edit.commit_binary(ov, &bspec, opts, allocator)
}

commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	doc: tape.Document,
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	r := commit(ov, resolved, opts, allocator) or_return
	ctx := Cbor_Edit_Ctx{spec = resolved, allocator = allocator}
	eff_opts := opts
	eff_opts.target = as(resolved)
	d, serr := edit.splice_document(ov.base, &r, eff_opts, cbor_walk_fragment_cb, &ctx, cbor_full_build_cb, &ctx, allocator)
	if serr != nil {
		edit.destroy_commit_result(&r)
		return {}, {}, serr
	}
	return d, r, nil
}

// Walks ONLY `src[range.lo:range.hi]` as one CBOR item and shifts every token/fact/count offset by `range.lo`.
@(private)
walk_fragment :: proc(
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	spec := Spec.Cbor,
	allocator := context.allocator,
) -> (
	ft: edit.Fragment_Tape,
	err: tape.Error,
) {
	eff_depth := ctx.budget.depth if ctx.budget.depth > 0 else u32(tape.DEFAULT_DEPTH)
	if ctx.base_depth > eff_depth {
		return {}, tape.Exceeded{kind = .Depth, at = range.lo}
	}
	avail := max(u32(1), eff_depth - ctx.base_depth)
	d := build(src[range.lo:range.hi], spec, {budget = {depth = avail}}, allocator) or_return
	sft, aerr := edit.shift_fragment_tape(&d, range.lo, 0, 0, allocator)
	if aerr != nil {
		return {}, aerr
	}
	return sft, nil
}

@(private = "file")
Cbor_Edit_Ctx :: struct {
	spec:        Spec,
	verbatim_ok: bool,
	allocator:   runtime.Allocator,
}

@(private = "file")
cbor_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> (Spec, bool) {
	if f != nil && f.id >= ID && f.id <= ID + tape.Format_Id(max(Spec)) {
		return Spec(f.id - ID), true
	}
	return .Cbor, false
}

@(private = "file", require_results)
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> (Spec, Edit_Error) {
	if s, ok := spec.?; ok && s > max(Spec) {
		return .Cbor, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := cbor_spec_of(opts.target)
		if !ok {
			return .Cbor, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := cbor_spec_of(ov.base.format); ok {
			return s, nil
		}
	}
	return .Cbor, nil
}

@(private = "file")
cbor_walk_fragment_cb :: proc(
	data: rawptr,
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	allocator: runtime.Allocator,
) -> (edit.Fragment_Tape, tape.Error) {
	cc := (^Cbor_Edit_Ctx)(data)
	return walk_fragment(src, range, ctx, cc.spec, allocator)
}

@(private = "file")
cbor_full_build_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	cc := (^Cbor_Edit_Ctx)(data)
	return build(src, cc.spec, {}, allocator)
}

@(private = "file")
cbor_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cc := (^Cbor_Edit_Ctx)(data)
	return validate(src, cc.spec, {}, allocator)
}

@(private = "file")
cbor_head_len :: proc "contextless" (src: []u8, at: u64) -> u64 {
	if at >= u64(len(src)) {
		return 0
	}
	switch src[at] & 31 {
	case 24: return 2
	case 25: return 3
	case 26: return 5
	case 27: return 9
	}
	return 1
}

@(private = "file")
cbor_is_indefinite :: proc "contextless" (src: []u8, at: u64) -> bool {
	return at < u64(len(src)) && (src[at] & 31) == 31
}

@(private = "file")
cbor_put_indefinite :: proc(_: rawptr, is_obj: bool, out: ^[dynamic]u8) -> edit.Error {
	major := u8(5) if is_obj else u8(4)
	append(out, (major << 5) | 31) or_return
	return nil
}

@(private = "file")
cbor_put_break :: proc(_: rawptr, out: ^[dynamic]u8) -> edit.Error {
	append(out, 0xFF) or_return
	return nil
}

@(private = "file")
cbor_put_head_raw :: proc(major: u8, arg: u64, out: ^[dynamic]u8) -> edit.Error {
	b: [9]u8 = ---
	n := cbor_put_head(&b[0], major, arg)
	append(out, ..b[:n]) or_return
	return nil
}

@(private = "file")
cbor_put_container_head :: proc(_: rawptr, is_obj: bool, count: u64, out: ^[dynamic]u8) -> edit.Error {
	return cbor_put_head_raw(5 if is_obj else 4, count, out)
}

@(private = "file")
cbor_put_key_dyn :: proc(_: rawptr, key: string, node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	_ = node
	cbor_put_head_raw(3, u64(len(key)), out) or_return
	append(out, key) or_return
	return nil
}

@(private = "file")
cbor_put_base_key :: proc(data: rawptr, doc: ^tape.Document, base_key: tape.Node_Index, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error {
	cc := (^Cbor_Edit_Ctx)(data)
	bnode := doc.nodes[base_key]
	for f in tape.facts_of(doc, base_key) {
		if f.kind == .Tag_Number {
			if num, ok := tape.fact_number(doc, f); ok && ((num.kind == .Int && i64(num.bits) >= 0) || num.kind == .Uint) {
				cbor_put_head_raw(6, num.bits, out) or_return
			} else {
				dropped^ += {.Tag_Number}
			}
		} else {
			dropped^ += {f.kind}
		}
	}
	#partial switch bnode.kind {
	case .Null:
		append(out, 0xF6) or_return
		return nil
	case .False:
		append(out, 0xF4) or_return
		return nil
	case .True:
		append(out, 0xF5) or_return
		return nil
	case .Bytes:
		span := tape.span_bytes(doc, bnode.lo, bnode.n)
		cbor_put_head_raw(2, u64(len(span)), out) or_return
		append(out, ..span) or_return
		return nil
	case .String, .Plain:
		tk := edit.decode_node_text_tmp(doc, base_key, cc.allocator) or_return
		defer edit.free_tmp_text(tk, cc.allocator)
		cbor_put_head_raw(3, u64(len(tk.text)), out) or_return
		append(out, tk.text) or_return
		return nil
	case .Number:
		if num, ok := tape.node_number(doc, base_key); ok {
			switch num.kind {
			case .Int:
				if i64(num.bits) < 0 {
					return cbor_put_head_raw(1, ~num.bits, out)
				}
				return cbor_put_head_raw(0, num.bits, out)
			case .Uint:
				return cbor_put_head_raw(0, num.bits, out)
			case .Float:
				b: [9]u8 = ---
				n := cbor_put_f64(&b[0], transmute(f64)num.bits)
				append(out, ..b[:n]) or_return
				return nil
			case .Wide:
			}
		}
	}
	return edit.refuse(.Unspellable_Value, "unsupported CBOR map key kind", base_key)
}

@(private = "file")
cbor_emit_base_tags :: proc(doc: ^tape.Document, base_node: tape.Node_Index, strict: bool, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error {
	if doc == nil || base_node == tape.NO_NODE || doc.format == nil {
		return nil
	}
	if read_as_cbor(doc) && !strict && .Held not_in doc.flags {
		tlo, ilo, _ := edit.binary_item_span(doc, base_node)
		if tlo < ilo {
			append(out, ..doc.src[tlo:ilo]) or_return
		}
		return nil
	}
	for f in tape.facts_of(doc, base_node) {
		if f.kind == .Tag_Number {
			if num, ok := tape.fact_number(doc, f); ok && ((num.kind == .Int && i64(num.bits) >= 0) || num.kind == .Uint) {
				cbor_put_head_raw(6, num.bits, out) or_return
			} else {
				dropped^ += {.Tag_Number}
			}
		}
	}
	return nil
}

@(private = "file")
cbor_emit_tags :: proc(
	data: rawptr,
	doc: ^tape.Document,
	n: ^edit.Edit_Node,
	base_c: tape.Node_Index,
	tags_lo, item_lo: u64,
	dropped: ^tape.Facts,
	out: ^[dynamic]u8,
) -> edit.Error {
	cc := (^Cbor_Edit_Ctx)(data)
	has_tag_override := false
	tag_fo: edit.Fact_Override
	for f in n.facts {
		if f.kind == .Tag_Number {
			has_tag_override = true
			tag_fo = f
		} else if !f.deleted {
			dropped^ += {f.kind}
		}
	}
	if !has_tag_override {
		if base_c != tape.NO_NODE {
			return cbor_emit_base_tags(doc, base_c, cc.spec != .Cbor, dropped, out)
		}
		if doc != nil && .Held not_in doc.flags && tags_lo != tape.NO_BYTE && tags_lo < item_lo {
			if cc.spec == .Cbor {
				append(out, ..doc.src[tags_lo:item_lo]) or_return
			} else if n.base != tape.NO_NODE {
				return cbor_emit_base_tags(doc, n.base, true, dropped, out)
			}
		}
		return nil
	}
	if tag_fo.deleted {
		return nil
	}
	if tag_fo.number < 0 {
		err_at := tags_lo if n.base != tape.NO_NODE else tape.NO_BYTE
		return edit.refuse(.Fact_No_Place, "CBOR tag must be a non-negative integer", n.base, err_at)
	}
	return cbor_put_head_raw(6, u64(tag_fo.number), out)
}

@(private = "file")
write_base_subtree :: proc(doc: ^tape.Document, spec: Spec, at: tape.Node_Index, dropped: ^tape.Facts, allocator: runtime.Allocator, out: ^[dynamic]u8) -> edit.Error {
	encoded, wdrop, werr := write(doc, spec, {node = at}, allocator)
	if werr != nil {
		return cbor_write_err(werr)
	}
	defer delete(encoded, allocator)
	dropped^ += wdrop
	append(out, ..encoded) or_return
	return nil
}

// Reuses `cbor.write` directly for untouched base subtrees (preserving descendant tags, non-string keys,
// and folded bignums) and via `edit.materialize_subtree` for edited scalar leaves.
@(private = "file")
cbor_spell_value :: proc(data: rawptr, ov: ^Overlay, h: Handle, base_node: tape.Node_Index, dropped: ^tape.Facts, out: ^[dynamic]u8) -> edit.Error {
	cc := (^Cbor_Edit_Ctx)(data)
	doc := ov.base
	if h == edit.NO_HANDLE {
		return write_base_subtree(doc, cc.spec, base_node, dropped, cc.allocator, out)
	}
	n, ok := edit.get_node(ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid overlay handle")
	}
	if !n.has_edits && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE {
		return write_base_subtree(doc, cc.spec, n.base, dropped, cc.allocator, out)
	}
	if n.state == .Replaced && n.val.kind == .Raw {
		append(out, n.val.text) or_return
		return nil
	}
	if n.state == .Replaced && n.val.kind == .Base_Ref {
		ref_bn := n.val.base_ref
		has_tag_override := false
		for f in n.facts {
			if f.kind == .Tag_Number {
				has_tag_override = true
			}
		}
		if !has_tag_override {
			for f in n.facts {
				if !f.deleted {
					dropped^ += {f.kind}
				}
			}
			if cc.verbatim_ok && .Held not_in doc.flags {
				tlo, _, ihi := edit.binary_item_span(doc, ref_bn)
				append(out, ..doc.src[tlo:ihi]) or_return
				return nil
			}
			return write_base_subtree(doc, cc.spec, ref_bn, dropped, cc.allocator, out)
		}
		tlo, ilo, ihi := edit.binary_item_span(doc, ref_bn)
		cbor_emit_tags(data, doc, n, ref_bn, tlo, ilo, dropped, out) or_return
		if cc.verbatim_ok && .Held not_in doc.flags {
			append(out, ..doc.src[ilo:ihi]) or_return
			return nil
		}
		tmp_doc := edit.materialize_subtree(ov, h, tape.NO_NODE, {flags = {.Skip_Root_Tags}}, cc.allocator) or_return
		defer tape.destroy_document(&tmp_doc)
		return write_base_subtree(&tmp_doc, cc.spec, tape.ROOT, dropped, cc.allocator, out)
	}

	tag_base := base_node if base_node != tape.NO_NODE else n.base
	tlo, ilo: u64 = tape.NO_BYTE, tape.NO_BYTE
	if tag_base != tape.NO_NODE {
		tlo, ilo, _ = edit.binary_item_span(doc, tag_base)
	}
	cbor_emit_tags(data, doc, n, tag_base, tlo, ilo, dropped, out) or_return

	// Direct zero-allocation spelling for replaced scalar leaves.
	if n.state == .Replaced {
		#partial switch n.val.kind {
		case .Null:
			append(out, 0xF6) or_return
			return nil
		case .False:
			append(out, 0xF4) or_return
			return nil
		case .True:
			append(out, 0xF5) or_return
			return nil
		case .Int:
			if n.val.i < 0 {
				return cbor_put_head_raw(1, ~u64(n.val.i), out)
			}
			return cbor_put_head_raw(0, u64(n.val.i), out)
		case .Uint:
			return cbor_put_head_raw(0, n.val.u, out)
		case .Float:
			b: [9]u8 = ---
			cnt := cbor_put_f64(&b[0], n.val.f)
			append(out, ..b[:cnt]) or_return
			return nil
		case .String:
			if _, vok := kernel.utf8_valid_fast(transmute([]u8)n.val.text); !vok {
				return edit.refuse(.Unspellable_Value, "invalid UTF-8 in CBOR string", tag_base)
			}
			cbor_put_head_raw(3, u64(len(n.val.text)), out) or_return
			append(out, n.val.text) or_return
			return nil
		case .Bytes:
			cbor_put_head_raw(2, u64(len(n.val.raw)), out) or_return
			append(out, ..n.val.raw) or_return
			return nil
		}
	}

	tmp_doc := edit.materialize_subtree(ov, h, base_node, {flags = {.Skip_Root_Tags}}, cc.allocator) or_return
	defer tape.destroy_document(&tmp_doc)
	return write_base_subtree(&tmp_doc, cc.spec, tape.ROOT, dropped, cc.allocator, out)
}

@(private = "file")
cbor_write_err :: proc "contextless" (err: Write_Error) -> edit.Error {
	#partial switch e in err {
	case runtime.Allocator_Error:
		return e
	case ops_write.Refused:
		return edit.refuse(.Unspellable_Value, "value cannot be encoded in target CBOR spec", e.node)
	case tape.Bad_Option:
		return e
	case:
		return edit.refuse(.Unspellable_Value, "CBOR write failed")
	}
}
