package engine

import "base:runtime"
import "core:compress"
import "core:strings"
import "core:unicode/utf8"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/sheet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

// Format detection by file path (extension with optional trailing compression suffix)
// and by content inspection (magic bytes / leading grammar heuristics).

Compression_Kind :: enum u8 {
	None,
	Gzip,
	Zstd,
	Zlib,
	Bzip2,
	Xz,
	Lz4,
	Brotli,
	Lzma,
	Lzip,
}

@(private = "file")
Comp_Suffix :: struct {
	ext:  string,
	kind: Compression_Kind,
}

@(private = "file", rodata)
COMP_SUFFIXES := [?]Comp_Suffix {
	{"gz", .Gzip}, {"gzip", .Gzip}, {"zst", .Zstd}, {"zstd", .Zstd},
	{"zlib", .Zlib}, {"bz2", .Bzip2}, {"xz", .Xz}, {"lz4", .Lz4},
	{"br", .Brotli}, {"lzma", .Lzma}, {"lz", .Lzip},
}

// Reports whether `data` starts with a real bzip2 stream header (`BZh[1-9]` followed by
// either the 6-byte block magic `1AY&SY` or the 6-byte end-of-stream magic `\x17rE8P\x90`).
@(private = "file")
is_bzip2_stream :: proc "contextless" (data: []u8) -> bool #no_bounds_check {
	if len(data) < 10 || data[0] != 'B' || data[1] != 'Z' || data[2] != 'h' || data[3] < '1' || data[3] > '9' {
		return false
	}
	block := data[4] == 0x31 && data[5] == 0x41 && data[6] == 0x59 && data[7] == 0x26 && data[8] == 0x53 && data[9] == 0x59
	eos := data[4] == 0x17 && data[5] == 0x72 && data[6] == 0x45 && data[7] == 0x38 && data[8] == 0x50 && data[9] == 0x90
	return block || eos
}

// Detects the compression container of `data` from magic bytes using `core:compress.which` plus RFC 8878 Zstd framing
// (including lookahead past Zstd/LZ4 skippable frames `0x184D2A50..0x184D2A5F`).
// When `allow_weak` is false, short/printable-ASCII-colliding headers (2-byte Zlib, 4-byte Lzip) are skipped.
detect_compression :: proc "contextless" (data: []u8, allow_weak := true) -> Compression_Kind {
	view := data
	// Skip up to 64 leading skippable frames (0x184D2A50..0x184D2A5F LE: 50..5F 2A 4D 18).
	for _ in 0 ..< 64 {
		if len(view) < 8 || view[1] != 0x2A || view[2] != 0x4D || view[3] != 0x18 || view[0] < 0x50 || view[0] > 0x5F {
			break
		}
		skip_len := u64(view[4]) | (u64(view[5]) << 8) | (u64(view[6]) << 16) | (u64(view[7]) << 24)
		if skip_len > u64(len(view) - 8) {
			break
		}
		view = view[8 + int(skip_len):]
	}
	if len(view) >= 4 && view[0] == 0x28 && view[1] == 0xB5 && view[2] == 0x2F && view[3] == 0xFD {
		return .Zstd
	}
	if len(view) >= 4 && view[0] == 0x04 && view[1] == 0x22 && view[2] == 0x4D && view[3] == 0x18 {
		return .Lz4
	}
	switch compress.which(data) {
	case .Gzip:       return .Gzip
	case .Zlib:       return .Zlib if allow_weak else .None
	case .BZip2:      return .Bzip2 if is_bzip2_stream(data) else .None
	case .LZ4_Frame:  return .Lz4
	case .XZ:         return .Xz
	case .LZMA_Alone: return .Lzma
	case .Lzip:       return .Lzip if (len(data) >= 6 && data[4] == 1) else .None
	case .Unknown:
	}
	return .None
}

@(private = "file")
path_ext_bounds :: proc "contextless" (path: string) -> (base_start, last_dot: int) {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			base_start = i + 1
			break
		}
	}
	last_dot = -1
	for i := len(path) - 1; i > base_start; i -= 1 {
		if path[i] == '.' {
			last_dot = i
			break
		}
	}
	return
}

