package yaml

import "base:runtime"
import "core:bytes"
import "core:container/xar"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Byte-preserving YAML 1.2 / Yaml_Merge indent composer over `edit.Overlay`.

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
	yaml_opts := tape.Yaml_Options{},
) -> (res: Commit_Result, err: Edit_Error) {
	if yaml_opts.dialect > max(tape.Yaml_Dialect) { return {}, tape.Bad_Option{"format"} }
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	ctx := Yaml_Edit_Ctx{spec = resolved, budget = edit_budget(ov, opts.budget), yaml_opts = yaml_opts}
	fast, target, fast_res, gerr := edit.commit_guard(ov, as(resolved), opts, true, yaml_edit_validate, &ctx, allocator)
	if gerr != nil { return {}, gerr }
	if fast { return fast_res, nil }

	arena := runtime.Arena{backing_allocator = allocator, minimum_block_size = 64 * 1024}
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	if ov.unlinked_parents { edit.ensure_linked(ov) or_return }

	cx := Cx {
		ov        = ov,
		doc       = ov.base,
		src       = ov.base.src,
		a         = scratch,
		spec      = resolved,
		opts      = opts,
		yaml_opts = yaml_opts,
		eol       = edit.detect_eol(ov.base.src),
		step      = -1,
		seq_off   = -1,
	}
	cx.splices = make([dynamic]edit.Splice, 0, max(8, xar.len(ov.nodes.items)), scratch) or_return
	cx.seen = make(map[u64]struct{}, 16, scratch) or_return
	cx.items = make(map[u32][]Item, 8, scratch) or_return
	cx.reflowed = make(map[u32]struct{}, 4, scratch) or_return
	cx.unshared = make(map[u32]struct{}, 4, scratch) or_return

	collect_merge_info(&cx) or_return
	build_geometry(&cx) or_return
	mark_frozen(&cx) or_return

	if ov.root != edit.NO_HANDLE { compose_walk(&cx, ov.root) or_return }
	for bn, h in ov.by_base {
		if int(bn) >= len(cx.doc.nodes) || cx.doc.nodes[bn].role != .Key || cx.dead[bn] { continue }
		skip := false
		for anc := cx.parent[bn]; anc != NIL; anc = cx.parent[anc] {
			if cx.dead[anc] || (anc in cx.reflowed) { skip = true; break }
		}
		if !skip {
			if n, ok := edit.get_node(ov, h); ok && n.has_edits && n.state == .Replaced {
				apply_key_replace(&cx, u32(bn), n) or_return
			}
		}
	}

	out, recs, rew, serr := edit.apply_splices(cx.doc.src, cx.splices[:], allocator)
	if serr != nil {
		delete(recs, allocator); delete(rew, allocator); delete(out, allocator)
		if !opts.reflow { return {}, serr }
		return reflow_fallback(&cx, allocator)
	}

	val_opts := Options{budget = ctx.budget, format = yaml_opts}
	need_full := target != cx.doc.format || len(recs) == 0
	for rec in recs {
		if need_full { break }
		if !rec.subtree_only || rec.full_rewalk { need_full = true }
	}
	verr: tape.Error
	if !need_full {
		for rec in recs {
			frag := out[rec.dst_lo:rec.dst_hi]
			if bytes.index_any(frag, transmute([]u8)string("\n\r#*&!%")) >= 0 ||
				(len(frag) >= 3 && (string(frag[:3]) == "---" || string(frag[:3]) == "...")) {
				need_full = true
				break
			}
			if yaml_opts.dialect == .Core && val_opts.budget.steps == 0 && is_valid_simple_core_scalar(frag) {
				continue
			}
			if verr = validate(frag, resolved, val_opts, scratch); verr != nil { break }
		}
	}
	if verr == nil && need_full { verr = validate(out, resolved, val_opts, allocator) }
	if verr != nil {
		delete(out, allocator); delete(recs, allocator); delete(rew, allocator)
		return {}, edit.convert_tape_error(verr)
	}
	return Commit_Result{bytes = out, dropped = cx.dropped, rewritten = rew, splices = recs, allocator = allocator}, nil
}

commit_as :: proc(ov: ^Overlay, spec: Spec, opts := Edit_Options{}, allocator := context.allocator, yaml_opts := tape.Yaml_Options{}) -> (Commit_Result, Edit_Error) {
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	o := opts
	o.target = as(spec)
	return commit(ov, spec, o, allocator, yaml_opts)
}

commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
	yaml_opts := tape.Yaml_Options{},
) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	if yaml_opts.dialect > max(tape.Yaml_Dialect) { return {}, {}, tape.Bad_Option{"format"} }
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	res = commit(ov, resolved, opts, allocator, yaml_opts) or_return
	defer if err != nil { edit.destroy_commit_result(&res) }
	ctx := Yaml_Edit_Ctx{spec = resolved, budget = edit_budget(ov, opts.budget), yaml_opts = yaml_opts}
	eff_opts := opts
	eff_opts.target = as(resolved)
	doc = edit.splice_document(ov.base, &res, eff_opts, yaml_walk_fragment_cb, &ctx, yaml_full_build_cb, &ctx, allocator) or_return
	return doc, res, nil
}

commit_document_as :: proc(ov: ^Overlay, spec: Spec, opts := Edit_Options{}, allocator := context.allocator, yaml_opts := tape.Yaml_Options{}) -> (tape.Document, Commit_Result, Edit_Error) {
	if spec > max(Spec) { return {}, {}, tape.Bad_Option{"spec"} }
	o := opts
	o.target = as(spec)
	return commit_document(ov, spec, o, allocator, yaml_opts)
}

walk_fragment :: proc(
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	spec := Spec.Yaml_1_2,
	allocator := context.allocator,
	yaml_opts := tape.Yaml_Options{},
) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	eff_depth := ctx.budget.depth if ctx.budget.depth > 0 else u32(tape.DEFAULT_DEPTH)
	if ctx.base_depth > eff_depth {
		return {}, tape.Exceeded{kind = .Depth, at = range.lo}
	}
	b := ctx.budget
	b.depth = max(u32(1), eff_depth - ctx.base_depth)
	d := build(src[range.lo:range.hi], spec, {budget = b, format = yaml_opts}, allocator) or_return
	defer destroy(&d)
	ft_out, aerr := edit.shift_fragment_tape(&d, range.lo, 0, 0, allocator)
	if aerr != nil { return {}, aerr }
	return ft_out, nil
}

// ---------- Internal Types & Helpers ----------

@(private)
Yaml_Edit_Ctx :: struct {
	spec:      Spec,
	budget:    tape.Budget,
	yaml_opts: tape.Yaml_Options,
}

@(private)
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

@(private)
yaml_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> (Spec, bool) {
	if f != nil && f.id >= ID && f.id <= ID + tape.Format_Id(max(Spec)) {
		return Spec(f.id - ID), true
	}
	return .Yaml_1_2, false
}

@(private)
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> (Spec, Edit_Error) {
	if s, ok := spec.?; ok && s > max(Spec) {
		return .Yaml_1_2, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := yaml_spec_of(opts.target)
		if !ok {
			return .Yaml_1_2, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := yaml_spec_of(ov.base.format); ok {
			return s, nil
		}
	}
	return .Yaml_1_2, nil
}

@(private)
yaml_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
	yc := (^Yaml_Edit_Ctx)(data)
	return walk_fragment(src, range, ctx, yc.spec, allocator, yc.yaml_opts)
}

@(private)
yaml_full_build_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	yc := (^Yaml_Edit_Ctx)(data)
	return build(src, yc.spec, {budget = yc.budget, format = yc.yaml_opts}, allocator)
}

@(private)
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
	step:         int,
	seq_off:      int,
	learnt:       bool,
	splices:      [dynamic]edit.Splice,
	seen:         map[u64]struct{},
	items:        map[u32][]Item,
	reflowed:     map[u32]struct{},
	unshared:     map[u32]struct{},
	dropped:      tape.Facts,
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


@(private)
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
add_splice :: proc(cx: ^Cx, lo, hi: u64, text: []u8, base_node: tape.Node_Index, subtree_only: bool) -> Edit_Error {
	edit.push_splice(&cx.splices, lo, hi, text, base_node, subtree_only = subtree_only) or_return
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

	existing := make([dynamic]tape.Fact, 0, 2, cx.a) or_return
	for f in tape.facts_of(cx.doc, tape.Node_Index(v)) { if f.kind == fo.kind { append(&existing, f) or_return } }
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
		return add_splice(cx, q, q, b[:], tape.Node_Index(v), false)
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

