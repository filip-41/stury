package yaml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// YAML 1.2 Parser state, stack management, and UTF-8/character stepping helpers.

@(private)
Token_Sink :: proc "contextless" (data: rawptr, t: tape.Token) -> bool

@(private)
Comment :: struct {
	lo:  u64,
	n:   u32,
	col: u32,
}

@(private)
Anchor :: struct {
	name_lo:   u64,
	name_n:    u32,
	lo:        u64,
	size:      u64,
	base:      u64,
	tok_base:  u64,
	log_lo:    int,
	log_hi:    int,
	rel_depth: u32,
	open:      bool,
}

@(private)
Open_Anchor :: struct {
	anchor: int,
	depth:  u32,
	peak:   u32,
}

@(private)
Tag_Handle :: struct {
	handle, prefix: string,
}

@(private)
Line_Kind :: enum u8 {
	Content,
	Marker,
	Eof,
}

@(private)
Line :: struct {
	pos:  u64,
	ind:  int,
	kind: Line_Kind,
	tab:  bool,
}

@(private)
Parser_Cfg :: struct {
	src:                []u8,
	lo:                 u64,
	depth:              u32,
	expansion:          u64,
	mem_limit:          u64,
	seed:               u64,
	scratch:            runtime.Allocator,
	sink:               Token_Sink,
	sink_data:          rawptr,
	inline_blocks:      [^]Block,
	inline_flows:       [^]Flow,
	dialect:            tape.Yaml_Dialect,
	merge_keys:         bool,
	allow_complex_keys: bool,
	needs_log:          bool,
	resolve_scalars:    bool,
}

@(private)
Parser :: struct {
	src:                []u8,
	pos:                u64,
	ls:                 u64,
	start:              u64,
	expanded:           u64,
	tok_count:          u64,
	limit:              u64,
	mem_limit:          u64,
	last_end:           u64,
	root_close:         u64,
	open_roots:         u64,
	flow_key_lo:        u64,
	flow_key_ls:        u64,
	fail:               hook.Walk_Result,
	sink:               Token_Sink,
	sink_data:          rawptr,
	scratch:            runtime.Allocator,
	stage:              [dynamic]tape.Token,
	pending:            [dynamic]Comment,
	anchors:            [dynamic]Anchor,
	names:              map[string]int,
	log:                [dynamic]tape.Token,
	open:               [dynamic]Open_Anchor,
	handles:            [dynamic]Tag_Handle,
	merges:             [dynamic]tape.Token,
	merge_runs:         [dynamic]Merge_Run,
	blocks:             [^]Block,
	flows:              [^]Flow,
	keys:               Key_Table,
	nl:                 Line,
	tag:                Prop,
	masks:              Masks,
	pend_anch:          int,
	indexed:            int,
	blocks_n:           int,
	blocks_held:        int,
	flows_n:            int,
	flows_held:         int,
	hold_open_n:        int,
	hold_anch_lo:       int,
	hold_log_lo:        int,
	flow_n:             int,
	depth:              u32,
	max_depth:          u32,
	tdepth:             u32,
	hold_depth:         u32,
	staging:            bool,
	saw_node:           bool,
	nl_valid:           bool,
	has_yaml:           bool,
	sep_tab:            bool,
	directives:         bool,
	replaying:          bool,
	needs_log:          bool,
	resolve_scalars:    bool,
	skip_mode:          u8, // 0 normal, 1 skip next value scalar, 2 muted inside skipped container / .Rest
	emit_slow:          bool, // true when merge_keys || replaying || tag.n != 0 || pend_anch >= 0 || len(open) > 0
	dialect:            tape.Yaml_Dialect,
	merge_keys:         bool,
	allow_complex_keys: bool,
	holding:            bool,
	next:               Next,
	flow_step:          Flow_Step,
	flow_then:          Flow_Then,
	stage_alias:        bool,
}

// Default cap on YAML alias expansion when `Budget.expansion == 0`, preventing comment-padded
// inputs from scaling default alias expansion into multi-gigabyte RSS.
@(private)
YAML_DEFAULT_MAX_EXPANSION :: u64(16 << 20)

@(private)
yaml_default_expansion :: #force_inline proc "contextless" (n: u64) -> u64 {
	return min(tape.default_expansion(n), YAML_DEFAULT_MAX_EXPANSION)
}

@(private)
INLINE_BLOCKS :: 16
@(private)
INLINE_FLOWS :: 8

@(private = "file")
has_merge_key :: proc "contextless" (src: []u8) -> bool #no_bounds_check {
	for i := 0; i + 1 < len(src); {
		k := kernel.index_byte(src[i:], '<')
		if k < 0 { return false }
		at := i + k
		if at + 1 < len(src) && src[at + 1] == '<' { return true }
		i = at + 1
	}
	return false
}

