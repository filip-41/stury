package xml

import "base:runtime"
import "core:strings"
import base_enc "stury:lib/base/encoding"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Pure, dependency-injected W3C XInclude 1.0 expansion pass (`expand_xinclude`).
// Zero `core:os`, zero `context.temp_allocator`, zero mutable globals, freestanding Wasm safe.

@(private = "file")
XINCLUDE_NAMESPACE :: "http://www.w3.org/2001/XInclude"

DEFAULT_XINCLUDE_MAX_DEPTH    :: 16
@(private = "file")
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

// Maps a half-open byte range `[out_lo, out_hi)` in expanded XInclude output back to
// a 1-based line and column in `file`. `included` is false for bytes from the root input.
Xinclude_Span :: struct {
	out_lo:   u64,
	out_hi:   u64,
	src_line: u64,
	src_col:  u64,
	file:     string,
	included: bool,
}

// Frees all owned `file` strings and the backing array of `m`.
destroy_xinclude_source_map :: proc(m: ^[dynamic]Xinclude_Span, allocator := context.allocator) {
	if m == nil { return }
	alloc := m.allocator if m.allocator.procedure != nil else allocator
	for sp in m^ {
		if len(sp.file) > 0 {
			delete(sp.file, alloc)
		}
	}
	delete(m^)
	m^ = {}
}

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
	source_map:    ^[dynamic]Xinclude_Span, // optional output byte-to-source provenance map (populated only when changed)
}

@(private = "file")
Xi_Active :: struct {
	uri:      string,
	xpointer: string,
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

	if opts.source_map != nil && opts.source_map.allocator.procedure == nil {
		opts.source_map.allocator = allocator
	}
	res_out, res_changed, res_err := expand_doc(&st, src, src, opts.base_uri, 0, nil, false, opts.source_map)
	if (!res_changed || res_err.kind != .None) && opts.source_map != nil {
		destroy_xinclude_source_map(opts.source_map, allocator)
	}
	return res_out, res_changed, res_err
}

@(private = "file")
xi_advance_line_col :: proc "contextless" (s: []u8, line, col: ^u64) {
	last_nl := -1
	for b, i in s {
		if b == '\n' {
			line^ += 1
			last_nl = i
		}
	}
	if last_nl >= 0 {
		col^ = u64(len(s) - last_nl)
	} else {
		col^ += u64(len(s))
	}
}

@(private = "file")
xi_emit_span :: proc(
	smap: ^[dynamic]Xinclude_Span,
	out_lo, out_hi: u64,
	src_line, src_col: u64,
	file: string,
	included: bool,
) -> Xinclude_Error {
	if smap == nil || out_hi <= out_lo {
		return {}
	}
	// Coalesce contiguous spans from the exact same source run.
	if len(smap^) > 0 {
		prev := &smap^[len(smap^) - 1]
		if prev.out_hi == out_lo && prev.included == included && prev.file == file && src_line == prev.src_line && src_col == prev.src_col {
			prev.out_hi = out_hi
			return {}
		}
	}
	fclone := ""
	if len(file) > 0 {
		fc, ferr := strings.clone(file, smap.allocator)
		if ferr != nil {
			return {kind = .Out_Of_Memory, message = "out of memory"}
		}
		fclone = fc
	}
	if _, aerr := append(smap, Xinclude_Span{
		out_lo   = out_lo,
		out_hi   = out_hi,
		src_line = src_line,
		src_col  = src_col,
		file     = fclone,
		included = included,
	}); aerr != nil {
		if len(fclone) > 0 { delete(fclone, smap.allocator) }
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	return {}
}

@(private = "file")
xi_emit_remapped_spans :: proc(
	dst: ^[dynamic]Xinclude_Span,
	sub_src: []u8,
	sub_spans: []Xinclude_Span,
	src_lo, src_hi, dst_lo: u64,
	fallback_file: string,
	fallback_included: bool,
) -> Xinclude_Error {
	if dst == nil || src_hi <= src_lo {
		return {}
	}
	if len(sub_spans) == 0 {
		line, col := u64(1), u64(1)
		end := min(src_lo, u64(len(sub_src)))
		xi_advance_line_col(sub_src[:end], &line, &col)
		return xi_emit_span(dst, dst_lo, dst_lo + (src_hi - src_lo), line, col, fallback_file, fallback_included)
	}
	for sp in sub_spans {
		lo := max(sp.out_lo, src_lo)
		hi := min(sp.out_hi, src_hi)
		if hi <= lo {
			continue
		}
		line, col := sp.src_line, sp.src_col
		if lo > sp.out_lo && lo <= u64(len(sub_src)) {
			xi_advance_line_col(sub_src[sp.out_lo:lo], &line, &col)
		}
		if e := xi_emit_span(dst, dst_lo + (lo - src_lo), dst_lo + (hi - src_lo), line, col, sp.file, sp.included); e.kind != .None {
			return e
		}
	}
	return {}
}

@(private = "file")
xi_is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return kernel.is_ws(c)
}

