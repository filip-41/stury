package yaml_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:host"
import "stury:lib/core/tape"
import "stury:testkit"
import "stury:lib/base/spell"
import "stury:formats/yaml"

@(test)
concatenated_streams_validate_next_and_scan :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	text := transmute([]u8)string("a: 1\n---\n- b\n...\n# end\n---\na: 3\n")
	r := yaml.records_open(text, .Concatenated)
	defer tape.destroy(&r)
	recs: [8]tape.Record
	docs: [8]tape.Document
	n := yaml.records_next(&r, recs[:])
	testing.expect_value(t, r.err, nil)
	testing.expect_value(t, n, 3)
	testing.expect(t, recs[0].err == nil && recs[1].err == nil && recs[2].err == nil)

	rv := yaml.records_open(text, .Concatenated)
	defer tape.destroy(&rv)
	testing.expect_value(t, yaml.records_validate(&rv, recs[:]), 0)
	testing.expect_value(t, rv.err, nil)
	testing.expect_value(t, rv.index, 3)

	rs := yaml.records_open(text, .Concatenated)
	defer tape.destroy(&rs)
	d, _ := tape.demand_of({{tape.Name("a")}})
	defer tape.destroy(&d)
	ns := yaml.records_scan(&rs, &d, recs[:], docs[:])
	testing.expect_value(t, rs.err, nil)
	testing.expect_value(t, ns, 3)
	a0, p0, _ := tape.answer({&docs[0], nil}, 0, 0)
	_, p1, _ := tape.answer({&docs[1], nil}, 0, 0)
	a2, p2, _ := tape.answer({&docs[2], nil}, 0, 0)
	testing.expect_value(t, p0, tape.Presence.Found)
	testing.expect_value(t, p1, tape.Presence.Wrong_Kind)
	testing.expect_value(t, p2, tape.Presence.Found)
	v0, ok0 := tape.node_number(&docs[0], a0)
	v2, ok2 := tape.node_number(&docs[2], a2)
	testing.expect(t, ok0 && v0 == spell.Number{1, .Int})
	testing.expect(t, ok2 && v2 == spell.Number{3, .Int})
	for &sd in docs[:ns] {
		tape.destroy(&sd)
	}
}

