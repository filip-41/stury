package edit

import "base:runtime"
import "core:container/handle_map"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared format-edit helpers deduplicating spec resolution, write-error mapping,
// depth-budgeted fragment walking, and `commit_document` splicing across formats.

// Maps `f` back to its format-local `Spec` enum when `f.id` falls within `[base_id, base_id + max(S)]`.
@(private = "file", require_results)
spec_of :: #force_inline proc "contextless" ($S: typeid, f: ^tape.Format, base_id: tape.Format_Id) -> (S, bool) {
	if f != nil && f.id >= base_id && f.id - base_id <= tape.Format_Id(max(S)) {
		return S(f.id - base_id), true
	}
	return {}, false
}

// Resolves a format's target `Spec` from explicit `spec`, `opts.target`, `ov.base.format`, or `default_spec`.
@(require_results)
resolve_spec :: proc "contextless" (
	ov: ^Overlay,
	spec: Maybe($S),
	opts: Options,
	base_id: tape.Format_Id,
	default_spec := S(0),
) -> (S, Error) {
	if s, ok := spec.?; ok && s > max(S) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := spec_of(S, opts.target, base_id)
		if !ok {
			return {}, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := spec_of(S, ov.base.format, base_id); ok {
			return s, nil
		}
	}
	return default_spec, nil
}

// Converts a `lib/ops/write.Error` into `edit.Error`. Polymorphic over `err` and `Refused` so
// `lib/ops/edit` stays decoupled from sibling `lib/ops/write`.
@(require_results)
convert_write_error :: proc "contextless" (err: $E, $Refused: typeid, refused_msg: string, fallback_msg := "") -> Error {
	#partial switch e in err {
	case runtime.Allocator_Error:
		return e
	case Refused:
		return refuse(.Unspellable_Value, refused_msg, e.node)
	case tape.Bad_Option:
		return e
	}
	return refuse(.Unspellable_Value, fallback_msg if len(fallback_msg) > 0 else refused_msg)
}

// Computes the fragment parse budget from `ctx`, rejecting fragments whose base depth exceeds the limit.
@(require_results)
fragment_budget :: proc "contextless" (ctx: Fragment_Context, at: u64, extra_depth: u32 = 0) -> (b: tape.Budget, err: tape.Error) {
	eff_depth := ctx.budget.depth if ctx.budget.depth > 0 else u32(tape.DEFAULT_DEPTH)
	if ctx.base_depth > eff_depth {
		return {}, tape.Exceeded{kind = .Depth, at = at}
	}
	b = ctx.budget
	rem := u64(max(u32(1), eff_depth - ctx.base_depth)) + u64(extra_depth)
	b.depth = u32(min(rem, u64(max(u32))))
	return b, nil
}

