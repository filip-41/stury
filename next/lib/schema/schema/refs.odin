// Reference resolution: the vendored meta-schemas (`#load`), the loaders that supply other documents, `$ref`,
// `$dynamicRef` and `$recursiveRef` targets, and detection of loops that run through references alone.
package schema

import "base:runtime"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private, rodata)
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

@(private)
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
pend :: proc(r: ^Reader, node: rules.Node_Index, site: Site, keyword, uri: string, late: bool) {
	append(&r.pending, Pending{node, uri, site, keyword, slice.clone(r.path[:], r.scratch), late})
}

@(private)
resolve_all :: proc(r: ^Reader) {
	for k := 0; k < len(r.pending) && r.err.kind == .None; k += 1 {
		p := r.pending[k]
		resize(&r.path, 0)
		append(&r.path, ..p.path)
		target, late, why := target_of(r, p)
		if why != "" { fail(r, p.site, p.keyword, why); return }
		if r.err.kind != .None { return }
		if !place_reference(&r.d.nodes[p.node], target, p.keyword, late) {
			fail(r, p.site, p.keyword, "is a second reference of its kind beside another")
			return
		}
	}
	if r.err.kind != .None { return }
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
		append(&r.path, ..p.path)
		fail(r, p.site, p.keyword, "leads back to itself through references and in-place subschemas alone")
		return
	}
}

