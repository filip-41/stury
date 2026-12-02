#+vet !unused-imports
package html

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// HTML5 tokenizer: the states of section 13.2.5 (`states.odin`) and character references (`refs.odin`).
// Reads UTF-8 from byte `from`, returning a `hook.Walk_Result` offset/fault. Allocates zero memory until an element
// exceeds `ATTRS_INLINE` (16) attributes, then uses the passed `allocator` via `ctx` (never `default_context`).

@(private)
Content :: enum u8 {
	Data,
	Rcdata,
	Rawtext,
	Script_Data,
	Plaintext,
	Cdata_Section,
}

@(private)
Html_Token_Kind :: enum u8 {
	Text,
	Start_Tag,
	End_Tag,
	Comment,
	Doctype,
	Instruction,
	Error,
}

@(private)
Token_Flag :: enum u8 {
	Self_Closing,
	Force_Quirks,
}

@(private)
Mode :: enum u8 {
	Data,
	Text,
	Rcdata,
	Raw,
	Verbatim,
	Name,
	Value,
}

@(private)
Span_Flag :: enum u8 {
	Ref,
	Nul,
	Upper,
	Cr,
	Invalid,
	Missing,
	Owned,
}

@(private)
Span_Flags :: bit_set[Span_Flag; u8]

@(private)
Span :: struct {
	lo:    u64,
	n:     u32,
	mode:  Mode,
	flags: Span_Flags,
}

@(private)
Attribute :: struct {
	name, value: Span,
}

@(private)
Html_Token :: struct {
	lo, hi:               u64,
	name, data:           Span,
	public_id, system_id: Span,
	attrs:                []Attribute,
	kind:                 Html_Token_Kind,
	flags:                bit_set[Token_Flag; u8],
	detail:               Detail,
}

@(private)
Token_Action :: enum u8 {
	Next,
	Stop,
	Rcdata,
	Rawtext,
	Script_Data,
	Plaintext,
	Foreign,
	Html,
}

@(private)
Stream_Pause :: struct {
	pos:        u64,
	judged:     u64,
	content:    Content,
	in_foreign: bool,
	last_buf:   [16]u8,
	last_n:     u8,
	last_set:   bool,
	last_plain: bool,
	paused:     bool,
}

@(private)
tokenize :: proc(
	src: []u8,
	h: ^$H,
	$on: proc "contextless" (h: ^H, t: ^Html_Token) -> Token_Action,
	start := Content.Data,
	last_start_tag := "",
	from := u64(0),
	in_foreign := false,
	allocator := context.allocator,
	ctx: ^runtime.Context = nil,
) -> (
	hi: u64,
	err: tape.Error,
	stopped: bool,
) {
	t: Tokenizer(H, false)
	local := context
	t.ctx = ctx^ if ctx != nil else local
	t.h = h
	t.base = raw_data(src)
	start_at := min(from, u64(len(src)))
	t.text_lo = start_at
	t.judged = start_at
	t.in_foreign = in_foreign
	t.attrs = t.inline[:]
	t.allocator = allocator
	t.last = transmute([]u8)last_start_tag
	t.last_set = len(last_start_tag) > 0
	t.last_plain = true
	t.content = start
	t.text_mode = content_mode(start)
	t.tier = kernel.tier()
	p := raw_data(src)[start_at:]
	end := raw_data(src)[len(src):]
	r: u64
	switch start {
	case .Data:          r = st_data(p, end, &t, on)
	case .Rcdata:        r = st_rcdata(p, end, &t, on)
	case .Rawtext:       r = st_rawtext(p, end, &t, on)
	case .Script_Data:   r = st_script(p, end, &t, on)
	case .Plaintext:     r = st_plaintext(p, end, &t, on)
	case .Cdata_Section: r = st_cdata(p, end, &t, on)
	}
	delete(t.heap, t.allocator)
	delete(t.hash, t.allocator)
	return hook.walk_error(hook.Walk_Result(r), &RULES)
}

