package cli

import "base:runtime"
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

// Atomic temp-file write + sync + close + rename. When `preserve_mode` is true, `path` must already exist as a regular file.
@(private = "file")
atomic_write_impl :: proc(path: string, data: []u8, preserve_mode: bool, tmp_prefix: string, alloc: runtime.Allocator) -> os.Error {
	fmode: os.Permissions
	if info, lerr := os.lstat(path, alloc); lerr == nil {
		ftype := info.type
		fmode = info.mode
		os.file_info_delete(info, alloc)
		if ftype != .Regular {
			return os.General_Error.Invalid_File
		}
	} else if preserve_mode || (lerr != os.General_Error.Not_Exist && lerr != .Not_Exist) {
		return lerr
	}

	dir := os.dir(path)
	if dir == "" { dir = "." }
	f: ^os.File
	tmp: string
	err: os.Error
	digits: [24]u8
	perm := os.Permissions{.Read_User, .Write_User} if preserve_mode else os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}
	for _ in 0 ..< 64 {
		rv: u64
		runtime.rand_bytes((^[8]u8)(&rv)[:])
		tmp = strings.concatenate({dir, "/", tmp_prefix, strconv.write_uint(digits[:], rv, 10), ".tmp"}, alloc)
		f, err = os.open(tmp, {.Read, .Write, .Create, .Excl}, perm)
		if err != os.General_Error.Exist && err != .Exist {
			break
		}
		delete(tmp, alloc)
		tmp = ""
	}
	if err != nil || f == nil {
		if tmp != "" { delete(tmp, alloc) }
		return err
	}
	defer delete(tmp, alloc)
	err = write_all_os_file(f, data)
	if err == nil && preserve_mode {
		// Targets without file modes (such as WASI) have none to carry over.
		if cerr := os.fchmod(f, fmode); cerr != nil && cerr != io.Error.Unsupported { err = cerr }
	}
	if err == nil {
		if syerr := os.sync(f); syerr != nil && syerr != io.Error.Unsupported { err = syerr }
	}
	if close_err := os.close(f); err == nil && close_err != nil { err = close_err }
	if err == nil { err = os.rename(tmp, path) }
	if err == nil { sync_parent_dir(dir, alloc) }
	if err != nil { _ = os.remove(tmp) }
	return err
}

atomic_write_file :: proc(path: string, data: []u8, alloc: runtime.Allocator) -> os.Error {
	return atomic_write_impl(path, data, true, ".stury-", alloc)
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
Atomic_Output_File :: struct {
	file:       ^os.File,
	tmp_path:   string,
	final_path: string,
	dir:        string,
	has_mode:   bool,
	fmode:      os.Permissions,
	alloc:      runtime.Allocator,
}

@(private)
atomic_output_open :: proc(path: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (af: Atomic_Output_File, ok: bool) {
	af = {final_path = path, alloc = alloc}
	if info, lerr := os.lstat(path, alloc); lerr == nil {
		ftype := info.type
		af.fmode = info.mode
		af.has_mode = true
		os.file_info_delete(info, alloc)
		if ftype != .Regular {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write output file %s: not a regular file\n", path)
			}
			return {}, false
		}
	} else if lerr != os.General_Error.Not_Exist && lerr != .Not_Exist {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not write output file %s: %s\n", path, os.error_string(lerr))
		}
		return {}, false
	}

	dir := os.dir(path)
	if dir == "" { dir = "." }
	af.dir = dir
	f: ^os.File
	tmp: string
	err: os.Error
	digits: [24]u8
	perm := os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}
	for _ in 0 ..< 64 {
		rv: u64
		runtime.rand_bytes((^[8]u8)(&rv)[:])
		tmp = strings.concatenate({dir, "/.stury-out-", strconv.write_uint(digits[:], rv, 10), ".tmp"}, alloc)
		f, err = os.open(tmp, {.Read, .Write, .Create, .Excl}, perm)
		if err != os.General_Error.Exist && err != .Exist {
			break
		}
		delete(tmp, alloc)
		tmp = ""
	}
	if err != nil || f == nil {
		if tmp != "" { delete(tmp, alloc) }
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not write output file %s: %s\n", path, os.error_string(err))
		}
		return {}, false
	}
	af.file = f
	af.tmp_path = tmp
	return af, true
}

@(private)
atomic_output_commit :: proc(af: ^Atomic_Output_File, stderr_w: io.Writer) -> bool {
	if af == nil || af.file == nil { return true }
	err: os.Error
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
	if err == nil {
		err = os.rename(af.tmp_path, af.final_path)
	}
	if err == nil {
		sync_parent_dir(af.dir, af.alloc)
	} else {
		_ = os.remove(af.tmp_path)
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not write output file %s: %s\n", af.final_path, os.error_string(err))
		}
	}
	delete(af.tmp_path, af.alloc)
	af.tmp_path = ""
	return err == nil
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

Plan_Pin_State :: struct {
	has_expected: bool,
	expected:     engine.Plan_Pin,
	out_path:     string,
	written:      bool,
	alloc:        runtime.Allocator,
}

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

plan_pin_destroy :: proc(ps: ^Plan_Pin_State) {
	if ps == nil { return }
	if ps.has_expected { engine.destroy_plan_pin(&ps.expected, ps.alloc) }
	ps^ = {}
}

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

preflight_in_place :: proc(o: ^Options, check_same_to: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if !o.in_place { return true }
	for p in o.files {
		if walk_is_unlisted(o, p) { continue }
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
		sp, fr := detect_file_spec(o, p)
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
Zone_Cache :: struct {
	lock:  sync.Mutex,
	names: [dynamic]string,
	alloc: runtime.Allocator,
}

zone_cache_init :: proc(zc: ^Zone_Cache, alloc: runtime.Allocator) {
	zc^ = {alloc = alloc}
	zc.names.allocator = alloc
}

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
