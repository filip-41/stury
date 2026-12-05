package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// ---- Project Configuration Loading, Validation & Diagnostics ----

@(private = "file", rodata)
ROOT_KEYS := [?]string{"version", "defaults", "files", "check", "fmt", "rules", "filters"}

@(private = "file", rodata)
DEFAULTS_KEYS := [?]string{
	"dups", "yaml_schema", "merge_keys", "xml_arrays", "unread_entities",
	"infer", "delimiter", "comment", "no_header", "ragged", "lazy_quotes",
	"color", "lib_dirs", "threads", "max_depth", "max_memory", "max_steps",
	"max_nodes", "expansion_limit", "alias_limit",
}

@(private = "file", rodata)
FILES_KEYS := [?]string{"include", "exclude", "respect_gitignore"}

@(private = "file", rodata)
CHECK_KEYS := [?]string{
	"report", "baseline", "max_errors", "schema_ref", "schema_draft",
	"format_assert", "redact", "skip_bad",
}

@(private = "file", rodata)
FMT_KEYS := [?]string{
	"indent", "tab", "compact", "sort_keys", "ascii",
	"out_delimiter", "out_comment", "out_no_header", "crlf", "grow_header", "report",
}

@(private = "file", rodata)
RULE_KEYS := [?]string{
	"files", "exclude", "format", "schema", "schema_ref", "schema_draft", "format_assert",
	"dups", "yaml_schema", "merge_keys", "xml_arrays", "unread_entities",
	"infer", "delimiter", "comment", "no_header", "ragged", "lazy_quotes",
	"redact", "skip_bad",
	"indent", "tab", "compact", "sort_keys", "ascii",
	"out_delimiter", "out_comment", "out_no_header", "crlf", "grow_header",
}

@(private = "file", rodata)
FILTER_KEYS := [?]string{
	"files", "exclude", "schema", "schema_ref", "schema_draft", "format_assert",
	"lang", "from", "infer", "no_header", "slurp", "raw_input", "null_input",
}

@(private = "file")
Config_Load_Ctx :: struct {
	path:     string,
	root_dir: string,
	raw:      []u8,
	doc:      ^tape.Document,
	stderr_w: io.Writer,
	aa:       runtime.Allocator,
	alloc:    runtime.Allocator,
}

@(private = "file")
cfg_did_you_mean_format :: proc(raw: string, alloc: runtime.Allocator) -> string {
	cands := make([dynamic]string, 0, 32, alloc)
	defer delete(cands)
	for id in engine.Format_Id {
		if e, ok := engine.entry_of_id(id); ok && e.name != "" {
			append(&cands, e.name)
		}
	}
	for extra in ([?]string{"ndjson", "jsonl", "json-seq", "toml1.0"}) {
		append(&cands, extra)
	}
	return engine.did_you_mean(raw, cands[:])
}

@(private = "file")
resolve_config_rel_path :: proc(root_dir, raw: string, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if raw == "" { return "", nil }
	if filepath.is_abs(raw) {
		return ci_resolve_abs_clean(raw, alloc)
	}
	joined, jerr := filepath.join({root_dir, raw}, alloc)
	if jerr != nil { return "", jerr }
	defer delete(joined, alloc)
	return ci_resolve_abs_clean(joined, alloc)
}

@(private = "file")
is_remote_schema_uri :: proc(s: string) -> bool {
	if strings.contains(s, "://") { return true }
	return len(s) >= len("schemastore:") && strings.equal_fold(s[:len("schemastore:")], "schemastore:")
}

@(private = "file")
validate_glob_pattern :: proc(pat: string) -> string {
	if pat == "" {
		return "glob pattern must not be empty"
	}
	for i := 0; i < len(pat); i += 1 {
		if pat[i] == 0 {
			return "glob pattern must not contain NUL bytes"
		}
	}
	p := pat[1:] if strings.has_prefix(pat, "!") else pat
	for i := 0; i < len(p); {
		if p[i] == '\\' && i + 1 < len(p) {
			i += 2
			continue
		}
		if p[i] == '[' {
			j := i + 1
			if j < len(p) && (p[j] == '!' || p[j] == '^') { j += 1 }
			first, closed := true, false
			for j < len(p) {
				if p[j] == ']' && !first {
					closed = true
					j += 1
					break
				}
				j += 2 if (p[j] == '\\' && j + 1 < len(p)) else 1
				first = false
			}
			if !closed {
				return "unclosed character class '[' in glob pattern"
			}
			i = j
			continue
		}
		i += 1
	}
	return ""
}

@(private = "file")
validate_rfc6901_ptr :: proc(ptr: string) -> string {
	if ptr == "" || ptr[0] != '/' {
		return "redact pointer must be an RFC 6901 JSON Pointer starting with '/'"
	}
	for i := 1; i < len(ptr); i += 1 {
		if ptr[i] == '~' {
			if i + 1 >= len(ptr) || (ptr[i + 1] != '0' && ptr[i + 1] != '1') {
				return "malformed RFC 6901 '~' escape in redact pointer"
			}
			i += 1
		}
	}
	return ""
}

