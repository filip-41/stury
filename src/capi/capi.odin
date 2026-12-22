package capi

import "base:runtime"
import "core:c"
import "core:mem"
import "stury:engine"
import "stury:lib/core/tape"

// C99/C11 ABI core types, layout assertions, error/arena helpers, arena lifecycle, and format registry exports.
// Zero global mutable state, caller-arena-owned outputs and diagnostics, NULL/length-checked at every entry point,
// and never panics across FFI boundaries.

STURY_VERSION :: engine.STURY_VERSION

STURY_FORMAT_JSON               :: u32(0)
STURY_FORMAT_JSONC              :: u32(1)
STURY_FORMAT_JSON5              :: u32(2)
STURY_FORMAT_TOML_1_0           :: u32(3)
STURY_FORMAT_TOML_1_1           :: u32(4)
STURY_FORMAT_XML                :: u32(5)
STURY_FORMAT_CSV                :: u32(6)
STURY_FORMAT_TSV                :: u32(7)
STURY_FORMAT_PLAIN              :: u32(8)
STURY_FORMAT_CBOR               :: u32(9)
STURY_FORMAT_CBOR_PREFERRED     :: u32(10)
STURY_FORMAT_CBOR_DETERMINISTIC :: u32(11)
STURY_FORMAT_CBOR_LENGTH_FIRST  :: u32(12)
STURY_FORMAT_YAML               :: u32(13)
STURY_FORMAT_YAML_MERGE         :: u32(14)
STURY_FORMAT_HTML               :: u32(15)
STURY_FORMAT_HTML_FRAGMENT      :: u32(16)
STURY_FORMAT_MSGPACK            :: u32(17)
STURY_FORMAT_MSGPACK_COMPACT    :: u32(18)
STURY_FORMAT_ARROW              :: u32(19)
STURY_FORMAT_ARROW_STREAM       :: u32(20)
STURY_FORMAT_PARQUET            :: u32(21)
STURY_FORMAT_XLSX               :: u32(22)
STURY_FORMAT_ODS                :: u32(23)
STURY_FORMAT_DOTENV             :: u32(24)
STURY_FORMAT_INI                :: u32(25)
STURY_FORMAT_HCL                :: u32(26)
STURY_FORMAT_BSTURY             :: u32(27)
STURY_FORMAT_PROPERTIES         :: u32(28)
STURY_FORMAT_LUA                :: u32(29)
FORMAT_UNKNOWN :: u32(255)

STURY_CAP_REWALK       :: u32(1) << 0
STURY_CAP_NAMES_AHEAD  :: u32(1) << 1
STURY_CAP_BINARY       :: u32(1) << 2
STURY_CAP_JSON_NUMBERS :: u32(1) << 3
STURY_CAP_WALKS_ALONE  :: u32(1) << 4
STURY_CAP_FOLD_CSS     :: u32(1) << 5
STURY_CAP_EXT_TAGS     :: u32(1) << 6
STURY_CAP_PLAIN_EXPRS          :: u32(1) << 7
STURY_CAP_BINARY_TYPED_NUMBERS :: u32(1) << 8
STURY_CAP_PRESERVE_FLOAT       :: u32(1) << 9
STURY_CAP_DSV_TEXT_COERCE      :: u32(1) << 10

