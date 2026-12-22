package fuzz_text

import "base:runtime"
import "core:c"
import "core:unicode/utf8"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/lua"
import "stury:formats/properties"
import "stury:formats/toml"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:render"

// Engine-free harness: JSON/JSONC/JSON5, TOML 1.0/1.1, DSV (CSV/TSV/Plain), HCL2, INI, dotenv,
// plus `render` (aligned table / GFM Markdown) and cross-format fact conservation (`X -> Y`).

@(private = "file")
check_render :: proc(doc: ^tape.Document, flags: u8, alloc: runtime.Allocator) {
	if (flags & 0x0C) != 0x04 {
		return
	}
	ropts := render.Options{
		sort_keys = (flags & 0x20) != 0,
		compact   = (flags & 0x40) != 0,
		no_header = (flags & 0x10) != 0,
		max_width = int(flags & 0x03) * 20,
		color     = (flags & 0x80) != 0,
	}
	mode: render.Mode = .Table if (flags & 0x01) == 0 else .Markdown
	if out, err := render.write(doc, mode, ropts, alloc); err == nil {
		defer delete(out, alloc)
		if !utf8.valid_string(string(out)) {
			fc.fuzz_abort("render.write emitted invalid UTF-8")
		}
	}
}

// ---- JSON / JSONC / JSON5 ----

@(export)
stury_fuzz_json :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "json", run_json)
}

@(private = "file")
run_json :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	specs := [3]json.Spec{.Json, .Jsonc, .Json5}
	spec_id := flags % 3
	tol := tape.Tolerances{}
	if (flags & 0x08) != 0 {
		tol += {.Non_Finite}
	}
	opts := tape.Options{
		budget   = fc.fuzz_budget(flags),
		tolerate = tol,
		dups     = fc.cycle_dups(flags >> 4),
		scratch  = alloc,
	}
	wopts := write.Options{
		indent    = 2 if (flags & 0x04) != 0 else 0,
		sort_keys = (flags & 0x20) != 0,
		ascii     = (flags & 0x40) != 0,
	}
	cf := chk.Format_Check_Flags{
		check_roundtrip_diff = true,
		check_idempotence    = spec_id == 0,
		reval_strip_tolerate = spec_id != 2,
		forbid_write_refusal = spec_id == 2 || .Non_Finite not_in tol,
		is_json_family       = true,
		skip_secondary       = (flags & 0x04) != 0,
	}
	doc: tape.Document
	if chk.fuzz_format(src, specs[spec_id], json.validate, json.build, json.write, opts, wopts, cf, "json", alloc, &doc) {
		defer tape.destroy(&doc)
		check_render(&doc, flags, alloc)
		// Cross-format JSONC/JSON5 -> TOML fact conservation check.
		if spec_id != 0 && (flags & 0x08) != 0 {
			chk.check_cross_facts(&doc, toml.Spec.Toml_1_1, toml.write, toml.validate, toml.as(.Toml_1_1).facts, "json->toml", alloc)
		}
	}
}

// ---- TOML 1.0 & 1.1 ----

@(export)
stury_fuzz_toml :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "toml", run_toml)
}

@(private = "file")
run_toml :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	spec := toml.Spec.Toml_1_0 if (flags & 0x01) != 0 else toml.Spec.Toml_1_1
	opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
	wopts := write.Options{
		sort_keys = (flags & 0x02) != 0,
		ascii     = (flags & 0x04) != 0,
	}
	cf := chk.Format_Check_Flags{
		check_roundtrip_diff = true,
		skip_secondary       = (flags & 0x08) != 0,
	}
	doc: tape.Document
	if chk.fuzz_format(src, spec, toml.validate, toml.build, toml.write, opts, wopts, cf, "toml", alloc, &doc) {
		defer tape.destroy(&doc)
		if (flags & 0x10) != 0 {
			chk.check_cross_facts(&doc, json.Spec.Jsonc, json.write, json.validate, json.as(.Jsonc).facts, "toml->jsonc", alloc)
		}
	}
}

// ---- DSV (CSV / TSV / Plain) ----

@(export)
stury_fuzz_dsv :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "dsv", run_dsv)
}

