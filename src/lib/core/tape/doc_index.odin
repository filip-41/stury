package tape

import "base:intrinsics"
import "base:runtime"

// Lazy container index (`Doc_Index`), indexed member lookup, and exact allocation helpers.

// Lazy per-document acceleration index built on demand by readers:
// - element offset arrays for wide arrays (`INDEX_ELEMENTS`+)
// - distinct-key hash tables for wide objects (`SMALL_OBJECT`+)
// - per-object duplicate-key bitsets (`examined` / `repeats`)
// - lazy line-checkpoint table (`lines`) for `node_place`
// Allocation failures degrade cleanly to linear walks. Zero-initialized with `allocator` set; free with `destroy_index`.
// Bound to one `Document` until `destroy_index`. One reader at a time: every lookup may write it.
// Threads that share a `Document` each keep their own `Doc_Index`.
// Grouped into four 64-byte cache lines on 64-bit: `index_entry` (0), bitsets/allocator/group cache (64), `lines` (128), `seed` (192).
Doc_Index :: struct {
	last_node:  Node_Index, // 1-slot MRU cache of the last looked-up container node
	last_entry: u32, // 1-based index into `entries`, 0 when empty
	entries:    [dynamic]Index_Entry,
	table:      []u32, // open-addressing map from node hash to 1-based `entries` index (0 = empty, <= 50% load)
	examined:   []u64, // 1 bit per node: set once a whole object's keys have been checked for duplicates
	repeats:    []u64, // 1 bit per node: set when an examined object has duplicate or clashing keys
	allocator:  runtime.Allocator,
	// The grouped array `element_key` last resolved: its key, the last element read, the next element, and its end.
	group_key:  Node_Index,
	group_at:   Node_Index,
	group_next: Node_Index,
	group_end:  Node_Index,
	lines:      Line_Index, // lazy block-checkpoint line table and cursor for `node_place`
	seed:       u64,        // keyed hash seed (`0` = deterministic default)
}

when size_of(rawptr) == 8 {
	#assert(size_of(Doc_Index) == 200 && offset_of(Doc_Index, lines) == 128)
}

// Per-container tables stored in a `Doc_Index` (either an array's element table or an object's distinct-key table).
// Each table owns its own allocation so `Children` cursors remain valid when `Doc_Index.entries` grows.
// Sized to 64 bytes (one cache line) so `&x.entries[i]` lowers to a shift instead of a multiply.
@(private = "file")
Index_Entry :: struct {
	members:   []Distinct_Member,
	slots:     []Key_Slot,
	using _: struct #raw_union {
		elements:  []Node_Index,
		kept:      []Kept_Child, // for a partial array, kept direct children sorted by index
		hash_init: u64,          // for an object (`block_len > 0`), pre-XORed `text_hash_init(seed)`
	},
	block_len: int, // total byte length of the combined `slots` + `members` allocation when > 0
	node:      Node_Index,
	// True if two distinct keys of different kinds decode to the same text (e.g. YAML `1` vs `"1"`),
	// preventing hash lookup by name alone because `.First`/`.Last` must compare across both kinds.
	clash:     bool,
	is_kept:   bool,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Index_Entry) == 64)
}

// The fewest elements a read passes in an array before the index lists its elements.
@(private)
INDEX_ELEMENTS :: 16

// Frees what the readers listed in `x` and leaves it zero. An object entry's `slots` and `members` share one block,
// freed whole.
destroy_index :: proc(x: ^Doc_Index) {
	if x == nil {
		return
	}
	for e in x.entries {
		if e.block_len > 0 {
			runtime.mem_free_with_size(raw_data(e.slots), e.block_len, x.allocator)
		} else if e.is_kept {
			delete(e.kept, x.allocator)
		} else {
			delete(e.elements, x.allocator)
		}
	}
	delete(x.entries)
	delete(x.table, x.allocator)
	if x.examined != nil {
		delete(raw_data(x.examined)[:2 * len(x.examined)], x.allocator)
	}
	destroy_line_index(&x.lines)
	x^ = {}
}

