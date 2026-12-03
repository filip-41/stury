package rules

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"

Null :: struct {}
Number_Text :: struct { text: string }
Bytes :: distinct []u8
Node_Ref :: struct { doc: ^tape.Document, node: tape.Node_Index }
Member_Value :: struct { key: string, value: Value }

// Schema value spanning programmatic Odin values and borrowed tape `Node_Ref`s.
// `value_equal` and `value_hash` implement mathematical decimal equality across `i64`/`u64`/`f64`/`Number_Text`/`Node_Ref`
// (`-0.0 == 0`, `NaN != NaN`, `+Inf == +Inf`), unordered object equality, `.Group` virtual arrays, and first-class
// binary `.Bytes` distinct from UTF-8 `.String`.
Value :: union { Null, bool, i64, u64, f64, Number_Text, string, Bytes, []Value, []Member_Value, Node_Ref }
Value_Kind :: enum u8 { Null, False, True, Number, String, Bytes, Array, Object }

@(require_results)
value_kind :: proc "contextless" (v: Value) -> Value_Kind {
	switch x in v {
	case Null:                       return .Null
	case bool:                       return .True if x else .False
	case i64, u64, f64, Number_Text: return .Number
	case string:                     return .String
	case Bytes:                      return .Bytes
	case []Value:                    return .Array
	case []Member_Value:             return .Object
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return .Null }
		#partial switch x.doc.nodes[x.node].kind {
		case .Null:            return .Null
		case .False:           return .False
		case .True:            return .True
		case .Number:          return .Number
		case .String, .Plain:  return .String
		case .Bytes:           return .Bytes
		case .Array:           return .Array
		case .Object:          return .Object
		}
	}
	return .Null
}

@(private = "file", rodata)
VALUE_TO_TAPE_KIND := [Value_Kind]tape.Kind {
	.Null = .Null, .False = .False, .True = .True, .Number = .Number,
	.String = .String, .Bytes = .Bytes, .Array = .Array, .Object = .Object,
}

@(private, require_results)
value_to_tape_kind :: proc "contextless" (k: Value_Kind) -> tape.Kind { return VALUE_TO_TAPE_KIND[k] }

@(private = "file", require_results)
aliases_buf :: #force_inline proc "contextless" (s: string, buf: []u8) -> bool {
	if len(s) == 0 || len(buf) == 0 { return false }
	p := uintptr(raw_data(s))
	lo := uintptr(raw_data(buf))
	return p >= lo && p < lo + uintptr(len(buf))
}

@(private)
Read_Status :: enum u8 { Ok, Undecodable, Out_Of_Memory }

@(private)
Number_Status :: enum u8 { Ok, Not_Number, Out_Of_Memory }

@(private)
Non_Finite :: enum u8 { None, Pos_Inf, Neg_Inf, Nan }

// Returns the string text of `v`. `buf` is caller scratch; when `owned == true` the caller must `delete(s, allocator)`,
// and when `owned == false` `s` may borrow `doc.src`, `v`, or `buf`.
@(require_results)
value_string :: proc(v: Value, buf: []u8, allocator := context.allocator) -> (s: string, owned, ok: bool) {
	#partial switch x in v {
	case string: return x, false, true
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return "", false, false }
		t := x.doc.nodes[x.node]
		if t.kind != .String && t.kind != .Plain { return "", false, false }
		return node_text_alloc(x.doc, t, buf, allocator)
	}
	return "", false, false
}

// Returns the raw bytes of `v`. `buf` is caller scratch; when `owned == true` the caller must `delete(b, allocator)`,
// and when `owned == false` `b` may borrow `doc.src`, `v`, or `buf`.
@(require_results)
value_bytes :: proc(v: Value, buf: []u8, allocator := context.allocator) -> (b: []u8, owned, ok: bool) {
	#partial switch x in v {
	case Bytes: return ([]u8)(x), false, true
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return nil, false, false }
		t := x.doc.nodes[x.node]
		if t.kind != .Bytes { return nil, false, false }
		t.role = .Value
		s, own, dec_ok := node_text_alloc(x.doc, t, buf, allocator)
		if !dec_ok { return nil, false, false }
		return transmute([]u8)s, own, true
	}
	return nil, false, false
}

@(private, require_results)
string_text_ex :: proc(v: Value, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Read_Status) {
	#partial switch x in v {
	case string: return x, nil, .Ok
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return "", nil, .Undecodable }
		t := x.doc.nodes[x.node]
		if t.kind != .String && t.kind != .Plain { return "", nil, .Undecodable }
		return read_token_text(x.doc, t, buf, allocator)
	}
	return "", nil, .Undecodable
}

