package arrow_tests

import "base:intrinsics"
import "core:bytes"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/parquet"
import "stury:formats/toml"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit"

// Genuine `zstd v1.5.7` compressed payloads for Arrow IPC ZSTD buffer testing:
// - Z_INTS: 64 i64le integers 100..=163 (512 B raw -> 114 B zstd)
// - Z_OFFS: 65 i32le offsets 0, 6, 12, ..., 384 (260 B raw -> 159 B zstd)
// - Z_STRS: 64 strings "row_00".."row_63" (384 B raw -> 145 B zstd)
// - Z_BOMB: 1,048,576 zero bytes (1 MiB raw -> 51 B zstd)
@(private = "file", rodata)
Z_INTS := [114]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x2d, 0x03, 0x00, 0x62, 0x08, 0x17, 0x1a, 0x40, 0xbd, 0x1b,
	0xd7, 0x75, 0x5d, 0xd7, 0x75, 0x5d, 0xd7, 0x75, 0x5d, 0xd7, 0x75, 0x6d, 0x55, 0x51, 0x14, 0x45,
	0x51, 0x14, 0x45, 0x51, 0xd4, 0xb8, 0x14, 0xff, 0x5f, 0xdf, 0x5e, 0xde, 0x5d, 0xdd, 0x5c, 0xdc,
	0x5b, 0xdb, 0x5a, 0xda, 0x59, 0xd9, 0x58, 0xd8, 0x57, 0xd7, 0x56, 0xd6, 0x55, 0xd5, 0x54, 0xd4,
	0x53, 0xd3, 0x52, 0xd2, 0x51, 0xd1, 0x50, 0xd0, 0x4f, 0xcf, 0x4e, 0xce, 0x4d, 0xcd, 0x4c, 0xcc,
	0x4b, 0xcb, 0x4a, 0xca, 0x49, 0xc9, 0x48, 0xc8, 0x47, 0xc7, 0x46, 0xc6, 0x45, 0xc5, 0x44, 0xc4,
	0x43, 0xc3, 0x42, 0xc2, 0x41, 0xc1, 0x40, 0x40, 0x3f, 0x54, 0x02, 0x00, 0x03, 0x01, 0x6b, 0x5f,
	0x44, 0xde,
}

@(private = "file", rodata)
Z_OFFS := [159]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x95, 0x04, 0x00, 0x46, 0x90, 0x23, 0x2b, 0x70, 0xab, 0x69,
	0x0c, 0x3c, 0xda, 0xe1, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f, 0x7e,
	0x26, 0x8d, 0x4a, 0x1a, 0x95, 0x9c, 0xe9, 0x9c, 0xe9, 0x9c, 0xe9, 0x9c, 0xe9, 0x9c, 0xe9, 0x9c,
	0xe9, 0x9c, 0xe9, 0x9c, 0x19, 0xac, 0x4c, 0x01, 0x15, 0x00, 0x17, 0x00, 0x17, 0x00, 0xaf, 0xb7,
	0xbe, 0x7a, 0xea, 0xa7, 0x97, 0x3e, 0x7a, 0xe8, 0x9f, 0x77, 0xbe, 0x79, 0xe6, 0x97, 0x57, 0x3e,
	0x79, 0xe4, 0x03, 0x2b, 0x4e, 0xf1, 0x89, 0x4b, 0x3c, 0xe2, 0x10, 0x7f, 0xb8, 0xc3, 0x1b, 0xce,
	0xf0, 0x85, 0x27, 0xfc, 0xe0, 0x05, 0x1f, 0x78, 0xc0, 0x03, 0xa7, 0x79, 0x98, 0x67, 0x79, 0x94,
	0x27, 0x79, 0x90, 0x7f, 0xdc, 0xe3, 0x1d, 0xe7, 0xf8, 0xc6, 0x35, 0x9e, 0x71, 0x8c, 0x5f, 0xdc,
	0xe2, 0x4f, 0xe1, 0x21, 0x3c, 0x83, 0x47, 0xf0, 0x04, 0x1e, 0xc0, 0x73, 0x3d, 0xd6, 0x53, 0x3d,
	0xd4, 0x33, 0x3d, 0xd2, 0x13, 0x3d, 0xd0, 0xf3, 0x3c, 0xce, 0x00, 0x27, 0xfe, 0x17, 0xaa,
}

@(private = "file", rodata)
Z_STRS := [145]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x25, 0x04, 0x00, 0x52, 0x05, 0x0e, 0x0f, 0xd0, 0xb5, 0x01,
	0x65, 0xed, 0x16, 0x44, 0xbb, 0xbb, 0x7b, 0xa7, 0xc4, 0x80, 0x10, 0x01, 0x27, 0x30, 0x82, 0x70,
	0x49, 0x67, 0x45, 0x23, 0x77, 0x39, 0x67, 0x45, 0x23, 0x77, 0x29, 0x67, 0x45, 0x23, 0x77, 0xf9,
	0xb3, 0xa2, 0x91, 0xbb, 0xf4, 0x59, 0xd1, 0xc8, 0x5d, 0xf6, 0xac, 0x68, 0xe4, 0x2e, 0xc1, 0x08,
	0x82, 0x04, 0x23, 0x88, 0x3d, 0x20, 0xe0, 0xd7, 0x22, 0x0e, 0x8d, 0x35, 0x91, 0x3b, 0xd6, 0x44,
	0xee, 0x58, 0x13, 0xb9, 0x87, 0xc6, 0x9a, 0xc8, 0x1d, 0x6b, 0x22, 0x77, 0x4c, 0x13, 0xb9, 0x87,
	0xc6, 0x9a, 0xc8, 0x1d, 0x6b, 0x22, 0x77, 0xac, 0x89, 0xdc, 0x43, 0x63, 0x4d, 0xe4, 0x8e, 0x35,
	0x91, 0x3b, 0xa6, 0x89, 0xdc, 0x43, 0x63, 0x4d, 0xe4, 0x8e, 0x35, 0x91, 0x3b, 0xd6, 0x44, 0xee,
	0xa1, 0xb1, 0x26, 0x72, 0xc7, 0x9a, 0xc8, 0x1d, 0xf3, 0x4d, 0x44, 0x48, 0x49, 0xe1, 0x87, 0xc0,
	0x54,
}

@(private = "file", rodata)
Z_BOMB := [51]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x54, 0x00, 0x00, 0x10, 0x00, 0x00, 0x01, 0x00, 0xfb, 0xff,
	0x39, 0xc0, 0x02, 0x02, 0x00, 0x10, 0x00, 0x02, 0x00, 0x10, 0x00, 0x02, 0x00, 0x10, 0x00, 0x02,
	0x00, 0x10, 0x00, 0x02, 0x00, 0x10, 0x00, 0x02, 0x00, 0x10, 0x00, 0x03, 0x00, 0x10, 0x00, 0xf1,
	0x3e, 0x16, 0xe1,
}

// Minimal local FlatBuffers writer for crafting spec-exact Arrow IPC streams (ZSTD, temporal, decimal, Map, etc.).
@(private = "file")
Test_Fbb :: struct {
	buf:     [dynamic]u8,
	head:    int,
	slots:   [dynamic]u32,
	obj_end: u32,
}

@(private = "file")
tfbb_init :: proc(b: ^Test_Fbb) {
	b.buf = make([dynamic]u8, 256)
	b.head = 256
}

@(private = "file")
tfbb_destroy :: proc(b: ^Test_Fbb) {
	delete(b.buf)
	delete(b.slots)
	b^ = {}
}

@(private = "file")
tfbb_offset :: proc(b: ^Test_Fbb) -> u32 {
	return u32(len(b.buf) - b.head)
}

@(private = "file")
tfbb_prep :: proc(b: ^Test_Fbb, align, extra: int) {
	used := len(b.buf) - b.head
	pad := (-(used + extra)) & (align - 1)
	need := pad + extra
	if b.head < need {
		old_len := len(b.buf)
		new_len := old_len * 2
		for new_len - used < need { new_len *= 2 }
		nb := make([dynamic]u8, new_len)
		copy(nb[new_len - used:], b.buf[b.head:])
		delete(b.buf)
		b.buf = nb
		b.head = new_len - used
	}
	b.head -= pad
	for i in 0 ..< pad { b.buf[b.head + i] = 0 }
}

@(private = "file")
tfbb_put :: proc(b: ^Test_Fbb, v: $T) {
	tfbb_prep(b, size_of(T), size_of(T))
	b.head -= size_of(T)
	when T == u8 || T == i8 {
		b.buf[b.head] = u8(v)
	} else when T == u16 || T == i16 {
		intrinsics.unaligned_store((^u16le)(&b.buf[b.head]), u16le(v))
	} else when T == u32 || T == i32 {
		intrinsics.unaligned_store((^u32le)(&b.buf[b.head]), u32le(v))
	} else when T == i64 {
		intrinsics.unaligned_store((^i64le)(&b.buf[b.head]), i64le(v))
	}
}

@(private = "file")
tfbb_str :: proc(b: ^Test_Fbb, s: string) -> u32 {
	tfbb_put(b, u8(0))
	tfbb_prep(b, 4, len(s) + 4)
	b.head -= len(s)
	copy(b.buf[b.head:], s)
	tfbb_put(b, u32(len(s)))
	return tfbb_offset(b)
}

@(private = "file")
tfbb_off_vec :: proc(b: ^Test_Fbb, offs: []u32) -> u32 {
	tfbb_prep(b, 4, len(offs) * 4 + 4)
	for i := len(offs) - 1; i >= 0; i -= 1 {
		tfbb_prep(b, 4, 4)
		rel := tfbb_offset(b) - offs[i] + 4
		tfbb_put(b, rel)
	}
	tfbb_put(b, u32(len(offs)))
	return tfbb_offset(b)
}

@(private = "file")
tfbb_start :: proc(b: ^Test_Fbb, n: int) {
	resize(&b.slots, n)
	for i in 0 ..< n { b.slots[i] = 0 }
	b.obj_end = tfbb_offset(b)
}

@(private = "file")
tfbb_slot :: proc(b: ^Test_Fbb, s: int, v: $T, def: T = {}) {
	if v == def { return }
	when T == bool {
		tfbb_put(b, u8(1 if v else 0))
	} else {
		tfbb_put(b, v)
	}
	b.slots[s] = tfbb_offset(b)
}
@(private = "file")
tfbb_slot_off :: proc(b: ^Test_Fbb, s: int, off: u32) {
	if off != 0 {
		tfbb_prep(b, 4, 4)
		rel := tfbb_offset(b) - off + 4
		tfbb_put(b, rel)
		b.slots[s] = tfbb_offset(b)
	}
}

@(private = "file")
tfbb_end :: proc(b: ^Test_Fbb) -> u32 {
	tfbb_put(b, i32(0))
	obj := tfbb_offset(b)
	n := len(b.slots)
	for n > 0 && b.slots[n - 1] == 0 { n -= 1 }
	for i := n - 1; i >= 0; i -= 1 {
		off := u16(obj - b.slots[i]) if b.slots[i] != 0 else 0
		tfbb_put(b, off)
	}
	tfbb_put(b, u16(obj - b.obj_end))
	tfbb_put(b, u16((n + 2) * 2))
	vt := tfbb_offset(b)
	obj_pos := len(b.buf) - int(obj)
	intrinsics.unaligned_store((^i32le)(&b.buf[obj_pos]), i32le(i32(vt) - i32(obj)))
	return obj
}

@(private = "file")
tfbb_finish :: proc(b: ^Test_Fbb, root: u32) -> []u8 {
	tfbb_prep(b, 4, 4)
	rel := tfbb_offset(b) - root + 4
	tfbb_put(b, rel)
	return b.buf[b.head:]
}

@(private = "file")
append_encapsulated_msg :: proc(dst: ^[dynamic]u8, fb: []u8, body: []u8) {
	pad_m := (-len(fb)) & 7
	msize := i32(len(fb) + pad_m)
	hdr: [8]u8
	intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(0xFFFFFFFF))
	intrinsics.unaligned_store((^i32le)(&hdr[4]), i32le(msize))
	append(dst, ..hdr[:])
	append(dst, ..fb)
	for _ in 0 ..< pad_m { append(dst, 0) }
	if len(body) > 0 {
		append(dst, ..body)
		pad_b := (-len(body)) & 7
		for _ in 0 ..< pad_b { append(dst, 0) }
	}
}

@(private = "file")
encode_test_field :: proc(b: ^Test_Fbb, f: ^arrow.Field) -> u32 {
	name_off := tfbb_str(b, f.name)
	ch_off: u32
	if len(f.children) > 0 {
		co := make([]u32, len(f.children))
		defer delete(co)
		for &c, i in f.children { co[i] = encode_test_field(b, &c) }
		ch_off = tfbb_off_vec(b, co)
	}
	type_off: u32
	#partial switch f.kind {
	case .Int:
		tfbb_start(b, 2)
		tfbb_slot(b, 0, f.bit_width, i32(0))
		tfbb_slot(b, 1, f.is_signed, false)
		type_off = tfbb_end(b)
	case .Floating_Point:
		tfbb_start(b, 1)
		tfbb_slot(b, 0, i16(f.precision), i16(0))
		type_off = tfbb_end(b)
	case .Decimal:
		tfbb_start(b, 3)
		tfbb_slot(b, 0, f.dec_prec, i32(0))
		tfbb_slot(b, 1, f.dec_scale, i32(0))
		tfbb_slot(b, 2, f.bit_width, i32(128))
		type_off = tfbb_end(b)
	case .Date:
		tfbb_start(b, 1)
		tfbb_slot(b, 0, i16(f.date_unit), i16(1))
		type_off = tfbb_end(b)
	case .Time:
		tfbb_start(b, 2)
		tfbb_slot(b, 0, i16(f.time_unit), i16(1))
		tfbb_slot(b, 1, f.bit_width, i32(32))
		type_off = tfbb_end(b)
	case .Timestamp:
		tz := tfbb_str(b, f.timezone) if len(f.timezone) > 0 else 0
		tfbb_start(b, 2)
		tfbb_slot(b, 0, i16(f.time_unit), i16(0))
		tfbb_slot_off(b, 1, tz)
		type_off = tfbb_end(b)
	case .Fixed_Size_Bin:
		tfbb_start(b, 1)
		tfbb_slot(b, 0, f.bit_width, i32(0))
		type_off = tfbb_end(b)
	case .Fixed_Size_List:
		tfbb_start(b, 1)
		tfbb_slot(b, 0, f.bit_width, i32(0))
		type_off = tfbb_end(b)
	case .Map:
		tfbb_start(b, 1)
		tfbb_slot(b, 0, false, false)
		type_off = tfbb_end(b)
	case:
		tfbb_start(b, 0)
		type_off = tfbb_end(b)
	}
	dict_off: u32
	if f.has_dict {
		tfbb_start(b, 2)
		tfbb_slot(b, 0, f.dict_index_bits, i32(0))
		tfbb_slot(b, 1, f.dict_signed, false)
		idx_off := tfbb_end(b)
		tfbb_start(b, 4)
		tfbb_slot(b, 0, f.dict_id, i64(0))
		tfbb_slot_off(b, 1, idx_off)
		tfbb_slot(b, 2, f.dict_ordered, false)
		dict_off = tfbb_end(b)
	}
	tfbb_start(b, 7)
	tfbb_slot_off(b, 0, name_off)
	tfbb_slot(b, 1, f.nullable, false)
	tfbb_slot(b, 2, u8(f.kind), u8(0))
	tfbb_slot_off(b, 3, type_off)
	tfbb_slot_off(b, 4, dict_off)
	tfbb_slot_off(b, 5, ch_off)
	return tfbb_end(b)
}

@(private)
Test_Field_Node :: struct {
	length:     i64,
	null_count: i64,
}

@(private = "file")
Test_Buffer_Desc :: struct {
	offset: i64,
	length: i64,
}

@(private = "file")
TEST_METADATA_VERSION_V5 :: i16(4)

@(private = "file")
TEST_HDR_SCHEMA :: u8(1)

@(private = "file")
TEST_HDR_RECORD_BATCH :: u8(3)

@(private)
build_custom_ipc_stream :: proc(
	fields: []arrow.Field,
	batches_rows: []i64,
	batches_nodes: [][]Test_Field_Node,
	batches_raw_bufs: [][][]u8,
	codec: arrow.Compression_Codec,
) -> []u8 {
	out := make([dynamic]u8)
	// Schema message.
	b: Test_Fbb
	tfbb_init(&b)
	defer tfbb_destroy(&b)
	fo := make([]u32, len(fields))
	defer delete(fo)
	for &f, i in fields { fo[i] = encode_test_field(&b, &f) }
	fv := tfbb_off_vec(&b, fo)
	tfbb_start(&b, 4)
	tfbb_slot_off(&b, 1, fv)
	sch := tfbb_end(&b)
	tfbb_start(&b, 5)
	tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
	tfbb_slot(&b, 1, TEST_HDR_SCHEMA, u8(0))
	tfbb_slot_off(&b, 2, sch)
	msg := tfbb_end(&b)
	append_encapsulated_msg(&out, tfbb_finish(&b, msg), nil)

	// RecordBatch messages.
	for bi in 0 ..< len(batches_rows) {
		body := make([dynamic]u8)
		defer delete(body)
		bdescs := make([]Test_Buffer_Desc, len(batches_raw_bufs[bi]))
		defer delete(bdescs)
		for raw, k in batches_raw_bufs[bi] {
			for len(body) & 7 != 0 { append(&body, 0) }
			off := i64(len(body))
			if len(raw) > 0 { append(&body, ..raw) }
			bdescs[k] = {offset = off, length = i64(len(raw))}
		}
		for len(body) & 7 != 0 { append(&body, 0) }

		tfbb_destroy(&b)
		tfbb_init(&b)
		tfbb_prep(&b, 8, len(bdescs) * 16)
		for k := len(bdescs) - 1; k >= 0; k -= 1 {
			tfbb_put(&b, bdescs[k].length)
			tfbb_put(&b, bdescs[k].offset)
		}
		tfbb_put(&b, u32(len(bdescs)))
		boff := tfbb_offset(&b)

		fnodes := batches_nodes[bi]
		tfbb_prep(&b, 8, len(fnodes) * 16)
		for k := len(fnodes) - 1; k >= 0; k -= 1 {
			tfbb_put(&b, fnodes[k].null_count)
			tfbb_put(&b, fnodes[k].length)
		}
		tfbb_put(&b, u32(len(fnodes)))
		noff := tfbb_offset(&b)

		comp_off: u32
		if codec == .Zstd {
			tfbb_start(&b, 2)
			tfbb_slot(&b, 0, i8(1), i8(0)) // ZSTD = 1
			comp_off = tfbb_end(&b)
		} else if codec == .LZ4_Frame {
			tfbb_start(&b, 2)
			comp_off = tfbb_end(&b)
		}
		tfbb_start(&b, 4)
		tfbb_slot(&b, 0, batches_rows[bi], i64(0))
		tfbb_slot_off(&b, 1, noff)
		tfbb_slot_off(&b, 2, boff)
		tfbb_slot_off(&b, 3, comp_off)
		rboff := tfbb_end(&b)

		tfbb_start(&b, 5)
		tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
		tfbb_slot(&b, 1, TEST_HDR_RECORD_BATCH, u8(0))
		tfbb_slot_off(&b, 2, rboff)
		tfbb_slot(&b, 3, i64(len(body)), i64(0))
		rm := tfbb_end(&b)
		append_encapsulated_msg(&out, tfbb_finish(&b, rm), body[:])
	}

	// EOS marker.
	eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
	append(&out, ..eos[:])
	return out[:]
}

@(private = "file")
wrap_ipc_compressed :: proc(uncomp_len: i64, compressed: []u8) -> []u8 {
	out := make([]u8, 8 + len(compressed))
	intrinsics.unaligned_store((^i64le)(&out[0]), i64le(uncomp_len))
	copy(out[8:], compressed)
	return out
}