// Feeds `[st.pos, to)` of window `src` into `tree`, pausing cleanly at `st.pos` when `!eof` without premature EOF
// or split tokens/entities/UTF-8 sequences. When `eof` is true, runs to completion identically to whole-text `tokenize`.
@(private)
tokenize_chunk :: proc(
	src: []u8,
	tree: ^Html_Tree,
	st: ^Stream_Pause,
	to: u64,
	eof: bool,
	allocator: runtime.Allocator,
) -> (
	err: tape.Error,
) {
	if eof {
		t: Tokenizer(Html_Tree, false)
		t.ctx = tree.ctx
		t.h = tree
		t.base = raw_data(src)
		start_at := min(st.pos, to)
		t.text_lo = start_at
		t.judged = st.judged
		t.in_foreign = st.in_foreign
		t.attrs = t.inline[:]
		t.allocator = allocator
		t.last = st.last_buf[:st.last_n]
		t.last_set = st.last_set
		t.last_plain = st.last_plain
		t.content = st.content
		t.text_mode = content_mode(st.content)
		t.tier = kernel.tier()
		p := t.base[start_at:]
		end := t.base[to:]
		r: u64
		switch st.content {
		case .Data:          r = st_data(p, end, &t, on_token)
		case .Rcdata:        r = st_rcdata(p, end, &t, on_token)
		case .Rawtext:       r = st_rawtext(p, end, &t, on_token)
		case .Script_Data:   r = st_script(p, end, &t, on_token)
		case .Plaintext:     r = st_plaintext(p, end, &t, on_token)
		case .Cdata_Section: r = st_cdata(p, end, &t, on_token)
		}
		delete(t.heap, t.allocator)
		delete(t.hash, t.allocator)
		st.pos = to
		st.paused = false
		_, err, _ = hook.walk_error(hook.Walk_Result(r), &RULES)
		return err
	}
	st.paused = false
	if st.pos >= to {
		st.paused = true
		return nil
	}
	t: Tokenizer(Html_Tree, true)
	t.ctx = tree.ctx
	t.h = tree
	t.base = raw_data(src)
	t.text_lo = st.pos
	t.judged = st.judged
	t.in_foreign = st.in_foreign
	t.attrs = t.inline[:]
	t.allocator = allocator
	t.last = st.last_buf[:st.last_n]
	t.last_set = st.last_set
	t.last_plain = st.last_plain
	t.content = st.content
	t.text_mode = content_mode(st.content)
	t.tier = kernel.tier()
	t.stream = st
	t.save_err_len = len(tree.errors)
	t.save_judged = st.judged
	t.esc_lo = max(u64)
	p := t.base[st.pos:]
	end := t.base[to:]
	r: u64
	switch st.content {
	case .Data:          r = st_data(p, end, &t, on_token)
	case .Rcdata:        r = st_rcdata(p, end, &t, on_token)
	case .Rawtext:       r = st_rawtext(p, end, &t, on_token)
	case .Script_Data:   r = st_script(p, end, &t, on_token)
	case .Plaintext:     r = st_plaintext(p, end, &t, on_token)
	case .Cdata_Section: r = st_cdata(p, end, &t, on_token)
	}
	delete(t.heap, t.allocator)
	delete(t.hash, t.allocator)
	if u8(r) == hook.WALK_MORE {
		return nil
	}
	_, err, _ = hook.walk_error(hook.Walk_Result(r), &RULES)
	return err
}

@(private)
decode_room :: proc "contextless" (s: Span) -> int {
	return int(s.n) * 3
}

@(private)
Tokenizer :: struct($H: typeid, $STREAM: bool = false) {
	h:            ^H,
	base:         [^]u8,
	tok:          Html_Token,
	text_lo:      u64,
	text_hi:      u64,
	lo:           u64,
	mark:         u64,
	judged:       u64,
	text_flags:   Span_Flags,
	flags:        Span_Flags,
	text_mode:    Mode,
	content:      Content,
	tier:         kernel.Tier,
	back:         Back,
	ret:          Return,
	quote:        u8,
	system:       bool,
	in_foreign:   bool,
	kept:         bool,
	wide:         bool,
	oom:          bool,
	last_set:     bool,
	last_plain:   bool,
	need_more:    bool,
	last:         []u8,
	attr_n:       int,
	attrs:        []Attribute,
	heap:         []Attribute,
	hash:         []u32,
	allocator:    runtime.Allocator,
	ctx:          runtime.Context,
	stream:       ^Stream_Pause,
	save_err_len: int,
	save_judged:  u64,
	text_err_len: int,
	text_judged:  u64,
	esc_lo:       u64,
	esc_err_len:  int,
	esc_judged:   u64,
	inline:       [ATTRS_INLINE]Attribute,
}