@(private, require_results)
bytes_ex :: proc(v: Value, buf: []u8, allocator: runtime.Allocator) -> (b: []u8, owned: []u8, status: Read_Status) {
	#partial switch x in v {
	case Bytes: return ([]u8)(x), nil, .Ok
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return nil, nil, .Undecodable }
		t := x.doc.nodes[x.node]
		if t.kind != .Bytes { return nil, nil, .Undecodable }
		t.role = .Value
		s, own, st := read_token_text(x.doc, t, buf, allocator)
		if st != .Ok { return nil, nil, st }
		return transmute([]u8)s, own, .Ok
	}
	return nil, nil, .Undecodable
}

@(private = "file", require_results)
copy_num_buf :: proc(src: string, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: bool, status: Number_Status) {
	if len(src) <= len(buf) {
		copy(buf, src)
		return string(buf[:len(src)]), false, .Ok
	}
	cloned, err := strings.clone(src, allocator)
	if err != nil || len(cloned) < len(src) { return "", false, .Out_Of_Memory }
	return cloned, true, .Ok
}

@(private = "file", require_results)
format_i64_num :: #force_inline proc(x: i64, buf: []u8, allocator: runtime.Allocator) -> (string, bool, Number_Status) {
	if len(buf) >= 32 { return strconv.write_int(buf, x, 10), false, .Ok }
	tmp: [32]u8 = ---
	return copy_num_buf(strconv.write_int(tmp[:], x, 10), buf, allocator)
}

@(private = "file", require_results)
format_u64_num :: #force_inline proc(x: u64, buf: []u8, allocator: runtime.Allocator) -> (string, bool, Number_Status) {
	if len(buf) >= 32 { return strconv.write_uint(buf, x, 10), false, .Ok }
	tmp: [32]u8 = ---
	return copy_num_buf(strconv.write_uint(tmp[:], x, 10), buf, allocator)
}

@(private = "file", require_results)
format_f64_num :: #force_inline proc(x: f64, buf: []u8, allocator: runtime.Allocator) -> (string, bool, Number_Status) {
	if math.is_nan(x) || math.is_inf(x, 0) { return "", false, .Not_Number }
	if len(buf) >= 32 { return strconv.write_float(buf, x, 'g', -1, 64, {}), false, .Ok }
	tmp: [32]u8 = ---
	return copy_num_buf(strconv.write_float(tmp[:], x, 'g', -1, 64, {}), buf, allocator)
}

@(private = "file", require_results)
own_decoded_bytes :: proc(decoded: string, mem_buf: []u8, allocator: runtime.Allocator) -> (s: string, owned, ok: bool) {
	if len(decoded) == 0 {
		delete(mem_buf, allocator)
		return "", false, true
	}
	if raw_data(decoded) != raw_data(mem_buf) {
		copy(mem_buf, decoded)
	}
	if len(decoded) < len(mem_buf) {
		if shrunk, serr := runtime.mem_resize(raw_data(mem_buf), len(mem_buf), len(decoded), 1, allocator); serr == nil && len(shrunk) >= len(decoded) {
			return string(shrunk[:len(decoded)]), true, true
		}
		cloned, cerr := strings.clone(string(mem_buf[:len(decoded)]), allocator)
		delete(mem_buf, allocator)
		if cerr != nil || len(cloned) < len(decoded) { return "", false, false }
		return cloned, true, true
	}
	return string(mem_buf[:len(decoded)]), true, true
}

@(private = "file", require_results)
decode_decimal_node :: proc(doc: ^tape.Document, t: tape.Token, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: bool, status: Number_Status) {
	tk := t
	tk.role = .Key
	raw_s, raw_buf, rstat := read_token_text(doc, tk, buf, allocator)
	if rstat != .Ok { return "", false, .Out_Of_Memory if rstat == .Out_Of_Memory else .Not_Number }
	if valid_decimal_text(raw_s) {
		if raw_buf == nil { return raw_s, false, .Ok }
		out, own, ok := own_decoded_bytes(raw_s, raw_buf, allocator)
		if !ok { return "", false, .Out_Of_Memory }
		return out, own, .Ok
	}
	// Pass `nil` if `raw_s` aliases `buf` so `normalize_decimal_text_ex` never overwrites its own input.
	ns, nown, nstat := normalize_decimal_text_ex(raw_s, nil if aliases_buf(raw_s, buf) else buf, allocator)
	if raw_buf != nil { delete(raw_buf, allocator) }
	switch nstat {
	case .Ok:            return ns, nown, .Ok
	case .Out_Of_Memory: return "", false, .Out_Of_Memory
	case .Invalid:       return "", false, .Not_Number
	}
	return "", false, .Not_Number
}

