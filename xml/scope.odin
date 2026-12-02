package xml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Namespace scope indexing, attribute format marks, and element closing-tag offsets for XML documents.

// Format-defined attribute `Fact_Marks` bits (bits 4..7, matching `tape.FACT_MARKS_FORMAT`), shifted left by 8 into
// `Token.spelling` bits 12..15 by `tape.attribute`.
@(private)
ATTR_BIT_DTD :: u8(1 << 4)
@(private)
ATTR_BIT_NS :: u8(1 << 5)
@(private)
ATTR_BIT_ATTRIBUTE :: u8(1 << 6)
@(private)
ATTR_BIT_TOKENIZED :: u8(1 << 7)

@(private)
ATTR_MARK_DTD :: transmute(tape.Fact_Marks)ATTR_BIT_DTD
@(private)
ATTR_MARK_NS :: transmute(tape.Fact_Marks)ATTR_BIT_NS
@(private)
ATTR_MARK_ATTRIBUTE :: transmute(tape.Fact_Marks)ATTR_BIT_ATTRIBUTE
@(private)
ATTR_MARK_TOKENIZED :: transmute(tape.Fact_Marks)ATTR_BIT_TOKENIZED

#assert(u16(ATTR_BIT_DTD) << 8 == SPELLING_DTD)
#assert(u16(ATTR_BIT_ATTRIBUTE) << 8 == SPELLING_ATTRIBUTE)
#assert(u16(ATTR_BIT_TOKENIZED) << 8 == SPELLING_TOKENIZED)
#assert((ATTR_BIT_DTD | ATTR_BIT_NS | ATTR_BIT_ATTRIBUTE | ATTR_BIT_TOKENIZED) == tape.FACT_MARKS_FORMAT)

// Extracts the unquoted default value from a DTD attribute default span (`name ... "val"` or `'val'`).
@(private, require_results)
default_attr_value :: proc "contextless" (span: []u8) -> []u8 #no_bounds_check {
	if len(span) < 2 {
		return nil
	}
	hi := len(span) - 1
	q := span[hi]
	open := hi - 1
	for open > 0 && span[open] != q {
		open -= 1
	}
	return span[open + 1:hi] if span[open] == q else nil
}

// Whether `value` is what `collapse` leaves of it: no space leads or ends it, and none follows another.
@(private)
collapsed :: proc "contextless" (value: []u8) -> bool {
	for b, i in value {
		if b == ' ' && (i == 0 || i == len(value) - 1 || value[i - 1] == ' ') {
			return false
		}
	}
	return true
}

// The index of the first colon of `name`, -1 for none.
@(private)
colon_of :: #force_inline proc "contextless" (name: []u8) -> int {
	return kernel.index_byte(name, ':')
}

// Builds a `tape.Doc_Ext` with namespace scopes and decoded URIs for `nodes`/`facts` (without mutating `doc`).
// Returns `(nil, nil)` when there are no namespace declarations and `need_empty` is false.
@(private)
build_markup_ext :: proc(
	doc: ^tape.Document,
	nodes: []tape.Node,
	facts: []tape.Fact,
	whole, need_empty: bool,
	dtd: tape.Markup_Dtd,
	held: []tape.Held_Span,
	origin: tape.Origin,
	doc_alloc, scratch: runtime.Allocator,
) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	first := len(facts)
	for f, i in facts {
		if f.kind == .Attribute && f.marks & ATTR_MARK_NS != {} {
			first = i
			break
		}
	}
	n, m := 0, 0
	last := tape.NO_NODE
	for f in facts[first:] {
		if f.kind == .Attribute && f.marks & ATTR_MARK_NS != {} {
			if f.node != last {
				n, last = n + 1, f.node
			}
			m += 1
		}
	}
	if n == 0 && !need_empty {
		return nil, nil
	}
	scopes := make([]tape.Markup_Scope, n, scratch) or_return
	defer delete(scopes, scratch)
	uris := make([]tape.Markup_Uri, m, scratch) or_return
	defer delete(uris, scratch)
	text := make([dynamic]u8, scratch)
	defer delete(text)
	k, d := 0, 0
	last = tape.NO_NODE
	for f, j in facts[first:] {
		if f.kind != .Attribute || f.marks & ATTR_MARK_NS == {} {
			continue
		}
		if _, value := tape.attribute(doc, f); value.spelling & tape.SPELLING_DECODE != 0 {
			w := len(text)
			resize(&text, w + tape.text_room(doc, value)) or_return
			uri, decodes := tape.node_text(doc, value, text[w:])
			at := intrinsics.ptr_sub(raw_data(uri), raw_data(text)) if decodes && len(uri) > 0 else 0
			uris[d] = {fact = u32(first + j), n = u32(len(uri)) if decodes else 0, lo = u64(at)}
			d += 1
		}
		if f.node == last {
			continue
		}
		last = f.node
		end := f.node + (tape.Node_Index(nodes[f.node].n) if nodes[f.node].kind == .Object else 1)
		// The scopes before this one that hold it are its ancestors, the nearest last.
		parent := u32(k) - 1 if k > 0 else tape.NO_SCOPE
		for parent != tape.NO_SCOPE && scopes[parent].end <= f.node {
			parent = scopes[parent].parent
		}
		scopes[k] = {node = f.node, end = end, parent = parent}
		k += 1
	}
	kept := tape.Markup_Ext{scopes = scopes, uris = uris[:d], uri_text = text[:], dtd = dtd, whole = whole}
	return tape.ext_make({held = held, origin = origin, format = kept}, doc_alloc)
}

