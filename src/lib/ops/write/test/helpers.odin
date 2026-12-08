package write_test

import "base:runtime"
import "core:io"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import mt "stury:testkit/mock_tape"

// Format-free mock formats, document builder, custom io.Writer sinks, and short-return allocator for `lib/ops/write` tests.

// The spelling of a `.Datetime` string value of a document flagged `.Dates`, a tag with no `.Tag` fact span.
SPELLING_DATETIME :: tape.STYLE_DATED

// A mock text node whose spelling has this bit has no spelling (`room < 0`).
UNSPELLABLE :: u16(1 << 15)

// ---------------------------------------------------------------------------
// Mock text format (`dups = .Last`) and `.First` variant
// ---------------------------------------------------------------------------

// Mock escape convention when `SPELLING_DECODE` is set: `~n` -> `\n`, `~t` -> `\t`, `~~` -> `~`, `~c` -> `c`.
// For `.Bytes` with `SPELLING_DECODE`, each byte is XORed with `0x55` into `buf`.
mock_text_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.spelling & UNSPELLABLE != 0 {
		return -1
	}
	return int(t.n)
}

mock_text_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	if t.spelling & UNSPELLABLE != 0 {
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
	s := string(src[t.lo:][:t.n])
	if num, ok := mt.parse_special_float(s); ok {
		return num
	}
	switch s {
	case "wide_num":  return {kind = .Wide}
	case "oct_10":    return {kind = .Int, bits = transmute(u64)i64(8)}
	case "u64_max":   return {kind = .Uint, bits = max(u64)}
	case "f64_whole": return {kind = .Float, bits = transmute(u64)f64(2.0)}
	case "f64_frac":  return {kind = .Float, bits = transmute(u64)f64(1.25)}
	}
	return mt.number_strict(src, t)
}

mock_same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return mt.same_text_with(src, t, other, o, mock_text_decode, raw_if_undecoded = true, fallback_raw = false)
}

mock_key_hash :: proc "contextless" (src: []u8, t: tape.Token) -> u32 {
	return mt.key_hash_with(src, t, mock_text_decode, raw_if_undecoded = true)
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
}

// ---------------------------------------------------------------------------
// Synthetic tail-sliced scratch decoder format (pins `in_scratch` UAF/overwrite fix)
// ---------------------------------------------------------------------------

// Writes decoded text into the TAIL of `buf` (past byte 0) and overwrites the leading bytes with `'!'`
// so any caller checking `raw_data(s) == raw_data(w.scratch)` instead of range containment suffers overwrite/UAF.
tail_room :: proc "contextless" (_: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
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
		switch src[t.lo] {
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
		return mt.format_number(mock_bin_number(src, t), buf, write.NUMBER_ROOM)
	}
	return mock_text_decode(src, t, buf, nil)
}

@(rodata)
MOCK_BIN_FMT := tape.Format {
	name      = "mock_bin",
	id        = tape.Format_Id(204),
	facts     = {.Tag_Number},
	caps      = {.Binary},
	dups      = .Last,
	decode    = mock_bin_decode,
	room      = mock_bin_room,
	number    = mock_bin_number,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

// ---------------------------------------------------------------------------
// Synthetic Document builder (thin wrappers over `test/mock_tape`)
// ---------------------------------------------------------------------------

Doc_Builder  :: mt.Doc_Builder
db_destroy   :: mt.destroy
db_put_bytes :: mt.put_bytes
db_put_str   :: mt.put_str
db_scalar    :: mt.scalar
db_bytes     :: mt.bytes
db_fact      :: mt.fact

db_init :: proc(b: ^Doc_Builder, fmt: ^tape.Format = nil, allocator := context.allocator) {
	mt.init(b, fmt if fmt != nil else &MOCK_TEXT_FMT, {}, allocator)
}

db_doc :: proc(b: ^Doc_Builder) -> tape.Document {
	return mt.doc(b)
}

db_open :: proc(b: ^Doc_Builder, kind: tape.Kind, role := tape.Role.Value, extra_spelling := u16(0)) -> tape.Node_Index {
	return mt.open(b, kind, role, extra_spelling)
}

db_close :: proc(b: ^Doc_Builder, open_at: tape.Node_Index, children: int) {
	mt.close(b, open_at, children)
}

db_build_table :: proc(
	b: ^Doc_Builder,
	headers: []string,
	rows: [][]string,
	dups := tape.Duplicates.Default,
	unique_keys := true,
	header_spelling := u16(0),
	cell_kind := tape.Kind.Plain,
) {
	mt.build_table(b, headers, rows, {
		dups            = dups,
		unique_keys     = unique_keys,
		header_spelling = header_spelling,
		key_kind        = .Plain,
		cell_kind       = cell_kind,
	})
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
