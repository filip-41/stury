package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "stury:engine"
import "stury:lib/core/tape"

MMAP_MIN_BYTES :: 16 * 1024

Input_Backing :: enum u8 {
	Borrowed,
	Heap,
	Mapped,
}

Input_View :: struct {
	data:       []u8,
	backing:    Input_Backing,
	compressed: engine.Compression_Kind,
	data_err:   bool,
	map_handle: rawptr,
	alloc:      runtime.Allocator,
}

input_view_release :: proc(v: ^Input_View) {
	if v == nil { return }
	switch v.backing {
	case .Borrowed:
	case .Heap:
		delete(v.data, v.alloc)
	case .Mapped:
		unmap_readonly_file(v.data, v.map_handle)
	}
	v^ = {}
}

// Persistent record iterator wrapping `tape.records_find` across a buffer slice.
Rec_Loop :: struct {
	recs:     ^tape.Records,
	src:      []u8,
	sp:       engine.Spec,
	display:  string,
	stderr_w: io.Writer,
	buf:      [64]tape.Record,
	ans:      [64]tape.Span_Answer,
	n, i:     int,
	open_err: tape.Error,
	tail_err: tape.Error,
	alloc:    runtime.Allocator,
}

rec_loop_open :: proc(src: []u8, sp: engine.Spec, fr: engine.Framing, ro: tape.Options, skip_bad: bool, display: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (Rec_Loop, bool) {
	tf, _ := engine.to_tape_framing(fr)
	open_ro := ro
	if e, ok := engine.entry_of_spec(sp); ok && e.format != nil && !tape.path_dups(e.format, open_ro) {
		open_ro.dups = .Default
	}
	recs, rerr := engine.records_open(src, sp, tf, open_ro, nil, alloc)
	if rerr != nil {
		if stderr_w.procedure != nil {
			_ = print_tape_error(stderr_w, display, rerr, src, sp)
		}
		return {open_err = rerr}, false
	}
	recs.skip_bad = skip_bad
	return {recs = recs, src = src, sp = sp, display = display, stderr_w = stderr_w, alloc = alloc}, true
}

rec_loop_next :: proc(it: ^Rec_Loop) -> (rec: []u8, rinfo: tape.Record, err: tape.Error, has: bool) {
	if it.recs == nil { return nil, {}, nil, false }
	if it.i >= it.n {
		it.i = 0
		it.n = tape.records_find(it.recs, nil, it.buf[:], it.ans[:], {}, it.alloc)
		if it.n == 0 {
			it.tail_err = it.recs.err
			if it.tail_err != nil && it.stderr_w.procedure != nil {
				_ = print_tape_error(it.stderr_w, it.display, it.tail_err, it.src, it.sp)
			}
			return nil, {}, nil, false
		}
	}
	r := it.buf[it.i]
	it.i += 1
	return it.src[r.lo:r.hi], r, r.err, true
}

rec_loop_close :: proc(it: ^Rec_Loop) {
	if it.recs != nil {
		tape.destroy_records(it.recs)
		it.recs = nil
	}
}

@(private)
open_readable_file :: proc(path: string, allow_stdin: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> (f: ^os.File, close_f: bool, size_hint: int, is_regular: bool, ok: bool) {
	if allow_stdin && path == "-" {
		f = os.stdin
	} else {
		ferr: os.Error
		f, ferr = open_input_path(path, alloc)
		if ferr != nil {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not open %s: %s\n", path, format_os_error(ferr))
			}
			return nil, false, 0, false, false
		}
		close_f = true
	}
	if fi, serr := os.fstat(f, alloc); serr == nil {
		defer os.file_info_delete(fi, alloc)
		if fi.type == .Directory {
			if close_f { os.close(f) }
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: Is a directory\n", path)
			}
			return nil, false, 0, false, false
		}
		if fi.type == .Regular {
			is_regular = true
			if fi.size > 0 && fi.size <= i64(max(int)) {
				size_hint = int(fi.size)
			}
		}
	}
	return f, close_f, size_hint, is_regular, true
}