@(private)
parser_init :: proc(p: ^Parser, cfg: Parser_Cfg) {
	p.src = cfg.src
	p.masks.at = NO_BLOCK
	p.max_depth = cfg.depth if cfg.depth != 0 else tape.DEFAULT_DEPTH
	p.limit = cfg.expansion if cfg.expansion != 0 else yaml_default_expansion(u64(len(cfg.src)))
	p.mem_limit = tape.effective_decomp_limit({memory = cfg.mem_limit})
	p.merge_keys = cfg.merge_keys && has_merge_key(cfg.src[cfg.lo:])
	p.emit_slow = p.merge_keys
	p.allow_complex_keys = cfg.allow_complex_keys
	p.needs_log = cfg.needs_log
	p.resolve_scalars = cfg.resolve_scalars
	p.dialect = cfg.dialect
	p.scratch = cfg.scratch
	p.sink = cfg.sink
	p.sink_data = cfg.sink_data
	p.pend_anch = -1

	p.stage.allocator = cfg.scratch
	p.pending.allocator = cfg.scratch
	p.anchors.allocator = cfg.scratch
	p.names.allocator = cfg.scratch
	p.log.allocator = cfg.scratch
	p.open.allocator = cfg.scratch
	p.handles.allocator = cfg.scratch
	p.merges.allocator = cfg.scratch
	p.merge_runs.allocator = cfg.scratch
	p.blocks = cfg.inline_blocks
	p.blocks_n = 0
	p.blocks_held = INLINE_BLOCKS
	p.flows = cfg.inline_flows
	p.flows_n = 0
	p.flows_held = INLINE_FLOWS
	keys_init(&p.keys, cfg.scratch, cfg.seed)
}

@(private)
parser_destroy :: proc(p: ^Parser) {
	delete(p.stage)
	delete(p.pending)
	delete(p.anchors)
	delete(p.names)
	delete(p.log)
	delete(p.open)
	delete(p.handles)
	hook.free_stack(p.blocks, p.blocks_held, INLINE_BLOCKS, p.scratch)
	hook.free_stack(p.flows, p.flows_held, INLINE_FLOWS, p.scratch)
	keys_destroy(&p.keys)
	delete(p.merge_runs)
	delete(p.merges)
}

@(private)
push_block :: #force_inline proc(p: ^Parser, blk: Block, at_pos: u64) -> bool #no_bounds_check {
	if p.blocks_n == p.blocks_held {
		if err := hook.grow_stack(&p.blocks, &p.blocks_held, INLINE_BLOCKS, p.scratch); err != nil {
			return oom_fault(p, at_pos)
		}
	}
	p.blocks[p.blocks_n] = blk
	p.blocks_n += 1
	return true
}

@(private)
push_flow :: #force_inline proc(p: ^Parser, fl: Flow) -> bool #no_bounds_check {
	if p.flows_n == p.flows_held {
		if err := hook.grow_stack(&p.flows, &p.flows_held, INLINE_FLOWS, p.scratch); err != nil {
			return oom_fault(p, fl.lo)
		}
	}
	p.flows[p.flows_n] = fl
	p.flows_n += 1
	return true
}

@(private)
fault :: #force_inline proc "contextless" (p: ^Parser, offset: u64, kind: tape.Fault_Kind, detail: Detail = .None) -> bool {
	p.fail = hook.walk_result(offset, u8(kind), u8(detail))
	return false
}

@(private)
depth_fault :: #force_inline proc "contextless" (p: ^Parser, offset: u64) -> bool {
	p.fail = hook.walk_result(offset, hook.WALK_TOO_DEEP)
	return false
}

@(private)
oom_fault :: #force_inline proc "contextless" (p: ^Parser, offset: u64) -> bool {
	p.fail = hook.walk_result(offset, hook.WALK_NO_MEMORY)
	return false
}

@(private)
push_comment :: #force_inline proc(p: ^Parser, c: Comment) -> bool {
	if _, err := append(&p.pending, c); err != nil {
		return oom_fault(p, c.lo)
	}
	return true
}

@(private)
is_white :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t'
}

@(private)
is_break :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == '\n' || b == '\r'
}

@(private)
is_flow_indicator :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ',' || b == '[' || b == ']' || b == '{' || b == '}'
}

@(private)
is_word :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= '0' && b <= '9' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b == '-'
}

@(private)
uri_char_step :: proc "contextless" (b: []u8, i: u64) -> (adv: u64, ok: bool) #no_bounds_check {
	if i >= u64(len(b)) {
		return 0, false
	}
	c := b[i]
	if c == '%' {
		if i + 2 >= u64(len(b)) || spell.HEX_NIBBLE[b[i + 1]] | spell.HEX_NIBBLE[b[i + 2]] >= 16 {
			return 0, false
		}
		return 3, true
	}
	if is_word(c) {
		return 1, true
	}
	switch c {
	case '#', ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '_', '.', '!', '~', '*', '\'', '(', ')', '[', ']':
		return 1, true
	}
	return 0, false
}

