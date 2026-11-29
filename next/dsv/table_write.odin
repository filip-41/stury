package dsv

import "base:runtime"
import "core:bytes"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// The writer of a delimited text, a record a line, whose format gives the rules of its cells: how a cell that holds
// the delimiter, a quote or a line end is spelled, or that it cannot be. A document writes as a table when its value
// is a table a delimited read built, an array whose elements are all objects, under the union of their keys in the
// order they come, or all arrays, or all scalars, a cell a record, with no header, an object as one record, or a scalar
// as one cell.

// Writes value `opts.node` of `doc` as a delimited text whose cells `cells` spells and whose options are `d`, its
// delimiter resolved, for target `target`. Comments on the table and its records are written as comment lines under a
// comment byte. Returns the fact kinds dropped.
@(private, require_results)
table :: proc(out: ^write.Out, doc: ^tape.Document, target: ^tape.Format, cells: Cells, d: tape.Dsv_Options, verbatim: bool, opts: write.Options, allocator: runtime.Allocator) -> (dropped: tape.Facts, err: write.Error) {
	holds := target.facts if d.comment != 0 else {}
	t := Table_Write{out = out, cells = cells, d = d, native = doc.format.options == .Dsv, whole = .Held not_in doc.flags}
	t.verbatim = verbatim && t.native && t.whole && .Tolerated not_in doc.flags
	t.translate = !t.verbatim && t.native && t.whole && !d.infer
	init_cell_tables(&t.tables, cells, d)
	return table_run(&t, doc, holds, opts, opts.sort_keys, allocator)
}

// Runs `table_rows` on `t` with a freshly started `write.Tree`, freeing it and `t`'s header/row scratch slices.
@(private, require_results)
table_run :: proc(t: ^Table_Write, doc: ^tape.Document, holds: tape.Facts, opts: write.Options, sort_keys: bool, allocator: runtime.Allocator) -> (dropped: tape.Facts, err: write.Error) {
	w: write.Tree
	tree_opts := opts
	tree_opts.sort_keys = false
	write.tree_start(&w, doc, tree_opts, holds, allocator) or_return
	t.w = &w
	defer t.w = nil
	table_rows(t, sort_keys)
	delete(t.keys_at)
	delete(t.order, allocator)
	for s in t.owned_names {
		delete(s, allocator)
	}
	delete(t.owned_names)
	delete(t.col_names)
	delete(t.col_slots, allocator)
	delete(t.row_vals, allocator)
	dropped = write.tree_end(&w)
	if w.err == nil {
		w.err = t.out.err
	}
	return dropped, w.err
}

// Minimum object header width that builds an open-addressing hash table for column lookup.
@(private = "file")
HEADER_HASH_MIN :: 8

@(private)
Table_Write :: struct {
	w:           ^write.Tree,
	out:         ^write.Out,
	stream:      ^Table_Stream, // the table is written in batches
	// While the header is written, its width. Its keys read as keys, never null and never typed.
	keys:        int,
	d:           tape.Dsv_Options,
	cells:       Cells,
	native:      bool, // the document is delimited, so a number's bytes are its text
	whole:       bool, // the document holds its text whole, so an unescaped cell's text is its span
	started:     bool, // a line is written, so no cell starts the text
	// The document is a clean text of the target spec read under the target's options, so a cell it read unquoted and
	// unescaped reads back as itself, and only a string that may read as another value needs a look.
	verbatim:    bool,
	// The document is a delimited text read whole under other options, with no `infer`, so a run of its plain cells
	// is its source bytes with the delimiters replaced where they hold no byte the target must quote or escape.
	translate:   bool,
	tables:      Cell_Tables,
	keys_at:     [dynamic]tape.Node_Index, // the key of each column of the header
	// Kept column indices in output order under `sort_keys` or duplicate-header drops, else nil for `0 ..< width`.
	order:       []int,
	col_names:   [dynamic]string, // object header names in output order (non-delimited, non-stream tables)
	owned_names: [dynamic]string, // cloned header names backed by `w.scratch` to free in `table_run`
	col_slots:   []u32, // open-addressing hash map `name -> col + 1` when `width > HEADER_HASH_MIN`
	row_vals:    []tape.Node_Index, // reusable per-row value slots for slow-path object rows
}

