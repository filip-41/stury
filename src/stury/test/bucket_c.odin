package stury_tests

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:engine"
import "stury:formats/html"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/rules"
import "stury:stury"
import "stury:testkit"
import "stury:formats/yaml"

@(test)
edit_rename_member_and_reconcile_document :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `rename_member` via `stury.ensure_root` + `stury.rename_member` + `stury.commit`.
	doc, berr := stury.build(transmute([]u8)string(`{"old_key": 10, "keep": "ok"}`), json.Spec.Json)
	testing.expect_value(t, berr, stury.Error(nil))
	defer stury.destroy(&doc)

	ov: stury.Overlay
	testing.expect_value(t, stury.edit_init(&ov, &doc), stury.Edit_Error(nil))
	defer stury.destroy(&ov)

	root, rerr := stury.ensure_root(&ov)
	testing.expect_value(t, rerr, stury.Edit_Error(nil))
	testing.expect_value(t, stury.rename_member(&ov, root, "old_key", "new_key"), stury.Edit_Error(nil))

	cres, cerr := stury.commit(&ov)
	testing.expect_value(t, cerr, stury.Edit_Error(nil))
	defer stury.destroy(&cres)
	got := string(cres.bytes)
	testing.expectf(t, strings.contains(got, `"new_key": 10`) && !strings.contains(got, `"old_key"`), "renamed output: %q", got)

	// `reconcile_edit_document` reconciles a mutated `query.Value` back onto an overlay and returns the new `Document`.
	ov2: stury.Overlay
	testing.expect_value(t, stury.edit_init(&ov2, &doc), stury.Edit_Error(nil))
	defer stury.destroy(&ov2)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	desired, ds := query.make_object(&h, 2)
	testing.expect_value(t, ds, query.Status.Ok)
	defer query.release(&h, desired)
	testing.expect_value(t, query.object_put(&h, &desired, query.text_borrowed("old_key"), query.int_value(99)), query.Status.Ok)
	testing.expect_value(t, query.object_put(&h, &desired, query.text_borrowed("keep"), query.text_borrowed("updated")), query.Status.Ok)

	new_doc, rec_res, rec_err := stury.reconcile_edit_document(&h, &ov2, desired)
	testing.expect_value(t, rec_err, stury.Edit_Error(nil))
	defer stury.destroy(&new_doc)
	defer stury.destroy(&rec_res)

	node, pres := tape.member(tape.Reader{doc = &new_doc}, tape.ROOT, "old_key")
	testing.expect_value(t, pres, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&new_doc, new_doc.nodes[node].lo, new_doc.nodes[node].n)), "99")
	testing.expect(t, strings.contains(string(rec_res.bytes), `"updated"`))
}

@(test)
explain_route_and_compression_detection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Magic-byte compression detection and path suffix stripping.
	gzip_hdr := [?]u8{0x1F, 0x8B, 0x08, 0x00}
	zstd_hdr := [?]u8{0x28, 0xB5, 0x2F, 0xFD}
	zlib_hdr := [?]u8{0x78, 0x9C, 0x03, 0x00}
	testing.expect_value(t, stury.detect_compression(gzip_hdr[:]), stury.Compression_Kind.Gzip)
	testing.expect_value(t, stury.detect_compression(zstd_hdr[:]), stury.Compression_Kind.Zstd)
	testing.expect_value(t, stury.detect_compression(zlib_hdr[:]), stury.Compression_Kind.Zlib)
	testing.expect_value(t, stury.detect_compression(transmute([]u8)string(`{"a":1}`)), stury.Compression_Kind.None)

	stripped, comp := stury.strip_compression_suffix("events.ndjson.zst")
	testing.expect_value(t, stripped, "events.ndjson")
	testing.expect_value(t, comp, stury.Compression_Kind.Zstd)

	// `decide`, `explain`, `explain_plan`, `route_kind_name`, `route_why_text`, and plan pin round-trip.
	prog, errs := stury.jq_compile(".user.name")
	testing.expect_value(t, len(errs), 0)
	defer stury.destroy(prog)

	testing.expect(t, prog.has_plan)
	plan := jq.analyze(prog.prog, {}, context.allocator)
	defer jq.destroy_plan(&plan)

	dec: stury.Decision = stury.decide(&plan.contract, json.Spec.Json, .Single, stury.Route_Options{input_bytes = 256})
	testing.expect(t, len(stury.route_kind_name(dec.kind)) > 0)
	testing.expect(t, len(stury.route_why_text(dec.primary_why)) > 0)

	plan_text := stury.explain_plan(&plan.contract)
	defer delete(plan_text)
	testing.expectf(t, strings.contains(plan_text, ".user.name"), "explain_plan: %q", plan_text)

	full_text := stury.explain(&plan.contract, &dec)
	defer delete(full_text)
	testing.expectf(t, strings.contains(full_text, "format: JSON") && strings.contains(full_text, "route: "), "explain: %q", full_text)

	pin_json := stury.explain_pin_json(&dec)
	defer delete(pin_json)
	parsed_pin, pok := stury.parse_plan_pin_json(pin_json)
	testing.expect(t, pok)
	defer stury.destroy(&parsed_pin)
	testing.expect(t, stury.compare_plan_pin(parsed_pin, stury.plan_pin_of(&dec)))
}

