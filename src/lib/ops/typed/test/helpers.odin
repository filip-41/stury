package typed_tests

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import mt "stury:testkit/mock_tape"
import mw "stury:testkit/mock_walk"

// Format-free mock formats, JSON-like text walker, CSV/TSV tabular walker, and threaded `tape.Runner` for
// `lib/ops/typed` tests (zero format-package imports).

@(rodata)
MOCK_RULES := tape.Rules{
	format = "mock",
	details = {
		{},
		{"bad_syntax", "Bad mock syntax"},
	},
}

// Mock text decoding: supports `\"`, `\\`, `\n`, `\t`, `\r`, `\uXXXX` (ASCII/BMP), and CSV `""` when `SPELLING_CSV` is set.
SPELLING_CSV :: u16(1 << 12)

mock_bounds  :: mt.bounds_quoted
mock_hex_val :: mt.hex_val

mock_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.kind == .Number {
		return max(int(t.n), 32)
	}
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number {
		return mt.format_number(mock_number(src, t), buf)
	}
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	if t.spelling & SPELLING_CSV != 0 {
		out := 0
		for i := 0; i < len(raw); i += 1 {
			if raw[i] == '"' && i + 1 < len(raw) && raw[i + 1] == '"' {
				buf[out] = '"'
				i += 1
			} else {
				buf[out] = raw[i]
			}
			out += 1
		}
		return string(buf[:out]), true
	}
	return mt.unescape_json(raw, buf)
}

mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mock_decode, raw_if_undecoded = true, fallback_raw = false)
}

mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return mt.key_hash_with(src, t, mock_decode, raw_if_undecoded = true, seed = seed)
}

// Parses decimal numbers via `spell.number_strict`, plus `0x`/`0X` hex integers (for JSON5 / YAML key tests).
mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := src[t.lo:][:t.n]
	if len(raw) > 2 && raw[0] == '0' && (raw[1] == 'x' || raw[1] == 'X') {
		v: u64
		digits := raw[2:]
		if len(digits) == 0 || len(digits) > 16 {
			return {kind = .Wide}
		}
		for c in digits {
			d, ok := mt.hex_val(c)
			if !ok {
				return {kind = .Wide}
			}
			v = (v << 4) | u64(d)
		}
		if v <= u64(max(i64)) {
			return {kind = .Int, bits = v}
		}
		return {kind = .Uint, bits = v}
	}
	return mt.number_strict(src, t)
}

@(rodata)
MOCK_JSON_FMT := tape.Format{
	name      = "mock_json",
	id        = tape.Format_Id(150),
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_HEX_FMT := tape.Format{
	name      = "mock_hex",
	id        = tape.Format_Id(151),
	caps      = {},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_DSV_FMT := tape.Format{
	name      = "mock_dsv",
	id        = tape.Format_Id(152),
	caps      = {.Json_Numbers},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	number    = mock_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

Mock_Runner      :: mt.Mock_Runner
mock_runner_init :: mt.mock_runner_init

// ---------------------------------------------------------------------------
// Mock JSON-like text parser & parallel spine/part driver (via `testkit/mock_walk`)
// ---------------------------------------------------------------------------

@(private = "file")
mj_text_cb :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.text_hook(h, s, t, mock_number)
}

@(private = "file")
mj_refuse_cb :: #force_inline proc "contextless" (h: ^typed.Refusing_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.refusing_hook(h, s, t, mock_number)
}

@(private = "file")
mj_probe_text_cb :: #force_inline proc "contextless" (h: ^typed.Probe_Reader(typed.Text_Reader), s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.probe_hook(h, s, t, mock_number)
}

@(private = "file")
mj_probe_refuse_cb :: #force_inline proc "contextless" (h: ^typed.Probe_Reader(typed.Refusing_Reader), s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	return typed.probe_hook(h, s, t, mock_number)
}

@(private = "file")
mj_walk_text :: proc "contextless" (src: []u8, opts: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	return mw.walk(src, opts, &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_text_cb)
}

@(private = "file")
mj_walk_refuse :: proc "contextless" (src: []u8, opts: tape.Options, h: ^typed.Refusing_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	at, err, stopped := mw.walk(src, opts, &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_refuse_cb)
	return at, typed.refusing_end(h, err, &MOCK_RULES), stopped
}

