package sheet

import "base:intrinsics"
import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:hash"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// ZIP / ZIP64 reader and writer for STORE (0) and DEFLATE (8) entries, with EOCD/EOCD64,
// central-directory, local-header, and overlap validation, CRC32 verification, bounded inflation,
// and raw-compressed entry passthrough copy for surgical archive patching.

@(private = "file") ZIP_SIG_LFH    :: u32(0x04034b50)
@(private = "file") ZIP_SIG_CDFH   :: u32(0x02014b50)
@(private = "file") ZIP_SIG_EOCD   :: u32(0x06054b50)
@(private = "file") ZIP_SIG_EOCD64 :: u32(0x06064b50)
@(private = "file") ZIP_SIG_LOC64  :: u32(0x07064b50)

@(private = "file") ZIP_EXTRA_ZIP64 :: u16(0x0001)

@(private = "file") ZIP_FLAG_ENCRYPTED :: u16(1 << 0)
@(private = "file") ZIP_FLAG_DATA_DESC :: u16(1 << 3)
@(private = "file") ZIP_FLAG_UTF8      :: u16(1 << 11)

@(private) ZIP_METHOD_STORE   :: u16(0)
@(private) ZIP_METHOD_DEFLATE :: u16(8)

@(private)
Zip_Entry :: struct {
	name:            string,
	comment:         string,
	cd_extra:        []u8,
	lfh_extra:       []u8,
	version_made_by: u16,
	version_needed:  u16,
	flags:           u16,
	method:          u16,
	mod_time:        u16,
	mod_date:        u16,
	crc32:           u32,
	internal_attrs:  u16,
	external_attrs:  u32,
	comp_size:       u64,
	uncomp_size:     u64,
	local_offset:    u64,
	data_offset:     u64,
	data_end:        u64,
}

@(private)
Zip_Archive :: struct {
	src:       []u8,
	entries:   []Zip_Entry,
	comment:   string,
	is_zip64:  bool,
	allocator: runtime.Allocator,
}

@(private = "file")
rd_u16le :: #force_inline proc "contextless" (b: []u8, off: int) -> u16 #no_bounds_check {
	return u16(intrinsics.unaligned_load((^u16le)(raw_data(b)[off:])))
}

@(private = "file")
rd_u32le :: #force_inline proc "contextless" (b: []u8, off: int) -> u32 #no_bounds_check {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(b)[off:])))
}

@(private = "file")
rd_u64le :: #force_inline proc "contextless" (b: []u8, off: int) -> u64 #no_bounds_check {
	return kernel.load8(raw_data(b)[off:])
}

@(private = "file")
wr_u16le :: #force_inline proc "contextless" (b: []u8, off: int, v: u16) #no_bounds_check {
	intrinsics.unaligned_store((^u16le)(raw_data(b)[off:]), u16le(v))
}

@(private = "file")
wr_u32le :: #force_inline proc "contextless" (b: []u8, off: int, v: u32) #no_bounds_check {
	intrinsics.unaligned_store((^u32le)(raw_data(b)[off:]), u32le(v))
}

@(private = "file")
wr_u64le :: #force_inline proc "contextless" (b: []u8, off: int, v: u64) #no_bounds_check {
	intrinsics.unaligned_store((^u64le)(raw_data(b)[off:]), u64le(v))
}

// Parses a ZIP64 extended information extra field (`0x0001`) from a Central Directory header.
@(private = "file")
zip_parse_cd_zip64_extra :: proc "contextless" (
	extra: []u8,
	need_uncomp, need_comp, need_off, need_disk: bool,
	uncomp, comp, local_off: ^u64,
	disk_start: ^u32,
) -> bool {
	need_bytes := (8 if need_uncomp else 0) + (8 if need_comp else 0) + (8 if need_off else 0) + (4 if need_disk else 0)
	pos := 0
	for pos + 4 <= len(extra) {
		id := rd_u16le(extra, pos)
		sz := int(rd_u16le(extra, pos + 2))
		pos += 4
		if sz > len(extra) - pos {
			return false
		}
		if id == ZIP_EXTRA_ZIP64 {
			if sz < need_bytes {
				return false
			}
			cur := pos
			if need_uncomp {
				uncomp^ = rd_u64le(extra, cur)
				cur += 8
			}
			if need_comp {
				comp^ = rd_u64le(extra, cur)
				cur += 8
			}
			if need_off {
				local_off^ = rd_u64le(extra, cur)
				cur += 8
			}
			if need_disk {
				disk_start^ = rd_u32le(extra, cur)
			}
			return true
		}
		pos += sz
	}
	return false
}

