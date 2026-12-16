package markup

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Shared scoped XML namespace binding stack (`prefix -> uri` at element nesting `depth`;
// `prefix == ""` represents the default `xmlns` binding). Non-empty strings are owned by
// `entries.allocator`; empty strings are never allocated.

Ns_Entry :: struct {
	prefix: string,
	uri:    string,
	depth:  int,
}

Ns_Stack :: struct {
	entries: [dynamic]Ns_Entry,
}

ns_stack_init :: #force_inline proc "contextless" (s: ^Ns_Stack, allocator: runtime.Allocator) {
	s.entries.allocator = allocator
}

ns_stack_destroy :: proc(s: ^Ns_Stack) {
	ns_stack_pop_to(s, 0)
	delete(s.entries)
	s.entries = {}
}

ns_stack_mark :: #force_inline proc "contextless" (s: ^Ns_Stack) -> int {
	return len(s.entries)
}

ns_stack_push :: proc(s: ^Ns_Stack, prefix, uri: string, depth := 0) -> runtime.Allocator_Error {
	alloc := s.entries.allocator
	pc := ""
	if len(prefix) > 0 {
		pc = strings.clone(prefix, alloc) or_return
	}
	uc := ""
	if len(uri) > 0 {
		u, uerr := strings.clone(uri, alloc)
		if uerr != nil {
			delete(pc, alloc)
			return uerr
		}
		uc = u
	}
	if _, aerr := append(&s.entries, Ns_Entry{prefix = pc, uri = uc, depth = depth}); aerr != nil {
		delete(pc, alloc)
		delete(uc, alloc)
		return aerr
	}
	return nil
}

ns_stack_pop_to :: proc(s: ^Ns_Stack, mark: int) {
	alloc := s.entries.allocator
	for len(s.entries) > mark {
		e := pop(&s.entries)
		delete(e.prefix, alloc)
		delete(e.uri, alloc)
	}
}

ns_stack_pop_depth :: proc(s: ^Ns_Stack, min_depth: int, floor := 0) {
	alloc := s.entries.allocator
	for len(s.entries) > floor && s.entries[len(s.entries) - 1].depth >= min_depth {
		e := pop(&s.entries)
		delete(e.prefix, alloc)
		delete(e.uri, alloc)
	}
}

// Resolves the innermost binding for `prefix` (`""` for default `xmlns`).
// `found` is true when a binding exists (even if its URI is `""`, unbinding default `xmlns`).
ns_stack_resolve :: proc "contextless" (entries: []Ns_Entry, prefix: string) -> (uri: string, found: bool) {
	for i := len(entries) - 1; i >= 0; i -= 1 {
		if entries[i].prefix == prefix {
			return entries[i].uri, true
		}
	}
	return "", false
}

// Upserts `prefix -> uri` in a flat active-namespace list (empty `uri` removes any existing binding).
ns_stack_set :: proc(s: ^Ns_Stack, prefix, uri: string) -> runtime.Allocator_Error {
	alloc := s.entries.allocator
	idx := -1
	for e, i in s.entries {
		if e.prefix == prefix {
			idx = i
			break
		}
	}
	if len(uri) == 0 {
		if idx >= 0 {
			delete(s.entries[idx].prefix, alloc)
			delete(s.entries[idx].uri, alloc)
			ordered_remove(&s.entries, idx)
		}
		return nil
	}
	if idx >= 0 {
		cl := strings.clone(uri, alloc) or_return
		delete(s.entries[idx].uri, alloc)
		s.entries[idx].uri = cl
		return nil
	}
	return ns_stack_push(s, prefix, uri)
}

// Parses an `xmlns` or `xmlns:<prefix>` attribute name into its prefix (`""` for default `xmlns`).
xmlns_prefix :: proc "contextless" (attr_name: string) -> (prefix: string, ok: bool) {
	if attr_name == "xmlns" {
		return "", true
	}
	if len(attr_name) > 6 && attr_name[:6] == "xmlns:" {
		return attr_name[6:], true
	}
	return "", false
}

// Pushes `xmlns:*` (and default `xmlns` when `include_default`) attribute facts of `node` onto `s`.
ns_stack_push_doc_attrs :: proc(
	s: ^Ns_Stack,
	doc: ^tape.Document,
	node: tape.Node_Index,
	buf: ^[dynamic]u8,
	depth := 0,
	include_default := false,
	skip_empty := false,
) -> runtime.Allocator_Error {
	alloc := s.entries.allocator
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute { continue }
		nk, nv := tape.attribute(doc, f)
		k, kst := tape.decode_text_into(doc, nk, buf)
		if kst == .Out_Of_Memory { return .Out_Of_Memory }
		if kst != .Ok { continue }
		pfx, pok := xmlns_prefix(k)
		if !pok || (!include_default && len(pfx) == 0) { continue }
		// Copy prefix out of `buf` before decoding value into `buf`.
		pfx_buf: [64]u8 = ---
		pfx_copy := pfx
		pfx_owned := ""
		if len(pfx) <= len(pfx_buf) {
			copy(pfx_buf[:len(pfx)], pfx)
			pfx_copy = string(pfx_buf[:len(pfx)])
		} else {
			pfx_owned = strings.clone(pfx, alloc) or_return
			pfx_copy = pfx_owned
		}
		defer if len(pfx_owned) > 0 { delete(pfx_owned, alloc) }
		v, vst := tape.decode_text_into(doc, nv, buf)
		if vst == .Out_Of_Memory { return .Out_Of_Memory }
		if vst != .Ok { continue }
		if skip_empty && len(v) == 0 { continue }
		ns_stack_push(s, pfx_copy, v, depth) or_return
	}
	return nil
}
