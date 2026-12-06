package sheet

import "base:intrinsics"
import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:hash"
import "core:slice"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Freestanding ZIP reader and writer supporting STORE (0) and DEFLATE (8) entries,
// strict EOCD / central-directory / local-header / overlap validation, CRC32 verification,
// and bounded inflation against ZIP-bomb expansion attacks.

@(private) ZIP_SIG_LFH  :: u32(0x04034b50)
@(private) ZIP_SIG_CDFH :: u32(0x02014b50)
@(private) ZIP_SIG_EOCD :: u32(0x06054b50)

@(private) ZIP_METHOD_STORE   :: u16(0)
@(private) ZIP_METHOD_DEFLATE :: u16(8)

@(private)
Zip_Entry :: struct {
	name:         string,
	method:       u16,
	crc32:        u32,
	comp_size:    u32,
	uncomp_size:  u32,
	local_offset: u32,
	data_offset:  u32,
	data_end:     u32,
}

@(private)
Zip_Archive :: struct {
	src:       []u8,
	entries:   []Zip_Entry,
	allocator: runtime.Allocator,
}

@(private)
rd_u16le :: #force_inline proc "contextless" (b: []u8, off: int) -> u16 #no_bounds_check {
	return u16(intrinsics.unaligned_load((^u16le)(raw_data(b)[off:])))
}

@(private)
rd_u32le :: #force_inline proc "contextless" (b: []u8, off: int) -> u32 #no_bounds_check {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(b)[off:])))
}

