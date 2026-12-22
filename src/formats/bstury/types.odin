package bstury

import "base:runtime"
import "stury:lib/core/tape"

// Public types for the `.bstury` canonical binary format.
//
// `.bstury` is a self-contained, format-independent binary container for one or more
// `tape.Document` values (values, exact big integers / opt-in exact decimals, dates, styles,
// all 25 fact kinds (including attribute `FACT_MARKS_FORMAT` bits), XML namespaces, `Html_Ext.infer`
// (raw HTML source byte offsets are canonicalized on save), columnar tables, and optional workbook archives). Loaded
// documents use `SPEC_FORMATS[.Bstury]` (via `bstury.as()`), so every stury query engine, writer,
// differ, schema checker, and editor works directly without needing the origin parser.

Error_Kind :: enum u8 {
	None,
	Bad_Magic,
	Unsupported_Version,
	Bad_Header,
	Bad_Directory,
	Bad_Stream,
	Bad_Checksum,
	Decompress_Failed,
	Compress_Failed,
	Bad_Utf8,
	Bad_Data,
	Limit,
	Bad_Option,
	Unsupported,
	Out_Of_Memory,
}

Error :: struct {
	kind:   Error_Kind,
	budget: tape.Budget_Kind,
	at:     u64,
	detail: string,
}

Compression :: enum u8 {
	None,
	Zstd,
}

// Provenance framing of the original input (mirrors `engine.Framing` ordinals 0..5).
Framing :: enum u8 {
	Single,
	Lines,
	Seq,
	Elements,
	Members,
	Concatenated,
}

// Caps enforced before every allocation on load. Zero fields take `DEFAULT_LOAD_LIMITS`.
Load_Limits :: struct {
	max_file_bytes:         u64,
	max_decompressed_bytes: u64,
	max_docs:               u32,
	max_nodes:              u32,
	max_facts:              u32,
	max_depth:              u32,
	max_arena_bytes:        u64,
	max_cols:               u32,
	max_dict_entries:       u32,
}

DEFAULT_LOAD_LIMITS :: Load_Limits {
	max_file_bytes         = 1 << 30,
	max_decompressed_bytes = 2 << 30,
	max_docs               = 1 << 24,
	max_nodes              = 1 << 26, // 64M nodes (1 GiB on 64-bit, safe on 32-bit Wasm)
	max_facts              = 1 << 25,
	max_depth              = tape.DEFAULT_DEPTH,
	max_arena_bytes        = 1 << 30,
	max_cols               = 1 << 18,
	max_dict_entries       = 1 << 24,
}

Save_Options :: struct {
	compression:       Compression,
	compression_level: int, // 0 = zstd default (3), else 1..9
	// Preserve exact lexical decimal spellings (e.g. `1.00`, `1e5`) as `NUM_TEXT` rather than compact
	// binary `i32`/`i64`/`f64`. Wide decimals (> 64-bit) always preserve exact digits automatically.
	exact_numbers:     bool,
	// Preserve per-node `.Styles` (quotes, block/flow, hex/octal/binary) as `.Style` facts.
	preserve_styles:   bool,
	// Preserve original spreadsheet ZIP archive (`Doc_Ext.sheet.archive`) for surgical edits.
	// Stored uncompressed inside `.bstury` (never double-compressed with zstd).
	preserve_archive:  bool,
	// Optional provenance framing (default `.Single`).
	origin_framing:    Framing,
	// Optional provenance format override (`0` = derive from `doc.format`). Useful when re-saving a
	// loaded `.bstury` document while preserving its original source format id.
	origin_format_id:    tape.Format_Id,
	// When true on multi-document saves (`save_documents`), compress individual document streams
	// instead of wrapping the directory + all doc blocks in a monolithic `FILE_FLAG_BODY_ZSTD` frame,
	// keeping `load_document_at` O(1) for random-access stores.
	per_doc_compression: bool,
}

Load_Options :: struct {
	limits:    Load_Limits,
	// Skip CRC-32 check (for already-verified or in-process buffers; structural & UTF-8 safety always runs).
	skip_crc:  bool,
	// Zero-copy borrow mode: when all arena-backing streams are uncompressed, slice `document.src` directly
	// into the input `.bstury` buffer (omitting `.Owns_Src`), matching `engine.build`'s borrowing lifetime.
	// Callers must keep the input buffer alive until `destroy_loaded` (or `tape.clone_document`).
	// Falls back transparently to owned `doc.src` when streams are zstd-compressed.
	borrow:    bool,
	// Seed used for rebuilt tabular hash tables. Zero uses `tape.random_seed()` when OS entropy
	// is available, with a deterministic fallback otherwise.
	hash_seed: u64,
}

// Container header summary returned by `peek` without decoding document payloads.
File_Info :: struct {
	version:          u16,
	doc_count:        u32,
	origin_format_id: tape.Format_Id,
	origin_framing:   Framing,
	codec:            Compression,
}

// Per-document provenance metadata.
Doc_Meta :: struct {
	origin_format_id: tape.Format_Id,
	origin_framing:   Framing,
	compression:      Compression,
	is_tabular:       bool,
	has_archive:      bool,
}

// One loaded canonical document. `document` is a standard `tape.Document` (`format = &SPEC_FORMATS[.Bstury]`)
// ready for queries, writers, diff, edit, schema check, and typed unmarshal.
// Free with `destroy` / `destroy_loaded`.
Loaded_Document :: struct {
	document:  tape.Document,
	meta:      Doc_Meta,
	allocator: runtime.Allocator,
}

// Result of loading a multi-document `.bstury` stream. Free with `destroy` / `destroy_stream`.
Loaded_Stream :: struct {
	info:      File_Info,
	docs:      []Loaded_Document,
	allocator: runtime.Allocator,
}

destroy :: proc {
	destroy_loaded,
	destroy_stream,
}
