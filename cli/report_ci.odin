package cli

import "base:runtime"
import "core:crypto/sha2"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// ---- CI-Native Reporting (`--report json|sarif|github|gitlab|junit`) ----

SARIF_SCHEMA_URI :: "https://json.schemastore.org/sarif-2.1.0.json"
SARIF_VERSION :: "2.1.0"
STURY_INFO_URI :: "https://github.com/filip-41/stury"
@(private = "file")
JSON_REPORT_VERSION :: 1

CI_Level :: enum u8 {
	Error,
	Warning,
	Note,
}

@(private = "file", rodata)
CI_LEVEL_NAMES := [CI_Level]string{
	.Error   = "error",
	.Warning = "warning",
	.Note    = "note",
}

@(private = "file", rodata)
CI_GITHUB_CMDS := [CI_Level]string{
	.Error   = "::error",
	.Warning = "::warning",
	.Note    = "::notice",
}

@(private = "file", rodata)
CI_GITLAB_SEVERITIES := [CI_Level]string{
	.Error   = "major",
	.Warning = "minor",
	.Note    = "info",
}

CI_Finding :: struct {
	code:          string, // stable diagnostic code (e.g. "schema.type", "parse.leading_zero", "fmt.unformatted")
	problem_code:  string, // RFC 9457 error code (e.g. model.error_code / filter_error_code)
	rule_name:     string, // human-readable short description for SARIF driver.rules[]
	level:         CI_Level,
	file:          string, // normalized forward-slash path ("" for stdin / inline filter)
	line:          int,    // 1-based; 0 when unknown
	col:           int,    // 1-based; 0 when unknown
	pointer:             string, // RFC 6901 JSON Pointer (or filter path)
	problem_pointer:     string, // RFC 9457 Problem Details pointer (e.g. synthesized missing member `/name`)
	has_problem_pointer: bool,   // when true, `emit_problem_object` emits `problem_pointer` instead of `pointer`
	schema_path:         string, // schema keyword location (e.g. "/properties/id/minimum")
	detail_key:    string, // line- and redact-independent discriminator for fingerprinting
	message:       string, // full display message (may include " at <pointer>")
	raw_message:   string, // raw message without " at <pointer>" (for RFC 9457 Problem Details)
	suggestion:    string, // optional ("did you mean" for check --filter)
	snippet:       string, // optional formatted source snippet (excluded from baseline fingerprint)
	fingerprint:   string, // line-independent 64-char lowercase SHA-256 hex digest
	record_id:     i64,    // 1-based record number in framed streams (0 for single-doc/file-level)
	exit_code:     int,    // EXIT_FALSY (1) for validation/diff/fmt findings, EXIT_RUNTIME (5) for parse/runtime errors
	baselined:     bool,   // suppressed by `--baseline`
	truncated_out: bool,   // hidden by `--max-errors` after baseline suppression
}

CI_Report :: struct {
	suite_name:      string,
	base_dir:        string, // optional root prefix stripped during path normalization
	targets:         [dynamic]string,
	target_idx:      map[string]int,
	findings:        [dynamic]CI_Finding,
	baselined_count: int,
	keep_snippets:   bool,
	arena:           mem.Dynamic_Arena,
	arena_ready:     bool,
	oom:             bool,
	alloc:           runtime.Allocator,
}

@(private)
is_ci_report :: proc "contextless" (r: Report_Kind) -> bool {
	return r == .Json || r == .Sarif || r == .Github || r == .Gitlab || r == .Junit
}

ci_report_init :: proc(r: ^CI_Report, alloc: runtime.Allocator, suite_name := "stury", base_dir := "") {
	r^ = {suite_name = suite_name, alloc = alloc}
	r.targets.allocator = alloc
	r.target_idx.allocator = alloc
	r.findings.allocator = alloc
	if base_dir != "" {
		norm_bd, berr := ci_clean_slashes(base_dir, alloc)
		if berr != nil {
			r.oom = true
		} else {
			trimmed := ci_trim_trailing_slash(norm_bd)
			if len(trimmed) == len(norm_bd) {
				r.base_dir = norm_bd
			} else {
				cloned, cerr := strings.clone(trimmed, alloc)
				delete(norm_bd, alloc)
				if cerr != nil {
					r.oom = true
				} else {
					r.base_dir = cloned
				}
			}
		}
	}
}

ci_report_destroy :: proc(r: ^CI_Report) {
	if r == nil { return }
	delete(r.base_dir, r.alloc)
	delete(r.targets)
	delete(r.target_idx)
	delete(r.findings)
	if r.arena_ready {
		mem.dynamic_arena_destroy(&r.arena)
	}
	r^ = {}
}

@(private)
ci_report_reset :: proc(r: ^CI_Report) {
	if r == nil { return }
	clear(&r.targets)
	clear(&r.target_idx)
	clear(&r.findings)
	r.baselined_count = 0
	if r.arena_ready {
		mem.dynamic_arena_reset(&r.arena)
	}
	r.oom = false
}

@(private = "file")
ci_report_arena :: proc(r: ^CI_Report) -> runtime.Allocator {
	if !r.arena_ready {
		mem.dynamic_arena_init(&r.arena, r.alloc, r.alloc, block_size = 4096)
		r.arena_ready = true
	}
	return mem.dynamic_arena_allocator(&r.arena)
}

@(private = "file")
ci_clone_opt :: proc(s: string, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if s == "" { return "", nil }
	return strings.clone(s, alloc)
}

@(private = "file")
ci_trim_trailing_slash :: proc "contextless" (s: string) -> string {
	n := len(s)
	for n > 1 && s[n - 1] == '/' {
		if n == 3 && s[1] == ':' { break } // preserve Windows root `C:/`
		n -= 1
	}
	return s[:n]
}

@(private)
ci_clean_slashes :: proc(raw: string, dst_alloc: runtime.Allocator, scratch_alloc := runtime.Allocator{}) -> (string, runtime.Allocator_Error) {
	if raw == "" { return "", nil }
	salloc := scratch_alloc if scratch_alloc.procedure != nil else dst_alloc
	buf, err := make([]u8, len(raw), salloc)
	if err != nil { return "", err }
	out_len := 0
	for i := 0; i < len(raw); i += 1 {
		c := '/' if raw[i] == '\\' else raw[i]
		if c == '/' && out_len > 0 && buf[out_len - 1] == '/' {
			continue
		}
		buf[out_len] = c
		out_len += 1
	}
	// Collapse `/./` and leading `./` segments in place.
	s := buf[:out_len]
	w := 0
	i := 0
	for i < len(s) {
		if s[i] == '.' && (w == 0 || buf[w - 1] == '/') {
			if i + 1 < len(s) && s[i + 1] == '/' {
				i += 2
				continue
			}
			if i + 1 == len(s) && w > 1 {
				w -= 1 // drop trailing `/.`
				break
			}
		}
		buf[w] = s[i]
		w += 1
		i += 1
	}
	if salloc == dst_alloc && w == len(raw) {
		return string(buf[:w]), nil
	}
	shrunk, serr := strings.clone(string(buf[:w]), dst_alloc)
	delete(buf, salloc)
	return shrunk, serr
}

@(private = "file")
ci_ascii_lower :: proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if (c >= 'A' && c <= 'Z') else c
}

@(private = "file")
ci_split_abs_root :: proc "contextless" (p: string) -> (drive: u8, rest: string, is_abs: bool) {
	if len(p) >= 1 && p[0] == '/' {
		return 0, p[1:], true
	}
	if len(p) >= 2 && ((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= 'a' && p[0] <= 'z')) && p[1] == ':' {
		if len(p) == 2 { return ci_ascii_lower(p[0]), "", true }
		if p[2] == '/' { return ci_ascii_lower(p[0]), p[3:], true }
	}
	return 0, p, false
}