STURY_FACT_COMMENT          :: u32(1) << 0
STURY_FACT_COMMENT_INLINE   :: u32(1) << 1
STURY_FACT_COMMENT_FOOT     :: u32(1) << 2
STURY_FACT_TAG              :: u32(1) << 3
STURY_FACT_TAG_NUMBER       :: u32(1) << 4
STURY_FACT_ANCHOR           :: u32(1) << 5
STURY_FACT_ALIAS            :: u32(1) << 6
STURY_FACT_INSTRUCTION      :: u32(1) << 7
STURY_FACT_INSTRUCTION_FOOT :: u32(1) << 8
STURY_FACT_DOCTYPE          :: u32(1) << 9
STURY_FACT_DIRECTIVE        :: u32(1) << 10
STURY_FACT_ATTRIBUTE        :: u32(1) << 11
STURY_FACT_NAMESPACE        :: u32(1) << 12
STURY_FACT_STYLE            :: u32(1) << 13
STURY_FACT_NAME             :: u32(1) << 14
STURY_FACT_CONTENT          :: u32(1) << 15
STURY_FACT_FORMULA          :: u32(1) << 16
STURY_FACT_MERGE            :: u32(1) << 17
STURY_FACT_HIDDEN           :: u32(1) << 18
STURY_FACT_ABSENT           :: u32(1) << 19
STURY_FACT_TEMPLATE_SYNTAX  :: u32(1) << 20
STURY_FACT_LINK             :: u32(1) << 21
STURY_FACT_TABLE            :: u32(1) << 22
STURY_FACT_DEFINED_NAME     :: u32(1) << 23
STURY_FACT_AUTO_FILTER      :: u32(1) << 24
STURY_FACTS_COMMENTS        :: STURY_FACT_COMMENT | STURY_FACT_COMMENT_INLINE | STURY_FACT_COMMENT_FOOT

Err_Code :: enum u32 {
	Ok             = 0,
	Invalid_Arg    = 1,
	Syntax         = 2,
	Budget         = 3,
	No_Memory      = 4,
	Unspellable    = 5,
	Schema_Invalid = 6,
	Edit_Refused   = 7,
	Query_Runtime  = 8,
	Stopped        = 9,
	Unsupported    = 10,
	Halted         = 11,
}

Err :: struct {
	code:    Err_Code,
	at:      u64,
	message: cstring,
}

Budget :: struct {
	depth:     u32,
	nodes:     u32,
	memory:    u64,
	steps:     u64,
	expansion: u64,
}

Arena :: struct {
	dyn:     mem.Dynamic_Arena,
	backing: runtime.Allocator,
}

Emit_Fn :: #type proc "c" (ctx: rawptr, bytes: [^]u8, n: c.size_t) -> bool

#assert(len(engine.Format_Id) == 30)
#assert(len(tape.Cap) == 11)
#assert(len(tape.Fact_Kind) == 25)
#assert(tape.COMMENTS == {.Comment, .Comment_Inline, .Comment_Foot})
#assert(transmute(u32)tape.COMMENTS == STURY_FACTS_COMMENTS)

#assert(size_of(Budget) == size_of(tape.Budget))
when size_of(rawptr) == 8 {
	#assert(size_of(Err) == 24)
	#assert(offset_of(Err, code) == 0)
	#assert(offset_of(Err, at) == 8)
	#assert(offset_of(Err, message) == 16)
}

// Rejects signed-negative-to-size_t wraparound and lengths that cannot fit safely in Odin `int`.
@(private = "file")
MAX_C_LEN :: c.size_t(max(int) >> 1)

@(private)
c_bytes :: proc "contextless" (p: [^]u8, n: c.size_t, allow_null := false) -> (out: []u8, ok: bool) {
	if n > MAX_C_LEN {
		return nil, false
	}
	if p == nil {
		return nil, allow_null && n == 0
	}
	if n == 0 {
		return nil, true
	}
	return p[:int(n)], true
}

@(private)
c_string :: proc "contextless" (p: [^]u8, n: c.size_t, allow_null := false) -> (out: string, ok: bool) {
	b, valid := c_bytes(p, n, allow_null = allow_null)
	if !valid {
		return "", false
	}
	return string(b), true
}