@(test)
ddl_compile_with_table_meta :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ddl_src := transmute([]u8)string(`
		CREATE TABLE app.orders (
			id INTEGER NOT NULL,
			code VARCHAR(16) NOT NULL,
			customer_id INTEGER NOT NULL,
			total INTEGER NOT NULL,
			discount INTEGER NOT NULL,
			PRIMARY KEY (id),
			UNIQUE (code),
			FOREIGN KEY (customer_id) REFERENCES customers(id),
			CHECK (discount <= total)
		);
	`)
	compiled, meta, err := stury.schema_compile_ddl_with_meta(ddl_src)
	testing.expect_value(t, err.kind, .None)
	testing.expect(t, compiled != nil)
	defer stury.destroy(compiled)
	defer stury.destroy(&meta)

	testing.expect_value(t, meta.schema_name, "app")
	testing.expect_value(t, meta.table_name, "orders")
	testing.expect_value(t, len(meta.primary_key), 1)
	if len(meta.primary_key) == 1 {
		testing.expect_value(t, meta.primary_key[0], "id")
	}
	testing.expect_value(t, len(meta.unique_columns), 2) // PRIMARY KEY (id) + UNIQUE (code)
	testing.expect_value(t, len(meta.foreign_keys), 1)
	testing.expect_value(t, meta.uncompiled_checks, 1)

	ok_row := stury.check_schema(
		transmute([]u8)string(`{"id":1,"code":"ORD-1","customer_id":42,"total":100,"discount":10}`),
		json.Spec.Json,
		compiled,
	)
	defer stury.destroy(&ok_row)
	testing.expect(t, ok_row.valid)

	bad_row := stury.check_schema(
		transmute([]u8)string(`{"id":"not-int","code":"ORD-1","customer_id":42,"total":100,"discount":10}`),
		json.Spec.Json,
		compiled,
	)
	defer stury.destroy(&bad_row)
	testing.expect(t, !bad_row.valid)

	// Missing requested table returns error cleanly.
	bad_compiled, bad_meta, bad_err := stury.schema_compile_ddl_with_meta(ddl_src, {table_name = "missing_tbl"})
	testing.expect(t, bad_compiled == nil && bad_err.kind == .No_Table)
	stury.destroy(&bad_meta)
	stury.destroy(&bad_err)
}

