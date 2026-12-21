package mock_tape

import "base:runtime"
import "core:slice"
import "core:testing"
import "stury:lib/core/tape"

// Synthetic `tape.Document` builder shared by test packages (zero format-package imports).
// Zero-initializable (defaults to `context.allocator`) or initialized explicitly via `init`.

Doc_Builder :: struct {
	src:     [dynamic]u8,
	nodes:   [dynamic]tape.Node,
	facts:   [dynamic]tape.Fact,
	counts:  [dynamic]tape.Child_Count,
	present: tape.Facts,
	flags:   tape.Doc_Flags,
	format:  ^tape.Format,
	ext:     ^tape.Doc_Ext,
	alloc:   runtime.Allocator,
	doc:     tape.Document,
}

Table_Options :: struct {
	dups:            tape.Duplicates,
	unique_keys:     bool,
	header_spelling: u16,
	key_kind:        tape.Kind,
	cell_kind:       tape.Kind,
	placed_ragged:   bool, // synthesize `SPELLING_DECODE | SPELLING_PLACED` keys for ragged columns beyond `len(headers)`
	csv_separators:  bool, // write `,` and `\n` separators into `b.src`, placing header bytes before the root node
}

@(private = "file")
builder_alloc :: proc(b: ^Doc_Builder) -> runtime.Allocator {
	return b.alloc if b.alloc.procedure != nil else context.allocator
}

init :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil, flags := tape.Doc_Flags{}, allocator := context.allocator) {
	b^ = {format = fmt, flags = flags, alloc = allocator}
	b.src.allocator = allocator
	b.nodes.allocator = allocator
	b.facts.allocator = allocator
	b.counts.allocator = allocator
}

destroy :: proc(b: ^Doc_Builder) {
	a := builder_alloc(b)
	delete(b.src)
	delete(b.nodes)
	delete(b.facts)
	delete(b.counts)
	if b.ext != nil {
		free(b.ext, a)
	}
	b^ = {}
}

doc :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil) -> tape.Document {
	return {
		src        = b.src[:],
		nodes      = b.nodes[:],
		facts      = b.facts[:],
		counts     = b.counts[:],
		present    = b.present,
		flags      = b.flags,
		format     = fmt if fmt != nil else b.format,
		ext        = b.ext,
		root_close = u64(len(b.src)),
		allocator  = builder_alloc(b),
	}
}

finalize :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil) {
	if len(b.counts) > 1 {
		slice.stable_sort_by(b.counts[:], proc(a, b: tape.Child_Count) -> bool { return a.node < b.node })
	}
	if len(b.facts) > 1 {
		slice.stable_sort_by(b.facts[:], proc(a, b: tape.Fact) -> bool { return a.node < b.node })
	}
	b.doc = doc(b, fmt)
}

put_bytes :: proc(b: ^Doc_Builder, raw: []u8) -> (lo: u64, n: u32) {
	lo = u64(len(b.src))
	append(&b.src, ..raw)
	return lo, u32(len(raw))
}

put_str :: proc(b: ^Doc_Builder, s: string) -> (lo: u64, n: u32) {
	return put_bytes(b, transmute([]u8)s)
}

open :: proc(b: ^Doc_Builder, kind: tape.Kind, role := tape.Role.Value, extra_spelling := u16(0), write_delim := false) -> tape.Node_Index {
	lo := u64(len(b.src))
	if write_delim {
		append(&b.src, u8('{') if kind == .Object else u8('['))
	}
	idx := tape.Node_Index(len(b.nodes))
	append(&b.nodes, tape.Node{lo = lo, n = 1, kind = kind, role = role, spelling = extra_spelling})
	return idx
}

close :: proc(b: ^Doc_Builder, open_at: tape.Node_Index, children: int, write_delim := false) {
	if write_delim {
		append(&b.src, u8('}') if b.nodes[open_at].kind == .Object else u8(']'))
	}
	b.nodes[open_at].n = u32(len(b.nodes)) - u32(open_at)
	flags := b.nodes[open_at].spelling &~ tape.MAX_CHILDREN
	b.nodes[open_at].spelling = flags | u16(min(children, int(tape.MAX_CHILDREN)))
	if children >= int(tape.MAX_CHILDREN) {
		append(&b.counts, tape.Child_Count{node = open_at, count = u32(children)})
	}
}

