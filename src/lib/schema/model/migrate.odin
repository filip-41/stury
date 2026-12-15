// Versioned models: a plan of registered migration steps (`v1 -> v2 -> v3`) that rewrite a document to the current
// version before it loads, and `schema.compare` compatibility checks between version schemas.
package model

import "base:runtime"
import "core:mem"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import jschema "stury:lib/schema/schema"

Overlay_Migrate_Proc :: proc(ov: ^edit.Overlay, data: rawptr, allocator: runtime.Allocator) -> Error
// `opts` is the caller's `Migrate_Opts`: a step that reads `src` through a model should apply its `dups` and `budget`.
Doc_Migrate_Proc :: proc(src: ^tape.Document, data: rawptr, opts: Migrate_Opts, allocator: runtime.Allocator) -> (tape.Document, Error)
Version_Extract_Proc :: proc(doc: ^tape.Document, data: rawptr) -> (version: int, ok: bool)

@(private)
Migration_Step :: struct { from, to: int, run: union { Overlay_Migrate_Proc, Doc_Migrate_Proc }, data: rawptr }

@(private)
Version_Schema :: struct { version: int, desc: rules.Description, plan: check.Plan }

// Initialise with `migration_plan_init`, free with `migration_plan_destroy`. It owns an arena, so it is never copied:
// `Versioned_Model` holds it by pointer. Errors that name a field point into the plan's strings and end with it.
Migration_Plan :: struct {
	current:          int,
	version_field:    string,
	fallback_field:   string,
	version_pointer:  string,
	fallback_pointer: string,
	fallback_set:     bool,
	extract:          Version_Extract_Proc,
	extract_data:     rawptr,
	steps:            [dynamic]Migration_Step,
	step_from:        map[int]int, // the index in `steps` of the step out of each version
	schemas:          [dynamic]Version_Schema,
	schema_of:        map[int]int, // the index in `schemas` of each version's schema
	arena:            mem.Dynamic_Arena,
	arena_ready:      bool,
	validated:        bool, // `migration_plan_validate` passed and no step was added since
	allocator:        runtime.Allocator,
}

// `dups` and `budget` bound the schema validation and every typed step. `versioned_load_document` takes them from its
// `Load_Opts` while they are left at their defaults.
Migrate_Opts :: struct {
	skip_source_validation: bool,
	validate_steps:         bool,
	skip_target_validation: bool,
	dups:                   tape.Duplicates,
	budget:                 tape.Budget,
}

Migration_Result :: struct { from_version, to_version, steps_run: int, migrated: bool }

// `backward_compatible`: the new schema accepts every document of the old one. `forward_compatible`: the reverse.
// `requires_migration` is "not proven backward compatible", so an undecided comparison requires one too.
Schema_Compat :: struct {
	from_version, to_version: int,
	backward_compatible:      bool,
	forward_compatible:       bool,
	requires_migration:       bool,
	comparison:               jschema.Comparison,
}

Versioned_Model :: struct($T: typeid) { target: ^Model(T), plan: ^Migration_Plan }

@(optimization_mode = "favor_size")
schema_compat_destroy :: proc(c: ^Schema_Compat) {
	if c == nil { return }
	jschema.comparison_destroy(&c.comparison)
	c^ = {}
}

// The plan copies both field names. Passing `fallback_field = ""` disables the fallback field. After an allocation
// failure it is left destroyed.
@(optimization_mode = "favor_size")
migration_plan_init :: proc(p: ^Migration_Plan, current_version: int, version_field := "schema_version", fallback_field := "version", allocator := context.allocator) -> (err: runtime.Allocator_Error) {
	if p == nil { return .Invalid_Argument }
	p^ = {current = current_version, version_field = version_field, fallback_field = fallback_field, fallback_set = true, allocator = allocator}
	arena := plan_arena(p)
	defer if err != nil { migration_plan_destroy(p) }
	if len(version_field) > 0 { p.version_field = strings.clone(version_field, arena) or_return }
	if len(fallback_field) > 0 { p.fallback_field = strings.clone(fallback_field, arena) or_return }
	p.version_pointer = tape.pointer_of({tape.Name(p.version_field)}, arena) or_return
	if len(p.fallback_field) > 0 { p.fallback_pointer = tape.pointer_of({tape.Name(p.fallback_field)}, arena) or_return }
	return nil
}