// Parses a ZIP64 extended information extra field (`0x0001`) from a Local File Header.
@(private = "file")
zip_parse_lfh_zip64_extra :: proc "contextless" (
	extra: []u8,
	need_uncomp, need_comp: bool,
	uncomp, comp: ^u64,
) -> bool {
	pos := 0
	for pos + 4 <= len(extra) {
		id := rd_u16le(extra, pos)
		sz := int(rd_u16le(extra, pos + 2))
		pos += 4
		if sz > len(extra) - pos {
			return false
		}
		if id == ZIP_EXTRA_ZIP64 {
			// Per APPNOTE 4.5.3, LFH ZIP64 extra holds both uncomp and comp (16 B) when present.
			// Some producers emit only the single sentinel field (8 B); accept both.
			if sz >= 16 {
				u := rd_u64le(extra, pos)
				c := rd_u64le(extra, pos + 8)
				if need_uncomp { uncomp^ = u } else if u != uncomp^ { return false }
				if need_comp { comp^ = c } else if c != comp^ { return false }
				return true
			}
			if need_uncomp && !need_comp && sz >= 8 {
				uncomp^ = rd_u64le(extra, pos)
				return true
			}
			if !need_uncomp && need_comp && sz >= 8 {
				comp^ = rd_u64le(extra, pos)
				return true
			}
			return false
		}
		pos += sz
	}
	return false
}

// Copies all well-formed extra-field subfields except ZIP64 (`0x0001`) into `dst`.
@(private = "file", require_results)
zip_append_non_zip64_extra :: proc(dst: ^[dynamic]u8, extra: []u8) -> runtime.Allocator_Error {
	pos := 0
	for pos + 4 <= len(extra) {
		id := rd_u16le(extra, pos)
		sz := int(rd_u16le(extra, pos + 2))
		if sz > len(extra) - pos - 4 {
			break
		}
		if id != ZIP_EXTRA_ZIP64 {
			append(dst, ..extra[pos:pos + 4 + sz]) or_return
		}
		pos += 4 + sz
	}
	return nil
}

@(private = "file")
has_non_ascii :: proc "contextless" (s: string) -> bool {
	for c in transmute([]u8)s {
		if c >= 0x80 {
			return true
		}
	}
	return false
}

