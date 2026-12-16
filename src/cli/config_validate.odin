package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"

// Project configuration loading, validation, and diagnostics.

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
		return ci_clean_path(target, alloc)
	}
	return ci_resolve_abs_clean(target, alloc)
}

@(private = "file", optimization_mode = "favor_size")
is_remote_schema_uri :: proc(s: string) -> bool {
	if strings.contains(s, "://") { return true }
	return len(s) >= len("schemastore:") && strings.equal_fold(s[:len("schemastore:")], "schemastore:")
}

@(private = "file", optimization_mode = "favor_size")
validate_glob_pattern :: proc(pat: string) -> string {
	if pat == "" {
		return "glob pattern must not be empty"
	}
	if strings.index_byte(pat, 0) >= 0 {
		return "glob pattern must not contain NUL bytes"
	}
	p := pat[1:] if strings.has_prefix(pat, "!") else pat
	for i := 0; i < len(p); {
		if p[i] == '\\' && i + 1 < len(p) {
			i += 2
			continue
		}
		if p[i] == '[' {
			n := class_end(p[i:])
			if n == 0 {
				return "unclosed character class '[' in glob pattern"
			}
			i += n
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
doc_node_at_ptr :: proc(doc: ^tape.Document, ptr: string, alloc: runtime.Allocator) -> (idx: tape.Node_Index, exact: bool) {
	if doc == nil || len(doc.nodes) == 0 { return 0, false }
	if ptr == "" || ptr == "/" { return tape.ROOT, true }
	parsed, perr := tape.pointer_split(ptr, alloc)
	if perr != .None { return tape.ROOT, false }
	defer tape.pointer_destroy(parsed, alloc)
	r := tape.Reader{doc = doc}
	cur := tape.Node_Index(tape.ROOT)
	for seg in parsed.tokens {
		switch doc.nodes[cur].kind {
		case .Object:
			next, p := tape.member(r, cur, seg)
			if p != .Found { return cur, false }
			cur = next
		case .Array:
			idx_n, _, ok := tape.array_index(seg)
			if !ok { return cur, false }
			next, p := tape.element(r, cur, idx_n)
			if p != .Found { return cur, false }
			cur = next
		case .Null, .False, .True, .Number, .String, .Plain, .Bytes, .End:
			return cur, false
		}
	}
	return cur, true
}

@(private, optimization_mode = "favor_size")
print_config_error_at :: proc(lc: ^Config_Load_Ctx, ptr, msg: string) {
	off := u64(0)
	if lc.doc != nil && len(lc.doc.nodes) > 0 {
		idx, _ := doc_node_at_ptr(lc.doc, ptr, lc.alloc)
		off = lc.doc.nodes[idx].lo
	}
	print_located_error(lc.stderr_w, "stury: config error", lc.path, lc.raw, off, msg)
}

@(private, optimization_mode = "favor_size")
print_config_error_field :: proc(lc: ^Config_Load_Ctx, base_ptr, field, format: string, args: ..any) {
	ptr := fmt.aprintf("%s/%s", base_ptr, field, allocator = lc.alloc)
	defer delete(ptr, lc.alloc)
	if len(args) == 0 {
		print_config_error_at(lc, ptr, format)
		return
	}
	msg := fmt.aprintf(format, ..args, allocator = lc.alloc)
	defer delete(msg, lc.alloc)
	print_config_error_at(lc, ptr, msg)
}

// ---- Semantic field validators

@(private, optimization_mode = "favor_size")
validate_char_field :: proc(lc: ^Config_Load_Ctx, base_ptr, field, val: string) -> (u8, bool) {
	b, ok := parse_char_arg(val)
	if !ok {
		print_config_error_field(lc, base_ptr, field, "%s must be a single ASCII byte (or \\t, \\r, \\n)", field)
		return 0, false
	}
	return b, true
}

@(private, optimization_mode = "favor_size")
validate_local_file_path :: proc(lc: ^Config_Load_Ctx, base_ptr, field, raw: string, must_exist: bool) -> (string, bool) {
	if raw == "" || strings.index_byte(raw, 0) >= 0 {
		if raw == "" {
			print_config_error_field(lc, base_ptr, field, "%s path must be a non-empty local file path", field)
		} else {
			print_config_error_field(lc, base_ptr, field, "%s path must not contain NUL bytes", field)
		}
		return "", false
	}
	if is_remote_schema_uri(raw) {
		if must_exist {
			print_config_error_field(lc, base_ptr, field, "remote/catalog schemas are not enabled; point schema to a local file path")
		} else {
			print_config_error_field(lc, base_ptr, field, "%s must be a local file path, not a URI", field)
		}
		return "", false
	}
	res, rerr := resolve_config_rel_path(lc.root_dir, raw, lc.aa, lc.skip_fs)
	if rerr != nil { return "", cfg_oom(lc.stderr_w) }
	if !lc.skip_fs {
		if must_exist && (!os.exists(res) || os.is_dir(res)) {
			print_config_error_field(lc, base_ptr, field, "%s file %q not found (resolved to %s)", field, raw, res)
			return "", false
		}
		if !must_exist && os.is_dir(res) {
			print_config_error_field(lc, base_ptr, field, "%s %q resolves to a directory (%s)", field, raw, res)
			return "", false
		}
	}
	return res, true
}

@(private, optimization_mode = "favor_size")
validate_schema_ref_field :: proc(lc: ^Config_Load_Ctx, base_ptr, raw_ref: string) -> (string, bool) {
	if raw_ref == "" || strings.index_byte(raw_ref, 0) >= 0 {
		print_config_error_field(lc, base_ptr, "schema_ref", "schema_ref must be a non-empty directory path")
		return "", false
	}
	res_ref, rferr := resolve_config_rel_path(lc.root_dir, raw_ref, lc.aa, lc.skip_fs)
	if rferr != nil { return "", cfg_oom(lc.stderr_w) }
	if !lc.skip_fs && !os.is_dir(res_ref) {
		print_config_error_field(lc, base_ptr, "schema_ref", "schema_ref %q is not a directory (resolved to %s)", raw_ref, res_ref)
		return "", false
	}
	return res_ref, true
}

@(private, optimization_mode = "favor_size")
validate_format_field :: proc(lc: ^Config_Load_Ctx, base_ptr, field, raw_fmt: string) -> (engine.Spec, engine.Framing, bool) {
	if raw_fmt == "" {
		print_config_error_field(lc, base_ptr, field, "%s must not be empty", field)
		return nil, .Single, false
	}
	sp, fr, ok := parse_format(raw_fmt)
	if !ok {
		if sug := suggest_format(raw_fmt, false); sug != "" {
			print_config_error_field(lc, base_ptr, field, "unknown format %q; did you mean %q?", raw_fmt, sug)
		} else {
			print_config_error_field(lc, base_ptr, field, "unknown format %q", raw_fmt)
		}
		return nil, .Single, false
	}
	return sp, fr, true
}

@(private, optimization_mode = "favor_size")
validate_redact_list :: proc(lc: ^Config_Load_Ctx, base_ptr: string, ptrs: []string) -> bool {
	for rp, ri in ptrs {
		verr: string
		switch check_rfc6901_ptr(rp) {
		case .Ok:            continue
		case .Missing_Slash: verr = "redact pointer must be an RFC 6901 JSON Pointer starting with '/'"
		case .Bad_Escape:    verr = "malformed RFC 6901 '~' escape in redact pointer"
		}
		ptr := fmt.aprintf("%s/redact/%d", base_ptr, ri, allocator = lc.alloc)
		print_config_error_at(lc, ptr, verr)
		delete(ptr, lc.alloc)
		return false
	}
	return true
}

@(private, optimization_mode = "favor_size")
validate_layout_combo :: proc(lc: ^Config_Load_Ctx, base_ptr, scope_label: string, has_indent, has_tab, tab, has_compact, compact: bool) -> bool {
	if has_tab && tab && has_indent {
		print_config_error_field(lc, base_ptr, "tab", "tab and indent cannot both be set in %s", scope_label)
		return false
	}
	if has_compact && compact && (has_indent || (has_tab && tab)) {
		print_config_error_field(lc, base_ptr, "compact", "compact cannot be combined with indent or tab in %s", scope_label)
		return false
	}
	return true
}

@(private, optimization_mode = "favor_size")
compile_glob_list :: proc(lc: ^Config_Load_Ctx, patterns: []string, base_ptr, field: string) -> (globs: []Glob, ok: bool) {
	if len(patterns) == 0 { return nil, true }
	gl, gerr := make([]Glob, len(patterns), lc.aa)
	if gerr != nil { return nil, cfg_oom(lc.stderr_w) }
	for p, i in patterns {
		if verr := validate_glob_pattern(p); verr != "" {
			ptr := fmt.aprintf("%s/%s/%d", base_ptr, field, i, allocator = lc.alloc)
			print_config_error_at(lc, ptr, verr)
			delete(ptr, lc.alloc)
			return nil, false
		}
		gl[i] = glob_of(p)
	}
	return gl, true
}

// ---- Model diagnostics

@(private = "file", optimization_mode = "favor_size")
struct_config_keys :: proc($T: typeid) -> []string {
	names := reflect.struct_field_names(T)
	if len(names) > 0 && names[len(names) - 1] == "set" {
		return names[:len(names) - 1]
	}
	return names
}

@(private = "file", optimization_mode = "favor_size")
valid_keys_for_parent :: proc(parent_ptr: string) -> []string {
	switch parent_ptr {
	case "", "/":    return struct_config_keys(Config_File)
	case "/defaults": return struct_config_keys(Config_Defaults)
	case "/files":    return struct_config_keys(Config_Files)
	case "/check":    return struct_config_keys(Config_Check)
	case "/fmt":      return struct_config_keys(Config_Fmt)
	}
	if strings.has_prefix(parent_ptr, "/rules/") { return struct_config_keys(Config_Rule) }
	if strings.has_prefix(parent_ptr, "/filters/") { return struct_config_keys(Config_Filter) }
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
				if nidx, exact := doc_node_at_ptr(doc, ptr, alloc); exact {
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
			em, _ := model.entry_message(e, alloc)
			msg = fmt.aprintf("invalid configuration at %s: %s", ptr, em, allocator = alloc)
			delete(em, alloc)
		}
		print_located_error(stderr_w, "stury: config error", path, raw, off, msg)
		delete(msg, alloc)
	}
}
