package stury

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"

// Store CRUD & maintenance operations: `store_put`, `store_get`, `store_rm`, `store_mv`,
// `store_ls`, `store_stat`, and `store_compact`.

Store_Put_Options :: struct {
	spec:         engine.Spec,
	framing:      engine.Framing,
	has_framing:  bool,
	alias:        string,
	tags:         []string,
	keep_raw:     Keep_Raw_Policy,
	infer:        bool,
	no_header:    bool,
	delimiter:    u8,
	dups:         tape.Duplicates,
	budget:       tape.Budget,
	source_path:  string,
	source_mtime: i64,
	source_size:  u64,
	source_hash:  u64,
	is_sync:      bool,
}

Store_Ls_Options :: struct {
	prefix:         string,
	globs:          []string,
	compiled_globs: []spell.Glob,
}

Store_Stat_Info :: struct {
	is_file:            bool,
	file:               query.Store_File_Entry,
	manifest_gen:       u64,
	file_count:         u64,
	index_count:        u64,
	total_rows:         u64,
	total_bytes:        u64,
	total_bstury_bytes: u64,
	raw_count:          u64,
	raw_cap_bytes:      u64,
	allocator:          runtime.Allocator,
}

store_stat_destroy :: proc(st: ^Store_Stat_Info) {
	if st == nil { return }
	if st.is_file {
		query.destroy_file_entry(&st.file, st.allocator)
	}
	st^ = {}
}

Store_Compact_Stats :: struct {
	blobs_removed:   u64,
	indexes_removed: u64,
	indexes_merged:  u64,
	temps_removed:   u64,
	bytes_reclaimed: u64,
}

@(private)
Ingested_Blob :: struct {
	bstury_bytes:       []u8,
	origin_format:      tape.Format_Id,
	origin_framing:     u8,
	origin_compression: u8,
	record_mode:        query.Store_Record_Mode,
	row_count:          u64,
	byte_size:          u64,
	root_kind:          tape.Kind,
	columns:            []string,
	is_binary:          bool,
	allocator:          runtime.Allocator,
}

@(private)
destroy_ingested_blob :: proc(ib: ^Ingested_Blob) {
	if ib == nil { return }
	if len(ib.bstury_bytes) > 0 { delete(ib.bstury_bytes, ib.allocator) }
	for c in ib.columns {
		if len(c) > 0 { delete(c, ib.allocator) }
	}
	if len(ib.columns) > 0 { delete(ib.columns, ib.allocator) }
	ib^ = {}
}

@(private)
extract_doc_columns :: proc(doc: ^tape.Document, allocator: runtime.Allocator) -> (cols: []string, rows: u64, ok: bool) {
	if doc == nil || len(doc.nodes) == 0 {
		return nil, 0, true
	}
	if doc.ext != nil {
		if tab, is_tab := &doc.ext.format.(tape.Tabular_Ext); is_tab && len(tab.tables) == 1 {
			tbl := tab.tables[0]
			if tbl.node == tape.ROOT && tbl.keys_n > 0 && u64(tbl.keys_lo) + u64(tbl.keys_n) <= u64(len(tab.keys)) {
				out, merr := make([]string, int(tbl.keys_n), allocator)
				if merr != nil { return nil, 0, false }
				scratch := make([dynamic]u8, 0, 64, allocator)
				defer delete(scratch)
				for i in 0 ..< int(tbl.keys_n) {
					kt := tab.keys[int(tbl.keys_lo) + i]
					ks, st := tape.decode_text_into(doc, kt, &scratch)
					if st != .Ok {
						for j in 0 ..< i { delete(out[j], allocator) }
						delete(out, allocator)
						return nil, 0, false
					}
					cl, cerr := strings.clone(ks, allocator)
					if cerr != nil {
						for j in 0 ..< i { delete(out[j], allocator) }
						delete(out, allocator)
						return nil, 0, false
					}
					out[i] = cl
				}
				return out, u64(tape.child_count(doc, tape.ROOT, doc.nodes[tape.ROOT])), true
			}
		}
	}
	return nil, 1, true
}

@(private)
store_tape_opts_for :: proc "contextless" (fe: engine.Format_Entry, opts: Store_Put_Options) -> tape.Options {
	ro := tape.Options{budget = opts.budget, dups = opts.dups}
	#partial switch fe.family {
	case .Dsv:
		if opts.delimiter != 0 || opts.infer || opts.no_header {
			ro.format = tape.Dsv_Options {
				delimiter = opts.delimiter,
				infer     = opts.infer,
				no_header = opts.no_header,
			}
		}
	case .Xml, .Html:
		if opts.infer {
			ro.format = tape.Xml_Options{infer = true}
		}
	case .Sheet:
		if opts.no_header {
			ro.format = tape.Sheet_Options{no_header = true}
		}
	}
	return ro
}

// Enables per-doc compression only for modest doc counts or medium/large docs; large streams of
// tiny records (e.g. 100k-line NDJSON) use monolithic `FILE_FLAG_BODY_ZSTD` to avoid frame inflation.
@(private)
store_framed_per_doc_compression :: proc "contextless" (doc_count: int, total_bytes: int) -> bool {
	return doc_count <= 64 || total_bytes / max(doc_count, 1) >= 4096
}

