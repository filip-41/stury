package tape

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"

// Format descriptors (`Format`), runtime read tables (`Reads`), unified read options (`Options`), and parallel
// execution hooks (`Runner`). Each format specification (e.g. JSON, JSONC, JSON5) publishes one static `Format`.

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
}

Caps :: bit_set[Cap; u32]

// Stable identifier for one format specification, unique across all linked formats.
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

// Common options accepted by every format's read entry points (`validate`, `build`, `find`, `scan`, `records`).
Options :: struct {
	budget:     Budget,
	// Duplicate-key policy for objects. Builds honor `.First`/`.Last`/`.Refuse` and keep all members otherwise;
	// path reads honor `.First`/`.Last`/`.Group` (`.Default` uses `Format.dups`) and refuse `.All`/`.Refuse`.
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
	// Optional cross-thread cancellation flag checked via relaxed atomic load (non-zero cancels cleanly).
	cancel:     ^u32,
	// Optional structural hint carried across repeated reads of similarly shaped inputs.
	shape_hint: ^Shape_Hint,
}

// Structural properties a caller or prior read may record in a `Shape_Hint`.
Shape_Flag :: enum u8 {
	Flat,         // shallow / non-nested record structure
	Uniform_Keys, // objects share a repeating key order
	Ascii_Text,   // strings and keys are predominantly unescaped ASCII
	Homogeneous,  // array elements share a uniform shape
}

Shape_Flags :: bit_set[Shape_Flag; u16]

// Compact structural hint carried across repeated reads or queries of similarly shaped inputs to guide buffer
// pre-sizing and speculative key prediction. Zero value means no hint.
Shape_Hint :: struct {
	schema: u64, // structural key-set / shape fingerprint, 0 if unknown
	nodes:  u32, // expected node count, 0 if unknown
	flags:  Shape_Flags,
	depth:  u8, // expected maximum nesting depth (saturated at 255), 0 if unknown
	keys:   u8, // typical object member count (saturated at 255), 0 if unknown
}

#assert(size_of(Shape_Hint) == 16)

// Returns whether the optional cross-thread cancellation flag is set, false when `flag == nil`.
@(require_results)
is_canceled :: #force_inline proc "contextless" (flag: ^u32) -> bool {
	return flag != nil && intrinsics.atomic_load_explicit(flag, .Relaxed) != 0
}

// The options of a read that one format family alone has, an arm per family. The union is closed and frozen before the C
// API, so a family with no options has no arm, and an arm is added with its first option.
Format_Options :: union {
	Dsv_Options,
	Xml_Options,
	Yaml_Options,
}

// The family of `Format_Options` a format's reads take, `.None` for a format with no options of its own.
@(private)
Options_Family :: enum u8 {
	None,
	Dsv,
	Xml,
	Yaml,
}