// The keys a table's records are written under.
@(private)
Header :: struct {
	keys:      []tape.Node, // of a table with a header, which `tape.table_keys` gives, no nodes of the document
	width:     int, // its keys, or the first array's cells
	node:      tape.Node_Index, // a table with a header, the first object of an array of objects, `NO_NODE` for none
	delimited: bool, // a delimited table's header, whose keys are `keys` and whose rows name cells by place
	scalars:   bool, // the records are scalars, a cell each
}

when size_of(int) == 8 {
	#assert(size_of(Header) == 32)
}

// Advances `w.fact` forward through `w.facts` past node `at`, dropping skipped facts of kinds in `w.holds`, and
// returns the slice of facts belonging to `at`. Invariant: `0 <= w.fact <= len(w.facts)`.
@(private = "file")
row_facts :: #force_inline proc "contextless" (w: ^write.Tree, at: tape.Node_Index) -> []tape.Fact #no_bounds_check {
	lo := write.node_facts(w, at)
	return w.facts[lo:w.fact]
}

// Ends a line, with CR LF under `crlf`. Invariant: `write.room(t.out, 2)` guarantees 2 writable bytes at `p[0..1]`.
@(private = "file")
put_line_end :: #force_inline proc(t: ^Table_Write) #no_bounds_check {
	if t.d.crlf {
		p := write.room(t.out, 2)
		p[0], p[1] = '\r', '\n'
		t.out.cursor += 2
		return
	}
	write.put_byte(t.out, '\n')
}

// Writes the table at `w.i`: its comment lines, its header and its records, the columns by their names under
// `sort_keys`.
@(private = "file")
table_rows :: proc(t: ^Table_Write, sort_keys: bool) {
	w := t.w
	doc := w.doc
	root := w.i
	node := doc.nodes[root]
	if node.kind > .Plain && node.spelling & tape.CONTAINER_PARTIAL != 0 {
		w.err = write.Refused{root, .Partial}
		return
	}
	// An object or a scalar is the one record of its table.
	single := node.kind != .Array
	header, objects := table_header(t, root, single)
	if t.stream != nil && t.stream.shape != .Unset && !stream_shape(t, root, header, objects) {
		return
	}
	// Arrays of cells have no keys to name a header by. Records under keys write with no header line under
	// `no_header`, which reads them back as arrays of cells.
	if !objects && !header.scalars && !t.d.no_header && node.n > 1 {
		w.err = tape.Bad_Option{"no_header"}
		return
	}
	if t.stream != nil && t.stream.shape == .Unset && !stream_shape(t, root, header, objects) {
		return
	}
	if header.node != tape.NO_NODE && !(t.stream != nil && t.stream.known) && !header_columns(t, &header, root, single, sort_keys) {
		return
	}
	if t.stream != nil && !stream_names(t, header) {
		return
	}
	has_facts := write.tree_facts(w)
	root_facts: []tape.Fact
	if has_facts {
		root_facts = row_facts(w, root)
		put_comments(t, root_facts, .Comment, ~tape.Facts{.Comment, .Comment_Foot})
	}
	headed := t.stream != nil && t.stream.headed
	if header.node != tape.NO_NODE && !t.d.no_header && !headed && !table_header_line(t, header) {
		return
	}
	if t.stream != nil {
		t.stream.headed = true
	}
	first := root if single else root + 1
	end := tape.node_after(doc, root)
	if header.scalars {
		for at := first; at < end && t.out.err == nil; at = tape.node_after(doc, at) {
			n := doc.nodes[at]
			if n.kind > .Plain {
				w.err = write.Refused{at, .Partial if n.spelling & tape.CONTAINER_PARTIAL != 0 else .Not_A_Table}
				return
			}
			if has_facts {
				put_comments(t, row_facts(w, at), .Comment, ~tape.Facts{.Comment})
			}
			// A null cell alone on its line would read back as no record.
			if n.kind == .Null {
				w.err = write.Refused{at, .No_Spelling}
				return
			}
			if !put_record_cell(t, at, 0) {
				return
			}
			put_line_end(t)
			t.started = true
		}
	} else if header.delimited || header.node == tape.NO_NODE {
		for at := first; at < end && t.out.err == nil; at = tape.node_after(doc, at) {
			if doc.nodes[at].kind > .Plain && doc.nodes[at].spelling & tape.CONTAINER_PARTIAL != 0 {
				w.err = write.Refused{at, .Partial}
				return
			}
			if has_facts {
				put_comments(t, row_facts(w, at), .Comment, ~tape.Facts{.Comment})
			}
			if !write_delimited_row(t, at, header) {
				return
			}
		}
	} else {
		for at := first; at < end && t.out.err == nil; at = tape.node_after(doc, at) {
			if doc.nodes[at].kind > .Plain && doc.nodes[at].spelling & tape.CONTAINER_PARTIAL != 0 {
				w.err = write.Refused{at, .Partial}
				return
			}
			if has_facts {
				put_comments(t, row_facts(w, at), .Comment, ~tape.Facts{.Comment})
			}
			if !write_object_row(t, at, header) {
				return
			}
		}
	}
	if has_facts {
		put_comments(t, root_facts, .Comment_Foot, {})
	}
}

