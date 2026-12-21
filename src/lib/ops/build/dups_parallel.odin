package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Hash-bucketed parallel duplicate-key resolution for joined `Segment`s: objects wholly inside one segment are checked
// locally per worker (stack-backed for <= 64 keys), while keys of objects crossing segment seams scatter into
// `DUP_BUCKETS` node-ordered buckets probed in parallel without sorting.

@(private = "file")
DUP_BUCKET_BITS :: 7
@(private = "file")
DUP_BUCKETS :: 1 << DUP_BUCKET_BITS
@(private = "file")
DUP_BUCKET_SHIFT :: 32 - DUP_BUCKET_BITS

// Precondition: `len(segs) > 0` (`builder_dups` handles unsegmented documents).
@(require_results)
segments_dups :: proc(doc: ^tape.Document, segs: []Segment, dups: tape.Duplicates, rules: ^tape.Rules, runner: ^tape.Runner, seed: u64 = 0) -> tape.Error {
	if !dups_apply(doc, dups) {
		return nil
	}
	assert(len(segs) > 0)
	allocator := doc.allocator
	threads, use_threads := tape.runner_ready(runner)
	work_runner := runner if use_threads else nil
	locked: hook.Locked_Allocator
	worker_alloc := allocator
	if use_threads {
		hook.locked_allocator_init(&locked, allocator)
		worker_alloc = hook.locked_allocator(&locked)
	}
	r := Repeats{at = tape.NO_NODE}
	defer delete(r.drops, allocator)
	err: runtime.Allocator_Error
	parts: []Dup_Part
	if parts, err = tape.alloc_slice(Dup_Part, len(segs), allocator); err != nil {
		return dups_end(doc, &r, err, rules)
	}
	defer {
		for p in parts {
			delete(p.keys)
			delete(p.scratch)
		}
		delete(parts, allocator)
	}
	if dups != .Refuse {
		words := int((uint(len(doc.nodes)) + 63) / 64)
		if r.drops, err = tape.alloc_slice(u64, words, allocator); err != nil {
			return dups_end(doc, &r, err, rules)
		}
	}
	for &p in parts {
		p.r = {at = tape.NO_NODE, drops = r.drops, shared = use_threads}
		p.keys.allocator = worker_alloc
		p.scratch.allocator = worker_alloc
	}
	j := Dup_Job{
		doc          = doc,
		segs         = segs,
		dups         = dups,
		parts        = parts,
		drops        = r.drops,
		worker_alloc = worker_alloc,
		seed         = seed,
		refuse_limit = u32(tape.NO_NODE),
		shared       = use_threads,
	}
	tape.fan_job(work_runner, len(segs), &j, dup_scan_part)
	crossing := 0
	for p in parts {
		r.at = min(r.at, p.r.at)
		r.dropped ||= p.r.dropped
		crossing += len(p.keys)
		if p.err != nil {
			err = p.err
		}
	}
	if crossing > 1 && err == nil {
		if crossing <= len(Small_Crossing{}) {
			small: Small_Crossing = ---
			at := 0
			for p in parts {
				copy(small[at:], p.keys[:])
				at += len(p.keys)
			}
			none: [dynamic]Dup_Slot
			err = repeats_in(doc, small[:crossing], dups, &r, &none)
			return dups_end(doc, &r, err, rules)
		}
		if j.keys, err = tape.alloc_slice(Hashed_Key, crossing, allocator, zero = false); err != nil {
			return dups_end(doc, &r, err, rules)
		}
		defer delete(j.keys, allocator)
		cur := u32(0)
		active_buckets := 0
		for b in 0 ..< DUP_BUCKETS {
			j.b_ends[b] = cur
			bucket_start := cur
			for &p in parts {
				c := p.counts[b]
				p.counts[b] = cur
				cur += c
			}
			if cur - bucket_start > 1 {
				active_buckets += 1
			}
		}
		j.b_ends[DUP_BUCKETS] = cur
		tape.fan_job(work_runner, len(segs), &j, dup_scatter_part)
		// Release per-segment key lists before workers allocate probe hash tables.
		for &p in parts {
			delete(p.keys)
			p.keys = {}
			delete(p.scratch)
			p.scratch = {}
		}
		j.refuse_limit = u32(r.at)
		if !use_threads || active_buckets <= 1 {
			dup_check_buckets(&j)
		} else {
			runner.start(runner.data, min(threads, active_buckets - 1), dup_check_buckets, &j)
			dup_check_buckets(&j)
			runner.finish(runner.data)
		}
		r.at = min(r.at, tape.Node_Index(j.refuse_limit))
		r.dropped ||= j.dropped != 0
		if j.err != 0 {
			err = runtime.Allocator_Error(j.err)
		}
	}
	return dups_end(doc, &r, err, rules)
}

// The most keys of objects crossing seams that are checked together on the stack.
@(private = "file")
Small_Crossing :: [16]Hashed_Key

@(private = "file")
Dup_Part :: struct #align(tape.CACHE_LINE) {
	r:       Repeats,
	keys:    [dynamic]Hashed_Key,
	scratch: [dynamic]Dup_Slot,
	counts:  [DUP_BUCKETS]u32,
	err:     runtime.Allocator_Error,
}

