package xsd

import "stury:lib/core/tape"

@(private)
UNBOUNDED :: max(u64)

@(private)
DEFAULT_MAX_DEPTH :: 128

@(private)
DEFAULT_MAX_NODES :: 65536

@(private)
DEFAULT_MAX_STEPS :: 1_000_000

// Options shared by both `compile_xsd` and `compile_dtd`.
// Note on `targetNamespace`: element local names are emitted without namespace prefixes, and `targetNamespace` is
// recorded on `Description.uri`. During XML checking, prefixed instance elements (`pfx:local`) match their local
// schema member after verifying their active `xmlns`/`xmlns:pfx` binding against `Description.uri`.
Compile_Options :: struct {
	budget:        tape.Budget, // 0 = depth 128, nodes 65_536, steps 1_000_000, memory/expansion unbounded
	assert_format: Maybe(bool), // compile_xsd only: xs:anyURI format assertion (default true; ignored by compile_dtd)
}
