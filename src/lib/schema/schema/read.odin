// Reads a schema (Draft 4, 6, 7, 2019-09 or 2020-12) from a `tape.Document` of any format into a `rules.Description`.
// Schemas nest through an explicit frame stack (`Reader.frames`), not native recursion, so depth costs heap, not stack.
package schema

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
Site :: struct {
	source: u32,
	at:     tape.Node_Index,
}

@(private)
Scope :: struct {
	source:        u32,
	base:          string,
	draft:         Draft,
	vocab:         Vocabs,
	root:          tape.Node_Index,
	resource:      rules.Node_Index,
	root_path_len: int,
	boolean:       bool,
}

@(private)
Anchor_Site :: struct {
	site:   Site,
	late:   bool,
	base:   string,
	target: []tape.Step,
}

@(private)
Pending :: struct {
	node:     rules.Node_Index,
	uri:      string,
	raw_ref:  string,
	site:     Site,
	keyword:  string,
	path:     []tape.Step,
	rel_path: []tape.Step,
	owner:    string,
	late:     bool,
}

@(private)
Reader :: struct {
	d:              ^rules.Description,
	res:            ^Resolver,
	arena:          mem.Dynamic_Arena,
	scratch:        runtime.Allocator,
	err_alloc:      runtime.Allocator,
	sources:        [dynamic]^tape.Document,
	source_uris:    [dynamic]string,
	source_parent:  [dynamic]int,
	current_source: int,
	loaded:         map[string]int,
	memo:      map[Site]rules.Node_Index,
	resources: map[string]Scope,
	anchors:   map[string]Anchor_Site,
	pending:   [dynamic]Pending,
	indexes:   map[[2]int]map[string]tape.Node_Index,
	anything:  Maybe(rules.Node_Index),
	path:      [dynamic]tape.Step,
	frames:    [dynamic]Frame,
	steps:           u64, // the subschemas opened, against `Budget.steps`
	err:             Error,
	root_draft:      Draft,
	declared_schema: bool,
	schema_uri:      string,
	// The read's own allocations: one it refused may have left a list short, so the read fails then.
	noted:     ^hook.Refused_Gate,
	budget:    ^hook.Memory_Budget,
}

