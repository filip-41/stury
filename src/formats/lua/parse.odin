package lua

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Strictly iterative, depth-bounded parser and tree walker for data-only Lua 5.4 configs.
// Zero recursion: safe inside 1 MiB stacks at `tape.DEFAULT_DEPTH` (10,000).

@(private)
NIL :: max(u32)

@(private)
STYLE_BLOCK :: u16(0) << 13
@(private)
STYLE_FLOW :: u16(1) << 13

@(private)
Lua_Comment :: struct {
	lo:       u32,
	n:        u32,
	spelling: u16,
}

@(private)
Lua_Notes :: struct {
	head, heads:   u32,
	foot, foots:   u32,
	inline:        Lua_Comment,
}

@(private)
Lua_Node :: struct {
	key:       tape.Token,
	value:     tape.Token,
	first:     u32,
	last:      u32,
	next:      u32,
	parent:    u32,
	notes:     u32, // 1-based index into `tree.notes`, or 0
	close_end: u64, // byte offset just past `}` for tables
	has_keyed: bool,
	has_pos:   bool,
}

@(private)
Lua_Tree :: struct {
	nodes:     [dynamic]Lua_Node,
	notes:     [dynamic]Lua_Notes,
	comments:  [dynamic]Lua_Comment,
	root_id:   u32,
	root_end:  u64,
	allocator: runtime.Allocator,
}

@(private)
Parser :: struct {
	src:          []u8,
	pos:          int,
	n:            int,
	depth_cap:    u32,
	nodes_cap:    u64,
	nodes_used:   u64,
	steps_left:   u64,
	track_steps:  bool,
	allow_utf8:   bool,
	refuse_dups:  bool,
	collect_tree: bool,
	seed:         u64,
	tolerated:    bool,
	fail:         hook.Walk_Result,
	tree:         Lua_Tree,
	pending:      [dynamic]Lua_Comment,
	key_buf:      [dynamic]u8,
	allocator:    runtime.Allocator,
}

@(private = "file")
Parse_Frame :: struct {
	node_id:    u32,
	open_line:  int,
	first_line: bool,
	saw_entry:  bool,
	last_child: u32,
	arr_idx:    u64,
	dup_seen:   map[string]struct{},
}

@(private = "file")
parser_fail :: #force_inline proc "contextless" (p: ^Parser, at: int, code: tape.Fault_Kind, detail: Detail) -> bool {
	p.fail = hook.bad(at, code, detail)
	return false
}

@(private)
parser_destroy :: proc(p: ^Parser) {
	delete(p.tree.nodes)
	delete(p.tree.notes)
	delete(p.tree.comments)
	delete(p.pending)
	delete(p.key_buf)
}

@(private)
parser_init :: proc(p: ^Parser, src: []u8, opts: Options, alloc: runtime.Allocator, collect_tree := true) -> bool {
	p^ = {
		src          = src,
		pos          = spell.bom_length(src),
		n            = len(src),
		depth_cap    = u32(min(tape.read_depth(opts), u64(max(u32)))),
		nodes_cap    = u64(opts.budget.nodes),
		steps_left   = tape.read_steps(opts),
		track_steps  = opts.budget.steps != 0,
		allow_utf8   = .Invalid_Utf8 in opts.tolerate,
		refuse_dups  = opts.dups == .Refuse,
		collect_tree = collect_tree,
		seed         = opts.seed,
		allocator    = alloc,
	}
	p.tree.allocator = alloc
	e: runtime.Allocator_Error
	if collect_tree {
		p.tree.nodes, e = make([dynamic]Lua_Node, 0, 8, alloc)
		if e != nil { return false }
		p.tree.notes, e = make([dynamic]Lua_Notes, 0, 4, alloc)
		if e != nil { return false }
		p.tree.comments, e = make([dynamic]Lua_Comment, 0, 4, alloc)
		if e != nil { return false }
		p.pending, e = make([dynamic]Lua_Comment, 0, 4, alloc)
		if e != nil { return false }
	}
	if collect_tree || p.refuse_dups {
		p.key_buf, e = make([dynamic]u8, 0, 32, alloc)
		if e != nil { return false }
	}
	return true
}

@(private = "file")
alloc_node :: proc(p: ^Parser, nd: Lua_Node, extra_nodes: u64 = 0) -> (id: u32, ok: bool) {
	if p.nodes_cap != 0 {
		cost := 1 + extra_nodes
		if nd.key.role == .Key {
			cost += 1
		}
		p.nodes_used += cost
		if p.nodes_used > p.nodes_cap {
			p.fail = hook.walk_result(u64(p.pos), hook.WALK_NODES)
			return 0, false
		}
	}
	if p.track_steps {
		if p.steps_left == 0 {
			p.fail = hook.walk_result(u64(p.pos), hook.WALK_STEPS)
			return 0, false
		}
		p.steps_left -= 1
	}
	if !p.collect_tree {
		return 0, true
	}
	id = u32(len(p.tree.nodes))
	_, err := append(&p.tree.nodes, nd)
	if err != nil {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
		return 0, false
	}
	return id, true
}

@(private = "file")
ensure_notes :: proc(p: ^Parser, id: u32) -> (ptr: ^Lua_Notes, ok: bool) #no_bounds_check {
	nd := &p.tree.nodes[id]
	if nd.notes == 0 {
		idx := u32(len(p.tree.notes))
		_, err := append(&p.tree.notes, Lua_Notes{})
		if err != nil {
			p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
			return nil, false
		}
		nd.notes = idx + 1
	}
	return &p.tree.notes[nd.notes - 1], true
}

@(private = "file")
flush_comments :: proc(p: ^Parser, node_id: u32, collect_comments, is_foot: bool) -> bool {
	if !collect_comments || !p.collect_tree || len(p.pending) == 0 {
		if p.collect_tree { clear(&p.pending) }
		return true
	}
	nt, ok := ensure_notes(p, node_id)
	if !ok {
		return false
	}
	start := u32(len(p.tree.comments))
	_, err := append(&p.tree.comments, ..p.pending[:])
	if err != nil {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
		return false
	}
	if is_foot {
		if nt.foots == 0 { nt.foot = start }
		nt.foots += u32(len(p.pending))
	} else {
		if nt.heads == 0 { nt.head = start }
		nt.heads += u32(len(p.pending))
	}
	clear(&p.pending)
	return true
}

@(private = "file")
flush_head_comments :: #force_inline proc(p: ^Parser, node_id: u32, collect_comments: bool) -> bool {
	return flush_comments(p, node_id, collect_comments, false)
}