// Whether the index found the whole object at `at` holding each key once, without examining an object it did not.
// Invariant: `uint(at) < uint(len(r.doc.nodes))` and `r.index` belongs to `r.doc`.
@(private, require_results)
keys_known_once :: #force_inline proc "contextless" (r: Reader, at: Node_Index) -> bool #no_bounds_check {
	x := r.index
	return x != nil && x.examined != nil && x.examined[at / 64] & (1 << uint(at % 64)) != 0 && x.repeats[at / 64] & (1 << uint(at % 64)) == 0
}

// Whether the whole object at `at` holds each key once, which the index examines once and keeps. False with no index,
// and when the index cannot keep its verdict, which leaves the readers comparing keys.
// Invariant: `uint(at) < uint(len(r.doc.nodes))` and `r.index` belongs to `r.doc`.
@(private, require_results)
keys_once :: proc(r: Reader, at: Node_Index) -> bool #no_bounds_check {
	x := r.index
	node := r.doc.nodes[at]
	assert_contextless(node.kind == .Object && node.spelling & CONTAINER_PARTIAL == 0, "keys_once of a partial object or no object")
	if x == nil {
		return false
	}
	if x.examined != nil && x.examined[at / 64] & (1 << uint(at % 64)) != 0 {
		return x.repeats[at / 64] & (1 << uint(at % 64)) == 0
	}
	if count := child_count(r.doc, at, node); count > SMALL_OBJECT {
		e := object_entry(r, at, count)
		return e != nil && len(e.members) == count && !e.clash
	}
	repeats := small_repeats(r.doc, at)
	return index_mark(r, at, repeats) && !repeats
}

// The elements of the whole array at `at` of `count` elements, listed in the reader's index the first time, nil when
// the index cannot hold them. Invariant: `r.index != nil` and `at` is a valid array of `count` elements starting at `first`.
@(private, require_results)
array_entry :: proc(r: Reader, at, first: Node_Index, count: int) -> ^Index_Entry #no_bounds_check {
	x := r.index
	if e := index_entry(x, at); e != nil {
		return e
	}
	elements, err := alloc_slice(Node_Index, count, x.allocator, zero = false)
	if err != nil {
		return nil
	}
	nodes := raw_data(r.doc.nodes)
	for k, j := first, 0; j < count; j += 1 {
		elements[j] = k
		n := nodes[k]
		k += Node_Index(n.n) if n.kind > .Plain else 1
	}
	if added := index_add(x, {node = at, elements = elements}); added != nil {
		return added
	}
	delete(elements, x.allocator)
	return nil
}

// The kept direct children of the partial array at `at`, listed in the reader's index the first time, nil when the
// index cannot hold them. Invariant: `r.index != nil` and `at` is a valid partial array in `r.doc`.
@(private, require_results)
partial_array_entry :: proc(r: Reader, at: Node_Index, node: Node) -> ^Index_Entry #no_bounds_check {
	x := r.index
	if e := index_entry(x, at); e != nil {
		return e
	}
	doc := r.doc
	end := at + Node_Index(node.n)
	start := kept_from(doc.partial, at)
	// First pass counts direct children kept in `at` so the index allocates exact capacity.
	c := Children{container = at, next = at + 1, kept = start}
	n := 0
	for ; c.next < end; c.next = node_after(doc, c.next) {
		if _, has := kept_place(doc.partial, &c); has {
			n += 1
		}
	}
	kept: []Kept_Child
	if n > 0 {
		err: runtime.Allocator_Error
		kept, err = alloc_slice(Kept_Child, n, x.allocator, zero = false)
		if err != nil {
			return nil
		}
		c = Children{container = at, next = at + 1, kept = start}
		j := 0
		for ; c.next < end; c.next = node_after(doc, c.next) {
			if place, has := kept_place(doc.partial, &c); has {
				kept[j] = {node = c.next, index = place}
				j += 1
			}
		}
	}
	if added := index_add(x, {node = at, kept = kept, is_kept = true}); added != nil {
		return added
	}
	delete(kept, x.allocator)
	return nil
}

