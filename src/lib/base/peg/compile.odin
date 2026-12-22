package peg

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/regex"

@(private = "file")
Compiler :: struct {
	src:        string,
	g:          ^Ast_Grammar,
	out_alloc:  runtime.Allocator,
	tmp_alloc:  runtime.Allocator,
	err_alloc:  runtime.Allocator,
	oom:        ^bool,
	insts:      [dynamic]Inst,
	bytes:      [dynamic]u8,
	keys:       [dynamic]string,
	consts:     [dynamic]Const_Val,
	regexes:    [dynamic]regex.Regex,
	regex_null: [dynamic]bool,
	regex_mode: [dynamic]i32,
	emit_calls: int,
	in_lexical: bool,
	has_skip:   bool,
	skip_rule:  u16,
	err:        Error,
	has_err:    bool,
}

@(private = "file")
Emit_Flag :: enum u8 {
	Top_Fields,
	Explicit_Emit,
	Emits_Value,
}

@(private = "file")
Emit_Flags :: bit_set[Emit_Flag; u8]

@(private = "file")
Value_Wrap :: enum u8 {
	None,
	Field,
	Lexical,
	Rule,
}

// Sticky OOM gate wrapping compile-time arena allocators so allocation failures are latched cleanly.
@(private = "file")
Oom_Gate :: struct {
	inner:  runtime.Allocator,
	failed: ^bool,
}

@(private = "file")
oom_gate_allocator :: proc "contextless" (g: ^Oom_Gate) -> runtime.Allocator {
	return {procedure = oom_gate_proc, data = g}
}

@(private = "file")
oom_gate_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_ptr: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	g := (^Oom_Gate)(data)
	#partial switch mode {
	case .Free, .Free_All, .Query_Features, .Query_Info:
		return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
	}
	if g.failed^ { return nil, .Out_Of_Memory }
	res, err := g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
	if err == .Mode_Not_Implemented && (mode == .Alloc_Non_Zeroed || mode == .Resize_Non_Zeroed) {
		fb: runtime.Allocator_Mode = .Alloc if mode == .Alloc_Non_Zeroed else .Resize
		res, err = g.inner.procedure(g.inner.data, fb, size, alignment, old_ptr, old_size, loc)
	}
	if err != nil { g.failed^ = true }
	return res, err
}

@(private = "file")
seq_needs_skip :: #force_inline proc "contextless" (in_lexical, has_skip, seen_term: bool, ch: ^Ast_Node) -> bool {
	return seen_term && !in_lexical && has_skip && ch.kind != .Const_Field
}

@(private = "file")
repeat_needs_skip :: #force_inline proc "contextless" (in_lexical, has_skip: bool, n: ^Ast_Node) -> bool {
	return !in_lexical && has_skip && n.max_rep != 0 && n.max_rep != 1 && n.child.kind != .Class && n.child.kind != .Any
}

