// Versioned models and migrations: chains, steps, errors and compatibility.
package model_test

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(private = "file")
Versioned_Item :: struct {
	schema_version: int,
	a:              string `model:"optional"`,
	b:              []int  `model:"optional"`,
}

@(private = "file")
set_version_2 :: proc(ov: ^edit.Overlay, data: rawptr, allocator: runtime.Allocator) -> model.Error {
	root, rerr := edit.ensure_root(ov)
	if rerr != nil { return model.Model_Error{kind = .Migration_Failed} }
	if _, err := edit.set_member(ov, root, "schema_version", edit.val_int(2)); err != nil { return model.Model_Error{kind = .Migration_Failed} }
	return nil
}

@(private = "file")
copy_item :: proc(src: ^Versioned_Item, dst: ^Versioned_Item, allocator: runtime.Allocator) -> model.Error {
	a, aerr := strings.clone(src.a, allocator)
	if aerr != nil { return aerr }
	dst^ = {schema_version = 2, a = a}
	return nil
}

@(private = "file")
failing_allocator_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
migrate_version_read_follows_dups_policy :: proc(t: ^testing.T) {
	util.deadline(t)
	m, merr := model.compile(nil, Versioned_Item)
	defer model.destroy(&m)
	testing.expect_value(t, merr, nil)
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 2)
	defer model.destroy(&plan)
	testing.expect_value(t, model.register_migration(&plan, 1, 2, set_version_2), nil)
	vm := model.Versioned_Model(Versioned_Item){target = &m, plan = &plan}

	doc := built(t, `{"schema_version":1,"schema_version":2,"a":"x"}`)
	defer tape.destroy(&doc)
	out: Versioned_Item
	defer model.free_value(&out, type_info_of(Versioned_Item), context.allocator)
	res, err := model.versioned_load_document(&vm, &doc, &out, load_opts = {dups = .First}, migrate_opts = {dups = .First})
	testing.expect_value(t, err, nil)
	testing.expect_value(t, res.from_version, 1)
	testing.expect(t, res.migrated)

	// Under `.Group` a repeated version reads as a list, which names no version.
	grouped: Versioned_Item
	defer model.free_value(&grouped, type_info_of(Versioned_Item), context.allocator)
	_, gerr := model.versioned_load_document(&vm, &doc, &grouped, load_opts = {dups = .Group}, migrate_opts = {dups = .Group})
	defer model.error_destroy(gerr)
	gme, gok := gerr.(model.Model_Error)
	testing.expectf(t, gok && gme.kind == .Missing_Version && gme.pointer == "/schema_version", "%v", gerr)
}

@(test)
migrate_typed_step_honours_dups_and_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	m, merr := model.compile(nil, Versioned_Item)
	defer model.destroy(&m)
	testing.expect_value(t, merr, nil)
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 2)
	defer model.destroy(&plan)
	testing.expect_value(t, model.register_migration(&plan, 1, 2, &m, &m, copy_item), nil)

	doc := built(t, `{"schema_version":1,"a":"x","a":"y"}`)
	defer tape.destroy(&doc)
	out, res, err := model.migrate_document(&plan, &doc, opts = {dups = .First})
	defer tape.destroy(&out)
	testing.expect_value(t, err, nil)
	testing.expect(t, res.migrated)

	plain := built(t, `{"schema_version":1,"a":"x","b":[1,2]}`)
	defer tape.destroy(&plain)
	out2, _, err2 := model.migrate_document(&plan, &plain, opts = {budget = {steps = 1}})
	defer tape.destroy(&out2)
	te, is_te := err2.(tape.Error)
	exc, is_exc := te.(tape.Exceeded)
	testing.expect(t, is_te && is_exc && exc.kind == .Steps, "the step's load ignored the budget")
}

@(test)
migrate_plan_init_does_not_keep_caller_strings_on_alloc_failure :: proc(t: ^testing.T) {
	util.deadline(t)
	field := strings.clone("custom_version")
	defer delete(field)
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 2, field, allocator = runtime.Allocator{procedure = failing_allocator_proc})
	defer model.destroy(&plan)
	testing.expect(t, raw_data(plan.version_field) != raw_data(field), "the plan kept the caller's string")
}

@(test)
migrate_reregistering_a_version_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	m, merr := model.compile(nil, Versioned_Item)
	defer model.destroy(&m)
	testing.expect_value(t, merr, nil)
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 2)
	defer model.destroy(&plan)
	testing.expect_value(t, model.register_version_model(&plan, 2, &m), nil)
	err := model.register_version_model(&plan, 2, &m)
	me, ok := err.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Bad_Option, "got %v", err)
}

