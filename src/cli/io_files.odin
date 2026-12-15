package cli

import "base:runtime"
import "core:crypto/sha2"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "stury:engine"

@(private)
write_all_os_file :: proc(f: ^os.File, data: []u8) -> os.Error {
	rem := data
	for len(rem) > 0 {
		n, err := os.write(f, rem)
		if n > 0 {
			rem = rem[n:]
			if err == nil { continue }
		}
		if err != nil {
			if follow_is_eintr(err) { continue }
			return err
		}
		return io.Error.Short_Write
	}
	return nil
}

@(private)
Atomic_Output_File :: struct {
	file:       ^os.File,
	tmp_path:   string,
	final_path: string,
	dir:        string,
	has_mode:   bool,
	fmode:      os.Permissions,
	alloc:      runtime.Allocator,
}

// Opens a sibling temporary file for atomic replacement of `path`.
// When `require_existing` is true, `path` must already exist as a regular file and its mode is preserved.
@(private = "file")
atomic_open_impl :: proc(path: string, require_existing: bool, preserve_mode: bool, tmp_prefix: string, alloc: runtime.Allocator) -> (af: Atomic_Output_File, err: os.Error) {
	af = {final_path = path, alloc = alloc}
	if info, lerr := os.lstat(path, alloc); lerr == nil {
		ftype := info.type
		af.fmode = info.mode
		af.has_mode = preserve_mode
		os.file_info_delete(info, alloc)
		if ftype != .Regular {
			return {}, os.General_Error.Invalid_File
		}
	} else if require_existing || (lerr != os.General_Error.Not_Exist && lerr != .Not_Exist) {
		return {}, lerr
	}

	dir := os.dir(path)
	if dir == "" { dir = "." }
	af.dir = dir
	dir_stem := strings.trim_right(dir, "/\\")
	f: ^os.File
	tmp: string
	digits: [24]u8
	perm := os.Permissions{.Read_User, .Write_User} if require_existing else os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}
	for _ in 0 ..< 64 {
		rv: u64
		runtime.rand_bytes((^[8]u8)(&rv)[:])
		tmp = strings.concatenate({dir_stem, "/", tmp_prefix, strconv.write_uint(digits[:], rv, 10), ".tmp"}, alloc)
		f, err = os.open(tmp, {.Read, .Write, .Create, .Excl}, perm)
		if err != os.General_Error.Exist && err != .Exist {
			break
		}
		delete(tmp, alloc)
		tmp = ""
	}
	if err != nil || f == nil {
		if tmp != "" { delete(tmp, alloc) }
		return {}, err
	}
	af.file = f
	af.tmp_path = tmp
	return af, nil
}

@(private = "file")
atomic_finish_open_file :: proc(af: ^Atomic_Output_File) -> (err: os.Error) {
	if af.has_mode {
		if cerr := os.fchmod(af.file, af.fmode); cerr != nil && cerr != io.Error.Unsupported {
			err = cerr
		}
	}
	if err == nil {
		if syerr := os.sync(af.file); syerr != nil && syerr != io.Error.Unsupported {
			err = syerr
		}
	}
	if close_err := os.close(af.file); err == nil && close_err != nil {
		err = close_err
	}
	af.file = nil
	return err
}

// Atomic temp-file write + sync + close + rename. When `preserve_mode` is true, `path` must already exist as a regular file.
@(private = "file")
atomic_write_impl :: proc(path: string, data: []u8, preserve_mode: bool, tmp_prefix: string, alloc: runtime.Allocator) -> os.Error {
	af, err := atomic_open_impl(path, preserve_mode, preserve_mode, tmp_prefix, alloc)
	if err != nil { return err }
	if werr := write_all_os_file(af.file, data); werr != nil {
		atomic_output_abort(&af)
		return werr
	}
	return atomic_commit_staged(&af)
}

