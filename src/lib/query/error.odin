package query

import "stury:lib/core/tape"

// The errors of the engine's operations, as values: what went wrong, in which operation, on which operands, and where
// in the data when the caller knows it. A query language renders them in its own words.

Error_Kind :: enum u8 {
	None,
	Types, // `op` takes no value of the type of `a` (and `b`)
	Zero_Divisor, // `a` divided by `b`, which is zero
	Range, // an index, count, code point or size out of what `op` takes
	Parse, // `a`, a text, does not read as `op` reads it: `detail` says why
	Raised, // a value a program raised, `a`
	Pattern, // `a` does not compile as a regular expression: `detail` says why
	Memory, // the memory budget ran out, or the allocator refused
	Budget, // the budget dimension `budget` ran out
	Depth, // a value or a path goes past the depth budget, in `op`
}

// The engine's operations, which an error names.
Op :: enum u8 {
	None,
	Add,
	Subtract,
	Multiply,
	Divide,
	Remainder,
	Negate,
	Compare,
	Equal,
	Merge, // an object merged into another, member by member
	Index, // a member or element of `a` by `b`
	Slice,
	Iterate,
	Length,
	Keys,
	Contains,
	To_Text,
	Repeat,
	Set_Path,
	Delete_Paths,
	Get_Path,
	Sort,
	Group,
	Range,
	Match,
	Format,
	Time,
	Search, // a binary search of `a`, which is no array
	Encode,
	Url, // a text read as a URL reference
	Logfmt, // a text read as a line of logfmt
	Number_Format, // a number written by a format text
	Address, // a text read as an IP address or a network
	Pointer, // a text read as an RFC 6901 pointer
	Aggregate,
	Set, // a union, intersection or difference of arrays
	Reshape, // a melt or pivot of an array of objects
}

Error :: struct {
	kind:   Error_Kind,
	op:     Op,
	budget: tape.Budget_Kind,
	sub:    u8, // frontend-specific fault sub-code (e.g. jq `Time_Fault` when `op == .Time`)
	a, b:   Value, // held
	detail: string, // borrowed, rodata or the run's
}
