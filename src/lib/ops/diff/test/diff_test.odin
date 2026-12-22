package diff_test

import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:testkit/util"

// Format-free unit tests for `stury:lib/ops/diff` (zero format-package imports).

@(test)
diff_objects_escapes_and_empty_docs :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Nil and empty documents.
	{
		r0, e0 := diff.diff_documents(nil, nil, {}, alloc)
		testing.expect(t, e0 == nil && len(r0.changes) == 0 && r0.arena == nil)
		diff.destroy_result(&r0)
		diff.destroy_result(nil)
		diff.destroy_patch(nil)

		empty: tape.Document
		one, ok := parse_mock_json(`{"a":1}`)
		defer doc_store_destroy(&one)
		testing.expect(t, ok)

		r_add, e_add := diff.diff_documents(&empty, &one.doc, {}, alloc)
		defer diff.destroy_result(&r_add)
		testing.expect(t, e_add == nil && len(r_add.changes) == 1 && r_add.changes[0].op == .Added)

		r_rem, e_rem := diff.diff_documents(&one.doc, &empty, {}, alloc)
		defer diff.destroy_result(&r_rem)
		testing.expect(t, e_rem == nil && len(r_rem.changes) == 1 && r_rem.changes[0].op == .Removed)
	}

	// Object changes, additions, removals, nested identical subtrees.
	{
		a, oka := parse_mock_json(`{"a":1,"b":2,"c":3,"nested":{"x":[1,2]}}`)
		b, okb := parse_mock_json(`{"b":2,"a":5,"d":4,"nested":{"x":[1,2]}}`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)
		testing.expect(t, oka && okb)

		r, err := diff.diff_documents(&a.doc, &b.doc, {}, alloc)
		defer diff.destroy_result(&r)
		defer free_all(context.temp_allocator)
		testing.expect(t, err == nil && len(r.changes) == 3)
		testing.expect(t, r.changes[0].op == .Changed && format_path(r.changes[0].path) == ".a")
		testing.expect(t, r.changes[1].op == .Removed && format_path(r.changes[1].path) == ".c")
		testing.expect(t, r.changes[2].op == .Added && format_path(r.changes[2].path) == ".d")

		// Identical documents allocate no output arena.
		r_eq, err_eq := diff.diff_documents(&a.doc, &a.doc, {}, alloc)
		defer diff.destroy_result(&r_eq)
		testing.expect(t, err_eq == nil && len(r_eq.changes) == 0 && r_eq.arena == nil)
	}

	// >256-byte escaped object key and escaped string values.
	{
		defer free_all(context.temp_allocator)
		long_key := strings.concatenate({strings.repeat("k", 264, context.temp_allocator), `\n`, "end"}, context.temp_allocator)
		sa := fmt.tprintf(`{{"%s":"hi\nthere","keep":true}}`, long_key)
		sb := fmt.tprintf(`{{"%s":"hi\tthere","keep":true}}`, long_key)
		a, oka := parse_mock_json(sa)
		b, okb := parse_mock_json(sb)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)
		testing.expect(t, oka && okb)

		r, err := diff.diff_documents(&a.doc, &b.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 1 && r.changes[0].op == .Changed)

		p, perr := diff.diff_to_patch(&a.doc, &b.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, perr == nil && len(p.ops) == 1 && p.ops[0].op == .Replace)
	}
}

@(test)
diff_sequence_myers_position_set_and_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// .Sequence, .Set, .Position modes.
	{
		a, _ := parse_mock_json(`[3,1,2]`)
		b, _ := parse_mock_json(`[1,2,3]`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)

		r_seq, _ := diff.diff_documents(&a.doc, &b.doc, {arrays = .Sequence}, alloc)
		defer diff.destroy_result(&r_seq)
		testing.expect_value(t, len(r_seq.changes), 2)

		r_set, _ := diff.diff_documents(&a.doc, &b.doc, {arrays = .Set}, alloc)
		defer diff.destroy_result(&r_set)
		testing.expect_value(t, len(r_set.changes), 0)

		r_pos, _ := diff.diff_documents(&a.doc, &b.doc, {arrays = .Position}, alloc)
		defer diff.destroy_result(&r_pos)
		testing.expect_value(t, len(r_pos.changes), 3)
	}

	// Empty-vs-non-empty fast path at exact `max_edits` and `max_edits + 1`, plus `edit_cap == 1` replacement.
	{
		e0, _ := parse_mock_json(`[]`)
		e3, _ := parse_mock_json(`[1,2,3]`)
		e3b, _ := parse_mock_json(`[1,9,3]`)
		defer doc_store_destroy(&e0)
		defer doc_store_destroy(&e3)
		defer doc_store_destroy(&e3b)

		r1, err1 := diff.diff_documents(&e0.doc, &e3.doc, {max_edits = 3}, alloc)
		defer diff.destroy_result(&r1)
		testing.expect(t, err1 == nil && !r1.truncated && len(r1.changes) == 3)

		r2, err2 := diff.diff_documents(&e3.doc, &e0.doc, {max_edits = 3}, alloc)
		defer diff.destroy_result(&r2)
		testing.expect(t, err2 == nil && !r2.truncated && len(r2.changes) == 3)

		r3, err3 := diff.diff_documents(&e0.doc, &e3.doc, {max_edits = 2}, alloc)
		defer diff.destroy_result(&r3)
		testing.expect(t, err3 == nil && r3.truncated && len(r3.changes) == 1)

		r4, err4 := diff.diff_documents(&e3.doc, &e3b.doc, {max_edits = 1}, alloc)
		defer diff.destroy_result(&r4)
		testing.expect(t, err4 == nil && r4.truncated && len(r4.changes) == 1)
	}

	// Multi-hunk `s.found` boundary (6 total edits: 3 replacements) at `max_edits = 5` vs `6`.
	{
		a, _ := parse_mock_json(`[1,2,3,4,5,6]`)
		b, _ := parse_mock_json(`[9,2,3,8,5,7]`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)

		r5, _ := diff.diff_documents(&a.doc, &b.doc, {max_edits = 5}, alloc)
		defer diff.destroy_result(&r5)
		testing.expect(t, r5.truncated && len(r5.changes) == 1)

		r6, _ := diff.diff_documents(&a.doc, &b.doc, {max_edits = 6}, alloc)
		defer diff.destroy_result(&r6)
		testing.expect(t, !r6.truncated && len(r6.changes) == 3)
	}

	// Randomized Myers LCS minimality check against O(NM) DP oracle.
	lcs_len :: proc(xs, ys: []int) -> int {
		row := make([]int, len(ys) + 1, context.temp_allocator)
		for x in xs {
			diag := 0
			for y, j in ys {
				above := row[j + 1]
				row[j + 1] = diag + 1 if x == y else max(row[j + 1], row[j])
				diag = above
			}
		}
		return row[len(ys)]
	}

	state: rand.Default_Random_State
	rng := util.seeded(t, &state, 0x5d1ff)
	for _ in 0 ..< util.rounds(120) {
		defer free_all(context.temp_allocator)
		xs := make([]int, rand.int_max(20, rng), context.temp_allocator)
		ys := make([]int, rand.int_max(20, rng), context.temp_allocator)
		alpha := 2 + rand.int_max(5, rng)
		for &x in xs {
			x = rand.int_max(alpha, rng)
		}
		for &y in ys {
			y = rand.int_max(alpha, rng)
		}

		a := int_array_doc(xs)
		b := int_array_doc(ys)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)

		res, err := diff.diff_documents(&a.doc, &b.doc, {}, alloc)
		defer diff.destroy_result(&res)
		testing.expect(t, err == nil)
		rem, add := 0, 0
		for c in res.changes {
			switch c.op {
			case .Removed: rem += 1
			case .Added:   add += 1
			case .Changed: rem, add = rem + 1, add + 1
			case .Fact:
			}
		}
		keep := lcs_len(xs, ys)
		testing.expectf(t, rem == len(xs) - keep && add == len(ys) - keep, "rem=%d add=%d want %d %d", rem, add, len(xs) - keep, len(ys) - keep)
	}
}

