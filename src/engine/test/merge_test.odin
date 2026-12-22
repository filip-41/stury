package engine_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import diff "stury:lib/ops/diff"
import "stury:lib/schema/schema"
import "stury:testkit"

@(private = "file")
tb :: #force_inline proc "contextless" (s: string) -> []u8 {
	return transmute([]u8)s
}

@(test)
merge_json_jsonc_and_strategies :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	alloc := tracking_init(&track)
	defer tracking_done(t, &track)

	// Fast paths.
	{
		base := tb("{\n  \"a\": 1\n}\n")
		same := tb("{\n  \"a\": 2\n}\n")
		r1 := engine.merge_bytes(base, same, same, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&r1)
		testing.expect_value(t, r1.outcome, engine.Merge_Outcome.Clean)
		testing.expect_value(t, string(r1.bytes), string(same))

		r2 := engine.merge_bytes(base, base, same, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&r2)
		testing.expect_value(t, r2.outcome, engine.Merge_Outcome.Clean)
		testing.expect_value(t, string(r2.bytes), string(same))

		r3 := engine.merge_bytes(base, same, base, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&r3)
		testing.expect_value(t, r3.outcome, engine.Merge_Outcome.Clean)
		testing.expect_value(t, string(r3.bytes), string(same))
	}

	// Clean JSONC merge preserving comments and adjacent additions.
	{
		mr := engine.merge_bytes(
			tb("{\n  // keep me\n  \"a\": 1,\n  \"b\": 2\n}\n"),
			tb("{\n  // keep me\n  \"a\": 10,\n  \"b\": 2,\n  \"c\": 3\n}\n"),
			tb("{\n  // keep me\n  \"a\": 1,\n  \"b\": 20,\n  \"d\": 4\n}\n"),
			json.Spec.Jsonc, {fallback_diff3 = true}, alloc,
		)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		testing.expect_value(t, len(mr.conflicts), 0)
		s := string(mr.bytes)
		for want in ([?]string{"// keep me", `"a": 10`, `"b": 20`, `"c": 3`, `"d": 4`}) {
			testing.expect(t, strings.contains(s, want), s)
		}
	}

	// Pinpoint conflict marker on /b while /a merges cleanly.
	{
		mr := engine.merge_bytes(
			tb("{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n"),
			tb("{\n  \"a\": 1,\n  \"b\": 20,\n  \"c\": 3\n}\n"),
			tb("{\n  \"a\": 10,\n  \"b\": 200,\n  \"c\": 3\n}\n"),
			json.Spec.Json, {diff3_markers = true, ours_label = "HEAD", base_label = "BASE", theirs_label = "feat", fallback_diff3 = true}, alloc,
		)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		testing.expect_value(t, len(mr.conflicts), 1)
		testing.expect_value(t, mr.conflicts[0].path, "/b")
		s := string(mr.bytes)
		for want in ([?]string{`"a": 10`, "<<<<<<< HEAD", "||||||| BASE", "=======", ">>>>>>> feat", "20", "200", `"c": 3`}) {
			testing.expect(t, strings.contains(s, want), s)
		}
	}

	// Strategy .Ours and .Theirs resolve conflicts silently.
	{
		base := tb("{\n  \"x\": 1\n}\n")
		ours := tb("{\n  \"x\": 2\n}\n")
		theirs := tb("{\n  \"x\": 3\n}\n")
		mo := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {strategy = .Ours}, alloc)
		defer engine.merge_result_destroy(&mo)
		testing.expect_value(t, mo.outcome, engine.Merge_Outcome.Clean)
		testing.expect(t, strings.contains(string(mo.bytes), "2"))

		mt := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {strategy = .Theirs}, alloc)
		defer engine.merge_result_destroy(&mt)
		testing.expect_value(t, mt.outcome, engine.Merge_Outcome.Clean)
		testing.expect(t, strings.contains(string(mt.bytes), "3"))
	}

}

