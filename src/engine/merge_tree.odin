package engine

import "base:runtime"
import "core:fmt"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"

// Freestanding 3-way structural tree reconciler writing non-conflicting changes from `theirs`
// into `ours`'s `edit.Overlay` and collecting internal `Tree_Conflict` records with post-edit paths.

@(private = "file")
Merge_Cx :: struct {
	base, ours, theirs: ^tape.Document,
	ov:                 ^edit.Overlay,
	opts:               Merge_Options,
	alloc:              runtime.Allocator,
	max_depth:          int,
	steps:              [dynamic]tape.Step,
	conflicts:          [dynamic]Tree_Conflict,
	needs_fallback:     bool,
	has_comment_facts:  bool,
	r_base:             tape.Reader,
	r_ours:             tape.Reader,
	r_theirs:           tape.Reader,
	idx_base:           tape.Doc_Index,
	idx_ours:           tape.Doc_Index,
	idx_theirs:         tape.Doc_Index,
	pair_bo:            diff.Pair,
	pair_bt:            diff.Pair,
	pair_ot:            diff.Pair,
}

@(private = "file")
Obj_Entry :: struct {
	key:      string,
	key_node: tape.Node_Index,
	val_node: tape.Node_Index,
	idx:      int,
}

@(private = "file")
destroy_obj_entries :: proc(entries: []Obj_Entry, by_key: ^map[string]int, alloc: runtime.Allocator) {
	for e in entries {
		if len(e.key) > 0 { delete(e.key, alloc) }
	}
	delete(entries, alloc)
	if by_key != nil {
		delete(by_key^)
	}
}

@(private = "file")
collect_obj_entries :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	obj: tape.Node_Index,
	alloc: runtime.Allocator,
) -> (entries: [dynamic]Obj_Entry, by_key: map[string]int, has_dup: bool, err: runtime.Allocator_Error) {
	entries.allocator = alloc
	by_key = make(map[string]int, 16, alloc) or_return
	defer if err != nil {
		destroy_obj_entries(entries[:], &by_key, alloc)
		entries = nil
		by_key = nil
		has_dup = false
	}
	if obj == tape.NO_NODE || uint(obj) >= uint(len(doc.nodes)) {
		return entries, by_key, false, nil
	}
	ch, p, cerr := tape.children(r, obj, alloc)
	if cerr != nil {
		err = cerr
		return
	}
	if p != .Found {
		return entries, by_key, false, nil
	}
	defer tape.destroy_children(&ch)

	for i := 0; ; i += 1 {
		kn, vn, np := tape.next_child(r, &ch)
		if np != .Found {
			break
		}
		key_tok := doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch)
		key_copy, kok := decode_token_owned(doc, key_tok, alloc) or_return
		if !kok {
			has_dup = true
		}
		if _, dup := by_key[key_copy]; dup {
			has_dup = true
		} else {
			by_key[key_copy] = len(entries)
		}
		if _, aerr := append(&entries, Obj_Entry{
			key      = key_copy,
			key_node = kn,
			val_node = vn,
			idx      = i,
		}); aerr != nil {
			delete(key_copy, alloc)
			err = aerr
			return
		}
	}
	return entries, by_key, has_dup, nil
}

@(private = "file")
collect_arr_elems :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	arr: tape.Node_Index,
	alloc: runtime.Allocator,
) -> (elems: [dynamic]tape.Node_Index, err: runtime.Allocator_Error) {
	elems.allocator = alloc
	if arr == tape.NO_NODE || uint(arr) >= uint(len(doc.nodes)) {
		return elems, nil
	}
	ch, p, cerr := tape.children(r, arr, alloc)
	if cerr != nil {
		return elems, cerr
	}
	if p != .Found {
		return elems, nil
	}
	defer tape.destroy_children(&ch)
	for {
		_, vn, np := tape.next_child(r, &ch)
		if np != .Found {
			break
		}
		if _, aerr := append(&elems, vn); aerr != nil {
			delete(elems)
			return nil, aerr
		}
	}
	return elems, nil
}

@(private = "file")
format_merge_ptr :: proc(steps: []tape.Step, alloc: runtime.Allocator) -> (out: string, err: runtime.Allocator_Error) {
	if len(steps) == 0 {
		return "", nil
	}
	sb := make([dynamic]u8, 0, len(steps) * 12, alloc) or_return
	defer if err != nil {
		delete(sb)
	}
	for st in steps {
		append(&sb, '/') or_return
		#partial switch v in st {
		case tape.Name:
			tok := string(v)
			n := int(spell.token_escaped_len(tok))
			old := len(sb)
			resize(&sb, old + n) or_return
			_ = spell.token_escape(sb[old:], tok)
		case tape.Index:
			buf: [24]u8 = ---
			append(&sb, fmt.bprintf(buf[:], "%d", int(v))) or_return
		case tape.All:
			append(&sb, '*') or_return
		}
	}
	return string(sb[:]), nil
}

@(private = "file")
record_conflict :: proc(
	cx: ^Merge_Cx,
	kind: Merge_Conflict_Kind,
	detail: string,
	base_node, ours_node, theirs_node: tape.Node_Index,
	base_key_node := tape.NO_NODE,
	ours_key_node := tape.NO_NODE,
	theirs_key_node := tape.NO_NODE,
	has_extra := false,
	extra_step := tape.Step(tape.Index(0)),
) -> runtime.Allocator_Error {
	pushed := false
	if has_extra {
		append(&cx.steps, extra_step) or_return
		pushed = true
	}
	defer if pushed { pop(&cx.steps) }

	steps_cp := make([dynamic]tape.Step, len(cx.steps), cx.alloc) or_return
	copied := 0
	free_steps_cp :: proc(s: [dynamic]tape.Step, n: int, alloc: runtime.Allocator) {
		for i in 0 ..< n {
			if name, ok := s[i].(tape.Name); ok && len(name) > 0 {
				delete(string(name), alloc)
			}
		}
		delete(s)
	}
	for st, i in cx.steps {
		if name, ok := st.(tape.Name); ok && len(name) > 0 {
			nb, nerr := make([]u8, len(name), cx.alloc)
			if nerr != nil {
				free_steps_cp(steps_cp, copied, cx.alloc)
				return nerr
			}
			copy(nb, string(name))
			steps_cp[i] = tape.Name(string(nb))
		} else {
			steps_cp[i] = st
		}
		copied = i + 1
	}
	det_cp := ""
	if len(detail) > 0 {
		db, derr := make([]u8, len(detail), cx.alloc)
		if derr != nil {
			free_steps_cp(steps_cp, copied, cx.alloc)
			return derr
		}
		copy(db, detail)
		det_cp = string(db)
	}
	if _, aerr := append(&cx.conflicts, Tree_Conflict{
		steps           = steps_cp,
		kind            = kind,
		detail          = det_cp,
		base_node       = base_node,
		ours_node       = ours_node,
		theirs_node     = theirs_node,
		base_key_node   = base_key_node,
		ours_key_node   = ours_key_node,
		theirs_key_node = theirs_key_node,
	}); aerr != nil {
		free_steps_cp(steps_cp, copied, cx.alloc)
		if len(det_cp) > 0 { delete(det_cp, cx.alloc) }
		return aerr
	}
	return nil
}

