package yaml

import "base:runtime"
import "core:bytes"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Byte-preserving YAML dialect-aware indent composer over `edit.Overlay`.

Overlay :: edit.Overlay

edit_init :: edit.init
edit_destroy :: edit.destroy

commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	yaml_opts, fmt_ok := extract_yaml_opts(opts.format)
	if !fmt_ok { return {}, tape.Bad_Option{"format"} }
	resolved := effective_spec_yaml(edit.resolve_spec(ov, spec, opts, ID) or_return, yaml_opts)
	return commit_resolved(ov, resolved, yaml_opts, opts, allocator)
}

@(private = "file")
commit_resolved :: proc(
	ov: ^Overlay,
	resolved: Spec,
	yaml_opts: tape.Yaml_Options,
	opts: edit.Options,
	allocator: runtime.Allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	cx := Cx{
		ov        = ov,
		doc       = ov.base if ov != nil else nil,
		src       = ov.base.src if ov != nil && ov.base != nil else nil,
		spec      = resolved,
		opts      = opts,
		yaml_opts = yaml_opts,
		budget    = edit_budget(ov, opts.budget),
		step      = -1,
		seq_off   = -1,
	}
	tc := edit.Text_Composer{
		target             = as(resolved),
		extra_clean        = true,
		req_root           = .End,
		scratch_block_size = 64 * 1024,
		validate           = yaml_edit_validate,
		validate_data      = &cx,
		struct_emit        = yaml_struct_emit,
		on_splice_error    = yaml_on_splice_error,
		frag_check         = yaml_frag_check,
		collect_unshared   = yaml_collect_unshared,
		user               = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
yaml_collect_unshared :: proc(user: rawptr) -> []edit.Unshare_Event {
	cx := (^Cx)(user)
	return cx.unshare_events[:]
}

@(private = "file")
yaml_struct_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> edit.Error {
	_ = doc
	cx := (^Cx)(user)
	cx.a, cx.splices, cx.eol = scratch, splices, eol
	cx.seen = make(map[u64]struct{}, 16, scratch) or_return
	cx.items = make(map[u32][]Item, 8, scratch) or_return
	cx.reflowed.allocator = scratch
	cx.unshared.allocator = scratch
	cx.unshare_events.allocator = scratch

	collect_merge_info(cx) or_return
	build_geometry(cx) or_return
	mark_frozen(cx) or_return

	if ov.root != edit.NO_HANDLE { compose_walk(cx, ov.root) or_return }
	for bn, h in ov.by_base {
		if uint(bn) >= uint(len(cx.doc.nodes)) || cx.doc.nodes[bn].role != .Key || cx.dead[bn] { continue }
		skip := false
		for anc := cx.parent[bn]; anc != u32(tape.NO_NODE); anc = cx.parent[anc] {
			if cx.dead[anc] || (anc in cx.reflowed) { skip = true; break }
		}
		if !skip {
			if n, ok := edit.get_node(ov, h); ok && n.has_edits {
				if n.state == .Replaced {
					apply_key_replace(cx, u32(bn), n) or_return
				} else if len(n.facts) > 0 {
					return edit.refuse(.Fact_No_Place, "YAML mapping key does not support fact or style edits directly", cx.lo[bn])
				}
			}
		}
	}
	if cx.edited_anchor_in_place {
		for &sp in cx.splices^ {
			sp.flags += {.Full_Rewalk}
			sp.flags -= {.Subtree_Only}
		}
	}
	dropped^ = cx.dropped
	return nil
}

@(private = "file")
yaml_on_splice_error :: proc(user: rawptr, serr: edit.Error, allocator: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
	cx := (^Cx)(user)
	if !cx.opts.reflow { return {}, serr }
	return reflow_fallback(cx, allocator)
}

@(private = "file")
yaml_val_opts :: #force_inline proc "contextless" (cx: ^Cx) -> Options {
	return Options{budget = cx.budget, format = cx.yaml_opts}
}

@(private = "file")
yaml_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, edit.Error) {
	cx := (^Cx)(user)
	val_opts := yaml_val_opts(cx)
	for rec in recs {
		frag := out[rec.dst_lo:rec.dst_hi]
		if bytes.index_any(frag, transmute([]u8)string("\n\r#*&!%")) >= 0 ||
			(len(frag) >= 3 && (string(frag[:3]) == "---" || string(frag[:3]) == "...")) {
			return true, nil
		}
		if cx.yaml_opts.dialect == .Core && val_opts.budget.steps == 0 && val_opts.budget.nodes == 0 && val_opts.budget.memory == 0 && is_valid_simple_core_scalar(frag) {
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
	opts := edit.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	yaml_opts, fmt_ok := extract_yaml_opts(opts.format)
	if !fmt_ok { return {}, {}, tape.Bad_Option{"format"} }
	resolved := effective_spec_yaml(edit.resolve_spec(ov, spec, opts, ID) or_return, yaml_opts)
	res = commit_resolved(ov, resolved, yaml_opts, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = edit_budget(ov, opts.budget), format = yaml_opts}, yaml_opts) or_return
	return doc, res, nil
}

@(private)
edit_budget :: proc "contextless" (ov: ^Overlay, b_in: tape.Budget) -> tape.Budget {
	b := b_in
	if b.depth == 0 {
		if ov != nil && ov.base != nil {
			b.depth = max(u32(tape.DEFAULT_DEPTH), u32(min(u64(len(ov.base.nodes)) + 64, u64(max(u32)))))
		} else {
			b.depth = u32(tape.DEFAULT_DEPTH)
		}
	}
	return b
}

@(private = "file")
yaml_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Cx)(data)
	return validate(src, cx.spec, yaml_val_opts(cx), allocator)
}

