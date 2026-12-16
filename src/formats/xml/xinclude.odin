package xml

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Pure, dependency-injected W3C XInclude 1.0 expansion pass (`expand_xinclude`).
// Zero `core:os`, zero `context.temp_allocator`, zero mutable globals, freestanding Wasm safe.

XINCLUDE_NAMESPACE :: "http://www.w3.org/2001/XInclude"

DEFAULT_XINCLUDE_MAX_DEPTH    :: 16
MAX_XINCLUDE_DEPTH            :: 128
DEFAULT_XINCLUDE_MAX_INCLUDES :: 256
DEFAULT_XINCLUDE_MAX_BYTES    :: u64(64 * 1024 * 1024)

Xinclude_Load_Status :: enum u8 {
	Ok,
	Not_Found,     // missing resource -> allows `<xi:fallback>`
	Io_Error,      // resource error -> allows `<xi:fallback>`
	Forbidden,     // security policy refusal -> NEVER triggers `<xi:fallback>`
	Out_Of_Memory,
}

Xinclude_Error_Kind :: enum u8 {
	None,
	Missing_Resource,
	Security,
	Cycle,
	Depth_Exceeded,
	Limit_Exceeded,
	Invalid_Syntax,
	Unsupported,
	Out_Of_Memory,
}

Xinclude_Error :: struct {
	kind:    Xinclude_Error_Kind,
	at:      u64,
	message: string,
}

Xinclude_Load_Proc :: #type proc(
	ctx:       rawptr,
	base_uri:  string,
	href:      string,
	allocator: runtime.Allocator,
) -> (
	bytes:    []u8,   // owned by `allocator`
	resolved: string, // canonical/resolved URI for `xml:base` and cycle detection; owned by `allocator`
	status:   Xinclude_Load_Status,
)

Xinclude_Transcode_Proc :: #type proc(
	ctx:       rawptr,
	bytes:     []u8,
	encoding:  string,
	allocator: runtime.Allocator,
) -> (
	utf8_bytes: []u8, // owned by `allocator`
	ok:         bool,
)

// Callback for evaluating `xpointer(expr)` (XPath 1.0) against a parsed XML document.
// Returns matched Element/Root `tape.Node_Index`es owned by `allocator`.
Xinclude_Xpointer_Proc :: #type proc(
	ctx:       rawptr,
	doc:       ^tape.Document,
	expr:      string,
	allocator: runtime.Allocator,
) -> (
	nodes: []tape.Node_Index,
	ok:    bool,
)

Xinclude_Options :: struct {
	base_uri:      string,
	load:          Xinclude_Load_Proc,
	load_ctx:      rawptr,
	transcode:     Xinclude_Transcode_Proc,
	transcode_ctx: rawptr,
	xpointer:      Xinclude_Xpointer_Proc,
	xpointer_ctx:  rawptr,
	max_depth:     int,  // 0 => DEFAULT_XINCLUDE_MAX_DEPTH (16), clamped to MAX_XINCLUDE_DEPTH (128)
	max_includes:  int,  // 0 => DEFAULT_XINCLUDE_MAX_INCLUDES (256)
	max_bytes:     u64,  // 0 => DEFAULT_XINCLUDE_MAX_BYTES (64 MiB)
	no_xml_base:   bool, // when false (default), injects `xml:base="..."` on included XML elements
}

@(private = "file")
Xi_Active :: struct {
	uri:      string,
	xpointer: string,
}

@(private = "file")
Xi_Ns :: struct {
	depth:  int,
	prefix: string, // owned by `alloc`
	uri:    string, // owned by `alloc`
}

@(private = "file")
Xi_State :: struct {
	opts:         Xinclude_Options,
	max_depth:    int,
	max_includes: int,
	max_bytes:    u64,
	live_bytes:   u64,
	includes:     int,
	active:       [dynamic]Xi_Active,
	alloc:        runtime.Allocator,
}

@(private = "file")
Xi_Attr :: struct {
	name:  string,
	value: string, // decoded attribute value, owned by `alloc`
}

// Expands XInclude (`http://www.w3.org/2001/XInclude`) elements in `src`.
// When no XInclude elements are present, returns `(src, false, {})` with zero copies.
// When `changed` is true, caller owns `out` and frees it with `allocator`.
@(require_results)
expand_xinclude :: proc(
	src: []u8,
	opts: Xinclude_Options,
	allocator := context.allocator,
) -> (
	out: []u8,
	changed: bool,
	err: Xinclude_Error,
) {
	// Fast path: skip scanning when neither the XInclude URI nor char-ref-encoded `xmlns` appears.
	s := string(src)
	if !strings.contains(s, XINCLUDE_NAMESPACE) && !(strings.contains(s, "xmlns") && strings.contains(s, "&#")) {
		return src, false, {}
	}

	eff_depth := min(opts.max_depth, MAX_XINCLUDE_DEPTH) if opts.max_depth > 0 else DEFAULT_XINCLUDE_MAX_DEPTH
	st := Xi_State {
		opts         = opts,
		max_depth    = eff_depth,
		max_includes = opts.max_includes if opts.max_includes > 0 else DEFAULT_XINCLUDE_MAX_INCLUDES,
		max_bytes    = opts.max_bytes if opts.max_bytes > 0 else DEFAULT_XINCLUDE_MAX_BYTES,
		alloc        = allocator,
	}
	st.active.allocator = allocator
	defer delete(st.active)

	if _, aerr := append(&st.active, Xi_Active{uri = opts.base_uri, xpointer = ""}); aerr != nil {
		return nil, false, {kind = .Out_Of_Memory, message = "out of memory"}
	}

	return expand_doc(&st, src, src, opts.base_uri, 0)
}

@(private = "file")
xi_is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

@(private = "file")
xi_is_xml_char :: #force_inline proc "contextless" (r: rune) -> bool {
	return r == 0x9 || r == 0xA || r == 0xD || (r >= 0x20 && r <= 0xD7FF) || (r >= 0xE000 && r <= 0xFFFD) || (r >= 0x10000 && r <= 0x10FFFF)
}

@(private = "file")
xi_split_qname :: proc "contextless" (q: string) -> (prefix, local: string) {
	for i in 0 ..< len(q) {
		if q[i] == ':' {
			return q[:i], q[i + 1:]
		}
	}
	return "", q
}

@(private = "file")
xi_resolve_ns :: proc "contextless" (stack: []Xi_Ns, prefix: string) -> string {
	for i := len(stack) - 1; i >= 0; i -= 1 {
		if stack[i].prefix == prefix {
			return stack[i].uri
		}
	}
	return ""
}

@(private = "file")
xi_push_ns :: proc(stack: ^[dynamic]Xi_Ns, depth: int, prefix, uri: string, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	pc := ""
	if len(prefix) > 0 {
		pc = strings.clone(prefix, alloc) or_return
	}
	uc := ""
	if len(uri) > 0 {
		u, uerr := strings.clone(uri, alloc)
		if uerr != nil {
			delete(pc, alloc)
			return uerr
		}
		uc = u
	}
	if _, aerr := append(stack, Xi_Ns{depth = depth, prefix = pc, uri = uc}); aerr != nil {
		delete(pc, alloc)
		delete(uc, alloc)
		return aerr
	}
	return nil
}

