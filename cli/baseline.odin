package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"

// ---- Check Baselines (`--baseline FILE`, `--update-baseline FILE`) ----

@(private)
BASELINE_VERSION :: 1

@(private)
Baseline :: struct {
	counts: map[string]int,
	alloc:  runtime.Allocator,
}

@(private)
baseline_destroy :: proc(b: ^Baseline) {
	if b == nil { return }
	for k in b.counts {
		delete(k, b.alloc)
	}
	delete(b.counts)
	b^ = {}
}

// Resolves the normalized absolute parent directory of a baseline file so paths recorded in or
// checked against the baseline are independent of the caller's working directory.
@(private)
baseline_root_dir :: proc(path: string, alloc: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	dir := filepath.dir(path)
	if dir == "" { dir = "." }
	return ci_resolve_abs_clean(dir, alloc)
}

// Streaming count-aware baseline filter for `--baseline --report basic` so filtered `Check_Error`
// slices delegate directly to `schema.write_basic_report`.
@(private)
Baseline_Filter :: struct {
	rem:      map[string]int,
	base_dir: string,
}

@(private)
baseline_filter_init :: proc(bf: ^Baseline_Filter, b: ^Baseline, base_dir: string, alloc: runtime.Allocator) -> bool {
	rem, merr := make(map[string]int, len(b.counts), alloc)
	if merr != nil { return false }
	for k, v in b.counts { rem[k] = v }
	bf^ = {rem = rem, base_dir = base_dir}
	return true
}

@(private)
baseline_filter_destroy :: proc(bf: ^Baseline_Filter) {
	if bf == nil { return }
	delete(bf.rem)
	bf^ = {}
}

@(private)
baseline_filter_take :: proc(bf: ^Baseline_Filter, fp: string) -> (suppressed: bool) {
	if cnt, found := bf.rem[fp]; found && cnt > 0 {
		bf.rem[fp] = cnt - 1
		return true
	}
	return false
}

// Loads a versioned JSON baseline file via stury's JSON engine.
// When `allow_missing` is true (used by `--update-baseline`), a non-existent file returns `(ok = true, existed = false)`.
@(private)
baseline_load :: proc(
	path: string,
	allow_missing: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (b: Baseline, existed: bool, ok: bool) {
	b.alloc = alloc
	raw, rerr := os.read_entire_file(path, alloc)
	if rerr != nil {
		if allow_missing && rerr == .Not_Exist {
			return b, false, true
		}
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not open baseline file %s: %s\n", path, os.error_string(rerr))
		}
		return {}, false, false
	}
	defer delete(raw, alloc)

	doc, berr := engine.build(raw, engine.spec_of_id(.Json), {}, alloc)
	if berr != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: malformed JSON\n", path)
		}
		return {}, true, false
	}
	defer tape.destroy_document(&doc)

	if len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: root must be a JSON object\n", path)
		}
		return {}, true, false
	}

	r := tape.Reader{doc = &doc}
	vn, vp := tape.member(r, tape.ROOT, "version")
	if vp != .Found || doc.nodes[vn].kind != .Number {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: missing integer \"version\"\n", path)
		}
		return {}, true, false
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
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: missing \"entries\" array\n", path)
		}
		return {}, true, false
	}

	counts, merr := make(map[string]int, 16, alloc)
	if merr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return {}, true, false
	}
	b.counts = counts

	it, _, cerr := tape.children(r, en, alloc)
	if cerr != nil {
		baseline_destroy(&b)
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return {}, true, false
	}
	defer tape.destroy_children(&it)

	stack_buf: [128]u8
	for {
		_, elem, cp := tape.next_child(r, &it, .All)
		if cp != .Found { break }
		if doc.nodes[elem].kind != .Object {
			baseline_destroy(&b)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: every entry must be an object\n", path)
			}
			return {}, true, false
		}
		fn, fp := tape.member(r, elem, "fingerprint")
		if fp != .Found || doc.nodes[fn].kind != .String {
			baseline_destroy(&b)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: entry missing string \"fingerprint\"\n", path)
			}
			return {}, true, false
		}
		room := max(tape.text_room(&doc, fn), 1)
		heap_buf: []u8
		buf := stack_buf[:]
		if room > len(stack_buf) {
			hb, herr := make([]u8, room, alloc)
			if herr != nil {
				baseline_destroy(&b)
				if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
				return {}, true, false
			}
			heap_buf = hb
			buf = hb
		}
		fstr, fok := tape.node_text(&doc, fn, buf)
		if !fok || fstr == "" {
			if heap_buf != nil { delete(heap_buf, alloc) }
			baseline_destroy(&b)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: entry \"fingerprint\" must be a non-empty string\n", path)
			}
			return {}, true, false
		}
		entry_count := 1
		if cn, cnt_p := tape.member(r, elem, "count"); cnt_p == .Found {
			if doc.nodes[cn].kind != .Number {
				if heap_buf != nil { delete(heap_buf, alloc) }
				baseline_destroy(&b)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: entry \"count\" must be a positive integer\n", path)
				}
				return {}, true, false
			}
			cv, _, cuns, cok := tape.number_exact(&doc, cn)
			if !cok || cuns || cv < 1 || cv > i64(max(i32)) {
				if heap_buf != nil { delete(heap_buf, alloc) }
				baseline_destroy(&b)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: invalid baseline file %s: entry \"count\" must be a positive integer\n", path)
				}
				return {}, true, false
			}
			entry_count = int(cv)
		}
		if prev, exists := b.counts[fstr]; exists {
			b.counts[fstr] = prev + entry_count
		} else {
			if rerr2 := reserve(&b.counts, len(b.counts) + 1); rerr2 != nil {
				if heap_buf != nil { delete(heap_buf, alloc) }
				baseline_destroy(&b)
				if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
				return {}, true, false
			}
			cloned, cl_err := strings.clone(fstr, alloc)
			if cl_err != nil {
				if heap_buf != nil { delete(heap_buf, alloc) }
				baseline_destroy(&b)
				if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
				return {}, true, false
			}
			b.counts[cloned] = entry_count
		}
		if heap_buf != nil { delete(heap_buf, alloc) }
	}
	return b, true, true
}