// The distinct keys of the whole object at `at` of `count` members and their table, listed in the reader's index the
// first time, nil when the index cannot hold them. `slots` and `members` share one allocation whose `slots` prefix is
// zeroed and whose `members` tail is written by `distinct_keys`. Invariant: `r.index != nil`.
@(private, require_results)
object_entry :: proc(r: Reader, at: Node_Index, count: int) -> ^Index_Entry #no_bounds_check {
	x := r.index
	if e := index_entry(x, at); e != nil {
		return e
	}
	if count < 0 {
		return nil
	}
	slot_n := table_size(count)
	if slot_n == 0 {
		return nil
	}
	#assert(align_of(Key_Slot) >= align_of(Distinct_Member) && size_of(Key_Slot) % align_of(Distinct_Member) == 0)
	slots_bytes := slot_n * size_of(Key_Slot)
	if count > (max(int) - slots_bytes) / size_of(Distinct_Member) {
		return nil
	}
	total := slots_bytes + count * size_of(Distinct_Member)
	raw, err := alloc_exact(total, align_of(Key_Slot), x.allocator)
	if err != nil {
		return nil
	}
	base := raw_data(raw)
	intrinsics.mem_zero(base, slots_bytes)
	slots := ([^]Key_Slot)(base)[:slot_n]
	members := ([^]Distinct_Member)(base[slots_bytes:])[:count]
	n, clash := distinct_keys(r.doc, at, members, slots, true, x.seed)
	entry := Index_Entry {
		node      = at,
		members   = members[:n],
		slots     = slots,
		hash_init = text_hash_init(x.seed),
		block_len = total,
		clash     = clash,
	}
	if index_mark(r, at, n < count || clash) {
		if added := index_add(x, entry); added != nil {
			return added
		}
	}
	runtime.mem_free_with_size(base, total, x.allocator)
	return nil
}

// The member `name` of the indexed object `e` under `dups`. Fast leaf path for unescaped `.String`/`.Plain` keys of at
// most 16 bytes on non-`.Held` documents; rare cases tail-call `index_member_slow`.
// Invariant: `e` is an object entry with non-empty power-of-two `e.slots` at <= 50% load.
@(private, require_results)
index_member :: #force_inline proc "contextless" (doc: ^Document, e: ^Index_Entry, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	if intrinsics.expect(.Held in doc.flags || len(name) > 16, false) {
		return index_member_slow(doc, e, name, dups)
	}
	slots := raw_data(e.slots)
	members := raw_data(e.members)
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	name_len := len(name)
	name_p := raw_data(name)
	h := text_hash_short_init(name_p, name_len, e.hash_init)
	mask := u32(len(e.slots) - 1)
	for i := h & mask; ; i = (i + 1) & mask {
		s := slots[i]
		if s.entry == 0 {
			return NO_NODE, .Missing
		}
		if s.hash == h {
			m := members[s.entry - 1]
			kp := &nodes[m.key]
			key_n, plain := plain_key_len(kp)
			if intrinsics.expect(!plain, false) {
				return index_member_slow(doc, e, name, dups)
			}
			if int(key_n) == name_len && raw_key_eq_short(src[kp.lo:], name_p, name_len) {
				if intrinsics.expect(m.first == m.last, true) {
					return m.first, .Found
				}
				return m.first if read_dups(doc.format, dups) != .Last else m.last, .Found
			}
		}
	}
}

@(private = "file", cold, require_results)
index_member_slow :: #force_no_inline proc "contextless" (doc: ^Document, e: ^Index_Entry, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	slots, members := e.slots, e.members
	h := text_hash_with_init(transmute([]u8)name, e.hash_init)
	mask := u32(len(slots) - 1)
	policy := read_dups(doc.format, dups)
	for i := h & mask; ; i = (i + 1) & mask {
		s := slots[i]
		if s.entry == 0 {
			return NO_NODE, .Missing
		}
		if s.hash == h {
			m := members[s.entry - 1]
			if doc_names(doc, doc.nodes[m.key], name) {
				return m.first if policy != .Last else m.last, .Found
			}
		}
	}
}

