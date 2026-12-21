package yaml

import "base:intrinsics"
import "stury:lib/ops/write"

// Direct-buffer YAML emitter state and scalar, container, and indentation helpers.

@(private = "file")
YAML_INLINE_STR_MAX :: 192
@(private)
YAML_FAST_KEY_MAX :: 253
@(private = "file")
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

@(private = "file")
YAML_PENDING_NONE :: u8(0)
@(private = "file")
YAML_PENDING_KEY :: u8(1)
@(private = "file")
YAML_PENDING_DASH :: u8(2)

@(private)
Fast_Yaml :: struct {
	using fast:   write.Fast_Out,
	indents:      [^]int,
	step:         int,
	val_ind:      int,
	key_ind:      int,
	key_lead_cur: int,
	pending:      u8,
	expect_key:   bool,
	ended_nl:     bool,
	held_space:   bool,
	json_dialect: bool,
	ascii:        bool,
}

@(private)
fast_yaml_init :: #force_inline proc "contextless" (fy: ^Fast_Yaml, opts: Write_Options) {
	fy.step = int(opts.indent) if opts.indent > 0 else 2
	fy.val_ind = fy.step
	fy.json_dialect = write_dialect(opts) == .Json
	fy.ascii = opts.ascii
}

// Inline single-pass emitter for short ASCII single-line YAML strings (`<= YAML_INLINE_STR_MAX` B, no `'`).
// Matches `shape_of` for both values and keys in `FLOW` or block mode.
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
	if plainly_safe(s) {
		if !reads_as_other_fast(s) {
			intrinsics.mem_copy_non_overlapping(p, d, n)
			return n
		}
	} else {
		has_sq := false
		for i in 0 ..< n {
			c := d[i]
			if c < 0x20 || c >= 0x7f {
				return 0
			}
			if c == '\'' {
				has_sq = true
			}
		}
		if plain_fits(s, FLOW) && !reads_as_other_fast(s) {
			intrinsics.mem_copy_non_overlapping(p, d, n)
			return n
		}
		if has_sq {
			return 0
		}
	}
	p[0] = '\''
	intrinsics.mem_copy_non_overlapping(p[1:], d, n)
	p[n + 1] = '\''
	return n + 2
}

@(private = "file")
yaml_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj, empty: bool, $FLOW: bool) -> ([^]u8, u32) #no_bounds_check {
	if empty {
		if is_obj {
			p[0], p[1] = '{', '}'
		} else {
			p[0], p[1] = '[', ']'
		}
		return p[2:], 0
	}
	if is_obj {
		return p, '{'
	}
	when FLOW {
		p[0] = '['
		return p[1:], 0
	} else {
		return p, 0
	}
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

@(private = "file")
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

@(private = "file")
fast_put_block_prefix :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, first: bool, ind, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	if first {
		pend := fy.pending
		fy.held_space = false
		if pend == YAML_PENDING_DASH {
			return buf, p, limit, false
		}
		if pend == YAML_PENDING_KEY && uintptr(p) > uintptr(buf) {
			p[-1] = '\n'
		}
	} else if fy.ended_nl {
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
	$PRETTY: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	when PRETTY {
		grew: bool
		buf, p, limit, grew = fast_put_block_key_lead(fy, buf, p, limit, aux, depth, slop)
		if grew && fy.out.err != nil {
			return buf, p, limit, true
		}
	} else {
		buf, p, limit = fast_put_flow_key_lead(buf, p, limit, aux)
	}
	if wrote := yaml_put_string_inline(p, name, !PRETTY); wrote > 0 {
		p = p[wrote:]
		p[0], p[1] = ':', ' '
		return buf, p[2:], limit, true
	}
	return fast_put_key_body(fy, buf, p, limit, name, slop, true, PRETTY)
}

@(private = "file", cold)
fast_put_key_body :: #force_no_inline proc(
	fy: ^Fast_Yaml, buf, p, limit: [^]u8, s: string, slop: int, trailing_colon: bool,
	$PRETTY: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	explicit := len(s) > KEY_MAX
	shape, valid := shape_of(s, Place{flow = !PRETTY, key = true, ascii = fy.ascii})
	if !valid {
		return write.fast_resync_fail(&fy.fast)
	}
	if fy.on_stack {
		if explicit || len(s) > 512 {
			if !write.fast_spill_to_heap(&fy.fast, max(len(s) + fy.key_ind + 64 + slop, write.ROOM_MAX)) {
				sc := fy.oom_scratch
				return sc, sc, sc, true
			}
		} else if !write.fast_ensure_heap(&fy.fast, 6 * len(s) + fy.key_ind + 32 + slop) {
			sc := fy.oom_scratch
			return sc, sc, sc, true
		}
	}
	if explicit {
		put_str(&fy.out, "? ")
		if shape == .Plain {
			shape = .Single
		}
	}
	put_scalar(&fy.out, s, shape, fy.ascii)
	if explicit {
		when PRETTY {
			write.put_byte(&fy.out, '\n')
			put_spaces(&fy.out, fy.key_ind)
			if trailing_colon {
				write.put_byte(&fy.out, ':')
			}
		} else {
			put_str(&fy.out, " : " if trailing_colon else " ")
		}
	} else if trailing_colon {
		when PRETTY {
			write.put_byte(&fy.out, ':')
		} else {
			put_str(&fy.out, ": ")
		}
	}
	when PRETTY {
		if trailing_colon {
			nb, np, nl, ok := write.fast_resync_room(&fy.fast, slop + 1)
			if ok && fy.out.err == nil && fy.out.buf != nil {
				np[0] = ' '
				np = np[1:]
				fy.out.cursor += 1
				fy.held_space = true
				nl = nb[fy.out.size - slop:]
			}
			return nb, np, nl, ok
		}
	}
	return write.fast_resync_room(&fy.fast, slop)
}