// The header of the table at `root` and whether its records are objects.
@(private = "file", require_results)
table_header :: proc "contextless" (t: ^Table_Write, root: tape.Node_Index, single: bool) -> (h: Header, objects: bool) {
	w := t.w
	doc := w.doc
	h.node = tape.NO_NODE
	delimited_header :: proc "contextless" (root: tape.Node_Index, keys: []tape.Node) -> (Header, bool) {
		if len(keys) == 0 {
			return {node = tape.NO_NODE, delimited = true}, false
		}
		return {keys = keys, width = len(keys), node = root, delimited = true}, true
	}
	if single {
		if doc.nodes[root].kind == .Object {
			if keys, is_row := tape.row_table_keys(doc, root); is_row {
				return delimited_header(root, keys)
			}
			return {node = root}, true
		}
		return {node = tape.NO_NODE, width = 1, scalars = true}, false
	}
	if keys, is_table := tape.table_keys(doc, root); is_table {
		return delimited_header(root, keys)
	}
	if t.stream != nil && t.stream.known {
		return {node = root, width = len(t.stream.names)}, true
	}
	if doc.nodes[root].n == 1 {
		return h, !t.d.no_header
	}
	#partial switch doc.nodes[root + 1].kind {
	case .Object:
		return {node = root + 1}, true
	case .Array:
		return {node = tape.NO_NODE, width = tape.child_count(doc, root + 1, doc.nodes[root + 1])}, false
	}
	return {node = tape.NO_NODE, width = 1, scalars = true}, false
}

// Whether a headed delimited table may drop duplicate header columns under `.First` or `.Last`.
@(private = "file", require_results)
delimited_may_drop :: proc "contextless" (doc: ^tape.Document, h: Header) -> bool {
	if !h.delimited || h.node == tape.NO_NODE || doc.ext == nil {
		return false
	}
	ext, ok := &doc.ext.format.(tape.Tabular_Ext)
	if !ok || (ext.dups != .First && ext.dups != .Last) {
		return false
	}
	for tbl in ext.tables {
		if tbl.node <= h.node && h.node < tbl.node + tape.Node_Index(doc.nodes[tbl.node].n) {
			return !bool(tbl.unique_keys)
		}
	}
	return true
}

// FNV-1a 32-bit hash of `s`. Invariant: range loop over `b` stays within `0 ..< len(s)`.
@(private = "file", require_results)
name_hash :: #force_inline proc "contextless" (s: string) -> u32 #no_bounds_check {
	h := u32(2166136261)
	b := transmute([]u8)s
	for c in b {
		h = (h ~ u32(c)) * 16777619
	}
	return h
}

