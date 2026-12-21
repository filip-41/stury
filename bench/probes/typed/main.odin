package typed_probe

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"
import bench "bench:harness"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

LOG_COUNT :: 512
REFUSE_COUNT :: 256
TAB_ROWS :: 1024
TAB_COLS :: 6
MARSHAL_COUNT :: 256
PLAN_REPS :: 16
ARENA_BYTES :: 1 << 20
DIRECT_SLOP :: 256

@(rodata)
MOCK_RULES := tape.Rules{format = "mock"}

@(rodata)
MOCK_FMT := tape.Format{
	name      = "mock",
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same,
	key_hash  = mock_hash,
}

mock_bounds :: proc "contextless" (_: []u8, _: tape.Token) -> (u8, u8) { return 0, 0 }
mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int { return int(t.n) }
mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	raw := src[t.lo:][:t.n]
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return string(raw), true
	}
	if len(buf) < len(raw) {
		return "", false
	}
	w := 0
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '\\' && i + 1 < len(raw) {
			i += 1
		}
		buf[w] = raw[i]
		w += 1
	}
	return string(buf[:w]), true
}
// A plain decimal of at most 15 digits is read with one multiply-add per digit, the cost of a format's own number scan.
// Anything else goes to `spell.number_strict`.
mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	text := src[t.lo:][:t.n]
	i := 0
	neg := len(text) > 0 && text[0] == '-'
	if neg {
		i = 1
	}
	m: u64
	digits, frac := 0, 0
	point := false
	for ; i < len(text); i += 1 {
		c := text[i]
		if c == '.' && !point && digits > 0 {
			point = true
			continue
		}
		if c < '0' || c > '9' || digits == 15 {
			return mock_number_slow(src, t)
		}
		m = m * 10 + u64(c - '0')
		digits += 1
		if point {
			frac += 1
		}
	}
	if digits == 0 || (point && frac == 0) {
		return mock_number_slow(src, t)
	}
	if !point {
		return {bits = u64(-i64(m) if neg else i64(m)), kind = .Int}
	}
	f := f64(m) / MOCK_POW10[frac]
	return {bits = transmute(u64)(-f if neg else f), kind = .Float}
}
mock_number_slow :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	n, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return n if ok else {}
}
MOCK_POW10 := [16]f64{1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15}
mock_same :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if (t.spelling | o.spelling) & tape.SPELLING_DECODE == 0 {
		return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	ba, bb: [256]u8 = ---, ---
	sa, oka := mock_decode(src, t, ba[:], nil)
	sb, okb := mock_decode(other, o, bb[:], nil)
	return oka && okb && sa == sb
}
mock_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return tape.text_hash(src[t.lo:][:t.n], seed)
	}
	buf: [256]u8 = ---
	if s, ok := mock_decode(src, t, buf[:], nil); ok {
		return tape.text_hash(transmute([]u8)s, seed)
	}
	return tape.text_hash(src[t.lo:][:t.n], seed)
}

// ---------------------------------------------------------------------------
// Realistic nested target types
// ---------------------------------------------------------------------------

Severity :: enum u8 {
	Debug,
	Info,
	Warn,
	Error,
}

Endpoint :: struct {
	host: string `json:"host"`,
	port: u16    `json:"port"`,
	tls:  bool   `json:"tls"`,
}

Log_Entry :: struct {
	id:       i64        `json:"id"`,
	service:  string     `json:"service"`,
	region:   string     `json:"region"`,
	status:   i32        `json:"status"`,
	latency:  f64        `json:"latency"`,
	ok:       bool       `json:"ok"`,
	level:    Severity   `json:"level"`,
	endpoint: Endpoint   `json:"endpoint"`,
	tags:     []string   `json:"tags"`,
	retry:    Maybe(i32) `json:"retry"`,
}

Stamp :: struct {
	id: i64       `json:"id"`,
	at: time.Time `json:"at"`,
}

Variant :: union {
	i64,
	string,
}

Tagged :: struct {
	id: i64     `json:"id"`,
	v:  Variant `json:"v"`,
}

Plan_Envelope :: struct {
	version:  i32               `json:"version,required"`,
	cluster:  string            `json:"cluster"`,
	when_ts:  time.Time         `json:"when_ts"`,
	entries:  []Log_Entry       `json:"entries"`,
	labels:   map[string]string `json:"labels"`,
	flags:    bit_set[0 ..= 15] `json:"flags"`,
	fallback: Maybe(Endpoint)   `json:"fallback"`,
}

Tabular_Row :: struct {
	ts:      i64    `csv:"ts"`,
	host:    string `csv:"host"`,
	status:  i32    `csv:"status"`,
	latency: f64    `csv:"latency"`,
	ok:      bool   `csv:"ok"`,
}

// ---------------------------------------------------------------------------
// Pre-generated flat token stream & tabular cell stream (zero parse overhead)
// ---------------------------------------------------------------------------

Token_Stream :: struct {
	src:    [dynamic]u8,
	tokens: [dynamic]tape.Token,
	skip:   [dynamic]u32,
}

stream_destroy :: proc(st: ^Token_Stream) {
	delete(st.src)
	delete(st.tokens)
	delete(st.skip)
}

