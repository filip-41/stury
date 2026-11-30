package tape

// Facts store source metadata attached to values without being values themselves:
// comments, tags, anchors, styles, element names, attributes, and declarations.
// Any document can store any fact kind; `Format.facts` lists the kinds a format produces.

// A comment, property, or attribute attached to a document node.
Fact :: struct {
	lo:       u64,
	node:     Node_Index,
	n:        u32,
	spelling: u16, // for comments: opening marker length in low byte, closing marker length in high byte
	kind:     Fact_Kind,
}

// Metadata kinds that describe a value. Span-bearing kinds come first in the same order as `Role`.
Fact_Kind :: enum u8 {
	Comment,
	Comment_Inline,
	Comment_Foot,
	Tag,
	Anchor,
	Alias,
	Instruction,
	Instruction_Foot,
	Doctype,
	Directive,
	Attribute,
	Style,     // no span: stored in a container's `CONTAINER_STYLE` or a scalar's format-specific spelling bits
	Name,      // no span: describes an element's shape
	Namespace, // no span: describes an element's shape
	Content,   // no span: describes an element's shape
	// Never stored on a document: used by writers to report missing tabular keys written as empty cells.
	Absent,
}

// Packs the opening (`lead`) and closing (`tail`) delimiter byte lengths of a fact span (e.g. `<!--` and `-->`).
fact_spelling :: #force_inline proc "contextless" (lead, tail: u8) -> u16 {
	return u16(lead) | u16(tail) << 8
}

// Returns the opening delimiter byte length packed by `fact_spelling`.
fact_lead :: #force_inline proc "contextless" (spelling: u16) -> u64 {
	return u64(spelling & 0xFF)
}

// Returns the closing delimiter byte length packed by `fact_spelling`.
fact_tail :: #force_inline proc "contextless" (spelling: u16) -> u64 {
	return u64(spelling >> 8)
}

// Maximum opening lead an attribute fact's spelling can store directly. Longer leads saturate here
// and let the format locate the attribute value from its name.
ATTRIBUTE_LEAD_MAX :: 255

// Packs an attribute fact's spelling: `lead` bytes from name start to value start (saturated at
// `ATTRIBUTE_LEAD_MAX`) and a 1-byte closing quote tail when `quoted` is true. Bits 9..15 are format-defined.
@(require_results)
attribute_spelling :: #force_inline proc "contextless" (lead: int, quoted: bool) -> u16 {
	return fact_spelling(u8(clamp(lead, 0, ATTRIBUTE_LEAD_MAX)), 1 if quoted else 0)
}

// Returns all facts attached to node `at` in source order.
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

// Converts a fact-bearing token `Role` to its matching `Fact_Kind`.
fact_kind :: #force_inline proc "contextless" (role: Role) -> Fact_Kind {
	return Fact_Kind(u8(role) - u8(Role.Comment))
}

#assert(u8(Role.Comment_Foot) - u8(Role.Comment) == u8(Fact_Kind.Comment_Foot))
#assert(u8(Role.Alias) - u8(Role.Comment) == u8(Fact_Kind.Alias))
#assert(u8(Role.Instruction_Foot) - u8(Role.Comment) == u8(Fact_Kind.Instruction_Foot))
#assert(u8(Role.Attribute) - u8(Role.Comment) == u8(Fact_Kind.Attribute))

Facts :: bit_set[Fact_Kind; u32]

// Convenience set of all comment fact kinds.
COMMENTS :: Facts{.Comment, .Comment_Inline, .Comment_Foot}

// Fact spelling for a line comment opened by a single `#` and closed by end-of-line.
HASH_COMMENT :: u16(1)

// The name and value tokens of attribute fact `f` of `doc`, as its format reads them.
@(require_results)
attribute :: proc "contextless" (doc: ^Document, f: Fact) -> (name, value: Token) {
	if doc.format == nil || doc.format.attribute == nil {
		return
	}
	return doc.format.attribute(doc, f)
}

// The type of a date a node spells: `.None` for a node that is not one.
Date_Kind :: enum u8 {
	None,
	Datetime,
}

// Whether date node `at` of `doc` spells a date, through the type its format gives it as a `.Tag`.
@(require_results)
date_kind :: proc "contextless" (doc: ^Document, at: Node_Index) -> Date_Kind {
	if doc.format == nil || doc.format.fact_name == nil || uint(at) >= uint(len(doc.nodes)) {
		return .None
	}
	_, ok := doc.format.fact_name(doc, at, .Tag)
	return .Datetime if ok else .None
}