@(private = "file")
ci_next_seg :: proc "contextless" (s: string, pos: ^int) -> (seg: string, ok: bool) {
	i := pos^
	for i < len(s) && s[i] == '/' { i += 1 }
	if i >= len(s) { pos^ = i; return "", false }
	start := i
	for i < len(s) && s[i] != '/' { i += 1 }
	pos^ = i
	return s[start:i], true
}

// Computes the clean forward-slash relative path from clean absolute `abs_base` to clean absolute `abs_target`.
// Allocates strictly one result string on `dst_alloc` (zero scratch allocations).
@(private)
ci_rel_path :: proc(abs_base, abs_target: string, dst_alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	b_clean := ci_trim_trailing_slash(abs_base)
	t_clean := ci_trim_trailing_slash(abs_target)
	bd, brest, b_abs := ci_split_abs_root(b_clean)
	td, trest, t_abs := ci_split_abs_root(t_clean)
	if !b_abs || !t_abs || bd != td {
		return strings.clone(t_clean, dst_alloc)
	}

	bi, ti := 0, 0
	for {
		b_save, t_save := bi, ti
		bs, bok := ci_next_seg(brest, &bi)
		ts, tok := ci_next_seg(trest, &ti)
		same := false
		if bok && tok {
			when ODIN_OS == .Windows {
				same = strings.equal_fold(bs, ts)
			} else {
				same = bs == ts
			}
		}
		if !same {
			bi, ti = b_save, t_save
			break
		}
	}

	up_count := 0
	for {
		_, bok := ci_next_seg(brest, &bi)
		if !bok { break }
		up_count += 1
	}
	for ti < len(trest) && trest[ti] == '/' { ti += 1 }
	trem := trest[ti:]

	if up_count == 0 && trem == "" {
		return strings.clone(".", dst_alloc)
	}
	out_len := 0
	if up_count > 0 {
		out_len = up_count * 3 - 1 // `..` separated by `/`
		if trem != "" { out_len += 1 + len(trem) }
	} else {
		out_len = len(trem)
	}
	buf, err := make([]u8, out_len, dst_alloc)
	if err != nil { return "", err }
	w := 0
	for u in 0 ..< up_count {
		if u > 0 { buf[w] = '/'; w += 1 }
		buf[w] = '.'; buf[w + 1] = '.'; w += 2
	}
	if trem != "" {
		if up_count > 0 { buf[w] = '/'; w += 1 }
		copy(buf[w:], trem)
		w += len(trem)
	}
	return string(buf[:w]), nil
}

@(private)
ci_resolve_abs_clean :: proc(raw: string, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if abs, aerr := os.get_absolute_path(raw, alloc); aerr == nil && abs != "" {
		defer delete(abs, alloc)
		return ci_clean_slashes(abs, alloc)
	}
	if filepath.is_abs(raw) {
		cleaned, cerr := filepath.clean(raw, alloc)
		if cerr != nil { return ci_clean_slashes(raw, alloc) }
		defer delete(cleaned, alloc)
		return ci_clean_slashes(cleaned, alloc)
	}
	cwd, cwerr := os.get_working_directory(alloc)
	if cwerr != nil { return ci_clean_slashes(raw, alloc) }
	defer delete(cwd, alloc)
	cwd_real := cwd
	cwd_real_owned := false
	if rabs, rerr := os.get_absolute_path(cwd, alloc); rerr == nil && rabs != "" {
		cwd_real = rabs
		cwd_real_owned = true
	}
	defer if cwd_real_owned { delete(cwd_real, alloc) }
	joined, jerr := filepath.join({cwd_real, raw}, alloc)
	if jerr != nil { return "", jerr }
	defer delete(joined, alloc)
	cleaned, cerr := filepath.clean(joined, alloc)
	if cerr != nil { return "", cerr }
	defer delete(cleaned, alloc)
	return ci_clean_slashes(cleaned, alloc)
}

// Normalizes file paths to forward slashes, collapses duplicate `//` and `/./` segments,
// strips leading `./`, computes a root-relative path when `base_dir` is set, and returns `""` for stdin/empty.
// Scratch temporaries use `scratch_alloc` (defaulting to `alloc`) so arenas never retain scratch garbage.
ci_normalize_path :: proc(
	raw: string,
	alloc: runtime.Allocator,
	base_dir := "",
	scratch_alloc := runtime.Allocator{},
) -> (string, runtime.Allocator_Error) {
	if raw == "" || raw == "-" || raw == "<stdin>" {
		return "", nil
	}
	salloc := scratch_alloc if scratch_alloc.procedure != nil else alloc
	if base_dir != "" {
		abs_raw, aerr := ci_resolve_abs_clean(raw, salloc)
		if aerr != nil { return "", aerr }
		defer delete(abs_raw, salloc)
		return ci_rel_path(base_dir, abs_raw, alloc)
	}
	return ci_clean_slashes(raw, alloc, salloc)
}

@(private = "file")
ci_path_needs_norm :: proc "contextless" (s: string, base_dir: string) -> bool {
	if base_dir != "" { return true }
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '\\' { return true }
		if c == '/' && i + 1 < len(s) && s[i + 1] == '/' { return true }
		if c == '.' && (i == 0 || s[i - 1] == '/') && (i + 1 == len(s) || s[i + 1] == '/') { return true }
	}
	return false
}

// Records a checked target (file, `<stdin>`, `<filter>`, etc.) in O(1) so JUnit XML emits passing `<testcase>` entries.
ci_report_add_target :: proc(r: ^CI_Report, raw: string, fallback := "<stdin>", pre_normalized := false) -> bool {
	if r == nil || r.oom { return false }
	if !pre_normalized && (raw == "" || raw == "-" || raw == "<stdin>") {
		if fallback in r.target_idx { return true }
		if rerr := reserve(&r.target_idx, len(r.target_idx) + 1); rerr != nil { r.oom = true; return false }
		aa := ci_report_arena(r)
		lbl, err := ci_clone_opt(fallback, aa)
		if err != nil { r.oom = true; return false }
		idx := len(r.targets)
		if _, aerr := append(&r.targets, lbl); aerr != nil { r.oom = true; return false }
		r.target_idx[lbl] = idx
		return true
	}
	if pre_normalized {
		lbl_src := raw if raw != "" else fallback
		if lbl_src in r.target_idx { return true }
		if rerr := reserve(&r.target_idx, len(r.target_idx) + 1); rerr != nil { r.oom = true; return false }
		aa := ci_report_arena(r)
		lbl, cerr := ci_clone_opt(lbl_src, aa)
		if cerr != nil { r.oom = true; return false }
		idx := len(r.targets)
		if _, aerr := append(&r.targets, lbl); aerr != nil { r.oom = true; return false }
		r.target_idx[lbl] = idx
		return true
	}
	// Fast O(1) hit without arena allocation when path is already clean.
	if !ci_path_needs_norm(raw, r.base_dir) && raw in r.target_idx {
		return true
	}
	norm, nerr := ci_normalize_path(raw, r.alloc, r.base_dir, r.alloc)
	if nerr != nil { r.oom = true; return false }
	defer delete(norm, r.alloc)
	lbl_src := norm if norm != "" else fallback
	if lbl_src in r.target_idx { return true }
	if rerr := reserve(&r.target_idx, len(r.target_idx) + 1); rerr != nil { r.oom = true; return false }
	aa := ci_report_arena(r)
	lbl, cerr := ci_clone_opt(lbl_src, aa)
	if cerr != nil { r.oom = true; return false }
	idx := len(r.targets)
	if _, aerr := append(&r.targets, lbl); aerr != nil { r.oom = true; return false }
	r.target_idx[lbl] = idx
	return true
}

