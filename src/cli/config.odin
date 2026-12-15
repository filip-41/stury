package cli

import "base:runtime"
import "core:mem"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// Project configuration types (`stury.toml` / `.stury.toml`).

@(private)
CONFIG_BUDGET :: tape.Budget{
	depth  = 32,
	memory = 16 << 20,
	nodes  = 1 << 20,
}

@(private)
Config_Dups :: enum u8 {
	Default,
	Last,
	First,
	All,
	Refuse,
}

@(private)
Config_Yaml_Schema :: enum u8 {
	Core,
	Json,
	Failsafe,
	Yaml_1_1,
}

@(private)
Config_Xml_Arrays :: enum u8 {
	Auto,
	Always,
	Schema,
}

@(private)
Config_Color :: enum u8 {
	Auto,
	Always,
	Never,
}

@(private)
Config_Check_Report :: enum u8 {
	Lines,
	Basic,
	Problem,
	Json,
	Sarif,
	Github,
	Gitlab,
	Junit,
}

@(private)
Config_Fmt_Report :: enum u8 {
	Lines,
	Json,
	Sarif,
	Github,
	Gitlab,
	Junit,
}

@(private)
Config_Schema_Draft :: enum u8 {
	Draft_4,
	Draft_6,
	Draft_7,
	Draft_2019_09,
	Draft_2020_12,
}

@(private)
Config_Filter_Lang :: enum u8 {
	Jq,
	Jsonpath,
	Sql,
}

@(private)
Config_Encoding :: enum u8 {
	Auto,
	Utf_8,
	Utf_16,
	Utf_16_Le,
	Utf_16_Be,
	Utf_32,
	Utf_32_Le,
	Utf_32_Be,
	Latin1,
	Windows_1252,
}

@(private)
Config_Defaults :: struct {
	dups:            Config_Dups        `model:"optional"`,
	yaml_schema:     Config_Yaml_Schema `model:"optional"`,
	xml_arrays:      Config_Xml_Arrays  `model:"optional"`,
	unread_entities: bool               `model:"optional"`,
	non_finite:      bool               `model:"optional"`,
	infer:           bool               `model:"optional"`,
	delimiter:       string             `model:"optional, len>=1, len<=2"`,
	comment:         string             `model:"optional, len>=1, len<=2"`,
	no_header:       bool               `model:"optional"`,
	ragged:          bool               `model:"optional"`,
	lazy_quotes:     bool               `model:"optional"`,
	encoding:        Config_Encoding    `model:"optional"`,
	encoding_lossy:  bool               `model:"optional"`,
	color:           Config_Color       `model:"optional"`,
	lib_dirs:        []string           `model:"optional"`,
	threads:         u32                `model:"optional, >=1"`,
	max_depth:       u32                `model:"optional, >=1"`,
	max_memory:      u64                `model:"optional, >=1"`,
	max_steps:       u64                `model:"optional, >=1"`,
	max_nodes:       u32                `model:"optional, >=1"`,
	expansion_limit: u64                `model:"optional, >=1"`,
	set:             model.Fields_Set,
}

@(private)
Config_Files :: struct {
	include:           []string `model:"optional"`,
	exclude:           []string `model:"optional"`,
	respect_gitignore: bool     `model:"optional"`,
	set:               model.Fields_Set,
}

@(private)
Config_Check :: struct {
	report:        Config_Check_Report `model:"optional"`,
	baseline:      string              `model:"optional"`,
	max_errors:    u32                 `model:"optional, >=1"`,
	schema_ref:    string              `model:"optional"`,
	schema_draft:  Config_Schema_Draft `model:"optional"`,
	format_assert: bool                `model:"optional"`,
	redact:        []string            `model:"optional"`,
	skip_bad:      bool                `model:"optional"`,
	set:           model.Fields_Set,
}

@(private)
Config_Fmt :: struct {
	indent:        i8                `model:"optional, >=0, <=7"`,
	tab:           bool              `model:"optional"`,
	compact:       bool              `model:"optional"`,
	sort_keys:     bool              `model:"optional"`,
	ascii:         bool              `model:"optional"`,
	out_delimiter: string            `model:"optional, len>=1, len<=2"`,
	out_comment:   string            `model:"optional, len>=1, len<=2"`,
	out_no_header: bool              `model:"optional"`,
	crlf:          bool              `model:"optional"`,
	grow_header:   bool              `model:"optional"`,
	report:        Config_Fmt_Report `model:"optional"`,
	set:           model.Fields_Set,
}

