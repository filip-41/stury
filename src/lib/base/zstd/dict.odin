package zstd

import "base:intrinsics"
import "base:runtime"

// RFC 8878 §5 Zstandard dictionary parser supporting both formatted dictionaries (`0xEC30A437`)
// and raw content dictionaries. Parsed `Dictionary` instances are immutable and thread-safe.

@(private = "file")
DICT_MAGIC :: u32(0xEC30A437)

@(private)
Dict_Tables :: struct {
	huf:        Huf_Table,
	ll_entries: [512]FSE_Entry,
	of_entries: [256]FSE_Entry,
	ml_entries: [512]FSE_Entry,
	rep:        [3]u32,
	ll_log:     i8,
	of_log:     i8,
	ml_log:     i8,
}

// Immutable, thread-safe Zstandard dictionary usable for both decompression and compression.
// All fields are read-only after `dict_parse`; `allocator` and `tables` are package-internal.
Dictionary :: struct {
	dict_id:   u32,
	content:   []u8,
	allocator: runtime.Allocator,
	tables:    rawptr, // non-nil `^Dict_Tables` for formatted (RFC 8878 §5) dictionaries; nil for raw content dicts
}

@(private, require_results)
dict_tables :: #force_inline proc "contextless" (d: ^Dictionary) -> ^Dict_Tables {
	return (^Dict_Tables)(d.tables)
}

// Parses a formatted (RFC 8878 §5) or raw content Zstandard dictionary into an immutable `Dictionary`.
// Free with `dict_destroy`.
@(require_results)
dict_parse :: proc(data: []u8, allocator := context.allocator) -> (dict: ^Dictionary, err: Error) {
	d, aerr := new(Dictionary, allocator)
	if aerr != nil || d == nil {
		return nil, .Out_Of_Memory
	}
	d.allocator = allocator

	defer if err != .None {
		dict_destroy(d)
	}

	is_formatted := len(data) >= 4 && u32(intrinsics.unaligned_load((^u32le)(raw_data(data)))) == DICT_MAGIC
	raw_content: []u8

	if is_formatted {
		if len(data) < 8 {
			return nil, .Malformed_Dictionary
		}
		d.dict_id = u32(intrinsics.unaligned_load((^u32le)(raw_data(data)[4:])))
		if d.dict_id == 0 {
			return nil, .Malformed_Dictionary
		}
		t, terr := new(Dict_Tables, allocator)
		if terr != nil || t == nil {
			return nil, .Out_Of_Memory
		}
		d.tables = t
		pos := 8

		// RFC 8878 §5 entropy table order: Huffman -> Offset FSE -> Match_Length FSE -> Literal_Length FSE.
		huf_used, hok := huf_read_table(&t.huf, data[pos:])
		if !hok {
			return nil, .Malformed_Dictionary
		}
		pos += huf_used

		of_log, of_used, ook := fse_read_table(t.of_entries[:], data[pos:], 31, 8)
		if !ook {
			return nil, .Malformed_Dictionary
		}
		t.of_log = i8(of_log)
		pos += of_used

		ml_log, ml_used, mok := fse_read_table(t.ml_entries[:], data[pos:], 52, 9)
		if !mok {
			return nil, .Malformed_Dictionary
		}
		t.ml_log = i8(ml_log)
		pos += ml_used

		ll_log, ll_used, lok := fse_read_table(t.ll_entries[:], data[pos:], 35, 9)
		if !lok {
			return nil, .Malformed_Dictionary
		}
		t.ll_log = i8(ll_log)
		pos += ll_used

		if len(data) - pos < 12 {
			return nil, .Malformed_Dictionary
		}
		t.rep[0] = u32(intrinsics.unaligned_load((^u32le)(raw_data(data)[pos:])))
		t.rep[1] = u32(intrinsics.unaligned_load((^u32le)(raw_data(data)[pos + 4:])))
		t.rep[2] = u32(intrinsics.unaligned_load((^u32le)(raw_data(data)[pos + 8:])))
		pos += 12

		raw_content = data[pos:]
		for r in t.rep {
			if r == 0 || u64(r) > u64(len(raw_content)) {
				return nil, .Malformed_Dictionary
			}
		}
	} else {
		raw_content = data
	}

	if len(raw_content) > 0 {
		buf, cerr := non_zero_make([]u8, len(raw_content), allocator)
		if cerr != nil {
			return nil, .Out_Of_Memory
		}
		copy(buf, raw_content)
		d.content = buf
	}

	return d, .None
}

// Frees all memory owned by `dict`. Safe to call with `nil`.
dict_destroy :: proc(dict: ^Dictionary) {
	if dict == nil {
		return
	}
	alloc := dict.allocator
	if dict.tables != nil {
		free(dict.tables, alloc)
	}
	if len(dict.content) > 0 {
		delete(dict.content, alloc)
	}
	free(dict, alloc)
}