// Computes a deterministic, line-, column-, and redaction-independent 64-hex SHA-256 fingerprint over
// `(code, file, pointer, schema_path, detail_key)`.
ci_compute_fingerprint :: proc(f: CI_Finding, buf: ^[64]u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sep := [1]u8{0}
	sha2.update(&ctx, transmute([]u8)f.code)
	sha2.update(&ctx, sep[:])
	sha2.update(&ctx, transmute([]u8)f.file)
	sha2.update(&ctx, sep[:])
	sha2.update(&ctx, transmute([]u8)f.pointer)
	sha2.update(&ctx, sep[:])
	sha2.update(&ctx, transmute([]u8)f.schema_path)
	sha2.update(&ctx, sep[:])
	detail := f.detail_key if f.detail_key != "" else f.message
	sha2.update(&ctx, transmute([]u8)detail)
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	for b, i in digest {
		buf[i * 2] = hex[b >> 4]
		buf[i * 2 + 1] = hex[b & 0x0f]
	}
	return string(buf[:])
}

ci_report_push :: proc(r: ^CI_Report, f: CI_Finding, pre_normalized := false) -> bool {
	if r == nil || r.oom { return false }
	aa := ci_report_arena(r)
	code, e1 := ci_clone_opt(f.code, aa)
	pcode, e1b := ci_clone_opt(f.problem_code, aa)
	rule_name, e2 := ci_clone_opt(f.rule_name, aa)
	file: string
	e3: runtime.Allocator_Error
	if pre_normalized {
		file, e3 = ci_clone_opt(f.file, aa)
	} else {
		file, e3 = ci_normalize_path(f.file, aa, r.base_dir, r.alloc)
	}
	pointer, e4 := ci_clone_opt(f.pointer, aa)
	pptr, e4b := ci_clone_opt(f.problem_pointer, aa)
	schema_path, e5 := ci_clone_opt(f.schema_path, aa)
	detail_key, e6 := ci_clone_opt(f.detail_key, aa)
	message, e7 := ci_clone_opt(f.message, aa)
	raw_msg, e7b := ci_clone_opt(f.raw_message, aa)
	suggestion, e8 := ci_clone_opt(f.suggestion, aa)
	snippet, e8b := ci_clone_opt(f.snippet, aa)
	if e1 != nil || e1b != nil || e2 != nil || e3 != nil || e4 != nil || e4b != nil || e5 != nil || e6 != nil || e7 != nil || e7b != nil || e8 != nil || e8b != nil {
		r.oom = true
		return false
	}
	stored := CI_Finding{
		code                = code,
		problem_code        = pcode if pcode != "" else code,
		rule_name           = rule_name,
		level               = f.level,
		file                = file,
		line                = f.line if f.line > 0 else 0,
		col                 = f.col if (f.line > 0 && f.col > 0) else 0,
		pointer             = pointer,
		problem_pointer     = pptr,
		has_problem_pointer = f.has_problem_pointer,
		schema_path         = schema_path,
		detail_key    = detail_key,
		message       = message,
		raw_message   = raw_msg if raw_msg != "" else message,
		suggestion    = suggestion,
		snippet       = snippet,
		record_id     = f.record_id,
		exit_code     = f.exit_code if f.exit_code != 0 else EXIT_FALSY,
		baselined     = f.baselined,
		truncated_out = f.truncated_out,
	}
	fp_buf: [64]u8
	fp_str := f.fingerprint if f.fingerprint != "" else ci_compute_fingerprint(stored, &fp_buf)
	fp_cloned, e9 := strings.clone(fp_str, aa)
	if e9 != nil {
		r.oom = true
		return false
	}
	stored.fingerprint = fp_cloned
	if _, aerr := append(&r.findings, stored); aerr != nil {
		r.oom = true
		return false
	}
	return true
}

@(private)
ci_report_merge :: proc(dst: ^CI_Report, src: ^CI_Report) -> bool {
	if dst == nil || src == nil { return true }
	if src.oom {
		dst.oom = true
		return false
	}
	same_base := src.base_dir == dst.base_dir
	for t in src.targets {
		if !ci_report_add_target(dst, t, t, pre_normalized = same_base) {
			return false
		}
	}
	for f in src.findings {
		if !ci_report_push(dst, f, pre_normalized = same_base) {
			return false
		}
	}
	return true
}

// ---- Rule Mapping & Finding Recorders ----

@(private)
ci_schema_rule :: proc(kind: model.Error_Kind, keyword: string) -> (code, rule_name: string) {
	#partial switch kind {
	case .Wrong_Kind:        return "schema.type", "Value does not match expected type"
	case .Missing_Field:     return "schema.required", "Required field is missing"
	case .Not_Allowed:       return "schema.additional_properties", "Property is not allowed"
	case .Not_A_Member:      return "schema.enum", "Value is not an allowed enum or const member"
	case .Below_Minimum:     return "schema.minimum", "Number is below minimum"
	case .Above_Maximum:     return "schema.maximum", "Number is above maximum"
	case .Not_Multiple:      return "schema.multiple_of", "Number is not a multiple"
	case .Too_Short:         return "schema.min_length", "String is too short"
	case .Too_Long:          return "schema.max_length", "String is too long"
	case .No_Match:          return "schema.pattern", "String does not match pattern"
	case .Pattern_Undecided: return "schema.pattern_limit", "Pattern evaluation exceeded step limit"
	case .Bad_Format:        return "schema.format", "String does not match required format"
	case .Too_Few:           return "schema.min_items", "Too few items"
	case .Too_Many:          return "schema.max_items", "Too many items"
	case .Not_Unique:        return "schema.unique_items", "Items must be unique"
	case .No_Arm:
		if keyword == "anyOf" {
			return "schema.any_of", "Value matches no anyOf branch"
		}
		if keyword == "oneOf" {
			return "schema.one_of", "Value matches no oneOf branch"
		}
		return "schema.union", "Value matches no union arm"
	case .Many_Arms:         return "schema.one_of_many", "Value matches more than one union arm"
	case .Duplicate_Key:     return "parse.duplicate_key", "Duplicate key"
	case .Non_Finite:        return "schema.number", "Number is not finite"
	}
	return "schema.check_failed", "Schema validation failed"
}

@(private)
ci_filter_rule :: proc "contextless" (kind: engine.Filter_Error_Kind) -> (code, problem_code, rule_name: string) {
	switch kind {
	case .Unknown_Member:      return "filter.unknown_property", "unknown_property", "Filter references unknown property"
	case .Wrong_Type:          return "filter.wrong_type", "wrong_type", "Filter operation incompatible with schema type"
	case .Index_Out_Of_Bounds: return "filter.index_out_of_bounds", "index_out_of_bounds", "Filter tuple index is out of bounds"
	}
	return "filter.error", "filter_error", "Static filter check error"
}

// Strips leading `"byte N: "` from binary parser messages so fingerprints stay offset-independent.
@(private = "file")
strip_byte_offset_prefix :: proc "contextless" (s: string) -> string {
	if len(s) < 6 || s[:5] != "byte " { return s }
	i := 5
	if s[i] < '0' || s[i] > '9' { return s }
	for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
	if i + 1 < len(s) && s[i] == ':' && s[i + 1] == ' ' {
		return s[i + 2:]
	}
	return s
}

// Builds a line- and redaction-independent detail key for a schema error (never hashes instance values).
@(private)
ci_schema_detail_key :: proc(kind: model.Error_Kind, keyword, expected: string, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	rhs := expected if expected != "" else model.error_code(kind)
	if keyword == "" {
		return strings.clone(rhs, alloc)
	}
	return strings.concatenate({keyword, ":", rhs}, alloc)
}

