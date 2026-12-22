package typed_tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import testkit "stury:testkit/util"

// Tiny single-entry walker emitting a `.Number` `.Key` token (`0x10`) and `.String` `.Value` token (`hex`),
// exercising `typed`'s canonical number-key decoding without importing YAML.
@(private = "file")
walk_num_key_map :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	// `src` is `"0x10:hex"`
	s := regs^
	toks := [4]tape.Token{
		{lo = 0, n = 1, kind = .Object, role = .Value},
		{lo = 0, n = 4, kind = .Number, role = .Key},
		{lo = 5, n = 3, kind = .String, role = .Value},
		{lo = 8, n = 1, kind = .End, role = .Value},
	}
	for t in toks {
		a: hook.Action
		s, a = typed.text_hook(h, s, t, mock_number)
		if a == .Stop {
			regs^ = s
			return t.lo, nil, true
		}
	}
	regs^ = s
	return u64(len(src)), nil, false
}

// Covers `plan.odin` edge cases: nil type/plan, OOM/nil_allocator, recursive pointer-unions, `using` guards,
// shared `bit_set` metadata isolation, and tab-separated struct tags.
@(test)
plan_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Nil typeid & nil plan_destroy must never dereference nil.
	typed.plan_destroy(nil)
	_, nerr := typed.plan_make(nil, "json")
	testing.expect(t, nerr == tape.Bad_Option{"type"})

	// `plan_make` reports offending struct member name and rejects non-platform enum bases & wide bit_set spans.
	Bad_Member :: struct { empty: []struct{} }
	Bad_Map :: struct { bad: map[f64]int }
	Bad_Bits :: struct { bits: bit_set[0 ..= 7; u32be] }
	Bad_Union :: struct { ambig: union { int, f64 } }
	Bad_Enum_Bits :: struct { ebits: bit_set[enum u32be { A, B }] }
	for c in ([]struct { id: typeid, want: string }{
		{Bad_Member, "empty"}, {Bad_Map, "bad"}, {Bad_Bits, "bits"},
		{Bad_Union, "ambig"}, {Bad_Enum_Bits, "ebits"},
	}) {
		_, berr := typed.plan_make(c.id, "json")
		testing.expectf(t, berr == tape.Bad_Option{c.want}, "%v: want %q got %v", c.id, c.want, berr)
	}

	// `nil_allocator` and progressive OOM must return `.Out_Of_Memory` without panicking.
	Sample :: struct {
		a:   int `json:"a,required"`,
		b:   []string `json:"b\,x"`,
		c:   map[string]int,
		opt: Maybe(int),
		bs:  bit_set[0 ..= 7],
	}
	_, nil_err := typed.plan_make(Sample, "json", {rename = .Camel}, mem.nil_allocator())
	testing.expect(t, nil_err == runtime.Allocator_Error.Out_Of_Memory)
	for fail_at in 0 ..< 40 {
		f := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		p, err := typed.plan_make(Sample, "json", {rename = .Camel}, testkit.failing_allocator(&f))
		if err == nil {
			typed.plan_destroy(&p)
			break
		}
		testing.expectf(t, err == runtime.Allocator_Error.Out_Of_Memory, "fail_at=%d got %v", fail_at, err)
	}

	// Recursive pointer-unions must refuse cleanly (no stack overflow); recursive container unions must deduplicate arms.
	Rec_Ptr :: union { int, ^Rec_Ptr }
	Rec_Maybe :: union { int, Maybe(^Rec_Maybe) }
	Mut_A :: union { int, ^Mut_B }
	Mut_B :: union { string, ^Mut_A }
	for U in ([]typeid{Rec_Ptr, Rec_Maybe, Mut_A}) {
		p, err := typed.plan_make(U, "json")
		if err == nil {
			typed.plan_destroy(&p)
		}
		testing.expectf(t, err != nil, "expected Bad_Option for %v", U)
	}
	Val :: union { bool, f64, string, [dynamic]Val, map[string]Val }
	vp, verr := typed.plan_make(Val, "json")
	testing.expect(t, verr == nil)
	testing.expect_value(t, len(vp.arms), 5)
	typed.plan_destroy(&vp)

	// `using` guards: `#raw_union` refused, `time.Time` kept as `time.Time`, `"-"` skipped.
	Raw_U :: struct #raw_union { a: i32, b: f32 }
	Has_Raw_U :: struct { using u: Raw_U }
	_, ru_err := typed.plan_make(Has_Raw_U, "json")
	testing.expect(t, ru_err != nil)

	Has_Time :: struct { using ts: time.Time `json:"ts"` }
	ht: Has_Time
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string(`{"ts":"2026-11-29T12:00:00Z"}`), &ht) == nil)
	testing.expect(t, ht.ts._nsec != 0)

	Inner :: struct { x: int `json:"x"` }
	Skip_Using :: struct {
		using inner: Inner `json:"-"`,
		y: int `json:"y"`,
	}
	su: Skip_Using
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string(`{"x":9,"y":4}`), &su) == nil)
	testing.expect_value(t, su.x, 0)
	testing.expect_value(t, su.y, 4)

	// Shared `bit_set` type where first field is `required` must not leak `.Must` onto second field's `Bit_Elem`.
	Flag :: enum u8 { A, B }
	Flags :: bit_set[Flag]
	Two_Bits :: struct {
		first:  Flags `csv:"first,required"`,
		second: Flags `csv:"second"`,
	}
	tb: []Two_Bits
	defer delete(tb)
	tb_err := mock_dsv_unmarshal(transmute([]u8)string("first,second\n,\n"), &tb)
	tb_f, is_f := tb_err.(tape.Fault)
	testing.expect(t, is_f && typed.Typed_Refusal(tb_f.detail) == .Missing_Field)

	// Tab-separated struct tags.
	val, ok := typed.tag_lookup("json:\"a\"\tcsv:\"b\"", "csv")
	testing.expect(t, ok && val == "b")
}

