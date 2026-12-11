package jq

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// Compiling a program: parse it and the prelude, bind every name to where it is defined, and mark what the evaluator
// may run natively. No pass recurses over the tree.

// A compiled program, immutable once made, so runs on many threads may share it.
Program :: struct {
	unit:       Unit,
	body:       ^Node,
	globals:    []string, // the variables a run binds, by slot: `$ENV`, `$__prog_args`, then the caller's
	funcs:      [dynamic]^Func, // every function the program reaches
	empty:      query.Value, // an empty array, frozen
	modules:    Modules, // what `get_search_list`, `modulemeta` and the linker were given
	embeds:     []Embed_Slot, // compiled embedded `~<lang>(...)` programs owned by `Program`
	uses_where: bool, // true when any reachable node calls `where/0`
	uses_facts: bool, // true when any reachable node may read/write document facts or dynamic path steps
}

Compile_Options :: struct {
	max_depth:       int, // 0 for `tape.DEFAULT_DEPTH`, jq's 10,000
	variables:       []string, // names beside `$ENV` and `$__prog_args`, without `$`, by slot
	modules:         Modules,
	embed:           ^query.Embed_Registry, // optional compile-time registry for ~sql(...), ~jsonpath(...), ~css(...), ~jq(...)
	embed_depth:     u8,
	max_embed_depth: u8,
}

@(private)
Embed_Var_Binding :: struct {
	name:  string,
	ref:   Ref,         // .Var (lexical), .Global (`m.globals`), or .None (`value` constant from data import)
	value: query.Value, // constant value when `ref.kind == .None`
}

@(private)
Embed_Slot :: struct {
	prog:     query.Embed_Program,
	bindings: []Embed_Var_Binding,
	has_arg2: bool,
}

@(private)
GLOBAL_ENV :: 0
@(private)
GLOBAL_PROG_ARGS :: 1

@(private, rodata)
BUILTIN_VAR_DOCINDEX := Builtin{name = "$DOCINDEX", arity = 0, kind = .Value, native = true, fn = v_constant}
@(private, rodata)
BUILTIN_VAR_FILEINDEX := Builtin{name = "$FILEINDEX", arity = 0, kind = .Value, native = true, fn = v_constant}
@(private, rodata)
BUILTIN_VAR_FILENAME := Builtin{name = "$FILENAME", arity = 0, kind = .Value, native = true, fn = v_constant}

@(private = "file")
builtin_var_of :: proc "contextless" (name: string) -> ^Builtin {
	switch name {
	case "DOCINDEX":  return &BUILTIN_VAR_DOCINDEX
	case "FILEINDEX": return &BUILTIN_VAR_FILEINDEX
	case "FILENAME":  return &BUILTIN_VAR_FILENAME
	}
	return nil
}

@(private = "file", rodata)
OOM_COMPILE_ERRORS := [1]Compile_Error{{msg = "out of memory", kind = .Unlocated}}

// `src` compiled, or the errors that keep it from compiling, as jq reports them, in `allocator`.
compile :: proc(src: string, opts: Compile_Options = {}, allocator := context.allocator) -> (prog: ^Program, errors: []Compile_Error) {
	prog_err: runtime.Allocator_Error
	prog, prog_err = new(Program, allocator)
	if prog_err != nil || prog == nil {
		return nil, OOM_COMPILE_ERRORS[:]
	}
	unit_init(&prog.unit, allocator)
	context.allocator = prog.unit.allocator
	u := &prog.unit
	prog.modules = clone_modules(opts.modules)
	errs := make([dynamic]Compile_Error)
	depth := opts.max_depth if opts.max_depth > 0 else tape.DEFAULT_DEPTH
	text := strings.clone(src)
	parsed := parse(u, text, &errs, depth)
	if len(errs) > 0 {
		return prog, errs[:]
	}
	imports, libs := link(&prog.modules, u, parsed.deps, &errs, depth)
	if len(errs) > 0 {
		return prog, errs[:]
	}
	globals := make([]string, 2 + len(opts.variables))
	globals[GLOBAL_ENV], globals[GLOBAL_PROG_ARGS] = "ENV", "__prog_args"
	copy(globals[2:], opts.variables)
	prog.globals = globals

	r := Resolver{prog = prog, errors = &errs, opts = opts, backing = allocator}
	body := parsed.body
	if body == nil {
		append(&errs, Compile_Error{msg = "Top-level program not given (try \".\")", kind = .Unlocated})
		return prog, errs[:]
	}
	prelude_start := len(u.order)
	for lib in libs {
		bind_lib(&r, lib, nil)
	}
	scope := import_scope(&r, imports, nil)
	prog.body = body
	resolve(&r, body, scope, 0)
	prog.embeds = r.embeds[:]
	for &e in errs {
		if e.src == "" {
			e.src = text
		}
	}
	if len(errs) > 0 {
		return prog, errs[:]
	}
	if r.has_prelude {
		inline_prelude(prog, prelude_start, &r.prelude_spans)
	}
	mark(prog)
	empty, _ := query.make_array(&u.heap, 0)
	frozen_empty, fst := query.freeze(&u.heap, empty)
	if fst != .Ok {
		append(&errs, Compile_Error{msg = "out of memory", kind = .Unlocated})
		return prog, errs[:]
	}
	prog.empty = frozen_empty
	return prog, nil
}

