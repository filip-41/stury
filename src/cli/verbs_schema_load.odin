package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/ddl"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"

// Schema compilation and path-contained `$ref` loader.

@(private)
Ref_Ctx :: struct {
	dir:                  string,
	mounts:               []Schema_Ref_Map,
	index:                ^Schema_Ref_Index,
	index_lock:           ^sync.Mutex,
	index_budget:         tape.Budget,
	default_id:           engine.Format_Id,
	dups:                 tape.Duplicates,
	budget:               tape.Budget,
	yaml_schema:          tape.Yaml_Dialect,
	yaml_schema_set:      bool,
	containment_rejected: bool,
	alloc:                runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
is_json_schema_entry :: proc "contextless" (e: engine.Format_Entry) -> bool {
	return e.id == .Json || e.id == .Jsonc || e.id == .Json5 || e.family == .Yaml || e.family == .Toml
}

@(private = "file")
hex_val :: proc "contextless" (b: u8) -> (u8, bool) {
	if b >= '0' && b <= '9' { return b - '0', true }
	if b >= 'a' && b <= 'f' { return b - 'a' + 10, true }
	if b >= 'A' && b <= 'F' { return b - 'A' + 10, true }
	return 0, false
}

@(private = "file", optimization_mode = "favor_size")
path_to_file_uri :: proc(ap: string, alloc: runtime.Allocator) -> string {
	hex_digits := "0123456789ABCDEF"
	sb := strings.builder_make(0, len(ap) + 16, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "file://" if (len(ap) > 0 && (ap[0] == '/' || ap[0] == '\\')) else "file:///")
	for i in 0 ..< len(ap) {
		c := ap[i]
		if c == '\\' { c = '/' }
		unres := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
		         c == '/' || c == '-' || c == '.' || c == '_' || c == '~' || c == ':'
		if unres {
			strings.write_byte(&sb, c)
		} else {
			strings.write_byte(&sb, '%')
			strings.write_byte(&sb, hex_digits[c >> 4])
			strings.write_byte(&sb, hex_digits[c & 0xf])
		}
	}
	res, err := strings.clone(strings.to_string(sb), alloc)
	return res if err == nil else ""
}

@(private, optimization_mode = "favor_size")
is_unc_or_device_path :: proc "contextless" (p: string) -> bool {
	if len(p) < 2 { return false }
	// Reject UNC (`\\host\share`, `//host/share`), mixed-slash prefixes (`/\`, `\/`),
	// and Win32 extended/device namespaces (`\\?\`, `\\.\`, `//?/`, `//./`, `\??\`).
	if (p[0] == '\\' || p[0] == '/') && (p[1] == '\\' || p[1] == '/') { return true }
	if len(p) >= 4 && p[0] == '\\' && p[1] == '?' && p[2] == '?' && p[3] == '\\' { return true }
	return false
}

@(private = "file", optimization_mode = "favor_size")
parse_local_file_uri :: proc(uri: string, alloc: runtime.Allocator) -> (path: string, owned, is_file_uri, ok: bool) {
	if len(uri) == 0 || strings.index_byte(uri, 0) >= 0 { return "", false, false, false }
	p := uri
	if len(uri) >= 7 && strings.equal_fold(uri[:7], "file://") {
		rest := uri[7:]
		if len(rest) >= 10 && strings.equal_fold(rest[:10], "localhost/") {
			rest = rest[9:]
		}
		// Require empty/localhost authority (`file:///...`); reject remote host authorities (`file://host/...`)
		// and UNC/device paths (`file:////host/share`, `file:///\\host\share`, `file:///?/...`).
		if len(rest) == 0 || rest[0] != '/' || is_unc_or_device_path(rest) {
			return "", false, true, false
		}
		p = rest
		when ODIN_OS == .Windows {
			if len(p) >= 3 && p[0] == '/' && p[2] == ':' { p = p[1:] }
		}
		is_file_uri = true
		if strings.index_byte(p, '%') >= 0 {
			sb := strings.builder_make(0, len(p), alloc)
			for i := 0; i < len(p); i += 1 {
				c := p[i]
				if c == '%' {
					if i + 2 >= len(p) { strings.builder_destroy(&sb); return "", false, true, false }
					hi, hok := hex_val(p[i + 1])
					lo, lok := hex_val(p[i + 2])
					dec := (hi << 4) | lo
					if !hok || !lok || dec == 0 { strings.builder_destroy(&sb); return "", false, true, false }
					strings.write_byte(&sb, dec)
					i += 2
				} else {
					strings.write_byte(&sb, c)
				}
			}
			p = strings.to_string(sb)
			owned = true
		}
		if is_unc_or_device_path(p) {
			if owned { delete(p, alloc) }
			return "", false, true, false
		}
		return p, owned, true, true
	}
	if is_unc_or_device_path(uri) { return "", false, false, false }
	return uri, false, false, true
}

// Lexically resolves `cand` against `base` (canonical `contain_dir`) without touching the target path,
// rejecting UNC/device prefixes, drive-relative paths, and `..` escapes out of `base` on all platforms.
@(private = "file", optimization_mode = "favor_size")
lexical_contain_path :: proc(base, contain_dir, cand: string, alloc: runtime.Allocator) -> (clean: string, ok: bool) {
	if cand == "" || strings.index_byte(cand, 0) >= 0 || is_unc_or_device_path(cand) {
		return "", false
	}
	resolved: string
	if filepath.is_abs(cand) {
		cl, cerr := filepath.clean(cand, alloc)
		if cerr != nil { return "", false }
		resolved = cl
	} else {
		// On Windows, a leading `/` or `\` without a drive letter is drive-relative and not `is_abs`; reject it.
		if cand[0] == '/' || cand[0] == '\\' { return "", false }
		anchor := base if base != "" else contain_dir
		if anchor != "" {
			j, jerr := filepath.join({anchor, cand}, alloc)
			if jerr != nil { return "", false }
			defer delete(j, alloc)
			cl, cerr := filepath.clean(j, alloc)
			if cerr != nil { return "", false }
			resolved = cl
		} else {
			cl, cerr := filepath.clean(cand, alloc)
			if cerr != nil { return "", false }
			resolved = cl
		}
	}
	if is_unc_or_device_path(resolved) {
		delete(resolved, alloc)
		return "", false
	}
	if base == "" || path_is_within(base, resolved) {
		return resolved, true
	}
	// If `contain_dir` has a symlinked ancestor (e.g. macOS `/var` -> `/private/var`), allow an absolute
	// path lexically under `contain_dir` and rebase it onto canonical `base` without probing `cand`.
	if contain_dir != "" && !is_unc_or_device_path(contain_dir) {
		lex_dir: string
		if filepath.is_abs(contain_dir) {
			if cl, cerr := filepath.clean(contain_dir, alloc); cerr == nil { lex_dir = cl }
		} else if cwd, werr := os.get_working_directory(alloc); werr == nil {
			defer delete(cwd, alloc)
			if j, jerr := filepath.join({cwd, contain_dir}, alloc); jerr == nil {
				defer delete(j, alloc)
				if cl, cerr := filepath.clean(j, alloc); cerr == nil { lex_dir = cl }
			}
		}
		defer delete(lex_dir, alloc)
		if lex_dir != "" && path_is_within(lex_dir, resolved) {
			rel := strings.trim_left(resolved[len(lex_dir):], "/\\")
			defer delete(resolved, alloc)
			if rel == "" {
				cp, cerr := strings.clone(base, alloc)
				return cp, cerr == nil
			}
			j, jerr := filepath.join({base, rel}, alloc)
			if jerr != nil { return "", false }
			defer delete(j, alloc)
			rebased, rerr := filepath.clean(j, alloc)
			if rerr != nil { return "", false }
			if is_unc_or_device_path(rebased) || !path_is_within(base, rebased) {
				delete(rebased, alloc)
				return "", false
			}
			return rebased, true
		}
	}
	delete(resolved, alloc)
	return "", false
}

@(private, optimization_mode = "favor_size")
path_is_within :: proc(base_raw, target_raw: string) -> bool {
	when ODIN_OS == .Windows {
		strip_ext :: proc "contextless" (s: string) -> (rest: string, is_unc: bool) {
			if len(s) >= 8 && s[0] == '\\' && s[1] == '\\' && s[2] == '?' && s[3] == '\\' &&
			   (s[4] == 'U' || s[4] == 'u') && (s[5] == 'N' || s[5] == 'n') && (s[6] == 'C' || s[6] == 'c') && s[7] == '\\' {
				return s[8:], true
			}
			if len(s) >= 4 && s[0] == '\\' && s[1] == '\\' && s[2] == '?' && s[3] == '\\' {
				return s[4:], false
			}
			if len(s) >= 2 && (s[0] == '\\' || s[0] == '/') && (s[1] == '\\' || s[1] == '/') {
				return s[2:], true
			}
			return s, false
		}
		base_s, base_unc := strip_ext(base_raw)
		targ_s, targ_unc := strip_ext(target_raw)
		if base_unc != targ_unc { return false }
		base := strings.trim_right(base_s, "/\\")
		target := strings.trim_right(targ_s, "/\\")
		if base == "" {
			return len(target) > 0 && (base_unc || target[0] == '/' || target[0] == '\\')
		}
		if len(target) < len(base) { return false }
		for i in 0 ..< len(base) {
			ca, cb := target[i], base[i]
			if ca == '/' { ca = '\\' }
			if cb == '/' { cb = '\\' }
			if ca >= 'A' && ca <= 'Z' { ca += 32 }
			if cb >= 'A' && cb <= 'Z' { cb += 32 }
			if ca != cb { return false }
		}
		return len(target) == len(base) || target[len(base)] == '/' || target[len(base)] == '\\'
	} else {
		base := strings.trim_right(base_raw, "/")
		target := strings.trim_right(target_raw, "/")
		if base == "" {
			return len(target_raw) > 0 && target_raw[0] == '/'
		}
		return target == base || (len(target) > len(base) && target[len(base)] == '/' && strings.has_prefix(target, base))
	}
}

@(private)
Contained_Open_Status :: enum u8 {
	Ok,
	Forbidden,
	Not_Found,
	Too_Large,
	Io_Error,
}

// Opens a regular file contained under canonical `canon_base` (when non-empty), verifying
// pre-open canonical symlink containment, optional non-blocking `lstat`/`stat` type gate,
// TOCTOU-safe `fstat` regular-file + `fullpath` containment, and optional `max_bytes` size cap.
@(private, optimization_mode = "favor_size")
open_contained_regular_file :: proc(
	canon_base, cand: string,
	max_bytes: u64,
	alloc: runtime.Allocator,
	check_lstat := false,
) -> (f: ^os.File, canon_path: string, fi: os.File_Info, status: Contained_Open_Status) {
	if check_lstat {
		if lfi, lerr := os.lstat(cand, alloc); lerr == nil {
			ltype := lfi.type
			os.file_info_delete(lfi, alloc)
			if ltype == .Symlink {
				sfi, serr := os.stat(cand, alloc)
				if serr != nil { return nil, "", {}, .Forbidden }
				stype := sfi.type
				os.file_info_delete(sfi, alloc)
				if stype != .Regular { return nil, "", {}, .Forbidden }
			} else if ltype != .Regular {
				return nil, "", {}, .Forbidden
			}
		} else {
			return nil, "", {}, .Not_Found if (lerr == os.General_Error.Not_Exist || lerr == .Not_Exist) else .Io_Error
		}
	}

	open_path: string
	if canon_base != "" {
		rc_path, rc_ok := canonical_path_of(cand, alloc)
		if !rc_ok || rc_path == "" {
			delete(rc_path, alloc)
			return nil, "", {}, .Forbidden if check_lstat else .Not_Found
		}
		if (is_unc_or_device_path(rc_path) && ODIN_OS != .Windows) || !path_is_within(canon_base, rc_path) {
			delete(rc_path, alloc)
			return nil, "", {}, .Forbidden
		}
		open_path = rc_path
	} else {
		cp, cerr := strings.clone(cand, alloc)
		if cerr != nil { return nil, "", {}, .Io_Error }
		open_path = cp
	}

	open_flags := os.File_Flags{.Read, .Non_Blocking} when ODIN_OS != .Windows else os.O_RDONLY
	tf, ferr := os.open(open_path, open_flags)
	if ferr != nil {
		delete(open_path, alloc)
		return nil, "", {}, .Not_Found if (ferr == os.General_Error.Not_Exist || ferr == .Not_Exist) else .Io_Error
	}
	tfi, fi_err := os.fstat(tf, alloc)
	if fi_err != nil {
		_ = os.close(tf)
		delete(open_path, alloc)
		return nil, "", {}, .Io_Error
	}
	if tfi.type != .Regular || (canon_base != "" && (tfi.fullpath == "" || !path_is_within(canon_base, tfi.fullpath))) {
		os.file_info_delete(tfi, alloc)
		_ = os.close(tf)
		delete(open_path, alloc)
		return nil, "", {}, .Forbidden
	}
	if max_bytes > 0 && tfi.size > 0 && u64(tfi.size) > max_bytes {
		os.file_info_delete(tfi, alloc)
		_ = os.close(tf)
		delete(open_path, alloc)
		return nil, "", {}, .Too_Large
	}
	return tf, open_path, tfi, .Ok
}

// Maps `uri` to a lexically contained local candidate path and its canonical containment base (`canon_base`).
// Supports `file://` / relative paths (under `rc.dir`) and explicit `URL_PREFIX=DIR` mounts in `rc.mounts`.
@(private = "file", optimization_mode = "favor_size")
schema_vfs_resolve_uri :: proc(rc: ^Ref_Ctx, uri: string, alloc: runtime.Allocator) -> (cand, canon_base: string, ok: bool) {
	clean_uri, _, _ := strings.partition(uri, "#")
	if len(rc.mounts) > 0 {
		best_idx, best_len := -1, -1
		best_rel := ""
		for m, i in rc.mounts {
			if !strings.has_prefix(clean_uri, m.prefix) { continue }
			rel := clean_uri[len(m.prefix):]
			if len(m.prefix) > 0 && m.prefix[len(m.prefix) - 1] != '/' {
				if len(rel) == 0 || rel[0] != '/' { continue }
				rel = rel[1:]
			}
			if len(m.prefix) > best_len {
				best_idx, best_len, best_rel = i, len(m.prefix), rel
			}
		}
		if best_idx >= 0 {
			if best_rel == "" || best_rel[0] == '/' || best_rel[0] == '\\' {
				rc.containment_rejected = true
				return "", "", false
			}
			iter := best_rel
			for seg in strings.split_iterator(&iter, "/") {
				if seg == ".." || strings.contains_rune(seg, '\\') {
					rc.containment_rejected = true
					return "", "", false
				}
			}
			m := rc.mounts[best_idx]
			mbase, mbok := canonical_path_of(m.dir, alloc)
			if !mbok { return "", "", false }
			lex_cand, lex_ok := lexical_contain_path(mbase, m.dir, best_rel, alloc)
			if !lex_ok {
				delete(mbase, alloc)
				rc.containment_rejected = true
				return "", "", false
			}
			return lex_cand, mbase, true
		}
	}

	resolve_rc_base :: proc(dir: string, alloc: runtime.Allocator) -> (string, bool) {
		if dir == "" { return "", true }
		return canonical_path_of(dir, alloc)
	}

	u := rules.uri_split(clean_uri)
	u_scheme, u_has_scheme := u.scheme, u.has_scheme
	is_win_drive := ODIN_OS == .Windows && len(u_scheme) == 1 && len(clean_uri) >= 2 && clean_uri[1] == ':'
	is_file_scheme := u_has_scheme && strings.equal_fold(u_scheme, "file")
	if u_has_scheme && !is_win_drive && !is_file_scheme {
		if hit, hok := schema_ref_index_lookup(rc, clean_uri, alloc); hok {
			if b, bok := resolve_rc_base(rc.dir, alloc); bok {
				return hit, b, true
			}
			delete(hit, alloc)
		}
		return "", "", false
	}
	path, path_owned, is_file_uri, pok := parse_local_file_uri(clean_uri, alloc)
	defer if path_owned { delete(path, alloc) }
	if !pok || (is_file_scheme && !is_file_uri) {
		rc.containment_rejected = true
		return "", "", false
	}

	// Lexically validate containment BEFORE touching the filesystem (`os.exists` / `os.open`) on all platforms.
	base, bok := resolve_rc_base(rc.dir, alloc)
	if !bok { return "", "", false }

	lex_cand, lex_ok := lexical_contain_path(base, rc.dir, path, alloc)
	if !lex_ok {
		// Never probe external paths on disk; only allow an explicit indexed `$id` inside `rc.dir`.
		if is_file_uri {
			if hit, hok := schema_ref_index_lookup(rc, clean_uri, alloc); hok {
				return hit, base, true
			}
		}
		delete(base, alloc)
		rc.containment_rejected = true
		return "", "", false
	}
	if rc.index != nil && !os.exists(lex_cand) {
		if hit, hok := schema_ref_index_lookup(rc, clean_uri, alloc); hok {
			delete(lex_cand, alloc)
			return hit, base, true
		}
		if is_file_uri && base != "" && path_is_within(base, lex_cand) && len(lex_cand) > len(base) {
			rel_id := strings.trim_left(lex_cand[len(base):], "/\\")
			when ODIN_OS == .Windows {
				rel_norm, rel_alloc := strings.replace_all(rel_id, "\\", "/", alloc)
				defer if rel_alloc { delete(rel_norm, alloc) }
				rel_id = rel_norm
			}
			if rel_id != "" {
				if hit, hok := schema_ref_index_lookup(rc, rel_id, alloc); hok {
					delete(lex_cand, alloc)
					return hit, base, true
				}
			}
		}
	}
	return lex_cand, base, true
}

// Opens a regular file lexically and canonically contained under `dir` (no URI `#` parsing).
@(private, optimization_mode = "favor_size")
open_contained_in_dir :: proc(dir, path: string, max_bytes: u64, alloc: runtime.Allocator) -> (f: ^os.File, open_path: string, fi: os.File_Info, status: Contained_Open_Status) {
	base := ""
	if dir != "" {
		bok: bool
		base, bok = canonical_path_of(dir, alloc)
		if !bok { return nil, "", {}, .Forbidden }
	}
	defer delete(base, alloc)
	cand, lex_ok := lexical_contain_path(base, dir, path, alloc)
	if !lex_ok { return nil, "", {}, .Forbidden }
	defer delete(cand, alloc)
	return open_contained_regular_file(base, cand, max_bytes, alloc)
}

@(private = "file", optimization_mode = "favor_size")
ref_compile_error :: proc(msg: string, alloc: runtime.Allocator) -> schema.Error {
	if msg == "" { return {} }
	return schema.Error{
		kind      = .Compile,
		keyword   = strings.clone("$ref", alloc),
		message   = msg,
		allocator = alloc,
	}
}

@(private, optimization_mode = "favor_size")
schema_vfs_load_doc :: proc(data: rawptr, uri: string, alloc: runtime.Allocator) -> (doc: tape.Document, owned: bool, found: bool, err: schema.Error) {
	rc := (^Ref_Ctx)(data)
	meta_alloc := rc.alloc if rc.alloc.procedure != nil else alloc
	path, canon_base, rok := schema_vfs_resolve_uri(rc, uri, meta_alloc)
	if !rok {
		if rc.index != nil {
			if rc.index_lock != nil { sync.mutex_lock(rc.index_lock) }
			truncated := schema_ref_index_truncated(rc.index)
			parts_buf: [256]u8
			parts := schema_ref_truncation_parts(parts_buf[:], rc.index) if truncated else ""
			if rc.index_lock != nil { sync.mutex_unlock(rc.index_lock) }
			if truncated {
				// The `$id` index was truncated by a cap: report the budget failure instead of
				// letting the lookup miss decay into a generic unresolvable-$ref error.
				msg := fmt.aprintf("budget exceeded: --schema-ref index truncated (%s); $ref %q may lie beyond the cap", parts, uri, allocator = alloc)
				return {}, false, false, ref_compile_error(msg, alloc)
			}
		}
		return {}, false, false, {}
	}
	defer delete(path, meta_alloc)
	defer delete(canon_base, meta_alloc)
	budget_exceeded := false
	tf, open_path, tfi, ost := open_contained_regular_file(canon_base, path, rc.budget.memory, meta_alloc)
	if ost != .Ok {
		if ost == .Forbidden { rc.containment_rejected = true }
		if ost == .Too_Large {
			msg := fmt.aprintf("budget exceeded: $ref %q exceeds the memory limit (--max-memory)", uri, allocator = alloc)
			return {}, false, false, ref_compile_error(msg, alloc)
		}
		return {}, false, false, {}
	}
	raw, rd_ok := read_open_file_heap(tf, open_path, int(tfi.size), {}, alloc, rc.budget.memory, &budget_exceeded)
	os.file_info_delete(tfi, meta_alloc)
	_ = os.close(tf)
	delete(open_path, meta_alloc)
	if !rd_ok {
		if budget_exceeded {
			msg := fmt.aprintf("budget exceeded: $ref %q exceeds the memory limit (--max-memory)", uri, allocator = alloc)
			return {}, false, false, ref_compile_error(msg, alloc)
		}
		return {}, false, false, {}
	}
	dsp, _, has_fmt := detect_path_format(path)
	te, has_te := engine.entry_of_spec(dsp)
	if !has_fmt || !has_te {
		te, _ = engine.entry_of_id(rc.default_id)
	}
	bo := tape.Options{budget = rc.budget, dups = rc.dups}
	sp_load := te.spec
	if te.family == .Yaml {
		if rc.yaml_schema_set { bo.format = tape.Yaml_Options{dialect = rc.yaml_schema} }
		if (rc.yaml_schema_set && rc.yaml_schema == .Yaml_1_1) || rc.default_id == .Yaml_Merge {
			sp_load = engine.spec_of_id(.Yaml_Merge)
		}
	}
	built, berr := engine.build(raw, sp_load, bo, alloc)
	if berr != nil {
		delete(raw, alloc)
		return {}, false, false, schema.Error{
			kind      = .Parse,
			keyword   = strings.clone("$ref", alloc),
			message   = strings.clone("cannot read the text a loader gave", alloc),
			tape_err  = berr,
			allocator = alloc,
		}
	}
	if !tape.adopt_src(&built, raw) {
		tape.clear_borrowed_archive(&built, raw)
		delete(raw, alloc)
	}
	return built, true, true, {}
}

// Returns true when XML bytes begin with a prolog containing `<!DOCTYPE ... [...]>` (an internal DTD subset).
@(private, optimization_mode = "favor_size")
has_internal_doctype_subset :: proc(data: []u8) -> bool {
	s := string(data)
	i := 3 if has_utf8_bom(data) else 0
	is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
		return c == ' ' || c == '\t' || c == '\r' || c == '\n'
	}
	for {
		for i < len(s) && is_ws(s[i]) { i += 1 }
		if i >= len(s) || s[i] != '<' { return false }
		if strings.has_prefix(s[i:], "<?") {
			end := strings.index(s[i + 2:], "?>")
			if end < 0 { return false }
			i += 4 + end
			continue
		}
		if strings.has_prefix(s[i:], "<!--") {
			end := strings.index(s[i + 4:], "-->")
			if end < 0 { return false }
			i += 7 + end
			continue
		}
		if strings.has_prefix(s[i:], "<!DOCTYPE") && i + 9 < len(s) && is_ws(s[i + 9]) {
			j, quote := i + 9, byte(0)
			for j < len(s) {
				c := s[j]
				if quote != 0 {
					if c == quote { quote = 0 }
				} else if c == '"' || c == '\'' {
					quote = c
				} else if c == '[' {
					return true
				} else if c == '>' {
					return false
				}
				j += 1
			}
			return false
		}
		return false
	}
}