@(private)
ci_tape_finding_parts :: proc(
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	place_src: []u8,
	err_buf: ^[512]u8,
	note_buf: ^[1024]u8,
	id_buf: ^[96]u8,
) -> (at: u64, has_place: bool, code, rule_name, final_msg, detail_key: string) {
	psrc := place_src if len(place_src) > 0 else src
	msg_src := src if len(src) > 0 else psrc
	msg: string
	at, msg, _, has_place = tape_error_parts(msg_src, err, sp, err_buf, note_buf)

	code, rule_name = "parse.error", "Input syntax or parse error"
	if f, is_f := err.(tape.Fault); is_f {
		if f.kind == .Duplicate_Key {
			code, rule_name = "parse.duplicate_key", "Duplicate key"
		} else {
			tr := tape.fault_rule(f)
			if tr.code != "" && tr.code != "none" {
				code = fmt.bprintf(id_buf[:], "parse.%s", tr.code)
			}
			if tr.message != "" {
				rule_name = tr.message
			}
		}
	} else if _, is_ex := err.(tape.Exceeded); is_ex {
		code, rule_name = "parse.budget_exceeded", "Input exceeded configured resource budget"
	}

	final_msg = msg if msg != "" else "parse error"
	detail_key = strip_byte_offset_prefix(final_msg)
	return
}

@(private)
ci_record_empty_json :: proc(r: ^CI_Report, file: string) -> bool {
	return ci_report_push(r, {
		code       = "parse.empty_input",
		rule_name  = "No JSON text",
		level      = .Error,
		file       = file,
		line       = 1,
		col        = 1,
		detail_key = "empty_input",
		message    = "No JSON text",
		exit_code  = EXIT_RUNTIME,
	})
}

@(private)
ci_record_tape_error :: proc(
	r: ^CI_Report,
	file: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	lidx: ^tape.Line_Index = nil,
) -> bool {
	e, _ := engine.entry_of_spec(sp)
	psrc := place_src if len(place_src) > 0 else src
	err_buf: [512]u8
	note_buf: [1024]u8
	id_buf: [96]u8
	at, has_place, code, rule_name, final_msg, detail_key := ci_tape_finding_parts(err, src, sp, place_src, &err_buf, &note_buf, &id_buf)

	line, col := 0, 0
	snip_buf: [1024]u8
	snippet := ""
	if has_place && at != tape.NO_BYTE && !e.binary && len(psrc) > 0 {
		off := min(place_off + at, u64(len(psrc)))
		pl := tape.offset_place(psrc, lidx, off, 0, 1, r.alloc if lidx != nil else context.allocator)
		line, col = int(pl.line), int(pl.col)
		if r.keep_snippets {
			if s, sok := tape.error_snippet(snip_buf[:], psrc, off); sok {
				snippet = s
			}
		}
	}

	return ci_report_push(r, {
		code       = code,
		rule_name  = rule_name,
		level      = .Error,
		file       = file,
		line       = line,
		col        = col,
		detail_key = detail_key,
		message    = final_msg,
		snippet    = snippet,
		exit_code  = EXIT_RUNTIME,
	})
}

@(private)
report_tape_error :: proc(
	ci_rep: ^CI_Report,
	stderr_w: io.Writer,
	file: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	ignoring := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	lidx: ^tape.Line_Index = nil,
	max_errors := 0,
	errs_shown: ^int = nil,
) -> bool {
	if ci_rep != nil {
		if max_errors > 0 && errs_shown != nil {
			if errs_shown^ >= max_errors { return true }
			errs_shown^ += 1
		}
		return ci_record_tape_error(ci_rep, file, err, src, sp, place_src, place_off, lidx)
	}
	_ = print_tape_error(stderr_w, file, err, src, sp, ignoring = ignoring, place_src = place_src, place_off = place_off)
	return true
}

@(private)
read_input_view_ci :: proc(
	ci_rep: ^CI_Report,
	path: string,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	allow_mmap := true,
	max_memory: u64 = 0,
	is_binary := false,
	bl_filter: ^Baseline_Filter = nil,
	suppressed: ^bool = nil,
) -> (view: Input_View, ok: bool) {
	if ci_rep == nil && bl_filter == nil {
		return read_input_view(path, stdin_override, stderr_w, alloc, allow_mmap = allow_mmap, max_memory = max_memory, is_binary = is_binary)
	}
	err_sb := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&err_sb)
	v, rok := read_input_view(path, stdin_override, strings.to_writer(&err_sb), alloc, allow_mmap = allow_mmap, max_memory = max_memory, is_binary = is_binary)
	if rok { return v, true }
	captured := strings.to_string(err_sb)
	if v.data_err {
		disp := "<stdin>" if path == "-" else path
		msg := strings.trim_space(captured)
		if strings.has_prefix(msg, "stury: error: ") {
			msg = msg[len("stury: error: "):]
		}
		if msg == "" { msg = "input read or decompression error" }
		if bl_filter != nil {
			norm, nerr := ci_normalize_path(disp, alloc, bl_filter.base_dir)
			if nerr == nil {
				defer delete(norm, alloc)
				fp_buf: [64]u8
				fp := ci_compute_fingerprint({code = "io.read_error", file = norm, detail_key = msg, message = msg}, &fp_buf)
				if baseline_filter_take(bl_filter, fp) {
					if suppressed != nil { suppressed^ = true }
					return v, false
				}
			}
			if len(captured) > 0 && stderr_w.procedure != nil {
				_, _ = io.write_string(stderr_w, captured)
			}
		} else {
			_ = ci_report_push(ci_rep, {
				code       = "io.read_error",
				rule_name  = "Input read or decompression error",
				level      = .Error,
				file       = disp,
				detail_key = msg,
				message    = msg,
				exit_code  = EXIT_RUNTIME,
			})
		}
	} else if len(captured) > 0 && stderr_w.procedure != nil {
		_, _ = io.write_string(stderr_w, captured)
	}
	return v, false
}

@(private)
ci_record_schema_errors :: proc(
	r: ^CI_Report,
	file: string,
	entries: []engine.Check_Error,
	psrc: []u8,
	place_off: u64,
	is_binary: bool,
	redact_paths: []string,
	alloc: runtime.Allocator,
	lidx: ^tape.Line_Index = nil,
	record_id: i64 = 0,
) -> bool {
	if len(entries) == 0 { return true }
	me, owned_ptrs, me_ok := make_problem_entries(entries, alloc)
	if !me_ok {
		r.oom = true
		return false
	}
	defer free_problem_entries(me, owned_ptrs, alloc)

	local_lidx: tape.Line_Index
	use_lidx := lidx
	if use_lidx == nil {
		local_lidx = tape.Line_Index{allocator = alloc}
		use_lidx = &local_lidx
	}
	defer if lidx == nil { tape.destroy_line_index(&local_lidx) }

	snip_buf: [1024]u8
	for e, idx in me {
		line, col := 0, 0
		keyword, schema_path, expected := "", "", ""
		snippet := ""
		inst_loc := e.pointer
		if idx < len(entries) {
			ce := entries[idx]
			keyword = ce.keyword
			schema_path = ce.keyword_location
			expected = ce.expected
			inst_loc = ce.instance_location if ce.instance_location != "" else "/"
			if !is_binary && len(psrc) > 0 {
				off := min(place_off + ce.at, u64(len(psrc)))
				pl := tape.offset_place(psrc, use_lidx, off, 0, 1, alloc)
				line, col = int(pl.line), int(pl.col)
				if r.keep_snippets {
					if s, sok := tape.error_snippet(snip_buf[:], psrc, off); sok {
						snippet = s
					}
				}
			}
		}
		base_msg := resolve_schema_error_msg(e, entries, idx, redact_paths, alloc)
		full_msg := base_msg
		full_owned := false
		if inst_loc != "" {
			full_msg = fmt.aprintf("%s at %s", base_msg, inst_loc, allocator = alloc)
			full_owned = true
		}
		detail_key, dk_err := ci_schema_detail_key(e.kind, keyword, expected, alloc)
		if dk_err != nil {
			if full_owned { delete(full_msg, alloc) }
			delete(base_msg, alloc)
			r.oom = true
			return false
		}
		code, rule_name := ci_schema_rule(e.kind, keyword)
		ok := ci_report_push(r, {
			code                = code,
			problem_code        = model.error_code(e.kind),
			rule_name           = rule_name,
			level               = .Error,
			file                = file,
			line                = line,
			col                 = col,
			pointer             = inst_loc,
			problem_pointer     = e.pointer,
			has_problem_pointer = true,
			schema_path         = schema_path,
			detail_key          = detail_key,
			message             = full_msg,
			raw_message         = base_msg,
			snippet             = snippet,
			record_id           = record_id,
			exit_code           = EXIT_FALSY,
		})
		delete(detail_key, alloc)
		if full_owned { delete(full_msg, alloc) }
		delete(base_msg, alloc)
		if !ok { return false }
	}
	return true
}

