package bstury

import "base:runtime"
import "core:hash"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Top-level `.bstury` container writer: `save_document` (single-document zero-double-copy path)
// and `save_documents` (multi-document O(1)-indexed stream).

@(private = "file")
Pending_Stream :: struct {
	kind:          Stream_Kind,
	raw:           []u8,
	owned_raw:     bool,
	no_compress:   bool,
	stored:        []u8,
	owned_stored:  bool,
	codec:         Compression,
}

@(private = "file")
Encoded_Streams :: struct {
	streams:        [10]Pending_Stream,
	ns:             int,
	origin_buf:     [24]u8,
	tab_meta_buf:   [8]u8,
	doc_flags:      u32,
	doc_dups:       tape.Duplicates,
	node_count:     u32,
	fact_count:     u32,
	count_overflow: u32,
	arena_bytes:    u64,
	origin_fid:     tape.Format_Id,
	any_zstd:       bool,
	block_size:     u64,
	// Backing owners freed on destroy.
	tb:             Tree_Buffers,
	have_tb:        bool,
	tab_out:        Tabular_Output,
	have_tab:       bool,
	allocator:      runtime.Allocator,
}

@(private = "file")
encoded_streams_destroy :: proc(es: ^Encoded_Streams) {
	for i in 0 ..< es.ns {
		s := es.streams[i]
		if s.owned_stored && len(s.stored) > 0 { delete(s.stored, es.allocator) }
		if s.owned_raw && len(s.raw) > 0       { delete(s.raw, es.allocator) }
	}
	if es.have_tb  { tree_buffers_destroy(&es.tb) }
	if es.have_tab { tabular_output_destroy(&es.tab_out) }
	es^ = {}
}

@(private = "file")
doc_flags_from_tape :: proc "contextless" (f: tape.Doc_Flags) -> (out: u32) {
	if .Stopped                 in f { out |= DOC_FLAG_STOPPED }
	if .Tolerated               in f { out |= DOC_FLAG_TOLERATED }
	if .Cut                     in f { out |= DOC_FLAG_CUT }
	if .Dropped                 in f { out |= DOC_FLAG_DROPPED }
	if .Formulas                in f { out |= DOC_FLAG_FORMULAS }
	if .Missing_Cached_Formulas in f { out |= DOC_FLAG_MISSING_CACHED_FORMULAS }
	if .Merged_Cells            in f { out |= DOC_FLAG_MERGED_CELLS }
	if .Styled_Cells            in f { out |= DOC_FLAG_STYLED_CELLS }
	if .Hidden_Content          in f { out |= DOC_FLAG_HIDDEN_CONTENT }
	if .Tables                  in f { out |= DOC_FLAG_TABLES }
	if .Defined_Names           in f { out |= DOC_FLAG_DEFINED_NAMES }
	if .Auto_Filter             in f { out |= DOC_FLAG_AUTO_FILTER }
	if .Preserve_Float          in f { out |= DOC_FLAG_PRESERVE_FLOAT }
	if .Dsv_Text_Coerce         in f { out |= DOC_FLAG_DSV_TEXT_COERCE }
	return
}

@(private = "file")
compute_doc_meta :: #force_inline proc "contextless" (doc: ^tape.Document, opts: Save_Options) -> (doc_flags: u32, doc_dups: tape.Duplicates, origin_fid: tape.Format_Id) {
	doc_flags = doc_flags_from_tape(doc.flags)
	if .Namespace in doc.present {
		doc_flags |= DOC_FLAG_NAMESPACED
	}
	origin_fid = opts.origin_format_id
	if doc.format != nil {
		doc_dups = doc.format.dups
		if .Fold_Css        in doc.format.caps { doc_flags |= DOC_FLAG_FOLD_CSS }
		if .Ext_Tags        in doc.format.caps { doc_flags |= DOC_FLAG_EXT_TAGS }
		if .Plain_Exprs     in doc.format.caps { doc_flags |= DOC_FLAG_PLAIN_EXPRS }
		if .Preserve_Float  in doc.format.caps { doc_flags |= DOC_FLAG_PRESERVE_FLOAT }
		if .Dsv_Text_Coerce in doc.format.caps { doc_flags |= DOC_FLAG_DSV_TEXT_COERCE }
		if origin_fid == 0 { origin_fid = doc.format.id }
	} else {
		doc_dups = .Last
	}
	if doc.ext != nil {
		if he, ok := doc.ext.format.(tape.Html_Ext); ok {
			doc_flags |= DOC_FLAG_HTML_EXT
			if he.infer     { doc_flags |= DOC_FLAG_HTML_INFER }
			if he.scripting { doc_flags |= DOC_FLAG_HTML_SCRIPTING }
		}
	}
	return
}