@(optimization_mode = "favor_size")
migration_plan_destroy :: proc(p: ^Migration_Plan) {
	if p == nil { return }
	for &vs in p.schemas { check.plan_destroy(&vs.plan) }
	delete(p.steps); delete(p.schemas); delete(p.step_from); delete(p.schema_of)
	if p.arena_ready { mem.dynamic_arena_destroy(&p.arena) }
	p^ = {}
}

@(private, optimization_mode = "favor_size")
plan_arena :: proc(p: ^Migration_Plan) -> runtime.Allocator {
	plan_ready(p)
	return mem.dynamic_arena_allocator(&p.arena)
}

@(private, optimization_mode = "favor_size")
plan_ready :: proc(p: ^Migration_Plan) {
	if p.arena_ready { return }
	alloc := p.allocator if p.allocator.procedure != nil else context.allocator
	p.allocator, p.arena_ready = alloc, true
	mem.dynamic_arena_init(&p.arena, alloc, alloc)
	p.steps.allocator, p.schemas.allocator = alloc, alloc
	p.step_from.allocator, p.schema_of.allocator = alloc, alloc
	if len(p.version_field) == 0 { p.version_field = "schema_version" }
	if !p.fallback_set && len(p.fallback_field) == 0 { p.fallback_field = "version" }
}

// Replaces how the version is read. `fn` reports `ok = false` when the document carries none.
@(optimization_mode = "favor_size")
set_version_extractor :: proc(p: ^Migration_Plan, fn: Version_Extract_Proc, data: rawptr = nil) {
	if p != nil { p.extract, p.extract_data = fn, data }
}

register_migration :: proc { register_overlay_migration, register_doc_migration, register_typed_migration }

@(private, optimization_mode = "favor_size")
add_migration_step :: proc(p: ^Migration_Plan, step: Migration_Step) -> Error {
	if step.from == step.to { return Model_Error{kind = .Cyclic_Migration, want = {text = "self-loop"}} }
	plan_ready(p)
	if i, has := p.step_from[step.from]; has {
		return Model_Error{kind = .Duplicate_Migration, want = {text = "duplicate step" if p.steps[i].to == step.to else "ambiguous outgoing migration"}}
	}
	if _, err := append(&p.steps, step); err != nil { return err }
	if _, err := map_insert(&p.step_from, step.from, len(p.steps) - 1); err != nil { pop(&p.steps); return err }
	p.validated = false
	return nil
}

@(require_results, optimization_mode = "favor_size")
register_overlay_migration :: proc(p: ^Migration_Plan, from, to: int, fn: Overlay_Migrate_Proc, data: rawptr = nil) -> Error {
	if p == nil || fn == nil { return Model_Error{kind = .Bad_Option, want = {text = "migration"}} }
	return add_migration_step(p, {from = from, to = to, run = fn, data = data})
}

@(require_results, optimization_mode = "favor_size")
register_doc_migration :: proc(p: ^Migration_Plan, from, to: int, fn: Doc_Migrate_Proc, data: rawptr = nil) -> Error {
	if p == nil || fn == nil { return Model_Error{kind = .Bad_Option, want = {text = "migration"}} }
	return add_migration_step(p, {from = from, to = to, run = fn, data = data})
}

// Loads the document through `from_model`, runs `convert`, and dumps the result through `to_model`. `convert` copies
// everything it keeps into `dst` with `allocator`, as both values are freed afterwards. Both models must outlive the plan.
@(require_results, optimization_mode = "favor_size")
register_typed_migration :: proc(p: ^Migration_Plan, from, to: int, from_model: ^Model($A), to_model: ^Model($B), convert: proc(src: ^A, dst: ^B, allocator: runtime.Allocator) -> Error) -> Error {
	if p == nil || from_model == nil || to_model == nil || convert == nil { return Model_Error{kind = .Bad_Option, want = {text = "typed migration"}} }
	Typed_Thunk :: struct { from_m: ^Model(A), to_m: ^Model(B), convert: proc(src: ^A, dst: ^B, allocator: runtime.Allocator) -> Error }
	thunk, aerr := new(Typed_Thunk, plan_arena(p))
	if aerr != nil { return aerr }
	thunk^ = {from_model, to_model, convert}
	run_typed :: proc(src: ^tape.Document, data: rawptr, opts: Migrate_Opts, allocator: runtime.Allocator) -> (tape.Document, Error) {
		tk := (^Typed_Thunk)(data)
		old_v: A
		if lerr := load_document(tk.from_m, src, &old_v, opts = {dups = opts.dups, budget = opts.budget}, allocator = allocator); lerr != nil { return {}, lerr }
		defer free_value(&old_v, type_info_of(A), allocator)
		new_v: B
		defer free_value(&new_v, type_info_of(B), allocator)
		if cerr := tk.convert(&old_v, &new_v, allocator); cerr != nil { return {}, cerr }
		return dump_document(tk.to_m, &new_v, allocator = allocator)
	}
	return register_doc_migration(p, from, to, run_typed, thunk)
}

