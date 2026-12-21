package tape

import "base:runtime"
import "stury:lib/base/kernel"

// Framed record streams (`Records`), streaming window state (`Pieces`), and parallel record chunking/framing helpers.

// How records are framed inside an input stream.
Framing :: enum u8 {
	// One value per line (NDJSON). Blank/whitespace lines are skipped. Multiple values on one line or a value
	// spanning multiple lines fails that record and resumes at the next line.
	Lines,
	// RFC 7464 JSON text sequences led by ASCII RS (0x1E). Empty/whitespace RS spans are skipped; bytes before the
	// first RS or unseparated top-level numbers fail. A fault in one record resumes at the next RS.
	Seq,
	// Elements of the root array (or the array selected by `Records.path`). Stops on the first fault, or with
	// `Bad_Option{"framing"}` if the target container is not an array.
	Elements,
	// Members of the root object (or the object selected by `Records.path`), yielding every member (including duplicate
	// keys) with its key in `Record.key`. Stops on the first fault, or with `Bad_Option{"framing"}` if not an object.
	Members,
	// Back-to-back top-level values with no delimiter (e.g. RFC 8742 CBOR sequences or concatenated JSON). Stops on
	// fault unless `records_skip` / `skip_bad` recovers to the next boundary.
	Concatenated,
}

// Span and status of one record in a stream (offsets are always relative to the whole input).
// Under `.Members`, `key` holds the member's `.Key` token; otherwise `key` is zero.
Record :: struct {
	lo, hi: u64,
	err:    Error,
	key:    Token,
}

#assert(size_of(Record) == 72)

// Faulting record returned by `records_skip` or appended to `Records.quarantine`.
// `text` slices the current window (`r.src[lo:hi]`), while `lo`/`hi` are whole-stream byte offsets.
Bad_Record :: struct {
	lo, hi: u64,
	err:    Error,
	text:   []u8,
}

#assert(size_of(rawptr) != 8 || size_of(Bad_Record) == 72)

// The records layer's `Rules` (detail 1 = `too_long`).
@(rodata)
RECORDS_RULES := Rules{"records", {
	{},
	{"too_long", "Record is longer than the limit"},
}}

// Where the records of a text are, in their framing.
Records_At :: enum u8 {
	Start, // before the first record, or before the container holding them
	Open, // in the container holding them, before the first
	After, // in the container holding them, after a record
	Done,
}

// Common state for framed record streams. Format-specific record structs embed `Records` as their first field.
// Each batch call fills caller slices up to their length (`records_validate` records only faulting entries while
// counting every record in `index`). A short batch signals stream or window end, with `err` naming any terminal fault
// (`nil` at clean EOF).
//
// For piece-by-piece streaming (`Options.pieces != nil`), callers open with the first window and feed subsequent
// windows via `records_window`. Each batch reads whole records inside the window and updates `Pieces.{more,at,keep}`
// so cut records resume from their first byte in the next window. Offsets stay whole-stream, scan documents hold their
// bytes (`.Held`), and find answers span the active window.
Records :: struct {
	// Cache line 0 (0..63 on 64-bit): per-record hot fields.
	src:        []u8,
	pos:        u64, // byte offset where the next record begins
	index:      u64, // count of records read
	// Maximum bytes a single record (or unread streaming window past the last whole record) may span; 0 for no limit.
	// Exceeding it ends the records with `record_too_long` (`Fault_Kind.Too_Wide`, code `records.too_long`).
	max_bytes:  u64,
	// Optional bad-record sink: when non-nil, `records_find` and `records_scan` route faulting records here instead of
	// emitting them into `out`/`answers`/`docs` (so every returned entry is valid), and `records_validate` mirrors its
	// faulting records here too.
	quarantine: ^[dynamic]Bad_Record,
	// Set by `Reads.records` for heap-allocated records, which `destroy_records` frees from `allocator`.
	reads:      ^Records_Reads,
	framing:    Framing,
	at:         Records_At,
	// When true, batch reads automatically skip past faulting records where the framing supports `records_skip` (such
	// as JSON `.Concatenated`), reporting them in `out` (and in `quarantine` when set) and continuing.
	skip_bad:   bool,
	// Cache line 1 (64..127 on 64-bit): member key and active scan bump block (`block.bump` at 80..111).
	key:        Token,        // key of the current member under `.Members`
	block:      Record_Block, // backing memory for the last `records_scan` batch
	// Cold setup, error, and teardown fields.
	opts:       Options,
	// Under `.Elements`/`.Members`, borrowed `Name`/`Index` steps from root to the target container (empty for root).
	// Obeys `Options.dups`: `.First` takes the first match, `.Group` yields each match in document order, and `.Last`
	// yields each until a duplicate key appears after records were emitted (ending with `.Duplicate_Key`).
	path:       []Step,
	err:        Error,
	// Set by a format whose framing supports skipping past a faulting record (`records_skip`).
	skip:       proc(r: ^Records) -> (Bad_Record, bool),
	// Set by a format whose records hold memory past a batch, which frees it.
	release:    proc(r: ^Records),
	// Allocator set by `Reads.records` (freed by `destroy_records` when `reads != nil`) or by formats for internal state.
	allocator:  runtime.Allocator,
}