@(private)
Node_Flag :: enum u8 { Bracket, Flow, Alias, After_Props, Merged_Member, Live_Anchor }

@(private)
Node_Flags :: bit_set[Node_Flag; u8]

@(private)
Frozen_Kind :: enum u8 { None, Aliased, Anchored, Merged }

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
	owner_node:  u32,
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
	opts:         edit.Options,
	yaml_opts:    tape.Yaml_Options,
	budget:       tape.Budget,
	eol:          string,
	parent:       []u32,
	lo, hi:       []u64,
	flags:        []Node_Flags,
	frozen:       []Frozen_Kind,
	dead:         []bool,
	gone:         []bool,
	anchor_of:    []u32,
	merge_of:     []i32,
	merge_maps:   []Merge_Map,
	merge_aliases: []Merge_Alias,
	writes_alias:           bool,
	has_alias:              bool,
	edited_anchor_in_place: bool,
	step:                   int,
	seq_off:      int,
	learnt:       bool,
	splices:      ^[dynamic]edit.Splice,
	seen:         map[u64]struct{},
	items:        map[u32][]Item,
	reflowed:       map[u32]struct{},
	unshared:       map[u32]struct{},
	unshare_events: [dynamic]edit.Unshare_Event,
	dropped:        tape.Facts,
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
claim_seen :: proc(cx: ^Cx, node: u32, tag: u64, msg: string) -> edit.Error {
	k := u64(node) << 8 | tag
	if _, existed := cx.seen[k]; existed { return edit.refuse(.Bad_Handle, msg) }
	if _, merr := map_insert(&cx.seen, k, struct{}{}); merr != nil { return merr }
	return nil
}

@(private)
mark_dead_subtree :: proc "contextless" (cx: ^Cx, root: u32) #no_bounds_check {
	if uint(root) >= uint(len(cx.dead)) { return }
	for i in root ..< u32(tape.node_after(cx.doc, tape.Node_Index(root))) { cx.dead[i] = true }
}

@(private)
is_container :: #force_inline proc "contextless" (k: tape.Kind) -> bool { return k == .Array || k == .Object }

@(private)
is_block :: #force_inline proc "contextless" (cx: ^Cx, i: u32) -> bool {
	return is_container(cx.doc.nodes[i].kind) && cx.flags[i] & {.Bracket, .Alias} == {}
}