@(private)
parse_input_and_format :: proc "contextless" (src: [^]u8, n: c.size_t, fmt_id: u32) -> (bytes: []u8, id: engine.Format_Id, err: Err) {
	ok: bool
	bytes, ok = c_bytes(src, n)
	if !ok {
		return nil, {}, err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	id, ok = format_id_from_c(fmt_id)
	if !ok {
		return nil, {}, err_static(.Invalid_Arg, "unknown format id")
	}
	return bytes, id, err_ok()
}

// Compile-time pins so reordering internal Odin enums or bit_sets cannot silently break the C ABI.
#assert(
	u32(engine.Format_Id.Json) == STURY_FORMAT_JSON && u32(engine.Format_Id.Jsonc) == STURY_FORMAT_JSONC && u32(engine.Format_Id.Json5) == STURY_FORMAT_JSON5 &&
	u32(engine.Format_Id.Toml_1_0) == STURY_FORMAT_TOML_1_0 && u32(engine.Format_Id.Toml_1_1) == STURY_FORMAT_TOML_1_1 && u32(engine.Format_Id.Xml) == STURY_FORMAT_XML &&
	u32(engine.Format_Id.Csv) == STURY_FORMAT_CSV && u32(engine.Format_Id.Tsv) == STURY_FORMAT_TSV && u32(engine.Format_Id.Plain) == STURY_FORMAT_PLAIN &&
	u32(engine.Format_Id.Cbor) == STURY_FORMAT_CBOR && u32(engine.Format_Id.Cbor_Preferred) == STURY_FORMAT_CBOR_PREFERRED &&
	u32(engine.Format_Id.Cbor_Deterministic) == STURY_FORMAT_CBOR_DETERMINISTIC && u32(engine.Format_Id.Cbor_Length_First) == STURY_FORMAT_CBOR_LENGTH_FIRST &&
	u32(engine.Format_Id.Yaml) == STURY_FORMAT_YAML && u32(engine.Format_Id.Yaml_Merge) == STURY_FORMAT_YAML_MERGE &&
	u32(engine.Format_Id.Html) == STURY_FORMAT_HTML && u32(engine.Format_Id.Html_Fragment) == STURY_FORMAT_HTML_FRAGMENT &&
	u32(engine.Format_Id.Msgpack) == STURY_FORMAT_MSGPACK && u32(engine.Format_Id.Msgpack_Compact) == STURY_FORMAT_MSGPACK_COMPACT &&
	u32(engine.Format_Id.Arrow) == STURY_FORMAT_ARROW && u32(engine.Format_Id.Arrow_Stream) == STURY_FORMAT_ARROW_STREAM && u32(engine.Format_Id.Parquet) == STURY_FORMAT_PARQUET &&
	u32(engine.Format_Id.Xlsx) == STURY_FORMAT_XLSX && u32(engine.Format_Id.Ods) == STURY_FORMAT_ODS &&
	u32(engine.Format_Id.Dotenv) == STURY_FORMAT_DOTENV && u32(engine.Format_Id.Ini) == STURY_FORMAT_INI &&
	u32(engine.Format_Id.Hcl) == STURY_FORMAT_HCL && u32(engine.Format_Id.Bstury) == STURY_FORMAT_BSTURY &&
	u32(engine.Format_Id.Properties) == STURY_FORMAT_PROPERTIES && u32(engine.Format_Id.Lua) == STURY_FORMAT_LUA,
)
#assert(
	(u32(1) << u32(tape.Cap.Rewalk)) == STURY_CAP_REWALK && (u32(1) << u32(tape.Cap.Names_Ahead)) == STURY_CAP_NAMES_AHEAD &&
	(u32(1) << u32(tape.Cap.Binary)) == STURY_CAP_BINARY && (u32(1) << u32(tape.Cap.Json_Numbers)) == STURY_CAP_JSON_NUMBERS &&
	(u32(1) << u32(tape.Cap.Walks_Alone)) == STURY_CAP_WALKS_ALONE && (u32(1) << u32(tape.Cap.Fold_Css)) == STURY_CAP_FOLD_CSS &&
	(u32(1) << u32(tape.Cap.Ext_Tags)) == STURY_CAP_EXT_TAGS && (u32(1) << u32(tape.Cap.Plain_Exprs)) == STURY_CAP_PLAIN_EXPRS &&
	(u32(1) << u32(tape.Cap.Binary_Typed_Numbers)) == STURY_CAP_BINARY_TYPED_NUMBERS &&
	(u32(1) << u32(tape.Cap.Preserve_Float)) == STURY_CAP_PRESERVE_FLOAT &&
	(u32(1) << u32(tape.Cap.Dsv_Text_Coerce)) == STURY_CAP_DSV_TEXT_COERCE,
)
#assert(
	(u32(1) << u32(tape.Fact_Kind.Comment)) == STURY_FACT_COMMENT && (u32(1) << u32(tape.Fact_Kind.Comment_Inline)) == STURY_FACT_COMMENT_INLINE &&
	(u32(1) << u32(tape.Fact_Kind.Comment_Foot)) == STURY_FACT_COMMENT_FOOT && (u32(1) << u32(tape.Fact_Kind.Tag)) == STURY_FACT_TAG &&
	(u32(1) << u32(tape.Fact_Kind.Tag_Number)) == STURY_FACT_TAG_NUMBER && (u32(1) << u32(tape.Fact_Kind.Anchor)) == STURY_FACT_ANCHOR &&
	(u32(1) << u32(tape.Fact_Kind.Alias)) == STURY_FACT_ALIAS && (u32(1) << u32(tape.Fact_Kind.Instruction)) == STURY_FACT_INSTRUCTION &&
	(u32(1) << u32(tape.Fact_Kind.Instruction_Foot)) == STURY_FACT_INSTRUCTION_FOOT && (u32(1) << u32(tape.Fact_Kind.Doctype)) == STURY_FACT_DOCTYPE &&
	(u32(1) << u32(tape.Fact_Kind.Directive)) == STURY_FACT_DIRECTIVE && (u32(1) << u32(tape.Fact_Kind.Attribute)) == STURY_FACT_ATTRIBUTE &&
	(u32(1) << u32(tape.Fact_Kind.Namespace)) == STURY_FACT_NAMESPACE && (u32(1) << u32(tape.Fact_Kind.Style)) == STURY_FACT_STYLE &&
	(u32(1) << u32(tape.Fact_Kind.Name)) == STURY_FACT_NAME && (u32(1) << u32(tape.Fact_Kind.Content)) == STURY_FACT_CONTENT &&
	(u32(1) << u32(tape.Fact_Kind.Formula)) == STURY_FACT_FORMULA && (u32(1) << u32(tape.Fact_Kind.Merge)) == STURY_FACT_MERGE &&
	(u32(1) << u32(tape.Fact_Kind.Hidden)) == STURY_FACT_HIDDEN && (u32(1) << u32(tape.Fact_Kind.Absent)) == STURY_FACT_ABSENT &&
	(u32(1) << u32(tape.Fact_Kind.Template_Syntax)) == STURY_FACT_TEMPLATE_SYNTAX && (u32(1) << u32(tape.Fact_Kind.Link)) == STURY_FACT_LINK &&
	(u32(1) << u32(tape.Fact_Kind.Table)) == STURY_FACT_TABLE && (u32(1) << u32(tape.Fact_Kind.Defined_Name)) == STURY_FACT_DEFINED_NAME &&
	(u32(1) << u32(tape.Fact_Kind.Auto_Filter)) == STURY_FACT_AUTO_FILTER,
)