@(private, require_results)
number_text_ex :: proc(v: Value, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: bool, status: Number_Status) {
	#partial switch x in v {
	case i64: return format_i64_num(x, buf, allocator)
	case u64: return format_u64_num(x, buf, allocator)
	case f64: return format_f64_num(x, buf, allocator)
	case Number_Text:
		if valid_decimal_text(x.text) { return x.text, false, .Ok }
		ns, nown, nstat := normalize_decimal_text_ex(x.text, buf, allocator)
		switch nstat {
		case .Ok:            return ns, nown, .Ok
		case .Out_Of_Memory: return "", false, .Out_Of_Memory
		case .Invalid:       return "", false, .Not_Number
		}
		return "", false, .Not_Number
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return "", false, .Not_Number }
		t := x.doc.nodes[x.node]
		if t.kind != .Number { return "", false, .Not_Number }
		if (t.spelling & tape.NUMBER_KIND) == 0 {
			raw := string(tape.span_bytes(x.doc, t.lo, t.n))
			if valid_decimal_text(raw) { return raw, false, .Ok }
			ns, nown, nstat := normalize_decimal_text_ex(raw, buf, allocator)
			if nstat != .Invalid { return ns, nown, .Ok if nstat == .Ok else .Out_Of_Memory }
		} else if x.doc.format != nil && x.doc.format.number != nil {
			if num, nok := tape.node_number(x.doc, x.node); nok {
				switch num.kind {
				case .Int:  return format_i64_num(i64(num.bits), buf, allocator)
				case .Uint: return format_u64_num(num.bits, buf, allocator)
				case .Float:
					f := transmute(f64)num.bits
					if math.is_nan(f) || math.is_inf(f, 0) { return "", false, .Not_Number }
					if .Binary not_in x.doc.format.caps {
						raw := string(tape.span_bytes(x.doc, t.lo, t.n))
						if valid_decimal_text(raw) { return raw, false, .Ok }
						ns, nown, nstat := normalize_decimal_text_ex(raw, buf, allocator)
						if nstat != .Invalid { return ns, nown, .Ok if nstat == .Ok else .Out_Of_Memory }
					}
					ds, down, dstat := decode_decimal_node(x.doc, t, buf, allocator)
					if dstat == .Ok || dstat == .Out_Of_Memory { return ds, down, dstat }
					return format_f64_num(f, buf, allocator)
				case .Wide:
				}
			}
		}
		return decode_decimal_node(x.doc, t, buf, allocator)
	}
	return "", false, .Not_Number
}

// Returns canonical decimal text for numeric `v`. `buf` is caller scratch; when `owned == true` the caller must
// `delete(s, allocator)`, and when `owned == false` `s` may borrow `doc.src`, `v`, or `buf`.
@(require_results)
value_number_text :: proc(v: Value, buf: []u8, allocator := context.allocator) -> (s: string, owned, ok: bool) {
	st: Number_Status
	s, owned, st = number_text_ex(v, buf, allocator)
	return s, owned, st == .Ok
}

@(private = "file", require_results)
classify_nonfinite :: proc "contextless" (f: f64) -> Non_Finite {
	if math.is_nan(f) { return .Nan }
	if math.is_inf(f, 1) { return .Pos_Inf }
	if math.is_inf(f, -1) { return .Neg_Inf }
	return .None
}

@(private, require_results)
number_special :: proc(v: Value) -> (nonfinite: Non_Finite, raw_bytes: []u8) {
	#partial switch x in v {
	case f64: return classify_nonfinite(x), nil
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return .None, nil }
		t := x.doc.nodes[x.node]
		if t.kind != .Number { return .None, nil }
		if x.doc.format != nil && x.doc.format.number != nil {
			if num, nok := tape.node_number(x.doc, x.node); nok && num.kind == .Float {
				if nf := classify_nonfinite(transmute(f64)num.bits); nf != .None { return nf, nil }
			}
		}
		return .None, tape.span_bytes(x.doc, t.lo, t.n)
	}
	return .None, nil
}

@(private = "file", require_results)
read_token_text :: #force_inline proc(doc: ^tape.Document, t: tape.Token, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Read_Status) {
	if decoded, ok := tape.node_text(doc, t, buf); ok { return decoded, nil, .Ok }
	return read_token_text_alloc(doc, t, len(buf), allocator)
}

@(private = "file", cold, require_results)
read_token_text_alloc :: #force_no_inline proc(doc: ^tape.Document, t: tape.Token, min_room: int, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Read_Status) {
	room := tape.text_room(doc, t)
	if room <= min_room { return "", nil, .Undecodable }
	mem_buf, err := make([]u8, room, allocator)
	if err != nil || len(mem_buf) < room { return "", nil, .Out_Of_Memory }
	decoded, ok := tape.node_text(doc, t, mem_buf)
	if !ok {
		delete(mem_buf, allocator)
		return "", nil, .Undecodable
	}
	if !aliases_buf(decoded, mem_buf) {
		delete(mem_buf, allocator)
		return decoded, nil, .Ok
	}
	return decoded, mem_buf, .Ok
}

