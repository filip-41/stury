package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"

MMAP_MIN_BYTES :: 16 * 1024
@(private)
MMAP_RELEASE_STEP :: u64(8 << 20)

Input_Backing :: enum u8 {
	Borrowed,
	Heap,
	Mapped,
}

// Coordinator-thread helper releasing consumed page-aligned prefixes of a `.Mapped` `Input_View`.
@(private)
Mmap_Releaser :: struct {
	data:     []u8,
	released: u64,
	mu:       ^sync.Mutex,
	restored: bool,
}

@(private)
mmap_releaser_init :: proc "contextless" (v: ^Input_View) -> Mmap_Releaser {
	if v == nil || v.backing != .Mapped || len(v.data) == 0 {
		return {}
	}
	return {data = v.data}
}

@(private)
mmap_releaser_cb :: proc(ctx: rawptr, upto: u64) {
	r := (^Mmap_Releaser)(ctx)
	if r == nil || len(r.data) == 0 {
		return
	}
	release_readonly_file_prefix(r.data, &r.released, upto)
}

@(private)
mmap_releaser_ensure_readable :: proc(r: ^Mmap_Releaser) {
	if r == nil || len(r.data) == 0 || r.released == 0 {
		return
	}
	if r.mu != nil { sync.mutex_lock(r.mu) }
	defer if r.mu != nil { sync.mutex_unlock(r.mu) }
	if !r.restored {
		restore_readonly_file_prefix(r.data, r.released)
		r.restored = true
	}
}

@(private)
mmap_releaser_restore :: proc(r: ^Mmap_Releaser) {
	if r == nil || len(r.data) == 0 || r.released == 0 {
		return
	}
	restore_readonly_file_prefix(r.data, r.released)
	r.released = 0
	r.data = nil
}

@(private)
Input_View :: struct {
	data:          []u8,
	backing:       Input_Backing,
	compressed:    engine.Compression_Kind,
	orig_encoding: engine.Encoding,
	orig_had_bom:   bool,
	transcoded:     bool,
	data_err:       bool,
	has_pre_digest: bool,
	pre_digest:     [32]u8,
	map_handle:     rawptr,
	xinclude_map:   [dynamic]engine.Xinclude_Span,
	alloc:          runtime.Allocator,
}

input_view_release :: proc(v: ^Input_View) {
	if v == nil { return }
	if len(v.xinclude_map) > 0 || v.xinclude_map.allocator.procedure != nil {
		engine.destroy_xinclude_source_map(&v.xinclude_map, v.alloc)
	}
	switch v.backing {
	case .Borrowed:
	case .Heap:
		delete(v.data, v.alloc)
	case .Mapped:
		unmap_readonly_file(v.data, v.map_handle)
	}
	v^ = {}
}

// Persistent record iterator wrapping `tape.records_next` across a buffer slice.
@(private)
Rec_Loop :: struct {
	recs:       ^tape.Records,
	src:        []u8,
	sp:         engine.Spec,
	display:    string,
	stderr_w:   io.Writer,
	buf:        [64]tape.Record,
	n, i:       int,
	open_err:    tape.Error,
	tail_err:    tape.Error,
	no_snippet:   bool,
	line_offset:  i64,
	is_bstury:    bool,
	next_doc_idx: u32,
	last_doc_idx: u32,
	alloc:        runtime.Allocator,
}

@(private)
rec_loop_open :: proc(src: []u8, sp: engine.Spec, fr: engine.Framing, ro: tape.Options, skip_bad: bool, display: string, stderr_w: io.Writer, alloc: runtime.Allocator, no_snippet := false, line_offset: i64 = 0, allow_bom := true) -> (Rec_Loop, bool) {
	tf, _ := engine.to_tape_framing(fr)
	open_ro := ro
	is_bstury := false
	if e, ok := engine.entry_of_spec(sp); ok {
		is_bstury = e.family == .Bstury
		if e.format != nil && !tape.validate_dups(e.format, open_ro) {
			open_ro.dups = .Last
		}
	}
	recs, rerr := engine.records_open(src, sp, tf, open_ro, nil, alloc)
	if rerr != nil {
		if stderr_w.procedure != nil {
			_ = print_tape_error(stderr_w, display, rerr, src, sp, no_snippet = no_snippet, line_offset = line_offset)
		}
		return {open_err = rerr}, false
	}
	if !allow_bom && recs.pos > 0 {
		recs.pos = 0
	}
	recs.skip_bad = skip_bad
	return {recs = recs, src = src, sp = sp, display = display, stderr_w = stderr_w, no_snippet = no_snippet, line_offset = line_offset, is_bstury = is_bstury, alloc = alloc}, true
}

