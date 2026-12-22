package sq

import "base:runtime"
import "core:mem"
import "stury:lib/base/peg"
import "stury:lib/base/regex"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Stury Query (`sq`) frontend AST, static categories, and compiled program artifacts.
// Compilation resolves every identifier to a lexical slot or host builtin and lowers
// static patterns and shapes to immutable Program-owned tables.

@(private)
Category :: enum u8 {
	Value,
	Sequence,
}

Shadow_Policy :: enum u8 {
	Warn,           // default: silent on contextual keywords, warning on shadowing builtins
	Disabled,       // silent on all shadows (still errors if a shadowed builtin is called as a function)
	Enforce,        // silent on contextual keywords, compile error on shadowing builtins
	Strict_Enforce, // compile error on ALL shadows (both builtins and contextual keywords)
}

Span :: struct {
	file_id: u32,
	lo:      int,
	hi:      int,
}

Source_File :: struct {
	name: string,
	text: string,
}

// Resolves a top-level `include "path"` declaration. Returned strings are allocated with `allocator`
// and freed by `sq.compile` (which clones `disp_name` and `source_text` into `Program`'s arena).
Module_Resolve_Proc :: #type proc(
	user: rawptr,
	from_file: string,
	include_path: string,
	allocator: runtime.Allocator,
) -> (canon_id, disp_name, source_text, err_msg: string, ok: bool)

Module_Resolver :: struct {
	user:    rawptr,
	resolve: Module_Resolve_Proc,
}

Compile_Options :: struct {
	// Maximum parser and static-checker nesting depth (0 defaults to DEFAULT_MAX_DEPTH).
	max_depth:     int,
	// Policy for bindings that shadow a builtin function or contextual keyword.
	shadow_policy: Shadow_Policy,
	// Implicit body mode when invoked via subcommands (e.g. `.Check` for `check --sq`, `.Update` for `edit --sq`).
	implicit_mode: Body_Kind,
	// Optional display name for the primary source file (stored in `Program.sources[0].name`).
	source_name:   string,
	// Optional resolver for top-level `include "path"` declarations. Nil rejects `include`.
	resolver:      Module_Resolver,
}

Compile_Warning :: struct {
	file:    string,
	message: string,
	offset:  int,
	line:    int,
	col:     int,
	span:    Span,
}

Compile_Error_Kind :: enum u8 {
	Syntax,
	Lexical,
	Depth,
	Scope,
	Type,
	Pattern,
	Shape,
	Memory,
}

Compile_Error :: struct {
	kind:          Compile_Error_Kind,
	offset:        int,
	line:          int,
	col:           int,
	span:          Span,
	file:          string,
	file_owned:    bool,
	source:        string,
	source_owned:  bool,
	message:       string,
	message_owned: bool,
}

@(private)
Builtin_Id :: enum u8 {
	Invalid = 0,
	Trim,
	Lower,
	Upper,
	Split,
	Str_Join,
	Replace,
	Starts_With,
	Ends_With,
	Keys,
	Values,
	Members,
	From_Members,
	Has,
	Type_Of,
	Present,
	Byte_Length,
	Codepoint_Length,
	Entry_Count,
	To_String,
	To_Int,
	To_Float,
	To_Number,
	To_Bool,
	To_Date,
	To_Time,
	To_Datetime,
	Try_Int,
	Try_Float,
	Try_Number,
	Try_Bool,
	Try_Date,
	Try_Time,
	Try_Datetime,
	Matches,
	Regex_Match,
	Regex_Capture,
	Regex_Replace,
	Regex_Replace_All,
	Search,
	Raw,
	Text,
	Facts,
	Fact,
	Attr,
	Copy_Facts,
	Loc,
	Source_Format,
	Plain,
	Count,
	Sum,
	Avg,
	Min,
	Max,
	First,
	Last,
	Collect,
	Any,
	All,
	Percentile,
	Distinct,
	Sort,
	Reverse,
	Flatten,
	Zip,
	Css,
	Xpath,
	Jsonpath,
	Decode,
	Try_Decode,
	Encode,
	Parse,
	Try_Parse,
	Ltrim,
	Rtrim,
	Substr,
	Clean_Whitespace,
	Pad_Left,
	Pad_Right,
	To_Snake,
	To_Camel,
	To_Kebab,
	To_Pascal,
	Graphemes,
	Grapheme_Length,
	Grapheme_Slice,
	Is_Empty,
	Nullif,
	Chunk,
	Union,
	Intersect,
	Except,
	Deep_Merge,
	Flatten_Keys,
	Unflatten_Keys,
	Rename_Keys,
	Prune_Nulls,
	Median,
	Variance,
	Stddev,
	Sample_Variance,
	Sample_Stddev,
	Iqr,
	Mad,
	Mode,
	Corr,
	Cov,
	Linreg,
	Zscore,
	Minmax_Scale,
	Frequency,
	Histogram,
	Ewma,
	Summary,
	Abs,
	Floor,
	Ceil,
	Round,
	Trunc,
	Sqrt,
	Pow,
	Clamp,
	Log,
	Log10,
	Log2,
	Exp,
	Sin,
	Cos,
	Tan,
	To_Bytes,
	Try_String,
	Try_Bytes,
	To_Rfc3339,
	From_Rfc3339,
	Date_Trunc,
	Date_Part,
	Parse_Duration,
	Format_Duration,
	Md5,
	Sha1,
	Sha256,
	Sha512,
	Crc32,
	Hmac_Sha256,
	Hmac_Sha512,
	Hex_Encode,
	Hex_Decode,
	Base64_Encode,
	Base64_Decode,
	Base64url_Encode,
	Base64url_Decode,
	Uri_Encode,
	Uri_Decode,
	Html_Escape,
	Parse_Url,
	Parse_Query_String,
	Parse_Logfmt,
	Numfmt,
	Ip_Valid,
	Ip_Class,
	Ip_Canonical,
	Ip_In_Cidr,
	Infer_Type,
	Cumsum,
	Cummin,
	Cummax,
	Deltas,
	Moving_Avg,
	Pct_Change,
	Windows,
	Fill_Forward,
	Fill_Backward,
	Pivot,
	Melt,
	Unnest,
	Unsparsify,
	Merge_Patch,
	Prune,
	Dedup,
	Fractions,
	Base32_Encode,
	Base32_Decode,
	Base58_Encode,
	Base58_Decode,
	Uuid_V7,
}