@(private)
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
@(private)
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
		append(&members, root)
		append(&calls, Visit{root, starts[root]})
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
					append(&members, w)
					append(&calls, Visit{w, starts[w]})
				case open[w]: low[v] = min(low[v], order[w])
				}
				continue
			}
			if low[v] == order[v] {
				size := 0
				for from := len(members) - 1; ; from -= 1 { size += 1; if members[from] == v { break } }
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

@(private)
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

@(private)
subschemas :: proc(d: ^rules.Description, node: rules.Node_Index, out: ^[dynamic]rules.Node_Index, in_place: bool) {
	n := &d.nodes[node]
	if y, has := n.dynamic_ref.?; has && .Dynamic_Static not_in n.spelled {
		for a in d.anchors {
			if a.node == y {
				for b in d.anchors { if b.name == a.name { append(out, b.node) } }
			}
		}
	}
	rules.node_children(d, n, out, in_place)
}

@(private)
target_of :: proc(r: ^Reader, p: Pending) -> (rules.Node_Index, bool, string) {
	uri, _, raw := strings.partition(p.uri, "#")
	fragment, _, decoded := percent_decode(raw, r.scratch)
	if !decoded { return 0, false, "has a fragment with a broken escape" }
	sc, found := fetch(r, uri)
	if !found { return 0, false, strings.concatenate({"names ", uri, ", which is not in the schema or VFS loader"}, r.scratch) }
	if fragment == "" { return r.memo[{sc.source, sc.root}], false, "" }
	if fragment[0] == '/' {
		tokens, ptr_why := parse_json_pointer(fragment, r.scratch)
		if ptr_why != "" { return 0, false, strings.concatenate({"has a fragment that is no JSON Pointer: it ", ptr_why}, r.scratch) }
		doc := r.sources[sc.source]
		at, cur_sc, here := sc.root, sc, Position.Schema
		rd := tape.Reader{doc = doc}
		for tok in tokens {
			if here == .Schema { cur_sc = enter(r, cur_sc, at) }
			ok := false
			if doc.nodes[at].kind == .Array {
				if tok.has_index {
					if el, ep := tape.element(rd, at, tok.index); ep == .Found { at, ok = el, true }
				}
			} else if doc.nodes[at].kind == .Object {
				at, ok = member_named(r, cur_sc.source, doc, at, tok.name)
			}
			if !ok { return 0, false, "points at nothing" }
			here = position_below(here, tok.name, doc, at)
		}
		return read_schema(r, cur_sc, at), false, ""
	}
	anchor, named := r.anchors[strings.concatenate({uri, "#", fragment}, r.scratch)]
	if !named { return 0, false, "names an anchor its resource does not have" }
	return r.memo[anchor.site], anchor.late && p.late, ""
}

// A step of a JSON Pointer (RFC 6901): the unescaped name, and the array index it spells when it is one.
@(private)
Pointer_Token :: struct {
	name:      string,
	index:     int,
	has_index: bool,
}

// The steps of the pointer `ptr`, or why it is none. A name borrows `ptr` unless it has an escape, which `allocator` holds.
@(private, require_results)
parse_json_pointer :: proc(ptr: string, allocator: runtime.Allocator) -> (tokens: []Pointer_Token, why: string) {
	if ptr == "" { return nil, "" }
	if ptr[0] != '/' { return nil, "does not start with a slash" }
	out := make([dynamic]Pointer_Token, allocator)
	rest := ptr[1:]
	for {
		slash := strings.index_byte(rest, '/')
		name, name_why := decode_pointer_token(rest if slash < 0 else rest[:slash], allocator)
		if name_why != "" { return nil, name_why }
		idx, is_idx := parse_array_index(name)
		append(&out, Pointer_Token{name = name, index = idx, has_index = is_idx})
		if slash < 0 { break }
		rest = rest[slash + 1:]
	}
	return out[:], ""
}

@(private, require_results)
decode_pointer_token :: proc(raw: string, allocator: runtime.Allocator) -> (string, string) {
	if strings.index_byte(raw, '~') < 0 { return raw, "" }
	out, err := make([dynamic]u8, 0, len(raw), allocator)
	if err != nil { return "", "ran out of memory" }
	for i := 0; i < len(raw); i += 1 {
		if raw[i] != '~' { append(&out, raw[i]); continue }
		if i + 1 >= len(raw) || (raw[i + 1] != '0' && raw[i + 1] != '1') { return "", "has a ~ that is neither ~0 nor ~1" }
		append(&out, '~' if raw[i + 1] == '0' else '/')
		i += 1
	}
	return string(out[:]), ""
}

@(private, require_results)
parse_array_index :: proc(s: string) -> (int, bool) {
	if s == "0" { return 0, true }
	if len(s) == 0 || s[0] < '1' || s[0] > '9' { return 0, false }
	for c in transmute([]u8)s { if c < '0' || c > '9' { return 0, false } }
	v, ok := strconv.parse_int(s, 10)
	return v, ok && v >= 0
}

// An object with at least this many members gets a name index for pointer steps, so a pointer into a large `$defs` map
// does not scan it once per step.
@(private) INDEX_FROM :: 32

@(private)
member_named :: proc(r: ^Reader, source: u32, doc: ^tape.Document, at: tape.Node_Index, name: string) -> (tape.Node_Index, bool) {
	if doc.nodes[at].kind != .Object || doc_length(r, {source, at}, "$ref") < INDEX_FROM { return doc_member(doc, at, name, dups_in(r, doc)) }
	index, built := r.indexes[{int(source), int(at)}]
	if !built {
		index = make(map[string]tape.Node_Index, 32, r.scratch)
		rd := tape.Reader{doc = doc}
		it, p, err := tape.children(rd, at, r.scratch)
		if err == nil && p == .Found {
			for {
				k, v, cp := tape.next_child(rd, &it, dups_in(r, doc))
				if cp != .Found { break }
				if key, kok := doc_child_key_string(rd, it, k, r.scratch); kok { index[key] = v }
			}
		}
		tape.destroy_children(&it)
		r.indexes[{int(source), int(at)}] = index
	}
	return index[name]
}

@(private) Position :: enum { None, Schema, Map, List }

@(private)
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

@(private)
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

@(private)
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
	append(&r.sources, doc)
	idx := len(r.sources) - 1
	r.loaded[uri] = idx
	return idx, true
}

