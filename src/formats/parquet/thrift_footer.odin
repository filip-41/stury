package parquet

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Apache Parquet `FileMetaData` Thrift footer decoder with memory- and step-budget accounting.

// Extracts owned `[]Schema_Element` and `[]Key_Value` metadata from a Parquet buffer's footer without decoding pages.
// Free with `destroy_schema_elements(elems, allocator)` and `destroy_key_value_metadata(kvs, allocator)`.
@(require_results)
extract_schema_and_metadata :: proc(src: []u8, allocator := context.allocator, budget := tape.Budget{}) -> (elems: []Schema_Element, kvs: []Key_Value, err: tape.Error) {
	mem_used := u64(0)
	meta := parse_footer(src, allocator, budget, &mem_used, nil, {.Kv_Meta, .Skip_RGs}) or_return
	defer destroy_file_meta(&meta)
	elems = meta.schema
	meta.schema = nil
	cloned_elems := 0
	defer if err != nil {
		for j in 0 ..< cloned_elems {
			delete(elems[j].name, allocator)
		}
		delete(elems, allocator)
	}
	for &se in elems {
		tape.charge_meta_mem(&mem_used, u64(len(se.name)), budget, 0) or_return
		cp, aerr := strings.clone(se.name, allocator)
		if aerr != nil { return nil, nil, aerr }
		se.name = cp
		cloned_elems += 1
	}
	kvs = meta.key_value_metadata
	meta.key_value_metadata = nil
	cloned_kvs := 0
	defer if err != nil {
		for j in 0 ..< cloned_kvs {
			delete(kvs[j].key, allocator)
			delete(kvs[j].value, allocator)
		}
		delete(kvs, allocator)
	}
	for &kv in kvs {
		tape.charge_meta_mem(&mem_used, u64(len(kv.key)), budget, 0) or_return
		tape.charge_meta_mem(&mem_used, u64(len(kv.value)), budget, 0) or_return
		kc, kerr := strings.clone(kv.key, allocator)
		if kerr != nil { return nil, nil, kerr }
		vc, verr := strings.clone(kv.value, allocator)
		if verr != nil {
			delete(kc, allocator)
			return nil, nil, verr
		}
		kv.key = kc
		kv.value = vc
		cloned_kvs += 1
	}
	return elems, kvs, nil
}

// Parses the Parquet footer (`FileMetaData`) without touching any row group pages.
// String and byte fields in `meta` borrow directly from `src`; `src` must outlive `meta`.
@(private, require_results)
parse_footer :: proc(
	src: []u8,
	allocator := context.allocator,
	budget := tape.Budget{},
	mem_used_out: ^u64 = nil,
	steps_out: ^u64 = nil,
	flags := Footer_Flags{.Kv_Meta, .Encodings, .Stats},
) -> (meta: File_Meta_Data, err: tape.Error) {
	if len(src) < 12 {
		return {}, fault_at(0, .Bad_Magic)
	}
	if string(src[:4]) != MAGIC || string(src[len(src) - 4:]) != MAGIC {
		return {}, fault_at(0, .Bad_Magic)
	}
	flen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[len(src) - 8:]))))
	if flen == 0 || flen > u64(len(src) - 12) {
		return {}, fault_at(u64(len(src) - 8), .Bad_Footer)
	}
	footer_off := len(src) - 8 - int(flen)
	r := Thrift_Reader{buf = src[footer_off:][:int(flen)]}
	mem_used := u64(0)
	steps := u64(0)
	steps_p := steps_out if steps_out != nil else &steps
	meta, err = decode_file_meta_data(&r, u64(footer_off), budget, &mem_used, steps_p, allocator, flags)
	if err == nil && r.pos != len(r.buf) {
		destroy_file_meta(&meta)
		err = fault_at(u64(footer_off + r.pos), .Bad_Footer)
	}
	if mem_used_out != nil {
		mem_used_out^ = mem_used
	}
	return meta, err
}

