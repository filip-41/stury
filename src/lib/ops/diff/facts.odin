package ops_diff

import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"

// Fact diffing (comments, tags, anchors, attributes) when `Options.facts` is enabled and either document holds a given
// `tape.Fact_Kind`.

@(private = "file")
DIFF_FACT_MASK :: tape.Facts{.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Tag_Number, .Anchor, .Attribute}

// Fact kinds at least one document holds in `present` (plus `.Tag` when either doc carries `.Dates`).
@(private, require_results)
init_facts :: proc "contextless" (a, b: ^tape.Document) -> tape.Facts {
	active := DIFF_FACT_MASK & (a.present | b.present)
	if .Dates in (a.flags | b.flags) {
		active += {.Tag}
	}
	return active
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
		if check_spelled && .Dates in doc.flags {
			return false
		}
		if doc.present & d.active_facts == {} {
			continue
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
	lo := tape.facts_from(doc.facts, at)
	return lo < len(doc.facts) && doc.facts[lo].node < end
}

// Fast check for when two nodes hold identical `.Attribute` facts in the same order, avoiding allocations
// and sorting on unchanged elements. Any mismatch or reordering falls back to `diff_attrs`.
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
		if !strings_equal_slow(d, kta, ktb, 0, 1) || !strings_equal_slow(d, vta, vtb, 0, 1) {
			return false
		}
	}
}

// Reports each active `tape.Fact_Kind` whose values differ on nodes `a` and `b`.
@(private, cold, require_results)
diff_facts :: #force_no_inline proc(d: ^Differ, a, b: tape.Node_Index) -> Error {
	da, db := d.docs[0], d.docs[1]
	check_spelled := .Tag in d.active_facts && (.Dates in (da.flags | db.flags))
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
	for kind in tape.Fact_Kind {
		if kind not_in kinds_here {
			continue
		}
		if kind == .Attribute && attrs_equal_ordered(d, da, db, fa, fb) {
			continue
		}
		if d.scratch_gate.refused {
			return .Out_Of_Memory
		}
		old_texts, old_eq := fact_texts(d, da, a, fa, kind, old_buf[:]) or_return
		new_texts, new_eq := fact_texts(d, db, b, fb, kind, new_buf[:]) or_return
		same := slice.equal(old_texts, new_texts)
		if same && kind == .Attribute && (old_eq || new_eq) {
			same = attr_pairs_equal(d, da, db, fa, fb) or_return
		}
		if !same {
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

@(private = "file", cold, require_results)
for_each_attr :: proc(d: ^Differ, doc: ^tape.Document, facts: []tape.Fact, $CLONE_ALIASED: bool, ctx: ^$C, $step: proc(d: ^Differ, ks, vs: string, ctx: ^C) -> Error) -> Error {
	kb, vb: [256]u8 = ---, ---
	for f in facts {
		if f.kind != .Attribute { continue }
		kt, vt := tape.attribute(doc, f)
		ks, ko, okk := read_token_text(doc, kt, kb[:], d.scratch)
		vs, vo, okv := read_token_text(doc, vt, vb[:], d.scratch)
		if d.scratch_gate.refused { return .Out_Of_Memory }
		if okk && okv {
			when CLONE_ALIASED {
				if ko == nil && tape.aliases_buf(ks, kb[:]) { ks = strings.clone(ks, d.scratch) or_return }
				if vo == nil && tape.aliases_buf(vs, vb[:]) { vs = strings.clone(vs, d.scratch) or_return }
			} else {
				_, _ = ko, vo
			}
			step(d, ks, vs, ctx) or_return
		}
	}
	return nil
}

// Cold delimiter-safe comparison for `.Attribute` sets when a key contains `'='` (e.g. `("a=b","c")` vs `("a","b=c")`).
@(private = "file", cold, require_results)
attr_pairs_equal :: #force_no_inline proc(d: ^Differ, da, db: ^tape.Document, fa, fb: []tape.Fact) -> (eq: bool, err: Error) {
	read_pairs :: proc(d: ^Differ, doc: ^tape.Document, facts: []tape.Fact) -> (out: [][2]string, err: Error) {
		ps: [dynamic][2]string
		ps.allocator = d.scratch
		for_each_attr(d, doc, facts, true, &ps, proc(_: ^Differ, ks, vs: string, out: ^[dynamic][2]string) -> Error {
			append(out, [2]string{ks, vs}) or_return
			return nil
		}) or_return
		if len(ps) > 1 {
			base_sort.by(ps[:], proc(x, y: [2]string) -> bool {
				return x[0] < y[0] || (x[0] == y[0] && x[1] < y[1])
			})
		}
		return ps[:], nil
	}
	pa := read_pairs(d, da, fa) or_return
	pb := read_pairs(d, db, fb) or_return
	return slice.equal(pa, pb), nil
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
) -> (res: []string, saw_eq: bool, err: Error) {
	n := 0
	spill: [dynamic]string
	#partial switch kind {
	case .Comment, .Comment_Inline, .Comment_Foot:
		for f in facts {
			if f.kind != kind {
				continue
			}
			push_fact_text(d, buf, &n, &spill, tape.comment_text(doc, f)) or_return
		}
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
	case .Tag, .Anchor:
		for f in facts {
			if f.kind == kind {
				push_fact_text(d, buf, &n, &spill, string(tape.fact_body(doc, f))) or_return
			}
		}
		if kind == .Tag && n == 0 && len(spill) == 0 {
			if date := tape.date_kind(doc, at); date != .None {
				push_fact_text(d, buf, &n, &spill, tape.DATE_NAMES[date]) or_return
			}
		}
	case .Attribute:
		Attr_Ctx :: struct {
			buf:    []string,
			n:      ^int,
			spill:  ^[dynamic]string,
			saw_eq: bool,
		}
		ctx := Attr_Ctx{buf = buf, n = &n, spill = &spill}
		for_each_attr(d, doc, facts, false, &ctx, proc(d: ^Differ, ks, vs: string, c: ^Attr_Ctx) -> Error {
			if strings.index_byte(ks, '=') >= 0 {
				c.saw_eq = true
			}
			pair := strings.concatenate({ks, "=", vs}, d.scratch) or_return
			return push_fact_text(d, c.buf, c.n, c.spill, pair)
		}) or_return
		saw_eq = ctx.saw_eq
	}
	out := spill[:] if len(spill) > 0 else buf[:n]
	if kind == .Attribute && len(out) > 1 {
		base_sort.ordered(out)
	}
	return out, saw_eq, nil
}
