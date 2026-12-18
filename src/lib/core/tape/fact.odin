package tape

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Facts store source metadata attached to values without being values themselves:
// comments, tags, anchors, styles, element names, attributes, and declarations.
// Any document can store any fact kind, and shared code reads each kind back without its format. `Format.facts` lists
// the kinds a format's read produces and its write spells.

// A comment, property, or attribute attached to a document node. A spanned fact's text is `n` bytes at `lo`, between a
// lead and a tail its `spelling` packs. An `.Attribute` spans its name, a gap and its value, with `spelling` the name's
// length (see `attribute`). A `.Tag_Number` spans its head and holds its number in `value_at`, or the index of it in
// `Doc_Ext.tag_numbers` (see `fact_number`).
Fact :: struct {
	lo:       u64,
	node:     Node_Index,
	n:        u32,
	value_at: u32,
	spelling: u16,
	kind:     Fact_Kind,
	marks:    Fact_Marks,
}

#assert(size_of(Fact) == 24)

// What a fact holds past its span. Bits 4..7 are the format's: on an attribute, they map to bits 12..15 of its
// value token (and of its name token when `.Name_Decodes` is set).
@(private)
Fact_Mark :: enum u8 {
	Decodes,      // an attribute's value text is a decode of its bytes, read through `Format.decode`
	Negative,     // a `.Tag_Number`'s number is `value_at` read as an `i32`
	Wide,         // a `.Tag_Number`'s number is past what `value_at` holds, kept in `Doc_Ext.tag_numbers` at `value_at`
	Name_Decodes, // an attribute's name text is a decode of its bytes, as a name a read folds to lower case
}

Fact_Marks :: bit_set[Fact_Mark; u8]

// The bits of `Fact.marks` a format defines.
FACT_MARKS_FORMAT :: u8(0xF0)
#assert(((u8(1) << (u8(max(Fact_Mark)) + 1)) - 1) & FACT_MARKS_FORMAT == 0)

// Metadata kinds that describe a value. Token-emitted kinds (`Role.Comment ..= Role.Namespace`) come first in the same order as `Role`.
Fact_Kind :: enum u8 {
	Comment,
	Comment_Inline,
	Comment_Foot,
	Tag,        // tag text, as YAML's `!foo`, or a date a node spells (see `date_kind`)
	Tag_Number, // a binary tag's number, as a CBOR tag or a MessagePack extension type
	Anchor,
	Alias,
	Instruction,
	Instruction_Foot,
	Doctype,
	Directive,
	Attribute,
	// No span: the namespace a read gives an element by its own rule, a `Known_Namespace` in `spelling` (see
	// `namespace`). In `present`, the element names are read as namespaced.
	Namespace,
	Style,     // no span: how a node is written, read by `style`
	Name,      // no span: describes an element's shape
	Content,   // no span: describes an element's shape
	// Spreadsheet formula text (e.g. `=SUM(A2:A10)`), spanned in `doc.src` when stored as a fact.
	// Read-only in queries (`.@formula`) and reported dropped by value-only spreadsheet writes.
	Formula,
	// Spreadsheet merged-cell range in A1 notation (e.g. `"A1:C1"`), spanned in `doc.src` when stored
	// as a fact. Read-only in queries (`.@merge`) and reported dropped by value-only writes.
	Merge,
	// Never stored on a document: used by writers to report spreadsheet hidden sheets, rows, or
	// columns whose hidden state a value-only write does not spell.
	Hidden,
	// Never stored on a document: used by writers to report missing tabular keys written as empty cells.
	Absent,
	// No span: a string value contains live template/interpolation syntax. A `.Templates` document keeps it in
	// `SPELLING_TEMPLATE`; another document keeps it as a fact with a nonzero `value_at`.
	Template_Syntax,
	// Spreadsheet hyperlink URL or internal sheet target (e.g. `https://example.com` or `#Sheet2!A1`),
	// spanned in `doc.src` when stored as a fact. Readable/writable via `.@link`.
	Link,
	// Never stored on a document: used by writers to report Excel Tables, defined names, or
	// auto-filter metadata that a value-only spreadsheet write does not spell.
	Table,
	Defined_Name,
	Auto_Filter,
}