stream_open :: proc(st: ^Token_Stream, kind: tape.Kind) -> u32 {
	lo := u64(len(st.src))
	append(&st.src, u8('{') if kind == .Object else u8('['))
	idx := u32(len(st.tokens))
	append(&st.tokens, tape.Token{lo = lo, n = 1, kind = kind, role = .Value})
	append(&st.skip, 0)
	return idx
}

stream_close :: proc(st: ^Token_Stream, open_idx: u32, ch: u8) {
	lo := u64(len(st.src))
	append(&st.src, ch)
	end_idx := u32(len(st.tokens))
	append(&st.tokens, tape.Token{lo = lo, n = 1, kind = .End, role = .Value})
	append(&st.skip, 0)
	st.skip[open_idx] = end_idx
}

stream_scalar :: proc(st: ^Token_Stream, kind: tape.Kind, role: tape.Role, text: string, spelling: u16 = 0) {
	lo := u64(len(st.src))
	append(&st.src, text)
	append(&st.tokens, tape.Token{lo = lo, n = u32(len(text)), kind = kind, role = role, spelling = spelling})
	append(&st.skip, 0)
	append(&st.src, ' ')
}

stream_kv :: proc(st: ^Token_Stream, key: string, kind: tape.Kind, val: string, key_sp: u16 = 0) {
	stream_scalar(st, .String, .Key, key, key_sp)
	stream_scalar(st, kind, .Value, val)
}

Tabular_Stream :: struct {
	src:    [dynamic]u8,
	keys:   [TAB_COLS]tape.Token,
	cells:  [TAB_ROWS][TAB_COLS]tape.Token,
	row_lo: [TAB_ROWS]u64,
	row_hi: [TAB_ROWS]u64,
}

tabular_destroy :: proc(tab: ^Tabular_Stream) {
	delete(tab.src)
}

@(private = "file")
g_stream: ^Token_Stream
@(private = "file")
g_tabular: ^Tabular_Stream

walk_text :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) #no_bounds_check {
	st := g_stream
	toks, skips := st.tokens[:], st.skip[:]
	s := regs^
	for i := 0; i < len(toks); {
		t := toks[i]
		a: hook.Action
		s, a = typed.text_hook(h, s, t, mock_number)
		switch a {
		case .Next, .Grow, .Keep, .Keep_Stubs:
			i += 1
		case .Skip:
			if t.role == .Key {
				next_i := i + 1
				if next_i < len(toks) && (toks[next_i].kind == .Object || toks[next_i].kind == .Array) {
					i = int(skips[next_i]) + 1
				} else {
					i = next_i + 1
				}
			} else {
				i = int(skips[i])
			}
		case .Rest:
			regs^ = s
			return u64(len(src)), nil, false
		case .Stop:
			regs^ = s
			return t.lo, nil, true
		}
	}
	regs^ = s
	return u64(len(src)), nil, false
}

walk_refusing :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Refusing_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) #no_bounds_check {
	toks := g_stream.tokens[:]
	s := regs^
	for t in toks {
		a: hook.Action
		s, a = typed.refusing_hook(h, s, t, mock_number)
		if a == .Stop {
			regs^ = s
			return t.lo, typed.refusing_end(h, nil, &MOCK_RULES), true
		}
	}
	regs^ = s
	return u64(len(src)), typed.refusing_end(h, nil, &MOCK_RULES), false
}

walk_cells :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Cells_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) #no_bounds_check {
	tab := g_tabular
	h.replay.fixed = true
	s := regs^
	a: hook.Action
	s, a = typed.cells_hook(h, s, {lo = 0, n = 1, kind = .Array, role = .Value}, mock_number)
	if a == .Stop {
		regs^ = s
		return 0, nil, true
	}
	kept_cols: [TAB_COLS]int = ---
	n_kept := 0
	learnt := false
	for r in 0 ..< TAB_ROWS {
		s, a = typed.cells_hook(h, s, {lo = tab.row_lo[r], n = 1, kind = .Object, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return tab.row_lo[r], nil, true
		}
		if h.replay.replays {
			for k in 0 ..< n_kept {
				s, a = typed.cells_hook(h, s, tab.cells[r][kept_cols[k]], mock_number)
				if a == .Stop {
					regs^ = s
					return tab.row_lo[r], nil, true
				}
			}
		} else if !learnt {
			n_kept = 0
			for col in 0 ..< TAB_COLS {
				s, a = typed.cells_hook(h, s, tab.keys[col], mock_number)
				if a == .Skip {
					continue
				}
				if a == .Stop {
					regs^ = s
					return tab.row_lo[r], nil, true
				}
				kept_cols[n_kept] = col
				n_kept += 1
				s, a = typed.cells_hook(h, s, tab.cells[r][col], mock_number)
				if a == .Stop {
					regs^ = s
					return tab.row_lo[r], nil, true
				}
			}
			learnt = true
		} else {
			for k in 0 ..< n_kept {
				col := kept_cols[k]
				s, _ = typed.cells_hook(h, s, tab.keys[col], mock_number)
				s, a = typed.cells_hook(h, s, tab.cells[r][col], mock_number)
				if a == .Stop {
					regs^ = s
					return tab.row_lo[r], nil, true
				}
			}
		}
		s, a = typed.cells_hook(h, s, {lo = tab.row_hi[r], n = 1, kind = .End, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return tab.row_hi[r], nil, true
		}
	}
	s, _ = typed.cells_hook(h, s, {lo = u64(len(src) - 1), n = 1, kind = .End, role = .Value}, mock_number)
	regs^ = s
	return u64(len(src)), nil, false
}

// ---------------------------------------------------------------------------
// Fast zero-format mock emitters for `marshal` and `marshal_direct`
// ---------------------------------------------------------------------------

Token_Counter :: struct {
	count: u64,
	bytes: u64,
	hash:  u64,
}

count_token :: proc(c: ^Token_Counter, kind: tape.Token_Kind, text: string) -> runtime.Allocator_Error {
	c.count += 1
	c.bytes += u64(len(text))
	c.hash = c.hash * 31 + u64(kind) * 7 + u64(len(text))
	if len(text) > 0 {
		c.hash += u64(text[0])
	}
	return nil
}

Fast_Out :: struct {
	data:   []u8,
	cursor: int,
	alloc:  runtime.Allocator,
	oom:    bool,
}

fast_out_grow_cap :: #force_no_inline proc(w: ^Fast_Out, need: int) {
	want := max(len(w.data) * 2, w.cursor + need + DIRECT_SLOP)
	if want < 64 << 10 {
		want = 64 << 10
	}
	nb, err := runtime.mem_resize(raw_data(w.data), len(w.data), want, 16, w.alloc)
	if err != nil || len(nb) < w.cursor + need {
		w.oom = true
		return
	}
	w.data = nb
}