// Inserts `names` into open-addressing `slots` (power-of-two length > len(names), zero-initialized).
// Invariant: `len(slots)` is a power of two strictly greater than `len(names)`.
@(private = "file")
slots_insert_strings :: proc "contextless" (slots: []u32, names: []string) #no_bounds_check {
	mask := u32(len(slots) - 1)
	for n, idx in names {
		i := name_hash(n) & mask
		for slots[i] != 0 {
			i = (i + 1) & mask
		}
		slots[i] = u32(idx + 1)
	}
}

@(private = "file", require_results)
slots_grow :: proc(slots: ^[]u32, names: []string, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	n := max(len(slots^) * 2, 32)
	for n < 2 * (len(names) + 1) {
		n *= 2
	}
	grown, err := make([]u32, n, allocator)
	if err != nil {
		return err
	}
	delete(slots^, allocator)
	slots^ = grown
	slots_insert_strings(grown, names)
	return nil
}

// Finds `s` in `names`, probing `slots` when non-empty.
// Invariant: every non-zero `slots[i]` satisfies `1 <= slots[i] <= len(names)` and `len(slots)` is a power of two.
@(private = "file", require_results)
find_in_strings :: #force_inline proc "contextless" (names: []string, slots: []u32, s: string) -> int #no_bounds_check {
	if len(slots) != 0 {
		mask := u32(len(slots) - 1)
		for i := name_hash(s) & mask; slots[i] != 0; i = (i + 1) & mask {
			idx := int(slots[i]) - 1
			if names[idx] == s {
				return idx
			}
		}
		return -1
	}
	for n, idx in names {
		if n == s {
			return idx
		}
	}
	return -1
}

// Lists the key of each column of header `h`, for records that are objects the union of their keys in the order they
// come, and under `sort_keys` or duplicate-header drops, the kept columns in output order in `t.order`. False with
// `w.err` set when memory is refused.
@(private = "file")
header_columns :: #force_no_inline proc(t: ^Table_Write, h: ^Header, root: tape.Node_Index, single, sort_keys: bool) -> bool {
	w := t.w
	err: runtime.Allocator_Error
	if !h.delimited && !key_union(t, h, root, single) {
		return false
	}
	may_drop := delimited_may_drop(w.doc, h^)
	kept := h.width
	if may_drop {
		kept = 0
		for j in 0 ..< h.width {
			kept += int(!tape.column_dropped(w.doc, h.keys, j, h.width))
		}
	}
	if !sort_keys {
		if kept == h.width {
			return true
		}
		if t.order, err = make([]int, kept, w.allocator); err != nil {
			w.err = err
			return false
		}
		k := 0
		for j in 0 ..< h.width {
			if !tape.column_dropped(w.doc, h.keys, j, h.width) {
				t.order[k] = j
				k += 1
			}
		}
		return true
	}
	Named :: struct {
		name:   string,
		column: int,
		owned:  bool,
	}
	named: []Named
	if named, err = make([]Named, kept, w.allocator); err != nil {
		w.err = err
		return false
	}
	defer {
		for n in named {
			if n.owned {
				delete(n.name, w.allocator)
			}
		}
		delete(named, w.allocator)
	}
	if !h.delimited {
		for &n, j in named {
			n = {name = t.col_names[j], column = j}
		}
	} else {
		k := 0
		for j in 0 ..< h.width {
			if may_drop && tape.column_dropped(w.doc, h.keys, j, h.width) {
				continue
			}
			s := key_text(t, h^, j, h.node) or_return
			if write.in_scratch(w, s) {
				if named[k].name, err = strings.clone(s, w.allocator); err != nil {
					w.err = err
					return false
				}
				named[k].owned = true
			} else {
				named[k].name = s
			}
			named[k].column = j
			k += 1
		}
	}
	slice.stable_sort_by(named, proc(a, b: Named) -> bool { return a.name < b.name })
	if t.order, err = make([]int, kept, w.allocator); err != nil {
		w.err = err
		return false
	}
	for n, k in named {
		t.order[k] = n.column
	}
	if !h.delimited && h.width > 0 {
		reordered: []string
		if reordered, err = make([]string, h.width, w.allocator); err != nil {
			w.err = err
			return false
		}
		for n, k in named {
			reordered[k] = t.col_names[n.column]
		}
		copy(t.col_names[:], reordered)
		delete(reordered, w.allocator)
		if len(t.col_slots) != 0 {
			slice.zero(t.col_slots)
			slots_insert_strings(t.col_slots, t.col_names[:])
		}
	}
	return true
}