@(private)
stdin_is_regular :: proc(alloc: runtime.Allocator) -> bool {
	if fi, serr := os.fstat(os.stdin, alloc); serr == nil {
		is_reg := fi.type == .Regular
		os.file_info_delete(fi, alloc)
		return is_reg
	}
	return false
}

@(private)
read_open_file_heap :: proc(f: ^os.File, path: string, size_hint: int, stderr_w: io.Writer, alloc: runtime.Allocator, max_bytes: u64 = 0, budget_exceeded: ^bool = nil) -> ([]u8, bool) {
	if max_bytes > 0 && size_hint > 0 && u64(size_hint) > max_bytes {
		if budget_exceeded != nil { budget_exceeded^ = true }
		return nil, false
	}
	cap_hint := min(size_hint, 1 << 30) if size_hint > 0 else 4096
	if max_bytes > 0 {
		if u64(cap_hint) > max_bytes {
			cap_hint = int(max_bytes)
		}
	} else if size_hint > 0 && cap_hint < (1 << 30) {
		// Reserve 1 extra byte so exact-sized regular files hit EOF on the second read without reallocating.
		cap_hint += 1
	}
	buf, berr := make([dynamic]u8, 0, cap_hint, alloc)
	if berr != nil {
		if budget_exceeded != nil && max_bytes > 0 { budget_exceeded^ = true }
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not read %s: out of memory\n", path)
		}
		return nil, false
	}
	for {
		old_len := len(buf)
		want := 65536
		if max_bytes > 0 {
			if u64(old_len) >= max_bytes {
				probe: [1]u8
				n, err := os.read(f, probe[:])
				if n > 0 {
					if budget_exceeded != nil { budget_exceeded^ = true }
					delete(buf)
					return nil, false
				}
				if err != nil {
					if err == io.Error.EOF || err == os.General_Error.Broken_Pipe { break }
					if stderr_w.procedure != nil {
						fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", path, os.error_string(err))
					}
					delete(buf)
					return nil, false
				}
				break
			}
			want = int(min(u64(65536), max_bytes - u64(old_len)))
		} else if size_hint > old_len {
			want = clamp(size_hint - old_len, 65536, 1 << 20)
		} else if size_hint > 0 && cap(buf) > old_len {
			want = cap(buf) - old_len
		}
		if rerr := non_zero_reserve(&buf, old_len + want); rerr != nil {
			if budget_exceeded != nil && max_bytes > 0 { budget_exceeded^ = true }
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: out of memory\n", path)
			}
			delete(buf)
			return nil, false
		}
		n, err := os.read(f, raw_data(buf)[old_len:old_len + want])
		if n > 0 {
			non_zero_resize(&buf, old_len + n)
		}
		if err != nil {
			if err == io.Error.EOF || err == os.General_Error.Broken_Pipe { break }
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", path, os.error_string(err))
			}
			delete(buf)
			return nil, false
		}
		if n == 0 { break }
	}
	return buf[:], true
}

