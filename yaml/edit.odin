package yaml

import "base:runtime"
import "core:bytes"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Byte-preserving YAML 1.2 / Yaml_Merge indent composer over `edit.Overlay`.

Overlay :: edit.Overlay
Handle :: edit.Handle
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
	yaml_opts := tape.Yaml_Options{},
) -> (res: Commit_Result, err: Edit_Error) {
	if yaml_opts.dialect > max(tape.Yaml_Dialect) { return {}, tape.Bad_Option{"format"} }
	resolved := effective_spec_dialect(edit.resolve_spec(ov, spec, opts, ID) or_return, yaml_opts.dialect)
	ctx := Yaml_Edit_Ctx{spec = resolved, budget = edit_budget(ov, opts.budget), yaml_opts = yaml_opts}
	cx := Cx{
		ov        = ov,
		doc       = ov.base if ov != nil else nil,
		src       = ov.base.src if ov != nil && ov.base != nil else nil,
		spec      = resolved,
		opts      = opts,
		yaml_opts = yaml_opts,
		val_ctx   = &ctx,
		step      = -1,
		seq_off   = -1,
	}
	tc := edit.Text_Composer{
		target             = as(resolved),
		extra_clean        = true,
		req_root           = .End,
		scratch_block_size = 64 * 1024,
		validate           = yaml_edit_validate,
		validate_data      = &ctx,
		struct_emit        = yaml_struct_emit,
		on_splice_error    = yaml_on_splice_error,
		frag_check         = yaml_frag_check,
		user               = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
yaml_struct_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Edit_Error {
	_ = doc
	cx := (^Cx)(user)
	cx.a, cx.splices, cx.eol = scratch, splices, eol
	cx.seen = make(map[u64]struct{}, 16, scratch) or_return
	cx.items = make(map[u32][]Item, 8, scratch) or_return
	cx.reflowed.allocator = scratch
	cx.unshared.allocator = scratch

	collect_merge_info(cx) or_return
	build_geometry(cx) or_return
	mark_frozen(cx) or_return

	if ov.root != edit.NO_HANDLE { compose_walk(cx, ov.root) or_return }
	for bn, h in ov.by_base {
		if int(bn) >= len(cx.doc.nodes) || cx.doc.nodes[bn].role != .Key || cx.dead[bn] { continue }
		skip := false
		for anc := cx.parent[bn]; anc != NIL; anc = cx.parent[anc] {
			if cx.dead[anc] || (anc in cx.reflowed) { skip = true; break }
		}
		if !skip {
			if n, ok := edit.get_node(ov, h); ok && n.has_edits && n.state == .Replaced {
				apply_key_replace(cx, u32(bn), n) or_return
			}
		}
	}
	dropped^ = cx.dropped
	return nil
}

@(private = "file")
yaml_on_splice_error :: proc(user: rawptr, serr: Edit_Error, allocator: runtime.Allocator) -> (Commit_Result, Edit_Error) {
	cx := (^Cx)(user)
	if !cx.opts.reflow { return {}, serr }
	return reflow_fallback(cx, allocator)
}

@(private = "file")
yaml_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, Edit_Error) {
	cx := (^Cx)(user)
	val_opts := Options{budget = cx.val_ctx.budget, format = cx.yaml_opts}
	for rec in recs {
		frag := out[rec.dst_lo:rec.dst_hi]
		if bytes.index_any(frag, transmute([]u8)string("\n\r#*&!%")) >= 0 ||
			(len(frag) >= 3 && (string(frag[:3]) == "---" || string(frag[:3]) == "...")) {
			return true, nil
		}
		if cx.yaml_opts.dialect == .Core && val_opts.budget.steps == 0 && is_valid_simple_core_scalar(frag) {
			continue
		}
		if verr := validate(frag, cx.spec, val_opts, scratch); verr != nil {
			return false, edit.convert_tape_error(verr)
		}
	}
	return false, nil
}

commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
	yaml_opts := tape.Yaml_Options{},
) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	if yaml_opts.dialect > max(tape.Yaml_Dialect) { return {}, {}, tape.Bad_Option{"format"} }
	resolved := effective_spec_dialect(edit.resolve_spec(ov, spec, opts, ID) or_return, yaml_opts.dialect)
	res = commit(ov, resolved, opts, allocator, yaml_opts) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = edit_budget(ov, opts.budget), format = yaml_opts}, yaml_opts) or_return
	return doc, res, nil
}

