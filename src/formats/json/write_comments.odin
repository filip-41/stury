package json

import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Comment layout for JSONC and JSON5 writes, and the rows writer's cold facts path.

@(private = "file")
Comment_Mode :: enum u8 {
	Drop,
	Line,
	Block,
}

// Whether `s` holds U+2028 or U+2029.
@(private)
holds_line_separator :: proc "contextless" (s: []u8) -> bool {
	for c, i in s {
		if c == 0xE2 && line_sep5(raw_data(s)[i:], raw_data(s)[len(s):]) { return true }
	}
	return false
}

// Picks how a comment with `body` can be spelled in spec `T`: line, block, or dropped.
// Mirrors `comment_body` in `specs.odin`: rejects control bytes below 0x20 other than tab (and CR/LF in block comments)
// as well as invalid UTF-8.
@(private = "file")
comment_mode :: proc "contextless" (body: []u8, line, block, ascii: bool, $T: Spec) -> Comment_Mode #no_bounds_check {
	can_line, can_block := true, true
	high: u8 = 0
	for c, i in body {
		high |= c
		switch c {
		case '\t':
		case '\n', '\r':
			can_line = false
		case '*':
			can_block &&= i + 1 >= len(body) || body[i + 1] != '/'
		case 0xE2:
			if T == .Json5 && !ascii && line_sep5(raw_data(body)[i:], raw_data(body)[len(body):]) {
				can_line = false
			}
		case:
			if c < 0x20 {
				return .Drop
			}
		}
	}
	if high >= 0x80 && !kernel.utf8_valid(body) {
		return .Drop
	}
	if can_line && (line && !(block && can_block) || !can_block) {
		return .Line
	}
	if can_block {
		return .Block
	}
	return .Drop
}

@(private = "file")
put_line_comment :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, f: tape.Fact, depth: int, indent_now: bool, $T: Spec, $PRETTY: bool) -> bool {
	body, line := write.comment_body(w.doc, f)
	mode := comment_mode(body, line, false, l.ascii, T)
	if mode == .Drop {
		w.dropped += {f.kind}
		return false
	}
	when PRETTY {
		if indent_now {
			line_indent(out, l, depth)
		}
	} else {
		if l.line_value {
			write.put_byte(out, '\n')
		}
	}
	l.line_value = false
	emit_comment(out, l, body, mode, PRETTY)
	return true
}

// Before value `s`: the inline comments of the value before it, after its comma, then its own lead comments, each on
// a line of its own.
@(private)
lead_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $PRETTY: bool) {
	inline_comments(out, w, l, T, PRETTY)
	for f in s.facts {
		if f.kind == .Comment && !after_key(w, l, s, f) {
			if put_line_comment(out, w, l, f, s.depth, l.wrote, T, PRETTY) {
				l.wrote = true
			}
		}
	}
}

// Between the key and the value of member `s`: the lead comments of the value that stand after the key in the text,
// each a block comment followed by its value on the line where its body allows.
@(private)
key_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $PRETTY: bool) {
	for f in s.facts {
		if f.kind != .Comment || !after_key(w, l, s, f) {
			continue
		}
		body, line := write.comment_body(w.doc, f)
		mode := comment_mode(body, line, true, l.ascii, T)
		if mode == .Drop {
			w.dropped += {f.kind}
			continue
		}
		if emit_comment(out, l, body, mode, PRETTY) {
			when PRETTY {
				line_indent(out, l, s.depth)
			}
		} else {
			when PRETTY {
				write.put_byte(out, ' ')
			}
		}
	}
}

// Whether lead comment `f` of member `s` stands after its key in the text.
@(private = "file")
after_key :: #force_inline proc(w: ^write.Tree, l: ^Layout, s: write.Step, f: tape.Fact) -> bool {
	return (l.copy_text || l.json5) && s.key != tape.NO_NODE && f.lo > w.nodes[s.key].lo
}