// Last matching rule wins so CLI `--key` (appended after config `merge_keys`) overrides `stury.toml`.
@(private = "file")
match_merge_key_rule :: proc(cx: ^Merge_Cx) -> (member: string, ok: bool) {
	#reverse for r in cx.opts.keys {
		if len(r.at) != len(cx.steps) {
			continue
		}
		matched := true
		for s, i in r.at {
			_, is_all := s.(tape.All)
			_, is_idx := cx.steps[i].(tape.Index)
			if !(is_all && is_idx) && s != cx.steps[i] {
				matched = false
				break
			}
		}
		if matched && len(r.member) > 0 {
			return r.member, true
		}
	}
	return "", false
}

@(private = "file")
nodes_sem_eq :: proc(cx: ^Merge_Cx, a, b: ^tape.Document, na, nb: tape.Node_Index) -> (bool, edit.Error) {
	pair: ^diff.Pair
	switch {
	case a == cx.base && b == cx.ours:     pair = &cx.pair_bo
	case a == cx.base && b == cx.theirs:   pair = &cx.pair_bt
	case a == cx.ours && b == cx.theirs:   pair = &cx.pair_ot
	case:
		eq, derr := diff.nodes_equal(a, b, na, nb, {max_depth = cx.max_depth, seed = cx.opts.seed, facts = false, attributes = true}, cx.alloc)
		return eq, derr
	}
	eq, derr := diff.pair_nodes_equal(pair, na, nb)
	if derr != nil {
		return false, derr
	}
	return eq, nil
}

@(private = "file")
is_container_kind :: #force_inline proc "contextless" (doc: ^tape.Document, n: tape.Node_Index) -> tape.Kind {
	if doc == nil || uint(n) >= uint(len(doc.nodes)) {
		return .Null
	}
	return doc.nodes[n].kind
}

@(private = "file")
collect_attr_map :: proc(doc: ^tape.Document, node: tape.Node_Index, alloc: runtime.Allocator) -> (m: map[string]string, err: runtime.Allocator_Error) {
	m = make(map[string]string, 4, alloc) or_return
	defer if err != nil {
		for k, v in m {
			delete(k, alloc)
			delete(v, alloc)
		}
		delete(m)
		m = nil
	}
	if doc == nil || node == tape.NO_NODE || uint(node) >= uint(len(doc.nodes)) {
		return m, nil
	}
	facts := tape.facts_of(doc, node)
	for f in facts {
		if f.kind != .Attribute { continue }
		name_tok, val_tok := tape.attribute(doc, f)
		nk, nok := decode_token_owned(doc, name_tok, alloc) or_return
		if !nok {
			delete(nk, alloc)
			continue
		}
		vv, vok, verr := decode_token_owned(doc, val_tok, alloc)
		if verr != nil {
			delete(nk, alloc)
			err = verr
			return
		}
		if !vok {
			delete(nk, alloc)
			delete(vv, alloc)
			continue
		}
		if old_v, exists := m[nk]; exists {
			delete(old_v, alloc)
			m[nk] = vv
			delete(nk, alloc)
		} else {
			m[nk] = vv
		}
	}
	return m, nil
}

@(private = "file")
free_attr_map :: proc(m: ^map[string]string, alloc: runtime.Allocator) {
	for k, v in m^ {
		if len(k) > 0 { delete(k, alloc) }
		if len(v) > 0 { delete(v, alloc) }
	}
	delete(m^)
}

@(private = "file")
merge_node_facts :: proc(cx: ^Merge_Cx, nb, no, nt: tape.Node_Index, ov_h: edit.Handle) -> edit.Error {
	// 1. Always merge XML/HTML `.Attribute` facts (semantic data, not comments).
	has_any_attr := (nb != tape.NO_NODE && .Attribute in cx.base.present) ||
	                (no != tape.NO_NODE && .Attribute in cx.ours.present) ||
	                (nt != tape.NO_NODE && .Attribute in cx.theirs.present)
	if has_any_attr {
		ba := collect_attr_map(cx.base, nb, cx.alloc) or_return
		defer free_attr_map(&ba, cx.alloc)
		oa := collect_attr_map(cx.ours, no, cx.alloc) or_return
		defer free_attr_map(&oa, cx.alloc)
		ta := collect_attr_map(cx.theirs, nt, cx.alloc) or_return
		defer free_attr_map(&ta, cx.alloc)
		if len(ba) > 0 || len(oa) > 0 || len(ta) > 0 {
			seen := make(map[string]struct{}, len(ba) + len(oa) + len(ta), cx.alloc) or_return
			defer delete(seen)
			for k in ba { seen[k] = {} }
			for k in oa { seen[k] = {} }
			for k in ta { seen[k] = {} }
			for k in seen {
				bv, hb := ba[k]
				ov, ho := oa[k]
				tv, ht := ta[k]
				if (ho == ht && ov == tv) || (hb == ht && bv == tv) {
					continue
				}
				if (hb == ho && bv == ov) || cx.opts.strategy == .Theirs {
					if !ht {
						edit.del_fact(cx.ov, ov_h, .Attribute, attr = k) or_return
					} else {
						vals := [1]string{tv}
						edit.set_fact(cx.ov, ov_h, .Attribute, vals[:], attr = k, padded = false) or_return
					}
				} else if cx.opts.strategy == .Marker {
					record_conflict(cx, .Fact_Conflict, "both sides modified attribute fact", nb, no, nt) or_return
				}
			}
		}
	}

	// 2. Always merge CBOR `.Tag_Number`.
	{
		get_tn :: proc(doc: ^tape.Document, node: tape.Node_Index) -> (val: i64, ok: bool) {
			if doc == nil || node == tape.NO_NODE || uint(node) >= uint(len(doc.nodes)) {
				return 0, false
			}
			for f in tape.facts_of(doc, node) {
				if f.kind == .Tag_Number {
					if fn, fok := tape.fact_number(doc, f); fok && (fn.kind == .Int || fn.kind == .Uint) {
						return i64(fn.bits), true
					}
				}
			}
			return 0, false
		}
		bv, hb := get_tn(cx.base, nb)
		ov, ho := get_tn(cx.ours, no)
		tv, ht := get_tn(cx.theirs, nt)
		if !((ho == ht && ov == tv) || (hb == ht && bv == tv)) {
			if (hb == ho && bv == ov) || cx.opts.strategy == .Theirs {
				if !ht {
					edit.del_fact(cx.ov, ov_h, .Tag_Number) or_return
				} else {
					edit.set_tag_number(cx.ov, ov_h, tv) or_return
				}
			} else if cx.opts.strategy == .Marker {
				record_conflict(cx, .Fact_Conflict, "both sides modified tag number", nb, no, nt) or_return
			}
		}
	}

	// 3. Always merge YAML `.Tag`; merge comment facts only when `opts.facts` is enabled.
	fact_kinds := [?]tape.Fact_Kind{.Tag, .Comment, .Comment_Inline, .Comment_Foot}
	limit := len(fact_kinds) if cx.opts.facts else 1
	for fk in fact_kinds[:limit] {
		sb := collect_fact_text(cx.base, nb, fk, cx.alloc) or_return
		defer delete(sb, cx.alloc)
		so := collect_fact_text(cx.ours, no, fk, cx.alloc) or_return
		defer delete(so, cx.alloc)
		st := collect_fact_text(cx.theirs, nt, fk, cx.alloc) or_return
		defer delete(st, cx.alloc)
		if so == st || sb == st {
			continue
		}
		if sb == so || cx.opts.strategy == .Theirs {
			if len(st) == 0 {
				edit.del_fact(cx.ov, ov_h, fk) or_return
			} else {
				lines := split_fact_lines(st, cx.alloc) or_return
				defer delete(lines, cx.alloc)
				edit.set_fact(cx.ov, ov_h, fk, lines, padded = fk != .Tag) or_return
			}
		} else if cx.opts.strategy == .Marker {
			msg := "both sides modified tag fact" if fk == .Tag else "both sides modified comment fact"
			record_conflict(cx, .Fact_Conflict, msg, nb, no, nt) or_return
		}
	}
	return nil
}