@(test)
concatenated_streams_skip_bad_documents_and_window_pieces :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Bad record surrounded by valid records under `skip_bad`: recovers across `---` / `...`!
	bad_stream := transmute([]u8)string("a: 1\n---\na: [unclosed\n---\na: 3\n")
	r := yaml.records_open(bad_stream, .Concatenated, .Yaml_1_2)
	r.skip_bad = true
	defer tape.destroy(&r)
	recs: [8]tape.Record
	docs: [8]tape.Document
	da, _ := tape.demand_of({{tape.Name("a")}})
	defer tape.destroy(&da)
	n := yaml.records_scan(&r, &da, recs[:], docs[:])
	defer for &sd in docs[:n] {
		tape.destroy(&sd)
	}
	testing.expect_value(t, r.err, nil)
	testing.expect_value(t, n, 3)
	testing.expect(t, recs[0].err == nil && recs[1].err != nil && recs[2].err == nil)
	n0, p0, _ := tape.answer({&docs[0], nil}, 0, 0)
	n2, p2, _ := tape.answer({&docs[2], nil}, 0, 0)
	v0, ok0 := tape.node_number(&docs[0], n0)
	v2, ok2 := tape.node_number(&docs[2], n2)
	testing.expect(t, p0 == .Found && ok0 && v0 == spell.Number{1, .Int})
	testing.expect(t, p2 == .Found && ok2 && v2 == spell.Number{3, .Int})

	// Quarantine limit & `max_bytes` limit.
	quarantine := make([dynamic]tape.Bad_Record)
	defer delete(quarantine)
	qr := yaml.records_open(bad_stream, .Concatenated, .Yaml_1_2)
	qr.skip_bad = true
	qr.quarantine = &quarantine
	defer tape.destroy(&qr)
	_ = yaml.records_validate(&qr, recs[:])
	testing.expect_value(t, qr.err, nil)
	testing.expect_value(t, len(quarantine), 1)

	mb := yaml.records_open(transmute([]u8)string("a: 1\n---\na: [unclosed\n  more padding bytes\n---\na: 3\n"), .Concatenated, .Yaml_1_2)
	mb.skip_bad = true
	mb.max_bytes = 5
	defer tape.destroy(&mb)
	_ = yaml.records_validate(&mb, recs[:])
	testing.expect(t, mb.err != nil)

	// Pieces windowed concatenated stream (separately allocated windows with `skip_bad` for BUG-1/BUG-5).
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 40 {
		if i > 0 {
			strings.write_string(&b, "---\n")
		}
		if i == 10 {
			strings.write_string(&b, "\xef\xbb\xbfbad: \"\x01\"\n")
		} else {
			fmt.sbprintf(&b, "idx: %d\npayload: \"val-%d\"\n", i, i)
		}
	}
	full := transmute([]u8)strings.to_string(b)
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	step := 37
	end := min(step, len(full))
	p.last = end == len(full)
	win0 := make([]u8, end, context.temp_allocator)
	copy(win0, full[:end])
	rp := yaml.records_open(win0, .Concatenated, .Yaml_1_2, {pieces = &p})
	rp.skip_bad = true
	defer tape.destroy(&rp)
	total := 0
	for {
		chunk: [4]tape.Record
		k := yaml.records_next(&rp, chunk[:])
		total += k
		if k == 0 && (!p.more || p.last) {
			break
		}
		if !p.more && !p.last {
			continue
		}
		if p.last {
			if k == 0 { break }
			continue
		}
		start := int(p.keep)
		next_end := min(end + step, len(full))
		p.from, p.last = p.keep, next_end == len(full)
		end = next_end
		win := make([]u8, end - start, context.temp_allocator)
		copy(win, full[start:end])
		expect_nil(t, tape.records_window(&rp, win))
	}
	expect_nil(t, rp.err)
	testing.expect_value(t, total, 40)
	// BUG-5: BOM-prefixed faulting doc 1 recovers doc 2 under skip_bad.
	bom_r := yaml.records_open(transmute([]u8)string("\xef\xbb\xbfa: [unclosed\n---\nb: 2\n"), .Concatenated)
	bom_r.skip_bad = true
	defer tape.destroy(&bom_r)
	testing.expect_value(t, yaml.records_next(&bom_r, recs[:]), 2)
	testing.expect(t, recs[0].err != nil && recs[1].err == nil)
	// BUG-4: members_open uses caller allocator and maps memory budget error.
	m_r := yaml.records_open(transmute([]u8)string("a: {x: 1}\nb: {y: 2}\n"), .Members, .Yaml_1_2, {budget = {memory = 1}})
	defer tape.destroy(&m_r)
	testing.expect_value(t, yaml.records_next(&m_r, recs[:], context.allocator), 0)
	_, m_ok := m_r.err.(tape.Exceeded)
	testing.expect(t, m_ok)
}