@(private)
ATTRS_INLINE :: 16

@(private)
Back :: enum u8 {
	Rcdata,
	Rawtext,
	Script,
	Escaped,
}

@(private)
Return :: enum u8 {
	Data,
	Rcdata,
	Double,
	Single,
	Unquoted,
}

@(private)
STATE_TIER :: kernel.Tier(0)
@(private)
STATE_FEATURES :: kernel.FEATURES[STATE_TIER]

@(private)
C_WS :: 0x01
@(private)
C_UPPER :: 0x02
@(private)
C_LOWER :: 0x04
@(private)
C_DIGIT :: 0x08
@(private)
C_JUDGE :: 0x20
@(private)
C_TAG_END :: 0x40
@(private)
C_ATTR_END :: 0x80

@(private)
C_ALPHA :: C_UPPER | C_LOWER
@(private)
C_ALNUM :: C_ALPHA | C_DIGIT

@(private, rodata)
CLASS := [256]u8 {
	0x00          = C_TAG_END,
	0x01 ..= 0x08 = C_JUDGE,
	'\t'          = C_WS,
	'\n'          = C_WS,
	0x0B          = C_JUDGE,
	0x0C          = C_WS,
	'\r'          = C_WS | C_JUDGE,
	0x0E ..= 0x1F = C_JUDGE,
	' '           = C_WS,
	'"'           = C_ATTR_END,
	'\''          = C_ATTR_END,
	'/'           = C_TAG_END,
	'0' ..= '9'   = C_DIGIT,
	'<'           = C_ATTR_END,
	'='           = C_ATTR_END,
	'>'           = C_TAG_END,
	'A' ..= 'Z'   = C_UPPER,
	'a' ..= 'z'   = C_LOWER,
	0x7F          = C_JUDGE,
	0x80 ..= 0xFF = C_JUDGE,
}

