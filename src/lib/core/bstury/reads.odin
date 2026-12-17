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

Options :: tape.Options

ID :: tape.FORMAT_ID_BSTURY

@(private)
Detail :: enum u8 {
	None,
	Bad_Magic,
	Unsupported_Version,
	Bad_Header,
	Bad_Checksum,
	Bad_Directory,
	Bad_Stream,
	Bad_Utf8,
	Decompress_Failed,
	Bad_Data,
	Trailing,
}

@(rodata)
RULES := tape.Rules{"bstury", {
	{},
	{"bad_magic", "Input is not a .bstury container"},
	{"unsupported_version", "Unsupported .bstury wire version"},
	{"bad_header", "Malformed .bstury header"},
	{"bad_checksum", "CRC-32C checksum mismatch"},
	{"bad_directory", "Malformed .bstury document directory"},
	{"bad_stream", "Malformed or truncated .bstury stream"},
	{"bad_utf8", "Invalid UTF-8 inside .bstury text stream"},
	{"decompress_failed", "Zstd decompression failed inside .bstury stream"},
	{"bad_data", "Invalid .bstury document payload"},
	{"trailing", "Container holds multiple documents; use framed record streaming"},
}}

// Returns the static `tape.Format` handle for `spec`, or nil if out of range.
as :: proc "contextless" (spec := Spec.Bstury) -> ^tape.Format {
	return &FORMAT if spec == .Bstury else nil
}

// Returns the `tape.Reads` dispatch table for `spec`, or nil if out of range.
reads :: proc "contextless" (spec := Spec.Bstury) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec == .Bstury else nil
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
		k := tape.Budget_Kind.Memory
		switch err.detail {
		case "max_depth":
			k = .Depth
		case "node_count", "fact_count", "dict_entries", "max_cols", "doc_count":
			k = .Nodes
		}
		return tape.Exceeded{at = err.at, kind = k}
	case .Bad_Magic:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Bad_Magic)}
	case .Unsupported_Version:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Unsupported_Version)}
	case .Bad_Header:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Bad_Header)}
	case .Bad_Checksum:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Bad_Checksum)}
	case .Bad_Directory:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Bad_Directory)}
	case .Bad_Stream:
		return tape.Fault{at = err.at, kind = .Truncated, rules = &RULES, detail = u8(Detail.Bad_Stream)}
	case .Bad_Utf8:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Bad_Utf8)}
	case .Decompress_Failed:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Decompress_Failed)}
	case .Compress_Failed, .Bad_Data:
		return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Bad_Data)}
	}
	return tape.Fault{at = err.at, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Bad_Data)}
}

// Validates an entire single- or multi-document `.bstury` container in O(1) peak memory per document,
// verifying file header, non-overlapping directory, CRC-32C, zstd streams, UTF-8, and budgets.
@(require_results)
validate :: proc(src: []u8, spec := Spec.Bstury, opts := Options{}, allocator := context.allocator) -> tape.Error #no_bounds_check {
	if spec != .Bstury {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	if refused := tape.options_refused(&FORMAT, opts); refused != nil {
		return refused
	}
	lim := effective_limits(limits_from_budget(opts.budget))
	info, herr := parse_file_header(src, lim, false)
	if herr.kind != .None {
		return tape_error_of(herr)
	}
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	prev_end := pad8(u64(FILE_HEADER_SIZE) + u64(info.doc_count) * DOC_DIR_ENTRY_SIZE)
	rem_lim := lim
	lopts := Load_Options{limits = rem_lim, borrow = true, hash_seed = opts.seed}
	for i in 0 ..< int(info.doc_count) {
		entry_at := FILE_HEADER_SIZE + i * DOC_DIR_ENTRY_SIZE
		doc_off := get_u64(src, entry_at + 0)
		doc_len := get_u64(src, entry_at + 8)
		if doc_off < prev_end || doc_off % 8 != 0 || doc_off > u64(len(src)) || doc_len > u64(len(src)) - doc_off {
			return tape_error_of(ierr(.Bad_Directory, "doc block out of bounds or overlapping", u64(entry_at)))
		}
		ld, un, uf, ua, ud, lerr := decode_doc_block(src, doc_off, doc_len, &zdec, lopts, rem_lim, allocator)
		if lerr.kind != .None {
			return tape_error_of(lerr)
		}
		destroy_loaded(&ld)
		prev_end = pad8(doc_off + doc_len)
		rem_lim.max_nodes -= min(rem_lim.max_nodes, un)
		rem_lim.max_facts -= min(rem_lim.max_facts, uf)
		rem_lim.max_arena_bytes -= min(rem_lim.max_arena_bytes, ua)
		rem_lim.max_decompressed_bytes -= min(rem_lim.max_decompressed_bytes, ud)
	}
	return nil
}

