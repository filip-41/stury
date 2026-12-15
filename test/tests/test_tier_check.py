"""Unit tests for ELF symbol table parsing in `runner.tier_check`."""
from __future__ import annotations

import unittest

from runner.tier_check import SYMTAB_ENTRY


class TierCheckTest(unittest.TestCase):
    def test_symtab_entry_strips_visibility_prefix(self) -> None:
        cases = (
            ("0000000000000000 g     F .text\t0000000000000052 runtime::__type_info_of", "runtime::__type_info_of"),
            ("0000000000000000 g     F .text\t0000000000000052 .hidden runtime::__type_info_of", "runtime::__type_info_of"),
            ("0000000000000010 g     F .text\t0000000000000020 .protected dsv::line_end_v3", "dsv::line_end_v3"),
            ("0000000000000020 l     F .text\t0000000000000010 .internal json::string_span_v3", "json::string_span_v3"),
        )
        for line, want in cases:
            m = SYMTAB_ENTRY.match(line)
            self.assertIsNotNone(m, line)
            assert m is not None
            self.assertEqual(m.group(5), want)


if __name__ == "__main__":
    unittest.main()
