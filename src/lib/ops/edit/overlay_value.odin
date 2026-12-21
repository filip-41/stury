package edit

import "base:runtime"
import "core:container/handle_map"
import "core:container/xar"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Overlay value constructors, node creation/mutation/cloning, fact overrides, and style helpers.

@(private = "file")
INLINE_BUF_CAP :: len(Edit_Node{}.inline_buf)

@(private = "file")
try_inline_bytes :: #force_inline proc "contextless" (val: Edit_Value) -> (src: []u8, ok: bool) {
	#partial switch val.kind {
	case .String, .Number_Text, .Raw:
		if len(val.text) <= INLINE_BUF_CAP {
			return transmute([]u8)val.text, true
		}
	case .Bytes:
		if len(val.raw) <= INLINE_BUF_CAP {
			return val.raw, true
		}
	}
	return nil, false
}

@(private = "file")
store_inline_bytes :: #force_inline proc "contextless" (n: ^Edit_Node, kind: Value_Kind, src: []u8) {
	n.val, n.val_inline = {kind = kind}, true
	if len(src) > 0 {
		copy(n.inline_buf[:len(src)], src)
		if kind == .Bytes {
			n.val.raw = n.inline_buf[:len(src)]
		} else {
			n.val.text = string(n.inline_buf[:len(src)])
		}
	}
}

@(require_results)
new_node :: proc(ov: ^Overlay, val: Edit_Value) -> (res: Handle, err: Error) {
	inline_src, can_inline := try_inline_bytes(val)
	cloned := Edit_Value{kind = val.kind}
	if !can_inline {
		cloned = clone_value(ov, val) or_return
	}
	elems, members, cerr := clone_children(ov, val)
	if cerr != nil {
		free_edit_value(ov, &cloned, can_inline)
		return NO_HANDLE, cerr
	}
	node := Edit_Node{
		base       = tape.NO_NODE,
		base_ref   = tape.NO_NODE,
		state      = .Replaced,
		val_inline = can_inline,
		val        = cloned,
		has_edits  = true,
	}
	if val.kind == .Array {
		node.elems = elems
	} else if val.kind == .Object {
		node.members = members
	}
	h, aerr := handle_map.dynamic_add(&ov.nodes, node)
	if aerr != nil {
		free_edit_node(ov, &node)
		return NO_HANDLE, aerr
	}
	if created, ok := get_node(ov, h); ok {
		if can_inline {
			store_inline_bytes(created, val.kind, inline_src)
		}
		link_children_parent(ov, h, created)
	}
	return h, nil
}

@(require_results) val_null :: proc "contextless" () -> Edit_Value { return {kind = .Null} }
@(require_results) val_bool :: proc "contextless" (b: bool) -> Edit_Value { return {kind = .True if b else .False} }
@(require_results) val_int :: proc "contextless" (i: i64) -> Edit_Value { return {kind = .Int, i = i} }
@(require_results) val_float :: proc "contextless" (f: f64) -> Edit_Value { return {kind = .Float, f = f} }
@(require_results) val_number_text :: proc "contextless" (s: string) -> Edit_Value { return {kind = .Number_Text, text = s} }
@(require_results) val_string :: proc "contextless" (s: string) -> Edit_Value { return {kind = .String, text = s} }
@(require_results) val_bytes :: proc "contextless" (b: []u8) -> Edit_Value { return {kind = .Bytes, raw = b} }
@(require_results) val_array :: proc "contextless" (elems: []Handle = nil) -> Edit_Value { return {kind = .Array, elems = elems} }
@(require_results) val_object :: proc "contextless" (entries: []Object_Entry = nil) -> Edit_Value { return {kind = .Object, entries = entries} }
@(require_results) val_base_ref :: proc "contextless" (node: tape.Node_Index) -> Edit_Value { return {kind = .Base_Ref, base_ref = node} }