// ---------- Internal Types & Helpers ----------

@(private = "file")
Yaml_Edit_Ctx :: struct {
	spec:      Spec,
	budget:    tape.Budget,
	yaml_opts: tape.Yaml_Options,
}

@(private = "file")
edit_budget :: proc "contextless" (ov: ^Overlay, b_in: tape.Budget) -> tape.Budget {
	b := b_in
	if b.depth == 0 {
		if ov != nil && ov.base != nil {
			b.depth = max(u32(tape.DEFAULT_DEPTH), u32(len(ov.base.nodes) + 64))
		} else {
			b.depth = u32(tape.DEFAULT_DEPTH)
		}
	}
	return b
}

@(private = "file")
yaml_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	yc := (^Yaml_Edit_Ctx)(data)
	return validate(src, yc.spec, {budget = yc.budget, format = yc.yaml_opts}, allocator)
}

@(private)
Node_Flag :: enum u8 { Bracket, Flow, Alias, After_Props, Merged_Member }

@(private)
Node_Flags :: bit_set[Node_Flag; u8]

@(private)
Frozen_Kind :: enum u8 { None, Aliased, Anchored, Merged }

@(private)
NIL :: max(u32)

@(private)
Item :: struct { key, value: u32, start, end: u64 }

@(private)
Text_Form :: enum u8 { Inline, Lines, Block, Literal }

@(private)
Text_Shape :: struct { form: Text_Form, seq: bool, head: int }

@(private)
Merge_Map :: struct {
	raw_lo:        u64,
	true_lo:       u64,
	true_hi:       u64,
	explicit_keys: map[u64]struct{},
	source_keys:   map[string]struct{},
}

@(private)
Merge_Alias :: struct {
	owner_lo:    u64,
	alias_lo:    u64,
	alias_hi:    u64,
	anchor_lo:   u64,
	anchor_kind: tape.Kind,
	flow:        bool,
	parent_col:  int,
}

@(private)
Cx :: struct {
	ov:           ^Overlay,
	doc:          ^tape.Document,
	src:          []u8,
	a:            runtime.Allocator,
	spec:         Spec,
	opts:         Edit_Options,
	yaml_opts:    tape.Yaml_Options,
	val_ctx:      ^Yaml_Edit_Ctx,
	eol:          string,
	parent:       []u32,
	last:         []u32,
	lo, hi:       []u64,
	flags:        []Node_Flags,
	frozen:       []Frozen_Kind,
	dead:         []bool,
	gone:         []bool,
	anchor_of:    []u32,
	merge_of:     []i32,
	merge_maps:   []Merge_Map,
	merge_aliases: []Merge_Alias,
	writes_alias: bool,
	has_alias:    bool,
	step:         int,
	seq_off:      int,
	learnt:       bool,
	splices:      ^[dynamic]edit.Splice,
	seen:         map[u64]struct{},
	items:        map[u32][]Item,
	reflowed:     map[u32]struct{},
	unshared:     map[u32]struct{},
	dropped:      tape.Facts,
}

@(private)
frozen_of :: #force_inline proc "contextless" (cx: ^Cx, i: u32) -> Frozen_Kind #no_bounds_check {
	return cx.frozen[i] if len(cx.frozen) > 0 else .None
}

@(private)
merge_of_node :: #force_inline proc "contextless" (cx: ^Cx, i: u32) -> i32 #no_bounds_check {
	return cx.merge_of[i] if len(cx.merge_of) > 0 else -1
}

@(private)
claim_seen :: proc(cx: ^Cx, node: u32, tag: u64, msg: string) -> Edit_Error {
	k := u64(node) << 8 | tag
	if _, existed := cx.seen[k]; existed { return edit.refuse(.Bad_Handle, msg, tape.Node_Index(node)) }
	if _, merr := map_insert(&cx.seen, k, struct{}{}); merr != nil { return merr }
	return nil
}

@(private)
mark_dead_subtree :: proc "contextless" (cx: ^Cx, root: u32) #no_bounds_check {
	if int(root) >= len(cx.dead) { return }
	for i in root ..< root + subtree_len(cx.doc, tape.Node_Index(root)) { cx.dead[i] = true }
}

@(private)
is_container :: #force_inline proc "contextless" (k: tape.Kind) -> bool { return k == .Array || k == .Object }

