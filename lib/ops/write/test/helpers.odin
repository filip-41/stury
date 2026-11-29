package write_test

import "base:runtime"
import "core:io"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Format-free mock formats, document builder, custom io.Writer sinks, and short-return allocator for `lib/ops/write` tests.

// Format-defined spelling bit used by `MOCK_TAG_FMT` to spell a synthetic `"datetime"` tag without a `.Tag` fact span.
SPELLING_DATETIME :: u16(1 << 12)

// ---------------------------------------------------------------------------
// Mock text format (`dups = .Last`) and `.First` variant
// ---------------------------------------------------------------------------

// Mock escape convention when `SPELLING_DECODE` is set: `~n` -> `\n`, `~t` -> `\t`, `~~` -> `~`, `~c` -> `c`.
// For `.Bytes` with `SPELLING_DECODE`, each byte is XORed with `0x55` into `buf`.
mock_text_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	// Sentinel: `t.spelling` bit 13 signals an unspellable node (`room < 0`).
	if t.spelling & u16(1 << 13) != 0 {
		return -1
	}
	return int(t.n)
}

mock_text_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.spelling & u16(1 << 13) != 0 {
		return "", false
	}
	raw := src[t.lo:][:t.n]
	if len(buf) < len(raw) {
		return "", false
	}
	if t.kind == .Bytes {
		for b, i in raw {
			buf[i] = b ~ 0x55
		}
		return string(buf[:len(raw)]), true
	}
	out := 0
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '~' && i + 1 < len(raw) {
			i += 1
			switch raw[i] {
			case 'n': buf[out] = '\n'
			case 't': buf[out] = '\t'
			case:     buf[out] = raw[i]
			}
		} else {
			buf[out] = raw[i]
		}
		out += 1
	}
	return string(buf[:out]), true
}

mock_text_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	raw := src[t.lo:][:t.n]
	s := string(raw)
	switch s {
	case "NaN":       return {kind = .Float, bits = transmute(u64)math.nan_f64()}
	case "Infinity":  return {kind = .Float, bits = transmute(u64)math.inf_f64(1)}
	case "-Infinity": return {kind = .Float, bits = transmute(u64)math.inf_f64(-1)}
	case "wide_num":  return {kind = .Wide}
	case "oct_10":    return {kind = .Int, bits = transmute(u64)i64(8)}
	case "u64_max":   return {kind = .Uint, bits = max(u64)}
	case "f64_whole": return {kind = .Float, bits = transmute(u64)f64(2.0)}
	case "f64_frac":  return {kind = .Float, bits = transmute(u64)f64(1.25)}
	}
	if n, ok := spell.number_strict(src, t.lo, t.lo + u64(t.n)); ok {
		return n
	}
	return {kind = .Wide}
}

mock_decode_buf :: proc "contextless" (src: []u8, t: tape.Token, buf: []u8) -> []u8 {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return src[t.lo:][:t.n]
	}
	s, ok := mock_text_decode(src, t, buf, nil)
	return transmute([]u8)s if ok else nil
}

mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	ba: [256]u8 = ---
	bb: [256]u8 = ---
	a := mock_decode_buf(src, t, ba[:])
	b := mock_decode_buf(other, o, bb[:])
	return len(a) == len(b) && string(a) == string(b)
}

mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	buf: [256]u8 = ---
	return tape.text_hash(mock_decode_buf(src, t, buf[:]))
}

mock_tag_fact_name :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, kind: tape.Fact_Kind) -> (string, bool) {
	if kind == .Tag && doc.nodes[at].spelling & SPELLING_DATETIME != 0 {
		return "datetime", true
	}
	return "", false
}

