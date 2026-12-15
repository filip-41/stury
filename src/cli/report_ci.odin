package cli

import "base:runtime"
import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

// CI reporting (`--report json|sarif|github|gitlab|junit`).

SARIF_SCHEMA_URI :: "https://json.schemastore.org/sarif-2.1.0.json"
SARIF_VERSION :: "2.1.0"
STURY_INFO_URI :: "https://github.com/filip-41/stury"
@(private)
JSON_REPORT_VERSION :: 1

@(private)
CI_Level :: enum u8 {
	Error,
	Warning,
	Note,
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
	omitted_errors:  int,  // active error findings dropped by `--max-errors` before recording
	truncated:       bool, // true when diagnostics were capped by `--max-errors`
	keep_snippets:   bool,
	arena:           mem.Dynamic_Arena,
	arena_ready:     bool,
	oom:             bool,
	alloc:           runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
is_ci_report :: proc "contextless" (r: Report_Kind) -> bool {
	return r == .Json || r == .Sarif || r == .Github || r == .Gitlab || r == .Junit
}

@(optimization_mode = "favor_size")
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

@(optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
ci_report_reset :: proc(r: ^CI_Report) {
	if r == nil { return }
	clear(&r.targets)
	clear(&r.target_idx)
	clear(&r.findings)
	r.baselined_count = 0
	r.omitted_errors = 0
	r.truncated = false
	if r.arena_ready {
		mem.dynamic_arena_reset(&r.arena)
	}
	r.oom = false
}

@(private = "file", optimization_mode = "favor_size")
ci_report_arena :: proc(r: ^CI_Report) -> runtime.Allocator {
	if !r.arena_ready {
		mem.dynamic_arena_init(&r.arena, r.alloc, r.alloc, block_size = 4096)
		r.arena_ready = true
	}
	return mem.dynamic_arena_allocator(&r.arena)
}

@(private = "file", optimization_mode = "favor_size")
ci_clone_opt :: proc(s: string, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if s == "" { return "", nil }
	return strings.clone(s, alloc)
}

@(private = "file", optimization_mode = "favor_size")
ci_trim_trailing_slash :: proc "contextless" (s: string) -> string {
	n := len(s)
	for n > 1 && s[n - 1] == '/' {
		if n == 3 && s[1] == ':' { break } // preserve Windows root `C:/`
		n -= 1
	}
	return s[:n]
}

@(private, optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
ci_ascii_lower :: proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if (c >= 'A' && c <= 'Z') else c
}

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
ci_next_seg :: proc "contextless" (s: string, pos: ^int) -> (seg: string, ok: bool) {
	i := pos^
	for i < len(s) && s[i] == '/' { i += 1 }
	if i >= len(s) { pos^ = i; return "", false }
	start := i
	for i < len(s) && s[i] != '/' { i += 1 }
	pos^ = i
	return s[start:i], true
}

// Clean forward-slash relative path from clean absolute `abs_base` to clean absolute `abs_target`.
// Allocates a single result string on `dst_alloc` with no scratch allocations.
@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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
@(optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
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
@(optimization_mode = "favor_size")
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
@(optimization_mode = "favor_size")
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

@(optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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
	dst.omitted_errors += src.omitted_errors
	dst.truncated = dst.truncated || src.truncated
	return true
}