// Packs the opening (`lead`) and closing (`tail`) delimiter byte lengths of a fact span (e.g. `<!--` and `-->`).
@(require_results)
fact_spelling :: #force_inline proc "contextless" (lead, tail: u8) -> u16 {
	return u16(lead) | u16(tail) << 8
}

// Returns the opening delimiter byte length packed by `fact_spelling`.
@(require_results)
fact_lead :: #force_inline proc "contextless" (spelling: u16) -> u64 {
	return u64(spelling & 0xFF)
}

// Returns the closing delimiter byte length packed by `fact_spelling`.
@(require_results)
fact_tail :: #force_inline proc "contextless" (spelling: u16) -> u64 {
	return u64(spelling >> 8)
}

// The number of `fact` of `doc`, a fact of kind `.Tag_Number`: from `value_at`, or for a `.Wide` one from the
// document's `Doc_Ext.tag_numbers`. False for another fact.
@(require_results)
fact_number :: proc "contextless" (doc: ^Document, fact: Fact) -> (spell.Number, bool) {
	if fact.kind != .Tag_Number {
		return {}, false
	}
	if .Wide in fact.marks {
		if doc == nil || doc.ext == nil || u64(fact.value_at) >= u64(len(doc.ext.tag_numbers)) {
			return {}, false
		}
		return doc.ext.tag_numbers[fact.value_at], true
	}
	v := i64(i32(fact.value_at)) if .Negative in fact.marks else i64(fact.value_at)
	return {bits = u64(v), kind = .Int}, true
}

// Body bytes of fact `f` between its opening and closing delimiters (`fact_lead`/`fact_tail`).
// Invariant: `doc != nil` and `(f.lo, f.n)` is a valid span of `doc`.
@(require_results)
fact_body :: #force_inline proc "contextless" (doc: ^Document, f: Fact) -> []u8 #no_bounds_check {
	raw := span_bytes(doc, f.lo, f.n)
	lead := min(int(fact_lead(f.spelling)), len(raw))
	tail := min(int(fact_tail(f.spelling)), len(raw) - lead)
	return raw[lead : len(raw) - tail]
}

// The longest name an attribute fact holds.
ATTRIBUTE_NAME_MAX :: u32(max(u16))

// The attribute fact on `node` spanning `lo ..< hi` with a name of `name_n` bytes. False if `name_n` exceeds
// `ATTRIBUTE_NAME_MAX` or the span length, or if `hi < lo` or `hi - lo > max(u32)`.
@(require_results)
attribute_fact :: proc "contextless" (node: Node_Index, lo: u64, name_n: u32, hi: u64, marks: Fact_Marks = {}) -> (f: Fact, ok: bool) {
	if name_n > ATTRIBUTE_NAME_MAX || hi < lo || hi - lo > u64(max(u32)) || u64(name_n) > hi - lo {
		return {}, false
	}
	return {lo = lo, node = node, n = u32(hi - lo), spelling = u16(name_n), kind = .Attribute, marks = marks}, true
}

// The token of an attribute spanning `n` bytes at `lo` with a name of `name_n` bytes, whose value and name `marks`
// describes, for a walk to give a builder. False if `name_n` is negative or exceeds `ATTRIBUTE_NAME_MAX` or `n`.
@(require_results)
attribute_token :: #force_inline proc "contextless" (lo: u64, n: u32, name_n: int, marks: Fact_Marks = {}) -> (t: Token, ok: bool) {
	if name_n < 0 || u64(name_n) > u64(ATTRIBUTE_NAME_MAX) || u64(name_n) > u64(n) {
		return {}, false
	}
	return {lo = lo, n = n, kind = Kind(transmute(u8)marks), role = .Attribute, spelling = u16(name_n)}, true
}

// The marks attribute token `t` gives its fact.
@(require_results)
token_marks :: #force_inline proc "contextless" (t: Token) -> Fact_Marks {
	return transmute(Fact_Marks)u8(t.kind)
}

