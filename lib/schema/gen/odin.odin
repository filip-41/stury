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

Error_Kind :: enum u8 {
	None,
	Bad_Option,
	Unsupported,
}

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
	if local.names == nil { local.names.allocator = a }

	s, root := root_spelled(&local, format_assert, "Root", a, backing, &watch)
	alias := root.decl != 0 || root.null
	if alias && s.taken["Root"] && !watch.refused {
		s, root = root_spelled(&local, format_assert, "Root_Value", a, backing, &watch)
	}
	if watch.refused { return "", runtime.Allocator_Error.Out_Of_Memory }
	if s.refused.kind != .None {
		return "", generated_error(s.refused.kind, s.refused.keyword, "unsupported keyword for Odin code generation", s.refused.path, allocator)
	}

	b := strings.builder_make(a)
	odin_put(&b, "// The types of a schema's values, written by stury's model.write_odin.\npackage ", package_name, "\n\n")
	if s.factories { strings.write_string(&b, "import \"base:runtime\"\n") }
	for name, i in ODIN_IMPORTS {
		if Odin_Import(i) in s.imports { strings.write_string(&b, name) }
	}
	strings.write_string(&b, "import model \"stury:lib/schema/model\"\n")
	if alias {
		strings.write_string(&b, "\n")
		if root.note != "" { odin_comment(&b, "", strings.concatenate({"format: ", root.note}, a)) }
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
	out, cloned := strings.clone(strings.to_string(b), allocator)
	if cloned != nil { return "", cloned }
	return out, nil
}

// An allocator that remembers it refused a request, so a generation that ran out of memory reports that and never a
// refusal built from the half-made state it left.
@(private = "file")
Refused_Memory :: struct {
	backing: runtime.Allocator,
	refused: bool,
}

@(private = "file")
refused_memory_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	w := (^Refused_Memory)(data)
	out, err := w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err == .Out_Of_Memory { w.refused = true }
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
	if ptr, err = tape.pointer_of(path, allocator); err != nil { return err }
	if len(keyword) > 0 {
		if op, err = strings.clone(keyword, allocator); err != nil { return err }
	}
	if len(message) > 0 {
		if msg, err = strings.clone(message, allocator); err != nil { return err }
	}
	return Gen_Error{kind = kind, pointer = ptr, operand = op, message = msg, owned = true}
}

@(private)
Odin_Import :: enum u8 { Uuid, Time, Rules }

@(private, rodata)
ODIN_IMPORTS := [Odin_Import]string {
	.Uuid  = "import \"core:encoding/uuid\"\n",
	.Time  = "import \"core:time\"\n",
	.Rules = "import rules \"stury:lib/schema/rules\"\n",
}

@(private)
Refusal :: struct {
	kind:    Error_Kind,
	keyword: string,
	path:    []tape.Step,
}

@(private)
Judged_Bind :: struct {
	inner, outer: Odin_Part,
	active:       bool,
}

@(private)
Odin_Part :: struct {
	node:  rules.Node_Index,
	kind:  Maybe(rules.Kind),
	whole: bool,
}

@(private)
Decl :: struct {
	name, text: string,
	open, null: bool,
	literals:   map[string]string,
	arms:       map[rules.Kind]Spelled,
}

@(private)
Spelled :: struct {
	type, note: string,
	rules:      rules.Rules,
	decl:       int,
	null:       bool,
}

@(private)
Odin_Arm :: struct {
	node:  rules.Node_Index,
	kind:  Maybe(rules.Kind),
	kinds: rules.Kinds,
}

@(private)
Odin_Frame_Kind :: enum u8 { Type, Node, Judged, Kind, Array, Object, Arms }