@(private = "file")
doc_node_at_ptr :: proc(doc: ^tape.Document, ptr: string) -> (idx: tape.Node_Index, exact: bool) {
	if doc == nil || len(doc.nodes) == 0 { return 0, false }
	if ptr == "" || ptr == "/" { return tape.ROOT, true }
	r := tape.Reader{doc = doc}
	cur := tape.Node_Index(tape.ROOT)
	rem := ptr[1:] if ptr[0] == '/' else ptr
	for len(rem) > 0 {
		slash := strings.index_byte(rem, '/')
		seg := rem[:slash] if slash >= 0 else rem
		rem = rem[slash + 1:] if slash >= 0 else ""
		kind := doc.nodes[cur].kind
		if kind == .Object {
			next, p := tape.member(r, cur, seg)
			if p != .Found { return cur, false }
			cur = next
		} else if kind == .Array {
			idx_n := 0
			ok := len(seg) > 0
			for b in transmute([]u8)seg {
				if b < '0' || b > '9' { ok = false; break }
				idx_n = idx_n * 10 + int(b - '0')
			}
			if !ok { return cur, false }
			next, p := tape.element(r, cur, idx_n)
			if p != .Found { return cur, false }
			cur = next
		} else {
			return cur, false
		}
	}
	return cur, true
}

@(private = "file")
print_config_error_at :: proc(lc: ^Config_Load_Ctx, ptr, msg: string) {
	off := u64(0)
	if lc.doc != nil && len(lc.doc.nodes) > 0 {
		idx, _ := doc_node_at_ptr(lc.doc, ptr)
		off = lc.doc.nodes[idx].lo
	}
	print_located_error(lc.stderr_w, "stury: config error", lc.path, lc.raw, off, msg)
}

@(private = "file")
print_config_error_field :: proc(lc: ^Config_Load_Ctx, base_ptr, field, msg: string) {
	ptr := fmt.aprintf("%s/%s", base_ptr, field, allocator = lc.alloc)
	defer delete(ptr, lc.alloc)
	print_config_error_at(lc, ptr, msg)
}

// ---- Reusable Semantic Field Validators ----

@(private = "file")
validate_char_field :: proc(lc: ^Config_Load_Ctx, base_ptr, field, val: string) -> (u8, bool) {
	b, ok := parse_char_arg(val)
	if !ok {
		msg := fmt.aprintf("%s must be a single ASCII byte (or \\t, \\r, \\n)", field, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, field, msg)
		delete(msg, lc.alloc)
		return 0, false
	}
	return b, true
}

@(private = "file")
validate_schema_path_field :: proc(lc: ^Config_Load_Ctx, base_ptr, raw_schema: string) -> (string, bool) {
	if is_remote_schema_uri(raw_schema) {
		print_config_error_field(lc, base_ptr, "schema", "remote/catalog schemas are not enabled; point schema to a local file path")
		return "", false
	}
	if strings.index_byte(raw_schema, 0) >= 0 {
		print_config_error_field(lc, base_ptr, "schema", "schema path must not contain NUL bytes")
		return "", false
	}
	res_sc, scerr := resolve_config_rel_path(lc.root_dir, raw_schema, lc.aa)
	if scerr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return "", false
	}
	if !os.exists(res_sc) || os.is_dir(res_sc) {
		msg := fmt.aprintf("schema file %q not found (resolved to %s)", raw_schema, res_sc, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, "schema", msg)
		delete(msg, lc.alloc)
		return "", false
	}
	return res_sc, true
}

@(private = "file")
validate_schema_ref_field :: proc(lc: ^Config_Load_Ctx, base_ptr, raw_ref: string) -> (string, bool) {
	if raw_ref == "" || strings.index_byte(raw_ref, 0) >= 0 {
		print_config_error_field(lc, base_ptr, "schema_ref", "schema_ref must be a non-empty directory path")
		return "", false
	}
	res_ref, rferr := resolve_config_rel_path(lc.root_dir, raw_ref, lc.aa)
	if rferr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return "", false
	}
	if !os.is_dir(res_ref) {
		msg := fmt.aprintf("schema_ref %q is not a directory (resolved to %s)", raw_ref, res_ref, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, "schema_ref", msg)
		delete(msg, lc.alloc)
		return "", false
	}
	return res_ref, true
}

@(private = "file")
validate_format_field :: proc(lc: ^Config_Load_Ctx, base_ptr, field, raw_fmt: string) -> (engine.Spec, engine.Framing, bool) {
	if raw_fmt == "" {
		msg := fmt.aprintf("%s must not be empty", field, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, field, msg)
		delete(msg, lc.alloc)
		return nil, .Single, false
	}
	sp, fr, ok := parse_format(raw_fmt)
	if !ok {
		sug := cfg_did_you_mean_format(raw_fmt, lc.alloc)
		msg := fmt.aprintf("unknown format %q; did you mean %q?", raw_fmt, sug, allocator = lc.alloc) if sug != "" else fmt.aprintf("unknown format %q", raw_fmt, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, field, msg)
		delete(msg, lc.alloc)
		return nil, .Single, false
	}
	return sp, fr, true
}

@(private = "file")
validate_redact_list :: proc(lc: ^Config_Load_Ctx, base_ptr: string, ptrs: []string) -> bool {
	for rp, ri in ptrs {
		if verr := validate_rfc6901_ptr(rp); verr != "" {
			ptr := fmt.aprintf("%s/redact/%d", base_ptr, ri, allocator = lc.alloc)
			print_config_error_at(lc, ptr, verr)
			delete(ptr, lc.alloc)
			return false
		}
	}
	return true
}

@(private = "file")
validate_layout_combo :: proc(lc: ^Config_Load_Ctx, base_ptr, scope_label: string, has_indent, has_tab, tab, has_compact, compact: bool) -> bool {
	if has_tab && tab && has_indent {
		msg := fmt.aprintf("tab and indent cannot both be set in %s", scope_label, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, "tab", msg)
		delete(msg, lc.alloc)
		return false
	}
	if has_compact && compact && (has_indent || (has_tab && tab)) {
		msg := fmt.aprintf("compact cannot be combined with indent or tab in %s", scope_label, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, "compact", msg)
		delete(msg, lc.alloc)
		return false
	}
	return true
}

