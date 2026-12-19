package yaml_tests

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit"
import "stury:lib/core/tape"
import "stury:lib/base/spell"
import "stury:formats/yaml"

@(test)
yaml11_booleans_nulls_and_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Case :: struct {
		raw:  string,
		v11:  tape.Kind,
		core: tape.Kind,
		txt:  string,
	}
	cases := [?]Case {
		// YAML 1.1 True forms
		{"y", .True, .String, "y"},
		{"Y", .True, .String, "Y"},
		{"yes", .True, .String, "yes"},
		{"Yes", .True, .String, "Yes"},
		{"YES", .True, .String, "YES"},
		{"true", .True, .True, "true"},
		{"True", .True, .True, "True"},
		{"TRUE", .True, .True, "TRUE"},
		{"on", .True, .String, "on"},
		{"On", .True, .String, "On"},
		{"ON", .True, .String, "ON"},
		// YAML 1.1 False forms
		{"n", .False, .String, "n"},
		{"N", .False, .String, "N"},
		{"no", .False, .String, "no"},
		{"No", .False, .String, "No"},
		{"NO", .False, .String, "NO"},
		{"false", .False, .False, "false"},
		{"False", .False, .False, "False"},
		{"FALSE", .False, .False, "FALSE"},
		{"off", .False, .String, "off"},
		{"Off", .False, .String, "Off"},
		{"OFF", .False, .String, "OFF"},
		// Non-matching mixed case stays string
		{"yEs", .String, .String, "yEs"},
		{"nO", .String, .String, "nO"},
		{"oN", .String, .String, "oN"},
		{"OfF", .String, .String, "OfF"},
		{"tRuE", .String, .String, "tRuE"},
		// Null forms
		{"~", .Null, .Null, "~"},
		{"null", .Null, .Null, "null"},
		{"Null", .Null, .Null, "Null"},
		{"NULL", .Null, .Null, "NULL"},
		{"", .Null, .Null, ""},
		// Quoted booleans & nulls MUST stay strings
		{`"yes"`, .String, .String, "yes"},
		{`'on'`, .String, .String, "on"},
		{`"no"`, .String, .String, "no"},
		{`'off'`, .String, .String, "off"},
		{`'y'`, .String, .String, "y"},
		{`"n"`, .String, .String, "n"},
		{`"~"`, .String, .String, "~"},
		{`""`, .String, .String, ""},
	}
	for c in cases {
		line := fmt.tprintf("v: %s\n", c.raw) if len(c.raw) > 0 else "v:\n"
		doc11, err11 := yaml.build(transmute([]u8)line, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer tape.destroy(&doc11)
		testing.expectf(t, err11 == nil, "1.1 %q: %v", line, err11)
		v11, p11 := tape.member({&doc11, nil}, tape.ROOT, "v")
		testing.expectf(t, p11 == .Found && doc11.nodes[v11].kind == c.v11, "1.1 %q: got %v want %v", line, doc11.nodes[v11].kind, c.v11)
		if c.v11 == .String {
			buf: [64]u8
			txt, ok := tape.node_text(&doc11, v11, buf[:])
			testing.expectf(t, ok && txt == c.txt, "1.1 %q: got %q want %q", line, txt, c.txt)
		}

		doc12, err12 := yaml.build(transmute([]u8)line)
		defer tape.destroy(&doc12)
		testing.expectf(t, err12 == nil, "1.2 %q: %v", line, err12)
		v12, p12 := tape.member({&doc12, nil}, tape.ROOT, "v")
		testing.expectf(t, p12 == .Found && doc12.nodes[v12].kind == c.core, "1.2 %q: got %v want %v", line, doc12.nodes[v12].kind, c.core)
	}

	// Block scalar `yes` stays string under YAML 1.1.
	blk_src := transmute([]u8)string("v: |-\n  yes\n")
	bdoc, berr := yaml.build(blk_src, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&bdoc)
	testing.expect_value(t, berr, nil)
	bv, _ := tape.member({&bdoc, nil}, tape.ROOT, "v")
	testing.expect_value(t, bdoc.nodes[bv].kind, tape.Kind.String)

	// Key resolution under YAML 1.1 vs 1.2 (`on: push` / `y: 1` vs `"on": push`).
	gha := transmute([]u8)string("on: push\n\"on\": quoted_push\nn: false_key\n\"n\": str_n\n")
	k11, k11_err := yaml.build(gha, .Yaml_1_2, {dups = .Refuse, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&k11)
	testing.expect_value(t, k11_err, nil)
	// Under 1.1, plain `on` resolves to `.True` (canonical key text `"true"`), distinct from `"on"` (`.String`).
	tval, tp := tape.member({&k11, nil}, tape.ROOT, "true")
	qval, qp := tape.member({&k11, nil}, tape.ROOT, "on")
	fval, fp := tape.member({&k11, nil}, tape.ROOT, "false")
	nval, np := tape.member({&k11, nil}, tape.ROOT, "n")
	testing.expect(t, tp == .Found && qp == .Found && fp == .Found && np == .Found)
	testing.expect_value(t, k11.nodes[tval - 1].kind, tape.Kind.True)
	testing.expect_value(t, k11.nodes[qval - 1].kind, tape.Kind.String)
	testing.expect_value(t, k11.nodes[fval - 1].kind, tape.Kind.False)
	testing.expect_value(t, k11.nodes[nval - 1].kind, tape.Kind.String)

	// Under 1.1 with `.Refuse`, `y: 1` and `on: 2` and `true: 3` collide as `.True` keys.
	dup_bool := transmute([]u8)string("y: 1\non: 2\n")
	_, dup_err := yaml.build(dup_bool, .Yaml_1_2, {dups = .Refuse, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	f_dup, is_f := dup_err.(tape.Fault)
	testing.expectf(t, is_f && f_dup.kind == .Duplicate_Key, "y vs on under 1.1: %v", dup_err)

	// Under 1.2 default, `y: 1` and `on: 2` are distinct string keys.
	k12, k12_err := yaml.build(dup_bool, .Yaml_1_2, {dups = .Refuse})
	defer tape.destroy(&k12)
	testing.expect_value(t, k12_err, nil)
}

@(test)
yaml11_numbers_and_no_sexagesimal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Int_Case :: struct {
		raw:  string,
		want: i64,
	}
	int_cases := [?]Int_Case {
		{"0", 0},
		{"-0", 0},
		{"+0", 0},
		{"00", 0},
		{"0755", 493},
		{"0644", 420},
		{"-0755", -493},
		{"+0755", 493},
		{"0_755", 493},
		{"1_000_000", 1_000_000},
		{"-1_234_567", -1_234_567},
		{"+42", 42},
		{"0x1_F", 31},
		{"-0x10", -16},
		{"+0xFF", 255},
		{"0b1010_0111", 167},
		{"-0b101", -5},
		{"+0b11", 3},
	}
	for c in int_cases {
		line := fmt.tprintf("v: %s\n", c.raw)
		doc, err := yaml.build(transmute([]u8)line, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "%q: %v", c.raw, err)
		v, p := tape.member({&doc, nil}, tape.ROOT, "v")
		testing.expectf(t, p == .Found && doc.nodes[v].kind == .Number, "%q: kind=%v", c.raw, doc.nodes[v].kind)
		num, ok := tape.node_number(&doc, v)
		testing.expectf(t, ok && num.kind == .Int && i64(num.bits) == c.want, "%q: got (%v, %d) want %d", c.raw, num.kind, i64(num.bits), c.want)
	}

	Float_Case :: struct {
		raw:  string,
		want: f64,
	}
	float_cases := [?]Float_Case {
		{"1_234.56", 1234.56},
		{"-1_000.25", -1000.25},
		{"08.5", 8.5},
		{".5", 0.5},
		{"5.", 5.0},
		{"1_000e2", 100000.0},
		{"1_000.5e-1", 100.05},
		{".inf", math.inf_f64(1)},
		{"+.Inf", math.inf_f64(1)},
		{"-.INF", math.inf_f64(-1)},
	}
	for c in float_cases {
		line := fmt.tprintf("v: %s\n", c.raw)
		doc, err := yaml.build(transmute([]u8)line, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "%q: %v", c.raw, err)
		v, _ := tape.member({&doc, nil}, tape.ROOT, "v")
		testing.expect_value(t, doc.nodes[v].kind, tape.Kind.Number)
		num, ok := tape.node_number(&doc, v)
		testing.expectf(t, ok && num.kind == .Float && transmute(f64)num.bits == c.want, "%q: got (%v, %v) want %v", c.raw, num.kind, transmute(f64)num.bits, c.want)
	}

	// `.nan`
	nan_doc, nan_err := yaml.build(transmute([]u8)string("v: .NaN\n"), .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&nan_doc)
	testing.expect_value(t, nan_err, nil)
	nv, _ := tape.member({&nan_doc, nil}, tape.ROOT, "v")
	nn, nok := tape.node_number(&nan_doc, nv)
	testing.expect(t, nok && nn.kind == .Float && math.is_nan(transmute(f64)nn.bits))

	// Strings that MUST NOT become numbers under YAML 1.1:
	// - Invalid octals (`08`, `09`, `018`, `-08`, `+09`, `0_`)
	// - YAML 1.2 `0o` octal (`0o10`)
	// - Sexagesimal (`1:20`, `80:80`, `190:20:30.15`, `0:10`, `-1:20`) — explicitly skipped!
	// - Leading underscore (`_100`), empty radix (`0x_`, `0b_`), version strings (`1.2.3`)
	str_cases := [?]string {
		"08", "09", "-08", "+09", "018", "0_", "0o10",
		"1:20", "80:80", "190:20:30.15", "0:10", "-1:20",
		"_100", "0x_", "0b_", "1.2.3", "._5",
	}
	for s in str_cases {
		line := fmt.tprintf("v: %s\n", s)
		doc, err := yaml.build(transmute([]u8)line, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "%q: %v", s, err)
		v, _ := tape.member({&doc, nil}, tape.ROOT, "v")
		testing.expectf(t, doc.nodes[v].kind == .String, "%q: got kind %v, want .String", s, doc.nodes[v].kind)
		buf: [64]u8
		txt, ok := tape.node_text(&doc, v, buf[:])
		testing.expectf(t, ok && txt == s, "%q: got %q", s, txt)
	}

	// Numeric key canonicalization & duplicate detection under YAML 1.1 (`0755 == 493`, `1_000 == 1000`, `0x1_F == 31`).
	for dup_s in ([?]string{"0755: a\n493: b\n", "1_000: a\n1000: b\n", "0x1_F: a\n31: b\n", "0b1010: a\n10: b\n"}) {
		_, derr := yaml.build(transmute([]u8)dup_s, .Yaml_1_2, {dups = .Refuse, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		df, ok := derr.(tape.Fault)
		testing.expectf(t, ok && df.kind == .Duplicate_Key, "%q: got %v, want Duplicate_Key", dup_s, derr)
	}
	// Quoted `"0755"` vs unquoted `0755` are distinct keys.
	dist_doc, dist_err := yaml.build(transmute([]u8)string("0755: a\n\"0755\": b\n"), .Yaml_1_2, {dups = .Refuse, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&dist_doc)
	testing.expect_value(t, dist_err, nil)
}

@(test)
yaml11_timestamps_and_explicit_tags :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Ts_Case :: struct {
		raw:  string,
		want: tape.Date_Kind,
	}
	ts_cases := [?]Ts_Case {
		{"2024-01-15", .Local_Date},
		{"2024-02-29", .Local_Date}, // leap year
		{"2000-02-29", .Local_Date}, // 400-year leap year
		{"2024-01-15T10:20:30Z", .Datetime},
		{"2024-01-15t10:20:30.123+02:00", .Datetime},
		{"2001-12-15 2:59:43.10 -5", .Datetime},
		{"2024-01-15 10:20:30", .Local_Datetime},
		{"2024-01-15T10:20:30", .Local_Datetime},
		{"2024-01-15T23:59:60Z", .Datetime}, // valid UTC leap second
		// Invalid calendar/time values MUST stay undated strings
		{"2024-02-30", .None},
		{"2023-02-29", .None},
		{"1900-02-29", .None},
		{"2024-13-01", .None},
		{"2024-00-10", .None},
		{"2024-01-00", .None},
		{"2024-01-32", .None},
		{"2024-04-31", .None},
		{"2024-1-5", .None},
		{"2024-01-15T24:00:00Z", .None},
		{"2024-01-15T10:60:00Z", .None},
		{"2024-01-15T10:20:60Z", .None},
		{"2024-01-15T10:20:30+24:00", .None},
		{"2024-01-15T10:20:30.", .None},
		// Quoted timestamps MUST stay undated strings
		{`'2024-01-15'`, .None},
		{`"2024-01-15T10:20:30Z"`, .None},
	}
	for c in ts_cases {
		line := fmt.tprintf("v: %s\n", c.raw)
		doc, err := yaml.build(transmute([]u8)line, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "%q: %v", c.raw, err)
		v, _ := tape.member({&doc, nil}, tape.ROOT, "v")
		testing.expect_value(t, doc.nodes[v].kind, tape.Kind.String)
		got := tape.date_kind(&doc, v)
		testing.expectf(t, got == c.want, "%q: date_kind=%v want %v", c.raw, got, c.want)
		if c.want != .None {
			testing.expect(t, .Dates in doc.flags && .Tag in doc.present)
			testing.expect_value(t, tape.style(&doc, v), tape.Style.Plain)
		}
	}

	// Multiline plain scalar timestamp (goes through `resolve_emitted_scalar`).
	ml_ts := transmute([]u8)string("v:\n  2024-01-15\n")
	mldoc, mlerr := yaml.build(ml_ts, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&mldoc)
	testing.expect_value(t, mlerr, nil)
	mlv, _ := tape.member({&mldoc, nil}, tape.ROOT, "v")
	testing.expect_value(t, tape.date_kind(&mldoc, mlv), tape.Date_Kind.Local_Date)

	// Explicit tags under YAML 1.1 (`!!str`, `!!bool`, `!!int`, `!!float`, `!!null`, `!!timestamp`).
	ok_tags := [?]struct {
		src:  string,
		kind: tape.Kind,
	} {
		{"v: !!str yes\n", .String},
		{"v: !!str 0755\n", .String},
		{"v: !!str 2024-01-15\n", .String},
		{"v: !!bool yes\n", .True},
		{"v: !!bool \"on\"\n", .True},
		{"v: !!bool NO\n", .False},
		{"v: !!bool 'y'\n", .True},
		{"v: !!bool \"n\"\n", .False},
		{"v: !!int 0755\n", .Number},
		{"v: !!int \"0755\"\n", .Number},
		{"v: !!int |-\n  0755\n", .Number},
		{"v: !!int 1_000_000\n", .Number},
		{"v: !!int \"0b1010\"\n", .Number},
		{"v: !!float 1_234.56\n", .Number},
		{"v: !!float 42\n", .Number},
		{"v: !!null ~\n", .Null},
		{"v: !!timestamp 2024-01-15\n", .String},
		{"v: !!timestamp \"2024-01-15T10:20:30Z\"\n", .String},
		{"v: !!timestamp 2001-12-15 2:59:43.10 -5\n", .String},
	}
	for c in ok_tags {
		doc, err := yaml.build(transmute([]u8)c.src, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "tag %q: %v", c.src, err)
		v, _ := tape.member({&doc, nil}, tape.ROOT, "v")
		testing.expectf(t, doc.nodes[v].kind == c.kind, "tag %q: kind=%v want %v", c.src, doc.nodes[v].kind, c.kind)
	}
	// Verify `!!int "0755"` and `!!int |-\n  0755\n` both decode to octal 493!
	for oct_src in ([?]string{"v: !!int \"0755\"\n", "v: !!int |-\n  0755\n"}) {
		odoc, oerr := yaml.build(transmute([]u8)oct_src, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer tape.destroy(&odoc)
		testing.expect_value(t, oerr, nil)
		ov, _ := tape.member({&odoc, nil}, tape.ROOT, "v")
		onum, ook := tape.node_number(&odoc, ov)
		testing.expectf(t, ook && onum.kind == .Int && i64(onum.bits) == 493, "%q: got (%v, %d)", oct_src, onum.kind, i64(onum.bits))
	}

	// Invalid explicit tags under YAML 1.1 MUST fail with `.Tag_Mismatch`.
	bad_tags := [?]string {
		"v: !!bool maybe\n",
		"v: !!int 08\n",
		"v: !!int 0o10\n",
		"v: !!int 1:20\n",
		"v: !!timestamp 2024-02-30\n",
		"v: !!timestamp not-a-date\n",
		"v: !!timestamp [1, 2]\n",
	}
	for bad in bad_tags {
		src := transmute([]u8)bad
		opts := yaml.Options{format = tape.Yaml_Options{dialect = .Yaml_1_1}}
		testing.expectf(t, faults_with(yaml.validate(src, .Yaml_1_2, opts), .Tag_Mismatch), "validate %q", bad)
		_, berr := yaml.build(src, .Yaml_1_2, opts)
		testing.expectf(t, faults_with(berr, .Tag_Mismatch), "build %q: %v", bad, berr)
	}
}

@(test)
yaml11_auto_merge_keys_and_fixtures :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	opts11 := yaml.Options{format = tape.Yaml_Options{dialect = .Yaml_1_1}}

	// 1. Automatic `<<` merge keys under `.Yaml_1_2` + `.Yaml_1_1` (NO `.Yaml_Merge` needed!).
	merge_prec := transmute([]u8)string(
		"a: &a {k1: 1, k2: 2, k3: 3}\n" +
		"b: &b {k2: 20, k3: 30, k4: 40}\n" +
		"merged:\n" +
		"  <<: [*a, *b]\n" +
		"  k1: 100\n",
	)
	mdoc, merr := yaml.build(merge_prec, .Yaml_1_2, opts11)
	defer tape.destroy(&mdoc)
	testing.expect_value(t, merr, nil)
	m_node, _ := tape.member({&mdoc, nil}, tape.ROOT, "merged")
	for pair in ([?]struct { k: string, want: i64 }{{"k1", 100}, {"k2", 2}, {"k3", 3}, {"k4", 40}}) {
		idx, p := tape.member({&mdoc, nil}, m_node, pair.k)
		testing.expectf(t, p == .Found, "merged.%s missing", pair.k)
		num, ok := tape.node_number(&mdoc, idx)
		testing.expectf(t, ok && num.kind == .Int && i64(num.bits) == pair.want, "merged.%s = %v want %d", pair.k, num, pair.want)
	}

	// Cyclic alias refused under YAML 1.1, and alias bomb refused by expansion budget.
	_, cyc_err := yaml.build(transmute([]u8)string("a: &a\n  <<: *a\n"), .Yaml_1_2, opts11)
	testing.expect(t, faults_with(cyc_err, .Alias_Cycle))

	bomb := transmute([]u8)string("a: &a [1, 2, 3, 4]\nb: &b [*a, *a, *a, *a]\nc: &c [*b, *b, *b, *b]\nd: [*c, *c, *c, *c]\n")
	_, bomb_err := yaml.build(bomb, .Yaml_1_2, {budget = {expansion = 64}, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	ex, is_ex := bomb_err.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Expansion, "bomb: %v", bomb_err)

	// 2. Real-world Ansible playbook fixture.
	ansible := transmute([]u8)string(
		"defaults: &defaults\n" +
		"  become: yes\n" +
		"  gather_facts: no\n" +
		"  timeout: 1_200\n" +
		"playbook:\n" +
		"  <<: *defaults\n" +
		"  name: deploy-app\n" +
		"  deployed_on: 2024-01-15\n" +
		"  tasks:\n" +
		"    - name: install config\n" +
		"      mode: 0644\n" +
		"      mode_str: \"0644\"\n" +
		"      notify_on_change: on\n" +
		"      when: \"ansible_os_family == 'Debian'\"\n",
	)
	adoc, aerr := yaml.build(ansible, .Yaml_1_2, opts11)
	defer tape.destroy(&adoc)
	testing.expect_value(t, aerr, nil)
	pb, _ := tape.member({&adoc, nil}, tape.ROOT, "playbook")
	become, _ := tape.member({&adoc, nil}, pb, "become")
	gather, _ := tape.member({&adoc, nil}, pb, "gather_facts")
	timeout, _ := tape.member({&adoc, nil}, pb, "timeout")
	deployed, _ := tape.member({&adoc, nil}, pb, "deployed_on")
	tasks, _ := tape.member({&adoc, nil}, pb, "tasks")
	t0, _ := tape.element({&adoc, nil}, tasks, 0)
	mode, _ := tape.member({&adoc, nil}, t0, "mode")
	mode_str, _ := tape.member({&adoc, nil}, t0, "mode_str")
	notify, _ := tape.member({&adoc, nil}, t0, "notify_on_change")

	testing.expect_value(t, adoc.nodes[become].kind, tape.Kind.True)
	testing.expect_value(t, adoc.nodes[gather].kind, tape.Kind.False)
	tnum, _ := tape.node_number(&adoc, timeout)
	testing.expect_value(t, i64(tnum.bits), i64(1200))
	testing.expect_value(t, tape.date_kind(&adoc, deployed), tape.Date_Kind.Local_Date)
	mnum, _ := tape.node_number(&adoc, mode)
	testing.expect_value(t, i64(mnum.bits), i64(420))
	testing.expect_value(t, adoc.nodes[mode_str].kind, tape.Kind.String)
	testing.expect_value(t, adoc.nodes[notify].kind, tape.Kind.True)

	// 3. Real-world AWS CloudFormation fixture.
	cfn := transmute([]u8)string(
		"AWSTemplateFormatVersion: '2010-09-09'\n" +
		"Globals: &common_props\n" +
		"  Versioning: On\n" +
		"  PublicAccess: Off\n" +
		"  Encrypted: Yes\n" +
		"  Deprecated: No\n" +
		"Resources:\n" +
		"  AppBucket:\n" +
		"    Type: AWS::S3::Bucket\n" +
		"    Properties:\n" +
		"      <<: *common_props\n" +
		"      BucketName: !Sub \"${AWS::StackName}-assets\"\n" +
		"      Role: !Ref AppRole\n" +
		"      CreatedAt: 2024-02-29T12:00:00Z\n" +
		"      QuotedFlag: \"yes\"\n" +
		"      QuotedTrue: \"true\"\n",
	)
	cdoc, cerr := yaml.build(cfn, .Yaml_1_2, opts11)
	defer tape.destroy(&cdoc)
	testing.expect_value(t, cerr, nil)
	ver, _ := tape.member({&cdoc, nil}, tape.ROOT, "AWSTemplateFormatVersion")
	testing.expect_value(t, tape.date_kind(&cdoc, ver), tape.Date_Kind.None) // single-quoted!
	res, _ := tape.member({&cdoc, nil}, tape.ROOT, "Resources")
	bkt, _ := tape.member({&cdoc, nil}, res, "AppBucket")
	props, _ := tape.member({&cdoc, nil}, bkt, "Properties")
	for bp in ([?]struct { k: string, kind: tape.Kind }{
		{"Versioning", .True}, {"PublicAccess", .False}, {"Encrypted", .True}, {"Deprecated", .False},
		{"BucketName", .String}, {"Role", .String}, {"QuotedFlag", .String}, {"QuotedTrue", .String},
	}) {
		idx, p := tape.member({&cdoc, nil}, props, bp.k)
		testing.expectf(t, p == .Found && cdoc.nodes[idx].kind == bp.kind, "cfn.%s: kind=%v want %v", bp.k, cdoc.nodes[idx].kind, bp.kind)
	}
	created, _ := tape.member({&cdoc, nil}, props, "CreatedAt")
	testing.expect_value(t, tape.date_kind(&cdoc, created), tape.Date_Kind.Datetime)
	role, _ := tape.member({&cdoc, nil}, props, "Role")
	has_ref := false
	for f in tape.facts_of(&cdoc, role) {
		if f.kind == .Tag && string(tape.span_bytes(&cdoc, f.lo, f.n)) == "!Ref" { has_ref = true }
	}
	testing.expect(t, has_ref)

	// 4. Real-world Docker Compose fixture (`ports: ["80:80", 8080:80]` NOT sexagesimal!).
	compose := transmute([]u8)string(
		"x-common: &common\n" +
		"  tty: yes\n" +
		"  stdin_open: no\n" +
		"  restart: always\n" +
		"services:\n" +
		"  web:\n" +
		"    <<: *common\n" +
		"    image: nginx:1.25\n" +
		"    ports:\n" +
		"      - \"80:80\"\n" +
		"      - 8080:80\n",
	)
	ddoc, derr := yaml.build(compose, .Yaml_1_2, opts11)
	defer tape.destroy(&ddoc)
	testing.expect_value(t, derr, nil)
	svcs, _ := tape.member({&ddoc, nil}, tape.ROOT, "services")
	web, _ := tape.member({&ddoc, nil}, svcs, "web")
	tty, _ := tape.member({&ddoc, nil}, web, "tty")
	stdin_open, _ := tape.member({&ddoc, nil}, web, "stdin_open")
	ports, _ := tape.member({&ddoc, nil}, web, "ports")
	p0, _ := tape.element({&ddoc, nil}, ports, 0)
	p1, _ := tape.element({&ddoc, nil}, ports, 1)
	testing.expect_value(t, ddoc.nodes[tty].kind, tape.Kind.True)
	testing.expect_value(t, ddoc.nodes[stdin_open].kind, tape.Kind.False)
	testing.expect_value(t, ddoc.nodes[p0].kind, tape.Kind.String)
	testing.expect_value(t, ddoc.nodes[p1].kind, tape.Kind.String)
	pbuf: [32]u8
	p1_txt, _ := tape.node_text(&ddoc, p1, pbuf[:])
	testing.expect_value(t, p1_txt, "8080:80")

	// 5. Reader & piece agreement on all 3 real-world fixtures under YAML 1.1.
	agree: testkit.Agreement
	defer delete(agree.shapes)
	for fx in ([?][]u8{ansible, cfn, compose}) {
		testkit.readers_agree(t, yaml.reads(.Yaml_1_2), yaml.as(.Yaml_1_2), fx, opts11, "yaml11 fixture", &agree)
		_ = testkit.agree_in_pieces(t, yaml.reads(.Yaml_1_2), yaml.as(.Yaml_1_2), fx, opts11, {{}}, "yaml11 fixture", containers = true)
	}
}

@(test)
yaml11_write_roundtrip_check_and_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. YAML 1.2 strings that are special in YAML 1.1 (`yes`, `no`, `on`, `off`, `0755`, `1_000`, `2024-01-15`, `<<`)
	// MUST be quoted when written with `--yaml-schema 1.1` so re-reading under YAML 1.1 preserves them as `.String`!
	v12_src := transmute([]u8)string(
		"a: yes\nb: no\nc: on\nd: off\ne: 1_000\nf: 1_000e5\ng: 2024-01-15\nh: 0755\non: push\n\"<<\": literal\n",
	)
	v12_doc, v12_err := yaml.build(v12_src)
	defer tape.destroy(&v12_doc)
	testing.expect_value(t, v12_err, nil)

	out11, _, w11_err := yaml.write(&v12_doc, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer delete(out11)
	testing.expect_value(t, w11_err, nil)

	back11, b11_err := yaml.build(out11, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&back11)
	testing.expectf(t, b11_err == nil, "v12->v11 write %q failed re-read: %v", string(out11), b11_err)
	testing.expect(t, testkit.values_agree(t, &v12_doc, tape.ROOT, &back11, tape.ROOT, {number_values = true}, "v12 -> v11 round-trip"))
	// Verify `g` is NOT a date after round-trip, and `h` is decimal 755 (not octal 493!).
	gv, _ := tape.member({&back11, nil}, tape.ROOT, "g")
	testing.expect_value(t, tape.date_kind(&back11, gv), tape.Date_Kind.None)
	hv, _ := tape.member({&back11, nil}, tape.ROOT, "h")
	hnum, _ := tape.node_number(&back11, hv)
	testing.expect_value(t, i64(hnum.bits), i64(755))

	// 2. YAML 1.1 doc -> YAML 1.2 Core write normalizes `yes`/`0644`/`1_000_000`/`0b1010`/`2024-01-15` cleanly!
	v11_src := transmute([]u8)string(
		"flag: yes\nneg: off\nmode: 0644\nbig: 1_000_000\nbits: 0b1010\nday: 2024-01-15\nqday: '2024-01-15'\n",
	)
	v11_doc, v11_err := yaml.build(v11_src, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&v11_doc)
	testing.expect_value(t, v11_err, nil)

	out12, drop12, w12_err := yaml.write(&v11_doc, .Yaml_1_2, {indent = 2})
	defer delete(out12)
	testing.expectf(t, w12_err == nil && drop12 == {}, "v11->v12 write: err=%v drop=%v out=%q", w12_err, drop12, string(out12))
	testing.expect(t, strings.contains(string(out12), "flag: true\n"), string(out12))
	testing.expect(t, strings.contains(string(out12), "neg: false\n"), string(out12))
	testing.expect(t, strings.contains(string(out12), "mode: 0o644\n"), string(out12))
	testing.expect(t, strings.contains(string(out12), "big: 1000000\n"), string(out12))
	testing.expect(t, strings.contains(string(out12), "bits: 10\n"), string(out12))
	testing.expect(t, strings.contains(string(out12), "day: !!timestamp 2024-01-15\n"), string(out12))
	back12, b12_err := yaml.build(out12)
	defer tape.destroy(&back12)
	testing.expect_value(t, b12_err, nil)
	testing.expect(t, testkit.values_agree(t, &v11_doc, tape.ROOT, &back12, tape.ROOT, {number_values = true}, "v11 -> v12 round-trip"))

	// 3. YAML 1.1 doc -> YAML 1.1 write round-trips bare timestamp and keeps quoted timestamp quoted.
	rt11, rdrop11, rw11_err := yaml.write(&v11_doc, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer delete(rt11)
	testing.expectf(t, rw11_err == nil && rdrop11 == {}, "v11->v11 write: err=%v drop=%v out=%q", rw11_err, rdrop11, string(rt11))
	testing.expect(t, strings.contains(string(rt11), "day: 2024-01-15\n"), string(rt11))
	testing.expect(t, strings.contains(string(rt11), "qday: '2024-01-15'\n"), string(rt11))
	rt_back, rtb_err := yaml.build(rt11, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&rt_back)
	testing.expect_value(t, rtb_err, nil)
	rtd, _ := tape.member({&rt_back, nil}, tape.ROOT, "day")
	rtq, _ := tape.member({&rt_back, nil}, tape.ROOT, "qday")
	testing.expect_value(t, tape.date_kind(&rt_back, rtd), tape.Date_Kind.Local_Date)
	testing.expect_value(t, tape.date_kind(&rt_back, rtq), tape.Date_Kind.None)

	// 4. Streaming `yaml.check` with YAML 1.1 booleans, octal ints, and auto-merged required keys.
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)
	any_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
	bool_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Bool}, array = -1, object = -1})
	int_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
	members := make([]rules.Member, 2)
	members[0] = {name = "enabled", node = bool_n, required = true}
	members[1] = {name = "mode", node = int_n, required = true}
	append(&d.objects, rules.Object{members = members, additional = any_n, keys = rules.NONE})
	root_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	d.root = root_n
	plan, perr := check.compile(&d)
	testing.expect_value(t, perr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	chk_src := transmute([]u8)string("base: &b\n  enabled: yes\n<<: *b\nmode: 0644\n")
	res11 := yaml.check(chk_src, &plan, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer check.result_destroy(&res11)
	testing.expect(t, res11.valid)
	res12 := yaml.check(chk_src, &plan, .Yaml_1_2)
	defer check.result_destroy(&res12)
	testing.expect(t, !res12.valid)

	// 5. `yaml.edit` (`commit` / `commit_document`) preserves YAML 1.1 dialect and handles merge-key reflow.
	ed_src := transmute([]u8)string("base: &b\n  enabled: yes\nhost:\n  <<: *b\n  name: web\n")
	ed_doc, ed_err := yaml.build(ed_src, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
	defer tape.destroy(&ed_doc)
	testing.expect_value(t, ed_err, nil)

	ov: yaml.Overlay
	testing.expect_value(t, yaml.edit_init(&ov, &ed_doc), nil)
	defer yaml.edit_destroy(&ov)
	_, serr := edit.set_path(&ov, {tape.Name("host"), tape.Name("name")}, edit.val_string("yes"))
	testing.expect_value(t, serr, nil)
	// Own-key edit under active merge commits cleanly without reflow, quoting string `"yes"`.
	cres_own, err_own := yaml.commit(&ov, nil, {reflow = false, format = tape.Yaml_Options{dialect = .Yaml_1_1}}, context.allocator)
	defer edit.destroy_commit_result(&cres_own)
	testing.expect_value(t, err_own, nil)
	// Editing a merged/inherited key refuses without reflow, and commits with `reflow = true`.
	_, serr2 := edit.set_path(&ov, {tape.Name("host"), tape.Name("enabled")}, edit.val_bool(false))
	testing.expect_value(t, serr2, nil)
	_, err_noref := yaml.commit(&ov, nil, {reflow = false, format = tape.Yaml_Options{dialect = .Yaml_1_1}}, context.allocator)
	testing.expect(t, err_noref != nil)
	new_doc, cres, cerr := yaml.commit_document(&ov, nil, {reflow = true, format = tape.Yaml_Options{dialect = .Yaml_1_1}}, context.allocator)
	defer tape.destroy(&new_doc)
	defer edit.destroy_commit_result(&cres)
	testing.expect_value(t, cerr, nil)
	nhost, _ := tape.member({&new_doc, nil}, tape.ROOT, "host")
	nname, _ := tape.member({&new_doc, nil}, nhost, "name")
	nenabled, _ := tape.member({&new_doc, nil}, nhost, "enabled")
	testing.expect_value(t, new_doc.nodes[nname].kind, tape.Kind.String)
	testing.expect_value(t, new_doc.nodes[nenabled].kind, tape.Kind.False)
}

@(test)
yaml11_wide_numbers_timestamps_and_exponents :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	opts11 := yaml.Options{format = tape.Yaml_Options{dialect = .Yaml_1_1}}

	// >308-digit YAML 1.1 integers must emit exact decimal digits (never `.inf`/`-.inf`),
	// while genuine `.inf`/`-.inf`/`.nan` keep emitting `.inf`/`-.inf`/`.nan` in YAML 1.1 & Core.
	{
		big_hex := strings.concatenate({"h: 0x1", strings.repeat("0", 300, context.temp_allocator), "\nnh: -0x1", strings.repeat("0", 300, context.temp_allocator), "\no: 07", strings.repeat("0", 380, context.temp_allocator), "\nd: 1_", strings.repeat("0", 320, context.temp_allocator), "\ninf: .inf\nninf: -.inf\nnan: .nan\n"}, context.temp_allocator)
		doc, err := yaml.build(transmute([]u8)big_hex, .Yaml_1_2, opts11)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)

		for k in ([]string{"h", "nh", "o", "d"}) {
			idx, p := tape.member({&doc, nil}, tape.ROOT, k)
			testing.expectf(t, p == .Found && doc.nodes[idx].kind == .Number, "%s missing/non-num", k)
			nv, nok := tape.node_number(&doc, idx)
			testing.expectf(t, nok && nv.kind == .Wide, "%s: got %v want .Wide", k, nv)
		}

		// Write to YAML 1.2 Core (must convert `0x`/`0`/`1_` to exact decimal digits, NOT `.inf`!).
		out12, d12, w12 := yaml.write(&doc, .Yaml_1_2, {indent = 2})
		defer delete(out12)
		testing.expectf(t, w12 == nil && d12 == {}, "big->v12: err=%v drop=%v", w12, d12)
		s12 := string(out12)
		want_d := strings.concatenate({"d: 1", strings.repeat("0", 320, context.temp_allocator), "\n"}, context.temp_allocator)
		testing.expectf(t, strings.contains(s12, want_d), "d corrupted: %s", s12)
		testing.expectf(t, !strings.contains(s12, "h: .inf") && !strings.contains(s12, "nh: -.inf") && !strings.contains(s12, "o: .inf"), "radix corrupted to inf: %s", s12)
		testing.expectf(t, strings.contains(s12, "inf: .inf\n") && strings.contains(s12, "ninf: -.inf\n") && strings.contains(s12, "nan: .nan\n"), "real inf/nan missing: %s", s12)

		// Write to YAML 1.1 (preserves spellings verbatim without corrupting to `.inf`).
		out11, d11, w11 := yaml.write(&doc, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer delete(out11)
		testing.expectf(t, w11 == nil && d11 == {}, "big->v11: err=%v drop=%v", w11, d11)
		testing.expect(t, !strings.contains(string(out11), "h: .inf") && !strings.contains(string(out11), "d: .inf"))
	}

	// YAML 1.1 -> YAML 1.1 write preserves odd `Number_Spelling` values (`Decimal=1`, `Octal=3`, `Inf=5`)
	// verbatim (`1_000_000`, `-0644`, `+.Inf`, `.5`, `0644`, `0b1010_01`).
	{
		src := transmute([]u8)string("u: 1_000_000\no: 0644\nnego: -0644\ni: +.Inf\nf: .5\nb: 0b1010_01\n")
		doc, err := yaml.build(src, .Yaml_1_2, opts11)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)

		out, drop, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer delete(out)
		testing.expectf(t, werr == nil && drop == {}, "err=%v drop=%v", werr, drop)
		testing.expect_value(t, string(out), string(src))
	}

	// Tab-separated YAML 1.1 timestamp keeps timestamp fact on YAML 1.1 -> YAML 1.1 write.
	{
		src := transmute([]u8)string("ts: 2024-01-15\t10:20:30Z\n")
		doc, err := yaml.build(src, .Yaml_1_2, opts11)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)
		ts, _ := tape.member({&doc, nil}, tape.ROOT, "ts")
		testing.expect_value(t, tape.date_kind(&doc, ts), tape.Date_Kind.Datetime)

		out, drop, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer delete(out)
		testing.expectf(t, werr == nil && drop == {}, "tab ts write: err=%v drop=%v out=%q", werr, drop, string(out))
		testing.expectf(t, strings.contains(string(out), "!!timestamp"), "expected !!timestamp on tab ts: %q", string(out))

		back, berr := yaml.build(out, .Yaml_1_2, opts11)
		defer tape.destroy(&back)
		testing.expect_value(t, berr, nil)
		bts, _ := tape.member({&back, nil}, tape.ROOT, "ts")
		has_ts_tag := false
		for f in tape.facts_of(&back, bts) {
			if f.kind == .Tag && string(tape.span_bytes(&back, f.lo, f.n)) == "!!timestamp" { has_ts_tag = true }
		}
		testing.expectf(t, has_ts_tag, "tab ts lost timestamp tag after round-trip: %q", string(out))
	}

	// Explicit plain `!!timestamp` in YAML 1.1 sets `date_kind` and writes tag ONCE (no duplication).
	{
		src := transmute([]u8)string("d: !!timestamp 2024-01-15\nt: !!timestamp 2001-12-15 2:59:43.10 -5\nq: !!timestamp '2024-01-15'\n")
		doc, err := yaml.build(src, .Yaml_1_2, opts11)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)
		dn, _ := tape.member({&doc, nil}, tape.ROOT, "d")
		tn, _ := tape.member({&doc, nil}, tape.ROOT, "t")
		qn, _ := tape.member({&doc, nil}, tape.ROOT, "q")
		testing.expect_value(t, tape.date_kind(&doc, dn), tape.Date_Kind.Local_Date)
		testing.expect_value(t, tape.date_kind(&doc, tn), tape.Date_Kind.Datetime)
		testing.expect_value(t, tape.date_kind(&doc, qn), tape.Date_Kind.None)

		for target in ([]tape.Yaml_Dialect{.Yaml_1_1, .Core}) {
			out, drop, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = target}})
			defer delete(out)
			s := string(out)
			testing.expectf(t, werr == nil && drop == {}, "target=%v err=%v drop=%v out=%q", target, werr, drop, s)
			testing.expectf(t, !strings.contains(s, "!!timestamp !!timestamp"), "duplicate tag for %v: %q", target, s)
			testing.expectf(t, strings.contains(s, "d: !!timestamp 2024-01-15\n"), "d for %v: %q", target, s)
			testing.expectf(t, strings.contains(s, "t: !!timestamp 2001-12-15 2:59:43.10 -5\n"), "t for %v: %q", target, s)
			testing.expectf(t, strings.contains(s, "q: !!timestamp '2024-01-15'\n"), "q for %v: %q", target, s)
		}
	}

	// >4,100-digit and >4,400-digit underscored YAML 1.1 integers and floats serialize cleanly with `_` stripped.
	{
		zeros4400 := strings.repeat("0", 4400, context.temp_allocator)
		src := strings.concatenate({"wi: 1_", zeros4400, "\nwf: 1_", zeros4400, ".5\nwfp: +1_", zeros4400, ".25\n"}, context.temp_allocator)
		doc, err := yaml.build(transmute([]u8)src, .Yaml_1_2, opts11)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)

		out12, drop12, w12 := yaml.write(&doc, .Yaml_1_2, {indent = 2})
		defer delete(out12)
		testing.expectf(t, w12 == nil && drop12 == {}, "wide->v12: err=%v drop=%v", w12, drop12)
		s12 := string(out12)
		testing.expect(t, !strings.contains(s12, "_"), "underscores leaked into YAML 1.2 output")
		testing.expect(t, strings.contains(s12, strings.concatenate({"wi: 1", zeros4400, "\n"}, context.temp_allocator)))
		testing.expect(t, strings.contains(s12, strings.concatenate({"wf: 1", zeros4400, ".5\n"}, context.temp_allocator)))
		testing.expect(t, strings.contains(s12, strings.concatenate({"wfp: 1", zeros4400, ".25\n"}, context.temp_allocator)))

		outj, dropj, wj := yaml.write(&doc, .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Json}})
		defer delete(outj)
		testing.expectf(t, wj == nil && dropj == {}, "wide->json: err=%v drop=%v", wj, dropj)
		testing.expect(t, !strings.contains(string(outj), "_"), "underscores leaked into YAML JSON output")
	}

	// Underscores inside exponents (`1e2_`, `1e1_0`, `1E-1_0`, `2.5e+1_`) must stay `.String` in YAML 1.1
	// and must NOT be spuriously quoted by `looks_numeric_11` when written from YAML 1.2 to YAML 1.1.
	{
		src := transmute([]u8)string("a: 1e2_\nb: 1e1_0\nc: 1E-1_0\nd: 2.5e+1_\n")
		doc11, err11 := yaml.build(src, .Yaml_1_2, opts11)
		defer tape.destroy(&doc11)
		testing.expect_value(t, err11, nil)
		for k in ([]string{"a", "b", "c", "d"}) {
			idx, p := tape.member({&doc11, nil}, tape.ROOT, k)
			testing.expectf(t, p == .Found && doc11.nodes[idx].kind == .String, "%s should stay .String, got %v", k, doc11.nodes[idx].kind)
		}

		doc12, err12 := yaml.build(src)
		defer tape.destroy(&doc12)
		testing.expect_value(t, err12, nil)
		out11, _, werr := yaml.write(&doc12, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		defer delete(out11)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, string(out11), string(src))
	}
}

