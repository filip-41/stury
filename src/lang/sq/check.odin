package sq

import "base:runtime"
import "core:fmt"
import "core:strings"
import "stury:lib/base/peg"
import "stury:lib/base/regex"
import "stury:lib/query"

// Static checker: lexical scope/slot resolution, host/prelude protection, Value vs Sequence
// category checking, pattern compilation, and shape lowering.

@(private)
MAX_CHECK_ERRORS :: 128

@(private)
host_lookup :: proc(name: string) -> (host: Host_Binding_Kind, cat: Category, ok: bool) {
	switch name {
	case "input":   return .Input, .Value, true
	case "inputs":  return .Inputs, .Sequence, true
	case "args":    return .Args, .Value, true
	case "sources": return .Sources, .Value, true
	}
	return .Input, .Value, false
}

// ---------------------------------------------------------------------------
// Checker state and scopes
// ---------------------------------------------------------------------------

@(private)
Raw_Error :: struct {
	kind:    Compile_Error_Kind,
	offset:  int,
	span:    Span,
	message: string,
}

@(private)
Scope_Kind :: enum u8 {
	Global,
	For,
	Group_Key,
	Group_Body,
	Def,
	Block,
}

@(private)
Binding_Kind :: enum u8 {
	Var,
	Param,
	Def,
}

@(private)
Binding :: struct {
	name:          string,
	kind:          Binding_Kind,
	cat:           Category,
	slot:          int,
	param_id:      int,
	def_val_index: int,
	def_seq_index: int,
	is_row:         bool,
	regex_pattern:  int, // >= 0 if bound to a compile-time ~r/.../ literal (index into c.patterns), -1 otherwise
	is_pattern_val: bool, // true if bound to a pattern literal (~r, ~g, ~p) or alias thereof
	stype:          ^Type_Expr, // static type (element type for a Sequence), nil when unknown
	is_rows:        bool, // a group's materialized `into` sequence, where `[*]` iterates its elements
}

@(private)
Scope :: struct {
	parent:   int,
	kind:     Scope_Kind,
	bindings: [dynamic]Binding,
}

@(private)
Def_Info :: struct {
	param_ids:   []int,
	param_slots: []int,
	return_cat:  Category,
	return_type: ^Type_Expr,
}

@(private)
Shape_Ref :: struct {
	name: string,
	decl: ^Shape_Decl,
}

@(private)
Checker :: struct {
	prog:       ^Program,
	alloc:      runtime.Allocator,
	max_depth:  int,
	depth:      int,
	shadow_policy:        Shadow_Policy,
	suppress_shadow_warn: bool,
	source:               string,
	cur_file_id:          u32,

	scopes:        [dynamic]Scope,
	cur_scope:     int,
	next_slot:     int,
	next_param_id: int,

	defs:       [dynamic]Def_Info,
	def_decls:  [dynamic]^Decl,
	errors:     [dynamic]Raw_Error,
	warnings:   [dynamic]Compile_Warning,
	patterns:   [dynamic]Compiled_Pattern,
	struct_patterns: [dynamic]^Pattern,
	pegs:       [dynamic]Compiled_Peg,
	shapes:     [dynamic]Compiled_Shape,
	shape_asts: [dynamic]Shape_Ref,
	shape_names:     [dynamic]string,
	referenced_args:         [dynamic]string,
	referenced_sources:      [dynamic]string,
	referenced_source_spans: [dynamic]Span,
	args_uses:          int,
	args_static_uses:   int,
	sources_uses:       int,
	sources_static_uses: int,
	input_typed:     bool,
	had_error:       bool,
	hide_row_below:  int,
	cur_def_name:    string,
}

@(private = "file")
record_referenced :: proc(c: ^Checker, list: ^[dynamic]string, name: string) -> []string {
	if len(name) == 0 { return list[:] }
	for prev in list^ {
		if prev == name { return list[:] }
	}
	if list.allocator.procedure == nil { list.allocator = c.alloc }
	if _, err := append(list, name); err != nil {
		c_error(c, .Memory, 0, "out of memory")
	}
	return list[:]
}

@(private = "file")
record_referenced_source :: proc(c: ^Checker, name: string, span: Span) {
	if len(name) == 0 { return }
	for prev in c.referenced_sources {
		if prev == name { return }
	}
	if c.referenced_sources.allocator.procedure == nil { c.referenced_sources.allocator = c.alloc }
	if c.referenced_source_spans.allocator.procedure == nil { c.referenced_source_spans.allocator = c.alloc }
	if _, err := append(&c.referenced_sources, name); err != nil {
		c_error(c, .Memory, span.lo, "out of memory")
		return
	}
	if _, err := append(&c.referenced_source_spans, span); err != nil {
		c_error(c, .Memory, span.lo, "out of memory")
		return
	}
	c.prog.referenced_sources = c.referenced_sources[:]
	c.prog.referenced_source_spans = c.referenced_source_spans[:]
}

@(private)
c_clone :: proc(c: ^Checker, s: string) -> string {
	if len(s) == 0 { return "" }
	out, err := strings.clone(s, c.alloc)
	if err != nil { return "" }
	return out
}

@(private)
c_error :: proc(c: ^Checker, kind: Compile_Error_Kind, offset: int, msg: string, span := Span{}) {
	c.had_error = true
	if len(c.errors) >= MAX_CHECK_ERRORS { return }
	eff := span if span.hi > span.lo || span.lo != 0 || span.file_id != 0 else Span{file_id = c.cur_file_id, lo = offset, hi = offset}
	append(&c.errors, Raw_Error{kind = kind, offset = offset, span = eff, message = msg})
}

@(private)
c_error_span :: proc(c: ^Checker, kind: Compile_Error_Kind, span: Span, msg: string) {
	c_error(c, kind, span.lo, msg, span)
}

@(private)
c_warn :: proc(c: ^Checker, offset: int, msg: string, span := Span{}) {
	eff := span if span.hi > span.lo || span.lo != 0 || span.file_id != 0 else Span{file_id = c.cur_file_id, lo = offset, hi = offset}
	sf, _ := program_source_for(c.prog, eff)
	line, col := peg.offset_to_line_col(sf.text, eff.lo)
	append(&c.warnings, Compile_Warning{file = sf.name, message = msg, offset = offset, line = line, col = col, span = eff})
}

@(private)
c_error_parts :: proc(c: ^Checker, kind: Compile_Error_Kind, offset: int, fallback: string, parts: ..string) {
	if len(c.errors) >= MAX_CHECK_ERRORS { return }
	msg, err := strings.concatenate(parts, c.alloc)
	if err != nil || len(msg) == 0 {
		c_error(c, kind, offset, fallback)
		return
	}
	c_error(c, kind, offset, msg)
}

@(private)
c_error_span_parts :: proc(c: ^Checker, kind: Compile_Error_Kind, span: Span, fallback: string, parts: ..string) {
	if len(c.errors) >= MAX_CHECK_ERRORS { return }
	msg, err := strings.concatenate(parts, c.alloc)
	if err != nil || len(msg) == 0 {
		c_error_span(c, kind, span, fallback)
		return
	}
	c_error_span(c, kind, span, msg)
}

@(private)
push_scope :: proc(c: ^Checker, kind: Scope_Kind, parent: int) -> int {
	s: Scope
	s.parent = parent
	s.kind = kind
	s.bindings.allocator = c.alloc
	idx := len(c.scopes)
	if _, err := append(&c.scopes, s); err != nil {
		c_error(c, .Memory, 0, "out of memory")
		return parent
	}
	c.cur_scope = idx
	return idx
}

@(private)
bind_find_in :: proc(c: ^Checker, scope_idx: int, name: string) -> (Binding, bool) {
	if scope_idx < 0 || scope_idx >= len(c.scopes) { return {}, false }
	for b in c.scopes[scope_idx].bindings {
		if b.name == name { return b, true }
	}
	return {}, false
}

@(private = "file")
group_hide_below :: #force_inline proc(c: ^Checker) -> int {
	hide_below := c.hide_row_below
	for scan := c.cur_scope; scan >= 0; scan = c.scopes[scan].parent {
		if c.scopes[scan].kind == .Group_Body {
			if scan > hide_below { hide_below = scan }
			break
		}
	}
	return hide_below
}

@(private)
lookup_binding :: proc(c: ^Checker, name: string) -> (Binding, bool) {
	hide_below := group_hide_below(c)
	idx := c.cur_scope
	for idx >= 0 {
		for b in c.scopes[idx].bindings {
			if b.name != name { continue }
			if b.is_row && idx < hide_below { continue }
			return b, true
		}
		idx = c.scopes[idx].parent
	}
	return {}, false
}

@(private)
bind_find_ptr_in :: proc(c: ^Checker, scope_idx: int, name: string) -> ^Binding {
	if scope_idx < 0 || scope_idx >= len(c.scopes) { return nil }
	for &b in c.scopes[scope_idx].bindings {
		if b.name == name { return &b }
	}
	return nil
}