@(private)
Builtin_Flag :: enum u8 {
	Seq_Any,
	Serial,
	Needs_Facts,
	Grain_Keys,
	Grain_Exists,
	Plain_Strip_Facts,
}

@(private)
Builtin_Flags :: bit_set[Builtin_Flag; u8]

@(private)
BUILTIN_VARIADIC :: u8(255)

@(private)
Builtin_Meta :: struct {
	name:     string,
	min_args: u8,
	max_args: u8, // 0 defaults to 1..1 for callable builtins (id > .Invalid); BUILTIN_VARIADIC is unbounded
	result:   Category,
	seq_mask: u8, // bit i: argument i accepts a Sequence
	flags:    Builtin_Flags,
}

@(rodata)
@(private)
BUILTINS := [Builtin_Id]Builtin_Meta {
	.Invalid            = {},
	.Trim               = {name = "trim", min_args = 1, max_args = 2},
	.Lower              = {name = "lower"},
	.Upper              = {name = "upper"},
	.Split              = {name = "split", min_args = 2, max_args = 3},
	.Str_Join           = {name = "str_join", min_args = 1, max_args = 2, seq_mask = 1},
	.Replace            = {name = "replace", min_args = 3, max_args = 4},
	.Starts_With        = {name = "starts_with", min_args = 2, max_args = 2},
	.Ends_With          = {name = "ends_with", min_args = 2, max_args = 2},
	.Keys               = {name = "keys", flags = {.Grain_Keys}},
	.Values             = {name = "values"},
	.Members            = {name = "members"},
	.From_Members       = {name = "from_members", seq_mask = 1},
	.Has                = {name = "has", min_args = 2, max_args = 2, flags = {.Grain_Keys}},
	.Type_Of            = {name = "type", flags = {.Needs_Facts, .Grain_Exists}},
	.Present            = {name = "present", flags = {.Grain_Exists}},
	.Byte_Length        = {name = "byte_length"},
	.Codepoint_Length   = {name = "codepoint_length"},
	.Entry_Count        = {name = "entry_count", flags = {.Grain_Keys}},
	.To_String          = {name = "to_string"},
	.To_Int             = {name = "to_int"},
	.To_Float           = {name = "to_float"},
	.To_Number          = {name = "to_number"},
	.To_Bool            = {name = "to_bool"},
	.To_Date            = {name = "to_date"},
	.To_Time            = {name = "to_time"},
	.To_Datetime        = {name = "to_datetime"},
	.Try_Int            = {name = "try_int"},
	.Try_Float          = {name = "try_float"},
	.Try_Number         = {name = "try_number"},
	.Try_Bool           = {name = "try_bool"},
	.Try_Date           = {name = "try_date"},
	.Try_Time           = {name = "try_time"},
	.Try_Datetime       = {name = "try_datetime"},
	.Matches            = {name = "matches", min_args = 2, max_args = 2},
	.Regex_Match        = {name = "regex_match", min_args = 2, max_args = 3},
	.Regex_Capture      = {name = "regex_capture", min_args = 2, max_args = 3},
	.Regex_Replace      = {name = "regex_replace", min_args = 3, max_args = 4},
	.Regex_Replace_All  = {name = "regex_replace_all", min_args = 3, max_args = 4},
	.Search             = {name = "search", min_args = 2, max_args = 3, result = .Sequence},
	.Raw                = {name = "raw", flags = {.Needs_Facts}},
	.Text               = {name = "text"},
	.Facts              = {name = "facts", flags = {.Needs_Facts}},
	.Fact               = {name = "fact", min_args = 2, max_args = 2, flags = {.Needs_Facts}},
	.Attr               = {name = "attr", min_args = 2, max_args = 2, flags = {.Needs_Facts}},
	.Copy_Facts         = {name = "copy_facts", min_args = 2, max_args = 2, flags = {.Needs_Facts}},
	.Loc                = {name = "loc", min_args = 0, max_args = 1, flags = {.Needs_Facts}},
	.Source_Format      = {name = "source_format", min_args = 0, max_args = 1, flags = {.Needs_Facts}},
	.Plain              = {name = "plain", flags = {.Plain_Strip_Facts}},
	.Count              = {name = "count", seq_mask = 1, flags = {.Grain_Keys}},
	.Sum                = {name = "sum", seq_mask = 1},
	.Avg                = {name = "avg", seq_mask = 1},
	.Min                = {name = "min", seq_mask = 1},
	.Max                = {name = "max", seq_mask = 1},
	.First              = {name = "first", seq_mask = 1, flags = {.Serial}},
	.Last               = {name = "last", seq_mask = 1, flags = {.Serial}},
	.Collect            = {name = "collect", seq_mask = 1},
	.Any                = {name = "any", seq_mask = 1},
	.All                = {name = "all", seq_mask = 1},
	.Percentile         = {name = "percentile", min_args = 2, max_args = 2, seq_mask = 1},
	.Distinct           = {name = "distinct", seq_mask = 1, flags = {.Serial}},
	.Sort               = {name = "sort", min_args = 1, max_args = 2, seq_mask = 1, flags = {.Serial}},
	.Reverse            = {name = "reverse", seq_mask = 1, flags = {.Serial}},
	.Flatten            = {name = "flatten", min_args = 1, max_args = 2, seq_mask = 1},
	.Zip                = {name = "zip", min_args = 1, max_args = BUILTIN_VARIADIC, result = .Sequence, flags = {.Seq_Any}},
	.Css                = {name = "css", min_args = 2, max_args = 3, result = .Sequence},
	.Xpath              = {name = "xpath", min_args = 2, max_args = 3, result = .Sequence},
	.Jsonpath           = {name = "jsonpath", min_args = 2, max_args = 3, result = .Sequence},
	.Decode             = {name = "decode", min_args = 2, max_args = 2},
	.Try_Decode         = {name = "try_decode", min_args = 2, max_args = 2},
	.Encode             = {name = "encode", min_args = 2, max_args = 2},
	.Parse              = {name = "parse", min_args = 2, max_args = 3},
	.Try_Parse          = {name = "try_parse", min_args = 2, max_args = 3},
	.Ltrim              = {name = "ltrim", min_args = 1, max_args = 2},
	.Rtrim              = {name = "rtrim", min_args = 1, max_args = 2},
	.Substr             = {name = "substr", min_args = 2, max_args = 3},
	.Clean_Whitespace   = {name = "clean_whitespace"},
	.Pad_Left           = {name = "pad_left", min_args = 2, max_args = 3},
	.Pad_Right          = {name = "pad_right", min_args = 2, max_args = 3},
	.To_Snake           = {name = "to_snake"},
	.To_Camel           = {name = "to_camel"},
	.To_Kebab           = {name = "to_kebab"},
	.To_Pascal          = {name = "to_pascal"},
	.Graphemes          = {name = "graphemes"},
	.Grapheme_Length    = {name = "grapheme_length"},
	.Grapheme_Slice     = {name = "grapheme_slice", min_args = 2, max_args = 3},
	.Is_Empty           = {name = "is_empty"},
	.Nullif             = {name = "nullif", min_args = 2, max_args = 2},
	.Chunk              = {name = "chunk", min_args = 2, max_args = 2, seq_mask = 1},
	.Union              = {name = "union", min_args = 2, max_args = 2, seq_mask = 3},
	.Intersect          = {name = "intersect", min_args = 2, max_args = 2, seq_mask = 3},
	.Except             = {name = "except", min_args = 2, max_args = 2, seq_mask = 3},
	.Deep_Merge         = {name = "deep_merge", min_args = 2, max_args = 2},
	.Flatten_Keys       = {name = "flatten_keys", min_args = 1, max_args = 2},
	.Unflatten_Keys     = {name = "unflatten_keys", min_args = 1, max_args = 2},
	.Rename_Keys        = {name = "rename_keys", min_args = 2, max_args = 2},
	.Prune_Nulls        = {name = "prune_nulls"},
	.Median             = {name = "median", seq_mask = 1},
	.Variance           = {name = "variance", seq_mask = 1},
	.Stddev             = {name = "stddev", seq_mask = 1},
	.Sample_Variance    = {name = "sample_variance", seq_mask = 1},
	.Sample_Stddev      = {name = "sample_stddev", seq_mask = 1},
	.Iqr                = {name = "iqr", seq_mask = 1},
	.Mad                = {name = "mad", seq_mask = 1},
	.Mode               = {name = "mode", seq_mask = 1},
	.Corr               = {name = "corr", min_args = 2, max_args = 2, seq_mask = 3},
	.Cov                = {name = "cov", min_args = 2, max_args = 2, seq_mask = 3},
	.Linreg             = {name = "linreg", min_args = 2, max_args = 2, seq_mask = 3},
	.Zscore             = {name = "zscore", seq_mask = 1},
	.Minmax_Scale       = {name = "minmax_scale", seq_mask = 1},
	.Frequency          = {name = "frequency", seq_mask = 1},
	.Histogram          = {name = "histogram", min_args = 2, max_args = 2, seq_mask = 1},
	.Ewma               = {name = "ewma", min_args = 2, max_args = 2, seq_mask = 1},
	.Summary            = {name = "summary", seq_mask = 1},
	.Abs                = {name = "abs"},
	.Floor              = {name = "floor"},
	.Ceil               = {name = "ceil"},
	.Round              = {name = "round", min_args = 1, max_args = 2},
	.Trunc              = {name = "trunc"},
	.Sqrt               = {name = "sqrt"},
	.Pow                = {name = "pow", min_args = 2, max_args = 2},
	.Clamp              = {name = "clamp", min_args = 3, max_args = 3},
	.Log                = {name = "log"},
	.Log10              = {name = "log10"},
	.Log2               = {name = "log2"},
	.Exp                = {name = "exp"},
	.Sin                = {name = "sin"},
	.Cos                = {name = "cos"},
	.Tan                = {name = "tan"},
	.To_Bytes           = {name = "to_bytes"},
	.Try_String         = {name = "try_string"},
	.Try_Bytes          = {name = "try_bytes"},
	.To_Rfc3339         = {name = "to_rfc3339"},
	.From_Rfc3339       = {name = "from_rfc3339"},
	.Date_Trunc         = {name = "date_trunc", min_args = 2, max_args = 2},
	.Date_Part          = {name = "date_part", min_args = 2, max_args = 2},
	.Parse_Duration     = {name = "parse_duration"},
	.Format_Duration    = {name = "format_duration"},
	.Md5                = {name = "md5"},
	.Sha1               = {name = "sha1"},
	.Sha256             = {name = "sha256"},
	.Sha512             = {name = "sha512"},
	.Crc32              = {name = "crc32"},
	.Hmac_Sha256        = {name = "hmac_sha256", min_args = 2, max_args = 2},
	.Hmac_Sha512        = {name = "hmac_sha512", min_args = 2, max_args = 2},
	.Hex_Encode         = {name = "hex_encode"},
	.Hex_Decode         = {name = "hex_decode"},
	.Base64_Encode      = {name = "base64_encode"},
	.Base64_Decode      = {name = "base64_decode"},
	.Base64url_Encode   = {name = "base64url_encode"},
	.Base64url_Decode   = {name = "base64url_decode"},
	.Uri_Encode         = {name = "uri_encode"},
	.Uri_Decode         = {name = "uri_decode"},
	.Html_Escape        = {name = "html_escape"},
	.Parse_Url          = {name = "parse_url"},
	.Parse_Query_String = {name = "parse_query_string"},
	.Parse_Logfmt       = {name = "parse_logfmt"},
	.Numfmt             = {name = "numfmt", min_args = 2, max_args = 2},
	.Ip_Valid           = {name = "ip_valid"},
	.Ip_Class           = {name = "ip_class"},
	.Ip_Canonical       = {name = "ip_canonical"},
	.Ip_In_Cidr         = {name = "ip_in_cidr", min_args = 2, max_args = 2},
	.Infer_Type         = {name = "infer_type"},
	.Cumsum             = {name = "cumsum", seq_mask = 1, flags = {.Serial}},
	.Cummin             = {name = "cummin", seq_mask = 1, flags = {.Serial}},
	.Cummax             = {name = "cummax", seq_mask = 1, flags = {.Serial}},
	.Deltas             = {name = "deltas", seq_mask = 1, flags = {.Serial}},
	.Moving_Avg         = {name = "moving_avg", min_args = 2, max_args = 2, seq_mask = 1, flags = {.Serial}},
	.Pct_Change         = {name = "pct_change", seq_mask = 1, flags = {.Serial}},
	.Windows            = {name = "windows", min_args = 2, max_args = 2, seq_mask = 1, flags = {.Serial}},
	.Fill_Forward       = {name = "fill_forward", seq_mask = 1, flags = {.Serial}},
	.Fill_Backward      = {name = "fill_backward", seq_mask = 1, flags = {.Serial}},
	.Pivot              = {name = "pivot", min_args = 4, max_args = 4, seq_mask = 1, flags = {.Serial}},
	.Melt               = {name = "melt", min_args = 2, max_args = 4, seq_mask = 1},
	.Unnest             = {name = "unnest", min_args = 2, max_args = 2, seq_mask = 1},
	.Unsparsify         = {name = "unsparsify", min_args = 1, max_args = 2, seq_mask = 1, flags = {.Serial}},
	.Merge_Patch        = {name = "merge_patch", min_args = 2, max_args = 2},
	.Prune              = {name = "prune"},
	.Dedup              = {name = "dedup", seq_mask = 1, flags = {.Serial}},
	.Fractions          = {name = "fractions", seq_mask = 1, flags = {.Serial}},
	.Base32_Encode      = {name = "base32_encode"},
	.Base32_Decode      = {name = "base32_decode"},
	.Base58_Encode      = {name = "base58_encode"},
	.Base58_Decode      = {name = "base58_decode"},
	.Uuid_V7            = {name = "uuid_v7", min_args = 0, max_args = 1},
}

