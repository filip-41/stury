package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:stury"

// Sandboxed filesystem fetcher for W3C XInclude 1.0 (`--xinclude` / `--xinclude-base DIR`).
// Enforces zero network/URI schemes, canonical symlink-resolved containment under `canon_root`,
// TOCTOU-safe fd verification, text transcoding via `engine.transcode_to_utf8`, and
// `xpointer(...)` evaluation via `stury.xinclude_xpointer_xpath`.

@(private = "file")
Xinclude_Fs_Ctx :: struct {
	canon_root:       string,
	max_bytes:        u64,
	transcoded_bytes: u64,
	limit_exceeded:   bool,
	alloc:            runtime.Allocator,
}

@(private = "file", optimization_mode = "favor_size")
xi_has_forbidden_scheme_or_nul :: proc "contextless" (href: string) -> bool {
	if len(href) == 0 {
		return true
	}
	for i := 0; i < len(href); i += 1 {
		if href[i] == 0 {
			return true
		}
		if i + 2 < len(href) && href[i] == ':' && href[i + 1] == '/' && href[i + 2] == '/' {
			return true
		}
	}
	// Reject RFC 3986 URI schemes (`file:`, `http:`, `https:`, `data:`, `ftp:`, etc.).
	c0 := href[0]
	if (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') {
		for i := 1; i < len(href); i += 1 {
			c := href[i]
			if c == ':' {
				return true
			}
			if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.') {
				break
			}
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
xi_resolve_base_dir :: proc(ctx: ^Xinclude_Fs_Ctx, base_uri: string, alloc: runtime.Allocator) -> string {
	if base_uri == "" {
		return ctx.canon_root
	}
	if fi, serr := os.stat(base_uri, alloc); serr == nil {
		is_dir := fi.type == .Directory
		os.file_info_delete(fi, alloc)
		if is_dir {
			return base_uri
		}
	}
	d := filepath.dir(base_uri)
	if d == "" || d == "." {
		return ctx.canon_root
	}
	return d
}

@(private = "file", optimization_mode = "favor_size")
xi_ancestors_within :: proc(canon_root, cand: string, alloc: runtime.Allocator) -> bool {
	cur := filepath.dir(cand)
	for cur != "" && cur != "/" && cur != "." {
		if afi, aerr := os.stat(cur, alloc); aerr == nil {
			is_dir := afi.type == .Directory
			os.file_info_delete(afi, alloc)
			if is_dir {
				if preal, pok := canonical_path_of(cur, alloc); pok {
					within := path_is_within(canon_root, preal)
					delete(preal, alloc)
					return within
				}
			}
			break
		} else if lfi, lerr := os.lstat(cur, alloc); lerr == nil {
			is_link := lfi.type == .Symlink
			os.file_info_delete(lfi, alloc)
			if is_link {
				return false
			}
		}
		next := filepath.dir(cur)
		if next == cur { break }
		cur = next
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
xi_hex_val :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

@(private = "file", optimization_mode = "favor_size")
xi_percent_decode :: proc(href: string, buf: ^[dynamic]u8) -> (string, runtime.Allocator_Error) {
	if strings.index_byte(href, '%') < 0 {
		return href, nil
	}
	clear(buf)
	if rerr := reserve(buf, len(href)); rerr != nil {
		return "", rerr
	}
	raw := transmute([]u8)href
	for i := 0; i < len(raw); {
		if raw[i] == '%' && i + 2 < len(raw) {
			if hi, hok := xi_hex_val(raw[i + 1]); hok {
				if lo, lok := xi_hex_val(raw[i + 2]); lok {
					if _, aerr := append(buf, (hi << 4) | lo); aerr != nil {
						return "", aerr
					}
					i += 3
					continue
				}
			}
		}
		if _, aerr := append(buf, raw[i]); aerr != nil {
			return "", aerr
		}
		i += 1
	}
	return string(buf[:]), nil
}

@(private = "file", optimization_mode = "favor_size")
xinclude_fs_load :: proc(
	raw_ctx: rawptr,
	base_uri: string,
	href: string,
	allocator: runtime.Allocator,
) -> (
	bytes: []u8,
	resolved: string,
	status: engine.Xinclude_Load_Status,
) {
	ctx := (^Xinclude_Fs_Ctx)(raw_ctx)
	if ctx == nil || ctx.canon_root == "" {
		return nil, "", .Forbidden
	}
	if xi_has_forbidden_scheme_or_nul(href) {
		return nil, "", .Forbidden
	}

	decoded_buf: [dynamic]u8
	decoded_buf.allocator = allocator
	defer delete(decoded_buf)
	path_href, derr := xi_percent_decode(href, &decoded_buf)
	if derr != nil {
		return nil, "", .Out_Of_Memory
	}
	if path_href != href && xi_has_forbidden_scheme_or_nul(path_href) {
		return nil, "", .Forbidden
	}

	// Reject absolute paths outright unless they resolve lexically inside `canon_root` (still blocked for safety if outside).
	is_abs_href := filepath.is_abs(path_href) || path_href[0] == '/'
	when ODIN_OS == .Windows {
		is_abs_href = is_abs_href || path_href[0] == '\\'
	}
	cand: string
	if is_abs_href {
		cl, cerr := filepath.clean(path_href, allocator)
		if cerr != nil { return nil, "", .Out_Of_Memory }
		cand = cl
	} else {
		bdir := xi_resolve_base_dir(ctx, base_uri, allocator)
		joined, jerr := filepath.join({bdir, path_href}, allocator)
		if jerr != nil { return nil, "", .Out_Of_Memory }
		defer delete(joined, allocator)
		cl, cerr := filepath.clean(joined, allocator)
		if cerr != nil { return nil, "", .Out_Of_Memory }
		cand = cl
	}
	defer delete(cand, allocator)

	// Lexical containment check first: traversal (`../outside.xml` or `/etc/passwd`) is ALWAYS `.Forbidden`,
	// even if the target does not exist, so it can never trigger `<xi:fallback>`.
	if !path_is_within(ctx.canon_root, cand) {
		return nil, "", .Forbidden
	}

	// Pre-open non-blocking lstat/stat gate: reject FIFOs, device nodes, sockets, directories,
	// dangling symlinks, and symlinks to non-regular files BEFORE calling `os.open`.
	if lfi, lerr := os.lstat(cand, allocator); lerr == nil {
		ltype := lfi.type
		os.file_info_delete(lfi, allocator)
		if ltype == .Symlink {
			sfi, serr := os.stat(cand, allocator)
			if serr != nil {
				return nil, "", .Forbidden
			}
			stype := sfi.type
			os.file_info_delete(sfi, allocator)
			if stype != .Regular {
				return nil, "", .Forbidden
			}
		} else if ltype != .Regular {
			return nil, "", .Forbidden
		}
	} else {
		if !xi_ancestors_within(ctx.canon_root, cand, allocator) {
			return nil, "", .Forbidden
		}
		if lerr == os.General_Error.Not_Exist || lerr == .Not_Exist {
			return nil, "", .Not_Found
		}
		return nil, "", .Io_Error
	}

	// Open once non-blockingly and verify regular file + canonical path containment on the open fd (TOCTOU-safe).
	open_flags := os.File_Flags{.Read, .Non_Blocking} when ODIN_OS != .Windows else os.O_RDONLY
	f, ferr := os.open(cand, open_flags)
	if ferr != nil {
		if !xi_ancestors_within(ctx.canon_root, cand, allocator) {
			return nil, "", .Forbidden
		}
		when ODIN_OS != .Windows {
			if ap, aerr := os.get_absolute_path(cand, allocator); aerr == nil && ap != "" {
				within := path_is_within(ctx.canon_root, ap)
				delete(ap, allocator)
				if !within {
					return nil, "", .Forbidden
				}
			}
		}
		if ferr == os.General_Error.Not_Exist || ferr == .Not_Exist {
			return nil, "", .Not_Found
		}
		return nil, "", .Io_Error
	}
	defer os.close(f)

	fi, serr := os.fstat(f, allocator)
	if serr != nil {
		return nil, "", .Io_Error
	}
	defer os.file_info_delete(fi, allocator)

	if fi.type != .Regular {
		return nil, "", .Forbidden
	}
	if fi.fullpath == "" || !path_is_within(ctx.canon_root, fi.fullpath) {
		return nil, "", .Forbidden
	}
	if ctx.max_bytes > 0 && fi.size > 0 && u64(fi.size) > ctx.max_bytes {
		ctx.limit_exceeded = true
		return nil, "", .Forbidden
	}

	exceeded := false
	hint_sz := int(min(max(fi.size, i64(0)), i64(max(int))))
	raw, rok := read_open_file_heap(f, cand, hint_sz, {}, allocator, max_bytes = ctx.max_bytes, budget_exceeded = &exceeded)
	if !rok {
		if exceeded {
			ctx.limit_exceeded = true
			return nil, "", .Forbidden
		}
		return nil, "", .Io_Error
	}

	res_uri, uerr := strings.clone(fi.fullpath, allocator)
	if uerr != nil {
		delete(raw, allocator)
		return nil, "", .Out_Of_Memory
	}
	return raw, res_uri, .Ok
}

@(private = "file", optimization_mode = "favor_size")
xinclude_fs_transcode :: proc(
	raw_ctx: rawptr,
	bytes: []u8,
	encoding_name: string,
	allocator: runtime.Allocator,
) -> (
	utf8_bytes: []u8,
	ok: bool,
) {
	enc, eok := engine.parse_encoding(encoding_name)
	if !eok {
		return nil, false
	}
	ctx := (^Xinclude_Fs_Ctx)(raw_ctx)
	topts := engine.Transcode_Options{}
	if ctx != nil && ctx.max_bytes > 0 {
		if ctx.transcoded_bytes >= ctx.max_bytes {
			ctx.limit_exceeded = true
			return nil, false
		}
		topts.max_output_bytes = ctx.max_bytes - ctx.transcoded_bytes
	}
	out, _, owned, terr := engine.transcode_to_utf8(bytes, enc, topts, allocator)
	if terr.kind != .None {
		if terr.kind == .Output_Limit_Exceeded && ctx != nil {
			ctx.limit_exceeded = true
		}
		if owned { delete(out, allocator) }
		return nil, false
	}
	if ctx != nil {
		ctx.transcoded_bytes += u64(len(out))
	}
	if !owned {
		cloned, cerr := slice.clone(out, allocator)
		if cerr != nil {
			return nil, false
		}
		return cloned, true
	}
	return out, true
}

@(private, optimization_mode = "favor_size")
expand_xinclude_input :: proc(
	src: []u8,
	path: string,
	o: ^Options,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (out: []u8, changed: bool, ok: bool) {
	if o == nil || !o.xinclude || len(src) == 0 {
		return src, false, true
	}
	disp := "<stdin>" if path == "-" else path

	root_raw := ""
	root_raw_owned := false
	if o.xinclude_base != "" {
		root_raw = o.xinclude_base
	} else if path != "" && path != "-" {
		d := filepath.dir(path)
		root_raw = d if d != "" else "."
	} else {
		if cwd, cerr := os.get_working_directory(alloc); cerr == nil && cwd != "" {
			root_raw, root_raw_owned = cwd, true
		} else {
			root_raw = "."
		}
	}
	defer if root_raw_owned { delete(root_raw, alloc) }

	canon_root, crok := canonical_path_of(root_raw, alloc)
	if !crok || canon_root == "" {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error (%s): xinclude base directory %q cannot be resolved\n", disp, root_raw)
		}
		return nil, false, false
	}
	defer delete(canon_root, alloc)
	if rfi, rerr := os.stat(canon_root, alloc); rerr != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error (%s): xinclude base directory %q cannot be accessed\n", disp, root_raw)
		}
		return nil, false, false
	} else {
		is_dir := rfi.type == .Directory
		os.file_info_delete(rfi, alloc)
		if !is_dir {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error (%s): xinclude base %q is not a directory\n", disp, root_raw)
			}
			return nil, false, false
		}
	}

	base_uri := canon_root
	base_uri_owned := false
	if path != "" && path != "-" {
		cand_uri := ""
		cand_owned := false
		if rp, rpok := canonical_path_of(path, alloc); rpok && rp != "" {
			cand_uri, cand_owned = rp, true
		} else if ap, aerr := ci_resolve_abs_clean(path, alloc); aerr == nil && ap != "" {
			cand_uri, cand_owned = ap, true
		}
		if cand_uri != "" {
			if o.xinclude_base == "" || path_is_within(canon_root, cand_uri) {
				base_uri, base_uri_owned = cand_uri, cand_owned
			} else if cand_owned {
				delete(cand_uri, alloc)
			}
		}
	}
	defer if base_uri_owned { delete(base_uri, alloc) }

	max_bytes := engine.DEFAULT_XINCLUDE_MAX_BYTES
	if o.budget.memory > 0 && o.budget.memory < max_bytes {
		max_bytes = o.budget.memory
	}
	if o.budget.expansion > 0 && o.budget.expansion < max_bytes {
		max_bytes = o.budget.expansion
	}

	fs_ctx := Xinclude_Fs_Ctx{
		canon_root = canon_root,
		max_bytes  = max_bytes,
		alloc      = alloc,
	}
	xi_opts := engine.Xinclude_Options{
		base_uri      = base_uri,
		load          = xinclude_fs_load,
		load_ctx      = &fs_ctx,
		transcode     = xinclude_fs_transcode,
		transcode_ctx = &fs_ctx,
		xpointer      = stury.xinclude_xpointer_xpath,
		max_depth     = engine.DEFAULT_XINCLUDE_MAX_DEPTH,
		max_includes  = engine.DEFAULT_XINCLUDE_MAX_INCLUDES,
		max_bytes     = max_bytes,
	}
	expanded, did_change, xerr := engine.expand_xinclude(src, xi_opts, alloc)
	if xerr.kind != .None {
		if stderr_w.procedure != nil {
			msg := "expansion or memory limit exceeded" if fs_ctx.limit_exceeded else (xerr.message if xerr.message != "" else "xinclude expansion failed")
			fmt.wprintf(stderr_w, "stury: error (%s): xinclude: %s\n", disp, msg)
		}
		return nil, false, false
	}
	return expanded, did_change, true
}
