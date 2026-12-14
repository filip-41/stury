package fuzz_cli_config

import "base:runtime"
import "core:bytes"
import "core:c"
import fc "fuzz:harness/common"
import "stury:cli"

// Isolated sancov harness: Hermetic CLI argument parser/validator (`cli.check_args`)
// and `stury.toml` project config loader/policy engine (`cli.check_config_bytes`).
// Isolated from `cli` so `run_fuzz.py` only instruments `cli`, `toml`, and `json`.

@(export)
stury_fuzz_cli_config :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "cli_config", run_cli_config, allow_temp = true)
}

@(private = "file")
run_cli_config :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 2 {
		return
	}
	mode, _ := fc.cursor_u8(cur)
	rest := fc.cursor_rest(cur)
	if len(rest) > 8192 {
		return
	}

	if (mode & 0x01) == 0 {
		argv := make([dynamic]string, 0, 16, alloc)
		defer delete(argv)
		rem := rest
		for len(rem) > 0 && len(argv) < 32 {
			nul := bytes.index_byte(rem, 0)
			tok: []u8
			if nul < 0 {
				tok = rem
				rem = nil
			} else {
				tok = rem[:nul]
				rem = rem[nul + 1:]
			}
			_, _ = append(&argv, string(tok))
		}
		_ = cli.check_args(argv[:], alloc)
	} else {
		_ = cli.check_config_bytes(rest, "/fuzz/stury.toml", fc.null_writer(), alloc)
	}
}
