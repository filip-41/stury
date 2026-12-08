#+build !windows
package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "stury:testkit"

// Unix-specific security regressions for `cli/xinclude_fs.odin`:
// backslash sibling escape (`box\secret.xml`) and non-blocking FIFO rejection.
@(test)
cli_xinclude_unix_security_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	box, jerr := filepath.join({dir, "box"}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(box)
	testing.expect_value(t, os.make_directory(box), nil)

	// (a) Unix sibling file named `box\secret.xml` must NOT satisfy `path_is_within(box, ...)`.
	sib := write_tmp_file(t, dir, `box\secret.xml`, transmute([]u8)string(`<sec>LEAK</sec>`)); defer delete(sib)
	doc_sib := strings.concatenate({
		`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`, sib,
		`"><xi:fallback><fb>NO</fb></xi:fallback></xi:include></root>`,
	}, context.allocator)
	defer delete(doc_sib)
	doc_f := write_tmp_file(t, box, "sib.xml", transmute([]u8)doc_sib); defer delete(doc_f)

	r := invoke({"--xinclude", "--xinclude-base", box, ".", doc_f}); defer run_out_destroy(&r)
	testing.expect(t, r.code != 0, "expected Unix backslash sibling escape to be blocked")
	testing.expect(t, !strings.contains(r.stdout, "LEAK"), r.stdout)
	testing.expect(t, !strings.contains(r.stdout, "NO"), "fallback must not swallow security refusal")

	// (b) FIFO inside `box` must be rejected immediately without blocking or falling back.
	fifo_path, fjerr := filepath.join({box, "pipe.xml"}, context.allocator)
	testing.expect_value(t, fjerr, nil)
	defer delete(fifo_path)
	cfifo, cerr := strings.clone_to_cstring(fifo_path, context.allocator)
	testing.expect_value(t, cerr, nil)
	defer delete(cfifo)
	if posix.mkfifo(cfifo, {.IRUSR, .IWUSR}) == .OK {
		defer _ = os.remove(fifo_path)
		fifo_doc := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="pipe.xml"><xi:fallback><ok/></xi:fallback></xi:include></root>`
		ff := write_tmp_file(t, box, "use_fifo.xml", transmute([]u8)fifo_doc); defer delete(ff)
		rf := invoke({"--xinclude", "--xinclude-base", box, ".", ff}); defer run_out_destroy(&rf)
		testing.expect(t, rf.code != 0, "expected FIFO include to be rejected")
		testing.expect(t, !strings.contains(rf.stdout, "ok"), "fallback must not swallow FIFO refusal")
	}

	// (c) Dangling symlink directory inside `box` must return `.Forbidden` (never trigger `<xi:fallback>`).
	dangling_target, dt_err := filepath.join({dir, "missing_outside_dir"}, context.allocator)
	testing.expect_value(t, dt_err, nil)
	defer delete(dangling_target)
	dangling_link, dl_err := filepath.join({box, "dangling_dir"}, context.allocator)
	testing.expect_value(t, dl_err, nil)
	defer delete(dangling_link)
	ctarget, ct_err := strings.clone_to_cstring(dangling_target, context.allocator)
	testing.expect_value(t, ct_err, nil)
	defer delete(ctarget)
	clink, cl_err := strings.clone_to_cstring(dangling_link, context.allocator)
	testing.expect_value(t, cl_err, nil)
	defer delete(clink)
	if posix.symlink(ctarget, clink) == .OK {
		defer _ = os.remove(dangling_link)
		for href in ([2]string{"dangling_dir/a.xml", "dangling_dir/sub/a.xml"}) {
			ddoc := strings.concatenate({
				`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="`, href,
				`"><xi:fallback><fb>NO</fb></xi:fallback></xi:include></root>`,
			}, context.allocator)
			defer delete(ddoc)
			df := write_tmp_file(t, box, "use_dangling.xml", transmute([]u8)ddoc); defer delete(df)
			rd := invoke({"--xinclude", "--xinclude-base", box, ".", df}); defer run_out_destroy(&rd)
			testing.expectf(t, rd.code != 0, "expected dangling ancestor symlink %q to be refused", href)
			testing.expectf(t, !strings.contains(rd.stdout, "NO"), "fallback must not swallow dangling ancestor symlink %q: %s", href, rd.stdout)
		}
	}
}