@(private)
c_check_shadow :: proc(c: ^Checker, name: string, offset: int, kind: Binding_Kind = .Var, span := Span{}) -> bool {
	if c.suppress_shadow_warn || c.shadow_policy == .Disabled { return true }
	_, is_builtin := builtin_lookup(name)
	is_ctx := !is_builtin && is_contextual_keyword(name)
	if !is_builtin && !is_ctx { return true }
	eff := span if span.hi > span.lo || span.lo != 0 || span.file_id != 0 else Span{lo = offset, hi = offset + len(name)}
	if is_builtin {
		msg: string
		merr: runtime.Allocator_Error
		if kind == .Def {
			msg, merr = strings.concatenate({"function '", name, "' shadows builtin '", name, "' (calls resolve to this def, not the builtin)"}, c.alloc)
		} else {
			msg, merr = strings.concatenate({"binding '", name, "' shadows builtin '", name, "'"}, c.alloc)
		}
		if merr != nil || len(msg) == 0 {
			msg = "function shadows builtin" if kind == .Def else "binding shadows builtin"
		}
		if c.shadow_policy == .Enforce || c.shadow_policy == .Strict_Enforce {
			c_error(c, .Scope, offset, msg, eff)
			return false
		}
		c_warn(c, offset, msg, eff)
		return true
	}
	// Contextual keyword: silent under Warn and Enforce, compile error under Strict_Enforce.
	if c.shadow_policy != .Strict_Enforce { return true }
	msg, merr := strings.concatenate({"binding '", name, "' shadows keyword '", name, "'"}, c.alloc)
	if merr != nil || len(msg) == 0 {
		msg = "binding shadows keyword"
	}
	c_error(c, .Scope, offset, msg, eff)
	return false
}

@(private)
add_binding :: proc(
	c: ^Checker,
	name: string,
	kind: Binding_Kind,
	cat: Category,
	offset: int,
	param_id := -1,
	def_val_index := -1,
	def_seq_index := -1,
	is_row := false,
	regex_pattern := -1,
	is_pattern_val := false,
	stype: ^Type_Expr = nil,
) -> (slot: int, ok: bool) {
	if _, _, is_host := host_lookup(name); is_host {
		c_error_parts(c, .Scope, offset, "cannot bind reserved name", "cannot bind host name '", name, "'")
		return -1, false
	}
	if _, exists := bind_find_in(c, c.cur_scope, name); exists {
		c_error_parts(c, .Scope, offset, "duplicate binding", "duplicate binding '", name, "'")
		return -1, false
	}
	_ = c_check_shadow(c, name, offset, kind, Span{lo = offset, hi = offset + len(name)})
	// Keep the binding in scope even after a shadow error so later calls do not cascade into the shadowed builtin.
	slot = c.next_slot
	c.next_slot += 1
	b := Binding{
		name           = name,
		kind           = kind,
		cat            = cat,
		slot           = slot,
		param_id       = param_id,
		def_val_index  = def_val_index,
		def_seq_index  = def_seq_index,
		is_row         = is_row,
		regex_pattern  = regex_pattern,
		is_pattern_val = is_pattern_val,
		stype          = stype,
	}
	if _, err := append(&c.scopes[c.cur_scope].bindings, b); err != nil {
		c_error(c, .Memory, offset, "out of memory")
		return -1, false
	}
	return slot, true
}

@(private)
expr_regex_pattern :: proc(c: ^Checker, e: ^Expr) -> int {
	if e == nil { return -1 }
	if e.kind == .Pattern_Literal && e.pattern_kind == .Regex && e.pattern_index >= 0 && e.pattern_index < len(c.patterns) {
		return e.pattern_index
	}
	if e.kind == .Ident && !e.is_builtin {
		if b, ok := lookup_binding(c, e.name); ok && b.regex_pattern >= 0 && b.regex_pattern < len(c.patterns) {
			return b.regex_pattern
		}
	}
	return -1
}

@(private = "file")
expr_is_non_array_literal :: proc(e: ^Expr) -> bool {
	#partial switch e.kind {
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Interp, .Pattern_Literal, .Object: return true
	}
	return false
}

@(private)
expr_is_pattern_val :: proc(c: ^Checker, e: ^Expr) -> bool {
	if e == nil { return false }
	if e.kind == .Pattern_Literal {
		return true
	}
	if e.kind == .Ident && !e.is_builtin {
		if b, ok := lookup_binding(c, e.name); ok && b.is_pattern_val {
			return true
		}
	}
	return false
}

@(private)
lookup_hidden_row_binding :: proc(c: ^Checker, name: string) -> bool {
	hide_below := group_hide_below(c)
	if hide_below < 0 { return false }
	idx := c.cur_scope
	for idx >= 0 {
		for b in c.scopes[idx].bindings {
			if b.name == name && b.is_row && idx < hide_below { return true }
		}
		idx = c.scopes[idx].parent
	}
	return false
}

@(private)
require_value :: proc(c: ^Checker, e: ^Expr) {
	if e == nil { return }
	if e.cat == .Sequence {
		c_error(c, .Type, e.offset, "sequence used where a single value is required (wrap in [...] to collect or aggregate with count/first)")
	}
}

@(private)
check_value_expr :: proc(c: ^Checker, e: ^Expr) {
	check_expr(c, e)
	require_value(c, e)
}

// ---------------------------------------------------------------------------
// Pattern interning and binding
// ---------------------------------------------------------------------------

@(private = "file")
MAX_EXPANDED_REGEX_BYTES :: 64 * 1024

@(private = "file")
Named_Cap_Type :: struct {
	name: string,
	kind: Capture_Type,
}

@(private = "file")
is_valid_regex_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || s == "_" || !is_ident_start(s[0]) { return false }
	for i in 1 ..< len(s) {
		if !is_ident_cont(s[i]) { return false }
	}
	return true
}

@(private = "file")
skip_regex_char_class :: proc "contextless" (s: string, start: int) -> int {
	n := len(s)
	i := start + 1
	if i < n && s[i] == '^' { i += 1 }
	if i < n && s[i] == ']' { i += 1 }
	depth := 1
	for i < n && depth > 0 {
		ch := s[i]
		if ch == '\\' {
			i += 2 if i + 1 < n else 1
			continue
		}
		if ch == '[' && i + 1 < n {
			next := s[i + 1]
			if next == ':' || next == '.' || next == '=' {
				i += 2
				for i + 1 < n && !(s[i] == next && s[i + 1] == ']') {
					i += 1
				}
				if i + 1 < n { i += 2 }
				continue
			}
			depth += 1
			i += 1
			if i < n && s[i] == '^' { i += 1 }
			if i < n && s[i] == ']' { i += 1 }
			continue
		}
		if ch == ']' {
			depth -= 1
			i += 1
			continue
		}
		i += 1
	}
	return i
}

@(private = "file")
scan_literal_named_captures :: proc(c: ^Checker, chunk: string, extend: bool, out: ^[dynamic]Named_Cap_Type, offset: int) -> bool {
	n := len(chunk)
	i := 0
	for i < n {
		ch := chunk[i]
		if ch == '\\' {
			if i + 1 < n && chunk[i + 1] == 'Q' {
				i += 2
				for i + 1 < n && !(chunk[i] == '\\' && chunk[i + 1] == 'E') {
					i += 1
				}
				i += 2 if i + 1 < n else (n - i)
				continue
			}
			i += 2 if i + 1 < n else 1
			continue
		}
		if extend && ch == '#' {
			for i < n && chunk[i] != '\n' { i += 1 }
			continue
		}
		if ch == '[' {
			i = skip_regex_char_class(chunk, i)
			continue
		}
		if ch == '(' && i + 2 < n && chunk[i + 1] == '?' {
			c2 := chunk[i + 2]
			if c2 == '#' {
				i += 3
				for i < n && chunk[i] != ')' {
					if chunk[i] == '\\' && i + 1 < n {
						i += 2
						continue
					}
					i += 1
				}
				if i < n { i += 1 }
				continue
			}
			if c2 == '<' || c2 == '\'' || (c2 == 'P' && i + 3 < n && chunk[i + 3] == '<') {
				if c2 == '<' && i + 3 < n && (chunk[i + 3] == '=' || chunk[i + 3] == '!') {
					i += 4
					continue
				}
				name_lo := i + 4 if c2 == 'P' else i + 3
				close_ch := u8('\'') if c2 == '\'' else u8('>')
				j := name_lo
				for j < n && chunk[j] != close_ch && chunk[j] != ')' { j += 1 }
				if j < n && chunk[j] == close_ch && j > name_lo {
					if _, aerr := append(out, Named_Cap_Type{name = chunk[name_lo : j], kind = .String}); aerr != nil {
						c_error(c, .Memory, offset, "out of memory")
						return false
					}
					i = j + 1
					continue
				}
				i = name_lo
				continue
			}
			i += 2
			continue
		}
		i += 1
	}
	return true
}

@(private = "file")
expand_append :: proc(c: ^Checker, out: ^[dynamic]u8, text: string, offset: int) -> bool {
	if len(out^) + len(text) > MAX_EXPANDED_REGEX_BYTES {
		c_error(c, .Pattern, offset, "expanded regular expression exceeds maximum size")
		return false
	}
	if _, aerr := append(out, ..transmute([]u8)text); aerr != nil {
		c_error(c, .Memory, offset, "out of memory")
		return false
	}
	return true
}

