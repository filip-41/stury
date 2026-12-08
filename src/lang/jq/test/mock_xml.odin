package jq_tests

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/css"

// Self-contained format-free mock XML format and iterative document builder for `jq/test`,
// matching XML's tape shape (`.Group` duplicate keys, `#text` mixed content, entity decoding,
// attributes, comments, processing instructions, and doctype facts) with zero `stury:xml` dependency.

@(rodata)
MOCK_XML_FMT := tape.Format {
	name      = "mock_xml",
	dups      = .Group,
	facts     = {.Comment, .Instruction, .Instruction_Foot, .Doctype, .Attribute},
	bounds    = mock_xml_bounds,
	decode    = mock_xml_decode,
	room      = mock_xml_room,
	same_text = mock_xml_same_text,
	key_hash  = mock_xml_key_hash,
}

@(private = "file")
mock_xml_bounds :: proc "contextless" (_: []u8, _: tape.Token) -> (u8, u8) {
	return 0, 0
}

@(private = "file")
mock_xml_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if tape.is_text_key(t) {
		return len(tape.TEXT_KEY)
	}
	return int(t.n)
}

@(private = "file")
mock_xml_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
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
	out := 0
	for i := 0; i < len(raw); {
		if raw[i] == '&' {
			rem := len(raw) - i
			switch {
			case rem >= 5 && string(raw[i:i + 5]) == "&amp;":
				buf[out] = '&'
				out += 1
				i += 5
				continue
			case rem >= 4 && string(raw[i:i + 4]) == "&lt;":
				buf[out] = '<'
				out += 1
				i += 4
				continue
			case rem >= 4 && string(raw[i:i + 4]) == "&gt;":
				buf[out] = '>'
				out += 1
				i += 4
				continue
			case rem >= 6 && string(raw[i:i + 6]) == "&quot;":
				buf[out] = '"'
				out += 1
				i += 6
				continue
			case rem >= 6 && string(raw[i:i + 6]) == "&apos;":
				buf[out] = '\''
				out += 1
				i += 6
				continue
			}
		}
		buf[out] = raw[i]
		out += 1
		i += 1
	}
	return string(buf[:out]), true
}

@(private = "file")
mock_xml_same_text :: proc "contextless" (src: []u8, a: tape.Token, other: []u8, b: tape.Token) -> bool {
	if tape.is_text_key(a) != tape.is_text_key(b) {
		return false
	}
	if tape.is_text_key(a) {
		return true
	}
	return a.n == b.n && string(src[a.lo:][:a.n]) == string(other[b.lo:][:b.n])
}

@(private = "file")
mock_xml_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	if tape.is_text_key(t) {
		return tape.text_hash(transmute([]u8)string(tape.TEXT_KEY))
	}
	return tape.text_hash(src[t.lo:][:t.n])
}

@(private)
xml_markup :: proc(data: rawptr, doc: ^tape.Document) -> (css.Options, bool) {
	return {}, doc.format == &MOCK_XML_FMT
}

@(private = "file")
Mock_Open_Elem :: struct {
	val_idx:      tape.Node_Index,
	first_text:   int,
	first_text_n: int,
	first_decode: bool,
	has_children: bool,
	child_count:  int,
}

@(private = "file")
has_amp :: proc "contextless" (b: []u8) -> bool {
	for c in b {
		if c == '&' {
			return true
		}
	}
	return false
}

