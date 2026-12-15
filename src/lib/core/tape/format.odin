package tape

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"

// Format descriptors (`Format`), runtime read tables (`Reads`), unified read options (`Options`), and parallel
// execution hooks (`Runner`). Each format specification (e.g. JSON, JSONC, JSON5) publishes one static `Format`.

// Target cache-line size in bytes used to pad cross-thread slots, cursors, and slabs against false sharing.
CACHE_LINE :: 128 when ODIN_ARCH == .arm64 else 64

// Format capabilities beyond the metadata facts listed in `Format.facts`.
Cap :: enum u8 {
	// Any value can be re-walked standalone starting from its opening byte, letting from-end path queries skip
	// elements and replay only the selected tail. Context-dependent formats (YAML blocks, HTML insertion modes,
	// TOML tables) omit this and buffer nodes instead.
	Rewalk,
	// Key names are known before reading their values (e.g. a tabular header), so `validate` and path reads can
	// enforce `.Refuse` on duplicate keys without building a full document.
	Names_Ahead,
	// Binary wire format (not line-oriented text): numbers decode to decimal strings via `decode`, and errors report
	// 0-based byte offsets instead of `line:col`.
	Binary,
	// Plain unflagged `.Number` tokens (`t.spelling & NUMBER_KIND == 0`) are already valid RFC 8259 JSON numbers.
	Json_Numbers,
	// A value's bytes, cut out of the input, walk alone as a whole input with the same tokens, so a reader may re-walk
	// a held value from its slice. Formats whose values lean on context outside their own bytes omit this.
	Walks_Alone,
	// ASCII element and attribute names fold case in CSS selector matching (HTML5).
	Fold_Css,
}

Caps :: bit_set[Cap; u32]

// Stable identifier for one format specification, unique across all linked formats. `0` is reserved for synthetic
// non-wire documents.
Format_Id :: distinct u16

// Central base `Format_Id` assignments for built-in format families. Each format claims `len(Spec)` consecutive IDs
// from its base so specs cannot silently collide across packages.
FORMAT_ID_JSON    :: Format_Id(1)  // 1..3: Json, Jsonc, Json5
FORMAT_ID_DSV     :: Format_Id(4)  // 4..6: Csv, Tsv, Plain
FORMAT_ID_CBOR    :: Format_Id(7)  // 7..10: Cbor, Preferred, Deterministic, Length_First
FORMAT_ID_TOML    :: Format_Id(11) // 11..12: Toml_1_0, Toml_1_1
FORMAT_ID_XML     :: Format_Id(13) // 13: Xml
FORMAT_ID_YAML    :: Format_Id(14) // 14..15: Yaml_1_2, Yaml_Merge
FORMAT_ID_HTML    :: Format_Id(16) // 16..17: Html, Fragment
FORMAT_ID_MSGPACK :: Format_Id(18) // 18..19: Msgpack, Compact
FORMAT_ID_ARROW   :: Format_Id(20) // 20..21: File, Stream
FORMAT_ID_PARQUET :: Format_Id(22) // 22: Parquet
FORMAT_ID_SHEET   :: Format_Id(23) // 23..24: Xlsx, Ods
FORMAT_ID_DOTENV  :: Format_Id(25) // 25: Dotenv
FORMAT_ID_INI     :: Format_Id(26) // 26: Ini
FORMAT_ID_HCL     :: Format_Id(27) // 27: Hcl

// Reports whether `f`'s plain unflagged `.Number` tokens use standard ASCII decimal spelling
// (safe for fast decimal classification without calling `f.number`).
@(require_results)
is_standard_decimal_format :: #force_inline proc "contextless" (f: ^Format) -> bool {
	if f == nil || .Binary in f.caps || .Json_Numbers not_in f.caps {
		return false
	}
	if f.number == number_strict {
		return true
	}
	id := f.id
	return (id >= FORMAT_ID_JSON && id <= FORMAT_ID_JSON + 2) ||
		(id >= FORMAT_ID_DSV && id <= FORMAT_ID_DSV + 2) ||
		(id >= FORMAT_ID_TOML && id <= FORMAT_ID_TOML + 1) ||
		(id >= FORMAT_ID_YAML && id <= FORMAT_ID_YAML + 1) ||
		id == FORMAT_ID_INI ||
		id == FORMAT_ID_HCL
}