// Compiles `desc` into the schema that validates documents of `version`. A version registers once.
@(require_results, optimization_mode = "favor_size")
register_version_schema :: proc(p: ^Migration_Plan, version: int, desc: ^rules.Description) -> Error {
	if p == nil || desc == nil || len(desc.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "schema"}} }
	if find_version_schema(p, version) != nil { return Model_Error{kind = .Bad_Option, want = {text = "version already registered"}} }
	arena := plan_arena(p)
	copy_d := rules.clone_description(desc, arena, p.allocator) or_return
	cp, cerr := check.compile(&copy_d, p.allocator)
	if cerr.kind != .None { return Model_Error{kind = map_rules_kind(cerr.kind), want = {text = cerr.keyword}} }
	if _, err := append(&p.schemas, Version_Schema{version, copy_d, cp}); err != nil { check.plan_destroy(&cp); return err }
	if _, err := map_insert(&p.schema_of, version, len(p.schemas) - 1); err != nil { check.plan_destroy(&cp); pop(&p.schemas); return err }
	return nil
}

@(require_results, optimization_mode = "favor_size")
register_version_model :: proc(p: ^Migration_Plan, version: int, m: ^Model($T), direction := Direction.Load) -> Error {
	if p == nil || m == nil { return Model_Error{kind = .Bad_Option, want = {text = "model"}} }
	plan_ready(p)
	desc := schema(m, direction, p.allocator) or_return; defer rules.description_destroy(&desc)
	return register_version_schema(p, version, &desc)
}

@(private, optimization_mode = "favor_size")
find_version_schema :: proc(p: ^Migration_Plan, version: int) -> ^Version_Schema {
	if p == nil { return nil }
	i, has := p.schema_of[version]
	return &p.schemas[i] if has else nil
}

@(private, optimization_mode = "favor_size")
find_outgoing_step :: proc(p: ^Migration_Plan, from: int) -> (^Migration_Step, bool) {
	if p == nil { return nil, false }
	i, has := p.step_from[from]
	return &p.steps[i] if has else nil, has
}

// Refuses a step that goes back to an older version. Every step runs forward, so a plan that passes has no cycle.
@(require_results, optimization_mode = "favor_size")
migration_plan_validate :: proc(p: ^Migration_Plan) -> Error {
	if p == nil { return Model_Error{kind = .Bad_Option, want = {text = "plan"}} }
	if p.validated { return nil }
	for s in p.steps {
		if s.from < s.to { continue }
		if closes_cycle(p, s) { return Model_Error{kind = .Cyclic_Migration, want = {text = "cycle"}} }
		return Model_Error{kind = .Downgrade_Not_Allowed, want = {text = "downgrade step"}}
	}
	p.validated = true
	return nil
}

// Whether the steps from `s.to` lead back to `s.from`. Each version has at most one outgoing step.
@(private, optimization_mode = "favor_size")
closes_cycle :: proc(p: ^Migration_Plan, s: Migration_Step) -> bool {
	cur := s.to
	for _ in 0 ..= len(p.steps) {
		if cur == s.from { return true }
		next, ok := find_outgoing_step(p, cur)
		if !ok { return false }
		cur = next.to
	}
	return false
}

@(require_results, optimization_mode = "favor_size")
check_schema_compat :: proc(old_desc, new_desc: ^rules.Description, from_version := 0, to_version := 0, opts := jschema.Compare_Options{}, allocator := context.allocator) -> (c: Schema_Compat, err: runtime.Allocator_Error) {
	if old_desc == nil || new_desc == nil { return {}, .Invalid_Argument }
	comp := jschema.compare(old_desc, new_desc, opts, allocator) or_return
	bw := comp.old_in_new.verdict == .Yes
	return {from_version, to_version, bw, comp.new_in_old.verdict == .Yes, !bw, comp}, nil
}

