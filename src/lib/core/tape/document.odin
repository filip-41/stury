package tape

import "base:intrinsics"
import "base:runtime"

// A `Document` is stury's parsed representation of an input text. Queries, writers, editors, and format
// converters all read from it; path scans produce a partial document holding only the nodes they reached.

// Flat preorder tape of nodes and metadata facts over source bytes. Immutable after build, so threads can share it lock-free.
Document :: struct {
	src:        []u8, // borrowed unless `.Owns_Src` is set
	// Preorder node tape for the root value (`nodes[0].n == len(nodes)`), so iterating `nodes` walks the whole root.
	// Side tables outside the value tree (e.g. tabular headers, XML DTDs) live in `ext`.
	nodes:      []Node,
	format:     ^Format,
	partial:    ^Partial, // path-scan metadata (answers, kept indices, missing names); nil for full builds
	ext:        ^Doc_Ext, // optional per-format side tables, held spans, and origin; nil when unused
	present:    Facts, // bitset of fact kinds present in `facts` (plus `.Namespace` when names are namespaced)
	flags:      Doc_Flags,
	facts:      []Fact, // sorted by node, then source order
	counts:     []Child_Count, // sorted by node; only for containers whose inline `spelling` count saturated
	root_close: u64, // byte offset past the root value's closing delimiter, avoiding a scan on write
	allocator:  runtime.Allocator,
}

// 120 B on 64-bit targets, with hot read fields in cache line 0 (0..63) and `facts` starting cache line 1.
#assert(size_of(rawptr) != 8 || size_of(Document) == 120)
#assert(size_of(rawptr) != 8 || offset_of(Document, facts) == 64)

destroy :: proc {
	destroy_document,
	destroy_demand,
	destroy_index,
	destroy_line_index,
	destroy_children,
	destroy_pieces,
	destroy_records,
	destroy_node_path,
}

// Frees all memory owned by `doc` and resets it to zero.
// Frees `src` only when `.Owns_Src` is set, and under `.Borrowed` frees only `partial`.
destroy_document :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	a := doc.allocator
	if .Borrowed in doc.flags {
		if doc.partial != nil {
			free(doc.partial, a)
		}
		doc^ = {}
		return
	}
	if p := raw_data(doc.nodes); p != nil {
		if .Mapped_Nodes in doc.flags {
			nodes_unmap(doc.nodes)
		} else {
			free(p, a)
		}
	}
	if p := raw_data(doc.facts); p != nil {
		free(p, a)
	}
	if p := raw_data(doc.counts); p != nil {
		free(p, a)
	}
	if doc.ext != nil {
		destroy_ext(doc.ext, a)
	}
	if .Owns_Src in doc.flags && raw_data(doc.src) != nil {
		free(raw_data(doc.src), a)
	}
	if doc.partial != nil {
		free(doc.partial, a)
	}
	doc^ = {}
}

// Deep-copies `doc` into `allocator` (including `src` when `.Owns_Src` is set). A `.Borrowed` query document
// continues borrowing its backing nodes and clones only its `partial` answers. Leaves nothing allocated on error.
@(require_results)
clone_document :: proc(doc: ^Document, allocator := context.allocator) -> (c: Document, err: runtime.Allocator_Error) {
	if doc == nil {
		return {}, nil
	}
	owned := .Borrowed not_in doc.flags
	out := doc^
	out.allocator, out.partial = allocator, nil
	if owned {
		out.flags -= {.Mapped_Nodes}
		out.nodes, out.facts, out.counts, out.ext = nil, nil, nil, nil
		if .Owns_Src in doc.flags {
			out.src = nil
		}
	}
	defer if err != nil {
		destroy_document(&out)
	}
	if owned {
		out.nodes = clone_list(doc.nodes, allocator) or_return
		out.facts = clone_list(doc.facts, allocator) or_return
		out.counts = clone_list(doc.counts, allocator) or_return
		if .Owns_Src in doc.flags {
			out.src = clone_list(doc.src, allocator) or_return
		}
		if doc.ext != nil {
			out.ext = clone_ext(doc.ext, allocator) or_return
		}
	}
	if x := doc.partial; x != nil {
		y := partial_block(max(len(x.starts) - 1, 0), len(x.answers), len(x.kept) if owned else 0, len(x.missing) if owned else 0, len(x.names) if owned else 0, x.dups, allocator) or_return
		y.facts = x.facts
		copy(y.answers, x.answers)
		copy(y.starts, x.starts)
		if owned {
			copy(y.kept, x.kept)
			copy(y.missing, x.missing)
			copy(y.names, x.names)
		} else {
			y.kept, y.missing, y.names = x.kept, x.missing, x.names
		}
		out.partial = y
	}
	return out, nil
}

