package bstury

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Top-level `.bstury` container reader:
// - `peek`: zero-allocation header summary.
// - `load_document` / `load_document_at`: loads document 0 or document `k` in O(1) via the directory.
// - `load_documents`: loads all documents in a multi-doc stream with cumulative `Load_Limits` and one reused `zstd.Decoder`.
// - Supports both owned (`.Owns_Src`) and zero-copy borrowed (`opts.borrow = true`) loads, plus zstd tabular buffer adoption.

@(private = "file")
tape_flags_from_doc :: proc "contextless" (df: u32) -> (out: tape.Doc_Flags) {
	if df & DOC_FLAG_DATES                   != 0 { out += {.Dates} }
	if df & DOC_FLAG_TEMPLATES               != 0 { out += {.Templates} }
	if df & DOC_FLAG_STOPPED                 != 0 { out += {.Stopped} }
	if df & DOC_FLAG_TOLERATED               != 0 { out += {.Tolerated} }
	if df & DOC_FLAG_CUT                     != 0 { out += {.Cut} }
	if df & DOC_FLAG_DROPPED                 != 0 { out += {.Dropped} }
	if df & DOC_FLAG_FORMULAS                != 0 { out += {.Formulas} }
	if df & DOC_FLAG_MISSING_CACHED_FORMULAS != 0 { out += {.Missing_Cached_Formulas} }
	if df & DOC_FLAG_MERGED_CELLS            != 0 { out += {.Merged_Cells} }
	if df & DOC_FLAG_STYLED_CELLS            != 0 { out += {.Styled_Cells} }
	if df & DOC_FLAG_HIDDEN_CONTENT          != 0 { out += {.Hidden_Content} }
	if df & DOC_FLAG_TABLES                  != 0 { out += {.Tables} }
	if df & DOC_FLAG_DEFINED_NAMES           != 0 { out += {.Defined_Names} }
	if df & DOC_FLAG_AUTO_FILTER             != 0 { out += {.Auto_Filter} }
	return
}

// Parses and validates the 64-byte file header without allocating.
// When `prefix_only` is true, validates magic, version, flags, framing, codec, reserved bytes,
// and the header CRC-32C without requiring `data` to contain the full file or directory.
@(private)
parse_file_header :: proc "contextless" (data: []u8, lim: Load_Limits, skip_crc: bool, prefix_only := false) -> (info: File_Info, err: Error) #no_bounds_check {
	if len(data) < FILE_HEADER_SIZE {
		return {}, ierr(.Bad_Header, "file shorter than 64 B")
	}
	if !prefix_only && u64(len(data)) > lim.max_file_bytes {
		return {}, ierr(.Limit, "file_bytes")
	}
	if string(data[0:MAGIC_SIZE]) != MAGIC {
		return {}, ierr(.Bad_Magic, "bad magic")
	}
	ver := get_u16(data, 8)
	if ver != WIRE_VERSION {
		return {}, ierr(.Unsupported_Version, "unsupported wire version", 8)
	}
	flags := get_u16(data, 10)
	if flags & ~FILE_FLAGS_KNOWN != 0 {
		return {}, ierr(.Bad_Header, "unknown file flags", 10)
	}
	doc_count := get_u32(data, 12)
	if doc_count == 0 || doc_count > lim.max_docs {
		return {}, ierr(.Limit, "doc_count", 12)
	}
	file_size := get_u64(data, 16)
	if prefix_only {
		if file_size < FILE_HEADER_SIZE || file_size < u64(len(data)) {
			return {}, ierr(.Bad_Header, "file_size mismatch", 16)
		}
	} else if file_size != u64(len(data)) {
		return {}, ierr(.Bad_Header, "file_size mismatch", 16)
	}
	origin_fid := tape.Format_Id(get_u16(data, 24))
	framing_b := data[26]
	codec_b := data[27]
	if framing_b > u8(Framing.Concatenated) || codec_b > u8(Compression.Zstd) {
		return {}, ierr(.Bad_Header, "invalid header enum", 26)
	}
	for b in data[32:FILE_HEADER_SIZE] {
		if b != 0 {
			return {}, ierr(.Bad_Header, "non-zero header reserved bytes", 32)
		}
	}
	// Always verify header CRC unless caller explicitly passed `skip_crc = true`.
	if !skip_crc {
		want := get_u32(data, 28)
		hdr_copy: [FILE_HEADER_SIZE]u8
		copy(hdr_copy[:], data[:FILE_HEADER_SIZE])
		put_u32(hdr_copy[:], 28, 0)
		if crc32c(hdr_copy[:]) != want {
			return {}, ierr(.Bad_Checksum, "file header crc", 28)
		}
	}
	dir_end := u64(FILE_HEADER_SIZE) + u64(doc_count) * DOC_DIR_ENTRY_SIZE
	if prefix_only {
		if pad8(dir_end) > file_size {
			return {}, ierr(.Bad_Directory, "directory past EOF", FILE_HEADER_SIZE)
		}
	} else if pad8(dir_end) > u64(len(data)) {
		return {}, ierr(.Bad_Directory, "directory past EOF", FILE_HEADER_SIZE)
	}
	return File_Info {
		version          = ver,
		flags            = flags,
		doc_count        = doc_count,
		file_size        = file_size,
		origin_format_id = origin_fid,
		origin_framing   = Framing(framing_b),
		codec            = Compression(codec_b),
	}, {}
}

