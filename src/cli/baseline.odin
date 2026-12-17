package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"

// Check baselines (`--baseline FILE`, `--update-baseline FILE`).

@(private = "file")
BASELINE_VERSION :: 1

@(private)
Baseline :: struct {
	counts: map[string]int,
	alloc:  runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
baseline_destroy :: proc(b: ^Baseline) {
	if b == nil { return }
	for k in b.counts {
		delete(k, b.alloc)
	}
	delete(b.counts)
	b^ = {}
}

// Streaming count-aware baseline filter for `--baseline --report basic` so filtered `Check_Error`
// slices delegate directly to `schema.write_basic_report`.
@(private)
Baseline_Filter :: struct {
	rem:      map[string]int,
	base_dir: string,
}

@(private, optimization_mode = "favor_size")
baseline_filter_init :: proc(bf: ^Baseline_Filter, b: ^Baseline, base_dir: string, alloc: runtime.Allocator) -> bool {
	rem, merr := make(map[string]int, len(b.counts), alloc)
	if merr != nil { return false }
	for k, v in b.counts { rem[k] = v }
	bf^ = {rem = rem, base_dir = base_dir}
	return true
}

@(private, optimization_mode = "favor_size")
baseline_filter_destroy :: proc(bf: ^Baseline_Filter) {
	if bf == nil { return }
	delete(bf.rem)
	bf^ = {}
}

@(private, optimization_mode = "favor_size")
baseline_filter_take :: proc(bf: ^Baseline_Filter, fp: string) -> (suppressed: bool) {
	if ptr, found := &bf.rem[fp]; found && ptr^ > 0 {
		ptr^ -= 1
		return true
	}
	return false
}

// Loads a versioned JSON baseline file via stury's JSON engine.
// When `allow_missing` is true (used by `--update-baseline`), a non-existent file returns `(ok = true, existed = false)`.
@(private = "file", optimization_mode = "favor_size")
baseline_load :: proc(
	path: string,
	allow_missing: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (Baseline, bool, bool) {
	b := Baseline{alloc = alloc}
	keep := false
	defer if !keep { baseline_destroy(&b) }
	fail_invalid :: proc(w: io.Writer, path, detail: string) -> (Baseline, bool, bool) {
		if w.procedure != nil { fmt.wprintf(w, "stury: error: invalid baseline file %s: %s\n", path, detail) }
		return {}, true, false
	}
	fail_oom :: proc(w: io.Writer) -> (Baseline, bool, bool) {
		if w.procedure != nil { fmt.wprintln(w, "stury: error: out of memory") }
		return {}, true, false
	}
	raw, rerr := os.read_entire_file(path, alloc)
	if rerr != nil {
		if allow_missing && rerr == .Not_Exist {
			keep = true
			return b, false, true
		}
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not open baseline file %s: %s\n", path, format_os_error(rerr))
		}
		return {}, false, false
	}
	defer delete(raw, alloc)

	doc, berr := engine.build(raw, engine.spec_of_id(.Json), {}, alloc)
	if berr != nil { return fail_invalid(stderr_w, path, "malformed JSON") }
	defer tape.destroy_document(&doc)

	if len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return fail_invalid(stderr_w, path, "root must be a JSON object")
	}

	r := tape.Reader{doc = &doc}
	vn, vp := tape.member(r, tape.ROOT, "version")
	if vp != .Found || doc.nodes[vn].kind != .Number {
		return fail_invalid(stderr_w, path, "missing integer \"version\"")
	}
	ver, _, unsigned, vok := tape.number_exact(&doc, vn)
	if !vok || unsigned || ver != BASELINE_VERSION {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: unsupported baseline version in %s (expected %d)\n", path, BASELINE_VERSION)
		}
		return {}, true, false
	}

	en, ep := tape.member(r, tape.ROOT, "entries")
	if ep != .Found || doc.nodes[en].kind != .Array {
		return fail_invalid(stderr_w, path, "missing \"entries\" array")
	}

	counts, merr := make(map[string]int, 16, alloc)
	if merr != nil { return fail_oom(stderr_w) }
	b.counts = counts

	it, _, cerr := tape.children(r, en, alloc)
	if cerr != nil { return fail_oom(stderr_w) }
	defer tape.destroy_children(&it)

	stack_buf: [128]u8
	for {
		_, elem, cp := tape.next_child(r, &it, .All)
		if cp != .Found { break }
		if doc.nodes[elem].kind != .Object {
			return fail_invalid(stderr_w, path, "every entry must be an object")
		}
		fn, fp := tape.member(r, elem, "fingerprint")
		if fp != .Found || doc.nodes[fn].kind != .String {
			return fail_invalid(stderr_w, path, "entry missing string \"fingerprint\"")
		}
		fstr, heap_buf, fstat := tape.decode_text(&doc, fn, stack_buf[:], alloc)
		defer if heap_buf != nil { delete(heap_buf, alloc) }
		if fstat == .Out_Of_Memory { return fail_oom(stderr_w) }
		if fstat != .Ok || fstr == "" {
			return fail_invalid(stderr_w, path, "entry \"fingerprint\" must be a non-empty string")
		}
		entry_count := 1
		if cn, cnt_p := tape.member(r, elem, "count"); cnt_p == .Found {
			if doc.nodes[cn].kind != .Number {
				return fail_invalid(stderr_w, path, "entry \"count\" must be a positive integer")
			}
			cv, _, cuns, cok := tape.number_exact(&doc, cn)
			if !cok || cuns || cv < 1 || cv > i64(max(i32)) {
				return fail_invalid(stderr_w, path, "entry \"count\" must be a positive integer")
			}
			entry_count = int(cv)
		}
		if ptr, exists := &b.counts[fstr]; exists {
			ptr^ += entry_count
		} else {
			if reserve(&b.counts, len(b.counts) + 1) != nil { return fail_oom(stderr_w) }
			cloned, cl_err := strings.clone(fstr, alloc)
			if cl_err != nil { return fail_oom(stderr_w) }
			b.counts[cloned] = entry_count
		}
	}
	keep = true
	return b, true, true
}