// Splices a committed result into a `tape.Document` for any format whose `build` matches
// `(src, spec, tape.Options, allocator)`. Destroys `res` on error. Uses the default depth-budgeted
// `walk_fragment` (optionally wrapped with `wrap_prefix` / `strip_nodes`) unless `custom_walker` is set.
@(require_results)
splice_commit :: proc(
	base: ^tape.Document,
	res: ^Commit_Result,
	target: ^tape.Format,
	opts: Options,
	spec: $S,
	build_fn: proc(src: []u8, spec: S, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error),
	allocator: runtime.Allocator,
	full_opts := tape.Options{},
	frag_format: tape.Format_Options = nil,
	wrap_prefix := "",
	strip_nodes := 0,
	custom_walker: Fragment_Walker = nil,
	custom_walker_data: rawptr = nil,
) -> (doc: tape.Document, err: Error) {
	Ctx :: struct {
		spec:        S,
		build_fn:    proc(src: []u8, spec: S, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error),
		full_opts:   tape.Options,
		frag_format: tape.Format_Options,
		wrap_prefix: string,
		strip_nodes: int,
	}
	walk_cb :: proc(data: rawptr, src: []u8, range: Byte_Range, ctx: Fragment_Context, alloc: runtime.Allocator) -> (ft: Fragment_Tape, err: tape.Error) {
		c := (^Ctx)(data)
		extra := u32(1) if len(c.wrap_prefix) > 0 else u32(0)
		b := fragment_budget(ctx, range.lo, extra) or_return
		sub := src[range.lo:range.hi]
		in_buf := sub
		wrapped: []u8
		if len(c.wrap_prefix) > 0 {
			if len(c.wrap_prefix) > max(int) - len(sub) {
				return {}, .Out_Of_Memory
			}
			wrapped = alloc_exact_uninit(u8, len(c.wrap_prefix) + len(sub), alloc) or_return
			copy(wrapped[:len(c.wrap_prefix)], c.wrap_prefix)
			copy(wrapped[len(c.wrap_prefix):], sub)
			in_buf = wrapped
		}
		defer if wrapped != nil {
			delete(wrapped, alloc)
		}
		d := c.build_fn(in_buf, c.spec, {budget = b, format = c.frag_format}, alloc) or_return
		ft = shift_fragment_tape(&d, range.lo, c.strip_nodes, u64(len(c.wrap_prefix)), alloc) or_return
		return ft, nil
	}
	full_cb :: proc(data: rawptr, src: []u8, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
		c := (^Ctx)(data)
		return c.build_fn(src, c.spec, c.full_opts, alloc)
	}
	ctx := Ctx{
		spec        = spec,
		build_fn    = build_fn,
		full_opts   = full_opts,
		frag_format = frag_format,
		wrap_prefix = wrap_prefix,
		strip_nodes = strip_nodes,
	}
	eff_opts := opts
	eff_opts.target = target
	w := custom_walker if custom_walker != nil else Fragment_Walker(walk_cb)
	wdata := custom_walker_data if custom_walker != nil else rawptr(&ctx)
	d, serr := splice_document(base, res, eff_opts, w, wdata, full_cb, &ctx, allocator)
	if serr != nil {
		destroy_commit_result(res)
		return {}, serr
	}
	return d, nil
}

// Generic `Text_Composer.struct_emit` callback for composer contexts with `allocator`, `splices`, `eol`, and `dropped` fields.
make_struct_emit :: #force_inline proc "contextless" (
	$Cx: typeid,
	$walk: proc(cx: ^Cx, root: Handle) -> Error,
) -> proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Error {
	return proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Error {
		_ = doc
		cx := (^Cx)(user)
		cx.allocator, cx.splices, cx.eol = scratch, splices, eol
		if ov.root != NO_HANDLE {
			walk(cx, ov.root) or_return
		}
		dropped^ = cx.dropped
		return nil
	}
}

@(private = "file")
Saved_Node_Facts :: struct {
	h:         Handle,
	old_facts: [dynamic]Fact_Override,
}

Base_Ref_Attr_Sync :: struct {
	arena:          ^runtime.Arena,
	backing:        runtime.Allocator,
	saved:          [dynamic]Saved_Node_Facts,
	old_structural: bool,
	old_present:    tape.Facts,
	synced:         bool,
}

@(private = "file")
attr_name_eq :: proc "contextless" (a, b: string, case_fold: bool) -> bool {
	if !case_fold { return a == b }
	if len(a) != len(b) { return false }
	ab, bb := transmute([]u8)a, transmute([]u8)b
	for i in 0 ..< len(ab) {
		ca, cb := ab[i], bb[i]
		if ca >= 'A' && ca <= 'Z' { ca |= 0x20 }
		if cb >= 'A' && cb <= 'Z' { cb |= 0x20 }
		if ca != cb { return false }
	}
	return true
}