@(private = "file")
expand_regex_fragments :: proc(
	c: ^Checker,
	source: string,
	flags: regex.Flags,
	offset: int,
) -> (expanded: string, named_caps: []Named_Cap_Type, has_typed: bool, ok: bool) {
	if strings.index(source, "%{") < 0 {
		return source, nil, false, true
	}
	out: [dynamic]u8
	out.allocator = c.alloc
	caps: [dynamic]Named_Cap_Type
	caps.allocator = c.alloc

	n := len(source)
	lit_start := 0
	i := 0
	for i < n {
		if source[i] == '\\' {
			if i + 2 < n && source[i + 1] == '%' && source[i + 2] == '{' {
				if i > lit_start {
					chunk := source[lit_start:i]
					if !scan_literal_named_captures(c, chunk, flags.extend, &caps, offset) { return "", nil, false, false }
					if !expand_append(c, &out, chunk, offset) { return "", nil, false, false }
				}
				if !expand_append(c, &out, "%{", offset) { return "", nil, false, false }
				i += 3
				lit_start = i
				continue
			}
			i += 2 if i + 1 < n else 1
			continue
		}
		if source[i] == '%' && i + 1 < n && source[i + 1] == '{' {
			if i > lit_start {
				chunk := source[lit_start:i]
				if !scan_literal_named_captures(c, chunk, flags.extend, &caps, offset) { return "", nil, false, false }
				if !expand_append(c, &out, chunk, offset) { return "", nil, false, false }
			}
			close_idx := i + 2
			for close_idx < n && source[close_idx] != '}' {
				close_idx += 1
			}
			if close_idx >= n {
				c_error(c, .Pattern, offset, "unterminated regex fragment interpolation '%{'")
				return "", nil, false, false
			}
			inner := source[i + 2 : close_idx]
			parts: [4]string
			part_count := 0
			seg_start := 0
			for k in 0 ..= len(inner) {
				if k == len(inner) || inner[k] == ':' {
					if part_count < len(parts) {
						parts[part_count] = inner[seg_start:k]
					}
					part_count += 1
					seg_start = k + 1
				}
			}
			if part_count > 3 {
				c_error(c, .Pattern, offset, "too many ':' segments in regex fragment interpolation")
				return "", nil, false, false
			}
			frag_name := parts[0]
			if !is_valid_regex_ident(frag_name) {
				if len(frag_name) == 0 {
					c_error(c, .Pattern, offset, "empty regex fragment name in '%{...}'")
				} else {
					c_error_parts(c, .Pattern, offset, "invalid regex fragment name", "invalid regex fragment name '", frag_name, "'")
				}
				return "", nil, false, false
			}
			b, found_binding := lookup_binding(c, frag_name)
			if !found_binding {
				if _, _, is_host := host_lookup(frag_name); is_host {
					c_error_parts(c, .Type, offset, "regex fragment must be a compile-time regex literal",
						"regex fragment '", frag_name, "' must be a compile-time regex literal")
				} else {
					c_error_parts(c, .Scope, offset, "unknown regex fragment", "unknown regex fragment '", frag_name, "'")
				}
				return "", nil, false, false
			}
			if b.regex_pattern < 0 || b.regex_pattern >= len(c.patterns) {
				c_error_parts(c, .Type, offset, "regex fragment must be a compile-time regex literal",
					"regex fragment '", frag_name, "' must be a compile-time regex literal")
				return "", nil, false, false
			}
			has_name := part_count >= 2
			cap_name := parts[1] if has_name else ""
			if has_name && !is_valid_regex_ident(cap_name) {
				if len(cap_name) == 0 {
					c_error(c, .Pattern, offset, "empty capture name in regex fragment interpolation")
				} else {
					c_error_parts(c, .Pattern, offset, "invalid regex capture name", "invalid regex capture name '", cap_name, "'")
				}
				return "", nil, false, false
			}
			cap_type := Capture_Type.String
			if part_count == 3 {
				switch parts[2] {
				case "int":   cap_type = .Int
				case "float": cap_type = .Float
				case "bool":  cap_type = .Bool
				case:
					c_error_parts(c, .Pattern, offset, "unknown capture type",
						"unknown capture type '", parts[2], "' (expected int, float, or bool)")
					return "", nil, false, false
				}
			}
			fcp := &c.patterns[b.regex_pattern]
			flag_buf: [8]u8
			flen := 0
			if fcp.flags.fold      { flag_buf[flen] = 'i'; flen += 1 }
			if fcp.flags.multiline { flag_buf[flen] = 'm'; flen += 1 }
			if fcp.flags.dotall    { flag_buf[flen] = 's'; flen += 1 }
			if fcp.flags.extend    { flag_buf[flen] = 'x'; flen += 1 }
			if flags.extend && !fcp.flags.extend {
				flag_buf[flen] = '-'; flen += 1
				flag_buf[flen] = 'x'; flen += 1
			}
			flag_spec := string(flag_buf[:flen])
			need_nl := fcp.flags.extend && len(fcp.pattern) > 0 && fcp.pattern[len(fcp.pattern) - 1] != '\n'
			if has_name {
				if !expand_append(c, &out, "(?<", offset) || !expand_append(c, &out, cap_name, offset) || !expand_append(c, &out, ">", offset) {
					return "", nil, false, false
				}
			}
			wrap_inner := flen > 0 || !has_name
			if wrap_inner {
				if !expand_append(c, &out, "(?", offset) || (flen > 0 && !expand_append(c, &out, flag_spec, offset)) || !expand_append(c, &out, ":", offset) {
					return "", nil, false, false
				}
			}
			if !expand_append(c, &out, fcp.pattern, offset) { return "", nil, false, false }
			if flen > 0 && need_nl && !expand_append(c, &out, "\n", offset) { return "", nil, false, false }
			if wrap_inner && !expand_append(c, &out, ")", offset) { return "", nil, false, false }
			if has_name {
				if !expand_append(c, &out, ")", offset) { return "", nil, false, false }
				if _, aerr := append(&caps, Named_Cap_Type{name = cap_name, kind = cap_type}); aerr != nil {
					c_error(c, .Memory, offset, "out of memory")
					return "", nil, false, false
				}
				if cap_type != .String { has_typed = true }
			}
			if fcp.regex != nil {
				f_names := regex.group_names(fcp.regex)
				for g in 1 ..< len(f_names) {
					if f_names[g] == "" { continue }
					fk := fcp.capture_types[g] if g < len(fcp.capture_types) else Capture_Type.String
					if _, aerr := append(&caps, Named_Cap_Type{name = f_names[g], kind = fk}); aerr != nil {
						c_error(c, .Memory, offset, "out of memory")
						return "", nil, false, false
					}
					if fk != .String { has_typed = true }
				}
			}
			i = close_idx + 1
			lit_start = i
			continue
		}
		i += 1
	}
	if lit_start < n {
		chunk := source[lit_start:]
		if !scan_literal_named_captures(c, chunk, flags.extend, &caps, offset) { return "", nil, false, false }
		if !expand_append(c, &out, chunk, offset) { return "", nil, false, false }
	}
	return string(out[:]), caps[:], has_typed, true
}

@(private = "file")
capture_types_equal :: proc "contextless" (a, b: []Capture_Type) -> bool {
	if len(a) != len(b) { return false }
	for i in 0 ..< len(a) {
		if a[i] != b[i] { return false }
	}
	return true
}

@(private = "file")
build_capture_types :: proc(
	c: ^Checker,
	re: ^regex.Regex,
	named_caps: []Named_Cap_Type,
	offset: int,
) -> (types: []Capture_Type, ok: bool) {
	re_names := regex.group_names(re)
	if len(re_names) <= 1 { return nil, true }
	out, aerr := make([]Capture_Type, len(re_names), c.alloc)
	if aerr != nil {
		c_error(c, .Memory, offset, "out of memory")
		return nil, false
	}
	named_count := 0
	for g in 1 ..< len(re_names) {
		if re_names[g] != "" { named_count += 1 }
	}
	exact := named_count == len(named_caps)
	if exact {
		k := 0
		for g in 1 ..< len(re_names) {
			if re_names[g] == "" { continue }
			if re_names[g] != named_caps[k].name {
				exact = false
				break
			}
			k += 1
		}
	}
	if exact {
		k := 0
		for g in 1 ..< len(re_names) {
			if re_names[g] == "" { continue }
			out[g] = named_caps[k].kind
			k += 1
		}
		return out, true
	}
	// Fallback when inline option changes shifted literal group scanning: assign by group name.
	for nc in named_caps {
		if nc.kind == .String { continue }
		for g in 1 ..< len(re_names) {
			if re_names[g] == nc.name && out[g] == .String {
				out[g] = nc.kind
				break
			}
		}
	}
	return out, true
}