@(private)
atomic_stage_file :: proc(path: string, data: []u8, alloc: runtime.Allocator) -> (af: Atomic_Output_File, err: os.Error) {
	af, err = atomic_open_impl(path, true, true, ".stury-", alloc)
	if err != nil { return {}, err }
	if werr := write_all_os_file(af.file, data); werr != nil {
		atomic_output_abort(&af)
		return {}, werr
	}
	if ferr := atomic_finish_open_file(&af); ferr != nil {
		atomic_output_abort(&af)
		return {}, ferr
	}
	return af, nil
}

@(private)
atomic_commit_staged :: proc(af: ^Atomic_Output_File, sync_dir := true) -> (err: os.Error) {
	if af == nil || af.tmp_path == "" { return nil }
	if af.file != nil {
		err = atomic_finish_open_file(af)
	}
	if err == nil {
		err = os.rename(af.tmp_path, af.final_path)
	}
	if err == nil {
		if sync_dir { sync_parent_dir(af.dir, af.alloc) }
	} else {
		_ = os.remove(af.tmp_path)
	}
	delete(af.tmp_path, af.alloc)
	af.tmp_path = ""
	return err
}

@(private)
atomic_write_file :: proc(path: string, data: []u8, alloc: runtime.Allocator) -> os.Error {
	return atomic_write_impl(path, data, true, ".stury-", alloc)
}

@(private)
sha256_bytes :: proc(data: []u8) -> (digest: [sha2.DIGEST_SIZE_256]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	if len(data) > 0 {
		sha2.update(&ctx, data)
	}
	sha2.final(&ctx, digest[:])
	return digest
}

@(private)
sha256_file_stream :: proc(path: string, alloc: runtime.Allocator) -> (digest: [sha2.DIGEST_SIZE_256]u8, is_regular: bool, err: os.Error) {
	info, lerr := os.lstat(path, alloc)
	if lerr != nil {
		return {}, false, lerr
	}
	ftype := info.type
	os.file_info_delete(info, alloc)
	if ftype != .Regular {
		return {}, false, nil
	}
	f, ferr := open_input_path(path, alloc)
	if ferr != nil {
		return {}, true, ferr
	}
	defer os.close(f)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	buf: [65536]u8 = ---
	for {
		n, rerr := os.read(f, buf[:])
		if n > 0 {
			sha2.update(&ctx, buf[:n])
		}
		if rerr != nil {
			if rerr == io.Error.EOF || rerr == os.General_Error.Broken_Pipe { break }
			return {}, true, rerr
		}
		if n == 0 { break }
	}
	sha2.final(&ctx, digest[:])
	return digest, true, nil
}

@(private)
In_Place_Stage :: struct {
	path:           string,
	canon_key:      string,
	af:             Atomic_Output_File,
	has_af:         bool,
	pre_digest:     [sha2.DIGEST_SIZE_256]u8,
	has_pre_digest: bool,
	alloc:          runtime.Allocator,
}

@(private)
In_Place_Batch :: struct {
	entries:   [dynamic]In_Place_Stage,
	by_canon:  map[string]int,
	alloc:     runtime.Allocator,
	committed: bool,
}

@(private)
In_Place_Target :: struct {
	batch: ^In_Place_Batch,
	stage: ^In_Place_Stage,
}

@(private)
in_place_canon_key :: proc(path: string, alloc: runtime.Allocator) -> (key: string, ok: bool) {
	raw, rok := canonical_path_of(path, alloc)
	if !rok {
		cerr: runtime.Allocator_Error
		raw, cerr = ci_resolve_abs_clean(path, alloc)
		if cerr != nil { return "", false }
	}
	clean, clerr := ci_clean_slashes(raw, alloc)
	delete(raw, alloc)
	if clerr != nil { return "", false }
	when ODIN_OS == .Windows {
		lower, lerr := strings.to_lower(clean, alloc)
		delete(clean, alloc)
		if lerr != nil { return "", false }
		return lower, true
	}
	return clean, true
}

@(private)
in_place_stage_abort :: proc(s: ^In_Place_Stage) {
	if s == nil { return }
	if s.has_af {
		atomic_output_abort(&s.af)
		s.has_af = false
	}
	if s.path != "" { delete(s.path, s.alloc) }
	if s.canon_key != "" { delete(s.canon_key, s.alloc) }
	s^ = {}
}

