"""Exercise the installed stdio router and the breakpoint tools in each Windows GUI.

python tests/breakpoint_stress.py --runtime <installed release> --zig <zig.exe>
"""

import argparse
import contextlib
import ctypes
from ctypes import wintypes
import http.client
import json
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import unittest

from headless_integration import Client, alive, eventually, fixture_bytes, text
from windows_desktop import TestGui, close_handle, kernel, winfun


class Gui:
    def __init__(self, runtime, local, arch):
        self.token = secrets.token_hex(24)
        with socket.socket() as port:
            port.bind(("127.0.0.1", 0))
            self.port = port.getsockname()[1]
        config = dict(IpAddress="127.0.0.1", Port=self.port, AuthToken=self.token, AutoStart=True)
        (runtime / arch / "mcp_config.json").write_text(json.dumps(config, separators=(",", ":")))
        profile = local / f"gui-{arch}"
        self.process = TestGui(runtime / arch / f"{arch}dbg.exe", profile, local)

    def close(self):
        self.process.close()

    def rpc(self, method, params=None):
        body = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
        with contextlib.closing(http.client.HTTPConnection("127.0.0.1", self.port, timeout=12)) as conn:
            conn.request("POST", "/", json.dumps(body), {"Authorization": "Bearer " + self.token})
            response = conn.getresponse()
            if response.status != 200:
                raise AssertionError(f"{method} returned HTTP {response.status}")
            return json.loads(response.read())

    def ready(self):
        try:
            return self.rpc("initialize")["result"]
        except OSError:
            return None

    def result(self, name, **args):
        response = self.rpc("tools/call", {"name": name, "arguments": args})
        if "error" in response:
            raise AssertionError(f"{name}: {response['error']}")
        return response["result"]

    def call(self, name, **args):
        result = self.result(name, **args)
        message = text(result)
        if result.get("isError") or message.lower().startswith(("error:", "failed to")):
            raise AssertionError(f"{name}: {message}")
        return message

    def eval(self, expr):
        value = self.call("EvalExpression", expression=expr)
        return int(value.split()[0], 16)

    def state(self):
        return dict(line.split(": ", 1) for line in self.call("GetDebugState").splitlines())

    def address(self):
        state = self.state()
        if state["status"] != "PAUSED":
            raise AssertionError(f"Expected paused target, got {state}")
        return int(state["currentAddress"], 16)

    def run_to(self, addr):
        seen = []
        for _ in range(5):  # The debugger may first stop at the fixture's entry point.
            self.call("run", timeoutMs=3000)
            state = self.state()
            if state["status"] != "PAUSED":
                raise AssertionError(f"Expected {addr:#x}; earlier stops {seen}, final {state['status']}")
            actual = int(state["currentAddress"], 16)
            seen.append(hex(actual))
            if actual == addr:
                return
        raise AssertionError(f"Expected {addr:#x}, observed {seen}")

    def bps(self):
        lines = self.call("ListBreakpoints")
        if lines == "No breakpoints set.":
            return set()
        result = set()
        for line in lines.splitlines():
            match = re.fullmatch(r"\[(Normal|Hardware|Memory)] 0x([\dA-F]+) .* \((enabled|disabled)\)", line)
            if not match:
                raise AssertionError(f"Invalid breakpoint listing: {line[:120]}")
            result.add((match[1], int(match[2], 16), match[3]))
        return result


BREAKPOINT_TOOLS = {
    "SetBreakpoint", "SetConditionalBreakpoint", "SetHardwareBreakpoint", "SetMemoryBreakpoint",
    "SetExceptionBreakpoint", "DeleteExceptionBreakpoint", "ListBreakpoints", "EnableBreakpoint",
    "DisableBreakpoint", "ToggleBreakpoint", "DeleteBreakpoint", "DeleteAllBreakpoints",
    "ResetHitCount", "SetBreakpointCommand", "SetBreakpointFastResume",
}