@(private = "file")
flush_foot_comments :: #force_inline proc(p: ^Parser, node_id: u32, collect_comments: bool) -> bool {
	return flush_comments(p, node_id, collect_comments, true)
}

@(private = "file")
attach_inline_comment :: proc(p: ^Parser, node_id: u32, c: Lua_Comment, collect_comments: bool) -> bool {
	if !collect_comments || !p.collect_tree {
		return true
	}
	nt, ok := ensure_notes(p, node_id)
	if !ok {
		return false
	}
	if nt.inline.n == 0 {
		nt.inline = c
	}
	return true
}

// Skips whitespace and `--` / `--[=[...]=]` comments, appending comments to `p.pending`.
// Returns `saw_nl` if at least one newline was crossed since starting.
@(private = "file")
skip_ws_comments :: proc(p: ^Parser, collect_comments: bool) -> (saw_nl: bool, ok: bool) #no_bounds_check {
	src := p.src
	n := p.n
	for p.pos < n {
		b := src[p.pos]
		if is_lua_ws(b) {
			if b == '\n' || b == '\r' {
				saw_nl = true
			}
			p.pos += 1
			continue
		}
		if b == '-' && p.pos + 1 < n && src[p.pos + 1] == '-' {
			c_lo := p.pos
			p.pos += 2
			if eq, olen, is_long := match_long_open(src, p.pos); is_long {
				p.pos += olen
				base := raw_data(src)
				end_p := base[n:]
				closed := false
				for p.pos < n {
					ch := src[p.pos]
					if ch == '\n' || ch == '\r' {
						saw_nl = true
					}
					if ch == ']' && p.pos + eq + 1 < n {
						match := true
						for k in 0 ..< eq {
							if src[p.pos + 1 + k] != '=' {
								match = false
								break
							}
						}
						if match && src[p.pos + eq + 1] == ']' {
							p.pos += eq + 2
							closed = true
							break
						}
					}
					if ch >= 0x80 {
						next_p, v := config.step_utf8_verdict(base, end_p, p.pos, n, p.allow_utf8, &p.tolerated, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
						if v != 0 {
							p.fail = v
							return saw_nl, false
						}
						p.pos = next_p
						continue
					}
					p.pos += 1
				}
				if !closed {
					return saw_nl, parser_fail(p, n, .Truncated, .Open_Comment)
				}
				if collect_comments {
					if 2 + olen > 255 || eq + 2 > 255 {
						return saw_nl, parser_fail(p, c_lo, .Bad_Char, .Bad_Syntax)
					}
					lead := u8(2 + olen)
					tail := u8(eq + 2)
					if _, aerr := append(&p.pending, Lua_Comment{
						lo       = u32(c_lo),
						n        = u32(p.pos - c_lo),
						spelling = tape.fact_spelling(lead, tail),
					}); aerr != nil {
						p.fail = hook.walk_result(u64(c_lo), hook.WALK_NO_MEMORY)
						return saw_nl, false
					}
				}
				continue
			}
			// Line comment `-- ...`.
			ce, bad_at, truncated, tol, cok := config.scan_comment_line(src, p.pos, p.allow_utf8)
			if !cok {
				p.fail = hook.bad(n if truncated else bad_at, .Truncated if truncated else .Bad_Char, Detail.Cut_Utf8 if truncated else .Invalid_Utf8)
				return saw_nl, false
			}
			p.tolerated ||= tol
			if collect_comments {
				if _, aerr := append(&p.pending, Lua_Comment{
					lo       = u32(c_lo),
					n        = u32(ce - c_lo),
					spelling = tape.fact_spelling(2, 0),
				}); aerr != nil {
					p.fail = hook.walk_result(u64(c_lo), hook.WALK_NO_MEMORY)
					return saw_nl, false
				}
			}
			p.pos = ce
			continue
		}
		break
	}
	return saw_nl, true
}

// Consumes an optional same-line `-- ...` inline comment immediately after an entry/value.
@(private = "file")
try_inline_comment :: proc(p: ^Parser, node_id: u32, collect_comments: bool) -> bool #no_bounds_check {
	src := p.src
	n := p.n
	q := p.pos
	for q < n && (src[q] == ' ' || src[q] == '\t') {
		q += 1
	}
	if q + 1 < n && src[q] == '-' && src[q + 1] == '-' {
		// Do not swallow a long block comment as inline if it spans multiple lines.
		if _, _, is_long := match_long_open(src, q + 2); is_long {
			return true
		}
		ce, bad_at, truncated, tol, cok := config.scan_comment_line(src, q + 2, p.allow_utf8)
		if !cok {
			p.fail = hook.bad(n if truncated else bad_at, .Truncated if truncated else .Bad_Char, Detail.Cut_Utf8 if truncated else .Invalid_Utf8)
			return false
		}
		p.tolerated ||= tol
		p.pos = ce
		return attach_inline_comment(p, node_id, Lua_Comment{
			lo       = u32(q),
			n        = u32(ce - q),
			spelling = tape.fact_spelling(2, 0),
		}, collect_comments)
	}
	return true
}