// `Unknown_Version` when either version has no registered schema.
@(require_results, optimization_mode = "favor_size")
check_version_compat :: proc(p: ^Migration_Plan, from_version, to_version: int, opts := jschema.Compare_Options{}, allocator := context.allocator) -> (c: Schema_Compat, err: Error) {
	old_s, new_s := find_version_schema(p, from_version), find_version_schema(p, to_version)
	if old_s == nil || new_s == nil { return {}, Model_Error{kind = .Unknown_Version, want = {text = "unregistered version schema"}} }
	res := check_schema_compat(&old_s.desc, &new_s.desc, from_version, to_version, opts, allocator) or_return
	return res, nil
}

@(require_results, optimization_mode = "favor_size")
verify_migration_plan_compat :: proc(p: ^Migration_Plan, opts := jschema.Compare_Options{}, allocator := context.allocator) -> Error {
	migration_plan_validate(p) or_return
	if len(p.schemas) <= 1 { return nil }
	versions := make([]int, len(p.schemas), allocator) or_return; defer delete(versions, allocator)
	for vs, i in p.schemas { versions[i] = vs.version }
	base_sort.ordered(versions)
	for i in 0 ..< len(versions) - 1 {
		v_from, v_to := versions[i], versions[i + 1]
		compat := check_version_compat(p, v_from, v_to, opts, allocator) or_return; defer schema_compat_destroy(&compat)
		if compat.requires_migration && !has_migration_path(p, v_from, v_to) {
			return Model_Error{kind = .Incompatible_Schema, want = {text = "breaking schema change without migration"}}
		}
	}
	return nil
}

@(private, optimization_mode = "favor_size")
has_migration_path :: proc(p: ^Migration_Plan, from, to: int) -> bool {
	if from == to { return true }
	cur := from
	for hops := 0; hops <= len(p.steps); hops += 1 {
		step, ok := find_outgoing_step(p, cur)
		if !ok { return false }
		if step.to == to { return true }
		cur = step.to
	}
	return false
}

@(private, optimization_mode = "favor_size")
version_field_pointer :: proc(p: ^Migration_Plan, field: string) -> string {
	if field == "schema_version" { return "/schema_version" }
	if field == "version" { return "/version" }
	if p != nil {
		if field == p.version_field && len(p.version_pointer) > 0 { return p.version_pointer }
		if field == p.fallback_field && len(p.fallback_pointer) > 0 { return p.fallback_pointer }
		if ptr, err := tape.pointer_of({tape.Name(field)}, plan_arena(p)); err == nil { return ptr }
	}
	return ""
}

// The version of `doc`: the extractor's, else the plan's version field, else its fallback field (a number, or a string
// such as "v2"). `dups` picks how a repeated field is handled, resolved against `doc.format` just as a load does.
// Errors name the plan's pointer strings, which end with the plan.
@(require_results, optimization_mode = "favor_size")
extract_document_version :: proc(p: ^Migration_Plan, doc: ^tape.Document, dups := tape.Duplicates.Default) -> (version: int, err: Error) {
	if doc == nil || len(doc.nodes) == 0 { return 0, Model_Error{kind = .Bad_Option, want = {text = "document"}} }
	if doc.partial != nil { return 0, Model_Error{kind = .Unsupported, want = {text = "partial"}} }
	policy, dups_ok := resolve_dups(dups, doc.format)
	if !dups_ok { return 0, Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	if p != nil && p.extract != nil {
		v, ok := p.extract(doc, p.extract_data)
		return v, nil if ok else Model_Error{kind = .Missing_Version, want = {text = "extractor"}}
	}
	primary := p.version_field if (p != nil && len(p.version_field) > 0) else "schema_version"
	fallback := "version"
	if p != nil && (p.fallback_set || len(p.fallback_field) > 0) { fallback = p.fallback_field }
	alloc := p.allocator if (p != nil && p.allocator.procedure != nil) else context.allocator
	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, alloc, alloc); defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	read := tape.Duplicates.First if policy == .First else tape.Duplicates.Last
	vnode, presence := tape.member(tape.Reader{doc = doc}, tape.ROOT, primary, read)
	field_used := primary
	if presence != .Found && len(fallback) > 0 && fallback != primary { vnode, presence = tape.member(tape.Reader{doc = doc}, tape.ROOT, fallback, read); field_used = fallback }
	if presence != .Found { return 0, Model_Error{kind = .Missing_Version, want = {text = primary}} }
	if policy == .Refuse {
		if first, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, field_used, .First); first != vnode {
			return 0, Model_Error{kind = .Duplicate_Key, at = doc.nodes[vnode].lo, pointer = version_field_pointer(p, field_used)}
		}
	}
	v, ok := parse_version_token(doc, vnode, scratch)
	// `.Group` reads a repeated version as a list, which names no version.
	if policy == .Group { if first, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, field_used, .First); first != vnode { ok = false } }
	if !ok { return 0, Model_Error{kind = .Missing_Version, pointer = version_field_pointer(p, field_used), want = {text = "integer version"}} }
	return v, nil
}