// Cold path of `key_union`: decodes key `k` and appends it to `keys`/`names`/`slots` when not already present.
@(private = "file")
key_union_add :: #force_no_inline proc(w: ^write.Tree, keys: ^[dynamic]tape.Node_Index, names, owned: ^[dynamic]string, slots: ^[]u32, k: tape.Node_Index, j: int) -> bool {
	s, tok_ok := write.text_of(w, k)
	if !tok_ok {
		if w.err == nil {
			w.err = write.Refused{k, .No_Spelling}
		}
		return false
	}
	if j < len(names^) && names^[j] == s || find_in_strings(names^[:], slots^, s) >= 0 {
		return true
	}
	err: runtime.Allocator_Error
	name := s
	if write.in_scratch(w, s) {
		if name, err = strings.clone(s, w.allocator); err != nil {
			w.err = err
			return false
		}
		if _, err = append(owned, name); err != nil {
			delete(name, w.allocator)
			w.err = err
			return false
		}
	}
	if _, err = append(names, name); err != nil {
		w.err = err
		return false
	}
	if _, err = append(keys, k); err != nil {
		w.err = err
		return false
	}
	if len(slots^) != 0 {
		if 2 * len(names^) > len(slots^) {
			err = slots_grow(slots, names^[:], w.allocator)
		} else {
			mask := u32(len(slots^) - 1)
			idx := name_hash(name) & mask
			for slots^[idx] != 0 {
				idx = (idx + 1) & mask
			}
			slots^[idx] = u32(len(names^))
		}
	} else if len(names^) > HEADER_HASH_MIN {
		err = slots_grow(slots, names^[:], w.allocator)
	}
	if err != nil {
		w.err = err
		return false
	}
	return true
}

// Lists in `keys_at` the first key of each text of the keys of the records of the table at `root`, `root` itself when
// `single`, in the order they come, and sets the width of `h` to their count.
@(private = "file")
key_union :: #force_no_inline proc(t: ^Table_Write, h: ^Header, root: tape.Node_Index, single: bool) -> (ok: bool) {
	w := t.w
	doc := w.doc
	keys := make([dynamic]tape.Node_Index, w.allocator)
	names := make([dynamic]string, w.allocator)
	owned := make([dynamic]string, w.allocator)
	slots: []u32
	defer if !ok {
		for s in owned {
			delete(s, w.allocator)
		}
		delete(owned)
		delete(names)
		delete(slots, w.allocator)
		delete(keys)
	}
	first := root if single else root + 1
	end := tape.node_after(doc, root)
	if t.stream != nil {
		// A stream's header is its first row's keys.
		end = tape.node_after(doc, first)
	}
	for at := first; at < end; at = tape.node_after(doc, at) {
		record := doc.nodes[at]
		if record.kind != .Object {
			continue
		}
		record_end := at + tape.Node_Index(record.n)
		j := 0
		for k := at + 1; k < record_end; k, j = tape.node_after(doc, k + 1), j + 1 {
			if doc.nodes[k].kind > .Plain {
				return table_refuse(w, k, .No_Spelling)
			}
			if j < len(keys) && same_key(doc, k, keys[j]) {
				continue
			}
			if !key_union_add(w, &keys, &names, &owned, &slots, k, j) {
				return false
			}
		}
	}
	t.keys_at, t.col_names, t.owned_names, t.col_slots, h.width = keys, names, owned, slots, len(keys)
	return true
}