// Temporarily mirrors attribute differences from `n.val.base_ref` onto `n.facts` for cross-element
// `Base_Ref` replacements so surgical markup commits carry attributes with moved elements (e.g. `.v |= reverse`).
@(require_results)
sync_base_ref_attrs :: proc(st: ^Base_Ref_Attr_Sync, ov: ^Overlay, case_fold: bool, allocator: runtime.Allocator) -> (err: Error) {
	st^ = {}
	if ov == nil || ov.base == nil || !ov.dirty { return nil }
	doc := ov.base
	if .Attribute not_in doc.present { return nil }
	st.old_structural = ov.has_structural
	st.old_present = ov.present
	st.backing = allocator
	defer if err != nil { restore_base_ref_attrs(ov, st) }

	Attr_Pair :: struct { k, v: string }
	collect :: proc(doc: ^tape.Document, node: tape.Node_Index, buf: ^[dynamic]u8, sc: runtime.Allocator) -> (out: [dynamic]Attr_Pair, err: runtime.Allocator_Error) {
		out = make([dynamic]Attr_Pair, 0, 4, sc) or_return
		for bf in tape.facts_of(doc, node) {
			if bf.kind != .Attribute { continue }
			kt, vt := tape.attribute(doc, bf)
			ks, kst := tape.decode_text_into(doc, kt, buf)
			if kst == .Out_Of_Memory { return out, .Out_Of_Memory }
			if kst != .Ok { continue }
			k_copy := strings.clone(ks, sc) or_return
			vs, vst := tape.decode_text_into(doc, vt, buf)
			if vst == .Out_Of_Memory { return out, .Out_Of_Memory }
			if vst != .Ok { continue }
			v_copy := strings.clone(vs, sc) or_return
			append(&out, Attr_Pair{k_copy, v_copy}) or_return
		}
		return out, nil
	}
	find_attr :: proc "contextless" (attrs: []Attr_Pair, name: string, case_fold: bool) -> (string, bool) {
		for a in attrs {
			if attr_name_eq(a.k, name, case_fold) { return a.v, true }
		}
		return "", false
	}
	has_override :: proc "contextless" (facts: []Fact_Override, name: string, case_fold: bool) -> bool {
		for f in facts {
			if f.kind == .Attribute && attr_name_eq(f.attr, name, case_fold) { return true }
		}
		return false
	}

	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in dynamic_iter_next(&it) {
		if !n.has_edits { continue }
		rv := n.val.base_ref if (n.state == .Replaced && n.val.kind == .Base_Ref) else (n.base_ref if n.state == .Container_Delta else tape.NO_NODE)
		bv := n.base
		if bv == tape.NO_NODE || bv == tape.ROOT || rv == tape.NO_NODE || rv == tape.ROOT || bv == rv { continue }
		if uint(bv) >= uint(len(doc.nodes)) || uint(rv) >= uint(len(doc.nodes)) { continue }
		if tape.is_text_key(doc.nodes[bv - 1]) || tape.is_text_key(doc.nodes[rv - 1]) { continue }

		if st.arena == nil {
			ar := new(runtime.Arena, allocator) or_return
			if ierr := runtime.arena_init(ar, 2048, allocator); ierr != nil {
				free(ar, allocator)
				return ierr
			}
			st.arena = ar
			st.saved = make([dynamic]Saved_Node_Facts, 0, 4, runtime.arena_allocator(ar)) or_return
		}
		sc := runtime.arena_allocator(st.arena)
		buf := make([dynamic]u8, 0, 64, sc) or_return
		base_attrs := collect(doc, bv, &buf, sc) or_return
		ref_attrs := collect(doc, rv, &buf, sc) or_return
		if len(base_attrs) == 0 && len(ref_attrs) == 0 { continue }

		nf := make([dynamic]Fact_Override, len(n.facts), len(n.facts) + len(base_attrs) + len(ref_attrs), sc) or_return
		copy(nf[:], n.facts[:])
		for ba in base_attrs {
			if has_override(n.facts[:], ba.k, case_fold) { continue }
			if _, in_ref := find_attr(ref_attrs[:], ba.k, case_fold); !in_ref {
				append(&nf, Fact_Override{kind = .Attribute, attr = ba.k, deleted = true}) or_return
			}
		}
		for ra in ref_attrs {
			if has_override(n.facts[:], ra.k, case_fold) { continue }
			if bv_val, in_base := find_attr(base_attrs[:], ra.k, case_fold); !in_base || bv_val != ra.v {
				vals := make([]string, 1, sc) or_return
				vals[0] = ra.v
				append(&nf, Fact_Override{kind = .Attribute, attr = ra.k, values = vals}) or_return
			}
		}
		if len(nf) > len(n.facts) {
			append(&st.saved, Saved_Node_Facts{h = n.handle, old_facts = n.facts}) or_return
			n.facts = nf
			ov.has_structural = true
			ov.present += {.Attribute}
			st.synced = true
		}
	}
	return nil
}

