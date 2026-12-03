// Reads a schema (Draft 4, 6, 7, 2019-09 or 2020-12) from a `tape.Document` of any format into a `rules.Description`.
// Schemas nest through an explicit frame stack (`Reader.frames`), not native recursion, so depth costs heap, not stack.
package schema

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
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
	site:     Site,
	keyword:  string,
	path:     []tape.Step,
	rel_path: []tape.Step,
	owner:    string,
	late:     bool,
}

@(private)
Reader :: struct {
	d:           ^rules.Description,
	res:         ^Resolver,
	arena:       mem.Dynamic_Arena,
	scratch:     runtime.Allocator,
	err_alloc:   runtime.Allocator,
	sources:     [dynamic]^tape.Document,
	source_uris: [dynamic]string,
	loaded:      map[string]int,
	memo:      map[Site]rules.Node_Index,
	resources: map[string]Scope,
	anchors:   map[string]Anchor_Site,
	pending:   [dynamic]Pending,
	indexes:   map[[2]int]map[string]tape.Node_Index,
	anything:  Maybe(rules.Node_Index),
	path:      [dynamic]tape.Step,
	frames:    [dynamic]Frame,
	steps:     u64, // the subschemas opened, against `Budget.steps`
	err:       Error,
	// The read's own allocations: one it refused may have left a list short, so the read fails then.
	noted:     ^Noted,
	budget:    ^hook.Memory_Budget,
}

@(private)
RECURSIVE :: "$recursive"

// Reads the schema at `node` of `doc` into a description. `res` carries the options and keeps the documents the read
// loaded, so it must outlive the description: values of `const`, `default`, `enum` and `examples` view them.
@(private, require_results)
read :: proc(doc: ^tape.Document, node: tape.Node_Index, res: ^Resolver, allocator := context.allocator) -> (rules.Description, Error) {
	if doc == nil || len(doc.nodes) == 0 || int(node) >= len(doc.nodes) {
		return {}, make_error(.Bad_Option, "document", "schema document is empty", allocator = allocator)
	}
	if doc.partial != nil {
		return {}, make_error(.Unsupported, "document", "schema document is a partial path-scan result", allocator = allocator)
	}
	if res.allocator.procedure == nil { res.allocator = allocator }
	res.documents.allocator, res.texts.allocator = res.allocator, res.allocator

	// Held on the heap: the description returned must not hold the address of a local.
	budget_at: ^hook.Memory_Budget
	backing := allocator
	if limit := res.opts.budget.memory; limit > 0 {
		b, berr := new(hook.Memory_Budget, allocator)
		if berr != nil { return {}, {kind = .No_Memory} }
		b^ = {backing = allocator, limit = limit}
		budget_at = b
		backing = hook.memory_budget(b)
	}
	defer if budget_at != nil { free(budget_at, allocator) }

	noted_at, nerr := new(Noted, allocator)
	if nerr != nil { return {}, {kind = .No_Memory} }
	defer free(noted_at, allocator)
	noted_at.backing = backing
	noted := runtime.Allocator{noted_proc, noted_at}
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
	r := Reader{d = &d, res = res, err_alloc = allocator, noted = noted_at, budget = budget_at}
	if limit := res.opts.budget.memory; limit > 0 {
		arena_block := int(min(u64(64 * 1024), max(limit / 2, 256)))
		mem.dynamic_arena_init(&r.arena, noted, noted, block_size = arena_block, out_band_size = max(arena_block / 4, 64))
	} else {
		mem.dynamic_arena_init(&r.arena, noted, noted)
	}
	defer mem.dynamic_arena_destroy(&r.arena)
	r.scratch = mem.dynamic_arena_allocator(&r.arena)

	r.sources.allocator, r.source_uris.allocator, r.pending.allocator, r.path.allocator, r.frames.allocator = r.scratch, r.scratch, r.scratch, r.scratch, r.scratch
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
		return {}, r.err
	}
	if _, uerr := append(&r.source_uris, ""); uerr != nil || r.noted.refused {
		fail_memory(&r, {}, "")
		rules.description_destroy(&d)
		return {}, r.err
	}
	refuse_repeated_keys(&r, 0)
	read_root(&r, 0, node, norm_base)
	if r.err.kind == .None { resolve_all(&r) }
	if r.noted.refused { fail_memory(&r, {}, "") }
	if r.err.kind != .None {
		rules.description_destroy(&d)
		return {}, r.err
	}
	d.nodes.allocator, d.arrays.allocator, d.objects.allocator, d.texts.allocator = allocator, allocator, allocator, allocator
	d.anchors.allocator, d.names.allocator, d.bases.allocator, d.allocator = allocator, allocator, allocator, allocator
	d.roots.allocator, d.owned_values.allocator = allocator, allocator
	return d, {}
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