@(private = "file", require_results)
node_text_alloc :: #force_inline proc(doc: ^tape.Document, t: tape.Token, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned, ok: bool) {
	if decoded, dec_ok := tape.node_text(doc, t, buf); dec_ok { return decoded, false, true }
	return node_text_alloc_slow(doc, t, len(buf), allocator)
}

@(private = "file", cold, require_results)
node_text_alloc_slow :: #force_no_inline proc(doc: ^tape.Document, t: tape.Token, min_room: int, allocator: runtime.Allocator) -> (s: string, owned, ok: bool) {
	decoded, mem_buf, status := read_token_text_alloc(doc, t, min_room, allocator)
	if status != .Ok { return "", false, false }
	if mem_buf == nil { return decoded, false, true }
	return own_decoded_bytes(decoded, mem_buf, allocator)
}

@(private = "file")
HASH_SEED :: u64(0x9E3779B97F4A7C15)
@(private = "file")
HASH_TAG_ARRAY :: u64(5)
@(private = "file")
HASH_TAG_OBJECT :: u64(6)
@(private = "file")
HASH_TAG_BYTES :: u64(7)

@(private = "file", require_results)
hash_mix :: #force_inline proc "contextless" (h, x: u64) -> u64 {
	v := (h ~ x) * 0xBF58476D1CE4E5B9
	return v ~ (v >> 31)
}

@(private = "file", require_results)
hash_byte :: #force_inline proc "contextless" (h: u64, c: u8) -> u64 {
	return (h ~ u64(c)) * 0x100000001B3
}

@(private = "file", require_results)
hash_bytes :: proc "contextless" (seed: u64, b: []u8) -> u64 {
	h := seed
	for c in b { h = hash_byte(h, c) }
	return hash_mix(h, u64(len(b)))
}

// Canonical hash matching `decimal_compare`: hashes effective exponent `(±d.wide) + d.point` on the `i128` path
// whenever `|E| < LOW_SCALE` (`10^36`) and as canonical `(neg, base-10 digits)` otherwise.
@(private = "file", require_results)
hash_decimal :: proc "contextless" (d: Decimal) -> u64 {
	if d.head == "" { return hash_mix(HASH_SEED, u64(Value_Kind.Number)) }
	h := hash_mix(HASH_SEED, u64(Value_Kind.Number) | (u64(d.neg) << 8))
	for s in ([2]string{d.head, d.tail}) {
		for c in transmute([]u8)s { h = hash_byte(h, c) }
	}
	h = hash_mix(h, u64(len(d.head) + len(d.tail)))
	if d.wide == "" {
		return hash_mix(hash_mix(h, u64(d.point)), u64(d.point >> 64))
	}
	if len(d.wide) <= 37 {
		e := digits_value(d.wide)
		eff := d.point - e if d.wide_neg else d.point + e
		if -LOW_SCALE < eff && eff < LOW_SCALE {
			return hash_mix(hash_mix(h, u64(eff)), u64(eff >> 64))
		}
		buf: [40]u8 = ---
		rem := u128(abs(eff))
		at := len(buf)
		for rem > 0 {
			at -= 1
			buf[at] = u8('0' + rem % 10)
			rem /= 10
		}
		return hash_bytes(hash_mix(h, u64(eff < 0) | 2), buf[at:])
	}
	return hash_decimal_wide(h, d)
}

@(private = "file", cold, require_results)
hash_decimal_wide :: #force_no_inline proc "contextless" (h: u64, d: Decimal) -> u64 {
	high, low := split_low(d.wide)
	delta := -d.point if d.wide_neg else d.point
	sum_low := low + delta
	carry := 0
	if sum_low >= LOW_SCALE {
		sum_low -= LOW_SCALE
		carry = 1
	} else if sum_low < 0 {
		sum_low += LOW_SCALE
		carry = -1
	}
	low_buf: [LOW_DIGITS]u8 = ---
	rem := u128(sum_low)
	for i := LOW_DIGITS - 1; i >= 0; i -= 1 {
		low_buf[i] = u8('0' + rem % 10)
		rem /= 10
	}
	eh := hash_mix(h, u64(d.wide_neg) | 2)
	total := LOW_DIGITS
	switch carry {
	case 0:
		for c in transmute([]u8)high { eh = hash_byte(eh, c) }
		total += len(high)
	case 1:
		r := len(high) - 1
		for r >= 0 && high[r] == '9' { r -= 1 }
		if r < 0 {
			eh = hash_byte(eh, '1')
			for _ in 0 ..< len(high) { eh = hash_byte(eh, '0') }
			total += len(high) + 1
		} else {
			for c in transmute([]u8)high[:r] { eh = hash_byte(eh, c) }
			eh = hash_byte(eh, high[r] + 1)
			for _ in r + 1 ..< len(high) { eh = hash_byte(eh, '0') }
			total += len(high)
		}
	case -1:
		r := len(high) - 1
		for r >= 0 && high[r] == '0' { r -= 1 }
		if r == 0 && high[0] == '1' {
			for _ in 1 ..< len(high) { eh = hash_byte(eh, '9') }
			total += len(high) - 1
		} else {
			for c in transmute([]u8)high[:r] { eh = hash_byte(eh, c) }
			eh = hash_byte(eh, high[r] - 1)
			for _ in r + 1 ..< len(high) { eh = hash_byte(eh, '9') }
			total += len(high)
		}
	}
	for c in low_buf { eh = hash_byte(eh, c) }
	return hash_mix(eh, u64(total))
}

