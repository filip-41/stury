package typed_tests

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import testkit "stury:testkit/util"

@(private = "file")
TAG :: struct {
	code: string `json:"code"`,
	rank: i64    `json:"rank"`,
}

@(private = "file")
Payload :: union {
	i64,
	string,
	bool,
}

@(private = "file")
Aligned_Cell :: struct #align (128) {
	v: i64    `json:"v"`,
	s: string `json:"s"`,
}

@(private = "file")
Rich_Item :: struct {
	id:     i64            `json:"id"`,
	name:   string         `json:"name"`,
	note:   string         `json:"note"`,
	active: bool           `json:"active"`,
	score:  f64            `json:"score"`,
	opt:    Maybe(i64)     `json:"opt"`,
	tag:    ^TAG           `json:"tag"`,
	val:    Payload        `json:"val"`,
	pair:   [2]i64         `json:"pair"`,
	labels: []string       `json:"labels"`,
	counts: map[string]i64 `json:"counts"`,
}

@(private = "file")
Envelope :: struct {
	version: i64            `json:"version"`,
	service: string         `json:"service"`,
	node:    ^TAG           `json:"node"`,
	kv:      map[string]i64 `json:"kv"`,
	items:   []Rich_Item    `json:"items"`,
	extra:   []Rich_Item    `json:"extra"`,
	tail:    i64            `json:"tail"`,
}

@(private = "file")
Dsv_Row :: struct {
	id:    i64    `csv:"id"`,
	name:  string `csv:"name"`,
	score: f64    `csv:"score"`,
	ok:    bool   `csv:"ok"`,
	note:  string `csv:"note"`,
}

@(private = "file")
Dsv_Pos :: struct {
	id:    i64,
	name:  string,
	score: f64,
	ok:    bool,
}

@(private = "file")
Wide_Dsv :: struct {
	c00, c01, c02, c03, c04, c05, c06, c07, c08, c09: i64,
	c10, c11, c12, c13, c14, c15, c16, c17, c18, c19: i64,
	c20, c21, c22, c23, c24, c25, c26, c27, c28, c29: i64,
	c30, c31, c32, c33, c34, c35, c36, c37, c38, c39: i64,
	c40, c41, c42, c43, c44, c45, c46, c47, c48, c49: i64,
	c50, c51, c52, c53, c54, c55, c56, c57, c58, c59: i64,
	c60, c61, c62, c63, c64, c65, c66, c67, c68, c69: string,
}

@(private = "file")
Chain_Node :: struct {
	v:    i64         `json:"v"`,
	next: ^Chain_Node `json:"next"`,
}

@(private = "file")
Wide65 :: struct {
	f00, f01, f02, f03, f04, f05, f06, f07, f08, f09: i64,
	f10, f11, f12, f13, f14, f15, f16, f17, f18, f19: i64,
	f20, f21, f22, f23, f24, f25, f26, f27, f28, f29: i64,
	f30, f31, f32, f33, f34, f35, f36, f37, f38, f39: i64,
	f40, f41, f42, f43, f44, f45, f46, f47, f48, f49: i64,
	f50, f51, f52, f53, f54, f55, f56, f57, f58, f59: i64,
	f60, f61, f62, f63, f64:                          string,
	chain:                                            ^Chain_Node,
}

@(private = "file")
tag_equal :: proc(a, b: ^TAG) -> bool {
	if a == nil || b == nil {
		return a == b
	}
	return a.code == b.code && a.rank == b.rank
}

@(private = "file")
payload_equal :: proc(a, b: Payload) -> bool {
	switch va in a {
	case i64:
		vb, ok := b.(i64)
		return ok && va == vb
	case string:
		vb, ok := b.(string)
		return ok && va == vb
	case bool:
		vb, ok := b.(bool)
		return ok && va == vb
	}
	return b == nil
}

@(private = "file")
rich_equal :: proc(a, b: []Rich_Item) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x.id != y.id || x.name != y.name || x.note != y.note || x.active != y.active || x.score != y.score {
			return false
		}
		if x.opt != y.opt || !tag_equal(x.tag, y.tag) || !payload_equal(x.val, y.val) || x.pair != y.pair {
			return false
		}
		if len(x.labels) != len(y.labels) || len(x.counts) != len(y.counts) {
			return false
		}
		for j in 0 ..< len(x.labels) {
			if x.labels[j] != y.labels[j] {
				return false
			}
		}
		for k, v in x.counts {
			bv, found := y.counts[k]
			if !found || bv != v {
				return false
			}
		}
	}
	return true
}

@(private = "file")
free_rich_list :: proc(items: []Rich_Item, borrow: bool, a: runtime.Allocator) {
	for it in items {
		if !borrow {
			delete(it.name, a)
			for lb in it.labels {
				delete(lb, a)
			}
			if s, ok := it.val.(string); ok {
				delete(s, a)
			}
			for k in it.counts {
				delete(k, a)
			}
		}
		if it.tag != nil {
			if !borrow {
				delete(it.tag.code, a)
			}
			free(it.tag, a)
		}
		delete(it.note, a)
		delete(it.labels, a)
		delete(it.counts)
	}
	delete(items, a)
}

