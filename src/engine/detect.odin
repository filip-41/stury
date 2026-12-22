package engine

import "base:runtime"
import "core:compress"
import "core:compress/bzip2"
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
import "stury:formats/lua"
import "stury:lib/base/spell"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/properties"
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
	magic := (u64(data[4]) << 40) | (u64(data[5]) << 32) | (u64(data[6]) << 24) |
		(u64(data[7]) << 16) | (u64(data[8]) << 8) | u64(data[9])
	return magic == bzip2.BLOCK_MAGIC || magic == bzip2.END_MAGIC
}

// Detects the compression container of `data` from magic bytes using `core:compress.which` plus RFC 8878 Zstd framing
// (including lookahead past Zstd/LZ4 skippable frames `0x184D2A50..0x184D2A5F`).
// When `allow_weak` is false, short/printable-ASCII-colliding headers (2-byte Zlib) are skipped.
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
		if spell.ascii_eq_fold(ext, s.ext) {
			stem := path[:last_dot]
			_, inner_dot := path_ext_bounds(stem)
			is_dotenv := spell.ascii_eq_fold(path[base_start:last_dot], ".env")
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
	if spell.ascii_eq_fold(base, "uv.lock") || spell.ascii_eq_fold(base, "Cargo.lock") {
		if e, found := entry_of_id(.Toml_1_1); found {
			return e, e.default_framing, true
		}
	}
	if spell.ascii_eq_fold(base, ".env") {
		if e, found := entry_of_id(.Dotenv); found {
			return e, e.default_framing, true
		}
	}
	if dot <= base_start || dot + 1 >= len(clean) {
		return {}, .Single, false
	}
	if e, f, found := format_and_framing_by_ext(clean[dot + 1:]); found {
		return e, f, true
	}
	if len(base) > 5 && spell.ascii_eq_fold(base[:5], ".env.") {
		if e, found := entry_of_id(.Dotenv); found {
			return e, e.default_framing, true
		}
	}
	return {}, .Single, false
}

@(private)
Binary_Magic :: enum u8 {
	None,
	Parquet,
	Arrow_File,
	Arrow_Stream,
	Zip,
	Bstury,
}

@(private)
detect_binary_magic :: proc "contextless" (src: []u8) -> Binary_Magic {
	if len(src) >= 4 {
		if len(src) >= 8 && string(src[:8]) == "BSTURY\r\n" { return .Bstury }
		if string(src[:4]) == "PAR1" { return .Parquet }
		if len(src) >= 6 && string(src[:6]) == "ARROW1" { return .Arrow_File }
		if src[0] == 'P' && src[1] == 'K' && src[2] == 0x03 && src[3] == 0x04 { return .Zip }
		if src[0] == 0xFF && src[1] == 0xFF && src[2] == 0xFF && src[3] == 0xFF { return .Arrow_Stream }
	}
	return .None
}

@(private = "file")
detect_sheet_zip :: proc(src: []u8, allocator: runtime.Allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	if len(src) >= 22 {
		if sp, sok := sheet.detect(src, allocator); sok {
			return entry_of_detect(.Xlsx if sp == .Xlsx else .Ods, .Elements)
		}
	}
	return {}, .Single, false
}