@(private = "file")
fill_doc_header :: #force_inline proc "contextless" (
	dst: []u8,
	doc_flags, node_count, fact_count, count_overflow: u32,
	origin_fid: tape.Format_Id,
	doc_dups: tape.Duplicates,
	ns: u8,
	arena_bytes: u64,
	framing: Framing,
) #no_bounds_check {
	put_u32(dst, 4, doc_flags)
	put_u32(dst, 8, node_count)
	put_u32(dst, 12, fact_count)
	put_u32(dst, 16, count_overflow)
	put_u16(dst, 20, u16(origin_fid))
	dst[22] = u8(doc_dups)
	dst[23] = ns
	put_u64(dst, 24, arena_bytes)
	dst[32] = 0
	dst[33] = u8(framing)
	put_u32(dst, 0, hash.crc32(dst[4:]))
}

// Encodes all streams of one document into caller-owned `es` (keeps internal slice pointers into
// `es.origin_buf` / `es.tab_meta_buf` valid with zero struct copies).
@(private = "file")
prepare_doc_streams :: proc(
	es: ^Encoded_Streams,
	doc: ^tape.Document,
	opts: Save_Options,
	allocator: runtime.Allocator,
	skip_tabular := false,
	skip_zstd := false,
) -> (err: Error) {
	es^ = {}
	if doc == nil || len(doc.nodes) == 0 {
		return ierr(.Bad_Data, "empty document")
	}
	if doc.partial != nil {
		return ierr(.Bad_Data, "partial document cannot be saved")
	}
	es.allocator = allocator
	defer if err.kind != .None {
		encoded_streams_destroy(es)
	}

	es.doc_flags, es.doc_dups, es.origin_fid = compute_doc_meta(doc, opts)
	node_remap: []u32

	push_stream :: proc(es: ^Encoded_Streams, ps: Pending_Stream) {
		es.streams[es.ns] = ps
		es.ns += 1
	}

	// Choose columnar tabular encoding for uniform flat tables, else general tree bytecode.
	used_tabular := false
	if !skip_tabular {
		if plan, ok := can_encode_tabular(doc); ok {
			var_tab, not_tab, terr := encode_tabular_document(doc, plan, opts, allocator)
			if terr.kind != .None {
				return terr
			}
			if !not_tab {
				used_tabular = true
				es.tab_out = var_tab
				es.have_tab = true
				if es.tab_out.has_dates     { es.doc_flags |= DOC_FLAG_DATES }
				if es.tab_out.has_templates { es.doc_flags |= DOC_FLAG_TEMPLATES }
				es.node_count = u32(len(doc.nodes))
				es.count_overflow = es.tab_out.count_overflow
				es.arena_bytes = es.tab_out.arena_bytes
				push_stream(es, Pending_Stream {
					kind = .Tabular,
					raw  = es.tab_out.payload[:es.tab_out.payload_len],
				})
			}
		}
	}

	if !used_tabular {
		var_tb, terr := encode_tree_document(doc, opts, allocator)
		if terr.kind != .None {
			return terr
		}
		es.tb = var_tb
		es.have_tb = true
		if es.tb.has_dates     { es.doc_flags |= DOC_FLAG_DATES }
		if es.tb.has_templates { es.doc_flags |= DOC_FLAG_TEMPLATES }
		es.node_count = es.tb.out_nodes
		es.count_overflow = es.tb.count_overflow
		node_remap = es.tb.node_remap

		if len(es.tb.dict.spans) > 0 {
			dcap := u64(len(es.tb.dict.bytes)) + u64(len(es.tb.dict.spans)) * 2 + 4
			if dcap > u64(max(int)) {
				return limit_err(.Memory, "dict encode exceeds int")
			}
			dict_buf, derr := make([dynamic]u8, 0, int(dcap), allocator)
			if derr != nil {
				return ierr(.Out_Of_Memory, "dict encode")
			}
			if !dict_encode(&es.tb.dict, &dict_buf) {
				delete(dict_buf)
				return ierr(.Out_Of_Memory, "dict encode")
			}
			push_stream(es, Pending_Stream {
				kind      = .Dict,
				raw       = dict_buf[:],
				owned_raw = true,
			})
			es.arena_bytes += u64(len(es.tb.dict.bytes))
		}
		if len(es.tb.strings) > 0 {
			push_stream(es, Pending_Stream {
				kind = .Strings,
				raw  = es.tb.strings[:],
			})
			es.arena_bytes += u64(len(es.tb.strings))
		}
		if len(es.tb.bytes) > 0 {
			push_stream(es, Pending_Stream {
				kind = .Bytes,
				raw  = es.tb.bytes[:],
			})
			es.arena_bytes += u64(len(es.tb.bytes))
		}
		if len(es.tb.nums) > 0 {
			push_stream(es, Pending_Stream {
				kind = .Nums,
				raw  = es.tb.nums[:],
			})
			es.arena_bytes = pad8(es.arena_bytes) + u64(len(es.tb.nums))
		}
		push_stream(es, Pending_Stream {
			kind = .Tree,
			raw  = es.tb.tree[:],
		})
		if te := doc_tabular_ext(doc); te != nil && encode_tabular_meta_stream(te, &es.tab_meta_buf) {
			push_stream(es, Pending_Stream {
				kind        = .Tabular_Meta,
				raw         = es.tab_meta_buf[:],
				no_compress = true,
			})
		}
	}

	// Facts stream.
	facts_out, ferr := encode_facts_stream(doc, opts, node_remap, allocator)
	if ferr.kind != .None {
		return ferr
	}
	if facts_out.fact_count > 0 {
		es.fact_count = facts_out.fact_count
		es.arena_bytes += facts_out.arena_bytes
		push_stream(es, Pending_Stream {
			kind      = .Facts,
			raw       = facts_out.payload[:],
			owned_raw = true,
		})
	}

	// Always 8-byte align `arena_bytes` so decoders can safely enforce `arena_bytes % 8 == 0`.
	es.arena_bytes = pad8(es.arena_bytes)

	// XML/HTML namespace scopes.
	if m := doc_markup_ext(doc); m != nil {
		ns_buf, nserr := encode_markup_ns_stream(m, allocator)
		if nserr.kind != .None {
			return nserr
		}
		if len(ns_buf) > 0 {
			push_stream(es, Pending_Stream {
				kind      = .Markup_Ns,
				raw       = ns_buf[:],
				owned_raw = true,
			})
		}
	}

	// Spreadsheet metadata + optional raw ZIP archive (never zstd-compressed when archive is present).
	if doc.ext != nil && (len(doc.ext.sheet.meta) > 0 || (opts.preserve_archive && len(doc.ext.sheet.archive) > 0)) {
		sh_buf, has_arch, sherr := encode_sheet_stream(doc.ext.sheet, opts.preserve_archive, allocator)
		if sherr.kind != .None {
			return sherr
		}
		if len(sh_buf) > 0 {
			push_stream(es, Pending_Stream {
				kind        = .Sheet,
				raw         = sh_buf[:],
				owned_raw   = true,
				no_compress = has_arch,
			})
		}
	}

	// Optional non-zero Origin.
	if doc.ext != nil && encode_origin_stream(doc.ext.origin, &es.origin_buf) {
		push_stream(es, Pending_Stream {
			kind        = .Origin,
			raw         = es.origin_buf[:],
			no_compress = true,
		})
	}

	// Adaptive per-stream zstd compression: skips tiny streams (< 48 B), ZIP archives, and incompressible payloads.
	want_zstd := opts.compression == .Zstd && !skip_zstd
	for i in 0 ..< es.ns {
		s := &es.streams[i]
		if want_zstd && !s.no_compress && len(s.raw) >= 48 {
			comp, cerr := zstd.compress(s.raw, zstd.Compress_Options{level = opts.compression_level, checksum = false}, allocator)
			if cerr != .None {
				if len(comp) > 0 { delete(comp, allocator) }
				if cerr == .Out_Of_Memory {
					return ierr(.Out_Of_Memory, "zstd compress")
				}
				return ierr(.Compress_Failed, "zstd compress")
			}
			if len(comp) < len(s.raw) {
				s.stored = comp
				s.owned_stored = true
				s.codec = .Zstd
				es.any_zstd = true
			} else {
				delete(comp, allocator)
				s.stored = s.raw
				s.codec = .None
			}
		} else {
			s.stored = s.raw
			s.codec = .None
		}
	}

	// Compute exact aligned Document Block size.
	blk_size := pad8(u64(DOC_HEADER_SIZE) + u64(es.ns) * STREAM_ENTRY_SIZE)
	for i in 0 ..< es.ns {
		blk_size = pad8(blk_size + u64(len(es.streams[i].stored)))
	}
	es.block_size = blk_size
	return {}
}