// Compiles PEG grammar `src` into an immutable `Program` allocated from `alloc`.
// On failure, returns `(nil, err, false)`; call `error_destroy(&err, alloc)` to release any dynamic error text.
@(require_results)
compile :: proc(src: string, alloc: runtime.Allocator) -> (prog: ^Program, err: Error, ok: bool) {
	if alloc.procedure == nil { return nil, make_error(src, 0, "out of memory"), false }

	p, perr := new(Program, alloc)
	if perr != nil || p == nil { return nil, make_error(src, 0, "out of memory"), false }
	p.alloc = alloc
	mem.dynamic_arena_init(&p.arena, alloc, alloc, block_size = 4096, out_band_size = 1024)
	oom := false
	defer if !ok {
		destroy_program(p)
		if oom {
			error_destroy(&err, alloc)
			err = make_error(src, 0, "out of memory")
		}
	}

	tmp_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&tmp_arena, alloc, alloc, block_size = 4096, out_band_size = 1024)
	defer mem.dynamic_arena_destroy(&tmp_arena)

	out_gate := Oom_Gate{inner = mem.dynamic_arena_allocator(&p.arena), failed = &oom}
	tmp_gate := Oom_Gate{inner = mem.dynamic_arena_allocator(&tmp_arena), failed = &oom}
	out_alloc := oom_gate_allocator(&out_gate)
	tmp_alloc := oom_gate_allocator(&tmp_gate)

	g, parse_err, parse_ok := parse_grammar(src, tmp_alloc, out_alloc, alloc, &oom)
	if !parse_ok { return nil, parse_err, false }

	c := Compiler{
		src = src, g = &g, out_alloc = out_alloc, tmp_alloc = tmp_alloc, err_alloc = alloc, oom = &oom,
		insts = make([dynamic]Inst, 0, 64, out_alloc), bytes = make([dynamic]u8, 0, 64, out_alloc),
		keys = make([dynamic]string, 0, 16, out_alloc), consts = make([dynamic]Const_Val, 0, 8, out_alloc),
		regexes = make([dynamic]regex.Regex, 0, 4, out_alloc), regex_null = make([dynamic]bool, 0, 4, tmp_alloc),
		regex_mode = make([dynamic]i32, 0, 4, tmp_alloc), has_skip = g.has_skip, skip_rule = g.skip_rule,
	}
	if oom { return }

	// 1. Resolve nonterminal references and compile embedded `~r/.../` regex terminals.
	tmp_rs: regex.Scratch
	tmp_rs_init := false
	defer if tmp_rs_init { regex.scratch_destroy(&tmp_rs) }
	for &r in g.rules {
		resolve_node(&c, r.body, &tmp_rs, &tmp_rs_init)
		if oom || c.has_err { return nil, c.err, false }
	}

	num_rules := len(g.rules)

	// 2. Combined nullable + FIRST byte-set fixed-point analysis (including `%skip` after nullable prefixes).
	rule_first := make([]First_Set, num_rules, tmp_alloc)
	if oom { return }
	for _ in 0 ..< num_rules * 2 + 2 {
		changed := false
		skip_first := rule_first[g.skip_rule] if g.has_skip else First_Set{}
		for &r, idx in g.rules {
			fs := compute_first(r.body, rule_first, g.classes[:], c.regex_null[:], r.is_lexical, g.has_skip, skip_first)
			if fs.bits != rule_first[idx].bits || fs.nullable != rule_first[idx].nullable {
				rule_first[idx], changed = fs, true
			}
		}
		if !changed { break }
	}

	// 3. Left-recursion rejection (3-color DFS on leading-call graph).
	check_left_recursion(&c)
	if oom || c.has_err { return nil, c.err, false }

	// 4. Empty-loop rejection (reject nullable `*`, `+`, `{m,}`).
	for &r in g.rules {
		check_empty_loops(&c, r.body)
		if c.has_err { return nil, c.err, false }
	}

	// 5. Selective memoization analysis & 6. Entry capture schema extraction.
	rule_memo, has_memo := analyze_selective_memo(&c)
	captures := extract_entry_captures(&g, out_alloc, tmp_alloc, &oom)
	if oom { return }

	// 7. Emit bytecode for each rule and optional `%skip` helper.
	rules_out := make([]Rule_Info, num_rules, out_alloc)
	if oom { return }
	for r, idx in g.rules {
		name_copy, _ := strings.clone(r.name, out_alloc)
		if oom { return }
		rules_out[idx] = Rule_Info{
			name = name_copy, entry_pc = i32(len(c.insts)),
			is_lexical = r.is_lexical, is_silent = r.is_silent, memo = rule_memo[idx], first = rule_first[idx],
		}
		emit_rule_body(&c, r)
		emit_inst(&c, Inst{op = .Ret})
		if oom || c.has_err { return nil, c.err, false }
	}

	skip_pc := i32(-1)
	if g.has_skip {
		skip_pc = i32(len(c.insts))
		emit_skip(&c)
		emit_inst(&c, Inst{op = .End})
		if oom || c.has_err { return nil, c.err, false }
	}

	p.insts, p.bytes, p.classes, p.regexes = c.insts[:], string(c.bytes[:]), g.classes[:], c.regexes[:]
	p.keys, p.consts, p.rules, p.captures, p.warnings = c.keys[:], c.consts[:], rules_out, captures, g.warnings[:]
	p.entry_rule, p.skip_rule, p.skip_pc, p.has_skip, p.has_memo = g.entry_rule, g.skip_rule, skip_pc, g.has_skip, has_memo
	return p, {}, true
}

@(private = "file")
compile_fail :: proc(c: ^Compiler, offset: int, msg: string) {
	if !c.has_err { c.err, c.has_err = make_error(c.src, offset, msg), true }
}

@(private = "file")
find_ast_rule :: proc "contextless" (rules: []Ast_Rule, name: string) -> (u16, bool) {
	for r, idx in rules {
		if r.name == name { return u16(idx), true }
	}
	return 0, false
}