@(private)
baseline_load_opts :: proc(
	o: ^Options,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (b: Baseline, base_dir: string, existed, active_mode, ok: bool) {
	bl_path := o.baseline_file if o.baseline_file != "" else o.update_baseline_file
	if bl_path == "" {
		return {}, "", false, false, true
	}
	allow_missing := o.baseline_file == ""
	b, existed, ok = baseline_load(bl_path, allow_missing, stderr_w, alloc)
	if !ok { return {}, "", existed, true, false }
	bd, berr := baseline_root_dir(bl_path, alloc)
	if berr != nil {
		baseline_destroy(&b)
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return {}, "", existed, true, false
	}
	return b, bd, existed, true, true
}

// Marks findings matching the baseline using count-aware fingerprint matching, then applies `max_errors`
// (per target) only to remaining active findings while keeping `active` and `worst_active` exact.
@(private)
baseline_apply :: proc(
	r: ^CI_Report,
	b: ^Baseline,
	alloc: runtime.Allocator,
	max_errors := 0,
) -> (baselined, active, worst_active: int, truncated: bool, ok: bool) {
	rem, merr := make(map[string]int, len(b.counts), alloc)
	if merr != nil { return 0, 0, EXIT_RUNTIME, false, false }
	defer delete(rem)
	for k, v in b.counts {
		rem[k] = v
	}

	per_file: map[string]int
	if max_errors > 0 {
		pf, pferr := make(map[string]int, max(len(r.targets), 4), alloc)
		if pferr != nil { return 0, 0, EXIT_RUNTIME, false, false }
		per_file = pf
	}
	defer if max_errors > 0 { delete(per_file) }

	worst_active = EXIT_OK
	for &f in r.findings {
		if cnt, found := rem[f.fingerprint]; found && cnt > 0 {
			rem[f.fingerprint] = cnt - 1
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
	return baselined, active, worst_active, truncated, true
}

@(private = "file")
finding_less :: proc "contextless" (a, b: CI_Finding) -> bool {
	if a.file != b.file { return a.file < b.file }
	if a.pointer != b.pointer { return a.pointer < b.pointer }
	if a.code != b.code { return a.code < b.code }
	if a.schema_path != b.schema_path { return a.schema_path < b.schema_path }
	if a.fingerprint != b.fingerprint { return a.fingerprint < b.fingerprint }
	return a.message < b.message
}

// Compact O(N log N) heapsort over `[]int` indices, avoiding monomorphizing `slice.sort_by` on 184+ byte structs.
@(private = "file")
sort_finding_indices :: proc "contextless" (idxs: []int, findings: []CI_Finding) {
	n := len(idxs)
	if n < 2 { return }
	sift_down :: proc "contextless" (idxs: []int, findings: []CI_Finding, root, end: int) {
		r := root
		for {
			child := 2 * r + 1
			if child >= end { break }
			if child + 1 < end && finding_less(findings[idxs[child]], findings[idxs[child + 1]]) {
				child += 1
			}
			if !finding_less(findings[idxs[r]], findings[idxs[child]]) { break }
			idxs[r], idxs[child] = idxs[child], idxs[r]
			r = child
		}
	}
	for start := n / 2 - 1; start >= 0; start -= 1 {
		sift_down(idxs, findings, start, n)
	}
	for end := n - 1; end > 0; end -= 1 {
		idxs[0], idxs[end] = idxs[end], idxs[0]
		sift_down(idxs, findings, 0, end)
	}
}

// Writes all current findings in `r` to `path` as deterministic sorted JSON (collapsing identical
// fingerprints with `"count": N` when `N > 1`) and computes how many occurrences from `prev` were pruned.
@(private)
baseline_write :: proc(
	path: string,
	r: ^CI_Report,
	prev: ^Baseline,
	had_prev: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (written, total_findings, pruned: int, ok: bool) {
	idxs, ierr := make([]int, len(r.findings), alloc)
	if ierr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return 0, 0, 0, false
	}
	defer delete(idxs, alloc)
	for i in 0 ..< len(idxs) { idxs[i] = i }
	sort_finding_indices(idxs, r.findings[:])

	if had_prev && prev != nil {
		curr_counts, cmerr := make(map[string]int, len(idxs), alloc)
		if cmerr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return 0, 0, 0, false
		}
		defer delete(curr_counts)
		for idx in idxs {
			fp := r.findings[idx].fingerprint
			if fp not_in curr_counts {
				if rerr := reserve(&curr_counts, len(curr_counts) + 1); rerr != nil {
					if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
					return 0, 0, 0, false
				}
			}
			curr_counts[fp] = curr_counts[fp] + 1
		}
		for fp, pcnt in prev.counts {
			ccnt := curr_counts[fp]
			if pcnt > ccnt {
				pruned += pcnt - ccnt
			}
		}
	}

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return 0, 0, 0, false
	}
	defer engine.token_tape_drop(&tt)

	tok_ok := tt_open(&tt, .Object) &&
		tt_kv(&tt, "version", .Number, "1") &&
		tt_key_open(&tt, "entries", .Array)

	unique_written := 0
	i := 0
	for i < len(idxs) && tok_ok {
		f := r.findings[idxs[i]]
		j := i + 1
		for j < len(idxs) && r.findings[idxs[j]].fingerprint == f.fingerprint {
			j += 1
		}
		cnt := j - i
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
	tok_ok = tok_ok && tt_close(&tt) && tt_close(&tt)
	if !tok_ok {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return 0, 0, 0, false
	}

	doc, derr := engine.token_tape_document(&tt)
	if derr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return 0, 0, 0, false
	}
	out_buf: bytes.Buffer
	bytes.buffer_init_allocator(&out_buf, 0, 256, alloc)
	defer bytes.buffer_destroy(&out_buf)
	if _, werr := engine.write_to(bytes.buffer_to_stream(&out_buf), &doc, engine.spec_of_id(.Json), {indent = 2}, alloc); werr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return 0, 0, 0, false
	}
	if nlerr := bytes.buffer_write_byte(&out_buf, '\n'); nlerr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return 0, 0, 0, false
	}

	if !write_baseline_file(path, bytes.buffer_to_bytes(&out_buf), stderr_w, alloc) {
		return 0, 0, 0, false
	}
	return unique_written, len(idxs), pruned, true
}

