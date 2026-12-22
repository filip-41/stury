package host_test

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "stury:host"
import "stury:lib/core/tape"
import "stury:testkit/util"

@(private = "file")
make_store_tmp_dir :: proc(t: ^testing.T) -> string {
	base, err := os.temp_dir(context.allocator)
	if err != nil || len(base) == 0 {
		delete(base)
		base = strings.clone("/tmp")
	}
	defer delete(base)
	for _ in 0 ..< 64 {
		rv: u64
		runtime.rand_bytes((^[8]u8)(&rv)[:])
		cand, jerr := filepath.join({base, fmt.tprintf("stury-host-sio-%d-%x", os.get_pid(), rv)}, context.allocator)
		testing.expect(t, jerr == nil)
		if !os.exists(cand) {
			if os.make_directory(cand) == nil {
				return cand
			}
		}
		delete(cand)
	}
	testing.fail(t)
	return ""
}

@(test)
os_store_io_basic_ops_and_lock_invariants :: proc(t: ^testing.T) {
	util.deadline(t)

	dir := make_store_tmp_dir(t)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	sio: host.OS_Store_IO
	vt, ierr := host.os_store_io_init(&sio, dir, runtime.heap_allocator())
	testing.expect_value(t, ierr, tape.Store_IO_Error.None)
	defer host.os_store_io_destroy(&sio)

	testing.expect_value(t, vt.mkdir_all(vt.ctx, "blobs"), tape.Store_IO_Error.None)
	testing.expect_value(t, vt.mkdir_all(vt.ctx, "indexes"), tape.Store_IO_Error.None)

	// Exclusive lock creates LOCK and never unlinks it.
	tok, lerr := vt.lock_exclusive(vt.ctx)
	testing.expect_value(t, lerr, tape.Store_IO_Error.None)
	testing.expect_value(t, vt.unlock(vt.ctx, tok), tape.Store_IO_Error.None)

	// Removing LOCK (any case) is refused.
	testing.expect_value(t, vt.remove(vt.ctx, "LOCK"), tape.Store_IO_Error.Permission)
	testing.expect_value(t, vt.remove(vt.ctx, "lock"), tape.Store_IO_Error.Permission)

	// write_new writes immutable file and rejects overwrite with Already_Exists.
	testing.expect_value(t, vt.write_new(vt.ctx, "blobs/1.1.bstury", transmute([]u8)string("hello")), tape.Store_IO_Error.None)
	testing.expect_value(t, vt.write_new(vt.ctx, "blobs/1.1.bstury", transmute([]u8)string("dup")), tape.Store_IO_Error.Already_Exists)

	// write_atomic replaces target cleanly.
	testing.expect_value(t, vt.write_atomic(vt.ctx, "manifest.stdb", transmute([]u8)string("v1")), tape.Store_IO_Error.None)
	testing.expect_value(t, vt.write_atomic(vt.ctx, "manifest.stdb", transmute([]u8)string("version-2")), tape.Store_IO_Error.None)

	raw, rerr := vt.read_file(vt.ctx, "manifest.stdb", context.allocator)
	testing.expect_value(t, rerr, tape.Store_IO_Error.None)
	defer delete(raw)
	testing.expect_value(t, string(raw), "version-2")

	st, serr := vt.stat_path(vt.ctx, "manifest.stdb")
	testing.expect_value(t, serr, tape.Store_IO_Error.None)
	testing.expect(t, st.exists && !st.is_dir && st.size == 9)

	entries, derr := vt.list_dir(vt.ctx, "blobs", context.allocator)
	testing.expect_value(t, derr, tape.Store_IO_Error.None)
	defer tape.destroy_store_dir_entries(entries, context.allocator)
	testing.expect_value(t, len(entries), 1)
	testing.expect_value(t, entries[0].name, "1.1.bstury")

	testing.expect_value(t, vt.remove(vt.ctx, "blobs/1.1.bstury"), tape.Store_IO_Error.None)
	st2, _ := vt.stat_path(vt.ctx, "blobs/1.1.bstury")
	testing.expect(t, !st2.exists)

	// Traversal paths rejected.
	testing.expect_value(t, vt.write_new(vt.ctx, "../escape", nil), tape.Store_IO_Error.Invalid_Path)
}