// Common options accepted by every format's read entry points (`validate`, `build`, `find`, `scan`, `records`).
Options :: struct {
	budget:     Budget,
	// Duplicate-key policy for objects. Builds honor `.First`/`.Last`/`.Refuse` and keep all members otherwise;
	// path reads honor `.First`/`.Last`/`.Group` (`.Default` uses `Format.dups`), refuse `.All`, and refuse
	// `.Refuse` unless the format has `.Names_Ahead`.
	// Use `.First` to let a path read stop at the first matching key; `.Last` must scan to the closing brace.
	// `validate` refuses `.Refuse` unless the format has `.Names_Ahead`.
	dups:       Duplicates,
	// Grammar relaxations allowed during the read (see `Tolerance`).
	tolerate:   Tolerances,
	// Streaming piece-by-piece state, or nil when reading a complete buffer.
	pieces:     ^Pieces,
	// Optional worker pool for parallel full builds (nil = single-threaded). Produces identical documents and errors
	// to a single-threaded build, except `Budget.memory` counts per-worker blocks.
	runner:     ^Runner,
	// Format-specific options; passing options for a different format family returns `Bad_Option{"format"}`.
	format:     Format_Options,
	// Allocator for short-lived scratch freed before returning (e.g. TOML table trees). When unset, defaults to the
	// runtime heap (or the result allocator on freestanding builds) so arena callers retain only the output.
	scratch:    runtime.Allocator,
	// Optional keyed hash seed (`0` = deterministic default; non-zero mixes per-run entropy against HashDoS).
	seed:       u64,
}

// Options specific to one format family, shared by read (`Options.format`) and write (`write.Options.format`).
// Closed union; families with no options have no arm.
Format_Options :: union {
	Dsv_Options,
	Xml_Options,
	Yaml_Options,
	Sheet_Options,
}

// The family of `Format_Options` a format's reads take, `.None` for a format with no options of its own.
@(private = "file")
Options_Family :: enum u8 {
	None,
	Dsv,
	Xml,
	Html,
	Yaml,
	Sheet,
}

// Returns `Bad_Option` when `f == nil`, `opts.dups` is out of range, `opts.tolerate` requests a rule `f` refuses,
// or `opts.format` holds another family's options, write-only `Xml_Options.root`, HTML `Xml_Options.arrays != .Auto`,
// or an out-of-range option enum; else nil.
@(require_results)
options_refused :: #force_inline proc "contextless" (f: ^Format, opts: Options) -> Error {
	if f == nil {
		return Bad_Option{"spec"}
	}
	if opts.dups > max(Duplicates) {
		return Bad_Option{"dups"}
	}
	if opts.tolerate & f.refuses != {} {
		return Bad_Option{"tolerate"}
	}
	switch o in opts.format {
	case nil:
		return nil
	case Dsv_Options:
		if f.options == .Dsv {
			return nil
		}
	case Xml_Options:
		if len(o.root) == 0 && (f.options == .Xml && o.arrays <= max(Xml_Arrays) || f.options == .Html && o.arrays == .Auto) {
			return nil
		}
	case Yaml_Options:
		if f.options == .Yaml && o.dialect <= max(Yaml_Dialect) {
			return nil
		}
	case Sheet_Options:
		if f.options == .Sheet && o.selector <= max(Sheet_Selector) {
			return nil
		}
	}
	return Bad_Option{"format"}
}

// The options of a delimited text. A delimited document keeps those it was built with in its `Tabular_Ext`.
Dsv_Options :: struct {
	delimiter: u8, // the byte between cells, 0 for the spec's own
	comment:   u8, // a line whose first byte is this is no record, 0 for none
	no_header: bool, // the first record is data, and each record an array of cells
	// An unquoted cell that is `true`, `false` or a JSON number reads as that value, not as a string.
	infer:     bool,
	crlf:      bool, // a write ends each line with CR LF, where a read takes either line end
}

// How child elements of an XML document are represented as arrays.
Xml_Arrays :: enum u8 {
	Auto,   // default: single element as value, 2+ siblings as grouped array
	Always, // every child element (depth >= 1) as an array, even when single
	Schema, // child elements whose schema expects an array become arrays even when single
}