@(private, optimization_mode = "favor_size")
parse_strict_version_digits :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 { return 0, false }
	n, limit := u64(0), u64(max(int))
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		d := u64(c - '0')
		if n > (limit - d) / 10 { return 0, false }
		n = n * 10 + d
	}
	return int(n), true
}

@(private, optimization_mode = "favor_size")
parse_version_token :: proc(doc: ^tape.Document, node: tape.Node_Index, scratch: runtime.Allocator) -> (int, bool) {
	if node == tape.NO_NODE || int(node) >= len(doc.nodes) { return 0, false }
	buf: [64]u8 = ---
	#partial switch doc.nodes[node].kind {
	case .Number:
		s, owned, ok := rules.value_number_text(rules.Node_Ref{doc, node}, buf[:], scratch)
		if !ok { return 0, false }
		defer if owned { delete(s, scratch) }
		return parse_strict_version_digits(s)
	case .String, .Plain:
		s, owned, ok := rules.value_string(rules.Node_Ref{doc, node}, buf[:], scratch)
		if !ok { return 0, false }
		defer if owned { delete(s, scratch) }
		t := strings.trim_space(s)
		if len(t) > 1 && (t[0] == 'v' || t[0] == 'V') { t = t[1:] }
		return parse_strict_version_digits(t)
	}
	return 0, false
}

// Validates `doc` against the schema registered for `version`. A version with no registered schema passes unchecked.
@(private, optimization_mode = "favor_size")
validate_doc_against_version :: proc(p: ^Migration_Plan, version: int, doc: ^tape.Document, policy: tape.Duplicates, budget: tape.Budget, sink: ^Sink, allocator: runtime.Allocator) -> Error {
	vs := find_version_schema(p, version)
	if vs == nil { return nil }
	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, allocator, allocator); defer mem.dynamic_arena_destroy(&scratch_arena)
	first: Model_Error; oom := false; exc: tape.Exceeded; walk_err: tape.Error
	if run_check_plan(&vs.plan, doc, policy, budget, nil, sink, &first, &oom, &exc, &walk_err, allocator, mem.dynamic_arena_allocator(&scratch_arena), .Check_Failed) { return nil }
	if exc.kind != .None { error_destroy(first, allocator); return tape.Error(exc) }
	if walk_err != nil { error_destroy(first, allocator); return walk_err }
	if oom { error_destroy(first, allocator); return runtime.Allocator_Error.Out_Of_Memory }
	return first if first.kind != .None else Model_Error{kind = .Check_Failed}
}