// Strips a trailing compression suffix (case-insensitive) when preceded by another extension.
strip_compression_suffix :: proc "contextless" (path: string) -> (stripped: string, comp: Compression_Kind) {
	base_start, last_dot := path_ext_bounds(path)
	if last_dot <= base_start {
		return path, .None
	}
	ext := path[last_dot + 1:]
	for s in COMP_SUFFIXES {
		if ascii_eq_fold(ext, s.ext) {
			stem := path[:last_dot]
			_, inner_dot := path_ext_bounds(stem)
			is_dotenv := ascii_eq_fold(path[base_start:last_dot], ".env")
			return stem if (inner_dot > base_start || is_dotenv) else path, s.kind
		}
	}
	return path, .None
}

// Maps a file path (stripping known compression suffixes) to its `Format_Entry` and default `Framing`.
format_of_path :: proc "contextless" (path: string) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	clean, _ := strip_compression_suffix(path)
	base_start, dot := path_ext_bounds(clean)
	base := clean[base_start:]
	if ascii_eq_fold(base, "uv.lock") || ascii_eq_fold(base, "Cargo.lock") {
		if e, found := entry_of_id(.Toml_1_1); found {
			return e, e.default_framing, true
		}
	}
	if ascii_eq_fold(base, ".env") {
		if e, found := entry_of_id(.Dotenv); found {
			return e, e.default_framing, true
		}
	}
	if dot <= base_start || dot + 1 >= len(clean) {
		return {}, .Single, false
	}
	ext := clean[dot + 1:]
	for m in FORMAT_META {
		for candidate in m.extensions {
			if ascii_eq_fold(ext, candidate) {
				e, found := entry_of_id(m.id)
				if !found {
					return {}, .Single, false
				}
				f := json_framing_for_tag(ext, e.default_framing) if .Json_Tag_Framing in e.caps else e.default_framing
				return e, f, true
			}
		}
	}
	if len(base) > 5 && ascii_eq_fold(base[:5], ".env.") {
		if e, found := entry_of_id(.Dotenv); found {
			return e, e.default_framing, true
		}
	}
	return {}, .Single, false
}