@(test)
elements_and_members_records_at_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("a: 0\nlogs:\n  - id: 1\n    s: x\n  - [1, 2]\n  - 3\n")
	r := yaml.records_open(src, .Elements, .Yaml_1_2, {}, {tape.Name("logs")})
	defer tape.destroy(&r)
	recs: [8]tape.Record
	docs: [8]tape.Document
	d, _ := tape.demand_of({{}})
	defer tape.destroy(&d)
	n := yaml.records_scan(&r, &d, recs[:], docs[:])
	expect_nil(t, r.err)
	testing.expect_value(t, n, 3)
	for &sd in docs[:n] {
		tape.destroy(&sd)
	}

	// Anchors, `%TAG`, and merge keys inside element records!
	merged := transmute([]u8)string("def: &b {x: 1, y: 2}\nl:\n  - <<: *b\n    y: 3\n  - *b\n")
	rm := yaml.records_open(merged, .Elements, .Yaml_Merge, {}, {tape.Name("l")})
	defer tape.destroy(&rm)
	dy, _ := tape.demand_of({{tape.Name("y")}})
	defer tape.destroy(&dy)
	mn := yaml.records_scan(&rm, &dy, recs[:], docs[:])
	expect_nil(t, rm.err)
	testing.expect_value(t, mn, 2)
	yn0, yp0, _ := tape.answer({&docs[0], nil}, 0, 0)
	yn1, yp1, _ := tape.answer({&docs[1], nil}, 0, 0)
	yv0, yok0 := tape.node_number(&docs[0], yn0)
	yv1, yok1 := tape.node_number(&docs[1], yn1)
	testing.expect(t, yp0 == .Found && yok0 && yv0 == spell.Number{3, .Int})
	testing.expect(t, yp1 == .Found && yok1 && yv1 == spell.Number{2, .Int})
	for &sd in docs[:mn] {
		tape.destroy(&sd)
	}

	// Unsupported framings refused cleanly.
	for bad_f in ([]tape.Framing{.Lines, .Seq}) {
		bx := yaml.records_open(src, bad_f)
		defer tape.destroy(&bx)
		testing.expect_value(t, yaml.records_validate(&bx, recs[:]), 0)
		testing.expect_value(t, testkit.code_of(bx.err), "bad option framing")
	}

	// `.Members` / `.Elements` refuse `.Refuse` upfront via `validate_dups` / `path_dups`, and preserve `.First` vs `.Last` across nested duplicate keys.
	dup_mem := transmute([]u8)string("m:\n  first:\n    k: 1\n    k: 2\n")
	rv_ref := yaml.records_open(dup_mem, .Members, .Yaml_1_2, {dups = .Refuse}, {tape.Name("m")})
	defer tape.destroy(&rv_ref)
	testing.expect_value(t, yaml.records_validate(&rv_ref, recs[:]), 0)
	testing.expect_value(t, rv_ref.err, tape.Error(tape.Bad_Option{"dups"}))

	dk, _ := tape.demand_of({{tape.Name("k")}})
	defer tape.destroy(&dk)
	rf_ref := yaml.records_open(dup_mem, .Members, .Yaml_1_2, {dups = .Refuse}, {tape.Name("m")})
	defer tape.destroy(&rf_ref)
	testing.expect_value(t, yaml.records_scan(&rf_ref, &dk, recs[:], docs[:]), 0)
	testing.expect_value(t, rf_ref.err, tape.Error(tape.Bad_Option{"dups"}))

	for tc in ([?]struct{ dups: tape.Duplicates, want: u64 }{{.First, 1}, {.Last, 2}}) {
		rf := yaml.records_open(dup_mem, .Members, .Yaml_1_2, {dups = tc.dups}, {tape.Name("m")})
		defer tape.destroy(&rf)
		nr := yaml.records_scan(&rf, &dk, recs[:], docs[:])
		testing.expect_value(t, nr, 1)
		expect_nil(t, rf.err)
		kn, kp, _ := tape.answer({&docs[0], nil}, 0, 0)
		kv, kok := tape.node_number(&docs[0], kn)
		testing.expect(t, kp == .Found && kok && kv == spell.Number{tc.want, .Int})
		for &sd in docs[:nr] {
			tape.destroy(&sd)
		}
	}
}