scalar :: proc(b: ^Doc_Builder, kind: tape.Kind, raw: string, role := tape.Role.Value, spelling := u16(0)) -> tape.Node_Index {
	lo, n := put_str(b, raw)
	idx := tape.Node_Index(len(b.nodes))
	append(&b.nodes, tape.Node{lo = lo, n = n, kind = kind, role = role, spelling = spelling})
	return idx
}

str :: proc(b: ^Doc_Builder, role: tape.Role, text: string, extra_sp := u16(0)) -> tape.Node_Index {
	return scalar(b, .String, text, role, extra_sp)
}

plain :: proc(b: ^Doc_Builder, text: string) -> tape.Node_Index {
	return scalar(b, .Plain, text)
}

bytes :: proc(b: ^Doc_Builder, raw: []u8, role := tape.Role.Value, spelling := u16(0)) -> tape.Node_Index {
	lo, n := put_bytes(b, raw)
	idx := tape.Node_Index(len(b.nodes))
	append(&b.nodes, tape.Node{lo = lo, n = n, kind = .Bytes, role = role, spelling = spelling})
	return idx
}

num :: proc(b: ^Doc_Builder, text: string, spelling := u16(0)) -> tape.Node_Index {
	sp := spelling
	if sp == 0 {
		has_point, has_exp := false, false
		for c in transmute([]u8)text {
			if c == '.' {
				has_point = true
			} else if c == 'e' || c == 'E' {
				has_exp = true
			}
		}
		if has_point { sp |= tape.NUMBER_POINT }
		if has_exp { sp |= tape.NUMBER_EXP }
	}
	return scalar(b, .Number, text, .Value, sp)
}

bool_val :: proc(b: ^Doc_Builder, v: bool) -> tape.Node_Index {
	return scalar(b, .True if v else .False, "true" if v else "false")
}

null_val :: proc(b: ^Doc_Builder) -> tape.Node_Index {
	return scalar(b, .Null, "null")
}

// Appends a fact to `node`. Resolves `.Tag_Number` payloads when `b.format` provides `number`.
fact :: proc(b: ^Doc_Builder, node: tape.Node_Index, kind: tape.Fact_Kind, raw: string, spelling := u16(0)) {
	lo, n := put_str(b, raw)
	f := tape.Fact{lo = lo, node = node, n = n, spelling = spelling, kind = kind}
	if kind == .Tag_Number && b.format != nil && b.format.number != nil {
		f = tape.tag_number_fact(b.src[:], b.format, f)
	}
	append(&b.facts, f)
	b.present += {kind}
}

// Appends a fact with explicit delimiter lead/tail spelling (or `name=value` parsing for `.Attribute`).
fact_span :: proc(b: ^Doc_Builder, node: tape.Node_Index, kind: tape.Fact_Kind, raw: string, lead := u8(0), tail := u8(0), extra_sp := u16(0)) {
	lo, n := put_str(b, raw)
	f := tape.Fact{lo = lo, n = n, node = node, kind = kind, spelling = tape.fact_spelling(lead, tail) | extra_sp}
	if kind == .Attribute {
		f.spelling = u16(len(raw))
		for c, i in transmute([]u8)raw {
			if c == '=' {
				f.spelling = u16(i)
				break
			}
		}
		if extra_sp & tape.SPELLING_DECODE != 0 {
			f.marks += {.Decodes}
		}
	}
	append(&b.facts, f)
	b.present += {kind}
}