@(private)
builtin_meta :: #force_inline proc "contextless" (id: Builtin_Id) -> Builtin_Meta {
	m := BUILTINS[id]
	if m.max_args == 0 && id > .Invalid {
		m.min_args = 1
		m.max_args = 1
	}
	return m
}

@(private)
builtin_arg_accepts_seq :: #force_inline proc "contextless" (meta: Builtin_Meta, i: int) -> bool {
	return .Seq_Any in meta.flags || (i < 8 && ((meta.seq_mask >> u8(i)) & 1) != 0)
}

@(private)
builtin_lookup :: proc "contextless" (name: string) -> (Builtin_Id, bool) {
	if len(name) == 0 { return .Invalid, false }
	for meta, id in BUILTINS {
		if len(meta.name) > 0 && meta.name == name { return id, true }
	}
	return .Invalid, false
}

// Prebound host bindings (not keywords, except `input`, which is reserved for its declaration form).
@(private)
Host_Binding_Kind :: enum u8 {
	Input,
	Inputs,
	Args,
	Sources,
}

@(private)
Bin_Op :: enum u8 {
	Add,
	Sub,
	Mul,
	Div,
	Rem,
	Coalesce,
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	In,
	Not_In,
	Same,
	Is,
	And,
	Or,
}

@(private)
Un_Op :: enum u8 {
	Neg,
	Not,
}