// Rewrites `doc` to `target_version` (the plan's current one when `nil`) and returns the new document, which the caller
// destroys. A document already at the target is cloned. `.All` is refused for `opts.dups`. On a failure
// `res.steps_run` counts the steps that ran, so the step that failed is the one out of the version they reached.
@(require_results, optimization_mode = "favor_size")
migrate_document :: proc(p: ^Migration_Plan, doc: ^tape.Document, target_version: Maybe(int) = nil, opts := Migrate_Opts{}, sink: ^Sink = nil, allocator := context.allocator) -> (out_doc: tape.Document, res: Migration_Result, err: Error) {
	if p == nil || doc == nil || len(doc.nodes) == 0 { return {}, {}, Model_Error{kind = .Bad_Option, want = {text = "document"}} }
	if doc.partial != nil { return {}, {}, Model_Error{kind = .Unsupported, want = {text = "partial"}} }
	policy, dups_ok := resolve_dups(opts.dups, doc.format)
	if !dups_ok { return {}, {}, Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	migration_plan_validate(p) or_return

	target := target_version.? or_else p.current
	src_ver := extract_document_version(p, doc, policy) or_return
	res = {from_version = src_ver, to_version = target}
	if src_ver > target { return {}, res, Model_Error{kind = .Downgrade_Not_Allowed, want = {text = "target < source"}} }
	if src_ver == target {
		if !opts.skip_target_validation { validate_doc_against_version(p, target, doc, policy, opts.budget, sink, allocator) or_return }
		cloned, cerr := tape.clone_document(doc, allocator)
		return cloned, res, cerr if cerr != nil else nil
	}

	chain := make([dynamic]^Migration_Step, 0, len(p.steps), allocator); defer delete(chain)
	for cur_v := src_ver; cur_v != target; {
		step, ok := find_outgoing_step(p, cur_v)
		if !ok { return {}, res, Model_Error{kind = .Unknown_Version, want = {text = "no migration path"}} }
		append(&chain, step) or_return
		cur_v = step.to
	}
	if !opts.skip_source_validation { validate_doc_against_version(p, src_ver, doc, policy, opts.budget, sink, allocator) or_return }

	cur_doc, owns_cur := doc^, false
	defer if owns_cur { tape.destroy(&cur_doc) }
	for step, idx in chain {
		next_doc: tape.Document
		switch run in step.run {
		case Overlay_Migrate_Proc:
			ov: edit.Overlay
			if ierr := edit.init(&ov, &cur_doc, allocator); ierr != nil { return {}, res, edit_failed(ierr) }
			defer edit.destroy(&ov)
			run(&ov, step.data, allocator) or_return
			root_h, rerr := edit.ensure_root(&ov)
			if rerr != nil { return {}, res, edit_failed(rerr) }
			target_fmt := cur_doc.format if (cur_doc.format != nil && .Binary not_in cur_doc.format.caps) else nil
			mat, merr := edit.materialize_subtree(&ov, root_h, opts = {target_format = target_fmt}, allocator = allocator)
			if merr != nil { return {}, res, edit_failed(merr) }
			next_doc = mat
		case Doc_Migrate_Proc:
			next_doc = run(&cur_doc, step.data, opts, allocator) or_return
		}
		if owns_cur { tape.destroy(&cur_doc) }
		cur_doc, owns_cur, res.steps_run = next_doc, true, res.steps_run + 1
		if idx < len(chain) - 1 && opts.validate_steps { validate_doc_against_version(p, step.to, &cur_doc, policy, opts.budget, sink, allocator) or_return }
	}
	if !opts.skip_target_validation { validate_doc_against_version(p, target, &cur_doc, policy, opts.budget, sink, allocator) or_return }
	res.migrated, owns_cur = true, false
	return cur_doc, res, nil
}

// An overlay's error as a model error: a refusal is a failed migration that keeps its detail and place, and the rest
// keep their own kind.
@(private, optimization_mode = "favor_size")
edit_failed :: proc(e: edit.Error) -> Error {
	switch v in e {
	case edit.Refusal:            return Model_Error{kind = .Migration_Failed, at = v.at, want = {text = v.detail}}
	case tape.Fault:              return tape.Error(v)
	case tape.Exceeded:           return tape.Error(v)
	case tape.Bad_Option:         return tape.Error(v)
	case runtime.Allocator_Error: return v
	}
	return nil
}

// Migrates `doc` to the plan's current version when it is older, then loads it into `out`. The version read, the
// validation and the typed steps take `migrate_opts.dups` and `.budget`, or `load_opts`' while those are unset.
@(require_results, optimization_mode = "favor_size")
versioned_load_document :: proc(vm: ^Versioned_Model($T), doc: ^tape.Document, out: ^T, sink: ^Sink = nil, load_opts := Load_Opts{}, migrate_opts := Migrate_Opts{}, allocator := context.allocator) -> (res: Migration_Result, err: Error) {
	if vm == nil || vm.target == nil || vm.plan == nil || doc == nil || out == nil { return {}, Model_Error{kind = .Bad_Option, want = {text = "versioned_model"}} }
	if doc.partial != nil { return {}, Model_Error{kind = .Unsupported, want = {text = "partial"}} }
	mopts := migrate_opts
	if mopts.dups == .Default { mopts.dups = load_opts.dups }
	if mopts.budget == {} { mopts.budget = load_opts.budget }
	policy, dups_ok := resolve_dups(mopts.dups, doc.format)
	if !dups_ok { return {}, Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	migration_plan_validate(vm.plan) or_return
	src_ver, target := extract_document_version(vm.plan, doc, policy) or_return, vm.plan.current
	res = {from_version = src_ver, to_version = target}
	if src_ver == target {
		if !mopts.skip_target_validation { validate_doc_against_version(vm.plan, target, doc, policy, mopts.budget, sink, allocator) or_return }
		load_document(vm.target, doc, out, sink, load_opts, allocator) or_return
		return res, nil
	}
	migrated, mres, merr := migrate_document(vm.plan, doc, target, mopts, sink, allocator)
	if merr != nil { return mres, merr }
	defer tape.destroy(&migrated)
	load_document(vm.target, &migrated, out, sink, load_opts, allocator) or_return
	return mres, nil
}