@(test)
arrow_zstd_ipc_real_vectors_and_parallel_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	fields := [2]arrow.Field{
		{name = "id", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		{name = "tag", kind = .Utf8, nullable = false},
	}
	z_ints_buf := wrap_ipc_compressed(512, Z_INTS[:])
	defer delete(z_ints_buf)
	z_offs_buf := wrap_ipc_compressed(260, Z_OFFS[:])
	defer delete(z_offs_buf)
	z_strs_buf := wrap_ipc_compressed(384, Z_STRS[:])
	defer delete(z_strs_buf)

	// Two ZSTD batches (128 rows total) to also exercise parallel RecordBatch ZSTD decode!
	fn0 := [2]Test_Field_Node{{length = 64, null_count = 0}, {length = 64, null_count = 0}}
	fb0 := [5][]u8{nil, z_ints_buf, nil, z_offs_buf, z_strs_buf}
	stream := build_custom_ipc_stream(
		fields[:],
		[]i64{64, 64},
		[][]Test_Field_Node{fn0[:], fn0[:]},
		[][][]u8{fb0[:], fb0[:]},
		.Zstd,
	)
	defer delete(stream)

	testing.expect_value(t, arrow.validate(stream, .Stream), nil)

	doc_serial, err_s := arrow.build(stream, .Stream)
	testing.expect_value(t, err_s, nil)
	defer tape.destroy(&doc_serial)
	testing.expect(t, .Owns_Src in doc_serial.flags)

	json_serial, _, js_err := json.write(&doc_serial)
	testing.expect_value(t, js_err, nil)
	defer delete(json_serial)

	// Verify exact row 0 and row 127 values.
	r := tape.Reader{doc = &doc_serial}
	root_len, root_p, _ := tape.length(r, tape.ROOT, context.allocator)
	testing.expect_value(t, root_p, tape.Presence.Found)
	testing.expect_value(t, root_len, 128)
	row0, _ := tape.element(r, tape.ROOT, 0)
	id0, _ := tape.member(r, row0, "id")
	n0, ok0 := tape.node_number(&doc_serial, id0)
	testing.expect(t, ok0 && i64(n0.bits) == 100)
	tag0, _ := tape.member(r, row0, "tag")
	buf: [32]u8
	s0, sok0 := tape.node_text(&doc_serial, tag0, buf[:])
	testing.expect(t, sok0 && s0 == "row_00")

	row127, _ := tape.element(r, tape.ROOT, 127)
	id127, _ := tape.member(r, row127, "id")
	n127, ok127 := tape.node_number(&doc_serial, id127)
	testing.expect(t, ok127 && i64(n127.bits) == 163)
	tag127, _ := tape.member(r, row127, "tag")
	s127, sok127 := tape.node_text(&doc_serial, tag127, buf[:])
	testing.expect(t, sok127 && s127 == "row_63")

	// Parallel vs serial exact parity via `host.Pool`!
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	doc_par, err_p := arrow.build(stream, .Stream, {runner = &pool.runner})
	testing.expect_value(t, err_p, nil)
	defer tape.destroy(&doc_par)

	json_par, _, jp_err := json.write(&doc_par)
	testing.expect_value(t, jp_err, nil)
	defer delete(json_par)
	testing.expect_value(t, string(json_par), string(json_serial))

	// Column-pruned ZSTD scan reads only `tag` column!
	dem, derr := tape.demand_of({{tape.All{}, tape.Name("tag")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)
	sdoc, serr := arrow.scan(stream, &dem, .Stream)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)
}

@(test)
arrow_temporal_decimal_fixed_and_nested_types :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Test Date32, Date64, Time32(s), Time64(us), Timestamp(ms, UTC), Decimal128(10, 2),
	// FixedSizeBinary(3), FixedSizeList(2 x i32), LargeList(i32), and Map(Utf8 -> i64).
	fsl_child := [1]arrow.Field{{name = "item", kind = .Int, bit_width = 32, is_signed = true}}
	ll_child := [1]arrow.Field{{name = "item", kind = .Int, bit_width = 32, is_signed = true}}
	map_kv := [2]arrow.Field{
		{name = "key", kind = .Utf8, nullable = false},
		{name = "value", kind = .Int, bit_width = 64, is_signed = true, nullable = true},
	}
	map_entries := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = map_kv[:]}}

	fields := [10]arrow.Field{
		{name = "d32", kind = .Date, date_unit = .Day},
		{name = "d64", kind = .Date, date_unit = .Millisecond},
		{name = "t32", kind = .Time, time_unit = .Second, bit_width = 32},
		{name = "t64", kind = .Time, time_unit = .Microsecond, bit_width = 64},
		{name = "ts", kind = .Timestamp, time_unit = .Millisecond, timezone = "UTC"},
		{name = "dec", kind = .Decimal, dec_prec = 10, dec_scale = 2, bit_width = 128},
		{name = "bin3", kind = .Fixed_Size_Bin, bit_width = 3},
		{name = "pair", kind = .Fixed_Size_List, bit_width = 2, children = fsl_child[:]},
		{name = "llist", kind = .Large_List, children = ll_child[:]},
		{name = "attrs", kind = .Map, children = map_entries[:]},
	}

	// 2 rows!
	d32_b := [8]u8{} // day 0 (1970-01-01), day 20089 (2025-01-01)
	intrinsics.unaligned_store((^i32le)(&d32_b[0]), 0)
	intrinsics.unaligned_store((^i32le)(&d32_b[4]), 20089)

	d64_b := [16]u8{} // 0 ms, 86400000 ms (1970-01-02)
	intrinsics.unaligned_store((^i64le)(&d64_b[0]), 0)
	intrinsics.unaligned_store((^i64le)(&d64_b[8]), 86_400_000)

	t32_b := [8]u8{} // 3661s = 01:01:01, 45296s = 12:34:56
	intrinsics.unaligned_store((^i32le)(&t32_b[0]), 3661)
	intrinsics.unaligned_store((^i32le)(&t32_b[4]), 45296)

	t64_b := [16]u8{} // 1_500_000 us = 00:00:01.500000, 0 = 00:00:00
	intrinsics.unaligned_store((^i64le)(&t64_b[0]), 1_500_000)
	intrinsics.unaligned_store((^i64le)(&t64_b[8]), 0)

	ts_b := [16]u8{} // 0 ms = 1970-01-01T00:00:00Z, 1_735_689_600_500 ms = 2025-01-01T00:00:00.500Z
	intrinsics.unaligned_store((^i64le)(&ts_b[0]), 0)
	intrinsics.unaligned_store((^i64le)(&ts_b[8]), 1_735_689_600_500)

	dec_b := [32]u8{} // 12345 -> 123.45, -5 -> -0.05
	intrinsics.unaligned_store((^i128le)(&dec_b[0]), 12345)
	intrinsics.unaligned_store((^i128le)(&dec_b[16]), -5)

	bin3_b := [6]u8{'A', 'B', 'C', 0x01, 0x02, 0x03}

	// FixedSizeList(2): row0=[10,20], row1=[30,40]
	pair_vals := [16]u8{}
	intrinsics.unaligned_store((^i32le)(&pair_vals[0]), 10)
	intrinsics.unaligned_store((^i32le)(&pair_vals[4]), 20)
	intrinsics.unaligned_store((^i32le)(&pair_vals[8]), 30)
	intrinsics.unaligned_store((^i32le)(&pair_vals[12]), 40)

	// LargeList: row0=[7,8], row1=[]
	ll_offs := [24]u8{}
	intrinsics.unaligned_store((^i64le)(&ll_offs[0]), 0)
	intrinsics.unaligned_store((^i64le)(&ll_offs[8]), 2)
	intrinsics.unaligned_store((^i64le)(&ll_offs[16]), 2)
	ll_vals := [8]u8{}
	intrinsics.unaligned_store((^i32le)(&ll_vals[0]), 7)
	intrinsics.unaligned_store((^i32le)(&ll_vals[4]), 8)

	// Map(Utf8 -> i64): row0={"k1": 11, "k2": 22}, row1={"z": 99}
	map_offs := [12]u8{}
	intrinsics.unaligned_store((^i32le)(&map_offs[0]), 0)
	intrinsics.unaligned_store((^i32le)(&map_offs[4]), 2)
	intrinsics.unaligned_store((^i32le)(&map_offs[8]), 3)
	mk_offs := [16]u8{}
	intrinsics.unaligned_store((^i32le)(&mk_offs[0]), 0)
	intrinsics.unaligned_store((^i32le)(&mk_offs[4]), 2)
	intrinsics.unaligned_store((^i32le)(&mk_offs[8]), 4)
	intrinsics.unaligned_store((^i32le)(&mk_offs[12]), 5)
	mk_data := [5]u8{'k', '1', 'k', '2', 'z'}
	mv_vals := [24]u8{}
	intrinsics.unaligned_store((^i64le)(&mv_vals[0]), 11)
	intrinsics.unaligned_store((^i64le)(&mv_vals[8]), 22)
	intrinsics.unaligned_store((^i64le)(&mv_vals[16]), 99)

	fnodes := [?]Test_Field_Node{
		{2, 0}, {2, 0}, {2, 0}, {2, 0}, {2, 0}, {2, 0}, {2, 0}, // 7 flat cols
		{2, 0}, {4, 0}, // pair + item
		{2, 0}, {2, 0}, // llist + item
		{2, 0}, {3, 0}, {3, 0}, {3, 0}, // map + entries + key + value
	}
	fbufs := [?][]u8{
		nil, d32_b[:],
		nil, d64_b[:],
		nil, t32_b[:],
		nil, t64_b[:],
		nil, ts_b[:],
		nil, dec_b[:],
		nil, bin3_b[:],
		nil, nil, pair_vals[:], // FixedSizeList: validity + child(validity, values)
		nil, ll_offs[:], nil, ll_vals[:], // LargeList: validity, offs + child(validity, values)
		nil, map_offs[:], nil, nil, mk_offs[:], mk_data[:], nil, mv_vals[:], // Map
	}

	stream := build_custom_ipc_stream(
		fields[:],
		[]i64{2},
		[][]Test_Field_Node{fnodes[:]},
		[][][]u8{fbufs[:]},
		.None,
	)
	defer delete(stream)

	testing.expect_value(t, arrow.validate(stream, .Stream), nil)
	doc, berr := arrow.build(stream, .Stream)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	buf: [64]u8
	row0, _ := tape.element(r, tape.ROOT, 0)
	row1, _ := tape.element(r, tape.ROOT, 1)

	get_str :: proc(doc: ^tape.Document, row: tape.Node_Index, col: string, buf: []u8) -> string {
		cell, _ := tape.member(tape.Reader{doc = doc}, row, col)
		s, _ := tape.node_text(doc, cell, buf)
		return s
	}

	testing.expect_value(t, get_str(&doc, row0, "d32", buf[:]), "1970-01-01")
	testing.expect_value(t, get_str(&doc, row1, "d32", buf[:]), "2025-01-01")
	testing.expect_value(t, get_str(&doc, row1, "d64", buf[:]), "1970-01-02")
	testing.expect_value(t, get_str(&doc, row0, "t32", buf[:]), "01:01:01")
	testing.expect_value(t, get_str(&doc, row1, "t32", buf[:]), "12:34:56")
	testing.expect_value(t, get_str(&doc, row0, "t64", buf[:]), "00:00:01.5")
	testing.expect_value(t, get_str(&doc, row0, "ts", buf[:]), "1970-01-01T00:00:00Z")
	testing.expect_value(t, get_str(&doc, row1, "ts", buf[:]), "2025-01-01T00:00:00.5Z")
	testing.expect_value(t, get_str(&doc, row0, "dec", buf[:]), "123.45")
	testing.expect_value(t, get_str(&doc, row1, "dec", buf[:]), "-0.05")
	testing.expect_value(t, get_str(&doc, row0, "bin3", buf[:]), "ABC")

	// Decimal parses numerically via `node_number`.
	dec0, _ := tape.member(r, row0, "dec")
	dnum, dok := tape.node_number(&doc, dec0)
	testing.expect(t, dok && dnum.kind == .Float && transmute(f64)dnum.bits == 123.45)

	// FixedSizeList, LargeList, and Map.
	pair1, _ := tape.member(r, row1, "pair")
	pair1_n, _, _ := tape.length(r, pair1, context.allocator)
	testing.expect_value(t, pair1_n, 2)
	p1_1, _ := tape.element(r, pair1, 1)
	pn1, _ := tape.node_number(&doc, p1_1)
	testing.expect_value(t, i64(pn1.bits), i64(40))

	ll0, _ := tape.member(r, row0, "llist")
	ll0_n, _, _ := tape.length(r, ll0, context.allocator)
	testing.expect_value(t, ll0_n, 2)
	ll1, _ := tape.member(r, row1, "llist")
	ll1_n, _, _ := tape.length(r, ll1, context.allocator)
	testing.expect_value(t, ll1_n, 0)

	attrs0, _ := tape.member(r, row0, "attrs")
	k2, pk2 := tape.member(r, attrs0, "k2")
	testing.expect_value(t, pk2, tape.Presence.Found)
	k2n, _ := tape.node_number(&doc, k2)
	testing.expect_value(t, i64(k2n.bits), i64(22))
}

@(test)
arrow_streaming_records_across_batches :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[
		{"k": 1, "s": "a"}, {"k": 2, "s": "b"}, {"k": 3, "s": "c"},
		{"k": 4, "s": "d"}, {"k": 5, "s": "e"}, {"k": 6, "s": "f"},
		{"k": 7, "s": "g"}
	]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for comp in ([?]arrow.Compression_Codec{.None, .LZ4_Frame}) {
		ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 2, compression = comp})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)

		// `records_open` + `records_validate`
		rec := arrow.records_open(ipc, .Elements, .File)
		testing.expect_value(t, rec.err, nil)
		defer tape.destroy(&rec)
		bad: [4]tape.Record
		testing.expect_value(t, arrow.records_validate(&rec, bad[:]), 0)
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, rec.index, u64(7))

		// `records_scan` with window size 3 crossing 2-row batches (exercises retired-slab retention!).
		rec2 := arrow.records_open(ipc, .Elements, .File)
		testing.expect_value(t, rec2.err, nil)
		defer tape.destroy(&rec2)

		out_r: [3]tape.Record
		out_d: [3]tape.Document
		sum := i64(0)
		total := 0
		for {
			n := arrow.records_scan(&rec2, nil, out_r[:], out_d[:])
			if n == 0 { break }
			for i in 0 ..< n {
				kv, p := tape.member(tape.Reader{doc = &out_d[i]}, tape.ROOT, "k")
				testing.expect_value(t, p, tape.Presence.Found)
				num, ok := tape.node_number(&out_d[i], kv)
				testing.expect(t, ok)
				sum += i64(num.bits)
				total += 1
			}
		}
		testing.expect_value(t, rec2.err, nil)
		testing.expect_value(t, total, 7)
		testing.expect_value(t, sum, i64(28))

		// `records_next` across all compression codecs.
		rec3 := arrow.records_open(ipc, .Elements, .File)
		testing.expect_value(t, rec3.err, nil)
		defer tape.destroy(&rec3)
		r3: [4]tape.Record
		found := 0
		for {
			n := arrow.records_next(&rec3, r3[:])
			if n == 0 { break }
			found += n
		}
		testing.expect_value(t, found, 7)
		testing.expect_value(t, rec3.err, nil)
	}
}

@(test)
arrow_unmarshal_marshal_check_and_edit_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Item :: struct {
		id:    i64    `arrow:"id"`,
		label: string `arrow:"label"`,
		ok:    bool   `arrow:"ok"`,
		val:   f64    `arrow:"val"`,
	}
	in_rows := []Item{
		{id = 10, label = "alpha", ok = true, val = 1.5},
		{id = -20, label = "beta", ok = false, val = -3.25},
		{id = 30, label = "gamma", ok = true, val = 0.0},
	}

	plan, perr := arrow.plan_make([]Item)
	testing.expect_value(t, perr, nil)
	defer arrow.plan_destroy(&plan)

	ipc, merr := arrow.marshal(&in_rows, .File, {}, {}, &plan)
	testing.expect_value(t, merr, nil)
	defer delete(ipc)

	// Also verify `marshal_to` produces identical bytes.
	var_buf: bytes.Buffer
	bytes.buffer_init_allocator(&var_buf, 0, 256)
	defer bytes.buffer_destroy(&var_buf)
	mterr := arrow.marshal_to(bytes.buffer_to_stream(&var_buf), &in_rows, .File, {}, {}, &plan)
	testing.expect_value(t, mterr, nil)
	testing.expect_value(t, string(bytes.buffer_to_bytes(&var_buf)), string(ipc))

	// `unmarshal` round-trip.
	out_rows: []Item
	uerr := arrow.unmarshal(ipc, &out_rows, .File)
	testing.expect_value(t, uerr, nil)
	defer {
		for r in out_rows { delete(r.label) }
		delete(out_rows)
	}
	testing.expect_value(t, len(out_rows), len(in_rows))
	for i in 0 ..< len(in_rows) {
		testing.expect_value(t, out_rows[i].id, in_rows[i].id)
		testing.expect_value(t, out_rows[i].label, in_rows[i].label)
		testing.expect_value(t, out_rows[i].ok, in_rows[i].ok)
		testing.expect_value(t, out_rows[i].val, in_rows[i].val)
	}

	// `rules.Description` -> `schema_check.compile` -> `arrow.check` succeeds on valid data.
	desc := rules.description_init()
	defer rules.description_destroy(&desc)
	n_id := rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
	n_lbl := rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
	n_ok := rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.Bool}, array = -1, object = -1})
	n_val := rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.Number, .Integer}, array = -1, object = -1})
	ms := make([]rules.Member, 4)
	ms[0] = {name = "id", node = n_id, required = true}
	ms[1] = {name = "label", node = n_lbl, required = true}
	ms[2] = {name = "ok", node = n_ok, required = true}
	ms[3] = {name = "val", node = n_val, required = true}
	obj_i := i32(len(desc.objects)); append(&desc.objects, rules.Object{members = ms, additional = rules.NONE, keys = rules.NONE})
	n_row := rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.Object}, array = -1, object = obj_i})
	arr_i := i32(len(desc.arrays)); append(&desc.arrays, rules.Array{items = n_row})
	desc.root = rules.Node_Index(len(desc.nodes)); append(&desc.nodes, rules.Node{kinds = {.Array}, array = arr_i, object = -1})

	cplan, cerr := schema_check.compile(&desc)
	testing.expect_value(t, cerr.kind, schema_check.Error_Kind.None)
	defer schema_check.plan_destroy(&cplan)

	res := arrow.check(ipc, &cplan, .File)
	defer schema_check.result_destroy(&res)
	testing.expect(t, res.valid)

	// Invalid Arrow bytes fail `check` cleanly with `.Walk`.
	bad_res := arrow.check(ipc[:10], &cplan, .File)
	defer schema_check.result_destroy(&bad_res)
	testing.expect(t, !bad_res.valid)
	testing.expect_value(t, bad_res.err.kind, schema_check.Error_Kind.Walk)
}