@(private)
mark_splices_rewritten :: proc "contextless" (cx: ^Cx, from: int, clear_subtree := false) {
	for i in from ..< len(cx.splices) {
		cx.splices[i].flags += {.Rewritten}
		if clear_subtree { cx.splices[i].flags -= {.Subtree_Only} }
	}
}

@(private)
edited_node :: #force_inline proc(cx: ^Cx, bn: u32) -> (^edit.Edit_Node, edit.Handle, bool) {
	h, has := cx.ov.by_base[tape.Node_Index(bn)]
	if !has { return nil, edit.NO_HANDLE, false }
	cn, ok := edit.get_node(cx.ov, h)
	if !ok || !cn.has_edits { return nil, edit.NO_HANDLE, false }
	return cn, h, true
}

@(private = "file")
reflow_fallback :: proc(cx: ^Cx, allocator: runtime.Allocator) -> (res: edit.Commit_Result, err: edit.Error) {
	if cx.ov.root == edit.NO_HANDLE { return {}, edit.refuse(.Layout_Reflow_Needed, "cannot reflow empty overlay") }
	clear(&cx.unshare_events)
	tmp_doc := edit.materialize_subtree(cx.ov, cx.ov.root, tape.ROOT, {flags = {.Dedup_Keys, .Include_Root_Comments}}, cx.a) or_return
	defer tape.destroy_document(&tmp_doc)
	step_ind := u8(cx.opts.indent) if cx.opts.indent > 0 else 2
	encoded, dropped, werr := write(&tmp_doc, cx.spec, {indent = step_ind, format = cx.yaml_opts}, allocator)
	if werr != nil { return {}, convert_write_error(werr) }
	if verr := validate(encoded, cx.spec, yaml_val_opts(cx), cx.a); verr != nil {
		delete(encoded, allocator)
		return {}, edit.convert_tape_error(verr)
	}
	rew, rerr := make([]edit.Byte_Range, 1, allocator)
	if rerr != nil { delete(encoded, allocator); return {}, rerr }
	rew[0] = {0, u64(len(encoded))}
	recs, rec_err := make([]edit.Splice_Record, 1, allocator)
	if rec_err != nil { delete(rew, allocator); delete(encoded, allocator); return {}, rec_err }
	recs[0] = {base_node = tape.ROOT, src_lo = 0, src_hi = u64(len(cx.src)), dst_lo = 0, dst_hi = u64(len(encoded)), full_rewalk = true}
	return edit.Commit_Result{bytes = encoded, dropped = dropped, rewritten = rew, splices = recs, allocator = allocator}, nil
}

@(private = "file")
validate_yaml_prop :: proc "contextless" (fo: edit.Fact_Override) -> (body: string, err: edit.Error) {
	if len(fo.values) != 1 || len(fo.values[0]) == 0 {
		return "", edit.refuse(.Fact_No_Place, "YAML tag/anchor/alias must be a single non-empty token")
	}
	body = fo.values[0]
	if valid, _ := kernel.utf8_valid(transmute([]u8)body); !valid {
		return "", edit.refuse(.Fact_No_Place, "property must be valid UTF-8")
	}
	sigil: u8 = '!' if fo.kind == .Tag else ('&' if fo.kind == .Anchor else '*')
	if len(body) == 1 && body[0] == sigil {
		return "", edit.refuse(.Fact_No_Place, "YAML tag/anchor/alias cannot be a bare sigil")
	}
	if fo.kind != .Tag {
		name := body[1:] if body[0] == sigil else body
		if len(name) == 0 { return "", edit.refuse(.Fact_No_Place, "YAML anchor/alias name cannot be empty") }
		for c in transmute([]u8)name {
			if c <= ' ' || c == 0x7f || is_flow_indicator(c) {
				return "", edit.refuse(.Fact_No_Place, "YAML anchor/alias name contains invalid character")
			}
		}
	}
	return body, nil
}

