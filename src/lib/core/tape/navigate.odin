package tape

import "base:intrinsics"

// Tree navigation over full and partial documents (`root`, `answer`, `member`, `element`).
// Partial containers return `.Not_Loaded` whenever omitted data prevents a definitive answer.
// Steps follow the shared path rules: stepping into null returns `.Missing`, other scalars return `.Wrong_Kind`,
// `.Default` resolves via `Format.dups`, and `Name` matches keys of any scalar kind by decoded text.

// Default step budget shared by markup selector/query engines (`css`, `xpath`) when `Budget.steps` is 0.
DEFAULT_MAX_STEPS :: u64(10_000_000)

// Document paired with an optional lazy `Doc_Index` (nil = unindexed linear scans).
// Because lookups populate `index` on demand, a `Reader` with a non-nil index is not thread-safe.
Reader :: struct {
	doc:   ^Document,
	index: ^Doc_Index,
}

// Returns the root node index, or `.Not_Loaded` / `.Missing` for an empty document.
@(require_results)
root :: proc "contextless" (r: Reader) -> (Node_Index, Presence) {
	if len(r.doc.nodes) == 0 {
		return NO_NODE, .Not_Loaded if r.doc.partial != nil else .Missing
	}
	return ROOT, .Found
}

// Returns the `k`-th answer recorded for `path` during a `scan` or `query` (in document order).
// Returns `ok = false` out of range or on non-partial documents.
@(require_results)
answer :: proc "contextless" (r: Reader, path, k: int) -> (node: Node_Index, p: Presence, ok: bool) #no_bounds_check {
	x := r.doc.partial
	if x == nil || path < 0 || path >= len(x.starts) - 1 {
		return NO_NODE, .Missing, false
	}
	lo, hi := int(x.starts[path]), int(x.starts[path + 1])
	if k < 0 || k >= hi - lo {
		return NO_NODE, .Missing, false
	}
	a := x.answers[lo + k]
	return a.node, a.outcome, true
}

// Looks up object member `name` at node `at` under `dups`.
// Returns `.Missing` for `NO_NODE`, out-of-range node indices, null, or absent keys, and `.Wrong_Kind` for other non-objects.
@(require_results)
member :: proc(r: Reader, at: Node_Index, name: string, dups := Duplicates.Default) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	if intrinsics.expect(uint(at) >= uint(len(doc.nodes)), false) {
		return NO_NODE, .Missing
	}
	nodes := raw_data(doc.nodes)
	node := nodes[at]
	if node.kind != .Object {
		return NO_NODE, step_refused(node.kind)
	}
	if intrinsics.expect(doc.ext != nil, false) {
		return member_with_ext(r, at, name, dups)
	}
	return member_plain(r, at, node, name, dups)
}

// Fast leaf lookup for an object with no tabular row extension. Every cold helper takes at most 7 register arguments so
// LLVM tail-calls all of them (`b`) and keeps `member` a leaf procedure on the common unescaped-key path.
@(private = "file", require_results)
member_plain :: #force_inline proc(r: Reader, at: Node_Index, node: Node, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	if intrinsics.expect(names_expanded(doc, name), false) {
		return member_expanded(r, at, name, dups)
	}
	if intrinsics.expect(r.index != nil && node.spelling & CONTAINER_PARTIAL == 0 && int(node.spelling & MAX_CHILDREN) > SMALL_OBJECT, false) {
		return member_indexed(r, at, name, dups)
	}
	policy := read_dups(doc.format, dups)
	partial := node.spelling & CONTAINER_PARTIAL != 0
	// An object that holds each key once has its only match at the first, and a group's first member is its own.
	first := policy != .Last || !partial && keys_known_once(r, at)
	if intrinsics.expect(.Held in doc.flags, false) {
		return member_scan_slow(doc, at, at + 1, NO_NODE, name, first)
	}
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	name_len := len(name)
	name_p := raw_data(name)
	child_n := u32(node.spelling & MAX_CHILDREN)
	// A whole object with `node.n == 1 + 2 * child_n` has only unit-sized values (scalars or empty containers), so
	// every key lies at fixed stride 2 (`at + 1 + 2*j`) with no value loads needed. `.First`/unique scans forward
	// (+2) and `.Last` scans backward (-2), both returning on the first match.
	if intrinsics.expect(!partial && node.n == 1 + 2 * child_n, true) {
		if child_n == 0 {
			return NO_NODE, .Missing
		}
		idx := uint(at) + 1 if first else uint(at) + uint(node.n) - 2
		kp := nodes[idx:]
		step := 2 if first else -2
		for rem := child_n; rem > 0; rem -= 1 {
			key_n, plain := plain_key_len(&kp[0])
			if intrinsics.expect(!plain, false) {
				return member_scan_slow(doc, at, at + 1, NO_NODE, name, first)
			}
			if int(key_n) == name_len {
				a := src[kp[0].lo:]
				if name_len <= 16 {
					if raw_key_eq_short(a, name_p, name_len) {
						return Node_Index((uintptr(kp) - uintptr(nodes)) >> 4) + 1, .Found
					}
				} else if intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(name_p)) &&
					intrinsics.unaligned_load((^u64)(a[name_len - 8:])) == intrinsics.unaligned_load((^u64)(name_p[name_len - 8:])) {
					return member_scan_slow(doc, at, at + 1, NO_NODE, name, first)
				}
			}
			kp = intrinsics.ptr_offset(kp, step)
		}
		return NO_NODE, .Missing
	}
	return member_scan_nested(doc, at, name, first)
}