@(private)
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
	overridden: bool,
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

@(private)
doc_member :: proc(doc: ^tape.Document, at: tape.Node_Index, name: string, dups := tape.Duplicates.Last) -> (tape.Node_Index, bool) {
	node, p := tape.member({doc = doc}, at, name, dups)
	return node, p == .Found
}

// The member a read of `doc` takes of a repeated key: the option's, else the format's own. `.All` and `.Group`, the
// option's or the format's, give the last, since a schema keyword holds one value.
@(private)
dups_in :: proc(r: ^Reader, doc: ^tape.Document) -> tape.Duplicates {
	if doc.format == nil { return .Last }
	d := tape.read_dups(doc.format, r.res.opts.dups)
	return .Last if d == .Group else d
}

// Under `.Refuse`, fails the read when an object of source `source` repeats a key. A schema text was already refused by
// its build, so this judges the documents a caller or a loader gave.
@(private)
refuse_repeated_keys :: proc(r: ^Reader, source: int) {
	if r.res.opts.dups != .Refuse || r.err.kind != .None { return }
	doc := r.sources[source]
	rd := tape.Reader{doc = doc}
	seen := make(map[string]struct{}, 8, r.scratch)
	for node, at in doc.nodes {
		if node.kind != .Object { continue }
		it, p, err := tape.children(rd, tape.Node_Index(at), r.scratch)
		if err != nil { fail_memory(r, {u32(source), tape.Node_Index(at)}, ""); return }
		if p != .Found { continue }
		clear(&seen)
		for {
			k, _, cp := tape.next_child(rd, &it, .Group)
			if cp != .Found { break }
			key, kok := doc_child_key_string(rd, it, k, r.scratch)
			if !kok { fail_memory(r, {u32(source), k}, ""); return }
			if key in seen {
				tape.destroy_children(&it)
				fail(r, {u32(source), k}, key, "repeats a key under the duplicate policy that refuses one")
				return
			}
			seen[key] = {}
		}
		tape.destroy_children(&it)
	}
}

@(private)
doc_length :: proc(r: ^Reader, site: Site, keyword: string) -> int {
	n, p, err := tape.length({doc = r.sources[site.source]}, site.at, r.scratch)
	if err != nil { fail_memory(r, site, keyword) }
	return n if p == .Found else 0
}

