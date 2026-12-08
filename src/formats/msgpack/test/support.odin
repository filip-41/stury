package msgpack_tests

import "core:fmt"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// Shared helpers for MessagePack tests: neutral document dumps and synthetic foreign format fixtures.

@(rodata)
SYNTH_FORMAT := tape.Format {
	name      = "synth-foreign",
	id        = tape.Format_Id(200),
	facts     = {.Comment, .Tag, .Tag_Number},
	dups      = .Last,
	bounds    = synth_bounds,
	decode    = synth_decode,
	room      = synth_room,
	number    = synth_number,
	same_text = synth_same_text,
	key_hash  = synth_key_hash,
	close_end = synth_close_end,
}

@(private = "file")
synth_bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (u8, u8) {
	_ = src
	_ = t
	return 0, 0
}

// Decodes foreign `.Bytes` with `SPELLING_DECODE` by stripping `'|'` chunk markers; all other scalars read raw bytes.
@(private = "file")
synth_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	span := src[t.lo:][:t.n]
	if t.kind == .Bytes && t.spelling & tape.SPELLING_DECODE != 0 {
		if len(buf) < len(span) {
			return "", false
		}
		w := 0
		for b in span {
			if b != '|' {
				buf[w] = b
				w += 1
			}
		}
		return string(buf[:w]), true
	}
	return string(span), true
}

@(private = "file")
synth_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	return int(t.n)
}

@(private = "file")
synth_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	n, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return n
}

@(private = "file")
synth_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

@(private = "file")
synth_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n])
}

@(private = "file")
synth_close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	last := doc.nodes[at + tape.Node_Index(doc.nodes[at].n) - 1]
	return last.lo + u64(last.n), true
}

// Decodes scalar node `at` of `doc` using a temporary buffer sized by `text_room`.
text_of :: proc(doc: ^tape.Document, at: tape.Node_Index) -> (string, bool) {
	buf := make([]u8, max(tape.text_room(doc, at), int(doc.nodes[at].n)), context.temp_allocator)
	return msgpack.node_text(doc, at, buf)
}

// Writes a neutral textual dump of node `i` and returns the node index after its subtree.
dump :: proc(b: ^strings.Builder, doc: ^tape.Document, i: tape.Node_Index) -> tape.Node_Index {
	for f in tape.facts_of(doc, i) {
		if f.kind == .Tag_Number {
			if n, ok := msgpack.fact_number(doc, f); ok {
				fmt.sbprintf(b, "ext(%d):", i64(n.bits))
			}
		}
	}
	node := doc.nodes[i]
	switch node.kind {
	case .Null:
		strings.write_string(b, "null")
	case .False:
		strings.write_string(b, "false")
	case .True:
		strings.write_string(b, "true")
	case .Number:
		if node.role == .Key {
			s, _ := text_of(doc, i)
			fmt.sbprintf(b, "%q", s)
			break
		}
		n, _ := msgpack.node_number(doc, i)
		switch n.kind {
		case .Int:
			fmt.sbprintf(b, "i:%d", i64(n.bits))
		case .Uint:
			fmt.sbprintf(b, "u:%d", n.bits)
		case .Float:
			f := transmute(f64)n.bits
			if f != f {
				strings.write_string(b, "nan")
			} else {
				fmt.sbprintf(b, "f:%016x", n.bits)
			}
		case .Wide:
			strings.write_string(b, "wide")
		}
	case .Bytes:
		if node.role == .Key {
			s, _ := text_of(doc, i)
			fmt.sbprintf(b, "%q", s)
			break
		}
		strings.write_string(b, "h:")
		payload := msgpack.span_bytes(doc, node.lo, node.n)
		for c in payload {
			fmt.sbprintf(b, "%02x", c)
		}
	case .String, .Plain:
		s, _ := text_of(doc, i)
		fmt.sbprintf(b, "%q", s)
	case .Array, .Object:
		strings.write_byte(b, '[' if node.kind == .Array else '{')
		end := i + tape.Node_Index(node.n)
		k := i + 1
		for first := true; k < end; first = false {
			if !first {
				strings.write_byte(b, ',')
			}
			if node.kind == .Object {
				k = dump(b, doc, k)
				strings.write_byte(b, ':')
			}
			k = dump(b, doc, k)
		}
		strings.write_byte(b, ']' if node.kind == .Array else '}')
		return end
	case .End:
	}
	return i + 1
}

// Returns the neutral dump of `src` under `spec`, or the fault code on error.
dumped :: proc(src: []u8, spec := msgpack.Spec.Msgpack, opts := msgpack.Options{}) -> string {
	doc, err := msgpack.build(src, spec, opts, context.temp_allocator)
	if err != nil {
		return testkit.code_of(err)
	}
	b := strings.builder_make(context.temp_allocator)
	dump(&b, &doc, msgpack.ROOT)
	return strings.to_string(b)
}
