package yaml

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Document writer directives, properties (tags/anchors/aliases/timestamps), validation, sorted/direct member iteration,
// and block/flow comments over `Layout`.

@(private = "file")
put_directive_line :: proc(l: ^Layout, body: string) {
	if len(body) > 5 && body[:5] == "%YAML" && (body[5] == ' ' || body[5] == '\t') {
		put_str(l.out, "%YAML 1.1\n" if l.dialect == .Yaml_1_1 else "%YAML 1.2\n")
		return
	}
	put_str(l.out, body)
	write.put_byte(l.out, '\n')
}

@(private)
put_directives :: proc(l: ^Layout) -> (start, explicit: bool) {
	if !l.tagged { return false, false }
	for f in tape.facts_of(l.w.doc, tape.ROOT) {
		if f.kind != .Directive { continue }
		body := string(tape.span_bytes(l.w.doc, f.lo, f.n))
		if l.own {
			if len(body) > 0 && body[0] == '.' { explicit = true }
			if len(body) > 0 && body[0] == '%' { put_directive_line(l, body) }
			start ||= len(body) > 0 && body[0] != '.'
			continue
		}
		if body == "..." { explicit = true; continue }
		if body == "---" { start = true; continue }
		if yaml_directive_valid(body) {
			put_directive_line(l, body)
			start = true
		} else {
			l.skipped += {.Directive}
		}
	}
	if start { put_str(l.out, "---") }
	return start, explicit
}

@(private)
props_of :: #force_inline proc(l: ^Layout, node: tape.Node_Index) -> (pr: Properties, ok: bool) {
	if !l.tagged { return {}, true }
	return props_read(l, node)
}

@(private = "file")
bare_ts_11 :: #force_inline proc(l: ^Layout, node: tape.Node_Index, s: string) -> bool {
	if l.dialect != .Yaml_1_1 || bytes.index_byte(transmute([]u8)s, '\t') >= 0 { return false }
	st := kept_style(l, node)
	return st == .None || st == .Plain
}

@(private = "file")
apply_ts :: #force_inline proc(l: ^Layout, node: tape.Node_Index, s: string, pr: ^Properties, tag: string) {
	if bare_ts_11(l, node, s) {
		pr.spelled = true
	} else {
		pr.tag, pr.spelled = tag, true
	}
}

@(private = "file")
props_read :: proc(l: ^Layout, node: tape.Node_Index) -> (pr: Properties, ok: bool) {
	doc := l.w.doc
	dated := false
	if dk := tape.date_kind(doc, node); dk != .None {
		if l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain {
			s := write.text_of(&l.w, node) or_return
			if dt := timestamp_tag_for(s, dk); dt != "" {
				apply_ts(l, node, s, &pr, dt)
				dated = true
			}
		}
		if !dated { l.skipped += {.Tag} }
	}
	for f in tape.facts_of(doc, node) {
		body := tape.span_bytes(doc, f.lo, f.n)
		#partial switch f.kind {
		case .Tag:
			if pr.tag != "" {
				if !l.own { l.skipped += {.Tag} }
				continue
			}
			if l.own {
				pr.tag = string(body)
				continue
			}
			if len(body) > 0 && (l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain) {
				s := write.text_of(&l.w, node) or_return
				if dt := timestamp_tag_for(s, tape.date_kind_from_tag(string(body), true)); dt != "" {
					apply_ts(l, node, s, &pr, dt)
					continue
				}
			}
			if yaml_tag_valid(doc, body) { pr.tag = string(body) } else { l.skipped += {.Tag} }
		case .Tag_Number:
			num, fok := tape.fact_number(doc, f)
			if !fok {
				l.skipped += {.Tag_Number}
				continue
			}
			if dated && num.kind == .Int && i64(num.bits) == -1 {
				continue
			}
			if pr.tag != "" || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) {
				l.skipped += {.Tag_Number}
				continue
			}
			switch num.bits {
			case 0:
				if l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain {
					s := write.text_of(&l.w, node) or_return
					if _, _, dt_ok := spell.date_time_utc(s); dt_ok && timestamp_kind(s) == .Datetime {
						apply_ts(l, node, s, &pr, "!!timestamp")
						continue
					}
				}
			case 1004:
				if l.w.nodes[node].kind == .String || l.w.nodes[node].kind == .Plain {
					s := write.text_of(&l.w, node) or_return
					if timestamp_kind(s) == .Local_Date && spell.is_full_date(s) {
						apply_ts(l, node, s, &pr, "!!timestamp")
						continue
					}
				}
			case 1:
				if l.w.nodes[node].kind == .Number {
					if nv, nok := tape.node_number(doc, node); nok {
						if sec, nsec, eok := spell.epoch_to_sec_nsec(nv); eok {
							if n, fok2 := spell.put_rfc3339_utc_sec(l.epoch_ts[:], sec, nsec); fok2 {
								if l.dialect == .Yaml_1_1 {
									pr.spelled, pr.epoch_ts_len = true, u8(n)
								} else {
									pr.tag, pr.spelled, pr.epoch_ts_len = "!!timestamp", true, u8(n)
								}
								continue
							}
						}
					}
				}
			}
			l.skipped += {.Tag_Number}
		case .Anchor:
			name := string(body[1:]) if len(body) > 0 && body[0] == '&' else string(body)
			if pr.anchor == "" && (l.own || anchor_name_valid(name)) {
				pr.anchor = name
			} else if !l.own {
				l.skipped += {.Anchor}
			}
		case .Alias:
			name := string(body[1:]) if len(body) > 0 && body[0] == '*' else string(body)
			if pr.alias == "" && (l.own || anchor_name_valid(name)) {
				pr.alias = name
			} else if !l.own {
				l.skipped += {.Alias}
			}
		case .Directive:
			if node != tape.ROOT || l.opts.node != tape.ROOT {
				l.skipped += {.Directive}
			}
		}
	}
	return pr, true
}