@(private = "file", require_results)
tr_skip_checked :: #force_inline proc "contextless" (r: ^Thrift_Reader, ft: u8, base_at: u64, budget: tape.Budget, steps: ^u64) -> tape.Error {
	if !tr_skip(r, ft, steps, budget.steps) {
		if budget.steps > 0 && steps^ > budget.steps {
			return tape.Exceeded{at = base_at, kind = .Steps}
		}
		return fault_at(base_at, .Bad_Thrift)
	}
	return nil
}

@(private = "file", require_results)
tr_skip_list_of :: proc "contextless" (r: ^Thrift_Reader, ft, want_et: u8, base_at: u64, budget: tape.Budget, steps: ^u64) -> tape.Error {
	if ft != CT_LIST { return fault_at(base_at, .Bad_Thrift) }
	et, count, lok := tr_list_header(r)
	if !lok || et != want_et || count < 0 || count > len(r.buf) - r.pos {
		return fault_at(base_at, .Bad_Thrift)
	}
	if count == 0 { return nil }
	if handled, ok := tr_skip_prim_list(r, want_et, count, steps, budget.steps); handled {
		if !ok {
			if budget.steps > 0 && steps^ > budget.steps {
				return tape.Exceeded{at = base_at, kind = .Steps}
			}
			return fault_at(base_at, .Bad_Thrift)
		}
		return nil
	}
	if want_et == CT_STRUCT {
		for _ in 0 ..< count {
			tape.step_charge(steps, budget.steps, 1, base_at) or_return
			tr_skip_checked(r, CT_STRUCT, base_at, budget, steps) or_return
		}
		return nil
	}
	return fault_at(base_at, .Bad_Thrift)
}

@(private = "file", require_results)
mark_seen :: #force_inline proc "contextless" (seen: ^u32, fid: i16, max_fid: i16, base_at: u64) -> tape.Error {
	if fid >= 1 && fid <= max_fid {
		bit := u32(1) << uint(fid)
		if seen^ & bit != 0 {
			return fault_at(base_at, .Bad_Thrift)
		}
		seen^ |= bit
	}
	return nil
}

@(private = "file", require_results)
decode_borrowed_string :: #force_inline proc "contextless" (
	r: ^Thrift_Reader,
	ft: u8,
	dst: ^string,
	base_at: u64,
	check_u32 := false,
) -> tape.Error {
	if ft != CT_BINARY { return fault_at(base_at, .Bad_Thrift) }
	raw, bok := tr_bytes(r)
	if !bok || (check_u32 && u64(len(raw)) > u64(max(u32))) {
		return fault_at(base_at, .Bad_Thrift)
	}
	dst^ = string(raw)
	return nil
}

@(private = "file", require_results)
decode_struct_list :: proc(
	r: ^Thrift_Reader,
	ft: u8,
	dst: ^[]$T,
	base_at: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	steps: ^u64,
	a: runtime.Allocator,
	flags: Footer_Flags,
	elem_fn: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, steps: ^u64, a: runtime.Allocator, flags: Footer_Flags) -> (T, tape.Error),
) -> tape.Error {
	if ft != CT_LIST { return fault_at(base_at, .Bad_Thrift) }
	et, count, lok := tr_list_header(r)
	if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos {
		return fault_at(base_at, .Bad_Thrift)
	}
	if count == 0 {
		return nil
	}
	tape.charge_meta_mem(mem_used, u64(count) * size_of(T), budget, base_at) or_return
	elems, aerr := make([]T, count, a)
	if aerr != nil { return aerr }
	dst^ = elems
	for i in 0 ..< count {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		dst^[i] = elem_fn(r, base_at, budget, mem_used, steps, a, flags) or_return
	}
	return nil
}