@(private)
Config_Rule :: struct {
	files:           []string            `model:"len>=1"`,
	exclude:         []string            `model:"optional"`,
	format:          string              `model:"optional"`,
	schema:          string              `model:"optional"`,
	schema_ref:      string              `model:"optional"`,
	schema_draft:    Config_Schema_Draft `model:"optional"`,
	format_assert:   bool                `model:"optional"`,
	dups:            Config_Dups         `model:"optional"`,
	yaml_schema:     Config_Yaml_Schema  `model:"optional"`,
	xml_arrays:      Config_Xml_Arrays   `model:"optional"`,
	unread_entities: bool                `model:"optional"`,
	non_finite:      bool                `model:"optional"`,
	infer:           bool                `model:"optional"`,
	delimiter:       string              `model:"optional, len>=1, len<=2"`,
	comment:         string              `model:"optional, len>=1, len<=2"`,
	no_header:       bool                `model:"optional"`,
	ragged:          bool                `model:"optional"`,
	lazy_quotes:     bool                `model:"optional"`,
	encoding:        Config_Encoding     `model:"optional"`,
	encoding_lossy:  bool                `model:"optional"`,
	redact:          []string            `model:"optional"`,
	skip_bad:        bool                `model:"optional"`,
	indent:          i8                  `model:"optional, >=0, <=7"`,
	tab:             bool                `model:"optional"`,
	compact:         bool                `model:"optional"`,
	sort_keys:       bool                `model:"optional"`,
	ascii:           bool                `model:"optional"`,
	out_delimiter:   string              `model:"optional, len>=1, len<=2"`,
	out_comment:     string              `model:"optional, len>=1, len<=2"`,
	out_no_header:   bool                `model:"optional"`,
	crlf:               bool                `model:"optional"`,
	grow_header:        bool                `model:"optional"`,
	sheet:              string              `model:"optional"`,
	all_sheets:         bool                `model:"optional"`,
	header_row:         u16                 `model:"optional, >=1"`,
	table:              string              `model:"optional"`,
	range:              string              `model:"optional"`,
	defined_name:       string              `model:"optional"`,
	skip_hidden_sheets: bool                `model:"optional"`,
	skip_hidden_rows:   bool                `model:"optional"`,
	skip_hidden_cols:   bool                `model:"optional"`,
	fill_merged:        bool                `model:"optional"`,
	set:                model.Fields_Set,
}

@(private)
Config_Filter :: struct {
	files:         []string            `model:"len>=1"`,
	exclude:       []string            `model:"optional"`,
	schema:        string              `model:"len>=1"`,
	schema_ref:    string              `model:"optional"`,
	schema_draft:  Config_Schema_Draft `model:"optional"`,
	format_assert: bool                `model:"optional"`,
	lang:          Config_Filter_Lang  `model:"optional"`,
	from:          string              `model:"optional"`,
	infer:         bool                `model:"optional"`,
	no_header:     bool                `model:"optional"`,
	slurp:         bool                `model:"optional"`,
	raw_input:     bool                `model:"optional"`,
	null_input:    bool                `model:"optional"`,
	set:           model.Fields_Set,
}

@(private)
Config_File :: struct {
	version:  i32             `model:"optional, >=1, <=1"`,
	defaults: Config_Defaults `model:"optional"`,
	files:    Config_Files    `model:"optional"`,
	check:    Config_Check    `model:"optional"`,
	fmt:      Config_Fmt      `model:"optional"`,
	rules:    []Config_Rule   `model:"optional"`,
	filters:  []Config_Filter `model:"optional"`,
	set:      model.Fields_Set,
}

// ---- Compiled runtime config

