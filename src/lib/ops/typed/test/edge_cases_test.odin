package typed_tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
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

	// 1. 65- and 130-column CSVs with matched columns at index 63, index 64, and only in 0..62.
	for ncols in ([]int{65, 130}) {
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

		Pick63 :: struct { c0: i64 `csv:"c0"`, c63: i64 `csv:"c63"` }
		r63: []Pick63
		testing.expect(t, mock_dsv_unmarshal(src, &r63) == nil)
		defer delete(r63)
		testing.expect(t, len(r63) == 4 && r63[3].c0 == 3000 && r63[3].c63 == 3063)

		Pick64 :: struct { c0: i64 `csv:"c0"`, c64: i64 `csv:"c64"` }
		r64: []Pick64
		testing.expect(t, mock_dsv_unmarshal(src, &r64) == nil)
		defer delete(r64)
		testing.expect(t, len(r64) == 4 && r64[3].c0 == 3000 && r64[3].c64 == 3064)

		PickLow :: struct { c0: i64 `csv:"c0"`, c10: i64 `csv:"c10"` }
		rlo: []PickLow
		testing.expect(t, mock_dsv_unmarshal(src, &rlo) == nil)
		defer delete(rlo)
		testing.expect(t, len(rlo) == 4 && rlo[3].c0 == 3000 && rlo[3].c10 == 3010)
	}

	// 2. `copy_span` OOM during replayed row must not SIGSEGV / underflow `frames`.
	Str1 :: struct { a: string `csv:"a"` }
	Str2 :: struct { a: string `csv:"a"`, b: string `csv:"b"` }
	p1, _ := typed.plan_make([]Str1, "csv")
	defer typed.plan_destroy(&p1)
	p2, _ := typed.plan_make([]Str2, "csv")
	defer typed.plan_destroy(&p2)
	csv1 := transmute([]u8)string("a\nhello\nworld\nagain\n")
	csv2 := transmute([]u8)string("a,b\nhello,x\nworld,y\nagain,z\n")
	for fail_at in 0 ..< 8 {
		f := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		a := testkit.failing_allocator(&f)
		out1: []Str1
		err1 := mock_dsv_unmarshal(csv1, &out1, uopts = {plan = &p1}, allocator = a)
		for row in out1 { delete(row.a, a) }
		delete(out1, a)
		if err1 != nil {
			testing.expect(t, err1 == runtime.Allocator_Error.Out_Of_Memory)
		}
		f2 := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		a2 := testkit.failing_allocator(&f2)
		out2: []Str2
		err2 := mock_dsv_unmarshal(csv2, &out2, uopts = {plan = &p2}, allocator = a2)
		for row in out2 { delete(row.a, a2); delete(row.b, a2) }
		delete(out2, a2)
		if err2 != nil {
			testing.expect(t, err2 == runtime.Allocator_Error.Out_Of_Memory)
		}
	}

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
	m_first := make(map[string]string)
	m_first["keep"] = "orig"
	defer {
		for k, v in m_first {
			if k != "keep" { delete(k); delete(v) }
		}
		delete(m_first)
	}
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string(`{"a":"v1","\u0061":"v2"}`), &m_first, opts = {dups = .First}) == nil)
	testing.expect_value(t, m_first["a"], "v1")

	m_last := make(map[string]string)
	m_last["keep"] = "orig"
	defer {
		for k, v in m_last {
			if k != "keep" { delete(k); delete(v) }
		}
		delete(m_last)
	}
	testing.expect(t, mock_json_unmarshal(transmute([]u8)string(`{"a":"v1","\u0061":"v2"}`), &m_last, opts = {dups = .Last}) == nil)
	testing.expect_value(t, m_last["a"], "v2")

	// 3. `.Number` map keys decode canonically into `map[string]string` (e.g. `0x10` -> `"16"`).
	ym: map[string]string
	defer {
		for k, v in ym { delete(k); delete(v) }
		delete(ym)
	}
	testing.expect(t, typed.read(transmute([]u8)string("0x10:hex"), &ym, map[string]string, &MOCK_HEX_FMT, "yaml", {}, {}, context.allocator, typed.Text_Reader, walk_num_key_map) == nil)
	testing.expect_value(t, ym["16"], "hex")

	// 4. A top-level number is seconds since the epoch.
	ts: time.Time
	testing.expect_value(t, mock_json_unmarshal(transmute([]u8)string("12345"), &ts), nil)
	testing.expect_value(t, ts._nsec, 12345 * i64(time.Second))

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
	Wide65_Edge :: struct {
		f00, f01, f02, f03, f04, f05, f06, f07, f08, f09: i64,
		f10, f11, f12, f13, f14, f15, f16, f17, f18, f19: i64,
		f20, f21, f22, f23, f24, f25, f26, f27, f28, f29: i64,
		f30, f31, f32, f33, f34, f35, f36, f37, f38, f39: i64,
		f40, f41, f42, f43, f44, f45, f46, f47, f48, f49: i64,
		f50, f51, f52, f53, f54, f55, f56, f57, f58, f59: i64,
		f60, f61, f62, f63, f64:                          string,
	}
	w65_plan, _ := typed.plan_make(Wide65_Edge, "json")
	defer typed.plan_destroy(&w65_plan)
	w65: Wide65_Edge
	w65_err := mock_json_unmarshal(transmute([]u8)string(`{"f64":"x","f00":1}`), &w65, uopts = {plan = &w65_plan, borrow_strings = true}, opts = {scratch = mem.nil_allocator()})
	testing.expect(t, w65_err == runtime.Allocator_Error.Out_Of_Memory)

	hp_val := 7
	hp_ptr := &hp_val
	hp_plan, _ := typed.plan_make(^int, "json")
	defer typed.plan_destroy(&hp_plan)
	hp_err := mock_json_unmarshal(transmute([]u8)string("9"), &hp_ptr, uopts = {plan = &hp_plan}, opts = {scratch = mem.nil_allocator()})
	testing.expect(t, hp_err == runtime.Allocator_Error.Out_Of_Memory)

	// `Refusing_Reader` with `nil_allocator` scratch still detects <=64-key duplicates on stack.
	dup_small: struct { a: int `json:"a"` }
	dup_err := mock_json_unmarshal(transmute([]u8)string(`{"a":1,"a":2}`), &dup_small, opts = {dups = .Refuse, scratch = mem.nil_allocator()})
	dup_f, dup_ok := dup_err.(tape.Fault)
	testing.expect(t, dup_ok && dup_f.kind == .Duplicate_Key)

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

	Bit_Wrap :: struct { flags: bit_set[0 ..= 3] `json:"flags"` }
	bw: Bit_Wrap
	bw_err := mock_json_unmarshal(transmute([]u8)string(`{"flags":[1,99]}`), &bw, uopts = {path = &path})
	bw_f, bw_ok := bw_err.(tape.Fault)
	testing.expect(t, bw_ok && typed.Typed_Refusal(bw_f.detail) == .Above_Maximum && len(path) == 2)
	if len(path) == 2 {
		idx, is_i := path[1].(tape.Index)
		testing.expect(t, is_i && int(idx) == 1)
	}

	// 11. Tight `Budget.memory` with arena caller returns `Exceeded{.Memory}` cleanly.
	va: virtual.Arena
	_ = virtual.arena_init_growing(&va)
	defer virtual.arena_destroy(&va)
	mb := strings.builder_make()
	defer strings.builder_destroy(&mb)
	strings.write_byte(&mb, '{')
	for i in 0 ..< 200 {
		if i > 0 { strings.write_byte(&mb, ',') }
		fmt.sbprintf(&mb, `"k%d":"value-%d"`, i, i)
	}
	strings.write_byte(&mb, '}')
	m_out: map[string]string
	m_err := mock_json_unmarshal(transmute([]u8)strings.to_string(mb), &m_out, opts = {budget = {memory = 512}}, allocator = virtual.arena_allocator(&va))
	m_ex, m_is_ex := m_err.(tape.Exceeded)
	testing.expectf(t, m_is_ex && m_ex.kind == .Memory, "expected Memory exceeded, got %v", m_err)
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
unspellable_room :: proc "contextless" (_: []u8, _: tape.Node, _: ^tape.Format_Ext) -> int {
	return 0
}