Sort_Key :: struct {
	text:    string,
	dec_buf: [24]u8,
	dec_len: u8,
	is_text: bool,
}

fo_buf_state :: #force_inline proc "contextless" (w: ^Fast_Out, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	b := raw_data(w.data)
	return b, b[w.cursor:], b[max(len(w.data) - slop, 0):]
}

fo_sync_cursor :: #force_inline proc "contextless" (w: ^Fast_Out, buf, p: [^]u8) {
	w.cursor = int(intrinsics.ptr_sub(p, buf))
}

fo_grow :: #force_no_inline proc(w: ^Fast_Out, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	w.cursor = int(intrinsics.ptr_sub(p, buf))
	fast_out_grow_cap(w, need)
	b := raw_data(w.data)
	return b, b[w.cursor:], b[max(len(w.data) - slop, 0):]
}

fo_has_err :: #force_inline proc "contextless" (w: ^Fast_Out) -> bool {
	return w.oom
}

fo_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[0], p[1], p[2], p[3] = 'n', 'u', 'l', 'l'
	return p[4:]
}

fo_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		p[0], p[1], p[2], p[3] = 't', 'r', 'u', 'e'
		return p[4:]
	}
	p[0], p[1], p[2], p[3], p[4] = 'f', 'a', 'l', 's', 'e'
	return p[5:]
}

fo_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

fo_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

fo_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	switch s.kind {
	case .U64:
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		n, ok := spell.put_f32(p, transmute(f32)u32(s.raw))
		return p[n:], ok
	case .Time:
		p[0] = '"'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s.text), len(s.text))
		p[1 + len(s.text)] = '"'
		return p[len(s.text) + 2:], true
	case .Key_Int:
		p[0] = '"'
		n := spell.put_i64(p[1:], i64(s.raw))
		p[1 + n] = '"'
		return p[n + 2:], true
	case .Key_Uint:
		p[0] = '"'
		n := spell.put_u64(p[1:], s.raw)
		p[1 + n] = '"'
		return p[n + 2:], true
	}
	return p, false
}

fo_put_str_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
	n := len(s)
	if n > DIRECT_SLOP - 16 {
		return 0
	}
	p[0] = '"'
	if n > 0 {
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s), n)
	}
	p[1 + n] = '"'
	return n + 2
}

fo_put_str_sync :: #force_no_inline proc(w: ^Fast_Out, buf, p, _limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	w.cursor = int(intrinsics.ptr_sub(p, buf))
	need := len(s) + 2 + slop
	if len(w.data) - w.cursor < need {
		fast_out_grow_cap(w, need)
		if w.oom {
			return raw_data(w.data), raw_data(w.data), raw_data(w.data), false
		}
	}
	b := raw_data(w.data)
	q := b[w.cursor:]
	q[0] = '"'
	if len(s) > 0 {
		intrinsics.mem_copy_non_overlapping(q[1:], raw_data(s), len(s))
	}
	q[1 + len(s)] = '"'
	w.cursor += len(s) + 2
	return b, b[w.cursor:], b[max(len(w.data) - slop, 0):], true
}

fo_open :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = count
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

fo_close :: #force_inline proc(w: ^Fast_Out, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_ = depth
	b, q, lim := buf, p, limit
	if uintptr(q) > uintptr(lim) {
		b, q, lim = fo_grow(w, b, q, DIRECT_SLOP, DIRECT_SLOP)
	}
	if is_obj {
		if aux == '{' {
			q[0], q[1] = '{', '}'
			return b, q[2:], lim
		}
		q[0] = '}'
		return b, q[1:], lim
	}
	q[0] = ']'
	return b, q[1:], lim
}

