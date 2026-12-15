package build

import "base:runtime"
import "stury:lib/core/docbuf"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The reads of a text in pieces that `validate`, `build`, `find` and `scan` run for `Options.pieces`, over the state a
// format keeps from piece to piece as `$P`, a type whose first field is a `hook.Piece_State`, and its walk of one window
// as `walk`, which walks the window from the state `Options.pieces` holds and updates it (`more`, `at`, `keep`, `open`)
// for the next window. Cross-window memory budgets live in `hook.Piece_State`; `build`, `find` and `scan` keep their
// hook state in a heap block attached to `Piece_State.hook` from the first window to the last.

@(require_results)
read_validate_pieces :: proc(src: []u8, format: ^tape.Format, opts: tape.Options, caller: runtime.Allocator, $P: typeid, walk: proc(src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool)) -> tape.Error {
	tape.options_refused(format, opts) or_return
	if !tape.validate_dups(format, opts) {
		return tape.Bad_Option{"dups"}
	}
	p := opts.pieces
	_ = tape.piece_window(p, src) or_return
	s := hook.piece_state(p, P) or_return
	h: hook.No_Hooks
	a := hook.piece_blocks(p, opts.budget.memory, caller)
	regs := s.regs
	ctx := context
	_, err, _ := walk(src, opts, &h, &regs, a, &ctx)
	return hook.memory_budget_error(&s.blocks, err)
}

// The build's hook state kept between windows.
@(private = "file")
Build_Piece :: struct {
	b:              Builder,
	scratch_budget: hook.Memory_Budget,
}

@(private = "file")
build_piece_free :: proc(held: rawptr, allocator: runtime.Allocator) {
	blk := (^Build_Piece)(held)
	_, _ = builder_end(&blk.b, {}, 0, runtime.Allocator_Error.Out_Of_Memory)
	free(blk, allocator)
}

// Allocates the piece hook state block for the first window of a piece read, or returns the existing block.
// Returns `(nil, false, true, nil)` when the read already finished on an earlier window.
@(private = "file", require_results)
piece_hook :: proc(p: ^tape.Pieces, s: ^hook.Piece_State, $T: typeid) -> (blk: ^T, fresh, done: bool, err: runtime.Allocator_Error) {
	blk = (^T)(s.hook)
	if blk != nil {
		return blk, false, false, nil
	}
	if s.started {
		return nil, false, true, nil
	}
	blk, err = new(T, p.allocator)
	if err = hook.took(err, blk, 1); err != nil {
		return nil, false, false, err
	}
	return blk, true, false, nil
}

// Returns `scratch` when active under `Budget.memory` (so `memory_budget_error` walks `scratch -> blocks -> lists`),
// else `blocks`.
@(private = "file", require_results)
piece_budget :: #force_inline proc "contextless" (scratch, blocks: ^hook.Memory_Budget) -> ^hook.Memory_Budget {
	return scratch if scratch.limit != 0 else blocks
}

// Returns the allocator and budget error source for a `so_far` snapshot: under `Budget.memory`, wraps `caller` in a
// stack `Memory_Budget` peered to `blocks` so snapshots respect the limit without mutating `blocks.held`.
@(private = "file", require_results)
so_far_budget_init :: #force_inline proc "contextless" (local, blocks: ^hook.Memory_Budget, memory: u64, caller: runtime.Allocator) -> (runtime.Allocator, ^hook.Memory_Budget) {
	if memory == 0 {
		return caller, blocks
	}
	local^ = {backing = caller, limit = memory, peer = blocks}
	return hook.memory_budget(local), local
}

