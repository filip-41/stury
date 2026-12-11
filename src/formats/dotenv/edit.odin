package dotenv

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving dotenv editing over `edit.Overlay` and `edit.splice_commit`.
// Preserves `export ` prefixes, comments, blank lines, quoting style, and every untouched byte
// on in-place edits, key renames, deletions, and insertions.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Dotenv) or_return
	return commit_flat(ov, resolved, opts, allocator)
}

@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Dotenv) or_return
	res = commit_flat(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "K=", strip_nodes = 2) or_return
	return doc, res, nil
}

@(private = "file")
Edit_Cx :: struct {
	spec: Spec,
	opts: Edit_Options,
}

@(private = "file", require_results)
full_rewalk_commit :: proc(
	doc: ^tape.Document,
	ov: ^Overlay,
	cx: ^Edit_Cx,
	scratch, allocator: runtime.Allocator,
) -> (res: Commit_Result, err: Edit_Error) {
	buf := make([dynamic]u8, scratch)
	defer delete(buf)
	dropped := dotenv_spell_doc(cx, ov, &buf, scratch) or_return
	if cx.opts.budget != {} {
		if verr := validate(buf[:], cx.spec, {budget = cx.opts.budget}, scratch); verr != nil {
			return {}, edit.convert_tape_error(verr)
		}
	}
	splices := [1]edit.Splice{{
		lo        = 0,
		hi        = u64(len(doc.src)),
		text      = buf[:],
		base_node = tape.ROOT,
		flags     = {.Full_Rewalk, .Rewritten},
	}}
	out, recs, rewr := edit.apply_splices(doc.src, splices[:], allocator) or_return
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, dropped = dropped, allocator = allocator}, nil
}

@(private = "file")
line_start :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := min(p, u64(len(src)))
	for i > 0 && src[i - 1] != '\n' && src[i - 1] != '\r' {
		i -= 1
	}
	return i
}

@(private = "file")
next_line :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := min(p, u64(len(src)))
	n := u64(len(src))
	for i < n && src[i] != '\n' && src[i] != '\r' {
		i += 1
	}
	if i < n {
		if src[i] == '\r' && i + 1 < n && src[i + 1] == '\n' {
			return i + 2
		}
		return i + 1
	}
	return n
}

@(private = "file")
facts_only_comments :: proc "contextless" (facts: []edit.Fact_Override, allow_inline: bool) -> bool {
	for f in facts {
		if f.kind == .Comment || f.kind == .Comment_Foot { continue }
		if f.kind == .Comment_Inline && allow_inline { continue }
		return false
	}
	return true
}