@(private)
is_block :: #force_inline proc "contextless" (cx: ^Cx, i: u32) -> bool {
	return is_container(cx.doc.nodes[i].kind) && cx.flags[i] & {.Bracket, .Alias} == {}
}

@(private)
subtree_len :: #force_inline proc "contextless" (doc: ^tape.Document, idx: tape.Node_Index) -> u32 #no_bounds_check {
	n := doc.nodes[idx]
	return n.n if n.kind >= .Array else 1
}


@(private = "file")
reflow_fallback :: proc(cx: ^Cx, allocator: runtime.Allocator) -> (res: Commit_Result, err: Edit_Error) {
	if cx.ov.root == edit.NO_HANDLE { return {}, edit.refuse(.Layout_Reflow_Needed, "cannot reflow empty overlay") }
	tmp_doc := edit.materialize_subtree(cx.ov, cx.ov.root, tape.ROOT, {flags = {.Dedup_Keys, .Include_Root_Comments}}, cx.a) or_return
	defer tape.destroy_document(&tmp_doc)
	step_ind := u8(cx.opts.indent) if cx.opts.indent > 0 else 2
	encoded, dropped, werr := write(&tmp_doc, cx.spec, {indent = step_ind, format = cx.yaml_opts}, allocator)
	if werr != nil { return {}, convert_write_error(werr) }
	if verr := validate(encoded, cx.spec, {budget = edit_budget(cx.ov, cx.opts.budget), format = cx.yaml_opts}, allocator); verr != nil {
		delete(encoded, allocator)
		return {}, edit.convert_tape_error(verr)
	}
	rew, rerr := make([]edit.Byte_Range, 1, allocator)
	if rerr != nil { delete(encoded, allocator); return {}, rerr }
	rew[0] = {0, u64(len(encoded))}
	recs, rec_err := make([]edit.Splice_Record, 1, allocator)
	if rec_err != nil { delete(rew, allocator); delete(encoded, allocator); return {}, rec_err }
	recs[0] = {base_node = tape.ROOT, src_lo = 0, src_hi = u64(len(cx.src)), dst_lo = 0, dst_hi = u64(len(encoded)), full_rewalk = true}
	return Commit_Result{bytes = encoded, dropped = dropped, rewritten = rew, splices = recs, allocator = allocator}, nil
}


@(private)
add_splice :: proc(cx: ^Cx, lo, hi: u64, text: []u8, base_node: tape.Node_Index, subtree_only: bool, end_insert := false) -> Edit_Error {
	edit.push_splice(cx.splices, lo, hi, text, base_node, subtree_only = subtree_only, end_insert = end_insert) or_return
	return nil
}

// ---------- Facts (Comments, Tags, Anchors, Aliases, Styles) ----------

@(private)
apply_facts :: proc(cx: ^Cx, v: u32, n: ^edit.Edit_Node, h: Handle) -> Edit_Error {
	for fo in n.facts {
		#partial switch fo.kind {
		case .Comment, .Comment_Inline, .Comment_Foot:
			apply_single_comment_fact(cx, v, fo) or_return
		case .Tag, .Anchor, .Alias:
			apply_single_prop_fact(cx, v, fo) or_return
		case .Tag_Number:
			if fo.deleted { continue }
			return edit.refuse(.Fact_No_Place, "YAML does not support numeric tag facts", n.base, cx.lo[v])
		case .Style:
			if fo.deleted || fo.style == .None || n.state == .Replaced { continue }
			if (fo.style == .Flow || fo.style == .Block) && is_container(cx.doc.nodes[v].kind) {
				if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "changing container style requires reflow", n.base, cx.lo[v]) }
				return emit_yaml_reflow(cx, h, v, fo.style == .Flow)
			}
			if cx.doc.nodes[v].kind == .String || cx.doc.nodes[v].kind == .Plain {
				tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(v), cx.a) or_return
				step_ind := int(cx.opts.indent) if cx.opts.indent > 0 else 2
				if b := spell_styled_scalar(tk_tmp.text, fo.style, step_ind, cx.a) or_return; b != nil {
					tb := trim_break(b)
					place(cx, v, tb, shape_text(cx, tb), false) or_return
				}
			}
		case:
			return edit.refuse(.Fact_No_Place, "YAML does not support this fact kind", n.base, cx.lo[v])
		}
	}
	return nil
}