@(private)
ci_record_filter_errors :: proc(
	r: ^CI_Report,
	file: string,
	errors: []engine.Filter_Error,
	alloc: runtime.Allocator,
) -> bool {
	sb := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&sb)
	for fe in errors {
		msg, merr := engine.check_filter_error_message(fe, alloc)
		if merr != nil {
			r.oom = true
			return false
		}
		code, pcode, rule_name := ci_filter_rule(fe.kind)
		strings.builder_reset(&sb)
		switch fe.kind {
		case .Unknown_Member:
			strings.write_string(&sb, fe.step)
		case .Wrong_Type:
			fmt.sbprintf(&sb, "%s:%s:%s", fe.step, fe.actual, fe.expected)
		case .Index_Out_Of_Bounds:
			fmt.sbprintf(&sb, "[%d]/%d", fe.index, fe.tuple_len)
		}
		ok := ci_report_push(r, {
			code         = code,
			problem_code = pcode,
			rule_name    = rule_name,
			level        = .Error,
			file         = file,
			pointer      = fe.path,
			detail_key   = strings.to_string(sb),
			message      = msg,
			raw_message  = msg,
			suggestion   = fe.suggestion,
			exit_code    = EXIT_FALSY,
		})
		delete(msg, alloc)
		if !ok { return false }
	}
	return true
}

@(private)
ci_record_compat_findings :: proc(
	r: ^CI_Report,
	o: ^Options,
	new_file: string,
	cmp: ^schema.Comparison,
	alloc: runtime.Allocator,
) -> bool {
	need_back := (o.compat == .Backward || o.compat == .Full) && cmp.old_in_new.verdict != .Yes
	need_fwd := (o.compat == .Forward || o.compat == .Full) && cmp.new_in_old.verdict != .Yes
	if !need_back && !need_fwd {
		return true
	}

	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)

	for ch in cmp.changes {
		hits_back := need_back && (ch.effect == .Narrows || ch.effect == .Both || ch.effect == .Unknown)
		hits_fwd := need_fwd && (ch.effect == .Widens || ch.effect == .Both || ch.effect == .Unknown)
		if !hits_back && !hits_fwd {
			continue
		}
		os_txt, ns_txt := "none", "none"
		os_own, ns_own := false, false
		if ov, ok := ch.old.?; ok {
			if jt, jok := value_json_text(ov, alloc); jok { os_txt, os_own = jt, true }
		}
		if nv, ok := ch.new.?; ok {
			if jt, jok := value_json_text(nv, alloc); jok { ns_txt, ns_own = jt, true }
		}
		strings.builder_reset(&sb)
		write_steps(&sb, ch.path, false)
		fmt.sbprintf(&sb, " %s: %s -> %s (%v)", ch.keyword, os_txt, ns_txt, ch.effect)
		if os_own { delete(os_txt, alloc) }
		if ns_own { delete(ns_txt, alloc) }

		ptr, perr := tape.pointer_of(ch.path, alloc)
		if perr != nil {
			r.oom = true
			return false
		}
		code, rule_name: string
		lvl := CI_Level.Error
		switch {
		case hits_back && (ch.effect == .Narrows || ch.effect == .Both):
			code, rule_name = "compat.breaking_change", "Schema change breaks compatibility"
		case hits_fwd && (ch.effect == .Widens || ch.effect == .Both):
			code, rule_name = "compat.forward_change", "Schema change widens accepted values"
		case:
			code, rule_name = "compat.unproven_change", "Schema change has unproven compatibility impact"
			lvl = .Warning
		}
		msg := strings.to_string(sb)
		ok := ci_report_push(r, {
			code        = code,
			rule_name   = rule_name,
			level       = lvl,
			file        = new_file,
			pointer     = ptr,
			schema_path = ch.keyword,
			detail_key  = msg,
			message     = msg,
			exit_code   = EXIT_FALSY,
		})
		delete(ptr, alloc)
		if !ok { return false }
	}

	record_inc :: proc(
		r: ^CI_Report,
		sb: ^strings.Builder,
		new_file, dir, from, to: string,
		inc: schema.Inclusion,
		alloc: runtime.Allocator,
	) -> bool {
		strings.builder_reset(sb)
		code, rule_name: string
		if inc.verdict == .No {
			code = "compat.breaking" if dir == "backward" else "compat.forward_breaking"
			rule_name = "Backward-incompatible schema change" if dir == "backward" else "Forward-incompatible schema change"
			witness_doc := inc.witness
			if len(witness_doc.nodes) > 0 {
				if w, wok := json_text(&witness_doc, alloc); wok {
					fmt.sbprintf(sb, "%s compatibility broken: witness %s passes %s and fails %s", dir, w, from, to)
					delete(w, alloc)
				} else {
					fmt.sbprintf(sb, "%s compatibility broken: %s schema is not a subset of %s schema", dir, from, to)
				}
			} else {
				fmt.sbprintf(sb, "%s compatibility broken: %s schema is not a subset of %s schema", dir, from, to)
			}
		} else {
			code = "compat.unproven" if dir == "backward" else "compat.forward_unproven"
			rule_name = "Backward schema compatibility could not be proven" if dir == "backward" else "Forward schema compatibility could not be proven"
			if inc.reason != "" {
				fmt.sbprintf(sb, "%s compatibility not proven at %s", dir, inc.reason)
			} else {
				fmt.sbprintf(sb, "%s compatibility could not be proven", dir)
			}
		}
		msg := strings.to_string(sb^)
		return ci_report_push(r, {
			code       = code,
			rule_name  = rule_name,
			level      = .Error,
			file       = new_file,
			detail_key = dir,
			message    = msg,
			exit_code  = EXIT_FALSY,
		})
	}

	if need_back && !record_inc(r, &sb, new_file, "backward", "old", "new", cmp.old_in_new, alloc) { return false }
	if need_fwd && !record_inc(r, &sb, new_file, "forward", "new", "old", cmp.new_in_old, alloc) { return false }
	return true
}

// Returns the 1-based `(line, col)` of the first byte where `orig` and `data` differ.
@(private)
ci_first_diff_pos :: proc(orig, data: []u8) -> (line, col: int) {
	n := min(len(orig), len(data))
	diff := n
	for i in 0 ..< n {
		if orig[i] != data[i] {
			diff = i
			break
		}
	}
	if len(orig) == 0 { return 1, 1 }
	pl := tape.offset_place(orig, nil, u64(diff))
	return int(pl.line), int(pl.col)
}

@(private)
ci_record_check_diff :: proc(
	r: ^CI_Report,
	code, rule_name, file, display, check_msg: string,
	orig, data: []u8,
	is_binary: bool,
	alloc: runtime.Allocator,
) -> bool {
	line, col := 0, 0
	if !is_binary {
		line, col = ci_first_diff_pos(orig, data)
	}
	msg := fmt.aprintf("%s %s", display, check_msg, allocator = alloc)
	defer delete(msg, alloc)
	return ci_report_push(r, {
		code       = code,
		rule_name  = rule_name,
		level      = .Error,
		file       = file,
		line       = line,
		col        = col,
		detail_key = code,
		message    = msg,
		exit_code  = EXIT_FALSY,
	})
}