@(private = "file")
xi_pop_ns_to :: proc(stack: ^[dynamic]Xi_Ns, mark: int, alloc: runtime.Allocator) {
	for len(stack^) > mark {
		e := pop(stack)
		delete(e.prefix, alloc)
		delete(e.uri, alloc)
	}
}

@(private = "file")
xi_destroy_ns :: proc(stack: ^[dynamic]Xi_Ns, alloc: runtime.Allocator) {
	xi_pop_ns_to(stack, 0, alloc)
	delete(stack^)
}

@(private = "file")
xi_parse_char_ref :: proc "contextless" (ent: string) -> (r: rune, ok: bool) {
	if len(ent) < 2 || ent[0] != '#' {
		return 0, false
	}
	cp := u32(0)
	if ent[1] == 'x' {
		if len(ent) < 3 { return 0, false }
		for i in 2 ..< len(ent) {
			c := ent[i]
			d: u32
			switch c {
			case '0' ..= '9': d = u32(c - '0')
			case 'a' ..= 'f': d = u32(c - 'a' + 10)
			case 'A' ..= 'F': d = u32(c - 'A' + 10)
			case:             return 0, false
			}
			cp = cp * 16 + d
			if cp > 0x10FFFF { return 0, false }
		}
	} else {
		for i in 1 ..< len(ent) {
			c := ent[i]
			if c < '0' || c > '9' { return 0, false }
			cp = cp * 10 + u32(c - '0')
			if cp > 0x10FFFF { return 0, false }
		}
	}
	r = rune(cp)
	return r, xi_is_xml_char(r)
}

@(private = "file")
xi_decode_attr_val :: proc(raw: string, alloc: runtime.Allocator) -> (s: string, err: runtime.Allocator_Error) {
	if strings.index_byte(raw, '&') < 0 {
		return strings.clone(raw, alloc)
	}
	b := strings.builder_make(alloc)
	i := 0
	for i < len(raw) {
		if raw[i] != '&' {
			start := i
			for i < len(raw) && raw[i] != '&' { i += 1 }
			if _, aerr := append(&b.buf, ..transmute([]u8)raw[start:i]); aerr != nil {
				strings.builder_destroy(&b)
				return "", aerr
			}
			continue
		}
		semi := strings.index_byte(raw[i:], ';')
		if semi < 0 {
			if _, aerr := append(&b.buf, raw[i]); aerr != nil {
				strings.builder_destroy(&b)
				return "", aerr
			}
			i += 1
			continue
		}
		ent := raw[i + 1 : i + semi]
		rep := ""
		switch ent {
		case "amp":  rep = "&"
		case "lt":   rep = "<"
		case "gt":   rep = ">"
		case "quot": rep = `"`
		case "apos": rep = "'"
		}
		if len(rep) > 0 {
			if _, aerr := append(&b.buf, ..transmute([]u8)rep); aerr != nil {
				strings.builder_destroy(&b)
				return "", aerr
			}
		} else if r, rok := xi_parse_char_ref(ent); rok {
			enc, w := utf8.encode_rune(r)
			if _, aerr := append(&b.buf, ..enc[:w]); aerr != nil {
				strings.builder_destroy(&b)
				return "", aerr
			}
		} else {
			if _, aerr := append(&b.buf, ..transmute([]u8)raw[i : i + semi + 1]); aerr != nil {
				strings.builder_destroy(&b)
				return "", aerr
			}
		}
		i += semi + 1
	}
	return strings.to_string(b), nil
}

// Parses an opening tag starting at `src[start]` (`<`).
// Returns tag name, attributes, whether self-closing (`/>`), and byte index immediately after `>`.
@(private = "file")
parse_open_tag :: proc(
	src: string,
	start: int,
	attrs_out: ^[dynamic]Xi_Attr,
	alloc: runtime.Allocator,
) -> (
	tag_name: string,
	self_close: bool,
	after: int,
	err: Xinclude_Error,
) {
	p := start + 1
	name_start := p
	for p < len(src) && !xi_is_ws(src[p]) && src[p] != '>' && src[p] != '/' {
		p += 1
	}
	if p == name_start || p >= len(src) {
		return "", false, 0, {kind = .Invalid_Syntax, at = u64(start), message = "malformed XML start tag"}
	}
	tag_name = src[name_start:p]

	for {
		for p < len(src) && xi_is_ws(src[p]) {
			p += 1
		}
		if p >= len(src) {
			return "", false, 0, {kind = .Invalid_Syntax, at = u64(start), message = "unterminated XML start tag"}
		}
		if src[p] == '>' {
			return tag_name, false, p + 1, {}
		}
		if src[p] == '/' && p + 1 < len(src) && src[p + 1] == '>' {
			return tag_name, true, p + 2, {}
		}
		an_start := p
		for p < len(src) && !xi_is_ws(src[p]) && src[p] != '=' && src[p] != '>' && src[p] != '/' {
			p += 1
		}
		if p == an_start {
			return "", false, 0, {kind = .Invalid_Syntax, at = u64(p), message = "empty XML attribute name"}
		}
		aname := src[an_start:p]
		for p < len(src) && xi_is_ws(src[p]) {
			p += 1
		}
		if p >= len(src) || src[p] != '=' {
			return "", false, 0, {kind = .Invalid_Syntax, at = u64(p), message = "expected '=' in XML attribute"}
		}
		p += 1
		for p < len(src) && xi_is_ws(src[p]) {
			p += 1
		}
		if p >= len(src) || (src[p] != '"' && src[p] != '\'') {
			return "", false, 0, {kind = .Invalid_Syntax, at = u64(p), message = "expected quoted XML attribute value"}
		}
		q := src[p]
		p += 1
		val_start := p
		for p < len(src) && src[p] != q {
			p += 1
		}
		if p >= len(src) {
			return "", false, 0, {kind = .Invalid_Syntax, at = u64(val_start), message = "unterminated XML attribute value"}
		}
		decoded, derr := xi_decode_attr_val(src[val_start:p], alloc)
		if derr != nil {
			return "", false, 0, {kind = .Out_Of_Memory, at = u64(val_start), message = "out of memory"}
		}
		if _, aerr := append(attrs_out, Xi_Attr{name = aname, value = decoded}); aerr != nil {
			delete(decoded, alloc)
			return "", false, 0, {kind = .Out_Of_Memory, at = u64(val_start), message = "out of memory"}
		}
		p += 1
	}
}

@(private = "file")
free_xi_attrs :: proc(attrs: ^[dynamic]Xi_Attr, alloc: runtime.Allocator) {
	for a in attrs^ {
		delete(a.value, alloc)
	}
	clear(attrs)
}