@(private)
intern_pattern :: proc(
	c: ^Checker,
	kind: Pattern_Literal_Kind,
	source: string,
	flags_text: string,
	flags: regex.Flags,
	offset: int,
) -> int {
	if kind != .Regex && kind != .Glob { return -1 }
	pat_src := source
	eff_flags := flags
	eff_flags_text := flags_text
	named_caps: []Named_Cap_Type
	has_typed := false
	if kind == .Regex {
		expanded, ncaps, typed, eok := expand_regex_fragments(c, source, flags, offset)
		if !eok { return -1 }
		pat_src = expanded
		named_caps = ncaps
		has_typed = typed
	} else {
		generated, ok := query.glob_to_regex(source, c.alloc)
		if !ok || generated == "" {
			c_error(c, .Pattern, offset, "invalid glob pattern")
			return -1
		}
		pat_src, eff_flags, eff_flags_text = generated, {}, ""
	}
	if !has_typed {
		for p, i in c.patterns {
			if p.kind == kind && p.pattern == pat_src && p.flags_text == eff_flags_text && len(p.capture_types) == 0 {
				return i
			}
		}
	}
	re, rerr := query.regex_compile_owned(pat_src, eff_flags, c.alloc)
	if rerr.kind != .None || re == nil {
		if rerr.kind == .Memory {
			c_error(c, .Memory, offset, "out of memory compiling pattern")
		} else if kind == .Regex && rerr.message != "" {
			c_error_parts(c, .Pattern, offset, "invalid regular expression", "invalid regular expression: ", rerr.message)
		} else {
			c_error(c, .Pattern, offset, "invalid regular expression" if kind == .Regex else "invalid glob pattern")
		}
		return -1
	}
	cap_types: []Capture_Type
	if has_typed {
		ct, ctok := build_capture_types(c, re, named_caps, offset)
		if !ctok { return -1 }
		cap_types = ct
		for p, i in c.patterns {
			if p.kind == kind && p.pattern == pat_src && p.flags_text == eff_flags_text && capture_types_equal(p.capture_types, cap_types) {
				return i
			}
		}
	}
	idx := len(c.patterns)
	if _, aerr := append(&c.patterns, Compiled_Pattern{
		kind          = kind,
		flags_text    = eff_flags_text,
		flags         = eff_flags,
		pattern       = pat_src,
		regex         = re,
		capture_types = cap_types,
	}); aerr != nil {
		c_error(c, .Memory, offset, "out of memory")
		return -1
	}
	return idx
}

@(private)
intern_peg :: proc(c: ^Checker, body: string, body_lo: int) -> int {
	for p, i in c.pegs {
		if p.source == body {
			return i
		}
	}
	backing := c.prog.backing
	compiled, perr, ok := peg.compile(body, backing)
	if !ok || compiled == nil {
		defer peg.error_destroy(&perr, backing)
		err_off := body_lo + max(perr.offset, 0)
		if perr.message == "out of memory" {
			c_error(c, .Memory, err_off, "out of memory compiling PEG grammar")
		} else if len(perr.message) > 0 {
			c_error_parts(c, .Pattern, err_off, "invalid PEG grammar", "invalid PEG grammar: ", perr.message)
		} else {
			c_error(c, .Pattern, err_off, "invalid PEG grammar")
		}
		return -1
	}
	idx := len(c.pegs)
	if _, aerr := append(&c.pegs, Compiled_Peg{
		source = body,
		prog   = compiled,
	}); aerr != nil {
		peg.destroy_program(compiled)
		c_error(c, .Memory, body_lo, "out of memory")
		return -1
	}
	for w in compiled.warnings {
		woff := body_lo + max(w.offset, 0)
		msg := c_clone(c, w.message)
		if msg == "" { msg = w.message }
		c_warn(c, woff, msg, Span{file_id = c.cur_file_id, lo = woff, hi = woff})
	}
	return idx
}

@(private = "file")
regex_capture_name_offset :: proc "contextless" (src: string, pat_lo: int, name: string) -> int {
	if pat_lo < 0 || pat_lo >= len(src) || len(name) == 0 { return pat_lo }
	n := len(src)
	i := pat_lo
	in_class := false
	class_first := false
	for i < n {
		c := src[i]
		if c == '\\' {
			i += 2
			class_first = false
			continue
		}
		if in_class {
			if c == ']' && !class_first { in_class = false }
			class_first = false
			i += 1
			continue
		}
		if c == '/' {
			break
		}
		if c == '[' {
			in_class = true
			class_first = true
			i += 1
			continue
		}
		if c == '(' && i + 2 < n && src[i + 1] == '?' {
			name_lo := -1
			close_ch := u8(0)
			if src[i + 2] == '<' && (i + 3 >= n || (src[i + 3] != '=' && src[i + 3] != '!')) {
				name_lo = i + 3
				close_ch = '>'
			} else if src[i + 2] == '\'' {
				name_lo = i + 3
				close_ch = '\''
			} else if src[i + 2] == 'P' && i + 3 < n && src[i + 3] == '<' {
				name_lo = i + 4
				close_ch = '>'
			}
			if name_lo >= 0 && name_lo + len(name) < n && src[name_lo + len(name)] == close_ch && src[name_lo:name_lo + len(name)] == name {
				return name_lo
			}
		}
		i += 1
	}
	return pat_lo
}

@(private = "file")
bind_capture_name :: proc(c: ^Checker, name: string, offset: int, is_row: bool) -> (slot: int, ok: bool) {
	switch name {
	case "absent", "null", "true", "false":
		c_error_parts(c, .Scope, offset, "cannot bind reserved literal capture", "cannot bind capture named '", name, "' (reserved literal)")
		return -1, false
	}
	if is_keyword(name) {
		c_error_parts(c, .Scope, offset, "cannot bind reserved keyword capture", "cannot bind capture named '", name, "' (reserved keyword)")
		return -1, false
	}
	return add_binding(c, name, .Var, .Value, offset, is_row = is_row)
}

@(private)
bind_pattern_depth :: proc(c: ^Checker, pat: ^Pattern, depth: int, is_row: bool) -> bool {
	if pat == nil { return true }
	if depth >= c.max_depth {
		c_error(c, .Depth, pat.offset, "pattern nesting too deep")
		return false
	}
	switch pat.kind {
	case .Wildcard, .Absent, .Null, .Bool, .Int, .Float, .String:
		return true
	case .Bind:
		slot, ok := add_binding(c, pat.name, .Var, .Value, pat.offset, is_row = is_row)
		if ok { pat.slot = slot }
		return ok
	case .Array:
		for item in pat.items {
			if !bind_pattern_depth(c, item, depth + 1, is_row) { return false }
		}
		if pat.has_rest && pat.rest_name != "" {
			if slot, ok := add_binding(c, pat.rest_name, .Var, .Value, pat.offset, is_row = is_row); ok {
				pat.rest_slot = slot
			}
		}
		return true
	case .Record:
		for f in pat.fields {
			if !bind_pattern_depth(c, f.pattern, depth + 1, is_row) { return false }
		}
		if pat.has_rest && pat.rest_name != "" {
			if slot, ok := add_binding(c, pat.rest_name, .Var, .Value, pat.offset, is_row = is_row); ok {
				pat.rest_slot = slot
			}
		}
		return true
	case .Regex:
		pat.pattern_index = intern_pattern(c, .Regex, pat.text, pat.flags, pat.regex_flags, pat.offset)
		if pat.pattern_index < 0 { return false }
		all_ok := true
		re := c.patterns[pat.pattern_index].regex
		if re != nil {
			names := regex.group_names(re)
			caps: [dynamic]Pattern_Capture
			caps.allocator = c.alloc
			for i in 1 ..< len(names) {
				nm := names[i]
				if nm == "" { continue }
				sf, _ := program_source_for(c.prog, pat.span)
				cap_off := regex_capture_name_offset(sf.text, pat.offset, nm)
				if slot, ok := bind_capture_name(c, nm, cap_off, is_row); ok {
					append(&caps, Pattern_Capture{name = c_clone(c, nm), slot = slot})
				} else {
					all_ok = false
				}
			}
			pat.captures = caps[:]
		}
		return all_ok
	case .Glob:
		pat.pattern_index = intern_pattern(c, .Glob, pat.text, "", {}, pat.offset)
		return pat.pattern_index >= 0
	case .Structural:
		return bind_pattern_depth(c, pat.inner, depth + 1, is_row)
	case .Peg:
		pat.pattern_index = intern_peg(c, pat.text, pat.offset)
		if pat.pattern_index < 0 { return false }
		all_ok := true
		pp := c.pegs[pat.pattern_index].prog
		if pp != nil {
			ecaps := pp.captures
			if len(ecaps) > 0 {
				caps: [dynamic]Pattern_Capture
				caps.allocator = c.alloc
				for ec in ecaps {
					if ec.name == "" { continue }
					cap_off := pat.offset + max(ec.offset, 0)
					if slot, ok := bind_capture_name(c, ec.name, cap_off, is_row); ok {
						append(&caps, Pattern_Capture{name = c_clone(c, ec.name), slot = slot})
					} else {
						all_ok = false
					}
				}
				pat.captures = caps[:]
			}
		}
		return all_ok
	case .Or:
		if len(pat.alts) == 0 { return true }
		scope_idx := c.cur_scope
		base_len := len(c.scopes[scope_idx].bindings)
		ok0 := bind_pattern_depth(c, pat.alts[0], depth + 1, is_row)
		end0 := len(c.scopes[scope_idx].bindings)
		saved_next_slot := c.next_slot
		all_ok := ok0
		for i in 1 ..< len(pat.alts) {
			tmp_idx := push_scope(c, .Block, scope_idx)
			old_sup := c.suppress_shadow_warn
			c.suppress_shadow_warn = true
			oki := bind_pattern_depth(c, pat.alts[i], depth + 1, is_row)
			c.suppress_shadow_warn = old_sup
			c.cur_scope = scope_idx
			expected := c.scopes[scope_idx].bindings[base_len:end0]
			got := c.scopes[tmp_idx].bindings[:]
			same_set := len(got) == len(expected)
			if same_set {
				for g in got {
					found := false
					for ex in expected {
						if ex.name == g.name {
							found = true
							break
						}
					}
					if !found {
						same_set = false
						break
					}
				}
			}
			if !same_set {
				c_error(c, .Pattern, pat.alts[i].offset, "all alternatives in an 'or' pattern must bind the same variables")
				all_ok = false
			} else if oki {
				remap_pattern_slots(pat.alts[i], expected)
			} else {
				all_ok = false
			}
			c.next_slot = saved_next_slot
		}
		return all_ok
	}
	return true
}