@(test)
model_migrations_compat_and_named_schema_validators :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Cfg_V1 :: struct {
		schema_version: int    `stury:"schema_version"`,
		host:           string `stury:"host"`,
	}
	Cfg_V2 :: struct {
		schema_version: int    `stury:"schema_version"`,
		endpoint:       string `stury:"endpoint"`,
		port:           int    `stury:"port"`,
	}

	m1, e1 := stury.model_compile(nil, Cfg_V1)
	testing.expect_value(t, e1, nil)
	defer stury.destroy(&m1)
	m2, e2 := stury.model_compile(nil, Cfg_V2)
	testing.expect_value(t, e2, nil)
	defer stury.destroy(&m2)

	plan: stury.Migration_Plan
	testing.expect_value(t, stury.migration_plan_init(&plan, 2), nil)
	defer stury.destroy(&plan)

	testing.expect_value(t, stury.register_version_model(&plan, 1, &m1), nil)
	testing.expect_value(t, stury.register_version_model(&plan, 2, &m2), nil)

	// Breaking rename (host -> endpoint) fails compatibility verification without a registered migration step.
	incompat_err := stury.verify_migration_plan_compat(&plan)
	testing.expect(t, incompat_err != nil)
	stury.destroy(incompat_err)

	// Direct `check_schema_compat` reports `requires_migration = true`.
	compat, cerr := stury.check_version_compat(&plan, 1, 2)
	testing.expect_value(t, cerr, nil)
	defer stury.destroy(&compat)
	testing.expect(t, !compat.backward_compatible && compat.requires_migration)

	// Also exercise `check_schema_compat` directly on two descriptions.
	sc_direct, sc_err := stury.check_schema_compat(&plan.schemas[0].desc, &plan.schemas[1].desc, 1, 2)
	testing.expect_value(t, sc_err, nil)
	defer stury.destroy(&sc_direct)
	testing.expect(t, sc_direct.requires_migration)

	migrate_v1_to_v2 :: proc(ov: ^stury.Overlay, _: rawptr, _: runtime.Allocator) -> stury.Model_Error {
		root, rerr := stury.ensure_root(ov)
		if rerr != nil {
			return nil
		}
		_ = stury.rename_member(ov, root, "host", "endpoint")
		_, _ = stury.set_path(ov, {tape.Name("port")}, stury.val_int(8080))
		_, _ = stury.set_path(ov, {tape.Name("schema_version")}, stury.val_int(2))
		return nil
	}
	testing.expect_value(t, stury.register_migration(&plan, 1, 2, migrate_v1_to_v2), nil)
	testing.expect_value(t, stury.verify_migration_plan_compat(&plan), nil)

	v1_doc, d1_err := stury.build(transmute([]u8)string(`{"schema_version":1,"host":"api.local"}`), json.Spec.Json)
	testing.expect_value(t, d1_err, stury.Error(nil))
	defer stury.destroy(&v1_doc)

	// `migrate_document` rewrites v1 -> v2 document.
	mig_doc, mres, merr := stury.migrate_document(&plan, &v1_doc)
	testing.expect_value(t, merr, nil)
	defer stury.destroy(&mig_doc)
	testing.expect(t, mres.migrated && mres.from_version == 1 && mres.to_version == 2 && mres.steps_run == 1)

	// `versioned_load_document` migrates and loads into `Cfg_V2`.
	vm := stury.Versioned_Model(Cfg_V2){target = &m2, plan = &plan}
	loaded: Cfg_V2
	vl_res, vl_err := stury.versioned_load_document(&vm, &v1_doc, &loaded)
	testing.expect_value(t, vl_err, nil)
	defer delete(loaded.endpoint)
	testing.expect(t, vl_res.migrated && loaded.schema_version == 2 && loaded.endpoint == "api.local" && loaded.port == 8080)

	// Custom version extractor via `set_version_extractor`.
	custom_extract :: proc(_: ^stury.Document, _: rawptr) -> (int, bool) { return 1, true }
	stury.set_version_extractor(&plan, custom_extract)
	no_ver_doc, nv_err := stury.build(transmute([]u8)string(`{"host":"custom.local"}`), json.Spec.Json)
	testing.expect_value(t, nv_err, stury.Error(nil))
	defer stury.destroy(&no_ver_doc)
	loaded2: Cfg_V2
	_, vl2_err := stury.versioned_load_document(&vm, &no_ver_doc, &loaded2, migrate_opts = {skip_source_validation = true})
	testing.expect_value(t, vl2_err, nil)
	defer delete(loaded2.endpoint)
	testing.expect_value(t, loaded2.endpoint, "custom.local")

	// Named schema validators (`x-stury-validators`): export, extract, register, and validate.
	Account :: struct {
		email: string `stury:"email" model:"validate=is_email"`,
	}
	Account_Plain :: struct {
		email: string `stury:"email"`,
	}

	vr: stury.Validator_Registry
	stury.validator_registry_init(&vr)
	defer stury.destroy(&vr)

	check_email :: proc(val: rules.Value, r: ^stury.Validator_Report, _: rawptr) {
		buf: [128]u8
		s, owned, ok := rules.value_string(val, buf[:], r.allocator)
		defer if owned {
			delete(s, r.allocator)
		}
		if !ok || !strings.contains(s, "@") {
			stury.validator_fail(r, "must contain @")
		}
	}
	testing.expect_value(t, stury.register_named_validator(&vr, "is_email", check_email), nil)

	ma, ma_err := stury.model_compile_with_opts(nil, Account, {validators = &vr})
	testing.expect_value(t, ma_err, nil)
	defer stury.destroy(&ma)

	sv, sv_err := stury.model_validators(&ma)
	testing.expect_value(t, sv_err, nil)
	defer stury.destroy(&sv)
	testing.expect_value(t, len(sv.bindings), 1)
	if len(sv.bindings) == 1 {
		testing.expect_value(t, sv.bindings[0].pointer, "/email")
		testing.expect_value(t, len(sv.bindings[0].validators), 1)
	}

	sdoc, sd_err := stury.schema_document(&ma)
	testing.expect_value(t, sd_err, nil)
	defer stury.destroy(&sdoc)

	sv2, sv2_err := stury.extract_schema_validators(&sdoc)
	testing.expect_value(t, sv2_err, nil)
	defer stury.destroy(&sv2)
	testing.expect_value(t, len(sv2.bindings), 1)

	// Register extracted validators onto a plain struct registry.
	reg: stury.Model_Registry
	defer stury.destroy(&reg)
	testing.expect_value(t, stury.register_schema_validators(&reg, Account_Plain, &sdoc), nil)
	mp, mp_err := stury.model_compile_with_opts(&reg, Account_Plain, {validators = &vr})
	testing.expect_value(t, mp_err, nil)
	defer stury.destroy(&mp)

	good_acc, ga_err := stury.build(transmute([]u8)string(`{"email":"ada@example.test"}`), json.Spec.Json)
	bad_acc, ba_err := stury.build(transmute([]u8)string(`{"email":"not-an-email"}`), json.Spec.Json)
	testing.expect(t, ga_err == nil && ba_err == nil)
	defer stury.destroy(&good_acc)
	defer stury.destroy(&bad_acc)

	testing.expect_value(t, stury.validate_schema_validators(&good_acc, &sv2, &vr), nil)
	bad_val_err := stury.validate_schema_validators(&bad_acc, &sv2, &vr)
	testing.expect(t, bad_val_err != nil)
	stury.destroy(bad_val_err)

	acc_out: Account_Plain
	testing.expect_value(t, stury.model_load_document(&mp, &good_acc, &acc_out), nil)
	delete(acc_out.email)
	bad_load_err := stury.model_load_document(&mp, &bad_acc, &acc_out)
	testing.expect(t, bad_load_err != nil)
	stury.destroy(bad_load_err)
}