// Allocates a `Partial` and all of its backing slices in one contiguous block (freed whole by `destroy_document`).
// Zeroes `starts`; leaves the other slices uninitialized for the caller to fill.
@(require_results)
partial_block :: proc(paths, answers, kept, missing, names: int, dups: Duplicates, allocator: runtime.Allocator) -> (x: ^Partial, err: runtime.Allocator_Error) {
	#assert(align_of(Partial) >= 4 && size_of(Partial) % 4 == 0)
	#assert(align_of(Answer) == 4 && size_of(Answer) % 4 == 0)
	#assert(align_of(Kept_Child) == 4 && size_of(Kept_Child) % 4 == 0)
	#assert(align_of(Missing_Name) == 4 && size_of(Missing_Name) % 4 == 0)
	if paths < 0 || answers < 0 || kept < 0 || missing < 0 || names < 0 {
		return nil, .Invalid_Argument
	}
	if answers > max(int) / size_of(Answer) ||
	   paths >= max(int) / size_of(u32) ||
	   kept > max(int) / size_of(Kept_Child) ||
	   missing > max(int) / size_of(Missing_Name) {
		return nil, .Out_Of_Memory
	}
	starts_at := u64(size_of(Partial)) + u64(answers) * size_of(Answer)
	kept_at := starts_at + (u64(paths) + 1) * size_of(u32)
	missing_at := kept_at + u64(kept) * size_of(Kept_Child)
	names_at := missing_at + u64(missing) * size_of(Missing_Name)
	total := names_at + u64(names)
	if total > u64(max(int)) || total < names_at || names_at < missing_at || missing_at < kept_at || kept_at < starts_at {
		return nil, .Out_Of_Memory
	}
	block := alloc_exact(int(total), align_of(Partial), allocator) or_return
	x = (^Partial)(raw_data(block))
	x^ = {
		answers = ([^]Answer)(raw_data(block[size_of(Partial):]))[:answers],
		starts  = ([^]u32)(raw_data(block[starts_at:]))[:paths + 1],
		kept    = ([^]Kept_Child)(raw_data(block[kept_at:]))[:kept],
		missing = ([^]Missing_Name)(raw_data(block[missing_at:]))[:missing],
		names   = block[names_at:][:names],
		dups    = dups,
	}
	runtime.mem_zero(raw_data(x.starts), len(x.starts) * size_of(u32))
	return
}

// Allocates a `Partial` extending `old` (may be nil) with `missing_names` copied to the front of `names`
// and room for `add_missing` new `Missing_Name` entries. Copies `old.starts`, `old.answers`, `old.kept`,
// and `old.names` (after `name_shift`), leaving `p.missing` for the caller to populate.
@(require_results)
partial_extend :: proc(
	old: ^Partial,
	missing_names: []string,
	add_missing: int,
	dups: Duplicates,
	allocator: runtime.Allocator,
) -> (p: ^Partial, name_shift: u32, err: runtime.Allocator_Error) {
	paths := max(len(old.starts) - 1, 0) if old != nil else 0
	old_answers := old.answers if old != nil else nil
	old_kept := old.kept if old != nil else nil
	old_missing := old.missing if old != nil else nil
	old_names := old.names if old != nil else nil
	use_dups := old.dups if old != nil else dups
	facts := old.facts if old != nil else true
	if add_missing < 0 || add_missing > max(int) - len(old_missing) {
		return nil, 0, .Out_Of_Memory
	}
	add_bytes := 0
	for m in missing_names {
		if len(m) > max(int) - add_bytes { return nil, 0, .Out_Of_Memory }
		add_bytes += len(m)
	}
	if add_bytes > max(int) - len(old_names) || u64(add_bytes) + u64(len(old_names)) > u64(max(u32)) {
		return nil, 0, .Out_Of_Memory
	}
	p = partial_block(paths, len(old_answers), len(old_kept), add_missing + len(old_missing), add_bytes + len(old_names), use_dups, allocator) or_return
	p.facts = facts
	if old != nil {
		copy(p.starts, old.starts)
		copy(p.answers, old_answers)
		copy(p.kept, old_kept)
	}
	nw := 0
	for m in missing_names {
		copy(p.names[nw:], m)
		nw += len(m)
	}
	if len(old_names) > 0 {
		copy(p.names[nw:], old_names)
	}
	return p, u32(nw), nil
}