// Skips `<!--...-->`, `<?...?>`, `<![CDATA[...]]>`, or `<!DOCTYPE ...>` starting at `src[p]`.
@(private = "file")
skip_markup_special :: proc(src: string, p: int) -> (after: int, matched: bool, ok: bool) {
	if p + 1 >= len(src) || src[p] != '<' {
		return p, false, true
	}
	if src[p + 1] == '?' {
		idx := strings.index(src[p + 2:], "?>")
		if idx < 0 { return p, true, false }
		return p + 2 + idx + 2, true, true
	}
	if src[p + 1] != '!' {
		return p, false, true
	}
	if strings.has_prefix(src[p:], "<!--") {
		idx := strings.index(src[p + 4:], "-->")
		if idx < 0 { return p, true, false }
		return p + 4 + idx + 3, true, true
	}
	if strings.has_prefix(src[p:], "<![CDATA[") {
		idx := strings.index(src[p + 9:], "]]>")
		if idx < 0 { return p, true, false }
		return p + 9 + idx + 3, true, true
	}
	// DOCTYPE or other `<!...>` declaration (respecting quoted strings, comments/PIs, and `[...]` internal subset).
	q := p + 2
	in_bracket := false
	for q < len(src) {
		c := src[q]
		if c == '"' || c == '\'' {
			quote := c
			q += 1
			for q < len(src) && src[q] != quote { q += 1 }
			if q >= len(src) { return p, true, false }
			q += 1
			continue
		}
		if in_bracket && c == '<' {
			if strings.has_prefix(src[q:], "<!--") {
				idx := strings.index(src[q + 4:], "-->")
				if idx < 0 { return p, true, false }
				q += 4 + idx + 3
				continue
			}
			if q + 1 < len(src) && src[q + 1] == '?' {
				idx := strings.index(src[q + 2:], "?>")
				if idx < 0 { return p, true, false }
				q += 2 + idx + 2
				continue
			}
		}
		if c == '[' {
			in_bracket = true
		} else if c == ']' {
			in_bracket = false
		} else if c == '>' && !in_bracket {
			return q + 1, true, true
		}
		q += 1
	}
	return p, true, false
}

// Finds the matching close tag for an element whose opening tag ended at `body_start`,
// extracts the inner raw slice of any direct `<xi:fallback>...</xi:fallback>` child,
// and captures any `xmlns` bindings declared directly on `<xi:fallback>` into `fb_ns`.
@(private = "file")
scan_include_body :: proc(
	src: string,
	body_start: int,
	inc_tag_name: string,
	ns_stack: ^[dynamic]Xi_Ns,
	base_depth: int,
	fb_ns: ^[dynamic]Xi_Ns,
	alloc: runtime.Allocator,
) -> (
	after_close: int,
	has_fallback: bool,
	fallback_inner: string,
	err: Xinclude_Error,
) {
	p := body_start
	depth := 1
	fb_depth := -1
	fb_inner_start := 0
	fb_found := false

	attrs: [dynamic]Xi_Attr
	attrs.allocator = alloc
	defer {
		free_xi_attrs(&attrs, alloc)
		delete(attrs)
	}

	ns_mark := len(ns_stack^)
	defer xi_pop_ns_to(ns_stack, ns_mark, alloc)

	for p < len(src) {
		lt := strings.index_byte(src[p:], '<')
		if lt < 0 {
			return 0, false, "", {kind = .Invalid_Syntax, at = u64(body_start), message = "unclosed xi:include element"}
		}
		p += lt
		if next, special, sok := skip_markup_special(src, p); special {
			if !sok {
				return 0, false, "", {kind = .Invalid_Syntax, at = u64(p), message = "malformed markup inside xi:include"}
			}
			p = next
			continue
		}
		if p + 1 < len(src) && src[p + 1] == '/' {
			gt := strings.index_byte(src[p + 2:], '>')
			if gt < 0 {
				return 0, false, "", {kind = .Invalid_Syntax, at = u64(p), message = "unterminated closing tag"}
			}
			cname := strings.trim_space(src[p + 2 : p + 2 + gt])
			tag_end := p + 2 + gt + 1
			if depth == 1 {
				if cname != inc_tag_name {
					return 0, false, "", {kind = .Invalid_Syntax, at = u64(p), message = "mismatched closing tag for xi:include"}
				}
				return tag_end, fb_found, fallback_inner, {}
			}
			if fb_depth == depth {
				fallback_inner = src[fb_inner_start:p]
				fb_found = true
				fb_depth = -1
			}
			for len(ns_stack^) > ns_mark && ns_stack[len(ns_stack^) - 1].depth == base_depth + depth {
				xi_pop_ns_to(ns_stack, len(ns_stack^) - 1, alloc)
			}
			depth -= 1
			p = tag_end
			continue
		}

		free_xi_attrs(&attrs, alloc)
		tname, self_close, tag_end, terr := parse_open_tag(src, p, &attrs, alloc)
		if terr.kind != .None {
			return 0, false, "", terr
		}
		child_depth := base_depth + depth + 1
		tag_ns_mark := len(ns_stack^)
		for a in attrs {
			if a.name == "xmlns" {
				if aerr := xi_push_ns(ns_stack, child_depth, "", a.value, alloc); aerr != nil {
					return 0, false, "", {kind = .Out_Of_Memory, message = "out of memory"}
				}
			} else if len(a.name) > 6 && a.name[:6] == "xmlns:" {
				if aerr := xi_push_ns(ns_stack, child_depth, a.name[6:], a.value, alloc); aerr != nil {
					return 0, false, "", {kind = .Out_Of_Memory, message = "out of memory"}
				}
			}
		}
		tp, tl := xi_split_qname(tname)
		is_fb := depth == 1 && tl == "fallback" && xi_resolve_ns(ns_stack[:], tp) == XINCLUDE_NAMESPACE
		if self_close {
			if is_fb {
				if fb_found {
					return 0, false, "", {kind = .Invalid_Syntax, at = u64(p), message = "multiple xi:fallback elements inside xi:include"}
				}
				fb_found = true
				fallback_inner = ""
			}
			xi_pop_ns_to(ns_stack, tag_ns_mark, alloc)
		} else {
			depth += 1
			if is_fb {
				if fb_found || fb_depth >= 0 {
					return 0, false, "", {kind = .Invalid_Syntax, at = u64(p), message = "multiple xi:fallback elements inside xi:include"}
				}
				fb_depth = depth
				fb_inner_start = tag_end
				for ent in ns_stack[tag_ns_mark:] {
					if aerr := xi_push_ns(fb_ns, 0, ent.prefix, ent.uri, alloc); aerr != nil {
						return 0, false, "", {kind = .Out_Of_Memory, message = "out of memory"}
					}
				}
			}
		}
		p = tag_end
	}
	return 0, false, "", {kind = .Invalid_Syntax, at = u64(body_start), message = "unclosed xi:include element"}
}

@(private = "file")
release_live_bytes :: #force_inline proc "contextless" (st: ^Xi_State, n: int) {
	u := u64(n)
	st.live_bytes = st.live_bytes - u if st.live_bytes >= u else 0
}