@(private = "file")
collect_fact_text :: proc(doc: ^tape.Document, node: tape.Node_Index, fk: tape.Fact_Kind, alloc: runtime.Allocator) -> (out: string, err: runtime.Allocator_Error) {
	if doc == nil || node == tape.NO_NODE || uint(node) >= uint(len(doc.nodes)) {
		return "", nil
	}
	facts := tape.facts_of(doc, node)
	sb: [dynamic]u8
	sb.allocator = alloc
	defer if err != nil {
		delete(sb)
	}
	first := true
	for f in facts {
		if f.kind != fk { continue }
		if !first {
			append(&sb, '\n') or_return
		}
		first = false
		if fk == .Comment || fk == .Comment_Inline || fk == .Comment_Foot {
			append(&sb, tape.comment_text(doc, f)) or_return
		} else {
			append(&sb, ..tape.span_bytes(doc, f.lo, f.n)) or_return
		}
	}
	return string(sb[:]), nil
}

@(private = "file")
split_fact_lines :: proc(s: string, alloc: runtime.Allocator) -> (out_lines: []string, err: runtime.Allocator_Error) {
	out := make([dynamic]string, 0, 4, alloc) or_return
	defer if err != nil {
		delete(out)
	}
	rest := s
	for {
		nl := -1
		for i in 0 ..< len(rest) {
			if rest[i] == '\n' {
				nl = i
				break
			}
		}
		if nl < 0 {
			append(&out, rest) or_return
			break
		}
		append(&out, rest[:nl]) or_return
		rest = rest[nl + 1:]
	}
	return out[:], nil
}