@(private)
Odin_Frame :: struct {
	kind:          Odin_Frame_Kind,
	stage:         u8,
	held:          bool,
	set_null:      bool,
	at:            rules.Node_Index,
	i:             rules.Node_Index,
	other:         rules.Node_Index,
	part:          Odin_Part,
	outer:         Odin_Part,
	inner:         Odin_Part,
	saved_bind:    Judged_Bind,
	one:           rules.Kind,
	forbids:       bool,
	pattern_extra: bool,
	pattern_other: bool,
	enums:         bool,
	kinds_null:    bool,
	tuple:         bool,
	overlap:       bool,
	null:          bool,
	whole_inc:     u8,
	hint:          string,
	a:             rules.Array,
	o:             rules.Object,
	element:       string,
	element_type:  string,
	k:             int,
	name:          string,
	b:             strings.Builder,
	fields:        map[string]bool,
	arms:          [dynamic]Odin_Arm,
	types:         [dynamic]string,
	listed:        map[string]struct{},
	idx:           int,
}

// A frame holds no node or rules of its own, which are read from `Source.d` by its index.
#assert(size_of(int) != 8 || size_of(Odin_Frame) == 480)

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

@(private)
root_spelled :: proc(d: ^rules.Description, format_assert: bool, hint: string, a, backing: runtime.Allocator, memory: ^Refused_Memory) -> (s: Source, root: Spelled) {
	s = Source {
		d             = d,
		format_assert = format_assert,
		has_bytes     = desc_uses_bytes(d),
		a             = a,
		backing       = backing,
		memory        = memory,
		decls         = make([dynamic]Decl, a),
		of_node       = make(map[Odin_Part]int, 16, a),
		taken         = make(map[string]bool, 32, a),
		spelling      = make(map[Odin_Part]bool, 16, a),
		joined        = make(map[string]rules.Node_Index, 8, a),
		settled_of    = make(map[rules.Node_Index]rules.Node_Index, 16, a),
		nulls         = make(map[rules.Node_Index]Null_State, 16, a),
		null_frames   = make([dynamic]Null_Frame, a),
		registers     = strings.builder_make(a),
		path          = make([dynamic]tape.Step, a),
		frames        = make([dynamic]Odin_Frame, 0, 32, a),
	}
	s.taken["Maybe"] = true // a builtin the generated types use
	append(&s.frames, Odin_Frame{kind = .Type, at = d.root, hint = hint, held = true})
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

@(private)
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
odin_target :: proc(s: ^Source, i: rules.Node_Index) -> rules.Node_Index {
	end, _ := rules.ref_end(s.d, i)
	if end == rules.NONE && i != rules.NONE { odin_refuse(s, "$ref") }
	return end
}

@(private)
desc_uses_bytes :: proc(d: ^rules.Description) -> bool {
	for n in d.nodes {
		if .Bytes in n.kinds && n.kinds != rules.EVERY_KIND { return true }
		if n.has_enum { for v in n.enum_of { if rules.value_kind(v) == .Bytes { return true } } }
		if c, ok := n.const_of.?; ok && rules.value_kind(c) == .Bytes { return true }
	}
	return false
}

@(private)
kinds_apart :: proc "contextless" (s: ^Source, kinds: rules.Kinds) -> rules.Kinds {
	k := kinds - {.Null}
	if !s.has_bytes { k -= {.Bytes} }
	return k - {.Integer} if .Number in k else k
}

// `kinds` with `.Integer`, which every number may be.
@(private)
widened :: proc "contextless" (kinds: rules.Kinds) -> rules.Kinds {
	return kinds + {.Integer} if .Number in kinds else kinds
}


@(private)
names_node :: proc(s: ^Source, o: rules.Object) -> rules.Node_Index {
	b := strings.builder_make(s.a)
	emitted := 0
	for m in o.members {
		if m.only_required { continue }
		strings.write_string(&b, "|" if emitted > 0 else "^(?:")
		for c in m.name {
			if strings.contains_rune(`\^$.|?*+()[]{}/-`, c) { strings.write_byte(&b, '\\') }
			strings.write_rune(&b, c)
		}
		emitted += 1
	}
	if emitted > 0 { strings.write_string(&b, ")$") }
	for p in o.patterns {
		odin_put(&b, "|(?:" if strings.builder_len(b) > 0 else "(?:", p.expression, ")")
	}
	return node_added(s, rules.Node{kinds = {.String}, array = -1, object = -1, rules = {pattern = strings.to_string(b)}})
}

@(private)
settled :: proc(s: ^Source, i: rules.Node_Index) -> rules.Node_Index {
	if i == rules.NONE || s.refused.kind != .None { return i }
	n := s.d.nodes[i]
	conjunction := len(n.all_of) > 0 || n.ref != nil || n.dynamic_ref != nil
	if !conjunction && n.not == nil && n.unevaluated_items == nil && n.unevaluated_properties == nil { return i }
	if j, known := s.settled_of[i]; known { return j }
	conjuncts := []rules.Node_Index{i}
	roots := make([dynamic]rules.Node_Index, s.a)
	append(&roots, i)
	for grown := conjunction; grown; {
		ways, complete := rules.branches(s.d, roots[:], false, 1, s.a, s.a)
		if !complete || len(ways) != 1 {
			odin_refuse(s, "allOf" if len(n.all_of) > 0 else "$ref")
			return i
		}
		conjuncts, grown = ways[0][:], false
		for c in conjuncts {
			if s.d.nodes[c].dynamic_ref != nil {
				end := dynamic_end(s, &s.d.nodes[c])
				if end == rules.NONE { return i }
				if !slice.contains(conjuncts, end) { append(&roots, end); grown = true }
			}
		}
	}
	key := strings.builder_make(s.a)
	sorted := slice.clone(conjuncts, s.a)
	slice.sort(sorted)
	ibuf: [24]u8 = ---
	for c in sorted { odin_put(&key, strconv.write_int(ibuf[:], i64(c), 10), ",") }
	ks := strings.to_string(key)
	j, joined := s.joined[ks]
	if !joined {
		j = joined_node(s, i, conjuncts, conjunction)
		s.joined[ks] = j
	}
	if s.refused.kind == .None { s.settled_of[i] = j }
	return j
}

@(private)
dynamic_end :: proc(s: ^Source, n: ^rules.Node) -> rules.Node_Index {
	end := n.dynamic_ref.?
	if .Dynamic_Static in n.spelled { return end }
	for a in s.d.anchors {
		for b in s.d.anchors {
			if a.node == end && b.name == a.name && b.node != end {
				odin_refuse(s, rules.dynamic_keyword(n))
				return rules.NONE
			}
		}
	}
	return end
}

@(private)
joined_node :: proc(s: ^Source, top: rules.Node_Index, conjuncts: []rules.Node_Index, conjunction: bool) -> rules.Node_Index {
	t := s.d.nodes[top]
	out := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = nil if conjunction else t.any_of, description = t.description, title = t.title, resource = t.resource}
	arrays, objects := make([dynamic]i32, s.a), make([dynamic]i32, s.a)
	for c in conjuncts {
		x := s.d.nodes[c]
		tmp := rules.Node{rules = out.rules}
		clash := ""
		out.rules, clash = rules.merged(&tmp, x.rules)
		out.kinds &= widened(x.kinds)
		out.integer_spelled ||= x.integer_spelled
		if x.content_encoding != "" { out.content_encoding = x.content_encoding }
		if x.array >= 0 && !slice.contains(arrays[:], x.array) { append(&arrays, x.array) }
		if x.object >= 0 && !slice.contains(objects[:], x.object) { append(&objects, x.object) }
		if not, has := x.not.?; has {
			if kinds, plain := kinds_only(s, not); plain {
				if .Integer in kinds && .Number not_in kinds && .Number in out.kinds { clash = "not" }
				out.kinds -= widened(kinds)
			} else {
				if out.not != nil { clash = "not" }
				out.not = not
			}
		}
		if x.has_enum || x.const_of != nil {
			if out.has_enum || out.const_of != nil { clash = "enum" }
			out.has_enum, out.enum_of, out.const_of = x.has_enum, x.enum_of, x.const_of
		}
		if len(x.one_of) > 0 { if len(out.one_of) > 0 { clash = "oneOf" }; out.one_of = x.one_of }
		if x.cond != {} { if out.cond != {} { clash = "if" }; out.cond = x.cond }
		if c != top && x.unevaluated_items != nil { clash = "unevaluatedItems" } else if c != top && x.unevaluated_properties != nil { clash = "unevaluatedProperties" }
		if clash != "" { odin_refuse(s, clash); return top }
	}
	if .Array in out.kinds && len(arrays) > 0 {
		out.array = arrays[0]
		if len(arrays) > 1 {
			items := make([dynamic]rules.Node_Index, s.a)
			for a in arrays {
				x := s.d.arrays[a]
				if len(x.prefix) > 0 || x.contains != nil { odin_refuse(s, "prefixItems" if len(x.prefix) > 0 else "contains"); return top }
				append(&items, x.items)
			}
			out.array = add_block(&s.d.arrays, rules.Array{items = joined_of(s, items[:])})
		}
	}
	if .Object in out.kinds && len(objects) > 0 {
		out.object = objects[0] if len(objects) == 1 else joined_object(s, objects[:])
		if s.refused.kind != .None { return top }
	}
	keyword := "unevaluatedProperties" if t.unevaluated_properties != nil else "unevaluatedItems" if t.unevaluated_items != nil else ""
	if keyword != "" && (len(out.any_of) > 0 || len(out.one_of) > 0 || out.cond != {} || out.not != nil) { odin_refuse(s, keyword); return top }
	if u, has := t.unevaluated_properties.?; has && .Object in out.kinds {
		o := s.d.objects[out.object] if out.object >= 0 else rules.Object{additional = rules.NONE, keys = rules.NONE}
		if o.additional == rules.NONE { o.additional = u; out.object = add_block(&s.d.objects, o) }
	}
	if u, has := t.unevaluated_items.?; has && .Array in out.kinds {
		a := s.d.arrays[out.array] if out.array >= 0 else rules.Array{items = rules.NONE}
		if a.items == rules.NONE { a.items = u; out.array = add_block(&s.d.arrays, a) }
	}
	idx := node_added(s, out)
	if idx != rules.NONE {
		if name, named := s.d.names[top]; named { s.d.names[idx] = name }
	}
	return idx
}