@(private)
Flat_Member :: struct {
	key:       string,
	owned_buf: []u8,
	val:       Value,
	group:     [dynamic]Value,
}

@(private)
free_members :: proc(list: []Flat_Member, scratch: runtime.Allocator) {
	for &m in list {
		if m.owned_buf != nil { delete(m.owned_buf, scratch) }
		if cap(m.group) > 0 { delete(m.group) }
	}
	delete(list, scratch)
}

@(private = "file", require_results)
add_group_member :: proc(existing: ^Flat_Member, next_val: Value, scratch: runtime.Allocator) -> bool {
	if len(existing.group) == 0 {
		g, merr := make([dynamic]Value, 0, 2, scratch)
		if merr != nil || cap(g) < 2 { return false }
		existing.group = g
		if _, err := append(&existing.group, existing.val); err != nil { return false }
	}
	if _, err := append(&existing.group, next_val); err != nil { return false }
	existing.val = existing.group[:]
	return true
}

@(private = "file", require_results)
insert_member :: proc(out: ^[dynamic]Flat_Member, seen: ^map[string]int, key: string, owned_buf: []u8, val: Value, policy: tape.Duplicates, scratch: runtime.Allocator) -> bool {
	if idx, dup := seen[key]; dup {
		if owned_buf != nil { delete(owned_buf, scratch) }
		if policy == .Group { return add_group_member(&out[idx], val, scratch) }
		if policy == .Last { out[idx].val = val }
		return true
	}
	if ptr, merr := map_insert(seen, key, len(out)); merr != nil || ptr == nil {
		if owned_buf != nil { delete(owned_buf, scratch) }
		return false
	}
	if _, err := append(out, Flat_Member{key = key, owned_buf = owned_buf, val = val}); err != nil {
		if owned_buf != nil { delete(owned_buf, scratch) }
		return false
	}
	return true
}

@(private, require_results)
collect_object :: proc(v: Value, dups: tape.Duplicates, scratch: runtime.Allocator) -> ([]Flat_Member, bool) {
	policy := tape.Duplicates.Last if dups == .Default || dups == .Refuse || dups == .All else dups
	out := make([dynamic]Flat_Member, scratch)
	#partial switch x in v {
	case []Member_Value:
		if len(x) == 0 { return out[:], true }
		seen := make(map[string]int, scratch)
		defer delete(seen)
		for m in x {
			if !insert_member(&out, &seen, m.key, nil, m.value, policy, scratch) {
				free_members(out[:], scratch)
				return nil, false
			}
		}
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return out[:], true }
		if dups == .Default && x.doc.format != nil {
			#partial switch x.doc.format.dups {
			case .Group, .First: policy = x.doc.format.dups
			}
		}
		r := tape.Reader{doc = x.doc}
		it, p, cerr := tape.children(r, x.node, scratch, policy)
		if cerr != nil { free_members(out[:], scratch); return nil, false }
		defer tape.destroy_children(&it)
		if p != .Found { return out[:], true }
		seen: map[string]int
		if policy == .Group { seen = make(map[string]int, scratch) }
		defer if policy == .Group { delete(seen) }
		buf: [128]u8 = ---
		for {
			k, val, cp := tape.next_child(r, &it, policy)
			if cp != .Found { break }
			kt: tape.Token
			if k == tape.NO_NODE && it.keys_n != 0 {
				kt = tape.cell_key(r, it)
			} else if k != tape.NO_NODE {
				kt = x.doc.nodes[k]
			} else {
				continue
			}
			key_s, key_buf, kstat := read_token_text(x.doc, kt, buf[:], scratch)
			if kstat != .Ok { free_members(out[:], scratch); return nil, false }
			if key_buf == nil && aliases_buf(key_s, buf[:]) {
				cloned, aerr := strings.clone(key_s, scratch)
				if aerr != nil || len(cloned) < len(key_s) {
					free_members(out[:], scratch)
					return nil, false
				}
				key_s, key_buf = cloned, transmute([]u8)cloned
			}
			if policy == .Group {
				if !insert_member(&out, &seen, key_s, key_buf, Node_Ref{x.doc, val}, policy, scratch) {
					free_members(out[:], scratch)
					return nil, false
				}
			} else if _, aerr := append(&out, Flat_Member{key = key_s, owned_buf = key_buf, val = Node_Ref{x.doc, val}}); aerr != nil {
				if key_buf != nil { delete(key_buf, scratch) }
				free_members(out[:], scratch)
				return nil, false
			}
		}
	}
	return out[:], true
}

