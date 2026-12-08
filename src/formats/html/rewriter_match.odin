package html

import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

// Streaming CSS selector validation, element stack management, and HTML void/rawtext classification
// for `html.Rewriter`.

@(private)
rw_ascii_eq_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x != y && !(x | 0x20 == y | 0x20 && (x | 0x20) - 'a' < 26) {
			return false
		}
	}
	return true
}

@(private)
rw_is_void_tag :: proc "contextless" (tag: string) -> bool {
	switch len(tag) {
	case 2:
		return rw_ascii_eq_ci(tag, "br") || rw_ascii_eq_ci(tag, "hr")
	case 3:
		return rw_ascii_eq_ci(tag, "img") || rw_ascii_eq_ci(tag, "col") || rw_ascii_eq_ci(tag, "wbr")
	case 4:
		return rw_ascii_eq_ci(tag, "area") || rw_ascii_eq_ci(tag, "base") || rw_ascii_eq_ci(tag, "link") || rw_ascii_eq_ci(tag, "meta")
	case 5:
		return rw_ascii_eq_ci(tag, "embed") || rw_ascii_eq_ci(tag, "input") || rw_ascii_eq_ci(tag, "param") || rw_ascii_eq_ci(tag, "track")
	case 6:
		return rw_ascii_eq_ci(tag, "source")
	}
	return false
}

@(private)
rw_content_mode_for_tag :: proc "contextless" (tag: string) -> Content {
	switch len(tag) {
	case 3:
		if rw_ascii_eq_ci(tag, "xmp") { return .Rawtext }
	case 5:
		if rw_ascii_eq_ci(tag, "style") { return .Rawtext }
		if rw_ascii_eq_ci(tag, "title") { return .Rcdata }
	case 6:
		if rw_ascii_eq_ci(tag, "script") { return .Script_Data }
		if rw_ascii_eq_ci(tag, "iframe") { return .Rawtext }
	case 7:
		if rw_ascii_eq_ci(tag, "noembed") { return .Rawtext }
	case 8:
		if rw_ascii_eq_ci(tag, "textarea") { return .Rcdata }
		if rw_ascii_eq_ci(tag, "noframes") { return .Rawtext }
	case 9:
		if rw_ascii_eq_ci(tag, "plaintext") { return .Plaintext }
	}
	return .Data
}

@(private)
rw_compile_stream_selector :: proc(r: ^Rewriter, selector: string) -> (sel: css.Selector, err: Rewriter_Error) {
	compiled, cerr := css.compile(selector, r.alloc)
	if cerr != nil {
		if f, is_fault := cerr.(tape.Fault); is_fault {
			return {}, {kind = .Syntax, at = f.at, message = tape.fault_rule(f).message}
		}
		return {}, rw_oom_err(r)
	}
	if !css.is_streamable(&compiled) {
		css.destroy(&compiled)
		return {}, {kind = .Unsupported, at = tape.NO_BYTE, message = "CSS selector requires lookahead and is unsupported in streaming HTML rewriter"}
	}
	return compiled, {}
}

@(private)
rw_sibling_destroy :: proc(r: ^Rewriter, sb: ^css.Stream_Sibling) {
	delete(sb.tag, r.alloc)
	for a in sb.attrs {
		delete(a.name, r.alloc)
		delete(a.value, r.alloc)
	}
	delete(sb.attrs, r.alloc)
	sb^ = {}
}

@(private)
rw_drop_end_handlers :: proc(list: ^[dynamic]Rw_End_Handler) {
	for eh in list^ {
		if eh.drop != nil {
			eh.drop(eh.ctx)
		}
	}
	delete(list^)
	list^ = {}
}

@(private)
rw_frame_destroy :: proc(r: ^Rewriter, f: ^Rw_Frame) {
	delete(f.tag, r.alloc)
	delete(f.new_tag, r.alloc)
	for a in f.attrs {
		delete(a.name, r.alloc)
		delete(a.value, r.alloc)
	}
	delete(f.attrs, r.alloc)
	for k in f.child_type_counts {
		delete(k, r.alloc)
	}
	delete(f.child_type_counts)
	for &sb in f.prev_siblings {
		rw_sibling_destroy(r, &sb)
	}
	delete(f.prev_siblings)
	delete(f.active_text_handlers)
	for ins in f.append_list { delete(ins.text, r.alloc) }
	delete(f.append_list)
	for ins in f.after_list { delete(ins.text, r.alloc) }
	delete(f.after_list)
	rw_drop_end_handlers(&f.end_handlers)
	f^ = {}
}

