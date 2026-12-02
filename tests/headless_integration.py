"""Windows integration tests using an isolated x64dbg release and compiled fixtures."""

import argparse
import contextlib
import ctypes
from ctypes import wintypes
import http.client
import json
import os
from pathlib import Path
import queue
import re
import secrets
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
import unittest
from windows_desktop import TestGui, current_thread, desktop_name, get_thread_desktop, read_desktop, visible_pids


class Client:
    def __init__(self, runtime, local, explicit_dir=False):
        command = [runtime / "x64dbg-mcp-router.exe"]
        if explicit_dir:
            command.extend(["--x64dbg-dir", runtime])
        self.process = subprocess.Popen(
            command,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            env=dict(os.environ, LOCALAPPDATA=str(local)),
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        self.inbox = queue.Queue()
        self.pending = {}
        self.sequence = 0
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()
        init = self.response(self.send("initialize", {"protocolVersion": "2025-11-25"}))
        assert init["capabilities"]["tools"] == {}
        self.notify("notifications/initialized", {})

    def read(self):
        for line in self.process.stdout:
            self.inbox.put(json.loads(line))

    def write(self, message):
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", **message}).encode() + b"\n")
        self.process.stdin.flush()

    def notify(self, method, params):
        self.write({"method": method, "params": params})

    def send(self, method, params):
        self.sequence += 1
        self.write({"id": self.sequence, "method": method, "params": params})
        return self.sequence

    def response(self, request_id, timeout=36):
        deadline = time.monotonic() + timeout
        while request_id not in self.pending:
            message = self.inbox.get(timeout=max(0, deadline - time.monotonic()))
            self.pending[message["id"]] = message
        return self.pending.pop(request_id)["result"]

    def start(self, name, **args):
        request = self.send("tools/call", {"name": name, "arguments": args})
        return request

    def call(self, name, **args):
        return self.response(self.start(name, **args))

    def instances(self):
        return self.call("list_instances")["structuredContent"]["instances"]

    def close(self):
        if not self.process.stdin.closed:
            self.process.stdin.close()
        try:
            exit_code = self.process.wait(10)
            if exit_code != 0:
                raise AssertionError(f"Router exited with code {exit_code}")
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait()
            self.reader.join(2)
            self.process.stdout.close()


kernel = ctypes.WinDLL("kernel32", use_last_error=True)
kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
kernel.OpenProcess.restype = wintypes.HANDLE
kernel.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
kernel.CloseHandle.argtypes = [wintypes.HANDLE]
kernel.ReadProcessMemory.argtypes = [
    wintypes.HANDLE, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t),
]


def alive(pid):
    handle = kernel.OpenProcess(0x100000, False, pid)
    if not handle:
        return False
    try:
        return kernel.WaitForSingleObject(handle, 0) == 258
    finally:
        kernel.CloseHandle(handle)


def fixture_bytes(pid, address, size):
    handle = kernel.OpenProcess(0x10, False, pid)
    assert handle
    try:
        data = ctypes.create_string_buffer(size)
        count = ctypes.c_size_t()
        assert kernel.ReadProcessMemory(handle, address, data, size, ctypes.byref(count))
        assert count.value == size
        return data.raw
    finally:
        kernel.CloseHandle(handle)


def eventually(predicate, timeout=12, interval=0.08):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(interval)
    raise AssertionError("Condition did not become true within the deadline")


def text(result):
    return result["content"][0]["text"]


def load_gui_fixture(port, token, path):
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=8)) as connection:
        body = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {"name": "LoadBinary", "arguments": {"filePath": str(path)}}}
        connection.request("POST", "/", json.dumps(body), {"Authorization": "Bearer " + token})
        response = connection.getresponse()
        assert response.status == 200, response.status
        response.read()