@(private)
joined_object :: proc(s: ^Source, objects: []i32) -> i32 {
	out := rules.Object{keys = rules.NONE}
	members := make([dynamic]rules.Member, s.a)
	named := make(map[string]int, 16, s.a)
	for o in objects {
		for m in s.d.objects[o].members {
			at, seen := named[m.name]
			if !seen {
				at = len(members)
				if _, aerr := append(&members, rules.Member{name = m.name, node = rules.NONE, only_required = true}); aerr != nil { return -1 }
				named[m.name] = at
			}
			x := &members[at]
			x.required ||= m.required
			if m.only_required { continue }
			x.node = m.node if x.only_required else joined_of(s, {x.node, m.node})
			x.only_required = false
		}
	}
	others := make([dynamic]rules.Node_Index, s.a)
	for i in objects {
		o := s.d.objects[i]
		if o.additional != rules.NONE {
			clear(&named)
			for om in o.members { if !om.only_required { named[om.name] = 0 } }
			for m in members {
				if m.name not_in named { odin_refuse(s, "additionalProperties"); return -1 }
			}
			append(&others, o.additional)
		}
		if o.keys != rules.NONE { out.keys = o.keys }
		if len(o.patterns) > 0 { out.patterns = o.patterns }
		if len(o.dependents) > 0 { out.dependents = o.dependents }
	}
	out.members, out.additional = members[:], joined_of(s, others[:])
	return add_block(&s.d.objects, out)
}