// Allocates a whole-root `Partial` (`paths = 1, answers = 1`, answering `{ROOT, .Found}`).
@(require_results)
partial_whole :: proc(dups: Duplicates, facts: bool, allocator: runtime.Allocator) -> (x: ^Partial, err: runtime.Allocator_Error) {
	x = partial_block(1, 1, 0, 0, 0, dups, allocator) or_return
	x.facts = facts
	x.answers[0] = {ROOT, .Found}
	x.starts[1] = 1
	return x, nil
}

@(private = "file")
clone_list :: proc(list: []$T, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if len(list) == 0 {
		return nil, nil
	}
	when size_of(T) > 1 {
		if len(list) > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	need := len(list) * size_of(T)
	data := alloc_exact(need, align_of(T), allocator) or_return
	out = ([^]T)(raw_data(data))[:len(list)]
	copy(out, list)
	return
}

// Transfers ownership of heap-allocated `buf` (allocated with `doc.allocator`) to `doc` when
// `doc.src` or `doc.ext.sheet.archive` borrows `buf`. Returns true if ownership was transferred.
adopt_src :: proc "contextless" (doc: ^Document, buf: []u8) -> bool {
	if doc == nil || len(buf) == 0 || .Borrowed in doc.flags {
		return false
	}
	if .Owns_Src not_in doc.flags && raw_data(doc.src) == raw_data(buf) && len(doc.src) == len(buf) {
		doc.flags += {.Owns_Src}
		return true
	}
	if doc.ext != nil {
		sm := &doc.ext.sheet
		if sm.archive_mode == .Borrowed && raw_data(sm.archive) == raw_data(buf) && len(sm.archive) == len(buf) {
			sm.archive_mode = .Heap
			return true
		}
	}
	return false
}

// Clears a borrowed `Sheet_Map.archive` slice when it aliases `buf` (or unconditionally when `buf == nil`),
// preventing a dangling pointer when the caller frees `buf` instead of adopting it.
clear_borrowed_archive :: proc "contextless" (doc: ^Document, buf: []u8 = nil) {
	if doc == nil || doc.ext == nil {
		return
	}
	sm := &doc.ext.sheet
	if sm.archive_mode != .Borrowed {
		return
	}
	if buf == nil || raw_data(sm.archive) == raw_data(buf) {
		sm.archive = nil
	}
}

// Build and ownership flags describing how a `Document` was produced.
Doc_Flag :: enum u8 {
	Owns_Src,
	Stopped,   // stopped early; bytes past the stop point were not validated
	Tolerated, // input broke a rule allowed by `Options.tolerate`
	// Streaming input ended inside the root value; open containers listed in `Pieces.open` were closed at the cut,
	// dropping any truncated scalar or key without a value.
	Cut,
	// Token spans were copied into `Document.src` as reading progressed (so original input may be freed).
	// Offsets remain original-input offsets mapped through `Doc_Ext.held`; inter-token bytes are not retained.
	Held,
	Dropped, // duplicate-key policy dropped at least one object member during build
	// Query result borrowing its backing `src`, `nodes`, `facts`, `counts`, and `ext` from a longer-lived document;
	// owns only `partial`.
	Borrowed,
	// `nodes` was reserved directly from OS virtual memory (`nodes_reserve`) and is freed via `nodes_unmap`.
	Mapped_Nodes,
	Styles,    // each node's spelling holds its `Style` (see `style`)
	Dates,     // a string value's spelling holds the `Date_Kind` it is (see `date_kind`)
	Templates, // a string value's spelling holds `SPELLING_TEMPLATE` (see `template_syntax`)
	// The next flags record workbook extras a spreadsheet read kept as values only, so a
	// spreadsheet write can report them as dropped (`Formula`, `Merge`, `Style`, `Hidden`,
	// `Table`, `Defined_Name`, `Auto_Filter` facts).
	Formulas,                // source spreadsheet cells carried formulas; only cached values survive
	Missing_Cached_Formulas, // at least one read formula cell had no cached value and was read as null
	Merged_Cells,            // source spreadsheet had merged cell ranges
	Styled_Cells,            // source spreadsheet cells carried non-date styles (fonts, fills, number formats)
	Hidden_Content,          // source spreadsheet had hidden sheets, rows, or columns that were read in
	Tables,                  // source spreadsheet had Excel Tables (`<tableParts>`)
	Defined_Names,           // source spreadsheet had workbook defined names / named expressions
	Auto_Filter,             // source spreadsheet had autoFilter / filter-button database ranges
	// Per-document semantic flags preserved across `.bstury` without expanding static format tables.
	Preserve_Float,          // preserve float vs int spelling during overlay writes (YAML, TOML)
	Dsv_Text_Coerce,         // unquoted numeric/bool scalar cells may coerce to UTF-8 text (DSV)
	// `Document.src` holds synthesized decoded UTF-8 bytes rather than verbatim wire bytes.
	Synthetic_Src,
}

Doc_Flags :: bit_set[Doc_Flag; u32]

// True when `doc` preserves float vs integer spelling during overlay writes (YAML, TOML, or `.bstury` loaded from them).
@(require_results)
doc_preserve_float :: #force_inline proc "contextless" (doc: ^Document) -> bool {
	return doc != nil && (.Preserve_Float in doc.flags || (doc.format != nil && .Preserve_Float in doc.format.caps))
}