@(test)
arrow_adversarial_truncation_bombs_and_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. ZSTD decompression bomb capped by `budget.memory`.
	bomb_fields := [1]arrow.Field{{name = "z", kind = .Int, bit_width = 64, is_signed = true}}
	bomb_buf := wrap_ipc_compressed(1024 * 1024, Z_BOMB[:])
	defer delete(bomb_buf)
	bfn := [1]Test_Field_Node{{length = 131_072, null_count = 0}}
	bfb := [2][]u8{nil, bomb_buf}
	bomb_stream := build_custom_ipc_stream(
		bomb_fields[:],
		[]i64{131_072},
		[][]Test_Field_Node{bfn[:]},
		[][][]u8{bfb[:]},
		.Zstd,
	)
	defer delete(bomb_stream)

	// Under 64 KiB budget, ZSTD bomb MUST be rejected cleanly with zero leaks.
	_, berr := arrow.build(bomb_stream, .Stream, {budget = {memory = 64 * 1024}})
	testing.expect(t, berr != nil)
	verr := arrow.validate(bomb_stream, .Stream, {budget = {memory = 64 * 1024}})
	testing.expect(t, verr != nil)

	// 2. Every prefix truncation of valid File & Stream IPC buffers must fail cleanly with zero leaks.
	json_txt := `[{"a":1,"b":"hello"},{"a":2,"b":"world"}]`
	jdoc, _ := json.build(transmute([]u8)json_txt)
	defer tape.destroy(&jdoc)
	for spec in ([?]arrow.Spec{.File, .Stream}) {
		ipc, _, werr := arrow.write(&jdoc, spec, {}, {compression = .LZ4_Frame})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)
		for cut in 0 ..< len(ipc) {
			if spec == .Stream && cut == len(ipc) - 8 {
				// Valid stream without optional trailing EOS marker is permitted by Arrow IPC spec.
				continue
			}
			v := arrow.validate(ipc[:cut], spec)
			if v == nil {
				doc, b := arrow.build(ipc[:cut], spec)
				if b == nil { tape.destroy(&doc) }
			}
		}
	}

	// 3. Budget limits (`nodes`, `steps`) and `Bad_Option`.
	ipc_plain, _, _ := arrow.write(&jdoc, .File)
	defer delete(ipc_plain)
	_, nerr := arrow.build(ipc_plain, .File, {budget = {nodes = 2}})
	_, is_ex := nerr.(tape.Exceeded)
	testing.expect(t, is_ex)
	_, serr := arrow.build(ipc_plain, .File, {budget = {steps = 1}})
	_, is_ex2 := serr.(tape.Exceeded)
	testing.expect(t, is_ex2)
	_, spec_err := arrow.build(ipc_plain, arrow.Spec(99))
	_, is_bo := spec_err.(tape.Bad_Option)
	testing.expect(t, is_bo)

	// 4. Corrupt ZSTD frame inside Arrow IPC buffer returns clean fault, zero leaks.
	bad_z := [8]u8{0x28, 0xb5, 0x2f, 0xfd, 0xFF, 0xFF, 0xFF, 0xFF}
	bad_z_buf := wrap_ipc_compressed(64, bad_z[:])
	defer delete(bad_z_buf)
	cfn := [1]Test_Field_Node{{length = 8, null_count = 0}}
	cfb := [2][]u8{nil, bad_z_buf}
	corrupt_stream := build_custom_ipc_stream(
		bomb_fields[:],
		[]i64{8},
		[][]Test_Field_Node{cfn[:]},
		[][][]u8{cfb[:]},
		.Zstd,
	)
	defer delete(corrupt_stream)
	testing.expect(t, arrow.validate(corrupt_stream, .Stream) != nil)
	_, cb_err := arrow.build(corrupt_stream, .Stream)
	testing.expect(t, cb_err != nil)
}

@(test)
arrow_safety_decimal256_empty_key_and_nested_multibatch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty object key `[{"": 1}]` must round-trip cleanly without invalid free.
	{
		ipc := arrow_write_json(t, `[{"":1},{"":2}]`)
		defer delete(ipc)
		out_json := arrow_readback_json(t, ipc, .File)
		defer delete(transmute([]u8)out_json)
		testing.expect_value(t, out_json, `[{"":1},{"":2}]`)
	}

	// 2. Multi-batch nested struct + formatted Date/Decimal columns (no mutation of `Schema.fields`).
	{
		ipc := arrow_write_json(t, `[{"meta":{"a":1,"b":"x"}},{"meta":{"a":2,"b":"y"}},{"meta":{"a":3,"b":"z"}}]`, .Stream, {sort_keys = true}, {batch_rows = 1, compression = .LZ4_Frame})
		defer delete(ipc)

		rec := arrow.records_open(ipc, .Elements, .Stream)
		defer tape.destroy_records(&rec)
		recs: [4]tape.Record
		docs: [4]tape.Document
		n := arrow.records_scan(&rec, nil, recs[:], docs[:])
		testing.expect_value(t, n, 3)
		testing.expect_value(t, rec.err, nil)
		wants := [3]string{`{"meta":{"a":1,"b":"x"}}`, `{"meta":{"a":2,"b":"y"}}`, `{"meta":{"a":3,"b":"z"}}`}
		for i in 0 ..< n {
			txt, _, jw := json.write(&docs[i])
			testing.expect_value(t, jw, nil)
			defer delete(txt)
			testing.expect_value(t, string(txt), wants[i])
		}
	}

	// 3. True Decimal256 (value > 2^128 and negative) + Decimal128(0, scale < 0) emitting `"0"` + year > 9999.
	{
		fields := [?]arrow.Field{
			{name = "d256", kind = .Decimal, dec_prec = 76, dec_scale = 2, bit_width = 256, nullable = true},
			{name = "d0", kind = .Decimal, dec_prec = 10, dec_scale = -3, bit_width = 128, nullable = true},
			{name = "dt", kind = .Date, date_unit = .Day, nullable = true},
		}
		// 2 rows:
		// Row 0: d256 = 2^128 (limb[2] = 1 -> 3402823669209384634633746074317682114.56), d0 = 0, dt = year 10000 (day 2932897 -> 10000-01-01)
		// Row 1: d256 = -2^128, d0 = 5 -> "5000", dt = -719529 (-0001-12-31)
		d256_raw: [64]u8
		d256_raw[16] = 1 // +2^128
		// -2^128 in two's complement 256-bit LE: low 16 bytes = 0, high 16 bytes = 0xFFFFFFFF_FFFFFFFF_FFFFFFFF_FFFFFFFF
		for k in 16 ..< 32 { d256_raw[32 + k] = 0xFF }

		d0_raw: [32]u8
		d0_raw[16] = 5 // row 1 = 5 with scale -3 -> "5000"

		dt_raw: [8]u8
		intrinsics.unaligned_store((^i32le)(&dt_raw[0]), i32le(2932897)) // 10000-01-01
		intrinsics.unaligned_store((^i32le)(&dt_raw[4]), i32le(-719529)) // -0001-12-31

		fns := [?]Test_Field_Node{{length = 2}, {length = 2}, {length = 2}}
		bufs := [?][]u8{nil, d256_raw[:], nil, d0_raw[:], nil, dt_raw[:]}
		stream := build_custom_ipc_stream(fields[:], []i64{2}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(stream)

		doc, berr := arrow.build(stream, .Stream)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		out_json, _, oerr := json.write(&doc)
		testing.expect_value(t, oerr, nil)
		defer delete(out_json)
		testing.expect_value(t, string(out_json), `[{"d256":3402823669209384634633746074317682114.56,"d0":0,"dt":"10000-01-01"},{"d256":-3402823669209384634633746074317682114.56,"d0":5000,"dt":"-0001-12-31"}]`)
	}

	// 4. Negative FieldNode.length / mismatched top-level FieldNode.length rejected.
	{
		fields := [1]arrow.Field{{name = "x", kind = .Date, date_unit = .Day}}
		dt_raw: [4]u8
		bad_fn := [1]Test_Field_Node{{length = -1, null_count = 0}}
		bufs := [2][]u8{nil, dt_raw[:]}
		s1 := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{bad_fn[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s1)
		_, e1 := arrow.build(s1, .Stream)
		testing.expect(t, e1 != nil)

		mismatch_fn := [1]Test_Field_Node{{length = 5, null_count = 0}}
		s2 := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{mismatch_fn[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s2)
		_, e2 := arrow.build(s2, .Stream)
		testing.expect(t, e2 != nil)
	}

	// 5. LZ4_Frame bomb with declared uncomp_len == 0 rejected cleanly.
	{
		fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 64, is_signed = true}}
		// Valid LZ4 frame decompressing to 8 zero bytes, wrapped with uncomp_len == 0.
		lz4_8 := [?]u8{
			0x04, 0x22, 0x4D, 0x18, // LZ4 magic
			0x60, 0x40, 0x82,       // FLG=0x60 (B.Indep), BD=0x40 (64KB), HC
			0x08, 0x00, 0x00, 0x80, // uncompressed block of 8 bytes
			0, 0, 0, 0, 0, 0, 0, 0,
			0x00, 0x00, 0x00, 0x00, // EndMark
		}
		wrapped := wrap_ipc_compressed(0, lz4_8[:])
		defer delete(wrapped)
		fns := [1]Test_Field_Node{{length = 0, null_count = 0}}
		bufs := [2][]u8{nil, wrapped}
		s := build_custom_ipc_stream(fields[:], []i64{0}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .LZ4_Frame)
		defer delete(s)
		_, berr := arrow.build(s, .Stream)
		testing.expect(t, berr != nil)
	}

	// 6. validate vs build parity: invalid UTF-8 bytes in a NULL row must be skipped by both validate & build.
	{
		fields := [1]arrow.Field{{name = "s", kind = .Utf8, nullable = true}}
		val_b := [1]u8{0b0000_0010} // row 0 is NULL, row 1 is valid
		offs_b := [12]u8{0, 0, 0, 0, 2, 0, 0, 0, 4, 0, 0, 0} // row 0: [0..2) invalid UTF-8, row 1: [2..4) "ok"
		data_b := [4]u8{0xFF, 0xFE, 'o', 'k'}
		fns := [1]Test_Field_Node{{length = 2, null_count = 1}}
		bufs := [3][]u8{val_b[:], offs_b[:], data_b[:]}
		s := build_custom_ipc_stream(fields[:], []i64{2}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		testing.expect_value(t, arrow.validate(s, .Stream), nil)
		doc, berr := arrow.build(s, .Stream)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
	}

	// 7. Cyclic rules.Description refused cleanly in from_rules_description.
	{
		d: rules.Description
		d.allocator = context.allocator
		d.nodes.allocator = context.allocator
		d.objects.allocator = context.allocator
		defer rules.description_destroy(&d)

		members := make([]rules.Member, 1)
		members[0] = {name = "self", node = 0}
		append(&d.objects, rules.Object{members = members, additional = rules.NONE, keys = rules.NONE})
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
		d.root = 0

		_, merr := arrow.from_rules_description(&d)
		testing.expect_value(t, merr, rules.Schema_Map_Error.Unsupported_Rule)
	}

	// 8. Explicit schema integer overflow refused cleanly.
	{
		jdoc, _ := json.build(transmute([]u8)string(`[{"x":999}]`))
		defer tape.destroy(&jdoc)
		sch_fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 8, is_signed = true}}
		sch := arrow.Schema{fields = sch_fields[:]}
		_, _, werr := arrow.write(&jdoc, .File, {}, {schema = &sch})
		testing.expect(t, werr != nil)
	}

	// 9. Scalar Field with non-empty children must be rejected cleanly.
	{
		child := [1]arrow.Field{{name = "c", kind = .Int, bit_width = 32, is_signed = true}}
		bad_fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 32, is_signed = true, children = child[:]}}
		raw4: [4]u8
		fns := [1]Test_Field_Node{{length = 1, null_count = 0}}
		bufs := [2][]u8{nil, raw4[:]}
		s := build_custom_ipc_stream(bad_fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		testing.expect(t, arrow.validate(s, .Stream) != nil)
		_, berr := arrow.build(s, .Stream)
		testing.expect(t, berr != nil)
	}

	// 10. Field_Node.length == max(i64) must not overflow bitmap byte calculation.
	{
		fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 8, is_signed = true, nullable = true}}
		one_b: [1]u8
		fns := [1]Test_Field_Node{{length = max(i64), null_count = 0}}
		bufs := [2][]u8{one_b[:], one_b[:]}
		s := build_custom_ipc_stream(fields[:], []i64{max(i64)}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		testing.expect(t, arrow.validate(s, .Stream) != nil)
		_, berr := arrow.build(s, .Stream)
		testing.expect(t, berr != nil)
	}

	// 11. Invalid UTF-8 in schema field name: rejected strictly, tolerated with lax_utf8.
	{
		bad_name_bytes := [4]u8{0xFF, 'b', 'a', 'd'}
		bad_fields := [1]arrow.Field{{name = string(bad_name_bytes[:]), kind = .Int, bit_width = 32, is_signed = true}}
		raw4 := [4]u8{7, 0, 0, 0}
		fns := [1]Test_Field_Node{{length = 1, null_count = 0}}
		bufs := [2][]u8{nil, raw4[:]}
		s := build_custom_ipc_stream(bad_fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)

		verr := arrow.validate(s, .Stream)
		testing.expect(t, verr != nil)
		_, berr := arrow.build(s, .Stream)
		testing.expect(t, berr != nil)

		testing.expect_value(t, arrow.validate(s, .Stream, {tolerate = {.Invalid_Utf8}}), nil)
		doc, lerr := arrow.build(s, .Stream, {tolerate = {.Invalid_Utf8}})
		testing.expect_value(t, lerr, nil)
		defer tape.destroy(&doc)
		testing.expect(t, .Tolerated in doc.flags)
	}

	// 12. Nested List<List<Struct>> with sort_keys, long (>256B) escaped key, and explicit Null schema check.
	{
		ipc := arrow_write_json(t, `[{"m":[[{"z":1,"a":2}]]}]`, .File, {sort_keys = true})
		defer delete(ipc)
		out := arrow_readback_json(t, ipc, .File)
		defer delete(transmute([]u8)out)
		testing.expect_value(t, out, `[{"m":[[{"a":2,"z":1}]]}]`)

		// Long escaped key (>256 bytes) exercises heap-allocated key decoding path cleanly.
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `[{"k\"`)
		for _ in 0 ..< 300 { strings.write_byte(&sb, 'q') }
		strings.write_string(&sb, `":42}]`)
		lipc, rdoc := arrow_roundtrip_json(t, strings.to_string(sb), .File, arrow.DEFAULT_ENCODE_OPTIONS, true)
		defer delete(lipc)
		defer tape.destroy(&rdoc)

		// Explicit Null schema refuses non-null value.
		ndoc, _ := json.build(transmute([]u8)string(`[{"n":1}]`))
		defer tape.destroy(&ndoc)
		nf := [1]arrow.Field{{name = "n", kind = .Null, nullable = true}}
		nsch := arrow.Schema{fields = nf[:]}
		_, _, nwerr := arrow.write(&ndoc, .File, {}, {schema = &nsch})
		testing.expect(t, nwerr != nil)
	}

	// 13. arrow.scan emits `.Missing` answers for missing columns and OOB row Index.
	{
		ipc := arrow_write_json(t, `[{"a":1},{"a":2}]`)
		defer delete(ipc)

		p_miss := []tape.Step{tape.All{}, tape.Name("no_such_col")}
		d_miss, dmerr := tape.demand_of({p_miss})
		testing.expect_value(t, dmerr, nil)
		defer tape.destroy_demand(&d_miss)
		sdoc, serr := arrow.scan(ipc, &d_miss, .File)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)
		_, pres0, ok0 := tape.answer({doc = &sdoc}, 0, 0)
		testing.expect(t, ok0 && pres0 == .Missing)
		_, pres1, ok1 := tape.answer({doc = &sdoc}, 0, 1)
		testing.expect(t, ok1 && pres1 == .Missing)

		p_oob := []tape.Step{tape.Index(99), tape.Name("a")}
		d_oob, doerr := tape.demand_of({p_oob})
		testing.expect_value(t, doerr, nil)
		defer tape.destroy_demand(&d_oob)
		odoc, oserr := arrow.scan(ipc, &d_oob, .File)
		testing.expect_value(t, oserr, nil)
		defer tape.destroy(&odoc)
		_, opres, ook := tape.answer({doc = &odoc}, 0, 0)
		testing.expect(t, ook && opres == .Missing)
	}

	// 14. arrow.scan container-ending paths (.Keep, .Keep_Stubs, .Rest) on flat and nested Arrow IPC.
	{
		nipc := arrow_write_json(t, `[{"id":0,"s":{"x":10,"y":20},"arr":[1,2,3]},{"id":1,"s":{"x":30,"y":40},"arr":[4,5]}]`)
		defer delete(nipc)

		// `.[1]` terminates at a row Object (`.Keep` + `.Rest`/`.Stop`).
		p1 := []tape.Step{tape.Index(1)}
		d1, d1err := tape.demand_of({p1})
		testing.expect_value(t, d1err, nil)
		defer tape.destroy_demand(&d1)
		s1, s1err := arrow.scan(nipc, &d1, .File)
		testing.expect_value(t, s1err, nil)
		defer tape.destroy(&s1)
		n1, pr1, ok1 := tape.answer({doc = &s1}, 0, 0)
		testing.expect(t, ok1 && pr1 == .Found)
		j1, _, j1err := json.write(&s1, .Json, {node = n1})
		testing.expect_value(t, j1err, nil)
		defer delete(j1)
		testing.expect_value(t, string(j1), `{"id":1,"s":{"x":30,"y":40},"arr":[4,5]}`)

		// `.[1].s` and `.[1].arr` terminate at nested Object / Array.
		p1s := []tape.Step{tape.Index(1), tape.Name("s")}
		p1a := []tape.Step{tape.Index(1), tape.Name("arr")}
		d1sa, d1saerr := tape.demand_of({p1s, p1a})
		testing.expect_value(t, d1saerr, nil)
		defer tape.destroy_demand(&d1sa)
		s1sa, s1saerr := arrow.scan(nipc, &d1sa, .File)
		testing.expect_value(t, s1saerr, nil)
		defer tape.destroy(&s1sa)
		ns, prs, oks := tape.answer({doc = &s1sa}, 0, 0)
		testing.expect(t, oks && prs == .Found)
		js, _, jserr := json.write(&s1sa, .Json, {node = ns})
		testing.expect_value(t, jserr, nil)
		defer delete(js)
		testing.expect_value(t, string(js), `{"x":30,"y":40}`)
		na, pra, oka := tape.answer({doc = &s1sa}, 1, 0)
		testing.expect(t, oka && pra == .Found)
		ja, _, jaerr := json.write(&s1sa, .Json, {node = na})
		testing.expect_value(t, jaerr, nil)
		defer delete(ja)
		testing.expect_value(t, string(ja), `[4,5]`)

		// `.[*].arr` returns both nested arrays intact.
		pall := []tape.Step{tape.All{}, tape.Name("arr")}
		dall, dallerr := tape.demand_of({pall})
		testing.expect_value(t, dallerr, nil)
		defer tape.destroy_demand(&dall)
		sall, sallerr := arrow.scan(nipc, &dall, .File)
		testing.expect_value(t, sallerr, nil)
		defer tape.destroy(&sall)
		a0, pr0, ok0 := tape.answer({doc = &sall}, 0, 0)
		testing.expect(t, ok0 && pr0 == .Found)
		j0, _, _ := json.write(&sall, .Json, {node = a0}); defer delete(j0)
		testing.expect_value(t, string(j0), `[1,2,3]`)
		a1, pr1b, ok1b := tape.answer({doc = &sall}, 0, 1)
		testing.expect(t, ok1b && pr1b == .Found)
		j1b, _, _ := json.write(&sall, .Json, {node = a1}); defer delete(j1b)
		testing.expect_value(t, string(j1b), `[4,5]`)

		// `.Keys` grain on `.[1]` exercises `.Keep_Stubs`.
		dkeys, dkerr := tape.demand_of({p1}, grains = {.Keys})
		testing.expect_value(t, dkerr, nil)
		defer tape.destroy_demand(&dkeys)
		skeys, skerr := arrow.scan(nipc, &dkeys, .File)
		testing.expect_value(t, skerr, nil)
		defer tape.destroy(&skeys)
		nk, prk, okk := tape.answer({doc = &skeys}, 0, 0)
		testing.expect(t, okk && prk == .Found)
		testing.expect_value(t, skeys.nodes[nk].kind, tape.Kind.Object)
		c, cp, cerr := tape.children({doc = &skeys}, nk, context.allocator)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, cp, tape.Presence.Found)
		defer tape.destroy_children(&c)
		knames: [3]string
		kcnt := 0
		for {
			kn, _, kp := tape.next_child({doc = &skeys}, &c)
			if kp != .Found { break }
			kt, ktok := tape.node_text(&skeys, kn, nil)
			testing.expect(t, ktok)
			if kcnt < len(knames) { knames[kcnt] = kt }
			kcnt += 1
		}
		testing.expect_value(t, kcnt, 3)
		testing.expect_value(t, knames[0], "id")
		testing.expect_value(t, knames[1], "s")
		testing.expect_value(t, knames[2], "arr")
	}

	// 15. UINT64 mixing `0`/`-0` and `max(u64)` in both orders preserves exact u64, and invalid Float_Precision refused.
	{
		Pair :: struct { src, want: string }
		for pair in ([4]Pair{
			{`[{"u":0},{"u":18446744073709551615}]`, `[{"u":0},{"u":18446744073709551615}]`},
			{`[{"u":18446744073709551615},{"u":0}]`, `[{"u":18446744073709551615},{"u":0}]`},
			{`[{"u":-0},{"u":18446744073709551615}]`, `[{"u":0},{"u":18446744073709551615}]`},
			{`[{"u":18446744073709551615},{"u":-0}]`, `[{"u":18446744073709551615},{"u":0}]`},
		}) {
			jdoc, jerr := json.build(transmute([]u8)pair.src)
			testing.expect_value(t, jerr, nil)
			defer tape.destroy(&jdoc)
			ipc, _, werr := arrow.write(&jdoc, .File)
			testing.expect_value(t, werr, nil)
			defer delete(ipc)
			doc, berr := arrow.build(ipc, .File)
			testing.expect_value(t, berr, nil)
			defer tape.destroy(&doc)
			out, _, oerr := json.write(&doc)
			testing.expect_value(t, oerr, nil)
			defer delete(out)
			testing.expect_value(t, string(out), pair.want)
		}
	}

	// 16. prepare_batches error mid-batch after allocating slab/bdata/name_spans must not leak.
	{
		fields := [2]arrow.Field{
			{name = "ok_col", kind = .Int, bit_width = 64, is_signed = true},
			{name = "bad_col", kind = .Int, bit_width = 64, is_signed = true},
		}
		good_z := wrap_ipc_compressed(512, Z_INTS[:]); defer delete(good_z)
		bad_z_raw := [8]u8{0x28, 0xb5, 0x2f, 0xfd, 0xFF, 0xFF, 0xFF, 0xFF}
		bad_z := wrap_ipc_compressed(512, bad_z_raw[:]); defer delete(bad_z)
		fns := [2]Test_Field_Node{{length = 64, null_count = 0}, {length = 64, null_count = 0}}
		bufs := [4][]u8{nil, good_z, nil, bad_z}
		s := build_custom_ipc_stream(fields[:], []i64{64}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .Zstd)
		defer delete(s)
		_, berr := arrow.build(s, .Stream)
		testing.expect(t, berr != nil)
	}
}