@(private = "file")
merge_objects :: proc(
	cx: ^Merge_Cx,
	base_obj, ours_obj, theirs_obj: tape.Node_Index,
	ov_h: edit.Handle,
	depth: int,
) -> edit.Error {
	if depth >= cx.max_depth {
		return tape.Exceeded{kind = .Depth}
	}

	be, b_map, b_dup := collect_obj_entries(cx.base, cx.r_base, base_obj, cx.alloc) or_return
	defer destroy_obj_entries(be[:], &b_map, cx.alloc)
	oe, o_map, o_dup := collect_obj_entries(cx.ours, cx.r_ours, ours_obj, cx.alloc) or_return
	defer destroy_obj_entries(oe[:], &o_map, cx.alloc)
	te, t_map, t_dup := collect_obj_entries(cx.theirs, cx.r_theirs, theirs_obj, cx.alloc) or_return
	defer destroy_obj_entries(te[:], &t_map, cx.alloc)

	// Duplicate keys (including repeated XML sibling tags) fall back to diff3
	// so no sibling entry is silently dropped.
	if b_dup || o_dup || t_dup {
		cx.needs_fallback = true
		return nil
	}

	seen := make(map[string]struct{}, len(be) + len(oe) + len(te), cx.alloc) or_return
	defer delete(seen)
	all_keys := make([dynamic]string, 0, len(be) + len(oe) + len(te), cx.alloc) or_return
	defer delete(all_keys)
	push_keys :: proc(all_keys: ^[dynamic]string, seen: ^map[string]struct{}, es: []Obj_Entry) -> runtime.Allocator_Error {
		for e in es {
			if e.key not_in seen {
				seen[e.key] = {}
				append(all_keys, e.key) or_return
			}
		}
		return nil
	}
	push_keys(&all_keys, &seen, be[:]) or_return
	push_keys(&all_keys, &seen, oe[:]) or_return
	push_keys(&all_keys, &seen, te[:]) or_return

	for k in all_keys {
		if cx.needs_fallback {
			return nil
		}
		bi, has_b := b_map[k]
		oi, has_o := o_map[k]
		ti, has_t := t_map[k]

		append(&cx.steps, tape.Step(tape.Name(k))) or_return
		defer pop(&cx.steps)

		if !has_o && !has_t {
			continue
		}

		// Case 1: Present in all three.
		if has_b && has_o && has_t {
			b_ent, o_ent, t_ent := be[bi], oe[oi], te[ti]
			bt_eq := nodes_sem_eq(cx, cx.base, cx.theirs, b_ent.val_node, t_ent.val_node) or_return
			ot_eq := nodes_sem_eq(cx, cx.ours, cx.theirs, o_ent.val_node, t_ent.val_node) or_return
			bo_eq := nodes_sem_eq(cx, cx.base, cx.ours, b_ent.val_node, o_ent.val_node) or_return

			bk := is_container_kind(cx.base, b_ent.val_node)
			ok_k := is_container_kind(cx.ours, o_ent.val_node)
			tk := is_container_kind(cx.theirs, t_ent.val_node)
			if bk == ok_k && ok_k == tk && (bk == .Object || bk == .Array) {
				if !(ot_eq || bt_eq) || cx.has_comment_facts {
					ch := edit.handle_for_base(cx.ov, o_ent.val_node, ov_h) or_return
					merge_node_facts(cx, b_ent.val_node, o_ent.val_node, t_ent.val_node, ch) or_return
					if bk == .Object {
						merge_objects(cx, b_ent.val_node, o_ent.val_node, t_ent.val_node, ch, depth + 1) or_return
					} else {
						merge_arrays(cx, b_ent.val_node, o_ent.val_node, t_ent.val_node, ch, depth + 1) or_return
					}
					continue
				}
			}
			if ot_eq || bt_eq {
				ch := edit.handle_for_base(cx.ov, o_ent.val_node, ov_h) or_return
				merge_node_facts(cx, b_ent.val_node, o_ent.val_node, t_ent.val_node, ch) or_return
				continue
			}
			if bo_eq {
				overlay_set_member_from_doc(cx.ov, ov_h, k, cx.theirs, t_ent.val_node, cx.opts.facts, depth + 1, cx.max_depth, cx.alloc) or_return
				continue
			}
			switch cx.opts.strategy {
			case .Ours:
			case .Theirs:
				overlay_set_member_from_doc(cx.ov, ov_h, k, cx.theirs, t_ent.val_node, cx.opts.facts, depth + 1, cx.max_depth, cx.alloc) or_return
			case .Marker:
				record_conflict(cx, .Modify_Modify, "both branches modified key", b_ent.val_node, o_ent.val_node, t_ent.val_node, b_ent.key_node, o_ent.key_node, t_ent.key_node) or_return
			}
			continue
		}

		// Case 2: Base + Ours, deleted in Theirs.
		if has_b && has_o && !has_t {
			b_ent, o_ent := be[bi], oe[oi]
			bo_eq := nodes_sem_eq(cx, cx.base, cx.ours, b_ent.val_node, o_ent.val_node) or_return
			if bo_eq {
				edit.del_member(cx.ov, ov_h, k) or_return
			} else {
				switch cx.opts.strategy {
				case .Ours:
				case .Theirs:
					edit.del_member(cx.ov, ov_h, k) or_return
				case .Marker:
					record_conflict(cx, .Modify_Delete, "ours modified key that theirs deleted", b_ent.val_node, o_ent.val_node, tape.NO_NODE, b_ent.key_node, o_ent.key_node, tape.NO_NODE) or_return
				}
			}
			continue
		}

		// Case 3: Base + Theirs, deleted in Ours.
		if has_b && !has_o && has_t {
			b_ent, t_ent := be[bi], te[ti]
			bt_eq := nodes_sem_eq(cx, cx.base, cx.theirs, b_ent.val_node, t_ent.val_node) or_return
			if bt_eq {
				continue
			}
			switch cx.opts.strategy {
			case .Ours:
			case .Theirs:
				overlay_insert_member_from_doc(cx.ov, ov_h, -1, k, cx.theirs, t_ent.val_node, cx.opts.facts, depth + 1, cx.max_depth, cx.alloc) or_return
			case .Marker:
				record_conflict(cx, .Delete_Modify, "ours deleted key that theirs modified", b_ent.val_node, tape.NO_NODE, t_ent.val_node, b_ent.key_node, tape.NO_NODE, t_ent.key_node) or_return
			}
			continue
		}

		// Case 4: Added in Theirs only.
		if !has_b && !has_o && has_t {
			t_ent := te[ti]
			at := find_member_insert_anchor(te[:], t_ent.idx, o_map)
			overlay_insert_member_from_doc(cx.ov, ov_h, at, k, cx.theirs, t_ent.val_node, cx.opts.facts, depth + 1, cx.max_depth, cx.alloc) or_return
			continue
		}

		// Case 5: Added in Ours only.
		if !has_b && has_o && !has_t {
			continue
		}

		// Case 6: Added in both Ours and Theirs.
		if !has_b && has_o && has_t {
			o_ent, t_ent := oe[oi], te[ti]
			ot_eq := nodes_sem_eq(cx, cx.ours, cx.theirs, o_ent.val_node, t_ent.val_node) or_return
			ok_k := is_container_kind(cx.ours, o_ent.val_node)
			tk := is_container_kind(cx.theirs, t_ent.val_node)
			if ok_k == .Object && tk == .Object && (!ot_eq || cx.has_comment_facts) {
				ch := edit.handle_for_base(cx.ov, o_ent.val_node, ov_h) or_return
				merge_node_facts(cx, tape.NO_NODE, o_ent.val_node, t_ent.val_node, ch) or_return
				merge_objects(cx, tape.NO_NODE, o_ent.val_node, t_ent.val_node, ch, depth + 1) or_return
				continue
			}
			if ot_eq {
				ch := edit.handle_for_base(cx.ov, o_ent.val_node, ov_h) or_return
				merge_node_facts(cx, tape.NO_NODE, o_ent.val_node, t_ent.val_node, ch) or_return
				continue
			}
			switch cx.opts.strategy {
			case .Ours:
			case .Theirs:
				overlay_set_member_from_doc(cx.ov, ov_h, k, cx.theirs, t_ent.val_node, cx.opts.facts, depth + 1, cx.max_depth, cx.alloc) or_return
			case .Marker:
				record_conflict(cx, .Add_Add, "both branches added key with different values", tape.NO_NODE, o_ent.val_node, t_ent.val_node, tape.NO_NODE, o_ent.key_node, t_ent.key_node) or_return
			}
		}
	}
	return nil
}

@(private = "file")
find_member_insert_anchor :: proc(te: []Obj_Entry, t_idx: int, o_map: map[string]int) -> int {
	for i := t_idx - 1; i >= 0; i -= 1 {
		if oi, ok := o_map[te[i].key]; ok {
			return oi + 1
		}
	}
	// No preceding match: insert before the first following key that exists in `ours` (keeps multi-key prepends together).
	for i := t_idx + 1; i < len(te); i += 1 {
		if oi, ok := o_map[te[i].key]; ok {
			return oi
		}
	}
	return -1
}

@(private = "file")
merge_arrays :: proc(
	cx: ^Merge_Cx,
	base_arr, ours_arr, theirs_arr: tape.Node_Index,
	ov_h: edit.Handle,
	depth: int,
) -> edit.Error {
	if depth >= cx.max_depth {
		return tape.Exceeded{kind = .Depth}
	}
	if key_member, has_key := match_merge_key_rule(cx); has_key {
		return merge_keyed_arrays(cx, base_arr, ours_arr, theirs_arr, ov_h, key_member, depth)
	}
	return merge_ordered_arrays(cx, base_arr, ours_arr, theirs_arr, ov_h, depth)
}

