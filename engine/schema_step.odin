package engine

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/schema/rules"

// Shared schema description stepping helpers for `check_filter.odin` and `xml_arrays.odin`:
// cached ECMA pattern matching with a step cap, false-node detection, and branch member lookup.

@(private = "file")
REGEX_STEP_LIMIT :: 10_000

@(private = "file")
Regex_Entry :: struct { valid: bool, re: regex.Regex }

@(private)
Regex_Cache :: struct {
	backing:    runtime.Allocator,
	arena:      mem.Dynamic_Arena,
	entries:    map[string]Regex_Entry,
	re_scratch: regex.Scratch,
	has_arena:  bool,
	has_re_sc:  bool,
}

@(private)
regex_cache_init :: proc(c: ^Regex_Cache, backing: runtime.Allocator) {
	c^ = {backing = backing}
}

@(private)
regex_cache_destroy :: proc(c: ^Regex_Cache) {
	if c.has_re_sc { regex.scratch_destroy(&c.re_scratch) }
	if c.has_arena { mem.dynamic_arena_destroy(&c.arena) }
	c^ = {}
}

// Matches `text` against ECMA regex `pat`, compiling and caching `pat` in `c` with a ReDoS step cap.
// Borrowed map keys require every `pat` string to outlive `c`.
// Returns `fail_open` on compile/scratch/search failure (never caching transient `.Memory` errors).
@(private = "file", require_results)
pattern_matches :: proc(c: ^Regex_Cache, pat, text: string, fail_open := false) -> bool {
	if !c.has_arena {
		mem.dynamic_arena_init(&c.arena, c.backing, c.backing, block_size = 4096, out_band_size = 1024)
		c.has_arena = true
		c.entries.allocator = mem.dynamic_arena_allocator(&c.arena)
	}
	alloc := mem.dynamic_arena_allocator(&c.arena)
	entry, found := &c.entries[pat]
	if !found {
		re, rerr := regex.compile(pat, .Ecma, {}, alloc, alloc, automaton = false)
		if rerr.kind == .Memory { return fail_open }
		ptr, merr := map_insert(&c.entries, pat, Regex_Entry{valid = rerr.kind == .None, re = re})
		if merr != nil || ptr == nil { return fail_open }
		entry = ptr
	}
	if !entry.valid { return fail_open }
	if !c.has_re_sc {
		sc, serr := regex.scratch_make(c.backing)
		if serr.kind != .None { return fail_open }
		c.re_scratch, c.has_re_sc = sc, true
	}
	matched, serr := regex.search(&entry.re, text, 0, nil, &c.re_scratch, REGEX_STEP_LIMIT)
	return fail_open if serr.kind != .None else matched
}

// Whether schema node `id` (following `$ref` chains) rejects every value (`kinds == {}`).
@(private, require_results)
is_false_node :: proc "contextless" (d: ^rules.Description, id: rules.Node_Index) -> bool {
	if id < 0 || int(id) >= len(d.nodes) { return false }
	end, _ := rules.ref_end(d, id)
	return end >= 0 && int(end) < len(d.nodes) && d.nodes[end].kinds == {}
}

// Resolves object member `key` across conjunction `br`, appending constraining child nodes to `child_ids`.
// Returns `rejected = true` if any node in `br` forbids `key` (`keys: false`, `additionalProperties: false`,
// or `unevaluatedProperties: false`). When `strict_dependents` is true, `unevaluatedProperties` is suppressed
// if any node in `br` carries a `dependentSchemas` entry.
@(private, require_results)
resolve_branch_member :: proc(
	d: ^rules.Description,
	br: []rules.Node_Index,
	key: string,
	cache: ^Regex_Cache,
	child_ids: ^[dynamic]rules.Node_Index,
	fail_open := false,
	strict_dependents := false,
) -> (rejected: bool) {
	push_unique :: #force_inline proc(dst: ^[dynamic]rules.Node_Index, id: rules.Node_Index, limit: int) {
		if id >= 0 && int(id) < limit && !slice.contains(dst[:], id) { _, _ = append(dst, id) }
	}
	node_count := len(d.nodes)
	evaluated, has_dep_schema := false, false
	for id in br {
		if id < 0 || int(id) >= node_count { continue }
		n := &d.nodes[id]
		if n.object < 0 || int(n.object) >= len(d.objects) { continue }
		o := &d.objects[n.object]
		if strict_dependents && !has_dep_schema {
			for dep in o.dependents {
				if dep.node != nil { has_dep_schema = true; break }
			}
		}
		if o.keys != rules.NONE && is_false_node(d, o.keys) { return true }
		matched := false
		for m in o.members {
			if !m.only_required && m.name == key {
				matched, evaluated = true, true
				push_unique(child_ids, m.node, node_count)
			}
		}
		for pat in o.patterns {
			if pattern_matches(cache, pat.expression, key, fail_open) {
				matched, evaluated = true, true
				push_unique(child_ids, pat.node, node_count)
			}
		}
		if !matched && o.additional != rules.NONE {
			evaluated = true
			if is_false_node(d, o.additional) { return true }
			push_unique(child_ids, o.additional, node_count)
		}
	}
	if !evaluated && !has_dep_schema {
		for id in br {
			if id < 0 || int(id) >= node_count { continue }
			if u, has_u := d.nodes[id].unevaluated_properties.?; has_u && u != rules.NONE {
				if is_false_node(d, u) { return true }
				push_unique(child_ids, u, node_count)
			}
		}
	}
	return false
}