// Detaches any overlay nodes mapped to base descendants of `base_c` so they remain readable through
// held query handles while no longer participating in base-tree walks, `ensure_linked`, or `ov.by_base`.
@(private = "file")
prune_base_descendants :: proc(ov: ^Overlay, base_c: tape.Node_Index) {
	if !base_node_valid(ov, base_c) || len(ov.by_base) <= 1 {
		return
	}
	t := ov.base.nodes[base_c]
	if t.kind < .Array || t.n <= 1 {
		return
	}
	lo := base_c + 1
	hi := tape.Node_Index(min(u64(base_c) + u64(t.n), u64(len(ov.base.nodes))))
	batch: [256]tape.Node_Index = ---
	for {
		n_batch := 0
		for bn in ov.by_base {
			if bn >= lo && bn < hi {
				batch[n_batch] = bn
				n_batch += 1
				if n_batch == len(batch) {
					break
				}
			}
		}
		if n_batch == 0 {
			break
		}
		for bn in batch[:n_batch] {
			if h, ok := ov.by_base[bn]; ok {
				if n, nok := get_node(ov, h); nok {
					if n.base_ref == tape.NO_NODE {
						n.base_ref = n.base
					}
					n.base = tape.NO_NODE
					n.parent = NO_HANDLE
					n.has_edits = false
				}
				delete_key(&ov.by_base, bn)
			}
		}
		if n_batch < len(batch) {
			break
		}
	}
}

@(private = "file")
prepare_replace_target :: proc(ov: ^Overlay, n: ^Edit_Node) {
	ov.has_structural = true
	if n.base != tape.NO_NODE && n.state != .Replaced {
		prune_base_descendants(ov, n.base)
	}
	reset_node_deltas(ov, n)
}

set :: proc(ov: ^Overlay, target: Handle, val: Edit_Value) -> Error {
	n, ok := get_node(ov, target)
	if !ok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	if val.kind != .Array && val.kind != .Object {
		inline_src, can_inline := try_inline_bytes(val)
		inline_tmp: [INLINE_BUF_CAP]u8 = ---
		cloned: Edit_Value
		if can_inline {
			copy(inline_tmp[:len(inline_src)], inline_src)
		} else {
			cloned = clone_value(ov, val) or_return
		}
		if n.base != tape.NO_NODE {
			bn := ov.base.nodes[n.base]
			if n.base == tape.ROOT || bn.kind >= .Array || bn.role != .Value {
				ov.has_structural = true
				if n.state != .Replaced {
					prune_base_descendants(ov, n.base)
				}
			}
		} else {
			ov.has_structural = true
		}
		if val.kind == .Base_Ref {
			ov.has_structural = true
		}
		if n.state != .Ancestor {
			reset_node_deltas(ov, n)
		} else if n.val.kind != .None {
			free_edit_value(ov, &n.val, n.val_inline)
			n.val_inline = false
		}
		n.state = .Replaced
		if can_inline {
			store_inline_bytes(n, val.kind, inline_tmp[:len(inline_src)])
		} else {
			n.val, n.val_inline = cloned, false
		}
		mark_edited(ov, target)
		return nil
	}

	new_elems, new_members := clone_children(ov, val) or_return
	prepare_replace_target(ov, n)
	n.state, n.val = .Replaced, {kind = val.kind}
	if val.kind == .Array {
		n.elems = new_elems
	} else {
		n.members = new_members
	}
	link_children_parent(ov, target, n)
	mark_edited(ov, target)
	return nil
}

@(private = "file")
put_fact_override :: proc(ov: ^Overlay, target: Handle, from: Fact_Override, structural := true) -> Error {
	n, ok := get_node(ov, target)
	if !ok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	fo := make_fact_override(ov, from) or_return
	if structural {
		ov.has_structural = true
	}
	if from.preserved {
		ov.has_preserved_facts = true
	}
	for &f in n.facts {
		if f.kind == from.kind && (from.kind != .Attribute || f.attr == from.attr) {
			free_fact_override(ov, &f)
			f = fo
			mark_edited(ov, target)
			if !from.deleted {
				ov.present += {from.kind}
			}
			return nil
		}
	}
	if aerr := ov_append(ov, &n.facts, fo, 2); aerr != nil {
		free_fact_override(ov, &fo)
		return aerr
	}
	if !from.deleted {
		ov.present += {from.kind}
	}
	mark_edited(ov, target)
	return nil
}

