package bstury

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// `.bstury` canonical wire layout: container header, multi-document directory, stream descriptors,
// tree opcodes, columnar encodings, varint and little-endian helpers.

@(private) MAGIC :: "BSTURY\r\n"
@(private) MAGIC_SIZE :: 8
@(private) WIRE_VERSION :: u16(1)

@(private) FILE_HEADER_SIZE :: 64
@(private) DOC_DIR_ENTRY_SIZE :: 16
@(private) DOC_HEADER_SIZE :: 64
@(private) STREAM_ENTRY_SIZE :: 24

// File header flags.
@(private) FILE_FLAG_ZSTD  :: u16(1 << 0)
@(private) FILE_FLAGS_KNOWN :: FILE_FLAG_ZSTD

// Per-document semantic flags (`Doc_Header.doc_flags`).
@(private) DOC_FLAG_TABULAR                 :: u32(1 << 0)
@(private) DOC_FLAG_HAS_FACTS               :: u32(1 << 1)
@(private) DOC_FLAG_DATES                   :: u32(1 << 2)
@(private) DOC_FLAG_TEMPLATES               :: u32(1 << 3)
@(private) DOC_FLAG_STOPPED                 :: u32(1 << 4)
@(private) DOC_FLAG_TOLERATED               :: u32(1 << 5)
@(private) DOC_FLAG_CUT                     :: u32(1 << 6)
@(private) DOC_FLAG_DROPPED                 :: u32(1 << 7)
@(private) DOC_FLAG_FORMULAS                :: u32(1 << 8)
@(private) DOC_FLAG_MISSING_CACHED_FORMULAS :: u32(1 << 9)
@(private) DOC_FLAG_MERGED_CELLS            :: u32(1 << 10)
@(private) DOC_FLAG_STYLED_CELLS            :: u32(1 << 11)
@(private) DOC_FLAG_HIDDEN_CONTENT          :: u32(1 << 12)
@(private) DOC_FLAG_TABLES                  :: u32(1 << 13)
@(private) DOC_FLAG_DEFINED_NAMES           :: u32(1 << 14)
@(private) DOC_FLAG_AUTO_FILTER             :: u32(1 << 15)
@(private) DOC_FLAG_NAMESPACED              :: u32(1 << 16)
@(private) DOC_FLAG_FOLD_CSS                :: u32(1 << 17)
@(private) DOC_FLAG_EXT_TAGS                :: u32(1 << 18)
@(private) DOC_FLAG_PLAIN_EXPRS             :: u32(1 << 19)
@(private) DOC_FLAGS_KNOWN                  :: u32((1 << 20) - 1)

// Stream kinds inside one Document Block.
@(private)
Stream_Kind :: enum u8 {
	Dict       = 1,  // string/key dictionary: [entry_count:u32][varint lens][utf8 bytes]
	Strings    = 2,  // contiguous UTF-8 non-dict strings & NUM_TEXT decimals
	Bytes      = 3,  // contiguous raw binary payloads for `.Bytes` nodes
	Nums       = 4,  // contiguous little-endian binary numbers (4 B / 8 B)
	Tree       = 5,  // compact preorder structural/value bytecode
	Tabular    = 6,  // columnar table block (columns + typed arrays/dicts/bitmaps)
	Facts      = 7,  // delta-node-encoded facts + contiguous UTF-8 fact text slab
	Markup_Ns  = 8,  // XML namespace scopes
	Sheet      = 9,  // optional spreadsheet `Sheet_Map` + raw ZIP archive
	Raw_Source   = 10, // optional verbatim original source bytes
	Origin       = 11, // 24-byte `tape.Origin` `{byte, line, col}`
	Tabular_Meta = 12, // 8-byte `Dsv_Options` + `dups` for tree-encoded tabular docs (ragged/no_header)
}

@(private) STREAM_KIND_MAX :: u8(Stream_Kind.Tabular_Meta)

// Minimum payload size for zstd compression to be attempted. Tiny metadata streams stay raw.
@(private) ZSTD_MIN_BYTES :: 256

