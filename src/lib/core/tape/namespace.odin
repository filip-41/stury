package tape

// Namespaces of a document that holds `.Namespace`: an element's name `p:local` is in the namespace the nearest
// `xmlns:p` attribute around it declares, and a name with no prefix in the one of the nearest `xmlns`. A `.Namespace`
// fact a read gives an element by its own rule binds the element whatever its prefix and binds the names with no prefix
// inside it, before any `xmlns` attribute of the same element. A document whose format data lists its declaring
// elements in `Markup_Ext.scopes` is searched through them, any other through its facts.

// The namespace the prefix `xml` is bound to by definition.
XML_NAMESPACE :: "http://www.w3.org/XML/1998/namespace"

// The XLink namespace URI.
XLINK_NAMESPACE :: "http://www.w3.org/1999/xlink"

// The namespaces a read gives elements by its own rule, as HTML's tree construction does, held in a `.Namespace` fact.
Known_Namespace :: enum u16 {
	Html,
	Svg,
	Mathml,
}

@(rodata)
KNOWN_NAMESPACES := [Known_Namespace]string {
	.Html   = "http://www.w3.org/1999/xhtml",
	.Svg    = "http://www.w3.org/2000/svg",
	.Mathml = "http://www.w3.org/1998/Math/MathML",
}

// The namespace URI of the element whose value is node `at` of `doc`, bound to its prefix or the default one.
// `.Missing` for an element in no namespace, and `.Not_Loaded` when `doc` is partial and its facts do not hold the
// declarations around the element, or a declaration's value decodes and its format data holds no decode of it.
@(require_results)
namespace :: proc "contextless" (doc: ^Document, at: Node_Index, index: ^Doc_Index = nil) -> (uri: string, p: Presence) {
	if at == ROOT {
		if doc != nil && doc.partial != nil {
			if m := markup_ext(doc); m != nil && m.whole {
				return "", .Missing
			}
			return "", .Not_Loaded
		}
		return "", .Missing
	}
	if doc == nil || at == NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return "", .Missing
	}
	key, ok := element_key(doc, at, index)
	if !ok {
		return "", .Missing
	}
	return namespace_of(doc, key, at)
}

// Whether key node `key` of `doc` is the expanded name `name`, `{uri}local`: an element whose name has the local part
// `local` in the namespace `uri`, or in none for an empty one. A name with no closing brace is no element's. A grouped
// key, whose value is an array of elements, is the name when one of its elements is.
// Invariant: `doc != nil`, `uint(key) < uint(len(doc.nodes))`, and `len(name) > 0 && name[0] == '{'`.
@(private, require_results)
expanded :: proc "contextless" (doc: ^Document, key: Node_Index, name: string) -> Presence #no_bounds_check {
	t := doc.nodes[key]
	close := 1
	for close < len(name) && name[close] != '}' {
		close += 1
	}
	if close >= len(name) || is_text_key(t) {
		return .Missing
	}
	local := name[close + 1:]
	buf: [256]u8 = ---
	if written, ok := key_bytes(doc, t, buf[:]); ok {
		if string(written[prefix_end(written):]) != local {
			return .Missing
		}
	} else if doc.format == nil || doc.format.same_text == nil || !doc_names(doc, t, local) {
		return .Missing
	}
	want := name[1:close]
	value := key + 1
	if uint(value) >= uint(len(doc.nodes)) {
		return .Missing
	}
	if doc.nodes[value].kind != .Array {
		uri, p := namespace_of(doc, key, value)
		if p == .Not_Loaded {
			return .Not_Loaded
		}
		return .Found if uri == want else .Missing
	}
	unknown := doc.nodes[value].spelling & CONTAINER_PARTIAL != 0
	for elem, end := value + 1, node_after(doc, value); elem < end; elem = node_after(doc, elem) {
		uri, p := namespace_of(doc, key, elem)
		if p == .Not_Loaded {
			unknown = true
		} else if uri == want {
			return .Found
		}
	}
	return .Not_Loaded if unknown else .Missing
}

// Whether `name` reads as an expanded name in `doc`.
@(private, require_results)
names_expanded :: #force_inline proc "contextless" (doc: ^Document, name: string) -> bool {
	return .Namespace in doc.present && len(name) > 0 && name[0] == '{'
}

@(private = "file", require_results)
markup_ext :: #force_inline proc "contextless" (doc: ^Document) -> ^Markup_Ext {
	if doc.ext != nil {
		if m, ok := &doc.ext.format.(Markup_Ext); ok {
			return m
		}
	}
	return nil
}

