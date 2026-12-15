package tape

import "base:intrinsics"
import "base:runtime"

// Container length and child iteration over whole, partial and tabular containers.

@(private = "file")
Child_Fast :: enum u8 {
	Slow = 0,    // zero-initialized cursor, partial, tabular, named, or duplicate-key object
	Array,       // whole non-partial array with cached `end`
	Object,      // whole non-tabular, non-named source-order object (unique keys or opened with `.Group`)
	Object_Flat, // whole source-order object whose every value is a 1-node scalar (or empty container)
}

@(private = "file")
object_fast :: #force_inline proc "contextless" (node: Node) -> Child_Fast {
	// Whole non-tabular objects hold >= 2 nodes per member, so `node.n == 1 + 2 * (spelling & MAX_CHILDREN)`
	// holds iff every member's value is 1 node (`count == MAX_CHILDREN` has `node.n >= 16383`; `> MAX_CHILDREN` >= 16385).
	return .Object_Flat if node.n == 1 + 2 * u32(node.spelling & MAX_CHILDREN) else .Object
}

// Cursor over a container's children, initialized by `children`/`named`, stepped by `next_child`, and freed by `destroy_children`.
// `container`, `next`, `end`, and `place` are separated so LLVM emits matched 32-bit loads/stores rather than paired
// 64-bit stores that trigger partial store-forwarding stalls on ARM64.
Children :: struct {
	container: Node_Index,
	fast:      Child_Fast,
	once:      bool, // true when object keys yield directly in source order (unique keys or opened with `.Group`)
	owned:     bool,
	named:     bool,
	next:      Node_Index, // next member key or array element
	keys_n:    u32, // for a tabular row, header column count (0 for non-tabular containers)
	end:       Node_Index, // one past the container's subtree when `fast != .Slow`
	room_len:  u32, // allocated slice capacity backing `members` when `owned`, freed whole by `destroy_children`
	place:     u32, // next element index, or next entry index in `members`
	using _: struct #raw_union {
		kept:     u32,  // in a partial array, cursor into `Partial.kept`
		keys_lo:  u32,  // for a tabular row, its table's `Table.keys_lo`
		expanded: bool, // with non-tabular `named`, target name uses expanded `{uri}local` namespace matching
	},
	using _: struct #raw_union {
		// Distinct keys in source order for a wide object that may repeat keys, or nil.
		members: []Distinct_Member,
		name:    string, // with `named`, key name being matched
	},
	allocator: runtime.Allocator, // allocator owning `members` when `owned` is true
}

when size_of(int) == 8 {
	#assert(size_of(Children) == 64)
} else {
	#assert(size_of(Children) == 48)
}
#assert(
	offset_of(Children, container) == 0 &&
	offset_of(Children, next) == 8 &&
	offset_of(Children, end) == 16 &&
	offset_of(Children, place) == 24,
)

// Returns the length of container `at` (array elements or distinct object keys), 0 for null, and `.Wrong_Kind` for
// other scalars. Unindexed wide objects that may repeat keys use a temporary hash table (on stack up to `WIDE_ROOM`,
// otherwise in `allocator` and freed before returning).
@(require_results)
length :: proc(r: Reader, at: Node_Index, allocator: runtime.Allocator) -> (n: int, p: Presence, err: runtime.Allocator_Error) #no_bounds_check {
	doc := r.doc
	if uint(at) >= uint(len(doc.nodes)) {
		return 0, .Missing, nil
	}
	node := doc.nodes[at]
	#partial switch node.kind {
	case .Null:
		return 0, .Found, nil
	case .Array, .Object:
	case:
		return 0, .Wrong_Kind, nil
	}
	count := child_count(doc, at, node)
	if count < 0 {
		return 0, .Not_Loaded, nil
	}
	if node.kind == .Array || count <= 1 {
		return count, .Found, nil
	}
	if t, row := row_of(doc, at); row {
		return row_length(doc, t, at), .Found, nil
	}
	// A member a partial object did not keep may repeat a key.
	if node.spelling & CONTAINER_PARTIAL != 0 {
		return 0, .Not_Loaded, nil
	}
	if count <= SMALL_OBJECT {
		if r.index != nil && keys_once(r, at) {
			return count, .Found, nil
		}
		c := Children{container = at, next = at + 1}
		for {
			if _, _, p = next_key(doc, &c, at + Node_Index(node.n), .First); p == .Missing {
				return int(c.place), .Found, nil
			}
		}
	}
	if r.index != nil {
		if e := object_entry(r, at, count); e != nil {
			return len(e.members), .Found, nil
		}
	}
	room: [WIDE_ROOM]Key_Slot = ---
	slots, kerr := key_table(count, room[:], allocator)
	if kerr != nil {
		return 0, .Missing, kerr
	}
	defer if len(slots) > len(room) {
		delete(slots, allocator)
	}
	keys, _ := distinct_keys(doc, at, nil, slots, false, r.index.seed if r.index != nil else 0)
	return keys, .Found, nil
}

