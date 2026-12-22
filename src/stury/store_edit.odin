package stury

import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import ops_edit "stury:lib/ops/edit"
import "stury:lib/query"

// Store in-place document editing (`store_edit`):
// - Supports both `jq` filter updates and `sq` `update { ... }` programs.
// - When `entry.has_raw`: decompresses `.raw.zst` -> runs lossless surgical `engine.edit_commit` ->
//   writes updated `.raw.zst` + re-encodes `.bstury` -> atomic manifest commit (keeping every
//   untargeted byte, comment, whitespace, and formatting verbatim).
// - When `!entry.has_raw`: loads `.bstury` -> runs overlay edit -> dispatches `.bstury`-backed
//   spreadsheets directly to `sheet.commit` (preserving ZIP archive), framed multi-doc to per-doc
//   `.bstury`, and other docs (including Arrow/Parquet/CBOR/MessagePack/large CSV/JSON) via
//   `bstury.commit` preserving `doc.ext` and `origin_format`.

Store_Edit_Options :: struct {
	is_sq:  bool,
	budget: tape.Budget,
}

@(private = "file")
Compiled_Store_Edit :: struct {
	is_sq:   bool,
	jq_prog: ^Jq_Program,
	sq_prog: ^Sq_Program,
}

@(private = "file")
destroy_compiled_store_edit :: proc(ce: ^Compiled_Store_Edit) {
	if ce.jq_prog != nil { jq_destroy(ce.jq_prog) }
	if ce.sq_prog != nil { sq_destroy(ce.sq_prog) }
	ce^ = {}
}

@(private = "file")
compile_store_edit :: proc(expr: string, is_sq: bool, allocator: runtime.Allocator) -> (ce: Compiled_Store_Edit, err: Store_Error) {
	if len(expr) == 0 {
		return {}, serr_static(.Invalid_Option, "edit expression is empty")
	}
	if is_sq {
		sp, qerr, msg := sq_compile(expr, {implicit_mode = .Update}, allocator)
		if qerr != .None || sp == nil {
			if len(msg) > 0 {
				return {}, serr_owned(.Compile_Error, msg, allocator)
			}
			return {}, serr_static(.Compile_Error, "failed to compile sq update program")
		}
		if len(msg) > 0 { delete(msg, allocator) }
		if !sq_program_is_update(sp) {
			sq_destroy(sp)
			return {}, serr_static(.Compile_Error, "sq edit requires an update program")
		}
		return {is_sq = true, sq_prog = sp}, {}
	}
	jp, jerrs := jq_compile(expr, {}, allocator)
	if len(jerrs) > 0 || jp == nil {
		msg := jq_compile_error_message(jerrs, allocator, expr)
		if jp != nil { jq_destroy(jp) }
		if len(msg) > 0 {
			return {}, serr_owned(.Compile_Error, msg, allocator)
		}
		return {}, serr_static(.Compile_Error, "failed to compile jq edit filter")
	}
	return {is_sq = false, jq_prog = jp}, {}
}

@(private = "file")
apply_compiled_edit :: proc(ov: ^ops_edit.Overlay, ce: ^Compiled_Store_Edit, budget: tape.Budget, allocator: runtime.Allocator) -> Store_Error {
	res: Query_Result
	if ce.is_sq {
		res = overlay_apply_sq(ov, ce.sq_prog, budget, allocator)
	} else {
		res = overlay_apply_jq(ov, ce.jq_prog, budget, allocator)
	}
	defer query_result_destroy(&res)
	if res.edit_err != nil {
		msg := edit_format_error(res.edit_err, allocator)
		return serr_owned(.Edit_Error, msg, allocator)
	}
	if res.err != .None {
		if len(res.message) > 0 {
			cl, cerr := strings.clone(res.message, allocator)
			if cerr == nil {
				return serr_owned(.Edit_Error, cl, allocator)
			}
		}
		return serr_static(.Edit_Error, "edit evaluation failed")
	}
	return {}
}

@(private = "file")
Restored_Read_Opts :: struct {
	dsv_opts: tape.Dsv_Options,
	has_dsv:  bool,
	infer:    bool,
	dups:     tape.Duplicates,
}