@(private = "file")
compile_glob_list :: proc(lc: ^Config_Load_Ctx, patterns: []string, ptr_prefix: string) -> (globs: []Glob, raw_copy: []string, ok: bool) {
	if len(patterns) == 0 { return nil, nil, true }
	gl, gerr := make([]Glob, len(patterns), lc.aa)
	rc, rerr := make([]string, len(patterns), lc.aa)
	if gerr != nil || rerr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return nil, nil, false
	}
	for p, i in patterns {
		if verr := validate_glob_pattern(p); verr != "" {
			ptr := fmt.aprintf("%s/%d", ptr_prefix, i, allocator = lc.alloc)
			print_config_error_at(lc, ptr, verr)
			delete(ptr, lc.alloc)
			return nil, nil, false
		}
		cloned, cerr := strings.clone(p, lc.aa)
		if cerr != nil {
			if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
			return nil, nil, false
		}
		rc[i] = cloned
		gl[i] = glob_of(cloned)
	}
	return gl, rc, true
}

// ---- Model Diagnostics ----

@(private = "file")
valid_keys_for_parent :: proc(parent_ptr: string) -> []string {
	switch parent_ptr {
	case "", "/":    return ROOT_KEYS[:]
	case "/defaults": return DEFAULTS_KEYS[:]
	case "/files":    return FILES_KEYS[:]
	case "/check":    return CHECK_KEYS[:]
	case "/fmt":      return FMT_KEYS[:]
	}
	if strings.has_prefix(parent_ptr, "/rules/") { return RULE_KEYS[:] }
	if strings.has_prefix(parent_ptr, "/filters/") { return FILTER_KEYS[:] }
	return nil
}

@(private = "file")
enum_choices_for_ptr :: proc(ptr: string) -> []string {
	last := ptr[strings.last_index_byte(ptr, '/') + 1:]
	switch last {
	case "dups":         return DUPS_CHOICES[:]
	case "yaml_schema":  return YAML_SCHEMA_CHOICES[:]
	case "xml_arrays":   return XML_ARRAYS_CHOICES[:]
	case "color":        return COLOR_CHOICES[:]
	case "schema_draft": return SCHEMA_DRAFT_CHOICES[:]
	case "lang":         return FILTER_LANG_CHOICES[:]
	case "report":
		return FMT_REPORT_CHOICES[:] if strings.has_prefix(ptr, "/fmt/") else REPORT_CHOICES[:]
	}
	return nil
}

@(private = "file")
report_model_errors :: proc(
	stderr_w: io.Writer,
	path: string,
	raw: []u8,
	doc: ^tape.Document,
	sink: ^model.Sink,
	err: model.Error,
	alloc: runtime.Allocator,
) {
	if stderr_w.procedure == nil { return }
	if len(sink.entries) == 0 {
		if me, ok := err.(model.Model_Error); ok {
			off := me.at if me.at != tape.NO_BYTE else u64(0)
			msg := fmt.aprintf("invalid config at %s (%v)", me.pointer if me.pointer != "" else "/", me.kind, allocator = alloc)
			print_located_error(stderr_w, "stury: config error", path, raw, off, msg)
			delete(msg, alloc)
		} else {
			fmt.wprintf(stderr_w, "stury: config error (%s): invalid configuration\n", path)
		}
		return
	}
	for e in sink.entries {
		ptr := e.pointer if e.pointer != "" else "/"
		off := e.at if e.at != tape.NO_BYTE else u64(0)
		msg: string
		#partial switch e.kind {
		case .Not_Allowed:
			last_slash := strings.last_index_byte(ptr, '/')
			parent := ptr[:last_slash] if last_slash > 0 else ""
			key := e.operand if e.operand != "" else (ptr[last_slash + 1:] if last_slash >= 0 else ptr)
			if sug := engine.did_you_mean(key, valid_keys_for_parent(parent)); sug != "" {
				msg = fmt.aprintf("unknown key %q at %s; did you mean %q?", key, ptr, sug, allocator = alloc)
			} else {
				msg = fmt.aprintf("unknown key %q at %s", key, ptr, allocator = alloc)
			}
		case .Not_A_Member:
			bad_val := e.operand
			val_buf: [128]u8
			if bad_val == "" && doc != nil {
				if nidx, exact := doc_node_at_ptr(doc, ptr); exact && doc.nodes[nidx].kind == .String {
					if s, sok := tape.node_text(doc, nidx, val_buf[:]); sok {
						bad_val = s
					}
				}
			}
			choices := enum_choices_for_ptr(ptr)
			if sug := engine.did_you_mean(bad_val, choices); sug != "" {
				msg = fmt.aprintf("invalid value %q at %s; did you mean %q?", bad_val, ptr, sug, allocator = alloc)
			} else if len(choices) > 0 {
				joined := strings.join(choices, ", ", alloc)
				msg = fmt.aprintf("invalid value %q at %s (expected one of: %s)", bad_val, ptr, joined, allocator = alloc)
				delete(joined, alloc)
			} else {
				msg = fmt.aprintf("invalid value %q at %s", bad_val, ptr, allocator = alloc)
			}
		case .Below_Minimum, .Above_Maximum:
			if ptr == "/version" {
				msg = fmt.aprintf("unsupported config version at /version (expected 1)", allocator = alloc)
			} else if e.want.text != "" {
				rel := "at least" if e.kind == .Below_Minimum else "at most"
				msg = fmt.aprintf("value at %s must be %s %s", ptr, rel, e.want.text, allocator = alloc)
			} else {
				msg = fmt.aprintf("value out of range at %s", ptr, allocator = alloc)
			}
		case .Missing_Field:
			msg = fmt.aprintf("missing required key %q at %s", e.operand, ptr, allocator = alloc) if e.operand != "" else fmt.aprintf("missing required key at %s", ptr, allocator = alloc)
		case .Too_Few:
			msg = fmt.aprintf("array at %s must not be empty", ptr, allocator = alloc)
		case .Too_Short, .Too_Long:
			msg = fmt.aprintf("invalid length at %s", ptr, allocator = alloc)
		case .Wrong_Kind:
			msg = fmt.aprintf("wrong type at %s (expected %s)", ptr, e.want.text, allocator = alloc) if e.want.text != "" else fmt.aprintf("wrong type at %s", ptr, allocator = alloc)
		case .Duplicate_Key:
			msg = fmt.aprintf("duplicate key at %s", ptr, allocator = alloc)
		case:
			msg = fmt.aprintf("invalid configuration at %s (%v)", ptr, e.kind, allocator = alloc)
		}
		print_located_error(stderr_w, "stury: config error", path, raw, off, msg)
		delete(msg, alloc)
	}
}

