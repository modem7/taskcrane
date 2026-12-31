# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)
"""A stand-in for ssh that behaves like the worker's forced command.

Called as: fake_worker_ssh.py [-o OPT ...] -- HOST "VERB ARGS". State lives in
$FAKE_WORKER_ROOT. No shell, no docker: `docker` records its NUL-separated stdin and `exec` records the script it was given
and exits with $FAKE_EXEC_RC; both first write the files named in $FAKE_EXEC_WRITES (separated by spaces). `status` prints $FAKE_STATUS (or a healthy default); FAKE_OLD_WORKER makes it an
unknown verb. $FAKE_JOB_SLOW makes both create `job-started` and wait that many seconds. $FAKE_GET_TAR names a file that `get` sends instead of the workdir. $FAKE_FAIL names a verb that fails with $FAKE_STDERR. Every call is appended to calls.jsonl.
"""
import json
import os
import re
import shlex
import shutil
import sys
import tarfile
from pathlib import Path

root = Path(os.environ["FAKE_WORKER_ROOT"])
argv = sys.argv[1:]
sep = argv.index("--")
host = argv[sep + 1]
opts = argv[:sep]
if "-G" in opts:  # `ssh -G HOST`: print the resolved config
    if os.environ.get("FAKE_G_FAIL"):
        print("ssh: bad configuration", file=sys.stderr)
        sys.exit(255)
    print(f"user worker\nhostname {host}\nport 22\nstricthostkeychecking yes\n"
          f"userknownhostsfile {root / 'known_hosts'}")
    sys.exit(0)
remote = argv[sep + 2]
words = shlex.split(remote)
verb, args = words[0], words[1:]
with (root / "calls.jsonl").open("a") as log:
    log.write(json.dumps({"host": host, "opts": opts, "words": words}) + "\n")


def die(msg):
    print(f"fake-worker: {msg}", file=sys.stderr)
    sys.exit(2)


def workdir():
    if not args or not re.fullmatch(r"[0-9a-f]{16}", args[0]):
        die("bad session id")
    d = root / "work" / args[0]
    if not d.is_dir():
        die("no such session")
    return d


def job_writes(d):
    for name in os.environ.get("FAKE_EXEC_WRITES", "").split():
        (d / name).parent.mkdir(parents=True, exist_ok=True)
        (d / name).write_text("from the job")
    if os.environ.get("FAKE_JOB_SLOW"):
        import time
        (root / "job-started").touch()
        time.sleep(float(os.environ["FAKE_JOB_SLOW"]))


if verb == os.environ.get("FAKE_FAIL"):
    print(os.environ["FAKE_STDERR"], file=sys.stderr)
    sys.exit(2)


if verb == "begin":
    sid = os.environ.get("FAKE_SESSION_ID", "0123456789abcdef")
    (root / "work" / sid).mkdir(parents=True)
    print(sid)
elif verb == "put":
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tar:
        tar.extractall(workdir(), filter="data")
elif verb == "exec":
    d = workdir()
    script = sys.stdin.buffer.read()
    (root / "last-script").write_bytes(script)
    job_writes(d)
    print("ran:", args[1])
    if len(args) > 2:
        (root / "last-seconds").write_text(args[2])
    sys.exit(int(os.environ.get("FAKE_EXEC_RC", "0")))
elif verb == "docker":
    d = workdir()
    (root / "last-docker").write_bytes(sys.stdin.buffer.read())
    (root / "last-docker-seconds").write_text(args[1] if len(args) > 1 else "")
    job_writes(d)
    print("docker ran in", d.name)
    sys.exit(int(os.environ.get("FAKE_EXEC_RC", "0")))
elif verb == "get" and os.environ.get("FAKE_GET_TAR"):  # an archive a test made
    sys.stdout.buffer.write(Path(os.environ["FAKE_GET_TAR"]).read_bytes())
elif verb == "get":
    with tarfile.open(fileobj=sys.stdout.buffer, mode="w|") as tar:
        tar.add(workdir(), arcname=".")
elif verb == "cache-clear":
    if os.environ.get("FAKE_SLOW"):
        import time
        time.sleep(float(os.environ["FAKE_SLOW"]))
elif verb == "end":
    shutil.rmtree(root / "work" / args[0], ignore_errors=True)
elif verb == "status" and not os.environ.get("FAKE_OLD_WORKER"):
    if os.environ.get("FAKE_SSH_ERROR"):  # a failed connection
        print(os.environ["FAKE_SSH_ERROR"], file=sys.stderr)
        sys.exit(255)
    if os.environ.get("FAKE_SLOW"):
        import time
        time.sleep(float(os.environ["FAKE_SLOW"]))
    default = "version=2\nfirstboot=done\ndocker=ok\ndisk_free_mb=20000\nwork_dirs=0\n"
    print(os.environ.get("FAKE_STATUS", default), end="")
else:
    die("unknown verb")