@(private = "file")
clone_document_step :: proc(src: ^tape.Document, data: rawptr, opts: model.Migrate_Opts, allocator: runtime.Allocator) -> (tape.Document, model.Error) {
	doc, err := tape.clone_document(src, allocator)
	if err != nil { return {}, err }
	return doc, nil
}

@(test)
migrate_doc_step_and_version_schema_validation :: proc(t: ^testing.T) {
	util.deadline(t)
	Strict :: struct {
		schema_version: int,
		name:           string,
	}
	m, merr := model.compile(nil, Strict)
	defer model.destroy(&m)
	testing.expect_value(t, merr, nil)
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 2)
	defer model.destroy(&plan)
	testing.expect_value(t, model.register_version_model(&plan, 1, &m), nil)
	testing.expect_value(t, model.register_doc_migration(&plan, 1, 2, clone_document_step), nil)

	good := built(t, `{"schema_version":1,"name":"n"}`)
	defer tape.destroy(&good)
	out, res, err := model.migrate_document(&plan, &good)
	defer tape.destroy(&out)
	testing.expect_value(t, err, nil)
	testing.expect(t, res.migrated && res.steps_run == 1 && res.from_version == 1 && res.to_version == 2)

	bad := built(t, `{"schema_version":1}`)
	defer tape.destroy(&bad)
	sink: model.Sink
	model.sink_init(&sink, context.allocator)
	defer model.destroy(&sink)
	_, _, verr := model.migrate_document(&plan, &bad, sink = &sink)
	testing.expect(t, verr != nil && len(sink.entries) >= 1, "the version's schema did not reject the source")

	skipped, _, serr := model.migrate_document(&plan, &bad, opts = {skip_source_validation = true})
	defer tape.destroy(&skipped)
	testing.expect_value(t, serr, nil)

	testing.expect(t, model.register_version_schema(&plan, 5, nil) != nil)
}

@(test)
migrate_plan_validate_tells_cycle_from_downgrade_and_rechecks_after_register :: proc(t: ^testing.T) {
	util.deadline(t)
	noop :: proc(ov: ^edit.Overlay, data: rawptr, allocator: runtime.Allocator) -> model.Error { return nil }
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 3)
	defer model.destroy(&plan)
	testing.expect_value(t, model.register_migration(&plan, 1, 2, noop), nil)
	testing.expect_value(t, model.migration_plan_validate(&plan), nil)
	testing.expect_value(t, model.register_migration(&plan, 3, 2, noop), nil)
	err := model.migration_plan_validate(&plan)
	me, ok := err.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Downgrade_Not_Allowed, "got %v", err)
	testing.expect_value(t, model.register_migration(&plan, 2, 3, noop), nil)
	err = model.migration_plan_validate(&plan)
	me, ok = err.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Cyclic_Migration, "got %v", err)
}

@(test)
migrate_plan_validate_scales_linearly :: proc(t: ^testing.T) {
	util.deadline(t)
	noop :: proc(ov: ^edit.Overlay, data: rawptr, allocator: runtime.Allocator) -> model.Error { return nil }
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 5000)
	defer model.destroy(&plan)
	for v in 1 ..< 3000 { testing.expect_value(t, model.register_migration(&plan, v, v + 1, noop), nil) }
	for _ in 0 ..< 200 { testing.expect_value(t, model.migration_plan_validate(&plan), nil) }
}

// An overlay step that runs out of memory says so, and is not a failed migration.
@(test)
migrate_overlay_step_out_of_memory_is_an_allocator_error :: proc(t: ^testing.T) {
	util.deadline(t)
	noop :: proc(ov: ^edit.Overlay, data: rawptr, allocator: runtime.Allocator) -> model.Error { return nil }
	plan: model.Migration_Plan
	model.migration_plan_init(&plan, 3)
	defer model.destroy(&plan)
	testing.expect_value(t, model.register_migration(&plan, 1, 2, noop), nil)
	testing.expect_value(t, model.register_migration(&plan, 2, 3, noop), nil)
	doc := built(t, `{"schema_version":1,"a":[1,2,{"b":"c"}]}`)
	defer tape.destroy(&doc)
	for n in 0 ..< 2000 {
		f := util.Failing{backing = context.allocator, fail_at = n}
		out, res, err := model.migrate_document(&plan, &doc, allocator = util.failing_allocator(&f))
		if err == nil { tape.destroy(&out) }
		_, failed := err.(model.Model_Error)
		testing.expectf(t, !failed, "allocation %d: %v after %d steps", n, err, res.steps_run)
		model.error_destroy(err)
		if !f.failed { break }
	}
}

