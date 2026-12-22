package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"

// Arrow C Data Interface & C Stream Interface C ABI entry points:
// `stury_doc_export_arrow`, `stury_doc_export_arrow_stream`, `stury_arrow_stream_open`,
// `stury_doc_from_arrow`, and null-safe `stury_arrow_*_release` helpers.

STURY_ARROW_UTF8_VIEW  :: u32(1) << 0
STURY_ARROW_BORROW_SRC :: u32(1) << 1

@(private = "file")
KNOWN_ARROW_EXPORT_FLAGS :: STURY_ARROW_UTF8_VIEW | STURY_ARROW_BORROW_SRC

#assert(u32(1) << u32(engine.Arrow_Export_Flag.Utf8_View) == STURY_ARROW_UTF8_VIEW)
#assert(u32(1) << u32(engine.Arrow_Export_Flag.Borrow_Src) == STURY_ARROW_BORROW_SRC)

when size_of(rawptr) == 8 {
	#assert(size_of(engine.Arrow_Schema) == 72)
	#assert(size_of(engine.Arrow_Array) == 80)
	#assert(size_of(engine.Arrow_Array_Stream) == 40)
}

@(private = "file")
arrow_flags_from_c :: #force_inline proc "contextless" (flags: u32) -> (out: engine.Arrow_Export_Flags, ok: bool) {
	if (flags & ~KNOWN_ARROW_EXPORT_FLAGS) != 0 {
		return {}, false
	}
	return transmute(engine.Arrow_Export_Flags)flags, true
}

@(private = "file")
try_build_ndjson_array :: proc(
	eff_src: []u8,
	tape_opts: tape.Options,
	alloc: runtime.Allocator,
) -> (doc: tape.Document, ok: bool) {
	recs, oerr := engine.records_open(eff_src, engine.spec_of_id(.Json), .Lines, tape_opts, nil, alloc)
	if oerr != nil || recs == nil {
		return {}, false
	}
	defer tape.destroy_records(recs)

	buf := make([dynamic]u8, 0, len(eff_src) + 4, alloc)
	defer delete(buf)
	if _, aerr := append(&buf, '['); aerr != nil {
		return {}, false
	}
	count := 0
	batch: [64]tape.Record = ---
	for {
		got := tape.records_next(recs, batch[:], alloc)
		if got == 0 {
			if recs.err != nil {
				return {}, false
			}
			break
		}
		for i in 0 ..< got {
			rec := batch[i]
			if rec.err != nil || rec.hi > u64(len(eff_src)) || rec.lo > rec.hi {
				return {}, false
			}
			if count > 0 {
				if _, cerr := append(&buf, ','); cerr != nil {
					return {}, false
				}
			}
			if _, aerr := append(&buf, ..eff_src[rec.lo:rec.hi]); aerr != nil {
				return {}, false
			}
			count += 1
		}
	}
	if count == 0 {
		return {}, false
	}
	if _, aerr := append(&buf, ']'); aerr != nil {
		return {}, false
	}
	owned_src, serr := make([]u8, len(buf), alloc)
	if serr != nil {
		return {}, false
	}
	copy(owned_src, buf[:])
	built, berr := engine.build(owned_src, engine.spec_of_id(.Json), tape_opts, alloc)
	if berr != nil {
		delete(owned_src, alloc)
		return {}, false
	}
	if .Owns_Src not_in built.flags {
		built.flags += {.Owns_Src}
	} else {
		delete(owned_src, alloc)
	}
	return built, true
}

@(export)
stury_doc_export_arrow :: proc "c" (
	a: ^Arena,
	doc: ^tape.Document,
	flags: u32,
	out_schema: ^engine.Arrow_Schema,
	out_array: ^engine.Arrow_Array,
) -> Err {
	context = runtime.default_context()
	if out_schema != nil { out_schema^ = {} }
	if out_array != nil { out_array^ = {} }
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	if out_schema == nil || out_array == nil {
		return err_static(.Invalid_Arg, "null Arrow output pointer")
	}
	eflags, fok := arrow_flags_from_c(flags)
	if !fok {
		return err_static(.Invalid_Arg, "unknown Arrow export flags")
	}
	if werr := engine.arrow_export_doc(doc, eflags, out_schema, out_array, runtime.default_allocator()); werr != nil {
		return err_from_write(a, werr, doc, engine.spec_of_id(.Arrow))
	}
	return err_ok()
}

@(export)
stury_doc_export_arrow_stream :: proc "c" (
	a: ^Arena,
	doc: ^tape.Document,
	flags: u32,
	batch_rows: u64,
	out_stream: ^engine.Arrow_Array_Stream,
) -> Err {
	context = runtime.default_context()
	if out_stream != nil { out_stream^ = {} }
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	if out_stream == nil {
		return err_static(.Invalid_Arg, "null Arrow stream output pointer")
	}
	if batch_rows > u64(max(int)) {
		return err_static(.Invalid_Arg, "batch_rows exceeds maximum range")
	}
	eflags, fok := arrow_flags_from_c(flags)
	if !fok {
		return err_static(.Invalid_Arg, "unknown Arrow export flags")
	}
	if werr := engine.arrow_export_doc_stream(doc, eflags, int(batch_rows), out_stream, take_doc = false, allocator = runtime.default_allocator()); werr != nil {
		return err_from_write(a, werr, doc, engine.spec_of_id(.Arrow_Stream))
	}
	return err_ok()
}