// Writes `es` directly into `dst` (exact slice `file[blk_off : blk_off + es.block_size]`), zeroing
// ONLY headers and 0..7 B alignment pad gaps, then computing the block CRC-32 in place.
@(private = "file")
write_doc_block_into :: proc(dst: []u8, es: ^Encoded_Streams, framing: Framing) #no_bounds_check {
	table_end := u64(DOC_HEADER_SIZE) + u64(es.ns) * STREAM_ENTRY_SIZE
	hdr_pad_end := pad8(table_end)
	// Zero doc header + stream table + header padding.
	runtime.mem_zero(raw_data(dst), int(hdr_pad_end))

	cur := hdr_pad_end
	for i in 0 ..< es.ns {
		s := es.streams[i]
		e_at := DOC_HEADER_SIZE + i * STREAM_ENTRY_SIZE
		dst[e_at + 0] = u8(s.kind)
		dst[e_at + 1] = u8(s.codec)
		put_u64(dst, e_at + 8, u64(len(s.raw)))
		put_u64(dst, e_at + 16, u64(len(s.stored)))
		if len(s.stored) > 0 {
			copy(dst[int(cur):], s.stored)
		}
		next := pad8(cur + u64(len(s.stored)))
		if next > cur + u64(len(s.stored)) {
			runtime.mem_zero(raw_data(dst)[int(cur) + len(s.stored):], int(next - (cur + u64(len(s.stored)))))
		}
		cur = next
	}

	fill_doc_header(dst, es.doc_flags, es.node_count, es.fact_count, es.count_overflow, es.origin_fid, es.doc_dups, u8(es.ns), es.arena_bytes, framing)
}