// Validates a `.bstury` 64-byte header on a streaming prefix without requiring the full container.
@(require_results)
peek_prefix :: proc "contextless" (data: []u8, lim := Load_Limits{}, skip_crc := false) -> (File_Info, Error) {
	return parse_file_header(data, effective_limits(lim), skip_crc, prefix_only = true)
}

@(private = "file")
Stream_Slot :: struct {
	present:  bool,
	raw:      []u8,
	owned:    bool,
	file_off: u64, // offset inside whole input `.bstury` buffer when uncompressed
}

@(private)
decode_doc_block :: proc(
	file_data: []u8,
	base_off: u64,
	blk_len: u64,
	zdec: ^zstd.Decoder,
	opts: Load_Options,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (loaded: Loaded_Document, used_nodes, used_facts: u32, used_arena, used_decomp: u64, err: Error) #no_bounds_check {
	if blk_len < DOC_HEADER_SIZE || blk_len % 8 != 0 {
		return {}, 0, 0, 0, 0, ierr(.Bad_Header, "doc block size", base_off)
	}
	blk := file_data[int(base_off) : int(base_off + blk_len)]
	if !opts.skip_crc {
		want_crc := get_u32(blk, 0)
		if crc32c(blk[4:]) != want_crc {
			return {}, 0, 0, 0, 0, ierr(.Bad_Checksum, "doc crc", base_off)
		}
	}
	doc_flags := get_u32(blk, 4)
	if doc_flags & ~DOC_FLAGS_KNOWN != 0 {
		return {}, 0, 0, 0, 0, ierr(.Bad_Header, "doc flags", base_off + 4)
	}
	node_count := get_u32(blk, 8)
	fact_count := get_u32(blk, 12)
	count_overflow := get_u32(blk, 16)
	origin_fid := tape.Format_Id(get_u16(blk, 20))
	dups_b := blk[22]
	if dups_b > u8(tape.Duplicates.Group) || blk[32] != 0 {
		return {}, 0, 0, 0, 0, ierr(.Bad_Header, "doc header reserved", base_off + 22)
	}
	doc_dups := tape.Duplicates(dups_b) if dups_b != 0 else tape.Duplicates.Last
	stream_count := int(blk[23])
	arena_bytes := get_u64(blk, 24)
	framing_b := blk[33]
	if framing_b > u8(Framing.Concatenated) {
		return {}, 0, 0, 0, 0, ierr(.Bad_Header, "doc framing", base_off + 33)
	}
	for b in blk[34:64] {
		if b != 0 { return {}, 0, 0, 0, 0, ierr(.Bad_Header, "doc header reserved", base_off + 34) }
	}
	if stream_count == 0 || stream_count > int(STREAM_KIND_MAX) {
		return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "stream_count", base_off + 23)
	}
	if node_count == 0 || node_count > lim.max_nodes {
		return {}, 0, 0, 0, 0, ierr(.Limit, "node_count", base_off + 8)
	}
	if fact_count > lim.max_facts {
		return {}, 0, 0, 0, 0, ierr(.Limit, "fact_count", base_off + 12)
	}
	if arena_bytes % 8 != 0 || arena_bytes > lim.max_arena_bytes || arena_bytes > u64(max(int)) {
		return {}, 0, 0, 0, 0, ierr(.Limit, "arena_bytes", base_off + 24)
	}

	table_end := u64(DOC_HEADER_SIZE) + u64(stream_count) * STREAM_ENTRY_SIZE
	if pad8(table_end) > blk_len {
		return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "stream table truncated", base_off)
	}

	// Parse stream table, enforce bounds/limits, and decompress zstd streams using shared `zdec`.
	slots: [STREAM_KIND_MAX + 1]Stream_Slot
	defer {
		for s in slots {
			if s.owned && len(s.raw) > 0 {
				delete(s.raw, allocator)
			}
		}
	}

	total_decomp := u64(0)
	cur := pad8(table_end)
	for i in 0 ..< stream_count {
		e_at := DOC_HEADER_SIZE + i * STREAM_ENTRY_SIZE
		kb := blk[e_at + 0]
		cb := blk[e_at + 1]
		if get_u16(blk, e_at + 2) != 0 || get_u32(blk, e_at + 4) != 0 ||
		   kb == 0 || kb > STREAM_KIND_MAX || cb > u8(Compression.Zstd) {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "stream entry", base_off + u64(e_at))
		}
		if slots[kb].present {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "duplicate stream kind", base_off + u64(e_at))
		}
		raw_len := get_u64(blk, e_at + 8)
		stored_len := get_u64(blk, e_at + 16)
		if cur > blk_len || stored_len > blk_len - cur {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "stream payload past block", base_off + cur)
		}
		if raw_len > lim.max_decompressed_bytes || total_decomp > lim.max_decompressed_bytes - raw_len {
			return {}, 0, 0, 0, 0, ierr(.Limit, "decompressed_bytes", base_off + cur)
		}
		total_decomp += raw_len
		stream_off := base_off + cur
		stored := blk[int(cur) : int(cur) + int(stored_len)]
		next_cur := pad8(cur + stored_len)
		if next_cur > blk_len {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "stream pad past block", base_off + cur)
		}
		cur = next_cur

		if Compression(cb) == .None {
			if stored_len != raw_len {
				return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "raw stream length mismatch", base_off + u64(e_at))
			}
			slots[kb] = {present = true, raw = stored, owned = false, file_off = stream_off}
		} else {
			if stored_len == 0 || raw_len > u64(max(int)) {
				return {}, 0, 0, 0, 0, ierr(.Decompress_Failed, "zstd stream size", base_off + u64(e_at))
			}
			max_win := clamp(raw_len, u64(256 * 1024), u64(128 * 1024 * 1024))
			out_buf: [dynamic]u8
			out_buf.allocator = allocator
			zopts := zstd.Options {
				max_output_size      = raw_len,
				max_window_size      = max_win,
				enforce_output_limit = true,
			}
			zerr := zstd.decompress_exact_with(zdec, stored, int(raw_len), &out_buf, allocator, zopts)
			if zerr != .None || u64(len(out_buf)) != raw_len {
				delete(out_buf)
				if zerr == .Out_Of_Memory {
					return {}, 0, 0, 0, 0, ierr(.Out_Of_Memory, "zstd decompress")
				}
				return {}, 0, 0, 0, 0, ierr(.Decompress_Failed, "zstd decompress", base_off + u64(e_at))
			}
			slots[kb] = {present = true, raw = out_buf[:], owned = true, file_off = 0}
		}
	}

	is_tabular := doc_flags & DOC_FLAG_TABULAR != 0
	has_facts := doc_flags & DOC_FLAG_HAS_FACTS != 0

	// Check upper bound on `arena_bytes` from actual stream lengths BEFORE allocating `doc_src` (DoS guard).
	max_possible_arena := u64(0)
	if is_tabular {
		max_possible_arena += pad8(u64(len(slots[u8(Stream_Kind.Tabular)].raw)))
	} else {
		max_possible_arena += u64(len(slots[u8(Stream_Kind.Dict)].raw))
		max_possible_arena += u64(len(slots[u8(Stream_Kind.Strings)].raw))
		max_possible_arena += u64(len(slots[u8(Stream_Kind.Bytes)].raw))
		max_possible_arena = pad8(max_possible_arena) + u64(len(slots[u8(Stream_Kind.Nums)].raw))
	}
	if has_facts {
		max_possible_arena += u64(len(slots[u8(Stream_Kind.Facts)].raw))
	}
	max_possible_arena = pad8(max_possible_arena)
	if arena_bytes > max_possible_arena {
		return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "arena_bytes exceeds streams", base_off + 24)
	}

	// Zero-copy borrow eligibility:
	// 1. Caller requested `opts.borrow == true` AND every arena-backing stream is uncompressed (`!owned`),
	//    so `doc.src` slices directly into `file_data` (0 arena alloc, 0 memcpy).
	// 2. Zstd tabular adoption: when `is_tabular && !has_facts && slots[.Tabular].owned`, adopt the
	//    decompressed tabular buffer directly as `doc.src` (0 extra arena alloc, 0 memcpy)!
	borrow_file := opts.borrow &&
		!slots[u8(Stream_Kind.Dict)].owned &&
		!slots[u8(Stream_Kind.Strings)].owned &&
		!slots[u8(Stream_Kind.Bytes)].owned &&
		!slots[u8(Stream_Kind.Nums)].owned &&
		!slots[u8(Stream_Kind.Tabular)].owned &&
		!slots[u8(Stream_Kind.Facts)].owned

	adopt_zstd_tab := !borrow_file && is_tabular && !has_facts && slots[u8(Stream_Kind.Tabular)].owned

	doc_src: []u8
	owns_src := false
	if borrow_file {
		doc_src = file_data
		owns_src = false
	} else if adopt_zstd_tab {
		// Transfer ownership of the zstd-decompressed tabular buffer directly to `doc_src`!
		doc_src = slots[u8(Stream_Kind.Tabular)].raw
		slots[u8(Stream_Kind.Tabular)].owned = false
		owns_src = true
	} else if arena_bytes > 0 {
		raw_src, serr := tape.alloc_exact(int(arena_bytes), 8, allocator)
		if serr != nil {
			return {}, 0, 0, 0, 0, ierr(.Out_Of_Memory, "doc src arena")
		}
		doc_src = raw_src
		owns_src = true
	}

	nodes: []tape.Node
	counts: []tape.Child_Count
	facts: []tape.Fact
	wide_tags: []spell.Number
	tab_ext: tape.Tabular_Ext
	markup_ext: tape.Markup_Ext
	sheet_map: tape.Sheet_Map
	have_tab, have_markup, have_sheet, has_archive := false, false, false, false
	origin: tape.Origin
	raw_source: []u8

	defer if err.kind != .None {
		if owns_src && len(doc_src) > 0 { delete(doc_src, allocator) }
		if len(nodes) > 0               { delete(nodes, allocator) }
		if len(counts) > 0              { delete(counts, allocator) }
		if len(facts) > 0               { delete(facts, allocator) }
		if len(wide_tags) > 0           { delete(wide_tags, allocator) }
		if have_tab {
			if len(tab_ext.tables) > 0 { delete(tab_ext.tables, allocator) }
			if len(tab_ext.keys) > 0   { delete(tab_ext.keys, allocator) }
			if len(tab_ext.slots) > 0  { delete(tab_ext.slots, allocator) }
		}
		if have_markup {
			if len(markup_ext.scopes) > 0 { delete(markup_ext.scopes, allocator) }
		}
		if have_sheet {
			if len(sheet_map.meta) > 0    { delete(sheet_map.meta, allocator) }
			if len(sheet_map.archive) > 0 { delete(sheet_map.archive, allocator) }
		}
		if len(raw_source) > 0 { delete(raw_source, allocator) }
	}

	src_end := u64(0)

	if is_tabular {
		ts := slots[u8(Stream_Kind.Tabular)]
		if !ts.present { return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "missing tabular stream") }
		tab_borrow := borrow_file || adopt_zstd_tab
		tab_off := ts.file_off if borrow_file else u64(0)
		dt, derr := decode_tabular_stream(ts.raw, node_count, count_overflow, doc_flags, doc_src, tab_borrow, tab_off, lim, opts.hash_seed, allocator)
		if derr.kind != .None { return {}, 0, 0, 0, 0, derr }
		nodes = dt.nodes
		counts = dt.counts
		tab_ext = dt.tab_ext
		have_tab = true
		src_end = dt.src_end
	} else {
		ts := slots[u8(Stream_Kind.Tree)]
		if !ts.present { return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "missing tree stream") }
		tree_st := Tree_Streams {
			dict_raw    = slots[u8(Stream_Kind.Dict)].raw,
			strings_raw = slots[u8(Stream_Kind.Strings)].raw,
			bytes_raw   = slots[u8(Stream_Kind.Bytes)].raw,
			nums_raw    = slots[u8(Stream_Kind.Nums)].raw,
			tree_raw    = ts.raw,
			dict_off    = slots[u8(Stream_Kind.Dict)].file_off,
			strings_off = slots[u8(Stream_Kind.Strings)].file_off,
			bytes_off   = slots[u8(Stream_Kind.Bytes)].file_off,
			nums_off    = slots[u8(Stream_Kind.Nums)].file_off,
		}
		var_n, var_c, se, derr := decode_tree_streams(tree_st, node_count, count_overflow, doc_flags, doc_src, borrow_file, lim, allocator)
		if derr.kind != .None { return {}, 0, 0, 0, 0, derr }
		nodes = var_n
		counts = var_c
		src_end = se
	}

	// Facts stream.
	present := tape.Facts{}
	if has_facts {
		fs := slots[u8(Stream_Kind.Facts)]
		if !fs.present { return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "missing facts stream") }
		df, ferr := decode_facts_stream(fs.raw, fact_count, node_count, doc_src, src_end, borrow_file, fs.file_off, lim, allocator)
		if ferr.kind != .None { return {}, 0, 0, 0, 0, ferr }
		facts = df.facts
		wide_tags = df.tag_numbers
		present = df.present
		src_end = df.src_end
	} else if fact_count != 0 {
		return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "fact_count without facts stream")
	}

	// In owned-arena mode, verify exact arena consumption and zero any 0..7 trailing pad bytes so
	// no uninitialized heap memory ever lives inside `doc.src`.
	if !borrow_file && !adopt_zstd_tab {
		if pad8(src_end) != arena_bytes {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "arena_bytes mismatch")
		}
		if arena_bytes > src_end {
			runtime.mem_zero(raw_data(doc_src)[int(src_end):], int(arena_bytes - src_end))
		}
	}

	// Markup namespaces.
	if slots[u8(Stream_Kind.Markup_Ns)].present {
		if have_tab { return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "markup ns with tabular") }
		m, merr := decode_markup_ns_stream(slots[u8(Stream_Kind.Markup_Ns)].raw, node_count, lim, allocator)
		if merr.kind != .None { return {}, 0, 0, 0, 0, merr }
		markup_ext = m
		have_markup = true
		present += {.Namespace}
	}
	if .Attribute in present || doc_flags & DOC_FLAG_NAMESPACED != 0 {
		present += {.Namespace}
	}

	// Optional tabular metadata (Dsv_Options + dups) for tree-encoded ragged/headerless tables.
	if slots[u8(Stream_Kind.Tabular_Meta)].present {
		if have_tab || have_markup {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "tabular meta conflict")
		}
		tm, tmerr := decode_tabular_meta_stream(slots[u8(Stream_Kind.Tabular_Meta)].raw)
		if tmerr.kind != .None { return {}, 0, 0, 0, 0, tmerr }
		tab_ext = tm
		have_tab = true
	}

	// Sheet map + optional archive.
	if slots[u8(Stream_Kind.Sheet)].present {
		sm, ha, smerr := decode_sheet_stream(slots[u8(Stream_Kind.Sheet)].raw, lim, allocator)
		if smerr.kind != .None { return {}, 0, 0, 0, 0, smerr }
		sheet_map = sm
		have_sheet = true
		has_archive = ha
	}

	// Optional raw source.
	if slots[u8(Stream_Kind.Raw_Source)].present {
		rs := &slots[u8(Stream_Kind.Raw_Source)]
		if rs.owned {
			raw_source = rs.raw
			rs.owned = false
		} else if len(rs.raw) > 0 {
			cp, cerr := tape.alloc_exact(len(rs.raw), 8, allocator)
			if cerr != nil { return {}, 0, 0, 0, 0, ierr(.Out_Of_Memory, "raw source") }
			copy(cp, rs.raw)
			raw_source = cp
		}
	}

	// Optional Origin.
	if slots[u8(Stream_Kind.Origin)].present {
		o, oerr := decode_origin_stream(slots[u8(Stream_Kind.Origin)].raw)
		if oerr.kind != .None { return {}, 0, 0, 0, 0, oerr }
		origin = o
	}

	// Assemble single `tape.Doc_Ext` if any extension is present.
	ext: ^tape.Doc_Ext
	if have_tab || have_markup || have_sheet || len(wide_tags) > 0 || origin != {} {
		ev := tape.Doc_Ext {
			tag_numbers = wide_tags,
			origin      = origin,
			sheet       = sheet_map,
		}
		if have_tab {
			ev.format = tab_ext
		} else if have_markup {
			ev.format = markup_ext
		}
		ex, eerr := tape.ext_make(ev, allocator)
		if eerr != nil {
			return {}, 0, 0, 0, 0, ierr(.Out_Of_Memory, "doc ext")
		}
		ext = ex
		// `ext_make` copied all slices (and took ownership of `.Heap` archive); free temporary slices now.
		if len(wide_tags) > 0 { delete(wide_tags, allocator); wide_tags = nil }
		if have_tab {
			if len(tab_ext.tables) > 0 { delete(tab_ext.tables, allocator) }
			if len(tab_ext.keys) > 0   { delete(tab_ext.keys, allocator) }
			if len(tab_ext.slots) > 0  { delete(tab_ext.slots, allocator) }
			have_tab = false
		}
		if have_markup {
			if len(markup_ext.scopes) > 0 { delete(markup_ext.scopes, allocator) }
			have_markup = false
		}
		if have_sheet {
			if len(sheet_map.meta) > 0 { delete(sheet_map.meta, allocator) }
			sheet_map = {}
			have_sheet = false
		}
	}

	tflags := tape_flags_from_doc(doc_flags)
	if owns_src {
		tflags += {.Owns_Src}
	}
	if doc_flags & DOC_FLAG_DATES != 0     { present += {.Tag} }
	if doc_flags & DOC_FLAG_TEMPLATES != 0 { present += {.Template_Syntax} }
	doc_fmt := format_for(doc_dups, doc_flags & DOC_FLAG_FOLD_CSS != 0, doc_flags & DOC_FLAG_EXT_TAGS != 0, doc_flags & DOC_FLAG_PLAIN_EXPRS != 0)
	doc := tape.Document {
		src        = doc_src,
		nodes      = nodes,
		counts     = counts,
		facts      = facts,
		present    = present,
		flags      = tflags,
		format     = doc_fmt,
		ext        = ext,
		root_close = u64(len(doc_src)) if borrow_file else src_end,
		allocator  = allocator,
	}

	return Loaded_Document {
		document = doc,
		meta = Doc_Meta {
			origin_format_id = origin_fid,
			origin_framing   = Framing(framing_b),
			is_tabular       = is_tabular,
			has_archive      = has_archive,
			has_raw_source   = len(raw_source) > 0,
		},
		raw_source = raw_source,
		allocator  = allocator,
	}, node_count, fact_count, arena_bytes, total_decomp, {}
}

