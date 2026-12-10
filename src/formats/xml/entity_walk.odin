package xml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Walk-time DTD execution: descending into markup entity replacement texts (`st_halt`), binding hook source windows,
// handing DTD tables to built/scanned documents (`dtd_end`, `dtd_give`), and injecting defaulted attributes (`st_defaults`).

@(private = "file")
apply_run_flags :: #force_inline proc "contextless" (f: ^Frame, r: Run, p, bound: [^]u8) {
	if bound > p { f.flags += {.Seen, .Chars} }
	if r.decode  { f.flags += {.Decode} }
	if r.dtd     { f.flags += {.Dtd} }
}

// `p` is at the reference that ends a text run in the content of the element with `d` open elements, or at the end
// of a replacement text's literal. Descends into the literal of an entity whose replacement holds markup, returns
// from a literal to the text after its reference, or gives the run's fault.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_halt :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	r := w.halt
	t := w.dtd
	if t == nil {
		return run_fault(w, hs, r)
	}
	f := &w.stack[d - 1]
	if r.entity != 0 {
		amp := r.q
		apply_run_flags(f, r, p, amp)
		i := r.entity - 1
		e := t.entities[i]
		use_stored := .Stored in e.flags && .Respelled in e.flags
		when H != hook.No_Hooks {
			if use_stored && w.pause != nil {
				return fault(w, hs, amp, .Bad_Char, .Entity_Respelled)
			}
		}
		name_after, _ := name_end(amp[1:], end)
		if t.depth == t.stack_cap {
			if u64(t.stack_cap) > u64(max(int) / (2 * size_of(Entity_Frame))) {
				return fault(w, hs, amp, NO_MEMORY)
			}
			cap := max(8, 2 * t.stack_cap)
			grown := regrab(t.grab, t.stack, int(t.stack_cap) * size_of(Entity_Frame), int(cap) * size_of(Entity_Frame))
			if grown == nil {
				return fault(w, hs, amp, NO_MEMORY)
			}
			t.stack, t.stack_cap = ([^]Entity_Frame)(grown), cap
		}
		t.stack[t.depth] = {name_after[1:], end, amp, d, f.tag, i, w.in_stored}
		t.depth += 1
		t.flags += {.In_Place}
		lit: [^]u8
		lit_n: u32
		elem_text_lo: u64
		if use_stored {
			if !t.used_stored {
				t.used_stored = true
				t.stored_base = u64(len(t.src))
			}
			lit = raw_data(t.bytes)[e.text_lo:]
			lit_n = e.text_n
			elem_text_lo = t.stored_base + e.text_lo
		} else {
			lit = w.subset[e.lit_lo - t.subset_lo:] if w.subset != nil else w.base[e.lit_lo:]
			lit_n = e.lit_n
			elem_text_lo = e.lit_lo
		}
		if .Element in e.flags {
			// The element's `Object` opens before its first child, whose start would deepen the walk, does.
			if d >= w.depth {
				if kind := deepen(w, &hs, amp); kind != .None {
					return fault(w, hs, amp, kind)
				}
			}
			if res, done := open_content(w, on, &hs, f, d, amp); done {
				return res
			}
			f.text_lo = elem_text_lo
		} else {
			f.flags += {.Decode, .Dtd}
		}
		w.in_stored = use_stored
		when LAX {
			if w.subset != nil {
				w.in_subset = !use_stored
			}
		}
		dtd_bind_hook_src(w, t)
		return #must_tail st_content(lit, lit[lit_n:], d, w, hs.a, hs.b, hs.c, on)
	}
	if r.kind == .Truncated && r.q == end && t.depth > 0 {
		fr := t.stack[t.depth - 1]
		if d != fr.depth || f.tag != fr.tag {
			w.in_stored = fr.in_stored
			when LAX {
				if w.subset != nil {
					w.in_subset = t.depth > 1 && !w.in_stored
				}
			}
			dtd_bind_hook_src(w, t)
			return fault(w, hs, fr.at, .Bad_Char, .Entity_Boundary)
		}
		t.depth -= 1
		apply_run_flags(f, r, p, end)
		has_elem := .Element in t.entities[fr.entity].flags
		if has_elem {
			if res, done := text_member(w, on, &hs, f, end); done {
				return res
			}
		}
		w.in_stored = fr.in_stored
		when LAX {
			if t.depth == 0 {
				w.in_subset = false
			} else if w.subset != nil {
				w.in_subset = !w.in_stored
			}
		}
		dtd_bind_hook_src(w, t)
		if has_elem {
			f.text_lo = at(w, fr.resume)
		}
		return #must_tail st_content(fr.resume, fr.end, d, w, hs.a, hs.b, hs.c, on)
	}
	return run_fault(w, hs, r)
}