@(test)
rfc6902_patch_and_rfc7396_merge_patch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. RFC 6902 JSON Patch over bytes (including cross-format YAML -> YAML).
	src := transmute([]u8)string(`{"a":1,"b":[10,20],"old":"bye"}`)
	patch := transmute([]u8)string(`[
		{"op":"test","path":"/a","value":1},
		{"op":"replace","path":"/a","value":42},
		{"op":"add","path":"/b/-","value":30},
		{"op":"move","from":"/old","path":"/moved"}
	]`)
	out, err := stury.patch_apply(src, json.Spec.Json, patch)
	testing.expect_value(t, err, nil)
	defer delete(out)
	testing.expect_value(t, string(out), `{"a":42,"b":[10,20,30],"moved":"bye"}`)

	// Cross-format: apply JSON Patch to YAML document, write back as JSON.
	yml_src := transmute([]u8)string("name: ada\nrole: dev\n")
	yml_patch := transmute([]u8)string(`[{"op":"replace","path":"/role","value":"lead"}]`)
	yml_out, yml_err := stury.patch_apply(yml_src, yaml.Spec.Yaml_1_2, yml_patch, to = json.Spec.Json)
	testing.expect_value(t, yml_err, nil)
	defer delete(yml_out)
	testing.expect_value(t, string(yml_out), `{"name":"ada","role":"lead"}`)

	// Failing `test` op returns `Patch_Fault`.
	bad_patch := transmute([]u8)string(`[{"op":"test","path":"/a","value":999}]`)
	_, fail_err := stury.patch_apply(src, json.Spec.Json, bad_patch)
	fault, is_fault := fail_err.(stury.Patch_Fault)
	testing.expect(t, is_fault && fault.kind == .Raised)

	// `diff_to_patch` -> `patch_apply(&doc_a, p.ops)` round-trip.
	doc_a, ea := stury.build(transmute([]u8)string(`{"x":1,"y":[1,2]}`), json.Spec.Json)
	doc_b, eb := stury.build(transmute([]u8)string(`{"x":2,"y":[1,3],"z":true}`), json.Spec.Json)
	testing.expect(t, ea == nil && eb == nil)
	defer stury.destroy(&doc_a)
	defer stury.destroy(&doc_b)

	dp, dperr := stury.diff_to_patch(&doc_a, &doc_b)
	testing.expect_value(t, dperr, nil)
	defer stury.destroy(&dp)
	replayed, rerr := stury.patch_apply(&doc_a, dp.ops)
	testing.expect_value(t, rerr, nil)
	defer delete(replayed)
	testing.expect_value(t, string(replayed), `{"x":2,"y":[1,3],"z":true}`)

	// 2. RFC 7396 Merge Patch apply + diff round-trip.
	mp_a := transmute([]u8)string(`{"title":"old","author":{"first":"Ada","last":"Lovelace"},"drop":1}`)
	mp_patch := transmute([]u8)string(`{"title":"new","author":{"last":null},"drop":null,"tags":["math"]}`)
	mp_out, mp_err := stury.merge_patch_apply(mp_a, json.Spec.Json, mp_patch)
	testing.expect_value(t, mp_err, nil)
	defer delete(mp_out)
	testing.expect_value(t, string(mp_out), `{"title":"new","author":{"first":"Ada"},"tags":["math"]}`)

	diff_bytes, md_err := stury.merge_patch_diff(mp_a, json.Spec.Json, mp_out)
	testing.expect_value(t, md_err, nil)
	defer delete(diff_bytes)

	re_merged, rm_err := stury.merge_patch_apply(mp_a, json.Spec.Json, diff_bytes)
	testing.expect_value(t, rm_err, nil)
	defer delete(re_merged)
	testing.expect_value(t, string(re_merged), string(mp_out))

	// Merge patch diff refuses setting a member to `null` (RFC 7396 cannot distinguish deletion vs null).
	_, null_err := stury.merge_patch_diff(transmute([]u8)string(`{"a":1}`), json.Spec.Json, transmute([]u8)string(`{"a":null}`))
	nfault, is_nf := null_err.(stury.Patch_Fault)
	testing.expect(t, is_nf && nfault.kind == .Range)
}

