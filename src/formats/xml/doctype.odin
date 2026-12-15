package xml

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Document type declarations (`<!DOCTYPE ...>`) in the XML prolog and their pre-scan classification for node-bound
// estimation and parallel chunking.

// Reads the document type declaration at `q`, where the text starts with `<!DOCTYPE`, and its internal subset into
// the walk's DTD, which a declaration with an external identifier or a subset has. Returns one past its `>`, or the
// byte the fault names.
@(private)
doctype :: proc "contextless" (w: ^Walk($H, $LAX), src: []u8, q, end: [^]u8, standalone: bool) -> (next, at_: [^]u8, kind: tape.Fault_Kind, detail: Detail) #no_bounds_check {
	p := q[9:]
	s := kernel.skip_ws(p, end)
	if s >= end {
		return q, end, .Truncated, .None
	}
	if s == p {
		return q, p, .Bad_Char, .Doctype
	}
	n, nf := name_end(s, end)
	if f := name_dtd_fault(s, n, end, nf, .Doctype); f.kind != .None {
		return q, f.at, f.kind, f.detail
	}
	p = kernel.skip_ws(n, end)
	if p >= end {
		return q, end, .Truncated, .None
	}
	external := false
	public: []u8
	if keyword(p, end, "SYSTEM") || keyword(p, end, "PUBLIC") {
		if p == n {
			return q, p, .Bad_Char, .Doctype
		}
		external = true
		ef: Dtd_Fault
		p, public, ef = external_id(p, end, .Doctype)
		if ef.kind != .None {
			return q, ef.at, ef.kind, ef.detail
		}
	}
	p = kernel.skip_ws(p, end)
	if p >= end {
		return q, end, .Truncated, .None
	}
	if p[0] != '>' && p[0] != '[' {
		return q, p, .Bad_Char, .Doctype
	}
	if !external && p[0] == '>' {
		return p[1:], nil, .None, .None
	}
	d := dtd_make(src, w.unread, w.expansion, walk_grab(w), w.seed)
	if d == nil {
		return q, p, NO_MEMORY, .None
	}
	w.dtd = d
	d.xml_11 = w.xml_11
	if !external {
		d.flags += {.Complete}
	}
	if standalone {
		d.flags += {.Standalone}
	}
	for id in HTML_PUBLIC_IDS {
		if string(public) == id {
			d.flags += {.Html}
		}
	}
	if p[0] == '[' {
		d.subset_lo = u64(intrinsics.ptr_sub(p[1:], raw_data(src)))
		rw := Walk(hook.No_Hooks, false){base = w.base, tier = w.tier, dtd = d, xml_11 = w.xml_11, seed = w.seed}
		close, f := declarations(d, &rw, p[1:], end, true, false, 0)
		if f.kind != .None {
			return q, f.at if f.at != nil else p, f.kind, f.detail
		}
		d.subset_hi = u64(intrinsics.ptr_sub(close, raw_data(src)))
		p = kernel.skip_ws(close[1:], end)
		if p >= end {
			return q, end, .Truncated, .None
		}
		if p[0] != '>' {
			return q, p, .Bad_Char, .Doctype
		}
	}
	d.sealed = true
	return p[1:], nil, .None, .None
}

