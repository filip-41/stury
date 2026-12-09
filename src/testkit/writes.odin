// The law every writer keeps: a text it writes reads back as the value it wrote, through the readers, with the facts
// its format holds.
package testkit

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// How values compare across a write.
Same :: struct {
	// Numbers compare by their value, kind and bits, where a write may respell them. Without it their bytes compare.
	number_values: bool,
	// Scalars of other kinds compare as their text: a target with no booleans or numbers reads them back as strings.
	scalars_as_text: bool,
	// The fact kinds that read back: compared as their kinds and values on each value, in order.
	facts: tape.Facts,
}

// Stack-linked path frame so `values_agree` formats the path only on failure.
@(private = "file")
Value_Path :: struct {
	prev:  ^Value_Path,
	key:   string,
	index: int,
	keyed: bool,
}

@(private = "file")
format_value_path :: proc(p: ^Value_Path, b: ^strings.Builder) {
	if p == nil {
		return
	}
	format_value_path(p.prev, b)
	if p.keyed {
		strings.write_byte(b, '.')
		strings.write_string(b, p.key)
	} else {
		fmt.sbprintf(b, "[%d]", p.index)
	}
}

// Whether value `a` of `x` reads as value `b` of `y`: the same kinds, the same texts of strings and keys, the same
// numbers, the same children in order, and the facts `same.facts` names on each value. Reports the first difference,
// with its path, under `name`.
values_agree :: proc(t: ^testing.T, x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, same: Same, name: string, loc := #caller_location) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return agree_value(t, x, a, y, b, same, nil, name, loc)
}

@(private = "file")
agree_value :: proc(t: ^testing.T, x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, same: Same, path: ^Value_Path, name: string, loc := #caller_location) -> bool {
	fail :: proc(t: ^testing.T, path: ^Value_Path, name: string, what: string, loc: runtime.Source_Code_Location) -> bool {
		pb := strings.builder_make(context.temp_allocator)
		format_value_path(path, &pb)
		testing.expectf(t, false, "%s at %s: %s", name, strings.to_string(pb), what, loc = loc)
		return false
	}
	p, q := x.nodes[a], y.nodes[b]
	if !agree_facts_on(x, a, y, b, same.facts) {
		return fail(t, path, name, fmt.tprintf("facts %v, read back %v", facts_on(x, a, same.facts), facts_on(y, b, same.facts)), loc)
	}
	if p.kind <= .Plain || q.kind <= .Plain {
		if same.scalars_as_text && p.kind != .Null && q.kind != .Null && p.kind <= .Plain && q.kind <= .Plain {
			if scalar_text(x, a) != scalar_text(y, b) {
				return fail(t, path, name, fmt.tprintf("text %q, read back %q", scalar_text(x, a), scalar_text(y, b)), loc)
			}
			return true
		}
		text_kind :: proc(k: tape.Kind) -> tape.Kind {
			return .String if k == .Plain else k
		}
		if text_kind(p.kind) != text_kind(q.kind) {
			return fail(t, path, name, fmt.tprintf("kind %v, read back %v", p.kind, q.kind), loc)
		}
		#partial switch p.kind {
		case .Number:
			if same.number_values {
				m, _ := tape.node_number(x, a)
				n, _ := tape.node_number(y, b)
				if m != n && !(m.kind == .Wide && n.kind == .Wide) {
					return fail(t, path, name, fmt.tprintf("number %v, read back %v", m, n), loc)
				}
			} else if scalar_text(x, a) != scalar_text(y, b) {
				return fail(t, path, name, fmt.tprintf("number %s, read back %s", scalar_text(x, a), scalar_text(y, b)), loc)
			}
		case .Bytes:
			if scalar_text(x, a) != scalar_text(y, b) {
				return fail(t, path, name, fmt.tprintf("bytes %x, read back %x", transmute([]u8)scalar_text(x, a), transmute([]u8)scalar_text(y, b)), loc)
			}
		case .String, .Plain:
			if scalar_text(x, a) != scalar_text(y, b) {
				return fail(t, path, name, fmt.tprintf("text %q, read back %q", scalar_text(x, a), scalar_text(y, b)), loc)
			}
		}
		return true
	}
	if p.kind != q.kind {
		return fail(t, path, name, fmt.tprintf("kind %v, read back %v", p.kind, q.kind), loc)
	}
	r, s := tape.Reader{x, nil}, tape.Reader{y, nil}
	c, _, _ := tape.children(r, a, context.temp_allocator)
	d, _, _ := tape.children(s, b, context.temp_allocator)
	for k := 0; ; k += 1 {
		ka, va, pa := tape.next_child(r, &c, .Group)
		kb, vb, pb := tape.next_child(s, &d, .Group)
		named, keyed := member_key(x, c, ka)
		other, _ := member_key(y, d, kb)
		if pa != pb {
			return fail(t, path, name, fmt.tprintf("child %d is %v, read back %v", k, pa, pb), loc)
		}
		if pa != .Found {
			return true
		}
		step := Value_Path{prev = path, index = k, keyed = keyed}
		if keyed {
			ktext := token_text(x, named)
			if ktext != token_text(y, other) {
				return fail(t, path, name, fmt.tprintf("key %q, read back %q", ktext, token_text(y, other)), loc)
			}
			step.key = ktext
		}
		if !agree_value(t, x, va, y, vb, same, &step, name, loc) {
			return false
		}
	}
}