// Fast unescaped-key scan for objects containing nested containers or partial containers (`node.n != 1 + 2 * count`).
@(private = "file", require_results)
member_scan_nested :: #force_no_inline proc "contextless" (doc: ^Document, at: Node_Index, name: string, first: bool) -> (Node_Index, Presence) #no_bounds_check {
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	node := nodes[at]
	partial := node.spelling & CONTAINER_PARTIAL != 0
	end_p := nodes[uint(at) + uint(node.n):]
	name_len := len(name)
	name_p := raw_data(name)
	found: [^]Node = nil
	for kp := nodes[uint(at) + 1:]; kp < end_p; {
		key_n, plain := plain_key_len(&kp[0])
		if intrinsics.expect(!plain, false) {
			found_idx := Node_Index((uintptr(found) - uintptr(nodes)) >> 4) if found != nil else NO_NODE
			return member_scan_slow(doc, at, Node_Index((uintptr(kp) - uintptr(nodes)) >> 4), found_idx, name, first)
		}
		if int(key_n) == name_len {
			a := src[kp[0].lo:]
			if name_len <= 16 {
				if raw_key_eq_short(a, name_p, name_len) {
					if first {
						return Node_Index((uintptr(kp) - uintptr(nodes)) >> 4) + 1, .Found
					}
					found = kp
				}
			} else if intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(name_p)) &&
				intrinsics.unaligned_load((^u64)(a[name_len - 8:])) == intrinsics.unaligned_load((^u64)(name_p[name_len - 8:])) {
				found_idx := Node_Index((uintptr(found) - uintptr(nodes)) >> 4) if found != nil else NO_NODE
				return member_scan_slow(doc, at, Node_Index((uintptr(kp) - uintptr(nodes)) >> 4), found_idx, name, first)
			}
		}
		if intrinsics.expect(kp[1].kind > .Plain, false) {
			kp = kp[1 + uint(kp[1].n):]
		} else {
			kp = kp[2:]
		}
	}
	if !partial {
		if found != nil {
			return Node_Index((uintptr(found) - uintptr(nodes)) >> 4) + 1, .Found
		}
		return NO_NODE, .Missing
	}
	found_idx := Node_Index((uintptr(found) - uintptr(nodes)) >> 4) if found != nil else NO_NODE
	return member_partial_finish(doc, at, found_idx, name, first)
}

@(private = "file", require_results)
member_with_ext :: #force_no_inline proc(r: Reader, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	if ext, tabular := &doc.ext.format.(Tabular_Ext); tabular {
		if intrinsics.expect(len(ext.tables) == 1, true) {
			t := &ext.tables[0]
			if at >= t.node && at < t.node + Node_Index(doc.nodes[t.node].n) {
				return row_member_ext(doc, ext, t, at, name, dups)
			}
			return member_ext_plain(r, at, name, dups)
		}
		return member_with_ext_multi(r, at, name, dups)
	}
	return member_ext_plain(r, at, name, dups)
}