@(private = "file")
append_bytes_checked :: proc(st: ^Xi_State, b: ^[dynamic]u8, data: []u8) -> Xinclude_Error {
	n := u64(len(data))
	if n == 0 {
		return {}
	}
	if u64(len(b^)) + n > st.max_bytes || st.live_bytes + n > st.max_bytes {
		return {kind = .Limit_Exceeded, message = "XInclude output exceeded max_bytes limit"}
	}
	if _, err := append(b, ..data); err != nil {
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	st.live_bytes += n
	return {}
}

@(private = "file")
append_escaped_xml :: proc(st: ^Xi_State, b: ^[dynamic]u8, data: []u8, attr: bool) -> Xinclude_Error {
	run := 0
	for i := 0; i < len(data); {
		c := data[i]
		if c >= 0x80 {
			r, w := utf8.decode_rune(data[i:])
			if (r == utf8.RUNE_ERROR && w <= 1) || !xi_is_xml_char(r) {
				return {kind = .Invalid_Syntax, message = "illegal UTF-8 or XML 1.0 character in XInclude content"}
			}
			i += w
			continue
		}
		rep := ""
		switch c {
		case '&':  rep = "&amp;"
		case '<':  rep = "&lt;"
		case '>':  if !attr { rep = "&gt;" }
		case '"':  if attr { rep = "&quot;" }
		case '\r': rep = "&#13;"
		case '\n': if attr { rep = "&#10;" }
		case '\t': if attr { rep = "&#9;" }
		case:
			if c < 0x20 {
				return {kind = .Invalid_Syntax, message = "illegal XML 1.0 control character in XInclude content"}
			}
		}
		if len(rep) == 0 {
			i += 1
			continue
		}
		if i > run {
			if e := append_bytes_checked(st, b, data[run:i]); e.kind != .None { return e }
		}
		if e := append_bytes_checked(st, b, transmute([]u8)rep); e.kind != .None { return e }
		i += 1
		run = i
	}
	if run < len(data) {
		return append_bytes_checked(st, b, data[run:])
	}
	return {}
}

// Strips leading XML declaration (`<?xml ...?>`) and `<!DOCTYPE ...>` (even after leading comments/PIs)
// from an included XML document, and optionally injects `xml:base="..."` and inherited `xmlns` bindings
// on its root element start tag.
@(private = "file")
prepare_xml_fragment :: proc(
	st: ^Xi_State,
	xml_bytes: []u8,
	resolved_uri: string,
	parent_uri: string,
	out: ^[dynamic]u8,
	extra_ns: []Xi_Ns = nil,
) -> Xinclude_Error {
	s := string(xml_bytes)
	p := 0
	if len(s) >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		p = 3
	}

	// Scan prolog up to first element start tag: strip `<?xml ...?>` and `<!DOCTYPE ...>`, preserve comments/PIs.
	for p < len(s) {
		ws_start := p
		for p < len(s) && xi_is_ws(s[p]) { p += 1 }
		if p >= len(s) {
			return append_bytes_checked(st, out, transmute([]u8)s[ws_start:])
		}
		if s[p] != '<' {
			p = ws_start
			break
		}
		if strings.has_prefix(s[p:], "<?xml") && p + 5 < len(s) && (xi_is_ws(s[p + 5]) || s[p + 5] == '?') {
			next, _, ok := skip_markup_special(s, p)
			if !ok { return {kind = .Invalid_Syntax, message = "malformed XML declaration in included resource"} }
			p = next
			continue
		}
		if strings.has_prefix(s[p:], "<!DOCTYPE") {
			next, _, ok := skip_markup_special(s, p)
			if !ok { return {kind = .Invalid_Syntax, message = "malformed DOCTYPE in included resource"} }
			p = next
			continue
		}
		if next, special, sok := skip_markup_special(s, p); special {
			if !sok { return {kind = .Invalid_Syntax, message = "malformed markup in included XML"} }
			if e := append_bytes_checked(st, out, transmute([]u8)s[ws_start:next]); e.kind != .None { return e }
			p = next
			continue
		}
		p = ws_start
		break
	}

	inject_base := !st.opts.no_xml_base && len(resolved_uri) > 0 && resolved_uri != parent_uri
	if !inject_base && len(extra_ns) == 0 {
		return append_bytes_checked(st, out, transmute([]u8)s[p:])
	}

	// Locate first element start tag to inject `xml:base="..."` and/or inherited `xmlns`.
	q := p
	for q < len(s) && xi_is_ws(s[q]) { q += 1 }
	if q >= len(s) || s[q] != '<' || (q + 1 < len(s) && (s[q + 1] == '/' || s[q + 1] == '!' || s[q + 1] == '?')) {
		return append_bytes_checked(st, out, transmute([]u8)s[p:])
	}

	attrs: [dynamic]Xi_Attr
	attrs.allocator = st.alloc
	defer {
		free_xi_attrs(&attrs, st.alloc)
		delete(attrs)
	}
	_, self_close, tag_end, terr := parse_open_tag(s, q, &attrs, st.alloc)
	if terr.kind != .None {
		return terr
	}

	has_base := false
	for a in attrs {
		if a.name == "xml:base" {
			has_base = true
			break
		}
	}
	need_base := inject_base && !has_base
	insert_pos := tag_end - 2 if self_close else tag_end - 1
	if e := append_bytes_checked(st, out, transmute([]u8)s[p:insert_pos]); e.kind != .None { return e }

	// Emit inherited `xmlns` bindings not already declared on this start tag.
	for ns in extra_ns {
		already := false
		for a in attrs {
			if (len(ns.prefix) == 0 && a.name == "xmlns") ||
			   (len(ns.prefix) > 0 && len(a.name) == 6 + len(ns.prefix) && a.name[:6] == "xmlns:" && a.name[6:] == ns.prefix) {
				already = true
				break
			}
		}
		if already { continue }
		if len(ns.prefix) == 0 {
			if e := append_bytes_checked(st, out, transmute([]u8)string(` xmlns="`)); e.kind != .None { return e }
		} else {
			if e := append_bytes_checked(st, out, transmute([]u8)string(` xmlns:`)); e.kind != .None { return e }
			if e := append_bytes_checked(st, out, transmute([]u8)ns.prefix); e.kind != .None { return e }
			if e := append_bytes_checked(st, out, transmute([]u8)string(`="`)); e.kind != .None { return e }
		}
		if e := append_escaped_xml(st, out, transmute([]u8)ns.uri, true); e.kind != .None { return e }
		if e := append_bytes_checked(st, out, transmute([]u8)string(`"`)); e.kind != .None { return e }
	}

	if need_base {
		if e := append_bytes_checked(st, out, transmute([]u8)string(` xml:base="`)); e.kind != .None { return e }
		if e := append_escaped_xml(st, out, transmute([]u8)resolved_uri, true); e.kind != .None { return e }
		if e := append_bytes_checked(st, out, transmute([]u8)string(`"`)); e.kind != .None { return e }
	}
	return append_bytes_checked(st, out, transmute([]u8)s[insert_pos:])
}