@(private = "file")
non_ascii_yaml_printable :: proc "contextless" (s: string) -> bool #no_bounds_check {
	for i := 0; i < len(s); {
		if s[i] < 0x80 {
			i += 1
			continue
		}
		r, w := utf8.decode_rune_in_string(s[i:])
		if (r == utf8.RUNE_ERROR && w <= 1) || !(printable(r) || r == 0x85) {
			return false
		}
		i += w
	}
	return true
}

@(private = "file")
yaml_text_valid :: proc "contextless" (b: []u8, allow_breaks: bool) -> bool #no_bounds_check {
	high: u8 = 0
	for c in b {
		high |= c
		if (c < 0x20 && c != '\t' && (!allow_breaks || (c != '\n' && c != '\r'))) || c == 0x7f { return false }
	}
	return high < 0x80 || non_ascii_yaml_printable(string(b))
}

@(private = "file")
yaml_directive_valid :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) < 2 || s[0] != '%' || s[1] <= ' ' || s[1] == 0x7f { return false }
	return yaml_text_valid(transmute([]u8)s, false)
}

@(private = "file")
tag_handle_declared :: proc "contextless" (doc: ^tape.Document, handle: string) -> bool {
	for f in tape.facts_of(doc, tape.ROOT) {
		if f.kind != .Directive { continue }
		body := string(tape.span_bytes(doc, f.lo, f.n))
		if len(body) < 4 || body[:4] != "%TAG" { continue }
		i := 4
		if i >= len(body) || (body[i] != ' ' && body[i] != '\t') { continue }
		for i < len(body) && (body[i] == ' ' || body[i] == '\t') { i += 1 }
		lo := i
		for i < len(body) && body[i] != ' ' && body[i] != '\t' { i += 1 }
		if body[lo:i] == handle { return true }
	}
	return false
}

@(private = "file")
yaml_tag_valid :: proc "contextless" (doc: ^tape.Document, b: []u8) -> bool #no_bounds_check {
	if len(b) == 0 || b[0] != '!' { return false }
	end, bang, _, bad := scan_tag_span(b, false)
	if bad || end != u64(len(b)) { return false }
	return bang <= 1 || tag_handle_declared(doc, string(b[:bang + 1]))
}

@(private = "file")
anchor_name_valid :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) == 0 { return false }
	for i := 0; i < len(s); {
		c := s[i]
		if c < 0x80 {
			if c <= ' ' || c == 0x7f || is_flow_indicator(c) { return false }
			i += 1
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if (r == utf8.RUNE_ERROR && w <= 1) || !printable(r) { return false }
			i += w
		}
	}
	return true
}

@(private = "file")
timestamp_tag_for :: proc "contextless" (text: string, dk: tape.Date_Kind) -> string {
	return "!!timestamp" if dk != .None && timestamp_kind(text) == dk else ""
}