@(test)
jq_run_cancellation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Pre-set cancel flag aborts immediately (both infinite stream and simple projection).
	inf_prog, e1 := stury.jq_compile(`try (repeat(.)) catch "caught"`)
	testing.expect_value(t, len(e1), 0)
	defer stury.destroy(inf_prog)

	proj_prog, e2 := stury.jq_compile(`.a`)
	testing.expect_value(t, len(e2), 0)
	defer stury.destroy(proj_prog)

	noop_emit :: proc(_: rawptr, _: []u8) -> bool { return true }

	preset: u32 = 1
	r1 := stury.jq_run(inf_prog, transmute([]u8)string(`1`), json.Spec.Json, noop_emit, nil, {cancel = &preset})
	defer stury.destroy(&r1)
	testing.expect(t, r1.err == .Stopped && r1.cancelled && r1.emitted == 0)

	r2 := stury.jq_run(proj_prog, transmute([]u8)string(`{"a":7}`), json.Spec.Json, noop_emit, nil, {cancel = &preset})
	defer stury.destroy(&r2)
	testing.expect(t, r2.err == .Stopped && r2.cancelled && r2.emitted == 0)

	// 2. Flipping cancel flag mid-run aborts uncatchably inside `try ... catch` (sink keeps returning true).
	Mid_Cancel :: struct {
		flag:  u32,
		count: int,
	}
	mid := Mid_Cancel{}
	flip_emit :: proc(ctx: rawptr, _: []u8) -> bool {
		mc := (^Mid_Cancel)(ctx)
		mc.count += 1
		if mc.count >= 3 {
			intrinsics.atomic_store_explicit(&mc.flag, 1, .Relaxed)
		}
		return true
	}
	r3 := stury.jq_run(inf_prog, transmute([]u8)string(`1`), json.Spec.Json, flip_emit, &mid, {cancel = &mid.flag})
	defer stury.destroy(&r3)
	testing.expect(t, r3.err == .Stopped && r3.cancelled && mid.count >= 3)

	// 3. Unset cancel flag (0) runs to completion normally.
	unset: u32 = 0
	seen := 0
	count_emit :: proc(ctx: rawptr, _: []u8) -> bool {
		(^int)(ctx)^ += 1
		return true
	}
	r4 := stury.jq_run(proj_prog, transmute([]u8)string(`{"a":7}`), json.Spec.Json, count_emit, &seen, {cancel = &unset})
	defer stury.destroy(&r4)
	testing.expect(t, r4.err == .None && !r4.cancelled && seen == 1 && r4.emitted == 1)
}

