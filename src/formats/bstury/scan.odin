package bstury

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Demand-driven document block scanner for `.bstury`:
// - Dispatches flat tabular demands to `scan_tabular_stream` (column & row-range pruning).
// - Dispatches non-deep tree demands to `scan_tree_streams` (zero-alloc subtree skipping + `stop_early`).
// - Falls back cleanly to `decode_doc_block_parsed_cold` + `populate_full_partial` for complex demands
//   (`Descend`, overlapping prefix+child paths, `.All`/`.Group` dups, `facts = true` with facts,
//   or tabular cases where explicit key nodes would exceed full `Tabular_Ext` node count).
// - Enforces Goal 1: without `read.stop_early`, every unkept column, subtree, and side stream is
//   still validated identically to `validate`.

// Validates all optional side streams (`Facts`, `Markup_Ns`, `Tabular_Meta`, `Sheet`, `Origin`) with
// zero retained allocations so Goal 1 holds even when those streams are not demanded.
@(private)
validate_side_streams :: proc(
	slots: ^[STREAM_KIND_MAX + 1]Stream_Slot,
	present_mask: u16,
	is_tabular: bool,
	has_facts: bool,
	fact_count: u32,
	node_count: u32,
	lim: Load_Limits,
	allocator: runtime.Allocator,
) -> (err: Error) {
	if has_facts {
		if present_mask & (u16(1) << u8(Stream_Kind.Facts)) == 0 {
			return ierr(.Bad_Stream, "missing facts stream")
		}
		fs := slots[u8(Stream_Kind.Facts)]
		_, ferr := decode_facts_stream(fs.raw, fact_count, node_count, nil, 0, true, fs.file_off, lim, allocator, validate_only = true)
		if ferr.kind != .None { return ferr }
	} else if fact_count != 0 {
		return ierr(.Bad_Stream, "fact_count without facts stream")
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Markup_Ns)) != 0 {
		if is_tabular { return ierr(.Bad_Stream, "markup ns with tabular") }
		m, merr := decode_markup_ns_stream(slots[u8(Stream_Kind.Markup_Ns)].raw, node_count, lim, allocator)
		if merr.kind != .None { return merr }
		if len(m.scopes) > 0 { delete(m.scopes, allocator) }
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Tabular_Meta)) != 0 {
		if is_tabular || present_mask & (u16(1) << u8(Stream_Kind.Markup_Ns)) != 0 {
			return ierr(.Bad_Stream, "tabular meta conflict")
		}
		_, tmerr := decode_tabular_meta_stream(slots[u8(Stream_Kind.Tabular_Meta)].raw)
		if tmerr.kind != .None { return tmerr }
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Sheet)) != 0 {
		_, _, smerr := decode_sheet_stream(slots[u8(Stream_Kind.Sheet)].raw, lim, allocator, validate_only = true, borrow = true)
		if smerr.kind != .None { return smerr }
	}
	if present_mask & (u16(1) << u8(Stream_Kind.Origin)) != 0 {
		_, oerr := decode_origin_stream(slots[u8(Stream_Kind.Origin)].raw)
		if oerr.kind != .None { return oerr }
	}
	return {}
}

