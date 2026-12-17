package jsonpath

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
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

@(private, require_results)
ensure_path_room :: #force_inline proc(b: ^strings.Builder, extra: int) -> runtime.Allocator_Error {
	need := len(b.buf) + extra
	if need > cap(b.buf) {
		reserve(&b.buf, max(cap(b.buf) * 2, need)) or_return
	}
	return nil
}

@(private, require_results)
path_begin :: #force_inline proc(b: ^strings.Builder) -> runtime.Allocator_Error {
	strings.builder_reset(b)
	_, err := append(&b.buf, '$')
	return err
}

@(private)
name_is_plain :: #force_inline proc "contextless" (name: string) -> bool {
	#no_bounds_check for i in 0 ..< len(name) {
		c := name[i]
		if c < 0x20 || c == '\'' || c == '\\' {
			return false
		}
	}
	return true
}

// Caller guarantees `idx >= 0`. `spell.put_u64` requires >= 24 writable bytes at `dst`.
@(private, require_results)
append_norm_index :: #force_inline proc(b: ^strings.Builder, idx: i64) -> runtime.Allocator_Error {
	ensure_path_room(b, 26) or_return
	cur_len := len(b.buf)
	#no_bounds_check {
		dst := raw_data(b.buf)[cur_len:]
		dst[0] = '['
		digits := spell.put_u64(dst[1:], u64(idx))
		dst[1 + digits] = ']'
		non_zero_resize(&b.buf, cur_len + digits + 2)
	}
	return nil
}

@(private, require_results)
append_norm_name :: #force_inline proc(b: ^strings.Builder, name: string) -> runtime.Allocator_Error {
	if name_is_plain(name) {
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
	path_begin(b) or_return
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

// Writes `['name']` with RFC 9535 §2.7 `normal-single-quoted` escaping.
@(private = "file", cold, require_results)
append_norm_name_escaped :: proc(b: ^strings.Builder, name: string) -> runtime.Allocator_Error {
	append(&b.buf, '[') or_return
	spell.append_quoted_escaped(&b.buf, name, '\'', escape_del = false, emit_quotes = true) or_return
	append(&b.buf, ']') or_return
	return nil
}
