// Reference resolution: the vendored meta-schemas (`#load`), the loaders that supply other documents, `$ref`,
// `$dynamicRef` and `$recursiveRef` targets, and detection of loops that run through references alone.
package schema

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file", rodata)
META := [?]struct { uri, text: string, draft: Maybe(Draft) } {
	{"https://json-schema.org/draft/2020-12/schema", #load("meta/draft2020-12/schema.json", string), .D2020_12},
	{"https://json-schema.org/draft/2020-12/meta/core", #load("meta/draft2020-12/meta/core.json", string), nil},
	{"https://json-schema.org/draft/2020-12/meta/applicator", #load("meta/draft2020-12/meta/applicator.json", string), nil},
	{"https://json-schema.org/draft/2020-12/meta/unevaluated", #load("meta/draft2020-12/meta/unevaluated.json", string), nil},
	{"https://json-schema.org/draft/2020-12/meta/validation", #load("meta/draft2020-12/meta/validation.json", string), nil},
	{"https://json-schema.org/draft/2020-12/meta/meta-data", #load("meta/draft2020-12/meta/meta-data.json", string), nil},
	{"https://json-schema.org/draft/2020-12/meta/format-annotation", #load("meta/draft2020-12/meta/format-annotation.json", string), nil},
	{"https://json-schema.org/draft/2020-12/meta/format-assertion", #load("meta/draft2020-12/meta/format-assertion.json", string), nil},
	{"https://json-schema.org/draft/2020-12/meta/content", #load("meta/draft2020-12/meta/content.json", string), nil},
	{DIALECT_URI, #load("meta/stury/format-assertion.json", string), nil},
	{"https://json-schema.org/draft/2019-09/schema", #load("meta/draft2019-09/schema.json", string), .D2019_09},
	{"https://json-schema.org/draft/2019-09/meta/core", #load("meta/draft2019-09/meta/core.json", string), nil},
	{"https://json-schema.org/draft/2019-09/meta/applicator", #load("meta/draft2019-09/meta/applicator.json", string), nil},
	{"https://json-schema.org/draft/2019-09/meta/validation", #load("meta/draft2019-09/meta/validation.json", string), nil},
	{"https://json-schema.org/draft/2019-09/meta/meta-data", #load("meta/draft2019-09/meta/meta-data.json", string), nil},
	{"https://json-schema.org/draft/2019-09/meta/format", #load("meta/draft2019-09/meta/format.json", string), nil},
	{"https://json-schema.org/draft/2019-09/meta/content", #load("meta/draft2019-09/meta/content.json", string), nil},
	{"http://json-schema.org/draft-07/schema", #load("meta/draft7/schema.json", string), .D07},
	{"http://json-schema.org/draft-06/schema", #load("meta/draft6/schema.json", string), .D06},
	{"http://json-schema.org/draft-04/schema", #load("meta/draft4/schema.json", string), .D04},
}

// The format that reads schema text: `compile_text`'s input and the bytes a loader gives. As a meta-schema reader it
// reads the vendored meta-schemas, which are JSON text, so a reader of another format needs `Options.meta` set.
Schema_Reader :: struct {
	format: ^tape.Format,
	reads:  ^tape.Reads,
}

// Supplies the document of `uri`. `found = false` falls through to `Ref_Loader.load_bytes`. With `owned` the
// `Resolver` destroys the document.
Doc_Load_Proc :: #type proc(data: rawptr, uri: string, allocator: runtime.Allocator) -> (doc: tape.Document, owned: bool, found: bool, err: Error)

// Supplies the text of `uri`, read through `Options.reader`. `found = false` means the loader has no such document. With
// `owned` the bytes were allocated with `allocator` and the `Resolver` frees them.
Bytes_Load_Proc :: #type proc(data: rawptr, uri: string, allocator: runtime.Allocator) -> (bytes: []u8, owned: bool, found: bool)

// Where `$ref` documents outside the schema come from. `load_doc` is asked before `load_bytes`.
Ref_Loader :: struct {
	load_doc:   Doc_Load_Proc,
	load_bytes: Bytes_Load_Proc,
	data:       rawptr,
}

// The options of a read and the documents it loaded. The description of a `read` holds views into `documents`, so the
// resolver outlives it. `allocator` is set by the first `read` when unset.
@(private)
Resolver :: struct {
	opts:      Options,
	documents: [dynamic]Owned_Doc,
	texts:     [dynamic][]u8,
	allocator: runtime.Allocator,
}

@(private = "file")
Owned_Doc :: struct {
	doc:   ^tape.Document,
	owned: bool,
}

@(private)
resolver_destroy :: proc(res: ^Resolver) {
	if res == nil { return }
	a := res.allocator
	for item in res.documents {
		if item.owned && item.doc != nil { tape.destroy_document(item.doc) }
		if item.doc != nil { free(item.doc, a) }
	}
	for t in res.texts { delete(t, a) }
	delete(res.documents)
	delete(res.texts)
	res.documents, res.texts = nil, nil
}

// Records a reference to resolve once the whole schema is read, since its target may come later.
@(private)
pend :: proc(r: ^Reader, sc: Scope, node: rules.Node_Index, site: Site, keyword, uri: string, late: bool, raw_ref := "") {
	owner := "" if (sc.source == 0 && sc.root == tape.ROOT) else sc.base
	rel := r.path[sc.root_path_len:] if len(r.path) >= sc.root_path_len else r.path[:]
	append(&r.pending, Pending{
		node = node, uri = uri, raw_ref = raw_ref, site = site, keyword = keyword,
		path = slice.clone(r.path[:], r.scratch),
		rel_path = slice.clone(rel, r.scratch),
		owner = owner, late = late,
	})
}

@(private)
resolve_all :: proc(r: ^Reader) {
	for k := 0; k < len(r.pending) && r.err.kind == .None; k += 1 {
		p := r.pending[k]
		r.current_source = int(p.site.source)
		resize(&r.path, 0)
		if _, perr := append(&r.path, ..p.path); perr != nil { fail_memory(r, p.site, p.keyword); return }
		target, late, target_base, target_steps, why := target_of(r, p)
		r.current_source = 0
		if why != "" { fail(r, p.site, p.keyword, why); return }
		if r.err.kind != .None || len(r.pending) == 0 { return }
		if !place_reference(&r.d.nodes[p.node], target, p.keyword, late) {
			fail(r, p.site, p.keyword, "is a second reference of its kind beside another")
			return
		}
		if !late && target_base != "" && rules.uri_split(target_base).has_scheme {
			add_base(r, p.owner, p.rel_path, target_base, target_steps)
		}
	}
	if r.err.kind != .None || len(r.pending) == 0 { return }
	looping := loop_nodes(r.d, r.scratch)
	if looping == nil { return }
	reached: []bool
	for p in r.pending {
		n := &r.d.nodes[p.node]
		if (n.ref == nil && n.dynamic_ref == nil) || !looping[p.node] { continue }
		if reached == nil { reached = reachable(r.d, r.scratch) }
		if reached == nil { return }
		if !reached[p.node] { continue }
		resize(&r.path, 0)
		if _, perr := append(&r.path, ..p.path); perr != nil { fail_memory(r, p.site, p.keyword); return }
		fail(r, p.site, p.keyword, "leads back to itself through references and in-place subschemas alone")
		return
	}
}

@(private = "file")
place_reference :: proc(n: ^rules.Node, target: rules.Node_Index, keyword: string, late: bool) -> bool {
	recursive := keyword == "$recursiveRef"
	switch {
	case late:
		if n.dynamic_ref != nil { return false }
		n.dynamic_ref = target
		if recursive { n.spelled += {.Dynamic_Recursive} }
	case keyword == "$ref":
		if moved, has := n.ref.?; has {
			if n.spelled & {.Ref_Dynamic, .Ref_Recursive} == {} || n.dynamic_ref != nil { return false }
			n.dynamic_ref = moved
			n.spelled += {.Dynamic_Static, .Dynamic_Recursive} if .Ref_Recursive in n.spelled else {.Dynamic_Static}
			n.spelled -= {.Ref_Dynamic, .Ref_Recursive}
		}
		n.ref = target
	case n.ref == nil:
		n.ref = target
		n.spelled += {.Ref_Recursive} if recursive else {.Ref_Dynamic}
	case:
		if n.dynamic_ref != nil { return false }
		n.dynamic_ref = target
		n.spelled += {.Dynamic_Static, .Dynamic_Recursive} if recursive else {.Dynamic_Static}
	}
	return true
}

// Marks the nodes on a cycle of in-place edges (Tarjan's strongly connected components, with an explicit stack).
@(private = "file")
loop_nodes :: proc(d: ^rules.Description, scratch: runtime.Allocator) -> []bool {
	count := len(d.nodes)
	starts, serr := make([]int, count + 1, scratch)
	if serr != nil { return nil }
	edges := make([dynamic]rules.Node_Index, scratch)
	for i in 0 ..< count {
		starts[i] = len(edges)
		subschemas(d, rules.Node_Index(i), &edges, true)
	}
	starts[count] = len(edges)
	looping, lerr := make([]bool, count, scratch)
	open, oerr := make([]bool, count, scratch)
	order, rerr := make([]int, count, scratch)
	low, werr := make([]int, count, scratch)
	if lerr != nil || oerr != nil || rerr != nil || werr != nil { return nil }
	Visit :: struct { node, edge: int }
	calls := make([dynamic]Visit, scratch)
	members := make([dynamic]int, scratch)
	visited := 0
	for root in 0 ..< count {
		if order[root] != 0 { continue }
		visited += 1
		order[root], low[root], open[root] = visited, visited, true
		if _, merr := append(&members, root); merr != nil { return nil }
		if _, cerr := append(&calls, Visit{root, starts[root]}); cerr != nil { return nil }
		for len(calls) > 0 {
			top := &calls[len(calls) - 1]
			v := top.node
			if top.edge < starts[v + 1] {
				w := int(edges[top.edge])
				top.edge += 1
				switch {
				case w < 0:
				case w == v: looping[v] = true
				case order[w] == 0:
					visited += 1
					order[w], low[w], open[w] = visited, visited, true
					if _, merr := append(&members, w); merr != nil { return nil }
					if _, cerr := append(&calls, Visit{w, starts[w]}); cerr != nil { return nil }
				case open[w]: low[v] = min(low[v], order[w])
				}
				continue
			}
			if low[v] == order[v] {
				size := 0
				for from := len(members) - 1; from >= 0; from -= 1 { size += 1; if members[from] == v { break } }
				for len(members) > 0 {
					w := pop(&members)
					open[w] = false
					looping[w] ||= size > 1
					if w == v { break }
				}
			}
			pop(&calls)
			if len(calls) > 0 { low[calls[len(calls) - 1].node] = min(low[calls[len(calls) - 1].node], low[v]) }
		}
	}
	return looping
}

@(private = "file")
reachable :: proc(d: ^rules.Description, scratch: runtime.Allocator) -> []bool {
	seen, err := make([]bool, len(d.nodes), scratch)
	if err != nil { return nil }
	todo := make([dynamic]rules.Node_Index, scratch)
	append(&todo, d.root)
	for len(todo) > 0 {
		at := pop(&todo)
		if at == rules.NONE || seen[at] { continue }
		seen[at] = true
		subschemas(d, at, &todo, false)
	}
	return seen
}

@(private = "file")
subschemas :: proc(d: ^rules.Description, node: rules.Node_Index, out: ^[dynamic]rules.Node_Index, in_place: bool) {
	n := &d.nodes[node]
	if y, has := n.dynamic_ref.?; has && .Dynamic_Static not_in n.spelled {
		_ = rules.dynamic_anchor_targets(d, y, out, fallback_self = false)
	}
	rules.node_children(d, n, out, in_place)
}

@(private = "file")
ref_label :: proc(uri: string) -> string {
	if uri == "" { return "<root>" }
	if strings.has_prefix(uri, "file://") {
		if slash := strings.last_index_byte(uri, '/'); slash >= 0 && slash + 1 < len(uri) {
			return uri[slash + 1:]
		}
	}
	return uri
}

@(private = "file")
source_label :: proc(r: ^Reader, source: int) -> string {
	if source == 0 {
		if r.d.uri != "" { return ref_label(r.d.uri) }
		if r.res.opts.base != "" { return ref_label(r.res.opts.base) }
		return "<root>"
	}
	if source > 0 && source < len(r.source_uris) && r.source_uris[source] != "" {
		return ref_label(r.source_uris[source])
	}
	return "<schema>"
}

@(private = "file")
resolution_chain :: proc(r: ^Reader, p: Pending, target_doc, target_frag: string) -> string {
	chain_srcs: [64]int
	n := 0
	cur := int(p.site.source)
	for cur >= 0 && cur < len(r.source_parent) && n < len(chain_srcs) {
		chain_srcs[n] = cur
		n += 1
		next := r.source_parent[cur]
		if next == cur { break }
		cur = next
	}
	sb := strings.builder_make(0, 128, r.scratch)
	for i := n - 1; i >= 0; i -= 1 {
		if i < n - 1 { strings.write_string(&sb, " -> ") }
		strings.write_string(&sb, source_label(r, chain_srcs[i]))
	}
	if target_doc != "" {
		if n > 0 { strings.write_string(&sb, " -> ") }
		strings.write_string(&sb, target_doc)
	}
	if target_frag != "" {
		if n > 0 || target_doc != "" { strings.write_string(&sb, " -> ") }
		strings.write_byte(&sb, '#')
		strings.write_string(&sb, target_frag)
	}
	return strings.to_string(sb)
}

@(private = "file")
with_resolution_chain :: proc(r: ^Reader, p: Pending, msg, target_doc, target_frag: string) -> string {
	chain := resolution_chain(r, p, target_doc, target_frag)
	if chain == "" { return msg }
	return strings.concatenate({msg, " (resolution chain: ", chain, ")"}, r.scratch)
}

@(private = "file")
target_of :: proc(r: ^Reader, p: Pending) -> (rules.Node_Index, bool, string, []tape.Step, string) {
	uri, _, raw := strings.partition(p.uri, "#")
	fragment, decoded := percent_decode(raw, r.scratch)
	if !decoded {
		return 0, false, "", nil, with_resolution_chain(r, p, "has a fragment with a broken escape", ref_label(uri) if uri != "" else "", raw)
	}
	sc, found := fetch(r, uri)
	if !found {
		missing_lbl := ref_label(uri) if uri != "" else (p.raw_ref if p.raw_ref != "" else p.uri)
		msg := strings.concatenate({"names ", uri, ", which is not in the schema or Ref_Loader"}, r.scratch)
		return 0, false, "", nil, with_resolution_chain(r, p, msg, missing_lbl, fragment)
	}
	if fragment == "" { return r.memo[{sc.source, sc.root}], false, sc.base, nil, "" }
	target_doc := ref_label(sc.base) if sc.source != p.site.source else ""
	if fragment[0] == '/' {
		step_scope :: proc(r: ^Reader, cur_sc: ^Scope, at: tape.Node_Index, steps_len: int, frag_start: ^int) -> bool {
			next_sc := enter(r, cur_sc^, at)
			if r.err.kind != .None { return false }
			if next_sc.root != cur_sc.root || next_sc.source != cur_sc.source || next_sc.base != cur_sc.base {
				cur_sc^ = next_sc
				frag_start^ = steps_len
			}
			return true
		}
		parts, perr := spell.pointer_split(fragment, r.scratch)
		if perr != .None {
			msg := strings.concatenate({"has a fragment that is no JSON Pointer: it ", pointer_fault(perr)}, r.scratch)
			return 0, false, "", nil, with_resolution_chain(r, p, msg, target_doc, fragment)
		}
		doc := r.sources[sc.source]
		at, cur_sc, here := sc.root, sc, Position.Schema
		rd := tape.Reader{doc = doc}
		frag_steps := make([dynamic]tape.Step, 0, len(parts.tokens), r.scratch)
		frag_start := 0
		for name in parts.tokens {
			if here == .Schema && !step_scope(r, &cur_sc, at, len(frag_steps), &frag_start) {
				return 0, false, "", nil, ""
			}
			ok := false
			if doc.nodes[at].kind == .Array {
				if index, append_end, is_index := spell.array_index(name); is_index && !append_end {
					if el, ep := tape.element(rd, at, index); ep == .Found {
						at, ok = el, true
						append(&frag_steps, tape.Index(index))
					}
				}
			} else if doc.nodes[at].kind == .Object {
				if el, mok := member_named(r, cur_sc.source, doc, at, name); mok {
					at, ok = el, true
					append(&frag_steps, tape.Name(name))
				}
			}
			if !ok { return 0, false, "", nil, with_resolution_chain(r, p, "points at nothing", target_doc, fragment) }
			here = position_below(here, name, doc, at)
		}
		if here == .Schema && !step_scope(r, &cur_sc, at, len(frag_steps), &frag_start) {
			return 0, false, "", nil, ""
		}
		target_steps := frag_steps[frag_start:]
		saved_path := len(r.path)
		cur_sc.root_path_len = saved_path
		append(&r.path, ..target_steps)
		node := read_schema(r, cur_sc, at)
		resize(&r.path, saved_path)
		return node, false, cur_sc.base, target_steps, ""
	}
	anchor, named := r.anchors[strings.concatenate({sc.base, "#", fragment}, r.scratch)]
	if !named && sc.base != uri {
		anchor, named = r.anchors[strings.concatenate({uri, "#", fragment}, r.scratch)]
	}
	if !named { return 0, false, "", nil, with_resolution_chain(r, p, "names an anchor its resource does not have", target_doc, fragment) }
	return r.memo[anchor.site], anchor.late && p.late, anchor.base, anchor.target, ""
}

@(private = "file")
pointer_fault :: proc "contextless" (err: spell.Pointer_Error) -> string {
	switch err {
	case .Missing_Slash:  return "does not start with a slash"
	case .Bad_Escape:     return "has a ~ that is neither ~0 nor ~1"
	case .Out_Of_Memory:  return "ran out of memory"
	case .None:
	}
	return ""
}

// An object with at least this many members gets a name index for pointer steps, so a pointer into a large `$defs` map
// does not scan it once per step.
@(private = "file") INDEX_FROM :: 32

@(private = "file")
member_named :: proc(r: ^Reader, source: u32, doc: ^tape.Document, at: tape.Node_Index, name: string) -> (tape.Node_Index, bool) {
	if doc.nodes[at].kind != .Object { return doc_member(doc, at, name, dups_in(r, doc)) }
	key := [2]int{int(source), int(at)}
	index, built := r.indexes[key]
	if !built {
		if doc_length(r, {source, at}, "$ref") < INDEX_FROM { return doc_member(doc, at, name, dups_in(r, doc)) }
		index = make(map[string]tape.Node_Index, 32, r.scratch)
		rd := tape.Reader{doc = doc}
		it, p, err := tape.children(rd, at, r.scratch)
		if err == nil && p == .Found {
			for {
				k, v, cp := tape.next_child(rd, &it, dups_in(r, doc))
				if cp != .Found { break }
				if key_s, kok := doc_child_key_string(rd, it, k, r.scratch); kok { index[key_s] = v }
			}
		}
		tape.destroy_children(&it)
		r.indexes[key] = index
	}
	return index[name]
}

@(private = "file") Position :: enum { None, Schema, Map, List }

@(private = "file")
position_below :: proc(here: Position, name: string, doc: ^tape.Document, at: tape.Node_Index) -> Position {
	if here == .Map || here == .List { return .Schema }
	if here == .Schema {
		switch name {
		case "additionalProperties", "additionalItems", "contains", "not", "if", "then", "else", "propertyNames",
		     "unevaluatedItems", "unevaluatedProperties", "contentSchema":
			return .Schema
		case "items": return .List if doc.nodes[at].kind == .Array else .Schema
		case "properties", "patternProperties", "$defs", "definitions", "dependentSchemas", "dependencies": return .Map
		case "allOf", "anyOf", "oneOf", "prefixItems": return .List
		}
	}
	return .None
}

// Walks `doc` iteratively (bounded by `max_depth`, defaulting to 64 when `<= 0`) in schema-keyword positions (`position_below`) and
// calls `on_id` with each resolved non-fragment `$id` / heuristic `id` URI (without checking `$schema` for Draft 4) found at or below `tape.ROOT`.
each_document_id :: proc(
	doc: ^tape.Document,
	dups: tape.Duplicates,
	max_depth: int,
	alloc: runtime.Allocator,
	user: rawptr,
	on_id: proc(user: rawptr, uri: string),
) {
	if doc == nil || len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object || on_id == nil { return }
	eff_depth := max_depth if max_depth > 0 else 64
	Frame :: struct {
		it:         tape.Children,
		pos:        Position,
		base:       string,
		base_owned: bool,
	}
	rd := tape.Reader{doc = doc}
	stack, serr := make([dynamic]Frame, 0, 8, alloc)
	if serr != nil { return }
	defer {
		for &f in stack {
			tape.destroy_children(&f.it)
			if f.base_owned { delete(f.base, alloc) }
		}
		delete(stack)
	}

	enter_node :: proc(
		doc: ^tape.Document,
		rd: tape.Reader,
		dups: tape.Duplicates,
		at: tape.Node_Index,
		pos: Position,
		cur_base: string,
		eff_depth: int,
		stack: ^[dynamic]Frame,
		alloc: runtime.Allocator,
		user: rawptr,
		on_id: proc(user: rawptr, uri: string),
	) {
		if at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) { return }
		nk := doc.nodes[at].kind
		if (pos == .List && nk != .Array) || (pos != .List && nk != .Object) { return }
		next_base, next_owned := cur_base, false
		if pos == .Schema {
			head := scan_frame_head(doc, at, dups)
			id_node := head.dollar_id if head.dollar_id != tape.NO_NODE else head.id
			if id_node != tape.NO_NODE && uint(id_node) < uint(len(doc.nodes)) {
				id_tok := doc.nodes[id_node]
				if is_text(id_tok.kind) {
					id_buf: [256]u8 = ---
					if id_raw, id_owned, id_st := tape.decode_text(doc, id_tok, id_buf[:], alloc); id_st == .Ok {
						defer delete(id_owned, alloc)
						if len(id_raw) > 0 && id_raw[0] != '#' {
							resolved := uri_resolve(cur_base, id_raw, alloc)
							res_clean, _, _ := strings.partition(resolved, "#")
							if res_clean != "" {
								on_id(user, res_clean)
								next_base, next_owned = resolved, true
							} else {
								delete(resolved, alloc)
							}
						}
					}
				}
			}
		}
		if len(stack^) >= eff_depth {
			if next_owned { delete(next_base, alloc) }
			return
		}
		it, cp, cerr := tape.children(rd, at, alloc, dups)
		if cerr != nil || cp != .Found {
			if next_owned { delete(next_base, alloc) }
			return
		}
		if _, aerr := append(stack, Frame{it = it, pos = pos, base = next_base, base_owned = next_owned}); aerr != nil {
			tape.destroy_children(&it)
			if next_owned { delete(next_base, alloc) }
		}
	}

	enter_node(doc, rd, dups, tape.ROOT, .Schema, "", eff_depth, &stack, alloc, user, on_id)
	key_buf: [32]u8 = ---
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		ck, cv, cp := tape.next_child(rd, &f.it, dups)
		if cp != .Found {
			tape.destroy_children(&f.it)
			if f.base_owned { delete(f.base, alloc) }
			pop(&stack)
			continue
		}
		if cv == tape.NO_NODE || uint(cv) >= uint(len(doc.nodes)) { continue }
		cur_pos, cur_base := f.pos, f.base
		next_pos: Position
		if cur_pos == .Map || cur_pos == .List {
			next_pos = .Schema
		} else {
			if ck == tape.NO_NODE || uint(ck) >= uint(len(doc.nodes)) { continue }
			kstr, kok := tape.node_text(doc, doc.nodes[ck], key_buf[:])
			if !kok { continue }
			next_pos = position_below(cur_pos, kstr, doc, cv)
		}
		if next_pos != .None {
			enter_node(doc, rd, dups, cv, next_pos, cur_base, eff_depth, &stack, alloc, user, on_id)
		}
	}
}

@(private = "file")
enter :: proc(r: ^Reader, sc: Scope, at: tape.Node_Index) -> Scope {
	doc := r.sources[sc.source]
	if at == sc.root || doc.nodes[at].kind != .Object { return sc }
	inner_draft := sc.draft
	if sv, has_s := doc_member(doc, at, "$schema", dups_in(r, doc)); has_s {
		if s_uri, is_s := string_of(r, doc, sv); is_s {
			if d_found, _, why := dialect(r, uri_resolve(sc.base, s_uri, r.scratch)); why == "" { inner_draft = d_found }
		}
	}
	id, has := doc_member(doc, at, "id" if inner_draft == .D04 else "$id", dups_in(r, doc))
	if !has { return sc }
	text, is_text := string_of(r, doc, id)
	if !is_text || text == "" || text[0] == '#' { return sc }
	_ = read_schema(r, sc, at)
	base, _, _ := strings.partition(uri_resolve(sc.base, text, r.scratch), "#")
	if inner, found := r.resources[base]; found && inner.source == sc.source && inner.root == at { return inner }
	return sc
}

@(private = "file")
fetch :: proc(r: ^Reader, uri: string) -> (sc: Scope, found: bool) {
	if sc, found = r.resources[uri]; found { return }
	source := load(r, uri) or_return
	read_root(r, u32(source), tape.ROOT, uri)
	return r.resources[uri]
}

@(private = "file")
register_loaded_doc :: proc(r: ^Reader, uri: string, loaded_doc: tape.Document, owned: bool) -> (int, bool) {
	doc, derr := new(tape.Document, r.res.allocator)
	if derr != nil || doc == nil {
		if owned { ld := loaded_doc; tape.destroy_document(&ld) }
		fail_memory(r, {}, "$ref")
		return 0, false
	}
	doc^ = loaded_doc
	if _, aerr := append(&r.res.documents, Owned_Doc{doc = doc, owned = owned}); aerr != nil {
		if owned { tape.destroy_document(doc) }
		free(doc, r.res.allocator)
		fail_memory(r, {}, "$ref")
		return 0, false
	}
	idx, ok := push_source(r, doc, uri, r.current_source, "$ref")
	if !ok { return 0, false }
	r.loaded[uri] = idx
	return idx, true
}

// The reader of the vendored meta-schemas: `Options.meta`, else `Options.reader`, which must then read JSON text.
@(private = "file")
meta_reader :: proc(res: ^Resolver) -> Schema_Reader {
	return res.opts.meta if res.opts.meta.reads != nil else res.opts.reader
}

// A failed text read of a `$ref` document, reported with its cause, file and place unless an earlier error holds the read.
@(private = "file")
fail_read :: proc(r: ^Reader, uri, message: string, terr: tape.Error) {
	err := read_error("$ref", message, terr, r.err_alloc, uri)
	if r.err.kind == .None { r.err = err } else { error_destroy(&err) }
}

@(private = "file")
meta_entry :: proc(uri: string) -> (text: string, draft: Maybe(Draft), found: bool) {
	for m in META {
		if m.uri == uri { return m.text, m.draft, true }
	}
	return "", nil, false
}

@(private = "file")
load :: proc(r: ^Reader, uri: string) -> (int, bool) {
	if source, found := r.loaded[uri]; found { return source, true }
	opts := &r.res.opts
	if mtext, _, ok := meta_entry(uri); ok {
		// The text is rodata: the build borrows it and must not write to it.
		// Omits `opts^` intentionally so trusted vendored JSON bypasses caller `dups`/`budget`.
		built, terr := read_text(meta_reader(r.res), transmute([]u8)mtext, r.res.allocator)
		if terr != nil { fail_read(r, uri, "cannot read a vendored meta-schema: set Options.meta to a reader of JSON", terr); return 0, false }
		return register_loaded_doc(r, uri, built, true)
	}
	if opts.loader.load_doc != nil {
		loaded_doc, owned, ok, lerr := opts.loader.load_doc(opts.loader.data, uri, r.res.allocator)
		if lerr.kind != .None {
			if owned { ld := loaded_doc; tape.destroy_document(&ld) }
			if r.err.kind == .None {
				if lerr.file == "" && uri != "" {
					if lerr.allocator.procedure != nil {
						if fl, ferr := strings.clone(uri, lerr.allocator); ferr == nil {
							lerr.file = fl
						}
					} else {
						rebuilt := make_error(lerr.kind, lerr.keyword, lerr.message, lerr.at, lerr.path, r.err_alloc, uri)
						rebuilt.compile_err, rebuilt.tape_err = lerr.compile_err, lerr.tape_err
						lerr = rebuilt
					}
				}
				r.err = lerr
			} else {
				err_copy := lerr
				error_destroy(&err_copy)
			}
			return 0, false
		}
		if ok {
			if len(loaded_doc.nodes) == 0 {
				if owned { ld := loaded_doc; tape.destroy_document(&ld) }
				fail(r, {}, "$ref", "loaded schema document is empty")
				return 0, false
			}
			if loaded_doc.partial != nil {
				if owned { ld := loaded_doc; tape.destroy_document(&ld) }
				fail_kind(r, .Unsupported, {}, "$ref", "loaded schema document is a partial path-scan result")
				return 0, false
			}
			idx, rok := register_loaded_doc(r, uri, loaded_doc, owned)
			if rok { refuse_repeated_keys(r, idx) }
			return idx, rok
		}
	}
	if opts.loader.load_bytes != nil {
		if bytes, owned_bytes, ok := opts.loader.load_bytes(opts.loader.data, uri, r.res.allocator); ok {
			if owned_bytes {
				if _, aerr := append(&r.res.texts, bytes); aerr != nil {
					delete(bytes, r.res.allocator)
					fail_memory(r, {}, "$ref")
					return 0, false
				}
			}
			built, terr := read_text(opts.reader, bytes, r.res.allocator, opts^)
			if terr != nil { fail_read(r, uri, "cannot read the text a loader gave", terr); return 0, false }
			return register_loaded_doc(r, uri, built, true)
		}
	}
	return 0, false
}

// The document of schema text `src` read through `with`, borrowing `src`.
@(private)
read_text :: proc(with: Schema_Reader, src: []u8, allocator: runtime.Allocator, opts := Options{}) -> (tape.Document, tape.Error) {
	if with.format == nil || with.reads == nil || with.reads.build == nil { return {}, tape.Bad_Option{"reader"} }
	return with.reads.build(with.format, src, {dups = opts.dups, budget = opts.budget}, allocator)
}

@(private)
meta_draft_of :: proc(uri: string) -> (Draft, bool) {
	named, _, _ := strings.partition(uri, "#")
	if _, d, ok := meta_entry(named); ok { return d.? }
	return {}, false
}

@(private)
pick_meta_draft :: proc(r: ^Reader, named: string, inferred: Maybe(Draft)) -> Draft {
	if md, ok := meta_draft_of(named); ok { return md }
	if id, has := inferred.?; has { return id }
	return r.res.opts.draft.? or_else .D2020_12
}

@(private)
dialect :: proc(r: ^Reader, uri: string, depth := 0) -> (draft: Draft, vocab: Vocabs, why: string) {
	named, _, _ := strings.partition(uri, "#")
	if md, ok := meta_draft_of(named); ok { return md, ALL_VOCABS, "" }
	if depth > 4 {
		return {}, {}, "chains $schema through more than four meta-schemas"
	}
	source, at, found := 0, tape.ROOT, false
	if sc, embedded := r.resources[named]; embedded {
		source, at, found = int(sc.source), sc.root, true
	} else {
		source, found = load(r, named)
	}
	if !found { return {}, {}, "names a meta-schema that is neither a draft's nor provided by Ref_Loader" }
	doc := r.sources[source]
	draft, vocab = r.res.opts.draft.? or_else .D2020_12, ALL_VOCABS
	required, has_vocab := doc_member(doc, at, "$vocabulary", dups_in(r, doc))
	self_meta := false
	if parent, has := doc_member(doc, at, "$schema", dups_in(r, doc)); has {
		if text, tok := string_of(r, doc, parent); tok {
			parent_uri := uri_resolve(named, text, r.scratch)
			parent_named, _, _ := strings.partition(parent_uri, "#")
			if has_vocab && parent_named == named {
				self_meta = true
			} else {
				draft, vocab, why = dialect(r, parent_uri, depth + 1)
			}
		}
	}
	if has_vocab && why == "" {
		inferred: Maybe(Draft)
		vocab, inferred, why = vocabularies_of(r, doc, required)
		if self_meta && why == "" {
			draft = pick_meta_draft(r, named, inferred)
		}
	}
	return
}

@(private)
vocabularies_of :: proc(r: ^Reader, doc: ^tape.Document, v: tape.Node_Index) -> (vocab: Vocabs, inferred_draft: Maybe(Draft), why: string) {
	rd := tape.Reader{doc = doc}
	it, p, err := tape.children(rd, v, r.scratch)
	if err != nil || p != .Found { return {}, nil, "" }
	defer tape.destroy_children(&it)
	for {
		k, value, cp := tape.next_child(rd, &it, dups_in(r, doc))
		if cp != .Found { return }
		uri, uok := doc_child_key_string(rd, it, k, r.scratch)
		if !uok { continue }
		if set, known := vocabulary_of(uri); known {
			vocab += set
			if inferred_draft == nil {
				if strings.has_prefix(uri, VOCAB_URI_2019) {
					inferred_draft = .D2019_09
				} else if strings.has_prefix(uri, VOCAB_URI_2020) {
					inferred_draft = .D2020_12
				}
			}
			if uri == VOCAB_URI_2019 + "format" && doc.nodes[value].kind == .True { vocab += {.Format_Assert} }
		} else if doc.nodes[value].kind == .True {
			return {}, nil, "requires a vocabulary the reader does not know"
		}
	}
}
