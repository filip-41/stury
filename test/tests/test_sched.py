"""Scheduler slot reservation tests: multi-slot critical-path jobs are not starved by smaller backfills."""
from __future__ import annotations

import tempfile
import threading
import time
import unittest
from pathlib import Path

from runner.graph import StampStore
from runner.sched import Job, run_jobs


class SchedReservationTest(unittest.TestCase):
    def test_head_of_line_reservation_prevents_multi_slot_starvation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            stamps = StampStore(Path(td))
            stamps.timings["a_first"] = 100.0
            stamps.timings["b_heavy"] = 80.0
            stamps.timings["c_small1"] = 10.0
            stamps.timings["d_small2"] = 10.0

            order: list[str] = []
            lock = threading.Lock()
            first_started = threading.Event()
            release_first = threading.Event()

            def _make(name: str, hold: bool = False):
                def _fn() -> tuple[bool, str]:
                    with lock:
                        order.append(name)
                    if hold:
                        first_started.set()
                        release_first.wait(timeout=2.0)
                    else:
                        time.sleep(0.01)
                    return True, ""
                return _fn

            # Release a_first shortly after it starts so b_heavy can launch once slots drain.
            def _releaser() -> None:
                first_started.wait(timeout=2.0)
                time.sleep(0.05)
                release_first.set()

            t = threading.Thread(target=_releaser, daemon=True)
            t.start()
            jobs = [
                Job("a_first", "k1", _make("a_first", hold=True), slots=2, stampable=False),
                Job("b_heavy", "k2", _make("b_heavy"), slots=4, stampable=False),
                Job("c_small1", "k3", _make("c_small1"), slots=1, stampable=False),
                Job("d_small2", "k4", _make("d_small2"), slots=1, stampable=False),
            ]
            rc = run_jobs(jobs, stamps, max_workers=4, force=True)
            t.join(timeout=2.0)
            self.assertEqual(rc, 0)
            # b_heavy must start before c_small1/d_small2 even though 2 slots were briefly free while a_first ran.
            self.assertEqual(order[:2], ["a_first", "b_heavy"])


if __name__ == "__main__":
    unittest.main()
