package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// ---- Project Configuration Types (`stury.toml` / `.stury.toml`) ----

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
}

@(private)
Config_Defaults :: struct {
	dups:            Config_Dups        `model:"optional"`,
	yaml_schema:     Config_Yaml_Schema `model:"optional"`,
	merge_keys:      bool               `model:"optional"`,
	xml_arrays:      Config_Xml_Arrays  `model:"optional"`,
	unread_entities: bool               `model:"optional"`,
	infer:           bool               `model:"optional"`,
	delimiter:       string             `model:"optional, len>=1, len<=2"`,
	comment:         string             `model:"optional, len>=1, len<=2"`,
	no_header:       bool               `model:"optional"`,
	ragged:          bool               `model:"optional"`,
	lazy_quotes:     bool               `model:"optional"`,
	color:           Config_Color       `model:"optional"`,
	lib_dirs:        []string           `model:"optional"`,
	threads:         u32                `model:"optional, >=1"`,
	max_depth:       u32                `model:"optional, >=1"`,
	max_memory:      u64                `model:"optional, >=1"`,
	max_steps:       u64                `model:"optional, >=1"`,
	max_nodes:       u32                `model:"optional, >=1"`,
	expansion_limit: u64                `model:"optional, >=1"`,
	alias_limit:     u64                `model:"optional, >=1"`,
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
	merge_keys:      bool                `model:"optional"`,
	xml_arrays:      Config_Xml_Arrays   `model:"optional"`,
	unread_entities: bool                `model:"optional"`,
	infer:           bool                `model:"optional"`,
	delimiter:       string              `model:"optional, len>=1, len<=2"`,
	comment:         string              `model:"optional, len>=1, len<=2"`,
	no_header:       bool                `model:"optional"`,
	ragged:          bool                `model:"optional"`,
	lazy_quotes:     bool                `model:"optional"`,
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
	crlf:            bool                `model:"optional"`,
	grow_header:     bool                `model:"optional"`,
	set:             model.Fields_Set,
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

// ---- Compiled Runtime Config Types ----

@(private)
Compiled_Defaults :: struct {
	has_dups:            bool,
	dups:                tape.Duplicates,
	has_yaml_schema:     bool,
	yaml_schema:         tape.Yaml_Dialect,
	has_merge_keys:      bool,
	merge_keys:          bool,
	has_xml_arrays:      bool,
	xml_arrays:          tape.Xml_Arrays,
	has_unread_entities: bool,
	unread_entities:     bool,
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
	has_alias_limit:     bool,
	alias_limit:         u64,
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
	has_merge_keys:      bool,
	merge_keys:          bool,
	has_xml_arrays:      bool,
	xml_arrays:          tape.Xml_Arrays,
	has_unread_entities: bool,
	unread_entities:     bool,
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
	has_grow_header:     bool,
	grow_header:         bool,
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
	from_name:         string,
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
	merge_keys:     bool,
	xml_arrays:     tape.Xml_Arrays,
	xml_tolerate:   tape.Tolerances,
	dsv_in:         tape.Dsv_Options,
	dsv_in_set:     bool,
	dsv_tolerate:   tape.Tolerances,
	infer:          bool,
	skip_bad:       bool,
	redact_paths:   [dynamic]string,
	indent:         i8,
	indent_set:     bool,
	tab:            bool,
	compact:        bool,
	sort_keys:      bool,
	ascii:          bool,
	dsv_out:        tape.Dsv_Options,
	dsv_out_set:    bool,
	grow_header:    bool,
	matched_rules:  [dynamic]int,
	alloc:          runtime.Allocator,
}

@(private)
file_policy_destroy :: proc(fp: ^File_Policy) {
	if fp == nil { return }
	delete(fp.redact_paths)
	delete(fp.matched_rules)
	fp^ = {}
}

@(private)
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
FILTER_LANG_CHOICES := [?]string{"jq", "jsonpath"}

// ---- Model compilation & JSON Schema export ----

@(private)
compile_config_model :: proc(alloc: runtime.Allocator) -> (m: model.Model(Config_File), ok: bool) {
	reg: model.Registry
	defer model.destroy(&reg)

	if model.register(&reg, model.Naming{enums = .Name, enum_members = .Snake}) != nil { return {}, false }
	if model.register_enum(&reg, {type = Config_Yaml_Schema, renames = {{"Yaml_1_1", "1.1"}}}) != nil { return {}, false }
	if model.register_enum(&reg, {type = Config_Schema_Draft, renames = {
		{"Draft_4", "4"},
		{"Draft_6", "6"},
		{"Draft_7", "7"},
		{"Draft_2019_09", "2019-09"},
		{"Draft_2020_12", "2020-12"},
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

	sdoc, werr := schema.write_schema(&desc, alloc)
	if werr.kind != .None {
		schema.error_destroy(&werr)
		return nil, false
	}
	defer tape.destroy_document(&sdoc)

	raw, _, err := engine.write(&sdoc, engine.spec_of_id(.Json), {indent = 2}, alloc)
	if err != nil { return nil, false }
	defer delete(raw, alloc)

	out, aerr := make([]u8, len(raw) + 1, alloc)
	if aerr != nil { return nil, false }
	copy(out, raw)
	out[len(raw)] = '\n'
	return out, true
}

// ---- Zero-cost Discovery ----

@(private = "file")
path_join_sep_cfg :: proc "contextless" (dir: string) -> string {
	if len(dir) > 0 && (dir[len(dir) - 1] == '/' || dir[len(dir) - 1] == '\\') {
		return ""
	}
	return "/"
}

@(private = "file")
probe_dir_entry :: proc(buf: []u8, dir, name: string, alloc: runtime.Allocator) -> (exists: bool) {
	sep := path_join_sep_cfg(dir)
	need := len(dir) + len(sep) + len(name)
	if need <= len(buf) {
		n := copy(buf, dir)
		n += copy(buf[n:], sep)
		n += copy(buf[n:], name)
		return os.exists(string(buf[:n]))
	}
	full, err := strings.concatenate({dir, sep, name}, alloc)
	if err != nil { return false }
	defer delete(full, alloc)
	return os.exists(full)
}

@(private)
discover_config_path :: proc(
	o: ^Options,
	allow_discover: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	start_dir := "",
	env_config: Maybe(string) = nil,
) -> (path: string, explicit: bool, found: bool, ok: bool) {
	if o.no_config {
		return "", false, false, true
	}
	if o.config_file != "" {
		cp, err := strings.clone(o.config_file, alloc)
		if err != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return "", true, false, false
		}
		return cp, true, true, true
	}
	if !allow_discover {
		return "", false, false, true
	}
	if ov, has_ov := env_config.?; has_ov {
		if ov != "" {
			cp, err := strings.clone(ov, alloc)
			if err != nil {
				if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
				return "", true, false, false
			}
			return cp, true, true, true
		}
	} else if env_cfg, has_env := os.lookup_env("STURY_CONFIG", alloc); has_env {
		if env_cfg != "" {
			return env_cfg, true, true, true
		}
		delete(env_cfg, alloc)
	}

	probe_base := start_dir if start_dir != "" else "."
	cwd, cwerr := ci_resolve_abs_clean(probe_base, alloc)
	if cwerr != nil || cwd == "" {
		if cwd != "" { delete(cwd, alloc) }
		return "", false, false, true
	}
	defer delete(cwd, alloc)

	probe_buf: [4096]u8
	dir := cwd
	for {
		has_plain := probe_dir_entry(probe_buf[:], dir, "stury.toml", alloc)
		has_dot := probe_dir_entry(probe_buf[:], dir, ".stury.toml", alloc)
		if has_plain && has_dot {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error: both stury.toml and .stury.toml exist in %s; remove one or pass --config\n", dir)
			}
			return "", false, false, false
		}
		if has_plain || has_dot {
			name := "stury.toml" if has_plain else ".stury.toml"
			sep := path_join_sep_cfg(dir)
			full, cerr := strings.concatenate({dir, sep, name}, alloc)
			if cerr != nil {
				if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
				return "", false, false, false
			}
			return full, false, true, true
		}
		if probe_dir_entry(probe_buf[:], dir, ".git", alloc) {
			return "", false, false, true
		}
		parent := os.dir(dir)
		if parent == "" || parent == dir {
			return "", false, false, true
		}
		dir = parent
	}
}
