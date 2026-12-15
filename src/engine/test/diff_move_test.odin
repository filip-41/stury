package engine_tests

import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
apply_patch_reconcile :: proc(
	t: ^testing.T,
	src: []u8,
	spec: engine.Spec,
	ops: []diff.Patch_Op,
	alloc: mem.Allocator,
	loc := #caller_location,
) -> string {
	doc, berr := engine.build(src, spec, {}, alloc)
	testing.expect_value(t, berr, tape.Error(nil), loc = loc)

	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)

	inp, ov, ost := query.overlay_from_doc(&h, doc, doc_owned = true)
	testing.expect_value(t, ost, query.Status.Ok, loc = loc)
	defer query.release(&h, inp)

	base_root, _ := query.overlay_base_root(inp)
	defer query.release(&h, base_root)

	patched, ps := query.apply_patch(&h, base_root, ops)
	testing.expect_value(t, ps, query.Status.Ok, loc = loc)
	defer query.release(&h, patched)

	cres, cerr := engine.reconcile_edit(&h, ov, patched, spec, {}, alloc)
	testing.expect(t, cerr == nil, loc = loc)
	defer edit.destroy_commit_result(&cres)

	return strings.clone(string(cres.bytes), alloc)
}

@(private = "file")
expect_docs_structurally_equal :: proc(
	t: ^testing.T,
	a_bytes, b_bytes: []u8,
	spec: engine.Spec,
	alloc: mem.Allocator,
	loc := #caller_location,
) {
	da, ea := engine.build(a_bytes, spec, {}, alloc)
	db, eb := engine.build(b_bytes, spec, {}, alloc)
	defer tape.destroy_document(&da)
	defer tape.destroy_document(&db)
	testing.expect(t, ea == nil && eb == nil, loc = loc)

	res, derr := engine.diff_documents(&da, &db, {}, alloc)
	defer engine.destroy_diff_result(&res)
	testing.expect(t, derr == nil && !res.truncated && !res.too_deep, loc = loc)
	testing.expect_value(t, len(res.changes), 0, loc = loc)
}