// Builds a text in pieces. The document's nodes point into the text, so the build keeps every byte, and each window
// starts at the text's start. `finish` settles the document once the last window ends it, as `read_build`'s does, and
// `so_far`, when given, settles each document so far, and on an error destroys it.
@(require_results)
read_build_pieces :: proc(src: []u8, format: ^tape.Format, rules: ^tape.Rules, opts: tape.Options, caller: runtime.Allocator, $P: typeid, walk: proc(src: []u8, opts: tape.Options, h: ^Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool), finish: proc(doc: ^tape.Document, opts: tape.Options, rules: ^tape.Rules) -> tape.Error, so_far: proc(doc: ^tape.Document, opts: tape.Options, rules: ^tape.Rules) -> tape.Error = nil) -> (doc: tape.Document, err: tape.Error) {
	tape.options_refused(format, opts) or_return
	p := opts.pieces
	_ = tape.piece_window(p, src) or_return
	s := hook.piece_state(p, P) or_return
	blk, fresh, done := piece_hook(p, s, Build_Piece) or_return
	if done {
		return {}, nil
	}
	if fresh {
		allocator := hook.piece_blocks(p, opts.budget.memory, caller)
		budget := &s.blocks if opts.budget.memory != 0 else nil
		scratch := hook.scratch(opts, allocator, &blk.scratch_budget)
		builder_start(&blk.b, src, format, max(len(src) / BUILD_BYTES_PER_NODE, SCAN_NODES), tape.node_most(max(u64), opts), nil, allocator, budget = budget, scratch = scratch)
		if blk.b.err != nil {
			e := hook.memory_budget_error(piece_budget(&blk.scratch_budget, &s.blocks), blk.b.err)
			free(blk, p.allocator)
			return {}, e
		}
		s.hook, s.hook_free, s.regs = blk, build_piece_free, builder_regs(&blk.b)
	}
	blk.b.doc.src = tape.piece_src(src, p.from)
	blk.b.ctx = context
	regs := s.regs
	root_close, werr, tolerated := walk(src, opts, &blk.b, &regs, blk.b.doc.allocator, &blk.b.ctx)
	if werr == nil && p.more {
		p.keep = 0
		if !p.so_far {
			return {}, nil
		}
		so_far_budget: hook.Memory_Budget
		// Cast through `rawptr` so Odin's escape analysis does not flag `doc.allocator`, which `read_end` overwrites with `caller`.
		so_far_alloc, budget_ref := so_far_budget_init((^hook.Memory_Budget)(rawptr(&so_far_budget)), &s.blocks, opts.budget.memory, caller)
		doc, err = builder_so_far(&blk.b, regs, p.at, so_far_alloc)
		if err == nil && so_far != nil {
			err = so_far(&doc, opts, rules)
		}
		err = read_end(&doc, err, budget_ref, tolerated, caller)
		return doc, err
	}
	defer {
		free(blk, p.allocator)
		s.hook = nil
		p.more, p.open = false, nil
	}
	doc, err = builder_end(&blk.b, regs, root_close, werr, opts.dups == .Refuse && .Names_Ahead not_in format.caps, rules)
	if err == nil {
		err = finish(&doc, opts, rules)
	}
	err = read_end(&doc, err, piece_budget(&blk.scratch_budget, &s.blocks), tolerated, caller)
	return doc, err
}

// The find's hook state kept between windows.
@(private = "file")
Find_Piece :: struct {
	f:    Finder,
	room: Find_Room,
}

@(private = "file")
find_piece_free :: proc(held: rawptr, allocator: runtime.Allocator) {
	blk := (^Find_Piece)(held)
	finder_end(&blk.f)
	free(blk, allocator)
}

// Returns the answer of a find over a text in pieces. Its bytes are copied out of the window it closes in into
// `Pieces.text`. Until then the read keeps from its first byte, and from the first byte of each span its rings hold.
@(require_results)
read_find_pieces :: proc(src: []u8, path: []tape.Step, format: ^tape.Format, read: tape.Read_Options, opts: tape.Options, caller: runtime.Allocator, respell: proc "contextless" (src: []u8, lo, hi: u64) -> u16, $P: typeid, walk: proc(src: []u8, opts: tape.Options, h: ^Finder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool)) -> (answer: tape.Span_Answer, err: tape.Error) {
	steps := find_path(format, opts, path) or_return
	p := opts.pieces
	_ = tape.piece_window(p, src) or_return
	s := hook.piece_state(p, P) or_return
	blk, fresh, done := piece_hook(p, s, Find_Piece) or_return
	if done {
		return {}, nil
	}
	if fresh {
		allocator := hook.piece_blocks(p, opts.budget.memory, caller)
		if e := finder_start(&blk.f, src, format, steps, opts.dups, read, respell, nil, &blk.room, allocator); e != nil {
			free(blk, p.allocator)
			return {}, hook.memory_budget_error(&s.blocks, e)
		}
		s.hook, s.hook_free = blk, find_piece_free
	}
	text := tape.piece_src(src, p.from)
	blk.f.src, blk.f.key_text = text, text
	blk.f.ctx = context
	regs := s.regs
	_, werr, tolerated := walk(src, opts, &blk.f, &regs, blk.f.allocator, &blk.f.ctx)
	if werr == nil {
		if e := find_piece_copy(p, s, &blk.f, text); e != nil {
			werr = e
		}
	}
	if werr == nil && p.more {
		p.keep = min(p.keep, finder_holds(&blk.f))
		return {}, nil
	}
	defer {
		find_piece_free(blk, p.allocator)
		s.hook = nil
		p.more, p.open = false, nil
	}
	if a := blk.f.answer; werr == nil && a.outcome != .Not_Loaded && a.hi > a.lo {
		blk.f.src = tape.piece_src(p.text, a.lo)
	}
	answer, err = finder_result(&blk.f, werr, tolerated)
	return answer, hook.memory_budget_error(&s.blocks, err)
}