fo_sep :: #force_inline proc(w: ^Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _ = w, depth
	p[0] = ','
	np := p[aux^:]
	aux^ = 1
	return buf, np, limit, false
}

fo_key_lead :: #force_inline proc(w: ^Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _ = w, depth
	p[0] = u8(aux^)
	aux^ = ','
	return buf, p[1:], limit, false
}

fo_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	p[0] = ':'
	return p[1:]
}

fo_fast_key :: #force_inline proc(w: ^Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _ = w, depth
	p[0] = u8(aux^)
	aux^ = ','
	np := p[1:]
	return buf, np[typed.put_fast_bytes(np, src, size):], limit
}

fo_member_key :: #force_inline proc(w: ^Fast_Out, pv: struct{}, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _, _ = pv, depth, member_id
	b, q, lim, _ := fo_key_lead(w, buf, p, limit, aux, 0)
	wrote := fo_put_str_inline(q, name)
	if wrote > 0 {
		q = q[wrote:]
	} else {
		ok: bool
		b, q, lim, ok = fo_put_str_sync(w, b, q, lim, name, DIRECT_SLOP)
		if !ok {
			return b, q, lim, false
		}
	}
	if uintptr(q) > uintptr(lim) {
		b, q, lim = fo_grow(w, b, q, DIRECT_SLOP, DIRECT_SLOP)
	}
	return b, fo_key_after(q), lim, true
}

fo_noop_prep :: #force_inline proc(w: ^Fast_Out, plan: ^typed.Plan, a: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
	_, _, _ = w, plan, a
	return {}, nil, nil
}
fo_noop_unprep :: #force_inline proc(w: ^Fast_Out) { _ = w }

fo_make_sort_key :: proc "contextless" (dk: typed.Direct_Key) -> (k: Sort_Key, ok: bool) #no_bounds_check {
	switch dk.kind {
	case .Text:
		k.is_text = true
		k.text = dk.text
	case .Int:
		k.dec_len = u8(spell.put_i64(&k.dec_buf[0], i64(dk.raw)))
	case .Uint:
		k.dec_len = u8(spell.put_u64(&k.dec_buf[0], dk.raw))
	}
	return k, true
}

fo_sort_key_less :: proc "contextless" (a, b: ^Sort_Key) -> bool #no_bounds_check {
	sa := a.text if a.is_text else string(a.dec_buf[:a.dec_len])
	sb := b.text if b.is_text else string(b.dec_buf[:b.dec_len])
	return sa < sb
}

fo_put_sort_key :: #force_inline proc(w: ^Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	s := k.text if k.is_text else string(k.dec_buf[:k.dec_len])
	return fo_member_key(w, {}, buf, p, limit, aux, depth, s, 0)
}

// ---------------------------------------------------------------------------
// Probe fixture data & benchmark cases
// ---------------------------------------------------------------------------

Probe_Data :: struct {
	arena_buf:      []u8,
	arena:          mem.Arena,

	text_stream:       Token_Stream,
	refuse_stream:     Token_Stream,
	dups_first_stream: Token_Stream,
	refuse_hit_stream: Token_Stream,
	tabular:           Tabular_Stream,
	stamp_stream:      Token_Stream,
	tagged_stream:     Token_Stream,

	log_plan:       typed.Plan,
	stamp_plan:     typed.Plan,
	tagged_plan:    typed.Plan,
	tab_plan:       typed.Plan,
	marshal_entries: []Log_Entry,
	marshal_tags:   [3]string,
	marshal_bytes:  int,

	out_buf:        []u8,
}

probe_quoted_key :: proc "contextless" (name: string, dst: []u8) -> int {
	if dst == nil {
		for c in transmute([]u8)name {
			if c < 0x20 || c >= 0x80 || c == '"' || c == '\\' { return 0 }
		}
	} else {
		dst[0] = '"'
		copy(dst[1:], name)
		dst[len(name) + 1], dst[len(name) + 2] = '"', ':'
	}
	return len(name) + 3
}

bench_plan_make_struct :: proc(d: ^Probe_Data) -> u64 {
	_ = d
	sum: u64
	for _ in 0 ..< PLAN_REPS {
		plan, err := typed.plan_make(Plan_Envelope, "json", {keys = probe_quoted_key}, context.allocator)
		if err != nil {
			probe_fail("typed probe: plan_make_struct failed: %v", err)
		}
		sum = sum * 31 + u64(len(plan.records)) * 17 + u64(len(plan.meta)) * 7 + u64(len(plan.strings))
		typed.plan_destroy(&plan)
	}
	return sum
}

bench_read_text_struct_slice :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	a := mem.arena_allocator(&d.arena)
	g_stream = &d.text_stream
	out: []Log_Entry
	err := typed.read(d.text_stream.src[:], &out, []Log_Entry, &MOCK_FMT, "json", {}, {plan = &d.log_plan, borrow_strings = true}, a, typed.Text_Reader, walk_text)
	if err != nil || len(out) != LOG_COUNT {
		probe_fail("typed probe: read_text_struct_slice failed: err=%v len=%d", err, len(out))
	}
	last := out[len(out) - 1]
	return u64(len(out)) * 31 + u64(last.id) * 17 + u64(last.status) + u64(len(last.tags)) + u64(last.endpoint.port)
}

