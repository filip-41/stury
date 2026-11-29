package css_test

import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

// Self-contained format-free mock markup format and document builder for `lib/ops/css` root tests (zero format imports).

@(rodata)
MOCK_MARKUP_FMT := tape.Format {
	name      = "mock_markup",
	dups      = .Group,
	facts     = {.Attribute},
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
	attribute = mock_attribute,
}

mock_bounds :: proc "contextless" (_: []u8, _: tape.Token) -> (u8, u8) {
	return 0, 0
}

mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if tape.is_text_key(t) {
		return len(tape.TEXT_KEY)
	}
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if tape.is_text_key(t) {
		if len(buf) < len(tape.TEXT_KEY) {
			return "", false
		}
		copy(buf, tape.TEXT_KEY)
		return string(buf[:len(tape.TEXT_KEY)]), true
	}
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	copy(buf, raw)
	return string(buf[:len(raw)]), true
}

mock_same_text :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
	if tape.is_text_key(a) != tape.is_text_key(b) {
		return false
	}
	if tape.is_text_key(a) {
		return true
	}
	return a.n == b.n && string(src[a.lo:][:a.n]) == string(other[b.lo:][:b.n])
}

mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	if tape.is_text_key(t) {
		return tape.text_hash(transmute([]u8)string(tape.TEXT_KEY))
	}
	return tape.text_hash(src[t.lo:][:t.n])
}

// Extracts attribute name and value tokens from a mock attribute fact spanning `name="value"` or `name='value'`.
mock_attribute :: proc "contextless" (doc: ^tape.Document, f: tape.Fact) -> (name, value: tape.Token) {
	span := doc.src[f.lo:][:f.n]
	eq := 0
	for eq < len(span) && span[eq] != '=' {
		eq += 1
	}
	name_end := eq
	for name_end > 0 && (span[name_end - 1] == ' ' || span[name_end - 1] == '\t') {
		name_end -= 1
	}
	name = {lo = f.lo, n = u32(name_end), kind = .String, role = .Key}
	lead := int(tape.fact_lead(f.spelling))
	tail := int(tape.fact_tail(f.spelling))
	val_len := int(f.n) - lead - tail
	if val_len < 0 {
		val_len = 0
	}
	extra: u16
	if f.spelling & MOCK_ATTR_DECODE != 0 {
		extra = tape.SPELLING_DECODE
	}
	value = {lo = f.lo + u64(lead), n = u32(val_len), kind = .String, role = .Value, spelling = extra}
	return
}

// High format-defined bit on attribute fact spelling to force `SPELLING_DECODE` in tests.
MOCK_ATTR_DECODE :: u16(1 << 12)

MOCK_OPTIONS :: css.Options {
	attribute = mock_attribute,
}

// Iterative mock markup parser for `<tag attr="val">...</tag>`, `<tag/>`, `<!--...-->`, and text runs.
// Produces the same `tape.Document` shape as XML (`.Object` root, `.Null` empty elements, `.String` text-only
// elements, `.Object` containers with `#text` keys for mixed content, and sorted `.Attribute` facts).
Mock_Doc :: struct {
	nodes:  [dynamic]tape.Node,
	facts:  [dynamic]tape.Fact,
	counts: [dynamic]tape.Child_Count,
	doc:    tape.Document,
}

mock_doc_destroy :: proc(md: ^Mock_Doc) {
	delete(md.nodes)
	delete(md.facts)
	delete(md.counts)
	md^ = {}
}

@(private = "file")
Open_Elem :: struct {
	val_idx:      tape.Node_Index,
	first_text:   int, // -1 if none yet
	first_text_n: int,
	has_children: bool,
	child_count:  int,
}

