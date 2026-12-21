// Schema keyword handlers, resource/anchor registration, and value decoders.
package schema

import "base:runtime"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
RECURSIVE :: "$recursive"

@(private, rodata)
TYPE_KINDS := [?]struct { name: string, kinds: rules.Kinds } {
	{"null", {.Null}}, {"boolean", {.Bool}}, {"integer", {.Integer}}, {"number", {.Number}},
	{"string", {.String}}, {"array", {.Array}}, {"object", {.Object}},
}

@(private)
doc_member :: #force_inline proc(doc: ^tape.Document, at: tape.Node_Index, name: string, dups := tape.Duplicates.Last) -> (tape.Node_Index, bool) {
	node, p := tape.member({doc = doc}, at, name, dups)
	return node, p == .Found
}

// The member a read of `doc` takes of a repeated key: the option's, else the format's own. `.All` and `.Group`, the
// option's or the format's, give the last, since a schema keyword holds one value.
@(private)
dups_in :: #force_inline proc(r: ^Reader, doc: ^tape.Document) -> tape.Duplicates {
	d := r.res.opts.dups
	if d == .Default {
		if doc.format == nil { return .Last }
		d = doc.format.dups
	}
	return .First if d == .First else .Last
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
		it, p, err := tape.children(rd, tape.Node_Index(at), r.scratch, .Group)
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
is_resource_root :: proc(r: ^Reader, doc: ^tape.Document, sc: Scope, at: tape.Node_Index, head: Frame_Head) -> bool {
	if at == sc.root { return true }
	if head.dollar_id != tape.NO_NODE {
		if text, ok := string_of(r, doc, head.dollar_id); ok && text != "" && text[0] != '#' { return true }
	}
	if head.id == tape.NO_NODE { return false }
	if sc.draft != .D04 {
		s_uri, sok := string_of(r, doc, head.schema)
		if !sok { return false }
		if md, ok := meta_draft_of(uri_resolve(sc.base, s_uri, r.scratch)); !ok || md != .D04 { return false }
	}
	text, ok := string_of(r, doc, head.id)
	return ok && text != "" && text[0] != '#'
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
Frame_Head :: struct {
	schema, ref, dollar_id, id: tape.Node_Index,
}

@(private = "file")
scan_frame_head_slow :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index, dups: tape.Duplicates) -> Frame_Head {
	h := Frame_Head{tape.NO_NODE, tape.NO_NODE, tape.NO_NODE, tape.NO_NODE}
	if v, ok := doc_member(doc, at, "$schema", dups); ok { h.schema = v }
	if v, ok := doc_member(doc, at, "$ref", dups); ok { h.ref = v }
	if v, ok := doc_member(doc, at, "$id", dups); ok { h.dollar_id = v }
	if v, ok := doc_member(doc, at, "id", dups); ok { h.id = v }
	return h
}

// Single-pass scan for the four framing keywords (`$schema`, `$ref`, `$id`, `id`) on a plain object node.
@(private)
scan_frame_head :: proc(doc: ^tape.Document, at: tape.Node_Index, dups: tape.Duplicates) -> Frame_Head {
	if doc.ext != nil || .Held in doc.flags || uint(at) >= uint(len(doc.nodes)) {
		return scan_frame_head_slow(doc, at, dups)
	}
	obj := doc.nodes[at]
	if obj.kind != .Object || obj.spelling & tape.CONTAINER_PARTIAL != 0 {
		return scan_frame_head_slow(doc, at, dups)
	}
	h := Frame_Head{tape.NO_NODE, tape.NO_NODE, tape.NO_NODE, tape.NO_NODE}
	first := (tape.read_dups(doc.format, dups) if doc.format != nil else dups) == .First
	nodes := doc.nodes
	src := doc.src
	end := at + tape.Node_Index(obj.n)
	if uint(end) > uint(len(nodes)) { return scan_frame_head_slow(doc, at, dups) }
	for k := at + 1; k + 1 < end; {
		kt := nodes[k]
		if kt.spelling & tape.SPELLING_DECODE != 0 || u64(kt.n) > u64(len(src)) || kt.lo > u64(len(src)) - u64(kt.n) { return scan_frame_head_slow(doc, at, dups) }
		v := k + 1
		switch kt.n {
		case 2:
			if string(src[kt.lo:][:2]) == "id" && (!first || h.id == tape.NO_NODE) { h.id = v }
		case 3:
			if string(src[kt.lo:][:3]) == "$id" && (!first || h.dollar_id == tape.NO_NODE) { h.dollar_id = v }
		case 4:
			if string(src[kt.lo:][:4]) == "$ref" && (!first || h.ref == tape.NO_NODE) { h.ref = v }
		case 7:
			if string(src[kt.lo:][:7]) == "$schema" && (!first || h.schema == tape.NO_NODE) { h.schema = v }
		}
		vt := nodes[v]
		skip := tape.Node_Index(vt.n) if (vt.kind == .Object || vt.kind == .Array) && vt.n > 0 else 1
		if uint(skip) >= uint(end - v) { break }
		k = v + skip
	}
	return h
}

