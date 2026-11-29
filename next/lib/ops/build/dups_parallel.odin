package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Hash-bucketed parallel duplicate-key resolution for joined `Segment`s: objects wholly inside one segment are checked
// locally per worker (zero heap allocs for <= 32 keys), while keys of objects crossing segment seams scatter into
// `DUP_BUCKETS` node-ordered buckets probed in parallel without sorting.

@(private = "file")
DUP_BUCKET_BITS :: 7
@(private = "file")
DUP_BUCKETS :: 1 << DUP_BUCKET_BITS
@(private = "file")
DUP_BUCKET_SHIFT :: 32 - DUP_BUCKET_BITS

@(require_results)
segments_dups :: proc(doc: ^tape.Document, segs: []Segment, dups: tape.Duplicates, rules: ^tape.Rules, runner: ^tape.Runner) -> tape.Error {
	if !dups_apply(doc, dups) {
		return nil
	}
	if len(segs) == 0 {
		return builder_dups(doc, dups, rules)
	}
	allocator := doc.allocator
	locked: hook.Locked_Allocator
	worker_alloc := allocator
	if runner != nil && runner.threads > 0 && runner.start != nil && runner.finish != nil {
		hook.locked_allocator_init(&locked, allocator)
		worker_alloc = hook.locked_allocator(&locked)
	}
	r := Repeats{at = tape.NO_NODE}
	defer delete(r.drops, allocator)
	err: runtime.Allocator_Error
	parts: []Dup_Part
	if parts, err = try_make(Dup_Part, len(segs), allocator); err != nil {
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
		if r.drops, err = try_make(u64, words, allocator); err != nil {
			return dups_end(doc, &r, err, rules)
		}
	}
	for &p in parts {
		p.r = {at = tape.NO_NODE, drops = r.drops}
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
		refuse_limit = u32(tape.NO_NODE),
	}
	fan_job(runner, len(segs), &j, dup_scan_part)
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
		if crossing <= FEW_KEYS {
			small: [FEW_KEYS]Hashed_Key = ---
			at := 0
			for p in parts {
				copy(small[at:], p.keys[:])
				at += len(p.keys)
			}
			err = repeats_in(doc, small[:crossing], dups, &r)
			return dups_end(doc, &r, err, rules)
		}
		if j.keys, err = try_make(Hashed_Key, crossing, allocator, zero = false); err != nil {
			return dups_end(doc, &r, err, rules)
		}
		defer delete(j.keys, allocator)
		cur := u32(0)
		for b in 0 ..< DUP_BUCKETS {
			j.b_ends[b] = int(cur)
			for &p in parts {
				c := p.counts[b]
				p.counts[b] = cur
				cur += c
			}
		}
		j.b_ends[DUP_BUCKETS] = int(cur)
		fan_job(runner, len(segs), &j, dup_scatter_part)
		// Release per-segment key lists before workers allocate probe hash tables.
		for &p in parts {
			delete(p.keys)
			p.keys = {}
			delete(p.scratch)
			p.scratch = {}
		}
		j.refuse_limit = u32(r.at)
		tape.fan(runner, dup_check_buckets, &j)
		r.at = min(r.at, tape.Node_Index(j.refuse_limit))
		r.dropped ||= j.dropped != 0
		if j.err != 0 {
			err = runtime.Allocator_Error(j.err)
		}
	}
	return dups_end(doc, &r, err, rules)
}

