package query

import "base:intrinsics"
import "base:runtime"

// O(1) amortized multi-map hash index (`Hash_Index`) over normalized `query.Value` keys, with optional
// row ordinals and lock-free frozen concurrent probing (`hash_index_freeze` + `hash_index_lookup_indices`).

// Extracts the join key from `row`. Returning `ok = false` or `.Absent` skips indexing/matching that row.
@(private)
Key_Extractor :: #type proc(ctx: rawptr, h: ^Heap, row: Value) -> (key: Value, ok: bool, status: Status)

@(private = "file")
Index_Group :: struct {
	key:   Value, // retained distinct key
	hash:  u64,
	head:  i32, // head index into builder `next` chain
	tail:  i32, // tail index into builder `next` chain
	lo:    u32, // start offset in `packed` once sealed
	count: u32, // number of right rows in this group
}

@(private = "file")
Hash_Index_Extra :: struct {
	ordinals:       [dynamic]u32,   // caller-supplied 0-based row ordinal per staged row
	packed_indices: []u32,          // contiguous row ordinals parallel to `packed` (valid even if `packed` dropped on freeze)
	frozen_owned:   [dynamic]Value, // detached key blocks owned by `h` while frozen; freed on destroy
}

// O(1) amortized multi-map hash index from normalized `query.Value` keys to retained right-side rows
// in insertion order. Build via `hash_index_build` / `hash_index_build_field` (or `hash_index_init` +
// `hash_index_add` + `hash_index_seal`) and always release via `hash_index_destroy`.
Hash_Index :: struct {
	h:       ^Heap,
	groups:  [dynamic]Index_Group,
	rows:    [dynamic]Value,    // staging rows during build; cleared once `packed` is materialized
	next:    [dynamic]i32,      // intrusive per-row chain during build
	packed:  []Value,           // contiguous retained rows grouped by distinct key after seal
	buckets: []i32,             // open-addressing slots holding (group_idx + 1), 0 = empty
	extra:   ^Hash_Index_Extra, // lazily allocated only for ordinal/frozen indexes
	seed:    u64,
	mode:    Key_Mode,
	sealed:  bool,
	frozen:  bool,              // immutable & safe for lock-free concurrent `hash_index_lookup_indices`
}

// Initializes an empty incremental `Hash_Index` backed by `h`.
hash_index_init :: proc(idx: ^Hash_Index, h: ^Heap, mode := Key_Mode{}) {
	if idx == nil {
		return
	}
	idx^ = {h = h, seed = h.seed if h != nil else 0, mode = mode}
	if h != nil {
		alloc := heap_allocator(h)
		idx.groups.allocator = alloc
		idx.rows.allocator = alloc
		idx.next.allocator = alloc
	}
}

// Releases all retained values and frees all internal allocations held by `idx`. Safe on zero value.
hash_index_destroy :: proc(idx: ^Hash_Index) {
	if idx == nil {
		return
	}
	if h := idx.h; h != nil {
		alloc := heap_allocator(h)
		for g in idx.groups {
			release(h, g.key)
		}
		for r in idx.rows {
			release(h, r)
		}
		for r in idx.packed {
			release(h, r)
		}
		delete(idx.groups)
		delete(idx.rows)
		delete(idx.next)
		delete(idx.packed, alloc)
		delete(idx.buckets, alloc)
		if ex := idx.extra; ex != nil {
			for v in ex.frozen_owned {
				release(h, v)
			}
			delete(ex.frozen_owned)
			delete(ex.ordinals)
			delete(ex.packed_indices, alloc)
			free(ex, alloc)
		}
	}
	idx^ = {}
}

// Inserts `(key, row)` into `idx`, preserving insertion order for duplicate keys. Both values are retained
// on success. Rows with `.Absent` or `NaN` keys are skipped (returning `.Ok`) because they can never match.
hash_index_add :: proc(idx: ^Hash_Index, key, row: Value) -> Status {
	if idx == nil || idx.h == nil || idx.frozen {
		return .Error
	}
	if intrinsics.expect(idx.extra != nil, false) {
		ex := idx.extra
		if len(ex.ordinals) > 0 || len(ex.packed_indices) > 0 {
			return hash_index_insert(idx, key, row, true, u32(len(idx.rows) + len(ex.packed_indices)))
		}
	}
	return hash_index_insert(idx, key, row, false, 0)
}