@(private = "file")
decode_elem_key :: proc(doc: ^tape.Document, r: tape.Reader, elem: tape.Node_Index, member: string, alloc: runtime.Allocator) -> (key: string, ok: bool, err: runtime.Allocator_Error) {
	if doc == nil || uint(elem) >= uint(len(doc.nodes)) || doc.nodes[elem].kind != .Object {
		return "", false, nil
	}
	vn, p := tape.member(r, elem, member)
	if p != .Found || uint(vn) >= uint(len(doc.nodes)) || doc.nodes[vn].kind >= .Array {
		return "", false, nil
	}
	return decode_token_owned(doc, doc.nodes[vn], alloc)
}

// Applies deletions and insertions to an array overlay while tracking post-edit indices so
// any `Tree_Conflict` recorded inside `[c_start, len(cx.conflicts))` at `arr_step_idx` gets
// remapped to the exact post-edit element index.
@(private = "file")
apply_array_edits_and_remap :: proc(
	cx: ^Merge_Cx,
	ov_h: edit.Handle,
	orig_len: int,
	deleted: []bool,
	ins_at: []int,
	ins_nodes: []tape.Node_Index,
	c_start: int,
	arr_step_idx: int,
	depth: int,
) -> edit.Error {
	// `slot_pos[s]` tracks the current post-deletion position for original anchor slot `s` (`0..orig_len`).
	// `orig_len` represents append-to-end.
	post_idx := make([]int, orig_len, cx.alloc) or_return
	defer delete(post_idx, cx.alloc)
	cur := 0
	for i in 0 ..< orig_len {
		if deleted[i] {
			post_idx[i] = -1
		} else {
			post_idx[i] = cur
			cur += 1
		}
	}
	slot_shift := make([]int, orig_len + 1, cx.alloc) or_return
	defer delete(slot_shift, cx.alloc)
	surv := 0
	for i in 0 ..< orig_len {
		slot_shift[i] = surv
		if !deleted[i] {
			surv += 1
		}
	}
	slot_shift[orig_len] = surv

	// 1. Delete in descending index order.
	#reverse for del, di in deleted {
		if del {
			edit.del_element(cx.ov, ov_h, di) or_return
		}
	}

	// 2. Group insertions by slot in ascending slot order (preserving relative order within each slot).
	added_after := make([]int, orig_len + 1, cx.alloc) or_return
	defer delete(added_after, cx.alloc)
	inserted_so_far := 0
	for s in 0 ..= orig_len {
		for k in 0 ..< len(ins_at) {
			norm := ins_at[k] if (ins_at[k] >= 0 && ins_at[k] <= orig_len) else orig_len
			if norm == s {
				pos := slot_shift[s] + inserted_so_far
				overlay_insert_element_from_doc(cx.ov, ov_h, pos, cx.theirs, ins_nodes[k], cx.opts.facts, depth + 1, cx.max_depth, cx.alloc) or_return
				inserted_so_far += 1
			}
		}
		added_after[s] = inserted_so_far
	}

	// 3. Remap every conflict recorded inside this array from pre-edit `ours` index to post-edit index.
	for ci in c_start ..< len(cx.conflicts) {
		tc := &cx.conflicts[ci]
		if arr_step_idx >= len(tc.steps) {
			continue
		}
		if idx_step, is_idx := tc.steps[arr_step_idx].(tape.Index); is_idx {
			oi := int(idx_step)
			if oi >= 0 && oi < orig_len && post_idx[oi] >= 0 {
				// Surviving element shifted down by earlier deletions and up by insertions at slots <= oi.
				final_i := post_idx[oi] + added_after[oi]
				tc.steps[arr_step_idx] = tape.Step(tape.Index(final_i))
			}
		}
	}
	return nil
}

