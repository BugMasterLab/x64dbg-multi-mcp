"""Launch test GUIs and inspect window ownership on Windows desktops."""

import contextlib
import ctypes
from ctypes import wintypes as w
import os
from pathlib import Path
import secrets
import subprocess
import time


class StartupInfo(ctypes.Structure):
    _fields_ = [
        ("cb", w.DWORD), ("lpReserved", w.LPWSTR), ("lpDesktop", w.LPWSTR), ("lpTitle", w.LPWSTR),
        ("dwX", w.DWORD), ("dwY", w.DWORD), ("dwXSize", w.DWORD), ("dwYSize", w.DWORD),
        ("dwXCountChars", w.DWORD), ("dwYCountChars", w.DWORD), ("dwFillAttribute", w.DWORD),
        ("dwFlags", w.DWORD), ("wShowWindow", w.WORD), ("cbReserved2", w.WORD),
        ("lpReserved2", ctypes.c_void_p), ("hStdInput", w.HANDLE), ("hStdOutput", w.HANDLE), ("hStdError", w.HANDLE),
    ]


class ProcessInfo(ctypes.Structure):
    _fields_ = [("process", w.HANDLE), ("thread", w.HANDLE), ("pid", w.DWORD), ("tid", w.DWORD)]


def winfun(dll, name, returns, *args):
    fn = getattr(dll, name)
    fn.argtypes = args
    fn.restype = returns
    return fn


user = ctypes.WinDLL("user32", use_last_error=True)
kernel = ctypes.WinDLL("kernel32", use_last_error=True)
create_desktop = winfun(user, "CreateDesktopW", w.HANDLE, w.LPCWSTR, ctypes.c_void_p, ctypes.c_void_p,
                        w.DWORD, w.DWORD, ctypes.c_void_p)
open_desktop = winfun(user, "OpenDesktopW", w.HANDLE, w.LPCWSTR, w.DWORD, w.BOOL, w.DWORD)
close_desktop = winfun(user, "CloseDesktop", w.BOOL, w.HANDLE)
get_thread_desktop = winfun(user, "GetThreadDesktop", w.HANDLE, w.DWORD)
object_info = winfun(user, "GetUserObjectInformationW", w.BOOL, w.HANDLE, ctypes.c_int, ctypes.c_void_p,
                     w.DWORD, ctypes.POINTER(w.DWORD))
window_callback = ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
enum_windows = winfun(user, "EnumDesktopWindows", w.BOOL, w.HANDLE, window_callback, w.LPARAM)
window_pid = winfun(user, "GetWindowThreadProcessId", w.DWORD, w.HWND, ctypes.POINTER(w.DWORD))
is_visible = winfun(user, "IsWindowVisible", w.BOOL, w.HWND)
current_thread = winfun(kernel, "GetCurrentThreadId", w.DWORD)
create_process = winfun(kernel, "CreateProcessW", w.BOOL, w.LPCWSTR, w.LPWSTR, ctypes.c_void_p, ctypes.c_void_p,
                        w.BOOL, w.DWORD, ctypes.c_void_p, w.LPCWSTR, ctypes.POINTER(StartupInfo),
                        ctypes.POINTER(ProcessInfo))
wait_process = winfun(kernel, "WaitForSingleObject", w.DWORD, w.HANDLE, w.DWORD)
terminate_process = winfun(kernel, "TerminateProcess", w.BOOL, w.HANDLE, w.UINT)
close_handle = winfun(kernel, "CloseHandle", w.BOOL, w.HANDLE)


@contextlib.contextmanager
def read_desktop(name):
    handle = open_desktop(name, 0, False, 0x0001)  # DESKTOP_READOBJECTS
    if not handle:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        yield handle
    finally:
        close_desktop(handle)


def desktop_name(desk):
    buf, used = ctypes.create_unicode_buffer(256), w.DWORD()
    if not object_info(desk, 2, buf, ctypes.sizeof(buf), ctypes.byref(used)):
        raise ctypes.WinError(ctypes.get_last_error())
    return buf.value


def visible_pids(desk):
    result = set()

    @window_callback
    def visit(hwnd, _):
        if is_visible(hwnd):
            pid = w.DWORD()
            window_pid(hwnd, ctypes.byref(pid))
            result.add(pid.value)
        return True

    ctypes.set_last_error(0)
    if not enum_windows(desk, visit, 0):
        # An empty desktop can return FALSE without setting an error.
        error = ctypes.get_last_error()
        if error:
            raise ctypes.WinError(error)
    return result


class TestGui:
    def __init__(self, executable, profile, local):
        arguments = [str(executable)]
        if profile is not None:
            profile.mkdir()
            # x64dbg otherwise waits in its modal release notes dialog on each fresh profile.
            ini = profile / (Path(executable).stem + ".ini")
            ini.write_text(f"[Gui]\nReleaseNotesEpoch={int(time.time()):X}\n", encoding="ascii")
            arguments.extend(["-userdir", str(profile)])
        self.name = "x64dbg-test-" + secrets.token_hex(12)
        # DESKTOP_CREATEWINDOW | DESKTOP_READOBJECTS for window enumeration.
        self.desktop = create_desktop(self.name, None, None, 0, 0x0003, None)
        if not self.desktop:
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            startup = StartupInfo(cb=ctypes.sizeof(StartupInfo), lpDesktop=self.name)
            info = ProcessInfo()
            args = subprocess.list2cmdline(arguments)
            env = dict(os.environ, LOCALAPPDATA=str(local))
            block = "\0".join(f"{key}={env[key]}" for key in sorted(env, key=str.casefold)) + "\0"
            flags = subprocess.CREATE_NO_WINDOW | 0x400  # CREATE_UNICODE_ENVIRONMENT
            if not create_process(str(executable), ctypes.create_unicode_buffer(args), None, None, False, flags,
                                  ctypes.create_unicode_buffer(block), str(Path(executable).parent),
                                  ctypes.byref(startup), ctypes.byref(info)):
                raise ctypes.WinError(ctypes.get_last_error())
            close_handle(info.thread)
            self.handle, self.pid = info.process, info.pid
        except BaseException:
            close_desktop(self.desktop)
            raise

    def alive(self):
        status = wait_process(self.handle, 0)
        if status == 0xFFFFFFFF:  # WAIT_FAILED
            raise ctypes.WinError(ctypes.get_last_error())
        return status == 258  # WAIT_TIMEOUT

    def close(self):
        try:
            terminate_error = 0
            if self.alive() and not terminate_process(self.handle, 0):
                # A debugger can already be terminating this process. Its original
                # handle becomes signaled once Windows finishes the exit.
                terminate_error = ctypes.get_last_error()
                if terminate_error != 5:  # ERROR_ACCESS_DENIED
                    raise ctypes.WinError(terminate_error)
            status = wait_process(self.handle, 8000)
            if status == 0xFFFFFFFF:
                raise ctypes.WinError(ctypes.get_last_error())
            if status != 0:
                if terminate_error:
                    raise ctypes.WinError(terminate_error)
                raise TimeoutError("Test GUI did not exit")
        finally:
            close_handle(self.handle)
            close_desktop(self.desktop)