@(test)
arrow_wire_and_contract_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Date.unit FlatBuffers default is MILLISECOND (1 = Date64), and explicit unit = 0 decodes as Date32.
	{
		// 1a: Date64 IPC stream where Date FlatBuffers table omits slot 0 (relying on default = 1 = MILLISECOND).
		fields64 := [1]arrow.Field{{name = "d", kind = .Date, date_unit = .Millisecond, nullable = false}}
		ms_val := i64le(86_400_000) // 1970-01-02T00:00:00Z
		ms_bytes := transmute([8]u8)ms_val
		fns := [1]Test_Field_Node{{length = 1, null_count = 0}}
		bufs64 := [2][]u8{nil, ms_bytes[:]}
		s64 := build_custom_ipc_stream(fields64[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs64[:]}, .None)
		defer delete(s64)
		doc64, err64 := arrow.build(s64, .Stream)
		testing.expect_value(t, err64, nil)
		defer tape.destroy(&doc64)
		j64, _, _ := json.write(&doc64); defer delete(j64)
		testing.expect_value(t, string(j64), `[{"d":"1970-01-02"}]`)

		// 1b: Omitted slot 0 with only 4 bytes is rejected (proving omitted slot 0 is 8-byte Date64, not 4-byte Date32).
		day_val := i32le(1)
		day_bytes := transmute([4]u8)day_val
		bufs4 := [2][]u8{nil, day_bytes[:]}
		s64_short := build_custom_ipc_stream(fields64[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs4[:]}, .None)
		defer delete(s64_short)
		testing.expect(t, arrow.validate(s64_short, .Stream) != nil)

		// 1c: Date32 (.Day = 0) explicitly writes slot 0 = 0 and decodes 4-byte days.
		fields32 := [1]arrow.Field{{name = "d", kind = .Date, date_unit = .Day, nullable = false}}
		s32 := build_custom_ipc_stream(fields32[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs4[:]}, .None)
		defer delete(s32)
		doc32, err32 := arrow.build(s32, .Stream)
		testing.expect_value(t, err32, nil)
		defer tape.destroy(&doc32)
		j32, _, _ := json.write(&doc32); defer delete(j32)
		testing.expect_value(t, string(j32), `[{"d":"1970-01-02"}]`)
	}

	// 3. scan_via_read_scan marks column-pruned nested row objects as CONTAINER_PARTIAL with full column count.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"id":1,"s":{"a":1,"b":2},"extra":10},{"id":2,"s":{"a":3,"b":4},"extra":20}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		ipc, _, werr := arrow.write(&jdoc, .File)
		testing.expect_value(t, werr, nil)
		defer delete(ipc)

		p := []tape.Step{tape.Index(1), tape.Name("s")}
		dem, derr := tape.demand_of({p})
		testing.expect_value(t, derr, nil)
		defer tape.destroy_demand(&dem)

		sdoc, serr := arrow.scan(ipc, &dem, .File)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)

		s_node, pr, ok := tape.answer({doc = &sdoc}, 0, 0)
		testing.expect(t, ok && pr == .Found)
		sj, _, sjerr := json.write(&sdoc, .Json, {node = s_node})
		testing.expect_value(t, sjerr, nil)
		defer delete(sj)
		testing.expect_value(t, string(sj), `{"a":3,"b":4}`)

		// Row 1 is column-pruned: CONTAINER_PARTIAL set, raw count == 3, tape.length returns .Not_Loaded,
		// pruned key is .Not_Loaded, and json.write refuses to serialize the partial container.
		row1, rpr := tape.element({doc = &sdoc}, tape.ROOT, 1)
		testing.expect_value(t, rpr, tape.Presence.Found)
		testing.expect(t, (sdoc.nodes[row1].spelling & tape.CONTAINER_PARTIAL) != 0)
		testing.expect_value(t, sdoc.nodes[row1].spelling & tape.MAX_CHILDREN, u16(3))
		_, lpr, lerr := tape.length({doc = &sdoc}, row1, context.allocator)
		testing.expect_value(t, lerr, nil)
		testing.expect_value(t, lpr, tape.Presence.Not_Loaded)
		_, epr := tape.member({doc = &sdoc}, row1, "extra")
		testing.expect_value(t, epr, tape.Presence.Not_Loaded)
		_, _, pwerr := json.write(&sdoc, .Json, {node = row1})
		testing.expect(t, pwerr != nil)
	}

	// 4. Overflow guards for rb.length > max(i32) and Fixed_Size_List row * list_size.
	{
		huge_n := i64(1) << 33
		fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 64, is_signed = true, nullable = false}}
		fns := [1]Test_Field_Node{{length = huge_n, null_count = 0}}
		dummy := [8]u8{}
		bufs := [2][]u8{nil, dummy[:]}
		s := build_custom_ipc_stream(fields[:], []i64{huge_n}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		testing.expect(t, arrow.validate(s, .Stream) != nil)
		_, berr := arrow.build(s, .Stream)
		testing.expect(t, berr != nil)

		// Fixed_Size_List with huge listSize * rows.
		fsl_ch := [1]arrow.Field{{name = "item", kind = .Int, bit_width = 32, is_signed = true}}
		fsl_fields := [1]arrow.Field{{name = "a", kind = .Fixed_Size_List, bit_width = 1_000_000, children = fsl_ch[:]}}
		fsl_fns := [2]Test_Field_Node{{length = 5000, null_count = 0}, {length = 1, null_count = 0}}
		fsl_bufs := [3][]u8{nil, nil, make([]u8, 4)}
		defer delete(fsl_bufs[2])
		sfsl := build_custom_ipc_stream(fsl_fields[:], []i64{5000}, [][]Test_Field_Node{fsl_fns[:]}, [][][]u8{fsl_bufs[:]}, .None)
		defer delete(sfsl)
		testing.expect(t, arrow.validate(sfsl, .Stream) != nil)
		_, bfsl := arrow.build(sfsl, .Stream)
		testing.expect(t, bfsl != nil)
	}

	// 5. scan_via_read_scan handles > 65,536 nodes cleanly without artificial len(src)*8 cap, while honoring budget.nodes.
	{
		nrows := i64(70_000)
		fields := [1]arrow.Field{{name = "n", kind = .Null, nullable = true}}
		fns := [1]Test_Field_Node{{length = nrows, null_count = nrows}}
		s := build_custom_ipc_stream(fields[:], []i64{nrows}, [][]Test_Field_Node{fns[:]}, [][][]u8{nil}, .None)
		defer delete(s)

		// Single-step `[*]` routes through scan_via_read_scan (exceeding 65,536 nodes and len(s)*8).
		pall := []tape.Step{tape.All{}}
		dem, derr := tape.demand_of({pall})
		testing.expect_value(t, derr, nil)
		defer tape.destroy_demand(&dem)

		sdoc, serr := arrow.scan(s, &dem, .Stream)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)
		_, pr_last, ok_last := tape.answer({doc = &sdoc}, 0, int(nrows - 1))
		testing.expect(t, ok_last && pr_last == .Found)

		// Explicit budget.nodes is still enforced.
		_, berr := arrow.scan(s, &dem, .Stream, {}, {budget = {nodes = 500}})
		ex, is_ex := berr.(tape.Exceeded)
		testing.expect(t, is_ex && ex.kind == .Nodes)
	}

	// 6. Corrupt FlatBuffers pointers (RecordBatch.compression, Footer.dictionaries, Footer.recordBatches) are rejected.
	{
		patch_fb_slot_oob :: proc(b: ^Test_Fbb, tbl_off: u32, slot: int) {
			tbl := len(b.buf) - int(tbl_off)
			vt := tbl - int(intrinsics.unaligned_load((^i32le)(&b.buf[tbl])))
			foff := int(intrinsics.unaligned_load((^u16le)(&b.buf[vt + 4 + slot * 2])))
			intrinsics.unaligned_store((^u32le)(&b.buf[tbl + foff]), u32le(0x7FFF_0000))
		}
		// 6a: RecordBatch with corrupt OOB compression table offset (slot 3).
		{
			out: [dynamic]u8; defer delete(out)
			fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 64, is_signed = true}}
			b: Test_Fbb; tfbb_init(&b); defer tfbb_destroy(&b)
			fo := [1]u32{encode_test_field(&b, &fields[0])}
			fv := tfbb_off_vec(&b, fo[:])
			tfbb_start(&b, 4); tfbb_slot_off(&b, 1, fv); sch := tfbb_end(&b)
			tfbb_start(&b, 5); tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0)); tfbb_slot(&b, 1, TEST_HDR_SCHEMA, u8(0)); tfbb_slot_off(&b, 2, sch)
			append_encapsulated_msg(&out, tfbb_finish(&b, tfbb_end(&b)), nil)

			// Craft RecordBatch with compression slot pointing to a valid dummy table first, then corrupt its uoffset OOB.
			tfbb_destroy(&b); tfbb_init(&b)
			tfbb_prep(&b, 8, 32); tfbb_put(&b, i64(8)); tfbb_put(&b, i64(0)); tfbb_put(&b, i64(0)); tfbb_put(&b, i64(0)); tfbb_put(&b, u32(2)); boff := tfbb_offset(&b)
			tfbb_prep(&b, 8, 16); tfbb_put(&b, i64(0)); tfbb_put(&b, i64(1)); tfbb_put(&b, u32(1)); noff := tfbb_offset(&b)
			tfbb_start(&b, 2); tfbb_slot(&b, 0, i8(1), i8(0)); comp_off := tfbb_end(&b)
			tfbb_start(&b, 4); tfbb_slot(&b, 0, i64(1), i64(0)); tfbb_slot_off(&b, 1, noff); tfbb_slot_off(&b, 2, boff); tfbb_slot_off(&b, 3, comp_off)
			rboff := tfbb_end(&b)
			patch_fb_slot_oob(&b, rboff, 3)
			tfbb_start(&b, 5); tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0)); tfbb_slot(&b, 1, TEST_HDR_RECORD_BATCH, u8(0)); tfbb_slot_off(&b, 2, rboff); tfbb_slot(&b, 3, i64(8), i64(0))
			raw_body := [8]u8{1, 0, 0, 0, 0, 0, 0, 0}
			append_encapsulated_msg(&out, tfbb_finish(&b, tfbb_end(&b)), raw_body[:])
			eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
			append(&out, ..eos[:])
			testing.expect(t, arrow.validate(out[:], .Stream) != nil)
			_, berr := arrow.build(out[:], .Stream)
			testing.expect(t, berr != nil)
		}

		// 6b & 6c: Arrow File with corrupt OOB Footer.dictionaries (slot 2) or Footer.recordBatches (slot 3).
		for corrupt_slot in ([2]int{2, 3}) {
			fbuf: [dynamic]u8; defer delete(fbuf)
			append(&fbuf, 'A', 'R', 'R', 'O', 'W', '1', 0, 0)
			b: Test_Fbb; tfbb_init(&b); defer tfbb_destroy(&b)
			fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 64, is_signed = true}}
			fo := [1]u32{encode_test_field(&b, &fields[0])}
			fv := tfbb_off_vec(&b, fo[:])
			tfbb_start(&b, 4); tfbb_slot_off(&b, 1, fv); sch := tfbb_end(&b)
			tfbb_prep(&b, 4, 0); tfbb_put(&b, u32(0)); empty_vec := tfbb_offset(&b)
			tfbb_start(&b, 4); tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0)); tfbb_slot_off(&b, 1, sch); tfbb_slot_off(&b, 2, empty_vec); tfbb_slot_off(&b, 3, empty_vec)
			ft_off := tfbb_end(&b)
			patch_fb_slot_oob(&b, ft_off, corrupt_slot)
			ft_bytes := tfbb_finish(&b, ft_off)
			append(&fbuf, ..ft_bytes)
			flen := transmute([4]u8)i32le(len(ft_bytes))
			append(&fbuf, ..flen[:]); append(&fbuf, 'A', 'R', 'R', 'O', 'W', '1')
			testing.expect(t, arrow.validate(fbuf[:], .File) != nil)
			_, berr := arrow.build(fbuf[:], .File)
			testing.expect(t, berr != nil)
		}
	}

	// 7. validate vs build/scan/records parity on short validity bitmap, null_count>0 with empty bitmap, and null-row offsets.
	{
		// 7a: 16 rows with 1-byte validity bitmap (needs 2 bytes).
		fields := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 64, is_signed = true, nullable = true}}
		vals := make([]u8, 16 * 8); defer delete(vals)
		short_bm := [1]u8{0xFF}
		fns := [1]Test_Field_Node{{length = 16, null_count = 0}}
		bufs := [2][]u8{short_bm[:], vals}
		s := build_custom_ipc_stream(fields[:], []i64{16}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		testing.expect(t, arrow.validate(s, .Stream) != nil)
		_, berr := arrow.build(s, .Stream)
		testing.expect(t, berr != nil)
		d0, _ := tape.demand_of({[]tape.Step{tape.Index(0), tape.Name("x")}})
		defer tape.destroy_demand(&d0)
		_, serr := arrow.scan(s, &d0, .Stream)
		testing.expect(t, serr != nil)

		// 7b: null_count > 0 with empty validity buffer.
		fns_nc := [1]Test_Field_Node{{length = 4, null_count = 1}}
		bufs_nc := [2][]u8{nil, vals[:32]}
		s_nc := build_custom_ipc_stream(fields[:], []i64{4}, [][]Test_Field_Node{fns_nc[:]}, [][][]u8{bufs_nc[:]}, .None)
		defer delete(s_nc)
		testing.expect(t, arrow.validate(s_nc, .Stream) != nil)
		_, bnc := arrow.build(s_nc, .Stream)
		testing.expect(t, bnc != nil)

		// 7c: Non-monotonic offset on a NULL row (row 0 is null, offsets = [5, 2, 2]).
		uf := [1]arrow.Field{{name = "s", kind = .Utf8, nullable = true}}
		bm := [1]u8{0b0000_0010} // row 0 null, row 1 valid
		bad_offs := [3]i32le{5, 2, 2}
		bad_offs_b := transmute([12]u8)bad_offs
		data := [5]u8{'a', 'b', 'c', 'd', 'e'}
		ufns := [1]Test_Field_Node{{length = 2, null_count = 1}}
		ubufs := [3][]u8{bm[:], bad_offs_b[:], data[:]}
		s_off := build_custom_ipc_stream(uf[:], []i64{2}, [][]Test_Field_Node{ufns[:]}, [][][]u8{ubufs[:]}, .None)
		defer delete(s_off)
		testing.expect(t, arrow.validate(s_off, .Stream) != nil)
		_, boff := arrow.build(s_off, .Stream)
		testing.expect(t, boff != nil)
	}

	// 8. Duplicate-key policy on nested build, records_scan, nested Struct, and Map<Utf8, V>.
	{
		// 8a: Nested schema with duplicate top-level key ("x", "s", "x").
		s_ch := [1]arrow.Field{{name = "a", kind = .Int, bit_width = 64, is_signed = true}}
		dup_fields := [3]arrow.Field{
			{name = "x", kind = .Int, bit_width = 64, is_signed = true},
			{name = "s", kind = .Struct, children = s_ch[:]},
			{name = "x", kind = .Int, bit_width = 64, is_signed = true},
		}
		v1 := transmute([8]u8)i64le(11)
		va := transmute([8]u8)i64le(99)
		v2 := transmute([8]u8)i64le(22)
		fns := [4]Test_Field_Node{{length = 1}, {length = 1}, {length = 1}, {length = 1}}
		bufs := [7][]u8{nil, v1[:], nil, nil, va[:], nil, v2[:]}
		s := build_custom_ipc_stream(dup_fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)

		testing.expect(t, arrow.validate(s, .Stream, {dups = .Refuse}) != nil)
		_, b_ref := arrow.build(s, .Stream, {dups = .Refuse})
		testing.expect(t, b_ref != nil)

		// .First returns 11 in nested build and records_scan; .Last returns 22.
		dfirst, b_f := arrow.build(s, .Stream, {dups = .First})
		testing.expect_value(t, b_f, nil)
		defer tape.destroy(&dfirst)
		r0f, _ := tape.element({doc = &dfirst}, tape.ROOT, 0)
		xf, xfpr := tape.member({doc = &dfirst}, r0f, "x")
		testing.expect_value(t, xfpr, tape.Presence.Found)
		nf, _ := tape.node_number(&dfirst, xf)
		testing.expect_value(t, i64(nf.bits), i64(11))

		dlast, b_l := arrow.build(s, .Stream, {dups = .Last})
		testing.expect_value(t, b_l, nil)
		defer tape.destroy(&dlast)
		r0l, _ := tape.element({doc = &dlast}, tape.ROOT, 0)
		xl, xlpr := tape.member({doc = &dlast}, r0l, "x")
		testing.expect_value(t, xlpr, tape.Presence.Found)
		nl, _ := tape.node_number(&dlast, xl)
		testing.expect_value(t, i64(nl.bits), i64(22))

		rec_f := arrow.records_open(s, .Elements, .Stream, {dups = .First})
		defer tape.destroy_records(&rec_f)
		r_out: [1]tape.Record
		r_docs: [1]tape.Document
		rn := arrow.records_scan(&rec_f, nil, r_out[:], r_docs[:])
		testing.expect_value(t, rec_f.err, nil)
		testing.expect_value(t, rn, 1)
		rx, rxpr := tape.member({doc = &r_docs[0]}, tape.ROOT, "x")
		testing.expect_value(t, rxpr, tape.Presence.Found)
		rnv, _ := tape.node_number(&r_docs[0], rx)
		testing.expect_value(t, i64(rnv.bits), i64(11))

		// 8b: Nested Struct with duplicate child keys refused under .Refuse.
		dup_ch := [2]arrow.Field{
			{name = "k", kind = .Int, bit_width = 64, is_signed = true},
			{name = "k", kind = .Int, bit_width = 64, is_signed = true},
		}
		st_fields := [1]arrow.Field{{name = "st", kind = .Struct, children = dup_ch[:]}}
		st_fns := [3]Test_Field_Node{{length = 1}, {length = 1}, {length = 1}}
		st_bufs := [5][]u8{nil, nil, v1[:], nil, v2[:]}
		sst := build_custom_ipc_stream(st_fields[:], []i64{1}, [][]Test_Field_Node{st_fns[:]}, [][][]u8{st_bufs[:]}, .None)
		defer delete(sst)
		testing.expect(t, arrow.validate(sst, .Stream, {dups = .Refuse}) != nil)
		_, bst := arrow.build(sst, .Stream, {dups = .Refuse})
		testing.expect(t, bst != nil)

		// 8c: Map<Utf8, Int64> with duplicate key "dup" obeys .Refuse and .First.
		kv_ch := [2]arrow.Field{
			{name = "key", kind = .Utf8, nullable = false},
			{name = "value", kind = .Int, bit_width = 64, is_signed = true},
		}
		entries_ch := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = kv_ch[:]}}
		map_fields := [1]arrow.Field{{name = "m", kind = .Map, children = entries_ch[:]}}
		m_offs := transmute([8]u8)[2]i32le{0, 2}
		k_offs := transmute([12]u8)[3]i32le{0, 3, 6}
		k_data := transmute([]u8)string("dupdup")
		v_pair := transmute([16]u8)[2]i64le{101, 202}
		m_fns := [4]Test_Field_Node{{length = 1}, {length = 2}, {length = 2}, {length = 2}}
		m_bufs := [8][]u8{nil, m_offs[:], nil, nil, k_offs[:], k_data, nil, v_pair[:]}
		smap := build_custom_ipc_stream(map_fields[:], []i64{1}, [][]Test_Field_Node{m_fns[:]}, [][][]u8{m_bufs[:]}, .None)
		defer delete(smap)
		testing.expect(t, arrow.validate(smap, .Stream, {dups = .Refuse}) != nil)
		_, bmref := arrow.build(smap, .Stream, {dups = .Refuse})
		testing.expect(t, bmref != nil)

		dmf, bmf := arrow.build(smap, .Stream, {dups = .First})
		testing.expect_value(t, bmf, nil)
		defer tape.destroy(&dmf)
		mr0, _ := tape.element({doc = &dmf}, tape.ROOT, 0)
		mm, _ := tape.member({doc = &dmf}, mr0, "m")
		mdup, mpr := tape.member({doc = &dmf}, mm, "dup")
		testing.expect_value(t, mpr, tape.Presence.Found)
		mnv, _ := tape.node_number(&dmf, mdup)
		testing.expect_value(t, i64(mnv.bits), i64(101))
	}

	// 9. Arrow SPELLING_LAX key lookup & key_hash on >= 8 column Tabular_Ext with invalid UTF-8 column name.
	{
		bad_name_bytes := [3]u8{'k', 0xFF, '7'}
		bad_name := string(bad_name_bytes[:])
		fields: [10]arrow.Field
		fns: [10]Test_Field_Node
		bufs: [20][]u8
		vals: [10][8]u8
		col_names := [10]string{"c0", "c1", "c2", "c3", "c4", "c5", "c6", bad_name, "c8", "c9"}
		for i in 0 ..< 10 {
			fields[i] = {name = col_names[i], kind = .Int, bit_width = 64, is_signed = true}
			fns[i] = {length = 1, null_count = 0}
			vals[i] = transmute([8]u8)i64le(i64(100 + i))
			bufs[2 * i] = nil
			bufs[2 * i + 1] = vals[i][:]
		}
		s := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)

		testing.expect(t, arrow.validate(s, .Stream) != nil)
		_, bstrict := arrow.build(s, .Stream)
		testing.expect(t, bstrict != nil)

		doc, blax := arrow.build(s, .Stream, {tolerate = {.Invalid_Utf8}})
		testing.expect_value(t, blax, nil)
		defer tape.destroy(&doc)
		testing.expect(t, .Tolerated in doc.flags)

		decoded_name := "k\uFFFD7"
		r0, _ := tape.element({doc = &doc}, tape.ROOT, 0)
		v7, pr7 := tape.member({doc = &doc}, r0, decoded_name)
		testing.expect_value(t, pr7, tape.Presence.Found)
		n7, _ := tape.node_number(&doc, v7)
		testing.expect_value(t, i64(n7.bits), i64(107))

		// Verify key_hash matches tape.text_hash on the decoded U+FFFD key.
		tab := doc.ext.format.(tape.Tabular_Ext)
		testing.expect_value(t, doc.format.key_hash(doc.src, tab.keys[7]), tape.text_hash(transmute([]u8)decoded_name))
	}

	// 10. Crafted Map<Utf8, Int32> with overflowing key.length (0x3FFF_FFFF_FFFF_FFFF / max(i64)) and empty offsets under .Refuse.
	{
		kv_ch := [2]arrow.Field{
			{name = "key", kind = .Utf8, nullable = false},
			{name = "value", kind = .Int, bit_width = 32, is_signed = true},
		}
		entries_ch := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = kv_ch[:]}}
		map_fields := [1]arrow.Field{{name = "m", kind = .Map, children = entries_ch[:]}}
		m_offs := transmute([8]u8)[2]i32le{0, 1}
		v_val := transmute([4]u8)i32le(7)
		for bad_klen in ([2]i64{0x3FFF_FFFF_FFFF_FFFF, max(i64)}) {
			m_fns := [4]Test_Field_Node{{length = 1}, {length = 1}, {length = bad_klen}, {length = 1}}
			m_bufs := [8][]u8{nil, m_offs[:], nil, nil, nil, nil, nil, v_val[:]}
			s := build_custom_ipc_stream(map_fields[:], []i64{1}, [][]Test_Field_Node{m_fns[:]}, [][][]u8{m_bufs[:]}, .None)
			defer delete(s)
			testing.expect(t, arrow.validate(s, .Stream, {dups = .Refuse}) != nil)
			_, berr := arrow.build(s, .Stream, {dups = .Refuse})
			testing.expect(t, berr != nil)
		}
	}

	// 11. Non-string-keyed Map entry duplicate field names, records_validate dups parity, Map null-key + step budget parity, and UTF-8 check order.
	{
		// 11a: Non-string-keyed Map<Int32, Int64> with duplicate entry field names ["k", "k"] refused under .Refuse.
		kv_dup := [2]arrow.Field{
			{name = "k", kind = .Int, bit_width = 32, is_signed = true, nullable = false},
			{name = "k", kind = .Int, bit_width = 64, is_signed = true},
		}
		ent_dup := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = kv_dup[:]}}
		mf_dup := [1]arrow.Field{{name = "m", kind = .Map, children = ent_dup[:]}}
		m_offs := transmute([8]u8)[2]i32le{0, 1}
		k_val := transmute([4]u8)i32le(1)
		v_val := transmute([8]u8)i64le(42)
		m_fns := [4]Test_Field_Node{{length = 1}, {length = 1}, {length = 1}, {length = 1}}
		m_bufs := [7][]u8{nil, m_offs[:], nil, nil, k_val[:], nil, v_val[:]}
		s_ns := build_custom_ipc_stream(mf_dup[:], []i64{1}, [][]Test_Field_Node{m_fns[:]}, [][][]u8{m_bufs[:]}, .None)
		defer delete(s_ns)
		testing.expect(t, arrow.validate(s_ns, .Stream, {dups = .Refuse}) != nil)
		_, b_ns := arrow.build(s_ns, .Stream, {dups = .Refuse})
		testing.expect(t, b_ns != nil)

		// 11b: String-keyed Map with null key + empty string "" key -> both validate, records_validate, and build refuse under .Refuse.
		kv_str := [2]arrow.Field{
			{name = "key", kind = .Utf8, nullable = true},
			{name = "value", kind = .Int, bit_width = 64, is_signed = true},
		}
		ent_str := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = kv_str[:]}}
		mf_str := [1]arrow.Field{{name = "m", kind = .Map, children = ent_str[:]}}
		m_offs2 := transmute([8]u8)[2]i32le{0, 2}
		k_bm := [1]u8{0b0000_0010} // entry 0 key is null (-> ""), entry 1 key is ""
		k_offs2 := transmute([12]u8)[3]i32le{0, 0, 0}
		v_pair := transmute([16]u8)[2]i64le{10, 20}
		m_fns2 := [4]Test_Field_Node{{length = 1}, {length = 2}, {length = 2, null_count = 1}, {length = 2}}
		m_bufs2 := [8][]u8{nil, m_offs2[:], nil, k_bm[:], k_offs2[:], nil, nil, v_pair[:]}
		s_nk := build_custom_ipc_stream(mf_str[:], []i64{1}, [][]Test_Field_Node{m_fns2[:]}, [][][]u8{m_bufs2[:]}, .None)
		defer delete(s_nk)
		testing.expect(t, arrow.validate(s_nk, .Stream, {dups = .Refuse}) != nil)
		_, b_nk := arrow.build(s_nk, .Stream, {dups = .Refuse})
		testing.expect(t, b_nk != nil)
		// `.Last` keeps the trailing `""` entry (20).
		if ldoc, lerr := arrow.build(s_nk, .Stream, {dups = .Last}); lerr == nil {
			defer tape.destroy(&ldoc)
			lr := tape.Reader{doc = &ldoc}
			row0, _ := tape.element(lr, tape.ROOT, 0)
			mn, _ := tape.member(lr, row0, "m")
			vn, vp := tape.member(lr, mn, "")
			num, ok := tape.node_number(&ldoc, vn)
			testing.expect(t, vp == .Found && ok && i64(num.bits) == 20)
		} else {
			testing.expect_value(t, lerr, nil)
		}
		rec_v := arrow.records_open(s_nk, .Elements, .Stream, {dups = .Refuse})
		defer tape.destroy_records(&rec_v)
		rout: [1]tape.Record
		rvn := arrow.records_validate(&rec_v, rout[:])
		testing.expect_value(t, rvn, 1)
		testing.expect(t, rec_v.err != nil)

		// 11c: Step budget enforced in validate_map_no_dup_keys on a 20-entry Map row.
		k_offs20: [21]i32le
		k_data20: [20]u8
		v_data20: [20]i64le
		for i in 0 ..< 20 {
			k_offs20[i] = i32le(i)
			k_data20[i] = u8('a' + i)
			v_data20[i] = i64le(i)
		}
		k_offs20[20] = 20
		m_offs20 := transmute([8]u8)[2]i32le{0, 20}
		k_offs20_b := transmute([84]u8)k_offs20
		v_data20_b := transmute([160]u8)v_data20
		m_fns20 := [4]Test_Field_Node{{length = 1}, {length = 20}, {length = 20}, {length = 20}}
		m_bufs20 := [8][]u8{nil, m_offs20[:], nil, nil, k_offs20_b[:], k_data20[:], nil, v_data20_b[:]}
		s_20 := build_custom_ipc_stream(mf_str[:], []i64{1}, [][]Test_Field_Node{m_fns20[:]}, [][][]u8{m_bufs20[:]}, .None)
		defer delete(s_20)
		testing.expect_value(t, arrow.validate(s_20, .Stream, {dups = .Refuse}), nil)
		step_err := arrow.validate(s_20, .Stream, {dups = .Refuse, budget = {steps = 5}})
		sex, is_sex := step_err.(tape.Exceeded)
		testing.expect(t, is_sex && sex.kind == .Steps)

		// 11d: UTF-8 schema check runs before duplicate check (returns Bad_Char/Invalid_Utf8, not Duplicate_Key).
		bad_nm_b := [2]u8{'x', 0xFF}
		bad_nm := string(bad_nm_b[:])
		uf_fields := [2]arrow.Field{
			{name = bad_nm, kind = .Int, bit_width = 64, is_signed = true},
			{name = bad_nm, kind = .Int, bit_width = 64, is_signed = true},
		}
		uf_fns := [2]Test_Field_Node{{length = 1}, {length = 1}}
		uf_bufs := [4][]u8{nil, v_val[:], nil, v_val[:]}
		s_uf := build_custom_ipc_stream(uf_fields[:], []i64{1}, [][]Test_Field_Node{uf_fns[:]}, [][][]u8{uf_bufs[:]}, .None)
		defer delete(s_uf)
		v_err := arrow.validate(s_uf, .Stream, {dups = .Refuse})
		fl, is_fl := v_err.(tape.Fault)
		testing.expect(t, is_fl && fl.kind == .Bad_Char)
	}
}