@(private)
frame_open :: proc(r: ^Reader, sc: Scope, at: tape.Node_Index, i: rules.Node_Index, path: int) -> bool {
	doc := r.sources[sc.source]
	sc := sc
	sc.boolean = false
	if v, ok := doc_member(doc, at, "$schema", dups_in(r, doc)); ok && is_resource_root(r, sc, at) {
		uri, is_text := string_of(r, doc, v)
		if !is_text { fail(r, {sc.source, v}, "$schema", "must be a string"); return false }
		draft, vocab, why := dialect(r, uri_resolve(sc.base, uri, r.scratch))
		if why != "" { fail(r, {sc.source, v}, "$schema", why); return false }
		sc.draft, sc.vocab = draft, vocab
	}
	ref, has_ref := doc_member(doc, at, "$ref", dups_in(r, doc))
	overridden := has_ref && sc.draft <= .D07 && is_text(doc.nodes[ref].kind)
	retrieved, starts := sc.base, at == sc.root
	if !overridden {
		read_id(r, &sc, at, i)
		if r.err.kind != .None { return false }
	}
	if i == 0 && sc.base != "" { r.d.uri = keep(r, sc.base) }
	if sc.root == at {
		register_resource(r, sc, sc.base)
		if starts && retrieved != sc.base { register_resource(r, sc, retrieved) }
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
		sh = sh, it = it, it_open = p == .Found, overridden = overridden,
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
@(private)
frame_step :: proc(r: ^Reader) {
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
	if f.it_open { k, v, p = tape.next_child(rd, &f.it, dups_in(r, rd.doc)) }
	if p != .Found {
		if f.it_open { tape.destroy_children(&f.it); f.it_open = false }
		finish_blocks(r, &f.n, &f.sh)
		r.d.nodes[f.i] = f.n
		resize(&r.path, f.path)
		pop(&r.frames)
		return
	}
	kw := keyword_at(rd, f.it, k)
	if !keyword_in(kw, f.sc.draft, f.sc.vocab) || (f.overridden && kw != .Ref && kw != .Defs && kw != .Definitions) { return }
	append(&r.path, tape.Name(KEYWORDS[kw].name))
	if !keyword_open(r, f, kw, v) {
		read_keyword(r, f, kw, v)
		pop(&r.path)
	}
}

// The keyword spelled by member key `k`, decoded in a stack buffer. A key too long for it is no keyword.
@(private)
keyword_at :: proc(rd: tape.Reader, it: tape.Children, k: tape.Node_Index) -> Keyword {
	t, ok := doc_child_key_token(rd, it, k)
	if !ok || (t.kind != .String && t.kind != .Plain && t.role != .Key) { return .None }
	buf: [128]u8 = ---
	text, decoded := tape.node_text(rd.doc, t, buf[:])
	return keyword_of(text) if decoded else .None
}

@(private)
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

@(private)
array_children :: proc(r: ^Reader, doc: ^tape.Document, site: Site, name: string) -> ([]tape.Node_Index, bool) {
	rd := tape.Reader{doc = doc}
	it, p, err := tape.children(rd, site.at, r.scratch)
	if err != nil { fail_memory(r, site, name); return nil, false }
	defer tape.destroy_children(&it)
	out := make([dynamic]tape.Node_Index, r.scratch)
	if p == .Found {
		for {
			_, c, cp := tape.next_child(rd, &it)
			if cp != .Found { break }
			append(&out, c)
		}
	}
	return out[:], true
}

@(private)
subs_of_array :: proc(r: ^Reader, f: ^Frame, v: tape.Node_Index, name: string) {
	doc := r.sources[f.sc.source]
	if doc.nodes[v].kind != .Array || doc_length(r, {f.sc.source, v}, name) == 0 {
		fail(r, {f.sc.source, v}, name, "must be an array with a schema in it")
		return
	}
	if elems, ok := array_children(r, doc, {f.sc.source, v}, name); ok {
		for c, idx in elems { append(&f.subs, Sub{v = c, step = tape.Index(idx), stepped = true}) }
	}
}

@(private)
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

@(private)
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

@(private)
keyword_close :: proc(r: ^Reader, f: ^Frame) {
	#partial switch f.keyword {
	case .Prefix_Items, .Items: append(&f.sh.prefix, ..f.list[:])
	case .Contains:             f.sh.array.evaluates_contains = f.sc.draft >= .D2020_12
	case .All_Of:                f.n.all_of = own(r, f.list[:])
	case .Any_Of:                f.n.any_of = own(r, f.list[:])
	case .One_Of:                f.n.one_of = own(r, f.list[:])
	}
}

@(private)
is_resource_root :: proc(r: ^Reader, sc: Scope, at: tape.Node_Index) -> bool {
	doc := r.sources[sc.source]
	for name in ([?]string{"$id", "id"}) {
		if v, has := doc_member(doc, at, name, dups_in(r, doc)); has {
			if text, is_text := string_of(r, doc, v); is_text && text != "" && text[0] != '#' { return true }
		}
	}
	return at == sc.root
}

@(private)
register_resource :: proc(r: ^Reader, sc: Scope, key: string) {
	if prior, taken := r.resources[key]; taken && (prior.source != sc.source || prior.root != sc.root) {
		fail(r, {sc.source, sc.root}, "$id", "repeats the URI of another schema resource")
		return
	}
	r.resources[key] = sc
}

@(private)
read_id :: proc(r: ^Reader, sc: ^Scope, at: tape.Node_Index, i: rules.Node_Index) {
	doc := r.sources[sc.source]
	name := "id" if sc.draft == .D04 else "$id"
	v, ok := doc_member(doc, at, name, dups_in(r, doc))
	if !ok { return }
	text, is_text := string_of(r, doc, v)
	if !is_text { fail(r, {sc.source, v}, name, "must be a string"); return }
	if strings.index_byte(text, '#') >= 0 && sc.draft > .D07 { fail(r, {sc.source, v}, name, "must not have a fragment"); return }
	resource, _, fragment := strings.partition(uri_resolve(sc.base, text, r.scratch), "#")
	if fragment != "" && is_anchor(fragment, sc.draft) { register_anchor(r, sc^, {sc.source, at}, resource, fragment, name, false, i) }
	if text != "" && text[0] != '#' {
		outer_owner := "" if (sc.source == 0 && sc.root == tape.ROOT) else sc.base
		rel := r.path[sc.root_path_len:] if len(r.path) >= sc.root_path_len else nil
		sc.base, sc.root, sc.resource, sc.root_path_len = resource, at, i, len(r.path)
		if len(rel) > 0 && !through_ref(rel) { add_base(r, outer_owner, rel, resource) }
	}
}

@(private = "file")
clone_base_steps :: proc(r: ^Reader, src: []tape.Step) -> ([]tape.Step, runtime.Allocator_Error) {
	if len(src) == 0 { return nil, nil }
	steps, err := make([]tape.Step, len(src), r.d.allocator)
	if err != nil { return nil, err }
	for s, k in src {
		if nm, is_name := s.(tape.Name); is_name {
			steps[k] = tape.Name(keep(r, string(nm)))
		} else {
			steps[k] = s
		}
	}
	return steps, nil
}

@(private = "file")
steps_equal :: proc "contextless" (a, b: []tape.Step) -> bool {
	if len(a) != len(b) { return false }
	for s, i in a { if s != b[i] { return false } }
	return true
}

@(private)
add_base :: proc(r: ^Reader, owner: string, path_steps: []tape.Step, uri: string, target_steps: []tape.Step = nil) {
	if len(path_steps) == 0 || uri == "" { return }
	for existing in r.d.bases {
		if existing.owner == owner && steps_equal(existing.steps, path_steps) { return }
	}
	steps, err := clone_base_steps(r, path_steps)
	if err != nil { return }
	target, terr := clone_base_steps(r, target_steps)
	if terr != nil {
		delete(steps, r.d.allocator)
		return
	}
	owner_s := keep(r, owner) if owner != "" else ""
	if _, aerr := append(&r.d.bases, rules.Base{steps = steps, uri = keep(r, uri), owner = owner_s, target = target}); aerr != nil {
		delete(steps, r.d.allocator)
		delete(target, r.d.allocator)
	}
}

@(private)
named :: proc(r: ^Reader, i: rules.Node_Index, name: string) {
	if i not_in r.d.names { r.d.names[i] = keep(r, name) }
}

@(private)
register_anchor :: proc(r: ^Reader, sc: Scope, site: Site, base, name, keyword: string, late: bool, i: rules.Node_Index) {
	key := strings.concatenate({base, "#", name}, r.scratch)
	if key in r.anchors { fail(r, site, keyword, "repeats an anchor of its resource"); return }
	end := len(r.path)
	if end > sc.root_path_len {
		if nm, ok := r.path[end - 1].(tape.Name); ok && string(nm) == keyword { end -= 1 }
	}
	rel := r.path[sc.root_path_len:end] if end >= sc.root_path_len else nil
	target := slice.clone(rel, r.scratch) if len(rel) > 0 else nil
	r.anchors[key] = {site = site, late = late, base = base, target = target}
	named(r, i, name)
	if late { append(&r.d.anchors, rules.Anchor{name = keep(r, name), resource = sc.resource, node = i}) }
}

@(private = "file")
bool_of :: proc(r: ^Reader, kind: tape.Kind, site: Site, name: string) -> (bool, bool) {
	if kind != .True && kind != .False {
		fail(r, site, name, "must be a boolean")
		return false, false
	}
	return kind == .True, true
}

@(private)
read_keyword :: proc(r: ^Reader, f: ^Frame, kw: Keyword, v: tape.Node_Index) {
	sc, i, at, n, sh := f.sc, f.i, f.at, &f.n, &f.sh
	name := KEYWORDS[kw].name
	doc := r.sources[sc.source]
	site := Site{sc.source, v}
	kind := doc.nodes[v].kind
	#partial switch kw {
	case .Schema, .Id, .Id_Draft_4:
	case .Ref, .Dynamic_Ref:
		if text, ok := string_of(r, doc, v); ok {
			pend(r, sc, i, site, name, uri_resolve(sc.base, text, r.scratch), kw == .Dynamic_Ref)
		} else { fail(r, site, name, "must be a string") }
	case .Recursive_Ref:
		if text, ok := string_of(r, doc, v); !ok || text != "#" {
			fail(r, site, name, "must be \"#\"")
		} else {
			anchor, has_a := doc_member(doc, sc.root, "$recursiveAnchor", dups_in(r, doc))
			recursive := has_a && doc.nodes[anchor].kind == .True
			pend(r, sc, i, site, name, strings.concatenate({sc.base, "#", RECURSIVE if recursive else ""}, r.scratch), recursive)
		}
	case .Anchor, .Dynamic_Anchor:
		if text, ok := string_of(r, doc, v); ok && is_anchor(text, sc.draft) {
			register_anchor(r, sc, {sc.source, at}, sc.base, text, name, kw == .Dynamic_Anchor, i)
		} else { fail(r, site, name, "must be a plain name") }
	case .Recursive_Anchor:
		if b, ok := bool_of(r, kind, site, name); ok && b && at == sc.root {
			register_anchor(r, sc, {sc.source, at}, sc.base, RECURSIVE, name, true, i)
		}
	case .Vocabulary:
		if kind != .Object { fail(r, site, name, "must be an object") }
	case .Max_Contains:   sh.array.max_contains, _ = count_of(r, doc, site, name)
	case .Min_Contains:   sh.array.min_contains, _ = count_of(r, doc, site, name)
	case .Max_Length:     n.rules.max_length, _ = count_of(r, doc, site, name)
	case .Min_Length:     n.rules.min_length, _ = count_of(r, doc, site, name)
	case .Max_Items:      n.rules.max_items, _ = count_of(r, doc, site, name)
	case .Min_Items:      n.rules.min_items, _ = count_of(r, doc, site, name)
	case .Max_Properties: n.rules.max_members, _ = count_of(r, doc, site, name)
	case .Min_Properties: n.rules.min_members, _ = count_of(r, doc, site, name)
	case .Required:
		sh.is_object = true
		if names, ok := strings_of(r, sc, v, name); ok {
			append(&sh.required, ..names)
			delete(names, r.d.allocator)
		}
	case .Type:
		n.kinds = types_of(r, doc, site)
		n.integer_spelled = sc.draft == .D04 && .Integer in n.kinds
	case .Const:   n.const_of = rules.Value(rules.Node_Ref{doc, v})
	case .Default: n.default_of = rules.Value(rules.Node_Ref{doc, v})
	case .Examples: n.examples = values_of(r, doc, site, name)
	case .Enum:
		if sc.draft == .D04 && kind == .Array {
			if doc_length(r, site, name) == 0 { fail(r, site, name, "must hold at least one value in draft 4"); return }
			uniq, uok := doc_array_unique(doc, v, r.scratch)
			if !uok { fail_memory(r, site, name); return }
			if !uniq { fail(r, site, name, "must not repeat a value in draft 4"); return }
		}
		n.enum_of, n.has_enum = values_of(r, doc, site, name), true
	case .Multiple_Of:
		if text, ok := number_of(r, doc, site, name); ok {
			if d := rules.decimal_of(text); d.head == "" || d.neg { fail(r, site, name, "must be above zero") }
			n.rules.multiple_of = text
		}
	case .Maximum, .Minimum:
		if text, ok := number_of(r, doc, site, name); ok {
			beside, has_b := doc_member(doc, at, "exclusiveMaximum" if kw == .Maximum else "exclusiveMinimum", dups_in(r, doc))
			bound(&n.rules, kw == .Minimum, text, sc.draft == .D04 && has_b && doc.nodes[beside].kind == .True)
		}
	case .Exclusive_Maximum, .Exclusive_Minimum:
		if sc.draft == .D04 {
			if _, ok := bool_of(r, kind, site, name); ok {
				companion := "maximum" if kw == .Exclusive_Maximum else "minimum"
				if _, has_c := doc_member(doc, at, companion, dups_in(r, doc)); !has_c {
					fail(r, site, name, "requires maximum in draft 4" if kw == .Exclusive_Maximum else "requires minimum in draft 4")
				}
			}
		} else if text, ok := number_of(r, doc, site, name); ok {
			bound(&n.rules, kw == .Exclusive_Minimum, text, true)
		}
	case .Unique_Items: if b, ok := bool_of(r, kind, site, name); ok { n.rules.unique = b }
	case .Read_Only:    if b, ok := bool_of(r, kind, site, name); ok { n.rules.read_only = b }
	case .Write_Only:   if b, ok := bool_of(r, kind, site, name); ok { n.rules.write_only = b }
	case .Deprecated:  if b, ok := bool_of(r, kind, site, name); ok { n.deprecated = b }
	case .Pattern:
		if text, ok := string_of(r, doc, v); !ok {
			fail(r, site, name, "must be a string")
		} else if why := pattern_refusal(r, text); why != "" {
			fail(r, site, name, strings.concatenate({"is no regular expression: ", why}, r.scratch))
		} else {
			n.rules.pattern = keep(r, text)
		}
	case .Comment, .Title, .Description, .Content_Encoding, .Content_Media_Type:
		if text, ok := string_of(r, doc, v); ok {
			#partial switch kw {
			case .Title:              n.title = keep(r, text)
			case .Description:        n.description = keep(r, text)
			case .Content_Encoding:   n.content_encoding = keep(r, text)
			case .Content_Media_Type: n.content_media_type = keep(r, text)
			}
		} else { fail(r, site, name, "must be a string") }
	case .Xml:
		if kind == .Object {
			if node, has := doc_member(doc, v, "nodeType", dups_in(r, doc)); has {
				if text, tok := string_of(r, doc, node); tok {
					switch text {
					case "attribute": n.rules.markup = .Attribute
					case "element":   n.rules.markup = .Element
					case "text":      n.rules.markup = .Text
					}
				}
			}
		}
	case .Format:
		if text, ok := string_of(r, doc, v); ok {
			format := rules.format_of(text)
			asserts := .Format_Assert in sc.vocab || r.res.opts.format_assert
			if format == .None && .Format_Assert in sc.vocab && sc.draft >= .D2020_12 {
				fail(r, site, name, "is a format no check judges, which the format-assertion vocabulary refuses")
			}
			n.rules.format, n.rules.format_foreign = keep(r, text), FORMAT_DRAFTS[format] > sc.draft
			n.rules.assert_format = asserts && !n.rules.format_foreign
		} else { fail(r, site, name, "must be a string") }
	}
}