@(private)
format_id_from_c :: #force_inline proc "contextless" (v: u32) -> (id: engine.Format_Id, ok: bool) {
	if v >= u32(len(engine.Format_Id)) {
		return {}, false
	}
	return engine.Format_Id(v), true
}

@(private)
prepare_arena_out :: proc "contextless" (a: ^Arena, out: ^[^]u8, out_len: ^c.size_t, dropped: ^u32) -> Err {
	if out != nil {
		out^ = nil
	}
	if out_len != nil {
		out_len^ = 0
	}
	if dropped != nil {
		dropped^ = 0
	}
	if a == nil {
		return err_static(.Invalid_Arg, "null arena")
	}
	if out == nil || out_len == nil {
		return err_static(.Invalid_Arg, "null output pointer")
	}
	return err_ok()
}

@(private)
finish_arena_out :: proc(a: ^Arena, data: []u8, drop: tape.Facts, out: ^[^]u8, out_len: ^c.size_t, dropped: ^u32) -> Err {
	if len(data) > 0 {
		copied, aerr := make([]u8, len(data), arena_allocator(a))
		if aerr != nil || len(copied) < len(data) {
			return err_static(.No_Memory, "out of memory")
		}
		copy(copied, data)
		out^ = raw_data(copied)
		out_len^ = c.size_t(len(copied))
	}
	if dropped != nil {
		dropped^ = transmute(u32)drop
	}
	return err_ok()
}