@(private)
remap_pattern_slots :: proc(pat: ^Pattern, expected: []Binding) {
	if pat == nil { return }
	find_slot :: proc(expected: []Binding, name: string) -> int {
		for b in expected {
			if b.name == name { return b.slot }
		}
		return -1
	}
	switch pat.kind {
	case .Bind:
		pat.slot = find_slot(expected, pat.name)
	case .Array:
		for item in pat.items { remap_pattern_slots(item, expected) }
		if pat.has_rest && pat.rest_name != "" {
			pat.rest_slot = find_slot(expected, pat.rest_name)
		}
	case .Record:
		for f in pat.fields { remap_pattern_slots(f.pattern, expected) }
		if pat.has_rest && pat.rest_name != "" {
			pat.rest_slot = find_slot(expected, pat.rest_name)
		}
	case .Regex, .Peg:
		for &cap in pat.captures {
			cap.slot = find_slot(expected, cap.name)
		}
	case .Structural:
		remap_pattern_slots(pat.inner, expected)
	case .Or:
		for alt in pat.alts { remap_pattern_slots(alt, expected) }
	case .Wildcard, .Absent, .Null, .Bool, .Int, .Float, .String, .Glob:
	}
}

@(private)
bind_pattern :: proc(c: ^Checker, pat: ^Pattern, is_row := false) -> bool {
	return bind_pattern_depth(c, pat, 0, is_row)
}

@(private)
check_pattern_literal_depth :: proc(c: ^Checker, pat: ^Pattern, depth: int) {
	if pat == nil { return }
	if depth >= c.max_depth {
		c_error(c, .Depth, pat.offset, "pattern nesting too deep")
		return
	}
	switch pat.kind {
	case .Regex:
		pat.pattern_index = intern_pattern(c, .Regex, pat.text, pat.flags, pat.regex_flags, pat.offset)
	case .Glob:
		pat.pattern_index = intern_pattern(c, .Glob, pat.text, "", {}, pat.offset)
	case .Peg:
		pat.pattern_index = intern_peg(c, pat.text, pat.offset)
	case .Array:
		for item in pat.items { check_pattern_literal_depth(c, item, depth + 1) }
	case .Record:
		for f in pat.fields { check_pattern_literal_depth(c, f.pattern, depth + 1) }
	case .Structural:
		check_pattern_literal_depth(c, pat.inner, depth + 1)
	case .Or:
		for alt in pat.alts { check_pattern_literal_depth(c, alt, depth + 1) }
	case .Wildcard, .Absent, .Bind, .Null, .Bool, .Int, .Float, .String:
	}
}

// ---------------------------------------------------------------------------
// Expression checking
// ---------------------------------------------------------------------------

@(private)
check_expr :: proc(c: ^Checker, e: ^Expr) -> Category {
	if e == nil { return .Value }
	if c.depth >= c.max_depth {
		c_error(c, .Depth, e.offset, "expression nesting too deep")
		e.cat = .Value
		return .Value
	}
	c.depth += 1
	defer c.depth -= 1

	switch e.kind {
	case .Absent, .Null, .Bool, .Int, .Float, .String:
		e.cat = .Value
		return .Value

	case .Interp:
		for part in e.parts {
			if part.expr != nil { check_value_expr(c, part.expr) }
		}
		e.cat = .Value
		return .Value

	case .Pattern_Literal:
		if e.pattern_kind == .Structural {
			check_pattern_literal_depth(c, e.pattern, 0)
			idx := len(c.struct_patterns)
			if _, aerr := append(&c.struct_patterns, e.pattern); aerr != nil {
				c_error(c, .Memory, e.offset, "out of memory")
			}
			e.pattern_index = idx
		} else if e.pattern_kind == .Peg {
			e.pattern_index = intern_peg(c, e.pattern_text, e.offset)
		} else {
			e.pattern_index = intern_pattern(c, e.pattern_kind, e.pattern_text, e.pattern_flags, e.regex_flags, e.offset)
		}
		e.cat = .Value
		return .Value

	case .Array:
		single_non_spread := len(e.items) == 1 && !e.items[0].spread
		for item in e.items {
			cat := check_expr(c, item.expr)
			if !item.spread && !single_non_spread && cat == .Sequence {
				c_error(c, .Type, e.offset, "sequence in array literal (use ...seq or iterate with for)")
			}
		}
		e.cat = .Value
		return .Value

	case .Object:
		static_unique := true
		for f, i in e.fields {
			if f.spread || f.key_expr != nil {
				static_unique = false
			} else if static_unique {
				for j in 0 ..< i {
					if e.fields[j].key == f.key {
						static_unique = false
						break
					}
				}
			}
			if !f.spread && f.key_expr != nil { check_value_expr(c, f.key_expr) }
			check_value_expr(c, f.value)
		}
		e.static_unique_keys = static_unique
		e.cat = .Value
		return .Value

	case .Ident:
		if host, hcat, ok := host_lookup(e.name); ok {
			e.is_builtin = true
			e.host = host
			e.slot = -1
			e.cat = hcat
			if host == .Args { c.prog.uses_args = true; c.args_uses += 1 }
			if host == .Sources { c.prog.uses_sources = true; c.sources_uses += 1 }
			return hcat
		}
		if b, ok := lookup_binding(c, e.name); ok {
			if b.kind == .Def {
				c_error_span_parts(c, .Scope, e.span, "function must be called", "function '", e.name, "' must be called")
				e.cat = .Value
				return .Value
			}
			e.is_builtin = false
			e.slot = b.slot
			e.is_param = b.kind == .Param
			e.param_id = b.param_id
			e.cat = b.cat
			return b.cat
		}
		if lookup_hidden_row_binding(c, e.name) {
			c_error_span_parts(c, .Scope, e.span, "row variable out of scope",
				"row variable '", e.name, "' is out of scope here (in group/limit/offset bodies, reference the group's 'into <rows>' sequence or rows[*])")
		} else {
			c_error_span_parts(c, .Scope, e.span, "unknown identifier", "unknown identifier '", e.name, "'")
		}
		e.cat = .Value
		return .Value

	case .Call:
		return check_call(c, e)

	case .Member, .Opt_Member:
		base_cat := check_expr(c, e.base)
		if sq_is_host_ident(e.base, .Args) {
			c.prog.referenced_args = record_referenced(c, &c.referenced_args, e.name)
			c.args_static_uses += 1
		} else if sq_is_host_ident(e.base, .Sources) {
			src_span := Span{file_id = e.span.file_id, lo = e.base.span.lo, hi = e.span.hi}
			record_referenced_source(c, e.name, src_span)
			c.sources_static_uses += 1
		}
		check_field(c, e.base, e.name, e.offset + (1 if e.kind == .Member else 2))
		e.cat = .Sequence if base_cat == .Sequence else .Value
		return e.cat

	case .Fact, .Attr:
		c.prog.uses_facts = true
		base_cat := check_expr(c, e.base)
		e.cat = .Sequence if base_cat == .Sequence else .Value
		return e.cat

	case .Index, .Opt_Index:
		base_cat := check_expr(c, e.base)
		check_value_expr(c, e.lo)
		if sq_is_host_ident(e.base, .Args) && e.lo != nil && e.lo.kind == .String {
			c.prog.referenced_args = record_referenced(c, &c.referenced_args, e.lo.text)
			c.args_static_uses += 1
		} else if sq_is_host_ident(e.base, .Sources) && e.lo != nil && e.lo.kind == .String {
			src_span := Span{file_id = e.span.file_id, lo = e.base.span.lo, hi = e.span.hi}
			record_referenced_source(c, e.lo.text, src_span)
			c.sources_static_uses += 1
		}
		if e.lo != nil && e.lo.kind == .String { check_field(c, e.base, e.lo.text, e.lo.offset) }
		e.cat = .Sequence if base_cat == .Sequence else .Value
		return e.cat

	case .Slice, .Opt_Slice:
		base_cat := check_expr(c, e.base)
		if e.lo != nil { check_value_expr(c, e.lo) }
		if e.hi != nil { check_value_expr(c, e.hi) }
		e.cat = .Sequence if base_cat == .Sequence else .Value
		return e.cat

	case .Projection:
		check_expr(c, e.base)
		e.cat = .Sequence
		return .Sequence

	case .Unary:
		check_value_expr(c, e.a)
		e.cat = .Value
		return .Value

	case .Binary:
		#partial switch e.op {
		case .Eq, .Ne, .Same, .Is:
			c.prog.uses_facts = true
		}
		check_value_expr(c, e.a)
		check_value_expr(c, e.b)
		e.cat = .Value
		return .Value

	case .With:
		c.prog.uses_facts = true
		check_value_expr(c, e.base)
		for entry in e.with_entries { check_value_expr(c, entry.value) }
		e.cat = .Value
		return .Value

	case .If:
		check_value_expr(c, e.cond)
		check_value_expr(c, e.then_expr)
		if e.has_else && e.else_expr != nil { check_value_expr(c, e.else_expr) }
		e.cat = .Value
		return .Value

	case .Match:
		check_match(c, e)
		e.cat = .Value
		return .Value

	case .For:
		check_for_block(c, e.for_block)
		e.cat = e.for_block.cat if e.for_block != nil else .Value
		return e.cat

	case .Group:
		check_group_block(c, e.group_block)
		e.cat = e.group_block.cat if e.group_block != nil else .Value
		return e.cat
	}
	e.cat = .Value
	return .Value
}