@(private)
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
any_node :: proc(r: ^Reader) -> rules.Node_Index {
	if r.anything == nil {
		r.anything = rules.Node_Index(len(r.d.nodes))
		append(&r.d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
	}
	return r.anything.?
}

@(private)
bound :: proc(rl: ^rules.Rules, lower: bool, text: string, strict: bool) {
	exclusive := strict
		have := &rl.minimum if lower else &rl.maximum
	flag := &rl.exclusive_minimum if lower else &rl.exclusive_maximum
	if have^ != "" {
		order := rules.decimal_compare(rules.decimal_of(text), rules.decimal_of(have^))
		if order == 0 {
			exclusive ||= flag^
		} else if (order > 0) != lower {
			return
		}
	}
	have^, flag^ = text, exclusive
}

@(private, rodata)
TYPE_KINDS := [?]struct { name: string, kinds: rules.Kinds } {
	{"null", {.Null}}, {"boolean", {.Bool}}, {"integer", {.Integer}}, {"number", {.Number}},
	{"string", {.String}}, {"array", {.Array}}, {"object", {.Object}},
}

@(private)
types_of :: proc(r: ^Reader, doc: ^tape.Document, site: Site) -> (kinds: rules.Kinds) {
	names: []tape.Node_Index
	single := [1]tape.Node_Index{site.at}
	#partial switch doc.nodes[site.at].kind {
	case .String, .Plain: names = single[:]
	case .Array:
		ok: bool
		names, ok = array_children(r, doc, site, "type")
		if !ok { return }
	case:
		fail(r, site, "type", "must be a name or an array of names")
		return
	}
	if len(names) == 0 { fail(r, site, "type", "must name at least one type") }
	seen: bit_set[0 ..< len(TYPE_KINDS)]
	for c in names {
		text, is_text := string_of(r, doc, c)
		found := -1
		for t, k in TYPE_KINDS { if is_text && t.name == text { found = k } }
		if found < 0 {
			fail(r, site, "type", "holds a name that is no type")
		} else if found in seen {
			fail(r, site, "type", "repeats a type")
		} else {
			seen += {found}
			kinds += TYPE_KINDS[found].kinds
		}
	}
	return
}