@(private = "file")
resolve_node :: proc(c: ^Compiler, n: ^Ast_Node, tmp_rs: ^regex.Scratch, tmp_rs_init: ^bool) {
	if n == nil || c.has_err || c.oom^ { return }
	#partial switch n.kind {
	case .Call:
		if id, ok := find_ast_rule(c.g.rules[:], n.s); ok { n.rule_id = id; return }
		if !c.has_err && !c.oom^ {
			c.err, c.has_err = make_error_parts(c.src, n.offset, c.err_alloc, "undefined PEG rule '", n.s, "'"), true
		}

	case .Regex:
		sc := scan_regex_body(n.s, 0, init_extend = n.regex_flags.extend, stop_slash = false)
		re: regex.Regex
		rerr: regex.Error
		if sc.uses_rec0 {
			// Group-0 recursion (`(?0)`/`\g<0>`/`(?R)`) cannot be wrapped with `\A`/`\G` inside group 0;
			// compile raw and enforce `caps[0] == expected_start` in the VM.
			re, rerr = regex.compile(n.s, .Oniguruma, n.regex_flags, c.out_alloc, c.tmp_alloc, automaton = true, spans = true)
		} else {
			// Validate raw pattern standalone first to block paren-escape/syntax injection into the anchor wrapper.
			rerr = regex.refusal(n.s, .Oniguruma, n.regex_flags, c.tmp_alloc, c.tmp_alloc)
			if !c.oom^ && rerr.kind == .None {
				wb := strings.builder_make(c.tmp_alloc)
				strings.write_string(&wb, `(?:\G(?:` if sc.uses_behind else `\A(?:`)
				strings.write_string(&wb, n.s)
				if sc.unclosed_quote { strings.write_string(&wb, `\E`) }
				if sc.end_extend { strings.write_byte(&wb, '\n') }
				strings.write_string(&wb, `)|(*ERROR))` if sc.uses_behind else `)`)
				if !c.oom^ {
					re, rerr = regex.compile(strings.to_string(wb), .Oniguruma, n.regex_flags, c.out_alloc, c.tmp_alloc, automaton = true, spans = true)
				}
			}
		}
		if c.oom^ || rerr.kind != .None {
			if c.oom^ || rerr.kind == .Memory {
				compile_fail(c, n.offset, "out of memory")
			} else if !c.has_err {
				c.err, c.has_err = make_error_parts(c.src, n.offset, c.err_alloc, "invalid PEG regex terminal: ", rerr.message), true
			}
			return
		}
		if !tmp_rs_init^ {
			s, serr := regex.scratch_make(c.err_alloc)
			if serr.kind != .None { compile_fail(c, n.offset, "out of memory"); return }
			tmp_rs^, tmp_rs_init^ = s, true
		}
		caps: [2]int
		empty_match, perr := regex.search(&re, "", 0, caps[:], tmp_rs, 1000)
		is_null := (empty_match && caps[0] == 0 && caps[1] == 0) || (perr.kind != .None && perr.kind != .Callout)
		if !is_null && sc.has_zero_width {
			probes := 2 if sc.uses_behind else 1
			for off in 0 ..< probes {
				m, merr := regex.search(&re, "a", off, caps[:], tmp_rs, 1000)
				if (m && caps[0] == off && caps[1] == off) || (merr.kind != .None && merr.kind != .Callout) {
					is_null = true
					break
				}
			}
		}
		n.id = i32(len(c.regexes))
		append(&c.regexes, re)
		append(&c.regex_null, is_null)
		append(&c.regex_mode, (i32(1) if sc.uses_behind else i32(0)) | (i32(2) if sc.uses_rec0 else i32(0)))

	case .Field:
		if n.child != nil && n.child.kind == .Call {
			if id, ok := find_ast_rule(c.g.rules[:], n.child.s); ok { n.child.rule_id = id; return }
			if _, is_coerce := parse_coerce_kind(n.child.s); is_coerce {
				if !c.has_err && !c.oom^ {
					c.err, c.has_err = make_error_parts(
						c.src, n.child.offset, c.err_alloc,
						"undefined PEG rule '", n.child.s, "' (for type coercion, add a space before ':': '", n.s, " :", n.child.s, "')",
					), true
				}
				return
			}
		}
		resolve_node(c, n.child, tmp_rs, tmp_rs_init)
	case .Seq, .Choice:
		for ch in n.children { resolve_node(c, ch, tmp_rs, tmp_rs_init) }
	case .Repeat:
		if n.max_rep != 0 { resolve_node(c, n.child, tmp_rs, tmp_rs_init) }
	case .And, .Not, .Obj, .Arr, .Capture, .Coerce:
		resolve_node(c, n.child, tmp_rs, tmp_rs_init)
	}
}

@(private = "file")
add_u16_unique :: proc(out: ^[dynamic]u16, id: u16) {
	for existing in out { if existing == id { return } }
	append(out, id)
}

@(private = "file")
collect_leading_calls :: proc(n: ^Ast_Node, in_lexical, has_skip: bool, skip_rule: u16, out: ^[dynamic]u16) {
	if n == nil { return }
	switch n.kind {
	case .Lit, .Class, .Any, .Regex, .Const_Field:
	case .Call: add_u16_unique(out, n.rule_id)
	case .Seq:
		seen_non_const := false
		for ch in n.children {
			if seq_needs_skip(in_lexical, has_skip, seen_non_const, ch) { add_u16_unique(out, skip_rule) }
			collect_leading_calls(ch, in_lexical, has_skip, skip_rule, out)
			if ch.kind != .Const_Field { seen_non_const = true }
			if !ch.first.nullable { break }
		}
	case .Choice:
		for ch in n.children { collect_leading_calls(ch, in_lexical, has_skip, skip_rule, out) }
	case .And, .Not, .Obj, .Arr, .Field, .Coerce:
		collect_leading_calls(n.child, in_lexical, has_skip, skip_rule, out)
	case .Capture:
		collect_leading_calls(n.child, true, has_skip, skip_rule, out)
	case .Repeat:
		if n.max_rep != 0 {
			if repeat_needs_skip(in_lexical, has_skip, n) && n.child.first.nullable { add_u16_unique(out, skip_rule) }
			collect_leading_calls(n.child, in_lexical, has_skip, skip_rule, out)
		}
	}
}

@(private = "file")
check_left_recursion :: proc(c: ^Compiler) {
	num_rules := len(c.g.rules)
	adj := make([][]u16, num_rules, c.tmp_alloc)
	color := make([]u8, num_rules, c.tmp_alloc) // 0 = white, 1 = gray, 2 = black
	path := make([dynamic]u16, 0, 16, c.tmp_alloc)
	if c.oom^ { return }
	for r, idx in c.g.rules {
		edges := make([dynamic]u16, 0, 4, c.tmp_alloc)
		collect_leading_calls(r.body, r.is_lexical, c.has_skip, c.skip_rule, &edges)
		if c.oom^ { return }
		adj[idx] = edges[:]
	}

	dfs :: proc(c: ^Compiler, u: u16, adj: [][]u16, color: []u8, path: ^[dynamic]u16) {
		color[u] = 1
		append(path, u)
		if c.oom^ { return }
		for v in adj[u] {
			if color[v] == 1 {
				start_idx := 0
				for p_id, pi in path { if p_id == v { start_idx = pi; break } }
				b := strings.builder_make(c.tmp_alloc)
				strings.write_string(&b, "left-recursive PEG rule '")
				strings.write_string(&b, c.g.rules[v].name)
				strings.write_string(&b, "' (")
				for pi in start_idx ..< len(path) {
					strings.write_string(&b, c.g.rules[path[pi]].name)
					strings.write_string(&b, " -> ")
				}
				strings.write_string(&b, c.g.rules[v].name)
				strings.write_byte(&b, ')')
				if !c.oom^ && !c.has_err {
					c.err, c.has_err = make_error_parts(c.src, c.g.rules[v].offset, c.err_alloc, strings.to_string(b)), true
				}
				return
			}
			if color[v] == 0 {
				dfs(c, v, adj, color, path)
				if c.has_err || c.oom^ { return }
			}
		}
		pop(path)
		color[u] = 2
	}

	for i in 0 ..< num_rules {
		if color[i] == 0 {
			dfs(c, u16(i), adj, color, &path)
			if c.has_err || c.oom^ { return }
		}
	}
}

