package build

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The reads of a whole text, `validate`, `build`, `find` and `scan`, over a format's walk. A format gives each its walk
// as `$walk`, a proc of its own that fixes its spec and walk variant at compile time and walks the text for the read's
// hook, and how many nodes a text of it can make as `$bound`. A read with a runtime spec picks the variant first, which
// `tape.read_lax` decides.

// The open levels a build or scan keeps in its own frame. Past them the builder's stack is allocated from the read's
// allocator.
FRAME_DEPTH :: 1024

// The node capacity a build starts with: one node per this many bytes of the text.
@(private)
BUILD_BYTES_PER_NODE :: 16

// The node capacity a scan starts with, which holds the answers of a few paths without growth.
@(private)
SCAN_NODES :: 64

// Option gate shared by `read_validate` and `read_validate_pieces`.
@(private, require_results)
validate_refused :: #force_inline proc "contextless" (format: ^tape.Format, opts: tape.Options) -> tape.Error {
	tape.options_refused(format, opts) or_return
	return tape.Bad_Option{"dups"} if !tape.validate_dups(format, opts) else nil
}

@(private = "file")
read_setup :: #force_inline proc "contextless" (m: ^hook.Read_Budget, src: []u8, opts: tape.Options, caller: runtime.Allocator, $bound: proc "contextless" (src: []u8, depth: u64) -> u64) -> (allocator, scratch: runtime.Allocator, most: int) {
	allocator, scratch = hook.read_budget(m, opts, caller)
	depth := min(tape.read_depth(opts), u64(len(src)))
	most = tape.node_most(bound(src, depth), opts)
	return
}

// Default upper bound for formats whose nodes take at least one byte each, plus slack.
default_node_bound :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 16
}

// Returns the error in `src`, or nil. A text no longer than `frame_levels` cannot nest past the walk's frame, so its
// walk is given no context to grow its levels in; pass `-1` when the walk may allocate at any length.
@(require_results)
read_validate :: #force_inline proc(src: []u8, format: ^tape.Format, opts: tape.Options, caller: runtime.Allocator, frame_levels: int, $walk: proc "contextless" (src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool)) -> tape.Error {
	validate_refused(format, opts) or_return
	h: hook.No_Hooks
	regs: hook.Regs
	m: hook.Read_Budget
	a, _ := hook.read_budget(&m, opts, caller)
	err: tape.Error
	if len(src) > frame_levels {
		ctx := context
		_, err, _ = walk(src, opts, &h, &regs, a, &ctx)
	} else {
		_, err, _ = walk(src, opts, &h, &regs, a, nil)
	}
	return hook.memory_budget_error(&m.main, err)
}

// The saturated-container counts a build keeps on its stack before allocating `counts`, covering up to ~524k nodes.
COUNTS_STACK :: 64
@(private)
COUNTS_COVER :: COUNTS_STACK * int(tape.MAX_CHILDREN)

// Builds the document of `src`, a text of `format`, which starts with room for a node per `bytes_per_node` bytes. `finish`
// settles the built document and on an error destroys it, as `builder_finish_dups` does for repeated keys.
@(require_results)
read_build :: #force_inline proc(src: []u8, format: ^tape.Format, rules: ^tape.Rules, opts: tape.Options, caller: runtime.Allocator, $bound: proc "contextless" (src: []u8, depth: u64) -> u64, $walk: proc "contextless" (src: []u8, opts: tape.Options, h: ^Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool), finish: proc(doc: ^tape.Document, opts: tape.Options, rules: ^tape.Rules) -> tape.Error = nil, bytes_per_node := 0, reserve := true) -> (tape.Document, tape.Error) {
	if e := tape.options_refused(format, opts); e != nil {
		return {}, e
	}
	bpn := bytes_per_node if bytes_per_node > 0 else BUILD_BYTES_PER_NODE
	m: hook.Read_Budget
	allocator, scratch, most := read_setup(&m, src, opts, caller, bound)
	frames: [FRAME_DEPTH]u64 = ---
	counts_buf: [COUNTS_STACK]tape.Child_Count = ---
	// Array backing avoids Odin's zero-init of a single `= ---` struct local; `builder_start` initializes every field.
	#assert(align_of(Builder) <= align_of(u64))
	b_raw: [size_of(Builder) / size_of(u64)]u64 = ---
	b := (^Builder)(&b_raw)
	builder_start(b, src, format, len(src) / bpn, most, frames[:], allocator, &m.main if opts.budget.memory != 0 else nil, counts = most, counts_buf = counts_buf[:], scratch = scratch, reserve = reserve)
	if b.err != nil {
		return {}, hook.memory_budget_error(&m.main, b.err)
	}
	regs := builder_regs(b)
	root_close, err, tolerated := walk(src, opts, b, &regs, allocator, &b.ctx)
	doc, e := builder_end(b, regs, root_close, err, opts.dups == .Refuse && .Names_Ahead not_in format.caps, rules, opts.seed)
	if e == nil && finish != nil {
		e = finish(&doc, opts, rules)
	}
	when ODIN_DEBUG {
		if e == nil {
			builder_assert_text(&doc)
		}
	}
	e = read_end(&doc, e, &m.main, tolerated, caller)
	return doc, e
}