@(private = "file")
emit_dotenv_comment_splices :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	facts: []edit.Fact_Override,
	head_anchor: u64,
	inline_anchor: u64,
	is_root: bool,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	owned_bufs: ^[dynamic][dynamic]u8,
	scratch: runtime.Allocator,
) -> edit.Error {
	src := doc.src
	for f in facts {
		if f.kind != .Comment && f.kind != .Comment_Inline && f.kind != .Comment_Foot {
			continue
		}
		if f.kind == .Comment_Inline && is_root {
			continue
		}
		existing := edit.collect_base_facts(doc, node, f.kind, scratch) or_return
		defer delete(existing)
		is_inline := f.kind == .Comment_Inline
		if f.deleted || len(f.values) == 0 {
			for bf in existing {
				lo, hi := edit.comment_delete_span(src, bf.lo, bf.lo + u64(bf.n), is_inline)
				append(splices, edit.Splice{lo = lo, hi = hi, seq = len(splices), base_node = node, flags = {.Full_Rewalk}}) or_return
			}
			continue
		}
		if is_inline && len(f.values) > 1 {
			return edit.refuse(.Fact_No_Place, "inline comment cannot span multiple lines", node, inline_anchor)
		}
		for line in f.values {
			for c in transmute([]u8)line {
				if (c < 0x20 && c != '\t') || c == 0x7f {
					return edit.refuse(.Fact_No_Place, "comment contains disallowed control byte", node, head_anchor)
				}
			}
		}
		buf := make([dynamic]u8, 0, 64, scratch) or_return
		pushed := false
		defer if !pushed { delete(buf) }
		lo, hi: u64
		flags := edit.Splice_Flags{.Full_Rewalk}
		#partial switch f.kind {
		case .Comment:
			for line in f.values {
				append(&buf, "# " if (f.padded && len(line) > 0) else "#") or_return
				append(&buf, line) or_return
				append(&buf, eol) or_return
			}
			if len(existing) > 0 {
				last := existing[len(existing) - 1]
				lo = line_start(src, existing[0].lo)
				hi = next_line(src, last.lo + u64(last.n))
			} else {
				lo = 0 if is_root else line_start(src, head_anchor)
				hi = lo
			}
		case .Comment_Inline:
			has_existing := len(existing) > 0
			if !has_existing { append(&buf, ' ') or_return }
			append(&buf, "# " if (f.padded && len(f.values[0]) > 0) else "#") or_return
			append(&buf, f.values[0]) or_return
			if has_existing {
				last := existing[len(existing) - 1]
				lo = existing[0].lo
				hi = last.lo + u64(last.n)
			} else {
				lo = inline_anchor
				hi = inline_anchor
			}
		case .Comment_Foot:
			if len(existing) > 0 {
				last := existing[len(existing) - 1]
				lo = line_start(src, existing[0].lo)
				hi = next_line(src, last.lo + u64(last.n))
				for line in f.values {
					append(&buf, "# " if (f.padded && len(line) > 0) else "#") or_return
					append(&buf, line) or_return
					append(&buf, eol) or_return
				}
			} else {
				eof := u64(len(src))
				if eof > 0 && src[eof - 1] != '\n' { append(&buf, eol) or_return }
				for line in f.values {
					append(&buf, "# " if (f.padded && len(line) > 0) else "#") or_return
					append(&buf, line) or_return
					append(&buf, eol) or_return
				}
				lo, hi = eof, eof
				flags += {.End_Insert}
			}
		}
		append(splices, edit.Splice{lo = lo, hi = hi, text = buf[:], seq = len(splices), base_node = node, flags = flags}) or_return
		append(owned_bufs, buf) or_return
		pushed = true
	}
	return nil
}