@(private = "file", cold, require_results)
member_with_ext_multi :: #force_no_inline proc(r: Reader, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	if t, row := row_of(r.doc, at); row {
		return row_member(r.doc, t, at, name, row_policy(r.doc, dups))
	}
	return member_ext_plain(r, at, name, dups)
}

@(private = "file", cold, require_results)
member_ext_plain :: #force_no_inline proc(r: Reader, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	return member_plain(r, at, r.doc.nodes[at], name, dups)
}

@(private = "file", require_results)
member_indexed :: #force_no_inline proc(r: Reader, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	if e := index_entry(r.index, at); e != nil {
		if intrinsics.expect(!e.clash, true) {
			return index_member(r.doc, e, name, dups)
		}
		return member_indexed_clash(r, at, name, dups)
	}
	return member_indexed_build(r, at, name, dups)
}

@(private = "file", cold, require_results)
member_indexed_build :: #force_no_inline proc(r: Reader, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	node := r.doc.nodes[at]
	// An object whose keys of two kinds may read as one name takes its member by comparing keys, as the finder does.
	if e := object_entry(r, at, child_count(r.doc, at, node)); e != nil && !e.clash {
		return index_member(r.doc, e, name, dups)
	}
	return member_indexed_clash(r, at, name, dups)
}

@(private = "file", cold, require_results)
member_indexed_clash :: #force_no_inline proc "contextless" (r: Reader, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	policy := read_dups(r.doc.format, dups)
	first := policy != .Last || keys_known_once(r, at)
	return member_scan_slow(r.doc, at, at + 1, NO_NODE, name, first)
}

@(private = "file", cold, require_results)
member_expanded :: #force_no_inline proc "contextless" (r: Reader, at: Node_Index, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	node := doc.nodes[at]
	policy := read_dups(doc.format, dups)
	partial := node.spelling & CONTAINER_PARTIAL != 0
	first := policy != .Last
	found := NO_NODE
	unknown := false
	end := at + Node_Index(node.n)
	for k := at + 1; k < end; k = node_after(doc, k + 1) {
		p := expanded(doc, k, name)
		if p == .Not_Loaded {
			if first {
				return NO_NODE, .Not_Loaded
			}
			unknown = true
		} else if p == .Found {
			found = k
			unknown = false
			if first {
				break
			}
		}
	}
	if unknown {
		return NO_NODE, .Not_Loaded
	}
	return member_finish(doc, at, found, name, first, partial)
}

@(private = "file", cold, require_results)
member_scan_slow :: #force_no_inline proc "contextless" (doc: ^Document, at, start_k, init_found: Node_Index, name: string, first: bool) -> (Node_Index, Presence) #no_bounds_check {
	node := doc.nodes[at]
	partial := node.spelling & CONTAINER_PARTIAL != 0
	found := init_found
	end := at + Node_Index(node.n)
	for k := start_k; k < end; k = node_after(doc, k + 1) {
		if doc_names(doc, doc.nodes[k], name) {
			found = k
			if first {
				break
			}
		}
	}
	return member_finish(doc, at, found, name, first, partial)
}

@(private = "file", cold, require_results)
member_finish :: #force_no_inline proc "contextless" (doc: ^Document, at, found: Node_Index, name: string, first, partial: bool) -> (Node_Index, Presence) #no_bounds_check {
	if partial {
		return member_partial_finish(doc, at, found, name, first)
	}
	if found != NO_NODE {
		return found + 1, .Found
	}
	return NO_NODE, .Missing
}

@(private = "file", cold, require_results)
member_partial_finish :: #force_no_inline proc "contextless" (doc: ^Document, at, found: Node_Index, name: string, first: bool) -> (Node_Index, Presence) #no_bounds_check {
	node := doc.nodes[at]
	if found != NO_NODE {
		// When `partial` holds, `first` equals `policy != .Last`.
		if first || doc.partial != nil && doc.partial.dups != .First && child_count(doc, at, node) >= 0 {
			return found + 1, .Found
		}
		return NO_NODE, .Not_Loaded
	}
	if named_missing(doc.partial, at, name) {
		return NO_NODE, .Missing
	}
	return NO_NODE, .Not_Loaded
}

