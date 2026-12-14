package cbor_tests

import "core:strings"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:testkit"

// Helpers the CBOR tests share: neutral document dumps and spec table for `testkit/laws_binary.odin`.

CBOR_DUMP_OPTS :: testkit.Binary_Dump_Opts{
	show_cbor_simple = true,
	decode_bytes     = true,
}

cbor_specs :: proc() -> [len(cbor.Spec)]testkit.Binary_Spec {
	out: [len(cbor.Spec)]testkit.Binary_Spec
	for spec in cbor.Spec {
		out[int(spec)] = {cbor.reads(spec), cbor.as(spec)}
	}
	return out
}

text_of :: proc(doc: ^tape.Document, at: tape.Node_Index) -> (string, bool) {
	return testkit.node_text_temp(doc, at)
}

dump :: proc(b: ^strings.Builder, doc: ^tape.Document, i: tape.Node_Index) -> tape.Node_Index {
	return testkit.binary_dump(b, doc, i, CBOR_DUMP_OPTS)
}

dumped :: proc(src: []u8, spec := cbor.Spec.Cbor, opts := cbor.Options{}) -> string {
	return testkit.binary_dumped(cbor.reads(spec), cbor.as(spec), src, opts, CBOR_DUMP_OPTS)
}