@(private = "file", require_results)
commit_flat :: proc(ov: ^Overlay, spec: Spec, opts: Edit_Options, allocator: runtime.Allocator) -> (res: Commit_Result, err: Edit_Error) {
	cx := Edit_Cx{spec = spec, opts = opts}
	target_fmt := as(spec)
	done, _, guard_res := edit.commit_guard(ov, target_fmt, opts, !opts.reflow, dotenv_edit_validate, &cx, allocator) or_return
	if done {
		return guard_res, nil
	}
	doc := ov.base
	scratch := context.allocator if context.allocator.procedure != nil else allocator

	root_node, has_root := edit.get_node(ov, ov.root)
	if opts.reflow || doc.format != target_fmt || .Held in doc.flags || .Dropped in doc.flags ||
	   !has_root || root_node.state == .Replaced || (len(root_node.facts) > 0 && !facts_only_comments(root_node.facts[:], false)) ||
	   len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return full_rewalk_commit(doc, ov, &cx, scratch, allocator)
	}

	reader := tape.Reader{doc = doc}
	c_check, _, cc_err := tape.children(reader, tape.ROOT, scratch)
	if cc_err != nil {
		return {}, cc_err
	}
	has_dups := !c_check.once
	tape.destroy_children(&c_check)
	if has_dups {
		return full_rewalk_commit(doc, ov, &cx, scratch, allocator)
	}

	members, owned_keys := edit.effective_members(ov, ov.root, scratch) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)

	n_base, _, lerr := tape.length(reader, tape.ROOT, scratch)
	if lerr != nil {
		return {}, lerr
	}
	survived := make([]bool, n_base, scratch)
	defer delete(survived, scratch)

	splices := make([dynamic]edit.Splice, scratch)
	owned_bufs := make([dynamic][dynamic]u8, scratch)
	defer {
		for b in owned_bufs {
			delete(b)
		}
		delete(owned_bufs)
		delete(splices)
	}

	eol := edit.detect_eol(doc.src)
	if len(root_node.facts) > 0 {
		emit_dotenv_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, &splices, &owned_bufs, scratch) or_return
	}
	insert_buf := make([dynamic]u8, scratch)
	defer delete(insert_buf)

	prev_base_idx := -1
	saw_insert := false
	for m in members {
		if m.is_inserted {
			if ins_node, iok := edit.get_node(ov, m.handle); iok && len(ins_node.facts) > 0 {
				return full_rewalk_commit(doc, ov, &cx, scratch, allocator)
			}
			saw_insert = true
			dotenv_spell_key(m.key, &insert_buf) or_return
			append(&insert_buf, '=') or_return
			dotenv_spell_value(&cx, ov, m.handle, &insert_buf, scratch) or_return
			append(&insert_buf, eol) or_return
			continue
		}
		if saw_insert || m.base_idx < prev_base_idx {
			return full_rewalk_commit(doc, ov, &cx, scratch, allocator)
		}
		prev_base_idx = m.base_idx
		if m.base_idx >= 0 && m.base_idx < len(survived) {
			survived[m.base_idx] = true
		}

		if m.renamed {
			kbuf := make([dynamic]u8, scratch)
			pushed := false
			defer if !pushed { delete(kbuf) }
			dotenv_spell_key(m.key, &kbuf) or_return
			kt := doc.nodes[m.base_key]
			k_lo, k_hi := dotenv_value_span(doc.src, kt)
			append(&splices, edit.Splice{lo = k_lo, hi = k_hi, text = kbuf[:], seq = len(splices), base_node = m.base_key}) or_return
			append(&owned_bufs, kbuf) or_return
			pushed = true
		}

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok {
				if len(child.facts) > 0 {
					if !facts_only_comments(child.facts[:], true) {
						return full_rewalk_commit(doc, ov, &cx, scratch, allocator)
					}
					kt := doc.nodes[m.base_key]
					vt := doc.nodes[m.base_val]
					_, val_hi := dotenv_value_span(doc.src, vt)
					emit_dotenv_comment_splices(doc, m.base_val, child.facts[:], kt.lo, val_hi, false, eol, &splices, &owned_bufs, scratch) or_return
				}
				if child.state == .Replaced || (child.has_edits && len(child.facts) == 0) {
					vbuf := make([dynamic]u8, scratch)
					pushed := false
					defer if !pushed { delete(vbuf) }
					dotenv_spell_value(&cx, ov, m.handle, &vbuf, scratch) or_return
					vt := doc.nodes[m.base_val]
					val_lo, val_hi := dotenv_value_span(doc.src, vt)
					flags := edit.Splice_Flags{.Subtree_Only} if child.val.kind != .Raw else edit.Splice_Flags{}
					// If an unquoted or empty replacement directly abuts `#`, quote or separate so `#` stays an inline comment.
					if val_hi < u64(len(doc.src)) && doc.src[val_hi] == '#' {
						is_quoted := len(vbuf) >= 2 && (vbuf[0] == '"' || vbuf[0] == '\'' || vbuf[0] == '`') && vbuf[len(vbuf) - 1] == vbuf[0]
						if !is_quoted {
							if len(vbuf) == 0 {
								append(&vbuf, `""`) or_return
							} else {
								append(&vbuf, ' ') or_return
							}
							flags = {}
						}
					}
					append(&splices, edit.Splice{lo = val_lo, hi = val_hi, text = vbuf[:], seq = len(splices), base_node = m.base_val, flags = flags}) or_return
					append(&owned_bufs, vbuf) or_return
					pushed = true
				}
			}
		}
	}

	// Emit line deletions for any base member removed from the overlay.
	if n_base > 0 {
		c, _, cerr := tape.children(reader, tape.ROOT, scratch)
		if cerr != nil {
			return {}, cerr
		}
		defer tape.destroy_children(&c)
		idx := 0
		for {
			kn, vn, p := tape.next_child(reader, &c)
			if p != .Found {
				break
			}
			if idx < len(survived) && !survived[idx] {
				kt := doc.nodes[kn]
				vt := doc.nodes[vn]
				_, val_hi := dotenv_value_span(doc.src, vt)
				l_lo := line_start(doc.src, kt.lo)
				l_hi := next_line(doc.src, val_hi)
				append(&splices, edit.Splice{lo = l_lo, hi = l_hi, seq = len(splices), base_node = vn}) or_return
			}
			idx += 1
		}
	}

	if len(insert_buf) > 0 {
		eof := u64(len(doc.src))
		full_ins := make([dynamic]u8, scratch)
		pushed := false
		defer if !pushed { delete(full_ins) }
		last_deleted_eof := false
		for sp in splices {
			if sp.hi == eof && len(sp.text) == 0 {
				last_deleted_eof = true
				break
			}
		}
		if !last_deleted_eof && eof > 0 && doc.src[eof - 1] != '\n' && doc.src[eof - 1] != '\r' {
			append(&full_ins, eol) or_return
		}
		append(&full_ins, ..insert_buf[:]) or_return
		append(&splices, edit.Splice{lo = eof, hi = eof, text = full_ins[:], seq = len(splices), flags = {.End_Insert}}) or_return
		append(&owned_bufs, full_ins) or_return
		pushed = true
	}

	if len(splices) == 0 {
		cloned := config.clone_exact_bytes(doc.src, allocator) or_return
		return Commit_Result{bytes = cloned, allocator = allocator}, nil
	}

	out, recs, rewr := edit.apply_splices(doc.src, splices[:], allocator) or_return
	if verr := validate(out, spec, {budget = opts.budget}, scratch); verr != nil {
		delete(out, allocator)
		delete(recs, allocator)
		delete(rewr, allocator)
		return {}, edit.convert_tape_error(verr)
	}
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, allocator = allocator}, nil
}

