package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Incremental chunked tokenization (`Options.pieces != nil`): safe pause/resume across UTF-8,
// character-reference, and markup boundaries.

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

@(private = "file")
tokenize_run_chunk :: #force_inline proc(
	src: []u8,
	h: ^$H,
	st: ^Stream_Pause,
	start_at, to: u64,
	allocator: runtime.Allocator,
	$on: proc "contextless" (h: ^H, tok: ^Html_Token) -> Token_Action,
	$STREAM: bool,
) -> u64 {
	t: Tokenizer(H, STREAM)
	when H == Html_Tree {
		t.ctx = h.ctx
	} else {
		t.ctx = h.ctx_cache
	}
	t.h = h
	t.base = raw_data(src)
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
	when STREAM {
		t.stream = st
		t.save_err_len = stream_err_len(h)
		t.save_judged = st.judged
		t.esc_lo = max(u64)
	}
	p := t.base[start_at:]
	end := t.base[to:]
	r: u64
	switch st.content {
	case .Data:          r = st_data(p, end, &t, on)
	case .Rcdata:        r = st_rcdata(p, end, &t, on)
	case .Rawtext:       r = st_rawtext(p, end, &t, on)
	case .Script_Data:   r = st_script(p, end, &t, on)
	case .Plaintext:     r = st_plaintext(p, end, &t, on)
	case .Cdata_Section: r = st_cdata(p, end, &t, on)
	}
	delete(t.heap, t.allocator)
	delete(t.hash, t.allocator)
	return r
}

// Feeds `[st.pos, to)` of window `src` into `tree`, pausing at `st.pos` when `!eof` without premature EOF
// or split tokens/entities/UTF-8 sequences. When `eof` is true, runs to completion like whole-text `tokenize`.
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
	return tokenize_chunk_with(src, tree, st, to, eof, allocator, on_token)
}

@(private)
tokenize_chunk_with :: proc(
	src: []u8,
	h: ^$H,
	st: ^Stream_Pause,
	to: u64,
	eof: bool,
	allocator: runtime.Allocator,
	$on: proc "contextless" (h: ^H, tok: ^Html_Token) -> Token_Action,
) -> (
	err: tape.Error,
) {
	if eof {
		r := tokenize_run_chunk(src, h, st, min(st.pos, to), to, allocator, on, false)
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
	r := tokenize_run_chunk(src, h, st, st.pos, to, allocator, on, true)
	if u8(r) == hook.WALK_MORE {
		return nil
	}
	_, err, _ = hook.walk_error(hook.Walk_Result(r), &RULES)
	return err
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
stream_err_len :: #force_inline proc "contextless" (h: ^$H) -> int {
	when H == Html_Tree {
		return len(h.errors)
	} else {
		_ = h
		return 0
	}
}

@(private = "file")
stream_rollback_errors :: #force_inline proc "contextless" (h: ^$H, err_len: int) {
	when H == Html_Tree {
		raw := (^runtime.Raw_Dynamic_Array)(&h.errors)
		if raw.len > err_len {
			raw.len = err_len
		}
	} else {
		_, _ = h, err_len
	}
}

@(private = "file")
stream_can_flush :: proc "contextless" (t: ^Tokenizer($H, true), hi: u64) -> bool #no_bounds_check {
	if hi <= t.text_lo {
		return false
	}
	when H == Html_Tree {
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
	}
	return true
}

@(private = "file")
stream_commit_pause :: proc "contextless" (t: ^Tokenizer($H, true), pos, judged: u64, err_len: int) -> u64 {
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
stream_pause_at_text :: proc "contextless" (t: ^Tokenizer($H, true), $on: proc "contextless" (h: ^H, tok: ^Html_Token) -> Token_Action, hi: u64) -> u64 {
	t.need_more = false
	if stream_can_flush(t, hi) {
		t.stream.paused = true
		if flush(t, on, hi, hi) || t.wide {
			return halt(t, t.base[hi:])
		}
		return stream_commit_pause(t, hi, min(t.judged, hi), stream_err_len(t.h))
	}
	return stream_commit_pause(t, t.text_lo, t.save_judged, t.save_err_len)
}

@(private)
stream_pause_tag :: proc "contextless" (t: ^Tokenizer($H, true)) -> u64 {
	t.need_more = false
	cut_lo, cut_err, cut_judged := t.text_hi, t.text_err_len, t.text_judged
	if t.esc_lo != max(u64) {
		cut_lo, cut_err, cut_judged = t.esc_lo, t.esc_err_len, t.esc_judged
		t.esc_lo = max(u64)
	}
	if stream_can_flush(t, cut_lo) {
		stream_rollback_errors(t.h, cut_err)
		t.stream.paused = true
		when H == Html_Tree {
			flushed_stop := flush(t, on_token, cut_lo, cut_lo)
		} else {
			flushed_stop := flush(t, rw_on_token, cut_lo, cut_lo)
		}
		if flushed_stop || t.wide {
			return halt(t, t.base[cut_lo:])
		}
		return stream_commit_pause(t, cut_lo, min(cut_judged, cut_lo), stream_err_len(t.h))
	}
	return stream_commit_pause(t, t.text_lo, t.save_judged, t.save_err_len)
}