// The element `index` of the array at `at`, negative from the end, `.Missing` past either end of an array and for
// null, and `.Wrong_Kind` for any other value. Every cold branch tail-calls so the common indexed/unindexed whole-array
// path stays a zero-frame leaf procedure.
@(require_results)
element :: proc(r: Reader, at: Node_Index, index: int) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	if intrinsics.expect(uint(at) >= uint(len(doc.nodes)), false) {
		return NO_NODE, .Missing
	}
	node := doc.nodes[at]
	if node.kind != .Array {
		return NO_NODE, step_refused(node.kind)
	}
	raw_count := node.spelling & MAX_CHILDREN
	if intrinsics.expect(raw_count == MAX_CHILDREN, false) {
		return element_saturated(r, at, index)
	}
	count := int(raw_count)
	place, in_array := index_in(i64(index), u64(count))
	if !in_array {
		return NO_NODE, .Missing
	}
	i := int(place)
	if intrinsics.expect(node.spelling & CONTAINER_PARTIAL != 0, false) {
		return element_partial(r, at, i)
	}
	if intrinsics.expect(doc.ext != nil, false) {
		return element_with_ext(r, at, count, i)
	}
	if r.index != nil && i >= INDEX_ELEMENTS {
		if e := index_entry(r.index, at); e != nil {
			return e.elements[i], .Found
		}
		return element_array_build(r, at, at + 1, count, i)
	}
	// An array of `count` elements spanning `1 + count` nodes holds only unit-sized values, so element `i` is the node `at + 1 + i`.
	if node.n == 1 + u32(count) {
		return at + 1 + Node_Index(i), .Found
	}
	return nth_child(doc, at + 1, i), .Found
}

@(private = "file", cold, require_results)
element_saturated :: #force_no_inline proc(r: Reader, at: Node_Index, index: int) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	node := doc.nodes[at]
	count := saturated_count_body(doc, at)
	if index < 0 && count < 0 {
		return NO_NODE, .Not_Loaded
	}
	place, in_array := index_in(i64(index), u64(count) if count >= 0 else max(u64))
	if !in_array {
		return NO_NODE, .Missing
	}
	i := int(place)
	if node.spelling & CONTAINER_PARTIAL != 0 {
		return element_partial(r, at, i)
	}
	if count < 0 {
		return NO_NODE, .Not_Loaded
	}
	if doc.ext != nil {
		return element_with_ext(r, at, count, i)
	}
	if u64(node.n) == 1 + u64(count) {
		return at + 1 + Node_Index(i), .Found
	}
	if r.index != nil && i >= INDEX_ELEMENTS {
		return element_array_build(r, at, at + 1, count, i)
	}
	return nth_child(doc, at + 1, i), .Found
}

@(private = "file", cold, require_results)
element_with_ext :: #force_no_inline proc(r: Reader, at: Node_Index, count, i: int) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	first := at + 1
	if t, table := table_of(doc, at); table {
		if t.width != 0 {
			return t.first_row + Node_Index(i) * Node_Index(t.width + 1), .Found
		}
		first = t.first_row
	} else if u64(doc.nodes[at].n) == 1 + u64(count) {
		return first + Node_Index(i), .Found
	}
	if r.index != nil && i >= INDEX_ELEMENTS {
		return element_array_build(r, at, first, count, i)
	}
	return nth_child(doc, first, i), .Found
}

@(private = "file", cold, require_results)
element_array_build :: #force_no_inline proc(r: Reader, at, first: Node_Index, count, i: int) -> (Node_Index, Presence) #no_bounds_check {
	if e := array_entry(r, at, first, count); e != nil {
		return e.elements[i], .Found
	}
	return nth_child(r.doc, first, i), .Found
}

@(private = "file", cold, require_results)
element_partial :: #force_no_inline proc(r: Reader, at: Node_Index, i: int) -> (Node_Index, Presence) #no_bounds_check {
	doc := r.doc
	if doc.partial == nil {
		return NO_NODE, .Not_Loaded
	}
	when size_of(int) > 4 {
		if i > int(max(u32)) {
			return NO_NODE, .Not_Loaded
		}
	}
	node := doc.nodes[at]
	if r.index != nil && i >= INDEX_ELEMENTS {
		if e := partial_array_entry(r, at, node); e != nil {
			return kept_lookup(e.kept, u32(i))
		}
	}
	end := at + Node_Index(node.n)
	c := Children{container = at, next = at + 1, kept = kept_from(doc.partial, at)}
	for ; c.next < end; c.next = node_after(doc, c.next) {
		if place, ok := kept_place(doc.partial, &c); ok {
			if place == u32(i) {
				return c.next, .Found
			}
			if place > u32(i) {
				break
			}
		}
	}
	return NO_NODE, .Not_Loaded
}

