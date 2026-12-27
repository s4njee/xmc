#!/usr/bin/env python3
"""Checks in the built app that files are decoded in a sandbox, and that a crash there does no harm.
Usage: scripts/check-sandbox.py [FILE]    The file must last 10 seconds.
"""
import ctypes, json, os, signal, subprocess, sys, tempfile, time

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
clip = os.path.realpath(sys.argv[1]) if len(sys.argv) > 1 else root + "/samples/media/h264_aac_24.mp4"
app = root + "/build/xmc.app/Contents/MacOS/xmc"
libc = ctypes.CDLL(None)
libc.sandbox_check.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int]  # the rest is variadic
failures = 0


def check(what, ok):
    global failures
    failures += not ok
    print(("ok    " if ok else "FAIL  ") + what)


def services():
    out = subprocess.run(["ps", "-Axo", "pid=,comm="], capture_output=True, text=True).stdout
    return {int(l.split(None, 1)[0]) for l in out.splitlines() if l.startswith(" ") or l[0].isdigit() if l.split(None, 1)[1].startswith(root + "/build/xmc.app/Contents/XPCServices")}


def denied(pid, operation, path=None):
    if path is None: return libc.sandbox_check(pid, operation, 0) != 0
    return libc.sandbox_check(pid, operation, 1, ctypes.c_char_p(path.encode())) != 0


def wait_for_service(old):
    for _ in range(100):
        new = services() - old
        if new: return new.pop()
        time.sleep(0.05)


def play(kills):
    old, report = services(), tempfile.mktemp()
    p = subprocess.Popen([app, "--mute", "--exit-after", "7", "--stats-json", report, clip], stderr=subprocess.DEVNULL)
    pid = wait_for_service(old)
    check("a service decodes the file", pid is not None)
    if pid is None: p.kill(); return
    time.sleep(2)
    if kills == 0:
        home = os.path.expanduser("~")
        check("it may not read the home folder", denied(pid, b"file-read-data", home + "/Documents") and denied(pid, b"file-read-data", home + "/.ssh/id_rsa"))
        check("nor the film through its path", denied(pid, b"file-read-data", clip))
        check("nor write there", denied(pid, b"file-write-data", clip))
        check("nor start programs", denied(pid, b"process-exec", "/bin/sh"))
        check("while the app itself may read the film", not denied(p.pid, b"file-read-data", clip))
    for crash in range(kills):
        seen = services()
        # Not SIGKILL: macOS waits up to 10 seconds before it starts a killed service again.
        os.kill(pid, signal.SIGSEGV)
        pid = wait_for_service(seen)
        if crash == 1:
            check("no third one starts right after a second crash", pid is None)
            break
        check("a new service starts after a crash", pid is not None)
        if pid is None: break
        time.sleep(1)
    check("the app is still there", p.wait() == 0)
    result = json.load(open(report)); os.remove(report)
    if kills < 2:
        check(f"it is playing: {result['state']} at {result['clock']:.1f} s", result["state"] == "playing" and result["clock"] > 4)
    else:
        check(f"and gives up on the file: {result['state']}", result["state"].startswith("failed"))


def stream():
    """The service for streams: the network, but no files."""
    port = subprocess.Popen([sys.executable, root + "/scripts/test-server.py", os.path.dirname(clip)], stdout=subprocess.PIPE, text=True)
    try:
        old, report = services(), tempfile.mktemp()
        address = f"http://127.0.0.1:{port.stdout.readline().strip()}/{os.path.basename(clip)}"
        p = subprocess.Popen([app, "--mute", "--exit-after", "5", "--stats-json", report, address], stderr=subprocess.DEVNULL)
        pid = wait_for_service(old)
        time.sleep(2)
        check("the service for streams may read no files", pid is not None and denied(pid, b"file-read-data", clip) and denied(pid, b"file-read-data", os.path.expanduser("~/Documents")))
        p.wait()
        check("but it plays a stream", json.load(open(report))["state"] == "playing")
        os.remove(report)
        # Asking the sandbox about the network gives no reliable answer, so try it: the same stream
        # through a copy of the app whose stream service has the rights of the one for files.
        with tempfile.TemporaryDirectory() as folder:
            copy = folder + "/xmc.app"
            subprocess.run(["cp", "-R", root + "/build/xmc.app", copy], check=True)
            for args in [["--entitlements", root + "/scripts/decoder.entitlements", copy + "/Contents/XPCServices/dev.xmc.player.network-decoder.xpc"], [copy]]:
                subprocess.run(["codesign", "--force", "--sign", "-", *args], check=True, stderr=subprocess.DEVNULL)
            # It tries again for 11 seconds before it gives up.
            subprocess.run([copy + "/Contents/MacOS/xmc", "--mute", "--exit-after", "16", "--stats-json", report, address], stderr=subprocess.DEVNULL)
            state = json.load(open(report))["state"]
            check(f"with the rights of the service for files it can't: {state}", state.startswith("failed") and "not permitted" in state)
            os.remove(report)
    finally:
        port.terminate()


play(0)
stream()
play(1)
play(2)
sys.exit(1 if failures else 0)