// Sniffs XML/stdin schema bytes to distinguish W3C XSD (`<*:schema ... http://www.w3.org/2001/XMLSchema ...>`),
// an XML document with an internal DTD subset (`<!DOCTYPE ... [...]>`), or standalone DTD declarations
// (`<!ELEMENT` / `<!ATTLIST` / `<!ENTITY` / `<!NOTATION`).
@(private = "file", optimization_mode = "favor_size")
sniff_xml_schema_kind :: proc(data: []u8) -> (is_xsd, is_dtd: bool) {
	s := string(data)
	i := 3 if has_utf8_bom(transmute([]u8)s) else 0
	is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
		return c == ' ' || c == '\t' || c == '\r' || c == '\n'
	}
	for {
		for i < len(s) && is_ws(s[i]) { i += 1 }
		if i >= len(s) || s[i] != '<' { return false, false }
		if strings.has_prefix(s[i:], "<?") {
			end := strings.index(s[i + 2:], "?>")
			if end < 0 { return false, false }
			i += 4 + end
			continue
		}
		if strings.has_prefix(s[i:], "<!--") {
			end := strings.index(s[i + 4:], "-->")
			if end < 0 { return false, false }
			i += 7 + end
			continue
		}
		if strings.has_prefix(s[i:], "<!DOCTYPE") && i + 9 < len(s) && is_ws(s[i + 9]) {
			j, quote := i + 9, byte(0)
			for j < len(s) {
				c := s[j]
				if quote != 0 {
					if c == quote { quote = 0 }
				} else if c == '"' || c == '\'' {
					quote = c
				} else if c == '[' {
					return false, true
				} else if c == '>' {
					i = j + 1
					break
				}
				j += 1
			}
			if j >= len(s) { return false, false }
			continue
		}
		if strings.has_prefix(s[i:], "<!ELEMENT") || strings.has_prefix(s[i:], "<!ATTLIST") ||
		   strings.has_prefix(s[i:], "<!ENTITY") || strings.has_prefix(s[i:], "<!NOTATION") {
			return false, true
		}
		name_start := i + 1
		name_end := name_start
		for name_end < len(s) && !is_ws(s[name_end]) && s[name_end] != '>' && s[name_end] != '/' {
			name_end += 1
		}
		tag := s[name_start:name_end]
		if colon := strings.last_index_byte(tag, ':'); colon >= 0 { tag = tag[colon + 1:] }
		if tag != "schema" { return false, false }
		j, quote := name_end, byte(0)
		for j < len(s) {
			c := s[j]
			if quote != 0 {
				if c == quote { quote = 0 }
			} else if c == '"' || c == '\'' {
				quote = c
			} else if c == '>' {
				break
			}
			j += 1
		}
		return strings.contains(s[name_end:min(j, len(s))], "http://www.w3.org/2001/XMLSchema"), false
	}
}