@(private = "file")
check_empty_loops :: proc(c: ^Compiler, n: ^Ast_Node) {
	if n == nil || c.has_err { return }
	#partial switch n.kind {
	case .Repeat:
		if n.max_rep == 0 { return }
		if n.max_rep < 0 && n.child.first.nullable {
			compile_fail(c, n.offset, "PEG repetition body can match empty string")
			return
		}
		check_empty_loops(c, n.child)
	case .Seq, .Choice:
		for ch in n.children { check_empty_loops(c, ch) }
	case .And, .Not, .Obj, .Arr, .Capture, .Field, .Coerce:
		check_empty_loops(c, n.child)
	}
}

@(private = "file")
first_or_bits :: proc "contextless" (a, b: [4]u64) -> [4]u64 {
	return {a[0] | b[0], a[1] | b[1], a[2] | b[2], a[3] | b[3]}
}

@(private = "file")
first_overlaps :: proc "contextless" (a, b: First_Set) -> bool {
	return a.nullable || b.nullable ||
		(a.bits[0] & b.bits[0]) != 0 || (a.bits[1] & b.bits[1]) != 0 ||
		(a.bits[2] & b.bits[2]) != 0 || (a.bits[3] & b.bits[3]) != 0
}

@(private = "file")
first_of_class :: proc "contextless" (cc: Char_Class) -> First_Set {
	if cc.negated { return First_Set{bits = {~cc.ascii[0], ~cc.ascii[1], max(u64), max(u64)}} }
	hi := max(u64) if len(cc.ranges) > 0 else u64(0)
	return First_Set{bits = {cc.ascii[0], cc.ascii[1], hi, hi}}
}

@(private = "file")
compute_first :: proc(n: ^Ast_Node, rule_first: []First_Set, classes: []Char_Class, regex_null: []bool, in_lexical, has_skip: bool, skip_first: First_Set) -> First_Set {
	if n == nil { return First_Set{nullable = true} }
	fs: First_Set
	switch n.kind {
	case .Lit:
		if len(n.s) == 0 { fs.nullable = true } else { b := n.s[0]; fs.bits[b >> 6] |= u64(1) << (b & 63) }
	case .Class:       fs = first_of_class(classes[n.id])
	case .Any:         fs = First_Set{bits = {max(u64), max(u64), max(u64), max(u64)}}
	case .Regex:       fs = First_Set{bits = {max(u64), max(u64), max(u64), max(u64)}, nullable = regex_null[n.id]}
	case .Call:        fs = rule_first[n.rule_id]
	case .Const_Field: fs.nullable = true
	case .And, .Not:
		_ = compute_first(n.child, rule_first, classes, regex_null, in_lexical, has_skip, skip_first)
		fs.nullable = true
	case .Repeat:
		if n.max_rep == 0 {
			fs = First_Set{nullable = true}
		} else {
			cfs := compute_first(n.child, rule_first, classes, regex_null, in_lexical, has_skip, skip_first)
			fs = cfs
			if repeat_needs_skip(in_lexical, has_skip, n) && cfs.nullable { fs.bits = first_or_bits(fs.bits, skip_first.bits) }
			if n.min_rep == 0 { fs.nullable = true }
		}
	case .Seq:
		fs.nullable = true
		stopped, seen_non_const := false, false
		for ch in n.children {
			cfs := compute_first(ch, rule_first, classes, regex_null, in_lexical, has_skip, skip_first)
			if !stopped {
				if seq_needs_skip(in_lexical, has_skip, seen_non_const, ch) {
					fs.bits = first_or_bits(fs.bits, skip_first.bits)
				}
				fs.bits = first_or_bits(fs.bits, cfs.bits)
				if !cfs.nullable { fs.nullable, stopped = false, true }
			}
			if ch.kind != .Const_Field { seen_non_const = true }
		}
	case .Choice:
		for ch in n.children {
			cfs := compute_first(ch, rule_first, classes, regex_null, in_lexical, has_skip, skip_first)
			fs.bits = first_or_bits(fs.bits, cfs.bits)
			fs.nullable = fs.nullable || cfs.nullable
		}
	case .Capture:
		fs = compute_first(n.child, rule_first, classes, regex_null, true, has_skip, skip_first)
	case .Obj, .Arr, .Field, .Coerce:
		fs = compute_first(n.child, rule_first, classes, regex_null, in_lexical, has_skip, skip_first)
	}
	n.first = fs
	return fs
}

