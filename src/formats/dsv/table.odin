package dsv

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Table build of a delimited text. The walk gives each cell its column's key, which the builder's table hook drops.
// The header is stored once in the document's `Tabular_Ext`, widened by a key for each column a ragged record names by
// its position, with the table, its key slots and the build's policy for repeated keys.

// The node capacity a build starts with, in bytes of text per node. A cell of one byte and its delimiter take a node per
// two bytes, so a table of short cells seldom grows the room it starts with, and `builder_end` gives back the room a
// table of longer cells leaves unused.
@(private)
BUILD_BYTES_PER_NODE :: 2

// The `Doc_Ext` of a table in one block: its table, the `wide` keys of its header, which are `keys` widened by a key
// named by its place for each column past them, and room for the key slots, which `finish_table` fills. A refused
// allocation is the error.
@(private = "file", cold)
table_ext :: proc(allocator: runtime.Allocator, head_src: []u8, keys: []tape.Token, wide: int, spec: Spec) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	ext = tape.alloc_tabular_ext(wide, allocator) or_return
	list := ext.format.(tape.Tabular_Ext).keys
	n_keys := min(len(keys), wide)
	for c in 0 ..< n_keys {
		list[c] = key_at(keys, c)
	}
	if wide > n_keys {
		cand := u64(n_keys + 1)
		placed_keys_advance(head_src, keys, &cand, spec, list[n_keys:wide])
	}
	return ext, nil
}

// Gives the build `h` the table of the header of `head`, which `finish_built` completes.
@(private, cold)
store_header :: proc(h: ^build.Builder, allocator: runtime.Allocator, head: Head, head_src: []u8, spec: Spec) -> tape.Error {
	ext := table_ext(allocator, head_src, head.keys, max(head.widest, len(head.keys)), spec) or_return
	h.doc.ext = ext
	return nil
}

// Attaches header `keys` (widened to `wide`) when non-empty, then finishes `doc`'s table.
@(private, cold)
attach_and_finish_table :: proc(doc: ^tape.Document, keys: []tape.Token, wide: int, head_src: []u8, opts: Options, cut := false) -> tape.Error {
	if len(keys) > 0 {
		ext, err := table_ext(doc.allocator, head_src, keys, max(wide, len(keys)), spec_of(doc.format))
		if err != nil {
			tape.destroy(doc)
			return err
		}
		doc.ext = ext
	}
	return finish_table(doc, head_src, opts, cut)
}

// Completes the document's table, which a build gave its header with `store_header`: its first row, width and key
// slots, the options it was read with, and the policy `opts.dups` by which its rows read repeated keys. `.Refuse` refuses
// at the first key the header repeats, and a key named by its place repeats none. A text read with `.Ragged` has no
// common width, and a text with no record has no row. With `cut` the last row may be one read only in part, and a
// last row of another width than the header's, or the first row's with no header, leaves the table no common width.
@(private = "file")
finish_table :: proc(doc: ^tape.Document, head_src: []u8, opts: Options, cut := false) -> tape.Error {
	dups := opts.dups
	if doc.ext == nil {
		ext, err := table_ext(doc.allocator, head_src, nil, 0, spec_of(doc.format))
		if err != nil {
			tape.destroy(doc)
			return err
		}
		doc.ext = ext
	}
	ext := &doc.ext.format.(tape.Tabular_Ext)
	table := &ext.tables[0]
	keys := ext.keys
	rows := int(doc.nodes[0].n) - 1
	table.first_row = 1
	if .Ragged not_in opts.tolerate && rows > 0 {
		table.width = u32(len(keys)) if len(keys) > 0 else doc.nodes[1].n - 1
		if cut && doc.nodes[last_row(doc)].n - 1 != table.width {
			table.width = 0
		}
	}
	repeat := tape.fill_tabular_slots(head_src, doc.format, keys, ext.slots, opts.seed)
	table.unique_keys = b32(len(keys) > 0 && repeat < 0)
	d, _ := opts.format.(tape.Dsv_Options)
	d.delimiter = spec_delimiter(spec_of(doc.format), d.delimiter)
	ext.dups, ext.options, ext.seed = dups, d, opts.seed
	if (doc.format.dups if dups == .Default else dups) == .Refuse && repeat >= 0 {
		at := key_start(head_src, keys[repeat])
		tape.destroy(doc)
		return tape.Fault{at = at, rules = &RULES, kind = .Duplicate_Key}
	}
	return nil
}

