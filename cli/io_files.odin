package cli

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:jq"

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
		if cerr := os.fchmod(f, fmode); cerr != nil { err = cerr }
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

plan_pin_apply :: proc(ps: ^Plan_Pin_State, dec: ^engine.Decision, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if ps == nil || dec == nil { return EXIT_OK }
	if ps.has_expected {
		diff_sb := strings.builder_make(alloc)
		defer strings.builder_destroy(&diff_sb)
		if !engine.compare_plan_pin(ps.expected, engine.plan_pin_of(dec), &diff_sb) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: plan mismatch: %s\n", strings.to_string(diff_sb))
			}
			return EXIT_FALSY
		}
	}
	if ps.out_path != "" && !ps.written {
		pin_json := engine.explain_pin_json(dec, alloc)
		defer delete(pin_json, alloc)
		if !write_plan_pin_file(ps.out_path, transmute([]u8)pin_json, stderr_w, alloc) {
			return EXIT_USAGE
		}
		ps.written = true
	}
	return EXIT_OK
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
		sp, _ := detect_file_spec(o, p)
		e, _ := engine.entry_of_spec(sp)
		_, path_comp := engine.strip_compression_suffix(p)
		if path_comp != .None {
			fmt.wprintf(stderr_w, "stury: error: %s: --in-place is not supported on compressed files\n", p)
			return false
		}
		if !e.binary {
			if f, ferr := open_input_path(p, alloc); ferr == nil {
				hdr: [16]u8
				n, _ := os.read(f, hdr[:])
				os.close(f)
				if n > 0 && engine.detect_compression(hdr[:n]) != .None {
					fmt.wprintf(stderr_w, "stury: error: %s: --in-place is not supported on compressed files\n", p)
					return false
				}
			}
		}
		if check_same_to && o.has_to {
			if o.to_render != .None || o.to_spec != sp {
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

@(private = "file")
intern_zone_name_locked :: proc(zc: ^Zone_Cache, raw: string) -> string {
	for s in zc.names {
		if s == raw { return s }
	}
	c := strings.clone(raw, zc.alloc)
	append(&zc.names, c)
	return c
}

when ODIN_OS == .Windows {
	foreign import win_ucrt "system:libucrt.lib"
	@(default_calling_convention = "c")
	foreign win_ucrt {
		@(link_name = "_localtime64_s")
		win_localtime64_s :: proc(tm_out: ^libc.tm, timer: ^libc.time_t) -> i32 ---
	}
	@(private = "file")
	floor_div_i64 :: proc "contextless" (a, b: i64) -> i64 {
		q := a / b
		return q - 1 if (a % b != 0 && (a < 0) != (b < 0)) else q
	}
	@(private = "file")
	floor_mod_i64 :: proc "contextless" (a, b: i64) -> i64 {
		m := a % b
		return m + b if m < 0 else m
	}
	@(private = "file")
	civil_to_unix :: proc "contextless" (y, m, d, hr, mn, sc: i64) -> i64 {
		y2 := y - 1 if m <= 2 else y
		era := floor_div_i64(y2, 400)
		yoe := y2 - era * 400
		doy := (153 * (m - 3 if m > 2 else m + 9) + 2) / 5 + d - 1
		return (era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468) * 86400 + hr * 3600 + mn * 60 + sc
	}
	@(private = "file")
	unix_to_civil :: proc "contextless" (secs: i64) -> (y, m, d, hr, mn, sc: i64) {
		z := floor_div_i64(secs, 86400)
		rem := secs - z * 86400
		hr, mn, sc = rem / 3600, (rem % 3600) / 60, rem % 60
		z += 719468
		era := floor_div_i64(z, 146097)
		doe := z - era * 146097
		yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
		y = yoe + era * 400
		doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
		mp := (5 * doy + 2) / 153
		d = doy - (153 * mp + 2) / 5 + 1
		m = mp + (3 if mp < 10 else -9)
		if m <= 2 { y += 1 }
		return
	}
} else {
	when ODIN_OS == .Darwin {
		foreign import pos_libc "system:System"
	} else {
		foreign import pos_libc "system:c"
	}
	when ODIN_OS == .NetBSD {
		@(private = "file")
		LLOCALTIME_R :: "__localtime_r50"
	} else {
		@(private = "file")
		LLOCALTIME_R :: "localtime_r"
	}
	@(default_calling_convention = "c")
	foreign pos_libc {
		@(link_name = LLOCALTIME_R)
		posix_localtime_r :: proc(timer: ^libc.time_t, result: ^libc.tm) -> ^libc.tm ---
	}
}

local_zone_at :: proc(data: rawptr, secs: i64) -> (jq.Zone, bool) {
	zc := (^Zone_Cache)(data)
	if zc == nil { return {offset = 0, name = "UTC"}, true }
	sync.mutex_guard(&zc.lock)
	when ODIN_OS == .Windows {
		WIN_MAX_TIME :: i64(32535215999)
		query_secs := secs
		if query_secs < 0 || query_secs > WIN_MAX_TIME {
			y, m, d, hr, mn, sc := unix_to_civil(secs)
			is_leap := y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
			jan1_wd := floor_mod_i64(floor_div_i64(civil_to_unix(y, 1, 1, 0, 0, 0), 86400) + 4, 7)
			eq_y := i64(1996)
			for cand := i64(1996); cand <= 2023; cand += 1 {
				if (cand % 4 == 0) == is_leap && floor_mod_i64(floor_div_i64(civil_to_unix(cand, 1, 1, 0, 0, 0), 86400) + 4, 7) == jan1_wd {
					eq_y = cand
					break
				}
			}
			query_secs = civil_to_unix(eq_y, m, d, hr, mn, sc)
		}
		t := libc.time_t(query_secs)
		tm_buf: libc.tm
		if win_localtime64_s(&tm_buf, &t) != 0 { return {}, false }
		local_secs := civil_to_unix(i64(tm_buf.tm_year) + 1900, i64(tm_buf.tm_mon) + 1, i64(tm_buf.tm_mday), i64(tm_buf.tm_hour), i64(tm_buf.tm_min), i64(tm_buf.tm_sec))
		zbuf: [64]u8
		zn := int(libc.strftime(raw_data(zbuf[:]), len(zbuf), "%Z", &tm_buf))
		zstr := intern_zone_name_locked(zc, string(zbuf[:zn])) if zn > 0 else "UTC"
		return {offset = local_secs - query_secs, name = zstr}, true
	} else {
		t := libc.time_t(secs)
		tm_buf: libc.tm
		if posix_localtime_r(&t, &tm_buf) == nil { return {}, false }
		zstr := "UTC"
		if tm_buf.tm_zone != nil {
			if zs := string(cstring(tm_buf.tm_zone)); zs != "" {
				zstr = intern_zone_name_locked(zc, zs)
			}
		}
		return {offset = i64(tm_buf.tm_gmtoff), name = zstr}, true
	}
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
locked_allocator_of :: proc(l: ^Locked_Allocator, inner: runtime.Allocator, memory_limit: u64 = 0) -> runtime.Allocator {
	l.inner = inner
	l.limit = memory_limit
	l.used = 0
	l.exceeded = 0
	if memory_limit == 0 && inner.procedure == runtime.heap_allocator().procedure {
		return inner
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