// Decodes a document block guided by `demand`, falling back to `decode_doc_block_parsed` + `populate_full_partial`
// whenever the demand shape is not handled by a specialized pruning scanner (reusing header parse and any zstd buffers).
@(private)
scan_doc_block :: proc(
	file_data: []u8,
	base_off: u64,
	blk_len: u64,
	zdec: ^zstd.Decoder,
	demand: ^tape.Demand,
	read: tape.Read_Options,
	opts: Load_Options,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	opts_dups := tape.Duplicates.Default,
	body_shift: u64 = 0,
) -> (loaded: Loaded_Document, used_nodes, used_facts: u32, used_arena, used_decomp: u64, err: Error) #no_bounds_check {
	if demand == nil {
		return {}, 0, 0, 0, 0, ierr(.Bad_Option, "demand")
	}
	if demand.deep_back {
		return {}, 0, 0, 0, 0, ierr(.Bad_Option, "path")
	}
	eff_opts := opts
	if body_shift != 0 {
		eff_opts.borrow = false
	}
	p: Parsed_Doc_Block = ---
	herr := parse_doc_block_header(&p, file_data, base_off, blk_len, eff_opts, lim, false, body_shift)
	if herr.kind != .None {
		return {}, 0, 0, 0, 0, herr
	}
	defer if p.zstd_mask != 0 {
		free_zstd_slots(&p.slots, &p.zmeta, p.zstd_mask, allocator)
	}

	doc_fmt := format_for(p.doc_dups, p.doc_flags & DOC_FLAG_FOLD_CSS != 0, p.doc_flags & DOC_FLAG_EXT_TAGS != 0, p.doc_flags & DOC_FLAG_PLAIN_EXPRS != 0)
	eff_dups := tape.read_dups(doc_fmt, opts_dups)

	can_try_tab := p.is_tabular && tape.is_flat_table_demand(demand, eff_dups, 0, false, allow_facts = !p.has_facts, whole_only = false)
	can_try_tree := !p.is_tabular && can_scan_tree_fast(demand, eff_dups, p.has_facts, p.present_mask & (u16(1) << u8(Stream_Kind.Markup_Ns)) != 0)

	if !can_try_tab && !can_try_tree {
		return scan_fallback_full(file_data, &p, zdec, demand, eff_opts, lim, allocator, opts_dups)
	}

	need_zstd_mask := p.zstd_mask & (u16(1) << u8(Stream_Kind.Tabular)) if p.is_tabular else p.zstd_mask & (
		(u16(1) << u8(Stream_Kind.Dict)) |
		(u16(1) << u8(Stream_Kind.Strings)) |
		(u16(1) << u8(Stream_Kind.Bytes)) |
		(u16(1) << u8(Stream_Kind.Nums)) |
		(u16(1) << u8(Stream_Kind.Tree))
	)
	if need_zstd_mask != 0 {
		if derr := decompress_stream_slots(&p.slots, &p.zmeta, need_zstd_mask, zdec, allocator); derr.kind != .None {
			return {}, 0, 0, 0, 0, derr
		}
	}

	doc: tape.Document
	handled, stopped: bool
	used_n: u32
	used_a: u64
	terr: Error
	if can_try_tab {
		ts := &p.slots[u8(Stream_Kind.Tabular)]
		borrow_tab := eff_opts.borrow && !ts.owned
		adopt_tab := !borrow_tab && ts.owned && p.zmeta[u8(Stream_Kind.Tabular)].owned_cap == len(ts.raw)
		doc, handled, stopped, used_n, used_a, terr = scan_tabular_stream(
			file_data, ts, &p.zmeta[u8(Stream_Kind.Tabular)],
			p.node_count, p.count_overflow, p.doc_flags, p.doc_dups, opts_dups,
			demand, read, borrow_tab, adopt_tab, lim, allocator,
		)
	} else {
		if p.present_mask & (u16(1) << u8(Stream_Kind.Tree)) == 0 {
			return {}, 0, 0, 0, 0, ierr(.Bad_Stream, "missing tree stream")
		}
		TREE_ARENA_MASK :: (u16(1) << u8(Stream_Kind.Dict)) |
			(u16(1) << u8(Stream_Kind.Strings)) |
			(u16(1) << u8(Stream_Kind.Bytes)) |
			(u16(1) << u8(Stream_Kind.Nums))
		borrow_tree := eff_opts.borrow && (p.zstd_mask & TREE_ARENA_MASK == 0)
		tree_st := Tree_Streams {
			dict_raw    = slot_raw(&p.slots, p.present_mask, .Dict),
			strings_raw = slot_raw(&p.slots, p.present_mask, .Strings),
			bytes_raw   = slot_raw(&p.slots, p.present_mask, .Bytes),
			nums_raw    = slot_raw(&p.slots, p.present_mask, .Nums),
			tree_raw    = p.slots[u8(Stream_Kind.Tree)].raw,
			dict_off    = slot_off(&p.slots, p.present_mask, .Dict),
			strings_off = slot_off(&p.slots, p.present_mask, .Strings),
			bytes_off   = slot_off(&p.slots, p.present_mask, .Bytes),
			nums_off    = slot_off(&p.slots, p.present_mask, .Nums),
		}
		doc, handled, stopped, used_n, used_a, terr = scan_tree_streams(
			file_data, tree_st,
			p.node_count, p.count_overflow, p.doc_flags, eff_dups,
			demand, read, borrow_tree, lim, allocator,
		)
	}
	if terr.kind != .None {
		return {}, 0, 0, 0, 0, terr
	}
	if handled {
		if !stopped {
			rem_zstd := p.zstd_mask & ~need_zstd_mask
			if rem_zstd != 0 {
				if derr := decompress_stream_slots(&p.slots, &p.zmeta, rem_zstd, zdec, allocator); derr.kind != .None {
					tape.destroy_document(&doc)
					return {}, 0, 0, 0, 0, derr
				}
			}
			if serr := validate_side_streams(&p.slots, p.present_mask, p.is_tabular, p.has_facts, p.fact_count, p.node_count, lim, allocator); serr.kind != .None {
				tape.destroy_document(&doc)
				return {}, 0, 0, 0, 0, serr
			}
		}
		return Loaded_Document {
			document  = doc,
			meta      = Doc_Meta{origin_format_id = p.origin_fid, is_tabular = p.is_tabular, has_archive = false},
			allocator = allocator,
		}, used_n, 0, used_a, p.total_decomp, {}
	}

	// Fallback reuses the already-parsed header and already-decompressed zstd buffers (no second CRC or zstd pass).
	return scan_fallback_full(file_data, &p, zdec, demand, eff_opts, lim, allocator, opts_dups)
}