// Points `Finder` / `Scanner` key/source slices at the stored DTD bytes or copied DTD subset while walking a markup
// entity replacement text, and restores them to `t.src` on exit.
@(private)
dtd_bind_hook_src :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), t: ^Dtd) {
	when H == build.Finder || H == build.Scanner {
		src := t.src
		if w.in_stored {
			src = tape.piece_src(t.bytes, t.stored_base)
		} else {
			when LAX {
				if w.in_subset && w.subset != nil {
					src = tape.piece_src(w.subset[:t.subset_hi - t.subset_lo], t.subset_lo)
				}
			}
		}
		when H == build.Finder {
			w.hooks.src = src
			w.hooks.key_text = src
		} else {
			w.hooks.key_text = src
		}
	}
}

// The result of a walk over a text with a DTD, `r`: a text that ends inside a replacement text is the fault of the
// reference to it. Gives the document a build or a scan made the DTD's tables, and frees the DTD.
@(private)
dtd_end :: proc "contextless" (w: ^Walk($H, $LAX), r: u64) -> u64 {
	t := w.dtd
	r := r
	if t.depth > 0 && tape.Fault_Kind(r & 0xff) == .Truncated {
		fr := t.stack[t.depth - 1]
		w.in_stored = fr.in_stored
		when LAX {
			if w.subset != nil {
				w.in_subset = t.depth > 1 && !w.in_stored
			}
		}
		r = fault_at(at(w, fr.at), .Bad_Char, u8(Detail.Entity_Boundary))
	}
	if t.depth > 0 && u8(r) != 0 && u8(r) != hook.WALK_STOPPED && (w.in_stored || (t.used_stored && (r >> 16) >= t.stored_base)) {
		pos := u64(intrinsics.ptr_sub(t.stack[0].at, w.base))
		r = fault_at(pos, tape.Fault_Kind(r & 0xff), u8((r >> 8) & 0xff))
	}
	w.in_stored = false
	when LAX {
		if w.in_subset {
			w.in_subset = false
		}
	}
	dtd_bind_hook_src(w, t)
	if (u8(r) == 0 || u8(r) == hook.WALK_STOPPED) && !dtd_give(t, w.base, w.hooks, w.ctx) {
		r = fault_at(0, NO_MEMORY)
	}
	dtd_free(t)
	w.dtd = nil
	return r
}

// Whether a text may need the tables of `d` to decode: they declare an entity, name the HTML standard's references, or
// the walk tolerated a reference whose text it did not read. A default's value refers to the DTD only then.
@(private = "file")
dtd_decodes :: #force_inline proc "contextless" (d: ^Dtd) -> bool {
	return len(d.entities) > 0 || .Html in d.flags || d.took
}

@(private = "file")
dtd_has_id_attr :: proc "contextless" (d: ^Dtd) -> bool {
	for a in d.attrs {
		if .Id in a.flags {
			return true
		}
	}
	return false
}

// Gives the document hook `h` makes, a build's or a scan's, a copy of the tables of `d`, the DTD of the text at `base`,
// when its texts may decode by them or carry DTD `ID` attribute declarations. False when memory runs out.
@(private)
dtd_give :: proc "contextless" (d: ^Dtd, base: [^]u8, h: ^$H, ctx: ^runtime.Context) -> bool {
	when H == build.Builder || H == build.Scanner {
		when H == build.Builder {
			doc := &h.doc
		} else {
			doc := &h.b.doc
		}
		if d.used_stored && .Owns_Src not_in doc.flags && .Held not_in doc.flags {
			src_len := len(doc.src)
			total := src_len + len(d.bytes)
			context = ctx^ if ctx != nil else runtime.default_context()
			owned, aerr := make([]u8, total, doc.allocator)
			if aerr != nil {
				return false
			}
			copy(owned[:src_len], doc.src)
			copy(owned[src_len:], d.bytes)
			doc.src = owned
			doc.flags += {.Owns_Src}
		}
		if (dtd_decodes(d) || dtd_has_id_attr(d)) && doc.ext == nil {
			doc.ext = dtd_keep(d, base, doc.allocator, ctx)
			return doc.ext != nil
		}
	}
	return true
}