@(test)
native_multi_source_joins_and_hash_joins :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `jq_compile_with_joins` (`hash_join`, `left_join`, `semi_join`, `anti_join`).
	jprog, jerrs := stury.jq_compile_with_joins(`hash_join([{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}]; .uid; .id) | map({order: .[0].oid, user: .[1].name})`)
	testing.expect_value(t, len(jerrs), 0)
	defer stury.destroy(jprog)

	Capture :: struct {
		out: [dynamic]string,
	}
	cap := Capture{}
	defer {
		for s in cap.out {
			delete(s)
		}
		delete(cap.out)
	}
	cap_emit :: proc(ctx: rawptr, bytes: []u8) -> bool {
		c := (^Capture)(ctx)
		append(&c.out, strings.clone(string(bytes)))
		return true
	}
	orders := transmute([]u8)string(`[{"oid":10,"uid":1},{"oid":11,"uid":99},{"oid":12,"uid":2}]`)
	jres := stury.jq_run(jprog, orders, json.Spec.Json, cap_emit, &cap)
	defer stury.destroy(&jres)
	testing.expect_value(t, jres.err, stury.Query_Error.None)
	testing.expect_value(t, len(cap.out), 1)
	if len(cap.out) == 1 {
		testing.expect_value(t, cap.out[0], `[{"order":10,"user":"Ada"},{"order":12,"user":"Bob"}]`)
	}

	// 2. `load_aux_sources` + `aux_binding_for` + `aux_binding_hash_index` + `jq_join_hash_eval` + `hash_join_fields`.
	users_csv := transmute([]u8)string("id,name\n1,Ada\n2,Bob\n")
	aux_sources := [?]stury.Aux_Source{{name = "users", src = users_csv, spec = dsv.Spec.Csv, index_by_key = "id"}}

	aux_set, lres := stury.load_aux_sources(nil, aux_sources[:])
	testing.expect_value(t, lres.err, engine.Exec_Error.None)
	defer stury.destroy(&aux_set)

	binding, found := stury.aux_binding_for(&aux_set, "users")
	testing.expect(t, found && binding != nil)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	ridx, is := stury.aux_binding_hash_index(binding, &h)
	testing.expect_value(t, is, query.Status.Ok)
	defer stury.destroy(&ridx)

	lk_prog, lke := stury.jq_compile(`.uid`)
	testing.expect_value(t, len(lke), 0)
	defer stury.destroy(lk_prog)

	ldoc, lerr := stury.build(transmute([]u8)string(`[{"oid":10,"uid":"1"},{"oid":11,"uid":"2"}]`), json.Spec.Json)
	testing.expect_value(t, lerr, stury.Error(nil))
	defer stury.destroy(&ldoc)
	lval, lvs := query.document_value(&h, ldoc, owned = false)
	testing.expect_value(t, lvs, query.Status.Ok)
	defer query.release(&h, lval)

	joined_v, jhs := stury.jq_join_hash_eval(&h, lval, &ridx, lk_prog, .Inner, .Merge_Right)
	testing.expect_value(t, jhs, query.Status.Ok)
	defer query.release(&h, joined_v)
	jbuf: [dynamic]u8
	defer delete(jbuf)
	testing.expect_value(t, query.write_json(&h, &jbuf, joined_v), query.Status.Ok)
	testing.expect(t, strings.contains(string(jbuf[:]), `"name":"Ada"`) && strings.contains(string(jbuf[:]), `"name":"Bob"`))

	// `jq_join_lookup_object` `.First`, `.Last`, and `.Group` modes (deduplicated onto `query.index_by`).
	dup_doc, derr := stury.build(transmute([]u8)string(`[{"k":"a","v":1},{"k":"a","v":2},{"k":"b","v":3}]`), json.Spec.Json)
	testing.expect_value(t, derr, stury.Error(nil))
	defer stury.destroy(&dup_doc)
	dup_v, dvs := query.document_value(&h, dup_doc, owned = false)
	testing.expect_value(t, dvs, query.Status.Ok)
	defer query.release(&h, dup_v)

	kprog, ke := stury.jq_compile(`.k`)
	testing.expect_value(t, len(ke), 0)
	defer stury.destroy(kprog)

	first_obj, fs := stury.jq_join_lookup_object(&h, dup_v, kprog, .First)
	last_obj, ls := stury.jq_join_lookup_object(&h, dup_v, kprog, .Last)
	group_obj, gs := stury.jq_join_lookup_object(&h, dup_v, kprog, .Group)
	testing.expect(t, fs == .Ok && ls == .Ok && gs == .Ok)
	defer query.release(&h, first_obj)
	defer query.release(&h, last_obj)
	defer query.release(&h, group_obj)

	for tc in ([?]struct {
		v:    query.Value,
		want: string,
	}{
		{first_obj, `{"a":{"k":"a","v":1},"b":{"k":"b","v":3}}`},
		{last_obj, `{"a":{"k":"a","v":2},"b":{"k":"b","v":3}}`},
		{group_obj, `{"a":[{"k":"a","v":1},{"k":"a","v":2}],"b":[{"k":"b","v":3}]}`},
	}) {
		clear(&jbuf)
		testing.expect_value(t, query.write_json(&h, &jbuf, tc.v), query.Status.Ok)
		testing.expect_value(t, string(jbuf[:]), tc.want)
	}

	// `hash_join_fields` direct heap helper.
	rval, rvs := stury.aux_binding_to_value(binding, &h)
	testing.expect_value(t, rvs, query.Status.Ok)
	defer query.release(&h, rval)
	rval_plain_doc, rpe := stury.build(users_csv, dsv.Spec.Csv)
	testing.expect_value(t, rpe, stury.Error(nil))
	defer stury.destroy(&rval_plain_doc)
	rval_plain, rpvs := query.document_value(&h, rval_plain_doc, owned = false)
	testing.expect_value(t, rpvs, query.Status.Ok)
	defer query.release(&h, rval_plain)

	hjf, hjfs := stury.hash_join_fields(&h, lval, rval_plain, "uid", "id", .Inner, .Merge_Right)
	testing.expect_value(t, hjfs, query.Status.Ok)
	defer query.release(&h, hjf)
	testing.expect_value(t, query.length_of(&h, hjf), 2)

	// 3. `execute_with_sources` streaming join over NDJSON main input + CSV auxiliary table.
	Join_Ctx :: struct {
		matched: int,
	}
	jctx := Join_Ctx{}
	aux_eval_cb :: proc(ctx: rawptr, aux: ^stury.Aux_Set, doc: ^stury.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		jc := (^Join_Ctx)(ctx)
		b, ok := stury.aux_binding_for(aux, "users")
		if !ok {
			return .Failed
		}
		h_loc: query.Heap
		query.heap_init(&h_loc, context.allocator)
		defer query.heap_destroy(&h_loc)
		idx, ierr := stury.aux_binding_hash_index(b, &h_loc)
		if ierr != .Ok {
			return .Failed
		}
		defer stury.destroy(&idx)
		row, rs := query.document_value(&h_loc, doc^, owned = false)
		if rs != .Ok {
			return .Failed
		}
		defer query.release(&h_loc, row)
		uid, us := query.member(&h_loc, row, "uid")
		if us != .Ok {
			return .Failed
		}
		defer query.release(&h_loc, uid)
		matches, ms := query.hash_index_lookup(&idx, uid)
		if ms != .Ok {
			return .Failed
		}
		if len(matches) > 0 {
			jc.matched += 1
			if !engine.emit_bytes(emit, transmute([]u8)string("hit")) {
				return .Stopped
			}
		}
		return .None
	}
	ndjson_orders := transmute([]u8)string("{\"oid\":1,\"uid\":\"1\"}\n{\"oid\":2,\"uid\":\"9\"}\n{\"oid\":3,\"uid\":\"2\"}\n")
	exec_res, load_res := stury.execute_with_sources(nil, ndjson_orders, json.Spec.Json, .Lines, aux_sources[:], {
		aux_eval = aux_eval_cb,
		aux_ctx  = &jctx,
		exec     = {emit = {fn = noop_emit_join}},
	})
	testing.expect_value(t, load_res.err, engine.Exec_Error.None)
	testing.expect_value(t, exec_res.err, engine.Exec_Error.None)
	testing.expect_value(t, jctx.matched, 2)
	testing.expect_value(t, exec_res.emitted, u64(2))
}

