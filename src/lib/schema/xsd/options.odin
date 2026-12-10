package xsd

import "core:mem"
import "stury:lib/core/tape"

@(private)
XSD_NAMESPACE :: "http://www.w3.org/2001/XMLSchema"

@(private)
UNBOUNDED :: max(u64)

@(private)
DEFAULT_MAX_DEPTH :: 128

@(private)
DEFAULT_MAX_NODES :: 65536

// Controls how XML attributes (`xs:attribute` / `xs:attributeGroup` / `xs:anyAttribute` / DTD `<!ATTLIST>`) map into
// `rules.Description`:
// - `.Xml_Facts` (default): emits each element's attribute schema on `rules.Node.attributes` (validated natively
//   against XML `.Attribute` facts in both streaming `xml.check` and `check.check_document`, and compared in
//   `schema.compare`), without polluting JSON/object members; also records attribute declarations in `Schema_Meta`.
// - `.At_Prefix`: emits attributes as `"@name"` object members (`required`, `const`, `default`, `prohibited`), and
//   wraps attributed simpleContent as `{"#text": ..., "@attr": ...}` (for JSON/YAML projections with `@` attributes).
// - `.Flat_Members`: emits attributes as plain `"name"` object members (matching `schema.infer` / flat JSON objects).
Attribute_Mode :: enum u8 {
	Xml_Facts,
	At_Prefix,
	Flat_Members,
}

// Options shared by both `compile_xsd` and `compile_dtd`.
// Note on `targetNamespace`: element local names are emitted without namespace prefixes, and `targetNamespace` is
// recorded on `Description.uri`. During XML checking, prefixed instance elements (`pfx:local`) match their local
// schema member after verifying their active `xmlns`/`xmlns:pfx` binding against `Description.uri`.
Compile_Options :: struct {
	root_element:  string,         // explicit root element name; empty picks default global element / DOCTYPE root
	root_type:     string,         // XSD only: explicit global `xs:complexType`/`xs:simpleType` when `root_element == ""`
	budget:        tape.Budget,    // depth, nodes, steps, memory, expansion limits (0 = default/unbounded)
	assert_format: Maybe(bool),    // XSD `xs:anyURI` format assertion; default true
	attributes:    Attribute_Mode, // default `.Xml_Facts`
	unwrap_root:   bool,           // false (default): wrap root as `{"<root>": ...}` matching XML tape; true: inner type
}

Attr_Use :: enum u8 {
	Optional,
	Required,
	Prohibited,
}

Attr_Meta :: struct {
	element:     string,
	name:        string,
	type_name:   string,
	default_val: string,
	fixed_val:   string,
	use:         Attr_Use,
	has_default: bool,
	has_fixed:   bool,
}

// Optional metadata extracted alongside a compiled `rules.Description` (targetNamespace, root element name, and
// declared XML attributes for both XSD and DTD). Free with `schema_meta_destroy`.
Schema_Meta :: struct {
	target_namespace: string,
	root_element:     string,
	root_candidates:  int,
	attributes:       []Attr_Meta,
	arena:            mem.Dynamic_Arena,
}

schema_meta_destroy :: proc(m: ^Schema_Meta) {
	if m == nil {
		return
	}
	mem.dynamic_arena_destroy(&m.arena)
	m^ = {}
}