@(private, require_results)
collect_array :: proc(v: Value, scratch: runtime.Allocator) -> (elems: []Value, owned: bool, ok: bool) {
	#partial switch x in v {
	case []Value: return x, false, true
	case Node_Ref:
		out := make([dynamic]Value, scratch)
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return out[:], true, true }
		r := tape.Reader{doc = x.doc}
		it, p, cerr := tape.children(r, x.node, scratch)
		if cerr != nil { delete(out); return nil, false, false }
		defer tape.destroy_children(&it)
		if p != .Found { return out[:], true, true }
		for {
			_, val, cp := tape.next_child(r, &it)
			if cp != .Found { break }
			if _, aerr := append(&out, Node_Ref{x.doc, val}); aerr != nil { delete(out); return nil, false, false }
		}
		return out[:], true, true
	}
	return nil, false, true
}

@(private = "file", require_results)
hash_scalar :: proc(v: Value, k: Value_Kind, buf: []u8, scratch: runtime.Allocator) -> (u64, runtime.Allocator_Error) {
	#partial switch k {
	case .Null, .False, .True:
		return hash_mix(HASH_SEED, u64(k)), nil
	case .Number:
		text, owned, st := number_text_ex(v, buf, scratch)
		if st == .Out_Of_Memory { return 0, .Out_Of_Memory }
		if st == .Ok {
			res := hash_decimal(decimal_of(text))
			if owned { delete(text, scratch) }
			return res, nil
		}
		nf, raw_b := number_special(v)
		if len(raw_b) > 0 { return hash_bytes(hash_mix(HASH_SEED, u64(Value_Kind.Number) | 0xFE00), raw_b), nil }
		return hash_mix(HASH_SEED, u64(Value_Kind.Number) | (u64(nf) << 8) | 0xFF0000), nil
	case .String:
		text, owned_buf, st := string_text_ex(v, buf, scratch)
		if st != .Ok { return 0, .Out_Of_Memory }
		res := hash_bytes(hash_mix(HASH_SEED, u64(Value_Kind.String)), transmute([]u8)text)
		if owned_buf != nil { delete(owned_buf, scratch) }
		return res, nil
	case .Bytes:
		data, owned_buf, st := bytes_ex(v, buf, scratch)
		if st != .Ok { return 0, .Out_Of_Memory }
		res := hash_bytes(hash_mix(HASH_SEED, HASH_TAG_BYTES), data)
		if owned_buf != nil { delete(owned_buf, scratch) }
		return res, nil
	}
	return 0, nil
}

@(private = "file", require_results)
equal_scalar :: proc(a, b: Value, k: Value_Kind, buf_a, buf_b: []u8, scratch: runtime.Allocator) -> (bool, runtime.Allocator_Error) {
	#partial switch k {
	case .Null, .False, .True:
		return true, nil
	case .Number:
		sa, oa, sta := number_text_ex(a, buf_a, scratch)
		if sta == .Out_Of_Memory { return false, .Out_Of_Memory }
		sb, ob, stb := number_text_ex(b, buf_b, scratch)
		if stb == .Out_Of_Memory {
			if oa { delete(sa, scratch) }
			return false, .Out_Of_Memory
		}
		eq := false
		if sta == .Ok && stb == .Ok {
			eq = decimal_compare(decimal_of(sa), decimal_of(sb)) == 0
		} else if sta == .Not_Number && stb == .Not_Number {
			nfa, rawa := number_special(a)
			nfb, rawb := number_special(b)
			if nfa != .None || nfb != .None {
				eq = nfa == nfb && nfa != .Nan
			} else if len(rawa) > 0 && len(rawb) > 0 {
				eq = slice.equal(rawa, rawb)
			}
		}
		if oa { delete(sa, scratch) }
		if ob { delete(sb, scratch) }
		return eq, nil
	case .String:
		sa, oa, sta := string_text_ex(a, buf_a, scratch)
		if sta != .Ok { return false, .Out_Of_Memory }
		sb, ob, stb := string_text_ex(b, buf_b, scratch)
		eq := stb == .Ok && sa == sb
		if oa != nil { delete(oa, scratch) }
		if ob != nil { delete(ob, scratch) }
		if stb != .Ok { return false, .Out_Of_Memory }
		return eq, nil
	case .Bytes:
		ba, oa, sta := bytes_ex(a, buf_a, scratch)
		if sta != .Ok { return false, .Out_Of_Memory }
		bb, ob, stb := bytes_ex(b, buf_b, scratch)
		eq := stb == .Ok && slice.equal(ba, bb)
		if oa != nil { delete(oa, scratch) }
		if ob != nil { delete(ob, scratch) }
		if stb != .Ok { return false, .Out_Of_Memory }
		return eq, nil
	}
	return false, nil
}

