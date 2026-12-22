package bstury

import "base:intrinsics"
import "core:strings"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/zstd"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Selective batch fetching from `.bstury` containers:
// - `fetch_rows`: single decompression + single forward scan over sorted/deduplicated `row_refs`
//   and optional column projection (`col_names`) on tabular `.bstury` blobs, producing a valid
//   `tape.Document` (array of row objects in caller `row_refs` order). Validates every column
//   payload identically to `validate` so Goal 1 holds for empty `row_refs` and skipped rows/columns.
// - `fetch_documents`: O(1) directory-indexed batch fetch of selected document indices from a
//   multi-document `.bstury` container, reusing a single `zstd.Decoder`.

@(private = "file")
Row_Request :: struct {
	row:     u32,
	out_idx: u32,
}

@(private = "file")
advance_null_rank :: proc "contextless" (nbm: []u8, scan_r: ^int, k: ^int, target_r: int) #no_bounds_check {
	r := scan_r^
	if r >= target_r {
		return
	}
	cnt := k^
	if (r & 7) != 0 {
		b := nbm[r >> 3]
		start_bit := uint(r & 7)
		next_byte := (r & ~int(7)) + 8
		end_bit := uint(min(target_r, next_byte) - (r & ~int(7)))
		mask := u8(((u16(1) << end_bit) - 1) & ~((u16(1) << start_bit) - 1))
		cnt += int(intrinsics.count_ones(b & mask))
		r = min(target_r, next_byte)
	}
	for r + 64 <= target_r {
		w := intrinsics.unaligned_load((^u64)(raw_data(nbm)[r >> 3:]))
		cnt += int(intrinsics.count_ones(w))
		r += 64
	}
	for r + 8 <= target_r {
		cnt += int(intrinsics.count_ones(nbm[r >> 3]))
		r += 8
	}
	if r < target_r {
		rem := uint(target_r - r)
		mask := u8((u16(1) << rem) - 1)
		cnt += int(intrinsics.count_ones(nbm[r >> 3] & mask))
		r = target_r
	}
	scan_r^ = r
	k^ = cnt
}

@(private = "file")
resolve_null_row :: #force_inline proc "contextless" (
	has_nulls: bool,
	null_bm: []u8,
	scan_r, k: ^int,
	r: int,
) -> (idx_k: int, is_null: bool) #no_bounds_check {
	if !has_nulls {
		return r, false
	}
	advance_null_rank(null_bm, scan_r, k, r)
	scan_r^ = r + 1
	if (null_bm[r >> 3] & (u8(1) << u32(r & 7))) == 0 {
		return 0, true
	}
	idx_k = k^
	k^ += 1
	return idx_k, false
}

@(private = "file")
append_aligned_bytes :: proc(dst: ^[dynamic]u8, raw: []u8, align: int, max_arena: u64) -> (lo: u64, err: Error) {
	pad := 0
	if align > 1 {
		rem := len(dst^) & (align - 1)
		if rem != 0 {
			pad = align - rem
		}
	}
	need := u64(pad) + u64(len(raw))
	if u64(len(dst^)) > max_arena || need > max_arena - u64(len(dst^)) {
		return 0, limit_err(.Memory, "fetch_rows arena")
	}
	if pad > 0 {
		if docbuf.grow_for(dst, pad) != nil {
			return 0, ierr(.Out_Of_Memory, "fetch_rows arena")
		}
		for _ in 0 ..< pad {
			append(dst, 0)
		}
	}
	lo = u64(len(dst^))
	if len(raw) > 0 {
		if docbuf.append_bytes(dst, raw) != nil {
			return 0, ierr(.Out_Of_Memory, "fetch_rows arena")
		}
	}
	return lo, {}
}

@(private = "file")
scatter_cell :: #force_inline proc "contextless" (nodes: []tape.Node, reqs: []Row_Request, lo_i, hi_i: int, stride_i, out_col: int, tok: tape.Node) #no_bounds_check {
	for j in lo_i ..< hi_i {
		nodes[1 + int(reqs[j].out_idx) * stride_i + 1 + out_col] = tok
	}
}

@(private = "file")
Kept_Col :: struct {
	col_flags: u8,
	enc:       Col_Encoding,
	dk:        tape.Date_Kind,
	non_nulls: u32,
	placed_id: u64,
	key_raw:   []u8,
	key_ascii: bool,
	payload:   []u8,
	out_slot:  int,
	orig_col:  int,
}