bench_read_time_field :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	a := mem.arena_allocator(&d.arena)
	g_stream = &d.stamp_stream
	out: []Stamp
	err := typed.read(d.stamp_stream.src[:], &out, []Stamp, &MOCK_FMT, "json", {}, {plan = &d.stamp_plan, borrow_strings = true}, a, typed.Text_Reader, walk_text)
	if err != nil || len(out) != LOG_COUNT {
		probe_fail("typed probe: read_time_field failed: err=%v len=%d", err, len(out))
	}
	last := out[len(out) - 1]
	return u64(len(out)) * 31 + u64(last.id) * 17 + u64(last.at._nsec)
}

bench_read_union_field :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	a := mem.arena_allocator(&d.arena)
	g_stream = &d.tagged_stream
	out: []Tagged
	err := typed.read(d.tagged_stream.src[:], &out, []Tagged, &MOCK_FMT, "json", {}, {plan = &d.tagged_plan, borrow_strings = true}, a, typed.Text_Reader, walk_text)
	if err != nil || len(out) != LOG_COUNT {
		probe_fail("typed probe: read_union_field failed: err=%v len=%d", err, len(out))
	}
	sum := u64(len(out))
	for e in out {
		switch v in e.v {
		case i64:
			sum = sum * 31 + u64(v)
		case string:
			sum = sum * 31 + u64(len(v))
		}
	}
	return sum
}

bench_read_refuse_dups :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	a := mem.arena_allocator(&d.arena)
	g_stream = &d.refuse_stream
	out: []Log_Entry
	err := typed.read(d.refuse_stream.src[:], &out, []Log_Entry, &MOCK_FMT, "json", {dups = .Refuse}, {plan = &d.log_plan, borrow_strings = true}, a, typed.Refusing_Reader, walk_refusing)
	if err != nil || len(out) != REFUSE_COUNT {
		probe_fail("typed probe: read_refuse_dups failed: err=%v len=%d", err, len(out))
	}
	last := out[len(out) - 1]
	return u64(len(out)) * 31 + u64(last.id) * 17 + u64(last.endpoint.port)
}

bench_read_dups_first :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	a := mem.arena_allocator(&d.arena)
	g_stream = &d.dups_first_stream
	out: []Log_Entry
	err := typed.read(d.dups_first_stream.src[:], &out, []Log_Entry, &MOCK_FMT, "json", {dups = .First}, {plan = &d.log_plan, borrow_strings = true}, a, typed.Text_Reader, walk_text)
	if err != nil || len(out) != REFUSE_COUNT {
		probe_fail("typed probe: read_dups_first failed: err=%v len=%d", err, len(out))
	}
	last := out[len(out) - 1]
	return u64(len(out)) * 31 + u64(last.id) * 17 + u64(len(last.service)) + u64(last.status)
}

bench_read_refuse_dups_hit :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	a := mem.arena_allocator(&d.arena)
	g_stream = &d.refuse_hit_stream
	out: []Log_Entry
	err := typed.read(d.refuse_hit_stream.src[:], &out, []Log_Entry, &MOCK_FMT, "json", {dups = .Refuse}, {plan = &d.log_plan, borrow_strings = true}, a, typed.Refusing_Reader, walk_refusing)
	fault, is_fault := err.(tape.Fault)
	if !is_fault || fault.kind != .Duplicate_Key {
		probe_fail("typed probe: read_refuse_dups_hit expected Duplicate_Key, got %v", err)
	}
	return fault.at * 31 + u64(fault.kind) + 1
}

// Spells an error for parity: a fault's rules pointer differs between processes, so only its format is named.
error_text :: proc(err: tape.Error) -> string {
	if f, is_fault := err.(tape.Fault); is_fault {
		return fmt.tprintf("Fault(at=%d, kind=%v, detail=%d, rules=%s)", f.at, f.kind, f.detail, f.rules.format if f.rules != nil else "nil")
	}
	return fmt.tprint(err)
}

parity_read_refuse_dups_hit :: proc(d: ^Probe_Data) -> string {
	mem.arena_free_all(&d.arena)
	g_stream = &d.refuse_hit_stream
	out: []Log_Entry
	err := typed.read(d.refuse_hit_stream.src[:], &out, []Log_Entry, &MOCK_FMT, "json", {dups = .Refuse}, {plan = &d.log_plan, borrow_strings = true}, mem.arena_allocator(&d.arena), typed.Refusing_Reader, walk_refusing)
	return error_text(err)
}

bench_read_cells_tabular :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	a := mem.arena_allocator(&d.arena)
	g_tabular = &d.tabular
	out: []Tabular_Row
	err := typed.read(d.tabular.src[:], &out, []Tabular_Row, &MOCK_FMT, "csv", {}, {plan = &d.tab_plan, borrow_strings = true}, a, typed.Cells_Reader, walk_cells)
	if err != nil || len(out) != TAB_ROWS {
		probe_fail("typed probe: read_cells_tabular failed: err=%v len=%d", err, len(out))
	}
	last := out[len(out) - 1]
	return u64(len(out)) * 31 + u64(last.ts) + u64(last.status) * 7 + u64(len(last.host))
}