// Reads the schema at `node` of `doc` into a description. `res` carries the options and keeps the documents the read
// loaded, so it must outlive the description: values of `const`, `default`, `enum` and `examples` view them.
@(private, require_results)
read :: proc(doc: ^tape.Document, node: tape.Node_Index, res: ^Resolver, allocator := context.allocator) -> (rules.Description, Draft, bool, Error) {
	if doc == nil || len(doc.nodes) == 0 || uint(node) >= uint(len(doc.nodes)) {
		return {}, {}, false, make_error(.Bad_Option, "document", "schema document is empty", allocator = allocator)
	}
	if doc.partial != nil {
		return {}, {}, false, make_error(.Unsupported, "document", "schema document is a partial path-scan result", allocator = allocator)
	}
	if res.allocator.procedure == nil { res.allocator = allocator }
	res.documents.allocator, res.texts.allocator = res.allocator, res.allocator

	// Held on the heap: the description returned must not hold the address of a local.
	budget_at: ^hook.Memory_Budget
	backing := allocator
	if limit := res.opts.budget.memory; limit > 0 {
		b, berr := new(hook.Memory_Budget, allocator)
		if berr != nil || b == nil { return {}, {}, false, {kind = .No_Memory} }
		b^ = {backing = allocator, limit = limit}
		budget_at = b
		backing = hook.memory_budget(b)
	}
	defer if budget_at != nil { free(budget_at, allocator) }

	noted_at, nerr := new(hook.Refused_Gate, allocator)
	if nerr != nil || noted_at == nil { return {}, {}, false, {kind = .No_Memory} }
	defer free(noted_at, allocator)
	noted_at.backing = backing
	noted := hook.refused_gate(noted_at)
	d := rules.Description {
		nodes     = make([dynamic]rules.Node, noted),
		arrays    = make([dynamic]rules.Array, noted),
		objects   = make([dynamic]rules.Object, noted),
		texts     = make([dynamic]string, noted),
		anchors   = make([dynamic]rules.Anchor, noted),
		names     = make(map[rules.Node_Index]string, noted),
		bases     = make([dynamic]rules.Base, noted),
		allocator = noted,
	}
	r := Reader{d = &d, res = res, err_alloc = allocator, noted = noted_at, budget = budget_at, root_draft = res.opts.draft.? or_else .D2020_12}
	if limit := res.opts.budget.memory; limit > 0 {
		arena_block := int(min(u64(64 * 1024), max(limit / 2, 256)))
		mem.dynamic_arena_init(&r.arena, noted, noted, block_size = arena_block, out_band_size = max(arena_block / 4, 64))
	} else {
		mem.dynamic_arena_init(&r.arena, noted, noted)
	}
	defer mem.dynamic_arena_destroy(&r.arena)
	r.scratch = mem.dynamic_arena_allocator(&r.arena)

	r.sources.allocator, r.source_uris.allocator, r.source_parent.allocator, r.pending.allocator, r.path.allocator, r.frames.allocator = r.scratch, r.scratch, r.scratch, r.scratch, r.scratch, r.scratch
	r.loaded = make(map[string]int, 8, r.scratch)
	r.memo = make(map[Site]rules.Node_Index, 32, r.scratch)
	r.resources = make(map[string]Scope, 8, r.scratch)
	r.anchors = make(map[string]Anchor_Site, 8, r.scratch)
	r.indexes = make(map[[2]int]map[string]tape.Node_Index, 4, r.scratch)

	base := res.opts.base
	norm_base := uri_resolve(base, "", r.scratch) if base != "" else ""
	if _, aerr := append(&r.sources, doc); aerr != nil || r.noted.refused {
		fail_memory(&r, {}, "")
		rules.description_destroy(&d)
		return {}, {}, false, r.err
	}
	if _, uerr := append(&r.source_uris, ""); uerr != nil || r.noted.refused {
		fail_memory(&r, {}, "")
		rules.description_destroy(&d)
		return {}, {}, false, r.err
	}
	if _, perr := append(&r.source_parent, -1); perr != nil || r.noted.refused {
		fail_memory(&r, {}, "")
		rules.description_destroy(&d)
		return {}, {}, false, r.err
	}
	refuse_repeated_keys(&r, 0)
	read_root(&r, 0, node, norm_base)
	if r.err.kind == .None { resolve_all(&r) }
	if r.err.kind == .None && r.declared_schema && r.schema_uri != "" {
		d.ext = rules.Json_Schema_Ext{schema_uri = keep(&r, r.schema_uri)}
	}
	if r.noted.refused { fail_memory(&r, {}, "") }
	if r.err.kind != .None {
		rules.description_destroy(&d)
		return {}, {}, false, r.err
	}
	d.nodes.allocator, d.arrays.allocator, d.objects.allocator, d.texts.allocator = allocator, allocator, allocator, allocator
	d.anchors.allocator, d.names.allocator, d.bases.allocator, d.allocator = allocator, allocator, allocator, allocator
	d.roots.allocator, d.owned_values.allocator = allocator, allocator
	return d, r.root_draft, r.declared_schema, {}
}

@(private)
read_root :: proc(r: ^Reader, source: u32, at: tape.Node_Index, uri: string) {
	sc := Scope{
		source        = source,
		base          = uri,
		draft         = r.res.opts.draft.? or_else .D2020_12,
		vocab         = ALL_VOCABS,
		root          = at,
		resource      = rules.Node_Index(len(r.d.nodes)),
		root_path_len = len(r.path),
	}
	_ = read_schema(r, sc, at)
	if r.err.kind == .None && uri != "" && uri not_in r.resources {
		register_resource(r, sc, uri)
	}
}