@(private = "file")
unspellable_decode :: proc "contextless" (_: []u8, _: tape.Node, _: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	return "", false
}

@(private = "file")
unspellable_wide_number :: proc "contextless" (_: []u8, _: tape.Node) -> spell.Number {
	return {0, .Wide}
}

@(private = "file")
walk_single_binary_number :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	s := regs^
	tok := tape.Token{lo = 0, n = u32(len(src)), kind = .Number, role = .Value}
	a: hook.Action
	s, a = typed.text_hook(h, s, tok, unspellable_wide_number)
	regs^ = s
	if a == .Stop {
		return 0, nil, true
	}
	return u64(len(src)), nil, false
}

@(private = "file")
walk_array_binary_number :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, _: runtime.Allocator, _: ^runtime.Context) -> (u64, tape.Error, bool) {
	s := regs^
	toks := [3]tape.Token{
		{lo = 0, n = 0, kind = .Array, role = .Value},
		{lo = 0, n = u32(len(src)), kind = .Number, role = .Value},
		{lo = u64(len(src)), n = 0, kind = .End, role = .Value},
	}
	for tok in toks {
		a: hook.Action
		s, a = typed.text_hook(h, s, tok, unspellable_wide_number)
		if a == .Stop {
			regs^ = s
			return tok.lo, nil, true
		}
	}
	regs^ = s
	return u64(len(src)), nil, false
}