// Clears fact overrides on `target` (all overrides when `only_kind` is nil, else only matching kinds).
clear_facts :: proc(ov: ^Overlay, target: Handle, only_kind: Maybe(tape.Fact_Kind) = nil) {
	n, ok := get_node(ov, target)
	if !ok || len(n.facts) == 0 { return }
	kind, filtered := only_kind.?
	if !filtered {
		for &f in n.facts { free_fact_override(ov, &f) }
		clear(&n.facts)
		return
	}
	w := 0
	for &f in n.facts {
		if f.kind == kind {
			free_fact_override(ov, &f)
			continue
		}
		n.facts[w] = f
		w += 1
	}
	resize(&n.facts, w)
}

// Copies existing facts from `doc` at `at` onto `target`. When `skip_existing` is true, skips any fact
// kind/attribute already overridden on `target`. When `preserved` is true, copied entries are marked
// `preserved = true` so overlay reads keep seeing them after a value replacement while text composers
// leave untouched base comments byte-identical.
copy_doc_facts :: proc(
	ov: ^Overlay,
	target: Handle,
	doc: ^tape.Document,
	at: tape.Node_Index,
	skip_existing := true,
	preserved := false,
) -> Error {
	if ov == nil || doc == nil || at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return nil
	}
	if doc.present == {} || len(doc.facts) == 0 {
		return nil
	}
	facts := tape.facts_of(doc, at)
	if len(facts) == 0 {
		return nil
	}
	if _, ok := get_node(ov, target); !ok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	comment_kinds := [3]tape.Fact_Kind{.Comment, .Comment_Inline, .Comment_Foot}
	lines: [dynamic]string
	lines.allocator = ov.allocator
	defer delete(lines)
	for ck in comment_kinds {
		if ck not_in doc.present {
			continue
		}
		if skip_existing {
			if _, has := find_fact_override(ov, target, ck); has {
				continue
			}
		}
		group_padded := true
		has_ck := false
		for f in facts {
			if f.kind != ck {
				continue
			}
			has_ck = true
			body := string(tape.fact_body(doc, f))
			if len(body) == 0 {
				continue
			}
			lead_ok := tape.fact_lead(f.spelling) == 0 || body[0] == ' '
			tail_ok := tape.fact_tail(f.spelling) == 0 || body[len(body) - 1] == ' '
			if !lead_ok || !tail_ok {
				group_padded = false
				break
			}
		}
		if !has_ck {
			continue
		}
		clear(&lines)
		for f in facts {
			if f.kind != ck {
				continue
			}
			body := tape.comment_text(doc, f) if group_padded else string(tape.fact_body(doc, f))
			append(&lines, body) or_return
		}
		if len(lines) > 0 {
			structural := !(preserved && (ck == .Comment || ck == .Comment_Inline))
			put_fact_override(ov, target, {kind = ck, values = lines[:], padded = group_padded, preserved = preserved}, structural = structural) or_return
		}
	}
	kstack, vstack: [256]u8 = ---, ---
	for f in facts {
		#partial switch f.kind {
		case .Attribute:
			kt, vt := tape.attribute(doc, f)
			ks, kown, kst := tape.decode_text(doc, kt, kstack[:], ov.allocator)
			if kst == .Out_Of_Memory {
				return runtime.Allocator_Error.Out_Of_Memory
			}
			defer if kown != nil {
				delete(kown, ov.allocator)
			}
			if kst != .Ok || len(ks) == 0 {
				continue
			}
			if skip_existing {
				if _, has := find_fact_override(ov, target, .Attribute, ks); has {
					continue
				}
			}
			vs, vown, vst := tape.decode_text(doc, vt, vstack[:], ov.allocator)
			if vst == .Out_Of_Memory {
				return runtime.Allocator_Error.Out_Of_Memory
			}
			defer if vown != nil {
				delete(vown, ov.allocator)
			}
			if vst != .Ok {
				continue
			}
			vals := [1]string{vs}
			put_fact_override(ov, target, {kind = .Attribute, values = vals[:], attr = ks, padded = true, preserved = preserved}) or_return
		case .Tag_Number:
			if skip_existing {
				if _, has := find_fact_override(ov, target, .Tag_Number); has {
					continue
				}
			}
			if num, ok := tape.fact_number(doc, f); ok && (num.kind == .Int || (num.kind == .Uint && num.bits <= u64(max(i64)))) {
				put_fact_override(ov, target, {kind = .Tag_Number, number = i64(num.bits), preserved = preserved}) or_return
			}
		case .Tag, .Anchor, .Alias, .Formula, .Link:
			if skip_existing {
				if _, has := find_fact_override(ov, target, f.kind); has {
					continue
				}
			}
			vals := [1]string{string(tape.fact_body(doc, f))}
			put_fact_override(ov, target, {kind = f.kind, values = vals[:], padded = true, preserved = preserved}) or_return
		}
	}
	return nil
}

