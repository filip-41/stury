package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// Model compilation and JSON Schema export for `stury.toml`.

@(private, optimization_mode = "favor_size")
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
	if model.register_enum(&reg, {type = Config_Encoding, renames = {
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
@(optimization_mode = "favor_size")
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

// ---- Discovery

@(private = "file", optimization_mode = "favor_size")
path_join_sep_cfg :: proc "contextless" (dir: string) -> string {
	if len(dir) > 0 && (dir[len(dir) - 1] == '/' || dir[len(dir) - 1] == '\\') {
		return ""
	}
	return "/"
}

@(private, optimization_mode = "favor_size")
probe_dir_entry :: proc(buf: []u8, dir, name: string, alloc: runtime.Allocator) -> (exists: bool) {
	sep := path_join_sep_cfg(dir)
	need := len(dir) + len(sep) + len(name)
	if need <= len(buf) {
		n := copy(buf, dir)
		n += copy(buf[n:], sep)
		n += copy(buf[n:], name)
		return path_exists_fast(string(buf[:n]), alloc)
	}
	full, err := strings.concatenate({dir, sep, name}, alloc)
	if err != nil { return false }
	defer delete(full, alloc)
	return path_exists_fast(full, alloc)
}

@(private, optimization_mode = "favor_size")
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
	} else if env_cfg, env_owned, has_env := env_lookup_fast("STURY_CONFIG", alloc); has_env {
		if env_cfg != "" {
			if env_owned { return env_cfg, true, true, true }
			cp, err := strings.clone(env_cfg, alloc)
			if err != nil {
				if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
				return "", true, false, false
			}
			return cp, true, true, true
		}
		if env_owned { delete(env_cfg, alloc) }
	}

	cwd_buf: [4096]u8 = ---
	cwd: string
	cwd_owned := false
	if start_dir == "" {
		if fast_cwd, fast_ok := cwd_into_buf(cwd_buf[:]); fast_ok && fast_cwd != "" {
			cwd = fast_cwd
		}
	}
	if cwd == "" {
		probe_base := start_dir if start_dir != "" else "."
		cwerr: runtime.Allocator_Error
		cwd, cwerr = ci_resolve_abs_clean(probe_base, alloc)
		if cwerr != nil || cwd == "" {
			if cwd != "" { delete(cwd, alloc) }
			return "", false, false, true
		}
		cwd_owned = true
	}
	defer if cwd_owned { delete(cwd, alloc) }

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