// Inspects a `.bstury` container header without decoding or allocating.
@(require_results)
peek :: proc "contextless" (data: []u8, lim := Load_Limits{}, skip_crc := false) -> (File_Info, Error) {
	return parse_file_header(data, effective_limits(lim), skip_crc)
}

// Loads document 0 from a `.bstury` container.
@(require_results)
load_document :: proc(
	data: []u8,
	opts := Load_Options{},
	allocator := context.allocator,
) -> (Loaded_Document, Error) {
	return load_document_at(data, 0, opts, allocator)
}

// Loads document `doc_index` from a single- or multi-document `.bstury` container in O(1) time.
@(require_results)
load_document_at :: proc(
	data: []u8,
	doc_index: u32,
	opts := Load_Options{},
	allocator := context.allocator,
) -> (Loaded_Document, Error) #no_bounds_check {
	lim := effective_limits(opts.limits)
	info, herr := parse_file_header(data, lim, opts.skip_crc)
	if herr.kind != .None {
		return {}, herr
	}
	if doc_index >= info.doc_count {
		return {}, ierr(.Bad_Directory, "doc_index out of range", u64(doc_index))
	}
	entry_at := FILE_HEADER_SIZE + int(doc_index) * DOC_DIR_ENTRY_SIZE
	doc_off := get_u64(data, entry_at + 0)
	doc_len := get_u64(data, entry_at + 8)
	dir_end := pad8(u64(FILE_HEADER_SIZE) + u64(info.doc_count) * DOC_DIR_ENTRY_SIZE)
	if doc_off < dir_end || doc_off % 8 != 0 || doc_off > u64(len(data)) || doc_len > u64(len(data)) - doc_off {
		return {}, ierr(.Bad_Directory, "doc block out of bounds", u64(entry_at))
	}
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	ld, _, _, _, _, err := decode_doc_block(data, doc_off, doc_len, &zdec, opts, lim, allocator)
	return ld, err
}

