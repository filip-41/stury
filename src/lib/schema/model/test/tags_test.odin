// Tag parsing, naming, roles and the rules a tag can state.
package model_test

import "core:testing"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
a_bound_on_an_enum_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	Color :: enum { Red = 1, Green }
	Painted :: struct { c: Color `model:">=2"` }
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Enum_Rule{type = Color, by_number = true}), nil)
	m, err := model.compile(&reg, Painted)
	defer model.error_destroy(err)
	defer model.destroy(&m)
	me, ok := err.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Bad_Tag, "%v", err)
}

@(test)
bad_tags_and_unsatisfiable_rules_refuse_compile :: proc(t: ^testing.T) {
	util.deadline(t)
	Text_Bound :: struct { s: string `model:">=1"` }
	Fraction_Divisor :: struct { n: i32 `model:"multiple_of=1.5"` }
	Fraction_Bound :: struct { n: i32 `model:">=1.5"` }
	Both_Roles :: struct { n: i32 `model:"read_only,write_only"` }
	Unknown_Format :: struct { s: string `model:"format=nope"` }
	Count_On_Number :: struct { n: i32 `model:"len>=1"` }
	Swallowed_Pattern :: struct { s: string `model:"pattern=^a,len>=1"` }
	Unsat_Range :: struct { n: u8 `model:">=300"` }
	Unsat_Fixed :: struct { xs: [3]int `model:"len>=4"` }
	Not_Null_Int :: struct { n: int `model:"not_null"` }

	check_bad :: proc(t: ^testing.T, $T: typeid, want_item: string, loc := #caller_location) {
		m, err := model.compile(nil, T)
		defer model.error_destroy(err)
		defer model.destroy(&m)
		me, ok := err.(model.Model_Error)
		testing.expectf(t, ok && me.kind == .Bad_Tag && me.want.text == want_item, "got %v, want Bad_Tag(%s)", err, want_item, loc = loc)
	}

	check_bad(t, Text_Bound, ">=1")
	check_bad(t, Fraction_Divisor, "multiple_of=1.5")
	check_bad(t, Fraction_Bound, ">=1.5")
	check_bad(t, Both_Roles, "write_only")
	check_bad(t, Unknown_Format, "format=nope")
	check_bad(t, Count_On_Number, "len>=1")
	check_bad(t, Swallowed_Pattern, "pattern=^a,len>=1")
	check_bad(t, Unsat_Range, ">=300")
	check_bad(t, Unsat_Fixed, "len>=4")
	check_bad(t, Not_Null_Int, "not_null")

	// Unknown registered field refused by compile.
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Field_Rule_Of{Room, "nope", ">=1"}), nil)
	m, uerr := model.compile(&reg, Room)
	defer model.error_destroy(uerr)
	defer model.destroy(&m)
	me, ok := uerr.(model.Model_Error)
	testing.expect(t, ok && me.kind == .Bad_Tag && me.want.type == Room && me.pointer == "nope")

	// Compile errors own strings past registry/plan teardown (C1+C2).
	Dup_Enum :: enum { Alpha, Beta }
	ereg: model.Registry
	testing.expect_value(t, model.register(&ereg, model.Enum_Rule{type = Dup_Enum, renames = {{member = "Alpha", name = "dup"}, {member = "Beta", name = "dup"}}}), nil)
	em, eerr := model.compile(&ereg, Dup_Enum); defer model.destroy(&em); defer model.error_destroy(eerr)
	model.destroy(&ereg)
	eme, eok := eerr.(model.Model_Error)
	testing.expect(t, eok && eme.kind == .Bad_Tag && eme.want.text == "dup")

	Dup_Field :: struct { a: int `stury:"same"`, b: int `stury:"same"` }
	dm, derr := model.compile(nil, Dup_Field); defer model.destroy(&dm); defer model.error_destroy(derr)
	dme, dok := derr.(model.Model_Error)
	testing.expect(t, dok && dme.kind == .Bad_Tag && dme.want.text == "same")

	// `using`-flattened member lookup in register/default (C4).
	Emb :: struct { inner: int }
	Outer_Use :: struct { using emb: Emb }
	ureg: model.Registry; defer model.destroy(&ureg)
	testing.expect_value(t, model.register(&ureg, model.Field_Rule_Of{Outer_Use, "inner", ">=5"}), nil)
	testing.expect_value(t, model.register(&ureg, Outer_Use, "inner", 7), nil)
	um, ucerr := model.compile(&ureg, Outer_Use); defer model.destroy(&um); defer model.error_destroy(ucerr)
	testing.expect_value(t, ucerr, nil)
	uv: Outer_Use
	testing.expect_value(t, both_load(t, &um, `{}`, &uv), nil)
	testing.expect_value(t, uv.inner, 7)
}

