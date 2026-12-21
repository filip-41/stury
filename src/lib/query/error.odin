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
	Keys,
	Contains,
	To_Text,
	Repeat,
	Set_Path,
	Delete_Paths,
	Get_Path,
	Sort,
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

// Sub-codes in `Error.sub` when `op == .Format` (e.g. host `decode` callbacks).
Codec_Fault :: enum u8 {
	None = 0, // fatal or unsupported format
	Bad_Input, // wrong input type for format (e.g. non-string/bytes, or non-bytes for binary format)
	Parse, // malformed input payload
}

Error :: struct {
	kind:   Error_Kind,
	op:     Op,
	budget: tape.Budget_Kind,
	sub:    u8, // frontend-specific fault sub-code (e.g. jq `Time_Fault` when `op == .Time`, `Codec_Fault` when `op == .Format`)
	a, b:   Value, // held
	detail: string, // borrowed, rodata or the run's
}

// Concise human-readable summary of `e`, preferring a raised string or `e.detail` before falling back to `e.kind`.
error_summary :: proc "contextless" (e: ^Error, fallback := "query failed") -> string {
	if e == nil {
		return fallback
	}
	if e.kind == .Raised && type_of(e.a) == .String && len(text_of(e.a)) > 0 {
		return text_of(e.a)
	}
	if len(e.detail) > 0 {
		return e.detail
	}
	switch e.kind {
	case .Types:        return "type error"
	case .Zero_Divisor: return "division by zero"
	case .Range:        return "index out of range"
	case .Parse:        return "parse error"
	case .Pattern:      return "invalid pattern"
	case .Memory:       return "out of memory"
	case .Budget:       return "budget exceeded"
	case .Depth:        return "depth limit exceeded"
	case .Raised, .None:
	}
	return fallback
}

// Sets `Heap.err` and returns `.Error`. The operands are retained, as the error outlives them.
fail :: proc(h: ^Heap, kind: Error_Kind, op: Op, a := ABSENT, b := ABSENT, detail := "") -> Status {
	clear_error(h)
	h.err = {kind = kind, op = op, a = retain(a), b = retain(b), detail = detail}
	return .Error
}

@(cold)
fail_memory :: proc(h: ^Heap) -> Status {
	return fail(h, .Memory, .None)
}

// Raises a user-visible string error on `Heap.err` (concatenating `parts`), returning `.Error`.
@(cold)
raise_text :: proc(h: ^Heap, parts: ..string) -> Status {
	total := 0
	for p in parts {
		total += len(p)
	}
	tv, buf, st := make_text(h, total)
	if st != .Ok {
		return st
	}
	off := 0
	for p in parts {
		copy(buf[off:off + len(p)], p)
		off += len(p)
	}
	defer release(h, tv)
	return fail(h, .Raised, .None, tv)
}

// Gives up the error `Heap.err` holds, and leaves none.
clear_error :: proc(h: ^Heap) {
	destroy_error(h, &h.err)
}

// The error `Heap.err` holds, which the caller now owns, leaving none.
take_error :: proc(h: ^Heap) -> Error {
	e := h.err
	h.err = {}
	return e
}

destroy_error :: proc(h: ^Heap, e: ^Error) {
	release(h, e.a)
	release(h, e.b)
	e^ = {}
}