@(private = "file")
run_dsv :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	specs := [3]dsv.Spec{.Csv, .Tsv, .Plain}
	spec := specs[flags % 3]
	tol := tape.Tolerances{}
	if (flags & 0x04) != 0 { tol += {.Ragged} }
	if (flags & 0x08) != 0 { tol += {.Bare_Quote} }
	dopts := tape.Dsv_Options{
		no_header = (flags & 0x10) != 0,
		infer     = (flags & 0x20) != 0,
		comment   = '#' if (flags & 0x40) != 0 else 0,
	}
	opts := tape.Options{budget = fc.fuzz_budget(flags), tolerate = tol, format = dopts, scratch = alloc}
	wopts := write.Options{
		format = tape.Dsv_Options{no_header = dopts.no_header, comment = dopts.comment, crlf = (flags & 0x80) != 0},
	}
	cf := chk.Format_Check_Flags{
		check_idempotence = spec != .Plain && !dopts.infer && dopts.comment == 0 && tol == {},
		skip_secondary    = (flags & 0x04) != 0,
	}
	doc: tape.Document
	if chk.fuzz_format(src, spec, dsv.validate, dsv.build, dsv.write, opts, wopts, cf, "dsv", alloc, &doc) {
		defer tape.destroy(&doc)
		check_render(&doc, flags, alloc)
	}
}

// ---- HCL2 / Terraform ----

@(export)
stury_fuzz_hcl :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "hcl", run_hcl)
}

@(private = "file")
run_hcl :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
	wopts := write.Options{indent = 2 if (flags & 0x01) != 0 else 0, sort_keys = (flags & 0x02) != 0}
	cf := chk.Format_Check_Flags{skip_secondary = (flags & 0x04) != 0}
	doc: tape.Document
	if chk.fuzz_format(src, hcl.Spec.Hcl, hcl.validate, hcl.build, hcl.write, opts, wopts, cf, "hcl", alloc, &doc) {
		defer tape.destroy(&doc)
		if (flags & 0x08) != 0 {
			chk.check_cross_facts(&doc, json.Spec.Jsonc, json.write, json.validate, json.as(.Jsonc).facts, "hcl->jsonc", alloc)
		}
	}
}

// ---- INI & dotenv (shared helper) ----

@(private = "file")
run_kv_format :: proc(
	cur: ^fc.Cursor,
	spec: $S,
	$validate_fn: proc(src: []u8, spec: S, opts: tape.Options, alloc: runtime.Allocator) -> tape.Error,
	$build_fn: proc(src: []u8, spec: S, opts: tape.Options, alloc: runtime.Allocator) -> (tape.Document, tape.Error),
	$write_fn: proc(doc: ^tape.Document, spec: S, opts: write.Options, alloc: runtime.Allocator) -> ([]u8, tape.Facts, write.Error),
	label: string,
	alloc: runtime.Allocator,
) {
	if fc.cursor_remaining(cur) < 1 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	opts := tape.Options{
		budget  = fc.fuzz_budget(flags),
		dups    = fc.cycle_dups(flags >> 2),
		scratch = alloc,
	}
	wopts := write.Options{sort_keys = (flags & 0x02) != 0}
	cf := chk.Format_Check_Flags{
		check_idempotence = opts.dups != .All && opts.dups != .Group,
		skip_secondary    = (flags & 0x01) != 0,
	}
	chk.fuzz_format(src, spec, validate_fn, build_fn, write_fn, opts, wopts, cf, label, alloc)
}

@(export)
stury_fuzz_ini :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "ini", proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
		run_kv_format(cur, ini.Spec.Ini, ini.validate, ini.build, ini.write, "ini", alloc)
	})
}

@(export)
stury_fuzz_dotenv :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "dotenv", proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
		run_kv_format(cur, dotenv.Spec.Dotenv, dotenv.validate, dotenv.build, dotenv.write, "dotenv", alloc)
	})
}

@(export)
stury_fuzz_properties :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "properties", proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
		run_kv_format(cur, properties.Spec.Properties, properties.validate, properties.build, properties.write, "properties", alloc)
	})
}

@(export)
stury_fuzz_lua :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "lua", proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
		run_kv_format(cur, lua.Spec.Lua, lua.validate, lua.build, lua.write, "lua", alloc)
	})
}