// Computes a canonical hash consistent with `value_equal`: `value_equal(a, b) => value_hash(a) == value_hash(b)`.
// `dups == .Default` honors each `Node_Ref` document's `format.dups` (`.Group`/`.First`, else `.Last`).
@(require_results)
value_hash :: proc(v: Value, dups := tape.Duplicates.Default, scratch := context.allocator) -> (u64, runtime.Allocator_Error) {
	k0 := value_kind(v)
	if k0 != .Array && k0 != .Object {
		buf: [128]u8 = ---
		return hash_scalar(v, k0, buf[:], scratch)
	}
	Frame_Kind :: enum u8 { Value, Array, Object }
	Frame :: struct {
		u:     struct #raw_union {
			val:     Value,
			elems:   []Value,
			members: []Flat_Member,
		},
		acc:   u64,
		key_h: u64,
		idx:   int,
		kind:  Frame_Kind,
		owned: bool,
	}
	when size_of(int) == 8 {
		#assert(size_of(Frame) == 56)
	}
	stack, serr := make([dynamic]Frame, 0, 16, scratch)
	if serr != nil { return 0, .Out_Of_Memory }
	defer {
		for &fr in stack {
			if fr.kind == .Array && fr.owned {
				delete(fr.u.elems, scratch)
			} else if fr.kind == .Object {
				free_members(fr.u.members, scratch)
			}
		}
		delete(stack)
	}
	if _, aerr := append(&stack, Frame{kind = .Value, u = {val = v}}); aerr != nil { return 0, .Out_Of_Memory }
	result, has_result := u64(0), false
	buf: [128]u8 = ---
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		switch top.kind {
		case .Value:
			cur := top.u.val
			pop(&stack)
			k := value_kind(cur)
			switch k {
			case .Null, .False, .True, .Number, .String, .Bytes:
				h, herr := hash_scalar(cur, k, buf[:], scratch)
				if herr != nil { return 0, herr }
				result, has_result = h, true
			case .Array:
				elems, owned, ok := collect_array(cur, scratch)
				if !ok { return 0, .Out_Of_Memory }
				if _, aerr := append(&stack, Frame{
					kind  = .Array,
					owned = owned,
					u     = {elems = elems},
					acc   = hash_mix(HASH_SEED, HASH_TAG_ARRAY | (u64(len(elems)) << 8)),
				}); aerr != nil {
					if owned { delete(elems, scratch) }
					return 0, .Out_Of_Memory
				}
				has_result = false
			case .Object:
				members, ok := collect_object(cur, dups, scratch)
				if !ok { return 0, .Out_Of_Memory }
				if _, aerr := append(&stack, Frame{
					kind = .Object,
					u    = {members = members},
					acc  = hash_mix(HASH_SEED, HASH_TAG_OBJECT | (u64(len(members)) << 8)),
				}); aerr != nil {
					free_members(members, scratch)
					return 0, .Out_Of_Memory
				}
				has_result = false
			}
		case .Array:
			if has_result { top.acc = hash_mix(top.acc, result); has_result = false }
			if top.idx < len(top.u.elems) {
				elem := top.u.elems[top.idx]
				top.idx += 1
				if _, aerr := append(&stack, Frame{kind = .Value, u = {val = elem}}); aerr != nil { return 0, .Out_Of_Memory }
			} else {
				result = top.acc
				if top.owned { delete(top.u.elems, scratch); top.owned = false }
				pop(&stack)
				has_result = true
			}
		case .Object:
			if has_result { top.acc += hash_mix(top.key_h, result); has_result = false }
			if top.idx < len(top.u.members) {
				m := top.u.members[top.idx]
				top.idx += 1
				top.key_h = hash_bytes(HASH_SEED, transmute([]u8)m.key)
				if _, aerr := append(&stack, Frame{kind = .Value, u = {val = m.val}}); aerr != nil { return 0, .Out_Of_Memory }
			} else {
				result = top.acc
				free_members(top.u.members, scratch)
				top.u.members = nil
				pop(&stack)
				has_result = true
			}
		}
	}
	return result, nil
}