@(private, rodata)
STOP_DATA := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x07, 0x03, 0x03, 0x02, 0x02, 0x03, 0x0a, 0x03, 0x03, 0x13},
	hi = {0x01, 0x02, 0x04, 0x08, 0x00, 0x00, 0x00, 0x10, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_RAW := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x06, 0x03, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_PLAIN := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x03, 0x07},
	hi = {0x01, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_DASH := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x0a, 0x07, 0x03, 0x13},
	hi = {0x01, 0x02, 0x04, 0x08, 0x00, 0x00, 0x00, 0x10, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_CDATA := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x07, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x00, 0x00, 0x00, 0x04, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_BOGUS := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x07, 0x0b},
	hi = {0x01, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_DOUBLE := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x07, 0x03, 0x03, 0x03, 0x07, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x04, 0x00, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_SINGLE := kernel.Nibble_Table {
	lo = {0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x07, 0x07, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x03, 0x0b},
	hi = {0x01, 0x02, 0x04, 0x00, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}
@(private, rodata)
STOP_PI := kernel.Nibble_Table {
	lo = {0x02, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x03, 0x02, 0x03, 0x07, 0x0f},
	hi = {0x01, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02},
}

when !kernel.NO_SIMD {
	@(private, require_results, enable_target_feature = STATE_FEATURES)
	stop_at_bulk :: #force_no_inline proc "contextless" (p, end: [^]u8, table: kernel.Nibble_Table) -> [^]u8 #no_bounds_check {
		q := p
		for {
			live := int(intrinsics.ptr_sub(end, q))
			if live >= 64 {
				m := kernel.pack(kernel.has(kernel.classes(STATE_TIER, kernel.load(q), table), 0xFF))
				if m != 0 {
					return q[intrinsics.count_trailing_zeros(m):]
				}
				q = q[64:]
				continue
			}
			if live <= 0 {
				return end
			}
			b := kernel.load_padded(q[:live], 0)
			m := kernel.pack(kernel.has(kernel.classes(STATE_TIER, b, table), 0xFF)) & (u64(1) << uint(live) - 1)
			return q[intrinsics.count_trailing_zeros(m):] if m != 0 else end
		}
	}
}

@(private, require_results, enable_target_feature = STATE_FEATURES)
stop_at :: #force_inline proc "contextless" (p, end: [^]u8, table: kernel.Nibble_Table, tier: kernel.Tier) -> [^]u8 #no_bounds_check {
	when kernel.NO_SIMD {
		_ = tier
		lo := transmute([16]u8)table.lo
		hi := transmute([16]u8)table.hi
		q := p
		for q < end {
			c := q[0]
			if lo[c & 15] & hi[c >> 4] != 0 {
				return q
			}
			q = q[1:]
		}
		return end
	} else {
		q := p
		live := int(intrinsics.ptr_sub(end, q))
		if live >= 16 {
			k := kernel.first_lane16(stop_mask16(kernel.load16(q), table))
			if k < 16 {
				return q[k:]
			}
			q = q[16:]
			live -= 16
		}
		if live >= 64 {
			when ODIN_ARCH == .amd64 {
				if tier == .V3 {
					return stop_at_v3(q, end, table)
				}
			} else {
				_ = tier
			}
			return stop_at_bulk(q, end, table)
		}
		for live >= 16 {
			k := kernel.first_lane16(stop_mask16(kernel.load16(q), table))
			if k < 16 {
				return q[k:]
			}
			q = q[16:]
			live -= 16
		}
		if live <= 0 {
			return end
		}
		if v, mask, ok := kernel.head16(q, live); ok {
			k := kernel.first_lane16(simd.bit_and(stop_mask16(v, table), mask))
			return q[k:] if k < 16 else end
		}
		lo := transmute([16]u8)table.lo
		hi := transmute([16]u8)table.hi
		for q < end {
			c := q[0]
			if lo[c & 15] & hi[c >> 4] != 0 {
				return q
			}
			q = q[1:]
		}
		return end
	}
}

@(private)
at :: #force_inline proc "contextless" (t: ^Tokenizer($H, $STREAM), p: [^]u8) -> u64 {
	return u64(intrinsics.ptr_sub(p, t.base))
}

@(private)
content_mode :: #force_inline proc "contextless" (c: Content) -> Mode {
	switch c {
	case .Data:                              return .Data
	case .Rcdata:                            return .Rcdata
	case .Rawtext, .Script_Data, .Plaintext: return .Raw
	case .Cdata_Section:                     return .Verbatim
	}
	return .Data
}

@(private)
span_of :: #force_inline proc "contextless" (t: ^Tokenizer($H, $STREAM), lo, hi: u64, mode: Mode, flags: Span_Flags) -> Span {
	t.wide ||= hi - lo > u64(max(u32))
	return {lo = lo, n = u32(hi - lo), mode = mode, flags = flags}
}

@(private)
is_truncated_utf8 :: #force_inline proc "contextless" (q, end: [^]u8) -> bool #no_bounds_check {
	avail := int(intrinsics.ptr_sub(end, q))
	if avail >= 4 || avail <= 0 {
		return false
	}
	c := q[0]
	need: int
	switch {
	case c >= 0xC2 && c <= 0xDF: need = 2
	case c >= 0xE0 && c <= 0xEF: need = 3
	case c >= 0xF0 && c <= 0xF4: need = 4
	case:                        return false
	}
	if avail >= need {
		return false
	}
	if avail >= 2 {
		c1 := q[1]
		switch c {
		case 0xE0: if c1 < 0xA0 || c1 > 0xBF { return false }
		case 0xED: if c1 < 0x80 || c1 > 0x9F { return false }
		case 0xF0: if c1 < 0x90 || c1 > 0xBF { return false }
		case 0xF4: if c1 < 0x80 || c1 > 0x8F { return false }
		case:      if c1 < 0x80 || c1 > 0xBF { return false }
		}
	}
	if avail >= 3 && (q[2] < 0x80 || q[2] > 0xBF) {
		return false
	}
	return true
}

