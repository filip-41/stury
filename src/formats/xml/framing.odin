package xml

import "base:intrinsics"
import "stury:lib/base/encoding"
import "stury:lib/base/spell"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/core/hook"

// What stands around the root element: the XML declaration, comments, processing instructions, the document type
// declaration, and after the root the comments and instructions that end the text.

// Reads the prolog of the document in `src` from `lo`, past a BOM at the text's first byte, gives the XML declaration as a `Directive`, the `Doctype`, the
// prolog's comments and instructions, and the document's `Object`, then reads the root element and the epilog.
// Returns the walk's result.
@(private)
prolog :: proc "contextless" (w: ^Walk($H, $LAX), src: []u8, lo: u64, s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	p := raw_data(src)
	end := p[len(src):]
	q := p[text_start(src, lo):]
	if q < end && (q[0] == 0xfe || q[0] == 0xff || q[0] == 0 || q[0] == '<' && intrinsics.ptr_sub(end, q) >= 2 && q[1] == 0) {
		return fault(w, hs, q, .Bad_Char, .Encoding)
	}
	standalone := false
	if declares(q, end) {
		more := w.pause != nil && w.pause.more
		next, kind, detail, alone, ascii_enc, declared_enc, xml_11 := declaration(q, end, q != p, more, w.transcoded)
		if kind != .None {
			return fault(w, hs, next, kind, detail)
		}
		if ascii_enc {
			w.ascii_encoding = true
		}
		if declared_enc {
			w.declared_encoding = true
		}
		if xml_11 {
			w.xml_11 = true
		}
		if x := emit(w, on, &hs, .Plain, .Directive, at(w, q), intrinsics.ptr_sub(next, q)); x != .Next {
			return refused(w, hs, x, next)
		}
		q, standalone = next, alone
		w.standalone = alone
	}
	result: u64
	ok: bool
	lead: [^]u8
	q, lead, result, ok = prolog_misc(w, on, &hs, q, end)
	if !ok {
		return result
	}
	if intrinsics.ptr_sub(end, q) >= 9 && string(q[:9]) == "<!DOCTYPE" {
		r, at_, kind, detail := doctype(w, src, q, end, standalone)
		if kind != .None {
			return fault(w, hs, at_, kind, detail)
		}
		if w.dtd_only {
			return 0
		}
		w.tag_dtd = w.dtd != nil && .Defaults in w.dtd.flags
		w.attr_dtd = w.dtd != nil && .Tokenized in w.dtd.flags
		if x := emit(w, on, &hs, .Plain, .Doctype, at(w, q), intrinsics.ptr_sub(r, q)); x != .Next {
			return refused(w, hs, x, r)
		}
		q, lead, result, ok = prolog_misc(w, on, &hs, r, end)
		if !ok {
			return result
		}
	}
	if q >= end {
		return fault(w, hs, end, .Truncated)
	}
	if q[0] != '<' {
		return fault(w, hs, q, .Bad_Char, .Prolog)
	}
	if intrinsics.ptr_sub(end, q) < 2 {
		return fault(w, hs, end, .Truncated)
	}
	if q[1] == '/' || q[1] == '!' || q[1] == '?' {
		return fault(w, hs, q, .Bad_Char, .Doctype if intrinsics.ptr_sub(end, q) >= 9 && string(q[:9]) == "<!DOCTYPE" else .Prolog)
	}
	if w.dtd_only {
		return 0
	}
	if x := emit(w, on, &hs, .Object, .Value, at(w, q), 0, 0, DOCUMENT); x != .Next {
		return refused(w, hs, x, q)
	}
	if x, at_ := give_misc(w, on, &hs, lead, q, end, false, .Comment); x != .Next {
		return refused(w, hs, x, at_)
	}
	return enter_state(.Start, q, end, 0, w, hs.a, hs.b, hs.c, on)
}

// Whether the text at `q` opens with an XML declaration: `<?xml` and then a byte that does not continue the target.
@(private)
declares :: #force_inline proc "contextless" (q, end: [^]u8) -> bool #no_bounds_check {
	room := intrinsics.ptr_sub(end, q)
	return room >= 5 && string(q[:5]) == "<?xml" && (room == 5 || kernel.is_ws(q[5]) || q[5] == '?')
}