@(private = "file")
map_fmt_report :: proc "contextless" (r: Config_Fmt_Report) -> Report_Kind {
	switch r {
	case .Lines:  return .Lines
	case .Json:   return .Json
	case .Sarif:  return .Sarif
	case .Github: return .Github
	case .Gitlab: return .Gitlab
	case .Junit:  return .Junit
	}
	return .Lines
}

// Loads and strictly validates a project config file into `cfg`.
// Returns `ok = false` on read, syntax, schema, or semantic errors (already printed to `stderr_w`).
@(private)
project_config_load :: proc(
	cfg: ^Project_Config,
	o: ^Options,
	allow_discover: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	start_dir := "",
	env_config: Maybe(string) = nil,
) -> (ok: bool) {
	cfg^ = {alloc = alloc}
	found_path, explicit, found, dok := discover_config_path(o, allow_discover, stderr_w, alloc, start_dir, env_config)
	if !dok { return false }
	if !found { return true }
	defer delete(found_path, alloc)
	return project_config_load_path(cfg, found_path, explicit, stderr_w, alloc)
}

@(private)
project_config_load_path :: proc(
	cfg: ^Project_Config,
	config_path: string,
	explicit: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (ok: bool) {
	cfg^ = {alloc = alloc}
	raw, rerr := os.read_entire_file(config_path, alloc)
	if rerr != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: config error: Could not open %s: %s\n", config_path, format_os_error(rerr))
		}
		return false
	}
	defer delete(raw, alloc)

	toml_spec := engine.spec_of_id(.Toml_1_1)
	doc, berr := engine.build(raw, toml_spec, {dups = .Refuse, budget = CONFIG_BUDGET}, alloc)
	if berr != nil {
		err_buf: [512]u8
		e, _ := engine.entry_of_spec(toml_spec)
		at, sent := tape.NO_BYTE, ""
		if f, is_f := berr.(tape.Fault); is_f && f.at != tape.NO_BYTE {
			at = f.at
			full := tape.error_message(err_buf[:], f, raw, e.format)
			sent = full
			if c1 := strings.index_byte(full, ':'); c1 >= 0 {
				rest := full[c1 + 1:]
				if c2 := strings.index_byte(rest, ':'); c2 >= 0 {
					if t := strings.trim_left_space(rest[c2 + 1:]); t != "" { sent = t }
				}
			}
		} else if ex, is_ex := berr.(tape.Exceeded); is_ex && ex.at != tape.NO_BYTE {
			at = ex.at
			sent = "Exceeds config size or nesting limit"
		}
		if at != tape.NO_BYTE && len(raw) > 0 {
			print_located_error(stderr_w, "stury: config error", config_path, raw, at, sent)
		} else {
			msg := tape.error_message(err_buf[:], berr, raw, e.format)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error (%s): %s\n", config_path, msg if msg != "" else "TOML parse error")
			}
		}
		return false
	}
	defer tape.destroy_document(&doc)

	m, mok := compile_config_model(alloc)
	if !mok {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return false
	}
	defer model.destroy(&m)

	mem.dynamic_arena_init(&cfg.arena, alloc, alloc, block_size = 4096)
	cfg.arena_ready = true
	keep := false
	defer if !keep { project_config_destroy(cfg) }
	aa := mem.dynamic_arena_allocator(&cfg.arena)

	sink: model.Sink
	model.sink_init(&sink, alloc)
	defer model.destroy(&sink)

	cf: Config_File
	if lerr := model.load_document(&m, &doc, &cf, &sink, {dups = .Refuse, budget = CONFIG_BUDGET}, aa); lerr != nil {
		report_model_errors(stderr_w, config_path, raw, &doc, &sink, lerr, alloc)
		model.error_destroy(lerr, aa)
		return false
	}

	abs_path, aperr := ci_resolve_abs_clean(config_path, aa)
	if aperr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return false
	}
	raw_dir := filepath.dir(abs_path)
	if raw_dir == "" { raw_dir = "." }
	root_dir, rderr := ci_resolve_abs_clean(raw_dir, aa)
	if rderr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return false
	}

	lc := Config_Load_Ctx{
		path     = config_path,
		root_dir = root_dir,
		raw      = raw,
		doc      = &doc,
		stderr_w = stderr_w,
		aa       = aa,
		alloc    = alloc,
	}

	cfg.loaded = true
	cfg.explicit = explicit
	cfg.path = abs_path
	cfg.root_dir = root_dir
	cfg.version = int(cf.version) if model.was_set(&m, Config_File, cf.set, "version") else 1
	if cfg.version != 1 {
		msg := fmt.aprintf("unsupported config version %d (expected 1)", cfg.version, allocator = alloc)
		print_config_error_at(&lc, "/version", msg)
		delete(msg, alloc)
		return false
	}

	if !load_config_defaults(&lc, &m, &cf, &cfg.defaults) { return false }
	if !load_config_files(&lc, &m, &cf, &cfg.files) { return false }
	if !load_config_check(&lc, &m, &cf, &cfg.check) { return false }
	if !load_config_fmt(&lc, &m, &cf, &cfg.fmt) { return false }
	if !load_config_rules(&lc, &m, cf.rules, &cfg.rules) { return false }
	if !load_config_filters(&lc, &m, cf.filters, &cfg.filters) { return false }

	keep = true
	return true
}