class Breakpoints(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        local = tempfile.TemporaryDirectory(prefix="xdbg-bps-")
        cls.addClassCleanup(local.cleanup)
        cls.local = Path(local.name)
        cls.runtime = cls.local / "release"
        shutil.copytree(options.runtime, cls.runtime, ignore=shutil.ignore_patterns(
            "mcp_config.json", "db", "symbols", "memdumps", "headless", "*.ini"))
        cls.fixture = cls.local / "fixture.exe"
        target = {"x32": "x86", "x64": "x86_64"}[options.arch]
        source = Path(__file__).resolve().parent / "fixtures/breakpoints.zig"
        subprocess.run([options.zig, "build-exe", source, source.with_name("fixture.manifest"), "-target", f"{target}-windows-gnu",
                        "--subsystem", "windows", "-O", "ReleaseSmall", "-rdynamic", f"-femit-bin={cls.fixture}"],
                       check=True, cwd=cls.local, creationflags=subprocess.CREATE_NO_WINDOW)
        cls.gui = Gui(cls.runtime, cls.local, options.arch)
        cls.addClassCleanup(cls.gui.close)
        eventually(cls.gui.ready)

    def setUp(self):
        self.module = self.id().split(".")[-1].removeprefix("test_")
        path = self.local / f"{self.module}.exe"
        shutil.copyfile(self.fixture, path)
        loaded = self.gui.call("LoadBinary", filePath=str(path))
        self.addCleanup(self.stop)
        try:
            eventually(lambda: self.gui.state()["status"] == "PAUSED")
        except AssertionError:
            self.fail(f"{loaded}\n{self.gui.state()}\n{self.gui.call('GetEventLog', count=12)}")
        self.pid = int(self.gui.state()["pid"])
        self.tick = self.symbol("qa_tick")
        self.after = self.symbol("qa_after")
        self.page = self.symbol("qa_page")
        self.iteration = self.symbol("qa_iteration")

    def stop(self):
        if self.gui.process.alive() and self.gui.state()["status"] != "NO_TARGET":
            self.gui.call("StopDebug")
            eventually(lambda: self.gui.state()["status"] == "NO_TARGET")

    def symbol(self, name):
        address = self.gui.eval(f"{self.module}:{name}")
        self.assertGreater(address, 0, f"Missing fixture export {self.module}:{name}")
        return address

    def count(self):
        return int.from_bytes(fixture_bytes(self.pid, self.iteration, 4), "little")

    def sw(self, addr):
        self.gui.call("SetBreakpoint", target=addr)
        self.assertIn(("Normal", addr, "enabled"), self.gui.bps())

    def verify_next(self, addr):
        self.gui.call("run", timeoutMs=3000)
        self.assertEqual(hex(self.gui.address()), hex(addr))

    def test_software(self):
        self.sw(self.tick)
        self.sw(self.after)
        self.gui.run_to(self.tick)
        self.assertEqual(self.count(), 1)
        for phase in range(1, 17):
            self.verify_next(self.after)
            self.assertEqual(self.count(), phase)
            self.verify_next(self.tick)
            self.assertEqual(self.count(), phase + 1)
        self.gui.call("DisableBreakpoint", address=self.tick)
        eventually(lambda: ("Normal", self.tick, "disabled") in self.gui.bps())
        self.verify_next(self.after)
        self.verify_next(self.after)
        self.gui.call("EnableBreakpoint", address=self.tick)
        eventually(lambda: ("Normal", self.tick, "enabled") in self.gui.bps())
        self.verify_next(self.tick)
        self.gui.call("DeleteBreakpoint", target=self.tick)
        self.assertFalse(any(a == self.tick for _, a, _ in self.gui.bps()))
        self.verify_next(self.after)
        self.verify_next(self.after)

    def test_toggle(self):
        self.sw(self.tick)
        self.gui.call("ToggleBreakpoint", address=self.tick)
        eventually(lambda: ("Normal", self.tick, "disabled") in self.gui.bps(), timeout=2)
        self.gui.call("ToggleBreakpoint", address=self.tick)
        eventually(lambda: ("Normal", self.tick, "enabled") in self.gui.bps(), timeout=2)

    def test_conditional(self):
        self.gui.call("SetConditionalBreakpoint", address=self.tick, condition="$breakpointcounter==3",
                      log="QA conditional marker")
        self.gui.run_to(self.tick)
        self.assertEqual(self.count(), 3)
        self.gui.call("ResetHitCount", address=self.tick)
        self.verify_next(self.tick)
        self.assertEqual(self.count(), 6)

    def test_break_command(self):
        self.sw(self.tick)
        self.gui.call("ExecuteDebuggerCommand", command="var qa_command,0")
        self.gui.call("SetBreakpointCommand", address=self.tick, command="mov $qa_command,42")
        self.gui.run_to(self.tick)
        self.assertEqual(self.gui.eval("$qa_command"), 0x42)

    def test_fast_resume(self):
        self.gui.call("ExecuteDebuggerCommand", command="var qa_fast,0")
        self.gui.call("SetConditionalBreakpoint", address=self.tick, condition="0")
        self.gui.call("SetBreakpointCommand", address=self.tick, command="inc $qa_fast")
        self.gui.call("SetBreakpointFastResume", address=self.tick, enable=True)
        self.sw(self.after)
        self.gui.run_to(self.after)
        self.assertEqual(self.count(), 1)
        self.assertEqual(self.gui.eval("$qa_fast"), 0)
        self.gui.call("SetBreakpointFastResume", address=self.tick, enable=False)
        self.verify_next(self.after)
        self.assertEqual(self.gui.eval("$qa_fast"), 1)

    def test_hardware_execute(self):
        self.gui.call("SetHardwareBreakpoint", address=self.tick, type="x", size=1)
        self.assertIn(("Hardware", self.tick, "enabled"), self.gui.bps())
        self.gui.run_to(self.tick)
        self.assertEqual(self.count(), 1)
        self.gui.call("DeleteBreakpoint", target=self.tick)
        self.assertFalse(any(a == self.tick for _, a, _ in self.gui.bps()))

    def test_hardware_execute_after_entry(self):
        self.sw(self.after)
        self.gui.run_to(self.after)
        self.gui.call("SetHardwareBreakpoint", address=self.tick, type="x", size=1)
        self.verify_next(self.tick)
        self.assertEqual(self.count(), 2)
        self.gui.call("DeleteBreakpoint", target=self.tick)
        self.verify_next(self.after)

    def test_hardware_sizes(self):
        sizes = [1, 2, 4, 8] if options.arch == "x64" else [1, 2, 4]
        for size in sizes:
            with self.subTest(size=size):
                self.gui.call("SetHardwareBreakpoint", address=self.page, type="w", size=size)
                self.assertIn(("Hardware", self.page, "enabled"), self.gui.bps())
                self.gui.call("DeleteBreakpoint", target=self.page)

    def test_hardware_data(self):
        self.gui.call("SetHardwareBreakpoint", address=self.page, type="w", size=1)
        self.sw(self.after)
        self.gui.run_to(self.after)
        self.gui.call("run", timeoutMs=3000)
        self.assertTrue(self.tick <= self.gui.address() < self.tick + 24)
        self.assertEqual(fixture_bytes(self.pid, self.page, 1), b"\x03")

    def test_hardware_slots(self):
        addrs = [self.page + 16 * i for i in range(5)]
        for addr in addrs[:4]:
            self.gui.call("SetHardwareBreakpoint", address=addr, type="r", size=1)
        full = self.gui.bps()
        self.assertEqual({a for typ, a, _ in full if typ == "Hardware"}, set(addrs[:4]))
        self.assertTrue(self.gui.result("SetHardwareBreakpoint", address=addrs[4], type="r", size=1).get("isError"))
        self.assertEqual(self.gui.bps(), full)
        self.gui.call("DeleteBreakpoint", target=addrs[0])
        self.gui.call("SetHardwareBreakpoint", address=addrs[4], type="r", size=1)
        self.assertIn(("Hardware", addrs[4], "enabled"), self.gui.bps())

    def memory(self, single):
        self.sw(self.after)
        self.gui.run_to(self.after)
        self.gui.call("SetMemoryBreakpoint", address=self.page, type="w", singleshoot=single)
        eventually(lambda: ("Memory", self.page, "enabled") in self.gui.bps())
        self.gui.call("run", timeoutMs=3000)
        self.assertTrue(self.tick <= self.gui.address() < self.tick + 24)
        self.assertEqual(self.count(), 2)
        self.assertEqual(("Memory", self.page, "enabled") in self.gui.bps(), not single)
        self.verify_next(self.after)
        self.gui.call("run", timeoutMs=3000)
        self.assertEqual(self.gui.address() == self.after, single)
        self.assertEqual(self.count(), 3)

    def test_memory_oneshot(self):
        self.memory(True)

    def test_memory_persistent(self):
        self.memory(False)

    def test_exception(self):
        self.sw(self.after)
        self.gui.run_to(self.after)
        self.gui.call("DeleteBreakpoint", target=self.after)
        self.gui.call("SetExceptionBreakpoint", exceptionCode="E0424242", chance=1)
        self.gui.call("run", timeoutMs=5000)
        self.assertEqual(self.count(), 80)
        self.assertEqual(self.gui.eval("ex.code()"), 0xE0424242)
        self.assertEqual(self.gui.eval("ex.firstchance()"), 1)
        self.gui.call("DeleteExceptionBreakpoint", exceptionCode="E0424242")
        self.sw(self.after)
        self.verify_next(self.after)
        self.assertEqual(self.count(), 81)

    def test_mixed_delete(self):
        self.sw(self.tick)
        self.gui.call("SetHardwareBreakpoint", address=self.after)
        self.gui.call("SetMemoryBreakpoint", address=self.page)
        eventually(lambda: len({kind for kind, _, _ in self.gui.bps()}) == 3)
        self.gui.call("DeleteAllBreakpoints")
        self.assertEqual(self.gui.bps(), set())
        self.gui.call("DeleteAllBreakpoints")
        self.assertEqual(self.gui.bps(), set())

    def test_bulk_delete(self):
        start = self.symbol("qa_bulk")
        disassembly = self.gui.call("Disassemble", address=start, count=100)
        chunk = [int(s, 16) for s in re.findall(r"(?m)^0x([\dA-F]+):", disassembly)]
        self.assertEqual(len(chunk), 100)
        more = self.gui.call("Disassemble", address=chunk[-1], count=34)
        addrs = chunk[:-1] + [int(s, 16) for s in re.findall(r"(?m)^0x([\dA-F]+):", more)]
        self.assertGreaterEqual(len(set(addrs)), 132)
        for total in (127, 128, 129, 132):
            with self.subTest(total=total):
                initial = self.gui.bps()
                for addr in addrs[:total - len(initial)]:
                    self.gui.call("SetBreakpoint", target=addr)
                self.assertEqual(len(self.gui.bps()), total)
                self.gui.call("DeleteAllBreakpoints")
                self.assertFalse(self.gui.bps())

        self.stop()
        self.gui.call("LoadBinary", filePath=str(self.fixture))
        eventually(lambda: self.gui.state()["status"] == "PAUSED")
        new_pid = int(self.gui.state()["pid"])
        self.assertNotEqual(new_pid, self.pid)
        tick = self.gui.eval("fixture:qa_tick")
        iteration = self.gui.eval("fixture:qa_iteration")
        self.sw(tick)
        self.gui.run_to(tick)
        self.assertEqual(int.from_bytes(fixture_bytes(new_pid, iteration, 4), "little"), 1)

    def test_rejected_target(self):
        initial = self.gui.bps()
        res = self.gui.result("SetBreakpoint", target="qa_missing_symbol_for_test")
        self.assertEqual(initial, self.gui.bps())
        self.assertTrue(res.get("isError"), f"Unresolvable symbol reported {text(res)!r}")

    def test_run_to_address(self):
        self.sw(self.tick)
        self.gui.run_to(self.tick)
        self.sw(self.after)
        initial = self.gui.bps()
        # An earlier user breakpoint interrupts the run. Its temporary
        # destination is removed, while both user breakpoints remain.
        interrupted = self.gui.result("RunToAddress", address=self.symbol("qa_bulk"), timeoutMs=2000)
        self.assertTrue(interrupted.get("isError"), text(interrupted))
        self.assertEqual(self.gui.address(), self.after)
        self.assertEqual(self.gui.bps(), initial)
        self.assertEqual(self.gui.call("RunToAddress", address=self.tick), f"Paused at 0x{self.tick:X}.")
        self.assertEqual(self.gui.bps(), initial)
        self.gui.call("DisableBreakpoint", address=self.after)
        self.gui.call("DeleteBreakpoint", target=self.after)
        self.assertFalse(any(a == self.after for _, a, _ in self.gui.bps()))
        self.assertEqual(self.gui.call("RunToAddress", address=self.after), f"Paused at 0x{self.after:X}.")
        self.assertEqual(self.gui.address(), self.after)
        self.assertFalse(any(a == self.after for _, a, _ in self.gui.bps()))

    def test_strings_patches_and_dump(self):
        self.sw(self.tick)
        self.gui.run_to(self.tick)
        cell = self.page + 64
        literal = '测"试,{X}'
        for encoding, codec in (("UTF-8", "utf-8"), ("UTF-16", "utf-16-le")):
            encoded = literal.encode(codec)
            self.gui.call("WriteMemToAddress", address=cell, byteString=encoded.hex(" "))
            result = self.gui.call("SearchForStrings", searchText=literal, encoding=encoding)
            self.assertIn(f"0x{cell:X}", result.splitlines())
        self.assertTrue(self.gui.result("SearchForStrings", searchText="x", encoding="bad").get("isError"))
        path = self.local / "data with spaces.bin"
        for size in (1, 10, 16, 22):
            self.gui.call("DumpMemory", address=cell, size=size, filePath=str(path))
            self.assertEqual(path.read_bytes(), fixture_bytes(self.pid, cell, size))
        self.assertTrue(self.gui.result("DumpMemory", address=cell, size=-1, filePath=str(path)).get("isError"))
        before = fixture_bytes(self.pid, cell, 1)
        self.gui.call("Assemble", address=cell, instruction="nop")
        self.assertEqual(fixture_bytes(self.pid, cell, 1), b"\x90")
        self.assertIn(f"0x{cell:X}  {before[0]:02X} -> 90", self.gui.call("GetPatches"))
        self.gui.call("RestorePatches")
        self.assertEqual(fixture_bytes(self.pid, cell, 1), before)
        self.assertEqual(self.gui.call("GetPatches"), "No patches.")

    def test_thread_controls(self):
        self.sw(self.tick)
        self.gui.run_to(self.tick)
        def selected():
            return int(re.search(r"TID=(\d+).*current", self.gui.call("GetThreads"))[1])
        original = selected()
        worker = int.from_bytes(fixture_bytes(self.pid, self.symbol("qa_worker_tid"), 4), "little")
        self.assertNotIn(worker, (0, original))
        self.assertRegex(self.gui.call("GetThreads"), rf"\bTID={worker}\b")
        self.gui.call("SwitchThread", threadId=worker)
        self.assertEqual(selected(), worker)
        self.gui.call("SwitchThread", threadId=original)
        self.assertEqual(selected(), original)
        self.assertTrue(self.gui.result("SwitchThread", threadId=0xffffffff).get("isError"))
        open_thread = winfun(kernel, "OpenThread", wintypes.HANDLE, wintypes.DWORD, wintypes.BOOL, wintypes.DWORD)
        query = winfun(ctypes.WinDLL("ntdll"), "NtQueryInformationThread", wintypes.LONG, wintypes.HANDLE,
                       wintypes.ULONG, ctypes.POINTER(wintypes.ULONG), wintypes.ULONG, ctypes.POINTER(wintypes.ULONG))
        handle = open_thread(0x0040, False, worker)  # THREAD_QUERY_INFORMATION
        self.assertTrue(handle, ctypes.get_last_error())
        self.addCleanup(close_handle, handle)
        def count():
            # TitanEngine briefly suspends threads while the GUI refreshes their
            # register displays. Measure the settled Windows count without changing it.
            value = wintypes.ULONG()
            deadline = time.monotonic() + 3
            last, since = None, 0
            while time.monotonic() < deadline:
                self.assertEqual(query(handle, 35, ctypes.byref(value), ctypes.sizeof(value), None), 0)
                if value.value != last:
                    last, since = value.value, time.monotonic()
                elif time.monotonic() - since >= 0.1:
                    return last
                time.sleep(0.01)
            self.fail(f"ThreadSuspendCount did not stabilize for worker {worker}")
        baseline = count()
        self.gui.call("SuspendThread", threadId=worker)
        self.assertEqual(count(), baseline + 1)
        self.gui.call("ResumeThread", threadId=worker)
        self.assertEqual(count(), baseline)

    def test_stdio(self):
        with contextlib.closing(Client(self.runtime, self.local)) as router:
            names = {t["name"] for t in router.response(router.send("tools/list", {}))["tools"]}
            self.assertEqual(names & BREAKPOINT_TOOLS, {"SetBreakpoint", "ListBreakpoints", "DeleteBreakpoint"})
            self.assertIn("run", names)
            opens = [router.start("open_headless", path=str(self.fixture)) for _ in range(2)]
            sessions = [router.response(i)["structuredContent"] for i in opens]
            self.assertNotEqual(sessions[0]["instance_id"], sessions[1]["instance_id"])
            self.assertNotEqual(sessions[0]["target_pid"], sessions[1]["target_pid"])
            def call(session, name, **args):
                result = router.call(name, instance_id=session["instance_id"], **args)
                self.assertFalse(result.get("isError"), text(result))
                return text(result)

            for _ in range(100):
                pending = [(router.start("GetDebugState", instance_id=s["instance_id"]), s) for s in sessions]
                for request, s in pending:
                    state = text(router.response(request))
                    self.assertIn(f"pid: {s['target_pid']}\n", state)
                    self.assertIn("status: PAUSED", state)
            first, second = sessions
            other_listing = call(second, "ListBreakpoints")
            other_state = call(second, "GetDebugState")
            addr = int(re.search(r"0x([0-9A-F]+)", call(first, "SetBreakpoint", target="fixture:qa_tick"))[1], 16)
            self.assertIn(f"[Normal] 0x{addr:X} ", call(first, "ListBreakpoints"))
            self.assertEqual(call(second, "ListBreakpoints"), other_listing)
            for _ in range(5):
                resumed = call(first, "run", timeoutMs=2500)
                if f"Address: 0x{addr:X} " in resumed:
                    break
            else:
                self.fail(f"Missed fixture:qa_tick at {addr:#x}: {resumed}")
            for count in range(1, 5):
                self.assertIn(f"currentAddress: 0x{addr:X}\n", call(first, "GetDebugState"))
                # These exports have the same relative offsets in both copies of the fixture.
                data = fixture_bytes(first["target_pid"], addr + self.iteration - self.tick, 4)
                self.assertEqual(int.from_bytes(data, "little"), count)
                if count < 4:
                    self.assertIn(f"Address: 0x{addr:X} ", call(first, "run", timeoutMs=2500))
            self.assertEqual(call(second, "GetDebugState"), other_state)
            self.assertTrue(router.call("SetBreakpoint", instance_id=first["instance_id"], target="fixture:missing")["isError"])
            if options.arch == "x32":
                self.assertIn("AddressOutsideTargetArchitecture", text(router.call(
                    "SetBreakpoint", instance_id=first["instance_id"], target="0x100000000")))
            call(first, "DeleteBreakpoint", target=addr)
            self.assertNotIn(f"[Normal] 0x{addr:X} ", call(first, "ListBreakpoints"))
            other_addr = int(re.search(r"0x([0-9A-F]+)", call(second, "SetBreakpoint", target="fixture:qa_after"))[1], 16)
            for _ in range(4):
                if f"Address: 0x{other_addr:X} " in call(second, "run", timeoutMs=2500):
                    break
            else:
                self.fail("The second instance missed its independent breakpoint")
            self.assertEqual(call(first, "ListBreakpoints"), "No breakpoints set.")
            # A target may stop once at the fixture's handled exception before it exits.
            for _ in range(4):
                if "TARGET_EXITED" in call(first, "run", timeoutMs=4500):
                    break
            else:
                self.fail("Natural exit was not reported")
            self.assertIn("StaleInstanceId", text(router.call("GetDebugState", instance_id=first["instance_id"])))
            idle = eventually(lambda: next((s for s in router.instances() if s["host_pid"] == first["host_pid"]
                                            and s["state"] == "NO_TARGET"), None))
            first["instance_id"] = idle["instance_id"]
            for session in sessions:
                self.assertTrue(router.call("close_headless", instance_id=session["instance_id"])["structuredContent"]["closed"])
                self.assertFalse(alive(session["host_pid"]))
                self.assertFalse(alive(session["target_pid"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--zig", required=True)
    parser.add_argument("--arch", choices=["x32", "x64"], required=True)
    options, other = parser.parse_known_args()
    unittest.main(argv=[__file__, *other], verbosity=2)
