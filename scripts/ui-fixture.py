#!/usr/bin/env python3
"""Disposable localhost SSH server for manual UI verification. Never uses existing SSH keys."""
import getpass
import pathlib
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile

root = pathlib.Path(tempfile.mkdtemp(prefix="rope-ui-", dir="/private/tmp"))
daemon = None
try:
    for name in ("remote", "local", "downloads"):
        (root / name).mkdir()
    (root / "local" / "rope-smoke.txt").write_text("Rope UI upload fixture.\n")
    (root / "remote" / "remote-note.txt").write_text("Rope UI download fixture.\n")
    (root / "remote" / "Incoming" / "Results").mkdir(parents=True)
    (root / "remote" / ".hidden").mkdir()
    for name in ("host_key", "user_key"):
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(root / name)], check=True)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    public_key = " ".join((root / "host_key.pub").read_text().split()[:2])
    (root / "known_hosts").write_text(f"[127.0.0.1]:{port} {public_key}\n")
    (root / "sshd_config").write_text(f"""ListenAddress 127.0.0.1
Port {port}
HostKey {root}/host_key
PidFile {root}/sshd.pid
AuthorizedKeysFile {root}/user_key.pub
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthenticationMethods publickey
AllowUsers {getpass.getuser()}
LogLevel ERROR
Subsystem sftp /usr/libexec/sftp-server -d {root}/remote
""")
    log = (root / "sshd.log").open("w")
    daemon = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", str(root / "sshd_config")], stderr=log)
    options = ["ssh", "-F", "/dev/null", "-p", str(port), "-i", str(root / "user_key"), "-o", f"UserKnownHostsFile={root}/known_hosts", "-o", "StrictHostKeyChecking=yes", "-o", "IdentitiesOnly=yes", f"{getpass.getuser()}@127.0.0.1"]
    print(f"Fixture: {root}", flush=True)
    print("SSH Command: " + shlex.join(options), flush=True)
    print("Type stop to shut down and remove the fixture.", flush=True)
    for line in sys.stdin:
        if line.strip() == "stop":
            break
finally:
    if daemon is not None:
        daemon.terminate()
        daemon.wait(timeout=5)
    shutil.rmtree(root)