@(private = "file")
load_config_defaults :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cd: ^Compiled_Defaults) -> bool {
	if !model.was_set(m, Config_File, cf.set, "defaults") { return true }
	d := &cf.defaults
	if model.was_set(m, Config_Defaults, d.set, "dups") { cd.has_dups, cd.dups = true, tape.Duplicates(d.dups) }
	if model.was_set(m, Config_Defaults, d.set, "yaml_schema") { cd.has_yaml_schema, cd.yaml_schema = true, tape.Yaml_Dialect(d.yaml_schema) }
	if model.was_set(m, Config_Defaults, d.set, "merge_keys") { cd.has_merge_keys, cd.merge_keys = true, d.merge_keys }
	if model.was_set(m, Config_Defaults, d.set, "xml_arrays") { cd.has_xml_arrays, cd.xml_arrays = true, tape.Xml_Arrays(d.xml_arrays) }
	if model.was_set(m, Config_Defaults, d.set, "unread_entities") { cd.has_unread_entities, cd.unread_entities = true, d.unread_entities }
	if model.was_set(m, Config_Defaults, d.set, "infer") { cd.has_infer, cd.infer = true, d.infer }
	if model.was_set(m, Config_Defaults, d.set, "delimiter") {
		b, bok := validate_char_field(lc, "/defaults", "delimiter", d.delimiter)
		if !bok { return false }
		cd.has_delimiter, cd.delimiter = true, b
	}
	if model.was_set(m, Config_Defaults, d.set, "comment") {
		b, bok := validate_char_field(lc, "/defaults", "comment", d.comment)
		if !bok { return false }
		cd.has_comment, cd.comment = true, b
	}
	if model.was_set(m, Config_Defaults, d.set, "no_header") { cd.has_no_header, cd.no_header = true, d.no_header }
	if model.was_set(m, Config_Defaults, d.set, "ragged") { cd.has_ragged, cd.ragged = true, d.ragged }
	if model.was_set(m, Config_Defaults, d.set, "lazy_quotes") { cd.has_lazy_quotes, cd.lazy_quotes = true, d.lazy_quotes }
	if model.was_set(m, Config_Defaults, d.set, "color") { cd.has_color, cd.color = true, Color_Mode(d.color) }
	if model.was_set(m, Config_Defaults, d.set, "lib_dirs") && len(d.lib_dirs) > 0 {
		dirs, derr := make([]string, len(d.lib_dirs), lc.aa)
		if derr != nil {
			if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
			return false
		}
		for raw_ld, li in d.lib_dirs {
			if raw_ld == "" || strings.index_byte(raw_ld, 0) >= 0 {
				ptr := fmt.aprintf("/defaults/lib_dirs/%d", li, allocator = lc.alloc)
				print_config_error_at(lc, ptr, "lib_dirs entry must be a non-empty path")
				delete(ptr, lc.alloc)
				return false
			}
			res_ld, rlerr := resolve_config_rel_path(lc.root_dir, raw_ld, lc.aa)
			if rlerr != nil {
				if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
				return false
			}
			dirs[li] = res_ld
		}
		cd.lib_dirs = dirs
	}
	if model.was_set(m, Config_Defaults, d.set, "threads") { cd.has_threads, cd.threads = true, int(d.threads) }
	if model.was_set(m, Config_Defaults, d.set, "max_depth") { cd.has_max_depth, cd.max_depth = true, d.max_depth }
	if model.was_set(m, Config_Defaults, d.set, "max_memory") { cd.has_max_memory, cd.max_memory = true, d.max_memory }
	if model.was_set(m, Config_Defaults, d.set, "max_steps") { cd.has_max_steps, cd.max_steps = true, d.max_steps }
	if model.was_set(m, Config_Defaults, d.set, "max_nodes") { cd.has_max_nodes, cd.max_nodes = true, d.max_nodes }
	if model.was_set(m, Config_Defaults, d.set, "expansion_limit") { cd.has_expansion_limit, cd.expansion_limit = true, d.expansion_limit }
	if model.was_set(m, Config_Defaults, d.set, "alias_limit") { cd.has_alias_limit, cd.alias_limit = true, d.alias_limit }
	return true
}