@(private = "file")
Dup_Part :: struct {
	r:       Repeats,
	keys:    [dynamic]Hashed_Key,
	scratch: [dynamic]Hashed_Key,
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
	b_ends:       [DUP_BUCKETS + 1]int,
	next_bucket:  int,
	refuse_limit: u32, // relaxed-atomic min `Node_Index` under `.Refuse`
	dropped:      u32, // relaxed-atomic flag (non-zero if any worker marked a drop)
	err:          u32, // relaxed-atomic `runtime.Allocator_Error` (0 for nil)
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
	inline_scratch: [32]Hashed_Key = ---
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
			h := dup_key_hash(doc, node)
			if p.err = try_append(&p.keys, Hashed_Key{h, object, tape.Node_Index(i)}); p.err != nil {
				return
			}
			p.counts[h >> DUP_BUCKET_SHIFT] += 1
		}
		if node.kind <= .Plain {
			continue
		}
		end := i + int(node.n)
		whole := end <= hi
		if node.kind == .Object && whole && node.n > 3 {
			if p.err = dups_scan_object(doc, tape.Node_Index(i), node, j.dups, inline_scratch[:], &p.scratch, &p.r); p.err != nil {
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
// `hk.node < Node_Index(len(doc.nodes))`, `j.drops` covers `doc.nodes` when `j.dups != .Refuse`, and `mask` is
// `table_cap - 1` for a power-of-two `table_cap >= 2 * m`.
@(private = "file")
dup_check_buckets :: proc(arg: rawptr) #no_bounds_check {
	j := (^Dup_Job)(arg)
	doc := j.doc
	slots: [dynamic]u32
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
		b := intrinsics.atomic_add(&j.next_bucket, 1)
		if b >= DUP_BUCKETS {
			return
		}
		lo, hi := j.b_ends[b], j.b_ends[b + 1]
		m := hi - lo
		if m <= 1 {
			continue
		}
		sl := j.keys[lo:hi]
		limit := tape.Node_Index(intrinsics.atomic_load_explicit(&j.refuse_limit, .Relaxed))
		if j.dups == .Refuse && sl[0].node >= limit {
			continue
		}
		if m <= FEW_KEYS {
			br := Repeats{at = limit, drops = j.drops}
			if berr := repeats_in(doc, sl, j.dups, &br); berr != nil {
				intrinsics.atomic_store_explicit(&j.err, u32(berr), .Relaxed)
				return
			}
			if br.at < limit {
				atomic_min_u32(&j.refuse_limit, u32(br.at))
			}
			worker_dropped ||= br.dropped
			continue
		}
		cap_u64 := u64(32)
		for cap_u64 < u64(m) * 2 {
			cap_u64 *= 2
		}
		if cap_u64 > min(u64(max(int) / size_of(u32)), u64(max(u32))) {
			intrinsics.atomic_store_explicit(&j.err, u32(runtime.Allocator_Error.Out_Of_Memory), .Relaxed)
			return
		}
		table_cap := int(cap_u64)
		if berr := try_reserve(&slots, table_cap); berr != nil {
			intrinsics.atomic_store_explicit(&j.err, u32(berr), .Relaxed)
			return
		}
		tbl := ([^]u32)(raw_data(slots))[:table_cap]
		runtime.mem_zero(raw_data(tbl), table_cap * size_of(u32))
		mask := u32(table_cap - 1)
		local_at := limit
		bucket_loop: for hk, i in sl {
			if j.dups == .Refuse && hk.node >= local_at {
				break
			}
			slot := (hk.hash ~ (u32(hk.object) * 0x9E3779B9)) & mask
			for {
				entry := tbl[slot]
				if entry == 0 {
					tbl[slot] = u32(i + 1)
					break
				}
				prev := &sl[entry - 1]
				if prev.hash == hk.hash && prev.object == hk.object && tape.same_keys(doc.format, doc.src, doc.nodes[prev.node], doc.src, doc.nodes[hk.node]) {
					switch j.dups {
					case .Refuse:
						local_at = min(local_at, hk.node)
						break bucket_loop
					case .First:
						intrinsics.atomic_or(&j.drops[hk.node / 64], 1 << uint(hk.node % 64))
						worker_dropped = true
					case .Last:
						intrinsics.atomic_or(&j.drops[prev.node / 64], 1 << uint(prev.node % 64))
						worker_dropped = true
						tbl[slot] = u32(i + 1)
					case .Default, .All, .Group:
					}
					break
				}
				slot = (slot + 1) & mask
			}
		}
		if local_at < limit {
			atomic_min_u32(&j.refuse_limit, u32(local_at))
		}
	}
}
