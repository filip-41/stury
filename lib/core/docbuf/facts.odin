package docbuf

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Fact placement, sorting, present-mask bookkeeping, and `.Wide` tag-number `Doc_Ext` attachment.

// Places pre-value comments, instructions, and doctypes on their value nodes (or root foots past `count`) and sorts `doc.facts`.
@(cold)
place_facts :: proc(doc: ^tape.Document, count: int) {
	doc.present += place_comments(doc.nodes, doc.facts, count)
	sort_facts(doc.facts)
}

// Places pre-value comments, instructions, and doctypes among `facts` against `nodes[:count]`.
// `#no_bounds_check` invariant: caller guarantees `0 <= count <= len(nodes)`.
place_comments :: proc "contextless" (nodes: []tape.Node, facts: []tape.Fact, count: int) -> (present: tape.Facts) #no_bounds_check {
	for &f in facts {
		if f.kind != .Comment && f.kind != .Instruction && f.kind != .Doctype {
			continue
		}
		if uint(f.node) < uint(count) && nodes[f.node].role == .Key {
			key := nodes[f.node]
			f.node += 1 if key.kind <= .Plain else tape.Node_Index(key.n)
		}
		if uint(f.node) >= uint(count) {
			f.node = tape.ROOT
			#partial switch f.kind {
			case .Comment:     f.kind = .Comment_Foot
			case .Instruction: f.kind = .Instruction_Foot
			}
			present += {f.kind}
		} else if f.kind == .Comment {
			present += {.Comment}
		}
	}
	return
}

// Stably sorts `facts` ascending by node index only when out of order.
@(cold)
sort_facts :: #force_no_inline proc(facts: []tape.Fact) {
	for i in 1 ..< len(facts) {
		if facts[i].node < facts[i - 1].node {
			slice.stable_sort_by(facts, proc(a, b: tape.Fact) -> bool { return a.node < b.node })
			break
		}
	}
}

present_of :: proc "contextless" (facts: []tape.Fact) -> (present: tape.Facts) {
	for f in facts {
		present += {f.kind}
	}
	return
}

// Drops trailing facts at or past `node_count` and recomputes `present^` if any were dropped.
trim_trailing_facts :: #force_inline proc(facts: ^[dynamic]tape.Fact, present: ^tape.Facts, node_count: int) {
	if intrinsics.expect(len(facts^) > 0 && int(facts[len(facts^) - 1].node) >= node_count, false) {
		trim_trailing_facts_slow(facts, present, node_count)
	}
}

@(private = "file", cold)
trim_trailing_facts_slow :: #force_no_inline proc(facts: ^[dynamic]tape.Fact, present: ^tape.Facts, node_count: int) {
	for len(facts^) > 0 && int(facts[len(facts^) - 1].node) >= node_count {
		pop(facts)
	}
	present^ = present_of(facts[:])
}

// Attaches `numbers` as `ext^.tag_numbers`, cloning any existing `ext^` fields into one `tape.Doc_Ext` allocation.
@(cold, require_results)
attach_wide_tags :: proc(numbers: []spell.Number, ext: ^^tape.Doc_Ext, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if len(numbers) == 0 && (ext^ == nil || len(ext^.tag_numbers) == 0) {
		return nil
	}
	from := ext^^ if ext^ != nil else {}
	from.tag_numbers = numbers
	made := tape.ext_make(from, allocator) or_return
	free(ext^, allocator)
	ext^ = made
	return nil
}

// Resolves `.Wide` `.Tag_Number` facts via `format.number` and attaches `Doc_Ext.tag_numbers`.
@(cold, require_results)
resolve_wide_tags :: proc(src: []u8, format: ^tape.Format, facts: []tape.Fact, ext: ^^tape.Doc_Ext, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	wide := 0
	for f in facts {
		wide += int(f.kind == .Tag_Number && .Wide in f.marks)
	}
	if wide == 0 {
		return nil
	}
	if wide > max(int) / size_of(spell.Number) {
		return .Out_Of_Memory
	}
	raw := tape.alloc_exact(wide * size_of(spell.Number), align_of(spell.Number), allocator) or_return
	defer free(raw_data(raw), allocator)
	numbers := ([^]spell.Number)(raw_data(raw))[:wide]
	k := 0
	for &f in facts {
		if f.kind != .Tag_Number || .Wide not_in f.marks {
			continue
		}
		f.value_at = max(u32)
		if f.lo + u64(f.n) <= u64(len(src)) && format != nil && format.number != nil {
			numbers[k] = format.number(src, {lo = f.lo, n = f.n, kind = .Number, role = .Tag_Number})
			f.value_at = u32(k)
			k += 1
		}
	}
	return attach_wide_tags(numbers[:k], ext, allocator)
}

@(cold, require_results)
resolve_doc_wide_tags :: proc(doc: ^tape.Document) -> runtime.Allocator_Error {
	return resolve_wide_tags(doc.src, doc.format, doc.facts, &doc.ext, doc.allocator)
}