@(private, require_results)
zip_open :: proc(
	src: []u8,
	budget: tape.Budget,
	allocator: runtime.Allocator,
	steps: ^u64 = nil,
) -> (z: Zip_Archive, err: tape.Error) {
	if len(src) >= 8 &&
	   src[0] == 0xD0 && src[1] == 0xCF && src[2] == 0x11 && src[3] == 0xE0 &&
	   src[4] == 0xA1 && src[5] == 0xB1 && src[6] == 0x1A && src[7] == 0xE1 {
		return {}, fault_at(0, .Encrypted_Or_Legacy)
	}
	if len(src) < 22 {
		return {}, fault_at(0, .Truncated)
	}

	// Locate End of Central Directory (EOCD) scanning backwards up to max 65535-byte comment.
	// Verify disk counts, ZIP64 locator/EOCD64 (when sentinels are present), central directory
	// bounds, and signature before accepting an EOCD candidate so a `PK\x05\x06` sequence inside
	// a comment cannot shadow the real EOCD.
	min_pos := max(0, len(src) - 22 - 65535)
	eocd_pos := -1
	entries_total := u64(0)
	cd_size := u64(0)
	cd_offset := u64(0)
	cd_limit := u64(0)
	is_zip64 := false

	for p := len(src) - 22; p >= min_pos; p -= 1 {
		if rd_u32le(src, p) != ZIP_SIG_EOCD {
			continue
		}
		comment_len := u64(rd_u16le(src, p + 20))
		if comment_len != u64(len(src) - p - 22) {
			continue
		}
		disk_num := rd_u16le(src, p + 4)
		cd_disk := rd_u16le(src, p + 6)
		entries_disk := rd_u16le(src, p + 8)
		cand_entries := rd_u16le(src, p + 10)
		cand_cd_size := rd_u32le(src, p + 12)
		cand_cd_off := rd_u32le(src, p + 16)

		has_sentinel := disk_num == 0xFFFF || cd_disk == 0xFFFF ||
			entries_disk == 0xFFFF || cand_entries == 0xFFFF ||
			cand_cd_size == 0xFFFFFFFF || cand_cd_off == 0xFFFFFFFF

		if has_sentinel {
			// ZIP64 EOCD Locator must sit immediately before EOCD (20 bytes).
			if p < 20 || rd_u32le(src, p - 20) != ZIP_SIG_LOC64 {
				continue
			}
			loc_cd_disk := rd_u32le(src, p - 20 + 4)
			eocd64_off := rd_u64le(src, p - 20 + 8)
			total_disks := rd_u32le(src, p - 20 + 16)
			if loc_cd_disk != 0 || total_disks > 1 {
				continue
			}
			loc_pos := u64(p - 20)
			if eocd64_off > loc_pos || loc_pos - eocd64_off < 56 {
				continue
			}
			e64 := int(eocd64_off)
			if rd_u32le(src, e64) != ZIP_SIG_EOCD64 {
				continue
			}
			rec_size := rd_u64le(src, e64 + 4)
			if rec_size < 44 || rec_size > loc_pos - eocd64_off - 12 {
				continue
			}
			disk64 := rd_u32le(src, e64 + 16)
			cd_disk64 := rd_u32le(src, e64 + 20)
			entries_disk64 := rd_u64le(src, e64 + 24)
			entries_tot64 := rd_u64le(src, e64 + 32)
			cd_size64 := rd_u64le(src, e64 + 40)
			cd_off64 := rd_u64le(src, e64 + 48)
			if disk64 != 0 || cd_disk64 != 0 || entries_disk64 != entries_tot64 {
				continue
			}
			if cd_off64 <= eocd64_off && cd_size64 <= eocd64_off - cd_off64 {
				if entries_tot64 == 0 || (cd_size64 >= 46 && rd_u32le(src, int(cd_off64)) == ZIP_SIG_CDFH) {
					eocd_pos = p
					entries_total = entries_tot64
					cd_size = cd_size64
					cd_offset = cd_off64
					cd_limit = eocd64_off
					is_zip64 = true
					break
				}
			}
			continue
		}

		if disk_num != 0 || cd_disk != 0 || entries_disk != cand_entries {
			continue
		}
		if u64(cand_cd_off) <= u64(p) && u64(cand_cd_size) <= u64(p) - u64(cand_cd_off) {
			if cand_entries == 0 || (u64(cand_cd_size) >= 46 && rd_u32le(src, int(cand_cd_off)) == ZIP_SIG_CDFH) {
				eocd_pos = p
				entries_total = u64(cand_entries)
				cd_size = u64(cand_cd_size)
				cd_offset = u64(cand_cd_off)
				cd_limit = u64(p)
				// Detect non-sentinel ZIP64 archives (producers that emit EOCD64 unconditionally).
				if p >= 20 && rd_u32le(src, p - 20) == ZIP_SIG_LOC64 {
					eocd64_off := rd_u64le(src, p - 20 + 8)
					if eocd64_off <= u64(p - 20) && u64(p - 20) - eocd64_off >= 56 && rd_u32le(src, int(eocd64_off)) == ZIP_SIG_EOCD64 {
						is_zip64 = true
					}
				}
				break
			}
		}
	}
	if eocd_pos < 0 {
		return {}, fault_at(0, .Bad_Zip)
	}
	_ = cd_limit

	if entries_total > cd_size / 46 || entries_total > u64(max(int)) {
		return {}, fault_at(cd_offset, .Bad_Zip)
	}
	n_entries := int(entries_total)
	if budget.memory > 0 && entries_total > budget.memory / size_of(Zip_Entry) {
		return {}, tape.Exceeded{at = cd_offset, kind = .Memory}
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

	cd_pos := cd_offset
	cd_end := cd_offset + cd_size
	for i in 0 ..< n_entries {
		if steps != nil && budget.steps > 0 {
			bump_steps(steps, budget.steps) or_return
		}
		if cd_end - cd_pos < 46 {
			return {}, fault_at(cd_pos, .Truncated)
		}
		cp := int(cd_pos)
		if rd_u32le(src, cp) != ZIP_SIG_CDFH {
			return {}, fault_at(cd_pos, .Bad_Zip)
		}
		ver_made := rd_u16le(src, cp + 4)
		ver_need := rd_u16le(src, cp + 6)
		flags := rd_u16le(src, cp + 8)
		method := rd_u16le(src, cp + 10)
		mod_time := rd_u16le(src, cp + 12)
		mod_date := rd_u16le(src, cp + 14)
		crc := rd_u32le(src, cp + 16)
		comp32 := rd_u32le(src, cp + 20)
		uncomp32 := rd_u32le(src, cp + 24)
		name_len := u64(rd_u16le(src, cp + 28))
		extra_len := u64(rd_u16le(src, cp + 30))
		comment_len := u64(rd_u16le(src, cp + 32))
		disk_start16 := rd_u16le(src, cp + 34)
		int_attrs := rd_u16le(src, cp + 36)
		ext_attrs := rd_u32le(src, cp + 38)
		local_off32 := rd_u32le(src, cp + 42)

		// Reject encrypted entries.
		if flags & ZIP_FLAG_ENCRYPTED != 0 {
			return {}, fault_at(cd_pos, .Unsupported_Method)
		}
		var_len := name_len + extra_len + comment_len
		if var_len > cd_end - cd_pos - 46 {
			return {}, fault_at(cd_pos, .Truncated)
		}
		name_off := cp + 46
		extra_off := name_off + int(name_len)
		comment_off := extra_off + int(extra_len)
		name := string(src[name_off:extra_off])
		cd_extra := src[extra_off:comment_off]
		entry_comment := string(src[comment_off:comment_off + int(comment_len)])

		comp_size := u64(comp32)
		uncomp_size := u64(uncomp32)
		local_off := u64(local_off32)
		disk_start := u32(disk_start16)

		need_uncomp := uncomp32 == 0xFFFFFFFF
		need_comp := comp32 == 0xFFFFFFFF
		need_off := local_off32 == 0xFFFFFFFF
		need_disk := disk_start16 == 0xFFFF
		if need_uncomp || need_comp || need_off || need_disk {
			if !zip_parse_cd_zip64_extra(cd_extra, need_uncomp, need_comp, need_off, need_disk, &uncomp_size, &comp_size, &local_off, &disk_start) {
				return {}, fault_at(cd_pos, .Bad_Zip)
			}
			is_zip64 = true
		}
		if disk_start != 0 {
			return {}, fault_at(cd_pos, .Bad_Zip)
		}

		if name in seen_names {
			return {}, fault_at(cd_pos, .Bad_Zip)
		}
		seen_names[name] = {}

		// Validate matching Local File Header inside `[0, cd_offset)`.
		if local_off > cd_offset || cd_offset - local_off < 30 {
			return {}, fault_at(local_off, .Bad_Zip)
		}
		lo := int(local_off)
		if rd_u32le(src, lo) != ZIP_SIG_LFH {
			return {}, fault_at(local_off, .Bad_Zip)
		}
		lfh_flags := rd_u16le(src, lo + 6)
		lfh_method := rd_u16le(src, lo + 8)
		lfh_name_len := u64(rd_u16le(src, lo + 26))
		lfh_extra_len := u64(rd_u16le(src, lo + 28))
		if lfh_flags & ZIP_FLAG_ENCRYPTED != 0 || lfh_method != method || (lfh_flags & ZIP_FLAG_DATA_DESC) != (flags & ZIP_FLAG_DATA_DESC) {
			return {}, fault_at(local_off, .Bad_Zip)
		}
		data_off_u64 := local_off + 30 + lfh_name_len + lfh_extra_len
		if data_off_u64 > cd_offset {
			return {}, fault_at(local_off, .Truncated)
		}
		if lfh_name_len != name_len || string(src[lo + 30:][:int(lfh_name_len)]) != name {
			return {}, fault_at(local_off, .Bad_Zip)
		}
		lfh_extra_off := lo + 30 + int(lfh_name_len)
		lfh_extra := src[lfh_extra_off:lfh_extra_off + int(lfh_extra_len)]
		if comp_size > cd_offset - data_off_u64 {
			return {}, fault_at(local_off, .Truncated)
		}
		if method == ZIP_METHOD_STORE && comp_size != uncomp_size {
			return {}, fault_at(local_off, .Bad_Zip)
		}
		// When data descriptor flag (bit 3) is clear, verify LFH sizes/CRC match CD.
		if lfh_flags & ZIP_FLAG_DATA_DESC == 0 {
			lfh_crc := rd_u32le(src, lo + 14)
			lfh_comp32 := rd_u32le(src, lo + 18)
			lfh_uncomp32 := rd_u32le(src, lo + 22)
			lfh_comp := u64(lfh_comp32)
			lfh_uncomp := u64(lfh_uncomp32)
			if lfh_comp32 == 0xFFFFFFFF || lfh_uncomp32 == 0xFFFFFFFF {
				if !zip_parse_lfh_zip64_extra(lfh_extra, lfh_uncomp32 == 0xFFFFFFFF, lfh_comp32 == 0xFFFFFFFF, &lfh_uncomp, &lfh_comp) {
					return {}, fault_at(local_off, .Bad_Zip)
				}
			}
			if lfh_crc != crc || lfh_comp != comp_size || lfh_uncomp != uncomp_size {
				return {}, fault_at(local_off, .Bad_Zip)
			}
		}

		entries[i] = {
			name            = name,
			comment         = entry_comment,
			cd_extra        = cd_extra,
			lfh_extra       = lfh_extra,
			version_made_by = ver_made,
			version_needed  = ver_need,
			flags           = flags,
			method          = method,
			mod_time        = mod_time,
			mod_date        = mod_date,
			crc32           = crc,
			internal_attrs  = int_attrs,
			external_attrs  = ext_attrs,
			comp_size       = comp_size,
			uncomp_size     = uncomp_size,
			local_offset    = local_off,
			data_offset     = data_off_u64,
			data_end        = data_off_u64 + comp_size,
		}
		cd_pos += 46 + var_len
	}
	if cd_pos != cd_end {
		return {}, fault_at(cd_pos, .Bad_Zip)
	}

	// Reject overlapping local entry ranges (prevents overlapping-entry ZIP bombs/quines).
	if n_entries > 1 {
		Span :: struct { lo, hi: u64 }
		spans, serr := make([]Span, n_entries, allocator)
		if serr != nil {
			return {}, serr
		}
		defer delete(spans, allocator)
		for e, i in entries {
			spans[i] = {e.local_offset, e.data_end}
		}
		base_sort.by(spans, proc(a, b: Span) -> bool {
			return a.lo < b.lo || (a.lo == b.lo && a.hi < b.hi)
		})
		for i in 1 ..< n_entries {
			if spans[i].lo < spans[i - 1].hi {
				return {}, fault_at(spans[i].lo, .Bad_Zip)
			}
		}
	}

	archive_comment := string(src[eocd_pos + 22:])
	return {src = src, entries = entries, comment = archive_comment, is_zip64 = is_zip64, allocator = allocator}, nil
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

// Extracts `entry` into `dst` (or returns a borrowed slice when STORE), checking size, budget, and CRC32.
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
		return nil, fault_at(entry.local_offset, .Unsupported_Method)
	}

	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if entry.uncomp_size > mem_limit || inflated_total^ > mem_limit - entry.uncomp_size {
		return nil, tape.Exceeded{at = entry.local_offset, kind = .Memory}
	}
	if budget.expansion > 0 {
		if entry.uncomp_size > budget.expansion || inflated_total^ > budget.expansion - entry.uncomp_size {
			return nil, tape.Exceeded{at = entry.local_offset, kind = .Expansion}
		}
	}

	comp := z.src[entry.data_offset:entry.data_end]
	if entry.method == ZIP_METHOD_STORE {
		if u64(len(comp)) != entry.uncomp_size {
			return nil, fault_at(entry.local_offset, .Truncated)
		}
		if hash.crc32(comp) != entry.crc32 {
			return nil, fault_at(entry.local_offset, .Bad_Crc)
		}
		inflated_total^ += u64(len(comp))
		return comp, nil
	}

	// DEFLATE (method 8).
	if entry.uncomp_size > u64(max(int)) {
		return nil, tape.Exceeded{at = entry.local_offset, kind = .Memory}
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
				return nil, tape.Exceeded{at = entry.local_offset, kind = .Memory}
			case .Stream_Too_Short:
				return nil, fault_at(entry.local_offset, .Truncated)
			}
		}
		if ae, is_ae := derr.(runtime.Allocator_Error); is_ae {
			return nil, ae
		}
		return nil, fault_at(entry.local_offset, .Bad_Zip)
	}
	if len(dst) != expected {
		clear(dst)
		return nil, fault_at(entry.local_offset, .Bad_Zip)
	}
	if hash.crc32(dst[:]) != entry.crc32 {
		clear(dst)
		return nil, fault_at(entry.local_offset, .Bad_Crc)
	}
	inflated_total^ += u64(len(dst))
	return dst[:], nil
}