// Debug check, run after a whole read of a document whose `src` is its input, of the text invariant: a string or key node without `SPELLING_LAX` holds valid UTF-8, as bytes or decoded.
@(private = "file", cold)
builder_assert_text :: proc(doc: ^tape.Document) {
	if .Held in doc.flags {
		return
	}
	buf: []u8
	defer delete(buf)
	for i in 0 ..< len(doc.nodes) {
		t := doc.nodes[i]
		if t.kind != .String && t.kind != .Plain || t.role != .Value && t.role != .Key || t.spelling & tape.SPELLING_LAX != 0 {
			continue
		}
		if t.lo + u64(t.n) > u64(len(doc.src)) {
			continue
		}
		if need := tape.text_room(doc, tape.Node_Index(i)); need > len(buf) {
			delete(buf)
			buf = make([]u8, need)
		}
		if text, ok := tape.node_text(doc, tape.Node_Index(i), buf); ok {
			assert(kernel.utf8_valid(transmute([]u8)text), "a string node without SPELLING_LAX holds ill-formed UTF-8")
		}
	}
}

// The `finish` of a format whose objects hold keys: the document's repeated keys as `opts.dups` says.
@(require_results)
builder_finish_dups :: proc(doc: ^tape.Document, opts: tape.Options, rules: ^tape.Rules) -> tape.Error {
	return builder_dups(doc, opts.dups, rules, opts.seed)
}

// Builds the document of the nodes of `src`, a text of `format`, that the paths of `demand` reach. `rewalk` walks a
// value again for the scanner.
@(require_results)
read_scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, format: ^tape.Format, read: tape.Read_Options, opts: tape.Options, caller: runtime.Allocator, rewalk: Rewalk, $bound: proc "contextless" (src: []u8, depth: u64) -> u64, $walk: proc "contextless" (src: []u8, opts: tape.Options, h: ^Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool)) -> (tape.Document, tape.Error) {
	if e := scan_refused(format, opts, demand); e != nil {
		return {}, e
	}
	m: hook.Read_Budget
	allocator, scratch, most := read_setup(&m, src, opts, caller, bound)
	frames: [FRAME_DEPTH]u64 = ---
	room: Scan_Room = ---
	// Array backing avoids Odin's zero-init of a single `= ---` struct local; `scanner_start` initializes every field.
	#assert(align_of(Scanner) <= align_of(u64))
	h_raw: [size_of(Scanner) / size_of(u64)]u64 = ---
	h := (^Scanner)(&h_raw)
	if err := #force_inline scanner_start(h, src, format, demand, opts.dups, read, rewalk, SCAN_NODES, most, frames[:], &room, allocator, budget = &m.main if opts.budget.memory != 0 else nil, scratch = scratch); err != nil {
		return {}, hook.memory_budget_error(&m.main, err)
	}
	regs := builder_regs(&h.b)
	root_close, werr, tolerated := walk(src, opts, h, &regs, allocator, &h.b.ctx)
	doc, e := #force_inline scanner_end(h, regs, root_close, werr)
	e = read_end(&doc, e, &m.main, tolerated, caller)
	return doc, e
}

// Finishes a build or scan with document `doc` and error `err`, and returns the error as `m` names it. On an error
// the caller must already have destroyed `doc`, which is only zeroed here. Otherwise `doc` is flagged `.Tolerated`
// when the text broke a rule its tolerances let it break, and its allocator is set to `caller`.
@(private, require_results)
read_end :: #force_inline proc "contextless" (doc: ^tape.Document, err: tape.Error, m: ^hook.Memory_Budget, tolerated: bool, caller: runtime.Allocator) -> tape.Error {
	if err != nil {
		doc^ = {}
		return hook.memory_budget_error(m, err)
	}
	if tolerated {
		doc.flags += {.Tolerated}
	}
	doc.allocator = caller
	return nil
}

// Why a scan of `demand` over a text of `format` under `opts` is refused: `path_read_refused`, a nil `demand`, or
// a step from the end past a `Descend`, which `query` answers instead.
@(require_results)
scan_refused :: proc "contextless" (format: ^tape.Format, opts: tape.Options, demand: ^tape.Demand) -> tape.Error {
	path_read_refused(format, opts) or_return
	if demand == nil {
		return tape.Bad_Option{"demand"}
	}
	return tape.Bad_Option{"path"} if demand.deep_back else nil
}

// What a path read whose answers are all settled, and which reads on to judge the rest of the text, answers token `t`:
// a container is judged with the rest of the text and no more tokens, and any other token passes.
@(private)
read_rest :: #force_inline proc "contextless" (t: tape.Token) -> hook.Action {
	return .Rest if t.role == .Value && (t.kind == .Array || t.kind == .Object) else .Next
}

// The entries a path read's ring keeps for a step reaching `reach` elements back from the end of an array in `src`. A
// whole-text array holds at most `len(src) + 1` elements (e.g. `N` DSV delimiters separate `N + 1` empty cells), so a
// ring larger than that holds nothing more. A read with no `rewalk` may read a text in pieces, whose length `src` does
// not bound.
@(private)
ring_entries :: #force_inline proc "contextless" (reach: u64, src: []u8, rewalk: bool) -> u64 {
	return min(reach, u64(len(src)) + 1) if rewalk else reach
}

// Marks `.Styles` and `.Style` presence on a completed non-empty document.
@(cold)
spelled_present :: proc "contextless" (doc: tape.Document, err: tape.Error) -> (tape.Document, tape.Error) {
	doc := doc
	if err != nil || len(doc.nodes) == 0 {
		return doc, err
	}
	doc.flags += {.Styles}
	doc.present += {.Style}
	return doc, nil
}