// Scans a `'...'` or `"..."` quoted string starting at `p.pos`, validating all Lua 5.4 escapes and UTF-8.
@(private = "file")
scan_quoted_string :: proc(p: ^Parser, role: tape.Role) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	src := p.src
	n := p.n
	base := raw_data(src)
	end_p := base[n:]
	quote := src[p.pos]
	pay_lo := p.pos + 1
	p.pos = pay_lo
	has_escape := false
	has_lax := false
	has_non_ascii := false
	esc_buf: [4]u8 = ---
	for {
		if p.pos >= n {
			return {}, parser_fail(p, n, .Truncated, .Open_String)
		}
		b := src[p.pos]
		if b == quote {
			pay_hi := p.pos
			p.pos += 1
			qstyle := tape.Style.Double if quote == '"' else tape.Style.Single
			sp := tape.SPELLING_QUOTED | tape.text_style_bits(qstyle)
			if has_escape {
				sp |= tape.SPELLING_DECODE
			}
			if has_lax {
				sp |= tape.SPELLING_LAX
			}
			if !has_non_ascii && !has_escape {
				sp |= tape.SPELLING_ASCII
			}
			return tape.Token{lo = u64(pay_lo), n = u32(pay_hi - pay_lo), kind = .String, role = role, spelling = sp}, true
		}
		if b == '\n' || b == '\r' {
			return {}, parser_fail(p, p.pos, .Bad_Char, .Open_String)
		}
		if b == '\\' {
			has_escape = true
			out_n, step, is_raw, is_cut, eok := decode_lua_escape(base[p.pos:], n - p.pos, &esc_buf)
			if !eok {
				if is_cut {
					return {}, parser_fail(p, n, .Truncated, .Cut_Escape)
				}
				return {}, parser_fail(p, p.pos, .Bad_Escape, .Bad_Escape)
			}
			if is_raw && out_n == 1 && esc_buf[0] >= 0x80 {
				has_non_ascii = true
				// Validate `\ddd` / `\xHH` raw byte sequences as UTF-8 unless `Tolerance.Invalid_Utf8`.
				if !p.allow_utf8 {
					// Collect consecutive raw `\ddd`/`\xHH` escapes along with each escape's end offset
					// so `p.pos` advances strictly by the bytes `kernel.utf8_step` actually consumed.
					seq_buf: [4]u8
					ends: [4]int
					seq_n := 1
					seq_buf[0] = esc_buf[0]
					ends[0] = p.pos + step
					q := p.pos + step
					for seq_n < 4 && q < n && src[q] == '\\' {
						on2, st2, ir2, _, ok2 := decode_lua_escape(base[q:], n - q, &esc_buf)
						if !ok2 || !ir2 || on2 != 1 {
							break
						}
						seq_buf[seq_n] = esc_buf[0]
						q += st2
						ends[seq_n] = q
						seq_n += 1
					}
					next_ptr, st := kernel.utf8_step(raw_data(seq_buf[:]), raw_data(seq_buf[seq_n:]))
					if st != .Ok {
						return {}, parser_fail(p, p.pos, .Bad_Char, .Invalid_Utf8)
					}
					consumed := intrinsics.ptr_sub(next_ptr, raw_data(seq_buf[:]))
					if consumed <= 0 || consumed > seq_n {
						return {}, parser_fail(p, p.pos, .Bad_Char, .Invalid_Utf8)
					}
					p.pos = ends[consumed - 1]
					continue
				}
				has_lax = true
				p.tolerated = true
			}
			p.pos += step
			continue
		}
		if b >= 0x80 {
			has_non_ascii = true
			next_p, v := config.step_utf8_verdict(base, end_p, p.pos, n, p.allow_utf8, &has_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
			if v != 0 {
				p.fail = v
				return {}, false
			}
			p.tolerated ||= has_lax
			p.pos = next_p
			continue
		}
		p.pos += 1
	}
}

// Scans a `[=[...]=]` long bracket string starting at `p.pos`.
@(private = "file")
scan_long_string :: proc(p: ^Parser, eq, olen: int, role: tape.Role) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	src := p.src
	n := p.n
	base := raw_data(src)
	end_p := base[n:]
	pay_lo := p.pos + olen
	p.pos = pay_lo
	needs_decode := pay_lo < n && (src[pay_lo] == '\n' || src[pay_lo] == '\r')
	has_lax := false
	has_non_ascii := false
	for p.pos < n {
		b := src[p.pos]
		if b == ']' && p.pos + eq + 1 < n {
			match := true
			for k in 0 ..< eq {
				if src[p.pos + 1 + k] != '=' {
					match = false
					break
				}
			}
			if match && src[p.pos + eq + 1] == ']' {
				pay_hi := p.pos
				p.pos += eq + 2
				sp := SPELLING_LONG_BRACKET | tape.text_style_bits(.Literal)
				if needs_decode {
					sp |= tape.SPELLING_DECODE
				}
				if has_lax {
					sp |= tape.SPELLING_LAX
				}
				if !has_non_ascii && !needs_decode {
					sp |= tape.SPELLING_ASCII
				}
				return tape.Token{lo = u64(pay_lo), n = u32(pay_hi - pay_lo), kind = .String, role = role, spelling = sp}, true
			}
		}
		if b == '\r' || (b == '\n' && p.pos + 1 < n && src[p.pos + 1] == '\r') {
			needs_decode = true
		}
		if b >= 0x80 {
			has_non_ascii = true
			next_p, v := config.step_utf8_verdict(base, end_p, p.pos, n, p.allow_utf8, &has_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
			if v != 0 {
				p.fail = v
				return {}, false
			}
			p.tolerated ||= has_lax
			p.pos = next_p
			continue
		}
		p.pos += 1
	}
	return {}, parser_fail(p, n, .Truncated, .Open_String)
}

@(private = "file")
scan_ident :: proc "contextless" (src: []u8, pos: int) -> (lo, hi: int, s: string) #no_bounds_check {
	n := len(src)
	p := pos
	for p < n && is_ident_cont(src[p]) {
		p += 1
	}
	return pos, p, string(src[pos:p])
}

// Rejects binary operators or postfix calls immediately following a completed value expression.
@(private = "file")
check_no_expr_continuation :: proc(p: ^Parser, after_pos: int) -> bool #no_bounds_check {
	src := p.src
	n := p.n
	q := after_pos
	for q < n && (src[q] == ' ' || src[q] == '\t') {
		q += 1
	}
	if q >= n {
		return true
	}
	b := src[q]
	switch b {
	case '+', '*', '/', '%', '^', '#', '&', '|', '~', '<', '>', '(', ':':
		return parser_fail(p, q, .Bad_Char, .Code_Construct)
	case '.':
		if q + 1 < n && src[q + 1] == '.' {
			return parser_fail(p, q, .Bad_Char, .Code_Construct) // `..` concat
		}
	case '-':
		if q + 1 >= n || src[q + 1] != '-' {
			return parser_fail(p, q, .Bad_Char, .Code_Construct) // binary minus
		}
	case '=':
		if q + 1 < n && src[q + 1] == '=' {
			return parser_fail(p, q, .Bad_Char, .Code_Construct) // `==`
		}
	}
	return true
}

@(private = "file")
decode_key_for_dup :: proc(p: ^Parser, tok: tape.Token) -> (string, bool) {
	room := decode_room(p.src, tok, nil)
	if room <= int(tok.n) && tok.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX | SPELLING_INT_KEY | tape.SPELLING_PLACED) == 0 {
		return string(p.src[tok.lo:][:tok.n]), true
	}
	clear(&p.key_buf)
	if resize(&p.key_buf, max(room, 1)) != nil {
		p.fail = hook.walk_result(tok.lo, hook.WALK_NO_MEMORY)
		return "", false
	}
	s, ok := text_decoded(p.src, tok, p.key_buf[:], nil)
	if !ok {
		p.fail = hook.walk_result(tok.lo, hook.WALK_NO_MEMORY)
		return "", false
	}
	return s, true
}

