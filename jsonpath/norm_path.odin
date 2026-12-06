package jsonpath

import "base:runtime"
import "core:strings"
import "stury:lib/query"

// RFC 9535 §2.7 Normalized Paths: `$['a'][0]['b']` with strict single-quote escaping.

// One step along a normalized path during evaluation.
@(private)
Path_Seg_Kind :: enum u8 {
	Name,
	Index,
}

@(private)
Path_Seg :: struct {
	kind:    Path_Seg_Kind,
	key_val: query.Value, // `.Name` (held or borrowed string `query.Value`)
	index:   i64,         // `.Index` (always >= 0)
}

@(private = "file", require_results)
ensure_path_room :: #force_inline proc(b: ^strings.Builder, extra: int) -> runtime.Allocator_Error {
	need := len(b.buf) + extra
	if need > cap(b.buf) {
		reserve(&b.buf, max(cap(b.buf) * 2, need)) or_return
	}
	return nil
}

// Appends a normalized index segment (`[0]`) to `b`. Caller guarantees `idx >= 0`.
@(private, require_results)
append_norm_index :: #force_inline proc(b: ^strings.Builder, idx: i64) -> runtime.Allocator_Error {
	num_buf: [24]u8 = ---
	p := len(num_buf) - 1
	num_buf[p] = ']'
	u := u64(idx)
	for {
		p -= 1
		num_buf[p] = u8('0' + u % 10)
		u /= 10
		if u == 0 {
			break
		}
	}
	p -= 1
	num_buf[p] = '['
	n := len(num_buf) - p
	ensure_path_room(b, n) or_return
	cur_len := len(b.buf)
	non_zero_resize(&b.buf, cur_len + n)
	#no_bounds_check for i in 0 ..< n {
		b.buf[cur_len + i] = num_buf[p + i]
	}
	return nil
}

// Appends a normalized name segment (`['name']`) to `b`.
@(private, require_results)
append_norm_name :: #force_inline proc(b: ^strings.Builder, name: string) -> runtime.Allocator_Error {
	plain := true
	#no_bounds_check for i in 0 ..< len(name) {
		c := name[i]
		if c < 0x20 || c == '\'' || c == '\\' {
			plain = false
			break
		}
	}
	if plain {
		n := len(name)
		ensure_path_room(b, n + 4) or_return
		cur_len := len(b.buf)
		non_zero_resize(&b.buf, cur_len + n + 4)
		#no_bounds_check {
			b.buf[cur_len] = '['
			b.buf[cur_len + 1] = '\''
			copy(b.buf[cur_len + 2:], name)
			b.buf[cur_len + 2 + n] = '\''
			b.buf[cur_len + 3 + n] = ']'
		}
		return nil
	}
	return append_norm_name_escaped(b, name)
}

// Formats `segs` as an RFC 9535 §2.7 normalized path into `b` (clearing `b` first).
@(private, require_results)
format_norm_path :: proc(b: ^strings.Builder, segs: []Path_Seg) -> runtime.Allocator_Error {
	strings.builder_reset(b)
	append(&b.buf, '$') or_return
	for seg in segs {
		switch seg.kind {
		case .Index:
			append_norm_index(b, seg.index) or_return
		case .Name:
			append_norm_name(b, query.text_of(seg.key_val)) or_return
		}
	}
	return nil
}

// Writes `['name']` with RFC 9535 §2.7 `normal-single-quoted` escaping:
// `\b`, `\f`, `\n`, `\r`, `\t`, `\'`, `\\`, and `\u00xx` (lowercase hex) for other U+0000..U+001F.
// All other characters (including `"`, `/`, U+007F, and non-ASCII UTF-8) are written verbatim.
@(private = "file", cold, require_results)
append_norm_name_escaped :: proc(b: ^strings.Builder, name: string) -> runtime.Allocator_Error {
	@(rodata, static)
	HEX := "0123456789abcdef"
	append(&b.buf, "['") or_return
	start := 0
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if c >= 0x20 && c != '\'' && c != '\\' {
			continue
		}
		if i > start {
			append(&b.buf, name[start:i]) or_return
		}
		switch c {
		case '\b':
			append(&b.buf, `\b`) or_return
		case '\f':
			append(&b.buf, `\f`) or_return
		case '\n':
			append(&b.buf, `\n`) or_return
		case '\r':
			append(&b.buf, `\r`) or_return
		case '\t':
			append(&b.buf, `\t`) or_return
		case '\'':
			append(&b.buf, `\'`) or_return
		case '\\':
			append(&b.buf, `\\`) or_return
		case:
			// Remaining control characters U+0000..U+001F as `\u00xx` (lowercase hex).
			esc := [6]u8{'\\', 'u', '0', '0', HEX[(c >> 4) & 0xF], HEX[c & 0xF]}
			append(&b.buf, ..esc[:]) or_return
		}
		start = i + 1
	}
	if start < len(name) {
		append(&b.buf, name[start:]) or_return
	}
	append(&b.buf, "']") or_return
	return nil
}