@(private)
rec_loop_next :: proc(it: ^Rec_Loop) -> (rec: []u8, rinfo: tape.Record, err: tape.Error, has: bool) {
	if it.recs == nil { return nil, {}, nil, false }
	if it.i >= it.n {
		it.i = 0
		it.n = tape.records_next(it.recs, it.buf[:], it.alloc)
		if it.n == 0 {
			it.tail_err = it.recs.err
			if it.tail_err != nil && it.stderr_w.procedure != nil {
				_ = print_tape_error(it.stderr_w, it.display, it.tail_err, it.src, it.sp, no_snippet = it.no_snippet, line_offset = it.line_offset)
			}
			return nil, {}, nil, false
		}
	}
	r := it.buf[it.i]
	it.i += 1
	it.last_doc_idx = it.next_doc_idx
	it.next_doc_idx += 1
	return nil if it.is_bstury else it.src[r.lo:r.hi], r, r.err, true
}

@(private)
rec_loop_build_doc :: proc(it: ^Rec_Loop, rec: []u8, ro: tape.Options, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
	if it.is_bstury {
		return engine.bstury_build_at(it.src, it.last_doc_idx, ro, alloc)
	}
	return engine.build(rec, it.sp, ro, alloc)
}

@(private)
rec_loop_close :: proc(it: ^Rec_Loop) {
	if it.recs != nil {
		tape.destroy_records(it.recs)
		it.recs = nil
	}
}

@(private = "file")
first_non_ws_byte :: proc "contextless" (src: []u8, strip_bom := false) -> (u8, bool) {
	i := 3 if (strip_bom && has_utf8_bom(src)) else 0
	for b in src[i:] {
		if b != ' ' && b != '\t' && b != '\r' && b != '\n' { return b, true }
	}
	return 0, false
}

// Checks RFC 7464 leading RS (0x1E) framing on non-empty input bytes (skipping optional UTF-8 BOM and ASCII whitespace).
@(private)
seq_has_valid_leading_rs :: proc "contextless" (src: []u8) -> bool {
	b, ok := first_non_ws_byte(src, strip_bom = true)
	return !ok || b == 0x1e
}

// Stateful streaming check for RFC 7464 leading RS (0x1E) across arbitrary chunk boundaries
// (after any leading UTF-8 BOM has already been stripped from the stream).
@(private)
seq_check_leading_rs_chunk :: proc "contextless" (chunk: []u8, seen_rs: ^bool) -> bool {
	if seen_rs^ { return true }
	b, ok := first_non_ws_byte(chunk)
	if !ok { return true }
	if b == 0x1e { seen_rs^ = true; return true }
	return false
}

@(private)
report_seq_missing_rs :: proc(stderr_w: io.Writer, disp: string) -> int {
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: error (%s): --seq requires RFC 7464 JSON text sequences starting with ASCII RS (0x1E); input does not start with 0x1E (use --skip-bad to ignore leading non-RS data, or omit --seq for JSON/NDJSON)\n", disp)
	}
	return EXIT_USAGE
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
		return read_heap_alloc_failed(nil, path, stderr_w, budget_exceeded, max_bytes)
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
					return read_heap_read_failed(&buf, path, err, stderr_w)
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
			return read_heap_alloc_failed(&buf, path, stderr_w, budget_exceeded, max_bytes)
		}
		n, err := os.read(f, raw_data(buf)[old_len:old_len + want])
		if n > 0 {
			non_zero_resize(&buf, old_len + n)
		}
		if err != nil {
			if err == io.Error.EOF || err == os.General_Error.Broken_Pipe { break }
			return read_heap_read_failed(&buf, path, err, stderr_w)
		}
		if n == 0 { break }
	}
	return buf[:], true
}