// Opens a cursor over the children of container `at`, stepped by `next_child` and released by `destroy_children`.
// Returns `.Wrong_Kind` for scalars (including null) and `.Not_Loaded` for partial objects.
// For unindexed objects with duplicate keys, allocates a distinct-key table in `allocator` held until `destroy_children`;
// passing `dups = .Group` locks the cursor to source-order iteration regardless of the `dups` later passed to `next_child`.
@(require_results)
children :: #force_inline proc(r: Reader, at: Node_Index, allocator: runtime.Allocator, dups := Duplicates.Default) -> (c: Children, p: Presence, err: runtime.Allocator_Error) #no_bounds_check {
	doc := r.doc
	if intrinsics.expect(uint(at) < uint(len(doc.nodes)), true) {
		node := doc.nodes[at]
		if intrinsics.expect(doc.ext == nil && node.spelling & CONTAINER_PARTIAL == 0, true) {
			if node.kind == .Array {
				c.container = at
				c.next = at + 1
				c.end = at + Node_Index(node.n)
				c.fast = .Array
				return c, .Found, nil
			}
			if node.kind == .Object {
				if dups == .Group || keys_known_once(r, at) || (r.index == nil && int(node.spelling & MAX_CHILDREN) <= 1) {
					c.container = at
					c.next = at + 1
					c.end = at + Node_Index(node.n)
					c.once = true
					c.fast = object_fast(node)
					return c, .Found, nil
				}
				if r.index == nil && int(node.spelling & MAX_CHILDREN) <= SMALL_OBJECT {
					count := int(node.spelling & MAX_CHILDREN)
					flat := node.n == 1 + 2 * u32(count)
					once := !small_repeats_flat(doc, at, count) if flat else !small_repeats_nested(doc, at)
					c.container = at
					c.next = at + 1
					c.end = at + Node_Index(node.n)
					c.once = once
					c.fast = (.Object_Flat if flat else .Object) if once else .Slow
					return c, .Found, nil
				}
			}
		}
	}
	return children_slow(r, at, allocator, dups)
}

@(private = "file", cold, require_results)
children_slow :: #force_no_inline proc(r: Reader, at: Node_Index, allocator: runtime.Allocator, dups: Duplicates) -> (c: Children, p: Presence, err: runtime.Allocator_Error) #no_bounds_check {
	doc := r.doc
	if uint(at) >= uint(len(doc.nodes)) {
		return {}, .Missing, nil
	}
	node := doc.nodes[at]
	if node.kind < .Array {
		return {}, .Wrong_Kind, nil
	}
	partial := node.spelling & CONTAINER_PARTIAL != 0
	if node.kind == .Object && partial {
		return {}, .Not_Loaded, nil
	}
	end := at + Node_Index(node.n)
	c = Children{container = at, next = at + 1, end = end}
	if partial {
		c.kept = kept_from(doc.partial, at)
	}
	if node.kind != .Object {
		if t, table := table_of(doc, at); table {
			c.next = t.first_row
		}
		if !partial {
			c.fast = .Array
		}
		return c, .Found, nil
	}
	if t, row := row_of(doc, at); row {
		c.keys_lo, c.keys_n, c.once = t.keys_lo, t.keys_n, bool(t.unique_keys)
		return c, .Found, nil
	}
	if dups == .Group {
		c.once = true
		c.fast = object_fast(node)
		return c, .Found, nil
	}
	count := child_count(doc, at, node)
	if count < 0 {
		return {}, .Not_Loaded, nil
	}
	if count <= SMALL_OBJECT {
		// With no index a small object's keys are compared once here, so a walk over it takes its members as written.
		c.once = (keys_known_once(r, at) || keys_once(r, at)) if r.index != nil else !small_repeats(doc, at)
		if c.once {
			c.fast = object_fast(node)
		}
		return c, .Found, nil
	}
	if r.index != nil {
		if e := object_entry(r, at, count); e != nil {
			if c.once = len(e.members) == count; !c.once {
				c.members = e.members
			} else {
				c.fast = object_fast(node)
			}
			return c, .Found, nil
		}
	}
	room: []Distinct_Member
	werr: runtime.Allocator_Error
	c.members, room, werr = wide_members(doc, at, count, allocator, r.index.seed if r.index != nil else 0)
	if werr != nil {
		return {}, .Missing, werr
	}
	c.room_len = u32(len(room))
	c.once, c.owned = c.members == nil, c.members != nil
	if c.owned {
		c.allocator = allocator
	}
	if c.once {
		c.fast = object_fast(node)
	}
	return c, .Found, nil
}