// Covers `cells` replay fixes (>63 columns OOB, `copy_span` OOM SIGSEGV, `a,b,a` solo repeat leak/Maybe, quoted number offset, `.Name` enum cells).
@(test)
dsv_cells_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. 65-column CSV with matched columns at index 63, index 64, and only in 0..62.
	{
		ncols := 65
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		for c in 0 ..< ncols {
			if c > 0 { strings.write_byte(&b, ',') }
			fmt.sbprintf(&b, "c%d", c)
		}
		strings.write_byte(&b, '\n')
		for r in 0 ..< 4 {
			for c in 0 ..< ncols {
				if c > 0 { strings.write_byte(&b, ',') }
				fmt.sbprintf(&b, "%d", r * 1000 + c)
			}
			strings.write_byte(&b, '\n')
		}
		src := transmute([]u8)strings.to_string(b)

		check_pick :: proc(t: ^testing.T, $Row: typeid, src: []u8, want: i64, get: proc(Row) -> i64) {
			rows: []Row
			testing.expect(t, mock_dsv_unmarshal(src, &rows) == nil)
			defer delete(rows)
			testing.expect(t, len(rows) == 4 && rows[3].c0 == 3000 && get(rows[3]) == want)
		}
		Pick63 :: struct { c0: i64 `csv:"c0"`, c63: i64 `csv:"c63"` }
		Pick64 :: struct { c0: i64 `csv:"c0"`, c64: i64 `csv:"c64"` }
		PickLow :: struct { c0: i64 `csv:"c0"`, c10: i64 `csv:"c10"` }
		check_pick(t, Pick63, src, 3063, proc(r: Pick63) -> i64 { return r.c63 })
		check_pick(t, Pick64, src, 3064, proc(r: Pick64) -> i64 { return r.c64 })
		check_pick(t, PickLow, src, 3010, proc(r: PickLow) -> i64 { return r.c10 })
	}

	// 2. `copy_span` OOM during replayed row must not SIGSEGV / underflow `frames`.
	Str1 :: struct { a: string `csv:"a"` }
	Str2 :: struct { a: string `csv:"a"`, b: string `csv:"b"` }
	check_oom :: proc(t: ^testing.T, $Row: typeid, csv: string) {
		p, _ := typed.plan_make([]Row, "csv")
		defer typed.plan_destroy(&p)
		for fail_at in 0 ..< 8 {
			f := testkit.Failing{backing = context.allocator, fail_at = fail_at}
			a := testkit.failing_allocator(&f)
			out: []Row
			err := mock_dsv_unmarshal(transmute([]u8)csv, &out, uopts = {plan = &p}, allocator = a)
			for row in out {
				delete(row.a, a)
				when Row == Str2 { delete(row.b, a) }
			}
			delete(out, a)
			testing.expect(t, err == nil || err == runtime.Allocator_Error.Out_Of_Memory)
		}
	}
	check_oom(t, Str1, "a\nhello\nworld\nagain\n")
	check_oom(t, Str2, "a,b\nhello,x\nworld,y\nagain,z\n")

	// 3. Repeated column `a,b,a` (solo copy) must free replaced strings and clear `Maybe` on replayed rows.
	Rep_Str :: struct { a: string `csv:"a"`, b: i64 `csv:"b"` }
	rs: []Rep_Str
	testing.expect(t, mock_dsv_unmarshal(transmute([]u8)string("a,b,a\none,1,two\nthree,2,four\n"), &rs) == nil)
	testing.expect(t, len(rs) == 2 && rs[0].a == "two" && rs[1].a == "four")
	for row in rs { delete(row.a) }
	delete(rs)

	Rep_Maybe :: struct { a: Maybe(i64) `csv:"a"`, b: i64 `csv:"b"` }
	rm: []Rep_Maybe
	testing.expect(t, mock_dsv_unmarshal(transmute([]u8)string("a,b,a\n1,10,\n2,20,\n"), &rm) == nil)
	defer delete(rm)
	testing.expect(t, len(rm) == 2 && rm[0].a == nil && rm[1].a == nil)

	// 4. Quoted numeric refusal keeps opening-quote offset; `.Name`-mode `.Enum` handles `"true"` and refuses `"123"` as `.Not_A_Member`.
	I8_Row :: struct { a: i8 `csv:"a"` }
	r8: []I8_Row
	defer delete(r8)
	err8 := mock_dsv_unmarshal(transmute([]u8)string("a\n\"128\"\n"), &r8)
	f8, ok8 := err8.(tape.Fault)
	testing.expect(t, ok8 && f8.at == 2 && typed.Typed_Refusal(f8.detail) == .Above_Maximum)

	Bool_Named :: enum u8 { true, false }
	Bn_Row :: struct { e: Bool_Named `csv:"e"` }
	bn: []Bn_Row
	testing.expect(t, mock_dsv_unmarshal(transmute([]u8)string("e\ntrue\nfalse\n"), &bn) == nil)
	defer delete(bn)
	testing.expect(t, len(bn) == 2 && bn[0].e == .true && bn[1].e == .false)

	bn_bad: []Bn_Row
	defer delete(bn_bad)
	err_bn := mock_dsv_unmarshal(transmute([]u8)string("e\n123\n"), &bn_bad)
	f_bn, ok_bn := err_bn.(tape.Fault)
	testing.expect(t, ok_bn && typed.Typed_Refusal(f_bn.detail) == .Not_A_Member)
}