@(private)
fast_put_string_sync :: #force_no_inline proc(
	fy: ^Fast_Yaml, buf, p, limit: [^]u8, s: string, slop: int,
	$PRETTY: bool,
) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_ = limit
	cur := int(intrinsics.ptr_sub(p, buf))
	is_key := fy.expect_key && cur == fy.key_lead_cur
	fy.expect_key = false
	if is_key {
		return fast_put_key_body(fy, buf, p, limit, s, slop, false, PRETTY)
	}
	fy.out.cursor = cur
	fy.held_space = false
	shape, valid := shape_of(s, Place{flow = !PRETTY, key = false, block = PRETTY, ascii = fy.ascii})
	if !valid {
		return write.fast_resync_fail(&fy.fast)
	}
	if fy.on_stack {
		// Spill whenever the encoded scalar or block indentation could exceed the stack buffer.
		if shape == .Literal || shape == .Folded || len(s) > 512 || 6 * len(s) + 32 + slop > fy.out.size - fy.out.cursor {
			if !write.fast_spill_to_heap(&fy.fast, max(len(s) + 64 + slop, write.ROOM_MAX)) {
				sc := fy.oom_scratch
				return sc, sc, sc, true
			}
		}
	}
	when PRETTY {
		if shape == .Literal || shape == .Folded {
			put_block(&fy.out, s, shape, fy.val_ind)
			fy.ended_nl = true
			return write.fast_resync_room(&fy.fast, slop)
		}
	}
	put_scalar(&fy.out, s, shape, fy.ascii)
	return write.fast_resync_room(&fy.fast, slop)
}

@(private)
fast_buf_state :: #force_inline proc "contextless" (fy: ^Fast_Yaml, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	return write.fast_buf_state(&fy.fast, slop)
}

@(private)
fast_sync_cursor :: #force_inline proc "contextless" (fy: ^Fast_Yaml, buf, p: [^]u8) {
	write.fast_sync_cursor(&fy.fast, buf, p)
}

@(private)
fast_has_err :: #force_inline proc "contextless" (fy: ^Fast_Yaml) -> bool {
	return write.fast_has_err(&fy.fast)
}

@(private)
fast_grow_mode :: #force_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int, $PRETTY: bool) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	when PRETTY {
		return fast_grow_block(fy, buf, p, need, slop)
	} else {
		return fast_grow_flow(fy, buf, p, need, slop)
	}
}

@(private)
fast_open_container_mode :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool, $PRETTY: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = count
	return yaml_open_container(p, is_obj, empty, !PRETTY)
}

@(private)
fast_close_container_mode :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int, $PRETTY: bool, $SLOP: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_ = depth
	when PRETTY {
		return fast_close_block(fy, buf, p, limit, is_obj, aux, SLOP)
	} else {
		return fast_close_flow(fy, buf, p, limit, is_obj, aux, SLOP)
	}
}

@(private)
fast_put_sep_mode :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, $PRETTY: bool, $SLOP: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	when PRETTY {
		return fast_put_block_sep(fy, buf, p, limit, aux, depth, SLOP)
	} else {
		return fast_put_flow_sep(buf, p, limit, aux)
	}
}

@(private, cold)
fast_grow_flow :: #force_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	return write.fast_grow(&fy.fast, buf, p, need, slop)
}

@(private, cold)
fast_grow_block :: #force_no_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if intrinsics.expect(fy.out.err != nil, false) {
		sc := fy.oom_scratch
		return sc, sc, sc
	}
	cur := int(intrinsics.ptr_sub(p, buf))
	hold := fy.pending == YAML_PENDING_KEY && (fy.held_space || (cur >= 2 && buf[cur - 2] == ':' && buf[cur - 1] == ' '))
	if hold {
		cur -= 1
	}
	nb, np, nl := write.fast_grow(&fy.fast, buf, buf[cur:], max(need, slop) + 1, slop)
	if hold && fy.out.err == nil {
		np[0] = ' '
		np = np[1:]
		fy.out.cursor += 1
		fy.held_space = true
	}
	return nb, np, nl
}

@(private = "file", cold)
fast_put_spaces_long :: #force_no_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, n, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fy.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if !write.fast_ensure_heap(&fy.fast, n + slop + 16) {
		s := fy.oom_scratch
		return s, s, s
	}
	put_spaces(&fy.out, n)
	nb, np, nl, _ := write.fast_resync_room(&fy.fast, slop)
	return nb, np, nl
}
