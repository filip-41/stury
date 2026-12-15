package parquet

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Apache Parquet `FileMetaData` Thrift footer decoder with memory-budget accounting.

@(private)
DEFAULT_MAX_META_BYTES :: u64(64 * 1024 * 1024)

@(private, require_results)
charge_thrift_mem :: #force_inline proc "contextless" (used: ^u64, add: u64, budget: tape.Budget, at: u64) -> tape.Error {
	cap_mem := budget.memory if budget.memory > 0 else DEFAULT_MAX_META_BYTES
	if add > max(u64) - used^ || used^ + add > cap_mem {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	used^ += add
	return nil
}

// Extracts the owned `[]Schema_Element` slice from a Parquet buffer's footer without decoding any pages.
// Free the returned slice with `destroy_schema_elements(elems, allocator)`.
@(require_results)
extract_schema :: proc(src: []u8, allocator := context.allocator, budget := tape.Budget{}) -> (elems: []Schema_Element, err: tape.Error) {
	kvs: []Key_Value
	elems, kvs = extract_schema_and_metadata(src, allocator, budget) or_return
	destroy_key_value_metadata(kvs, allocator)
	return elems, nil
}

// Extracts owned `[]Schema_Element` and `[]Key_Value` metadata from a Parquet buffer's footer without decoding pages.
// Free with `destroy_schema_elements(elems, allocator)` and `destroy_key_value_metadata(kvs, allocator)`.
@(require_results)
extract_schema_and_metadata :: proc(src: []u8, allocator := context.allocator, budget := tape.Budget{}) -> (elems: []Schema_Element, kvs: []Key_Value, err: tape.Error) {
	meta := parse_footer(src, allocator, budget) or_return
	elems = meta.schema
	kvs = meta.key_value_metadata
	meta.schema = nil
	meta.key_value_metadata = nil
	destroy_file_meta(&meta)
	return elems, kvs, nil
}

// Parses the Parquet footer (`FileMetaData`) without touching any row group pages.
@(private, require_results)
parse_footer :: proc(src: []u8, allocator := context.allocator, budget := tape.Budget{}, mem_used_out: ^u64 = nil) -> (meta: File_Meta_Data, err: tape.Error) {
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
	meta, err = decode_file_meta_data(&r, u64(footer_off), budget, &mem_used, allocator)
	if mem_used_out != nil {
		mem_used_out^ = mem_used
	}
	return meta, err
}

@(private = "file", require_results)
decode_file_meta_data :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: File_Meta_Data, err: tape.Error) {
	m := File_Meta_Data{allocator = a}
	defer if err != nil {
		destroy_file_meta(&m)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			m.version = v
		case 2:
			if ft != CT_LIST || m.schema != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Schema_Element), budget, base_at) or_return
			elems, aerr := make([]Schema_Element, count, a)
			if aerr != nil { return {}, aerr }
			m.schema = elems
			for i in 0 ..< count {
				m.schema[i] = decode_schema_element(r, base_at, budget, mem_used, a) or_return
			}
		case 3:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			m.num_rows = v
		case 4:
			if ft != CT_LIST || m.row_groups != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Row_Group), budget, base_at) or_return
			rgs, aerr := make([]Row_Group, count, a)
			if aerr != nil { return {}, aerr }
			m.row_groups = rgs
			for i in 0 ..< count {
				m.row_groups[i] = decode_row_group(r, base_at, budget, mem_used, a) or_return
			}
		case 5:
			if ft != CT_LIST || m.key_value_metadata != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Key_Value), budget, base_at) or_return
			kvs, aerr := make([]Key_Value, count, a)
			if aerr != nil { return {}, aerr }
			m.key_value_metadata = kvs
			for i in 0 ..< count {
				m.key_value_metadata[i] = decode_key_value(r, base_at, budget, mem_used, a) or_return
			}
		case 6:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(m.created_by, a)
			m.created_by = cp
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	if len(m.schema) == 0 {
		return {}, fault_at(base_at, .Bad_Schema)
	}
	return m, nil
}

@(private = "file", require_results)
decode_key_value :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Key_Value, err: tape.Error) {
	kv: Key_Value
	defer if err != nil {
		delete(kv.key, a)
		delete(kv.value, a)
	}
	has_key := false
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(kv.key, a)
			kv.key = cp
			has_key = true
		case 2:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(kv.value, a)
			kv.value = cp
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	if !has_key {
		return {}, fault_at(base_at, .Bad_Thrift)
	}
	return kv, nil
}

