package fuzz_merge

import "base:runtime"
import "core:bytes"
import "core:c"
import fc "fuzz:harness/common"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/hcl"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/lua"
import "stury:formats/msgpack"
import "stury:formats/properties"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

@(private = "file")
spec_of_idx :: proc "contextless" (idx: u8) -> (engine.Spec, bool) {
	switch idx % 13 {
	case 0:  return json.Spec.Json, false
	case 1:  return json.Spec.Jsonc, false
	case 2:  return json.Spec.Json5, false
	case 3:  return yaml.Spec.Yaml_1_2, false
	case 4:  return toml.Spec.Toml_1_0, false
	case 5:  return xml.Spec.Xml, false
	case 6:  return hcl.Spec.Hcl, false
	case 7:  return ini.Spec.Ini, false
	case 8:  return dotenv.Spec.Dotenv, false
	case 9:  return cbor.Spec.Cbor, true
	case 10: return msgpack.Spec.Msgpack, true
	case 11: return properties.Spec.Properties, false
	case 12: return lua.Spec.Lua, false
	}
	return json.Spec.Json, false
}

@(export)
stury_fuzz_merge :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "merge", run_merge_fuzz)
}

@(private = "file")
run_merge_fuzz :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 5 {
		return
	}
	fmt_sel, _ := fc.cursor_u8(cur)
	flags, _ := fc.cursor_u8(cur)
	spec, is_bin := spec_of_idx(fmt_sel)

	base_src, ours_src, theirs_src: []u8
	if is_bin {
		rest: []u8
		base_src, rest = fc.cursor_split_len(cur)
		sub := fc.Cursor{data = rest}
		ours_src, theirs_src = fc.cursor_split_len(&sub)
	} else {
		base_src, ours_src, theirs_src = fc.cursor_split_3(cur)
	}
	if len(base_src) > 8192 || len(ours_src) > 8192 || len(theirs_src) > 8192 {
		return
	}

	budget := fc.fuzz_budget(flags)
	strats := [3]engine.Merge_Strategy{.Marker, .Ours, .Theirs}
	opts := engine.Merge_Options{
		strategy       = strats[(flags >> 0) % 3],
		facts          = (flags & 0x04) != 0,
		diff3_markers  = (flags & 0x08) != 0,
		reflow         = (flags & 0x10) != 0,
		fallback_diff3 = (flags & 0x20) != 0,
		marker_size    = 7 if (flags & 0x40) == 0 else 9,
		read           = {budget = budget},
		budget         = budget,
	}

	// 1. Idempotence: merge(base, base, base) must always be Clean with identical bytes (unless OOM).
	idem := engine.merge_bytes(base_src, base_src, base_src, spec, opts, alloc)
	if idem.outcome != .Error {
		if idem.outcome != .Clean {
			fc.fuzz_abort("merge(x,x,x) returned outcome=%v instead of Clean", idem.outcome)
		}
		if !bytes.equal(idem.bytes, base_src) {
			fc.fuzz_abort("merge(x,x,x) altered input bytes")
		}
	}
	engine.merge_result_destroy(&idem)

	// 2. General 3-way merge: no crash/leak; non-fast-path Clean outputs must re-validate cleanly.
	fast_path := bytes.equal(ours_src, theirs_src) || bytes.equal(base_src, theirs_src) || bytes.equal(base_src, ours_src)
	mr := engine.merge_bytes(base_src, ours_src, theirs_src, spec, opts, alloc)
	defer engine.merge_result_destroy(&mr)
	if mr.outcome == .Clean && !fast_path {
		verr := engine.validate(mr.bytes, spec, {budget = fc.REVALIDATE_BUDGET}, alloc)
		if verr != nil && fc.is_syntax_err(verr) {
			fc.fuzz_abort("merge produced Clean output that failed syntax validation: %v", verr)
		}
	}
}
