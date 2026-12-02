"""Assemble the Windows distribution and its matching x64dbg source archive."""

import argparse
import hashlib
from pathlib import Path
import re
import subprocess
from zipfile import ZIP_DEFLATED, ZipFile


PROJECT = Path(__file__).resolve().parents[1]
MCP_BINARIES = (
    "x64dbg-mcp-router.exe",
    "x32/plugins/x64dbg-MCP-Server.dp32",
    "x64/plugins/x64dbg-MCP-Server.dp64",
)


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args])


def copy_tracked_sources(archive, repo, prefix):
    paths = git(repo, "ls-files", "--recurse-submodules", "-z")
    for name in paths.decode("utf-8").split("\0"):
        if name:
            archive.write(repo / name, f"{prefix}/{name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("engine", "translations", "runtime", "dist", "out"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    parser.add_argument("--tag", help="Release tag to check against the package version")
    args = parser.parse_args()
    manifest = (PROJECT / "build.zig.zon").read_text(encoding="utf-8")
    version = re.search(r'(?m)^\s*\.version = "(\d+\.\d+\.\d+)",$', manifest)[1]
    tag = f"v{version}"
    if args.tag and args.tag != tag:
        parser.error(f"tag {args.tag!r} differs from package version {tag!r}")

    patch = PROJECT / "patches/x64dbg-breakpoint-list.patch"
    git(args.engine, "apply", "--reverse", "--check", str(patch))
    submodules = git(args.engine, "submodule", "status", "--recursive").decode()
    if not submodules or any(not line.startswith(" ") for line in submodules.splitlines()):
        raise ValueError("Initialize the x64dbg submodules at their recorded revisions")
    for arch in ("x32", "x64"):
        for name in ("headless.exe", f"{arch}dbg.dll", f"{arch}dbg.exe", "platforms/qwindows.dll"):
            if not (args.runtime / arch / name).is_file():
                raise FileNotFoundError(args.runtime / arch / name)
    if not (args.runtime / "translations/x64dbg_zh_CN.qm").is_file():
        raise FileNotFoundError("Chinese GUI translation is missing")
    runtime_files = sorted(path for path in args.runtime.rglob("*") if path.is_file())
    for path in runtime_files:
        if (path.name.lower() in {"mcp_config.json", "x32dbg.ini", "x64dbg.ini", "x96dbg.ini"}
                or path.suffix.lower() in {".dd32", ".dd64", ".dmp", ".log"}):
            raise ValueError(f"Expected a clean upstream release directory, found {path.name}")

    commit = git(PROJECT, "rev-parse", "HEAD").decode().strip()
    engine = git(args.engine, "rev-parse", "HEAD").decode().strip()
    translations = git(args.translations, "rev-parse", "HEAD").decode().strip()
    provenance = (
        f"x64dbg Multi MCP {tag}\nhttps://github.com/BugMasterLab/x64dbg-multi-mcp/commit/{commit}\n\n"
        f"x64dbg\nhttps://github.com/x64dbg/x64dbg/commit/{engine}\n"
        f"Applied patch: patches/{patch.name}\nSubmodules:\n{submodules}\n"
        f"Translations\nhttps://github.com/x64dbg/translations/commit/{translations}\n\n"
        "Qt 5.12.12 sources\nhttps://download.qt.io/archive/qt/5.12/5.12.12/single/\n"
    )
    args.out.mkdir(parents=True, exist_ok=True)
    portable = args.out / f"x64dbg-multi-mcp-{tag}-windows-x64.zip"
    source = args.out / f"x64dbg-patched-source-{tag}.zip"
    with ZipFile(portable, "w", ZIP_DEFLATED) as z:
        for path in runtime_files:
            relative = path.relative_to(args.runtime).as_posix()
            if relative not in MCP_BINARIES:
                z.write(path, relative)
        for relative in MCP_BINARIES:
            z.write(args.dist / relative, relative)
        z.write(PROJECT / "README.md", "README.md")
        z.write(PROJECT / "LICENSE", "LICENSE")
        z.write(patch, f"patches/{patch.name}")
        z.write(args.engine / "LICENSE", "licenses/x64dbg.txt")
        for name, directory in (("btparser", "src/dbg/btparser"), ("TitanEngine", "src/third_party/TitanEngine"),
                                ("GleeBug", "src/third_party/GleeBug")):
            z.write(args.engine / directory / "LICENSE", f"licenses/{name}.txt")
        z.write(PROJECT / "packaging/Qt-LGPL-3.0.txt", "licenses/Qt-LGPL-3.0.txt")
        z.writestr("SOURCES.txt", provenance)
    with ZipFile(source, "w", ZIP_DEFLATED) as z:
        copy_tracked_sources(z, args.engine, "x64dbg")
        copy_tracked_sources(z, args.translations, "translations")
        z.write(patch, f"patches/{patch.name}")
        z.writestr("SOURCES.txt", provenance)
    with (args.out / "SHA256SUMS.txt").open("w", encoding="ascii", newline="\n") as sums:
        for archive in (portable, source):
            with archive.open("rb") as stream:
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
            sums.write(f"{digest}  {archive.name}\n")
            print(f"{archive.name}  {digest}")


if __name__ == "__main__":
    main()
