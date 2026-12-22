package parquet

import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Thrift Compact Protocol reader primitives and Parquet `PageHeader` decoders.

@(private)
Thrift_Reader :: struct {
	buf: []u8,
	pos: int,
}

@(private, require_results)
tr_byte :: #force_inline proc "contextless" (r: ^Thrift_Reader) -> (b: u8, ok: bool) #no_bounds_check {
	if r.pos >= len(r.buf) {
		return 0, false
	}
	b = r.buf[r.pos]
	r.pos += 1
	return b, true
}

@(private, require_results)
tr_uvarint :: #force_inline proc "contextless" (r: ^Thrift_Reader) -> (v: u64, ok: bool) {
	return kernel.read_uvarint(r.buf, &r.pos)
}

@(private, require_results)
zigzag_decode_64 :: #force_inline proc "contextless" (u: u64) -> i64 {
	return i64((u >> 1) ~ -(u & 1))
}

@(private = "file", require_results)
tr_i16 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i16, ok: bool) {
	v32 := tr_i32(r) or_return
	if v32 < i32(min(i16)) || v32 > i32(max(i16)) {
		return 0, false
	}
	return i16(v32), true
}

@(private, require_results)
tr_i32 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i32, ok: bool) {
	u := tr_uvarint(r) or_return
	if u > 0xFFFF_FFFF {
		return 0, false
	}
	return i32(zigzag_decode_64(u)), true
}

@(private, require_results)
tr_i64 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i64, ok: bool) {
	u := tr_uvarint(r) or_return
	return zigzag_decode_64(u), true
}

@(private, require_results)
tr_bytes :: proc "contextless" (r: ^Thrift_Reader) -> (out: []u8, ok: bool) #no_bounds_check {
	n := tr_uvarint(r) or_return
	if n > u64(len(r.buf) - r.pos) {
		return nil, false
	}
	out = r.buf[r.pos:][:int(n)]
	r.pos += int(n)
	return out, true
}

@(private, require_results)
tr_field_header :: proc "contextless" (r: ^Thrift_Reader, last_id: ^i16) -> (field_id: i16, ftype: u8, ok: bool) {
	b := tr_byte(r) or_return
	if b == CT_STOP {
		return 0, CT_STOP, true
	}
	ftype = b & 0x0F
	delta := i16((b >> 4) & 0x0F)
	if delta != 0 {
		if int(last_id^) + int(delta) > int(max(i16)) {
			return 0, 0, false
		}
		field_id = last_id^ + delta
	} else {
		field_id = tr_i16(r) or_return
	}
	last_id^ = field_id
	return field_id, ftype, true
}

@(private, require_results)
tr_list_header :: proc "contextless" (r: ^Thrift_Reader) -> (elem_type: u8, count: int, ok: bool) {
	b := tr_byte(r) or_return
	elem_type = b & 0x0F
	sz := int((b >> 4) & 0x0F)
	if sz == 15 {
		u := tr_uvarint(r) or_return
		if u > u64(max(i32)) {
			return 0, 0, false
		}
		count = int(u)
	} else {
		count = sz
	}
	return elem_type, count, true
}

@(private, require_results)
tr_skip_prim_list :: #force_inline proc "contextless" (r: ^Thrift_Reader, et: u8, count: int, steps: ^u64, max_steps: u64) -> (handled: bool, ok: bool) {
	charge :: #force_inline proc "contextless" (n: int, steps: ^u64, max_steps: u64) -> bool {
		if max_steps > 0 && steps != nil {
			if u64(n) > max_steps - min(steps^, max_steps) {
				steps^ = max_steps + 1
				return false
			}
			steps^ += u64(n)
		}
		return true
	}
	switch et {
	case CT_BOOL_TRUE, CT_BOOL_FALSE, CT_BYTE:
		if !charge(count, steps, max_steps) { return true, false }
		r.pos += count
	case CT_I16, CT_I32, CT_I64:
		if !charge(count, steps, max_steps) { return true, false }
		for _ in 0 ..< count {
			if _, uok := tr_uvarint(r); !uok { return true, false }
		}
	case CT_DOUBLE:
		if count > (len(r.buf) - r.pos) / 8 { return true, false }
		if !charge(count, steps, max_steps) { return true, false }
		r.pos += count * 8
	case CT_UUID:
		if count > (len(r.buf) - r.pos) / 16 { return true, false }
		if !charge(count, steps, max_steps) { return true, false }
		r.pos += count * 16
	case CT_BINARY:
		if !charge(count, steps, max_steps) { return true, false }
		for _ in 0 ..< count {
			if _, bok := tr_bytes(r); !bok { return true, false }
		}
	case:
		return false, false
	}
	return true, true
}