@(test)
parallel_concatenated_streams_agree_with_serial :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	if perr := host.pool_init(&pool, 4); perr != nil {
		testing.fail_now(t, "pool_init failed")
	}
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// Build a > 256 KiB multi-document YAML stream exercising directives, block scalars, and `...` markers.
	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, 320 * 1024)
	defer strings.builder_destroy(&sb)
	N_DOCS :: 1600
	for i in 0 ..< N_DOCS {
		if i % 40 == 0 {
			if i > 0 && (i - 1) % 15 != 0 {
				strings.write_string(&sb, "...\n")
			}
			strings.write_string(&sb, "%YAML 1.2\n")
		}
		strings.write_string(&sb, "---\n")
		fmt.sbprintf(&sb, "id: %d\nservice: svc-%d\nstatus: %d\nnote: |\n  line one for doc %d\n  line two with payload\n", i, i % 7, 200 + (i % 5), i)
		if i % 15 == 0 {
			strings.write_string(&sb, "...\n# trailing comment\n")
		}
	}
	src := transmute([]u8)strings.to_string(sb)

	// 1. Validate: parallel vs serial agreement.
	idx, verr := testkit.records_parallel_validate_agree(t, yaml.reads(.Yaml_1_2), yaml.as(.Yaml_1_2), src, .Concatenated, runner, batch_size = 16, label = "yaml")
	expect_nil(t, verr)
	testing.expect_value(t, idx, u64(N_DOCS))

	// 2. Next: batched parallel vs serial agreement on every document.
	testing.expect_value(t, testkit.records_parallel_next_agree(t, yaml.reads(.Yaml_1_2), yaml.as(.Yaml_1_2), src, .Concatenated, runner, 256, "yaml"), N_DOCS)

	// 3. Scan: batched parallel vs serial agreement on every document.
	{
		p_id := []tape.Step{tape.Name("id")}
		demand, derr := tape.demand_of({p_id})
		testing.expect(t, derr == nil)
		defer tape.destroy(&demand)
		rs := yaml.records_open(src, .Concatenated)
		defer tape.destroy(&rs)
		rp := yaml.records_open(src, .Concatenated, .Yaml_1_2, {runner = runner})
		defer tape.destroy(&rp)
		recs_s, recs_p: [256]tape.Record
		docs_s, docs_p: [256]tape.Document
		total := 0
		for {
			ns := yaml.records_scan(&rs, &demand, recs_s[:], docs_s[:])
			np := yaml.records_scan(&rp, &demand, recs_p[:], docs_p[:])
			testing.expect_value(t, np, ns)
			expect_nil(t, rs.err)
			expect_nil(t, rp.err)
			if ns == 0 { break }
			for j in 0 ..< ns {
				ns_node, ps := tape.member(tape.Reader{doc = &docs_s[j]}, tape.ROOT, "id")
				np_node, pp := tape.member(tape.Reader{doc = &docs_p[j]}, tape.ROOT, "id")
				testing.expect_value(t, pp, ps)
				sid_s, ok_s := tape.node_number(&docs_s[j], ns_node)
				sid_p, ok_p := tape.node_number(&docs_p[j], np_node)
				testing.expect_value(t, ok_p, ok_s)
				testing.expect_value(t, sid_p.bits, sid_s.bits)
			}
			total += ns
		}
		testing.expect_value(t, total, N_DOCS)
	}

	// 4. Malformed stream with `---` inside an unclosed quoted string triggers `astray` fallback and agrees with serial.
	{
		bad_sb: strings.Builder
		strings.builder_init_len_cap(&bad_sb, 0, 260 * 1024)
		defer strings.builder_destroy(&bad_sb)
		for i in 0 ..< 1550 {
			strings.write_string(&bad_sb, "---\n")
			if i == 700 {
				strings.write_string(&bad_sb, "broken: \"unclosed quote\n")
			} else {
				fmt.sbprintf(&bad_sb, "id: %d\npayload: \"valid string payload for padding the chunk size beyond threshold\"\n", i)
			}
		}
		bad_src := transmute([]u8)strings.to_string(bad_sb)
		_, bad_err := testkit.records_parallel_validate_agree(t, yaml.reads(.Yaml_1_2), yaml.as(.Yaml_1_2), bad_src, .Concatenated, runner, batch_size = 16, label = "astray")
		testing.expect(t, bad_err != nil)
	}

	// 5. Both `records_validate` and `records_scan` refuse YAML complex collection keys consistently.
	{
		ck_src := transmute([]u8)string("? [a, b]\n: c\n---\n? {x: 1}\n: y\n")
		rv := yaml.records_open(ck_src, .Concatenated)
		defer tape.destroy(&rv)
		recs: [8]tape.Record
		testing.expect_value(t, yaml.records_validate(&rv, recs[:]), 0)
		testing.expect_value(t, testkit.code_of(rv.err), "complex_key")

		rn := yaml.records_open(ck_src, .Concatenated)
		defer tape.destroy(&rn)
		testing.expect_value(t, yaml.records_next(&rn, recs[:]), 0)
		testing.expect_value(t, testkit.code_of(rn.err), "complex_key")

		rs := yaml.records_open(ck_src, .Concatenated)
		defer tape.destroy(&rs)
		dem, _ := tape.demand_of({{tape.Name("a")}})
		defer tape.destroy(&dem)
		docs: [4]tape.Document
		ns := yaml.records_scan(&rs, &dem, recs[:], docs[:])
		for &sd in docs[:ns] { tape.destroy(&sd) }
		testing.expect_value(t, testkit.code_of(rs.err), "complex_key")
	}
}
