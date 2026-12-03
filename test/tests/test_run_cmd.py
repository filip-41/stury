"""`_run_cmd`: failed commands always report their exit code or signal name."""
from __future__ import annotations

import os
import signal
import sys
import unittest

from runner.cli import _format_exit_status, _run_cmd


class RunCmdTest(unittest.TestCase):
    def test_success_returns_empty_output(self) -> None:
        ok, out = _run_cmd([sys.executable, "-c", "pass"])
        self.assertTrue(ok)
        self.assertEqual(out, "")

    def test_nonzero_exit_with_empty_output_reports_code(self) -> None:
        ok, out = _run_cmd([sys.executable, "-c", "import sys; sys.exit(42)"])
        self.assertFalse(ok)
        self.assertEqual(out, "exited with code 42")

    def test_nonzero_exit_with_output_includes_output_and_code(self) -> None:
        ok, out = _run_cmd([sys.executable, "-c", "import sys; print('boom'); sys.exit(3)"])
        self.assertFalse(ok)
        self.assertIn("boom", out)
        self.assertIn("exited with code 3", out)

    def test_format_exit_status_signals_and_codes(self) -> None:
        self.assertEqual(_format_exit_status(1), "exited with code 1")
        self.assertEqual(
            _format_exit_status(-signal.SIGSEGV),
            f"killed by signal SIGSEGV ({-int(signal.SIGSEGV)})",
        )
        self.assertEqual(
            _format_exit_status(-signal.SIGABRT),
            f"killed by signal SIGABRT ({-int(signal.SIGABRT)})",
        )
        if hasattr(signal, "SIGKILL"):
            self.assertEqual(
                _format_exit_status(-signal.SIGKILL),
                f"killed by signal SIGKILL ({-int(signal.SIGKILL)})",
            )

    @unittest.skipUnless(os.name == "posix", "POSIX signal termination test")
    def test_killed_subprocess_reports_signal_name(self) -> None:
        ok, out = _run_cmd([sys.executable, "-c", "import os, signal; os.kill(os.getpid(), signal.SIGTERM)"])
        self.assertFalse(ok)
        self.assertEqual(out, f"killed by signal SIGTERM ({-int(signal.SIGTERM)})")


if __name__ == "__main__":
    unittest.main()