// Detects the format and framing of `src` by inspecting magic bytes, UTF-8 validity, and leading structure.
detect_format :: proc(src: []u8, allocator := context.allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	if len(src) == 0 {
		return {}, .Single, false
	}
	if len(src) >= 12 && string(src[:4]) == "PAR1" && string(src[len(src) - 4:]) == "PAR1" {
		if parquet.validate(src, .Parquet, {}, allocator) == nil {
			return entry_of_detect(.Parquet, .Elements)
		}
	}
	if len(src) >= 16 && string(src[:6]) == "ARROW1" && string(src[len(src) - 6:]) == "ARROW1" {
		if arrow.validate(src, .File, {}, allocator) == nil {
			return entry_of_detect(.Arrow, .Elements)
		}
	}
	if len(src) >= 12 && src[0] == 0xFF && src[1] == 0xFF && src[2] == 0xFF && src[3] == 0xFF {
		if arrow.validate(src, .Stream, {}, allocator) == nil {
			return entry_of_detect(.Arrow_Stream, .Elements)
		}
	}
	if len(src) >= 22 && src[0] == 'P' && src[1] == 'K' && src[2] == 0x03 && src[3] == 0x04 {
		if sp, sok := sheet.detect(src, allocator); sok {
			return entry_of_detect(.Xlsx if sp == .Xlsx else .Ods, .Elements)
		}
	}
	bom := spell.bom_length(src)
	if bom == 0 && looks_binary_cbor(src) {
		if fr, cok := detect_cbor(src, allocator); cok {
			return entry_of_detect(.Cbor, fr)
		}
		if fr, mok := detect_msgpack(src, allocator); mok {
			return entry_of_detect(.Msgpack, fr)
		}
	}

	p := bom
	for p < len(src) && is_ascii_ws(src[p]) {
		p += 1
	}
	if p >= len(src) {
		return {}, .Single, false
	}

	first := src[p]
	if first == 0x1E {
		for sp in ([3]struct{id: Format_Id, js: json.Spec}{{.Json, .Json}, {.Jsonc, .Jsonc}, {.Json5, .Json5}}) {
			if valid_json_records(src, .Seq, sp.js, allocator) {
				return entry_of_detect(sp.id, .Seq)
			}
		}
	}

	if first == '<' {
		if looks_like_html(src[p:]) && html.validate(src, .Html, {}, allocator) == nil {
			return entry_of_detect(.Html, .Single)
		}
		if xml.validate(src, .Xml, {}, allocator) == nil {
			return entry_of_detect(.Xml, .Single)
		}
	}

	if (first == '%' || first == '-') && looks_like_yaml_marker(src[p:]) {
		if yaml.validate(src, .Yaml_1_2, {}, allocator) == nil {
			return entry_of_detect(.Yaml, yaml_framing(src, allocator))
		}
	}

	tried_json := false
	if first == '{' || (first == '/' && p + 1 < len(src) && (src[p + 1] == '/' || src[p + 1] == '*')) {
		tried_json = true
		if e, fr, hit := detect_json_family(src, allocator); hit {
			return e, fr, true
		}
	}

	tried_toml := false
	if first == '[' {
		tried_json = true
		if e, fr, hit := detect_json_family(src, allocator); hit {
			return e, fr, true
		}
		tried_toml = true
		if e, fr, hit := detect_toml(src, allocator); hit {
			return e, fr, true
		}
	}

	if first == '#' {
		tried_toml = true
		if e, fr, hit := detect_toml(src, allocator); hit {
			return e, fr, true
		}
	}

	if !tried_json && (first == '"' || first == '\'' || (first >= '0' && first <= '9') || first == '-' || first == '+' || first == '.' ||
	   first == 't' || first == 'f' || first == 'n' || first == 'I' || first == 'N') {
		tried_json = true
		if e, fr, hit := detect_json_family(src, allocator); hit {
			return e, fr, true
		}
	}

	if !tried_toml && looks_like_toml(src[p:]) {
		if e, fr, hit := detect_toml(src, allocator); hit {
			return e, fr, true
		}
	}

	if looks_like_hcl(src[p:]) && hcl.validate(src, .Hcl, {}, allocator) == nil {
		return entry_of_detect(.Hcl, .Single)
	}
	if looks_like_ini(src[p:]) && ini.validate(src, .Ini, {}, allocator) == nil {
		return entry_of_detect(.Ini, .Single)
	}
	if looks_like_dotenv(src[p:]) && dotenv.validate(src, .Dotenv, {}, allocator) == nil {
		return entry_of_detect(.Dotenv, .Single)
	}

	if dsv_id, hit := detect_dsv_spec(src[p:]); hit {
		if e, fr, ok_d := entry_of_detect(dsv_id, .Lines); ok_d && dsv.validate(src, e.spec.(dsv.Spec), {}, allocator) == nil {
			return e, fr, true
		}
	}

	if tried_json {
		return {}, .Single, false
	}
	return detect_json_family(src, allocator)
}

@(private = "file")
skip_leading_hash_lines :: proc "contextless" (s: []u8) -> []u8 {
	p := 0
	for p < len(s) {
		for p < len(s) && (s[p] == ' ' || s[p] == '\t' || s[p] == '\n' || s[p] == '\r') {
			p += 1
		}
		if p < len(s) && s[p] == '#' {
			for p < len(s) && s[p] != '\n' && s[p] != '\r' {
				p += 1
			}
			continue
		}
		break
	}
	return s[p:]
}

