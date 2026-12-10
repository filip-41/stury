package css

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// CSS selectors over a markup document: the static part of Selectors Level 4, compiled once by `compile` and matched by
// `select`. A selector is held as flat runs: a list is a run of complex selectors, a complex selector a run of compounds
// from left to right, and a compound a run of tests, every one of which an element passes.

// A compiled selector list. Its runs index each other, and `text` holds every name and value with its escapes decoded.
// `destroy` frees it.
Selector :: struct {
	list:      Run,
	complexes: [dynamic]Complex,
	compounds: [dynamic]Compound,
	tests:     [dynamic]Test,
	text:      [dynamic]u8,
}

// Frees what `compile` made.
destroy :: proc(sel: ^Selector) {
	delete(sel.complexes)
	delete(sel.compounds)
	delete(sel.tests)
	delete(sel.text)
	sel^ = {}
}

// A run of `n` entries of one of a selector's arrays, from `lo`.
@(private)
Run :: struct {
	lo, n: u32,
}

// How a compound relates to the one left of it, or for the first compound of a relative selector to the element
// `:has` tests.
@(private)
Combinator :: enum u8 {
	Descendant,
	Child,
	Next, // `+`
	Subsequent, // `~`
}

@(private)
Complex :: struct {
	compounds: Run,
	relative:  bool, // an argument of `:has`, whose first compound relates to the element tested
}

@(private)
Compound :: struct {
	tests:      Run,
	combinator: Combinator,
}

@(private)
Test_Kind :: enum u8 {
	Type,
	Attribute,
	Is, // `:is` and `:where`
	Not,
	Has,
	Root,
	Empty,
	Nth,          // every `:nth-*` and the child and type positions, by `flags` and `list`
	Type_Ns,      // namespaced type selector (`*|local`, `|local`, `p|local`, `|`, `p|*`)
	Attribute_Ns, // namespaced attribute selector (`[*|attr]`, `[|attr]`, `[p|attr]`)
}

@(private)
Attribute_Op :: enum u8 {
	Exists,
	Equals,
	Includes, // `~=`
	Dash, // `|=`
	Prefix, // `^=`
	Suffix, // `$=`
	Substring, // `*=`
}

@(private)
Test_Flag :: enum u8 {
	Fold,         // the `i` flag: the value compares ASCII case-insensitively
	Sensitive,    // the `s` flag: the value compares ASCII case-sensitively
	Last,         // counted from the last sibling
	Of_Type,      // counted among the siblings of the element's name
	Ns_Any,       // `*|local` namespace wildcard
	Ns_None,      // `|local` or `|*` no-namespace constraint
	Ns_Prefix,    // `p|local` or `p|*` namespace prefix (stored in `Test.list`)
	Html_Ci_Attr, // HTML attribute whose value compares ASCII case-insensitively unless `s` is set
}

@(private)
Test_Flags :: bit_set[Test_Flag; u8]

@(private)
Test_Payload :: struct #raw_union {
	match: struct {
		name, value: Run,
	},
	nth: struct {
		a, b: i64,
	},
	named: struct { // a `.Type`'s name, and its first eight bytes as `kernel.load8` reads them, zero past its end
		name: Run,
		word: u64,
	},
}

// One test of a compound. `payload.named` holds the name and 8-byte prefix word for `.Type`, `payload.match` holds
// `name` and `value` runs of `text` for `.Attribute`, `payload.nth` (`a`, `b`) holds `An+B` for `.Nth` (an element's
// position `p >= 1` passes when `p = a*n + b` for some `n >= 0`), and `list` is a run of `complexes`: the argument of
// `:is`, `:not` and `:has`, or the `of S` of `:nth-child`, empty for none.
@(private)
Test :: struct {
	payload: Test_Payload,
	list:    Run,
	kind:    Test_Kind,
	op:      Attribute_Op,
	flags:   Test_Flags,
}

#assert(size_of(Test) == 32)

// The details of a selector's faults, `Fault.detail` under `RULES`.
Detail :: enum u8 {
	None,
	Syntax,
	Pseudo_Class,
	Pseudo_Element,
	Namespace,
	Nesting,
}

// The fault table of a selector, which every fault `compile` returns points to.
@(rodata)
RULES := tape.Rules {
	"css",
	{
		{},
		{"syntax", "Invalid selector"},
		{"pseudo_class", "Unsupported pseudo-class"},
		{"pseudo_element", "Unsupported pseudo-element"},
		{"namespace", "Unsupported namespace prefix"},
		{"nesting", "Selector nested too deeply"},
	},
}

// The deepest nesting of `:is`, `:not`, `:has` and `:nth-child(of S)` a selector holds.
MAX_NESTING :: 32

// The most compounds along any chain of nested selectors. Matching recurses at most this many frames across
// complex selectors and nested `:is`/`:where`/`:not`/`:has`/`:nth-child(of S)`, bounding native stack use.
MAX_COMPOUNDS :: 256

// Whether `a` and `b` are the same text but for the case of ASCII letters.
@(private)
fold_equal :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

// Shrinks dynamic array `arr` to `n` (`0 <= n <= len(arr)`) without calling `runtime._resize_dynamic_array`.
@(private)
shrink_to :: #force_inline proc "contextless" (arr: ^[dynamic]$T, n: int) {
	(^runtime.Raw_Dynamic_Array)(arr).len = n
}
