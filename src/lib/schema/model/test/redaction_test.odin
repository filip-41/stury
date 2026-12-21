// Secret redaction in dumps and error diagnostics.
package model_test

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

// A name spelled `secret ` with a space is a member of that name, as the exact spelling `secret` is the flag.
@(test)
a_secret_with_a_space_names_a_member :: proc(t: ^testing.T) {
	util.deadline(t)
	Spaced :: struct { x: int `stury:"secret ,omitempty"` }
	m, err := model.compile(nil, Spaced)
	defer model.destroy(&m)
	testing.expect_value(t, err, nil)
	v := Spaced{x = 3}
	text, derr := dumped(&m, &v)
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, text, `{"secret ":3}`)
}

@(test)
sink_error_codes_and_entry_messages :: proc(t: ^testing.T) {
	util.deadline(t)
	Simple :: struct {
		name:  string `model:"len>=2"`,
		level: int,
		nick:  string,
	}
	m, cerr := model.compile(nil, Simple)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		v: Simple
		defer model.free_value(&v, type_info_of(Simple), context.allocator)

		err := load_by(path, &m, `{"name": "a", "level": "x"}`, &v, &sink)
		defer model.error_destroy(err)
		expect_kind(t, err, .Too_Short)
		testing.expect_value(t, len(sink.entries), 3)
		if len(sink.entries) != 3 {
			continue
		}

		testing.expect_value(t, sink.entries[0].pointer, "/name")
		testing.expect_value(t, model.error_code(sink.entries[0].kind), "too_short")
		testing.expect_value(t, sink.entries[1].pointer, "/level")
		testing.expect_value(t, model.error_code(sink.entries[1].kind), "wrong_kind")
		testing.expect_value(t, sink.entries[2].pointer, "/nick")
		testing.expect_value(t, model.error_code(sink.entries[2].kind), "missing_field")
	}
}

@(test)
zero_sink_under_a_memory_budget_keeps_the_callers_allocator :: proc(t: ^testing.T) {
	util.deadline(t)
	Rec :: struct {
		name: string `model:"len>=2"`,
	}
	m, cerr := model.compile(nil, Rec)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	sink: model.Sink
	defer model.destroy(&sink)
	v := Rec{name = "a"}
	for _ in 0 ..< 2 {
		err := model.validate(&m, &v, &sink, model.Load_Opts{budget = {memory = 1 << 20}})
		defer model.error_destroy(err)
		expect_kind(t, err, .Too_Short)
		testing.expect_value(t, len(sink.entries), 1)
		testing.expect(t, sink.allocator == context.allocator)
		model.sink_clear(&sink)
	}
}

@(test)
entry_message_reports_an_allocator_that_cannot_hold_it :: proc(t: ^testing.T) {
	util.deadline(t)
	buf: [96]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	long: [200]u8
	for &c in long { c = 'x' }
	entry := model.Error_Entry{kind = .Wrong_Kind, pointer = "/f", operand = string(long[:])}
	_, err := model.entry_message(entry, mem.arena_allocator(&arena))
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
}

@(test)
problem_messages_follow_the_redaction_pattern_grammar :: proc(t: ^testing.T) {
	util.deadline(t)
	Case :: struct {
		pattern, pointer: string,
		masked:           bool,
	}
	cases := [?]Case{
		{"", "/a", true},
		{"/a", "/a", true},
		{"/a", "/a/b", true},
		{"/a/b", "/a", false},
		{"/*/n", "/items/n", true},
		{"/items/*/n", "/items/3/n", true},
		{"/items/*/n", "/items/3/m", false},
		{"/a~1b", "/a~1b/c", true},
		{"/a", "/ab", false},
		{"/~2", "/*", false},
		{"", "", true},
	}
	for c in cases {
		e := model.Error_Entry{kind = .Wrong_Kind, pointer = c.pointer, operand = "visible"}
		msg, err := model.entry_message(e, context.temp_allocator, {redact_paths = {c.pattern}})
		testing.expect_value(t, err, nil)
		testing.expectf(t, (msg == "Value does not fit the field's type ([REDACTED])") == c.masked, "%q against %q gave %q", c.pattern, c.pointer, msg)
	}
}