@(rodata)
MOCK_TEXT_FMT := tape.Format {
	name      = "mock_text",
	id        = tape.Format_Id(200),
	facts     = {.Comment, .Comment_Inline, .Comment_Foot, .Tag},
	caps      = {},
	dups      = .Last,
	decode    = mock_text_decode,
	room      = mock_text_room,
	number    = mock_text_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_FIRST_FMT := tape.Format {
	name      = "mock_first",
	id        = tape.Format_Id(201),
	facts     = {.Comment, .Tag},
	caps      = {},
	dups      = .First,
	decode    = mock_text_decode,
	room      = mock_text_room,
	number    = mock_text_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_TAG_FMT := tape.Format {
	name      = "mock_tag",
	id        = tape.Format_Id(202),
	facts     = {.Comment, .Tag},
	caps      = {},
	dups      = .Last,
	decode    = mock_text_decode,
	room      = mock_text_room,
	number    = mock_text_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
	fact_name = mock_tag_fact_name,
}

// ---------------------------------------------------------------------------
// Synthetic tail-sliced scratch decoder format (pins `in_scratch` UAF/overwrite fix)
// ---------------------------------------------------------------------------

// Writes decoded text into the TAIL of `buf` (past byte 0) and overwrites the leading bytes with `'!'`
// so any caller checking `raw_data(s) == raw_data(w.scratch)` instead of range containment suffers overwrite/UAF.
tail_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	return int(t.n) + 16
}

tail_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	n := int(t.n)
	if len(buf) < n + 16 {
		return "", false
	}
	start := len(buf) - n
	for i in 0 ..< start {
		buf[i] = '!'
	}
	raw := src[t.lo:][:n]
	// Reverse bytes as a visible decode transformation.
	for i in 0 ..< n {
		buf[start + i] = raw[n - 1 - i]
	}
	return string(buf[start:]), true
}

@(rodata)
MOCK_TAIL_FMT := tape.Format {
	name      = "mock_tail",
	id        = tape.Format_Id(203),
	facts     = {},
	caps      = {},
	dups      = .Last,
	decode    = tail_decode,
	room      = tail_room,
	number    = mock_text_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// ---------------------------------------------------------------------------
// Synthetic binary format (`.Binary` in `caps`)
// ---------------------------------------------------------------------------

// Encodes numbers in `src` as a 1-byte tag followed by payload:
//   'I' + decimal i64 text -> `.Int`
//   'U' + decimal u64 text -> `.Uint`
//   'F' + decimal f64 text -> `.Float`
//   'N'                    -> NaN (`room == 0`, unspellable)
//   'P'                    -> +Inf (`room == 0`, unspellable)
//   'M'                    -> -Inf (`room == 0`, unspellable)
//   'W'                    -> unspellable wide (`room == -1`)
mock_bin_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.kind == .Number {
		if t.n == 0 {
			return 0
		}
		tag := src[t.lo]
		switch tag {
		case 'I', 'U', 'F': return write.NUMBER_ROOM
		case 'N', 'P', 'M': return 0
		case 'W':           return -1
		}
		return 0
	}
	return int(t.n)
}

mock_bin_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	if t.n == 0 {
		return {kind = .Wide}
	}
	tag := src[t.lo]
	payload := src[t.lo + 1 : t.lo + u64(t.n)]
	switch tag {
	case 'I', 'U', 'F':
		if n, ok := spell.number_strict(payload, 0, u64(len(payload))); ok {
			if tag == 'I' && n.kind == .Uint {
				return {kind = .Int, bits = n.bits}
			}
			return n
		}
	case 'N': return {kind = .Float, bits = transmute(u64)math.nan_f64()}
	case 'P': return {kind = .Float, bits = transmute(u64)math.inf_f64(1)}
	case 'M': return {kind = .Float, bits = transmute(u64)math.inf_f64(-1)}
	}
	return {kind = .Wide}
}

mock_bin_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.kind == .Number {
		if t.n < 2 {
			return "", false
		}
		n := mock_bin_number(src, t)
		if len(buf) < write.NUMBER_ROOM {
			return "", false
		}
		switch n.kind {
		case .Int:
			return string(buf[:spell.put_i64(&buf[0], i64(n.bits))]), true
		case .Uint:
			return string(buf[:spell.put_u64(&buf[0], n.bits)]), true
		case .Float:
			k, ok := spell.put_f64(&buf[0], transmute(f64)n.bits)
			return string(buf[:k]), ok
		case .Wide:
			return "", false
		}
	}
	return mock_text_decode(src, t, buf, nil)
}

mock_bin_fact_name :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, kind: tape.Fact_Kind) -> (string, bool) {
	if kind == .Tag && doc.nodes[at].spelling & SPELLING_DATETIME != 0 {
		return "timestamp", true
	}
	return "", false
}

@(rodata)
MOCK_BIN_FMT := tape.Format {
	name      = "mock_bin",
	id        = tape.Format_Id(204),
	facts     = {.Tag},
	caps      = {.Binary},
	dups      = .Last,
	decode    = mock_bin_decode,
	room      = mock_bin_room,
	number    = mock_bin_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
	fact_name = mock_bin_fact_name,
}

// ---------------------------------------------------------------------------
// Synthetic Document builder (zero format imports)
// ---------------------------------------------------------------------------

