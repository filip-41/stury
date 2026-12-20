package diff_test

import "core:testing"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:testkit/util"

@(test)
nodes_equal_and_align_arrays :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	a, aok := parse_mock_json(`{"x":1,"y":{"b":2,"a":3},"arr":[1,2,3],"objs":[{"id":"a","v":1},{"id":"b","v":2}]}`)
	defer doc_store_destroy(&a)
	testing.expect(t, aok)
	b, bok := parse_mock_json(`{"x":1.0,"y":{"a":3,"b":2},"arr":[1,99,2,3,4],"objs":[{"id":"b","v":2},{"id":"c","v":3},{"id":"a","v":9}]}`)
	defer doc_store_destroy(&b)
	testing.expect(t, bok)

	ra := tape.Reader{doc = &a.doc}
	rb := tape.Reader{doc = &b.doc}

	// Equal scalars (1 == 1.0) and key-order-independent objects.
	xa, _ := tape.member(ra, tape.ROOT, "x")
	xb, _ := tape.member(rb, tape.ROOT, "x")
	eq_x, err_x := diff.nodes_equal(&a.doc, &b.doc, xa, xb, {}, alloc)
	testing.expect_value(t, err_x, nil)
	testing.expect(t, eq_x)

	ya, _ := tape.member(ra, tape.ROOT, "y")
	yb, _ := tape.member(rb, tape.ROOT, "y")
	eq_y, err_y := diff.nodes_equal(&a.doc, &b.doc, ya, yb, {}, alloc)
	testing.expect_value(t, err_y, nil)
	testing.expect(t, eq_y)

	// Whole roots differ.
	eq_r, err_r := diff.nodes_equal(&a.doc, &b.doc, tape.ROOT, tape.ROOT, {}, alloc)
	testing.expect_value(t, err_r, nil)
	testing.expect(t, !eq_r)

	// Sequence alignment preserves matching elements across insertions.
	aa, _ := tape.member(ra, tape.ROOT, "arr")
	ab, _ := tape.member(rb, tape.ROOT, "arr")
	pb, pa, aok2, aerr := diff.align_arrays(&a.doc, &b.doc, aa, ab, {}, alloc)
	testing.expect_value(t, aerr, nil)
	testing.expect(t, aok2)
	defer delete(pb, alloc)
	defer delete(pa, alloc)
	testing.expect_value(t, pb[0], 0)
	testing.expect_value(t, pb[1], 2)
	testing.expect_value(t, pb[2], 3)
	testing.expect_value(t, pa[1], -1)
	testing.expect_value(t, pa[4], -1)

	// Reusable Pair shares hashes/indexes across calls.
	pair: diff.Pair
	testing.expect_value(t, diff.pair_init(&pair, &a.doc, &b.doc, {}, alloc), nil)
	defer diff.pair_destroy(&pair)
	peq_x, perr_x := diff.pair_nodes_equal(&pair, xa, xb)
	testing.expect_value(t, perr_x, nil)
	testing.expect(t, peq_x)
	peq_y, perr_y := diff.pair_nodes_equal(&pair, ya, yb)
	testing.expect_value(t, perr_y, nil)
	testing.expect(t, peq_y)
	kpb, kpa, kok, kerr := diff.pair_align_arrays(&pair, aa, ab, alloc)
	testing.expect_value(t, kerr, nil)
	testing.expect(t, kok)
	defer delete(kpb, alloc)
	defer delete(kpa, alloc)
	testing.expect_value(t, kpb[0], 0)
	testing.expect_value(t, kpb[2], 3)
}