@(private = "file")
mj_walk_prefix :: proc(
	src: []u8, opts: tape.Options, h: ^typed.Probe_Reader($H), regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context,
) -> (u64, tape.Error, bool) {
	when H == typed.Refusing_Reader {
		return mw.walk(src, opts, &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_probe_refuse_cb)
	} else {
		return mw.walk(src, opts, &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_probe_text_cb)
	}
}

// Splits a JSON array starting at `found.open` (right after `[`) into up to `len(parts)` top-level element ranges.
@(private = "file")
mj_split_list :: proc(
	src: []u8, found: typed.Parallel_List, opts: tape.Options, parts: []typed.Parallel_Part, scratch: runtime.Allocator, _: rawptr,
) -> (n_parts: int, list_close: int, ok: bool) {
	_ = scratch
	n := len(src)
	i := int(found.open)
	// Track top-level element start offsets inside `[ ... ]`.
	want := tape.chunk_count(opts.runner, n - i)
	if want < 2 {
		return 0, 0, false
	}
	want = min(want, len(parts))
	in_str := false
	esc := false
	depth := 0
	// Scan linearly to locate the matching `]` and element comma boundaries.
	elem_starts := make([dynamic]int, 0, 256, context.temp_allocator)
	defer delete(elem_starts)
	for i < n && (src[i] == ' ' || src[i] == '\t' || src[i] == '\n' || src[i] == '\r') {
		i += 1
	}
	if i >= n || src[i] == ']' {
		return 0, 0, false
	}
	append(&elem_starts, i)
	for i < n {
		c := src[i]
		if in_str {
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				in_str = false
			}
			i += 1
			continue
		}
		switch c {
		case '"':
			in_str = true
		case '{', '[':
			depth += 1
		case '}':
			if depth == 0 {
				return 0, 0, false
			}
			depth -= 1
		case ']':
			if depth == 0 {
				close_at := i
				if len(elem_starts) < 2 {
					return 0, 0, false
				}
				k := min(want, len(elem_starts))
				for p_idx in 0 ..< k {
					e_lo := p_idx * len(elem_starts) / k
					e_hi := (p_idx + 1) * len(elem_starts) / k
					from := elem_starts[e_lo]
					to := close_at if p_idx == k - 1 else elem_starts[e_hi] - 1
					for to > from && src[to] != ',' && p_idx != k - 1 {
						to -= 1
					}
					if p_idx != k - 1 && to > from && src[to] == ',' {
						// Exclude the separating comma from the part range.
					}
					parts[p_idx] = {from = from, to = to}
				}
				return k, close_at, true
			}
			depth -= 1
		case ',':
			if depth == 0 {
				j := i + 1
				for j < n && (src[j] == ' ' || src[j] == '\t' || src[j] == '\n' || src[j] == '\r') {
					j += 1
				}
				if j < n && src[j] != ']' {
					append(&elem_starts, j)
				}
			}
		case '/':
			if i + 1 < n && src[i + 1] == '*' {
				i += 2
				for i + 1 < n && !(src[i] == '*' && src[i + 1] == '/') {
					i += 1
				}
				if i + 1 >= n {
					return 0, 0, false
				}
				i += 2
				continue
			}
		}
		i += 1
	}
	return 0, 0, false
}

@(private = "file")
mj_walk_part :: proc(
	k: int, part: typed.Parallel_Part, found: typed.Parallel_List, h: ^$H, regs: ^hook.Regs, data: rawptr,
) -> typed.Part_Result {
	_, _ = k, found
	src := (^[]u8)(data)^
	when H == typed.Refusing_Reader {
		return {err = mw.walk_part(src, u64(part.from), u64(part.to), &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_refuse_cb)}
	} else {
		return {err = mw.walk_part(src, u64(part.from), u64(part.to), &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_text_cb)}
	}
}

@(private = "file")
mj_walk_suffix :: proc(
	src: []u8, list_close: int, opens: []tape.Kind, opts: tape.Options, h: ^$H, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context, _: rawptr,
) -> (u64, tape.Error, bool) {
	when H == typed.Refusing_Reader {
		return mw.walk_suffix(src, u64(list_close), opens, opts, &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_refuse_cb)
	} else {
		return mw.walk_suffix(src, u64(list_close), opens, opts, &MOCK_RULES, mw.TYPED_JSON, h, regs, mj_text_cb)
	}
}

