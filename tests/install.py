#!/usr/bin/env python3
"""Run installer scripts with temporary paths and fake system commands."""

import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


SOURCE = Path(__file__).resolve().parents[1]
DAEMON = "system/local.agent-awake"
HOTSPOT = "gui/501/local.agent-awake-hotspot"
BINARIES = ("agent-awake", "agent-awake-daemon", "agent-awake-network", "agent-awake-hotspot")


def fake_command():
    command = Path(sys.argv[0]).name
    arguments = sys.argv[1:]
    root = Path(os.environ["INSTALL_TEST_ROOT"])
    home = root / "home/tester"
    user = os.environ.get("INSTALL_TEST_AS_USER") == "1"
    state_file = root / "state.json"
    state = json.loads(state_file.read_text())

    def save():
        state_file.write_text(json.dumps(state))

    if command == "id":
        assert arguments[0] == "-u"
        print(501 if user or len(arguments) == 2 else 0)
    elif command == "dscl":
        print(f"NFSHomeDirectory: {home}")
    elif command == "stat":
        assert arguments[0] == "-f"
        path = Path(arguments[2])
        mode = format(path.stat().st_mode & 0o7777, "o")
        owner = 501 if path.is_relative_to(home) else 0
        print(arguments[1].replace("%u", str(owner)).replace("%Lp", mode))
    elif command == "sudo":
        assert arguments[:3] == ["-H", "-u", "tester"]
        state["events"].append(["sudo-user", *arguments[3:]])
        save()
        environment = dict(os.environ, HOME=str(home), INSTALL_TEST_AS_USER="1")
        return subprocess.call(arguments[3:], env=environment)
    elif command == "launchctl":
        action = arguments[0]
        if action == "asuser":
            assert arguments[1] == "501" and not user
            return subprocess.call(arguments[2:])
        if action == "print":
            return 0 if arguments[1] in state["jobs"] else 1
        if action == "bootout":
            job = arguments[1]
            assert user == job.startswith("gui/")
            state["events"].append([action, job])
            state["jobs"].pop(job, None)
        elif action == "bootstrap":
            with open(arguments[2], "rb") as stream:
                plist = plistlib.load(stream)
            job = f"{arguments[1]}/{plist['Label']}"
            assert user == job.startswith("gui/")
            state["events"].append([action, job])
            if state.get("fail_bootstrap") == job:
                state.pop("fail_bootstrap")
                save()
                return 5
            executable = root / ("Applications/Agent Awake Hotspot.app/Contents/MacOS/AgentAwakeHotspot" if user else "usr/local/bin/agent-awake-daemon")
            state["jobs"][job] = {"plist": arguments[2], "binary": executable.read_text()}
        elif action == "enable":
            assert not user
            state["events"].append([action, arguments[1]])
        else:
            raise AssertionError(arguments)
        save()
    elif command == "plutil":
        assert arguments.pop(0) == "-lint"
        for argument in arguments:
            with open(argument, "rb") as stream:
                plistlib.load(stream)
    elif command == "install":
        directory = False
        mode = None
        while arguments and arguments[0].startswith("-"):
            option = arguments.pop(0)
            if option == "-d":
                directory = True
            elif option in ("-m", "-o", "-g"):
                value = arguments.pop(0)
                if option == "-m":
                    mode = int(value, 8)
            else:
                raise AssertionError(option)
        if directory:
            for argument in arguments:
                Path(argument).mkdir(parents=True, exist_ok=True)
                if mode is not None:
                    os.chmod(argument, mode)
        else:
            assert len(arguments) == 2
            if state.get("fail_install") == Path(arguments[1]).name:
                state.pop("fail_install")
                save()
                return 17
            shutil.copyfile(*arguments)
            if mode is not None:
                os.chmod(arguments[1], mode)
    elif command == "chown":
        pass
    elif command == "ditto":
        shutil.copytree(*arguments, dirs_exist_ok=True)
    elif command == "build-hotspot.sh":
        output = Path(arguments[0])
        output.write_text("new helper\n")
        executable = output.parent / "Agent Awake Hotspot.app/Contents/MacOS/AgentAwakeHotspot"
        executable.parent.mkdir(parents=True)
        executable.write_text("new app\n")
        executable.chmod(0o755)
    else:
        raise AssertionError(command)
    return 0