// Collects all framed documents via `engine.records_open` and saves them into one multi-doc `.bstury`
// blob, using per-doc compression for modest counts or large docs and monolithic Zstd otherwise.
@(private)
ingest_framed_docs :: proc(
	plain: []u8,
	fe: engine.Format_Entry,
	fr: engine.Framing,
	ro: tape.Options,
	allocator: runtime.Allocator,
) -> (ib: Ingested_Blob, err: Store_Error) {
	tfr, is_framed := engine.to_tape_framing(fr)
	if !is_framed {
		tfr = .Concatenated
	}
	rec_it, oerr := engine.records_open(plain, fe.spec, tfr, ro, nil, allocator)
	if oerr != nil {
		return {}, serr_from_tape_parse(oerr, plain, fe.format, "failed to open framed record stream", allocator)
	}
	defer tape.destroy_records(rec_it)

	docs := make([dynamic]tape.Document, 0, 16, allocator)
	defer {
		for &d in docs { tape.destroy_document(&d) }
		delete(docs)
	}

	batch: [16]tape.Record
	for {
		n := tape.records_next(rec_it, batch[:], allocator)
		for i in 0 ..< n {
			r := batch[i]
			if r.err != nil {
				return {}, serr_from_tape_parse(r.err, plain, fe.format, "parse error inside framed document stream", allocator)
			}
			slice_bytes := plain[r.lo:r.hi]
			doc, berr := engine.build(slice_bytes, fe.spec, ro, allocator, decompress = false)
			if berr != nil {
				return {}, serr_from_tape_parse(berr, slice_bytes, fe.format, "failed to parse framed record", allocator)
			}
			if _, aerr := append(&docs, doc); aerr != nil {
				tape.destroy_document(&doc)
				return {}, serr_static(.Out_Of_Memory, "out of memory collecting framed docs")
			}
		}
		if n < len(batch) {
			break
		}
	}
	if rec_it.err != nil {
		return {}, serr_from_tape_parse(rec_it.err, plain, fe.format, "trailing parse error in framed document stream", allocator)
	}
	if len(docs) == 0 {
		return {}, serr_static(.Parse_Error, "input contains no documents")
	}

	sopts := engine.Bstury_Save_Options {
		compression         = .Zstd,
		preserve_styles     = true,
		preserve_archive    = true,
		origin_framing      = engine.bstury_framing_of(fr),
		origin_format_id    = fe.tape_id,
		per_doc_compression = store_framed_per_doc_compression(len(docs), len(plain)),
	}
	blob: []u8
	serr: engine.Bstury_Error
	if len(docs) == 1 && fr == .Concatenated {
		sopts.origin_framing = .Single
		blob, serr = engine.bstury_save_document(&docs[0], sopts, allocator)
		if serr.kind != .None {
			return {}, serr_static(.Write_Error, "failed to encode stored document")
		}
		cols, rows, cok := extract_doc_columns(&docs[0], allocator)
		if !cok {
			delete(blob, allocator)
			return {}, serr_static(.Out_Of_Memory, "out of memory extracting columns")
		}
		rm := query.Store_Record_Mode.Tabular_Rows if engine.bstury_is_tabular_doc(&docs[0]) else query.Store_Record_Mode.Single_Doc
		rk := docs[0].nodes[0].kind if len(docs[0].nodes) > 0 else tape.Kind.Null
		return Ingested_Blob {
			bstury_bytes   = blob,
			origin_format  = fe.tape_id,
			origin_framing = u8(engine.Framing.Single),
			record_mode    = rm,
			row_count      = rows,
			byte_size      = u64(len(plain)),
			root_kind      = rk,
			columns        = cols,
			is_binary      = fe.binary,
			allocator      = allocator,
		}, {}
	}

	blob, serr = engine.bstury_save_documents(docs[:], sopts, allocator)
	if serr.kind != .None {
		return {}, serr_static(.Write_Error, "failed to encode multi-document stream")
	}
	rk := docs[0].nodes[0].kind if len(docs[0].nodes) > 0 else tape.Kind.Null
	return Ingested_Blob {
		bstury_bytes   = blob,
		origin_format  = fe.tape_id,
		origin_framing = u8(fr),
		record_mode    = .Framed_Docs,
		row_count      = u64(len(docs)),
		byte_size      = u64(len(plain)),
		root_kind      = rk,
		is_binary      = fe.binary,
		allocator      = allocator,
	}, {}
}

// Parses raw input bytes into canonical binary form + catalog metadata, transparently
// decompressing compressed inputs (unless `already_decompressed` is true) and recording `origin_compression`.
@(private)
store_ingest_bytes :: proc(
	path: string,
	raw_input: []u8,
	opts: Store_Put_Options,
	allocator: runtime.Allocator,
	already_decompressed := false,
) -> (ib: Ingested_Blob, plain_out: []u8, plain_owned: bool, err: Store_Error) {
	// Detect compression from path suffix or magic bytes unless input is already decompressed.
	plain := raw_input
	comp := engine.Compression_Kind.None
	owned := false
	defer if err.kind != .None && owned {
		delete(plain, allocator)
	}

	if !already_decompressed {
		_, path_comp := engine.strip_compression_suffix(path)
		allow_magic := true
		if opts.spec != nil {
			if fe, ok := engine.entry_of_spec(opts.spec); ok && .Magic_Decomp_Collide in fe.caps {
				allow_magic = false
			}
		} else if path_comp == .None {
			if fe, _, ok := engine.format_of_path(path); ok && .Magic_Decomp_Collide in fe.caps {
				allow_magic = false
			}
		}
		if path_comp != .None {
			comp = path_comp
		} else if allow_magic {
			comp = engine.detect_compression(raw_input, allow_weak = false)
		}
		if comp != .None {
			dbuf := make([dynamic]u8, allocator)
			dopts := engine.decompress_opts_for_budget(opts.budget)
			derr := engine.decompress_into(&dbuf, comp, raw_input, dopts, allocator)
			if derr != .None {
				delete(dbuf)
				return {}, nil, false, serr_static(.Parse_Error, "failed to decompress input")
			}
			shrink(&dbuf)
			plain = dbuf[:]
			owned = true
		}
	}

	// Resolve format & framing.
	fe: engine.Format_Entry
	fr: engine.Framing
	found := false
	if opts.spec != nil {
		fe, found = engine.entry_of_spec(opts.spec)
		if !found {
			return {}, nil, false, serr_static(.Invalid_Option, "unknown input format")
		}
		fr = opts.framing if opts.has_framing else fe.default_framing
	} else {
		fe, fr, found = engine.format_of_path(path)
		if !found {
			fe, fr, found = engine.detect_format(plain, allocator)
		}
		if !found {
			return {}, nil, false, serr_static(.Parse_Error, "unable to detect input format; specify format explicitly")
		}
		if opts.has_framing {
			fr = opts.framing
		}
	}

	// Native `.bstury` input: validate and normalize to per-doc compression when multi-doc.
	if fe.family == .Bstury {
		lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(opts.budget)}
		stream, lerr := engine.bstury_load_documents(plain, lopts, allocator)
		if lerr.kind != .None {
			return {}, nil, false, serr_static(.Parse_Error, "invalid binary document input")
		}
		defer engine.bstury_destroy(&stream)
		orig_fid := stream.info.origin_format_id
		if orig_fid == 0 {
			orig_fid = fe.tape_id
		}
		sopts := engine.Bstury_Save_Options {
			compression         = .Zstd,
			preserve_styles     = true,
			preserve_archive    = true,
			origin_framing      = stream.info.origin_framing,
			origin_format_id    = orig_fid,
			per_doc_compression = store_framed_per_doc_compression(len(stream.docs), len(plain)),
		}
		blob: []u8
		serr: engine.Bstury_Error
		cols: []string
		rows := u64(len(stream.docs))
		rm := query.Store_Record_Mode.Framed_Docs
		rk := stream.docs[0].document.nodes[0].kind if (len(stream.docs) > 0 && len(stream.docs[0].document.nodes) > 0) else tape.Kind.Null
		if len(stream.docs) == 1 {
			blob, serr = engine.bstury_save_document(&stream.docs[0].document, sopts, allocator)
			if serr.kind != .None {
				return {}, nil, false, serr_static(.Write_Error, "failed to encode stored document")
			}
			cok: bool
			cols, rows, cok = extract_doc_columns(&stream.docs[0].document, allocator)
			if !cok {
				delete(blob, allocator)
				return {}, nil, false, serr_static(.Out_Of_Memory, "out of memory extracting columns")
			}
			rm = .Tabular_Rows if stream.docs[0].meta.is_tabular else .Single_Doc
		} else {
			docs, derr := make([]tape.Document, len(stream.docs), allocator)
			if derr != nil {
				return {}, nil, false, serr_static(.Out_Of_Memory, "out of memory collecting multi-document stream")
			}
			defer delete(docs, allocator)
			for i in 0 ..< len(stream.docs) {
				docs[i] = stream.docs[i].document
			}
			blob, serr = engine.bstury_save_documents(docs, sopts, allocator)
			if serr.kind != .None {
				return {}, nil, false, serr_static(.Write_Error, "failed to encode multi-document stream")
			}
		}
		return Ingested_Blob {
			bstury_bytes       = blob,
			origin_format      = tape.FORMAT_ID_BSTURY,
			origin_framing     = u8(stream.info.origin_framing),
			origin_compression = u8(comp),
			record_mode        = rm,
			row_count          = rows,
			byte_size          = u64(len(plain)),
			root_kind          = rk,
			columns            = cols,
			is_binary          = true,
			allocator          = allocator,
		}, plain, owned, {}
	}

	ro := store_tape_opts_for(fe, opts)

	// Explicit multi-doc framing (NDJSON, JSON-seq, concatenated CBOR/MsgPack/YAML).
	if !fe.tabular && (fr == .Lines || fr == .Seq || fr == .Concatenated) {
		res, ferr := ingest_framed_docs(plain, fe, fr, ro, allocator)
		if ferr.kind != .None {
			return {}, nil, false, ferr
		}
		res.origin_compression = u8(comp)
		return res, plain, owned, {}
	}

	// Single-document (including CSV/TSV/Arrow/Parquet/Sheet tables parsed as one root array doc).
	doc, berr := engine.build(plain, fe.spec, ro, allocator, decompress = false)
	if berr != nil {
		// Multi-doc fallback for `.Concat_Promote` formats (e.g. multi-doc YAML `---`, concatenated JSON).
		if !fe.tabular && .Concat_Promote in fe.caps {
			res, ferr := ingest_framed_docs(plain, fe, .Concatenated, ro, allocator)
			if ferr.kind == .None {
				res.origin_compression = u8(comp)
				return res, plain, owned, {}
			}
		}
		return {}, nil, false, serr_from_tape_parse(berr, plain, fe.format, "failed to parse input document", allocator)
	}
	defer tape.destroy_document(&doc)

	sopts := engine.Bstury_Save_Options {
		compression      = .Zstd,
		preserve_styles  = true,
		preserve_archive = true,
		origin_framing   = .Single,
		origin_format_id = fe.tape_id,
	}
	blob, serr := engine.bstury_save_document(&doc, sopts, allocator)
	if serr.kind != .None {
		return {}, nil, false, serr_static(.Write_Error, "failed to encode stored document")
	}

	cols, rows, cok := extract_doc_columns(&doc, allocator)
	if !cok {
		delete(blob, allocator)
		return {}, nil, false, serr_static(.Out_Of_Memory, "out of memory extracting columns")
	}
	rm := query.Store_Record_Mode.Tabular_Rows if engine.bstury_is_tabular_doc(&doc) else query.Store_Record_Mode.Single_Doc
	rk := doc.nodes[0].kind if len(doc.nodes) > 0 else tape.Kind.Null

	return Ingested_Blob {
		bstury_bytes       = blob,
		origin_format      = fe.tape_id,
		origin_framing     = u8(engine.Framing.Single),
		origin_compression = u8(comp),
		record_mode        = rm,
		row_count          = rows,
		byte_size          = u64(len(plain)),
		root_kind          = rk,
		columns            = cols,
		is_binary          = fe.binary,
		allocator          = allocator,
	}, plain, owned, {}
}