// ---- Output Serializers ----

@(private = "file")
is_rfc3986_path_safe :: proc "contextless" (c: u8) -> bool {
	if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') { return true }
	switch c {
	case '-', '.', '_', '~', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', '@', '/', ':':
		return true
	}
	return false
}

@(private = "file")
ci_sarif_uri :: proc(path: string, alloc: runtime.Allocator) -> (s: string, owned: bool, ok: bool) {
	is_win_drive := len(path) >= 3 && ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) && path[1] == ':' && path[2] == '/'
	first_slash := strings.index_byte(path, '/')
	needs_esc := is_win_drive
	if !needs_esc {
		for i in 0 ..< len(path) {
			c := path[i]
			if !is_rfc3986_path_safe(c) || (c == ':' && (first_slash < 0 || i < first_slash)) {
				needs_esc = true
				break
			}
		}
	}
	if !needs_esc { return path, false, true }

	hex := "0123456789ABCDEF"
	sb, serr := strings.builder_make(0, len(path) + 16, alloc)
	if serr != nil { return "", false, false }
	start := 0
	if is_win_drive {
		if _, werr := strings.write_string(&sb, "file:///"); werr != nil { strings.builder_destroy(&sb); return "", false, false }
		if _, werr := strings.write_string(&sb, path[:2]); werr != nil { strings.builder_destroy(&sb); return "", false, false }
		start = 2
	}
	for i := start; i < len(path); i += 1 {
		c := path[i]
		colon_in_first_rel := !is_win_drive && c == ':' && (first_slash < 0 || i < first_slash)
		if !is_rfc3986_path_safe(c) || colon_in_first_rel {
			buf := [3]u8{'%', hex[c >> 4], hex[c & 0x0f]}
			if _, werr := strings.write_bytes(&sb, buf[:]); werr != nil {
				strings.builder_destroy(&sb)
				return "", false, false
			}
		} else {
			if _, werr := strings.write_byte(&sb, c); werr != nil {
				strings.builder_destroy(&sb)
				return "", false, false
			}
		}
	}
	return strings.to_string(sb), true, true
}

@(private = "file")
finding_visible :: proc "contextless" (f: CI_Finding) -> bool {
	return !f.baselined && !f.truncated_out
}

@(private = "file")
emit_json_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	err_cnt, warn_cnt, new_cnt := 0, 0, 0
	for f in r.findings {
		if f.baselined { continue }
		new_cnt += 1
		if f.level == .Error {
			err_cnt += 1
		} else if f.level == .Warning {
			warn_cnt += 1
		}
	}
	total_cnt := new_cnt + r.baselined_count

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	ok := tt_open(&tt, .Object) &&
		tt_kv_int(&tt, "version", JSON_REPORT_VERSION) &&
		tt_key_open(&tt, "summary", .Object) &&
		tt_kv_int(&tt, "total", total_cnt) &&
		tt_kv_int(&tt, "errors", err_cnt) &&
		tt_kv_int(&tt, "warnings", warn_cnt) &&
		tt_kv_int(&tt, "baselined", r.baselined_count) &&
		tt_kv_int(&tt, "new", new_cnt) &&
		tt_close(&tt) &&
		tt_key_open(&tt, "diagnostics", .Array)

	for f in r.findings {
		if !ok { break }
		if !finding_visible(f) { continue }
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "code", f.code, alloc) &&
			tt_kv(&tt, "severity", .String, CI_LEVEL_NAMES[f.level]) &&
			tt_kv_safe(&tt, "message", f.message, alloc) &&
			tt_kv_safe(&tt, "file", f.file, alloc) &&
			tt_kv_int(&tt, "line", f.line) &&
			tt_kv_int(&tt, "column", f.col) &&
			tt_kv_safe(&tt, "pointer", f.pointer, alloc) &&
			tt_kv_safe(&tt, "schema_path", f.schema_path, alloc) &&
			tt_kv(&tt, "fingerprint", .String, f.fingerprint)
		if ok && f.suggestion != "" {
			ok = tt_kv_safe(&tt, "suggestion", f.suggestion, alloc)
		}
		ok = ok && tt_close(&tt)
	}

	ok = ok && tt_close(&tt) && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 2, alloc)
}

@(private = "file")
emit_sarif_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	CI_Rule :: struct { id, desc: string }
	rules, rerr := make([dynamic]CI_Rule, 0, min(len(r.findings), 16), alloc)
	if rerr != nil { return false }
	defer delete(rules)
	rule_idx, merr := make(map[string]int, min(len(r.findings), 16), alloc)
	if merr != nil { return false }
	defer delete(rule_idx)

	for f in r.findings {
		if !finding_visible(f) { continue }
		if f.code not_in rule_idx {
			rule_idx[f.code] = len(rules)
			if _, aerr := append(&rules, CI_Rule{id = f.code, desc = f.rule_name if f.rule_name != "" else f.code}); aerr != nil {
				return false
			}
		}
	}

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	ok := tt_open(&tt, .Object) &&
		tt_kv(&tt, "$schema", .String, SARIF_SCHEMA_URI) &&
		tt_kv(&tt, "version", .String, SARIF_VERSION) &&
		tt_key_open(&tt, "runs", .Array) &&
		tt_open(&tt, .Object) &&
		tt_key_open(&tt, "tool", .Object) &&
		tt_key_open(&tt, "driver", .Object) &&
		tt_kv(&tt, "name", .String, "stury") &&
		tt_kv(&tt, "version", .String, VERSION) &&
		tt_kv(&tt, "informationUri", .String, STURY_INFO_URI) &&
		tt_key_open(&tt, "rules", .Array)

	for rl in rules {
		if !ok { break }
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "id", rl.id, alloc) &&
			tt_key_open(&tt, "shortDescription", .Object) &&
			tt_kv_safe(&tt, "text", rl.desc, alloc) &&
			tt_close(&tt) &&
			tt_close(&tt)
	}
	ok = ok && tt_close(&tt) && tt_close(&tt) && tt_close(&tt) && tt_key_open(&tt, "results", .Array)

	for f in r.findings {
		if !ok { break }
		if !finding_visible(f) { continue }
		ok = tt_open(&tt, .Object) && tt_kv_safe(&tt, "ruleId", f.code, alloc)
		if ok {
			if ridx, found := rule_idx[f.code]; found {
				ok = tt_kv_int(&tt, "ruleIndex", ridx)
			}
		}
		ok = ok &&
			tt_kv(&tt, "level", .String, CI_LEVEL_NAMES[f.level]) &&
			tt_key_open(&tt, "message", .Object) &&
			tt_kv_safe(&tt, "text", f.message, alloc) &&
			tt_close(&tt)

		if ok && f.fingerprint != "" {
			ok = tt_key_open(&tt, "partialFingerprints", .Object) &&
				tt_kv(&tt, "primaryLocationLineHash", .String, f.fingerprint) &&
				tt_kv(&tt, "stury/v1", .String, f.fingerprint) &&
				tt_close(&tt)
		}

		if ok && f.file != "" {
			uri, uri_owned, uri_ok := ci_sarif_uri(f.file, alloc)
			if !uri_ok { return false }
			ok = tt_key_open(&tt, "locations", .Array) &&
				tt_open(&tt, .Object) &&
				tt_key_open(&tt, "physicalLocation", .Object) &&
				tt_key_open(&tt, "artifactLocation", .Object) &&
				tt_kv_safe(&tt, "uri", uri, alloc) &&
				tt_close(&tt)
			if uri_owned { delete(uri, alloc) }
			if ok && f.line > 0 {
				ok = tt_key_open(&tt, "region", .Object) && tt_kv_int(&tt, "startLine", f.line)
				if ok && f.col > 0 { ok = tt_kv_int(&tt, "startColumn", f.col) }
				ok = ok && tt_close(&tt)
			}
			ok = ok && tt_close(&tt) && tt_close(&tt) && tt_close(&tt)
		}

		if ok && (f.pointer != "" || f.schema_path != "" || f.suggestion != "") {
			ok = tt_key_open(&tt, "properties", .Object)
			if ok && f.pointer != "" { ok = tt_kv_safe(&tt, "pointer", f.pointer, alloc) }
			if ok && f.schema_path != "" { ok = tt_kv_safe(&tt, "schemaPath", f.schema_path, alloc) }
			if ok && f.suggestion != "" { ok = tt_kv_safe(&tt, "suggestion", f.suggestion, alloc) }
			ok = ok && tt_close(&tt)
		}
		ok = ok && tt_close(&tt)
	}

	ok = ok && tt_close(&tt) && tt_close(&tt) && tt_close(&tt) && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 2, alloc)
}