// Keeps in the reader's index whether the whole object at `at` repeats a key, false when memory is refused.
// Invariant: `r.index != nil`, `uint(at) < uint(len(r.doc.nodes))`, and `r.index` belongs to `r.doc`.
@(private = "file", require_results)
index_mark :: proc(r: Reader, at: Node_Index, repeats: bool) -> bool #no_bounds_check {
	x := r.index
	if x.examined == nil {
		words := int((uint(len(r.doc.nodes)) + 63) >> 6)
		bits, err := alloc_slice(u64, 2 * words, x.allocator)
		if err != nil {
			return false
		}
		x.examined, x.repeats = bits[:words], bits[words:]
	}
	x.examined[at / 64] |= 1 << uint(at % 64)
	if repeats {
		x.repeats[at / 64] |= 1 << uint(at % 64)
	}
	return true
}

// The entry of the container at `at` in `x`, nil for one it lists no table of. Invariant: `x != nil`.
@(private, require_results)
index_entry :: #force_inline proc "contextless" (x: ^Doc_Index, at: Node_Index) -> ^Index_Entry #no_bounds_check {
	if intrinsics.expect(x.last_entry != 0 && x.last_node == at, true) {
		return &x.entries[x.last_entry - 1]
	}
	if len(x.table) == 0 {
		return nil
	}
	mask := u32(len(x.table) - 1)
	for h := node_hash(at, x.seed) & mask; ; h = (h + 1) & mask {
		e := x.table[h]
		if e == 0 {
			return nil
		}
		if entry := &x.entries[e - 1]; entry.node == at {
			x.last_node, x.last_entry = at, e
			return entry
		}
	}
}

// Adds `e` to `x`, returning its entry pointer or nil when memory is refused.
// Allocates `x.table` lazily on the second entry; a single-entry index resolves directly via the 1-slot MRU cache.
// Invariant: `x != nil`.
@(private = "file", require_results)
index_add :: proc(x: ^Doc_Index, e: Index_Entry) -> ^Index_Entry #no_bounds_check {
	if x.allocator.procedure == nil {
		return nil
	}
	// `node_hash` and `mask` are 32-bit, capping `x.table` at 2^32 slots (<= 50% load -> 2^31 entries).
	if u64(len(x.entries)) + 1 > u64(1) << 31 {
		return nil
	}
	if len(x.entries) > 0 && 2 * (u64(len(x.entries)) + 1) > u64(len(x.table)) {
		want := max(u64(16), 2 * u64(len(x.table)))
		if want > u64(1) << 32 || want > u64(max(int) / size_of(u32)) {
			return nil
		}
		table, err := alloc_slice(u32, int(want), x.allocator)
		if err != nil {
			return nil
		}
		mask := u32(len(table) - 1)
		for i in 0 ..< len(x.entries) {
			h := node_hash(x.entries[i].node, x.seed) & mask
			for table[h] != 0 {
				h = (h + 1) & mask
			}
			table[h] = u32(i) + 1
		}
		delete(x.table, x.allocator)
		x.table = table
	}
	if x.entries.allocator.procedure == nil {
		x.entries.allocator = x.allocator
	}
	if n, err := append(&x.entries, e); err != nil || n == 0 {
		return nil
	}
	if len(x.table) > 0 {
		mask := u32(len(x.table) - 1)
		h := node_hash(e.node, x.seed) & mask
		for x.table[h] != 0 {
			h = (h + 1) & mask
		}
		x.table[h] = u32(len(x.entries))
	}
	x.last_node, x.last_entry = e.node, u32(len(x.entries))
	return &x.entries[len(x.entries) - 1]
}

@(private = "file", require_results)
node_hash :: #force_inline proc "contextless" (at: Node_Index, seed: u64) -> u32 {
	return u32(((u64(at) ~ seed) * 0x9E3779B97F4A7C15) >> 32)
}