@(private = "file", require_results)
decode_column_order :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, _: ^u64, steps: ^u64, _: runtime.Allocator, _: Footer_Flags) -> (co: Column_Order, err: tape.Error) {
	last := i16(0)
	seen_arm := false
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return .Unknown, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		if fid == 1 && ft == CT_STRUCT && !seen_arm {
			co = .Type_Defined
			seen_arm = true
		} else {
			seen_arm = true
			co = .Unknown
		}
		tr_skip_checked(r, ft, base_at, budget, steps) or_return
	}
	return co, nil
}

@(private = "file", require_results)
decode_file_meta_data :: #force_no_inline proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, steps: ^u64, a: runtime.Allocator, flags: Footer_Flags) -> (out: File_Meta_Data, err: tape.Error) {
	m := File_Meta_Data{allocator = a, rg_col_count = -1}
	defer if err != nil {
		destroy_file_meta(&m)
	}
	last := i16(0)
	seen := u32(0)
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		mark_seen(&seen, fid, 7, base_at) or_return
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			m.version = v
		case 2:
			decode_struct_list(r, ft, &m.schema, base_at, budget, mem_used, steps, a, flags, decode_schema_element) or_return
		case 3:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			m.num_rows = v
		case 4:
			if .Skip_RGs in flags {
				if ft != CT_LIST { return {}, fault_at(base_at, .Bad_Thrift) }
				et, count, lok := tr_list_header(r)
				if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos {
					return {}, fault_at(base_at, .Bad_Thrift)
				}
				m.rg_count = count
				for _ in 0 ..< count {
					tape.step_charge(steps, budget.steps, 1, base_at) or_return
					rg, rg_cols := decode_row_group_counted(r, base_at, budget, mem_used, steps, a, flags) or_return
					if rg.num_rows < 0 || rg.num_rows > i64(max(int)) || rg.num_rows > max(i64) - m.rg_row_sum {
						m.rg_meta_invalid = true
					} else {
						m.rg_row_sum += rg.num_rows
					}
					if m.rg_col_count < 0 {
						m.rg_col_count = rg_cols
					} else if m.rg_col_count != rg_cols {
						m.rg_meta_invalid = true
					}
				}
			} else {
				decode_struct_list(r, ft, &m.row_groups, base_at, budget, mem_used, steps, a, flags, decode_row_group) or_return
			}
		case 5:
			if .Kv_Meta in flags {
				decode_struct_list(r, ft, &m.key_value_metadata, base_at, budget, mem_used, steps, a, flags, decode_key_value) or_return
			} else {
				if ft != CT_LIST { return {}, fault_at(base_at, .Bad_Thrift) }
				et, count, lok := tr_list_header(r)
				if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos {
					return {}, fault_at(base_at, .Bad_Thrift)
				}
				for _ in 0 ..< count {
					tape.step_charge(steps, budget.steps, 1, base_at) or_return
					_ = decode_key_value(r, base_at, budget, mem_used, steps, a, flags) or_return
				}
			}
		case 6:
			decode_borrowed_string(r, ft, &m.created_by, base_at) or_return
		case 7:
			if .Stats in flags {
				decode_struct_list(r, ft, &m.column_orders, base_at, budget, mem_used, steps, a, flags, decode_column_order) or_return
			} else {
				tr_skip_list_of(r, ft, CT_STRUCT, base_at, budget, steps) or_return
			}
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	if seen & 0b11110 != 0b11110 {
		return {}, fault_at(base_at, .Bad_Thrift)
	}
	if len(m.schema) == 0 {
		return {}, fault_at(base_at, .Bad_Schema)
	}
	return m, nil
}