@(private)
Expr_Kind :: enum u8 {
	Absent,
	Null,
	Bool,
	Int,
	Float,
	String,
	Interp,
	Pattern_Literal,
	Array,
	Object,
	Ident,
	Call,
	Member,
	Opt_Member,
	Fact,
	Attr,
	Index,
	Opt_Index,
	Slice,
	Opt_Slice,
	Projection,
	Unary,
	Binary,
	With,
	If,
	Match,
	For,
	Group,
}

@(private)
Pattern_Literal_Kind :: enum u8 {
	Regex,
	Glob,
	Structural,
	Peg,
}

@(private)
Array_Item :: struct {
	expr:   ^Expr,
	spread: bool,
}

@(private)
Object_Field :: struct {
	key:      string,
	key_expr: ^Expr, // computed key `[expr]: value`
	value:    ^Expr,
	spread:   bool, // `...expr`
}

@(private)
Interp_Part :: struct {
	text: string,
	expr: ^Expr, // nil for a literal text part
}

@(private)
With_Entry :: struct {
	is_attr: bool, // false: @fact, true: &attr
	name:    string,
	value:   ^Expr,
}

@(private)
Expr :: struct {
	kind:   Expr_Kind,
	offset: int,
	span:   Span,
	cat:    Category,

	// Literal payloads (integers and floats are parsed once at compile time).
	bool_val:  bool,
	int_val:   i64,
	float_val: f64,
	text:      string,

	// Interpolated string.
	parts: []Interp_Part,

	// Pattern literal (`~r`, `~g`, `~p`).
	pattern_kind:  Pattern_Literal_Kind,
	pattern_index: int,
	pattern_text:  string,
	pattern_flags: string,
	regex_flags:   regex.Flags,
	pattern:       ^Pattern,

	// Array/object constructors.
	items:              []Array_Item,
	fields:             []Object_Field,
	static_unique_keys: bool,

	// Identifier resolution.
	name:       string,
	slot:       int,
	is_builtin: bool,
	host:       Host_Binding_Kind,
	is_param:   bool,
	param_id:   int,

	// Call.
	args:            []^Expr,
	call_is_builtin: bool,
	call_builtin:    Builtin_Id,
	call_def:        int,
	call_name:       string,
	map_arg_idx:     int, // >= 0 when auto-mapping over a single Sequence argument

	// Postfix access and operators.
	base:     ^Expr,
	a:        ^Expr,
	b:        ^Expr,
	lo:       ^Expr,
	hi:       ^Expr,
	op:       Bin_Op,
	unop:     Un_Op,
	with_entries: []With_Entry,

	// Conditional.
	cond:      ^Expr,
	then_expr: ^Expr,
	else_expr: ^Expr,
	has_else:  bool,

	// Match.
	subject: ^Expr,
	arms:    []Match_Arm,

	// Scope blocks.
	for_block:   ^For_Block,
	group_block: ^Group_Block,
}