// Fetches `row_refs` (preserving caller order, supporting unsorted & duplicate refs) and optional
// `col_names` (all columns when `col_names == nil`) from a tabular `.bstury` container in one
// decompression and one forward pass per kept column.
@(require_results)
fetch_rows :: proc(
	data: []u8,
	row_refs: []u32,
	col_names: []string = nil,
	limits := DEFAULT_LOAD_LIMITS,
	allocator := context.allocator,
) -> (doc: tape.Document, err: Error) #no_bounds_check {
	lim := effective_limits(limits)
	info, herr := parse_file_header(data, lim, false)
	if herr.kind != .None {
		return {}, herr
	}

	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	ub, uerr := unpack_body(data, info, lim, &zdec, allocator)
	if uerr.kind != .None {
		return {}, uerr
	}
	defer unpacked_body_destroy(&ub)

	dir_end := pad8(u64(FILE_HEADER_SIZE) + u64(info.doc_count) * DOC_DIR_ENTRY_SIZE)
	doc_off, doc_len, derr := check_doc_dir_entry(ub.data, 0, dir_end, ub.body_shift)
	if derr.kind != .None {
		return {}, derr
	}

	p: Parsed_Doc_Block = ---
	if perr := parse_doc_block_header(&p, ub.data, doc_off, doc_len, Load_Options{limits = lim}, lim, false, ub.body_shift); perr.kind != .None {
		return {}, perr
	}
	defer if p.zstd_mask != 0 {
		free_zstd_slots(&p.slots, &p.zmeta, p.zstd_mask, allocator)
	}
	if !p.is_tabular {
		return {}, ierr(.Bad_Data, "document is not tabular")
	}

	tab_bit := u16(1) << u8(Stream_Kind.Tabular)
	EXTRA_STREAMS_MASK :: (u16(1) << u8(Stream_Kind.Facts)) |
		(u16(1) << u8(Stream_Kind.Sheet)) |
		(u16(1) << u8(Stream_Kind.Origin))
	if p.has_facts || (p.present_mask & EXTRA_STREAMS_MASK) != 0 || (p.present_mask & ~tab_bit) != 0 {
		return {}, ierr(.Unsupported, "tabular document has extra metadata streams")
	}
	if p.zstd_mask & tab_bit != 0 {
		if zerr := decompress_stream_slots(&p.slots, &p.zmeta, tab_bit, &zdec, allocator); zerr.kind != .None {
			return {}, zerr
		}
	}

	raw := p.slots[u8(Stream_Kind.Tabular)].raw
	hdr, therr := parse_tab_header(raw, p.node_count, p.count_overflow, lim, false)
	if therr.kind != .None {
		return {}, therr
	}
	nrows := hdr.nrows
	ncols := hdr.ncols
	allow_dates := p.doc_flags & DOC_FLAG_DATES != 0
	allow_tmpls := p.doc_flags & DOC_FLAG_TEMPLATES != 0
	bm_len_u := (u64(nrows) + 7) / 8

	// Validate all row_refs against nrows and sort a copy with original output positions.
	out_nrows := len(row_refs)
	if u64(out_nrows) > u64(max(u32)) {
		return {}, limit_err(.Nodes, "row_refs exceed u32")
	}
	reqs: []Row_Request
	unique_rows := 0
	if out_nrows > 0 {
		rslice, rerr := make([]Row_Request, out_nrows, allocator)
		if rerr != nil {
			return {}, ierr(.Out_Of_Memory, "row_refs")
		}
		reqs = rslice
		for r, idx in row_refs {
			if r >= nrows {
				delete(reqs, allocator)
				return {}, ierr(.Bad_Data, "row_ref out of range", u64(r))
			}
			reqs[idx] = {row = r, out_idx = u32(idx)}
		}
		base_sort.by(reqs, proc(a, b: Row_Request) -> bool {
			return a.row < b.row || (a.row == b.row && a.out_idx < b.out_idx)
		})
		for i := 0; i < len(reqs); {
			r := reqs[i].row
			unique_rows += 1
			for i < len(reqs) && reqs[i].row == r { i += 1 }
		}
	}
	defer if len(reqs) > 0 { delete(reqs, allocator) }

	// Phase 1: Scan column descriptors in one forward pass, validating every unkept column
	// payload (and every column when `out_nrows == 0`) so corrupt payloads are always rejected.
	kept_cap := int(ncols) if col_names == nil else min(int(ncols), len(col_names))
	kept, kperr := make([dynamic]Kept_Col, 0, kept_cap, allocator)
	if kperr != nil {
		return {}, ierr(.Out_Of_Memory, "kept cols")
	}
	defer delete(kept)

	want_pos: []int
	if col_names != nil && len(col_names) > 0 {
		wp, werr := make([]int, len(col_names), allocator)
		if werr != nil {
			return {}, ierr(.Out_Of_Memory, "col map")
		}
		want_pos = wp
		for i in 0 ..< len(want_pos) {
			want_pos[i] = -1
		}
	}
	defer if len(want_pos) > 0 { delete(want_pos, allocator) }

	dups := tape.Duplicates(hdr.dups_b)
	overwrite_dup := dups == .Last || dups == .Default

	seen_headers: map[string]struct{}
	owned_hdr_keys: [dynamic]string
	if dups == .Refuse && ncols > 1 {
		sh, sherr := make(map[string]struct{}, int(ncols), allocator)
		if sherr != nil {
			return {}, ierr(.Out_Of_Memory, "refuse header set")
		}
		seen_headers = sh
		owned_hdr_keys.allocator = allocator
	}
	defer {
		for k in owned_hdr_keys { delete(k, allocator) }
		delete(owned_hdr_keys)
		delete(seen_headers)
	}

	pos := 12
	rlen := len(raw)
	for c in 0 ..< int(ncols) {
		col_flags, enc, dk, ch_err := validate_tab_col_hdr(raw, &pos, allow_dates, allow_tmpls)
		if ch_err.kind != .None {
			return {}, ch_err
		}
		key_u, kok := read_uvarint(raw, &pos)
		if !kok {
			return {}, ierr(.Bad_Stream, "col key varint")
		}
		key_buf: [48]u8 = ---
		key_str: string
		key_raw: []u8
		key_ascii := true
		placed_id := u64(0)
		if col_flags & COL_FLAG_PLACED != 0 {
			if key_u == 0 || key_u > u64(max(u32)) {
				return {}, ierr(.Bad_Data, "col placed id")
			}
			placed_id = key_u
			ptok := tape.Node{lo = placed_id, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
			key_str, _ = key_text_of(nil, ptok, &key_buf)
		} else {
			if key_u > u64(max(u32)) || key_u > u64(rlen - pos) {
				return {}, ierr(.Bad_Stream, "col key bounds")
			}
			key_raw = raw[pos : pos + int(key_u)]
			valid, is_asc := kernel.utf8_valid(key_raw)
			if !valid {
				return {}, ierr(.Bad_Utf8, "col key utf8")
			}
			key_ascii = is_asc
			key_str = string(key_raw)
			pos += int(key_u)
		}

		if rlen - pos < 12 {
			return {}, ierr(.Bad_Stream, "col meta truncated")
		}
		non_nulls := get_u32(raw, pos)
		col_payload_len := get_u64(raw, pos + 4)
		pos += 12
		if non_nulls > nrows || col_payload_len > u64(rlen - pos) {
			return {}, ierr(.Bad_Stream, "col payload bounds")
		}
		cp := raw[pos : pos + int(col_payload_len)]
		pos += int(col_payload_len)

		if dups == .Refuse && ncols > 1 {
			if key_str in seen_headers {
				return {}, ierr(.Bad_Data, "duplicate headers under dups=.Refuse")
			}
			map_key := key_str
			if col_flags & COL_FLAG_PLACED != 0 {
				cl, clerr := strings.clone(key_str, allocator)
				if clerr != nil {
					return {}, ierr(.Out_Of_Memory, "refuse header key")
				}
				if _, aerr := append(&owned_hdr_keys, cl); aerr != nil {
					delete(cl, allocator)
					return {}, ierr(.Out_Of_Memory, "refuse header key")
				}
				map_key = cl
			}
			if _, merr := map_insert(&seen_headers, map_key, struct{}{}); merr != nil {
				return {}, ierr(.Out_Of_Memory, "refuse header set")
			}
		}

		col_entry := Kept_Col {
			col_flags = col_flags,
			enc       = enc,
			dk        = dk,
			non_nulls = non_nulls,
			placed_id = placed_id,
			key_raw   = key_raw,
			key_ascii = key_ascii,
			payload   = cp,
			out_slot  = c,
			orig_col  = c,
		}

		keep := false
		replace_idx := -1
		if col_names == nil {
			keep = true
		} else {
			for qn, qi in col_names {
				if qn != key_str { continue }
				if want_pos[qi] == -1 {
					want_pos[qi] = len(kept)
					col_entry.out_slot = qi
					keep = true
				} else if dups == .Refuse {
					return {}, ierr(.Bad_Data, "duplicate headers under dups=.Refuse")
				} else if overwrite_dup {
					replace_idx = want_pos[qi]
					col_entry.out_slot = qi
					keep = true
				} else if dups == .All || dups == .Group {
					col_entry.out_slot = qi
					keep = true
				}
				break
			}
		}

		if replace_idx >= 0 {
			evicted := kept[replace_idx]
			if verr := parse_tab_col_payload(nil, evicted.payload, evicted.enc, evicted.col_flags, evicted.dk, nrows, evicted.non_nulls, bm_len_u, allow_dates, allow_tmpls, false, 0, nil, nil, lim, allocator, true); verr.kind != .None {
				return {}, verr
			}
			kept[replace_idx] = col_entry
		} else if keep {
			if _, aerr := append(&kept, col_entry); aerr != nil {
				return {}, ierr(.Out_Of_Memory, "kept cols")
			}
		} else {
			if verr := parse_tab_col_payload(nil, cp, enc, col_flags, dk, nrows, non_nulls, bm_len_u, allow_dates, allow_tmpls, false, 0, nil, nil, lim, allocator, true); verr.kind != .None {
				return {}, verr
			}
		}
	}
	if pos != rlen {
		return {}, ierr(.Bad_Stream, "tabular trailing bytes")
	}

	// Reorder `kept` into compact `0 ..< len(kept)` slots matching `col_names` order.
	if col_names != nil && len(kept) > 1 {
		base_sort.by(kept[:], proc(a, b: Kept_Col) -> bool {
			return a.out_slot < b.out_slot || (a.out_slot == b.out_slot && a.orig_col < b.orig_col)
		})
	}
	for i in 0 ..< len(kept) {
		kept[i].out_slot = i
	}
	kept_ncols := u32(len(kept))

	// When no rows are requested, still validate every kept column payload.
	if out_nrows == 0 {
		for kc in kept {
			if verr := parse_tab_col_payload(nil, kc.payload, kc.enc, kc.col_flags, kc.dk, nrows, kc.non_nulls, bm_len_u, allow_dates, allow_tmpls, false, 0, nil, nil, lim, allocator, true); verr.kind != .None {
				return {}, verr
			}
		}
	}

	// Check output node limits.
	stride := u64(kept_ncols) + 1
	out_nodes_u64 := 1 + u64(out_nrows) * stride
	if out_nodes_u64 > u64(lim.max_nodes) || out_nodes_u64 > u64(MAX_SAFE_NODES) {
		return {}, limit_err(.Nodes, "fetch_rows node_count")
	}
	out_node_count := u32(out_nodes_u64)
	want_overflow := (u32(1) if u32(out_nrows) >= u32(tape.MAX_CHILDREN) else 0) +
		(u32(out_nrows) if kept_ncols >= u32(tape.MAX_CHILDREN) else 0)

	raw_nodes, nerr := tape.alloc_exact(int(out_node_count) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, ierr(.Out_Of_Memory, "fetch_rows nodes")
	}
	nodes := ([^]tape.Node)(raw_data(raw_nodes))[:int(out_node_count)]

	counts: []tape.Child_Count
	if want_overflow > 0 {
		cs, cerr := make([]tape.Child_Count, int(want_overflow), allocator)
		if cerr != nil {
			delete(nodes, allocator)
			return {}, ierr(.Out_Of_Memory, "fetch_rows counts")
		}
		counts = cs
	}

	init_src_cap := 0
	if kept_ncols > 0 {
		est := u64(unique_rows) * u64(kept_ncols) * 12 + u64(kept_ncols) * 16
		capped := min(u64(len(raw)), min(lim.max_arena_bytes, est))
		init_src_cap = int(capped)
	}
	out_src, oserr := make([dynamic]u8, 0, init_src_cap, allocator)
	if oserr != nil {
		delete(nodes, allocator); if len(counts) > 0 { delete(counts, allocator) }
		return {}, ierr(.Out_Of_Memory, "fetch_rows arena")
	}
	keys: []tape.Node
	tables: []tape.Table
	slots: []u32
	if kept_ncols > 0 {
		ks, kerr := make([]tape.Node, int(kept_ncols), allocator)
		if kerr != nil {
			delete(out_src); delete(nodes, allocator); if len(counts) > 0 { delete(counts, allocator) }
			return {}, ierr(.Out_Of_Memory, "fetch_rows keys")
		}
		keys = ks
		ts, terr := make([]tape.Table, 1, allocator)
		if terr != nil {
			delete(keys, allocator); delete(out_src); delete(nodes, allocator); if len(counts) > 0 { delete(counts, allocator) }
			return {}, ierr(.Out_Of_Memory, "fetch_rows tables")
		}
		tables = ts
	}

	defer if err.kind != .None {
		delete(out_src)
		delete(nodes, allocator)
		if len(counts) > 0 { delete(counts, allocator) }
		if len(keys) > 0   { delete(keys, allocator) }
		if len(tables) > 0 { delete(tables, allocator) }
		if len(slots) > 0  { delete(slots, allocator) }
	}

	// Write root array header and row object headers.
	root_sat := u16(min(u32(out_nrows), u32(tape.MAX_CHILDREN)))
	nodes[0] = {lo = 0, n = out_node_count, kind = .Array, role = .Value, spelling = root_sat}
	ci := 0
	if u32(out_nrows) >= u32(tape.MAX_CHILDREN) {
		counts[ci] = {node = tape.ROOT, count = u32(out_nrows)}
		ci += 1
	}
	row_sat := u16(min(kept_ncols, u32(tape.MAX_CHILDREN)))
	stride_i := int(stride)
	row_tok := tape.Node{lo = 0, n = u32(stride), kind = .Object, role = .Value, spelling = row_sat}
	for r in 0 ..< out_nrows {
		nodes[1 + r * stride_i] = row_tok
		if kept_ncols >= u32(tape.MAX_CHILDREN) {
			counts[ci] = {node = tape.Node_Index(1 + r * stride_i), count = kept_ncols}
			ci += 1
		}
	}

	// Copy kept column header keys into `out_src`.
	for kc, kci in kept {
		if kc.col_flags & COL_FLAG_PLACED != 0 {
			keys[kci] = {lo = kc.placed_id, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
		} else {
			lo, aerr := append_aligned_bytes(&out_src, kc.key_raw, 1, lim.max_arena_bytes)
			if aerr.kind != .None {
				return {}, aerr
			}
			keys[kci] = {lo = lo, n = u32(len(kc.key_raw)), kind = .String, role = .Key, spelling = tape.SPELLING_ASCII if kc.key_ascii else 0}
		}
	}

	// Phase 2: One forward scan per kept column over sorted `reqs`, validating skipped & trailing rows.
	null_tok := tape.Node{kind = .Null, role = .Value}
	if out_nrows > 0 {
		for kc, kci in kept {
			cp := kc.payload
			enc := kc.enc
			has_nulls := kc.col_flags & COL_FLAG_HAS_NULLS != 0
			is_plain := kc.col_flags & COL_FLAG_PLAIN != 0
			is_tmpl := kc.col_flags & COL_FLAG_TEMPLATE != 0
			non_nulls := kc.non_nulls
			if !has_nulls && enc != .All_Null && non_nulls != nrows {
				return {}, ierr(.Bad_Data, "non_nulls without null bitmap")
			}

			cp_pos := 0
			null_bm: []u8
			if has_nulls && enc != .All_Null {
				if bm_len_u > u64(len(cp)) {
					return {}, ierr(.Bad_Stream, "null bm truncated")
				}
				null_bm = cp[:int(bm_len_u)]
				cp_pos = int(bm_len_u)
				ones, pok := popcount_bitmap(null_bm, int(nrows))
				if !pok || ones != non_nulls {
					return {}, ierr(.Bad_Data, "null bitmap count mismatch")
				}
			}

			switch enc {
			case .All_Null:
				if has_nulls || non_nulls != 0 || len(cp) != 0 {
					return {}, ierr(.Bad_Stream, "all_null payload")
				}
				for req in reqs {
					nodes[1 + int(req.out_idx) * stride_i + 1 + kci] = null_tok
				}

			case .Bool:
				vbm_len := (u64(non_nulls) + 7) / 8
				if u64(len(cp) - cp_pos) != vbm_len {
					return {}, ierr(.Bad_Stream, "bool payload")
				}
				vbm := cp[cp_pos:]
				scan_r, k := 0, 0
				for i := 0; i < len(reqs); {
					r := int(reqs[i].row)
					j := i + 1
					for j < len(reqs) && int(reqs[j].row) == r { j += 1 }
					idx_k, is_null := resolve_null_row(has_nulls, null_bm, &scan_r, &k, r)
					tok := null_tok
					if !is_null {
						is_t := (vbm[idx_k >> 3] & (u8(1) << u32(idx_k & 7))) != 0
						tok = {kind = .True if is_t else .False, role = .Value}
					}
					scatter_cell(nodes, reqs, i, j, stride_i, kci, tok)
					i = j
				}

			case .I32, .I64, .U64, .F32, .F64:
				elem_sz := u64(4) if (enc == .I32 || enc == .F32) else u64(8)
				if u64(len(cp) - cp_pos) != u64(non_nulls) * elem_sz {
					return {}, ierr(.Bad_Stream, "num col payload")
				}
				num_sp: u16
				#partial switch enc {
				case .I32: num_sp = NUM_I32
				case .I64: num_sp = NUM_I64
				case .U64: num_sp = NUM_U64
				case .F32: num_sp = NUM_F32
				case .F64: num_sp = NUM_F64
				}
				ndata := cp[cp_pos:]
				scan_r, k := 0, 0
				for i := 0; i < len(reqs); {
					r := int(reqs[i].row)
					j := i + 1
					for j < len(reqs) && int(reqs[j].row) == r { j += 1 }
					idx_k, is_null := resolve_null_row(has_nulls, null_bm, &scan_r, &k, r)
					tok := null_tok
					if !is_null {
						off := idx_k * int(elem_sz)
						lo, aerr := append_aligned_bytes(&out_src, ndata[off : off + int(elem_sz)], 8, lim.max_arena_bytes)
						if aerr.kind != .None {
							return {}, aerr
						}
						tok = {lo = lo, n = u32(elem_sz), kind = .Number, role = .Value, spelling = num_sp}
					}
					scatter_cell(nodes, reqs, i, j, stride_i, kci, tok)
					i = j
				}

			case .Dict_Str:
				if len(cp) - cp_pos < 9 {
					return {}, ierr(.Bad_Stream, "dict col hdr")
				}
				idx_w := cp[cp_pos]
				dcount := get_u32(cp, cp_pos + 1)
				dbytes_len := get_u32(cp, cp_pos + 5)
				cp_pos += 9
				if !(idx_w == 1 || idx_w == 2 || idx_w == 4) || dcount == 0 || dcount > lim.max_dict_entries {
					return {}, ierr(.Bad_Stream, "dict col hdr values")
				}
				idx_bytes_need := u64(non_nulls) * u64(idx_w)
				if u64(dcount) > u64(len(cp) - cp_pos) || u64(dbytes_len) > u64(len(cp) - cp_pos) ||
				   idx_bytes_need > u64(len(cp) - cp_pos) - u64(dbytes_len) {
					return {}, ierr(.Bad_Stream, "dict col bounds")
				}
				d_spans, dserr := make([]struct{ off, n: u32 }, int(dcount), allocator)
				if dserr != nil {
					return {}, ierr(.Out_Of_Memory, "fetch_rows dict spans")
				}
				defer delete(d_spans, allocator)
				d_cached, dcerr := make([]tape.Node, int(dcount), allocator)
				if dcerr != nil {
					return {}, ierr(.Out_Of_Memory, "fetch_rows dict cache")
				}
				defer delete(d_cached, allocator)
				sum_l := u64(0)
				for di in 0 ..< int(dcount) {
					l, ok := read_uvarint(cp, &cp_pos)
					if !ok || l > u64(dbytes_len) - sum_l {
						return {}, ierr(.Bad_Stream, "col dict len")
					}
					d_spans[di] = {off = u32(sum_l), n = u32(l)}
					sum_l += l
				}
				if sum_l != u64(dbytes_len) || u64(len(cp) - cp_pos) != u64(dbytes_len) + idx_bytes_need {
					return {}, ierr(.Bad_Stream, "col dict sizes")
				}
				db := cp[cp_pos : cp_pos + int(dbytes_len)]
				d_valid, d_ascii := kernel.utf8_valid(db)
				if !d_valid {
					return {}, ierr(.Bad_Utf8, "col dict utf8")
				}
				if !d_ascii {
					for sp in d_spans {
						if !utf8_boundary_ok(db, u64(sp.off) + u64(sp.n), u64(dbytes_len)) {
							return {}, ierr(.Bad_Utf8, "dict utf8 boundary")
						}
					}
				}
				cp_pos += int(dbytes_len)
				idx_slice := cp[cp_pos:]
				idx_p := raw_data(idx_slice)
				// Validate all dict IDs (including skipped rows) to satisfy Goal 1.
				switch idx_w {
				case 1:
					if dcount < 256 {
						for kk in 0 ..< int(non_nulls) {
							if u32(idx_p[kk]) >= dcount { return {}, ierr(.Bad_Data, "dict col id") }
						}
					}
				case 2:
					for kk in 0 ..< int(non_nulls) {
						if u32(intrinsics.unaligned_load((^u16le)(idx_p[kk * 2:]))) >= dcount { return {}, ierr(.Bad_Data, "dict col id") }
					}
				case 4:
					for kk in 0 ..< int(non_nulls) {
						if u32(intrinsics.unaligned_load((^u32le)(idx_p[kk * 4:]))) >= dcount { return {}, ierr(.Bad_Data, "dict col id") }
					}
				}
				extra_sp := (tape.date_bits(kc.dk) if kc.dk != .None else u16(0)) | (tape.SPELLING_TEMPLATE if is_tmpl else u16(0))
				knd := tape.Kind.Plain if is_plain else tape.Kind.String

				scan_r, k := 0, 0
				for i := 0; i < len(reqs); {
					r := int(reqs[i].row)
					j := i + 1
					for j < len(reqs) && int(reqs[j].row) == r { j += 1 }
					idx_k, is_null := resolve_null_row(has_nulls, null_bm, &scan_r, &k, r)
					tok := null_tok
					if !is_null {
						id: u32
						switch idx_w {
						case 1: id = u32(idx_p[idx_k])
						case 2: id = u32(intrinsics.unaligned_load((^u16le)(idx_p[idx_k * 2:])))
						case 4: id = u32(intrinsics.unaligned_load((^u32le)(idx_p[idx_k * 4:])))
						}
						cached := d_cached[id]
						if cached.kind == .Null {
							sp := d_spans[id]
							sb := db[sp.off : sp.off + sp.n]
							lo, aerr := append_aligned_bytes(&out_src, sb, 1, lim.max_arena_bytes)
							if aerr.kind != .None {
								return {}, aerr
							}
							is_asc := d_ascii || kernel.ascii_prefix(sb) == len(sb)
							cached = {lo = lo, n = sp.n, kind = knd, role = .Value, spelling = (tape.SPELLING_ASCII if is_asc else 0) | extra_sp}
							d_cached[id] = cached
						}
						tok = cached
					}
					scatter_cell(nodes, reqs, i, j, stride_i, kci, tok)
					i = j
				}

			case .Str, .Bytes:
				if len(cp) - cp_pos < 8 {
					return {}, ierr(.Bad_Stream, "str col hdr")
				}
				blen := get_u64(cp, cp_pos)
				cp_pos += 8
				if blen > u64(len(cp) - cp_pos) {
					return {}, ierr(.Bad_Stream, "str col data bounds")
				}
				data_start := len(cp) - int(blen)
				lens_slice := cp[cp_pos:data_start]
				data_slice := cp[data_start:]
				extra_sp := u16(0)
				knd := tape.Kind.Bytes
				all_ascii := false
				if enc == .Str {
					valid, is_asc := kernel.utf8_valid(data_slice)
					if !valid {
						return {}, ierr(.Bad_Utf8, "str col utf8")
					}
					all_ascii = is_asc
					knd = .Plain if is_plain else .String
					extra_sp = (tape.date_bits(kc.dk) if kc.dk != .None else u16(0)) | (tape.SPELLING_TEMPLATE if is_tmpl else u16(0))
				}
				check_b := enc == .Str && !all_ascii

				lp := 0
				data_off := u64(0)
				scan_r := 0
				for i := 0; i < len(reqs); {
					target_r := int(reqs[i].row)
					j := i + 1
					for j < len(reqs) && int(reqs[j].row) == target_r { j += 1 }
					for scan_r < target_r {
						if !has_nulls || (null_bm[scan_r >> 3] & (u8(1) << u32(scan_r & 7))) != 0 {
							l, ok := read_uvarint(lens_slice, &lp)
							if !ok || l > u64(max(u32)) || l > blen - data_off {
								return {}, ierr(.Bad_Stream, "str col len")
							}
							data_off += l
							if check_b && !utf8_boundary_ok(data_slice, data_off, blen) {
								return {}, ierr(.Bad_Utf8, "str col utf8 boundary")
							}
						}
						scan_r += 1
					}
					tok := null_tok
					if !has_nulls || (null_bm[target_r >> 3] & (u8(1) << u32(target_r & 7))) != 0 {
						l, ok := read_uvarint(lens_slice, &lp)
						if !ok || l > u64(max(u32)) || l > blen - data_off {
							return {}, ierr(.Bad_Stream, "str col len")
						}
						sb := data_slice[data_off : data_off + l]
						data_off += l
						if check_b && !utf8_boundary_ok(data_slice, data_off, blen) {
							return {}, ierr(.Bad_Utf8, "str col utf8 boundary")
						}
						sp_flags := extra_sp
						if enc == .Str && (all_ascii || kernel.ascii_prefix(sb) == len(sb)) {
							sp_flags |= tape.SPELLING_ASCII
						}
						lo, aerr := append_aligned_bytes(&out_src, sb, 1, lim.max_arena_bytes)
						if aerr.kind != .None {
							return {}, aerr
						}
						tok = {lo = lo, n = u32(l), kind = knd, role = .Value, spelling = sp_flags}
					}
					scan_r = target_r + 1
					scatter_cell(nodes, reqs, i, j, stride_i, kci, tok)
					i = j
				}
				for scan_r < int(nrows) {
					if !has_nulls || (null_bm[scan_r >> 3] & (u8(1) << u32(scan_r & 7))) != 0 {
						l, ok := read_uvarint(lens_slice, &lp)
						if !ok || l > u64(max(u32)) || l > blen - data_off {
							return {}, ierr(.Bad_Stream, "str col len")
						}
						data_off += l
						if check_b && !utf8_boundary_ok(data_slice, data_off, blen) {
							return {}, ierr(.Bad_Utf8, "str col utf8 boundary")
						}
					}
					scan_r += 1
				}
				if lp != len(lens_slice) || data_off != blen {
					return {}, ierr(.Bad_Stream, "str col trailing")
				}

			case .Mixed:
				if len(cp) - cp_pos < 32 {
					return {}, ierr(.Bad_Stream, "mixed hdr")
				}
				s_len := get_u64(cp, cp_pos + 0)
				b_len := get_u64(cp, cp_pos + 8)
				n_len := get_u64(cp, cp_pos + 16)
				o_len := get_u64(cp, cp_pos + 24)
				cp_pos += 32
				rem := u64(len(cp) - cp_pos)
				if s_len > rem || b_len > rem - s_len || n_len > rem - s_len - b_len || o_len != rem - s_len - b_len - n_len {
					return {}, ierr(.Bad_Stream, "mixed lens")
				}
				s_raw := cp[cp_pos : cp_pos + int(s_len)]
				b_raw := cp[cp_pos + int(s_len) : cp_pos + int(s_len + b_len)]
				n_raw := cp[cp_pos + int(s_len + b_len) : cp_pos + int(s_len + b_len + n_len)]
				o_raw := cp[cp_pos + int(s_len + b_len + n_len):]
				m_ascii := u16(tape.SPELLING_ASCII)
				if len(s_raw) > 0 {
					valid, is_asc := kernel.utf8_valid(s_raw)
					if !valid {
						return {}, ierr(.Bad_Utf8, "mixed utf8")
					}
					if !is_asc { m_ascii = 0 }
				}

				op_pos := 0
				ms_cur, mb_cur, mn_cur := u64(0), u64(0), u64(0)
				scan_r := 0
				for i := 0; i < len(reqs); {
					target_r := int(reqs[i].row)
					j := i + 1
					for j < len(reqs) && int(reqs[j].row) == target_r { j += 1 }
					for scan_r < target_r {
						if !has_nulls || (null_bm[scan_r >> 3] & (u8(1) << u32(scan_r & 7))) != 0 {
							if op_pos >= len(o_raw) { return {}, ierr(.Bad_Stream, "mixed ops truncated") }
							vop := o_raw[op_pos]; op_pos += 1
							if vop == OP_VAL_NULL { return {}, ierr(.Bad_Data, "null op in mixed non-null") }
							_, terr := decode_scalar_op(vop, .Value, allow_dates, allow_tmpls, s_raw, o_raw, &op_pos, nil, &ms_cur, s_len, m_ascii, &mb_cur, b_len, &mn_cur, n_len, false, 0, 0)
							if terr.kind != .None { return {}, terr }
						}
						scan_r += 1
					}
					tok := null_tok
					if !has_nulls || (null_bm[target_r >> 3] & (u8(1) << u32(target_r & 7))) != 0 {
						if op_pos >= len(o_raw) { return {}, ierr(.Bad_Stream, "mixed ops truncated") }
						vop := o_raw[op_pos]; op_pos += 1
						if vop == OP_VAL_NULL { return {}, ierr(.Bad_Data, "null op in mixed non-null") }
						raw_tok, terr := decode_scalar_op(vop, .Value, allow_dates, allow_tmpls, s_raw, o_raw, &op_pos, nil, &ms_cur, s_len, m_ascii, &mb_cur, b_len, &mn_cur, n_len, false, 0, 0)
						if terr.kind != .None { return {}, terr }
						tok = raw_tok
						#partial switch raw_tok.kind {
						case .String, .Plain:
							lo, aerr := append_aligned_bytes(&out_src, s_raw[raw_tok.lo : raw_tok.lo + u64(raw_tok.n)], 1, lim.max_arena_bytes)
							if aerr.kind != .None { return {}, aerr }
							tok.lo = lo
						case .Bytes:
							lo, aerr := append_aligned_bytes(&out_src, b_raw[raw_tok.lo : raw_tok.lo + u64(raw_tok.n)], 1, lim.max_arena_bytes)
							if aerr.kind != .None { return {}, aerr }
							tok.lo = lo
						case .Number:
							if raw_tok.spelling & tape.BINARY_NUM_TEXT != 0 {
								lo, aerr := append_aligned_bytes(&out_src, s_raw[raw_tok.lo : raw_tok.lo + u64(raw_tok.n)], 1, lim.max_arena_bytes)
								if aerr.kind != .None { return {}, aerr }
								tok.lo = lo
							} else {
								lo, aerr := append_aligned_bytes(&out_src, n_raw[raw_tok.lo : raw_tok.lo + u64(raw_tok.n)], 8, lim.max_arena_bytes)
								if aerr.kind != .None { return {}, aerr }
								tok.lo = lo
							}
						}
					}
					scan_r = target_r + 1
					scatter_cell(nodes, reqs, i, j, stride_i, kci, tok)
					i = j
				}
				for scan_r < int(nrows) {
					if !has_nulls || (null_bm[scan_r >> 3] & (u8(1) << u32(scan_r & 7))) != 0 {
						if op_pos >= len(o_raw) { return {}, ierr(.Bad_Stream, "mixed ops truncated") }
						vop := o_raw[op_pos]; op_pos += 1
						if vop == OP_VAL_NULL { return {}, ierr(.Bad_Data, "null op in mixed non-null") }
						_, terr := decode_scalar_op(vop, .Value, allow_dates, allow_tmpls, s_raw, o_raw, &op_pos, nil, &ms_cur, s_len, m_ascii, &mb_cur, b_len, &mn_cur, n_len, false, 0, 0)
						if terr.kind != .None { return {}, terr }
					}
					scan_r += 1
				}
				if op_pos != len(o_raw) || ms_cur != s_len || mb_cur != b_len || mn_cur != n_len {
					return {}, ierr(.Bad_Stream, "mixed trailing")
				}
			}
		}
	}

	// Build Tabular_Ext when kept_ncols > 0.
	ext: ^tape.Doc_Ext
	if kept_ncols > 0 {
		tab_ext, te_err := build_tabular_ext(
			out_src[:], tables, keys, u32(out_nrows), kept_ncols,
			hdr.dups_b, hdr.delim, hdr.comment, hdr.dsv_flags, 0, allocator,
		)
		if te_err.kind != .None {
			return {}, te_err
		}
		slots = tab_ext.slots
		ev := tape.Doc_Ext {
			format                   = tab_ext,
			container_origin_format  = p.origin_fid,
			container_origin_framing = u8(p.doc_framing),
			container_compression    = u8(Compression.Zstd) if (p.zstd_mask != 0 || p.body_zstd) else u8(Compression.None),
		}
		ex, eerr := tape.ext_make(ev, allocator)
		if eerr != nil {
			return {}, ierr(.Out_Of_Memory, "fetch_rows ext")
		}
		ext = ex
		delete(tables, allocator); tables = nil
		delete(keys, allocator);   keys = nil
		if len(slots) > 0 { delete(slots, allocator); slots = nil }
	}

	tflags := tape_flags_from_doc(p.doc_flags) + {.Owns_Src}
	present := tape.Facts{}
	if p.doc_flags & DOC_FLAG_DATES != 0     { present += {.Tag} }
	if p.doc_flags & DOC_FLAG_TEMPLATES != 0 { present += {.Template_Syntax} }
	doc_fmt := format_for(p.doc_dups, p.doc_flags & DOC_FLAG_FOLD_CSS != 0, p.doc_flags & DOC_FLAG_EXT_TAGS != 0, p.doc_flags & DOC_FLAG_PLAIN_EXPRS != 0)
	src_slice := docbuf.take_slice(&out_src)
	return tape.Document {
		src        = src_slice,
		nodes      = nodes,
		counts     = counts,
		present    = present,
		flags      = tflags,
		format     = doc_fmt,
		ext        = ext,
		root_close = u64(len(src_slice)),
		allocator  = allocator,
	}, {}
}