@(test)
diff_patch_move_relocates_commented_yaml_and_jsonc_intact :: proc(t: ^testing.T) {
	testkit.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
	alloc := mem.tracking_allocator(&track)

	// 1. Commented YAML object subtree move (`/old_service` -> `/new_service`).
	{
		yaml_a := transmute([]u8)string(
			"# keep header\n" +
			"old_service:\n" +
			"  # inner service comment\n" +
			"  port: 8080\n" +
			"  tls: true # inline comment\n" +
			"other: 1\n",
		)
		yaml_b := transmute([]u8)string(
			"other: 1\n" +
			"new_service:\n" +
			"  port: 8080\n" +
			"  tls: true\n",
		)

		da, ea := engine.build(yaml_a, yaml.Spec.Yaml_1_2, {}, alloc)
		db, eb := engine.build(yaml_b, yaml.Spec.Yaml_1_2, {}, alloc)
		defer tape.destroy_document(&da)
		defer tape.destroy_document(&db)
		testing.expect(t, ea == nil && eb == nil)

		patch, perr := engine.diff_to_patch(&da, &db, {seed = 0x1234}, alloc)
		defer engine.destroy_diff_patch(&patch)
		testing.expect(t, perr == nil && !patch.truncated)
		testing.expect_value(t, len(patch.ops), 1)
		if len(patch.ops) == 1 {
			testing.expect_value(t, patch.ops[0].op, diff.Patch_Op_Kind.Move)
			testing.expect_value(t, patch.ops[0].from, "/old_service")
			testing.expect_value(t, patch.ops[0].path, "/new_service")
		}

		edited := apply_patch_reconcile(t, yaml_a, yaml.Spec.Yaml_1_2, patch.ops, alloc)
		defer delete(edited, alloc)
		testing.expect(t, strings.contains(edited, "# keep header"), edited)
		testing.expect(t, strings.contains(edited, "# inner service comment"), edited)
		testing.expect(t, strings.contains(edited, "# inline comment"), edited)
		testing.expect(t, strings.contains(edited, "new_service:"), edited)
		expect_docs_structurally_equal(t, transmute([]u8)edited, yaml_b, yaml.Spec.Yaml_1_2, alloc)
	}

	// 2. Commented YAML array item reorder (`/items/2` -> `/items/0`).
	{
		yaml_a := transmute([]u8)string(
			"items:\n" +
			"  - name: alpha # first comment\n" +
			"    port: 1\n" +
			"  - name: beta # second comment\n" +
			"    port: 2\n" +
			"  - name: gamma # third comment\n" +
			"    port: 3\n",
		)
		yaml_b := transmute([]u8)string(
			"items:\n" +
			"  - name: gamma\n" +
			"    port: 3\n" +
			"  - name: alpha\n" +
			"    port: 1\n" +
			"  - name: beta\n" +
			"    port: 2\n",
		)

		da, ea := engine.build(yaml_a, yaml.Spec.Yaml_1_2, {}, alloc)
		db, eb := engine.build(yaml_b, yaml.Spec.Yaml_1_2, {}, alloc)
		defer tape.destroy_document(&da)
		defer tape.destroy_document(&db)
		testing.expect(t, ea == nil && eb == nil)

		patch, perr := engine.diff_to_patch(&da, &db, {}, alloc)
		defer engine.destroy_diff_patch(&patch)
		testing.expect(t, perr == nil && !patch.truncated)
		testing.expect_value(t, len(patch.ops), 1)
		if len(patch.ops) == 1 {
			testing.expect_value(t, patch.ops[0].op, diff.Patch_Op_Kind.Move)
			testing.expect_value(t, patch.ops[0].from, "/items/2")
			testing.expect_value(t, patch.ops[0].path, "/items/0")
		}

		edited := apply_patch_reconcile(t, yaml_a, yaml.Spec.Yaml_1_2, patch.ops, alloc)
		defer delete(edited, alloc)
		testing.expect(t, strings.contains(edited, "# first comment"), edited)
		testing.expect(t, strings.contains(edited, "# second comment"), edited)
		testing.expect(t, strings.contains(edited, "# third comment"), edited)
		expect_docs_structurally_equal(t, transmute([]u8)edited, yaml_b, yaml.Spec.Yaml_1_2, alloc)
	}

	// 3. Commented JSONC object move + array move applied via overlay reconciliation.
	{
		jsonc_a := transmute([]u8)string(
			"{\n" +
			"  \"legacy\": {\n" +
			"    // nested jsonc comment\n" +
			"    \"host\": \"localhost\",\n" +
			"    \"port\": 5432 // trailing inline\n" +
			"  },\n" +
			"  \"items\": [\n" +
			"    /* first */ {\"id\": 1},\n" +
			"    /* second */ {\"id\": 2},\n" +
			"    /* third */ {\"id\": 3}\n" +
			"  ]\n" +
			"}\n",
		)
		jsonc_b := transmute([]u8)string(
			"{\n" +
			"  \"primary\": {\"host\": \"localhost\", \"port\": 5432},\n" +
			"  \"items\": [{\"id\": 3}, {\"id\": 1}, {\"id\": 2}]\n" +
			"}\n",
		)

		da, ea := engine.build(jsonc_a, json.Spec.Jsonc, {}, alloc)
		db, eb := engine.build(jsonc_b, json.Spec.Jsonc, {}, alloc)
		defer tape.destroy_document(&da)
		defer tape.destroy_document(&db)
		testing.expect(t, ea == nil && eb == nil)

		patch, perr := engine.diff_to_patch(&da, &db, {}, alloc)
		defer engine.destroy_diff_patch(&patch)
		testing.expect(t, perr == nil && !patch.truncated)
		move_count := 0
		for po in patch.ops {
			if po.op == .Move {
				move_count += 1
			}
		}
		testing.expect_value(t, move_count, 2)

		edited := apply_patch_reconcile(t, jsonc_a, json.Spec.Jsonc, patch.ops, alloc)
		defer delete(edited, alloc)
		testing.expect(t, strings.contains(edited, "// nested jsonc comment"), edited)
		testing.expect(t, strings.contains(edited, "// trailing inline"), edited)
		testing.expect(t, strings.contains(edited, "/* first */"), edited)
		testing.expect(t, strings.contains(edited, "/* second */"), edited)
		testing.expect(t, strings.contains(edited, "/* third */"), edited)
		expect_docs_structurally_equal(t, transmute([]u8)edited, jsonc_b, json.Spec.Jsonc, alloc)
	}
}