@(private = "file")
record_dup_key :: proc(p: ^Parser, f: ^Parse_Frame, tok: tape.Token, at_pos: int) -> bool {
	if !p.refuse_dups {
		return true
	}
	ks, ok := decode_key_for_dup(p, tok)
	if !ok {
		return false
	}
	if ks in f.dup_seen {
		return parser_fail(p, at_pos, .Duplicate_Key, .Duplicate_Key)
	}
	cloned, err := strings.clone(ks, p.allocator)
	if err != nil {
		p.fail = hook.walk_result(u64(at_pos), hook.WALK_NO_MEMORY)
		return false
	}
	if f.dup_seen.allocator.procedure == nil {
		f.dup_seen.allocator = p.allocator
	}
	if rerr := reserve(&f.dup_seen, len(f.dup_seen) + 1); rerr != nil {
		delete(cloned, p.allocator)
		p.fail = hook.walk_result(u64(at_pos), hook.WALK_NO_MEMORY)
		return false
	}
	f.dup_seen[cloned] = {}
	return true
}

@(private = "file")
destroy_dup_set :: proc(m: ^map[string]struct{}, alloc: runtime.Allocator) {
	for k in m^ {
		delete(k, alloc)
	}
	delete(m^)
}

@(private = "file")
attach_child :: proc(p: ^Parser, parent_id, child_id: u32) #no_bounds_check {
	if !p.collect_tree {
		return
	}
	pn := &p.tree.nodes[parent_id]
	cn := &p.tree.nodes[child_id]
	cn.parent = parent_id
	cn.next = NIL
	if pn.first == NIL {
		pn.first = child_id
	} else {
		p.tree.nodes[pn.last].next = child_id
	}
	pn.last = child_id
}

@(private = "file")
parse_scalar_value :: proc(p: ^Parser) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	src := p.src
	n := p.n
	if p.pos >= n {
		return {}, parser_fail(p, n, .Truncated, .Bad_Syntax)
	}
	b := src[p.pos]
	if b == '"' || b == '\'' {
		tok, ok = scan_quoted_string(p, .Value)
		if !ok { return }
		if !check_no_expr_continuation(p, p.pos) { return {}, false }
		return tok, true
	}
	if b == '[' {
		if eq, olen, is_long := match_long_open(src, p.pos); is_long {
			tok, ok = scan_long_string(p, eq, olen, .Value)
			if !ok { return }
			if !check_no_expr_continuation(p, p.pos) { return {}, false }
			return tok, true
		}
		return {}, parser_fail(p, p.pos, .Bad_Char, .Bad_Syntax)
	}
	if is_digit(b) || b == '.' || b == '+' || b == '-' {
		lo := p.pos
		end, sp, _, nok := scan_number(src, lo)
		if !nok {
			return {}, parser_fail(p, lo, .Bad_Number, .Bad_Number)
		}
		if (sp & tape.NUMBER_KIND) != 0 || end - lo > 4 {
			num := lua_number(src, tape.Token{lo = u64(lo), n = u32(end - lo), kind = .Number, spelling = sp})
			if num.kind == .Wide {
				return {}, parser_fail(p, lo, .Bad_Number, .Bad_Number)
			}
			if num.kind == .Float {
				fv := transmute(f64)num.bits
				if math.is_nan(fv) || math.is_inf(fv) {
					return {}, parser_fail(p, lo, .Bad_Number, .Bad_Number)
				}
			}
		}
		p.pos = end
		if !check_no_expr_continuation(p, p.pos) { return {}, false }
		return tape.Token{lo = u64(lo), n = u32(end - lo), kind = .Number, role = .Value, spelling = sp}, true
	}
	if is_ident_start(b) {
		lo, hi, kw := scan_ident(src, p.pos)
		if kw == "nil" {
			p.pos = hi
			if !check_no_expr_continuation(p, p.pos) { return {}, false }
			return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = .Null, role = .Value}, true
		}
		if kw == "true" {
			p.pos = hi
			if !check_no_expr_continuation(p, p.pos) { return {}, false }
			return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = .True, role = .Value}, true
		}
		if kw == "false" {
			p.pos = hi
			if !check_no_expr_continuation(p, p.pos) { return {}, false }
			return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = .False, role = .Value}, true
		}
		// Reject `function`, `local`, control flow, calls, and variable refs.
		return {}, parser_fail(p, lo, .Bad_Char, .Code_Construct)
	}
	return {}, parser_fail(p, p.pos, .Bad_Char, .Code_Construct)
}

@(private = "file")
finalize_table_node :: proc(p: ^Parser, id: u32, close_end: u64, multi_line: bool) #no_bounds_check {
	if !p.collect_tree {
		return
	}
	nd := &p.tree.nodes[id]
	nd.close_end = close_end
	nd.value.n = u32(close_end - nd.value.lo - 1) if close_end > nd.value.lo else 0
	nd.value.spelling = STYLE_BLOCK if multi_line else STYLE_FLOW
	if nd.has_pos && !nd.has_keyed {
		nd.value.kind = .Array
	} else {
		nd.value.kind = .Object
		// Normalize any positional children inside a mixed table into 1-based `SPELLING_PLACED` keys.
		if nd.has_pos {
			idx := u64(1)
			for c := nd.first; c != NIL; c = p.tree.nodes[c].next {
				cn := &p.tree.nodes[c]
				if cn.key.role != .Key {
					cn.key = tape.Token{lo = idx, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
					idx += 1
				}
			}
		}
	}
}