// Key bytes of `t` in `doc`: raw span when undecoded, or decoded into `buf` when `SPELLING_DECODE` is set.
@(private = "file", require_results)
key_bytes :: #force_inline proc "contextless" (doc: ^Document, t: Token, buf: []u8) -> ([]u8, bool) {
	if !text_decodes(t) {
		return span_bytes(doc, t.lo, t.n), true
	}
	s, ok := node_text(doc, t, buf)
	return transmute([]u8)s, ok
}

// Splits XML qualified name `name` into `(prefix, local)`; returns `("", name)` when unprefixed.
@(require_results)
split_qname :: #force_inline proc "contextless" (name: string) -> (prefix, local: string) {
	for i in 0 ..< len(name) {
		if name[i] == ':' {
			return name[:i], name[i + 1:]
		}
	}
	return "", name
}

// Parses an `xmlns` or `xmlns:<prefix>` attribute name into its prefix (`""` for default `xmlns`).
@(require_results)
xmlns_prefix :: #force_inline proc "contextless" (attr_name: string) -> (prefix: string, ok: bool) {
	if attr_name == "xmlns" {
		return "", true
	}
	if len(attr_name) > 6 && attr_name[:6] == "xmlns:" {
		return attr_name[6:], true
	}
	return "", false
}

// The offset past the prefix and colon of name `written`, 0 for a name with no prefix.
@(private = "file")
prefix_end :: proc "contextless" (written: []u8) -> int {
	for b, i in written {
		if b == ':' {
			return i + 1
		}
	}
	return 0
}

// The key node naming the element whose value is node `at`: the key before it, or before the array of elements it is
// one of. False for an array, a key node, the value of a text key, and a node no key names. With `index`, repeated or
// sequential reads over one grouped array cost one step each, not a walk back over the elements before.
@(require_results)
element_key :: proc "contextless" (doc: ^Document, at: Node_Index, index: ^Doc_Index = nil) -> (key: Node_Index, ok: bool) #no_bounds_check {
	if doc == nil || at == ROOT || at == NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return NO_NODE, false
	}
	if n := doc.nodes[at]; n.kind == .Array || n.role != .Value {
		return NO_NODE, false
	}
	if prev := doc.nodes[at - 1]; prev.role == .Key {
		if is_text_key(prev) {
			return NO_NODE, false
		}
		return at - 1, true
	}
	if index != nil && at < index.group_end {
		if index.group_at == at {
			return index.group_key, true
		}
		if index.group_next == at {
			index.group_at = at
			index.group_next = node_after(doc, at)
			return index.group_key, true
		}
	}
	for i := int(at) - 1; i >= 0; i -= 1 {
		c := doc.nodes[i]
		if c.kind > .Plain && u64(i) + u64(c.n) > u64(at) {
			if c.kind == .Array && i > 0 && doc.nodes[i - 1].role == .Key && !is_text_key(doc.nodes[i - 1]) {
				if index != nil {
					index.group_key = Node_Index(i - 1)
					index.group_at = at
					index.group_next = node_after(doc, at)
					index.group_end = Node_Index(min(u64(i) + u64(c.n), u64(len(doc.nodes))))
				}
				return Node_Index(i - 1), true
			}
			return NO_NODE, false
		}
	}
	return NO_NODE, false
}

