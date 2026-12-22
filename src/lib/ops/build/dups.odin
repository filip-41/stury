package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/docbuf"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Applies a build's policy `dups` to the built (non-`.Held`) `doc`, for the members of one object that share a key,
// kind and text. `.Refuse` fails with `.Duplicate_Key` at the first byte of the first key read that repeats one of its
// object's, which is a quoted key's opening quote. A key read first lies first in the text, but in a markup entity read
// at each reference to it. `.First` and `.Last` keep one member of each key and remove the other members with their
// nodes and facts. Any other policy keeps every member. On an error `doc` is destroyed.
@(require_results)
builder_dups :: proc(doc: ^tape.Document, dups: tape.Duplicates, rules: ^tape.Rules, seed: u64 = 0) -> tape.Error {
	if !dups_apply(doc, dups) {
		return nil
	}
	r := Repeats{at = tape.NO_NODE}
	// Copied here because an error destroys `doc`, and a deferred free through `doc.allocator` would then use a zeroed
	// allocator and leak the bitmap.
	allocator := doc.allocator
	defer delete(r.drops, allocator)
	refused := dups_scan(doc, dups, &r, seed)
	return dups_end(doc, &r, refused, rules)
}

#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)

// Hashes key token `t`, calling `tape.text_hash` directly for plain undecoded string/plain keys to avoid an indirect
// `Format.key_hash` call per key.
// `#no_bounds_check` invariant: `doc` is non-`.Held` and every key token satisfies `t.lo + u64(t.n) <= u64(len(doc.src))`.
@(private)
dup_key_hash :: #force_inline proc "contextless" (doc: ^tape.Document, t: tape.Token, seed: u64 = 0) -> u32 #no_bounds_check {
	if u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0 {
		return tape.text_hash(doc.src[t.lo:][:t.n], seed)
	}
	return tape.token_key_hash(doc.src, doc.format, t, seed)
}

// One slot of the table that finds repeated keys. `ref` locates the latest key of the slot's class and is zero when the
// slot is empty.
Dup_Slot :: struct {
	hash: u32,
	ref:  tape.Node_Index,
}

// Power-of-two table size of at least `max(8, 2 * members)` slots.
@(private = "file")
dup_table_size :: #force_inline proc "contextless" (members: int) -> int {
	return int(u64(1) << (64 - intrinsics.count_leading_zeros(u64(max(2 * members - 1, 7)))))
}

// A table for `members` keys (power-of-two size >= max(8, 2 * members)), in `room` when it fits else `spill`.
// Precondition: `len(room)` is a power of two (callers pass 64 or 128).
// When `ZERO` is false, `room` must be pre-zeroed and only newly grown `spill` capacity is zeroed.
@(private = "file")
dup_table :: #force_inline proc(room: []Dup_Slot, spill: ^[dynamic]Dup_Slot, members: int, $ZERO: bool) -> (table: []Dup_Slot, err: runtime.Allocator_Error) #no_bounds_check {
	if members < 0 || members > len(room) / 2 || len(room) < 8 {
		return dup_table_spill(room, spill, members, ZERO)
	}
	size := dup_table_size(members)
	table = room[:size]
	when ZERO {
		runtime.mem_zero(raw_data(table), size * size_of(Dup_Slot))
	}
	return table, nil
}

// Returns a zeroed open-addressing `Dup_Slot` table for `members` keys, backed by `room` (power-of-two length) when
// it fits else `spill`. When `max_bytes > 0`, exceeding it returns `tape.Exceeded{at = exceeded_at, kind = .Memory}`.
@(require_results)
dup_table_init :: proc(room: []Dup_Slot, spill: ^[dynamic]Dup_Slot, members: int, max_bytes: u64 = 0, exceeded_at: u64 = 0) -> (table: []Dup_Slot, err: tape.Error) {
	if members < 0 || members > max(int) / (4 * size_of(Dup_Slot)) {
		return nil, tape.Exceeded{at = exceeded_at, kind = .Memory}
	}
	if max_bytes > 0 && (members > len(room) / 2 || len(room) < 8) && u64(dup_table_size(members)) * size_of(Dup_Slot) > max_bytes {
		return nil, tape.Exceeded{at = exceeded_at, kind = .Memory}
	}
	aerr: runtime.Allocator_Error
	table, aerr = dup_table(room, spill, members, true)
	return table, aerr if aerr != nil else nil
}

