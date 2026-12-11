package tape

import "base:runtime"
import "stury:lib/base/spell"

// A `Document` is stury's parsed representation of an input text. Queries, writers, editors, and format
// converters all read from it; path scans produce a partial document holding only the nodes they reached.

// Flat preorder tape of nodes and metadata facts over source bytes. Immutable after build, so threads can share it lock-free.
Document :: struct {
	src:        []u8, // borrowed unless `.Owns_Src` is set
	// Preorder node tape for the root value (`nodes[0].n == len(nodes)`), so iterating `nodes` walks the whole root.
	// Side tables outside the value tree (e.g. tabular headers, XML DTDs) live in `ext`.
	nodes:      []Node,
	format:     ^Format,
	partial:    ^Partial, // path-scan metadata (answers, kept indices, missing names); nil for full builds
	ext:        ^Doc_Ext, // optional per-format side tables, held spans, and origin; nil when unused
	present:    Facts, // bitset of fact kinds present in `facts` (plus `.Namespace` when names are namespaced)
	flags:      Doc_Flags,
	facts:      []Fact, // sorted by node, then source order
	counts:     []Child_Count, // sorted by node; only for containers whose inline `spelling` count saturated
	root_close: u64, // byte offset past the root value's closing delimiter, avoiding a scan on write
	allocator:  runtime.Allocator,
}

// 120 B on 64-bit targets, with hot read fields in cache line 0 (0..63) and `facts` starting cache line 1.
#assert(size_of(rawptr) != 8 || size_of(Document) == 120)
#assert(size_of(rawptr) != 8 || offset_of(Document, facts) == 64)

destroy :: proc {
	destroy_document,
	destroy_demand,
	destroy_index,
	destroy_line_index,
	destroy_children,
	destroy_pieces,
	destroy_records,
	destroy_node_path,
}

// Frees all memory owned by `doc` and resets it to zero.
// Frees `src` only when `.Owns_Src` is set, and under `.Borrowed` frees only `partial`.
destroy_document :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	a := doc.allocator
	if .Borrowed in doc.flags {
		if doc.partial != nil {
			free(doc.partial, a)
		}
		doc^ = {}
		return
	}
	if p := raw_data(doc.nodes); p != nil {
		if .Mapped_Nodes in doc.flags {
			nodes_unmap(doc.nodes)
		} else {
			free(p, a)
		}
	}
	if p := raw_data(doc.facts); p != nil {
		free(p, a)
	}
	if p := raw_data(doc.counts); p != nil {
		free(p, a)
	}
	if doc.ext != nil {
		free(doc.ext, a)
	}
	if .Owns_Src in doc.flags && raw_data(doc.src) != nil {
		free(raw_data(doc.src), a)
	}
	if doc.partial != nil {
		free(doc.partial, a)
	}
	doc^ = {}
}

// Deep-copies `doc` into `allocator` (including `src` when `.Owns_Src` is set). A `.Borrowed` query document
// continues borrowing its backing nodes and clones only its `partial` answers. Leaves nothing allocated on error.
@(require_results)
clone_document :: proc(doc: ^Document, allocator := context.allocator) -> (c: Document, err: runtime.Allocator_Error) {
	if doc == nil {
		return {}, nil
	}
	out := doc^
	out.allocator, out.partial = allocator, nil
	if .Borrowed not_in doc.flags {
		out.flags -= {.Mapped_Nodes}
		out.nodes, out.facts, out.counts, out.ext = nil, nil, nil, nil
		if .Owns_Src in doc.flags {
			out.src = nil
		}
	}
	defer if err != nil {
		destroy_document(&out)
	}
	if .Borrowed not_in doc.flags {
		out.nodes = clone_list(doc.nodes, allocator) or_return
		out.facts = clone_list(doc.facts, allocator) or_return
		out.counts = clone_list(doc.counts, allocator) or_return
		if .Owns_Src in doc.flags {
			out.src = clone_list(doc.src, allocator) or_return
		}
		if doc.ext != nil {
			out.ext = ext_make(doc.ext^, allocator) or_return
		}
	}
	if x := doc.partial; x != nil {
		owned := .Borrowed not_in doc.flags
		y := partial_block(max(len(x.starts) - 1, 0), len(x.answers), len(x.kept) if owned else 0, len(x.missing) if owned else 0, len(x.names) if owned else 0, x.dups, allocator) or_return
		y.facts = x.facts
		copy(y.answers, x.answers)
		copy(y.starts, x.starts)
		if owned {
			copy(y.kept, x.kept)
			copy(y.missing, x.missing)
			copy(y.names, x.names)
		} else {
			y.kept, y.missing, y.names = x.kept, x.missing, x.names
		}
		out.partial = y
	}
	return out, nil
}