set_fact :: proc(ov: ^Overlay, target: Handle, kind: tape.Fact_Kind, values: []string, attr := "", padded := true) -> Error {
	return put_fact_override(ov, target, {kind = kind, values = values, attr = attr, padded = padded})
}

// Sets the `.Tag_Number` of `target` to `number`.
set_tag_number :: proc(ov: ^Overlay, target: Handle, number: i64) -> Error {
	return put_fact_override(ov, target, {kind = .Tag_Number, number = number})
}

// Sets the `.Style` of `target` to `style`.
set_style :: proc(ov: ^Overlay, target: Handle, style: tape.Style) -> Error {
	return put_fact_override(ov, target, {kind = .Style, style = style})
}

// Whether spelling style `st` is compatible with replaced value `val` and base node kind `base_kind`.
@(require_results)
style_compatible :: proc "contextless" (st: tape.Style, val: Edit_Value, base_kind: tape.Kind) -> bool {
	#partial switch st {
	case .Plain, .Single, .Double, .Literal, .Folded, .Multiline_Double, .Multiline_Single:
		return val.kind == .String
	case .Hex, .Octal, .Binary:
		return (val.kind == .Int && val.i >= 0) || val.kind == .Uint
	case .Flow, .Block:
		return (val.kind == .Array && base_kind == .Array) || (val.kind == .Object && base_kind == .Object)
	case .Dotted:
		return val.kind == .Object && base_kind == .Object
	}
	return false
}

// Returns any explicit `.Style` override on `n` (`explicit = true`, with `style = .None` when deleted).
@(require_results)
explicit_style :: proc "contextless" (n: ^Edit_Node) -> (style: tape.Style, explicit: bool) {
	if n == nil {
		return .None, false
	}
	for f in n.facts {
		if f.kind == .Style {
			explicit = true
			style = .None if f.deleted else f.style
		}
	}
	return
}

// Base spelling style inherited by replaced overlay node `n` when no explicit `.Style` override or deletion exists
// and `n.val` is compatible with the base node's style.
@(require_results)
inherited_style :: #force_no_inline proc "contextless" (ov: ^Overlay, n: ^Edit_Node) -> tape.Style {
	if ov == nil || ov.base == nil || n == nil || n.state != .Replaced || n.val.kind == .Base_Ref || !base_node_valid(ov, n.base) {
		return .None
	}
	if _, explicit := explicit_style(n); explicit {
		return .None
	}
	st := tape.style(ov.base, n.base)
	return st if style_compatible(st, n.val, ov.base.nodes[n.base].kind) else .None
}

@(private = "file", require_results)
hex_token_case :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> (prefix: string, upper, decided: bool) {
	lo, hi, ok := node_byte_span(doc, node)
	if !ok || hi > u64(len(doc.src)) || hi <= lo {
		return "0x", false, false
	}
	raw := doc.src[lo:hi]
	if len(raw) > 0 && (raw[0] == '+' || raw[0] == '-') {
		raw = raw[1:]
	}
	if len(raw) < 2 || raw[0] != '0' || (raw[1] != 'x' && raw[1] != 'X') {
		return "0x", false, false
	}
	prefix = "0X" if raw[1] == 'X' else "0x"
	for b in raw[2:] {
		if b >= 'A' && b <= 'F' {
			return prefix, true, true
		}
		if b >= 'a' && b <= 'f' {
			return prefix, false, true
		}
	}
	if raw[1] == 'X' {
		return prefix, true, true
	}
	return prefix, false, false
}