@(private)
Pattern_Kind :: enum u8 {
	Wildcard,
	Bind,
	Absent,
	Null,
	Bool,
	Int,
	Float,
	String,
	Array,
	Record,
	Regex,
	Glob,
	Structural,
	Peg,
	Or,
}

@(private)
Pattern_Field :: struct {
	key:     string,
	pattern: ^Pattern,
}

@(private)
Pattern_Capture :: struct {
	name: string,
	slot: int,
}

@(private)
Pattern :: struct {
	kind:    Pattern_Kind,
	offset:  int,
	span:    Span,
	name:    string,
	bool_val: bool,
	int_val: i64,
	float_val: f64,
	text:    string,
	flags:   string,
	regex_flags: regex.Flags,
	pattern_index: int,

	items: []^Pattern,
	fields: []Pattern_Field,
	alts:  []^Pattern,

	has_rest:  bool,
	rest_name: string,
	rest_slot: int,

	inner: ^Pattern, // Structural (~p{ ... })

	// Resolution assigned when bound in a match arm or pattern position.
	slot:     int,
	captures: []Pattern_Capture,
}

@(private)
Group_Key :: struct {
	name:     string,
	has_name: bool,
	expr:     ^Expr,
	offset:   int,
	span:     Span,
	slot:     int,
}

@(private)
Clause_Kind :: enum u8 {
	Let,
	Where,
	Join,
	Order,
	Limit,
	Offset,
}

@(private)
Join_Kind :: enum u8 {
	Inner,
	Left,
	Semi,
	Anti,
}

@(private)
Order_Item :: struct {
	expr:       ^Expr,
	descending: bool,
	has_nulls:  bool,
	nulls_first: bool,
}

@(private)
Clause :: struct {
	kind:   Clause_Kind,
	offset: int,
	span:   Span,

	// Let / Where / Limit / Offset.
	name:      string,
	type_expr: ^Type_Expr,
	has_type:  bool,
	expr:      ^Expr,
	slot:      int,

	// Join.
	join_kind: Join_Kind,
	pattern:   ^Pattern,
	on:        ^Expr,

	// Order by.
	order_items: []Order_Item,
}

@(private)
Terminal_Kind :: enum u8 {
	None,
	Yield,
	Nested,
}

@(private)
For_Block :: struct {
	pattern:              ^Pattern,
	source:               ^Expr,
	clauses:              []Clause,
	terminal:             Terminal_Kind,
	terminal_expr:        ^Expr,
	nested:               ^Expr, // nested `for` or `group` expression when terminal == .Nested
	cat:                  Category,
	offset:               int,
	span:                 Span,
	// Precomputed static-checker metadata for evaluator fast paths.
	bind_slot:            int,
	has_join:             bool,
	order_idx:            int,
	limit_expr:           ^Expr,
	offset_expr:          ^Expr,
	is_simple_filter_map: bool,
}

@(private)
Group_Block :: struct {
	is_nested:     bool,
	offset:        int,
	span:          Span,
	pattern:       ^Pattern,
	source:        ^Expr,
	element:       ^Expr, // nested group element expression
	keys:          []Group_Key,
	into_name:     string,
	into_has_name: bool,
	into_offset:   int,
	into_slot:     int,
	// Precomputed static-checker metadata for evaluator fast paths.
	bind_slot:     int,
	clauses:       []Clause,
	terminal:      Terminal_Kind,
	terminal_expr: ^Expr,
	cat:           Category,
}

@(private)
Match_Arm :: struct {
	pattern:   ^Pattern,
	guard:     ^Expr,
	has_guard: bool,
	body:      ^Expr,
	body_type: ^Type_Expr,
	offset:    int,
	span:      Span,
}