// Format-free JSON-like unmarshal entry point (supports parallel spine when `opts.runner != nil`, and `.Refuse`).
mock_json_unmarshal :: proc(
	src: []u8,
	target: ^$T,
	uopts := typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
	fmt_desc: ^tape.Format = nil,
	tag := "json",
) -> tape.Error {
	f := fmt_desc if fmt_desc != nil else &MOCK_JSON_FMT
	dups := f.dups if opts.dups == .Default else opts.dups
	if opts.runner != nil {
		s := src
		if dups == .Refuse {
			if typed.read_parallel_spine(
				src, target, T, f, &MOCK_RULES, tag, opts, uopts, allocator, 4096,
				typed.Refusing_Reader, mj_walk_prefix, mj_split_list, mj_walk_part, mj_walk_suffix, &s,
			) {
				return nil
			}
		} else {
			if typed.read_parallel_spine(
				src, target, T, f, &MOCK_RULES, tag, opts, uopts, allocator, 4096,
				typed.Text_Reader, mj_walk_prefix, mj_split_list, mj_walk_part, mj_walk_suffix, &s,
			) {
				return nil
			}
		}
	}
	if dups == .Refuse {
		return typed.read(src, target, T, f, tag, opts, uopts, allocator, typed.Refusing_Reader, mj_walk_refuse)
	}
	return typed.read(src, target, T, f, tag, opts, uopts, allocator, typed.Text_Reader, mj_walk_text)
}

// ---------------------------------------------------------------------------
// Mock CSV / TSV tabular cells walker (exercises `Cells_Reader` & `read_parallel_list`)
// ---------------------------------------------------------------------------

Mock_Dsv_Cfg :: struct {
	src:       []u8,
	sep:       u8,
	no_header: bool,
	header:    []tape.Token,
}

// The serial walk has no user data slot, so each test thread hands it the mock DSV settings here.
@(private = "file", thread_local)
g_dsv_cfg: Mock_Dsv_Cfg

@(private = "file")
mdsv_cell_bit :: #force_inline proc "contextless" (c: int) -> u64 {
	return u64(1) << (u64(min(c, hook.COLUMN_BITS)) & 63)
}

// Parses one CSV/TSV cell starting at `pos` up to `sep`, `\n`, `\r\n`, or `end`.
@(private = "file")
mdsv_parse_cell :: proc "contextless" (src: []u8, pos_in, end: int, sep: u8, role: tape.Role) -> (tok: tape.Token, next_pos: int, eol: bool, err: tape.Error) {
	i := pos_in
	if i < end && src[i] == '"' {
		i += 1
		lo := i
		sp := tape.SPELLING_QUOTED
		for i < end {
			if src[i] == '"' {
				if i + 1 < end && src[i + 1] == '"' {
					sp |= tape.SPELLING_DECODE | SPELLING_CSV
					i += 2
					continue
				}
				hi := i
				i += 1
				if i < end && src[i] == sep {
					return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = .String, role = role, spelling = sp}, i + 1, false, nil
				}
				if i >= end || src[i] == '\n' || (src[i] == '\r' && i + 1 < end && src[i + 1] == '\n') {
					if i < end && src[i] == '\r' {
						i += 1
					}
					if i < end && src[i] == '\n' {
						i += 1
					}
					return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = .String, role = role, spelling = sp}, i, true, nil
				}
				return {}, i, false, tape.Fault{at = u64(i), rules = &MOCK_RULES, kind = .Bad_Char}
			}
			i += 1
		}
		return {}, end, false, tape.Fault{at = u64(end), rules = &MOCK_RULES, kind = .Truncated}
	}
	lo := i
	for i < end && src[i] != sep && src[i] != '\n' && src[i] != '\r' {
		if src[i] == '"' {
			return {}, i, false, tape.Fault{at = u64(i), rules = &MOCK_RULES, kind = .Bad_Char}
		}
		i += 1
	}
	hi := i
	kind := tape.Kind.Null if (role == .Value && hi == lo) else tape.Kind.String
	if i < end && src[i] == sep {
		return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = kind, role = role}, i + 1, false, nil
	}
	if i < end && src[i] == '\r' {
		i += 1
	}
	if i < end && src[i] == '\n' {
		i += 1
	}
	return tape.Token{lo = u64(lo), n = u32(hi - lo), kind = kind, role = role}, i, true, nil
}