@(private = "file")
load_config_files :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, out: ^Compiled_Files) -> bool {
	out.respect_gitignore = true
	if !model.was_set(m, Config_File, cf.set, "files") { return true }
	f := &cf.files
	if model.was_set(m, Config_Files, f.set, "include") {
		gl, rc, gok := compile_glob_list(lc, f.include, "/files/include")
		if !gok { return false }
		out.include, out.include_raw = gl, rc
	}
	if model.was_set(m, Config_Files, f.set, "exclude") {
		gl, rc, gok := compile_glob_list(lc, f.exclude, "/files/exclude")
		if !gok { return false }
		out.exclude, out.exclude_raw = gl, rc
	}
	if model.was_set(m, Config_Files, f.set, "respect_gitignore") {
		out.has_respect_gitignore, out.respect_gitignore = true, f.respect_gitignore
	}
	return true
}

@(private = "file")
load_config_check :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cc: ^Compiled_Check) -> bool {
	if !model.was_set(m, Config_File, cf.set, "check") { return true }
	ck := &cf.check
	if model.was_set(m, Config_Check, ck.set, "report") { cc.has_report, cc.report = true, Report_Kind(ck.report) }
	if model.was_set(m, Config_Check, ck.set, "baseline") {
		if ck.baseline == "" || strings.index_byte(ck.baseline, 0) >= 0 {
			print_config_error_field(lc, "/check", "baseline", "baseline path must be a non-empty local file path")
			return false
		}
		if is_remote_schema_uri(ck.baseline) {
			print_config_error_field(lc, "/check", "baseline", "baseline must be a local file path, not a URI")
			return false
		}
		res_bl, blerr := resolve_config_rel_path(lc.root_dir, ck.baseline, lc.aa)
		if blerr != nil {
			if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
			return false
		}
		if os.is_dir(res_bl) {
			msg := fmt.aprintf("baseline %q resolves to a directory (%s)", ck.baseline, res_bl, allocator = lc.alloc)
			print_config_error_field(lc, "/check", "baseline", msg)
			delete(msg, lc.alloc)
			return false
		}
		cc.has_baseline, cc.baseline, cc.baseline_raw = true, res_bl, ck.baseline
	}
	if model.was_set(m, Config_Check, ck.set, "max_errors") { cc.has_max_errors, cc.max_errors = true, int(ck.max_errors) }
	if model.was_set(m, Config_Check, ck.set, "schema_ref") {
		res_ref, rok := validate_schema_ref_field(lc, "/check", ck.schema_ref)
		if !rok { return false }
		cc.has_schema_ref, cc.schema_ref = true, res_ref
	}
	if model.was_set(m, Config_Check, ck.set, "schema_draft") { cc.has_schema_draft, cc.schema_draft = true, schema.Draft(ck.schema_draft) }
	if model.was_set(m, Config_Check, ck.set, "format_assert") { cc.has_format_assert, cc.format_assert = true, ck.format_assert }
	if model.was_set(m, Config_Check, ck.set, "redact") && len(ck.redact) > 0 {
		if !validate_redact_list(lc, "/check", ck.redact) { return false }
		cc.redact = ck.redact
	}
	if model.was_set(m, Config_Check, ck.set, "skip_bad") { cc.has_skip_bad, cc.skip_bad = true, ck.skip_bad }
	return true
}

@(private = "file")
load_config_fmt :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cfm: ^Compiled_Fmt) -> bool {
	if !model.was_set(m, Config_File, cf.set, "fmt") { return true }
	fm := &cf.fmt
	if model.was_set(m, Config_Fmt, fm.set, "indent") { cfm.has_indent, cfm.indent = true, fm.indent }
	if model.was_set(m, Config_Fmt, fm.set, "tab") { cfm.has_tab, cfm.tab = true, fm.tab }
	if model.was_set(m, Config_Fmt, fm.set, "compact") { cfm.has_compact, cfm.compact = true, fm.compact }
	if !validate_layout_combo(lc, "/fmt", "[fmt]", cfm.has_indent, cfm.has_tab, cfm.tab, cfm.has_compact, cfm.compact) { return false }
	if model.was_set(m, Config_Fmt, fm.set, "sort_keys") { cfm.has_sort_keys, cfm.sort_keys = true, fm.sort_keys }
	if model.was_set(m, Config_Fmt, fm.set, "ascii") { cfm.has_ascii, cfm.ascii = true, fm.ascii }
	if model.was_set(m, Config_Fmt, fm.set, "out_delimiter") {
		b, bok := validate_char_field(lc, "/fmt", "out_delimiter", fm.out_delimiter)
		if !bok { return false }
		cfm.has_out_delimiter, cfm.out_delimiter = true, b
	}
	if model.was_set(m, Config_Fmt, fm.set, "out_comment") {
		b, bok := validate_char_field(lc, "/fmt", "out_comment", fm.out_comment)
		if !bok { return false }
		cfm.has_out_comment, cfm.out_comment = true, b
	}
	if model.was_set(m, Config_Fmt, fm.set, "out_no_header") { cfm.has_out_no_header, cfm.out_no_header = true, fm.out_no_header }
	if model.was_set(m, Config_Fmt, fm.set, "crlf") { cfm.has_crlf, cfm.crlf = true, fm.crlf }
	if model.was_set(m, Config_Fmt, fm.set, "grow_header") { cfm.has_grow_header, cfm.grow_header = true, fm.grow_header }
	if model.was_set(m, Config_Fmt, fm.set, "report") { cfm.has_report, cfm.report = true, map_fmt_report(fm.report) }
	return true
}

