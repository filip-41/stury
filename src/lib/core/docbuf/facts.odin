package docbuf

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Fact placement and `.Wide` tag-number `Doc_Ext` attachment.

// Places pre-value comments, instructions, and doctypes among `facts` against `nodes[:count]`.
// `#no_bounds_check` invariant: caller guarantees `0 <= count <= len(nodes)`.
place_comments :: proc "contextless" (nodes: []tape.Node, facts: []tape.Fact, count: int) -> (present: tape.Facts) #no_bounds_check {
	n := u64(max(count, 0))
	for &f in facts {
		if f.kind != .Comment && f.kind != .Instruction && f.kind != .Doctype {
			continue
		}
		at := u64(f.node)
		if at < n && nodes[at].role == .Key {
			key := nodes[at]
			at += 1 if key.kind <= .Plain else u64(key.n)
		}
		if at >= n {
			f.node = tape.ROOT
			#partial switch f.kind {
			case .Comment:     f.kind = .Comment_Foot
			case .Instruction: f.kind = .Instruction_Foot
			}
		} else {
			f.node = tape.Node_Index(at)
		}
		present += {f.kind}
	}
	return
}

// Resolves spanned (`f.n > 0`) `.Wide` `.Tag_Number` facts via `format.number` and attaches `Doc_Ext.tag_numbers`.
// Leaves spanless `.Wide` facts (`f.n == 0`) untouched; callers must not mix spanless and spanned `.Wide` tag numbers.
// Leaves `facts` and `ext^` unchanged on allocation error.
@(cold, require_results)
resolve_wide_tags :: proc(src: []u8, format: ^tape.Format, facts: []tape.Fact, ext: ^^tape.Doc_Ext, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	wide := 0
	for f in facts {
		wide += int(f.kind == .Tag_Number && .Wide in f.marks && f.n > 0)
	}
	if wide == 0 {
		return nil
	}
	stack: [16]spell.Number = ---
	numbers: []spell.Number = stack[:wide] if wide <= len(stack) else nil
	raw: []u8
	if numbers == nil {
		if wide > max(int) / size_of(spell.Number) {
			return .Out_Of_Memory
		}
		raw = tape.alloc_exact(wide * size_of(spell.Number), align_of(spell.Number), allocator) or_return
		numbers = ([^]spell.Number)(raw_data(raw))[:wide]
	}
	defer if raw != nil {
		free(raw_data(raw), allocator)
	}
	can_parse := format != nil && format.number != nil
	k := 0
	for f in facts {
		if f.kind == .Tag_Number && .Wide in f.marks && f.n > 0 && can_parse && f.lo <= u64(len(src)) && u64(f.n) <= u64(len(src)) - f.lo {
			numbers[k] = format.number(src, {lo = f.lo, n = f.n, kind = .Number, role = .Tag_Number})
			k += 1
		}
	}
	if k > 0 || (ext^ != nil && len(ext^.tag_numbers) > 0) {
		from := ext^^ if ext^ != nil else {}
		from.tag_numbers = numbers[:k]
		made := tape.ext_make(from, allocator) or_return
		if ext^ != nil {
			tape.destroy_ext(ext^, allocator)
		}
		ext^ = made
	}
	k = 0
	for &f in facts {
		if f.kind != .Tag_Number || .Wide not_in f.marks || f.n == 0 {
			continue
		}
		valid := can_parse && f.lo <= u64(len(src)) && u64(f.n) <= u64(len(src)) - f.lo
		f.value_at = u32(k) if valid else max(u32)
		k += int(valid)
	}
	return nil
}