@(test)
migrations_sequential_chain_overlay_and_typed_and_compat :: proc(t: ^testing.T) {
	util.deadline(t)
	Config_V1 :: struct {
		schema_version: int,
		host:           string,
	}
	Config_V2 :: struct {
		schema_version: int,
		endpoint:       string,
		tls:            bool,
	}
	Config_V3 :: struct {
		schema_version: int,
		endpoint:       string,
		tls:            bool,
		retries:        int `model:">=0,<=10"`,
	}

	m1, e1 := model.compile(nil, Config_V1)
	defer model.destroy(&m1)
	m2, e2 := model.compile(nil, Config_V2)
	defer model.destroy(&m2)
	m3, e3 := model.compile(nil, Config_V3)
	defer model.destroy(&m3)
	testing.expect(t, e1 == nil && e2 == nil && e3 == nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	{
		plan: model.Migration_Plan
		model.migration_plan_init(&plan, current_version = 3, allocator = a)
		defer model.destroy(&plan)

		testing.expect_value(t, model.register_version_model(&plan, 1, &m1), nil)
		testing.expect_value(t, model.register_version_model(&plan, 2, &m2), nil)
		testing.expect_value(t, model.register_version_model(&plan, 3, &m3), nil)

		compat12, cerr12 := model.check_version_compat(&plan, 1, 2, allocator = a)
		defer model.destroy(&compat12)
		testing.expect_value(t, cerr12, nil)
		testing.expect(t, !compat12.backward_compatible)
		testing.expect(t, compat12.requires_migration)

		ver_before := model.verify_migration_plan_compat(&plan, allocator = a)
		vme, is_vme := ver_before.(model.Model_Error)
		testing.expect(t, is_vme && vme.kind == .Incompatible_Schema)

		step_1_to_2 :: proc(ov: ^edit.Overlay, data: rawptr, allocator: runtime.Allocator) -> model.Error {
			_ = data; _ = allocator
			root, rerr := edit.ensure_root(ov)
			if rerr != nil { return model.Model_Error{kind = .Migration_Failed} }
			if err := edit.rename_member(ov, root, "host", "endpoint"); err != nil {
				return model.Model_Error{kind = .Migration_Failed}
			}
			if _, err := edit.set_member(ov, root, "tls", edit.val_bool(true)); err != nil {
				return model.Model_Error{kind = .Migration_Failed}
			}
			if _, err := edit.set_member(ov, root, "schema_version", edit.val_int(2)); err != nil {
				return model.Model_Error{kind = .Migration_Failed}
			}
			return nil
		}
		testing.expect_value(t, model.register_migration(&plan, 1, 2, step_1_to_2), nil)

		step_2_to_3 :: proc(src: ^Config_V2, dst: ^Config_V3, allocator: runtime.Allocator) -> model.Error {
			ep, aerr := strings.clone(src.endpoint, allocator)
			if aerr != nil { return aerr }
			dst^ = Config_V3{
				schema_version = 3,
				endpoint       = ep,
				tls            = src.tls,
				retries        = 3,
			}
			return nil
		}
		testing.expect_value(t, model.register_migration(&plan, 2, 3, &m2, &m3, step_2_to_3), nil)

		testing.expect_value(t, model.verify_migration_plan_compat(&plan, allocator = a), nil)

		vm := model.Versioned_Model(Config_V3){target = &m3, plan = &plan}
		v1_doc, berr := mock.build_text(`{"schema_version":1,"host":"api.internal"}`, nil, {}, a)
		defer tape.destroy(&v1_doc)
		testing.expect_value(t, berr, nil)

		cfg: Config_V3
		defer model.free_value(&cfg, type_info_of(Config_V3), a)
		res, lerr := model.versioned_load_document(&vm, &v1_doc, &cfg, migrate_opts = {validate_steps = true}, allocator = a)
		testing.expect_value(t, lerr, nil)
		testing.expect(t, res.migrated && res.from_version == 1 && res.to_version == 3 && res.steps_run == 2)
		testing.expect(t, cfg.schema_version == 3 && cfg.endpoint == "api.internal" && cfg.tls && cfg.retries == 3)

		v3_doc, berr3 := mock.build_text(`{"schema_version":3,"endpoint":"edge","tls":false,"retries":5}`, nil, {}, a)
		defer tape.destroy(&v3_doc)
		testing.expect_value(t, berr3, nil)

		cfg3: Config_V3
		defer model.free_value(&cfg3, type_info_of(Config_V3), a)
		res3, lerr3 := model.versioned_load_document(&vm, &v3_doc, &cfg3, allocator = a)
		testing.expect_value(t, lerr3, nil)
		testing.expect(t, !res3.migrated && res3.steps_run == 0 && cfg3.endpoint == "edge" && !cfg3.tls && cfg3.retries == 5)

		Config_V4 :: struct {
			schema_version: int,
			endpoint:       string,
			tls:            bool,
			retries:        int    `model:">=0,<=20"`,
			region:         string `model:"optional"`,
		}
		reg_closed: model.Registry
		defer model.destroy(&reg_closed)
		testing.expect_value(t, model.register_extra(&reg_closed, Config_V3, .Forbid), nil)
		testing.expect_value(t, model.register_extra(&reg_closed, Config_V4, .Forbid), nil)
		m3c, e3c := model.compile(&reg_closed, Config_V3, allocator = a)
		defer model.destroy(&m3c)
		m4c, e4c := model.compile(&reg_closed, Config_V4, allocator = a)
		defer model.destroy(&m4c)
		testing.expect(t, e3c == nil && e4c == nil)
		d3, d3err := model.schema(&m3c, .Load, a); defer rules.description_destroy(&d3)
		d4, d4err := model.schema(&m4c, .Load, a); defer rules.description_destroy(&d4)
		testing.expect(t, d3err == nil && d4err == nil)
		compat34, c34err := model.check_schema_compat(&d3, &d4, 3, 4, allocator = a)
		defer model.destroy(&compat34)
		testing.expect_value(t, c34err, runtime.Allocator_Error.None)
		testing.expect(t, compat34.backward_compatible && !compat34.requires_migration)

		bad_v1, bv1_err := mock.build_text(`{"schema_version":1}`, nil, {}, a)
		defer tape.destroy(&bad_v1)
		testing.expect_value(t, bv1_err, nil)
		bad_sink: model.Sink
		model.sink_init(&bad_sink, a)
		defer model.destroy(&bad_sink)
		_, _, src_fail := model.migrate_document(&plan, &bad_v1, sink = &bad_sink, allocator = a)
		testing.expect(t, src_fail != nil && len(bad_sink.entries) >= 1)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
migrations_error_handling_unknown_downgrade_cyclic_and_custom_extractor :: proc(t: ^testing.T) {
	util.deadline(t)
	noop :: proc(ov: ^edit.Overlay, data: rawptr, allocator: runtime.Allocator) -> model.Error {
		_ = ov; _ = data; _ = allocator
		return nil
	}

	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 3)
		defer model.destroy(&p)

		err_self := model.register_migration(&p, 1, 1, noop)
		me1, ok1 := err_self.(model.Model_Error)
		testing.expect(t, ok1 && me1.kind == .Cyclic_Migration)

		testing.expect_value(t, model.register_migration(&p, 1, 2, noop), nil)
		err_dup := model.register_migration(&p, 1, 2, noop)
		me2, ok2 := err_dup.(model.Model_Error)
		testing.expect(t, ok2 && me2.kind == .Duplicate_Migration)
	}

	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 3)
		defer model.destroy(&p)
		testing.expect_value(t, model.register_migration(&p, 1, 2, noop), nil)
		testing.expect_value(t, model.register_migration(&p, 2, 3, noop), nil)
		testing.expect_value(t, model.register_migration(&p, 3, 1, noop), nil)

		verr := model.migration_plan_validate(&p)
		me, ok := verr.(model.Model_Error)
		testing.expect(t, ok && me.kind == .Cyclic_Migration)

		doc := built(t, `{"version":1}`)
		defer tape.destroy(&doc)
		_, _, merr := model.migrate_document(&p, &doc)
		mme, mok := merr.(model.Model_Error)
		testing.expect(t, mok && mme.kind == .Cyclic_Migration)
	}

	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 2)
		defer model.destroy(&p)
		testing.expect_value(t, model.register_migration(&p, 1, 2, noop), nil)

		d3 := built(t, `{"version":3}`)
		defer tape.destroy(&d3)
		_, _, err_down := model.migrate_document(&p, &d3)
		me_down, ok_down := err_down.(model.Model_Error)
		testing.expect(t, ok_down && me_down.kind == .Downgrade_Not_Allowed)

		d0 := built(t, `{"version":0}`)
		defer tape.destroy(&d0)
		_, _, err_unk := model.migrate_document(&p, &d0)
		me_unk, ok_unk := err_unk.(model.Model_Error)
		testing.expect(t, ok_unk && me_unk.kind == .Unknown_Version)

		dmiss := built(t, `{"name":"no-ver"}`)
		defer tape.destroy(&dmiss)
		_, _, err_miss := model.migrate_document(&p, &dmiss)
		me_miss, ok_miss := err_miss.(model.Model_Error)
		testing.expect(t, ok_miss && me_miss.kind == .Missing_Version)

		dv1 := built(t, `{"version":"v1","x":1}`)
		defer tape.destroy(&dv1)
		out_v2, res_v2, err_v2 := model.migrate_document(&p, &dv1)
		defer tape.destroy(&out_v2)
		testing.expect_value(t, err_v2, nil)
		testing.expect(t, res_v2.migrated && res_v2.from_version == 1 && res_v2.to_version == 2 && res_v2.steps_run == 1)

		custom_extract :: proc(doc: ^tape.Document, data: rawptr) -> (int, bool) {
			_ = doc
			return (^int)(data)^, true
		}
		forced := 1
		model.set_version_extractor(&p, custom_extract, &forced)
		out_c, res_c, err_c := model.migrate_document(&p, &dmiss)
		defer tape.destroy(&out_c)
		testing.expect_value(t, err_c, nil)
		testing.expect(t, res_c.migrated && res_c.from_version == 1 && res_c.to_version == 2)
	}
}