// CBOR tag byte `0xC3` (negative bignum) must only classify `.Unspellable` numbers as `.Below_Minimum` for CBOR formats,
// never for other `.Binary` formats (e.g. MsgPack where `0xC3` is unrelated).
@(test)
test_unspellable_binary_sign_is_cbor_only :: proc(t: ^testing.T) {
	testkit.deadline(t)

	cbor_fmt := tape.Format{
		name   = "mock_cbor",
		id     = tape.FORMAT_ID_CBOR,
		caps   = {.Binary},
		dups   = .Last,
		bounds = mock_bounds,
		decode = unspellable_decode,
		room   = unspellable_room,
		number = unspellable_wide_number,
	}
	msgpack_fmt := tape.Format{
		name   = "mock_msgpack",
		id     = tape.FORMAT_ID_MSGPACK,
		caps   = {.Binary},
		dups   = .Last,
		bounds = mock_bounds,
		decode = unspellable_decode,
		room   = unspellable_room,
		number = unspellable_wide_number,
	}

	raw_c3 := []u8{0xC3, 0x01}
	raw_c2 := []u8{0xC2, 0x01}

	// Scalar path (`number_cold`)
	v: i64
	e_cbor_neg := typed.read(raw_c3, &v, i64, &cbor_fmt, "cbor", {}, {}, context.allocator, typed.Text_Reader, walk_single_binary_number)
	f_cn, ok_cn := e_cbor_neg.(tape.Fault)
	testing.expectf(t, ok_cn && typed.Typed_Refusal(f_cn.detail) == .Below_Minimum, "CBOR 0xC3 scalar: got %v", e_cbor_neg)

	e_cbor_pos := typed.read(raw_c2, &v, i64, &cbor_fmt, "cbor", {}, {}, context.allocator, typed.Text_Reader, walk_single_binary_number)
	f_cp, ok_cp := e_cbor_pos.(tape.Fault)
	testing.expectf(t, ok_cp && typed.Typed_Refusal(f_cp.detail) == .Above_Maximum, "CBOR 0xC2 scalar: got %v", e_cbor_pos)

	e_mp_c3 := typed.read(raw_c3, &v, i64, &msgpack_fmt, "msgpack", {}, {}, context.allocator, typed.Text_Reader, walk_single_binary_number)
	f_mp, ok_mp := e_mp_c3.(tape.Fault)
	testing.expectf(t, ok_mp && typed.Typed_Refusal(f_mp.detail) == .Above_Maximum, "MsgPack 0xC3 scalar must not be Below_Minimum: got %v", e_mp_c3)

	// Bit-set path (`store_bit`)
	Bits :: bit_set[0 ..= 7]
	bs: Bits
	eb_cbor_neg := typed.read(raw_c3, &bs, Bits, &cbor_fmt, "cbor", {}, {}, context.allocator, typed.Text_Reader, walk_array_binary_number)
	fb_cn, okb_cn := eb_cbor_neg.(tape.Fault)
	testing.expectf(t, okb_cn && typed.Typed_Refusal(fb_cn.detail) == .Below_Minimum, "CBOR 0xC3 bit_set: got %v", eb_cbor_neg)

	eb_mp_c3 := typed.read(raw_c3, &bs, Bits, &msgpack_fmt, "msgpack", {}, {}, context.allocator, typed.Text_Reader, walk_array_binary_number)
	fb_mp, okb_mp := eb_mp_c3.(tape.Fault)
	testing.expectf(t, okb_mp && typed.Typed_Refusal(fb_mp.detail) == .Above_Maximum, "MsgPack 0xC3 bit_set must not be Below_Minimum: got %v", eb_mp_c3)
}

