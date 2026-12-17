package xsd

import "stury:lib/core/tape"

@(private)
XSD_NAMESPACE :: "http://www.w3.org/2001/XMLSchema"

@(private)
UNBOUNDED :: max(u64)

@(private)
DEFAULT_MAX_DEPTH :: 128

@(private)
DEFAULT_MAX_NODES :: 65536

// Options shared by both `compile_xsd` and `compile_dtd`.
// Note on `targetNamespace`: element local names are emitted without namespace prefixes, and `targetNamespace` is
// recorded on `Description.uri`. During XML checking, prefixed instance elements (`pfx:local`) match their local
// schema member after verifying their active `xmlns`/`xmlns:pfx` binding against `Description.uri`.
Compile_Options :: struct {
	root_element:  string,      // explicit root element name; empty picks default global element / DOCTYPE root
	root_type:     string,      // XSD only: explicit global `xs:complexType`/`xs:simpleType` when `root_element == ""`
	budget:        tape.Budget, // depth, nodes, steps, memory, expansion limits (0 = default/unbounded)
	assert_format: Maybe(bool), // XSD `xs:anyURI` format assertion; default true
	unwrap_root:   bool,        // false (default): wrap root as `{"<root>": ...}` matching XML tape; true: inner type
}