@(private, require_results)
zip_open :: proc(src: []u8, budget: tape.Budget, allocator: runtime.Allocator) -> (z: Zip_Archive, err: tape.Error) {
	if len(src) < 22 {
		return {}, fault_at(0, .Truncated)
	}
	if u64(len(src)) > u64(max(u32)) {
		return {}, fault_at(0, .Bad_Zip)
	}

	// Locate End of Central Directory (EOCD) scanning backwards up to max 65535-byte comment.
	// Verify central directory bounds and signature before accepting an EOCD candidate so a
	// `PK\x05\x06` sequence inside a comment cannot shadow the real EOCD.
	min_pos := max(0, len(src) - 22 - 65535)
	eocd_pos := -1
	for p := len(src) - 22; p >= min_pos; p -= 1 {
		if rd_u32le(src, p) == ZIP_SIG_EOCD {
			comment_len := u64(rd_u16le(src, p + 20))
			if comment_len == u64(len(src) - p - 22) {
				cand_entries := rd_u16le(src, p + 10)
				cand_cd_size := rd_u32le(src, p + 12)
				cand_cd_off := rd_u32le(src, p + 16)
				if cand_entries != 0xFFFF && cand_cd_size != 0xFFFFFFFF && cand_cd_off != 0xFFFFFFFF &&
					u64(cand_cd_off) <= u64(p) && u64(cand_cd_size) <= u64(p) - u64(cand_cd_off) {
					if cand_entries == 0 || (u64(cand_cd_size) >= 46 && rd_u32le(src, int(cand_cd_off)) == ZIP_SIG_CDFH) {
						eocd_pos = p
						break
					}
				}
			}
		}
	}
	if eocd_pos < 0 {
		return {}, fault_at(0, .Bad_Zip)
	}

	disk_num := rd_u16le(src, eocd_pos + 4)
	cd_disk := rd_u16le(src, eocd_pos + 6)
	entries_disk := rd_u16le(src, eocd_pos + 8)
	entries_total := rd_u16le(src, eocd_pos + 10)
	cd_size := rd_u32le(src, eocd_pos + 12)
	cd_offset := rd_u32le(src, eocd_pos + 16)

	if disk_num != 0 || cd_disk != 0 || entries_disk != entries_total {
		return {}, fault_at(u64(eocd_pos), .Bad_Zip)
	}
	if entries_total == 0xFFFF || cd_size == 0xFFFFFFFF || cd_offset == 0xFFFFFFFF {
		return {}, fault_at(u64(eocd_pos), .Bad_Zip)
	}
	if u64(cd_offset) > u64(eocd_pos) || u64(cd_size) > u64(eocd_pos) - u64(cd_offset) {
		return {}, fault_at(u64(eocd_pos), .Bad_Zip)
	}
	n_entries := int(entries_total)
	if u64(n_entries) * 46 > u64(cd_size) {
		return {}, fault_at(u64(cd_offset), .Bad_Zip)
	}
	if budget.memory > 0 && u64(n_entries) * size_of(Zip_Entry) > budget.memory {
		return {}, tape.Exceeded{at = u64(cd_offset), kind = .Memory}
	}

	entries, aerr := make([]Zip_Entry, n_entries, allocator)
	if aerr != nil {
		return {}, aerr
	}
	defer if err != nil { delete(entries, allocator) }

	seen_names, snerr := make(map[string]struct{}, n_entries, allocator)
	if snerr != nil {
		return {}, snerr
	}
	defer delete(seen_names)

	cd_pos := u64(cd_offset)
	cd_end := u64(cd_offset) + u64(cd_size)
	for i in 0 ..< n_entries {
		if cd_end - cd_pos < 46 {
			return {}, fault_at(cd_pos, .Truncated)
		}
		cp := int(cd_pos)
		if rd_u32le(src, cp) != ZIP_SIG_CDFH {
			return {}, fault_at(cd_pos, .Bad_Zip)
		}
		flags := rd_u16le(src, cp + 8)
		method := rd_u16le(src, cp + 10)
		crc := rd_u32le(src, cp + 16)
		comp_size := rd_u32le(src, cp + 20)
		uncomp_size := rd_u32le(src, cp + 24)
		name_len := u64(rd_u16le(src, cp + 28))
		extra_len := u64(rd_u16le(src, cp + 30))
		comment_len := u64(rd_u16le(src, cp + 32))
		local_off := rd_u32le(src, cp + 42)

		// Reject encrypted entries and ZIP64 sentinel sizes.
		if flags & 1 != 0 {
			return {}, fault_at(cd_pos, .Unsupported_Method)
		}
		if comp_size == 0xFFFFFFFF || uncomp_size == 0xFFFFFFFF || local_off == 0xFFFFFFFF {
			return {}, fault_at(cd_pos, .Bad_Zip)
		}
		var_len := name_len + extra_len + comment_len
		if var_len > cd_end - cd_pos - 46 {
			return {}, fault_at(cd_pos, .Truncated)
		}
		name := string(src[cp + 46:][:int(name_len)])
		if name in seen_names {
			return {}, fault_at(cd_pos, .Bad_Zip)
		}
		seen_names[name] = {}

		// Validate matching Local File Header inside `[0, cd_offset)`.
		if u64(local_off) > u64(cd_offset) || u64(cd_offset) - u64(local_off) < 30 {
			return {}, fault_at(u64(local_off), .Bad_Zip)
		}
		lo := int(local_off)
		if rd_u32le(src, lo) != ZIP_SIG_LFH {
			return {}, fault_at(u64(lo), .Bad_Zip)
		}
		lfh_flags := rd_u16le(src, lo + 6)
		lfh_method := rd_u16le(src, lo + 8)
		lfh_name_len := u64(rd_u16le(src, lo + 26))
		lfh_extra_len := u64(rd_u16le(src, lo + 28))
		if lfh_flags & 1 != 0 || lfh_method != method || (lfh_flags & 8) != (flags & 8) {
			return {}, fault_at(u64(lo), .Bad_Zip)
		}
		data_off_u64 := u64(lo) + 30 + lfh_name_len + lfh_extra_len
		if data_off_u64 > u64(cd_offset) {
			return {}, fault_at(u64(lo), .Truncated)
		}
		if lfh_name_len != name_len || string(src[lo + 30:][:int(lfh_name_len)]) != name {
			return {}, fault_at(u64(lo), .Bad_Zip)
		}
		if u64(comp_size) > u64(cd_offset) - data_off_u64 {
			return {}, fault_at(u64(lo), .Truncated)
		}
		if method == ZIP_METHOD_STORE && comp_size != uncomp_size {
			return {}, fault_at(u64(lo), .Bad_Zip)
		}
		// When data descriptor flag (bit 3) is clear, verify LFH sizes/CRC match CD.
		if lfh_flags & 8 == 0 {
			lfh_crc := rd_u32le(src, lo + 14)
			lfh_comp := rd_u32le(src, lo + 18)
			lfh_uncomp := rd_u32le(src, lo + 22)
			if lfh_crc != crc || lfh_comp != comp_size || lfh_uncomp != uncomp_size {
				return {}, fault_at(u64(lo), .Bad_Zip)
			}
		}

		entries[i] = {
			name         = name,
			method       = method,
			crc32        = crc,
			comp_size    = comp_size,
			uncomp_size  = uncomp_size,
			local_offset = local_off,
			data_offset  = u32(data_off_u64),
			data_end     = u32(data_off_u64 + u64(comp_size)),
		}
		cd_pos += 46 + var_len
	}
	if cd_pos != cd_end {
		return {}, fault_at(cd_pos, .Bad_Zip)
	}

	// Reject overlapping local entry ranges (prevents overlapping-entry ZIP bombs/quines).
	if n_entries > 1 {
		Span :: struct { lo, hi: u32 }
		spans, serr := make([]Span, n_entries, allocator)
		if serr != nil {
			return {}, serr
		}
		defer delete(spans, allocator)
		for e, i in entries {
			spans[i] = {e.local_offset, e.data_end}
		}
		slice.sort_by(spans, proc(a, b: Span) -> bool {
			return a.lo < b.lo || (a.lo == b.lo && a.hi < b.hi)
		})
		for i in 1 ..< n_entries {
			if spans[i].lo < spans[i - 1].hi {
				return {}, fault_at(u64(spans[i].lo), .Bad_Zip)
			}
		}
	}

	return {src = src, entries = entries, allocator = allocator}, nil
}