// Inserts `(key, row)` tagged with caller-supplied 0-based `ordinal` (returned by `hash_index_lookup_indices`).
// Fails if `idx` has been frozen via `hash_index_freeze`.
hash_index_add_ordinal :: proc(idx: ^Hash_Index, key, row: Value, ordinal: u32) -> Status {
	if idx == nil || idx.h == nil || idx.frozen {
		return .Error
	}
	return hash_index_insert(idx, key, row, true, ordinal)
}

@(private = "file")
hash_index_insert :: proc(idx: ^Hash_Index, key, row: Value, has_ordinal: bool, ordinal: u32) -> Status {
	h := idx.h
	if idx.sealed {
		hash_index_unseal(idx) or_return
	}
	if !(join_key_matchable(h, key, idx.mode) or_return) {
		return .Ok
	}
	ex: ^Hash_Index_Extra
	if has_ordinal {
		ex = hash_index_ensure_extra(idx) or_return
		// If earlier rows were inserted via `hash_index_add` without ordinals, backfill sequential ordinals.
		for len(ex.ordinals) < len(idx.rows) {
			if _, err := append(&ex.ordinals, u32(len(ex.ordinals))); err != nil {
				return fail_memory(h)
			}
		}
	}
	kh := (hash_seeded(h, key, idx.seed) or_return) if idx.mode == {} else (hash_seeded_mode(h, key, idx.seed, idx.mode) or_return)
	if (len(idx.groups) + 1) * 2 > len(idx.buckets) {
		rehash_groups(idx, max(16, len(idx.buckets) * 2)) or_return
	}
	mask := len(idx.buckets) - 1
	at := int(kh) & mask
	for {
		slot := idx.buckets[at]
		if slot == 0 {
			break
		}
		gi := int(slot - 1)
		if idx.groups[gi].hash == kh {
			eq := (equal(h, idx.groups[gi].key, key) or_return) if idx.mode == {} else (equal_mode(h, idx.groups[gi].key, key, idx.mode) or_return)
			if eq {
				row_idx := stage_row(idx, ex, row, has_ordinal, ordinal) or_return
				g := &idx.groups[gi]
				idx.next[g.tail] = row_idx
				g.tail = row_idx
				g.count += 1
				return .Ok
			}
		}
		at = (at + 1) & mask
	}
	row_idx := stage_row(idx, ex, row, has_ordinal, ordinal) or_return
	if _, err := append(&idx.groups, Index_Group{hash = kh, head = row_idx, tail = row_idx, count = 1}); err != nil {
		release(h, pop(&idx.rows))
		if has_ordinal {
			pop(&ex.ordinals)
		}
		pop(&idx.next)
		return fail_memory(h)
	}
	idx.groups[len(idx.groups) - 1].key = retain(key)
	idx.buckets[at] = i32(len(idx.groups))
	return .Ok
}

// Materializes contiguous per-group slices into `idx.packed` (and `idx.extra.packed_indices` when ordinals were recorded)
// so lookups return direct slices without allocating. Calling `hash_index_seal` on an already sealed index is a no-op.
hash_index_seal :: #force_no_inline proc(idx: ^Hash_Index) -> Status {
	if idx == nil || idx.h == nil || idx.sealed {
		return .Ok
	}
	h := idx.h
	alloc := heap_allocator(h)
	ex := idx.extra
	if total := len(idx.rows); total > 0 {
		packed, err := make([]Value, total, alloc)
		if err != nil {
			return fail_memory(h)
		}
		has_ord := ex != nil && len(ex.ordinals) == total
		indices: []u32
		if has_ord {
			ierr: runtime.Allocator_Error
			indices, ierr = make([]u32, total, alloc)
			if ierr != nil {
				delete(packed, alloc)
				return fail_memory(h)
			}
		}
		cursor := u32(0)
		if has_ord {
			for &g in idx.groups {
				g.lo = cursor
				for cur := g.head; cur >= 0; cur = idx.next[cur] {
					packed[cursor] = retain(idx.rows[cur])
					indices[cursor] = ex.ordinals[cur]
					cursor += 1
				}
			}
		} else {
			for &g in idx.groups {
				g.lo = cursor
				for cur := g.head; cur >= 0; cur = idx.next[cur] {
					packed[cursor] = retain(idx.rows[cur])
					cursor += 1
				}
			}
		}
		for r in idx.rows {
			release(h, r)
		}
		idx.packed = packed
		if has_ord {
			ex.packed_indices = indices
		}
	}
	delete(idx.rows)
	delete(idx.next)
	idx.rows = nil
	idx.rows.allocator = alloc
	idx.next = nil
	idx.next.allocator = alloc
	if ex != nil {
		delete(ex.ordinals)
		ex.ordinals = nil
		ex.ordinals.allocator = alloc
	}
	idx.sealed = true
	return .Ok
}