@(private)
check_call :: proc(c: ^Checker, e: ^Expr) -> Category {
	if b, ok := lookup_binding(c, e.call_name); ok {
		if b.kind == .Def {
			e.call_is_builtin = false
			cat0 := Category.Value
			if len(e.args) > 0 {
				cat0 = check_expr(c, e.args[0])
			}
			def_idx := b.def_val_index
			if def_idx < 0 || (len(e.args) > 0 && cat0 == .Sequence && b.def_seq_index >= 0) {
				def_idx = b.def_seq_index
			}
			e.call_def = def_idx
			if def_idx >= 0 && def_idx < len(c.defs) {
				def := c.defs[def_idx]
				params := c.def_decls[def_idx].params
				if len(e.args) != len(params) {
					buf: [64]u8
					want_s := fmt.bprintf(buf[:], "%d argument%s, got %d", len(params), "" if len(params) == 1 else "s", len(e.args))
					if _, is_b := builtin_lookup(e.call_name); is_b {
						c_error_span_parts(c, .Type, e.span, "wrong number of arguments", "function '", e.call_name, "' expects ", want_s, " (note: user def shadows builtin '", e.call_name, "')")
					} else {
						c_error_span_parts(c, .Type, e.span, "wrong number of arguments", "function '", e.call_name, "' expects ", want_s)
					}
				}
				map_idx := -1
				multi_seq := false
				for arg, i in e.args {
					cat := cat0 if i == 0 else check_expr(c, arg)
					if i >= len(params) {
						require_value(c, arg)
						continue
					}
					if params[i].is_seq {
						if cat != .Sequence && expr_is_non_array_literal(arg) {
							c_error_parts(c, .Type, arg.offset, "single value passed to sequence parameter",
								"single value passed to sequence ", params[i].label, " (pass a sequence or an array)")
						}
						continue
					}
					if cat == .Sequence {
						if map_idx < 0 {
							map_idx = i
						} else if !multi_seq {
							multi_seq = true
							c_error(c, .Type, arg.offset, "cannot map a call over more than one sequence argument; use zip() or a for block")
						}
					}
				}
				e.map_arg_idx = map_idx
				e.cat = .Sequence if map_idx >= 0 else def.return_cat
			} else {
				for i in 1 ..< len(e.args) { check_value_expr(c, e.args[i]) }
				e.cat = .Value
			}
			return e.cat
		}
		c_error_span_parts(c, .Scope, e.span, "variable is not a function", "'", e.call_name, "' is a variable, not a function")
		for arg in e.args { check_value_expr(c, arg) }
		e.cat = .Value
		return .Value
	}
	if c.cur_def_name != "" && e.call_name == c.cur_def_name {
		if _, is_b := builtin_lookup(e.call_name); is_b {
			c_error_span_parts(c, .Scope, e.span, "def functions are non-recursive",
				"def functions are non-recursive ('", e.call_name, "' cannot call itself; to call the shadowed builtin, rename this def)")
		} else {
			c_error_span_parts(c, .Scope, e.span, "def functions are non-recursive",
				"def functions are non-recursive ('", e.call_name, "' cannot call itself)")
		}
		for arg in e.args { check_value_expr(c, arg) }
		e.cat = .Value
		return .Value
	}
	if id, ok := builtin_lookup(e.call_name); ok {
		e.call_is_builtin = true
		e.call_builtin = id
		meta := builtin_meta(id)
		if .Needs_Facts in meta.flags { c.prog.uses_facts = true }
		#partial switch id {
		case .Loc, .Facts, .Search, .Raw:
			c.prog.uses_provenance = true
		}
		if len(e.args) < int(meta.min_args) || (meta.max_args != BUILTIN_VARIADIC && len(e.args) > int(meta.max_args)) {
			buf: [96]u8
			want_s: string
			if meta.max_args == BUILTIN_VARIADIC {
				want_s = fmt.bprintf(buf[:], "at least %d argument%s, got %d", meta.min_args, "" if meta.min_args == 1 else "s", len(e.args))
			} else if meta.min_args == meta.max_args {
				want_s = fmt.bprintf(buf[:], "%d argument%s, got %d", meta.min_args, "" if meta.min_args == 1 else "s", len(e.args))
			} else {
				want_s = fmt.bprintf(buf[:], "%d to %d arguments, got %d", meta.min_args, meta.max_args, len(e.args))
			}
			c_error_span_parts(c, .Type, e.span, "wrong number of arguments", "function '", e.call_name, "' expects ", want_s)
		}
		map_idx := -1
		multi_seq := false
		for arg, i in e.args {
			cat := check_expr(c, arg)
			if !builtin_arg_accepts_seq(meta, i) && cat == .Sequence {
				if map_idx < 0 {
					map_idx = i
				} else if !multi_seq {
					multi_seq = true
					c_error(c, .Type, arg.offset, "cannot map a call over more than one sequence argument; use zip() or a for block")
				}
			}
		}
		e.map_arg_idx = map_idx
		e.cat = .Sequence if map_idx >= 0 else meta.result
		return e.cat
	}
	c_error_span_parts(c, .Scope, e.span, "unknown function", "unknown function '", e.call_name, "'")
	for arg in e.args { check_value_expr(c, arg) }
	e.cat = .Value
	return .Value
}

@(private = "file")
pattern_is_irrefutable :: proc(pat: ^Pattern) -> bool {
	if pat == nil { return false }
	#partial switch pat.kind {
	case .Wildcard, .Bind:
		return true
	case .Or:
		for alt in pat.alts {
			if pattern_is_irrefutable(alt) { return true }
		}
	}
	return false
}

@(private = "file")
pattern_note_bool_cover :: proc(pat: ^Pattern, has_true, has_false, has_null: ^bool) {
	if pat == nil { return }
	#partial switch pat.kind {
	case .Bool:
		if pat.bool_val { has_true^ = true } else { has_false^ = true }
	case .Null:
		has_null^ = true
	case .Or:
		for alt in pat.alts {
			pattern_note_bool_cover(alt, has_true, has_false, has_null)
		}
	}
}

@(private)
check_match :: proc(c: ^Checker, e: ^Expr) {
	check_value_expr(c, e.subject)
	has_catchall, has_true, has_false, has_null := false, false, false, false
	for &arm in e.arms {
		if arm.pattern != nil && arm.pattern.kind == .Bind && c.shadow_policy != .Disabled && !c.suppress_shadow_warn {
			if outer_b, ok := lookup_binding(c, arm.pattern.name); ok && outer_b.is_pattern_val {
				msg, merr := strings.concatenate({
					"match arm pattern '", arm.pattern.name,
					"' binds a new variable rather than matching pattern '", arm.pattern.name,
					"' (use 'if matches(x, ", arm.pattern.name, ")' or inline the pattern literal)",
				}, c.alloc)
				if merr != nil || len(msg) == 0 {
					msg = "match arm pattern binds a new variable rather than matching outer pattern"
				}
				c_warn(c, arm.pattern.offset, msg, arm.pattern.span)
			}
		}
		if !arm.has_guard {
			if pattern_is_irrefutable(arm.pattern) {
				has_catchall = true
			} else {
				pattern_note_bool_cover(arm.pattern, &has_true, &has_false, &has_null)
			}
		}
		old := c.cur_scope
		push_scope(c, .Block, old)
		bind_pattern(c, arm.pattern)
		type_pattern(c, arm.pattern, static_type(c, e.subject))
		if arm.has_guard && arm.guard != nil { check_value_expr(c, arm.guard) }
		check_value_expr(c, arm.body)
		arm.body_type = static_type(c, arm.body)
		c.cur_scope = old
	}
	if !has_catchall {
		subj_t := static_type(c, e.subject)
		exhaustive_bool := subj_t != nil && subj_t.kind == .Bool && has_true && has_false && (!subj_t.nullable || has_null)
		if !exhaustive_bool {
			c_warn(c, e.offset, "non-exhaustive match expression (no matching arm returns absent)", e.span)
		}
	}
}

// ---------------------------------------------------------------------------
// Scope blocks
// ---------------------------------------------------------------------------