@(private = "file")
merge_keyed_arrays :: proc(
	cx: ^Merge_Cx,
	base_arr, ours_arr, theirs_arr: tape.Node_Index,
	ov_h: edit.Handle,
	key_member: string,
	depth: int,
) -> edit.Error {
	be := collect_arr_elems(cx.base, cx.r_base, base_arr, cx.alloc) or_return
	defer delete(be)
	oe := collect_arr_elems(cx.ours, cx.r_ours, ours_arr, cx.alloc) or_return
	defer delete(oe)
	te := collect_arr_elems(cx.theirs, cx.r_theirs, theirs_arr, cx.alloc) or_return
	defer delete(te)

	Keyed_Item :: struct { key: string, node: tape.Node_Index, idx: int }
	free_keyed :: proc(items: []Keyed_Item, m: ^map[string]int, alloc: runtime.Allocator) {
		for it in items { delete(it.key, alloc) }
		delete(items, alloc)
		delete(m^)
	}
	build_keyed :: proc(doc: ^tape.Document, r: tape.Reader, elems: []tape.Node_Index, member: string, alloc: runtime.Allocator) -> (items: [dynamic]Keyed_Item, m: map[string]int, ok: bool, err: runtime.Allocator_Error) {
		items.allocator = alloc
		m = make(map[string]int, len(elems), alloc) or_return
		defer if err != nil {
			free_keyed(items[:], &m, alloc)
			items = nil
			m = nil
			ok = false
		}
		for el, i in elems {
			k, has_k := decode_elem_key(doc, r, el, member, alloc) or_return
			if !has_k {
				return items, m, false, nil
			}
			if _, dup := m[k]; dup {
				delete(k, alloc)
				return items, m, false, nil
			}
			m[k] = i
			if _, aerr := append(&items, Keyed_Item{key = k, node = el, idx = i}); aerr != nil {
				delete_key(&m, k)
				delete(k, alloc)
				err = aerr
				return
			}
		}
		return items, m, true, nil
	}

	bi, bm, b_ok := build_keyed(cx.base, cx.r_base, be[:], key_member, cx.alloc) or_return
	defer free_keyed(bi[:], &bm, cx.alloc)
	oi, om, o_ok := build_keyed(cx.ours, cx.r_ours, oe[:], key_member, cx.alloc) or_return
	defer free_keyed(oi[:], &om, cx.alloc)
	ti, tm, t_ok := build_keyed(cx.theirs, cx.r_theirs, te[:], key_member, cx.alloc) or_return
	defer free_keyed(ti[:], &tm, cx.alloc)

	if !b_ok || !o_ok || !t_ok {
		return merge_ordered_arrays(cx, base_arr, ours_arr, theirs_arr, ov_h, depth)
	}

	deleted := make([]bool, len(oe), cx.alloc) or_return
	defer delete(deleted, cx.alloc)
	ins_at := make([dynamic]int, 0, 4, cx.alloc) or_return
	defer delete(ins_at)
	ins_nodes := make([dynamic]tape.Node_Index, 0, 4, cx.alloc) or_return
	defer delete(ins_nodes)

	c_start := len(cx.conflicts)
	arr_step_idx := len(cx.steps)

	seen := make(map[string]struct{}, len(bi) + len(oi) + len(ti), cx.alloc) or_return
	defer delete(seen)
	for it in bi {
		seen[it.key] = {}
		o_idx, has_o := om[it.key]
		t_idx, has_t := tm[it.key]
		if !has_o && !has_t { continue }
		if has_o && has_t {
			append(&cx.steps, tape.Step(tape.Index(o_idx))) or_return
			defer pop(&cx.steps)
			bt_eq := nodes_sem_eq(cx, cx.base, cx.theirs, it.node, te[t_idx]) or_return
			ot_eq := nodes_sem_eq(cx, cx.ours, cx.theirs, oe[o_idx], te[t_idx]) or_return
			ch := edit.handle_for_base(cx.ov, oe[o_idx], ov_h) or_return
			merge_node_facts(cx, it.node, oe[o_idx], te[t_idx], ch) or_return
			if (bt_eq || ot_eq) && !cx.has_comment_facts { continue }
			merge_objects(cx, it.node, oe[o_idx], te[t_idx], ch, depth + 1) or_return
		} else if has_o && !has_t {
			bo_eq := nodes_sem_eq(cx, cx.base, cx.ours, it.node, oe[o_idx]) or_return
			if bo_eq || cx.opts.strategy == .Theirs {
				deleted[o_idx] = true
			} else if cx.opts.strategy == .Marker {
				record_conflict(cx, .Modify_Delete, "ours modified keyed element that theirs deleted", it.node, oe[o_idx], tape.NO_NODE, has_extra = true, extra_step = tape.Index(o_idx)) or_return
			}
		} else if !has_o && has_t {
			bt_eq := nodes_sem_eq(cx, cx.base, cx.theirs, it.node, te[t_idx]) or_return
			if bt_eq || cx.opts.strategy == .Ours {
				continue
			}
			if cx.opts.strategy == .Theirs {
				append(&ins_at, len(oe)) or_return
				append(&ins_nodes, te[t_idx]) or_return
			} else {
				record_conflict(cx, .Delete_Modify, "ours deleted keyed element that theirs modified", it.node, tape.NO_NODE, te[t_idx]) or_return
			}
		}
	}

	for it in ti {
		if it.key in seen { continue }
		if o_idx, has_o := om[it.key]; has_o {
			ot_eq := nodes_sem_eq(cx, cx.ours, cx.theirs, oe[o_idx], it.node) or_return
			append(&cx.steps, tape.Step(tape.Index(o_idx))) or_return
			defer pop(&cx.steps)
			ch := edit.handle_for_base(cx.ov, oe[o_idx], ov_h) or_return
			merge_node_facts(cx, tape.NO_NODE, oe[o_idx], it.node, ch) or_return
			if ot_eq && !cx.has_comment_facts { continue }
			merge_objects(cx, tape.NO_NODE, oe[o_idx], it.node, ch, depth + 1) or_return
			continue
		}
		at := len(oe)
		found_anchor := false
		for p := it.idx - 1; p >= 0; p -= 1 {
			if o_prev, ok := om[ti[p].key]; ok {
				at = o_prev + 1
				found_anchor = true
				break
			}
		}
		if !found_anchor {
			for p := it.idx + 1; p < len(ti); p += 1 {
				if o_next, ok := om[ti[p].key]; ok {
					at = o_next
					break
				}
			}
		}
		append(&ins_at, at) or_return
		append(&ins_nodes, it.node) or_return
	}

	return apply_array_edits_and_remap(cx, ov_h, len(oe), deleted, ins_at[:], ins_nodes[:], c_start, arr_step_idx, depth)
}