@(private = "file")
dotenv_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Edit_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
dotenv_value_span :: proc "contextless" (src: []u8, tok: tape.Token) -> (lo, hi: u64) {
	head, tail := bounds(src, tok)
	return tok.lo - u64(head), tok.lo + u64(tok.n) + u64(tail)
}

@(private = "file")
dotenv_spell_key :: proc(key: string, out: ^[dynamic]u8) -> edit.Error {
	if !is_valid_key(key) {
		return edit.refuse(.Bad_Name, "invalid dotenv variable name")
	}
	append(out, key) or_return
	return nil
}

@(private = "file")
dotenv_spell_doc :: proc(cx: ^Edit_Cx, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {flags = {.Include_Root_Comments}}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	encoded, wdrop, werr := write(&tmp_doc, cx.spec, {}, scratch)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in dotenv", "dotenv write failed")
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return wdrop, nil
}

@(private = "file")
dotenv_spell_value :: proc(cx: ^Edit_Cx, ov: ^Overlay, h: Handle, out: ^[dynamic]u8, scratch: runtime.Allocator) -> edit.Error {
	n, ok := edit.get_node(ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid handle in dotenv_spell_value")
	}
	ref_base := n.base
	if n.state == .Replaced && n.val.kind == .Raw {
		validate_raw_value(n.val.text, cx.spec, cx.opts.budget, scratch, ref_base) or_return
		append(out, n.val.text) or_return
		return nil
	}

	kind := edit.node_kind(ov, h)
	if kind == .Array || kind == .Object {
		return edit.refuse(.Unspellable_Value, "dotenv supports flat scalar key-value pairs only", ref_base)
	}

	eff_style := edit.inherited_style(ov, n)
	if n.state == .Replaced {
		nbuf: [72]u8 = ---
		#partial switch n.val.kind {
		case .Null:
			return nil
		case .True:
			append(out, "true") or_return
			return nil
		case .False:
			append(out, "false") or_return
			return nil
		case .Int:
			ln := spell.put_i64(&nbuf[0], n.val.i)
			append(out, ..nbuf[:ln]) or_return
			return nil
		case .Uint:
			ln := spell.put_u64(&nbuf[0], n.val.u)
			append(out, ..nbuf[:ln]) or_return
			return nil
		case .Float:
			fn, fok := spell.put_f64(&nbuf[0], n.val.f)
			if !fok {
				return edit.refuse(.Unspellable_Value, "non-finite number cannot be represented in dotenv", ref_base)
			}
			append(out, ..nbuf[:fn]) or_return
			return nil
		case .String:
			valid, _ := kernel.utf8_valid(transmute([]u8)n.val.text)
			if !valid {
				return edit.refuse(.Unspellable_Value, "dotenv string must be valid UTF-8", ref_base)
			}
			return append_styled_value(out, n.val.text, eff_style)
		}
	}

	tmp_doc := edit.materialize_subtree(ov, h, ref_base, {wrap_key = "K"}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, _, werr := write(&tmp_doc, cx.spec, {}, scratch)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in dotenv", "dotenv write failed")
	}
	defer delete(encoded, scratch)
	val_bytes := encoded
	if len(val_bytes) >= 2 && val_bytes[0] == 'K' && val_bytes[1] == '=' {
		val_bytes = val_bytes[2:]
	}
	if len(val_bytes) > 0 && val_bytes[len(val_bytes) - 1] == '\n' {
		val_bytes = val_bytes[:len(val_bytes) - 1]
	}
	append(out, ..val_bytes) or_return
	return nil
}