// Lists the elements of `doc` that declare a namespace in its format data, which `tape.namespace` reads, beside the
// DTD and the held spans it holds, with `whole` when the facts of `doc` hold every declaration around its nodes. Always
// marks `.Namespace` present so expanded `{uri}local` lookups resolve on XML documents. A refusal of memory destroys
// `doc`.
@(private)
keep_scopes :: proc(doc: ^tape.Document, whole: bool) -> (err: tape.Error) {
	doc.present += {.Namespace}
	need_empty := doc.partial != nil && whole
	if .Attribute not_in doc.present && !need_empty {
		return nil
	}
	defer if err != nil {
		tape.destroy(doc)
	}
	held: []tape.Held_Span
	origin: tape.Origin
	dtd: tape.Markup_Dtd
	if doc.ext != nil {
		held, origin = doc.ext.held, doc.ext.origin
		if m, ok := doc.ext.format.(tape.Markup_Ext); ok {
			dtd = m.dtd
		}
	}
	ext := build_markup_ext(doc, doc.nodes, doc.facts, whole, need_empty, dtd, held, origin, doc.allocator, doc.allocator) or_return
	if ext != nil {
		free(doc.ext, doc.allocator)
		doc.ext = ext
	}
	return nil
}

// Whether a step of `path` is a name in `{uri}local` form.
@(private)
expanded_step :: proc "contextless" (path: []tape.Step) -> bool {
	for step in path {
		if name, ok := step.(tape.Name); ok && len(name) > 0 && name[0] == '{' {
			return true
		}
	}
	return false
}

// Whether a step of a path of `d` is a name in `{uri}local` form.
@(private)
expanded_demand :: proc "contextless" (d: ^tape.Demand) -> bool {
	for e in d.edges {
		if name, ok := e.step.(tape.Name); ok && len(name) > 0 && name[0] == '{' {
			return true
		}
	}
	return false
}

