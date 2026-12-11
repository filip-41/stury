package cli_tests

import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(test)
serve_windows_pipe_name_normalization :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Good_Case :: struct {
		raw:  string,
		want: string,
	}
	good := [?]Good_Case{
		{`\\.\pipe\stury-foo`, `\\.\pipe\stury-foo`},
		{`\\.\PIPE\stury_bar.1`, `\\.\pipe\stury_bar.1`},
		{`//./pipe/stury-slash`, `\\.\pipe\stury-slash`},
		{`stury.sock`, `\\.\pipe\stury.sock`},
		{`/tmp/stury.sock`, `\\.\pipe\tmp_stury.sock`},
		{`./run/stury.sock`, `\\.\pipe\run_stury.sock`},
		{`C:\Temp\stury.sock`, `\\.\pipe\C_Temp_stury.sock`},
	}
	for tc in good {
		got, ok := cli.serve_normalize_pipe_name(tc.raw, context.allocator)
		testing.expectf(t, ok, "expected ok for %q", tc.raw)
		testing.expectf(t, got == tc.want, "raw=%q: got %q, want %q", tc.raw, got, tc.want)
		delete(got)
	}

	too_long := strings.repeat("a", cli.SERVE_WINDOWS_MAX_PIPE_NAME)
	defer delete(too_long)

	bad := [?]string{
		"",
		`\\.\pipe\`,
		`\\.\pipe\.`,
		`\\.\pipe\..`,
		`\\.\pipe\nested\name`,
		`\\.\pipe\bad/name`,
		`\\.\pipe\bad*name`,
		`\\remote-host\pipe\stury`,
		`//remote-host/pipe/stury`,
		"///",
		".",
		"..",
		"foo\x00bar",
		too_long,
	}
	for raw in bad {
		got, ok := cli.serve_normalize_pipe_name(raw, context.allocator)
		testing.expectf(t, !ok, "expected rejection for %q, got %q", raw, got)
		if len(got) > 0 {
			delete(got)
		}
	}

	// Verify `serve --help` documents both Unix sockets and Windows named pipes cross-platform.
	rh := invoke({"serve", "--help"}); defer run_out_destroy(&rh)
	testing.expect_value(t, rh.code, 0)
	testing.expect(t, strings.contains(rh.stdout, `\\.\pipe\`), rh.stdout)
	testing.expect(t, strings.contains(rh.stdout, "PIPE_REJECT_REMOTE_CLIENTS"), rh.stdout)
}
