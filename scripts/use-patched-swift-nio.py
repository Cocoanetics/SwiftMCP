#!/usr/bin/env python3
"""Make a Windows checkout build with a swift-nio that has the WSAPoll fix.

swift-nio 2.106.1 can pass a closed socket to `WSAPoll` on Windows, which ends the
process (SwiftMCP #468). Until a release has the fix (apple/swift-nio#3706), this
script gives one root package the reviewed commit below: 2.106.1 plus that fix.

It is opt-in and changes nothing in `Package.swift`. It keeps the commit in a local
repository under the package's `.swiftpm`, tagged with the version it is based on, and
sets a SwiftPM mirror for that one package. The mirror has no other version, so
resolution fails rather than falling back to an unpatched swift-nio.

    python scripts/use-patched-swift-nio.py [--package-path DIR]           set up and verify
    python scripts/use-patched-swift-nio.py [--package-path DIR] --verify  verify only
    python scripts/use-patched-swift-nio.py [--package-path DIR] --remove  undo

docs/windows-swift-nio.md says when to delete this.
"""
import argparse
import json
import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path

SOURCE = "https://github.com/Cocoanetics/swift-nio.git"
REVISION = "6a23dd095b82511c483a7eb377e87b090103bc11"
BASE_VERSION = "2.106.1"
# SwiftPM matches mirrors by the exact text, and packages write the URL both ways.
ORIGINALS = ["https://github.com/apple/swift-nio.git", "https://github.com/apple/swift-nio"]


def run(*command, cwd=None):
    subprocess.run([str(part) for part in command], cwd=cwd, check=True)


def output(*command, cwd=None):
    return subprocess.check_output([str(part) for part in command], cwd=cwd, text=True).strip()


def mirror_path(package):
    # The last component has to stay "swift-nio": SwiftPM takes the identity from it.
    return package / ".swiftpm" / "patched" / REVISION / "swift-nio"


def configured_mirrors(package):
    file = package / ".swiftpm" / "configuration" / "mirrors.json"
    if not file.exists():
        return {}
    entries = json.loads(file.read_text(encoding="utf-8"))["object"]
    return {entry["original"]: entry["mirror"] for entry in entries}


def set_excluded(package, excluded):
    """Keep what only makes sense on this machine out of the package's Git, or stop doing so.

    A committed mirror would send every other checkout to a path it doesn't have.
    """
    inside = subprocess.run(["git", "rev-parse", "--show-prefix"], cwd=package, capture_output=True, text=True)
    if inside.returncode != 0:
        return
    prefix = "".join("\\" + character if character in "\\*?[" else character for character in inside.stdout.strip())
    lines = [f"/{prefix}.swiftpm/configuration/mirrors.json", f"/{prefix}.swiftpm/patched/"]

    file = package / output("git", "rev-parse", "--git-path", "info/exclude", cwd=package)
    existing = file.read_text(encoding="utf-8").splitlines() if file.exists() else []
    kept = [line for line in existing if line not in lines]
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text("".join(line + "\n" for line in kept + (lines if excluded else [])), encoding="utf-8")

    if excluded and output("git", "ls-files", ".swiftpm/configuration/mirrors.json", cwd=package):
        print("warning: mirrors.json is tracked by Git. Don't commit the swift-nio mirror in it.", file=sys.stderr)


def install(package):
    mirror = mirror_path(package)
    configured = configured_mirrors(package)
    for original in ORIGINALS:
        if configured.get(original, str(mirror)) != str(mirror):
            sys.exit(f"{original} already has another mirror: {configured[original]}")

    set_excluded(package, True)
    mirror.mkdir(parents=True, exist_ok=True)
    run("git", "init", "--quiet", "--bare", mirror)
    run("git", "fetch", "--quiet", "--depth", "1", "--no-tags", SOURCE, REVISION, cwd=mirror)
    run("git", "update-ref", "refs/heads/main", REVISION, cwd=mirror)
    run("git", "symbolic-ref", "HEAD", "refs/heads/main", cwd=mirror)
    run("git", "update-ref", f"refs/tags/{BASE_VERSION}", REVISION, cwd=mirror)

    for original in ORIGINALS:
        run("swift", "package", "--package-path", package, "config", "set-mirror",
            "--original", original, "--mirror", mirror)
    # An existing Package.resolved can name the unpatched commit, which the mirror lacks.
    run("swift", "package", "--package-path", package, "update", "swift-nio")


def verify(package):
    mirror = mirror_path(package)
    configured = configured_mirrors(package)
    for original in ORIGINALS:
        if configured.get(original) != str(mirror):
            sys.exit(f"{original} is not mirrored to {mirror}")

    pins = json.loads((package / "Package.resolved").read_text(encoding="utf-8"))["pins"]
    states = [pin["state"] for pin in pins if pin["identity"] == "swift-nio"]
    if [state.get("revision") for state in states] != [REVISION]:
        sys.exit(f"Package.resolved does not have exactly the patched swift-nio: {states}")

    checkout = package / ".build" / "checkouts" / "swift-nio"
    head = output("git", "rev-parse", "HEAD", cwd=checkout)
    if head != REVISION:
        sys.exit(f"{checkout} is at {head}, not {REVISION}")
    changes = output("git", "status", "--porcelain", cwd=checkout)
    if changes:
        sys.exit(f"{checkout} was changed:\n{changes}")
    print(f"swift-nio is {BASE_VERSION} with the WSAPoll fix ({REVISION})")


def remove(package):
    # SwiftPM can't read this pin without the mirror, so it has to go first.
    resolved = package / "Package.resolved"
    if resolved.exists():
        contents = json.loads(resolved.read_text(encoding="utf-8"))
        contents["pins"] = [pin for pin in contents["pins"] if pin["state"].get("revision") != REVISION]
        resolved.write_text(json.dumps(contents, indent=2) + "\n", encoding="utf-8")

    mirror = mirror_path(package)
    configured = configured_mirrors(package)
    for original in ORIGINALS:
        if configured.get(original) == str(mirror):
            run("swift", "package", "--package-path", package, "config", "unset-mirror",
                "--original", original)

    def make_writable(function, path, _):
        # Git writes its objects read-only, and Windows doesn't delete such files.
        os.chmod(path, stat.S_IWRITE)
        function(path)

    if mirror.parent.exists():
        shutil.rmtree(mirror.parent, onerror=make_writable)
    set_excluded(package, False)
    run("swift", "package", "--package-path", package, "resolve")


def main():
    parser = argparse.ArgumentParser(description="Build with a swift-nio that has the WSAPoll fix (Windows only).")
    parser.add_argument("--package-path", type=Path, default=Path.cwd(), help="the root package (default: this folder)")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--verify", action="store_true", help="only check that the fix is in use")
    action.add_argument("--remove", action="store_true", help="go back to the released swift-nio")
    arguments = parser.parse_args()

    if sys.platform != "win32":
        sys.exit("Only Windows needs this: the other platforms don't use swift-nio's WSAPoll selector.")
    package = arguments.package_path.resolve()
    if not (package / "Package.swift").exists():
        sys.exit(f"No Package.swift in {package}")

    if arguments.remove:
        remove(package)
        return
    if not arguments.verify:
        install(package)
    verify(package)


if __name__ == "__main__":
    main()