@(private)
ref_complete :: proc "contextless" (p, end: [^]u8) -> bool #no_bounds_check {
	q := p[1:]
	if q >= end {
		return false
	}
	if q[0] == '#' {
		q = q[1:]
		if q >= end {
			return false
		}
		hex := q[0] | 0x20 == 'x'
		if hex {
			q = q[1:]
			if q >= end {
				return false
			}
		}
		base := u8(16 if hex else 10)
		for q < end && spell.HEX_NIBBLE[q[0]] < base {
			q = q[1:]
		}
		return q < end
	}
	if CLASS[q[0]] & C_ALNUM == 0 {
		return true
	}
	for q < end && CLASS[q[0]] & C_ALNUM != 0 {
		q = q[1:]
	}
	return q < end
}

@(private)
stream_rollback_errors :: #force_inline proc "contextless" (tree: ^Html_Tree, err_len: int) {
	raw := (^runtime.Raw_Dynamic_Array)(&tree.errors)
	if raw.len > err_len {
		raw.len = err_len
	}
}

@(private)
stream_can_flush :: proc "contextless" (t: ^Tokenizer(Html_Tree, true), hi: u64) -> bool #no_bounds_check {
	if hi <= t.text_lo {
		return false
	}
	if !(t.h.mode == .In_Body || t.h.mode == .Text || len(t.h.errors) > 0) {
		return false
	}
	if .Nul in t.text_flags {
		all_nul := true
		for p := t.text_lo; p < hi; p += 1 {
			if t.base[p] != 0 {
				all_nul = false
				break
			}
		}
		if all_nul {
			return false
		}
	}
	return true
}

@(private)
stream_commit_pause :: proc "contextless" (t: ^Tokenizer(Html_Tree, true), pos, judged: u64, err_len: int) -> u64 {
	stream_rollback_errors(t.h, err_len)
	st := t.stream
	st.pos = pos
	st.judged = judged
	st.content = t.content
	st.in_foreign = t.in_foreign
	if t.last_set && t.last_plain && len(t.last) <= len(st.last_buf) {
		if raw_data(t.last) != raw_data(st.last_buf[:]) {
			copy(st.last_buf[:], t.last)
		}
		st.last_n = u8(len(t.last))
		st.last_set = true
		st.last_plain = true
	} else {
		st.last_n = 0
		st.last_set = t.last_set
		st.last_plain = false
	}
	st.paused = true
	return u64(hook.walk_result(pos, hook.WALK_MORE))
}

@(private)
stream_pause_at_text :: proc "contextless" (t: ^Tokenizer(Html_Tree, true), $on: proc "contextless" (h: ^Html_Tree, tok: ^Html_Token) -> Token_Action, hi: u64) -> u64 {
	t.need_more = false
	if stream_can_flush(t, hi) {
		if flush(t, on, hi, hi) || t.wide {
			return halt(t, t.base[hi:])
		}
		return stream_commit_pause(t, hi, min(t.judged, hi), len(t.h.errors))
	}
	return stream_commit_pause(t, t.text_lo, t.save_judged, t.save_err_len)
}

@(private)
stream_pause_tag :: proc "contextless" (t: ^Tokenizer(Html_Tree, true)) -> u64 {
	t.need_more = false
	cut_lo, cut_err, cut_judged := t.text_hi, t.text_err_len, t.text_judged
	if t.esc_lo != max(u64) {
		cut_lo, cut_err, cut_judged = t.esc_lo, t.esc_err_len, t.esc_judged
		t.esc_lo = max(u64)
	}
	if stream_can_flush(t, cut_lo) {
		stream_rollback_errors(t.h, cut_err)
		if flush(t, on_token, cut_lo, cut_lo) || t.wide {
			return halt(t, t.base[cut_lo:])
		}
		return stream_commit_pause(t, cut_lo, min(cut_judged, cut_lo), len(t.h.errors))
	}
	return stream_commit_pause(t, t.text_lo, t.save_judged, t.save_err_len)
}

