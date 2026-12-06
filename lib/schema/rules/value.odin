package rules

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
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
string_text_ex :: proc(v: Value, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: tape.Text_Decode_Status) {
	#partial switch x in v {
	case string: return x, nil, .Ok
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return "", nil, .Undecodable }
		t := x.doc.nodes[x.node]
		if t.kind != .String && t.kind != .Plain { return "", nil, .Undecodable }
		return tape.decode_text(x.doc, t, buf, allocator)
	}
	return "", nil, .Undecodable
}

@(private, require_results)
bytes_ex :: proc(v: Value, buf: []u8, allocator: runtime.Allocator) -> (b: []u8, owned: []u8, status: tape.Text_Decode_Status) {
	#partial switch x in v {
	case Bytes: return ([]u8)(x), nil, .Ok
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return nil, nil, .Undecodable }
		t := x.doc.nodes[x.node]
		if t.kind != .Bytes { return nil, nil, .Undecodable }
		t.role = .Value
		s, own, st := tape.decode_text(x.doc, t, buf, allocator)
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
decimal_span_text :: #force_inline proc(raw: string, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: bool, status: Number_Status) {
	if valid_decimal_text(raw) { return raw, false, .Ok }
	ns, nown, nstat := spell.normalize_decimal_text_ex(raw, buf, allocator)
	switch nstat {
	case .Ok:            return ns, nown, .Ok
	case .Out_Of_Memory: return "", false, .Out_Of_Memory
	case .Invalid:       return "", false, .Not_Number
	}
	return "", false, .Not_Number
}

@(private = "file", require_results)
decode_decimal_node :: proc(doc: ^tape.Document, t: tape.Token, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: bool, status: Number_Status) {
	tk := t
	tk.role = .Key
	raw_s, raw_buf, rstat := tape.decode_text(doc, tk, buf, allocator)
	if rstat != .Ok { return "", false, .Out_Of_Memory if rstat == .Out_Of_Memory else .Not_Number }
	if valid_decimal_text(raw_s) {
		if raw_buf == nil { return raw_s, false, .Ok }
		out, own, ok := own_decoded_bytes(raw_s, raw_buf, allocator)
		if !ok { return "", false, .Out_Of_Memory }
		return out, own, .Ok
	}
	// Pass `nil` if `raw_s` aliases `buf` so `normalize_decimal_text_ex` never overwrites its own input.
	ns, nown, nstat := spell.normalize_decimal_text_ex(raw_s, nil if tape.aliases_buf(raw_s, buf) else buf, allocator)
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
	case i64:         return format_i64_num(x, buf, allocator)
	case u64:         return format_u64_num(x, buf, allocator)
	case f64:         return format_f64_num(x, buf, allocator)
	case Number_Text: return decimal_span_text(x.text, buf, allocator)
	case Node_Ref:
		if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) { return "", false, .Not_Number }
		t := x.doc.nodes[x.node]
		if t.kind != .Number { return "", false, .Not_Number }
		if (t.spelling & tape.NUMBER_KIND) == 0 {
			ds, down, dstat := decimal_span_text(string(tape.span_bytes(x.doc, t.lo, t.n)), buf, allocator)
			if dstat != .Not_Number { return ds, down, dstat }
		} else if x.doc.format != nil && x.doc.format.number != nil {
			if num, nok := tape.node_number(x.doc, x.node); nok {
				switch num.kind {
				case .Int:  return format_i64_num(i64(num.bits), buf, allocator)
				case .Uint: return format_u64_num(num.bits, buf, allocator)
				case .Float:
					f := transmute(f64)num.bits
					if math.is_nan(f) || math.is_inf(f, 0) { return "", false, .Not_Number }
					if .Binary not_in x.doc.format.caps {
						ds, down, dstat := decimal_span_text(string(tape.span_bytes(x.doc, t.lo, t.n)), buf, allocator)
						if dstat != .Not_Number { return ds, down, dstat }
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

// Returns normalized decimal text for numeric `v`. `buf` is caller scratch; when `owned == true` the caller must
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
node_text_alloc :: #force_inline proc(doc: ^tape.Document, t: tape.Token, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned, ok: bool) {
	decoded, mem_buf, status := tape.decode_text(doc, t, buf, allocator)
	if status != .Ok { return "", false, false }
	if mem_buf == nil { return decoded, false, true }
	return own_decoded_bytes(decoded, mem_buf, allocator)
}

// Appends `item` to an inline stack buffer `[N]T`, spilling once into heap `overflow` when full.
// Guards against `mem.nil_allocator()` silently returning `(nil, nil)` without growing.
@(private, require_results)
stack_push :: proc(ib: ^[$N]$T, sp: ^int, hs: ^[dynamic]T, item: T) -> runtime.Allocator_Error {
	if len(hs^) == 0 && sp^ < N {
		ib[sp^] = item
		sp^ += 1
		return nil
	}
	if len(hs^) == 0 && sp^ > 0 {
		need := sp^ + 16
		if reserve(hs, need) != nil || cap(hs^) < need { return .Out_Of_Memory }
		_, _ = append(hs, ..ib[:sp^])
		sp^ = 0
	}
	prev := len(hs^)
	if _, aerr := append(hs, item); aerr != nil || len(hs^) != prev + 1 { return .Out_Of_Memory }
	return nil
}