@(private = "file")
collect_all_calls :: proc(n: ^Ast_Node, out: ^[dynamic]u16) {
	if n == nil { return }
	#partial switch n.kind {
	case .Call: add_u16_unique(out, n.rule_id)
	case .Seq, .Choice:
		for ch in n.children { collect_all_calls(ch, out) }
	case .Repeat:
		if n.max_rep != 0 { collect_all_calls(n.child, out) }
	case .And, .Not, .Obj, .Arr, .Capture, .Field, .Coerce:
		collect_all_calls(n.child, out)
	}
}

@(private = "file")
analyze_selective_memo :: proc(c: ^Compiler) -> (rule_memo: []bool, has_memo: bool) {
	num_rules := len(c.g.rules)
	rule_memo = make([]bool, num_rules, c.tmp_alloc)
	calls := make([][]u16, num_rules, c.tmp_alloc)
	visited := make([]bool, num_rules, c.tmp_alloc)
	queue := make([dynamic]u16, 0, num_rules, c.tmp_alloc)
	if c.oom^ { return nil, false }
	for r, idx in c.g.rules {
		list := make([dynamic]u16, 0, 4, c.tmp_alloc)
		collect_all_calls(r.body, &list)
		if c.oom^ { return nil, false }
		calls[idx] = list[:]
	}

	// Mark recursive rules (direct or mutual cycle in full call graph).
	for start in 0 ..< num_rules {
		if c.g.rules[start].is_skip { continue }
		mem.zero_slice(visited)
		clear(&queue)
		for next_id in calls[start] {
			if !visited[next_id] { visited[next_id] = true; append(&queue, next_id) }
		}
		for head := 0; head < len(queue) && !c.oom^; head += 1 {
			cur := queue[head]
			if int(cur) == start { rule_memo[start], has_memo = true, true; break }
			for next_id in calls[cur] {
				if !visited[next_id] { visited[next_id] = true; append(&queue, next_id) }
			}
		}
	}

	// Mark non-leaf-lexical rules called inside non-LL(1) backtracking choice prefixes.
	mark_choice_callees :: proc(n: ^Ast_Node, rules: []Ast_Rule, calls: [][]u16, rule_memo: []bool, has_memo: ^bool, tmp_alloc: runtime.Allocator, oom: ^bool) {
		if n == nil || oom^ { return }
		#partial switch n.kind {
		case .Choice:
			for i in 0 ..< len(n.children) - 1 {
				overlaps := false
				for j in i + 1 ..< len(n.children) {
					if first_overlaps(n.children[i].first, n.children[j].first) { overlaps = true; break }
				}
				if overlaps {
					callees := make([dynamic]u16, 0, 4, tmp_alloc)
					collect_all_calls(n.children[i], &callees)
					if oom^ { return }
					for cid in callees {
						cr := rules[cid]
						if !cr.is_skip && !(cr.is_lexical && len(calls[cid]) == 0) {
							rule_memo[cid], has_memo^ = true, true
						}
					}
				}
			}
			for ch in n.children { mark_choice_callees(ch, rules, calls, rule_memo, has_memo, tmp_alloc, oom) }
		case .Seq:
			for ch in n.children { mark_choice_callees(ch, rules, calls, rule_memo, has_memo, tmp_alloc, oom) }
		case .Repeat:
			if n.max_rep != 0 { mark_choice_callees(n.child, rules, calls, rule_memo, has_memo, tmp_alloc, oom) }
		case .And, .Not, .Obj, .Arr, .Capture, .Field, .Coerce:
			mark_choice_callees(n.child, rules, calls, rule_memo, has_memo, tmp_alloc, oom)
		}
	}

	for r in c.g.rules { mark_choice_callees(r.body, c.g.rules[:], calls, rule_memo, &has_memo, c.tmp_alloc, c.oom) }
	return rule_memo, has_memo
}

@(private = "file")
add_cap :: proc(list: ^[dynamic]Entry_Capture, name: string, offset: int) {
	for item in list {
		if item.name == name { return }
	}
	append(list, Entry_Capture{name = name, offset = offset})
}

// Recognizes optional field values `e?`, `e{0,1}`, `e??`, and `e? :coerce`.
@(private = "file")
is_optional_field_child :: proc "contextless" (n: ^Ast_Node) -> (inner: ^Ast_Node, coerce: Coerce_Kind, is_opt: bool) {
	cur := n
	if cur != nil && cur.kind == .Coerce {
		coerce = cur.coerce
		cur = cur.child
	}
	for cur != nil && cur.kind == .Repeat && cur.min_rep == 0 && cur.max_rep == 1 {
		is_opt = true
		cur = cur.child
	}
	if !is_opt { return nil, .None, false }
	return cur, coerce, true
}

@(private = "file")
collect_caps_node :: proc(n: ^Ast_Node, in_obj: bool, rules: []Ast_Rule, out: ^[dynamic]Entry_Capture, oom: ^bool) {
	if n == nil || oom^ { return }
	#partial switch n.kind {
	case .Field, .Const_Field:
		add_cap(out, n.s, n.offset)
	case .Seq:
		seq_in_obj := in_obj || (.Top_Fields in node_emit_flags(n, rules))
		for ch in n.children { collect_caps_node(ch, seq_in_obj, rules, out, oom) }
	case .Choice:
		for ch in n.children { collect_caps_node(ch, in_obj, rules, out, oom) }
	case .Repeat:
		if n.max_rep != 0 { collect_caps_node(n.child, in_obj, rules, out, oom) }
	case .Obj:
		// Descend only into the entry rule's own top-level `{ ... }`, never into nested objects.
		if !in_obj { collect_caps_node(n.child, true, rules, out, oom) }
	}
}