@(test)
merge_yaml_toml_hcl_xml_ini_dotenv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	alloc := tracking_init(&track)
	defer tracking_done(t, &track)

	// YAML single-doc with comments.
	{
		base := tb("# header comment\nservice: api\nreplicas: 1\nport: 8080\n")
		ours := tb("# header comment\nservice: api\nreplicas: 3\nport: 8080\n")
		theirs := tb("# header comment\nservice: api\nreplicas: 1\nport: 9090\n")
		mr := engine.merge_bytes(base, ours, theirs, yaml.Spec.Yaml_1_2, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "# header comment"), s)
		testing.expect(t, strings.contains(s, "replicas: 3"), s)
		testing.expect(t, strings.contains(s, "port: 9090"), s)
	}

	// YAML multi-doc Kubernetes identity matching.
	{
		base := tb(
			"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  a: \"1\"\n---\n" +
			"apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 1\n",
		)
		ours := tb(
			"apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 4\n---\n" +
			"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  a: \"1\"\n",
		)
		theirs := tb(
			"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  a: \"2\"\n---\n" +
			"apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  replicas: 1\n",
		)
		mr := engine.merge_bytes(base, ours, theirs, yaml.Spec.Yaml_1_2, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "---"), s)
		testing.expect(t, strings.contains(s, "replicas: 4"), s)
		testing.expect(t, strings.contains(s, `a: "2"`), s)
	}

	// TOML with tables and comments.
	{
		base := tb("# app config\n[server]\nhost = \"localhost\"\nport = 8000\n")
		ours := tb("# app config\n[server]\nhost = \"0.0.0.0\"\nport = 8000\n")
		theirs := tb("# app config\n[server]\nhost = \"localhost\"\nport = 9000\n")
		mr := engine.merge_bytes(base, ours, theirs, toml.Spec.Toml_1_0, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "# app config"), s)
		testing.expect(t, strings.contains(s, `host = "0.0.0.0"`), s)
		testing.expect(t, strings.contains(s, "port = 9000"), s)
	}

	// HCL labeled blocks: concurrent new resources under the same block type merge cleanly!
	{
		base := tb("variable \"env\" {\n  default = \"dev\"\n}\n")
		ours := tb("variable \"env\" {\n  default = \"dev\"\n}\n\nresource \"aws_s3_bucket\" \"logs\" {\n  bucket = \"my-logs\"\n}\n")
		theirs := tb("variable \"env\" {\n  default = \"dev\"\n}\n\nresource \"aws_s3_bucket\" \"data\" {\n  bucket = \"my-data\"\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, hcl.Spec.Hcl, {reflow = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expectf(t, mr.outcome == engine.Merge_Outcome.Clean, "hcl outcome=%v bytes=%q", mr.outcome, string(mr.bytes))
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "logs"), s)
		testing.expect(t, strings.contains(s, "data"), s)
	}
	// HCL attribute edit preserves comments without reflow.
	{
		base := tb("# terraform vars\nregion = \"us-east-1\"\ncount = 1\n")
		ours := tb("# terraform vars\nregion = \"us-west-2\"\ncount = 1\n")
		theirs := tb("# terraform vars\nregion = \"us-east-1\"\ncount = 3\n")
		mr := engine.merge_bytes(base, ours, theirs, hcl.Spec.Hcl, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "# terraform vars"), s)
		testing.expect(t, strings.contains(s, `region = "us-west-2"`), s)
		testing.expect(t, strings.contains(s, "count = 3"), s)
	}

	// XML with attributes.
	{
		base := tb("<cfg env=\"dev\">\n  <a>1</a>\n  <b>2</b>\n</cfg>\n")
		ours := tb("<cfg env=\"dev\">\n  <a>10</a>\n  <b>2</b>\n</cfg>\n")
		theirs := tb("<cfg env=\"dev\">\n  <a>1</a>\n  <b>20</b>\n</cfg>\n")
		mr := engine.merge_bytes(base, ours, theirs, xml.Spec.Xml, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, `env="dev"`), s)
		testing.expect(t, strings.contains(s, "10"), s)
		testing.expect(t, strings.contains(s, "20"), s)
	}

	// INI.
	{
		base := tb("[db]\nhost = 127.0.0.1\nport = 5432\n")
		ours := tb("[db]\nhost = db.internal\nport = 5432\n")
		theirs := tb("[db]\nhost = 127.0.0.1\nport = 6432\n")
		mr := engine.merge_bytes(base, ours, theirs, ini.Spec.Ini, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "host = db.internal"), s)
		testing.expect(t, strings.contains(s, "port = 6432"), s)
	}

	// Dotenv.
	{
		base := tb("HOST=localhost\nPORT=8080\n")
		ours := tb("HOST=0.0.0.0\nPORT=8080\n")
		theirs := tb("HOST=localhost\nPORT=9090\n")
		mr := engine.merge_bytes(base, ours, theirs, dotenv.Spec.Dotenv, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "HOST=0.0.0.0"), s)
		testing.expect(t, strings.contains(s, "PORT=9090"), s)
	}

}