// Reads the run of comments and instructions before the root element or after the document type declaration, and
// gives them as comments of the document up to `lead`. Those from `lead` to the root element, after the run's last
// blank line or instruction, are the root element's, which the caller gives after the document's `Object`. Returns where the run
// ends, or the walk's result as `fault`.
@(private = "file")
prolog_misc :: proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, p, end: [^]u8) -> (q, lead: [^]u8, result: u64, ok: bool) {
	r: Run
	q, r = misc_run(w, p, end)
	if r.kind != .None {
		return q, q, run_fault(w, hs^, r), false
	}
	lead = q
	when H != hook.No_Hooks {
		if intrinsics.ptr_sub(end, q) < 9 || string(q[:9]) != "<!DOCTYPE" {
			lead = blank_line_end(w, p, q)
		}
	}
	if x, at_ := give_misc(w, on, hs, p, lead, end, false, .Comment); x != .Next {
		return q, q, refused(w, hs^, x, at_), false
	}
	return q, lead, 0, true
}

// One past the last blank line or instruction in the run from `p` to `q` that `misc_run` has read, or `p` when it has
// neither. An instruction is the document's, as the comments before it are.
@(private = "file")
blank_line_end :: proc "contextless" (w: ^Walk($H, $LAX), p, q: [^]u8) -> [^]u8 #no_bounds_check {
	lead := p
	breaks := 0
	for x := p; x < q; {
		switch {
		case x[0] == '<' && x[1] == '!':
			x, breaks = run(w, x[4:], q, .Comment, 0).q[3:], 0
		case x[0] == '<':
			x, _ = instruction(w, x, q)
			lead, breaks = x, 0
		case:
			breaks += int(x[0] == '\n')
			x = x[1:]
			if breaks == 2 {
				lead = x
			}
		}
	}
	return lead
}

// Reads the run of comments and instructions after the root element, which ends the text. A comment on the line
// where the root ends is its inline comment, and the rest are comments of the document's end. `p` is one past the
// root's end tag. A state of its own, so the check of an open entity stays out of `st_closed`.
@(private, enable_target_feature = STATE_FEATURES)
st_epilog :: #force_no_inline proc "preserve/none" (p, end: [^]u8, e: u64, w: ^Walk($H, $LAX), s0, s1, s2: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> u64 {
	hs := hook.Regs{s0, s1, s2}
	if w.dtd != nil && w.dtd.depth > 0 {
		return fault(w, hs, w.dtd.stack[w.dtd.depth - 1].at, .Bad_Char, .Entity_Boundary)
	}
	when LAX {
		// The epilog ends where the text does, so a text in pieces reads it whole in its last window.
		if w.pause != nil && w.pause.more && end == w.pause.end {
			return paused(w, hs, .Epilog, p, e)
		}
	}
	q, r := misc_run(w, p, end)
	if r.kind != .None {
		return run_fault(w, hs, r)
	}
	if x, at_ := give_misc(w, on, &hs, p, q, end, true, .Comment_Foot); x != .Next {
		return refused(w, hs, x, at_)
	}
	if q < end {
		return fault(w, hs, q, .Bad_Char, .Junk_After_Root)
	}
	if x := emit_close(w, on, &hs, DOCUMENT, at(w, end), 0); x != .Next {
		return refused(w, hs, x, end)
	}
	w.regs^ = hs
	return fault_at(at(w, end), .None)
}