// Detects hex prefix (`"0x"` vs `"0X"`) and hex-digit letter case (`A-F` vs `a-f`) from `base_node` in `doc`.
// When `base_node` is an ambiguous `0x` literal with only `0-9` digits (e.g. `0x10`), scans sibling hex tokens
// in the same parent container for an uppercase `A-F` (or `0X`) hint before defaulting to lowercase.
@(require_results)
base_hex_case :: proc "contextless" (doc: ^tape.Document, base_node: tape.Node_Index) -> (prefix: string, upper: bool) {
	if doc == nil || base_node == tape.NO_NODE || uint(base_node) >= uint(len(doc.nodes)) {
		return "0x", false
	}
	decided: bool
	prefix, upper, decided = hex_token_case(doc, base_node)
	if decided {
		return prefix, upper
	}
	parent := -1
	for p := int(base_node) - 1; p >= 0; p -= 1 {
		pn := doc.nodes[p]
		if pn.kind >= .Array && u64(p) + u64(pn.n) > u64(base_node) {
			parent = p
			break
		}
	}
	if parent < 0 {
		return prefix, false
	}
	pn := doc.nodes[parent]
	end := int(min(u64(parent) + u64(pn.n), u64(len(doc.nodes))))
	is_obj := pn.kind == .Object
	for cur := parent + 1; cur < end; {
		val := cur
		if is_obj {
			kn := doc.nodes[cur]
			kstep := u64(kn.n) if kn.kind >= .Array && kn.n > 0 else 1
			if u64(cur) + kstep >= u64(end) {
				break
			}
			val = cur + int(kstep)
		}
		vn := doc.nodes[val]
		if tape.Node_Index(val) != base_node && vn.kind == .Number {
			_, sib_upper, sib_decided := hex_token_case(doc, tape.Node_Index(val))
			if sib_decided && sib_upper {
				return prefix, true
			}
		}
		step := u64(vn.n) if vn.kind >= .Array && vn.n > 0 else 1
		if u64(val) + step >= u64(end) {
			break
		}
		cur = val + int(step)
	}
	return prefix, false
}

// Appends non-negative integer `val` in radix `style` (`.Hex`, `.Octal`, `.Binary`) into `out`.
@(require_results)
append_radix_int :: proc(
	out: ^[dynamic]u8,
	val: Edit_Value,
	style: tape.Style,
	octal_prefix := "0o",
	hex_prefix := "0x",
	hex_upper := false,
) -> (wrote: bool, err: runtime.Allocator_Error) {
	u: u64
	if val.kind == .Int && val.i >= 0 {
		u = u64(val.i)
	} else if val.kind == .Uint {
		u = val.u
	} else {
		return false, nil
	}
	shift, mask: uint
	prefix: string
	#partial switch style {
	case .Hex:    shift, mask, prefix = 4, 15, hex_prefix
	case .Octal:  shift, mask, prefix = 3, 7, octal_prefix
	case .Binary: shift, mask, prefix = 1, 1, "0b"
	case:         return false, nil
	}
	digits := spell.HEX_UPPER if (style == .Hex && hex_upper) else spell.HEX_LOWER
	buf: [66]u8 = ---
	i := len(buf)
	for {
		i -= 1
		buf[i] = digits[uint(u) & mask]
		u >>= shift
		if u == 0 {
			break
		}
	}
	append(out, prefix) or_return
	append(out, ..buf[i:]) or_return
	return true, nil
}

del_fact :: proc(ov: ^Overlay, target: Handle, kind: tape.Fact_Kind, attr := "") -> Error {
	return put_fact_override(ov, target, {kind = kind, attr = attr, deleted = true})
}