@(private)
apply_single_comment_fact :: proc(cx: ^Cx, v: u32, fo: edit.Fact_Override) -> Edit_Error {
	claim_seen(cx, v, u64(fo.kind), "conflicting comment edits") or_return

	if (.Flow in cx.flags[v]) && (fo.kind != .Comment_Inline || (cx.parent[v] != NIL && .Flow in cx.flags[cx.parent[v]])) {
		if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "comment inside a flow collection requires reflow", tape.Node_Index(v), cx.lo[v]) }
		top := v
		for cx.parent[top] != NIL && (.Flow in cx.flags[cx.parent[top]]) { top = cx.parent[top] }
		if cx.parent[top] != NIL && (.Bracket in cx.flags[top]) {
			th, found := cx.ov.by_base[tape.Node_Index(top)]
			if !found { th = edit.handle_for_base(cx.ov, tape.Node_Index(top)) or_return }
			return emit_yaml_reflow(cx, th, top)
		}
		return edit.refuse(.Layout_Reflow_Needed, "flow collection comment requires container reflow", tape.Node_Index(v), cx.lo[v])
	}

	existing := edit.collect_base_facts(cx.doc, tape.Node_Index(v), fo.kind, cx.a) or_return
	lines: []string = nil if fo.deleted else fo.values
	for l in lines {
		for c in transmute([]u8)l {
			if (c < 0x20 && c != '\t') || c == 0x7f { return edit.refuse(.Fact_No_Place, "comment contains control characters", tape.Node_Index(v)) }
		}
		if !utf8.valid_string(l) { return edit.refuse(.Fact_No_Place, "comment must be valid UTF-8", tape.Node_Index(v)) }
	}

	if len(lines) == 0 {
		for f in existing { cut_line_or_inline(cx, f.node, f.lo, f.lo + u64(f.n)) or_return }
		return nil
	}
	for f in existing[min(1, len(existing)):] { cut_line_or_inline(cx, f.node, f.lo, f.lo + u64(f.n)) or_return }

	src := cx.src
	b := make([dynamic]u8, 0, 64, cx.a) or_return
	#partial switch fo.kind {
	case .Comment_Inline:
		if len(lines) > 1 { return edit.refuse(.Fact_No_Place, "inline comment cannot span multiple lines", tape.Node_Index(v)) }
		if len(existing) > 0 {
			spell_comment(&b, lines[0], fo.padded) or_return
			return add_splice(cx, existing[0].lo, existing[0].lo + u64(existing[0].n), b[:], tape.Node_Index(v), false)
		}
		if is_block(cx, v) || (cx.doc.nodes[v].kind == .String && is_block_scalar_style(text_style_of(cx.doc.nodes[v].spelling))) {
			if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "block collection or scalar has no line end for inline comment", tape.Node_Index(v), cx.lo[v]) }
			return edit.refuse(.Fact_No_Place, "block node cannot hold inline comment directly", tape.Node_Index(v), cx.lo[v])
		}
		if !rest_is_blank(src, cx.hi[v]) || bytes.index_byte(src[cx.hi[v]:content_end(src, cx.hi[v])], '#') >= 0 {
			return edit.refuse(.Fact_No_Place, "no line end available for inline comment", tape.Node_Index(v), cx.hi[v])
		}
		append(&b, ' ') or_return
		spell_comment(&b, lines[0], fo.padded) or_return
		return add_splice(cx, cx.hi[v], cx.hi[v], b[:], tape.Node_Index(v), false)
	case .Comment:
		if len(existing) > 0 {
			put_comment_lines(cx, &b, lines, fo.padded, column_of(src, existing[0].lo), false) or_return
			return add_splice(cx, existing[0].lo, existing[0].lo + u64(existing[0].n), b[:], tape.Node_Index(v), false)
		}
		start := member_start(cx, v) or_return
		if !edit.first_on_line(src, start) { return edit.refuse(.Fact_No_Place, "node has no line of its own for head comment", tape.Node_Index(v), start) }
		col := column_of(src, start)
		put_spaces_to(&b, col) or_return
		put_comment_lines(cx, &b, lines, fo.padded, col, true) or_return
		ls := edit.line_start(src, start)
		return add_splice(cx, ls, ls, b[:], tape.Node_Index(v), false)
	case .Comment_Foot:
		if !is_block(cx, v) { return edit.refuse(.Fact_No_Place, "only block collections hold foot comments", tape.Node_Index(v), cx.lo[v]) }
		if len(existing) > 0 {
			put_comment_lines(cx, &b, lines, fo.padded, column_of(src, existing[0].lo), false) or_return
			return add_splice(cx, existing[0].lo, existing[0].lo + u64(existing[0].n), b[:], tape.Node_Index(v), false)
		}
		col := column_of(src, cx.lo[v])
		q := cx.hi[v]
		if !(q > 0 && src[q - 1] == '\n') { q = edit.next_line(src, q) }
		eof_no_nl := q == u64(len(src)) && (q == 0 || src[q - 1] != '\n')
		if eof_no_nl { append(&b, cx.eol) or_return }
		put_spaces_to(&b, col) or_return
		put_comment_lines(cx, &b, lines, fo.padded, col, !eof_no_nl) or_return
		return add_splice(cx, q, q, b[:], tape.Node_Index(v), false, end_insert = true)
	}
	return nil
}