@(test)
diff_keyed_matching_old_path_and_unused_keys :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	defer free_all(context.temp_allocator)

	// Moved keyed element sets `path` to new index and `old_path` to old index.
	{
		a, _ := parse_mock_json(`[{"id":1,"v":"a"},{"id":2,"v":"b"},{"id":3,"v":"c"}]`)
		b, _ := parse_mock_json(`[{"id":3,"v":"c"},{"id":2,"v":"B"},{"id":4,"v":"d"}]`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)
		rules := []diff.Key_Rule{{member = "id"}}
		r, err := diff.diff_documents(&a.doc, &b.doc, {keys = rules}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 3 && len(r.unused_keys) == 0)
		testing.expect_value(t, format_path(r.changes[0].path), "[1].v")
		testing.expect_value(t, format_path(r.changes[0].old_path), "[1].v")

		// Swap indices 0 and 1 so `old_path != path`.
		a2, _ := parse_mock_json(`[{"id":1,"v":"a"},{"id":2,"v":"b"}]`)
		b2, _ := parse_mock_json(`[{"id":2,"v":"B"},{"id":1,"v":"a"}]`)
		defer doc_store_destroy(&a2)
		defer doc_store_destroy(&b2)
		r2, err2 := diff.diff_documents(&a2.doc, &b2.doc, {keys = rules}, alloc)
		defer diff.destroy_result(&r2)
		testing.expect(t, err2 == nil && len(r2.changes) == 1)
		testing.expect_value(t, format_path(r2.changes[0].path), "[0].v")
		testing.expect_value(t, format_path(r2.changes[0].old_path), "[1].v")
	}

	// `probe_key_side` handles `tape.Name`, `tape.Index` (`tape.element`), and `tape.All` on identical docs.
	{
		doc, _ := parse_mock_json(`{"groups":[{"rows":[{"id":1}]},{"rows":[{"id":2}]}]}`)
		defer doc_store_destroy(&doc)
		r_idx := []diff.Key_Rule{{at = {tape.Name("groups"), tape.Index(1), tape.Name("rows")}, member = "id"}}
		res1, err1 := diff.diff_documents(&doc.doc, &doc.doc, {keys = r_idx}, alloc)
		defer diff.destroy_result(&res1)
		testing.expect(t, err1 == nil && len(res1.unused_keys) == 0)

		r_all := []diff.Key_Rule{{at = {tape.Name("groups"), tape.All{}, tape.Name("rows")}, member = "id"}}
		res2, err2 := diff.diff_documents(&doc.doc, &doc.doc, {keys = r_all}, alloc)
		defer diff.destroy_result(&res2)
		testing.expect(t, err2 == nil && len(res2.unused_keys) == 0)

		r_miss := []diff.Key_Rule{{at = {tape.Name("missing")}, member = "id"}}
		res3, err3 := diff.diff_documents(&doc.doc, &doc.doc, {keys = r_miss}, alloc)
		defer diff.destroy_result(&res3)
		testing.expect(t, err3 == nil && len(res3.unused_keys) == 1 && res3.unused_keys[0] == 0)
	}

	// Early truncation (`max_changes`) or `too_deep` MUST NOT emit false-positive `unused_keys`.
	{
		a, _ := parse_mock_json(`{"a":1,"b":2,"rows":[{"id":1}]}`)
		b, _ := parse_mock_json(`{"a":9,"b":9,"rows":[{"id":1}]}`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)
		rules := []diff.Key_Rule{{at = {tape.Name("rows")}, member = "id"}}

		rt, et := diff.diff_documents(&a.doc, &b.doc, {keys = rules, max_changes = 1}, alloc)
		defer diff.destroy_result(&rt)
		testing.expect(t, et == nil && rt.truncated && len(rt.unused_keys) == 0)

		rd, ed := diff.diff_documents(&a.doc, &b.doc, {keys = rules, max_depth = 1}, alloc)
		defer diff.destroy_result(&rd)
		testing.expect(t, ed == nil && rd.too_deep && len(rd.unused_keys) == 0)
	}

	// Unmatched `member` reported unused on identical and differing arrays.
	{
		a, _ := parse_mock_json(`[{"id":1}]`)
		b_same, _ := parse_mock_json(`[{"id":1}]`)
		b_diff, _ := parse_mock_json(`[{"id":2}]`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b_same)
		defer doc_store_destroy(&b_diff)
		bad_rules := []diff.Key_Rule{{member = "nope"}}
		rs, es := diff.diff_documents(&a.doc, &b_same.doc, {keys = bad_rules}, alloc)
		defer diff.destroy_result(&rs)
		testing.expect(t, es == nil && len(rs.changes) == 0 && len(rs.unused_keys) == 1 && rs.unused_keys[0] == 0)
		rd, ed := diff.diff_documents(&a.doc, &b_diff.doc, {keys = bad_rules}, alloc)
		defer diff.destroy_result(&rd)
		testing.expect(t, ed == nil && len(rd.unused_keys) == 1 && rd.unused_keys[0] == 0)
		rk, ek := diff.diff_documents(&a.doc, &b_same.doc, {keys = []diff.Key_Rule{{member = "id"}}}, alloc)
		defer diff.destroy_result(&rk)
		testing.expect(t, ek == nil && len(rk.changes) == 0 && len(rk.unused_keys) == 0)
	}

	// `Key_Rule.member` matches `.String`/`.Plain` keys only (distinct from numeric key `1`).
	{
		ka, kb: Doc_Store
		defer doc_store_destroy(&ka)
		defer doc_store_destroy(&kb)
		ra := doc_open(&ka, .Array); oa := doc_open(&ka, .Object); doc_num(&ka, "1"); doc_str(&ka, .Value, "n"); doc_close(&ka, oa, 1, .Object); doc_close(&ka, ra, 1, .Array); doc_finalize(&ka)
		rb := doc_open(&kb, .Array); ob := doc_open(&kb, .Object); doc_str(&kb, .Key, "1"); doc_str(&kb, .Value, "s"); doc_close(&kb, ob, 1, .Object); doc_close(&kb, rb, 1, .Array); doc_finalize(&kb)
		ka.doc.nodes[2].role = .Key
		rk, ek := diff.diff_documents(&ka.doc, &kb.doc, {keys = []diff.Key_Rule{{member = "1"}}}, alloc)
		defer diff.destroy_result(&rk)
		testing.expect(t, ek == nil && len(rk.unused_keys) == 0 && len(rk.changes) == 2)
	}
}

@(test)
diff_bytes_vs_string_and_number_edges :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// `Class.Bytes` vs `Class.String` with identical raw bytes must differ with `kind_changed = true`.
	{
		db1, db2, ds: Doc_Store
		defer doc_store_destroy(&db1)
		defer doc_store_destroy(&db2)
		defer doc_store_destroy(&ds)

		r1 := doc_open(&db1, .Array); doc_bytes(&db1, transmute([]u8)string("abc")); doc_close(&db1, r1, 1, .Array); doc_finalize(&db1)
		r2 := doc_open(&db2, .Array); doc_bytes(&db2, transmute([]u8)string("abc")); doc_close(&db2, r2, 1, .Array); doc_finalize(&db2)
		r3 := doc_open(&ds, .Array);  doc_str(&ds, .Value, "abc");                  doc_close(&ds, r3, 1, .Array);  doc_finalize(&ds)

		eq, e1 := diff.diff_documents(&db1.doc, &db2.doc, {}, alloc)
		defer diff.destroy_result(&eq)
		testing.expect(t, e1 == nil && len(eq.changes) == 0)

		ne, e2 := diff.diff_documents(&db1.doc, &ds.doc, {}, alloc)
		defer diff.destroy_result(&ne)
		testing.expect(t, e2 == nil && len(ne.changes) == 1 && ne.changes[0].kind_changed)

		p, pe := diff.diff_to_patch(&db1.doc, &ds.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, pe == nil && len(p.ops) == 1 && p.ops[0].op == .Replace)
	}

	// Number edge cases: `-0.0 == 0`, `NaN != NaN`, `±Inf`, `min(i64)-1`, `max(u64)`, `2^64`, `F64_MAX`, `+10^20+1`,
	// decoded `.Wide` `-1e400` -> `-Inf`, and undecodable `.Raw_Bytes` fallback.
	num_doc :: proc(txt: string, sp: u16 = 0) -> Doc_Store {
		ds: Doc_Store
		r := doc_open(&ds, .Array)
		doc_num(&ds, txt, sp)
		doc_close(&ds, r, 1, .Array)
		doc_finalize(&ds)
		return ds
	}
	expect_num_eq :: proc(t: ^testing.T, a_txt: string, a_sp: u16, b_txt: string, b_sp: u16, want_eq: bool, loc := #caller_location) {
		da := num_doc(a_txt, a_sp)
		db := num_doc(b_txt, b_sp)
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)
		r, err := diff.diff_documents(&da.doc, &db.doc, {}, context.allocator)
		defer diff.destroy_result(&r)
		testing.expectf(t, err == nil && (len(r.changes) == 0) == want_eq, "%q vs %q: got %d changes, want_eq=%v", a_txt, b_txt, len(r.changes), want_eq, loc = loc)
	}

	expect_num_eq(t, "-0.0", 0, "0", 0, true)
	expect_num_eq(t, "1.0", 0, "1", 0, true)
	expect_num_eq(t, "1e2", 0, "100", 0, true)
	expect_num_eq(t, "NaN", 0, "NaN", 0, false)
	expect_num_eq(t, "+Inf", 0, "Inf", 0, true)
	expect_num_eq(t, "-Inf", 0, "-Inf", 0, true)
	expect_num_eq(t, "+Inf", 0, "-Inf", 0, false)
	expect_num_eq(t, "-9223372036854775808", 0, "-9223372036854775809", 0, false)
	expect_num_eq(t, "18446744073709551615", 0, "18446744073709551616", 0, false)
	expect_num_eq(t, "100000000000000000000", 0, "1e20", 0, true)
	expect_num_eq(t, "+100000000000000000001", MOCK_NUM_DECODED, "100000000000000000001", 0, true)
	expect_num_eq(t, "+100000000000000000001", MOCK_NUM_DECODED, "+100000000000000000002", MOCK_NUM_DECODED, false)
	expect_num_eq(t, "|\n  -1e400\n", MOCK_NUM_DECODED, "-1e400", 0, true)
	expect_num_eq(t, "|\n  -1e400\n", MOCK_NUM_DECODED, "-Inf", 0, false)
	expect_num_eq(t, "|\n  -1e400\n", MOCK_NUM_DECODED, "+Inf", 0, false)
	expect_num_eq(t, "raw_a", MOCK_NUM_FAIL, "raw_a", MOCK_NUM_FAIL, true)
	expect_num_eq(t, "raw_a", MOCK_NUM_FAIL, "raw_b", MOCK_NUM_FAIL, false)

	// Canonical decimal equality across spellings, high precision, and f64-overflowing exponents.
	expect_num_eq(t, "100000000000000000000000000000", 0, "1e29", 0, true)
	expect_num_eq(t, "1e-5", 0, "0.00001", 0, true)
	expect_num_eq(t, "0.0", 0, "-0.0", 0, true)
	expect_num_eq(t, "12.340", 0, "0.01234e3", 0, true)
	expect_num_eq(t, "1.8446744073709551615e19", 0, "18446744073709551615", 0, true)
	expect_num_eq(t, "0.1", 0, "0.10000000000000000001", 0, false)
	expect_num_eq(t, "1e400", 0, "2e400", 0, false)
	expect_num_eq(t, "1e400", 0, "10e399", 0, true)
	expect_num_eq(t, "1e400", 0, "0.1e401", 0, true)
	expect_num_eq(t, "1e999999999999999999999", 0, "10e999999999999999999998", 0, true)
	expect_num_eq(t, "1e999999999999999999999", 0, "1e999999999999999999998", 0, false)

	// Verify canonical hashing agrees with equality in set-mode array diffs (where elements are matched by hash).
	{
		sa, sb: Doc_Store
		ra := doc_open(&sa, .Array)
		doc_num(&sa, "100000000000000000000000000000")
		doc_num(&sa, "0.00001")
		doc_num(&sa, "10e399")
		doc_num(&sa, "-0.0")
		doc_close(&sa, ra, 4, .Array)
		doc_finalize(&sa)
		defer doc_store_destroy(&sa)

		rb := doc_open(&sb, .Array)
		doc_num(&sb, "0")
		doc_num(&sb, "1e400")
		doc_num(&sb, "1e-5")
		doc_num(&sb, "1e29")
		doc_close(&sb, rb, 4, .Array)
		doc_finalize(&sb)
		defer doc_store_destroy(&sb)

		sr, serr := diff.diff_documents(&sa.doc, &sb.doc, {arrays = .Set}, context.allocator)
		defer diff.destroy_result(&sr)
		testing.expectf(t, serr == nil && len(sr.changes) == 0, "set-mode canonical decimal match failed: %d changes", len(sr.changes))
	}

	// Same bytes compare equal without decoding, while spellings of one value still compare by value.
	expect_num_eq(t, "1", 0, "1", 0, true)
	expect_num_eq(t, "12", 0, "13", 0, false)
	expect_num_eq(t, "1.0", 0, "1.0", 0, true)
	expect_num_eq(t, "1e0", 0, "1e0", 0, true)
	expect_num_eq(t, "1.5", 0, "1e5", 0, false)
	expect_num_eq(t, "100000000000000000001", 0, "100000000000000000001", 0, true)
	expect_num_eq(t, "1e999", 0, "1e999", 0, true)
	expect_num_eq(t, "-1", 0, "-1", 0, true)

	// Undecodable object member keys mark `truncated` and emit `.Changed` instead of silently disappearing.
	{
		ua, ub: Doc_Store
		defer doc_store_destroy(&ua)
		defer doc_store_destroy(&ub)
		ra := doc_open(&ua, .Object); doc_num(&ua, "k1", MOCK_NUM_FAIL); doc_str(&ua, .Value, "v"); doc_close(&ua, ra, 1, .Object); doc_finalize(&ua)
		rb := doc_open(&ub, .Object); doc_num(&ub, "k2", MOCK_NUM_FAIL); doc_str(&ub, .Value, "v"); doc_close(&ub, rb, 1, .Object); doc_finalize(&ub)
		ua.doc.nodes[1].role = .Key
		ub.doc.nodes[1].role = .Key
		ur, ue := diff.diff_documents(&ua.doc, &ub.doc, {}, alloc)
		defer diff.destroy_result(&ur)
		testing.expect(t, ue == nil && ur.truncated && len(ur.changes) == 1 && ur.changes[0].op == .Changed)
	}
}