// Options for XML reads and writes. XML documents record none of them; HTML reads also accept `infer`
// (recording it in `Html_Ext.infer`) and refuse `arrays != .Auto` and `root`.
Xml_Options :: struct {
	// Write-only: synthesize `<root>...</root>` wrapper around any value (valid XML NCName, not `#text`).
	// Rejected on reads with `Bad_Option{"format"}`.
	root:       string,
	// Read-only: an element's text that is `true`, `false` or a JSON number, with no reference or markup in it,
	// reads as that value, where any other text is a string.
	infer:      bool,
	// Read-only: how child elements are represented as arrays. Zero value `.Auto` preserves default XML semantics.
	arrays:     Xml_Arrays,
	// Read-only: set when the caller already transcoded the input from its declared non-UTF-8 encoding into UTF-8.
	transcoded: bool,
	// Write-only: allow the lossy plain-JSON projection of mixed content (multiple `#text` runs around child
	// elements). The default refuses it because the run order cannot be recovered from the object model.
	allow_mixed: bool,
}

// Which YAML standard schema resolves untagged plain scalars and validates explicit schema tags:
// - `.Core` (default, YAML 1.2 §10.3): full Core Schema (`null`/`Null`/`NULL`/`~`/empty -> `.Null`;
//   `true`/`True`/`TRUE`/`false`/`False`/`FALSE` -> `.True`/`.False`; decimal, `+`-prefixed, leading-zero,
//   `.5`/`5.`, `0o` octal, `0x` hex, `.inf`/`.nan` -> `.Number`; everything else -> `.String`).
// - `.Json` (YAML 1.2 §10.2 practical JSON Schema): only lowercase `null`, lowercase `true`/`false`, and strict
//   RFC 8259 JSON numbers (`-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`; no leading `+`, no leading zeros,
//   no `0x`/`0o`, no `.inf`/`.nan`, no `.5` or `5.`) resolve to non-string scalars; `~`, `Null`, `NULL`, `True`,
//   `False`, `0x10`, `0o10`, `+1`, `.5`, `.inf`, `.nan`, empty plain scalars, and any other plain scalar stay
//   `.String`. Explicit `!!null`, `!!bool`, `!!int`, and `!!float` tags validate against JSON Schema
//   lexical rules.
// - `.Failsafe` (YAML 1.2 §10.1 Failsafe Schema): every untagged scalar (including `null`, `~`, `true`, `false`,
//   numbers, and empty plain scalars) resolves to `.String`; explicit `!!str` is accepted and non-failsafe tags
//   are kept as generic tags with `.String` values (no implicit coercion).
// - `.Yaml_1_1` (YAML 1.1 compatibility mode): adds `y`/`Y`/`yes`/`Yes`/`YES`/`on`/`On`/`ON` and
//   `n`/`N`/`no`/`No`/`NO`/`off`/`Off`/`OFF` plain booleans, legacy `0[0-7_]+` octal (leaving `08`/`09` strings),
//   `0b[0-1_]+` binary, numeric underscores (`1_000_000`, `0x1_F`, `1_234.56`), calendar/ISO timestamps as `.Dates`
//   values, and automatic `<<` mapping merge keys (sexagesimal numbers are intentionally skipped).
Yaml_Dialect :: enum u8 {
	Core,
	Json,
	Failsafe,
	Yaml_1_1,
}

// Options for YAML reads and writes (`dialect` governs plain scalar resolution on reads and quoting on writes;
// `no_merge` suppresses automatic `.Yaml_1_1` -> `.Yaml_Merge` expansion so `<<` stays literal on YAML->YAML `fmt`).
Yaml_Options :: struct {
	dialect:  Yaml_Dialect,
	no_merge: bool,
}

// Read/write behavior flags for spreadsheet workbooks (XLSX / ODS).
Sheet_Flag :: enum u8 {
	// Omit `hidden`/`veryHidden` sheets. In all-sheets mode they are simply left out; an
	// explicit selection of a hidden sheet is refused (`sheet_not_found`), while the empty
	// (default) selector picks the first *visible* sheet.
	Skip_Hidden_Sheets,
	Skip_Hidden_Rows,   // read: omit rows marked hidden
	Skip_Hidden_Cols,   // read: omit columns marked hidden
	Fill_Merged,        // read: propagate top-left value of merged ranges into covered cells
	Freeze_Header,      // write XLSX: freeze row 1 (`<sheetViews><sheetView><pane ySplit="1" .../>`)
	Auto_Filter,        // write XLSX: emit `<autoFilter ref="..."/>` covering the written table
	Auto_Width,         // write XLSX: emit `<cols>` widths sized to each column's max display width
	Shared_Strings,     // write XLSX: deduplicate string cells via `xl/sharedStrings.xml`
}