@(test)
strict_version_token_rejections_and_nil_compat :: proc(t: ^testing.T) {
	util.deadline(t)

	p: model.Migration_Plan
	model.migration_plan_init(&p, 2)
	defer model.destroy(&p)

	for bad_text in ([]string{
		`{"version":"v-1"}`,
		`{"version":"v+1"}`,
		`{"version":"v0x10"}`,
		`{"version":"v_1"}`,
		`{"version":"1_0"}`,
		`{"version":"v"}`,
		`{"version":""}`,
		`{"version":-1}`,
		`{"version":1.0}`,
		`{"version":1e2}`,
		`{"version":99999999999999999999999999}`,
	}) {
		doc := built(t, bad_text)
		defer tape.destroy(&doc)
		_, verr := model.extract_document_version(&p, &doc)
		me, ok := verr.(model.Model_Error)
		testing.expectf(t, ok && me.kind == .Missing_Version, "expected Missing_Version for %s, got %v", bad_text, verr)
	}

	_, cerr := model.check_schema_compat(nil, nil)
	testing.expect_value(t, cerr, runtime.Allocator_Error.Invalid_Argument)

	// Reject unsupported `dups = .All` in `migrate_document` and `versioned_load_document`.
	Item :: struct { version: int }
	mi, mie := model.compile(nil, Item)
	defer model.destroy(&mi)
	testing.expect_value(t, mie, nil)
	testing.expect_value(t, model.register_version_model(&p, 2, &mi), nil)
	ok_doc := built(t, `{"version":2}`)
	defer tape.destroy(&ok_doc)
	_, _, dups_err := model.migrate_document(&p, &ok_doc, opts = {dups = .All})
	dme, dok := dups_err.(model.Model_Error)
	testing.expectf(t, dok && dme.kind == .Bad_Option && dme.want.text == "dups", "expected Bad_Option dups, got %v", dups_err)
	vm := model.Versioned_Model(Item){target = &mi, plan = &p}
	out_item: Item
	_, vdups_err := model.versioned_load_document(&vm, &ok_doc, &out_item, migrate_opts = {dups = .All})
	vdme, vdok := vdups_err.(model.Model_Error)
	testing.expectf(t, vdok && vdme.kind == .Bad_Option && vdme.want.text == "dups", "expected Bad_Option dups, got %v", vdups_err)
}