@(private = "file")
make_rich_json :: proc(count: int, comments: bool, envelope: bool, with_dups: bool, allocator := context.allocator) -> []u8 {
	b := strings.builder_make(0, count * 220, allocator)
	if envelope {
		if comments {
			strings.write_string(&b, "/* prefix comment */\n")
		}
		strings.write_string(&b, `{"version":7,"service":"edge","node":{"code":"p0","rank":11},"kv":{"a":1,"b":2},"items":[`)
	} else {
		strings.write_byte(&b, '[')
	}
	for i in 0 ..< count {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		if comments && i % 40 == 0 {
			strings.write_string(&b, " /* inline */ ")
		}
		dup := `,"id":999999` if with_dups && i % 13 == 0 else ""
		switch i % 3 {
		case 0:
			fmt.sbprintf(&b, `{{"id":%d,"name":"row-%d","note":"n\t%d","active":%v,"score":%d.25,"opt":%d,"tag":{{"code":"tg","rank":%d}},"val":"v-%d","pair":[%d,%d],"labels":["l1","l2"],"counts":{{"x":%d}}%s}}`,
				i, i, i, i % 2 == 0, i % 50, i, i % 7, i, i, i + 1, i, dup)
		case 1:
			fmt.sbprintf(&b, `{{"id":%d,"name":"row-%d","note":"n\t%d","active":%v,"score":%d.75,"opt":null,"tag":null,"val":%d,"pair":[%d,%d],"labels":[],"counts":{{"y":%d}}%s}}`,
				i, i, i, i % 2 == 0, i % 50, i * 2, i, i + 2, i, dup)
		case:
			fmt.sbprintf(&b, `{{"id":%d,"name":"row-%d","note":"n\t%d","active":%v,"score":%d.5,"opt":%d,"tag":{{"code":"tc","rank":3}},"val":%v,"pair":[%d,%d],"labels":["z"],"counts":{{"z":%d}}%s}}`,
				i, i, i, i % 2 == 0, i % 50, i + 3, i % 2 == 0, i, i + 3, i, dup)
		}
	}
	if envelope {
		strings.write_string(&b, `],"extra":[],"tail":42}`)
	} else {
		strings.write_byte(&b, ']')
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
make_large_csv :: proc(rows: int, sep: u8, no_trailing_nl: bool, with_header: bool, allocator := context.allocator) -> []u8 {
	sep_s := "\t" if sep == '\t' else ","
	b := strings.builder_make(0, rows * 64, allocator)
	if with_header {
		fmt.sbprintf(&b, "id%sname%sscore%sok%snote\n", sep_s, sep_s, sep_s, sep_s)
	}
	for i in 0 ..< rows {
		if i > 0 {
			strings.write_byte(&b, '\n')
		}
		if sep == ',' && i % 15 == 0 {
			if with_header {
				fmt.sbprintf(&b, "%d,\"q\"\"%d\"\"\",%d.25,%v,\"l1\nl2\"", i, i, i % 100, i % 2 == 0)
			} else {
				fmt.sbprintf(&b, "%d,\"q\"\"%d\"\"\",%d.25,%v", i, i, i % 100, i % 2 == 0)
			}
		} else if with_header {
			fmt.sbprintf(&b, "%d%srow-%d%s%d.5%s%v%snote-%d", i, sep_s, i, sep_s, i % 100, sep_s, i % 2 == 0, sep_s, i)
		} else {
			fmt.sbprintf(&b, "%d%srow-%d%s%d.5%s%v", i, sep_s, i, sep_s, i % 100, sep_s, i % 2 == 0)
		}
	}
	if !no_trailing_nl {
		strings.write_byte(&b, '\n')
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
make_wide_csv :: proc(rows: int, allocator := context.allocator) -> []u8 {
	b := strings.builder_make(0, rows * 256, allocator)
	for c in 0 ..< 70 {
		if c > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, "c%02d", c)
	}
	strings.write_byte(&b, '\n')
	for r in 0 ..< rows {
		for c in 0 ..< 70 {
			if c > 0 {
				strings.write_byte(&b, ',')
			}
			if c < 60 {
				fmt.sbprintf(&b, "%d", r + c)
			} else {
				fmt.sbprintf(&b, "s-%d-%d", r, c)
			}
		}
		strings.write_byte(&b, '\n')
	}
	return transmute([]u8)strings.to_string(b)
}

// Verifies parallel spine unmarshal across thread counts {1, 2, 4, 18}, root & nested spine, dynamic arrays,
// pre-made vs one-shot plans, borrow/copy, and all duplicate policies.
@(test)
typed_parallel_spine_specs_and_threads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for comments in ([]bool{false, true}) {
		root_src := make_rich_json(1200, comments, false, true)
		defer delete(root_src)
		env_src := make_rich_json(1200, comments, true, false)
		defer delete(env_src)
		env_dups_src := make_rich_json(1200, comments, true, true)
		defer delete(env_dups_src)

		ref_va: virtual.Arena
		_ = virtual.arena_init_growing(&ref_va)
		defer virtual.arena_destroy(&ref_va)
		ref_a := virtual.arena_allocator(&ref_va)

		for dups in ([]tape.Duplicates{.Last, .First, .Refuse}) {
			want_root: []Rich_Item
			serr_r := mock_json_unmarshal(root_src, &want_root, {}, {dups = dups}, ref_a)
			want_env: Envelope
			s_env_src := env_dups_src if dups == .Refuse else env_src
			serr_e := mock_json_unmarshal(s_env_src, &want_env, {}, {dups = dups}, ref_a)

			root_plan, rerr := typed.plan_make([]Rich_Item, "json")
			testing.expect(t, rerr == nil)
			defer typed.plan_destroy(&root_plan)

			for workers in ([]int{1, 2, 4, 18}) {
				mr: Mock_Runner
				runner := mock_runner_init(&mr, workers)

				for borrow in ([]bool{false, true}) {
					va: virtual.Arena
					_ = virtual.arena_init_growing(&va)
					defer virtual.arena_destroy(&va)
					alloc := virtual.arena_allocator(&va)

					got_root: [dynamic]Rich_Item
					perr_r := mock_json_unmarshal(root_src, &got_root, {borrow_strings = borrow}, {runner = &runner, dups = dups}, alloc)
					testing.expectf(t, perr_r == serr_r, "c=%v dups=%v w=%d borrow=%v root err=%v vs %v", comments, dups, workers, borrow, perr_r, serr_r)
					if serr_r == nil {
						testing.expectf(t, rich_equal(got_root[:], want_root), "c=%v dups=%v w=%d borrow=%v root mismatch", comments, dups, workers, borrow)
					}

					if workers == 18 {
						got_p: []Rich_Item
						perr_p := mock_json_unmarshal(root_src, &got_p, {borrow_strings = borrow, plan = &root_plan}, {runner = &runner, dups = dups}, alloc)
						testing.expectf(t, perr_p == serr_r && (serr_r != nil || rich_equal(got_p, want_root)), "c=%v dups=%v plan root mismatch", comments, dups)
					}

					got_env: Envelope
					perr_e := mock_json_unmarshal(s_env_src, &got_env, {borrow_strings = borrow}, {runner = &runner, dups = dups}, alloc)
					testing.expectf(t, perr_e == serr_e, "c=%v dups=%v w=%d borrow=%v env err=%v vs %v", comments, dups, workers, borrow, perr_e, serr_e)
					if serr_e == nil {
						testing.expectf(t, got_env.version == want_env.version && got_env.tail == want_env.tail && rich_equal(got_env.items, want_env.items),
							"c=%v dups=%v w=%d env mismatch", comments, dups, workers)
					}
				}
			}
		}
	}
}

// Verifies `read_parallel_list` with `Cells_Reader` (CSV/TSV, dynamic arrays, no trailing LF, positional rows,
// `[][]string`, wide >=64 cols, non-list fallback) across 1/2/4/18 threads.
@(test)
typed_parallel_cells_list_variants :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for sep in ([]u8{',', '\t'}) {
		src_eof := make_large_csv(4000, sep, true, true)
		defer delete(src_eof)
		ref_va: virtual.Arena
		_ = virtual.arena_init_growing(&ref_va)
		defer virtual.arena_destroy(&ref_va)
		ref_a := virtual.arena_allocator(&ref_va)

		want: []Dsv_Row
		testing.expect(t, mock_dsv_unmarshal(src_eof, &want, sep, false, allocator = ref_a) == nil)
		testing.expectf(t, len(want) == 4000, "sep=%v len=%d", sep, len(want))

		src_pos := make_large_csv(4500, sep, true, false)
		defer delete(src_pos)
		want_pos: []Dsv_Pos
		testing.expect(t, mock_dsv_unmarshal(src_pos, &want_pos, sep, true, allocator = ref_a) == nil)

		want_cells: [][]string
		testing.expect(t, mock_dsv_unmarshal(src_pos, &want_cells, sep, true, allocator = ref_a) == nil)

		for workers in ([]int{1, 2, 4, 18}) {
			mr: Mock_Runner
			runner := mock_runner_init(&mr, workers)

			va: virtual.Arena
			_ = virtual.arena_init_growing(&va)
			defer virtual.arena_destroy(&va)
			a := virtual.arena_allocator(&va)

			got_dyn: [dynamic]Dsv_Row
			err := mock_dsv_unmarshal(src_eof, &got_dyn, sep, false, {borrow_strings = workers % 2 == 0}, {runner = &runner}, a)
			testing.expectf(t, err == nil && len(got_dyn) == len(want) && got_dyn[len(got_dyn) - 1] == want[len(want) - 1],
				"sep=%v w=%d dyn err=%v len=%d", sep, workers, err, len(got_dyn))

			got_pos: []Dsv_Pos
			perr := mock_dsv_unmarshal(src_pos, &got_pos, sep, true, {}, {runner = &runner}, a)
			testing.expectf(t, perr == nil && len(got_pos) == len(want_pos) && got_pos[len(got_pos) - 1] == want_pos[len(want_pos) - 1],
				"sep=%v w=%d pos err=%v", sep, workers, perr)

			got_cells: [][]string
			cerr := mock_dsv_unmarshal(src_pos, &got_cells, sep, true, {borrow_strings = true}, {runner = &runner}, a)
			testing.expectf(t, cerr == nil && len(got_cells) == len(want_cells) && len(got_cells[0]) == 4,
				"sep=%v w=%d cells err=%v", sep, workers, cerr)
		}
	}

	// Wide CSV (>= 64 columns) + non-list target (`Dsv_Row`).
	{
		wide_src := make_wide_csv(1200)
		defer delete(wide_src)
		mr: Mock_Runner
		runner := mock_runner_init(&mr, 4)

		ref_va, par_va: virtual.Arena
		_ = virtual.arena_init_growing(&ref_va)
		_ = virtual.arena_init_growing(&par_va)
		defer virtual.arena_destroy(&ref_va)
		defer virtual.arena_destroy(&par_va)

		want_w, got_w: []Wide_Dsv
		testing.expect(t, mock_dsv_unmarshal(wide_src, &want_w, allocator = virtual.arena_allocator(&ref_va)) == nil)
		testing.expect(t, mock_dsv_unmarshal(wide_src, &got_w, opts = {runner = &runner}, allocator = virtual.arena_allocator(&par_va)) == nil)
		testing.expectf(t, len(got_w) == len(want_w) && got_w[0].c69 == want_w[0].c69 && got_w[len(got_w) - 1] == want_w[len(want_w) - 1], "wide csv mismatch")

		multi_row := make_large_csv(10, ',', false, true)
		defer delete(multi_row)
		one_row, s_one: Dsv_Row
		serr := mock_dsv_unmarshal(multi_row, &s_one, allocator = virtual.arena_allocator(&ref_va))
		perr := mock_dsv_unmarshal(multi_row, &one_row, opts = {runner = &runner}, allocator = virtual.arena_allocator(&par_va))
		testing.expectf(t, perr == serr && perr != nil, "non-list dsv: perr=%v serr=%v", perr, serr)
	}
}

// Audits allocator classifications, shared `opts.scratch == caller` (`mem.Arena`), wide structs (>61 fields),
// deep nesting (>64 frames), high alignment (>=128B), Tracking/Scratch/Stack/Mutex/unknown fallback, and `.Direct` leaks.
@(test)
typed_parallel_ruling8_allocators_and_shared_scratch :: proc(t: ^testing.T) {
	testkit.deadline(t)

	heap := runtime.heap_allocator()
	testing.expect(t, typed.parallel_alloc_class(heap, {}) == .Direct)
	testing.expect(t, typed.parallel_alloc_class(heap, {budget = {memory = 1 << 20}}) == .Serial)
	testing.expect(t, typed.parallel_alloc_class(context.temp_allocator, {}) == .Blocks)

	va: virtual.Arena
	_ = virtual.arena_init_growing(&va)
	defer virtual.arena_destroy(&va)
	testing.expect(t, typed.parallel_alloc_class(virtual.arena_allocator(&va), {}) == .Blocks)

	da: mem.Dynamic_Arena
	mem.dynamic_arena_init(&da)
	defer mem.dynamic_arena_destroy(&da)
	testing.expect(t, typed.parallel_alloc_class(mem.dynamic_arena_allocator(&da), {}) == .Blocks)

	ma_buf := make([]u8, 8 << 20)
	defer delete(ma_buf)
	ma: mem.Arena
	mem.arena_init(&ma, ma_buf)
	ma_alloc := mem.arena_allocator(&ma)
	testing.expect(t, typed.parallel_alloc_class(ma_alloc, {}) == .Blocks)
	testing.expect(t, typed.parallel_alloc_class(ma_alloc, {budget = {memory = 64 << 10}}) == .Serial)

	scr: mem.Scratch_Allocator
	_ = mem.scratch_allocator_init(&scr, 16 << 20)
	defer mem.scratch_allocator_destroy(&scr)
	testing.expect(t, typed.parallel_alloc_class(mem.scratch_allocator(&scr), {}) == .Serial)

	stk_buf := make([]u8, 16 << 20)
	defer delete(stk_buf)
	stk: mem.Stack
	mem.stack_init(&stk, stk_buf)
	testing.expect(t, typed.parallel_alloc_class(mem.stack_allocator(&stk), {}) == .Serial)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, heap)
	defer mem.tracking_allocator_destroy(&track)
	testing.expect(t, typed.parallel_alloc_class(mem.tracking_allocator(&track), {}) == .Serial)

	mtx: mem.Mutex_Allocator
	mem.mutex_allocator_init(&mtx, heap)
	testing.expect(t, typed.parallel_alloc_class(mem.mutex_allocator(&mtx), {}) == .Serial)

	testing.expect(t, typed.parallel_alloc_class(testkit.unknown_allocator(), {}) == .Serial)
	uf := testkit.Failing{backing = heap, fail_at = -1}
	ua := testkit.failing_allocator(&uf)
	testing.expect(t, typed.parallel_alloc_class(ua, {}) == .Serial)

	// Payload combining deep skipped prefix, >70-level element chain (`frames_grow`), and 66-field struct (`seen_start_wide`).
	Wide65_Doc :: struct {
		items: []Wide65 `json:"items"`,
	}
	w65_b := strings.builder_make()
	defer strings.builder_destroy(&w65_b)
	strings.write_string(&w65_b, `{"walk_skip":`)
	for _ in 0 ..< 120 {
		strings.write_byte(&w65_b, '[')
	}
	strings.write_byte(&w65_b, '1')
	for _ in 0 ..< 120 {
		strings.write_byte(&w65_b, ']')
	}
	strings.write_string(&w65_b, `,"items":[`)
	for i in 0 ..< 1200 {
		if i > 0 {
			strings.write_byte(&w65_b, ',')
		}
		fmt.sbprintf(&w65_b, `{{"f64":"v-%d","f32":%d,"f00":%d`, i, i + 1, i)
		if i % 64 == 0 {
			strings.write_string(&w65_b, `,"chain":{"v":1`)
			for _ in 0 ..< 70 {
				strings.write_string(&w65_b, `,"next":{"v":2`)
			}
			for _ in 0 ..< 71 {
				strings.write_byte(&w65_b, '}')
			}
		}
		strings.write_byte(&w65_b, '}')
	}
	strings.write_string(&w65_b, `]}`)
	w65_src := transmute([]u8)strings.to_string(w65_b)

	for workers in ([]int{4, 18}) {
		mr: Mock_Runner
		runner := mock_runner_init(&mr, workers)

		for lim in ([]u64{0, 8 << 20}) {
			mem.arena_free_all(&ma)
			doc: Wide65_Doc
			err := mock_json_unmarshal(w65_src, &doc, {}, {runner = &runner, scratch = ma_alloc, budget = {memory = lim}}, ma_alloc)
			testing.expectf(t, err == nil && len(doc.items) == 1200 && doc.items[1199].f64 == "v-1199" && doc.items[1199].f00 == 1199,
				"shared arena w=%d lim=%d: err=%v len=%d", workers, lim, err, len(doc.items))
		}
	}

	rich_src := make_rich_json(1200, false, true, false)
	defer delete(rich_src)
	mr: Mock_Runner
	runner := mock_runner_init(&mr, 4)

	{
		doc: Envelope
		err := mock_json_unmarshal(rich_src, &doc, {borrow_strings = true}, {runner = &runner}, mem.dynamic_arena_allocator(&da))
		testing.expectf(t, err == nil && len(doc.items) == 1200, "Dynamic_Arena err=%v", err)
	}
	{
		doc: Envelope
		err := mock_json_unmarshal(rich_src, &doc, {borrow_strings = true}, {runner = &runner}, mem.scratch_allocator(&scr))
		testing.expectf(t, err == nil && len(doc.items) == 1200, "Scratch err=%v", err)
	}
	{
		doc: Envelope
		err := mock_json_unmarshal(rich_src, &doc, {borrow_strings = true}, {runner = &runner}, mem.stack_allocator(&stk))
		testing.expectf(t, err == nil && len(doc.items) == 1200, "Stack err=%v", err)
	}
	{
		doc: Envelope
		err := mock_json_unmarshal(rich_src, &doc, {borrow_strings = true}, {runner = &runner, budget = {memory = 32 << 20}}, mem.tracking_allocator(&track))
		testing.expectf(t, err == nil && len(doc.items) == 1200, "Tracking err=%v", err)
		if doc.node != nil {
			free(doc.node, mem.tracking_allocator(&track))
		}
		delete(doc.kv)
		free_rich_list(doc.items, true, mem.tracking_allocator(&track))
		delete(doc.extra, mem.tracking_allocator(&track))
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "Tracking leaks=%d", len(track.allocation_map))
	}
	{
		doc: Envelope
		err := mock_json_unmarshal(rich_src, &doc, {borrow_strings = true}, {runner = &runner}, mem.mutex_allocator(&mtx))
		testing.expectf(t, err == nil && len(doc.items) == 1200, "Mutex err=%v", err)
		if doc.node != nil {
			free(doc.node, mem.mutex_allocator(&mtx))
		}
		delete(doc.kv)
		free_rich_list(doc.items, true, mem.mutex_allocator(&mtx))
		delete(doc.extra, mem.mutex_allocator(&mtx))
	}
	{
		doc: Envelope
		err := mock_json_unmarshal(rich_src, &doc, {borrow_strings = true}, {runner = &runner}, ua)
		testing.expectf(t, err == nil && len(doc.items) == 1200, "Unknown err=%v", err)
		if doc.node != nil {
			free(doc.node, ua)
		}
		delete(doc.kv)
		free_rich_list(doc.items, true, ua)
		delete(doc.extra, ua)
	}

	// Aligned struct (> 64 bytes alignment -> verifies `worker_block_grow` alignment).
	{
		ab := strings.builder_make()
		defer strings.builder_destroy(&ab)
		strings.write_byte(&ab, '[')
		for i in 0 ..< 2000 {
			if i > 0 {
				strings.write_byte(&ab, ',')
			}
			fmt.sbprintf(&ab, `{{"v":%d,"s":"aligned-%d"}}`, i, i)
		}
		strings.write_byte(&ab, ']')
		asrc := transmute([]u8)strings.to_string(ab)

		mem.arena_free_all(&ma)
		cells: []Aligned_Cell
		err := mock_json_unmarshal(asrc, &cells, {}, {runner = &runner}, ma_alloc)
		testing.expectf(t, err == nil && len(cells) == 2000, "aligned err=%v len=%d", err, len(cells))
		testing.expectf(t, uintptr(raw_data(cells)) % 128 == 0, "slice alignment not 128: %p", raw_data(cells))
	}
}

