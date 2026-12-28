#!/usr/bin/env python3
"""Check that a diagnosis never hides container work from the service, without Docker."""

import importlib.machinery
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

HELPER = Path(__file__).with_name("agent-awake-docker")
LOADER = importlib.machinery.SourceFileLoader("agent_awake_docker", str(HELPER))
SPEC = importlib.util.spec_from_loader("agent_awake_docker", LOADER)
assert SPEC is not None
sys.dont_write_bytecode = True
docker = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(docker)


class DiagnoseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="agent-awake-docker-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.state = self.root / "state/docker.json"

    def check(self, seconds, cpu, *options):
        sample = {"id": {"name": "job", "time": seconds, "cpu": cpu, "network": 0, "io": 0}}
        arguments = ["agent-awake-docker", "--state", str(self.state),
                     "--thresholds", str(self.root / "none.json"), *options]
        output = io.StringIO()
        with mock.patch.object(docker, "snapshot", return_value=(1, 0, sample)), \
                mock.patch.object(sys, "argv", arguments), redirect_stdout(output):
            docker.main()
        return output.getvalue().split()[1] == "1"

    def test_work_seen_by_a_diagnosis_still_counts_for_the_service(self):
        self.check(0, 0)
        self.assertTrue(self.check(14, 5_000_000_000, "--diagnose"))
        self.assertTrue(self.check(15, 5_000_000_000))

    def test_diagnosis_does_not_write_state(self):
        self.check(0, 0)
        before = self.state.read_bytes()
        self.check(14, 5_000_000_000, "--diagnose")
        self.assertEqual(self.state.read_bytes(), before)
        self.assertEqual(json.loads(before)["id"]["time"], 0)

    def test_diagnosis_without_state_creates_nothing(self):
        self.check(0, 0, "--diagnose")
        self.assertFalse(self.state.parent.exists())

    def test_quiet_container_is_idle(self):
        self.check(0, 0)
        self.assertFalse(self.check(15, 1_000_000))


if __name__ == "__main__":
    unittest.main(verbosity=2)