@(private = "file")
dup_table_spill :: #force_no_inline proc(room: []Dup_Slot, spill: ^[dynamic]Dup_Slot, members: int, zero_all: bool) -> (table: []Dup_Slot, err: runtime.Allocator_Error) {
	if members < 0 || members > max(int) / (4 * size_of(Dup_Slot)) {
		return nil, .Out_Of_Memory
	}
	size := dup_table_size(members)
	old_cap := cap(spill^)
	try_reserve(spill, size) or_return
	table = ([^]Dup_Slot)(raw_data(spill^))[:size]
	if zero_all {
		runtime.mem_zero(raw_data(table), size * size_of(Dup_Slot))
	} else if new_cap := cap(spill^); new_cap > old_cap {
		runtime.mem_zero(raw_data(([^]Dup_Slot)(raw_data(spill^))[old_cap:new_cap]), (new_cap - old_cap) * size_of(Dup_Slot))
	}
	return table, nil
}

// Scans one complete object `obj` at index `at` for repeated keys, through a pre-zeroed table in `room` or, for more
// members than it holds, in `spill`. Objects must be scanned in ascending pre-order `at` so that any stale
// slot from an earlier object falls outside `(at, at + obj.n)` and is treated as empty without re-zeroing the table.
// `.Refuse` ends at the first repeat, which is the smallest since the keys are read in node order.
// `#no_bounds_check` invariant: `at + Node_Index(obj.n) <= Node_Index(len(doc.nodes))` and every key at `m` has a value
// node at `node_after(doc, m) < Node_Index(len(doc.nodes))`.
@(private)
dups_scan_object :: proc(doc: ^tape.Document, at: tape.Node_Index, obj: tape.Node, dups: tape.Duplicates, room: []Dup_Slot, spill: ^[dynamic]Dup_Slot, r: ^Repeats, seed: u64 = 0) -> runtime.Allocator_Error #no_bounds_check {
	end := at + tape.Node_Index(obj.n)
	// The count in `spelling` is exact for a closed object below `MAX_CHILDREN` members, and zero for one a fault left
	// open.
	members := int(obj.spelling & tape.MAX_CHILDREN)
	if members == 0 || members == int(tape.MAX_CHILDREN) {
		members = 0
		for m := at + 1; m < end; m = tape.node_after(doc, tape.node_after(doc, m)) {
			members += 1
		}
		if members <= 1 {
			return nil
		}
	}
	table := dup_table(room, spill, members, false) or_return
	mask := u32(len(table) - 1)
	first := at + 1
	span := obj.n - 1
	scan_end := min(end, r.at) if dups == .Refuse else end
	next_key: for m := first; m < scan_end; m = tape.node_after(doc, tape.node_after(doc, m)) {
		h := dup_key_hash(doc, doc.nodes[m], seed)
		i := h & mask
		for {
			ref := table[i].ref
			if u32(ref - first) >= span {
				break
			}
			if table[i].hash == h && tape.same_keys(doc.format, doc.src, doc.nodes[ref], doc.src, doc.nodes[m]) {
				repeat_policy(doc, dups, r, ref, m) or_return
				if dups == .Refuse {
					return nil
				}
				if dups == .Last {
					table[i].ref = m
				}
				continue next_key
			}
			i = (i + 1) & mask
		}
		table[i] = {h, m}
	}
	return nil
}

// The repeated keys of every object of `doc` under policy `dups`, kept in `r`.
@(private = "file")
dups_scan :: proc(doc: ^tape.Document, dups: tape.Duplicates, r: ^Repeats, seed: u64 = 0) -> (refused: runtime.Allocator_Error) {
	room: [128]Dup_Slot
	spill: [dynamic]Dup_Slot
	spill.allocator = doc.allocator
	defer delete(spill)
	nodes := raw_data(doc.nodes)
	limit := min(r.at, tape.Node_Index(len(doc.nodes)))
	for i := tape.Node_Index(0); i < limit; i += 1 {
		if nodes[i].kind == .Object && nodes[i].n > 3 && nodes[i].spelling & tape.MAX_CHILDREN != 1 {
			refused = dups_scan_object(doc, i, nodes[i], dups, room[:], &spill, r, seed)
			if refused != nil {
				return
			}
			limit = min(limit, r.at)
		}
	}
	return
}