// Allocates a `Partial` and all of its backing slices in one contiguous block (freed whole by `destroy_document`).
// Zeroes `starts`; leaves the other slices uninitialized for the caller to fill.
@(require_results)
partial_block :: proc(paths, answers, kept, missing, names: int, dups: Duplicates, allocator: runtime.Allocator) -> (x: ^Partial, err: runtime.Allocator_Error) {
	#assert(align_of(Partial) >= 4 && size_of(Partial) % 4 == 0)
	#assert(align_of(Answer) == 4 && size_of(Answer) % 4 == 0)
	#assert(align_of(Kept_Child) == 4 && size_of(Kept_Child) % 4 == 0)
	#assert(align_of(Missing_Name) == 4 && size_of(Missing_Name) % 4 == 0)
	if paths < 0 || answers < 0 || kept < 0 || missing < 0 || names < 0 {
		return nil, .Invalid_Argument
	}
	if answers > max(int) / size_of(Answer) ||
	   paths >= max(int) / size_of(u32) ||
	   kept > max(int) / size_of(Kept_Child) ||
	   missing > max(int) / size_of(Missing_Name) {
		return nil, .Out_Of_Memory
	}
	starts_at := u64(size_of(Partial)) + u64(answers) * size_of(Answer)
	kept_at := starts_at + (u64(paths) + 1) * size_of(u32)
	missing_at := kept_at + u64(kept) * size_of(Kept_Child)
	names_at := missing_at + u64(missing) * size_of(Missing_Name)
	total := names_at + u64(names)
	if total > u64(max(int)) || total < names_at || names_at < missing_at || missing_at < kept_at || kept_at < starts_at {
		return nil, .Out_Of_Memory
	}
	block := alloc_exact(int(total), align_of(Partial), allocator) or_return
	x = (^Partial)(raw_data(block))
	x^ = {
		answers = ([^]Answer)(raw_data(block[size_of(Partial):]))[:answers],
		starts  = ([^]u32)(raw_data(block[starts_at:]))[:paths + 1],
		kept    = ([^]Kept_Child)(raw_data(block[kept_at:]))[:kept],
		missing = ([^]Missing_Name)(raw_data(block[missing_at:]))[:missing],
		names   = block[names_at:][:names],
		dups    = dups,
	}
	runtime.mem_zero(raw_data(x.starts), len(x.starts) * size_of(u32))
	return
}