// The name of attribute fact `f` of `doc` as a key token and its value as a string token, which `node_text` reads with
// the document. The value starts past the gap after the name (whitespace, `=`, whitespace, opening quote) and ends
// before the closing quote; also handles boolean attributes (no `=`) and XML DTD defaulted spans (`<!ATTLIST ...>`).
// Invariant: `doc != nil` and `(f.lo, f.n)` is a valid span of `doc`.
@(require_results)
attribute :: proc "contextless" (doc: ^Document, f: Fact) -> (name, value: Token) #no_bounds_check {
	bits := transmute(u8)f.marks
	fmt_bits := u16(bits & FACT_MARKS_FORMAT) << 8
	span := span_bytes(doc, f.lo, f.n)
	name_n := min(int(f.spelling), len(span))
	name = {lo = f.lo, n = u32(name_n), kind = .String, role = .Key, spelling = (SPELLING_DECODE | fmt_bits) if .Name_Decodes in f.marks else 0}
	p, hi := name_n, len(span)
	for p < hi && kernel.is_markup_ws(span[p]) {
		p += 1
	}
	if p < hi && span[p] == '=' {
		p += 1
		for p < hi && kernel.is_markup_ws(span[p]) {
			p += 1
		}
		if p < hi && (span[p] == '"' || span[p] == '\'') {
			q := span[p]
			p += 1
			if hi > p && span[hi - 1] == q {
				hi -= 1
			}
		}
	} else if hi - p > 1 && (span[hi - 1] == '"' || span[hi - 1] == '\'') {
		// XML DTD `<!ATTLIST ... a TYPE "default">` defaulted attribute spans hold the quoted default at the tail.
		q := span[hi - 1]
		open := hi - 2
		for open >= p && span[open] != q {
			open -= 1
		}
		if open >= p {
			p = open + 1
			hi -= 1
		} else {
			p = hi
		}
	} else {
		p = hi
	}
	value = {lo = f.lo + u64(p), n = u32(hi - p), kind = .String, spelling = (SPELLING_DECODE if .Decodes in f.marks else 0) | fmt_bits}
	return
}

// `f`, a `.Tag_Number` a walk of `src`, a text of format `format`, gave as a token, with its number read from its head
// by the format.
@(require_results, cold)
tag_number_fact :: proc "contextless" (src: []u8, format: ^Format, f: Fact) -> Fact {
	f := f
	if f.lo <= u64(len(src)) && u64(f.n) <= u64(len(src)) - f.lo && format != nil && format.number != nil {
		f.value_at, f.marks = tag_number_marks(format.number(src, {lo = f.lo, n = f.n, kind = .Number, role = .Tag_Number}))
	}
	return f
}

// The `value_at` and marks of a `.Tag_Number` fact for number `num`.
@(require_results)
tag_number_marks :: proc "contextless" (num: spell.Number) -> (value_at: u32, marks: Fact_Marks) {
	v := i64(num.bits)
	if num.kind != .Int || v < i64(min(i32)) || v > i64(max(u32)) {
		return 0, {.Wide}
	}
	if v < 0 {
		return u32(i32(v)), {.Negative}
	}
	return u32(v), {}
}

// Returns all facts attached to node `at` in source order.
@(require_results)
facts_of :: proc "contextless" (doc: ^Document, at: Node_Index) -> []Fact #no_bounds_check {
	lo, hi := 0, len(doc.facts)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if doc.facts[mid].node < at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	hi = lo
	for hi < len(doc.facts) && doc.facts[hi].node == at {
		hi += 1
	}
	return doc.facts[lo:hi]
}

// Index of `slice[0]` inside `doc.facts`, or 0 when either slice is empty.
@(require_results)
facts_base_index :: #force_inline proc "contextless" (doc: ^Document, slice: []Fact) -> u32 {
	if len(slice) == 0 || len(doc.facts) == 0 {
		return 0
	}
	return u32((uintptr(raw_data(slice)) - uintptr(raw_data(doc.facts))) / size_of(Fact))
}