@(private = "file")
scan_fallback_full :: proc(
	file_data: []u8,
	p: ^Parsed_Doc_Block,
	zdec: ^zstd.Decoder,
	demand: ^tape.Demand,
	opts: Load_Options,
	lim: Load_Limits,
	allocator: runtime.Allocator,
	opts_dups := tape.Duplicates.Default,
) -> (loaded: Loaded_Document, used_nodes, used_facts: u32, used_arena, used_decomp: u64, err: Error) {
	ld, un, uf, ua, ud, lerr := decode_doc_block_parsed_cold(file_data, p, zdec, opts, lim, allocator)
	if lerr.kind != .None {
		return {}, 0, 0, 0, 0, lerr
	}
	if perr := populate_full_partial(&ld.document, demand, allocator, opts_dups); perr.kind != .None {
		destroy_loaded(&ld)
		return {}, 0, 0, 0, 0, perr
	}
	return ld, un, uf, ua, ud, {}
}

// Delegates full-document `Demand` evaluation directly to `lib/ops/build.query`.
@(private = "file")
populate_full_partial :: proc(doc: ^tape.Document, demand: ^tape.Demand, allocator: runtime.Allocator, opts_dups := tape.Duplicates.Default) -> Error {
	if doc == nil || demand == nil {
		return ierr(.Bad_Option, "demand")
	}
	dups := tape.read_dups(doc.format, opts_dups)
	if len(demand.paths) == 0 {
		p, perr := tape.partial_block(0, 0, 0, 0, 0, dups, allocator)
		if perr != nil { return ierr(.Out_Of_Memory, "scan partial") }
		p.facts = demand.facts
		doc.partial = p
		return {}
	}
	// Normalize `.All`/`.Refuse` to `tape.read_dups` (matching prior `populate_full_partial`) so `ops_build.query` accepts the doc.
	saved_fmt := doc.format
	q_dups := dups
	if q_dups == .All || q_dups == .Refuse {
		q_dups = .Last
	}
	if doc.format != nil && (doc.format.dups == .All || doc.format.dups == .Refuse) {
		doc.format = &SPEC_FORMATS[.Bstury]
	}
	qdoc, qerr := ops_build.query(tape.Reader{doc = doc}, demand, {dups = q_dups}, allocator)
	doc.format = saved_fmt
	if qerr != nil {
		if _, oom := qerr.(runtime.Allocator_Error); oom {
			return ierr(.Out_Of_Memory, "scan query")
		}
		return ierr(.Bad_Option, "scan query")
	}
	if qdoc.partial != nil {
		qdoc.partial.dups = dups
		qdoc.partial.facts = demand.facts
		doc.partial = qdoc.partial
	}
	return {}
}
