package xml

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Typed XML unmarshaling backed by `typed.unmarshal_doc`. Struct fields honor `xml:"..."`
// tags first, then `stury:"..."` (or a prebuilt `Plan` when provided). Supports child elements,
// attributes, `#text`/`$text` content, and repeated sibling elements mapped to slices/arrays.

Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
Typed_Refusal :: typed.Typed_Refusal

// Reads `src`, an XML text of `spec`, into `target`. Absent fields keep destination defaults.
@(require_results)
unmarshal :: proc(src: []u8, target: ^$T, spec := Spec.Xml, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	s := spec
	cfg := typed.Doc_Unmarshal_Config{tag = TAG, rules = &RULES, ignore_attr_marks = ATTR_MARK_NS}
	return typed.unmarshal_doc(src, target, T, &FORMATS[spec], read, opts, cfg, xml_build_doc, &s, allocator)
}

@(private = "file")
xml_build_doc :: proc(src: []u8, opts: tape.Options, scratch: runtime.Allocator, ctx: rawptr) -> (tape.Document, tape.Error) {
	return build(src, (^Spec)(ctx)^, opts, scratch)
}
