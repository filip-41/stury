package tape

import "base:runtime"
import "stury:lib/base/spell"

// A path is a sequence of steps from a root value to target values, followed during a streaming read or document query.

// Selects an object member by its decoded key name.
Name :: distinct string

// Selects an array element by position; negative indices count from the end.
Index :: distinct int

// Selects every member of an object or element of an array, or the first `limit` children in source order.
// Under `.Last`, an object member is not final until the object closes, so `limit` only truncates objects under `.First`.
// Whole-path answer limits (like jq's `first(f)`) are configured on `demand_of` instead.
All :: struct {
	limit: i32, // <= 0 means no limit
}

// Selects array elements in `[lo, hi)` (either end may be negative to count from the end; `hi == nil` runs to the end),
// capped at the first `limit` elements. Indices are 32-bit to match kept-child indices and keep `Step` compact.
Slice :: struct {
	lo:    i32,
	hi:    Maybe(i32),
	limit: i32, // <= 0 means no limit
}

#assert(size_of(Slice) == 16)

// Recursive descent (`..` in jq and JSONPath): visits the value and every descendant in document order.
// Object members are visited as written (like `All`), and a following `Name` matches every occurrence (like `.Group`).
// Values that subsequent steps cannot enter produce no answer. `scan` refuses from-end steps after `Descend`
// (handled by `query`), and `find` refuses any step after `Descend`.
Descend :: struct {}

Step :: union #no_nil {
	Name,
	Index,
	All,
	Slice,
	Descend,
}

#assert(size_of(Step) == (24 when size_of(rawptr) == 8 else 20))

// Formats an RFC 6901 pointer for `steps` (`""` when empty), owned by the caller.
// Escapes `~` and `/` in `Name`, formats `Index` as signed decimal, and emits an empty `"/"` segment for other steps.
@(require_results)
pointer_of :: proc(steps: []Step, allocator: runtime.Allocator) -> (ptr: string, err: runtime.Allocator_Error) {
	if len(steps) == 0 {
		return "", nil
	}
	ibuf: [24]u8 = ---
	total: u64
	has_escapes := false
	for s in steps {
		total += 1
		#partial switch v in s {
		case Name:
			e := spell.token_escaped_len(string(v))
			if e < len(v) {
				return "", .Out_Of_Memory
			}
			total += u64(e)
			has_escapes |= e != len(v)
		case Index:
			total += u64(spell.put_i64(&ibuf[0], i64(v)))
		}
		if total > u64(max(int)) {
			return "", .Out_Of_Memory
		}
	}
	buf := alloc_exact(int(total), 1, allocator) or_return
	w := 0
	for s in steps {
		buf[w] = '/'
		w += 1
		#partial switch v in s {
		case Name:  w += copy(buf[w:], string(v)) if !has_escapes else spell.token_escape(buf[w:], string(v))
		case Index: w += copy(buf[w:], ibuf[:spell.put_i64(&ibuf[0], i64(v))])
		}
	}
	return string(buf[:w]), nil
}

// How much of a matched value a partial read retains. Scalars are always kept whole.
Grain :: enum u8 {
	Whole,
	Keys,   // keeps object keys (with container values left unread) or an array's length
	Exists, // keeps only existence and value kind (enough for truthiness checks)
}

// Policy for duplicate keys within one object:
// - `.Default`: use the format's own policy (`Format.dups`, e.g. `.Last` for JSON).
// - `.First` / `.Last`: builds keep one member per key; path reads select the first or last occurrence.
// - `.All`: builds keep every member; path reads refuse `.All`; document readers treat `.All` as `.Last`.
// - `.Refuse`: builds fail on the second occurrence; path reads refuse `.Refuse` unless `.Names_Ahead`; document readers treat `.Refuse` as `.Last`.
// - `.Group`: builds keep every member; path reads yield every occurrence in document order (e.g. repeated XML elements).
// Tabular rows follow the same rules via their header names: dropped cells stay stored in the row but are skipped by readers,
// and under `.Last` the header name resolves to its final column.
Duplicates :: enum u8 {
	Default,
	Last,
	First,
	All,
	Refuse,
	Group,
}

// Extra options specific to path reads (`find` and `scan`).
Read_Options :: struct {
	stop_early: bool, // stop walking once the answer is settled, without validating remaining bytes
}

// Result of a document-free `find` query: the matched value's source span, or why no value was reached.
Span_Answer :: struct {
	lo, hi:    u64, // authored source span; zero when `.Missing`
	kind:      Kind,
	outcome:   Presence, // `.Found`, `.Wrong_Kind` (step could not enter), or `.Missing`
	spelling:  u16,
	head:      u8, // leading syntax bytes before the value payload (e.g. opening quote)
	tail:      u8, // trailing syntax bytes after the value payload
	tolerated: bool, // true if input broke a tolerated rule within the bytes inspected
}

#assert(size_of(Span_Answer) == 24)

// Builds a scalar `Node` from a `.Found` scalar `Span_Answer` (`a.kind <= .Plain`, payload <= `max(u32)`) so format
// readers (`node_text`, `node_number`) can decode it directly. Returns a zero `Node` if `a` is not `.Found` or its
// delimiters exceed `a.hi - a.lo`.
@(require_results)
answer_node :: proc "contextless" (a: Span_Answer) -> Node {
	delims := u64(a.head) + u64(a.tail)
	if a.outcome != .Found || a.hi < a.lo || a.hi - a.lo < delims {
		return {}
	}
	return {lo = a.lo + u64(a.head), n = u32(a.hi - a.lo - delims), kind = a.kind, role = .Value, spelling = a.spelling}
}

// Reports whether path `prefix` is the first steps of `full`.
@(require_results)
steps_prefix :: proc "contextless" (prefix, full: []Step) -> bool {
	return len(prefix) <= len(full) && steps_equal(prefix, full[:len(prefix)])
}

// Reports whether two paths contain identical steps.
@(require_results)
steps_equal :: proc "contextless" (a, b: []Step) -> bool {
	if len(a) != len(b) {
		return false
	}
	for s, i in a {
		if s != b[i] {
			return false
		}
	}
	return true
}
