package msgpack_tests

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
synth_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

@(private = "file")
synth_close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	last := doc.nodes[at + tape.Node_Index(doc.nodes[at].n) - 1]
	return last.lo + u64(last.n), true
}

MSGPACK_DUMP_OPTS :: testkit.Binary_Dump_Opts{
	show_ext_tags = true,
	distinct_uint = true,
}

msgpack_specs :: proc() -> [len(msgpack.Spec)]testkit.Binary_Spec {
	out: [len(msgpack.Spec)]testkit.Binary_Spec
	for spec in msgpack.Spec {
		out[int(spec)] = {msgpack.reads(spec), msgpack.as(spec)}
	}
	return out
}

text_of :: proc(doc: ^tape.Document, at: tape.Node_Index) -> (string, bool) {
	return testkit.node_text_temp(doc, at)
}

dump :: proc(b: ^strings.Builder, doc: ^tape.Document, i: tape.Node_Index) -> tape.Node_Index {
	return testkit.binary_dump(b, doc, i, MSGPACK_DUMP_OPTS)
}

dumped :: proc(src: []u8, spec := msgpack.Spec.Msgpack, opts := msgpack.Options{}) -> string {
	return testkit.binary_dumped(msgpack.reads(spec), msgpack.as(spec), src, opts, MSGPACK_DUMP_OPTS)
}
