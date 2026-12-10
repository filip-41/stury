package cli

import "base:runtime"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:stury"

VERSION_DEFINE :: #config(STURY_VERSION, "0.4.3")
VERSION :: VERSION_DEFINE[1:len(VERSION_DEFINE) - 1] when len(VERSION_DEFINE) >= 2 && (VERSION_DEFINE[0] == '"' || VERSION_DEFINE[0] == '\'') && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == VERSION_DEFINE[0] else VERSION_DEFINE
GIT_HASH_DEFINE :: #config(STURY_GIT_HASH, "")
when len(GIT_HASH_DEFINE) >= 2 {
	GIT_HASH :: GIT_HASH_DEFINE[1:len(GIT_HASH_DEFINE) - 1] when (GIT_HASH_DEFINE[0] == '"' || GIT_HASH_DEFINE[0] == '\'') && GIT_HASH_DEFINE[len(GIT_HASH_DEFINE) - 1] == GIT_HASH_DEFINE[0] else GIT_HASH_DEFINE
} else {
	GIT_HASH :: GIT_HASH_DEFINE
}
@(private = "file")
BUILD_CONFIG_BASE :: "odin " + ODIN_VERSION + " -target:" + ODIN_OS_STRING + "_" + ODIN_ARCH_STRING + " " + OPT_MODE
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

Command :: enum u8 { Run, Check, Fmt, Edit, Schema, Diff, Inspect, Completions, Config, Serve }
Schema_Verb :: enum u8 { None, Infer, Sample, Odin, Check, Diff }
Help_Topic :: enum u8 { None, Sql, Jsonpath, Xpath, Css }
Compat :: enum u8 { None, Backward, Forward, Full }
Report_Kind :: enum u8 { Lines, Basic, Problem, Json, Sarif, Github, Gitlab, Junit }
Color_Mode :: enum u8 { Auto, Always, Never }
Output_Render :: enum u8 { None, Table, Markdown }
Var_Kind :: enum u8 { Arg, Arg_Json, Raw_File, Slurp_File }
Rest_Mode :: enum u8 { Files, Args, Json_Args }
Compress_Mode :: enum u8 { None, Auto, Gzip, Zstd, Lz4 }
Decompress_Mode :: enum u8 { Auto, None, Gzip, Zstd, Zlib, Lz4, Bzip2, Xz }

@(private, rodata)
REPORT_CHOICES := [?]string{"lines", "basic", "problem", "json", "sarif", "github", "gitlab", "junit"}
@(private, rodata)
COMPAT_CHOICES := [?]string{"backward", "forward", "full"}
@(private, rodata)
XML_ARRAYS_CHOICES := [?]string{"auto", "always", "schema"}
@(private, rodata)
YAML_SCHEMA_CHOICES := [?]string{"core", "json", "failsafe", "1.1"}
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

Var_Spec :: struct {
	name: string,
	raw:  string,
	kind: Var_Kind,
}

Pos_Spec :: struct {
	raw:     string,
	is_json: bool,
}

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
	Skip_Bad,
	No_Ignore,
	Threads,
	Max_Depth,
	Max_Memory,
	Max_Steps,
	Max_Nodes,
	Expansion_Limit,
	Yaml_Schema,
	Merge_Keys,
	Xml_Arrays,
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
	Xml_Root,
	Xinclude,
	Xinclude_Base,
	Compress,
	Compress_Level,
	Decompress,
	Zstd_Dict,
	Encoding,
	Encoding_Lossy,
}

Schema_Ref_Map :: struct {
	prefix: string,
	dir:    string,
}

Options :: struct {
	command:           Command,
	schema_verb:       Schema_Verb,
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
	raw_input:         bool,
	from_file:         bool,
	seq:               bool,
	stream:            bool,
	stream_errors:     bool,
	exit_status:       bool,
	where_mode:        bool,
	explain:           bool,
	in_place:          bool,
	recursive:         bool,
	yes:               bool,
	check:             bool,
	reflow:            bool,
	edit_anchors:      bool,
	diff_preview:      bool,
	follow:            bool,
	each:              bool,
	no_filename:       bool,
	no_ignore:         bool,
	walked:            bool,
	walked_dir:        bool,
	has_from:          bool,
	has_to:            bool,
	skip_bad:          bool,
	infer:             bool,
	grow_header:       bool,
	dsv_in_set:        bool,
	dsv_out_set:       bool,
	schema_flag_set:   bool,
	format_assert:     bool,
	ranges:            bool,
	invalid:           bool,
	comments:          bool,
	diff_patch:        bool,
	diff_merge_patch:  bool,
	diff_json:         bool,
	diff_facts:        bool,
	diff_shape:        bool,
	show_help:         bool,
	show_version:      bool,
	show_build_config:    bool,
	any_flag_seen:        bool,
	non_config_flag_seen: bool,
	serve_flag_seen:      bool,
	non_serve_flag_seen:  bool,
	no_config:            bool,
	no_baseline:          bool,
	no_file_refs:         bool,
	permissive:           bool,
	config_affected:      bool,
	stderr_is_tty:        bool,
	serve_allow_files:    bool,
	serve_socket:         string,
	serve_max_cache:      int,
	serve_max_request_bytes: u64,
	serve_idle_timeout_ms:    u64,
	serve_conn_timeout_ms:    u64,
	serve_request_timeout_ms: u64,
	serve_max_conns:          int,
	cli_set:              bit_set[Cli_Flag; u64],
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
	max_errors:        int,
	count:             int,
	sample:            int,
	seed:              u64,
	seed_set:          bool,
	quarantine:        string,
	patch_file:        string,
	merge_patch_file:  string,
	plan_out:          string,
	plan_file:         string,
	schema_file:       string,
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
	dsv_in:            tape.Dsv_Options,
	dsv_out:           tape.Dsv_Options,
	sheet_in:          tape.Sheet_Options,
	dsv_tolerate:      tape.Tolerances,
	xml_tolerate:      tape.Tolerances,
	json_tolerate:     tape.Tolerances,
	xml_arrays:        tape.Xml_Arrays,
	xml_arrays_set:    bool,
	yaml_schema:       tape.Yaml_Dialect,
	yaml_schema_set:   bool,
	merge_keys:        bool,
	redact_paths:      [dynamic]string,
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
	delete(o.files)
	delete(o.globs)
	delete(o.vars)
	delete(o.with_sources)
	delete(o.positional)
	delete(o.lib_dirs)
	delete(o.schema_ref_maps)
	delete(o.xpath_ns)
	o^ = {}
}

parse_format :: proc(raw: string) -> (spec: engine.Spec, framing: engine.Framing, ok: bool) {
	e, fr, found := engine.format_and_framing_by_name(raw)
	return e.spec, fr, found
}

parse_output_render :: proc(raw: string) -> (Output_Render, bool) {
	if strings.equal_fold(raw, "table") { return .Table, true }
	if strings.equal_fold(raw, "markdown") || strings.equal_fold(raw, "md") { return .Markdown, true }
	return .None, false
}