// Equal scalar texts of every length around the eight-byte hash steps match as set members, and a change to any one
// byte of a text is reported.
@(test)
diff_set_hashes_text_of_every_length :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	text_of :: proc(n: int, change_at: int) -> string {
		buf := make([]u8, n, context.temp_allocator)
		for i in 0 ..< n {
			buf[i] = u8('a' + (i + n) % 26)
		}
		if change_at >= 0 && change_at < n {
			buf[change_at] = '#'
		}
		return string(buf)
	}
	// `fail` spells the text as an undecodable number, which is hashed as its raw bytes.
	array_doc :: proc(ds: ^Doc_Store, lengths: []int, reversed, fail: bool, change_len, change_at: int) {
		r := doc_open(ds, .Array)
		for k in 0 ..< len(lengths) {
			n := lengths[len(lengths) - 1 - k] if reversed else lengths[k]
			text := text_of(n, change_at if n == change_len else -1)
			if fail {
				doc_num(ds, text, MOCK_NUM_FAIL)
			} else {
				doc_str(ds, .Value, text)
			}
		}
		doc_close(ds, r, len(lengths), .Array)
		doc_finalize(ds)
	}

	lengths: [18]int
	for i in 0 ..< len(lengths) {
		lengths[i] = i
	}
	// Numbers cannot be empty.
	for fail in ([2]bool{false, true}) {
		set := lengths[1:] if fail else lengths[:]
		a, b: Doc_Store
		array_doc(&a, set, false, fail, -1, -1)
		array_doc(&b, set, true, fail, -1, -1)
		same, err := diff.diff_documents(&a.doc, &b.doc, {arrays = .Set}, alloc)
		testing.expectf(t, err == nil && len(same.changes) == 0, "fail=%v: %d changes between equal sets", fail, len(same.changes))
		diff.destroy_result(&same)
		doc_store_destroy(&a)
		doc_store_destroy(&b)

		x: Doc_Store
		array_doc(&x, set, false, fail, -1, -1)
		defer doc_store_destroy(&x)
		for n in set {
			for at in 0 ..< n {
				y: Doc_Store
				array_doc(&y, set, true, fail, n, at)
				r, e := diff.diff_documents(&x.doc, &y.doc, {arrays = .Set}, alloc)
				testing.expectf(t, e == nil && len(r.changes) == 2, "fail=%v len %d byte %d: %d changes", fail, n, at, len(r.changes))
				diff.destroy_result(&r)
				doc_store_destroy(&y)
			}
		}
	}
}

@(test)
diff_deep_nesting_empty_containers_and_group :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 10,000 levels of nesting with zero native recursion.
	{
		build_deep :: proc(levels: int, leaf: string) -> Doc_Store {
			ds: Doc_Store
			opens := make([]tape.Node_Index, levels)
			defer delete(opens)
			for i in 0 ..< levels {
				opens[i] = doc_open(&ds, .Array)
			}
			doc_num(&ds, leaf)
			for i := levels - 1; i >= 0; i -= 1 {
				doc_close(&ds, opens[i], 1, .Array)
			}
			doc_finalize(&ds)
			return ds
		}
		LEVELS :: 10_000
		a := build_deep(LEVELS, "0")
		b := build_deep(LEVELS, "1")
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)

		r, err := diff.diff_documents(&a.doc, &b.doc, {max_depth = LEVELS + 16}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && !r.too_deep && len(r.changes) == 1 && len(r.changes[0].path) == LEVELS)

		r_deep, err_deep := diff.diff_documents(&a.doc, &b.doc, {max_depth = 128}, alloc)
		defer diff.destroy_result(&r_deep)
		testing.expect(t, err_deep == nil && r_deep.too_deep)
	}

	// Empty `{}` / `[]` at exact `max_depth` do not trip `too_deep`.
	for txt in ([?]string{`[[{}]]`, `[[[]]]`}) {
		a, _ := parse_mock_json(txt)
		defer doc_store_destroy(&a)
		r, err := diff.diff_documents(&a.doc, &a.doc, {max_depth = 2}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && !r.too_deep && len(r.changes) == 0)
	}

	// `doc.format == nil` object roots must not segfault in `read_dups`.
	{
		na, _ := parse_mock_json(`{"a":"x"}`)
		nb, _ := parse_mock_json(`{"a":"y"}`)
		defer doc_store_destroy(&na)
		defer doc_store_destroy(&nb)
		na.doc.format, nb.doc.format = nil, nil
		nr, ne := diff.diff_documents(&na.doc, &nb.doc, {}, alloc)
		defer diff.destroy_result(&nr)
		testing.expect(t, ne == nil && len(nr.changes) == 1)
	}

	// Markup `.Group` virtual repeated sibling arrays (diff, equality, and grouped `Patch_Op.nodes`).
	{
		ga, _ := parse_mock_json(`{"a":1,"b":2,"a":3}`, &MOCK_GROUP_FMT)
		gb, _ := parse_mock_json(`{"a":1,"a":9,"b":2}`, &MOCK_GROUP_FMT)
		gc, _ := parse_mock_json(`{"a":1,"b":2}`, &MOCK_GROUP_FMT)
		defer doc_store_destroy(&ga)
		defer doc_store_destroy(&gb)
		defer doc_store_destroy(&gc)

		r1, e1 := diff.diff_documents(&ga.doc, &gb.doc, {}, alloc)
		defer diff.destroy_result(&r1)
		defer free_all(context.temp_allocator)
		testing.expect(t, e1 == nil && len(r1.changes) == 1 && format_path(r1.changes[0].path) == ".a[1]")

		p, pe := diff.diff_to_patch(&gc.doc, &ga.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, pe == nil && len(p.ops) == 1 && p.ops[0].op == .Replace && p.ops[0].path == "/a" && len(p.ops[0].nodes) == 2)
	}
}