@(private = "file")
in_place_stage_make :: proc(
	path: string,
	data: []u8,
	stage_file: bool,
	pre_digest: [sha2.DIGEST_SIZE_256]u8,
	has_pre_digest: bool,
	alloc: runtime.Allocator,
) -> (stage: In_Place_Stage, err: os.Error) {
	p_owned, perr := strings.clone(path, alloc)
	if perr != nil { return {}, perr }
	ck, ok := in_place_canon_key(p_owned, alloc)
	if !ok {
		delete(p_owned, alloc)
		return {}, runtime.Allocator_Error.Out_Of_Memory
	}
	af: Atomic_Output_File
	if stage_file {
		aerr: os.Error
		af, aerr = atomic_stage_file(p_owned, data, alloc)
		if aerr != nil {
			delete(ck, alloc)
			delete(p_owned, alloc)
			return {}, aerr
		}
	}
	return {
		path           = p_owned,
		canon_key      = ck,
		af             = af,
		has_af         = stage_file,
		pre_digest     = pre_digest,
		has_pre_digest = has_pre_digest,
		alloc          = alloc,
	}, nil
}

@(private)
in_place_stage_write :: proc(
	s: ^In_Place_Stage,
	path: string,
	data: []u8,
	pre_digest: [sha2.DIGEST_SIZE_256]u8,
	has_pre_digest: bool,
	alloc: runtime.Allocator,
) -> (err: os.Error) {
	in_place_stage_abort(s)
	s^, err = in_place_stage_make(path, data, true, pre_digest, has_pre_digest, alloc)
	return err
}

@(private)
in_place_stage_unchanged :: proc(
	s: ^In_Place_Stage,
	path: string,
	pre_digest: [sha2.DIGEST_SIZE_256]u8,
	has_pre_digest: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> bool {
	if !has_pre_digest { return true }
	in_place_stage_abort(s)
	stage, err := in_place_stage_make(path, nil, false, pre_digest, true, alloc)
	if err != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not verify %s: %s\n", path, os.error_string(err))
		}
		return false
	}
	s^ = stage
	return true
}

@(private)
in_place_batch_init :: proc(b: ^In_Place_Batch, alloc: runtime.Allocator) {
	b^ = {alloc = alloc}
	b.entries.allocator = alloc
	b.by_canon.allocator = alloc
}

@(private)
in_place_batch_abort :: proc(b: ^In_Place_Batch) {
	if b == nil { return }
	for &e in b.entries {
		if e.has_af {
			atomic_output_abort(&e.af)
			e.has_af = false
		}
	}
}

@(private)
in_place_batch_destroy :: proc(b: ^In_Place_Batch) {
	if b == nil { return }
	delete(b.by_canon)
	for &e in b.entries {
		in_place_stage_abort(&e)
	}
	delete(b.entries)
	b^ = {}
}

@(private)
in_place_batch_staged_path :: proc(b: ^In_Place_Batch, path: string, alloc: runtime.Allocator) -> string {
	if b == nil || len(b.by_canon) == 0 || path == "" || path == "-" { return "" }
	ck, ok := in_place_canon_key(path, alloc)
	if !ok { return "" }
	defer delete(ck, alloc)
	if idx, found := b.by_canon[ck]; found && idx >= 0 && idx < len(b.entries) && b.entries[idx].has_af {
		return b.entries[idx].af.tmp_path
	}
	return ""
}

@(private)
in_place_batch_adopt :: proc(b: ^In_Place_Batch, s: ^In_Place_Stage) -> bool {
	if b == nil || s == nil { return false }
	if !s.has_af && !s.has_pre_digest { return true }
	if idx, found := b.by_canon[s.canon_key]; found && idx >= 0 && idx < len(b.entries) {
		e := &b.entries[idx]
		if s.has_af {
			if e.has_af { atomic_output_abort(&e.af) }
			e.af = s.af
			e.has_af = true
			s.has_af = false
		}
		in_place_stage_abort(s)
		return true
	}
	if rerr := reserve(&b.by_canon, len(b.by_canon) + 1); rerr != nil {
		in_place_stage_abort(s)
		return false
	}
	idx := len(b.entries)
	if _, app_err := append(&b.entries, s^); app_err != nil {
		in_place_stage_abort(s)
		return false
	}
	b.by_canon[s.canon_key] = idx
	s^ = {}
	return true
}