// Tests caller-filled target preservation (`^Struct`, `map[string]i64`, `[]T`) across ALL duplicate policies,
// mid-chunk faults, suffix faults, `.Direct` mixed borrow/escape cleanup, and fresh-budget serial fallback!
@(test)
typed_parallel_target_preservation_and_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := make_rich_json(1600, false, true, false)
	defer delete(src)

	mr: Mock_Runner
	runner := mock_runner_init(&mr, 4)

	tail_idx := strings.last_index(string(src), `"tail":42}`)
	testing.expect(t, tail_idx > 0)
	bad_suf := make([]u8, tail_idx + len(`"tail":"bad"}`))
	defer delete(bad_suf)
	copy(bad_suf, src[:tail_idx])
	copy(bad_suf[tail_idx:], `"tail":"bad"}`)

	bad_mid := make([]u8, len(src))
	defer delete(bad_mid)
	copy(bad_mid, src)
	mid_idx := strings.index(string(bad_mid[len(bad_mid) / 2:]), `"score":`) + len(bad_mid) / 2
	bad_mid[mid_idx + 8] = '"'
	bad_mid[mid_idx + 9] = 'x'
	bad_mid[mid_idx + 10] = '"'

	for dups in ([]tape.Duplicates{.Last, .First, .Refuse}) {
		for bad_case in ([][]u8{bad_mid, bad_suf}) {
			s_va, p_va: virtual.Arena
			_ = virtual.arena_init_growing(&s_va)
			_ = virtual.arena_init_growing(&p_va)
			defer virtual.arena_destroy(&s_va)
			defer virtual.arena_destroy(&p_va)
			sa := virtual.arena_allocator(&s_va)
			pa := virtual.arena_allocator(&p_va)

			init_env :: proc(a: runtime.Allocator) -> Envelope {
				nd := new(TAG, a)
				nd^ = {code = "orig-code", rank = 777}
				kv := make(map[string]i64, a)
				kv["keep"] = 55
				it := make([]Rich_Item, 1, a)
				it[0] = {id = 999, name = "orig-item", note = "keep"}
				return {version = 100, service = "orig-svc", node = nd, kv = kv, items = it, tail = 888}
			}

			s_tgt := init_env(sa)
			p_tgt := init_env(pa)
			s_path, p_path: [dynamic]tape.Step
			defer delete(s_path)
			defer delete(p_path)

			serr := mock_json_unmarshal(bad_case, &s_tgt, {path = &s_path}, {dups = dups}, sa)
			perr := mock_json_unmarshal(bad_case, &p_tgt, {path = &p_path}, {dups = dups, runner = &runner}, pa)
			testing.expectf(t, serr != nil && perr == serr && len(p_path) == len(s_path),
				"dups=%v err/path mismatch: perr=%v serr=%v p=%v s=%v", dups, perr, serr, p_path, s_path)
			testing.expectf(t, p_tgt.tail == s_tgt.tail && p_tgt.version == s_tgt.version && p_tgt.service == s_tgt.service && rich_equal(p_tgt.items, s_tgt.items),
				"dups=%v scalar/slice mismatch: p=(tail=%d,len=%d) s=(tail=%d,len=%d)", dups, p_tgt.tail, len(p_tgt.items), s_tgt.tail, len(s_tgt.items))
			testing.expectf(t, p_tgt.node != nil && p_tgt.node.code == s_tgt.node.code && p_tgt.node.rank == s_tgt.node.rank,
				"dups=%v node mismatch: p=%v s=%v", dups, p_tgt.node^, s_tgt.node^)
			testing.expectf(t, len(p_tgt.kv) == len(s_tgt.kv) && p_tgt.kv["keep"] == s_tgt.kv["keep"] && p_tgt.kv["a"] == s_tgt.kv["a"],
				"dups=%v kv mismatch: p=%v s=%v", dups, p_tgt.kv, s_tgt.kv)
		}

		// `.Direct` heap target preservation with mixed borrowed & escaped strings under `borrow = true` + suffix failure!
		heap := runtime.heap_allocator()
		h_tgt := Envelope{
			node = new(TAG, heap),
			kv   = make(map[string]i64, heap),
			tail = 321,
		}
		h_tgt.node^ = {code = "h", rank = 9}
		h_tgt.kv["hk"] = 12
		herr := mock_json_unmarshal(bad_suf, &h_tgt, {borrow_strings = true}, {dups = dups, runner = &runner}, heap)
		testing.expectf(t, herr != nil && h_tgt.tail == 321 && h_tgt.node != nil && h_tgt.node.code == "p0" && h_tgt.kv["hk"] == 12 && h_tgt.kv["a"] == 1,
			"direct heap dups=%v err=%v", dups, herr)
		free(h_tgt.node, heap)
		delete(h_tgt.kv)
		free_rich_list(h_tgt.items, true, heap)
		delete(h_tgt.extra, heap)
	}

	// Fresh-budget guarantee: parallel consumes blocks up to tight limit -> serial retry still sees FULL fresh `Budget.memory`.
	{
		va_s, va_p: virtual.Arena
		_ = virtual.arena_init_growing(&va_s)
		_ = virtual.arena_init_growing(&va_p)
		defer virtual.arena_destroy(&va_s)
		defer virtual.arena_destroy(&va_p)

		for lim in ([]u64{1024, 150 << 10, 400 << 10, 2 << 20, 32 << 20}) {
			s_env, p_env: Envelope
			serr := mock_json_unmarshal(src, &s_env, {}, {budget = {memory = lim}}, virtual.arena_allocator(&va_s))
			perr := mock_json_unmarshal(src, &p_env, {}, {budget = {memory = lim}, runner = &runner}, virtual.arena_allocator(&va_p))
			testing.expectf(t, perr == serr, "budget %d valid: perr=%v serr=%v", lim, perr, serr)

			sb_env, pb_env: Envelope
			sberr := mock_json_unmarshal(bad_suf, &sb_env, {}, {budget = {memory = lim}}, virtual.arena_allocator(&va_s))
			pberr := mock_json_unmarshal(bad_suf, &pb_env, {}, {budget = {memory = lim}, runner = &runner}, virtual.arena_allocator(&va_p))
			testing.expectf(t, pberr == sberr, "budget %d bad_suf: perr=%v serr=%v", lim, pberr, sberr)
		}
	}
}