@(test)
rtti_adapter_helpers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Base :: struct { a: i32 }
	Sub :: struct { using b: Base, c: string }
	st := runtime.type_info_base(type_info_of(Sub)).variant.(^runtime.Type_Info_Struct)
	testing.expect(t, typed.is_plain_struct(st))
	testing.expect(t, typed.struct_field_is_using(st, 0))
	testing.expect(t, !typed.struct_field_is_using(st, 1))

	testing.expect(t, typed.is_utf8_string(runtime.type_info_base(type_info_of(string)).variant.(^runtime.Type_Info_String)))
	testing.expect(t, !typed.is_utf8_string(runtime.type_info_base(type_info_of(cstring)).variant.(^runtime.Type_Info_String)))
	testing.expect(t, typed.is_utf8_cstring(runtime.type_info_base(type_info_of(cstring)).variant.(^runtime.Type_Info_String)))

	testing.expect(t, typed.is_platform_int(runtime.type_info_base(type_info_of(i64)).variant.(^runtime.Type_Info_Integer)))
	testing.expect(t, typed.is_platform_float(runtime.type_info_base(type_info_of(f64)).variant.(^runtime.Type_Info_Float)))
	when ODIN_ENDIAN == .Little {
		testing.expect(t, typed.is_platform_int(runtime.type_info_base(type_info_of(i32le)).variant.(^runtime.Type_Info_Integer)))
		testing.expect(t, !typed.is_platform_int(runtime.type_info_base(type_info_of(i32be)).variant.(^runtime.Type_Info_Integer)))
		testing.expect(t, typed.is_platform_float(runtime.type_info_base(type_info_of(f64le)).variant.(^runtime.Type_Info_Float)))
		testing.expect(t, !typed.is_platform_float(runtime.type_info_base(type_info_of(f64be)).variant.(^runtime.Type_Info_Float)))
	}

	tm := typed.make_time_from_nsec(1_700_000_000_123_456_789)
	testing.expect_value(t, typed.time_nsec(tm), i64(1_700_000_000_123_456_789))

	m := make(map[string]i64)
	defer delete(m)
	mi := runtime.type_info_base(type_info_of(map[string]i64)).variant.(^runtime.Type_Info_Map).map_info
	rm := (^runtime.Raw_Map)(&m)
	k := "alpha"
	v := i64(99)
	_, serr := typed.raw_map_set(rm, mi, &k, &v)
	testing.expect_value(t, serr, runtime.Allocator_Error.None)
	testing.expect_value(t, typed.raw_map_len(rm^), 1)
	got := typed.raw_map_get(rm, mi, &k)
	testing.expect(t, got != nil && (^i64)(got)^ == 99)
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

