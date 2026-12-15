#+private
package regex

// Bounded Lazy DFA state-cache extension for non-backref, non-counting patterns exceeding the eager 1,024-state
// compile cap. `Lazy_Dfa` on `Dfa` is immutable and thread-safe; the per-search state cache (`^Lazy_Cache`) is
// allocated lazily in `Scratch.held.lazy`, while transient work buffers live on a per-call `Scratch_Arena`.
// If the cache thrashes (`>= 3` clears with `< 10` bytes scanned per created state), execution delegates to the VM.

import "base:intrinsics"
import "core:slice"
import "core:unicode/utf8"

@(private = "file")
LAZY_MAX_STATES :: 2048
@(private = "file")
LAZY_MAX_TABLE :: 1 << 19 // u32 entries (2 MiB max)
@(private = "file")
LAZY_HT_CAP :: 4096 // power of 2 >= 2 * LAZY_MAX_STATES
@(private = "file")
LAZY_UNKNOWN :: max(u32)
@(private = "file")
LAZY_DEAD :: u32(0)
@(private = "file")
LAZY_MATCHED :: u32(1)
@(private = "file")
LAZY_THRASH_CLEARS :: 3
@(private = "file")
LAZY_THRASH_BYTES_PER_STATE :: 10

Lazy_Dfa :: struct {
	insts:        []Inst, // aliases re.insts
	items:        []Item,
	after:        []After,
	base:         []i32,
	atom_syms:    [][4]u64,
	used:         [CLASSES]bool,
	asserts:      bool,
	lines:        bool,
	word:         bool,
	ascii_word:   bool,
	semi_end:     bool,
	restart_dies: bool,
}

Lazy_Cache :: struct {
	table:          [dynamic]u32,
	sets_buf:       [dynamic]u32,
	set_spans:      [dynamic][2]u32,
	ht:             [dynamic]u32,
	closures:       map[u32][2]u32,
	closure_buf:    [dynamic]u32,
	walk:           u32,
	stamp:          u32,
	start_end:      u32,
	starts:         [CLASSES]u32,
	clears:         int,
	bytes_read:     int,
	states_created: int,
}

// Per-search transient buffers backed by a stack-first `Scratch_Arena` in `lazy_dfa_search`.
@(private = "file")
Lazy_Work :: struct {
	pc_seen:   []u32,
	item_seen: []u32,
	in_set:    []u32,
	todo:      [dynamic]int,
	reached:   [dynamic]u32,
	bucket:    [dynamic]u32,
	row_key:   [dynamic]u32,
	gate:      ^Gate,
}

lazy_cache_destroy :: proc(c: ^Lazy_Cache) {
	delete(c.table)
	delete(c.sets_buf)
	delete(c.set_spans)
	delete(c.ht)
	delete(c.closures)
	delete(c.closure_buf)
	c^ = {}
}

@(private = "file")
lazy_cache_shrink :: proc(c: ^Lazy_Cache) {
	shrink(&c.table)
	shrink(&c.sets_buf)
	shrink(&c.set_spans)
	shrink(&c.ht)
	shrink(&c.closure_buf)
	if len(c.closures) > 4096 {
		delete(c.closures)
		c.closures = {}
	}
}

@(private = "file", require_results)
lazy_closure_of :: proc(c: ^Lazy_Cache, w: ^Lazy_Work, l: ^Lazy_Dfa, pc, before, after: int) -> (reach: []u32, ok: bool) {
	before, after := before, after
	if !l.asserts {
		before, after = 0, 0
	}
	key := u32((pc * CLASSES + before) * CLASSES + after)
	if span, seen := c.closures[key]; seen {
		return c.closure_buf[span[0]:span[0] + span[1]], true
	}
	insts := l.insts
	c.walk += 1
	walk := c.walk
	off := u32(len(c.closure_buf))
	take :: #force_inline proc(c: ^Lazy_Cache, w: ^Lazy_Work, walk: u32, it: i32) -> bool {
		if w.item_seen[it] != walk {
			w.item_seen[it] = walk
			return gate_append(&c.closure_buf, u32(it))
		}
		return true
	}
	clear(&w.todo)
	append(&w.todo, pc)
	if w.gate.failed {
		return nil, false
	}
	for len(w.todo) > 0 {
		at := pop(&w.todo)
		if at >= len(insts) {
			take(c, w, walk, l.base[at - len(insts)]) or_return
			continue
		}
		if w.pc_seen[at] == walk {
			continue
		}
		w.pc_seen[at] = walk
		ins := insts[at]
		#partial switch ins.op {
		case .Match, .Str, .Class, .Any, .Any_All, .Char_Fold, .Look_End:
			take(c, w, walk, l.base[at]) or_return
		case .Assert:
			if holds(Assert_Kind(ins.a), before, after) {
				append(&w.todo, at + 1)
			}
		case .Split:
			append(&w.todo, int(ins.b), int(ins.a))
		case .Split_Head:
			append(&w.todo, int(ins.b), at + 1)
		case .Jmp:
			append(&w.todo, int(ins.a))
		case .Look:
			append(&w.todo, int(ins.b) + 1)
		case .Save, .Set, .Unset, .Check:
			append(&w.todo, at + 1)
		case .Rep:
			take(c, w, walk, l.base[at]) or_return
			if ins.a == 0 {
				append(&w.todo, at + 2)
			}
		case .Rep_Lazy:
			append(&w.todo, len(insts) + at)
			if ins.a == 0 {
				append(&w.todo, at + 2)
			}
		}
		if w.gate.failed {
			return nil, false
		}
	}
	n := u32(len(c.closure_buf)) - off
	c.closures[key] = {off, n}
	if w.gate.failed || gate_failed(context.allocator) {
		return nil, false
	}
	return c.closure_buf[off:off + n], true
}