Doc_Builder :: struct {
	src:     [dynamic]u8,
	nodes:   [dynamic]tape.Node,
	facts:   [dynamic]tape.Fact,
	counts:  [dynamic]tape.Child_Count,
	present: tape.Facts,
	flags:   tape.Doc_Flags,
	format:  ^tape.Format,
	ext:     ^tape.Doc_Ext,
	alloc:   runtime.Allocator,
}

db_init :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil, allocator := context.allocator) {
	b^ = {format = fmt if fmt != nil else &MOCK_TEXT_FMT, alloc = allocator}
	b.src.allocator = allocator
	b.nodes.allocator = allocator
	b.facts.allocator = allocator
	b.counts.allocator = allocator
}

db_destroy :: proc(b: ^Doc_Builder) {
	delete(b.src)
	delete(b.nodes)
	delete(b.facts)
	delete(b.counts)
	if b.ext != nil {
		free(b.ext, b.alloc)
	}
	b^ = {}
}

db_doc :: proc(b: ^Doc_Builder) -> tape.Document {
	return {
		src       = b.src[:],
		nodes     = b.nodes[:],
		facts     = b.facts[:],
		counts    = b.counts[:],
		present   = b.present,
		flags     = b.flags,
		format    = b.format,
		ext       = b.ext,
		allocator = b.alloc,
	}
}

db_put_bytes :: proc(b: ^Doc_Builder, raw: []u8) -> (lo: u64, n: u32) {
	lo = u64(len(b.src))
	append(&b.src, ..raw)
	return lo, u32(len(raw))
}

db_put_str :: proc(b: ^Doc_Builder, s: string) -> (lo: u64, n: u32) {
	return db_put_bytes(b, transmute([]u8)s)
}

db_scalar :: proc(b: ^Doc_Builder, kind: tape.Kind, raw: string, role := tape.Role.Value, spelling := u16(0)) -> tape.Node_Index {
	lo, n := db_put_str(b, raw)
	idx := tape.Node_Index(len(b.nodes))
	append(&b.nodes, tape.Node{lo = lo, n = n, kind = kind, role = role, spelling = spelling})
	return idx
}

db_bytes :: proc(b: ^Doc_Builder, raw: []u8, role := tape.Role.Value, spelling := u16(0)) -> tape.Node_Index {
	lo, n := db_put_bytes(b, raw)
	idx := tape.Node_Index(len(b.nodes))
	append(&b.nodes, tape.Node{lo = lo, n = n, kind = .Bytes, role = role, spelling = spelling})
	return idx
}

db_open :: proc(b: ^Doc_Builder, kind: tape.Kind, role := tape.Role.Value, extra_spelling := u16(0)) -> tape.Node_Index {
	idx := tape.Node_Index(len(b.nodes))
	append(&b.nodes, tape.Node{lo = u64(len(b.src)), n = 1, kind = kind, role = role, spelling = extra_spelling})
	return idx
}

db_close :: proc(b: ^Doc_Builder, open_at: tape.Node_Index, children: int) {
	b.nodes[open_at].n = u32(len(b.nodes)) - u32(open_at)
	flags := b.nodes[open_at].spelling &~ tape.MAX_CHILDREN
	b.nodes[open_at].spelling = flags | u16(min(children, int(tape.MAX_CHILDREN)))
	if children >= int(tape.MAX_CHILDREN) {
		append(&b.counts, tape.Child_Count{node = open_at, count = u32(children)})
	}
}

db_fact :: proc(b: ^Doc_Builder, node: tape.Node_Index, kind: tape.Fact_Kind, raw: string, spelling := u16(0)) {
	lo, n := db_put_str(b, raw)
	append(&b.facts, tape.Fact{lo = lo, node = node, n = n, spelling = spelling, kind = kind})
	b.present += {kind}
}