@(private)
clone_modules :: proc(m: Modules) -> Modules {
	out := m
	out.search = make([]string, len(m.search))
	for dir, i in m.search {
		out.search[i] = strings.clone(dir)
	}
	out.origin, out.jq_origin, out.home = strings.clone(m.origin), strings.clone(m.jq_origin), strings.clone(m.home)
	return out
}

destroy_program :: proc(prog: ^Program) {
	if prog == nil {
		return
	}
	for &es in prog.embeds {
		query.destroy_embed_program(&es.prog)
	}
	allocator := prog.unit.arena.block_allocator
	unit_destroy(&prog.unit)
	free(prog, allocator)
}

@(private)
mk_node :: proc(u: ^Unit, n: Node) -> ^Node {
	x := new_clone(n, u.allocator)
	append(&u.order, x)
	return x
}

@(private)
Scope :: struct {
	parent: ^Scope,
	kind:   Ref_Kind,
	name:   string,
	arity:  int,
	value:  query.Value,
	depth:  u32,
	slot:   u16,
	fn:     ^Func,
}

@(private)
Resolver :: struct {
	prog:            ^Program,
	errors:          ^[dynamic]Compile_Error,
	stack:           [dynamic]Work,
	embeds:          [dynamic]Embed_Slot,
	opts:            Compile_Options,
	backing:         runtime.Allocator,
	file, src:       string,
	prelude_funcs:   [len(PRELUDE_DEFS)]^Func,
	prelude_spans:   [len(PRELUDE_DEFS)][2]int,
	prelude_scratch: Parse_Scratch,
	has_prelude:     bool,
}

@(private)
Work :: struct {
	n:     ^Node,
	scope: ^Scope,
	depth: u32,
}

@(private)
Def_Info :: struct {
	scope: ^Scope,
	depth: u32,
	bound: bool,
}

@(private = "file")
parse_prelude_def :: proc(r: ^Resolver, idx: int) -> ^Func {
	u := &r.prog.unit
	start := len(u.order)
	before_errs := len(r.errors)
	parsed := parse(u, PRELUDE_DEFS[idx].src, r.errors, tape.DEFAULT_DEPTH, "<builtin>", &r.prelude_scratch)
	if len(r.errors) > before_errs || parsed.defs == nil {
		return nil
	}
	fn := parsed.defs.fn
	fn.prelude = true
	desugar_value_params(u, fn)
	r.prelude_spans[idx] = {start, len(u.order)}
	fn_info(fn)^ = new_clone(Def_Info{scope = nil, depth = 0})
	return fn
}

@(private)
def_entry :: proc(r: ^Resolver, fn: ^Func, s: ^Scope, depth: u32) -> ^Scope {
	desugar_value_params(&r.prog.unit, fn)
	e := new_clone(Scope{parent = s, kind = .Def, name = fn.name, arity = len(fn.params), depth = depth, fn = fn})
	fn_info(fn)^ = new_clone(Def_Info{scope = e, depth = depth})
	return e
}

@(private)
fn_info :: proc(fn: ^Func) -> ^^Def_Info {
	return (^^Def_Info)(&fn.info)
}