@(private)
rw_clone_stream_attrs :: proc(r: ^Rewriter, src: []Rw_Attr) -> (out: []css.Stream_Attr, ok: bool) {
	if len(src) == 0 {
		return nil, true
	}
	res, aerr := make([]css.Stream_Attr, len(src), r.alloc)
	if aerr != nil {
		return nil, false
	}
	for a, i in src {
		nc, ne := strings.clone(a.name, r.alloc)
		vc, ve := strings.clone(a.value, r.alloc)
		if ne != nil || ve != nil {
			delete(nc, r.alloc)
			delete(vc, r.alloc)
			for j in 0 ..< i {
				delete(res[j].name, r.alloc)
				delete(res[j].value, r.alloc)
			}
			delete(res, r.alloc)
			return nil, false
		}
		res[i] = {name = nc, value = vc}
	}
	return res, true
}

@(private)
rw_clone_tag_lower :: proc(r: ^Rewriter, s: string) -> (out: string, ok: bool) {
	buf, aerr := make([]u8, len(s), r.alloc)
	if aerr != nil {
		return "", false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 'A' && c <= 'Z' { c += 'a' - 'A' }
		buf[i] = c
	}
	return string(buf), true
}

@(private)
rw_build_match_stack :: proc(
	r: ^Rewriter,
	cur_tag: string,
	cur_attrs: []css.Stream_Attr,
	cur_index: u32,
	cur_of_type: u32,
	out_stack: ^[dynamic]css.Stream_Element,
) -> bool {
	clear(out_stack)
	if rerr := reserve(out_stack, len(r.stack) + 1); rerr != nil {
		return false
	}

	for &f, i in r.stack {
		prevs := r.root_siblings[:] if i == 0 else r.stack[i - 1].prev_siblings[:]
		// `f` itself was already appended to its parent's `prev_siblings` when opened, so exclude the last entry.
		sib_slice := prevs[:len(prevs) - 1] if len(prevs) > 0 else nil
		if _, aerr := append(out_stack, css.Stream_Element{
			tag           = f.tag,
			attrs         = f.attrs,
			index         = f.index,
			of_type       = f.of_type,
			prev_siblings = sib_slice,
		}); aerr != nil {
			return false
		}
	}

	cur_prevs := r.root_siblings[:] if len(r.stack) == 0 else r.stack[len(r.stack) - 1].prev_siblings[:]
	if _, aerr := append(out_stack, css.Stream_Element{
		tag           = cur_tag,
		attrs         = cur_attrs,
		index         = cur_index,
		of_type       = cur_of_type,
		prev_siblings = cur_prevs,
	}); aerr != nil {
		return false
	}
	return true
}

// Increments parent's child counter and per-tag counter, returning `(index, of_type)`.
@(private)
rw_next_child_pos :: proc(r: ^Rewriter, lower_tag: string) -> (idx, of_type: u32, ok: bool) {
	count: ^u32
	counts: ^map[string]u32
	if len(r.stack) == 0 {
		count = &r.root_child_count
		counts = &r.root_type_counts
	} else {
		parent := &r.stack[len(r.stack) - 1]
		count = &parent.child_count
		counts = &parent.child_type_counts
	}
	if v, exists := counts^[lower_tag]; exists {
		count^ += 1
		of_type = v + 1
		counts^[lower_tag] = of_type
		return count^, of_type, true
	}
	if rerr := reserve(counts, len(counts^) + 1); rerr != nil {
		return 0, 0, false
	}
	kc, err := strings.clone(lower_tag, r.alloc)
	if err != nil {
		return 0, 0, false
	}
	count^ += 1
	counts^[kc] = 1
	return count^, 1, true
}

@(private)
rw_record_sibling :: proc(r: ^Rewriter, tag: string, attrs: []Rw_Attr, idx, of_type: u32) -> bool {
	if !r.need_siblings {
		return true
	}
	tc, err := strings.clone(tag, r.alloc)
	if err != nil { return false }
	ac, aok := rw_clone_stream_attrs(r, attrs)
	if !aok {
		delete(tc, r.alloc)
		return false
	}
	rec := css.Stream_Sibling{tag = tc, attrs = ac, index = idx, of_type = of_type}
	target := &r.root_siblings if len(r.stack) == 0 else &r.stack[len(r.stack) - 1].prev_siblings
	if _, aerr := append(target, rec); aerr != nil {
		rw_sibling_destroy(r, &rec)
		return false
	}
	return true
}