// Covers `cold`, `stores`, `seen`, `repeats`, `refuse`, `refusing`, and budget fixes.
@(test)
unmarshal_safety_and_correctness_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `wrapped`: switching union arm from `string` to `^int` or `Maybe(int)` on scalar token must not deref old bytes.
	U_Ptr :: union { ^int, string }
	up: U_Ptr = "hello"
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string("42"), &up) == nil)
	ptr_v, is_ptr := up.(^int)
	testing.expect(t, is_ptr && ptr_v != nil && ptr_v^ == 42)
	free(ptr_v)

	U_Maybe :: union { Maybe(int), string }
	um: U_Maybe = "hello"
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string("42"), &um) == nil)
	mv, is_mv := um.(Maybe(int))
	testing.expect(t, is_mv && mv == 42)

	// 2. Pre-populated `map` `first_met` keys on decoded/canonical keys (`.First` & `.Last`, no leak).
	for tc in ([]struct { dup: tape.Duplicates, want: string }{{.First, "v1"}, {.Last, "v2"}}) {
		m := make(map[string]string)
		m["keep"] = "orig"
		defer {
			for k, v in m { if k != "keep" { delete(k); delete(v) } }
			delete(m)
		}
		testing.expect(t, mock_json_unmarshal(transmute([]u8)string(`{"a":"v1","\u0061":"v2"}`), &m, opts = {dups = tc.dup}) == nil)
		testing.expect_value(t, m["a"], tc.want)
	}

	// 3. `.Number` map keys decode canonically into `map[string]string` (e.g. `0x10` -> `"16"`).
	ym: map[string]string
	defer {
		for k, v in ym { delete(k); delete(v) }
		delete(ym)
	}
	testing.expect(t, typed.read(transmute([]u8)string("0x10:hex"), &ym, map[string]string, &MOCK_HEX_FMT, "yaml", {}, {}, context.allocator, typed.Text_Reader, walk_num_key_map) == nil)
	testing.expect_value(t, ym["16"], "hex")

	// 4. A top-level number is seconds since the epoch; unions accept numeric `time.Time` and reject ambiguous `{time.Time, i64}`.
	ts: time.Time
	testing.expect_value(t, mock_json_unmarshal(transmute([]u8)string("12345"), &ts), nil)
	testing.expect_value(t, ts._nsec, 12345 * i64(time.Second))
	tu: union { time.Time, bool }
	testing.expect_value(t, mock_json_unmarshal(transmute([]u8)string("1234"), &tu), nil)
	testing.expect_value(t, tu.(time.Time)._nsec, 1234 * i64(time.Second))
	_, tu_err := typed.plan_make(union { time.Time, i64 }, "json")
	testing.expect_value(t, tu_err, tape.Bad_Option{"type"})

	// 5. `enum u64` high values and `enum i64 { Lo = min(i64) }` sentinel-free lookup.
	Big_U :: enum u64 { Zero = 0, Max = max(u64) }
	bu_plan, _ := typed.plan_make(Big_U, "json", {enums = .Int})
	defer typed.plan_destroy(&bu_plan)
	bu: Big_U
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string("18446744073709551615"), &bu, uopts = {plan = &bu_plan}) == nil)
	testing.expect_value(t, bu, Big_U.Max)
	bu_neg_err := mock_json_unmarshal(transmute([]u8)string("-1"), &bu, uopts = {plan = &bu_plan})
	bu_f, bu_ok := bu_neg_err.(tape.Fault)
	testing.expect(t, bu_ok && typed.Typed_Refusal(bu_f.detail) == .Not_A_Member)

	Min_I :: enum i64 { Lo = min(i64) }
	mi_plan, _ := typed.plan_make(map[Min_I]int, "json", {enums = .Int})
	defer typed.plan_destroy(&mi_plan)
	mi_map: map[Min_I]int
	mi_err := mock_json_unmarshal(transmute([]u8)string(`{"hello":1}`), &mi_map, uopts = {plan = &mi_plan})
	mi_f, mi_ok := mi_err.(tape.Fault)
	testing.expect(t, mi_ok && typed.Typed_Refusal(mi_f.detail) == .Not_A_Member)

	// 6. `store_bit` signed subtraction overflow guards.
	Neg_Set :: bit_set[-10 ..= 10]
	ns: Neg_Set
	ns_err := mock_json_unmarshal(transmute([]u8)string("[9223372036854775807]"), &ns)
	ns_f, ns_ok := ns_err.(tape.Fault)
	testing.expect(t, ns_ok && typed.Typed_Refusal(ns_f.detail) == .Above_Maximum)

	Pos_Set :: bit_set[10 ..= 20]
	ps: Pos_Set
	ps_err := mock_json_unmarshal(transmute([]u8)string("[-9223372036854775808]"), &ps)
	ps_f, ps_ok := ps_err.(tape.Fault)
	testing.expect(t, ps_ok && typed.Typed_Refusal(ps_f.detail) == .Below_Minimum)

	// 7. Uppercase `0X` hex into `u64` (non-Json_Numbers format).
	hex_u: u64
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string("0XFFFFFFFFFFFFFFFF"), &hex_u, fmt_desc = &MOCK_HEX_FMT) == nil)
	testing.expect_value(t, hex_u, max(u64))

	// 8. Truncated `[]Raw` container must not expose uninitialized pointers.
	raws: []typed.Raw
	raw_err := mock_json_unmarshal(transmute([]u8)string(`[{"a":`), &raws)
	testing.expect(t, raw_err != nil)
	for r in raws { delete(string(r)) }
	delete(raws)

	// 9. `seen_start_wide`, `hold_pointee`, `first_met`, and `Refusing_Reader` with `opts.scratch = mem.nil_allocator()`.
	w65_plan, _ := typed.plan_make(Wide65, "json")
	defer typed.plan_destroy(&w65_plan)
	w65: Wide65
	w65_err := mock_json_unmarshal(transmute([]u8)string(`{"f64":"x","f00":1}`), &w65, uopts = {plan = &w65_plan, borrow_strings = true}, opts = {scratch = mem.nil_allocator()})
	testing.expect(t, w65_err == runtime.Allocator_Error.Out_Of_Memory)

	hp_val := 7
	hp_ptr := &hp_val
	hp_plan, _ := typed.plan_make(^int, "json")
	defer typed.plan_destroy(&hp_plan)
	hp_err := mock_json_unmarshal(transmute([]u8)string("9"), &hp_ptr, uopts = {plan = &hp_plan}, opts = {scratch = mem.nil_allocator()})
	testing.expect(t, hp_err == runtime.Allocator_Error.Out_Of_Memory)

	// `Refusing_Reader` with `nil_allocator` scratch still detects <=64-key duplicates on stack.
	Dup_Small :: struct { a: int `json:"a"` }
	dup_plan, _ := typed.plan_make(Dup_Small, "json")
	defer typed.plan_destroy(&dup_plan)
	dup_small: Dup_Small
	dup_err := mock_json_unmarshal(transmute([]u8)string(`{"a":1,"a":2}`), &dup_small, uopts = {plan = &dup_plan}, opts = {dups = .Refuse, scratch = mem.nil_allocator()})
	dup_f, dup_ok := dup_err.(tape.Fault)
	testing.expect(t, dup_ok && dup_f.kind == .Duplicate_Key)

	// B2: `Refusing_Reader` propagates `opts.seed` to `open_keys_init`.
	seed_walk :: proc "contextless" (src: []u8, opts: tape.Options, h: ^typed.Refusing_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return 0, nil if h.keys.seed == 12345 else tape.Bad_Option{"seed"}, false
	}
	seed_v: int
	testing.expect_value(t, typed.read(transmute([]u8)string("1"), &seed_v, int, &MOCK_JSON_FMT, "json", {dups = .Refuse, seed = 12345}, {}, context.allocator, typed.Refusing_Reader, seed_walk), nil)

	// B3: one-shot `make_temp_plan` allocates from `opts.scratch` and counts under `opts.budget.memory`.
	ar_buf: [4096]u8
	ar: mem.Arena
	mem.arena_init(&ar, ar_buf[:])
	scr_da: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scr_da)
	defer mem.dynamic_arena_destroy(&scr_da)
	b3_tgt: Dup_Small
	testing.expect_value(t, mock_json_unmarshal(transmute([]u8)string(`{"a":7}`), &b3_tgt, uopts = {borrow_strings = true}, opts = {scratch = mem.dynamic_arena_allocator(&scr_da)}, allocator = mem.arena_allocator(&ar)), nil)
	testing.expect_value(t, ar.offset, 0)
	b3_ex, b3_ok := mock_json_unmarshal(transmute([]u8)string(`{"a":7}`), &b3_tgt, opts = {budget = {memory = 16}}).(tape.Exceeded)
	testing.expect(t, b3_ok && b3_ex.kind == .Memory)

	// B053 #3: `integer_text` rejects malformed radix-prefixed strings and underscore-only strings.
	itmp: u64
	for bad in ([]string{"0xZZZ", "0x1.5p2", "0b102", "0o78", "___"}) {
		testing.expect_value(t, typed.store_integer({0, .Wide}, true, bad, true, 8, uintptr(&itmp)), typed.Typed_Refusal.Expected_Integer)
	}

	// B053 #2: `store_string` keeps exact-size `Memory_Budget` accounting when `mem_resize` is unsupported.
	no_resize :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, align: int, old_mem: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		if mode == .Resize || mode == .Resize_Non_Zeroed { return nil, .Mode_Not_Implemented }
		b := (^runtime.Allocator)(data)^
		return b.procedure(b.data, mode, size, align, old_mem, old_size, loc)
	}
	base_a := context.allocator
	esc_mb := hook.Memory_Budget{backing = {no_resize, &base_a}, limit = 4096}
	esc_src := transmute([]u8)strings.concatenate({`"`, strings.repeat(`\u0061`, 60, context.temp_allocator), `"`}, context.temp_allocator)
	defer free_all(context.temp_allocator)
	esc_out: string
	testing.expect_value(t, mock_json_unmarshal(esc_src, &esc_out, allocator = hook.memory_budget(&esc_mb)), nil)
	testing.expect_value(t, len(esc_out), 60)
	delete(esc_out, hook.memory_budget(&esc_mb))
	testing.expect_value(t, esc_mb.held, 0)

	// 10. Empty unknown key path (`{"": 1}`), quoted unknown key offset, and `.Bit_Set` refusal path index.
	Only_X :: struct { x: int `json:"x"` }
	ox: Only_X
	path: [dynamic]tape.Step
	defer delete(path)
	empty_k_err := mock_json_unmarshal(transmute([]u8)string(`{"":1}`), &ox, uopts = {refuse_unknown = true, path = &path})
	ek_f, ek_ok := empty_k_err.(tape.Fault)
	testing.expect(t, ek_ok && typed.Typed_Refusal(ek_f.detail) == .Unknown_Field && ek_f.at == 1)
	testing.expect(t, len(path) == 1)
	if len(path) == 1 {
		n, is_n := path[0].(tape.Name)
		testing.expect(t, is_n && string(n) == "")
	}

	unk_err := mock_json_unmarshal(transmute([]u8)string(`{"x":1,"nope":2}`), &ox, uopts = {refuse_unknown = true, path = &path})
	unk_f, unk_ok := unk_err.(tape.Fault)
	testing.expect(t, unk_ok && typed.Typed_Refusal(unk_f.detail) == .Unknown_Field && unk_f.at == 7)
	testing.expect(t, len(path) == 1 && path[0] == tape.Step(tape.Name("nope")))

	Bit_Wrap :: struct { flags: bit_set[0 ..= 3] `json:"flags"` }
	bw: Bit_Wrap
	bw_err := mock_json_unmarshal(transmute([]u8)string(`{"flags":[1,99]}`), &bw, uopts = {path = &path})
	bw_f, bw_ok := bw_err.(tape.Fault)
	testing.expect(t, bw_ok && typed.Typed_Refusal(bw_f.detail) == .Above_Maximum && len(path) == 2 && path[0] == tape.Step(tape.Name("flags")))
	if len(path) == 2 {
		idx, is_i := path[1].(tape.Index)
		testing.expect(t, is_i && int(idx) == 1)
	}

	// B054 Bug #5: nil `Format.bounds` must not panic in `token_start`.
	nb_fmt := MOCK_JSON_FMT
	nb_fmt.bounds = nil
	nb_v: i64
	nb_f, nb_ok := mock_json_unmarshal(transmute([]u8)string(`"x"`), &nb_v, fmt_desc = &nb_fmt).(tape.Fault)
	testing.expect(t, nb_ok && typed.Typed_Refusal(nb_f.detail) == .Expected_Integer)

	// 11. Tight `Budget.memory` with arena caller returns `Exceeded{.Memory}` cleanly.
	va: mem.Dynamic_Arena
	mem.dynamic_arena_init(&va)
	defer mem.dynamic_arena_destroy(&va)
	mb := strings.builder_make()
	defer strings.builder_destroy(&mb)
	strings.write_byte(&mb, '{')
	for i in 0 ..< 200 {
		if i > 0 { strings.write_byte(&mb, ',') }
		fmt.sbprintf(&mb, `"k%d":"value-%d"`, i, i)
	}
	strings.write_byte(&mb, '}')
	m_out: map[string]string
	m_err := mock_json_unmarshal(transmute([]u8)strings.to_string(mb), &m_out, opts = {budget = {memory = 512}}, allocator = mem.dynamic_arena_allocator(&va))
	m_ex, m_is_ex := m_err.(tape.Exceeded)
	testing.expectf(t, m_is_ex && m_ex.kind == .Memory, "expected Memory exceeded, got %v", m_err)

	// 12. Nil caller allocator with pre-made plan and `borrow_strings = false`.
	Small_Str :: struct { s: string `json:"s"`, n: i64 `json:"n"` }
	ss_plan, ss_perr := typed.plan_make(Small_Str, "json")
	testing.expect(t, ss_perr == nil)
	defer typed.plan_destroy(&ss_plan)
	nil_alloc := runtime.Allocator{}
	for lim in ([]u64{0, 4096}) {
		tgt := Small_Str{s = "keep", n = 99}
		e1 := mock_json_unmarshal(transmute([]u8)string(`{"s":"hello","n":7}`), &tgt, {plan = &ss_plan}, {budget = {memory = lim}}, nil_alloc)
		testing.expectf(t, e1 != nil && tgt.s == "keep", "nil alloc plain lim=%d: err=%v s=%q", lim, e1, tgt.s)
		tgt2 := Small_Str{s = "keep", n = 99}
		e2 := mock_json_unmarshal(transmute([]u8)string(`{"s":"hi\nthere","n":7}`), &tgt2, {plan = &ss_plan}, {budget = {memory = lim}}, nil_alloc)
		testing.expectf(t, e2 != nil && tgt2.s == "keep", "nil alloc decoded lim=%d: err=%v s=%q", lim, e2, tgt2.s)
		tgt3 := Small_Str{s = "keep", n = 99}
		e3 := mock_json_unmarshal(transmute([]u8)string(`{"s":"","n":7}`), &tgt3, {plan = &ss_plan}, {budget = {memory = lim}}, nil_alloc)
		testing.expectf(t, e3 == nil && tgt3.s == "" && tgt3.n == 7, "nil alloc empty lim=%d: err=%v tgt=%v", lim, e3, tgt3)
	}
}

