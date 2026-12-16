package cli

import "base:runtime"
import "core:os"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:stury"

@(private)
VERSION_DEFINE :: #config(STURY_VERSION, "0.4.5")
VERSION :: VERSION_DEFINE[1:len(VERSION_DEFINE) - 1] when len(VERSION_DEFINE) >= 2 && (VERSION_DEFINE[0] == '"' || VERSION_DEFINE[0] == '\'') && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == VERSION_DEFINE[0] else VERSION_DEFINE
@(private)
GIT_HASH_DEFINE :: #config(STURY_GIT_HASH, "")
when len(GIT_HASH_DEFINE) >= 2 {
	GIT_HASH :: GIT_HASH_DEFINE[1:len(GIT_HASH_DEFINE) - 1] when (GIT_HASH_DEFINE[0] == '"' || GIT_HASH_DEFINE[0] == '\'') && GIT_HASH_DEFINE[len(GIT_HASH_DEFINE) - 1] == GIT_HASH_DEFINE[0] else GIT_HASH_DEFINE
} else {
	GIT_HASH :: GIT_HASH_DEFINE
}
@(private = "file")
BUILD_CONFIG_BASE :: "odin " + ODIN_VERSION + " -target:" + ODIN_OS_STRING + "_" + ODIN_ARCH_STRING + " " + OPT_MODE
@(private)
BUILD_CONFIG :: (BUILD_CONFIG_BASE + " git:" + GIT_HASH) when len(GIT_HASH) > 0 else BUILD_CONFIG_BASE
@(private)
VERSION_LINE :: "stury-" + VERSION + "\n"
@(private)
BUILD_CONFIG_LINE :: BUILD_CONFIG + "\n"

@(private)
SERVE_MAX_TIMEOUT_MS :: u64(max(i64)) / 1_000_000
@(private)
SERVE_MAX_CONNS_CAP :: 4096
@(private)
SERVE_DEFAULT_MAX_MEMORY :: u64(256 << 20)
@(private)
SERVE_DEFAULT_MAX_NODES :: u64(1_000_000)
@(private)
SERVE_DEFAULT_MAX_STEPS :: u64(10_000_000)
@(private)
SERVE_DEFAULT_EXPANSION :: u64(1_000_000)

@(private = "file")
OPT_MODE :: "-o:speed" when ODIN_OPTIMIZATION_MODE == .Speed else "-o:aggressive" when ODIN_OPTIMIZATION_MODE == .Aggressive else "-o:size" when ODIN_OPTIMIZATION_MODE == .Size else "-o:minimal" when ODIN_OPTIMIZATION_MODE == .Minimal else "-o:none"

@(private)
Command :: enum u8 { Run, Check, Fmt, Edit, Schema, Diff, Inspect, Completions, Config, Serve }
@(private)
Schema_Verb :: enum u8 { None, Infer, Sample, Odin, Check, Diff }
@(private)
Config_Action :: enum u8 { Show, Schema, Init }
@(private)
Help_Topic :: enum u8 { None, Sql, Jsonpath, Xpath, Css, Json, Csv, Yaml, Xml, Html, Toml, Dotenv, Ini, Hcl, Cbor, Msgpack, Columnar, Sheet }
@(private)
Compat :: enum u8 { None, Backward, Forward, Full }
@(private)
Report_Kind :: enum u8 { Lines, Basic, Problem, Json, Sarif, Github, Gitlab, Junit, Ndjson }
@(private)
Color_Mode :: enum u8 { Auto, Always, Never }
@(private)
Output_Render :: enum u8 { None, Table, Markdown }
@(private)
Path_Out_Dialect :: enum u8 { None, Jq, Jsonpath, Xpath, Css }
@(private)
Var_Kind :: enum u8 { Arg, Arg_Json, Raw_File, Slurp_File }
@(private)
Rest_Mode :: enum u8 { Files, Args, Json_Args }
@(private)
Compress_Mode :: enum u8 { None, Auto, Gzip, Zstd, Lz4 }
@(private)
Decompress_Mode :: enum u8 { Auto, None, Gzip, Zstd, Zlib, Lz4, Bzip2, Xz }