mock_parse :: proc(text: string, allocator := context.allocator) -> (md: Mock_Doc) {
	md.nodes = make([dynamic]tape.Node, allocator)
	md.facts = make([dynamic]tape.Fact, allocator)
	md.counts = make([dynamic]tape.Child_Count, allocator)
	stack := make([dynamic]Open_Elem, allocator)
	defer delete(stack)

	src := transmute([]u8)text
	// Root `.Object` container.
	append(&md.nodes, tape.Node{lo = 0, n = 1, kind = .Object, role = .Value})
	append(&stack, Open_Elem{val_idx = 0, first_text = -1, has_children = true})

	flush_first_text :: proc(md: ^Mock_Doc, parent: ^Open_Elem) {
		if parent.first_text >= 0 {
			append(&md.nodes, tape.Node{lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY})
			append(&md.nodes, tape.Node{lo = u64(parent.first_text), n = u32(parent.first_text_n), kind = .String, role = .Value})
			parent.child_count += 1
			parent.first_text = -1
			parent.first_text_n = 0
		}
	}

	i := 0
	for i < len(src) {
		if src[i] == '<' {
			// Comment `<!-- ... -->`
			if i + 4 <= len(src) && string(src[i:i + 4]) == "<!--" {
				i += 4
				for i + 3 <= len(src) && string(src[i:i + 3]) != "-->" {
					i += 1
				}
				if i + 3 <= len(src) {
					i += 3
				}
				continue
			}
			// Closing tag `</tag>`
			if i + 1 < len(src) && src[i + 1] == '/' {
				i += 2
				for i < len(src) && src[i] != '>' {
					i += 1
				}
				if i < len(src) {
					i += 1
				}
				if len(stack) > 1 {
					top := pop(&stack)
					if top.has_children {
						md.nodes[top.val_idx].kind = .Object
						md.nodes[top.val_idx].n = u32(len(md.nodes)) - u32(top.val_idx)
						md.nodes[top.val_idx].spelling = u16(min(top.child_count, int(tape.MAX_CHILDREN)))
						if top.child_count >= int(tape.MAX_CHILDREN) {
							append(&md.counts, tape.Child_Count{node = top.val_idx, count = u32(top.child_count)})
						}
					} else if top.first_text >= 0 {
						md.nodes[top.val_idx].kind = .String
						md.nodes[top.val_idx].lo = u64(top.first_text)
						md.nodes[top.val_idx].n = u32(top.first_text_n)
					} else {
						md.nodes[top.val_idx].kind = .Null
						md.nodes[top.val_idx].n = 0
					}
				}
				continue
			}
			// Opening or self-closing tag `<name ...>`
			tag_start := i
			i += 1
			name_lo := i
			for i < len(src) && src[i] != ' ' && src[i] != '\t' && src[i] != '\n' && src[i] != '\r' && src[i] != '/' && src[i] != '>' {
				i += 1
			}
			name_hi := i

			parent := &stack[len(stack) - 1]
			if !parent.has_children {
				parent.has_children = true
				flush_first_text(&md, parent)
			}
			parent.child_count += 1

			// Emit key node + placeholder value node.
			append(&md.nodes, tape.Node{lo = u64(name_lo), n = u32(name_hi - name_lo), kind = .String, role = .Key})
			val_idx := tape.Node_Index(len(md.nodes))
			append(&md.nodes, tape.Node{lo = u64(tag_start), n = 0, kind = .Null, role = .Value})

			// Parse attributes.
			self_close := false
			for i < len(src) {
				for i < len(src) && (src[i] == ' ' || src[i] == '\t' || src[i] == '\n' || src[i] == '\r') {
					i += 1
				}
				if i >= len(src) {
					break
				}
				if src[i] == '/' && i + 1 < len(src) && src[i + 1] == '>' {
					self_close = true
					i += 2
					break
				}
				if src[i] == '>' {
					i += 1
					break
				}
				attr_lo := i
				for i < len(src) && src[i] != '=' && src[i] != '>' && src[i] != '/' {
					i += 1
				}
				if i < len(src) && src[i] == '=' {
					i += 1
				}
				quote := u8(0)
				if i < len(src) && (src[i] == '"' || src[i] == '\'') {
					quote = src[i]
					i += 1
				}
				val_lo := i
				for i < len(src) && ((quote != 0 && src[i] != quote) || (quote == 0 && src[i] != ' ' && src[i] != '>' && src[i] != '/')) {
					i += 1
				}
				if quote != 0 && i < len(src) && src[i] == quote {
					i += 1
				}
				attr_hi := i
				append(&md.facts, tape.Fact {
					lo       = u64(attr_lo),
					node     = val_idx,
					n        = u32(attr_hi - attr_lo),
					spelling = tape.attribute_spelling(val_lo - attr_lo, quote != 0),
					kind     = .Attribute,
				})
			}

			if !self_close {
				append(&stack, Open_Elem{val_idx = val_idx, first_text = -1})
			}
			continue
		}
		// Text run until next `<`
		text_lo := i
		for i < len(src) && src[i] != '<' {
			i += 1
		}
		parent := &stack[len(stack) - 1]
		if parent.has_children {
			append(&md.nodes, tape.Node{lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY})
			append(&md.nodes, tape.Node{lo = u64(text_lo), n = u32(i - text_lo), kind = .String, role = .Value})
			parent.child_count += 1
		} else if parent.first_text < 0 {
			parent.first_text = text_lo
			parent.first_text_n = i - text_lo
		}
	}

	root := stack[0]
	md.nodes[0].n = u32(len(md.nodes))
	md.nodes[0].spelling = u16(min(root.child_count, int(tape.MAX_CHILDREN)))
	if root.child_count >= int(tape.MAX_CHILDREN) {
		append(&md.counts, tape.Child_Count{node = 0, count = u32(root.child_count)})
	}

	md.doc = tape.Document {
		src        = src,
		nodes      = md.nodes[:],
		facts      = md.facts[:],
		counts     = md.counts[:],
		present    = {.Attribute} if len(md.facts) > 0 else {},
		format     = &MOCK_MARKUP_FMT,
		root_close = u64(len(src)),
	}
	return md
}

