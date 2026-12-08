package mock_tape

import "core:slice"
import "stury:lib/core/tape"

// Lightweight recursive-descent JSON-like parser into `tape.Document` or `Doc_Builder`.
// Supports optional `//` comment facts (`.Comment`, `.Comment_Foot`, `.Comment_Inline`), lax number tokens,
// and container child-count overflow entries.

Json_Parse_Options :: struct {
	comments:             bool,
	lax_numbers:          bool,
	spell_numbers:        bool,
	plus_number_spelling: u16,
	require_eof:          bool,
	rules:                ^tape.Rules,
}

@(private = "file")
Byte_Span :: struct {
	lo, hi: u64,
}

@(private = "file")
Json_Parser :: struct {
	src:        []u8,
	pos:        u64,
	end:        u64,
	nodes:      ^[dynamic]tape.Node,
	facts:      ^[dynamic]tape.Fact,
	counts:     ^[dynamic]tape.Child_Count,
	present:    ^tape.Facts,
	pending:    [dynamic]Byte_Span,
	root_close: u64,
	opts:       Json_Parse_Options,
	rules:      ^tape.Rules,
	err:        tape.Error,
}

@(private = "file")
jp_skip_ws :: proc(p: ^Json_Parser) {
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p.pos += 1
			continue
		}
		if p.opts.comments && c == '/' && p.pos + 1 < p.end && p.src[p.pos + 1] == '/' {
			lo := p.pos
			for p.pos < p.end && p.src[p.pos] != '\n' {
				p.pos += 1
			}
			hi := p.pos - (1 if p.pos > lo && p.src[p.pos - 1] == '\r' else 0)
			append(&p.pending, Byte_Span{lo, hi})
			continue
		}
		break
	}
}

@(private = "file")
jp_attach_comments :: proc(p: ^Json_Parser, node: tape.Node_Index, kind: tape.Fact_Kind) {
	if !p.opts.comments || len(p.pending) == 0 {
		return
	}
	for r in p.pending {
		append(p.facts, tape.Fact{
			lo       = r.lo,
			node     = node,
			n        = u32(r.hi - r.lo),
			spelling = tape.fact_spelling(2, 0),
			kind     = kind,
		})
		p.present^ += {kind}
	}
	clear(&p.pending)
}

@(private = "file")
jp_take_inline_comment :: proc(p: ^Json_Parser, node: tape.Node_Index) {
	if !p.opts.comments {
		return
	}
	save := p.pos
	for p.pos < p.end && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
		p.pos += 1
	}
	if p.pos + 1 < p.end && p.src[p.pos] == '/' && p.src[p.pos + 1] == '/' {
		lo := p.pos
		for p.pos < p.end && p.src[p.pos] != '\n' {
			p.pos += 1
		}
		hi := p.pos - (1 if p.pos > lo && p.src[p.pos - 1] == '\r' else 0)
		append(p.facts, tape.Fact{
			lo       = lo,
			node     = node,
			n        = u32(hi - lo),
			spelling = tape.fact_spelling(2, 0),
			kind     = .Comment_Inline,
		})
		p.present^ += {.Comment_Inline}
		return
	}
	p.pos = save
}

@(private = "file")
jp_parse_string :: proc(p: ^Json_Parser, role: tape.Role) -> (tape.Node, bool) {
	if p.pos >= p.end || p.src[p.pos] != '"' {
		p.err = tape.Fault{at = p.pos, rules = p.rules, kind = .Bad_Char}
		return {}, false
	}
	p.pos += 1
	lo := p.pos
	sp := tape.SPELLING_QUOTED
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == '"' {
			n := u32(p.pos - lo)
			p.pos += 1
			return tape.Node{lo = lo, n = n, kind = .String, role = role, spelling = sp}, true
		}
		if c == '\\' {
			sp |= tape.SPELLING_DECODE
			p.pos += 2
			if p.pos > p.end {
				p.err = tape.Fault{at = p.end, rules = p.rules, kind = .Truncated}
				return {}, false
			}
			continue
		}
		p.pos += 1
	}
	p.err = tape.Fault{at = p.end, rules = p.rules, kind = .Truncated}
	return {}, false
}