// --- Tree Bytecode Opcodes ------------------------------------------------------------------------------
//
// 1-byte opcodes designed for single-switch, zero-backtracking decoding directly into `tape.Node[]`.
//
// Keys (emitted before each value inside an `.Object`):
//   0x00..0x3F  KEY_DICT_INLINE(0..63)   1-byte key referencing dict entry 0..63
//   0x40        KEY_DICT_U16             + u16 dict index
//   0x41        KEY_DICT_U32             + u32 dict index
//   0x42        KEY_STR_VAR              + varint len from STREAM_STRINGS
//   0x43        KEY_PLAIN_DICT           + varint dict index (`.Plain` key)
//   0x44        KEY_PLAIN_VAR            + varint len from STREAM_STRINGS (`.Plain` key)
//   0x45        KEY_TEXT_MARKER          `#text` key with `SPELLING_DECODE | SPELLING_TEXT_KEY`
//   0x46        KEY_PLACED               + varint 1-based col index (`SPELLING_PLACED | SPELLING_DECODE`)
//   0x47        KEY_TYPED                next scalar value opcode gets `role = .Key`
//
// Values (scalar):
//   0x50        VAL_NULL                 1 byte
//   0x51        VAL_FALSE                1 byte
//   0x52        VAL_TRUE                 1 byte
//   0x53        VAL_I32                  1 byte (consumes 4 B from STREAM_NUMS)
//   0x54        VAL_I64                  1 byte (consumes 8 B from STREAM_NUMS)
//   0x55        VAL_U64                  1 byte (consumes 8 B from STREAM_NUMS)
//   0x56        VAL_F32                  1 byte (consumes 4 B from STREAM_NUMS)
//   0x57        VAL_F64                  1 byte (consumes 8 B from STREAM_NUMS)
//   0x58        VAL_NUM_TEXT             + varint len from STREAM_STRINGS (`NUM_TEXT | BINARY_NUM_TEXT`)
//   0x59        VAL_BYTES                + varint len from STREAM_BYTES
//   0x5A        VAL_STR_EMPTY            1 byte
//   0x5B        VAL_STR_DICT_U8          + u8 dict index
//   0x5C        VAL_STR_DICT_U16         + u16 dict index
//   0x5D        VAL_STR_DICT_U32         + u32 dict index
//   0x5E        VAL_STR_VAR              + varint len from STREAM_STRINGS
//   0x60..0x7F  VAL_STR_LEN(1..32)       1-byte string of length 1..32 from STREAM_STRINGS
//   0x80..0x83  VAL_DATE(1..4)           + varint len from STREAM_STRINGS (`tape.date_bits`)
//   0x84        VAL_STR_TEMPLATE         + varint len from STREAM_STRINGS (`SPELLING_TEMPLATE`)
//   0x85        VAL_PLAIN_VAR            + varint len from STREAM_STRINGS (`.Plain` scalar)
//   0x86        VAL_PLAIN_DICT           + varint dict index (`.Plain` scalar)
//
// Containers (child count encoded directly; no END opcodes needed):
//   0x90..0x9F  ARR_INLINE(0..15)        array with 0..15 elements
//   0xA0        ARR_VAR                  + varint count
//   0xB0..0xBF  OBJ_INLINE(0..15)        object with 0..15 key/value pairs
//   0xC0        OBJ_VAR                  + varint pair_count

@(private) OP_KEY_DICT_MAX    :: u8(0x3F)
@(private) OP_KEY_DICT_U16    :: u8(0x40)
@(private) OP_KEY_DICT_U32    :: u8(0x41)
@(private) OP_KEY_STR_VAR     :: u8(0x42)
@(private) OP_KEY_PLAIN_DICT  :: u8(0x43)
@(private) OP_KEY_PLAIN_VAR   :: u8(0x44)
@(private) OP_KEY_TEXT_MARKER :: u8(0x45)
@(private) OP_KEY_PLACED      :: u8(0x46)
@(private) OP_KEY_TYPED       :: u8(0x47)

@(private) OP_VAL_NULL         :: u8(0x50)
@(private) OP_VAL_FALSE        :: u8(0x51)
@(private) OP_VAL_TRUE         :: u8(0x52)
@(private) OP_VAL_I32          :: u8(0x53)
@(private) OP_VAL_I64          :: u8(0x54)
@(private) OP_VAL_U64          :: u8(0x55)
@(private) OP_VAL_F32          :: u8(0x56)
@(private) OP_VAL_F64          :: u8(0x57)
@(private) OP_VAL_NUM_TEXT     :: u8(0x58)
@(private) OP_VAL_BYTES        :: u8(0x59)
@(private) OP_VAL_STR_EMPTY    :: u8(0x5A)
@(private) OP_VAL_STR_DICT_U8  :: u8(0x5B)
@(private) OP_VAL_STR_DICT_U16 :: u8(0x5C)
@(private) OP_VAL_STR_DICT_U32 :: u8(0x5D)
@(private) OP_VAL_STR_VAR      :: u8(0x5E)

@(private) OP_VAL_STR_LEN_LO :: u8(0x60)
@(private) OP_VAL_STR_LEN_HI :: u8(0x7F) // length = (op - 0x60) + 1 => 1..32

