package capi

import "base:runtime"
import "core:c"
import "stury:engine"

// C ABI exports for RFC 8878 Zstandard dictionaries, decompression, and compression.

@(export)
stury_zstd_dict_new :: proc "c" (
	dict_bytes: [^]u8,
	dict_len: c.size_t,
	out: ^^engine.Zstd_Dict,
) -> Err {
	context = runtime.default_context()
	if out == nil {
		return err_static(.Invalid_Arg, "null output dictionary pointer")
	}
	out^ = nil
	bytes, ok := c_bytes(dict_bytes, dict_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid dictionary buffer or length")
	}
	dict, derr := engine.zstd_dict_parse(bytes, runtime.default_allocator())
	if derr != .None || dict == nil {
		if derr == .Out_Of_Memory {
			return err_static(.No_Memory, "out of memory")
		}
		return err_static(.Syntax, "malformed zstd dictionary")
	}
	out^ = dict
	return err_ok()
}

@(export)
stury_zstd_dict_free :: proc "c" (dict: ^engine.Zstd_Dict) {
	if dict == nil {
		return
	}
	context = runtime.default_context()
	engine.zstd_dict_destroy(dict)
}

@(export)
stury_zstd_decompress :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	dict: ^engine.Zstd_Dict,
	budget: ^Budget,
	out: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, nil); perr.code != .Ok {
		return perr
	}
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	heap_alloc := runtime.default_allocator()
	buf := make([dynamic]u8, heap_alloc)
	defer delete(buf)

	detail: string
	derr := engine.decompress_into(&buf, .Zstd, bytes, engine.decompress_opts_for_budget(budget_from_c(budget), dict), heap_alloc, &detail)
	if derr != .None {
		return err_from_decompress(derr, "zstd output exceeds budget limit", "unsupported zstd feature", "invalid zstd frame", a, detail)
	}
	return finish_arena_out(a, buf[:], {}, out, out_len, nil)
}

@(export)
stury_zstd_compress :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	level: c.int,
	dict: ^engine.Zstd_Dict,
	out: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, nil); perr.code != .Ok {
		return perr
	}
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	heap_alloc := runtime.default_allocator()
	res, cerr := engine.compress_bytes(.Zstd, bytes, {level = int(level), zstd_dict = dict}, heap_alloc)
	defer delete(res, heap_alloc)
	#partial switch cerr {
	case .None:
		return finish_arena_out(a, res, {}, out, out_len, nil)
	case .Invalid_Level:
		return err_static(.Invalid_Arg, "zstd compression level must be 0..9")
	case .Out_Of_Memory:
		return err_static(.No_Memory, "out of memory")
	}
	return err_static(.Query_Runtime, "zstd compression failed")
}