@(private)
read_id_value :: proc(r: ^Reader, sc: ^Scope, at: tape.Node_Index, i: rules.Node_Index, name: string, v: tape.Node_Index) {
	doc := r.sources[sc.source]
	text, text_ok := string_of(r, doc, v)
	if !text_ok { fail(r, {sc.source, v}, name, "must be a string"); return }
	if strings.index_byte(text, '#') >= 0 && sc.draft > .D07 { fail(r, {sc.source, v}, name, "must not have a fragment"); return }
	resource, _, fragment := strings.partition(uri_resolve(sc.base, text, r.scratch), "#")
	if text != "" && text[0] != '#' {
		outer_owner := "" if (sc.source == 0 && sc.root == tape.ROOT) else sc.base
		rel := r.path[sc.root_path_len:] if len(r.path) >= sc.root_path_len else nil
		sc.base, sc.root, sc.resource, sc.root_path_len = resource, at, i, len(r.path)
		if len(rel) > 0 && !through_ref(rel) { add_base(r, outer_owner, rel, resource) }
	}
	if fragment != "" && is_anchor(fragment, sc.draft) { register_anchor(r, sc^, {sc.source, at}, resource, fragment, name, false, i) }
}

// Copies step name strings into `r.d.texts` via `keep` (unlike `tape.clone_steps`): `rules.description_destroy` frees only the outer slice.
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