@(private = "file")
Dup_Job :: struct {
	doc:          ^tape.Document,
	segs:         []Segment,
	dups:         tape.Duplicates,
	parts:        []Dup_Part,
	keys:         []Hashed_Key,
	drops:        []u64,
	worker_alloc: runtime.Allocator,
	seed:         u64,
	b_ends:       [DUP_BUCKETS + 1]u32,
	_pad_bucket:  [tape.CACHE_LINE]u8,
	next_bucket:  int,
	_pad_tail:    [tape.CACHE_LINE - size_of(int)]u8,
	refuse_limit: u32, // relaxed-atomic min `Node_Index` under `.Refuse`
	dropped:      u32, // relaxed-atomic flag (non-zero if any worker marked a drop)
	err:          u32, // relaxed-atomic `runtime.Allocator_Error` (0 for nil)
	shared:       bool,
}

@(private = "file")
atomic_min_u32 :: #force_inline proc "contextless" (dst: ^u32, val: u32) {
	cur := intrinsics.atomic_load_explicit(dst, .Relaxed)
	for val < cur {
		prev, ok := intrinsics.atomic_compare_exchange_weak_explicit(dst, cur, val, .Relaxed, .Relaxed)
		if ok {
			return
		}
		cur = prev
	}
}

// Scans segment `k` for whole-segment duplicate keys and records keys belonging to seam-crossing objects.
// `#no_bounds_check` invariant: `0 <= k < len(j.segs) == len(j.parts)`, segment ranges partition `0 ..< len(doc.nodes)`,
// `s.b.stack` holds at least the segment's maximum nesting depth, and `h >> DUP_BUCKET_SHIFT < DUP_BUCKETS`.
@(private = "file")
dup_scan_part :: proc(j: ^Dup_Job, k: int) #no_bounds_check {
	doc := j.doc
	nodes := doc.nodes
	s, p := &j.segs[k], &j.parts[k]
	lo, hi := s.at, j.segs[k + 1].at if k + 1 < len(j.segs) else len(nodes)
	stack := s.b.stack
	top := 0
	top_entry := u64(0)
	top_end := 0
	for node in s.seam {
		top_entry = u64(node) << 1 | 1
		top_end = int(node) + int(nodes[node].n)
		stack[top] = top_entry
		top += 1
	}
	room: [128]Dup_Slot
	for i in lo ..< hi {
		for top > 0 && top_end <= i {
			top -= 1
			if top > 0 {
				top_entry = stack[top - 1]
				prev := top_entry >> 1
				top_end = int(prev) + int(nodes[prev].n)
			}
		}
		node := nodes[i]
		if node.role == .Key && top > 0 && top_entry & 1 != 0 {
			object := tape.Node_Index(top_entry >> 1)
			h := dup_key_hash(doc, node, j.seed)
			if p.err = tape.try_append(&p.keys, Hashed_Key{h, object, tape.Node_Index(i)}); p.err != nil {
				return
			}
			p.counts[h >> DUP_BUCKET_SHIFT] += 1
		}
		if node.kind <= .Plain {
			continue
		}
		end := i + int(node.n)
		whole := end <= hi
		if node.kind == .Object && whole && node.n > 3 && node.spelling & tape.MAX_CHILDREN != 1 {
			if p.err = dups_scan_object(doc, tape.Node_Index(i), node, j.dups, room[:], &p.scratch, &p.r, j.seed); p.err != nil {
				return
			}
		}
		top_entry = u64(i) << 1 | u64(!whole)
		top_end = end
		stack[top] = top_entry
		top += 1
	}
}

// Scatters segment `k`'s crossing keys into their prefix-summed hash buckets in `j.keys`.
// `#no_bounds_check` invariant: `p.counts` holds disjoint per-bucket start offsets sized to `len(j.keys)`.
@(private = "file")
dup_scatter_part :: proc(j: ^Dup_Job, k: int) #no_bounds_check {
	p := &j.parts[k]
	offs := p.counts
	for hk in p.keys {
		b := hk.hash >> DUP_BUCKET_SHIFT
		pos := offs[b]
		offs[b] = pos + 1
		j.keys[pos] = hk
	}
}

// Claims hash buckets dynamically and probes each node-ordered bucket for duplicate keys across segment seams.
// `#no_bounds_check` invariant: `j.b_ends` partitions `j.keys` into `DUP_BUCKETS` node-ordered slices, every
// `hk.node < Node_Index(len(doc.nodes))`, and `j.drops` covers `doc.nodes` when `j.dups != .Refuse`.
@(private = "file")
dup_check_buckets :: proc(arg: rawptr) #no_bounds_check {
	j := (^Dup_Job)(arg)
	doc := j.doc
	slots: [dynamic]Dup_Slot
	slots.allocator = j.worker_alloc
	defer delete(slots)
	worker_dropped := false
	defer if worker_dropped {
		intrinsics.atomic_store_explicit(&j.dropped, 1, .Relaxed)
	}
	for {
		if intrinsics.atomic_load_explicit(&j.err, .Relaxed) != 0 {
			return
		}
		b := intrinsics.atomic_add_explicit(&j.next_bucket, 1, .Relaxed)
		if b >= DUP_BUCKETS {
			return
		}
		lo, hi := int(j.b_ends[b]), int(j.b_ends[b + 1])
		m := hi - lo
		if m <= 1 {
			continue
		}
		sl := j.keys[lo:hi]
		limit := tape.Node_Index(intrinsics.atomic_load_explicit(&j.refuse_limit, .Relaxed))
		if j.dups == .Refuse && sl[0].node >= limit {
			continue
		}
		br := Repeats{at = limit, drops = j.drops, shared = j.shared}
		if berr := repeats_in(doc, sl, j.dups, &br, &slots); berr != nil {
			intrinsics.atomic_store_explicit(&j.err, u32(berr), .Relaxed)
			return
		}
		if br.at < limit {
			atomic_min_u32(&j.refuse_limit, u32(br.at))
		}
		worker_dropped ||= br.dropped
	}
}