@(private)
put_token :: proc(l: ^Layout, space: ^bool, text: string) {
	if space^ { write.put_byte(l.out, ' ') }
	put_str(l.out, text)
	space^ = true
}

@(private)
put_props :: proc(l: ^Layout, space: ^bool, pr: Properties) -> bool {
	if pr.tag != "" { put_token(l, space, pr.tag) }
	if pr.anchor != "" {
		put_token(l, space, "&")
		put_str(l.out, pr.anchor)
		if _, err := map_insert(&l.defined, pr.anchor, struct{}{}); err != nil { l.w.err = err; return false }
	}
	return true
}

@(private)
release_members :: proc(l: ^Layout, lo: int) {
	for m in l.members[lo:] { if m.owned && len(m.name) > 0 { delete(m.name, l.members.allocator) } }
	resize(&l.members, lo)
}

@(private)
members_of :: proc(l: ^Layout, node: tape.Node_Index) -> (m: Members, ok: bool) {
	if !l.sort {
		if !write.tree_tables(&l.w) && l.w.nodes[node].spelling & tape.CONTAINER_PARTIAL == 0 {
			return Members{direct = true, Direct = {c = {container = node, next = node + 1}, scalar = true}}, true
		}
		c := yaml_children(l, node) or_return
		return Members{direct = true, Direct = {c = c}}, true
	}
	c := yaml_children(l, node) or_return
	defer tape.destroy_children(&c)
	lo := len(l.members)
	for {
		key, val, p := tape.next_child(l.w.reader, &c, .Group)
		if p != .Found { break }
		name: string
		owned := false
		if key == tape.NO_NODE {
			if c.keys_n == 0 {
				release_members(l, lo)
				return {}, refuse(l, node, .No_Spelling)
			}
			raw_name, tok := write.text_of_token(&l.w, tape.cell_key(l.w.reader, c))
			if !tok { release_members(l, lo); return {}, false }
			err: runtime.Allocator_Error
			name, err = strings.clone(raw_name, l.members.allocator)
			if err != nil { l.w.err = err; release_members(l, lo); return {}, false }
			owned = true
		} else {
			if l.w.nodes[key].kind > .Plain {
				release_members(l, lo)
				return {}, refuse(l, key, .No_Spelling)
			}
			kn := l.w.nodes[key]
			if c.keys_n == 0 && (kn.kind == .String || kn.kind == .Plain) && kn.spelling & tape.SPELLING_DECODE == 0 {
				name = string(tape.span_bytes(l.w.doc, kn.lo, kn.n))
			} else {
				raw_name, tok := write.text_of(&l.w, key)
				if !tok { release_members(l, lo); return {}, false }
				err: runtime.Allocator_Error
				name, err = strings.clone(raw_name, l.members.allocator)
				if err != nil { l.w.err = err; release_members(l, lo); return {}, false }
				owned = true
			}
		}
		if _, aerr := append(&l.members, Member{key, val, name, owned}); aerr != nil {
			if owned { delete(name, l.members.allocator) }
			l.w.err = aerr; release_members(l, lo); return {}, false
		}
	}
	hi := len(l.members)
	base_sort.stable_by(l.members[lo:hi], proc(a, b: Member) -> bool { return a.name < b.name })
	return Members{direct = false, Sorted = {lo = lo, hi = hi, at = lo}}, true
}

@(private)
members_next :: proc(l: ^Layout, o: ^Put_Open) -> (Member, bool) {
	mem := &o.members
	if mem.direct {
		if mem.Direct.scalar {
			k := mem.Direct.c.next
			if k >= o.node + tape.Node_Index(l.w.nodes[o.node].n) { return {}, false }
			val := tape.node_after(l.w.doc, k)
			mem.Direct.c.next = tape.node_after(l.w.doc, val)
			return {key = k, value = val}, true
		}
		key, val, p := tape.next_child(l.w.reader, &mem.Direct.c, .Group)
		if p != .Found { return {}, false }
		if key == tape.NO_NODE {
			if mem.Direct.c.keys_n == 0 { _ = refuse(l, val, .No_Spelling); return {}, false }
			l.cell_key = tape.cell_key(l.w.reader, mem.Direct.c)
			l.cell_at = val
			l.cell_named = false
			return {key = tape.NO_NODE, value = val}, true
		}
		return {key = key, value = val}, true
	}
	if mem.Sorted.at >= mem.Sorted.hi { release_members(l, mem.Sorted.lo); return {}, false }
	item := l.members[mem.Sorted.at]
	mem.Sorted.at += 1
	if intrinsics.expect(item.key == tape.NO_NODE, false) {
		l.cell_name = item.name
		l.cell_at = item.value
		l.cell_named = true
	}
	return item, true
}

