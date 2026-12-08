// Generates the Odin types of a schema's values (structs, enums, unions and distinct types with their `stury:` and
// `model:` tags) and a `register` proc for the rules no tag holds, walking the description on a heap frame stack.
package gen

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// A token of the document of a schema fragment, as `write_odin` emits it for `model.register_fragment`.
Fragment_Token :: struct { kind: tape.Token_Kind, text: string }

Error_Kind :: enum u8 { None, Bad_Option, Unsupported }

Gen_Error :: struct {
	kind:    Error_Kind,
	pointer: string,
	operand: string,
	message: string,
	owned:   bool,
}

Error :: union {
	Gen_Error,
	runtime.Allocator_Error,
}

error_destroy :: proc(err: Error, allocator := context.allocator) {
	ge, ok := err.(Gen_Error)
	if !ok || !ge.owned { return }
	delete(ge.pointer, allocator)
	delete(ge.operand, allocator)
	delete(ge.message, allocator)
}

// The Odin source of package `package_name` holding the types of `d`'s values. A refusal is a `Gen_Error` with the
// keyword as `operand` and the place in the schema as `pointer`, freed with `error_destroy(err, allocator)`.
@(require_results)
write_odin :: proc(d: ^rules.Description, package_name: string, format_assert := false, allocator := context.allocator) -> (string, Error) {
	watch := Refused_Memory{backing = allocator}
	backing := runtime.Allocator{refused_memory_proc, &watch}
	if d == nil || d.root < 0 || int(d.root) >= len(d.nodes) {
		return "", generated_error(.Bad_Option, "description", "empty description", nil, allocator)
	}
	if !package_spelled(package_name) {
		return "", generated_error(.Bad_Option, package_name, "invalid Odin package name", nil, allocator)
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	local, cerr := rules.clone_description_shallow(d, a, copy_meta = true)
	if cerr != nil || watch.refused { return "", runtime.Allocator_Error.Out_Of_Memory }

	s, root := root_spelled(&local, format_assert, "Root", a, backing, &watch)
	alias := root.decl != 0 || root.null
	if alias && s.taken["Root"] && s.refused.kind == .None && !watch.refused {
		s, root = root_spelled(&local, format_assert, "Root_Value", a, backing, &watch)
	}
	if watch.refused { return "", runtime.Allocator_Error.Out_Of_Memory }
	if s.refused.kind != .None {
		return "", generated_error(s.refused.kind, s.refused.keyword, "unsupported keyword for Odin code generation", s.refused.path, allocator)
	}

	cap_hint := 384 + len(package_name) + strings.builder_len(s.registers)
	for x in s.decls { cap_hint += len(x.text) + 1 }
	b, berr := strings.builder_make_len_cap(0, cap_hint, a)
	if berr != nil || watch.refused { return "", runtime.Allocator_Error.Out_Of_Memory }
	odin_put(&b, "// The types of a schema's values, written by stury's model.write_odin.\npackage ", package_name, "\n\n")
	if s.factories { strings.write_string(&b, "import \"base:runtime\"\n") }
	for name, i in ODIN_IMPORTS {
		if Odin_Import(i) in s.imports { strings.write_string(&b, name) }
	}
	strings.write_string(&b, "import model \"stury:lib/schema/model\"\n")
	if alias {
		strings.write_string(&b, "\n")
		if root.note != "" { odin_comment(&b, "", root.note, "format: ") }
		odin_put(&b, odin_unique(&s.taken, "Root", a), " :: ", odin_held_type(root, a), "\n")
	}
	for x in s.decls { odin_put(&b, "\n", x.text) }
	odin_put(
		&b,
		"\n// Adds the rules of these types that their tags do not hold to `reg`, before `model.compile`.\n",
		"register :: proc(reg: ^model.Registry) -> model.Error {\n",
		strings.to_string(s.registers),
		"\treturn nil\n}\n",
	)
	if watch.refused { return "", runtime.Allocator_Error.Out_Of_Memory }
	src := strings.to_string(b)
	out, cloned := strings.clone(src, allocator)
	if cloned != nil || len(out) != len(src) { return "", runtime.Allocator_Error.Out_Of_Memory }
	return out, nil
}

// An allocator that remembers it refused a request, so a generation that ran out of memory reports that and never a
// refusal built from the half-made state it left.
@(private = "file")
Refused_Memory :: struct { backing: runtime.Allocator, refused: bool }

@(private = "file")
refused_memory_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	w := (^Refused_Memory)(data)
	out, err := w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if err != nil || (size > 0 && len(out) < size) { w.refused = true; return nil, .Out_Of_Memory }
	}
	return out, err
}

