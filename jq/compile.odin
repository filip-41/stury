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
	prelude:    ^Node, // the definitions of `PRELUDE`, chained by `a`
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
	prelude_start := len(u.order)
	prelude := parse(u, PRELUDE, &errs, tape.DEFAULT_DEPTH, "<builtin>")
	if len(errs) > 0 {
		panic(errs[0].msg)
	}
	globals := make([]string, 2 + len(opts.variables))
	globals[GLOBAL_ENV], globals[GLOBAL_PROG_ARGS] = "ENV", "__prog_args"
	copy(globals[2:], opts.variables)
	prog.globals, prog.prelude = globals, prelude.defs

	r := Resolver{prog = prog, errors = &errs, opts = opts, backing = allocator}
	scope := prelude_scope(&r, prelude.defs)
	for lib in libs {
		bind_lib(&r, lib, scope)
	}
	scope = import_scope(&r, imports, scope)
	body := parsed.body
	if body == nil {
		body = mk_node(u, Node{kind = .Identity})
		if parsed.defs != nil {
			last := parsed.defs
			for last.a != nil {
				last = last.a
			}
			last.a = body
			body = parsed.defs
		}
	}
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
	inline_prelude(prog, prelude_start)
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
	prog:      ^Program,
	errors:    ^[dynamic]Compile_Error,
	stack:     [dynamic]Work,
	embeds:    [dynamic]Embed_Slot,
	opts:      Compile_Options,
	backing:   runtime.Allocator,
	file, src: string,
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

@(private)
prelude_scope :: proc(r: ^Resolver, defs: ^Node) -> ^Scope {
	s: ^Scope
	for d := defs; d != nil; d = d.a {
		d.fn.prelude = true
		s = def_entry(r, d.fn, s, 0)
	}
	return s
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
	append(r.errors, Compile_Error{msg = fmt.aprintf(format, ..args), loc = n.loc, file = r.file, src = r.src})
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

// ---- Marking

@(private)
mark :: proc(prog: ^Program) {
	order := prog.unit.order[:]
	alt := false
	for n in order {
		alt ||= len(n.patterns) > 1
	}
	for fn in prog.funcs {
		fn.single = true
		fn.params_single = make([]bool, len(fn.params))
		for &p in fn.params_single {
			p = true
		}
	}
	for changed := true; changed; {
		changed = false
		for n in order {
			if single_of(n, alt, &changed) {
				n.flags += {.Single}
			} else {
				n.flags -= {.Single}
			}
		}
		#reverse for fn in prog.funcs {
			if fn.single && .Single not_in fn.body.flags {
				fn.single, changed = false, true
			}
		}
	}
	for n in order {
		h := 0
		native := .Single in n.flags && native_kind(n)
		for i in 0 ..< child_count(n) {
			if c := child(n, i); c != nil {
				h = max(h, int(c.height))
				native &&= .Native in c.flags
			}
		}
		if n.kind == .Array && !native {
			_, _, native = map_parts(n.a)
		}
		if n.kind == .Reduce && !native && .Single in n.flags {
			native = is_native_reduce(n)
		}
		if n.kind == .Object && has_distinct_literal_keys(n) {
			n.flags += {.Distinct_Keys}
		}
		n.height = u8(min(h + 1, 255))
		if native && int(n.height) <= NATIVE_HEIGHT {
			n.flags += {.Native}
		}
	}
	mark_reachable_usage(prog)
}

@(private = "file")
could_be_fact_key :: proc(n: ^Node) -> bool {
	if n == nil {
		return false
	}
	#partial switch n.kind {
	case .Literal:
		return query.type_of(n.value) == .Object
	case .Neg, .String, .Format, .Array:
		return false
	}
	return true
}

@(private = "file")
mark_reachable_usage :: proc(prog: ^Program) {
	stack := make([dynamic]^Node, 0, 32)
	defer delete(stack)
	if prog.body != nil {
		append(&stack, prog.body)
	}
	for fn in prog.funcs {
		if fn.body != nil {
			append(&stack, fn.body)
		}
	}
	for len(stack) > 0 {
		n := pop(&stack)
		if n.kind == .Call && n.builtin != nil {
			if n.builtin.fn == v_where {
				prog.uses_where = true
			}
			if intrinsics.expect(len(prog.embeds) > 0, false) && n.builtin.op == .Embed {
				if int(n.slots) < len(prog.embeds) {
					ep := &prog.embeds[n.slots].prog
					if ep.uses_where {
						prog.uses_where = true
					}
					if ep.uses_facts {
						prog.uses_facts = true
					}
				}
			}
			if n.builtin.fn == v_fact_step || n.builtin.fn == v_attribute_step ||
			   n.builtin.op == .Getpath || n.builtin.op == .Css ||
			   n.builtin.fn == v_setpath || n.builtin.fn == v_delpaths {
				prog.uses_facts = true
			}
		} else if n.kind == .Index && could_be_fact_key(n.b) {
			prog.uses_facts = true
		}
		for i in 0 ..< child_count(n) {
			if c := child(n, i); c != nil {
				append(&stack, c)
			}
		}
	}
}