@(private)
budget_from_c :: proc "contextless" (b: ^Budget) -> tape.Budget {
	if b == nil {
		return {}
	}
	return {
		depth     = b.depth,
		nodes     = b.nodes,
		memory    = b.memory,
		steps     = b.steps,
		expansion = b.expansion,
	}
}

@(private = "file")
arena_allocator :: #force_inline proc(a: ^Arena) -> runtime.Allocator {
	return mem.dynamic_arena_allocator(&a.dyn)
}

// Copies `parts` into one NUL-terminated string in `a`, replacing any embedded NUL bytes with `?`
// so C callers never observe an empty or silently truncated error diagnostic.
@(private)
arena_cstring_parts :: proc(a: ^Arena, parts: []string, fallback: cstring) -> cstring {
	if a == nil {
		return fallback
	}
	total := 0
	for p in parts {
		total += len(p)
	}
	if total == 0 {
		return fallback
	}
	buf, aerr := make([]u8, total + 1, arena_allocator(a))
	if aerr != nil || len(buf) < total + 1 {
		return fallback
	}
	pos := 0
	for p in parts {
		copy(buf[pos:], p)
		pos += len(p)
	}
	for i in 0 ..< total {
		if buf[i] == 0 {
			buf[i] = '?'
		}
	}
	buf[total] = 0
	return cstring(raw_data(buf))
}

@(private)
arena_cstring :: proc(a: ^Arena, msg: string, fallback: cstring) -> cstring {
	parts := [1]string{msg}
	return arena_cstring_parts(a, parts[:], fallback)
}

@(private)
err_ok :: #force_inline proc "contextless" () -> Err {
	return {code = .Ok, at = tape.NO_BYTE, message = nil}
}

@(private)
err_static :: #force_inline proc "contextless" (code: Err_Code, msg: cstring, at := tape.NO_BYTE) -> Err {
	return {code = code, at = at, message = msg}
}

@(private)
tape_error_src :: proc "contextless" (bytes: []u8, id: engine.Format_Id) -> []u8 {
	if e, ok := engine.entry_of_id(id); ok && .Magic_Decomp_Collide not_in e.caps && engine.detect_compression(bytes, allow_weak = false) != .None {
		return nil
	}
	return bytes
}

@(private)
err_from_tape :: proc(a: ^Arena, e: tape.Error, src: []u8, id: engine.Format_Id, decompressed := false, has_fmt := true) -> Err {
	err_src := src if decompressed else (tape_error_src(src, id) if has_fmt else nil)
	err_fmt := engine.format_handle_of_id(id) if has_fmt else nil
	buf: [256]u8
	msg := tape.error_message(buf[:], e, err_src, err_fmt)
	switch v in e {
	case tape.Fault:
		return {code = .Syntax, at = v.at, message = arena_cstring(a, msg, "syntax error")}
	case tape.Exceeded:
		return {code = .Budget, at = v.at, message = arena_cstring(a, msg, "budget exceeded")}
	case runtime.Allocator_Error:
		return err_static(.No_Memory, "out of memory")
	case tape.Bad_Option:
		if v.option == "compression" {
			return {code = .Unsupported, at = tape.NO_BYTE, message = arena_cstring(a, msg, "unsupported compression")}
		}
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, msg, "invalid option")}
	case tape.Piece_Gap:
		return {code = .Invalid_Arg, at = v.at, message = arena_cstring(a, msg, "piece gap")}
	}
	return err_static(.Syntax, "read error")
}