// The reader of the vendored meta-schemas: `Options.meta`, else `Options.reader`, which must then read JSON text.
@(private = "file")
meta_reader :: proc(res: ^Resolver) -> Schema_Reader {
	return res.opts.meta if res.opts.meta.reads != nil else res.opts.reader
}

// A failed text read of a `$ref` document, reported with its cause and place unless an earlier error holds the read.
@(private = "file")
fail_read :: proc(r: ^Reader, message: string, terr: tape.Error) {
	err := read_error("$ref", message, terr, r.err_alloc)
	if r.err.kind == .None { r.err = err } else { error_destroy(&err) }
}

@(private)
load :: proc(r: ^Reader, uri: string) -> (int, bool) {
	if source, found := r.loaded[uri]; found { return source, true }
	opts := &r.res.opts
	for m in META {
		if m.uri != uri { continue }
		// The text is rodata: the build borrows it and must not write to it.
		built, terr := read_text(meta_reader(r.res), transmute([]u8)m.text, r.res.allocator)
		if terr != nil { fail_read(r, "cannot read a vendored meta-schema: set Options.meta to a reader of JSON", terr); return 0, false }
		return register_loaded_doc(r, uri, built, true)
	}
	if opts.loader.load_doc != nil {
		loaded_doc, owned, ok, lerr := opts.loader.load_doc(opts.loader.data, uri, r.res.allocator)
		if lerr.kind != .None {
			if owned { ld := loaded_doc; tape.destroy_document(&ld) }
			if r.err.kind == .None { r.err = lerr } else { err_copy := lerr; error_destroy(&err_copy) }
			return 0, false
		}
		if ok {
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
			if terr != nil { fail_read(r, "cannot read the text a loader gave", terr); return 0, false }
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
dialect :: proc(r: ^Reader, uri: string, depth := 0) -> (draft: Draft, vocab: Vocabs, why: string) {
	named, _, _ := strings.partition(uri, "#")
	for m in META {
		if d, is_draft := m.draft.?; is_draft && m.uri == named { return d, ALL_VOCABS, "" }
	}
	source, at, found := 0, tape.ROOT, false
	if sc, embedded := r.resources[named]; embedded {
		source, at, found = int(sc.source), sc.root, true
	} else if depth > 4 {
		return {}, {}, "chains $schema through more than four meta-schemas"
	} else {
		source, found = load(r, named)
	}
	if !found { return {}, {}, "names a meta-schema that is neither a draft's nor provided by the VFS loader" }
	doc := r.sources[source]
	draft, vocab = r.res.opts.draft.? or_else .D2020_12, ALL_VOCABS
	if parent, has := doc_member(doc, at, "$schema", dups_in(r, doc)); has {
		if text, tok := string_of(r, doc, parent); tok { draft, vocab, why = dialect(r, uri_resolve(named, text, r.scratch), depth + 1) }
	}
	if required, has := doc_member(doc, at, "$vocabulary", dups_in(r, doc)); has && why == "" { vocab, why = vocabularies_of(r, doc, required) }
	return
}

@(private)
vocabularies_of :: proc(r: ^Reader, doc: ^tape.Document, v: tape.Node_Index) -> (vocab: Vocabs, why: string) {
	rd := tape.Reader{doc = doc}
	it, p, err := tape.children(rd, v, r.scratch)
	if err != nil || p != .Found { return {}, "" }
	defer tape.destroy_children(&it)
	for {
		k, value, cp := tape.next_child(rd, &it, dups_in(r, doc))
		if cp != .Found { return }
		uri, uok := doc_node_string(doc, k, r.scratch)
		if !uok { continue }
		if set, known := vocabulary_of(uri); known {
			vocab += set
			if uri == VOCAB_URI_2019 + "format" && doc.nodes[value].kind == .True { vocab += {.Format_Assert} }
		} else if doc.nodes[value].kind == .True {
			return {}, "requires a vocabulary the reader does not know"
		}
	}
}