// Reads whitespace, comments and processing instructions from `p`, judging each. Returns where they end: the first byte
// that begins none, or the text's end. The fault is in the `Run`.
@(private)
misc_run :: proc "contextless" (w: ^Walk($H, $LAX), p, end: [^]u8) -> (q: [^]u8, r: Run) #no_bounds_check {
	q = p
	for {
		q = kernel.skip_ws(q, end)
		room := intrinsics.ptr_sub(end, q)
		if room < 2 || q[0] != '<' {
			return q, {}
		}
		switch q[1] {
		case '!':
			if room < 4 {
				if prefix_of(q, room, "<!--") {
					return q, Run{q = end, kind = .Truncated}
				}
				return q, {}
			}
			if q[2] != '-' || q[3] != '-' {
				return q, {}
			}
			c := run(w, q[4:], end, .Comment, 0)
			if c.kind != .None {
				return q, c
			}
			q = c.q[3:]
		case '?':
			next, c := instruction(w, q, end)
			if c.kind != .None {
				return q, c
			}
			q = next
		case:
			return q, {}
		}
	}
}

// Reads the processing instruction at `q`, where `q[0:2]` is `<?`. Returns one past its `?>`.
@(private)
instruction :: proc "contextless" (w: ^Walk($H, $LAX), q, end: [^]u8) -> (next: [^]u8, r: Run) #no_bounds_check {
	t, nf := name_end(q[2:], end)
	if f := name_dtd_fault(q[2:], t, end, nf, .Instruction); f.kind != .None {
		return q, {q = f.at, kind = f.kind, detail = f.detail}
	}
	n := intrinsics.ptr_sub(t, q[2:])
	if n == 3 && q[2] | 0x20 == 'x' && q[3] | 0x20 == 'm' && q[4] | 0x20 == 'l' {
		return q, {q = q[2:], kind = .Bad_Char, detail = .Reserved_Target}
	}
	if has_colon(q[2:], n) {
		return q, {q = q[2:], kind = .Bad_Char, detail = .Qualified_Name}
	}
	if t >= end || t[0] == '?' && intrinsics.ptr_sub(end, t) < 2 {
		return q, {q = end, kind = .Truncated}
	}
	if t[0] == '?' {
		if t[1] != '>' {
			return q, {q = t, kind = .Bad_Char, detail = .Instruction}
		}
		return t[2:], {}
	}
	if !kernel.is_ws(t[0]) {
		return q, {q = t, kind = .Bad_Char, detail = .Instruction}
	}
	d := run(w, t, end, .Pi, 0)
	if d.kind != .None {
		return q, d
	}
	return d.q[2:], {}
}

// Gives the comments and instructions in the run from `p` to `q`, which `misc_run` has read whole. With `inline`, a
// comment on the run's first line is a `Comment_Inline`, and the others get role `rest`, an instruction its foot when
// `rest` is a comment's foot. Returns the refusal of
// `emit` and the byte it stopped at.
@(private)
give_misc :: proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, p, q, end: [^]u8, inline: bool, rest: tape.Role) -> (Emitted, [^]u8) {
	when H == hook.No_Hooks {
		return .Next, p
	} else {
		x := p
		next_line := !inline
		for x < q {
			if x[0] != '<' {
				next_line ||= x[0] == '\n' || x[0] == '\r'
				x = x[1:]
				continue
			}
			e: [^]u8
			role: tape.Role
			spelling: u16
			if x[1] == '!' {
				e = run(w, x[4:], q, .Comment, 0).q[3:]
				role = rest if next_line else .Comment_Inline
				spelling = tape.fact_spelling(4, 3)
			} else {
				e, _ = instruction(w, x, q)
				role = .Instruction_Foot if rest == .Comment_Foot else .Instruction
				spelling = tape.fact_spelling(2, 2)
			}
			if r := emit(w, on, hs, .Plain, role, at(w, x), intrinsics.ptr_sub(e, x), spelling); r != .Next {
				return r, e
			}
			if !next_line {
				for c := x; c < e; c = c[1:] {
					if c[0] == '\n' || c[0] == '\r' {
						next_line = true
						break
					}
				}
			}
			x = e
		}
		return .Next, p
	}
}

