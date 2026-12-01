package yaml

import "base:intrinsics"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Shared direct-buffer YAML emitter state and scalar/container/indentation helpers used by `yaml/marshal.odin`
// and `yaml/model.odin`.

@(private)
YAML_LEAF_ROOM :: 64
@(private)
YAML_INLINE_STR_MAX :: 192
@(private)
YAML_FAST_KEY_MAX :: 253
@(private)
YAML_LINE_MAX :: 512
@(private)
YAML_FLOW_SLOP :: 512
@(private)
YAML_BLOCK_SLOP :: 1024

#assert(YAML_FLOW_SLOP <= write.ROOM_MAX)
#assert(YAML_BLOCK_SLOP <= write.ROOM_MAX)
#assert(YAML_FAST_KEY_MAX + 2 <= int(max(u8)))
#assert(2 + (YAML_FAST_KEY_MAX + 2) + 16 + (YAML_INLINE_STR_MAX + 2) + 16 <= YAML_FLOW_SLOP)
#assert(1 + YAML_LINE_MAX + 16 + (YAML_FAST_KEY_MAX + 2) + 16 + (YAML_INLINE_STR_MAX + 2) + 16 <= YAML_BLOCK_SLOP)

@(private)
YAML_NULL_TEXT :: u32le('n') | u32le('u') << 8 | u32le('l') << 16 | u32le('l') << 24
@(private)
YAML_TRUE_TEXT :: u32le('t') | u32le('r') << 8 | u32le('u') << 16 | u32le('e') << 24
@(private)
YAML_FALSE_TEXT :: u64le('f') | u64le('a') << 8 | u64le('l') << 16 | u64le('s') << 24 | u64le('e') << 32
@(private)
YAML_NAN_TEXT :: u32le('.') | u32le('n') << 8 | u32le('a') << 16 | u32le('n') << 24
@(private)
YAML_INF_TEXT :: u32le('.') | u32le('i') << 8 | u32le('n') << 16 | u32le('f') << 24
@(private)
YAML_NINF_TEXT :: u64le('-') | u64le('.') << 8 | u64le('i') << 16 | u64le('n') << 24 | u64le('f') << 32

@(private)
YAML_PENDING_NONE :: u8(0)
@(private)
YAML_PENDING_KEY :: u8(1)
@(private)
YAML_PENDING_DASH :: u8(2)

@(private)
Fast_Yaml :: struct {
	out:          write.Out,
	oom_scratch:  [^]u8,
	indents:      [tape.DEFAULT_DEPTH + 4]int,
	step:         int,
	val_ind:      int,
	key_ind:      int,
	key_lead_cur: int,
	pending:      u8,
	expect_key:   bool,
	ended_nl:     bool,
	held_space:   bool,
	json_dialect: bool,
}

@(private)
fast_yaml_init :: #force_inline proc "contextless" (fy: ^Fast_Yaml, opts: Write_Options) {
	fy.step = int(opts.indent) if opts.indent > 0 else 2
	fy.val_ind = fy.step
	fy.indents[0] = 0
	fy.indents[1] = 0
	fy.json_dialect = write_dialect(opts) == .Json
}

@(private)
yaml_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	intrinsics.unaligned_store((^u32le)(p), YAML_NULL_TEXT)
	return p[4:]
}

@(private)
yaml_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), YAML_TRUE_TEXT)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), YAML_FALSE_TEXT)
	return p[5:]
}

@(private)
yaml_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

@(private)
yaml_put_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> [^]u8 #no_bounds_check {
	return p[spell.put_u64(p, v):]
}

// Inline single-pass emitter for short ASCII single-line YAML strings (`<= YAML_INLINE_STR_MAX` B, no `'`).
// Matches `shape_of` identically for both values and keys in `FLOW` or block mode.
@(private)
yaml_put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string, $FLOW: bool) -> int #no_bounds_check {
	n := len(s)
	if n == 0 {
		p[0], p[1] = '"', '"'
		return 2
	}
	if n > YAML_INLINE_STR_MAX {
		return 0
	}
	d := raw_data(s)
	all_safe := true
	has_sq := false
	for i in 0 ..< n {
		c := d[i]
		if c < 0x20 || c >= 0x7f {
			return 0
		}
		if !SAFE_PLAIN[c] {
			all_safe = false
			if c == '\'' {
				has_sq = true
			}
		}
	}
	c0 := d[0]
	lead_ok := (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || (c0 >= '0' && c0 <= '9') || c0 == '_' || c0 == '/'
	if all_safe && lead_ok && d[n - 1] != ' ' {
		if !reads_as_other(s) {
			intrinsics.mem_copy_non_overlapping(p, d, n)
			return n
		}
	} else if plain_fits(s, FLOW) && !reads_as_other(s) {
		intrinsics.mem_copy_non_overlapping(p, d, n)
		return n
	}
	if !has_sq {
		p[0] = '\''
		intrinsics.mem_copy_non_overlapping(p[1:], d, n)
		p[n + 1] = '\''
		return n + 2
	}
	return 0
}