@(private = "file")
generated_error :: proc(kind: Error_Kind, keyword, message: string, path: []tape.Step, allocator: runtime.Allocator) -> Error {
	ptr, op, msg: string
	err: runtime.Allocator_Error
	defer if err != nil {
		delete(ptr, allocator)
		delete(op, allocator)
		delete(msg, allocator)
	}
	if ptr, err = tape.pointer_of(path, allocator); err != nil || (len(path) > 0 && len(ptr) == 0) { err = .Out_Of_Memory; return err }
	if len(keyword) > 0 { if op, err = strings.clone(keyword, allocator); err != nil || len(op) != len(keyword) { err = .Out_Of_Memory; return err } }
	if len(message) > 0 { if msg, err = strings.clone(message, allocator); err != nil || len(msg) != len(message) { err = .Out_Of_Memory; return err } }
	return Gen_Error{kind = kind, pointer = ptr, operand = op, message = msg, owned = true}
}

@(private)
Odin_Import :: enum u8 { Uuid, Time, Rules }

@(private = "file", rodata)
ODIN_IMPORTS := [Odin_Import]string {
	.Uuid  = "import \"core:encoding/uuid\"\n",
	.Time  = "import \"core:time\"\n",
	.Rules = "import rules \"stury:lib/schema/rules\"\n",
}

@(private)
Refusal :: struct { kind: Error_Kind, keyword: string, path: []tape.Step }

@(private)
Judged_Bind :: struct { inner, outer: Odin_Part, active: bool }

@(private)
Odin_Part :: struct { node: rules.Node_Index, kind: Maybe(rules.Kind), whole: bool }

@(private)
Decl :: struct {
	name, text:  string,
	open, null:  bool,
	has_pending: bool,
	pending:     rules.Rules,
	literals:    map[string]string,
	arms:        map[rules.Kind]Spelled,
}

@(private)
Spelled :: struct { type, note: string, rules: rules.Rules, decl: int, null: bool }

@(private)
Odin_Arm :: struct { node: rules.Node_Index, kind: Maybe(rules.Kind), kinds: rules.Kinds }

@(private)
Odin_Frame_Kind :: enum u8 { Type, Node, Judged, Kind, Array, Object, Arms }

@(private)
Judged_Flag :: enum u8 { Pattern_Extra, Pattern_Other, Enums, Kinds_Null, Pattern_Ws }

@(private)
Judged_Flags :: bit_set[Judged_Flag; u8]

@(private)
Odin_Frame :: struct {
	hint:     string,
	part:     Odin_Part,
	i:        rules.Node_Index,
	kind:     Odin_Frame_Kind,
	stage:    u8,
	held:     bool,
	set_null: bool,
	u:        struct #raw_union {
		one:    rules.Kind,
		judged: struct { outer, inner: Odin_Part, saved_bind: Judged_Bind, keys_node: rules.Node_Index, enum_kinds: rules.Kinds, flags: Judged_Flags },
		arr:    struct { element, element_type: string, idx: int, whole_inc: u8, tuple: bool },
		obj:    struct { name: string, b: strings.Builder, fields: map[string]bool, k, idx: int, other: rules.Node_Index, forbids: bool },
		arms:   struct { name: string, arms: [dynamic]Odin_Arm, types: [dynamic]string, listed: map[string]struct{}, k, idx: int, overlap, null: bool },
	},
}

// A frame holds no node, array, or object by value; those are read from `Source.d` by index.
#assert(size_of(int) != 8 || size_of(Odin_Frame) == 184)

@(private)
Source :: struct {
	d:             ^rules.Description,
	format_assert: bool,
	has_bytes:     bool,
	factories:     bool,
	decls:         [dynamic]Decl,
	of_node:       map[Odin_Part]int,
	taken:         map[string]bool,
	spelling:      map[Odin_Part]bool,
	joined:        map[string]rules.Node_Index,
	settled_of:    map[rules.Node_Index]rules.Node_Index,
	nulls:         map[rules.Node_Index]Null_State,
	null_frames:   [dynamic]Null_Frame,
	null_type:     string,
	registers:     strings.Builder,
	imports:       bit_set[Odin_Import],
	path:          [dynamic]tape.Step,
	frames:        [dynamic]Odin_Frame,
	res:           Spelled,
	refused:       Refusal,
	whole:         int, // above zero inside a unique, tuple or judged container: an array or object there is a part of its own
	judged_bind:   Judged_Bind,
	a:             runtime.Allocator,
	backing:       runtime.Allocator,
	memory:        ^Refused_Memory,
}