// Builds a tabular document (single table at `ROOT`) with given header keys, rows of string/number cells, and duplicate policy.
db_build_table :: proc(
	b: ^Doc_Builder,
	headers: []string,
	rows: [][]string,
	dups := tape.Duplicates.Default,
	unique_keys := true,
	header_spelling := u16(0),
	cell_kind := tape.Kind.Plain,
) {
	root := db_open(b, .Array)
	for row in rows {
		r := db_open(b, .Object)
		for cell in row {
			db_scalar(b, cell_kind, cell)
		}
		db_close(b, r, len(row))
	}
	db_close(b, root, len(rows))

	keys := make([]tape.Node, len(headers), b.alloc)
	defer delete(keys, b.alloc)
	for h, i in headers {
		lo, n := db_put_str(b, h)
		keys[i] = tape.Node{lo = lo, n = n, kind = .Plain, role = .Key, spelling = header_spelling}
	}
	tables := [1]tape.Table{
		{
			node        = root,
			keys_lo     = 0,
			keys_n      = u32(len(keys)),
			first_row   = root + 1,
			unique_keys = b32(unique_keys),
		},
	}
	ext, err := tape.ext_make(nil, tape.Tabular_Ext{tables = tables[:], keys = keys, dups = dups}, b.alloc)
	assert(err == nil)
	b.ext = ext
}

// ---------------------------------------------------------------------------
// Custom io.Writer test sinks
// ---------------------------------------------------------------------------

Buf_Sink :: struct {
	data:          [dynamic]u8,
	max_chunk:     int,      // 0 = unlimited; >0 caps bytes accepted per `write` call
	fail_after:    int,      // <0 = never; >=0 returns `fail_err` once `len(data) >= fail_after`
	fail_err:      io.Error,
	short_write:   bool,     // returns `(0, .None)` to trigger `.Short_Write`
	invalid_write: bool,     // returns `(len(p) + 1, .None)` to trigger `.Invalid_Write`
	writes:        int,
}

buf_sink_init :: proc(s: ^Buf_Sink, allocator := context.allocator) {
	s^ = {fail_after = -1, fail_err = .EOF}
	s.data.allocator = allocator
}

buf_sink_destroy :: proc(s: ^Buf_Sink) {
	delete(s.data)
	s^ = {}
}

buf_sink_writer :: proc(s: ^Buf_Sink) -> io.Writer {
	return {procedure = buf_sink_proc, data = s}
}

@(private = "file")
buf_sink_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	_, _, _ = offset, whence, mode
	if mode != .Write {
		return 0, .Empty
	}
	s := (^Buf_Sink)(stream_data)
	s.writes += 1
	if s.short_write {
		return 0, .None
	}
	if s.invalid_write {
		return i64(len(p) + 1), .None
	}
	if s.fail_after >= 0 && len(s.data) >= s.fail_after {
		return 0, s.fail_err
	}
	take := len(p)
	if s.max_chunk > 0 && take > s.max_chunk {
		take = s.max_chunk
	}
	if s.fail_after >= 0 && len(s.data) + take > s.fail_after {
		take = s.fail_after - len(s.data)
	}
	append(&s.data, ..p[:take])
	return i64(take), .None
}

// ---------------------------------------------------------------------------
// Custom short-return allocator for testing `alloc_bytes` and `grow_buf` guards
// ---------------------------------------------------------------------------

Short_Mode :: enum u8 {
	Nil_Slice,       // returns `(nil, nil)`
	Short_Tiny,      // on resize, frees `old_memory` and returns a moved tiny slice (`< ROOM_MAX`)
	Short_Keep_Room, // on resize, frees `old_memory` and returns a slice of `ROOM_MAX` (`< requested size`)
}

Short_Allocator :: struct {
	backing:     runtime.Allocator,
	allow_first: int, // number of alloc/resize calls forwarded normally before returning short
	calls:       int,
	mode:        Short_Mode,
}

short_allocator :: proc(s: ^Short_Allocator) -> runtime.Allocator {
	return {procedure = short_alloc_proc, data = s}
}

@(private = "file")
short_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Short_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.calls += 1
		if s.calls > s.allow_first {
			switch s.mode {
			case .Nil_Slice:
				return nil, nil
			case .Short_Tiny:
				tiny := min(max(size / 2, 1), 64)
				if mode == .Resize || mode == .Resize_Non_Zeroed {
					_, _ = s.backing.procedure(s.backing.data, .Free, 0, alignment, old_memory, old_size, loc)
				}
				return s.backing.procedure(s.backing.data, .Alloc_Non_Zeroed, tiny, alignment, nil, 0, loc)
			case .Short_Keep_Room:
				kept := min(max(size - 1, write.ROOM_MAX), write.ROOM_MAX)
				if mode == .Resize || mode == .Resize_Non_Zeroed {
					_, _ = s.backing.procedure(s.backing.data, .Free, 0, alignment, old_memory, old_size, loc)
				}
				return s.backing.procedure(s.backing.data, .Alloc_Non_Zeroed, kept, alignment, nil, 0, loc)
			}
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