@(private)
values_of :: proc(r: ^Reader, doc: ^tape.Document, site: Site, name: string) -> []rules.Value {
	if doc.nodes[site.at].kind != .Array { fail(r, site, name, "must be an array"); return nil }
	elems, ok := array_children(r, doc, site, name)
	if !ok { return nil }
	out, err := make([]rules.Value, len(elems), r.d.allocator)
	if err != nil { return nil }
	for c, i in elems { out[i] = rules.Node_Ref{doc, c} }
	return out
}

@(private)
number_of :: proc(r: ^Reader, doc: ^tape.Document, site: Site, name: string) -> (string, bool) {
	if doc.nodes[site.at].kind != .Number { fail(r, site, name, "must be a number"); return "", false }
	txt, ok := doc_node_number_text(doc, site.at, r.d.allocator)
	if !ok { fail(r, site, name, "must be a finite decimal number"); return "", false }
	if _, aerr := append(&r.d.texts, txt); aerr != nil {
		delete(txt, r.d.allocator)
		return "", false
	}
	return txt, true
}

@(private)
count_of :: proc(r: ^Reader, doc: ^tape.Document, site: Site, name: string) -> (res: u64, ok: bool) {
	text := number_of(r, doc, site, name) or_return
	d := rules.decimal_of(text)
	if !rules.integral(d) || (d.neg && d.head != "") {
		fail(r, site, name, "must be a whole number, not below zero")
		return 0, false
	}
	if d.head == "" { return 0, true }
	sig_len := i128(len(d.head)) + i128(len(d.tail))
	zeros := d.point - sig_len
	if d.wide != "" || zeros > 20 || sig_len + zeros > 20 { return max(u64), true }
	full := strings.concatenate({d.head, d.tail, strings.repeat("0", int(zeros), r.scratch)}, r.scratch)
	count, parsed := strconv.parse_u64(full, 10)
	return count if parsed else max(u64), true
}