@(test)
arrow_validate_build_parity_and_fault_offsets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	expect_exact_parity :: proc(t: ^testing.T, src: []u8, spec: arrow.Spec, opts := arrow.Options{}, label := "") {
		verr := arrow.validate(src, spec, opts)
		doc, berr := arrow.build(src, spec, opts)
		if berr == nil {
			defer tape.destroy(&doc)
		}
		if verr == nil {
			testing.expectf(t, berr == nil, "%s: validate ok but build failed: %v", label, berr)
			return
		}
		testing.expectf(t, berr != nil, "%s: validate failed (%v) but build succeeded", label, verr)
		vf, vok := verr.(tape.Fault)
		bf, bok := berr.(tape.Fault)
		if vok && bok {
			testing.expectf(t, vf.at == bf.at && vf.kind == bf.kind && vf.detail == bf.detail && vf.rules == bf.rules,
				"%s: fault mismatch validate=(at=%d kind=%v detail=%d) build=(at=%d kind=%v detail=%d)",
				label, vf.at, vf.kind, vf.detail, bf.at, bf.kind, bf.detail)
		} else {
			testing.expectf(t, verr == berr, "%s: error mismatch validate=%v build=%v", label, verr, berr)
		}
	}

	// 1. Struct with NULL row whose child Utf8 cell holds invalid UTF-8: both refuse at exact same byte offset.
	{
		st_children := [1]arrow.Field{{name = "k", kind = .Utf8, nullable = true}}
		fields := [1]arrow.Field{{name = "meta", kind = .Struct, nullable = true, children = st_children[:]}}
		st_val := [1]u8{0x00} // row 0 is NULL struct
		k_offs := transmute([8]u8)[2]i32le{0, 2}
		k_data := [2]u8{'a', 0xFF} // invalid UTF-8 inside NULL struct child
		fns := [2]Test_Field_Node{{length = 1, null_count = 1}, {length = 1, null_count = 0}}
		bufs := [4][]u8{st_val[:], nil, k_offs[:], k_data[:]}
		s := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		verr := arrow.validate(s, .Stream)
		testing.expect(t, verr != nil)
		expect_exact_parity(t, s, .Stream, {}, "null-struct-bad-utf8")
	}

	// 2. List<Utf8> with unreferenced child element holding invalid UTF-8, and List with non-monotonic offsets.
	{
		elem := [1]arrow.Field{{name = "item", kind = .Utf8, nullable = true}}
		fields := [1]arrow.Field{{name = "tags", kind = .List, nullable = true, children = elem[:]}}

		// 2a: Unreferenced child element at index 0 (`offsets = [0, 0]`, child length = 1 with invalid UTF-8).
		l_offs := transmute([8]u8)[2]i32le{0, 0}
		c_offs := transmute([8]u8)[2]i32le{0, 2}
		c_data := [2]u8{'x', 0x80}
		fns := [2]Test_Field_Node{{length = 1}, {length = 1}}
		bufs := [5][]u8{nil, l_offs[:], nil, c_offs[:], c_data[:]}
		s_unref := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s_unref)
		testing.expect(t, arrow.validate(s_unref, .Stream) != nil)
		expect_exact_parity(t, s_unref, .Stream, {}, "list-unref-bad-utf8")

		// 2b: Non-monotonic List offsets buffer reports exact buffer offset in both validate and build.
		bad_loffs := transmute([12]u8)[3]i32le{0, 2, 1}
		c_offs2 := transmute([12]u8)[3]i32le{0, 1, 2}
		c_data2 := [2]u8{'a', 'b'}
		fns2 := [2]Test_Field_Node{{length = 2}, {length = 2}}
		bufs2 := [5][]u8{nil, bad_loffs[:], nil, c_offs2[:], c_data2[:]}
		s_off := build_custom_ipc_stream(fields[:], []i64{2}, [][]Test_Field_Node{fns2[:]}, [][][]u8{bufs2[:]}, .None)
		defer delete(s_off)
		verr := arrow.validate(s_off, .Stream)
		vf, vok := verr.(tape.Fault)
		testing.expect(t, vok && vf.at > 0)
		expect_exact_parity(t, s_off, .Stream, {}, "list-bad-offsets")
	}

	// 3. Map<Utf8, Int64> duplicate keys under `dups = .Refuse`: exact fault kind and byte offset match.
	{
		kv := [2]arrow.Field{
			{name = "key", kind = .Utf8, nullable = false},
			{name = "value", kind = .Int, bit_width = 64, is_signed = true, nullable = true},
		}
		entries := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = kv[:]}}
		fields := [1]arrow.Field{{name = "m", kind = .Map, nullable = true, children = entries[:]}}
		m_offs := transmute([8]u8)[2]i32le{0, 2}
		k_offs := transmute([12]u8)[3]i32le{0, 1, 2}
		k_data := [2]u8{'a', 'a'}
		v_data := transmute([16]u8)[2]i64le{1, 2}
		fns := [4]Test_Field_Node{{length = 1}, {length = 2}, {length = 2}, {length = 2}}
		bufs := [8][]u8{nil, m_offs[:], nil, nil, k_offs[:], k_data[:], nil, v_data[:]}
		s := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		verr := arrow.validate(s, .Stream, {dups = .Refuse})
		vf, vok := verr.(tape.Fault)
		testing.expect(t, vok && vf.kind == .Duplicate_Key)
		expect_exact_parity(t, s, .Stream, {dups = .Refuse}, "map-dup-keys")
	}

	// 4. Time32 column with invalid time-of-day (-1): validate and build BOTH refuse at the true `src` buffer offset (not slab offset).
	{
		fields := [1]arrow.Field{{name = "t", kind = .Time, bit_width = 32, time_unit = .Second, nullable = false}}
		bad_time := transmute([4]u8)i32le(-1)
		fns := [1]Test_Field_Node{{length = 1}}
		bufs := [2][]u8{nil, bad_time[:]}
		s := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(s)
		verr := arrow.validate(s, .Stream)
		vf, vok := verr.(tape.Fault)
		testing.expect(t, vok && vf.at > 0 && vf.at < u64(len(s)))
		expect_exact_parity(t, s, .Stream, {}, "invalid-time-value")
	}

	// 5. ZSTD-compressed batch with truncated/invalid buffer reports matching true `src` offset.
	{
		fields := [2]arrow.Field{
			{name = "id", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
			{name = "name", kind = .Utf8, nullable = false},
		}
		// Valid Z_INTS + valid Z_OFFS + corrupted Z_STRS (flip payload byte so zstd fails or decompressed data fails).
		bad_zstrs := Z_STRS
		bad_zstrs[10] ~= 0xFF
		z_ints := wrap_ipc_compressed(512, Z_INTS[:])
		defer delete(z_ints)
		z_offs := wrap_ipc_compressed(260, Z_OFFS[:])
		defer delete(z_offs)
		z_strs := wrap_ipc_compressed(384, bad_zstrs[:])
		defer delete(z_strs)
		fns := [2]Test_Field_Node{{length = 64}, {length = 64}}
		bufs := [5][]u8{nil, z_ints, nil, z_offs, z_strs}
		s := build_custom_ipc_stream(fields[:], []i64{64}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .Zstd)
		defer delete(s)
		verr := arrow.validate(s, .Stream)
		testing.expect(t, verr != nil)
		expect_exact_parity(t, s, .Stream, {}, "zstd-corrupt-buf")
	}

	// 6. Parallel flat `build` (`host.Pool` runner) matches `validate` on multi-batch corruption.
	{
		pool: host.Pool
		testing.expect(t, host.pool_init(&pool, 2) == nil)
		defer host.pool_destroy(&pool)

		fields := [1]arrow.Field{{name = "s", kind = .Utf8, nullable = false}}
		ok_offs := transmute([8]u8)[2]i32le{0, 2}
		ok_data := [2]u8{'o', 'k'}
		bad_data := [2]u8{'x', 0xFF}
		fn1 := [1]Test_Field_Node{{length = 1}}
		b1 := [3][]u8{nil, ok_offs[:], ok_data[:]}
		b2 := [3][]u8{nil, ok_offs[:], bad_data[:]}
		s := build_custom_ipc_stream(fields[:], []i64{1, 1}, [][]Test_Field_Node{fn1[:], fn1[:]}, [][][]u8{b1[:], b2[:]}, .None)
		defer delete(s)
		verr := arrow.validate(s, .Stream)
		testing.expect(t, verr != nil)
		expect_exact_parity(t, s, .Stream, {}, "multi-batch-serial")
		expect_exact_parity(t, s, .Stream, {runner = &pool.runner}, "multi-batch-parallel")
	}

	// 7. Deterministic mutation sweep over rich nested Arrow IPC File and Stream: 100% verdict + fault-offset parity.
	{
		src_json := transmute([]u8)string(`[
			{"id":1,"name":"alice","tags":["a","bb"],"meta":{"k":"v1","n":10},"nested":[{"a":"x","b":[1,2]}]},
			{"id":2,"name":null,"tags":null,"meta":null,"nested":[]},
			{"id":3,"name":"carol","tags":["c"],"meta":{"k":"v3","n":30},"nested":[{"a":"y","b":[3,4,5]}]},
			{"id":4,"name":"dave","tags":[],"meta":{"k":"v4","n":40},"nested":[{"a":"z","b":[]}]}
		]`)
		jdoc, jerr := json.build(src_json)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		for spec in ([2]arrow.Spec{.File, .Stream}) {
			base, _, werr := arrow.write(&jdoc, spec)
			testing.expect_value(t, werr, nil)
			defer delete(base)
			testing.expect_value(t, arrow.validate(base, spec), nil)

			mut := make([]u8, len(base))
			defer delete(mut)
			rng := u64(0x9E3779B97F4A7C15)
			next_rng :: proc(s: ^u64) -> u64 {
				x := s^
				x ~= x >> 12
				x ~= x << 25
				x ~= x >> 27
				s^ = x
				return x * 2685821657736338717
			}
			for _ in 0 ..< 64 {
				copy(mut, base)
				n := len(base)
				slice_mut := mut
				mode := next_rng(&rng) % 5
				switch mode {
				case 0, 1: // bit flip
					idx := int(next_rng(&rng) % u64(n))
					bit := u8(1) << (next_rng(&rng) & 7)
					mut[idx] ~= bit
				case 2: // truncate
					cut := 8 + int(next_rng(&rng) % u64(n - 8))
					slice_mut = mut[:cut]
				case 3: // zero 4 bytes
					idx := int(next_rng(&rng) % u64(n - 4))
					for k in 0 ..< 4 { mut[idx + k] = 0 }
				case 4: // 0x7FFFFFFF overwrite
					idx := int(next_rng(&rng) % u64(n - 4))
					mut[idx], mut[idx + 1], mut[idx + 2], mut[idx + 3] = 0xFF, 0xFF, 0xFF, 0x7F
				}
				expect_exact_parity(t, slice_mut, spec, {}, "nested-mutation")
			}
		}
	}

	// G005-F01: Fixed_Size_List<Null> expansion bomb & Struct<Null> child length mismatch.
	{
		nul := arrow.Field{name = "item", kind = .Null, nullable = true}
		fsl := []arrow.Field{{name = "a", kind = .Fixed_Size_List, bit_width = 0x7FFF_FFFF, nullable = true, children = {nul}}}
		val := [1]u8{1}
		ipc := build_custom_ipc_stream(fsl, {1}, {{{1, 0}, {0x7FFF_FFFF, 0x7FFF_FFFF}}}, {{val[:]}}, .None)
		defer delete(ipc)
		ex, is_ex := arrow.validate(ipc, .Stream).(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Expansion, "G005-F01 validate got %v", arrow.validate(ipc, .Stream))
		_, berr := arrow.build(ipc, .Stream)
		bex, is_bex := berr.(tape.Exceeded)
		testing.expectf(t, is_bex && bex.kind == .Expansion, "G005-F01 build got %v", berr)

		st_fields := []arrow.Field{{name = "s", kind = .Struct, nullable = true, children = {nul}}}
		st_ipc := build_custom_ipc_stream(st_fields, {1}, {{{1, 0}, {2, 2}}}, {{val[:]}}, .None)
		defer delete(st_ipc)
		testing.expect(t, arrow.validate(st_ipc, .Stream) != nil)
	}
	// G005-F02: destroy_schema must not free borrowed string-literal Field.timezone.
	{
		tr: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tr, context.allocator)
		defer mem.tracking_allocator_destroy(&tr)
		a := mem.tracking_allocator(&tr)
		fields := make([]arrow.Field, 1, a)
		fields[0] = {name = "ts", kind = .Timestamp, time_unit = .Microsecond, timezone = "UTC"}
		s := arrow.Schema{fields = fields, allocator = a}
		arrow.destroy_schema(&s)
		testing.expect_value(t, len(tr.bad_free_array), 0)
		testing.expect_value(t, len(tr.allocation_map), 0)
	}
	// G005-F08: reject time32[ns] and Decimal128(39, 0).
	{
		bad_cases := [2]arrow.Field{
			{name = "t", kind = .Time, time_unit = .Nanosecond, bit_width = 32},
			{name = "d", kind = .Decimal, dec_prec = 39, dec_scale = 0, bit_width = 128},
		}
		for &bf in bad_cases {
			ipc := build_custom_ipc_stream({bf}, nil, nil, nil, .None)
			testing.expect(t, arrow.validate(ipc, .Stream) != nil)
			delete(ipc)
		}
	}
	// R1-C5: invalid UTF-8 in Timestamp.timezone rejected strictly, tolerated under .Invalid_Utf8.
	{
		bad_tz := [4]u8{'U', 'T', 'C', 0xFF}
		tf := []arrow.Field{{name = "ts", kind = .Timestamp, time_unit = .Microsecond, timezone = string(bad_tz[:])}}
		ipc := build_custom_ipc_stream(tf, nil, nil, nil, .None)
		defer delete(ipc)
		sf, is_sf := arrow.validate(ipc, .Stream).(tape.Fault)
		testing.expectf(t, is_sf && sf.rules.details[sf.detail].code == "invalid_utf8", "R1-C5 got %v", sf)
		testing.expect_value(t, arrow.validate(ipc, .Stream, {tolerate = {.Invalid_Utf8}}), nil)
	}
}