// The error of a walk that ended in the fault `fault` with the nodes it stored, which `.Refuse` makes `Duplicate_Key`
// when a key repeats before the fault, as the first fault in the text wins. `regs` are the hook's registers at the end
// of the walk, whose open containers the nodes' sizes are not yet set for.
@(private)
partial_repeat :: proc(h: ^Builder, regs: hook.Regs, fault: tape.Fault, rules: ^tape.Rules, seed: u64 = 0) -> tape.Error {
	count := int(builder_cursor(h, regs))
	if count < 4 {
		return fault
	}
	scratch := builder_scratch(h)
	// Patch `h.doc.nodes` in place since `builder_end_error` destroys `h.doc` next; copy whenever the room is full so
	// a trailing scalar or container key whose value has not started never reads past `nodes` in `dups_scan_object`.
	nodes := h.doc.nodes[:count]
	copied := count == len(h.doc.nodes)
	if copied {
		merr: runtime.Allocator_Error
		if nodes, merr = tape.alloc_slice(tape.Node, count + 1, scratch); merr != nil {
			return fault
		}
		copy(nodes, h.doc.nodes[:count])
		nodes[count] = {}
	} else {
		nodes = h.doc.nodes[:count + 1]
		nodes[count] = {}
	}
	defer if copied {
		delete(nodes, scratch)
	}
	if open := uint(regs.b >> 32); regs.c > 0 && open < uint(count) {
		nodes[open].n = u32(count - int(open))
		nodes[open].spelling &~= tape.MAX_CHILDREN
	}
	for j in 1 ..< int(regs.c) {
		if open := uint(h.stack[j] >> 32); open < uint(count) {
			nodes[open].n = u32(count - int(open))
			nodes[open].spelling &~= tape.MAX_CHILDREN
		}
	}
	view := h.doc
	view.nodes = nodes
	view.facts = nil
	view.allocator = scratch
	r := Repeats{at = tape.NO_NODE}
	if dups_scan(&view, .Refuse, &r, seed) != nil || r.at == tape.NO_NODE {
		return fault
	}
	head: u8
	if view.format != nil && view.format.bounds != nil {
		head, _ = view.format.bounds(view.src, view.nodes[r.at])
	}
	if at := view.nodes[r.at].lo - u64(head); at < fault.at {
		return tape.Fault{at = at, rules = rules, kind = .Duplicate_Key}
	}
	return fault
}

// Whether policy `dups` may change or refuse `doc`.
@(private)
dups_apply :: #force_inline proc "contextless" (doc: ^tape.Document, dups: tape.Duplicates) -> bool {
	return (dups == .Refuse || dups == .First || dups == .Last) && len(doc.nodes) > 0
}

// The repeated keys found. `at` is, under `.Refuse`, the node of the first repeated key read, else `tape.NO_NODE`.
// `drops` has a bit per key node of each dropped member, and `dropped` says whether any is set.
@(private)
Repeats :: struct {
	drops:   []u64,
	at:      tape.Node_Index,
	dropped: bool,
	shared:  bool,
}

// Removes the members `r` drops, or returns the error `refused` or the duplicate key `r` holds. `doc` is destroyed on
// an error.
@(private)
dups_end :: proc(doc: ^tape.Document, r: ^Repeats, refused: runtime.Allocator_Error, rules: ^tape.Rules) -> tape.Error {
	refused := refused
	if refused == nil && r.dropped {
		refused = drop_members(doc, r.drops)
		doc.flags += {.Dropped}
	}
	err: tape.Error
	if refused != nil {
		err = refused
	} else if r.at != tape.NO_NODE {
		head: u8
		if doc.format != nil && doc.format.bounds != nil {
			head, _ = doc.format.bounds(doc.src, doc.nodes[r.at])
		}
		err = tape.Fault{at = doc.nodes[r.at].lo - u64(head), rules = rules, kind = .Duplicate_Key}
	}
	if err != nil {
		tape.destroy(doc)
	}
	return err
}

