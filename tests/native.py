#!/usr/bin/env python3
import atexit
import os
from pathlib import Path
import plistlib
import signal
import socket
import struct
import subprocess
import tempfile
import time

SOURCE = Path(__file__).resolve().parents[1]
CANARY = b"CREDENTIAL-CANARY-8947"
NAME = "Test iPhone"
CHILDREN = []


def cleanup():
    for process in CHILDREN:
        if process.poll() is None:
            process.kill()
        process.wait(timeout=3)


atexit.register(cleanup)


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def wait_for(predicate, message, seconds=3):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError(message)


with tempfile.TemporaryDirectory(prefix="aa-ipc-", dir="/private/tmp") as temporary:
    root = Path(temporary)
    lease = root / "leases"
    lease.mkdir(mode=0o700)
    marker = root / "console"
    marker.touch()
    app = root / "fake-app"
    client = root / "fake-client"
    strict_app = root / "strict-app"
    strict_client = root / "strict-client"
    common = ["/usr/bin/xcrun", "clang", "-DAA_TESTING", "-Wall", "-Wextra", "-Werror",
              "-framework", "CoreFoundation", "-framework", "SystemConfiguration"]
    for output, relaxed in [(app, True), (strict_app, False)]:
        subprocess.run(common + (["-DAA_TESTING_ALLOW_USER_CLIENT"] if relaxed else []) + [
            "-fobjc-arc", "-framework", "Foundation", str(SOURCE / "native/HotspotApp.m"),
            str(SOURCE / "native/HotspotIPC.c"), str(SOURCE / "tests/FakeHotspotBackend.m"),
            str(SOURCE / "native/LocationAuthorization.m"), str(SOURCE / "tests/FakeLocationManager.m"), "-o", str(output)], check=True)
    for output, relaxed in [(client, True), (strict_client, False)]:
        subprocess.run(common + (["-DAA_TESTING_ALLOW_USER_CLIENT"] if relaxed else []) + [
            str(SOURCE / "native/agent-awake-hotspot.c"), str(SOURCE / "native/HotspotIPC.c"),
            "-o", str(output)], check=True)
    for binary in [app, strict_app]:
        linked = subprocess.check_output(["/usr/bin/otool", "-L", str(binary)])
        require(all(name not in linked for name in [b"Sharing.framework", b"CoreWLAN.framework", b"CoreLocation.framework", b"AppKit.framework"]),
                "test app must not link real user frameworks")
    production = root / "production"
    production.mkdir()
    subprocess.run([str(SOURCE / "build-hotspot.sh"), str(production / "agent-awake-hotspot")], check=True)
    info = plistlib.loads((production / "Agent Awake Hotspot.app/Contents/Info.plist").read_bytes())
    job = plistlib.loads((SOURCE / "local.agent-awake-hotspot.plist").read_bytes())
    require(info["CFBundleIdentifier"] == "local.agent-awake.hotspot" and
            job["AssociatedBundleIdentifiers"] == [info["CFBundleIdentifier"]] and
            job["ProgramArguments"] == ["/Applications/Agent Awake Hotspot.app/Contents/MacOS/AgentAwakeHotspot",
                                        "--serve", "/Users/Shared/agent-awake/leases"] and
            job["KeepAlive"] is True and job["ThrottleInterval"] == 5,
            "bundle identity or direct LaunchAgent contract changed")
    signature = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=2", str(production / "Agent Awake Hotspot.app")],
                               capture_output=True, check=True)
    require(b"Identifier=local.agent-awake.hotspot\n" in signature.stderr, "signature identity changed")
    linked = subprocess.check_output(["/usr/bin/otool", "-L", str(production / "agent-awake-hotspot")])
    require(all(name not in linked for name in [b"/Foundation.framework", b"/AppKit.framework", b"/CoreLocation.framework", b"/CoreWLAN.framework"]),
            "root client must not link user frameworks")
    for binary in [production / "agent-awake-hotspot", production / "Agent Awake Hotspot.app/Contents/MacOS/AgentAwakeHotspot"]:
        strings = subprocess.check_output(["/usr/bin/strings", str(binary)])
        require(b"AA_TEST_" not in strings and CANARY not in strings, "production contains test identity controls or credentials")
    print("PASS production client and signed app build; fake app has no live user frameworks", flush=True)

    serial = 0

    def start_server(scenario="success", authorization="allowed", binary=app, lease_path=lease):
        global serial
        serial += 1
        trace = root / f"trace-{serial}"
        environment = dict(os.environ, AA_TEST_SCENARIO=scenario, AA_TEST_AUTHORIZATION=authorization,
                           AA_TEST_CONSOLE_MARKER=str(marker))
        path = lease_path / ".hotspot.sock"
        previous = path.stat().st_ino if path.exists() else None
        with trace.open("wb") as error:
            process = subprocess.Popen([str(binary), "--serve", str(lease_path)],
                                       stdout=subprocess.PIPE, stderr=error, env=environment)
        CHILDREN.append(process)
        wait_for(lambda: (path.exists() and path.stat().st_ino != previous) or process.poll() is not None, "listener not created")
        require(process.poll() is None, f"server failed at startup: {trace.read_bytes()!r}")
        return process, trace

    def start_client(action="connect", timeout=5, lease_path=lease, binary=client):
        environment = dict(os.environ, AA_TEST_CONSOLE_MARKER=str(marker))
        process = subprocess.Popen([str(binary), action, NAME, str(lease_path), str(timeout)],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=environment)
        CHILDREN.append(process)
        return process

    def finish_server(server, trace):
        server.wait(timeout=3)
        output = server.stdout.read()
        error = trace.read_bytes()
        require(not output and CANARY not in error, f"app output contains data: {output!r} {error!r}")
        require(b"authorization request\n" not in error, "automatic service requested authorization")
        return error

    def actions(trace):
        return [line.removeprefix(b"action ").decode() for line in trace.splitlines() if line.startswith(b"action ")]

    def completed(scenario, outcome, code, expected, action="connect", timeout=5, authorization="allowed"):
        server, trace = start_server(scenario, authorization)
        process = start_client(action, timeout)
        output, error = process.communicate(timeout=timeout + 2)
        observed = finish_server(server, trace)
        valid_output = output == outcome.encode() + b"\n" or (code == 15 and output == b"")
        require(process.returncode == code and valid_output,
                f"{scenario}: expected {outcome}/{code}, got {output!r}/{process.returncode}, {error!r}, {observed!r}")
        require(actions(observed) == expected, f"{scenario}: unexpected effects {observed!r}")
        require(CANARY not in output + error, f"{scenario}: secret escaped client")
        if expected:
            require(observed.index(b"authorization callback") < observed.index(b"action discovery"), "discovery preceded authorization callback")

    completed("success", "request_finished", 0, ["discovery", "activate", "scan", "associate"])
    completed("success", "request_finished", 0, ["discovery"], action="check")
    print("PASS actual IPC executes once; check never activates; authorization callback precedes discovery", flush=True)
    for scenario, outcome, code in [("missing", "target_missing", 10), ("duplicate", "ambiguous_target", 11),
                                     ("updated_duplicate", "ambiguous_target", 11), ("malformed", "unsupported", 13),
                                     ("unsupported", "unsupported", 13)]:
        completed(scenario, outcome, code, ["discovery"])
    for scenario in ["empty_name", "empty_password", "bad_channel", "channel_fraction", "activation_error"]:
        completed(scenario, "failed", 14, ["discovery", "activate"])
    for scenario in ["scan_nil", "scan_empty", "scan_error", "scan_partial_error", "scan_multiple", "scan_open"]:
        completed(scenario, "failed", 14, ["discovery", "activate", "scan"])
    completed("associate_error", "failed", 14, ["discovery", "activate", "scan", "associate"])
    for scenario in ["double_callback", "late_discovery"]:
        completed(scenario, "request_finished", 0, ["discovery", "activate", "scan", "associate"])
    print("PASS retained discovery, activation, scan, association, duplicate and late callback safeguards", flush=True)
    completed("success", "session_unavailable", 12, [], authorization="denied")
    completed("success", "session_unavailable", 12, [], authorization="missing_callback")
    completed("success", "session_unavailable", 12, [], authorization="zero_only")
    completed("success", "timed_out", 15, [], timeout=1, authorization="blocked")
    for scenario, expected in [("discovery_block", ["discovery"]), ("activation_block", ["discovery", "activate"]),
                              ("scan_block", ["discovery", "activate", "scan"]),
                              ("associate_block", ["discovery", "activate", "scan", "associate"])]:
        completed(scenario, "timed_out", 15, expected, timeout=1)
    print("PASS independent deadline exits blocked authorization and every blocked backend API", flush=True)

    def await_action(server, trace, wanted):
        wait_for(lambda: f"action {wanted}\n".encode() in trace.read_bytes() or server.poll() is not None,
                 f"did not reach {wanted}")
        require(server.poll() is None, f"app exited before cancellation at {wanted}: {trace.read_bytes()!r}")

    for scenario, gate in [("success", "discovery"), ("activation_wait", "activate"), ("cancel_after_scan", "scan_wait"),
                            ("discovery_block", "discovery"), ("activation_block", "activate"),
                            ("scan_block", "scan"), ("associate_block", "associate")]:
        server, trace = start_server(scenario)
        process = start_client()
        await_action(server, trace, gate)
        command = subprocess.check_output(["/bin/ps", "-p", str(server.pid), "-o", "command="])
        require(CANARY not in command, "credential escaped argv")
        process.kill()
        process.communicate(timeout=2)
        observed = finish_server(server, trace)
        require(server.returncode == 16, f"{scenario}: app survived client death")
        if scenario in ["success", "activation_wait", "activation_block", "cancel_after_scan"]:
            require(b"action associate\n" not in observed, f"{scenario}: associated after cancellation")
    print("PASS socket EOF cancels between-stage and blocked app processes after client SIGKILL", flush=True)

    server, trace = start_server("activation_wait")
    caller_trace = root / "caller.trace"
    with caller_trace.open("wb") as error:
        caller = subprocess.Popen(["/bin/bash", "-c", '"$@" & child=$!; printf "%s\\n" "$child" >&2; wait "$child"',
                                   "caller", str(client), "connect", NAME, str(lease), "5"],
                                  stdout=subprocess.PIPE, stderr=error)
    CHILDREN.append(caller)
    await_action(server, trace, "activate")
    caller.kill()
    output, _ = caller.communicate(timeout=3)
    observed = finish_server(server, trace)
    require(output in [b"cancelled\n", b""] and b"action associate\n" not in observed, "caller death failed to cancel client and app")
    print("PASS original caller SIGKILL closes the only client socket and cancels the app", flush=True)

    for mutation in ["lease_replaced", "lease_mode", "console"]:
        server, trace = start_server("cancel_after_scan")
        process = start_client()
        await_action(server, trace, "scan_wait")
        if mutation == "lease_replaced":
            old = root / "old-leases"
            lease.rename(old)
            lease.mkdir(mode=0o700)
        elif mutation == "lease_mode":
            lease.chmod(0o755)
        else:
            marker.unlink()
        output, error = process.communicate(timeout=3)
        observed = finish_server(server, trace)
        require(process.returncode == 12 and b"action associate\n" not in observed, f"{mutation}: identity change allowed association")
        require(CANARY not in output + error, "secret escaped after identity change")
        if mutation == "lease_replaced":
            lease.rmdir()
            old.rename(lease)
        elif mutation == "lease_mode":
            lease.chmod(0o700)
        else:
            marker.touch()
    print("PASS held lease identity, private permissions, and console session changes suppress next effect", flush=True)

    def frame(name=NAME.encode(), mode=2, uid=None, inode=None, deadline=None):
        info = lease.stat()
        return struct.pack("!4sBBHIQQQI", b"AAH1", 1, mode, len(name), os.getuid() if uid is None else uid,
                           info.st_dev, info.st_ino if inode is None else inode,
                           time.clock_gettime_ns(time.CLOCK_MONOTONIC) + 5_000_000_000 if deadline is None else deadline, 0) + name

    def raw_case(data, outcome=None, shutdown=False, expected_code=None):
        server, trace = start_server()
        connection = socket.socket(socket.AF_UNIX)
        connection.connect(str(lease / ".hotspot.sock"))
        if data:
            connection.sendall(data)
        if shutdown:
            connection.shutdown(socket.SHUT_WR)
        connection.settimeout(3)
        received = b""
        try:
            while True:
                part = connection.recv(1024)
                if not part:
                    break
                received += part
        except ConnectionResetError:
            pass
        connection.close()
        observed = finish_server(server, trace)
        require(not actions(observed), f"invalid input triggered backend: {observed!r}")
        if outcome is not None:
            require(received == struct.pack("!4sBBH", b"AAR1", 1, 0, outcome), f"bad result {received!r}")
        if expected_code is not None:
            require(server.returncode == expected_code, f"wrong app exit {server.returncode}")

    for data in [b"bad", frame()[:39], frame()[:-1]]:
        raw_case(data, outcome=17, shutdown=True, expected_code=17)
    for data in [b"FAIL" + frame()[4:], frame(mode=3), frame(name=b"bad\xff"), frame(name=b"a\0b"),
                 frame(name=b"a\nb"), frame(name=b"x" * 256), frame(deadline=time.clock_gettime_ns(time.CLOCK_MONOTONIC) - 1),
                 frame(deadline=time.clock_gettime_ns(time.CLOCK_MONOTONIC) + 21_000_000_000)]:
        raw_case(data, outcome=17, expected_code=17)
    raw_case(frame(uid=os.getuid() + 1), outcome=12, expected_code=12)
    raw_case(frame(inode=lease.stat().st_ino + 1), outcome=12, expected_code=12)
    raw_case(frame() + b"extra", outcome=16, expected_code=16)
    raw_case(frame(), shutdown=True, expected_code=16)
    print("PASS malformed, truncated, oversized, stale, invalid UTF-8, extra-input and pre-start EOF frames fail closed", flush=True)

    server, trace = start_server(binary=strict_app)
    connection = socket.socket(socket.AF_UNIX)
    connection.connect(str(lease / ".hotspot.sock"))
    connection.settimeout(1)
    try:
        received = connection.recv(1)
    except ConnectionResetError:
        received = b""
    require(received == b"" and server.poll() is None and not actions(trace.read_bytes()), "production peer rule accepted a non-root caller")
    connection.close()
    process = start_client(binary=strict_client)
    output, error = process.communicate(timeout=1)
    require(process.returncode == 12 and output == b"session_unavailable\n", "production client accepted non-root invocation")
    server.terminate()
    finish_server(server, trace)
    print("PASS unrelaxed production peer and client rules reject this non-root caller", flush=True)

    for bad in ["regular", "symlink", "public_socket", "lock_symlink", "lock_public"]:
        socket_path = lease / ".hotspot.sock"
        lock_path = lease / ".hotspot.lock"
        if socket_path.exists():
            socket_path.unlink()
        if lock_path.exists():
            lock_path.unlink()
        held = None
        if bad == "regular":
            socket_path.write_text("keep")
            socket_path.chmod(0o600)
        elif bad == "symlink":
            socket_path.symlink_to(marker)
        elif bad == "public_socket":
            held = socket.socket(socket.AF_UNIX)
            held.bind(str(socket_path))
            socket_path.chmod(0o777)
        elif bad == "lock_symlink":
            lock_path.symlink_to(marker)
        else:
            lock_path.write_text("keep")
            lock_path.chmod(0o644)
        environment = dict(os.environ, AA_TEST_CONSOLE_MARKER=str(marker))
        process = subprocess.run([str(app), "--serve", str(lease)], capture_output=True, env=environment, timeout=2)
        require(process.returncode == 12 and b"action " not in process.stderr, f"unsafe {bad} was replaced")
        if bad in ["regular", "symlink", "public_socket"]:
            rejected = start_client()
            output, error = rejected.communicate(timeout=1)
            require(rejected.returncode == 12 and output == b"session_unavailable\n", f"client accepted unsafe {bad}")
        require(socket_path.exists() if bad in ["regular", "public_socket"] else True, "unsafe socket disappeared")
        if held:
            held.close()
        for path in [socket_path, lock_path]:
            if path.exists() or path.is_symlink():
                path.unlink()
    print("PASS stale socket and singleton lock reject unexpected types, permissions and symlinks", flush=True)

    server, trace = start_server("activation_wait")
    original_inode = (lease / ".hotspot.sock").stat().st_ino
    contender = subprocess.run([str(app), "--serve", str(lease)], capture_output=True, timeout=2)
    require(contender.returncode == 12 and (lease / ".hotspot.sock").stat().st_ino == original_inode,
            "second idle instance replaced active listener")
    process = start_client()
    await_action(server, trace, "activate")
    require(not (lease / ".hotspot.sock").exists(), "admitted request left a queueable listener")
    second = start_client()
    output, error = second.communicate(timeout=1)
    require(second.returncode == 12 and output == b"session_unavailable\n",
            "concurrent client waited for a later process instead of failing")
    contender = subprocess.run([str(app), "--serve", str(lease)], capture_output=True, timeout=2)
    require(contender.returncode == 12, "second instance acquired lock during active request")
    process.terminate()
    process.communicate(timeout=2)
    finish_server(server, trace)
    server, trace = start_server()
    server.kill()
    finish_server(server, trace)
    completed("success", "request_finished", 0, ["discovery"], action="check")
    print("PASS singleton lock spans admission; stale listener recovers in a fresh process after SIGKILL", flush=True)

    def invalid_result(frame, close=True):
        path = lease / ".hotspot.sock"
        if path.exists():
            path.unlink()
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(str(path))
        path.chmod(0o600)
        listener.listen(1)
        process = start_client(timeout=1)
        connection, _ = listener.accept()
        connection.settimeout(2)
        request = b""
        while len(request) < 40 + len(NAME.encode()):
            request += connection.recv(512)
        require(request[:4] == b"AAH1" and CANARY not in request, "client sent unexpected request")
        connection.sendall(frame)
        if close:
            connection.close()
        output, error = process.communicate(timeout=2)
        require(process.returncode != 0 and output != b"request_finished\n" and CANARY not in output + error,
                "client accepted an incomplete, extra, invalid, or unterminated result")
        connection.close()
        listener.close()
        path.unlink()

    for result in [b"", b"AAR1", b"BAD!\x01\0\0\0", struct.pack("!4sBBH", b"AAR1", 1, 0, 99),
                   struct.pack("!4sBBH", b"AAR1", 1, 0, 0) + b"extra"]:
        invalid_result(result)
    invalid_result(struct.pack("!4sBBH", b"AAR1", 1, 0, 0), close=False)
    print("PASS actual client rejects truncated, malformed, extra and unterminated result frames", flush=True)

    for bad in [root / "missing", root / "lease-symlink"]:
        if bad.name == "lease-symlink":
            bad.symlink_to(lease, target_is_directory=True)
        process = start_client(lease_path=bad)
        output, _ = process.communicate(timeout=2)
        require(process.returncode == 12 and output == b"session_unavailable\n", "invalid lease accepted")
    lease.chmod(0o755)
    process = start_client()
    output, _ = process.communicate(timeout=2)
    require(process.returncode == 12, "public lease accepted")
    lease.chmod(0o700)
    process = subprocess.run([str(app)], capture_output=True, timeout=2)
    require(process.returncode == 0 and process.stderr.count(b"authorization request\n") == 1 and not actions(process.stderr),
            "no-argument launch touched backend or repeated permission request")
    print("PASS lease path safeguards and explicit permission-only app launch", flush=True)
    print("NOT RUN actual root transport, mismatched live peer UID, installed TCC/LaunchAgent association, or live hotspot activation/association", flush=True)