// Frees what `children` listed for `c` and leaves it zero. The members list is a prefix of its allocation, freed whole.
destroy_children :: #force_inline proc(c: ^Children) {
	if c != nil {
		if intrinsics.expect(c.fast != .Slow, true) {
			c.container = 0
			c.next = 0
			c.place = 0
			c.end = 0
			c.fast = .Slow
			c.once = false
			return
		}
		if intrinsics.expect(c.owned, false) {
			destroy_children_owned(c)
		}
		c^ = {}
	}
}

@(private = "file", cold)
destroy_children_owned :: #force_no_inline proc(c: ^Children) {
	if c.room_len > 0 {
		delete(raw_data(c.members)[:c.room_len], c.allocator)
	}
}

// Advances cursor `c` to the next array element or distinct object member under `dups` (yields every member in source
// order under `.Group` or a `named` cursor). Returns `key == NO_NODE` for array elements and tabular row cells (whose
// header token comes from `cell_key`), `.Missing` at the end, and `.Not_Loaded` for omitted slots in partial arrays.
@(require_results)
next_child :: #force_inline proc "contextless" (r: Reader, c: ^Children, dups := Duplicates.Default) -> (key, value: Node_Index, p: Presence) #no_bounds_check {
	if intrinsics.expect(c.fast != .Slow, true) {
		at := c.next
		if at >= c.end {
			return NO_NODE, NO_NODE, .Missing
		}
		if c.fast == .Array {
			v := raw_data(r.doc.nodes)[at]
			c.place += 1
			c.next = at + (Node_Index(v.n) if v.kind > .Plain else 1)
			return NO_NODE, at, .Found
		}
		val := at + 1
		if intrinsics.expect(c.fast == .Object_Flat, true) {
			c.next = at + 2
		} else {
			v := raw_data(r.doc.nodes)[val]
			if intrinsics.expect(v.kind > .Plain, false) {
				c.next = subtree_step(val, v.n)
			} else {
				c.next = val + 1
			}
		}
		c.place += 1
		return at, val, .Found
	}
	return next_child_slow(r.doc, c, dups)
}

// Out-of-line container stride so the `.Object` fast path keeps `v.kind > .Plain` as a predicted branch rather than
// a `csinc` data dependency on `nodes[val].n` across scalar-valued object members.
@(private = "file", cold)
subtree_step :: #force_no_inline proc "contextless" (at: Node_Index, n: u32) -> Node_Index {
	return at + Node_Index(n)
}

// Invariant: when `c.next != 0`, `c` was opened on `doc` (`c.container < len(doc.nodes)`).
@(private = "file", cold, require_results)
next_child_slow :: #force_no_inline proc "contextless" (doc: ^Document, c: ^Children, dups: Duplicates) -> (key, value: Node_Index, p: Presence) #no_bounds_check {
	if c.next == 0 {
		return NO_NODE, NO_NODE, .Missing
	}
	nodes := raw_data(doc.nodes)
	node := nodes[c.container]
	end := c.container + Node_Index(node.n)
	if node.kind == .Object {
		if intrinsics.expect(c.keys_n != 0, false) {
			return next_child_cell(doc, c, dups)
		}
		policy := read_dups(doc.format, dups)
		if intrinsics.expect(c.named || policy == .Group, false) {
			return next_child_named(doc, c, end)
		}
		if c.members == nil {
			return next_key(doc, c, end, policy)
		}
		if int(c.place) == len(c.members) {
			return NO_NODE, NO_NODE, .Missing
		}
		m := c.members[c.place]
		c.place += 1
		return m.key, m.first if policy != .Last else m.last, .Found
	}
	return next_child_partial_array(doc, node, c, end)
}

// Invariant: `c.container` is a valid tabular row node in `doc.nodes` with `c.keys_n` matching its table.
@(private = "file", cold, require_results)
next_child_cell :: #force_no_inline proc "contextless" (doc: ^Document, c: ^Children, dups: Duplicates) -> (Node_Index, Node_Index, Presence) #no_bounds_check {
	value, p := next_cell(doc, c, dups)
	return NO_NODE, value, p
}

// Invariant: `c.container` is a valid non-tabular object in `doc.nodes` and `end <= len(doc.nodes)`.
@(private = "file", cold, require_results)
next_child_named :: #force_no_inline proc "contextless" (doc: ^Document, c: ^Children, end: Node_Index) -> (key, value: Node_Index, p: Presence) #no_bounds_check {
	for c.next < end {
		key = c.next
		c.next = node_after(doc, key + 1)
		unknown := false
		if !c.named || key_at_names(doc, key, c.name, c.expanded, &unknown) {
			c.place += 1
			return key, key + 1, .Found
		}
		if unknown {
			return NO_NODE, NO_NODE, .Not_Loaded
		}
	}
	return NO_NODE, NO_NODE, .Missing
}