// Seals and freezes `idx` into an immutable, read-only index safe for lock-free concurrent probing via
// `hash_index_lookup_indices` from multiple threads (each passing its own worker `probe_h`).
// All group keys are detached from any `tape.Document` and unheld (`held = false`) so concurrent `equal`
// calls never touch any block reference count on `idx.h`. When `drop_packed_rows` is true, `idx.packed`
// is released immediately to halve memory usage when callers index rows by `packed_indices`.
hash_index_freeze :: proc(idx: ^Hash_Index, drop_packed_rows := false) -> Status {
	if idx == nil || idx.h == nil {
		return .Error
	}
	if !idx.sealed {
		hash_index_seal(idx) or_return
	}
	if idx.frozen {
		return .Ok
	}
	h := idx.h
	ex := hash_index_ensure_extra(idx) or_return
	for &g in idx.groups {
		fk := freeze_key_value(h, g.key, &ex.frozen_owned) or_return
		release(h, g.key)
		g.key = fk
	}
	if len(ex.packed_indices) == 0 && len(idx.packed) > 0 {
		indices, ierr := make([]u32, len(idx.packed), heap_allocator(h))
		if ierr != nil {
			return fail_memory(h)
		}
		for i in 0 ..< len(idx.packed) {
			indices[i] = u32(i)
		}
		ex.packed_indices = indices
	}
	if drop_packed_rows && len(idx.packed) > 0 {
		for r in idx.packed {
			release(h, r)
		}
		delete(idx.packed, heap_allocator(h))
		idx.packed = nil
	}
	idx.frozen = true
	return .Ok
}

// Builds and seals a `Hash_Index` over all rows in `collection` (`.Array` elements or `.Object` member
// values) keyed by `extractor`. When `extractor == nil`, rows themselves serve as keys (useful for semi-joins).
@(require_results)
hash_index_build :: proc(h: ^Heap, collection: Value, extractor: Key_Extractor, ctx: rawptr = nil) -> (out: Hash_Index, status: Status) {
	if h == nil {
		return {}, .Error
	}
	if ct := type_of(collection); ct != .Array && ct != .Object {
		return {}, fail(h, .Types, .Iterate, collection)
	}
	idx: Hash_Index
	hash_index_init(&idx, h)
	defer if status != .Ok {
		hash_index_destroy(&idx)
	}
	if n := length_of(h, collection); n > 0 {
		if reserve(&idx.rows, n) != nil || reserve(&idx.next, n) != nil || reserve(&idx.groups, min(n, 64)) != nil {
			return {}, fail_memory(h)
		}
		cap_b := 16
		for cap_b < 2 * n {
			cap_b <<= 1
		}
		rehash_groups(&idx, cap_b) or_return
	}
	cur := cursor_open(h, collection) or_return
	defer cursor_close(&cur)
	for {
		k, row, more := cursor_next(h, &cur) or_return
		release(h, k)
		if !more {
			break
		}
		defer release(h, row)
		key, has_key := extract_join_key(h, extractor, ctx, row) or_return
		defer release(h, key)
		if has_key && key.kind != .Absent {
			hash_index_add(&idx, key, row) or_return
		}
	}
	hash_index_seal(&idx) or_return
	return idx, .Ok
}

// Convenience wrapper building a `Hash_Index` keyed by object member `key_field` on each row.
@(require_results)
hash_index_build_field :: proc(h: ^Heap, collection: Value, key_field: string) -> (Hash_Index, Status) {
	ctx := Field_Key_Ctx{field = key_field}
	return hash_index_build(h, collection, field_key_extractor, &ctx)
}

@(private = "file")
lookup_group_on :: #force_inline proc(idx: ^Hash_Index, probe_h: ^Heap, key: Value, need_seal: bool) -> (gi: int, found: bool, status: Status) {
	if idx == nil || len(idx.groups) == 0 {
		return 0, false, .Ok
	}
	h := probe_h if probe_h != nil else idx.h
	if h == nil {
		return 0, false, .Error
	}
	if !(join_key_matchable(h, key, idx.mode) or_return) {
		return 0, false, .Ok
	}
	if need_seal && !idx.sealed {
		hash_index_seal(idx) or_return
	}
	return find_group_on(idx, h, key)
}