// Parses a complete Lua 5.4 data-only config iteratively (zero recursion).
@(private)
parse_all :: proc(p: ^Parser, collect_comments: bool) -> bool #no_bounds_check {
	src := p.src
	n := p.n
	// Optional line-1 shebang `#!...`.
	if p.pos + 1 < n && src[p.pos] == '#' && src[p.pos + 1] == '!' {
		for p.pos < n && src[p.pos] != '\n' && src[p.pos] != '\r' {
			p.pos += 1
		}
		if p.pos < n {
			if src[p.pos] == '\r' && p.pos + 1 < n && src[p.pos + 1] == '\n' {
				p.pos += 2
			} else {
				p.pos += 1
			}
		}
	}

	if _, ok := skip_ws_comments(p, collect_comments); !ok {
		return false
	}

	// Empty or comment-only file -> empty `.Object`.
	if p.pos >= n {
		id, ok := alloc_node(p, Lua_Node{
			value     = {lo = 0, n = u32(n), kind = .Object, spelling = STYLE_BLOCK},
			first     = NIL,
			last      = NIL,
			next      = NIL,
			parent    = NIL,
			close_end = u64(n),
		})
		if !ok { return false }
		p.tree.root_id = id
		p.tree.root_end = u64(n)
		return flush_head_comments(p, id, collect_comments)
	}

	frames_buf: [64]Parse_Frame = ---
	frames := config.frame_stack_inline(frames_buf[:], p.allocator)
	defer {
		for i in 0 ..< frames.len {
			if p.refuse_dups {
				destroy_dup_set(&frames.data[i].dup_seen, p.allocator)
			}
		}
		config.frame_stack_destroy(&frames)
	}

	// Decide top-level mode: `return <expr> [;]` OR zero-or-more `<ident> = <expr> [;]`.
	is_return := false
	if is_ident_start(src[p.pos]) {
		lo, hi, kw := scan_ident(src, p.pos)
		if kw == "return" {
			is_return = true
			p.pos = hi
		} else if is_lua_keyword(kw) {
			return parser_fail(p, lo, .Bad_Char, .Code_Construct)
		}
	} else {
		return parser_fail(p, p.pos, .Bad_Char, .Code_Construct)
	}

	push_table_frame :: proc(p: ^Parser, frames: ^config.Frame_Stack(Parse_Frame), id: u32, open_pos: int) -> bool {
		if u32(frames.len) + 1 > p.depth_cap {
			p.fail = hook.walk_result(u64(open_pos), hook.WALK_TOO_DEEP)
			return false
		}
		if !config.frame_push(frames, Parse_Frame{node_id = id, open_line = open_pos, first_line = true}) {
			p.fail = hook.walk_result(u64(open_pos), hook.WALK_NO_MEMORY)
			return false
		}
		return true
	}

	close_table_frame :: proc(p: ^Parser, frames: ^config.Frame_Stack(Parse_Frame), collect_comments: bool) -> bool {
		f := &frames.data[frames.len - 1]
		close_end := u64(p.pos + 1)
		p.pos += 1
		multi := !f.first_line
		nid := f.node_id
		if !flush_foot_comments(p, nid, collect_comments) { return false }
		finalize_table_node(p, nid, close_end, multi)
		if p.refuse_dups { destroy_dup_set(&f.dup_seen, p.allocator) }
		frames.len -= 1
		if !try_inline_comment(p, nid, collect_comments) { return false }
		if frames.len > 0 {
			if !check_no_expr_continuation(p, p.pos) { return false }
		}
		return true
	}

	parse_and_attach_value :: proc(
		p: ^Parser, frames: ^config.Frame_Stack(Parse_Frame), f: ^Parse_Frame,
		key_tok: tape.Token, collect_comments: bool,
	) -> bool #no_bounds_check {
		if p.pos < p.n && p.src[p.pos] == '{' {
			open_pos := p.pos
			p.pos += 1
			tid, tok := alloc_node(p, Lua_Node{key = key_tok, value = {lo = u64(open_pos), kind = .Object}, first = NIL, last = NIL, next = NIL, parent = f.node_id})
			if !tok { return false }
			if !flush_head_comments(p, tid, collect_comments) { return false }
			attach_child(p, f.node_id, tid)
			f.last_child = tid
			f.saw_entry = true
			return push_table_frame(p, frames, tid, open_pos)
		}
		val_tok, vok := parse_scalar_value(p)
		if !vok { return false }
		sid, sok := alloc_node(p, Lua_Node{key = key_tok, value = val_tok, first = NIL, last = NIL, next = NIL, parent = f.node_id})
		if !sok { return false }
		if !flush_head_comments(p, sid, collect_comments) { return false }
		attach_child(p, f.node_id, sid)
		f.last_child = sid
		f.saw_entry = true
		return try_inline_comment(p, sid, collect_comments)
	}

	if is_return {
		if _, ok := skip_ws_comments(p, collect_comments); !ok {
			return false
		}
		if p.pos >= n || src[p.pos] != '{' {
			// Wait: what if `return 42` or `return "hello"` or `return true` or `return nil`?
			tok, ok := parse_scalar_value(p)
			if !ok { return false }
			id, aok := alloc_node(p, Lua_Node{value = tok, first = NIL, last = NIL, next = NIL, parent = NIL})
			if !aok { return false }
			if !flush_head_comments(p, id, collect_comments) { return false }
			if !try_inline_comment(p, id, collect_comments) { return false }
			p.tree.root_id = id
			if _, ok = skip_ws_comments(p, collect_comments); !ok { return false }
			if p.pos < n && src[p.pos] == ';' {
				p.pos += 1
				if _, ok = skip_ws_comments(p, collect_comments); !ok { return false }
			}
			if p.pos < n {
				return parser_fail(p, p.pos, .Bad_Char, .Trailing_Tokens)
			}
			p.tree.root_end = u64(n)
			return flush_foot_comments(p, id, collect_comments)
		}
		open_pos := p.pos
		p.pos += 1
		root_id, ok := alloc_node(p, Lua_Node{value = {lo = u64(open_pos), kind = .Object}, first = NIL, last = NIL, next = NIL, parent = NIL})
		if !ok { return false }
		if !flush_head_comments(p, root_id, collect_comments) { return false }
		p.tree.root_id = root_id
		if !push_table_frame(p, &frames, root_id, open_pos) { return false }
	} else {
		// Bare top-level `<ident> = <expr> [;]` statements wrapped in an implicit root `.Object`.
		root_id, ok := alloc_node(p, Lua_Node{value = {lo = 0, kind = .Object, spelling = STYLE_BLOCK}, first = NIL, last = NIL, next = NIL, parent = NIL, close_end = u64(n)})
		if !ok { return false }
		p.tree.root_id = root_id
		if !push_table_frame(p, &frames, root_id, -1) { return false }
	}

	// Main iterative loop parsing top-level assignments (open_line == -1) and `{ ... }` tables.
	for frames.len > 0 {
		f := &frames.data[frames.len - 1]
		saw_nl, wok := skip_ws_comments(p, collect_comments)
		if !wok { return false }
		if saw_nl {
			f.first_line = false
		}
		is_top_assign := f.open_line == -1

		if is_top_assign {
			if p.pos >= n {
				if !flush_foot_comments(p, f.node_id, collect_comments) { return false }
				if p.refuse_dups { destroy_dup_set(&f.dup_seen, p.allocator) }
				frames.len -= 1
				break
			}
			if src[p.pos] == ';' {
				p.pos += 1
				continue
			}
			if !is_ident_start(src[p.pos]) {
				return parser_fail(p, p.pos, .Bad_Char, .Code_Construct)
			}
			klo, khi, ident := scan_ident(src, p.pos)
			if ident == "return" {
				return parser_fail(p, klo, .Bad_Char, .Mixed_Top_Level)
			}
			if is_lua_keyword(ident) {
				return parser_fail(p, klo, .Bad_Char, .Code_Construct)
			}
			key_tok := tape.Token{lo = u64(klo), n = u32(khi - klo), kind = .String, role = .Key, spelling = tape.SPELLING_ASCII | tape.text_style_bits(.Plain)}
			if !record_dup_key(p, f, key_tok, klo) { return false }
			p.pos = khi
			if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
			if p.pos >= n || src[p.pos] != '=' {
				return parser_fail(p, p.pos, .Bad_Char, .Expected_Equals)
			}
			p.pos += 1
			if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
			if p.collect_tree { p.tree.nodes[f.node_id].has_keyed = true }
			if !parse_and_attach_value(p, &frames, f, key_tok, collect_comments) { return false }
			continue
		}

		// Inside `{ ... }` table constructor.
		if p.pos >= n {
			return parser_fail(p, n, .Truncated, .Open_Table)
		}
		if src[p.pos] == '}' {
			if !close_table_frame(p, &frames, collect_comments) { return false }
			continue
		}
		if f.saw_entry {
			if src[p.pos] == ',' || src[p.pos] == ';' {
				p.pos += 1
				if p.collect_tree && (f.last_child != 0 || p.tree.nodes[f.node_id].first != NIL) {
					if !try_inline_comment(p, f.last_child, collect_comments) { return false }
				}
				saw_nl2, wok2 := skip_ws_comments(p, collect_comments)
				if !wok2 { return false }
				if saw_nl2 { f.first_line = false }
				if p.pos >= n {
					return parser_fail(p, n, .Truncated, .Open_Table)
				}
				if src[p.pos] == '}' {
					if !close_table_frame(p, &frames, collect_comments) { return false }
					continue
				}
			} else {
				return parser_fail(p, p.pos, .Bad_Char, .Expected_Separator)
			}
		}

		// Parse table entry: `[key] = val` | `ident = val` | `val` (positional).
		key_tok: tape.Token
		has_key := false
		b := src[p.pos]
		if b == '[' {
			if _, _, is_long := match_long_open(src, p.pos); !is_long {
				has_key = true
				p.pos += 1
				if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
				if p.pos >= n {
					return parser_fail(p, n, .Truncated, .Bad_Table_Key)
				}
				kb := src[p.pos]
				if kb == '"' || kb == '\'' {
					kt, kok := scan_quoted_string(p, .Key)
					if !kok { return false }
					key_tok = kt
				} else if kb == '[' {
					if eq, olen, is_l := match_long_open(src, p.pos); is_l {
						kt, kok := scan_long_string(p, eq, olen, .Key)
						if !kok { return false }
						key_tok = kt
					} else {
						return parser_fail(p, p.pos, .Bad_Char, .Bad_Table_Key)
					}
				} else if is_digit(kb) || kb == '+' || kb == '-' {
					klo := p.pos
					kend, ksp, is_int, nok := scan_number(src, klo)
					if !nok || !is_int {
						return parser_fail(p, klo, .Bad_Char, .Bad_Table_Key)
					}
					if kend - klo > 32 {
						return parser_fail(p, klo, .Bad_Number, .Bad_Number)
					}
					kn := lua_number(src, tape.Token{lo = u64(klo), n = u32(kend - klo), kind = .Number, spelling = ksp})
					if kn.kind != .Int && kn.kind != .Uint {
						return parser_fail(p, klo, .Bad_Number, .Bad_Number)
					}
					p.pos = kend
					key_tok = tape.Token{lo = u64(klo), n = u32(kend - klo), kind = .String, role = .Key, spelling = ksp | SPELLING_INT_KEY | tape.SPELLING_DECODE}
				} else {
					return parser_fail(p, p.pos, .Bad_Char, .Bad_Table_Key)
				}
				if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
				if p.pos >= n || src[p.pos] != ']' {
					return parser_fail(p, p.pos, .Bad_Char, .Expected_RBracket)
				}
				p.pos += 1
				if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
				if p.pos >= n || src[p.pos] != '=' {
					return parser_fail(p, p.pos, .Bad_Char, .Expected_Equals)
				}
				p.pos += 1
				if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
				if !record_dup_key(p, f, key_tok, int(key_tok.lo)) { return false }
			}
		} else if is_ident_start(b) {
			saved := p.pos
			klo, khi, ident := scan_ident(src, p.pos)
			if !is_lua_keyword(ident) {
				p.pos = khi
				if _, wok_id := skip_ws_comments(p, collect_comments); !wok_id { return false }
				if p.pos < n && src[p.pos] == '=' && (p.pos + 1 >= n || src[p.pos + 1] != '=') {
					has_key = true
					key_tok = tape.Token{lo = u64(klo), n = u32(khi - klo), kind = .String, role = .Key, spelling = tape.SPELLING_ASCII | tape.text_style_bits(.Plain)}
					if !record_dup_key(p, f, key_tok, klo) { return false }
					p.pos += 1
					if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
				} else {
					p.pos = saved
				}
			}
		}

		// Record positional vs keyed on parent table.
		if has_key {
			if p.collect_tree {
				p.tree.nodes[f.node_id].has_keyed = true
			}
		} else {
			if p.collect_tree {
				p.tree.nodes[f.node_id].has_pos = true
			}
			if p.refuse_dups {
				f.arr_idx += 1
				ptok := tape.Token{lo = f.arr_idx, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}
				if !record_dup_key(p, f, ptok, p.pos) { return false }
			}
		}

		if !parse_and_attach_value(p, &frames, f, key_tok, collect_comments) { return false }
	}

	if is_return {
		if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
		if p.pos < n && src[p.pos] == ';' {
			p.pos += 1
			if _, ok := skip_ws_comments(p, collect_comments); !ok { return false }
		}
		if p.pos < n {
			return parser_fail(p, p.pos, .Bad_Char, .Trailing_Tokens)
		}
		if !flush_foot_comments(p, p.tree.root_id, collect_comments) { return false }
	}
	p.tree.root_end = u64(n)
	return true
}

