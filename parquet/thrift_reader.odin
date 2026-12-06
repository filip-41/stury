package parquet

import "stury:lib/core/tape"

// Pure-Odin Thrift Compact Protocol reader primitives and Parquet `PageHeader` decoders.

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
tr_uvarint :: proc "contextless" (r: ^Thrift_Reader) -> (v: u64, ok: bool) {
	shift := uint(0)
	for {
		b := tr_byte(r) or_return
		if shift >= 64 || (shift == 63 && b > 1) {
			return 0, false
		}
		v |= u64(b & 0x7F) << shift
		if b & 0x80 == 0 {
			return v, true
		}
		shift += 7
	}
}

@(private, require_results)
zigzag_decode_64 :: #force_inline proc "contextless" (u: u64) -> i64 {
	return i64((u >> 1) ~ -(u & 1))
}

@(private = "file", require_results)
zigzag_decode_32 :: #force_inline proc "contextless" (u: u32) -> i32 {
	return i32((u >> 1) ~ -(u & 1))
}

@(private = "file", require_results)
tr_i16 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i16, ok: bool) {
	u := tr_uvarint(r) or_return
	if u > 0xFFFF {
		return 0, false
	}
	return i16(zigzag_decode_32(u32(u))), true
}

@(private, require_results)
tr_i32 :: proc "contextless" (r: ^Thrift_Reader) -> (v: i32, ok: bool) {
	u := tr_uvarint(r) or_return
	if u > 0xFFFF_FFFF {
		return 0, false
	}
	return zigzag_decode_32(u32(u)), true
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

// Skips one unknown Thrift Compact value iteratively (max nesting 64, zero native recursion).
@(private, require_results)
tr_skip :: proc "contextless" (r: ^Thrift_Reader, root_ftype: u8) -> bool {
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
		case .List:
			if top.rem == 0 {
				sp -= 1
				continue
			}
			top.rem -= 1
			et := top.ftype
			if et == CT_BOOL_TRUE || et == CT_BOOL_FALSE {
				if _, bok := tr_byte(r); !bok { return false }
				continue
			}
			if sp > MAX_SKIP_DEPTH { return false }
			stack[sp] = {kind = .Value, ftype = et}
			sp += 1
		case .Map_Key:
			if top.rem == 0 {
				sp -= 1
				continue
			}
			kt := top.ftype
			top.kind = .Map_Val
			if kt == CT_BOOL_TRUE || kt == CT_BOOL_FALSE {
				if _, bok := tr_byte(r); !bok { return false }
				continue
			}
			if sp > MAX_SKIP_DEPTH { return false }
			stack[sp] = {kind = .Value, ftype = kt}
			sp += 1
		case .Map_Val:
			vt := top.vt
			top.rem -= 1
			top.kind = .Map_Key
			if vt == CT_BOOL_TRUE || vt == CT_BOOL_FALSE {
				if _, bok := tr_byte(r); !bok { return false }
				continue
			}
			if sp > MAX_SKIP_DEPTH { return false }
			stack[sp] = {kind = .Value, ftype = vt}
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
					stack[sp] = {kind = .List, ftype = et, rem = count}
					sp += 1
				}
			case CT_MAP:
				count, ok := tr_uvarint(r)
				if !ok { return false }
				if count == 0 { continue }
				kv, kv_ok := tr_byte(r)
				if !kv_ok || count > u64(len(r.buf) - r.pos) { return false }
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

@(private, require_results)
decode_page_header :: proc(buf: []u8, at: u64) -> (ph: Page_Header, consumed: int, err: tape.Error) {
	r := Thrift_Reader{buf = buf}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(&r, &last)
		if !ok { return {}, 0, fault_at(at, .Bad_Page) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok { return {}, 0, fault_at(at, .Bad_Page) }
			ph.type = Page_Type(v)
		case 2:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok || v < 0 { return {}, 0, fault_at(at, .Bad_Page) }
			ph.uncompressed_page_size = v
		case 3:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok || v < 0 { return {}, 0, fault_at(at, .Bad_Page) }
			ph.compressed_page_size = v
		case 4:
			if ft != CT_I32 { return {}, 0, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(&r)
			if !vok { return {}, 0, fault_at(at, .Bad_Page) }
			ph.crc = v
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
		case 1:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_values = v
		case 2:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.encoding = Encoding(v)
		case 3:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.definition_level_encoding = Encoding(v)
		case 4:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.repetition_level_encoding = Encoding(v)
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
		case 1:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_values = v
		case 2:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.encoding = Encoding(v)
		case 3:
			if ft != CT_BOOL_TRUE && ft != CT_BOOL_FALSE { return {}, fault_at(at, .Bad_Page) }
			h.is_sorted = ft == CT_BOOL_TRUE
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
		case 1:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_values = v
		case 2:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_nulls = v
		case 3:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.num_rows = v
		case 4:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(at, .Bad_Page) }
			h.encoding = Encoding(v)
		case 5:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.definition_levels_byte_length = v
		case 6:
			if ft != CT_I32 { return {}, fault_at(at, .Bad_Page) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(at, .Bad_Page) }
			h.repetition_levels_byte_length = v
		case 7:
			if ft != CT_BOOL_TRUE && ft != CT_BOOL_FALSE { return {}, fault_at(at, .Bad_Page) }
			h.is_compressed = ft == CT_BOOL_TRUE
		case:
			if !tr_skip(r, ft) { return {}, fault_at(at, .Bad_Page) }
		}
	}
	return h, nil
}