@(private = "file")
in_place_batch_add :: proc(
	b: ^In_Place_Batch,
	path: string,
	data: []u8,
	stage_file: bool,
	pre_digest: [sha2.DIGEST_SIZE_256]u8,
	has_pre_digest: bool,
	stderr_w: io.Writer,
) -> bool {
	if b == nil { return false }
	stage, err := in_place_stage_make(path, data, stage_file, pre_digest, has_pre_digest, b.alloc)
	if err != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not write %s: %s\n", path, os.error_string(err))
		}
		return false
	}
	if !in_place_batch_adopt(b, &stage) {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not write %s: out of memory\n", path)
		}
		return false
	}
	return true
}

@(private)
in_place_batch_stage :: proc(
	b: ^In_Place_Batch,
	path: string,
	data: []u8,
	pre_digest: [sha2.DIGEST_SIZE_256]u8,
	has_pre_digest: bool,
	stderr_w: io.Writer,
) -> bool {
	return in_place_batch_add(b, path, data, true, pre_digest, has_pre_digest, stderr_w)
}

@(private)
in_place_batch_note_unchanged :: proc(
	b: ^In_Place_Batch,
	path: string,
	pre_digest: [sha2.DIGEST_SIZE_256]u8,
	has_pre_digest: bool,
	stderr_w: io.Writer,
) -> bool {
	if !has_pre_digest { return true }
	return in_place_batch_add(b, path, nil, false, pre_digest, true, stderr_w)
}

@(private)
in_place_batch_commit :: proc(b: ^In_Place_Batch, stderr_w: io.Writer, alloc: runtime.Allocator) -> (code: int, committed: int) {
	if b == nil || len(b.entries) == 0 { return EXIT_OK, 0 }
	has_any_stage := false
	for &e in b.entries {
		if e.has_af {
			has_any_stage = true
			break
		}
	}
	if !has_any_stage {
		return EXIT_OK, 0
	}
	// Verify pre-edit digests across all targets before renaming any file.
	for &e in b.entries {
		if !e.has_pre_digest { continue }
		cur_digest, is_reg, serr := sha256_file_stream(e.path, alloc)
		if serr != nil {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not verify %s: %s (aborting --in-place batch)\n", e.path, os.error_string(serr))
			}
			in_place_batch_abort(b)
			return EXIT_USAGE, 0
		}
		if !is_reg {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: not a regular file (modified concurrently; aborting --in-place batch)\n", e.path)
			}
			in_place_batch_abort(b)
			return EXIT_RUNTIME, 0
		}
		if cur_digest != e.pre_digest {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: file modified concurrently on disk; aborting --in-place batch\n", e.path)
			}
			in_place_batch_abort(b)
			return EXIT_RUNTIME, 0
		}
	}
	// Atomically rename staged files to their targets, cleaning up remaining temp files on failure.
	synced_dirs, sd_err := make(map[string]struct{}, 8, alloc)
	defer if sd_err == nil { delete(synced_dirs) }
	for &e in b.entries {
		if !e.has_af { continue }
		dir := e.af.dir
		if rerr := atomic_commit_staged(&e.af, sync_dir = sd_err != nil); rerr != nil {
			e.has_af = false
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s: %s\n", e.path, os.error_string(rerr))
			}
			in_place_batch_abort(b)
			return EXIT_USAGE, committed
		}
		e.has_af = false
		committed += 1
		if sd_err == nil && dir != "" {
			synced_dirs[dir] = {}
		}
	}
	if sd_err == nil {
		for d in synced_dirs {
			sync_parent_dir(d, alloc)
		}
	}
	b.committed = true
	return EXIT_OK, committed
}

