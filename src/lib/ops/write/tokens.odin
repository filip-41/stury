package write

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Streaming token grammar tracker (`Sequence`) and document-to-token driver (`tokens_of`).

Token_Kind :: tape.Token_Kind

@(private = "file")
TOKEN_LEVELS :: 64
#assert(TOKEN_LEVELS > 0, "the stack doubles as it grows")

@(private = "file")
Level_Flag :: enum u8 {
	Object,
	Filled, // container has at least one child
	Key,    // object key emitted; awaiting its value
}

@(private = "file")
Level_Flags :: bit_set[Level_Flag; u8]

Place :: struct {
	depth:  int,  // open containers around this token (excluding a closing container)
	first:  bool,
	object: bool, // inside an object, or closing an object
	value:  bool, // value paired with the preceding key
	root:   bool,
	empty:  bool, // closing an empty container
}

// Self-referential (`levels` points into `inline`), so must not be copied after `sequence_start`.
Sequence :: struct {
	levels:    [^]Level_Flags,
	held:      int,
	depth:     int,
	taken:     int, // tokens accepted so far (reported as `Refused.node` on error)
	max_depth: int,
	allocator: runtime.Allocator,
	framed:    bool, // allow zero or more root values
	has_root:  bool,
	inline:    [TOKEN_LEVELS]Level_Flags,
}

when size_of(int) == 8 {
	#assert(size_of(Sequence) == 128)
}

// Snapshot of `Sequence` before `sequence_take`, used to roll back on caller push OOM or refusal.
@(private)
Sequence_Mark :: struct {
	depth:    int,
	top:      Level_Flags,
	has_root: bool,
}

// Initializes `s` with nesting cap `max_depth` (`tape.DEFAULT_DEPTH` when `<= 0`).
sequence_start :: proc "contextless" (s: ^Sequence, framed: bool, max_depth: int, allocator: runtime.Allocator) {
	s^ = {framed = framed, max_depth = max_depth if max_depth > 0 else tape.DEFAULT_DEPTH, allocator = allocator, held = TOKEN_LEVELS}
	s.levels = &s.inline[0]
}

sequence_drop :: proc(s: ^Sequence) {
	hook.free_stack(s.levels, s.held, TOKEN_LEVELS, s.allocator)
	s^ = {}
}

// Whether all containers are closed and at least one root was written (or `s.framed`).
@(require_results)
sequence_done :: proc "contextless" (s: ^Sequence) -> bool {
	return s.depth == 0 && (s.has_root || s.framed)
}

// Finishes a direct `Sequence` + `Out` writer, returning the output buffer or `.Malformed` if incomplete.
@(require_results)
sequence_end :: proc(s: ^Sequence, out: ^Out) -> (text: []u8, err: Error) {
	whole := sequence_done(s)
	taken := s.taken
	sequence_drop(s)
	if !whole {
		out_drop(out)
		return nil, Refused{tape.Node_Index(taken), .Malformed}
	}
	return out_finish(out)
}

// Aborts a direct `Sequence` + `Out` writer and frees its buffers without flushing.
sequence_out_drop :: proc(s: ^Sequence, out: ^Out) {
	sequence_drop(s)
	out_drop(out)
}

@(require_results)
sequence_mark :: #force_inline proc "contextless" (s: ^Sequence) -> Sequence_Mark {
	top: Level_Flags
	if s.depth > 0 {
		top = s.levels[s.depth - 1]
	}
	return {depth = s.depth, top = top, has_root = s.has_root}
}

@(cold)
sequence_undo :: #force_no_inline proc "contextless" (s: ^Sequence, m: Sequence_Mark) {
	s.depth = m.depth
	s.has_root = m.has_root
	s.taken -= 1
	if m.depth > 0 {
		s.levels[m.depth - 1] = m.top
	}
}

// Validates and records token `kind`, leaving `s` unchanged on `.Malformed` or allocator error.
@(require_results)
sequence_take :: #force_inline proc(s: ^Sequence, kind: Token_Kind) -> (p: Place, err: Error) {
	malformed := Refused{tape.Node_Index(s.taken), .Malformed}
	if kind > max(Token_Kind) {
		return {}, malformed
	}
	d := s.depth
	p = {depth = d, root = d == 0}
	top: Level_Flags
	if d > 0 {
		top = s.levels[d - 1]
		p.object, p.first = .Object in top, .Filled not_in top
	}
	switch kind {
	case .Close:
		if d == 0 || .Key in top {
			return {}, malformed
		}
		s.depth = d - 1
		p = {depth = d - 1, root = d == 1, empty = p.first, object = p.object}
		s.taken += 1
		return p, nil
	case .Key:
		if d == 0 || !p.object || .Key in top {
			return {}, malformed
		}
		s.levels[d - 1] = top + {.Key}
		s.taken += 1
		return p, nil
	case .Object, .Array, .String, .Number, .True, .False, .Null:
	}
	switch {
	case d == 0:
		if s.has_root && !s.framed {
			return {}, malformed
		}
	case p.object:
		if .Key not_in top {
			return {}, malformed
		}
		p.value = true
	}
	opens := kind == .Object || kind == .Array
	if opens && d >= s.max_depth {
		return {}, malformed
	}
	if opens && d == s.held {
		if aerr := hook.grow_stack(&s.levels, &s.held, TOKEN_LEVELS, s.allocator); aerr != nil {
			return {}, aerr
		}
	}
	if d > 0 {
		s.levels[d - 1] = (top - {.Key}) + {.Filled}
	} else {
		s.has_root = true
	}
	if opens {
		s.levels[d] = {.Object} if kind == .Object else {}
		s.depth = d + 1
	}
	s.taken += 1
	return p, nil
}