@(private = "file")
extract_entry_captures :: proc(g: ^Ast_Grammar, out_alloc, tmp_alloc: runtime.Allocator, oom: ^bool) -> []Entry_Capture {
	entry := g.rules[g.entry_rule]
	if entry.is_lexical || entry.is_silent { return nil }
	acc := make([dynamic]Entry_Capture, 0, 8, tmp_alloc)
	collect_caps_node(entry.body, false, g.rules[:], &acc, oom)
	if oom^ || len(acc) == 0 { return nil }
	res := make([]Entry_Capture, len(acc), out_alloc)
	if oom^ { return nil }
	for item, i in acc {
		cloned, _ := strings.clone(item.name, out_alloc)
		res[i] = Entry_Capture{name = cloned, offset = item.offset}
	}
	return res
}

// --- Bytecode Emission ---

@(private = "file")
emit_inst :: proc(c: ^Compiler, inst: Inst) -> i32 {
	if c.has_err || c.oom^ { return 0 }
	if len(c.insts) >= MAX_INSTS { compile_fail(c, 0, "PEG bytecode exceeds maximum instruction limit"); return 0 }
	pc := i32(len(c.insts))
	append(&c.insts, inst)
	return pc
}

@(private = "file")
patch_a :: #force_inline proc(c: ^Compiler, pc, target: i32) {
	if !c.has_err && !c.oom^ && int(pc) < len(c.insts) { c.insts[pc].a = target }
}

@(private = "file")
intern_key :: proc(c: ^Compiler, name: string) -> i32 {
	for k, idx in c.keys { if k == name { return i32(idx) } }
	cloned, _ := strings.clone(name, c.out_alloc)
	id := i32(len(c.keys))
	append(&c.keys, cloned)
	return id
}

@(private = "file")
emit_skip :: proc(c: ^Compiler) {
	if !c.has_skip || c.has_err || c.oom^ { return }
	ch_pc := emit_inst(c, Inst{op = .Choice})
	loop_pc := i32(len(c.insts))
	emit_inst(c, Inst{op = .Call, a = i32(c.skip_rule)})
	emit_inst(c, Inst{op = .Partial_Commit, a = loop_pc, b = 1})
	patch_a(c, ch_pc, i32(len(c.insts)))
}

@(private = "file")
emit_opt_choice :: proc(c: ^Compiler, ch_pc: i32) {
	cm_pc := emit_inst(c, Inst{op = .Commit})
	after := i32(len(c.insts))
	patch_a(c, ch_pc, after)
	patch_a(c, cm_pc, after)
}

@(private = "file")
node_emit_flags :: proc(n: ^Ast_Node, rules: []Ast_Rule) -> Emit_Flags {
	if n == nil { return {} }
	#partial switch n.kind {
	case .Field, .Const_Field:          return {.Top_Fields, .Explicit_Emit, .Emits_Value}
	case .Obj, .Arr, .Capture, .Coerce: return {.Explicit_Emit, .Emits_Value}
	case .Call:                         return {.Emits_Value} if !rules[n.rule_id].is_silent else {}
	case .Seq, .Choice:
		f: Emit_Flags
		for ch in n.children { f |= node_emit_flags(ch, rules) }
		return f
	case .Repeat:
		return {} if n.max_rep == 0 else node_emit_flags(n.child, rules)
	}
	return {}
}

@(private = "file")
is_explicitly_silent :: proc(n: ^Ast_Node, rules: []Ast_Rule) -> bool {
	if n == nil { return false }
	#partial switch n.kind {
	case .Call:
		return rules[n.rule_id].is_silent
	case .And, .Not:
		return true
	case .Repeat:
		return is_explicitly_silent(n.child, rules)
	case .Seq, .Choice:
		if len(n.children) == 0 { return false }
		for ch in n.children {
			if !is_explicitly_silent(ch, rules) { return false }
		}
		return true
	}
	return false
}

@(private = "file")
has_silent_branch :: proc(n: ^Ast_Node, rules: []Ast_Rule) -> bool {
	if n == nil { return false }
	if n.kind == .Choice {
		for ch in n.children {
			if has_silent_branch(ch, rules) { return true }
		}
		return false
	}
	return is_explicitly_silent(n, rules)
}

@(private = "file")
may_emit_empty_field :: proc(n: ^Ast_Node, rules: []Ast_Rule) -> bool {
	if n == nil { return true }
	#partial switch n.kind {
	case .Obj, .Arr, .Capture, .Coerce: return false
	}
	return (.Emits_Value in node_emit_flags(n, rules)) || has_silent_branch(n, rules)
}

@(private = "file")
emit_capture :: proc(c: ^Compiler, n: ^Ast_Node, coerce: Coerce_Kind) {
	target, saved_lex := n, c.in_lexical
	if target.kind == .Capture {
		c.in_lexical = true
		target = target.child
	}
	emit_inst(c, Inst{op = .Cap_Start, a = i32(coerce != .None && coerce != .Str)})
	emit_node(c, target)
	emit_inst(c, Inst{op = .Cap_End, a = i32(coerce)})
	c.in_lexical = saved_lex
}