@(test)
redaction_secret_tags_dump_and_custom_mask :: proc(t: ^testing.T) {
	util.deadline(t)
	Creds :: struct {
		user:       string,
		password:   string `stury:"secret"`,
		api_key:    string `json:"api_key,secret"`,
		pin:        int    `model:">=1000,secret"`,
		paired_tok: string `json:"tok" stury:"secret"`,
	}

	m, cerr := model.compile(nil, Creds, {tag = "json"})
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	{
		c := Creds{
			user       = "ada",
			password   = "hunter2",
			api_key    = "sk-live-999",
			pin        = 4321,
			paired_tok = "bearer-xyz",
		}

		plain, perr := dumped(&m, &c, {}, nil, a)
		testing.expect_value(t, perr, nil)
		testing.expect(t, strings.contains(plain, `"password":"hunter2"`))
		testing.expect(t, strings.contains(plain, `"api_key":"sk-live-999"`))
		testing.expect(t, strings.contains(plain, `"pin":4321`))
		testing.expect(t, strings.contains(plain, `"tok":"bearer-xyz"`))

		rs, rerr := dumped(&m, &c, {redact = true}, nil, a)
		testing.expect_value(t, rerr, nil)
		testing.expect(t, strings.contains(rs, `"user":"ada"`))
		testing.expect(t, strings.contains(rs, `"password":"[REDACTED]"`))
		testing.expect(t, strings.contains(rs, `"api_key":"[REDACTED]"`))
		testing.expect(t, strings.contains(rs, `"pin":"[REDACTED]"`))
		testing.expect(t, strings.contains(rs, `"tok":"[REDACTED]"`))
		testing.expect(t, !strings.contains(rs, "hunter2"))
		testing.expect(t, !strings.contains(rs, "sk-live-999"))
		testing.expect(t, !strings.contains(rs, "4321"))
		testing.expect(t, !strings.contains(rs, "bearer-xyz"))

		masked, merr := dumped(&m, &c, {redact = true, redact_mask = "<hidden>"}, nil, a)
		testing.expect_value(t, merr, nil)
		testing.expect(t, strings.contains(masked, `"password":"<hidden>"`))
		testing.expect(t, strings.contains(masked, `"user":"ada"`))
		testing.expect(t, !strings.contains(masked, "hunter2"))
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
redaction_arbitrary_paths_and_wildcards :: proc(t: ^testing.T) {
	util.deadline(t)
	Header :: struct {
		name:  string,
		value: string,
	}
	Nested :: struct {
		auth:    struct { token: string, region: string },
		headers: []Header,
		meta:    map[string]string,
	}

	m, cerr := model.compile(nil, Nested)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	meta := make(map[string]string)
	defer delete(meta)
	meta["public"] = "ok"
	meta["secret_note"] = "do-not-leak"

	v := Nested{
		auth    = {token = "tok-abc", region = "eu"},
		headers = {{name = "Authorization", value = "Bearer 123"}, {name = "Accept", value = "application/json"}},
		meta    = meta,
	}
	paths := []string{"/auth/token", "/headers/*/value", "/meta/secret_note"}

	s, err := dumped(&m, &v, {redact_paths = paths, redact_mask = "MASKED"})
	testing.expect_value(t, err, nil)
	testing.expect(t, strings.contains(s, `"region":"eu"`))
	testing.expect(t, strings.contains(s, `"token":"MASKED"`))
	testing.expect(t, strings.contains(s, `"value":"MASKED"`))
	testing.expect(t, strings.contains(s, `"public":"ok"`))
	testing.expect(t, strings.contains(s, `"secret_note":"MASKED"`))
	testing.expect(t, strings.contains(s, `"name":"Accept"`))
	testing.expect(t, !strings.contains(s, "tok-abc"))
	testing.expect(t, !strings.contains(s, "Bearer 123"))
	testing.expect(t, !strings.contains(s, "application/json"))
	testing.expect(t, !strings.contains(s, "do-not-leak"))

	root_s, rserr := dumped(&m, &v, {redact_paths = {""}})
	testing.expect(t, rserr == nil && root_s == `"[REDACTED]"`)
	meta["*"] = "star-val"
	t2, t2err := dumped(&m, &v, {redact_paths = {"/~2"}})
	testing.expect(t, t2err == nil && strings.contains(t2, `"*":"star-val"`))
	sm, smerr := model.compile(nil, string); defer model.destroy(&sm); testing.expect_value(t, smerr, nil)
	sv := "secret"; ss, sserr := dumped(&sm, &sv, {redact_paths = {""}})
	testing.expect(t, sserr == nil && ss == `"[REDACTED]"`)
}

@(test)
redaction_errors_and_problem_never_leak_secrets :: proc(t: ^testing.T) {
	util.deadline(t)
	Login :: struct {
		username: string `model:"len>=3"`,
		password: string `model:"len>=8,secret"`,
		note:     string `model:"len>=4"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register(&reg, Login, "password", proc(pw: string, r: ^model.Report) {
		if pw == "secret12345" {
			model.fail(r, "rejected password value: secret12345")
		}
	}), nil)

	m, cerr := model.compile(&reg, Login)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		out: Login
		defer model.free_value(&out, type_info_of(Login), context.allocator)
		err := load_by(path, &m, `{"username":"ab","password":"secret12345","note":"hi"}`, &out, &sink)
		defer model.error_destroy(err)
		expect_kind(t, err, .Too_Short)
		testing.expect_value(t, len(sink.entries), 3)

		found_pw := false
		for e in sink.entries {
			if e.pointer == "/password" {
				found_pw = true
				testing.expect(t, e.secret)
				testing.expect(t, !strings.contains(e.want.text, "secret12345"))
				testing.expect(t, !strings.contains(e.operand, "secret12345"))
			}
		}
		testing.expect(t, found_pw)

		for e in sink.entries {
			msg, merr := model.entry_message(e, context.temp_allocator, {redact_mask = "[HIDDEN]", redact_paths = {"/note"}})
			testing.expect_value(t, merr, runtime.Allocator_Error.None)
			testing.expect(t, !strings.contains(msg, "secret12345"))
			if e.pointer == "/password" || e.pointer == "/note" {
				testing.expect(t, strings.contains(msg, "[HIDDEN]"))
			} else if e.pointer == "/username" {
				testing.expect(t, strings.contains(msg, "at least 3"))
			}
		}
	}

	{
		bad := Login{username = "ada", password = "secret12345", note = "okay"}
		sink: model.Sink
		defer model.destroy(&sink)
		verr := model.validate(&m, &bad, &sink)
		expect_kind(t, verr, .Custom)
		testing.expect_value(t, len(sink.entries), 1)
		testing.expect(t, sink.entries[0].secret)
		testing.expect(t, !strings.contains(sink.entries[0].want.text, "secret12345"))
	}
}

@(test)
secret_with_judged_unique_one_match_schema_and_stury_flags :: proc(t: ^testing.T) {
	util.deadline(t)

	Arm_A :: struct { a: int }
	Arm_B :: struct { a: int }
	Ambig :: union { Arm_A, Arm_B }
	Vault :: struct {
		codes:  []string `model:"unique,secret"`,
		token:  string   `stury:"secret,omitempty"`,
		choice: Ambig    `model:"secret,optional"`,
	}

	reg: model.Registry
	defer model.destroy(&reg)
	testing.expect_value(t, model.register_union(&reg, model.Union_Rule{type = Ambig, mode = .One_Match}), nil)
	testing.expect_value(t, model.register(&reg, Vault, proc(v: Vault, r: ^model.Report) {
		if v.token == "leaked-val" {
			model.fail_at(r, "token", "bad token leaked-val")
		}
	}), nil)

	m, cerr := model.compile(&reg, Vault)
	defer model.destroy(&m)
	testing.expect_value(t, cerr, nil)

	v_empty := Vault{codes = {"a", "b"}, token = ""}
	d_empty, derr1 := dumped(&m, &v_empty, {redact = true})
	testing.expect_value(t, derr1, nil)
	testing.expect(t, !strings.contains(d_empty, `"token"`))
	testing.expect(t, strings.contains(d_empty, `"codes":"[REDACTED]"`))

	v_full := Vault{codes = {"a", "b"}, token = "supersecret"}
	d_full, derr2 := dumped(&m, &v_full, {redact = true})
	testing.expect_value(t, derr2, nil)
	testing.expect(t, strings.contains(d_full, `"token":"[REDACTED]"`))
	testing.expect(t, !strings.contains(d_full, "supersecret"))

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		out: Vault
		defer model.free_value(&out, type_info_of(Vault), context.allocator)
		err := load_by(path, &m, `{"codes":["dup","dup"]}`, &out, &sink)
		defer model.error_destroy(err)
		expect_kind(t, err, .Not_Unique)
		testing.expect(t, len(sink.entries) >= 1 && sink.entries[0].kind == .Not_Unique && sink.entries[0].secret)

		msg, merr := model.entry_message(sink.entries[0], context.temp_allocator)
		testing.expect_value(t, merr, runtime.Allocator_Error.None)
		testing.expect(t, strings.contains(msg, "[REDACTED]"))
	}
	{
		bad_v := Vault{codes = {"dup", "dup"}}
		sink: model.Sink
		defer model.destroy(&sink)
		verr := model.validate(&m, &bad_v, &sink)
		expect_kind(t, verr, .Not_Unique)
		testing.expect(t, len(sink.entries) >= 1 && sink.entries[0].kind == .Not_Unique && sink.entries[0].secret)
	}

	for path in Load_Path {
		sink: model.Sink
		defer model.destroy(&sink)
		out: Vault
		defer model.free_value(&out, type_info_of(Vault), context.allocator)
		err := load_by(path, &m, `{"codes":["ok"],"choice":{"a":1}}`, &out, &sink)
		defer model.error_destroy(err)
		expect_kind(t, err, .Many_Arms)
		found_choice := false
		for e in sink.entries {
			if e.pointer == "/choice" {
				found_choice = true
				testing.expect(t, e.secret)
			}
		}
		testing.expect(t, found_choice)
	}

	{
		bad_v := Vault{codes = {"x"}, token = "leaked-val"}
		sink: model.Sink
		defer model.destroy(&sink)
		verr := model.validate(&m, &bad_v, &sink)
		expect_kind(t, verr, .Custom)
		testing.expect(t, len(sink.entries) == 1 && sink.entries[0].secret)
		testing.expect(t, !strings.contains(sink.entries[0].want.text, "leaked-val"))
	}

	{
		Secret_Box :: struct {
			a: int `model:"optional"`,
			b: int `model:"optional"`,
		}
		Holder :: struct {
			box: Secret_Box `stury:"secret"`,
		}
		frag := mock.db_init()
		defer rules.description_destroy(&frag.d)
		_ = mock.db_node(&frag, mock.make_node({.Object}, {min_members = 1}))

		reg2: model.Registry
		defer model.destroy(&reg2)
		testing.expect_value(t, model.register_schema(&reg2, Secret_Box, &frag.d), runtime.Allocator_Error.None)

		hm, hcerr := model.compile(&reg2, Holder)
		defer model.destroy(&hm)
		testing.expect_value(t, hcerr, nil)

		for path in Load_Path {
			sink: model.Sink
			defer model.destroy(&sink)
			out: Holder
			defer model.free_value(&out, type_info_of(Holder), context.allocator)
			herr := load_by(path, &hm, `{"box":{}}`, &out, &sink)
			defer model.error_destroy(herr)
			expect_kind(t, herr, .Too_Few)
			testing.expect(t, len(sink.entries) >= 1 && sink.entries[0].kind == .Too_Few && sink.entries[0].secret)
		}
	}
}