@(private = "file")
write_github_escaped :: proc(sb: ^strings.Builder, s: string, is_prop: bool) {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '%':  strings.write_string(sb, "%25")
		case '\r': strings.write_string(sb, "%0D")
		case '\n': strings.write_string(sb, "%0A")
		case ':':
			if is_prop { strings.write_string(sb, "%3A") } else { strings.write_byte(sb, ':') }
		case ',':
			if is_prop { strings.write_string(sb, "%2C") } else { strings.write_byte(sb, ',') }
		case:
			strings.write_byte(sb, s[i])
		}
	}
}

@(private = "file")
emit_github_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	sb := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&sb)
	for f in r.findings {
		if !finding_visible(f) { continue }
		strings.builder_reset(&sb)
		strings.write_string(&sb, CI_GITHUB_CMDS[f.level])
		has_param := false
		if f.file != "" {
			strings.write_string(&sb, " file=")
			write_github_escaped(&sb, f.file, true)
			has_param = true
			if f.line > 0 {
				fmt.sbprintf(&sb, ",line=%d", f.line)
				if f.col > 0 { fmt.sbprintf(&sb, ",col=%d", f.col) }
			}
		}
		if f.code != "" {
			strings.write_string(&sb, ",title=" if has_param else " title=")
			write_github_escaped(&sb, f.code, true)
		}
		strings.write_string(&sb, "::")
		write_github_escaped(&sb, f.message, false)
		strings.write_byte(&sb, '\n')
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}
	return true
}

@(private = "file")
emit_gitlab_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	visible := 0
	for f in r.findings {
		if finding_visible(f) { visible += 1 }
	}
	if visible == 0 {
		return out_stream_write(osink, transmute([]u8)string("[]\n"))
	}
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	ok := tt_open(&tt, .Array)
	for f in r.findings {
		if !ok { break }
		if !finding_visible(f) { continue }
		loc_path := f.file if f.file != "" else "<stdin>"
		begin_line := f.line if f.line > 0 else 1
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "description", f.message, alloc) &&
			tt_kv_safe(&tt, "check_name", f.code, alloc) &&
			tt_kv(&tt, "fingerprint", .String, f.fingerprint) &&
			tt_kv(&tt, "severity", .String, CI_GITLAB_SEVERITIES[f.level]) &&
			tt_key_open(&tt, "location", .Object) &&
			tt_kv_safe(&tt, "path", loc_path, alloc) &&
			tt_key_open(&tt, "lines", .Object) &&
			tt_kv_int(&tt, "begin", begin_line) &&
			tt_close(&tt) &&
			tt_close(&tt) &&
			tt_close(&tt)
	}
	ok = ok && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 2, alloc)
}

// Writes XML 1.0–safe UTF-8 text or attribute value, sanitizing invalid UTF-8 bytes,
// illegal XML 1.0 codepoints (`< 0x20` except `\t\n\r`, plus `U+FFFE`/`U+FFFF`), and
// escaping `\n`/`\r`/`\t` as character references inside attributes.
@(private = "file")
write_xml_escaped :: proc(sb: ^strings.Builder, s: string, is_attr: bool) {
	b := transmute([]u8)s
	i := 0
	for i < len(b) {
		r, n := utf8.decode_rune(b[i:])
		if r == utf8.RUNE_ERROR && n == 1 {
			strings.write_rune(sb, utf8.RUNE_ERROR)
			i += 1
			continue
		}
		switch r {
		case '&':  strings.write_string(sb, "&amp;")
		case '<':  strings.write_string(sb, "&lt;")
		case '>':  strings.write_string(sb, "&gt;")
		case '"':  strings.write_string(sb, "&quot;")
		case '\'': strings.write_string(sb, "&apos;")
		case '\n': strings.write_string(sb, "&#10;" if is_attr else "\n")
		case '\r': strings.write_string(sb, "&#13;" if is_attr else "\r")
		case '\t': strings.write_string(sb, "&#9;" if is_attr else "\t")
		case:
			if r < 0x20 || r == 0xFFFE || r == 0xFFFF {
				strings.write_byte(sb, '?')
			} else {
				strings.write_bytes(sb, b[i:i + n])
			}
		}
		i += n
	}
}