@(private)
zip_destroy :: proc(z: ^Zip_Archive) {
	if z == nil {
		return
	}
	delete(z.entries, z.allocator)
	z^ = {}
}

@(private)
zip_find :: proc "contextless" (z: ^Zip_Archive, name: string) -> (^Zip_Entry, bool) {
	for &e in z.entries {
		if e.name == name {
			return &e, true
		}
	}
	return nil, false
}

// Extracts `entry` into caller-provided `dst` (or returns a borrowed slice when STORE) with
// strict size, budget, and CRC32 verification.
@(private, require_results)
zip_extract :: proc(
	z: ^Zip_Archive,
	entry: ^Zip_Entry,
	dst: ^[dynamic]u8,
	budget: tape.Budget,
	inflated_total: ^u64,
	allocator: runtime.Allocator,
) -> (data: []u8, err: tape.Error) {
	clear(dst)
	if entry.method != ZIP_METHOD_STORE && entry.method != ZIP_METHOD_DEFLATE {
		return nil, fault_at(u64(entry.local_offset), .Unsupported_Method)
	}

	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if u64(entry.uncomp_size) > mem_limit || inflated_total^ > mem_limit - u64(entry.uncomp_size) {
		return nil, tape.Exceeded{at = u64(entry.local_offset), kind = .Memory}
	}
	if budget.expansion > 0 {
		if u64(entry.uncomp_size) > budget.expansion || inflated_total^ > budget.expansion - u64(entry.uncomp_size) {
			return nil, tape.Exceeded{at = u64(entry.local_offset), kind = .Expansion}
		}
	}

	comp := z.src[entry.data_offset:entry.data_end]
	if entry.method == ZIP_METHOD_STORE {
		if len(comp) != int(entry.uncomp_size) {
			return nil, fault_at(u64(entry.local_offset), .Truncated)
		}
		if hash.crc32(comp) != entry.crc32 {
			return nil, fault_at(u64(entry.local_offset), .Bad_Crc)
		}
		inflated_total^ += u64(len(comp))
		return comp, nil
	}

	// DEFLATE (method 8).
	if u64(entry.uncomp_size) > u64(max(int)) {
		return nil, tape.Exceeded{at = u64(entry.local_offset), kind = .Memory}
	}
	expected := int(entry.uncomp_size)
	// Never pass 0 as `max_output_size` because 0 means unlimited in `core:compress`.
	cap_out := max(expected, 1)
	copts := compress.Options{
		max_output_size = cap_out,
	}
	if budget.memory > 0 {
		rem := mem_limit - inflated_total^
		copts.max_memory = int(min(max(rem, u64(cap_out)), u64(max(int))))
	}

	inp := comp
	zctx := compress.init_context_from_slice(&inp, output = dst)
	derr := deflate.decompress_raw_from_context(&zctx, expected_output_size = expected, options = copts, allocator = allocator)
	if derr != nil {
		clear(dst)
		if ge, is_ge := derr.(compress.General_Error); is_ge {
			#partial switch ge {
			case .Output_Too_Short, .Memory_Limit_Exceeded:
				return nil, tape.Exceeded{at = u64(entry.local_offset), kind = .Memory}
			case .Stream_Too_Short:
				return nil, fault_at(u64(entry.local_offset), .Truncated)
			}
		}
		if ae, is_ae := derr.(runtime.Allocator_Error); is_ae {
			return nil, ae
		}
		return nil, fault_at(u64(entry.local_offset), .Bad_Zip)
	}
	if len(dst) != expected {
		clear(dst)
		return nil, fault_at(u64(entry.local_offset), .Bad_Zip)
	}
	if hash.crc32(dst[:]) != entry.crc32 {
		clear(dst)
		return nil, fault_at(u64(entry.local_offset), .Bad_Crc)
	}
	inflated_total^ += u64(len(dst))
	return dst[:], nil
}