@(test)
arrow_null_map_key_and_budget_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)
	entry_fields := [2]arrow.Field{
		{name = "key", kind = .Utf8, nullable = true},
		{name = "value", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	entries_struct := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = entry_fields[:]}}
	map_fields := [1]arrow.Field{{name = "m", kind = .Map, nullable = false, children = entries_struct[:]}}

	// 1. `budget.memory` enforcement in `validate_map_no_dup_keys_prepared` for >64 entries.
	N_ENT :: 70
	mo70 := transmute([8]u8)[2]i32le{0, N_ENT}
	ko70 := make([]i32le, N_ENT + 1)
	defer delete(ko70)
	kd70 := make([dynamic]u8)
	defer delete(kd70)
	kv70 := make([]i64le, N_ENT)
	defer delete(kv70)
	for i in 0 ..< N_ENT {
		ko70[i] = i32le(len(kd70))
		append(&kd70, u8('a' + (i % 26)), u8('0' + (i / 26)))
		kv70[i] = i64le(i)
	}
	ko70[N_ENT] = i32le(len(kd70))
	fns70 := [4]Test_Field_Node{{length = 1}, {length = N_ENT}, {length = N_ENT}, {length = N_ENT}}
	bufs70 := [8][]u8{
		nil, mo70[:],
		nil,
		nil, slice.to_bytes(ko70), kd70[:],
		nil, slice.to_bytes(kv70),
	}
	s70 := build_custom_ipc_stream(map_fields[:], []i64{1}, [][]Test_Field_Node{fns70[:]}, [][][]u8{bufs70[:]}, .None)
	defer delete(s70)
	testing.expect_value(t, arrow.validate(s70, .Stream, {dups = .Refuse}), nil)
	err70 := arrow.validate(s70, .Stream, {dups = .Refuse, budget = {memory = 1500}})
	ex70, is_ex := err70.(tape.Exceeded)
	testing.expect(t, is_ex && ex70.kind == .Memory)

	// G025-F01: nested `build()` enforces `budget.memory` upfront and during emission.
	{
		nul := arrow.Field{name = "item", kind = .Null, nullable = true}
		lf := [1]arrow.Field{{name = "l", kind = .List, nullable = true, children = {nul}}}
		lo := [2]i32le{0, 100_000}
		l_fns := [2]Test_Field_Node{{length = 1}, {length = 100_000, null_count = 100_000}}
		l_bufs := [2][]u8{nil, slice.to_bytes(lo[:])}
		ls := build_custom_ipc_stream(lf[:], []i64{1}, [][]Test_Field_Node{l_fns[:]}, [][][]u8{l_bufs[:]}, .None)
		defer delete(ls)
		_, lerr := arrow.build(ls, .Stream, {budget = {memory = 4096}})
		lex, is_lex := lerr.(tape.Exceeded)
		testing.expectf(t, is_lex && lex.kind == .Memory, "G025-F01 got %v", lerr)
	}
	// R1-C3: LZ4 frame with trailing garbage bytes fails validate and build.
	{
		lz4_bad := []u8{
			8, 0, 0, 0, 0, 0, 0, 0,
			0x04, 0x22, 0x4D, 0x18, 0x40, 0x40, 0xC0,
			0x08, 0x00, 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, 0,
			0, 0, 0, 0,
			0xDE, 0xAD,
		}
		lf := [1]arrow.Field{{name = "x", kind = .Int, bit_width = 64, is_signed = true}}
		l_fns := [1]Test_Field_Node{{length = 1}}
		l_bufs := [2][]u8{nil, lz4_bad}
		ls := build_custom_ipc_stream(lf[:], []i64{1}, [][]Test_Field_Node{l_fns[:]}, [][][]u8{l_bufs[:]}, .LZ4_Frame)
		defer delete(ls)
		testing.expect(t, arrow.validate(ls, .Stream) != nil)
		_, lberr := arrow.build(ls, .Stream)
		testing.expect(t, lberr != nil)
		jdoc, _ := json.build(transmute([]u8)string(`[{"x":1}]`))
		defer tape.destroy(&jdoc)
		ipc, _, _ := arrow.write(&jdoc, .File, {}, {compression = .None})
		defer delete(ipc)
		_, eerr := arrow.build(ipc, .File, {budget = {memory = 100}})
		eex, is_eex := eerr.(tape.Exceeded)
		testing.expectf(t, is_eex && eex.kind == .Memory, "R1-C7a got %v", eerr)
	}
	// R1-C4: budget.steps rejects O(rows) Utf8 validate loop.
	{
		uf := [1]arrow.Field{{name = "s", kind = .Utf8}}
		uo := make([]i32le, 101); defer delete(uo)
		u_fns := [1]Test_Field_Node{{length = 100}}
		u_bufs := [3][]u8{nil, slice.to_bytes(uo), nil}
		us := build_custom_ipc_stream(uf[:], []i64{100}, [][]Test_Field_Node{u_fns[:]}, [][][]u8{u_bufs[:]}, .None)
		defer delete(us)
		uex, is_uex := arrow.validate(us, .Stream, {budget = {steps = 5}}).(tape.Exceeded)
		testing.expectf(t, is_uex && uex.kind == .Steps, "R1-C4 got %v", uex)
	}
	// G024-F05: O(n) dup check on 200 distinct cols passes and trailing dup fails.
	{
		cols := make([]arrow.Field, 200); defer delete(cols)
		bufs_n := make([][3]u8, 200); defer delete(bufs_n)
		for i in 0 ..< 200 {
			bufs_n[i] = {u8('c'), u8('0' + (i / 10) % 26), u8('0' + i % 10)}
			cols[i] = {name = string(bufs_n[i][:]), kind = .Null}
		}
		cs := build_custom_ipc_stream(cols, nil, nil, nil, .None)
		testing.expect_value(t, arrow.validate(cs, .Stream, {dups = .Refuse}), nil)
		delete(cs)
		cols[199].name = cols[0].name
		ds := build_custom_ipc_stream(cols, nil, nil, nil, .None)
		defer delete(ds)
		testing.expect(t, arrow.validate(ds, .Stream, {dups = .Refuse}) != nil)
	}
}

@(private)
build_custom_dict_ipc :: proc(
	as_file: bool,
	fields: []arrow.Field,
	dict_id: i64,
	dict_is_delta: bool,
	dict_rows: i64,
	dict_nodes: []Test_Field_Node,
	dict_raw_bufs: [][]u8,
	batch_rows: i64,
	batch_nodes: []Test_Field_Node,
	batch_raw_bufs: [][]u8,
) -> []u8 {
	out := make([dynamic]u8)
	if as_file {
		append(&out, ..transmute([]u8)string("ARROW1\x00\x00"))
	}

	b: Test_Fbb
	tfbb_init(&b)
	defer tfbb_destroy(&b)
	fo := make([]u32, len(fields))
	defer delete(fo)
	for &f, i in fields { fo[i] = encode_test_field(&b, &f) }
	fv := tfbb_off_vec(&b, fo)
	tfbb_start(&b, 4)
	tfbb_slot_off(&b, 1, fv)
	sch := tfbb_end(&b)
	tfbb_start(&b, 5)
	tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
	tfbb_slot(&b, 1, TEST_HDR_SCHEMA, u8(0))
	tfbb_slot_off(&b, 2, sch)
	msg := tfbb_end(&b)
	append_encapsulated_msg(&out, tfbb_finish(&b, msg), nil)

	encode_rb_table :: proc(b: ^Test_Fbb, rows: i64, nodes: []Test_Field_Node, raw_bufs: [][]u8) -> (rb_off: u32, body: [dynamic]u8) {
		bdescs := make([]Test_Buffer_Desc, len(raw_bufs))
		defer delete(bdescs)
		for raw, k in raw_bufs {
			for len(body) & 7 != 0 { append(&body, 0) }
			off := i64(len(body))
			if len(raw) > 0 { append(&body, ..raw) }
			bdescs[k] = {offset = off, length = i64(len(raw))}
		}
		for len(body) & 7 != 0 { append(&body, 0) }
		tfbb_prep(b, 8, len(bdescs) * 16)
		for k := len(bdescs) - 1; k >= 0; k -= 1 {
			tfbb_put(b, bdescs[k].length)
			tfbb_put(b, bdescs[k].offset)
		}
		tfbb_put(b, u32(len(bdescs)))
		boff := tfbb_offset(b)
		tfbb_prep(b, 8, len(nodes) * 16)
		for k := len(nodes) - 1; k >= 0; k -= 1 {
			tfbb_put(b, nodes[k].null_count)
			tfbb_put(b, nodes[k].length)
		}
		tfbb_put(b, u32(len(nodes)))
		noff := tfbb_offset(b)
		tfbb_start(b, 4)
		tfbb_slot(b, 0, rows, i64(0))
		tfbb_slot_off(b, 1, noff)
		tfbb_slot_off(b, 2, boff)
		rb_off = tfbb_end(b)
		return rb_off, body
	}

	Test_Block :: struct {
		offset:      i64,
		meta_length: i32,
		body_length: i64,
	}

	// DictionaryBatch message (header type 2).
	dict_off := i64(len(out))
	tfbb_destroy(&b)
	tfbb_init(&b)
	drb_off, dbody := encode_rb_table(&b, dict_rows, dict_nodes, dict_raw_bufs)
	defer delete(dbody)
	tfbb_start(&b, 3)
	tfbb_slot(&b, 0, dict_id, i64(0))
	tfbb_slot_off(&b, 1, drb_off)
	tfbb_slot(&b, 2, dict_is_delta, false)
	db_off := tfbb_end(&b)
	tfbb_start(&b, 5)
	tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
	tfbb_slot(&b, 1, u8(2), u8(0)) // DictionaryBatch
	tfbb_slot_off(&b, 2, db_off)
	tfbb_slot(&b, 3, i64(len(dbody)), i64(0))
	dmsg := tfbb_end(&b)
	dfb := tfbb_finish(&b, dmsg)
	dict_meta_len := i32(8 + len(dfb) + ((-len(dfb)) & 7))
	append_encapsulated_msg(&out, dfb, dbody[:])
	dict_blk := Test_Block{offset = dict_off, meta_length = dict_meta_len, body_length = i64(len(dbody))}

	// RecordBatch message (header type 3).
	rb_off_pos := i64(len(out))
	tfbb_destroy(&b)
	tfbb_init(&b)
	rb_off, rbody := encode_rb_table(&b, batch_rows, batch_nodes, batch_raw_bufs)
	defer delete(rbody)
	tfbb_start(&b, 5)
	tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
	tfbb_slot(&b, 1, TEST_HDR_RECORD_BATCH, u8(0))
	tfbb_slot_off(&b, 2, rb_off)
	tfbb_slot(&b, 3, i64(len(rbody)), i64(0))
	rmsg := tfbb_end(&b)
	rfb := tfbb_finish(&b, rmsg)
	rb_meta_len := i32(8 + len(rfb) + ((-len(rfb)) & 7))
	append_encapsulated_msg(&out, rfb, rbody[:])
	rb_blk := Test_Block{offset = rb_off_pos, meta_length = rb_meta_len, body_length = i64(len(rbody))}

	if as_file {
		// EOS marker + Footer + footer_len + ARROW1.
		eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
		append(&out, ..eos[:])
		tfbb_destroy(&b)
		tfbb_init(&b)
		// recordBatches block vector.
		tfbb_prep(&b, 8, 24)
		tfbb_put(&b, rb_blk.body_length)
		tfbb_put(&b, i32(0))
		tfbb_put(&b, rb_blk.meta_length)
		tfbb_put(&b, rb_blk.offset)
		tfbb_put(&b, u32(1))
		rbs_off := tfbb_offset(&b)
		// dictionaries block vector.
		tfbb_prep(&b, 8, 24)
		tfbb_put(&b, dict_blk.body_length)
		tfbb_put(&b, i32(0))
		tfbb_put(&b, dict_blk.meta_length)
		tfbb_put(&b, dict_blk.offset)
		tfbb_put(&b, u32(1))
		dbs_off := tfbb_offset(&b)
		// schema.
		for &f, i in fields { fo[i] = encode_test_field(&b, &f) }
		fv2 := tfbb_off_vec(&b, fo)
		tfbb_start(&b, 4)
		tfbb_slot_off(&b, 1, fv2)
		sch2 := tfbb_end(&b)
		tfbb_start(&b, 5)
		tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
		tfbb_slot_off(&b, 1, sch2)
		tfbb_slot_off(&b, 2, dbs_off)
		tfbb_slot_off(&b, 3, rbs_off)
		foot := tfbb_end(&b)
		ffb := tfbb_finish(&b, foot)
		append(&out, ..ffb)
		flen: [4]u8
		intrinsics.unaligned_store((^i32le)(&flen[0]), i32le(len(ffb)))
		append(&out, ..flen[:])
		append(&out, ..transmute([]u8)string("ARROW1"))
	} else {
		eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
		append(&out, ..eos[:])
	}
	return out[:]
}