@(private = "file")
check_let_binding :: proc(
	c: ^Checker,
	name: string,
	pattern: ^Pattern,
	expr: ^Expr,
	has_type: bool,
	type_expr: ^Type_Expr,
	offset: int,
	slot_out: ^int,
	is_row: bool,
) {
	cat := check_expr(c, expr)
	st := type_expr if has_type else static_type(c, expr)
	if pattern != nil && pattern.kind != .Bind {
		if cat == .Sequence {
			c_error(c, .Type, expr.offset, "cannot destructure a sequence in let (collect with [...] first)")
		}
		if has_type {
			check_type_ref(c, type_expr)
		}
		bind_pattern(c, pattern, is_row = is_row)
		type_pattern(c, pattern, st)
		slot_out^ = -1
		return
	}
	if has_type {
		check_type_ref(c, type_expr)
		require_value(c, expr)
		cat = .Value
	}
	re_pat := expr_regex_pattern(c, expr)
	is_pat_val := expr_is_pattern_val(c, expr)
	bind_off := pattern.offset if pattern != nil else offset
	if slot, ok := add_binding(c, name, .Var, cat, bind_off, is_row = is_row, regex_pattern = re_pat, is_pattern_val = is_pat_val, stype = st); ok {
		slot_out^ = slot
		if pattern != nil { pattern.slot = slot }
	}
}

@(private)
check_flow_clauses :: proc(
	c: ^Checker,
	clauses: []Clause,
	outer_scope: int,
	block_scope: int,
	is_for: bool,
	fb: ^For_Block = nil,
) -> (all_where_let: bool) {
	all_where_let = true
	seen_order := false
	seen_limit := false
	seen_offset := false
	for &cl, ci in clauses {
		switch cl.kind {
		case .Let:
			check_let_binding(c, cl.name, cl.pattern, cl.expr, cl.has_type, cl.type_expr, cl.offset, &cl.slot, is_row = is_for)
			if seen_order || seen_limit || seen_offset {
				c_error(c, .Syntax, cl.offset, "let clause must precede order/limit/offset")
			}
		case .Where:
			check_value_expr(c, cl.expr)
			if seen_order || seen_limit || seen_offset {
				c_error(c, .Syntax, cl.offset, "where clause must precede order/limit/offset")
			}
		case .Join:
			all_where_let = false
			if !is_for {
				c_error(c, .Syntax, cl.offset, "joins are not allowed in group blocks")
				continue
			}
			if fb != nil { fb.has_join = true }
			check_expr(c, cl.expr)
			bind_pattern(c, cl.pattern, true)
			type_pattern(c, cl.pattern, elem_type(c, cl.expr))
			check_value_expr(c, cl.on)
			if seen_order || seen_limit || seen_offset {
				c_error(c, .Syntax, cl.offset, "join clause must precede order/limit/offset")
			}
		case .Order:
			all_where_let = false
			if seen_order {
				c_error(c, .Syntax, cl.offset, "duplicate order by clause")
			}
			if seen_limit || seen_offset {
				c_error(c, .Syntax, cl.offset, "order by clause must precede limit/offset")
			}
			if !seen_order && fb != nil { fb.order_idx = ci }
			seen_order = true
			for item in cl.order_items { check_value_expr(c, item.expr) }
		case .Limit, .Offset:
			all_where_let = false
			if cl.kind == .Limit {
				if seen_limit { c_error(c, .Syntax, cl.offset, "duplicate limit clause") }
				if seen_offset { c_error(c, .Syntax, cl.offset, "limit must precede offset") }
				if !seen_limit && fb != nil { fb.limit_expr = cl.expr }
				seen_limit = true
			} else {
				if seen_offset { c_error(c, .Syntax, cl.offset, "duplicate offset clause") }
				if !seen_offset && fb != nil { fb.offset_expr = cl.expr }
				seen_offset = true
			}
			c.cur_scope = outer_scope
			old_hide := c.hide_row_below
			if !is_for { c.hide_row_below = len(c.scopes) }
			check_value_expr(c, cl.expr)
			c.hide_row_below = old_hide
			c.cur_scope = block_scope
		}
	}
	return all_where_let
}

@(private)
check_for_block :: proc(c: ^Checker, fb: ^For_Block) {
	if fb == nil { return }
	outer_scope := c.cur_scope
	check_expr(c, fb.source)
	et := elem_type(c, fb.source)

	push_scope(c, .For, outer_scope)
	block_scope := c.cur_scope
	bind_pattern(c, fb.pattern, true)
	type_pattern(c, fb.pattern, et)

	fb.bind_slot = fb.pattern.slot if (fb.pattern != nil && fb.pattern.kind == .Bind && fb.pattern.slot >= 0) else -1
	fb.has_join = false
	fb.order_idx = -1
	fb.limit_expr = nil
	fb.offset_expr = nil
	all_where_let := check_flow_clauses(c, fb.clauses, outer_scope, block_scope, true, fb)

	switch fb.terminal {
	case .Yield:
		check_expr(c, fb.terminal_expr)
		fb.cat = .Sequence
	case .Nested:
		fb.cat = check_expr(c, fb.nested) if fb.nested != nil else .Value
	case .None:
		c_error(c, .Syntax, fb.offset, "for block is missing a terminal yield")
		fb.cat = .Value
	}
	fb.is_simple_filter_map =
		fb.bind_slot >= 0 &&
		!fb.has_join &&
		fb.order_idx < 0 &&
		fb.limit_expr == nil &&
		fb.offset_expr == nil &&
		fb.terminal == .Yield &&
		fb.terminal_expr != nil &&
		fb.terminal_expr.cat != .Sequence &&
		all_where_let
	c.cur_scope = outer_scope
}

@(private)
check_group_block :: proc(c: ^Checker, gb: ^Group_Block) {
	if gb == nil { return }
	outer_scope := c.cur_scope
	et: ^Type_Expr
	if gb.is_nested {
		gb.bind_slot = -1
		check_value_expr(c, gb.element)
		et = static_type(c, gb.element)
	} else {
		check_expr(c, gb.source)
		et = elem_type(c, gb.source)
		push_scope(c, .Group_Key, outer_scope)
		bind_pattern(c, gb.pattern)
		type_pattern(c, gb.pattern, et)
		gb.bind_slot = gb.pattern.slot if (gb.pattern != nil && gb.pattern.kind == .Bind && gb.pattern.slot >= 0) else -1
	}
	key_types := make([]^Type_Expr, len(gb.keys), c.alloc)
	for &key, i in gb.keys {
		check_value_expr(c, key.expr)
		if i < len(key_types) { key_types[i] = static_type(c, key.expr) }
	}
	// Pop the temporary key scope before pushing the group body scope. The body keeps
	// non-row bindings from enclosing scopes but hides enclosing for-row bindings in lookup.
	c.cur_scope = outer_scope
	push_scope(c, .Group_Body, outer_scope)
	body_scope := c.cur_scope

	if gb.into_has_name {
		into_off := gb.into_offset if gb.into_offset > 0 else gb.offset
		if slot, ok := add_binding(c, gb.into_name, .Var, .Sequence, into_off, stype = et); ok {
			gb.into_slot = slot
			if b := bind_find_ptr_in(c, c.cur_scope, gb.into_name); b != nil { b.is_rows = true }
		}
	}
	for &key, i in gb.keys {
		if key.has_name {
			kt := key_types[i] if i < len(key_types) else nil
			if slot, ok := add_binding(c, key.name, .Var, .Value, key.offset, stype = kt); ok {
				key.slot = slot
			}
		}
	}

	_ = check_flow_clauses(c, gb.clauses, outer_scope, body_scope, false)

	#partial switch gb.terminal {
	case .Yield:
		check_expr(c, gb.terminal_expr)
		gb.cat = .Sequence
	case:
		c_error(c, .Syntax, gb.offset, "group block is missing a terminal yield")
		gb.cat = .Value
	}
	c.cur_scope = outer_scope
}

// ---------------------------------------------------------------------------
// Type references, declarations, update/check blocks
// ---------------------------------------------------------------------------

@(private)
shape_ast_find :: proc(c: ^Checker, name: string) -> ^Shape_Decl {
	for ref in c.shape_asts {
		if ref.name == name { return ref.decl }
	}
	return nil
}

@(private)
check_type_ref :: proc(c: ^Checker, te: ^Type_Expr) -> bool {
	_, ok := compile_type_expr(c, te)
	return ok
}