@(private)
apply_facts :: proc(cx: ^Cx, v: u32, n: ^edit.Edit_Node, h: edit.Handle) -> edit.Error {
	kind := cx.doc.nodes[v].kind
	has_reflow_style := false
	reflow_to_flow := false
	has_alias_fact := false
	if n.state != .Replaced && is_container(kind) {
		for fo in n.facts {
			if fo.kind == .Alias && !fo.deleted && len(fo.values) > 0 { has_alias_fact = true }
			if fo.kind == .Style && !fo.deleted && (fo.style == .Flow || fo.style == .Block) {
				if !cx.opts.reflow {
					return edit.refuse(.Layout_Reflow_Needed, "changing container style requires reflow", cx.lo[v])
				}
				has_reflow_style = true
				reflow_to_flow = fo.style == .Flow
			}
		}
	}
	if has_alias_fact { has_reflow_style = false }
	defer_all_to_reflow := has_reflow_style && v == u32(tape.ROOT)
	has_base_anchor, has_base_tag := false, false
	if has_reflow_style && !defer_all_to_reflow {
		for bf in tape.facts_of(cx.doc, tape.Node_Index(v)) {
			if bf.kind == .Anchor { has_base_anchor = true }
			if bf.kind == .Tag { has_base_tag = true }
		}
	}

	for fo in n.facts {
		#partial switch fo.kind {
		case .Comment, .Comment_Inline, .Comment_Foot:
			if defer_all_to_reflow {
				if !fo.deleted {
					edit.validate_comment_lines(fo.values, fo.kind == .Comment_Inline, tape.Node_Index(v), cx.lo[v]) or_return
				}
				continue
			}
			apply_single_comment_fact(cx, v, fo) or_return
		case .Tag, .Anchor, .Alias:
			defer_prop := defer_all_to_reflow || (has_reflow_style && !fo.deleted && ((fo.kind == .Tag && !has_base_tag) || (fo.kind == .Anchor && !has_base_anchor)))
			if defer_prop {
				if !fo.deleted { _ = validate_yaml_prop(fo) or_return }
				continue
			}
			apply_single_prop_fact(cx, v, fo) or_return
		case .Tag_Number:
			if fo.deleted { continue }
			return edit.refuse(.Fact_No_Place, "YAML does not support numeric tag facts", cx.lo[v])
		case .Style:
			if n.state == .Replaced { continue }
			if fo.deleted || fo.style == .None {
				base_st := tape.style(cx.doc, tape.Node_Index(v))
				if base_st == .None || base_st == .Plain || is_container(kind) { continue }
				if kind == .String || kind == .Plain {
					tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(v), cx.a) or_return
					in_flow := .Flow in cx.flags[v]
					shape, valid := shape_of(tk_tmp.text, Place{block = !in_flow, flow = in_flow})
					if !valid { return edit.refuse(.Unspellable_Value, "YAML string must be valid UTF-8", cx.lo[v]) }
					step_ind := int(cx.opts.indent) if cx.opts.indent > 0 else 2
					if shape == .Literal || shape == .Folded {
						if b := spell_styled_scalar(tk_tmp.text, .Folded if shape == .Folded else .Literal, step_ind, cx.a, in_flow) or_return; b != nil {
							tb := trim_break(b)
							place(cx, v, tb, shape_text(cx, tb), false) or_return
						}
					} else {
						b, ok, serr := spell_scalar_bytes(tk_tmp.text, Place{flow = in_flow}, cx.a)
						if serr != nil { return serr }
						if !ok { return edit.refuse(.Unspellable_Value, "YAML string must be valid UTF-8", cx.lo[v]) }
						tb := trim_break(b)
						place(cx, v, tb, shape_text(cx, tb), false) or_return
					}
				} else if kind == .Number && (base_st == .Hex || base_st == .Octal || base_st == .Binary) {
					if num, nok := tape.node_number(cx.doc, tape.Node_Index(v)); nok && (num.kind == .Int || num.kind == .Uint) {
						nbuf: [32]u8 = ---
						kn := spell.put_i64(&nbuf[0], i64(num.bits)) if num.kind == .Int else spell.put_u64(&nbuf[0], num.bits)
						dec := make([]u8, kn, cx.a) or_return
						copy(dec, nbuf[:kn])
						place(cx, v, dec, {form = .Inline}, false) or_return
					}
				}
				continue
			}
			#partial switch fo.style {
			case .Flow, .Block:
				if !is_container(kind) {
					return edit.refuse(.Fact_No_Place, "a container style applies only to a mapping or sequence", cx.lo[v])
				}
			case .Single, .Double, .Plain, .Literal, .Folded:
				if kind != .String && kind != .Plain {
					return edit.refuse(.Fact_No_Place, "a quoting style applies only to a string", cx.lo[v])
				}
				in_flow := .Flow in cx.flags[v]
				if in_flow && (fo.style == .Literal || fo.style == .Folded) {
					return edit.refuse(.Fact_No_Place, "block scalar style cannot be used inside a flow collection", cx.lo[v])
				}
				tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(v), cx.a) or_return
				step_ind := int(cx.opts.indent) if cx.opts.indent > 0 else 2
				b := spell_styled_scalar(tk_tmp.text, fo.style, step_ind, cx.a, in_flow) or_return
				if b == nil {
					return edit.refuse(.Fact_No_Place, "string cannot be spelled in requested YAML style", cx.lo[v])
				}
				tb := trim_break(b)
				place(cx, v, tb, shape_text(cx, tb), false) or_return
			case .Hex, .Octal, .Binary:
				if kind != .Number {
					return edit.refuse(.Fact_No_Place, "a base style applies only to a non-negative integer", cx.lo[v])
				}
				prefix, _, rok := yaml_radix_spec(cx.yaml_opts.dialect, fo.style)
				if !rok {
					return edit.refuse(.Fact_No_Place, "radix style is not supported in this YAML dialect", cx.lo[v])
				}
				num, nok := tape.node_number(cx.doc, tape.Node_Index(v))
				if !nok || (num.kind != .Int && num.kind != .Uint) {
					return edit.refuse(.Fact_No_Place, "a base style applies only to a non-negative integer", cx.lo[v])
				}
				ev := edit.val_int(i64(num.bits)) if num.kind == .Int else edit.Edit_Value{kind = .Uint, u = num.bits}
				buf := make([dynamic]u8, 0, 24, cx.a) or_return
				hex_upper := false
				if fo.style == .Hex {
					_, hex_upper = edit.base_hex_case(cx.doc, tape.Node_Index(v))
				}
				wrote := edit.append_radix_int(&buf, ev, fo.style, prefix, hex_upper = hex_upper) or_return
				if !wrote {
					return edit.refuse(.Fact_No_Place, "a base style applies only to a non-negative integer", cx.lo[v])
				}
				place(cx, v, buf[:], {form = .Inline}, false) or_return
			case:
				return edit.refuse(.Fact_No_Place, "YAML does not support this style", cx.lo[v])
			}
		case:
			return edit.refuse(.Fact_No_Place, "YAML does not support this fact kind", cx.lo[v])
		}
	}
	if has_reflow_style {
		return emit_yaml_reflow(cx, h, v, reflow_to_flow)
	}
	return nil
}