@(private = "file")
load_config_rules :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), raw_rules: []Config_Rule, out: ^[]Compiled_Rule) -> bool {
	if len(raw_rules) == 0 { return true }
	rules_out, rerr := make([]Compiled_Rule, len(raw_rules), lc.aa)
	if rerr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return false
	}
	any_prior_schema := false
	for &r, ri in raw_rules {
		cr := &rules_out[ri]
		base_ptr := fmt.aprintf("/rules/%d", ri, allocator = lc.alloc)
		defer delete(base_ptr, lc.alloc)

		files_ptr := fmt.aprintf("%s/files", base_ptr, allocator = lc.alloc)
		fgl, frc, fok := compile_glob_list(lc, r.files, files_ptr)
		delete(files_ptr, lc.alloc)
		if !fok { return false }
		cr.files, cr.files_raw = fgl, frc

		if model.was_set(m, Config_Rule, r.set, "exclude") {
			ex_ptr := fmt.aprintf("%s/exclude", base_ptr, allocator = lc.alloc)
			egl, erc, eok := compile_glob_list(lc, r.exclude, ex_ptr)
			delete(ex_ptr, lc.alloc)
			if !eok { return false }
			cr.exclude, cr.exclude_raw = egl, erc
		}
		if model.was_set(m, Config_Rule, r.set, "format") {
			sp, fr, ok_fmt := validate_format_field(lc, base_ptr, "format", r.format)
			if !ok_fmt { return false }
			cr.has_format, cr.format_name, cr.spec, cr.framing = true, r.format, sp, fr
		}
		if model.was_set(m, Config_Rule, r.set, "schema") {
			cr.has_schema, cr.schema_raw = true, r.schema
			if r.schema != "" {
				res_sc, sok := validate_schema_path_field(lc, base_ptr, r.schema)
				if !sok { return false }
				cr.schema_path = res_sc
				any_prior_schema = true
			}
		}
		if model.was_set(m, Config_Rule, r.set, "schema_ref") {
			res_ref, rok := validate_schema_ref_field(lc, base_ptr, r.schema_ref)
			if !rok { return false }
			cr.has_schema_ref, cr.schema_ref = true, res_ref
		}
		if model.was_set(m, Config_Rule, r.set, "schema_draft") { cr.has_schema_draft, cr.schema_draft = true, schema.Draft(r.schema_draft) }
		if model.was_set(m, Config_Rule, r.set, "format_assert") { cr.has_format_assert, cr.format_assert = true, r.format_assert }
		if model.was_set(m, Config_Rule, r.set, "dups") { cr.has_dups, cr.dups = true, tape.Duplicates(r.dups) }
		if model.was_set(m, Config_Rule, r.set, "yaml_schema") { cr.has_yaml_schema, cr.yaml_schema = true, tape.Yaml_Dialect(r.yaml_schema) }
		if model.was_set(m, Config_Rule, r.set, "merge_keys") { cr.has_merge_keys, cr.merge_keys = true, r.merge_keys }
		if model.was_set(m, Config_Rule, r.set, "xml_arrays") { cr.has_xml_arrays, cr.xml_arrays = true, tape.Xml_Arrays(r.xml_arrays) }
		if model.was_set(m, Config_Rule, r.set, "unread_entities") { cr.has_unread_entities, cr.unread_entities = true, r.unread_entities }
		if model.was_set(m, Config_Rule, r.set, "infer") { cr.has_infer, cr.infer = true, r.infer }
		if model.was_set(m, Config_Rule, r.set, "delimiter") {
			b, bok := validate_char_field(lc, base_ptr, "delimiter", r.delimiter)
			if !bok { return false }
			cr.has_delimiter, cr.delimiter = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "comment") {
			b, bok := validate_char_field(lc, base_ptr, "comment", r.comment)
			if !bok { return false }
			cr.has_comment, cr.comment = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "no_header") { cr.has_no_header, cr.no_header = true, r.no_header }
		if model.was_set(m, Config_Rule, r.set, "ragged") { cr.has_ragged, cr.ragged = true, r.ragged }
		if model.was_set(m, Config_Rule, r.set, "lazy_quotes") { cr.has_lazy_quotes, cr.lazy_quotes = true, r.lazy_quotes }
		if model.was_set(m, Config_Rule, r.set, "redact") && len(r.redact) > 0 {
			if !validate_redact_list(lc, base_ptr, r.redact) { return false }
			cr.redact = r.redact
		}
		if model.was_set(m, Config_Rule, r.set, "skip_bad") { cr.has_skip_bad, cr.skip_bad = true, r.skip_bad }
		if model.was_set(m, Config_Rule, r.set, "indent") { cr.has_indent, cr.indent = true, r.indent }
		if model.was_set(m, Config_Rule, r.set, "tab") { cr.has_tab, cr.tab = true, r.tab }
		if model.was_set(m, Config_Rule, r.set, "compact") { cr.has_compact, cr.compact = true, r.compact }
		if !validate_layout_combo(lc, base_ptr, "the same rule", cr.has_indent, cr.has_tab, cr.tab, cr.has_compact, cr.compact) { return false }
		if model.was_set(m, Config_Rule, r.set, "sort_keys") { cr.has_sort_keys, cr.sort_keys = true, r.sort_keys }
		if model.was_set(m, Config_Rule, r.set, "ascii") { cr.has_ascii, cr.ascii = true, r.ascii }
		if model.was_set(m, Config_Rule, r.set, "out_delimiter") {
			b, bok := validate_char_field(lc, base_ptr, "out_delimiter", r.out_delimiter)
			if !bok { return false }
			cr.has_out_delimiter, cr.out_delimiter = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "out_comment") {
			b, bok := validate_char_field(lc, base_ptr, "out_comment", r.out_comment)
			if !bok { return false }
			cr.has_out_comment, cr.out_comment = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "out_no_header") { cr.has_out_no_header, cr.out_no_header = true, r.out_no_header }
		if model.was_set(m, Config_Rule, r.set, "crlf") { cr.has_crlf, cr.crlf = true, r.crlf }
		if model.was_set(m, Config_Rule, r.set, "grow_header") { cr.has_grow_header, cr.grow_header = true, r.grow_header }

		if cr.has_format {
			if fe, fe_ok := engine.entry_of_spec(cr.spec); fe_ok {
				if fe.family != .Yaml && (cr.has_yaml_schema || cr.has_merge_keys) {
					bad_k := "yaml_schema" if cr.has_yaml_schema else "merge_keys"
					msg := fmt.aprintf("%s applies only to YAML format, not format %q", bad_k, cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, bad_k, msg)
					delete(msg, lc.alloc)
					return false
				}
				if fe.family != .Xml && (cr.has_xml_arrays || cr.has_unread_entities) {
					bad_k := "xml_arrays" if cr.has_xml_arrays else "unread_entities"
					msg := fmt.aprintf("%s applies only to XML format, not format %q", bad_k, cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, bad_k, msg)
					delete(msg, lc.alloc)
					return false
				}
				has_dsv_opt := cr.has_delimiter || cr.has_comment || cr.has_no_header || cr.has_ragged || cr.has_lazy_quotes || cr.has_out_delimiter || cr.has_out_comment || cr.has_out_no_header || cr.has_crlf || cr.has_grow_header
				if !fe.tabular && has_dsv_opt {
					msg := fmt.aprintf("DSV options apply only to CSV/TSV/Plain format, not format %q", cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, "format", msg)
					delete(msg, lc.alloc)
					return false
				}
			}
		}
		if cr.has_xml_arrays && cr.xml_arrays == .Schema {
			cleared_here := cr.has_schema && cr.schema_path == ""
			if cleared_here || (!cr.has_schema && !any_prior_schema) {
				print_config_error_field(lc, base_ptr, "xml_arrays", "xml_arrays = \"schema\" requires a schema binding")
				return false
			}
		}
	}
	out^ = rules_out
	return true
}

