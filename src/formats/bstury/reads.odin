package bstury

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// First-class `tape.Reads` and `tape.Records` entry points for `.bstury` containers.
// Lives in Layer 1 (`lib/core/bstury`) with zero upward dependencies so `engine`, `stury`, `capi`,
// and every CLI verb (`query`, `fmt`, `check`, `edit`, `diff`, `inspect`, `schema`, `serve`) can
// read single- and multi-document `.bstury` containers uniformly.

Spec :: enum u8 {
	Bstury,
}

@(private = "file") DETAIL_TRAILING :: u8(10)

@(private = "file", rodata)
ERROR_DETAIL := [Error_Kind]u8 {
	.None                = 0,
	.Bad_Magic           = 1,
	.Unsupported_Version = 2,
	.Bad_Header          = 3,
	.Bad_Checksum        = 4,
	.Bad_Directory       = 5,
	.Bad_Stream          = 6,
	.Decompress_Failed   = 8,
	.Compress_Failed     = 9,
	.Bad_Utf8            = 7,
	.Bad_Data            = 9,
	.Limit               = 0,
	.Bad_Option          = 0,
	.Unsupported         = 11,
	.Out_Of_Memory       = 0,
}

@(private, rodata)
RULES := tape.Rules{"bstury", {
	{},
	{"bad_magic", "Input is not a .bstury container"},
	{"unsupported_version", "Unsupported .bstury wire version"},
	{"bad_header", "Malformed .bstury header"},
	{"bad_checksum", "CRC-32 checksum mismatch"},
	{"bad_directory", "Malformed .bstury document directory"},
	{"bad_stream", "Malformed or truncated .bstury stream"},
	{"bad_utf8", "Invalid UTF-8 inside .bstury text stream"},
	{"decompress_failed", "Zstd decompression failed inside .bstury stream"},
	{"bad_data", "Invalid .bstury document payload"},
	{"trailing", "Container holds multiple documents; use framed record streaming"},
	{"unsupported", "Operation not supported for this .bstury document"},
}}

// Returns the static `tape.Format` handle for `spec`, or nil if out of range.
as :: proc "contextless" (spec := Spec.Bstury) -> ^tape.Format {
	return &SPEC_FORMATS[.Bstury] if spec == .Bstury else nil
}

// Returns the `tape.Reads` dispatch table for `spec`, or nil if out of range.
reads :: proc "contextless" (spec := Spec.Bstury) -> ^tape.Reads {
	return tape.format_reads(Spec, tape.FORMAT_ID_BSTURY, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec == .Bstury else nil
}

// Translates a `tape.Budget` into `bstury.Load_Limits` (bounding node/fact counts from `memory`
// so tiny `All_Null` tabular streams cannot exceed `--max-memory`).
@(require_results)
limits_from_budget :: proc "contextless" (b: tape.Budget) -> (lim: Load_Limits) {
	if b.memory > 0 {
		lim.max_file_bytes = b.memory
		lim.max_decompressed_bytes = b.memory
		lim.max_arena_bytes = b.memory
		node_cap := b.memory / u64(size_of(tape.Node))
		fact_cap := b.memory / u64(size_of(tape.Fact))
		lim.max_nodes = u32(min(max(node_cap, u64(1)), u64(max(u32))))
		lim.max_facts = u32(min(max(fact_cap, u64(1)), u64(max(u32))))
	}
	if b.nodes > 0 {
		lim.max_nodes = min(lim.max_nodes, b.nodes) if lim.max_nodes > 0 else b.nodes
	}
	if b.depth > 0 {
		lim.max_depth = b.depth
	}
	return lim
}

// Maps a `bstury.Error` into the shared `tape.Error` union.
@(require_results)
tape_error_of :: proc "contextless" (err: Error) -> tape.Error {
	switch err.kind {
	case .None:
		return nil
	case .Out_Of_Memory:
		return runtime.Allocator_Error.Out_Of_Memory
	case .Bad_Option:
		return tape.Bad_Option{err.detail if len(err.detail) > 0 else "options"}
	case .Limit:
		k := err.budget if err.budget != .None else tape.Budget_Kind.Memory
		return tape.Exceeded{at = err.at, kind = k}
	case .Bad_Stream:
		return tape.Fault{at = err.at, kind = .Truncated, rules = &RULES, detail = ERROR_DETAIL[.Bad_Stream]}
	case .Bad_Magic, .Unsupported_Version, .Bad_Header, .Bad_Checksum, .Bad_Directory,
	     .Bad_Utf8, .Decompress_Failed, .Compress_Failed, .Bad_Data, .Unsupported:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = ERROR_DETAIL[err.kind]}
	}
	return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = ERROR_DETAIL[.Bad_Data]}
}