@(test)
naming_renames_and_forbid_extra_and_roles :: proc(t: ^testing.T) {
	util.deadline(t)
	User :: struct {
		user_id:    i64 `model:"read_only"`,
		first_name: string `model:"len>=2"`,
		secret_key: string `model:"write_only"`,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Naming{fields = .Camel}), nil)
	testing.expect_value(t, model.register(&reg, User, model.Extra.Forbid), nil)

	m, cerr := model.compile(&reg, User)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	u: User
	defer model.free_value(&u, type_info_of(User), context.allocator)
	testing.expect_value(t, both_load(t, &m, `{"firstName":"ada","secretKey":"pw"}`, &u), nil)
	testing.expect(t, u.first_name == "ada" && u.secret_key == "pw" && u.user_id == 0)

	// Unknown field refused under Extra.Forbid.
	for path in Load_Path {
		u2: User
		defer model.free_value(&u2, type_info_of(User), context.allocator)
		sink: model.Sink
		defer model.destroy(&sink)
		err := load_by(path, &m, `{"firstName":"ada","secretKey":"pw","extra":1}`, &u2, &sink)
		defer model.error_destroy(err)
		expect_kind(t, err, .Not_Allowed)
		testing.expect(t, len(sink.entries) == 1 && sink.entries[0].kind == .Not_Allowed && sink.entries[0].pointer == "/extra")
	}

	// Dump omits write_only and includes read_only.
	u.user_id = 99
	text, derr := dumped(&m, &u)
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, `{"userId":99,"firstName":"ada"}`)

	// The load and dump schemas judge the texts the load and the dump take.
	lplan := compile_schema_check(t, &m, .Load)
	defer check.plan_destroy(&lplan)

	ok_res := mock.check_text(`{"firstName":"ada","secretKey":"pw"}`, &lplan)
	defer check.result_destroy(&ok_res)
	testing.expect(t, ok_res.valid)

	bad_res := mock.check_text(`{"firstName":"ada","secretKey":"pw","extra":1}`, &lplan)
	defer check.result_destroy(&bad_res)
	testing.expect(t, !bad_res.valid)

	dplan := compile_schema_check(t, &m, .Dump)
	defer check.plan_destroy(&dplan)
	dump_res := mock.check_text(text, &dplan)
	defer check.result_destroy(&dump_res)
	testing.expect(t, dump_res.valid)
}

@(private = "file")
Far_Member :: struct {
	// Nested 16-bit dimensions keep each array count under Windows Odin's single-digit BigInt limit (< 1<<28)
	// while placing `x` at offset `1 << 32`.
	pad: [1 << 16][1 << 16]u8,
	x:   int,
}

// A member past the 32-bit offset of the stream record is refused, not truncated.
@(test)
member_offset_past_u32_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	when size_of(uintptr) == 8 {
		m, err := model.compile(nil, Far_Member)
		defer model.error_destroy(err)
		defer model.destroy(&m)
		me, is_me := err.(model.Model_Error)
		testing.expect(t, is_me)
		testing.expect_value(t, me.kind, model.Error_Kind.Unsupported)
	}
}