@(private = "file")
looks_like_hcl :: proc "contextless" (s: []u8) -> bool {
	n := len(s)
	p := 0
	saw_c_comment := false
	// Skip leading whitespace and `#`, `//`, `/* ... */` comments (even long license headers).
	for p < n {
		for p < n && (s[p] == ' ' || s[p] == '\t' || s[p] == '\n' || s[p] == '\r') {
			p += 1
		}
		if p >= n {
			return false
		}
		if s[p] == '#' {
			for p < n && s[p] != '\n' && s[p] != '\r' {
				p += 1
			}
			continue
		}
		if s[p] == '/' && p + 1 < n && s[p + 1] == '/' {
			saw_c_comment = true
			p += 2
			for p < n && s[p] != '\n' && s[p] != '\r' {
				p += 1
			}
			continue
		}
		if s[p] == '/' && p + 1 < n && s[p + 1] == '*' {
			saw_c_comment = true
			p += 2
			for p + 1 < n && !(s[p] == '*' && s[p + 1] == '/') {
				p += 1
			}
			if p + 1 >= n {
				return false
			}
			p += 2
			continue
		}
		break
	}
	if p >= n || s[p] == '{' || s[p] == '[' {
		return false
	}

	// Scan up to 4 KiB past leading comments, ignoring comment and string bodies so `{` inside
	// dotenv comments/strings/templates never triggers a false positive.
	limit := min(n, p + 4096)
	for p < limit {
		for p < limit && (s[p] == ' ' || s[p] == '\t' || s[p] == '\n' || s[p] == '\r') {
			p += 1
		}
		if p >= limit {
			break
		}
		if s[p] == '#' {
			for p < limit && s[p] != '\n' && s[p] != '\r' { p += 1 }
			continue
		}
		if s[p] == '/' && p + 1 < limit && s[p + 1] == '/' {
			saw_c_comment = true
			for p < limit && s[p] != '\n' && s[p] != '\r' { p += 1 }
			continue
		}
		if s[p] == '/' && p + 1 < limit && s[p + 1] == '*' {
			saw_c_comment = true
			p += 2
			for p + 1 < limit && !(s[p] == '*' && s[p + 1] == '/') { p += 1 }
			p = min(p + 2, limit)
			continue
		}
		c := s[p]
		is_ident_start := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
		if !is_ident_start {
			for p < limit && s[p] != '\n' && s[p] != '\r' { p += 1 }
			continue
		}
		for p < limit && ((s[p] >= 'a' && s[p] <= 'z') || (s[p] >= 'A' && s[p] <= 'Z') || (s[p] >= '0' && s[p] <= '9') || s[p] == '_' || s[p] == '-') {
			p += 1
		}
		for p < limit && (s[p] == ' ' || s[p] == '\t') { p += 1 }
		if p >= limit {
			break
		}
		if s[p] == '=' {
			p += 1
			for p < limit && (s[p] == ' ' || s[p] == '\t') { p += 1 }
			if p < limit {
				if saw_c_comment || s[p] == '{' || (s[p] == '<' && p + 1 < limit && s[p + 1] == '<') {
					return true
				}
				if p + 4 <= limit && string(s[p : p + 4]) == "null" &&
					(p + 4 == limit || s[p + 4] == ' ' || s[p + 4] == '\t' || s[p + 4] == '\n' || s[p + 4] == '\r' || s[p + 4] == '#' || s[p + 4] == '/') {
					return true
				}
			}
			// Skip remainder of this attribute value line, ignoring string contents.
			for p < limit && s[p] != '\n' && s[p] != '\r' {
				if s[p] == '"' {
					p += 1
					for p < limit && s[p] != '"' && s[p] != '\n' && s[p] != '\r' {
						if s[p] == '\\' && p + 1 < limit { p += 2; continue }
						p += 1
					}
					if p < limit && s[p] == '"' { p += 1 }
					continue
				}
				if s[p] == '#' || (s[p] == '/' && p + 1 < limit && s[p + 1] == '/') {
					if s[p] == '/' { saw_c_comment = true }
					for p < limit && s[p] != '\n' && s[p] != '\r' { p += 1 }
					break
				}
				p += 1
			}
			continue
		}
		// Block header candidate: `<ident> ( <ident> | "..." )* {` on one line.
		for p < limit && s[p] != '\n' && s[p] != '\r' {
			if s[p] == '{' {
				return true
			}
			if s[p] == ' ' || s[p] == '\t' {
				p += 1
				continue
			}
			if s[p] == '"' {
				p += 1
				for p < limit && s[p] != '"' && s[p] != '\n' && s[p] != '\r' {
					if s[p] == '\\' && p + 1 < limit { p += 2; continue }
					p += 1
				}
				if p < limit && s[p] == '"' {
					p += 1
					continue
				}
				break
			}
			if (s[p] >= 'a' && s[p] <= 'z') || (s[p] >= 'A' && s[p] <= 'Z') || s[p] == '_' {
				for p < limit && ((s[p] >= 'a' && s[p] <= 'z') || (s[p] >= 'A' && s[p] <= 'Z') || (s[p] >= '0' && s[p] <= '9') || s[p] == '_' || s[p] == '-') {
					p += 1
				}
				continue
			}
			break
		}
		for p < limit && s[p] != '\n' && s[p] != '\r' { p += 1 }
	}
	return false
}