@(private)
check_decl :: proc(c: ^Checker, decl: ^Decl) -> bool {
	switch decl.kind {
	case .Input:
		if c.input_typed {
			c_error(c, .Scope, decl.offset, "input type already declared")
		}
		c.input_typed = true
		check_type_ref(c, decl.type_expr)
		c.prog.input_type = decl.type_expr
		return true
	case .Let:
		check_let_binding(c, decl.name, decl.pattern, decl.expr, decl.has_type, decl.type_expr, decl.offset, &decl.slot, is_row = false)
		return true
	case .Source:
		c.prog.uses_sources = true
		if decl.has_type { check_type_ref(c, decl.type_expr) }
		if decl.source_spec.kind == .Call {
			for arg in decl.source_spec.args { check_value_expr(c, arg) }
		}
		src_off := decl.name_offset if decl.name_offset > 0 else decl.offset
		if slot, ok := add_binding(c, decl.name, .Var, .Value, src_off, stype = decl.type_expr); ok {
			decl.slot = slot
		}
		return true
	case .Shape:
		return compile_shape_decl(c, decl)
	case .Include:
		return true
	case .Def:
		old := c.cur_scope
		push_scope(c, .Def, old)
		nparams := len(decl.params)
		param_ids, err1 := make([]int, nparams, c.alloc)
		param_slots, err2 := make([]int, nparams, c.alloc)
		if (err1 != nil || err2 != nil) && nparams > 0 {
			c_error(c, .Memory, decl.offset, "out of memory")
			c.cur_scope = old
			return false
		}
		for param, i in decl.params {
			if param.type_expr != nil { check_type_ref(c, param.type_expr) }
			pid := c.next_param_id
			c.next_param_id += 1
			param_ids[i] = pid
			pcat := Category.Sequence if param.is_seq else Category.Value
			pstype := nil if param.is_seq else param.type_expr
			slot, ok := add_binding(c, param.name, .Param, pcat, param.offset, param_id = pid, stype = pstype)
			param_slots[i] = slot if ok else -1
		}
		if decl.has_type { check_type_ref(c, decl.type_expr) }
		prev_def_name := c.cur_def_name
		c.cur_def_name = decl.name
		body_cat := check_expr(c, decl.expr)
		ret_type := decl.type_expr if decl.has_type else static_type(c, decl.expr)
		c.cur_def_name = prev_def_name
		c.cur_scope = old
		def_index := len(c.defs)
		if _, derr := append(&c.defs, Def_Info{
			param_ids   = param_ids,
			param_slots = param_slots,
			return_cat  = body_cat,
			return_type = ret_type,
		}); derr != nil {
			c_error(c, .Memory, decl.offset, "out of memory")
			return false
		}
		decl.param_ids = param_ids
		decl.param_slots = param_slots
		decl.def_index = def_index
		if c.def_decls.allocator.procedure == nil {
			c.def_decls.allocator = c.alloc
		}
		if _, derr := append(&c.def_decls, decl); derr != nil {
			c_error(c, .Memory, decl.offset, "out of memory")
			return false
		}
		c.prog.defs = c.def_decls[:]
		// The first parameter's kind picks the overload: a Sequence argument resolves to the `seq` one.
		takes_seq := len(decl.params) > 0 && decl.params[0].is_seq
		if existing := bind_find_ptr_in(c, c.cur_scope, decl.name); existing != nil {
			index := &existing.def_seq_index if takes_seq else &existing.def_val_index
			if existing.kind != .Def {
				c_error_parts(c, .Scope, decl.offset, "duplicate binding", "duplicate binding '", decl.name, "'")
			} else if index^ >= 0 {
				c_error_parts(c, .Scope, decl.offset, "duplicate overload", "duplicate ",
					"sequence" if takes_seq else "value", " overload for '", decl.name, "' (the first parameters of two overloads must differ in 'seq')")
			} else {
				index^ = def_index
				decl.slot = existing.slot
			}
		} else {
			dvi := -1 if takes_seq else def_index
			dsi := def_index if takes_seq else -1
			def_off := decl.name_offset if decl.name_offset > 0 else decl.offset
			if slot, ok := add_binding(c, decl.name, .Def, body_cat, def_off, def_val_index = dvi, def_seq_index = dsi); ok {
				decl.slot = slot
			}
		}
		return true
	}
	return true
}

@(private)
check_lvalue :: proc(c: ^Checker, lv: ^LValue) -> bool {
	if lv == nil { return false }
	if c.depth >= c.max_depth {
		c_error(c, .Depth, lv.offset, "lvalue nesting too deep")
		return false
	}
	c.depth += 1
	defer c.depth -= 1
	switch lv.kind {
	case .Root:
		if host, _, ok := host_lookup(lv.name); ok {
			lv.is_builtin = true
			lv.host = host
			lv.slot = -1
			if host == .Args { c.prog.uses_args = true; c.args_uses += 1 }
			if host == .Sources { c.prog.uses_sources = true; c.sources_uses += 1 }
			return true
		}
		if b, ok := lookup_binding(c, lv.name); ok {
			if b.kind == .Def {
				c_error_parts(c, .Scope, lv.offset, "function used as lvalue", "function '", lv.name, "' cannot be an lvalue")
				return false
			}
			lv.is_builtin = false
			lv.slot = b.slot
			return true
		}
		c_error_parts(c, .Scope, lv.offset, "unknown identifier", "unknown lvalue '", lv.name, "'")
		return false
	case .Member, .Fact, .Attr:
		return check_lvalue(c, lv.base)
	case .Index:
		ok := check_lvalue(c, lv.base)
		check_value_expr(c, lv.index)
		return ok
	}
	return true
}

@(private)
check_change :: proc(c: ^Checker, ch: ^Change) {
	ok := check_lvalue(c, ch.lvalue)
	if !ok && ch.lvalue == nil { return }
	is_root := ch.lvalue != nil && ch.lvalue.kind == .Root && ch.lvalue.is_builtin
	switch ch.kind {
	case .Set, .Insert, .Append, .Prepend, .Merge:
		if is_root && ch.kind != .Merge {
			msg: string
			#partial switch ch.kind {
			case .Set:              msg = "cannot set the root document; use merge or target a fact/attribute"
			case .Insert:           msg = "cannot insert before/after the root document"
			case .Append, .Prepend: msg = "cannot append/prepend the root document"
			}
			c_error(c, .Scope, ch.offset, msg)
		}
		if ch.kind == .Insert && ch.insert_is_obj && ch.insert_key_expr != nil {
			check_value_expr(c, ch.insert_key_expr)
		}
		check_value_expr(c, ch.value)
	case .Drop:
		if is_root { c_error(c, .Scope, ch.offset, "cannot drop the root document") }
	case .Rename:
		if ch.lvalue == nil || ch.lvalue.kind != .Member {
			c_error(c, .Scope, ch.offset, "rename target must be a member lvalue")
		}
		if ch.new_name == "" {
			c_error(c, .Syntax, ch.offset, "rename requires a new field name")
		}
	case .Move:
		if is_root { c_error(c, .Scope, ch.offset, "cannot move the root document") }
		check_lvalue(c, ch.target)
		if ch.target != nil && ch.target.kind == .Root && ch.target.is_builtin {
			c_error(c, .Scope, ch.offset, "move target cannot be the root document")
		}
	}
}

@(private)
check_stmt_for_head :: proc(c: ^Checker, source: ^Expr, pattern: ^Pattern, clauses: []Clause, invalid_msg: string) -> (outer: int) {
	outer = c.cur_scope
	check_expr(c, source)
	et := elem_type(c, source)
	push_scope(c, .For, outer)
	bind_pattern(c, pattern, true)
	type_pattern(c, pattern, et)
	for &cl in clauses {
		#partial switch cl.kind {
		case .Where:
			check_value_expr(c, cl.expr)
		case .Let:
			check_let_binding(c, cl.name, cl.pattern, cl.expr, cl.has_type, cl.type_expr, cl.offset, &cl.slot, is_row = true)
		case:
			c_error(c, .Syntax, cl.offset, invalid_msg)
		}
	}
	return outer
}

@(private)
check_update_item :: proc(c: ^Checker, item: ^Update_Item) {
	if item == nil { return }
	if c.depth >= c.max_depth {
		c_error(c, .Depth, item.offset, "update block nesting too deep")
		return
	}
	c.depth += 1
	defer c.depth -= 1
	switch item.kind {
	case .Change:
		check_change(c, &item.change)
	case .For:
		outer := check_stmt_for_head(c, item.source, item.pattern, item.clauses, "invalid clause inside update for")
		for &sub in item.items {
			check_update_item(c, &sub)
		}
		c.cur_scope = outer
	}
}

@(private)
check_update_block :: proc(c: ^Checker, ub: ^Update_Block) {
	c.prog.uses_facts = true
	if ub == nil { return }
	for &item in ub.items {
		check_update_item(c, &item)
	}
}

@(private)
check_check_item :: proc(c: ^Checker, item: ^Check_Item) {
	if item == nil { return }
	if c.depth >= c.max_depth {
		c_error(c, .Depth, item.offset, "check block nesting too deep")
		return
	}
	c.depth += 1
	defer c.depth -= 1
	switch item.kind {
	case .Assert, .Warn:
		if item.has_on && item.target != nil { check_value_expr(c, item.target) }
		check_value_expr(c, item.cond)
		if item.has_else && item.message != nil { check_value_expr(c, item.message) }
	case .For:
		if item.is_let {
			if len(item.clauses) > 0 {
				cl := &item.clauses[0]
				is_row := c.scopes[c.cur_scope].kind == .For
				check_let_binding(c, cl.name, cl.pattern, cl.expr, cl.has_type, cl.type_expr, cl.offset, &cl.slot, is_row = is_row)
			}
			return
		}
		outer := check_stmt_for_head(c, item.source, item.pattern, item.clauses, "invalid clause inside check for")
		for &sub in item.items {
			check_check_item(c, &sub)
		}
		c.cur_scope = outer
	}
}

@(private)
check_check_block :: proc(c: ^Checker, cb: ^Check_Block) {
	c.prog.uses_facts = true
	c.prog.uses_provenance = true
	if cb == nil { return }
	outer := c.cur_scope
	push_scope(c, .Block, outer)
	for &item in cb.items {
		check_check_item(c, &item)
	}
	c.cur_scope = outer
}