// Fetches selected `doc_indices` (in caller order) from a multi-document `.bstury` container in O(1)
// per index (when saved with `per_doc_compression = true` or uncompressed), reusing one `zstd.Decoder`.
// Caller frees each loaded document with `destroy_loaded` and `delete(docs, allocator)`.
@(require_results)
fetch_documents :: proc(
	data: []u8,
	doc_indices: []u32,
	opts := Load_Options{},
	allocator := context.allocator,
) -> (docs: []Loaded_Document, err: Error) #no_bounds_check {
	lim := effective_limits(opts.limits)
	info, herr := parse_file_header(data, lim, opts.skip_crc)
	if herr.kind != .None {
		return nil, herr
	}
	if len(doc_indices) == 0 {
		return nil, {}
	}
	out, derr := make([]Loaded_Document, len(doc_indices), allocator)
	if derr != nil {
		return nil, ierr(.Out_Of_Memory, "fetch_documents list")
	}
	loaded_n := 0
	defer if err.kind != .None {
		for i in 0 ..< loaded_n {
			destroy_loaded(&out[i])
		}
		delete(out, allocator)
	}

	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	ub, uerr := unpack_body(data, info, lim, &zdec, allocator)
	if uerr.kind != .None {
		return nil, uerr
	}
	defer unpacked_body_destroy(&ub)

	eff_opts := opts
	if ub.owned { eff_opts.borrow = false }
	dir_end := pad8(u64(FILE_HEADER_SIZE) + u64(info.doc_count) * DOC_DIR_ENTRY_SIZE)
	rem_lim := lim

	for doc_idx, i in doc_indices {
		if doc_idx >= info.doc_count {
			return nil, ierr(.Bad_Directory, "doc_index out of range", u64(doc_idx))
		}
		doc_off, doc_len, eerr := check_doc_dir_entry(ub.data, int(doc_idx), dir_end, ub.body_shift)
		if eerr.kind != .None {
			return nil, eerr
		}
		ld, un, uf, ua, ud, lerr := decode_doc_block(ub.data, doc_off, doc_len, &zdec, eff_opts, rem_lim, allocator, body_shift = ub.body_shift)
		if lerr.kind != .None {
			return nil, lerr
		}
		out[i] = ld
		loaded_n = i + 1
		debit_limits(&rem_lim, un, uf, ua, ud)
	}
	return out, {}
}