@(test)
diff_tabular_ext_and_facts :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	defer free_all(context.temp_allocator)

	// `Tabular_Ext` rows: unique headers, duplicate headers, ragged rows (`SPELLING_PLACED`).
	{
		da := build_tabular_doc({"id", "name"}, {{"1", "alice"}, {"2", "bob"}})
		db := build_tabular_doc({"id", "name"}, {{"1", "alice"}, {"2", "carol"}})
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 1 && format_path(r.changes[0].path) == "[1].name")

		p, perr := diff.diff_to_patch(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, perr == nil && len(p.ops) == 1 && p.ops[0].path == "/1/name")

		// Duplicate headers + ragged row with extra unnamed column.
		dr1 := build_tabular_doc({"k", "k"}, {{"a", "1", "extra1"}}, unique_keys = false)
		dr2 := build_tabular_doc({"k", "k"}, {{"a", "1", "extra2"}}, unique_keys = false)
		defer doc_store_destroy(&dr1)
		defer doc_store_destroy(&dr2)
		rr, rerr := diff.diff_documents(&dr1.doc, &dr2.doc, {}, alloc)
		defer diff.destroy_result(&rr)
		testing.expect(t, rerr == nil && len(rr.changes) == 1)
	}

	// Facts: comments (space-normalized), spelled `.Tag`, `.Anchor`, `.Attribute` (including >8 facts spilling `[8]string`).
	{
		fa, fb: Doc_Store
		defer doc_store_destroy(&fa)
		defer doc_store_destroy(&fb)

		ra := doc_open(&fa, .Object)
		doc_str(&fa, .Key, "d")
		va := doc_str(&fa, .Value, "2024-01-02", MOCK_TAG_DATE)
		fa.present += {.Tag}
		doc_fact(&fa, va, .Comment, "/* hello */", lead = 2, tail = 2)
		doc_fact(&fa, va, .Anchor, "&a1", lead = 1)
		// 10 attributes (> 8 stack buffer) to test spill to `d.scratch` + sorting.
		for k in 0 ..< 10 {
			buf: [24]u8 = ---
			doc_fact(&fa, va, .Attribute, fmt.bprintf(buf[:], "k%d=v%d", 9 - k, k))
		}
		doc_close(&fa, ra, 1, .Object)
		doc_finalize(&fa)

		rb := doc_open(&fb, .Object)
		doc_str(&fb, .Key, "d")
		vb := doc_str(&fb, .Value, "2024-01-02")
		doc_fact(&fb, vb, .Comment, "# hello", lead = 1) // normalizes identically to `/* hello */`!
		doc_fact(&fb, vb, .Anchor, "&a2", lead = 1)
		for k in 0 ..< 10 {
			buf: [24]u8 = ---
			doc_fact(&fb, vb, .Attribute, fmt.bprintf(buf[:], "k%d=v%d", k, 9 - k if k != 0 else 99))
		}
		doc_close(&fb, rb, 1, .Object)
		doc_finalize(&fb)

		r, err := diff.diff_documents(&fa.doc, &fb.doc, {facts = true}, alloc)
		defer diff.destroy_result(&r)
		// Comment normalized equal ("hello" == "hello"); Tag ("date-local" vs ""), Anchor ("a1" vs "a2"), Attribute differ.
		testing.expect(t, err == nil && len(r.changes) == 3)
		testing.expect(t, r.changes[0].op == .Fact && r.changes[0].fact_kind == .Tag && r.changes[0].old_text == "date-local" && r.changes[0].new_text == "")
		testing.expect(t, r.changes[1].op == .Fact && r.changes[1].fact_kind == .Anchor && r.changes[1].old_text == "a1" && r.changes[1].new_text == "a2")
		testing.expect(t, r.changes[2].op == .Fact && r.changes[2].fact_kind == .Attribute)

	}

	// A commented document diffed against one of a format with no comments reports the comment, as the facts are the
	// documents' whatever their formats, and tag numbers compare by number.
	{
		fc: Doc_Store
		defer doc_store_destroy(&fc)
		rc := doc_open(&fc, .Object)
		doc_str(&fc, .Key, "d")
		vc := doc_str(&fc, .Value, "2024-01-02")
		doc_fact(&fc, vc, .Comment, "// hello", lead = 2)
		doc_close(&fc, rc, 1, .Object)
		doc_finalize(&fc)
		fs, _ := parse_mock_json(`{"d":"2024-01-02"}`, &MOCK_STRICT_FMT)
		defer doc_store_destroy(&fs)
		rs, es := diff.diff_documents(&fc.doc, &fs.doc, {facts = true}, alloc)
		defer diff.destroy_result(&rs)
		testing.expect(t, es == nil && len(rs.changes) == 1)
		testing.expect(t, len(rs.changes) == 1 && rs.changes[0].fact_kind == .Comment && rs.changes[0].old_text == "hello" && rs.changes[0].new_text == "")
		quiet, eq := diff.diff_documents(&fs.doc, &fs.doc, {facts = true}, alloc)
		defer diff.destroy_result(&quiet)
		testing.expect(t, eq == nil && len(quiet.changes) == 0)

		fs.facts = make([dynamic]tape.Fact, 0, 1)
		append(&fs.facts, tape.Fact{node = 2, kind = .Tag_Number, value_at = 55799})
		fs.doc.facts, fs.doc.present = fs.facts[:], {.Tag_Number}
		ft, et := diff.diff_documents(&fs.doc, &fc.doc, {facts = true}, alloc)
		defer diff.destroy_result(&ft)
		testing.expect(t, et == nil && len(ft.changes) == 2)
		testing.expect(t, len(ft.changes) == 2 && ft.changes[0].fact_kind == .Comment && ft.changes[1].fact_kind == .Tag_Number && ft.changes[1].old_text == "55799" && ft.changes[1].new_text == "")

		// `.Dates` doc with `present == {}` must still emit spelled date `.Tag` diffs.
		dd: Doc_Store
		defer doc_store_destroy(&dd)
		dr := doc_open(&dd, .Object); doc_str(&dd, .Key, "d"); doc_str(&dd, .Value, "2024-01-02", MOCK_TAG_DATE); doc_close(&dd, dr, 1, .Object); doc_finalize(&dd)
		dd.doc.present = {}
		rd, ed := diff.diff_documents(&dd.doc, &fs.doc, {facts = true}, alloc)
		defer diff.destroy_result(&rd)
		testing.expect(t, ed == nil && len(rd.changes) == 2 && rd.changes[0].op == .Fact && rd.changes[0].fact_kind == .Tag && rd.changes[0].old_text == "date-local" && rd.changes[1].fact_kind == .Tag_Number)
	}
}

@(test)
diff_patch_pointer_and_oom_sweeps :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// RFC 6901 pointer encoding/escaping and OOM sweeps.
	{
		a, _ := parse_mock_json(`{"a/b":{"m~n":[1,2,3,4]},"rm":true}`)
		b, _ := parse_mock_json(`{"a/b":{"m~n":[1,3,4,5]},"add":7}`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)

		p, err := diff.diff_to_patch(&a.doc, &b.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil && len(p.ops) == 4)
		testing.expect(t, p.ops[0].op == .Remove && p.ops[0].path == "/a~1b/m~0n/1")
		testing.expect(t, p.ops[1].op == .Add && p.ops[1].path == "/a~1b/m~0n/3")
		testing.expect(t, p.ops[2].op == .Remove && p.ops[2].path == "/rm")
		testing.expect(t, p.ops[3].op == .Add && p.ops[3].path == "/add")
	}

	// OOM sweeps across default diff, keyed diff, `.Set` diff, `facts = true` and `diff_to_patch`.
	{
		defer free_all(context.temp_allocator)
		long_s := strings.concatenate({strings.repeat("x", 270, context.temp_allocator), `\n`}, context.temp_allocator)
		sa := fmt.tprintf(`{{"rows":[{{"id":1,"v":"%s"}},{{"id":2,"v":"b"}}],"arr":[1,2,3]}}`, long_s)
		sb := fmt.tprintf(`{{"rows":[{{"id":2,"v":"B"}},{{"id":3,"v":"c"}}],"arr":[1,9,3,4]}}`)
		a, oka := parse_mock_json(sa)
		b, okb := parse_mock_json(sb)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)
		testing.expect(t, oka && okb)
		doc_fact(&a, 0, .Comment, "/* c1 */", lead = 2, tail = 2)
		doc_fact(&b, 0, .Comment, "/* c2 */", lead = 2, tail = 2)
		doc_finalize(&a)
		doc_finalize(&b)

		rules := []diff.Key_Rule{{at = {tape.Name("rows")}, member = "id"}}
		configs := [4]diff.Options{
			{},
			{keys = rules},
			{arrays = .Set},
			{facts = true},
		}
		sweep_oom :: proc(t: ^testing.T, a, b: ^tape.Document, cfg: diff.Options, as_patch: bool, alloc: mem.Allocator) {
			for budget in 0 ..< 48 {
				track: mem.Tracking_Allocator
				mem.tracking_allocator_init(&track, alloc)
				defer mem.tracking_allocator_destroy(&track)
				fa := util.Failing{backing = mem.tracking_allocator(&track), fail_at = budget, sticky = true}
				if as_patch {
					p, err := diff.diff_to_patch(a, b, cfg, util.failing_allocator(&fa))
					if err != nil {
						testing.expect(t, err == .Out_Of_Memory && p.arena == nil)
					}
					diff.destroy_patch(&p)
				} else {
					r, err := diff.diff_documents(a, b, cfg, util.failing_allocator(&fa))
					if err != nil {
						testing.expect(t, err == .Out_Of_Memory && r.arena == nil)
					}
					diff.destroy_result(&r)
				}
				testing.expect_value(t, len(track.allocation_map), 0)
				testing.expect_value(t, len(track.bad_free_array), 0)
				if !fa.failed {
					break
				}
			}
		}
		for cfg in configs {
			sweep_oom(t, &a.doc, &b.doc, cfg, false, alloc)
		}
		sweep_oom(t, &a.doc, &b.doc, {}, true, alloc)
	}
}

@(test)
test_same_document_aliasing :: proc(t: ^testing.T) {
	util.deadline(t)
	// Equal same-pointer document with facts and key rules: zero changes, unused key detected, max_depth honored.
	a, ok := parse_mock_json(`{"rows":[{"id":1,"v":"x"},{"id":2,"v":"y"}],"nested":{"a":{"b":3}}}`)
	defer doc_store_destroy(&a)
	testing.expect(t, ok)
	doc_fact(&a, 0, .Comment, "/* top */", lead = 2, tail = 2)
	doc_finalize(&a)

	rules := []diff.Key_Rule{
		{at = {tape.Name("rows")}, member = "id"},
		{at = {tape.Name("missing")}, member = "id"},
	}
	r, err := diff.diff_documents(&a.doc, &a.doc, {keys = rules, facts = true})
	defer diff.destroy_result(&r)
	testing.expect(t, err == nil)
	testing.expect_value(t, len(r.changes), 0)
	testing.expect(t, !r.too_deep)
	testing.expect_value(t, len(r.unused_keys), 1)
	testing.expect_value(t, r.unused_keys[0], 1)

	r_deep, err_deep := diff.diff_documents(&a.doc, &a.doc, {max_depth = 2})
	defer diff.destroy_result(&r_deep)
	testing.expect(t, err_deep == nil)
	testing.expect(t, r_deep.too_deep)

	// Same-pointer document containing NaN still reports NaN != NaN as `.Changed`.
	b: Doc_Store
	defer doc_store_destroy(&b)
	root := doc_open(&b, .Object)
	doc_str(&b, .Key, "x")
	doc_num(&b, "NaN")
	doc_close(&b, root, 1, .Object)
	doc_finalize(&b)

	r_nan, err_nan := diff.diff_documents(&b.doc, &b.doc, {})
	defer diff.destroy_result(&r_nan)
	testing.expect(t, err_nan == nil)
	testing.expect_value(t, len(r_nan.changes), 1)
	if len(r_nan.changes) == 1 {
		testing.expect_value(t, r_nan.changes[0].op, diff.Op.Changed)
	}
}