@(private = "file", require_results)
lazy_expand :: proc(c: ^Lazy_Cache, w: ^Lazy_Work, l: ^Lazy_Dfa, threads: []u32, before, after: int) -> (matched, ok: bool) {
	n := len(l.items)
	c.stamp += 1
	stamp := c.stamp
	clear(&w.reached)
	for x in threads {
		if int(x) < n {
			if w.in_set[x] != stamp {
				w.in_set[x] = stamp
				append(&w.reached, x)
			}
			continue
		}
		reach := lazy_closure_of(c, w, l, int(x) - n, before, after) or_return
		for it in reach {
			if l.items[it].atom == MATCH_ITEM {
				matched = true
			} else if w.in_set[it] != stamp {
				w.in_set[it] = stamp
				append(&w.reached, it)
			}
		}
	}
	return matched, !w.gate.failed
}

@(private = "file", require_results)
lazy_hash :: #force_inline proc "contextless" (key: []u32) -> u64 {
	h := u64(14695981039346656037)
	for x in key {
		h = (h ~ u64(x)) * 1099511628211
	}
	return h
}

@(private = "file", require_results)
lazy_cache_reset :: proc(c: ^Lazy_Cache, w: ^Lazy_Work, d: ^Dfa) -> bool {
	l := d.lazy
	stride := int(d.stride)
	clear(&c.sets_buf)
	clear(&c.set_spans)
	clear(&c.table)
	non_zero_resize(&c.table, 2 * stride)
	if len(c.table) != 2 * stride || gate_failed(context.allocator) {
		return false
	}
	slice.fill(c.table[:stride], LAZY_DEAD)
	slice.fill(c.table[stride:2 * stride], LAZY_MATCHED)
	if len(c.ht) != LAZY_HT_CAP {
		non_zero_resize(&c.ht, LAZY_HT_CAP)
		if len(c.ht) != LAZY_HT_CAP || gate_failed(context.allocator) {
			return false
		}
	}
	slice.zero(c.ht[:])

	n := u32(len(l.items))
	for cl in 0 ..< CLASSES {
		seen_cl := seen_class_for(l.lines, l.word, l.ascii_word, cl)
		if l.restart_dies {
			live := false
			for nc := 0; !live && nc < CLASSES; nc += 1 {
				if !l.used[nc] { continue }
				reach := lazy_closure_of(c, w, l, 0, seen_cl, nc) or_return
				live = len(reach) > 0
			}
			if !live {
				c.starts[cl] = LAZY_DEAD
				continue
			}
		}
		key := [2]u32{n, u32(seen_cl)}
		c.starts[cl], _, _ = lazy_intern(c, w, d, key[:], false)
		if w.gate.failed || c.starts[cl] < 2 {
			return false
		}
	}
	c.start_end = u32(len(c.set_spans) + 2)
	return !gate_failed(context.allocator)
}