@(private = "file")
emit_wrapped :: proc(c: ^Compiler, n: ^Ast_Node, wrap: Value_Wrap) {
	if n == nil || c.has_err || c.oom^ { return }
	if wrap == .None { emit_node(c, n); return }
	if n.kind == .Choice { emit_choice(c, n.children, wrap); return }
	flags := node_emit_flags(n, c.g.rules[:])
	if wrap == .Rule && .Top_Fields in flags {
		emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Open_Obj)})
		emit_node(c, n)
		emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Close)})
		return
	}
	if (wrap == .Rule || wrap == .Field) && is_explicitly_silent(n, c.g.rules[:]) {
		emit_node(c, n)
		return
	}
	has_emit := (.Explicit_Emit in flags) if wrap == .Lexical else (.Emits_Value in flags)
	if has_emit { emit_node(c, n) } else { emit_capture(c, n, .None) }
}

@(private = "file")
emit_rule_body :: proc(c: ^Compiler, r: Ast_Rule) {
	c.in_lexical = r.is_lexical
	wrap: Value_Wrap = .None if r.is_silent else (.Lexical if r.is_lexical else .Rule)
	emit_wrapped(c, r.body, wrap)
}

@(private = "file")
first_single_byte :: proc "contextless" (fs: First_Set) -> (b: u8, ok: bool) {
	if fs.nullable { return 0, false }
	total := intrinsics.count_ones(fs.bits[0]) + intrinsics.count_ones(fs.bits[1]) +
		intrinsics.count_ones(fs.bits[2]) + intrinsics.count_ones(fs.bits[3])
	if total != 1 { return 0, false }
	for w in 0 ..< 4 {
		if fs.bits[w] != 0 { return u8(w * 64 + int(intrinsics.count_trailing_zeros(fs.bits[w]))), true }
	}
	return 0, false
}

@(private = "file")
leading_class_id :: proc "contextless" (n: ^Ast_Node) -> (id: i32, ok: bool) {
	for cur := n; cur != nil; {
		#partial switch cur.kind {
		case .Class: return cur.id, true
		case .Repeat:
			if cur.min_rep < 1 { return -1, false }
			cur = cur.child
		case .Seq:
			if len(cur.children) == 0 { return -1, false }
			cur = cur.children[0]
		case .Capture, .Coerce, .Obj, .Arr, .Field:
			cur = cur.child
		case:
			return -1, false
		}
	}
	return -1, false
}

@(private = "file")
emit_choice :: proc(c: ^Compiler, alts: []^Ast_Node, wrap: Value_Wrap) {
	end_patches := make([dynamic]i32, 0, len(alts), c.tmp_alloc)
	for i in 0 ..< len(alts) - 1 {
		alt := alts[i]
		test_pc := i32(-1)
		single_terminal := false
		if b, ok_b := first_single_byte(alt.first); ok_b {
			test_pc = emit_inst(c, Inst{op = .Test_Char, a = i32(b)})
			single_terminal = wrap == .None && ((alt.kind == .Lit && len(alt.s) == 1) || alt.kind == .Class)
		} else if cls_id, ok_cls := leading_class_id(alt); ok_cls {
			test_pc = emit_inst(c, Inst{op = .Test_Class, a = cls_id})
			single_terminal = wrap == .None && alt.kind == .Class
		}
		if single_terminal {
			emit_node(c, alt)
			append(&end_patches, emit_inst(c, Inst{op = .Jmp}))
		} else {
			ch_pc := emit_inst(c, Inst{op = .Choice})
			emit_wrapped(c, alt, wrap)
			append(&end_patches, emit_inst(c, Inst{op = .Commit}))
			patch_a(c, ch_pc, i32(len(c.insts)))
		}
		if test_pc >= 0 && !c.has_err && !c.oom^ && int(test_pc) < len(c.insts) {
			c.insts[test_pc].b = i32(len(c.insts))
		}
		if c.has_err || c.oom^ { return }
	}
	emit_wrapped(c, alts[len(alts) - 1], wrap)
	end_pc := i32(len(c.insts))
	for p in end_patches { patch_a(c, p, end_pc) }
}

