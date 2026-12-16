package cli

import "base:runtime"
import "core:mem"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import schema_pkg "stury:lib/schema/schema"

// Project configuration types (`stury.toml`).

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
Config_Defaults :: struct {
	dups:            Config_Dups       `model:"optional"`,
	yaml_schema:     tape.Yaml_Dialect `model:"optional"`,
	xml_arrays:      tape.Xml_Arrays   `model:"optional"`,
	unread_entities: bool              `model:"optional"`,
	non_finite:      bool              `model:"optional"`,
	infer:           bool              `model:"optional"`,
	delimiter:       string            `model:"optional, len>=1, len<=2"`,
	comment:         string            `model:"optional, len>=1, len<=2"`,
	no_header:       bool              `model:"optional"`,
	ragged:          bool              `model:"optional"`,
	lazy_quotes:     bool              `model:"optional"`,
	encoding:        engine.Encoding   `model:"optional"`,
	encoding_lossy:  bool              `model:"optional"`,
	color:           Color_Mode        `model:"optional"`,
	lib_dirs:        []string          `model:"optional"`,
	threads:         u32               `model:"optional, >=1"`,
	max_depth:       u32               `model:"optional, >=1"`,
	max_memory:      u64               `model:"optional, >=1"`,
	max_steps:       u64               `model:"optional, >=1"`,
	max_nodes:       u32               `model:"optional, >=1"`,
	expansion_limit: u64               `model:"optional, >=1"`,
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
	schema_draft:  schema_pkg.Draft        `model:"optional"`,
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
	files:              []string          `model:"len>=1"`,
	exclude:            []string          `model:"optional"`,
	format:             string            `model:"optional"`,
	schema:             string            `model:"optional"`,
	schema_ref:         string            `model:"optional"`,
	schema_draft:       schema_pkg.Draft      `model:"optional"`,
	format_assert:      bool              `model:"optional"`,
	dups:               Config_Dups       `model:"optional"`,
	yaml_schema:        tape.Yaml_Dialect `model:"optional"`,
	xml_arrays:         tape.Xml_Arrays   `model:"optional"`,
	unread_entities:    bool              `model:"optional"`,
	non_finite:         bool              `model:"optional"`,
	infer:              bool              `model:"optional"`,
	delimiter:          string            `model:"optional, len>=1, len<=2"`,
	comment:            string            `model:"optional, len>=1, len<=2"`,
	no_header:          bool              `model:"optional"`,
	ragged:             bool              `model:"optional"`,
	lazy_quotes:        bool              `model:"optional"`,
	encoding:           engine.Encoding   `model:"optional"`,
	encoding_lossy:     bool              `model:"optional"`,
	redact:             []string          `model:"optional"`,
	skip_bad:           bool              `model:"optional"`,
	indent:             i8                `model:"optional, >=0, <=7"`,
	tab:                bool              `model:"optional"`,
	compact:            bool              `model:"optional"`,
	sort_keys:          bool              `model:"optional"`,
	ascii:              bool              `model:"optional"`,
	out_delimiter:      string            `model:"optional, len>=1, len<=2"`,
	out_comment:        string            `model:"optional, len>=1, len<=2"`,
	out_no_header:      bool              `model:"optional"`,
	crlf:               bool              `model:"optional"`,
	grow_header:        bool              `model:"optional"`,
	sheet:              string            `model:"optional"`,
	all_sheets:         bool              `model:"optional"`,
	header_row:         u16               `model:"optional, >=1"`,
	table:              string            `model:"optional"`,
	range:              string            `model:"optional"`,
	defined_name:       string            `model:"optional"`,
	skip_hidden_sheets: bool              `model:"optional"`,
	skip_hidden_rows:   bool              `model:"optional"`,
	skip_hidden_cols:   bool              `model:"optional"`,
	fill_merged:        bool              `model:"optional"`,
	set:                model.Fields_Set,
}

