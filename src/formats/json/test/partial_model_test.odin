package json_tests

import "core:testing"
import "stury:formats/json"
import "stury:lib/schema/model"
import "stury:testkit"

@(test)
json_partial_feed_streams_chunks_and_validates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	User :: struct {
		name: string,
		age:  int      `model:">=0"`,
		tags: []string `model:"optional"`,
	}

	m, cerr := model.compile(nil, User)
	testing.expect_value(t, cerr, nil)
	defer model.destroy(&m)

	// 1. Byte-by-byte streaming of a valid JSON object.
	{
		full := `{"name":"ada","age":36,"tags":["math","code"]}`
		out: User
		defer model.free_value(&out, type_info_of(User), context.allocator)
		st: model.Partial_Stream(User)
		testing.expect_value(t, model.partial_init(&st, &m, &out), nil)
		defer model.partial_destroy(&st)

		res: model.Partial_Result
		for cut := 1; cut <= len(full); cut += 1 {
			is_last := cut == len(full)
			res = json.partial_feed(&st, transmute([]u8)full[:cut], 0, is_last, .Json)
			if !is_last {
				testing.expectf(t, res.status == .Partial || res.status == .Complete, "cut=%d: got status=%v err=%v", cut, res.status, res.err)
			}
			if res.status == .Complete {
				break
			}
		}
		testing.expect_value(t, res.status, model.Partial_Status.Complete)
		testing.expect_value(t, out.name, "ada")
		testing.expect_value(t, out.age, 36)
		testing.expect_value(t, len(out.tags), 2)
		testing.expect_value(t, out.tags[0], "math")
		testing.expect_value(t, out.tags[1], "code")
	}

	// 2. Multi-window JSONC with comments + early validation failure on negative age.
	{
		bad := `// header` + "\n" + `{"name":"ada","age":-5,"tags":[]}`
		out: User
		defer model.free_value(&out, type_info_of(User), context.allocator)
		st: model.Partial_Stream(User)
		testing.expect_value(t, model.partial_init(&st, &m, &out), nil)
		defer model.partial_destroy(&st)

		p1 := `// header` + "\n" + `{"name":"ada",`
		r1 := json.partial_feed(&st, transmute([]u8)p1, 0, false, .Jsonc)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.name, "ada")

		r2 := json.partial_feed(&st, transmute([]u8)bad[r1.keep:], r1.keep, true, .Jsonc)
		defer model.error_destroy(r2.err, context.allocator)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
	}

	// 3. Invalid spec mid-stream rolls back active partial state cleanly with zero leaks.
	{
		out: User
		defer model.free_value(&out, type_info_of(User), context.allocator)
		st: model.Partial_Stream(User)
		testing.expect_value(t, model.partial_init(&st, &m, &out), nil)
		defer model.partial_destroy(&st)

		p1 := `{"name":"ada",`
		r1 := json.partial_feed(&st, transmute([]u8)p1, 0, false, .Json)
		testing.expect_value(t, r1.status, model.Partial_Status.Partial)
		testing.expect_value(t, out.name, "ada")

		p2 := `"age":1}`
		r2 := json.partial_feed(&st, transmute([]u8)p2, r1.keep, true, json.Spec(99))
		defer model.error_destroy(r2.err, context.allocator)
		testing.expect_value(t, r2.status, model.Partial_Status.Error)
		testing.expect_value(t, out.name, "")
	}
}