@(private)
desugar_value_params :: proc(u: ^Unit, fn: ^Func) {
	#reverse for &p in fn.params {
		if len(p) == 0 || p[0] != '$' {
			continue
		}
		name := p[1:]
		p = name
		pats := make([]^Pattern, 1)
		pats[0] = new_clone(Pattern{kind = .Var, name = name})
		fn.body = mk_node(u, Node{kind = .Bind, a = mk_node(u, Node{kind = .Call, name = name, loc = fn.loc}), b = fn.body, patterns = pats, loc = fn.loc})
	}
	fn.slots = u16(len(fn.params))
}

@(private)
lookup :: proc(s: ^Scope, kind: Ref_Kind, name: string, arity: int) -> ^Scope {
	for e := s; e != nil; e = e.parent {
		if e.name != name {
			continue
		}
		#partial switch kind {
		case .Var, .Label:
			if e.kind == kind || (kind == .Var && e.kind == .Global) {
				return e
			}
		case .Def, .Param:
			if (e.kind == .Def || e.kind == .Param) && e.arity == arity {
				return e
			}
		}
	}
	return nil
}

@(private)
compile_error :: proc(r: ^Resolver, n: ^Node, format: string, args: ..any) {
	compile_error_at(r, n.loc, format, ..args)
}

@(private)
compile_error_at :: proc(r: ^Resolver, loc: Loc, format: string, args: ..any) {
	append(r.errors, Compile_Error{msg = fmt.aprintf(format, ..args), loc = loc, file = r.file, src = r.src})
}

@(private)
resolve :: proc(r: ^Resolver, root: ^Node, scope: ^Scope, depth: u32) {
	append(&r.stack, Work{root, scope, depth})
	drain(r)
}

@(private)
drain :: proc(r: ^Resolver) {
	for len(r.stack) > 0 {
		w := pop(&r.stack)
		n := w.n
		if n == nil {
			continue
		}
		switch n.kind {
		case .Var:
			resolve_var(r, n, w)
		case .Break:
			if e := lookup(w.scope, .Label, n.name, 0); e != nil {
				n.ref = {hops = w.depth - e.depth, slot = e.slot, kind = .Label}
			} else {
				compile_error(r, n, "$*label-%s is not defined", n.name)
			}
		case .Call:
			resolve_call(r, n, w)
			#reverse for a in n.args {
				append(&r.stack, Work{a, w.scope, w.depth})
			}
		case .Def:
			append(&r.stack, Work{n.a, def_entry(r, n.fn, w.scope, w.depth), w.depth})
		case .Bind, .Reduce, .Foreach:
			inner := bind_scope(n, w.scope, w.depth + 1)
			outer := 1 if n.kind == .Bind else 2
			multi := len(n.patterns) > 1
			#reverse for k in n.keys {
				append(&r.stack, Work{k, inner if multi else w.scope, w.depth + 1 if multi else w.depth})
			}
			for i := 3; i >= outer; i -= 1 {
				append(&r.stack, Work{child(n, i), inner, w.depth + 1})
			}
			for i := outer - 1; i >= 0; i -= 1 {
				append(&r.stack, Work{child(n, i), w.scope, w.depth})
			}
		case .Label:
			e := new_clone(Scope{parent = w.scope, kind = .Label, name = n.name, depth = w.depth + 1})
			append(&r.stack, Work{n.a, e, w.depth + 1})
		case .Identity, .Field, .Index, .Slice, .Iterate, .Literal, .String, .Format, .Array, .Object, .Neg, .Pipe, .Comma,
		     .Binary, .And, .Or, .Alt, .If, .Try, .Update:
			for i := child_count(n) - 1; i >= 0; i -= 1 {
				append(&r.stack, Work{child(n, i), w.scope, w.depth})
			}
		}
	}
}

@(private)
resolve_var :: proc(r: ^Resolver, n: ^Node, w: Work) {
	if e := lookup(w.scope, .Var, n.name, 0); e != nil {
		if e.kind == .Global {
			n.kind, n.value = .Literal, e.value
		} else {
			n.ref = {hops = w.depth - e.depth, slot = e.slot, kind = .Var}
		}
		return
	}
	for g, i in r.prog.globals {
		if g == n.name {
			n.ref = {slot = u16(i), kind = .Global}
			return
		}
	}
	if bv := builtin_var_of(n.name); bv != nil {
		n.kind = .Call
		n.builtin = bv
		n.ref = {kind = .None}
		return
	}
	compile_error(r, n, "$%s is not defined", n.name)
}