// A union read into the same target in turn as a number, a string, a number out of range and a nil keeps the arm and tag
// the last read value names.
@(test)
test_union_scalar_arms :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Rec :: struct {
		v: union { i32, string },
	}
	rec: Rec
	err := mock_json_unmarshal(transmute([]u8)string(`{"v":7}`), &rec)
	n, is_n := rec.v.(i32)
	testing.expect(t, err == nil && is_n && n == 7)
	err = mock_json_unmarshal(transmute([]u8)string(`{"v":"text"}`), &rec)
	s, is_s := rec.v.(string)
	testing.expect(t, err == nil && is_s && s == "text")
	delete(s)
	err = mock_json_unmarshal(transmute([]u8)string(`{"v":-9}`), &rec)
	n, is_n = rec.v.(i32)
	testing.expect(t, err == nil && is_n && n == -9)
	err = mock_json_unmarshal(transmute([]u8)string(`{"v":4294967296}`), &rec)
	testing.expect(t, err != nil)
	err = mock_json_unmarshal(transmute([]u8)string(`{"v":null}`), &rec)
	testing.expect(t, err == nil && rec.v == nil)
}

// The hook's own leaves for an enum by name, a `Maybe` of a number and a nil: each sets what the cold path sets, and
// a value they do not take (an escaped name, an unknown name, a number out of range) is judged by the cold path.
@(test)
test_hot_leaves_match_cold_path :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Level :: enum i16 { Debug = -3, Info = 7, Warn }
	Rec :: struct {
		level: Level      `json:"level"`,
		retry: Maybe(i32) `json:"retry"`,
		wait:  Maybe(f64) `json:"wait"`,
		next:  ^i32       `json:"next"`,
	}
	rec: Rec
	err := mock_json_unmarshal(transmute([]u8)string(`{"level":"Warn","retry":5,"wait":1.5,"next":9}`), &rec)
	testing.expect(t, err == nil)
	retry, has_retry := rec.retry.?
	wait, has_wait := rec.wait.?
	testing.expect(t, rec.level == .Warn && has_retry && retry == 5 && has_wait && wait == 1.5 && rec.next != nil && rec.next^ == 9)
	free(rec.next)
	rec.next = nil

	err = mock_json_unmarshal(transmute([]u8)string(`{"level":"Debug","retry":null,"wait":2,"next":null}`), &rec)
	_, has_retry = rec.retry.?
	wait, has_wait = rec.wait.?
	testing.expect(t, err == nil && rec.level == .Debug && !has_retry && has_wait && wait == 2 && rec.next == nil)

	err = mock_json_unmarshal(transmute([]u8)string(`{"level":"Info","retry":-7}`), &rec)
	retry, has_retry = rec.retry.?
	testing.expect(t, err == nil && rec.level == .Info && has_retry && retry == -7)

	err = mock_json_unmarshal(transmute([]u8)string(`{"level":"Fatal"}`), &rec)
	testing.expect(t, err != nil)
	err = mock_json_unmarshal(transmute([]u8)string(`{"retry":4294967296}`), &rec)
	testing.expect(t, err != nil)
}