@(private = "file", optimization_mode = "favor_size")
read_heap_alloc_failed :: proc(buf: ^[dynamic]u8, path: string, stderr_w: io.Writer, budget_exceeded: ^bool, max_bytes: u64) -> ([]u8, bool) {
	if budget_exceeded != nil && max_bytes > 0 {
		budget_exceeded^ = true
	} else if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: error: Could not read %s: out of memory\n", path)
	}
	if buf != nil { delete(buf^) }
	return nil, false
}

@(private = "file", optimization_mode = "favor_size")
read_heap_read_failed :: proc(buf: ^[dynamic]u8, path: string, err: os.Error, stderr_w: io.Writer) -> ([]u8, bool) {
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", path, os.error_string(err))
	}
	if buf != nil { delete(buf^) }
	return nil, false
}

@(private = "file")
read_open_file_budgeted :: proc(f: ^os.File, open_path, disp_path: string, size_hint: int, stderr_w: io.Writer, alloc: runtime.Allocator, max_memory: u64) -> (data: []u8, ok: bool, exceeded: bool) {
	data, ok = read_open_file_heap(f, open_path, size_hint, stderr_w, alloc, max_bytes = max_memory, budget_exceeded = &exceeded)
	if !ok && exceeded && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: budget exceeded (%s): input exceeds memory limit (--max-memory)\n", "<stdin>" if disp_path == "-" else disp_path)
	}
	return
}

@(private)
read_path_or_stdin :: proc(path: string, allow_stdin: bool, stderr_w: io.Writer, alloc: runtime.Allocator, max_memory: u64 = 0) -> ([]u8, bool) {
	f, close_f, size_hint, _, ok := open_readable_file(path, allow_stdin, stderr_w, alloc)
	if !ok { return nil, false }
	defer if close_f { os.close(f) }
	data, rok, _ := read_open_file_budgeted(f, path, path, size_hint, stderr_w, alloc, max_memory)
	return data, rok
}

@(private)
decompress_mode_to_kind :: proc "contextless" (m: Decompress_Mode) -> engine.Compression_Kind {
	switch m {
	case .Auto, .None: return .None
	case .Gzip:        return .Gzip
	case .Zstd:        return .Zstd
	case .Zlib:        return .Zlib
	case .Lz4:         return .Lz4
	case .Bzip2:       return .Bzip2
	case .Xz:          return .Xz
	}
	return .None
}

@(private)
compress_mode_to_kind :: proc "contextless" (m: Compress_Mode) -> engine.Compression_Kind {
	switch m {
	case .None, .Auto: return .None
	case .Gzip:        return .Gzip
	case .Zstd:        return .Zstd
	case .Lz4:         return .Lz4
	}
	return .None
}

@(private)
compress_opts_of :: proc "contextless" (o: ^Options, comp: engine.Compression_Kind) -> engine.Compress_Options {
	level := 0
	if o != nil && o.compress_level > 0 {
		level = o.compress_level
	} else {
		#partial switch comp {
		case .Zstd: level = 3
		case .Gzip: level = 6
		}
	}
	return {
		level     = level,
		zstd_dict = o.zstd_dict if (o != nil && comp == .Zstd) else nil,
	}
}

@(private)
decompress_input_dyn :: proc(
	comp: engine.Compression_Kind,
	src: []u8,
	disp: string,
	max_memory: u64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	zstd_dict: ^engine.Zstd_Dict = nil,
	no_ratio_cap := false,
) -> (buf: [dynamic]u8, ok: bool) {
	buf = make([dynamic]u8, alloc)
	detail := ""
	derr := engine.decompress_into(&buf, comp, src, {max_output = max_memory, no_ratio_cap = no_ratio_cap, zstd_dict = zstd_dict}, alloc, &detail)
	if derr == .None {
		return buf, true
	}
	delete(buf)
	if stderr_w.procedure != nil {
		cname := engine.compression_name(comp)
		switch derr {
		case .None:
		case .Limit_Exceeded:
			if detail != "" {
				fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s\n", disp, detail)
			} else {
				fmt.wprintf(stderr_w, "stury: budget exceeded (%s): compressed input exceeds memory limit (--max-memory)\n", disp)
			}
		case .Out_Of_Memory:
			fmt.wprintf(stderr_w, "stury: error: %s: out of memory decompressing %s input\n", disp, cname)
		case .Unsupported:
			if detail != "" {
				fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s: %s)\n", disp, cname, detail)
			} else {
				fmt.wprintf(stderr_w, "stury: error: %s: compressed input not supported (%s)\n", disp, cname)
			}
		case .Invalid:
			if detail != "" {
				fmt.wprintf(stderr_w, "stury: error: %s: invalid %s input (%s)\n", disp, cname, detail)
			} else {
				fmt.wprintf(stderr_w, "stury: error: %s: invalid %s input\n", disp, cname)
			}
		}
	}
	return nil, false
}