// Converts a fact-bearing token `Role` (`role >= .Comment`) to its matching `Fact_Kind`.
// Precondition: `role >= .Comment`; `.Value`/`.Key` wrap past `Fact_Kind.Namespace`.
@(require_results)
fact_kind :: #force_inline proc "contextless" (role: Role) -> Fact_Kind {
	return Fact_Kind(u8(role) - u8(Role.Comment))
}

#assert(max(Role) == .Namespace)
#assert(u8(Role.Comment) - u8(Role.Comment) == u8(Fact_Kind.Comment))
#assert(u8(Role.Comment_Inline) - u8(Role.Comment) == u8(Fact_Kind.Comment_Inline))
#assert(u8(Role.Comment_Foot) - u8(Role.Comment) == u8(Fact_Kind.Comment_Foot))
#assert(u8(Role.Tag) - u8(Role.Comment) == u8(Fact_Kind.Tag))
#assert(u8(Role.Tag_Number) - u8(Role.Comment) == u8(Fact_Kind.Tag_Number))
#assert(u8(Role.Anchor) - u8(Role.Comment) == u8(Fact_Kind.Anchor))
#assert(u8(Role.Alias) - u8(Role.Comment) == u8(Fact_Kind.Alias))
#assert(u8(Role.Instruction) - u8(Role.Comment) == u8(Fact_Kind.Instruction))
#assert(u8(Role.Instruction_Foot) - u8(Role.Comment) == u8(Fact_Kind.Instruction_Foot))
#assert(u8(Role.Doctype) - u8(Role.Comment) == u8(Fact_Kind.Doctype))
#assert(u8(Role.Directive) - u8(Role.Comment) == u8(Fact_Kind.Directive))
#assert(u8(Role.Attribute) - u8(Role.Comment) == u8(Fact_Kind.Attribute))
#assert(u8(Role.Namespace) - u8(Role.Comment) == u8(Fact_Kind.Namespace))

Facts :: bit_set[Fact_Kind; u32]

// How a node is written: a closed list of every format's ways, so that a read keeps the one it met and a write spells
// those its format has and its own way for the others. `.None` for a node whose document records none.
Style :: enum u8 {
	None,
	Plain,            // a scalar in no quotes, or a bare key
	Single,           // in single quotes, as TOML's literal string
	Double,           // in double quotes, as TOML's basic string
	Literal,          // a block that keeps its line ends, as YAML's `|`
	Folded,           // a block that folds its line ends, as YAML's `>`
	Multiline_Double, // as TOML's `"""`
	Multiline_Single, // as TOML's `'''`
	Hex,
	Octal,
	Binary,
	Block,            // a container on lines of its own: a YAML block collection, a TOML table or array of tables
	Flow,             // a container in brackets or braces: a YAML flow collection, a TOML inline table or array
	Dotted,           // a TOML table a dotted key made
	Implicit,         // a TOML table only other tables' headers made
}

@(rodata)
STYLE_NAMES := [Style]string {
	.None             = "",
	.Plain            = "plain",
	.Single           = "single",
	.Double           = "double",
	.Literal          = "literal",
	.Folded           = "folded",
	.Multiline_Double = "multiline-double",
	.Multiline_Single = "multiline-single",
	.Hex              = "hex",
	.Octal            = "octal",
	.Binary           = "binary",
	.Block            = "block",
	.Flow             = "flow",
	.Dotted           = "dotted",
	.Implicit         = "implicit",
}

// A document flagged `.Styles` keeps each node's style in its spelling. A scalar's is `.Plain + k` for the `k` in
// bits 11..13 (`TEXT_STYLE`), up to `.Multiline_Single`, and `STYLE_DATED` there is a `.Plain` text. A number's is its
// base for a `NUMBER_KIND` of `NUMBER_HEX`, `NUMBER_OCTAL` or `NUMBER_BINARY`, its text's for a kind with `NUMBER_TEXT`,
// which holds no digit counts, and `.Plain` for another. A container's is `.Block + k` for the `k` in
// `CONTAINER_STYLE`. Any other document keeps a style as a `.Style` fact with the style in `value_at`.
TEXT_STYLE_SHIFT :: 11
TEXT_STYLE :: u16(7) << TEXT_STYLE_SHIFT
STYLE_DATED :: TEXT_STYLE
NUMBER_HEX :: u16(2)
NUMBER_OCTAL :: u16(3)
NUMBER_BINARY :: u16(4)
NUMBER_TEXT :: u16(8)