read_path_or_stdin :: proc(path: string, allow_stdin: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> ([]u8, bool) {
	f, close_f, size_hint, _, ok := open_readable_file(path, allow_stdin, stderr_w, alloc)
	if !ok { return nil, false }
	defer if close_f { os.close(f) }
	return read_open_file_heap(f, path, size_hint, stderr_w, alloc)
}

@(private)
decompress_input_dyn :: proc(comp: engine.Compression_Kind, src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (buf: [dynamic]u8, ok: bool) {
	buf = make([dynamic]u8, alloc)
	derr := engine.decompress_into(&buf, comp, src, {max_output = max_memory}, alloc)
	if derr == .None {
		return buf, true
	}
	delete(buf)
	if stderr_w.procedure != nil {
		cname := engine.compression_name(comp)
		switch derr {
		case .None:
		case .Limit_Exceeded:
			fmt.wprintf(stderr_w, "stury: error: %s: compressed input exceeds memory limit\n", disp)
		case .Out_Of_Memory:
			fmt.wprintf(stderr_w, "stury: error: %s: out of memory decompressing %s input\n", disp, cname)
		case .Unsupported:
			fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s)\n", disp, cname)
		case .Invalid:
			fmt.wprintf(stderr_w, "stury: error: %s: invalid %s input\n", disp, cname)
		}
	}
	return nil, false
}

@(private = "file")
decompress_input_slice :: proc(comp: engine.Compression_Kind, src: []u8, disp: string, max_memory: u64, stderr_w: io.Writer, alloc: runtime.Allocator) -> (out: []u8, ok: bool) {
	buf, dok := decompress_input_dyn(comp, src, disp, max_memory, stderr_w, alloc)
	if !dok {
		return nil, false
	}
	shrink(&buf)
	return buf[:], true
}

// Reads `path` (or stdin for `"-"`) into an `Input_View`. Regular files >= `MMAP_MIN_BYTES` are
// memory-mapped read-only when `allow_mmap` is true, falling back to heap reads for stdin,
// pipes, small/empty files, `--in-place` targets, compressed files, or non-mappable descriptors.
read_input_view :: proc(
	path: string,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	allow_mmap := true,
	max_memory: u64 = 0,
	allow_compressed := true,
	is_binary := false,
) -> (view: Input_View, ok: bool) {
	_, path_comp := engine.strip_compression_suffix(path)
	check_comp := allow_compressed && !(is_binary && path_comp == .None)
	finish_view :: proc(v: ^Input_View, path: string, max_memory: u64, check_comp: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
		if !check_comp || len(v.data) == 0 {
			return true
		}
		comp := engine.detect_compression(v.data)
		if comp == .None {
			return true
		}
		disp := "<stdin>" if path == "-" else path
		if comp != .Gzip && comp != .Zstd {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s)\n", disp, engine.compression_name(comp))
			}
			input_view_release(v)
			v.data_err = true
			return false
		}
		decomp, dok := decompress_input_slice(comp, v.data, disp, max_memory, stderr_w, alloc)
		input_view_release(v)
		if !dok {
			v.data_err = true
			return false
		}
		v^ = {data = decomp, backing = .Heap, compressed = comp, alloc = alloc}
		return true
	}

	if path == "-" {
		if sb, has := stdin_override.?; has {
			view = {data = sb, backing = .Borrowed, alloc = alloc}
			if !finish_view(&view, path, max_memory, check_comp, stderr_w, alloc) {
				return view, false
			}
			return view, true
		}
	}
	f, close_f, size_hint, is_regular, fok := open_readable_file(path, true, stderr_w, alloc)
	if !fok { return {}, false }
	defer if close_f { os.close(f) }

	if allow_mmap && path_comp == .None && close_f && is_regular && size_hint >= MMAP_MIN_BYTES {
		if mapped, mh, mok := map_readonly_file(f, size_hint); mok {
			view = {data = mapped, backing = .Mapped, map_handle = mh, alloc = alloc}
			if !finish_view(&view, path, max_memory, check_comp, stderr_w, alloc) {
				return view, false
			}
			return view, true
		}
	}
	exceeded := false
	b, rok := read_open_file_heap(f, path, size_hint, stderr_w, alloc, max_bytes = max_memory, budget_exceeded = &exceeded)
	if !rok {
		if exceeded {
			if stderr_w.procedure != nil {
				disp := "<stdin>" if path == "-" else path
				fmt.wprintf(stderr_w, "stury: error: %s: input exceeds memory limit\n", disp)
			}
			view.data_err = true
		}
		return view, false
	}
	view = {data = b, backing = .Heap, alloc = alloc}
	if !finish_view(&view, path, max_memory, check_comp, stderr_w, alloc) {
		return view, false
	}
	return view, true
}