// `p` is at the `>` or the `/` that ends the start tag of the element with `e` open elements, whose element type has
// attribute-list declarations or may have. Gives each default of an attribute the tag does not have as a fact, which
// spans its declaration, then judges the tag's names and goes on as `st_open_done` or `st_empty_done`.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_defaults :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	t := w.dtd
	f := &w.stack[e - 1]
	tag := f.tag
	qualified := false
	for i := dtd_find(&t.view, .Element, tag[1:][:f.name_n]); i != NO_DECL; i = t.attrs[i].next {
		a := t.attrs[i]
		name := raw_data(t.bytes[a.name_lo:])
		if .Defaulted not_in a.flags || tag_has(w, name, u64(a.name_n)) {
			continue
		}
		if !budget(t, a.size) {
			return fault(w, hs, tag, EXPANSION)
		}
		marks: tape.Fact_Marks
		if .Decodes in a.flags {
			marks = {.Decodes} | ATTR_MARK_ATTRIBUTE
			if dtd_decodes(t) {
				marks |= ATTR_MARK_DTD
			}
			if .Tokenized in a.flags {
				marks |= ATTR_MARK_TOKENIZED
			}
		}
		if declares_ns(name, int(a.name_n)) {
			marks |= ATTR_MARK_NS
			fact_bytes := w.subset[a.fact_lo - t.subset_lo:][:a.fact_n] if w.subset != nil else t.src[a.fact_lo:][:a.fact_n]
			value := default_attr_value(fact_bytes)
			rule, no_memory := declare(w, name, int(a.name_n), value, e)
			if no_memory {
				return fault(w, hs, tag, NO_MEMORY)
			}
			if rule != .None {
				return fault(w, hs, tag, .Bad_Char, rule)
			}
		}
		qualified ||= .Qualified in a.flags
		if x := emit_attribute(w, on, &hs, a.fact_lo, int(a.fact_n), int(a.name_n), marks); x != .Next {
			return refused(w, hs, x, p)
		}
	}
	// A default with no prefix has no namespace, so neither its prefix nor its expanded name needs judging.
	if w.tag_ns || qualified {
		if kind, rule := tag_names(w, tag, p, t if qualified else nil); kind != .None {
			return fault(w, hs, tag, kind, rule)
		}
	}
	if w.nattr > ATTR_SLOTS {
		table_free(w)
	}
	if p[0] == '>' {
		return #must_tail st_content(p[1:], end, e, w, hs.a, hs.b, hs.c, on)
	}
	if x := emit(w, on, &hs, .Null, .Value, at(w, p), 0); x != .Next {
		return refused(w, hs, x, p[2:])
	}
	return #must_tail st_closed(p[2:], end, e, w, hs.a, hs.b, hs.c, on)
}

// Whether the tag being read has the attribute named by the `n` bytes at `name`.
@(private)
tag_has :: proc "contextless" (w: ^Walk($H, $LAX), name: [^]u8, n: u64) -> bool #no_bounds_check {
	if w.nattr <= ATTR_SLOTS {
		for j in 0 ..< w.nattr {
			if w.names[j].n == n && string(w.names[j].p[:n]) == string(name[:n]) {
				return true
			}
		}
		return false
	}
	if w.table == nil {
		return false
	}
	cap := w.table_cap
	h := u64(14695981039346656037)
	for b in name[:n] {
		h = (h ~ u64(b)) * 1099511628211
	}
	for i := h & (cap - 1); ; i = (i + 1) & (cap - 1) {
		if w.table[i].p == nil {
			return false
		}
		if w.table[i].n == n && string(w.table[i].p[:n]) == string(name[:n]) {
			return true
		}
	}
}