#assert(TEXT_STYLE & SPELLING_SHARED == 0 && NUMBER_TEXT & ~NUMBER_KIND == 0)
#assert(CONTAINER_STYLE == u16(3) << 13)
#assert(int(Style.Multiline_Single) - int(Style.Plain) == int(STYLE_DATED >> TEXT_STYLE_SHIFT) - 1)
#assert(int(Style.Implicit) - int(Style.Block) == int(CONTAINER_STYLE >> 13))

// The spelling bits of a scalar of text style `s`, from `.Plain` to `.Multiline_Single`, in a `.Styles` document.
@(require_results)
text_style_bits :: #force_inline proc "contextless" (s: Style) -> u16 {
	return u16(u8(s) - u8(Style.Plain)) << TEXT_STYLE_SHIFT
}

// How node `at` of `doc` is written, `.None` when `doc` records no style for it and for `NO_NODE`.
@(require_results)
style :: proc "contextless" (doc: ^Document, at: Node_Index) -> Style #no_bounds_check {
	if uint(at) >= uint(len(doc.nodes)) {
		return .None
	}
	if .Styles in doc.flags {
		return spelled_style(doc.nodes[at])
	}
	if .Style in doc.present {
		for f in facts_of(doc, at) {
			if f.kind == .Style {
				return Style(f.value_at) if f.value_at <= u32(max(Style)) else .None
			}
		}
	}
	return .None
}

// The style node `t` of a `.Styles` document spells.
@(private = "file")
spelled_style :: proc "contextless" (t: Token) -> Style {
	s := t.spelling
	if t.kind > .Plain {
		return Style(u16(Style.Block) + ((s & CONTAINER_STYLE) >> 13))
	}
	if t.kind == .Number && s & NUMBER_TEXT == 0 {
		switch s & NUMBER_KIND {
		case NUMBER_HEX:
			return .Hex
		case NUMBER_OCTAL:
			return .Octal
		case NUMBER_BINARY:
			return .Binary
		}
		return .Plain
	}
	if s & TEXT_STYLE == STYLE_DATED {
		return .Plain
	}
	return Style(u16(Style.Plain) + ((s & TEXT_STYLE) >> TEXT_STYLE_SHIFT))
}

// The type of date a string value is. A document flagged `.Dates` keeps it in the value's spelling: `STYLE_DATED` in
// `TEXT_STYLE` and the kind less one in bits 14..15. Its tag text is its name in `DATE_NAMES`.
Date_Kind :: enum u8 {
	None,
	Datetime, // a date, a time and an offset, or an instant
	Local_Datetime,
	Local_Date,
	Local_Time,
}

@(rodata)
DATE_NAMES := [Date_Kind]string {
	.None           = "",
	.Datetime       = "datetime",
	.Local_Datetime = "datetime-local",
	.Local_Date     = "date-local",
	.Local_Time     = "time-local",
}

DATE_SHIFT :: 14

#assert(int(max(Date_Kind)) - 1 == (1 << (16 - DATE_SHIFT)) - 1)

// The spelling bits of a string value that is a date of kind `d`, past `.None`, in a `.Dates` document.
@(require_results)
date_bits :: #force_inline proc "contextless" (d: Date_Kind) -> u16 {
	return STYLE_DATED | u16(u8(d) - u8(Date_Kind.Datetime)) << DATE_SHIFT
}

// The type of date node `at` of `doc` spells, `.None` for another node, a document not flagged `.Dates` and `NO_NODE`.
@(require_results)
date_kind :: proc "contextless" (doc: ^Document, at: Node_Index) -> Date_Kind #no_bounds_check {
	if .Dates not_in doc.flags || uint(at) >= uint(len(doc.nodes)) {
		return .None
	}
	t := doc.nodes[at]
	if t.kind != .String || t.role != .Value || t.spelling & TEXT_STYLE != STYLE_DATED {
		return .None
	}
	return Date_Kind(u16(Date_Kind.Datetime) + (t.spelling >> DATE_SHIFT))
}