// Whether string/plain keys `a` and `b` of `doc` are spelled with the same bytes and no escape, so they have one text.
// Invariant: `a` and `b` are valid indices in `doc.nodes`, and when `.Held not_in doc.flags` their spans lie in `doc.src`.
@(private = "file")
same_key :: #force_inline proc "contextless" (doc: ^tape.Document, a, b: tape.Node_Index) -> bool #no_bounds_check {
	#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)
	x, y := doc.nodes[a], doc.nodes[b]
	return x.n == y.n && (x.spelling | y.spelling) & tape.SPELLING_DECODE == 0 && u8(x.kind) - u8(tape.Kind.String) <= 1 && u8(y.kind) - u8(tape.Kind.String) <= 1 && .Held not_in doc.flags && string(doc.src[x.lo:][:x.n]) == string(doc.src[y.lo:][:y.n])
}

// Whether string/plain key `k` of `doc` matches column `j` of the header with no escape.
// Invariant: `k` is a valid index in `doc.nodes`, `0 <= j < len(header)`, and when `t.whole` `k`'s span lies in `doc.src`.
@(private = "file")
same_header_key :: #force_inline proc "contextless" (t: ^Table_Write, doc: ^tape.Document, k: tape.Node_Index, j: int) -> bool #no_bounds_check {
	#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)
	if t.stream != nil && t.stream.known {
		x := doc.nodes[k]
		return x.spelling & tape.SPELLING_DECODE == 0 && u8(x.kind) - u8(tape.Kind.String) <= 1 && t.whole && string(doc.src[x.lo:][:x.n]) == t.stream.names[j]
	}
	return same_key(doc, k, t.keys_at[j])
}

// The text of the key of column `j` of header `h`.
@(private = "file", require_results)
column_text :: proc(t: ^Table_Write, h: Header, j: int) -> (string, bool) {
	if t.stream != nil && t.stream.known {
		return t.stream.names[j], true
	}
	if h.delimited {
		return write.text_of_token(t.w, h.keys[j])
	}
	return write.text_of(t.w, t.keys_at[j])
}

// The text of column `j` of header `h`, setting `Refused{at, .No_Spelling}` when the key has no text.
@(private = "file", require_results)
key_text :: proc(t: ^Table_Write, h: Header, j: int, at: tape.Node_Index) -> (string, bool) {
	s, ok := column_text(t, h, j)
	if !ok && t.w.err == nil {
		t.w.err = write.Refused{at, .No_Spelling}
	}
	return s, ok
}

// The column written `k`th.
@(private, require_results)
column :: #force_inline proc "contextless" (t: ^Table_Write, k: int) -> int {
	return t.order[k] if t.order != nil else k
}

@(private, require_results)
table_refuse :: #force_inline proc "contextless" (w: ^write.Tree, at: tape.Node_Index, why: write.Refusal) -> bool {
	w.err = write.Refused{at, why}
	return false
}

// The header's keys as a record, false with `w.err` set for one the spec cannot hold.
@(private = "file")
table_header_line :: #force_no_inline proc(t: ^Table_Write, h: Header) -> bool {
	w := t.w
	if h.width == 0 {
		return table_refuse(w, h.node, .No_Spelling)
	}
	kept := len(t.order) if t.order != nil else h.width
	t.keys = kept
	defer t.keys = 0
	for c in 0 ..< kept {
		j := column(t, c)
		if c > 0 {
			write.put_byte(t.out, t.d.delimiter)
		}
		at := h.node if h.delimited || t.stream != nil && t.stream.known else t.keys_at[j]
		s, ok := key_text(t, h, j, at)
		if !ok || !write_cell(t, at, s, c, false) {
			return false
		}
	}
	put_line_end(t)
	t.started = true
	return true
}