// Looks up original array index `want` in `kept`, the direct kept children of a partial array sorted by index.
@(private = "file", require_results)
kept_lookup :: #force_inline proc "contextless" (kept: []Kept_Child, want: u32) -> (Node_Index, Presence) #no_bounds_check {
	if uint(want) < uint(len(kept)) && kept[want].index == want {
		return kept[want].node, .Found
	}
	lo, hi := 0, len(kept)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if kept[mid].index < want {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(kept) && kept[lo].index == want {
		return kept[lo].node, .Found
	}
	return NO_NODE, .Not_Loaded
}

// The child count of the container `node` at `at`, -1 when a partial document does not know it.
@(require_results)
child_count :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index, node: Node) -> int {
	count := node.spelling & MAX_CHILDREN
	if intrinsics.expect(count < MAX_CHILDREN, true) {
		return int(count)
	}
	return saturated_count(doc, at)
}

@(private = "file")
saturated_count_body :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> int #no_bounds_check {
	lo := by_node(doc.counts, at, false)
	if lo < len(doc.counts) && doc.counts[lo].node == at {
		return int(doc.counts[lo].count)
	}
	return -1
}

@(private = "file", cold)
saturated_count :: #force_no_inline proc "contextless" (doc: ^Document, at: Node_Index) -> int #no_bounds_check {
	return saturated_count_body(doc, at)
}

// The first entry of `list`, a list sorted by node, whose node is at or past `at`, or past it under `PAST`.
@(private)
by_node :: #force_inline proc "contextless" (list: []$T, at: Node_Index, $PAST: bool) -> int #no_bounds_check {
	lo, hi := 0, len(list)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if list[mid].node < at || PAST && list[mid].node == at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// The child `i` of a whole container whose first child is `first`, which it has. Each step waits on the load of the
// child before, so the nodes `NTH_AHEAD` past it are fetched ahead, as the walk only goes forward, and the step past a
// container is the branch the walk predicts. A fetch past the nodes reads nothing.
@(private = "file")
nth_child :: proc "contextless" (doc: ^Document, first: Node_Index, i: int) -> Node_Index #no_bounds_check {
	nodes := raw_data(doc.nodes)
	k := first
	for _ in 0 ..< i {
		t := nodes[k]
		intrinsics.prefetch_read_data(&nodes[uint(k) + NTH_AHEAD], 3)
		if intrinsics.expect(t.kind > .Plain, true) {
			k += Node_Index(t.n)
		} else {
			k += 1
		}
	}
	return k
}

@(private)
NTH_AHEAD :: 64

// The node after the value at `at` and its subtree. Caller guarantees `uint(at) < uint(len(doc.nodes))`.
@(require_results)
node_after :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> Node_Index #no_bounds_check {
	n := doc.nodes[at]
	return at + Node_Index(n.n) if n.kind > .Plain else at + 1
}

// The last direct child of non-empty container `at` (whose subtree ends at `at + doc.nodes[at].n`).
// Caller guarantees `doc.nodes[at].kind > .Plain && doc.nodes[at].n > 1`.
@(require_results)
last_child :: proc "contextless" (doc: ^Document, at: Node_Index) -> Node_Index #no_bounds_check {
	end := at + Node_Index(doc.nodes[at].n)
	k := at + 1
	for {
		after := node_after(doc, k)
		if after == end {
			return k
		}
		k = after
	}
}

// Whether `from` or any container inside its subtree was kept only in part by a path read.
// Invariant: `doc.nodes` is a valid preorder tape where every container's `node_after` is `<= len(doc.nodes)`.
@(require_results)
subtree_has_partial :: proc "contextless" (doc: ^Document, from: Node_Index) -> bool #no_bounds_check {
	if doc.partial == nil || len(doc.nodes) == 0 || from >= Node_Index(len(doc.nodes)) {
		return false
	}
	end := node_after(doc, from)
	for i := from; i < end; i += 1 {
		if t := doc.nodes[i]; t.kind > .Plain && t.spelling & CONTAINER_PARTIAL != 0 {
			return true
		}
	}
	return false
}