// `Bad_Option{"format"}` when `opts.format` holds the options of a family other than `f`'s, and
// `Bad_Option{"tolerate"}` for a rule `f` refuses, else nil. Every read of a format passes it, so a format cannot take
// another family's options.
@(require_results)
options_refused :: #force_inline proc "contextless" (f: ^Format, opts: Options) -> Error {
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
		if f.options == .Xml && o.arrays <= max(Xml_Arrays) {
			return nil
		}
	case Yaml_Options:
		if f.options == .Yaml && o.dialect <= max(Yaml_Dialect) {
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

// The options of an XML text. They change what the reads give, so a document records none of them.
Xml_Options :: struct {
	// An element's text that is `true`, `false` or a JSON number, with no reference or markup in it, reads as that
	// value, where any other text is a string.
	infer:  bool,
	// How child elements are represented as arrays. Zero value `.Auto` preserves default XML semantics.
	arrays: Xml_Arrays,
}

// Which YAML 1.2 standard schema resolves untagged plain scalars and validates explicit schema tags:
// - `.Core` (default, YAML 1.2 §10.3): full Core Schema (`null`/`Null`/`NULL`/`~`/empty -> `.Null`;
//   `true`/`True`/`TRUE`/`false`/`False`/`FALSE` -> `.True`/`.False`; decimal, `+`-prefixed, leading-zero,
//   `.5`/`5.`, `0o` octal, `0x` hex, `.inf`/`.nan` -> `.Number`; everything else -> `.String`).
// - `.Json` (YAML 1.2 §10.2 practical JSON Schema): only lowercase `null`, lowercase `true`/`false`, and strict
//   RFC 8259 JSON numbers (`-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?` — no leading `+`, no leading zeros,
//   no `0x`/`0o`, no `.inf`/`.nan`, no `.5` or `5.`) resolve to non-string scalars; `~`, `Null`, `NULL`, `True`,
//   `False`, `0x10`, `0o10`, `+1`, `.5`, `.inf`, `.nan`, empty plain scalars, and any other plain scalar stay
//   `.String`. Explicit `!!null`, `!!bool`, `!!int`, and `!!float` tags validate strictly against JSON Schema
//   lexical rules.
// - `.Failsafe` (YAML 1.2 §10.1 Failsafe Schema): every untagged scalar (including `null`, `~`, `true`, `false`,
//   numbers, and empty plain scalars) resolves to `.String`; explicit `!!str` is accepted and non-failsafe tags
//   are kept as generic tags with `.String` values (zero implicit coercion).
Yaml_Dialect :: enum u8 {
	Core,
	Json,
	Failsafe,
}

// The options of a YAML text. They change how scalars resolve during reads, so a document records none of them.
Yaml_Options :: struct {
	dialect: Yaml_Dialect,
}

// Static descriptor for one format specification (e.g. JSON, JSONC, JSON5), stored in rodata.
// Provides everything needed to read an already-built `Document`; entry points for parsing live on `Reads` so
// document-only consumers do not link unused parsers.
Format :: struct {
	name:      string,
	id:        Format_Id,
	facts:     Facts,          // fact kinds this format can attach to nodes
	caps:      Caps,
	options:   Options_Family, // `Options.format` family accepted by this format
	dups:      Duplicates,     // default duplicate-key policy when caller passes `.Default` (never `.Default`)
	refuses:   Tolerances,     // tolerances unsupported by this format (rejected with `Bad_Option{"tolerate"}`)
	// Leading and trailing delimiter byte counts around a scalar token's payload (e.g. quotes).
	bounds:    proc "contextless" (src: []u8, t: Token) -> (head, tail: u8),
	// Decodes a scalar with `SPELLING_DECODE` into `buf` without allocating (`ext` is nil outside a document).
	// Returns false if `buf` is smaller than `room` or if decoding requires document-only state (e.g. XML DTD).
	decode:    proc "contextless" (src: []u8, t: Node, buf: []u8, ext: ^Format_Ext) -> (s: string, ok: bool),
	// Upper bound in bytes required to decode scalar `t` (may exceed `t.n`, e.g. CBOR int keys or U+FFFD replacement).
	room:      proc "contextless" (src: []u8, t: Node, ext: ^Format_Ext) -> int,
	// Optional standalone `Doc_Ext` loader for decoding a token outside a document (e.g. XML DTD entities).
	text_ext:  proc(src: []u8, allocator: runtime.Allocator) -> (ext: ^Doc_Ext, ok: bool),
	// Parses a `.Number` node into a `spell.Number`.
	number:    proc "contextless" (src: []u8, t: Node) -> spell.Number,
	// Allocation-free decoded-text equality between two keys (ignoring token kind).
	same_text: proc "contextless" (src: []u8, t: Token, other: []u8, o: Token) -> bool,
	// Allocation-free `text_hash` over a key's decoded text; must agree with `same_text` and raw `text_hash`.
	key_hash:  proc "contextless" (src: []u8, t: Token) -> u32,
	// Byte offset just past container `at`'s closing delimiter, or false when unavailable (e.g. `.Held` subtrees).
	close_end: proc "contextless" (doc: ^Document, at: Node_Index) -> (end: u64, ok: bool),
	// Returns the format-defined name of a spelling-encoded fact (`.Style`, `.Tag`), or nil/false if unsupported.
	fact_name: proc "contextless" (doc: ^Document, at: Node_Index, kind: Fact_Kind) -> (name: string, ok: bool),
	// Tests whether key `key` matches an expanded `{uri}local` name (nil for formats without namespaces).
	expanded:  proc "contextless" (doc: ^Document, key: Node_Index, name: string) -> Presence,
	// Extracts the name and value tokens of an attribute fact (nil for formats without attributes).
	attribute: proc "contextless" (doc: ^Document, f: Fact) -> (name, value: Token),
	// Resolves the namespace URI of element `at` (nil for formats without namespaces).
	namespace: proc "contextless" (doc: ^Document, at: Node_Index) -> (uri: string, p: Presence),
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
format_reads :: proc "contextless" ($Spec: typeid, $first: Format_Id, $validate: proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> Error, $build: proc(src: []u8, spec: Spec, opts: Options, allocator: runtime.Allocator) -> (Document, Error), $find: proc(src: []u8, path: []Step, spec: Spec, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Span_Answer, Error), $scan: proc(src: []u8, demand: ^Demand, spec: Spec, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Document, Error), $R: typeid, $records_open: proc(src: []u8, framing: Framing, spec: Spec, opts: Options, path: []Step) -> R, $records_validate: proc(r: ^R, out: []Record, allocator: runtime.Allocator) -> int, $records_find: proc(r: ^R, path: []Step, out: []Record, answers: []Span_Answer, read: Read_Options, allocator: runtime.Allocator) -> int, $records_scan: proc(r: ^R, demand: ^Demand, out: []Record, docs: []Document, read: Read_Options, allocator: runtime.Allocator) -> int) -> ^Reads {
	#assert(offset_of(R, records) == 0)
	spec_of :: #force_inline proc "contextless" (f: ^Format) -> Spec {
		return Spec(f.id - first)
	}
	@(static, rodata) reads := Reads {
		validate = proc(f: ^Format, src: []u8, opts: Options, allocator: runtime.Allocator) -> Error {
			return validate(src, spec_of(f), opts, allocator)
		},
		build = proc(f: ^Format, src: []u8, opts: Options, allocator: runtime.Allocator) -> (Document, Error) {
			return build(src, spec_of(f), opts, allocator)
		},
		find = proc(f: ^Format, src: []u8, path: []Step, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Span_Answer, Error) {
			return find(src, path, spec_of(f), read, opts, allocator)
		},
		scan = proc(f: ^Format, src: []u8, demand: ^Demand, read: Read_Options, opts: Options, allocator: runtime.Allocator) -> (Document, Error) {
			return scan(src, demand, spec_of(f), read, opts, allocator)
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
			context.allocator = allocator
			r^ = records_open(src, framing, spec_of(f), opts, path)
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
Runner :: struct {
	data:    rawptr,
	threads: int,
	start:   proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr),
	finish:  proc(data: rawptr),
}

// What `fan_each` shares: the next index to claim, the count of them and the argument given to each task.
@(private = "file")
Fan_Each :: struct {
	next, count: uint,
	arg:         rawptr,
}

// Runs `task(arg, k)` once for each `k` below `count`, on the calling thread and on the threads of `runner`, each thread
// claiming the next index while any is left. The calls share the work through `arg`. Specializing on `$task` gives each
// workload a distinct trampoline address so `host.Pool` tracks per-task adaptive widths independently.
fan_each :: proc(runner: ^Runner, count: int, $task: proc(arg: rawptr, k: int), arg: rawptr) {
	if count <= 1 || runner == nil || runner.threads <= 0 || runner.start == nil || runner.finish == nil {
		for k in 0 ..< count {
			task(arg, k)
		}
		return
	}
	each := Fan_Each{count = uint(count), arg = arg}
	run :: proc(arg: rawptr) {
		e := (^Fan_Each)(arg)
		for {
			k := intrinsics.atomic_add(&e.next, 1)
			if k >= e.count {
				return
			}
			task(e.arg, int(k))
		}
	}
	runner.start(runner.data, min(runner.threads, count - 1), run, &each)
	run(&each)
	runner.finish(runner.data)
}

// Runs `task(arg)` on the calling thread and on the threads of `runner`, and returns once every call has. The calls
// share the work through `arg`, as only the caller's call is certain to run.
fan :: proc(runner: ^Runner, task: proc(arg: rawptr), arg: rawptr) {
	if runner == nil || runner.threads <= 0 || runner.start == nil || runner.finish == nil {
		task(arg)
		return
	}
	runner.start(runner.data, runner.threads, task, arg)
	task(arg)
	runner.finish(runner.data)
}