Sheet_Flags :: bit_set[Sheet_Flag; u8]

// How `Sheet_Options.sheet` addresses cells on spreadsheet reads.
Sheet_Selector :: enum u8 {
	Sheet,        // worksheet name or 0-based index (default)
	Table,        // Excel Table name / displayName (`xl/tables/table*.xml`)
	Range,        // A1 cell range (`A1:D10` or `Sheet2!B2:E20`)
	Defined_Name, // workbook or sheet defined name (`<definedName>`)
}

// The options of a spreadsheet workbook (XLSX / ODS).
Sheet_Options :: struct {
	sheet:      string,         // target selector string (sheet name/index, table name, A1 range, or defined name); write-only: name of a single-sheet output
	header_row: u16,            // 1-based worksheet row that holds the header (0 = first row); with `no_header`, rows before it are dropped. Read-only (ignored on writes); capped at 65535 by the `u16` type — the CLI refuses larger values
	no_header:  bool,           // read/write rows as arrays rather than header-keyed objects
	all_sheets: bool,           // read all sheets as an object `{sheet_name: [rows...]}` (read-only; refused on writes)
	flags:      Sheet_Flags,    // read-only hidden-content filters (see `Sheet_Flag`); ignored on writes
	selector:   Sheet_Selector, // how `sheet` is interpreted on reads (0 = `.Sheet`)
}

when size_of(rawptr) == 8 {
	#assert(size_of(Sheet_Options) == 24 && offset_of(Sheet_Options, header_row) == 16 && offset_of(Sheet_Options, flags) == 20 && offset_of(Sheet_Options, selector) == 21)
}

// Static descriptor for one format specification (e.g. JSON, JSONC, JSON5), stored in rodata.
// Provides everything needed to read an already-built `Document`; entry points for parsing live on `Reads` so
// document-only consumers do not link unused parsers.
// Hot metadata and callbacks sit in the first 64 bytes; cold fields (`name`, `text_ext`, `close_end`) sit past byte 64.
// Optional callbacks (`bounds`, `decode`, `room`, `text_ext`, `close_end`) are nil-guarded by callers;
// `number`, `same_text`, and `key_hash` must be non-nil whenever a document holds numbers or decoded/mixed-kind keys.
Format :: struct {
	caps:      Caps,
	facts:     Facts,          // fact kinds this format's read produces and its write spells
	id:        Format_Id,
	refuses:   Tolerances,     // tolerances unsupported by this format (rejected with `Bad_Option{"tolerate"}`)
	options:   Options_Family, // `Options.format` family accepted by this format
	dups:      Duplicates,     // default duplicate-key policy when caller passes `.Default` (never `.Default`)
	// Optional: decodes a scalar with `SPELLING_DECODE` into `buf` without allocating (`ext` is nil outside a document).
	// Returns false if `buf` is smaller than `room` or if decoding requires document-only state (e.g. XML DTD).
	decode:    proc "contextless" (src: []u8, t: Node, buf: []u8, ext: ^Format_Ext) -> (s: string, ok: bool),
	// Parses a `.Number` node into a `spell.Number`.
	number:    proc "contextless" (src: []u8, t: Node) -> spell.Number,
	// Allocation-free decoded-text equality between two keys (ignoring token kind).
	same_text: proc "contextless" (src: []u8, t: Token, other: []u8, o: Token) -> bool,
	// Allocation-free `text_hash` over a key's decoded text under `seed`; must agree with `same_text` and `text_hash`.
	key_hash:  proc "contextless" (src: []u8, t: Token, seed: u64 = 0) -> u32,
	// Optional: upper bound in bytes required to decode scalar `t` (may exceed `t.n`, e.g. CBOR int keys or U+FFFD).
	room:      proc "contextless" (src: []u8, t: Node, ext: ^Format_Ext) -> int,
	// Optional: leading and trailing delimiter byte counts around a scalar token's payload (e.g. quotes).
	bounds:    proc "contextless" (src: []u8, t: Token) -> (head, tail: u8),
	name:      string,
	// Optional standalone `Doc_Ext` loader for decoding a token outside a document (e.g. XML DTD entities).
	text_ext:  proc(src: []u8, allocator: runtime.Allocator) -> (ext: ^Doc_Ext, ok: bool),
	// Optional: byte offset just past container `at`'s closing delimiter, or false when unavailable (e.g. `.Held`).
	close_end: proc "contextless" (doc: ^Document, at: Node_Index) -> (end: u64, ok: bool),
}