@(private)
is_single :: #force_inline proc(n: ^Node) -> bool {
	return n == nil || .Single in n.flags
}

@(private)
single_of :: proc(n: ^Node, alt: bool, changed: ^bool) -> bool {
	a, b, c := is_single(n.a), is_single(n.b), is_single(n.c)
	args, keys := true, true
	for x in n.args {
		args &&= is_single(x)
	}
	for x in n.keys {
		keys &&= is_single(x)
	}
	switch n.kind {
	case .Identity, .Literal, .Array, .Var, .Break:
		return true
	case .Field, .Format, .Neg, .Label, .Def:
		return a
	case .Index, .Slice, .Pipe, .Binary, .And, .Or, .Alt, .Try, .If:
		return a && b && c
	case .Bind:
		return a && b && keys && len(n.patterns) == 1
	case .String, .Object:
		return args
	case .Reduce:
		return b
	case .Iterate, .Comma, .Foreach:
		return false
	case .Update:
		return n.op == .Modify || b
	case .Call:
		return single_call(n, args, alt, changed)
	}
	return false
}

@(private)
single_call :: proc(n: ^Node, args, alt: bool, changed: ^bool) -> bool {
	if fn := n.callee; fn != nil {
		if n.ref.kind == .Param {
			return fn.params_single[n.ref.slot]
		}
		for a, i in n.args {
			if !is_single(a) && fn.params_single[i] {
				fn.params_single[i], changed^ = false, true
			}
		}
		return fn.single
	}
	if b := n.builtin; b != nil {
		#partial switch b.kind {
		case .Value, .Single_Args:
			return args
		case .Single:
			return true
		case .Breaks:
			return !alt
		}
	}
	return false
}

// `[t[] | f]` or `[t[]]` with `t` and `f` native, collected in one loop.
@(private)
map_parts :: proc(a: ^Node) -> (t: ^Node, f: ^Node, ok: bool) {
	if a == nil {
		return
	}
	it := a
	if a.kind == .Pipe {
		it, f = a.a, a.b
		if .Native not_in f.flags {
			return nil, nil, false
		}
	}
	if it.kind != .Iterate || .Native not_in it.a.flags {
		return nil, nil, false
	}
	return it.a, f, true
}

// `reduce src as $x (init; upd)` eligible for a tight native loop: single variable pattern,
// native init and update, and source either `t[]` (native `t`) or `range(...)` (native args).
@(private)
is_native_reduce :: proc(n: ^Node) -> bool {
	if len(n.patterns) != 1 || n.patterns[0].kind != .Var {
		return false
	}
	if n.a == nil || n.b == nil || n.c == nil || .Native not_in n.b.flags || .Native not_in n.c.flags {
		return false
	}
	if n.a.kind == .Iterate {
		return n.a.a != nil && .Native in n.a.a.flags
	}
	if n.a.kind == .Call && n.a.builtin != nil && n.a.builtin.op == .Range && len(n.a.args) >= 1 && len(n.a.args) <= 3 {
		for arg in n.a.args {
			if arg == nil || .Native not_in arg.flags {
				return false
			}
		}
		return true
	}
	return false
}

@(private)
has_distinct_literal_keys :: proc(n: ^Node) -> bool {
	if len(n.args) == 0 || len(n.args) > 32 {
		return false
	}
	for i := 0; i < len(n.args); i += 2 {
		k := n.args[i]
		if k == nil || k.kind != .Literal || k.value.kind != .String || n.args[i + 1] == nil {
			return false
		}
		ks := query.text_of(k.value)
		for j := 0; j < i; j += 2 {
			if query.text_of(n.args[j].value) == ks {
				return false
			}
		}
	}
	return true
}

// Whether `a` is a simple non-optional path chain `.`, `.k`, `.[expr]`, `.a.b[i]` (up to 8 steps).
@(private)
simple_update_lhs :: proc(a: ^Node) -> bool {
	for cur, depth := a, 0; cur != nil; depth += 1 {
		if cur.kind == .Identity {
			return true
		}
		if depth >= 8 || .Opt in cur.flags {
			return false
		}
		if cur.kind == .Field || (cur.kind == .Index && cur.b != nil && .Native in cur.b.flags) {
			cur = cur.a
		} else {
			return false
		}
	}
	return false
}

@(private)
native_kind :: proc(n: ^Node) -> bool {
	#partial switch n.kind {
	case .Identity, .Field, .Index, .Slice, .Literal, .String, .Format, .Array, .Object, .Neg, .Pipe, .Binary, .And, .Or,
	     .Alt, .If, .Try, .Var:
		return true
	case .Bind:
		return len(n.patterns) == 1
	case .Update:
		return simple_update_lhs(n.a)
	case .Call:
		return n.builtin != nil && n.builtin.native
	}
	return false
}