@(private)
read_schema :: proc(r: ^Reader, sc: Scope, at: tape.Node_Index, steps: ..tape.Step) -> rules.Node_Index {
	i, opened := schema_enter(r, sc, at, steps)
	if !opened { return i }
	for base := len(r.frames) - 1; len(r.frames) > base; {
		if r.noted.refused { fail_memory(r, {}, "") }
		if r.err.kind == .None {
			frame_step(r)
			continue
		}
		f := pop(&r.frames)
		if f.it_open { tape.destroy_children(&f.it) }
		// Stored so that the description's destroy frees the lists the node already owns.
		if int(f.i) < len(r.d.nodes) { r.d.nodes[f.i] = f.n }
		for x in f.sh.dependents { delete(x.required, r.d.allocator) }
		resize(&r.path, f.path)
	}
	return i
}

@(private = "file")
schema_enter :: proc(r: ^Reader, sc: Scope, at: tape.Node_Index, steps: []tape.Step) -> (i: rules.Node_Index, opened: bool) {
	if r.err.kind != .None { return 0, false }
	site := Site{sc.source, at}
	if known, ok := r.memo[site]; ok { return known, false }
	path := len(r.path)
	if _, perr := append(&r.path, ..steps); perr != nil {
		fail_memory(r, site, "")
		return 0, false
	}
	i = rules.Node_Index(len(r.d.nodes))
	if b := r.res.opts.budget; b.nodes > 0 && len(r.d.nodes) >= int(b.nodes) {
		fail_budget(r, site, .Nodes)
		resize(&r.path, path)
		return 0, false
	}
	if _, nerr := append(&r.d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, resource = sc.resource}); nerr != nil {
		fail_memory(r, site, "")
		resize(&r.path, path)
		return 0, false
	}
	r.memo[site] = i
	k := r.sources[sc.source].nodes[at].kind
	#partial switch k {
	case .True, .False:
		if sc.draft == .D04 && !sc.boolean {
			fail(r, site, "schema", "is a boolean, which draft 4 takes only as additionalProperties and additionalItems")
		}
		r.d.nodes[i].kinds = {} if k == .False else rules.EVERY_KIND
	case .Object:
		if frame_open(r, sc, at, i, path) { return i, true }
	case:
		fail(r, site, "schema", "must be an object or a boolean")
	}
	resize(&r.path, path)
	return i, false
}

@(private)
Shape :: struct {
	members:    [dynamic]rules.Member,
	required:   [dynamic]string,
	patterns:   [dynamic]rules.Pattern,
	dependents: [dynamic]rules.Dependent,
	prefix:     [dynamic]rules.Node_Index,
	object:     rules.Object,
	array:      rules.Array,
	is_object:  bool,
	is_array:   bool,
}

// One schema object being read. Its members are visited in order: a keyword that holds sub-schemas (`properties`,
// `allOf`, `not`, ...) queues them in `subs` and sets `keyword`, and the frame then reads one sub-schema per step
// before it takes the next member.
@(private)
Frame :: struct {
	sc:         Scope,
	at:         tape.Node_Index,
	i:          rules.Node_Index,
	path:       int,
	n:          rules.Node,
	sh:         Shape,
	it:         tape.Children,
	it_open:    bool,
	dups:       tape.Duplicates,
	overridden: bool,
	alias_uri:  string,
	keyword:    Keyword,
	subs:       [dynamic]Sub,
	next:       int,
	list:       [dynamic]rules.Node_Index,
}

// A sub-schema a keyword queued: its node, its key under `properties` and the like, and the path step it adds.
// `boolean` allows a boolean schema in draft 4, `stepped` says `step` is part of the path.
@(private)
Sub :: struct {
	v:       tape.Node_Index,
	key:     string,
	step:    tape.Step,
	stepped: bool,
	boolean: bool,
}