// Resolves a date tag name (`"datetime"`, `"date-local"`, etc.) to its `Date_Kind`, or `.None`.
@(require_results)
date_kind_from_tag :: proc "contextless" (tag: string) -> Date_Kind {
	for name, dk in DATE_NAMES {
		if dk != .None && name == tag {
			return dk
		}
	}
	return .None
}

// Reports whether node `at` of `doc` carries date/timestamp typing via native `.Dates` spelling (`date_kind`),
// an explicit date/timestamp `.Tag` (`"datetime"`, `"date-local"`, YAML `!!timestamp`), or a CBOR `.Tag_Number` (`0`, `1004`).
@(require_results)
is_date_tagged :: proc "contextless" (doc: ^Document, at: Node_Index) -> bool {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return false
	}
	if date_kind(doc, at) != .None {
		return true
	}
	if doc.present & {.Tag, .Tag_Number} == {} {
		return false
	}
	for f in facts_of(doc, at) {
		#partial switch f.kind {
		case .Tag:
			body := string(fact_body(doc, f))
			if date_kind_from_tag(body) != .None || body == "!!timestamp" || body == "!<tag:yaml.org,2002:timestamp>" || body == "tag:yaml.org,2002:timestamp" {
				return true
			}
		case .Tag_Number:
			if doc.format != nil && .Ext_Tags in doc.format.caps {
				continue
			}
			if num, ok := fact_number(doc, f); ok && num.kind == .Int && (num.bits == 0 || num.bits == 1004) {
				return true
			}
		}
	}
	return false
}

// Decoded attribute name/value pair owned by the caller's allocator.
Attr_KV :: struct {
	name, val: string,
}

// Collects all `.Attribute` facts of `node` as owned decoded `(name, val)` pairs.
collect_doc_attrs :: proc(
	doc: ^Document,
	node: Node_Index,
	buf: ^[dynamic]u8,
	alloc: runtime.Allocator,
) -> (
	out: [dynamic]Attr_KV,
	err: runtime.Allocator_Error,
) {
	clone_str :: proc(s: string, alloc: runtime.Allocator) -> (res: string, cerr: runtime.Allocator_Error) {
		if len(s) == 0 { return "", nil }
		b := alloc_exact(len(s), 1, alloc) or_return
		copy(b, s)
		return string(b), nil
	}
	out = make([dynamic]Attr_KV, 0, 4, alloc) or_return
	for f in facts_of(doc, node) {
		if f.kind != .Attribute { continue }
		nk, nv := attribute(doc, f)
		k, kst := decode_text_into(doc, nk, buf)
		if kst == .Out_Of_Memory { return out, .Out_Of_Memory }
		if kst != .Ok { continue }
		ks := clone_str(k, alloc) or_return
		v, vst := decode_text_into(doc, nv, buf)
		if vst == .Out_Of_Memory { delete(ks, alloc); return out, .Out_Of_Memory }
		if vst != .Ok { delete(ks, alloc); continue }
		vs, vaerr := clone_str(v, alloc)
		if vaerr != nil { delete(ks, alloc); return out, vaerr }
		if _, aerr := append(&out, Attr_KV{ks, vs}); aerr != nil {
			delete(ks, alloc)
			delete(vs, alloc)
			return out, aerr
		}
	}
	return out, nil
}

destroy_attr_kvs :: proc(list: ^[dynamic]Attr_KV, alloc: runtime.Allocator) {
	for kv in list^ {
		delete(kv.name, alloc)
		delete(kv.val, alloc)
	}
	delete(list^)
}