class Integration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="xdbg-mcp-")
        cls.addClassCleanup(temp.cleanup)
        cls.work = Path(temp.name)
        cls.runtime = cls.work / "release"
        shutil.copytree(
            options.runtime, cls.runtime,
            ignore=shutil.ignore_patterns("plugins", "mcp_config.json", "*.ini", "db", "symbols", "memdumps", "headless"),
        )
        shutil.copy2(options.dist / "x64dbg-mcp-router.exe", cls.runtime)
        cls.fixtures = {}
        source = Path(__file__).resolve().parent / "fixtures/breakpoints.zig"
        for arch, target in [("x32", "x86"), ("x64", "x86_64")]:
            shutil.copytree(options.dist / arch / "plugins", cls.runtime / arch / "plugins")
            path = cls.work / f"测试 fixture {arch}.exe"
            subprocess.run([options.zig, "build-exe", source, source.with_name("fixture.manifest"), "-target", f"{target}-windows-gnu",
                            "--subsystem", "windows", "-O", "ReleaseSmall", "-rdynamic", f"-femit-bin={path}"],
                           cwd=cls.work, check=True, creationflags=subprocess.CREATE_NO_WINDOW)
            cls.fixtures[arch] = path

    def setUp(self):
        self.local = self.work / self._testMethodName
        self.local.mkdir()
        self.c = Client(self.runtime, self.local)
        self.addCleanup(self.c.close)
        self.state = self.local / "x64dbg-multi-mcp"

    def open_targets(self, targets):
        pending = [(arch, path, self.c.start("open_headless", path=str(path))) for arch, path in targets]
        sessions = []
        for arch, path, request in pending:
            result = self.c.response(request)
            self.assertFalse(result.get("isError"), text(result))
            s = result["structuredContent"]
            self.assertEqual((s["mode"], s["arch"], s["state"], s["owned"]), ("headless", arch, "PAUSED", True))
            self.assertTrue(path.samefile(s["path"]), (path, s["path"]))
            self.assertTrue(Path(s["log_path"]).is_file())
            sessions.append(s)
        return sessions

    def open(self, arch):
        return self.open_targets([(arch, self.fixtures[arch])])[0]

    @contextlib.contextmanager
    def verify_session_cleanup(self, sessions):
        # Hold process handles across shutdown. Windows may reuse a PID while
        # the router is still closing the other sessions.
        with contextlib.ExitStack() as stack:
            processes = {}
            for session in sessions:
                for pid in (session["host_pid"], session["target_pid"]):
                    handle = kernel.OpenProcess(0x100000, False, pid)  # SYNCHRONIZE
                    self.assertTrue(handle, f"Could not open test process {pid}")
                    stack.callback(kernel.CloseHandle, handle)
                    processes[pid] = handle
            yield
            for pid, handle in processes.items():
                self.assertEqual(kernel.WaitForSingleObject(handle, 0), 0, f"Test process {pid} is still alive")
        for session in sessions:
            name = "x64dbg-mcp-" + Path(session["log_path"]).stem
            with self.assertRaises(FileNotFoundError), read_desktop(name):
                self.fail(f"Desktop {name} survived its host")
        self.assertEqual(list((self.state / "sessions").iterdir()), [])
        self.assertEqual(list((self.state / "instances").glob("*.json")), [])

    def verify_instructions(self, s):
        args = {"instance_id": s["instance_id"]}
        state = text(self.c.call("GetDebugState", **args))
        self.assertIn(f"pid: {s['target_pid']}\n", state)
        address = int(re.search(r"currentAddress: (0x[0-9A-F]+)", state)[1], 16)
        self.assertIn(f"address: 0x{address:X}", text(self.c.call("GetCurrentAddress", **args)))
        register = "rip" if s["arch"] == "x64" else "eip"
        self.assertIn(f"{register}: 0x{address:X}", text(self.c.call("GetAllRegisters", **args)))
        self.assertIn("ALREADY_PAUSED", text(self.c.call("WaitForPause", **args)))
        self.assertIn("paused", text(self.c.call("GetEventLog", **args)).lower())
        listing = text(self.c.call("Disassemble", count=3, **args)).splitlines()
        self.assertEqual(len(listing), 3)
        self.assertEqual(text(self.c.call("Disassemble", address=address, count=1, **args)).strip(), listing[0])
        if s["arch"] == "x32":
            self.assertIn("AddressOutsideTargetArchitecture", text(self.c.call("Disassemble", address="100000000", **args)))
        for line in listing:
            match = re.fullmatch(r"0x([0-9A-F]+): ((?:[0-9A-F]{2} )+)\| (\S.*)", line)
            self.assertIsNotNone(match, line)
            self.assertEqual(int(match[1], 16), address)
            code = bytes.fromhex(match[2])
            self.assertEqual(fixture_bytes(s["target_pid"], address, len(code)), code)
            address += len(code)
        for step in ("StepInto", "StepOver"):
            result = self.c.call(step, **args)
            self.assertFalse(result["isError"], text(result))
            self.assertIn("Instruction: ", text(result))

    def test_same_target_concurrent_wait_and_crash(self):
        a = self.open("x64")
        self.assertIn(f"pid: {a['target_pid']}", text(self.c.call("GetDebugState")))
        b = self.open("x64")
        self.assertNotEqual(a["instance_id"], b["instance_id"])
        self.assertNotEqual(a["target_pid"], b["target_pid"])
        self.assertNotEqual(a["log_path"], b["log_path"])
        self.assertEqual(len(list((self.state / "sessions").iterdir())), 2)
        self.assertIn("instance_id", text(self.c.call("GetDebugState")))
        self.verify_instructions(a)
        self.c.call("WaitForEvent", instance_id=a["instance_id"], timeoutMs=100)
        waiting = self.c.start("WaitForEvent", instance_id=a["instance_id"], timeoutMs=5000)
        time.sleep(0.15)
        other = self.c.start("GetDebugState", instance_id=b["instance_id"])
        result = self.c.response(other, timeout=2)
        self.assertIn(f"pid: {b['target_pid']}", text(result))
        self.assertNotIn(waiting, self.c.pending)
        self.c.notify("notifications/cancelled", {"requestId": waiting})
        cancelled = self.c.response(waiting, timeout=2)
        self.assertTrue(cancelled["isError"])
        self.assertEqual(text(cancelled), "Cancelled")
        self.assertIn(f"pid: {a['target_pid']}", text(self.c.call("GetDebugState", instance_id=a["instance_id"])))
        os.kill(a["host_pid"], signal.SIGTERM)
        eventually(lambda: not alive(a["host_pid"]))
        eventually(lambda: not alive(a["target_pid"]))
        eventually(lambda: len(self.c.instances()) == 1)
        self.assertIn("StaleInstanceId", text(self.c.call("GetDebugState", instance_id=a["instance_id"])))
        self.assertIn(f"pid: {b['target_pid']}", text(self.c.call("GetDebugState")))
        self.assertTrue(self.c.call("close_headless", instance_id=b["instance_id"])["structuredContent"]["closed"])
        self.assertFalse(alive(b["host_pid"]))
        self.assertEqual(self.c.instances(), [])
        self.assertEqual(list((self.state / "sessions").iterdir()), [])
        self.assertEqual(list((self.state / "instances").glob("*.json")), [])

    def test_discovery_ownership_and_eof(self):
        a = self.open("x32")
        self.verify_instructions(a)
        with contextlib.closing(Client(self.runtime, self.local, explicit_dir=True)) as other:
            self.assertFalse(other.instances()[0]["owned"])
            self.assertIn("InstanceNotOwned", text(other.call("close_headless", instance_id=a["instance_id"])))
        self.assertTrue(alive(a["host_pid"]))
        pair = [self.c.start("open_headless", path=str(self.fixtures["x64"])) for _ in range(2)]
        x64_hosts = [self.c.response(i)["structuredContent"] for i in pair]
        profile = self.local / "gui"
        # Exercise the existing GUI's LoadBinary control in this isolated copy.
        # A new target in the same host must invalidate the original routed ID.
        with socket.socket() as reserving:
            reserving.bind(("127.0.0.1", 0))
            port = reserving.getsockname()[1]
        token = secrets.token_hex(16)
        config = {"IpAddress": "127.0.0.1", "Port": port, "AutoStart": True, "AuthToken": token}
        (self.runtime / "x32/mcp_config.json").write_text(json.dumps(config, separators=(",", ":")))
        gui = TestGui(self.runtime / "x32/x32dbg.exe", profile, self.local)
        self.addCleanup(gui.close)

        def gui_target():
            return next((s for s in self.c.instances() if s["host_pid"] == gui.pid and s["state"] == "PAUSED"), None)

        idle = eventually(lambda: next((s for s in self.c.instances() if s["host_pid"] == gui.pid), None))
        caller_desktop = get_thread_desktop(current_thread())
        self.assertNotEqual(desktop_name(caller_desktop), gui.name)
        self.assertEqual(desktop_name(gui.desktop), gui.name)
        eventually(lambda: gui.pid in visible_pids(gui.desktop))
        self.assertNotIn(gui.pid, visible_pids(caller_desktop))
        self.assertEqual((idle["state"], idle["path"], idle["target_pid"]), ("NO_TARGET", None, None))
        load_gui_fixture(port, token, self.fixtures["x32"])
        first = eventually(gui_target)
        self.assertNotEqual(first["instance_id"], idle["instance_id"])
        self.assertEqual((first["mode"], first["owned"]), ("gui", False))
        self.assertEqual({s["host_pid"] for s in self.c.instances()},
                         {gui.pid, a["host_pid"], *(s["host_pid"] for s in x64_hosts)})
        self.assertIn("InstanceNotOwned", text(self.c.call("close_headless", instance_id=first["instance_id"])))
        second_path = self.local / "second.exe"
        shutil.copy2(self.fixtures["x32"], second_path)
        load_gui_fixture(port, token, second_path)
        second = eventually(lambda: s if (s := gui_target()) and second_path.samefile(s["path"]) else None)
        self.assertNotEqual(first["instance_id"], second["instance_id"])
        self.assertNotEqual(first["target_pid"], second["target_pid"])
        self.assertIn("StaleInstanceId", text(self.c.call("GetCurrentAddress", instance_id=first["instance_id"])))
        self.c.call("WaitForEvent", instance_id=second["instance_id"], timeoutMs=100)
        self.c.start("WaitForEvent", instance_id=second["instance_id"], timeoutMs=120000)
        time.sleep(0.1)
        self.c.close()
        self.assertFalse(alive(a["host_pid"]))
        self.assertFalse(alive(a["target_pid"]))
        for s in x64_hosts:
            self.assertFalse(alive(s["host_pid"]))
        self.assertTrue(alive(gui.pid))
        with contextlib.closing(Client(self.runtime, self.local)) as other:
            self.assertEqual([s["instance_id"] for s in other.instances()], [second["instance_id"]])
            self.assertIn(f"pid: {second['target_pid']}", text(other.call("GetDebugState")))

    def test_protocol_and_validation(self):
        with (self.runtime / "x64dbg-mcp-router.exe").open("rb") as image:
            image.seek(0x3C)
            pe_offset = int.from_bytes(image.read(4), "little")
            image.seek(pe_offset + 24 + 68)  # OptionalHeader.Subsystem
            self.assertEqual(int.from_bytes(image.read(2), "little"), 2, "Router must use WINDOWS_GUI")
        tools = self.c.response(self.c.send("tools/list", {}))["tools"]
        schemas = {tool["name"]: tool["inputSchema"] for tool in tools}
        self.assertEqual(len(schemas), 16)
        for tool in ("SetBreakpoint", "DeleteBreakpoint"):
            self.assertEqual(schemas[tool]["required"], ["target"])
            self.assertIn("instance_id", schemas[tool]["properties"])
            self.assertTrue(self.c.call(tool)["isError"])
        self.assertEqual(self.c.response(self.c.send("ping", {})), {})
        self.assertIn("NoInstances", text(self.c.call("GetDebugState")))
        self.assertTrue(self.c.call("open_headless", path="relative.exe")["isError"])
        invalid = self.local / "invalid.exe"
        invalid.write_bytes(b"test")
        self.assertIn("InvalidPE", text(self.c.call("open_headless", path=str(invalid))))
        self.assertTrue(self.c.call("Disassemble", address="cip+1")["isError"])
        self.assertTrue(self.c.call("GetDebugState", instance_id="../test")["isError"])
        self.assertEqual(list((self.state / "sessions").iterdir()), [])

    def test_eof_reaps_mixed_sessions(self):
        sessions = self.open_targets(list(self.fixtures.items()) * options.session_pairs)
        self.assertEqual(len(self.c.instances()), len(sessions))
        for session in sessions:
            self.c.call("WaitForEvent", instance_id=session["instance_id"], timeoutMs=100)
        waiting = [self.c.start("WaitForEvent", instance_id=s["instance_id"], timeoutMs=120000) for s in sessions]
        with self.verify_session_cleanup(sessions):
            self.c.close()
        for req in waiting:
            reply = self.c.response(req)
            self.assertTrue(reply["isError"])
            self.assertEqual(text(reply), "ShuttingDown")

    def test_mixed_software_breakpoints(self):
        targets = []
        for arch, source in self.fixtures.items():
            path = self.local / f"fixture_{arch}.exe"
            shutil.copy2(source, path)
            targets.append((arch, path))
        sessions = self.open_targets(targets * options.session_pairs)
        destinations = {}
        for idx, s in enumerate(sessions):
            symbol = "qa_after" if (idx + idx // 2) % 2 else "qa_tick"
            target = f"{Path(s['path']).stem}:{symbol}"
            res = self.c.call("SetBreakpoint", instance_id=s["instance_id"], target=target)
            self.assertFalse(res.get("isError"), text(res))
            addr = int(re.search(r"0x([0-9A-F]+)", text(res))[1], 16)
            destinations[s["instance_id"]] = addr
            listing = self.c.call("ListBreakpoints", instance_id=s["instance_id"])
            self.assertIn(f"[Normal] 0x{addr:X} ", text(listing))
        pending = list(sessions)
        for _ in range(4):
            requests = [(s, self.c.start("run", instance_id=s["instance_id"], timeoutMs=3000)) for s in pending]
            pending = []
            for s, req in requests:
                resumed = self.c.response(req)
                self.assertFalse(resumed.get("isError"), text(resumed))
                addr = destinations[s["instance_id"]]
                if f"Address: 0x{addr:X} " not in text(resumed):
                    pending.append(s)
            if not pending:
                break
        self.assertFalse(pending, f"Sessions missed their breakpoints: {pending}")
        for s in sessions:
            sid = s["instance_id"]
            addr = destinations[sid]
            state = text(self.c.call("GetDebugState", instance_id=sid))
            self.assertIn(f"currentAddress: 0x{addr:X}\n", state)
            self.assertIn(f"pid: {s['target_pid']}\n", state)
            deleted = self.c.call("DeleteBreakpoint", instance_id=sid, target=addr)
            self.assertFalse(deleted.get("isError"), text(deleted))
            self.assertNotIn(f"[Normal] 0x{addr:X} ", text(self.c.call("ListBreakpoints", instance_id=sid)))
        with self.verify_session_cleanup(sessions):
            self.c.close()

    def test_target_windows_stay_on_session_desktops(self):
        source = Path(__file__).resolve().parent / "fixtures/window.zig"
        fixtures = []
        for arch, target in (("x32", "x86"), ("x64", "x86_64")):
            exe = self.local / f"window-{target}.exe"
            subprocess.run([options.zig, "build-exe", source, "-target", f"{target}-windows-gnu", "-luser32",
                            "--subsystem", "windows", "-O", "ReleaseSmall", f"-femit-bin={exe}"],
                           cwd=self.local, check=True, creationflags=subprocess.CREATE_NO_WINDOW)
            fixtures.append((arch, exe))

        sessions = self.open_targets(fixtures * options.session_pairs)
        targets = {s["target_pid"] for s in sessions}
        self.assertEqual(len(targets), len(sessions))
        names = ["x64dbg-mcp-" + Path(s["log_path"]).stem for s in sessions]
        caller = get_thread_desktop(current_thread())
        test_pids = targets | {s["host_pid"] for s in sessions} | {self.c.process.pid}
        self.assertEqual(len({*names, desktop_name(caller)}), len(sessions) + 1)
        with contextlib.ExitStack() as stack:
            desktops = [stack.enter_context(read_desktop(name)) for name in names]

            def all_windows_visible():
                self.assertTrue(test_pids.isdisjoint(visible_pids(caller)))
                pending = [self.c.start("StepOver", instance_id=s["instance_id"])
                           for s, d in zip(sessions, desktops) if s["target_pid"] not in visible_pids(d)]
                for request in pending:
                    step = self.c.response(request)
                    self.assertFalse(step.get("isError"), text(step))
                return not pending

            eventually(all_windows_visible, timeout=60, interval=0)
            for session, desktop in zip(sessions, desktops):
                self.assertEqual(visible_pids(desktop) & targets, {session["target_pid"]})
            self.assertTrue(test_pids.isdisjoint(visible_pids(caller)))

        with self.verify_session_cleanup(sessions):
            closing = [self.c.start("close_headless", instance_id=s["instance_id"]) for s in sessions]
            for session, request in zip(sessions, closing):
                result = self.c.response(request)
                self.assertFalse(result.get("isError"), text(result))
                self.assertEqual(result["structuredContent"], {"closed": True, "instance_id": session["instance_id"]})

    def test_simultaneous_open_and_instance_auth(self):
        target = self.fixtures["x64"]
        alias = self.local / "同一目标.exe"
        alias.hardlink_to(target)
        extended_alias = Path("\\\\?\\" + str(alias.resolve()))
        first, second = self.open_targets([("x64", target), ("x64", extended_alias)])
        self.assertTrue(target.samefile(second["path"]))
        self.assertNotEqual(first["host_pid"], second["host_pid"])
        self.assertEqual(len(self.c.instances()), 2)
        key = first["instance_id"].split(".")[0]
        record = json.loads((self.state / "instances" / f"{key}.json").read_bytes())
        with socket.create_connection(("127.0.0.1", record["port"]), timeout=2) as conn:
            conn.sendall(b'{"op":"status","token":"wrong"}\n')
            with conn.makefile("rb") as reply:
                self.assertEqual(json.loads(reply.readline()), {"error": "Unauthorized"})
        self.c.call("GetDebugState", instance_id=first["instance_id"])
        initial_events = self.c.call("WaitForEvent", instance_id=first["instance_id"], timeoutMs=100)
        self.assertIn("paused", text(initial_events).lower())
        self.assertTrue(self.c.call("close_headless", instance_id=first["instance_id"])["structuredContent"]["closed"])
        self.assertIn(f"pid: {second['target_pid']}", text(self.c.call("GetDebugState")))
        self.c.close()
        self.assertFalse(alive(second["host_pid"]))

    def test_failed_start_reaps_host(self):
        # Stand in for a hung host to exercise the entire first-pause timeout.
        inert = self.local / "runtime"
        plugin_dir = inert / "x64/plugins"
        plugin_dir.mkdir(parents=True)
        shutil.copy2(self.runtime / "x64dbg-mcp-router.exe", inert)
        (plugin_dir / "x64dbg-MCP-Server.dp64").touch()
        source = self.local / "unresponsive.zig"
        source.write_text(
            'const std = @import("std");\npub fn main() !void {\n'
            '  try std.io.getStdOut().writer().print("{d}\\n", .{std.os.windows.GetCurrentProcessId()});\n'
            '  std.Thread.sleep(60 * std.time.ns_per_s);\n}\n', encoding="utf-8",
        )
        subprocess.run([options.zig, "build-exe", source, "-O", "ReleaseSmall",
                        f"-femit-bin={inert / 'x64/headless.exe'}"], cwd=self.local, check=True,
                       creationflags=subprocess.CREATE_NO_WINDOW)
        with contextlib.closing(Client(inert, self.local)) as other:
            result = other.call("open_headless", path=str(self.fixtures["x64"]))
            self.assertTrue(result["isError"])
            self.assertIn("FirstPauseTimedOut", text(result))
        log = Path(text(result).split("Host log: ")[1])
        self.assertFalse(alive(int(log.read_text().strip())))
        self.assertEqual(list((self.state / "sessions").iterdir()), [])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, required=True, help="x64dbg release directory containing x32 and x64")
    parser.add_argument("--dist", type=Path, required=True, help="zig build install prefix")
    parser.add_argument("--zig", required=True)
    parser.add_argument("--session-pairs", type=int, default=1,
                        help="number of concurrent x32/x64 pairs for the window isolation and stdio shutdown tests")
    options, remaining = parser.parse_known_args()
    if options.session_pairs < 1:
        parser.error("--session-pairs must be positive")
    unittest.main(argv=[__file__, *remaining], verbosity=2)
