package engine

import "stury:lib/base/encoding"

// Input character encoding detection and UTF-8 transcoding wired into the engine pipeline.

Encoding             :: encoding.Encoding
Transcode_Error_Kind :: encoding.Error_Kind
Transcode_Error      :: encoding.Error
Transcode_Options    :: encoding.Options

parse_encoding      :: encoding.parse_encoding
encoding_name       :: encoding.encoding_name
detect_bom          :: encoding.detect_bom
resolve_bom         :: encoding.resolve_bom
transcode_to_utf8   :: encoding.transcode_to_utf8
transcode_from_utf8 :: encoding.transcode_from_utf8

@(private = "file")
has_binary_magic :: proc "contextless" (src: []u8) -> bool {
	if len(src) >= 4 && src[0] == 'P' && src[1] == 'A' && src[2] == 'R' && src[3] == '1' {
		return true
	}
	if len(src) >= 6 && src[0] == 'A' && src[1] == 'R' && src[2] == 'R' && src[3] == 'O' && src[4] == 'W' && src[5] == '1' {
		return true
	}
	if len(src) >= 4 && src[0] == 'P' && src[1] == 'K' && src[2] == 0x03 && src[3] == 0x04 {
		return true
	}
	if len(src) >= 4 && src[0] == 0xFF && src[1] == 0xFF && src[2] == 0xFF && src[3] == 0xFF {
		return true
	}
	return false
}

// Conditionally transcodes `src` to UTF-8.
// Known binary `spec`s are skipped unconditionally (even for explicit `enc != .Auto`).
// In `.Auto` mode, binary container magics (`PAR1`, `ARROW1`, `PK\x03\x04`, Arrow IPC stream) are skipped,
// and BOM-less inputs without `opts.replace_invalid` return `src` untouched (avoiding a redundant full-buffer
// scan and preserving magic-free binary formats such as CBOR/MessagePack; note MessagePack fixints matching
// a UTF-16/UTF-32 BOM require a known binary `spec`).
// When `owned` is true, caller frees `out` with `delete(out, allocator)`.
@(require_results)
maybe_transcode_to_utf8 :: proc(
	src: []u8,
	spec: Spec = nil,
	enc: Encoding = .Auto,
	opts := Transcode_Options{},
	allocator := context.allocator,
) -> (
	out: []u8,
	detected: Encoding,
	owned: bool,
	err: Transcode_Error,
) {
	if len(src) == 0 {
		return src, .Utf_8, false, {}
	}
	if spec != nil {
		if e, ok := entry_of_spec(spec); ok && e.binary {
			return src, .Utf_8, false, {}
		}
	}
	if enc == .Auto {
		if has_binary_magic(src) {
			return src, .Utf_8, false, {}
		}
		_, bom_len := encoding.detect_bom(src)
		if bom_len == 0 && !opts.replace_invalid {
			return src, .Utf_8, false, {}
		}
	}
	return encoding.transcode_to_utf8(src, enc, opts, allocator)
}