@(private)
apply_single_comment_fact :: proc(cx: ^Cx, v: u32, fo: edit.Fact_Override) -> edit.Error {
	claim_seen(cx, v, u64(fo.kind), "conflicting comment edits") or_return

	if (.Flow in cx.flags[v]) && (fo.kind != .Comment_Inline || (cx.parent[v] != u32(tape.NO_NODE) && .Flow in cx.flags[cx.parent[v]])) {
		if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "comment inside a flow collection requires reflow", cx.lo[v]) }
		top := v
		for cx.parent[top] != u32(tape.NO_NODE) && (.Flow in cx.flags[cx.parent[top]]) { top = cx.parent[top] }
		if .Bracket in cx.flags[top] {
			th, found := cx.ov.by_base[tape.Node_Index(top)]
			if !found { th = edit.handle_for_base(cx.ov, tape.Node_Index(top)) or_return }
			return emit_yaml_reflow(cx, th, top)
		}
		return edit.refuse(.Layout_Reflow_Needed, "flow collection comment requires container reflow", cx.lo[v])
	}

	existing := edit.collect_base_facts(cx.doc, tape.Node_Index(v), fo.kind, cx.a) or_return
	lines: []string = nil if fo.deleted else fo.values
	edit.validate_comment_lines(lines, fo.kind == .Comment_Inline, tape.Node_Index(v), cx.lo[v]) or_return

	if len(lines) == 0 {
		for f in existing { cut_line_or_inline(cx, f.node, f.lo, f.lo + u64(f.n)) or_return }
		return nil
	}
	for f in existing[min(1, len(existing)):] { cut_line_or_inline(cx, f.node, f.lo, f.lo + u64(f.n)) or_return }

	src := cx.src
	b := make([dynamic]u8, 0, 64, cx.a) or_return
	#partial switch fo.kind {
	case .Comment_Inline:
		if len(existing) > 0 {
			edit.append_comment_lines(&b, lines[:1], fo.padded, "#", nil, cx.eol, ended = false, indent_first = false, pad_trim_space = true) or_return
			edit.push_splice(cx.splices, existing[0].lo, existing[0].lo + u64(existing[0].n), b[:], tape.Node_Index(v)) or_return; return nil
		}
		if is_block(cx, v) || (cx.doc.nodes[v].kind == .String && is_block_scalar_style(tape.text_style(cx.doc.nodes[v].spelling))) {
			return edit.refuse(.Fact_No_Place, "block node cannot hold inline comment directly", cx.lo[v])
		}
		if !rest_is_blank(src, cx.hi[v]) || bytes.index_byte(src[cx.hi[v]:content_end(src, cx.hi[v])], '#') >= 0 {
			return edit.refuse(.Fact_No_Place, "no line end available for inline comment", cx.hi[v])
		}
		append(&b, ' ') or_return
		edit.append_comment_lines(&b, lines[:1], fo.padded, "#", nil, cx.eol, ended = false, indent_first = false, pad_trim_space = true) or_return
		edit.push_splice(cx.splices, cx.hi[v], cx.hi[v], b[:], tape.Node_Index(v)) or_return; return nil
	case .Comment:
		if len(existing) > 0 {
			yaml_append_comments(cx, &b, lines, fo.padded, column_of(src, existing[0].lo), false, false) or_return
			edit.push_splice(cx.splices, existing[0].lo, existing[0].lo + u64(existing[0].n), b[:], tape.Node_Index(v)) or_return; return nil
		}
		start := member_start(cx, v) or_return
		if !yaml_first_on_line(src, start) { return edit.refuse(.Fact_No_Place, "node has no line of its own for head comment", start) }
		yaml_append_comments(cx, &b, lines, fo.padded, column_of(src, start), true, true) or_return
		ls := yaml_line_start(src, start)
		edit.push_splice(cx.splices, ls, ls, b[:], tape.Node_Index(v)) or_return; return nil
	case .Comment_Foot:
		if !is_block(cx, v) { return edit.refuse(.Fact_No_Place, "only block collections hold foot comments", cx.lo[v]) }
		if len(existing) > 0 {
			yaml_append_comments(cx, &b, lines, fo.padded, column_of(src, existing[0].lo), false, false) or_return
			edit.push_splice(cx.splices, existing[0].lo, existing[0].lo + u64(existing[0].n), b[:], tape.Node_Index(v)) or_return; return nil
		}
		col := column_of(src, cx.lo[v])
		q := cx.hi[v]
		if !(q > 0 && (src[q - 1] == '\n' || src[q - 1] == '\r')) { q = edit.next_line(src, q) }
		eof_no_nl := q == u64(len(src)) && (q == 0 || (src[q - 1] != '\n' && src[q - 1] != '\r'))
		if eof_no_nl { append(&b, cx.eol) or_return }
		yaml_append_comments(cx, &b, lines, fo.padded, col, !eof_no_nl, true) or_return
		edit.push_splice(cx.splices, q, q, b[:], tape.Node_Index(v), end_insert = true) or_return; return nil
	}
	return nil
}

