package html

// Foreign content, the standard's section 13.2.6.5: the tokens whose adjusted current node is an SVG or MathML
// element, the integration points that read HTML inside it, and the adjusted names of SVG elements and foreign
// attributes. A name is adjusted when it is read, from FOREIGN_NAMES, so a node stores its name as written.

// The namespace of an adjusted foreign attribute.
@(private)
Attribute_Namespace :: enum u8 {
	None,
	Xlink,
	Xml,
	Xmlns,
}

@(private = "file")
Foreign_Kind :: enum u8 {
	Svg_Element,
	Svg_Attribute,
	Math_Attribute,
	Foreign_Attribute,
	Math_Text,
	Math_Annotation,
	Svg_Integration,
}

// A name foreign content adjusts or treats by name: `key` its ASCII lowercase, `name` the local name it reads as, and
// `prefix` and `ns` a foreign attribute's.
@(private)
Foreign_Name :: struct {
	key, name, prefix: string,
	ns:                Attribute_Namespace,
	kinds:             bit_set[Foreign_Kind; u8],
}

// The flags of the foreign elements the dispatcher reads some tokens of as HTML, and of those that are special and
// bound a scope.
@(private = "file")
INTEGRATION :: Node_Flags{.Integration, .Text_Integration}
@(private)
BOUNDARY :: Node_Flags{.Integration, .Text_Integration, .Annotation}

// The first eight bytes of the `n` bytes at `p`, each with its 0x20 bit set, loaded little-endian and mixed with `n`:
// the key TAG_SLOTS and FOREIGN_SLOTS hash.
@(private)
name_key :: #force_inline proc "contextless" (p: [^]u8, n: u32) -> u64 #no_bounds_check {
	w: u64
	for i in 0 ..< min(n, 8) {
		w |= u64(p[i] | 0x20) << (8 * i)
	}
	return w ~ u64(n)
}

// The index in FOREIGN_NAMES of the name of `n` bytes at `p`, ASCII case folded, 0 for none.
@(private)
foreign_of :: proc "contextless" (p: [^]u8, n: u32) -> int #no_bounds_check {
	if n == 0 || n > FOREIGN_LONGEST {
		return 0
	}
	h := (name_key(p, n) * FOREIGN_MUL) >> (64 - FOREIGN_BITS)
	for {
		i := int(FOREIGN_SLOTS[h])
		if i == 0 {
			return 0
		}
		key := FOREIGN_NAMES[i].key
		if len(key) == int(n) && fold_equal(p, transmute([]u8)key) {
			return i
		}
		h = (h + 1) & (1 << FOREIGN_BITS - 1)
	}
}

// The FOREIGN_NAMES entry of a name span of `src`, the empty entry for none.
@(private)
foreign_name :: proc "contextless" (src: []u8, s: Span) -> ^Foreign_Name {
	if s.flags & {.Nul, .Invalid} != {} {
		return &FOREIGN_NAMES[0]
	}
	return &FOREIGN_NAMES[foreign_of(raw_data(src)[s.lo:], s.n)]
}

// The flags of an element of namespace `ns` named by FOREIGN_NAMES entry `f`.
@(private)
foreign_flags :: proc "contextless" (f: ^Foreign_Name, ns: Namespace, html: bool) -> (flags: Node_Flags) {
	switch ns {
	case .Html:
	case .Math:
		if .Math_Text in f.kinds {
			flags += {.Text_Integration}
		}
		if .Math_Annotation in f.kinds {
			flags += {.Annotation, .Integration} if html else {.Annotation}
		}
	case .Svg:
		if .Svg_Integration in f.kinds {
			flags += {.Integration}
		}
	}
	return
}

// The adjusted current node: the context element while a fragment's stack holds only its root, else the current node.
@(private = "file")
adjusted_current :: #force_inline proc(t: ^Html_Tree) -> ^Tree_Node {
	if t.context_element != 0 && len(t.stack) == 1 {
		return tree_node(t, t.context_element)
	}
	return current_node(t)
}

// Whether the adjusted current node is outside the HTML namespace, where the tokenizer opens CDATA sections.
@(private)
in_foreign_content :: #force_inline proc(t: ^Html_Tree) -> bool {
	return len(t.stack) > 0 && adjusted_current(t).ns != .Html
}

