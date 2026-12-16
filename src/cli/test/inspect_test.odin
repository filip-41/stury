package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_inspect_malformed_ndjson_exits_nonzero :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Valid NDJSON succeeds with record summary.
	ok_r := invoke_str({"inspect", "--from", "ndjson"}, "{\"a\":1}\n{\"a\":2}\n")
	defer run_out_destroy(&ok_r)
	testing.expect_value(t, ok_r.code, 0)
	testing.expect(t, strings.contains(ok_r.stdout, `"num_documents": 2`), ok_r.stdout)

	// Malformed NDJSON and JSON-seq exit non-zero (5) rather than 0.
	bad_nd := invoke_str({"inspect", "--from", "ndjson"}, "{\"a\":1}\n{bad}\n")
	defer run_out_destroy(&bad_nd)
	testing.expect_value(t, bad_nd.code, 5)

	bad_seq := invoke_str({"inspect", "--from", "json-seq"}, "\x1e{\"a\":1}\n\x1e{bad}\n")
	defer run_out_destroy(&bad_seq)
	testing.expect_value(t, bad_seq.code, 5)
}
