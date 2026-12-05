package query

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strconv"

// Relational hash-index and join primitives over `query.Value` and `query.Heap`.
// Supports O(1) amortized lookup on any value key (including strings, `1 == 1.0` numeric equality,
// big ints, booleans, null, arrays, objects), duplicate-key grouping preserving insertion order,
// inner/left-outer/semi joins, and key-indexed lookup objects `{key: row}`.
// All internal index allocations flow through `heap_allocator(h)` so `Budget.memory` and OOM
// cleanup remain exact with zero `core:os` or `context.temp_allocator` usage.

Join_Kind :: enum u8 {
	Inner,
	Left,
	Semi,
	Anti,
}

Join_Combine :: enum u8 {
	Pair,        // `[left, right]` (or `[left, null]` for unmatched `.Left` outer join)
	Merge_Right, // `left + right` (right overwrites overlapping keys; `left` if unmatched `.Left`)
	Merge_Left,  // `right + left` (left preserves overlapping keys; `left` if unmatched `.Left`)
}

// Extracts the join key from `row`. Returning `ok = false` or `.Absent` skips indexing/matching that row.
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
	sealed:  bool,
	frozen:  bool,              // immutable & safe for lock-free concurrent `hash_index_lookup_indices`
}

// Initializes an empty incremental `Hash_Index` backed by `h`.
hash_index_init :: proc(idx: ^Hash_Index, h: ^Heap) {
	if idx == nil {
		return
	}
	idx^ = {h = h}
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
			return hash_index_add_ordinal(idx, key, row, u32(len(idx.rows) + len(ex.packed_indices)))
		}
	}
	h := idx.h
	if idx.sealed {
		hash_index_unseal(idx) or_return
	}
	if !(join_key_matchable(h, key) or_return) {
		return .Ok
	}
	kh := hash(h, key) or_return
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
		if idx.groups[gi].hash == kh && (equal(h, idx.groups[gi].key, key) or_return) {
			row_idx := stage_row_plain(idx, row) or_return
			g := &idx.groups[gi]
			idx.next[g.tail] = row_idx
			g.tail = row_idx
			g.count += 1
			return .Ok
		}
		at = (at + 1) & mask
	}
	row_idx := stage_row_plain(idx, row) or_return
	if _, err := append(&idx.groups, Index_Group{hash = kh, head = row_idx, tail = row_idx, count = 1}); err != nil {
		release(h, pop(&idx.rows))
		pop(&idx.next)
		return fail_memory(h)
	}
	idx.groups[len(idx.groups) - 1].key = retain(key)
	idx.buckets[at] = i32(len(idx.groups))
	return .Ok
}

// Inserts `(key, row)` tagged with caller-supplied 0-based `ordinal` (returned by `hash_index_lookup_indices`).
// Fails if `idx` has been frozen via `hash_index_freeze`.
hash_index_add_ordinal :: proc(idx: ^Hash_Index, key, row: Value, ordinal: u32) -> Status {
	if idx == nil || idx.h == nil || idx.frozen {
		return .Error
	}
	h := idx.h
	if idx.sealed {
		hash_index_unseal(idx) or_return
	}
	if !(join_key_matchable(h, key) or_return) {
		return .Ok
	}
	ex := hash_index_ensure_extra(idx) or_return
	// If earlier rows were inserted via `hash_index_add` without ordinals, backfill sequential ordinals.
	for len(ex.ordinals) < len(idx.rows) {
		if _, err := append(&ex.ordinals, u32(len(ex.ordinals))); err != nil {
			return fail_memory(h)
		}
	}
	kh := hash(h, key) or_return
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
		if idx.groups[gi].hash == kh && (equal(h, idx.groups[gi].key, key) or_return) {
			row_idx := stage_row(idx, ex, row, ordinal) or_return
			g := &idx.groups[gi]
			idx.next[g.tail] = row_idx
			g.tail = row_idx
			g.count += 1
			return .Ok
		}
		at = (at + 1) & mask
	}
	row_idx := stage_row(idx, ex, row, ordinal) or_return
	if _, err := append(&idx.groups, Index_Group{hash = kh, head = row_idx, tail = row_idx, count = 1}); err != nil {
		release(h, pop(&idx.rows))
		pop(&ex.ordinals)
		pop(&idx.next)
		return fail_memory(h)
	}
	idx.groups[len(idx.groups) - 1].key = retain(key)
	idx.buckets[at] = i32(len(idx.groups))
	return .Ok
}