// ============================================================================
// Freestanding ZIP Writer
// ============================================================================

@(private)
Zip_Write_Rec :: struct {
	name:         string,
	method:       u16,
	crc32:        u32,
	comp_size:    u32,
	uncomp_size:  u32,
	local_offset: u32,
}

@(private)
Zip_Writer :: struct {
	out:       ^ops_write.Out,
	offset:    u64,
	records:   [dynamic]Zip_Write_Rec,
	comp_buf:  [dynamic]u8,
	allocator: runtime.Allocator,
}

@(private)
zip_writer_init :: proc(zw: ^Zip_Writer, out: ^ops_write.Out, allocator: runtime.Allocator) {
	zw^ = {
		out       = out,
		records   = make([dynamic]Zip_Write_Rec, allocator),
		comp_buf  = make([dynamic]u8, allocator),
		allocator = allocator,
	}
}

@(private)
zip_writer_destroy :: proc(zw: ^Zip_Writer) {
	if zw == nil {
		return
	}
	delete(zw.records)
	delete(zw.comp_buf)
	zw^ = {}
}

@(private, require_results)
zip_writer_add :: proc(zw: ^Zip_Writer, name: string, payload: []u8, compress_entry: bool) -> ops_write.Error {
	if len(zw.records) >= 0xFFFF || len(name) > int(max(u16)) || u64(len(payload)) >= 0xFFFFFFFF || zw.offset >= 0xFFFFFFFF {
		return ops_write.Refused{0, .No_Spelling}
	}
	crc := hash.crc32(payload)
	method := ZIP_METHOD_STORE
	body := payload

	if compress_entry && len(payload) >= 64 {
		clear(&zw.comp_buf)
		cerr := deflate.compress_raw_to_dynamic(&zw.comp_buf, payload, level = .Default, allocator = zw.allocator)
		if cerr == nil && len(zw.comp_buf) < len(payload) && u64(len(zw.comp_buf)) < 0xFFFFFFFF {
			method = ZIP_METHOD_DEFLATE
			body = zw.comp_buf[:]
		} else if ae, is_ae := cerr.(runtime.Allocator_Error); is_ae {
			return ae
		}
	}

	local_off := u32(zw.offset)
	// Local File Header (30 bytes + name).
	hdr: [30]u8
	intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(ZIP_SIG_LFH))
	intrinsics.unaligned_store((^u16le)(&hdr[4]), u16le(20)) // version needed: 2.0
	intrinsics.unaligned_store((^u16le)(&hdr[6]), u16le(0))  // flags
	intrinsics.unaligned_store((^u16le)(&hdr[8]), u16le(method))
	intrinsics.unaligned_store((^u16le)(&hdr[10]), u16le(0)) // mod time
	intrinsics.unaligned_store((^u16le)(&hdr[12]), u16le(0)) // mod date
	intrinsics.unaligned_store((^u32le)(&hdr[14]), u32le(crc))
	intrinsics.unaligned_store((^u32le)(&hdr[18]), u32le(u32(len(body))))
	intrinsics.unaligned_store((^u32le)(&hdr[22]), u32le(u32(len(payload))))
	intrinsics.unaligned_store((^u16le)(&hdr[26]), u16le(u16(len(name))))
	intrinsics.unaligned_store((^u16le)(&hdr[28]), u16le(0)) // extra len

	ops_write.put(zw.out, hdr[:])
	ops_write.put(zw.out, transmute([]u8)name)
	ops_write.put(zw.out, body)
	if zw.out.err != nil {
		return zw.out.err
	}

	zw.offset += 30 + u64(len(name)) + u64(len(body))
	if _, aerr := append(&zw.records, Zip_Write_Rec{
		name         = name,
		method       = method,
		crc32        = crc,
		comp_size    = u32(len(body)),
		uncomp_size  = u32(len(payload)),
		local_offset = local_off,
	}); aerr != nil {
		return aerr
	}
	return nil
}

