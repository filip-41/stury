// Explicit-stack schema inference from `tape.Document`s into `rules.Description`.
package schema

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// The most member names a place keeps apart before it collapses into one `additionalProperties` summary.
@(private) MAX_NAMES :: 64

@(private) Key_Form :: enum u8 { Integer, Uuid }

@(private)
Summary :: struct {
	kinds:                rules.Kinds,
	strings:              u64,
	arrays, objects:      u64,
	low, high:            string,
	ranged, unranged:     bool,
	min_chars, max_chars: u64,
	min_items, max_items: u64,
	items:                ^Summary,
	members:              [dynamic]Member_Seen,
	values:               ^Summary,
	collapsed:            bool,
	bytes:                bool, // a byte string was seen, whose length the character range does not cover
	forms:                bit_set[Key_Form],
	hint:                 int, // where the next member lookup starts, one past the last hit, always below `len(members)` or 0
}

@(private)
Member_Seen :: struct {
	name:       string,
	count:      u64,
	at:         ^Summary,
	last:       u64,
	last_node:  rules.Markup_Node,
	collected:  bool,
	attributed: bool,
	markup:     rules.Markup_Node,
	ordinal:    u64,
}

// A node of the document being read, waiting its turn on the explicit stack, with the summary of the place it sits at.
// It holds no document, so an `Inferred` keeps nothing of a document past the call that read it.
@(private = "file")
Infer_Work :: struct {
	p:    ^Summary,
	node: tape.Node_Index,
}

// Accumulates structural summaries across documents for `inferred`.
// Only `ranges` is caller-configured; all other fields are internal state.
Inferred :: struct {
	root:        ^Summary,
	ranges:      bool,
	arena:       mem.Dynamic_Arena,
	arena_ready: bool,
	allocator:   runtime.Allocator,
	failed:      bool,
	refused:     bool, // a partial container was met, whose members the summary would claim to be none
	seq:         u64,
	trash:       Summary,
	stack:       [dynamic]Infer_Work, // kept across `infer_value` calls
	children:    [dynamic]Infer_Work, // the children of one container, reversed onto `stack`
}

inferred_destroy :: proc(inf: ^Inferred) {
	if inf == nil { return }
	if inf.arena_ready { mem.dynamic_arena_destroy(&inf.arena) }
	delete(inf.stack)
	delete(inf.children)
	inf^ = {}
}

infer_document :: proc(inf: ^Inferred, doc: ^tape.Document, at := tape.ROOT, allocator := context.allocator) -> runtime.Allocator_Error {
	if doc == nil || len(doc.nodes) == 0 || uint(at) >= uint(len(doc.nodes)) { return .None }
	// A scan that kept no facts dropped the attributes of a format that reads them, which would read as none.
	if doc.partial != nil && !doc.partial.facts && doc.format != nil && .Attribute in doc.format.facts { return .Invalid_Argument }
	return infer_value(inf, {doc, at}, allocator)
}

@(private)
inf_push :: #force_inline proc(inf: ^Inferred, arr: ^[dynamic]$T, val: T) -> bool {
	before := len(arr^)
	if _, err := append(arr, val); err != nil || len(arr^) == before { inf.failed = true; return false }
	return true
}

@(private = "file")
infer_value :: proc(inf: ^Inferred, v: rules.Node_Ref, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	if !inf_ensure(inf, allocator) { return .Out_Of_Memory }
	a := mem.dynamic_arena_allocator(&inf.arena)

	if inf.stack.allocator.procedure == nil {
		serr, cberr: runtime.Allocator_Error
		inf.stack, serr = make([dynamic]Infer_Work, 0, 64, inf.allocator)
		inf.children, cberr = make([dynamic]Infer_Work, 0, 64, inf.allocator)
		if serr != nil || cberr != nil || cap(inf.stack) == 0 || cap(inf.children) == 0 { inf.failed = true; return .Out_Of_Memory }
	}
	stack, child_buf := &inf.stack, &inf.children
	clear(stack)

	if !inf_push(inf, stack, Infer_Work{p = inf.root, node = v.node}) { return .Out_Of_Memory }
	text_buf: [512]u8 = ---
	doc := v.doc
	is_markup := .Attribute in doc.present
	grouped := doc.format != nil && tape.read_dups(doc.format, .Default) == .Group

	for len(stack) > 0 && !inf.failed {
		w := pop(stack)
		p := w.p
		ref := rules.Node_Ref{doc, w.node}
		node := doc.nodes[ref.node]
		if is_markup && node.kind != .Array {
			has_attr := false
			for f in tape.facts_of(doc, ref.node) { if f.kind == .Attribute { has_attr = true; break } }
			if has_attr || node.kind == .Object {
				infer_object_node(inf, a, p, ref, true, grouped, child_buf, stack, text_buf[:])
				continue
			}
		}
		#partial switch node.kind {
		case .Array:  infer_array_node(inf, a, p, ref, is_markup, child_buf, stack, text_buf[:])
		case .Object: infer_object_node(inf, a, p, ref, false, grouped, child_buf, stack, text_buf[:])
		case:         infer_leaf(inf, a, p, doc, w.node, text_buf[:])
		}
	}
	if inf.refused { return .Invalid_Argument }
	return .Out_Of_Memory if inf.failed else .None
}