// Writes a short ragged delimited row (`count < h.width`) aligned to the header's columns under `sort_keys` and `dups`.
@(private = "file")
table_record_short_row :: #force_no_inline proc(t: ^Table_Write, at: tape.Node_Index, h: Header, count: int) -> bool {
	w := t.w
	doc := w.doc
	kept := len(t.order) if t.order != nil else h.width
	if kept == 0 {
		return table_refuse(w, at, .No_Spelling)
	}
	dups_last := tape.tabular_dups_last(doc, kept, h.width)
	for c in 0 ..< kept {
		j := column(t, c)
		cell := tape.NO_NODE
		if j < count {
			cell = at + 1 + tape.Node_Index(j)
		} else if dups_last {
			name := key_text(t, h, j, h.node) or_return
			if val, p := tape.member(w.reader, at, name); p == .Found {
				cell = val
			}
		}
		if kept == 1 && (cell == tape.NO_NODE || doc.nodes[cell].kind == .Null) {
			return table_refuse(w, at, .No_Spelling)
		}
		if c > 0 {
			write.put_byte(t.out, t.d.delimiter)
		}
		if cell == tape.NO_NODE {
			w.dropped += {.Absent}
		} else if !put_record_cell(t, cell, c) {
			return false
		}
	}
	return true
}

// Writes an object row that missed the fast in-order path by scanning its members once into `t.row_vals`.
@(private = "file")
table_record_object_slow :: #force_no_inline proc(t: ^Table_Write, at: tape.Node_Index, h: Header) -> bool {
	#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)
	w := t.w
	doc := w.doc
	node := doc.nodes[at]
	if len(t.row_vals) < h.width {
		rv, rerr := make([]tape.Node_Index, h.width, w.allocator)
		if rerr != nil {
			w.err = rerr
			return false
		}
		delete(t.row_vals, w.allocator)
		t.row_vals = rv
	}
	use_stream := t.stream != nil && t.stream.known
	if use_stream && h.width > HEADER_HASH_MIN && len(t.col_slots) == 0 {
		n := 32
		for n < 2 * h.width {
			n *= 2
		}
		sl, serr := make([]u32, n, w.allocator)
		if serr != nil {
			w.err = serr
			return false
		}
		slots_insert_strings(sl, t.stream.names[:])
		t.col_slots = sl
	}
	vals := t.row_vals[:h.width]
	slice.fill(vals, tape.NO_NODE)
	names := t.stream.names[:] if use_stream else t.col_names[:]
	record_end := at + tape.Node_Index(node.n)
	keep_first := doc.format.dups == .First
	extra := false
	for k := at + 1; k < record_end; {
		kn := doc.nodes[k]
		val := tape.node_after(doc, k)
		next_k := tape.node_after(doc, val)
		if kn.kind > .Plain {
			extra = true
			k = next_k
			continue
		}
		s: string
		if t.whole && kn.spelling & tape.SPELLING_DECODE == 0 && u8(kn.kind) - u8(tape.Kind.String) <= 1 {
			s = string(doc.src[kn.lo:][:kn.n])
		} else {
			ok: bool
			s, ok = write.text_of(w, k)
			if !ok {
				if w.err == nil {
					return table_refuse(w, k, .No_Spelling)
				}
				return false
			}
		}
		col := find_in_strings(names, t.col_slots, s)
		if col < 0 {
			extra = true
		} else if vals[col] == tape.NO_NODE {
			vals[col] = val
		} else {
			extra = true
			if !keep_first {
				vals[col] = val
			}
		}
		k = next_k
	}
	if h.width == 1 && (vals[0] == tape.NO_NODE || doc.nodes[vals[0]].kind == .Null) {
		return table_refuse(w, at, .No_Spelling)
	}
	for j in 0 ..< h.width {
		if j > 0 {
			write.put_byte(t.out, t.d.delimiter)
		}
		value := vals[j]
		if value == tape.NO_NODE {
			w.dropped += {.Absent}
			continue
		}
		if !put_cell_of(t, value, j) {
			return false
		}
	}
	// A stream's header is its first row's, so a key it lacks has no column, and a key repeated has none for its second.
	if t.stream != nil && extra {
		return table_refuse(w, at, .Row_Keys)
	}
	return true
}