bench_marshal_tokens :: proc(d: ^Probe_Data) -> u64 {
	c: Token_Counter
	werr, err := typed.marshal(&d.marshal_entries, []Log_Entry, "json", &d.log_plan, &c, count_token, context.allocator)
	if werr != nil || err != nil {
		probe_fail("typed probe: marshal_tokens failed: werr=%v err=%v", werr, err)
	}
	return c.count * 31 + c.bytes * 17 + c.hash
}

bench_marshal_direct_compact :: proc(d: ^Probe_Data) -> u64 {
	w := Fast_Out{data = d.out_buf, cursor = 0, alloc = context.allocator}
	ref, err := typed.marshal_direct(
		&d.marshal_entries, []Log_Entry, "json", &d.log_plan, &w,
		DIRECT_SLOP, .None, false, true, false, false,
		fo_buf_state, fo_sync_cursor, fo_grow, fo_has_err,
		fo_put_null, fo_put_bool, fo_put_i64, fo_put_f64, fo_put_rare,
		fo_put_str_inline, fo_put_str_sync,
		fo_open, fo_close, fo_sep, fo_key_lead, fo_key_after,
		fo_fast_key, fo_member_key,
		fo_noop_prep, fo_noop_unprep, typed.marshal_noop_order,
		fo_make_sort_key, fo_sort_key_less, fo_put_sort_key,
		context.allocator,
	)
	d.out_buf = w.data
	if ref != .None || err != nil || w.oom || w.cursor == 0 {
		probe_fail("typed probe: marshal_direct_compact failed: ref=%v err=%v oom=%v cursor=%d", ref, err, w.oom, w.cursor)
	}
	return u64(w.cursor) * 31 + u64(w.data[0]) * 17 + u64(w.data[w.cursor / 2]) * 7 + u64(w.data[w.cursor - 1])
}

bench_marshal_direct_sorted :: proc(d: ^Probe_Data) -> u64 {
	mem.arena_free_all(&d.arena)
	w := Fast_Out{data = d.out_buf, cursor = 0, alloc = context.allocator}
	ref, err := typed.marshal_direct(
		&d.marshal_entries, []Log_Entry, "json", &d.log_plan, &w,
		DIRECT_SLOP, .Text, false, false, false, false,
		fo_buf_state, fo_sync_cursor, fo_grow, fo_has_err,
		fo_put_null, fo_put_bool, fo_put_i64, fo_put_f64, fo_put_rare,
		fo_put_str_inline, fo_put_str_sync,
		fo_open, fo_close, fo_sep, fo_key_lead, fo_key_after,
		fo_fast_key, fo_member_key,
		fo_noop_prep, fo_noop_unprep, typed.marshal_noop_order,
		fo_make_sort_key, fo_sort_key_less, fo_put_sort_key,
		mem.arena_allocator(&d.arena),
	)
	d.out_buf = w.data
	if ref != .None || err != nil || w.oom || w.cursor == 0 {
		probe_fail("typed probe: marshal_direct_sorted failed: ref=%v err=%v oom=%v cursor=%d", ref, err, w.oom, w.cursor)
	}
	return u64(w.cursor) * 31 + u64(w.data[0]) * 17 + u64(w.data[w.cursor / 2]) * 7 + u64(w.data[w.cursor - 1])
}

build_log_stream :: proc(st: ^Token_Stream, count: int, with_dups := false, late_dup_only := false) {
	services := [4]string{"edge-router", "telemetry-v2", "billing-api", "search-coord"}
	regions := [4]string{"eu-west-1", "us-east-1", "ap-south-1", "us-west-2"}
	levels := [4]string{"Debug", "Info", "Warn", "Error"}
	hosts := [4]string{"10.0.1.11", "10.0.1.12", "10.0.2.21", "10.0.3.31"}
	nbuf: [32]u8
	root := stream_open(st, .Array)
	for i in 0 ..< count {
		obj := stream_open(st, .Object)
		stream_kv(st, "id", .Number, fmt.bprintf(nbuf[:], "%d", 10000 + i))
		stream_kv(st, "service", .String, services[i & 3])
		stream_kv(st, "region", .String, regions[(i >> 2) & 3])
		stream_kv(st, "status", .Number, fmt.bprintf(nbuf[:], "%d", 200 if (i & 7) != 0 else 503))
		stream_kv(st, "latency", .Number, fmt.bprintf(nbuf[:], "%d.%02d", 1 + (i % 80), (i * 13) % 100))
		stream_kv(st, "ok", .True if (i & 7) != 0 else .False, "true" if (i & 7) != 0 else "false")
		stream_kv(st, "level", .String, levels[i & 3])

		stream_scalar(st, .String, .Key, "endpoint")
		ep := stream_open(st, .Object)
		stream_kv(st, "host", .String, hosts[i & 3])
		stream_kv(st, "port", .Number, fmt.bprintf(nbuf[:], "%d", 8443 + (i & 3)))
		stream_kv(st, "tls", .True, "true")
		stream_close(st, ep, '}')

		stream_scalar(st, .String, .Key, "tags")
		tags := stream_open(st, .Array)
		stream_scalar(st, .String, .Value, "prod")
		stream_scalar(st, .String, .Value, "edge")
		stream_scalar(st, .String, .Value, "v2")
		stream_close(st, tags, ']')

		if (i & 3) == 0 {
			stream_kv(st, "retry", .Number, fmt.bprintf(nbuf[:], "%d", i & 7))
		} else {
			stream_kv(st, "retry", .Null, "null")
		}
		if with_dups && (i & 3) == 0 {
			// Real + escaped-equivalent duplicates so `.First` exercises duplicate-key skipping and decoding.
			stream_kv(st, `serv\ice`, .String, "dup-ignored", tape.SPELLING_DECODE)
			stream_kv(st, "status", .Number, "999")
		} else if late_dup_only && i == count - 1 {
			// Escaped-equivalent duplicate on the final record so `.Refuse` tracks the full stream before refusing.
			stream_kv(st, `serv\ice`, .String, "dup-refused", tape.SPELLING_DECODE)
		}
		stream_close(st, obj, '}')
	}
	stream_close(st, root, ']')
}