@(private)
inf_ensure :: proc(inf: ^Inferred, allocator: runtime.Allocator) -> bool {
	if inf == nil { return false }
	if inf.root != nil { return !inf.failed }
	if allocator.procedure == nil { inf.failed = true; return false }
	inf.allocator = allocator
	mem.dynamic_arena_init(&inf.arena, allocator, allocator)
	inf.arena_ready = true
	inf.root = inf_fresh(inf, mem.dynamic_arena_allocator(&inf.arena))
	return !inf.failed
}

@(private)
inf_fresh :: proc(inf: ^Inferred, a: runtime.Allocator) -> ^Summary {
	p, err := new(Summary, a)
	if err != nil || p == nil { inf.failed = true; return &inf.trash }
	p.forms = {.Integer, .Uuid}
	p.members.allocator = a
	return p
}

@(private)
inf_child :: #force_inline proc(inf: ^Inferred, a: runtime.Allocator, p: ^^Summary) -> ^Summary {
	if p^ == nil { p^ = inf_fresh(inf, a) }
	return p^
}

@(private = "file")
infer_array_node :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, ref: rules.Node_Ref, is_markup: bool, child_buf, stack: ^[dynamic]Infer_Work, text_buf: []u8) {
	p.kinds += {.Array}
	p.arrays += 1
	rd := tape.Reader{doc = ref.doc}
	it, pres, err := tape.children(rd, ref.node, inf.allocator)
	if err != nil { inf.failed = true; return }
	defer tape.destroy_children(&it)
	if pres == .Not_Loaded { inf.failed, inf.refused = true, true; return }
	clear(child_buf)
	n: u64
	if pres == .Found {
		item := p.items
		for {
			_, ch, cp := tape.next_child(rd, &it)
			if cp == .Not_Loaded { inf.failed, inf.refused = true, true; return }
			if cp != .Found { break }
			n += 1
			if item == nil { item = inf_child(inf, a, &p.items) }
			if !is_markup && is_scalar_node(ref.doc, ch) {
				infer_leaf(inf, a, item, ref.doc, ch, text_buf)
			} else if !inf_push(inf, child_buf, Infer_Work{p = item, node = ch}) { return }
		}
	}
	p.min_items = n if p.arrays == 1 else min(p.min_items, n)
	p.max_items = max(p.max_items, n)
	for i := len(child_buf) - 1; i >= 0; i -= 1 { if !inf_push(inf, stack, child_buf[i]) { return } }
}

// Whether node `at` is a leaf: one that adds to its place's summary alone, so it need not wait on the stack.
@(private = "file")
is_scalar_node :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool {
	return uint(at) < uint(len(doc.nodes)) && doc.nodes[at].kind != .Array && doc.nodes[at].kind != .Object
}

@(private = "file")
decode_token_text :: proc(doc: ^tape.Document, tok: tape.Token, text_buf: []u8, allocator: runtime.Allocator) -> (s: string, owned, ok: bool) {
	if s, ok = tape.node_text(doc, tok, text_buf); ok { return s, false, true }
	s, ok = doc_token_string(doc, tok, allocator)
	return s, ok, ok
}