class Installation:
    def __init__(self, root, baseline=None, previous=True):
        self.root = root
        self.home = root / "home/tester"
        self.source = root / "source"
        self.commands = root / "commands"
        self.app = root / "Applications/Agent Awake Hotspot.app"
        self.user_plist = self.home / "Library/LaunchAgents/local.agent-awake-hotspot.plist"
        self.daemon_plist = root / "Library/LaunchDaemons/local.agent-awake.plist"
        self.config = root / "usr/local/etc/agent-awake.conf"
        self.files = [root / "usr/local/bin" / name for name in BINARIES]
        self.files += [self.daemon_plist, self.user_plist, self.config, Path(f"{self.config}.new")]
        self.files += [self.app / "Contents/MacOS/AgentAwakeHotspot"]
        for directory in (
            "source", "commands", "tmp", "usr/local/bin", "usr/local/etc", "var/log",
            "Library/LaunchDaemons", "Applications", "Users/Shared/agent-awake/leases",
            "home/tester/Library/LaunchAgents",
        ):
            (root / directory).mkdir(parents=True, exist_ok=True)
        shutil.copytree(SOURCE, self.source, dirs_exist_ok=True)
        for name in ("install.sh", "manage-hotspot-agent.sh"):
            script = self.source / name
            text = script.read_text()
            if baseline:
                text = subprocess.check_output(
                    ["git", "show", f"{baseline}:agent-awake/{name}"], cwd=SOURCE, text=True
                )
            for command in ("sudo", "plutil", "ditto"):
                text = text.replace(f"/usr/bin/{command}", str(self.commands / command))
            text = text.replace("/bin/launchctl", str(self.commands / "launchctl"))
            for prefix in ("/usr/local", "/Users/Shared", "/Applications", "/Library/LaunchDaemons", "/var/log"):
                text = text.replace(prefix, f"{root}{prefix}")
            text = text.replace(" in /usr ", f" in {root}/usr ")
            script.write_text(text)
        driver = self.commands / "driver.py"
        shutil.copyfile(__file__, driver)
        driver.chmod(0o755)
        for command in ("id", "dscl", "stat", "sudo", "launchctl", "plutil", "install", "chown", "ditto"):
            (self.commands / command).symlink_to(driver)
        build = self.source / "build-hotspot.sh"
        build.unlink()
        build.symlink_to(driver)
        self.environment = dict(
            os.environ, PATH=f"{self.commands}:{os.environ['PATH']}",
            HOME=str(self.home), SUDO_USER="tester", TMPDIR=str(root / "tmp"),
            INSTALL_TEST_ROOT=str(root), INSTALL_TEST_FAKE="1", INSTALL_TEST_AS_USER="0",
        )
        self.state = {"jobs": {}, "events": []}
        if previous:
            for file in self.files:
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(f"old {file.name}\n")
            self.config.write_text("HOTSPOT_ENABLED=0\nCUSTOM_VALUE=preserved\n")
            for file in [root / "usr/local/bin" / name for name in BINARIES] + [self.files[-1]]:
                file.chmod(0o755)
            for path, label in ((self.daemon_plist, DAEMON.split("/", 1)[1]), (self.user_plist, HOTSPOT.split("/", 2)[2])):
                path.write_bytes(plistlib.dumps({"Label": label, "Version": "old"}))
            self.state["jobs"] = {
                DAEMON: {"plist": str(self.daemon_plist), "binary": "old agent-awake-daemon\n"},
                HOTSPOT: {"plist": str(self.user_plist), "binary": "old AgentAwakeHotspot\n"},
            }
        self.save()
        self.before = self.snapshot()

    def save(self):
        (self.root / "state.json").write_text(json.dumps(self.state))

    def snapshot(self):
        return {str(file): (file.read_bytes(), file.stat().st_mode & 0o7777) if file.exists() else None for file in self.files}

    def run(self, hotspot=True):
        arguments = ["/bin/bash", str(self.source / "install.sh")]
        if hotspot:
            arguments.append("--with-hotspot")
        result = subprocess.run(arguments, env=self.environment, capture_output=True, text=True)
        self.state = json.loads((self.root / "state.json").read_text())
        (self.root / "output.log").write_text(result.stdout + result.stderr)
        return result

    def assert_restored(self):
        assert self.snapshot() == self.before, "Previously installed files changed"
        assert set(self.state["jobs"]) == {DAEMON, HOTSPOT}, self.state
        assert self.state["jobs"][DAEMON]["binary"] == "old agent-awake-daemon\n"
        assert self.state["jobs"][HOTSPOT]["binary"] == "old AgentAwakeHotspot\n"

    def assert_clean(self):
        assert not list((self.root / "tmp").glob("agent-awake-build.*"))
        assert not list((self.root / "Applications").glob(".agent-awake-hotspot.*"))
        assert not list((self.home / "Library/LaunchAgents").glob(".agent-awake-hotspot.*"))

    def assert_installed(self):
        assert set(self.state["jobs"]) == {DAEMON, HOTSPOT}
        for name in BINARIES:
            expected = b"new helper\n" if name == "agent-awake-hotspot" else self.source.joinpath(name).read_bytes()
            assert self.root.joinpath("usr/local/bin", name).read_bytes() == expected
        assert self.state["jobs"][DAEMON]["binary"] == self.source.joinpath("agent-awake-daemon").read_text()
        assert self.state["jobs"][HOTSPOT]["binary"] == "new app\n"
        assert self.daemon_plist.read_bytes() == self.source.joinpath("local.agent-awake.plist").read_bytes()
        assert self.user_plist.read_bytes() == self.source.joinpath("local.agent-awake-hotspot.plist").read_bytes()