// Allocates at least `size` bytes aligned to `align`, zeroed when `zero`, treating a nil or short block as `.Out_Of_Memory`.
@(require_results)
alloc_exact :: #force_inline proc(size, align: int, allocator: runtime.Allocator, zero := false) -> ([]u8, runtime.Allocator_Error) {
	if size < 0 {
		return nil, .Invalid_Argument
	}
	raw: []u8
	err: runtime.Allocator_Error
	if zero {
		raw, err = runtime.mem_alloc(size, align, allocator)
	} else {
		raw, err = runtime.mem_alloc_non_zeroed(size, align, allocator)
	}
	if err != nil || len(raw) < size || size > 0 && raw_data(raw) == nil {
		runtime.mem_free_bytes(raw, allocator)
		return nil, err if err != nil else .Out_Of_Memory
	}
	return raw, nil
}

// Allocates a slice of `n` elements of `T` in `allocator` (zeroed when `zero`), treating a nil or short allocation as `.Out_Of_Memory`.
@(require_results)
alloc_slice :: proc($T: typeid, n: int, allocator: runtime.Allocator, zero := true) -> ([]T, runtime.Allocator_Error) {
	if n < 0 {
		return nil, .Invalid_Argument
	}
	if n == 0 {
		return nil, nil
	}
	when size_of(T) > 0 {
		if n > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	raw, err := alloc_exact(n * size_of(T), align_of(T), allocator, zero = zero)
	if err != nil {
		return nil, err
	}
	return ([^]T)(raw_data(raw))[:n], nil
}

// Allocates (`old == nil`) or resizes (`old != nil`) an uninitialized buffer of `elem_size`-byte entries from
// `old_len` to `want`, backing off on `.Out_Of_Memory` (first to `mid` when `mid > need && want > mid`, then halving)
// down to `need`. On a short allocation with `old == nil`, frees the partial block and returns `.Out_Of_Memory`.
// On a short resize with `old != nil`, keeps the block unfreed and returns `(raw, len(raw) / elem_size, .Out_Of_Memory)`.
@(cold)
alloc_backoff :: proc(old: rawptr, old_len, want, need, elem_size, align: int, allocator: runtime.Allocator, mid := 0) -> (raw: []u8, got: int, err: runtime.Allocator_Error) {
	if elem_size <= 0 || want < 0 || old_len < 0 || need < 0 {
		return nil, 0, .Invalid_Argument
	}
	max_elems := max(int) / elem_size
	if want > max_elems || need > max_elems || (old != nil && old_len > max_elems) {
		return nil, 0, .Out_Of_Memory
	}
	want := want
	for {
		if old != nil {
			raw, err = runtime.non_zero_mem_resize(old, old_len * elem_size, want * elem_size, align, allocator)
		} else {
			raw, err = runtime.mem_alloc_non_zeroed(want * elem_size, align, allocator)
		}
		if err != .Out_Of_Memory || want <= need {
			want_bytes := want * elem_size
			if err == nil && (len(raw) < want_bytes || (want_bytes > 0 && raw_data(raw) == nil)) {
				if old == nil {
					runtime.mem_free_bytes(raw, allocator)
					return nil, 0, .Out_Of_Memory
				}
				return raw, len(raw) / elem_size, .Out_Of_Memory
			}
			if err != nil {
				return raw, len(raw) / elem_size if old != nil && len(raw) > 0 else 0, err
			}
			return raw, want, nil
		}
		want = mid if mid > need && want > mid else need + (want - need) / 2
	}
}

// Appends `elem` to `arr`, returning `.Out_Of_Memory` when a nil/failing allocator leaves `arr` unchanged.
@(require_results)
try_append :: #force_inline proc(arr: ^[dynamic]$T, elem: T) -> runtime.Allocator_Error {
	n, err := append(arr, elem)
	return err if err != nil else (.Out_Of_Memory if n == 0 else nil)
}
