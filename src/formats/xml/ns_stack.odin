package xml

import "base:runtime"
import "core:strings"

// Scoped XML namespace binding stack (`prefix -> uri` at element nesting `depth`;
// `prefix == ""` represents the default `xmlns` binding). Non-empty strings are owned by
// `entries.allocator`; empty strings are never allocated.

@(private)
Xml_Ns_Entry :: struct {
	prefix: string,
	uri:    string,
	depth:  int,
}

@(private)
Xml_Ns_Stack :: struct {
	entries: [dynamic]Xml_Ns_Entry,
}

@(private)
ns_stack_init :: #force_inline proc "contextless" (s: ^Xml_Ns_Stack, allocator: runtime.Allocator) {
	s.entries.allocator = allocator
}

@(private)
ns_stack_destroy :: proc(s: ^Xml_Ns_Stack) {
	ns_stack_pop_to(s, 0)
	delete(s.entries)
	s.entries = {}
}

@(private)
ns_stack_mark :: #force_inline proc "contextless" (s: ^Xml_Ns_Stack) -> int {
	return len(s.entries)
}

@(private)
ns_stack_push :: proc(s: ^Xml_Ns_Stack, prefix, uri: string, depth := 0) -> runtime.Allocator_Error {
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
	if _, aerr := append(&s.entries, Xml_Ns_Entry{prefix = pc, uri = uc, depth = depth}); aerr != nil {
		delete(pc, alloc)
		delete(uc, alloc)
		return aerr
	}
	return nil
}

@(private)
ns_stack_pop_to :: proc(s: ^Xml_Ns_Stack, mark: int) {
	alloc := s.entries.allocator
	for len(s.entries) > mark {
		e := pop(&s.entries)
		delete(e.prefix, alloc)
		delete(e.uri, alloc)
	}
}

@(private)
ns_stack_pop_depth :: proc(s: ^Xml_Ns_Stack, min_depth: int, floor := 0) {
	alloc := s.entries.allocator
	for len(s.entries) > floor && s.entries[len(s.entries) - 1].depth >= min_depth {
		e := pop(&s.entries)
		delete(e.prefix, alloc)
		delete(e.uri, alloc)
	}
}

// Resolves the innermost binding for `prefix` (`""` for default `xmlns`).
// `found` is true when a binding exists (even if its URI is `""`, unbinding default `xmlns`).
@(private)
ns_stack_resolve :: proc "contextless" (entries: []Xml_Ns_Entry, prefix: string) -> (uri: string, found: bool) {
	for i := len(entries) - 1; i >= 0; i -= 1 {
		if entries[i].prefix == prefix {
			return entries[i].uri, true
		}
	}
	return "", false
}