@(private = "file")
clone_list :: proc(list: []$T, allocator: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if len(list) == 0 {
		return nil, nil
	}
	when size_of(T) > 1 {
		if len(list) > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	need := len(list) * size_of(T)
	data := alloc_exact(need, align_of(T), allocator) or_return
	out = ([^]T)(raw_data(data))[:len(list)]
	copy(out, list)
	return
}

// Allocates a copy of `from` and of all the lists it holds in one contiguous block (freed whole by `destroy_document`).
@(require_results)
ext_make :: proc(from: Doc_Ext, allocator: runtime.Allocator) -> (ext: ^Doc_Ext, err: runtime.Allocator_Error) {
	sized := from
	size := ext_lists(nil, &sized)
	if size < 0 {
		return nil, .Out_Of_Memory
	}
	raw := alloc_exact(size, align_of(Doc_Ext), allocator) or_return
	ext = (^Doc_Ext)(raw_data(raw))
	ext^ = from
	ext_lists(raw_data(raw), ext)
	return
}

// Places the lists of `ext` in `base` and points `ext` at them, or only sizes them when `base == nil` (negative on
// overflow).
@(private = "file")
ext_lists :: proc "contextless" (base: [^]u8, ext: ^Doc_Ext) -> int {
	size := size_of(Doc_Ext)
	ext.held = ext_list(&size, base, ext.held)
	ext.tag_numbers = ext_list(&size, base, ext.tag_numbers)
	switch &f in ext.format {
	case Tabular_Ext:
		f.tables, f.keys, f.slots = ext_list(&size, base, f.tables), ext_list(&size, base, f.keys), ext_list(&size, base, f.slots)
	case Markup_Ext:
		f.scopes, f.uris, f.uri_text = ext_list(&size, base, f.scopes), ext_list(&size, base, f.uris), ext_list(&size, base, f.uri_text)
		f.dtd.entities, f.dtd.attrs = ext_list(&size, base, f.dtd.entities), ext_list(&size, base, f.dtd.attrs)
		f.dtd.slots, f.dtd.bytes = ext_list(&size, base, f.dtd.slots), ext_list(&size, base, f.dtd.bytes)
	case Html_Ext:
		f.ends, f.texts, f.pieces = ext_list(&size, base, f.ends), ext_list(&size, base, f.texts), ext_list(&size, base, f.pieces)
	case nil:
	}
	return size
}

// Places a copy of `list` in `base`, aligned for its entries, or only advances `size^` when `base == nil`.
@(private = "file")
ext_list :: proc "contextless" (size: ^int, base: [^]u8, list: []$T) -> []T {
	#assert(align_of(T) <= align_of(Doc_Ext))
	if len(list) == 0 || size^ < 0 {
		return nil
	}
	pad := (-size^) & (align_of(T) - 1)
	if pad > max(int) - size^ || len(list) > (max(int) - size^ - pad) / size_of(T) {
		size^ = -1
		return nil
	}
	at := size^ + pad
	size^ = at + len(list) * size_of(T)
	if base == nil {
		return list
	}
	placed := ([^]T)(base[at:])[:len(list)]
	copy(placed, list)
	return placed
}

// Build and ownership flags describing how a `Document` was produced.
Doc_Flag :: enum u8 {
	Owns_Src,
	Stopped,   // stopped early; bytes past the stop point were not validated
	Tolerated, // input broke a rule allowed by `Options.tolerate`
	// Streaming input ended inside the root value; open containers listed in `Pieces.open` were closed at the cut,
	// dropping any truncated scalar or key without a value.
	Cut,
	// Token spans were copied into `Document.src` as reading progressed (so original input may be freed).
	// Offsets remain original-input offsets mapped through `Doc_Ext.held`; inter-token bytes are not retained.
	Held,
	Dropped, // duplicate-key policy dropped at least one object member during build
	// Query result borrowing its backing `src`, `nodes`, `facts`, `counts`, and `ext` from a longer-lived document;
	// owns only `partial`.
	Borrowed,
	// `nodes` was reserved directly from OS virtual memory (`nodes_reserve`) and is freed via `nodes_unmap`.
	Mapped_Nodes,
	Styles, // each node's spelling holds its `Style` (see `style`)
	Dates,  // a string value's spelling holds the `Date_Kind` it is (see `date_kind`)
}

Doc_Flags :: bit_set[Doc_Flag; u16]

// Optional side data attached to a `Document`, allocated in one block with all nested slices and freed whole by `destroy`.
Doc_Ext :: struct {
	// Under `.Held`, maps original input offsets to packed offsets in `Document.src`, sorted by `lo`.
	held:        []Held_Span,
	// The numbers of the `.Tag_Number` facts marked `.Wide`, each at its fact's `value_at`.
	tag_numbers: []spell.Number,
	origin:      Origin,
	format:      Format_Ext,
}

// Per-format data beside the nodes, nil for formats that store none.
Format_Ext :: union {
	Tabular_Ext,
	Markup_Ext,
	Html_Ext,
}

// Per-document state of an HTML5 document: element closing offsets, multi-piece text spans (merged across comments or
// foster-parented runs), and whether scalar type inference was enabled.
Html_Ext :: struct {
	ends:   []Html_End, // sorted by node
	texts:  []Html_Text, // sorted by lo
	pieces: []Html_Span,
	infer:  bool,
}

// An HTML element container's closing offset in the document's source: `node` is its `.Object` node index, and `end`
// is the byte offset past its closing tag (or implied close).
Html_End :: struct {
	node: Node_Index,
	end:  u64,
}

#assert(size_of(Html_End) == 16)

// A multi-piece HTML text value's slice of `Html_Ext.pieces`: `lo` is the text node's start offset, and its spans are
// `Html_Ext.pieces[first:][:count]`.
Html_Text :: struct {
	lo:    u64,
	first: u32,
	count: u32,
}

#assert(size_of(Html_Text) == 16)

// One source span of a multi-piece HTML text value, with its HTML tokenizer mode and decode flags.
Html_Span :: struct {
	lo:    u64,
	n:     u32,
	mode:  u8,
	flags: u8,
}

#assert(size_of(Html_Span) == 16)

// A markup document's elements that declare a namespace, by which its format resolves the prefix of a name, and the
// DTD its text declares, by which its texts' entity references decode.
Markup_Ext :: struct {
	scopes:   []Markup_Scope, // sorted by node
	uris:     []Markup_Uri, // sorted by fact
	uri_text: []u8, // the bytes `uris` name
	dtd:      Markup_Dtd,
	// The scopes of a partial document hold every declaration around the nodes it kept, as a scan that keeps facts
	// holds them. A document of every value holds them all.
	whole:  bool,
}

// The internal subset of a markup text: its entities and attribute-list declarations, a table of their names, and the
// bytes they name beside the text's. A record names bytes by offset and length, into `bytes` or into the text. Zero
// for a text with no DTD.
Markup_Dtd :: struct {
	entities: []Markup_Entity,
	attrs:    []Markup_Attribute,
	// A power of two of slots or none, each 0 or a record's index plus one, its kind in the top two bits, by its name's
	// hash.
	slots:    []u32,
	bytes:    []u8,
	flags:    Markup_Dtd_Flags,
}

Markup_Dtd_Flag :: enum u32 {
	Complete, // no external subset and no parameter-entity reference: a reference to an undeclared entity is not well-formed
	Standalone, // the XML declaration says `standalone="yes"`
	Html, // the public identifier is one the HTML standard lists, so its named references read
	Defaults, // an attribute-list declaration gives a default
	Tokenized, // an attribute-list declaration gives a type other than `CDATA`
	In_Place, // a reference was walked over its literal, so some nodes lie in the internal subset
	Stopped, // a parameter entity that was not read was referenced: later entity and attribute-list declarations are not processed
}

Markup_Dtd_Flags :: bit_set[Markup_Dtd_Flag; u32]

// An entity's replacement text is `text_n` bytes at `text_lo`, in the DTD's bytes when `.Stored` and in the text
// otherwise, and its literal is `lit_n` bytes at `lit_lo`, past the opening quote. `size` bounds the bytes its
// expansion decodes to, saturating. A document's entities are all `.Stored`.
Markup_Entity :: struct {
	text_lo: u64,
	lit_lo:  u64,
	size:    u64,
	name_lo: u32,
	text_n:  u32,
	lit_n:   u32,
	name_n:  u16,
	flags:   Markup_Entity_Flags,
}

#assert(size_of(Markup_Entity) == 40)

Markup_Entity_Flag :: enum u16 {
	Parameter, // `%name;`
	External, // a `SYSTEM` or `PUBLIC` entity, never read
	Unparsed, // an external entity with an `NDATA` notation
	Stored, // the replacement text is in the bytes, since it differs from the literal
	Lit_Stored, // the literal is in the bytes, from a parameter entity's stored replacement text
	Measured, // `size` and the flags from `Markup` on are set
	Measuring, // being measured: a reference to it now is a recursion
	Markup, // the replacement text, with the entities it refers to, holds a `<`
	Element, // the replacement text, with the entities it refers to, holds a start tag
	Respelled, // the replacement text holds markup the literal does not spell, so it cannot be walked over the literal
	Cdata_End, // the replacement text holds `]]>`
	External_Ref, // the replacement text refers to an external entity
	Unparsed_Ref, // the replacement text refers to an unparsed entity
	Undeclared_Ref, // the replacement text refers to an entity no declaration names
}

Markup_Entity_Flags :: bit_set[Markup_Entity_Flag; u16]

Markup_Attr_Flag :: enum u8 {
	Tokenized, // a type other than `CDATA`, whose value collapses its spaces
	Defaulted,
	Qualified, // the name has a prefix, so a tag it is a default of has its names judged again
	Decodes,   // default value needs entity decoding or tokenized whitespace collapsing
	Id,        // declared with DTD attribute type `ID`
}

Markup_Attr_Flags :: bit_set[Markup_Attr_Flag; u8]

// An attribute an attribute-list declaration names. A default's fact spans the text from the attribute's name through
// the default's closing quote, as an attribute in a tag spans its name through its value; `.Decodes` reports whether
// the default's value needs entity decoding or tokenized whitespace collapsing. `size` bounds the decoded byte length.
Markup_Attribute :: struct {
	fact_lo:    u64,
	size:       u64,
	element_lo: u32,
	name_lo:    u32,
	fact_n:     u32,
	next:       u32, // the element's next declaration, `max(u32)` for none
	element_n:  u16,
	name_n:     u16,
	flags:      Markup_Attr_Flags,
}

#assert(size_of(Markup_Attribute) == 40)

// An element that declares a namespace: the node of its value, the node past its subtree, and the index in
// `Markup_Ext.scopes` of the nearest element around it that declares one, `NO_SCOPE` for none.
Markup_Scope :: struct {
	node, end: Node_Index,
	parent:    u32,
}

NO_SCOPE :: max(u32)

// The decode of a namespace declaration whose value is not as written: the index of its fact in `Document.facts`, and
// where in `Markup_Ext.uri_text` the decode lies.
Markup_Uri :: struct {
	fact, n: u32,
	lo:      u64,
}

// Tables and key-lookup slots for header-named tabular formats (CSV, TSV).
// Rows store scalar cells without per-row key nodes; header keys live here and `navigate`/`tabular` expose each row
// as an object without calling back into the format.
Tabular_Ext :: struct {
	tables:  []Table, // sorted by node
	keys:    []Node, // concatenated header keys across all tables, indexed by `Table.keys_lo`
	slots:   []u32,
	// Build-time duplicate-header policy governing which columns of a repeated header name remain visible.
	dups:    Duplicates,
	// Effective DSV options used to parse the document (with `delimiter` resolved to the concrete byte).
	options: Dsv_Options,
}

// A tabular array whose child objects are rows of scalar cells named positionally by `Tabular_Ext.keys`.
// Cell `j` corresponds to header key `j`; shorter rows omit trailing keys. Headerless tables (`keys_n == 0`) read
// as arrays of arrays. Tables are sorted by `node` and never nest.
Table :: struct {
	node:        Node_Index,
	keys_lo:     u32, // header slice is `Tabular_Ext.keys[keys_lo:][:keys_n]`
	keys_n:      u32,
	first_row:   Node_Index, // row `k` sits at `first_row + k * (width + 1)` when `width != 0`
	width:       u32, // fixed column count, or 0 for ragged rows
	// Open-addressing hash table in `Tabular_Ext.slots[slots_lo:][:slots_len]` (power-of-two length or 0):
	// stores 1-based column indices (0 = empty) hashed by `Format.key_hash`.
	slots_lo:    u32,
	slots_len:   u32,
	unique_keys: b32, // true when all header keys decode distinctly, allowing O(1) first-match lookups
}

#assert(size_of(Table) == 32)

// Side metadata attached to a partial (path-scanned) document, allocated in one block with its slices.
Partial :: struct {
	answers: []Answer, // grouped by path, each path's answers in document order
	starts:  []u32, // path `i` spans `answers[starts[i]:starts[i + 1]]`
	kept:    []Kept_Child, // sorted by node
	missing: []Missing_Name, // sorted by node
	names:   []u8, // backing bytes for `missing`
	dups:    Duplicates, // resolved duplicate-key policy used during the scan (never `.Default`)
	facts:   bool, // whether facts were retained (`Demand.facts`)
}

// Maps a held token's original input offset `lo` to its copied offset `at` inside `Document.src`.
Held_Span :: struct {
	lo, at: u64,
}

// Outcome of navigating a step or resolving a path answer.
Presence :: enum u8 {
	Found,
	Missing,
	Wrong_Kind, // step cannot enter a value of this kind
	Not_Loaded, // partial document did not retain enough data to decide
}

// Single path result: the matched node, the deepest container reached (`.Missing`), or the incompatible value (`.Wrong_Kind`).
@(private = "file")
Answer :: struct {
	node:    Node_Index,
	outcome: Presence,
}

// A kept child's position in its original container.
@(private)
Kept_Child :: struct {
	node:  Node_Index,
	index: u32,
}

// A name looked up in `node` and not found.
@(private = "file")
Missing_Name :: struct {
	node: Node_Index,
	lo:   u32, // the name is `Partial.names[lo:][:n]`
	n:    u32,
}

// Rounds non-negative `n` up to a multiple of power-of-two `page`, returning false on invalid input or overflow.
@(private, require_results)
align_up :: #force_inline proc "contextless" (n, page: int) -> (aligned: int, ok: bool) {
	if page <= 0 || n < 0 {
		return 0, false
	}
	mask := page - 1
	if (page & mask) != 0 || n > max(int) - mask {
		return 0, false
	}
	return (n + mask) &~ mask, true
}

// Page-aligned byte length backing `n` nodes, or 0 on targets without OS reservation or for invalid/overflowing counts.
@(require_results)
nodes_mapped_bytes :: proc "contextless" (n: int) -> int {
	page := nodes_page_size()
	if page <= 0 || n <= 0 || n > max(int) / size_of(Node) {
		return 0
	}
	aligned, ok := align_up(n * size_of(Node), page)
	return aligned if ok else 0
}
