// `intrinsics` is unused when `kernel.NO_SIMD` is true, where small zeroing takes the slow path.
#+vet !unused-imports
package tape

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"

// Framed record streams (`Records`), streaming window state (`Pieces`), reusable batch bump allocators (`Bump_Block`, `Record_Block`), and parallel record chunking/framing helpers.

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
// Under `.Members`, `key` holds the member's `.Key` token (readable via `key_raw`); otherwise `key` is zero.
Record :: struct {
	lo, hi: u64,
	err:    Error,
	key:    Token,
}

// Faulting record returned by `records_skip` or appended to `Records.quarantine`.
// `text` slices the current window (`r.src[lo:hi]`), while `lo`/`hi` are whole-stream byte offsets.
Bad_Record :: struct {
	lo, hi: u64,
	err:    Error,
	text:   []u8,
}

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

// The state of a read of the records of a text that every format keeps: what is read, and how far. A format's records
// hold it as their first field, with what their walk learns from record to record after it. Each batch reads the next
// records into slices the caller gives, as many as they hold, but a validate, which keeps there only the records that
// do not read and counts every record in `index`. Once a batch fills fewer than it was given room for the records have
// ended, and `err` says why, nil at the text's end.
//
// The records of a text in pieces are read a window at a time, under the framings a format's records read so:
// `Options.pieces` is the read's, the window the records open with is the text's first, and `records_window` gives each
// next window. A batch reads the records the window holds whole and fills fewer than it was given room for once the
// window holds no more, or once the records have ended. It then sets the pieces' `more`, `at` and `keep`, as a read of
// a window does: a record the window's end cut is kept from its first byte, and its framing goes on in the next window
// where this one stopped. Each record's offsets are the whole text's, a scan's documents hold the bytes they read
// (`.Held`), and a find's answers are spans of the window it was read in.
Records :: struct {
	src:      []u8,
	opts:     Options,
	framing:  Framing,
	at:       Records_At,
	// When true, batch reads automatically skip past faulting records where the framing supports `records_skip` (such
	// as JSON `.Concatenated`), reporting them in `out` (and in `quarantine` when set) and continuing.
	skip_bad: bool,
	// Under `.Elements` and `.Members`, the steps from the root to the container whose elements or members are the
	// records, which it borrows, empty for the root. Each is a `Name` or an `Index` from the start. A `Name` takes the
	// members of its key as `Options.dups` says, and the policies a path read refuses are refused. Under `.First` it
	// takes the first, and under `.Group` each in document order, whose records follow one another. Under `.Last` it
	// takes each in turn, as the records are given before the object holding them closes: a member met once a record
	// was given ends the records with `.Duplicate_Key` at its key, and none given is taken back. A text the path reaches
	// no value in holds no records.
	path:       []Step,
	err:        Error,
	pos:        u64, // where the next record is looked for
	index:      u64, // the records read
	key:        Token, // the key of the member being read under `.Members`
	block:      Record_Block, // what the documents of the last batch of a scan are in
	// Maximum bytes a single record (or unread streaming window past the last whole record) may span; 0 for no limit.
	// Exceeding it ends the records with `record_too_long` (`Fault_Kind.Too_Wide`, code `records.too_long`).
	max_bytes:  u64,
	// Optional bad-record sink: when non-nil, `records_find` and `records_scan` route faulting records here instead of
	// emitting them into `out`/`answers`/`docs` (so every returned entry is valid), and `records_validate` mirrors its
	// faulting records here too.
	quarantine: ^[dynamic]Bad_Record,
	// Set by a format whose framing supports skipping past a faulting record (`records_skip`).
	skip:       proc(r: ^Records) -> (Bad_Record, bool),
	// Set by a format whose records hold memory past a batch, which frees it.
	release:    proc(r: ^Records),
	// Set by `Reads.records` for records it made, which `destroy_records` frees from `allocator`: their reads.
	reads:      ^Records_Reads,
	allocator:  runtime.Allocator,
}

// The batch reads of the records of one spec of a format, as its own records reads read them.
@(private)
Records_Reads :: struct {
	validate: proc(r: ^Records, out: []Record, allocator: runtime.Allocator) -> int,
	find:     proc(r: ^Records, path: []Step, out: []Record, answers: []Span_Answer, read: Read_Options, allocator: runtime.Allocator) -> int,
	scan:     proc(r: ^Records, demand: ^Demand, out: []Record, docs: []Document, read: Read_Options, allocator: runtime.Allocator) -> int,
}