// Helper to decode a token using `tape.node_text` into `context.temp_allocator`.
token_str :: proc(doc: ^tape.Document, tok: tape.Token) -> string {
	buf: [128]u8
	if s, ok := tape.node_text(doc, tok, buf[:]); ok {
		return strings.clone(s, context.temp_allocator)
	}
	big := make([]u8, tape.text_room(doc, tok), context.temp_allocator)
	s, _ := tape.node_text(doc, tok, big)
	return s
}

described :: proc(t: ^testing.T, doc: ^tape.Document, selector: string, from: tape.Node_Index, opts := MOCK_OPTIONS, loc := #caller_location) -> string {
	sel, err := css.compile(selector)
	if !testing.expectf(t, err == nil, "%q: %v", selector, err, loc = loc) {
		return ""
	}
	defer css.destroy(&sel)
	found, e := css.select(doc, from, &sel, opts)
	testing.expectf(t, e == nil, "%v", e, loc = loc)
	defer css.destroy_found(&found)
	b := strings.builder_make(context.temp_allocator)
	for match, i in found.matches {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, token_str(doc, doc.nodes[match.value - 1]))
		for f in tape.facts_of(doc, match.value) {
			if f.kind != .Attribute {
				continue
			}
			name, value := mock_attribute(doc, f)
			if token_str(doc, name) == "id" {
				strings.write_byte(&b, '#')
				strings.write_string(&b, token_str(doc, value))
			}
		}
	}
	return strings.to_string(b)
}

matched :: proc(t: ^testing.T, text, selector: string, opts := MOCK_OPTIONS, loc := #caller_location) -> string {
	md := mock_parse(text)
	defer mock_doc_destroy(&md)
	return described(t, &md.doc, selector, tape.ROOT, opts, loc)
}

refused :: proc(t: ^testing.T, selector: string, detail: css.Detail, at: u64, loc := #caller_location) {
	sel, err := css.compile(selector)
	defer css.destroy(&sel)
	f, ok := err.(tape.Fault)
	if !testing.expectf(t, ok, "%q compiled: %v", selector, err, loc = loc) {
		return
	}
	kind := tape.Fault_Kind.Truncated if detail == .None else .Bad_Char
	testing.expectf(t, f.kind == kind && css.Detail(f.detail) == detail && f.at == at, "%q: got %v want detail=%v at=%d", selector, f, detail, at, loc = loc)
}