@(test)
migrate_dups_plain_pointer_fallback_partial_zero_format :: proc(t: ^testing.T) {
	util.deadline(t)

	// (a)+(b)+(d) Default policy resolves to .Refuse for JSON-like format and refuses repeated version keys with JSON Pointer.
	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 2)
		defer model.destroy(&p)
		doc := built(t, `{"schema_version":1,"schema_version":2}`)
		defer tape.destroy(&doc)
		_, err := model.extract_document_version(&p, &doc)
		me, ok := err.(model.Model_Error)
		testing.expectf(t, ok && me.kind == .Duplicate_Key && me.pointer == "/schema_version", "got %v", err)

		// Default policy resolves to .Group for a .Group-default format.
		gdoc := built(t, `{"schema_version":1,"schema_version":2}`, &mock.GROUP_FMT)
		defer tape.destroy(&gdoc)
		_, gerr := model.extract_document_version(&p, &gdoc)
		gme, gok := gerr.(model.Model_Error)
		testing.expectf(t, gok && gme.kind == .Missing_Version && gme.pointer == "/schema_version", "got %v", gerr)
	}

	// (c) `.Plain` tokens (YAML/CSV unquoted scalars) are accepted as version values.
	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 2)
		defer model.destroy(&p)
		doc := built(t, `{"schema_version":"v2"}`)
		defer tape.destroy(&doc)
		// Rewrite the value token kind to `.Plain` to emulate YAML/CSV unquoted tokens.
		for &tok in doc.nodes {
			if tok.kind == .String && tok.role == .Value { tok.kind = .Plain }
		}
		v, err := model.extract_document_version(&p, &doc)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, v, 2)
	}

	// (d) Custom field names with `/` are RFC 6901 escaped in `Model_Error.pointer`.
	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 2, version_field = "meta/ver", fallback_field = "")
		defer model.destroy(&p)
		bad := built(t, `{"meta/ver":"bad"}`)
		defer tape.destroy(&bad)
		_, err := model.extract_document_version(&p, &bad)
		me, ok := err.(model.Model_Error)
		testing.expectf(t, ok && me.kind == .Missing_Version && me.pointer == "/meta~1ver", "got %v", err)

		// (e) Explicit `fallback_field = ""` disables fallback to `"version"`.
		only_fb := built(t, `{"version":1}`)
		defer tape.destroy(&only_fb)
		_, ferr := model.extract_document_version(&p, &only_fb)
		fme, fok := ferr.(model.Model_Error)
		testing.expectf(t, fok && fme.kind == .Missing_Version, "fallback should be disabled, got %v", ferr)
	}

	// (e) Partial documents are rejected by `extract_document_version`, `migrate_document`, and `versioned_load_document`.
	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 2)
		defer model.destroy(&p)
		doc := built(t, `{"schema_version":2}`)
		defer tape.destroy(&doc)
		partial := tape.Partial{}
		doc.partial = &partial
		defer doc.partial = nil

		_, e1 := model.extract_document_version(&p, &doc)
		m1, ok1 := e1.(model.Model_Error)
		testing.expectf(t, ok1 && m1.kind == .Unsupported, "extract partial: %v", e1)

		_, _, e2 := model.migrate_document(&p, &doc)
		m2, ok2 := e2.(model.Model_Error)
		testing.expectf(t, ok2 && m2.kind == .Unsupported, "migrate partial: %v", e2)

		Item :: struct { schema_version: int }
		mi, _ := model.compile(nil, Item)
		defer model.destroy(&mi)
		vm := model.Versioned_Model(Item){target = &mi, plan = &p}
		out: Item
		_, e3 := model.versioned_load_document(&vm, &doc, &out)
		m3, ok3 := e3.(model.Model_Error)
		testing.expectf(t, ok3 && m3.kind == .Unsupported, "versioned_load partial: %v", e3)
	}

	// (f) Overlay migration preserves `cur_doc.format`, and targeting version `0` targets 0 rather than `plan.current`.
	{
		p: model.Migration_Plan
		model.migration_plan_init(&p, 2)
		defer model.destroy(&p)
		testing.expect_value(t, model.register_migration(&p, 1, 2, set_version_2), nil)

		d1 := built(t, `{"schema_version":1,"a":"x"}`)
		defer tape.destroy(&d1)
		out, res, err := model.migrate_document(&p, &d1)
		defer tape.destroy(&out)
		testing.expect_value(t, err, nil)
		testing.expect(t, res.migrated && out.format == d1.format)

		d0 := built(t, `{"schema_version":0,"a":"x"}`)
		defer tape.destroy(&d0)
		out0, res0, err0 := model.migrate_document(&p, &d0, target_version = 0)
		defer tape.destroy(&out0)
		testing.expect_value(t, err0, nil)
		testing.expect(t, !res0.migrated && res0.from_version == 0 && res0.to_version == 0)
	}
}