restore_base_ref_attrs :: proc(ov: ^Overlay, st: ^Base_Ref_Attr_Sync) {
	if st.synced {
		for sf in st.saved {
			if n, ok := get_node(ov, sf.h); ok {
				n.facts = sf.old_facts
			}
		}
		ov.has_structural = st.old_structural
		ov.present = st.old_present
		st.synced = false
	}
	if st.arena != nil {
		runtime.arena_destroy(st.arena)
		free(st.arena, st.backing)
		st.arena = nil
	}
}

// Rules parameterizing `emit_line_comment_splices` for `#`/`;`/`/* ... */` line-comment formats
// (dotenv, INI, HCL).
Line_Comment_Spec :: struct {
	prefix:             string, // default line-comment prefix (e.g. "#")
	alt_marker:         u8,     // optional alternate single-byte marker preserved from existing comments (e.g. ';' for INI)
	indent_head:        bool,   // copy anchor line indentation onto emitted `.Comment` lines
	check_inline_tail:  bool,   // check for trailing same-line content before emitting a line inline comment
	allow_block_inline: bool,   // when `check_inline_tail` detects trailing same-line content, emit `/* ... */` if text has no `*/`
}

// Reports whether every fact override in `facts` is a comment override (optionally allowing `.Comment_Inline`).
@(require_results)
facts_only_comments :: proc "contextless" (facts: []Fact_Override, allow_inline: bool) -> bool {
	for f in facts {
		if f.kind == .Comment || f.kind == .Comment_Foot { continue }
		if f.kind == .Comment_Inline && allow_inline { continue }
		return false
	}
	return true
}