@(private = "file", require_results)
decode_key_value :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, _: ^u64, steps: ^u64, _: runtime.Allocator, _: Footer_Flags) -> (out: Key_Value, err: tape.Error) {
	kv: Key_Value
	last := i16(0)
	seen := u32(0)
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		mark_seen(&seen, fid, 2, base_at) or_return
		switch fid {
		case 1:
			decode_borrowed_string(r, ft, &kv.key, base_at) or_return
		case 2:
			decode_borrowed_string(r, ft, &kv.value, base_at) or_return
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	if seen & 0b10 == 0 {
		return {}, fault_at(base_at, .Bad_Thrift)
	}
	return kv, nil
}

@(private = "file", require_results)
decode_schema_element :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, _: ^u64, steps: ^u64, _: runtime.Allocator, _: Footer_Flags) -> (out: Schema_Element, err: tape.Error) {
	se := Schema_Element{repetition = .None, converted = .None}
	last := i16(0)
	seen := u32(0)
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		mark_seen(&seen, fid, 10, base_at) or_return
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok || v < 0 || v > 7 { return {}, fault_at(base_at, .Bad_Thrift) }
			se.phys_type = Physical_Type(v)
			se.has_type = true
		case 2:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			se.type_length = v
		case 3:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok || v < 0 || v > 2 { return {}, fault_at(base_at, .Bad_Thrift) }
			se.repetition = Repetition_Type(v)
		case 4:
			decode_borrowed_string(r, ft, &se.name, base_at, check_u32 = true) or_return
		case 5:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			se.num_children = v
			se.has_children = true
		case 6:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok || v < 0 || v > 21 { return {}, fault_at(base_at, .Bad_Thrift) }
			se.converted = Converted_Type(v)
		case 7:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.scale = v
		case 8:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.precision = v
		case 10:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			se.logical = decode_logical_type(r, base_at, budget, steps) or_return
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	if seen & (1 << 4) == 0 {
		return {}, fault_at(base_at, .Bad_Thrift)
	}
	return se, nil
}

@(private = "file", rodata)
EMPTY_LT_KIND := [15]Logical_Kind{
	1  = .String,
	2  = .Map,
	3  = .List,
	4  = .Enum,
	6  = .Date,
	11 = .Null,
	12 = .Json,
	13 = .Bson,
	14 = .Uuid,
}