@(private = "file", require_results)
lazy_intern :: proc(
	c: ^Lazy_Cache,
	w: ^Lazy_Work,
	d: ^Dfa,
	key: []u32,
	allow_reset: bool,
) -> (
	state_id: u32,
	cleared, ok: bool,
) {
	mask := len(c.ht) - 1
	h := lazy_hash(key)
	slot := int(h) & mask
	for {
		entry := c.ht[slot]
		if entry == 0 {
			break
		}
		sp := c.set_spans[entry - 1]
		if slice.equal(c.sets_buf[sp[0]:sp[0] + sp[1]], key) {
			return entry + 1, false, true
		}
		slot = (slot + 1) & mask
	}
	stride := int(d.stride)
	if allow_reset && (len(c.set_spans) + 2 >= LAZY_MAX_STATES || len(c.table) + stride > LAZY_MAX_TABLE) {
		c.clears += 1
		if c.clears >= LAZY_THRASH_CLEARS && c.bytes_read < LAZY_THRASH_BYTES_PER_STATE * c.states_created {
			return 0, false, false
		}
		if !lazy_cache_reset(c, w, d) {
			return 0, false, false
		}
		cleared = true
		slot = int(h) & mask
		for {
			entry := c.ht[slot]
			if entry == 0 {
				break
			}
			sp := c.set_spans[entry - 1]
			if slice.equal(c.sets_buf[sp[0]:sp[0] + sp[1]], key) {
				return entry + 1, true, true
			}
			slot = (slot + 1) & mask
		}
	}
	off := u32(len(c.sets_buf))
	for v in key {
		gate_append(&c.sets_buf, v) or_return
	}
	sid := u32(len(c.set_spans))
	gate_append(&c.set_spans, [2]u32{off, u32(len(key))}) or_return
	c.states_created += 1
	row_off := len(c.table)
	non_zero_resize(&c.table, row_off + stride)
	if len(c.table) != row_off + stride || gate_failed(context.allocator) {
		return 0, cleared, false
	}
	slice.fill(c.table[row_off:row_off + stride], LAZY_UNKNOWN)
	c.ht[slot] = sid + 1
	return sid + 2, cleared, true
}

@(private = "file", require_results)
lazy_step :: #force_no_inline proc(c: ^Lazy_Cache, w: ^Lazy_Work, d: ^Dfa, st: u32, col: int) -> (target: u32, ok: bool) {
	l := d.lazy
	n := len(l.items)
	stride := int(d.stride)
	sp := c.set_spans[st - 2]
	set := c.sets_buf[sp[0]:sp[0] + sp[1]]
	threads := set[:len(set) - 1]
	before := int(set[len(set) - 1] & 0xFF)

	if col == stride - 1 {
		matched := lazy_expand(c, w, l, threads, before, EDGE) or_return
		target = LAZY_MATCHED if matched else LAZY_DEAD
		c.table[int(st) * stride + col] = target
		return target, true
	}

	sym, cls := table_column(stride - 2, int(d.ascii['\n']), d.classes, d.final, col)
	matched := lazy_expand(c, w, l, threads, before, cls) or_return
	if matched {
		c.table[int(st) * stride + col] = LAZY_MATCHED
		return LAZY_MATCHED, true
	}

	clear(&w.bucket)
	c.stamp += 1
	stamp := c.stamp
	for it in w.reached {
		atom := l.items[it].atom
		if !has_bit(l.atom_syms[atom][:], sym) {
			continue
		}
		af := l.after[it]
		for x in af.vals[:af.len] {
			if w.in_set[x] != stamp {
				w.in_set[x] = stamp
				append(&w.bucket, x)
			}
		}
	}
	if !l.restart_dies {
		x := u32(n)
		if w.in_set[x] != stamp {
			w.in_set[x] = stamp
			append(&w.bucket, x)
		}
	}
	if w.gate.failed {
		return 0, false
	}
	sort_runs(w.bucket[:])

	read_before := seen_class_for(l.lines, l.word, l.ascii_word, cls)
	clear(&w.row_key)
	for x in w.bucket {
		if int(x) >= n && (int(x) > n || l.restart_dies) {
			live := false
			for nc := 0; !live && nc < CLASSES; nc += 1 {
				if !l.used[nc] { continue }
				reach := lazy_closure_of(c, w, l, int(x) - n, read_before, nc) or_return
				live = len(reach) > 0
			}
			if !live {
				continue
			}
		}
		append(&w.row_key, x)
	}
	if len(w.row_key) == 0 {
		c.table[int(st) * stride + col] = LAZY_DEAD
		return LAZY_DEAD, true
	}
	append(&w.row_key, u32(read_before))
	if w.gate.failed {
		return 0, false
	}

	cleared: bool
	target, cleared, ok = lazy_intern(c, w, d, w.row_key[:], true)
	if !ok {
		return 0, false
	}
	if !cleared {
		c.table[int(st) * stride + col] = target
	}
	return target, true
}