@(private = "file")
root_spelled :: proc(d: ^rules.Description, format_assert: bool, hint: string, a, backing: runtime.Allocator, memory: ^Refused_Memory) -> (s: Source, root: Spelled) {
	s = Source {
		d = d, format_assert = format_assert, has_bytes = rules.description_uses_bytes(d),
		a = a, backing = backing, memory = memory,
		decls = make([dynamic]Decl, a), of_node = make(map[Odin_Part]int, 16, a),
		taken = make(map[string]bool, 32, a), spelling = make(map[Odin_Part]bool, 16, a),
		joined = make(map[string]rules.Node_Index, 8, a), settled_of = make(map[rules.Node_Index]rules.Node_Index, 16, a),
		nulls = make(map[rules.Node_Index]Null_State, 16, a), null_frames = make([dynamic]Null_Frame, a),
		registers = strings.builder_make(a), path = make([dynamic]tape.Step, a), frames = make([dynamic]Odin_Frame, 0, 32, a),
	}
	s.taken["Maybe"] = true // a builtin the generated types use
	append(&s.frames, Odin_Frame{kind = .Type, i = d.root, hint = hint, held = true})
	odin_run(&s)
	return s, s.res
}

@(private)
part_of :: proc "contextless" (s: ^Source, i: rules.Node_Index, kind: Maybe(rules.Kind) = nil) -> Odin_Part {
	return {i, kind, s.whole > 0 && s.d.nodes[i].kinds & {.Array, .Object} != {}}
}

@(private)
odin_refuse :: proc(s: ^Source, keyword: string) {
	if s.refused.kind == .None {
		s.refused = {kind = .Unsupported, keyword = keyword, path = slice.clone(s.path[:], s.a)}
	}
}

// Refuses `keyword` and ends the frame on top with no type.
@(private)
frame_refused :: proc(s: ^Source, keyword: string) {
	odin_refuse(s, keyword)
	s.res = {decl = -1}
	pop(&s.frames)
}

@(private = "file")
odin_run :: proc(s: ^Source) {
	for len(s.frames) > 0 && !s.memory.refused {
		fi := len(s.frames) - 1
		switch s.frames[fi].kind {
		case .Type:   step_type(s, fi)
		case .Node:   step_node(s, fi)
		case .Judged: step_judged(s, fi)
		case .Kind:   step_kind(s, fi)
		case .Array:  step_array(s, fi)
		case .Object: step_object(s, fi)
		case .Arms:   step_arms(s, fi)
		}
	}
}

@(private)
null_type :: proc(s: ^Source) -> string {
	if s.null_type == "" {
		s.null_type = odin_unique(&s.taken, "Null", s.a)
		append(&s.decls, Decl{name = s.null_type, text = strings.concatenate({s.null_type, " :: union {}\n"}, s.a)})
	}
	return s.null_type
}

@(private, rodata)
CARRIED := #partial [rules.String_Format]string{.Date_Time = "time.Time", .Uuid = "uuid.Identifier", .Email = "model.Email"}

@(private, rodata)
KIND_NAMES := [rules.Kind]string{.Null = "Null", .Bool = "Bool", .Integer = "Integer", .Number = "Number", .String = "String", .Bytes = "Bytes", .Array = "List", .Object = "Object"}

@(private)
odin_member_type :: proc(s: ^Source, v: Spelled) -> string {
	return strings.concatenate({"^", v.type}, s.a) if (v.decl >= 0 && s.decls[v.decl].open) else odin_held_type(v, s.a)
}

@(private)
odin_held_type :: proc(v: Spelled, a: runtime.Allocator) -> string {
	return strings.concatenate({"Maybe(", v.type, ")"}, a) if v.null else v.type
}

@(private)
odin_declare :: proc(s: ^Source, part: Odin_Part, hint: string) -> int {
	name := spelled_as_is(s.d.names[part.node] or_else s.d.nodes[part.node].title, true, s.a) if part.kind == nil else ""
	if _, err := append(&s.decls, Decl{name = odin_unique(&s.taken, name if name != "" else hint, s.a), open = true}); err != nil {
		return -1
	}
	idx := len(s.decls) - 1
	s.of_node[part] = idx
	if s.judged_bind.active && s.judged_bind.inner == part { s.of_node[s.judged_bind.outer] = idx }
	return idx
}

