package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"

// Project configuration loading, validation, and diagnostics.

@(private = "file", rodata)
ROOT_KEYS := [?]string{"version", "defaults", "files", "check", "fmt", "rules", "filters"}

@(private = "file", rodata)
DEFAULTS_KEYS := [?]string{
	"dups", "yaml_schema", "xml_arrays", "unread_entities", "non_finite",
	"infer", "delimiter", "comment", "no_header", "ragged", "lazy_quotes",
	"encoding", "encoding_lossy",
	"color", "lib_dirs", "threads", "max_depth", "max_memory", "max_steps",
	"max_nodes", "expansion_limit",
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
	"dups", "yaml_schema", "xml_arrays", "unread_entities", "non_finite",
	"infer", "delimiter", "comment", "no_header", "ragged", "lazy_quotes",
	"encoding", "encoding_lossy",
	"redact", "skip_bad",
	"indent", "tab", "compact", "sort_keys", "ascii",
	"out_delimiter", "out_comment", "out_no_header", "crlf", "grow_header",
	"sheet", "all_sheets", "header_row", "table", "range", "defined_name",
	"skip_hidden_sheets", "skip_hidden_rows", "skip_hidden_cols", "fill_merged",
}

@(private = "file", rodata)
FILTER_KEYS := [?]string{
	"files", "exclude", "schema", "schema_ref", "schema_draft", "format_assert",
	"lang", "from", "infer", "no_header", "slurp", "raw_input", "null_input",
}

@(private)
Config_Load_Ctx :: struct {
	path:     string,
	root_dir: string,
	raw:      []u8,
	doc:      ^tape.Document,
	stderr_w: io.Writer,
	aa:       runtime.Allocator,
	alloc:    runtime.Allocator,
	skip_fs:  bool,
}

@(private = "file", optimization_mode = "favor_size")
cfg_did_you_mean_format :: proc(raw: string, alloc: runtime.Allocator) -> string {
	_ = alloc
	return suggest_format(raw, false)
}

@(private, optimization_mode = "favor_size")
resolve_config_rel_path :: proc(root_dir, raw: string, alloc: runtime.Allocator, skip_fs := false) -> (string, runtime.Allocator_Error) {
	if raw == "" { return "", nil }
	target := raw
	joined: string
	if !filepath.is_abs(raw) {
		jerr: runtime.Allocator_Error
		joined, jerr = filepath.join({root_dir, raw}, alloc)
		if jerr != nil { return "", jerr }
		target = joined
	}
	defer if joined != "" { delete(joined, alloc) }
	if skip_fs {
		cleaned, cerr := filepath.clean(target, alloc)
		if cerr != nil { return ci_clean_slashes(target, alloc) }
		defer delete(cleaned, alloc)
		return ci_clean_slashes(cleaned, alloc)
	}
	return ci_resolve_abs_clean(target, alloc)
}

@(private, optimization_mode = "favor_size")
is_remote_schema_uri :: proc(s: string) -> bool {
	if strings.contains(s, "://") { return true }
	return len(s) >= len("schemastore:") && strings.equal_fold(s[:len("schemastore:")], "schemastore:")
}

@(private = "file", optimization_mode = "favor_size")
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

@(private)
Rfc6901_Ptr_Status :: enum u8 { Ok, Missing_Slash, Bad_Escape }

@(private, optimization_mode = "favor_size")
check_rfc6901_ptr :: proc "contextless" (ptr: string) -> Rfc6901_Ptr_Status {
	if ptr == "" || ptr[0] != '/' {
		return .Missing_Slash
	}
	for i := 1; i < len(ptr); i += 1 {
		if ptr[i] == '~' {
			if i + 1 >= len(ptr) || (ptr[i + 1] != '0' && ptr[i + 1] != '1') {
				return .Bad_Escape
			}
			i += 1
		}
	}
	return .Ok
}