@(test)
yaml11_no_merge_preserves_merge_key_and_alias :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("base: &base\n  a: 1\nchild:\n  <<: *base\n  b: 2\n")

	// With `no_merge = true`, `<<: *base` is preserved unexpanded and written unquoted under `.Yaml_1_1`.
	{
		opts := yaml.Options{format = tape.Yaml_Options{dialect = .Yaml_1_1, no_merge = true}}
		doc, err := yaml.build(src, .Yaml_1_2, opts)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)

		child, pc := tape.member({&doc, nil}, tape.ROOT, "child")
		testing.expect_value(t, pc, tape.Presence.Found)
		_, has_merge := tape.member({&doc, nil}, child, "<<")
		_, has_a := tape.member({&doc, nil}, child, "a")
		testing.expect_value(t, has_merge, tape.Presence.Found)
		testing.expect_value(t, has_a, tape.Presence.Missing)

		out, drop, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2, format = tape.Yaml_Options{dialect = .Yaml_1_1, no_merge = true}})
		defer delete(out)
		testing.expectf(t, werr == nil && drop == {}, "write err=%v drop=%v out=%q", werr, drop, string(out))
		testing.expect_value(t, string(out), string(src))
	}

	// With default `no_merge = false`, `.Yaml_1_1` still expands `<<: *base`.
	{
		opts := yaml.Options{format = tape.Yaml_Options{dialect = .Yaml_1_1}}
		doc, err := yaml.build(src, .Yaml_1_2, opts)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)

		child, pc := tape.member({&doc, nil}, tape.ROOT, "child")
		testing.expect_value(t, pc, tape.Presence.Found)
		_, has_merge := tape.member({&doc, nil}, child, "<<")
		a_node, has_a := tape.member({&doc, nil}, child, "a")
		testing.expect_value(t, has_merge, tape.Presence.Missing)
		testing.expect_value(t, has_a, tape.Presence.Found)
		nv, nok := tape.node_number(&doc, a_node)
		testing.expect(t, nok && nv == (spell.Number{1, .Int}))
	}
}