// Marks the repeated keys among `keys`, the keys of members of objects that cross a seam, which are in node order. Two
// keys are equal by the format's `key_hash` and `same_keys`, as for the readers, and keys of different `object` are
// never equal. `.Refuse` ends at the first repeat, which is the smallest.
// `#no_bounds_check` invariant: every entry in `keys` satisfies `node < Node_Index(len(doc.nodes))`.
@(private)
repeats_in :: proc(doc: ^tape.Document, keys: []Hashed_Key, dups: tape.Duplicates, r: ^Repeats, spill: ^[dynamic]Dup_Slot) -> runtime.Allocator_Error #no_bounds_check {
	room: [64]Dup_Slot = ---
	table := dup_table(room[:], spill, len(keys), true) or_return
	mask := u32(len(table) - 1)
	next_key: for k, i in keys {
		if dups == .Refuse && k.node >= r.at {
			break
		}
		at := (k.hash ~ u32(k.object) * 0x9E3779B9) & mask
		for table[at].ref != 0 {
			p := keys[table[at].ref - 1]
			if table[at].hash == k.hash && p.object == k.object && tape.same_keys(doc.format, doc.src, doc.nodes[p.node], doc.src, doc.nodes[k.node]) {
				repeat_policy(doc, dups, r, p.node, k.node) or_return
				if dups == .Refuse {
					return nil
				}
				if dups == .Last {
					table[at].ref = tape.Node_Index(i + 1)
				}
				continue next_key
			}
			at = (at + 1) & mask
		}
		table[at] = {k.hash, tape.Node_Index(i + 1)}
	}
	return nil
}

// Applies policy `dups` to key node `later`, a repeat of the key whose latest member is `kept`.
@(private = "file")
repeat_policy :: proc(doc: ^tape.Document, dups: tape.Duplicates, r: ^Repeats, kept, later: tape.Node_Index) -> runtime.Allocator_Error {
	switch dups {
	case .Refuse:
		r.at = min(r.at, later)
	case .First:
		return drop_mark(doc, r, later)
	case .Last:
		return drop_mark(doc, r, kept)
	case .Default, .All, .Group:
	}
	return nil
}

// A key node with the hash of its key. `object` is the node of its object for a member of an object that crosses a
// seam, else 0.
@(private)
Hashed_Key :: struct {
	hash:   u32,
	object: tape.Node_Index,
	node:   tape.Node_Index,
}

// Sets the bit of key node `k` in `r.drops`, allocating the bitset on first use. A build in parts allocates it
// beforehand, as its threads share it.
@(private = "file")
drop_mark :: proc(doc: ^tape.Document, r: ^Repeats, k: tape.Node_Index) -> runtime.Allocator_Error {
	if r.drops == nil {
		words := int((uint(len(doc.nodes)) + 63) / 64)
		r.drops = tape.alloc_slice(u64, words, doc.allocator) or_return
	}
	if r.shared {
		intrinsics.atomic_or(&r.drops[k / 64], 1 << uint(k % 64))
	} else {
		r.drops[k / 64] |= 1 << uint(k % 64)
	}
	r.dropped = true
	return nil
}