@(private = "file")
looks_like_ini :: proc "contextless" (s: []u8) -> bool {
	body := skip_leading_hash_lines(s)
	if len(body) == 0 {
		return false
	}
	if body[0] == '[' || body[0] == ';' {
		return true
	}
	// Require `[` or `;` at the start of a line (after optional horizontal whitespace),
	// never mid-line, so YAML like `tags: [web]` is not mistaken for INI.
	limit := min(len(body), 1024)
	i := 0
	for i < limit {
		for i < limit && (body[i] == ' ' || body[i] == '\t') {
			i += 1
		}
		if i < limit && (body[i] == '[' || body[i] == ';') {
			return true
		}
		for i < limit && body[i] != '\n' && body[i] != '\r' {
			i += 1
		}
		for i < limit && (body[i] == '\n' || body[i] == '\r') {
			i += 1
		}
	}
	return false
}

@(private = "file")
looks_like_dotenv :: proc "contextless" (s: []u8) -> bool {
	body := skip_leading_hash_lines(s)
	if len(body) == 0 {
		return false
	}
	if len(body) >= 7 && string(body[:6]) == "export" && (body[6] == ' ' || body[6] == '\t') {
		return true
	}
	head := string(body[:min(len(body), 1024)])
	return strings.index_byte(head, '=') >= 0
}

@(private = "file")
entry_of_detect :: proc "contextless" (id: Format_Id, f: Framing) -> (Format_Entry, Framing, bool) {
	e, ok := entry_of_id(id)
	return e, f, ok
}

@(private = "file")
detect_toml :: proc(src: []u8, allocator: runtime.Allocator) -> (Format_Entry, Framing, bool) {
	if toml.validate(src, .Toml_1_1, {}, allocator) == nil {
		return entry_of_detect(.Toml_1_1, .Single)
	}
	if toml.validate(src, .Toml_1_0, {}, allocator) == nil {
		return entry_of_detect(.Toml_1_0, .Single)
	}
	return {}, .Single, false
}

@(private = "file")
is_ascii_ws :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

@(private = "file")
looks_binary_cbor :: proc "contextless" (src: []u8) -> bool #no_bounds_check {
	if len(src) == 0 {
		return false
	}
	for b in src[:min(len(src), 256)] {
		if b < 0x20 && b != '\t' && b != '\n' && b != '\r' && b != 0x0B && b != 0x0C && b != 0x1E {
			return true
		}
	}
	utf_len := min(len(src), 512)
	if utf_len < len(src) && (src[utf_len] & 0xC0) == 0x80 {
		for step in 1 ..= min(utf_len, 3) {
			b := src[utf_len - step]
			if b >= 0xC2 && b <= 0xF4 {
				seq_len := 2 if b < 0xE0 else (3 if b < 0xF0 else 4)
				if utf_len - step + seq_len > utf_len {
					utf_len -= step
				}
				break
			}
			if (b & 0xC0) != 0x80 {
				break
			}
		}
	}
	return !utf8.valid_string(string(src[:utf_len]))
}

@(private = "file")
detect_cbor :: proc(src: []u8, allocator: runtime.Allocator) -> (Framing, bool) {
	if cbor.validate(src, .Cbor, {}, allocator) == nil {
		return .Single, true
	}
	r := cbor.records_open(src, .Concatenated, .Cbor)
	defer tape.destroy_records(&r)
	if r.err != nil {
		return .Single, false
	}
	rec: [8]tape.Record
	n := cbor.records_validate(&r, rec[:], allocator)
	return .Concatenated, n == 0 && r.err == nil && r.index > 0
}

@(private = "file")
detect_msgpack :: proc(src: []u8, allocator: runtime.Allocator) -> (Framing, bool) {
	if msgpack.validate(src, .Msgpack, {}, allocator) == nil {
		return .Single, true
	}
	has_high := false
	for b in src[:min(len(src), 256)] {
		if b >= 0x80 {
			has_high = true
			break
		}
	}
	if !has_high {
		return .Single, false
	}
	r := msgpack.records_open(src, .Concatenated, .Msgpack)
	defer tape.destroy_records(&r)
	if r.err != nil {
		return .Single, false
	}
	rec: [8]tape.Record
	n := msgpack.records_validate(&r, rec[:], allocator)
	return .Concatenated, n == 0 && r.err == nil && r.index > 0
}