// Reads the XML declaration at `q`, where the text starts with `<?xml` and a byte that does not continue the target.
// Returns one past its `?>`, or the byte the fault names, whether it says the document is standalone, whether it
// requires pure-ASCII bytes (untranscoded single-byte encoding), whether it declared a transcoded non-UTF-8 encoding,
// and whether it declared `version="1.1"`.
@(private)
declaration :: proc "contextless" (q, end: [^]u8, has_bom := false, more := false, transcoded := false) -> (next: [^]u8, kind: tape.Fault_Kind, detail: Detail, standalone, ascii_enc, declared_enc, xml_11: bool) {
	p := q[5:]
	version, after, ok := pseudo_attribute(p, end, "version")
	if !ok {
		if after >= end {
			return end, .Truncated, .None, false, false, false, false
		}
		return after, .Bad_Char, .Declaration, false, false, false, false
	}
	if len(version) < 3 || version[:2] != "1." {
		return p, .Bad_Char, .Declaration, false, false, false, false
	}
	for i in 2 ..< len(version) {
		if version[i] - '0' > 9 {
			return p, .Bad_Char, .Declaration, false, false, false, false
		}
	}
	xml_11 = version == "1.1"
	p = after
	if enc_label, after_encoding, found := pseudo_attribute(p, end, "encoding"); found {
		if len(enc_label) == 0 || !(enc_label[0] | 0x20 >= 'a' && enc_label[0] | 0x20 <= 'z') {
			return p, .Bad_Char, .Declaration, false, false, false, false
		}
		for i in 0 ..< len(enc_label) {
			c := enc_label[i]
			if !(c | 0x20 >= 'a' && c | 0x20 <= 'z' || c - '0' <= 9 || c == '.' || c == '_' || c == '-') {
				return p, .Bad_Char, .Declaration, false, false, false, false
			}
		}
		if !utf8_label(enc_label) {
			if !has_bom && us_ascii_label(enc_label) && bytes_all_ascii(after_encoding, end) {
				ascii_enc = true
			} else if !has_bom && transcoded && transcoded_label(enc_label) && utf8_valid_maybe_truncated(after_encoding, end, more) {
				declared_enc = true
			} else if !has_bom && !transcoded && single_byte_label(enc_label) && bytes_all_ascii(after_encoding, end) {
				ascii_enc = true
			} else {
				return p, .Bad_Char, .Encoding, false, false, false, false
			}
		}
		p = after_encoding
	} else if after_encoding >= end {
		return end, .Truncated, .None, false, false, false, false
	}
	if value, after_standalone, found := pseudo_attribute(p, end, "standalone"); found {
		if value != "yes" && value != "no" {
			return p, .Bad_Char, .Declaration, false, false, false, false
		}
		p, standalone = after_standalone, value == "yes"
	} else if after_standalone >= end {
		return end, .Truncated, .None, false, false, false, false
	}
	p = kernel.skip_ws(p, end)
	if intrinsics.ptr_sub(end, p) < 2 {
		return end, .Truncated, .None, false, false, false, false
	}
	if p[0] != '?' || p[1] != '>' {
		return p, .Bad_Char, .Declaration, false, false, false, false
	}
	return p[2:], .None, .None, standalone, ascii_enc, declared_enc, xml_11
}

@(private = "file")
utf8_label :: proc "contextless" (label: string) -> bool {
	if len(label) != 5 {
		return false
	}
	return label[0] | 0x20 == 'u' && label[1] | 0x20 == 't' && label[2] | 0x20 == 'f' && label[3] == '-' && label[4] == '8'
}

@(private = "file")
us_ascii_label :: proc "contextless" (label: string) -> bool {
	if len(label) != 8 {
		return false
	}
	return label[0] | 0x20 == 'u' && label[1] | 0x20 == 's' && label[2] == '-' &&
		label[3] | 0x20 == 'a' && label[4] | 0x20 == 's' && label[5] | 0x20 == 'c' &&
		label[6] | 0x20 == 'i' && label[7] | 0x20 == 'i'
}

@(private = "file")
transcoded_label :: proc "contextless" (label: string) -> bool {
	enc, ok := encoding.parse_encoding(label)
	return ok && enc != .Auto && enc != .Utf_8
}

@(private = "file")
single_byte_label :: proc "contextless" (label: string) -> bool {
	enc, ok := encoding.parse_encoding(label)
	return ok && (enc == .Latin1 || enc == .Windows_1252)
}