@(private)
apply_single_prop_fact :: proc(cx: ^Cx, v: u32, fo: edit.Fact_Override) -> Edit_Error {
	claim_seen(cx, v, u64(fo.kind), "conflicting property edits") or_return
	prefix := make([dynamic]u8, 0, 32, cx.a) or_return
	if !fo.deleted {
		if len(fo.values) != 1 || len(fo.values[0]) == 0 { return edit.refuse(.Fact_No_Place, "YAML tag/anchor/alias must be a single non-empty token", tape.Node_Index(v)) }
		body := fo.values[0]
		if !utf8.valid_string(body) { return edit.refuse(.Fact_No_Place, "property must be valid UTF-8", tape.Node_Index(v)) }
		sigil: u8 = '!' if fo.kind == .Tag else ('&' if fo.kind == .Anchor else '*')
		if body[0] != sigil { append(&prefix, sigil) or_return }
		append(&prefix, body) or_return
	}

	if .Alias in cx.flags[v] {
		if fo.kind != .Alias || fo.deleted { return edit.refuse(.Unspellable_Value, "cannot edit tag or anchor on an alias node", tape.Node_Index(v), cx.lo[v]) }
		return add_splice(cx, cx.lo[v], cx.hi[v], prefix[:], tape.Node_Index(v), false)
	}
	if fo.kind == .Alias {
		if !fo.deleted { mark_dead_subtree(cx, v); return place(cx, v, prefix[:], {form = .Inline}, false) }
		return nil
	}
	for f in tape.facts_of(cx.doc, tape.Node_Index(v)) {
		if f.kind != fo.kind { continue }
		if !fo.deleted { return add_splice(cx, f.lo, f.lo + u64(f.n), prefix[:], tape.Node_Index(v), false) }
		hi := f.lo + u64(f.n)
		for hi < u64(len(cx.src)) && (cx.src[hi] == ' ' || cx.src[hi] == '\t') { hi += 1 }
		if hi < u64(len(cx.src)) && cx.src[hi] != '\n' && cx.src[hi] != '\r' { return add_splice(cx, f.lo, hi, nil, f.node, false) }
		return cut_line_or_inline(cx, f.node, f.lo, hi)
	}
	if fo.deleted { return nil }

	src, lo, p := cx.src, cx.lo[v], cx.parent[v]
	b := make([dynamic]u8, 0, len(prefix) + 8, cx.a) or_return
	if at := props_lo(cx.doc, v, lo); at < lo {
		append(&b, ..prefix[:]) or_return; append(&b, ' ') or_return
		return add_splice(cx, at, at, b[:], tape.Node_Index(v), false)
	}
	switch {
	case !is_block(cx, v):
		empty := cx.doc.nodes[v].kind <= .Plain && cx.doc.nodes[v].n == 0
		if empty && lo > 0 && (src[lo - 1] == ':' || src[lo - 1] == '-') { append(&b, ' ') or_return }
		append(&b, ..prefix[:]) or_return
		if !empty { append(&b, ' ') or_return }
		return add_splice(cx, lo, lo, b[:], tape.Node_Index(v), false)
	case p != NIL && cx.doc.nodes[p].kind == .Object:
		append(&b, ' ') or_return; append(&b, ..prefix[:]) or_return
		colon := colon_after(src, cx.hi[v - 1])
		return add_splice(cx, colon + 1, colon + 1, b[:], tape.Node_Index(v), false)
	case:
		append(&b, ..prefix[:]) or_return
		append_eol_indent(cx, &b, column_of(src, lo)) or_return
		return add_splice(cx, lo, lo, b[:], tape.Node_Index(v), false)
	}
}