@(private)
Compiled_Defaults :: struct {
	has_dups:            bool,
	dups:                tape.Duplicates,
	has_yaml_schema:     bool,
	yaml_schema:         tape.Yaml_Dialect,
	has_xml_arrays:      bool,
	xml_arrays:          tape.Xml_Arrays,
	has_unread_entities: bool,
	unread_entities:     bool,
	has_non_finite:      bool,
	non_finite:          bool,
	has_infer:           bool,
	infer:               bool,
	has_delimiter:       bool,
	delimiter:           u8,
	has_comment:         bool,
	comment:             u8,
	has_no_header:       bool,
	no_header:           bool,
	has_ragged:          bool,
	ragged:              bool,
	has_lazy_quotes:     bool,
	lazy_quotes:         bool,
	has_encoding:        bool,
	encoding:            engine.Encoding,
	has_encoding_lossy:  bool,
	encoding_lossy:      bool,
	has_color:           bool,
	color:               Color_Mode,
	lib_dirs:            []string,
	has_threads:         bool,
	threads:             int,
	has_max_depth:       bool,
	max_depth:           u32,
	has_max_memory:      bool,
	max_memory:          u64,
	has_max_steps:       bool,
	max_steps:           u64,
	has_max_nodes:       bool,
	max_nodes:           u32,
	has_expansion_limit: bool,
	expansion_limit:     u64,
}

@(private)
Compiled_Files :: struct {
	include:               []Glob,
	include_raw:           []string,
	exclude:               []Glob,
	exclude_raw:           []string,
	has_respect_gitignore: bool,
	respect_gitignore:     bool,
}

@(private)
Compiled_Check :: struct {
	has_report:        bool,
	report:            Report_Kind,
	has_baseline:      bool,
	baseline:          string,
	baseline_raw:      string,
	has_max_errors:    bool,
	max_errors:        int,
	has_schema_ref:    bool,
	schema_ref:        string,
	has_schema_draft:  bool,
	schema_draft:      schema.Draft,
	has_format_assert: bool,
	format_assert:     bool,
	redact:            []string,
	has_skip_bad:      bool,
	skip_bad:          bool,
}

@(private)
Compiled_Fmt :: struct {
	has_indent:        bool,
	indent:            i8,
	has_tab:           bool,
	tab:               bool,
	has_compact:       bool,
	compact:           bool,
	has_sort_keys:     bool,
	sort_keys:         bool,
	has_ascii:         bool,
	ascii:             bool,
	has_out_delimiter: bool,
	out_delimiter:     u8,
	has_out_comment:   bool,
	out_comment:       u8,
	has_out_no_header: bool,
	out_no_header:     bool,
	has_crlf:          bool,
	crlf:              bool,
	has_grow_header:   bool,
	grow_header:       bool,
	has_report:        bool,
	report:            Report_Kind,
}

@(private)
Compiled_Rule :: struct {
	files:               []Glob,
	files_raw:           []string,
	exclude:             []Glob,
	exclude_raw:         []string,
	has_format:          bool,
	format_name:         string,
	spec:                engine.Spec,
	framing:             engine.Framing,
	has_schema:          bool,
	schema_path:         string, // "" explicitly clears earlier rule schema
	schema_raw:          string,
	has_schema_ref:      bool,
	schema_ref:          string,
	has_schema_draft:    bool,
	schema_draft:        schema.Draft,
	has_format_assert:   bool,
	format_assert:       bool,
	has_dups:            bool,
	dups:                tape.Duplicates,
	has_yaml_schema:     bool,
	yaml_schema:         tape.Yaml_Dialect,
	has_xml_arrays:      bool,
	xml_arrays:          tape.Xml_Arrays,
	has_unread_entities: bool,
	unread_entities:     bool,
	has_non_finite:      bool,
	non_finite:          bool,
	has_infer:           bool,
	infer:               bool,
	has_delimiter:       bool,
	delimiter:           u8,
	has_comment:         bool,
	comment:             u8,
	has_no_header:       bool,
	no_header:           bool,
	has_ragged:          bool,
	ragged:              bool,
	has_lazy_quotes:     bool,
	lazy_quotes:         bool,
	has_encoding:        bool,
	encoding:            engine.Encoding,
	has_encoding_lossy:  bool,
	encoding_lossy:      bool,
	redact:              []string,
	has_skip_bad:        bool,
	skip_bad:            bool,
	has_indent:          bool,
	indent:              i8,
	has_tab:             bool,
	tab:                 bool,
	has_compact:         bool,
	compact:             bool,
	has_sort_keys:       bool,
	sort_keys:           bool,
	has_ascii:           bool,
	ascii:               bool,
	has_out_delimiter:   bool,
	out_delimiter:       u8,
	has_out_comment:     bool,
	out_comment:         u8,
	has_out_no_header:   bool,
	out_no_header:       bool,
	has_crlf:            bool,
	crlf:                bool,
	has_grow_header:        bool,
	grow_header:            bool,
	has_sheet:              bool,
	sheet:                  string,
	sheet_selector:         tape.Sheet_Selector,
	has_all_sheets:         bool,
	all_sheets:             bool,
	has_header_row:         bool,
	header_row:             u16,
	has_skip_hidden_sheets: bool,
	skip_hidden_sheets:     bool,
	has_skip_hidden_rows:   bool,
	skip_hidden_rows:       bool,
	has_skip_hidden_cols:   bool,
	skip_hidden_cols:       bool,
	has_fill_merged:        bool,
	fill_merged:            bool,
}