#assert(size_of(rawptr) != 8 || size_of(Records) == 392)
#assert(size_of(rawptr) != 8 || offset_of(Records, key) == 64)

// The batch reads of the records of one spec of a format, as its own records reads read them.
@(private)
Records_Reads :: struct {
	validate: proc(r: ^Records, out: []Record, allocator: runtime.Allocator) -> int,
	next:     proc(r: ^Records, out: []Record, allocator: runtime.Allocator) -> int,
	scan:     proc(r: ^Records, demand: ^Demand, out: []Record, docs: []Document, read: Read_Options, allocator: runtime.Allocator) -> int,
}

// Reads the next records of `r`, which `Reads.records` made, judging each as `Reads.validate` judges its bytes alone,
// and keeps in `out` those that do not read. Returns how many it filled.
@(require_results)
records_validate :: proc(r: ^Records, out: []Record, allocator := context.allocator) -> int {
	return 0 if r == nil || r.reads == nil else r.reads.validate(r, out, allocator)
}

// Reads up to `len(out)` records from `r` into `out` without building documents, judging each record with no hooks.
// When `r.quarantine != nil`, faulting records are routed there instead of `out`. Returns 0 when `r == nil || r.reads == nil`.
@(require_results)
records_next :: proc(r: ^Records, out: []Record, allocator := context.allocator) -> int {
	return 0 if r == nil || r.reads == nil else r.reads.next(r, out, allocator)
}

// Reads up to `min(len(out), len(docs))` records from `r` into `out` and builds each record's `demand` document into
// `docs` (or an empty document on fault). When `r.quarantine != nil`, faulting records are routed there instead of
// `out`/`docs`. Returned documents live in `r.block` until the next batch or `destroy_records`. Returns 0 when
// `r == nil || r.reads == nil`.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^Demand, out: []Record, docs: []Document, read := Read_Options{}, allocator := context.allocator) -> int {
	return 0 if r == nil || r.reads == nil else r.reads.scan(r, demand, out, docs, read, allocator)
}

// Skips past the faulting record that ended `r` so the next batch call resumes at the following record, returning the
// skipped record and true. Returns false (leaving `r.err` untouched) when `r` did not end on a skippable fault or its
// format/framing has no recovery boundary (such as `.Elements`/`.Members`, CBOR, TOML, XML, or `Too_Wide`).
@(require_results)
records_skip :: proc(r: ^Records) -> (bad: Bad_Record, ok: bool) {
	if r == nil || r.skip == nil {
		return
	}
	return r.skip(r)
}