// Copies the bytes of the finder's answer out of the window `text` once the answer is complete and not yet copied,
// or clears an earlier copied answer when overwritten by an empty span.
@(private = "file", require_results)
find_piece_copy :: proc(p: ^tape.Pieces, s: ^hook.Piece_State, f: ^Finder, text: []u8) -> runtime.Allocator_Error {
	a := f.answer
	if a.outcome == .Not_Loaded || f.pending {
		return nil
	}
	lists := hook.piece_lists(p)
	if a.hi <= a.lo {
		if len(p.text) > 0 {
			delete(p.text, lists)
			p.text = nil
		}
		s.answer = {}
		return nil
	}
	if s.answer == {a.lo, a.hi} {
		return nil
	}
	if a.hi - a.lo > u64(max(int)) {
		return .Out_Of_Memory
	}
	buf := try_make(u8, int(a.hi - a.lo), lists, zero = false) or_return
	copy(buf, text[a.lo:a.hi])
	delete(p.text, lists)
	p.text, s.answer = buf, {a.lo, a.hi}
	return nil
}

// The scan's hook state kept between windows.
@(private = "file")
Scan_Piece :: struct {
	h:              Scanner,
	room:           Scan_Room,
	scratch_budget: hook.Memory_Budget,
}

@(private = "file")
scan_piece_free :: proc(held: rawptr, allocator: runtime.Allocator) {
	blk := (^Scan_Piece)(held)
	_, _ = scanner_end(&blk.h, {}, 0, runtime.Allocator_Error.Out_Of_Memory)
	free(blk, allocator)
}

// Returns the document of a scan over a text in pieces. Its keys, scalars and facts are copied out of each window as it
// ends, so the read keeps only what the walk needs, and the document is `.Held`. A walk that holds comments back past a
// window's end keeps their bytes for a scan of facts, which copies them out in the window that gives them.
@(require_results)
read_scan_pieces :: proc(src: []u8, demand: ^tape.Demand, format: ^tape.Format, read: tape.Read_Options, opts: tape.Options, caller: runtime.Allocator, $P: typeid, walk: proc(src: []u8, opts: tape.Options, h: ^Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool)) -> (doc: tape.Document, err: tape.Error) {
	scan_refused(format, opts, demand) or_return
	p := opts.pieces
	_ = tape.piece_window(p, src) or_return
	s := hook.piece_state(p, P) or_return
	blk, fresh, done := piece_hook(p, s, Scan_Piece) or_return
	if done {
		return {}, nil
	}
	if fresh {
		allocator := hook.piece_blocks(p, opts.budget.memory, caller)
		budget := &s.blocks if opts.budget.memory != 0 else nil
		scratch := hook.scratch(opts, allocator, &blk.scratch_budget)
		if e := scanner_start(&blk.h, src, format, demand, opts.dups, read, nil, SCAN_NODES, tape.node_most(max(u64), opts), nil, &blk.room, allocator, budget = budget, scratch = scratch); e != nil {
			err = hook.memory_budget_error(piece_budget(&blk.scratch_budget, &s.blocks), e)
			free(blk, p.allocator)
			return {}, err
		}
		blk.h.key_skips = false
		s.hook, s.hook_free, s.regs = blk, scan_piece_free, builder_regs(&blk.h.b)
	}
	text := tape.piece_src(src, p.from)
	blk.h.b.doc.src, blk.h.key_text = text, text
	blk.h.b.ctx = context
	regs := s.regs
	root_close, werr, tolerated := walk(src, opts, &blk.h, &regs, blk.h.b.doc.allocator, &blk.h.b.ctx)
	if werr == nil {
		if e := scanner_hold(&blk.h, regs, text); e != nil {
			werr = e
		}
	}
	if werr == nil && p.more {
		if !p.so_far {
			return {}, nil
		}
		so_far_budget: hook.Memory_Budget
		// Cast through `rawptr` so Odin's escape analysis does not flag `doc.allocator`, which `read_end` overwrites with `caller`.
		so_far_alloc, budget_ref := so_far_budget_init((^hook.Memory_Budget)(rawptr(&so_far_budget)), &s.blocks, opts.budget.memory, caller)
		doc, err = scanner_so_far(&blk.h, regs, p.at, so_far_alloc)
		err = read_end(&doc, err, budget_ref, tolerated, caller)
		return doc, err
	}
	defer {
		free(blk, p.allocator)
		s.hook = nil
		p.more, p.open = false, nil
	}
	doc, err = scanner_end(&blk.h, regs, root_close, werr)
	err = read_end(&doc, err, piece_budget(&blk.scratch_budget, &s.blocks), tolerated, caller)
	return doc, err
}

@(private = "file", require_results)
so_far_keep_fact :: #force_inline proc "contextless" (f: tape.Fact, count: int) -> bool {
	return uint(f.node) < uint(count) || uint(f.node) == uint(count) && (f.kind == .Comment || f.kind == .Instruction || f.kind == .Doctype)
}