@(private = "file")
read_opts_from_bstury_blob :: proc(blob: []u8, fam: engine.Family, budget: tape.Budget, allocator: runtime.Allocator) -> Restored_Read_Opts {
	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(budget)}
	ld, lerr := engine.bstury_load_document(blob, lopts, allocator)
	if lerr.kind != .None {
		return {}
	}
	defer engine.bstury_destroy(&ld)
	res: Restored_Read_Opts
	if ld.document.format != nil {
		res.dups = ld.document.format.dups
	}
	if ld.document.ext != nil {
		#partial switch f in ld.document.ext.format {
		case tape.Tabular_Ext:
			res.dsv_opts = f.options
			res.has_dsv = true
			res.infer = f.options.infer
		case tape.Html_Ext:
			res.infer = f.infer
		}
	}
	if fam == .Xml && !res.infer {
		for nd in ld.document.nodes {
			if nd.role == .Value && (nd.kind == .Number || nd.kind == .True || nd.kind == .False) {
				res.infer = true
				break
			}
		}
	}
	return res
}

@(private = "file")
is_json_delim_or_ws :: proc "contextless" (b: u8) -> bool {
	switch b {
	case ' ', '\t', '\n', '\r', '{', '}', '[', ']', '"', '\'':
		return true
	}
	return false
}