@(private = "file")
comment_valid :: proc "contextless" (body: []u8) -> bool #no_bounds_check {
	return yaml_text_valid(body, true)
}

@(private)
put_comments :: proc(l: ^Layout, node: tape.Node_Index, kind: tape.Fact_Kind, ind: int) {
	if !l.commented { return }
	for f in tape.facts_of(l.w.doc, node) {
		if f.kind != kind { continue }
		body, _ := write.comment_body(l.w.doc, f)
		if !comment_valid(body) { l.skipped += {kind}; continue }
		if len(body) == 0 { put_spaces(l.out, ind); put_str(l.out, "#\n"); continue }
		for rem := body; len(rem) > 0; {
			line, rest, more := write.next_comment_line(rem)
			put_spaces(l.out, ind); write.put_byte(l.out, '#'); write.put(l.out, line); write.put_byte(l.out, '\n')
			if !more { break }
			rem = rest
		}
	}
}

@(private)
put_inline_comment :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	if !l.commented { return false }
	if !l.pretty {
		if has_fact(l, node, .Comment_Inline) { l.skipped += {.Comment_Inline} }
		return false
	}
	return emit_inline_comments(l, node)
}

@(private = "file")
emit_inline_comments :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	wrote := false
	for f in tape.facts_of(l.w.doc, node) {
		if f.kind != .Comment_Inline { continue }
		body, _ := write.comment_body(l.w.doc, f)
		if !comment_valid(body) { l.skipped += {.Comment_Inline}; continue }
		put_str(l.out, " #" if !wrote else " ")
		for c in body { write.put_byte(l.out, ' ' if c == '\n' || c == '\r' else c) }
		wrote = true
	}
	return wrote
}

@(private)
put_flow_comments :: proc(l: ^Layout, node: tape.Node_Index, kind: tape.Fact_Kind) {
	if !l.commented || l.pretty || !has_fact(l, node, kind) { return }
	if l.out.cursor > 0 && l.out.buf[l.out.cursor - 1] == ' ' { l.out.cursor -= 1 }
	if l.out.cursor > 0 && l.out.buf[l.out.cursor - 1] != '\n' { write.put_byte(l.out, '\n') }
	put_comments(l, node, kind, 0)
}

@(private)
put_flow_inline :: proc(l: ^Layout, node: tape.Node_Index) {
	if l.commented && !l.pretty && emit_inline_comments(l, node) { write.put_byte(l.out, '\n') }
}

@(private, cold)
skip_foreign_key_facts :: #force_no_inline proc(l: ^Layout, key: tape.Node_Index) {
	if key == tape.NO_NODE { return }
	for f in tape.facts_of(l.w.doc, key) {
		if f.kind != .Style { l.skipped += {f.kind} }
	}
}

@(private)
first_headed :: proc(l: ^Layout, node: tape.Node_Index) -> bool {
	if !l.commented { return false }
	if l.w.nodes[node].kind == .Object {
		if !write.tree_tables(&l.w) {
			k := node + 1
			if k >= tape.Node_Index(len(l.w.doc.nodes)) { return false }
			return has_fact(l, tape.node_after(l.w.doc, k), .Comment)
		}
		c, ok := yaml_children(l, node)
		if !ok { return false }
		defer tape.destroy_children(&c)
		_, first, p := tape.next_child(l.w.reader, &c, .Group)
		return p == .Found && has_fact(l, first, .Comment)
	}
	return node + 1 < tape.Node_Index(len(l.w.doc.nodes)) && has_fact(l, node + 1, .Comment)
}

@(private)
has_fact :: proc(l: ^Layout, node: tape.Node_Index, kind: tape.Fact_Kind) -> bool {
	if !l.commented { return false }
	for f in tape.facts_of(l.w.doc, node) { if f.kind == kind { return true } }
	return false
}

@(private)
put_empty_foot :: proc(l: ^Layout, node: tape.Node_Index, object: bool, ind: int) {
	put_str(l.out, "{\n" if object else "[\n")
	put_comments(l, node, .Comment_Foot, ind)
	put_spaces(l.out, ind)
	write.put_byte(l.out, '}' if object else ']')
	put_inline_comment(l, node)
	put_line_end(l)
}