@(test)
arrow_dictionary_ipc_read_and_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Dictionary: ["red", "green", "blue"], rows: ["red", "green", null, "blue", "red"] + n: [10, 20, 30, 40, 50].
	fields := [2]arrow.Field{
		{name = "color", kind = .Utf8, nullable = true, has_dict = true, dict_id = 0, dict_index_bits = 32, dict_signed = true},
		{name = "n", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	dict_offs := [4]i32le{0, 3, 8, 12}
	dict_data := "redgreenblue"
	dict_nodes := [1]Test_Field_Node{{length = 3, null_count = 0}}
	dict_bufs := [3][]u8{nil, slice.to_bytes(dict_offs[:]), transmute([]u8)dict_data}

	// Row validity bitmap for `color`: bit 2 is 0 (null), bits 0,1,3,4 are 1 -> 0b11011 = 0x1B.
	color_val := [1]u8{0x1B}
	color_idx := [5]i32le{0, 1, 0, 2, 0}
	n_vals := [5]i64le{10, 20, 30, 40, 50}
	batch_nodes := [2]Test_Field_Node{{length = 5, null_count = 1}, {length = 5, null_count = 0}}
	batch_bufs := [4][]u8{color_val[:], slice.to_bytes(color_idx[:]), nil, slice.to_bytes(n_vals[:])}

	want_colors := [5]string{"red", "green", "", "blue", "red"}
	for as_file in ([2]bool{true, false}) {
		spec := arrow.Spec.File if as_file else .Stream
		ipc := build_custom_dict_ipc(as_file, fields[:], 0, false, 3, dict_nodes[:], dict_bufs[:], 5, batch_nodes[:], batch_bufs[:])
		defer delete(ipc)

		// 1. validate
		testing.expectf(t, arrow.validate(ipc, spec) == nil, "validate as_file=%v failed", as_file)

		// 2. inspect
		info, ierr := arrow.inspect(ipc)
		testing.expect_value(t, ierr, nil)
		defer arrow.inspect_destroy(&info)
		testing.expect_value(t, info.num_rows, i64(5))
		testing.expect_value(t, len(info.columns), 2)
		testing.expect_value(t, info.columns[0].name, "color")
		testing.expect_value(t, info.columns[0].type_name, "dictionary<values=utf8, indices=int32>")
		testing.expect_value(t, info.columns[0].null_count, i64(1))

		// 3. build
		doc, berr := arrow.build(ipc, spec)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		r := tape.Reader{doc = &doc}
		for ri in 0 ..< 5 {
			row, rp := tape.element(r, tape.ROOT, ri)
			testing.expect_value(t, rp, tape.Presence.Found)
			cn, cp := tape.member(r, row, "color")
			testing.expect_value(t, cp, tape.Presence.Found)
			if ri == 2 {
				testing.expect_value(t, doc.nodes[cn].kind, tape.Kind.Null)
			} else {
				tbuf: [32]u8
				s, sok := tape.node_text(&doc, doc.nodes[cn], tbuf[:])
				testing.expectf(t, sok && s == want_colors[ri], "row %d got %q want %q", ri, s, want_colors[ri])
			}
			nn, _ := tape.member(r, row, "n")
			num, nok := tape.node_number(&doc, nn)
			testing.expect(t, nok && i64(num.bits) == i64((ri + 1) * 10))
		}

		// 4. scan
		dem, derr := tape.demand_of({{tape.All{}, tape.Name("color")}})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dem)
		sdoc, serr := arrow.scan(ipc, &dem, spec)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)
		testing.expect_value(t, len(sdoc.partial.answers), 5)

		// 5. records
		rec := arrow.records_open(ipc, .Elements, spec)
		defer tape.destroy_records(&rec)
		rm: [8]tape.Record
		rd: [8]tape.Document
		got_n := arrow.records_scan(&rec, nil, rm[:], rd[:])
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, got_n, 5)
	}

	// Out-of-range dictionary index must be rejected by both validate and build.
	bad_idx := [5]i32le{0, 1, 0, 99, 0}
	bad_bufs := [4][]u8{color_val[:], slice.to_bytes(bad_idx[:]), nil, slice.to_bytes(n_vals[:])}
	bad_ipc := build_custom_dict_ipc(true, fields[:], 0, false, 3, dict_nodes[:], dict_bufs[:], 5, batch_nodes[:], bad_bufs[:])
	defer delete(bad_ipc)
	testing.expect(t, arrow.validate(bad_ipc, .File) != nil)
	_, berr_oob := arrow.build(bad_ipc, .File)
	testing.expect(t, berr_oob != nil)

	// Unsupported `isDelta = true` dictionary batch must be refused cleanly.
	delta_ipc := build_custom_dict_ipc(true, fields[:], 0, true, 3, dict_nodes[:], dict_bufs[:], 5, batch_nodes[:], batch_bufs[:])
	defer delete(delta_ipc)
	testing.expect(t, arrow.validate(delta_ipc, .File) != nil)
}

@(test)
arrow_decimal_write_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Decimal128(10, 2): write with explicit schema -> read -> rewrite with inferred schema -> verify Decimal128 preserved!
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"d":"123.45"},{"d":"-0.01"},{"d":"99999999.99"}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		flds := [1]arrow.Field{{name = "d", kind = .Decimal, dec_prec = 10, dec_scale = 2, bit_width = 128, nullable = true}}
		sch := arrow.Schema{fields = flds[:]}
		ipc1, _, werr1 := arrow.write(&jdoc, .File, {}, {schema = &sch})
		testing.expect_value(t, werr1, nil)
		defer delete(ipc1)

		doc1, berr1 := arrow.build(ipc1, .File)
		testing.expect_value(t, berr1, nil)
		defer tape.destroy(&doc1)

		// Rewrite with inferred schema (no explicit schema!).
		ipc2, _, werr2 := arrow.write(&doc1, .File)
		testing.expect_value(t, werr2, nil)
		defer delete(ipc2)

		info, ierr := arrow.inspect(ipc2)
		testing.expect_value(t, ierr, nil)
		defer arrow.inspect_destroy(&info)
		testing.expectf(t, strings.has_prefix(info.columns[0].type_name, "decimal128("), "expected decimal128, got %q", info.columns[0].type_name)

		doc2, berr2 := arrow.build(ipc2, .File)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		want := [3]string{"123.45", "-0.01", "99999999.99"}
		r := tape.Reader{doc = &doc2}
		for ri in 0 ..< 3 {
			row, _ := tape.element(r, tape.ROOT, ri)
			dn, _ := tape.member(r, row, "d")
			testing.expect_value(t, string(tape.span_bytes(&doc2, doc2.nodes[dn].lo, doc2.nodes[dn].n)), want[ri])
		}
	}

	// 2. Decimal128(38, 9) high-precision values beyond f64 53-bit mantissa must round-trip losslessly!
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"d381":"12345678901234567890.123456789"},{"d381":"1.000000000"}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		flds := [1]arrow.Field{{name = "d381", kind = .Decimal, dec_prec = 38, dec_scale = 9, bit_width = 128, nullable = true}}
		sch := arrow.Schema{fields = flds[:]}
		ipc1, _, werr1 := arrow.write(&jdoc, .File, {}, {schema = &sch})
		testing.expect_value(t, werr1, nil)
		defer delete(ipc1)

		doc1, berr1 := arrow.build(ipc1, .File)
		testing.expect_value(t, berr1, nil)
		defer tape.destroy(&doc1)

		ipc2, _, werr2 := arrow.write(&doc1, .File)
		testing.expect_value(t, werr2, nil)
		defer delete(ipc2)

		info, ierr := arrow.inspect(ipc2)
		testing.expect_value(t, ierr, nil)
		defer arrow.inspect_destroy(&info)
		testing.expectf(t, strings.has_prefix(info.columns[0].type_name, "decimal128("), "expected decimal128, got %q", info.columns[0].type_name)

		doc2, berr2 := arrow.build(ipc2, .File)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy(&doc2)
		r := tape.Reader{doc = &doc2}
		row0, _ := tape.element(r, tape.ROOT, 0)
		dn0, _ := tape.member(r, row0, "d381")
		testing.expect_value(t, string(tape.span_bytes(&doc2, doc2.nodes[dn0].lo, doc2.nodes[dn0].n)), "12345678901234567890.123456789")
		row1, _ := tape.element(r, tape.ROOT, 1)
		dn1, _ := tape.member(r, row1, "d381")
		testing.expect_value(t, string(tape.span_bytes(&doc2, doc2.nodes[dn1].lo, doc2.nodes[dn1].n)), "1.000000000")
	}
}

@(private = "file")
build_dict_ipc_custom :: proc(
	as_file: bool,
	fields: []arrow.Field,
	dict_ids: []i64,
	dict_rows: []i64,
	dict_nodes: [][]Test_Field_Node,
	dict_raw_bufs: [][][]u8,
	batch_rows: []i64,
	batch_nodes: [][]Test_Field_Node,
	batch_raw_bufs: [][][]u8,
	batch_codec := arrow.Compression_Codec.None,
	dicts_after_batches := false,
) -> []u8 {
	out := make([dynamic]u8)
	if as_file {
		append(&out, ..transmute([]u8)string("ARROW1\x00\x00"))
	}

	b: Test_Fbb
	tfbb_init(&b)
	defer tfbb_destroy(&b)
	fo := make([]u32, len(fields))
	defer delete(fo)
	for &f, i in fields { fo[i] = encode_test_field(&b, &f) }
	fv := tfbb_off_vec(&b, fo)
	tfbb_start(&b, 4)
	tfbb_slot_off(&b, 1, fv)
	sch := tfbb_end(&b)
	tfbb_start(&b, 5)
	tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
	tfbb_slot(&b, 1, TEST_HDR_SCHEMA, u8(0))
	tfbb_slot_off(&b, 2, sch)
	msg := tfbb_end(&b)
	append_encapsulated_msg(&out, tfbb_finish(&b, msg), nil)

	encode_rb :: proc(b: ^Test_Fbb, rows: i64, nodes: []Test_Field_Node, raw_bufs: [][]u8, codec: arrow.Compression_Codec) -> (rb_off: u32, body: [dynamic]u8) {
		bdescs := make([]Test_Buffer_Desc, len(raw_bufs))
		defer delete(bdescs)
		for raw, k in raw_bufs {
			for len(body) & 7 != 0 { append(&body, 0) }
			off := i64(len(body))
			if len(raw) > 0 { append(&body, ..raw) }
			bdescs[k] = {offset = off, length = i64(len(raw))}
		}
		for len(body) & 7 != 0 { append(&body, 0) }
		tfbb_prep(b, 8, len(bdescs) * 16)
		for k := len(bdescs) - 1; k >= 0; k -= 1 {
			tfbb_put(b, bdescs[k].length)
			tfbb_put(b, bdescs[k].offset)
		}
		tfbb_put(b, u32(len(bdescs)))
		boff := tfbb_offset(b)
		tfbb_prep(b, 8, len(nodes) * 16)
		for k := len(nodes) - 1; k >= 0; k -= 1 {
			tfbb_put(b, nodes[k].null_count)
			tfbb_put(b, nodes[k].length)
		}
		tfbb_put(b, u32(len(nodes)))
		noff := tfbb_offset(b)
		comp_off: u32
		if codec == .Zstd {
			tfbb_start(b, 2)
			tfbb_slot(b, 0, i8(1), i8(0))
			comp_off = tfbb_end(b)
		} else if codec == .LZ4_Frame {
			tfbb_start(b, 2)
			comp_off = tfbb_end(b)
		}
		tfbb_start(b, 4)
		tfbb_slot(b, 0, rows, i64(0))
		tfbb_slot_off(b, 1, noff)
		tfbb_slot_off(b, 2, boff)
		tfbb_slot_off(b, 3, comp_off)
		rb_off = tfbb_end(b)
		return rb_off, body
	}

	Test_Block :: struct {
		offset:      i64,
		meta_length: i32,
		body_length: i64,
	}
	dict_blks := make([dynamic]Test_Block)
	defer delete(dict_blks)
	rb_blks := make([dynamic]Test_Block)
	defer delete(rb_blks)

	emit_dicts := proc(
		out: ^[dynamic]u8,
		b: ^Test_Fbb,
		dict_ids: []i64,
		dict_rows: []i64,
		dict_nodes: [][]Test_Field_Node,
		dict_raw_bufs: [][][]u8,
		dict_blks: ^[dynamic]Test_Block,
		encode_rb: proc(b: ^Test_Fbb, rows: i64, nodes: []Test_Field_Node, raw_bufs: [][]u8, codec: arrow.Compression_Codec) -> (u32, [dynamic]u8),
	) {
		for di in 0 ..< len(dict_ids) {
			dict_off := i64(len(out^))
			tfbb_destroy(b)
			tfbb_init(b)
			drb_off, dbody := encode_rb(b, dict_rows[di], dict_nodes[di], dict_raw_bufs[di], .None)
			defer delete(dbody)
			tfbb_start(b, 3)
			tfbb_slot(b, 0, dict_ids[di], i64(0))
			tfbb_slot_off(b, 1, drb_off)
			db_off := tfbb_end(b)
			tfbb_start(b, 5)
			tfbb_slot(b, 0, TEST_METADATA_VERSION_V5, i16(0))
			tfbb_slot(b, 1, u8(2), u8(0))
			tfbb_slot_off(b, 2, db_off)
			tfbb_slot(b, 3, i64(len(dbody)), i64(0))
			dmsg := tfbb_end(b)
			dfb := tfbb_finish(b, dmsg)
			dict_meta_len := i32(8 + len(dfb) + ((-len(dfb)) & 7))
			append_encapsulated_msg(out, dfb, dbody[:])
			append(dict_blks, Test_Block{offset = dict_off, meta_length = dict_meta_len, body_length = i64(len(dbody))})
		}
	}

	emit_rbs := proc(
		out: ^[dynamic]u8,
		b: ^Test_Fbb,
		batch_rows: []i64,
		batch_nodes: [][]Test_Field_Node,
		batch_raw_bufs: [][][]u8,
		batch_codec: arrow.Compression_Codec,
		rb_blks: ^[dynamic]Test_Block,
		encode_rb: proc(b: ^Test_Fbb, rows: i64, nodes: []Test_Field_Node, raw_bufs: [][]u8, codec: arrow.Compression_Codec) -> (u32, [dynamic]u8),
	) {
		for bi in 0 ..< len(batch_rows) {
			rb_off_pos := i64(len(out^))
			tfbb_destroy(b)
			tfbb_init(b)
			rb_off, rbody := encode_rb(b, batch_rows[bi], batch_nodes[bi], batch_raw_bufs[bi], batch_codec)
			defer delete(rbody)
			tfbb_start(b, 5)
			tfbb_slot(b, 0, TEST_METADATA_VERSION_V5, i16(0))
			tfbb_slot(b, 1, TEST_HDR_RECORD_BATCH, u8(0))
			tfbb_slot_off(b, 2, rb_off)
			tfbb_slot(b, 3, i64(len(rbody)), i64(0))
			rmsg := tfbb_end(b)
			rfb := tfbb_finish(b, rmsg)
			rb_meta_len := i32(8 + len(rfb) + ((-len(rfb)) & 7))
			append_encapsulated_msg(out, rfb, rbody[:])
			append(rb_blks, Test_Block{offset = rb_off_pos, meta_length = rb_meta_len, body_length = i64(len(rbody))})
		}
	}

	if dicts_after_batches {
		emit_rbs(&out, &b, batch_rows, batch_nodes, batch_raw_bufs, batch_codec, &rb_blks, encode_rb)
		emit_dicts(&out, &b, dict_ids, dict_rows, dict_nodes, dict_raw_bufs, &dict_blks, encode_rb)
	} else {
		emit_dicts(&out, &b, dict_ids, dict_rows, dict_nodes, dict_raw_bufs, &dict_blks, encode_rb)
		emit_rbs(&out, &b, batch_rows, batch_nodes, batch_raw_bufs, batch_codec, &rb_blks, encode_rb)
	}

	eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
	append(&out, ..eos[:])
	if as_file {
		tfbb_destroy(&b)
		tfbb_init(&b)
		rbs_off: u32
		if len(rb_blks) > 0 {
			tfbb_prep(&b, 8, len(rb_blks) * 24)
			for i := len(rb_blks) - 1; i >= 0; i -= 1 {
				tfbb_put(&b, rb_blks[i].body_length)
				tfbb_put(&b, i32(0))
				tfbb_put(&b, rb_blks[i].meta_length)
				tfbb_put(&b, rb_blks[i].offset)
			}
			tfbb_put(&b, u32(len(rb_blks)))
			rbs_off = tfbb_offset(&b)
		}
		dbs_off: u32
		if len(dict_blks) > 0 {
			tfbb_prep(&b, 8, len(dict_blks) * 24)
			for i := len(dict_blks) - 1; i >= 0; i -= 1 {
				tfbb_put(&b, dict_blks[i].body_length)
				tfbb_put(&b, i32(0))
				tfbb_put(&b, dict_blks[i].meta_length)
				tfbb_put(&b, dict_blks[i].offset)
			}
			tfbb_put(&b, u32(len(dict_blks)))
			dbs_off = tfbb_offset(&b)
		}
		for &f, i in fields { fo[i] = encode_test_field(&b, &f) }
		fv2 := tfbb_off_vec(&b, fo)
		tfbb_start(&b, 4)
		tfbb_slot_off(&b, 1, fv2)
		sch2 := tfbb_end(&b)
		tfbb_start(&b, 5)
		tfbb_slot(&b, 0, TEST_METADATA_VERSION_V5, i16(0))
		tfbb_slot_off(&b, 1, sch2)
		tfbb_slot_off(&b, 2, dbs_off)
		tfbb_slot_off(&b, 3, rbs_off)
		foot := tfbb_end(&b)
		ffb := tfbb_finish(&b, foot)
		append(&out, ..ffb)
		flen: [4]u8
		intrinsics.unaligned_store((^i32le)(&flen[0]), i32le(len(ffb)))
		append(&out, ..flen[:])
		append(&out, ..transmute([]u8)string("ARROW1"))
	}
	return out[:]
}

@(test)
arrow_dict_temporal_decimal_and_nested_slab_growth :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Dictionary-encoded Date32 with 256 entries forces slab reallocations inside `format_field_into_slab`.
	{
		N :: 256
		fields := [1]arrow.Field{
			{name = "d", kind = .Date, date_unit = .Day, nullable = true, has_dict = true, dict_id = 0, dict_index_bits = 16, dict_signed = true},
		}
		days := make([]i32le, N)
		defer delete(days)
		for i in 0 ..< N {
			days[i] = i32le(i)
		}
		dict_nodes := [1]Test_Field_Node{{length = N, null_count = 0}}
		dict_bufs := [2][]u8{nil, slice.to_bytes(days)}
		idxs := [4]i16le{0, 31, 59, 255}
		rec_nodes := [1]Test_Field_Node{{length = 4, null_count = 0}}
		rec_bufs := [2][]u8{nil, slice.to_bytes(idxs[:])}

		ipc := build_custom_dict_ipc(true, fields[:], 0, false, N, dict_nodes[:], dict_bufs[:], 4, rec_nodes[:], rec_bufs[:])
		defer delete(ipc)
		testing.expect_value(t, arrow.validate(ipc, .File), nil)
		doc, berr := arrow.build(ipc, .File)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		want := [4]string{"1970-01-01", "1970-02-01", "1970-03-01", "1970-09-13"}
		r := tape.Reader{doc = &doc}
		for ri in 0 ..< 4 {
			row, _ := tape.element(r, tape.ROOT, ri)
			dn, _ := tape.member(r, row, "d")
			testing.expect_value(t, string(tape.span_bytes(&doc, doc.nodes[dn].lo, doc.nodes[dn].n)), want[ri])
		}
	}

	// 2. Dictionary-encoded Decimal128(18, 2) with 256 entries triggers slab growth during formatting.
	{
		N :: 256
		fields := [1]arrow.Field{
			{name = "amt", kind = .Decimal, dec_prec = 18, dec_scale = 2, bit_width = 128, nullable = true, has_dict = true, dict_id = 0, dict_index_bits = 16, dict_signed = true},
		}
		dec_vals := make([]i128le, N)
		defer delete(dec_vals)
		for i in 0 ..< N {
			dec_vals[i] = i128le(i * 100 + 25)
		}
		dict_nodes := [1]Test_Field_Node{{length = N, null_count = 0}}
		dict_bufs := [2][]u8{nil, slice.to_bytes(dec_vals)}
		idxs := [3]i16le{0, 12, 255}
		rec_nodes := [1]Test_Field_Node{{length = 3, null_count = 0}}
		rec_bufs := [2][]u8{nil, slice.to_bytes(idxs[:])}

		ipc := build_custom_dict_ipc(false, fields[:], 0, false, N, dict_nodes[:], dict_bufs[:], 3, rec_nodes[:], rec_bufs[:])
		defer delete(ipc)
		testing.expect_value(t, arrow.validate(ipc, .Stream), nil)
		doc, berr := arrow.build(ipc, .Stream)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)

		want := [3]string{"0.25", "12.25", "255.25"}
		r := tape.Reader{doc = &doc}
		for ri in 0 ..< 3 {
			row, _ := tape.element(r, tape.ROOT, ri)
			an, _ := tape.member(r, row, "amt")
			testing.expect_value(t, string(tape.span_bytes(&doc, doc.nodes[an].lo, doc.nodes[an].n)), want[ri])
		}
	}

	// 3. Nested List<Date32> with 256 elements triggers slab reallocation in `prepare_batch_columns`.
	{
		N :: 256
		child := [1]arrow.Field{{name = "item", kind = .Date, date_unit = .Day, nullable = false}}
		fields := [1]arrow.Field{{name = "ds", kind = .List, nullable = false, children = child[:]}}
		offs := [2]i32le{0, N}
		days := make([]i32le, N)
		defer delete(days)
		for i in 0 ..< N { days[i] = i32le(i) }
		fns := [2]Test_Field_Node{{length = 1}, {length = N}}
		bufs := [4][]u8{nil, slice.to_bytes(offs[:]), nil, slice.to_bytes(days)}
		ipc := build_custom_ipc_stream(fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(ipc)
		doc, berr := arrow.build(ipc, .Stream)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&doc)
		r := tape.Reader{doc = &doc}
		row0, _ := tape.element(r, tape.ROOT, 0)
		arr, _ := tape.member(r, row0, "ds")
		e0, _ := tape.element(r, arr, 0)
		e255, _ := tape.element(r, arr, 255)
		testing.expect_value(t, string(tape.span_bytes(&doc, doc.nodes[e0].lo, doc.nodes[e0].n)), "1970-01-01")
		testing.expect_value(t, string(tape.span_bytes(&doc, doc.nodes[e255].lo, doc.nodes[e255].n)), "1970-09-13")
	}
}