@(private) OP_VAL_DATE_LO    :: u8(0x80) // Datetime=0, Local_Datetime=1, Local_Date=2, Local_Time=3
@(private) OP_VAL_DATE_HI    :: u8(0x83)
@(private) OP_VAL_STR_TMPL   :: u8(0x84)
@(private) OP_VAL_PLAIN_VAR  :: u8(0x85)
@(private) OP_VAL_PLAIN_DICT :: u8(0x86)

@(private) OP_ARR_INLINE_LO :: u8(0x90)
@(private) OP_ARR_INLINE_HI :: u8(0x9F) // count = op - 0x90 => 0..15
@(private) OP_ARR_VAR       :: u8(0xA0)

@(private) OP_OBJ_INLINE_LO :: u8(0xB0)
@(private) OP_OBJ_INLINE_HI :: u8(0xBF) // pairs = op - 0xB0 => 0..15
@(private) OP_OBJ_VAR       :: u8(0xC0)

// --- Columnar Tabular Encodings (`STREAM_TABULAR`) -------------------------------------------------------

@(private)
Col_Encoding :: enum u8 {
	All_Null = 0, // 0 payload bytes
	Bool     = 1, // bitpacked values (1 bit per non-null row)
	I32      = 2, // non_nulls * 4 B LE
	I64      = 3, // non_nulls * 8 B LE
	U64      = 4, // non_nulls * 8 B LE
	F32      = 5, // non_nulls * 4 B LE
	F64      = 6, // non_nulls * 8 B LE
	Dict_Str = 7, // [idx_w:u8][dict_n:u32][dict_bytes:u32][varint lens][utf8 bytes][indices]
	Str      = 8, // [total_bytes:u64][lens_len:u64][varint lens][utf8 bytes]
	Bytes    = 9, // [total_bytes:u64][lens_len:u64][varint lens][raw bytes]
	Mixed    = 10, // [str_len:u64][bytes_len:u64][nums_len:u64][ops_len:u64][str][bytes][nums][ops]
}

@(private) COL_FLAG_HAS_NULLS :: u8(1 << 0)
@(private) COL_FLAG_PLAIN     :: u8(1 << 1) // `.Plain` scalar cells
@(private) COL_FLAG_PLACED    :: u8(1 << 2) // header key is `SPELLING_PLACED` (1-based column id)
@(private) COL_FLAG_TEMPLATE  :: u8(1 << 3) // `.String` cells with `SPELLING_TEMPLATE`
@(private) COL_FLAGS_KNOWN    :: COL_FLAG_HAS_NULLS | COL_FLAG_PLAIN | COL_FLAG_PLACED | COL_FLAG_TEMPLATE

// Fact attribute sub-flags.
@(private) ATTR_FLAG_BOOLEAN :: u8(1 << 0)

// --- Wire Helpers ---------------------------------------------------------------------------------------

@(private)
ierr :: #force_inline proc "contextless" (kind: Error_Kind, detail := "", at: u64 = 0) -> Error {
	return Error{kind = kind, at = at, detail = detail}
}

// Rounds `n` up to a multiple of 8 (safe for all sizes <= max(u64) - 7).
@(private)
pad8 :: #force_inline proc "contextless" (n: u64) -> u64 {
	return (n + 7) & ~u64(7)
}

// Platform-safe maximum slice lengths preventing `int` multiplication overflow on 32-bit Wasm.
@(private) MAX_SAFE_NODES :: u32(min(u64(tape.NO_NODE) - 1, u64(max(int) / size_of(tape.Node))))
@(private) MAX_SAFE_FACTS :: u32(min(u64(max(u32)), u64(max(int) / size_of(tape.Fact))))
@(private) MAX_SAFE_DICT  :: u32(min(u64(max(u32)), u64(max(int) / size_of(tape.Node))))

@(private)
put_u16 :: #force_inline proc "contextless" (b: []u8, at: int, v: u16) #no_bounds_check {
	intrinsics.unaligned_store((^u16le)(raw_data(b)[at:]), u16le(v))
}

@(private)
put_u32 :: #force_inline proc "contextless" (b: []u8, at: int, v: u32) #no_bounds_check {
	intrinsics.unaligned_store((^u32le)(raw_data(b)[at:]), u32le(v))
}

@(private)
put_u64 :: #force_inline proc "contextless" (b: []u8, at: int, v: u64) #no_bounds_check {
	intrinsics.unaligned_store((^u64le)(raw_data(b)[at:]), u64le(v))
}

@(private)
get_u16 :: #force_inline proc "contextless" (b: []u8, at: int) -> u16 #no_bounds_check {
	return u16(intrinsics.unaligned_load((^u16le)(raw_data(b)[at:])))
}