// Whether foot comment `f` of the root container stands after the root's close bracket in the text, so it follows the
// root.
@(private = "file")
after_root :: #force_inline proc(w: ^write.Tree, f: tape.Fact) -> bool {
	doc := w.doc
	return .Held not_in doc.flags && f.node == tape.ROOT && doc.root_close > 0 && doc.root_close <= u64(len(doc.src)) && f.lo >= doc.root_close && doc.src[doc.root_close - 1] | 0x20 == '}'
}

// Before the close of container `s`: the inline comments of its last child, then its foot comments, each on a line of
// its own, but for those of the root that follow it. Returns whether it wrote a foot.
@(private)
foot_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $PRETTY: bool) -> (feet: bool) {
	inline_comments(out, w, l, T, PRETTY)
	for f in s.facts {
		if f.kind == .Comment_Foot && !(s.depth == 0 && after_root(w, f)) {
			if put_line_comment(out, w, l, f, s.depth + 1, true, T, PRETTY) {
				feet = true
			}
		}
	}
	return
}

// At the end of the text: the inline comments of the root, then the foot comments that follow it, all a scalar root's,
// and a line end after a last line comment.
@(private)
end_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $T: Spec, $PRETTY: bool) {
	l.line_comment = false
	inline_comments(out, w, l, T, PRETTY)
	for f in l.root_facts {
		if f.kind == .Comment_Foot && (w.nodes[f.node].kind < .Array || after_root(w, f)) {
			put_line_comment(out, w, l, f, 0, true, T, PRETTY)
		}
	}
	when PRETTY {
		if l.line_comment {
			write.put_byte(out, '\n')
		}
	}
}

// The inline comments of the value written last, on its line. A line comment ends the line, so one that another
// follows is written as a block comment where its body allows.
@(private = "file")
inline_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $T: Spec, $PRETTY: bool) #no_bounds_check {
	pending := l.pending
	l.pending = nil
	for f, k in pending {
		if f.kind != .Comment_Inline {
			continue
		}
		more := false
		for g in pending[k + 1:] {
			more ||= g.kind == .Comment_Inline
		}
		body, line := write.comment_body(w.doc, f)
		// A block comment that holds U+2028 reads back as several lines in JSON5, so an inline comment after it would be read
		// as the next value's lead comment: it is dropped.
		if T == .Json5 && more && !l.ascii && holds_line_separator(body) {
			w.dropped += {f.kind}
			continue
		}
		mode := comment_mode(body, line, more, l.ascii, T)
		if mode == .Drop {
			w.dropped += {f.kind}
			continue
		}
		when PRETTY {
			write.put_byte(out, ' ')
		}
		emit_comment(out, l, body, mode, PRETTY)
	}
}

// Writes a comment's body, under `ascii` with each character past ASCII as the text of a `\u` escape.
@(private = "file")
put_body :: proc(out: ^write.Out, l: ^Layout, body: []u8) {
	if l.ascii {
		put_ascii_span(out, body, false)
	} else {
		write.put(out, body)
	}
}

// Writes a spellable comment in `mode` (`.Line` or `.Block`). In compact text a line comment ends with a line end,
// which pretty text writes after it anyway. Returns whether it wrote a line comment.
@(private = "file")
emit_comment :: #force_inline proc(out: ^write.Out, l: ^Layout, body: []u8, mode: Comment_Mode, $PRETTY: bool) -> (line_comment: bool) {
	if mode == .Line {
		write.put(out, transmute([]u8)string("//"))
		put_body(out, l, body)
		when !PRETTY {
			write.put_byte(out, '\n')
			l.line_value = false
		}
		line_comment = true
	} else {
		write.put(out, transmute([]u8)string("/*"))
		put_body(out, l, body)
		write.put(out, transmute([]u8)string("*/"))
	}
	l.line_comment = line_comment
	return line_comment
}
