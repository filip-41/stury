// The error of a read, a compile or a check of a schema.
package schema

import "base:runtime"
import "core:reflect"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/check"

Error_Kind :: enum u8 { None, Bad_Schema, Unsupported, Bad_Option, No_Sample, No_Invalid_Sample, No_Memory, Compile, Parse }

Error :: struct {
	kind:        Error_Kind,
	at:          u64,
	keyword:     string,
	message:     string,
	file:        string, // URI/path of the `$ref`'d schema document when the error occurred in a loaded document (empty for root)
	path:        []tape.Step,
	compile_err: check.Compile_Error,
	tape_err:    tape.Error,
	owned:       bool,
	allocator:   runtime.Allocator,
}

@(optimization_mode = "favor_size")
error_destroy :: proc(e: ^Error) {
	if e == nil { return }
	if e.owned {
		a := e.allocator
		delete(e.keyword, a)
		delete(e.message, a)
		delete(e.file, a)
		for s in e.path { if nm, ok := s.(tape.Name); ok { delete(string(nm), a) } }
		delete(e.path, a)
	}
	e^ = {}
}

// An error that owns copies of `keyword`, `message`, `file` and the names of `path`, since callers pass scratch strings. When
// the copies fail it is a static out-of-memory error.
@(private, optimization_mode = "favor_size")
make_error :: proc(kind: Error_Kind, keyword, message: string, at: u64 = 0, path: []tape.Step = nil, allocator := context.allocator, file := "") -> Error {
	if kind == .None { return {} }
	if allocator.procedure == nil { return {kind = kind, at = at, keyword = keyword, message = message, file = file} }
	kw, kerr := strings.clone(keyword, allocator)
	msg, merr := strings.clone(message, allocator)
	fl: string
	ferr: runtime.Allocator_Error
	if len(file) > 0 { fl, ferr = strings.clone(file, allocator) }
	if kerr != nil || merr != nil || ferr != nil ||
		(len(keyword) > 0 && len(kw) < len(keyword)) ||
		(len(message) > 0 && len(msg) < len(message)) ||
		(len(file) > 0 && len(fl) < len(file)) {
		delete(kw, allocator)
		delete(msg, allocator)
		delete(fl, allocator)
		return {kind = .No_Memory, at = at, message = "out of memory"}
	}
	return {kind = kind, at = at, keyword = kw, message = msg, file = fl, path = steps_clone(path, allocator), owned = true, allocator = allocator}
}

// The error of a failed read of schema text, keeping the reader's own error and its place.
@(private, optimization_mode = "favor_size")
read_error :: proc(keyword, message: string, terr: tape.Error, allocator: runtime.Allocator, file := "") -> Error {
	kind := Error_Kind.Parse
	at: u64
	switch e in terr {
	case tape.Fault:             at = e.at
	case tape.Exceeded:          at = e.at if e.at != tape.NO_BYTE else 0
	case runtime.Allocator_Error: kind = .No_Memory
	case tape.Bad_Option:        kind = .Bad_Option
	case tape.Piece_Gap:
	}
	err := make_error(kind, keyword, message, at, nil, allocator, file)
	err.tape_err = terr
	return err
}

@(private, optimization_mode = "favor_size")
steps_clone :: proc(steps: []tape.Step, allocator: runtime.Allocator) -> []tape.Step {
	if len(steps) == 0 { return nil }
	out, err := make([]tape.Step, len(steps), allocator)
	if err != nil || len(out) < len(steps) { return nil }
	for s, i in steps {
		if nm, ok := s.(tape.Name); ok {
			cp, cerr := strings.clone(string(nm), allocator)
			if cerr != nil || (len(nm) > 0 && len(cp) < len(nm)) {
				for prev in out[:i] {
					if pnm, pok := prev.(tape.Name); pok { delete(string(pnm), allocator) }
				}
				delete(out, allocator)
				return nil
			}
			out[i] = tape.Name(cp)
		} else { out[i] = s }
	}
	return out
}

// The error of a description the plan refuses.
@(private, optimization_mode = "favor_size")
compile_failure :: proc(cerr: check.Compile_Error) -> Error {
	return {kind = .Compile, keyword = cerr.keyword, message = reflect.enum_string(cerr.kind), compile_err = cerr}
}

// An allocator over `backing` that notes whether it refused an allocation.
@(private)
Noted :: struct {
	backing: runtime.Allocator,
	refused: bool,
}

@(private)
noted_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	n := (^Noted)(data)
	out, err := n.backing.procedure(n.backing.data, mode, size, alignment, old_memory, old_size, loc)
	n.refused ||= err == .Out_Of_Memory
	return out, err
}