// Builds a `tape.Document` from simple XML text `src` in `allocator` (which `tape.destroy_document` frees).
@(private)
mock_xml_build :: proc(src: []u8, allocator: runtime.Allocator) -> (doc: tape.Document, err: tape.Error) {
	nodes := make([dynamic]tape.Node, allocator)
	facts := make([dynamic]tape.Fact, allocator)
	counts := make([dynamic]tape.Child_Count, allocator)
	pending_comments := make([dynamic]tape.Fact, allocator)
	stack := make([dynamic]Mock_Open_Elem, allocator)
	defer {
		delete(pending_comments)
		delete(stack)
	}

	present: bit_set[tape.Fact_Kind; u32]

	append(&nodes, tape.Node{lo = 0, n = 1, kind = .Object, role = .Value})
	append(&stack, Mock_Open_Elem{val_idx = 0, first_text = -1, has_children = true})

	flush_first_text :: proc(nodes: ^[dynamic]tape.Node, parent: ^Mock_Open_Elem) {
		if parent.first_text >= 0 {
			append(nodes, tape.Node{lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY})
			sp := tape.SPELLING_DECODE if parent.first_decode else 0
			append(nodes, tape.Node{lo = u64(parent.first_text), n = u32(parent.first_text_n), kind = .String, role = .Value, spelling = sp})
			parent.child_count += 1
			parent.first_text = -1
			parent.first_text_n = 0
			parent.first_decode = false
		}
	}

	i := 0
	for i < len(src) {
		if src[i] == '<' {
			// DOCTYPE `<!DOCTYPE ...>`
			if i + 9 <= len(src) && string(src[i:i + 9]) == "<!DOCTYPE" {
				lo := i
				for i < len(src) && src[i] != '>' {
					i += 1
				}
				if i < len(src) {
					i += 1
				}
				append(&facts, tape.Fact{lo = u64(lo), node = tape.ROOT, n = u32(i - lo), spelling = tape.fact_spelling(0, 0), kind = .Doctype})
				present += {.Doctype}
				continue
			}
			// Processing instruction `<?...?>`
			if i + 2 <= len(src) && src[i + 1] == '?' {
				lo := i
				i += 2
				for i + 2 <= len(src) && !(src[i] == '?' && src[i + 1] == '>') {
					i += 1
				}
				if i + 2 <= len(src) {
					i += 2
				}
				parent := &stack[len(stack) - 1]
				fk := tape.Fact_Kind.Instruction if len(stack) == 1 else .Instruction_Foot
				append(&facts, tape.Fact{lo = u64(lo), node = parent.val_idx, n = u32(i - lo), spelling = tape.fact_spelling(2, 2), kind = fk})
				present += {fk}
				continue
			}
			// Comment `<!-- ... -->`
			if i + 4 <= len(src) && string(src[i:i + 4]) == "<!--" {
				lo := i
				i += 4
				for i + 3 <= len(src) && string(src[i:i + 3]) != "-->" {
					i += 1
				}
				if i + 3 <= len(src) {
					i += 3
				}
				append(&pending_comments, tape.Fact{lo = u64(lo), node = 0, n = u32(i - lo), spelling = tape.fact_spelling(4, 3), kind = .Comment})
				present += {.Comment}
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
					for c in pending_comments {
						f := c
						f.node = top.val_idx
						append(&facts, f)
					}
					clear(&pending_comments)
					if top.has_children {
						nodes[top.val_idx].kind = .Object
						nodes[top.val_idx].n = u32(len(nodes)) - u32(top.val_idx)
						nodes[top.val_idx].spelling = u16(min(top.child_count, int(tape.MAX_CHILDREN)))
						if top.child_count >= int(tape.MAX_CHILDREN) {
							append(&counts, tape.Child_Count{node = top.val_idx, count = u32(top.child_count)})
						}
					} else if top.first_text >= 0 {
						nodes[top.val_idx].kind = .String
						nodes[top.val_idx].lo = u64(top.first_text)
						nodes[top.val_idx].n = u32(top.first_text_n)
						nodes[top.val_idx].spelling = tape.SPELLING_DECODE if top.first_decode else 0
					} else {
						nodes[top.val_idx].kind = .Null
						nodes[top.val_idx].n = 0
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
				flush_first_text(&nodes, parent)
			}
			parent.child_count += 1

			append(&nodes, tape.Node{lo = u64(name_lo), n = u32(name_hi - name_lo), kind = .String, role = .Key})
			val_idx := tape.Node_Index(len(nodes))
			append(&nodes, tape.Node{lo = u64(tag_start), n = 0, kind = .Null, role = .Value})

			for c in pending_comments {
				f := c
				f.node = val_idx
				append(&facts, f)
			}
			clear(&pending_comments)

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
				attr_name_end := i
				for attr_name_end > attr_lo && (src[attr_name_end - 1] == ' ' || src[attr_name_end - 1] == '\t') {
					attr_name_end -= 1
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
				val_hi := i
				if quote != 0 && i < len(src) && src[i] == quote {
					i += 1
				}
				attr_hi := i
				marks: tape.Fact_Marks
				if has_amp(src[val_lo:val_hi]) {
					marks += {.Decodes}
				}
				if fact, ok := tape.attribute_fact(val_idx, u64(attr_lo), u32(attr_name_end - attr_lo), u64(attr_hi), marks); ok {
					append(&facts, fact)
					present += {.Attribute}
				}
			}

			if !self_close {
				append(&stack, Mock_Open_Elem{val_idx = val_idx, first_text = -1})
			}
			continue
		}
		// Text run until next `<`
		text_lo := i
		for i < len(src) && src[i] != '<' {
			i += 1
		}
		dec := has_amp(src[text_lo:i])
		parent := &stack[len(stack) - 1]
		if parent.has_children {
			append(&nodes, tape.Node{lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY})
			sp := tape.SPELLING_DECODE if dec else 0
			append(&nodes, tape.Node{lo = u64(text_lo), n = u32(i - text_lo), kind = .String, role = .Value, spelling = sp})
			parent.child_count += 1
		} else if parent.first_text < 0 {
			parent.first_text = text_lo
			parent.first_text_n = i - text_lo
			parent.first_decode = dec
		}
	}

	root := stack[0]
	nodes[0].n = u32(len(nodes))
	nodes[0].spelling = u16(min(root.child_count, int(tape.MAX_CHILDREN)))
	if root.child_count >= int(tape.MAX_CHILDREN) {
		append(&counts, tape.Child_Count{node = 0, count = u32(root.child_count)})
	}

	// Stable insertion sort on `facts` by `node` (facts are nearly sorted).
	for j := 1; j < len(facts); j += 1 {
		key := facts[j]
		k := j - 1
		for k >= 0 && facts[k].node > key.node {
			facts[k + 1] = facts[k]
			k -= 1
		}
		facts[k + 1] = key
	}

	doc = tape.Document {
		src        = src,
		nodes      = nodes[:],
		facts      = facts[:],
		counts     = counts[:],
		present    = present,
		format     = &MOCK_XML_FMT,
		root_close = u64(len(src)),
		allocator  = allocator,
	}
	return doc, nil
}