// True when `doc` allows unquoted numeric/bool scalar cells to coerce to UTF-8 text when widening/writing string columns.
@(require_results)
doc_dsv_text_coerce :: #force_inline proc "contextless" (doc: ^Document) -> bool {
	return doc != nil && (.Dsv_Text_Coerce in doc.flags || (doc.format != nil && .Dsv_Text_Coerce in doc.format.caps))
}

// Side metadata attached to a partial (path-scanned) document, allocated in one block with its slices.
Partial :: struct {
	answers: []Answer, // grouped by path, each path's answers in document order
	starts:  []u32, // path `i` spans `answers[starts[i]:starts[i + 1]]`
	kept:    []Kept_Child, // sorted by node
	missing: []Missing_Name, // sorted by node
	names:   []u8, // backing bytes for `missing`
	dups:    Duplicates, // resolved duplicate-key policy used during the scan (never `.Default`)
	facts:   bool, // whether facts were retained (`Demand.facts`)
}

// Maps a held token's original input offset `lo` to its copied offset `at` inside `Document.src`.
Held_Span :: struct {
	lo, at: u64,
}

// Outcome of navigating a step or resolving a path answer.
Presence :: enum u8 {
	Found,
	Missing,
	Wrong_Kind, // step cannot enter a value of this kind
	Not_Loaded, // partial document did not retain enough data to decide
}

// Single path result: the matched node, the deepest container reached (`.Missing`), or the incompatible value (`.Wrong_Kind`).
@(private = "file")
Answer :: struct {
	node:    Node_Index,
	outcome: Presence,
}

// A kept child's position in its original container.
@(private)
Kept_Child :: struct {
	node:  Node_Index,
	index: u32,
}

// A name looked up in `node` and not found.
@(private = "file")
Missing_Name :: struct {
	node: Node_Index,
	lo:   u32, // the name is `Partial.names[lo:][:n]`
	n:    u32,
}

// Rounds non-negative `n` up to a multiple of power-of-two `page`, returning false on invalid input or overflow.
@(private, require_results)
align_up :: #force_inline proc "contextless" (n, page: int) -> (aligned: int, ok: bool) {
	if page <= 0 || n < 0 {
		return 0, false
	}
	mask := page - 1
	if (page & mask) != 0 || n > max(int) - mask {
		return 0, false
	}
	return (n + mask) &~ mask, true
}

@(private = "file")
cached_page_size: int

// OS page size cached once, clamped to a power of two >= 4096; returns 0 on targets without OS reservation.
@(private, require_results)
nodes_page_size :: proc "contextless" () -> int {
	if p := intrinsics.atomic_load_explicit(&cached_page_size, .Relaxed); p > 0 {
		return p
	}
	p := os_page_size()
	if p <= 0 {
		return 0
	}
	if p < 4096 || (p & (p - 1)) != 0 {
		p = 4096
	}
	intrinsics.atomic_store_explicit(&cached_page_size, p, .Relaxed)
	return p
}

// Page-aligned byte length backing `n` nodes, or 0 on targets without OS reservation or for invalid/overflowing counts.
@(require_results)
nodes_mapped_bytes :: proc "contextless" (n: int) -> int {
	page := nodes_page_size()
	if page <= 0 || n <= 0 || n > max(int) / size_of(Node) {
		return 0
	}
	aligned, ok := align_up(n * size_of(Node), page)
	return aligned if ok else 0
}