@(private, require_results)
zip_writer_finish :: proc(zw: ^Zip_Writer) -> ops_write.Error {
	if len(zw.records) >= 0xFFFF || zw.offset >= 0xFFFFFFFF {
		return ops_write.Refused{0, .No_Spelling}
	}
	cd_start := zw.offset
	for rec in zw.records {
		hdr: [46]u8
		intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(ZIP_SIG_CDFH))
		intrinsics.unaligned_store((^u16le)(&hdr[4]), u16le(20)) // version made by
		intrinsics.unaligned_store((^u16le)(&hdr[6]), u16le(20)) // version needed
		intrinsics.unaligned_store((^u16le)(&hdr[8]), u16le(0))  // flags
		intrinsics.unaligned_store((^u16le)(&hdr[10]), u16le(rec.method))
		intrinsics.unaligned_store((^u16le)(&hdr[12]), u16le(0)) // mod time
		intrinsics.unaligned_store((^u16le)(&hdr[14]), u16le(0)) // mod date
		intrinsics.unaligned_store((^u32le)(&hdr[16]), u32le(rec.crc32))
		intrinsics.unaligned_store((^u32le)(&hdr[20]), u32le(rec.comp_size))
		intrinsics.unaligned_store((^u32le)(&hdr[24]), u32le(rec.uncomp_size))
		intrinsics.unaligned_store((^u16le)(&hdr[28]), u16le(u16(len(rec.name))))
		intrinsics.unaligned_store((^u16le)(&hdr[30]), u16le(0)) // extra len
		intrinsics.unaligned_store((^u16le)(&hdr[32]), u16le(0)) // comment len
		intrinsics.unaligned_store((^u16le)(&hdr[34]), u16le(0)) // disk start
		intrinsics.unaligned_store((^u16le)(&hdr[36]), u16le(0)) // internal attr
		intrinsics.unaligned_store((^u32le)(&hdr[38]), u32le(0)) // external attr
		intrinsics.unaligned_store((^u32le)(&hdr[42]), u32le(rec.local_offset))

		ops_write.put(zw.out, hdr[:])
		ops_write.put(zw.out, transmute([]u8)rec.name)
		if zw.out.err != nil {
			return zw.out.err
		}
		zw.offset += 46 + u64(len(rec.name))
	}
	cd_size := zw.offset - cd_start
	if cd_size >= 0xFFFFFFFF {
		return ops_write.Refused{0, .No_Spelling}
	}

	eocd: [22]u8
	intrinsics.unaligned_store((^u32le)(&eocd[0]), u32le(ZIP_SIG_EOCD))
	intrinsics.unaligned_store((^u16le)(&eocd[4]), u16le(0))
	intrinsics.unaligned_store((^u16le)(&eocd[6]), u16le(0))
	intrinsics.unaligned_store((^u16le)(&eocd[8]), u16le(u16(len(zw.records))))
	intrinsics.unaligned_store((^u16le)(&eocd[10]), u16le(u16(len(zw.records))))
	intrinsics.unaligned_store((^u32le)(&eocd[12]), u32le(u32(cd_size)))
	intrinsics.unaligned_store((^u32le)(&eocd[16]), u32le(u32(cd_start)))
	intrinsics.unaligned_store((^u16le)(&eocd[20]), u16le(0))
	ops_write.put(zw.out, eocd[:])
	return zw.out.err
}