// Validates an entire single- or multi-document `.bstury` container in O(max_depth) peak memory per document
// (without allocating `nodes[]`, `counts[]`, `facts[]`, `slots[]`, or `doc_src`), verifying file header,
// non-overlapping directory, CRC-32, zstd streams, UTF-8, and budgets.
@(require_results)
validate :: proc(src: []u8, spec := Spec.Bstury, opts := tape.Options{}, allocator := context.allocator) -> tape.Error #no_bounds_check {
	if spec != .Bstury {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	if refused := tape.options_refused(&SPEC_FORMATS[.Bstury], opts); refused != nil {
		return refused
	}
	lim := effective_limits(limits_from_budget(opts.budget))
	info, herr := parse_file_header(src, lim, false)
	if herr.kind != .None {
		return tape_error_of(herr)
	}
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	ub, uerr := unpack_body(src, info, lim, &zdec, allocator)
	if uerr.kind != .None {
		return tape_error_of(uerr)
	}
	defer unpacked_body_destroy(&ub)
	prev_end := pad8(u64(FILE_HEADER_SIZE) + u64(info.doc_count) * DOC_DIR_ENTRY_SIZE)
	rem_lim := lim
	lopts := Load_Options{borrow = !ub.owned, hash_seed = opts.seed}
	for i in 0 ..< int(info.doc_count) {
		doc_off, doc_len, derr := check_doc_dir_entry(ub.data, i, prev_end, ub.body_shift)
		if derr.kind != .None {
			return tape_error_of(derr)
		}
		_, un, uf, ua, ud, lerr := decode_doc_block(ub.data, doc_off, doc_len, &zdec, lopts, rem_lim, allocator, validate_only = true, body_shift = ub.body_shift)
		if lerr.kind != .None {
			return tape_error_of(lerr)
		}
		prev_end = pad8(doc_off + doc_len)
		debit_limits(&rem_lim, un, uf, ua, ud)
	}
	return nil
}

@(private = "file")
open_single_doc :: proc "contextless" (src: []u8, spec: Spec, opts: tape.Options) -> (info: File_Info, lim: Load_Limits, err: tape.Error) {
	if spec != .Bstury {
		return {}, {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, {}, tape.Bad_Option{"pieces"}
	}
	if refused := tape.options_refused(&SPEC_FORMATS[.Bstury], opts); refused != nil {
		return {}, {}, refused
	}
	lim = effective_limits(limits_from_budget(opts.budget))
	herr: Error
	info, herr = parse_file_header(src, lim, false)
	if herr.kind != .None {
		return {}, {}, tape_error_of(herr)
	}
	if info.doc_count > 1 {
		second_off := u64(FILE_HEADER_SIZE) if get_u16(src, 10) & FILE_FLAG_BODY_ZSTD != 0 else get_u64(src, FILE_HEADER_SIZE + DOC_DIR_ENTRY_SIZE)
		return {}, {}, tape.Fault{at = second_off, kind = .Bad_Char, rules = &RULES, detail = DETAIL_TRAILING}
	}
	return info, lim, nil
}

// Builds a single `tape.Document` from a 1-document `.bstury` container (`borrow = true` when uncompressed).
// Refuses multi-document containers (`doc_count > 1`) with a `Trailing` fault so callers use `Records`.
@(require_results)
build :: proc(src: []u8, spec := Spec.Bstury, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	info, lim, oerr := open_single_doc(src, spec, opts)
	if oerr != nil {
		return {}, oerr
	}
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	ub, uerr := unpack_body(src, info, lim, &zdec, allocator)
	if uerr.kind != .None {
		return {}, tape_error_of(uerr)
	}
	defer unpacked_body_destroy(&ub)
	doc_off, doc_len, derr := check_doc_dir_entry(ub.data, 0, pad8(FILE_HEADER_SIZE + DOC_DIR_ENTRY_SIZE), ub.body_shift)
	if derr.kind != .None {
		return {}, tape_error_of(derr)
	}
	ld, _, _, _, _, lerr := decode_doc_block(ub.data, doc_off, doc_len, &zdec, {limits = lim, borrow = !ub.owned, hash_seed = opts.seed}, lim, allocator, body_shift = ub.body_shift)
	if lerr.kind != .None {
		return {}, tape_error_of(lerr)
	}
	return ld.document, nil
}

// Scans a `.bstury` container with demand-driven column/row pruning (tabular) and subtree skipping (tree).
// Preserves Goal 1: without `read.stop_early`, every unkept byte/stream is validated identically to `validate`.
@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec := Spec.Bstury, read := tape.Read_Options{}, opts := tape.Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	if demand.deep_back {
		return {}, tape.Bad_Option{"path"}
	}
	info, lim, oerr := open_single_doc(src, spec, opts)
	if oerr != nil {
		return {}, oerr
	}
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	ub, uerr := unpack_body(src, info, lim, &zdec, allocator)
	if uerr.kind != .None {
		return {}, tape_error_of(uerr)
	}
	defer unpacked_body_destroy(&ub)
	doc_off, doc_len, derr := check_doc_dir_entry(ub.data, 0, pad8(FILE_HEADER_SIZE + DOC_DIR_ENTRY_SIZE), ub.body_shift)
	if derr.kind != .None {
		return {}, tape_error_of(derr)
	}
	ld, _, _, _, _, lerr := scan_doc_block(ub.data, doc_off, doc_len, &zdec, demand, read, {limits = lim, borrow = !ub.owned, hash_seed = opts.seed}, lim, allocator, opts.dups, ub.body_shift)
	if lerr.kind != .None {
		return {}, tape_error_of(lerr)
	}
	return ld.document, nil
}