@(private)
report_transcode_error :: proc(
	disp: string,
	enc: engine.Encoding,
	detected: engine.Encoding,
	terr: engine.Transcode_Error,
	stderr_w: io.Writer,
) {
	if stderr_w.procedure == nil {
		return
	}
	eff_enc := detected if detected != .Auto else enc
	ename := engine.encoding_name(eff_enc)
	switch terr.kind {
	case .None:
	case .Invalid_Sequence:
		fmt.wprintf(stderr_w, "stury: error: %s: invalid %s byte sequence at byte %d\n", disp, ename, terr.offset)
	case .Truncated_Sequence:
		fmt.wprintf(stderr_w, "stury: error: %s: truncated %s byte sequence at byte %d\n", disp, ename, terr.offset)
	case .Output_Limit_Exceeded:
		fmt.wprintf(stderr_w, "stury: budget exceeded (%s): transcoded input exceeds memory limit (--max-memory)\n", disp)
	case .Out_Of_Memory:
		fmt.wprintf(stderr_w, "stury: error: %s: out of memory transcoding %s input\n", disp, ename)
	}
}

// Explicit positive output cap from `max_memory`, `opts.budget.memory`, and `opts.budget.expansion`
// (`0` when none are set). Used directly for uncompressed transcoding.
effective_transcode_limit :: proc "contextless" (max_memory: u64, opts: ^Options) -> u64 {
	lim := max_memory
	if opts != nil {
		if opts.budget.memory > 0 && (lim == 0 || opts.budget.memory < lim) {
			lim = opts.budget.memory
		}
		if opts.budget.expansion > 0 && (lim == 0 || opts.budget.expansion < lim) {
			lim = opts.budget.expansion
		}
	}
	return lim
}

// Effective decompression output cap: smallest explicit limit, or `engine.decompress_limit`'s default (256 MiB).
@(private)
effective_decompress_limit :: proc "contextless" (max_memory: u64, opts: ^Options) -> u64 {
	return engine.decompress_limit({memory = effective_transcode_limit(max_memory, opts)})
}

@(private)
transcode_needed :: proc "contextless" (bom_enc: engine.Encoding, bom_len: int, has_decl: bool, decl_enc, enc: engine.Encoding, lossy, is_raw: bool) -> bool {
	if enc != .Auto || lossy { return true }
	if bom_len > 0 { return bom_enc != .Utf_8 }
	return !is_raw && has_decl && decl_enc != .Utf_8
}