@(private)
Type_Kind :: enum u8 {
	Bool,
	Int,
	Float,
	Number,
	String,
	Bytes,
	Date,
	Time,
	Datetime,
	Any,
	Array,
	Map,
	Named,
}

@(private)
Type_Expr :: struct {
	kind:          Type_Kind,
	offset:        int,
	span:          Span,
	name:          string,        // Named shape name (or synthetic name for compiled inline object)
	element:       ^Type_Expr,
	key:           ^Type_Expr,
	fields:        []Shape_Field, // Inline object type fields when is_inline == true
	plan_idx:      int,           // Index into Program.shapes when has_plan == true
	compiled_plan: ^check.Plan,   // Arena-owned schema plan for non-shape compound/temporal types
	open:          bool,          // Inline object type allows extra fields (`...`)
	is_inline:     bool,          // True for inline `{ field: Type, ... }` object types
	nullable:      bool,
	has_plan:      bool,
}

@(private)
Shape_Field :: struct {
	name:      string,
	optional:  bool,
	type_expr: ^Type_Expr,
	offset:    int,
	span:      Span,
}

@(private)
Shape_Decl :: struct {
	name:    string,
	fields:  []Shape_Field,
	open:    bool,
	offset:  int,
	span:    Span,
}

@(private)
Source_Spec_Kind :: enum u8 {
	Text,
	Call,
}

@(private)
Source_Spec :: struct {
	kind:   Source_Spec_Kind,
	text:   string,
	name:   string,
	args:   []^Expr,
	offset: int,
	span:   Span,
}

@(private)
Decl_Kind :: enum u8 {
	Input,
	Let,
	Shape,
	Source,
	Def,
	Include,
}

// A `def` parameter. `p: seq` takes a Sequence or an array's elements; `p: T` checks a value at call time.
@(private)
Def_Param :: struct {
	name:      string,
	offset:    int,
	span:      Span,
	type_expr: ^Type_Expr,
	is_seq:    bool,
	label:     string, // "parameter 'p' of 'f'" when annotated
}

@(private)
Decl :: struct {
	kind:        Decl_Kind,
	offset:      int,
	span:        Span,
	name:        string,
	name_offset: int,

	pattern:       ^Pattern,
	type_expr:     ^Type_Expr,
	has_type:      bool,
	expr:          ^Expr,
	source_spec:   Source_Spec,
	params:        []Def_Param,
	param_slots:   []int,
	param_ids:     []int,

	shape:         ^Shape_Decl,
	def_index:     int,
	slot:          int,
}

@(private)
LValue_Kind :: enum u8 {
	Root,
	Member,
	Fact,
	Attr,
	Index,
}

@(private)
LValue :: struct {
	kind:   LValue_Kind,
	offset: int,
	span:   Span,
	base:   ^LValue,
	name:   string,
	index:  ^Expr,

	// Resolution for a Root lvalue.
	slot:       int,
	is_builtin: bool,
	host:       Host_Binding_Kind,
}

@(private)
Change_Kind :: enum u8 {
	Set,
	Drop,
	Rename,
	Insert,
	Append,
	Prepend,
	Move,
	Merge,
}

@(private)
Change :: struct {
	kind:            Change_Kind,
	offset:          int,
	span:            Span,
	lvalue:          ^LValue,
	value:           ^Expr,
	before:          bool,
	new_name:        string,
	target:          ^LValue,
	insert_is_obj:   bool,
	insert_key:      string,
	insert_key_expr: ^Expr,
}

@(private)
Update_Item_Kind :: enum u8 {
	Change,
	For,
}

@(private)
Update_Item :: struct {
	kind:    Update_Item_Kind,
	offset:  int,
	span:    Span,
	change:  Change,
	pattern: ^Pattern,
	source:  ^Expr,
	clauses: []Clause,
	items:   []Update_Item,
}

@(private)
Update_Block :: struct {
	items:  []Update_Item,
	offset: int,
	span:   Span,
}

@(private)
Check_Item_Kind :: enum u8 {
	Assert,
	Warn,
	For,
}

@(private)
Check_Item :: struct {
	kind:     Check_Item_Kind,
	is_let:   bool, // True for a block-level `let` item (stored in `clauses[0]` with `source == nil`)
	offset:   int,
	span:     Span,
	target:   ^Expr,
	has_on:   bool,
	cond:     ^Expr,
	message:  ^Expr,
	has_else: bool,
	pattern:  ^Pattern,
	source:   ^Expr,
	clauses:  []Clause,
	items:    []Check_Item,
}

@(private)
Check_Block :: struct {
	items:  []Check_Item,
	offset: int,
	span:   Span,
}

Body_Kind :: enum u8 {
	Expr,
	Update,
	Check,
}

@(private)
Capture_Type :: enum u8 {
	String,
	Int,
	Float,
	Bool,
}

@(private)
Compiled_Pattern :: struct {
	kind:          Pattern_Literal_Kind,
	flags_text:    string,
	flags:         regex.Flags,
	pattern:       string, // compiled Oniguruma expression (expanded for regex fragments, generated for globs)
	regex:         ^regex.Regex,
	capture_types: []Capture_Type, // parallel to regex.group_names(regex); nil when all captures are plain strings
}

@(private)
Compiled_Peg :: struct {
	source: string,
	prog:   ^peg.Program,
}

@(private)
Compiled_Shape :: struct {
	name:        string,
	description: rules.Description,
	plan:        check.Plan,
}