// Looks up all right rows matching `key` in O(1) amortized time without allocating.
@(require_results)
hash_index_lookup :: #force_inline proc(idx: ^Hash_Index, key: Value) -> (matches: []Value, status: Status) {
	gi, found := lookup_group_on(idx, nil, key, true) or_return
	if !found || intrinsics.expect(len(idx.packed) == 0, false) {
		return nil, .Ok
	}
	g := idx.groups[gi]
	return idx.packed[g.lo:g.lo + g.count], .Ok
}

// Looks up all matching 0-based row ordinals for `key` using `probe_h` for hashing/equality.
// When `idx.frozen == true`, this does not write to `idx` or `idx.h` and is safe for
// lock-free concurrent probing from any number of worker threads.
@(require_results)
hash_index_lookup_indices :: #force_inline proc(idx: ^Hash_Index, probe_h: ^Heap, key: Value) -> (indices: []u32, status: Status) {
	if idx == nil || len(idx.groups) == 0 {
		return nil, .Ok
	}
	ex := idx.extra
	if ex == nil {
		return nil, .Ok
	}
	gi, found := lookup_group_on(idx, probe_h, key, !idx.frozen) or_return
	if !found || len(ex.packed_indices) == 0 {
		return nil, .Ok
	}
	g := idx.groups[gi]
	return ex.packed_indices[g.lo:g.lo + g.count], .Ok
}

// Shared and internal index helpers.

@(private = "file")
field_key_extractor :: proc(ctx: rawptr, h: ^Heap, row: Value) -> (Value, bool, Status) {
	return extract_object_field(h, row, (^Field_Key_Ctx)(ctx).field)
}

@(private = "file")
rehash_groups :: proc(idx: ^Hash_Index, new_cap: int) -> Status {
	alloc := heap_allocator(idx.h)
	buckets, err := make([]i32, new_cap, alloc)
	if err != nil {
		return fail_memory(idx.h)
	}
	mask := new_cap - 1
	for g, gi in idx.groups {
		at := int(g.hash) & mask
		for buckets[at] != 0 {
			at = (at + 1) & mask
		}
		buckets[at] = i32(gi + 1)
	}
	delete(idx.buckets, alloc)
	idx.buckets = buckets
	return .Ok
}

@(private = "file")
find_group_on :: #force_inline proc(idx: ^Hash_Index, probe_h: ^Heap, key: Value) -> (gi: int, found: bool, status: Status) {
	kh := (hash_seeded(probe_h, key, idx.seed) or_return) if idx.mode == {} else (hash_seeded_mode(probe_h, key, idx.seed, idx.mode) or_return)
	if len(idx.buckets) == 0 {
		return 0, false, .Ok
	}
	mask := len(idx.buckets) - 1
	for at := int(kh) & mask; ; at = (at + 1) & mask {
		slot := idx.buckets[at]
		if slot == 0 {
			return 0, false, .Ok
		}
		cand := int(slot - 1)
		if idx.groups[cand].hash == kh {
			eq := (equal(probe_h, idx.groups[cand].key, key) or_return) if idx.mode == {} else (equal_mode(probe_h, idx.groups[cand].key, key, idx.mode) or_return)
			if eq {
				return cand, true, .Ok
			}
		}
	}
}

@(private = "file")
hash_index_ensure_extra :: proc(idx: ^Hash_Index) -> (ex: ^Hash_Index_Extra, status: Status) {
	if idx.extra != nil {
		return idx.extra, .Ok
	}
	alloc := heap_allocator(idx.h)
	p, err := new(Hash_Index_Extra, alloc)
	if err != nil {
		return nil, fail_memory(idx.h)
	}
	p.ordinals.allocator = alloc
	p.frozen_owned.allocator = alloc
	idx.extra = p
	return p, .Ok
}

@(private = "file")
stage_row :: proc(idx: ^Hash_Index, ex: ^Hash_Index_Extra, row: Value, has_ordinal: bool, ordinal: u32) -> (row_idx: i32, status: Status) {
	row_idx = i32(len(idx.rows))
	if _, err := append(&idx.rows, ABSENT); err != nil {
		return 0, fail_memory(idx.h)
	}
	if has_ordinal {
		if _, err := append(&ex.ordinals, ordinal); err != nil {
			pop(&idx.rows)
			return 0, fail_memory(idx.h)
		}
	}
	if _, err := append(&idx.next, i32(-1)); err != nil {
		pop(&idx.rows)
		if has_ordinal {
			pop(&ex.ordinals)
		}
		return 0, fail_memory(idx.h)
	}
	idx.rows[row_idx] = retain(row)
	return row_idx, .Ok
}