@(private = "file", require_results)
lazy_advance :: #force_inline proc(c: ^Lazy_Cache, w: ^Lazy_Work, d: ^Dfa, st: u32, col, stride: int) -> (u32, bool) {
	#no_bounds_check next := c.table[int(st) * stride + col]
	if next == LAZY_UNKNOWN {
		return lazy_step(c, w, d, st, col)
	}
	return next, true
}

@(require_results)
lazy_dfa_search :: #force_no_inline proc(
	d: ^Dfa,
	s: string,
	start: int,
	scratch: ^Scratch,
	$BUDGET: bool,
	budget: ^Step_Budget,
) -> (found: bool, judged: bool) {
	if scratch == nil || scratch.held.gate == nil {
		return false, false
	}
	if start > len(s) {
		return false, true
	}
	before, ok := start_class(d, s, start)
	if !ok {
		return false, false
	}
	h := &scratch.held
	h.gate.failed = false
	if h.lazy == nil {
		allocated, err := new(Lazy_Cache, h.gate.inner)
		if err != nil || allocated == nil {
			h.gate.failed = true
			return false, false
		}
		h.lazy = allocated
	}
	context.allocator = gate_allocator(h.gate)
	cache := h.lazy
	defer lazy_cache_shrink(cache)

	l := d.lazy
	n, n_insts := len(l.items), len(l.insts)
	initial: [4096]byte = ---
	work_arena: Scratch_Arena
	scratch_arena_init(&work_arena, context.allocator, block_size = 4096, initial = initial[:])
	defer scratch_arena_destroy(&work_arena)
	work_alloc := scratch_arena_allocator(&work_arena)

	work := Lazy_Work {
		pc_seen   = make([]u32, n_insts, work_alloc),
		item_seen = make([]u32, n, work_alloc),
		in_set    = make([]u32, n + n_insts, work_alloc),
		todo      = make([dynamic]int, 0, 16, work_alloc),
		reached   = make([dynamic]u32, 0, 16, work_alloc),
		bucket    = make([dynamic]u32, 0, 16, work_alloc),
		row_key   = make([dynamic]u32, 0, 16, work_alloc),
		gate      = h.gate,
	}
	if len(work.pc_seen) != n_insts || len(work.item_seen) != n || len(work.in_set) != n + n_insts || h.gate.failed {
		return false, false
	}

	clear(&cache.closures)
	clear(&cache.closure_buf)
	cache.walk, cache.stamp = 0, 0
	cache.clears, cache.bytes_read, cache.states_created = 0, 0, 0
	if !lazy_cache_reset(cache, &work, d) {
		return false, false
	}

	st := cache.starts[before]
	stride := int(d.stride)
	end := len(s) - 1 if len(s) > start && s[len(s) - 1] == '\n' else len(s)
	skip := d.head.kind != .None
	i := start

	floor := cache.start_end if skip else LAZY_MATCHED + 1
	for st > LAZY_MATCHED && i < end {
		if skip && st < cache.start_end {
			if d.head.kind == .Teddy {
				i = skip_teddy_lead(d.head, s, i, d.anchored, BUDGET, budget)
			} else {
				i = skip_to_lead(d, s, i, false, BUDGET, budget)
			}
			if i < 0 {
				when BUDGET {
					if budget.exceeded {
						return false, false
					}
				}
				return false, true
			}
			here, valid := class_before(d, s, i)
			if !valid {
				return false, false
			}
			st = cache.starts[here]
			if st <= LAZY_MATCHED || i >= end {
				break
			}
		}
		for {
			#no_bounds_check b := s[i]
			col: int
			w := 1
			if intrinsics.expect(b < 0x80, true) {
				#no_bounds_check col = int(d.ascii[b])
			} else {
				r: rune
				r, w = utf8.decode_rune_in_string(s[i:])
				if w == 1 {
					return false, false
				}
				col = int(rune_symbol(d, r))
			}
			st = lazy_advance(cache, &work, d, st, col, stride) or_return
			i += w
			cache.bytes_read += w
			if st < floor || i >= end {
				break
			}
		}
	}
	if st > LAZY_MATCHED && end < len(s) {
		st = lazy_advance(cache, &work, d, st, stride - 2, stride) or_return
	}
	if st > LAZY_MATCHED {
		st = lazy_advance(cache, &work, d, st, stride - 1, stride) or_return
	}
	return st == LAZY_MATCHED, true
}