@(private)
yaml_open_flow :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	if is_obj {
		if empty {
			p[0], p[1] = '{', '}'
			return p[2:], 0
		}
		return p, '{'
	}
	if empty {
		p[0], p[1] = '[', ']'
		return p[2:], 0
	}
	p[0] = '['
	return p[1:], 0
}

@(private)
yaml_open_block :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	if empty {
		if is_obj {
			p[0], p[1] = '{', '}'
		} else {
			p[0], p[1] = '[', ']'
		}
		return p[2:], 0
	}
	return p, '{' if is_obj else 0
}

@(private)
fast_close_flow :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	buf, p, limit := buf, p, limit
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_grow_flow(fy, buf, p, slop, slop)
	}
	if is_obj {
		if aux == '{' {
			p[0], p[1] = '{', '}'
			return buf, p[2:], limit
		}
		p[0] = '}'
		return buf, p[1:], limit
	}
	p[0] = ']'
	return buf, p[1:], limit
}

@(private)
fast_close_block :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	buf, p, limit := buf, p, limit
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_grow_block(fy, buf, p, slop, slop)
	}
	fy.pending = YAML_PENDING_NONE
	fy.held_space = false
	if is_obj {
		if aux == '{' {
			p[0], p[1] = '{', '}'
			fy.ended_nl = false
			return buf, p[2:], limit
		}
		return buf, p, limit
	}
	if aux == 0 {
		p[0], p[1] = '[', ']'
		fy.ended_nl = false
		return buf, p[2:], limit
	}
	return buf, p, limit
}

@(private)
fast_put_flow_sep :: #force_inline proc "contextless" (buf, p, limit: [^]u8, aux: ^u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	p := p
	if aux^ != 0 {
		p[0], p[1] = ',', ' '
		p = p[2:]
	} else {
		aux^ = 1
	}
	return buf, p, limit, false
}

@(private)
fast_put_flow_key_lead :: #force_inline proc "contextless" (buf, p, limit: [^]u8, aux: ^u32) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	p := p
	if aux^ == '{' {
		p[0] = '{'
		aux^ = ','
		return buf, p[1:], limit
	}
	p[0], p[1] = ',', ' '
	return buf, p[2:], limit
}

@(private)
fast_put_spaces :: #force_inline proc "contextless" (p: [^]u8, n: int) -> [^]u8 #no_bounds_check {
	if n <= 0 {
		return p
	}
	SPACES :: u64(0x2020_2020_2020_2020)
	intrinsics.unaligned_store((^u64)(p), SPACES)
	if n > 8 {
		for k := 8; k < n; k += 8 {
			intrinsics.unaligned_store((^u64)(p[k:]), SPACES)
		}
	}
	return p[n:]
}

@(private)
fast_put_block_prefix :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, first: bool, ind, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	if first {
		pend := fy.pending
		fy.held_space = false
		if pend == YAML_PENDING_DASH {
			return buf, p, limit, false
		}
		if pend == YAML_PENDING_KEY {
			if uintptr(p) > uintptr(buf) {
				p[-1] = '\n'
			}
		}
		if intrinsics.expect(ind > YAML_LINE_MAX, false) {
			nb, np, nl := fast_put_spaces_long(fy, buf, p, ind, slop)
			return nb, np, nl, true
		}
		return buf, fast_put_spaces(p, ind), limit, false
	}
	if fy.ended_nl {
		fy.ended_nl = false
	} else {
		p[0] = '\n'
		p = p[1:]
	}
	if intrinsics.expect(ind > YAML_LINE_MAX, false) {
		nb, np, nl := fast_put_spaces_long(fy, buf, p, ind, slop)
		return nb, np, nl, true
	}
	return buf, fast_put_spaces(p, ind), limit, false
}

@(private)
fast_put_block_sep :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	first := aux^ == 0
	aux^ = 1
	ind := fy.indents[depth]
	child_ind := ind + 2
	fy.indents[depth + 1] = child_ind
	fy.val_ind = child_ind
	nb, np, nl, grew := fast_put_block_prefix(fy, buf, p, limit, first, ind, slop)
	fy.pending = YAML_PENDING_DASH
	np[0], np[1] = '-', ' '
	return nb, np[2:], nl, grew
}

@(private)
fast_put_block_key_lead :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	first := aux^ == '{'
	aux^ = ','
	ind := fy.indents[depth]
	child_ind := ind + fy.step
	fy.indents[depth + 1] = child_ind
	fy.val_ind = child_ind
	fy.key_ind = ind
	nb, np, nl, grew := fast_put_block_prefix(fy, buf, p, limit, first, ind, slop)
	fy.pending = YAML_PENDING_KEY
	return nb, np, nl, grew
}

@(private)
fast_put_member_key :: #force_inline proc(
	fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, slop: int,
	$PRETTY, $ASCII: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	when PRETTY {
		buf, p, limit, _ = fast_put_block_key_lead(fy, buf, p, limit, aux, depth, slop)
	} else {
		buf, p, limit = fast_put_flow_key_lead(buf, p, limit, aux)
	}
	if wrote := yaml_put_string_inline(p, name, !PRETTY); wrote > 0 {
		p = p[wrote:]
		p[0], p[1] = ':', ' '
		return buf, p[2:], limit, true
	}
	return fast_put_member_key_slow(fy, buf, p, limit, name, slop, PRETTY, ASCII)
}