@(private = "file")
walk_binary_number :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context, $BITS: u64, $WRAP: bool) -> (u64, tape.Error, bool) {
	num :: proc "contextless" (_: []u8, _: tape.Node) -> spell.Number { return {BITS, .Wide} }
	s := regs^
	a: hook.Action
	when WRAP {
		s, a = typed.text_hook(h, s, {kind = .Array, role = .Value}, num)
	}
	if a != .Stop {
		s, a = typed.text_hook(h, s, {n = u32(len(src)), kind = .Number, role = .Value}, num)
	}
	when WRAP {
		if a != .Stop {
			s, a = typed.text_hook(h, s, {lo = u64(len(src)), kind = .End, role = .Value}, num)
		}
	}
	regs^ = s
	return (0 if a == .Stop else u64(len(src))), nil, a == .Stop
}

// Generic `.Binary` formats classify `.Wide` sign via bit 63 (`Below_Minimum` / `Above_Maximum`), never wire bytes.
@(test)
test_unspellable_binary_sign_uses_wide_bit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bin_fmt := tape.Format{
		name = "mock_bin", id = tape.FORMAT_ID_MSGPACK, caps = {.Binary}, dups = .Last,
		bounds = mock_bounds,
		number = proc "contextless" (_: []u8, _: tape.Node) -> spell.Number { return {0, .Wide} },
		decode = proc "contextless" (_: []u8, _: tape.Node, _: []u8, _: ^tape.Format_Ext) -> (string, bool) { return "", false },
		room = proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int { return 0 },
	}
	check_sign :: proc(t: ^testing.T, f: ^tape.Format, $BITS: u64, want: typed.Typed_Refusal) {
		ws :: proc "contextless" (src: []u8, o: tape.Options, h: ^typed.Text_Reader, r: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_binary_number(src, o, h, r, a, c, BITS, false)
		}
		wb :: proc "contextless" (src: []u8, o: tape.Options, h: ^typed.Text_Reader, r: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_binary_number(src, o, h, r, a, c, BITS, true)
		}
		Bits :: bit_set[0 ..= 7]
		v: i64
		bs: Bits
		es, _ := typed.read([]u8{0xC3, 0x01}, &v, i64, f, "bin", {}, {}, context.allocator, typed.Text_Reader, ws).(tape.Fault)
		eb, _ := typed.read([]u8{0xC3, 0x01}, &bs, Bits, f, "bin", {}, {}, context.allocator, typed.Text_Reader, wb).(tape.Fault)
		testing.expectf(t, typed.Typed_Refusal(es.detail) == want && typed.Typed_Refusal(eb.detail) == want, "bits=%x got %v / %v", BITS, es, eb)
	}
	check_sign(t, &bin_fmt, u64(1) << 63, .Below_Minimum)
	check_sign(t, &bin_fmt, 0, .Above_Maximum)
}