// Emits minimal byte splices for `.Comment`, `.Comment_Inline`, and `.Comment_Foot` fact overrides
// on line-comment formats (dotenv, INI, HCL), preserving any leading UTF-8 BOM.
// Splice text buffers are allocated in `scratch` (expected to be `run_text_commit`'s scratch arena).
@(require_results)
emit_line_comment_splices :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	facts: []Fact_Override,
	head_anchor: u64,
	inline_anchor: u64,
	is_root: bool,
	eol: string,
	spec: Line_Comment_Spec,
	splices: ^[dynamic]Splice,
	scratch: runtime.Allocator,
) -> Error {
	src := doc.src
	root_start := u64(spell.bom_length(src))
	default_prefix := spec.prefix if len(spec.prefix) > 0 else "#"

	for f in facts {
		if f.kind != .Comment && f.kind != .Comment_Inline && f.kind != .Comment_Foot {
			continue
		}
		if f.kind == .Comment_Inline && is_root {
			continue
		}
		existing := collect_base_facts(doc, node, f.kind, scratch) or_return
		defer delete(existing)
		is_inline := f.kind == .Comment_Inline
		if f.deleted || len(f.values) == 0 {
			for bf in existing {
				lo, hi := comment_delete_span(src, bf.lo, bf.lo + u64(bf.n), is_inline)
				if !is_inline && root_start > 0 && lo == bf.lo && skip_hws(src, root_start, bf.lo) == bf.lo {
					q := bf.lo + u64(bf.n)
					for q < u64(len(src)) && (src[q] == ' ' || src[q] == '\t' || src[q] == '\r') {
						q += 1
					}
					if q < u64(len(src)) && src[q] == '\n' {
						lo, hi = root_start, q + 1
					}
				}
				append(splices, Splice{lo = lo, hi = hi, seq = len(splices), base_node = node, flags = {.Full_Rewalk}}) or_return
			}
			continue
		}
		validate_comment_lines(f.values, is_inline, node, inline_anchor if is_inline else head_anchor) or_return

		prefix := default_prefix
		alt_buf: [1]u8
		if spec.alt_marker != 0 && len(existing) > 0 && existing[0].lo < u64(len(src)) {
			b := src[existing[0].lo]
			if b == spec.alt_marker {
				alt_buf[0] = b
				prefix = string(alt_buf[:])
			}
		}

		buf := make([dynamic]u8, 0, 64, scratch) or_return
		lo, hi: u64
		flags := Splice_Flags{.Full_Rewalk}
		#partial switch f.kind {
		case .Comment:
			indent: []u8
			if !is_root && spec.indent_head {
				ls := max(line_start(src, head_anchor), root_start)
				indent = src[ls:skip_hws(src, ls, u64(len(src)))]
			}
			append_comment_lines(&buf, f.values, f.padded, prefix, indent, eol) or_return
			if len(existing) > 0 {
				last := existing[len(existing) - 1]
				lo = max(line_start(src, existing[0].lo), root_start)
				hi = next_line(src, last.lo + u64(last.n))
			} else {
				lo = root_start if is_root else max(line_start(src, head_anchor), root_start)
				hi = lo
			}
		case .Comment_Inline:
			has_existing := len(existing) > 0
			if has_existing {
				last := existing[len(existing) - 1]
				lo = existing[0].lo
				hi = last.lo + u64(last.n)
			} else {
				lo = inline_anchor
				hi = inline_anchor
			}
			use_block := false
			if spec.check_inline_tail && has_same_line_tail(src, hi) {
				if !spec.allow_block_inline {
					return refuse(.Fact_No_Place, "cannot place line comment before trailing same-line tokens", node, hi)
				}
				if strings.contains(f.values[0], "*/") {
					return refuse(.Fact_No_Place, "inline block comment cannot contain '*/'", node, hi)
				}
				use_block = true
			}
			if !has_existing { append(&buf, ' ') or_return }
			if use_block {
				append(&buf, "/*") or_return
				if f.padded && len(f.values[0]) > 0 { append(&buf, ' ') or_return }
				append(&buf, f.values[0]) or_return
				if f.padded && len(f.values[0]) > 0 { append(&buf, ' ') or_return }
				append(&buf, "*/") or_return
			} else {
				append(&buf, prefix) or_return
				if f.padded && len(f.values[0]) > 0 { append(&buf, ' ') or_return }
				append(&buf, f.values[0]) or_return
			}
		case .Comment_Foot:
			if len(existing) > 0 {
				last := existing[len(existing) - 1]
				lo = max(line_start(src, existing[0].lo), root_start)
				hi = next_line(src, last.lo + u64(last.n))
			} else {
				eof := u64(len(src))
				if eof > root_start && src[eof - 1] != '\n' && src[eof - 1] != '\r' {
					append(&buf, eol) or_return
				}
				lo, hi = eof, eof
				flags += {.End_Insert}
			}
			append_comment_lines(&buf, f.values, f.padded, prefix, nil, eol) or_return
		}
		append(splices, Splice{lo = lo, hi = hi, text = buf[:], seq = len(splices), base_node = node, flags = flags}) or_return
	}
	return nil
}

