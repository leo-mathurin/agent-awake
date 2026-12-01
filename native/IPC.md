# Hotspot IPC contract

The root policy calls `agent-awake-hotspot connect NAME LEASEDIR TIMEOUT`.
`check` uses the same arguments and performs discovery only. `TIMEOUT` is an
integer from 1 to 20 seconds. The CLI contains no app, Location, Wi-Fi, or Sharing
framework code. It never starts another executable.

The installed LaunchAgent runs the app executable directly with
`--serve /Users/Shared/agent-awake/leases`. Its associated bundle identifier is
`local.agent-awake.hotspot`. An idle process only owns a listener and a lock.
It creates no AppKit, CoreLocation, CoreWLAN, or Sharing objects until admission.
An app launch without arguments requests Location permission, then exits.
It does not start discovery, request coordinates, scan, or associate.

## Wire format

All integers use unsigned big-endian encoding. The request has a 40-byte header
followed by exactly the declared number of UTF-8 bytes. A name has 1 to 255 bytes,
no NUL bytes, no ASCII control characters, and no DEL character.

| Offset | Bytes | Value |
|---|---|---|
| 0 | 4 | ASCII `AAH1` |
| 4 | 1 | Version `1` |
| 5 | 1 | Mode `1` for check or `2` for connect |
| 6 | 2 | Name length |
| 8 | 4 | Lease owner UID |
| 12 | 8 | Lease directory device |
| 20 | 8 | Lease directory inode |
| 28 | 8 | Absolute `CLOCK_MONOTONIC` deadline in nanoseconds |
| 36 | 4 | Zero, reserved |

The result has exactly 8 bytes. Bytes 0 to 3 are ASCII `AAR1`. Byte 4 is `1`.
Byte 5 is zero. Bytes 6 and 7 contain one outcome code in big-endian encoding.
The server attempts one nonblocking send, then exits. The client requires a full
valid frame followed by EOF. EOF without that frame is failure. A result never
contains a name, SSID, BSSID, password, object description, or error text.

| Code | CLI output |
|---|---|
| 0 | `request_finished` |
| 10 | `target_missing` |
| 11 | `ambiguous_target` |
| 12 | `session_unavailable` |
| 13 | `unsupported` |
| 14 | `failed` |
| 15 | `timed_out` |
| 16 | `cancelled` |
| 17 | `invalid_request` |

The CLI exit code is the outcome code. A killed process or an independent
client watchdog exit can produce no output.
The CLI treats an incomplete, extra, or invalid result as failure.

## Identity and process lifetime

Both peers open every lease path component without following symbolic links.
They retain the final directory descriptor and pin its owner, device, and inode.
They bind or connect relative to that held directory, so a path replacement
cannot redirect the socket operation.
The owner must be the non-root console user. Group and other users must have no
access to the lease directory. Both peers recheck the held directory, its path,
permissions, and console owner before admission and at operation boundaries.
The app rejects root and mixed real and effective credentials before it creates
user framework state.

The app locks `.hotspot.lock` with a nonblocking exclusive `flock`. The lock file
must be a private regular file with one link and the lease owner. The app holds
that descriptor until process exit. It acquires the lock before it inspects a
stale `.hotspot.sock`. It removes only a private socket owned by the lease owner.
A symbolic link, regular file, or public socket makes startup fail.
The client checks the socket owner and permissions, then checks the connected
peer UID. The app accepts only UID 0. Neither peer accepts an executable path,
command, environment, or credentials through this protocol.

One valid request owns one app process. Admission closes and removes the listener
before authorization or any backend action. The process never resets its
operation state for another request. `KeepAlive` starts a fresh idle process
after exit, with a five-second launchd throttle. A second process cannot replace
the listener while the first holds its lock. No second request enters an active
operation. The CLI makes one connection attempt. An absent listener fails
immediately, including during the launchd restart interval. It does not wait to
submit a second operation after the current process exits.

The client creates its deadline before it opens the lease or connects. One
independent native thread checks that deadline and the original caller PID.
Signals exit the client, which closes its only socket reference. The I/O loops
also check the caller and deadline. Neither peer increases the request deadline.
A server handshake has an additional two-second upper limit, capped by the
request deadline as soon as the header is valid.

After admission, an independent app thread watches socket EOF, extra input, and
the absolute deadline. That thread calls `_exit` without a backend lock or a
framework callback. It therefore cancels a process blocked in a framework API.
Operation boundaries also recheck cancellation and lease identity. An OS request
already accepted just after a boundary check cannot be withdrawn.

Automatic operation waits for a CoreLocation delegate callback with a determined
authorization status. A callback with status zero remains inconclusive. It fails if no
callback arrives within two seconds or before the request deadline. It never
requests authorization or location coordinates. The initial synchronous status
is not evidence of authorization. Only the explicit permission-only launch can
call `requestWhenInUseAuthorization`.

## Verification limits

`tests/native.py` builds the real client and app code with a fake backend and a
fake `CLLocationManager`. The actual authorization adapter runs in that build. The fake app does not link AppKit, CoreLocation,
CoreWLAN, or Sharing. `AA_TESTING_ALLOW_USER_CLIENT` permits a same-user client
only in a build that also defines `AA_TESTING`. Neither test flag is present in
the production build. The strict fake build verifies that a non-root peer and a
non-root client are rejected. The installed root client completed a request in
the [hotspot field test](../README.md#essai-de-bascule). Rejection of a live
server with a different UID still requires a separate test.

The suite verifies cancellation, deadlines during blocked calls, malformed
frames, lease and console changes, callback guards, and manual fresh-process
restart. A manual restart is not proof of installed launchd restart behavior.
A successful build and an ad-hoc signature do not prove installed TCC ownership,
permission continuity after a new build, LaunchAgent association, actual hotspot
activation, Wi-Fi association, locked-screen use, or closed-lid use.