@(private = "file")
infer_object_node :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, ref: rules.Node_Ref, is_markup, grouped: bool, child_buf, stack: ^[dynamic]Infer_Work, text_buf: []u8) {
	p.kinds += {.Object}
	p.objects += 1
	doc := ref.doc
	if is_markup {
		for f in tape.facts_of(doc, ref.node) {
			if f.kind != .Attribute { continue }
			name_tok, val_tok := tape.attribute(doc, f)
			nm, nm_owned, nm_ok := decode_token_text(doc, name_tok, text_buf, inf.allocator)
			if !nm_ok { inf.failed = true; return }
			at := inf_member(inf, a, p, nm, true, .Attribute)
			if nm_owned { delete(nm, inf.allocator) }
			at.kinds += {.String}
			at.strings += 1
			if inf.ranges { infer_string_ranges(inf, at, doc, val_tok, text_buf) }
		}
		if node := doc.nodes[ref.node]; node.kind != .Object {
			if node.kind != .Null && node.n != 0 {
				infer_leaf(inf, a, inf_member(inf, a, p, tape.TEXT_KEY, true, .Text), doc, ref.node, text_buf)
			}
			return
		}
	}
	rd := tape.Reader{doc = doc}
	it, pres, err := tape.children(rd, ref.node, inf.allocator)
	if err != nil { inf.failed = true; return }
	defer tape.destroy_children(&it)
	if pres == .Not_Loaded { inf.failed, inf.refused = true, true; return }
	clear(child_buf)
	if pres == .Found {
		for {
			k_idx, v_idx, cp := tape.next_child(rd, &it)
			if cp == .Not_Loaded { inf.failed, inf.refused = true, true; return }
			if cp != .Found { break }
			kt, kok := doc_child_key_token(rd, it, k_idx)
			if !kok { inf.failed = true; return }
			key_s, key_owned, key_ok := decode_token_text(doc, kt, text_buf, inf.allocator)
			if !key_ok { inf.failed = true; return }
			m_sum := inf_member(inf, a, p, key_s, grouped, .Any)
			if key_owned { delete(key_s, inf.allocator) }
			if !is_markup && is_scalar_node(doc, v_idx) {
				infer_leaf(inf, a, m_sum, doc, v_idx, text_buf)
			} else if !inf_push(inf, child_buf, Infer_Work{p = m_sum, node = v_idx}) { return }
		}
	}
	for i := len(child_buf) - 1; i >= 0; i -= 1 { if !inf_push(inf, stack, child_buf[i]) { return } }
}

@(private = "file")
infer_string_ranges :: #force_no_inline proc(inf: ^Inferred, p: ^Summary, doc: ^tape.Document, tok: tape.Token, text_buf: []u8) {
	s, owned, ok := decode_token_text(doc, tok, text_buf, inf.allocator)
	if !ok { inf.failed = true; return }
	chars := u64(kernel.count_chars(transmute([]u8)s))
	p.min_chars = chars if p.strings == 1 else min(p.min_chars, chars)
	p.max_chars = max(p.max_chars, chars)
	if owned { delete(s, inf.allocator) }
}

@(private = "file")
infer_leaf :: #force_inline proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, doc: ^tape.Document, at: tape.Node_Index, text_buf: []u8) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) { return }
	tok := doc.nodes[at]
	#partial switch tok.kind {
	case .String, .Plain:
		p.kinds += {.String}
		p.strings += 1
		if inf.ranges { infer_string_ranges(inf, p, doc, tok, text_buf) }
	case .Number:
		infer_number(inf, a, p, doc, at, tok, text_buf)
	case .True, .False:
		p.kinds += {.Bool}
	case .Null:
		p.kinds += {.Null}
	case .Bytes:
		p.kinds += {.String}
		p.strings += 1
		p.bytes = true
	}
}

@(private = "file")
Plain_Number :: enum u8 { Slow, Int, Float }

// Single-pass classifier for plain decimal numbers (`^-?(0|[1-9][0-9]*)(\.[0-9]+)?$`).
// Non-zero fractional digits yield `.Float`; all-integer yields `.Int`; exponents/trailing-zero fractions/other forms fall back to `.Slow`.
@(private = "file")
classify_plain_number :: #force_inline proc "contextless" (s: string) -> Plain_Number {
	n := len(s)
	if n == 0 { return .Slow }
	i := 1 if s[0] == '-' else 0
	if i >= n { return .Slow }
	if s[i] == '0' {
		i += 1
		if i == n { return .Int }
		if s[i] != '.' { return .Slow }
	} else {
		if s[i] < '1' || s[i] > '9' { return .Slow }
		i += 1
		for i < n && s[i] >= '0' && s[i] <= '9' { i += 1 }
		if i == n { return .Int }
		if s[i] != '.' { return .Slow }
	}
	i += 1
	if i >= n { return .Slow }
	nonzero := false
	for ; i < n; i += 1 {
		c := s[i]
		if c < '0' || c > '9' { return .Slow }
		if c != '0' { nonzero = true }
	}
	return .Float if nonzero else .Int
}

@(private = "file", cold)
infer_number_slow :: #force_no_inline proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, doc: ^tape.Document, at: tape.Node_Index, text_buf: []u8) {
	v := rules.Value(rules.Node_Ref{doc, at})
	txt, owned, ok := rules.value_number_text(v, text_buf, inf.allocator)
	defer if owned { delete(txt, inf.allocator) }
	whole := false
	if ok {
		whole = spell.decimal_integral(spell.decimal_parse(txt))
	} else {
		noted := hook.Refused_Gate{backing = inf.allocator}
		txt2, owned2, ok2 := rules.value_number_text(v, text_buf, hook.refused_gate(&noted))
		if owned2 { delete(txt2, inf.allocator) }
		if !ok2 && noted.refused { inf.failed = true; return }
		p.unranged = true
	}
	p.kinds += {.Integer if whole else .Number}
	if inf.ranges && ok && !p.unranged { widen_range_one(inf, a, p, txt) }
}