@(private = "file")
Zip_Write_Rec :: struct {
	name:            string,
	comment:         string,
	cd_extra:        []u8,
	version_made_by: u16,
	version_needed:  u16,
	flags:           u16,
	method:          u16,
	mod_time:        u16,
	mod_date:        u16,
	crc32:           u32,
	internal_attrs:  u16,
	external_attrs:  u32,
	comp_size:       u64,
	uncomp_size:     u64,
	local_offset:    u64,
}

@(private)
Zip_Writer :: struct {
	out:         ^ops_write.Out,
	offset:      u64,
	records:     [dynamic]Zip_Write_Rec,
	comp_buf:    [dynamic]u8,
	extra_buf:   [dynamic]u8,
	force_zip64: bool,
	allocator:   runtime.Allocator,
}

@(private)
zip_writer_init :: proc(zw: ^Zip_Writer, out: ^ops_write.Out, allocator: runtime.Allocator) {
	zw^ = {
		out       = out,
		records   = make([dynamic]Zip_Write_Rec, allocator),
		comp_buf  = make([dynamic]u8, allocator),
		extra_buf = make([dynamic]u8, allocator),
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
	delete(zw.extra_buf)
	zw^ = {}
}

@(private = "file", require_results)
zip_writer_emit_local :: proc(
	zw: ^Zip_Writer,
	name: string,
	raw_body: []u8,
	uncomp_size: u64,
	crc: u32,
	method: u16,
	flags: u16,
	version_made_by: u16,
	version_needed: u16,
	mod_time: u16,
	mod_date: u16,
	internal_attrs: u16,
	external_attrs: u32,
	lfh_extra_src: []u8,
	cd_extra_src: []u8,
	comment: string,
) -> ops_write.Error {
	if len(name) > int(max(u16)) || len(comment) > int(max(u16)) {
		return ops_write.Refused{0, .No_Spelling}
	}
	comp_size := u64(len(raw_body))
	local_off := zw.offset

	clear(&zw.extra_buf)
	if len(lfh_extra_src) > 0 {
		zip_append_non_zip64_extra(&zw.extra_buf, lfh_extra_src) or_return
	}
	lfh_z64 := comp_size >= 0xFFFFFFFF || uncomp_size >= 0xFFFFFFFF || zw.force_zip64
	if lfh_z64 {
		z64_blk: [20]u8
		wr_u16le(z64_blk[:], 0, ZIP_EXTRA_ZIP64)
		wr_u16le(z64_blk[:], 2, 16)
		wr_u64le(z64_blk[:], 4, uncomp_size)
		wr_u64le(z64_blk[:], 12, comp_size)
		append(&zw.extra_buf, ..z64_blk[:]) or_return
	}
	if len(zw.extra_buf) > int(max(u16)) {
		return ops_write.Refused{0, .No_Spelling}
	}

	ver_need := max(version_needed, u16(20))
	if lfh_z64 || local_off >= 0xFFFFFFFF {
		ver_need = max(ver_need, u16(45))
	}

	hdr: [30]u8
	wr_u32le(hdr[:], 0, ZIP_SIG_LFH)
	wr_u16le(hdr[:], 4, ver_need)
	wr_u16le(hdr[:], 6, flags)
	wr_u16le(hdr[:], 8, method)
	wr_u16le(hdr[:], 10, mod_time)
	wr_u16le(hdr[:], 12, mod_date)
	wr_u32le(hdr[:], 14, crc)
	wr_u32le(hdr[:], 18, 0xFFFFFFFF if lfh_z64 else u32(comp_size))
	wr_u32le(hdr[:], 22, 0xFFFFFFFF if lfh_z64 else u32(uncomp_size))
	wr_u16le(hdr[:], 26, u16(len(name)))
	wr_u16le(hdr[:], 28, u16(len(zw.extra_buf)))

	ops_write.put(zw.out, hdr[:])
	ops_write.put(zw.out, transmute([]u8)name)
	if len(zw.extra_buf) > 0 {
		ops_write.put(zw.out, zw.extra_buf[:])
	}
	ops_write.put(zw.out, raw_body)
	if zw.out.err != nil {
		return zw.out.err
	}

	zw.offset += 30 + u64(len(name)) + u64(len(zw.extra_buf)) + comp_size
	if _, aerr := append(&zw.records, Zip_Write_Rec{
		name            = name,
		comment         = comment,
		cd_extra        = cd_extra_src,
		version_made_by = version_made_by,
		version_needed  = ver_need,
		flags           = flags,
		method          = method,
		mod_time        = mod_time,
		mod_date        = mod_date,
		crc32           = crc,
		internal_attrs  = internal_attrs,
		external_attrs  = external_attrs,
		comp_size       = comp_size,
		uncomp_size     = uncomp_size,
		local_offset    = local_off,
	}); aerr != nil {
		return aerr
	}
	return nil
}

@(private, require_results)
zip_writer_add :: proc(
	zw: ^Zip_Writer,
	name: string,
	payload: []u8,
	compress_entry: bool,
	orig: ^Zip_Entry = nil,
) -> ops_write.Error {
	crc := hash.crc32(payload)
	method := ZIP_METHOD_STORE
	body := payload

	if compress_entry && len(payload) >= 64 {
		clear(&zw.comp_buf)
		cerr := deflate.compress_raw_to_dynamic(&zw.comp_buf, payload, level = .Default, allocator = zw.allocator)
		if cerr == nil && len(zw.comp_buf) < len(payload) {
			method = ZIP_METHOD_DEFLATE
			body = zw.comp_buf[:]
		} else if ae, is_ae := cerr.(runtime.Allocator_Error); is_ae {
			return ae
		}
	}

	flags := u16(0)
	ver_made := u16(20)
	ver_need := u16(20)
	mod_time := u16(0)
	mod_date := u16(0)
	int_attrs := u16(0)
	ext_attrs := u32(0)
	lfh_extra: []u8
	cd_extra: []u8
	comment := ""
	if orig != nil {
		// Clear bit 3 (data descriptor) because we emit concrete CRC/sizes in the LFH.
		flags = orig.flags & ~ZIP_FLAG_DATA_DESC
		ver_made = orig.version_made_by
		ver_need = orig.version_needed
		mod_time = orig.mod_time
		mod_date = orig.mod_date
		int_attrs = orig.internal_attrs
		ext_attrs = orig.external_attrs
		lfh_extra = orig.lfh_extra
		cd_extra = orig.cd_extra
		comment = orig.comment
	}
	if has_non_ascii(name) {
		flags |= ZIP_FLAG_UTF8
	}

	return zip_writer_emit_local(
		zw, name, body, u64(len(payload)), crc, method, flags,
		ver_made, ver_need, mod_time, mod_date, int_attrs, ext_attrs,
		lfh_extra, cd_extra, comment,
	)
}

// Copies an existing ZIP entry verbatim without re-deflating. Clears bit-3 data descriptor flag
// while writing concrete CRC32/sizes in the LFH, and preserves timestamps, attrs, non-ZIP64 extra
// fields, UTF-8 flag, and comments.
@(private, require_results)
zip_writer_copy_entry :: proc(zw: ^Zip_Writer, z: ^Zip_Archive, entry: ^Zip_Entry) -> ops_write.Error {
	raw_body := z.src[entry.data_offset:entry.data_end]
	flags := entry.flags & ~ZIP_FLAG_DATA_DESC
	return zip_writer_emit_local(
		zw, entry.name, raw_body, entry.uncomp_size, entry.crc32, entry.method, flags,
		entry.version_made_by, entry.version_needed, entry.mod_time, entry.mod_date,
		entry.internal_attrs, entry.external_attrs, entry.lfh_extra, entry.cd_extra, entry.comment,
	)
}

@(private, require_results)
zip_writer_finish :: proc(zw: ^Zip_Writer, comment := "") -> ops_write.Error {
	if len(comment) > int(max(u16)) {
		return ops_write.Refused{0, .No_Spelling}
	}
	cd_start := zw.offset
	for rec in zw.records {
		clear(&zw.extra_buf)
		if len(rec.cd_extra) > 0 {
			zip_append_non_zip64_extra(&zw.extra_buf, rec.cd_extra) or_return
		}
		need_uncomp := rec.uncomp_size >= 0xFFFFFFFF || zw.force_zip64
		need_comp := rec.comp_size >= 0xFFFFFFFF || zw.force_zip64
		need_off := rec.local_offset >= 0xFFFFFFFF || zw.force_zip64
		if need_uncomp || need_comp || need_off {
			z64_payload: [24]u8
			k := 0
			if need_uncomp {
				wr_u64le(z64_payload[:], k, rec.uncomp_size)
				k += 8
			}
			if need_comp {
				wr_u64le(z64_payload[:], k, rec.comp_size)
				k += 8
			}
			if need_off {
				wr_u64le(z64_payload[:], k, rec.local_offset)
				k += 8
			}
			z64_hdr: [4]u8
			wr_u16le(z64_hdr[:], 0, ZIP_EXTRA_ZIP64)
			wr_u16le(z64_hdr[:], 2, u16(k))
			append(&zw.extra_buf, ..z64_hdr[:]) or_return
			append(&zw.extra_buf, ..z64_payload[:k]) or_return
		}
		if len(zw.extra_buf) > int(max(u16)) {
			return ops_write.Refused{0, .No_Spelling}
		}

		ver_need := rec.version_needed
		if need_uncomp || need_comp || need_off {
			ver_need = max(ver_need, u16(45))
		}
		ver_made := rec.version_made_by
		if ver_made == 0 {
			ver_made = ver_need
		}

		hdr: [46]u8
		wr_u32le(hdr[:], 0, ZIP_SIG_CDFH)
		wr_u16le(hdr[:], 4, ver_made)
		wr_u16le(hdr[:], 6, ver_need)
		wr_u16le(hdr[:], 8, rec.flags)
		wr_u16le(hdr[:], 10, rec.method)
		wr_u16le(hdr[:], 12, rec.mod_time)
		wr_u16le(hdr[:], 14, rec.mod_date)
		wr_u32le(hdr[:], 16, rec.crc32)
		wr_u32le(hdr[:], 20, 0xFFFFFFFF if need_comp else u32(rec.comp_size))
		wr_u32le(hdr[:], 24, 0xFFFFFFFF if need_uncomp else u32(rec.uncomp_size))
		wr_u16le(hdr[:], 28, u16(len(rec.name)))
		wr_u16le(hdr[:], 30, u16(len(zw.extra_buf)))
		wr_u16le(hdr[:], 32, u16(len(rec.comment)))
		wr_u16le(hdr[:], 34, 0)
		wr_u16le(hdr[:], 36, rec.internal_attrs)
		wr_u32le(hdr[:], 38, rec.external_attrs)
		wr_u32le(hdr[:], 42, 0xFFFFFFFF if need_off else u32(rec.local_offset))

		ops_write.put(zw.out, hdr[:])
		ops_write.put(zw.out, transmute([]u8)rec.name)
		if len(zw.extra_buf) > 0 {
			ops_write.put(zw.out, zw.extra_buf[:])
		}
		if len(rec.comment) > 0 {
			ops_write.put(zw.out, transmute([]u8)rec.comment)
		}
		if zw.out.err != nil {
			return zw.out.err
		}
		zw.offset += 46 + u64(len(rec.name)) + u64(len(zw.extra_buf)) + u64(len(rec.comment))
	}

	cd_size := zw.offset - cd_start
	n_recs := u64(len(zw.records))
	need_eocd64 := n_recs >= 0xFFFF || cd_size >= 0xFFFFFFFF || cd_start >= 0xFFFFFFFF || zw.force_zip64
	if need_eocd64 {
		eocd64_off := zw.offset
		eocd64: [56]u8
		wr_u32le(eocd64[:], 0, ZIP_SIG_EOCD64)
		wr_u64le(eocd64[:], 4, 44)
		wr_u16le(eocd64[:], 12, 45)
		wr_u16le(eocd64[:], 14, 45)
		wr_u32le(eocd64[:], 16, 0)
		wr_u32le(eocd64[:], 20, 0)
		wr_u64le(eocd64[:], 24, n_recs)
		wr_u64le(eocd64[:], 32, n_recs)
		wr_u64le(eocd64[:], 40, cd_size)
		wr_u64le(eocd64[:], 48, cd_start)
		ops_write.put(zw.out, eocd64[:])

		loc64: [20]u8
		wr_u32le(loc64[:], 0, ZIP_SIG_LOC64)
		wr_u32le(loc64[:], 4, 0)
		wr_u64le(loc64[:], 8, eocd64_off)
		wr_u32le(loc64[:], 16, 1)
		ops_write.put(zw.out, loc64[:])
		zw.offset += 76
	}

	eocd_entries := u16(0xFFFF) if (n_recs >= 0xFFFF || zw.force_zip64) else u16(n_recs)
	eocd_cd_size := u32(0xFFFFFFFF) if (cd_size >= 0xFFFFFFFF || zw.force_zip64) else u32(cd_size)
	eocd_cd_start := u32(0xFFFFFFFF) if (cd_start >= 0xFFFFFFFF || zw.force_zip64) else u32(cd_start)

	eocd: [22]u8
	wr_u32le(eocd[:], 0, ZIP_SIG_EOCD)
	wr_u16le(eocd[:], 4, 0)
	wr_u16le(eocd[:], 6, 0)
	wr_u16le(eocd[:], 8, eocd_entries)
	wr_u16le(eocd[:], 10, eocd_entries)
	wr_u32le(eocd[:], 12, eocd_cd_size)
	wr_u32le(eocd[:], 16, eocd_cd_start)
	wr_u16le(eocd[:], 20, u16(len(comment)))
	ops_write.put(zw.out, eocd[:])
	if len(comment) > 0 {
		ops_write.put(zw.out, transmute([]u8)comment)
	}
	return zw.out.err
}