@(private = "file", require_results)
decode_logical_type :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, steps: ^u64) -> (lt: Logical_Type, err: tape.Error) {
	last := i16(0)
	seen_kind := false
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		if fid >= 1 && fid <= 14 {
			if seen_kind { return {}, fault_at(base_at, .Bad_Thrift) }
			seen_kind = true
		}
		if fid >= 1 && fid < len(EMPTY_LT_KIND) && EMPTY_LT_KIND[fid] != .None {
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = EMPTY_LT_KIND[fid]
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
			continue
		}
		switch fid {
		case 5:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Decimal
			dlast := i16(0)
			dseen := u32(0)
			for {
				tape.step_charge(steps, budget.steps, 1, base_at) or_return
				dfid, dft, dok := tr_field_header(r, &dlast)
				if !dok { return {}, fault_at(base_at, .Bad_Thrift) }
				if dft == CT_STOP { break }
				mark_seen(&dseen, dfid, 2, base_at) or_return
				switch dfid {
				case 1:
					if dft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
					v, vok := tr_i32(r)
					if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.scale = v
				case 2:
					if dft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
					v, vok := tr_i32(r)
					if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.precision = v
				case:
					tr_skip_checked(r, dft, base_at, budget, steps) or_return
				}
			}
			if dseen & 0b110 != 0b110 { return {}, fault_at(base_at, .Bad_Thrift) }
		case 7, 8:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Time if fid == 7 else .Timestamp
			tlast := i16(0)
			tseen := u32(0)
			has_unit := false
			for {
				tape.step_charge(steps, budget.steps, 1, base_at) or_return
				tfid, tft, tok := tr_field_header(r, &tlast)
				if !tok { return {}, fault_at(base_at, .Bad_Thrift) }
				if tft == CT_STOP { break }
				mark_seen(&tseen, tfid, 2, base_at) or_return
				if tfid == 1 {
					if tft != CT_BOOL_TRUE && tft != CT_BOOL_FALSE { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.is_utc = tft == CT_BOOL_TRUE
				} else if tfid == 2 {
					if tft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
					ulast := i16(0)
					for {
						tape.step_charge(steps, budget.steps, 1, base_at) or_return
						ufid, uft, uok := tr_field_header(r, &ulast)
						if !uok { return {}, fault_at(base_at, .Bad_Thrift) }
						if uft == CT_STOP { break }
						if ufid >= 1 && ufid <= 3 {
							if has_unit || uft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
							has_unit = true
							lt.time_unit = .Millis if ufid == 1 else (.Micros if ufid == 2 else .Nanos)
						}
						tr_skip_checked(r, uft, base_at, budget, steps) or_return
					}
				} else {
					tr_skip_checked(r, tft, base_at, budget, steps) or_return
				}
			}
			if !has_unit { return {}, fault_at(base_at, .Bad_Thrift) }
		case 10:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Integer
			ilast := i16(0)
			iseen := u32(0)
			for {
				tape.step_charge(steps, budget.steps, 1, base_at) or_return
				ifid, ift, iok := tr_field_header(r, &ilast)
				if !iok { return {}, fault_at(base_at, .Bad_Thrift) }
				if ift == CT_STOP { break }
				mark_seen(&iseen, ifid, 2, base_at) or_return
				switch ifid {
				case 1:
					if ift != CT_BYTE { return {}, fault_at(base_at, .Bad_Thrift) }
					b, bok := tr_byte(r)
					if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.bit_width = i8(b)
				case 2:
					if ift != CT_BOOL_TRUE && ift != CT_BOOL_FALSE { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.is_signed = ift == CT_BOOL_TRUE
				case:
					tr_skip_checked(r, ift, base_at, budget, steps) or_return
				}
			}
			if iseen & 0b10 == 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			switch lt.bit_width {
			case 8, 16, 32, 64:
			case:
				return {}, fault_at(base_at, .Bad_Thrift)
			}
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	return lt, nil
}

@(private = "file", require_results)
decode_row_group :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, steps: ^u64, a: runtime.Allocator, flags: Footer_Flags) -> (out: Row_Group, err: tape.Error) {
	rg, _ := decode_row_group_counted(r, base_at, budget, mem_used, steps, a, flags) or_return
	return rg, nil
}

@(private = "file", require_results)
decode_row_group_counted :: #force_inline proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, steps: ^u64, a: runtime.Allocator, flags: Footer_Flags) -> (out: Row_Group, col_count: int, err: tape.Error) {
	rg: Row_Group
	defer if err != nil {
		destroy_row_group(&rg, a)
	}
	last := i16(0)
	seen := u32(0)
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, 0, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		mark_seen(&seen, fid, 6, base_at) or_return
		switch fid {
		case 1:
			if .Skip_RGs in flags {
				if ft != CT_LIST { return {}, 0, fault_at(base_at, .Bad_Thrift) }
				et, count, lok := tr_list_header(r)
				if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos {
					return {}, 0, fault_at(base_at, .Bad_Thrift)
				}
				col_count = count
				for _ in 0 ..< count {
					tape.step_charge(steps, budget.steps, 1, base_at) or_return
					_ = decode_column_chunk(r, base_at, budget, mem_used, steps, a, flags) or_return
				}
			} else {
				decode_struct_list(r, ft, &rg.columns, base_at, budget, mem_used, steps, a, flags, decode_column_chunk) or_return
				col_count = len(rg.columns)
			}
		case 2:
			if ft != CT_I64 { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			rg.total_byte_size = v
		case 3:
			if ft != CT_I64 { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			rg.num_rows = v
		case 5:
			if ft != CT_I64 { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			rg.file_offset = v
		case 6:
			if ft != CT_I64 { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, 0, fault_at(base_at, .Bad_Thrift) }
			rg.total_compressed_size = v
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	return rg, col_count, nil
}

@(private = "file", require_results)
decode_column_chunk :: #force_inline proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, steps: ^u64, a: runtime.Allocator, flags: Footer_Flags) -> (out: Column_Chunk, err: tape.Error) {
	cc: Column_Chunk
	defer if err != nil {
		destroy_column_chunk(&cc, a)
	}
	last := i16(0)
	seen := u32(0)
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		mark_seen(&seen, fid, 3, base_at) or_return
		switch fid {
		case 1:
			decode_borrowed_string(r, ft, &cc.file_path, base_at) or_return
		case 2:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cc.file_offset = v
		case 3:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			cc.meta_data = decode_column_meta_data(r, base_at, budget, mem_used, steps, a, flags) or_return
			cc.has_meta = true
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	return cc, nil
}

@(private = "file", require_results)
decode_column_meta_data :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, steps: ^u64, a: runtime.Allocator, flags: Footer_Flags) -> (out: Column_Meta_Data, err: tape.Error) {
	cm: Column_Meta_Data
	defer if err != nil {
		destroy_column_meta_data(&cm, a)
	}
	last := i16(0)
	seen := u32(0)
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		mark_seen(&seen, fid, 12, base_at) or_return
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.phys_type = Physical_Type(v)
		case 2:
			if ft != CT_LIST { return {}, fault_at(base_at, .Bad_Thrift) }
			if .Encodings in flags {
				et, count, lok := tr_list_header(r)
				if !lok || et != CT_I32 || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
				tape.charge_meta_mem(mem_used, u64(count) * size_of(Encoding), budget, base_at) or_return
				encs, aerr := make([]Encoding, count, a)
				if aerr != nil { return {}, aerr }
				cm.encodings = encs
				for i in 0 ..< count {
					tape.step_charge(steps, budget.steps, 1, base_at) or_return
					ev, eok := tr_i32(r)
					if !eok { return {}, fault_at(base_at, .Bad_Thrift) }
					cm.encodings[i] = Encoding(ev)
				}
			} else {
				tr_skip_list_of(r, ft, CT_I32, base_at, budget, steps) or_return
			}
		case 3:
			// `path_in_schema` is unused by readers; validate framing and skip allocation/copy.
			tr_skip_list_of(r, ft, CT_BINARY, base_at, budget, steps) or_return
		case 4:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.codec = Compression_Codec(v)
		case 5:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.num_values = v
		case 6:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.total_uncompressed_size = v
		case 7:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.total_compressed_size = v
		case 9:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.data_page_offset = v
		case 11:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.dictionary_page_offset = v
			cm.has_dictionary_page = true
		case 12:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			st := decode_statistics(r, base_at, budget, steps) or_return
			if .Stats in flags {
				cm.statistics = st
				cm.has_statistics = true
			}
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	return cm, nil
}

@(private = "file", require_results)
decode_statistics :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, steps: ^u64) -> (out: Statistics, err: tape.Error) {
	st: Statistics
	legacy_min, legacy_max: []u8
	has_lmin, has_lmax := false, false
	last := i16(0)
	seen := u32(0)
	for {
		tape.step_charge(steps, budget.steps, 1, base_at) or_return
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		mark_seen(&seen, fid, 6, base_at) or_return
		switch fid {
		case 1:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			legacy_max = raw
			has_lmax = true
		case 2:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			legacy_min = raw
			has_lmin = true
		case 3:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			st.null_count = v
			st.has_null_count = true
		case 5:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			st.max_value = raw
			st.has_max = true
		case 6:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			st.min_value = raw
			st.has_min = true
		case:
			tr_skip_checked(r, ft, base_at, budget, steps) or_return
		}
	}
	if !st.has_min && has_lmin {
		st.min_value = legacy_min
		st.has_min = true
		st.is_legacy = true
	}
	if !st.has_max && has_lmax {
		st.max_value = legacy_max
		st.has_max = true
		st.is_legacy = true
	}
	return st, nil
}