// Builds a single-table `Tabular_Ext` document at the current root of `b`.
build_table :: proc(b: ^Doc_Builder, headers: []string, rows: [][]string, opts := Table_Options{}) {
	a := builder_alloc(b)
	key_kind := opts.key_kind if opts.key_kind != nil else tape.Kind.Plain
	cell_kind := opts.cell_kind if opts.cell_kind != nil else tape.Kind.Plain

	max_cols := len(headers)
	if opts.placed_ragged {
		for row in rows {
			max_cols = max(max_cols, len(row))
		}
	}
	keys := make([]tape.Token, max_cols, a)
	defer delete(keys, a)

	write_keys :: proc(b: ^Doc_Builder, headers: []string, keys: []tape.Token, key_kind: tape.Kind, header_spelling: u16, csv_sep: bool) {
		for i in 0 ..< len(keys) {
			if i < len(headers) {
				lo, n := put_str(b, headers[i])
				keys[i] = tape.Token{lo = lo, n = n, kind = key_kind, role = .Key, spelling = header_spelling}
				if csv_sep {
					append(&b.src, ',')
				}
			} else {
				keys[i] = tape.Token{lo = u64(i + 1), n = 0, kind = key_kind, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_PLACED}
			}
		}
		if csv_sep {
			append(&b.src, '\n')
		}
	}

	if opts.csv_separators {
		write_keys(b, headers, keys, key_kind, opts.header_spelling, true)
	}

	root := open(b, .Array)
	first_row := tape.Node_Index(len(b.nodes))
	for row in rows {
		r := open(b, .Object)
		for cell in row {
			scalar(b, cell_kind, cell)
			if opts.csv_separators {
				append(&b.src, ',')
			}
		}
		if opts.csv_separators {
			append(&b.src, '\n')
		}
		close(b, r, len(row))
	}
	close(b, root, len(rows))

	if !opts.csv_separators {
		write_keys(b, headers, keys, key_kind, opts.header_spelling, false)
	}

	tables := [1]tape.Table{
		{
			node        = root,
			keys_lo     = 0,
			keys_n      = u32(len(keys)),
			first_row   = first_row,
			unique_keys = b32(opts.unique_keys),
		},
	}
	ext, err := tape.ext_make({format = tape.Tabular_Ext{tables = tables[:], keys = keys, dups = opts.dups}}, a)
	assert(err == nil)
	b.ext = ext
}

// Asserts that two `tape.Document`s match node-for-node, fact-for-fact, count-for-count, and `root_close`.
docs_semantically_equal :: proc(t: ^testing.T, a, b: ^tape.Document, label: string, loc := #caller_location) {
	testing.expectf(t, len(a.nodes) == len(b.nodes), "%s: node count mismatch: spliced=%d fresh=%d", label, len(a.nodes), len(b.nodes), loc = loc)
	if len(a.nodes) != len(b.nodes) {
		return
	}
	for i in 0 ..< len(a.nodes) {
		na, nb := a.nodes[i], b.nodes[i]
		testing.expectf(t, na == nb,
			"%s: node[%d] mismatch: spliced=%v fresh=%v", label, i, na, nb, loc = loc)
	}
	testing.expectf(t, len(a.facts) == len(b.facts), "%s: fact count mismatch: spliced=%d fresh=%d", label, len(a.facts), len(b.facts), loc = loc)
	for i in 0 ..< min(len(a.facts), len(b.facts)) {
		fa, fb := a.facts[i], b.facts[i]
		testing.expectf(t, fa == fb, "%s: fact[%d] mismatch: spliced=%v fresh=%v", label, i, fa, fb, loc = loc)
	}
	testing.expectf(t, len(a.counts) == len(b.counts), "%s: count len mismatch: spliced=%d fresh=%d", label, len(a.counts), len(b.counts), loc = loc)
	for i in 0 ..< min(len(a.counts), len(b.counts)) {
		testing.expectf(t, a.counts[i] == b.counts[i], "%s: count[%d] mismatch: spliced=%v fresh=%v", label, i, a.counts[i], b.counts[i], loc = loc)
	}
	testing.expectf(t, a.root_close == b.root_close, "%s: root_close mismatch: spliced=%d fresh=%d", label, a.root_close, b.root_close, loc = loc)
}