build_stamp_stream :: proc(st: ^Token_Stream, count: int) {
	nbuf, tbuf: [32]u8
	root := stream_open(st, .Array)
	for i in 0 ..< count {
		obj := stream_open(st, .Object)
		stream_kv(st, "id", .Number, fmt.bprintf(nbuf[:], "%d", 10000 + i))
		stream_kv(st, "at", .String, fmt.bprintf(tbuf[:], "2026-11-%02dT%02d:%02d:%02dZ", 1 + i % 28, i % 24, (i * 7) % 60, (i * 13) % 60))
		stream_close(st, obj, '}')
	}
	stream_close(st, root, ']')
}

build_tagged_stream :: proc(st: ^Token_Stream, count: int) {
	nbuf: [32]u8
	root := stream_open(st, .Array)
	for i in 0 ..< count {
		obj := stream_open(st, .Object)
		stream_kv(st, "id", .Number, fmt.bprintf(nbuf[:], "%d", 10000 + i))
		if i & 1 == 0 {
			stream_kv(st, "v", .Number, fmt.bprintf(nbuf[:], "%d", i * 7))
		} else {
			stream_kv(st, "v", .String, "pending")
		}
		stream_close(st, obj, '}')
	}
	stream_close(st, root, ']')
}

build_tabular_stream :: proc(tab: ^Tabular_Stream) {
	col_names := [TAB_COLS]string{"ts", "host", "ignored_col", "status", "latency", "ok"}
	hosts := [4]string{"api-01", "api-02", "web-01", "worker-04"}
	statuses := [4]string{"200", "200", "201", "503"}
	ts_buf, lat_buf: [32]u8
	for name, c in col_names {
		lo := u64(len(tab.src))
		append(&tab.src, name)
		tab.keys[c] = tape.Token{lo = lo, n = u32(len(name)), kind = .String, role = .Key}
		append(&tab.src, ',')
	}
	append(&tab.src, '\n')
	for r in 0 ..< TAB_ROWS {
		tab.row_lo[r] = u64(len(tab.src))
		ts_s := fmt.bprintf(ts_buf[:], "173280%04d", r)
		lat_s := fmt.bprintf(lat_buf[:], "%d.%02d", 1 + (r % 90), (r * 7) % 100)
		vals := [TAB_COLS]string{ts_s, hosts[r & 3], "skip_me", statuses[(r >> 2) & 3], lat_s, "true" if (r & 1) == 0 else "false"}
		for c in 0 ..< TAB_COLS {
			lo := u64(len(tab.src))
			append(&tab.src, vals[c])
			tab.cells[r][c] = tape.Token{lo = lo, n = u32(len(vals[c])), kind = .String, role = .Value}
			append(&tab.src, ',')
		}
		tab.row_hi[r] = u64(len(tab.src))
		append(&tab.src, '\n')
	}
	append(&tab.src, ']')
}

build_marshal_entries :: proc(d: ^Probe_Data) {
	services := [4]string{"edge-router", "telemetry-v2", "billing-api", "search-coord"}
	regions := [4]string{"eu-west-1", "us-east-1", "ap-south-1", "us-west-2"}
	hosts := [4]string{"10.0.1.11", "10.0.1.12", "10.0.2.21", "10.0.3.31"}
	d.marshal_tags = {"prod", "edge", "v2"}
	d.marshal_entries = make([]Log_Entry, MARSHAL_COUNT)
	for i in 0 ..< MARSHAL_COUNT {
		d.marshal_entries[i] = {
			id       = i64(10000 + i),
			service  = services[i & 3],
			region   = regions[(i >> 2) & 3],
			status   = 200 if (i & 7) != 0 else 503,
			latency  = f64(1 + (i % 80)) + f64((i * 13) % 100) * 0.01,
			ok       = (i & 7) != 0,
			level    = Severity(i & 3),
			endpoint = {host = hosts[i & 3], port = u16(8443 + (i & 3)), tls = true},
			tags     = d.marshal_tags[:],
			retry    = i32(i & 7) if (i & 3) == 0 else nil,
		}
	}
}

