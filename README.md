# x64dbg Multi MCP

在 64 位 Windows 上，通过一个本地 MCP 服务同时调试多个 x86 或 x64 程序。每个无头会话使用独立桌面，调试器和目标程序的窗口都留在该桌面。便携包包含路由器、两个架构的插件和配套的 x64dbg。

[下载 Windows 便携包](https://github.com/BugMasterLab/x64dbg-multi-mcp/releases/latest) · [中文部署指南](#deployment) · [工具列表](#tools) · [从源码构建](#building) · [发布工作流](#release)

x64dbg-MCP Server connects an MCP client to x32dbg and x64dbg. One native Windows stdio router discovers GUI instances and opens independent headless sessions. The GUI plugin also provides its standalone HTTP and SSE interface.


## Features

- Select a GUI or headless target by `instance_id`, including two sessions debugging the same executable.
- Set, list and delete software breakpoints, resume a target, and inspect its registers, disassembly and events. A pending wait in one session allows calls in another.
- Build the x64 Windows router and both plugin architectures with Zig. The installed tools use the native x64dbg runtime.
- Use the GUI's standalone HTTP or SSE interface for the full debugger tool set.


<a id="install"></a>

## Deployment

### 1. 下载并解压

在 64 位 Windows 上打开 [Releases](https://github.com/BugMasterLab/x64dbg-multi-mcp/releases/latest)。日常使用下载 `x64dbg-multi-mcp-v版本号-windows-x64.zip`。同一包支持 32 位和 64 位目标。`SHA256SUMS.txt` 提供校验值，`x64dbg-patched-source-v版本号.zip` 提供本版调试器和翻译的构建源码。运行便携包只需要解压，无需安装编译器。

也可以在 **PowerShell** 中运行以下命令。它会下载当前发行版，先核对 SHA-256，再解压到当前用户目录下以版本号命名的文件夹。

```powershell
$repo = 'BugMasterLab/x64dbg-multi-mcp'
$release = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest"
$tag = $release.tag_name
$name = "x64dbg-multi-mcp-$tag-windows-x64.zip"
$download = Join-Path $env:TEMP $name
$asset = $release.assets | Where-Object name -eq $name
$checks = $release.assets | Where-Object name -eq 'SHA256SUMS.txt'
$headers = @{ Accept = 'application/octet-stream'; 'X-GitHub-Api-Version' = '2022-11-28' }
Invoke-WebRequest -Uri $asset.url -Headers $headers -OutFile $download -UseBasicParsing
$sums = (Invoke-WebRequest -Uri $checks.url -Headers $headers -UseBasicParsing).Content
if ($sums -is [byte[]]) { $sums = [Text.Encoding]::ASCII.GetString($sums) }
$line = $sums -split '\r?\n' | Where-Object { $_.EndsWith("  $name") }
if (!$line -or (Get-FileHash $download -Algorithm SHA256).Hash -ne ($line -split '  ')[0]) {
    throw "文件校验失败，请重新下载 $name"
}
$install = Join-Path $env:LOCALAPPDATA "Programs\x64dbg-multi-mcp\$tag"
Expand-Archive -LiteralPath $download -DestinationPath $install
$router = (Resolve-Path (Join-Path $install 'x64dbg-mcp-router.exe')).Path
$router
```

手工解压时也请保留目录结构。根目录包含 `x64dbg-mcp-router.exe` 和 `x96dbg.exe`。`x32\`、`x64\` 各自包含 `headless.exe`、调试引擎、GUI 程序和插件。插件路径分别是 `x32\plugins\x64dbg-MCP-Server.dp32` 和 `x64\plugins\x64dbg-MCP-Server.dp64`。

### 2. 把路由器接入 MCP 客户端

**Codex** 用户可以接着在同一个 PowerShell 中运行以下两条命令。手工解压的用户先将 `$router` 赋值为自己解压出的路由器完整路径。

```powershell
codex mcp add x64dbg -- "$router"
codex mcp get x64dbg
```

确认输出显示 `stdio`，且 `command` 指向刚解压的 EXE。打开新的 Codex 会话，然后让它“用 x64dbg 列出调试实例”。首次返回 `{"instances":[]}` 表示连接成功，当前没有打开的目标。

**其他支持 stdio 的客户端**可以使用下面的 JSON。将 `command` 改为实际绝对路径，保存配置并重新连接。客户端会自行启动路由器。若单独放置路由器，可添加 `args` 指向同时包含 `x32` 和 `x64` 的运行时根目录，见 [stdio 参数](#local-stdio-router)。

```json
{
  "mcpServers": {
    "x64dbg": {
      "type": "stdio",
      "command": "C:\\Tools\\x64dbg-multi-mcp\\x64dbg-mcp-router.exe"
    }
  }
}
```

### 3. 用计算器和记事本验证双开

可以直接在客户端输入下面这句话。将 `C:\Windows` 换成机器上实际的 Windows 目录。

> 用 x64dbg 同时无头打开 `C:\Windows\System32\calc.exe` 和 `C:\Windows\System32\notepad.exe`。列出各自的实例 ID、PID 和暂停地址。对记事本单步一次，再读取两个会话的状态，最后关闭这两个会话。

客户端会为每个绝对路径调用一次 `open_headless`。成功时应得到两个不同的 `instance_id` 和 `target_pid`，初始状态均为 `PAUSED`。随后按各自的 ID 调用 `GetDebugState`、`StepOver` 或 `ListBreakpoints`。`close_headless` 关闭当前客户端创建的指定会话。stdio 连接退出时，路由器也会回收其余自有会话。

### 4. 使用 GUI 的高级断点

无头 stdio 接口提供 **16 项工具**，支持设置、列出和删除普通软件断点。硬件、内存、条件和异常断点通过 GUI 插件的 **80 项 HTTP/SSE 工具**使用。

1. 双击 `x64\x64dbg.exe` 或 `x32\x32dbg.exe`，在 **Plugins → x64dbg-MCP Server → Configure standalone HTTP...** 中确认回环地址 `127.0.0.1` 并复制令牌。
2. 点击 **Start standalone HTTP server**。默认端口是 x64 的 `9094` 和 x32 的 `9095`。同时启动同一架构的两个独立 HTTP 服务时，为第二个选择另一个端口。
3. 在客户端新增 HTTP 连接，地址填 `http://127.0.0.1:9094/` 或 `http://127.0.0.1:9095/`，请求头填 `Authorization: Bearer 实际令牌`。SSE 客户端使用同一地址下的 `/sse`。完整配置见 [HTTP/SSE 示例](#standalone-http-and-sse)。

### 故障排查与升级

| 现象 | 处理方法 |
| --- | --- |
| `HeadlessHostMissing` 或 `InstancePluginMissing` | 检查目标架构对应的 `headless.exe` 及 `plugins\` 文件。重新完整解压便携包，核对 `--x64dbg-dir` 指向的目录。 |
| `InstanceIdRequired` 或 `StaleInstanceId` | 调用 `list_instances`，取目标当前的 `instance_id` 并传给下一次调用。切换目标或目标退出后，ID 会改变。 |
| `FirstPauseTimedOut` | 打开失败响应中的 `Host log`，核对目标路径、架构及宿主启动错误。运行日志保存在 `%LOCALAPPDATA%\x64dbg-multi-mcp\logs`。 |
| HTTP 返回 `401` | 重新复制对应 GUI 实例的令牌，并更新客户端的 `Authorization` 请求头。 |
| 更新版本 | 解压到新目录，关闭旧的调试会话，将客户端的 `command` 指向新版，再用上面的双开示例验证。旧版本目录可以保留作回退。 |
| 移除 Codex 登记 | 关闭调试会话，执行 `codex mcp remove x64dbg`。手工配置的客户端可删除相应 MCP 条目。 |

### Build the matching engine DLLs

In an x64dbg source checkout with its submodules, check out `f3d3994e8e66f5ea9b605b831253209a522934d0` and run `git submodule update --init --recursive`. Apply this project's [breakpoint list patch](patches/x64dbg-breakpoint-list.patch) with `git apply` from the x64dbg source root.

For a custom installation, run the following commands in an x64 Visual Studio Developer PowerShell, then repeat in an x86 Developer PowerShell with `build-x32` as the build directory. The portable release already contains both engines.

```powershell
cmake -S . -B build-x64 -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_UNITY_BUILD=ON -DCMAKE_UNITY_BUILD_BATCH_SIZE=6
cmake --build build-x64 --target dbg
```

Copy `bin/x64/x64dbg.dll` to the extracted distribution's `x64/` directory and `bin/x32/x32dbg.dll` to `x32/`. The patch changes the way the engine enumerates existing breakpoints for the GUI. It preserves the identifiers that the debugger assigned when it recorded each breakpoint.


## Usage

### Local stdio router

Set `command` to the installed router's absolute path in your MCP client configuration.

```json
{
  "mcpServers": {
    "x64dbg": {
      "type": "stdio",
      "command": "C:\\Tools\\x64dbg\\release\\x64dbg-mcp-router.exe"
    }
  }
}
```

If you keep the router elsewhere, add `"args": ["--x64dbg-dir", "C:\\Tools\\x64dbg\\release"]`. The plugin files still belong in the matching `plugins/` directories.

The router starts without opening a console. Each `open_headless` session gets a private Windows desktop where the debugger and its target can create windows. To interact with a target's windows yourself, open it in the debugger GUI and select its `instance_id`.

| Tool | Arguments | Result |
| --- | --- | --- |
| `list_instances` | `{}` | Reachable targets with ID, path, architecture, state, host PID, target PID and ownership |
| `open_headless` | `{"path":"C:\\work\\sample.exe"}` | A new x32 or x64 session at its first pause, its ID and its host log path |
| `close_headless` | `{"instance_id":"<returned ID>"}` | Closes a headless host created by this router |

Pass the returned `instance_id` to the following tools. You can omit it when exactly one host is registered. Loading a different executable or ending a target changes its ID. Call `list_instances` again when a tool returns `StaleInstanceId`.

| Tool | Arguments in addition to `instance_id` |
| --- | --- |
| `SetBreakpoint`, `DeleteBreakpoint` | `target` accepts a JSON integer, hex string, `cip`, or `module:export` such as `fixture:qa_tick` |
| `ListBreakpoints` | None |
| `run` | Optional `timeoutMs` from 100 to 120000, default 30000. Returns the address of the next pause, `TARGET_EXITED`, or `TIMEOUT` |
| `GetDebugState`, `GetCurrentAddress`, `GetAllRegisters`, `StepInto`, `StepOver` | None |
| `Disassemble` | Optional `address` and `count` |
| `GetEventLog` | Optional `count` |
| `WaitForEvent`, `WaitForPause` | Optional `timeoutMs` |

For example, call `open_headless` twice with the same path. Send `Disassemble` with `{"instance_id":"<first ID>","count":3}` and `GetAllRegisters` with `{"instance_id":"<second ID>"}`. `WaitForEvent` consumes queued events. `list_instances` and status queries leave them available.

Closing the stdio connection releases the headless sessions owned by that client. Manually opened GUI instances and sessions owned by other clients keep running. Each headless process has its own x64dbg user directory. The router removes it when the session closes and retains the host output in `%LOCALAPPDATA%\x64dbg-multi-mcp\logs`.

### Standalone HTTP and SSE

In the GUI select **Plugins > x64dbg-MCP Server > Start standalone HTTP server**. The default loopback ports are 9094 for x64 and 9095 for x32. Use **Configure standalone HTTP...** to copy the bearer token or enable automatic startup. Existing saved startup settings are honored.

```json
{
  "mcpServers": {
    "x64dbg": {
      "type": "http",
      "url": "http://localhost:9094/",
      "headers": {
        "Authorization": "Bearer YOUR_TOKEN_HERE"
      }
    }
  }
}
```

For an SSE client, use `"type": "sse"` and append `/sse` to the server URL.

**Example — AI-assisted reverse engineering session:**
```
You:    Load calc.exe and break at the entry point
AI: [calls LoadBinary, SetBreakpoint, run, WaitForPause]
        Loaded calc.exe, hit breakpoint at 0x7FF7A1234000 in calc.exe

You:    What are the current registers?
AI: [calls GetAllRegisters]
        RAX: 0x0, RCX: 0x7FF7A1234000, RDX: 0x1, ...

You:    Read 64 bytes at the current instruction pointer
AI: [calls ReadMemory]
        48 83 EC 28 E8 12 34 00 00 ...

You:    Step over the next 3 instructions and show me the stack
AI: [calls StepOver x3, GetCallStack]
        Stepped to 0x7FF7A1234010, call stack: ...
```


## Tools

The following 80 tools belong to the standalone HTTP and SSE interface. The stdio router's 16 tools are listed under **Local stdio router**.

### Always available
| Tool | Description |
|------|-------------|
| `GetDebugState` | Current debugger state, PID, instruction pointer |
| `LoadBinary` | Load an executable into the debugger |
| `ExecuteDebuggerCommand` | Run any x64dbg command |
| `ListCommandsByCategory` | List available MCP tools |
| `SearchForStrings` | Search for literal UTF-8 or UTF-16 text and return matching addresses |
| `GetEventLog` | Last N debugger events (exceptions, breakpoints, DLL loads) |
| `ClearEventLog` | Clear the event log |
| `EvalExpression` | Evaluate any x64dbg expression (address, register, arithmetic) |
| `AttachProcess` | Attach to a running process by PID |
| `Echo` | Echo input back |
| `WaitForEvent` | Long-poll for debugger events (breakpoint, pause, resume, exception) |

### Requires active debug session
| Tool | Description |
|------|-------------|
| `GetCurrentAddress` | Current EIP/RIP with label and comment |
| `Disassemble` | Disassemble N instructions at an address |
| `DisassembleFunction` | Disassemble an entire function by boundaries |
| `ReadMemory` | Hex dump of process memory |
| `WaitForPause` | Block until target pauses |
| `run` | Resume execution (F9) |
| `StepInto` | Single-step into calls (F7) |
| `StepOver` | Step over calls (F8) |
| `StepOut` | Run until return (Ctrl+F9) |
| `PauseDebug` | Pause the target (F12) |
| `StopDebug` | Terminate debug session |
| `RestartDebug` | Restart debug session |
| `SetBreakpoint` | Set INT3 breakpoint at address/symbol |
| `SetHardwareBreakpoint` | Set hardware breakpoint (DR0-DR3, read/write/execute) |
| `SetConditionalBreakpoint` | Set breakpoint with condition expression and optional log |
| `EnableBreakpoint` | Enable a breakpoint at a given address |
| `DisableBreakpoint` | Disable a breakpoint without deleting it |
| `ToggleBreakpoint` | Toggle a breakpoint between enabled and disabled |
| `DeleteBreakpoint` | Remove a breakpoint |
| `DeleteAllBreakpoints` | Remove all breakpoints (normal, hardware, memory) |
| `ResetHitCount` | Reset a breakpoint's hit counter to zero |
| `ListBreakpoints` | List all active breakpoints |
| `GetAllRegisters` | Dump all general-purpose registers |
| `SetRegister` | Set a CPU register value |
| `GetCallStack` | Current thread call stack |
| `GetThreads` | List all threads with IDs and instruction pointers |
| `SwitchThread` | Switch active thread context |
| `SuspendThread` | Suspend a thread by its thread ID |
| `ResumeThread` | Resume a suspended thread |
| `ListModules` | List loaded modules with base addresses and sizes |
| `GetMemoryMap` | Memory regions with addresses, sizes, and protection |
| `GetDumpableRegions` | List committed, readable memory regions |
| `AllocateMemory` | Allocate memory in the target process |
| `FreeMemory` | Free allocated memory in the target process |
| `WriteMemToAddress` | Patch memory with hex bytes |
| `RestorePatches` | Restore all patches to original bytes |
| `Assemble` | Assemble an instruction at an address |
| `CommentOrLabelAtAddress` | Add comment/label in disassembly |
| `SetBookmark` | Set a bookmark at an address |
| `DeleteBookmark` | Delete a bookmark |
| `ListBookmarks` | List all bookmarks |
| `GetImports` | Show module import table |
| `GetExports` | Show module export table |
| `SearchSymbols` | Search for symbols matching a pattern |
| `ListSymbols` | List exported symbols of a module |
| `GetPatches` | Return patch addresses, original bytes and replacement bytes in the response |
| `FindPattern` | Scan module memory for byte pattern with ?? wildcards |
| `GetStrings` | Extract ASCII strings from a module's memory |
| `GetReferences` | Find CALL/JMP xrefs to a target address |
| `GetFunctions` | List analyzed functions with addresses and labels |
| `AnalyzeModule` | PE structure analysis: sections, EP, image size |
| `DetectOEP` | Detect Original Entry Point for packed executables |
| `DumpMemory` | Save memory region to file on disk |
| `DumpModule` | Dump an entire module to a file |
| `RunToAddress` | Run until hitting a specific address |
| `TraceInto` | Step N instructions recording address + disassembly |
| `FollowPointer` | Dereference pointer chain N levels deep |
| `WatchExpressions` | Evaluate multiple expressions in one call |
| `GetSEHChain` | Walk Structured Exception Handler chain (x32) |
| `GetPEB` | Read Process Environment Block fields |
| `GetArguments` | Read function arguments from stack/registers |
| `SetMemoryBreakpoint` | Set memory breakpoint (read/write/execute) |
| `SetExceptionBreakpoint` | Configure exception breakpoint (break or ignore, first/second/all chance) |
| `DeleteExceptionBreakpoint` | Delete an exception breakpoint |
| `AnalyzeCode` | Run code analysis (function, module, or control flow) |
| `TraceOver` | Trace N instructions stepping over calls |
| `SetBreakpointCommand` | Set a command to execute when a breakpoint is hit |
| `SetBreakpointFastResume` | Enable/disable fast resume (auto-continue) on a breakpoint |
| `SaveDatabase` | Save the x64dbg database (.dd64/.dd32) |


## Configuration

Go to **Plugins > x64dbg-MCP Server > Configure standalone HTTP...** to change its bind address, port, automatic startup and auth token.

- `0.0.0.0` — listen on all interfaces (for WSL/remote access)
- `127.0.0.1` — local-only access

### Authentication

A Bearer token is auto-generated on first run and required on every request. The MCP server has full debugger control and can read/write process memory — all requests without a valid token receive `401 Unauthorized`. Click **Generate** in the config dialog to rotate the token, or **Copy** to copy it to clipboard. Clients must include the token as an `Authorization: Bearer <token>` header.

Changes take effect immediately — the server auto-restarts on save. Config is persisted to `mcp_config.json` next to the x64dbg executable.


## Building

The build and CI use Zig 0.14.0.

```console
zig build -Doptimize=ReleaseSafe --prefix dist
zig build test
```

The install prefix mirrors the x64dbg release directory.

```
dist/
├── x64dbg-mcp-router.exe
├── x32/
│   └── plugins/
│       └── x64dbg-MCP-Server.dp32
└── x64/
    └── plugins/
        └── x64dbg-MCP-Server.dp64
```

To run the end-to-end suite on Windows, provide an extracted x64dbg distribution and Python 3. The suite copies the runtime into a temporary directory, compiles its own x32/x64 test programs and uses an isolated instance registry. It runs the test GUI on a private desktop, marks release notes as read in its temporary profile and verifies where each windowed target appears.

```powershell
zig build test-integration -Doptimize=ReleaseSafe --prefix dist "-Dx64dbg-dir=C:\Tools\x64dbg\release"
```

To exercise the standalone plugin's breakpoints, point the stress suite at a release directory with the built router and both plugins installed. It uses a temporary copy for each run.

```powershell
foreach ($arch in 'x32','x64') {
    python tests/breakpoint_stress.py --arch $arch --runtime 'C:\Tools\x64dbg\release' --zig zig
}
```

## Release

维护者先在 `build.zig.zon` 设置版本号，提交并推送到 `main`。打开 **Actions → Windows release → Run workflow**，选择 `main`，在 `release_tag` 填入与清单一致的标签，例如 `v2.0.0`。留空可只构建、测试并下载 Actions 工件。推送同名格式的 Git 标签也可以触发发布。

工作流从固定版本的 x64dbg 和翻译源码开始，分别构建 x86 和 x64 引擎，应用仓库内的断点修复，并用 Zig 0.14.0 构建路由器和插件。随后校验压缩包、解压运行双架构断点测试和八会话集成测试。全部通过后，发布作业把经测试的同一份 ZIP、配套引擎源码和 `SHA256SUMS.txt` 上传到 GitHub Release。源码版本和子模块版本记录在包内的 `SOURCES.txt`。[发布工作流](.github/workflows/release.yml)


## Project Structure

```
├── build.zig                     # build config — x32 + x64 cross-compilation
├── build.zig.zon                 # package manifest
└── src/
    ├── main.zig                  # plugin entry point, menu, callbacks
    ├── instances.zig             # registry files, identities and wire protocol
    ├── router.zig                # concurrent stdio MCP server
    ├── router/                   # instance discovery and headless process ownership
    ├── core/
    │   ├── bridge.zig            # x64dbg SDK bindings (runtime-resolved)
    │   ├── config.zig            # Win32 config dialog and persistence
    │   ├── instance_server.zig   # authenticated per-host loopback listener
    │   └── mcp_server.zig        # HTTP server and JSON-RPC dispatch
    ├── mcp/
    │   ├── json.zig              # JSON writer and parser helpers
    │   ├── routed.zig            # routed tool schemas and argument validation
    │   └── tools.zig             # MCP tool definitions and handlers
    └── resources/
        └── icons.zig             # embedded PNG icon data
```


## How It Works

On startup the plugin binds an ephemeral loopback port and atomically registers the host PID, creation time, port and per-host credential under `%LOCALAPPDATA%\x64dbg-multi-mcp\instances`. The router authenticates requests to that host. A target generation in each ID changes when the host opens or stops a target. Discovery probes leave the event queue available for `WaitForEvent`.

`open_headless` reads the PE machine type, starts the matching `headless.exe` and waits for the plugin to report the target's first pause. Each child inherits its own input pipe and log file. On stdio shutdown the router sends `exit` to all owned hosts before waiting for them under a shared deadline. The plugin reads instructions directly from the debugger engine in both GUI and headless sessions.


---

## Disclaimer

> This tool is intended for legitimate reverse engineering, malware analysis, security research, and educational purposes only. It provides full debugger control over running processes — including memory read/write, code execution, and process manipulation — over a network interface.
>
> By using this software, you accept full responsibility for how it is used. The author is not liable for any misuse, damage, or legal consequences resulting from the use of this tool. Always ensure you have proper authorization before debugging or analyzing any software.
>
> Do not expose the MCP server to untrusted networks. While Bearer token authentication is enforced, the server communicates over unencrypted HTTP.


---

### License

The MCP router and plugin use the [MIT license](./LICENSE). The portable runtime includes x64dbg and third-party components under their respective licenses. `licenses/` and `SOURCES.txt` in the Windows ZIP identify them.

Based on [duty1g/x64dbg-mcp-server](https://github.com/duty1g/x64dbg-mcp-server). The original project history and attribution are preserved.