@(test)
diff_object_key_kinds :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	doc_key :: proc(ds: ^Doc_Store, kind: tape.Kind, text: string) -> tape.Node_Index {
		lo := u64(len(ds.src))
		append(&ds.src, text)
		idx := tape.Node_Index(len(ds.nodes))
		append(&ds.nodes, tape.Node{lo = lo, n = u32(len(text)), kind = kind, role = .Key})
		return idx
	}

	// (a) YAML `1: "x"` (.Number key) vs `"1": "x"` (.String key) -> Removed + Added.
	{
		da, db: Doc_Store
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		ra := doc_open(&da, .Object)
		doc_key(&da, .Number, "1")
		doc_str(&da, .Value, "x")
		doc_close(&da, ra, 1, .Object)
		doc_finalize(&da)

		rb := doc_open(&db, .Object)
		doc_key(&db, .String, "1")
		doc_str(&db, .Value, "x")
		doc_close(&db, rb, 1, .Object)
		doc_finalize(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && !r.partial)
		testing.expect_value(t, len(r.changes), 2)
		if len(r.changes) == 2 {
			testing.expect_value(t, r.changes[0].op, diff.Op.Removed)
			testing.expect_value(t, r.changes[1].op, diff.Op.Added)
		}
	}

	// Bool/Null/Bytes keys stay distinct from String keys with identical spelling.
	for tc in ([?]struct { kind: tape.Kind, text: string }{
		{.True, "true"},
		{.False, "false"},
		{.Null, "null"},
		{.Bytes, "raw"},
	}) {
		da, db: Doc_Store
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		ra := doc_open(&da, .Object)
		doc_key(&da, tc.kind, tc.text)
		doc_num(&da, "1")
		doc_close(&da, ra, 1, .Object)
		doc_finalize(&da)

		rb := doc_open(&db, .Object)
		doc_key(&db, .String, tc.text)
		doc_num(&db, "1")
		doc_close(&db, rb, 1, .Object)
		doc_finalize(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expectf(t, err == nil && len(r.changes) == 2, "key kind %v vs .String (%q): got %d changes", tc.kind, tc.text, len(r.changes))
	}

	// (b) `{1: "a", "1": "b"}` vs `{1: "a2", "1": "b2"}` -> TWO changes; reordered equal -> ZERO changes.
	{
		da, db, dc: Doc_Store
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)
		defer doc_store_destroy(&dc)

		ra := doc_open(&da, .Object)
		doc_key(&da, .Number, "1"); doc_str(&da, .Value, "a")
		doc_key(&da, .String, "1"); doc_str(&da, .Value, "b")
		doc_close(&da, ra, 2, .Object)
		doc_finalize(&da)

		rb := doc_open(&db, .Object)
		doc_key(&db, .Number, "1"); doc_str(&db, .Value, "a2")
		doc_key(&db, .String, "1"); doc_str(&db, .Value, "b2")
		doc_close(&db, rb, 2, .Object)
		doc_finalize(&db)

		// Same members as `da`, reversed order: must compare equal via `hash_node` and `vals_equal_exact`.
		rc := doc_open(&dc, .Object)
		doc_key(&dc, .String, "1"); doc_str(&dc, .Value, "b")
		doc_key(&dc, .Number, "1"); doc_str(&dc, .Value, "a")
		doc_close(&dc, rc, 2, .Object)
		doc_finalize(&dc)

		r_chg, e1 := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r_chg)
		testing.expect(t, e1 == nil)
		testing.expect_value(t, len(r_chg.changes), 2)
		if len(r_chg.changes) == 2 {
			testing.expect_value(t, r_chg.changes[0].op, diff.Op.Changed)
			testing.expect_value(t, r_chg.changes[1].op, diff.Op.Changed)
		}

		r_eq, e2 := diff.diff_documents(&da.doc, &dc.doc, {}, alloc)
		defer diff.destroy_result(&r_eq)
		testing.expect(t, e2 == nil && len(r_eq.changes) == 0)

		// Wide (>32-key) object exercising `Doc_Index` with kind-clashing keys (`1` and `"1"`).
		wa, wb: Doc_Store
		defer doc_store_destroy(&wa)
		defer doc_store_destroy(&wb)
		kbuf: [16]u8 = ---
		wra := doc_open(&wa, .Object)
		doc_key(&wa, .Number, "1"); doc_str(&wa, .Value, "a")
		doc_key(&wa, .String, "1"); doc_str(&wa, .Value, "b")
		for i in 0 ..< 40 {
			doc_key(&wa, .String, fmt.bprintf(kbuf[:], "k%02d", i))
			doc_num(&wa, "0")
		}
		doc_close(&wa, wra, 42, .Object)
		doc_finalize(&wa)

		wrb := doc_open(&wb, .Object)
		doc_key(&wb, .String, "1"); doc_str(&wb, .Value, "b")
		doc_key(&wb, .Number, "1"); doc_str(&wb, .Value, "a")
		for i in 0 ..< 40 {
			doc_key(&wb, .String, fmt.bprintf(kbuf[:], "k%02d", i))
			doc_num(&wb, "0")
		}
		doc_close(&wb, wrb, 42, .Object)
		doc_finalize(&wb)

		rw, ew := diff.diff_documents(&wa.doc, &wb.doc, {}, alloc)
		defer diff.destroy_result(&rw)
		testing.expect(t, ew == nil && len(rw.changes) == 0)
	}

	// (c) `.Plain` key `a` vs `.String` key `"a"` -> equal (cross-format JSON/YAML).
	{
		da, db: Doc_Store
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		ra := doc_open(&da, .Object)
		doc_key(&da, .Plain, "a")
		doc_num(&da, "42")
		doc_close(&da, ra, 1, .Object)
		doc_finalize(&da)

		rb := doc_open(&db, .Object)
		doc_key(&db, .String, "a")
		doc_num(&db, "42")
		doc_close(&db, rb, 1, .Object)
		doc_finalize(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && len(r.changes) == 0)
	}
}

@(test)
diff_and_patch_refuse_partial_and_cut_docs :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	full, ok := parse_mock_json(`{"a":1,"b":[2,3]}`)
	defer doc_store_destroy(&full)
	testing.expect(t, ok)

	// 1. `.Cut` flag on either side sets `partial = true` with zero arena allocation.
	{
		cut_doc := full.doc
		cut_doc.flags += {.Cut}

		r1, e1 := diff.diff_documents(&cut_doc, &full.doc, {}, alloc)
		defer diff.destroy_result(&r1)
		testing.expect(t, e1 == nil && r1.partial && len(r1.changes) == 0 && r1.arena == nil)

		r2, e2 := diff.diff_documents(&full.doc, &cut_doc, {}, alloc)
		defer diff.destroy_result(&r2)
		testing.expect(t, e2 == nil && r2.partial && len(r2.changes) == 0 && r2.arena == nil)

		p1, pe1 := diff.diff_to_patch(&cut_doc, &full.doc, {}, alloc)
		defer diff.destroy_patch(&p1)
		testing.expect(t, pe1 == nil && p1.partial && len(p1.ops) == 0 && p1.arena == nil)

		p2, pe2 := diff.diff_to_patch(&full.doc, &cut_doc, {}, alloc)
		defer diff.destroy_patch(&p2)
		testing.expect(t, pe2 == nil && p2.partial && len(p2.ops) == 0 && p2.arena == nil)
	}

	// 2. Non-`.Borrowed` `partial != nil` (e.g. `scan` doc) sets `partial = true`.
	{
		part: tape.Partial
		scan_doc := full.doc
		scan_doc.partial = &part

		r, err := diff.diff_documents(&scan_doc, &full.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && r.partial && r.arena == nil)

		p, perr := diff.diff_to_patch(&full.doc, &scan_doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, perr == nil && p.partial && p.arena == nil)
	}

	// 3. `.Borrowed` with `partial != nil`: allowed when all containers are whole, refused when any has `CONTAINER_PARTIAL`.
	{
		part: tape.Partial
		borrowed_whole := full.doc
		borrowed_whole.flags += {.Borrowed}
		borrowed_whole.partial = &part

		r_ok, e_ok := diff.diff_documents(&borrowed_whole, &full.doc, {}, alloc)
		defer diff.destroy_result(&r_ok)
		testing.expect(t, e_ok == nil && !r_ok.partial && len(r_ok.changes) == 0)

		partial_store, ok2 := parse_mock_json(`{"a":1,"b":[2,3]}`)
		defer doc_store_destroy(&partial_store)
		testing.expect(t, ok2)
		partial_store.nodes[0].spelling |= tape.CONTAINER_PARTIAL
		partial_store.doc.flags += {.Borrowed}
		partial_store.doc.partial = &part

		r_bad, e_bad := diff.diff_documents(&partial_store.doc, &full.doc, {}, alloc)
		defer diff.destroy_result(&r_bad)
		testing.expect(t, e_bad == nil && r_bad.partial && r_bad.arena == nil)

		p_bad, pe_bad := diff.diff_to_patch(&partial_store.doc, &full.doc, {}, alloc)
		defer diff.destroy_patch(&p_bad)
		testing.expect(t, pe_bad == nil && p_bad.partial && p_bad.arena == nil)
	}
}

@(test)
diff_work_bounds_trim_and_set_collisions :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Exhaust `MAX_WORK` on `"burn"` (8193 colliding NaNs), then verify `"trim"` (8,200 shared prefix elements + 1),
	// `"nans"` (200 colliding NaNs in `collect_matched`), and `probe_key_side` wildcard rule all stop at `d.work <= 0`.
	BURN_N :: 8193
	TRIM_N :: 8200
	NAN_N :: 200
	build_doc :: proc(variant: bool) -> Doc_Store {
		ds: Doc_Store
		nbuf: [24]u8 = ---
		root := doc_open(&ds, .Object)

		doc_str(&ds, .Key, "burn")
		b_arr := doc_open(&ds, .Array)
		for _ in 0 ..< BURN_N { doc_num(&ds, "NaN") }
		doc_close(&ds, b_arr, BURN_N, .Array)

		doc_str(&ds, .Key, "trim")
		t_arr := doc_open(&ds, .Array)
		for i in 0 ..< TRIM_N { doc_num(&ds, fmt.bprintf(nbuf[:], "%d", i)) }
		if variant { doc_num(&ds, "999999") }
		doc_close(&ds, t_arr, TRIM_N + (1 if variant else 0), .Array)

		doc_str(&ds, .Key, "nans")
		n_arr := doc_open(&ds, .Array)
		for _ in 0 ..< NAN_N { doc_num(&ds, "NaN") }
		doc_close(&ds, n_arr, NAN_N, .Array)

		doc_close(&ds, root, 3, .Object)
		doc_finalize(&ds)
		return ds
	}

	da := build_doc(false)
	db := build_doc(true)
	defer doc_store_destroy(&da)
	defer doc_store_destroy(&db)

	rules := []diff.Key_Rule{
		{at = {tape.Name("burn")}, member = "id"},
		{at = {tape.Name("nans")}, member = "id"},
		{at = {tape.All{}, tape.Name("rows")}, member = "id"},
	}
	r, err := diff.diff_documents(&da.doc, &db.doc, {keys = rules}, alloc)
	defer diff.destroy_result(&r)
	defer free_all(context.temp_allocator)
	testing.expect(t, err == nil && r.truncated && len(r.unused_keys) == 0)
	testing.expect_value(t, len(r.changes), 3)
	if len(r.changes) == 3 {
		testing.expect(t, r.changes[0].op == .Changed && format_path(r.changes[0].path) == ".burn")
		testing.expect(t, r.changes[1].op == .Changed && format_path(r.changes[1].path) == ".trim")
		testing.expect(t, r.changes[2].op == .Changed && format_path(r.changes[2].path) == ".nans")
	}
}

