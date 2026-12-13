package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_hcl_query_fmt_edit_and_autodetect :: proc(t: ^testing.T) {
	testkit.deadline(t)

	tf_src := "# prod\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2\n}\n"
	r_hcl := invoke_str({"--from", "tf", "-r", ".resource.aws_instance.web.ami"}, tf_src)
	defer run_out_destroy(&r_hcl)
	testing.expect_value(t, r_hcl.code, 0)
	testing.expect_value(t, r_hcl.stdout, "ami-123\n")

	r_hcl_edit := invoke_str({"--from", "hcl", "edit", ".resource.aws_instance.web.count = 4"}, tf_src)
	defer run_out_destroy(&r_hcl_edit)
	testing.expect_value(t, r_hcl_edit.code, 0)
	testing.expect_value(t, r_hcl_edit.stdout, "# prod\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 4\n}\n")

	// Surgical sibling block insertion + fmt block round-trip + float arithmetic.
	r_hcl_add_blk := invoke_str({"--from", "hcl", "edit", `.resource.aws_instance.db = {"ami": "ami-999"}`}, tf_src)
	defer run_out_destroy(&r_hcl_add_blk)
	testing.expect_value(t, r_hcl_add_blk.code, 0)
	testing.expect(t, strings.contains(r_hcl_add_blk.stdout, "# prod\nresource \"aws_instance\" \"web\" {\n  ami   = \"ami-123\"\n  count = 2\n}"), r_hcl_add_blk.stdout)
	testing.expect(t, strings.contains(r_hcl_add_blk.stdout, "resource \"aws_instance\" \"db\" {\n  ami = \"ami-999\"\n}"), r_hcl_add_blk.stdout)

	r_hcl_fmt := invoke_str({"--from", "hcl", "fmt"}, tf_src)
	defer run_out_destroy(&r_hcl_fmt)
	testing.expect_value(t, r_hcl_fmt.code, 0)
	testing.expect(t, strings.contains(r_hcl_fmt.stdout, "resource \"aws_instance\" \"web\" {"), r_hcl_fmt.stdout)

	r_hcl_float := invoke_str({"--from", "hcl", "-c", ".a + .b"}, "a = 1.5\nb = 2.25\n")
	defer run_out_destroy(&r_hcl_float)
	testing.expect_value(t, r_hcl_float.code, 0)
	testing.expect_value(t, r_hcl_float.stdout, "3.75\n")

	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	p_tf := write_tmp_file(t, dir, "main.tf", transmute([]u8)string("locals {\n  env = \"prod\"\n}\n")); defer delete(p_tf)

	rf := invoke({"-r", ".locals.env", p_tf}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, "prod\n")

	r_comp := invoke_str({"completions", "bash"}, "")
	defer run_out_destroy(&r_comp)
	testing.expect_value(t, r_comp.code, 0)
	testing.expect(t, strings.contains(r_comp.stdout, "hcl"), "completions missing hcl")
}

@(test)
cli_hcl_template_syntax_fact_and_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := "a = \"${var.x}\"\nb = \"$${literal}\"\nc = <<-EOT\n  hi ${var.y}\nEOT\n"

	r := invoke_str({"--from", "hcl", "-c", "[.a.@template_syntax, .b.@template_syntax, .c.@template_syntax]"}, src)
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stdout, "[true,false,true]\n")

	r2 := invoke_str({"--from", "hcl", "--to", "hcl", "."}, src)
	defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, src)

	r3 := invoke_str({"--from", "hcl", "--to", "hcl", `.a = "${var.z}"`}, src)
	defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect(t, strings.contains(r3.stdout, `a = "${var.z}"`), r3.stdout)
	testing.expect(t, !strings.contains(r3.stdout, `a = "$${var.z}"`), r3.stdout)

	r4 := invoke_str({"--from", "hcl", "--to", "json", "--facts", "."}, src)
	defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect(t, strings.contains(r4.stderr, "template syntax"), r4.stderr)
}