// Immutable compiled sq program. Safe to share across concurrent runs.
Program :: struct {
	decls:     []Decl,
	defs:      []^Decl,
	body:      ^Expr,
	update:    ^Update_Block,
	check:     ^Check_Block,
	body_kind: Body_Kind,
	input_type: ^Type_Expr,

	patterns:        []Compiled_Pattern,
	struct_patterns: []^Pattern,
	pegs:            []Compiled_Peg,
	shapes:          []Compiled_Shape,
	warnings:                []Compile_Warning,
	sources:                 []Source_File,
	source:                  string, // aliases `sources[0].text` when `len(sources) > 0`
	slot_count:              int,
	max_depth:               int,
	uses_args:               bool,
	uses_sources:            bool,
	args_whole_used:         bool,
	sources_whole_used:      bool,
	uses_facts:              bool,
	uses_provenance:         bool,
	referenced_args:         []string,
	referenced_sources:      []string,
	referenced_source_spans: []Span,

	arena:     mem.Dynamic_Arena,
	arena_ready: bool,
	allocator: runtime.Allocator,
	backing:   runtime.Allocator,
}

// Returns the `Source_File` referenced by `span.file_id` (falling back to `prog.source` for file 0).
program_source_for :: proc "contextless" (prog: ^Program, span: Span) -> (sf: Source_File, ok: bool) {
	if prog == nil { return {}, false }
	if int(span.file_id) < len(prog.sources) {
		return prog.sources[span.file_id], true
	}
	if span.file_id == 0 && len(prog.source) > 0 {
		return Source_File{text = prog.source}, true
	}
	return {}, false
}

// Computes 1-based `(line, col)` for `span.lo` within its owning `Source_File`.
span_line_col :: proc "contextless" (prog: ^Program, span: Span) -> (line, col: int) {
	sf, ok := program_source_for(prog, span)
	if !ok { return 1, 1 }
	return peg.offset_to_line_col(sf.text, span.lo)
}

// Default maximum recursive-nesting depth for parser and static checker frames.
@(private)
DEFAULT_MAX_DEPTH :: 256

@(private)
Walk_Action :: enum u8 {
	Continue,
	Skip_Children,
	Stop,
}

@(private)
Walk_Status :: enum u8 {
	Done,
	Stopped,
	Depth_Exceeded,
}

@(private)
Expr_Walk_Proc :: #type proc(e: ^Expr, user: rawptr) -> Walk_Action