@(private)
emit_baselined_lines :: proc(r: ^CI_Report, stderr_w: io.Writer, is_filter: bool, baselined, active, max_errors: int, truncated: bool) {
	if stderr_w.procedure == nil { return }
	for f in r.findings {
		if f.baselined || f.truncated_out { continue }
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
@(private)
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
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	if o.update_baseline_file != "" {
		if unrecorded_worst != EXIT_OK { return unrecorded_worst }
		written, total_findings, pruned, wok := baseline_write(o.update_baseline_file, ci_rep, bl, bl_existed, stderr_w, alloc)
		if !wok { return EXIT_USAGE }
		if stderr_w.procedure != nil {
			entry_word := "entry" if written == 1 else "entries"
			if total_findings > written {
				if bl_existed {
					fmt.wprintf(stderr_w, "stury: baseline updated (%d %s, %d findings, %d pruned)\n", written, entry_word, total_findings, pruned)
				} else {
					fmt.wprintf(stderr_w, "stury: baseline updated (%d %s, %d findings)\n", written, entry_word, total_findings)
				}
			} else if bl_existed {
				fmt.wprintf(stderr_w, "stury: baseline updated (%d %s, %d pruned)\n", written, entry_word, pruned)
			} else {
				fmt.wprintf(stderr_w, "stury: baseline updated (%d %s)\n", written, entry_word)
			}
		}
		return EXIT_OK
	}

	baselined, active, worst_active, truncated, aok := baseline_apply(ci_rep, bl, alloc, o.max_errors)
	if !aok {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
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
		if osink.failed { return report_stdout_error(stderr_w, osink.io_err) }
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	if !out_stream_flush(osink) { return report_stdout_error(stderr_w, osink.io_err) }
	final_worst := max(worst_active, unrecorded_worst)
	return EXIT_OK if (active == 0 && unrecorded_worst == EXIT_OK) else final_worst
}