@(private)
joined_of :: proc(s: ^Source, nodes: []rules.Node_Index) -> rules.Node_Index {
	if len(nodes) == 0 { return rules.NONE }
	if len(nodes) == 1 { return nodes[0] }
	return node_added(s, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, all_of = slice.clone(nodes, s.a)})
}

@(private)
odin_any_node :: proc(s: ^Source) -> rules.Node_Index {
	return node_added(s, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
}

@(private)
node_added :: proc(s: ^Source, n: rules.Node) -> rules.Node_Index {
	if _, err := append(&s.d.nodes, n); err != nil { return rules.NONE }
	return rules.Node_Index(len(s.d.nodes) - 1)
}

@(private)
add_block :: proc(blocks: ^[dynamic]$T, x: T) -> i32 {
	if _, err := append(blocks, x); err != nil { return -1 }
	return i32(len(blocks) - 1)
}

@(private)
kinds_only :: proc(s: ^Source, at: rules.Node_Index) -> (rules.Kinds, bool) {
	i := odin_target(s, at)
	if i == rules.NONE { return {}, false }
	x := &s.d.nodes[i]
	return x.kinds, x.rules == {} && x.array < 0 && x.object < 0 && !x.integer_spelled && !x.has_enum && x.const_of == nil &&
		len(x.any_of) == 0 && len(x.all_of) == 0 && len(x.one_of) == 0 && x.not == nil && x.cond == {} &&
		x.ref == nil && x.dynamic_ref == nil && x.unevaluated_items == nil && x.unevaluated_properties == nil
}

@(private = "file")
Null_State :: enum u8 { Busy, No, Yes }

// A node waiting on the answers of the nodes it names, `i` its settled node, and `k` its next `anyOf` or `oneOf` arm.
@(private = "file")
Null_Frame :: struct {
	at, i:    rules.Node_Index,
	k, taken: int,
}

// Whether a value of `at` may be null, settled once per node on a heap stack. A node met again while its own answer
// is pending (a cycle) is taken not to.
@(private)
takes_null :: proc(s: ^Source, at: rules.Node_Index) -> bool {
	push :: proc(s: ^Source, at: rules.Node_Index) {
		s.nulls[at] = .Busy
		append(&s.null_frames, Null_Frame{at = at, i = settled(s, odin_target(s, at))})
	}
	if state, known := s.nulls[at]; known { return state == .Yes }
	push(s, at)
	for len(s.null_frames) > 0 && !s.memory.refused {
		f := &s.null_frames[len(s.null_frames) - 1]
		if need, value, done := null_step(s, f); done {
			s.nulls[f.at] = .Yes if value else .No
			pop(&s.null_frames)
		} else {
			push(s, need)
		}
	}
	return s.nulls[at] == .Yes
}

// The answer of `f`, or a node it needs whose answer is not known yet. The questions before the arms are asked again
// on each call, as their answers are known by then.
@(private = "file")
null_step :: proc(s: ^Source, f: ^Null_Frame) -> (need: rules.Node_Index, value, done: bool) {
	if f.i == rules.NONE { return 0, true, true }
	n := &s.d.nodes[f.i]
	if .Null not_in n.kinds { return 0, false, true }
	if x, has := n.not.?; has {
		state, known := s.nulls[x]
		if !known { return x, false, false }
		if state == .Yes { return 0, false, true }
	}
	if test, has := n.cond.test.?; has {
		state, known := s.nulls[test]
		if !known { return test, false, false }
		if x, set := (n.cond.then if state == .Yes else n.cond.other).?; set {
			branch, answered := s.nulls[x]
			if !answered { return x, false, false }
			if branch != .Yes { return 0, false, true }
		}
	}
	if n.has_enum || n.const_of != nil {
		for v in (n.enum_of if n.has_enum else []rules.Value{n.const_of.?}) {
			if rules.value_kind(v) == .Null { return 0, true, true }
		}
		return 0, false, true
	}
	for ; f.k < len(n.any_of) + len(n.one_of); f.k += 1 {
		x := n.any_of[f.k] if f.k < len(n.any_of) else n.one_of[f.k - len(n.any_of)]
		state, known := s.nulls[x]
		if !known { return x, false, false }
		if state == .Yes && f.k < len(n.any_of) { return 0, true, true }
		f.taken += int(state == .Yes)
	}
	return 0, len(n.any_of) == 0 && (len(n.one_of) == 0 || f.taken == 1), true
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
		out = strings.concatenate({name, "_", strconv.write_int(ibuf[:], i64(k), 10)}, a)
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
odin_comment :: proc(b: ^strings.Builder, indent, text: string) {
	hex_digits := "0123456789abcdef"
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		odin_put(b, indent, "//" if line == "" else "// ")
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