@(private = "file")
mdsv_parse_row_tokens :: proc(src: []u8, pos_in, end: int, sep: u8, role: tape.Role, out: ^[dynamic]tape.Token) -> (next_pos: int, err: tape.Error) {
	clear(out)
	pos := pos_in
	for {
		tok, np, eol, cerr := mdsv_parse_cell(src, pos, end, sep, role)
		if cerr != nil {
			return np, cerr
		}
		append(out, tok)
		pos = np
		if eol {
			return pos, nil
		}
		if pos >= end {
			// Trailing separator produced an empty trailing cell.
			append(out, tape.Token{lo = u64(pos), n = 0, kind = .Null if role == .Value else .String, role = role})
			return pos, nil
		}
	}
}

@(private = "file")
mdsv_walk_rows :: proc(
	src: []u8, from, to: int, sep: u8, header: []tape.Token, no_header: bool, h: ^typed.Cells_Reader, regs: ^hook.Regs, emit_root: bool,
) -> (u64, tape.Error, bool) {
	h.replay.fixed = true
	s := regs^
	a: hook.Action
	if emit_root {
		s, a = typed.cells_hook(h, s, {lo = 0, n = 1, kind = .Array, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return 0, nil, true
		}
		if a == .Rest || a == .Skip {
			regs^ = s
			return u64(to), nil, false
		}
	}

	learnt := false
	columns := ~u64(0)
	taken := u64(0)
	row_buf := make([dynamic]tape.Token, 0, max(len(header), 16), h.scratch)
	defer delete(row_buf)

	pos := from
	for pos < to {
		row_lo := pos
		np, rerr := mdsv_parse_row_tokens(src, pos, to, sep, .Value, &row_buf)
		if rerr != nil {
			regs^ = s
			return u64(np), rerr, false
		}
		pos = np
		if no_header {
			s, a = typed.cells_hook(h, s, {lo = u64(row_lo), n = 1, kind = .Array, role = .Value}, mock_number)
			if a == .Stop {
				regs^ = s
				return u64(row_lo), nil, true
			}
			if a != .Skip && a != .Rest {
				for cell in row_buf {
					s, a = typed.cells_hook(h, s, cell, mock_number)
					if a == .Stop {
						regs^ = s
						return cell.lo, nil, true
					}
				}
				s, a = typed.cells_hook(h, s, {lo = u64(pos), n = 1, kind = .End, role = .Value}, mock_number)
				if a == .Stop {
					regs^ = s
					return u64(pos), nil, true
				}
			}
			continue
		}

		// Header-mapped object row.
		if len(row_buf) != len(header) {
			regs^ = s
			return u64(row_lo), tape.Fault{at = u64(row_lo), rules = &MOCK_RULES, kind = .Bad_Char}, false
		}
		s, a = typed.cells_hook(h, s, {lo = u64(row_lo), n = 1, kind = .Object, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return u64(row_lo), nil, true
		}
		if a == .Rest {
			regs^ = s
			return u64(to), nil, false
		}
		if a == .Skip {
			s, _ = typed.cells_hook(h, s, {lo = u64(pos), n = 1, kind = .End, role = .Value}, mock_number)
			continue
		}
		if h.replay.replays {
			for cell, c in row_buf {
				if columns & mdsv_cell_bit(c) == 0 {
					continue
				}
				s, a = typed.cells_hook(h, s, cell, mock_number)
				if a == .Stop {
					regs^ = s
					return cell.lo, nil, true
				}
			}
		} else {
			for cell, c in row_buf {
				if learnt && columns & mdsv_cell_bit(c) == 0 {
					h.dropped += 1
					continue
				}
				s, a = typed.cells_hook(h, s, header[c], mock_number)
				if a == .Stop {
					regs^ = s
					return header[c].lo, nil, true
				}
				if a == .Skip {
					continue
				}
				if !learnt {
					taken |= mdsv_cell_bit(c)
				}
				s, a = typed.cells_hook(h, s, cell, mock_number)
				if a == .Stop {
					regs^ = s
					return cell.lo, nil, true
				}
			}
			if !learnt {
				if h.alike {
					columns = taken | ~(mdsv_cell_bit(len(header)) - 1) if len(header) < hook.COLUMN_BITS else taken
				}
				learnt = true
			}
		}
		s, a = typed.cells_hook(h, s, {lo = u64(pos), n = 1, kind = .End, role = .Value}, mock_number)
		if a == .Stop {
			regs^ = s
			return u64(pos), nil, true
		}
	}
	if emit_root {
		s, _ = typed.cells_hook(h, s, {lo = u64(to), n = 1, kind = .End, role = .Value}, mock_number)
	}
	regs^ = s
	return u64(to), nil, false
}

@(private = "file")
mdsv_walk_serial :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Cells_Reader, regs: ^hook.Regs, _: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	context = ctx^
	cfg := g_dsv_cfg
	from := 0
	hdr: [dynamic]tape.Token
	hdr.allocator = h.scratch
	defer delete(hdr)
	if !cfg.no_header && len(src) > 0 {
		np, err := mdsv_parse_row_tokens(src, 0, len(src), cfg.sep, .Key, &hdr)
		if err != nil {
			return u64(np), err, false
		}
		from = np
	}
	return mdsv_walk_rows(src, from, len(src), cfg.sep, hdr[:], cfg.no_header, h, regs, true)
}

@(private = "file")
mdsv_walk_part :: proc(k: int, part: typed.Parallel_Part, h: ^typed.Cells_Reader, regs: ^hook.Regs, data: rawptr) -> typed.Part_Result {
	_ = k
	cfg := (^Mock_Dsv_Cfg)(data)
	_, err, _ := mdsv_walk_rows(cfg.src, part.from, part.to, cfg.sep, cfg.header, cfg.no_header, h, regs, false)
	return {err = err}
}

// Splits CSV/TSV rows (past header) into balanced `Parallel_Part` slices on unquoted line breaks.
@(private = "file")
mdsv_split_rows :: proc(src: []u8, from: int, want: int, parts: []typed.Parallel_Part) -> int {
	n := len(src)
	if from >= n || want < 2 {
		return 0
	}
	k := min(want, len(parts))
	span := n - from
	cur := from
	made := 0
	for p_idx in 0 ..< k {
		if cur >= n {
			break
		}
		if p_idx == k - 1 {
			parts[made] = {from = cur, to = n}
			made += 1
			break
		}
		target := from + (p_idx + 1) * span / k
		if target <= cur {
			continue
		}
		// Advance from `cur` to the first unquoted `\n` at or after `target`.
		in_q := false
		pos := cur
		cut := -1
		for pos < n {
			b := src[pos]
			if b == '"' {
				in_q = !in_q
			} else if b == '\n' && !in_q && pos >= target {
				cut = pos + 1
				break
			}
			pos += 1
		}
		if cut < 0 || cut >= n {
			parts[made] = {from = cur, to = n}
			made += 1
			break
		}
		parts[made] = {from = cur, to = cut}
		made += 1
		cur = cut
	}
	return made
}

mock_dsv_unmarshal :: proc(
	src: []u8,
	target: ^$T,
	sep: u8 = ',',
	no_header := false,
	uopts := typed.Unmarshal_Options{},
	opts := tape.Options{},
	allocator := context.allocator,
) -> tape.Error {
	if opts.runner != nil && len(src) >= tape.PARALLEL_FROM && typed.parallel_list_ready(target, T, &MOCK_DSV_FMT, "csv", opts, uopts, allocator) {
		hdr := make([dynamic]tape.Token, 0, 16, context.temp_allocator)
		defer delete(hdr)
		from := 0
		hdr_ok := true
		if !no_header && len(src) > 0 {
			np, herr := mdsv_parse_row_tokens(src, 0, len(src), sep, .Key, &hdr)
			if herr != nil {
				hdr_ok = false
			} else {
				from = np
			}
		}
		if hdr_ok {
			parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
			want := tape.chunk_count(opts.runner, len(src) - from)
			n_parts := mdsv_split_rows(src, from, want, parts[:])
			if n_parts >= 2 {
				cfg := Mock_Dsv_Cfg{src = src, sep = sep, no_header = no_header, header = hdr[:]}
				if typed.read_parallel_list(
					src, target, T, &MOCK_DSV_FMT, &MOCK_RULES, "csv", opts, uopts, allocator,
					parts[:n_parts], typed.Cells_Reader, mdsv_walk_part, &cfg,
				) {
					return nil
				}
			}
		}
	}
	g_dsv_cfg = {src = src, sep = sep, no_header = no_header}
	return typed.read(src, target, T, &MOCK_DSV_FMT, "csv", opts, uopts, allocator, typed.Cells_Reader, mdsv_walk_serial)
}