@(private)
resolve_call :: proc(r: ^Resolver, n: ^Node, w: Work) {
	if intrinsics.expect(r.prog.unit.has_tilde, false) && len(n.name) > 0 && n.name[0] == '~' {
		resolve_embed_call(r, n, w)
		return
	}
	if e := lookup(w.scope, .Def, n.name, len(n.args)); e != nil {
		n.callee = e.fn
		if e.kind == .Param {
			n.ref = {hops = w.depth - e.depth, slot = e.slot, kind = .Param}
		} else {
			n.ref = {hops = w.depth - e.depth, kind = .Def}
			queue_body(r, e.fn)
		}
		return
	}
	if b := find_builtin(n.name, len(n.args)); b != nil {
		n.builtin = b
		return
	}
	if idx := find_prelude_def(n.name, len(n.args)); idx >= 0 {
		fn := r.prelude_funcs[idx]
		if fn == nil {
			fn = parse_prelude_def(r, idx)
			if fn == nil {
				return
			}
			r.prelude_funcs[idx] = fn
			r.has_prelude = true
		}
		n.callee = fn
		n.ref = {hops = w.depth, kind = .Def}
		queue_body(r, fn)
		return
	}
	compile_error(r, n, "%s/%d is not defined", n.name, len(n.args))
}

@(private)
queue_body :: proc(r: ^Resolver, fn: ^Func) {
	info := fn_info(fn)^
	if info.bound {
		return
	}
	info.bound = true
	append(&r.prog.funcs, fn)
	s, d := info.scope, info.depth
	if len(fn.params) > 0 {
		d += 1
		for p, i in fn.params {
			s = new_clone(Scope{parent = s, kind = .Param, name = p, depth = d, slot = u16(i), fn = fn})
		}
	}
	append(&r.stack, Work{fn.body, s, d})
}

@(private)
import_scope :: proc(r: ^Resolver, imports: []Import, s: ^Scope) -> ^Scope {
	top := s
	for imp in imports {
		lib := imp.lib
		if lib == nil {
			continue
		}
		if lib.is_data {
			for name in ([2]string{imp.name, strings.concatenate({imp.name, "::", imp.name})}) {
				top = new_clone(Scope{parent = top, kind = .Global, name = name, value = lib.data})
			}
		} else {
			for e in lib.entries {
				name := e.name if imp.name == "" else strings.concatenate({imp.name, "::", e.name})
				top = new_clone(Scope{parent = top, kind = .Def, name = name, arity = e.arity, fn = e.fn})
			}
		}
	}
	return top
}

@(private)
bind_lib :: proc(r: ^Resolver, lib: ^Lib, base: ^Scope) {
	s := import_scope(r, lib.imports, base)
	entries := make([dynamic]^Scope)
	for d := lib.defs; d != nil; d = d.a {
		s = def_entry(r, d.fn, s, 0)
		append(&entries, s)
	}
	lib.entries = entries[:]
	r.file, r.src = lib.path, lib.src
	for e in lib.entries {
		queue_body(r, e.fn)
	}
	drain(r)
	r.file, r.src = "", ""
}

@(private)
bind_scope :: proc(n: ^Node, s: ^Scope, depth: u32) -> ^Scope {
	top := s
	slots: u16
	stack := make([dynamic]^Pattern, 0, 8)
	defer delete(stack)
	bind_name :: proc(top: ^^Scope, s: ^Scope, slots: ^u16, depth: u32, name: string) -> u16 {
		for e := top^; e != s; e = e.parent {
			if e.name == name {
				return e.slot
			}
		}
		slot := slots^
		top^ = new_clone(Scope{parent = top^, kind = .Var, name = name, depth = depth, slot = slot})
		slots^ += 1
		return slot
	}
	#reverse for p in n.patterns {
		append(&stack, p)
	}
	for len(stack) > 0 {
		p := pop(&stack)
		switch p.kind {
		case .Var:
			p.slot = bind_name(&top, s, &slots, depth, p.name)
		case .Array:
			#reverse for e in p.elems {
				append(&stack, e)
			}
		case .Object:
			for &m in p.members {
				if m.var != "" {
					m.slot = bind_name(&top, s, &slots, depth, m.var)
				}
			}
			#reverse for m in p.members {
				if m.pattern != nil {
					append(&stack, m.pattern)
				}
			}
		}
	}
	n.slots = slots
	return top
}