@(private, cold)
fast_put_member_key_slow :: #force_no_inline proc(
	fy: ^Fast_Yaml, buf, p, limit: [^]u8, name: string, slop: int,
	$PRETTY, $ASCII: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	explicit := len(name) > KEY_MAX
	shape, valid := shape_of(name, Place{flow = !PRETTY, key = true, ascii = ASCII})
	if !valid {
		return fast_resync_fail(fy)
	}
	if explicit {
		put_str(&fy.out, "? ")
		if shape == .Plain {
			shape = .Single
		}
	}
	put_scalar(&fy.out, name, shape, ASCII)
	if explicit {
		when PRETTY {
			write.put_byte(&fy.out, '\n')
			put_run(&fy.out, fy.key_ind, ' ')
			put_str(&fy.out, ": ")
		} else {
			put_str(&fy.out, " : ")
		}
	} else {
		put_str(&fy.out, ": ")
	}
	return fast_resync_room(fy, slop, true)
}

@(private)
fast_put_string_sync :: #force_no_inline proc(
	fy: ^Fast_Yaml, buf, p, limit: [^]u8, s: string, slop: int,
	$PRETTY, $ASCII: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	cur := int(intrinsics.ptr_sub(p, buf))
	is_key := fy.expect_key && cur == fy.key_lead_cur
	fy.expect_key = false
	fy.out.cursor = cur
	if is_key {
		explicit := len(s) > KEY_MAX
		shape, valid := shape_of(s, Place{flow = !PRETTY, key = true, ascii = ASCII})
		if !valid {
			return fast_resync_fail(fy)
		}
		if explicit {
			put_str(&fy.out, "? ")
			if shape == .Plain {
				shape = .Single
			}
		}
		put_scalar(&fy.out, s, shape, ASCII)
		if explicit {
			when PRETTY {
				write.put_byte(&fy.out, '\n')
				put_run(&fy.out, fy.key_ind, ' ')
			} else {
				write.put_byte(&fy.out, ' ')
			}
		}
		return fast_resync_room(fy, slop, true)
	}
	fy.held_space = false
	shape, valid := shape_of(s, Place{flow = !PRETTY, key = false, block = PRETTY, ascii = ASCII})
	if !valid {
		return fast_resync_fail(fy)
	}
	when PRETTY {
		if shape == .Literal || shape == .Folded {
			put_block(&fy.out, s, shape, fy.val_ind if fy.val_ind > 0 else fy.step)
			fy.ended_nl = true
			return fast_resync_room(fy, slop, true)
		}
	}
	put_scalar(&fy.out, s, shape, ASCII)
	return fast_resync_room(fy, slop, true)
}

@(private)
fast_buf_state :: #force_inline proc "contextless" (fy: ^Fast_Yaml, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &fy.out
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

@(private)
fast_sync_cursor :: #force_inline proc "contextless" (fy: ^Fast_Yaml, buf, p: [^]u8) {
	fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
}

@(private)
fast_has_err :: #force_inline proc "contextless" (fy: ^Fast_Yaml) -> bool {
	return fy.out.err != nil
}

@(private, cold)
fast_grow_flow :: #force_no_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&fy.out, need)
	out := &fy.out
	if intrinsics.expect(q == nil, false) {
		s := fy.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private, cold)
fast_grow_block :: #force_no_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	cur := int(intrinsics.ptr_sub(p, buf))
	hold := fy.pending == YAML_PENDING_KEY && (fy.held_space || (cur >= 2 && buf[cur - 2] == ':' && buf[cur - 1] == ' '))
	if hold {
		cur -= 1
	}
	fy.out.cursor = cur
	q := write.room(&fy.out, max(need, slop) + 1)
	out := &fy.out
	if intrinsics.expect(q == nil, false) {
		s := fy.oom_scratch
		return s, s, s
	}
	if hold {
		q[0] = ' '
		q = q[1:]
		out.cursor += 1
		fy.held_space = true
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private, cold)
fast_put_spaces_long :: #force_no_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, n, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	put_run(&fy.out, n, ' ')
	q := write.room(&fy.out, slop)
	out := &fy.out
	if intrinsics.expect(q == nil, false) {
		s := fy.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private, require_results)
fast_resync_fail :: #force_inline proc "contextless" (fy: ^Fast_Yaml) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fy.out
	if intrinsics.expect(out.buf == nil, false) {
		sc := fy.oom_scratch
		return sc, sc, sc, false
	}
	return out.buf, out.buf[out.cursor:], out.buf, false
}

@(private, require_results)
fast_resync_room :: #force_inline proc(fy: ^Fast_Yaml, slop: int, check_room: bool) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fy.out
	if check_room && out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.buf == nil, false) {
			sc := fy.oom_scratch
			return sc, sc, sc, true
		}
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}