@(private)
in_place_batch_finish :: proc(b: ^In_Place_Batch, ok: bool, worst, changed_count: ^int, stderr_w: io.Writer, alloc: runtime.Allocator) {
	if ok {
		commit_code, committed := in_place_batch_commit(b, stderr_w, alloc)
		if commit_code != EXIT_OK {
			worst^ = max(worst^, commit_code)
			changed_count^ = committed
		}
	} else {
		in_place_batch_abort(b)
		changed_count^ = 0
	}
}

@(private = "file")
write_atomic_artifact :: proc(path: string, data: []u8, tmp_prefix, label: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if err := atomic_write_impl(path, data, false, tmp_prefix, alloc); err != nil {
		if stderr_w.procedure != nil {
			if err == os.General_Error.Invalid_File {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s %s: not a regular file\n", label, path)
			} else {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s %s: %s\n", label, path, os.error_string(err))
			}
		}
		return false
	}
	return true
}

@(private)
write_plan_pin_file :: proc(path: string, data: []u8, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if path == "/dev/stdout" || path == "/dev/stderr" {
		target := os.stdout if path == "/dev/stdout" else os.stderr
		if werr := write_all_os_file(target, data); werr != nil {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write plan file %s: %s\n", path, os.error_string(werr))
			}
			return false
		}
		return true
	}
	return write_atomic_artifact(path, data, ".stury-plan-", "plan file", stderr_w, alloc)
}

@(private)
write_baseline_file :: proc(path: string, data: []u8, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	return write_atomic_artifact(path, data, ".stury-baseline-", "baseline file", stderr_w, alloc)
}

@(private)
atomic_output_open :: proc(path: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (af: Atomic_Output_File, ok: bool) {
	err: os.Error
	af, err = atomic_open_impl(path, false, true, ".stury-out-", alloc)
	if err != nil {
		if stderr_w.procedure != nil {
			if err == os.General_Error.Invalid_File {
				fmt.wprintf(stderr_w, "stury: error: Could not write output file %s: not a regular file\n", path)
			} else {
				fmt.wprintf(stderr_w, "stury: error: Could not write output file %s: %s\n", path, os.error_string(err))
			}
		}
		return {}, false
	}
	return af, true
}

@(private)
atomic_output_commit :: proc(af: ^Atomic_Output_File, stderr_w: io.Writer) -> bool {
	if err := atomic_commit_staged(af); err != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not write output file %s: %s\n", af.final_path, os.error_string(err))
		}
		return false
	}
	return true
}

@(private)
atomic_output_abort :: proc(af: ^Atomic_Output_File) {
	if af == nil { return }
	if af.file != nil {
		_ = os.close(af.file)
		af.file = nil
	}
	if af.tmp_path != "" {
		_ = os.remove(af.tmp_path)
		delete(af.tmp_path, af.alloc)
		af.tmp_path = ""
	}
}

@(private)
Plan_Pin_State :: struct {
	has_expected: bool,
	expected:     engine.Plan_Pin,
	out_path:     string,
	written:      bool,
	alloc:        runtime.Allocator,
}

@(private)
plan_pin_init :: proc(ps: ^Plan_Pin_State, o: ^Options, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	ps^ = {out_path = o.plan_out, alloc = alloc}
	if o.plan_file == "" {
		return true
	}
	raw, rok := read_path_or_stdin(o.plan_file, false, stderr_w, alloc)
	if !rok { return false }
	defer delete(raw, alloc)
	pin, pok := engine.parse_plan_pin_json(string(raw), alloc)
	if !pok {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: invalid plan file %s\n", o.plan_file)
		}
		return false
	}
	ps.expected, ps.has_expected = pin, true
	return true
}

@(private)
plan_pin_destroy :: proc(ps: ^Plan_Pin_State) {
	if ps == nil { return }
	if ps.has_expected { engine.destroy_plan_pin(&ps.expected, ps.alloc) }
	ps^ = {}
}