// Builds the marshal entries and counts their marshaled bytes, so marshal throughput is reported in bytes/sec.
marshal_setup :: proc(d: ^Probe_Data) {
	build_marshal_entries(d)

	w_probe := Fast_Out{data = d.out_buf, cursor = 0, alloc = context.allocator}
	ref, merr := typed.marshal_direct(
		&d.marshal_entries, []Log_Entry, "json", &d.log_plan, &w_probe,
		DIRECT_SLOP, .None, false, true, false, false,
		fo_buf_state, fo_sync_cursor, fo_grow, fo_has_err,
		fo_put_null, fo_put_bool, fo_put_i64, fo_put_f64, fo_put_rare,
		fo_put_str_inline, fo_put_str_sync,
		fo_open, fo_close, fo_sep, fo_key_lead, fo_key_after,
		fo_fast_key, fo_member_key,
		fo_noop_prep, fo_noop_unprep, typed.marshal_noop_order,
		fo_make_sort_key, fo_sort_key_less, fo_put_sort_key,
		context.allocator,
	)
	d.out_buf = w_probe.data
	assert(ref == .None && merr == nil && w_probe.cursor > 0)
	d.marshal_bytes = w_probe.cursor
}

main :: proc() {
	d := new(Probe_Data)
	defer {
		delete(d.arena_buf)
		stream_destroy(&d.text_stream)
		stream_destroy(&d.stamp_stream)
		stream_destroy(&d.tagged_stream)
		stream_destroy(&d.refuse_stream)
		stream_destroy(&d.dups_first_stream)
		stream_destroy(&d.refuse_hit_stream)
		tabular_destroy(&d.tabular)
		typed.plan_destroy(&d.log_plan)
		typed.plan_destroy(&d.tab_plan)
		typed.plan_destroy(&d.stamp_plan)
		typed.plan_destroy(&d.tagged_plan)
		delete(d.marshal_entries)
		delete(d.out_buf)
		free(d)
	}

	d.arena_buf = make([]u8, ARENA_BYTES)
	mem.arena_init(&d.arena, d.arena_buf)
	d.out_buf = make([]u8, 128 << 10)

	var_err: tape.Error
	d.log_plan, var_err = typed.plan_make([]Log_Entry, "json", {keys = probe_quoted_key}, context.allocator)
	assert(var_err == nil)
	d.tab_plan, var_err = typed.plan_make([]Tabular_Row, "csv", {}, context.allocator)
	assert(var_err == nil)
	d.stamp_plan, var_err = typed.plan_make([]Stamp, "json", {keys = probe_quoted_key}, context.allocator)
	assert(var_err == nil)
	d.tagged_plan, var_err = typed.plan_make([]Tagged, "json", {keys = probe_quoted_key}, context.allocator)
	assert(var_err == nil)

	if bench.selected("read_text_struct_slice") {
		build_log_stream(&d.text_stream, LOG_COUNT)
	}
	if bench.selected("read_refuse_dups") {
		build_log_stream(&d.refuse_stream, REFUSE_COUNT)
	}
	if bench.selected("read_dups_first") {
		build_log_stream(&d.dups_first_stream, REFUSE_COUNT, with_dups = true)
	}
	if bench.selected("read_refuse_dups_hit") {
		build_log_stream(&d.refuse_hit_stream, REFUSE_COUNT, late_dup_only = true)
	}
	if bench.selected("read_cells_tabular") {
		build_tabular_stream(&d.tabular)
	}
	if bench.selected("read_union_field") {
		build_tagged_stream(&d.tagged_stream, LOG_COUNT)
	}
	if bench.selected("read_time_field") {
		build_stamp_stream(&d.stamp_stream, LOG_COUNT)
	}
	if bench.selected("marshal_tokens", "marshal_direct_compact", "marshal_direct_sorted") {
		marshal_setup(d)
	}

	bench.run_with("plan_make_struct", 0, d, bench_plan_make_struct)
	bench.run_with("read_text_struct_slice", len(d.text_stream.src), d, bench_read_text_struct_slice)
	bench.run_with("read_refuse_dups", len(d.refuse_stream.src), d, bench_read_refuse_dups)
	bench.run_with("read_dups_first", len(d.dups_first_stream.src), d, bench_read_dups_first)
	bench.run_with("read_refuse_dups_hit", len(d.refuse_hit_stream.src), d, bench_read_refuse_dups_hit, parity_read_refuse_dups_hit)
	bench.run_with("read_time_field", len(d.stamp_stream.src), d, bench_read_time_field)
	bench.run_with("read_union_field", len(d.tagged_stream.src), d, bench_read_union_field)
	bench.run_with("read_cells_tabular", len(d.tabular.src), d, bench_read_cells_tabular)
	bench.run_with("marshal_tokens", d.marshal_bytes, d, bench_marshal_tokens)
	bench.run_with("marshal_direct_compact", d.marshal_bytes, d, bench_marshal_direct_compact)
	bench.run_with("marshal_direct_sorted", d.marshal_bytes, d, bench_marshal_direct_sorted)
}