// Materializes contiguous per-group slices into `idx.packed` (and `idx.extra.packed_indices` when ordinals were recorded)
// so lookups return direct slices with zero allocations. Calling `hash_index_seal` on an already sealed index is a no-op.
hash_index_seal :: proc(idx: ^Hash_Index) -> Status {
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
	limit := depth_limit(h)
	for &g in idx.groups {
		fk := freeze_key_value(h, g.key, &ex.frozen_owned, 0, limit) or_return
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
lookup_group :: proc(idx: ^Hash_Index, key: Value, need_seal: bool) -> (gi: int, found: bool, status: Status) {
	if idx == nil || idx.h == nil || len(idx.groups) == 0 {
		return 0, false, .Ok
	}
	if !(join_key_matchable(idx.h, key) or_return) {
		return 0, false, .Ok
	}
	if need_seal && !idx.sealed {
		hash_index_seal(idx) or_return
	}
	return find_group_on(idx, idx.h, key)
}

@(private = "file")
lookup_group_on :: proc(idx: ^Hash_Index, probe_h: ^Heap, key: Value, need_seal: bool) -> (gi: int, found: bool, status: Status) {
	if idx == nil || len(idx.groups) == 0 {
		return 0, false, .Ok
	}
	h := probe_h if probe_h != nil else idx.h
	if h == nil {
		return 0, false, .Error
	}
	if !(join_key_matchable(h, key) or_return) {
		return 0, false, .Ok
	}
	if need_seal && !idx.sealed {
		hash_index_seal(idx) or_return
	}
	return find_group_on(idx, h, key)
}

// Looks up all right rows matching `key` in O(1) amortized time without allocating.
@(require_results)
hash_index_lookup :: proc(idx: ^Hash_Index, key: Value) -> (matches: []Value, status: Status) {
	gi, found := lookup_group(idx, key, true) or_return
	if !found || intrinsics.expect(len(idx.packed) == 0, false) {
		return nil, .Ok
	}
	g := idx.groups[gi]
	return idx.packed[g.lo:g.lo + g.count], .Ok
}

// Looks up all matching 0-based row ordinals for `key` using `probe_h` for hashing/equality.
// When `idx.frozen == true`, this performs zero writes to `idx` or `idx.h` and is safe for
// lock-free concurrent probing from any number of worker threads.
@(require_results)
hash_index_lookup_indices :: proc(idx: ^Hash_Index, probe_h: ^Heap, key: Value) -> (indices: []u32, status: Status) {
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

// Combines a matched `(left, right)` pair (or `(left, NULL)` when `!has_right` under left outer join)
// according to `combine`.
@(require_results)
join_combine_rows :: proc(h: ^Heap, left, right: Value, has_right: bool, combine: Join_Combine) -> (res: Value, status: Status) {
	if combine == .Pair {
		arr := make_array(h, 2) or_return
		defer if status != .Ok {
			release(h, arr)
		}
		append_owned(h, &arr, retain(left)) or_return
		append_owned(h, &arr, retain(right) if has_right else NULL) or_return
		return arr, .Ok
	}
	if !has_right {
		return retain(left), .Ok
	}
	if type_of(left) != .Object || type_of(right) != .Object {
		return join_combine_rows(h, left, right, true, .Pair)
	}
	if combine == .Merge_Right {
		return object_merge(h, left, right, deep = false)
	}
	return object_merge(h, right, left, deep = false)
}

// Performs an O(N + M) hash join between `left` and `right` collections using key extractors `left_key`
// and `right_key`. Preserves left input order and, for 1-to-many matches, right input order.
@(require_results)
hash_join :: proc(
	h: ^Heap,
	left, right: Value,
	left_key, right_key: Key_Extractor,
	ctx: rawptr = nil,
	kind := Join_Kind.Inner,
	combine := Join_Combine.Pair,
) -> (res: Value, status: Status) {
	if h == nil {
		return NULL, .Error
	}
	if lt := type_of(left); lt != .Array && lt != .Object {
		return NULL, fail(h, .Types, .Iterate, left)
	}
	idx := hash_index_build(h, right, right_key, ctx) or_return
	defer hash_index_destroy(&idx)

	out := make_array(h, length_of(h, left)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	cur := cursor_open(h, left) or_return
	defer cursor_close(&cur)
	for {
		k, lrow, more := cursor_next(h, &cur) or_return
		release(h, k)
		if !more {
			break
		}
		defer release(h, lrow)
		lkey, has_key := extract_join_key(h, left_key, ctx, lrow) or_return
		defer release(h, lkey)
		matches: []Value
		if has_key && lkey.kind != .Absent {
			matches = hash_index_lookup(&idx, lkey) or_return
		}
		switch kind {
		case .Inner, .Left:
			if len(matches) == 0 {
				if kind == .Left {
					joined := join_combine_rows(h, lrow, ABSENT, false, combine) or_return
					append_owned(h, &out, joined) or_return
				}
			} else {
				for rrow in matches {
					joined := join_combine_rows(h, lrow, rrow, true, combine) or_return
					append_owned(h, &out, joined) or_return
				}
			}
		case .Semi:
			if len(matches) > 0 {
				append_owned(h, &out, retain(lrow)) or_return
			}
		case .Anti:
			if len(matches) == 0 {
				append_owned(h, &out, retain(lrow)) or_return
			}
		}
	}
	return out, .Ok
}

// Convenience hash join matching `left[left_field]` against `right[right_field]`.
@(require_results)
hash_join_fields :: proc(
	h: ^Heap,
	left, right: Value,
	left_field, right_field: string,
	kind := Join_Kind.Inner,
	combine := Join_Combine.Merge_Left,
) -> (Value, Status) {
	Pair_Ctx :: struct {
		left_field, right_field: string,
	}
	extract_l :: proc(ctx: rawptr, hp: ^Heap, row: Value) -> (Value, bool, Status) {
		return extract_object_field(hp, row, (^Pair_Ctx)(ctx).left_field)
	}
	extract_r :: proc(ctx: rawptr, hp: ^Heap, row: Value) -> (Value, bool, Status) {
		return extract_object_field(hp, row, (^Pair_Ctx)(ctx).right_field)
	}
	c := Pair_Ctx{left_field = left_field, right_field = right_field}
	return hash_join(h, left, right, extract_l, extract_r, &c, kind, combine)
}

// Builds a key-indexed lookup object `{key_text: row}` (or `{key_text: [rows]}` when `group_dups`
// is true) in a single O(N) pass over `collection`. Scalar keys use canonical text (`"1"` for `1` and `1.0`), and a NaN
// key is null.
@(require_results)
index_by :: proc(
	h: ^Heap,
	collection: Value,
	extractor: Key_Extractor,
	ctx: rawptr = nil,
	group_dups := false,
) -> (res: Value, status: Status) {
	if h == nil {
		return NULL, .Error
	}
	if ct := type_of(collection); ct != .Array && ct != .Object {
		return NULL, fail(h, .Types, .Iterate, collection)
	}
	Group_Bucket :: struct {
		key, arr: Value,
	}
	alloc := heap_allocator(h)
	n := length_of(h, collection)
	obj := make_object(h, n) or_return
	buckets: [dynamic]Group_Bucket
	buckets.allocator = alloc
	defer {
		if status != .Ok || group_dups {
			release(h, obj)
		}
		for &bk in buckets {
			release(h, bk.key)
			release(h, bk.arr)
		}
		delete(buckets)
	}
	if group_dups && n > 0 && reserve(&buckets, min(n, 64)) != nil {
		return NULL, fail_memory(h)
	}
	cur := cursor_open(h, collection) or_return
	defer cursor_close(&cur)
	for {
		k, row, more := cursor_next(h, &cur) or_return
		release(h, k)
		if !more {
			break
		}
		key, has_key, ks := extract_join_key(h, extractor, ctx, row)
		if ks != .Ok {
			release(h, row)
			release(h, key)
			return NULL, ks
		}
		matchable, ms := join_key_matchable(h, key)
		if ms != .Ok || !has_key {
			release(h, row)
			release(h, key)
			if ms != .Ok {
				return NULL, ms
			}
			continue
		}
		if !matchable {
			release(h, key)
			key = NULL
		}
		kstr, kstatus := canonical_index_key(h, key)
		release(h, key)
		if kstatus != .Ok || kstr.kind == .Absent {
			release(h, row)
			if kstatus != .Ok {
				return NULL, kstatus
			}
			continue
		}
		if !group_dups {
			object_put(h, &obj, kstr, row) or_return
			continue
		}
		existing, es := member(h, obj, text_of(kstr))
		if es != .Ok {
			release(h, kstr)
			release(h, row)
			return NULL, es
		}
		if existing.kind == .Absent {
			bucket, bs := make_array(h, 1)
			if bs != .Ok {
				release(h, kstr)
				release(h, row)
				return NULL, bs
			}
			if ps := append_owned(h, &bucket, row); ps != .Ok {
				release(h, bucket)
				release(h, kstr)
				return NULL, ps
			}
			gi := i64(len(buckets))
			if _, aerr := append(&buckets, Group_Bucket{key = kstr, arr = bucket}); aerr != nil {
				release(h, bucket)
				release(h, kstr)
				return NULL, fail_memory(h)
			}
			object_put(h, &obj, retain(kstr), int_value(gi)) or_return
		} else {
			release(h, kstr)
			append_owned(h, &buckets[int(existing.i)].arr, row) or_return
		}
	}
	if !group_dups {
		return obj, .Ok
	}
	release(h, obj)
	obj = ABSENT
	out := make_object(h, len(buckets)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	for &bk in buckets {
		bk_key, bk_arr := bk.key, bk.arr
		bk = {}
		object_put(h, &out, bk_key, bk_arr) or_return
	}
	return out, .Ok
}

// Convenience lookup-object builder keyed by object member `key_field`.
@(require_results)
index_by_field :: proc(h: ^Heap, collection: Value, key_field: string, group_dups := false) -> (Value, Status) {
	ctx := Field_Key_Ctx{field = key_field}
	return index_by(h, collection, index_field_extractor, &ctx, group_dups)
}

// Converts a scalar/value join key to canonical string form without touching `context.temp_allocator`,
// ensuring numeric equivalence (`1` and `1.0` both format to `"1"`), sorted keys on compound objects,
// and distinct markers for `+Inf`/`-Inf`. The result is an object member name, as jq's `INDEX` takes `tostring`, so
// `"1"` and `1`, `"null"` and `null`, `"Infinity"` and `+Inf` share one key, unlike `Hash_Index`, which keeps types apart.
@(require_results)
canonical_index_key :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	switch type_of(v) {
	case .Absent:
		return ABSENT, .Ok
	case .Null:
		return text_borrowed("null"), .Ok
	case .False:
		return text_borrowed("false"), .Ok
	case .True:
		return text_borrowed("true"), .Ok
	case .String:
		return text_value(h, text_of(v))
	case .Bytes:
		return encode_base(h, string(bytes_of(v)), .Base64, true)
	case .Number:
		num := number_of(h, v) or_return
		defer release(h, num)
		if num.kind == .Double {
			if math.is_nan(num.f) {
				return ABSENT, .Ok
			}
			if math.is_inf(num.f, 1) {
				return text_borrowed("Infinity"), .Ok
			}
			if math.is_inf(num.f, -1) {
				return text_borrowed("-Infinity"), .Ok
			}
		}
		if iv, is_int := as_i64(num); is_int {
			buf: [32]u8
			return text_value(h, strconv.write_int(buf[:], iv, 10))
		}
		return format_json_owned(h, num)
	case .Array, .Object:
		return format_json_owned(h, v)
	}
	return ABSENT, .Ok
}

// ---- Private helpers

@(private = "file")
Field_Key_Ctx :: struct {
	field: string,
}

@(private = "file")
field_key_extractor :: proc(ctx: rawptr, h: ^Heap, row: Value) -> (Value, bool, Status) {
	return extract_object_field(h, row, (^Field_Key_Ctx)(ctx).field)
}

// The key of `row` for `index_by_field`: a missing member or a null row is null, and a row of another type is refused.
@(private = "file")
index_field_extractor :: proc(ctx: rawptr, h: ^Heap, row: Value) -> (key: Value, ok: bool, status: Status) {
	#partial switch type_of(row) {
	case .Object:
		v := member(h, row, (^Field_Key_Ctx)(ctx).field) or_return
		return NULL if v.kind == .Absent else v, true, .Ok
	case .Null, .Absent:
		return NULL, true, .Ok
	}
	return ABSENT, false, fail(h, .Types, .Index, row, text_borrowed((^Field_Key_Ctx)(ctx).field))
}

@(private = "file")
extract_object_field :: proc(h: ^Heap, row: Value, field: string) -> (res: Value, ok: bool, status: Status) {
	if type_of(row) != .Object {
		return ABSENT, false, .Ok
	}
	v := member(h, row, field) or_return
	return v, v.kind != .Absent, .Ok
}

@(private = "file")
extract_join_key :: proc(h: ^Heap, extractor: Key_Extractor, ctx: rawptr, row: Value) -> (Value, bool, Status) {
	if extractor != nil {
		return extractor(ctx, h, row)
	}
	return retain(row), true, .Ok
}

@(private = "file")
format_json_owned :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	buf := make([dynamic]u8, 0, 32, heap_allocator(h))
	if buf == nil {
		return ABSENT, fail_memory(h)
	}
	defer delete(buf)
	write_json(h, &buf, v, {sort_keys = true}) or_return
	return text_value(h, string(buf[:]))
}

@(private = "file")
join_key_matchable :: proc(h: ^Heap, v: Value) -> (ok: bool, status: Status) {
	if v.kind == .Absent {
		return false, .Ok
	}
	if type_of(v) != .Number || v.kind == .Int || v.kind == .Big {
		return true, .Ok
	}
	if v.kind == .Double {
		return !math.is_nan(v.f), .Ok
	}
	if h != nil {
		num := number_of(h, v) or_return
		defer release(h, num)
		return !(num.kind == .Double && math.is_nan(num.f)), .Ok
	}
	return !math.is_nan(as_f64(v)), .Ok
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
	kh := hash(probe_h, key) or_return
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
		if idx.groups[cand].hash == kh && (equal(probe_h, idx.groups[cand].key, key) or_return) {
			return cand, true, .Ok
		}
	}
}

@(private = "file")
stage_row_plain :: proc(idx: ^Hash_Index, row: Value) -> (row_idx: i32, status: Status) {
	row_idx = i32(len(idx.rows))
	if _, err := append(&idx.rows, ABSENT); err != nil {
		return 0, fail_memory(idx.h)
	}
	if _, err := append(&idx.next, i32(-1)); err != nil {
		pop(&idx.rows)
		return 0, fail_memory(idx.h)
	}
	idx.rows[row_idx] = retain(row)
	return row_idx, .Ok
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
stage_row :: proc(idx: ^Hash_Index, ex: ^Hash_Index_Extra, row: Value, ordinal: u32) -> (row_idx: i32, status: Status) {
	row_idx = i32(len(idx.rows))
	if _, err := append(&idx.rows, ABSENT); err != nil {
		return 0, fail_memory(idx.h)
	}
	if _, err := append(&ex.ordinals, ordinal); err != nil {
		pop(&idx.rows)
		return 0, fail_memory(idx.h)
	}
	if _, err := append(&idx.next, i32(-1)); err != nil {
		pop(&idx.rows)
		pop(&ex.ordinals)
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
				cur: i32
				if has_ord {
					cur = stage_row(idx, ex, idx.packed[g.lo + j], ex.packed_indices[g.lo + j]) or_return
				} else {
					cur = stage_row_plain(idx, idx.packed[g.lo + j]) or_return
				}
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
// zero writes to any refcount or block header.
@(private = "file")
freeze_key_value :: proc(h: ^Heap, v: Value, owned: ^[dynamic]Value, depth, limit: int) -> (out: Value, status: Status) {
	if depth > limit {
		return ABSENT, fail(h, .Depth, .Compare)
	}
	switch type_of(v) {
	case .Absent:
		return ABSENT, .Ok
	case .Null:
		return NULL, .Ok
	case .False:
		return FALSE, .Ok
	case .True:
		return TRUE, .Ok
	case .Number:
		if v.kind == .Int || v.kind == .Double {
			return v, .Ok
		}
		num := number_of(h, v) or_return
		if num.kind == .Int || num.kind == .Double {
			return num, .Ok
		}
		if _, err := append(owned, num); err != nil {
			release(h, num)
			return ABSENT, fail_memory(h)
		}
		u := num
		u.held = false
		return u, .Ok
	case .String:
		sv := text_value(h, text_of(v)) or_return
		if sv.held {
			if _, err := append(owned, sv); err != nil {
				release(h, sv)
				return ABSENT, fail_memory(h)
			}
			sv.held = false
		}
		return sv, .Ok
	case .Bytes:
		bv := bytes_value(h, bytes_of(v)) or_return
		if bv.held {
			if _, err := append(owned, bv); err != nil {
				release(h, bv)
				return ABSENT, fail_memory(h)
			}
			bv.held = false
		}
		return bv, .Ok
	case .Array:
		n := length_of(h, v)
		arr := make_array(h, n) or_return
		defer if status != .Ok {
			release(h, arr)
		}
		cur := cursor_open(h, v) or_return
		defer cursor_close(&cur)
		for {
			k, elem, more := cursor_next(h, &cur) or_return
			release(h, k)
			if !more {
				break
			}
			fe, fst := freeze_key_value(h, elem, owned, depth + 1, limit)
			release(h, elem)
			if fst != .Ok {
				return ABSENT, fst
			}
			append_owned(h, &arr, fe) or_return
		}
		if _, err := append(owned, arr); err != nil {
			return ABSENT, fail_memory(h)
		}
		u := arr
		u.held = false
		return u, .Ok
	case .Object:
		n := length_of(h, v)
		obj := make_object(h, n) or_return
		defer if status != .Ok {
			release(h, obj)
		}
		cur := cursor_open(h, v) or_return
		defer cursor_close(&cur)
		for {
			k, val, more := cursor_next(h, &cur) or_return
			if !more {
				release(h, k)
				break
			}
			fk, kst := freeze_key_value(h, k, owned, depth + 1, limit)
			release(h, k)
			if kst != .Ok {
				release(h, val)
				return ABSENT, kst
			}
			fv, vst := freeze_key_value(h, val, owned, depth + 1, limit)
			release(h, val)
			if vst != .Ok {
				return ABSENT, vst
			}
			object_put(h, &obj, fk, fv) or_return
		}
		if _, err := append(owned, obj); err != nil {
			return ABSENT, fail_memory(h)
		}
		u := obj
		u.held = false
		return u, .Ok
	}
	return NULL, .Ok
}