@(private = "file")
merge_ordered_arrays :: proc(
	cx: ^Merge_Cx,
	base_arr, ours_arr, theirs_arr: tape.Node_Index,
	ov_h: edit.Handle,
	depth: int,
) -> edit.Error {
	be := collect_arr_elems(cx.base, cx.r_base, base_arr, cx.alloc) or_return
	defer delete(be)
	oe := collect_arr_elems(cx.ours, cx.r_ours, ours_arr, cx.alloc) or_return
	defer delete(oe)
	te := collect_arr_elems(cx.theirs, cx.r_theirs, theirs_arr, cx.alloc) or_return
	defer delete(te)

	b2o, o2b, bo_ok := diff.pair_align_arrays(&cx.pair_bo, base_arr, ours_arr, cx.alloc) or_return
	if !bo_ok {
		cx.needs_fallback = true
		return nil
	}
	defer delete(b2o, cx.alloc)
	defer delete(o2b, cx.alloc)
	b2t, t2b, bt_ok := diff.pair_align_arrays(&cx.pair_bt, base_arr, theirs_arr, cx.alloc) or_return
	if !bt_ok {
		cx.needs_fallback = true
		return nil
	}
	defer delete(b2t, cx.alloc)
	defer delete(t2b, cx.alloc)

	nb, no, nt := len(be), len(oe), len(te)

	Gap :: struct {
		o_lo, o_hi:   int,
		t_lo, t_hi:   int,
		b_both_first: int,
		b_both_n:     int,
	}
	gaps := make([]Gap, nb + 1, cx.alloc) or_return
	defer delete(gaps, cx.alloc)

	o_pos, t_pos := 0, 0
	b_both_first := -1
	b_both_n := 0
	for bi in 0 ..< nb {
		if b2o[bi] < 0 && b2t[bi] < 0 {
			gaps[bi] = {o_lo = o_pos, o_hi = o_pos, t_lo = t_pos, t_hi = t_pos, b_both_first = -1}
			if b_both_n == 0 { b_both_first = bi }
			b_both_n += 1
			continue
		}
		o_end := b2o[bi] if (b2o[bi] >= 0 && b2o[bi] >= o_pos) else o_pos
		t_end := b2t[bi] if (b2t[bi] >= 0 && b2t[bi] >= t_pos) else t_pos
		gaps[bi] = {o_lo = o_pos, o_hi = o_end, t_lo = t_pos, t_hi = t_end, b_both_first = b_both_first, b_both_n = b_both_n}
		b_both_first = -1
		b_both_n = 0
		if b2o[bi] >= 0 && b2o[bi] >= o_pos { o_pos = b2o[bi] + 1 }
		if b2t[bi] >= 0 && b2t[bi] >= t_pos { t_pos = b2t[bi] + 1 }
	}
	gaps[nb] = {o_lo = o_pos, o_hi = no, t_lo = t_pos, t_hi = nt, b_both_first = b_both_first, b_both_n = b_both_n}

	deleted := make([]bool, no, cx.alloc) or_return
	defer delete(deleted, cx.alloc)
	skip_theirs_ins := make([]bool, nt, cx.alloc) or_return
	defer delete(skip_theirs_ins, cx.alloc)
	ins_at := make([dynamic]int, 0, 4, cx.alloc) or_return
	defer delete(ins_at)
	ins_nodes := make([dynamic]tape.Node_Index, 0, 4, cx.alloc) or_return
	defer delete(ins_nodes)

	c_start := len(cx.conflicts)
	arr_step_idx := len(cx.steps)

	// Detect cross-gap move-vs-delete: a base element deleted in one branch (`b2o[bi] < 0 && b2t[bi] < 0`,
	// with neither branch replacing it in-place in its own gap) that reappears as an unmatched element
	// in another gap of the opposite branch.
	moved_o_used := make([]bool, no, cx.alloc) or_return
	defer delete(moved_o_used, cx.alloc)
	moved_t_used := make([]bool, nt, cx.alloc) or_return
	defer delete(moved_t_used, cx.alloc)
	for g_idx in 0 ..= nb {
		g := gaps[g_idx]
		if g.b_both_n == 0 || (g.o_hi > g.o_lo) || (g.t_hi > g.t_lo) {
			continue
		}
		for bi := g.b_both_first; bi < g.b_both_first + g.b_both_n; bi += 1 {
			if b2o[bi] >= 0 || b2t[bi] >= 0 { continue }
			// Search unmatched elements in ours and theirs across all gaps.
			match_oi := -1
			for og in gaps {
				for oi in og.o_lo ..< og.o_hi {
					if moved_o_used[oi] { continue }
					if nodes_sem_eq(cx, cx.base, cx.ours, be[bi], oe[oi]) or_return {
						match_oi = oi
						break
					}
				}
				if match_oi >= 0 { break }
			}
			match_tj := -1
			for tg in gaps {
				for tj in tg.t_lo ..< tg.t_hi {
					if moved_t_used[tj] { continue }
					if nodes_sem_eq(cx, cx.base, cx.theirs, be[bi], te[tj]) or_return {
						match_tj = tj
						break
					}
				}
				if match_tj >= 0 { break }
			}
			if match_oi >= 0 && match_tj >= 0 {
				// Both sides kept/moved it (same-gap equality or gap conflict handles placement).
				moved_o_used[match_oi] = true
				moved_t_used[match_tj] = true
			} else if match_oi >= 0 && match_tj < 0 {
				moved_o_used[match_oi] = true
				switch cx.opts.strategy {
				case .Ours:
				case .Theirs:
					deleted[match_oi] = true
				case .Marker:
					record_conflict(cx, .Modify_Delete, "ours moved array element that theirs deleted", be[bi], oe[match_oi], tape.NO_NODE, has_extra = true, extra_step = tape.Index(match_oi)) or_return
				}
			} else if match_oi < 0 && match_tj >= 0 {
				moved_t_used[match_tj] = true
				switch cx.opts.strategy {
				case .Ours:
					skip_theirs_ins[match_tj] = true
				case .Theirs:
				case .Marker:
					skip_theirs_ins[match_tj] = true
					record_conflict(cx, .Delete_Modify, "ours deleted array element that theirs moved", be[bi], tape.NO_NODE, te[match_tj]) or_return
				}
			}
		}
	}

	for g_idx in 0 ..= nb {
		g := gaps[g_idx]
		o_n := g.o_hi - g.o_lo
		t_n := g.t_hi - g.t_lo
		if g.b_both_n > 0 && o_n > 0 && t_n == 0 {
			// Ours replaced base element(s) in this span while theirs deleted them.
			switch cx.opts.strategy {
			case .Ours:
			case .Theirs:
				for oi in g.o_lo ..< g.o_hi {
					deleted[oi] = true
				}
			case .Marker:
				record_conflict(cx, .Modify_Delete, "ours modified array element that theirs deleted", be[g.b_both_first], oe[g.o_lo], tape.NO_NODE, has_extra = true, extra_step = tape.Index(g.o_lo)) or_return
			}
		} else if g.b_both_n > 0 && o_n == 0 && t_n > 0 {
			// Ours deleted base element(s) in this span while theirs replaced them.
			switch cx.opts.strategy {
			case .Ours:
			case .Theirs:
				anchor := g.o_lo if g.o_lo <= no else no
				for tj in g.t_lo ..< g.t_hi {
					if skip_theirs_ins[tj] { continue }
					append(&ins_at, anchor) or_return
					append(&ins_nodes, te[tj]) or_return
				}
			case .Marker:
				record_conflict(cx, .Delete_Modify, "ours deleted array element that theirs modified", be[g.b_both_first], tape.NO_NODE, te[g.t_lo]) or_return
			}
		} else if t_n > 0 {
			if o_n == 0 {
				anchor := g.o_lo if g.o_lo <= no else no
				for tj in g.t_lo ..< g.t_hi {
					if skip_theirs_ins[tj] { continue }
					append(&ins_at, anchor) or_return
					append(&ins_nodes, te[tj]) or_return
				}
			} else {
				same_gap := o_n == t_n
				if same_gap {
					for k in 0 ..< o_n {
						eq := nodes_sem_eq(cx, cx.ours, cx.theirs, oe[g.o_lo + k], te[g.t_lo + k]) or_return
						if !eq {
							same_gap = false
							break
						}
					}
				}
				if !same_gap {
					switch cx.opts.strategy {
					case .Ours:
					case .Theirs:
						for oi in g.o_lo ..< g.o_hi {
							deleted[oi] = true
						}
						anchor := g.o_lo if g.o_lo <= no else no
						for tj in g.t_lo ..< g.t_hi {
							if skip_theirs_ins[tj] { continue }
							append(&ins_at, anchor) or_return
							append(&ins_nodes, te[tj]) or_return
						}
					case .Marker:
						record_conflict(cx, .Array_Insert, "both branches modified the same array gap", tape.NO_NODE, oe[g.o_lo], te[g.t_lo]) or_return
					}
				}
			}
		}

		if g_idx == nb {
			break
		}
		oi := b2o[g_idx]
		tj := b2t[g_idx]
		if oi >= 0 && tj < 0 {
			bo_eq := nodes_sem_eq(cx, cx.base, cx.ours, be[g_idx], oe[oi]) or_return
			if bo_eq || cx.opts.strategy == .Theirs {
				deleted[oi] = true
			} else if cx.opts.strategy == .Marker {
				record_conflict(cx, .Modify_Delete, "ours modified array element that theirs deleted", be[g_idx], oe[oi], tape.NO_NODE, has_extra = true, extra_step = tape.Index(oi)) or_return
			}
		} else if oi < 0 && tj >= 0 {
			bt_eq := nodes_sem_eq(cx, cx.base, cx.theirs, be[g_idx], te[tj]) or_return
			if !bt_eq {
				switch cx.opts.strategy {
				case .Ours:
				case .Theirs:
					anchor := g.o_hi if g.o_hi <= no else no
					append(&ins_at, anchor) or_return
					append(&ins_nodes, te[tj]) or_return
				case .Marker:
					record_conflict(cx, .Delete_Modify, "ours deleted array element that theirs modified", be[g_idx], tape.NO_NODE, te[tj]) or_return
				}
			}
		} else if oi >= 0 && tj >= 0 {
			append(&cx.steps, tape.Step(tape.Index(oi))) or_return
			defer pop(&cx.steps)
			ch := edit.handle_for_base(cx.ov, oe[oi], ov_h) or_return
			merge_node_facts(cx, be[g_idx], oe[oi], te[tj], ch) or_return
			bt_eq := nodes_sem_eq(cx, cx.base, cx.theirs, be[g_idx], te[tj]) or_return
			ot_eq := nodes_sem_eq(cx, cx.ours, cx.theirs, oe[oi], te[tj]) or_return
			bk := is_container_kind(cx.base, be[g_idx])
			ok_k := is_container_kind(cx.ours, oe[oi])
			tk := is_container_kind(cx.theirs, te[tj])
			if bk == ok_k && ok_k == tk && (bk == .Object || bk == .Array) {
				if !(bt_eq || ot_eq) || cx.has_comment_facts {
					if bk == .Object {
						merge_objects(cx, be[g_idx], oe[oi], te[tj], ch, depth + 1) or_return
					} else {
						merge_arrays(cx, be[g_idx], oe[oi], te[tj], ch, depth + 1) or_return
					}
					continue
				}
			}
			if bt_eq || ot_eq {
				continue
			}
			bo_eq := nodes_sem_eq(cx, cx.base, cx.ours, be[g_idx], oe[oi]) or_return
			if bo_eq || cx.opts.strategy == .Theirs {
				overlay_set_element_from_doc(cx.ov, ov_h, oi, cx.theirs, te[tj], cx.opts.facts, depth + 1, cx.max_depth, cx.alloc) or_return
			} else if cx.opts.strategy == .Marker {
				record_conflict(cx, .Modify_Modify, "both branches modified array element", be[g_idx], oe[oi], te[tj]) or_return
			}
		}
	}

	return apply_array_edits_and_remap(cx, ov_h, no, deleted, ins_at[:], ins_nodes[:], c_start, arr_step_idx, depth)
}