@(private)
get_u32 :: #force_inline proc "contextless" (b: []u8, at: int) -> u32 #no_bounds_check {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(b)[at:])))
}

@(private)
get_u64 :: #force_inline proc "contextless" (b: []u8, at: int) -> u64 #no_bounds_check {
	return u64(intrinsics.unaligned_load((^u64le)(raw_data(b)[at:])))
}

@(private)
append_u16 :: #force_inline proc(dst: ^[dynamic]u8, v: u16) -> bool #no_bounds_check {
	l := len(dst)
	if cap(dst^) - l < 2 {
		if !buf_grow(dst, 2) { return false }
	}
	intrinsics.unaligned_store((^u16le)(raw_data(dst^)[l:]), u16le(v))
	(^runtime.Raw_Dynamic_Array)(dst).len = l + 2
	return true
}

@(private)
append_u32 :: #force_inline proc(dst: ^[dynamic]u8, v: u32) -> bool #no_bounds_check {
	l := len(dst)
	if cap(dst^) - l < 4 {
		if !buf_grow(dst, 4) { return false }
	}
	intrinsics.unaligned_store((^u32le)(raw_data(dst^)[l:]), u32le(v))
	(^runtime.Raw_Dynamic_Array)(dst).len = l + 4
	return true
}

@(private)
append_u64 :: #force_inline proc(dst: ^[dynamic]u8, v: u64) -> bool #no_bounds_check {
	l := len(dst)
	if cap(dst^) - l < 8 {
		if !buf_grow(dst, 8) { return false }
	}
	intrinsics.unaligned_store((^u64le)(raw_data(dst^)[l:]), u64le(v))
	(^runtime.Raw_Dynamic_Array)(dst).len = l + 8
	return true
}

@(private)
append_byte :: #force_inline proc(dst: ^[dynamic]u8, b: u8) -> bool #no_bounds_check {
	l := len(dst)
	if intrinsics.expect(l == cap(dst^), false) {
		if !buf_grow(dst, 1) { return false }
	}
	raw_data(dst^)[l] = b
	(^runtime.Raw_Dynamic_Array)(dst).len = l + 1
	return true
}

@(private)
append_two_bytes :: #force_inline proc(dst: ^[dynamic]u8, b0, b1: u8) -> bool #no_bounds_check {
	l := len(dst)
	if intrinsics.expect(cap(dst^) - l < 2, false) {
		if !buf_grow(dst, 2) { return false }
	}
	p := raw_data(dst^)[l:]
	p[0] = b0
	p[1] = b1
	(^runtime.Raw_Dynamic_Array)(dst).len = l + 2
	return true
}

@(private)
copy_short :: #force_inline proc "contextless" (d, s: [^]u8, n: int) #no_bounds_check {
	if n <= 32 {
		if n >= 16 {
			intrinsics.unaligned_store((^u64)(d), intrinsics.unaligned_load((^u64)(s)))
			intrinsics.unaligned_store((^u64)(d[8:]), intrinsics.unaligned_load((^u64)(s[8:])))
			intrinsics.unaligned_store((^u64)(d[n - 16:]), intrinsics.unaligned_load((^u64)(s[n - 16:])))
			intrinsics.unaligned_store((^u64)(d[n - 8:]), intrinsics.unaligned_load((^u64)(s[n - 8:])))
		} else if n >= 8 {
			intrinsics.unaligned_store((^u64)(d), intrinsics.unaligned_load((^u64)(s)))
			intrinsics.unaligned_store((^u64)(d[n - 8:]), intrinsics.unaligned_load((^u64)(s[n - 8:])))
		} else if n >= 4 {
			intrinsics.unaligned_store((^u32)(d), intrinsics.unaligned_load((^u32)(s)))
			intrinsics.unaligned_store((^u32)(d[n - 4:]), intrinsics.unaligned_load((^u32)(s[n - 4:])))
		} else {
			d[0] = s[0]
			d[n >> 1] = s[n >> 1]
			d[n - 1] = s[n - 1]
		}
	} else {
		off := 0
		for off + 16 <= n {
			intrinsics.unaligned_store((^u64)(d[off:]), intrinsics.unaligned_load((^u64)(s[off:])))
			intrinsics.unaligned_store((^u64)(d[off + 8:]), intrinsics.unaligned_load((^u64)(s[off + 8:])))
			off += 16
		}
		intrinsics.unaligned_store((^u64)(d[n - 16:]), intrinsics.unaligned_load((^u64)(s[n - 16:])))
		intrinsics.unaligned_store((^u64)(d[n - 8:]), intrinsics.unaligned_load((^u64)(s[n - 8:])))
	}
}