@(test)
merge_arrays_facts_schema_and_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	alloc := tracking_init(&track)
	defer tracking_done(t, &track)

	// Keyed array merge: ours updates web, theirs adds worker & updates db -> clean!
	{
		base := tb("{\"services\":[{\"name\":\"web\",\"port\":80},{\"name\":\"db\",\"port\":5432}]}\n")
		ours := tb("{\"services\":[{\"name\":\"web\",\"port\":8080},{\"name\":\"db\",\"port\":5432}]}\n")
		theirs := tb("{\"services\":[{\"name\":\"web\",\"port\":80},{\"name\":\"db\",\"port\":6432},{\"name\":\"worker\",\"port\":9000}]}\n")
		steps := [?]tape.Step{tape.Name("services")}
		rules := [?]diff.Key_Rule{{at = steps[:], member = "name"}}
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {keys = rules[:], fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "8080"), s)
		testing.expect(t, strings.contains(s, "6432"), s)
		testing.expect(t, strings.contains(s, "worker"), s)
	}

	// Ordered array merge: non-overlapping inserts merge cleanly; concurrent gap insert conflicts.
	{
		base := tb("{\"items\":[1,2,3]}\n")
		ours := tb("{\"items\":[0,1,2,3]}\n")
		theirs := tb("{\"items\":[1,2,3,4]}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "0") && strings.contains(s, "4"), s)
	}

	// Post-merge schema validation catches semantic conflict (`dependentRequired`).
	{
		sch_src := tb(`{"type":"object","dependentRequired":{"tls_cert":["tls_key"]}}`)
		sc, sc_err := schema.compile_text(sch_src, {reader = engine.schema_reader(.Json)})
		testing.expect_value(t, sc_err.kind, schema.Error_Kind.None)
		defer schema.destroy(sc)

		base := tb("{\n  \"tls_cert\": \"c.pem\",\n  \"tls_key\": \"k.pem\",\n  \"port\": 443\n}\n")
		ours := tb("{\n  \"tls_cert\": \"c.pem\",\n  \"tls_key\": \"k.pem\",\n  \"port\": 8443\n}\n")
		theirs := tb("{\n  \"tls_cert\": \"c.pem\",\n  \"port\": 443\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {schema_plan = &sc.plan, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		testing.expect(t, len(mr.conflicts) == 1 && mr.conflicts[0].kind == .Schema_Violation)
	}

	// Parse error in theirs cleanly falls back to line-based diff3; disabled returns .Error.
	{
		base := tb("line1\nline2\nline3\n")
		ours := tb("line1-ours\nline2\nline3\n")
		theirs := tb("line1\nline2\nline3-theirs\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Fallback_Clean)
		testing.expect_value(t, string(mr.bytes), "line1-ours\nline2\nline3-theirs\n")

		mr_no_fb := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = false}, alloc)
		defer engine.merge_result_destroy(&mr_no_fb)
		testing.expect_value(t, mr_no_fb.outcome, engine.Merge_Outcome.Error)
	}

	// Duplicate object keys fall back to diff3 cleanly instead of silently dropping duplicates.
	{
		base := tb("{\n  \"a\": 1,\n  \"a\": 2\n}\n")
		ours := tb("{\n  \"a\": 1,\n  \"a\": 2,\n  \"b\": 3\n}\n")
		theirs := tb("{\n  \"a\": 1,\n  \"a\": 2,\n  \"c\": 4\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Fallback_Clean || mr.outcome == .Fallback_Conflict)
	}

	// Repeated XML sibling tags fall back to diff3 instead of silently dropping duplicates.
	{
		base := tb("<root>\n  <item>1</item>\n  <item>2</item>\n  <sep/>\n  <keep>a</keep>\n</root>\n")
		ours := tb("<root>\n  <item>1</item>\n  <item>2</item>\n  <sep/>\n  <keep>b</keep>\n</root>\n")
		theirs := tb("<root>\n  <item>1</item>\n  <item>2</item>\n  <item>3</item>\n  <sep/>\n  <keep>a</keep>\n</root>\n")
		mr := engine.merge_bytes(base, ours, theirs, xml.Spec.Xml, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Fallback_Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "<item>1</item>"), s)
		testing.expect(t, strings.contains(s, "<item>2</item>"), s)
		testing.expect(t, strings.contains(s, "<item>3</item>"), s)
		testing.expect(t, strings.contains(s, "<keep>b</keep>"), s)
	}

	// Custom marker size.
	{
		base := tb("{\n  \"k\": 1\n}\n")
		ours := tb("{\n  \"k\": 2\n}\n")
		theirs := tb("{\n  \"k\": 3\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {
			marker_size    = 9,
			fallback_diff3 = true,
		}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "<<<<<<<<<"), s)
		testing.expect(t, strings.contains(s, "========="), s)
		testing.expect(t, strings.contains(s, ">>>>>>>>>"), s)
	}

	// Conflict kinds: Modify_Delete, Delete_Modify, Add_Add, Array_Insert.
	{
		// Modify_Delete: ours modifies `a`, theirs deletes `a`, while `keep` merges cleanly.
		base := tb("{\n  \"a\": 1,\n  \"keep\": 0\n}\n")
		ours := tb("{\n  \"a\": 2,\n  \"keep\": 0\n}\n")
		theirs := tb("{\n  \"keep\": 9\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Conflict || mr.outcome == .Fallback_Conflict)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "<<<<<<<") && strings.contains(s, ">>>>>>>"), s)
		testing.expect(t, strings.contains(s, "9"), s)
	}
	{
		// Delete_Modify: ours deletes `a`, theirs modifies `a`, while `keep` merges cleanly.
		base := tb("{\n  \"a\": 1,\n  \"keep\": 0\n}\n")
		ours := tb("{\n  \"keep\": 0\n}\n")
		theirs := tb("{\n  \"a\": 2,\n  \"keep\": 9\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Conflict || mr.outcome == .Fallback_Conflict)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "<<<<<<<") && strings.contains(s, ">>>>>>>"), s)
		testing.expect(t, strings.contains(s, "9"), s)
	}
	{
		// Add_Add: both add `x` with different values.
		base := tb("{\n  \"a\": 1\n}\n")
		ours := tb("{\n  \"a\": 1,\n  \"x\": 10\n}\n")
		theirs := tb("{\n  \"a\": 1,\n  \"x\": 20\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Conflict || mr.outcome == .Fallback_Conflict)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "<<<<<<<") && strings.contains(s, ">>>>>>>"), s)
	}
	{
		// Array_Insert: both branches insert different elements at the same gap.
		base := tb("{\"items\":[1,2]}\n")
		ours := tb("{\"items\":[1,10,2]}\n")
		theirs := tb("{\"items\":[1,20,2]}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Conflict || mr.outcome == .Fallback_Conflict)
		testing.expect(t, len(mr.conflicts) >= 1)
	}

	// Facts mode: comment merge and comment conflict.
	{
		base := tb("{\n  // old\n  \"a\": 1\n}\n")
		ours := tb("{\n  // old\n  \"a\": 1\n}\n")
		theirs := tb("{\n  // new\n  \"a\": 1\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Jsonc, {facts = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		testing.expect(t, strings.contains(string(mr.bytes), "// new"), string(mr.bytes))
	}
	{
		base := tb("{\n  // base\n  \"a\": 1\n}\n")
		ours := tb("{\n  // ours\n  \"a\": 1\n}\n")
		theirs := tb("{\n  // theirs\n  \"a\": 1\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Jsonc, {facts = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Conflict || mr.outcome == .Fallback_Conflict)
		testing.expect(t, len(mr.conflicts) >= 1)
	}

	// Binary formats: CBOR and MessagePack 3-way merge.
	{
		base_j := tb(`{"a":1,"b":2}`)
		ours_j := tb(`{"a":10,"b":2}`)
		theirs_j := tb(`{"a":1,"b":20}`)
		bc, _, _ := engine.format(base_j, json.Spec.Json, cbor.Spec.Cbor, {}, {}, alloc); defer delete(bc, alloc)
		oc, _, _ := engine.format(ours_j, json.Spec.Json, cbor.Spec.Cbor, {}, {}, alloc); defer delete(oc, alloc)
		tc, _, _ := engine.format(theirs_j, json.Spec.Json, cbor.Spec.Cbor, {}, {}, alloc); defer delete(tc, alloc)
		mc := engine.merge_bytes(bc, oc, tc, cbor.Spec.Cbor, {}, alloc)
		defer engine.merge_result_destroy(&mc)
		testing.expect_value(t, mc.outcome, engine.Merge_Outcome.Clean)
		cj, _, _ := engine.format(mc.bytes, cbor.Spec.Cbor, json.Spec.Json, {}, {}, alloc); defer delete(cj, alloc)
		testing.expect(t, strings.contains(string(cj), `"a":10`) && strings.contains(string(cj), `"b":20`), string(cj))

		bm, _, _ := engine.format(base_j, json.Spec.Json, msgpack.Spec.Compact, {}, {}, alloc); defer delete(bm, alloc)
		om, _, _ := engine.format(ours_j, json.Spec.Json, msgpack.Spec.Compact, {}, {}, alloc); defer delete(om, alloc)
		tm, _, _ := engine.format(theirs_j, json.Spec.Json, msgpack.Spec.Compact, {}, {}, alloc); defer delete(tm, alloc)
		mm := engine.merge_bytes(bm, om, tm, msgpack.Spec.Msgpack, {}, alloc)
		defer engine.merge_result_destroy(&mm)
		testing.expect_value(t, mm.outcome, engine.Merge_Outcome.Clean)
		mj, _, _ := engine.format(mm.bytes, msgpack.Spec.Msgpack, json.Spec.Json, {}, {}, alloc); defer delete(mj, alloc)
		testing.expect(t, strings.contains(string(mj), `"a":10`) && strings.contains(string(mj), `"b":20`), string(mj))
	}

}

@(test)
merge_review_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	alloc := tracking_init(&track)
	defer tracking_done(t, &track)

	// 1. String value pinpoint conflict preserves quotes on ours, base, and theirs + escaped key.
	{
		base := tb("{\n  \"name\": \"alice\",\n  \"a\\\"b\": \"v0\"\n}\n")
		ours := tb("{\n  \"name\": \"bob\",\n  \"a\\\"b\": \"v0\"\n}\n")
		theirs := tb("{\n  \"name\": \"charlie\",\n  \"a\\\"b\": \"v0\"\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {diff3_markers = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, `"name": "bob"`), s)
		testing.expect(t, strings.contains(s, `"name": "alice"`), s)
		testing.expect(t, strings.contains(s, `"name": "charlie"`), s)
	}

	// 2. Stale array index remapping: theirs deletes element 0 and conflicts on element 1 (`b` -> post-edit index 0).
	{
		base := tb("{\n  \"services\": [\n    {\n      \"name\": \"a\",\n      \"port\": 1\n    },\n    {\n      \"name\": \"b\",\n      \"port\": 2\n    },\n    {\n      \"name\": \"c\",\n      \"port\": 3\n    }\n  ]\n}\n")
		ours := tb("{\n  \"services\": [\n    {\n      \"name\": \"a\",\n      \"port\": 1\n    },\n    {\n      \"name\": \"b\",\n      \"port\": 20\n    },\n    {\n      \"name\": \"c\",\n      \"port\": 3\n    }\n  ]\n}\n")
		theirs := tb("{\n  \"services\": [\n    {\n      \"name\": \"b\",\n      \"port\": 200\n    },\n    {\n      \"name\": \"c\",\n      \"port\": 3\n    }\n  ]\n}\n")
		steps := [?]tape.Step{tape.Name("services")}
		rules := [?]diff.Key_Rule{{at = steps[:], member = "name"}}
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {keys = rules[:], fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		testing.expect_value(t, mr.conflicts[0].path, "/services/0/port")
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "<<<<<<<") && strings.contains(s, "20") && strings.contains(s, "200"), s)
		testing.expect(t, strings.contains(s, `"name": "c"`), s)
		// Conflict marker must be before `"name": "c"`, not inside `c`.
		m_pos := strings.index(s, "<<<<<<<")
		c_pos := strings.index(s, `"name": "c"`)
		testing.expect(t, m_pos >= 0 && c_pos > m_pos, s)
	}

	// 3. `facts = true`: comment-only conflict preserves BOTH `// ours` and `// theirs`,
	//    and concurrent value + comment edit merges cleanly.
	{
		base := tb("{\n  // base\n  \"a\": 1\n}\n")
		ours := tb("{\n  // ours\n  \"a\": 1\n}\n")
		theirs := tb("{\n  // theirs\n  \"a\": 1\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Jsonc, {facts = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Fallback_Conflict || mr.outcome == .Conflict)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "// ours") && strings.contains(s, "// theirs"), s)

		ours2 := tb("{\n  // base\n  \"a\": 2\n}\n")
		theirs2 := tb("{\n  // updated\n  \"a\": 1\n}\n")
		mr2 := engine.merge_bytes(base, ours2, theirs2, json.Spec.Jsonc, {facts = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr2)
		testing.expect_value(t, mr2.outcome, engine.Merge_Outcome.Clean)
		s2 := string(mr2.bytes)
		testing.expect(t, strings.contains(s2, "// updated") && strings.contains(s2, `"a": 2`), s2)
	}

	// 4. XML attribute modification merges cleanly even with `facts = false`.
	{
		base := tb("<cfg env=\"dev\">\n  <a>1</a>\n</cfg>\n")
		ours := tb("<cfg env=\"dev\">\n  <a>2</a>\n</cfg>\n")
		theirs := tb("<cfg env=\"prod\">\n  <a>1</a>\n</cfg>\n")
		mr := engine.merge_bytes(base, ours, theirs, xml.Spec.Xml, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, `env="prod"`) && strings.contains(s, "<a>2</a>"), s)
	}

	// 5. Tabular CSV merge must not panic on `kn == tape.NO_NODE`.
	{
		base := tb("id,name\n1,a\n2,b\n")
		ours := tb("id,name\n1,aa\n2,b\n")
		theirs := tb("id,name\n1,a\n2,bb\n")
		mr := engine.merge_bytes(base, ours, theirs, dsv.Spec.Csv, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect(t, mr.outcome == .Clean || mr.outcome == .Fallback_Clean, string(mr.bytes))
	}

	// 6. K8s multi-doc: Modify_Delete, Delete_Modify, Add_Add, duplicate key fallback, and per-doc schema.
	{
		base := tb("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\ndata:\n  k: \"1\"\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: b\ndata:\n  k: \"1\"\n")
		ours := tb("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\ndata:\n  k: \"2\"\n")
		theirs := tb("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: b\ndata:\n  k: \"3\"\n")
		mr := engine.merge_bytes(base, ours, theirs, yaml.Spec.Yaml_1_2, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		testing.expect_value(t, len(mr.conflicts), 2)
		testing.expect(t, strings.contains(string(mr.bytes), "<<<<<<<"), string(mr.bytes))

		// Add_Add on same K8s resource must NOT silently drop `theirs`.
		base2 := tb("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: k2\n")
		ours2 := tb("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: k2\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: dup\ndata:\n  v: ours\n")
		theirs2 := tb("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: k2\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: dup\ndata:\n  v: theirs\n")
		mr2 := engine.merge_bytes(base2, ours2, theirs2, yaml.Spec.Yaml_1_2, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr2)
		testing.expect_value(t, mr2.outcome, engine.Merge_Outcome.Conflict)
		s2 := string(mr2.bytes)
		testing.expect(t, strings.contains(s2, "ours") && strings.contains(s2, "theirs"), s2)

		// Per-doc schema validation passes on valid multi-doc YAML.
		sch_src := tb(`{"type":"object","required":["apiVersion","kind","metadata"]}`)
		sc, sc_err := schema.compile_text(sch_src, {reader = engine.schema_reader(.Json)})
		testing.expect_value(t, sc_err.kind, schema.Error_Kind.None)
		defer schema.destroy(sc)
		mr3 := engine.merge_bytes(base, base, base2, yaml.Spec.Yaml_1_2, {schema_plan = &sc.plan, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr3)
		testing.expect_value(t, mr3.outcome, engine.Merge_Outcome.Clean)
	}

	// 7. `merge_lines_diff3` missing final newline does not glue lines or corrupt markers.
	{
		base := tb("a\nb")
		ours := tb("a\nb")
		theirs := tb("a\nb\nc\n")
		out, has_c, err := engine.merge_lines_diff3(base, ours, theirs, {}, alloc)
		defer delete(out, alloc)
		testing.expect_value(t, err, nil)
		testing.expect(t, !has_c)
		testing.expect_value(t, string(out), "a\nb\nc\n")
	}

	// 8. Large object (300 keys) merges cleanly and quickly via reusable `diff.Pair` + key maps.
	{
		b_sb, o_sb, t_sb: strings.Builder
		strings.builder_init(&b_sb, alloc); defer strings.builder_destroy(&b_sb)
		strings.builder_init(&o_sb, alloc); defer strings.builder_destroy(&o_sb)
		strings.builder_init(&t_sb, alloc); defer strings.builder_destroy(&t_sb)
		strings.write_string(&b_sb, "{\n")
		strings.write_string(&o_sb, "{\n")
		strings.write_string(&t_sb, "{\n")
		for i in 0 ..< 300 {
			c := "," if i < 299 else ""
			fmt.sbprintf(&b_sb, "  \"k%d\": %d%s\n", i, i, c)
			fmt.sbprintf(&o_sb, "  \"k%d\": %d%s\n", i, i + 1000 if i == 10 else i, c)
			fmt.sbprintf(&t_sb, "  \"k%d\": %d%s\n", i, i + 2000 if i == 250 else i, c)
		}
		strings.write_string(&b_sb, "}\n")
		strings.write_string(&o_sb, "}\n")
		strings.write_string(&t_sb, "}\n")
		mr := engine.merge_bytes(tb(strings.to_string(b_sb)), tb(strings.to_string(o_sb)), tb(strings.to_string(t_sb)), json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, `"k10": 1010`) && strings.contains(s, `"k250": 2250`), s)
	}

	// 9. CBOR `.Wide` tag number (>255) and indefinite byte string survive merge.
	{
		bc := []u8{0xA2, 0x61, 'a', 0xD9, 0x01, 0x02, 0x01, 0x61, 'b', 0x5F, 0x41, 0xAA, 0x41, 0xBB, 0xFF}
		oc := []u8{0xA2, 0x61, 'a', 0xD9, 0x01, 0x02, 0x02, 0x61, 'b', 0x5F, 0x41, 0xAA, 0x41, 0xBB, 0xFF}
		tc := []u8{0xA2, 0x61, 'a', 0xD9, 0x01, 0x02, 0x01, 0x61, 'b', 0x5F, 0x41, 0xCC, 0xFF}
		mc := engine.merge_bytes(bc, oc, tc, cbor.Spec.Cbor, {}, alloc)
		defer engine.merge_result_destroy(&mc)
		testing.expect_value(t, mc.outcome, engine.Merge_Outcome.Clean)
		// Verify decoded output is valid CBOR containing byte 0xCC (not framing bytes).
		verr := engine.validate(mc.bytes, cbor.Spec.Cbor, {}, alloc)
		testing.expect_value(t, verr, nil)
		has_cc := false
		for by in mc.bytes { if by == 0xCC { has_cc = true } }
		testing.expect(t, has_cc)
	}

	// 10. Multi-key prepend stays together and keeps order at the start of an object.
	{
		base := tb("{\n  \"c\": 3\n}\n")
		ours := tb("{\n  \"c\": 3\n}\n")
		theirs := tb("{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		ia := strings.index(s, `"a"`)
		ib := strings.index(s, `"b"`)
		ic := strings.index(s, `"c"`)
		testing.expect(t, ia >= 0 && ib > ia && ic > ib, s)
	}

	// 11. Prepend in keyed array + conflict on element 0 remaps path to /services/1/port.
	{
		base := tb("{\n  \"services\": [\n    {\n      \"name\": \"a\",\n      \"port\": 1\n    }\n  ]\n}\n")
		ours := tb("{\n  \"services\": [\n    {\n      \"name\": \"a\",\n      \"port\": 10\n    }\n  ]\n}\n")
		theirs := tb("{\n  \"services\": [\n    {\n      \"name\": \"z\",\n      \"port\": 9\n    },\n    {\n      \"name\": \"a\",\n      \"port\": 20\n    }\n  ]\n}\n")
		steps := [?]tape.Step{tape.Name("services")}
		rules := [?]diff.Key_Rule{{at = steps[:], member = "name"}}
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {keys = rules[:], fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		testing.expect_value(t, mr.conflicts[0].path, "/services/1/port")
	}

	// 12. Escaped >256B string merged from theirs has exact length (no trailing garbage bytes).
	{
		long_esc := strings.repeat("\\n", 150, alloc); defer delete(long_esc, alloc)
		theirs_s := fmt.aprintf("{{\n  \"a\": \"%s\"\n}}\n", long_esc, allocator = alloc); defer delete(theirs_s, alloc)
		mr := engine.merge_bytes(tb("{\n  \"a\": \"x\"\n}\n"), tb("{\n  \"a\": \"x\"\n}\n"), tb(theirs_s), json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		testing.expect_value(t, string(mr.bytes), theirs_s)
	}

	// 13. Multi-document YAML merge preserves exact document count without injecting spurious null docs.
	{
		base := tb("a: 1\n---\nb: 2\n")
		ours := tb("a: 10\n---\nb: 2\n")
		theirs := tb("a: 1\n---\nb: 20\n")
		mr := engine.merge_bytes(base, ours, theirs, yaml.Spec.Yaml_1_2, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		testing.expect(t, !strings.contains(string(mr.bytes), "---\n---"), string(mr.bytes))
		rec := yaml.records_open(mr.bytes, .Concatenated, .Yaml_1_2, {})
		defer tape.destroy_records(&rec)
		spans: [8]tape.Record
		n := yaml.records_next(&rec, spans[:], alloc)
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, n, 2)
	}
	{
		base := tb("a: 1\n---\nb: 2\n---\nc: 3\n")
		ours := tb("a: 10\n---\nb: 2\n---\nc: 3\n")
		theirs := tb("a: 1\n---\nb: 20\n---\nc: 30\n")
		mr := engine.merge_bytes(base, ours, theirs, yaml.Spec.Yaml_1_2, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		rec := yaml.records_open(mr.bytes, .Concatenated, .Yaml_1_2, {})
		defer tape.destroy_records(&rec)
		spans: [8]tape.Record
		n := yaml.records_next(&rec, spans[:], alloc)
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, n, 3)
	}

	// 14. Unkeyed array container modify-vs-delete and move-vs-delete report conflicts instead of dropping deletes.
	{
		// Container modify-vs-delete (both directions).
		b := tb("[{\"x\":1}]\n")
		o := tb("[{\"x\":2}]\n")
		th := tb("[]\n")
		mr1 := engine.merge_bytes(b, o, th, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr1)
		testing.expect(t, mr1.outcome == .Conflict || mr1.outcome == .Fallback_Conflict)
		mr2 := engine.merge_bytes(b, th, o, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr2)
		testing.expect(t, mr2.outcome == .Conflict || mr2.outcome == .Fallback_Conflict)
		// Strategy .Theirs on modify-vs-delete accepts theirs' deletion.
		mt := engine.merge_bytes(b, o, th, json.Spec.Json, {strategy = .Theirs, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mt)
		testing.expect_value(t, mt.outcome, engine.Merge_Outcome.Clean)
		testing.expect_value(t, strings.trim_space(string(mt.bytes)), "[]")

		// Move-vs-delete (both directions).
		mb := tb("[1,2,3]\n")
		mm := tb("[1,3,2]\n")
		md := tb("[1,3]\n")
		mr3 := engine.merge_bytes(mb, mm, md, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr3)
		testing.expect(t, mr3.outcome == .Conflict || mr3.outcome == .Fallback_Conflict)
		mr4 := engine.merge_bytes(mb, md, mm, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr4)
		testing.expect(t, mr4.outcome == .Conflict || mr4.outcome == .Fallback_Conflict)
	}

	// 15. `merge --facts` strips existing comment markers before writing so markers are never doubled.
	{
		fb := tb("a: 1\nb: 2\n")
		fo := tb("a: 1\nb: 2\n# ours comment\n")
		ft := tb("# theirs comment\na: 1\nb: 2\n")
		mr := engine.merge_bytes(fb, fo, ft, yaml.Spec.Yaml_1_2, {facts = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "# theirs comment") && !strings.contains(s, "# #"), s)
	}
	{
		fb := tb("a = 1\nb = 2\n")
		fo := tb("a = 1\nb = 2\n# ours\n")
		ft := tb("# theirs\na = 1\nb = 2\n")
		mr := engine.merge_bytes(fb, fo, ft, toml.Spec.Toml_1_0, {facts = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "# theirs") && !strings.contains(s, "# #"), s)
	}
	{
		fb := tb("{\n  \"a\": 1,\n  \"b\": 2\n}\n")
		fo := tb("{\n  \"a\": 1,\n  \"b\": 2\n}\n// ours\n")
		ft := tb("// theirs\n{\n  \"a\": 1,\n  \"b\": 2\n}\n")
		mr := engine.merge_bytes(fb, fo, ft, json.Spec.Jsonc, {facts = true, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "// theirs") && !strings.contains(s, "// //"), s)
	}

	// 16. `merge --dups refuse` refuses duplicate keys even on pair-equal fast path and never degrades to diff3.
	{
		b := tb("{\"a\":1,\"a\":2}\n")
		o := tb("{\"a\":1,\"a\":2}\n")
		th := tb("{\"a\":1,\"a\":3}\n")
		mr := engine.merge_bytes(b, o, th, json.Spec.Json, {read = {dups = .Refuse}, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Error)

		o2 := tb("{\"a\":1,\"a\":4}\n")
		mr2 := engine.merge_bytes(b, o2, th, json.Spec.Json, {read = {dups = .Refuse}, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr2)
		testing.expect_value(t, mr2.outcome, engine.Merge_Outcome.Error)
	}

	// 17. Multi-doc YAML with `--dups refuse` refuses duplicate keys on both pair-equal and 3-way paths without diff3 fallback.
	{
		yb := tb("a: 1\n---\nk: 1\nk: 2\n")
		yo := tb("a: 1\n---\nk: 1\nk: 2\n")
		yt := tb("a: 2\n---\nk: 1\nk: 3\n")
		mr_fast := engine.merge_bytes(yb, yo, yt, yaml.Spec.Yaml_1_2, {read = {dups = .Refuse}, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr_fast)
		testing.expect_value(t, mr_fast.outcome, engine.Merge_Outcome.Error)

		yb2 := tb("a: 1\n---\nk: 1\n")
		yo2 := tb("a: 1\n---\nk: 1\n")
		yt2 := tb("a: 2\n---\nk: 1\nk: 2\n")
		mr_win := engine.merge_bytes(yb2, yo2, yt2, yaml.Spec.Yaml_1_2, {read = {dups = .Refuse}, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr_win)
		testing.expect_value(t, mr_win.outcome, engine.Merge_Outcome.Error)

		yo3 := tb("a: 10\n---\nk: 1\n")
		mr_3way := engine.merge_bytes(yb2, yo3, yt2, yaml.Spec.Yaml_1_2, {read = {dups = .Refuse}, fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr_3way)
		testing.expect_value(t, mr_3way.outcome, engine.Merge_Outcome.Error)
	}

	// 18. Multi-doc YAML merge emits `...` before `%YAML`/`%TAG` directives when preceding doc lacks an end marker.
	{
		base := tb("a: 1\n...\n%YAML 1.2\n---\nb: 2\n")
		ours := tb("a: 10\n...\n%YAML 1.2\n---\nb: 2\n")
		theirs := tb("a: 1\n...\n%YAML 1.2\n---\nb: 20\n")
		mr := engine.merge_bytes(base, ours, theirs, yaml.Spec.Yaml_1_2, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Clean)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "...\n%YAML 1.2"), s)
		rec := yaml.records_open(mr.bytes, .Concatenated, .Yaml_1_2, {})
		defer tape.destroy_records(&rec)
		spans: [8]tape.Record
		n := yaml.records_next(&rec, spans[:], alloc)
		testing.expect_value(t, rec.err, nil)
		testing.expect_value(t, n, 2)
	}
}

@(test)
merge_long_escaped_strings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	track: mem.Tracking_Allocator
	alloc := tracking_init(&track)
	defer tracking_done(t, &track)

	// Decoded length (300 bytes) exceeds the 256-byte stack scratch buffer while raw encoded
	// length (600 bytes) is strictly larger, exercising the heap-allocated copy path in
	// `decode_bytes_owned`. All three sides differ so `merge_bytes` runs the full tree merge.
	long_esc := strings.repeat("\\n", 300, alloc)
	defer delete(long_esc, alloc)
	want_decoded := strings.repeat("\n", 300, alloc)
	defer delete(want_decoded, alloc)

	// 1. Update an existing member and insert a new member with >256B escaped strings.
	{
		base := tb("{\n  \"k\": 1,\n  \"a\": \"x\"\n}\n")
		ours := tb("{\n  \"k\": 2,\n  \"a\": \"x\"\n}\n")
		theirs := strings.concatenate({"{\n  \"k\": 1,\n  \"a\": \"", long_esc, "\",\n  \"", long_esc, "\": \"", long_esc, "\"\n}\n"}, alloc)
		defer delete(theirs, alloc)

		mr := engine.merge_bytes(base, ours, tb(theirs), json.Spec.Json, {fallback_diff3 = false}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expectf(t, mr.outcome == .Clean, "outcome=%v err=%q bytes=%q", mr.outcome, mr.err_detail, string(mr.bytes))
		testing.expect_value(t, len(mr.conflicts), 0)

		doc, berr := engine.build(mr.bytes, json.Spec.Json, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		r := tape.Reader{doc = &doc}
		a_node, a_p := tape.member(r, tape.ROOT, "a")
		testing.expect_value(t, a_p, tape.Presence.Found)
		scratch: [64]u8 = ---
		a_text, a_own, a_st := tape.decode_text(&doc, a_node, scratch[:], alloc)
		defer if a_own != nil { delete(a_own, alloc) }
		testing.expect_value(t, a_st, tape.Text_Decode_Status.Ok)
		testing.expect_value(t, a_text, want_decoded)

		ek_node, ek_p := tape.member(r, tape.ROOT, want_decoded)
		testing.expect_value(t, ek_p, tape.Presence.Found)
		ek_text, ek_own, ek_st := tape.decode_text(&doc, ek_node, scratch[:], alloc)
		defer if ek_own != nil { delete(ek_own, alloc) }
		testing.expect_value(t, ek_st, tape.Text_Decode_Status.Ok)
		testing.expect_value(t, ek_text, want_decoded)
	}

	// 2. Pinpoint conflict on a member with a short escaped key (uses stack scratch in splicer).
	{
		base := tb("{\n  \"a\\nb\": 1,\n  \"keep\": 0\n}\n")
		ours := tb("{\n  \"a\\nb\": 2,\n  \"keep\": 0\n}\n")
		theirs := tb("{\n  \"a\\nb\": 3,\n  \"keep\": 9\n}\n")
		mr := engine.merge_bytes(base, ours, theirs, json.Spec.Json, {fallback_diff3 = true}, alloc)
		defer engine.merge_result_destroy(&mr)
		testing.expect_value(t, mr.outcome, engine.Merge_Outcome.Conflict)
		s := string(mr.bytes)
		testing.expect(t, strings.contains(s, "<<<<<<<") && strings.contains(s, ">>>>>>>"), s)
		testing.expect(t, strings.contains(s, `"keep": 9`), s)
	}
}
