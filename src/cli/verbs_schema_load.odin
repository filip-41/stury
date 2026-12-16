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
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"

// Schema compilation and path-contained `$ref` loader.

@(private)
Ref_Ctx :: struct {
	dir:                  string,
	mounts:               []Schema_Ref_Map,
	index:                ^Schema_Ref_Index,
	index_lock:           ^sync.Mutex,
	default_id:           engine.Format_Id,
	dups:                 tape.Duplicates,
	budget:               tape.Budget,
	yaml_schema:          tape.Yaml_Dialect,
	yaml_schema_set:      bool,
	containment_rejected: bool,
	alloc:                runtime.Allocator,
}

@(private = "file", optimization_mode = "favor_size")
path_to_file_uri :: proc(ap: string, alloc: runtime.Allocator) -> string {
	norm, was_alloc := strings.replace_all(ap, "\\", "/", alloc)
	defer if was_alloc { delete(norm, alloc) }
	if len(norm) > 0 && norm[0] == '/' {
		return strings.concatenate({"file://", norm}, alloc)
	}
	return strings.concatenate({"file:///", norm}, alloc)
}

@(private, optimization_mode = "favor_size")
is_unc_or_device_path :: proc "contextless" (p: string) -> bool {
	if len(p) < 2 {
		return false
	}
	// Reject UNC (`\\host\share`, `//host/share`), mixed-slash prefixes (`/\`, `\/`),
	// and Win32 extended/device namespaces (`\\?\`, `\\.\`, `//?/`, `//./`, `\??\`).
	if (p[0] == '\\' || p[0] == '/') && (p[1] == '\\' || p[1] == '/') {
		return true
	}
	if len(p) >= 4 && p[0] == '\\' && p[1] == '?' && p[2] == '?' && p[3] == '\\' {
		return true
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
parse_local_file_uri :: proc(uri: string) -> (path: string, is_file_uri: bool, ok: bool) {
	if len(uri) == 0 || strings.index_byte(uri, 0) >= 0 {
		return "", false, false
	}
	if len(uri) >= 7 && strings.equal_fold(uri[:7], "file://") {
		rest := uri[7:]
		if len(rest) >= 10 && strings.equal_fold(rest[:10], "localhost/") {
			rest = rest[9:]
		}
		// Require empty/localhost authority (`file:///...`); reject remote host authorities (`file://host/...`)
		// and UNC/device paths (`file:////host/share`, `file:///\\host\share`, `file:///?/...`).
		if len(rest) == 0 || rest[0] != '/' || is_unc_or_device_path(rest) {
			return "", true, false
		}
		p := rest
		when ODIN_OS == .Windows {
			if len(p) >= 3 && p[0] == '/' && p[2] == ':' {
				p = p[1:]
			}
		}
		if is_unc_or_device_path(p) {
			return "", true, false
		}
		return p, true, true
	}
	if is_unc_or_device_path(uri) {
		return "", false, false
	}
	return uri, false, true
}

@(private = "file", optimization_mode = "favor_size")
file_uri_to_path :: proc(uri: string) -> string {
	p, _, ok := parse_local_file_uri(uri)
	return p if ok else uri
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
		if cand[0] == '/' || cand[0] == '\\' {
			return "", false
		}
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
	if base == "" {
		return resolved, true
	}
	if path_is_within(base, resolved) {
		return resolved, true
	}
	// If `contain_dir` has a symlinked ancestor (e.g. macOS `/var` -> `/private/var`), allow an absolute
	// path lexically under `contain_dir` and rebase it onto canonical `base` without probing `cand`.
	if contain_dir != "" && !is_unc_or_device_path(contain_dir) {
		lex_dir: string
		if filepath.is_abs(contain_dir) {
			if cl, cerr := filepath.clean(contain_dir, alloc); cerr == nil {
				lex_dir = cl
			}
		} else if cwd, werr := os.get_working_directory(alloc); werr == nil {
			defer delete(cwd, alloc)
			if j, jerr := filepath.join({cwd, contain_dir}, alloc); jerr == nil {
				defer delete(j, alloc)
				if cl, cerr := filepath.clean(j, alloc); cerr == nil {
					lex_dir = cl
				}
			}
		}
		defer if lex_dir != "" { delete(lex_dir, alloc) }
		if lex_dir != "" && path_is_within(lex_dir, resolved) {
			rel := strings.trim_left(resolved[len(lex_dir):], "/\\")
			delete(resolved, alloc)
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
		strip_ext :: proc "contextless" (s: string) -> string {
			return s[4:] if len(s) >= 4 && s[0] == '\\' && s[1] == '\\' && s[2] == '?' && s[3] == '\\' else s
		}
		base := strings.trim_right(strip_ext(base_raw), "/\\")
		target := strings.trim_right(strip_ext(target_raw), "/\\")
		if base == "" {
			return len(target) > 0 && (target[0] == '/' || target[0] == '\\')
		}
		if len(target) < len(base) {
			return false
		}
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

// Maps `uri` to a local candidate path and its containment directory.
// Supports `file://` / relative paths (under `rc.dir`) and explicit `URL_PREFIX=DIR` mounts in `rc.mounts`.
@(private = "file", optimization_mode = "favor_size")
schema_vfs_resolve_uri :: proc(rc: ^Ref_Ctx, uri: string, alloc: runtime.Allocator) -> (cand, base_dir: string, cand_owned, ok: bool) {
	clean_uri, _, _ := strings.partition(uri, "#")
	if len(rc.mounts) > 0 {
		best_idx := -1
		best_len := -1
		best_rel := ""
		for m, i in rc.mounts {
			if !strings.has_prefix(clean_uri, m.prefix) { continue }
			rel := clean_uri[len(m.prefix):]
			if len(m.prefix) > 0 && m.prefix[len(m.prefix) - 1] != '/' {
				if len(rel) == 0 || rel[0] != '/' { continue }
				rel = rel[1:]
			}
			if len(m.prefix) > best_len {
				best_idx = i
				best_len = len(m.prefix)
				best_rel = rel
			}
		}
		if best_idx >= 0 {
			if best_rel == "" || best_rel[0] == '/' || best_rel[0] == '\\' {
				rc.containment_rejected = true
				return "", "", false, false
			}
			for seg in strings.split_iterator(&best_rel, "/") {
				if seg == ".." || strings.contains_rune(seg, '\\') {
					rc.containment_rejected = true
					return "", "", false, false
				}
			}
			// Recompute `rel` since `split_iterator` advanced `best_rel`.
			m := rc.mounts[best_idx]
			rel := clean_uri[len(m.prefix):]
			if len(m.prefix) > 0 && m.prefix[len(m.prefix) - 1] != '/' && len(rel) > 0 && rel[0] == '/' {
				rel = rel[1:]
			}
			// Anchor the mount directory at the process cwd so `URL_PREFIX=DIR` resolves
			// identically for relative and absolute DIR (the containment base is
			// canonicalized from `m.dir` by the caller).
			mount_dir := m.dir
			mount_dir_owned := false
			if !filepath.is_abs(mount_dir) {
				ad, aerr := os.get_absolute_path(mount_dir, alloc)
				if aerr != nil { return "", "", false, false }
				mount_dir = ad
				mount_dir_owned = true
			}
			defer if mount_dir_owned { delete(mount_dir, alloc) }
			j, je := filepath.join({mount_dir, rel}, alloc)
			if je != nil { return "", "", false, false }
			return j, m.dir, true, true
		}
	}
	u_scheme, u_has_scheme := schema.uri_scheme(clean_uri)
	is_win_drive := ODIN_OS == .Windows && len(u_scheme) == 1 && len(clean_uri) >= 2 && clean_uri[1] == ':'
	is_file_scheme := u_has_scheme && strings.equal_fold(u_scheme, "file")
	is_non_file_uri := u_has_scheme && !is_win_drive && !is_file_scheme
	if is_non_file_uri {
		if rc.index != nil {
			if hit, hok := schema_ref_index_lookup(rc.index, rc.index_lock, rc.dir, clean_uri, rc.dups, rc.budget, rc.yaml_schema, rc.yaml_schema_set, alloc); hok {
				return hit, rc.dir, true, true
			}
		}
		return "", "", false, false
	}
	path, is_file_uri, pok := parse_local_file_uri(clean_uri)
	if !pok || (is_file_scheme && !is_file_uri) {
		rc.containment_rejected = true
		return "", "", false, false
	}

	// Lexically validate containment BEFORE touching the filesystem (`os.exists` / `os.open`) on all platforms.
	base := ""
	if rc.dir != "" {
		if b, bok := canonical_path_of(rc.dir, alloc); bok {
			base = b
		} else {
			return "", "", false, false
		}
	}
	defer if base != "" { delete(base, alloc) }

	lex_cand, lex_ok := lexical_contain_path(base, rc.dir, path, alloc)
	if !lex_ok {
		// Never probe external paths on disk; only allow an explicit indexed `$id` inside `rc.dir`.
		if rc.index != nil && is_file_uri {
			if hit, hok := schema_ref_index_lookup(rc.index, rc.index_lock, rc.dir, clean_uri, rc.dups, rc.budget, rc.yaml_schema, rc.yaml_schema_set, alloc); hok {
				return hit, rc.dir, true, true
			}
		}
		rc.containment_rejected = true
		return "", "", false, false
	}
	if rc.index != nil && !os.exists(lex_cand) {
		if hit, hok := schema_ref_index_lookup(rc.index, rc.index_lock, rc.dir, clean_uri, rc.dups, rc.budget, rc.yaml_schema, rc.yaml_schema_set, alloc); hok {
			delete(lex_cand, alloc)
			return hit, rc.dir, true, true
		}
		if is_file_uri {
			if rc.index_lock != nil { sync.mutex_lock(rc.index_lock) }
			prefix := rc.index.root_dir
			if rc.index_lock != nil { sync.mutex_unlock(rc.index_lock) }
			if prefix != "" && path_is_within(prefix, lex_cand) && len(lex_cand) > len(prefix) + 1 {
				rel_id := strings.trim_left(lex_cand[len(prefix):], "/\\")
				if rel_id != "" {
					if hit, hok := schema_ref_index_lookup(rc.index, rc.index_lock, rc.dir, rel_id, rc.dups, rc.budget, rc.yaml_schema, rc.yaml_schema_set, alloc); hok {
						delete(lex_cand, alloc)
						return hit, rc.dir, true, true
					}
				}
			}
		}
	}
	return lex_cand, rc.dir, true, true
}

@(private, optimization_mode = "favor_size")
schema_vfs_open_contained :: proc(
	rc: ^Ref_Ctx,
	uri: string,
	alloc: runtime.Allocator,
) -> (
	tf: ^os.File,
	canon_path: string,
	tfi: os.File_Info,
	ok: bool,
	budget_exceeded: bool,
) {
	meta_alloc := rc.alloc if rc.alloc.procedure != nil else alloc
	cand, contain_dir, cand_owned, rok := schema_vfs_resolve_uri(rc, uri, meta_alloc)
	if !rok { return nil, "", {}, false, false }
	defer if cand_owned { delete(cand, meta_alloc) }

	base := ""
	if contain_dir != "" {
		b, bok := canonical_path_of(contain_dir, meta_alloc)
		if !bok { return nil, "", {}, false, false }
		base = b
	}
	defer if base != "" { delete(base, meta_alloc) }

	// Pre-open lexical containment check on ALL platforms (rejects UNC/device paths and `..` escapes before any syscall).
	lex_cand, lex_ok := lexical_contain_path(base, contain_dir, cand, meta_alloc)
	if !lex_ok {
		rc.containment_rejected = true
		return nil, "", {}, false, false
	}

	// Pre-open symlink-resolved canonical containment on ALL platforms before opening for reading.
	open_path := lex_cand
	if base != "" {
		rc_path, rc_ok := canonical_path_of(lex_cand, meta_alloc)
		delete(lex_cand, meta_alloc)
		if !rc_ok || rc_path == "" || (is_unc_or_device_path(rc_path) && ODIN_OS != .Windows) || !path_is_within(base, rc_path) {
			if rc_ok && rc_path != "" && ((is_unc_or_device_path(rc_path) && ODIN_OS != .Windows) || !path_is_within(base, rc_path)) {
				rc.containment_rejected = true
			}
			if rc_path != "" { delete(rc_path, meta_alloc) }
			return nil, "", {}, false, false
		}
		open_path = rc_path
	}

	// Open once non-blockingly (`O_NONBLOCK | O_CLOEXEC` on Unix so FIFOs/devices cannot block),
	// then verify regular file + canonical symlink-resolved containment on the open fd (TOCTOU-safe).
	open_flags := os.File_Flags{.Read, .Non_Blocking} when ODIN_OS != .Windows else os.O_RDONLY
	f, ferr := os.open(open_path, open_flags)
	if ferr != nil {
		delete(open_path, meta_alloc)
		return nil, "", {}, false, false
	}
	fi, fi_err := os.fstat(f, meta_alloc)
	if fi_err != nil || fi.type != .Regular || (base != "" && (fi.fullpath == "" || !path_is_within(base, fi.fullpath))) {
		if fi_err == nil && (base != "" && (fi.fullpath == "" || !path_is_within(base, fi.fullpath))) {
			rc.containment_rejected = true
		}
		if fi_err == nil { os.file_info_delete(fi, meta_alloc) }
		_ = os.close(f)
		delete(open_path, meta_alloc)
		return nil, "", {}, false, false
	}
	if rc.budget.memory > 0 && fi.size > 0 && u64(fi.size) > rc.budget.memory {
		os.file_info_delete(fi, meta_alloc)
		_ = os.close(f)
		delete(open_path, meta_alloc)
		return nil, "", {}, false, true
	}
	return f, open_path, fi, true, false
}

@(private, optimization_mode = "favor_size")
schema_vfs_read_contained :: proc(rc: ^Ref_Ctx, uri: string, alloc: runtime.Allocator, budget_exceeded: ^bool = nil, stat_only := false) -> (raw: []u8, ok: bool) {
	meta_alloc := rc.alloc if rc.alloc.procedure != nil else alloc
	tf, open_path, tfi, o_ok, ex := schema_vfs_open_contained(rc, uri, alloc)
	if !o_ok {
		if ex && budget_exceeded != nil { budget_exceeded^ = true }
		return nil, false
	}
	defer os.close(tf)
	defer delete(open_path, meta_alloc)
	defer os.file_info_delete(tfi, meta_alloc)
	if stat_only {
		return nil, true
	}
	return read_open_file_heap(tf, open_path, int(tfi.size), {}, alloc, rc.budget.memory, budget_exceeded)
}

@(private = "file", optimization_mode = "favor_size")
ref_compile_error :: proc(msg: string, alloc: runtime.Allocator) -> schema.Error {
	if msg == "" { return {} }
	return schema.Error{
		kind      = .Compile,
		keyword   = strings.clone("$ref", alloc),
		message   = msg,
		owned     = true,
		allocator = alloc,
	}
}

@(private, optimization_mode = "favor_size")
schema_vfs_load_doc :: proc(data: rawptr, uri: string, alloc: runtime.Allocator) -> (doc: tape.Document, owned: bool, found: bool, err: schema.Error) {
	rc := (^Ref_Ctx)(data)
	meta_alloc := rc.alloc if rc.alloc.procedure != nil else alloc
	path, _, path_owned, rok := schema_vfs_resolve_uri(rc, uri, meta_alloc)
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
	defer if path_owned { delete(path, meta_alloc) }
	dsp, _, has_fmt := detect_path_format(path)
	te, has_te := engine.entry_of_spec(dsp)
	use_load_bytes := !has_fmt || !has_te || (te.id == rc.default_id && !(te.family == .Yaml && rc.yaml_schema_set))
	if use_load_bytes {
		if rc.budget.memory > 0 {
			budget_exceeded := false
			_, _ = schema_vfs_read_contained(rc, uri, alloc, &budget_exceeded, stat_only = true)
			if budget_exceeded {
				msg := fmt.aprintf("budget exceeded: $ref %q exceeds the memory limit (--max-memory)", uri, allocator = alloc)
				return {}, false, false, ref_compile_error(msg, alloc)
			}
		}
		return {}, false, false, {}
	}
	budget_exceeded := false
	raw, rd_ok := schema_vfs_read_contained(rc, uri, alloc, &budget_exceeded)
	if !rd_ok {
		if budget_exceeded {
			msg := fmt.aprintf("budget exceeded: $ref %q exceeds the memory limit (--max-memory)", uri, allocator = alloc)
			return {}, false, false, ref_compile_error(msg, alloc)
		}
		return {}, false, false, {}
	}
	bo := tape.Options{budget = rc.budget, dups = rc.dups}
	sp_load := te.spec
	if te.family == .Yaml {
		if rc.yaml_schema_set {
			bo.format = tape.Yaml_Options{dialect = rc.yaml_schema}
		}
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
			owned     = true,
			allocator = alloc,
		}
	}
	if !tape.adopt_src(&built, raw) {
		tape.clear_borrowed_archive(&built, raw)
		delete(raw, alloc)
	}
	return built, true, true, {}
}

@(private, optimization_mode = "favor_size")
schema_vfs_load_bytes :: proc(data: rawptr, uri: string, alloc: runtime.Allocator) -> ([]u8, bool, bool) {
	rc := (^Ref_Ctx)(data)
	raw, ok := schema_vfs_read_contained(rc, uri, alloc)
	if ok { return raw, true, true }
	return nil, false, false
}

// Sniffs XML/stdin schema bytes to distinguish W3C XSD (`<*:schema ... http://www.w3.org/2001/XMLSchema ...>`),
// an XML document with an internal DTD subset (`<!DOCTYPE ... [...]>`), or standalone DTD declarations
// (`<!ELEMENT` / `<!ATTLIST` / `<!ENTITY` / `<!NOTATION`).
@(private = "file", optimization_mode = "favor_size")
sniff_xml_schema_kind :: proc(data: []u8) -> (is_xsd, is_dtd: bool) {
	s := string(data)
	i := 0
	if len(s) >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		i = 3
	}
	skip_ws :: #force_inline proc "contextless" (s: string, p: int) -> int {
		j := p
		for j < len(s) && (s[j] == ' ' || s[j] == '\t' || s[j] == '\r' || s[j] == '\n') {
			j += 1
		}
		return j
	}
	for {
		i = skip_ws(s, i)
		if i >= len(s) || s[i] != '<' {
			return false, false
		}
		if strings.has_prefix(s[i:], "<?") {
			end := strings.index(s[i + 2:], "?>")
			if end < 0 { return false, false }
			i += 2 + end + 2
			continue
		}
		if strings.has_prefix(s[i:], "<!--") {
			end := strings.index(s[i + 4:], "-->")
			if end < 0 { return false, false }
			i += 4 + end + 3
			continue
		}
		if strings.has_prefix(s[i:], "<!DOCTYPE") && (i + 9 < len(s)) &&
		   (s[i + 9] == ' ' || s[i + 9] == '\t' || s[i + 9] == '\r' || s[i + 9] == '\n') {
			j := i + 9
			quote := byte(0)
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
		// Start tag: check `<schema` or `<prefix:schema` with the XSD namespace URI in the opening tag.
		name_start := i + 1
		name_end := name_start
		for name_end < len(s) {
			c := s[name_end]
			if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '>' || c == '/' {
				break
			}
			name_end += 1
		}
		tag := s[name_start:name_end]
		if colon := strings.last_index_byte(tag, ':'); colon >= 0 {
			tag = tag[colon + 1:]
		}
		if tag != "schema" {
			return false, false
		}
		j := name_end
		quote := byte(0)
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
		open_tag := s[name_end:min(j, len(s))]
		if strings.contains(open_tag, "http://www.w3.org/2001/XMLSchema") {
			return true, false
		}
		return false, false
	}
}

@(private, optimization_mode = "favor_size")
compile_schema_file :: proc(o: ^Options, path: string, stderr_w: io.Writer, alloc: runtime.Allocator, stdin_override: Maybe([]u8) = nil, ddl_table_out: ^string = nil, strict_ddl_checks := true, ref_index: ^Schema_Ref_Index = nil, stdin_capture: ^[]u8 = nil) -> (^schema.Compiled, Ref_Ctx, bool) {
	if o.schema_ref != "" && !os.is_dir(o.schema_ref) {
		fmt.wprintf(stderr_w, "stury: error: --schema-ref %s is not a directory\n", o.schema_ref)
		return nil, {}, false
	}
	for m in o.schema_ref_maps {
		if !os.is_dir(m.dir) {
			fmt.wprintf(stderr_w, "stury: error: --schema-ref %s is not a directory\n", m.dir)
			return nil, {}, false
		}
	}
	data: []u8
	rok: bool
	if path == "-" {
		if ov, has_ov := stdin_override.?; has_ov {
			cp, aerr := slice.clone(ov, alloc)
			if aerr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return nil, {}, false
			}
			data, rok = cp, true
		} else {
		data, rok = read_path_or_stdin(path, true, stderr_w, alloc, max_memory = o.budget.memory)
	}
	} else {
		data, rok = read_path_or_stdin(path, false, stderr_w, alloc, max_memory = o.budget.memory)
	}
	if !rok { return nil, {}, false }
	if stdin_capture != nil && stdin_capture^ == nil && path == "-" {
		cp, cerr := slice.clone(data, alloc)
		if cerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			delete(data, alloc)
			return nil, {}, false
		}
		stdin_capture^ = cp
	}
	given := false // the schema document took `data`, whose bytes its values view
	defer if !given { delete(data, alloc) }

	dir := o.schema_ref if o.schema_ref != "" else filepath.dir(path)
	if dir == "" { dir = "." }
	is_diff_two_schema := o.command == .Diff && o.old_schema != "" && o.new_schema != ""
	is_schema_diff_single := o.command == .Schema && o.schema_verb == .Diff && (o.old_schema != "" || o.new_schema != "") && !(o.old_schema != "" && o.new_schema != "") && len(o.files) == 1
	schema_from := ((o.command == .Schema && o.schema_verb != .Check && !is_schema_diff_single) || is_diff_two_schema) && o.has_from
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
		loader        = {data = &rc, load_doc = schema_vfs_load_doc, load_bytes = schema_vfs_load_bytes},
		draft         = o.schema_draft,
		dups          = o.dups,
		budget        = o.budget,
	}
	ext := filepath.ext(path)
	is_ddl := strings.equal_fold(ext, ".sql") || strings.equal_fold(ext, ".ddl")
	if !is_ddl && path == "-" {
		// No extension on stdin: detect DDL by content, so `--table` with a
		// stdin DDL schema works instead of the misleading "not -" error.
		is_ddl = ddl.looks_like_ddl(data)
	}
	is_xsd := strings.equal_fold(ext, ".xsd")
	is_dtd := strings.equal_fold(ext, ".dtd")
	if !is_ddl && !is_xsd && !is_dtd && (strings.equal_fold(ext, ".xml") || ext == "" || path == "-") {
		is_xsd, is_dtd = sniff_xml_schema_kind(data)
	}
	if o.schema_table != "" && !is_ddl {
		fmt.wprintf(stderr_w, "stury: error: --table %q applies only to SQL DDL schemas, not %s\n", o.schema_table, path)
		return nil, {}, false
	}
	if is_ddl || is_xsd || is_dtd {
		d: engine.Schema_Description
		if is_ddl {
			derr: ddl.Error
			tmeta: ddl.Table_Meta
			d, derr = ddl.compile_description(data, {table_name = o.schema_table, as_array = o.schema_as_array}, alloc, &tmeta)
			if derr.kind != .None {
				if derr.kind == .No_Table && derr.table != "" {
					fmt.wprintf(stderr_w, "stury: error: schema %s: table %q not found in SQL DDL\n", path, derr.table)
				} else if derr.line > 0 {
					fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s\n", path, derr.line, derr.col, derr.message)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, derr.message)
				}
				ddl.error_destroy(&derr)
				return nil, {}, false
			}
			defer ddl.table_meta_destroy(&tmeta)
			if tmeta.uncompiled_checks > 0 {
				if strict_ddl_checks {
					engine.destroy_schema_description(&d)
					fmt.wprintf(stderr_w, "stury: error: schema %s has %d unsupported CHECK constraint(s) that cannot be enforced\n", path, tmeta.uncompiled_checks)
					return nil, {}, false
				}
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: warning: schema %s has %d unsupported CHECK constraint(s) ignored\n", path, tmeta.uncompiled_checks)
				}
			}
			if tmeta.table_count > 1 && o.schema_table == "" && stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: warning: schema %s defines %d tables; using first table %q (use --table NAME to select another)\n", path, tmeta.table_count, tmeta.table_name)
			}
			if ddl_table_out != nil && tmeta.table_name != "" {
				ddl_table_out^ = strings.clone(tmeta.table_name, alloc)
			}
		} else {
			xerr: xsd.Error
			if is_xsd {
				xml_sp := engine.spec_of_id(.Xml)
				xdoc, berr := engine.build(data, xml_sp, {budget = o.budget, dups = .Group}, alloc)
				if berr != nil {
					_ = print_tape_error(stderr_w, path, berr, data, xml_sp)
					return nil, {}, false
				}
				xmeta: xsd.Schema_Meta
				d, xerr = xsd.compile_xsd(&xdoc, {budget = o.budget}, alloc, &xmeta)
				tape.destroy_document(&xdoc)
				if xerr.kind == .None {
					if xmeta.root_candidates > 1 && stderr_w.procedure != nil {
						fmt.wprintf(stderr_w, "stury: warning: schema %s defines %d root elements; using %q\n", path, xmeta.root_candidates, xmeta.root_element)
					}
					xsd.schema_meta_destroy(&xmeta)
				}
			} else {
				d, xerr = xsd.compile_dtd(data, {budget = o.budget}, alloc)
			}
			if xerr.kind != .None {
				if xerr.line > 0 {
					if xerr.name != "" {
						fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s (%s)\n", path, xerr.line, xerr.col, xerr.message, xerr.name)
					} else {
						fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s\n", path, xerr.line, xerr.col, xerr.message)
					}
				} else if xerr.name != "" {
					fmt.wprintf(stderr_w, "stury: error: schema %s: %s (%s)\n", path, xerr.message, xerr.name)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, xerr.message)
				}
				xsd.error_destroy(&xerr)
				return nil, {}, false
			}
		}
		desc, aerr := new(engine.Schema_Description, alloc)
		if aerr != nil || desc == nil {
			engine.destroy_schema_description(&d)
			fmt.wprintf(stderr_w, "stury: error: schema %s: out of memory\n", path)
			return nil, {}, false
		}
		desc^ = d
		c, cerr := schema.compile_description(desc, sopts, alloc)
		if cerr.kind != .None {
			engine.destroy_schema_description(desc)
			free(desc, alloc)
			fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, cerr.message)
			schema.error_destroy(&cerr)
			return nil, {}, false
		}
		c.owns_description = true
		schema_ref_index_maybe_warn(use_index, stderr_w, dir)
		out_rc := rc
		out_rc.index = ref_index
		return c, out_rc, true
	}
	// Only JSON/JSONC/JSON5, YAML, and TOML can carry JSON Schema documents; reject non-schema
	// XML/HTML/tabular/binary files instead of compiling them into an accept-all empty schema.
	is_json_schema_format := se.id == .Json || se.id == .Jsonc || se.id == .Json5 || se.family == .Yaml || se.family == .Toml
	if !is_json_schema_format || strings.equal_fold(ext, ".xml") {
		fmt.wprintf(stderr_w, "stury: error: schema %s: not a recognized schema file (expected JSON Schema, XSD, DTD, or SQL DDL)\n", path)
		return nil, {}, false
	}
	c: ^schema.Compiled
	cerr: schema.Error
	if se.id == .Json {
		c, cerr = schema.compile_text(data, sopts, alloc)
	} else {
		bo := tape.Options{budget = o.budget, dups = o.dups}
		if se.family == .Yaml && o.yaml_schema_set {
			bo.format = tape.Yaml_Options{dialect = o.yaml_schema}
		}
		doc, berr := engine.build(data, sp, bo, alloc)
		if berr != nil {
			_ = print_tape_error(stderr_w, path, berr, data, sp)
			return nil, {}, false
		}
		c, cerr = schema.compile_owned_document(doc, tape.ROOT, sopts, alloc)
		if c != nil {
			if tape.adopt_src(&c.doc, data) {
				given = true
			} else {
				tape.clear_borrowed_archive(&c.doc, data)
			}
		}
	}
	if cerr.kind != .None {
		containment_rejected := rc.containment_rejected
		err_path := path
		err_data := data
		err_sp := sp
		err_binary := se.binary
		ref_owned: []u8
		defer delete(ref_owned, alloc)
		if len(cerr.file) > 0 && cerr.file != path {
			err_path = cerr.file
			err_data = nil
			err_fs_path := file_uri_to_path(cerr.file)
			err_fs_owned := false
			if cand_p, _, cand_own, cand_ok := schema_vfs_resolve_uri(&rc, cerr.file, alloc); cand_ok {
				err_fs_path = cand_p
				err_fs_owned = cand_own
			}
			defer if err_fs_owned { delete(err_fs_path, alloc) }
			if rf, rok2 := schema_vfs_read_contained(&rc, cerr.file, alloc); rok2 {
				ref_owned = rf
				err_data = rf
			}
			if rsp, _, fmt_ok := detect_path_format(err_fs_path); fmt_ok {
				err_sp = rsp
				if rse, ok2 := engine.entry_of_spec(rsp); ok2 {
					err_binary = rse.binary
				}
			}
		}
		err_msg := cerr.message
		err_msg_owned := false
		if containment_rejected && cerr.kind != .Parse {
			hint := ""
			if o.schema_ref == "" {
				hint = fmt.aprintf("%s (hint: external $ref is outside the schema directory %q; pass --schema-ref <dir> to allow references within <dir>)", cerr.message, dir, allocator = alloc)
			} else {
				hint = fmt.aprintf("%s (hint: external $ref is outside --schema-ref %q; pass a broader --schema-ref <dir> or --schema-ref URL=DIR)", cerr.message, o.schema_ref, allocator = alloc)
			}
			if hint != "" {
				err_msg = hint
				err_msg_owned = true
			}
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
		return nil, {}, false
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
		return nil, {}, false
	}
	schema_ref_index_maybe_warn(use_index, stderr_w, dir)
	out_rc := rc
	out_rc.index = ref_index
	return c, out_rc, true
}

@(private = "file", optimization_mode = "favor_size")
schema_root_looks_valid :: proc(doc: ^tape.Document, draft: schema.Draft, alloc: runtime.Allocator) -> bool {
	if doc == nil || len(doc.nodes) == 0 {
		return true
	}
	if doc.nodes[tape.ROOT].kind != .Object {
		return true
	}
	rd := tape.Reader{doc = doc}
	c, p, cerr := tape.children(rd, tape.ROOT, alloc)
	if cerr != nil || p != .Found {
		return true
	}
	defer tape.destroy_children(&c)
	count := 0
	buf: [128]u8 = ---
	for {
		kn, _, np := tape.next_child(rd, &c)
		if np != .Found { break }
		count += 1
		if kn != tape.NO_NODE && int(kn) < len(doc.nodes) {
			if txt, ok := tape.node_text(doc, doc.nodes[kn], buf[:]); ok {
				if schema.is_known_keyword(txt, draft) {
					return true
				}
			}
		}
	}
	return count == 0
}
