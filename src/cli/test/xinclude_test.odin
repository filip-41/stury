package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
xinclude_entities_percent_decoding_and_fragment_rejection :: proc(t: ^testing.T) {
	testkit.deadline(t)
	outer := make_tmp_dir(t); defer drop_tmp_dir(outer)
	box := make_subdir(t, outer, "box"); defer delete(box)
	sub := make_subdir(t, box, "sub dir"); defer delete(sub)

	secret := write_tmp_str(t, outer, "secret.xml", `<secret>LEAK</secret>`); defer delete(secret)

	// 1. Included XML with internal-subset DTD entities expands cleanly (plain + xpointer).
	ent_f := write_tmp_str(t, box, "ent.xml",
		`<?xml version="1.0"?><!DOCTYPE part [<!ENTITY greet "Hello &amp; World"><!ENTITY sub "<tag>ok</tag>">]>` +
		`<part id="p1" msg="&greet;">&greet; &sub;</part>`,
	); defer delete(ent_f)

	main_ent := write_tmp_str(t, box, "main_ent.xml",
		`<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="ent.xml"/>` +
		`<xp><xi:include href="ent.xml" xpointer="element(p1)"/></xp>` +
		`</root>`,
	); defer delete(main_ent)

	rent := invoke({"--xinclude", "--xinclude-base", box, "--xpath", "-r", "//part/@msg", main_ent}); defer run_out_destroy(&rent)
	testing.expectf(t, rent.code == 0, "xinclude internal DTD failed: %s", rent.stderr)
	testing.expect_value(t, rent.stdout, "Hello & World\nHello & World\n")

	rent_tag := invoke({"--xinclude", "--xinclude-base", box, "--xpath", "-r", "//tag/text()", main_ent}); defer run_out_destroy(&rent_tag)
	testing.expect_value(t, rent_tag.code, 0)
	testing.expect_value(t, rent_tag.stdout, "ok\nok\n")

	// 2. Percent-decoded `%20` in `href` resolves `sub dir/a b.xml` and `sub dir/note 1.txt`.
	sp_xml := write_tmp_str(t, sub, "a b.xml", `<item>spaced</item>`); defer delete(sp_xml)
	sp_txt := write_tmp_str(t, sub, "note 1.txt", `text ok`); defer delete(sp_txt)
	main_sp := write_tmp_str(t, box, "main_sp.xml",
		`<root xmlns:xi="http://www.w3.org/2001/XInclude">` +
		`<xi:include href="sub%20dir/a%20b.xml"/>` +
		`<t><xi:include href="sub%20dir/note%201.txt" parse="text"/></t>` +
		`</root>`,
	); defer delete(main_sp)

	rsp := invoke({"--xinclude", "--xinclude-base", box, "-c", ".", main_sp}); defer run_out_destroy(&rsp)
	testing.expectf(t, rsp.code == 0, "xinclude %%20 failed: %s", rsp.stderr)
	testing.expect(t, strings.contains(rsp.stdout, `"spaced"`) && strings.contains(rsp.stdout, `"text ok"`), rsp.stdout)

	// 3. Percent-encoded traversal (`%2e%2e`), encoded root escape (`%2f`), encoded scheme (`file%3a`),
	//    and `%00` NUL byte MUST be rejected as forbidden and NEVER trigger `<xi:fallback>`.
	abs_secret_tmp, abs_tmp_alloc := strings.replace_all(secret, "/", "%2f", context.allocator)
	defer if abs_tmp_alloc { delete(abs_secret_tmp) }
	abs_secret_esc, abs_esc_alloc := strings.replace_all(abs_secret_tmp, "\\", "%5c", context.allocator)
	defer if abs_esc_alloc { delete(abs_secret_esc) }
	for bad_href in ([?]string{
		"%2e%2e/secret.xml",
		"%2e%2e%2fsecret.xml",
		"sub%20dir/%2e%2e/%2e%2e/secret.xml",
		abs_secret_esc,
		"ent%00.xml",
		"file%3a%2f%2f/etc/passwd",
	}) {
		bad_doc := strings.concatenate({
			`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`,
			bad_href,
			`"><xi:fallback><fb>SWALLOWED</fb></xi:fallback></xi:include></root>`,
		})
		defer delete(bad_doc)
		bf := write_tmp_str(t, box, "bad_sec.xml", bad_doc); defer delete(bf)
		rb := invoke({"--xinclude", "--xinclude-base", box, ".", bf}); defer run_out_destroy(&rb)
		testing.expectf(t, rb.code != 0, "expected %q to be refused", bad_href)
		testing.expectf(t, !strings.contains(rb.stdout, "LEAK") && !strings.contains(rb.stdout, "SWALLOWED"), "bad_href=%q stdout=%q", bad_href, rb.stdout)
	}

	// 4. `#fragment` in `href` is rejected as fatal syntax error and NEVER triggers `<xi:fallback>`.
	for frag_href in ([2]string{"ent.xml#p1", "#p1"}) {
		fdoc := strings.concatenate({
			`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`,
			frag_href,
			`"><xi:fallback><fb>SWALLOWED</fb></xi:fallback></xi:include></root>`,
		})
		defer delete(fdoc)
		ff := write_tmp_str(t, box, "frag.xml", fdoc); defer delete(ff)
		rf := invoke({"--xinclude", "--xinclude-base", box, ".", ff}); defer run_out_destroy(&rf)
		testing.expectf(t, rf.code != 0, "expected fragment href %q to fail", frag_href)
		testing.expectf(t, !strings.contains(rf.stdout, "SWALLOWED"), "fallback swallowed fragment %q: %s", frag_href, rf.stdout)
	}

	// 5. `--where --xinclude` maps included elements to the included file/line and root elements to the root file/line.
	{
		inc_f := write_tmp_str(t, box, "inc_where.xml", "<part>\n  <val>hit</val>\n</part>\n"); defer delete(inc_f)
		root_f := write_tmp_str(t, box, "root_where.xml",
			"<root xmlns:xi=\"http://www.w3.org/2001/XInclude\">\n" +
			"  <xi:include href=\"inc_where.xml\"/>\n" +
			"  <tail>ok</tail>\n" +
			"</root>\n",
		); defer delete(root_f)
		rw := invoke({"--xinclude", "--xinclude-base", box, "--where", "-c", ".root.part.val", root_f}); defer run_out_destroy(&rw)
		testing.expect_value(t, rw.code, 0)
		testing.expectf(t, strings.contains(rw.stdout, "inc_where.xml:2:"), "expected inc_where.xml:2: in %q", rw.stdout)
		rt := invoke({"--xinclude", "--xinclude-base", box, "--where", "-c", ".root.tail", root_f}); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)
		testing.expectf(t, strings.contains(rt.stdout, "root_where.xml:3:"), "expected root_where.xml:3: in %q", rt.stdout)
	}
}
