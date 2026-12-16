package ops_diff

import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"

// Fact diffing (comments, tags, anchors, attributes) when `Options.facts` is enabled and either document holds a given
// `tape.Fact_Kind`.

@(private = "file", rodata)
FACT_KINDS := [?]tape.Fact_Kind{.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Tag_Number, .Anchor, .Attribute}

@(private = "file")
DIFF_FACT_MASK :: tape.Facts{.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Tag_Number, .Anchor, .Attribute}

// Fact kinds at least one document holds in `present`.
@(private, require_results)
init_facts :: proc "contextless" (a, b: ^tape.Document) -> tape.Facts {
	return DIFF_FACT_MASK & (a.present | b.present)
}

// Whether neither subtree holds any active fact (nor a document flagged `.Dates` a date tag), so equal subtrees have
// no fact changes to report.
@(private, require_results)
quiet :: proc "contextless" (d: ^Differ, a, b: Val) -> bool {
	if d.active_facts == {} || (d.docs[0] == d.docs[1] && len(a.group) == 0 && len(b.group) == 0 && a.node == b.node) {
		return true
	}
	check_spelled := .Tag in d.active_facts
	for v, side in ([2]Val{a, b}) {
		doc := d.docs[side]
		if doc.present & d.active_facts == {} {
			continue
		}
		if check_spelled && .Tag in doc.present && .Dates in doc.flags {
			return false
		}
		if len(v.group) > 0 {
			for n in v.group {
				if subtree_has_facts(doc, n) {
					return false
				}
			}
		} else if subtree_has_facts(doc, v.node) {
			return false
		}
	}
	return true
}

// Invariant: `at` is a valid index in `doc.nodes`; `0 <= mid < len(doc.facts)` throughout the search.
@(private = "file", require_results)
subtree_has_facts :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool #no_bounds_check {
	if len(doc.facts) == 0 {
		return false
	}
	end := tape.node_after(doc, at)
	lo, hi := 0, len(doc.facts)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if doc.facts[mid].node < at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo < len(doc.facts) && doc.facts[lo].node < end
}

@(private = "file", cold, require_results)
attrs_pair_equal_slow :: #force_no_inline proc(d: ^Differ, da, db: ^tape.Document, kta, vta, ktb, vtb: tape.Token) -> bool {
	kba, vba, kbb, vbb: [256]u8 = ---, ---, ---, ---
	ksa, _, okka := read_token_text(da, kta, kba[:], d.scratch)
	vsa, _, okva := read_token_text(da, vta, vba[:], d.scratch)
	ksb, _, okkb := read_token_text(db, ktb, kbb[:], d.scratch)
	vsb, _, okvb := read_token_text(db, vtb, vbb[:], d.scratch)
	return okka && okva && okkb && okvb && ksa == ksb && vsa == vsb
}

// Fast check for when two nodes hold identical `.Attribute` facts in the same order, avoiding `"k=v"` scratch
// allocations and sorting on unchanged elements. Any mismatch or reordering falls back to `fact_texts`.
@(private = "file", require_results)
attrs_equal_ordered :: proc(d: ^Differ, da, db: ^tape.Document, fa, fb: []tape.Fact) -> bool #no_bounds_check {
	plain_docs := (.Held not_in da.flags) && (.Held not_in db.flags)
	ia, ib := 0, 0
	for {
		for ia < len(fa) && fa[ia].kind != .Attribute {
			ia += 1
		}
		for ib < len(fb) && fb[ib].kind != .Attribute {
			ib += 1
		}
		if ia == len(fa) || ib == len(fb) {
			return ia == len(fa) && ib == len(fb)
		}
		kta, vta := tape.attribute(da, fa[ia])
		ktb, vtb := tape.attribute(db, fb[ib])
		ia, ib = ia + 1, ib + 1
		if plain_docs && (kta.spelling | ktb.spelling | vta.spelling | vtb.spelling) & tape.SPELLING_DECODE == 0 {
			if kta.n != ktb.n || vta.n != vtb.n {
				return false
			}
			if string(da.src[kta.lo:][:kta.n]) != string(db.src[ktb.lo:][:ktb.n]) ||
				string(da.src[vta.lo:][:vta.n]) != string(db.src[vtb.lo:][:vtb.n]) {
				return false
			}
			continue
		}
		if !attrs_pair_equal_slow(d, da, db, kta, vta, ktb, vtb) {
			return false
		}
	}
}