// Builds a single `tape.Document` from a 1-document `.bstury` container (`borrow = true` when uncompressed).
// Refuses multi-document containers (`doc_count > 1`) with a `Trailing` fault so callers use `Records`.
@(require_results)
build :: proc(src: []u8, spec := Spec.Bstury, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if spec != .Bstury {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	if refused := tape.options_refused(&FORMAT, opts); refused != nil {
		return {}, refused
	}
	lim := effective_limits(limits_from_budget(opts.budget))
	info, herr := parse_file_header(src, lim, false)
	if herr.kind != .None {
		return {}, tape_error_of(herr)
	}
	if info.doc_count > 1 {
		second_off := get_u64(src, FILE_HEADER_SIZE + DOC_DIR_ENTRY_SIZE)
		return {}, tape.Fault{at = second_off, kind = .Bad_Char, rules = &RULES, detail = u8(Detail.Trailing)}
	}
	ld, lerr := load_document(src, {limits = limits_from_budget(opts.budget), borrow = true, hash_seed = opts.seed}, allocator)
	if lerr.kind != .None {
		return {}, tape_error_of(lerr)
	}
	if len(ld.raw_source) > 0 {
		delete(ld.raw_source, allocator)
	}
	return ld.document, nil
}

// Scans a `.bstury` container (currently delegates to `build`; container reads are already sub-millisecond).
@(require_results)
scan :: proc(src: []u8, demand: ^tape.Demand, spec := Spec.Bstury, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	_, _ = demand, read
	return build(src, spec, opts, allocator)
}

// Streaming O(1)-indexed multi-document record reader over `.bstury` containers.
Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	inited:        bool,
	info:          File_Info,
	doc_idx:       u32,
	prev_end:      u64,
	rem_lim:       Load_Limits,
	zdec:          zstd.Decoder,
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
	zstd.decoder_destroy(&r.zdec)
	r.inited = false
}

// Opens a framed record reader over a single- or multi-document `.bstury` container.
records_open :: proc(
	src: []u8,
	framing := tape.Framing.Concatenated,
	spec := Spec.Bstury,
	opts := Options{},
	path: []tape.Step = nil,
) -> (r: Records) {
	r.spec = spec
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
	if refused := tape.options_refused(&FORMAT, opts); refused != nil {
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
	entry_at := FILE_HEADER_SIZE + int(r.doc_idx) * DOC_DIR_ENTRY_SIZE
	doc_off = get_u64(r.src, entry_at + 0)
	doc_len = get_u64(r.src, entry_at + 8)
	if doc_off < r.prev_end || doc_off % 8 != 0 || doc_off > u64(len(r.src)) || doc_len > u64(len(r.src)) - doc_off {
		r.err, r.at = tape_error_of(ierr(.Bad_Directory, "doc block out of bounds or overlapping", u64(entry_at))), .Done
		return 0, 0, false
	}
	if r.max_bytes > 0 && doc_len > r.max_bytes {
		r.err, r.at = tape.Fault{at = doc_off, kind = .Too_Wide, rules = &tape.RECORDS_RULES, detail = 1}, .Done
		return 0, 0, false
	}
	return doc_off, doc_len, true
}

// Validates all remaining documents in the `.bstury` container.
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	_ = out
	if !records_ensure_init(r, allocator) {
		return 0
	}
	lopts := Load_Options{limits = r.rem_lim, borrow = true, hash_seed = r.opts.seed}
	for r.doc_idx < r.info.doc_count {
		doc_off, doc_len, ok := records_next_bounds(r)
		if !ok {
			return 0
		}
		ld, un, uf, ua, ud, lerr := decode_doc_block(r.src, doc_off, doc_len, &r.zdec, lopts, r.rem_lim, allocator)
		if lerr.kind != .None {
			r.err, r.at = tape_error_of(lerr), .Done
			return 0
		}
		destroy_loaded(&ld)
		r.prev_end = pad8(doc_off + doc_len)
		r.rem_lim.max_nodes -= min(r.rem_lim.max_nodes, un)
		r.rem_lim.max_facts -= min(r.rem_lim.max_facts, uf)
		r.rem_lim.max_arena_bytes -= min(r.rem_lim.max_arena_bytes, ua)
		r.rem_lim.max_decompressed_bytes -= min(r.rem_lim.max_decompressed_bytes, ud)
		r.doc_idx += 1
		r.index += 1
	}
	r.at = .Done
	return 0
}

// Yields byte ranges of the next batch of document blocks in the `.bstury` directory.
@(require_results)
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
	_, _ = demand, read
	if r.at == .Done {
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
	lopts := Load_Options{limits = r.rem_lim, borrow = true, hash_seed = r.opts.seed}
	filled := 0
	for filled < cap_n && r.doc_idx < r.info.doc_count {
		doc_off, doc_len, ok := records_next_bounds(r)
		if !ok {
			break
		}
		ld, un, uf, ua, ud, lerr := decode_doc_block(r.src, doc_off, doc_len, &r.zdec, lopts, r.rem_lim, allocator)
		if lerr.kind != .None {
			r.err, r.at = tape_error_of(lerr), .Done
			break
		}
		if len(ld.raw_source) > 0 {
			delete(ld.raw_source, allocator)
			ld.raw_source = nil
		}
		if _, aerr := append(&r.batch_docs, ld); aerr != nil {
			destroy_loaded(&ld)
			r.err, r.at = runtime.Allocator_Error.Out_Of_Memory, .Done
			break
		}
		d := ld.document
		d.flags += {.Borrowed}
		d.flags -= {.Owns_Src}
		out[filled] = {lo = doc_off, hi = doc_off + doc_len}
		docs[filled] = d
		r.prev_end = pad8(doc_off + doc_len)
		r.rem_lim.max_nodes -= min(r.rem_lim.max_nodes, un)
		r.rem_lim.max_facts -= min(r.rem_lim.max_facts, uf)
		r.rem_lim.max_arena_bytes -= min(r.rem_lim.max_arena_bytes, ua)
		r.rem_lim.max_decompressed_bytes -= min(r.rem_lim.max_decompressed_bytes, ud)
		r.doc_idx += 1
		r.index += 1
		filled += 1
	}
	if r.doc_idx >= r.info.doc_count && r.err == nil {
		r.at = .Done
	}
	return filled
}