// Streaming O(1)-indexed multi-document record reader over `.bstury` containers.
Records :: struct {
	using records: tape.Records,
	inited:        bool,
	info:          File_Info,
	doc_idx:       u32,
	prev_end:      u64,
	rem_lim:       Load_Limits,
	zdec:          zstd.Decoder,
	ub:            Unpacked_Body,
	batch_docs:    [dynamic]Loaded_Document,
}

#assert(offset_of(Records, records) == 0)

@(private = "file")
records_clear_batch :: proc(r: ^Records) {
	for &ld in r.batch_docs {
		destroy_loaded(&ld)
	}
	clear(&r.batch_docs)
}

@(private = "file")
records_release :: proc(base: ^tape.Records) {
	r := container_of(base, Records, "records")
	records_clear_batch(r)
	delete(r.batch_docs)
	unpacked_body_destroy(&r.ub)
	zstd.decoder_destroy(&r.zdec)
	r.inited = false
}

// Opens a framed record reader over a single- or multi-document `.bstury` container.
records_open :: proc(
	src: []u8,
	framing := tape.Framing.Concatenated,
	spec := Spec.Bstury,
	opts := tape.Options{},
	path: []tape.Step = nil,
) -> (r: Records) {
	r.src = src
	r.framing = framing
	r.opts = opts
	r.path = path
	r.release = records_release
	if spec != .Bstury {
		r.err, r.at = tape.Bad_Option{"spec"}, .Done
		return
	}
	if opts.pieces != nil {
		r.err, r.at = tape.Bad_Option{"pieces"}, .Done
		return
	}
	if refused := tape.options_refused(&SPEC_FORMATS[.Bstury], opts); refused != nil {
		r.err, r.at = refused, .Done
		return
	}
	if framing != .Concatenated && framing != .Lines && framing != .Elements {
		r.err, r.at = tape.Bad_Option{"framing"}, .Done
		return
	}
	if len(path) > 0 {
		r.err, r.at = tape.Bad_Option{"path"}, .Done
		return
	}
	r.at = .Start
	return
}

@(private = "file")
records_ensure_init :: proc(r: ^Records, allocator: runtime.Allocator) -> bool {
	if r.at == .Done {
		return false
	}
	if r.inited {
		return true
	}
	lim := effective_limits(limits_from_budget(r.opts.budget))
	info, herr := parse_file_header(r.src, lim, false)
	if herr.kind != .None {
		r.err, r.at = tape_error_of(herr), .Done
		return false
	}
	ub, uerr := unpack_body(r.src, info, lim, &r.zdec, allocator)
	if uerr.kind != .None {
		r.err, r.at = tape_error_of(uerr), .Done
		return false
	}
	r.ub = ub
	r.info = info
	r.doc_idx = 0
	r.prev_end = pad8(u64(FILE_HEADER_SIZE) + u64(info.doc_count) * DOC_DIR_ENTRY_SIZE)
	r.rem_lim = lim
	r.batch_docs.allocator = allocator
	r.inited = true
	r.at = .Open
	return true
}

@(private = "file")
records_next_bounds :: proc(r: ^Records) -> (doc_off, doc_len: u64, ok: bool) #no_bounds_check {
	derr: Error
	doc_off, doc_len, derr = check_doc_dir_entry(r.ub.data, int(r.doc_idx), r.prev_end, r.ub.body_shift)
	if derr.kind != .None {
		r.err, r.at = tape_error_of(derr), .Done
		return 0, 0, false
	}
	if r.max_bytes > 0 && doc_len > r.max_bytes {
		r.err, r.at = tape.Fault{at = doc_off, kind = .Too_Wide, rules = &tape.RECORDS_RULES, detail = 1}, .Done
		return 0, 0, false
	}
	return doc_off, doc_len, true
}