@(test)
rtti_adapter_helpers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testing.expect(t, typed.is_utf8_cstring(runtime.type_info_base(type_info_of(cstring)).variant.(^runtime.Type_Info_String)))
	when ODIN_ENDIAN == .Little {
		testing.expect(t, typed.is_platform_int(runtime.type_info_base(type_info_of(i32le)).variant.(^runtime.Type_Info_Integer)))
		testing.expect(t, !typed.is_platform_int(runtime.type_info_base(type_info_of(i32be)).variant.(^runtime.Type_Info_Integer)))
		testing.expect(t, typed.is_platform_float(runtime.type_info_base(type_info_of(f64le)).variant.(^runtime.Type_Info_Float)))
		testing.expect(t, !typed.is_platform_float(runtime.type_info_base(type_info_of(f64be)).variant.(^runtime.Type_Info_Float)))
	}
}

@(test)
tag_parse_trims_flag_whitespace_and_refuses_unknown :: proc(t: ^testing.T) {
	testkit.deadline(t)
	i1, ok1 := typed.tag_parse(`stury:"name, required"`, "json")
	testing.expect(t, ok1 && i1.head == "name" && i1.required && !i1.omit_empty && !i1.omit_unset)

	i2, ok2 := typed.tag_parse("json:\"x, omitempty , \tomitunset \n\"", "json")
	testing.expect(t, ok2 && i2.head == "x" && i2.omit_empty && i2.omit_unset && !i2.required)

	_, ok3 := typed.tag_parse(`stury:"name, bogus"`, "json")
	testing.expect(t, !ok3)
}

// Regression test: switching union arms inside a pre-existing target pointer must clear `SEEN_TARGET` so a
// subsequent `.Last` duplicate key resets to zeroes instead of restoring bytes from the previous union arm.
@(test)
ptr_union_arm_switch_repeat_does_not_restore_old_arm :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Inner :: struct {
		a: i64 `json:"a"`,
		b: i64 `json:"b"`,
	}
	Outer :: struct {
		inner: Inner `json:"inner"`,
	}
	U :: union {
		i64,
		Outer,
	}

	u := new(U)
	defer free(u)
	u^ = i64(0x1234_5678_9ABC_DEF0)

	p: ^U = u
	src := `{"inner":{"a":1},"inner":{"b":2}}`
	err := mock_json_unmarshal(transmute([]u8)src, &p)
	testing.expectf(t, err == nil, "unmarshal failed: %v", err)
	got, ok := p^.(Outer)
	testing.expectf(t, ok, "expected Outer arm, got %v", p^)
	testing.expect_value(t, got.inner.a, i64(0))
	testing.expect_value(t, got.inner.b, i64(2))
}