// Invariant: `c.container` is a valid partial array in `doc.nodes` and `end <= len(doc.nodes)`.
@(private = "file", cold, require_results)
next_child_partial_array :: #force_no_inline proc "contextless" (doc: ^Document, node: Node, c: ^Children, end: Node_Index) -> (key, value: Node_Index, p: Presence) #no_bounds_check {
	count := child_count(doc, c.container, node)
	if count >= 0 && c.place >= u32(count) {
		return NO_NODE, NO_NODE, .Missing
	}
	if doc.partial == nil || c.next >= end {
		c.place += 1
		return NO_NODE, NO_NODE, .Not_Loaded
	}
	if place, ok := kept_place(doc.partial, c); !ok || place != c.place {
		c.place += 1
		return NO_NODE, NO_NODE, .Not_Loaded
	}
	value = c.next
	intrinsics.prefetch_read_data(&raw_data(doc.nodes)[uint(value) + NTH_AHEAD], 3)
	c.next = node_after(doc, value)
	c.place += 1
	return NO_NODE, value, .Found
}

// Opens a cursor over every member of object `at` whose key matches `name` in source order (for repeated-key groups).
// Returns `.Missing` when absent or on null, `.Wrong_Kind` on other scalars, and `.Not_Loaded` on partial objects that
// may have omitted a matching member.
@(require_results)
named :: proc "contextless" (r: Reader, at: Node_Index, name: string) -> (c: Children, p: Presence) #no_bounds_check {
	doc := r.doc
	if uint(at) >= uint(len(doc.nodes)) {
		return {}, .Missing
	}
	node := doc.nodes[at]
	if node.kind != .Object {
		return {}, step_refused(node.kind)
	}
	c = Children{container = at, next = at + 1, name = name, named = true}
	if t, row := row_of(doc, at); row {
		c.keys_lo, c.keys_n, c.once = t.keys_lo, t.keys_n, bool(t.unique_keys)
		found: Node_Index
		found, p = row_member(doc, t, at, name, .First)
		if p != .Found {
			return {}, p
		}
		if c.once {
			c.next = found
		}
		return c, .Found
	}
	c.expanded = names_expanded(doc, name)
	unknown := false
	hit := false
	end := at + Node_Index(node.n)
	for k := at + 1; k < end; k = node_after(doc, k + 1) {
		if key_at_names(doc, k, name, c.expanded, &unknown) {
			hit = true
			break
		}
	}
	if hit {
		// A read keeps every member of a key it keeps one of, but under `.First` the first only, and none past a
		// stop, which leaves the count of an object it comes inside not known.
		if node.spelling & CONTAINER_PARTIAL != 0 && (doc.partial == nil || doc.partial.dups == .First || child_count(doc, at, node) < 0) {
			return {}, .Not_Loaded
		}
		return c, .Found
	}
	if !unknown && (node.spelling & CONTAINER_PARTIAL == 0 || named_missing(doc.partial, at, name)) {
		return {}, .Missing
	}
	return {}, .Not_Loaded
}

// The next key of the whole object ending at `end` that no member before it has, and its value under `dups`, by
// comparing keys, for an object of at most `SMALL_OBJECT` members. Invariant: `end <= len(doc.nodes)`.
@(private = "file", cold, require_results)
next_key :: #force_no_inline proc "contextless" (doc: ^Document, c: ^Children, end: Node_Index, dups: Duplicates) -> (key, value: Node_Index, p: Presence) #no_bounds_check {
	next: for c.next < end {
		key = c.next
		value = key + 1
		c.next = node_after(doc, value)
		t := doc.nodes[key]
		for k := c.container + 1; k < key; k = node_after(doc, k + 1) {
			if doc_same_keys(doc, doc.nodes[k], t) {
				continue next
			}
		}
		if dups != .First {
			for k := c.next; k < end; k = node_after(doc, k + 1) {
				if doc_same_keys(doc, doc.nodes[k], t) {
					value = k + 1
				}
			}
		}
		c.place += 1
		return key, value, .Found
	}
	return NO_NODE, NO_NODE, .Missing
}

// Whether key node `k` of `doc` reads as `name`, by its namespace for an `expanded` one, which sets `unknown`
// for a key whose document did not keep what decides it.
@(private = "file")
key_at_names :: #force_inline proc "contextless" (doc: ^Document, k: Node_Index, name: string, by_namespace: bool, unknown: ^bool) -> bool #no_bounds_check {
	if !by_namespace {
		return doc_names(doc, doc.nodes[k], name)
	}
	p := expanded(doc, k, name)
	unknown^ ||= p == .Not_Loaded
	return p == .Found
}
