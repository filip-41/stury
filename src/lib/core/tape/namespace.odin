package tape

// Namespaces of a document that holds `.Namespace`: an element's name `p:local` is in the namespace the nearest
// `xmlns:p` attribute around it declares, and a name with no prefix in the one of the nearest `xmlns`. A `.Namespace`
// fact a read gives an element by its own rule binds the element whatever its prefix and binds the names with no prefix
// inside it, before any `xmlns` attribute of the same element. A document whose format data lists its declaring
// elements in `Markup_Ext.scopes` is searched through them, any other through its facts.

// The namespace the prefix `xml` is bound to by definition.
XML_NAMESPACE :: "http://www.w3.org/XML/1998/namespace"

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
			if doc.ext != nil {
				if m, ok := &doc.ext.format.(Markup_Ext); ok && m.whole {
					return "", .Missing
				}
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
@(private, require_results)
expanded :: proc "contextless" (doc: ^Document, key: Node_Index, name: string) -> Presence #no_bounds_check {
	t := doc.nodes[key]
	close := 1
	for close < len(name) && name[close] != '}' {
		close += 1
	}
	if close == len(name) || is_text_key(t) {
		return .Missing
	}
	written := span_bytes(doc, t.lo, t.n)
	if string(written[prefix_end(written):]) != name[close + 1:] {
		return .Missing
	}
	want := name[1:close]
	value := key + 1
	if uint(value) >= uint(len(doc.nodes)) || doc.nodes[value].kind != .Array {
		uri, p := namespace_of(doc, key, value)
		if p == .Not_Loaded {
			return .Not_Loaded
		}
		return .Found if uri == want else .Missing
	}
	unknown := false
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
@(private)
names_expanded :: #force_inline proc "contextless" (doc: ^Document, name: string) -> bool {
	return .Namespace in doc.present && len(name) > 0 && name[0] == '{'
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
// one of. False for an array, for the value of a text key and for a node no key names. With `index`, reading the
// elements of one array in order costs one step each, not a walk back over the elements before.
@(require_results)
element_key :: proc "contextless" (doc: ^Document, at: Node_Index, index: ^Doc_Index = nil) -> (key: Node_Index, ok: bool) #no_bounds_check {
	if doc == nil || at == ROOT || at == NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return NO_NODE, false
	}
	if doc.nodes[at].kind == .Array {
		return NO_NODE, false
	}
	if prev := doc.nodes[at - 1]; prev.role == .Key {
		return at - 1, !is_text_key(prev)
	}
	if index != nil && index.group_next == at && at < index.group_end {
		index.group_next = node_after(doc, at)
		return index.group_key, true
	}
	for i := int(at) - 1; i >= 0; i -= 1 {
		c := doc.nodes[i]
		if c.kind > .Plain && u64(i) + u64(c.n) > u64(at) {
			if c.kind == .Array && i > 0 && doc.nodes[i - 1].role == .Key && !is_text_key(doc.nodes[i - 1]) {
				if index != nil {
					index.group_key, index.group_next, index.group_end = Node_Index(i - 1), node_after(doc, at), Node_Index(i) + Node_Index(c.n)
				}
				return Node_Index(i - 1), true
			}
			return NO_NODE, false
		}
	}
	return NO_NODE, false
}

// The namespace of element `at` named by key node `key`.
@(private = "file")
namespace_of :: proc "contextless" (doc: ^Document, key, at: Node_Index) -> (uri: string, p: Presence) #no_bounds_check {
	ext: ^Markup_Ext
	if doc.ext != nil {
		if m, ok := &doc.ext.format.(Markup_Ext); ok {
			ext = m
		}
	}
	unbound := Presence.Missing if doc.partial == nil || ext != nil && ext.whole else .Not_Loaded
	k := doc.nodes[key]
	written := span_bytes(doc, k.lo, k.n)
	prefix := written[:max(prefix_end(written) - 1, 0)]
	if string(prefix) == "xml" {
		return XML_NAMESPACE, .Found
	}
	if ext != nil {
		// The last scope that starts at or before `at`, and then the scopes around it, nearest first.
		lo, hi := 0, len(ext.scopes)
		for lo < hi {
			mid := lo + (hi - lo) >> 1
			if ext.scopes[mid].node <= at {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		for scope := u32(lo) - 1 if lo > 0 else NO_SCOPE; scope != NO_SCOPE; scope = ext.scopes[scope].parent {
			if s := ext.scopes[scope]; s.end > at {
				if i, ok := declaration(doc, s.node, prefix, s.node == at); ok {
					return declared(doc, ext, i)
				}
			}
		}
		return "", unbound
	}
	// The facts before those of `at`, nearest first: the first declaration on an element around `at` binds it.
	i := len(doc.facts)
	for lo := 0; lo < i; {
		mid := lo + (i - lo) >> 1
		if doc.facts[mid].node <= at {
			lo = mid + 1
		} else {
			i = mid
		}
	}
	for i > 0 {
		node := doc.facts[i - 1].node
		first := i - 1
		for first > 0 && doc.facts[first - 1].node == node {
			first -= 1
		}
		if at < node_after(doc, node) {
			if d, ok := declaration(doc, node, prefix, node == at); ok {
				return declared(doc, ext, d)
			}
		}
		i = first
	}
	return "", unbound
}

// The index in `doc.facts` of the fact of node `node` that binds `prefix`, `xmlns` for none: its `.Namespace` fact for
// no prefix or for the element itself (`own`), else the attribute that declares it.
@(private = "file")
declaration :: proc "contextless" (doc: ^Document, node: Node_Index, prefix: []u8, own: bool) -> (index: int, ok: bool) {
	facts := facts_of(doc, node)
	first := int(uintptr(raw_data(facts)) - uintptr(raw_data(doc.facts))) / size_of(Fact)
	for f, i in facts {
		if f.kind == .Namespace && (own || len(prefix) == 0) {
			return first + i, true
		}
	}
	for f, i in facts {
		if f.kind != .Attribute {
			continue
		}
		name := span_bytes(doc, f.lo, u32(f.spelling))
		if len(prefix) == 0 && string(name) == "xmlns" || len(prefix) > 0 && len(name) == len(prefix) + 6 && string(name[:6]) == "xmlns:" && string(name[6:]) == string(prefix) {
			return first + i, true
		}
	}
	return 0, false
}

// The URI fact `i` of `doc` declares: its value as written, or the decode `ext` holds. An empty default declaration
// undeclares the default namespace.
@(private = "file")
declared :: proc "contextless" (doc: ^Document, ext: ^Markup_Ext, i: int) -> (uri: string, p: Presence) {
	if f := doc.facts[i]; f.kind == .Namespace {
		return KNOWN_NAMESPACES[Known_Namespace(min(f.spelling, u16(max(Known_Namespace))))], .Found
	}
	_, value := attribute(doc, doc.facts[i])
	if value.spelling & SPELLING_DECODE == 0 {
		uri = string(span_bytes(doc, value.lo, value.n))
	} else {
		if ext == nil {
			return "", .Not_Loaded
		}
		lo, hi := 0, len(ext.uris)
		for lo < hi {
			mid := lo + (hi - lo) >> 1
			if int(ext.uris[mid].fact) < i {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo == len(ext.uris) || int(ext.uris[lo].fact) != i {
			return "", .Not_Loaded
		}
		u := ext.uris[lo]
		uri = string(ext.uri_text[u.lo:][:u.n])
	}
	return uri, .Found if len(uri) > 0 else .Missing
}