@(private = "file")
append_styled_value :: proc(out: ^[dynamic]u8, txt: string, st: tape.Style) -> edit.Error {
	if st == .Single && can_literal_quote(txt, '\'', false) {
		append(out, '\'') or_return
		append(out, txt) or_return
		append(out, '\'') or_return
		return nil
	}
	if st == .Literal && can_literal_quote(txt, '`', false) {
		append(out, '`') or_return
		append(out, txt) or_return
		append(out, '`') or_return
		return nil
	}
	if st != .Double && is_safe_bare_value(txt, false) {
		append(out, txt) or_return
		return nil
	}
	config.append_double_quoted(out, txt, false) or_return
	return nil
}

@(private = "file")
validate_raw_value :: proc(raw: string, spec: Spec, budget: tape.Budget, scratch: runtime.Allocator, base_node: tape.Node_Index) -> edit.Error {
	if len(raw) > 0 && raw[0] == '#' {
		return edit.refuse(.Unspellable_Value, "raw dotenv value must not start with #", base_node)
	}
	wrapped, aerr := make([]u8, 2 + len(raw), scratch)
	if aerr != nil {
		return aerr
	}
	defer delete(wrapped, scratch)
	wrapped[0], wrapped[1] = 'K', '='
	copy(wrapped[2:], raw)
	doc, berr := build(wrapped, spec, {budget = budget}, scratch)
	if berr != nil {
		return edit.convert_tape_error(berr)
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) != 3 || doc.nodes[0].kind != .Object || len(doc.facts) > 0 {
		return edit.refuse(.Unspellable_Value, "raw dotenv fragment must be a single value", base_node)
	}
	_, hi := dotenv_value_span(wrapped, doc.nodes[2])
	if hi != u64(len(wrapped)) {
		return edit.refuse(.Unspellable_Value, "raw dotenv fragment must be a single value", base_node)
	}
	return nil
}