// A copy of `from` that owns its own `attr` and `values`.
@(private = "file")
make_fact_override :: proc(ov: ^Overlay, from: Fact_Override) -> (fo: Fact_Override, err: runtime.Allocator_Error) {
	fo = from
	fo.attr, fo.values = "", nil
	defer if err != nil {
		free_fact_override(ov, &fo)
	}
	fo.attr = clone_str(ov, from.attr) or_return
	if !from.deleted && len(from.values) > 0 {
		fo.values = make([]string, len(from.values), ov.allocator) or_return
		for v, i in from.values {
			fo.values[i] = clone_str(ov, v) or_return
		}
	}
	return fo, nil
}

@(require_results)
find_fact_override :: proc "contextless" (ov: ^Overlay, target: Handle, kind: tape.Fact_Kind, attr := "") -> (^Fact_Override, bool) {
	n, ok := get_node(ov, target)
	if !ok {
		return nil, false
	}
	for &f in n.facts {
		if f.kind == kind && (kind != .Attribute || f.attr == attr) {
			return &f, true
		}
	}
	return nil, false
}

cache_ancestor_text :: proc(ov: ^Overlay, h: Handle, s: string) -> Error {
	n, ok := get_node(ov, h)
	if !ok || n.state != .Ancestor || n.val.kind != .None {
		return nil
	}
	if len(s) <= INLINE_BUF_CAP {
		store_inline_bytes(n, .String, transmute([]u8)s)
		return nil
	}
	n.val, n.val_inline = {kind = .String, text = strings.clone(s, ov.allocator) or_return}, false
	return nil
}

discard_node :: proc(ov: ^Overlay, h: Handle) {
	if n, ok := get_node(ov, h); ok {
		if n.base != tape.NO_NODE {
			delete_key(&ov.by_base, n.base)
		}
		if h == ov.root {
			ov.root = NO_HANDLE
		}
		free_edit_node(ov, n)
		handle_map.dynamic_remove(&ov.nodes, h)
	}
}

// Moves value/children/delta payload from a detached `src` node (`src.base == tape.NO_NODE`) into `dst`,
// destroys `src`, and preserves `dst.facts` when `len(src.facts) == 0` (otherwise replaces `dst.facts`).
move_node_payload :: proc(ov: ^Overlay, dst, src: Handle) -> Error {
	dn, dok := get_node(ov, dst)
	sn, sok := get_node(ov, src)
	if !dok || !sok {
		return refuse(.Bad_Handle, "invalid overlay handle")
	}
	if dst == src {
		return nil
	}
	if sn.base != tape.NO_NODE {
		return refuse(.Bad_Handle, "move_node_payload requires a detached source node")
	}
	prepare_replace_target(ov, dn)
	dn.state, dn.base_ref, dn.delta = sn.state, sn.base_ref, sn.delta
	if sn.val.kind == .Array {
		dn.elems = sn.elems
	} else if sn.val.kind == .Object {
		dn.members = sn.members
	}
	if sn.val_inline {
		store_inline_bytes(dn, sn.val.kind, sn.val.raw if sn.val.kind == .Bytes else transmute([]u8)sn.val.text)
	} else {
		dn.val, dn.val_inline = sn.val, false
	}
	link_children_parent(ov, dst, dn)
	if len(sn.facts) > 0 {
		for &f in dn.facts {
			free_fact_override(ov, &f)
		}
		delete(dn.facts)
		dn.facts, sn.facts = sn.facts, {}
	} else {
		delete(sn.facts)
		sn.facts = {}
	}
	sn^ = {handle = sn.handle, base = tape.NO_NODE, base_ref = tape.NO_NODE, parent = sn.parent, state = .Ancestor}
	handle_map.dynamic_remove(&ov.nodes, src)
	mark_edited(ov, dst)
	return nil
}