@(private)
is_text :: proc "contextless" (kind: tape.Kind) -> bool {
	return kind == .String || kind == .Plain
}

@(private)
string_of :: proc(r: ^Reader, doc: ^tape.Document, v: tape.Node_Index) -> (string, bool) {
	if !is_text(doc.nodes[v].kind) { return "", false }
	return doc_node_string(doc, v, r.scratch)
}

@(private)
keep :: proc(r: ^Reader, s: string) -> string {
	t := strings.clone(s, r.d.allocator)
	if _, aerr := append(&r.d.texts, t); aerr != nil {
		delete(t, r.d.allocator)
		return ""
	}
	return t
}

@(private)
own :: proc(r: ^Reader, xs: []$T) -> []T {
	return slice.clone(xs, r.d.allocator) if len(xs) > 0 else nil
}

@(private)
strings_of :: proc(r: ^Reader, sc: Scope, v: tape.Node_Index, name: string) -> (res: []string, ok: bool) {
	doc := r.sources[sc.source]
	site := Site{sc.source, v}
	if doc.nodes[v].kind != .Array { fail(r, site, name, "must be an array of names"); return nil, false }
	if sc.draft == .D04 && doc_length(r, site, name) == 0 { fail(r, site, name, "must name at least one property in draft 4"); return nil, false }
	uniq, uok := doc_array_unique(doc, v, r.scratch)
	if !uok { fail_memory(r, site, name); return nil, false }
	if !uniq { fail(r, site, name, "must not name a property twice"); return nil, false }
	elems := array_children(r, doc, site, name) or_return
	out := make([dynamic]string, 0, len(elems), r.d.allocator)
	for c in elems {
		text, is_text := string_of(r, doc, c)
		if !is_text { fail(r, site, name, "must be an array of names"); delete(out); return nil, false }
		append(&out, keep(r, text))
	}
	return out[:], true
}