@(private = "file")
infer_number :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, doc: ^tape.Document, at: tape.Node_Index, tok: tape.Token, text_buf: []u8) {
	if .Held not_in doc.flags && (doc.format == nil || .Binary not_in doc.format.caps) &&
		tok.spelling & tape.SPELLING_DECODE == 0 &&
		tok.lo <= u64(len(doc.src)) && u64(tok.n) <= u64(len(doc.src)) - tok.lo {
		raw := string(doc.src[tok.lo:][:tok.n])
		if kind := classify_plain_number(raw); kind != .Slow {
			p.kinds += {.Integer if kind == .Int else .Number}
			if inf.ranges && !p.unranged { widen_range_one(inf, a, p, raw) }
			return
		}
	}
	infer_number_slow(inf, a, p, doc, at, text_buf)
}

@(private = "file")
widen_range_one :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, val: string) {
	if !p.ranged {
		cp, err := strings.clone(val, a)
		if err != nil { inf.failed = true; return }
		p.low, p.high, p.ranged = cp, cp, true
		return
	}
	d := spell.decimal_parse(val)
	if spell.decimal_compare(d, spell.decimal_parse(p.low)) < 0 {
		cp, err := strings.clone(val, a)
		if err != nil { inf.failed = true; return }
		p.low = cp
	} else if spell.decimal_compare(d, spell.decimal_parse(p.high)) > 0 {
		cp, err := strings.clone(val, a)
		if err != nil { inf.failed = true; return }
		p.high = cp
	}
}

@(private)
widen_range :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, low, high: string) {
	if !p.ranged || spell.decimal_compare(spell.decimal_parse(low), spell.decimal_parse(p.low)) < 0 {
		cp, err := strings.clone(low, a)
		if err != nil { inf.failed = true; return }
		p.low = cp
	}
	if !p.ranged || spell.decimal_compare(spell.decimal_parse(high), spell.decimal_parse(p.high)) > 0 {
		cp, err := strings.clone(high, a)
		if err != nil { inf.failed = true; return }
		p.high = cp
	}
	p.ranged = true
}

@(private = "file")
inf_member :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, name: string, grouped: bool, node: rules.Markup_Node) -> ^Summary {
	if p.collapsed { return inf_child(inf, a, &p.values) }
	if p.forms != {} { p.forms &= forms_of(name) }
	found := -1
	n := len(p.members)
	for k in 0 ..< n {
		i := p.hint + k
		if i >= n { i -= n }
		if p.members[i].name == name { found = i; break }
	}
	if found < 0 {
		if len(p.members) == MAX_NAMES {
			collapse_iterative(inf, a, p)
			return inf_child(inf, a, &p.values)
		}
		text, cerr := strings.clone(name, a)
		if cerr != nil { inf.failed = true; return &inf.trash }
		if !inf_push(inf, &p.members, Member_Seen{name = text, at = inf_fresh(inf, a), markup = node, ordinal = inf.seq}) { return &inf.trash }
		inf.seq += 1
		found = n
		n += 1
	}
	m := &p.members[found]
	p.hint = found + 1 if found + 1 < n else 0
	m.attributed ||= node == .Attribute
	if m.last != p.objects {
		m.count, m.last = m.count + 1, p.objects
	} else if node == .Any && m.last_node == .Any {
		m.collected ||= grouped
	}
	if m.markup != node { m.markup = .Any }
	m.last_node = node
	return m.at
}

@(private = "file")
forms_of :: proc "contextless" (name: string) -> (forms: bit_set[Key_Form]) {
	digits := name[1:] if len(name) > 0 && name[0] == '-' else name
	if len(digits) > 0 {
		all_d := true
		for c in transmute([]u8)digits { if c < '0' || c > '9' { all_d = false; break } }
		if all_d { forms += {.Integer} }
	}
	if len(name) == 36 && name[8] == '-' && name[13] == '-' && name[18] == '-' && name[23] == '-' {
		uuid := true
		for c, i in transmute([]u8)name {
			uuid &&= i == 8 || i == 13 || i == 18 || i == 23 || '0' <= c && c <= '9' || 'a' <= c && c <= 'f' || 'A' <= c && c <= 'F'
		}
		if uuid { forms += {.Uuid} }
	}
	return
}