@(private, optimization_mode = "favor_size")
compile_schema_file :: proc(o: ^Options, path: string, stderr_w: io.Writer, alloc: runtime.Allocator, stdin_override: Maybe([]u8) = nil, ddl_table_out: ^string = nil, strict_ddl_checks := true, ref_index: ^Schema_Ref_Index = nil, stdin_capture: ^[]u8 = nil) -> (^schema.Compiled, bool) {
	if o.schema_ref != "" && !os.is_dir(o.schema_ref) {
		fmt.wprintf(stderr_w, "stury: error: --schema-ref %s is not a directory\n", o.schema_ref)
		return nil, false
	}
	for m in o.schema_ref_maps {
		if !os.is_dir(m.dir) {
			fmt.wprintf(stderr_w, "stury: error: --schema-ref %s is not a directory\n", m.dir)
			return nil, false
		}
	}
	data: []u8
	rok: bool
	if ov, has_ov := stdin_override.?; path == "-" && has_ov {
		cp, aerr := slice.clone(ov, alloc)
		if aerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return nil, false
		}
		data, rok = cp, true
	} else {
		data, rok = read_path_or_stdin(path, path == "-", stderr_w, alloc, max_memory = o.budget.memory)
	}
	if !rok { return nil, false }
	if stdin_capture != nil && stdin_capture^ == nil && path == "-" {
		cp, cerr := slice.clone(data, alloc)
		if cerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			delete(data, alloc)
			return nil, false
		}
		stdin_capture^ = cp
	}
	given := false // the schema document took `data`, whose bytes its values view
	defer if !given { delete(data, alloc) }

	dir := o.schema_ref if o.schema_ref != "" else filepath.dir(path)
	if dir == "" { dir = "." }
	schema_from := o.command == .Schema && o.has_from
	sp := o.from_spec if schema_from else engine.spec_of_id(.Json)
	if !schema_from {
		if dsp, _, ok := detect_path_format(path); ok { sp = dsp }
	}
	sp = promote_yaml_spec(o, sp)
	se, _ := engine.entry_of_spec(sp)
	schema_r := engine.schema_reader(se.id)
	default_id := se.id
	if schema_r.format == nil || schema_r.reads == nil || schema_r.reads.build == nil {
		schema_r = engine.schema_reader(.Json)
		default_id = .Json
	}
	local_index: Schema_Ref_Index
	use_index := ref_index
	if use_index == nil {
		schema_ref_index_init(&local_index, alloc)
		use_index = &local_index
	}
	defer if ref_index == nil { schema_ref_index_destroy(&local_index) }
	rc := Ref_Ctx{
		dir             = dir,
		mounts          = o.schema_ref_maps[:],
		index           = use_index,
		default_id      = default_id,
		dups            = o.dups,
		budget          = o.budget,
		yaml_schema     = o.yaml_schema,
		yaml_schema_set = o.yaml_schema_set,
		alloc           = alloc,
	}
	base_uri := path
	base_uri_owned := false
	if path != "" && path != "-" {
		if ap, aerr := os.get_absolute_path(path, alloc); aerr == nil {
			base_uri = path_to_file_uri(ap, alloc)
			delete(ap, alloc)
			base_uri_owned = true
		}
	}
	defer if base_uri_owned { delete(base_uri, alloc) }
	sopts := schema.Options{
		format_assert = o.format_assert,
		skip_formats  = o.no_formats,
		reader        = schema_r,
		meta          = engine.schema_reader(.Json),
		base          = base_uri,
		loader        = {data = &rc, load_doc = schema_vfs_load_doc},
		draft         = o.schema_draft,
		dups          = o.dups,
		budget        = o.budget,
	}
	ext := filepath.ext(path)
	is_ddl := is_ddl_schema_path(path) || (path == "-" && ddl.looks_like_ddl(data))
	is_xsd := strings.equal_fold(ext, ".xsd")
	is_dtd := strings.equal_fold(ext, ".dtd")
	if !is_ddl && !is_xsd && !is_dtd && (strings.equal_fold(ext, ".xml") || ext == "" || path == "-") {
		is_xsd, is_dtd = sniff_xml_schema_kind(data)
	}
	if o.schema_table != "" && !is_ddl {
		fmt.wprintf(stderr_w, "stury: error: --table %q applies only to SQL DDL schemas, not %s\n", o.schema_table, path)
		return nil, false
	}
	if is_ddl || is_xsd || is_dtd {
		d: engine.Schema_Description
		if is_ddl {
			derr: ddl.Error
			d, derr = ddl.compile_description(data, {table_name = o.schema_table, as_array = o.schema_as_array}, alloc)
			if derr.kind != .None {
				if derr.kind == .No_Table && derr.table != "" {
					fmt.wprintf(stderr_w, "stury: error: schema %s: table %q not found in SQL DDL\n", path, derr.table)
				} else if derr.line > 0 {
					fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s\n", path, derr.line, derr.col, derr.message)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, derr.message)
				}
				ddl.error_destroy(&derr)
				return nil, false
			}
			if sext, is_sql := d.ext.(engine.Sql_Table_Ext); is_sql {
				if sext.uncompiled_checks > 0 {
					if strict_ddl_checks {
						engine.destroy_schema_description(&d)
						fmt.wprintf(stderr_w, "stury: error: schema %s has %d unsupported CHECK constraint(s) that cannot be enforced\n", path, sext.uncompiled_checks)
						return nil, false
					}
					if stderr_w.procedure != nil {
						fmt.wprintf(stderr_w, "stury: warning: schema %s has %d unsupported CHECK constraint(s) ignored\n", path, sext.uncompiled_checks)
					}
				}
				if sext.table_count > 1 && o.schema_table == "" && stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: warning: schema %s defines %d tables; using first table %q (use --table NAME to select another)\n", path, sext.table_count, sext.table_name)
				}
				if ddl_table_out != nil && sext.table_name != "" {
					ddl_table_out^ = strings.clone(sext.table_name, alloc)
				}
			}
		} else {
			xerr: xsd.Error
			if is_xsd {
				xml_sp := engine.spec_of_id(.Xml)
				xdoc, berr := engine.build(data, xml_sp, {budget = o.budget, dups = .Group}, alloc)
				if berr != nil {
					_ = print_tape_error(stderr_w, path, berr, data, xml_sp)
					return nil, false
				}
				d, xerr = xsd.compile_xsd(&xdoc, {budget = o.budget}, alloc)
				tape.destroy_document(&xdoc)
			} else {
				d, xerr = xsd.compile_dtd(data, {budget = o.budget}, alloc)
			}
			if xerr.kind == .None && stderr_w.procedure != nil {
				if xext, is_xml := d.ext.(engine.Xml_Schema_Ext); is_xml && xext.root_candidates > 1 {
					fmt.wprintf(stderr_w, "stury: warning: schema %s defines %d root elements; using %q\n", path, xext.root_candidates, xext.root_element)
				}
			}
			if xerr.kind != .None {
				loc_buf: [64]u8
				loc := fmt.bprintf(loc_buf[:], ":%d:%d", xerr.line, xerr.col) if xerr.line > 0 else ""
				if xerr.name != "" {
					fmt.wprintf(stderr_w, "stury: error: schema %s%s: %s (%s)\n", path, loc, xerr.message, xerr.name)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema %s%s: %s\n", path, loc, xerr.message)
				}
				xsd.error_destroy(&xerr)
				return nil, false
			}
		}
		desc, aerr := new(engine.Schema_Description, alloc)
		if aerr != nil || desc == nil {
			engine.destroy_schema_description(&d)
			fmt.wprintf(stderr_w, "stury: error: schema %s: out of memory\n", path)
			return nil, false
		}
		desc^ = d
		c, cerr := schema.compile_description(desc, sopts, alloc)
		if cerr.kind != .None {
			engine.destroy_schema_description(desc)
			free(desc, alloc)
			fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, cerr.message)
			schema.error_destroy(&cerr)
			return nil, false
		}
		c.owns_description = true
		return c, true
	}
	// Only JSON/JSONC/JSON5, YAML, and TOML can carry JSON Schema documents; reject non-schema
	// XML/HTML/tabular/binary files instead of compiling them into an accept-all empty schema.
	if !is_json_schema_entry(se) || strings.equal_fold(ext, ".xml") {
		fmt.wprintf(stderr_w, "stury: error: schema %s: not a recognized schema file (expected JSON Schema, XSD, DTD, or SQL DDL)\n", path)
		return nil, false
	}
	bo := tape.Options{budget = o.budget, dups = o.dups}
	if se.family == .Yaml && o.yaml_schema_set {
		bo.format = tape.Yaml_Options{dialect = o.yaml_schema}
	}
	doc, berr := engine.build(data, sp, bo, alloc)
	if berr != nil {
		_ = print_tape_error(stderr_w, path, berr, data, sp)
		return nil, false
	}
	c, cerr := schema.compile_owned_document(doc, tape.ROOT, sopts, alloc)
	if c != nil {
		if tape.adopt_src(&c.doc, data) {
			given = true
		} else {
			tape.clear_borrowed_archive(&c.doc, data)
		}
	}
	if cerr.kind != .None {
		containment_rejected := rc.containment_rejected
		err_path, err_data, err_sp, err_binary := path, data, sp, se.binary
		ref_owned: []u8
		defer delete(ref_owned, alloc)
		if len(cerr.file) > 0 && cerr.file != path {
			err_path = cerr.file
			err_data = nil
			err_fs_path, err_fs_owned, _, pok := parse_local_file_uri(cerr.file, alloc)
			defer if err_fs_owned { delete(err_fs_path, alloc) }
			if !pok { err_fs_path = cerr.file }
			if cand_p, canon_b, cand_ok := schema_vfs_resolve_uri(&rc, cerr.file, alloc); cand_ok {
				defer delete(cand_p, alloc)
				defer delete(canon_b, alloc)
				err_fs_path = cand_p
				if tf, op, tfi, ost := open_contained_regular_file(canon_b, cand_p, rc.budget.memory, alloc); ost == .Ok {
					if rf, rok2 := read_open_file_heap(tf, op, int(tfi.size), {}, alloc, rc.budget.memory); rok2 {
						ref_owned, err_data = rf, rf
					}
					os.file_info_delete(tfi, alloc)
					_ = os.close(tf)
					delete(op, alloc)
				}
				if rsp, _, fmt_ok := detect_path_format(err_fs_path); fmt_ok {
					err_sp = rsp
					if rse, ok2 := engine.entry_of_spec(rsp); ok2 { err_binary = rse.binary }
				}
			} else if rsp, _, fmt_ok := detect_path_format(err_fs_path); fmt_ok {
				err_sp = rsp
				if rse, ok2 := engine.entry_of_spec(rsp); ok2 { err_binary = rse.binary }
			}
		}
		err_msg, err_msg_owned := cerr.message, false
		if containment_rejected && cerr.kind != .Parse {
			hint := fmt.aprintf("%s (hint: external $ref is outside the schema directory %q; pass --schema-ref <dir> to allow references within <dir>)", cerr.message, dir, allocator = alloc) if o.schema_ref == "" else fmt.aprintf("%s (hint: external $ref is outside --schema-ref %q; pass a broader --schema-ref <dir> or --schema-ref URL=DIR)", cerr.message, o.schema_ref, allocator = alloc)
			if hint != "" { err_msg, err_msg_owned = hint, true }
		}
		defer if err_msg_owned { delete(err_msg, alloc) }
		if cerr.kind == .Parse && cerr.tape_err != nil {
			_ = print_tape_error(stderr_w, err_path, cerr.tape_err, err_data, err_sp)
		} else if cerr.at != tape.NO_BYTE && !err_binary && len(err_data) > 0 {
			print_located_error(stderr_w, "stury: error: schema", err_path, err_data, cerr.at, err_msg)
		} else {
			fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", err_path, err_msg)
		}
		schema.error_destroy(&cerr)
		return nil, false
	}
	if want_draft, has_draft := o.schema_draft.?; has_draft && c.declared_schema && c.draft != want_draft {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: warning: schema %s declares $schema (%s); ignoring --schema-draft %s\n", path, SCHEMA_DRAFT_CHOICES[c.draft], SCHEMA_DRAFT_CHOICES[want_draft])
		}
	}
	// Reject non-empty JSON/YAML/TOML objects that contain zero recognized JSON Schema keywords
	// (e.g. a data or config file passed by mistake). Empty `{}` and boolean schemas remain valid.
	if !schema_root_looks_valid(&c.doc, c.draft, alloc) {
		schema.destroy(c)
		fmt.wprintf(stderr_w, "stury: error: schema %s: object contains no recognized JSON Schema keywords (use an empty object or true for an accept-all schema)\n", path)
		return nil, false
	}
	schema_ref_index_maybe_warn(use_index, stderr_w, dir)
	return c, true
}

@(private = "file", optimization_mode = "favor_size")
schema_root_looks_valid :: proc(doc: ^tape.Document, draft: schema.Draft, alloc: runtime.Allocator) -> bool {
	if doc == nil || len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object { return true }
	rd := tape.Reader{doc = doc}
	c, p, cerr := tape.children(rd, tape.ROOT, alloc)
	if cerr != nil || p != .Found { return true }
	defer tape.destroy_children(&c)
	count := 0
	buf: [128]u8 = ---
	for {
		kn, _, np := tape.next_child(rd, &c)
		if np != .Found { break }
		count += 1
		if kn != tape.NO_NODE && int(kn) < len(doc.nodes) {
			if txt, ok := tape.node_text(doc, doc.nodes[kn], buf[:]); ok && schema.is_known_keyword(txt, draft) {
				return true
			}
		}
	}
	return count == 0
}