// Reports each active `tape.Fact_Kind` whose values differ on nodes `a` and `b`.
@(private, cold, require_results)
diff_facts :: #force_no_inline proc(d: ^Differ, a, b: tape.Node_Index) -> Error {
	da, db := d.docs[0], d.docs[1]
	check_spelled := .Tag in d.active_facts && ((.Tag in da.present && .Dates in da.flags) || (.Tag in db.present && .Dates in db.flags))
	fa := tape.facts_of(da, a) if len(da.facts) > 0 else nil
	fb := tape.facts_of(db, b) if len(db.facts) > 0 else nil
	if len(fa) == 0 && len(fb) == 0 && !check_spelled {
		return nil
	}
	kinds_here: tape.Facts
	for f in fa {
		kinds_here += {f.kind}
	}
	for f in fb {
		kinds_here += {f.kind}
	}
	if check_spelled {
		kinds_here += {.Tag}
	}
	kinds_here &= d.active_facts
	if kinds_here == {} {
		return nil
	}
	old_buf, new_buf: [8]string = ---, ---
	for kind in FACT_KINDS {
		if kind not_in kinds_here {
			continue
		}
		if kind == .Attribute && attrs_equal_ordered(d, da, db, fa, fb) {
			continue
		}
		if d.scratch_gate.refused {
			return .Out_Of_Memory
		}
		old_texts := fact_texts(d, da, a, fa, kind, old_buf[:]) or_return
		new_texts := fact_texts(d, db, b, fb, kind, new_buf[:]) or_return
		if !slice.equal(old_texts, new_texts) {
			if d.opts.max_changes > 0 && len(d.changes) >= d.opts.max_changes {
				d.truncated = true
				return nil
			}
			old_joined := strings.join(old_texts, "\n", d.allocator) or_return
			new_joined := strings.join(new_texts, "\n", d.allocator) or_return
			emit(d, {
				op        = .Fact,
				old_node  = a,
				new_node  = b,
				old_text  = old_joined,
				new_text  = new_joined,
				fact_kind = kind,
			}) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
push_fact_text :: #force_inline proc(d: ^Differ, buf: []string, n: ^int, spill: ^[dynamic]string, s: string) -> Error {
	if len(spill) > 0 {
		append(spill, s) or_return
		return nil
	}
	if n^ < len(buf) {
		buf[n^] = s
		n^ += 1
		return nil
	}
	spill^ = make([dynamic]string, len(buf), len(buf) * 2, d.scratch) or_return
	copy(spill^[:], buf)
	append(spill, s) or_return
	return nil
}

@(private = "file", require_results)
fact_texts :: proc(
	d: ^Differ,
	doc: ^tape.Document,
	at: tape.Node_Index,
	facts: []tape.Fact,
	kind: tape.Fact_Kind,
	buf: []string,
) -> (res: []string, err: Error) {
	n := 0
	spill: [dynamic]string
	#partial switch kind {
	case .Comment, .Comment_Inline, .Comment_Foot:
		for f in facts {
			if f.kind != kind {
				continue
			}
			body := string(tape.fact_body(doc, f))
			// Strip one delimiter-adjacent space so `/* x */` and `# x` normalize to `"x"`.
			if tape.fact_lead(f.spelling) > 0 && len(body) > 0 && body[0] == ' ' {
				body = body[1:]
			}
			if tape.fact_tail(f.spelling) > 0 && len(body) > 0 && body[len(body) - 1] == ' ' {
				body = body[:len(body) - 1]
			}
			push_fact_text(d, buf, &n, &spill, body) or_return
		}
		return spill[:] if len(spill) > 0 else buf[:n], nil
	case .Tag_Number:
		nbuf: [24]u8 = ---
		for f in facts {
			num, ok := tape.fact_number(doc, f)
			if !ok {
				continue
			}
			s: string
			#partial switch num.kind {
			case .Int:
				s = strconv.write_int(nbuf[:], i64(num.bits), 10)
			case .Uint:
				s = strconv.write_uint(nbuf[:], num.bits, 10)
			}
			if len(s) > 0 {
				cloned := strings.clone(s, d.scratch) or_return
				push_fact_text(d, buf, &n, &spill, cloned) or_return
			}
		}
		return spill[:] if len(spill) > 0 else buf[:n], nil
	case .Tag:
		for f in facts {
			if f.kind == .Tag {
				push_fact_text(d, buf, &n, &spill, string(tape.fact_body(doc, f))) or_return
			}
		}
		if n == 0 && len(spill) == 0 {
			if date := tape.date_kind(doc, at); date != .None {
				push_fact_text(d, buf, &n, &spill, tape.DATE_NAMES[date]) or_return
			}
		}
		return spill[:] if len(spill) > 0 else buf[:n], nil
	case .Anchor:
		for f in facts {
			if f.kind == .Anchor {
				push_fact_text(d, buf, &n, &spill, string(tape.fact_body(doc, f))) or_return
			}
		}
		return spill[:] if len(spill) > 0 else buf[:n], nil
	case .Attribute:
		kb, vb: [256]u8 = ---, ---
		for f in facts {
			if f.kind != .Attribute {
				continue
			}
			kt, vt := tape.attribute(doc, f)
			ks, _, okk := read_token_text(doc, kt, kb[:], d.scratch)
			vs, _, okv := read_token_text(doc, vt, vb[:], d.scratch)
			if d.scratch_gate.refused {
				return nil, .Out_Of_Memory
			}
			if okk && okv {
				pair := strings.concatenate({ks, "=", vs}, d.scratch) or_return
				push_fact_text(d, buf, &n, &spill, pair) or_return
			}
		}
		out := spill[:] if len(spill) > 0 else buf[:n]
		if len(out) > 1 {
			base_sort.ordered(out)
		}
		return out, nil
	}
	return nil, nil
}
