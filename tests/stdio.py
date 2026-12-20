"""Exercise the public adapter without an editor (run via tests/run.sh)."""
import contextlib
import json
import os
from pathlib import Path
import select
import subprocess


@contextlib.contextmanager
def daemon(*, expected_failure=False):
    child = subprocess.Popen(
        [f"target/{os.environ.get('TANDEMTYPE_PROFILE', 'debug')}/tandemtype", "json"],
        text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL if expected_failure else None,
    )
    try:
        yield child
    finally:
        if child.poll() is None:
            child.kill()
        child.wait()


def send(child, *event):
    child.stdin.write(json.dumps(event) + "\n")
    child.stdin.flush()


def receive(child, kind):
    assert select.select([child.stdout], [], [], 5)[0], f"timeout waiting for {kind}"
    data = json.loads(child.stdout.readline())
    assert data[0] == kind, data[0]
    return data[1:]


with daemon() as host:
    send(host, "host", 0, "alice", "127.0.0.1:0")
    full, code = receive(host, "invite")
    assert len(full.split("/")[1]) == 22
    assert len(code) == 6 and code.isdigit()
    path = Path(os.environ["XDG_RUNTIME_DIR"]) / f"tandemtype-{code}.invite"
    assert path.stat().st_mode & 0o777 == 0o600
    host.stdin.close()
    assert host.wait(timeout=3) == 0
    assert not path.exists()

with daemon() as host, daemon() as guest:
    send(host, "host", 0, "alice", "127.0.0.1:0")
    invite, code = receive(host, "invite")
    send(guest, "join", 0, "bob", code)
    assert receive(host, "connected") == ["bob"]
    assert receive(guest, "connected") == ["alice"]
    assert not (Path(os.environ["XDG_RUNTIME_DIR"]) / f"tandemtype-{code}.invite").exists()
    send(host, "share", 1, "example", "abc")
    assert receive(guest, "open") == [1, "example", "abc"]
    send(guest, "bytes", 1, 2, 0, "🦀")
    assert receive(host, "patch") == [1, 0, [[[0, 2], [0, 2], "🦀"]]]
    send(host, "applied", 1, 0, True)
    assert receive(guest, "synced") == [1, 1]
    send(guest, "cursor", 1, [0, 6], None, True)
    assert receive(host, "cursor") == [1, 0, [0, 6], None, True]
    send(guest, "cursor", 1, [0, 2], None)
    assert receive(host, "cursor") == [1, 0, [0, 2], None]
    send(host, "leave")
    receive(guest, "left")
    assert host.wait(timeout=3) == guest.wait(timeout=3) == 0

with daemon() as host:
    send(host, "host", 0, "alice", "127.0.0.1:0")
    invite, code = receive(host, "invite")
    # Real TCP detects an abrupt exit. Test FIFOs keep their own write
    # ends open, so only exercise explicit disconnects on that transport.
    abrupt = not os.environ.get("TANDEMTYPE_TEST_PIPE_DIR")
    for turn in range(3):
        with daemon() as guest:
            send(guest, "join", 0, "bob", invite)
            receive(host, "connected")
            receive(guest, "connected")
            send(host, "share", 1, "file", str(turn))
            assert receive(guest, "open") == [1, "file", str(turn)]
            dropped = abrupt and turn == 1
            if dropped:
                guest.kill()
            else:
                send(guest, "leave")
            guest.wait(timeout=3)
            assert receive(host, "disconnected") == [not dropped]
            send(host, "bytes", 1, 0, 0, "stale")
            send(host, "resume")
            previous, invite = invite, receive(host, "invite")[0]
            assert previous.split("/")[0] == invite.split("/")[0]
            assert previous != invite
            if abrupt:
                with daemon(expected_failure=True) as expired:
                    send(expired, "join", 0, "bob", previous)
                    receive(expired, "error")
    send(host, "leave")
    assert host.wait(timeout=3) == 0

print("stdio OK")