@(private)
append_slice :: #force_inline proc(dst: ^[dynamic]u8, raw: []u8) -> bool #no_bounds_check {
	n := len(raw)
	if n == 0 {
		return true
	}
	l := len(dst)
	if intrinsics.expect(cap(dst^) - l < n, false) {
		if !buf_grow(dst, n) { return false }
	}
	d := raw_data(dst^)[l:]
	s := raw_data(raw)
	if intrinsics.expect(n <= 96, true) {
		copy_short(d, s, n)
	} else {
		intrinsics.mem_copy_non_overlapping(d, s, n)
	}
	(^runtime.Raw_Dynamic_Array)(dst).len = l + n
	return true
}

@(private)
append_uvarint :: #force_inline proc(dst: ^[dynamic]u8, val: u64) -> bool #no_bounds_check {
	l := len(dst)
	if intrinsics.expect(cap(dst^) - l < 10, false) {
		if !buf_grow(dst, 10) { return false }
	}
	p := raw_data(dst^)[l:]
	v := val
	if intrinsics.expect(v < 0x80, true) {
		p[0] = u8(v)
		(^runtime.Raw_Dynamic_Array)(dst).len = l + 1
		return true
	}
	i := 0
	for v >= 0x80 {
		p[i] = u8(v) | 0x80
		v >>= 7
		i += 1
	}
	p[i] = u8(v)
	(^runtime.Raw_Dynamic_Array)(dst).len = l + i + 1
	return true
}

@(private)
read_uvarint :: #force_inline proc "contextless" (b: []u8, pos: ^int) -> (val: u64, ok: bool) #no_bounds_check {
	p := pos^
	if intrinsics.expect(p >= len(b), false) {
		return 0, false
	}
	first := b[p]
	if intrinsics.expect(first < 0x80, true) {
		pos^ = p + 1
		return u64(first), true
	}
	return read_uvarint_slow(b, pos)
}

@(private = "file", cold)
read_uvarint_slow :: #force_no_inline proc "contextless" (b: []u8, pos: ^int) -> (val: u64, ok: bool) #no_bounds_check {
	p := pos^
	n := len(b)
	shift := u32(0)
	for i in 0 ..< 10 {
		if p >= n {
			return 0, false
		}
		c := b[p]
		p += 1
		if i == 9 && c > 1 {
			return 0, false // u64 overflow
		}
		val |= u64(c & 0x7F) << shift
		if c < 0x80 {
			pos^ = p
			return val, true
		}
		shift += 7
	}
	return 0, false
}

@(private, cold)
buf_grow :: #force_no_inline proc(dst: ^[dynamic]u8, extra: int) -> bool {
	if extra <= 0 || cap(dst^) - len(dst^) >= extra {
		return true
	}
	if extra > max(int) - len(dst^) {
		return false
	}
	want := max(len(dst^) + extra, 64)
	if cap(dst^) <= max(int) / 2 {
		want = max(want, 2 * cap(dst^))
	}
	if err := non_zero_reserve(dst, want); err != nil {
		return false
	}
	return cap(dst^) >= want && raw_data(dst^) != nil
}

@(private)
effective_limits :: proc "contextless" (l: Load_Limits) -> Load_Limits {
	d := DEFAULT_LOAD_LIMITS
	out := l
	if out.max_file_bytes == 0         { out.max_file_bytes = d.max_file_bytes }
	if out.max_decompressed_bytes == 0 { out.max_decompressed_bytes = d.max_decompressed_bytes }
	if out.max_docs == 0               { out.max_docs = d.max_docs }
	if out.max_nodes == 0              { out.max_nodes = d.max_nodes }
	if out.max_facts == 0              { out.max_facts = d.max_facts }
	if out.max_depth == 0              { out.max_depth = d.max_depth }
	if out.max_arena_bytes == 0        { out.max_arena_bytes = d.max_arena_bytes }
	if out.max_cols == 0               { out.max_cols = d.max_cols }
	if out.max_dict_entries == 0       { out.max_dict_entries = d.max_dict_entries }
	// Clamp slice-count caps to platform-safe bounds so `count * size_of(T)` never overflows `int`.
	out.max_nodes = min(out.max_nodes, MAX_SAFE_NODES)
	out.max_facts = min(out.max_facts, MAX_SAFE_FACTS)
	out.max_dict_entries = min(out.max_dict_entries, MAX_SAFE_DICT)
	return out
}

when ODIN_ENDIAN != .Little {
	#panic("bstury wire format assumes little-endian targets")
}