@(private = "file")
load_config_filters :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), raw_filters: []Config_Filter, out: ^[]Compiled_Filter) -> bool {
	if len(raw_filters) == 0 { return true }
	filters_out, ferr := make([]Compiled_Filter, len(raw_filters), lc.aa)
	if ferr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return false
	}
	for &fl, fi in raw_filters {
		cfl := &filters_out[fi]
		base_ptr := fmt.aprintf("/filters/%d", fi, allocator = lc.alloc)
		defer delete(base_ptr, lc.alloc)

		files_ptr := fmt.aprintf("%s/files", base_ptr, allocator = lc.alloc)
		fgl, frc, fok := compile_glob_list(lc, fl.files, files_ptr)
		delete(files_ptr, lc.alloc)
		if !fok { return false }
		cfl.files, cfl.files_raw = fgl, frc

		if model.was_set(m, Config_Filter, fl.set, "exclude") {
			ex_ptr := fmt.aprintf("%s/exclude", base_ptr, allocator = lc.alloc)
			egl, erc, eok := compile_glob_list(lc, fl.exclude, ex_ptr)
			delete(ex_ptr, lc.alloc)
			if !eok { return false }
			cfl.exclude, cfl.exclude_raw = egl, erc
		}
		res_sc, sok := validate_schema_path_field(lc, base_ptr, fl.schema)
		if !sok { return false }
		cfl.schema_path, cfl.schema_raw = res_sc, fl.schema

		if model.was_set(m, Config_Filter, fl.set, "schema_ref") {
			res_ref, rok := validate_schema_ref_field(lc, base_ptr, fl.schema_ref)
			if !rok { return false }
			cfl.has_schema_ref, cfl.schema_ref = true, res_ref
		}
		if model.was_set(m, Config_Filter, fl.set, "schema_draft") { cfl.has_schema_draft, cfl.schema_draft = true, schema.Draft(fl.schema_draft) }
		if model.was_set(m, Config_Filter, fl.set, "format_assert") { cfl.has_format_assert, cfl.format_assert = true, fl.format_assert }
		if model.was_set(m, Config_Filter, fl.set, "lang") { cfl.lang = fl.lang }
		if model.was_set(m, Config_Filter, fl.set, "from") {
			sp, fr, ok_fmt := validate_format_field(lc, base_ptr, "from", fl.from)
			if !ok_fmt { return false }
			cfl.has_from, cfl.from_name, cfl.from_spec, cfl.from_framing = true, fl.from, sp, fr
		}
		if model.was_set(m, Config_Filter, fl.set, "infer") { cfl.has_infer, cfl.infer = true, fl.infer }
		if model.was_set(m, Config_Filter, fl.set, "no_header") { cfl.has_no_header, cfl.no_header = true, fl.no_header }
		if model.was_set(m, Config_Filter, fl.set, "slurp") { cfl.has_slurp, cfl.slurp = true, fl.slurp }
		if model.was_set(m, Config_Filter, fl.set, "raw_input") { cfl.has_raw_input, cfl.raw_input = true, fl.raw_input }
		if model.was_set(m, Config_Filter, fl.set, "null_input") { cfl.has_null_input, cfl.null_input = true, fl.null_input }
	}
	out^ = filters_out
	return true
}