@(private = "file")
Arm_A :: struct { x: int }

@(private = "file")
Arm_B :: struct { y: int }

@(private = "file")
Inner_Tagged :: union { Arm_A, Arm_B }

@(private = "file")
Outer_Tagged :: union { Inner_Tagged, int }

// An object with a tag loads only into a struct arm, so a union arm of a tagged union is refused.
@(test)
union_arm_of_tagged_union_is_refused :: proc(t: ^testing.T) {
	util.deadline(t)
	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Union_Rule{type = Outer_Tagged, mode = .Tag, tag = "kind"}), nil)
	m, err := model.compile(&reg, Outer_Tagged)
	defer model.error_destroy(err)
	defer model.destroy(&m)
	me, is_me := err.(model.Model_Error)
	testing.expect(t, is_me)
	testing.expect_value(t, me.kind, model.Error_Kind.Unsupported)
}

@(private = "file")
Escaped :: struct {
	a: int `stury:"a\,b"`,
	b: int `stury:"\-"`,
	c: int `stury:" secret"`,
	d: int `stury:"\secret"`,
}

@(private = "file")
Misspelled :: struct {
	b: int `stury:"bb,requird"`,
}

// A member's tag reads as `lib/ops/typed` reads it: a backslash makes the byte after it part of the name, a name is
// not trimmed, and a flag no load or dump reads is refused.
@(test)
format_tags_read_as_typed_reads_them :: proc(t: ^testing.T) {
	util.deadline(t)
	m, err := model.compile(nil, Escaped)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	v: Escaped
	testing.expect_value(t, both_load(t, &m, `{"a,b": 3, "-": 4, " secret": 5, "secret": 6}`, &v), nil)
	testing.expect_value(t, v, Escaped{3, 4, 5, 6})
	text, derr := dumped(&m, &v)
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, `{"a,b":3,"-":4," secret":5,"secret":6}`)

	bad, berr := model.compile(nil, Misspelled)
	defer model.destroy(&bad)
	me, ok := berr.(model.Model_Error)
	testing.expectf(t, ok && me.kind == .Bad_Tag && me.want.text == "requird", "got %v", berr)
	model.error_destroy(berr)
}

@(test)
enum_rules_bit_sets_and_extra_collision :: proc(t: ^testing.T) {
	util.deadline(t)
	Color :: enum u8 {
		Red,
		Dark_Green,
		Blue,
	}
	Status :: enum i16 {
		Ok  = 200,
		Bad = 400,
	}
	Flags :: bit_set[Color]
	Item :: struct {
		color:  Color,
		status: Status,
		flags:  Flags `model:"len>=1,optional"`,
		extra:  map[string]int `stury:",unknown"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, model.Naming{enum_members = .Kebab}), nil)
	testing.expect_value(t, model.register(&reg, model.Enum_Rule{type = Color, renames = {{member = "Red", name = "crimson"}}}), nil)
	testing.expect_value(t, model.register(&reg, model.Enum_Rule{type = Status, by_number = true}), nil)

	m, cerr := model.compile(&reg, Item)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v: Item
	defer model.free_value(&v, type_info_of(Item), context.allocator)
	src := `{"color":"crimson","status":200,"flags":["dark-green","blue"],"bonus":9}`
	testing.expect_value(t, both_load(t, &m, src, &v), nil)
	testing.expect(t, v.color == .Red && v.status == .Ok && v.flags == {.Dark_Green, .Blue} && v.extra["bonus"] == 9)

	text, derr := dumped(&m, &v, {check = true})
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, src)

	// Colliding extra key is refused on both `validate` and `dump`.
	v.extra["color"] = 1
	defer delete_key(&v.extra, "color")
	verr := model.validate(&m, &v)
	defer model.error_destroy(verr)
	expect_kind(t, verr, .Duplicate_Key)
	_, derr2 := dumped(&m, &v)
	defer model.error_destroy(derr2)
	expect_kind(t, derr2, .Duplicate_Key)
}
