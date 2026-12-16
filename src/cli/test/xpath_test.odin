package cli_tests

import "core:fmt"
import "core:testing"
import "stury:testkit"

@(test)
xpath_and_css_text_provenance_path_out_and_where :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	xml_f := write_tmp_str(t, dir, "doc.xml",
		"<root>\n  <item id=\"x1\"><name>bolt</name></item>\n  <item id=\"x2\"><name>nut</name></item>\n  <mix>hi <b>there</b></mix>\n</root>\n",
	)
	defer delete(xml_f)

	html_f := write_tmp_str(t, dir, "page.html",
		"<html>\n<body>\n  <p class=\"lead\">first</p>\n  <p><a href=\"/about\">About</a></p>\n</body>\n</html>\n",
	)
	defer delete(html_f)

	// 1. `--xpath` text() preserves originating node provenance across `--path-out` dialects.
	for tc in ([?]struct { args: []string, want: string }{
		{{"--xpath", "--path-out", "xpath", "//item/name/text()", xml_f}, "/root/item[1]/name\n/root/item[2]/name\n"},
		{{"--xpath", "--path-out", "jq", "//item/name/text()", xml_f}, ".root.item[0].name\n.root.item[1].name\n"},
		{{"--xpath", "--path-out", "css", "//item/name/text()", xml_f}, "root > item:nth-of-type(1) > name\nroot > item:nth-of-type(2) > name\n"},
		{{"--xpath", "--path-out", "xpath", "//mix/text()", xml_f}, "/root/mix/text()\n"},
	}) {
		expect_cli(t, tc.args, want_stdout = tc.want)
	}

	// `--xpath --where` on text() reports file:line:col without `(computed)`.
	rxw := invoke({"--xpath", "--where", "-r", "//item[@id='x2']/name/text()", xml_f}); defer run_out_destroy(&rxw)
	testing.expect_value(t, rxw.code, 0)
	testing.expect_value(t, rxw.stdout, fmt.tprintf("%s:3:23: nut\n", xml_f))

	// 2. `--css` text{} and html{} preserve originating element provenance for `--path-out` and `--where`.
	for cc in ([?]struct { args: []string, want: string }{
		{{"--css", "--path-out", "xpath", "p.lead text{}", html_f}, "/html/body/p[1]\n"},
		{{"--css", "--path-out", "css", "p.lead text{}", html_f}, "html > body > p:nth-of-type(1)\n"},
		{{"--css", "--path-out", "xpath", "a html{}", html_f}, "/html/body/p[2]/a\n"},
		{{"--css", "--path-out", "css", "a html{}", html_f}, "html > body > p:nth-of-type(2) > a\n"},
	}) {
		expect_cli(t, cc.args, want_stdout = cc.want)
	}

	rcw := invoke({"--css", "--where", "-r", "p.lead text{}", html_f}); defer run_out_destroy(&rcw)
	testing.expect_value(t, rcw.code, 0)
	testing.expect_value(t, rcw.stdout, fmt.tprintf("%s:3:19: first\n", html_f))
}
