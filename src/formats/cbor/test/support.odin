package cbor_tests

import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:testkit"

// Helpers the CBOR tests share: neutral document dumps, Appendix A container rows, and spec table for `testkit/laws_binary.odin`.

APPENDIX_A_CONTAINERS := [?]string{
	"a201020304", "a26161016162820203", "826161a161626163", "a56161614161626142616361436164614461656145",
	"5f42010243030405ff", "7f657374726561646d696e67ff", "9fff", "9f018202039f0405ffff", "9f01820203820405ff",
	"83018202039f0405ff", "83019f0203ff820405", "bf61610161629f0203ffff", "826161bf61626163ff", "bf6346756ef563416d7421ff",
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

dumped :: proc(src: []u8, spec := cbor.Spec.Cbor, opts := cbor.Options{}) -> string {
	return testkit.binary_dumped(cbor.reads(spec), cbor.as(spec), src, opts, {show_cbor_simple = true, decode_bytes = true})
}