@(private = "file")
frame_open :: proc(r: ^Reader, sc: Scope, at: tape.Node_Index, i: rules.Node_Index, path: int) -> bool {
	doc := r.sources[sc.source]
	dups := dups_in(r, doc)
	sc := sc
	sc.boolean = false
	head := scan_frame_head(doc, at, dups)
	if head.schema != tape.NO_NODE && is_resource_root(r, sc, at) {
		uri, text_ok := string_of(r, doc, head.schema)
		if !text_ok { fail(r, {sc.source, head.schema}, "$schema", "must be a string"); return false }
		resolved_schema := uri_resolve(sc.base, uri, r.scratch)
		self_meta := false
		vocab_node: tape.Node_Index = tape.NO_NODE
		s_named := ""
		if head.dollar_id != tape.NO_NODE {
			if id_uri, id_ok := string_of(r, doc, head.dollar_id); id_ok {
				s_named, _, _ = strings.partition(resolved_schema, "#")
				i_named, _, _ := strings.partition(uri_resolve(sc.base, id_uri, r.scratch), "#")
				if s_named != "" && s_named == i_named {
					if vnode, has_v := doc_member(doc, at, "$vocabulary", dups); has_v {
						self_meta = true
						vocab_node = vnode
					}
				}
			}
		}
		if self_meta {
			vocab, inferred_draft, why := vocabularies_of(r, doc, vocab_node)
			if why != "" { fail(r, {sc.source, head.schema}, "$schema", why); return false }
			if md, ok := meta_draft_of(s_named); ok {
				sc.draft = md
			} else if id, has_id := inferred_draft.?; has_id {
				sc.draft = id
			} else {
				sc.draft = r.res.opts.draft.? or_else .D2020_12
			}
			sc.vocab = vocab
		} else {
			draft, vocab, why := dialect(r, resolved_schema)
			if why != "" { fail(r, {sc.source, head.schema}, "$schema", why); return false }
			sc.draft, sc.vocab = draft, vocab
		}
		if i == 0 {
			r.declared_schema = true
			r.schema_uri = resolved_schema
		}
	}
	if i == 0 { r.root_draft = sc.draft }
	overridden := sc.draft <= .D07 && head.ref != tape.NO_NODE && is_text(doc.nodes[head.ref].kind)
	retrieved, starts := sc.base, at == sc.root
	if !overridden {
		id_v := head.id if sc.draft == .D04 else head.dollar_id
		if id_v != tape.NO_NODE {
			read_id_value(r, &sc, at, i, "id" if sc.draft == .D04 else "$id", id_v)
			if r.err.kind != .None { return false }
		}
	}
	if i == 0 && sc.base != "" { r.d.uri = keep(r, sc.base) }
	alias_uri := ""
	if sc.root == at {
		register_resource(r, sc, sc.base)
		if starts && retrieved != sc.base && retrieved != "" { alias_uri = retrieved }
		if r.err.kind != .None { return false }
	}
	r.steps += 1
	if b := r.res.opts.budget; (b.depth > 0 && len(r.frames) >= int(b.depth)) || (b.steps > 0 && r.steps > b.steps) {
		fail_budget(r, {sc.source, at}, .Depth if b.depth > 0 && len(r.frames) >= int(b.depth) else .Steps)
		return false
	}
	it, p, err := tape.children({doc = doc}, at, r.scratch)
	if err != nil { fail_memory(r, {sc.source, at}, "schema"); return false }
	sh := Shape {
		members    = make([dynamic]rules.Member, r.scratch),
		required   = make([dynamic]string, r.scratch),
		patterns   = make([dynamic]rules.Pattern, r.scratch),
		dependents = make([dynamic]rules.Dependent, r.scratch),
		prefix     = make([dynamic]rules.Node_Index, r.scratch),
		object     = {additional = rules.NONE, keys = rules.NONE},
		array      = {items = rules.NONE},
	}
	if _, aerr := append(&r.frames, Frame{
		sc = sc, at = at, i = i, path = path,
		n = {kinds = rules.EVERY_KIND, array = -1, object = -1, resource = sc.resource},
		sh = sh, it = it, it_open = p == .Found, dups = dups, overridden = overridden, alias_uri = alias_uri,
		subs = make([dynamic]Sub, r.scratch), list = make([dynamic]rules.Node_Index, r.scratch),
	}); aerr != nil {
		if p == .Found { tape.destroy_children(&it) }
		fail_memory(r, {sc.source, at}, "")
		return false
	}
	return true
}