// Reports whether string value `at` of `doc` contains live template/interpolation syntax. A `.Templates` document
// spells it in `SPELLING_TEMPLATE`; another document may carry a `.Template_Syntax` fact with a nonzero `value_at`.
@(require_results)
template_syntax :: proc "contextless" (doc: ^Document, at: Node_Index) -> bool #no_bounds_check {
	if uint(at) >= uint(len(doc.nodes)) {
		return false
	}
	if .Templates in doc.flags && doc.nodes[at].kind == .String && doc.nodes[at].spelling & SPELLING_TEMPLATE != 0 {
		return true
	}
	if .Template_Syntax in doc.present {
		for f in facts_of(doc, at) {
			if f.kind == .Template_Syntax {
				return f.value_at != 0
			}
		}
	}
	return false
}

// Document flags whose facts live in `Token.spelling` rather than `Document.facts`.
SPELLED_FLAGS :: Doc_Flags{.Styles, .Dates, .Templates}

// Fact kinds a document may spell in `Token.spelling` rather than `Document.facts`.
SPELLED_FACTS :: Facts{.Style, .Tag, .Template_Syntax}

// The kinds of fact node `at` of `doc` holds in its spelling rather than in `doc.facts`.
@(require_results)
spelled_facts :: proc "contextless" (doc: ^Document, at: Node_Index) -> (kinds: Facts) #no_bounds_check {
	if doc.flags & SPELLED_FLAGS == {} || uint(at) >= uint(len(doc.nodes)) {
		return {}
	}
	if .Styles in doc.flags {
		kinds += {.Style}
	}
	if .Dates in doc.flags {
		t := doc.nodes[at]
		if t.kind == .String && t.role == .Value && t.spelling & TEXT_STYLE == STYLE_DATED {
			kinds += {.Tag}
		}
	}
	if .Templates in doc.flags {
		t := doc.nodes[at]
		if t.kind == .String && t.spelling & SPELLING_TEMPLATE != 0 {
			kinds += {.Template_Syntax}
		}
	}
	return
}

// Convenience set of all comment fact kinds.
COMMENTS :: Facts{.Comment, .Comment_Inline, .Comment_Foot}

// Fact spelling for a line comment opened by a single `#` and closed by end-of-line.
HASH_COMMENT :: u16(1)

// Reports whether a raw top-of-file `#...` comment is a file-level header/directive
// (shebang, schema pragma, editor modeline, license/generated notice) rather than a
// leading comment on the first key or section.
is_file_header_comment :: proc "contextless" (raw: []u8) -> bool #no_bounds_check {
	if len(raw) < 2 || raw[0] != '#' {
		return false
	}
	if raw[1] == '!' || raw[1] == ':' {
		return true
	}
	i := 1
	for i < len(raw) && (raw[i] == ' ' || raw[i] == '\t') {
		i += 1
	}
	rest := raw[i:]
	if len(rest) == 0 {
		return false
	}
	has_ci_prefix :: proc "contextless" (s: []u8, p: string) -> bool #no_bounds_check {
		if len(s) < len(p) {
			return false
		}
		for k in 0 ..< len(p) {
			a, b := s[k], p[k]
			if a >= 'A' && a <= 'Z' { a += 32 }
			if b >= 'A' && b <= 'Z' { b += 32 }
			if a != b { return false }
		}
		return true
	}
	return has_ci_prefix(rest, "yaml-language-server:") ||
		has_ci_prefix(rest, "$schema") ||
		has_ci_prefix(rest, "@schema") ||
		has_ci_prefix(rest, "json-schema") ||
		has_ci_prefix(rest, "taplo:") ||
		has_ci_prefix(rest, "yamllint") ||
		has_ci_prefix(rest, "-*-") ||
		has_ci_prefix(rest, "vim:") ||
		has_ci_prefix(rest, "vi:") ||
		has_ci_prefix(rest, "ex:") ||
		has_ci_prefix(rest, "coding:") ||
		has_ci_prefix(rest, "encoding:") ||
		has_ci_prefix(rest, "spdx-license-identifier:") ||
		has_ci_prefix(rest, "copyright") ||
		has_ci_prefix(rest, "do not edit") ||
		has_ci_prefix(rest, "code generated") ||
		has_ci_prefix(rest, "@generated")
}
