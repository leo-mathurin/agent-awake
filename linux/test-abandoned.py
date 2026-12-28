#!/usr/bin/env python3
"""Check which leftovers of a closed SSH session count as abandoned, without poweroff."""

import os
import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

DAEMON = Path(os.environ.get("AGENT_AWAKE_DAEMON", Path(__file__).with_name("agent-awake-daemon")))
MATCH = re.search(r"(?ms)^sortie_abandonnee\(\) \{\n.*?^\}", DAEMON.read_text())
assert MATCH is not None
# Run only the production function. No daemon loop or poweroff is loaded.
DRIVER = "set -uo pipefail\n" + MATCH.group() + '\nsortie_abandonnee "$1"\n'


class AbandonedOutputTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="agent-awake-abandoned-")
        self.addCleanup(temp.cleanup)
        self.file = Path(temp.name) / "output"

    def abandoned(self, command, close_reader=True):
        """Start a command on pipes, like ssh without a terminal, and check it."""
        process = subprocess.Popen(
            ["bash", "-c", command, "bash", str(self.file)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        assert process.stdout is not None and process.stderr is not None
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.stderr.close)
        if close_reader:
            process.stdout.close()
            process.stderr.close()
        comm = Path(f"/proc/{process.pid}/comm")
        deadline = time.monotonic() + 5
        while comm.read_text().strip() != "sleep":
            self.assertLess(time.monotonic(), deadline, "the command did not start")
            time.sleep(0.01)
        result = subprocess.run(
            ["bash", "-c", DRIVER, "bash", str(process.pid)], check=False, timeout=15
        )
        return result.returncode == 0

    def test_output_without_reader_is_abandoned(self):
        self.assertTrue(self.abandoned("exec sleep 30"))

    def test_discarded_errors_are_still_abandoned(self):
        self.assertTrue(self.abandoned("exec sleep 30 2>/dev/null"))

    def test_output_with_reader_is_work(self):
        self.assertFalse(self.abandoned("exec sleep 30", close_reader=False))

    def test_nohup_is_work(self):
        self.assertFalse(self.abandoned("exec nohup sleep 30"))

    def test_output_to_file_is_work(self):
        self.assertFalse(self.abandoned('exec sleep 30 >"$1" 2>&1'))

    def test_file_open_for_writing_is_work(self):
        self.assertFalse(self.abandoned('exec sleep 30 3>"$1"'))

    def test_missing_process_is_not_abandoned(self):
        result = subprocess.run(["bash", "-c", DRIVER, "bash", "999999999"], check=False)
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