// Supplies the next streaming window `src` (starting at `r.opts.pieces.from`) to `r`. Returns `Bad_Option{"pieces"}`
// when `r == nil || r.opts.pieces == nil`, `Exceeded{.Memory}` on offset overflow, or `Piece_Gap` when the window does
// not cover `[keep, at]`.
@(require_results)
records_window :: proc "contextless" (r: ^Records, src: []u8) -> Error {
	if r == nil || r.opts.pieces == nil {
		return Bad_Option{"pieces"}
	}
	p := r.opts.pieces
	_ = piece_window(p, src) or_return
	r.src = piece_src(src, p.from)
	return nil
}

// Whether more bytes follow the current window of a piece-streamed record reader.
window_more :: #force_inline proc "contextless" (r: ^Records) -> bool {
	return r.opts.pieces != nil && !r.opts.pieces.last
}

// Updates `r.opts.pieces` at the end of a streaming records batch to retain any cut record from `r.pos` (or from 0
// while still at `.Start`).
records_window_end :: #force_inline proc "contextless" (r: ^Records) {
	if r == nil {
		return
	}
	if p := r.opts.pieces; p != nil {
		p.more, p.at, p.keep = r.at != .Done, u64(len(r.src)), r.pos if r.at != .Start else 0
	}
}

// Validates `Records.path` under `format`, `framing`, and `opts`. Paths are accepted only for `.Elements`/`.Members`,
// with non-negative `Index` or `Name` steps, and a duplicate policy accepted by `path_dups`.
@(require_results)
records_path_refused :: proc "contextless" (format: ^Format, framing: Framing, path: []Step, opts: Options) -> Error {
	if len(path) == 0 {
		return nil
	}
	if framing != .Elements && framing != .Members {
		return Bad_Option{"path"}
	}
	for step in path {
		#partial switch s in step {
		case Name:
		case Index:
			if s < 0 {
				return Bad_Option{"path"}
			}
		case:
			return Bad_Option{"path"}
		}
	}
	if !path_dups(format, opts) {
		return Bad_Option{"dups"}
	}
	return nil
}

// Frees `r.block`, invokes `r.release` once if set, and frees `r` from `r.allocator` when created by `Reads.records`.
// Safe on nil and idempotent for stack-allocated records.
destroy_records :: proc(r: ^Records) {
	if r == nil {
		return
	}
	record_block_free(&r.block)
	if rel := r.release; rel != nil {
		r.release = nil
		rel(r)
	}
	if r.reads != nil {
		free(r, r.allocator)
	}
}

// Streaming state shared across piece-by-piece reads via `Options.pieces`.
// Callers set `from` and `last` before each window read, feed the next window covering `[keep, at]`, and free with
// `destroy` once finished. Holds no pointers into caller buffers.
Pieces :: struct {
	from:      u64,  // whole-stream byte offset of the current window's first byte (must be <= `keep`)
	at:        u64,  // one past the last byte consumed (where new bytes start in the next window)
	keep:      u64,  // earliest byte offset the next window must retain; bytes before `keep` may be discarded
	last:      bool, // true when this window reaches end-of-stream
	// When true on `build`/`scan`, a cut at window end returns a `.Cut` document closing open containers; otherwise empty.
	so_far:    bool,
	more:      bool, // set by the reader when another window is needed to finish the root value
	// Path from root to the open value at a window cut (owned by the reader, valid until the next read).
	open:      []Step,
	allocator: runtime.Allocator, // backing allocator for cross-window state (defaults to `context.allocator`)
	state:     rawptr,            // format-private streaming state, freed by `release` during `destroy`
	release:   proc(p: ^Pieces),
}

#assert(size_of(rawptr) != 8 || size_of(Pieces) == 80)

// Frees all state owned by `p` and resets it to zero.
@(private)
destroy_pieces :: proc(p: ^Pieces) {
	if p == nil {
		return
	}
	if p.state != nil && p.release != nil {
		p.release(p)
	}
	p^ = {}
}