// Queues the schema of each member of the object `v` of the keyword `name`, under its key.
@(private)
subs_of_members :: proc(r: ^Reader, f: ^Frame, v: tape.Node_Index, name: string) {
	site := Site{f.sc.source, v}
	doc := r.sources[site.source]
	if doc.nodes[v].kind != .Object { fail(r, site, name, "must be an object"); return }
	rd := tape.Reader{doc = doc}
	it, p, err := tape.children(rd, v, r.scratch)
	if err != nil { fail_memory(r, site, name); return }
	defer tape.destroy_children(&it)
	if p != .Found { return }
	for {
		k, value, cp := tape.next_child(rd, &it, dups_in(r, doc))
		if cp != .Found { return }
		key, kok := doc_child_key_string(rd, it, k, r.scratch)
		if !kok { fail_memory(r, site, name); return }
		append(&f.subs, Sub{v = value, key = key, step = tape.Name(key), stepped = true})
	}
}

@(private)
pattern_refusal :: proc(r: ^Reader, expression: string) -> string {
	err := regex.refusal(expression, .Ecma, {}, r.scratch, r.scratch)
	return err.message if err.kind != .None else ""
}

@(private)
fail :: proc(r: ^Reader, site: Site, keyword, why: string) {
	if r.noted != nil && r.noted.refused { fail_memory(r, site, keyword); return }
	fail_kind(r, .Bad_Schema, site, keyword, why)
}

// Fails the read at `site` for the budget limit `kind`, keeping it as the error's `tape.Exceeded`.
@(private)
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

@(private = "file")
fail_kind :: proc(r: ^Reader, kind: Error_Kind, site: Site, keyword, why: string) {
	if r.err.kind != .None { return }
	at := r.sources[site.source].nodes[site.at].lo if (int(site.source) < len(r.sources) && int(site.at) < len(r.sources[site.source].nodes)) else u64(0)
	file := r.source_uris[site.source] if int(site.source) < len(r.source_uris) else ""
	r.err = make_error(kind, keyword, why, at, r.path[:], r.err_alloc, file)
}