// Regression test: `emit_doc_subtree` must run iteratively on deep documents (zero native recursion),
// stop propagating when `.Rest` is returned, and never underflow `Raw` spans on `.Skip`.
@(test)
emit_doc_subtree_iterative_and_skip_rest :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Deeply nested array (2500 levels) into recursive union without blowing native stack.
	Rec_Arr :: union {
		i64,
		[]Rec_Arr,
	}
	DEPTH :: 2500
	nodes := make([]tape.Node, DEPTH + 1)
	defer delete(nodes)
	for i in 0 ..< DEPTH {
		nodes[i] = {lo = u64(i), n = u32(DEPTH + 1 - i), kind = .Array, role = .Value, spelling = 1}
	}
	src_bytes := make([]u8, DEPTH + 1)
	defer delete(src_bytes)
	for i in 0 ..< DEPTH {
		src_bytes[i] = '['
	}
	src_bytes[DEPTH] = '7'
	nodes[DEPTH] = {lo = u64(DEPTH), n = 1, kind = .Number, role = .Value}

	doc := new(tape.Document)
	defer free(doc)
	doc^ = {src = src_bytes, nodes = nodes}

	@(static) g_doc: ^tape.Document
	g_doc = doc
	defer g_doc = nil
	walk_emit :: proc "contextless" (src: []u8, _: tape.Options, h: ^typed.Text_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		context = ctx^
		act: hook.Action
		emit_err: tape.Error
		typed.emit_doc_subtree(g_doc, tape.ROOT, h, regs, &act, mock_number, a, &emit_err)
		return u64(len(src)), emit_err, false
	}
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	root_val: Rec_Arr
	err := typed.read(doc.src, &root_val, Rec_Arr, &MOCK_JSON_FMT, "json", {}, {}, virtual.arena_allocator(&arena), typed.Text_Reader, walk_emit)
	testing.expectf(t, err == nil, "deep emit_doc_subtree failed: %v", err)
	cur := root_val
	for _ in 0 ..< DEPTH {
		arr, ok := cur.([]Rec_Arr)
		testing.expect(t, ok && len(arr) == 1)
		cur = arr[0]
	}
	leaf, lok := cur.(i64)
	testing.expect(t, lok && leaf == 7)

	// 2. `.Skip` on `.Raw` container with non-zero `lo` must not underflow `hi - lo`.
	raw_src := transmute([]u8)string(`{"r":{"a":1}}`)
	raw_nodes := []tape.Node{
		{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 1},
		{lo = 2, n = 1, kind = .String, role = .Key},
		{lo = 5, n = 3, kind = .Object, role = .Value, spelling = 1},
		{lo = 7, n = 1, kind = .String, role = .Key},
		{lo = 10, n = 1, kind = .Number, role = .Value},
	}
	doc^ = {src = raw_src, nodes = raw_nodes}
	Raw_Wrap :: struct { r: typed.Raw `json:"r"` }
	rw: Raw_Wrap
	rerr := typed.read(doc.src, &rw, Raw_Wrap, &MOCK_JSON_FMT, "json", {}, {borrow_strings = true}, context.allocator, typed.Text_Reader, walk_emit)
	testing.expectf(t, rerr == nil, "emit_doc_subtree Raw skip failed: %v", rerr)

	// 3. `.Rest` on container refusal stops walking siblings cleanly and reports the refusal.
	bad_nodes := []tape.Node{
		{lo = 0, n = 3, kind = .Array, role = .Value, spelling = 2},
		{lo = 1, n = 1, kind = .Object, role = .Value, spelling = 0},
		{lo = 4, n = 1, kind = .Number, role = .Value},
	}
	doc^ = {src = transmute([]u8)string(`[{} , 1]`), nodes = bad_nodes}
	nums: []i64
	defer delete(nums)
	berr := typed.read(doc.src, &nums, []i64, &MOCK_JSON_FMT, "json", {}, {}, context.allocator, typed.Text_Reader, walk_emit)
	bf, bok := berr.(tape.Fault)
	testing.expectf(t, bok && typed.Typed_Refusal(bf.detail) == .Expected_Integer, "expected refusal, got %v", berr)
}