@(private)
plan_pin_apply :: proc(ps: ^Plan_Pin_State, dec: ^engine.Decision, stderr_w: io.Writer, alloc: runtime.Allocator, defer_write := false, stats: ^engine.Exec_Stats = nil) -> int {
	if ps == nil || dec == nil { return EXIT_OK }
	if ps.has_expected {
		diff_sb := strings.builder_make(alloc)
		defer strings.builder_destroy(&diff_sb)
		if !engine.compare_plan_pin(ps.expected, engine.plan_pin_of(dec), &diff_sb, ignore_parallel = true) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: plan mismatch: %s\n", strings.to_string(diff_sb))
			}
			return EXIT_FALSY
		}
	}
	if !defer_write && ps.out_path != "" && !ps.written {
		return plan_pin_write(ps, dec, stats, stderr_w, alloc)
	}
	return EXIT_OK
}

@(private)
plan_pin_write :: proc(ps: ^Plan_Pin_State, dec: ^engine.Decision, stats: ^engine.Exec_Stats, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if ps == nil || dec == nil || ps.out_path == "" || ps.written { return EXIT_OK }
	pin_json := engine.explain_pin_json(dec, alloc, stats)
	defer delete(pin_json, alloc)
	if !write_plan_pin_file(ps.out_path, transmute([]u8)pin_json, stderr_w, alloc) {
		return EXIT_USAGE
	}
	ps.written = true
	return EXIT_OK
}

@(private = "file")
probe_file_compression :: proc(p: string, alloc: runtime.Allocator) -> engine.Compression_Kind {
	path_comp, skip := auto_sniff_compression_policy(p, false)
	if skip {
		return .None
	}
	f, ferr := open_input_path(p, alloc)
	if ferr != nil { return .None }
	defer os.close(f)
	peek_file :: proc(raw_ctx: rawptr, off: u64, buf: []u8) -> ([]u8, bool) {
		fh := (^os.File)(raw_ctx)
		if off > u64(max(i64)) { return nil, false }
		if off > 0 {
			if _, serr := os.seek(fh, i64(off), .Start); serr != nil { return nil, false }
		}
		got := 0
		for got < 16 {
			n, _ := os.read(fh, buf[got:])
			if n <= 0 { break }
			got += n
		}
		return buf[:got], false
	}
	comp, _ := probe_compression_with(peek_file, f, allow_weak = path_comp != .None)
	return comp if comp != .None else path_comp
}

@(private)
preflight_in_place :: proc(o: ^Options, check_same_to: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if !o.in_place { return true }
	for raw_p in o.files {
		p, frag_o, _ := resolve_file_sheet_fragment(o, raw_p)
		if walk_is_unlisted(&frag_o, p) { continue }
		info, lerr := os.lstat(p, alloc)
		if lerr != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not stat %s: %s\n", p, os.error_string(lerr))
			return false
		}
		t := info.type
		os.file_info_delete(info, alloc)
		if t != .Regular {
			fmt.wprintf(stderr_w, "stury: error: %s: not a regular file (refusing --in-place on symlink or special file)\n", p)
			return false
		}
		sp, fr := detect_file_spec(&frag_o, p)
		e, _ := engine.entry_of_spec(sp)
		_, path_comp := engine.strip_compression_suffix(p)
		in_comp := engine.Compression_Kind.None
		if o.decompress != .None {
			if o.decompress != .Auto {
				in_comp = decompress_mode_to_kind(o.decompress)
			} else if !entry_skips_magic_decomp(e) || path_comp != .None {
				in_comp = probe_file_compression(p, alloc)
				if in_comp == .None {
					in_comp = path_comp
				}
			}
		}
		if in_comp != .None && o.decompress != .None {
			if o.compress == .None {
				fmt.wprintf(stderr_w, "stury: error: %s: --in-place is not supported on compressed files (pass --compress auto)\n", p)
				return false
			}
			if o.compress == .Auto && in_comp != .Gzip && in_comp != .Zstd && in_comp != .Lz4 {
				fmt.wprintf(stderr_w, "stury: error: %s: --in-place --compress auto cannot recompress %s files\n", p, engine.compression_name(in_comp))
				return false
			}
		}
		if check_same_to && o.has_to {
			if o.to_render != .None || o.to_spec != sp || o.to_framing != fr {
				fmt.wprintf(stderr_w, "stury: --in-place cannot combine with --to %s on %s\n", o.to_name, p)
				return false
			}
		}
	}
	return true
}

