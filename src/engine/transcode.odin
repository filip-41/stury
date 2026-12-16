package engine

import "stury:formats/html"
import "stury:formats/xml"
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

// Detects a single-byte ASCII-superset encoding declared inside an XML declaration or HTML `<meta>` tag.
// When `spec` is nil, only checks inputs starting with `<?xml` or HTML-like markup (`<!doctype`, `<html`, `<head`,
// `<meta`, `<!--`).
detect_declared_encoding :: proc "contextless" (src: []u8, spec: Spec = nil) -> (enc: Encoding, ok: bool) {
	if len(src) == 0 {
		return .Auto, false
	}
	if spec != nil {
		e, eok := entry_of_spec(spec)
		if !eok {
			return .Auto, false
		}
		if e.family == .Xml {
			return xml.declared_encoding(src)
		}
		if e.family == .Html {
			return html.declared_encoding(src)
		}
		return .Auto, false
	}
	if len(src) >= 6 && string(src[:5]) == "<?xml" {
		return xml.declared_encoding(src)
	}
	i := 0
	for i < len(src) && is_ascii_ws(src[i]) {
		i += 1
	}
	if i < len(src) && starts_like_html(src[i:]) {
		return html.declared_encoding(src)
	}
	return .Auto, false
}

// Conditionally transcodes `src` to UTF-8.
// Known binary `spec`s are skipped unconditionally (even for explicit `enc != .Auto`).
// In `.Auto` mode, binary container magics (`PAR1`, `ARROW1`, `PK\x03\x04`, Arrow IPC stream) are skipped,
// and BOM-less inputs without `opts.replace_invalid` return `src` untouched unless XML/HTML declares a
// supported single-byte encoding (avoiding a redundant full-buffer scan and preserving magic-free binary formats such as
// CBOR/MessagePack; note MessagePack fixints matching a UTF-16/UTF-32 BOM require a known binary `spec`).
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
		if detect_binary_magic(src) != .None {
			return src, .Utf_8, false, {}
		}
		bom_enc, bom_len := encoding.detect_bom(src)
		if bom_len == 0 {
			if decl, dok := detect_declared_encoding(src, spec); dok && decl != .Utf_8 {
				return encoding.transcode_to_utf8(src, decl, opts, allocator)
			}
			if !opts.replace_invalid {
				return src, .Utf_8, false, {}
			}
		} else if bom_enc == .Utf_8 && !opts.replace_invalid {
			// Preserve a UTF-8 BOM on XML declaring a non-UTF-8 encoding so XML rejects the BOM conflict.
			is_xml := false
			if spec != nil {
				if e, ok := entry_of_spec(spec); ok && e.family == .Xml {
					is_xml = true
				}
			} else if len(src) >= bom_len + 6 && string(src[bom_len:bom_len + 5]) == "<?xml" {
				is_xml = true
			}
			if is_xml {
				if _, dok := xml.declared_encoding(src[bom_len:]); dok {
					return src, .Utf_8, false, {}
				}
			}
		}
	}
	return encoding.transcode_to_utf8(src, enc, opts, allocator)
}