@(test)
diff_position_facts_nan_and_reordered_attrs :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	defer free_all(context.temp_allocator)

	// 1. `.Position` skip-equal must still report fact diffs on equal elements, NaN != NaN, and trailing adds/removes.
	{
		da, db: Doc_Store
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		ra := doc_open(&da, .Array)
		v0a := doc_num(&da, "10")
		doc_fact(&da, v0a, .Comment, "/* c1 */", lead = 2, tail = 2)
		doc_num(&da, "20")
		doc_num(&da, "NaN")
		doc_num(&da, "40")
		doc_close(&da, ra, 4, .Array)
		doc_finalize(&da)

		rb := doc_open(&db, .Array)
		v0b := doc_num(&db, "10")
		doc_fact(&db, v0b, .Comment, "/* c2 */", lead = 2, tail = 2)
		doc_num(&db, "20")
		doc_num(&db, "NaN")
		doc_close(&db, rb, 3, .Array)
		doc_finalize(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {arrays = .Position, facts = true}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && !r.truncated && !r.too_deep)
		testing.expect_value(t, len(r.changes), 3)
		if len(r.changes) == 3 {
			testing.expect(t, r.changes[0].op == .Fact && format_path(r.changes[0].path) == "[0]")
			testing.expect(t, r.changes[1].op == .Changed && format_path(r.changes[1].path) == "[2]")
			testing.expect(t, r.changes[2].op == .Removed && format_path(r.changes[2].path) == "[3]")
		}
	}

	// 2. Attributes: identical in order (fast path), identical reordered (fallback -> 0 changes), and escaped values.
	{
		mk_attrs :: proc(attrs: [][2]string, escaped: bool) -> Doc_Store {
			ds: Doc_Store
			r := doc_open(&ds, .Object)
			doc_str(&ds, .Key, "x")
			v := doc_num(&ds, "1")
			for kv in attrs {
				lo := u64(len(ds.src))
				append(&ds.src, kv[0])
				append(&ds.src, `="`)
				append(&ds.src, kv[1])
				append(&ds.src, `"`)
				marks := tape.Fact_Marks{.Decodes} if escaped else tape.Fact_Marks{}
				f, ok := tape.attribute_fact(v, lo, u32(len(kv[0])), u64(len(ds.src)), marks)
				assert(ok)
				append(&ds.facts, f)
				ds.present += {.Attribute}
			}
			doc_close(&ds, r, 1, .Object)
			doc_finalize(&ds)
			return ds
		}

		a := mk_attrs({{"a", "1"}, {"b", "2"}}, false)
		b_same := mk_attrs({{"a", "1"}, {"b", "2"}}, false)
		b_reord := mk_attrs({{"b", "2"}, {"a", "1"}}, false)
		b_diff := mk_attrs({{"a", "1"}, {"b", "9"}}, false)
		c_esc1 := mk_attrs({{"k", `x\ny`}}, true)
		c_esc2 := mk_attrs({{"k", `x\ny`}}, true)
		c_esc3 := mk_attrs({{"k", `x\ty`}}, true)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b_same)
		defer doc_store_destroy(&b_reord)
		defer doc_store_destroy(&b_diff)
		defer doc_store_destroy(&c_esc1)
		defer doc_store_destroy(&c_esc2)
		defer doc_store_destroy(&c_esc3)

		r1, e1 := diff.diff_documents(&a.doc, &b_same.doc, {attributes = true}, alloc)
		defer diff.destroy_result(&r1)
		testing.expect(t, e1 == nil && len(r1.changes) == 0)

		r2, e2 := diff.diff_documents(&a.doc, &b_reord.doc, {attributes = true}, alloc)
		defer diff.destroy_result(&r2)
		testing.expect(t, e2 == nil && len(r2.changes) == 0)

		r3, e3 := diff.diff_documents(&a.doc, &b_diff.doc, {attributes = true}, alloc)
		defer diff.destroy_result(&r3)
		testing.expect(t, e3 == nil && len(r3.changes) == 1 && r3.changes[0].fact_kind == .Attribute)

		r4, e4 := diff.diff_documents(&c_esc1.doc, &c_esc2.doc, {attributes = true}, alloc)
		defer diff.destroy_result(&r4)
		testing.expect(t, e4 == nil && len(r4.changes) == 0)

		r5, e5 := diff.diff_documents(&c_esc1.doc, &c_esc3.doc, {attributes = true}, alloc)
		defer diff.destroy_result(&r5)
		testing.expect(t, e5 == nil && len(r5.changes) == 1 && r5.changes[0].fact_kind == .Attribute)

		eq1, eq2 := mk_attrs({{"a=b", "c"}}, false), mk_attrs({{"a", "b=c"}}, false)
		defer doc_store_destroy(&eq1); defer doc_store_destroy(&eq2)
		r6, e6 := diff.diff_documents(&eq1.doc, &eq2.doc, {attributes = true}, alloc)
		defer diff.destroy_result(&r6)
		testing.expect(t, e6 == nil && len(r6.changes) == 1 && r6.changes[0].fact_kind == .Attribute)
	}

	// 3. Plain decimal float hashing (NUMBER_POINT / NUMBER_EXP) agrees with equality in `.Set` and `.Sequence`.
	{
		da, db: Doc_Store
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		ra := doc_open(&da, .Array)
		doc_num(&da, "12.34", tape.NUMBER_POINT)
		doc_num(&da, "1.5e2", tape.NUMBER_EXP)
		doc_num(&da, "100.0", tape.NUMBER_POINT)
		doc_close(&da, ra, 3, .Array)
		doc_finalize(&da)

		rb := doc_open(&db, .Array)
		doc_num(&db, "100", 0)
		doc_num(&db, "12.340", tape.NUMBER_POINT)
		doc_num(&db, "150", 0)
		doc_close(&db, rb, 3, .Array)
		doc_finalize(&db)

		r_set, e_set := diff.diff_documents(&da.doc, &db.doc, {arrays = .Set}, alloc)
		defer diff.destroy_result(&r_set)
		testing.expect(t, e_set == nil && len(r_set.changes) == 0)
	}

	// 4. Empty vs non-empty arrays in `.Set` and keyed modes, plus `nil_allocator` and `Short_Alloc` guards.
	{
		ea, _ := parse_mock_json(`[]`)
		eb, _ := parse_mock_json(`[{"id":1},{"id":2}]`)
		defer doc_store_destroy(&ea)
		defer doc_store_destroy(&eb)

		rules := []diff.Key_Rule{{member = "id"}}
		r_add, e_add := diff.diff_documents(&ea.doc, &eb.doc, {keys = rules}, alloc)
		defer diff.destroy_result(&r_add)
		testing.expect(t, e_add == nil && len(r_add.changes) == 2 && r_add.changes[0].op == .Added)

		r_rem, e_rem := diff.diff_documents(&eb.doc, &ea.doc, {arrays = .Set}, alloc)
		defer diff.destroy_result(&r_rem)
		testing.expect(t, e_rem == nil && len(r_rem.changes) == 2 && r_rem.changes[0].op == .Removed)

		// `nil_allocator` fails cleanly with `.Out_Of_Memory`.
		r_nil, e_nil := diff.diff_documents(&ea.doc, &eb.doc, {}, mem.nil_allocator())
		testing.expect(t, e_nil == .Out_Of_Memory && r_nil.arena == nil)

		p_nil, ep_nil := diff.diff_to_patch(&ea.doc, &eb.doc, {}, mem.nil_allocator())
		testing.expect(t, ep_nil == .Out_Of_Memory && p_nil.arena == nil)

		// `Short_Resize_Alloc` returning `(nil, nil)` on allocation 0 fails cleanly with zero leaks.
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, alloc)
		defer mem.tracking_allocator_destroy(&track)
		sa := util.Short_Resize_Alloc{backing = mem.tracking_allocator(&track), short_at = 0, mode = .Nil_Slice}
		r_sh, e_sh := diff.diff_documents(&ea.doc, &eb.doc, {}, util.short_resize_allocator(&sa))
		testing.expect(t, e_sh == .Out_Of_Memory && r_sh.arena == nil)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

@(test)
diff_seeded_hash_preserves_semantics :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	a, ok_a := parse_mock_json(`{"obj":{"x":1,"y":[10,20,30],"a\u0062":true},"arr":[{"k":1,"v":"one"},{"k":2,"v":"two"}],"drop":5}`)
	b, ok_b := parse_mock_json(`{"obj":{"x":1.0,"y":[30,10,20],"ab":true},"arr":[{"k":2,"v":"two"},{"k":1,"v":"one"}],"add":6}`)
	defer doc_store_destroy(&a)
	defer doc_store_destroy(&b)
	testing.expect(t, ok_a && ok_b)

	seeds := [?]u64{0, 0x1234_5678_9ABC_DEF0, tape.random_seed()}
	r0, e0 := diff.diff_documents(&a.doc, &b.doc, {arrays = .Set, seed = seeds[0]}, alloc)
	defer diff.destroy_result(&r0)
	testing.expect_value(t, e0, nil)
	testing.expect_value(t, len(r0.changes), 2)

	for s in seeds[1:] {
		rs, es := diff.diff_documents(&a.doc, &b.doc, {arrays = .Set, seed = s}, alloc)
		defer diff.destroy_result(&rs)
		testing.expect_value(t, es, nil)
		testing.expect_value(t, len(rs.changes), len(r0.changes))
		for c, i in r0.changes {
			testing.expect_value(t, rs.changes[i].op, c.op)
			testing.expect_value(t, len(rs.changes[i].path), len(c.path))
			for j in 0 ..< min(len(rs.changes[i].path), len(c.path)) {
				testing.expect_value(t, rs.changes[i].path[j], c.path[j])
			}
		}
	}
}