@(private = "file")
transcode_input_view :: proc(
	v: ^Input_View,
	disp: string,
	max_output: u64,
	opts: ^Options,
	spec_hint: engine.Spec,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> bool {
	if len(v.data) == 0 {
		return true
	}
	enc := opts.encoding if opts != nil else engine.Encoding.Auto
	lossy := opts.encoding_lossy if opts != nil else false
	is_raw := opts != nil && opts.raw_input
	eff_spec := spec_hint
	if eff_spec == nil && disp != "" && disp != "<stdin>" {
		if e, _, ok := engine.format_of_path(disp); ok {
			eff_spec = e.spec
		}
	}
	bom_enc, bom_len0 := engine.detect_bom(v.data)
	decl_enc, has_decl := engine.Encoding.Auto, false
	if bom_len0 == 0 && enc == .Auto && !lossy && !is_raw {
		decl_enc, has_decl = engine.detect_declared_encoding(v.data, eff_spec)
	}
	if !transcode_needed(bom_enc, bom_len0, has_decl, decl_enc, enc, lossy, is_raw) {
		return true
	}
	if enc != .Auto || lossy {
		if eff_spec != nil {
			if e, ok := engine.entry_of_spec(eff_spec); ok && e.binary {
				if enc != .Auto {
					if stderr_w.procedure != nil {
						fmt.wprintf(stderr_w, "stury: error: %s: --encoding cannot be used with binary format %s\n", disp, e.name)
					}
					input_view_release(v)
					v.data_err = true
					return false
				}
				return true
			}
		}
	}
	topts := engine.Transcode_Options{
		replace_invalid  = lossy,
		max_output_bytes = max_output,
	}
	call_enc := engine.Encoding.Utf_8 if (is_raw && enc == .Auto && bom_len0 == 0) else enc
	out, detected, owned, had_bom, terr := engine.maybe_transcode_to_utf8(v.data, nil if is_raw else eff_spec, call_enc, topts, alloc)
	if terr.kind != .None {
		report_transcode_error(disp, enc, detected, terr, stderr_w)
		input_view_release(v)
		v.data_err = true
		return false
	}
	did_transcode := detected != .Auto && detected != .Utf_8
	if owned {
		input_view_replace_heap(v, out, alloc)
	} else if raw_data(out) != raw_data(v.data) || len(out) != len(v.data) {
		// Zero-copy subslice (e.g., stripped BOM): clone so `v` retains valid release ownership.
		cp, aerr := make([]u8, len(out), alloc)
		if aerr != nil {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: out of memory\n", disp)
			}
			input_view_release(v)
			v.data_err = true
			return false
		}
		copy(cp, out)
		input_view_replace_heap(v, cp, alloc)
	}
	v.orig_encoding = detected
	v.orig_had_bom = had_bom
	v.transcoded = did_transcode
	return true
}

@(private = "file")
input_view_replace_heap :: proc(v: ^Input_View, data: []u8, alloc: runtime.Allocator) {
	keep := v^
	v.xinclude_map = {}
	input_view_release(v)
	keep.data, keep.backing, keep.map_handle, keep.alloc = data, .Heap, nil, alloc
	v^ = keep
}

@(private = "file")
xinclude_is_xml_target :: proc(spec_hint: engine.Spec, data: []u8) -> bool {
	if spec_hint != nil {
		if e, ok := engine.entry_of_spec(spec_hint); ok {
			return e.family == .Xml
		}
	}
	b, ok := first_non_ws_byte(data, strip_bom = true)
	return ok && b == '<'
}

@(private = "file")
finish_input_view :: proc(
	v: ^Input_View,
	path: string,
	max_memory: u64,
	check_comp: bool,
	decomp_mode: Decompress_Mode,
	zdict: ^engine.Zstd_Dict,
	opts: ^Options,
	spec_hint: engine.Spec,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> bool {
	disp := "<stdin>" if path == "-" else path
	// 1. Decompress
	if check_comp && (len(v.data) > 0 || decomp_mode != .Auto) {
		_, path_comp := engine.strip_compression_suffix(path)
		comp: engine.Compression_Kind
		if decomp_mode != .Auto {
			comp = decompress_mode_to_kind(decomp_mode)
		} else if path_comp != .None {
			comp = engine.detect_compression(v.data, allow_weak = true)
			if comp == .None { comp = path_comp }
		} else {
			comp = engine.detect_compression(v.data, allow_weak = false)
		}
		if comp != .None {
			no_ratio := opts != nil && opts.budget.expansion > 0
			buf, dok := decompress_input_dyn(comp, v.data, disp, effective_decompress_limit(max_memory, opts), stderr_w, alloc, zdict, no_ratio_cap = no_ratio)
			if !dok {
				input_view_release(v)
				v.data_err = true
				return false
			}
			shrink(&buf)
			input_view_replace_heap(v, buf[:], alloc)
			v.compressed = comp
		}
	}
	// 2. Transcode to UTF-8
	if !transcode_input_view(v, disp, effective_transcode_limit(max_memory, opts), opts, spec_hint, stderr_w, alloc) {
		return false
	}
	// 3. XInclude (XML only, opt-in via `--xinclude`, explicitly refused under `edit`)
	if opts != nil && opts.xinclude {
		if opts.command == .Edit {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error (%s): --xinclude cannot be combined with edit\n", disp)
			}
			input_view_release(v)
			v.data_err = true
			return false
		}
		if len(v.data) > 0 && xinclude_is_xml_target(spec_hint, v.data) {
			smap: ^[dynamic]engine.Xinclude_Span
			if opts.where_mode {
				v.xinclude_map.allocator = alloc
				smap = &v.xinclude_map
			}
			expanded, did_change, xok := expand_xinclude_input(v.data, path, opts, stderr_w, alloc, smap)
			if !xok {
				input_view_release(v)
				v.data_err = true
				return false
			}
			if did_change {
				input_view_replace_heap(v, expanded, alloc)
			}
		}
	}
	return true
}