// Reads the next records of `r`, which `Reads.records` made, judging each as `Reads.validate` judges its bytes alone,
// and keeps in `out` those that do not read. Returns how many it filled.
@(require_results)
records_validate :: proc(r: ^Records, out: []Record, allocator := context.allocator) -> int {
	return 0 if r == nil || r.reads == nil else r.reads.validate(r, out, allocator)
}

// Reads the next records of `r`, which `Reads.records` made, into `out`, and for each the first value `path` reaches
// in it into the same place of `answers`, or `.Missing` with no span for a record a fault refuses. Returns how many it
// filled.
@(require_results)
records_find :: proc(r: ^Records, path: []Step, out: []Record, answers: []Span_Answer, read := Read_Options{}, allocator := context.allocator) -> int {
	return 0 if r == nil || r.reads == nil else r.reads.find(r, path, out, answers, read, allocator)
}

// Reads the next records of `r`, which `Reads.records` made, into `out`, and for each the document of its nodes the
// paths of `demand` reach into the same place of `docs`, an empty document for a record a fault refuses, whose every
// path answers `.Missing` with no node. Returns how many it filled. The documents are valid until the next call or
// `destroy_records`, as `Record_Block` says.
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

// Gives the records `r` of a text in pieces the window `src`, which starts at the pieces' `from`, at or before their
// `keep`, and ends at or after their `at`, else the window is refused with `Piece_Gap`.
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

// Frees what the records `r` hold, the documents of their last batch of a scan with them, and the records themselves
// when `Reads.records` made them. A format's records opened directly are freed so too.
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

// Shared bump-block state embedded by `Record_Block` and per-worker typed result blocks (`typed.Worker_Block`).
Bump_Block :: struct {
	chunk: []u8,
	used:  int,
	last:  int, // where the last allocation starts, which grows in place (-1 for none)
}

// The memory the documents of a batch of a scan of records are in, which the next batch reuses: a document a batch
// gives is valid until the next batch or `destroy_records`, its free does nothing, and a caller that keeps it clones
// it. Its chunks come from the allocator the first batch was given. A batch that outgrew the chunk sizes the next
// batch's first chunk to what it used, allocated lazily on first take.
Record_Block :: struct {
	using bump: Bump_Block,
	spent:      int, // the bytes of the chunks outgrown in this batch, which `outgrown` holds
	want:       int, // deferred single-chunk size for the next batch after outgrowing
	outgrown:   [dynamic][]u8,
	backing:    runtime.Allocator,
	borrowed:   bool, // when true, `chunk` is a sub-slice of a parent slab and must not be freed or pushed to `outgrown`
}

// Frees the chunks of `b` and leaves it zero.
@(private = "file")
record_block_free :: proc(b: ^Record_Block) {
	if b.backing.procedure == nil {
		return
	}
	for c in b.outgrown {
		runtime.mem_free_with_size(raw_data(c), len(c), b.backing)
	}
	delete(b.outgrown)
	if b.chunk != nil && !b.borrowed {
		runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), b.backing)
	}
	b^ = {}
}

// The allocator of the documents of the next batch of `b`, whose last batch's documents it frees. `caller` gives the
// chunks when `b` has none.
@(require_results)
record_block_batch :: proc(b: ^Record_Block, caller: runtime.Allocator) -> runtime.Allocator {
	if b.backing.procedure == nil {
		b.backing = caller
		b.outgrown.allocator = caller
	}
	if len(b.outgrown) > 0 {
		want := max(int) if b.used > max(int) - b.spent else b.spent + b.used
		for c in b.outgrown {
			runtime.mem_free_with_size(raw_data(c), len(c), b.backing)
		}
		clear(&b.outgrown)
		if b.chunk != nil {
			runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), b.backing)
		}
		b.chunk, b.spent, b.want = nil, 0, want
	}
	b.used, b.last = 0, -1
	return bump_allocator(b, record_block_grow)
}

// Returns the bump allocator for `b` without resetting `b.used` or freeing `b.outgrown`, allowing a parallel worker
// to keep allocating into its own `Record_Block` across multiple chunks within one batch.
@(require_results)
record_block_allocator :: #force_inline proc "contextless" (b: ^Record_Block) -> runtime.Allocator {
	return bump_allocator(b, record_block_grow)
}

@(private = "file")
RECORD_CHUNK :: 64 * 1024