@(private = "file")
noop_emit_join :: proc(_: rawptr, _: []u8) -> bool { return true }

@(test)
html_fragment_parity_all_six_ops :: proc(t: ^testing.T) {
	testkit.deadline(t)

	frag := transmute([]u8)string(`<div><p>hello</p><span>world</span></div>`)

	// 1. `validate`
	testing.expect_value(t, stury.validate(frag, html.Spec.Fragment), stury.Error(nil))

	// 2. `build` (fragment root has `div` directly, unlike full `.Html` which wraps in `html -> body`).
	fdoc, ferr := stury.build(frag, html.Spec.Fragment)
	testing.expect_value(t, ferr, stury.Error(nil))
	defer stury.destroy(&fdoc)
	fjson, _, fwerr := stury.write(&fdoc, json.Spec.Json)
	testing.expect_value(t, fwerr, stury.Write_Error(nil))
	defer delete(fjson)
	testing.expect_value(t, string(fjson), `{"div":{"p":"hello","span":"world"}}`)

	// 3. `find`
	path := [?]tape.Step{tape.Name("div"), tape.Name("p")}
	ans, find_err := stury.find(frag, path[:], html.Spec.Fragment)
	testing.expect_value(t, find_err, stury.Error(nil))
	testing.expect_value(t, ans.outcome, tape.Presence.Found)
	testing.expect_value(t, string(frag[ans.lo:ans.hi]), "hello")

	// 4. `scan`
	paths := [?][]tape.Step{path[:]}
	dem, derr := tape.demand_of(paths[:])
	testing.expect_value(t, derr, nil)
	defer stury.destroy(&dem)
	sdoc, serr := stury.scan(frag, &dem, html.Spec.Fragment)
	testing.expect_value(t, serr, stury.Error(nil))
	defer stury.destroy(&sdoc)
	snode, spres, shas := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
	testing.expect(t, shas && spres == .Found)
	testing.expect_value(t, string(tape.span_bytes(&sdoc, sdoc.nodes[snode].lo, sdoc.nodes[snode].n)), "hello")

	// 5. `unmarshal`
	Frag_Card :: struct {
		p:    string `stury:"p"`,
		span: string `stury:"span"`,
	}
	Frag_Root :: struct {
		div: Frag_Card `stury:"div"`,
	}
	parsed: Frag_Root
	uerr := stury.unmarshal(frag, &parsed, html.Spec.Fragment)
	testing.expect_value(t, uerr, stury.Error(nil))
	defer {
		delete(parsed.div.p)
		delete(parsed.div.span)
	}
	testing.expect_value(t, parsed.div.p, "hello")
	testing.expect_value(t, parsed.div.span, "world")

	// 6. `check_schema`
	sc, sc_err := stury.schema_compile(transmute([]u8)string(`{
		"type": "object",
		"required": ["div"],
		"properties": {
			"div": {
				"type": "object",
				"required": ["p", "span"],
				"properties": {
					"p": {"type": "string"},
					"span": {"type": "string"}
				}
			}
		}
	}`))
	testing.expect_value(t, sc_err.kind, .None)
	defer stury.destroy(sc)

	chk_ok := stury.check_schema(frag, html.Spec.Fragment, sc)
	defer stury.destroy(&chk_ok)
	testing.expect(t, chk_ok.valid)

	chk_bad := stury.check_schema(transmute([]u8)string(`<section><p>nope</p></section>`), html.Spec.Fragment, sc)
	defer stury.destroy(&chk_bad)
	testing.expect(t, !chk_bad.valid)
}
