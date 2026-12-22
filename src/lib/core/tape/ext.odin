package tape

import "base:runtime"
import "stury:lib/base/spell"

// Optional per-document side data (`Doc_Ext`), format extension union (`Format_Ext`),
// markup/HTML side-table types, and single-block extension allocation helpers.

// Optional side data attached to a `Document`, allocated in one block with all nested slices and freed whole by `destroy`.
Doc_Ext :: struct {
	// Under `.Held`, maps original input offsets to packed offsets in `Document.src`, sorted by `lo`.
	held:         []Held_Span,
	// The numbers of the `.Tag_Number` facts marked `.Wide`, each at its fact's `value_at`.
	tag_numbers:  []spell.Number,
	origin:       Origin,
	// Optional decoded-offset -> source-`Place` projection table for sub-documents parsed from decoded strings
	// (e.g. escaped JSON/TOML strings, YAML block/folded scalars, XML/HTML entities & CDATA); nil when unused.
	origin_spans: []Origin_Span,
	format:       Format_Ext,
	// Compact spreadsheet archive & packed OOXML coordinate map (XLSX/XLSM surgical editing); zero for other formats.
	sheet:        Sheet_Map,
	// Optional container provenance carried by loaded `.bstury` documents (zero for other formats).
	container_origin_format:  Format_Id,
	container_origin_framing: u8,
	container_compression:    u8,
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
	ends:      []Html_End, // sorted by node
	texts:     []Html_Text, // sorted by lo
	pieces:    []Html_Span,
	infer:     bool,
	scripting: bool,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Html_Ext) == 56)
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
	seed:     u32,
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
	ext.origin_spans = ext_list(&size, base, ext.origin_spans)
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
	ext_sheet_lists(&size, base, &ext.sheet)
	return size
}

// Places a copy of `list` in `base`, aligned for its entries, or only advances `size^` when `base == nil`.
@(private)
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

// Returns the contiguous allocation size in bytes of `ext` (matching `ext_make`), or 0 when `ext == nil` or on overflow.
@(require_results)
ext_bytes :: proc "contextless" (ext: ^Doc_Ext) -> u64 {
	if ext == nil {
		return 0
	}
	sized := ext^
	size := ext_lists(nil, &sized)
	return u64(size) if size > 0 else 0
}

// Frees `ext` and any separately heap-allocated payload it owns (`.Heap` sheet archive), then no-ops on nil.
destroy_ext :: proc(ext: ^Doc_Ext, allocator: runtime.Allocator) {
	if ext == nil {
		return
	}
	if ext.sheet.archive_mode == .Heap && raw_data(ext.sheet.archive) != nil {
		delete(ext.sheet.archive, allocator)
	}
	free(ext, allocator)
}

// Clones `src` and all owned lists into `allocator`, normalizing `.Heap` sheet archives to `.Inline`
// so the clone never aliases `src.sheet.archive`.
@(require_results)
clone_ext :: proc(src: ^Doc_Ext, allocator: runtime.Allocator) -> (^Doc_Ext, runtime.Allocator_Error) {
	cloned := src^
	if len(cloned.sheet.archive) > 0 && (cloned.sheet.archive_mode == .Inline || cloned.sheet.archive_mode == .Heap) {
		cloned.sheet.archive_mode = .Inline
	} else {
		cloned.sheet.archive_mode = .Borrowed
	}
	return ext_make(cloned, allocator)
}