// Lazy cross-platform local timezone cache initialized on first timezone lookup.
@(private)
Zone_Cache :: struct {
	lock:  sync.Mutex,
	names: [dynamic]string,
	alloc: runtime.Allocator,
}

@(private)
zone_cache_init :: proc(zc: ^Zone_Cache, alloc: runtime.Allocator) {
	zc^ = {alloc = alloc}
	zc.names.allocator = alloc
}

@(private)
zone_cache_destroy :: proc(zc: ^Zone_Cache) {
	if zc == nil { return }
	for s in zc.names { delete(s, zc.alloc) }
	delete(zc.names)
	zc^ = {}
}

// CLI thread-safe allocator wrapper with optional hard byte-budget tracking.
@(private)
Locked_Allocator :: struct {
	lock:     sync.Mutex,
	inner:    runtime.Allocator,
	limit:    u64,
	used:     u64,
	exceeded: i32,
	sizes:    map[rawptr]int,
}

@(private)
locked_allocator_destroy :: proc(l: ^Locked_Allocator) {
	if l == nil { return }
	delete(l.sizes)
	l.sizes = nil
}

@(private)
locked_allocator_used :: proc(l: ^Locked_Allocator) -> u64 {
	if l == nil { return 0 }
	sync.mutex_guard(&l.lock)
	return l.used
}

@(private)
locked_allocator_of :: proc(l: ^Locked_Allocator, inner: runtime.Allocator, memory_limit: u64 = 0) -> runtime.Allocator {
	l.inner = inner
	l.limit = memory_limit
	l.used = 0
	l.exceeded = 0
	when ODIN_OS == .WASI {
		if memory_limit == 0 { return inner }
	} else {
		if memory_limit == 0 && inner.procedure == runtime.heap_allocator().procedure {
			return inner
		}
	}
	if memory_limit > 0 {
		l.sizes = make(map[rawptr]int, 64, inner)
	}
	alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		g := (^Locked_Allocator)(data)
		sync.mutex_guard(&g.lock)
		if g.limit == 0 {
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		}
		switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			req := u64(max(size, 0))
			if req > 0 && (g.used > g.limit || req > g.limit - g.used) {
				sync.atomic_store(&g.exceeded, 1)
				return nil, .Out_Of_Memory
			}
			res, err := g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
			if err == nil && len(res) > 0 {
				g.sizes[raw_data(res)] = len(res)
				g.used += u64(len(res))
			}
			return res, err
		case .Resize, .Resize_Non_Zeroed:
			prev := u64(0)
			if old_ptr != nil {
				if sz, ok := g.sizes[old_ptr]; ok {
					prev = u64(max(sz, 0))
				} else if old_size > 0 {
					prev = u64(old_size)
				}
			}
			req := u64(max(size, 0))
			if req > prev {
				delta := req - prev
				if g.used > g.limit || delta > g.limit - g.used {
					sync.atomic_store(&g.exceeded, 1)
					return nil, .Out_Of_Memory
				}
			}
			res, err := g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
			if err == nil {
				if old_ptr != nil {
					if sz, ok := g.sizes[old_ptr]; ok {
						delete_key(&g.sizes, old_ptr)
						g.used -= min(g.used, u64(max(sz, 0)))
					}
				}
				if len(res) > 0 {
					g.sizes[raw_data(res)] = len(res)
					g.used += u64(len(res))
				}
			}
			return res, err
		case .Free:
			if old_ptr != nil {
				if sz, ok := g.sizes[old_ptr]; ok {
					delete_key(&g.sizes, old_ptr)
					g.used -= min(g.used, u64(max(sz, 0)))
				}
			}
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		case .Free_All:
			clear(&g.sizes)
			g.used = 0
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		case .Query_Features, .Query_Info:
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		}
		return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
	}
	return {procedure = alloc_proc, data = l}
}