// The namespace of element `at` named by key node `key`.
// Invariant: `doc != nil`, `uint(key) < uint(len(doc.nodes))`, `uint(at) < uint(len(doc.nodes))`, and each `Markup_Ext`
// scope parent is either `NO_SCOPE` or `< len(ext.scopes)`.
@(private = "file", require_results)
namespace_of :: proc "contextless" (doc: ^Document, key, at: Node_Index) -> (uri: string, p: Presence) #no_bounds_check {
	ext := markup_ext(doc)
	unbound := Presence.Missing if doc.partial == nil || ext != nil && ext.whole else .Not_Loaded
	k := doc.nodes[key]
	buf: [256]u8 = ---
	written, has_key := key_bytes(doc, k, buf[:])
	if !has_key {
		written = span_bytes(doc, k.lo, k.n)
	}
	prefix := written[:max(prefix_end(written) - 1, 0)]
	if string(prefix) == "xml" {
		if len(doc.facts) > 0 {
			lo_f, hi_f := facts_range(doc, at)
			for i in lo_f ..< hi_f {
				if doc.facts[i].kind == .Namespace {
					return declared(doc, ext, i)
				}
			}
		}
		return XML_NAMESPACE, .Found
	}
	if ext != nil {
		// The last scope that starts at or before `at`, and then the scopes around it, nearest first.
		for scope := markup_scope_at(ext, at, true); scope != NO_SCOPE; scope = ext.scopes[scope].parent {
			if s := ext.scopes[scope]; s.end > at {
				lo_f, hi_f := facts_range(doc, s.node)
				if i, ok := declaration(doc, lo_f, hi_f, prefix, s.node == at); ok {
					return declared(doc, ext, i)
				}
			}
		}
		return "", unbound
	}
	// The facts before those of `at`, nearest first: the first declaration on an element around `at` binds it.
	_, i := facts_range(doc, at)
	for i > 0 {
		node := doc.facts[i - 1].node
		first := i - 1
		for first > 0 && doc.facts[first - 1].node == node {
			first -= 1
		}
		if at < node_after(doc, node) {
			if d, ok := declaration(doc, first, i, prefix, node == at); ok {
				return declared(doc, ext, d)
			}
		}
		i = first
	}
	return "", unbound
}

// Recomputes `parent` links for `scopes` sorted ascending by `node` (each scope covers `[node, end)`).
scope_parents :: proc "contextless" (scopes: []Markup_Scope) #no_bounds_check {
	for &sc, k in scopes {
		parent := u32(k) - 1 if k > 0 else NO_SCOPE
		for parent != NO_SCOPE && scopes[parent].end <= sc.node {
			parent = scopes[parent].parent
		}
		sc.parent = parent
	}
}

// Index in `ext.scopes` of the nearest scope starting at or before `node` (inclusive when `include_self`), or `NO_SCOPE`.
@(require_results)
markup_scope_at :: proc "contextless" (ext: ^Markup_Ext, node: Node_Index, include_self: bool) -> u32 #no_bounds_check {
	lo := by_node(ext.scopes, node, true) if include_self else by_node(ext.scopes, node, false)
	return u32(lo) - 1 if lo > 0 else NO_SCOPE
}

// Binary-searches `ext.uris` for the decoded URI entry attached to fact index `fact`.
@(require_results)
markup_uri :: proc "contextless" (ext: ^Markup_Ext, fact: u32) -> (u: Markup_Uri, ok: bool) #no_bounds_check {
	lo, hi := 0, len(ext.uris)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if ext.uris[mid].fact < fact {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(ext.uris) && ext.uris[lo].fact == fact {
		return ext.uris[lo], true
	}
	return {}, false
}

// The index in `doc.facts[first:end]` of the fact that binds `prefix`, `xmlns` for none: its `.Namespace` fact for
// no prefix or for the element itself (`own`), else the attribute that declares it.
@(private = "file", require_results)
declaration :: proc "contextless" (doc: ^Document, first, end: int, prefix: []u8, own: bool) -> (index: int, ok: bool) #no_bounds_check {
	for i in first ..< end {
		if doc.facts[i].kind == .Namespace && (own || len(prefix) == 0) {
			return i, true
		}
	}
	for i in first ..< end {
		f := doc.facts[i]
		if f.kind != .Attribute {
			continue
		}
		name := span_bytes(doc, f.lo, u32(f.spelling))
		if pfx, is_ns := xmlns_prefix(string(name)); is_ns && pfx == string(prefix) {
			return i, true
		}
	}
	return 0, false
}

// The URI fact `i` of `doc` declares: its value as written, or the decode `ext` holds. An empty default declaration
// undeclares the default namespace.
@(private = "file", require_results)
declared :: proc "contextless" (doc: ^Document, ext: ^Markup_Ext, i: int) -> (uri: string, p: Presence) {
	if f := doc.facts[i]; f.kind == .Namespace {
		if f.spelling > u16(max(Known_Namespace)) {
			return "", .Missing
		}
		return KNOWN_NAMESPACES[Known_Namespace(f.spelling)], .Found
	}
	_, value := attribute(doc, doc.facts[i])
	if value.spelling & SPELLING_DECODE == 0 {
		uri = string(span_bytes(doc, value.lo, value.n))
	} else {
		if ext == nil {
			return "", .Not_Loaded
		}
		u, ok := markup_uri(ext, u32(i))
		if !ok {
			return "", .Not_Loaded
		}
		uri = string(ext.uri_text[u.lo:][:u.n])
	}
	return uri, .Found if len(uri) > 0 else .Missing
}