@(private = "file")
jp_parse_container :: proc(p: ^Json_Parser, idx: tape.Node_Index, kind: tape.Kind) -> (tape.Node_Index, bool) {
	is_obj := kind == .Object
	close_ch: u8 = '}' if is_obj else ']'
	lo := p.pos
	p.pos += 1
	append(p.nodes, tape.Node{lo = lo, n = 1, kind = kind, role = .Value})
	jp_attach_comments(p, idx, .Comment)
	count := 0
	jp_skip_ws(p)
	if p.pos < p.end && p.src[p.pos] == close_ch {
		jp_attach_comments(p, idx, .Comment_Foot)
		p.pos += 1
	} else {
		for {
			if is_obj {
				jp_skip_ws(p)
				knode, kok := jp_parse_string(p, .Key)
				if !kok {
					return tape.NO_NODE, false
				}
				append(p.nodes, knode)
				for p.pos < p.end && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t' || p.src[p.pos] == '\n' || p.src[p.pos] == '\r') {
					p.pos += 1
				}
				if p.pos >= p.end || p.src[p.pos] != ':' {
					p.err = tape.Fault{at = p.pos, rules = p.rules, kind = .Bad_Char}
					return tape.NO_NODE, false
				}
				p.pos += 1
			}
			vn, vok := jp_parse_val(p)
			if !vok {
				return tape.NO_NODE, false
			}
			count += 1
			if p.opts.comments {
				for p.pos < p.end && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
					p.pos += 1
				}
				if p.pos < p.end && p.src[p.pos] == ',' {
					p.pos += 1
					jp_take_inline_comment(p, vn)
					continue
				}
				jp_take_inline_comment(p, vn)
				jp_skip_ws(p)
			} else {
				jp_skip_ws(p)
				if p.pos < p.end && p.src[p.pos] == ',' {
					p.pos += 1
					continue
				}
			}
			if p.pos < p.end && p.src[p.pos] == close_ch {
				jp_attach_comments(p, idx, .Comment_Foot)
				p.pos += 1
				break
			}
			p.err = tape.Fault{at = p.pos, rules = p.rules, kind = .Bad_Char}
			return tape.NO_NODE, false
		}
	}
	p.nodes[idx].n = u32(len(p.nodes)) - u32(idx)
	p.nodes[idx].spelling = u16(min(count, int(tape.MAX_CHILDREN)))
	if count >= int(tape.MAX_CHILDREN) {
		append(p.counts, tape.Child_Count{node = idx, count = u32(count)})
	}
	p.root_close = p.pos
	return idx, true
}

@(private = "file")
jp_parse_val :: proc(p: ^Json_Parser) -> (tape.Node_Index, bool) {
	jp_skip_ws(p)
	if p.pos >= p.end {
		p.err = tape.Fault{at = p.pos, rules = p.rules, kind = .Truncated}
		return tape.NO_NODE, false
	}
	idx := tape.Node_Index(len(p.nodes))
	switch p.src[p.pos] {
	case '{':
		return jp_parse_container(p, idx, .Object)
	case '[':
		return jp_parse_container(p, idx, .Array)
	case '"':
		sn, sok := jp_parse_string(p, .Value)
		if !sok {
			return tape.NO_NODE, false
		}
		append(p.nodes, sn)
		jp_attach_comments(p, idx, .Comment)
		p.root_close = p.pos
		return idx, true
	case 't', 'f', 'n':
		words := [3]string{"true", "false", "null"}
		kinds := [3]tape.Kind{.True, .False, .Null}
		for w, i in words {
			if p.pos + u64(len(w)) <= p.end && string(p.src[p.pos:][:len(w)]) == w {
				append(p.nodes, tape.Node{lo = p.pos, n = u32(len(w)), kind = kinds[i], role = .Value})
				jp_attach_comments(p, idx, .Comment)
				p.pos += u64(len(w))
				p.root_close = p.pos
				return idx, true
			}
		}
	case '-', '0' ..= '9':
		if !p.opts.lax_numbers {
			lo := p.pos
			if p.src[p.pos] == '-' {
				p.pos += 1
			}
			has_point, has_exp := false, false
			for p.pos < p.end {
				b := p.src[p.pos]
				if (b >= '0' && b <= '9') || b == '.' || b == 'e' || b == 'E' || b == '+' || b == '-' {
					if b == '.' { has_point = true }
					if b == 'e' || b == 'E' { has_exp = true }
					p.pos += 1
				} else {
					break
				}
			}
			sp: u16
			if p.opts.spell_numbers {
				if has_point { sp |= tape.NUMBER_POINT }
				if has_exp { sp |= tape.NUMBER_EXP }
			}
			append(p.nodes, tape.Node{lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value, spelling = sp})
			jp_attach_comments(p, idx, .Comment)
			p.root_close = p.pos
			return idx, true
		}
	}
	if p.opts.lax_numbers {
		lo := p.pos
		has_point, has_exp := false, false
		has_plus := p.src[p.pos] == '+'
		for p.pos < p.end {
			b := p.src[p.pos]
			if b == ',' || b == ']' || b == '}' || b == ' ' || b == '\t' || b == '\r' || b == '\n' {
				break
			}
			if b == '.' { has_point = true }
			if b == 'e' || b == 'E' { has_exp = true }
			p.pos += 1
		}
		if p.pos > lo {
			sp := p.opts.plus_number_spelling if has_plus else u16(0)
			if !has_plus && p.opts.spell_numbers {
				if has_point { sp |= tape.NUMBER_POINT }
				if has_exp { sp |= tape.NUMBER_EXP }
			}
			append(p.nodes, tape.Node{lo = lo, n = u32(p.pos - lo), kind = .Number, role = .Value, spelling = sp})
			jp_attach_comments(p, idx, .Comment)
			p.root_close = p.pos
			return idx, true
		}
	}
	p.err = tape.Fault{at = p.pos, rules = p.rules, kind = .Bad_Char}
	return tape.NO_NODE, false
}