@(private = "file")
write_file_header :: proc(file: []u8, doc_count: u32, total: u64, origin_fid: tape.Format_Id, framing: Framing, any_zstd: bool, flags: u16 = 0) #no_bounds_check {
	runtime.mem_zero(raw_data(file), FILE_HEADER_SIZE)
	copy(file[0:MAGIC_SIZE], transmute([]u8)string(MAGIC))
	put_u16(file, 8, WIRE_VERSION)
	put_u16(file, 10, flags)
	put_u32(file, 12, doc_count)
	put_u64(file, 16, total)
	put_u16(file, 24, u16(origin_fid))
	file[26] = u8(framing)
	file[27] = u8(Compression.Zstd) if any_zstd else u8(Compression.None)
	put_u32(file, 28, 0)
	put_u32(file, 28, hash.crc32(file[:FILE_HEADER_SIZE]))
}

// Saves a single `tape.Document` as a self-contained `.bstury` binary container.
// Uses a single unzeroed output allocation with zero intermediate document-block copies.
@(require_results)
save_document :: proc(
	doc: ^tape.Document,
	opts := Save_Options{},
	allocator := context.allocator,
) -> (data: []u8, err: Error) #no_bounds_check {
	if doc == nil {
		return nil, ierr(.Bad_Option, "nil document")
	}
	if opts.origin_framing > .Concatenated || opts.compression > .Zstd {
		return nil, ierr(.Bad_Option, "invalid save option enum")
	}

	// Zero-copy fast path for single-document uncompressed uniform tables with no trailing metadata streams:
	// writes `STREAM_TABULAR` directly at byte offset 168 of the final file buffer (0 intermediate copy).
	tried_tabular := false
	if opts.compression == .None && doc.partial == nil && len(doc.nodes) > 0 &&
	   len(doc.facts) == 0 && !(opts.preserve_styles && .Styles in doc.flags) &&
	   (doc.ext == nil || (len(doc.ext.sheet.meta) == 0 && !(opts.preserve_archive && len(doc.ext.sheet.archive) > 0) && doc.ext.origin == {})) {
		if plan, ok := can_encode_tabular(doc); ok {
			tried_tabular = true
			BLK_OFF :: 80 // FILE_HEADER_SIZE (64) + DOC_DIR_ENTRY_SIZE (16)
			HDR_LEN :: DOC_HEADER_SIZE + STREAM_ENTRY_SIZE // 88 (already 8-byte aligned)
			PREFIX  :: BLK_OFF + HDR_LEN // 168
			tab_out, not_tab, terr := encode_tabular_document(doc, plan, opts, allocator, prefix_bytes = PREFIX)
			if terr.kind != .None {
				return nil, terr
			}
			if !not_tab {
				file := tab_out.payload
				total := u64(len(file))
				blk_size := total - BLK_OFF
				doc_flags, doc_dups, origin_fid := compute_doc_meta(doc, opts)
				if tab_out.has_dates     { doc_flags |= DOC_FLAG_DATES }
				if tab_out.has_templates { doc_flags |= DOC_FLAG_TEMPLATES }

				put_u64(file, FILE_HEADER_SIZE + 0, BLK_OFF)
				put_u64(file, FILE_HEADER_SIZE + 8, blk_size)

				dst := file[BLK_OFF:]
				runtime.mem_zero(raw_data(dst), HDR_LEN)
				dst[DOC_HEADER_SIZE + 0] = u8(Stream_Kind.Tabular)
				dst[DOC_HEADER_SIZE + 1] = u8(Compression.None)
				put_u64(dst, DOC_HEADER_SIZE + 8, u64(tab_out.payload_len))
				put_u64(dst, DOC_HEADER_SIZE + 16, u64(tab_out.payload_len))
				fill_doc_header(dst, doc_flags, u32(len(doc.nodes)), 0, tab_out.count_overflow, origin_fid, doc_dups, 1, pad8(tab_out.arena_bytes), opts.origin_framing)

				write_file_header(file, 1, total, origin_fid, opts.origin_framing, false)
				return file, {}
			}
		}
	}

	es: Encoded_Streams
	if perr := prepare_doc_streams(&es, doc, opts, allocator, skip_tabular = tried_tabular); perr.kind != .None {
		return nil, perr
	}
	defer encoded_streams_destroy(&es)

	blk_off := pad8(u64(FILE_HEADER_SIZE) + u64(DOC_DIR_ENTRY_SIZE)) // 80 (already 8-byte aligned)
	total := blk_off + es.block_size
	if total > u64(max(int)) {
		return nil, ierr(.Limit, "file exceeds int")
	}

	// Single unzeroed allocation for the complete `.bstury` file.
	file, ferr := tape.alloc_exact(int(total), 8, allocator)
	if ferr != nil {
		return nil, ierr(.Out_Of_Memory, "file buffer")
	}

	put_u64(file, FILE_HEADER_SIZE + 0, blk_off)
	put_u64(file, FILE_HEADER_SIZE + 8, es.block_size)
	write_doc_block_into(file[int(blk_off) : int(blk_off + es.block_size)], &es, opts.origin_framing)
	write_file_header(file, 1, total, es.origin_fid, opts.origin_framing, es.any_zstd)
	return file, {}
}