@(require_results)
clone_overlay :: proc(src: ^Overlay, remap_handles: []Handle, allocator: runtime.Allocator) -> (dst: Overlay, err: Error) {
	if src == nil || src.base == nil {
		return {}, refuse(.No_Document, "overlay has no document")
	}
	out: Overlay
	init(&out, src.base, allocator, src.index) or_return
	defer if err != nil {
		destroy(&out)
	}
	remap := make(map[Handle]Handle, max(8, xar.len(src.nodes.items)), allocator) or_return
	defer delete(remap)
	if len(src.by_base) > 0 {
		reserve_map(&out.by_base, len(src.by_base)) or_return
	}

	it1 := handle_map.dynamic_iterator_make(&src.nodes)
	for sn, _ in handle_map.dynamic_iterate(&it1) {
		nh := handle_map.dynamic_add(&out.nodes, Edit_Node{
			base      = sn.base,
			base_ref  = sn.base_ref,
			state     = sn.state,
			has_edits = sn.has_edits,
		}) or_return
		if _, merr := map_insert(&remap, sn.handle, nh); merr != nil {
			return {}, merr
		}
	}
	it2 := handle_map.dynamic_iterator_make(&src.nodes)
	for sn, _ in handle_map.dynamic_iterate(&it2) {
		dn, dok := get_node(&out, remap[sn.handle] or_else NO_HANDLE)
		if !dok {
			return {}, refuse(.Bad_Handle, "cloned overlay handle missing")
		}
		if sn.parent != NO_HANDLE {
			dn.parent = remap[sn.parent] or_else NO_HANDLE
		}
		if sn.val_inline {
			store_inline_bytes(dn, sn.val.kind, sn.val.raw if sn.val.kind == .Bytes else transmute([]u8)sn.val.text)
		} else if sn.val.kind != .None {
			dn.val = clone_value(&out, sn.val) or_return
		}
		if sn.val.kind == .Array {
			for eh in sn.elems {
				ov_append(&out, &dn.elems, remap[eh] or_else NO_HANDLE, len(sn.elems)) or_return
			}
		} else if sn.val.kind == .Object {
			for m in sn.members {
				ov_append_entry(&out, &dn.members, m.key, remap[m.value] or_else NO_HANDLE, len(sn.members)) or_return
			}
		}
		if sd := sn.delta; sd != nil {
			dd := ensure_delta(&out, dn) or_return
			for dk in sd.deleted_keys {
				ov_append_str(&out, &dd.deleted_keys, dk, len(sd.deleted_keys)) or_return
			}
			for ins in sd.inserted_members {
				ov_append_member_ins(&out, &dd.inserted_members, ins.at, ins.key, remap[ins.value] or_else NO_HANDLE, len(sd.inserted_members)) or_return
			}
			for r in sd.renamed_members {
				ov_append_rename(&out, &dd.renamed_members, r.old_key, r.new_key, r.base_idx, len(sd.renamed_members)) or_return
			}
			for di in sd.deleted_indices {
				ov_append(&out, &dd.deleted_indices, di, len(sd.deleted_indices)) or_return
			}
			for ie in sd.inserted_elems {
				ov_append(&out, &dd.inserted_elems, Array_Insert{ie.at, remap[ie.value] or_else NO_HANDLE}, len(sd.inserted_elems)) or_return
			}
			if len(sd.order) > 0 {
				dd.order = make([dynamic]u32, len(sd.order), allocator) or_return
				copy(dd.order[:], sd.order[:])
			}
			dd.has_positional_insert = sd.has_positional_insert
		}
		for f in sn.facts {
			fo := make_fact_override(&out, f) or_return
			if aerr := ov_append(&out, &dn.facts, fo, len(sn.facts)); aerr != nil {
				free_fact_override(&out, &fo)
				return {}, aerr
			}
		}
	}

	out.root = remap[src.root] or_else NO_HANDLE
	for bn, h in src.by_base {
		if nh, ok := remap[h]; ok {
			if _, merr := map_insert(&out.by_base, bn, nh); merr != nil {
				return {}, merr
			}
		}
	}
	if src.parents != nil {
		out.parents = alloc_exact_slice(src.parents, allocator) or_return
	}
	out.present, out.dirty, out.unlinked_parents, out.has_structural, out.has_preserved_facts = src.present, src.dirty, src.unlinked_parents, src.has_structural, src.has_preserved_facts
	for &rh in remap_handles {
		if nh, ok := remap[rh]; ok {
			rh = nh
		}
	}
	return out, nil
}