// Walks `e` and all descendant expressions (including `Clause`, `For_Block`, `Group_Block`,
// and computed object `key_expr`) up to `max_depth`.
@(private)
expr_walk :: proc(e: ^Expr, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> Walk_Status {
	if e == nil { return .Done }
	if depth > max_depth { return .Depth_Exceeded }
	switch fn(e, user) {
	case .Stop:          return .Stopped
	case .Skip_Children: return .Done
	case .Continue:
	}
	next := depth + 1
	switch e.kind {
	case .Absent, .Null, .Bool, .Int, .Float, .String, .Pattern_Literal, .Ident:
		return .Done
	case .Interp:
		for part in e.parts {
			if st := expr_walk(part.expr, fn, user, max_depth, next); st != .Done { return st }
		}
	case .Array:
		for item in e.items {
			if st := expr_walk(item.expr, fn, user, max_depth, next); st != .Done { return st }
		}
	case .Object:
		for f in e.fields {
			if st := expr_walk(f.key_expr, fn, user, max_depth, next); st != .Done { return st }
			if st := expr_walk(f.value, fn, user, max_depth, next); st != .Done { return st }
		}
	case .Call:
		for arg in e.args {
			if st := expr_walk(arg, fn, user, max_depth, next); st != .Done { return st }
		}
	case .Member, .Opt_Member, .Fact, .Attr, .Projection:
		return expr_walk(e.base, fn, user, max_depth, next)
	case .Index, .Opt_Index:
		if st := expr_walk(e.base, fn, user, max_depth, next); st != .Done { return st }
		return expr_walk(e.lo, fn, user, max_depth, next)
	case .Slice, .Opt_Slice:
		if st := expr_walk(e.base, fn, user, max_depth, next); st != .Done { return st }
		if st := expr_walk(e.lo, fn, user, max_depth, next); st != .Done { return st }
		return expr_walk(e.hi, fn, user, max_depth, next)
	case .Unary:
		return expr_walk(e.a, fn, user, max_depth, next)
	case .Binary:
		if st := expr_walk(e.a, fn, user, max_depth, next); st != .Done { return st }
		return expr_walk(e.b, fn, user, max_depth, next)
	case .With:
		if st := expr_walk(e.base, fn, user, max_depth, next); st != .Done { return st }
		for entry in e.with_entries {
			if st := expr_walk(entry.value, fn, user, max_depth, next); st != .Done { return st }
		}
	case .If:
		if st := expr_walk(e.cond, fn, user, max_depth, next); st != .Done { return st }
		if st := expr_walk(e.then_expr, fn, user, max_depth, next); st != .Done { return st }
		if e.has_else {
			return expr_walk(e.else_expr, fn, user, max_depth, next)
		}
	case .Match:
		if st := expr_walk(e.subject, fn, user, max_depth, next); st != .Done { return st }
		for arm in e.arms {
			if arm.has_guard {
				if st := expr_walk(arm.guard, fn, user, max_depth, next); st != .Done { return st }
			}
			if st := expr_walk(arm.body, fn, user, max_depth, next); st != .Done { return st }
		}
	case .For:
		fb := e.for_block
		if fb == nil { return .Done }
		if st := expr_walk(fb.source, fn, user, max_depth, next); st != .Done { return st }
		if st := expr_walk_clauses(fb.clauses, fn, user, max_depth, next); st != .Done { return st }
		switch fb.terminal {
		case .Yield:  return expr_walk(fb.terminal_expr, fn, user, max_depth, next)
		case .Nested: return expr_walk(fb.nested, fn, user, max_depth, next)
		case .None:
		}
	case .Group:
		gb := e.group_block
		if gb == nil { return .Done }
		if st := expr_walk(gb.element if gb.is_nested else gb.source, fn, user, max_depth, next); st != .Done { return st }
		for key in gb.keys {
			if st := expr_walk(key.expr, fn, user, max_depth, next); st != .Done { return st }
		}
		if st := expr_walk_clauses(gb.clauses, fn, user, max_depth, next); st != .Done { return st }
		switch gb.terminal {
		case .Yield, .Nested: return expr_walk(gb.terminal_expr, fn, user, max_depth, next)
		case .None:
		}
	}
	return .Done
}

@(private)
expr_walk_clauses :: proc(clauses: []Clause, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> Walk_Status {
	if depth > max_depth { return .Depth_Exceeded }
	next := depth + 1
	for cl in clauses {
		switch cl.kind {
		case .Let, .Where, .Limit, .Offset:
			if st := expr_walk(cl.expr, fn, user, max_depth, next); st != .Done { return st }
		case .Join:
			if st := expr_walk(cl.expr, fn, user, max_depth, next); st != .Done { return st }
			if st := expr_walk(cl.on, fn, user, max_depth, next); st != .Done { return st }
		case .Order:
			for item in cl.order_items {
				if st := expr_walk(item.expr, fn, user, max_depth, next); st != .Done { return st }
			}
		}
	}
	return .Done
}

@(private)
lvalue_walk :: proc(lv: ^LValue, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> Walk_Status {
	if lv == nil { return .Done }
	if depth > max_depth { return .Depth_Exceeded }
	next := depth + 1
	switch lv.kind {
	case .Root:
		return .Done
	case .Member, .Fact, .Attr:
		return lvalue_walk(lv.base, fn, user, max_depth, next)
	case .Index:
		if st := lvalue_walk(lv.base, fn, user, max_depth, next); st != .Done { return st }
		return expr_walk(lv.index, fn, user, max_depth, next)
	}
	return .Done
}

@(private)
update_item_walk :: proc(item: ^Update_Item, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> Walk_Status {
	if item == nil { return .Done }
	if depth > max_depth { return .Depth_Exceeded }
	next := depth + 1
	switch item.kind {
	case .Change:
		ch := &item.change
		if st := lvalue_walk(ch.lvalue, fn, user, max_depth, next); st != .Done { return st }
		if st := lvalue_walk(ch.target, fn, user, max_depth, next); st != .Done { return st }
		if ch.insert_is_obj {
			if st := expr_walk(ch.insert_key_expr, fn, user, max_depth, next); st != .Done { return st }
		}
		return expr_walk(ch.value, fn, user, max_depth, next)
	case .For:
		if st := expr_walk(item.source, fn, user, max_depth, next); st != .Done { return st }
		if st := expr_walk_clauses(item.clauses, fn, user, max_depth, next); st != .Done { return st }
		for &sub in item.items {
			if st := update_item_walk(&sub, fn, user, max_depth, next); st != .Done { return st }
		}
	}
	return .Done
}

@(private)
update_walk :: proc(ub: ^Update_Block, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> Walk_Status {
	if ub == nil { return .Done }
	for &item in ub.items {
		if st := update_item_walk(&item, fn, user, max_depth, depth); st != .Done { return st }
	}
	return .Done
}

@(private)
check_item_walk :: proc(item: ^Check_Item, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> Walk_Status {
	if item == nil { return .Done }
	if depth > max_depth { return .Depth_Exceeded }
	next := depth + 1
	switch item.kind {
	case .Assert, .Warn:
		if item.has_on {
			if st := expr_walk(item.target, fn, user, max_depth, next); st != .Done { return st }
		}
		if st := expr_walk(item.cond, fn, user, max_depth, next); st != .Done { return st }
		if item.has_else {
			if st := expr_walk(item.message, fn, user, max_depth, next); st != .Done { return st }
		}
	case .For:
		if st := expr_walk(item.source, fn, user, max_depth, next); st != .Done { return st }
		if st := expr_walk_clauses(item.clauses, fn, user, max_depth, next); st != .Done { return st }
		for &sub in item.items {
			if st := check_item_walk(&sub, fn, user, max_depth, next); st != .Done { return st }
		}
	}
	return .Done
}

@(private)
check_walk :: proc(cb: ^Check_Block, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH, depth := 0) -> Walk_Status {
	if cb == nil { return .Done }
	for &item in cb.items {
		if st := check_item_walk(&item, fn, user, max_depth, depth); st != .Done { return st }
	}
	return .Done
}

// Walks every expression in `prog` (declarations and body/update/check block) up to `max_depth`.
@(private)
program_walk :: proc(prog: ^Program, fn: Expr_Walk_Proc, user: rawptr, max_depth := DEFAULT_MAX_DEPTH) -> Walk_Status {
	if prog == nil { return .Done }
	for &d in prog.decls {
		switch d.kind {
		case .Let, .Def:
			if st := expr_walk(d.expr, fn, user, max_depth); st != .Done { return st }
		case .Source:
			if d.source_spec.kind == .Call {
				for arg in d.source_spec.args {
					if st := expr_walk(arg, fn, user, max_depth); st != .Done { return st }
				}
			}
		case .Input, .Shape, .Include:
		}
	}
	switch prog.body_kind {
	case .Expr:   return expr_walk(prog.body, fn, user, max_depth)
	case .Update: return update_walk(prog.update, fn, user, max_depth)
	case .Check:  return check_walk(prog.check, fn, user, max_depth)
	}
	return .Done
}