@(private = "file")
xi_decode_attr_val :: proc(raw: string, alloc: runtime.Allocator) -> (s: string, err: runtime.Allocator_Error) {
	if len(raw) == 0 {
		return "", nil
	}
	buf := make([]u8, len(raw), alloc) or_return
	decoded, ok := attribute_text(transmute([]u8)raw, buf)
	if !ok {
		copy(buf, raw)
		return string(buf), nil
	}
	if len(decoded) < len(buf) {
		defer delete(buf, alloc)
		trimmed := make([]u8, len(decoded), alloc) or_return
		copy(trimmed, decoded)
		return string(trimmed), nil
	}
	return decoded, nil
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
		return "", false, 0, {kind = .Invalid_Syntax, message = "malformed XML start tag"}
	}
	tag_name = src[name_start:p]

	for {
		for p < len(src) && xi_is_ws(src[p]) {
			p += 1
		}
		if p >= len(src) {
			return "", false, 0, {kind = .Invalid_Syntax, message = "unterminated XML start tag"}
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
			return "", false, 0, {kind = .Invalid_Syntax, message = "empty XML attribute name"}
		}
		aname := src[an_start:p]
		for p < len(src) && xi_is_ws(src[p]) {
			p += 1
		}
		if p >= len(src) || src[p] != '=' {
			return "", false, 0, {kind = .Invalid_Syntax, message = "expected '=' in XML attribute"}
		}
		p += 1
		for p < len(src) && xi_is_ws(src[p]) {
			p += 1
		}
		if p >= len(src) || (src[p] != '"' && src[p] != '\'') {
			return "", false, 0, {kind = .Invalid_Syntax, message = "expected quoted XML attribute value"}
		}
		q := src[p]
		p += 1
		val_start := p
		for p < len(src) && src[p] != q {
			p += 1
		}
		if p >= len(src) {
			return "", false, 0, {kind = .Invalid_Syntax, message = "unterminated XML attribute value"}
		}
		decoded, derr := xi_decode_attr_val(src[val_start:p], alloc)
		if derr != nil {
			return "", false, 0, {kind = .Out_Of_Memory, message = "out of memory"}
		}
		if _, aerr := append(attrs_out, Xi_Attr{name = aname, value = decoded}); aerr != nil {
			delete(decoded, alloc)
			return "", false, 0, {kind = .Out_Of_Memory, message = "out of memory"}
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

@(private = "file")
Xi_Tag_Event :: enum u8 {
	Eof,
	Close,
	Open,
}

// Advances `p` to the next XML start or end tag (skipping comments/PIs/CDATA/DOCTYPE),
// parsing attributes and pushing `xmlns` bindings at `open_depth` on start tags.
@(private = "file")
xi_next_tag :: proc(
	src: string,
	p: ^int,
	attrs: ^[dynamic]Xi_Attr,
	ns_stack: ^Xml_Ns_Stack,
	open_depth: int,
	alloc: runtime.Allocator,
) -> (
	ev: Xi_Tag_Event,
	tag_start: int,
	name: string,
	self_close: bool,
	ns_mark: int,
	err: Xinclude_Error,
) {
	for p^ < len(src) {
		lt := strings.index_byte(src[p^:], '<')
		if lt < 0 {
			p^ = len(src)
			return .Eof, 0, "", false, 0, {}
		}
		p^ += lt
		if next, special, sok := skip_markup_special(src, p^); special {
			if !sok {
				return .Eof, 0, "", false, 0, {kind = .Invalid_Syntax, message = "malformed XML markup"}
			}
			p^ = next
			continue
		}
		tag_start = p^
		if p^ + 1 < len(src) && src[p^ + 1] == '/' {
			gt := strings.index_byte(src[p^ + 2:], '>')
			if gt < 0 {
				return .Eof, 0, "", false, 0, {kind = .Invalid_Syntax, message = "unterminated closing tag"}
			}
			name = strings.trim_space(src[p^ + 2 : p^ + 2 + gt])
			p^ = p^ + 2 + gt + 1
			return .Close, tag_start, name, false, 0, {}
		}
		free_xi_attrs(attrs, alloc)
		tname, sc, tag_end, terr := parse_open_tag(src, tag_start, attrs, alloc)
		if terr.kind != .None {
			return .Eof, 0, "", false, 0, terr
		}
		ns_mark = ns_stack_mark(ns_stack)
		for a in attrs^ {
			if pfx, pok := tape.xmlns_prefix(a.name); pok {
				if aerr := ns_stack_push(ns_stack, pfx, a.value, open_depth); aerr != nil {
					ns_stack_pop_to(ns_stack, ns_mark)
					return .Eof, 0, "", false, 0, {kind = .Out_Of_Memory, message = "out of memory"}
				}
			}
		}
		p^ = tag_end
		return .Open, tag_start, tname, sc, ns_mark, {}
	}
	return .Eof, 0, "", false, 0, {}
}

// Finds the matching close tag for an element whose opening tag ended at `body_start`,
// extracts the inner raw slice of any direct `<xi:fallback>...</xi:fallback>` child,
// and captures any `xmlns` bindings declared directly on `<xi:fallback>` into `fb_ns`.
@(private = "file")
scan_include_body :: proc(
	src: string,
	body_start: int,
	inc_tag_name: string,
	ns_stack: ^Xml_Ns_Stack,
	base_depth: int,
	fb_ns: ^Xml_Ns_Stack,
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

	ns_mark := ns_stack_mark(ns_stack)
	defer ns_stack_pop_to(ns_stack, ns_mark)

	for {
		ev, tag_start, tname, self_close, tag_ns_mark, terr := xi_next_tag(src, &p, &attrs, ns_stack, base_depth + depth + 1, alloc)
		if terr.kind != .None { return 0, false, "", terr }
		switch ev {
		case .Eof:
			return 0, false, "", {kind = .Invalid_Syntax, message = "unclosed xi:include element"}
		case .Close:
			if depth == 1 {
				if tname != inc_tag_name {
					return 0, false, "", {kind = .Invalid_Syntax, message = "mismatched closing tag for xi:include"}
				}
				return p, fb_found, fallback_inner, {}
			}
			if fb_depth == depth {
				fallback_inner = src[fb_inner_start:tag_start]
				fb_found = true
				fb_depth = -1
			}
			ns_stack_pop_depth(ns_stack, base_depth + depth, ns_mark)
			depth -= 1
		case .Open:
			tp, tl := tape.split_qname(tname)
			uri, _ := ns_stack_resolve(ns_stack.entries[:], tp)
			is_fb := depth == 1 && tl == "fallback" && uri == XINCLUDE_NAMESPACE
			if self_close {
				if is_fb {
					if fb_found {
						return 0, false, "", {kind = .Invalid_Syntax, message = "multiple xi:fallback elements inside xi:include"}
					}
					fb_found = true
					fallback_inner = ""
				}
				ns_stack_pop_to(ns_stack, tag_ns_mark)
			} else {
				depth += 1
				if is_fb {
					if fb_found || fb_depth >= 0 {
						return 0, false, "", {kind = .Invalid_Syntax, message = "multiple xi:fallback elements inside xi:include"}
					}
					fb_depth = depth
					fb_inner_start = p
					for ent in ns_stack.entries[tag_ns_mark:] {
						if aerr := ns_stack_push(fb_ns, ent.prefix, ent.uri); aerr != nil {
							return 0, false, "", {kind = .Out_Of_Memory, message = "out of memory"}
						}
					}
				}
			}
		}
	}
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
	if len(data) == 0 {
		return {}
	}
	if u64(len(data)) > st.max_bytes {
		return {kind = .Limit_Exceeded, message = "XInclude output exceeded max_bytes limit"}
	}
	wo: ops_write.Out
	if oerr := ops_write.out_start(&wo, st.alloc, {}, len(data)); oerr != nil {
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	defer ops_write.out_drop(&wo)
	if !put_xml_escaped(&wo, string(data), attr, '"' if attr else 0, false) {
		return {kind = .Invalid_Syntax, message = "illegal UTF-8 or XML 1.0 character in XInclude content"}
	}
	if wo.err != nil {
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	return append_bytes_checked(st, b, wo.buf[:wo.cursor])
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
	extra_ns: []Xml_Ns_Entry = nil,
	sub_spans: []Xinclude_Span = nil,
	out_map: ^[dynamic]Xinclude_Span = nil,
) -> Xinclude_Error {
	s := string(xml_bytes)
	p := 0
	if spell.bom_length(transmute([]u8)s) > 0 {
		p = 3
	}

	// Scan prolog up to first element start tag: strip `<?xml ...?>` and `<!DOCTYPE ...>`, preserve comments/PIs.
	for p < len(s) {
		ws_start := p
		for p < len(s) && xi_is_ws(s[p]) { p += 1 }
		if p >= len(s) {
			dst_lo := u64(len(out^))
			if e := append_bytes_checked(st, out, transmute([]u8)s[ws_start:]); e.kind != .None { return e }
			return xi_emit_remapped_spans(out_map, xml_bytes, sub_spans, u64(ws_start), u64(len(s)), dst_lo, resolved_uri, true)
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
			dst_lo := u64(len(out^))
			if e := append_bytes_checked(st, out, transmute([]u8)s[ws_start:next]); e.kind != .None { return e }
			if e := xi_emit_remapped_spans(out_map, xml_bytes, sub_spans, u64(ws_start), u64(next), dst_lo, resolved_uri, true); e.kind != .None { return e }
			p = next
			continue
		}
		p = ws_start
		break
	}

	inject_base := !st.opts.no_xml_base && len(resolved_uri) > 0 && resolved_uri != parent_uri
	if !inject_base && len(extra_ns) == 0 {
		dst_lo := u64(len(out^))
		if e := append_bytes_checked(st, out, transmute([]u8)s[p:]); e.kind != .None { return e }
		return xi_emit_remapped_spans(out_map, xml_bytes, sub_spans, u64(p), u64(len(s)), dst_lo, resolved_uri, true)
	}

	// Locate first element start tag to inject `xml:base="..."` and/or inherited `xmlns`.
	q := p
	for q < len(s) && xi_is_ws(s[q]) { q += 1 }
	if q >= len(s) || s[q] != '<' || (q + 1 < len(s) && (s[q + 1] == '/' || s[q + 1] == '!' || s[q + 1] == '?')) {
		dst_lo := u64(len(out^))
		if e := append_bytes_checked(st, out, transmute([]u8)s[p:]); e.kind != .None { return e }
		return xi_emit_remapped_spans(out_map, xml_bytes, sub_spans, u64(p), u64(len(s)), dst_lo, resolved_uri, true)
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
	pre_dst_lo := u64(len(out^))
	if e := append_bytes_checked(st, out, transmute([]u8)s[p:insert_pos]); e.kind != .None { return e }
	if e := xi_emit_remapped_spans(out_map, xml_bytes, sub_spans, u64(p), u64(insert_pos), pre_dst_lo, resolved_uri, true); e.kind != .None { return e }

	// Emit inherited `xmlns` bindings not already declared on this start tag.
	for ns in extra_ns {
		already := false
		for a in attrs {
			if pfx, ok := tape.xmlns_prefix(a.name); ok && pfx == ns.prefix {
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
	post_dst_lo := u64(len(out^))
	if e := append_bytes_checked(st, out, transmute([]u8)s[insert_pos:]); e.kind != .None { return e }
	return xi_emit_remapped_spans(out_map, xml_bytes, sub_spans, u64(insert_pos), u64(len(s)), post_dst_lo, resolved_uri, true)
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

// Upserts `prefix -> uri` in a flat active-namespace list (`prepare_xml_fragment` emits `extra_ns`
// verbatim as start-tag attributes, so an empty URI must remove rather than shadow).
@(private = "file")
inh_ns_set :: proc(s: ^Xml_Ns_Stack, prefix, uri: string) -> runtime.Allocator_Error {
	alloc := s.entries.allocator
	idx := -1
	for e, i in s.entries {
		if e.prefix == prefix {
			idx = i
			break
		}
	}
	if len(uri) == 0 {
		if idx >= 0 {
			delete(s.entries[idx].prefix, alloc)
			delete(s.entries[idx].uri, alloc)
			ordered_remove(&s.entries, idx)
		}
		return nil
	}
	if idx >= 0 {
		cl := strings.clone(uri, alloc) or_return
		delete(s.entries[idx].uri, alloc)
		s.entries[idx].uri = cl
		return nil
	}
	return ns_stack_push(s, prefix, uri)
}

// Walks ancestors from `tape.ROOT` to `target` in O(path) time, finding `target`'s element tag name
// (even when `target` is inside a grouped repeated-element `.Array`) and effective inherited `xmlns` bindings.
@(private = "file")
find_node_tag_and_ns :: proc(
	doc: ^tape.Document,
	target: tape.Node_Index,
	tag_scratch: ^[dynamic]u8,
	inh_ns: ^Xml_Ns_Stack,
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
				if nst == .Out_Of_Memory { return "", false, {kind = .Out_Of_Memory, message = "out of memory"} }
				if nst != .Ok { return "", false, {kind = .Invalid_Syntax, message = "invalid attribute name"} }
				pfx, pok := tape.xmlns_prefix(aname)
				if !pok { continue }
				aval, vst := tape.decode_text_into(doc, vt, &v_scratch)
				if vst == .Out_Of_Memory { return "", false, {kind = .Out_Of_Memory, message = "out of memory"} }
				if vst != .Ok { return "", false, {kind = .Invalid_Syntax, message = "invalid attribute value"} }
				if aerr := inh_ns_set(inh_ns, pfx, aval); aerr != nil {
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
xinclude_build_error :: proc "contextless" (berr: tape.Error, limit_msg, syntax_msg: string) -> Xinclude_Error {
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
	out_map: ^[dynamic]Xinclude_Span = nil,
) -> Xinclude_Error {
	doc, berr := build(xml_bytes, .Xml, xinclude_build_opts(st), st.alloc)
	if berr != nil {
		return xinclude_build_error(berr, "included XML for xpointer exceeded budget limit", "failed to parse included XML for xpointer")
	}
	defer tape.destroy(&doc)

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

	inh_ns: Xml_Ns_Stack
	ns_stack_init(&inh_ns, st.alloc)
	defer ns_stack_destroy(&inh_ns)

	for node in selected {
		if node == tape.ROOT {
			frag, _, werr := write_materialized(&doc, st.alloc)
			if werr != nil {
				return xinclude_write_error(werr, "failed to serialize xpointer root")
			}
			dst_lo := u64(len(out^))
			ferr := prepare_xml_fragment(st, frag, resolved_uri, parent_uri, out)
			if ferr.kind == .None && out_map != nil {
				ferr = xi_emit_span(out_map, dst_lo, u64(len(out^)), 1, 1, resolved_uri, true)
			}
			delete(frag, st.alloc)
			if ferr.kind != .None { return ferr }
			continue
		}
		ns_stack_pop_to(&inh_ns, 0)
		tag_name, found, ferr := find_node_tag_and_ns(&doc, node, &scratch, &inh_ns, st.alloc)
		if ferr.kind != .None { return ferr }
		if !found { continue }

		frag, werr := write_xpointer_element(&doc, node, tag_name, st.alloc)
		if werr != nil {
			return xinclude_write_error(werr, "failed to serialize xpointer element")
		}
		dst_lo := u64(len(out^))
		perr := prepare_xml_fragment(st, frag, resolved_uri, parent_uri, out, inh_ns.entries[:])
		if perr.kind == .None && out_map != nil {
			perr = xi_emit_span(out_map, dst_lo, u64(len(out^)), 1, 1, resolved_uri, true)
		}
		delete(frag, st.alloc)
		if perr.kind != .None { return perr }
	}
	return {}
}

@(private = "file")
expand_fallback :: proc(
	st: ^Xi_State,
	fallback_inner: string,
	doc_src: []u8,
	base_uri: string,
	depth: int,
	ns_stack: ^Xml_Ns_Stack,
	fb_ns: []Xml_Ns_Entry,
	out_buf: ^[dynamic]u8,
	is_included: bool,
	out_map: ^[dynamic]Xinclude_Span,
) -> Xinclude_Error {
	ns_mark := ns_stack_mark(ns_stack)
	defer ns_stack_pop_to(ns_stack, ns_mark)
	for ent in fb_ns {
		if aerr := ns_stack_push(ns_stack, ent.prefix, ent.uri); aerr != nil {
			return {kind = .Out_Of_Memory, message = "out of memory"}
		}
	}
	fb_map: [dynamic]Xinclude_Span
	if out_map != nil { fb_map.allocator = out_map.allocator }
	defer if out_map != nil { destroy_xinclude_source_map(&fb_map, out_map.allocator) }
	fb_out, fb_changed, fb_err := expand_doc(st, transmute([]u8)fallback_inner, doc_src, base_uri, depth + 1, ns_stack.entries[:], is_included, &fb_map if out_map != nil else nil)
	if fb_err.kind != .None {
		return fb_err
	}
	dst_lo := u64(len(out_buf^))
	aerr := append_bytes_checked(st, out_buf, fb_out)
	if aerr.kind == .None && out_map != nil {
		aerr = xi_emit_remapped_spans(out_map, fb_out, fb_map[:], 0, u64(len(fb_out)), dst_lo, base_uri, is_included)
	}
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
	fb_ns: []Xml_Ns_Entry,
	doc_src: []u8,
	base_uri: string,
	depth: int,
	ns_stack: ^Xml_Ns_Stack,
	out_buf: ^[dynamic]u8,
	is_included: bool,
	out_map: ^[dynamic]Xinclude_Span,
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
		return {kind = .Invalid_Syntax, message = "invalid xi:include parse attribute (must be 'xml' or 'text')"}
	}
	if strings.index_byte(href, '#') >= 0 {
		return {kind = .Invalid_Syntax, message = "XInclude href must not contain a fragment identifier (#); use xpointer instead"}
	}

	// Enforce include count and nesting depth caps (NEVER fall back on limit/depth errors!).
	if st.includes >= st.max_includes {
		return {kind = .Limit_Exceeded, message = "XInclude max_includes limit exceeded"}
	}
	st.includes += 1
	if depth >= st.max_depth {
		return {kind = .Depth_Exceeded, message = "XInclude max_depth limit exceeded"}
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
			return {kind = .Cycle, message = "XInclude self-inclusion without xpointer is a cycle"}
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
	#partial switch load_status {
	case .Out_Of_Memory:
		return {kind = .Out_Of_Memory, message = "out of memory"}
	case .Forbidden:
		return {kind = .Security, message = "XInclude resource blocked by security policy"}
	case .Not_Found, .Io_Error:
		if has_fallback {
			return expand_fallback(st, fallback_inner, doc_src, base_uri, depth, ns_stack, fb_ns, out_buf, is_included, out_map)
		}
		return {kind = .Missing_Resource, message = "XInclude resource not found"}
	}

	// Cycle detection on active `(resolved_uri, xpointer)` stack — NEVER falls back!
	if parse_mode == "xml" {
		for act in st.active {
			if act.uri == resolved_uri && (act.xpointer == xptr || len(xptr) == 0) {
				return {kind = .Cycle, message = "XInclude cycle detected"}
			}
		}
	}

	if parse_mode == "text" {
		text_bytes := loaded_bytes
		transcoded_owned := false
		defer if transcoded_owned { delete(text_bytes, st.alloc) }
		if len(encoding) > 0 && !spell.ascii_eq_fold(encoding, "utf-8") && !spell.ascii_eq_fold(encoding, "utf8") {
			if st.opts.transcode == nil {
				return {kind = .Unsupported, message = "XInclude non-UTF-8 encoding requires a transcode hook"}
			}
			tb, tok := st.opts.transcode(st.opts.transcode_ctx, loaded_bytes, encoding, st.alloc)
			if !tok {
				return {kind = .Invalid_Syntax, message = "XInclude text transcoding failed"}
			}
			text_bytes = tb
			transcoded_owned = true
		}
		dst_lo := u64(len(out_buf^))
		e := append_escaped_xml(st, out_buf, text_bytes, false)
		if e.kind == .None && out_map != nil {
			e = xi_emit_span(out_map, dst_lo, u64(len(out_buf^)), 1, 1, resolved_uri, true)
		}
		return e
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
			return expand_fallback(st, fallback_inner, doc_src, base_uri, depth, ns_stack, fb_ns, out_buf, is_included, out_map)
		}
		if ferr.kind != .None {
			return ferr
		}
		if _, aerr := append(&st.active, Xi_Active{uri = base_uri, xpointer = xptr}); aerr != nil {
			return {kind = .Out_Of_Memory, message = "out of memory"}
		}
		sub_bytes, sub_changed, sub_err := expand_doc(st, frag_buf[:], doc_src, base_uri, depth + 1, nil, true, nil)
		pop(&st.active)
		if sub_err.kind != .None {
			return sub_err
		}
		dst_lo := u64(len(out_buf^))
		aerr := append_bytes_checked(st, out_buf, sub_bytes)
		if aerr.kind == .None && out_map != nil {
			aerr = xi_emit_span(out_map, dst_lo, u64(len(out_buf^)), 1, 1, base_uri, true)
		}
		if sub_changed {
			release_live_bytes(st, len(sub_bytes))
			delete(sub_bytes, st.alloc)
		}
		return aerr
	}

	// External `parse="xml"`: detect BOM or declared single-byte encoding and transcode before parsing.
	xml_bytes := loaded_bytes
	xml_transcoded := false
	defer if xml_transcoded { delete(xml_bytes, st.alloc) }
	enc_name := ""
	if bom_enc, blen := base_enc.detect_bom(loaded_bytes); blen > 0 && bom_enc != .Utf_8 {
		enc_name = base_enc.encoding_name(bom_enc)
	} else if decl_enc, dok := declared_encoding(loaded_bytes); dok {
		enc_name = base_enc.encoding_name(decl_enc)
	}
	if len(enc_name) > 0 {
		if st.opts.transcode == nil {
			return {kind = .Unsupported, message = "XInclude non-UTF-8 encoding requires a transcode hook"}
		}
		tb, tok := st.opts.transcode(st.opts.transcode_ctx, loaded_bytes, enc_name, st.alloc)
		if !tok {
			return {kind = .Invalid_Syntax, message = "XInclude XML transcoding failed"}
		}
		xml_bytes = tb
		xml_transcoded = true
	}
	if _, aerr := append(&st.active, Xi_Active{uri = resolved_uri, xpointer = xptr}); aerr != nil {
		return {kind = .Out_Of_Memory, message = "out of memory"}
	}
	sub_map: [dynamic]Xinclude_Span
	if out_map != nil { sub_map.allocator = out_map.allocator }
	defer if out_map != nil { destroy_xinclude_source_map(&sub_map, out_map.allocator) }
	sub_bytes, sub_changed, sub_err := expand_doc(st, xml_bytes, xml_bytes, resolved_uri, depth + 1, nil, true, &sub_map if out_map != nil else nil)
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
		ferr = extract_xpointer(st, sub_bytes, xptr, resolved_uri, base_uri, out_buf, out_map)
		if ferr.kind == .Missing_Resource && has_fallback {
			return expand_fallback(st, fallback_inner, doc_src, base_uri, depth, ns_stack, fb_ns, out_buf, is_included, out_map)
		}
	} else if prolog_doctype(sub_bytes) {
		// Materialize internal-subset DTD entity expansions and default attributes before DOCTYPE is stripped.
		doc, berr := build(sub_bytes, .Xml, xinclude_build_opts(st), st.alloc)
		if berr != nil {
			return xinclude_build_error(berr, "included XML exceeded budget limit", "failed to parse included XML")
		}
		defer tape.destroy(&doc)
		frag, _, werr := write_materialized(&doc, st.alloc)
		if werr != nil {
			return xinclude_write_error(werr, "failed to serialize included XML")
		}
		dst_lo := u64(len(out_buf^))
		ferr = prepare_xml_fragment(st, frag, resolved_uri, base_uri, out_buf)
		if ferr.kind == .None && out_map != nil {
			ferr = xi_emit_span(out_map, dst_lo, u64(len(out_buf^)), 1, 1, resolved_uri, true)
		}
		delete(frag, st.alloc)
	} else {
		ferr = prepare_xml_fragment(st, sub_bytes, resolved_uri, base_uri, out_buf, nil, sub_map[:] if sub_changed else nil, out_map)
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
	inherited_ns: []Xml_Ns_Entry = nil,
	is_included := false,
	out_map: ^[dynamic]Xinclude_Span = nil,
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

	ns_stack: Xml_Ns_Stack
	ns_stack_init(&ns_stack, st.alloc)
	defer ns_stack_destroy(&ns_stack)
	for ns in inherited_ns {
		if aerr := ns_stack_push(&ns_stack, ns.prefix, ns.uri); aerr != nil {
			return nil, false, {kind = .Out_Of_Memory, message = "out of memory"}
		}
	}

	attrs: [dynamic]Xi_Attr
	attrs.allocator = st.alloc
	defer {
		free_xi_attrs(&attrs, st.alloc)
		delete(attrs)
	}

	fb_ns: Xml_Ns_Stack
	ns_stack_init(&fb_ns, st.alloc)
	defer ns_stack_destroy(&fb_ns)

	elem_depth := 0
	last_copied := 0
	last_line, last_col := u64(1), u64(1)
	p := 0

	for {
		ev, tag_start, tname, self_close, ns_mark, terr := xi_next_tag(s, &p, &attrs, &ns_stack, elem_depth + 1, st.alloc)
		if terr.kind != .None { return nil, false, terr }
		if ev == .Eof { break }
		if ev == .Close {
			if elem_depth > 0 {
				ns_stack_pop_depth(&ns_stack, elem_depth)
				elem_depth -= 1
			}
			continue
		}

		tp, tl := tape.split_qname(tname)
		uri, _ := ns_stack_resolve(ns_stack.entries[:], tp)
		if !(tl == "include" && uri == XINCLUDE_NAMESPACE) {
			if self_close {
				ns_stack_pop_to(&ns_stack, ns_mark)
			} else {
				elem_depth += 1
			}
			continue
		}

		// Found `<xi:include ...>`!
		changed = true
		dst_lo := u64(len(out_buf))
		if aerr := append_bytes_checked(st, &out_buf, transmute([]u8)s[last_copied:tag_start]); aerr.kind != .None {
			return nil, false, aerr
		}
		if out_map != nil && tag_start > last_copied {
			if serr := xi_emit_span(out_map, dst_lo, u64(len(out_buf)), last_line, last_col, base_uri, is_included); serr.kind != .None {
				return nil, false, serr
			}
		}
		if out_map != nil {
			xi_advance_line_col(src[last_copied:tag_start], &last_line, &last_col)
		}

		after_inc := p
		has_fallback := false
		fallback_inner := ""
		ns_stack_pop_to(&fb_ns, 0)
		if !self_close {
			ac, hfb, fbi, serr := scan_include_body(s, p, tname, &ns_stack, elem_depth, &fb_ns, st.alloc)
			if serr.kind != .None {
				return nil, false, serr
			}
			after_inc = ac
			has_fallback = hfb
			fallback_inner = fbi
		}

		if herr := handle_xi_include(st, tag_start, attrs[:], has_fallback, fallback_inner, fb_ns.entries[:], doc_src, base_uri, depth, &ns_stack, &out_buf, is_included, out_map); herr.kind != .None {
			return nil, false, herr
		}

		if out_map != nil {
			xi_advance_line_col(src[tag_start:after_inc], &last_line, &last_col)
		}
		ns_stack_pop_to(&ns_stack, ns_mark)
		last_copied = after_inc
		p = after_inc
	}

	if !changed {
		return src, false, {}
	}
	tail_dst_lo := u64(len(out_buf))
	if aerr := append_bytes_checked(st, &out_buf, transmute([]u8)s[last_copied:]); aerr.kind != .None {
		return nil, false, aerr
	}
	if out_map != nil && len(s) > last_copied {
		if serr := xi_emit_span(out_map, tail_dst_lo, u64(len(out_buf)), last_line, last_col, base_uri, is_included); serr.kind != .None {
			return nil, false, serr
		}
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