@(test)
arrow_map_dict_entries_and_dict_key_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Hostile IPC: Map with dictionary-encoded `entries` struct must be rejected cleanly.
	{
		kv := [2]arrow.Field{
			{name = "key", kind = .Utf8, nullable = false},
			{name = "value", kind = .Int, bit_width = 64, is_signed = true, nullable = true},
		}
		entries := [1]arrow.Field{
			{name = "entries", kind = .Struct, nullable = false, children = kv[:], has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		}
		fields := [1]arrow.Field{{name = "m", kind = .Map, nullable = true, children = entries[:]}}
		bad := build_custom_ipc_stream(fields[:], nil, nil, nil, .None)
		defer delete(bad)
		err := arrow.validate(bad, .Stream)
		flt, is_flt := err.(tape.Fault)
		testing.expectf(t, is_flt && flt.detail == 9, "expected Unsupported_Type fault, got %v", err)
		_, berr := arrow.build(bad, .Stream)
		testing.expect(t, berr != nil)
	}

	// 2. Map<Dict<i8, Utf8>, Int64> and Map<Dict<i8, Utf8>, Null> under `dups = .Refuse` (uncompressed & compressed).
	dict_offs := [3]i32le{0, 1, 2}
	dict_data := "ab"
	dict_nodes := [1]Test_Field_Node{{length = 2}}
	dict_bufs := [3][]u8{nil, slice.to_bytes(dict_offs[:]), transmute([]u8)dict_data}
	map_offs := [2]i32le{0, 2}
	uniq_idx := [2]i8{0, 1}
	dup_idx := [2]i8{0, 0}
	int_vals := [2]i64le{10, 20}

	// 2a: Map<Dict<i8, Utf8>, Int64>
	{
		kv := [2]arrow.Field{
			{name = "key", kind = .Utf8, nullable = false, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "value", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		}
		entries := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = kv[:]}}
		fields := [1]arrow.Field{{name = "m", kind = .Map, nullable = false, children = entries[:]}}
		rec_nodes := [4]Test_Field_Node{{length = 1}, {length = 2}, {length = 2}, {length = 2}}
		uniq_bufs := [7][]u8{nil, slice.to_bytes(map_offs[:]), nil, nil, slice.to_bytes(uniq_idx[:]), nil, slice.to_bytes(int_vals[:])}
		dup_bufs := [7][]u8{nil, slice.to_bytes(map_offs[:]), nil, nil, slice.to_bytes(dup_idx[:]), nil, slice.to_bytes(int_vals[:])}

		ipc_ok := build_custom_dict_ipc(false, fields[:], 0, false, 2, dict_nodes[:], dict_bufs[:], 1, rec_nodes[:], uniq_bufs[:])
		defer delete(ipc_ok)
		testing.expect_value(t, arrow.validate(ipc_ok, .Stream, {dups = .Refuse}), nil)
		doc_ok, berr_ok := arrow.build(ipc_ok, .Stream, {dups = .Refuse})
		testing.expect_value(t, berr_ok, nil)
		tape.destroy(&doc_ok)

		ipc_dup := build_custom_dict_ipc(false, fields[:], 0, false, 2, dict_nodes[:], dict_bufs[:], 1, rec_nodes[:], dup_bufs[:])
		defer delete(ipc_dup)
		verr := arrow.validate(ipc_dup, .Stream, {dups = .Refuse})
		vflt, vok := verr.(tape.Fault)
		testing.expectf(t, vok && vflt.kind == .Duplicate_Key, "expected Duplicate_Key, got %v", verr)
		_, berr_dup := arrow.build(ipc_dup, .Stream, {dups = .Refuse})
		bflt, bok := berr_dup.(tape.Fault)
		testing.expectf(t, bok && bflt.kind == .Duplicate_Key, "expected Duplicate_Key in build, got %v", berr_dup)

		rec_v := arrow.records_open(ipc_dup, .Elements, .Stream, {dups = .Refuse})
		defer tape.destroy_records(&rec_v)
		rout: [2]tape.Record
		testing.expect_value(t, arrow.records_validate(&rec_v, rout[:]), 1)
		rflt, rok := rec_v.err.(tape.Fault)
		testing.expectf(t, rok && rflt.kind == .Duplicate_Key, "expected Duplicate_Key in records_validate, got %v", rec_v.err)
	}

	// 2b: Map<Dict<i8, Utf8>, Null> (value has 0 buffers -> `k_bi + 2 == len(bd.bufs)`), uncompressed and compressed.
	{
		kv := [2]arrow.Field{
			{name = "key", kind = .Utf8, nullable = false, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "value", kind = .Null, nullable = true},
		}
		entries := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = kv[:]}}
		fields := [1]arrow.Field{{name = "m", kind = .Map, nullable = false, children = entries[:]}}
		rec_nodes := [4]Test_Field_Node{{length = 1}, {length = 2}, {length = 2}, {length = 2, null_count = 2}}

		for compressed in ([2]bool{false, true}) {
			mo_raw := wrap_ipc_compressed(-1, slice.to_bytes(map_offs[:])) if compressed else slice.to_bytes(map_offs[:])
			defer if compressed { delete(mo_raw) }
			ui_raw := wrap_ipc_compressed(-1, slice.to_bytes(uniq_idx[:])) if compressed else slice.to_bytes(uniq_idx[:])
			defer if compressed { delete(ui_raw) }
			di_raw := wrap_ipc_compressed(-1, slice.to_bytes(dup_idx[:])) if compressed else slice.to_bytes(dup_idx[:])
			defer if compressed { delete(di_raw) }

			codec := arrow.Compression_Codec.LZ4_Frame if compressed else .None
			uniq_bufs := [5][]u8{nil, mo_raw, nil, nil, ui_raw}
			dup_bufs := [5][]u8{nil, mo_raw, nil, nil, di_raw}

			ipc_ok := build_dict_ipc_custom(
				false, fields[:],
				[]i64{0}, []i64{2}, [][]Test_Field_Node{dict_nodes[:]}, [][][]u8{dict_bufs[:]},
				[]i64{1}, [][]Test_Field_Node{rec_nodes[:]}, [][][]u8{uniq_bufs[:]},
				batch_codec = codec,
			)
			defer delete(ipc_ok)
			testing.expectf(t, arrow.validate(ipc_ok, .Stream, {dups = .Refuse}) == nil, "Map<Dict,Null> unique failed compressed=%v", compressed)
			doc_ok, berr_ok := arrow.build(ipc_ok, .Stream, {dups = .Refuse})
			testing.expect_value(t, berr_ok, nil)
			tape.destroy(&doc_ok)

			ipc_dup := build_dict_ipc_custom(
				false, fields[:],
				[]i64{0}, []i64{2}, [][]Test_Field_Node{dict_nodes[:]}, [][][]u8{dict_bufs[:]},
				[]i64{1}, [][]Test_Field_Node{rec_nodes[:]}, [][][]u8{dup_bufs[:]},
				batch_codec = codec,
			)
			defer delete(ipc_dup)
			verr := arrow.validate(ipc_dup, .Stream, {dups = .Refuse})
			vflt, vok := verr.(tape.Fault)
			testing.expectf(t, vok && vflt.kind == .Duplicate_Key, "Map<Dict,Null> dup validate compressed=%v got %v", compressed, verr)
			_, berr_dup := arrow.build(ipc_dup, .Stream, {dups = .Refuse})
			bflt, bok := berr_dup.(tape.Fault)
			testing.expectf(t, bok && bflt.kind == .Duplicate_Key, "Map<Dict,Null> dup build compressed=%v got %v", compressed, berr_dup)
		}
	}
}

@(test)
arrow_dict_schema_shared_id_nested_and_order_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Shared `dict_id` with identical value type (different index widths i8 vs i32) succeeds.
	{
		fields := [2]arrow.Field{
			{name = "a", kind = .Utf8, nullable = false, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "b", kind = .Utf8, nullable = false, has_dict = true, dict_id = 0, dict_index_bits = 32, dict_signed = true},
		}
		dict_offs := [3]i32le{0, 1, 2}
		dict_data := "xy"
		dnodes := [1]Test_Field_Node{{length = 2}}
		dbufs := [3][]u8{nil, slice.to_bytes(dict_offs[:]), transmute([]u8)dict_data}
		idx8 := [2]i8{0, 1}
		idx32 := [2]i32le{1, 0}
		rnodes := [2]Test_Field_Node{{length = 2}, {length = 2}}
		rbufs := [4][]u8{nil, slice.to_bytes(idx8[:]), nil, slice.to_bytes(idx32[:])}
		ipc := build_custom_dict_ipc(false, fields[:], 0, false, 2, dnodes[:], dbufs[:], 2, rnodes[:], rbufs[:])
		defer delete(ipc)
		testing.expect_value(t, arrow.validate(ipc, .Stream), nil)
		doc, berr := arrow.build(ipc, .Stream)
		testing.expect_value(t, berr, nil)
		tape.destroy(&doc)
	}

	// 2. Shared `dict_id` with mismatched value types or parameters must be rejected.
	bad_pairs := [?][2]arrow.Field{
		{
			{name = "a", kind = .Utf8, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "b", kind = .Int, bit_width = 64, is_signed = true, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		},
		{
			{name = "a", kind = .Int, bit_width = 32, is_signed = true, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "b", kind = .Int, bit_width = 64, is_signed = true, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		},
		{
			{name = "a", kind = .Int, bit_width = 32, is_signed = true, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "b", kind = .Int, bit_width = 32, is_signed = false, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		},
		{
			{name = "a", kind = .Decimal, dec_prec = 10, dec_scale = 2, bit_width = 128, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "b", kind = .Decimal, dec_prec = 10, dec_scale = 3, bit_width = 128, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		},
		{
			{name = "a", kind = .Timestamp, time_unit = .Microsecond, timezone = "UTC", has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "b", kind = .Timestamp, time_unit = .Microsecond, timezone = "", has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		},
	}
	for &pair, pi in bad_pairs {
		bad := build_custom_ipc_stream(pair[:], nil, nil, nil, .None)
		defer delete(bad)
		err := arrow.validate(bad, .Stream)
		flt, ok := err.(tape.Fault)
		testing.expectf(t, ok && flt.detail == 9, "bad shared dict pair %d expected Unsupported_Type, got %v", pi, err)
	}

	// 3. Nested dictionary-encoded descendant (including bypass via second field sharing dict_id) must be rejected.
	{
		inner := [1]arrow.Field{{name = "item", kind = .Utf8, has_dict = true, dict_id = 1, dict_index_bits = 8, dict_signed = true}}
		fields := [2]arrow.Field{
			{name = "a", kind = .Utf8, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
			{name = "b", kind = .List, children = inner[:], has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		}
		bad := build_custom_ipc_stream(fields[:], nil, nil, nil, .None)
		defer delete(bad)
		err := arrow.validate(bad, .Stream)
		flt, ok := err.(tape.Fault)
		testing.expectf(t, ok && flt.detail == 9, "nested dict bypass expected Unsupported_Type, got %v", err)

		direct := [1]arrow.Field{fields[1]}
		bad2 := build_custom_ipc_stream(direct[:], nil, nil, nil, .None)
		defer delete(bad2)
		err2 := arrow.validate(bad2, .Stream)
		flt2, ok2 := err2.(tape.Fault)
		testing.expectf(t, ok2 && flt2.detail == 9, "direct nested dict expected Unsupported_Type, got %v", err2)
	}

	// 4. Out-of-order streaming IPC (RecordBatch arriving before DictionaryBatch) must be rejected.
	{
		fields := [1]arrow.Field{
			{name = "s", kind = .Utf8, nullable = false, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		}
		dict_offs := [2]i32le{0, 2}
		dict_data := "ok"
		dnodes := [1]Test_Field_Node{{length = 1}}
		dbufs := [3][]u8{nil, slice.to_bytes(dict_offs[:]), transmute([]u8)dict_data}
		idx := [1]i8{0}
		rnodes := [1]Test_Field_Node{{length = 1}}
		rbufs := [2][]u8{nil, slice.to_bytes(idx[:])}

		ooo := build_dict_ipc_custom(
			false, fields[:],
			[]i64{0}, []i64{1}, [][]Test_Field_Node{dnodes[:]}, [][][]u8{dbufs[:]},
			[]i64{1}, [][]Test_Field_Node{rnodes[:]}, [][][]u8{rbufs[:]},
			dicts_after_batches = true,
		)
		defer delete(ooo)
		testing.expect(t, arrow.validate(ooo, .Stream) != nil)
		_, berr := arrow.build(ooo, .Stream)
		testing.expect(t, berr != nil)
	}

	// 5. Corrupt DictionaryBatch (invalid UTF-8) with 0 RecordBatches and with skipped-row `scan` must fail across all entry points.
	{
		fields := [1]arrow.Field{
			{name = "s", kind = .Utf8, nullable = false, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		}
		dict_offs := [2]i32le{0, 2}
		bad_utf8 := [2]u8{'a', 0xFF}
		dnodes := [1]Test_Field_Node{{length = 1}}
		dbufs := [3][]u8{nil, slice.to_bytes(dict_offs[:]), bad_utf8[:]}

		zero_ipc := build_dict_ipc_custom(
			true, fields[:],
			[]i64{0}, []i64{1}, [][]Test_Field_Node{dnodes[:]}, [][][]u8{dbufs[:]},
			nil, nil, nil,
		)
		defer delete(zero_ipc)
		testing.expect(t, arrow.validate(zero_ipc, .File) != nil)
		_, berr := arrow.build(zero_ipc, .File)
		testing.expect(t, berr != nil)

		dem, derr := tape.demand_of({{tape.Index(0), tape.Name("s")}})
		testing.expect_value(t, derr, nil)
		defer tape.destroy(&dem)
		_, serr := arrow.scan(zero_ipc, &dem, .File)
		testing.expect(t, serr != nil)

		rec_v := arrow.records_open(zero_ipc, .Elements, .File)
		defer tape.destroy_records(&rec_v)
		rout: [2]tape.Record
		testing.expect_value(t, arrow.records_validate(&rec_v, rout[:]), 1)
		testing.expect(t, rec_v.err != nil)

		rec_s := arrow.records_open(zero_ipc, .Elements, .File)
		defer tape.destroy_records(&rec_s)
		rdocs: [2]tape.Document
		_ = arrow.records_scan(&rec_s, nil, rout[:], rdocs[:])
		testing.expect(t, rec_s.err != nil)

		// Also with 1 valid row, when `scan` asks for out-of-range row 99 (skipped rows): must still reject corrupt dictionary.
		idx := [1]i8{0}
		rnodes := [1]Test_Field_Node{{length = 1}}
		rbufs := [2][]u8{nil, slice.to_bytes(idx[:])}
		one_ipc := build_custom_dict_ipc(true, fields[:], 0, false, 1, dnodes[:], dbufs[:], 1, rnodes[:], rbufs[:])
		defer delete(one_ipc)
		dem_skip, dserr := tape.demand_of({{tape.Index(99), tape.Name("s")}})
		testing.expect_value(t, dserr, nil)
		defer tape.destroy(&dem_skip)
		_, skip_err := arrow.scan(one_ipc, &dem_skip, .File)
		testing.expect(t, skip_err != nil)
	}
}

@(test)
arrow_decimal_parquet_int64_and_toml_underscore :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Scale-0 Decimal128(18, 0) with 2^53 + 1: Arrow write preserves Decimal128, Parquet write infers exact INT64.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"v":"9007199254740993"},{"v":"-9007199254740993"}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		flds := [1]arrow.Field{{name = "v", kind = .Decimal, dec_prec = 18, dec_scale = 0, bit_width = 128, nullable = false}}
		sch := arrow.Schema{fields = flds[:]}
		ipc, _, werr := arrow.write(&jdoc, .File, {}, {schema = &sch})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)

		adoc, berr := arrow.build(ipc, .File)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&adoc)

		// Arrow inferred rewrite keeps Decimal128.
		ipc2, _, werr2 := arrow.write(&adoc, .File)
		testing.expect_value(t, werr2, nil)
		defer delete(ipc2)
		ainfo, aierr := arrow.inspect(ipc2)
		testing.expect_value(t, aierr, nil)
		defer arrow.inspect_destroy(&ainfo)
		testing.expectf(t, strings.has_prefix(ainfo.columns[0].type_name, "decimal128("), "expected decimal128, got %q", ainfo.columns[0].type_name)

		// Parquet write must infer exact INT64 (not DOUBLE!) and preserve 2^53 + 1 bit-for-bit.
		pq, _, pwerr := parquet.write(&adoc)
		testing.expect_value(t, pwerr, nil)
		defer delete(pq)
		pinfo, pierr := parquet.inspect(pq)
		testing.expect_value(t, pierr, nil)
		defer parquet.inspect_destroy(&pinfo)
		testing.expect_value(t, pinfo.columns[0].phys_type, parquet.Physical_Type.Int64)

		pdoc, pberr := parquet.build(pq)
		testing.expect_value(t, pberr, nil)
		defer tape.destroy(&pdoc)
		pr := tape.Reader{doc = &pdoc}
		r0, _ := tape.element(pr, tape.ROOT, 0)
		v0, _ := tape.member(pr, r0, "v")
		n0, ok0 := tape.node_number(&pdoc, v0)
		testing.expect(t, ok0 && n0.kind == .Int && i64(n0.bits) == 9007199254740993)
		r1, _ := tape.element(pr, tape.ROOT, 1)
		v1, _ := tape.member(pr, r1, "v")
		n1, ok1 := tape.node_number(&pdoc, v1)
		testing.expect(t, ok1 && n1.kind == .Int && i64(n1.bits) == -9007199254740993)
	}

	// 2. TOML underscore number (`10_000`) written with explicit Arrow `.Decimal` schema must decode via `node_text`.
	{
		tdoc, terr := toml.build(transmute([]u8)string("v = 10_000\n"))
		testing.expect_value(t, terr, nil)
		defer tape.destroy(&tdoc)
		flds := [1]arrow.Field{{name = "v", kind = .Decimal, dec_prec = 10, dec_scale = 2, bit_width = 128, nullable = false}}
		sch := arrow.Schema{fields = flds[:]}
		ipc, _, werr := arrow.write(&tdoc, .File, {}, {schema = &sch})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)
		adoc, berr := arrow.build(ipc, .File)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&adoc)
		r := tape.Reader{doc = &adoc}
		row0, _ := tape.element(r, tape.ROOT, 0)
		vn, _ := tape.member(r, row0, "v")
		testing.expect_value(t, string(tape.span_bytes(&adoc, adoc.nodes[vn].lo, adoc.nodes[vn].n)), "10000.00")
	}
}