// Regression test: `bit_set` with non-platform endianness underlying integer must be refused at `plan_make`.
@(test)
bit_set_non_platform_endian_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	when ODIN_ENDIAN == .Little {
		Bad_Bits :: bit_set[0 ..= 7; u32be]
	} else {
		Bad_Bits :: bit_set[0 ..= 7; u32le]
	}
	p, err := typed.plan_make(Bad_Bits, "json")
	if err == nil {
		typed.plan_destroy(&p)
	}
	testing.expectf(t, err != nil, "expected non-platform bit_set underlying integer to be refused")
}

// Regression test: `map[string]struct{}` (zero-sized map value) unmarshal and marshal.
@(test)
map_zero_sized_value_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m: map[string]struct {}
	defer {
		for k in m {
			delete(k)
		}
		delete(m)
	}
	src := `{"alpha":{},"beta":{}}`
	err := mock_json_unmarshal(transmute([]u8)src, &m)
	testing.expectf(t, err == nil, "map[string]struct{} unmarshal failed: %v", err)
	testing.expect_value(t, len(m), 2)
	testing.expect(t, "alpha" in m && "beta" in m)
}

// Regression test: `read_via_build` / `emit_doc_subtree` (iterative deep nesting, `.Raw` `.Skip` with strict `close_end`,
// `.End` fault offset, non-string key kind preservation, and `.Owns_Src` `uopts.path` scrub).
@(test)
emit_doc_subtree_iterative_and_skip_rest :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Emit_Spec :: enum u8 { Deep, Raw, Raw_Ce, Bad, Too_Few, Owned_Key, Non_Str_Key }
	Rec_Arr :: union {
		i64,
		[]Rec_Arr,
	}
	make_nodes :: proc(ns: []tape.Node, a: runtime.Allocator) -> []tape.Node {
		out := make([]tape.Node, len(ns), a)
		copy(out, ns)
		return out
	}
	mock_ce :: proc "contextless" (_: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
		if at == 2 { return 12, true }
		return 0, false
	}
	mock_key_decode :: proc "contextless" (_: []u8, tok: tape.Token, out: []u8, _: ^tape.Format_Ext) -> (string, bool) {
		s := "true" if tok.kind == .True else "bad"
		n := copy(out, s)
		return string(out[:n]), true
	}
	build_mock :: proc(src: []u8, spec: Emit_Spec, _: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		@(static) ce_fmt := tape.Format{name = "mock_ce", id = tape.Format_Id(150), caps = {.Json_Numbers}, dups = .Last, bounds = mock_bounds, decode = mock_decode, room = mock_room, number = mock_number, same_text = mock_same_text, key_hash = mock_key_hash, close_end = mock_ce}
		switch spec {
		case .Deep:
			DEPTH :: 2500
			nodes := make([]tape.Node, DEPTH + 1, a)
			sbytes := make([]u8, DEPTH + 1, a)
			for i in 0 ..< DEPTH {
				nodes[i] = {lo = u64(i), n = u32(DEPTH + 1 - i), kind = .Array, role = .Value, spelling = 1}
				sbytes[i] = '['
			}
			sbytes[DEPTH] = '7'
			nodes[DEPTH] = {lo = u64(DEPTH), n = 1, kind = .Number, role = .Value}
			return {src = sbytes, nodes = nodes, flags = {.Owns_Src}, allocator = a}, nil
		case .Raw, .Raw_Ce:
			return {src = src, nodes = make_nodes({{0, 5, .Object, .Value, 1}, {2, 1, .String, .Key, 0}, {5, 3, .Object, .Value, 1}, {7, 1, .String, .Key, 0}, {10, 1, .Number, .Value, 0}}, a), format = &ce_fmt if spec == .Raw_Ce else &MOCK_JSON_FMT, allocator = a}, nil
		case .Bad:
			return {src = src, nodes = make_nodes({{0, 3, .Array, .Value, 2}, {1, 1, .Object, .Value, 0}, {4, 1, .Number, .Value, 0}}, a), allocator = a}, nil
		case .Too_Few:
			return {src = src, nodes = make_nodes({{0, 4, .Object, .Value, 1}, {2, 1, .String, .Key, 0}, {5, 2, .Array, .Value, 1}, {6, 1, .Number, .Value, 0}}, a), allocator = a}, nil
		case .Owned_Key:
			sbytes := make([]u8, len(src), a)
			copy(sbytes, src)
			return {src = sbytes, nodes = make_nodes({{0, 3, .Object, .Value, 1}, {2, 4, .String, .Key, 0}, {8, 1, .Number, .Value, 0}}, a), flags = {.Owns_Src}, allocator = a}, nil
		case .Non_Str_Key:
			return {src = src, nodes = make_nodes({{0, 3, .Object, .Value, 1}, {1, 4, .True, .Key, tape.SPELLING_DECODE}, {6, 1, .Number, .Value, 0}}, a), allocator = a}, nil
		}
		return {}, nil
	}
	ce_fmt := MOCK_JSON_FMT
	ce_fmt.close_end = mock_ce
	key_fmt := MOCK_JSON_FMT
	key_fmt.decode = mock_key_decode
	fmts := [Emit_Spec]tape.Format{
		.Deep = MOCK_JSON_FMT, .Raw = MOCK_JSON_FMT, .Raw_Ce = ce_fmt,
		.Bad = MOCK_JSON_FMT, .Too_Few = MOCK_JSON_FMT, .Owned_Key = MOCK_JSON_FMT, .Non_Str_Key = key_fmt,
	}
	for s in Emit_Spec { fmts[s].id = tape.Format_Id(150 + int(s)) }

	// 1. Deeply nested array (2500 levels) without native recursion.
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	root_val: Rec_Arr
	err := typed.read_via_build(nil, &root_val, Rec_Arr, Emit_Spec.Deep, &fmts, tape.Format_Id(150), "json", {}, {}, mem.dynamic_arena_allocator(&arena), build_mock, mock_number)
	testing.expectf(t, err == nil, "deep read_via_build failed: %v", err)
	cur := root_val
	for _ in 0 ..< 2500 {
		arr, ok := cur.([]Rec_Arr)
		testing.expect(t, ok && len(arr) == 1)
		cur = arr[0]
	}
	leaf, lok := cur.(i64)
	testing.expect(t, lok && leaf == 7)

	// 2. `.Skip` on `.Raw` container: exact `close_end` slices full span; missing `close_end` refuses with `Bad_Option{"raw"}`.
	Raw_Wrap :: struct { r: typed.Raw `json:"r"` }
	rw: Raw_Wrap
	raw_src := transmute([]u8)string(`{"r":{"a":1}}`)
	testing.expect_value(t, typed.read_via_build(raw_src, &rw, Raw_Wrap, Emit_Spec.Raw_Ce, &fmts, tape.Format_Id(150), "json", {}, {}, context.allocator, build_mock, mock_number), nil)
	testing.expect_value(t, string(rw.r), `{"a":1}`)
	delete(string(rw.r))
	testing.expect_value(t, typed.read_via_build(raw_src, &rw, Raw_Wrap, Emit_Spec.Raw, &fmts, tape.Format_Id(150), "json", {}, {}, context.allocator, build_mock, mock_number), tape.Bad_Option{"raw"})

	// 3. `.Rest` on container refusal stops walking siblings cleanly.
	nums: []i64
	defer delete(nums)
	berr := typed.read_via_build(transmute([]u8)string(`[{} , 1]`), &nums, []i64, Emit_Spec.Bad, &fmts, tape.Format_Id(150), "json", {}, {}, context.allocator, build_mock, mock_number)
	bf, bok := berr.(tape.Fault)
	testing.expectf(t, bok && typed.Typed_Refusal(bf.detail) == .Expected_Integer, "expected refusal, got %v", berr)

	// 4. Bug #4: non-empty container `.End` preserves container `lo` (never 0) on `.Too_Few`.
	Arr_Wrap :: struct { a: [3]i64 `json:"a"` }
	aw: Arr_Wrap
	tff, tfok := typed.read_via_build(transmute([]u8)string(`{"a":[1]}`), &aw, Arr_Wrap, Emit_Spec.Too_Few, &fmts, tape.Format_Id(150), "json", {}, {}, context.allocator, build_mock, mock_number).(tape.Fault)
	testing.expect(t, tfok && typed.Typed_Refusal(tff.detail) == .Too_Few && tff.at == 5)

	// 5. Bug #1: `.Owns_Src` scrubs dangling `tape.Name` steps in `uopts.path` to `""`.
	path: [dynamic]tape.Step
	defer delete(path)
	Empty_S :: struct {}
	es: Empty_S
	okf, okok := typed.read_via_build(transmute([]u8)string(`{"nope":1}`), &es, Empty_S, Emit_Spec.Owned_Key, &fmts, tape.Format_Id(150), "json", {refuse_unknown = true, path = &path}, {}, context.allocator, build_mock, mock_number).(tape.Fault)
	testing.expect(t, okok && typed.Typed_Refusal(okf.detail) == .Unknown_Field && len(path) == 1 && string(path[0].(tape.Name)) == "")

	// 6. Bug #2: `emit_doc_subtree` preserves `key_tok.kind` (e.g. `.True`).
	km: map[string]i64
	defer { for k in km { delete(k) }; delete(km) }
	testing.expect_value(t, typed.read_via_build(transmute([]u8)string(`{true:1}`), &km, map[string]i64, Emit_Spec.Non_Str_Key, &fmts, tape.Format_Id(150), "json", {}, {}, context.allocator, build_mock, mock_number), nil)
	testing.expect_value(t, km["true"], 1)
}