// Advances the innermost frame by one unit of work: reads the next sub-schema its open keyword queued, closes that
// keyword when none is left, or else takes the next member of the schema object and finishes the frame after the last.
@(private = "file")
frame_step :: #force_no_inline proc(r: ^Reader) {
	at := len(r.frames) - 1
	f := &r.frames[at]
	if f.keyword != .None {
		if f.next == len(f.subs) {
			keyword_close(r, f)
			f.keyword = .None
			pop(&r.path)
			return
		}
		sub := f.subs[f.next]
		f.next += 1
		if !sub_before(r, f, sub) { return }
		sc := f.sc
		sc.boolean = sub.boolean
		steps := [1]tape.Step{sub.step}
		i, _ := schema_enter(r, sc, sub.v, steps[:1 if sub.stepped else 0])
		sub_read(r, &r.frames[at], sub, i)
		return
	}
	rd := tape.Reader{doc = r.sources[f.sc.source]}
	k, v: tape.Node_Index
	p: tape.Presence
	if f.it_open { k, v, p = tape.next_child(rd, &f.it, f.dups) }
	if p != .Found {
		if f.it_open { tape.destroy_children(&f.it); f.it_open = false }
		finish_blocks(r, &f.n, &f.sh)
		r.d.nodes[f.i] = f.n
		if f.alias_uri != "" && f.alias_uri not_in r.resources {
			register_resource(r, f.sc, f.alias_uri)
		}
		resize(&r.path, f.path)
		pop(&r.frames)
		return
	}
	kw := keyword_at(rd, f.it, k)
	if !keyword_in(kw, f.sc.draft, f.sc.vocab) || (f.overridden && kw != .Ref && kw != .Defs && kw != .Definitions) { return }
	if _, perr := append(&r.path, tape.Name(KEYWORDS[kw].name)); perr != nil {
		fail_memory(r, {f.sc.source, v}, KEYWORDS[kw].name)
		return
	}
	if !keyword_open(r, f, kw, v) {
		read_keyword(r, f, kw, v)
		pop(&r.path)
	}
}

// The keyword spelled by member key `k`, decoded in a stack buffer. A key too long for it is no keyword.
@(private = "file")
keyword_at :: proc(rd: tape.Reader, it: tape.Children, k: tape.Node_Index) -> Keyword {
	t, ok := doc_child_key_token(rd, it, k)
	if !ok || (t.kind != .String && t.kind != .Plain && t.role != .Key) { return .None }
	buf: [128]u8 = ---
	text, decoded := tape.node_text(rd.doc, t, buf[:])
	return keyword_of(text) if decoded else .None
}