// Validates all remaining documents in the `.bstury` container.
@(private)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	_ = out
	if !records_ensure_init(r, allocator) {
		return 0
	}
	lopts := Load_Options{borrow = !r.ub.owned, hash_seed = r.opts.seed}
	for r.doc_idx < r.info.doc_count {
		doc_off, doc_len, ok := records_next_bounds(r)
		if !ok {
			return 0
		}
		_, un, uf, ua, ud, lerr := decode_doc_block(r.ub.data, doc_off, doc_len, &r.zdec, lopts, r.rem_lim, allocator, validate_only = true, body_shift = r.ub.body_shift)
		if lerr.kind != .None {
			r.err, r.at = tape_error_of(lerr), .Done
			return 0
		}
		r.prev_end = pad8(doc_off + doc_len)
		debit_limits(&r.rem_lim, un, uf, ua, ud)
		r.doc_idx += 1
		r.index += 1
	}
	r.at = .Done
	return 0
}

// Yields byte ranges of the next batch of document blocks in the `.bstury` directory.
@(private, require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if !records_ensure_init(r, allocator) {
		return 0
	}
	limit := len(out)
	if limit == 0 {
		return 0
	}
	filled := 0
	for filled < limit && r.doc_idx < r.info.doc_count {
		doc_off, doc_len, ok := records_next_bounds(r)
		if !ok {
			break
		}
		out[filled] = {lo = doc_off, hi = doc_off + doc_len}
		r.prev_end = pad8(doc_off + doc_len)
		r.doc_idx += 1
		r.index += 1
		filled += 1
	}
	if r.doc_idx >= r.info.doc_count {
		r.at = .Done
	}
	return filled
}

// Decodes the next batch of documents from the `.bstury` container.
// Owned `Loaded_Document`s are held in `r.batch_docs` until the next `records_scan` call or `destroy_records`;
// yielded `docs[i]` are marked `.Borrowed` so callers that call `tape.destroy_document` safely no-op.
records_scan :: proc(
	r: ^Records,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	read := tape.Read_Options{},
	allocator := context.allocator,
) -> int {
	if r.at == .Done {
		return 0
	}
	if demand != nil && demand.deep_back {
		r.err, r.at = tape.Bad_Option{"path"}, .Done
		return 0
	}
	if !records_ensure_init(r, allocator) {
		return 0
	}
	records_clear_batch(r)
	cap_n := min(len(out), len(docs))
	if cap_n == 0 {
		return 0
	}
	lopts := Load_Options{borrow = !r.ub.owned, hash_seed = r.opts.seed}
	filled := 0
	for filled < cap_n && r.doc_idx < r.info.doc_count {
		doc_off, doc_len, ok := records_next_bounds(r)
		if !ok {
			break
		}
		ld: Loaded_Document = ---
		un, uf: u32 = ---, ---
		ua, ud: u64 = ---, ---
		lerr: Error = ---
		if demand != nil {
			ld, un, uf, ua, ud, lerr = scan_doc_block(r.ub.data, doc_off, doc_len, &r.zdec, demand, read, lopts, r.rem_lim, allocator, r.opts.dups, r.ub.body_shift)
		} else {
			ld, un, uf, ua, ud, lerr = decode_doc_block(r.ub.data, doc_off, doc_len, &r.zdec, lopts, r.rem_lim, allocator, body_shift = r.ub.body_shift)
		}
		if lerr.kind != .None {
			r.err, r.at = tape_error_of(lerr), .Done
			break
		}
		if _, aerr := append(&r.batch_docs, ld); aerr != nil {
			destroy_loaded(&ld)
			r.err, r.at = runtime.Allocator_Error.Out_Of_Memory, .Done
			break
		}
		d := ld.document
		d.flags += {.Borrowed}
		d.flags -= {.Owns_Src}
		d.allocator = runtime.nil_allocator()
		out[filled] = {lo = doc_off, hi = doc_off + doc_len}
		docs[filled] = d
		r.prev_end = pad8(doc_off + doc_len)
		debit_limits(&r.rem_lim, un, uf, ua, ud)
		r.doc_idx += 1
		r.index += 1
		filled += 1
	}
	if r.doc_idx >= r.info.doc_count && r.err == nil {
		r.at = .Done
	}
	return filled
}