// Walks `doc` from `node` and emits tokens to `token` (plus tags to `tag` when non-nil), encoding byte strings as base64.
@(require_results)
tokens_of :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	w: ^$W,
	$token: proc(w: ^W, kind: Token_Kind, text: string) -> Error,
	allocator: runtime.Allocator,
	tag: proc(w: ^W, name: string) -> Error = nil,
) -> (err: Error) {
	t: Tree
	frames: Tree_Frames = ---
	if err = tree_start(&t, doc, {node = node}, {}, allocator, frames[:]); err != nil {
		return
	}
	defer tree_end(&t)
	if tree_tables(&t) {
		return tokens_of_tables(&t, w, token, tag)
	}
	return tokens_of_walk(&t, w, token, tag, false)
}

@(private = "file", cold, require_results)
tokens_of_tables :: #force_no_inline proc(
	t: ^Tree,
	w: ^$W,
	$token: proc(w: ^W, kind: Token_Kind, text: string) -> Error,
	tag: proc(w: ^W, name: string) -> Error,
) -> Error {
	return tokens_of_walk(t, w, token, tag, true)
}

@(private = "file", require_results)
tokens_of_walk :: #force_inline proc(
	t: ^Tree,
	w: ^$W,
	$token: proc(w: ^W, kind: Token_Kind, text: string) -> Error,
	tag: proc(w: ^W, name: string) -> Error,
	$TABLES: bool,
) -> (err: Error) {
	doc := t.doc
	tagged := tag != nil && doc.present & {.Tag, .Tag_Number} != {}
	dated := tagged && .Dates in doc.flags
	for err == nil {
		s := tree_next(t, false, TABLES)
		if s.kind == .Done {
			break
		}
		if s.kind == .Close {
			err = token(w, .Close, "")
			continue
		}
		if s.key != tape.NO_NODE {
			text, ok := text_of(t, s.key)
			if !ok {
				return no_spelling(t, s.key)
			}
			if err = token(w, .Key, text); err != nil {
				return
			}
		} else {
			when TABLES {
				if s.cell {
					text, ok := text_of_token(t, t.cell)
					if !ok {
						return no_spelling(t, s.node)
					}
					if err = token(w, .Key, text); err != nil {
						return
					}
				}
			}
		}
		n := t.nodes[s.node]
		// Byte strings emit as base64 `.String`, so raw-bytes tags (CBOR tag 24, MessagePack ext) do not apply.
		if tagged && n.kind != .Bytes {
			for t.fact < len(t.facts) && t.facts[t.fact].node < s.node {
				t.fact += 1
			}
			if dated || (t.fact < len(t.facts) && t.facts[t.fact].node == s.node) {
				if err = node_tags(t, s.node, w, tag); err != nil {
					return
				}
			}
		}
		switch n.kind {
		case .Object:
			err = token(w, .Object, "")
		case .Array:
			err = token(w, .Array, "")
		case .Null:
			err = token(w, .Null, "")
		case .True:
			err = token(w, .True, "")
		case .False:
			err = token(w, .False, "")
		case .Number:
			buf: [NUMBER_ROOM]u8 = ---
			text, ok := number_text(t, s.node, &buf)
			if !ok {
				return no_spelling(t, s.node)
			}
			err = token(w, .Number, text)
		case .Bytes:
			text, ok := bytes_base64(t, s.node)
			if !ok {
				return no_spelling(t, s.node)
			}
			err = token(w, .String, text)
		case .String, .Plain:
			text, ok := text_of(t, s.node)
			if !ok {
				return no_spelling(t, s.node)
			}
			err = token(w, .String, text)
		case .End:
		}
	}
	if err == nil {
		err = t.err
	}
	return
}

@(private = "file", cold, require_results)
no_spelling :: #force_no_inline proc "contextless" (t: ^Tree, at: tape.Node_Index) -> Error {
	if t.err != nil {
		return t.err
	}
	return Refused{at, .No_Spelling}
}

@(private = "file", cold, require_results)
node_tags :: #force_no_inline proc(t: ^Tree, at: tape.Node_Index, w: ^$W, tag: proc(w: ^W, name: string) -> Error) -> Error {
	doc := t.doc
	// Monotonic cursor advance keeps `t.fact` synced without per-node binary search.
	lo := node_facts(t, at)
	// A date the node spells names it in place of its tag facts.
	if d := tape.date_kind(doc, at); d != .None {
		return tag(w, tape.DATE_NAMES[d])
	}
	for f in t.facts[lo:t.fact] {
		#partial switch f.kind {
		case .Tag:
			if f.n > 0 {
				tag(w, string(tape.span_bytes(doc, f.lo, f.n))) or_return
			}
		case .Tag_Number:
			if n, ok := tape.fact_number(doc, f); ok && (n.kind == .Int || n.kind == .Uint) {
				buf: [24]u8 = ---
				tag(w, tag_number_text(&buf, n)) or_return
			}
		}
	}
	return nil
}

// Invariant: `put_i64` and `put_u64` write at most 20 bytes into `buf` (`len(buf) == 24`).
@(private = "file")
tag_number_text :: proc "contextless" (buf: ^[24]u8, n: spell.Number) -> string #no_bounds_check {
	k := spell.put_i64(&buf[0], i64(n.bits)) if n.kind == .Int else spell.put_u64(&buf[0], n.bits)
	return string(buf[:k])
}