@(private)
Compiled_Filter :: struct {
	files:             []Glob,
	files_raw:         []string,
	exclude:           []Glob,
	exclude_raw:       []string,
	schema_path:       string,
	schema_raw:        string,
	has_schema_ref:    bool,
	schema_ref:        string,
	has_schema_draft:  bool,
	schema_draft:      schema.Draft,
	has_format_assert: bool,
	format_assert:     bool,
	lang:              Config_Filter_Lang,
	has_from:          bool,
	from_spec:         engine.Spec,
	from_framing:      engine.Framing,
	has_infer:         bool,
	infer:             bool,
	has_no_header:     bool,
	no_header:         bool,
	has_slurp:         bool,
	slurp:             bool,
	has_raw_input:     bool,
	raw_input:         bool,
	has_null_input:    bool,
	null_input:        bool,
}

@(private)
Project_Config :: struct {
	loaded:      bool,
	explicit:    bool,
	version:     int,
	path:        string,
	root_dir:    string,
	defaults:    Compiled_Defaults,
	files:       Compiled_Files,
	check:       Compiled_Check,
	fmt:         Compiled_Fmt,
	rules:       []Compiled_Rule,
	filters:     []Compiled_Filter,
	arena:       mem.Dynamic_Arena,
	arena_ready: bool,
	alloc:       runtime.Allocator,
}

@(private)
File_Policy :: struct {
	has_format:     bool,
	spec:           engine.Spec,
	framing:        engine.Framing,
	schema_path:    string,
	schema_display: string,
	schema_ref:     string,
	schema_draft:   Maybe(schema.Draft),
	format_assert:  bool,
	dups:           tape.Duplicates,
	yaml_schema:    tape.Yaml_Dialect,
	yaml_set:       bool,
	xml_arrays:     tape.Xml_Arrays,
	xml_tolerate:   tape.Tolerances,
	json_tolerate:  tape.Tolerances,
	dsv_in:         tape.Dsv_Options,
	dsv_in_set:     bool,
	dsv_tolerate:       tape.Tolerances,
	infer:              bool,
	skip_bad:           bool,
	encoding:           engine.Encoding,
	encoding_set:       bool,
	encoding_lossy:     bool,
	encoding_from_rule: bool,
	redact_paths:       [dynamic]string,
	indent:         i8,
	indent_set:     bool,
	tab:            bool,
	compact:        bool,
	sort_keys:      bool,
	ascii:          bool,
	dsv_out:        tape.Dsv_Options,
	dsv_out_set:    bool,
	grow_header:    bool,
	sheet_in:       tape.Sheet_Options,
	matched_rules:  [dynamic]int,
	alloc:          runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
file_policy_destroy :: proc(fp: ^File_Policy) {
	if fp == nil { return }
	delete(fp.redact_paths)
	delete(fp.matched_rules)
	fp^ = {}
}

@(private, optimization_mode = "favor_size")
project_config_destroy :: proc(cfg: ^Project_Config) {
	if cfg == nil { return }
	if cfg.arena_ready {
		mem.dynamic_arena_destroy(&cfg.arena)
	}
	cfg^ = {}
}

@(private, rodata)
COLOR_CHOICES := [?]string{"auto", "always", "never"}

@(private, rodata)
FMT_REPORT_CHOICES := [?]string{"lines", "json", "sarif", "github", "gitlab", "junit"}

@(private, rodata)
FILTER_LANG_CHOICES := [?]string{"jq", "jsonpath", "sql"}
