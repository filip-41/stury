// Scalar enum key encoding, sorting, and lookup for `rules.Leaf`.
package rules

import "base:runtime"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/core/tape"

@(private)
refusal :: proc "contextless" (st: tape.Text_Decode_Status, keyword: string) -> (string, runtime.Allocator_Error) {
	if st == .Out_Of_Memory { return "", .Out_Of_Memory }
	return keyword, nil
}

@(private, require_results)
operand_in :: proc(want: string, k: Value_Kind, operands: []Value, scratch: runtime.Allocator) -> (matched: bool, st: tape.Text_Decode_Status) {
	for v in operands {
		if vk := value_kind(v); vk == k {
			other: string
			if other, st = operand_key(v, vk, scratch, scratch); st != .Ok { return }
			same := other == want
			delete(other, scratch)
			if same { return true, .Ok }
		}
	}
	return false, .Ok
}

// Enum key wire format (sorted by `key_order`: length-first, then lexicographic):
// `'s' + text` (string), `'b' + bytes` (bytes), `'n' / "n-" + <digits> + 'e' + <point>` (number), `"t"` / `"f"` (bool), `"z"` (null).
// External factor dispatch inspects `k[0]` directly.
@(private = "file", require_results)
enum_key :: proc(b: ^strings.Builder, kind: tape.Kind, text: string) -> bool {
	#partial switch kind {
	case .String:
		strings.write_byte(b, 's')
		strings.write_string(b, text)
		return len(b.buf) == 1 + len(text)
	case .Bytes:
		strings.write_byte(b, 'b')
		strings.write_string(b, text)
		return len(b.buf) == 1 + len(text)
	case .Number:
		d := decimal_of(text)
		strings.write_string(b, "n-" if d.neg else "n")
		strings.write_string(b, d.head)
		strings.write_string(b, d.tail)
		strings.write_byte(b, 'e')
		if d.head != "" { write_point(b, d) } else { strings.write_byte(b, '0') }
		return len(b.buf) > 2
	case .True:  strings.write_byte(b, 't'); return len(b.buf) == 1
	case .False: strings.write_byte(b, 'f'); return len(b.buf) == 1
	case .Null:  strings.write_byte(b, 'z'); return len(b.buf) == 1
	}
	return false
}

@(require_results)
enum_has :: proc(l: ^Leaf, kind: tape.Kind, text: string, scratch := context.allocator) -> bool {
	_, found := enum_find(l.enum_keys, kind, text, scratch)
	return found
}

@(require_results)
enum_find :: proc(keys: []string, kind: tape.Kind, text: string, scratch := context.allocator) -> (int, bool) {
	#partial switch kind {
	case .True:   return slice.binary_search_by(keys, "t", key_order)
	case .False:  return slice.binary_search_by(keys, "f", key_order)
	case .Null:   return slice.binary_search_by(keys, "z", key_order)
	case .String: return enum_find_prefixed(keys, 's', text)
	case .Bytes:  return enum_find_prefixed(keys, 'b', text)
	case .Number:
		buf: [96]u8 = ---
		b, heap := strings.builder_from_bytes(buf[:]), false
		if len(text) > 64 {
			need := len(text) + 32
			nb, berr := strings.builder_make(0, need, scratch)
			if berr != nil || cap(nb.buf) < need { strings.builder_destroy(&nb); return 0, false }
			b, heap = nb, true
		}
		defer if heap { strings.builder_destroy(&b) }
		if !enum_key(&b, kind, text) { return 0, false }
		return slice.binary_search_by(keys, strings.to_string(b), key_order)
	}
	return 0, false
}

@(private = "file", require_results)
enum_find_prefixed :: proc "contextless" (keys: []string, $TAG: u8, text: string) -> (int, bool) {
	want_len := 1 + len(text)
	lo, hi := 0, len(keys)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		k := keys[mid]
		ord: int
		if len(k) != want_len {
			ord = -1 if len(k) < want_len else 1
		} else if k[0] != TAG {
			ord = -1 if k[0] < TAG else 1
		} else {
			ord = strings.compare(k[1:], text)
		}
		if ord == 0 { return mid, true }
		if ord < 0 { lo = mid + 1 } else { hi = mid }
	}
	return lo, false
}

enum_sort :: proc(keys: []string) {
	base_sort.by(keys, proc(a, b: string) -> bool { return key_order(a, b) == .Less })
}

@(private = "file", require_results)
key_order :: proc(a, b: string) -> slice.Ordering {
	if len(a) != len(b) { return .Less if len(a) < len(b) else .Greater }
	return slice.Ordering(strings.compare(a, b))
}

@(private, require_results)
operand_key :: proc(v: Value, k: Value_Kind, allocator, scratch: runtime.Allocator) -> (string, tape.Text_Decode_Status) {
	buf: [128]u8 = ---
	text: string
	held: []u8
	owned := false
	status := tape.Text_Decode_Status.Ok
	#partial switch k {
	case .String: text, held, status = string_text_ex(v, buf[:], scratch)
	case .Bytes:
		raw: []u8
		raw, held, status = bytes_ex(v, buf[:], scratch)
		text = string(raw)
	case .Number:
		number: Number_Status
		text, owned, number = number_text_ex(v, buf[:], scratch)
		status = .Ok if number == .Ok else (.Out_Of_Memory if number == .Out_Of_Memory else .Undecodable)
	case .True, .False, .Null:
	case: return "", .Undecodable
	}
	defer if owned { delete(text, scratch) }
	defer delete(held, scratch)
	if status != .Ok { return "", status }
	need := 1
	#partial switch k {
	case .String, .Bytes: need = 1 + len(text)
	case .Number:
		d := decimal_of(text)
		need = 4 + len(d.head) + len(d.tail) + (len(d.wide) + 2 if d.wide != "" else 41)
	}
	b, berr := strings.builder_make(0, need, allocator)
	if berr != nil || cap(b.buf) < need {
		strings.builder_destroy(&b)
		return "", .Out_Of_Memory
	}
	if !enum_key(&b, value_to_tape_kind(k), text) {
		strings.builder_destroy(&b)
		return "", .Undecodable
	}
	return strings.to_string(b), .Ok
}
