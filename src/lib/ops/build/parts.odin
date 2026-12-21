package build

import "base:runtime"
import "stury:lib/core/docbuf"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// A build of a text in parts on the threads of a `tape.Runner`. A format reads its text for seams, positions where a
// walk can start inside the containers that the text before them leaves open, and plans a part from each seam to the
// next. Each part is walked into a `Segment` of its own, and the segments are joined into the document a single walk
// would build. Each part's walk allocates nothing; the calling thread allocates the shared rooms and joins the segments.

// The text a part's walk reads, from a seam, or the text's start, to the next seam, or the text's end, and what its
// walk gave.
Part :: struct #align(tape.CACHE_LINE) {
	from, to:  int,
	opens:     []tape.Kind, // the containers open at `from`, outermost first
	// Where `opens` is in the plan's kinds, which `parts_opens` places once the plan is whole, as appending to them may
	// move them.
	opens_at:  int,
	opens_n:   int,
	levels:    int, // the most containers open at once in it
	comments:  int, // the facts its walk stores, or more
	nodes:     int, // the nodes its walk stores, or more
	close:     u64, // where its walk ended
	err:       tape.Error, // the walk's error, nil when it reached `to` as the plan has it
	// The walk ended at `to` other than as the plan has it, so the plan misread the text, which is then built on one
	// thread.
	astray:    bool,
	tolerated: bool, // the walk used a rule of the read's tolerances
}

// Places the `opens` of each of `parts` in `kinds`, from the `opens_at` and `opens_n` each holds.
parts_opens :: proc "contextless" (parts: []Part, kinds: []tape.Kind) {
	for &p in parts {
		p.opens = kinds[p.opens_at:][:p.opens_n]
	}
}

// Settles the error of part `p`, one before the last, after its walk. A part ends inside the containers open at the
// next seam, which its walk reads as a text cut short there, and one that ends otherwise had the plan misread the text.
part_cut_short :: proc "contextless" (p: ^Part) {
	if f, ok := p.err.(tape.Fault); ok && f.kind == .Truncated && f.at == u64(p.to) {
		p.err = nil
	} else if p.err == nil {
		p.astray = true
	}
}

// The walk of part `k` of `parts` over `src`, into the segment `s` its builder fills, which sets the part's `close`,
// `err`, `astray` and `tolerated`. It runs on any thread and allocates nothing. `data` is the format's own.
@(private = "file")
Part_Walk :: proc(src: []u8, parts: []Part, k: int, s: ^Segment, opts: tape.Options, data: rawptr)

@(private = "file")
Part_Validate_Walk :: proc(src: []u8, parts: []Part, k: int, opts: tape.Options, data: rawptr)

@(private = "file")
Part_Job :: struct($Fn: typeid) {
	src:      []u8,
	parts:    []Part,
	segs:     []Segment,
	opts:     tape.Options,
	data:     rawptr,
	walk:     Fn,
	counting: bool,
}

// Validates `src` in `parts` on `opts.runner`'s threads via `walk`. Returns `done` false when `parts` is empty or any
// part went astray or hit an allocator error so the caller falls back to one thread.
@(require_results)
parts_validate :: proc(src: []u8, parts: []Part, opts: tape.Options, data: rawptr, walk: Part_Validate_Walk) -> (err: tape.Error, done: bool) {
	if len(parts) == 0 {
		return nil, false
	}
	vj := Part_Job(Part_Validate_Walk){src = src, parts = parts, opts = opts, data = data, walk = walk}
	tape.fan_job(opts.runner, len(parts), &vj, proc(j: ^Part_Job(Part_Validate_Walk), k: int) {
		j.walk(j.src, j.parts, k, j.opts, j.data)
	})
	for p in parts {
		if p.astray {
			return nil, false
		}
		if p.err != nil {
			if _, is_oom := p.err.(runtime.Allocator_Error); is_oom {
				return nil, false
			}
			return p.err, true
		}
	}
	return nil, true
}