@(private = "file", optimization_mode = "favor_size")
validate_rfc6901_ptr :: proc(ptr: string) -> string {
	switch check_rfc6901_ptr(ptr) {
	case .Ok:            return ""
	case .Missing_Slash: return "redact pointer must be an RFC 6901 JSON Pointer starting with '/'"
	case .Bad_Escape:    return "malformed RFC 6901 '~' escape in redact pointer"
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
print_config_error_at :: proc(lc: ^Config_Load_Ctx, ptr, msg: string) {
	off := u64(0)
	if lc.doc != nil && len(lc.doc.nodes) > 0 {
		idx, _ := doc_node_at_ptr(lc.doc, ptr)
		off = lc.doc.nodes[idx].lo
	}
	print_located_error(lc.stderr_w, "stury: config error", lc.path, lc.raw, off, msg)
}

@(private, optimization_mode = "favor_size")
print_config_error_field :: proc(lc: ^Config_Load_Ctx, base_ptr, field, msg: string) {
	ptr := fmt.aprintf("%s/%s", base_ptr, field, allocator = lc.alloc)
	defer delete(ptr, lc.alloc)
	print_config_error_at(lc, ptr, msg)
}

// ---- Semantic field validators

@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
validate_schema_path_field :: proc(lc: ^Config_Load_Ctx, base_ptr, raw_schema: string) -> (string, bool) {
	if is_remote_schema_uri(raw_schema) {
		print_config_error_field(lc, base_ptr, "schema", "remote/catalog schemas are not enabled; point schema to a local file path")
		return "", false
	}
	if strings.index_byte(raw_schema, 0) >= 0 {
		print_config_error_field(lc, base_ptr, "schema", "schema path must not contain NUL bytes")
		return "", false
	}
	res_sc, scerr := resolve_config_rel_path(lc.root_dir, raw_schema, lc.aa, lc.skip_fs)
	if scerr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return "", false
	}
	if !lc.skip_fs && (!os.exists(res_sc) || os.is_dir(res_sc)) {
		msg := fmt.aprintf("schema file %q not found (resolved to %s)", raw_schema, res_sc, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, "schema", msg)
		delete(msg, lc.alloc)
		return "", false
	}
	return res_sc, true
}

@(private, optimization_mode = "favor_size")
validate_schema_ref_field :: proc(lc: ^Config_Load_Ctx, base_ptr, raw_ref: string) -> (string, bool) {
	if raw_ref == "" || strings.index_byte(raw_ref, 0) >= 0 {
		print_config_error_field(lc, base_ptr, "schema_ref", "schema_ref must be a non-empty directory path")
		return "", false
	}
	res_ref, rferr := resolve_config_rel_path(lc.root_dir, raw_ref, lc.aa, lc.skip_fs)
	if rferr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return "", false
	}
	if !lc.skip_fs && !os.is_dir(res_ref) {
		msg := fmt.aprintf("schema_ref %q is not a directory (resolved to %s)", raw_ref, res_ref, allocator = lc.alloc)
		print_config_error_field(lc, base_ptr, "schema_ref", msg)
		delete(msg, lc.alloc)
		return "", false
	}
	return res_ref, true
}

@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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

// ---- Model diagnostics

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
enum_choices_for_ptr :: proc(ptr: string) -> []string {
	last := ptr[strings.last_index_byte(ptr, '/') + 1:]
	switch last {
	case "dups":         return DUPS_CHOICES[:]
	case "yaml_schema":  return YAML_SCHEMA_CHOICES[:]
	case "xml_arrays":   return XML_ARRAYS_CHOICES[:]
	case "color":        return COLOR_CHOICES[:]
	case "schema_draft": return SCHEMA_DRAFT_CHOICES[:]
	case "encoding":     return ENCODING_CHOICES[:]
	case "lang":         return FILTER_LANG_CHOICES[:]
	case "report":
		return FMT_REPORT_CHOICES[:] if strings.has_prefix(ptr, "/fmt/") else REPORT_CHOICES[:len(Config_Check_Report)]
	}
	return nil
}

@(private, optimization_mode = "favor_size")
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
				if key == "merge_keys" {
					hint := "; use format = \"yaml:merge\" in this rule instead"
					if strings.has_prefix(ptr, "/defaults/") { hint = "; in defaults use a [[rules]] format = \"yaml:merge\" entry instead" }
					msg2 := fmt.aprintf("%s%s", msg, hint, allocator = alloc)
					delete(msg, alloc)
					msg = msg2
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