@(private = "file")
jp_run :: proc(
	src: []u8,
	nodes: ^[dynamic]tape.Node,
	facts: ^[dynamic]tape.Fact,
	counts: ^[dynamic]tape.Child_Count,
	present: ^tape.Facts,
	opts: Json_Parse_Options,
	alloc := context.allocator,
) -> (root_close: u64, err: tape.Error) {
	p := Json_Parser {
		src     = src,
		end     = u64(len(src)),
		nodes   = nodes,
		facts   = facts,
		counts  = counts,
		present = present,
		opts    = opts,
		rules   = opts.rules if opts.rules != nil else &RULES,
	}
	if opts.comments {
		p.pending = make([dynamic]Byte_Span, 0, 4, alloc) or_return
	}
	defer delete(p.pending)
	if _, ok := jp_parse_val(&p); !ok {
		return 0, p.err
	}
	if opts.require_eof {
		jp_skip_ws(&p)
		if p.pos < p.end {
			return 0, tape.Fault{at = p.pos, rules = p.rules, kind = .Bad_Char}
		}
	}
	if len(facts^) > 1 {
		slice.stable_sort_by(facts[:], proc(a, b: tape.Fact) -> bool {
			return a.node < b.node
		})
	}
	return p.root_close, nil
}

// Parses `src` directly into a standalone `tape.Document` (owned by `alloc`, destroyed via `tape.destroy_document`).
parse_json_doc :: proc(
	src: []u8,
	format: ^tape.Format,
	alloc := context.allocator,
	opts := Json_Parse_Options{},
) -> (doc: tape.Document, err: tape.Error) {
	nodes := make([dynamic]tape.Node, 0, 16, alloc) or_return
	facts := make([dynamic]tape.Fact, 0, 4 if opts.comments else 0, alloc) or_return
	counts := make([dynamic]tape.Child_Count, 0, 2, alloc) or_return
	defer if err != nil {
		delete(nodes)
		delete(facts)
		delete(counts)
	}
	present: tape.Facts
	root_close := jp_run(src, &nodes, &facts, &counts, &present, opts, alloc) or_return
	n_slice := nodes[:] if len(nodes) > 0 else nil
	if n_slice == nil { delete(nodes) }
	f_slice := facts[:] if len(facts) > 0 else nil
	if f_slice == nil { delete(facts) }
	c_slice := counts[:] if len(counts) > 0 else nil
	if c_slice == nil { delete(counts) }
	return tape.Document{
		src        = src,
		nodes      = n_slice,
		facts      = f_slice,
		counts     = c_slice,
		format     = format,
		root_close = root_close,
		present    = present,
		allocator  = alloc,
	}, nil
}

// Parses `text` into a `Doc_Builder` (copying `text` into `ds.src` and finalizing `ds.doc`).
parse_json :: proc(
	text: string,
	format: ^tape.Format = nil,
	opts := Json_Parse_Options{lax_numbers = true, spell_numbers = true},
	flags := tape.Doc_Flags{},
	alloc := context.allocator,
) -> (ds: Doc_Builder, ok: bool) {
	init(&ds, format, flags, alloc)
	append(&ds.src, text)
	if _, err := jp_run(ds.src[:], &ds.nodes, &ds.facts, &ds.counts, &ds.present, opts, alloc); err != nil {
		destroy(&ds)
		return {}, false
	}
	finalize(&ds, format)
	return ds, true
}