// Returns `err` of a build of `src` under `p`. Under `.Refuse` it returns instead the fault of a repeated header key
// of `keys` when that comes before the fault `err`. A fault past the header's line means the walk filled every key.
// The header's line ends at `head_end` when it is given, as in a text in pieces, whose `src` is the header alone.
@(private, cold)
repeat_first :: proc(err: tape.Error, src: []u8, $S: Spec, p: Pass_Options, keys: []tape.Token, opts: Options, allocator: runtime.Allocator, head_end := -1) -> tape.Error {
	err_at: u64
	has_at := false
	#partial switch e in err {
	case tape.Fault:    err_at, has_at = e.at, true
	case tape.Exceeded: err_at, has_at = e.at, e.kind == .Steps
	}
	if !has_at || !refuses_dups(S, opts.dups) || len(keys) < 2 {
		return err
	}
	end := head_end
	if end < 0 {
		end = scan_record(src, record_start(src, int(spell.text_start(src, 0)), p.comment), 0, S, p.delim).line_end
	}
	if err_at <= u64(end) {
		return err
	}
	at, found, oom := header_repeat(src, S, keys, allocator, opts.seed)
	if oom != nil {
		return oom
	}
	return tape.Fault{at = at, rules = &RULES, kind = .Duplicate_Key} if found && at < err_at else err
}

// The duplicate-key fault (or OOM) among header `keys` of `src`, or nil.
@(private, cold)
repeat_fault :: proc(src: []u8, $S: Spec, keys: []tape.Token, allocator: runtime.Allocator, seed: u64 = 0) -> tape.Error {
	at, found, oom := header_repeat(src, S, keys, allocator, seed)
	if oom != nil {
		return oom
	}
	return tape.Fault{at = at, rules = &RULES, kind = .Duplicate_Key} if found else nil
}

// Returns the offset of the first header key of `keys`, cells of `src`, that repeats an earlier one, and whether there
// is one. A key named by its place repeats none.
@(private = "file", cold)
header_repeat :: proc(src: []u8, $S: Spec, keys: []tape.Token, allocator: runtime.Allocator, seed: u64 = 0) -> (at: u64, found: bool, err: runtime.Allocator_Error) {
	doc_fmt := &FORMATS[S]
	n, ok := tape.tabular_slots_len(len(keys))
	if !ok {
		return 0, false, .Out_Of_Memory
	}
	buf: [256]u32
	slots := buf[:n] if n <= len(buf) else nil
	if n > len(buf) {
		e: runtime.Allocator_Error
		slots, e = make([]u32, n, allocator)
		if err = hook.took(e, raw_data(slots), n * size_of(u32)); err != nil {
			return
		}
	}
	defer if n > len(buf) {
		delete(slots, allocator)
	}
	if r := tape.fill_tabular_slots(src, doc_fmt, keys, slots, seed); r >= 0 {
		return key_start(src, keys[r]), true, nil
	}
	return
}

// Under `.Refuse`, the fault of a header that repeats a name, which a read of a whole text that builds no table judges
// before it walks, as a build does, or nil. A text in pieces judges its header when a window first holds it.
@(private, cold)
refuse_repeat :: proc(src: []u8, $S: Spec, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	p := options_resolved(S, opts)
	return nil if !refuses_dups(S, opts.dups) || opts.pieces != nil || p.no_header else header_fault(src, S, p, allocator, opts.seed)
}

// The fault of a repeated name among the header's keys of `src`, a text that holds the header's line, or nil. A header
// that itself faults gives none, the read reporting that fault.
@(private, cold)
header_fault :: proc(src: []u8, $S: Spec, p: Pass_Options, allocator: runtime.Allocator, seed: u64 = 0) -> tape.Error {
	room: [FRAME_KEYS]tape.Token
	ctx := context
	keys := header_keys(header_cells(src, S, p.delim, p.comment), room[:], allocator, &ctx) or_return
	defer if len(keys) > len(room) {
		delete(keys, allocator)
	}
	if len(keys) < 2 {
		return nil
	}
	_, width, err := read_header(src, S, p, keys, allocator)
	if err != nil || width < 2 {
		return nil
	}
	return repeat_fault(src, S, keys[:min(width, len(keys))], allocator, seed)
}

// The first byte of header key `k` of `src`, its opening quote when it has one.
@(private)
key_start :: proc "contextless" (src: []u8, k: tape.Token) -> u64 {
	head, _ := tape.bounds_quoted(src, k)
	return k.lo - u64(head)
}

// The `finish` of a build of a table: its first row, width and slots.
@(private)
finish_built :: proc(doc: ^tape.Document, opts: Options, rules: ^tape.Rules) -> tape.Error {
	return finish_table(doc, doc.src, opts)
}

// The node of the root's last row.
@(private = "file")
last_row :: proc(doc: ^tape.Document) -> tape.Node_Index {
	at, end := tape.Node_Index(1), tape.Node_Index(doc.nodes[0].n)
	for at + tape.Node_Index(doc.nodes[at].n) < end {
		at += tape.Node_Index(doc.nodes[at].n)
	}
	return at
}