@(private)
Config_Filter :: struct {
	files:         []string           `model:"len>=1"`,
	exclude:       []string           `model:"optional"`,
	schema:        string             `model:"len>=1"`,
	schema_ref:    string             `model:"optional"`,
	schema_draft:  schema_pkg.Draft       `model:"optional"`,
	format_assert: bool               `model:"optional"`,
	lang:          engine.Filter_Lang `model:"optional"`,
	from:          string             `model:"optional"`,
	infer:         bool               `model:"optional"`,
	no_header:     bool               `model:"optional"`,
	slurp:         bool               `model:"optional"`,
	raw_input:     bool               `model:"optional"`,
	null_input:    bool               `model:"optional"`,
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
Compiled_Read_Opts :: struct {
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
}

@(private)
Compiled_Fmt_Opts :: struct {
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
}

@(private)
Compiled_Schema_Opts :: struct {
	has_schema_ref:    bool,
	schema_ref:        string,
	has_schema_draft:  bool,
	schema_draft:      schema_pkg.Draft,
	has_format_assert: bool,
	format_assert:     bool,
}

@(private)
Compiled_Check_Opts :: struct {
	using schema_opts: Compiled_Schema_Opts,
	redact:            []string,
	has_skip_bad:      bool,
	skip_bad:          bool,
}

@(private)
Compiled_Defaults :: struct {
	using read:          Compiled_Read_Opts,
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
	using check_opts: Compiled_Check_Opts,
	has_report:       bool,
	report:           Report_Kind,
	has_baseline:     bool,
	baseline:         string,
	baseline_raw:     string,
	has_max_errors:   bool,
	max_errors:       int,
}

@(private)
Compiled_Fmt :: struct {
	using fmt_opts: Compiled_Fmt_Opts,
	has_report:     bool,
	report:         Report_Kind,
}

@(private)
Compiled_Rule :: struct {
	using read:             Compiled_Read_Opts,
	using check_opts:       Compiled_Check_Opts,
	using fmt_opts:         Compiled_Fmt_Opts,
	files:                  []Glob,
	files_raw:              []string,
	exclude:                []Glob,
	exclude_raw:            []string,
	has_format:             bool,
	format_name:            string,
	spec:                   engine.Spec,
	framing:                engine.Framing,
	has_schema:             bool,
	schema_path:            string, // "" explicitly clears earlier rule schema
	schema_raw:             string,
	has_sheet:              bool,
	sheet:                  string,
	sheet_selector:         tape.Sheet_Selector,
	has_all_sheets:         bool,
	all_sheets:             bool,
	has_header_row:         bool,
	header_row:             u16,
	sheet_flags_set: tape.Sheet_Flags,
	sheet_flags:     tape.Sheet_Flags,
}

@(private)
Compiled_Filter :: struct {
	using schema_opts: Compiled_Schema_Opts,
	files:             []Glob,
	files_raw:         []string,
	exclude:           []Glob,
	exclude_raw:       []string,
	schema_path:       string,
	schema_raw:        string,
	lang:              engine.Filter_Lang,
	has_from:          bool,
	from_spec:         engine.Spec,
	from_framing:      engine.Framing,
	from_name:         string,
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
}

@(private)
File_Policy :: struct {
	has_format:     bool,
	spec:           engine.Spec,
	framing:        engine.Framing,
	schema_display: string,
	opts:           Options,
	matched_rules:  [dynamic]int,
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

// ---- Model compilation and JSON Schema export for `stury.toml`

@(private, optimization_mode = "favor_size")
compile_config_model :: proc(alloc: runtime.Allocator) -> (m: model.Model(Config_File), ok: bool) {
	reg: model.Registry
	defer model.destroy(&reg)

	if model.register(&reg, model.Naming{enums = .Name, enum_members = .Snake}) != nil { return {}, false }
	if model.register_enum(&reg, {type = tape.Yaml_Dialect, renames = {{"Yaml_1_1", "1.1"}}}) != nil { return {}, false }
	if model.register_enum(&reg, {type = schema_pkg.Draft, renames = {
		{"D04", "4"},
		{"D06", "6"},
		{"D07", "7"},
		{"D2019_09", "2019-09"},
		{"D2020_12", "2020-12"},
	}}) != nil { return {}, false }
	if model.register_enum(&reg, {type = engine.Encoding, renames = {
		{"Utf_8", "utf-8"},
		{"Utf_16", "utf-16"},
		{"Utf_16_Le", "utf-16le"},
		{"Utf_16_Be", "utf-16be"},
		{"Utf_32", "utf-32"},
		{"Utf_32_Le", "utf-32le"},
		{"Utf_32_Be", "utf-32be"},
		{"Windows_1252", "windows-1252"},
	}}) != nil { return {}, false }

	if model.register_extra(&reg, Config_File, .Forbid) != nil { return {}, false }
	if model.register_extra(&reg, Config_Defaults, .Forbid) != nil { return {}, false }
	if model.register_extra(&reg, Config_Files, .Forbid) != nil { return {}, false }
	if model.register_extra(&reg, Config_Check, .Forbid) != nil { return {}, false }
	if model.register_extra(&reg, Config_Fmt, .Forbid) != nil { return {}, false }
	if model.register_extra(&reg, Config_Rule, .Forbid) != nil { return {}, false }
	if model.register_extra(&reg, Config_Filter, .Forbid) != nil { return {}, false }

	cm, cerr := model.compile(&reg, Config_File, allocator = alloc)
	if cerr != nil {
		model.error_destroy(cerr, alloc)
		return {}, false
	}
	return cm, true
}

// Generates the canonical JSON Schema document for `stury.toml` directly from `Config_File`.
@(private, optimization_mode = "favor_size")
config_schema_json :: proc(alloc := context.allocator) -> ([]u8, bool) {
	m, mok := compile_config_model(alloc)
	if !mok { return nil, false }
	defer model.destroy(&m)

	desc, derr := model.schema(&m, .Load, alloc)
	if derr != nil {
		model.error_destroy(derr, alloc)
		return nil, false
	}
	defer engine.destroy_schema_description(&desc)

	sdoc, werr := schema_pkg.write_schema(&desc, alloc)
	if werr.kind != .None {
		schema_pkg.error_destroy(&werr)
		return nil, false
	}
	defer tape.destroy_document(&sdoc)

	raw, _, err := engine.write(&sdoc, engine.spec_of_id(.Json), {indent = 2}, alloc)
	if err != nil { return nil, false }
	return raw, true
}