@(private)
odin_unique :: proc(taken: ^map[string]bool, name: string, a: runtime.Allocator) -> string {
	out := name
	ibuf: [24]u8 = ---
	for k := 2; taken[out]; k += 1 {
		next, err := strings.concatenate({name, "_", strconv.write_int(ibuf[:], i64(k), 10)}, a)
		if err != nil { return name }
		out = next
	}
	taken[out] = true
	return out
}

@(private)
spelled_as_is :: proc(text: string, type: bool, a: runtime.Allocator) -> string {
	b := strings.builder_make(a)
	start, prev := true, u8(0)
	for c in transmute([]u8)text {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
			start, prev = true, 0
			continue
		}
		upper := c >= 'A' && c <= 'Z'
		if upper && prev >= 'a' && prev <= 'z' { start = true }
		if start && strings.builder_len(b) > 0 { strings.write_byte(&b, '_') }
		strings.write_byte(&b, c - 32 if type && start && c >= 'a' && c <= 'z' else (c + 32 if !type && upper else c))
		start, prev = false, c
	}
	out := strings.to_string(b)
	if out == "" { return "" }
	if out[0] >= '0' && out[0] <= '9' { out = strings.concatenate({"_", out}, a) }
	return strings.concatenate({out, "_"}, a) if slice.contains(ODIN_KEYWORDS[:], out) else out
}

@(private = "file")
package_spelled :: proc(name: string) -> bool {
	if name == "" || name == "_" || slice.contains(ODIN_KEYWORDS[:], name) || slice.contains(ODIN_PACKAGES[:], name) { return false }
	for c, j in transmute([]u8)name {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || (j > 0 && c >= '0' && c <= '9')) { return false }
	}
	return true
}

// A package name is unique in a program, so a generated package takes none of the packages it links on any target:
// those `model`, `rules`, `core:time` and `core:encoding/uuid` import, the compiler's own, and `css` and `diff`.
@(private = "file", rodata)
ODIN_PACKAGES := [?]string {
	"_blake2", "_sha3", "_subtle", "blake2b", "blake2s", "bufio", "build", "builtin", "bytes", "c", "check",
	"container_handle_map", "container_queue", "container_xar", "crypto", "crypto_hash", "css", "darwin", "datetime",
	"diff", "edit", "encoding_base64", "encoding_endian", "encoding_hex", "fmt", "hook", "intrinsics", "io", "keccak",
	"kernel", "kqueue", "libc", "linux", "math", "math_bits", "md5", "mem", "model", "os", "posix", "rand", "reflect",
	"regex", "rules", "runtime", "sanitizer", "schema", "sha1", "sha2", "sha3", "simd", "simd_arm", "simd_x86", "slice",
	"sm3", "spell", "strconv", "strconv_decimal", "strings", "sync", "sys_valgrind", "sys_windows", "sysinfo", "tape",
	"time", "typed", "unicode", "unix", "utf16", "utf8", "uuid", "write",
}

@(private = "file", rodata)
ODIN_KEYWORDS := [?]string {
	"asm", "auto_cast", "bit_field", "bit_set", "break", "case", "cast", "context", "continue", "defer", "distinct", "do",
	"dynamic", "else", "enum", "fallthrough", "false", "for", "foreign", "if", "import", "in", "map", "matrix", "nil",
	"not_in", "or_break", "or_continue", "or_else", "or_return", "package", "proc", "return", "struct", "switch",
	"transmute", "true", "typeid", "union", "using", "when", "where",
}

@(private)
odin_comment :: proc(b: ^strings.Builder, indent, text: string, prefix := "") {
	hex_digits := "0123456789abcdef"
	rest, first := text, true
	for line in strings.split_lines_iterator(&rest) {
		p := prefix if first else ""
		first = false
		odin_put(b, indent, "//" if line == "" && p == "" else "// ", p)
		for i := 0; i < len(line); {
			r, width := utf8.decode_rune_in_string(line[i:])
			if (r < ' ' && r != '\t') || r == 0x7f || (r == utf8.RUNE_ERROR && width == 1) {
				esc := [4]u8{'\\', 'x', hex_digits[line[i] >> 4], hex_digits[line[i] & 0xF]}
				strings.write_bytes(b, esc[:])
			} else {
				strings.write_string(b, line[i:][:width])
			}
			i += width
		}
		strings.write_byte(b, '\n')
	}
}

@(private)
odin_put :: proc(b: ^strings.Builder, parts: ..string) {
	for p in parts { strings.write_string(b, p) }
}