@(private, rodata)
REPORT_CHOICES := [?]string{"lines", "basic", "problem", "json", "sarif", "github", "gitlab", "junit", "ndjson"}
@(private, rodata)
COMPAT_CHOICES := [?]string{"backward", "forward", "full"}
@(private, rodata)
XML_ARRAYS_CHOICES := [?]string{"auto", "always", "schema"}
@(private, rodata)
XML_MIXED_CHOICES := [?]string{"reject", "allow"}
@(private, rodata)
YAML_SCHEMA_CHOICES := [?]string{"core", "json", "failsafe", "1.1"}
@(private, rodata)
OUT_YAML_SCHEMA_CHOICES := [?]string{"core", "json", "1.1"}
@(private, rodata)
OUT_YAML_SCHEMA_DIALECTS := [?]tape.Yaml_Dialect{.Core, .Json, .Yaml_1_1}
@(private, rodata)
DUPS_CHOICES := [?]string{"default", "last", "first", "all", "refuse"}
@(private, rodata)
SCHEMA_DRAFT_CHOICES := [?]string{"4", "6", "7", "2019-09", "2020-12"}
@(private, rodata)
SHELL_CHOICES := [?]string{"bash", "zsh", "fish"}
@(private, rodata)
COMPRESS_CHOICES := [?]string{"none", "auto", "gz", "zst", "lz4"}
@(private, rodata)
DECOMPRESS_CHOICES := [?]string{"auto", "none", "gz", "zst", "zlib", "lz4", "bz2", "xz"}
@(private, rodata)
ENCODING_CHOICES := [?]string{"auto", "utf-8", "utf-16", "utf-16le", "utf-16be", "utf-32", "utf-32le", "utf-32be", "latin1", "windows-1252"}
@(private, rodata)
PATH_OUT_CHOICES := [?]string{"jq", "jsonpath", "xpath", "css"}

@(private)
Var_Spec :: struct {
	name: string,
	raw:  string,
	kind: Var_Kind,
}

@(private)
Pos_Spec :: struct {
	raw:     string,
	is_json: bool,
}

@(private)
With_Spec :: struct {
	name:    string,
	path:    string,
	has_fmt: bool,
	spec:    engine.Spec,
	framing: engine.Framing,
}

@(private)
Cli_Flag :: enum u8 {
	Dups,
	Indent,
	Tab,
	Compact,
	Sort_Keys,
	Ascii,
	Color,
	From,
	Report,
	Baseline,
	Max_Errors,
	Schema,
	Schema_Ref,
	Schema_Draft,
	Format_Assert,
	No_Format,
	Skip_Bad,
	No_Ignore,
	Threads,
	Max_Depth,
	Max_Memory,
	Max_Steps,
	Max_Nodes,
	Expansion_Limit,
	Yaml_Schema,
	Out_Yaml_Schema,
	Xml_Arrays,
	Xml_Mixed,
	With_Attrs,
	Null_Missing_Columns,
	Unread_Entities,
	Non_Finite,
	Infer,
	Delimiter,
	Comment,
	No_Header,
	Ragged,
	Lazy_Quotes,
	Out_Delimiter,
	Out_Comment,
	Out_No_Header,
	Crlf,
	Grow_Header,
	Sheet,
	All_Sheets,
	Header_Row,
	Skip_Hidden_Sheets,
	Skip_Hidden_Rows,
	Skip_Hidden_Cols,
	Xinclude,
	Compress,
	Decompress,
	Zstd_Dict,
	Encoding,
	Encoding_Lossy,
	Table,
	Sheet_Range,
	Defined_Name,
	Out_Sheet,
	Fill_Merged,
}

@(private)
Schema_Ref_Map :: struct {
	prefix: string,
	dir:    string,
}