// Writes a delimited table row or headerless array-of-cells row at `at` under header `h`.
@(private = "file")
write_delimited_row :: proc(t: ^Table_Write, at: tape.Node_Index, h: Header) -> bool {
	w := t.w
	doc := w.doc
	node := doc.nodes[at]
	if !h.delimited && node.kind != .Array {
		return table_refuse(w, at, .Not_A_Table)
	}
	count := int(node.n) - 1
	if !h.delimited && tape.child_count(doc, at, node) != h.width {
		return table_refuse(w, at, .Row_Keys)
	}
	if h.delimited && h.node != tape.NO_NODE && count < h.width {
		if !table_record_short_row(t, at, h, count) {
			return false
		}
		put_line_end(t)
		t.started = true
		return true
	}
	if t.order == nil {
		if count == 0 || count == 1 && doc.nodes[at + 1].kind == .Null {
			return table_refuse(w, at, .No_Spelling)
		}
		if t.verbatim || t.translate {
			if !put_verbatim_cells(t, at + 1, count) {
				return false
			}
			put_line_end(t)
			t.started = true
			return true
		}
		for j in 0 ..< count {
			if j > 0 {
				write.put_byte(t.out, t.d.delimiter)
			}
			if !put_record_cell(t, at + 1 + tape.Node_Index(j), j) {
				return false
			}
		}
	} else {
		if len(t.order) == 0 || len(t.order) == 1 && doc.nodes[at + 1 + tape.Node_Index(t.order[0])].kind == .Null {
			return table_refuse(w, at, .No_Spelling)
		}
		for j, c in t.order {
			if c > 0 {
				write.put_byte(t.out, t.d.delimiter)
			}
			if !put_record_cell(t, at + 1 + tape.Node_Index(j), c) {
				return false
			}
		}
	}
	put_line_end(t)
	t.started = true
	return true
}

// Writes an object record at `at` under header `h`, taking values by place when its keys match the header in order.
@(private = "file")
write_object_row :: proc(t: ^Table_Write, at: tape.Node_Index, h: Header) -> bool {
	w := t.w
	doc := w.doc
	node := doc.nodes[at]
	if node.kind != .Object {
		return table_refuse(w, at, .Not_A_Table)
	}
	if h.width == 0 {
		return table_refuse(w, at, .No_Spelling)
	}
	if t.order == nil && int(node.n) == 2 * h.width + 1 {
		k := at + 1
		for j in 0 ..< h.width {
			if doc.nodes[k + 1].kind > .Plain || !same_header_key(t, doc, k, j) {
				break
			}
			k += 2
		}
		if k == at + tape.Node_Index(node.n) {
			for j in 0 ..< h.width {
				if j > 0 {
					write.put_byte(t.out, t.d.delimiter)
				}
				value := at + 2 + 2 * tape.Node_Index(j)
				if h.width == 1 && doc.nodes[value].kind == .Null {
					return table_refuse(w, at, .No_Spelling)
				}
				if !put_cell_of(t, value, j) {
					return false
				}
			}
			put_line_end(t)
			t.started = true
			return true
		}
	}
	if !table_record_object_slow(t, at, h) {
		return false
	}
	put_line_end(t)
	t.started = true
	return true
}

// Writes the comments of kind `kind` among `facts` as comment lines, each line of a body under the comment byte, and
// drops the others of kinds in `drop`. With no comment byte the target holds no comment, which `tree_start` counts as
// dropped.
@(private = "file")
put_comments :: proc(t: ^Table_Write, facts: []tape.Fact, kind: tape.Fact_Kind, drop: tape.Facts) {
	LINE_ENDS :: []u8{'\r', '\n'}
	w := t.w
	if t.d.comment == 0 {
		return
	}
	for f in facts {
		if f.kind != kind {
			w.dropped += {f.kind} & drop & w.holds
			continue
		}
		body, _ := write.comment_body(w.doc, f)
		for {
			line := bytes.index_any(body, LINE_ENDS)
			write.put_byte(t.out, t.d.comment)
			write.put(t.out, body[:line] if line >= 0 else body)
			put_line_end(t)
			if line < 0 {
				break
			}
			skip := 2 if body[line] == '\r' && line + 1 < len(body) && body[line + 1] == '\n' else 1
			body = body[line + skip:]
		}
		t.started = true
	}
}