// Removes the members whose key nodes `drops` marks, with their values' subtrees and facts, moving the nodes past
// them down and giving each container its new size and count.
// `#no_bounds_check` invariant: `drops` holds `(len(doc.nodes) + 63) / 64` words with bits set only on `.Key` nodes
// inside open `.Object` containers (so `len(open) > 0` on drop), and every `f.node < Node_Index(len(doc.nodes))`.
@(private = "file")
drop_members :: proc(doc: ^tape.Document, drops: []u64) -> (err: runtime.Allocator_Error) #no_bounds_check {
	nodes := doc.nodes
	has_facts := len(doc.facts) > 0
	moved: []tape.Node_Index
	if has_facts {
		moved = tape.alloc_slice(tape.Node_Index, len(nodes), doc.allocator, zero = false) or_return
	}
	defer delete(moved, doc.allocator)
	open: [dynamic]Open_Moved
	open.allocator = doc.allocator
	defer delete(open)
	counts: [dynamic]tape.Child_Count
	counts.allocator = doc.allocator
	defer if err != nil {
		delete(counts)
	}
	w := 0
	for i := 0; i < len(nodes); {
		for len(open) > 0 && int(open[len(open) - 1].end) == i {
			close_moved(nodes, pop(&open), w, &counts) or_return
		}
		if drops[i / 64] & (1 << uint(i % 64)) != 0 {
			past := int(tape.node_after(doc, tape.node_after(doc, tape.Node_Index(i))))
			if has_facts {
				for j in i ..< past {
					moved[j] = tape.NO_NODE
				}
			}
			open[len(open) - 1].dropped += 1
			i = past
			continue
		}
		if has_facts {
			moved[i] = tape.Node_Index(w)
		}
		nodes[w] = nodes[i]
		if nodes[i].kind > .Plain {
			tape.try_append(&open, Open_Moved{tape.Node_Index(w), tape.Node_Index(i) + tape.Node_Index(nodes[i].n), 0}) or_return
		}
		w += 1
		i += 1
	}
	for len(open) > 0 {
		close_moved(nodes, pop(&open), w, &counts) or_return
	}
	if len(counts) > 1 {
		docbuf.sort_counts(counts[:])
	}
	if len(counts) > 0 {
		_, _ = shrink(&counts)
	}
	// Commit shrunk nodes and trim `.Mapped_Nodes` only after all fallible allocations succeed so an OOM error leaves
	// `doc.nodes` at its original mapped length for `tape.destroy`.
	orig_nodes := len(nodes)
	doc.nodes = nodes[:w]
	if .Mapped_Nodes in doc.flags && w < orig_nodes {
		doc.nodes = tape.nodes_trim_tail(doc.nodes, w, tape.nodes_mapped_bytes(orig_nodes))
		if len(doc.nodes) == 0 {
			doc.flags -= {.Mapped_Nodes}
		}
	}
	if has_facts {
		kept := 0
		dropped_kinds, kept_kinds: tape.Facts
		for f in doc.facts {
			if node := moved[f.node]; node != tape.NO_NODE {
				doc.facts[kept] = f
				doc.facts[kept].node = node
				kept += 1
				kept_kinds += {f.kind}
			} else {
				dropped_kinds += {f.kind}
			}
		}
		doc.facts = doc.facts[:kept]
		doc.present -= (dropped_kinds - kept_kinds)
	}
	delete(doc.counts, doc.allocator)
	if len(counts) > 0 {
		doc.counts = counts[:]
	} else {
		delete(counts)
		doc.counts = nil
	}
	return nil
}

// A container open in `drop_members`.
@(private = "file")
Open_Moved :: struct {
	at:      tape.Node_Index, // its new index
	end:     tape.Node_Index, // index one past its old subtree
	dropped: u32,
}

// Sets the size of container `o`, which closes at the new index `w`, and its child count less the members dropped from
// it. A count that had saturated is counted again from the nodes and appended to `counts` if it remains saturated.
@(private = "file")
close_moved :: proc(nodes: []tape.Node, o: Open_Moved, w: int, counts: ^[dynamic]tape.Child_Count) -> runtime.Allocator_Error {
	node := &nodes[o.at]
	node.n = u32(w - int(o.at))
	if node.spelling & tape.MAX_CHILDREN < tape.MAX_CHILDREN {
		node.spelling -= u16(o.dropped)
		return nil
	}
	c := child_count(nodes[int(o.at) + 1:w])
	node.spelling = node.spelling &~ tape.MAX_CHILDREN | u16(min(c, u32(tape.MAX_CHILDREN)))
	if c >= u32(tape.MAX_CHILDREN) {
		return tape.try_append(counts, tape.Child_Count{o.at, c})
	}
	return nil
}

// The children among `nodes`, a container's descendants. A key is not a child.
// `#no_bounds_check` invariant: `nodes` is a complete closed container's descendants slice (`child.n >= 1` and
// `j + int(child.n) <= len(nodes)` for every child container).
@(private = "file")
child_count :: proc(nodes: []tape.Node) -> (count: u32) #no_bounds_check {
	for j := 0; j < len(nodes); {
		child := nodes[j]
		count += u32(child.role == .Value)
		j += 1 if child.kind <= .Plain else int(child.n)
	}
	return
}