// Reads the quoted literal at `p` of an external identifier. A public identifier takes only `PubidChar`, a system
// identifier any `Char`. Returns one past the closing quote.
@(private)
literal :: proc "contextless" (p, end: [^]u8, pubid: bool) -> (next: [^]u8, kind: tape.Fault_Kind, at_: [^]u8) #no_bounds_check {
	quote := p[0]
	if quote != '"' && quote != '\'' {
		return p, .Bad_Char, p
	}
	for q := p[1:]; q < end; {
		c := q[0]
		if c == quote {
			return q[1:], .None, nil
		}
		if c >= 0x80 {
			r, k, _ := xml_utf8_step(q, end)
			if k == .Truncated {
				return end, .Truncated, end
			}
			if k != .None || pubid {
				return q, .Bad_Char, q
			}
			q = r
			continue
		}
		if pubid {
			if !(c == ' ' || c == '\r' || c == '\n' || c | 0x20 >= 'a' && c | 0x20 <= 'z' || c - '0' <= 9 || c == '-' || c == '\'' || c == '(' || c == ')' || c == '+' || c == ',' || c == '.' || c == '/' || c == ':' || c == '=' || c == '?' || c == ';' || c == '!' || c == '*' || c == '#' || c == '@' || c == '$' || c == '_' || c == '%') {
				return q, .Bad_Char, q
			}
		} else if c < 0x20 && c != '\t' && c != '\n' && c != '\r' {
			return q, .Bad_Char, q
		}
		q = q[1:]
	}
	return end, .Truncated, end
}

// Classification of any `<!DOCTYPE` declaration in the prolog of `src`.
@(private)
Doctype_Kind :: enum u8 {
	None,          // no `<!DOCTYPE` before the root element
	External_Only, // bare `<!DOCTYPE name>` or `<!DOCTYPE name SYSTEM "...">` with no internal `[...]` subset
	Full,          // internal `[...]` subset, `PUBLIC` identifier, or malformed/truncated prolog
}

// Skips an external-only `<!DOCTYPE name [SYSTEM "..."]>` starting at `q` (`<!DOCTYPE`), returning one past `>` and
// `true` when it has no `PUBLIC` identifier and no `[...]` internal subset.
@(private)
skip_external_only_doctype :: proc "contextless" (q, end: [^]u8) -> (next: [^]u8, ok: bool) #no_bounds_check {
	if intrinsics.ptr_sub(end, q) < 10 || string(q[:9]) != "<!DOCTYPE" {
		return q, false
	}
	p := kernel.skip_ws(q[9:], end)
	if p == q[9:] || p >= end {
		return q, false
	}
	n, nf := name_end(p, end)
	if nf != .None {
		return q, false
	}
	p = kernel.skip_ws(n, end)
	if p >= end {
		return q, false
	}
	if keyword(p, end, "SYSTEM") {
		if p == n {
			return q, false
		}
		p = kernel.skip_ws(p[6:], end)
		if p >= end || (p[0] != '"' && p[0] != '\'') {
			return q, false
		}
		quote := p[0]
		p = p[1:]
		for p < end && p[0] != quote {
			p = p[1:]
		}
		if p >= end {
			return q, false
		}
		p = kernel.skip_ws(p[1:], end)
	}
	if p >= end || p[0] != '>' {
		return q, false
	}
	return p[1:], true
}

// Classifies any `<!DOCTYPE` declaration in the prolog of `src`.
@(private)
prolog_doctype_kind :: proc "contextless" (src: []u8) -> Doctype_Kind #no_bounds_check {
	p := raw_data(src)
	end := p[len(src):]
	q := p[text_start(src, 0):]
	seen := Doctype_Kind.None
	for {
		q = kernel.skip_ws(q, end)
		if intrinsics.ptr_sub(end, q) < 2 || q[0] != '<' {
			return .Full
		}
		if q[1] != '?' && q[1] != '!' {
			return seen
		}
		if seen == .None && intrinsics.ptr_sub(end, q) >= 10 && string(q[:9]) == "<!DOCTYPE" {
			next, ext_only := skip_external_only_doctype(q, end)
			if !ext_only {
				return .Full
			}
			seen = .External_Only
			q = next
			continue
		}
		closed: bool
		if q, closed = markup_end(q, end); !closed {
			return .Full
		}
	}
}

// Whether the prolog of `src` may hold an internal-subset or `PUBLIC` document type declaration that can expand
// entities or default attributes.
@(private)
prolog_doctype :: #force_inline proc "contextless" (src: []u8) -> bool {
	return prolog_doctype_kind(src) == .Full
}