// The byte just past the end of the element at container node `at`, or of the text for the document's node. The close
// of an element is found from its last descendant: a leaf element ends with its own end tag, and each container around
// it with the end tag after its comments and instructions. For normalized `.Array` wrappers or containers holding
// `.Array` children (whose siblings may be reordered by non-adjacent grouping), resolves the true byte-last end.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	src := doc.src
	if doc.nodes[at].kind == .Array {
		is_text_arr := at > tape.ROOT && tape.is_text_key(doc.nodes[at - 1])
		end_idx := at + tape.Node_Index(doc.nodes[at].n)
		max_end := u64(0)
		for j := at + 1; j < end_idx; {
			ch := doc.nodes[j]
			elem_end: u64
			if ch.kind == .Object {
				elem_end = balanced_end(src, ch.lo)
			} else if ch.kind <= .Plain {
				if is_text_arr {
					elem_end = ch.lo + u64(ch.n)
				} else if ch.n == 0 && ch.lo < u64(len(src)) && src[ch.lo] == '/' {
					elem_end = ch.lo + 2
				} else {
					elem_end = end_tag_end(src, ch.lo + u64(ch.n))
				}
			}
			if elem_end > max_end {
				max_end = elem_end
			}
			j += tape.Node_Index(ch.n) if ch.kind > .Plain else 1
		}
		return max_end, true
	}
	// A reference walked over its literal puts nodes in the internal subset, past the bytes of the element they are in.
	if dtd, ok := dtd_of(&doc.ext.format if doc.ext != nil else nil); ok && .In_Place in dtd.flags {
		return balanced_end(src, doc.nodes[at].lo), true
	}
	last := at + tape.Node_Index(doc.nodes[at].n) - 1
	// Walk from `at` down to the container holding `last`; if any container along the path holds a normalized `.Array`
	// child, sibling byte offsets may be non-monotonic, so match the true closing tag iteratively via `balanced_end`.
	count := 0
	c := at
	for {
		count += 1
		next := c
		c_end := c + tape.Node_Index(doc.nodes[c].n)
		for j := c + 1; j < c_end; {
			child := doc.nodes[j]
			if child.kind == .Array {
				return balanced_end(src, doc.nodes[at].lo), true
			}
			size := tape.Node_Index(child.n) if child.kind == .Object else 1
			if last < j + size {
				if j != last {
					next = j
				}
				break
			}
			j += size
		}
		if next == c {
			break
		}
		c = next
	}
	t := doc.nodes[last]
	p := t.lo + u64(t.n)
	if k := doc.nodes[last - 1]; k.role == .Key && !tape.is_text_key(k) {
		if t.n == 0 && src[t.lo] == '/' {
			p = t.lo + 2
		} else {
			p = end_tag_end(src, p)
		}
	}
	for _ in 0 ..< count {
		p = end_tag_end(src, skip_misc(src, p))
	}
	return p, true
}

// `close_end` for a document some of whose nodes may lie in the internal subset, so a last descendant may lie outside
// the element's bytes: the element's tags are matched from its start tag at `lo` on. The text between them is balanced,
// since a reference stands for content that closes what it opens.
@(private)
balanced_end :: proc "contextless" (src: []u8, lo: u64) -> u64 {
	p := lo
	open := 0
	for {
		for src[p] != '<' {
			p += 1
		}
		switch src[p + 1] {
		case '/':
			p = end_tag_end(src, p)
			open -= 1
			if open == 0 {
				return p
			}
			continue
		case '!', '?':
			past, _ := markup_end(raw_data(src)[p:], raw_data(src)[len(src):])
			p = u64(intrinsics.ptr_sub(past, raw_data(src)))
			continue
		}
		quote: u8
		for p += 1; quote != 0 || src[p] != '>'; p += 1 {
			if quote == 0 && (src[p] == '"' || src[p] == '\'') {
				quote = src[p]
			} else if src[p] == quote {
				quote = 0
			}
		}
		p += 1
		if src[p - 2] != '/' {
			open += 1
		} else if open == 0 {
			return p
		}
	}
}

// Returns the first byte at or past `p` that is no whitespace, comment or processing instruction.
@(private)
skip_misc :: proc "contextless" (src: []u8, p: u64) -> u64 {
	p := p
	for {
		for p < u64(len(src)) && kernel.is_ws(src[p]) {
			p += 1
		}
		// A CDATA section is content, which ends the run.
		if p + 2 >= u64(len(src)) || src[p] != '<' || src[p + 1] != '?' && !(src[p + 1] == '!' && src[p + 2] == '-') {
			return p
		}
		past, closed := markup_end(raw_data(src)[p:], raw_data(src)[len(src):])
		if !closed {
			return p
		}
		p = u64(intrinsics.ptr_sub(past, raw_data(src)))
	}
}

// Returns one past the `>` of the end tag at `p`.
@(private)
end_tag_end :: proc "contextless" (src: []u8, p: u64) -> u64 {
	p := p
	for src[p] != '>' {
		p += 1
	}
	return p + 1
}
