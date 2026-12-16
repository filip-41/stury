package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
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
	alloc:          runtime.Allocator,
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
@(private)
Rec_Loop :: struct {
	recs:       ^tape.Records,
	src:        []u8,
	sp:         engine.Spec,
	display:    string,
	stderr_w:   io.Writer,
	buf:        [64]tape.Record,
	ans:        [64]tape.Span_Answer,
	n, i:       int,
	open_err:    tape.Error,
	tail_err:    tape.Error,
	no_snippet:  bool,
	line_offset: i64,
	alloc:       runtime.Allocator,
}

@(private)
rec_loop_open :: proc(src: []u8, sp: engine.Spec, fr: engine.Framing, ro: tape.Options, skip_bad: bool, display: string, stderr_w: io.Writer, alloc: runtime.Allocator, no_snippet := false, line_offset: i64 = 0, allow_bom := true) -> (Rec_Loop, bool) {
	tf, _ := engine.to_tape_framing(fr)
	open_ro := ro
	if e, ok := engine.entry_of_spec(sp); ok && e.format != nil && !tape.path_dups(e.format, open_ro) {
		open_ro.dups = .Last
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
	return {recs = recs, src = src, sp = sp, display = display, stderr_w = stderr_w, no_snippet = no_snippet, line_offset = line_offset, alloc = alloc}, true
}

@(private)
rec_loop_next :: proc(it: ^Rec_Loop) -> (rec: []u8, rinfo: tape.Record, err: tape.Error, has: bool) {
	if it.recs == nil { return nil, {}, nil, false }
	if it.i >= it.n {
		it.i = 0
		it.n = tape.records_find(it.recs, nil, it.buf[:], it.ans[:], {}, it.alloc)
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
	return it.src[r.lo:r.hi], r, r.err, true
}

@(private)
rec_loop_close :: proc(it: ^Rec_Loop) {
	if it.recs != nil {
		tape.destroy_records(it.recs)
		it.recs = nil
	}
}

// Checks RFC 7464 leading RS (0x1E) framing on non-empty input bytes.
// Skips optional leading UTF-8 BOM (when `allow_bom` is true) and ASCII whitespace.
// Returns `true` if the input is empty/whitespace-only OR its first non-whitespace byte is `0x1E`.
@(private)
seq_has_valid_leading_rs :: proc "contextless" (src: []u8, allow_bom := true) -> bool {
	i := 3 if (allow_bom && has_utf8_bom(src)) else 0
	for i < len(src) {
		b := src[i]
		if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
			i += 1
			continue
		}
		return b == 0x1e
	}
	return true
}

// Stateful streaming check for RFC 7464 leading RS (0x1E) across arbitrary chunk boundaries
// (after any leading UTF-8 BOM has already been stripped from the stream).
@(private)
seq_check_leading_rs_chunk :: proc "contextless" (chunk: []u8, seen_rs: ^bool) -> bool {
	if seen_rs^ { return true }
	for b in chunk {
		if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
			continue
		}
		if b == 0x1e {
			seen_rs^ = true
			return true
		}
		return false
	}
	return true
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

@(private)
read_path_or_stdin :: proc(path: string, allow_stdin: bool, stderr_w: io.Writer, alloc: runtime.Allocator, max_memory: u64 = 0) -> ([]u8, bool) {
	f, close_f, size_hint, _, ok := open_readable_file(path, allow_stdin, stderr_w, alloc)
	if !ok { return nil, false }
	defer if close_f { os.close(f) }
	exceeded := false
	data, rok := read_open_file_heap(f, path, size_hint, stderr_w, alloc, max_bytes = max_memory, budget_exceeded = &exceeded)
	if !rok && exceeded && stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: budget exceeded (%s): input exceeds memory limit (--max-memory)\n", "<stdin>" if path == "-" else path)
	}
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
	if o != nil && o.compress_level_set {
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

@(private = "file")
decompress_input_slice :: proc(
	comp: engine.Compression_Kind,
	src: []u8,
	disp: string,
	max_memory: u64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	zstd_dict: ^engine.Zstd_Dict = nil,
	no_ratio_cap := false,
) -> (out: []u8, ok: bool) {
	buf, dok := decompress_input_dyn(comp, src, disp, max_memory, stderr_w, alloc, zstd_dict, no_ratio_cap)
	if !dok {
		return nil, false
	}
	shrink(&buf)
	return buf[:], true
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

// Effective decompression output cap: smallest explicit limit, or `engine.DEFAULT_MAX_DECOMPRESS_BYTES` (256 MiB).
@(private)
effective_decompress_limit :: proc "contextless" (max_memory: u64, opts: ^Options) -> u64 {
	lim := effective_transcode_limit(max_memory, opts)
	return lim if lim > 0 else engine.DEFAULT_MAX_DECOMPRESS_BYTES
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
			eff_spec = engine.spec_of_id(e.id)
		}
	}
	bom_enc, bom_len0 := engine.detect_bom(v.data)
	if enc == .Auto && !lossy {
		// In auto mode, transcode when a non-UTF-8 BOM (UTF-16/UTF-32) or a declared non-UTF-8
		// XML/HTML encoding is present (skipped for `-R` raw input), leaving plain UTF-8 untouched.
		if bom_len0 > 0 {
			if bom_enc == .Utf_8 {
				return true
			}
		} else if is_raw {
			return true
		} else if decl, dok := engine.detect_declared_encoding(v.data, eff_spec); !dok || decl == .Utf_8 {
			return true
		}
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
	_, bom_len := engine.resolve_bom(v.data, call_enc)
	had_bom := bom_len > 0
	out, detected, owned, terr := engine.maybe_transcode_to_utf8(v.data, nil if is_raw else eff_spec, call_enc, topts, alloc)
	if terr.kind != .None {
		report_transcode_error(disp, enc, detected, terr, stderr_w)
		input_view_release(v)
		v.data_err = true
		return false
	}
	did_transcode := detected != .Auto && detected != .Utf_8
	if owned {
		comp_keep := v.compressed
		pre_d := v.pre_digest
		has_pd := v.has_pre_digest
		input_view_release(v)
		v^ = {data = out, backing = .Heap, compressed = comp_keep, orig_encoding = detected, orig_had_bom = had_bom, transcoded = did_transcode, pre_digest = pre_d, has_pre_digest = has_pd, alloc = alloc}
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
		comp_keep := v.compressed
		pre_d := v.pre_digest
		has_pd := v.has_pre_digest
		input_view_release(v)
		v^ = {data = cp, backing = .Heap, compressed = comp_keep, orig_encoding = detected, orig_had_bom = had_bom, transcoded = did_transcode, pre_digest = pre_d, has_pre_digest = has_pd, alloc = alloc}
	} else {
		v.orig_encoding = detected
		v.orig_had_bom = had_bom
		v.transcoded = did_transcode
	}
	return true
}

@(private = "file")
xinclude_is_xml_target :: proc(spec_hint: engine.Spec, data: []u8) -> bool {
	if spec_hint != nil {
		if e, ok := engine.entry_of_spec(spec_hint); ok {
			return e.family == .Xml
		}
	}
	i := 3 if has_utf8_bom(data) else 0
	for i < len(data) {
		b := data[i]
		if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
			i += 1
			continue
		}
		return b == '<'
	}
	return false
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
			pre_d := v.pre_digest
			has_pd := v.has_pre_digest
			no_ratio := opts != nil && opts.budget.expansion > 0
			decomp, dok := decompress_input_slice(comp, v.data, disp, effective_decompress_limit(max_memory, opts), stderr_w, alloc, zdict, no_ratio_cap = no_ratio)
			input_view_release(v)
			if !dok {
				v.data_err = true
				return false
			}
			v^ = {data = decomp, backing = .Heap, compressed = comp, pre_digest = pre_d, has_pre_digest = has_pd, alloc = alloc}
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
			expanded, did_change, xok := expand_xinclude_input(v.data, path, opts, stderr_w, alloc)
			if !xok {
				input_view_release(v)
				v.data_err = true
				return false
			}
			if did_change {
				comp_keep := v.compressed
				enc_keep := v.orig_encoding
				bom_keep := v.orig_had_bom
				trans_keep := v.transcoded
				pre_d := v.pre_digest
				has_pd := v.has_pre_digest
				input_view_release(v)
				v^ = {data = expanded, backing = .Heap, compressed = comp_keep, orig_encoding = enc_keep, orig_had_bom = bom_keep, transcoded = trans_keep, pre_digest = pre_d, has_pre_digest = has_pd, alloc = alloc}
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
			if !finish_input_view(&view, path, max_memory, check_comp, decomp_mode, zdict, opts, spec_hint, stderr_w, alloc) {
				return view, false
			}
			return view, true
		}
	}
	open_path := read_path_override if read_path_override != "" else path
	f, close_f, size_hint, is_regular, fok := open_readable_file(open_path, read_path_override == "", stderr_w, alloc)
	if !fok { return {}, false }
	defer if close_f { os.close(f) }

	if allow_mmap && path_comp == .None && decomp_mode == .Auto && close_f && is_regular && size_hint >= MMAP_MIN_BYTES {
		if mapped, mh, mok := map_readonly_file(open_path, f, size_hint, alloc); mok {
			view = {data = mapped, backing = .Mapped, map_handle = mh, alloc = alloc}
			if want_digest {
				view.pre_digest = sha256_bytes(view.data)
				view.has_pre_digest = true
			}
			if !finish_input_view(&view, path, max_memory, check_comp, decomp_mode, zdict, opts, spec_hint, stderr_w, alloc) {
				return view, false
			}
			return view, true
		}
	}
	exceeded := false
	b, rok := read_open_file_heap(f, open_path, size_hint, stderr_w, alloc, max_bytes = max_memory, budget_exceeded = &exceeded)
	if !rok {
		if exceeded {
			if stderr_w.procedure != nil {
				disp := "<stdin>" if path == "-" else path
				fmt.wprintf(stderr_w, "stury: budget exceeded (%s): input exceeds memory limit (--max-memory)\n", disp)
			}
			view.data_err = true
		}
		return view, false
	}
	view = {data = b, backing = .Heap, alloc = alloc}
	if want_digest {
		view.pre_digest = sha256_bytes(view.data)
		view.has_pre_digest = true
	}
	if !finish_input_view(&view, path, max_memory, check_comp, decomp_mode, zdict, opts, spec_hint, stderr_w, alloc) {
		return view, false
	}
	return view, true
}