// Runtime dispatch table for parsing a format selected dynamically. Kept separate from `Format` so programs that only
// inspect documents do not pull in parser code.
Reads :: struct {
	validate: proc(f: ^Format, src: []u8, opts: Options, allocator: runtime.Allocator) -> Error,
	build:    proc(f: ^Format, src: []u8, opts: Options, allocator: runtime.Allocator) -> (Document, Error),
	find:     proc(f: ^Format, src: []u8, path: []Step, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Span_Answer, Error),
	scan:     proc(f: ^Format, src: []u8, demand: ^Demand, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Document, Error),
	// Opens a framed record stream over `src` (allocated in `allocator` and freed by `destroy_records`).
	records:  proc(f: ^Format, src: []u8, framing: Framing, opts: Options, path: []Step, allocator: runtime.Allocator) -> (^Records, runtime.Allocator_Error),
}

// Builds a shared static `Reads` dispatch table for a format family whose specs map sequentially from `first`.
// `R` must embed `Records` as its first field (`offset_of(R, records) == 0`).
@(require_results)
format_reads :: proc "contextless" (
	$Spec: typeid,
	$first: Format_Id,
	$validate: proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> Error,
	$build: proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> (Document, Error),
	$find: proc(src: []u8, path: []Step, spec: Spec, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Span_Answer, Error),
	$scan: proc(src: []u8, demand: ^Demand, spec: Spec, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Document, Error),
	$R: typeid,
	$records_open: proc(src: []u8, framing: Framing, spec: Spec, opts: Options, path: []Step) -> R,
	$records_validate: proc(r: ^R, out: []Record, allocator: runtime.Allocator) -> int,
	$records_find: proc(r: ^R, path: []Step, out: []Record, answers: []Span_Answer, read: Read_Options, allocator: runtime.Allocator) -> int,
	$records_scan: proc(r: ^R, demand: ^Demand, out: []Record, docs: []Document, read: Read_Options, allocator: runtime.Allocator) -> int,
) -> ^Reads {
	#assert(offset_of(R, records) == 0)
	spec_of :: #force_inline proc "contextless" (f: ^Format) -> (Spec, bool) {
		if f == nil || f.id < first {
			return {}, false
		}
		delta := u16(f.id - first)
		if delta > u16(max(Spec)) {
			return {}, false
		}
		return Spec(delta), true
	}
	@(static, rodata) reads := Reads {
		validate = proc(f: ^Format, src: []u8, opts: Options, allocator: runtime.Allocator) -> Error {
			spec, ok := spec_of(f)
			if !ok {
				return Bad_Option{"spec"}
			}
			return validate(src, spec, opts, allocator)
		},
		build = proc(f: ^Format, src: []u8, opts: Options, allocator: runtime.Allocator) -> (Document, Error) {
			spec, ok := spec_of(f)
			if !ok {
				return {}, Bad_Option{"spec"}
			}
			return build(src, spec, opts, allocator)
		},
		find = proc(f: ^Format, src: []u8, path: []Step, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Span_Answer, Error) {
			spec, ok := spec_of(f)
			if !ok {
				return {}, Bad_Option{"spec"}
			}
			return find(src, path, spec, read, opts, allocator)
		},
		scan = proc(f: ^Format, src: []u8, demand: ^Demand, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Document, Error) {
			spec, ok := spec_of(f)
			if !ok {
				return {}, Bad_Option{"spec"}
			}
			return scan(src, demand, spec, read, opts, allocator)
		},
		records = proc(f: ^Format, src: []u8, framing: Framing, opts: Options, path: []Step, allocator: runtime.Allocator) -> (records: ^Records, err: runtime.Allocator_Error) {
			@(static, rodata) rreads := Records_Reads {
				validate = proc(r: ^Records, out: []Record, allocator: runtime.Allocator) -> int {
					return records_validate((^R)(r), out, allocator)
				},
				find = proc(r: ^Records, path: []Step, out: []Record, answers: []Span_Answer, read: Read_Options, allocator: runtime.Allocator) -> int {
					return records_find((^R)(r), path, out, answers, read, allocator)
				},
				scan = proc(r: ^Records, demand: ^Demand, out: []Record, docs: []Document, read: Read_Options, allocator: runtime.Allocator) -> int {
					return records_scan((^R)(r), demand, out, docs, read, allocator)
				},
			}
			r := new(R, allocator) or_return
			if r == nil {
				return nil, .Out_Of_Memory
			}
			if spec, ok := spec_of(f); ok {
				context.allocator = allocator
				r^ = records_open(src, framing, spec, opts, path)
			} else {
				r.err, r.at = Bad_Option{"spec"}, .Done
			}
			r.reads, r.allocator = &rreads, allocator
			return r, nil
		},
	}
	return &reads
}