@(private = "file")
keyword_open :: proc(r: ^Reader, f: ^Frame, kw: Keyword, v: tape.Node_Index) -> bool {
	sc := f.sc
	doc := r.sources[sc.source]
	clear(&f.subs)
	clear(&f.list)
	f.next = 0
	name := KEYWORDS[kw].name
	#partial switch kw {
	case .Defs, .Definitions, .Properties, .Pattern_Properties, .Dependent_Schemas, .Dependent_Required, .Dependencies:
		if kw != .Defs && kw != .Definitions { f.sh.is_object = true }
		if kw == .Dependent_Schemas || kw == .Dependent_Required || kw == .Dependencies { f.sh.object.dependencies = kw == .Dependencies }
		subs_of_members(r, f, v, name)
	case .Prefix_Items, .Items:
		f.sh.is_array = true
		if kw == .Prefix_Items || (doc.nodes[v].kind == .Array && sc.draft != .D2020_12) {
			f.sh.array.tuple = kw == .Items
			subs_of_array(r, f, v, name)
		} else {
			append(&f.subs, Sub{v = v})
		}
	case .All_Of, .Any_Of, .One_Of:
		subs_of_array(r, f, v, name)
	case .Additional_Items:
		if items, ok := doc_member(doc, f.at, "items", dups_in(r, doc)); ok && doc.nodes[items].kind == .Array {
			f.sh.is_array = true
			append(&f.subs, Sub{v = v, boolean = true})
		}
	case .Contains:
		f.sh.is_array = true
		append(&f.subs, Sub{v = v})
	case .Additional_Properties, .Property_Names:
		f.sh.is_object = true
		append(&f.subs, Sub{v = v, boolean = kw == .Additional_Properties})
	case .If, .Then, .Else, .Not, .Unevaluated_Items, .Unevaluated_Properties:
		append(&f.subs, Sub{v = v})
	case:
		return false
	}
	f.keyword = kw
	return true
}

@(private = "file")
sub_before :: proc(r: ^Reader, f: ^Frame, sub: Sub) -> bool {
	name := KEYWORDS[f.keyword].name
	#partial switch f.keyword {
	case .Pattern_Properties:
		if why := pattern_refusal(r, sub.key); why != "" {
			fail(r, {f.sc.source, sub.v}, name, strings.concatenate({"holds a name that is no regular expression: ", why}, r.scratch))
			return false
		}
	case .Dependent_Schemas, .Dependent_Required, .Dependencies:
		names := r.sources[f.sc.source].nodes[sub.v].kind == .Array
		if (names && f.keyword == .Dependent_Schemas) || (!names && f.keyword == .Dependent_Required) {
			fail(r, {f.sc.source, sub.v}, name, "holds a value its keyword does not take")
			return false
		}
		if names {
			if required, ok := strings_of(r, f.sc, sub.v, name); ok {
				if _, aerr := append(&f.sh.dependents, rules.Dependent{name = keep(r, sub.key), required = required}); aerr != nil {
					delete(required, r.d.allocator)
				}
			}
			return false
		}
	}
	return true
}

@(private = "file")
sub_read :: proc(r: ^Reader, f: ^Frame, sub: Sub, i: rules.Node_Index) {
	#partial switch f.keyword {
	case .Defs, .Definitions: named(r, i, sub.key)
	case .Properties:           append(&f.sh.members, rules.Member{name = keep(r, sub.key), node = i})
	case .Pattern_Properties:    append(&f.sh.patterns, rules.Pattern{expression = keep(r, sub.key), node = i})
	case .Dependent_Schemas, .Dependent_Required, .Dependencies:
		append(&f.sh.dependents, rules.Dependent{name = keep(r, sub.key), node = i})
	case .Prefix_Items, .Items, .All_Of, .Any_Of, .One_Of:
		if sub.stepped { append(&f.list, i) } else { f.sh.array.items = i }
	case .Additional_Items:       f.sh.array.items = i
	case .Contains:              f.sh.array.contains = i
	case .Additional_Properties:  f.sh.object.additional = i
	case .Property_Names:         f.sh.object.keys = i
	case .If:                    f.n.cond.test = i
	case .Then:                  f.n.cond.then = i
	case .Else:                  f.n.cond.other = i
	case .Not:                   f.n.not = i
	case .Unevaluated_Items:      f.n.unevaluated_items = i
	case .Unevaluated_Properties: f.n.unevaluated_properties = i
	}
}