// The text of scalar node `at`, its decode or its bytes.
scalar_text :: proc(doc: ^tape.Document, at: tape.Node_Index) -> string {
	return token_text(doc, doc.nodes[at])
}

// The text of scalar token `t` of `doc`, its decode or its bytes.
token_text :: proc(doc: ^tape.Document, t: tape.Token) -> string {
	room := tape.text_room(doc, t)
	if room == 0 {
		return string(tape.span_bytes(doc, t.lo, t.n))
	}
	buf := make([]u8, room, context.temp_allocator)
	s, _ := tape.node_text(doc, t, buf)
	return s
}

// The key of the member `next_child` last gave from `c` with `key`: a node's, or a table row's cell's, which has no
// node. False for an element.
member_key :: proc(doc: ^tape.Document, c: tape.Children, key: tape.Node_Index) -> (tape.Token, bool) {
	if key != tape.NO_NODE {
		return doc.nodes[key], true
	}
	if c.keys_n != 0 {
		return tape.cell_key({doc, nil}, c), true
	}
	return {}, false
}

// The facts of kinds `kinds` on node `at`, formatted by kind and decoded value.
@(private = "file")
facts_on :: proc(doc: ^tape.Document, at: tape.Node_Index, kinds: tape.Facts) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for f in tape.facts_of(doc, at) {
		if f.kind not_in kinds {
			continue
		}
		#partial switch f.kind {
		case .Attribute:
			name, value := tape.attribute(doc, f)
			append(&out, fmt.tprintf("%v %q=%q", f.kind, token_text(doc, name), token_text(doc, value)))
		case .Tag_Number:
			num, _ := tape.fact_number(doc, f)
			append(&out, fmt.tprintf("%v %v", f.kind, num))
		case .Namespace:
			append(&out, fmt.tprintf("%v %v", f.kind, tape.Known_Namespace(f.spelling)))
		case .Style:
			append(&out, fmt.tprintf("%v %v", f.kind, tape.Style(f.value_at)))
		case:
			body, _ := write.comment_body(doc, f)
			append(&out, fmt.tprintf("%v %q", f.kind, string(body)))
		}
	}
	return out[:]
}

@(private = "file")
agree_facts_on :: proc(x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, kinds: tape.Facts) -> bool {
	if kinds == {} {
		return true
	}
	return slice.equal(facts_on(x, a, kinds), facts_on(y, b, kinds))
}