@(private = "file")
looks_like_html :: proc "contextless" (s: []u8) -> bool {
	if len(s) >= 14 && ascii_eq_fold(string(s[:14]), "<!doctype html") {
		return len(s) == 14 || is_ascii_ws(s[14]) || s[14] == '>'
	}
	if len(s) >= 5 && ascii_eq_fold(string(s[:5]), "<html") {
		return len(s) == 5 || is_ascii_ws(s[5]) || s[5] == '>' || s[5] == '/'
	}
	return false
}

@(private = "file")
looks_like_yaml_marker :: proc "contextless" (s: []u8) -> bool {
	if len(s) >= 6 && string(s[:5]) == "%YAML" && (s[5] == ' ' || s[5] == '\t') {
		return true
	}
	if len(s) >= 3 && s[0] == '-' && s[1] == '-' && s[2] == '-' {
		if len(s) == 3 || s[3] == '\n' || s[3] == '\r' {
			return true
		}
		if s[3] == ' ' || s[3] == '\t' {
			i := 3
			for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
				i += 1
			}
			return i >= len(s) || s[i] != '='
		}
	}
	return false
}

@(private = "file")
yaml_framing :: proc(src: []u8, allocator: runtime.Allocator) -> Framing {
	r := yaml.records_open(src, .Concatenated, .Yaml_1_2)
	defer tape.destroy_records(&r)
	if r.err != nil {
		return .Single
	}
	rec: [4]tape.Record
	_ = yaml.records_validate(&r, rec[:], allocator)
	return .Concatenated if r.index > 1 else .Single
}

@(private = "file")
detect_json_family :: proc(src: []u8, allocator: runtime.Allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	for b in src[:min(len(src), 64)] {
		if b == 0x1E && valid_json_records(src, .Seq, .Json, allocator) {
			return entry_of_detect(.Json, .Seq)
		}
	}
	specs := [3]struct{id: Format_Id, js: json.Spec}{{.Json, .Json}, {.Jsonc, .Jsonc}, {.Json5, .Json5}}
	for sp in specs {
		if json.validate(src, sp.js, {}, allocator) == nil {
			return entry_of_detect(sp.id, .Single)
		}
	}
	for fr in ([2]struct{tf: tape.Framing, f: Framing}{{.Lines, .Lines}, {.Concatenated, .Concatenated}}) {
		for sp in specs {
			if valid_json_records(src, fr.tf, sp.js, allocator) {
				return entry_of_detect(sp.id, fr.f)
			}
		}
	}
	return {}, .Single, false
}

@(private = "file")
valid_json_records :: proc(src: []u8, framing: tape.Framing, spec: json.Spec, allocator: runtime.Allocator) -> bool {
	r := json.records_open(src, framing, spec)
	defer tape.destroy_records(&r)
	if r.err != nil {
		return false
	}
	rec: [8]tape.Record
	n := json.records_validate(&r, rec[:], allocator)
	return n == 0 && r.err == nil && r.index > 0
}

@(private = "file")
looks_like_toml :: proc "contextless" (s: []u8) -> bool {
	line := string(s[:min(len(s), 1024)])
	in_q: u8
	for idx := 0; idx < len(line); idx += 1 {
		c := line[idx]
		if in_q == 0 {
			if c == '"' || c == '\'' {
				in_q = c
			} else if c == '=' || c == '[' {
				return true
			} else if c == '\n' {
				break
			}
		} else if c == in_q && (in_q == '\'' || idx == 0 || line[idx - 1] != '\\') {
			in_q = 0
		}
	}
	return strings.index_byte(line, '=') >= 0
}

@(private = "file")
detect_dsv_spec :: proc "contextless" (s: []u8) -> (id: Format_Id, ok: bool) {
	tabs, commas := 0, 0
	in_quote := false
	for c in s[:min(len(s), 4096)] {
		if c == '"' {
			in_quote = !in_quote
		} else if !in_quote {
			if c == '\t' {
				tabs += 1
			} else if c == ',' {
				commas += 1
			}
		}
	}
	if tabs > 0 && tabs >= commas {
		return .Tsv, true
	}
	if commas > 0 {
		return .Csv, true
	}
	return {}, false
}