// Builds `src`, a text of `format`, in `parts`, each walked by `walk` on the threads of `opts.runner`, and returns its
// document and error, or `built` false for a text built on one thread. `finish` settles the joined document from the
// segments, and on any error the document is destroyed; an `Allocator_Error` from it falls back to one thread. A nil
// `finish` settles the repeated keys by `segments_dups`, under `rules`. Under `Budget.steps` the error is at the first
// container past the budget, `opened` bytes past its node's `lo`, unless a part's error comes before it. Document
// buffers come from `allocator` (and `doc.allocator` is left as `caller`); transient build buffers use `Options.scratch`.
@(require_results)
parts_build :: proc(src: []u8, format: ^tape.Format, rules: ^tape.Rules, parts: []Part, opts: tape.Options, opened: u64, allocator, caller: runtime.Allocator, walk: Part_Walk, finish: proc(doc: ^tape.Document, segs: []Segment, opts: tape.Options, data: rawptr) -> tape.Error, data: rawptr) -> (doc: tape.Document, err: tape.Error, built: bool) {
	if len(parts) == 0 {
		return {}, nil, false
	}
	// Each part's walk stores its nodes where a single walk would, after the nodes the parts before it plan. The nodes
	// for the containers open at its seam go after the nodes of all parts.
	node_limit := u64(tape.node_most(max(u64), opts))
	levels_u, total_u, scratch_u, comments_u: u64
	for p, k in parts {
		if p.levels < 0 || p.comments < 0 || (k == 0 && len(p.opens) > 0) {
			return {}, nil, false
		}
		levels_u += u64(p.levels) + 1
		if p.nodes > 0 {
			total_u += u64(p.nodes)
		}
		if k > 0 {
			scratch_u += u64(len(p.opens)) + 1
		}
		comments_u += u64(p.comments)
		if total_u > node_limit || scratch_u > u64(MAX_NODES) || levels_u > u64(MAX_STACK) || comments_u > u64(MAX_FACTS) {
			return {}, nil, false
		}
	}
	if total_u + 1 + scratch_u > u64(MAX_NODES) {
		return {}, nil, false
	}
	levels, total, scratch_n, comments := int(levels_u), int(total_u), int(scratch_u), int(comments_u)
	scratch_local: hook.Memory_Budget
	scratch := hook.scratch(opts, allocator, &scratch_local)
	segs, serr := tape.alloc_slice(Segment, len(parts), scratch)
	if serr != nil {
		return {}, nil, false
	}
	defer {
		for &s in segs {
			segment_free(&s)
		}
		delete(segs, scratch)
	}
	frames, ferr := tape.alloc_slice(u64, levels, scratch)
	if ferr != nil {
		return {}, nil, false
	}
	defer delete(frames, scratch)
	room_len := total + 1 + scratch_n
	room, rerr := tape.alloc_slice(tape.Node, room_len, allocator, zero = false)
	if rerr != nil {
		return {}, nil, false
	}
	joined: bool
	defer if !joined {
		delete(room, allocator)
	}
	facts, ferr2 := tape.alloc_slice(tape.Fact, comments, allocator, zero = false)
	if ferr2 != nil {
		return {}, nil, false
	}
	defer if !joined {
		delete(facts, allocator)
	}
	seams, serr2 := tape.alloc_slice(tape.Node_Index, scratch_n, scratch, zero = false)
	if serr2 != nil {
		return {}, nil, false
	}
	defer delete(seams, scratch)
	levels = 0
	first, fact, seam := 0, 0, 0
	scratch_at := total + 1
	for p, k in parts {
		nodes := max(p.nodes, 0)
		segs[k] = segment_start(src, format, room, first, nodes, scratch_at, p.opens, facts[fact:][:p.comments], frames[levels:][:p.levels + 1], seams[seam:][:len(p.opens)], scratch)
		levels += p.levels + 1
		first += nodes
		fact += p.comments
		seam += len(p.opens)
		scratch_at += len(p.opens) + 1 if k > 0 else 0
		if segs[k].b.err != nil {
			return {}, nil, false
		}
	}
	j := Part_Job(Part_Walk){src = src, parts = parts, segs = segs, opts = opts, walk = walk, data = data, counting = opts.budget.steps != 0}
	j.opts.budget.steps = 0
	tape.fan_job(opts.runner, len(parts), &j, proc(j: ^Part_Job(Part_Walk), k: int) {
		s := &j.segs[k]
		j.walk(j.src, j.parts, k, s, j.opts, j.data)
		if j.counting {
			for n in segment_nodes(s) {
				s.containers += int(n.kind == .Array || n.kind == .Object)
			}
		}
	})
	// The first part in text order whose walk does not reach its end gives the build's error, unless a container past
	// `Budget.steps` comes first.
	containers := 0
	for p, k in parts {
		s := &segs[k]
		if s.b.err != nil || p.astray {
			return {}, nil, false
		}
		if opts.budget.steps != 0 && u64(containers + s.containers) > opts.budget.steps {
			for n in segment_nodes(s) {
				containers += int(n.kind == .Array || n.kind == .Object)
				if u64(containers) > opts.budget.steps {
					return {}, tape.Exceeded{at = n.lo + opened, kind = .Steps}, true
				}
			}
		}
		if p.err == nil {
			containers += s.containers
			continue
		}
		if _, refused := p.err.(runtime.Allocator_Error); refused {
			return {}, nil, false
		}
		// Under `.Refuse` a repeated key before the fault comes first, which the build on one thread judges.
		dups := format.dups if opts.dups == .Default else opts.dups
		if _, is_fault := p.err.(tape.Fault); is_fault && dups == .Refuse {
			return {}, nil, false
		}
		return {}, p.err, true
	}
	doc, joined = segments_join(segs, room, facts, parts[len(parts) - 1].close, opts.runner, allocator, scratch, opts.budget.memory != 0)
	if !joined {
		return {}, nil, false
	}
	for p in parts {
		if p.tolerated {
			doc.flags += {.Tolerated}
		}
	}
	if .Tag_Number in doc.present && docbuf.resolve_wide_tags(doc.src, doc.format, doc.facts, &doc.ext, doc.allocator) != nil {
		tape.destroy(&doc)
		return {}, nil, false
	}
	e := finish(&doc, segs, opts, data) if finish != nil else segments_dups(&doc, segs, opts.dups, rules, opts.runner, opts.seed)
	if e != nil {
		tape.destroy(&doc)
		if _, refused := e.(runtime.Allocator_Error); refused {
			return {}, nil, false
		}
		return {}, e, true
	}
	doc.allocator = caller
	return doc, nil, true
}