@(private)
add_base :: proc(r: ^Reader, owner: string, path_steps: []tape.Step, uri: string, target_steps: []tape.Step = nil) {
	if len(path_steps) == 0 || uri == "" { return }
	for existing in r.d.bases {
		if existing.owner == owner && tape.steps_equal(existing.steps, path_steps) { return }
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

@(private = "file")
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
read_keyword :: #force_inline proc(r: ^Reader, f: ^Frame, kw: Keyword, v: tape.Node_Index) {
	sc, i, at, n, sh := f.sc, f.i, f.at, &f.n, &f.sh
	name := KEYWORDS[kw].name
	doc := r.sources[sc.source]
	site := Site{sc.source, v}
	kind := doc.nodes[v].kind
	#partial switch kw {
	case .Schema, .Id, .Id_Draft_4:
	case .Ref, .Dynamic_Ref:
		if text, ok := string_of(r, doc, v); ok {
			pend(r, sc, i, site, name, uri_resolve(sc.base, text, r.scratch), kw == .Dynamic_Ref, text)
		} else { fail(r, site, name, "must be a string") }
	case .Recursive_Ref:
		if text, ok := string_of(r, doc, v); !ok || text != "#" {
			fail(r, site, name, "must be \"#\"")
		} else {
			anchor, has_a := doc_member(doc, sc.root, "$recursiveAnchor", dups_in(r, doc))
			recursive := has_a && doc.nodes[anchor].kind == .True
			pend(r, sc, i, site, name, strings.concatenate({sc.base, "#", RECURSIVE if recursive else ""}, r.scratch), recursive, text)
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
			uniq, uok := doc_array_unique(doc, v, dups_in(r, doc), r.scratch)
			if !uok { fail_memory(r, site, name); return }
			if !uniq { fail(r, site, name, "must not repeat a value in draft 4"); return }
		}
		n.enum_of, n.has_enum = values_of(r, doc, site, name), true
	case .Multiple_Of:
		if text, ok := number_of(r, doc, site, name); ok {
			if d := spell.decimal_parse(text); d.head == "" || d.neg { fail(r, site, name, "must be above zero") }
			n.rules.multiple_of = text
		}
	case .Maximum, .Minimum:
		if text, ok := number_of(r, doc, site, name); ok {
			exclusive := false
			if sc.draft == .D04 {
				beside, has_b := doc_member(doc, at, "exclusiveMaximum" if kw == .Maximum else "exclusiveMinimum", dups_in(r, doc))
				exclusive = has_b && doc.nodes[beside].kind == .True
			}
			bound(&n.rules, kw == .Minimum, text, exclusive)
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
		} else { fail(r, site, name, "must be an object") }
	case .Format:
		if text, ok := string_of(r, doc, v); ok {
			format := rules.format_of(text)
			asserts := .Format_Assert in sc.vocab || r.res.opts.format_assert
			if format == .None && .Format_Assert in sc.vocab && sc.draft >= .D2020_12 {
				fail(r, site, name, "is a format no check judges, which the format-assertion vocabulary refuses")
			}
			n.rules.format, n.rules.format_foreign = keep(r, text), FORMAT_DRAFTS[format] > sc.draft
			n.rules.assert_format = asserts && !n.rules.format_foreign && (format not_in r.res.opts.skip_formats)
		} else { fail(r, site, name, "must be a string") }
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

@(private = "file")
bound :: #force_inline proc(rl: ^rules.Rules, lower: bool, text: string, strict: bool) {
	have := &rl.minimum if lower else &rl.maximum
	flag := &rl.exclusive_minimum if lower else &rl.exclusive_maximum
	if have^ == "" || rules.tighter(text, have^, strict, flag^, lower) > 0 { have^, flag^ = text, strict }
}

@(private = "file")
types_of :: #force_inline proc(r: ^Reader, doc: ^tape.Document, site: Site) -> (kinds: rules.Kinds) {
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
		text, text_ok := string_of(r, doc, c)
		found := -1
		for t, k in TYPE_KINDS { if text_ok && t.name == text { found = k } }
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

@(private = "file")
values_of :: proc(r: ^Reader, doc: ^tape.Document, site: Site, name: string) -> []rules.Value {
	if doc.nodes[site.at].kind != .Array { fail(r, site, name, "must be an array"); return nil }
	elems, ok := array_children(r, doc, site, name)
	if !ok { return nil }
	out, err := make([]rules.Value, len(elems), r.d.allocator)
	if err != nil { return nil }
	for c, i in elems { out[i] = rules.Node_Ref{doc, c} }
	return out
}

@(private = "file")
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

@(private = "file")
count_of :: proc(r: ^Reader, doc: ^tape.Document, site: Site, name: string) -> (res: u64, ok: bool) {
	text := number_of(r, doc, site, name) or_return
	d := spell.decimal_parse(text)
	if !spell.decimal_integral(d) || (d.neg && d.head != "") {
		fail(r, site, name, "must be a whole number, not below zero")
		return 0, false
	}
	if d.head == "" { return 0, true }
	if d.wide != "" || d.point > 20 { return max(u64), true }
	buf: [20]u8 = ---
	n := copy(buf[:], d.head)
	n += copy(buf[n:], d.tail)
	for ; n < int(d.point); n += 1 { buf[n] = '0' }
	count, parsed := strconv.parse_u64(string(buf[:n]), 10)
	return count if parsed else max(u64), true
}

@(private)
is_text :: #force_inline proc "contextless" (kind: tape.Kind) -> bool {
	return kind == .String || kind == .Plain
}

@(private)
string_of :: #force_inline proc(r: ^Reader, doc: ^tape.Document, v: tape.Node_Index) -> (string, bool) {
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
	uniq, uok := doc_array_unique(doc, v, dups_in(r, doc), r.scratch)
	if !uok { fail_memory(r, site, name); return nil, false }
	if !uniq { fail(r, site, name, "must not name a property twice"); return nil, false }
	elems := array_children(r, doc, site, name) or_return
	out := make([dynamic]string, 0, len(elems), r.d.allocator)
	for c in elems {
		text, text_ok := string_of(r, doc, c)
		if !text_ok { fail(r, site, name, "must be an array of names"); delete(out); return nil, false }
		append(&out, keep(r, text))
	}
	return out[:], true
}

@(private = "file")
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
	if doc.nodes[v].kind != .Array {
		fail(r, {f.sc.source, v}, name, "must be an array with a schema in it")
		return
	}
	elems, ok := array_children(r, doc, {f.sc.source, v}, name)
	if !ok { return }
	if len(elems) == 0 {
		fail(r, {f.sc.source, v}, name, "must be an array with a schema in it")
		return
	}
	for c, idx in elems { append(&f.subs, Sub{v = c, step = tape.Index(idx), stepped = true}) }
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