// Whether `doc` is cut or holds only a partial subset of its values.
@(require_results)
is_partial_doc :: proc "contextless" (doc: ^Document) -> bool #no_bounds_check {
	if .Cut in doc.flags {
		return true
	}
	if doc.partial == nil {
		return false
	}
	if .Borrowed not_in doc.flags || len(doc.nodes) == 0 {
		return true
	}
	return subtree_has_partial(doc, ROOT)
}

// Whether the object at `at` is recorded as having no member `name`, by a search that rests on `Partial.missing` being
// sorted by node.
@(private)
named_missing :: proc "contextless" (x: ^Partial, at: Node_Index, name: string) -> bool #no_bounds_check {
	if x == nil {
		return false
	}
	lo := by_node(x.missing, at, false)
	for m in x.missing[lo:] {
		if m.node != at {
			break
		}
		if string(x.names[m.lo:][:m.n]) == name {
			return true
		}
	}
	return false
}

// The first `kept` entry past the node `at`, by a search that rests on `Partial.kept` being sorted by node.
@(private)
kept_from :: proc "contextless" (x: ^Partial, at: Node_Index) -> u32 #no_bounds_check {
	if x == nil {
		return 0
	}
	return u32(by_node(x.kept, at, true))
}

// The index of the kept element `c.next` of a partial array, advancing `c.kept` to it. A read that keeps only some
// elements of an array gives each it keeps a `kept` entry, so one with none has no known index.
@(private)
kept_place :: proc "contextless" (x: ^Partial, c: ^Children) -> (index: u32, ok: bool) #no_bounds_check {
	for int(c.kept) < len(x.kept) && x.kept[c.kept].node < c.next {
		c.kept += 1
	}
	if int(c.kept) < len(x.kept) && x.kept[c.kept].node == c.next {
		return x.kept[c.kept].index, true
	}
	return 0, false
}

// Whether key `t` of `doc` reads as `name`.
@(private)
doc_names :: #force_inline proc "contextless" (doc: ^Document, t: Token, name: string) -> bool {
	src, at := node_src(doc, t)
	return key_names(doc.format, src, at, name)
}

// Whether keys `a` and `b` of `doc` read as the same text.
@(private)
doc_same_keys :: #force_inline proc "contextless" (doc: ^Document, a, b: Token) -> bool {
	src_a, at_a := node_src(doc, a)
	src_b, at_b := node_src(doc, b)
	return same_keys(doc.format, src_a, at_a, src_b, at_b)
}

// Whether keys `a` and `b` of `doc`, of any kinds, read as the same text.
@(private)
doc_same_text :: #force_inline proc "contextless" (doc: ^Document, a, b: Token) -> bool {
	src_a, at_a := node_src(doc, a)
	src_b, at_b := node_src(doc, b)
	if doc.format == nil || doc.format.same_text == nil {
		if text_decodes(at_a) || text_decodes(at_b) || at_a.n != at_b.n {
			return false
		}
		if at_a.lo > u64(len(src_a)) || u64(at_a.n) > u64(len(src_a)) - at_a.lo ||
			at_b.lo > u64(len(src_b)) || u64(at_b.n) > u64(len(src_b)) - at_b.lo {
			return false
		}
		return string(src_a[at_a.lo:][:at_a.n]) == string(src_b[at_b.lo:][:at_b.n])
	}
	return doc.format.same_text(src_a, at_a, src_b, at_b)
}

@(private)
doc_key_hash :: #force_inline proc "contextless" (doc: ^Document, t: Token, seed: u64 = 0) -> u32 {
	src, at := node_src(doc, t)
	return token_key_hash(src, doc.format, at, seed)
}

// Keyed `text_hash` over key token `t` of `src` under `seed`.
@(require_results)
token_key_hash :: #force_inline proc "contextless" (
	src: []u8,
	format: ^Format,
	t: Token,
	seed: u64 = 0,
) -> u32 #no_bounds_check {
	if !text_decodes(t) && (t.kind == .String || t.kind == .Plain) {
		if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
			return 0
		}
		return text_hash(src[t.lo:][:t.n], seed)
	}
	if format != nil && format.key_hash != nil {
		return format.key_hash(src, t, seed)
	}
	return 0
}