@(test)
os_store_io_concurrent_readers_and_writer :: proc(t: ^testing.T) {
	util.deadline(t)

	dir := make_store_tmp_dir(t)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	sio: host.OS_Store_IO
	vt, ierr := host.os_store_io_init(&sio, dir, runtime.heap_allocator())
	testing.expect_value(t, ierr, tape.Store_IO_Error.None)
	defer host.os_store_io_destroy(&sio)

	testing.expect_value(t, vt.write_atomic(vt.ctx, "manifest.stdb", transmute([]u8)string("gen:0")), tape.Store_IO_Error.None)

	Shared :: struct {
		vt:           tape.Store_IO,
		writer_done:  i32,
		bad_reads:    i32,
		good_reads:   i32,
		writes_ok:    i32,
	}
	sh := Shared{vt = vt}

	writer_proc :: proc(arg: rawptr) {
		s := (^Shared)(arg)
		buf: [32]u8
		for i in 1 ..= 25 {
			tok, lerr := s.vt.lock_exclusive(s.vt.ctx)
			if lerr != .None {
				sync.atomic_add(&s.bad_reads, 1)
				break
			}
			msg := fmt.bprintf(buf[:], "gen:%d", i)
			if s.vt.write_atomic(s.vt.ctx, "manifest.stdb", transmute([]u8)msg) == .None {
				sync.atomic_add(&s.writes_ok, 1)
			} else {
				sync.atomic_add(&s.bad_reads, 1)
			}
			_ = s.vt.unlock(s.vt.ctx, tok)
		}
		sync.atomic_store(&s.writer_done, 1)
	}

	reader_proc :: proc(arg: rawptr) {
		s := (^Shared)(arg)
		for sync.atomic_load(&s.writer_done) == 0 {
			tok, lerr := s.vt.lock_shared(s.vt.ctx)
			if lerr != .None {
				sync.atomic_add(&s.bad_reads, 1)
				break
			}
			data, rerr := s.vt.read_file(s.vt.ctx, "manifest.stdb", context.allocator)
			_ = s.vt.unlock(s.vt.ctx, tok)
			if rerr != .None || !strings.has_prefix(string(data), "gen:") {
				sync.atomic_add(&s.bad_reads, 1)
			} else {
				sync.atomic_add(&s.good_reads, 1)
			}
			delete(data)
		}
	}

	wt := thread.create_and_start_with_data(&sh, writer_proc)
	rt1 := thread.create_and_start_with_data(&sh, reader_proc)
	rt2 := thread.create_and_start_with_data(&sh, reader_proc)
	thread.join(wt); thread.destroy(wt)
	thread.join(rt1); thread.destroy(rt1)
	thread.join(rt2); thread.destroy(rt2)

	testing.expect_value(t, sh.bad_reads, i32(0))
	testing.expect_value(t, sh.writes_ok, i32(25))
}

@(test)
os_store_io_readonly_lock_shared :: proc(t: ^testing.T) {
	util.deadline(t)

	when ODIN_OS != .Windows {
		dir := make_store_tmp_dir(t)
		defer {
			_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
			lock_p, _ := filepath.join({dir, "LOCK"}, context.allocator)
			if len(lock_p) > 0 {
				_ = os.chmod(lock_p, {.Read_User, .Write_User})
				delete(lock_p)
			}
			_ = os.remove_all(dir)
			delete(dir)
		}

		sio: host.OS_Store_IO
		vt, ierr := host.os_store_io_init(&sio, dir, runtime.heap_allocator())
		testing.expect_value(t, ierr, tape.Store_IO_Error.None)
		defer host.os_store_io_destroy(&sio)

		// Create LOCK file and manifest, then make LOCK and dir read-only.
		tok0, lerr0 := vt.lock_exclusive(vt.ctx)
		testing.expect_value(t, lerr0, tape.Store_IO_Error.None)
		testing.expect_value(t, vt.unlock(vt.ctx, tok0), tape.Store_IO_Error.None)

		lock_p, jerr := filepath.join({dir, "LOCK"}, context.allocator)
		testing.expect(t, jerr == nil)
		defer delete(lock_p)
		testing.expect(t, os.chmod(lock_p, {.Read_User, .Read_Group, .Read_Other}) == nil)
		testing.expect(t, os.chmod(dir, {.Read_User, .Execute_User}) == nil)

		// lock_shared must succeed on read-only LOCK + read-only store directory!
		tok_ro, lerr_ro := vt.lock_shared(vt.ctx)
		testing.expect_value(t, lerr_ro, tape.Store_IO_Error.None)
		testing.expect_value(t, vt.unlock(vt.ctx, tok_ro), tape.Store_IO_Error.None)
	}
}