@(test)
diff_patch_multi_move_path_order_and_high_fanout_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
	}
	alloc := mem.tracking_allocator(&track)

	verify_roundtrip := proc(t: ^testing.T, src_a, src_b: []u8, alloc: mem.Allocator, seed: u64 = 0, loc := #caller_location) -> []diff.Patch_Op_Kind {
		da, ea := engine.build(src_a, json.Spec.Json, {}, alloc)
		db, eb := engine.build(src_b, json.Spec.Json, {}, alloc)
		testing.expect(t, ea == nil && eb == nil, loc = loc)

		patch, perr := engine.diff_to_patch(&da, &db, {seed = seed}, alloc)
		testing.expect(t, perr == nil && !patch.truncated && !patch.too_deep, loc = loc)

		kinds := make([]diff.Patch_Op_Kind, len(patch.ops), alloc)
		for po, i in patch.ops {
			kinds[i] = po.op
		}

		h: query.Heap
		query.heap_init(&h, alloc)
		defer query.heap_destroy(&h)

		va, sa := query.document_value(&h, da, owned = false)
		testing.expect_value(t, sa, query.Status.Ok, loc = loc)
		patched, ps := query.apply_patch(&h, va, patch.ops)
		testing.expect_value(t, ps, query.Status.Ok, loc = loc)

		// Destroy `patch` and `db` before checking against a fresh parse of `src_b`.
		engine.destroy_diff_patch(&patch)
		tape.destroy_document(&db)

		db_fresh, ef := engine.build(src_b, json.Spec.Json, {}, alloc)
		testing.expect_value(t, ef, tape.Error(nil), loc = loc)
		vb_fresh, sb := query.document_value(&h, db_fresh, owned = false)
		testing.expect_value(t, sb, query.Status.Ok, loc = loc)

		eq, eqs := query.equal(&h, patched, vb_fresh)
		testing.expect(t, eqs == .Ok && eq, loc = loc)

		query.release(&h, vb_fresh)
		tape.destroy_document(&db_fresh)
		query.release(&h, patched)
		query.release(&h, va)
		tape.destroy_document(&da)
		return kinds
	}

	// 1. Multi-move, add, remove, replace across objects and nested arrays + regression counterexamples.
	{
		a := transmute([]u8)string(`{"m1":{"k":[10,20,30]},"m2":{"z":99},"drop":true,"arr":[{"id":1},{"id":2},{"id":3},{"id":4}],"src":[{"x":1},{"x":2}],"dst":[]}`)
		b := transmute([]u8)string(`{"moved2":{"z":99},"add":"new","arr":[{"id":4},{"id":2},{"id":5},{"id":1}],"dst":[{"x":2},{"x":1}],"src":[],"moved1":{"k":[30,10,20]}}`)
		kinds := verify_roundtrip(t, a, b, alloc)
		defer delete(kinds, alloc)
		has_move := false
		for k in kinds {
			if k == .Move {
				has_move = true
				break
			}
		}
		testing.expect(t, has_move)

		// Ancestor-array index-shift & nested-replace counterexamples.
		k1 := verify_roundtrip(t, transmute([]u8)string(`{"arr":[{"a":1,"sub":{"k":1}}]}`), transmute([]u8)string(`{"arr":[{"k":1},{"a":1}]}`), alloc)
		delete(k1, alloc)
		k2 := verify_roundtrip(t, transmute([]u8)string(`{"arr":[{"k":1},{"x":2},{"y":3}]}`), transmute([]u8)string(`{"arr":[{"x":2},{"w":0},{"y":3,"sub":{"k":1}}]}`), alloc)
		delete(k2, alloc)
		k3_nested := verify_roundtrip(t, transmute([]u8)string(`{"arr":[{"x":1},{"z":3},{"x":2}]}`), transmute([]u8)string(`{"arr":[{"z":3},{"x":99}],"moved":{"x":1}}`), alloc)
		delete(k3_nested, alloc)

		// 65-element ping-pong counterexample: `[0 (x30), "U1", "U2".."U35"]` -> `["U1", 0 (x30), "U2".."U35"]`.
		defer free_all(context.temp_allocator)
		sb_a := strings.builder_make(context.temp_allocator)
		sb_b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&sb_a, '[')
		strings.write_string(&sb_b, `["U1"`)
		for i in 0 ..< 30 {
			if i > 0 { strings.write_byte(&sb_a, ',') }
			strings.write_byte(&sb_a, '0')
			strings.write_string(&sb_b, ",0")
		}
		strings.write_string(&sb_a, `,"U1"`)
		for u in 2 ..= 35 {
			fmt.sbprintf(&sb_a, `,"U%d"`, u)
			fmt.sbprintf(&sb_b, `,"U%d"`, u)
		}
		strings.write_byte(&sb_a, ']')
		strings.write_byte(&sb_b, ']')
		k3 := verify_roundtrip(t, transmute([]u8)strings.to_string(sb_a), transmute([]u8)strings.to_string(sb_b), alloc)
		delete(k3, alloc)
	}

	// 2. Randomized multi-permutation/insert/delete/modify array + object roundtrips (80 rounds).
	{
		state := rand.create(0x4152_524D_4F56_45)
		rng := rand.default_random_generator(&state)
		for round in 0 ..< 80 {
			defer free_all(context.temp_allocator)
			sa := strings.builder_make(context.temp_allocator)
			sb := strings.builder_make(context.temp_allocator)

			n_a := 10 + rand.int_max(30, rng)
			vals_a := make([]int, n_a, context.temp_allocator)
			for i in 0 ..< n_a {
				vals_a[i] = rand.int_max(12, rng)
			}
			vals_b := make([dynamic]int, 0, n_a + 10, context.temp_allocator)
			for v in vals_a {
				if rand.int_max(5, rng) != 0 {
					append(&vals_b, v)
				}
			}
			for _ in 0 ..< rand.int_max(8, rng) {
				append(&vals_b, rand.int_max(16, rng))
			}
			rand.shuffle(vals_b[:], rng)

			fmt.sbprintf(&sa, `{{"arr":[`)
			for v, i in vals_a {
				if i > 0 { strings.write_byte(&sa, ',') }
				fmt.sbprintf(&sa, `{{"id":{},"v":{}}}`, v, v * 10)
			}
			fmt.sbprintf(&sa, `],"old_a":{{"p":1}},"old_b":{{"p":2}}}}`)

			fmt.sbprintf(&sb, `{{"arr":[`)
			for v, i in vals_b {
				if i > 0 { strings.write_byte(&sb, ',') }
				fmt.sbprintf(&sb, `{{"id":{},"v":{}}}`, v, v * 10 + (1 if rand.int_max(6, rng) == 0 else 0))
			}
			fmt.sbprintf(&sb, `],"new_b":{{"p":2}},"new_a":{{"p":1}}}}`)

			kinds := verify_roundtrip(t, transmute([]u8)strings.to_string(sa), transmute([]u8)strings.to_string(sb), alloc, seed = u64(round + 1))
			delete(kinds, alloc)
		}
	}

	// 3. High-fanout (> 2,500 elements) array diff + patch roundtrip with insertions, deletions, reorders, and modifications.
	{
		N :: 2800
		defer free_all(context.temp_allocator)
		sa := strings.builder_make(context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)

		strings.write_string(&sa, "[")
		for i in 0 ..< N {
			if i > 0 { strings.write_byte(&sa, ',') }
			fmt.sbprintf(&sa, `{{"id":{},"val":{}}}`, i, i * 2)
		}
		strings.write_string(&sa, "]")

		// Move tail chunk [2400..2800) to front, delete every 50th, modify every 45th, insert 120 new elements.
		strings.write_string(&sb, "[")
		wrote := 0
		emit_item :: proc(sb: ^strings.Builder, wrote: ^int, id, val: int) {
			if wrote^ > 0 { strings.write_byte(sb, ',') }
			fmt.sbprintf(sb, `{{"id":{},"val":{}}}`, id, val)
			wrote^ += 1
		}
		for i in 2400 ..< N {
			if i % 50 == 0 { continue }
			emit_item(&sb, &wrote, i, i * 2)
		}
		for i in 0 ..< 120 {
			emit_item(&sb, &wrote, 90_000 + i, i)
		}
		for i in 0 ..< 2400 {
			if i % 50 == 0 { continue }
			val := i * 2 + (1 if i % 45 == 0 else 0)
			emit_item(&sb, &wrote, i, val)
		}
		strings.write_string(&sb, "]")

		kinds := verify_roundtrip(t, transmute([]u8)strings.to_string(sa), transmute([]u8)strings.to_string(sb), alloc, seed = 0xBEEF)
		defer delete(kinds, alloc)
		moves, adds, removes, replaces := 0, 0, 0, 0
		for k in kinds {
			switch k {
			case .Move:    moves += 1
			case .Add:     adds += 1
			case .Remove:  removes += 1
			case .Replace: replaces += 1
			case .Copy, .Test:
			}
		}
		// Must produce granular ops rather than collapsing into a coarse root `.Replace`.
		testing.expect(t, len(kinds) > 100 && moves > 100 && adds > 50 && removes > 20 && replaces >= 40)
	}
}