Options :: struct {
	command:           Command,
	schema_verb:       Schema_Verb,
	config_action:     Config_Action,
	help_topic:        Help_Topic,
	jsonpath:          bool,
	sql:               bool,
	xpath:             bool,
	css:               bool,
	xpath_ns:          [dynamic]stury.Xpath_Ns_Binding,
	xml_root:          string,
	xinclude:          bool,
	xinclude_base:     string,
	compress:          Compress_Mode,
	compress_level:    int,
	compress_level_set: bool,
	decompress:        Decompress_Mode,
	zstd_dict_path:    string,
	zstd_dict:         ^engine.Zstd_Dict, // non-owning; loaded and freed in `run_with_options`
	encoding:          engine.Encoding,
	encoding_set:      bool,
	encoding_lossy:    bool,
	compact:           bool,
	indent_set:        bool,
	tab:               bool,
	raw:               bool,
	join:              bool,
	raw0:              bool,
	ascii:             bool,
	sort_keys:         bool,
	unbuffered:        bool,
	null_input:        bool,
	slurp:             bool,
	records:           bool,
	raw_input:         bool,
	from_file:         bool,
	seq:               bool,
	stream:            bool,
	stream_errors:     bool,
	exit_status:       bool,
	where_mode:        bool,
	path_out:          Path_Out_Dialect,
	explain:           bool,
	explain_analyze:   bool,
	explain_config:    bool,
	in_place:          bool,
	recursive:         bool,
	yes:               bool,
	check:             bool,
	reflow:            bool,
	edit_anchors:      bool,
	overwrite_formulas: bool,
	edit_docs_mode:    Edit_Docs_Mode,
	edit_docs_ranges:  [dynamic]Edit_Doc_Range,
	diff_preview:      bool,
	follow:            bool,
	repl:              bool,
	each:              bool,
	no_filename:       bool,
	no_ignore:         bool,
	walked:            bool,
	walked_dir:        bool,
	has_from:          bool,
	has_to:            bool,
	to_jcs:            bool,
	canonical_jcs:     bool,
	skip_bad:          bool,
	infer:             bool,
	grow_header:       bool,
	dsv_in_set:        bool,
	dsv_out_set:       bool,
	schema_diff_mode:  bool,
	format_assert:     bool,
	no_formats:        schema.String_Formats,
	ranges:            bool,
	invalid:           bool,
	comments:          bool,
	emit_patch:        bool,
	emit_merge_patch:  bool,
	config_json:       bool,
	facts:             bool,
	diff_shape:        bool,
	with_attrs:        bool,
	show_help:         bool,
	concise_help:      bool,
	show_version:      bool,
	show_build_config:    bool,
	any_flag_seen:        bool,
	non_config_flag_seen: bool,
	serve_flag_seen:      bool,
	non_serve_flag_seen:  bool,
	no_config:            bool,
	no_baseline:          bool,
	no_file_refs:         bool,
	null_missing_columns: bool,
	config_affected:      bool,
	stdout_is_tty:        bool,
	stderr_is_tty:        bool,
	serve_allow_files:    bool,
	skip_fs:              bool, // skips os.exists/os.is_dir during pure in-memory arg validation
	serve_stdio:          bool,
	serve_socket:         string,
	serve_max_cache:      int,
	serve_max_request_bytes: u64,
	serve_idle_timeout_ms:    u64,
	serve_conn_timeout_ms:    u64,
	serve_request_timeout_ms: u64,
	serve_max_conns:          int,
	cli_set:              bit_set[Cli_Flag; u128],
	config_file:          string,
	baseline_root:        string,
	project_config:       ^Project_Config,
	indent:               i8,
	color_mode:        Color_Mode,
	from_spec:         engine.Spec,
	to_spec:           engine.Spec,
	from_framing:      engine.Framing,
	to_framing:        engine.Framing,
	to_name:           string,
	to_render:         Output_Render,
	dups:              tape.Duplicates,
	budget:            tape.Budget,
	threads:           int,
	max_width:         int,
	max_errors:        int,
	count:             int,
	sample:            int,
	seed:              u64,
	seed_set:          bool,
	quarantine:        string,
	output_file:       string,
	patch_file:        string,
	merge_patch_file:  string,
	has_range:         bool,
	range_spec:        engine.Range_Spec,
	plan_out:          string,
	plan_file:         string,
	schema_file:       string,
	schema_table:      string, // `--table NAME`: SQL DDL table to compile (empty = first table)
	schema_as_array:   bool, // internal: compile a DDL schema as an array of rows (tabular validation)
	schema_ref:        string,
	schema_ref_maps:   [dynamic]Schema_Ref_Map,
	schema_package:    string,
	schema_package_set: bool,
	old_schema:        string,
	new_schema:        string,
	schema_draft:      Maybe(schema.Draft),
	report:               Report_Kind,
	report_set:           bool,
	baseline_file:        string,
	update_baseline_file: string,
	compat:               Compat,
	allow_unknown:        bool,
	dsv_in:            tape.Dsv_Options,
	dsv_out:           tape.Dsv_Options,
	sheet_in:          tape.Sheet_Options,
	out_sheet:         string,
	sheet_out_flags:   tape.Sheet_Flags,
	dsv_tolerate:      tape.Tolerances,
	xml_tolerate:      tape.Tolerances,
	json_tolerate:     tape.Tolerances,
	xml_arrays:        tape.Xml_Arrays,
	xml_arrays_set:    bool,
	xml_mixed_allow:   bool,
	yaml_schema:         tape.Yaml_Dialect,
	yaml_schema_set:     bool,
	out_yaml_schema:     tape.Yaml_Dialect,
	out_yaml_schema_set: bool,
	doc_where:           Maybe(string),
	redact_paths:      [dynamic]string,
	diff_ignore_paths: [dynamic]string,
	diff_arrays:       engine.Diff_Arrays,
	diff_keys_raw:     [dynamic]string,
	diff_keys:         [dynamic]engine.Diff_Key_Rule,
	filter:            Maybe(string),
	check_filter:      Maybe(string),
	files:             [dynamic]string,
	filter_files:      []Walk_Filter_Hit,
	files_from:        string,
	globs:             [dynamic]Glob,
	unlisted:          ^map[string]os.Error,
	vars:              [dynamic]Var_Spec,
	with_sources:      [dynamic]With_Spec,
	positional:        [dynamic]Pos_Spec,
	lib_dirs:          [dynamic]string,
	allocator:         runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
options_destroy :: proc(o: ^Options) {
	if o == nil || o.allocator.procedure == nil {
		return
	}
	for kr in o.diff_keys {
		delete(kr.at, o.allocator)
	}
	delete(o.diff_keys)
	delete(o.diff_keys_raw)
	delete(o.redact_paths)
	delete(o.diff_ignore_paths)
	delete(o.files)
	delete(o.globs)
	delete(o.vars)
	delete(o.with_sources)
	delete(o.positional)
	delete(o.lib_dirs)
	delete(o.schema_ref_maps)
	delete(o.xpath_ns)
	delete(o.edit_docs_ranges)
	o^ = {}
}

@(private)
Edit_Docs_Mode :: enum u8 {
	Default,  // edit every doc; reject any doc producing != 1 output
	All,      // edit every doc; permit dropping or expanding docs
	Selected, // edit only selected 0-based doc indices/ranges; keep others byte-for-byte untouched
}

@(private)
Edit_Doc_Range :: struct {
	lo, hi: int,
}

@(private, optimization_mode = "favor_size")
parse_fmt_range_spec :: proc(raw: string) -> (rs: engine.Range_Spec, ok: bool) {
	parse_lc :: proc(part: string) -> (line, col: u32, lok: bool) {
		colon := strings.index_byte(part, ':')
		if colon <= 0 || colon + 1 >= len(part) { return 0, 0, false }
		ls, cs := part[:colon], part[colon + 1:]
		if strings.index_byte(cs, ':') >= 0 { return 0, 0, false }
		for b in transmute([]u8)ls { if b < '0' || b > '9' { return 0, 0, false } }
		for b in transmute([]u8)cs { if b < '0' || b > '9' { return 0, 0, false } }
		lv, l_ok := strconv.parse_u64_of_base(ls, 10)
		cv, c_ok := strconv.parse_u64_of_base(cs, 10)
		if !l_ok || !c_ok || lv == 0 || cv == 0 || lv > u64(max(u32)) || cv > u64(max(u32)) {
			return 0, 0, false
		}
		return u32(lv), u32(cv), true
	}
	s := strings.trim_space(raw)
	dash := strings.index_byte(s, '-')
	if dash <= 0 || dash + 1 >= len(s) { return {}, false }
	lhs, rhs := s[:dash], s[dash + 1:]
	if strings.index_byte(rhs, '-') >= 0 { return {}, false }
	sl, sc, sok := parse_lc(lhs)
	el, ec, eok := parse_lc(rhs)
	if !sok || !eok { return {}, false }
	if sl > el || (sl == el && sc > ec) { return {}, false }
	return engine.Range_Spec{start_line = sl, start_col = sc, end_line = el, end_col = ec}, true
}

@(private, optimization_mode = "favor_size")
parse_edit_docs_spec :: proc(raw: string, out: ^[dynamic]Edit_Doc_Range) -> (mode: Edit_Docs_Mode, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 { return .Default, false }
	if s == "all" {
		clear(out)
		return .All, true
	}
	clear(out)
	rest := s
	for {
		comma := strings.index_byte(rest, ',')
		part := rest[:comma] if comma >= 0 else rest
		part = strings.trim_space(part)
		if len(part) == 0 { return .Default, false }
		dash := strings.index_byte(part, '-')
		if dash >= 0 {
			lo_s := strings.trim_space(part[:dash])
			hi_s := strings.trim_space(part[dash + 1:])
			if len(lo_s) == 0 || len(hi_s) == 0 { return .Default, false }
			lo, lok := strconv.parse_int(lo_s, 10)
			hi, hok := strconv.parse_int(hi_s, 10)
			if !lok || !hok || lo < 0 || hi < lo { return .Default, false }
			append(out, Edit_Doc_Range{lo = lo, hi = hi})
		} else {
			idx, iok := strconv.parse_int(part, 10)
			if !iok || idx < 0 { return .Default, false }
			append(out, Edit_Doc_Range{lo = idx, hi = idx})
		}
		if comma < 0 { break }
		rest = rest[comma + 1:]
	}
	return .Selected, len(out) > 0
}

@(private, optimization_mode = "favor_size")
edit_docs_includes :: proc "contextless" (o: ^Options, idx: int) -> bool {
	if o.edit_docs_mode != .Selected { return true }
	for r in o.edit_docs_ranges {
		if idx >= r.lo && idx <= r.hi { return true }
	}
	return false
}

@(private, optimization_mode = "favor_size")
edit_docs_check_bounds :: proc "contextless" (o: ^Options, doc_count: int) -> (bad_idx: int, ok: bool) {
	if o.edit_docs_mode != .Selected { return 0, true }
	for r in o.edit_docs_ranges {
		if r.hi >= doc_count {
			return r.hi, false
		}
	}
	return 0, true
}

@(private)
effective_out_yaml_schema :: proc "contextless" (o: ^Options) -> (dialect: tape.Yaml_Dialect, set: bool) {
	if o.out_yaml_schema_set { return o.out_yaml_schema, true }
	if o.yaml_schema_set { return o.yaml_schema, true }
	return .Core, false
}

@(private, optimization_mode = "favor_size")
parse_format :: proc(raw: string) -> (spec: engine.Spec, framing: engine.Framing, ok: bool) {
	e, fr, found := engine.format_and_framing_by_name(raw)
	return e.spec, fr, found
}

@(private, optimization_mode = "favor_size")
parse_output_render :: proc(raw: string) -> (Output_Render, bool) {
	if strings.equal_fold(raw, "table") { return .Table, true }
	if strings.equal_fold(raw, "markdown") || strings.equal_fold(raw, "md") { return .Markdown, true }
	return .None, false
}
