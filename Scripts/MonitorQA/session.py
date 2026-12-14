"""Own only a freshly generated user LaunchAgent and a matching private state directory."""
from contextlib import contextmanager
import ctypes
import json
import os
from pathlib import Path
import re
import select
import shutil
import subprocess as sp
import time

from build import NAME, EXE, read_agent


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


@contextmanager
def client(binary, *args):
    proc = sp.Popen([binary, *args], stdin=sp.PIPE, stdout=sp.PIPE)
    try:
        yield proc
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=20)
        except sp.TimeoutExpired:
            proc.terminate()
            proc.wait(timeout=10)
        proc.stdout.close()
        require(proc.returncode == 0, f"{binary.name} exited with {proc.returncode}")


def send(proc, op="read", **fields):
    proc.stdin.write(json.dumps(dict(op=op, **fields)).encode() + b"\n")
    proc.stdin.flush()
    if not select.select([proc.stdout], [], [], 75)[0]:
        raise TimeoutError(op)
    line = proc.stdout.readline()
    if not line:
        raise RuntimeError(f"{op}: driver exit {proc.poll()}")
    result = json.loads(line)
    require(result.get("ok"), f"{op}: {result.get('error')}")
    return result


def query(proc, op="read", **fields):
    return send(proc, op, **fields)["result"]


def wait_for(check, description, timeout=35):
    until = time.monotonic() + timeout
    while True:
        value = check()
        if value:
            return value
        if time.monotonic() > until:
            raise TimeoutError(description)
        time.sleep(0.1)


class Trial:
    def __init__(self, work):
        self.work = work
        self.app = work / NAME
        self.identifier = (work / "id").read_text()
        require(re.fullmatch(r"com\.spacehelper\.MonitorQA\.[0-9a-f]{32}", self.identifier) and os.getuid(),
                "Requires an isolated non-root QA identity")
        self.label = self.identifier + ".monitor"
        self.service = self.job(work / "1" / NAME)
        self.state = Path.home() / "Library/Application Support" / self.identifier

    def job(self, bundle):
        job = read_agent(bundle, self.identifier)
        require(re.fullmatch(re.escape(self.label) + r"\.r[0-9a-f]{16}", job["Label"]), "unexpected job")
        require((bundle / job["BundleProgram"]).is_file(), "missing embedded agent")
        return f"gui/{os.getuid()}/" + job["Label"]

    def driver(self):
        return client(self.app / EXE, "--qa")

    def once(self, op="read", **fields):
        with self.driver() as proc:
            return query(proc, op, **fields)

    def pid(self):
        info = sp.run(["launchctl", "print", self.service], capture_output=True, text=True)
        if info.returncode:
            return None
        match = re.search(r"^\s*pid = (\d+)", info.stdout, re.M)
        return int(match[1]) if match else 0

    def enable(self):
        reg = self.once("register")
        print("SMAppService register", reg, flush=True)
        require(reg["enabled"], "SMAppService did not enable the isolated LaunchAgent")
        # No Mach request has been issued yet. Verify that RunAtLoad started it.
        pid = wait_for(self.pid, "RunAtLoad")
        actual = self.once()
        require(actual["process"] == pid, "registered job did not pass the XPC health check")
        return pid

    def disable(self):
        old = self.pid()
        self.once("unregister")
        wait_for(lambda: self.pid() is None, "service removal")
        if old:
            def exited():
                try:
                    os.kill(old, 0)
                except ProcessLookupError:
                    return True
                return False
            wait_for(exited, "writer exit", timeout=65)

    def install(self, version):
        candidate = self.work / str(version) / NAME
        sp.run(["codesign", "--verify", "--deep", "--strict", candidate], check=True)
        if not self.app.exists():
            candidate.rename(self.app)
        else:
            # Atomic bundle swap on one volume. Keep the previous version until cleanup.
            lib = ctypes.CDLL(None, use_errno=True)
            if lib.renamex_np(os.fsencode(candidate), os.fsencode(self.app), 2) != 0:  # RENAME_SWAP
                raise OSError(ctypes.get_errno(), "bundle exchange")
        self.service = self.job(self.app)

    @contextmanager
    def registered(self):
        require(not self.app.exists() and self.pid() is None, "existing QA installation")
        self.install(1)
        require(self.once("registration")["status"] in (0, 3), "unexpected previous registration")
        self.state.mkdir(mode=0o700)
        try:
            yield self.enable()
        finally:
            if self.pid() is not None or self.once("registration")["status"] in (1, 2):
                self.disable()
            require(self.pid() is None and self.once("registration")["status"] in (0, 3), "agent still registered")
            shutil.rmtree(self.state)
            print("Removed isolated registration and data", flush=True)