// Decompresses a stored raw source sidecar bounded by `expected_size` and optional `budget`.
@(private)
store_decompress_raw :: proc(
	comp: []u8,
	expected_size: u64,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> (data: []u8, err: Store_Error) {
	cap := expected_size if expected_size > 0 else u64(1)
	if budget.memory > 0 || budget.expansion > 0 {
		blim := engine.decompress_limit(budget)
		if expected_size > blim {
			return nil, serr_static(.Corrupt_Blob, "stored source exceeds memory budget")
		}
		cap = min(cap, blim)
	}
	buf := make([dynamic]u8, allocator)
	dopts := engine.Decompress_Options{max_output = cap, no_ratio_cap = true}
	derr := engine.decompress_into(&buf, .Zstd, comp, dopts, allocator)
	if derr != .None {
		delete(buf)
		return nil, serr_static(.Corrupt_Blob, "failed to decompress stored source")
	}
	if u64(len(buf)) != expected_size {
		delete(buf)
		return nil, serr_static(.Corrupt_Blob, "stored source size mismatch")
	}
	if len(buf) == 0 {
		delete(buf)
		return nil, {}
	}
	shrink(&buf)
	return buf[:], {}
}

// Stages one ingested file into `next_man` under `lock_exclusive`: writes `.bstury` and optional
// `.raw.zst` blobs, populates/replaces the `Store_File_Entry`, and updates active hash indexes.
// Shared by `store_put` and `store_sync`.
@(private)
store_stage_entry_locked :: proc(
	s: ^Store,
	next_man: ^query.Store_Manifest,
	path: string,
	ib: ^Ingested_Blob,
	plain: []u8,
	raw_zst_in: []u8,
	raw_zst_ready: bool,
	opts: Store_Put_Options,
	preserve_prev_meta: bool, // true for `store_sync`: keep existing alias/tags
	defer_trigram := false,
) -> (assigned_id: u32, old_gen_out: u64, was_existing: bool, err: Store_Error) {
	alloc := s.allocator
	raw_cap := next_man.raw_cap_bytes
	if raw_cap == 0 {
		raw_cap = query.STORE_DEFAULT_RAW_CAP
	}
	has_raw := false
	if !ib.is_binary {
		switch opts.keep_raw {
		case .Always: has_raw = true
		case .Never:  has_raw = false
		case .Auto:   has_raw = u64(len(plain)) <= raw_cap
		}
	}
	raw_zst := raw_zst_in
	raw_zst_owned := false
	if has_raw && !raw_zst_ready {
		comp, zerr := engine.compress_bytes(.Zstd, plain, {checksum = true}, alloc)
		if zerr != .None {
			return 0, 0, false, serr_static(.Write_Error, "failed to compress raw source")
		}
		raw_zst = comp
		raw_zst_owned = true
	}
	defer if raw_zst_owned && len(raw_zst) > 0 { delete(raw_zst, alloc) }

	existing_idx, exists := query.store_find_by_path(next_man, path)
	old_gen := u64(0)
	new_gen: u64
	prev_synced_gen := u64(0)
	prev_exported_gen := u64(0)
	req_alias := opts.alias
	eff_tags := opts.tags
	if exists {
		ex := &next_man.files[existing_idx]
		assigned_id = ex.file_id
		old_gen = ex.generation
		new_gen = old_gen + 1
		prev_synced_gen = ex.synced_gen
		prev_exported_gen = ex.exported_gen
		if preserve_prev_meta {
			req_alias = ex.alias
			eff_tags = ex.tags
		}
	} else {
		if next_man.next_file_id == max(u32) {
			return 0, 0, false, serr_static(.Invalid_Option, "store file ID space exhausted")
		}
		assigned_id = next_man.next_file_id
		if assigned_id == 0 { assigned_id = 1 }
		next_man.next_file_id = assigned_id + 1
		new_gen = 1
	}

	alias_base, _ := engine.strip_compression_suffix(path)
	alias_str, alias_conflict := query.store_assign_unique_alias(next_man, alias_base, req_alias, assigned_id)
	if alias_conflict && !preserve_prev_meta {
		return 0, old_gen, exists, serr_static(.Alias_Conflict, "alias is already in use")
	}

	// Write new-generation blob (and optional raw source) via atomic write before manifest swap.
	bst_rel, ok1 := store_blob_rel_path(assigned_id, new_gen, ".bstury", alloc)
	if !ok1 {
		return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory formatting blob path")
	}
	defer delete(bst_rel, alloc)
	if werr := s.io.write_atomic(s.io.ctx, bst_rel, ib.bstury_bytes); werr != .None {
		return 0, old_gen, exists, serr_from_io(werr, "failed to write stored document")
	}

	if has_raw {
		raw_rel, ok2 := store_blob_rel_path(assigned_id, new_gen, ".raw.zst", alloc)
		if !ok2 {
			return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory formatting raw source path")
		}
		defer delete(raw_rel, alloc)
		if werr := s.io.write_atomic(s.io.ctx, raw_rel, raw_zst); werr != .None {
			return 0, old_gen, exists, serr_from_io(werr, "failed to write raw source")
		}
	}

	new_entry := query.Store_File_Entry {
		file_id            = assigned_id,
		generation         = new_gen,
		synced_gen         = new_gen if opts.is_sync else prev_synced_gen,
		exported_gen       = prev_exported_gen,
		origin_format      = ib.origin_format,
		origin_framing     = ib.origin_framing,
		origin_compression = ib.origin_compression,
		record_mode        = ib.record_mode,
		row_count          = ib.row_count,
		byte_size          = ib.byte_size,
		bstury_size        = u64(len(ib.bstury_bytes)),
		has_raw            = has_raw,
		source_mtime       = opts.source_mtime,
		source_size        = opts.source_size,
		source_hash        = opts.source_hash,
		root_kind          = ib.root_kind,
	}
	entry_ok := false
	defer if !entry_ok { query.destroy_file_entry(&new_entry, alloc) }

	p_cl, perr := strings.clone(path, alloc)
	if perr != nil { return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory cloning path") }
	new_entry.path = p_cl

	if len(alias_str) > 0 {
		a_cl, aerr := strings.clone(alias_str, alloc)
		if aerr != nil { return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory cloning alias") }
		new_entry.alias = a_cl
	}
	if len(opts.source_path) > 0 {
		sp_cl, sperr := strings.clone(opts.source_path, alloc)
		if sperr != nil { return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory cloning source_path") }
		new_entry.source_path = sp_cl
	}
	if len(eff_tags) > 0 {
		ts, terr := make([]string, len(eff_tags), alloc)
		if terr != nil { return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory cloning tags") }
		new_entry.tags = ts
		for t, ti in eff_tags {
			tc, tcerr := strings.clone(t, alloc)
			if tcerr != nil { return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory cloning tag") }
			new_entry.tags[ti] = tc
		}
	}
	if len(ib.columns) > 0 {
		new_entry.columns = ib.columns
		ib.columns = nil
	}

	entry_slot := existing_idx
	if exists {
		query.destroy_file_entry(&next_man.files[existing_idx], alloc)
		next_man.files[existing_idx] = new_entry
		entry_ok = true
	} else {
		if _, aerr := append(&next_man.files, new_entry); aerr != nil {
			return 0, old_gen, exists, serr_static(.Out_Of_Memory, "out of memory appending manifest entry")
		}
		entry_slot = len(next_man.files) - 1
		entry_ok = true
	}

	if ix_err := store_update_indexes_for_file_locked(s, next_man, &next_man.files[entry_slot], old_gen, ib.bstury_bytes, opts.budget, defer_trigram = defer_trigram); ix_err.kind != .None {
		return 0, old_gen, exists, ix_err
	}
	return assigned_id, old_gen, exists, {}
}

// Removes `next_man.files[idx]` and prunes file-scoped indexes / tombstones store-wide indexes.
// Shared by `store_rm` and `store_sync --delete`.
@(private)
store_remove_entry_locked :: proc(
	next_man: ^query.Store_Manifest,
	idx: int,
	alloc: runtime.Allocator,
) -> Store_Error {
	removed_id := next_man.files[idx].file_id
	removed_gen := next_man.files[idx].generation
	query.destroy_file_entry(&next_man.files[idx], alloc)
	ordered_remove(&next_man.files, idx)

	for i := len(next_man.indexes) - 1; i >= 0; i -= 1 {
		ix := &next_man.indexes[i]
		if ix.file_id == removed_id {
			query.destroy_index_entry(ix, alloc)
			ordered_remove(&next_man.indexes, i)
		} else if ix.file_id == 0 {
			tomb := [1]query.Store_Delta_Seg{{
				seg_gen   = 0,
				file_id   = removed_id,
				file_gen  = removed_gen,
				tombstone = true,
			}}
			if derr := store_append_index_deltas(ix, tomb[:], alloc); derr.kind != .None {
				return derr
			}
		}
	}
	return {}
}

// Inserts or replaces a logical file in `s` with an atomic manifest commit under `lock_exclusive`.
// Returns the assigned stable `file_id`.
@(require_results)
store_put :: proc(
	s: ^Store,
	path: string,
	data: []u8,
	opts := Store_Put_Options{},
) -> (file_id: u32, err: Store_Error) {
	if s == nil || !s.opened {
		return 0, serr_static(.Invalid_Option, "store is not open")
	}
	if !query.validate_store_path(path) {
		return 0, serr_static(.Invalid_Path, "invalid store path")
	}
	if len(opts.alias) > 0 && !query.validate_store_alias(opts.alias) {
		return 0, serr_static(.Invalid_Option, "invalid alias")
	}
	for t in opts.tags {
		if valid, _ := kernel.utf8_valid(transmute([]u8)t); !valid {
			return 0, serr_static(.Invalid_Option, "tag contains invalid UTF-8")
		}
	}
	if len(opts.source_path) > 0 {
		if valid, _ := kernel.utf8_valid(transmute([]u8)opts.source_path); !valid {
			return 0, serr_static(.Invalid_Option, "source path contains invalid UTF-8")
		}
	}

	// Parse, encode, and pre-compress raw sidecar outside the lock so lock hold time stays minimal.
	ib, plain, plain_owned, ierr := store_ingest_bytes(path, data, opts, s.allocator)
	if ierr.kind != .None {
		return 0, ierr
	}
	defer destroy_ingested_blob(&ib)
	defer if plain_owned { delete(plain, s.allocator) }

	cached_cap := s.manifest.raw_cap_bytes
	if cached_cap == 0 {
		cached_cap = query.STORE_DEFAULT_RAW_CAP
	}
	want_raw_est := false
	if !ib.is_binary {
		switch opts.keep_raw {
		case .Always: want_raw_est = true
		case .Never:  want_raw_est = false
		case .Auto:   want_raw_est = u64(len(plain)) <= cached_cap
		}
	}
	raw_zst: []u8
	raw_zst_ready := false
	if want_raw_est {
		comp, zerr := engine.compress_bytes(.Zstd, plain, {checksum = true}, s.allocator)
		if zerr != .None {
			return 0, serr_static(.Write_Error, "failed to compress raw source")
		}
		raw_zst = comp
		raw_zst_ready = true
	}
	defer if len(raw_zst) > 0 { delete(raw_zst, s.allocator) }

	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return 0, serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return 0, rerr
	}

	next_man, cerr := query.clone_manifest(&s.manifest, s.allocator)
	if cerr != .None {
		return 0, serr_from_manifest(cerr)
	}
	defer query.destroy_manifest(&next_man)

	assigned_id, _, _, serr := store_stage_entry_locked(s, &next_man, path, &ib, plain, raw_zst, raw_zst_ready, opts, preserve_prev_meta = false)
	if serr.kind != .None {
		return 0, serr
	}
	next_man.manifest_gen += 1

	if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
		return 0, com_err
	}

	query.destroy_manifest(&s.manifest)
	s.manifest = next_man
	next_man = {}
	return assigned_id, {}
}

@(private = "file")
store_write_opts_for :: proc "contextless" (fe: engine.Format_Entry, framed: bool) -> ops_write.Options {
	if fe.binary || fe.family == .Dotenv || fe.family == .Properties {
		return {indent = 0}
	}
	return {indent = 0 if (framed && fe.family == .Json) else 2}
}

@(private = "file")
write_doc_for_spec :: proc(
	doc: ^tape.Document,
	spec: engine.Spec,
	wopts_override: Maybe(ops_write.Options),
	allocator: runtime.Allocator,
) -> (out: []u8, err: Store_Error) {
	fe, ok := engine.entry_of_spec(spec)
	if !ok {
		return nil, serr_static(.Invalid_Option, "unknown output format")
	}
	if fe.family == .Bstury {
		blob, serr := engine.bstury_save_document(doc, {compression = .Zstd, preserve_styles = true, preserve_archive = true}, allocator)
		if serr.kind != .None {
			return nil, serr_static(.Write_Error, "failed to encode binary output")
		}
		return blob, {}
	}
	wopts, has_wopts := wopts_override.?
	if !has_wopts {
		wopts = store_write_opts_for(fe, false)
	}
	// When converting a tabular root array document to line/seq JSON framing, emit one JSON record per row.
	if fe.family == .Json && wopts.framing != .None && engine.bstury_is_tabular_doc(doc) && len(doc.nodes) > 0 && doc.nodes[0].kind == .Array {
		r := tape.Reader{doc = doc}
		ch, pres, cerr := tape.children(r, tape.ROOT, allocator)
		if cerr != nil {
			return nil, serr_static(.Out_Of_Memory, "out of memory iterating tabular rows")
		}
		out_buf := make([dynamic]u8, 0, 256, allocator)
		defer if err.kind != .None { delete(out_buf) }
		if pres == .Found {
			defer tape.destroy_children(&ch)
			row_opts := wopts
			for {
				_, vn, np := tape.next_child(r, &ch)
				if np != .Found { break }
				row_opts.node = vn
				part, _, werr := engine.write(doc, spec, row_opts, allocator)
				if werr != nil {
					return nil, serr_static(.Write_Error, "failed to encode tabular row")
				}
				_, aerr := append(&out_buf, ..part)
				delete(part, allocator)
				if aerr != nil {
					return nil, serr_static(.Out_Of_Memory, "out of memory appending tabular row")
				}
			}
		}
		shrink(&out_buf)
		return out_buf[:], {}
	}
	bytes, _, werr := engine.write(doc, spec, wopts, allocator)
	if werr != nil {
		return nil, serr_static(.Write_Error, "failed to encode document in requested format")
	}
	return bytes, {}
}

// Reads a stored entry's output bytes under a held shared or exclusive lock.
// Returns verbatim `.raw.zst` when `to_spec == nil && !has_wopts && fe.has_raw`, else decodes `.bstury` and encodes.
@(private)
store_read_entry_bytes_locked :: proc(
	s: ^Store,
	fe: ^query.Store_File_Entry,
	to_spec: engine.Spec,
	allocator: runtime.Allocator,
	budget: tape.Budget,
	wopts_override: Maybe(ops_write.Options) = nil,
) -> (data: []u8, err: Store_Error) {
	_, has_wopts := wopts_override.?
	// Fast path: byte-verbatim raw source when no format conversion or write options override was requested.
	if to_spec == nil && !has_wopts && fe.has_raw {
		raw_rel, ok := store_blob_rel_path(fe.file_id, fe.generation, ".raw.zst", allocator)
		if !ok { return nil, serr_static(.Out_Of_Memory, "out of memory formatting raw source path") }
		defer delete(raw_rel, allocator)

		comp, rerr := s.io.read_file(s.io.ctx, raw_rel, allocator)
		if rerr != .None {
			return nil, serr_from_io(rerr, "failed to read stored source")
		}
		defer delete(comp, allocator)
		return store_decompress_raw(comp, fe.byte_size, budget, allocator)
	}

	bst_rel, ok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", allocator)
	if !ok { return nil, serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
	defer delete(bst_rel, allocator)

	blob, rerr := s.io.read_file(s.io.ctx, bst_rel, allocator)
	if rerr != .None {
		return nil, serr_from_io(rerr, "failed to read stored document")
	}

	// Determine output spec.
	out_spec := to_spec
	if out_spec == nil {
		if orig, orig_ok := engine.entry_of_tape_id(fe.origin_format); orig_ok {
			out_spec = orig.spec
		} else {
			out_spec = engine.spec_of_id(.Json)
		}
	}
	if oe, ook := engine.entry_of_spec(out_spec); ook && oe.family == .Bstury {
		return blob, {}
	}
	defer delete(blob, allocator)

	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(budget)}
	if fe.record_mode == .Framed_Docs {
		stream, lerr2 := engine.bstury_load_documents(blob, lopts, allocator)
		if lerr2.kind != .None {
			return nil, serr_static(.Corrupt_Blob, "failed to decode stored framed document")
		}
		defer engine.bstury_destroy(&stream)

		oe, _ := engine.entry_of_spec(out_spec)
		out_buf := make([dynamic]u8, 0, len(blob), allocator)
		defer if err.kind != .None { delete(out_buf) }
		wopts, ok_wo := wopts_override.?
		if !ok_wo {
			wopts = store_write_opts_for(oe, true)
		}
		// When targeting a tabular/columnar format (CSV/Parquet/Arrow/Sheet) from a framed stream,
		// materialize as one JSON array and encode once so headers/schema are emitted once.
		if oe.tabular {
			jbuf := make([dynamic]u8, 0, len(blob), allocator)
			defer delete(jbuf)
			if _, aerr := append(&jbuf, '['); aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
			json_sp := engine.spec_of_id(.Json)
			for i in 0 ..< len(stream.docs) {
				if i > 0 {
					if _, aerr := append(&jbuf, ','); aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
				}
				part, _, werr := engine.write(&stream.docs[i].document, json_sp, {}, allocator)
				if werr != nil { return nil, serr_static(.Write_Error, "failed to encode framed document") }
				_, aerr := append(&jbuf, ..part)
				delete(part, allocator)
				if aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
			}
			if _, aerr := append(&jbuf, ']'); aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
			arr_doc, berr := engine.build(jbuf[:], json_sp, {budget = budget}, allocator, decompress = false)
			if berr != nil { return nil, serr_static(.Write_Error, "failed to build framed array for tabular output") }
			defer tape.destroy_document(&arr_doc)
			out_bytes, _, werr := engine.write(&arr_doc, out_spec, wopts, allocator)
			if werr != nil { return nil, serr_static(.Write_Error, "failed to encode tabular output") }
			delete(out_buf)
			return out_bytes, {}
		}
		for i in 0 ..< len(stream.docs) {
			part, _, werr := engine.write(&stream.docs[i].document, out_spec, wopts, allocator)
			if werr != nil {
				return nil, serr_static(.Write_Error, "failed to encode framed document")
			}
			if oe.family == .Json && wopts.framing == .None && !has_wopts && fe.origin_framing == u8(engine.Framing.Seq) {
				if _, aerr := append(&out_buf, 0x1E); aerr != nil {
					delete(part, allocator)
					return nil, serr_static(.Out_Of_Memory, "out of memory writing json-seq separator")
				}
			} else if oe.family == .Yaml && i > 0 {
				starts_hdr := (len(part) >= 1 && part[0] == '%') ||
					(len(part) >= 3 && part[0] == '-' && part[1] == '-' && part[2] == '-' &&
						(len(part) == 3 || part[3] == ' ' || part[3] == '\t' || part[3] == '\n' || part[3] == '\r'))
				if !starts_hdr {
					if _, aerr := append(&out_buf, ..(transmute([]u8)string("---\n"))); aerr != nil {
						delete(part, allocator)
						return nil, serr_static(.Out_Of_Memory, "out of memory writing framed output")
					}
				}
			}
			_, aerr := append(&out_buf, ..part)
			delete(part, allocator)
			if aerr != nil {
				return nil, serr_static(.Out_Of_Memory, "out of memory appending framed document")
			}
			if !oe.binary && (len(out_buf) == 0 || out_buf[len(out_buf) - 1] != '\n') {
				if _, nerr := append(&out_buf, '\n'); nerr != nil {
					return nil, serr_static(.Out_Of_Memory, "out of memory appending newline")
				}
			}
		}
		shrink(&out_buf)
		return out_buf[:], {}
	}

	ld, lerr2 := engine.bstury_load_document(blob, lopts, allocator)
	if lerr2.kind != .None {
		return nil, serr_static(.Corrupt_Blob, "failed to decode stored document")
	}
	defer engine.bstury_destroy(&ld)

	// Spreadsheets keep their original ZIP archive: return verbatim when no output format override.
	if to_spec == nil && !has_wopts && ld.document.ext != nil && len(ld.document.ext.sheet.archive) > 0 {
		if oe, ook := engine.entry_of_spec(out_spec); ook && oe.family == .Sheet {
			cp, clerr := slice.clone(ld.document.ext.sheet.archive, allocator)
			if clerr != nil {
				return nil, serr_static(.Out_Of_Memory, "out of memory cloning sheet archive")
			}
			return cp, {}
		}
	}

	return write_doc_for_spec(&ld.document, out_spec, wopts_override, allocator)
}

// Retrieves a stored file under `lock_shared`: returns verbatim stored source when `to_spec == nil && entry.has_raw`,
// otherwise decodes the stored binary document and encodes in the origin format or requested `to_spec`.
@(require_results)
store_get :: proc(
	s: ^Store,
	path_or_alias: string,
	to_spec: engine.Spec = nil,
	allocator := context.allocator,
	budget := tape.Budget{},
) -> (data: []u8, err: Store_Error) {
	if s == nil || !s.opened {
		return nil, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return nil, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return nil, rerr
	}
	idx, found := query.store_find_entry(&s.manifest, path_or_alias)
	if !found {
		return nil, serr_static(.Not_Found, "entry not found in store")
	}
	return store_read_entry_bytes_locked(s, &s.manifest.files[idx], to_spec, allocator, budget)
}

// Retrieves a stored file decoded directly from `.bstury` and encoded with explicit `wopts`,
// preserving format-native facts, tags, dates, styles, and framed multi-doc structure.
@(require_results)
store_get_formatted :: proc(
	s: ^Store,
	path_or_alias: string,
	to_spec: engine.Spec,
	wopts: ops_write.Options,
	allocator := context.allocator,
	budget := tape.Budget{},
) -> (data: []u8, err: Store_Error) {
	if s == nil || !s.opened {
		return nil, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return nil, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return nil, rerr
	}
	idx, found := query.store_find_entry(&s.manifest, path_or_alias)
	if !found {
		return nil, serr_static(.Not_Found, "entry not found in store")
	}
	return store_read_entry_bytes_locked(s, &s.manifest.files[idx], to_spec, allocator, budget, wopts)
}

// Renders a stored entry directly from its decoded `.bstury` document(s) using `render_mode`
// (`.Table` or `.Markdown`), preserving tabular schemas, dates, and multi-doc streams.
@(require_results)
store_render_entry :: proc(
	s: ^Store,
	path_or_alias: string,
	render_mode: engine.Render_Mode,
	ropts: engine.Render_Options,
	allocator := context.allocator,
	budget := tape.Budget{},
) -> (data: []u8, err: Store_Error) {
	if s == nil || !s.opened {
		return nil, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return nil, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return nil, rerr
	}
	idx, found := query.store_find_entry(&s.manifest, path_or_alias)
	if !found {
		return nil, serr_static(.Not_Found, "entry not found in store")
	}
	fe := &s.manifest.files[idx]
	bst_rel, ok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", allocator)
	if !ok { return nil, serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
	defer delete(bst_rel, allocator)

	blob, rerr := s.io.read_file(s.io.ctx, bst_rel, allocator)
	if rerr != .None {
		return nil, serr_from_io(rerr, "failed to read stored document")
	}
	defer delete(blob, allocator)

	out := make([dynamic]u8, 0, 256, allocator)
	defer if err.kind != .None { delete(out) }
	w := strings.builder_from_bytes(out[:])
	// Use a simple io.Writer backed by `out`.
	write_to_buf :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
		_ = offset; _ = whence
		if mode == .Write {
			dst := (^[dynamic]u8)(stream_data)
			if _, aerr := append(dst, ..p); aerr != nil {
				return 0, .Short_Write
			}
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	_ = w
	sink := io.Writer{procedure = write_to_buf, data = &out}

	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(budget)}
	if fe.record_mode == .Framed_Docs {
		stream, lerr2 := engine.bstury_load_documents(blob, lopts, allocator)
		if lerr2.kind != .None {
			return nil, serr_static(.Corrupt_Blob, "failed to decode stored framed document")
		}
		defer engine.bstury_destroy(&stream)

		jbuf := make([dynamic]u8, 0, len(blob), allocator)
		defer delete(jbuf)
		if _, aerr := append(&jbuf, '['); aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
		json_sp := engine.spec_of_id(.Json)
		for i in 0 ..< len(stream.docs) {
			if i > 0 {
				if _, aerr := append(&jbuf, ','); aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
			}
			part, _, werr := engine.write(&stream.docs[i].document, json_sp, {}, allocator)
			if werr != nil { return nil, serr_static(.Write_Error, "failed to encode framed document for render") }
			_, aerr := append(&jbuf, ..part)
			delete(part, allocator)
			if aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
		}
		if _, aerr := append(&jbuf, ']'); aerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory") }
		arr_doc, berr := engine.build(jbuf[:], json_sp, {budget = budget}, allocator, decompress = false)
		if berr != nil { return nil, serr_static(.Write_Error, "failed to prepare framed records for render") }
		defer tape.destroy_document(&arr_doc)
		if werr := engine.render_to(sink, &arr_doc, render_mode, ropts, allocator); werr != nil {
			return nil, serr_static(.Write_Error, "failed to render framed document")
		}
		shrink(&out)
		return out[:], {}
	}

	ld, lerr2 := engine.bstury_load_document(blob, lopts, allocator)
	if lerr2.kind != .None {
		return nil, serr_static(.Corrupt_Blob, "failed to decode stored document")
	}
	defer engine.bstury_destroy(&ld)
	if werr := engine.render_to(sink, &ld.document, render_mode, ropts, allocator); werr != nil {
		return nil, serr_static(.Write_Error, "failed to render document")
	}
	shrink(&out)
	return out[:], {}
}

// Removes an entry from the catalog (blobs remain until `store_compact` for active readers).
@(require_results)
store_rm :: proc(s: ^Store, path_or_alias: string) -> Store_Error {
	if s == nil || !s.opened {
		return serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return rerr
	}
	next_man, cerr := query.clone_manifest(&s.manifest, s.allocator)
	if cerr != .None {
		return serr_from_manifest(cerr)
	}
	defer query.destroy_manifest(&next_man)

	idx, found := query.store_find_entry(&next_man, path_or_alias)
	if !found {
		return serr_static(.Not_Found, "entry not found in store")
	}
	if rerr := store_remove_entry_locked(&next_man, idx, s.allocator); rerr.kind != .None {
		return rerr
	}
	if merr := store_maybe_automerge_trigram_locked(s, &next_man); merr.kind != .None {
		return merr
	}
	next_man.manifest_gen += 1

	if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
		return com_err
	}
	query.destroy_manifest(&s.manifest)
	s.manifest = next_man
	next_man = {}
	return {}
}

// Renames an entry's logical path (and optional alias) while preserving `origin_format`, `file_id`,
// `generation`, and blob contents.
@(require_results)
store_mv :: proc(s: ^Store, old_ref, new_path: string, new_alias := "") -> Store_Error {
	if s == nil || !s.opened {
		return serr_static(.Invalid_Option, "store is not open")
	}
	if !query.validate_store_path(new_path) {
		return serr_static(.Invalid_Path, "invalid target store path")
	}
	if len(new_alias) > 0 && !query.validate_store_alias(new_alias) {
		return serr_static(.Invalid_Option, "invalid alias")
	}
	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return rerr
	}
	next_man, cerr := query.clone_manifest(&s.manifest, s.allocator)
	if cerr != .None {
		return serr_from_manifest(cerr)
	}
	defer query.destroy_manifest(&next_man)

	idx, found := query.store_find_entry(&next_man, old_ref)
	if !found {
		return serr_static(.Not_Found, "source entry not found in store")
	}
	fid := next_man.files[idx].file_id
	if other_idx, clash := query.store_find_by_path(&next_man, new_path); clash && other_idx != idx {
		return serr_static(.Already_Exists, "destination path already exists in store")
	}
	alias_base, _ := engine.strip_compression_suffix(new_path)
	alias_str, alias_conflict := query.store_assign_unique_alias(&next_man, alias_base, new_alias, fid)
	if alias_conflict {
		return serr_static(.Alias_Conflict, "alias is already in use")
	}

	p_cl, perr := strings.clone(new_path, s.allocator)
	if perr != nil {
		return serr_static(.Out_Of_Memory, "out of memory cloning new path")
	}
	a_cl := ""
	if len(alias_str) > 0 {
		var_a, aerr := strings.clone(alias_str, s.allocator)
		if aerr != nil {
			delete(p_cl, s.allocator)
			return serr_static(.Out_Of_Memory, "out of memory cloning new alias")
		}
		a_cl = var_a
	}

	path_changed := next_man.files[idx].path != new_path
	delete(next_man.files[idx].path, s.allocator)
	if len(next_man.files[idx].alias) > 0 {
		delete(next_man.files[idx].alias, s.allocator)
	}
	next_man.files[idx].path = p_cl
	next_man.files[idx].alias = a_cl
	if path_changed {
		next_man.files[idx].exported_gen = 0
		next_man.files[idx].synced_gen = 0
	}
	next_man.manifest_gen += 1

	if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
		return com_err
	}
	query.destroy_manifest(&s.manifest)
	s.manifest = next_man
	next_man = {}
	return {}
}

// Lists stored files from `manifest.stdb` only (zero blob reads), sorted by `path` ascending.
// Caller frees entries with `store_destroy_entries(entries, allocator)`.
@(require_results)
store_ls :: proc(
	s: ^Store,
	opts := Store_Ls_Options{},
	allocator := context.allocator,
) -> (entries: []query.Store_File_Entry, err: Store_Error) {
	if s == nil || !s.opened {
		return nil, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return nil, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return nil, rerr
	}

	compiled_globs := opts.compiled_globs
	owned_globs: []spell.Glob
	if len(compiled_globs) == 0 && len(opts.globs) > 0 {
		cg, cgerr := make([]spell.Glob, len(opts.globs), allocator)
		if cgerr != nil {
			return nil, serr_static(.Out_Of_Memory, "out of memory compiling glob patterns")
		}
		for g, gi in opts.globs {
			cg[gi] = spell.glob_of(g)
		}
		owned_globs = cg
		compiled_globs = cg
	}
	defer if len(owned_globs) > 0 { delete(owned_globs, allocator) }

	out := make([dynamic]query.Store_File_Entry, 0, len(s.manifest.files), allocator)
	defer if err.kind != .None {
		for &e in out { query.destroy_file_entry(&e, allocator) }
		delete(out)
	}

	for &f in s.manifest.files {
		if len(opts.prefix) > 0 && !strings.has_prefix(f.path, opts.prefix) {
			continue
		}
		if len(compiled_globs) > 0 && !spell.glob_list_matches(compiled_globs, f.path, false) {
			continue
		}
		cl, cerr := query.clone_file_entry(&f, allocator)
		if cerr != .None {
			return nil, serr_from_manifest(cerr)
		}
		if _, aerr := append(&out, cl); aerr != nil {
			query.destroy_file_entry(&cl, allocator)
			return nil, serr_static(.Out_Of_Memory, "out of memory listing entries")
		}
	}
	if len(out) == 0 {
		delete(out)
		return nil, {}
	}
	if len(out) > 1 {
		base_sort.by(out[:], proc(a, b: query.Store_File_Entry) -> bool { return a.path < b.path })
	}
	shrink(&out)
	return out[:], {}
}

store_destroy_entries :: proc(entries: []query.Store_File_Entry, allocator := context.allocator) {
	for &e in entries {
		query.destroy_file_entry(&e, allocator)
	}
	if len(entries) > 0 {
		delete(entries, allocator)
	}
}

// Returns store-wide statistics when `path_or_alias == ""`, or per-file metadata when specified.
@(require_results)
store_stat :: proc(
	s: ^Store,
	path_or_alias := "",
	allocator := context.allocator,
) -> (st: Store_Stat_Info, err: Store_Error) {
	if s == nil || !s.opened {
		return {}, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return {}, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return {}, rerr
	}

	if len(path_or_alias) > 0 {
		idx, found := query.store_find_entry(&s.manifest, path_or_alias)
		if !found {
			return {}, serr_static(.Not_Found, "entry not found in store")
		}
		cl, cerr := query.clone_file_entry(&s.manifest.files[idx], allocator)
		if cerr != .None {
			return {}, serr_from_manifest(cerr)
		}
		return Store_Stat_Info {
			is_file      = true,
			file         = cl,
			manifest_gen = s.manifest.manifest_gen,
			allocator    = allocator,
		}, {}
	}

	out := Store_Stat_Info {
		manifest_gen  = s.manifest.manifest_gen,
		file_count    = u64(len(s.manifest.files)),
		index_count   = u64(len(s.manifest.indexes)),
		raw_cap_bytes = s.manifest.raw_cap_bytes,
		allocator     = allocator,
	}
	for &f in s.manifest.files {
		out.total_rows += f.row_count
		out.total_bytes += f.byte_size
		out.total_bstury_bytes += f.bstury_size
		if f.has_raw {
			out.raw_count += 1
		}
	}
	return out, {}
}

// Reclaims unreferenced `blobs/*`, `indexes/*`, and orphan `*.tmp` files under `lock_exclusive`.
// Never removes `LOCK` or `manifest.stdb`.
@(require_results)
store_compact :: proc(s: ^Store) -> (stats: Store_Compact_Stats, err: Store_Error) {
	if s == nil || !s.opened {
		return {}, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return {}, serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return {}, rerr
	}

	// Phase 1: Merge all remaining delta segments into fresh clean base segments before GC.
	need_merge := false
	for &ix in s.manifest.indexes {
		if (ix.kind == .Hash || ix.kind == .Trigram) && len(ix.delta_segs) > 0 {
			need_merge = true
			break
		}
	}
	if need_merge {
		next_man, cerr := query.clone_manifest(&s.manifest, s.allocator)
		if cerr != .None {
			return {}, serr_from_manifest(cerr)
		}
		defer query.destroy_manifest(&next_man)

		merged_count := u64(0)
		for &ix in next_man.indexes {
			if len(ix.delta_segs) == 0 {
				continue
			}
			if ix.kind == .Hash {
				if merr := store_merge_hash_index_locked(s, &next_man, &ix); merr.kind != .None {
					return {}, merr
				}
				merged_count += 1
			} else if ix.kind == .Trigram {
				if merr := store_merge_trigram_index_locked(s, &next_man, &ix); merr.kind != .None {
					return {}, merr
				}
				merged_count += 1
			}
		}
		next_man.manifest_gen += 1
		if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
			return {}, com_err
		}
		query.destroy_manifest(&s.manifest)
		s.manifest = next_man
		next_man = {}
		stats.indexes_merged = merged_count
	}

	live_blobs := make(map[string]bool, len(s.manifest.files) * 2 + 4, s.allocator)
	defer {
		for k in live_blobs { delete(k, s.allocator) }
		delete(live_blobs)
	}
	live_indexes := make(map[string]bool, len(s.manifest.indexes) * 4 + 4, s.allocator)
	defer {
		for k in live_indexes { delete(k, s.allocator) }
		delete(live_indexes)
	}

	add_live :: proc(m: ^map[string]bool, name: string, alloc: runtime.Allocator) -> bool {
		if _, exists := m^[name]; exists { return true }
		cl, cerr := strings.clone(name, alloc)
		if cerr != nil { return false }
		m^[cl] = true
		return true
	}

	sb: strings.Builder
	strings.builder_init(&sb, s.allocator)
	defer strings.builder_destroy(&sb)

	for &f in s.manifest.files {
		strings.builder_reset(&sb)
		fmt.sbprintf(&sb, "%d.%d.bstury", f.file_id, f.generation)
		if !add_live(&live_blobs, strings.to_string(sb), s.allocator) {
			return {}, serr_static(.Out_Of_Memory, "out of memory building live blob set")
		}
		if f.has_raw {
			strings.builder_reset(&sb)
			fmt.sbprintf(&sb, "%d.%d.raw.zst", f.file_id, f.generation)
			if !add_live(&live_blobs, strings.to_string(sb), s.allocator) {
				return {}, serr_static(.Out_Of_Memory, "out of memory building live sidecar set")
			}
		}
	}

	for &ix in s.manifest.indexes {
		if ix.base_seg_gen > 0 {
			strings.builder_reset(&sb)
			fmt.sbprintf(&sb, "%d.%d.idx", ix.idx_id, ix.base_seg_gen)
			if !add_live(&live_indexes, strings.to_string(sb), s.allocator) {
				return {}, serr_static(.Out_Of_Memory, "out of memory building live index set")
			}
		}
		for ds in ix.delta_segs {
			if ds.seg_gen > 0 {
				strings.builder_reset(&sb)
				fmt.sbprintf(&sb, "%d.%d.idx", ix.idx_id, ds.seg_gen)
				if !add_live(&live_indexes, strings.to_string(sb), s.allocator) {
					return {}, serr_static(.Out_Of_Memory, "out of memory building live delta set")
				}
			}
		}
	}

	// GC unreferenced blobs.
	b_entries, berr := s.io.list_dir(s.io.ctx, "blobs", s.allocator)
	if berr != .None && berr != .Not_Found {
		return {}, serr_from_io(berr, "failed to list blobs directory")
	}
	if berr == .None {
		defer tape.destroy_store_dir_entries(b_entries, s.allocator)
		for e in b_entries {
			if e.is_dir { continue }
			if _, keep := live_blobs[e.name]; keep { continue }
			strings.builder_reset(&sb)
			fmt.sbprintf(&sb, "blobs/%s", e.name)
			rel := strings.to_string(sb)
			sz := u64(0)
			if st, serr := s.io.stat_path(s.io.ctx, rel); serr == .None && st.exists {
				sz = st.size
			}
			if s.io.remove(s.io.ctx, rel) == .None {
				if strings.has_suffix(e.name, ".tmp") {
					stats.temps_removed += 1
				} else {
					stats.blobs_removed += 1
				}
				stats.bytes_reclaimed += sz
			}
		}
	}

	// GC unreferenced index segments.
	i_entries, ierr := s.io.list_dir(s.io.ctx, "indexes", s.allocator)
	if ierr != .None && ierr != .Not_Found {
		return {}, serr_from_io(ierr, "failed to list indexes directory")
	}
	if ierr == .None {
		defer tape.destroy_store_dir_entries(i_entries, s.allocator)
		for e in i_entries {
			if e.is_dir { continue }
			if _, keep := live_indexes[e.name]; keep { continue }
			strings.builder_reset(&sb)
			fmt.sbprintf(&sb, "indexes/%s", e.name)
			rel := strings.to_string(sb)
			sz := u64(0)
			if st, serr := s.io.stat_path(s.io.ctx, rel); serr == .None && st.exists {
				sz = st.size
			}
			if s.io.remove(s.io.ctx, rel) == .None {
				if strings.has_suffix(e.name, ".tmp") {
					stats.temps_removed += 1
				} else {
					stats.indexes_removed += 1
				}
				stats.bytes_reclaimed += sz
			}
		}
	}

	// GC orphan *.tmp files in store root (NEVER touch LOCK or manifest.stdb).
	r_entries, rerr := s.io.list_dir(s.io.ctx, "", s.allocator)
	if rerr != .None && rerr != .Not_Found {
		return {}, serr_from_io(rerr, "failed to list store directory")
	}
	if rerr == .None {
		defer tape.destroy_store_dir_entries(r_entries, s.allocator)
		for e in r_entries {
			if e.is_dir || spell.ascii_eq_fold(e.name, "LOCK") || e.name == "manifest.stdb" { continue }
			if !strings.has_suffix(e.name, ".tmp") { continue }
			sz := u64(0)
			if st, serr := s.io.stat_path(s.io.ctx, e.name); serr == .None && st.exists {
				sz = st.size
			}
			if s.io.remove(s.io.ctx, e.name) == .None {
				stats.temps_removed += 1
				stats.bytes_reclaimed += sz
			}
		}
	}

	return stats, {}
}