@(private = "file")
store_edit_raw_bytes :: proc(
	raw: []u8,
	fe: engine.Format_Entry,
	record_mode: query.Store_Record_Mode,
	origin_framing: engine.Framing,
	restored: Restored_Read_Opts,
	ce: ^Compiled_Store_Edit,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> (edited: []u8, err: Store_Error) {
	ro := tape.Options{budget = budget, dups = restored.dups}
	if fe.family == .Dsv && restored.has_dsv {
		ro.format = restored.dsv_opts
	} else if (fe.family == .Xml || fe.family == .Html) && restored.infer {
		ro.format = tape.Xml_Options{infer = true}
	}
	eopts := engine.Edit_Options{budget = budget}

	if record_mode == .Framed_Docs {
		tfr, ok_fr := engine.to_tape_framing(origin_framing)
		if !ok_fr { tfr = .Concatenated }
		rec_it, oerr := engine.records_open(raw, fe.spec, tfr, ro, nil, allocator)
		if oerr != nil {
			return nil, serr_from_tape_parse(oerr, raw, fe.format, "failed to open framed source document", allocator)
		}
		defer tape.destroy_records(rec_it)

		out := make([dynamic]u8, 0, len(raw), allocator)
		defer if err.kind != .None { delete(out) }

		prev_end := u64(0)
		batch: [16]tape.Record
		for {
			n := tape.records_next(rec_it, batch[:], allocator)
			for i in 0 ..< n {
				r := batch[i]
				if r.err != nil {
					return nil, serr_from_tape_parse(r.err, raw, fe.format, "parse error inside framed source document", allocator)
				}
				// Preserve untouched inter-record bytes verbatim.
				if r.lo > prev_end {
					if _, aerr := append(&out, ..raw[prev_end:r.lo]); aerr != nil {
						return nil, serr_static(.Out_Of_Memory, "out of memory stitching framed edit")
					}
				}
				rec_slice := raw[r.lo:r.hi]
				doc, berr := engine.build(rec_slice, fe.spec, ro, allocator, decompress = false)
				if berr != nil {
					return nil, serr_from_tape_parse(berr, rec_slice, fe.format, "failed to parse framed record for edit", allocator)
				}
				ov: ops_edit.Overlay
				if oerr2 := ops_edit.init(&ov, &doc, allocator); oerr2 != nil {
					tape.destroy_document(&doc)
					return nil, serr_static(.Edit_Error, "failed to open edit overlay")
				}
				aerr := apply_compiled_edit(&ov, ce, budget, allocator)
				if aerr.kind != .None {
					ops_edit.destroy(&ov)
					tape.destroy_document(&doc)
					return nil, aerr
				}
				cres, cerr := engine.edit_commit(&ov, fe.spec, eopts, allocator)
				ops_edit.destroy(&ov)
				tape.destroy_document(&doc)
				if cerr != nil {
					engine.destroy_commit_result(&cres)
					msg := edit_format_error(cerr, allocator)
					return nil, serr_owned(.Edit_Error, msg, allocator)
				}
				// Prevent adjacent edited records with zero inter-record bytes from merging tokens.
				if r.lo == prev_end && len(out) > 0 {
					if origin_framing == .Concatenated && fe.family == .Json && len(cres.bytes) > 0 &&
					   !is_json_delim_or_ws(out[len(out) - 1]) && !is_json_delim_or_ws(cres.bytes[0]) {
						if _, serr_sp := append(&out, ' '); serr_sp != nil {
							engine.destroy_commit_result(&cres)
							return nil, serr_static(.Out_Of_Memory, "out of memory separating concatenated records")
						}
					} else if fe.family == .Yaml && out[len(out) - 1] != '\n' {
						if _, serr_nl := append(&out, '\n'); serr_nl != nil {
							engine.destroy_commit_result(&cres)
							return nil, serr_static(.Out_Of_Memory, "out of memory separating yaml records")
						}
					}
				}
				_, ap_err := append(&out, ..cres.bytes)
				engine.destroy_commit_result(&cres)
				if ap_err != nil {
					return nil, serr_static(.Out_Of_Memory, "out of memory appending edited record")
				}
				prev_end = r.hi
			}
			if n < len(batch) { break }
		}
		if rec_it.err != nil {
			return nil, serr_from_tape_parse(rec_it.err, raw, fe.format, "trailing parse error in framed source document", allocator)
		}
		if prev_end < u64(len(raw)) {
			if _, aerr := append(&out, ..raw[prev_end:]); aerr != nil {
				return nil, serr_static(.Out_Of_Memory, "out of memory appending trailing raw bytes")
			}
		}
		shrink(&out)
		return out[:], {}
	}

	doc, berr := engine.build(raw, fe.spec, ro, allocator, decompress = false)
	if berr != nil {
		return nil, serr_from_tape_parse(berr, raw, fe.format, "failed to parse stored source for edit", allocator)
	}
	defer tape.destroy_document(&doc)

	ov: ops_edit.Overlay
	if oerr := ops_edit.init(&ov, &doc, allocator); oerr != nil {
		return nil, serr_static(.Edit_Error, "failed to open edit overlay")
	}
	defer ops_edit.destroy(&ov)

	if aerr := apply_compiled_edit(&ov, ce, budget, allocator); aerr.kind != .None {
		return nil, aerr
	}

	cres, cerr := engine.edit_commit(&ov, fe.spec, eopts, allocator)
	if cerr != nil {
		engine.destroy_commit_result(&cres)
		msg := edit_format_error(cerr, allocator)
		return nil, serr_owned(.Edit_Error, msg, allocator)
	}
	out := cres.bytes
	cres.bytes = nil
	engine.destroy_commit_result(&cres)
	return out, {}
}

// Edits a stored document in place under `lock_exclusive` using a `jq` filter or `sq` update program.
@(require_results)
store_edit :: proc(
	s: ^Store,
	path_or_alias: string,
	expr: string,
	opts := Store_Edit_Options{},
) -> Store_Error {
	if s == nil || !s.opened {
		return serr_static(.Invalid_Option, "store is not open")
	}
	ce, cerr := compile_store_edit(expr, opts.is_sq, s.allocator)
	if cerr.kind != .None {
		return cerr
	}
	defer destroy_compiled_store_edit(&ce)

	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return rerr
	}
	next_man, merr := query.clone_manifest(&s.manifest, s.allocator)
	if merr != .None {
		return serr_from_manifest(merr)
	}
	defer query.destroy_manifest(&next_man)

	idx, found := query.store_find_entry(&next_man, path_or_alias)
	if !found {
		return serr_static(.Not_Found, "entry not found in store")
	}
	entry := &next_man.files[idx]
	orig_fe, has_orig_fe := engine.entry_of_tape_id(entry.origin_format)
	if !has_orig_fe {
		orig_fe, _ = engine.entry_of_id(.Json)
	}

	old_bst_rel, ok1 := store_blob_rel_path(entry.file_id, entry.generation, ".bstury", s.allocator)
	if !ok1 { return serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
	defer delete(old_bst_rel, s.allocator)

	new_gen := entry.generation + 1
	new_bst_bytes: []u8
	new_raw_zst: []u8
	new_cols: []string
	new_rows := entry.row_count
	new_byte_size := entry.byte_size
	new_root_kind := entry.root_kind
	new_record_mode := entry.record_mode
	new_origin_framing := entry.origin_framing
	defer if len(new_bst_bytes) > 0 { delete(new_bst_bytes, s.allocator) }
	defer if len(new_raw_zst) > 0 { delete(new_raw_zst, s.allocator) }
	defer {
		for c in new_cols { if len(c) > 0 { delete(c, s.allocator) } }
		if len(new_cols) > 0 { delete(new_cols, s.allocator) }
	}

	if entry.has_raw {
		// Surgical byte-verbatim edit over `.raw.zst` sidecar!
		old_raw_rel, ok2 := store_blob_rel_path(entry.file_id, entry.generation, ".raw.zst", s.allocator)
		if !ok2 { return serr_static(.Out_Of_Memory, "out of memory formatting sidecar path") }
		defer delete(old_raw_rel, s.allocator)

		raw_comp, rerr := s.io.read_file(s.io.ctx, old_raw_rel, s.allocator)
		if rerr != .None {
			return serr_from_io(rerr, "failed to read stored source")
		}
		defer delete(raw_comp, s.allocator)

		raw_buf, derr := store_decompress_raw(raw_comp, entry.byte_size, opts.budget, s.allocator)
		if derr.kind != .None {
			return derr
		}
		defer if len(raw_buf) > 0 { delete(raw_buf, s.allocator) }

		restored: Restored_Read_Opts
		if old_bst, berr := s.io.read_file(s.io.ctx, old_bst_rel, s.allocator); berr == .None {
			restored = read_opts_from_bstury_blob(old_bst, orig_fe.family, opts.budget, s.allocator)
			delete(old_bst, s.allocator)
		}

		orig_fr := engine.Framing(entry.origin_framing) if entry.origin_framing <= u8(engine.Framing.Concatenated) else engine.Framing.Single
		edited_raw, eerr := store_edit_raw_bytes(raw_buf, orig_fe, entry.record_mode, orig_fr, restored, &ce, opts.budget, s.allocator)
		if eerr.kind != .None {
			return eerr
		}
		defer delete(edited_raw, s.allocator)

		// Re-ingest edited raw bytes into canonical binary form while preserving format/dups/infer/DSV options.
		put_opts := Store_Put_Options {
			spec        = orig_fe.spec,
			framing     = orig_fr,
			has_framing = true,
			infer       = restored.infer,
			dups        = restored.dups,
			budget      = opts.budget,
		}
		if restored.has_dsv {
			put_opts.delimiter = restored.dsv_opts.delimiter
			put_opts.no_header = restored.dsv_opts.no_header
		}
		ib, plain, plain_owned, ierr := store_ingest_bytes(entry.path, edited_raw, put_opts, s.allocator, already_decompressed = true)
		if ierr.kind != .None {
			return ierr
		}
		defer if plain_owned { delete(plain, s.allocator) }
		new_bst_bytes = ib.bstury_bytes
		ib.bstury_bytes = nil
		new_cols = ib.columns
		ib.columns = nil
		new_rows = ib.row_count
		new_byte_size = u64(len(edited_raw))
		new_root_kind = ib.root_kind
		new_record_mode = ib.record_mode
		new_origin_framing = ib.origin_framing
		destroy_ingested_blob(&ib)

		comp, zerr := engine.compress_bytes(.Zstd, edited_raw, {checksum = true}, s.allocator)
		if zerr != .None {
			return serr_static(.Write_Error, "failed to compress edited raw source")
		}
		new_raw_zst = comp
	} else {
		// Semantic binary fallback path (binary formats, spreadsheets with embedded archive, large tables).
		old_bst, rerr := s.io.read_file(s.io.ctx, old_bst_rel, s.allocator)
		if rerr != .None {
			return serr_from_io(rerr, "failed to read stored document")
		}
		defer delete(old_bst, s.allocator)

		lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(opts.budget)}
		eopts := engine.Edit_Options{budget = opts.budget, own_src = true}
		bst_spec := engine.Spec(engine.Bstury_Spec.Bstury)

		if entry.record_mode == .Framed_Docs {
			stream, lerr2 := engine.bstury_load_documents(old_bst, lopts, s.allocator)
			if lerr2.kind != .None {
				return serr_static(.Corrupt_Blob, "failed to decode stored framed document")
			}
			defer engine.bstury_destroy(&stream)

			new_docs := make([dynamic]tape.Document, 0, len(stream.docs), s.allocator)
			defer {
				for &d in new_docs { tape.destroy_document(&d) }
				delete(new_docs)
			}

			for i in 0 ..< len(stream.docs) {
				ov: ops_edit.Overlay
				if oerr := ops_edit.init(&ov, &stream.docs[i].document, s.allocator); oerr != nil {
					return serr_static(.Edit_Error, "failed to open framed overlay")
				}
				aerr := apply_compiled_edit(&ov, &ce, opts.budget, s.allocator)
				if aerr.kind != .None {
					ops_edit.destroy(&ov)
					return aerr
				}
				rebuilt_doc, cres, com_err := engine.bstury_commit_any(true, &ov, .Bstury, eopts, s.allocator)
				ops_edit.destroy(&ov)
				engine.destroy_commit_result(&cres)
				if com_err != nil {
					tape.destroy_document(&rebuilt_doc)
					msg := edit_format_error(com_err, s.allocator)
					return serr_owned(.Edit_Error, msg, s.allocator)
				}
				if _, ap_err := append(&new_docs, rebuilt_doc); ap_err != nil {
					tape.destroy_document(&rebuilt_doc)
					return serr_static(.Out_Of_Memory, "out of memory collecting edited framed docs")
				}
			}

			total_src := 0
			for &d in new_docs { total_src += len(d.src) }
			orig_fid := stream.info.origin_format_id if stream.info.origin_format_id != 0 else entry.origin_format
			sopts := engine.Bstury_Save_Options {
				compression         = .Zstd,
				preserve_styles     = true,
				preserve_archive    = true,
				origin_framing      = stream.info.origin_framing,
				origin_format_id    = orig_fid,
				per_doc_compression = store_framed_per_doc_compression(len(new_docs), total_src),
			}
			blob, serr := engine.bstury_save_documents(new_docs[:], sopts, s.allocator)
			if serr.kind != .None {
				return serr_static(.Write_Error, "failed to encode edited framed document")
			}
			new_bst_bytes = blob
			new_rows = u64(len(new_docs))
			if len(new_docs) > 0 && len(new_docs[0].nodes) > 0 {
				new_root_kind = new_docs[0].nodes[0].kind
			}
		} else {
			ld, lerr2 := engine.bstury_load_document(old_bst, lopts, s.allocator)
			if lerr2.kind != .None {
				return serr_static(.Corrupt_Blob, "failed to decode stored document")
			}
			defer engine.bstury_destroy(&ld)

			ov: ops_edit.Overlay
			if oerr := ops_edit.init(&ov, &ld.document, s.allocator); oerr != nil {
				return serr_static(.Edit_Error, "failed to open edit overlay")
			}
			defer ops_edit.destroy(&ov)

			if aerr := apply_compiled_edit(&ov, &ce, opts.budget, s.allocator); aerr.kind != .None {
				return aerr
			}

			// Spreadsheets carrying embedded ZIP archive: surgically patch ZIP via `sheet.commit_document`
			// (preserving `Sheet_Options` and archive) and save canonical binary form.
			if orig_fe.family == .Sheet && ld.document.ext != nil && len(ld.document.ext.sheet.archive) > 0 {
				patched_doc, cres, com_err := engine.edit_commit_document(&ov, orig_fe.spec, eopts, s.allocator)
				if com_err != nil {
					engine.destroy_commit_result(&cres)
					tape.destroy_document(&patched_doc)
					msg := edit_format_error(com_err, s.allocator)
					return serr_owned(.Edit_Error, msg, s.allocator)
				}
				defer engine.destroy_commit_result(&cres)
				defer tape.destroy_document(&patched_doc)

				sopts := engine.Bstury_Save_Options {
					compression      = .Zstd,
					preserve_styles  = true,
					preserve_archive = true,
					origin_framing   = .Single,
					origin_format_id = entry.origin_format,
				}
				blob, serr := engine.bstury_save_document(&patched_doc, sopts, s.allocator)
				if serr.kind != .None {
					return serr_static(.Write_Error, "failed to encode patched spreadsheet")
				}
				new_bst_bytes = blob
				if patched_doc.ext != nil && len(patched_doc.ext.sheet.archive) > 0 {
					new_byte_size = u64(len(patched_doc.ext.sheet.archive))
				} else if len(cres.bytes) > 0 {
					new_byte_size = u64(len(cres.bytes))
				}
				cols, rows, cok := extract_doc_columns(&patched_doc, s.allocator)
				if !cok {
					return serr_static(.Out_Of_Memory, "out of memory extracting columns")
				}
				new_cols = cols
				new_rows = rows
				new_record_mode = .Tabular_Rows if engine.bstury_is_tabular_doc(&patched_doc) else .Single_Doc
				if len(patched_doc.nodes) > 0 {
					new_root_kind = patched_doc.nodes[0].kind
				}
			} else {
				// All other non-raw formats (Arrow, Parquet, CBOR, MessagePack, large CSV/JSON/YAML/etc.):
				// commit through `bstury.commit(want_doc = true, own_src = true)` preserving `doc.ext`,
				// `Tabular_Ext`, and `origin_format` with zero redundant re-decoding.
				rebuilt_doc, cres, com_err := engine.edit_commit_document(&ov, bst_spec, eopts, s.allocator)
				if com_err != nil {
					engine.destroy_commit_result(&cres)
					tape.destroy_document(&rebuilt_doc)
					msg := edit_format_error(com_err, s.allocator)
					return serr_owned(.Edit_Error, msg, s.allocator)
				}
				defer tape.destroy_document(&rebuilt_doc)
				new_bst_bytes = cres.bytes
				cres.bytes = nil
				engine.destroy_commit_result(&cres)

				cols, rows, cok := extract_doc_columns(&rebuilt_doc, s.allocator)
				if !cok {
					return serr_static(.Out_Of_Memory, "out of memory extracting columns")
				}
				new_cols = cols
				new_rows = rows
				new_record_mode = .Tabular_Rows if engine.bstury_is_tabular_doc(&rebuilt_doc) else .Single_Doc
				if len(rebuilt_doc.nodes) > 0 {
					new_root_kind = rebuilt_doc.nodes[0].kind
				}
			}
		}
	}

	// Step 1: Write new-generation blob (+ optional raw source) via atomic write before manifest swap.
	new_bst_rel, ok3 := store_blob_rel_path(entry.file_id, new_gen, ".bstury", s.allocator)
	if !ok3 { return serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
	defer delete(new_bst_rel, s.allocator)
	if werr := s.io.write_atomic(s.io.ctx, new_bst_rel, new_bst_bytes); werr != .None {
		return serr_from_io(werr, "failed to write edited document")
	}

	if entry.has_raw {
		new_raw_rel, ok4 := store_blob_rel_path(entry.file_id, new_gen, ".raw.zst", s.allocator)
		if !ok4 { return serr_static(.Out_Of_Memory, "out of memory formatting raw source path") }
		defer delete(new_raw_rel, s.allocator)
		if werr := s.io.write_atomic(s.io.ctx, new_raw_rel, new_raw_zst); werr != .None {
			return serr_from_io(werr, "failed to write edited raw source")
		}
	}

	// Step 2: Update manifest entry, maintain active hash indexes, & atomically swap `manifest.stdb`.
	old_gen := entry.generation
	entry.generation = new_gen
	entry.bstury_size = u64(len(new_bst_bytes))
	entry.byte_size = new_byte_size
	entry.row_count = new_rows
	entry.root_kind = new_root_kind
	entry.record_mode = new_record_mode
	entry.origin_framing = new_origin_framing
	for c in entry.columns {
		if len(c) > 0 { delete(c, s.allocator) }
	}
	if len(entry.columns) > 0 { delete(entry.columns, s.allocator) }
	entry.columns = new_cols
	new_cols = nil

	if ix_err := store_update_indexes_for_file_locked(s, &next_man, entry, old_gen, new_bst_bytes, opts.budget); ix_err.kind != .None {
		return ix_err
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