@(private)
auto_sniff_compression_policy :: proc "contextless" (path: string, is_binary: bool) -> (path_comp: engine.Compression_Kind, skip_auto_sniff: bool) {
	_, path_comp = engine.strip_compression_suffix(path)
	_, _, has_known_ext := engine.format_of_path(path)
	skip_auto_sniff = path_comp == .None && (is_binary || (path != "" && path != "-" && has_known_ext))
	return
}

// Reads `path` (or stdin for `"-"`) into an `Input_View`. Regular files >= `MMAP_MIN_BYTES` are
// memory-mapped read-only when `allow_mmap` is true, falling back to heap reads for stdin,
// pipes, small/empty files, `--in-place` targets, compressed files, or non-mappable descriptors.
// Pipeline order: Read/mmap -> Decompress -> Transcode -> XInclude.
read_input_view :: proc(
	path: string,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	allow_mmap := true,
	max_memory: u64 = 0,
	allow_compressed := true,
	is_binary := false,
	opts: ^Options = nil,
	spec_hint: engine.Spec = nil,
	read_path_override := "",
) -> (view: Input_View, ok: bool) {
	path_comp, skip_auto_sniff := auto_sniff_compression_policy(path, is_binary)
	decomp_mode := opts.decompress if opts != nil else Decompress_Mode.Auto
	zdict := opts.zstd_dict if opts != nil else nil
	check_comp := allow_compressed && decomp_mode != .None && (decomp_mode != .Auto || !skip_auto_sniff)
	want_digest := opts != nil && opts.in_place && path != "-" && read_path_override == ""

	if path == "-" && read_path_override == "" {
		if sb, has := stdin_override.?; has {
			view = {data = sb, backing = .Borrowed, alloc = alloc}
			ok = finish_input_view(&view, path, max_memory, check_comp, decomp_mode, zdict, opts, spec_hint, stderr_w, alloc)
			return
		}
	}
	open_path := read_path_override if read_path_override != "" else path
	f, close_f, size_hint, is_regular, fok := open_readable_file(open_path, read_path_override == "", stderr_w, alloc)
	if !fok { return {}, false }
	defer if close_f { os.close(f) }

	mapped_ok := false
	want_mmap := size_hint >= MMAP_MIN_BYTES || (max_memory > 0 && size_hint > 0 && u64(size_hint) > max_memory)
	if allow_mmap && path_comp == .None && decomp_mode == .Auto && close_f && is_regular && want_mmap {
		if mapped, mh, mok := map_readonly_file(open_path, f, size_hint, alloc); mok {
			view = {data = mapped, backing = .Mapped, map_handle = mh, alloc = alloc}
			mapped_ok = true
		}
	}
	if !mapped_ok {
		b, rok, exceeded := read_open_file_budgeted(f, open_path, path, size_hint, stderr_w, alloc, max_memory)
		if !rok {
			if exceeded { view.data_err = true }
			return view, false
		}
		view = {data = b, backing = .Heap, alloc = alloc}
	}
	if want_digest {
		view.pre_digest = sha256_bytes(view.data)
		view.has_pre_digest = true
	}
	ok = finish_input_view(&view, path, max_memory, check_comp, decomp_mode, zdict, opts, spec_hint, stderr_w, alloc)
	return
}