@(private = "file")
utf8_valid_maybe_truncated :: proc "contextless" (p, end: [^]u8, allow_truncated: bool) -> bool #no_bounds_check {
	n := intrinsics.ptr_sub(end, p)
	if n == 0 || kernel.utf8_valid(p[:n]) {
		return true
	}
	if !allow_truncated {
		return false
	}
	q := p
	for q < end {
		if q[0] < 0x80 {
			q = q[kernel.ascii_prefix(q[:intrinsics.ptr_sub(end, q)]):]
			continue
		}
		next, step := kernel.utf8_step(q, end)
		switch step {
		case .Ok:
			q = next
		case .Truncated:
			return true
		case .Ill:
			return false
		}
	}
	return true
}

@(private)
bytes_all_ascii :: proc "contextless" (p, end: [^]u8) -> bool #no_bounds_check {
	q := p
	for intrinsics.ptr_sub(end, q) >= 8 {
		if kernel.load8(q) & 0x8080_8080_8080_8080 != 0 {
			return false
		}
		q = q[8:]
	}
	for q < end {
		if q[0] >= 0x80 {
			return false
		}
		q = q[1:]
	}
	return true
}

// Reads whitespace, the name `name`, `=` and a quoted value at `p`, for the XML declaration. Returns the value and one
// past the closing quote, or with `ok` false the byte it stopped at.
@(private = "file")
pseudo_attribute :: proc "contextless" (p, end: [^]u8, name: string) -> (value: string, next: [^]u8, ok: bool) #no_bounds_check {
	s := kernel.skip_ws(p, end)
	if s == p || intrinsics.ptr_sub(end, s) < len(name) || string(s[:len(name)]) != name {
		return "", p if s == p else s, false
	}
	q := kernel.skip_ws(s[len(name):], end)
	if q >= end || q[0] != '=' {
		return "", q, false
	}
	q = kernel.skip_ws(q[1:], end)
	if q >= end || q[0] != '"' && q[0] != '\'' {
		return "", q, false
	}
	e := q[1:]
	for e < end && e[0] != q[0] {
		e = e[1:]
	}
	if e >= end {
		return "", end, false
	}
	return string(q[1:][:intrinsics.ptr_sub(e, q[1:])]), e[1:], true
}

// Whether the first `n` bytes at `p` are the first `n` bytes of `word`, where `n` is at most `len(word)`.
@(private)
prefix_of :: #force_inline proc "contextless" (p: [^]u8, n: int, word: string) -> bool #no_bounds_check {
	return string(p[:n]) == word[:n]
}

// Where the document of `src` read from `lo` starts: past a BOM at the text's first byte.
@(private)
text_start :: #force_inline proc "contextless" (src: []u8, lo: u64) -> u64 {
	return u64(spell.bom_length(src)) if lo == 0 else min(lo, u64(len(src)))
}

// Returns the single-byte ASCII-superset encoding (`.Latin1` or `.Windows_1252`) declared in an XML declaration
// (`<?xml ... encoding="..."?>`) at byte 0 of `src`, for pre-parse transcoding. Multi-byte encodings (UTF-16/UTF-32)
// are detected by BOM, never from an ASCII declaration.
@(require_results)
declared_encoding :: proc "contextless" (src: []u8) -> (enc: encoding.Encoding, ok: bool) {
	lim := min(len(src), 256)
	if lim < 6 {
		return .Auto, false
	}
	p := raw_data(src)
	end := p[lim:]
	if !declares(p, end) {
		return .Auto, false
	}
	_, after_ver, vfound := pseudo_attribute(p[5:], end, "version")
	if !vfound {
		return .Auto, false
	}
	enc_label, _, efound := pseudo_attribute(after_ver, end, "encoding")
	if !efound {
		return .Auto, false
	}
	if parsed, pok := encoding.parse_encoding(enc_label); pok && (parsed == .Latin1 || parsed == .Windows_1252) {
		return parsed, true
	}
	return .Auto, false
}