// Returns a copy of the document the walk has built so far, for a text that ended inside its root value. Open
// containers are closed at `cut`, and any trailing key whose value has not started is dropped. `read`, when given,
// holds children read so far for levels `1 ..= len(read)` (marking containers with fewer stored children as
// `CONTAINER_PARTIAL`).
@(private, require_results)
builder_so_far :: proc(h: ^Builder, regs: hook.Regs, cut: u64, allocator: runtime.Allocator, read: []u64 = nil) -> (doc: tape.Document, err: tape.Error) {
	if e := builder_error(h); e != nil {
		return {}, e
	}
	count := int(builder_cursor(h, regs))
	open_c := regs.c
	top_b := regs.b
	if open_c > 0 {
		b_scan := top_b
		key_c := u64(0)
		key_open := 0
		for c := open_c; c > 0; c -= 1 {
			open := int(b_scan >> 32)
			if h.doc.nodes[open].role == .Key {
				key_c, key_open = c, open
			}
			b_scan = h.stack[c - 1]
		}
		if key_c > 0 {
			count = key_open
			open_c = key_c - 1
			top_b = h.stack[key_c - 1]
			if u32(top_b) > 0 {
				top_b -= 1
			}
		}
	}
	inner := int(top_b >> 32) if open_c > 0 else -1
	if count > 0 && count - 1 > inner {
		if last := h.doc.nodes[count - 1]; last.role == .Key {
			count -= 1
			if last.kind > .Plain && u32(top_b) > 0 {
				top_b -= 1
			}
		} else if h.closed != tape.NO_NODE && int(h.closed) > inner && u64(h.closed) + u64(h.doc.nodes[h.closed].n) == u64(count) && h.doc.nodes[h.closed].role == .Key {
			count = int(h.closed)
			if u32(top_b) > 0 {
				top_b -= 1
			}
		}
	}
	nodes := try_make(tape.Node, count, allocator, zero = false) or_return
	defer if err != nil {
		delete(nodes, allocator)
	}
	copy(nodes, h.doc.nodes[:count])

	total_counts := 0
	for cc in h.counts {
		total_counts += int(uint(cc.node) < uint(count))
	}
	b := top_b
	for c := open_c; c > 0; c -= 1 {
		children := read[c - 1] if c <= u64(len(read)) else u64(u32(b))
		if children >= u64(tape.MAX_CHILDREN) && children <= u64(max(u32)) {
			total_counts += 1
		}
		b = h.stack[c - 1]
	}
	counts := try_make(tape.Child_Count, total_counts, allocator, zero = false) or_return
	defer if err != nil {
		delete(counts, allocator)
	}
	ci := 0
	if total_counts > 0 {
		for cc in h.counts {
			if uint(cc.node) < uint(count) {
				counts[ci] = cc
				ci += 1
			}
		}
	}
	b = top_b
	for c := open_c; c > 0; c -= 1 {
		open, children := int(b >> 32), u64(u32(b))
		partial := c <= u64(len(read)) && read[c - 1] != children
		if partial {
			children = read[c - 1]
		}
		nodes[open].n = u32(count - open)
		nodes[open].spelling = nodes[open].spelling & tape.CONTAINER_STYLE | u16(min(children, u64(tape.MAX_CHILDREN))) | (tape.CONTAINER_PARTIAL if partial else 0)
		if children >= u64(tape.MAX_CHILDREN) && children <= u64(max(u32)) {
			counts[ci] = {tape.Node_Index(open), u32(children)}
			ci += 1
		}
		b = h.stack[c - 1]
	}
	docbuf.sort_counts(counts)

	facts: []tape.Fact
	present: tape.Facts
	if len(h.doc.facts) > 0 {
		kept_facts := 0
		for f in h.doc.facts {
			kept_facts += int(so_far_keep_fact(f, count))
		}
		if kept_facts > 0 {
			facts = try_make(tape.Fact, kept_facts, allocator, zero = false) or_return
			fi := 0
			for f in h.doc.facts {
				if so_far_keep_fact(f, count) {
					facts[fi] = f
					fi += 1
					present += {f.kind} - PLACED_LATER_FACTS
				}
			}
		}
	}
	doc = tape.Document{
		src        = h.doc.src,
		nodes      = nodes,
		format     = h.doc.format,
		present    = present,
		flags      = (h.doc.flags - {.Mapped_Nodes}) + {.Cut},
		facts      = facts,
		counts     = counts,
		root_close = cut,
		allocator  = allocator,
	}
	if len(doc.facts) > 0 {
		docbuf.place_facts(&doc, count)
	}
	if .Tag_Number in doc.present {
		if werr := docbuf.resolve_doc_wide_tags(&doc); werr != nil {
			tape.destroy(&doc)
			return {}, werr
		}
	}
	return doc, nil
}
