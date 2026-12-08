package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

// Streams > 96 KiB of varied lines from a real file through `Byte_Stream` across multiple 32 KiB
// compactions and 64 KiB read refills, verifying every byte of every returned slice stays intact.
@(test)
byte_stream_raw_line_compaction_integrity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t)
	defer drop_tmp_dir(dir)

	expected := make([dynamic]string, 0, 2000)
	defer {
		for s in expected {
			delete(s)
		}
		delete(expected)
	}
	payload := strings.builder_make()
	defer strings.builder_destroy(&payload)

	// Generate > 96 KiB of lines with varying lengths, CRLF and LF endings, and no-newline final line.
	alpha := "abcdefghijklmnopqrstuvwxyz0123456789"
	for i in 0 ..< 2400 {
		line := fmt.aprintf("line-%04d-payload-%08x-%s", i, u32(i * 2654435761), alpha[:(i % len(alpha)) + 1])
		if i == 2399 {
			// Final line intentionally omits trailing newline.
			append(&expected, line)
			strings.write_string(&payload, line)
		} else if i % 7 == 0 {
			when ODIN_OS == .Windows {
				append(&expected, line)
			} else {
				with_cr := strings.concatenate({line, "\r"})
				delete(line)
				append(&expected, with_cr)
			}
			strings.write_string(&payload, expected[len(expected) - 1])
			when ODIN_OS == .Windows {
				strings.write_string(&payload, "\r\n")
			} else {
				strings.write_byte(&payload, '\n')
			}
		} else {
			append(&expected, line)
			strings.write_string(&payload, line)
			strings.write_byte(&payload, '\n')
		}
	}
	testing.expect(t, strings.builder_len(payload) > 96 * 1024, "expected > 96 KiB test stream")

	path := write_tmp_file(t, dir, "lines.txt", transmute([]u8)strings.to_string(payload))
	defer delete(path)

	bs, ok := cli.byte_stream_open(path, nil, io.Writer{}, context.allocator)
	testing.expect(t, ok, "byte_stream_open")
	defer cli.byte_stream_close(&bs)

	got_idx := 0
	for {
		line: string
		has, had_nl, err := cli.byte_stream_next_raw_line(&bs, &line)
		testing.expect_value(t, err, os.Error(nil))
		if !has {
			break
		}
		testing.expectf(t, got_idx < len(expected), "extra line at %d", got_idx)
		if got_idx < len(expected) {
			testing.expect_value(t, line, expected[got_idx])
			testing.expect_value(t, had_nl, got_idx != len(expected) - 1)
		}
		got_idx += 1
	}
	testing.expect_value(t, got_idx, len(expected))

	// Also exercise `-R` end-to-end on the same > 96 KiB file.
	r := invoke({"-R", "-r", ".", path})
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	lines_out := strings.split(strings.trim_right(r.stdout, "\n"), "\n")
	defer delete(lines_out)
	testing.expect_value(t, len(lines_out), len(expected))
	if len(lines_out) == len(expected) {
		for want, idx in expected {
			testing.expect_value(t, lines_out[idx], want)
		}
	}
}

// Verifies overlay preservation works case-insensitively across all fact-bearing formats.
@(test)
overlay_preserved_case_insensitive_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Uppercase `--to JSONC` preserves comments on update.
	{
		r := invoke_str({"--from", "jsonc", "--to", "JSONC", `.a = 2`}, "// keep me\n{\"a\": 1}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "// keep me"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "2"), r.stdout)
	}
	// Uppercase `--to YAML` preserves comments on update.
	{
		r := invoke_str({"--from", "yaml", "--to", "YAML", `.a = 2`}, "# keep yaml\na: 1\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "# keep yaml"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "2"), r.stdout)
	}
	// Uppercase `--to HTML` preserves comments and attributes on update.
	{
		r := invoke_str({"--from", "html", "--to", "HTML", `.`}, "<!-- keep html --><div>hi</div>")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "keep html"), r.stdout)
	}
	// `--to JSON` (uppercase) routes cleanly as JSON without spurious non-JSON error.
	{
		r := invoke_str({"--to", "JSON", "-c", `.a`}, `{"a":42}`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "42\n")
	}
	// `-s --stream` slurps stream events into a single array matching `jq -s --stream`.
	{
		r := invoke_str({"-c", "-s", "--stream", `.`}, `{"a":1}`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "[[[\"a\"],1],[[\"a\"]]]\n")
	}
	// Multi-document YAML streams evaluate every document by default (matching `yq` and concatenated JSON).
	{
		r := invoke_str({"--from", "yaml", "-r", `.kind`}, "---\nkind: ConfigMap\n---\nkind: Service\n---\nkind: Deployment\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "ConfigMap\nService\nDeployment\n")
	}
}