@(test)
diff_patch_move_emission_and_guards :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. Object subtree move (`/a/b` -> `/c~d`, escaped keys) and `max_changes = 1` collapsing.
	{
		a, oka := parse_mock_json(`{"a/b":{"k":[1,2],"m":true},"keep":1}`)
		b, okb := parse_mock_json(`{"keep":1,"c~d":{"m":true,"k":[1.0,2]}}`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)
		testing.expect(t, oka && okb)

		p, err := diff.diff_to_patch(&a.doc, &b.doc, {max_changes = 1}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil && !p.truncated)
		testing.expect_value(t, len(p.ops), 1)
		if len(p.ops) == 1 {
			testing.expect_value(t, p.ops[0].op, diff.Patch_Op_Kind.Move)
			testing.expect_value(t, p.ops[0].from, "/a~1b")
			testing.expect_value(t, p.ops[0].path, "/c~0d")
		}
	}

	// 2. Intra-array move (`[A,B,C] -> [C,A,B]` and `[A,B,C] -> [B,C,A]`) emits one `.Move`.
	{
		a, _ := parse_mock_json(`[{"x":1},{"y":2},{"z":3}]`)
		b1, _ := parse_mock_json(`[{"z":3},{"x":1},{"y":2}]`)
		b2, _ := parse_mock_json(`[{"y":2},{"z":3},{"x":1}]`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b1)
		defer doc_store_destroy(&b2)

		p1, e1 := diff.diff_to_patch(&a.doc, &b1.doc, {}, alloc)
		defer diff.destroy_patch(&p1)
		testing.expect(t, e1 == nil && len(p1.ops) == 1)
		if len(p1.ops) == 1 {
			testing.expect_value(t, p1.ops[0].op, diff.Patch_Op_Kind.Move)
			testing.expect_value(t, p1.ops[0].from, "/2")
			testing.expect_value(t, p1.ops[0].path, "/0")
		}

		p2, e2 := diff.diff_to_patch(&a.doc, &b2.doc, {}, alloc)
		defer diff.destroy_patch(&p2)
		testing.expect(t, e2 == nil && len(p2.ops) == 1)
		if len(p2.ops) == 1 {
			testing.expect_value(t, p2.ops[0].op, diff.Patch_Op_Kind.Move)
			testing.expect_value(t, p2.ops[0].from, "/0")
			testing.expect_value(t, p2.ops[0].path, "/2")
		}
	}

	// 3. Cross-container moves: array -> object and array1 -> array2 (reversed `[X,Y] -> [Y,X]`).
	{
		a, _ := parse_mock_json(`{"src":[{"id":1},{"id":2}],"dst":[]}`)
		b, _ := parse_mock_json(`{"src":[],"dst":[{"id":2},{"id":1}]}`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)

		p, err := diff.diff_to_patch(&a.doc, &b.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil && len(p.ops) == 2)
		for po in p.ops {
			testing.expect_value(t, po.op, diff.Patch_Op_Kind.Move)
		}
	}

	// 4. Proper-prefix guard: `from` must never be a proper prefix of `path`.
	{
		a, _ := parse_mock_json(`{"arr":[{"x":1},{"y":2}]}`)
		b, _ := parse_mock_json(`{"arr":[{"y":2,"sub":{"x":1}}]}`)
		defer doc_store_destroy(&a)
		defer doc_store_destroy(&b)

		p, err := diff.diff_to_patch(&a.doc, &b.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil)
		for po in p.ops {
			if po.op == .Move {
				is_pref := len(po.path) > len(po.from) && po.path[:len(po.from)] == po.from && po.path[len(po.from)] == '/'
				testing.expect(t, !is_pref)
			}
		}
	}

	// 5. `NaN` values must never match for `.Move`.
	{
		mk_nan_obj :: proc(key: string) -> Doc_Store {
			ds: Doc_Store
			r := doc_open(&ds, .Object)
			doc_str(&ds, .Key, key)
			doc_num(&ds, "NaN")
			doc_close(&ds, r, 1, .Object)
			doc_finalize(&ds)
			return ds
		}
		da := mk_nan_obj("old")
		db := mk_nan_obj("new")
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		p, err := diff.diff_to_patch(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil && len(p.ops) == 2)
		for po in p.ops {
			testing.expect(t, po.op != .Move)
		}
	}

	// 6. Regression: repeated `0 (x30)` before `"U1", "U2".."U35"` must not ping-pong in `push_patch_array`.
	{
		mk_rep :: proc(lead_u1: bool) -> Doc_Store {
			ds: Doc_Store
			buf: [16]u8 = ---
			r := doc_open(&ds, .Array)
			if lead_u1 {
				doc_str(&ds, .Value, "U1")
			}
			for _ in 0 ..< 30 {
				doc_num(&ds, "0")
			}
			if !lead_u1 {
				doc_str(&ds, .Value, "U1")
			}
			for u in 2 ..= 35 {
				doc_str(&ds, .Value, fmt.bprintf(buf[:], "U%d", u))
			}
			doc_close(&ds, r, 65, .Array)
			doc_finalize(&ds)
			return ds
		}
		da := mk_rep(false)
		db := mk_rep(true)
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		p, err := diff.diff_to_patch(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, err == nil && !p.truncated && len(p.ops) == 1)
		if len(p.ops) == 1 {
			testing.expect_value(t, p.ops[0].op, diff.Patch_Op_Kind.Move)
			testing.expect_value(t, p.ops[0].from, "/30")
			testing.expect_value(t, p.ops[0].path, "/0")
		}
	}

	// 7. Regression: ancestor-array index shifts must not emit invalid cross-container moves.
	{
		a1, _ := parse_mock_json(`{"arr":[{"a":2,"sub":{"k":1}}]}`)
		b1, _ := parse_mock_json(`{"arr":[{"k":1},{"a":2}]}`)
		defer doc_store_destroy(&a1)
		defer doc_store_destroy(&b1)
		p1, e1 := diff.diff_to_patch(&a1.doc, &b1.doc, {}, alloc)
		defer diff.destroy_patch(&p1)
		testing.expect(t, e1 == nil && !p1.truncated)
		for po in p1.ops {
			testing.expect(t, po.op != .Move)
		}

		a2, _ := parse_mock_json(`{"arr":[{"k":1},{"x":2},{"y":3}]}`)
		b2, _ := parse_mock_json(`{"arr":[{"x":2},{"w":0},{"y":3,"sub":{"k":1}}]}`)
		defer doc_store_destroy(&a2)
		defer doc_store_destroy(&b2)
		p2, e2 := diff.diff_to_patch(&a2.doc, &b2.doc, {}, alloc)
		defer diff.destroy_patch(&p2)
		testing.expect(t, e2 == nil && !p2.truncated)
		for po in p2.ops {
			testing.expect(t, po.op != .Move)
		}

		// Intervening nested Replace on `/arr/1/x` must not let `Remove /arr/0` defer past it.
		a3, _ := parse_mock_json(`{"arr":[{"x":1},{"z":3},{"x":2}]}`)
		b3, _ := parse_mock_json(`{"arr":[{"z":3},{"x":99}],"moved":{"x":1}}`)
		defer doc_store_destroy(&a3)
		defer doc_store_destroy(&b3)
		p3, e3 := diff.diff_to_patch(&a3.doc, &b3.doc, {}, alloc)
		defer diff.destroy_patch(&p3)
		testing.expect(t, e3 == nil && !p3.truncated && len(p3.ops) == 2)
		if len(p3.ops) == 2 {
			testing.expect_value(t, p3.ops[0].op, diff.Patch_Op_Kind.Move)
			testing.expect_value(t, p3.ops[0].from, "/arr/0")
			testing.expect_value(t, p3.ops[0].path, "/moved")
			testing.expect_value(t, p3.ops[1].op, diff.Patch_Op_Kind.Replace)
			testing.expect_value(t, p3.ops[1].path, "/arr/1/x")
		}
	}

	// 8. Regression: exhausted hash bucket chain in `match_exact_moves` (`b.first_x == -1`) must not OOB-read `xs[-1]`.
	for pair in ([][2]string{{"[1,3,2]", "[3,2,1,1]"}, {"[[1],[3],[2]]", "[[3],[2],[1],[1]]"}}) {
		pa, _ := parse_mock_json(pair[0])
		pb, _ := parse_mock_json(pair[1])
		defer doc_store_destroy(&pa); defer doc_store_destroy(&pb)
		pp, pe := diff.diff_to_patch(&pa.doc, &pb.doc, {}, alloc)
		defer diff.destroy_patch(&pp)
		testing.expect(t, pe == nil && !pp.too_deep && len(pp.ops) > 0)
	}
}