// Deep structural equality across programmatic `Value`s and tape `Node_Ref`s.
// `dups == .Default` honors each `Node_Ref` document's `format.dups` (`.Group`/`.First`, else `.Last`).
@(require_results)
value_equal :: proc(a, b: Value, dups := tape.Duplicates.Default, scratch := context.allocator) -> (bool, runtime.Allocator_Error) {
	ka0, kb0 := value_kind(a), value_kind(b)
	if ka0 != kb0 { return false, nil }
	if ka0 != .Array && ka0 != .Object {
		buf_a, buf_b: [128]u8 = ---, ---
		return equal_scalar(a, b, ka0, buf_a[:], buf_b[:], scratch)
	}
	Pair :: struct { a, b: Value, ga, gb: [dynamic]Value }
	// Transfers virtual `.Group` backing slices out of `Flat_Member` into `Pair`, where they stay alive
	// via `cur_ga`/`cur_gb` until the popped pair's children have been queued.
	push_member_pair :: proc(work: ^[dynamic]Pair, x, y: ^Flat_Member) -> runtime.Allocator_Error {
		if _, aerr := append(work, Pair{a = x.val, b = y.val, ga = x.group, gb = y.group}); aerr != nil {
			return .Out_Of_Memory
		}
		x.group, y.group = nil, nil
		return nil
	}
	work, werr := make([dynamic]Pair, 0, 16, scratch)
	if werr != nil { return false, .Out_Of_Memory }
	cur_ga, cur_gb: [dynamic]Value
	defer {
		delete(cur_ga); delete(cur_gb)
		for &rem in work { delete(rem.ga); delete(rem.gb) }
		delete(work)
	}
	if _, aerr := append(&work, Pair{a = a, b = b}); aerr != nil { return false, .Out_Of_Memory }
	buf_a, buf_b: [128]u8 = ---, ---
	for len(work) > 0 {
		delete(cur_ga); delete(cur_gb)
		cur_ga, cur_gb = nil, nil
		p := pop(&work)
		cur_ga, cur_gb = p.ga, p.gb
		ka, kb := value_kind(p.a), value_kind(p.b)
		if ka != kb { return false, nil }
		switch ka {
		case .Null, .False, .True, .Number, .String, .Bytes:
			eq, eerr := equal_scalar(p.a, p.b, ka, buf_a[:], buf_b[:], scratch)
			if eerr != nil { return false, eerr }
			if !eq { return false, nil }
		case .Array:
			ea, oa, oka := collect_array(p.a, scratch)
			if !oka { return false, .Out_Of_Memory }
			eb, ob, okb := collect_array(p.b, scratch)
			if !okb {
				if oa { delete(ea, scratch) }
				return false, .Out_Of_Memory
			}
			same_len := len(ea) == len(eb)
			push_err: runtime.Allocator_Error
			if same_len {
				for i := len(ea) - 1; i >= 0; i -= 1 {
					if _, aerr := append(&work, Pair{a = ea[i], b = eb[i]}); aerr != nil { push_err = .Out_Of_Memory; break }
				}
			}
			if oa { delete(ea, scratch) }
			if ob { delete(eb, scratch) }
			if push_err != nil { return false, push_err }
			if !same_len { return false, nil }
		case .Object:
			ma, oka := collect_object(p.a, dups, scratch)
			if !oka { return false, .Out_Of_Memory }
			mb, okb := collect_object(p.b, dups, scratch)
			if !okb { free_members(ma, scratch); return false, .Out_Of_Memory }
			if len(ma) != len(mb) { free_members(ma, scratch); free_members(mb, scratch); return false, nil }
			match_ok := true
			mem_err: runtime.Allocator_Error
			if len(ma) <= 8 {
				for &x in ma {
					found := false
					for &y in mb {
						if x.key != y.key { continue }
						mem_err = push_member_pair(&work, &x, &y)
						found = true
						break
					}
					if mem_err != nil || !found { match_ok = false; break }
				}
			} else if by_key, merr := make(map[string]int, len(mb), scratch); merr != nil {
				mem_err = .Out_Of_Memory
			} else {
				for y, idx in mb {
					if ptr, ierr := map_insert(&by_key, y.key, idx); ierr != nil || ptr == nil {
						mem_err = .Out_Of_Memory
						break
					}
				}
				if mem_err == nil {
					for &x in ma {
						idx, found := by_key[x.key]
						if !found { match_ok = false; break }
						if mem_err = push_member_pair(&work, &x, &mb[idx]); mem_err != nil { break }
					}
				}
				delete(by_key)
			}
			free_members(ma, scratch); free_members(mb, scratch)
			if mem_err != nil { return false, mem_err }
			if !match_ok { return false, nil }
		}
	}
	return true, nil
}