@(private)
at :: #force_inline proc "contextless" (p: ^Parser, i: u64) -> u8 #no_bounds_check {
	return p.src[i] if i < u64(len(p.src)) else 0
}

@(private)
is_space_at :: #force_inline proc "contextless" (p: ^Parser, i: u64) -> bool #no_bounds_check {
	return i >= u64(len(p.src)) || is_white(p.src[i]) || is_break(p.src[i])
}

@(private)
at_eof :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return p.pos >= u64(len(p.src))
}

@(private)
at_eol :: #force_inline proc "contextless" (p: ^Parser) -> bool #no_bounds_check {
	return p.pos >= u64(len(p.src)) || is_break(p.src[p.pos])
}

@(private)
skip_ws :: #force_inline proc "contextless" (p: ^Parser) #no_bounds_check {
	for p.pos < u64(len(p.src)) && is_white(p.src[p.pos]) {
		p.pos += 1
	}
}

@(private)
consume_break :: #force_inline proc "contextless" (p: ^Parser) #no_bounds_check {
	if p.src[p.pos] == '\r' && p.pos + 1 < u64(len(p.src)) && p.src[p.pos + 1] == '\n' {
		p.pos += 1
	}
	p.pos += 1
	p.ls = p.pos
}

@(private)
break_end :: #force_inline proc "contextless" (p: ^Parser, i: u64) -> u64 #no_bounds_check {
	if i >= u64(len(p.src)) {
		return i
	}
	if p.src[i] == '\n' {
		return i + 1
	}
	if p.src[i] == '\r' {
		return i + 2 if i + 1 < u64(len(p.src)) && p.src[i + 1] == '\n' else i + 1
	}
	return i
}

@(private)
step :: #force_inline proc "contextless" (p: ^Parser, i: u64) -> (next: u64, ok: bool) #no_bounds_check {
	b := p.src[i]
	if b >= 0x20 && b < 0x7f || b == '\t' || b == '\n' || b == '\r' {
		return i + 1, true
	}
	return step_wide(p, i)
}

// Returns whether `cp` is a YAML 1.2 printable non-ASCII code point (or a writable one when `for_write` is true,
// which additionally excludes NEL U+0085, LS U+2028, and PS U+2029 so writers escape them).
@(private)
yaml_printable :: #force_inline proc "contextless" (cp: rune, for_write := false) -> bool {
	if cp < 0xa0 {
		return cp == 0x85 && !for_write || cp >= 0x20 && cp < 0x7f
	}
	if cp == 0xfeff || for_write && (cp == 0x2028 || cp == 0x2029) {
		return false
	}
	return cp <= 0xd7ff || cp >= 0xe000 && cp <= 0xfffd || cp >= 0x10000
}

@(private = "file")
step_wide :: proc "contextless" (p: ^Parser, i: u64) -> (next: u64, ok: bool) #no_bounds_check {
	src := p.src
	b := src[i]
	if b < 0x80 {
		return i, fault(p, i, .Bad_Char, .Control_Char)
	}
	base := raw_data(src)
	q, st := kernel.utf8_step(base[i:], base[len(src):])
	switch st {
	case .Truncated:
		return i, fault(p, i, .Truncated, .Cut_Utf8)
	case .Ill:
		return i, fault(p, i, .Bad_Char, .Invalid_Utf8)
	case .Ok:
	}
	next = u64(intrinsics.ptr_sub(q, base))
	cp: rune
	switch next - i {
	case 2: cp = rune(b & 0x1f) << 6 | rune(src[i + 1] & 0x3f)
	case 3: cp = rune(b & 0x0f) << 12 | rune(src[i + 1] & 0x3f) << 6 | rune(src[i + 2] & 0x3f)
	case 4: cp = rune(b & 0x07) << 18 | rune(src[i + 1] & 0x3f) << 12 | rune(src[i + 2] & 0x3f) << 6 | rune(src[i + 3] & 0x3f)
	}
	if !yaml_printable(cp) {
		return i, fault(p, i, .Bad_Char, .Control_Char)
	}
	return next, true
}

@(private)
col_of :: #force_inline proc "contextless" (ls, i: u64) -> int {
	return int(i - ls)
}

@(private)
indicator_at :: #force_inline proc "contextless" (p: ^Parser, i: u64) -> bool {
	return is_space_at(p, i + 1)
}

@(private)
anchor_name :: #force_inline proc "contextless" (p: ^Parser, a: Anchor) -> string #no_bounds_check {
	return string(p.src[a.name_lo:][:a.name_n])
}

@(private)
complete_anchor :: proc "contextless" (p: ^Parser, i: int) #no_bounds_check {
	a := &p.anchors[i]
	a.open = false
	a.log_hi = len(p.log)
	src_bytes := max(p.pos, a.lo) - a.lo
	tok_bytes := (u64(a.log_hi - a.log_lo) if p.needs_log else (p.tok_count - a.tok_base)) * size_of(tape.Token)
	a.size = max(src_bytes + (p.expanded - a.base), tok_bytes)
}