// Seeded randomized fuzz parity between serial and parallel (text spine & CSV cells) across random thread counts & faults.
@(test)
typed_parallel_seeded_fuzz_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	state: rand.Default_Random_State
	context.random_generator = testkit.seeded(t, &state, 0x0C_F022)

	rounds := testkit.rounds(3)
	worker_counts := [4]int{1, 2, 4, 18}
	for round in 0 ..< rounds {
		workers := worker_counts[rand.int_max(4)]
		mr: Mock_Runner
		runner := mock_runner_init(&mr, workers)

		va_s, va_p: virtual.Arena
		_ = virtual.arena_init_growing(&va_s)
		_ = virtual.arena_init_growing(&va_p)
		defer virtual.arena_destroy(&va_s)
		defer virtual.arena_destroy(&va_p)
		sa := virtual.arena_allocator(&va_s)
		pa := virtual.arena_allocator(&va_p)

		env := rand.int_max(2) == 1
		jsrc := make_rich_json(1000, false, env, false)
		defer delete(jsrc)
		if round % 2 == 1 {
			pos := rand.int_max(len(jsrc) - 1)
			jsrc[pos] = '@'
		}
		if env {
			sd, pd: Envelope
			se := mock_json_unmarshal(jsrc, &sd, {}, {}, sa)
			pe := mock_json_unmarshal(jsrc, &pd, {}, {runner = &runner}, pa)
			testing.expectf(t, pe == se, "fuzz json env round=%d w=%d: pe=%v se=%v", round, workers, pe, se)
			if se == nil {
				testing.expectf(t, rich_equal(pd.items, sd.items), "fuzz json env items round=%d", round)
			}
		} else {
			sd, pd: []Rich_Item
			se := mock_json_unmarshal(jsrc, &sd, {}, {}, sa)
			pe := mock_json_unmarshal(jsrc, &pd, {}, {runner = &runner}, pa)
			testing.expectf(t, pe == se, "fuzz json root round=%d w=%d: pe=%v se=%v", round, workers, pe, se)
			if se == nil {
				testing.expectf(t, rich_equal(pd, sd), "fuzz json root items round=%d", round)
			}
		}

		csrc := make_large_csv(3000, ',', round % 2 == 0, true)
		defer delete(csrc)
		if round % 2 == 1 && len(csrc) > 200 {
			p := 100 + rand.int_max(len(csrc) - 150)
			csrc[p] = '"'
		}
		sc, pc: []Dsv_Row
		cse := mock_dsv_unmarshal(csrc, &sc, allocator = sa)
		cpe := mock_dsv_unmarshal(csrc, &pc, opts = {runner = &runner}, allocator = pa)
		testing.expectf(t, cpe == cse, "fuzz csv round=%d w=%d: cpe=%v cse=%v", round, workers, cpe, cse)
		if cse == nil {
			testing.expectf(t, len(pc) == len(sc) && pc[0] == sc[0] && pc[len(pc) - 1] == sc[len(sc) - 1], "fuzz csv mismatch round=%d", round)
		}
	}
}