// Whether the tree construction dispatcher reads `tok` by the rules of foreign content rather than the insertion mode.
@(private)
foreign_token :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	n := adjusted_current(t)
	#partial switch tok.kind {
	case .Start_Tag:
		switch {
		case .Text_Integration in n.flags:
			return t.tag == .Mglyph || t.tag == .Malignmark
		case .Integration in n.flags:
			return false
		case .Annotation in n.flags:
			return t.tag != .Svg
		}
	case .Text:
		return n.flags & INTEGRATION == {}
	case EOF:
		return false
	}
	return true
}

// Inserts a foreign element of namespace `ns` for start tag `tok` and pushes it.
@(private)
insert_foreign :: proc(t: ^Html_Tree, tok: ^Html_Token, ns: Namespace) -> bool {
	n := element_for(t, tok, t.tag, ns)
	if t.oom {
		return false
	}
	f := foreign_name(t.src, tok.name)
	html := false
	if .Math_Annotation in f.kinds {
		_, html = attr_value_is(t, tok.attrs, "encoding", "text/html")
		if !html {
			_, html = attr_value_is(t, tok.attrs, "encoding", "application/xhtml+xml")
		}
	}
	tree_node(t, n).flags += foreign_flags(f, ns, html)
	if !insert_node(t, n) {
		return false
	}
	t.foreign_open += 1
	return true
}

// The rules for parsing tokens in foreign content.
@(private)
foreign_rules :: proc(t: ^Html_Tree, tok: ^Html_Token) -> (again: bool) {
	#partial switch tok.kind {
	case .Text:
		s := tok.data
		if s.mode == .Text {
			s.mode = .Rcdata
		}
		insert_text(t, s)
		if t.frameset_ok && has_text(t, s) {
			clear_frameset_ok(t)
		}
	case .Comment, .Instruction:
		insert_misc(t, tok)
	case .Doctype:
		misplaced(t, .Unexpected_Doctype)
	case .Start_Tag:
		if .Breakout in TAG_CLASSES[t.tag] || t.tag == .Font && font_breaks_out(t, tok) {
			misplaced(t, .Unexpected_Start_Tag)
			pop_to_html(t)
			return true
		}
		if insert_foreign(t, tok, adjusted_current(t).ns) && .Self_Closing in tok.flags {
			pop_current(t)
			acknowledge(t)
		}
	case .End_Tag:
		if t.tag == .Br || t.tag == .P {
			misplaced(t, .Unexpected_End_Tag)
			pop_to_html(t)
			return true
		}
		return foreign_end_tag(t, tok)
	case EOF:
	}
	return false
}

// Whether a `font` start tag has a `color`, `face` or `size` attribute, which breaks out of foreign content.
@(private = "file")
font_breaks_out :: proc(t: ^Html_Tree, tok: ^Html_Token) -> bool {
	for name in ([?]string{"color", "face", "size"}) {
		if found, _ := attr_value_is(t, tok.attrs, name, ""); found {
			return true
		}
	}
	return false
}

// Pops until the current node is an HTML element or an integration point.
@(private = "file")
pop_to_html :: proc(t: ^Html_Tree) {
	for len(t.stack) > 0 {
		n := current_node(t)
		if n.ns == .Html || n.flags & INTEGRATION != {} {
			return
		}
		pop_current(t)
	}
}

// An end tag in foreign content closes the nearest open element of its name, ASCII case folded.
@(private = "file")
foreign_end_tag :: proc(t: ^Html_Tree, tok: ^Html_Token) -> (again: bool) {
	i := len(t.stack) - 1
	if !same_name(t, tree_node(t, t.stack[i]), tok) {
		misplaced(t, .Unexpected_End_Tag)
	}
	for i > 0 {
		if same_name(t, tree_node(t, t.stack[i]), tok) {
			pop_to(t, i)
			return false
		}
		i -= 1
		if tree_node(t, t.stack[i]).ns == .Html {
			return true
		}
	}
	return false
}

// Whether element `n`'s name is tag `tok`'s, ASCII case folded.
@(private = "file")
same_name :: #force_inline proc(t: ^Html_Tree, n: ^Tree_Node, tok: ^Html_Token) -> bool {
	return n.tag == t.tag && (t.tag != .Other || names_equal_tree(t, node_name(n), tok.name))
}

@(private = "file")
FOREIGN_MUL :: 0x969ca8923b8211c5
@(private = "file")
FOREIGN_BITS :: 8
@(private = "file")
FOREIGN_LONGEST :: 19