// Error returned when a streaming window does not cover the required `[keep, at]` byte range.
Piece_Gap :: struct {
	keep, at: u64, // required byte range
	from, to: u64, // actual window range provided
}

// Validates that window `src` at `p.from` covers `[p.keep, p.at]` and returns its end offset `to`.
@(require_results)
piece_window :: #force_inline proc "contextless" (p: ^Pieces, src: []u8) -> (to: u64, err: Error) {
	if p == nil {
		return 0, Bad_Option{"pieces"}
	}
	if p.from > u64(max(int)) || u64(len(src)) > u64(max(int)) - p.from {
		return 0, Exceeded{at = p.from, kind = .Memory}
	}
	to = p.from + u64(len(src))
	if p.from > p.keep || to < p.at {
		return to, Piece_Gap{p.keep, p.at, p.from, to}
	}
	return to, nil
}

// Rebases window `src` (starting at whole-stream offset `from`) into a virtual slice indexed by whole-stream offsets.
// Precondition: `from + u64(len(src)) <= u64(max(int))` (enforced by `piece_window`). Only bytes at `>= from` may be
// dereferenced; computing the virtual base via uintptr arithmetic avoids UB on wrap.
@(require_results)
piece_src :: #force_inline proc "contextless" (src: []u8, from: u64) -> []u8 {
	return ([^]u8)(uintptr(raw_data(src)) - uintptr(from))[:from + u64(len(src))]
}

// Minimum input length in bytes to engage parallel multi-chunk parsing/building.
PARALLEL_FROM :: max(#config(BUILD_PARALLEL_FROM, 1 << 19), 0)

// Minimum remaining bytes to engage parallel records execution; honors lower `BUILD_PARALLEL_FROM` test overrides.
PARALLEL_RECORDS_FROM :: min(PARALLEL_FROM, 1 << 17)

// Chunks cut per worker thread to keep threads balanced across uneven chunk work.
@(private = "file")
CHUNKS_PER_THREAD :: 4
// Chunks per worker on small pools (<= 8 workers) to reduce tail skew across uneven chunks.
@(private = "file")
SMALL_POOL_CHUNKS :: 6
// Chunks per worker for unbounded record validation to keep threads balanced across uneven chunk work.
VALIDATE_CHUNKS_PER_THREAD :: 12

// Maximum byte chunks per parallel record batch call (stack-allocated).
MAX_RECORD_CHUNKS :: 128

// Overflow-clamped worker count (`threads + 1`) safe to multiply by `mult`.
@(private = "file", require_results)
scaled_workers :: #force_inline proc "contextless" (threads, mult: int) -> int {
	return min(threads, max(int) / mult - 1) + 1
}

@(require_results)
chunk_want :: proc "contextless" (runner: ^Runner, n: u64, per_thread, min_from: int) -> int {
	threads, ok := runner_ready(runner)
	if !ok || n == 0 {
		return 0
	}
	max_chunks := scaled_workers(threads, per_thread) * per_thread
	return min(max_chunks, int(n / u64(max(min_from / 16, 1))))
}

// Returns how many chunks to split an `n`-byte input into across `runner`'s threads (< 2 stays single-threaded).
@(require_results)
chunk_count :: proc "contextless" (runner: ^Runner, n: int) -> int {
	if n <= 0 {
		return 0
	}
	return chunk_want(runner, u64(n), CHUNKS_PER_THREAD, PARALLEL_FROM)
}

// One byte range of a parallel records batch and its per-chunk execution results.
Record_Chunk :: struct #align(CACHE_LINE) {
	lo, hi:  u64,
	count:   u64, // records in chunk (or processed by validate)
	offset:  int, // starting output slot for find/scan
	limit:   int, // max records this chunk may write for find/scan
	done:    int, // actual records written for find/scan
	end_pos: u64, // `Records.pos` after the records this chunk processed
	fatal:   Error,
	astray:  bool, // chunk boundary assumption failed (e.g. unclosed CSV quote); caller finishes serially from `lo`
}