// Saves one or more `tape.Document` values into a single `.bstury` multi-document container
// with an O(1) random-access document directory.
@(require_results)
save_documents :: proc(
	docs: []tape.Document,
	opts := Save_Options{},
	allocator := context.allocator,
) -> (data: []u8, err: Error) {
	if len(docs) == 0 {
		return nil, ierr(.Bad_Option, "empty document slice")
	}
	if opts.origin_framing > .Concatenated || opts.compression > .Zstd {
		return nil, ierr(.Bad_Option, "invalid save option enum")
	}
	if len(docs) == 1 {
		return save_document(&docs[0], opts, allocator)
	}
	if u64(len(docs)) > u64(max(u32)) {
		return nil, limit_err(.Nodes, "too many documents")
	}

	blocks, berr := make([][]u8, len(docs), allocator)
	if berr != nil {
		return nil, ierr(.Out_Of_Memory, "block table")
	}
	defer {
		for b in blocks {
			if len(b) > 0 { delete(b, allocator) }
		}
		delete(blocks, allocator)
	}

	// For multi-document containers with Zstd and no raw ZIP archive, compress the entire
	// directory + document-block body in one Zstd frame so tiny records deduplicate across docs.
	has_archive := false
	if opts.preserve_archive {
		for &d in docs {
			if d.ext != nil && len(d.ext.sheet.archive) > 0 {
				has_archive = true
				break
			}
		}
	}
	use_body_zstd := opts.compression == .Zstd && !has_archive && !opts.per_doc_compression

	any_zstd := false
	first_fid := tape.Format_Id(0)
	dir_end := u64(FILE_HEADER_SIZE) + u64(len(docs)) * DOC_DIR_ENTRY_SIZE
	total := pad8(dir_end)

	es: Encoded_Streams
	for i in 0 ..< len(docs) {
		if perr := prepare_doc_streams(&es, &docs[i], opts, allocator, skip_zstd = use_body_zstd); perr.kind != .None {
			return nil, perr
		}
		if i == 0 {
			first_fid = es.origin_fid
		}
		if es.any_zstd {
			any_zstd = true
		}
		if es.block_size > u64(max(int)) || total > u64(max(int)) - pad8(es.block_size) {
			encoded_streams_destroy(&es)
			return nil, limit_err(.Memory, "file exceeds int")
		}
		blk, aerr := tape.alloc_exact(int(es.block_size), 8, allocator)
		if aerr != nil {
			encoded_streams_destroy(&es)
			return nil, ierr(.Out_Of_Memory, "doc block")
		}
		write_doc_block_into(blk, &es, opts.origin_framing)
		encoded_streams_destroy(&es)
		blocks[i] = blk
		total = pad8(total + u64(len(blk)))
	}

	file, ferr := tape.alloc_exact(int(total), 8, allocator)
	if ferr != nil {
		return nil, ierr(.Out_Of_Memory, "file buffer")
	}
	if pad8(dir_end) > dir_end {
		runtime.mem_zero(raw_data(file)[int(dir_end):], int(pad8(dir_end) - dir_end))
	}
	cur := pad8(dir_end)
	for b, i in blocks {
		entry_at := FILE_HEADER_SIZE + i * DOC_DIR_ENTRY_SIZE
		put_u64(file, entry_at + 0, cur)
		put_u64(file, entry_at + 8, u64(len(b)))
		copy(file[int(cur):], b)
		next := pad8(cur + u64(len(b)))
		if next > cur + u64(len(b)) {
			runtime.mem_zero(raw_data(file)[int(cur) + len(b):], int(next - cur - u64(len(b))))
		}
		cur = next
	}
	if use_body_zstd {
		raw_body := file[FILE_HEADER_SIZE:]
		comp, cerr := zstd.compress(raw_body, zstd.Compress_Options{level = opts.compression_level, checksum = false}, allocator)
		if cerr != .None {
			if len(comp) > 0 { delete(comp, allocator) }
			delete(file, allocator)
			if cerr == .Out_Of_Memory {
				return nil, ierr(.Out_Of_Memory, "zstd body compress")
			}
			return nil, ierr(.Compress_Failed, "zstd body compress")
		}
		if u64(len(comp)) + 8 < u64(len(raw_body)) {
			out_len := u64(FILE_HEADER_SIZE) + 8 + u64(len(comp))
			if out_len <= u64(max(int)) {
				out, oerr := tape.alloc_exact(int(out_len), 8, allocator)
				if oerr != nil {
					delete(comp, allocator)
					delete(file, allocator)
					return nil, ierr(.Out_Of_Memory, "file buffer")
				}
				put_u64(out, FILE_HEADER_SIZE, u64(len(raw_body)))
				copy(out[FILE_HEADER_SIZE + 8:], comp)
				write_file_header(out, u32(len(docs)), out_len, first_fid, opts.origin_framing, true, FILE_FLAG_BODY_ZSTD)
				delete(comp, allocator)
				delete(file, allocator)
				return out, {}
			}
		}
		delete(comp, allocator)
	}
	write_file_header(file, u32(len(docs)), total, first_fid, opts.origin_framing, any_zstd)
	return file, {}
}