@(private = "file", require_results)
decode_schema_element :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Schema_Element, err: tape.Error) {
	se := Schema_Element{repetition = .None, converted = .None}
	defer if err != nil {
		delete(se.name, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.phys_type = Physical_Type(v)
			se.has_type = true
		case 2:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.type_length = v
		case 3:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.repetition = Repetition_Type(v)
		case 4:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(se.name, a)
			se.name = cp
		case 5:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.num_children = v
			se.has_children = true
		case 6:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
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
		case 9:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			se.field_id = v
			se.has_field_id = true
		case 10:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			se.logical = decode_logical_type(r, base_at) or_return
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return se, nil
}

@(private = "file", require_results)
decode_logical_type :: proc(r: ^Thrift_Reader, base_at: u64) -> (lt: Logical_Type, err: tape.Error) {
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .String
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 2:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Map
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 3:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .List
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 4:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Enum
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 5:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Decimal
			dlast := i16(0)
			for {
				dfid, dft, dok := tr_field_header(r, &dlast)
				if !dok { return {}, fault_at(base_at, .Bad_Thrift) }
				if dft == CT_STOP { break }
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
					if !tr_skip(r, dft) { return {}, fault_at(base_at, .Bad_Thrift) }
				}
			}
		case 6:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Date
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 7, 8:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Time if fid == 7 else .Timestamp
			tlast := i16(0)
			for {
				tfid, tft, tok := tr_field_header(r, &tlast)
				if !tok { return {}, fault_at(base_at, .Bad_Thrift) }
				if tft == CT_STOP { break }
				if tfid == 1 {
					if tft != CT_BOOL_TRUE && tft != CT_BOOL_FALSE { return {}, fault_at(base_at, .Bad_Thrift) }
					lt.is_utc = tft == CT_BOOL_TRUE
				} else if tfid == 2 {
					if tft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
					ulast := i16(0)
					for {
						ufid, uft, uok := tr_field_header(r, &ulast)
						if !uok { return {}, fault_at(base_at, .Bad_Thrift) }
						if uft == CT_STOP { break }
						switch ufid {
						case 1:
							if uft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
							lt.time_unit = .Millis
						case 2:
							if uft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
							lt.time_unit = .Micros
						case 3:
							if uft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
							lt.time_unit = .Nanos
						}
						if !tr_skip(r, uft) { return {}, fault_at(base_at, .Bad_Thrift) }
					}
				} else if !tr_skip(r, tft) {
					return {}, fault_at(base_at, .Bad_Thrift)
				}
			}
		case 10:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Integer
			ilast := i16(0)
			for {
				ifid, ift, iok := tr_field_header(r, &ilast)
				if !iok { return {}, fault_at(base_at, .Bad_Thrift) }
				if ift == CT_STOP { break }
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
					if !tr_skip(r, ift) { return {}, fault_at(base_at, .Bad_Thrift) }
				}
			}
		case 11:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Null
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 12:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Json
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 13:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Bson
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case 14:
			if ft != CT_STRUCT { return {}, fault_at(base_at, .Bad_Thrift) }
			lt.kind = .Uuid
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return lt, nil
}

@(private = "file", require_results)
decode_row_group :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Row_Group, err: tape.Error) {
	rg: Row_Group
	defer if err != nil {
		destroy_row_group(&rg, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_LIST || rg.columns != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_STRUCT || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Column_Chunk), budget, base_at) or_return
			cols, aerr := make([]Column_Chunk, count, a)
			if aerr != nil { return {}, aerr }
			rg.columns = cols
			for i in 0 ..< count {
				rg.columns[i] = decode_column_chunk(r, base_at, budget, mem_used, a) or_return
			}
		case 2:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.total_byte_size = v
		case 3:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.num_rows = v
		case 5:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.file_offset = v
		case 6:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			rg.total_compressed_size = v
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return rg, nil
}