@(private = "file")
hash_index_unseal :: proc(idx: ^Hash_Index) -> Status {
	if idx.frozen {
		return .Error
	}
	h := idx.h
	alloc := heap_allocator(h)
	ex := idx.extra
	if n := len(idx.packed); n > 0 {
		has_ord := ex != nil && len(ex.packed_indices) == n
		if reserve(&idx.rows, n) != nil || (has_ord && reserve(&ex.ordinals, n) != nil) || reserve(&idx.next, n) != nil {
			return fail_memory(h)
		}
		for &g in idx.groups {
			first := i32(len(idx.rows))
			for j in u32(0) ..< g.count {
				ord := ex.packed_indices[g.lo + j] if has_ord else 0
				cur := stage_row(idx, ex, idx.packed[g.lo + j], has_ord, ord) or_return
				if j > 0 {
					idx.next[cur - 1] = cur
				}
			}
			g.head, g.tail, g.lo = first, first + i32(g.count) - 1, 0
		}
		for r in idx.packed {
			release(h, r)
		}
		delete(idx.packed, alloc)
		idx.packed = nil
		if ex != nil {
			delete(ex.packed_indices, alloc)
			ex.packed_indices = nil
		}
	}
	idx.sealed = false
	return .Ok
}

// Detaches `v` from any `tape.Document` / `Overlay` and returns an unheld (`held = false`) immutable copy
// whose backing blocks live in `owned` (freed on `hash_index_destroy`). Because every `Value` in the
// returned tree has `held == false`, concurrent `equal(probe_h, frozen_key, probe_key)` calls perform
// without touching refcounts or block headers. Iterative with atomic OOM rollback.
@(private = "file")
freeze_key_value :: proc(h: ^Heap, v: Value, owned: ^[dynamic]Value) -> (out: Value, status: Status) {
	if v.kind == .Absent || v.kind == .Null || v.kind == .False || v.kind == .True || v.kind == .Int || v.kind == .Double {
		return v, .Ok
	}
	root := built_deep(h, v) or_return
	if !root.held {
		return root, .Ok
	}
	base_len := len(owned)
	defer if status != .Ok {
		// Nothing in `root` was unheld yet, so truncating `owned` and releasing `root` frees everything cleanly.
		resize(owned, base_len)
		release(h, root)
	}
	if _, err := append(owned, root); err != nil {
		return ABSENT, fail_memory(h)
	}
	if root.kind == .Array || root.kind == .Object {
		st: Small_Stack(Value, 16)
		defer delete(st.dyn)
		small_stack_push(h, &st, root) or_return
		for small_stack_len(&st) > 0 {
			cur := small_stack_top(&st)^
			small_stack_pop(&st)
			if cur.kind == .Array {
				for x in array_items((^Array_Block)(cur.p)) {
					if !x.held {
						continue
					}
					if _, err := append(owned, x); err != nil {
						return ABSENT, fail_memory(h)
					}
					if x.kind == .Array || x.kind == .Object {
						small_stack_push(h, &st, x) or_return
					}
				}
			} else {
				for e in object_entries((^Object_Block)(cur.p)) {
					if e.key.held {
						if _, err := append(owned, e.key); err != nil {
							return ABSENT, fail_memory(h)
						}
					}
					if !e.value.held {
						continue
					}
					if _, err := append(owned, e.value); err != nil {
						return ABSENT, fail_memory(h)
					}
					if e.value.kind == .Array || e.value.kind == .Object {
						small_stack_push(h, &st, e.value) or_return
					}
				}
			}
		}
		// All blocks are recorded in `owned`; now clear child `held` flags and container `BLOCK_HAS_HELD`
		// (preserving `BLOCK_HAS_CONTAINER` so `equal_walk` still descends into nested containers).
		for blk in owned[base_len:] {
			if blk.kind == .Array {
				ab := (^Array_Block)(blk.p)
				for &x in array_items(ab) {
					x.held = false
				}
				ab.flags &= ~BLOCK_HAS_HELD
			} else if blk.kind == .Object {
				ob := (^Object_Block)(blk.p)
				for &e in object_entries(ob) {
					e.key.held = false
					e.value.held = false
				}
				ob.flags &= ~BLOCK_HAS_HELD
			}
		}
	}
	u := root
	u.held = false
	return u, .Ok
}