@(private = "file")
emit_node :: proc(c: ^Compiler, n: ^Ast_Node) {
	if n == nil || c.has_err || c.oom^ { return }
	c.emit_calls += 1
	if c.emit_calls > MAX_INSTS * 8 { compile_fail(c, n.offset, "PEG bytecode exceeds maximum instruction limit"); return }

	switch n.kind {
	case .Lit:
		if len(n.s) == 1 {
			emit_inst(c, Inst{op = .Char, a = i32(n.s[0])})
		} else if len(n.s) > 1 {
			off := i32(len(c.bytes))
			append(&c.bytes, ..transmute([]u8)n.s)
			emit_inst(c, Inst{op = .Span, a = off, b = i32(len(n.s))})
		}
	case .Class: emit_inst(c, Inst{op = .Class, a = n.id})
	case .Any:   emit_inst(c, Inst{op = .Any})
	case .Regex: emit_inst(c, Inst{op = .Regex, a = n.id, b = c.regex_mode[n.id]})
	case .Call:  emit_inst(c, Inst{op = .Call, a = i32(n.rule_id)})
	case .Const_Field:
		kid := intern_key(c, n.s)
		cid := i32(len(c.consts))
		append(&c.consts, n.const_val)
		emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Key), b = kid})
		emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Const), b = cid})
	case .Field:
		if .Top_Fields in node_emit_flags(n.child, c.g.rules[:]) {
			compile_fail(c, n.offset, "nested field inside field value; wrap in '{ ... }'")
			return
		}
		kid := intern_key(c, n.s)
		if inner, ck, is_opt := is_optional_field_child(n.child); is_opt {
			ch_pc := emit_inst(c, Inst{op = .Choice})
			emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Key), b = kid})
			if ck != .None {
				emit_capture(c, inner, ck)
			} else {
				emit_wrapped(c, inner, .Field)
				if may_emit_empty_field(inner, c.g.rules[:]) { emit_inst(c, Inst{op = .Emit, a = -1}) }
			}
			emit_opt_choice(c, ch_pc)
		} else {
			emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Key), b = kid})
			emit_wrapped(c, n.child, .Field)
			if may_emit_empty_field(n.child, c.g.rules[:]) { emit_inst(c, Inst{op = .Emit, a = -1}) }
		}
	case .Obj, .Arr:
		if n.kind == .Arr && .Top_Fields in node_emit_flags(n.child, c.g.rules[:]) {
			compile_fail(c, n.offset, "named field inside '@[ ... ]'; wrap in '{ ... }'")
			return
		}
		emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Open_Obj if n.kind == .Obj else Event_Kind.Open_Arr)})
		emit_node(c, n.child)
		emit_inst(c, Inst{op = .Emit, a = i32(Event_Kind.Close)})
	case .Capture: emit_capture(c, n, .None)
	case .Coerce:  emit_capture(c, n.child, n.coerce)
	case .Seq:
		emitted_consuming := false
		for ch in n.children {
			if seq_needs_skip(c.in_lexical, c.has_skip, emitted_consuming, ch) { emit_skip(c) }
			emit_node(c, ch)
			if ch.kind != .Const_Field { emitted_consuming = true }
		}
	case .Choice:
		emit_choice(c, n.children, .None)
	case .Repeat:
		min_c, max_c := int(n.min_rep), int(n.max_rep)
		if min_c == 0 && max_c == 0 { return }
		// Bare character-class and `.` loops (`[0-9]+`, `[^\s]+`, `.+`) stay contiguous even in `<-` rules.
		need_skip := repeat_needs_skip(c.in_lexical, c.has_skip, n)
		if min_c == 0 && max_c == 1 {
			ch_pc := emit_inst(c, Inst{op = .Choice})
			emit_node(c, n.child)
			emit_opt_choice(c, ch_pc)
			return
		}
		if max_c < 0 && min_c >= 0 && !need_skip && n.child.kind == .Class {
			emit_inst(c, Inst{op = .Span_Class, a = n.child.id, b = i32(min_c)})
			return
		}
		if min_c == 0 && max_c < 0 {
			ch_pc := emit_inst(c, Inst{op = .Choice})
			if need_skip {
				emit_node(c, n.child)
				pc1 := emit_inst(c, Inst{op = .Partial_Commit})
				loop_sep := i32(len(c.insts))
				patch_a(c, pc1, loop_sep)
				emit_skip(c)
				emit_node(c, n.child)
				emit_inst(c, Inst{op = .Partial_Commit, a = loop_sep})
			} else {
				loop_pc := i32(len(c.insts))
				emit_node(c, n.child)
				emit_inst(c, Inst{op = .Partial_Commit, a = loop_pc})
			}
			patch_a(c, ch_pc, i32(len(c.insts)))
			return
		}
		// Required iterations (stop immediately if body emits 0 instructions and no skip).
		for i in 0 ..< min_c {
			if i > 0 && need_skip { emit_skip(c) }
			before := len(c.insts)
			emit_node(c, n.child)
			if c.has_err || c.oom^ { return }
			if len(c.insts) == before && !need_skip { break }
		}
		if max_c < 0 {
			ch_pc := emit_inst(c, Inst{op = .Choice})
			loop_pc := i32(len(c.insts))
			if need_skip { emit_skip(c) }
			emit_node(c, n.child)
			emit_inst(c, Inst{op = .Partial_Commit, a = loop_pc})
			patch_a(c, ch_pc, i32(len(c.insts)))
			return
		}
		if opt_count := max_c - min_c; opt_count > 0 {
			done_patches := make([dynamic]i32, 0, opt_count, c.tmp_alloc)
			for k in 0 ..< opt_count {
				ch_pc := emit_inst(c, Inst{op = .Choice})
				body_start := len(c.insts)
				if (min_c + k > 0) && need_skip { emit_skip(c) }
				emit_node(c, n.child)
				if c.has_err || c.oom^ { return }
				if len(c.insts) == body_start && !need_skip { resize(&c.insts, int(ch_pc)); break }
				append(&done_patches, ch_pc)
				cm_pc := emit_inst(c, Inst{op = .Commit})
				patch_a(c, cm_pc, i32(len(c.insts)))
			}
			done_pc := i32(len(c.insts))
			for p in done_patches { patch_a(c, p, done_pc) }
		}
	case .And:
		ch_pc := emit_inst(c, Inst{op = .Choice, b = 1})
		emit_node(c, n.child)
		bc_pc := emit_inst(c, Inst{op = .Back_Commit})
		fail_pc := emit_inst(c, Inst{op = .Fail})
		patch_a(c, ch_pc, fail_pc)
		patch_a(c, bc_pc, i32(len(c.insts)))
	case .Not:
		ch_pc := emit_inst(c, Inst{op = .Choice, b = 2})
		emit_node(c, n.child)
		emit_inst(c, Inst{op = .Fail_Twice})
		patch_a(c, ch_pc, i32(len(c.insts)))
	}
}