@(private = "file")
emit_junit_report :: proc(r: ^CI_Report, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	// Collect unique target cases + resolve synthetic stdin/filter/schema fallback once in O(T + F).
	cases, cerr := make([dynamic]string, 0, max(len(r.targets), 4), alloc)
	if cerr != nil { return false }
	defer delete(cases)
	case_map, cmerr := make(map[string]int, max(len(r.targets), 4), alloc)
	if cmerr != nil { return false }
	defer delete(case_map)

	empty_target_idx := -1
	for t in r.targets {
		idx := len(cases)
		if _, aerr := append(&cases, t); aerr != nil { return false }
		case_map[t] = idx
		if empty_target_idx < 0 && (t == "<stdin>" || t == "<filter>" || t == "<schema>") {
			empty_target_idx = idx
		}
	}

	// Map each visible finding to its target index in O(F), chaining per-target lists in order.
	f_targets, fterr := make([]int, len(r.findings), alloc)
	if fterr != nil { return false }
	defer delete(f_targets, alloc)

	for f, fi in r.findings {
		if !finding_visible(f) {
			f_targets[fi] = -1
			continue
		}
		if f.file != "" {
			if idx, ok := case_map[f.file]; ok {
				f_targets[fi] = idx
			} else {
				idx = len(cases)
				if _, aerr := append(&cases, f.file); aerr != nil { return false }
				case_map[f.file] = idx
				f_targets[fi] = idx
			}
		} else {
			if empty_target_idx < 0 {
				empty_target_idx = len(cases)
				if _, aerr := append(&cases, "<stdin>"); aerr != nil { return false }
				case_map["<stdin>"] = empty_target_idx
			}
			f_targets[fi] = empty_target_idx
		}
	}

	head, herr := make([]int, len(cases), alloc)
	if herr != nil { return false }
	defer delete(head, alloc)
	tail, terr := make([]int, len(cases), alloc)
	if terr != nil { return false }
	defer delete(tail, alloc)
	counts, cterr := make([]int, len(cases), alloc)
	if cterr != nil { return false }
	defer delete(counts, alloc)
	next, nerr := make([]int, len(r.findings), alloc)
	if nerr != nil { return false }
	defer delete(next, alloc)
	for i in 0 ..< len(cases) { head[i] = -1; tail[i] = -1 }

	fail_cases := 0
	for fi in 0 ..< len(r.findings) {
		ci := f_targets[fi]
		if ci < 0 { continue }
		next[fi] = -1
		if head[ci] < 0 {
			head[ci] = fi
			tail[ci] = fi
			fail_cases += 1
		} else {
			next[tail[ci]] = fi
			tail[ci] = fi
		}
		counts[ci] += 1
	}

	suite := r.suite_name if r.suite_name != "" else "stury"
	sb := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
	fmt.sbprintf(&sb, "<testsuites tests=\"%d\" failures=\"%d\" errors=\"0\">\n", len(cases), fail_cases)
	strings.write_string(&sb, "  <testsuite name=\"")
	write_xml_escaped(&sb, suite, true)
	fmt.sbprintf(&sb, "\" tests=\"%d\" failures=\"%d\" errors=\"0\">\n", len(cases), fail_cases)
	if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }

	for c, ci in cases {
		strings.builder_reset(&sb)
		strings.write_string(&sb, "    <testcase classname=\"")
		write_xml_escaped(&sb, suite, true)
		strings.write_string(&sb, "\" name=\"")
		write_xml_escaped(&sb, c, true)
		if head[ci] < 0 {
			strings.write_string(&sb, "\"/>\n")
			if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
			continue
		}
		strings.write_string(&sb, "\">\n")
		// Strictly 1 `<failure>` per `<testcase>` (JUnit XSD `maxOccurs="1"`).
		first := r.findings[head[ci]]
		primary_code := first.code
		if counts[ci] > 1 {
			for fi := head[ci]; fi >= 0; fi = next[fi] {
				ff := r.findings[fi]
				if ff.exit_code == EXIT_RUNTIME || ff.code == "compat.breaking" || ff.code == "compat.forward_breaking" {
					primary_code = ff.code
					break
				}
			}
		}
		strings.write_string(&sb, "      <failure type=\"")
		write_xml_escaped(&sb, primary_code, true)
		strings.write_string(&sb, "\" message=\"")
		if counts[ci] == 1 {
			write_xml_escaped(&sb, first.message, true)
		} else {
			fmt.sbprintf(&sb, "%d failures (first: ", counts[ci])
			write_xml_escaped(&sb, first.message, true)
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, "\">")
		for fi := head[ci]; fi >= 0; fi = next[fi] {
			if fi != head[ci] { strings.write_byte(&sb, '\n') }
			f := r.findings[fi]
			if f.file != "" {
				write_xml_escaped(&sb, f.file, false)
				if f.line > 0 {
					fmt.sbprintf(&sb, ":%d", f.line)
					if f.col > 0 { fmt.sbprintf(&sb, ":%d", f.col) }
				}
				strings.write_string(&sb, ": ")
			}
			if counts[ci] > 1 && f.code != "" {
				strings.write_byte(&sb, '[')
				write_xml_escaped(&sb, f.code, false)
				strings.write_string(&sb, "] ")
			}
			write_xml_escaped(&sb, f.message, false)
			if f.schema_path != "" {
				strings.write_string(&sb, " (schema: ")
				write_xml_escaped(&sb, f.schema_path, false)
				strings.write_byte(&sb, ')')
			}
		}
		strings.write_string(&sb, "</failure>\n    </testcase>\n")
		if !out_stream_write(osink, transmute([]u8)strings.to_string(sb)) { return false }
	}

	return out_stream_write(osink, transmute([]u8)string("  </testsuite>\n</testsuites>\n"))
}

// ---- Unified RFC 9457 Problem Details Emitter (normal & baselined) ----

@(private)
emit_problem_object :: proc(
	osink: ^Out_Stream,
	display: string,
	findings: []CI_Finding,
	truncated: bool,
	is_filter: bool,
	alloc: runtime.Allocator,
) -> bool {
	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return false }
	defer engine.token_tape_drop(&tt)

	detail_buf: [64]u8
	detail: string
	noun := "filter error" if is_filter else "validation error"
	if len(findings) == 0 && !is_filter {
		detail = "input failed schema validation"
	} else if truncated {
		detail = fmt.bprintf(detail_buf[:], "at least %d %s%s", len(findings), noun, "" if len(findings) == 1 else "s")
	} else {
		detail = fmt.bprintf(detail_buf[:], "%d %s%s", len(findings), noun, "" if len(findings) == 1 else "s")
	}

	ok := tt_open(&tt, .Object) &&
		tt_kv(&tt, "type", .String, "about:blank") &&
		tt_kv(&tt, "title", .String, "Invalid filter" if is_filter else "Invalid input") &&
		tt_kv(&tt, "status", .Number, "422") &&
		tt_kv(&tt, "detail", .String, detail)
	if !is_filter {
		if ok && display != "" && display != "<stdin>" { ok = tt_kv_safe(&tt, "instance", display, alloc) }
		if ok && display != "" { ok = tt_kv_safe(&tt, "file", display, alloc) }
	}
	ok = ok && tt_key_open(&tt, "errors", .Array)

	for f in findings {
		if !ok { break }
		pcode := f.problem_code if f.problem_code != "" else f.code
		rmsg := f.raw_message if f.raw_message != "" else f.message
		pptr := f.pointer if is_filter else (f.problem_pointer if f.has_problem_pointer else f.pointer)
		ok = tt_open(&tt, .Object) &&
			tt_kv_safe(&tt, "path" if is_filter else "pointer", pptr, alloc) &&
			tt_kv_safe(&tt, "code", pcode, alloc) &&
			tt_kv_safe(&tt, "message", rmsg, alloc)
		if ok && is_filter && f.suggestion != "" {
			ok = tt_kv_safe(&tt, "suggestion", f.suggestion, alloc)
		}
		ok = ok && tt_close(&tt)
	}
	ok = ok && tt_close(&tt)
	if ok && truncated { ok = tt_kv(&tt, "truncated", .True, "") }
	ok = ok && tt_close(&tt)
	return ok && tt_finish_json(&tt, osink, 0, alloc)
}

@(private)
emit_problem_report :: proc(
	r: ^CI_Report,
	osink: ^Out_Stream,
	is_filter: bool,
	truncated: bool,
	alloc: runtime.Allocator,
) -> bool {
	group, gerr := make([dynamic]CI_Finding, 0, min(len(r.findings), 16), alloc)
	if gerr != nil { return false }
	defer delete(group)

	if is_filter {
		any_trunc := truncated
		for f in r.findings {
			if f.baselined { continue }
			if f.truncated_out { any_trunc = true; continue }
			if _, aerr := append(&group, f); aerr != nil { return false }
		}
		if len(group) == 0 { return true }
		return emit_problem_object(osink, "", group[:], any_trunc, true, alloc)
	}

	// Emit one Problem Details JSON line per contiguous `(file, record_id)` group of visible findings.
	i := 0
	for i < len(r.findings) {
		f0 := r.findings[i]
		if f0.baselined || f0.truncated_out {
			i += 1
			continue
		}
		clear(&group)
		file_key := f0.file
		rec_key := f0.record_id
		group_trunc := false
		for i < len(r.findings) {
			fi := r.findings[i]
			if fi.file != file_key || fi.record_id != rec_key { break }
			if !fi.baselined {
				if fi.truncated_out {
					group_trunc = true
				} else if _, aerr := append(&group, fi); aerr != nil {
					return false
				}
			}
			i += 1
		}
		disp := file_key if file_key != "" else "<stdin>"
		if !emit_problem_object(osink, disp, group[:], group_trunc, false, alloc) {
			return false
		}
	}
	return true
}

ci_report_emit :: proc(r: ^CI_Report, kind: Report_Kind, osink: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	if r == nil || r.oom { return false }
	#partial switch kind {
	case .Json:   return emit_json_report(r, osink, alloc)
	case .Sarif:  return emit_sarif_report(r, osink, alloc)
	case .Github: return emit_github_report(r, osink, alloc)
	case .Gitlab: return emit_gitlab_report(r, osink, alloc)
	case .Junit:  return emit_junit_report(r, osink, alloc)
	}
	return true
}

@(private)
ci_report_finish_emit :: proc(
	r: ^CI_Report,
	kind: Report_Kind,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (code: int, ok: bool) {
	if r.oom || !ci_report_emit(r, kind, osink, alloc) {
		if osink.failed { return report_stdout_error(stderr_w, osink.io_err), false }
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME, false
	}
	return EXIT_OK, true
}
