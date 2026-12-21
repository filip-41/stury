package edit

import "base:runtime"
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

// Checks whether a structural object-root text editor must fall back to full reflow or refuse.
@(require_results)
struct_root_needs_reflow :: proc(
	ov: ^Overlay,
	doc: ^tape.Document,
	target: ^tape.Format,
	reflow: bool,
	check_dropped := true,
) -> (same_format, need_reflow: bool) {
	same_format = doc.format == target
	root_node, has_root := get_node(ov, ov.root)
	need_reflow = reflow || !same_format || !has_root || root_node.state == .Replaced ||
		(len(root_node.facts) > 0 && !facts_only_comments(root_node.facts[:], false)) ||
		len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object ||
		.Held in doc.flags || (check_dropped && .Dropped in doc.flags)
	return
}

// Refuses with `.Layout_Reflow_Needed` when `!reflow && same_format`, or rewrites the full document via `spell_fn`.
@(require_results)
reflow_or_refuse :: proc(
	reflow: bool,
	ov: ^Overlay,
	doc: ^tape.Document,
	same_format: bool,
	msg: string,
	splices: ^[dynamic]Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
	user: rawptr,
	spell_fn: proc(user: rawptr, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (tape.Facts, Error),
) -> Error {
	if !reflow && same_format {
		return refuse(.Layout_Reflow_Needed, msg)
	}
	clear(splices)
	buf := make([dynamic]u8, scratch)
	dropped^ = spell_fn(user, ov, &buf, scratch) or_return
	push_splice(splices, 0, u64(len(doc.src)), buf[:], tape.ROOT, full_rewalk = true, rewritten = true) or_return
	return nil
}

// Strips a `"v = "` (or optional `"v="`/`"v ="`) wrapper prefix and trailing `'\n'` from an encoded scalar value.
@(require_results)
strip_wrapped_kv :: proc "contextless" (encoded: []u8, allow_no_space := false) -> (val: []u8, ok: bool) {
	val = encoded
	if len(val) >= 4 && string(val[:4]) == "v = " {
		val = val[4:]
	} else if allow_no_space && len(val) >= 3 && string(val[:3]) == "v =" {
		val = val[3:]
	} else {
		return nil, false
	}
	if len(val) > 0 && val[len(val) - 1] == '\n' {
		val = val[:len(val) - 1]
	}
	return val, true
}

// Converts a `lib/ops/write.Error` into `edit.Error`. Polymorphic over `err` and `Refused` so
// `lib/ops/edit` stays decoupled from sibling `lib/ops/write`.
@(require_results)
convert_write_error :: proc "contextless" (err: $E, $Refused: typeid, refused_msg: string, fallback_msg := "") -> Error {
	#partial switch e in err {
	case runtime.Allocator_Error:
		return e
	case Refused:
		return refuse(.Unspellable_Value, refused_msg)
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
			wrapped = tape.alloc_slice(u8, len(c.wrap_prefix) + len(sub), alloc, zero = false) or_return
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
				lo, hi := comment_delete_span(src, bf.lo, bf.lo + u64(bf.n), is_inline, root_start)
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
		ex_lo, ex_hi: u64
		if len(existing) > 0 && !is_inline {
			last := existing[len(existing) - 1]
			ex_lo = max(line_start(src, existing[0].lo), root_start)
			ex_hi = next_line(src, last.lo + u64(last.n))
		}
		#partial switch f.kind {
		case .Comment:
			head_ls := max(line_start(src, head_anchor), root_start)
			indent: []u8
			if !is_root && spec.indent_head {
				indent = src[head_ls:skip_hws(src, head_ls, u64(len(src)))]
			}
			append_comment_lines(&buf, f.values, f.padded, prefix, indent, eol) or_return
			if len(existing) > 0 {
				lo, hi = ex_lo, ex_hi
			} else {
				lo = root_start if is_root else head_ls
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
			tail_p := skip_hws(src, hi, u64(len(src)))
			if spec.check_inline_tail && tail_p < u64(len(src)) && src[tail_p] != '\n' && src[tail_p] != '\r' {
				if !spec.allow_block_inline {
					return refuse(.Fact_No_Place, "cannot place line comment before trailing same-line tokens", hi)
				}
				if strings.contains(f.values[0], "*/") {
					return refuse(.Fact_No_Place, "inline block comment cannot contain '*/'", hi)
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
				lo, hi = ex_lo, ex_hi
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

// Validates that `raw` parses as a single value under `build_fn` when prefixed with `wrap_prefix`
// (e.g. `"K="` for dotenv, `"v = "` for INI/TOML), with no trailing bytes or stray comment facts.
// When `allow_containers` is true, permits a single container value and internal comments while still
// rejecting trailing comments or `.Comment_Foot`.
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
	allow_containers := false,
) -> Error {
	if len(wrap_prefix) > max(int) - len(raw) {
		return .Out_Of_Memory
	}
	wrapped, aerr := make([]u8, len(wrap_prefix) + len(raw), scratch)
	if aerr != nil {
		return aerr
	}
	defer delete(wrapped, scratch)
	copy(wrapped[:len(wrap_prefix)], wrap_prefix)
	copy(wrapped[len(wrap_prefix):], raw)
	doc, berr := build_fn(wrapped, spec, {budget = budget}, scratch)
	if berr != nil {
		err := berr
		pref := u64(len(wrap_prefix))
		#partial switch &e in err {
		case tape.Fault:    e.at = e.at - pref if e.at >= pref else 0
		case tape.Exceeded: e.at = e.at - pref if e.at >= pref else 0
		}
		return convert_tape_error(err)
	}
	defer tape.destroy_document(&doc)
	if !allow_containers {
		if len(doc.nodes) != 3 || doc.nodes[0].kind != .Object || len(doc.facts) > 0 {
			return refuse(.Unspellable_Value, refuse_msg)
		}
	} else {
		if len(doc.nodes) < 3 || doc.nodes[0].kind != .Object || tape.node_after(&doc, 2) != tape.Node_Index(len(doc.nodes)) {
			return refuse(.Unspellable_Value, refuse_msg)
		}
	}
	_, hi, ok := node_byte_span(&doc, 2)
	if !ok || hi != u64(len(wrapped)) {
		return refuse(.Unspellable_Value, refuse_msg)
	}
	if allow_containers {
		for f in doc.facts {
			if f.lo >= hi || f.kind == .Comment_Foot {
				return refuse(.Unspellable_Value, refuse_msg)
			}
		}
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
			return false, refuse(.Unspellable_Value, nonfinite_msg)
		}
		ftxt := string(nbuf[:fn])
		append(out, ftxt) or_return
		return true, nil
	case .Number_Text:
		if allow_number_text {
			if !tape.is_json_number(transmute([]u8)v.text) {
				return false, refuse(.Unspellable_Value, bad_num_msg)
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