@(test)
diff_high_fanout_arrays_and_gumtree_recovery :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. > 2,500 elements with insertions, deletions, and reorders (rotations + scattered moves):
	//    must NOT collapse into coarse root `.Replace`/`.Changed` past `DEFAULT_MAX_EDITS`.
	{
		N :: 3000
		build_seq :: int_array_doc

		defer free_all(context.temp_allocator)
		xs := make([]int, N, context.temp_allocator)
		ys := make([dynamic]int, 0, N + 16, context.temp_allocator)
		for i in 0 ..< N {
			xs[i] = i
		}
		// Insert 120 items at front, rotate [1500..N) before [0..1500), and drop every 30th item.
		for i in 0 ..< 120 {
			append(&ys, 100_000 + i)
		}
		for i in 1500 ..< N {
			if i % 30 == 0 {
				continue
			}
			append(&ys, xs[i])
		}
		for i in 0 ..< 1500 {
			if i % 30 == 0 {
				continue
			}
			append(&ys, xs[i])
		}

		da := build_seq(xs)
		db := build_seq(ys[:])
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, alloc)
		defer {
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			mem.tracking_allocator_destroy(&track)
		}
		ta := mem.tracking_allocator(&track)

		for seed in ([?]u64{0, 0xCAFE_BABE_1234_5678}) {
			r, err := diff.diff_documents(&da.doc, &db.doc, {seed = seed}, ta)
			testing.expect(t, err == nil && !r.truncated && !r.too_deep)
			testing.expect(t, len(r.changes) > 10)
			for c in r.changes {
				testing.expect(t, len(c.path) > 0)
			}
			diff.destroy_result(&r)

			p, perr := diff.diff_to_patch(&da.doc, &db.doc, {seed = seed}, ta)
			testing.expect(t, perr == nil && !p.truncated && !p.too_deep)
			moves, adds, removes := 0, 0, 0
			for po in p.ops {
				testing.expect(t, po.path != "")
				switch po.op {
				case .Move:   moves += 1
				case .Add:    adds += 1
				case .Remove: removes += 1
				case .Replace, .Copy, .Test:
				}
			}
			testing.expect(t, moves > 100 && adds > 50 && removes > 50)
			diff.destroy_patch(&p)
		}
	}

	// 2. GumTree 3 Simple Recovery (`lcse` + `lcss` + `uniqueType`) on 2,600 modified object elements
	//    with insertions and deletions: modified objects align in-place and emit leaf `.Replace`, not coarse whole-object `.Replace`.
	{
		N :: 2600
		build_objs :: proc(n: int, variant: bool) -> Doc_Store {
			ds: Doc_Store
			buf: [32]u8 = ---
			r := doc_open(&ds, .Array)
			cnt := 0
			if variant {
				// Inserted header object at index 0 to shift subsequent indices.
				o := doc_open(&ds, .Object)
				doc_str(&ds, .Key, "id"); doc_num(&ds, "999999")
				doc_str(&ds, .Key, "tag"); doc_str(&ds, .Value, "inserted")
				doc_str(&ds, .Key, "v"); doc_num(&ds, "0")
				doc_close(&ds, o, 3, .Object)
				cnt += 1
			}
			for i in 0 ..< n {
				if variant && i == 1200 {
					continue // deleted element
				}
				o := doc_open(&ds, .Object)
				doc_str(&ds, .Key, "id"); doc_num(&ds, fmt.bprintf(buf[:], "%d", i))
				doc_str(&ds, .Key, "tag"); doc_str(&ds, .Value, fmt.bprintf(buf[:], "t%d", i))
				doc_str(&ds, .Key, "v"); doc_num(&ds, fmt.bprintf(buf[:], "%d", i + (1 if variant && i % 40 == 0 else 0)))
				doc_close(&ds, o, 3, .Object)
				cnt += 1
			}
			if variant {
				// Unique scalar string at the end to exercise `uniqueType`.
				doc_str(&ds, .Value, "tail-marker")
				cnt += 1
			} else {
				doc_str(&ds, .Value, "old-marker")
				cnt += 1
			}
			doc_close(&ds, r, cnt, .Array)
			doc_finalize(&ds)
			return ds
		}

		da := build_objs(N, false)
		db := build_objs(N, true)
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && !r.truncated && !r.too_deep)
		leaf_changes := 0
		for c in r.changes {
			if len(c.path) == 2 {
				leaf_changes += 1
			}
		}
		// 65 modified objects (every 40th of 2600, minus deleted 1200 -> 64) should align to `/idx/v`!
		testing.expectf(t, leaf_changes >= 60, "expected >= 60 leaf /idx/v changes via GumTree recovery, got %d", leaf_changes)

		p, perr := diff.diff_to_patch(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, perr == nil && !p.truncated && !p.too_deep)
		leaf_replaces := 0
		for po in p.ops {
			if po.op == .Replace && strings.has_suffix(po.path, "/v") {
				leaf_replaces += 1
			}
		}
		testing.expectf(t, leaf_replaces >= 60, "expected >= 60 leaf /idx/v replaces, got %d", leaf_replaces)
	}

	// 3. Low-cardinality Histogram fallback (2,600 elements from alphabet {1, 2, 3}) + 150 NaNs (`HIST_PROBE_LIMIT`).
	{
		N :: 2600
		build_low_card :: proc(shift: int) -> Doc_Store {
			ds: Doc_Store
			buf: [16]u8 = ---
			r := doc_open(&ds, .Array)
			for i in 0 ..< N {
				doc_num(&ds, fmt.bprintf(buf[:], "%d", (i + shift) % 3))
			}
			for _ in 0 ..< 150 {
				doc_num(&ds, "NaN")
			}
			doc_close(&ds, r, N + 150, .Array)
			doc_finalize(&ds)
			return ds
		}
		da := build_low_card(0)
		db := build_low_card(1)
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && !r.truncated && !r.too_deep && len(r.changes) > 0)

		p, perr := diff.diff_to_patch(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_patch(&p)
		testing.expect(t, perr == nil && !p.truncated && !p.too_deep && len(p.ops) > 0)
	}

	// 4. Regression: `recover_lcse` multiset child overlap on nested arrays with duplicate elements (`[[1],[9]]` vs `[[1,1,1],[9,9]]` in >64 array).
	{
		build_nested_dups :: proc(dup_count: int) -> Doc_Store {
			ds: Doc_Store
			buf: [16]u8 = ---
			r := doc_open(&ds, .Array)
			for i in 0 ..< 70 {
				inner := doc_open(&ds, .Array)
				n := dup_count if i < 2 else 1
				for _ in 0 ..< n {
					doc_num(&ds, fmt.bprintf(buf[:], "%d", i))
				}
				doc_close(&ds, inner, n, .Array)
			}
			doc_close(&ds, r, 70, .Array)
			doc_finalize(&ds)
			return ds
		}
		da := build_nested_dups(1)
		db := build_nested_dups(3)
		defer doc_store_destroy(&da)
		defer doc_store_destroy(&db)
		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expect(t, err == nil && !r.truncated && len(r.changes) == 4)
	}
}

@(test)
diff_normalized_wide_decimals_equal_and_hash_match :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	long_a := strings.concatenate({"1_000.", strings.repeat("1_234_", 50, context.temp_allocator), "5e500"}, context.temp_allocator)
	long_b := strings.concatenate({"1000.", strings.repeat("1234", 50, context.temp_allocator), "5e500"}, context.temp_allocator)
	defer free_all(context.temp_allocator)

	Pair :: struct {
		a, b: string,
	}
	pairs := [?]Pair{
		{"33e3_3333", "33e33333"},
		{"+1e500", "1e500"},
		{"1_000.5e500", "1000.5e500"},
		{long_a, long_b},
	}

	// Direct equality: each non-plain wide decimal equals its normalized plain decimal form.
	for p in pairs {
		da, db: Doc_Store
		doc_num(&da, p.a, spelling = MOCK_NUM_DECODED)
		doc_finalize(&da)
		defer doc_store_destroy(&da)

		doc_num(&db, p.b, spelling = tape.NUMBER_EXP)
		doc_finalize(&db)
		defer doc_store_destroy(&db)

		r, err := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
		defer diff.destroy_result(&r)
		testing.expectf(t, err == nil && len(r.changes) == 0, "pair (%q vs %q): err=%v changes=%d", p.a, p.b, err, len(r.changes))
	}

	// Hash equality: `.Set` matching hashes each element via `hash_number` and requires equal hashes
	// for every equal pair (reordered so positional equality cannot hide a hash mismatch).
	arr_a, arr_b: Doc_Store
	ra := doc_open(&arr_a, .Array)
	for p in pairs {
		doc_num(&arr_a, p.a, spelling = MOCK_NUM_DECODED)
	}
	doc_close(&arr_a, ra, len(pairs), .Array)
	doc_finalize(&arr_a)
	defer doc_store_destroy(&arr_a)

	rb := doc_open(&arr_b, .Array)
	for i := len(pairs) - 1; i >= 0; i -= 1 {
		doc_num(&arr_b, pairs[i].b, spelling = tape.NUMBER_EXP)
	}
	doc_close(&arr_b, rb, len(pairs), .Array)
	doc_finalize(&arr_b)
	defer doc_store_destroy(&arr_b)

	rs, serr := diff.diff_documents(&arr_a.doc, &arr_b.doc, {arrays = .Set}, alloc)
	defer diff.destroy_result(&rs)
	testing.expectf(t, serr == nil && len(rs.changes) == 0, "set diff err=%v changes=%d", serr, len(rs.changes))
}

@(test)
diff_to_patch_collapses_clashing_key_kinds_by_text :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Object A has string key "1" -> 2 and numeric key 1 -> "j" (same JSON Pointer "/1").
	da: Doc_Store
	ra := doc_open(&da, .Object)
	doc_str(&da, .Key, "1")
	doc_num(&da, "2")
	k1a := doc_num(&da, "1")
	da.nodes[k1a].role = .Key
	doc_str(&da, .Value, "j")
	doc_close(&da, ra, 2, .Object)
	doc_finalize(&da)
	defer doc_store_destroy(&da)

	db, bok := parse_mock_json(`{"e":3,"C":true}`)
	testing.expect(t, bok)
	defer doc_store_destroy(&db)

	// Structural diff keeps typed keys distinct (`"1"` and `1` both removed, `"e"` and `"C"` added).
	dr, derr := diff.diff_documents(&da.doc, &db.doc, {}, alloc)
	defer diff.destroy_result(&dr)
	testing.expect(t, derr == nil && len(dr.changes) == 4)

	// RFC 6902 patch collapses by string key text so "/1" is removed exactly once.
	p1, perr1 := diff.diff_to_patch(&da.doc, &db.doc, {}, alloc)
	defer diff.destroy_patch(&p1)
	testing.expect(t, perr1 == nil && !p1.truncated && !p1.too_deep && !p1.partial)
	rem_1 := 0
	for op in p1.ops {
		if op.op == .Remove && op.path == "/1" {
			rem_1 += 1
		}
	}
	testing.expect_value(t, rem_1, 1)

	// Target with numeric key 1 -> "j" followed by string key "1" -> 2 resolves to 2 (.Last).
	dc, cok := parse_mock_json(`{"1":"x"}`)
	testing.expect(t, cok)
	defer doc_store_destroy(&dc)

	dd: Doc_Store
	rd := doc_open(&dd, .Object)
	k1d := doc_num(&dd, "1")
	dd.nodes[k1d].role = .Key
	doc_str(&dd, .Value, "j")
	doc_str(&dd, .Key, "1")
	doc_num(&dd, "2")
	doc_close(&dd, rd, 2, .Object)
	doc_finalize(&dd)
	defer doc_store_destroy(&dd)

	p2, perr2 := diff.diff_to_patch(&dc.doc, &dd.doc, {}, alloc)
	defer diff.destroy_patch(&p2)
	testing.expect(t, perr2 == nil && len(p2.ops) == 1)
	if len(p2.ops) == 1 {
		testing.expect_value(t, p2.ops[0].op, diff.Patch_Op_Kind.Replace)
		testing.expect_value(t, p2.ops[0].path, "/1")
		n, nok := tape.node_number(p2.ops[0].doc, p2.ops[0].node)
		testing.expect(t, nok && n.kind == .Int && i64(n.bits) == 2)
	}
}