@(private = "file")
Walk_Frame :: struct {
	node: u32,
	last: u32,
}

// Walks the parsed `Lua_Tree` iteratively into any stury hook `h`.
@(private)
walk_text :: proc "contextless" (
	src: []u8,
	$LAX: bool,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (root_close: u64, err: tape.Error, tolerated: bool) #no_bounds_check {
	hook.check(H)
	context = ctx^
	context.allocator = allocator
	local: hook.Memory_Budget
	tree_alloc := hook.scratch(opts, allocator, &local)

	when size_of(int) > size_of(u32) {
		if u64(len(src)) > u64(max(u32)) {
			return 0, runtime.Allocator_Error.Out_Of_Memory, false
		}
	}

	P :: intrinsics.type_field_type(H, hook.PROTOCOL_FIELD)
	C :: intrinsics.type_polymorphic_record_parameter_value(P, 0)
	COLLECT :: H != hook.No_Hooks

	p: Parser
	defer parser_destroy(&p)
	if !parser_init(&p, src, opts, tree_alloc, COLLECT) {
		return 0, hook.memory_budget_error(&local, runtime.Allocator_Error.Out_Of_Memory), false
	}
	if !parse_all(&p, COLLECT) {
		at, ferr, _ := hook.walk_error(p.fail, &RULES)
		return at, hook.memory_budget_error(&local, ferr), p.tolerated
	}
	when !COLLECT {
		return u64(len(src)), nil, p.tolerated
	} else {
		return walk_tree_node(&p, p.tree.root_id, LAX, opts, h, regs, tree_alloc, &local, ctx, on)
	}
}

