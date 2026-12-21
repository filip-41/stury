package engine

import "base:runtime"
import "core:slice"
import "stury:lib/query"
import "stury:lib/schema/rules"

// Shared schema description stepping helpers: cached ECMA pattern matching with a step cap,
// false-node detection, and branch member lookup.

// Whether schema node `id` (following `$ref` chains) rejects every value (`kinds == {}`).
@(private, require_results)
is_false_node :: proc "contextless" (d: ^rules.Description, id: rules.Node_Index) -> bool {
	if id < 0 || int(id) >= len(d.nodes) { return false }
	end := rules.ref_end(d, id)
	return end >= 0 && int(end) < len(d.nodes) && d.nodes[end].kinds == {}
}

@(private)
append_unique_node :: proc(dst: ^[dynamic]rules.Node_Index, id: rules.Node_Index, limit := max(int)) {
	if id >= 0 && int(id) < limit && !slice.contains(dst[:], id) { _, _ = append(dst, id) }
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
	cache: ^query.Regex_Cache,
	backing: runtime.Allocator,
	child_ids: ^[dynamic]rules.Node_Index,
	fail_open := false,
	strict_dependents := false,
) -> (rejected: bool) {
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
				append_unique_node(child_ids, m.node, node_count)
			}
		}
		for pat in o.patterns {
			if query.regex_cache_matches(cache, backing, pat.expression, key, fail_open = fail_open) {
				matched, evaluated = true, true
				append_unique_node(child_ids, pat.node, node_count)
			}
		}
		if !matched && o.additional != rules.NONE {
			evaluated = true
			if is_false_node(d, o.additional) { return true }
			append_unique_node(child_ids, o.additional, node_count)
		}
	}
	if !evaluated && !has_dep_schema {
		for id in br {
			if id < 0 || int(id) >= node_count { continue }
			if u, has_u := d.nodes[id].unevaluated_properties.?; has_u && u != rules.NONE {
				if is_false_node(d, u) { return true }
				append_unique_node(child_ids, u, node_count)
			}
		}
	}
	return false
}