@(private = "file", require_results)
decode_column_chunk :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Column_Chunk, err: tape.Error) {
	cc: Column_Chunk
	defer if err != nil {
		destroy_column_chunk(&cc, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := strings.clone(string(raw), a)
			if aerr != nil { return {}, aerr }
			delete(cc.file_path, a)
			cc.file_path = cp
		case 2:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cc.file_offset = v
		case 3:
			if ft != CT_STRUCT || cc.has_meta { return {}, fault_at(base_at, .Bad_Thrift) }
			cc.meta_data = decode_column_meta_data(r, base_at, budget, mem_used, a) or_return
			cc.has_meta = true
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return cc, nil
}

@(private = "file", require_results)
decode_column_meta_data :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Column_Meta_Data, err: tape.Error) {
	cm: Column_Meta_Data
	defer if err != nil {
		destroy_column_meta_data(&cm, a)
	}
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
		switch fid {
		case 1:
			if ft != CT_I32 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i32(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.phys_type = Physical_Type(v)
		case 2:
			if ft != CT_LIST || cm.encodings != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_I32 || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(Encoding), budget, base_at) or_return
			encs, aerr := make([]Encoding, count, a)
			if aerr != nil { return {}, aerr }
			cm.encodings = encs
			for i in 0 ..< count {
				ev, eok := tr_i32(r)
				if !eok { return {}, fault_at(base_at, .Bad_Thrift) }
				cm.encodings[i] = Encoding(ev)
			}
		case 3:
			if ft != CT_LIST || cm.path_in_schema != nil { return {}, fault_at(base_at, .Bad_Thrift) }
			et, count, lok := tr_list_header(r)
			if !lok || et != CT_BINARY || count < 0 || count > len(r.buf) - r.pos { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(count) * size_of(string), budget, base_at) or_return
			path, aerr := make([]string, count, a)
			if aerr != nil { return {}, aerr }
			cm.path_in_schema = path
			for i in 0 ..< count {
				raw, bok := tr_bytes(r)
				if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
				charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
				cp, cerr := strings.clone(string(raw), a)
				if cerr != nil { return {}, cerr }
				cm.path_in_schema[i] = cp
			}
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
		case 10:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.index_page_offset = v
			cm.has_index_page = true
		case 11:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.dictionary_page_offset = v
			cm.has_dictionary_page = true
		case 12:
			if ft != CT_STRUCT || cm.has_statistics { return {}, fault_at(base_at, .Bad_Thrift) }
			cm.statistics = decode_statistics(r, base_at, budget, mem_used, a) or_return
			cm.has_statistics = true
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	return cm, nil
}

@(private = "file", require_results)
decode_statistics :: proc(r: ^Thrift_Reader, base_at: u64, budget: tape.Budget, mem_used: ^u64, a: runtime.Allocator) -> (out: Statistics, err: tape.Error) {
	st: Statistics
	defer if err != nil {
		delete(st.min_value, a)
		delete(st.max_value, a)
	}
	legacy_min, legacy_max: []u8
	has_lmin, has_lmax := false, false
	last := i16(0)
	for {
		fid, ft, ok := tr_field_header(r, &last)
		if !ok { return {}, fault_at(base_at, .Bad_Thrift) }
		if ft == CT_STOP { break }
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
		case 4:
			if ft != CT_I64 { return {}, fault_at(base_at, .Bad_Thrift) }
			v, vok := tr_i64(r)
			if !vok || v < 0 { return {}, fault_at(base_at, .Bad_Thrift) }
			st.distinct_count = v
			st.has_distinct = true
		case 5:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := clone_bytes(raw, a)
			if aerr != nil { return {}, aerr }
			delete(st.max_value, a)
			st.max_value = cp
			st.has_max = true
		case 6:
			if ft != CT_BINARY { return {}, fault_at(base_at, .Bad_Thrift) }
			raw, bok := tr_bytes(r)
			if !bok { return {}, fault_at(base_at, .Bad_Thrift) }
			charge_thrift_mem(mem_used, u64(len(raw)), budget, base_at) or_return
			cp, aerr := clone_bytes(raw, a)
			if aerr != nil { return {}, aerr }
			delete(st.min_value, a)
			st.min_value = cp
			st.has_min = true
		case:
			if !tr_skip(r, ft) { return {}, fault_at(base_at, .Bad_Thrift) }
		}
	}
	if !st.has_min && has_lmin {
		charge_thrift_mem(mem_used, u64(len(legacy_min)), budget, base_at) or_return
		cp, aerr := clone_bytes(legacy_min, a)
		if aerr != nil { return {}, aerr }
		st.min_value = cp
		st.has_min = true
		st.is_legacy = true
	}
	if !st.has_max && has_lmax {
		charge_thrift_mem(mem_used, u64(len(legacy_max)), budget, base_at) or_return
		cp, aerr := clone_bytes(legacy_max, a)
		if aerr != nil { return {}, aerr }
		st.max_value = cp
		st.has_max = true
		st.is_legacy = true
	}
	return st, nil
}