when !kernel.NO_SIMD {
	// Loop-free overlapping head/tail zeroing for 1..256 byte bump allocations.
	@(private = "file")
	bump_zero_small :: #force_inline proc "contextless" (p: [^]u8, n: int) #no_bounds_check {
		z: #simd[16]u8
		switch {
		case n >= 128:
			#unroll for k in 0 ..< 8 {
				intrinsics.unaligned_store((^#simd[16]u8)(p[k * 16:]), z)
			}
			t := p[n - 128:]
			#unroll for k in 0 ..< 8 {
				intrinsics.unaligned_store((^#simd[16]u8)(t[k * 16:]), z)
			}
		case n >= 64:
			#unroll for k in 0 ..< 4 {
				intrinsics.unaligned_store((^#simd[16]u8)(p[k * 16:]), z)
			}
			t := p[n - 64:]
			#unroll for k in 0 ..< 4 {
				intrinsics.unaligned_store((^#simd[16]u8)(t[k * 16:]), z)
			}
		case n >= 32:
			intrinsics.unaligned_store((^#simd[16]u8)(p), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[16:]), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[n - 32:]), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[n - 16:]), z)
		case n >= 16:
			intrinsics.unaligned_store((^#simd[16]u8)(p), z)
			intrinsics.unaligned_store((^#simd[16]u8)(p[n - 16:]), z)
		case n >= 8:
			intrinsics.unaligned_store((^u64)(p), 0)
			intrinsics.unaligned_store((^u64)(p[n - 8:]), 0)
		case n >= 4:
			intrinsics.unaligned_store((^u32)(p), 0)
			intrinsics.unaligned_store((^u32)(p[n - 4:]), 0)
		case n >= 2:
			intrinsics.unaligned_store((^u16)(p), 0)
			p[n - 1] = 0
		case:
			p[0] = 0
		}
	}
}

// Fast in-chunk bump allocation for positive `size`; returns the aligned pointer when the chunk has room, else nil.
bump_take_fast :: #force_inline proc "contextless" (b: ^$B, size, alignment: int) -> [^]u8 #no_bounds_check {
	if b.chunk == nil {
		return nil
	}
	base := uintptr(raw_data(b.chunk))
	ptr, u_at: uintptr
	if alignment <= 1 {
		u_at = uintptr(b.used)
		ptr = base + u_at
	} else {
		mask := uintptr(alignment - 1)
		ptr = (base + uintptr(b.used) + mask) &~ mask
		u_at = ptr - base
	}
	u_len := uintptr(len(b.chunk))
	if u_at <= u_len && uintptr(size) <= u_len - u_at {
		at := int(u_at)
		b.last, b.used = at, at + size
		return ([^]u8)(ptr)
	}
	return nil
}

// Returns a bump `runtime.Allocator` for `b` (embedding `Bump_Block`), refilling via cold `$grow`.
@(require_results)
bump_allocator :: proc "contextless" (b: ^$B, $grow: proc(b: ^B, size, align: int) -> ([]u8, runtime.Allocator_Error)) -> runtime.Allocator {
	p :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) #no_bounds_check {
		b := (^B)(data)
		if mode == .Alloc {
			when !kernel.NO_SIMD {
				if uint(size - 1) < 256 {
					if out := bump_take_fast(b, size, alignment); out != nil {
						bump_zero_small(out, size)
						return out[:size], nil
					}
				}
			}
		} else if mode == .Alloc_Non_Zeroed && size > 0 {
			if out := bump_take_fast(b, size, alignment); out != nil {
				return out[:size], nil
			}
		}
		return bump_slow(b, mode, size, alignment, old_memory, old_size, grow)
	}
	return {p, b}
}

@(private = "file", cold)
bump_slow :: #force_no_inline proc(b: ^$B, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, $grow: proc(b: ^B, size, align: int) -> ([]u8, runtime.Allocator_Error)) -> ([]u8, runtime.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		out, err := bump_take(b, size, alignment, grow)
		if err == nil && mode == .Alloc && size > 0 {
			runtime.mem_zero(raw_data(out), size)
		}
		return out, err
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil {
			out, err := bump_take(b, size, alignment, grow)
			if err == nil && mode == .Resize && size > 0 {
				runtime.mem_zero(raw_data(out), size)
			}
			return out, err
		}
		if size <= 0 {
			return nil, nil
		}
		align := max(alignment, 1)
		old_p, buf_p := uintptr(old_memory), uintptr(raw_data(b.chunk))
		if b.chunk != nil && old_p >= buf_p && old_p - buf_p <= uintptr(len(b.chunk)) {
			at := int(old_p - buf_p)
			if at == b.last && (old_p & uintptr(align - 1)) == 0 && size <= len(b.chunk) - at {
				// The last allocation grows or shrinks where it is.
				b.used = at + size
				#no_bounds_check if mode == .Resize && size > old_size {
					z := max(old_size, 0)
					runtime.mem_zero(&b.chunk[at + z], size - z)
				}
				#no_bounds_check return b.chunk[at:at + size], nil
			}
		}
		if size <= old_size && (old_p & uintptr(align - 1)) == 0 {
			#no_bounds_check return ([^]u8)(old_memory)[:size], nil
		}
		out, err := bump_take(b, size, alignment, grow)
		if err != nil {
			return nil, err
		}
		n := min(max(old_size, 0), size)
		if n > 0 {
			runtime.mem_copy_non_overlapping(raw_data(out), old_memory, n)
		}
		#no_bounds_check if mode == .Resize && size > n {
			runtime.mem_zero(&out[n], size - n)
		}
		return out, nil
	case .Free, .Free_All:
		return nil, nil
	case .Query_Features:
		if set := (^runtime.Allocator_Mode_Set)(old_memory); set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Free_All, .Query_Features}
		}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

// Takes `size` bytes aligned to power-of-two `alignment` from `b`, refilling via `$grow` when full.
@(private = "file")
bump_take :: #force_inline proc(b: ^$B, size, alignment: int, $grow: proc(b: ^B, size, align: int) -> ([]u8, runtime.Allocator_Error)) -> ([]u8, runtime.Allocator_Error) #no_bounds_check {
	if size <= 0 {
		return nil, nil
	}
	if out := bump_take_fast(b, size, alignment); out != nil {
		return out[:size], nil
	}
	return grow(b, size, max(alignment, 1))
}

// Allocates a larger chunk for `b`, stashing the previous chunk in `outgrown` until the next batch.
@(private = "file", cold)
record_block_grow :: proc(b: ^Record_Block, size, align: int) -> ([]u8, runtime.Allocator_Error) {
	doubled := max(int) if len(b.chunk) > max(int) / 2 else 2 * len(b.chunk)
	grown := max(doubled, b.want, RECORD_CHUNK, size)
	data, err := runtime.mem_alloc_non_zeroed(grown, max(align, 64), b.backing)
	if err != nil || len(data) < size {
		if data != nil {
			runtime.mem_free_with_size(raw_data(data), len(data), b.backing)
		}
		return nil, err if err != nil else .Out_Of_Memory
	}
	if b.chunk != nil {
		if !b.borrowed {
			if _, err = append(&b.outgrown, b.chunk); err != nil {
				runtime.mem_free_with_size(raw_data(data), len(data), b.backing)
				return nil, err
			}
		}
		b.spent = max(int) if b.used > max(int) - b.spent else b.spent + b.used
	}
	b.chunk, b.last, b.used, b.want, b.borrowed = data, 0, size, 0, false
	// Guarded by `0 < size <= len(data)` checked above.
	#no_bounds_check return b.chunk[:size], nil
}

// Streaming state shared across piece-by-piece reads via `Options.pieces`.
// Callers set `from` and `last` before each window read, feed the next window covering `[keep, at]`, and free with
// `destroy` once finished. Holds no pointers into caller buffers.
Pieces :: struct {
	from:      u64,  // whole-stream byte offset of the current window's first byte (must be <= `keep`)
	last:      bool, // true when this window reaches end-of-stream
	// When true on `build`/`scan`, a cut at window end returns a `.Cut` document closing open containers; otherwise empty.
	so_far:    bool,
	more:      bool, // set by the reader when another window is needed to finish the root value
	at:        u64,  // one past the last byte consumed (where new bytes start in the next window)
	keep:      u64,  // earliest byte offset the next window must retain; bytes before `keep` may be discarded
	// Path from root to the open value at a window cut (owned by the reader, valid until the next read).
	open:      []Step,
	// Copy of a `find` answer that closed within a window (since `Span_Answer` carries offsets only).
	text:      []u8,
	allocator: runtime.Allocator, // backing allocator for cross-window state (defaults to `context.allocator`)
	state:     rawptr,            // format-private streaming state, freed by `release` during `destroy`
	release:   proc(p: ^Pieces),
}

// Frees all state owned by `p` and resets it to zero.
@(private)
destroy_pieces :: proc(p: ^Pieces) {
	if p == nil {
		return
	}
	if p.state != nil && p.release != nil {
		p.release(p)
	}
	delete(p.text, p.allocator)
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
// Chunks per worker on small pools (<= 8 workers), keeping a single trailing chunk below `host.Pool`'s 25% wait shrink threshold.
@(private = "file")
SMALL_POOL_CHUNKS :: 6
// Chunks per worker for unbounded record validation, keeping a single trailing chunk well below `host.Pool`'s wait threshold.
@(private = "file")
VALIDATE_CHUNKS_PER_THREAD :: 12

// Maximum byte chunks per parallel record batch call (stack-allocated, zero heap planning).
MAX_RECORD_CHUNKS :: 128

// Returns how many chunks to split an `n`-byte input into across `runner`'s threads (< 2 stays single-threaded).
@(require_results)
chunk_count :: proc "contextless" (runner: ^Runner, n: int) -> int {
	if runner == nil || runner.threads <= 0 || n <= 0 {
		return 0
	}
	max_chunks := (min(runner.threads, max(int) / CHUNKS_PER_THREAD - 1) + 1) * CHUNKS_PER_THREAD
	return min(max_chunks, n / max(PARALLEL_FROM / 16, 1))
}

// One byte range of a parallel records batch and its per-chunk execution results.
Record_Chunk :: struct {
	lo, hi:  u64,
	count:   u64, // records in chunk (or processed by validate)
	offset:  int, // starting output slot for find/scan
	limit:   int, // max records this chunk may write for find/scan
	done:    int, // actual records written for find/scan
	end_pos: u64, // `Records.pos` after the records this chunk processed
	fatal:   Error,
	astray:  bool, // chunk boundary assumption failed (e.g. unclosed CSV quote); caller finishes serially from `lo`
}

// Returns how many chunks to split an `n`-byte record batch window (for up to `cap` records, 0 for unbounded)
// across `runner`'s threads (< 2 stays single-threaded).
@(require_results)
record_chunk_count :: proc "contextless" (runner: ^Runner, n, cap: int) -> int {
	if runner == nil || runner.threads <= 0 || n <= 0 {
		return 0
	}
	workers := min(runner.threads, max(int) / SMALL_POOL_CHUNKS - 1) + 1
	mult := SMALL_POOL_CHUNKS if workers <= 8 else CHUNKS_PER_THREAD
	max_chunks := workers * mult
	min_bytes := max(PARALLEL_RECORDS_FROM / 16, 1)
	want := min(max_chunks, n / min_bytes)
	if cap > 0 {
		want = min(want, max(cap / 32, 2))
	}
	return want
}

// Cuts `src[pos:]` into non-empty chunks separated at `delim`. Every chunk `k > 0` starts 1 byte past `delim`, so
// `src[chunks[k].lo - 1] == delim` (relied upon by `.Seq` framing). Returns `nc` (`nc < 2` falls back to serial).
@(require_results)
cut_delim_chunks :: proc "contextless" (src: []u8, pos: u64, delim: u8, runner: ^Runner, chunks: []Record_Chunk, cap := 0) -> (nc: int) {
	n := u64(len(src))
	if pos >= n {
		return 0
	}
	rem := n - pos
	want: int
	if cap > 0 {
		want = record_chunk_count(runner, int(rem), cap)
	} else if runner != nil && runner.threads > 0 && rem > 0 {
		workers := min(runner.threads, max(int) / VALIDATE_CHUNKS_PER_THREAD - 1) + 1
		min_bytes := max(PARALLEL_FROM / 16, 1)
		want = min(workers * VALIDATE_CHUNKS_PER_THREAD, int(rem) / min_bytes)
	}
	want = min(want, len(chunks))
	if want < 2 {
		return 0
	}
	step, extra := rem / u64(want), rem % u64(want)
	lo := pos
	for k in 0 ..< want {
		hi := n
		if k < want - 1 {
			target := pos + step * u64(k + 1) + extra * u64(k + 1) / u64(want)
			if target <= lo {
				continue
			}
			if i := kernel.index_byte(src[target:], delim); i >= 0 {
				hi = target + u64(i) + 1
			} else {
				hi = n
			}
		}
		if hi > lo {
			chunks[nc] = {lo = lo, hi = hi, end_pos = hi}
			nc += 1
			lo = hi
		}
		if lo >= n {
			break
		}
	}
	return nc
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
