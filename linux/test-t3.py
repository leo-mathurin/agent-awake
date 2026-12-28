#!/usr/bin/env python3
"""Check T3 activity detection against temporary SQLite databases, without poweroff."""

import os
import re
import shutil
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path

DAEMON = Path(os.environ.get("AGENT_AWAKE_DAEMON", Path(__file__).with_name("agent-awake-daemon")))
BUN = shutil.which("bun") or str(Path.home() / ".bun/bin/bun")
FUNCTION = re.search(r"(?ms)^evaluer_t3\(\) \{\n.*?^\}", DAEMON.read_text()).group()
# Run only the production detector function. No daemon loop or poweroff is loaded.
DRIVER = (
    "set -uo pipefail\n"
    + FUNCTION
    + """
evaluer_t3
printf '%s %s %s %s\\n' "$t3_etat" "$t3_agents" "$t3_claude" "$t3_codex"
"""
)


class T3ActivityTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="agent-awake-t3-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        runuser = self.bin / "runuser"
        runuser.write_text('#!/bin/sh\nshift 3\nexec "$@"\n')
        runuser.chmod(0o755)
        self.database = self.root / "statev2.sqlite"
        with sqlite3.connect(self.database) as db:
            db.executescript("""
                CREATE TABLE orchestration_v2_projection_runs (
                    thread_id TEXT, provider_instance_id TEXT, status TEXT,
                    requested_at TEXT, completed_at TEXT
                );
                CREATE TABLE projection_thread_sessions (provider_name TEXT, status TEXT);
                INSERT INTO projection_thread_sessions VALUES ('claudeAgent', 'stopped');
            """)

    def insert(self, status, provider="claudeAgent", thread="child"):
        with sqlite3.connect(self.database) as db:
            db.execute(
                "INSERT INTO orchestration_v2_projection_runs VALUES (?, ?, ?, ?, ?)",
                (thread, provider, status, "2026-11-11T23:45:00Z", None),
            )

    def detect(self, database=None, bun=BUN):
        result = subprocess.run(
            ["bash", "-c", DRIVER],
            check=True,
            text=True,
            capture_output=True,
            timeout=10,
            env={
                **os.environ,
                "T3_STATE_DB": str(database or self.database),
                "PATH": f"{self.bin}:{os.environ['PATH']}",
                "BUN": bun,
                "T3_USER": os.environ.get("USER", "leo"),
            },
        )
        state, total, claude, codex = result.stdout.strip().split()
        return state, int(total), int(claude), int(codex)

    def test_empty_database_is_idle(self):
        self.assertEqual(self.detect(), ("ok", 0, 0, 0))

    def test_active_runs_and_subagents_count_despite_stopped_legacy_sessions(self):
        for status in ("preparing", "queued", "starting", "running", "waiting"):
            with self.subTest(status=status):
                with sqlite3.connect(self.database) as db:
                    db.execute("DELETE FROM orchestration_v2_projection_runs")
                self.insert("completed", thread="parent")
                self.insert(status)
                self.assertEqual(self.detect(), ("ok", 1, 1, 0))

    def test_terminal_runs_and_stale_legacy_sessions_do_not_keep_awake(self):
        for status in ("completed", "failed", "cancelled", "interrupted", "rolled_back"):
            self.insert(status)
        with sqlite3.connect(self.database) as db:
            db.execute("INSERT INTO projection_thread_sessions VALUES ('codex', 'running')")
        self.assertEqual(self.detect(), ("ok", 0, 0, 0))

    def test_all_providers_count(self):
        for provider in ("claudeAgent", "codex", "another-provider"):
            self.insert("running", provider=provider)
        self.assertEqual(self.detect(), ("ok", 3, 1, 1))

    def test_unknown_states_keep_awake(self):
        self.insert("awaiting_external_result")
        self.insert(None, provider="codex")
        self.assertEqual(self.detect(), ("ok", 2, 1, 1))

    def test_missing_database_blocks_shutdown_without_creating_a_file(self):
        missing = self.root / "missing.sqlite"
        self.assertEqual(self.detect(database=missing), ("erreur", 0, 0, 0))
        self.assertFalse(missing.exists())

    def test_legacy_schema_blocks_shutdown(self):
        legacy = self.root / "state.sqlite"
        with sqlite3.connect(legacy) as db:
            db.execute("CREATE TABLE projection_thread_sessions (provider_name TEXT, status TEXT)")
        self.assertEqual(self.detect(database=legacy), ("erreur", 0, 0, 0))

    def test_corrupt_database_blocks_shutdown(self):
        self.database.write_bytes(b"invalid sqlite database")
        self.assertEqual(self.detect(), ("erreur", 0, 0, 0))

    def test_missing_bun_blocks_shutdown(self):
        self.assertEqual(self.detect(bun=str(self.root / "no-bun")), ("erreur", 0, 0, 0))

    def test_invalid_bun_output_blocks_shutdown(self):
        fake = self.root / "fake-bun"
        fake.write_text("#!/bin/sh\nprintf '0 0\\n'\n")
        fake.chmod(0o755)
        self.assertEqual(self.detect(bun=str(fake)), ("erreur", 0, 0, 0))


if __name__ == "__main__":
    unittest.main(verbosity=2)