@(test)
typed_prepopulated_map_cross_allocator_migration :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ta_a, ta_b: mem.Tracking_Allocator
	mem.tracking_allocator_init(&ta_a, context.allocator)
	mem.tracking_allocator_init(&ta_b, context.allocator)
	defer {
		testing.expect_value(t, len(ta_a.allocation_map), 0)
		testing.expect_value(t, len(ta_a.bad_free_array), 0)
		testing.expect_value(t, len(ta_b.allocation_map), 0)
		testing.expect_value(t, len(ta_b.bad_free_array), 0)
		mem.tracking_allocator_destroy(&ta_a)
		mem.tracking_allocator_destroy(&ta_b)
	}
	alloc_a := mem.tracking_allocator(&ta_a)
	alloc_b := mem.tracking_allocator(&ta_b)

	dst := make(map[string]i64, 4, alloc_a)
	dst["k0"] = 10
	defer {
		for k in dst {
			if k != "k0" { delete(k, alloc_b) }
		}
		delete(dst)
	}

	src := transmute([]u8)string(`{"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"k9":9,"k10":10,"k11":11,"k12":12}`)
	err := mock_json_unmarshal(src, &dst, {}, {}, alloc_b)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, dst["k0"], 10)
	testing.expect_value(t, dst["k12"], 12)
	testing.expect_value(t, len(dst), 13)
	// Also test with a `.Last` duplicate outer map and tight memory budget tracking on alloc_b.
	Wrap :: struct {
		m: map[string]i64 `json:"m"`,
	}
	w := Wrap{m = make(map[string]i64, 2, alloc_a)}
	w.m["keep"] = 99
	defer {
		for k in w.m {
			if k != "keep" { delete(k, alloc_b) }
		}
		delete(w.m)
	}
	wsrc := transmute([]u8)string(`{"m":{"a":1,"b":2,"c":3,"d":4},"m":{"e":5,"f":6,"g":7,"h":8}}`)
	werr := mock_json_unmarshal(wsrc, &w, {}, {dups = .Last, budget = {memory = 1 << 20}}, alloc_b)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, w.m["keep"], 99)
	testing.expect_value(t, w.m["h"], 8)
}