@(private, rodata)
FOREIGN_NAMES := [?]Foreign_Name {
	{},
	{key = "altglyph", name = "altGlyph", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "altglyphdef", name = "altGlyphDef", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "altglyphitem", name = "altGlyphItem", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "animatecolor", name = "animateColor", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "animatemotion", name = "animateMotion", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "animatetransform", name = "animateTransform", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "annotation-xml", name = "annotation-xml", prefix = "", ns = .None, kinds = {.Math_Annotation}},
	{key = "attributename", name = "attributeName", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "attributetype", name = "attributeType", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "basefrequency", name = "baseFrequency", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "baseprofile", name = "baseProfile", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "calcmode", name = "calcMode", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "clippath", name = "clipPath", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "clippathunits", name = "clipPathUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "definitionurl", name = "definitionURL", prefix = "", ns = .None, kinds = {.Math_Attribute}},
	{key = "desc", name = "desc", prefix = "", ns = .None, kinds = {.Svg_Integration}},
	{key = "diffuseconstant", name = "diffuseConstant", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "edgemode", name = "edgeMode", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "feblend", name = "feBlend", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fecolormatrix", name = "feColorMatrix", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fecomponenttransfer", name = "feComponentTransfer", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fecomposite", name = "feComposite", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "feconvolvematrix", name = "feConvolveMatrix", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fediffuselighting", name = "feDiffuseLighting", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fedisplacementmap", name = "feDisplacementMap", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fedistantlight", name = "feDistantLight", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fedropshadow", name = "feDropShadow", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "feflood", name = "feFlood", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fefunca", name = "feFuncA", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fefuncb", name = "feFuncB", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fefuncg", name = "feFuncG", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fefuncr", name = "feFuncR", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fegaussianblur", name = "feGaussianBlur", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "feimage", name = "feImage", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "femerge", name = "feMerge", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "femergenode", name = "feMergeNode", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "femorphology", name = "feMorphology", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "feoffset", name = "feOffset", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fepointlight", name = "fePointLight", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fespecularlighting", name = "feSpecularLighting", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fespotlight", name = "feSpotLight", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "fetile", name = "feTile", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "feturbulence", name = "feTurbulence", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "filterunits", name = "filterUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "foreignobject", name = "foreignObject", prefix = "", ns = .None, kinds = {.Svg_Element, .Svg_Integration}},
	{key = "glyphref", name = "glyphRef", prefix = "", ns = .None, kinds = {.Svg_Element, .Svg_Attribute}},
	{key = "gradienttransform", name = "gradientTransform", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "gradientunits", name = "gradientUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "kernelmatrix", name = "kernelMatrix", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "kernelunitlength", name = "kernelUnitLength", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "keypoints", name = "keyPoints", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "keysplines", name = "keySplines", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "keytimes", name = "keyTimes", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "lengthadjust", name = "lengthAdjust", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "limitingconeangle", name = "limitingConeAngle", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "lineargradient", name = "linearGradient", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "markerheight", name = "markerHeight", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "markerunits", name = "markerUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "markerwidth", name = "markerWidth", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "maskcontentunits", name = "maskContentUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "maskunits", name = "maskUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "mi", name = "mi", prefix = "", ns = .None, kinds = {.Math_Text}},
	{key = "mn", name = "mn", prefix = "", ns = .None, kinds = {.Math_Text}},
	{key = "mo", name = "mo", prefix = "", ns = .None, kinds = {.Math_Text}},
	{key = "ms", name = "ms", prefix = "", ns = .None, kinds = {.Math_Text}},
	{key = "mtext", name = "mtext", prefix = "", ns = .None, kinds = {.Math_Text}},
	{key = "numoctaves", name = "numOctaves", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "pathlength", name = "pathLength", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "patterncontentunits", name = "patternContentUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "patterntransform", name = "patternTransform", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "patternunits", name = "patternUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "pointsatx", name = "pointsAtX", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "pointsaty", name = "pointsAtY", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "pointsatz", name = "pointsAtZ", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "preservealpha", name = "preserveAlpha", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "preserveaspectratio", name = "preserveAspectRatio", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "primitiveunits", name = "primitiveUnits", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "radialgradient", name = "radialGradient", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "refx", name = "refX", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "refy", name = "refY", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "repeatcount", name = "repeatCount", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "repeatdur", name = "repeatDur", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "requiredextensions", name = "requiredExtensions", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "requiredfeatures", name = "requiredFeatures", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "specularconstant", name = "specularConstant", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "specularexponent", name = "specularExponent", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "spreadmethod", name = "spreadMethod", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "startoffset", name = "startOffset", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "stddeviation", name = "stdDeviation", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "stitchtiles", name = "stitchTiles", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "surfacescale", name = "surfaceScale", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "systemlanguage", name = "systemLanguage", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "tablevalues", name = "tableValues", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "targetx", name = "targetX", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "targety", name = "targetY", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "textlength", name = "textLength", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "textpath", name = "textPath", prefix = "", ns = .None, kinds = {.Svg_Element}},
	{key = "title", name = "title", prefix = "", ns = .None, kinds = {.Svg_Integration}},
	{key = "viewbox", name = "viewBox", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "viewtarget", name = "viewTarget", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "xchannelselector", name = "xChannelSelector", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "xlink:actuate", name = "actuate", prefix = "xlink", ns = .Xlink, kinds = {.Foreign_Attribute}},
	{key = "xlink:arcrole", name = "arcrole", prefix = "xlink", ns = .Xlink, kinds = {.Foreign_Attribute}},
	{key = "xlink:href", name = "href", prefix = "xlink", ns = .Xlink, kinds = {.Foreign_Attribute}},
	{key = "xlink:role", name = "role", prefix = "xlink", ns = .Xlink, kinds = {.Foreign_Attribute}},
	{key = "xlink:show", name = "show", prefix = "xlink", ns = .Xlink, kinds = {.Foreign_Attribute}},
	{key = "xlink:title", name = "title", prefix = "xlink", ns = .Xlink, kinds = {.Foreign_Attribute}},
	{key = "xlink:type", name = "type", prefix = "xlink", ns = .Xlink, kinds = {.Foreign_Attribute}},
	{key = "xml:lang", name = "lang", prefix = "xml", ns = .Xml, kinds = {.Foreign_Attribute}},
	{key = "xml:space", name = "space", prefix = "xml", ns = .Xml, kinds = {.Foreign_Attribute}},
	{key = "xmlns", name = "xmlns", prefix = "", ns = .Xmlns, kinds = {.Foreign_Attribute}},
	{key = "xmlns:xlink", name = "xlink", prefix = "xmlns", ns = .Xmlns, kinds = {.Foreign_Attribute}},
	{key = "ychannelselector", name = "yChannelSelector", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
	{key = "zoomandpan", name = "zoomAndPan", prefix = "", ns = .None, kinds = {.Svg_Attribute}},
}

@(private = "file", rodata)
FOREIGN_SLOTS := [256]u8 {
	91, 0, 0, 0, 59, 0, 71, 0, 0, 89, 0, 54, 0, 0, 60, 2,
	0, 42, 0, 82, 0, 52, 0, 0, 0, 67, 0, 0, 100, 0, 0, 0,
	109, 0, 0, 0, 0, 0, 0, 0, 102, 23, 51, 34, 0, 0, 0, 35,
	66, 50, 0, 0, 0, 0, 81, 0, 0, 0, 0, 64, 18, 101, 68, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 53, 98, 0, 38, 0, 0, 0, 0,
	0, 0, 0, 14, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 85, 86,
	12, 56, 0, 0, 37, 0, 0, 19, 0, 0, 0, 104, 25, 0, 45, 78,
	97, 0, 0, 0, 17, 0, 0, 69, 0, 1, 29, 72, 73, 74, 15, 106,
	0, 0, 88, 80, 76, 0, 4, 0, 96, 0, 0, 30, 0, 0, 7, 13,
	16, 62, 92, 93, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 9, 63,
	0, 5, 33, 0, 108, 20, 46, 32, 0, 87, 94, 0, 41, 61, 10, 65,
	0, 90, 0, 103, 11, 0, 0, 0, 0, 58, 99, 77, 95, 114, 48, 0,
	0, 0, 55, 40, 0, 0, 0, 0, 39, 70, 0, 24, 0, 47, 105, 0,
	75, 83, 0, 3, 113, 21, 0, 0, 0, 0, 0, 27, 0, 49, 26, 28,
	0, 0, 0, 0, 31, 36, 0, 0, 43, 0, 107, 0, 111, 44, 0, 0,
	79, 0, 0, 112, 57, 6, 0, 0, 0, 22, 0, 110, 0, 0, 0, 84,
}