@(private, require_results)
merge_tree_into_overlay :: proc(
	base, ours, theirs: ^tape.Document,
	ov: ^edit.Overlay,
	opts: Merge_Options,
	alloc: runtime.Allocator,
) -> (conflicts: [dynamic]Tree_Conflict, needs_fallback: bool, err: edit.Error) {
	max_d := int(opts.budget.depth) if opts.budget.depth > 0 else tape.DEFAULT_DEPTH
	dopts := diff.Options{
		max_depth  = max_d,
		seed       = opts.seed,
		facts      = false,
		attributes = true,
	}
	cx := Merge_Cx{
		base              = base,
		ours              = ours,
		theirs            = theirs,
		ov                = ov,
		opts              = opts,
		alloc             = alloc,
		max_depth         = max_d,
		has_comment_facts = opts.facts && (((base.present + ours.present + theirs.present) & tape.COMMENTS) != {}),
		idx_base          = {allocator = alloc, seed = opts.seed},
		idx_ours          = {allocator = alloc, seed = opts.seed},
		idx_theirs        = {allocator = alloc, seed = opts.seed},
	}
	cx.steps.allocator = alloc
	cx.conflicts.allocator = alloc
	defer {
		delete(cx.steps)
		tape.destroy_index(&cx.idx_base)
		tape.destroy_index(&cx.idx_ours)
		tape.destroy_index(&cx.idx_theirs)
		diff.pair_destroy(&cx.pair_bo)
		diff.pair_destroy(&cx.pair_bt)
		diff.pair_destroy(&cx.pair_ot)
		if err != nil {
			destroy_tree_conflicts(cx.conflicts[:], alloc)
			delete(cx.conflicts)
		}
	}
	diff.pair_init(&cx.pair_bo, base, ours, dopts, alloc) or_return
	diff.pair_init(&cx.pair_bt, base, theirs, dopts, alloc) or_return
	diff.pair_init(&cx.pair_ot, ours, theirs, dopts, alloc) or_return

	cx.r_base = {doc = base, index = &cx.idx_base}
	cx.r_ours = {doc = ours, index = &cx.idx_ours}
	cx.r_theirs = {doc = theirs, index = &cx.idx_theirs}

	root_h := edit.ensure_root(ov) or_return
	merge_node_facts(&cx, tape.ROOT, tape.ROOT, tape.ROOT, root_h) or_return

	bt_eq := nodes_sem_eq(&cx, base, theirs, tape.ROOT, tape.ROOT) or_return
	ot_eq := nodes_sem_eq(&cx, ours, theirs, tape.ROOT, tape.ROOT) or_return
	bk := is_container_kind(base, tape.ROOT)
	ok_k := is_container_kind(ours, tape.ROOT)
	tk := is_container_kind(theirs, tape.ROOT)
	if bk == ok_k && ok_k == tk && (bk == .Object || bk == .Array) {
		if !(bt_eq || ot_eq) || cx.has_comment_facts {
			if bk == .Object {
				merge_objects(&cx, tape.ROOT, tape.ROOT, tape.ROOT, root_h, 0) or_return
			} else {
				merge_arrays(&cx, tape.ROOT, tape.ROOT, tape.ROOT, root_h, 0) or_return
			}
			if cx.needs_fallback {
				destroy_tree_conflicts(cx.conflicts[:], alloc)
				delete(cx.conflicts)
				return nil, true, nil
			}
		}
	} else if !(bt_eq || ot_eq) {
		bo_eq := nodes_sem_eq(&cx, base, ours, tape.ROOT, tape.ROOT) or_return
		if bo_eq || opts.strategy == .Theirs {
			overlay_assign_from_doc(ov, root_h, theirs, tape.ROOT, opts.facts, 0, max_d, alloc) or_return
		} else if opts.strategy == .Marker {
			record_conflict(&cx, .Modify_Modify, "both branches modified root value", tape.ROOT, tape.ROOT, tape.ROOT) or_return
		}
	}

	// Format RFC 6901 conflict paths after all array index remappings have completed.
	for &tc in cx.conflicts {
		tc.path = format_merge_ptr(tc.steps[:], alloc) or_return
	}
	return cx.conflicts, false, nil
}