// Detects the format and framing of `src` by inspecting magic bytes, UTF-8 validity, and leading structure.
detect_format :: proc(src: []u8, allocator := context.allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	if len(src) == 0 {
		return {}, .Single, false
	}
	switch detect_binary_magic(src) {
	case .Parquet:
		if len(src) >= 12 && string(src[len(src) - 4:]) == "PAR1" && parquet.validate(src, .Parquet, {}, allocator) == nil {
			return entry_of_detect(.Parquet, .Elements)
		}
	case .Arrow_File:
		if len(src) >= 16 && string(src[len(src) - 6:]) == "ARROW1" && arrow.validate(src, .File, {}, allocator) == nil {
			return entry_of_detect(.Arrow, .Elements)
		}
	case .Arrow_Stream:
		if len(src) >= 12 && arrow.validate(src, .Stream, {}, allocator) == nil {
			return entry_of_detect(.Arrow_Stream, .Elements)
		}
	case .Zip:
		if e, fr, sok := detect_sheet_zip(src, allocator); sok {
			return e, fr, true
		}
	case .Bstury:
		if _, perr := bstury.peek_prefix(src); perr.kind == .None {
			return entry_of_detect(.Bstury, .Concatenated)
		}
	case .None:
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
		if e, fr, hit := detect_json_seq(src, allocator); hit {
			return e, fr, true
		}
	}

	if first == '<' {
		if looks_like_html(src[p:]) && probe_validate_html(src, src[p:], truncated = false, allocator = allocator) {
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
		if prefer_dotenv_over_toml(src[p:]) && dotenv.validate(src, .Dotenv, {}, allocator) == nil {
			return entry_of_detect(.Dotenv, .Single)
		}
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
		if prefer_dotenv_over_toml(src[p:]) && dotenv.validate(src, .Dotenv, {}, allocator) == nil {
			return entry_of_detect(.Dotenv, .Single)
		}
		if e, fr, hit := detect_toml(src, allocator); hit {
			return e, fr, true
		}
	}

	if looks_like_lua(src[p:]) && lua.validate(src, .Lua, {}, allocator) == nil {
		return entry_of_detect(.Lua, .Single)
	}
	if looks_like_hcl(src[p:]) && hcl.validate(src, .Hcl, {}, allocator) == nil {
		return entry_of_detect(.Hcl, .Single)
	}
	if looks_like_ini(src[p:]) && ini.validate(src, .Ini, {}, allocator) == nil {
		return entry_of_detect(.Ini, .Single)
	}
	if !looks_like_properties(src[p:]) && looks_like_dotenv(src[p:]) && dotenv.validate(src, .Dotenv, {}, allocator) == nil {
		return entry_of_detect(.Dotenv, .Single)
	}

	yaml_body := skip_leading_hash_lines(src[p:])
	if len(yaml_body) > 0 && (looks_like_yaml_marker(yaml_body) || probe_looks_like_kv_line(yaml_body, toml = false) || probe_looks_like_yaml_seq(yaml_body)) {
		if yaml.validate(src, .Yaml_1_2, {}, allocator) == nil {
			return entry_of_detect(.Yaml, yaml_framing(src, allocator))
		}
	}

	if !(tried_json && (first == '[' || first == '{')) {
		if dsv_id, hit := detect_dsv_spec(src[p:]); hit {
			if e, fr, ok_d := entry_of_detect(dsv_id, .Lines); ok_d && dsv.validate(src, e.spec.(dsv.Spec), {}, allocator) == nil {
				return e, fr, true
			}
		}
	}

	if !(tried_json && (first == '[' || first == '{')) && looks_like_properties(src[p:]) && properties.validate(src, .Properties, {}, allocator) == nil {
		return entry_of_detect(.Properties, .Single)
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
is_hcl_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

@(private = "file")
is_hcl_ident_char :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_hcl_ident_start(c) || (c >= '0' && c <= '9') || c == '-'
}

@(private = "file")
hcl_skip_ws_comments :: proc "contextless" (s: []u8, p, limit: int, saw_c_comment: ^bool) -> (next: int, closed: bool) {
	i := p
	for i < limit {
		for i < limit && is_ascii_ws(s[i]) { i += 1 }
		if i >= limit { return i, true }
		if s[i] == '#' {
			for i < limit && s[i] != '\n' && s[i] != '\r' { i += 1 }
			continue
		}
		if s[i] == '/' && i + 1 < limit && s[i + 1] == '/' {
			saw_c_comment^ = true
			i += 2
			for i < limit && s[i] != '\n' && s[i] != '\r' { i += 1 }
			continue
		}
		if s[i] == '/' && i + 1 < limit && s[i + 1] == '*' {
			saw_c_comment^ = true
			i += 2
			for i + 1 < limit && !(s[i] == '*' && s[i + 1] == '/') { i += 1 }
			if i + 1 >= limit { return limit, false }
			i += 2
			continue
		}
		break
	}
	return i, true
}

@(private = "file")
hcl_skip_line_quote :: proc "contextless" (s: []u8, p, limit: int) -> (next: int, closed: bool) {
	i := p + 1
	for i < limit && s[i] != '"' && s[i] != '\n' && s[i] != '\r' {
		if s[i] == '\\' && i + 1 < limit { i += 2; continue }
		i += 1
	}
	if i < limit && s[i] == '"' { return i + 1, true }
	return i, false
}

@(private = "file")
looks_like_hcl :: proc "contextless" (s: []u8) -> bool {
	n := len(s)
	saw_c_comment := false
	// Skip leading whitespace and `#`, `//`, `/* ... */` comments (even long license headers).
	p, closed := hcl_skip_ws_comments(s, 0, n, &saw_c_comment)
	if !closed || p >= n || s[p] == '{' || s[p] == '[' {
		return false
	}

	// Scan up to 4 KiB past leading comments, ignoring comment and string bodies so `{` inside
	// dotenv comments/strings/templates never triggers a false positive.
	limit := min(n, p + 4096)
	for p < limit {
		p, _ = hcl_skip_ws_comments(s, p, limit, &saw_c_comment)
		if p >= limit { break }
		if !is_hcl_ident_start(s[p]) {
			for p < limit && s[p] != '\n' && s[p] != '\r' { p += 1 }
			continue
		}
		for p < limit && is_hcl_ident_char(s[p]) { p += 1 }
		for p < limit && is_hws(s[p]) { p += 1 }
		if p >= limit { break }
		if s[p] == '=' {
			p += 1
			for p < limit && is_hws(s[p]) { p += 1 }
			if p < limit {
				if saw_c_comment || s[p] == '{' || (s[p] == '<' && p + 1 < limit && s[p + 1] == '<') {
					return true
				}
				if p + 4 <= limit && string(s[p : p + 4]) == "null" &&
					(p + 4 == limit || is_ascii_ws(s[p + 4]) || s[p + 4] == '#' || s[p + 4] == '/') {
					return true
				}
			}
			// Skip remainder of this attribute value line, ignoring string contents.
			for p < limit && s[p] != '\n' && s[p] != '\r' {
				if s[p] == '"' {
					p, _ = hcl_skip_line_quote(s, p, limit)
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
			if s[p] == '{' { return true }
			if is_hws(s[p]) { p += 1; continue }
			if s[p] == '"' {
				q_next, q_ok := hcl_skip_line_quote(s, p, limit)
				p = q_next
				if q_ok { continue }
				break
			}
			if is_hcl_ident_start(s[p]) {
				for p < limit && is_hcl_ident_char(s[p]) { p += 1 }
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
looks_like_lua :: proc "contextless" (s: []u8) -> bool #no_bounds_check {
	n := len(s)
	if n == 0 {
		return false
	}
	// Line-1 shebang referencing lua.
	if n >= 5 && s[0] == '#' && s[1] == '!' {
		eol := min(n, 128)
		for i in 2 ..< eol {
			if s[i] == '\n' || s[i] == '\r' { eol = i; break }
		}
		line := string(s[2:eol])
		for i := 0; i + 3 <= len(line); i += 1 {
			if spell.ascii_eq_fold(line[i:i + 3], "lua") {
				return true
			}
		}
		return false
	}
	// Skip leading `--` line comments (never `---`, which is a YAML document marker) and block comments.
	p := 0
	saw_dash_comment := false
	for p < n {
		for p < n && (s[p] == ' ' || s[p] == '\t' || s[p] == '\n' || s[p] == '\r') {
			p += 1
		}
		if p + 1 < n && s[p] == '-' && s[p + 1] == '-' {
			if p + 2 < n && s[p + 2] == '-' {
				return false
			}
			saw_dash_comment = true
			p += 2
			if p < n && s[p] == '[' {
				if end, matched := scan_lua_long_close(s, p); matched {
					p = end
					continue
				}
			}
			for p < n && s[p] != '\n' {
				p += 1
			}
			continue
		}
		break
	}
	if p >= n {
		return false // comment-only input must not be stolen as Lua
	}
	rest := s[p:]
	if len(rest) >= 7 && string(rest[:6]) == "return" && (rest[6] == ' ' || rest[6] == '\t' || rest[6] == '\n' || rest[6] == '\r' || rest[6] == '{') {
		return true
	}
	if saw_dash_comment && ((rest[0] >= 'A' && rest[0] <= 'Z') || (rest[0] >= 'a' && rest[0] <= 'z') || rest[0] == '_') {
		q := 1
		for q < len(rest) && ((rest[q] >= 'A' && rest[q] <= 'Z') || (rest[q] >= 'a' && rest[q] <= 'z') || (rest[q] >= '0' && rest[q] <= '9') || rest[q] == '_') {
			q += 1
		}
		for q < len(rest) && (rest[q] == ' ' || rest[q] == '\t') {
			q += 1
		}
		if q < len(rest) && rest[q] == '=' && (q + 1 >= len(rest) || rest[q + 1] != '=') {
			return true
		}
	}
	return false
}

@(private = "file")
looks_like_properties :: proc "contextless" (s: []u8) -> bool #no_bounds_check {
	n := len(s)
	if n == 0 {
		return false
	}
	limit := min(n, 512)
	i := 0
	saw_bang_comment := false
	saw_prop_entry := false
	for i < limit {
		for i < limit && (s[i] == ' ' || s[i] == '\t' || s[i] == '\f' || s[i] == '\r' || s[i] == '\n') {
			i += 1
		}
		if i >= limit {
			break
		}
		if s[i] == '#' {
			for i < limit && s[i] != '\n' {
				i += 1
			}
			continue
		}
		if s[i] == '!' {
			// Reject YAML tags (`!tag`, `!!str`, `!foo bar`) — Java bang comments start with `! `, `!\t`, or bare `!`.
			if i + 1 < limit && s[i + 1] != ' ' && s[i + 1] != '\t' && s[i + 1] != '\r' && s[i + 1] != '\n' {
				return false
			}
			saw_bang_comment = true
			for i < limit && s[i] != '\n' {
				i += 1
			}
			continue
		}
		// Reject JSON / XML / HTML / TOML table headers.
		if s[i] == '{' || s[i] == '[' || s[i] == '<' {
			return false
		}
		line_lo := i
		saw_esc := false
		saw_u_esc := false
		saw_eq_colon := false
		for i < limit && s[i] != '\n' && s[i] != '\r' {
			if s[i] == '\\' && i + 1 < limit {
				nx := s[i + 1]
				if nx == 'u' {
					saw_u_esc = true
				}
				if nx == '=' || nx == ':' || nx == ' ' || nx == 't' || nx == 'n' || nx == 'r' || nx == 'f' || nx == '\\' {
					saw_esc = true
				}
				i += 2
				continue
			}
			if (s[i] == '=' || s[i] == ':') && i > line_lo {
				saw_eq_colon = true
			}
			i += 1
		}
		if saw_eq_colon {
			saw_prop_entry = true
			if saw_bang_comment || saw_esc || saw_u_esc {
				return true
			}
		} else {
			return false
		}
	}
	return saw_bang_comment && saw_prop_entry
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
	return {}, .Single, false
}

// Backs `end` off any split multi-byte UTF-8 sequence when slicing a prefix of `src`.
@(private = "file")
utf8_floor_end :: proc "contextless" (src: []u8, end, min_pos: int) -> int #no_bounds_check {
	if end >= len(src) { return end }
	res := end
	for backed := 0; backed < 3 && res > min_pos && (src[res] & 0xC0) == 0x80; backed += 1 {
		res -= 1
	}
	return res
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
	utf_len := utf8_floor_end(src, min(len(src), 512), 0)
	return !utf8.valid_string(string(src[:utf_len]))
}

@(private = "file")
valid_records_8 :: proc(
	src: []u8,
	framing: tape.Framing,
	spec: $S,
	$open_fn: proc(src: []u8, framing: tape.Framing, spec: S, opts: tape.Options, path: []tape.Step) -> $R,
	$val_fn: proc(r: ^R, out: []tape.Record, allocator: runtime.Allocator) -> int,
	allocator: runtime.Allocator,
) -> bool {
	r := open_fn(src, framing, spec, {}, nil)
	defer tape.destroy_records(&r)
	if r.err != nil {
		return false
	}
	rec: [8]tape.Record
	n := val_fn(&r, rec[:], allocator)
	return n == 0 && r.err == nil && r.index > 0
}

@(private = "file")
detect_cbor :: proc(src: []u8, allocator: runtime.Allocator) -> (Framing, bool) {
	if cbor.validate(src, .Cbor, {}, allocator) == nil {
		return .Single, true
	}
	return .Concatenated, valid_records_8(src, .Concatenated, cbor.Spec.Cbor, cbor.records_open, cbor.records_validate, allocator)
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
	return .Concatenated, valid_records_8(src, .Concatenated, msgpack.Spec.Msgpack, msgpack.records_open, msgpack.records_validate, allocator)
}

@(private = "file")
looks_like_html :: proc "contextless" (s: []u8) -> bool {
	if len(s) >= 14 && spell.ascii_eq_fold(string(s[:14]), "<!doctype html") {
		return len(s) == 14 || is_ascii_ws(s[14]) || s[14] == '>'
	}
	if len(s) >= 5 && spell.ascii_eq_fold(string(s[:5]), "<html") {
		return len(s) == 5 || is_ascii_ws(s[5]) || s[5] == '>' || s[5] == '/'
	}
	return false
}

@(private)
starts_like_html :: proc "contextless" (s: []u8) -> bool {
	if len(s) < 4 || s[0] != '<' {
		return false
	}
	t := string(s)
	return t[:4] == "<!--" ||
		(len(t) >= 5 && (spell.ascii_eq_fold(t[:5], "<html") || spell.ascii_eq_fold(t[:5], "<head") || spell.ascii_eq_fold(t[:5], "<meta"))) ||
		(len(t) >= 9 && spell.ascii_eq_fold(t[:9], "<!doctype"))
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
JSON_DETECT_SPECS :: [3]struct{id: Format_Id, js: json.Spec}{{.Json, .Json}, {.Jsonc, .Jsonc}, {.Json5, .Json5}}

@(private = "file")
detect_json_seq :: proc(src: []u8, allocator: runtime.Allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	for sp in JSON_DETECT_SPECS {
		if valid_json_records(src, .Seq, sp.js, allocator) {
			return entry_of_detect(sp.id, .Seq)
		}
	}
	return {}, .Single, false
}

@(private = "file")
detect_json_family :: proc(src: []u8, allocator: runtime.Allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	for b in src[:min(len(src), 64)] {
		if b == 0x1E {
			if e, fr, hit := detect_json_seq(src, allocator); hit { return e, fr, true }
			break
		}
	}
	for sp in JSON_DETECT_SPECS {
		if json.validate(src, sp.js, {}, allocator) == nil {
			return entry_of_detect(sp.id, .Single)
		}
	}
	for fr in ([2]struct{tf: tape.Framing, f: Framing}{{.Lines, .Lines}, {.Concatenated, .Concatenated}}) {
		for sp in JSON_DETECT_SPECS {
			if valid_json_records(src, fr.tf, sp.js, allocator) {
				return entry_of_detect(sp.id, fr.f)
			}
		}
	}
	return {}, .Single, false
}

@(private = "file")
valid_json_records :: proc(src: []u8, framing: tape.Framing, spec: json.Spec, allocator: runtime.Allocator) -> bool {
	return valid_records_8(src, framing, spec, json.records_open, json.records_validate, allocator)
}

@(private = "file")
is_toml_key_char :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.'
}

@(private = "file")
looks_like_toml :: proc "contextless" (s: []u8) -> bool {
	line := s[:min(len(s), 1024)]
	in_q: u8
	for i := 0; i < len(line); i += 1 {
		c := line[i]
		if in_q == 0 {
			if c == '"' || c == '\'' {
				in_q = c
			} else if c == '=' || c == '[' {
				return true
			} else if c == '\n' {
				break
			}
		} else if c == '\\' && in_q == '"' {
			i += 1
		} else if c == in_q {
			in_q = 0
		}
	}
	return false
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

// Maximum byte window (after UTF-8 BOM) inspected by `probe_content_format` for stdin and extensionless files.
PROBE_MAX_BYTES :: 8 * 1024

@(private = "file")
probe_window :: proc "contextless" (src: []u8, utf8_align: bool) -> (win, rest: []u8, p: int, truncated, ok: bool) {
	if len(src) == 0 { return nil, nil, 0, false, false }
	bom := spell.bom_length(src)
	truncated = len(src) > bom + PROBE_MAX_BYTES
	end := min(len(src), bom + PROBE_MAX_BYTES)
	if utf8_align && truncated {
		end = utf8_floor_end(src, end, bom)
	}
	win = src[:end]
	p = bom
	for p < len(win) && is_ascii_ws(win[p]) { p += 1 }
	if p >= len(win) { return nil, nil, 0, false, false }
	return win, win[p:], p, truncated, true
}

// Reports whether `src` begins with a token that should stay JSON immediately without buffering
// additional bytes from a live pipe (`{`, `"`, digits, `-<digit>`, standalone `true`/`false`/`null`,
// RFC 7464 RS, or a `[` that does not look like a TOML `[section]` header).
probe_is_fast_json_start :: proc "contextless" (src: []u8) -> bool {
	_, rest, _, _, ok := probe_window(src, utf8_align = false)
	return ok && probe_rest_is_fast_json(rest)
}

@(private = "file")
probe_is_json_delim :: proc "contextless" (c: u8) -> bool {
	return is_ascii_ws(c) || c == ',' || c == ']' || c == '}' || c == '{' || c == '[' || c == '"'
}

@(private = "file")
probe_matches_json_lit :: proc "contextless" (s: []u8, lit: string) -> bool {
	if len(s) < len(lit) || string(s[:len(lit)]) != lit {
		return false
	}
	return len(s) == len(lit) || probe_is_json_delim(s[len(lit)])
}

@(private = "file")
probe_rest_is_fast_json :: proc "contextless" (rest: []u8) -> bool {
	if len(rest) == 0 {
		return false
	}
	first := rest[0]
	switch first {
	case '{', '"', 0x1E:
		return true
	case '0' ..= '9':
		return true
	case '-':
		if len(rest) == 1 {
			return false
		}
		if rest[1] >= '0' && rest[1] <= '9' {
			return true
		}
		if len(rest) == 2 && (rest[1] == '-' || rest[1] == ' ' || rest[1] == '\t') {
			return false
		}
		if looks_like_yaml_marker(rest) || probe_looks_like_yaml_seq(rest) {
			return false
		}
		return true
	case 't':
		return probe_matches_json_lit(rest, "true")
	case 'f':
		return probe_matches_json_lit(rest, "false")
	case 'n':
		return probe_matches_json_lit(rest, "null")
	case '[':
		if len(rest) == 1 {
			return false
		}
		if probe_looks_like_toml_section(rest, allow_header_only = true) {
			return false
		}
		if probe_looks_like_ini_section_header(rest) && probe_looks_like_ini(rest) {
			return false
		}
		return true
	}
	return false
}

@(private = "file")
probe_header_inner_is_json :: proc "contextless" (inner: []u8) -> bool {
	lo, hi := 0, len(inner)
	for lo < hi && (inner[lo] == ' ' || inner[lo] == '\t') { lo += 1 }
	for hi > lo && (inner[hi - 1] == ' ' || inner[hi - 1] == '\t') { hi -= 1 }
	if lo >= hi { return false }
	s := inner[lo:hi]
	if string(s) == "true" || string(s) == "false" || string(s) == "null" {
		return true
	}
	if s[0] == '"' {
		if len(s) < 2 || s[len(s) - 1] != '"' { return false }
		for i := 1; i < len(s) - 1; i += 1 {
			if s[i] == '\\' {
				i += 1
				if i >= len(s) - 1 { return false }
				continue
			}
			if s[i] == '"' { return false }
		}
		return true
	}
	i := 0
	if s[i] == '-' {
		i += 1
		if i >= len(s) { return false }
	}
	digits := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		i += 1
		digits += 1
	}
	if digits == 0 { return false }
	if i < len(s) && s[i] == '.' {
		i += 1
		frac := 0
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i += 1
			frac += 1
		}
		if frac == 0 { return false }
	}
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		i += 1
		if i < len(s) && (s[i] == '+' || s[i] == '-') { i += 1 }
		exp := 0
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			i += 1
			exp += 1
		}
		if exp == 0 { return false }
	}
	return i == len(s)
}

// Matches a single-line INI `[section]` header (non-empty bracketed name with no unquoted `,`,
// followed only by horizontal whitespace and an optional `;` or `#` inline comment to EOL).
@(private = "file")
probe_looks_like_ini_section_header :: proc "contextless" (s: []u8) -> bool {
	if len(s) < 3 || s[0] != '[' {
		return false
	}
	i := 1
	has_name := false
	in_q: u8
	closed := false
	for i < len(s) {
		c := s[i]
		if in_q != 0 {
			if c == '\n' || c == '\r' {
				return false
			}
			if c == '\\' && in_q == '"' {
				i += 2
				continue
			}
			if c == in_q {
				in_q = 0
			}
			i += 1
			continue
		}
		if c == '\n' || c == '\r' {
			return false
		}
		if c == ']' {
			if !has_name {
				return false
			}
			i += 1
			closed = true
			break
		}
		if c == ',' {
			return false
		}
		if c == '"' || c == '\'' {
			in_q = c
			has_name = true
			i += 1
			continue
		}
		if c != ' ' && c != '\t' {
			has_name = true
		}
		i += 1
	}
	if !closed {
		return false
	}
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i < len(s) && (s[i] == ';' || s[i] == '#') {
		for i < len(s) && s[i] != '\n' && s[i] != '\r' {
			i += 1
		}
	}
	return i == len(s) || s[i] == '\n' || s[i] == '\r'
}

@(private = "file")
probe_toml_section_header_end :: proc "contextless" (s: []u8) -> (next_line: int, json_compat: bool, ok: bool) {
	if len(s) < 3 || s[0] != '[' {
		return 0, false, false
	}
	i := 1
	dbl := false
	if i < len(s) && s[i] == '[' {
		dbl = true
		i += 1
	}
	inner_start := i
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i >= len(s) || s[i] == ']' || s[i] == '\n' || s[i] == '\r' {
		return 0, false, false
	}
	has_key := false
	in_q: u8
	closed := false
	inner_end := i
	for i < len(s) {
		c := s[i]
		if in_q != 0 {
			if c == '\n' || c == '\r' {
				return 0, false, false
			}
			if c == '\\' && in_q == '"' {
				i += 2
				continue
			}
			if c == in_q {
				in_q = 0
			}
			i += 1
			continue
		}
		if c == '\n' || c == '\r' {
			return 0, false, false
		}
		if c == ']' {
			if !has_key {
				return 0, false, false
			}
			inner_end = i
			if dbl {
				if i + 1 >= len(s) || s[i + 1] != ']' {
					return 0, false, false
				}
				i += 2
			} else {
				i += 1
			}
			closed = true
			break
		}
		if c == '"' || c == '\'' {
			in_q = c
			has_key = true
			i += 1
			continue
		}
		if is_toml_key_char(c) {
			has_key = true
			i += 1
			continue
		}
		if c == ' ' || c == '\t' {
			i += 1
			continue
		}
		return 0, false, false
	}
	if !closed {
		return 0, false, false
	}
	// Remainder of header line may only be horizontal whitespace and an optional `# comment`.
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	has_comment := false
	if i < len(s) && s[i] == '#' {
		has_comment = true
		for i < len(s) && s[i] != '\n' && s[i] != '\r' {
			i += 1
		}
	}
	if i < len(s) && s[i] != '\n' && s[i] != '\r' {
		return 0, false, false
	}
	for i < len(s) && (s[i] == '\r' || s[i] == '\n') {
		i += 1
	}
	return i, !has_comment && probe_header_inner_is_json(s[inner_start:inner_end]), true
}

@(private = "file")
probe_looks_like_toml_section :: proc "contextless" (s: []u8, allow_header_only := false) -> bool {
	pos, json_compat, ok := probe_toml_section_header_end(s)
	if !ok {
		return false
	}
	seen_more := false
	for pos < len(s) {
		rem := skip_leading_hash_lines(s[pos:])
		if len(rem) == 0 {
			break
		}
		seen_more = true
		if probe_looks_like_toml_kv_line(rem) {
			return true
		}
		if next_rel, _, hok := probe_toml_section_header_end(rem); hok {
			pos = len(s) - len(rem) + next_rel
			continue
		}
		return false
	}
	return allow_header_only && !seen_more && !json_compat
}

@(private = "file")
probe_looks_like_html_tag :: proc "contextless" (s: []u8) -> bool {
	if len(s) < 3 || s[0] != '<' {
		return false
	}
	// Match common HTML root/fragment tags (case-insensitive) followed by whitespace, `>`, or `/`.
	i := 1
	for i < len(s) && ((s[i] >= 'a' && s[i] <= 'z') || (s[i] >= 'A' && s[i] <= 'Z') || (s[i] >= '0' && s[i] <= '9')) {
		i += 1
	}
	if i == 1 || i >= len(s) {
		return false
	}
	term := s[i]
	if !(is_ascii_ws(term) || term == '>' || term == '/') {
		return false
	}
	tag := string(s[1:i])
	HTML_TAGS := [?]string{
		"head", "body", "div", "span", "p", "a", "ul", "ol", "li",
		"table", "thead", "tbody", "tr", "td", "th", "section", "article",
		"main", "header", "footer", "nav", "form", "input", "button",
		"h1", "h2", "h3", "h4", "h5", "h6", "br", "hr", "img", "meta",
		"link", "title", "script", "style", "pre", "code",
	}
	for ht in HTML_TAGS {
		if spell.ascii_eq_fold(tag, ht) {
			return true
		}
	}
	return false
}

@(private = "file")
probe_markup_err_ok :: proc "contextless" (err: tape.Error, win_len: int, truncated: bool) -> bool {
	if err == nil { return true }
	if truncated {
		if f, is_f := err.(tape.Fault); is_f && f.kind == .Truncated && f.at + 1 >= u64(win_len) {
			return true
		}
	}
	return false
}

@(private = "file")
probe_validate_xml :: proc(win, rest: []u8, truncated: bool, allocator: runtime.Allocator) -> bool {
	if strings.index_byte(string(rest), '>') < 0 { return false }
	return probe_markup_err_ok(xml.validate(win, .Xml, {}, allocator), len(win), truncated)
}

@(private = "file")
probe_validate_html :: proc(win, rest: []u8, truncated: bool, allocator: runtime.Allocator) -> bool {
	if strings.index_byte(string(rest), '>') < 0 { return false }
	if probe_markup_err_ok(html.validate(win, .Html, {}, allocator), len(win), truncated) {
		return true
	}
	if probe_markup_err_ok(html.validate(win, .Fragment, {}, allocator), len(win), truncated) {
		return true
	}
	// Doctype-less HTML documents (e.g. `<html><body>...</body></html>`) fail strict
	// `html.validate(.Html)` only on `missing-doctype`; retry with a synthetic doctype.
	if !(len(rest) >= 9 && spell.ascii_eq_fold(string(rest[:9]), "<!doctype")) {
		prefix := "<!DOCTYPE html>"
		buf, berr := make([]u8, len(prefix) + len(rest), allocator)
		if berr == nil {
			defer delete(buf, allocator)
			copy(buf[:len(prefix)], prefix)
			copy(buf[len(prefix):], rest)
			if probe_markup_err_ok(html.validate(buf, .Html, {}, allocator), len(buf), truncated) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
probe_looks_like_yaml_seq :: proc "contextless" (s: []u8) -> bool {
	if len(s) < 2 || s[0] != '-' {
		return false
	}
	if s[1] != ' ' && s[1] != '\t' && s[1] != '\n' && s[1] != '\r' {
		return false
	}
	// Require a mapping item (`- key: ...`), nested/second sequence line (`\n- `), or non-numeric scalar
	// so broken JSON like `- 1` never misdetects as YAML.
	i := 1
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i < len(s) && (s[i] == '\n' || s[i] == '\r') {
		return true
	}
	// Check first line for `key:` or non-numeric item; also check if a subsequent line starts with `- `.
	line_end := i
	for line_end < len(s) && s[line_end] != '\n' && s[line_end] != '\r' {
		line_end += 1
	}
	if i < line_end {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '"' || c == '\'' || c == '{' || c == '[' {
			return true
		}
	}
	j := line_end
	for j < len(s) {
		for j < len(s) && (s[j] == '\n' || s[j] == '\r') { j += 1 }
		if j < len(s) && s[j] == '-' && (j + 1 >= len(s) || s[j + 1] == ' ' || s[j + 1] == '\t' || s[j + 1] == '\n' || s[j + 1] == '\r') {
			return true
		}
		for j < len(s) && s[j] != '\n' && s[j] != '\r' { j += 1 }
	}
	return false
}

@(private = "file")
probe_looks_like_kv_line :: proc "contextless" (s: []u8, toml: bool) -> bool {
	if len(s) < (3 if toml else 2) || s[0] == '{' || s[0] == '[' || s[0] == '<' {
		return false
	}
	in_q: u8
	has_key := false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '\n' || c == '\r' { break }
		if in_q != 0 {
			if c == '\\' && in_q == '"' { i += 1 } else if c == in_q { in_q = 0 }
			continue
		}
		if c == '"' || c == '\'' {
			if !toml && i != 0 { return false }
			in_q, has_key = c, true
			continue
		}
		if toml {
			if c == '=' { return has_key && !(i + 1 < len(s) && s[i + 1] == '=') }
			if is_toml_key_char(c) { has_key = true; continue }
			if c == ' ' || c == '\t' { continue }
			return false
		}
		if c == '=' { return false }
		if c == ':' {
			return has_key && (i + 1 >= len(s) || s[i + 1] == ' ' || s[i + 1] == '\t' || s[i + 1] == '\n' || s[i + 1] == '\r')
		}
		if c == '#' && has_key && i > 0 && (s[i - 1] == ' ' || s[i - 1] == '\t') { return false }
		if c != ' ' && c != '\t' { has_key = true }
	}
	return false
}

@(private = "file")
probe_looks_like_toml_kv_line :: #force_inline proc "contextless" (s: []u8) -> bool {
	return probe_looks_like_kv_line(s, toml = true)
}

@(private = "file")
probe_trim_last_nl :: proc "contextless" (win: []u8, min_end: int) -> []u8 {
	for i := len(win) - 1; i >= min_end; i -= 1 {
		if win[i] == '\n' {
			return win[:i + 1]
		}
	}
	return win
}

// Bounded content probing (first `<= PROBE_MAX_BYTES` after BOM) for stdin and extensionless files
// when `--from` is not specified. Stays JSON on any valid JSON or broken JSON (`{broken`, `[1, 2`),
// and accepts a probed format (XML, HTML, YAML, TOML) ONLY on successful candidate parse.
probe_content_format :: proc(src: []u8, allocator := context.allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	if len(src) == 0 {
		return {}, .Single, false
	}
	// 0. Binary containers (`BSTURY\r\n` and spreadsheet ZIP `PK\x03\x04`).
	switch detect_binary_magic(src) {
	case .Bstury:
		if _, perr := bstury.peek_prefix(src); perr.kind == .None {
			return entry_of_detect(.Bstury, .Concatenated)
		}
	case .Zip:
		return detect_sheet_zip(src, allocator)
	case .Parquet, .Arrow_File, .Arrow_Stream, .None:
	}
	win, rest, p, truncated, win_ok := probe_window(src, utf8_align = true)
	if !win_ok {
		return {}, .Single, false
	}
	first := rest[0]

	// Fast JSON check first: valid JSON and JSON-shaped broken inputs stay JSON with zero false positives.
	if probe_rest_is_fast_json(rest) {
		return {}, .Single, false
	}

	// 1. `<` -> XML vs HTML.
	if first == '<' {
		if looks_like_html(rest) {
			if probe_validate_html(win, rest, truncated, allocator) {
				return entry_of_detect(.Html, .Single)
			}
		} else {
			if probe_validate_xml(win, rest, truncated, allocator) {
				return entry_of_detect(.Xml, .Single)
			}
			if probe_looks_like_html_tag(rest) && probe_validate_html(win, rest, truncated, allocator) {
				return entry_of_detect(.Html, .Single)
			}
		}
		return {}, .Single, false
	}

	// Skip leading `#` comments when probing YAML and TOML candidates.
	body := skip_leading_hash_lines(rest)
	if len(body) == 0 {
		return {}, .Single, false
	}

	// 2. `---` / `%YAML` / `key: ...` / `- ...` -> YAML candidate (verified by candidate parse).
	if looks_like_yaml_marker(body) || probe_looks_like_kv_line(body, toml = false) || probe_looks_like_yaml_seq(body) {
		cand := probe_trim_last_nl(win, p + 1) if truncated else win
		if yaml.validate(cand, .Yaml_1_2, {}, allocator) == nil {
			return entry_of_detect(.Yaml, yaml_framing(cand, allocator))
		}
	}

	// 3. `[section]` / `key = ...` -> TOML candidate (verified by candidate parse).
	is_toml_section := probe_looks_like_toml_section(body)
	if is_toml_section || probe_looks_like_toml_kv_line(body) {
		cand := probe_trim_last_nl(win, p + 1) if truncated else win
		if first == '[' && (json.validate(win, .Json, {}, allocator) == nil || valid_json_records(cand, .Lines, .Json, allocator)) {
			return {}, .Single, false
		}
		if !is_toml_section && prefer_dotenv_over_toml(body) && dotenv.validate(cand, .Dotenv, {}, allocator) == nil {
			return entry_of_detect(.Dotenv, .Single)
		}
		if e, fr, hit := detect_toml(cand, allocator); hit {
			return e, fr, true
		}
		// Prefer dotenv for `export KEY=...` or unquoted `KEY=value` lines (invalid in TOML).
		if !is_toml_section && probe_looks_like_dotenv_line(body) && dotenv.validate(cand, .Dotenv, {}, allocator) == nil {
			return entry_of_detect(.Dotenv, .Single)
		}
	} else if probe_looks_like_dotenv_line(body) {
		cand := probe_trim_last_nl(win, p + 1) if truncated else win
		if dotenv.validate(cand, .Dotenv, {}, allocator) == nil {
			return entry_of_detect(.Dotenv, .Single)
		}
	}

	// 4. Multi-line rectangular CSV/TSV (verified by candidate parse).
	if e, fr, hit := probe_dsv_format(win, body, p, truncated, allocator); hit {
		return e, fr, true
	}

	// 5. Unambiguous Lua (`return {` or `--` + `return {` / `ident =`), HCL (`block {` / `resource "a" "b" {`),
	// INI (`[section]` / `; comment` + key-value line), or `.properties` (`! ` comment + `k=v` or escaped `k=v`).
	if looks_like_lua(rest) {
		cand := probe_trim_last_nl(win, p + 1) if truncated else win
		if lua.validate(cand, .Lua, {}, allocator) == nil {
			return entry_of_detect(.Lua, .Single)
		}
	}
	if looks_like_hcl(rest) {
		cand := probe_trim_last_nl(win, p + 1) if truncated else win
		if hcl.validate(cand, .Hcl, {}, allocator) == nil {
			return entry_of_detect(.Hcl, .Single)
		}
	}
	if probe_looks_like_ini(rest) {
		cand := probe_trim_last_nl(win, p + 1) if truncated else win
		if !(first == '[' && (json.validate(win, .Json, {}, allocator) == nil || valid_json_records(cand, .Lines, .Json, allocator))) &&
		   ini.validate(cand, .Ini, {}, allocator) == nil {
			return entry_of_detect(.Ini, .Single)
		}
	}
	if looks_like_properties(rest) {
		cand := probe_trim_last_nl(win, p + 1) if truncated else win
		if properties.validate(cand, .Properties, {}, allocator) == nil {
			return entry_of_detect(.Properties, .Single)
		}
	}

	return {}, .Single, false
}

// Guards stdin/extensionless INI probing: requires an INI marker (`[section]` or `; comment`
// at line start via `looks_like_ini`) AND at least one non-comment, non-section key-value line
// (`=` or `:`) so single-line broken JSON (`[broken]`) or comment-only inputs never match.
@(private = "file")
probe_looks_like_ini :: proc "contextless" (s: []u8) -> bool {
	if !looks_like_ini(s) {
		return false
	}
	limit := min(len(s), 4096)
	i := 0
	for i < limit {
		for i < limit && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		line_start := i
		for i < limit && s[i] != '\n' && s[i] != '\r' {
			i += 1
		}
		line := s[line_start:i]
		for i < limit && (s[i] == '\n' || s[i] == '\r') {
			i += 1
		}
		if len(line) == 0 || line[0] == ';' || line[0] == '#' || line[0] == '[' {
			continue
		}
		for b, k in line {
			if (b == '=' || b == ':') && k > 0 {
				return true
			}
		}
	}
	return false
}

// Probes a bounded prefix for rectangular multi-line CSV or TSV (>= 2 non-empty lines,
// >= 2 columns, non-empty header cells, no unquoted JSON/XML openers in header, identical
// column counts across up to 8 sampled rows, and clean `dsv.validate`).
@(private = "file")
probe_dsv_format :: proc(win, body: []u8, p: int, truncated: bool, allocator: runtime.Allocator) -> (entry: Format_Entry, framing: Framing, ok: bool) {
	dsv_id, hit := detect_dsv_spec(body)
	if !hit {
		return {}, .Single, false
	}
	delim := u8('\t') if dsv_id == .Tsv else u8(',')
	// Restrict inspection to `cand` so a truncated trailing line cannot spoil validation.
	cand := probe_trim_last_nl(win, p + 1) if truncated else win
	start := max(0, len(win) - len(body))
	if start >= len(cand) {
		return {}, .Single, false
	}
	scan := cand[start:]

	in_quote := false
	line_idx := 0
	want_cols := 0
	i := 0
	for i < len(scan) && line_idx < 8 {
		// Skip empty/CRLF-only lines outside quotes.
		if !in_quote {
			for i < len(scan) && (scan[i] == '\r' || scan[i] == '\n') {
				i += 1
			}
			if i >= len(scan) {
				break
			}
		}
		cols := 1
		cell_start := i
		has_empty_header := false
		for i < len(scan) {
			b := scan[i]
			if b == '"' {
				in_quote = !in_quote
				i += 1
				continue
			}
			if !in_quote {
				if line_idx == 0 && (b == '{' || b == '}' || b == '[' || b == ']' || b == '<') {
					return {}, .Single, false
				}
				if b == delim {
					if line_idx == 0 && cell_start == i {
						has_empty_header = true
					}
					cols += 1
					i += 1
					cell_start = i
					continue
				}
				if b == '\r' || b == '\n' {
					if line_idx == 0 && cell_start == i {
						has_empty_header = true
					}
					if b == '\r' && i + 1 < len(scan) && scan[i + 1] == '\n' {
						i += 2
					} else {
						i += 1
					}
					break
				}
			}
			i += 1
		}
		if in_quote {
			return {}, .Single, false
		}
		if line_idx == 0 {
			if cols < 2 || has_empty_header {
				return {}, .Single, false
			}
			if cell_start == len(scan) && i == len(scan) {
				return {}, .Single, false
			}
			want_cols = cols
		} else if cols != want_cols {
			return {}, .Single, false
		}
		line_idx += 1
	}
	if line_idx < 2 || in_quote {
		return {}, .Single, false
	}
	e, fr, ok_d := entry_of_detect(dsv_id, .Single)
	if !ok_d {
		return {}, .Single, false
	}
	if dsv.validate(cand, e.spec.(dsv.Spec), {}, allocator) != nil {
		return {}, .Single, false
	}
	return e, fr, true
}

// True when a bounded prefix looks unambiguously like dotenv env assignments rather than typed TOML
// (e.g. `DEBUG=true\nPORT=1`): no `[section]` header, every non-comment line is `[export ]UPPER_KEY=val`
// with no whitespace around `=`, and no TOML-only value syntax (arrays, inline tables, triple quotes, dates/times).
@(private = "file")
prefer_dotenv_over_toml :: proc "contextless" (src: []u8) -> bool {
	is_digit :: #force_inline proc "contextless" (c: u8) -> bool { return c >= '0' && c <= '9' }
	has_toml_date_or_time :: proc "contextless" (v: []u8) -> bool {
		// Unquoted ISO date `YYYY-MM-DD` or time `HH:MM` at value start.
		if len(v) >= 10 && is_digit(v[0]) && is_digit(v[1]) && is_digit(v[2]) && is_digit(v[3]) &&
		   v[4] == '-' && is_digit(v[5]) && is_digit(v[6]) && v[7] == '-' && is_digit(v[8]) && is_digit(v[9]) {
			return true
		}
		if len(v) >= 5 && is_digit(v[0]) && is_digit(v[1]) && v[2] == ':' && is_digit(v[3]) && is_digit(v[4]) {
			return true
		}
		return false
	}
	lim := min(len(src), 4096)
	i := 0
	n_assign := 0
	for i < lim {
		line_start := i
		for i < lim && src[i] != '\n' { i += 1 }
		line_end := i
		if i < lim && src[i] == '\n' { i += 1 }
		for line_end > line_start && src[line_end - 1] == '\r' { line_end -= 1 }
		line := src[line_start:line_end]
		j := 0
		for j < len(line) && (line[j] == ' ' || line[j] == '\t') { j += 1 }
		if j == len(line) || line[j] == '#' { continue }
		if line[j] == '[' { return false }
		if len(line) - j >= 7 && string(line[j:j + 6]) == "export" && (line[j + 6] == ' ' || line[j + 6] == '\t') {
			j += 7
			for j < len(line) && (line[j] == ' ' || line[j] == '\t') { j += 1 }
		}
		if j >= len(line) { return false }
		c0 := line[j]
		if !((c0 >= 'A' && c0 <= 'Z') || c0 == '_') { return false }
		has_upper := c0 >= 'A' && c0 <= 'Z'
		k := j + 1
		for k < len(line) && line[k] != '=' {
			c := line[k]
			if c >= 'A' && c <= 'Z' {
				has_upper = true
			} else if !((c >= '0' && c <= '9') || c == '_') {
				return false
			}
			k += 1
		}
		if !has_upper || k >= len(line) || line[k] != '=' { return false }
		val := line[k + 1:]
		if len(val) > 0 && (val[0] == ' ' || val[0] == '\t' || val[0] == '[' || val[0] == '{') {
			return false
		}
		if len(val) >= 3 && ((val[0] == '"' && val[1] == '"' && val[2] == '"') || (val[0] == '\'' && val[1] == '\'' && val[2] == '\'')) {
			return false
		}
		if has_toml_date_or_time(val) {
			return false
		}
		n_assign += 1
	}
	return n_assign > 0
}

@(private = "file")
probe_looks_like_dotenv_line :: proc "contextless" (b: []u8) -> bool {
	if len(b) < 2 { return false }
	i := 0
	if len(b) >= 7 && string(b[:6]) == "export" && (b[6] == ' ' || b[6] == '\t') {
		i = 7
		for i < len(b) && (b[i] == ' ' || b[i] == '\t') { i += 1 }
	}
	if i >= len(b) { return false }
	c0 := b[i]
	if !((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z') || c0 == '_') {
		return false
	}
	i += 1
	for i < len(b) {
		c := b[i]
		if c == '=' { return true }
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.' || c == '-') {
			return false
		}
		i += 1
	}
	return false
}