// Parses a strict positive 1-based child sequence index `[1-9][0-9]*` per W3C `element()` scheme.
@(private = "file")
parse_pos_child_index :: proc "contextless" (seg: string) -> (idx: int, ok: bool) {
	if len(seg) == 0 || seg[0] < '1' || seg[0] > '9' {
		return 0, false
	}
	v := 0
	for i in 0 ..< len(seg) {
		c := seg[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := int(c - '0')
		if v > (max(int) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, true
}

// Resolves a built-in W3C `element(...)` XPointer expression (e.g. `/1/2`, `myid`, `myid/2`) against `doc`.
@(private = "file")
resolve_element_scheme :: proc(doc: ^tape.Document, arg: string, alloc: runtime.Allocator) -> (node: tape.Node_Index, found: bool) {
	if len(arg) == 0 || len(doc.nodes) == 0 {
		return tape.NO_NODE, false
	}
	cur := tape.ROOT
	rest := arg

	if rest[0] != '/' {
		slash := strings.index_byte(rest, '/')
		id_str := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash:]
		target, ok := find_elem_by_id(doc, id_str, alloc)
		if !ok {
			return tape.NO_NODE, false
		}
		cur = target
	}

	for len(rest) > 0 {
		if rest[0] != '/' {
			return tape.NO_NODE, false
		}
		rest = rest[1:]
		slash := strings.index_byte(rest, '/')
		seg := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash:]
		idx, iok := parse_pos_child_index(seg)
		if !iok {
			return tape.NO_NODE, false
		}
		child, cok := nth_child_element(doc, cur, idx)
		if !cok {
			return tape.NO_NODE, false
		}
		cur = child
	}
	return cur, true
}

@(private = "file")
nth_child_element :: proc "contextless" (doc: ^tape.Document, parent: tape.Node_Index, want_1based: int) -> (tape.Node_Index, bool) {
	if doc.nodes[parent].kind != .Object {
		return tape.NO_NODE, false
	}
	cur := parent + 1
	end := tape.node_after(doc, parent)
	seen := 0
	for cur + 1 < end {
		kn := doc.nodes[cur]
		if kn.role != .Key {
			cur = tape.node_after(doc, cur)
			continue
		}
		val := cur + 1
		next := tape.node_after(doc, val)
		if kn.spelling & tape.SPELLING_TEXT_KEY == 0 {
			if doc.nodes[val].kind == .Array {
				ae := val + 1
				for ae < next {
					seen += 1
					if seen == want_1based {
						return ae, true
					}
					ae = tape.node_after(doc, ae)
				}
			} else {
				seen += 1
				if seen == want_1based {
					return val, true
				}
			}
		}
		cur = next
	}
	return tape.NO_NODE, false
}

@(private = "file")
find_elem_by_id :: proc(doc: ^tape.Document, want_id: string, alloc: runtime.Allocator) -> (tape.Node_Index, bool) {
	scratch_k: [dynamic]u8
	scratch_v: [dynamic]u8
	scratch_k.allocator = alloc
	scratch_v.allocator = alloc
	defer delete(scratch_k)
	defer delete(scratch_v)

	for i := tape.Node_Index(1); int(i) < len(doc.nodes); i += 1 {
		if doc.nodes[i].role != .Value {
			continue
		}
		for f in tape.facts_of(doc, i) {
			if f.kind != .Attribute {
				continue
			}
			kt, vt := tape.attribute(doc, f)
			aname, nst := tape.decode_text_into(doc, kt, &scratch_k)
			if nst != .Ok { continue }
			if aname == "xml:id" || aname == "id" {
				aval, vst := tape.decode_text_into(doc, vt, &scratch_v)
				if vst == .Ok && aval == want_id {
					return i, true
				}
			}
		}
	}
	return tape.NO_NODE, false
}

// Walks ancestors from `tape.ROOT` to `target` in O(path) time, finding `target`'s element tag name
// (even when `target` is inside a grouped repeated-element `.Array`) and effective inherited `xmlns` bindings.
@(private = "file")
find_node_tag_and_ns :: proc(
	doc: ^tape.Document,
	target: tape.Node_Index,
	tag_scratch: ^[dynamic]u8,
	inh_ns: ^[dynamic]Xi_Ns,
	alloc: runtime.Allocator,
) -> (tag_name: string, found: bool, err: Xinclude_Error) {
	if target == tape.ROOT || int(target) >= len(doc.nodes) {
		return "", false, {}
	}
	k_scratch: [dynamic]u8
	v_scratch: [dynamic]u8
	k_scratch.allocator = alloc
	v_scratch.allocator = alloc
	defer delete(k_scratch)
	defer delete(v_scratch)

	// Maintain active ancestor prefix -> URI list (most recent wins, empty URI unbinds).
	cur := tape.ROOT
	key_node := tape.NO_NODE
	for cur < target {
		cn := doc.nodes[cur]
		after := tape.node_after(doc, cur)
		if target >= after || (cn.kind != .Object && cn.kind != .Array) {
			break
		}
		if cn.kind == .Object && cur != tape.ROOT {
			for f in tape.facts_of(doc, cur) {
				if f.kind != .Attribute { continue }
				kt, vt := tape.attribute(doc, f)
				aname, nst := tape.decode_text_into(doc, kt, &k_scratch)
				if nst != .Ok { return "", false, {kind = .Out_Of_Memory, message = "out of memory"} }
				if aname != "xmlns" && !(len(aname) > 6 && aname[:6] == "xmlns:") { continue }
				aval, vst := tape.decode_text_into(doc, vt, &v_scratch)
				if vst != .Ok { return "", false, {kind = .Out_Of_Memory, message = "out of memory"} }
				pfx := "" if aname == "xmlns" else aname[6:]
				found_ns := -1
				for e, ei in inh_ns^ {
					if e.prefix == pfx { found_ns = ei; break }
				}
				if len(aval) == 0 {
					if found_ns >= 0 {
						delete(inh_ns[found_ns].prefix, alloc)
						delete(inh_ns[found_ns].uri, alloc)
						ordered_remove(inh_ns, found_ns)
					}
				} else if found_ns >= 0 {
					cl, cerr := strings.clone(aval, alloc)
					if cerr != nil { return "", false, {kind = .Out_Of_Memory, message = "out of memory"} }
					delete(inh_ns[found_ns].uri, alloc)
					inh_ns[found_ns].uri = cl
				} else if aerr := xi_push_ns(inh_ns, 0, pfx, aval, alloc); aerr != nil {
					return "", false, {kind = .Out_Of_Memory, message = "out of memory"}
				}
			}
		}
		// Step into the child containing `target` (Key/Value pairs in `.Object`, items in `.Array`).
		child := cur + 1
		matched := false
		for child < after {
			k := tape.NO_NODE
			val := child
			if cn.kind == .Object {
				if child + 1 >= after { break }
				if doc.nodes[child].role != .Key {
					child = tape.node_after(doc, child)
					continue
				}
				k, val = child, child + 1
			}
			val_after := tape.node_after(doc, val)
			if target >= val && target < val_after {
				if k != tape.NO_NODE { key_node = k }
				cur = val
				matched = true
				break
			}
			child = val_after
		}
		if !matched {
			return "", false, {}
		}
	}

	if key_node == tape.NO_NODE || cur != target {
		return "", false, {}
	}
	tname, tst := tape.decode_text_into(doc, key_node, tag_scratch)
	if tst != .Ok {
		return "", false, {kind = .Out_Of_Memory, message = "out of memory"}
	}
	return tname, true, {}
}

// Unescapes W3C XPointer Framework §3.2 `^(`, `^)`, `^^` circumflex escapes in scheme data.
@(private = "file")
unescape_xpointer_arg :: proc(raw: string, alloc: runtime.Allocator) -> (s: string, owned: bool, err: Xinclude_Error) {
	if strings.index_byte(raw, '^') < 0 {
		return raw, false, {}
	}
	b := strings.builder_make(alloc)
	i := 0
	for i < len(raw) {
		if raw[i] != '^' {
			start := i
			for i < len(raw) && raw[i] != '^' { i += 1 }
			if _, aerr := append(&b.buf, ..transmute([]u8)raw[start:i]); aerr != nil {
				strings.builder_destroy(&b)
				return "", false, {kind = .Out_Of_Memory, message = "out of memory"}
			}
			continue
		}
		if i + 1 >= len(raw) || (raw[i + 1] != '(' && raw[i + 1] != ')' && raw[i + 1] != '^') {
			strings.builder_destroy(&b)
			return "", false, {kind = .Invalid_Syntax, message = "invalid circumflex escape in xpointer scheme data"}
		}
		if _, aerr := append(&b.buf, raw[i + 1]); aerr != nil {
			strings.builder_destroy(&b)
			return "", false, {kind = .Out_Of_Memory, message = "out of memory"}
		}
		i += 2
	}
	return strings.to_string(b), true, {}
}

@(private = "file")
xinclude_build_opts :: proc "contextless" (st: ^Xi_State) -> tape.Options {
	rem_bytes := st.max_bytes - st.live_bytes if st.max_bytes > st.live_bytes else 1
	return {
		budget = {
			memory    = rem_bytes,
			expansion = rem_bytes,
			depth     = u32(min(st.max_depth * 64, int(tape.DEFAULT_DEPTH))),
		},
	}
}

@(private = "file")
xinclude_build_error :: proc "contextless" (berr: Error, limit_msg, syntax_msg: string) -> Xinclude_Error {
	#partial switch _ in berr {
	case tape.Exceeded:
		return {kind = .Limit_Exceeded, message = limit_msg}
	case runtime.Allocator_Error:
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	return {kind = .Invalid_Syntax, message = syntax_msg}
}

@(private = "file")
xinclude_write_error :: proc "contextless" (werr: Write_Error, syntax_msg: string) -> Xinclude_Error {
	if _, is_oom := werr.(runtime.Allocator_Error); is_oom {
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	return {kind = .Invalid_Syntax, message = syntax_msg}
}

// Evaluates an XPointer expression (`element(...)`, `xpointer(...)`, or shorthand NCName) over `xml_bytes`,
// writing the serialized matched element(s) into `out`.
@(private = "file")
extract_xpointer :: proc(
	st: ^Xi_State,
	xml_bytes: []u8,
	xptr: string,
	resolved_uri: string,
	parent_uri: string,
	out: ^[dynamic]u8,
) -> Xinclude_Error {
	doc, berr := build(xml_bytes, .Xml, xinclude_build_opts(st), st.alloc)
	if berr != nil {
		return xinclude_build_error(berr, "included XML for xpointer exceeded budget limit", "failed to parse included XML for xpointer")
	}
	defer destroy(&doc)

	selected: [dynamic]tape.Node_Index
	selected.allocator = st.alloc
	defer delete(selected)

	s := strings.trim_space(xptr)
	if len(s) == 0 {
		return {kind = .Invalid_Syntax, message = "empty xpointer attribute"}
	}

	if strings.index_byte(s, '(') < 0 {
		if node, ok := find_elem_by_id(&doc, s, st.alloc); ok {
			if _, aerr := append(&selected, node); aerr != nil {
				return {kind = .Out_Of_Memory, message = "out of memory"}
			}
		} else {
			return {kind = .Missing_Resource, message = "xpointer shorthand ID not found"}
		}
	} else {
		p := 0
		saw_unsupported := false
		for p < len(s) && len(selected) == 0 {
			for p < len(s) && xi_is_ws(s[p]) { p += 1 }
			if p >= len(s) { break }
			sc_start := p
			for p < len(s) && s[p] != '(' && !xi_is_ws(s[p]) { p += 1 }
			scheme := s[sc_start:p]
			for p < len(s) && xi_is_ws(s[p]) { p += 1 }
			if p >= len(s) || s[p] != '(' {
				return {kind = .Invalid_Syntax, message = "invalid xpointer scheme syntax"}
			}
			p += 1
			arg_start := p
			paren_depth := 1
			for p < len(s) && paren_depth > 0 {
				if s[p] == '^' && p + 1 < len(s) {
					p += 2
					continue
				}
				if s[p] == '(' {
					paren_depth += 1
				} else if s[p] == ')' {
					paren_depth -= 1
					if paren_depth == 0 { break }
				}
				p += 1
			}
			if paren_depth != 0 {
				return {kind = .Invalid_Syntax, message = "unterminated xpointer scheme argument"}
			}
			raw_arg := s[arg_start:p]
			p += 1

			arg, arg_owned, uerr := unescape_xpointer_arg(raw_arg, st.alloc)
			if uerr.kind != .None {
				return uerr
			}

			if scheme == "element" {
				if node, ok := resolve_element_scheme(&doc, arg, st.alloc); ok {
					if _, aerr := append(&selected, node); aerr != nil {
						if arg_owned { delete(arg, st.alloc) }
						return {kind = .Out_Of_Memory, message = "out of memory"}
					}
				}
			} else if scheme == "xpointer" {
				if st.opts.xpointer == nil {
					saw_unsupported = true
				} else {
					nodes, ok := st.opts.xpointer(st.opts.xpointer_ctx, &doc, arg, st.alloc)
					if ok && len(nodes) > 0 {
						_, aerr := append(&selected, ..nodes)
						delete(nodes, st.alloc)
						if aerr != nil {
							if arg_owned { delete(arg, st.alloc) }
							return {kind = .Out_Of_Memory, message = "out of memory"}
						}
					} else {
						delete(nodes, st.alloc)
					}
				}
			} else {
				saw_unsupported = true
			}
			if arg_owned { delete(arg, st.alloc) }
		}
		if len(selected) == 0 {
			if saw_unsupported {
				return {kind = .Unsupported, message = "unsupported xpointer scheme"}
			}
			return {kind = .Missing_Resource, message = "xpointer did not match any node"}
		}
	}

	scratch: [dynamic]u8
	scratch.allocator = st.alloc
	defer delete(scratch)

	inh_ns: [dynamic]Xi_Ns
	inh_ns.allocator = st.alloc
	defer xi_destroy_ns(&inh_ns, st.alloc)

	for node in selected {
		if node == tape.ROOT {
			frag, _, werr := write_materialized(&doc, st.alloc)
			if werr != nil {
				return xinclude_write_error(werr, "failed to serialize xpointer root")
			}
			ferr := prepare_xml_fragment(st, frag, resolved_uri, parent_uri, out)
			delete(frag, st.alloc)
			if ferr.kind != .None { return ferr }
			continue
		}
		xi_pop_ns_to(&inh_ns, 0, st.alloc)
		tag_name, found, ferr := find_node_tag_and_ns(&doc, node, &scratch, &inh_ns, st.alloc)
		if ferr.kind != .None { return ferr }
		if !found { continue }

		frag, werr := write_xpointer_element(&doc, node, tag_name, st.alloc)
		if werr != nil {
			return xinclude_write_error(werr, "failed to serialize xpointer element")
		}
		perr := prepare_xml_fragment(st, frag, resolved_uri, parent_uri, out, inh_ns[:])
		delete(frag, st.alloc)
		if perr.kind != .None { return perr }
	}
	return {}
}

@(private = "file")
xi_ascii_eq_ci :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

@(private = "file")
expand_fallback :: proc(
	st: ^Xi_State,
	fallback_inner: string,
	doc_src: []u8,
	base_uri: string,
	depth: int,
	ns_stack: ^[dynamic]Xi_Ns,
	fb_ns: []Xi_Ns,
	out_buf: ^[dynamic]u8,
) -> Xinclude_Error {
	ns_mark := len(ns_stack^)
	defer xi_pop_ns_to(ns_stack, ns_mark, st.alloc)
	for ent in fb_ns {
		if aerr := xi_push_ns(ns_stack, 0, ent.prefix, ent.uri, st.alloc); aerr != nil {
			return {kind = .Out_Of_Memory, message = "out of memory"}
		}
	}
	fb_out, fb_changed, fb_err := expand_doc(st, transmute([]u8)fallback_inner, doc_src, base_uri, depth + 1, ns_stack[:])
	if fb_err.kind != .None {
		return fb_err
	}
	aerr := append_bytes_checked(st, out_buf, fb_out)
	if fb_changed {
		release_live_bytes(st, len(fb_out))
		delete(fb_out, st.alloc)
	}
	return aerr
}

@(private = "file")
handle_xi_include :: proc(
	st: ^Xi_State,
	tag_start: int,
	attrs: []Xi_Attr,
	has_fallback: bool,
	fallback_inner: string,
	fb_ns: []Xi_Ns,
	doc_src: []u8,
	base_uri: string,
	depth: int,
	ns_stack: ^[dynamic]Xi_Ns,
	out_buf: ^[dynamic]u8,
) -> Xinclude_Error {
	href := ""
	parse_mode := "xml"
	encoding := ""
	xptr := ""
	for a in attrs {
		switch a.name {
		case "href":     href = a.value
		case "parse":    parse_mode = a.value
		case "encoding": encoding = a.value
		case "xpointer": xptr = a.value
		}
	}
	if parse_mode != "xml" && parse_mode != "text" {
		return {kind = .Invalid_Syntax, at = u64(tag_start), message = "invalid xi:include parse attribute (must be 'xml' or 'text')"}
	}
	if strings.index_byte(href, '#') >= 0 {
		return {kind = .Invalid_Syntax, at = u64(tag_start), message = "XInclude href must not contain a fragment identifier (#); use xpointer instead"}
	}

	// Enforce include count and nesting depth caps (NEVER fall back on limit/depth errors!).
	if st.includes >= st.max_includes {
		return {kind = .Limit_Exceeded, at = u64(tag_start), message = "XInclude max_includes limit exceeded"}
	}
	st.includes += 1
	if depth >= st.max_depth {
		return {kind = .Depth_Exceeded, at = u64(tag_start), message = "XInclude max_depth limit exceeded"}
	}

	// Load target resource (or self-include when `href == ""`).
	loaded_bytes: []u8
	loaded_owned := false
	resolved_uri := base_uri
	resolved_owned := false
	load_status := Xinclude_Load_Status.Ok

	defer {
		if loaded_owned { delete(loaded_bytes, st.alloc) }
		if resolved_owned { delete(resolved_uri, st.alloc) }
	}

	if len(href) == 0 {
		if parse_mode == "xml" && len(xptr) == 0 {
			return {kind = .Cycle, at = u64(tag_start), message = "XInclude self-inclusion without xpointer is a cycle"}
		}
		loaded_bytes = doc_src
	} else {
		if st.opts.load == nil {
			load_status = .Not_Found
		} else {
			lb, ru, lst := st.opts.load(st.opts.load_ctx, base_uri, href, st.alloc)
			loaded_bytes = lb
			loaded_owned = len(lb) > 0
			resolved_uri = ru if len(ru) > 0 else href
			resolved_owned = len(ru) > 0
			load_status = lst
		}
	}

	// Handle load status — CRITICAL: `.Forbidden` (security) NEVER triggers `<xi:fallback>`!
	if load_status != .Ok {
		switch load_status {
		case .Ok:
		case .Out_Of_Memory:
			return {kind = .Out_Of_Memory, at = u64(tag_start), message = "out of memory"}
		case .Forbidden:
			return {kind = .Security, at = u64(tag_start), message = "XInclude resource blocked by security policy"}
		case .Not_Found, .Io_Error:
			if has_fallback {
				return expand_fallback(st, fallback_inner, doc_src, base_uri, depth, ns_stack, fb_ns, out_buf)
			}
			return {kind = .Missing_Resource, at = u64(tag_start), message = "XInclude resource not found"}
		}
	}

	// Cycle detection on active `(resolved_uri, xpointer)` stack — NEVER falls back!
	if parse_mode == "xml" {
		for act in st.active {
			if act.uri == resolved_uri && (act.xpointer == xptr || len(xptr) == 0) {
				return {kind = .Cycle, at = u64(tag_start), message = "XInclude cycle detected"}
			}
		}
	}

	if parse_mode == "text" {
		text_bytes := loaded_bytes
		transcoded_owned := false
		defer if transcoded_owned { delete(text_bytes, st.alloc) }
		if len(encoding) > 0 && !xi_ascii_eq_ci(encoding, "utf-8") && !xi_ascii_eq_ci(encoding, "utf8") {
			if st.opts.transcode == nil {
				return {kind = .Unsupported, at = u64(tag_start), message = "XInclude non-UTF-8 encoding requires a transcode hook"}
			}
			tb, tok := st.opts.transcode(st.opts.transcode_ctx, loaded_bytes, encoding, st.alloc)
			if !tok {
				return {kind = .Invalid_Syntax, at = u64(tag_start), message = "XInclude text transcoding failed"}
			}
			text_bytes = tb
			transcoded_owned = true
		}
		return append_escaped_xml(st, out_buf, text_bytes, false)
	}

	// `parse="xml"` with intra-document `xpointer` (`href == ""`):
	// extract the target subresource BEFORE recursing on it so self-doc selection does not hit `.Cycle`.
	if len(href) == 0 {
		frag_buf: [dynamic]u8
		frag_buf.allocator = st.alloc
		defer {
			release_live_bytes(st, len(frag_buf))
			delete(frag_buf)
		}
		ferr := extract_xpointer(st, doc_src, xptr, base_uri, base_uri, &frag_buf)
		if ferr.kind == .Missing_Resource && has_fallback {
			return expand_fallback(st, fallback_inner, doc_src, base_uri, depth, ns_stack, fb_ns, out_buf)
		}
		if ferr.kind != .None {
			return ferr
		}
		if _, aerr := append(&st.active, Xi_Active{uri = base_uri, xpointer = xptr}); aerr != nil {
			return {kind = .Out_Of_Memory, message = "out of memory"}
		}
		sub_bytes, sub_changed, sub_err := expand_doc(st, frag_buf[:], doc_src, base_uri, depth + 1, nil)
		pop(&st.active)
		if sub_err.kind != .None {
			return sub_err
		}
		aerr := append_bytes_checked(st, out_buf, sub_bytes)
		if sub_changed {
			release_live_bytes(st, len(sub_bytes))
			delete(sub_bytes, st.alloc)
		}
		return aerr
	}

	// External `parse="xml"`.
	if _, aerr := append(&st.active, Xi_Active{uri = resolved_uri, xpointer = xptr}); aerr != nil {
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	sub_bytes, sub_changed, sub_err := expand_doc(st, loaded_bytes, loaded_bytes, resolved_uri, depth + 1)
	pop(&st.active)
	if sub_err.kind != .None {
		return sub_err
	}
	defer if sub_changed {
		release_live_bytes(st, len(sub_bytes))
		delete(sub_bytes, st.alloc)
	}

	ferr: Xinclude_Error
	if len(xptr) > 0 {
		ferr = extract_xpointer(st, sub_bytes, xptr, resolved_uri, base_uri, out_buf)
		if ferr.kind == .Missing_Resource && has_fallback {
			return expand_fallback(st, fallback_inner, doc_src, base_uri, depth, ns_stack, fb_ns, out_buf)
		}
	} else if prolog_doctype(sub_bytes) {
		// Materialize internal-subset DTD entity expansions and default attributes before DOCTYPE is stripped.
		doc, berr := build(sub_bytes, .Xml, xinclude_build_opts(st), st.alloc)
		if berr != nil {
			return xinclude_build_error(berr, "included XML exceeded budget limit", "failed to parse included XML")
		}
		defer destroy(&doc)
		frag, _, werr := write_materialized(&doc, st.alloc)
		if werr != nil {
			return xinclude_write_error(werr, "failed to serialize included XML")
		}
		ferr = prepare_xml_fragment(st, frag, resolved_uri, base_uri, out_buf)
		delete(frag, st.alloc)
	} else {
		ferr = prepare_xml_fragment(st, sub_bytes, resolved_uri, base_uri, out_buf)
	}
	return ferr
}

@(private = "file")
expand_doc :: proc(
	st: ^Xi_State,
	src: []u8,
	doc_src: []u8,
	base_uri: string,
	depth: int,
	inherited_ns: []Xi_Ns = nil,
) -> (
	out: []u8,
	changed: bool,
	err: Xinclude_Error,
) {
	s := string(src)
	out_buf: [dynamic]u8
	out_buf.allocator = st.alloc
	defer if err.kind != .None || !changed {
		release_live_bytes(st, len(out_buf))
		delete(out_buf)
	}

	ns_stack: [dynamic]Xi_Ns
	ns_stack.allocator = st.alloc
	defer xi_destroy_ns(&ns_stack, st.alloc)
	for ns in inherited_ns {
		if aerr := xi_push_ns(&ns_stack, 0, ns.prefix, ns.uri, st.alloc); aerr != nil {
			return nil, false, {kind = .Out_Of_Memory, message = "out of memory"}
		}
	}

	attrs: [dynamic]Xi_Attr
	attrs.allocator = st.alloc
	defer {
		free_xi_attrs(&attrs, st.alloc)
		delete(attrs)
	}

	fb_ns: [dynamic]Xi_Ns
	fb_ns.allocator = st.alloc
	defer xi_destroy_ns(&fb_ns, st.alloc)

	elem_depth := 0
	last_copied := 0
	p := 0

	for p < len(s) {
		lt := strings.index_byte(s[p:], '<')
		if lt < 0 {
			break
		}
		p += lt
		if next, special, sok := skip_markup_special(s, p); special {
			if !sok {
				return nil, false, {kind = .Invalid_Syntax, at = u64(p), message = "malformed XML markup"}
			}
			p = next
			continue
		}
		if p + 1 < len(s) && s[p + 1] == '/' {
			gt := strings.index_byte(s[p + 2:], '>')
			if gt < 0 {
				return nil, false, {kind = .Invalid_Syntax, at = u64(p), message = "unterminated closing tag"}
			}
			if elem_depth > 0 {
				for len(ns_stack) > 0 && ns_stack[len(ns_stack) - 1].depth == elem_depth {
					xi_pop_ns_to(&ns_stack, len(ns_stack) - 1, st.alloc)
				}
				elem_depth -= 1
			}
			p = p + 2 + gt + 1
			continue
		}

		free_xi_attrs(&attrs, st.alloc)
		tag_start := p
		tname, self_close, tag_end, terr := parse_open_tag(s, p, &attrs, st.alloc)
		if terr.kind != .None {
			return nil, false, terr
		}
		next_depth := elem_depth + 1
		ns_mark := len(ns_stack)
		for a in attrs {
			if a.name == "xmlns" {
				if aerr := xi_push_ns(&ns_stack, next_depth, "", a.value, st.alloc); aerr != nil {
					return nil, false, {kind = .Out_Of_Memory, message = "out of memory"}
				}
			} else if len(a.name) > 6 && a.name[:6] == "xmlns:" {
				if aerr := xi_push_ns(&ns_stack, next_depth, a.name[6:], a.value, st.alloc); aerr != nil {
					return nil, false, {kind = .Out_Of_Memory, message = "out of memory"}
				}
			}
		}

		tp, tl := xi_split_qname(tname)
		is_xi_include := tl == "include" && xi_resolve_ns(ns_stack[:], tp) == XINCLUDE_NAMESPACE

		if !is_xi_include {
			if self_close {
				xi_pop_ns_to(&ns_stack, ns_mark, st.alloc)
			} else {
				elem_depth = next_depth
			}
			p = tag_end
			continue
		}

		// Found `<xi:include ...>`!
		changed = true
		if aerr := append_bytes_checked(st, &out_buf, transmute([]u8)s[last_copied:tag_start]); aerr.kind != .None {
			return nil, false, aerr
		}

		after_inc := tag_end
		has_fallback := false
		fallback_inner := ""
		xi_pop_ns_to(&fb_ns, 0, st.alloc)
		if !self_close {
			ac, hfb, fbi, serr := scan_include_body(s, tag_end, tname, &ns_stack, elem_depth, &fb_ns, st.alloc)
			if serr.kind != .None {
				return nil, false, serr
			}
			after_inc = ac
			has_fallback = hfb
			fallback_inner = fbi
		}

		if herr := handle_xi_include(st, tag_start, attrs[:], has_fallback, fallback_inner, fb_ns[:], doc_src, base_uri, depth, &ns_stack, &out_buf); herr.kind != .None {
			return nil, false, herr
		}

		xi_pop_ns_to(&ns_stack, ns_mark, st.alloc)
		last_copied = after_inc
		p = after_inc
	}

	if !changed {
		return src, false, {}
	}
	if aerr := append_bytes_checked(st, &out_buf, transmute([]u8)s[last_copied:]); aerr.kind != .None {
		return nil, false, aerr
	}
	// Return an exact-sized slice so caller's `delete(out, allocator)` matches allocation size.
	exact, eerr := make([]u8, len(out_buf), st.alloc)
	if eerr != nil {
		return nil, false, {kind = .Out_Of_Memory, message = "out of memory"}
	}
	copy(exact, out_buf[:])
	delete(out_buf)
	return exact, true, {}
}