@(private = "file")
Capped_Scratch :: struct {
	lock:  sync.Mutex,
	back:  runtime.Allocator,
	held:  int,
	peak:  int,
	limit: int,
}

@(private = "file")
capped_scratch_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
	c := (^Capped_Scratch)(data)
	sync.mutex_guard(&c.lock)
	grows := 0
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		grows = size
	case .Resize, .Resize_Non_Zeroed:
		grows = size - old_size
	}
	if c.limit != 0 && grows > 0 && c.held + grows > c.limit {
		return nil, .Out_Of_Memory
	}
	out, err := c.back.procedure(c.back.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {
		return out, err
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		c.held += size
	case .Resize, .Resize_Non_Zeroed:
		c.held = c.held - min(c.held, old_size) + size
	case .Free:
		c.held -= min(c.held, old_size)
	case .Free_All:
		c.held = 0
	}
	c.peak = max(c.peak, c.held)
	return out, nil
}

// Parallel unmarshal allocator, fallback cleanup, undo, and plan-tag edge cases:
// 1. Nil caller allocator (`borrow_strings = false`) in `copy_span` / `store_string` (with & without memory budget).
// 2. `Refusing_Reader` early spine fallback leak check (`Tracking_Allocator` on `opts.scratch`).
// 3. `undo_target` restoring pre-populated `map` / `^T` when `pool.limit` is exhausted during parallel fallback.
// 4. `.Direct` failure cleanup under tiny `opts.scratch` without partial-release retry double-free.
// 5. Mismatched `uopts.plan` tag rejection in `parallel_list_ready` / `read`.
@(test)
typed_parallel_allocator_undo_and_plan_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Nil caller allocator with pre-made plan and `borrow_strings = false`.
	{
		Small_Str :: struct {
			s: string `json:"s"`,
			n: i64    `json:"n"`,
		}
		plan, perr := typed.plan_make(Small_Str, "json")
		testing.expect(t, perr == nil)
		defer typed.plan_destroy(&plan)

		nil_alloc := runtime.Allocator{}
		for lim in ([]u64{0, 4096}) {
			tgt := Small_Str{s = "keep", n = 99}
			e1 := mock_json_unmarshal(transmute([]u8)string(`{"s":"hello","n":7}`), &tgt, {plan = &plan}, {budget = {memory = lim}}, nil_alloc)
			testing.expectf(t, e1 != nil && tgt.s == "keep", "nil alloc plain lim=%d: err=%v s=%q", lim, e1, tgt.s)

			tgt2 := Small_Str{s = "keep", n = 99}
			e2 := mock_json_unmarshal(transmute([]u8)string(`{"s":"hi\nthere","n":7}`), &tgt2, {plan = &plan}, {budget = {memory = lim}}, nil_alloc)
			testing.expectf(t, e2 != nil && tgt2.s == "keep", "nil alloc decoded lim=%d: err=%v s=%q", lim, e2, tgt2.s)

			tgt3 := Small_Str{s = "keep", n = 99}
			e3 := mock_json_unmarshal(transmute([]u8)string(`{"s":"","n":7}`), &tgt3, {plan = &plan}, {budget = {memory = lim}}, nil_alloc)
			testing.expectf(t, e3 == nil && tgt3.s == "" && tgt3.n == 7, "nil alloc empty lim=%d: err=%v tgt=%v", lim, e3, tgt3)
		}
	}

	mr: Mock_Runner
	runner := mock_runner_init(&mr, 4)

	// 2. `Refusing_Reader` early spine fallback must not leak `probe.keys`.
	{
		Wide_Prefix_Env :: struct {
			k00, k01, k02, k03, k04, k05, k06, k07, k08, k09: i64,
			k10, k11, k12, k13, k14, k15, k16, k17:           i64,
			items:                                            []Rich_Item `json:"items"`,
		}
		build_spine :: proc(n_items: int, bad_mid, unclosed: bool) -> []u8 {
			b := strings.builder_make()
			strings.write_byte(&b, '{')
			for i in 0 ..< 18 {
				fmt.sbprintf(&b, `"k%02d":%d,`, i, i)
			}
			strings.write_string(&b, `"items":[`)
			if unclosed {
				strings.write_string(&b, `{"id":1,"name":"only","note":"`)
				for _ in 0 ..< 256 {
					strings.write_byte(&b, 'x')
				}
				return transmute([]u8)strings.to_string(b)
			}
			for i in 0 ..< n_items {
				if i > 0 {
					strings.write_byte(&b, ',')
				}
				if bad_mid && i == n_items - 5 {
					fmt.sbprintf(&b, `{{"id":%d,"id":%d}}`, i, i + 1)
				} else {
					fmt.sbprintf(&b, `{{"id":%d,"name":"n%d","note":"o%d","active":true,"score":1.5}}`, i, i, i)
				}
			}
			strings.write_string(&b, `]}`)
			return transmute([]u8)strings.to_string(b)
		}

		bad_split_src := build_spine(0, false, true)
		defer delete(bad_split_src)
		bad_part_src := build_spine(1000, true, false)
		defer delete(bad_part_src)

		for payload in ([][]u8{bad_split_src, bad_part_src}) {
			va_s, va_p: virtual.Arena
			_ = virtual.arena_init_growing(&va_s)
			_ = virtual.arena_init_growing(&va_p)
			defer virtual.arena_destroy(&va_s)
			defer virtual.arena_destroy(&va_p)

			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, runtime.heap_allocator())
			defer mem.tracking_allocator_destroy(&track)
			ta := mem.tracking_allocator(&track)

			sd, pd: Wide_Prefix_Env
			se := mock_json_unmarshal(payload, &sd, {}, {dups = .Refuse}, virtual.arena_allocator(&va_s))
			pe := mock_json_unmarshal(payload, &pd, {}, {dups = .Refuse, runner = &runner, scratch = ta}, virtual.arena_allocator(&va_p))
			testing.expectf(t, se != nil && pe == se, "refuse spine err mismatch: pe=%v se=%v", pe, se)
			testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
				"refuse spine leaked %d allocs, %d bad_frees", len(track.allocation_map), len(track.bad_free_array))
		}
	}

	// 3. `undo_target` restores pre-populated `map[string]i64` & `^TAG` even when `pool.limit` is exhausted.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, `{"version":1,"service":"svc","node":{"code":"p0","rank":5},"kv":{"a":1,"b":2,"c":3,"d":4},"items":[`)
		for i in 0 ..< 2500 {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			fmt.sbprintf(&b, `{{"id":%d,"name":"nm-%d","note":"nt-%d","active":true,"score":2.5,"labels":["x%d","y%d"]}}`, i, i, i, i, i)
		}
		strings.write_string(&b, `],"tail":99}`)
		src := transmute([]u8)strings.to_string(b)

		init_env :: proc(a: runtime.Allocator) -> Envelope {
			nd := new(TAG, a)
			nd^ = {code = "orig-code", rank = 777}
			kv := make(map[string]i64, a)
			kv["keep"] = 55
			return {version = 100, service = "orig-svc", node = nd, kv = kv, tail = 888}
		}

		for dups in ([]tape.Duplicates{.First, .Last, .Refuse}) {
			for lim in ([]u64{128 << 10, 144 << 10, 192 << 10, 256 << 10}) {
				va_s, va_p: virtual.Arena
				_ = virtual.arena_init_growing(&va_s)
				_ = virtual.arena_init_growing(&va_p)
				defer virtual.arena_destroy(&va_s)
				defer virtual.arena_destroy(&va_p)

				s_tgt := init_env(virtual.arena_allocator(&va_s))
				p_tgt := init_env(virtual.arena_allocator(&va_p))

				se := mock_json_unmarshal(src, &s_tgt, {}, {dups = dups, budget = {memory = lim}}, virtual.arena_allocator(&va_s))
				pe := mock_json_unmarshal(src, &p_tgt, {}, {dups = dups, budget = {memory = lim}, runner = &runner}, virtual.arena_allocator(&va_p))
				testing.expectf(t, pe == se, "undo budget dups=%v lim=%d: pe=%v se=%v", dups, lim, pe, se)
				testing.expectf(t, p_tgt.node != nil && p_tgt.node.code == s_tgt.node.code && p_tgt.node.rank == s_tgt.node.rank,
					"undo node mismatch dups=%v lim=%d: p=%v s=%v", dups, lim, p_tgt.node^, s_tgt.node^)
				testing.expectf(t, len(p_tgt.kv) == len(s_tgt.kv) && p_tgt.kv["keep"] == s_tgt.kv["keep"] && ("a" in p_tgt.kv) == ("a" in s_tgt.kv) && p_tgt.kv["a"] == s_tgt.kv["a"],
					"undo kv mismatch dups=%v lim=%d: p=%v s=%v", dups, lim, p_tgt.kv, s_tgt.kv)
				testing.expectf(t, p_tgt.version == s_tgt.version && p_tgt.tail == s_tgt.tail && rich_equal(p_tgt.items, s_tgt.items),
					"undo fields mismatch dups=%v lim=%d", dups, lim)
			}
		}
	}

	// 4. `.Direct` failure cleanup under tiny `opts.scratch` must not abort partial `release` and retry double-free.
	{
		Deep_Item :: struct {
			id:    i64         `json:"id"`,
			label: string      `json:"label"`,
			tags:  []string    `json:"tags"`,
			chain: ^Chain_Node `json:"chain"`,
		}
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_byte(&b, '[')
		n := 800
		for i in 0 ..< n {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			if i == n - 3 {
				strings.write_string(&b, `{"id":"bad"}`)
				continue
			}
			fmt.sbprintf(&b, `{{"id":%d,"label":"lbl-%d","tags":["t%d","u%d"],"chain":{{"v":1`, i, i, i, i)
			for d in 0 ..< 24 {
				fmt.sbprintf(&b, `,"next":{{"v":%d`, d)
			}
			for _ in 0 ..< 25 {
				strings.write_byte(&b, '}')
			}
			strings.write_byte(&b, '}')
		}
		strings.write_byte(&b, ']')
		src := transmute([]u8)strings.to_string(b)

		free_deep_items :: proc(items: []Deep_Item, a: runtime.Allocator) {
			for it in items {
				delete(it.label, a)
				for tg in it.tags {
					delete(tg, a)
				}
				delete(it.tags, a)
				cur := it.chain
				for cur != nil {
					nxt := cur.next
					free(cur, a)
					cur = nxt
				}
			}
			delete(items, a)
		}

		probe_cs := Capped_Scratch{back = runtime.heap_allocator()}
		probe_sa := runtime.Allocator{capped_scratch_proc, &probe_cs}
		probe_out: []Deep_Item
		perr := mock_json_unmarshal(src, &probe_out, {}, {runner = &runner, scratch = probe_sa}, runtime.heap_allocator())
		testing.expect(t, perr != nil && probe_cs.held == 0)
		defer free_deep_items(probe_out, runtime.heap_allocator())

		tight_cs := Capped_Scratch{back = runtime.heap_allocator(), limit = probe_cs.peak + 700}
		tight_sa := runtime.Allocator{capped_scratch_proc, &tight_cs}
		tight_out: []Deep_Item
		terr := mock_json_unmarshal(src, &tight_out, {}, {runner = &runner, scratch = tight_sa}, runtime.heap_allocator())
		defer free_deep_items(tight_out, runtime.heap_allocator())
		testing.expectf(t, terr == perr && tight_cs.held == 0 && len(tight_out) == len(probe_out),
			"direct tight scratch cleanup: terr=%v perr=%v held=%d len=%d/%d", terr, perr, tight_cs.held, len(tight_out), len(probe_out))
	}

	// 5. Mismatched `uopts.plan` tag rejected upfront.
	{
		va: virtual.Arena
		_ = virtual.arena_init_growing(&va)
		defer virtual.arena_destroy(&va)
		a := virtual.arena_allocator(&va)

		jplan_dsv, jerr := typed.plan_make([]Dsv_Row, "json")
		testing.expect(t, jerr == nil)
		defer typed.plan_destroy(&jplan_dsv)
		csv_src := make_large_csv(600, ',', true, true)
		defer delete(csv_src)
		drows: []Dsv_Row
		testing.expect(t, !typed.parallel_list_ready(&drows, []Dsv_Row, &MOCK_DSV_FMT, "csv", {runner = &runner}, {plan = &jplan_dsv}, a))
		testing.expect(t, mock_dsv_unmarshal(csv_src, &drows, uopts = {plan = &jplan_dsv}, opts = {runner = &runner}, allocator = a) == tape.Bad_Option{"plan"})
	}
}