@(private = "file")
keyword_close :: proc(r: ^Reader, f: ^Frame) {
	#partial switch f.keyword {
	case .Prefix_Items, .Items: append(&f.sh.prefix, ..f.list[:])
	case .Contains:             f.sh.array.evaluates_contains = f.sc.draft >= .D2020_12
	case .All_Of:                f.n.all_of = own(r, f.list[:])
	case .Any_Of:                f.n.any_of = own(r, f.list[:])
	case .One_Of:                f.n.one_of = own(r, f.list[:])
	}
}

@(private = "file")
finish_blocks :: proc(r: ^Reader, n: ^rules.Node, sh: ^Shape) {
	d := r.d
	if n.cond.test == nil { n.cond = {} }
	if sh.array.contains == nil { sh.array.min_contains, sh.array.max_contains = nil, nil }
	if sh.is_array {
		sh.array.prefix = own(r, sh.prefix[:])
		n.array = i32(len(d.arrays))
		if _, aerr := append(&d.arrays, sh.array); aerr != nil {
			delete(sh.array.prefix, d.allocator)
			n.array = -1
		}
	}
	if len(sh.required) > 0 {
		names := member_names(sh.members[:], r.scratch)
		for req in sh.required {
			if k := first_named(&names, req); k >= 0 {
				for ; k >= 0; k = next_named(&names, k) { sh.members[k].required = true }
			} else {
				names.first[req] = len(sh.members)
				append(&names.next, -1)
				append(&sh.members, rules.Member{name = req, node = any_node(r), required = true, only_required = true})
			}
		}
	}
	if sh.is_object {
		sh.object.members = own(r, sh.members[:])
		sh.object.patterns = own(r, sh.patterns[:])
		sh.object.dependents = own(r, sh.dependents[:])
		if sh.object.dependents == nil { for x in sh.dependents { delete(x.required, d.allocator) } }
		n.object = i32(len(d.objects))
		if _, aerr := append(&d.objects, sh.object); aerr != nil {
			delete(sh.object.members, d.allocator)
			delete(sh.object.patterns, d.allocator)
			for x in sh.object.dependents { delete(x.required, d.allocator) }
			delete(sh.object.dependents, d.allocator)
			n.object = -1
		}
	}
}

@(private)
fail :: proc(r: ^Reader, site: Site, keyword, why: string) {
	if r.noted != nil && r.noted.refused { fail_memory(r, site, keyword); return }
	fail_kind(r, .Bad_Schema, site, keyword, why)
}

// Fails the read at `site` for the budget limit `kind`, keeping it as the error's `tape.Exceeded`.
@(private = "file")
fail_budget :: proc(r: ^Reader, site: Site, kind: tape.Budget_Kind) {
	if r.err.kind != .None { return }
	fail_kind(r, .Parse, site, "", "exceeds the read budget")
	r.err.tape_err = tape.Exceeded{r.err.at, kind}
}

@(private)
fail_memory :: proc(r: ^Reader, site: Site, keyword: string) {
	if r.budget != nil && r.budget.refused {
		if r.err.kind == .Bad_Schema { error_destroy(&r.err) }
		fail_budget(r, site, .Memory)
		return
	}
	if r.err.kind == .Bad_Schema {
		if keyword == "" && r.err.keyword != "" {
			old := r.err
			r.err = make_error(.No_Memory, old.keyword, "out of memory", old.at, old.path, r.err_alloc, old.file)
			error_destroy(&old)
			return
		}
		error_destroy(&r.err)
	}
	fail_kind(r, .No_Memory, site, keyword, "out of memory")
}

@(private)
fail_kind :: proc(r: ^Reader, kind: Error_Kind, site: Site, keyword, why: string) {
	if r.err.kind != .None { return }
	at := r.sources[site.source].nodes[site.at].lo if (uint(site.source) < uint(len(r.sources)) && uint(site.at) < uint(len(r.sources[site.source].nodes))) else u64(0)
	file := r.source_uris[site.source] if uint(site.source) < uint(len(r.source_uris)) else ""
	r.err = make_error(kind, keyword, why, at, r.path[:], r.err_alloc, file)
}