// ---- Version

@(export)
stury_version :: proc "c" () -> cstring {
	return STURY_VERSION
}

// ---- Arena lifecycle

@(export)
stury_arena_new :: proc "c" () -> ^Arena {
	context = runtime.default_context()
	backing := runtime.default_allocator()
	a, err := new(Arena, backing)
	if err != nil || a == nil {
		return nil
	}
	a.backing = backing
	mem.dynamic_arena_init(&a.dyn, backing, backing)
	return a
}

@(export)
stury_arena_reset :: proc "c" (a: ^Arena) {
	if a == nil {
		return
	}
	context = runtime.default_context()
	mem.dynamic_arena_reset(&a.dyn)
}

@(export)
stury_arena_free :: proc "c" (a: ^Arena) {
	if a == nil {
		return
	}
	context = runtime.default_context()
	backing := a.backing
	mem.dynamic_arena_destroy(&a.dyn)
	free(a, backing)
}

// ---- Format lookup, detection, and capabilities

@(export)
stury_format_by_name :: proc "c" (name: [^]u8, n: c.size_t) -> u32 {
	s, ok := c_string(name, n)
	if !ok || len(s) == 0 {
		return FORMAT_UNKNOWN
	}
	entry, found := engine.format_by_name(s)
	if !found {
		return FORMAT_UNKNOWN
	}
	return u32(entry.id)
}

@(export)
stury_format_of_path :: proc "c" (path: [^]u8, n: c.size_t) -> u32 {
	s, ok := c_string(path, n)
	if !ok || len(s) == 0 {
		return FORMAT_UNKNOWN
	}
	entry, _, found := engine.format_of_path(s)
	if !found {
		return FORMAT_UNKNOWN
	}
	return u32(entry.id)
}

@(export)
stury_format_detect :: proc "c" (src: [^]u8, n: c.size_t) -> u32 {
	context = runtime.default_context()
	bytes, ok := c_bytes(src, n)
	if !ok || len(bytes) == 0 {
		return FORMAT_UNKNOWN
	}
	entry, _, found := engine.detect_format(bytes, runtime.default_allocator())
	if !found {
		return FORMAT_UNKNOWN
	}
	return u32(entry.id)
}

@(private = "file")
format_handle_from_c :: proc "contextless" (fmt_id: u32) -> ^tape.Format {
	id, ok := format_id_from_c(fmt_id)
	return engine.format_handle_of_id(id) if ok else nil
}

@(export)
stury_format_caps :: proc "c" (fmt_id: u32) -> u32 {
	h := format_handle_from_c(fmt_id)
	return transmute(u32)h.caps if h != nil else 0
}

@(export)
stury_format_facts :: proc "c" (fmt_id: u32) -> u32 {
	h := format_handle_from_c(fmt_id)
	return transmute(u32)h.facts if h != nil else 0
}

@(private)
err_from_decompress :: proc(
	derr: engine.Decompress_Error,
	limit_msg, unsup_msg, inv_msg: cstring,
	a: ^Arena = nil,
	detail := "",
) -> Err {
	code: Err_Code
	fallback: cstring
	switch derr {
	case .None:           return err_ok()
	case .Limit_Exceeded: code, fallback = .Budget, limit_msg
	case .Out_Of_Memory:  return err_static(.No_Memory, "out of memory")
	case .Unsupported:    code, fallback = .Unsupported, unsup_msg
	case .Invalid:        code, fallback = .Syntax, inv_msg
	}
	if a != nil && detail != "" {
		return {code = code, at = tape.NO_BYTE, message = arena_cstring(a, detail, fallback)}
	}
	return err_static(code, fallback)
}