// Validates that `raw` parses as a single scalar value under `build_fn` when prefixed with `wrap_prefix`
// (e.g. `"K="` for dotenv, `"v = "` for INI), with no trailing bytes or comment facts.
@(require_results)
validate_wrapped_raw_scalar :: proc(
	raw: string,
	wrap_prefix: string,
	spec: $S,
	budget: tape.Budget,
	build_fn: proc(src: []u8, spec: S, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error),
	refuse_msg: string,
	base_node: tape.Node_Index,
	scratch: runtime.Allocator,
) -> Error {
	wrapped, aerr := make([]u8, len(wrap_prefix) + len(raw), scratch)
	if aerr != nil {
		return aerr
	}
	defer delete(wrapped, scratch)
	copy(wrapped[:len(wrap_prefix)], wrap_prefix)
	copy(wrapped[len(wrap_prefix):], raw)
	doc, berr := build_fn(wrapped, spec, {budget = budget}, scratch)
	if berr != nil {
		return convert_tape_error(berr)
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) != 3 || doc.nodes[0].kind != .Object || len(doc.facts) > 0 {
		return refuse(.Unspellable_Value, refuse_msg, base_node)
	}
	_, hi, ok := node_byte_span(&doc, 2)
	if !ok || hi != u64(len(wrapped)) {
		return refuse(.Unspellable_Value, refuse_msg, base_node)
	}
	return nil
}

// Spells a replaced boolean or numeric `Edit_Value` (`.True`, `.False`, `.Int`, `.Uint`, `.Float`, and optionally
// `.Number_Text`) into `out`. Returns `spelled = false` for other value kinds so the caller spells them.
@(require_results)
append_replaced_primitive :: proc(
	v: Edit_Value,
	out: ^[dynamic]u8,
	ref_base: tape.Node_Index,
	nonfinite_msg: string,
	normalize_neg_zero := false,
	allow_number_text := false,
	bad_num_msg := "",
) -> (spelled: bool, err: Error) {
	nbuf: [72]u8 = ---
	#partial switch v.kind {
	case .True:
		append(out, "true") or_return
		return true, nil
	case .False:
		append(out, "false") or_return
		return true, nil
	case .Int:
		ln := spell.put_i64(&nbuf[0], v.i)
		append(out, ..nbuf[:ln]) or_return
		return true, nil
	case .Uint:
		ln := spell.put_u64(&nbuf[0], v.u)
		append(out, ..nbuf[:ln]) or_return
		return true, nil
	case .Float:
		fn, fok := spell.put_f64(&nbuf[0], v.f)
		if !fok {
			return false, refuse(.Unspellable_Value, nonfinite_msg, ref_base)
		}
		ftxt := string(nbuf[:fn])
		append(out, "0" if (normalize_neg_zero && ftxt == "-0") else ftxt) or_return
		return true, nil
	case .Number_Text:
		if allow_number_text {
			if !tape.is_json_number(transmute([]u8)v.text) {
				return false, refuse(.Unspellable_Value, bad_num_msg, ref_base)
			}
			append(out, "0" if (normalize_neg_zero && v.text == "-0") else v.text) or_return
			return true, nil
		}
	}
	return false, nil
}

// Reports whether `doc` has non-monotonic node byte offsets (e.g. merged reopened sections or interleaved blocks),
// where incremental `.Subtree_Only` splicing would shift the wrong node ranges.
@(require_results)
doc_has_nonmonotonic_lo :: proc "contextless" (
	doc: ^tape.Document,
	skip_container_style: u16 = 0,
	skip_obj_keys := false,
	check_obj_facts := false,
) -> bool #no_bounds_check {
	max_lo := u64(0)
	for i := 1; i < len(doc.nodes); i += 1 {
		nd := doc.nodes[i]
		if skip_container_style != 0 && nd.kind >= .Array && (nd.spelling & tape.CONTAINER_STYLE) == skip_container_style {
			continue
		}
		if skip_obj_keys && nd.role == .Key && i + 1 < len(doc.nodes) && doc.nodes[i + 1].kind == .Object {
			continue
		}
		if nd.lo < max_lo {
			return true
		}
		max_lo = nd.lo
		if check_obj_facts && nd.kind == .Object && len(doc.facts) > 0 {
			for f in tape.facts_of(doc, tape.Node_Index(i)) {
				if f.lo > max_lo {
					max_lo = f.lo
				}
			}
		}
	}
	return false
}