// Threads a caller lends to a read, which starts none of its own. A nil `^Runner` means the caller's thread alone.
// `host.Pool` supplies one.
//
//	- `start` runs `task(arg)` as a separate call on each of up to `n` of the `threads`. A call may start late or
//	  not at all. `start` happens-before every started call's `task(arg)`.
//	- `finish` returns once no further call will start and every started call has returned; every started `task(arg)`
//	  happens-before `finish` returns.
//	- `start` and `finish` alternate, and both run on the calling thread. A runner runs one call at a time; callers
//	  must not share one concurrently across threads.
//	- Implementations (e.g. `host.Pool`) may update `threads` atomically; readers load it with `.Relaxed`.
Runner :: struct {
	data:    rawptr,
	threads: int,
	start:   proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr),
	finish:  proc(data: rawptr),
}

when size_of(rawptr) == 8 {
	#assert(size_of(Format_Options) == 32)
	#assert(size_of(Options) == 112)
	#assert(size_of(Format) == 96 && offset_of(Format, name) == 64)
	#assert(size_of(Reads) == 40)
	#assert(size_of(Runner) == 32)
}

// What `fan_each` shares: the atomic claim cursor on its own cache line, followed by read-only count and arg.
@(private = "file")
Fan_Each :: struct #align(CACHE_LINE) {
	next:      uint,
	_pad_next: [CACHE_LINE - size_of(uint)]u8,
	count:     uint,
	arg:       rawptr,
}

// Runs `task(arg, k)` once for each `k` below `count`, on the calling thread and on the threads of `runner`, each thread
// claiming the next index while any is left. The calls share the work through `arg`. Specializing on `$task` gives each
// workload a distinct trampoline address so `host.Pool` tracks per-task adaptive widths independently.
fan_each :: proc(runner: ^Runner, count: int, $task: proc(arg: rawptr, k: int), arg: rawptr) {
	threads := intrinsics.atomic_load_explicit(&runner.threads, .Relaxed) if runner != nil else 0
	if count <= 1 || threads <= 0 || runner.start == nil || runner.finish == nil {
		for k in 0 ..< count {
			task(arg, k)
		}
		return
	}
	each := Fan_Each{count = uint(count), arg = arg}
	run :: proc(arg: rawptr) {
		e := (^Fan_Each)(arg)
		for {
			k := intrinsics.atomic_add_explicit(&e.next, 1, .Relaxed)
			if k >= e.count {
				return
			}
			task(e.arg, int(k))
		}
	}
	runner.start(runner.data, min(threads, count - 1), run, &each)
	run(&each)
	runner.finish(runner.data)
}

// Runs `task(arg)` on the calling thread and on the threads of `runner`, and returns once every call has. The calls
// share the work through `arg`, as only the caller's call is certain to run.
fan :: proc(runner: ^Runner, task: proc(arg: rawptr), arg: rawptr) {
	threads := intrinsics.atomic_load_explicit(&runner.threads, .Relaxed) if runner != nil else 0
	if threads <= 0 || runner.start == nil || runner.finish == nil {
		task(arg)
		return
	}
	runner.start(runner.data, threads, task, arg)
	task(arg)
	runner.finish(runner.data)
}