// Walks a single node subtree `root_id` inside an already-parsed `Parser` iteratively into hook `h`.
@(private)
walk_tree_node :: proc "contextless" (
	p: ^Parser,
	root_id: u32,
	$LAX: bool,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	tree_alloc: runtime.Allocator,
	local: ^hook.Memory_Budget,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (root_close: u64, err: tape.Error, tolerated: bool) #no_bounds_check {
	context = ctx^
	context.allocator = tree_alloc
	P :: intrinsics.type_field_type(H, hook.PROTOCOL_FIELD)
	C :: intrinsics.type_polymorphic_record_parameter_value(P, 0)
	src := p.src

	frames_buf: [64]Walk_Frame = ---
	frames := config.frame_stack_inline(frames_buf[:], tree_alloc)
	defer config.frame_stack_destroy(&frames)

	s := regs^
	defer regs^ = s
	rooms_end := uintptr(0)
	when .Rooms in C {
		rooms_end = hook.rooms_end(h)
	}
	steps := tape.read_steps(opts) when LAX else u64(0)

	walk_err: tape.Error
	keep_mode := u8(0) // 0 = normal, 1 = .Keep, 2 = .Keep_Stubs
	keep_floor := 0
	inner_rooms_end := uintptr(0)

	give_outer :: #force_inline proc "contextless" (
		h: ^H, s: ^hook.Regs, t: tape.Token, rooms_end: ^uintptr, steps: ^u64, walk_err: ^tape.Error,
		$on_fn: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	) -> (act: hook.Action, ok: bool) {
		if t.kind > .Plain && t.kind != .End {
			when .Levels in C {
				if hook.levels_held(h) <= int(s.c) {
					if !hook.levels_grow(h, int(s.c) + 1, s, t.lo) {
						walk_err^ = runtime.Allocator_Error.Out_Of_Memory
						return .Stop, false
					}
					when .Rooms in C {
						rooms_end^ = hook.rooms_end(h)
					}
				}
			}
			when LAX {
				if steps^ == 0 {
					walk_err^ = tape.Exceeded{at = t.lo, kind = .Steps}
					return .Stop, false
				}
				steps^ -= 1
			}
		}
		when .Rooms in C {
			if t.kind != .End && t.role <= .Key && uintptr(s.a) >= rooms_end^ {
				if !hook.rooms_grow(h, s, t.lo) {
					walk_err^ = runtime.Allocator_Error.Out_Of_Memory
					return .Stop, false
				}
				rooms_end^ = hook.rooms_end(h)
			}
		}
		when H == hook.No_Hooks {
			return .Next, true
		} else {
			s^, act = on_fn(h, s^, t)
			if act == .Grow {
				when .Rooms in C {
					if !hook.rooms_grow(h, s, t.lo) {
						walk_err^ = runtime.Allocator_Error.Out_Of_Memory
						return .Stop, false
					}
					rooms_end^ = hook.rooms_end(h)
					s^, act = on_fn(h, s^, t)
				}
			}
			return act, true
		}
	}

	give :: #force_inline proc "contextless" (
		h: ^H, s: ^hook.Regs, t: tape.Token, rooms_end: ^uintptr, steps: ^u64, walk_err: ^tape.Error,
		keep_mode: u8, inner_rooms_end: ^uintptr,
		$on_fn: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	) -> (act: hook.Action, ok: bool) {
		when .Keeps in C {
			if keep_mode != 0 {
				if t.kind > .Plain && t.kind != .End {
					K :: intrinsics.type_polymorphic_record_parameter_value(P, 3)
					Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
					IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
					inner := (^Inner)(hook.keeps_inner(h))
					when .Levels in IC {
						if hook.levels_held(inner) <= int(s.c) {
							if !hook.levels_grow(inner, int(s.c) + 1, s, t.lo) {
								walk_err^ = runtime.Allocator_Error.Out_Of_Memory
								return .Stop, false
							}
							when .Rooms in IC {
								inner_rooms_end^ = hook.rooms_end(inner)
							}
						}
					}
				}
				kact, kok := hook.kept_emit(h, s, t, keep_mode == 2, inner_rooms_end)
				if !kok && walk_err^ == nil {
					walk_err^ = runtime.Allocator_Error.Out_Of_Memory
				}
				return kact, kok
			}
		}
		return give_outer(h, s, t, rooms_end, steps, walk_err, on_fn)
	}

	start_keep :: #force_inline proc "contextless" (
		h: ^H, s: ^hook.Regs, t: tape.Token, stubs: bool, inner_rooms_end: ^uintptr, walk_err: ^tape.Error,
	) -> bool {
		when .Keeps in C {
			K :: intrinsics.type_polymorphic_record_parameter_value(P, 3)
			Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
			IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
			inner := (^Inner)(hook.keeps_inner(h))
			when .Levels in IC {
				if hook.levels_held(inner) <= int(s.c) {
					if !hook.levels_grow(inner, int(s.c) + 1, s, t.lo) {
						walk_err^ = runtime.Allocator_Error.Out_Of_Memory
						return false
					}
				}
			}
			when .Rooms in IC {
				inner_rooms_end^ = hook.rooms_end(inner)
			}
			_, kok := hook.kept_emit(h, s, t, stubs, inner_rooms_end)
			return kok
		} else {
			return false
		}
	}

	emit_comments :: #force_inline proc "contextless" (
		p: ^Parser, h: ^H, s: ^hook.Regs, from, count: u32, role: tape.Role, rooms_end: ^uintptr, steps: ^u64, walk_err: ^tape.Error,
		keep_mode: u8, inner_rooms_end: ^uintptr,
		$on_fn: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	) -> bool #no_bounds_check {
		when H == hook.No_Hooks {
			return true
		} else {
			for k in 0 ..< count {
				c := p.tree.comments[from + k]
				ctok := tape.Token{lo = u64(c.lo), n = c.n, kind = .Plain, role = role, spelling = c.spelling}
				act, ok := give(h, s, ctok, rooms_end, steps, walk_err, keep_mode, inner_rooms_end, on_fn)
				if !ok || act == .Stop {
					return false
				}
			}
			return true
		}
	}

	root := &p.tree.nodes[root_id]
	if root.notes != 0 {
		nt := p.tree.notes[root.notes - 1]
		if !emit_comments(p, h, &s, nt.head, nt.heads, .Comment, &rooms_end, &steps, &walk_err, 0, &inner_rooms_end, on) {
			return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
		}
	}
	if root.value.kind < .Array {
		_, ok := give_outer(h, &s, root.value, &rooms_end, &steps, &walk_err, on)
		if !ok { return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated }
		if root.notes != 0 {
			nt := p.tree.notes[root.notes - 1]
			if nt.inline.n != 0 {
				ctok := tape.Token{lo = u64(nt.inline.lo), n = nt.inline.n, kind = .Plain, role = .Comment_Inline, spelling = nt.inline.spelling}
				_, _ = give_outer(h, &s, ctok, &rooms_end, &steps, &walk_err, on)
			}
			_ = emit_comments(p, h, &s, nt.foot, nt.foots, .Comment_Foot, &rooms_end, &steps, &walk_err, 0, &inner_rooms_end, on)
		}
		return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
	}

	open_act, ook := give_outer(h, &s, root.value, &rooms_end, &steps, &walk_err, on)
	if !ook || open_act == .Stop || open_act == .Rest {
		return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
	}
	if open_act == .Skip {
		return root.close_end, hook.memory_budget_error(local, walk_err), p.tolerated
	}
	if open_act == .Keep || open_act == .Keep_Stubs {
		stubs := open_act == .Keep_Stubs
		if !start_keep(h, &s, root.value, stubs, &inner_rooms_end, &walk_err) {
			return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
		}
		keep_mode = 2 if stubs else 1
		keep_floor = 0
	}
	if !config.frame_push(&frames, Walk_Frame{node = root_id, last = NIL}) {
		return 0, hook.memory_budget_error(local, runtime.Allocator_Error.Out_Of_Memory), p.tolerated
	}

	for frames.len > 0 {
		f := &frames.data[frames.len - 1]
		nd := &p.tree.nodes[f.node]
		next_id := nd.first if f.last == NIL else p.tree.nodes[f.last].next
		if next_id == NIL {
			if nd.notes != 0 {
				nt := p.tree.notes[nd.notes - 1]
				if !emit_comments(p, h, &s, nt.foot, nt.foots, .Comment_Foot, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on) {
					return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
				}
			}
			close_tok := tape.Token{lo = nd.close_end, kind = .End, spelling = nd.value.spelling}
			if keep_mode != 0 && frames.len - 1 == keep_floor {
				// Close inner keep hook, then deliver `.End` to outer hook.
				if _, ok := give(h, &s, close_tok, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on); !ok {
					return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
				}
				keep_mode = 0
				when .Rooms in C {
					rooms_end = hook.rooms_end(h)
				}
				if _, ok := give_outer(h, &s, close_tok, &rooms_end, &steps, &walk_err, on); !ok {
					return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
				}
			} else {
				if _, ok := give(h, &s, close_tok, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on); !ok {
					return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
				}
			}
			if nd.notes != 0 {
				nt := p.tree.notes[nd.notes - 1]
				if nt.inline.n != 0 {
					ctok := tape.Token{lo = u64(nt.inline.lo), n = nt.inline.n, kind = .Plain, role = .Comment_Inline, spelling = nt.inline.spelling}
					_, _ = give(h, &s, ctok, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on)
				}
			}
			frames.len -= 1
			continue
		}
		f.last = next_id
		child := &p.tree.nodes[next_id]
		if child.notes != 0 {
			nt := p.tree.notes[child.notes - 1]
			if !emit_comments(p, h, &s, nt.head, nt.heads, .Comment, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on) {
				return u64(len(src)), hook.memory_budget_error(local, walk_err), p.tolerated
			}
		}
		pass := false
		if nd.value.kind == .Object {
			kact, kok := give(h, &s, child.key, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on)
			if !kok { return child.key.lo, hook.memory_budget_error(local, walk_err), p.tolerated }
			if keep_mode == 0 {
				if kact == .Stop || kact == .Rest { return child.key.lo, hook.memory_budget_error(local, walk_err), p.tolerated }
				if kact == .Skip { pass = true }
			}
		}
		if child.value.kind < .Array {
			if !pass {
				vact, vok := give(h, &s, child.value, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on)
				if !vok || (keep_mode == 0 && (vact == .Stop || vact == .Rest)) { return child.value.lo, hook.memory_budget_error(local, walk_err), p.tolerated }
				if child.notes != 0 {
					nt := p.tree.notes[child.notes - 1]
					if nt.inline.n != 0 {
						ctok := tape.Token{lo = u64(nt.inline.lo), n = nt.inline.n, kind = .Plain, role = .Comment_Inline, spelling = nt.inline.spelling}
						_, _ = give(h, &s, ctok, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on)
					}
				}
			}
			continue
		}
		if pass {
			continue
		}
		tact, tok := give(h, &s, child.value, &rooms_end, &steps, &walk_err, keep_mode, &inner_rooms_end, on)
		if !tok { return child.value.lo, hook.memory_budget_error(local, walk_err), p.tolerated }
		if keep_mode == 0 {
			if tact == .Stop || tact == .Rest { return child.value.lo, hook.memory_budget_error(local, walk_err), p.tolerated }
			if tact == .Skip {
				close_tok := tape.Token{lo = child.close_end, kind = .End, spelling = child.value.spelling}
				_, _ = give_outer(h, &s, close_tok, &rooms_end, &steps, &walk_err, on)
				continue
			}
			if tact == .Keep || tact == .Keep_Stubs {
				stubs := tact == .Keep_Stubs
				if !start_keep(h, &s, child.value, stubs, &inner_rooms_end, &walk_err) {
					return child.value.lo, hook.memory_budget_error(local, walk_err), p.tolerated
				}
				keep_mode = 2 if stubs else 1
				keep_floor = frames.len
			}
		}
		if !config.frame_push(&frames, Walk_Frame{node = next_id, last = NIL}) {
			return child.value.lo, hook.memory_budget_error(local, runtime.Allocator_Error.Out_Of_Memory), p.tolerated
		}
	}
	return root.close_end if root_id != p.tree.root_id else p.tree.root_end, hook.memory_budget_error(local, walk_err), p.tolerated
}