@(private)
apply_single_prop_fact :: proc(cx: ^Cx, v: u32, fo: edit.Fact_Override) -> edit.Error {
	claim_seen(cx, v, u64(fo.kind), "conflicting property edits") or_return
	prefix := make([dynamic]u8, 0, 32, cx.a) or_return
	if !fo.deleted {
		body := validate_yaml_prop(fo) or_return
		sigil: u8 = '!' if fo.kind == .Tag else ('&' if fo.kind == .Anchor else '*')
		if body[0] != sigil { append(&prefix, sigil) or_return }
		append(&prefix, body) or_return
	}

	if .Alias in cx.flags[v] {
		if fo.kind != .Alias || fo.deleted { return edit.refuse(.Unspellable_Value, "cannot edit tag or anchor on an alias node", cx.lo[v]) }
		edit.push_splice(cx.splices, cx.lo[v], cx.hi[v], prefix[:], tape.Node_Index(v)) or_return; return nil
	}
	if fo.kind == .Alias {
		if !fo.deleted { mark_dead_subtree(cx, v); return place(cx, v, prefix[:], {form = .Inline}, false) }
		return nil
	}
	if fo.kind == .Anchor && fo.deleted && (v in cx.unshared) {
		return nil
	}
	for f in tape.facts_of(cx.doc, tape.Node_Index(v)) {
		if f.kind != fo.kind { continue }
		if !fo.deleted { edit.push_splice(cx.splices, f.lo, f.lo + u64(f.n), prefix[:], tape.Node_Index(v)) or_return; return nil }
		hi := f.lo + u64(f.n)
		for hi < u64(len(cx.src)) && (cx.src[hi] == ' ' || cx.src[hi] == '\t') { hi += 1 }
		if hi < u64(len(cx.src)) && cx.src[hi] != '\n' && cx.src[hi] != '\r' { edit.push_splice(cx.splices, f.lo, hi, nil, f.node) or_return; return nil }
		return cut_line_or_inline(cx, f.node, f.lo, hi)
	}
	if fo.deleted { return nil }

	src, lo, p := cx.src, cx.lo[v], cx.parent[v]
	b := make([dynamic]u8, 0, len(prefix) + 8, cx.a) or_return
	if at := props_lo(cx.doc, v, lo); at < lo {
		append(&b, ..prefix[:]) or_return; append(&b, ' ') or_return
		edit.push_splice(cx.splices, at, at, b[:], tape.Node_Index(v)) or_return; return nil
	}
	switch {
	case !is_block(cx, v):
		empty := cx.doc.nodes[v].kind <= .Plain && cx.doc.nodes[v].n == 0
		if empty && lo > 0 && (src[lo - 1] == ':' || src[lo - 1] == '-') { append(&b, ' ') or_return }
		append(&b, ..prefix[:]) or_return
		if !empty { append(&b, ' ') or_return }
		edit.push_splice(cx.splices, lo, lo, b[:], tape.Node_Index(v)) or_return; return nil
	case p != u32(tape.NO_NODE) && cx.doc.nodes[p].kind == .Object:
		append(&b, ' ') or_return; append(&b, ..prefix[:]) or_return
		colon := colon_after(src, cx.hi[v - 1])
		edit.push_splice(cx.splices, colon + 1, colon + 1, b[:], tape.Node_Index(v)) or_return; return nil
	case:
		append(&b, ..prefix[:]) or_return
		append_eol_indent(cx, &b, column_of(src, lo)) or_return
		edit.push_splice(cx.splices, lo, lo, b[:], tape.Node_Index(v)) or_return; return nil
	}
}