// Builds a parent-index table over `doc.nodes`, mapping each node to its enclosing container (or `NO_NODE` for the root).
// Returns `nil, nil` when `doc == nil` or `len(doc.nodes) == 0`.
@(require_results)
build_parents :: proc(doc: ^Document, allocator := context.allocator) -> (parents: []Node_Index, err: runtime.Allocator_Error) {
	if doc == nil || len(doc.nodes) == 0 {
		return nil, nil
	}
	n := len(doc.nodes)
	parents = alloc_slice(Node_Index, n, allocator, zero = false) or_return
	defer if err != nil {
		delete(parents, allocator)
		parents = nil
	}
	for i in 0 ..< n {
		parents[i] = NO_NODE
	}
	Frame :: struct {
		container, end: Node_Index,
	}
	stack_buf: [64]Frame = ---
	stack_len := 0
	stack_dyn: [dynamic]Frame
	stack_dyn.allocator = allocator
	defer delete(stack_dyn)
	for t, i in doc.nodes {
		idx := Node_Index(i)
		using_dyn := len(stack_dyn) > 0
		cur := stack_dyn[:] if using_dyn else stack_buf[:stack_len]
		for len(cur) > 0 && idx >= cur[len(cur) - 1].end {
			cur = cur[:len(cur) - 1]
		}
		if len(cur) > 0 {
			parents[i] = cur[len(cur) - 1].container
		}
		if using_dyn {
			for len(stack_dyn) > len(cur) {
				pop(&stack_dyn)
			}
			if len(cur) == 0 {
				stack_len = 0
			}
		} else {
			stack_len = len(cur)
		}
		if t.kind >= .Array && t.n > 1 {
			fr := Frame{idx, idx + Node_Index(t.n)}
			if len(stack_dyn) > 0 {
				append(&stack_dyn, fr) or_return
			} else if stack_len < len(stack_buf) {
				stack_buf[stack_len] = fr
				stack_len += 1
			} else {
				reserve(&stack_dyn, len(stack_buf) * 2) or_return
				append(&stack_dyn, ..stack_buf[:]) or_return
				append(&stack_dyn, fr) or_return
			}
		}
	}
	return parents, nil
}

// Byte offset immediately past the closing delimiter (or last leaf) of node `at` in `doc`.
// Falls back to the last leaf span (plus scalar `bounds` tail when not `.Held`) if `close_end` is absent or returns false.
// Under `.Held`, returned offsets are in original-input coordinates.
@(require_results)
node_end :: proc "contextless" (doc: ^Document, at: Node_Index) -> u64 {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0
	}
	t := doc.nodes[at]
	if t.kind < .Array {
		return t.lo + u64(t.n)
	}
	if doc.format != nil && doc.format.close_end != nil {
		if ce, cok := doc.format.close_end(doc, at); cok {
			return ce if ce >= t.lo else t.lo
		}
	}
	end := u64(len(doc.src))
	if at == ROOT && doc.root_close > t.lo && doc.root_close <= end {
		end = doc.root_close
	} else if end_idx := int(at) + int(t.n); end_idx > 0 && end_idx <= len(doc.nodes) {
		if last := doc.nodes[end_idx - 1]; last.kind < .Array {
			end = last.lo + u64(last.n)
			if .Held not_in doc.flags && doc.format != nil && doc.format.bounds != nil {
				_, tail := doc.format.bounds(doc.src, last)
				end = min(end + u64(tail), u64(len(doc.src)))
			}
		} else if end_idx < len(doc.nodes) {
			end = doc.nodes[end_idx].lo
		}
	}
	return end if end >= t.lo else t.lo
}

// Authored byte span `[lo, hi)` of node `at` in `doc.src` (including scalar delimiters/quotes or
// format-specific markup open/close tags). Returns `ok = false` when `doc == nil`, `.Held in doc.flags`, or out of range.
@(require_results)
node_raw_span :: proc "contextless" (doc: ^Document, at: Node_Index) -> (lo, hi: u64, ok: bool) {
	if doc == nil || .Held in doc.flags || uint(at) >= uint(len(doc.nodes)) {
		return 0, 0, false
	}
	src := doc.src
	n_src := u64(len(src))
	if doc.format != nil && doc.format.raw_span != nil && (at != ROOT || doc.format.id == 0) {
		if rlo, rhi, rok := doc.format.raw_span(doc, at); rok {
			return rlo, rhi, true
		}
	}
	if at == ROOT {
		return 0, n_src, true
	}
	t := doc.nodes[at]
	if t.kind >= .Array {
		lo = t.lo
		hi = node_end(doc, at)
		if lo <= hi && hi <= n_src {
			return lo, hi, true
		}
		return 0, 0, false
	}
	head, tail: u8
	if doc.format != nil && doc.format.bounds != nil {
		head, tail = doc.format.bounds(src, t)
	}
	lo = t.lo - u64(head) if t.lo >= u64(head) else 0
	hi = min(t.lo + u64(t.n) + u64(tail), n_src)
	return lo, hi, hi >= lo
}