def run_case(output, name, baseline, previous=True):
    root = output / name
    root.mkdir()
    return Installation(root, baseline, previous)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", help="Reproduce the two known failures at this Git ref")
    parser.add_argument("--output", type=Path, help="Keep temporary files and logs in this new directory")
    options = parser.parse_args()
    output = (options.output or Path(tempfile.mkdtemp(prefix="agent-awake-install-tests."))).resolve()
    if options.output:
        output.mkdir(parents=True, exist_ok=False)
    print(f"Evidence directory: {output}")

    fixture = run_case(output, "user-preflight-rejection", options.baseline)
    directory = fixture.user_plist.parent
    target = fixture.home / "existing-agents"
    directory.rename(target)
    directory.symlink_to(target)
    result = fixture.run()
    assert result.returncode != 0
    if options.baseline:
        assert not fixture.state["jobs"], fixture.state
        assert fixture.snapshot() != fixture.before
        print("REPRODUCED: user preflight rejection stops both old jobs and replaces files")
    else:
        fixture.assert_restored()
        assert not [event for event in fixture.state["events"] if event[0] in ("bootstrap", "bootout")]
        print("PASS: user preflight rejection preserves files and running jobs")

    fixture = run_case(output, "app-bootstrap-failure", options.baseline)
    fixture.state["fail_bootstrap"] = HOTSPOT
    fixture.save()
    result = fixture.run()
    assert result.returncode != 0
    if options.baseline:
        assert not fixture.state["jobs"], fixture.state
        assert fixture.snapshot() != fixture.before
        print("REPRODUCED: app bootstrap failure loses the old app and leaves the daemon stopped")
        return
    fixture.assert_restored()
    fixture.assert_clean()
    print("PASS: app bootstrap failure restores files and both old jobs")

    fixture = run_case(output, "daemon-bootstrap-failure", None)
    fixture.state["fail_bootstrap"] = DAEMON
    fixture.save()
    assert fixture.run().returncode != 0
    fixture.assert_restored()
    fixture.assert_clean()
    print("PASS: daemon bootstrap failure restores files and both old jobs")

    fixture = run_case(output, "binary-install-failure", None)
    fixture.state["fail_install"] = "agent-awake-daemon"
    fixture.save()
    assert fixture.run().returncode != 0
    fixture.assert_restored()
    fixture.assert_clean()
    print("PASS: partial binary replacement restores files and both old jobs")

    fixture = run_case(output, "upgrade-success", None)
    assert fixture.run().returncode == 0
    fixture.assert_installed()
    assert fixture.app.joinpath("Contents/MacOS/AgentAwakeHotspot").read_text() == "new app\n"
    assert fixture.config.read_bytes() == fixture.before[str(fixture.config)][0]
    assert Path(f"{fixture.config}.new").read_bytes() == fixture.source.joinpath("agent-awake.conf").read_bytes()
    with fixture.user_plist.open("rb") as stream:
        assert "Version" not in plistlib.load(stream)
    fixture.assert_clean()
    print("PASS: successful upgrade starts both jobs and preserves the configuration")

    fixture = run_case(output, "first-install-success", None, previous=False)
    assert fixture.run().returncode == 0
    fixture.assert_installed()
    assert fixture.config.read_bytes() == fixture.source.joinpath("agent-awake.conf").read_bytes()
    assert "HOTSPOT_ENABLED=0" in fixture.config.read_text()
    fixture.assert_clean()
    print("PASS: first installation starts both jobs with hotspot policy disabled")

    fixture = run_case(output, "first-install-failure", None, previous=False)
    fixture.state["fail_bootstrap"] = HOTSPOT
    fixture.save()
    assert fixture.run().returncode != 0
    assert fixture.snapshot() == fixture.before
    assert not fixture.state["jobs"]
    fixture.assert_clean()
    print("PASS: failed first installation removes new files and leaves no job loaded")

    fixture = run_case(output, "without-hotspot-failure", None)
    fixture.state["fail_bootstrap"] = DAEMON
    fixture.save()
    assert fixture.run(hotspot=False).returncode != 0
    fixture.assert_restored()
    fixture.assert_clean()
    print("PASS: default installation rollback preserves the existing user app")


if __name__ == "__main__":
    try:
        sys.exit(fake_command() if os.environ.get("INSTALL_TEST_FAKE") else main())
    except (AssertionError, OSError, ValueError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        raise