#assert(size_of(rawptr) != 8 || size_of(Record_Chunk) == 128)

// Returns how many chunks to split an `n`-byte record batch window (for up to `limit` records, <= 0 for unbounded)
// across `runner`'s threads (< 2 stays single-threaded).
@(require_results)
record_chunk_count :: proc "contextless" (runner: ^Runner, n, limit: int) -> int {
	threads, ok := runner_ready(runner)
	if !ok || n <= 0 {
		return 0
	}
	workers := scaled_workers(threads, SMALL_POOL_CHUNKS)
	max_chunks := workers * (SMALL_POOL_CHUNKS if workers <= 8 else CHUNKS_PER_THREAD)
	min_bytes := max(PARALLEL_RECORDS_FROM / 16, 1)
	want := min(max_chunks, n / min_bytes)
	if limit > 0 {
		want = min(want, max(limit / 32, 2))
	}
	return want
}

// Splits `src[pos:limit_end]` into up to `want` chunks (capped by `len(chunks)`), snapping each interior cut
// forward via `snap(src, target, limit_end, ctx)`. Returns `nc` (`nc < 2` falls back to serial).
@(require_results)
cut_chunks_with :: #force_inline proc "contextless" (
	src: []u8, pos, limit_end: u64, chunks: []Record_Chunk, want_in: int, ctx: $C,
	$snap: proc "contextless" (src: []u8, target, limit_end: u64, ctx: C) -> (u64, bool),
) -> (nc: int) {
	want := min(want_in, len(chunks))
	if limit_end <= pos || want < 2 {
		return 0
	}
	rem := limit_end - pos
	step, extra := rem / u64(want), rem % u64(want)
	lo, target := pos, pos
	// Invariants: `want <= rem` so `step >= 1` and `target < limit_end` for all `k < want - 1`; `nc <= k < want <= len(chunks)`.
	#no_bounds_check for k in 0 ..< want {
		hi := limit_end
		if k < want - 1 {
			target += step + u64(u64(k) < extra)
			if target <= lo {
				continue
			}
			if cut, found := snap(src, target, limit_end, ctx); found {
				hi = cut
			} else {
				hi = limit_end
			}
		}
		if hi > lo {
			chunks[nc] = {lo = lo, hi = hi, end_pos = hi}
			nc += 1
			lo = hi
		}
		if lo >= limit_end {
			break
		}
	}
	return nc
}

// Cuts `src[pos:]` into non-empty chunks separated at `delim`. Every chunk `k > 0` starts 1 byte past `delim`, so
// `src[chunks[k].lo - 1] == delim` (relied upon by `.Seq` framing). `limit <= 0` sizes for unbounded validation
// (`VALIDATE_CHUNKS_PER_THREAD`, `PARALLEL_FROM / 16`); `limit > 0` sizes for bounded batches via `record_chunk_count`.
// Returns `nc` (`nc < 2` falls back to serial).
@(require_results)
cut_delim_chunks :: proc "contextless" (src: []u8, pos: u64, delim: u8, runner: ^Runner, chunks: []Record_Chunk, limit := 0) -> (nc: int) {
	n := u64(len(src))
	if pos >= n {
		return 0
	}
	rem := n - pos
	want: int
	if limit > 0 {
		want = record_chunk_count(runner, int(rem), limit)
	} else {
		want = chunk_want(runner, rem, VALIDATE_CHUNKS_PER_THREAD, PARALLEL_FROM)
	}
	snap_delim :: proc "contextless" (s: []u8, target, lim: u64, d: u8) -> (u64, bool) #no_bounds_check {
		if i := kernel.index_byte(s[target:lim], d); i >= 0 {
			return target + u64(i) + 1, true
		}
		return 0, false
	}
	return cut_chunks_with(src, pos, n, chunks, want, delim, snap_delim)
}