// Loads every document in a `.bstury` container, reusing one `zstd.Decoder` and enforcing
// strictly non-overlapping directory entries plus cumulative `Load_Limits` across all documents.
@(require_results)
load_documents :: proc(
	data: []u8,
	opts := Load_Options{},
	allocator := context.allocator,
) -> (stream: Loaded_Stream, err: Error) #no_bounds_check {
	lim := effective_limits(opts.limits)
	info, herr := parse_file_header(data, lim, opts.skip_crc)
	if herr.kind != .None {
		return {}, herr
	}
	docs, derr := make([]Loaded_Document, int(info.doc_count), allocator)
	if derr != nil {
		return {}, ierr(.Out_Of_Memory, "doc list")
	}
	loaded_n := 0
	defer if err.kind != .None {
		for i in 0 ..< loaded_n {
			destroy_loaded(&docs[i])
		}
		delete(docs, allocator)
	}

	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	prev_end := pad8(u64(FILE_HEADER_SIZE) + u64(info.doc_count) * DOC_DIR_ENTRY_SIZE)
	rem_lim := lim

	for i in 0 ..< int(info.doc_count) {
		entry_at := FILE_HEADER_SIZE + i * DOC_DIR_ENTRY_SIZE
		doc_off := get_u64(data, entry_at + 0)
		doc_len := get_u64(data, entry_at + 8)
		// Enforce strictly non-overlapping monotonic doc blocks (blocks directory-aliasing bombs).
		if doc_off < prev_end || doc_off % 8 != 0 || doc_off > u64(len(data)) || doc_len > u64(len(data)) - doc_off {
			return {}, ierr(.Bad_Directory, "doc block out of bounds or overlapping", u64(entry_at))
		}
		ld, un, uf, ua, ud, lerr := decode_doc_block(data, doc_off, doc_len, &zdec, opts, rem_lim, allocator)
		if lerr.kind != .None {
			return {}, lerr
		}
		docs[i] = ld
		loaded_n = i + 1
		prev_end = pad8(doc_off + doc_len)

		// Debit cumulative stream budgets across documents.
		rem_lim.max_nodes -= min(rem_lim.max_nodes, un)
		rem_lim.max_facts -= min(rem_lim.max_facts, uf)
		rem_lim.max_arena_bytes -= min(rem_lim.max_arena_bytes, ua)
		rem_lim.max_decompressed_bytes -= min(rem_lim.max_decompressed_bytes, ud)
	}

	return Loaded_Stream {
		info      = info,
		docs      = docs,
		allocator = allocator,
	}, {}
}

// Frees a `Loaded_Document` and zeroes it.
destroy_loaded :: proc(loaded: ^Loaded_Document) {
	if loaded == nil {
		return
	}
	tape.destroy_document(&loaded.document)
	if len(loaded.raw_source) > 0 {
		delete(loaded.raw_source, loaded.allocator)
	}
	loaded^ = {}
}

// Frees a `Loaded_Stream` and all documents inside it, then zeroes it.
destroy_stream :: proc(stream: ^Loaded_Stream) {
	if stream == nil {
		return
	}
	for i in 0 ..< len(stream.docs) {
		destroy_loaded(&stream.docs[i])
	}
	if len(stream.docs) > 0 {
		delete(stream.docs, stream.allocator)
	}
	stream^ = {}
}