@(private, optimization_mode = "favor_size")
baseline_load_opts :: proc(
	o: ^Options,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (b: Baseline, base_dir: string, existed, active_mode, ok: bool) {
	bl_path := o.baseline_file if o.baseline_file != "" else o.update_baseline_file
	if bl_path != "" {
		allow_missing := o.baseline_file == ""
		b, existed, ok = baseline_load(bl_path, allow_missing, stderr_w, alloc)
		if !ok { return {}, "", existed, true, false }
	}
	bd, bd_ok := resolve_report_base_dir(o, bl_path, stderr_w, alloc)
	if !bd_ok {
		baseline_destroy(&b)
		return {}, "", existed, bl_path != "", false
	}
	return b, bd, existed, bl_path != "", true
}

// Marks findings matching the baseline using count-aware fingerprint matching, then applies `max_errors`
// (per target) only to remaining active findings while keeping `active` and `worst_active` exact.
@(private = "file", optimization_mode = "favor_size")
baseline_apply :: proc(
	r: ^CI_Report,
	b: ^Baseline,
	alloc: runtime.Allocator,
	max_errors := 0,
) -> (baselined, active, worst_active: int, truncated: bool, ok: bool) {
	bf: Baseline_Filter
	if !baseline_filter_init(&bf, b, "", alloc) { return 0, 0, EXIT_RUNTIME, false, false }
	defer baseline_filter_destroy(&bf)

	per_file: map[string]int
	if max_errors > 0 {
		pf, pferr := make(map[string]int, max(len(r.targets), 4), alloc)
		if pferr != nil { return 0, 0, EXIT_RUNTIME, false, false }
		per_file = pf
	}
	defer if max_errors > 0 { delete(per_file) }

	worst_active = EXIT_OK
	for &f in r.findings {
		if baseline_filter_take(&bf, f.fingerprint) {
			f.baselined = true
			f.truncated_out = false
			baselined += 1
		} else {
			f.baselined = false
			f.truncated_out = false
			active += 1
			ec := f.exit_code if f.exit_code != 0 else EXIT_FALSY
			worst_active = max(worst_active, ec)
			if max_errors > 0 {
				shown, found_f := per_file[f.file]
				if found_f && shown >= max_errors {
					f.truncated_out = true
					truncated = true
				} else {
					if !found_f {
						if rerr := reserve(&per_file, len(per_file) + 1); rerr != nil {
							return 0, 0, EXIT_RUNTIME, false, false
						}
					}
					per_file[f.file] = shown + 1
				}
			}
		}
	}
	r.baselined_count = baselined
	if truncated { r.truncated = true }
	return baselined, active, worst_active, truncated, true
}

@(private = "file", optimization_mode = "favor_size")
finding_less :: proc "contextless" (a, b: CI_Finding) -> bool {
	if a.file != b.file { return a.file < b.file }
	if a.pointer != b.pointer { return a.pointer < b.pointer }
	if a.code != b.code { return a.code < b.code }
	if a.schema_path != b.schema_path { return a.schema_path < b.schema_path }
	if a.fingerprint != b.fingerprint { return a.fingerprint < b.fingerprint }
	return a.message < b.message
}

// Stable sort over `[]int` indices, avoiding monomorphizing `slice.sort_by` on 184+ byte structs.
@(private = "file", optimization_mode = "favor_size")
sort_finding_indices :: proc(idxs: []int, findings: []CI_Finding) {
	if len(idxs) < 2 { return }
	fs := findings
	base_sort.by_with_data(idxs, proc(i, j: int, user: rawptr) -> bool {
		arr := (^[]CI_Finding)(user)^
		return finding_less(arr[i], arr[j])
	}, &fs)
}

// Writes all current findings in `r` to `path` as deterministic sorted JSON (collapsing identical
// fingerprints with `"count": N` when `N > 1`) and computes how many occurrences from `prev` were pruned.
@(private = "file", optimization_mode = "favor_size")
baseline_write :: proc(
	path: string,
	r: ^CI_Report,
	prev: ^Baseline,
	had_prev: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (written, total_findings, pruned: int, ok: bool, oom: bool) {
	fail_oom :: proc(w: io.Writer) -> (int, int, int, bool, bool) {
		if w.procedure != nil { fmt.wprintln(w, "stury: error: out of memory") }
		return 0, 0, 0, false, true
	}
	idxs, ierr := make([]int, len(r.findings), alloc)
	if ierr != nil { return fail_oom(stderr_w) }
	defer delete(idxs, alloc)
	for i in 0 ..< len(idxs) { idxs[i] = i }
	sort_finding_indices(idxs, r.findings[:])

	total_prev := 0
	if had_prev && prev != nil {
		for _, pcnt in prev.counts { total_prev += pcnt }
	}

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return fail_oom(stderr_w) }
	defer engine.token_tape_drop(&tt)

	tok_ok := tt_open(&tt, .Object) &&
		tt_kv_int(&tt, "version", BASELINE_VERSION) &&
		tt_key_open(&tt, "entries", .Array)

	unique_written, kept := 0, 0
	i := 0
	for i < len(idxs) && tok_ok {
		f := r.findings[idxs[i]]
		j := i + 1
		for j < len(idxs) && r.findings[idxs[j]].fingerprint == f.fingerprint {
			j += 1
		}
		cnt := j - i
		if had_prev && prev != nil {
			kept += min(prev.counts[f.fingerprint], cnt)
		}
		tok_ok = tt_open(&tt, .Object) &&
			tt_kv(&tt, "fingerprint", .String, f.fingerprint) &&
			tt_kv_safe(&tt, "code", f.code, alloc) &&
			tt_kv_safe(&tt, "file", f.file, alloc) &&
			tt_kv_safe(&tt, "pointer", f.pointer, alloc) &&
			tt_kv_safe(&tt, "schema_path", f.schema_path, alloc) &&
			tt_kv_safe(&tt, "message", f.message, alloc)
		if tok_ok && cnt > 1 {
			tok_ok = tt_kv_int(&tt, "count", cnt)
		}
		tok_ok = tok_ok && tt_close(&tt)
		unique_written += 1
		i = j
	}
	pruned = total_prev - kept
	tok_ok = tok_ok && tt_close(&tt) && tt_close(&tt)
	if !tok_ok { return fail_oom(stderr_w) }

	out_bytes, jok := tt_to_json_bytes(&tt, 2, alloc)
	if !jok { return fail_oom(stderr_w) }
	defer delete(out_bytes, alloc)

	if !write_baseline_file(path, out_bytes, stderr_w, alloc) {
		return 0, 0, 0, false, false
	}
	return unique_written, len(idxs), pruned, true, false
}

@(private, optimization_mode = "favor_size")
baseline_filter_match :: proc(bf: ^Baseline_Filter, disp, code, detail_key, message: string, alloc: runtime.Allocator) -> (suppressed, oom: bool) {
	norm, nerr := ci_normalize_path(disp, alloc, bf.base_dir)
	if nerr != nil { return false, true }
	defer delete(norm, alloc)
	fp_buf: [64]u8
	fp := ci_compute_fingerprint({code = code, file = norm, detail_key = detail_key, message = message}, &fp_buf)
	return baseline_filter_take(bf, fp), false
}

@(private = "file", optimization_mode = "favor_size")
emit_baselined_lines :: proc(r: ^CI_Report, stderr_w: io.Writer, is_filter: bool, baselined, active, max_errors: int, truncated: bool) {
	if stderr_w.procedure == nil { return }
	for f in r.findings {
		if !finding_visible(f) { continue }
		if is_filter {
			fmt.wprintf(stderr_w, "stury: filter error: %s\n", f.message)
			continue
		}
		disp := f.file if f.file != "" else "<stdin>"
		if f.exit_code == EXIT_RUNTIME {
			if f.line > 0 {
				fmt.wprintf(stderr_w, "stury: parse error: %s:%d:%d: %s\n", disp, f.line, f.col, f.message)
			} else {
				fmt.wprintf(stderr_w, "stury: parse error (%s): %s\n", disp, f.message)
			}
		} else {
			if f.line > 0 {
				fmt.wprintf(stderr_w, "%s:%d:%d: %s\n", disp, f.line, f.col, f.message)
			} else {
				fmt.wprintf(stderr_w, "%s: %s\n", disp, f.message)
			}
		}
		if f.snippet != "" {
			_, _ = io.write_string(stderr_w, f.snippet)
		}
	}
	if truncated && max_errors > 0 {
		if is_filter {
			fmt.wprintf(stderr_w, "stury: more filter errors past --max-errors %d\n", max_errors)
		} else {
			fmt.wprintf(stderr_w, "stury: more failures past --max-errors %d\n", max_errors)
		}
	}
	fmt.wprintf(stderr_w, "stury: %d baselined, %d new\n", baselined, active)
}

// Shared finisher for `--update-baseline` and `--baseline` (used by both `run_check` and `run_check_filter`).
@(private, optimization_mode = "favor_size")
baseline_finish_check :: proc(
	o: ^Options,
	ci_rep: ^CI_Report,
	bl: ^Baseline,
	bl_existed: bool,
	is_filter: bool,
	extra_trunc: bool,
	unrecorded_worst: int,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if ci_rep.oom {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return EXIT_RUNTIME
	}
	if o.update_baseline_file != "" {
		if unrecorded_worst != EXIT_OK { return unrecorded_worst }
		written, total_findings, pruned, wok, woom := baseline_write(o.update_baseline_file, ci_rep, bl, bl_existed, stderr_w, alloc)
		if !wok { return EXIT_RUNTIME if woom else EXIT_USAGE }
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: baseline updated (%d %s", written, "entry" if written == 1 else "entries")
			if total_findings > written { fmt.wprintf(stderr_w, ", %d findings", total_findings) }
			if bl_existed { fmt.wprintf(stderr_w, ", %d pruned", pruned) }
			fmt.wprintln(stderr_w, ")")
		}
		return EXIT_OK
	}

	baselined, active, worst_active, truncated, aok := baseline_apply(ci_rep, bl, alloc, o.max_errors)
	if !aok {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return EXIT_RUNTIME
	}
	if extra_trunc { ci_rep.truncated = true }
	emit_ok := true
	#partial switch o.report {
	case .Lines:
		emit_baselined_lines(ci_rep, stderr_w, is_filter, baselined, active, o.max_errors, truncated || extra_trunc)
	case .Problem:
		emit_ok = emit_problem_report(ci_rep, osink, is_filter, truncated || extra_trunc, alloc)
	case .Json, .Sarif, .Github, .Gitlab, .Junit:
		emit_ok = ci_report_emit(ci_rep, o.report, osink, alloc)
	}
	if !emit_ok {
		return ci_emit_failure_code(osink, stderr_w)
	}
	if !out_stream_flush(osink) { return report_stdout_error(stderr_w, osink.io_err) }
	final_worst := max(worst_active, unrecorded_worst)
	return EXIT_OK if (active == 0 && unrecorded_worst == EXIT_OK) else final_worst
}

@(private, optimization_mode = "favor_size")
bl_filter_tape_error :: proc(
	bf: ^Baseline_Filter,
	stderr_w: io.Writer,
	disp: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	ignoring := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	alloc: runtime.Allocator = context.allocator,
	no_snippet := false,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> int {
	err_buf: [512]u8
	note_buf: [1024]u8
	id_buf: [96]u8
	_, _, code, _, final_msg, detail_key := ci_tape_finding_parts(err, src, sp, place_src, &err_buf, &note_buf, &id_buf)
	suppressed, oom := baseline_filter_match(bf, disp, code, detail_key, final_msg, alloc)
	if oom {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	if suppressed { return EXIT_OK }
	_ = report_tape_error(nil, stderr_w, disp, err, src, sp, ignoring = ignoring, place_src = place_src, place_off = place_off, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
	return EXIT_RUNTIME
}