@(export)
stury_arrow_stream_open :: proc "c" (
	a: ^Arena,
	data: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	flags: u32,
	opts: ^Build_Opts,
	out_stream: ^engine.Arrow_Array_Stream,
) -> Err {
	context = runtime.default_context()
	if out_stream != nil { out_stream^ = {} }
	if out_stream == nil {
		return err_static(.Invalid_Arg, "null Arrow stream output pointer")
	}
	eflags, fok := arrow_flags_from_c(flags)
	if !fok {
		return err_static(.Invalid_Arg, "unknown Arrow export flags")
	}
	heap_alloc := runtime.default_allocator()
	bytes, id, tape_opts, perr := parse_input_and_build_opts(data, n, fmt_id, opts, heap_alloc)
	if perr.code != .Ok {
		return perr
	}
	spec := engine.spec_of_id(id)

	eff_src, _, owned_src, derr := engine.maybe_decompress(bytes, spec, engine.decompress_opts_for_budget(tape_opts.budget), heap_alloc)
	if derr != .None {
		return err_from_decompress(derr, "decompression limit exceeded", "unsupported compression", "invalid compressed input")
	}
	src_adopted := false
	defer if owned_src && !src_adopted { delete(eff_src, heap_alloc) }

	// Fast path for Arrow IPC File and Stream: expose RecordBatches directly without building a `tape.Document`.
	// Dictionary-encoded IPC returns `.Unsupported_Type` and falls through to the general decode path below.
	if id == .Arrow || id == .Arrow_Stream {
		ipc_flags := eflags - {.Borrow_Src} if owned_src else eflags
		oerr := engine.arrow_open_ipc_stream(eff_src, id == .Arrow_Stream, ipc_flags, tape_opts, out_stream, heap_alloc)
		if oerr == nil {
			return err_ok()
		}
		is_unsupported_type := false
		if flt, ok := oerr.(tape.Fault); ok && flt.rules != nil && int(flt.detail) < len(flt.rules.details) {
			is_unsupported_type = flt.rules.details[flt.detail].code == "unsupported_type"
		}
		if !is_unsupported_type {
			return err_from_tape(a, oerr, eff_src, id, decompressed = owned_src)
		}
	}

	// General path for all other formats (Parquet, DSV, JSON, NDJSON, XLSX, ODS, YAML, CBOR, .bstury, etc.)
	// and dictionary-encoded Arrow IPC.

	doc, berr := engine.build(eff_src, spec, tape_opts, heap_alloc)
	if berr != nil && id == .Json {
		if nd_doc, nd_ok := try_build_ndjson_array(eff_src, tape_opts, heap_alloc); nd_ok {
			doc = nd_doc
			berr = nil
		}
	}
	if berr != nil {
		return err_from_tape(a, berr, eff_src, id, decompressed = owned_src)
	}
	if owned_src && .Owns_Src not_in doc.flags {
		doc.flags += {.Owns_Src}
		src_adopted = true
	} else if .Borrow_Src not_in eflags && .Owns_Src not_in doc.flags && len(doc.src) > 0 {
		// Default non-borrow mode must not depend on caller's `data` after `stury_arrow_stream_open` returns.
		cp, cerr := make([]u8, len(doc.src), heap_alloc)
		if cerr != nil {
			tape.destroy_document(&doc)
			return err_static(.No_Memory, "out of memory")
		}
		copy(cp, doc.src)
		doc.src = cp
		doc.flags += {.Owns_Src}
	}

	// When `doc` owns its source (decompressed, NDJSON, Parquet, Arrow, Sheet, etc.), `doc.src` dies
	// with the stream, so yielded arrays must not borrow `doc.src` past `stream.release`.
	stream_flags := eflags - {.Borrow_Src} if .Owns_Src in doc.flags else eflags
	if werr := engine.arrow_export_doc_stream(&doc, stream_flags, 0, out_stream, take_doc = true, allocator = heap_alloc); werr != nil {
		tape.destroy_document(&doc)
		return err_from_write(a, werr, nil, engine.spec_of_id(.Arrow_Stream))
	}
	return err_ok()
}

@(export)
stury_doc_from_arrow :: proc "c" (
	a: ^Arena,
	schema: ^engine.Arrow_Schema,
	array: ^engine.Arrow_Array,
	out_doc: ^^tape.Document,
) -> Err {
	context = runtime.default_context()
	if out_doc == nil {
		return err_static(.Invalid_Arg, "null output document pointer")
	}
	out_doc^ = nil
	if schema == nil || array == nil || schema.release == nil || array.release == nil {
		return err_static(.Invalid_Arg, "null or released Arrow schema/array")
	}
	heap_alloc := runtime.default_allocator()
	doc, ierr := engine.arrow_import_doc(schema, array, heap_alloc)
	if ierr != nil {
		return err_from_tape(a, ierr, nil, .Arrow, has_fmt = true)
	}
	doc_ptr, aerr := new(tape.Document, heap_alloc)
	if aerr != nil || doc_ptr == nil {
		tape.destroy_document(&doc)
		return err_static(.No_Memory, "out of memory")
	}
	doc_ptr^ = doc
	out_doc^ = doc_ptr
	return err_ok()
}

@(export)
stury_arrow_schema_release :: proc "c" (schema: ^engine.Arrow_Schema) {
	engine.arrow_schema_release(schema)
}

@(export)
stury_arrow_array_release :: proc "c" (array: ^engine.Arrow_Array) {
	engine.arrow_array_release(array)
}

@(export)
stury_arrow_stream_release :: proc "c" (stream: ^engine.Arrow_Array_Stream) {
	engine.arrow_stream_release(stream)
}