// Skips one unknown Thrift Compact value iteratively (max nesting 64).
@(private, require_results)
tr_skip :: proc "contextless" (r: ^Thrift_Reader, root_ftype: u8, steps: ^u64 = nil, max_steps: u64 = 0) -> bool {
	Skip_Kind :: enum u8 {
		Value,
		Struct,
		List,
		Map_Key,
		Map_Val,
	}
	Skip_Frame :: struct {
		kind:    Skip_Kind,
		ftype:   u8,
		vt:      u8,
		last_id: i16,
		rem:     int,
	}
	MAX_SKIP_DEPTH :: 64
	stack: [MAX_SKIP_DEPTH + 1]Skip_Frame = ---
	sp := 1
	stack[0] = {kind = .Value, ftype = root_ftype}

	for sp > 0 {
		if max_steps > 0 && steps != nil {
			steps^ += 1
			if steps^ > max_steps { return false }
		}
		top := &stack[sp - 1]
		switch top.kind {
		case .Struct:
			_, ft, ok := tr_field_header(r, &top.last_id)
			if !ok { return false }
			if ft == CT_STOP {
				sp -= 1
				continue
			}
			if sp > MAX_SKIP_DEPTH { return false }
			stack[sp] = {kind = .Value, ftype = ft}
			sp += 1
		case .List, .Map_Key, .Map_Val:
			et: u8
			if top.kind == .Map_Val {
				et = top.vt
				top.rem -= 1
				top.kind = .Map_Key
			} else {
				if top.rem == 0 {
					sp -= 1
					continue
				}
				et = top.ftype
				if top.kind == .List {
					top.rem -= 1
				} else {
					top.kind = .Map_Val
				}
			}
			if et == CT_BOOL_TRUE || et == CT_BOOL_FALSE {
				if _, bok := tr_byte(r); !bok { return false }
				continue
			}
			if sp > MAX_SKIP_DEPTH { return false }
			stack[sp] = {kind = .Value, ftype = et}
			sp += 1
		case .Value:
			ft := top.ftype
			sp -= 1
			switch ft {
			case CT_BOOL_TRUE, CT_BOOL_FALSE:
			case CT_BYTE:
				if _, ok := tr_byte(r); !ok { return false }
			case CT_I16, CT_I32, CT_I64:
				if _, ok := tr_uvarint(r); !ok { return false }
			case CT_DOUBLE:
				if len(r.buf) - r.pos < 8 { return false }
				r.pos += 8
			case CT_BINARY:
				if _, ok := tr_bytes(r); !ok { return false }
			case CT_UUID:
				if len(r.buf) - r.pos < 16 { return false }
				r.pos += 16
			case CT_LIST, CT_SET:
				et, count, ok := tr_list_header(r)
				if !ok || count < 0 || count > len(r.buf) - r.pos { return false }
				if count > 0 {
					if sp > MAX_SKIP_DEPTH { return false }
					handled, hok := tr_skip_prim_list(r, et, count, steps, max_steps)
					if handled {
						if !hok { return false }
					} else {
						stack[sp] = {kind = .List, ftype = et, rem = count}
						sp += 1
					}
				}
			case CT_MAP:
				count, ok := tr_uvarint(r)
				if !ok { return false }
				if count == 0 { continue }
				kv, kv_ok := tr_byte(r)
				if !kv_ok || count > u64(len(r.buf) - r.pos) / 2 { return false }
				if sp > MAX_SKIP_DEPTH { return false }
				stack[sp] = {kind = .Map_Key, ftype = (kv >> 4) & 0x0F, vt = kv & 0x0F, rem = int(count)}
				sp += 1
			case CT_STRUCT:
				if sp > MAX_SKIP_DEPTH { return false }
				stack[sp] = {kind = .Struct}
				sp += 1
			case:
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
tr_expect_i32 :: #force_inline proc "contextless" (r: ^Thrift_Reader, ft: u8, at: u64, non_neg := false) -> (i32, tape.Error) {
	if ft != CT_I32 { return 0, fault_at(at, .Bad_Page) }
	v, ok := tr_i32(r)
	if !ok || (non_neg && v < 0) { return 0, fault_at(at, .Bad_Page) }
	return v, nil
}

@(private, require_results)
decode_page_header :: proc(buf: []u8, at: u64) -> (ph: Page_Header, consumed: int, err: tape.Error) {
	r := Thrift_Reader{buf = buf}
	last := i16(0)
	seen := u32(0)
	for {
		fid, ft, ok := tr_field_header(&r, &last)
		if !ok { return {}, 0, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		if fid >= 1 && fid <= 8 {
			bit := u32(1) << uint(fid)
			if seen & bit != 0 { return {}, 0, fault_at(at, .Bad_Page) }
			seen |= bit
		}
		switch fid {
		case 1: ph.type = Page_Type(tr_expect_i32(&r, ft, at) or_return)
		case 2: ph.uncompressed_page_size = tr_expect_i32(&r, ft, at, true) or_return
		case 3: ph.compressed_page_size = tr_expect_i32(&r, ft, at, true) or_return
		case 4:
			ph.crc = tr_expect_i32(&r, ft, at) or_return
			ph.has_crc = true
		case 5:
			if ft != CT_STRUCT { return {}, 0, fault_at(at, .Bad_Page) }
			ph.data_v1 = decode_data_page_header_v1(&r, at) or_return
			ph.has_data_v1 = true
		case 7:
			if ft != CT_STRUCT { return {}, 0, fault_at(at, .Bad_Page) }
			ph.dict = decode_dict_page_header(&r, at) or_return
			ph.has_dict = true
		case 8:
			if ft != CT_STRUCT { return {}, 0, fault_at(at, .Bad_Page) }
			ph.data_v2 = decode_data_page_header_v2(&r, at) or_return
			ph.has_data_v2 = true
		case:
			if !tr_skip(&r, ft) { return {}, 0, fault_at(at, .Bad_Page) }
		}
	}
	if seen & 0b1110 != 0b1110 { return {}, 0, fault_at(at, .Bad_Page) }
	return ph, r.pos, nil
}

@(private = "file", require_results)
decode_data_page_header_v1 :: proc(r: ^Thrift_Reader, at: u64) -> (h: Data_Page_Header, err: tape.Error) {
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1: h.num_values = tr_expect_i32(r, ft, at, true) or_return
		case 2: h.encoding = Encoding(tr_expect_i32(r, ft, at) or_return)
		case 3: h.definition_level_encoding = Encoding(tr_expect_i32(r, ft, at) or_return)
		case 4: h.repetition_level_encoding = Encoding(tr_expect_i32(r, ft, at) or_return)
		case:
			if !tr_skip(r, ft) { return {}, fault_at(at, .Bad_Page) }
		}
	}
	return h, nil
}

@(private = "file", require_results)
decode_dict_page_header :: proc(r: ^Thrift_Reader, at: u64) -> (h: Dictionary_Page_Header, err: tape.Error) {
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1: h.num_values = tr_expect_i32(r, ft, at, true) or_return
		case 2: h.encoding = Encoding(tr_expect_i32(r, ft, at) or_return)
		case:
			if !tr_skip(r, ft) { return {}, fault_at(at, .Bad_Page) }
		}
	}
	return h, nil
}

@(private = "file", require_results)
decode_data_page_header_v2 :: proc(r: ^Thrift_Reader, at: u64) -> (h: Data_Page_Header_V2, err: tape.Error) {
	h.is_compressed = true // per parquet.thrift spec default
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1: h.num_values = tr_expect_i32(r, ft, at, true) or_return
		case 2: h.num_nulls = tr_expect_i32(r, ft, at, true) or_return
		case 3: h.num_rows = tr_expect_i32(r, ft, at, true) or_return
		case 4: h.encoding = Encoding(tr_expect_i32(r, ft, at) or_return)
		case 5: h.definition_levels_byte_length = tr_expect_i32(r, ft, at, true) or_return
		case 6: h.repetition_levels_byte_length = tr_expect_i32(r, ft, at, true) or_return
		case 7:
			if ft != CT_BOOL_TRUE && ft != CT_BOOL_FALSE { return {}, fault_at(at, .Bad_Page) }
			h.is_compressed = ft == CT_BOOL_TRUE
		case:
			if !tr_skip(r, ft) { return {}, fault_at(at, .Bad_Page) }
		}
	}
	return h, nil
}
