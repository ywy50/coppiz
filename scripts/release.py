"""Build, test and verify the Coppiz release from a clean Git checkout."""

import argparse
import json
import platform
import re
import shutil
import subprocess as sp
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
ZIG = "0.17.1"
SEMVER = r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}"
TARGETS = {
    "linux_amd64": "x86_64-linux-musl",
    "linux_arm64": "aarch64-linux-musl",
    "darwin_amd64": "x86_64-macos",
    "darwin_arm64": "aarch64-macos",
}
FLAGS = ["-Doptimize=ReleaseSafe", "-Dstrip=true"]


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def version_number(value):
    require(re.fullmatch(SEMVER, value), f"Invalid release version {value!r}")
    return tuple(map(int, value.split(".")))


def notes(text, version):
    """Publish exactly the latest dated Keep a Changelog section."""
    sections = re.split(r"^## ", text, flags=re.MULTILINE)
    require(
        len(sections) >= 3 and sections[1].strip() == "[Unreleased]", "Empty [Unreleased] first"
    )
    previous = None
    for section in sections[2:]:
        heading, _, body = section.partition("\n")
        match = re.fullmatch(rf"\[({SEMVER})\] - (\d{{4}}-\d{{2}}-\d{{2}})", heading)
        require(match and body.strip(), f"Missing or invalid release notes for {heading!r}")
        current = version_number(match[1]), date.fromisoformat(match[2])
        if previous:
            require(
                current[0] < previous[0] and current[1] <= previous[1],
                "Order releases newest first",
            )
        else:
            require(match[1] == version, f"Expected latest changelog entry [{version}]")
        previous = current
    return "## " + sections[2].rstrip() + "\n"


def git(root, *args):
    return sp.check_output(["git", *args], cwd=root, text=True).strip()


def candidate(root, tag=None):
    """Check the version and commit, plus publication constraints for tagged builds."""
    require(not git(root, "status", "--porcelain", "--untracked-files=all"), "Commit changes first")
    manifest = (root / "build.zig.zon").read_text()
    versions = re.findall(r'^\s*\.version\s*=\s*"([^"]+)",', manifest, re.MULTILINE)
    require(len(versions) == 1, "Expected one version in build.zig.zon")
    version = versions[0]
    number = version_number(version)
    require(f'.minimum_zig_version = "{ZIG}",' in manifest, "Review release toolchain pin")
    head = git(root, "rev-parse", "HEAD")
    if tag is not None:
        require(tag == "v" + version, f"Expected tag v{version}")
        require(
            git(root, "rev-parse", "--is-shallow-repository") == "false",
            "Fetch all history and tags",
        )
        tags = git(root, "tag", "--list", "v*").splitlines()
        require(tag in tags, f"Missing tag {tag}")
        require(
            all(version_number(t[1:]) <= number for t in tags if re.fullmatch("v" + SEMVER, t)),
            "A newer tag already exists",
        )
        require(
            git(root, "rev-parse", f"refs/tags/{tag}^{{commit}}") == head, "Tag must point to HEAD"
        )
        merged = sp.run(
            ["git", "merge-base", "--is-ancestor", head, "refs/remotes/origin/main"],
            cwd=root,
            check=False,
        )
        require(merged.returncode == 0, "Tag must be on origin/main")
        notes((root / "CHANGELOG.md").read_text(), version)
    return version, head


def preflight(root, tag=None):
    version, head = candidate(root, tag)
    # During ordinary development [Unreleased] can grow under the last tag.
    if tag is None and not git(root, "tag", "--list", "v" + version):
        notes((root / "CHANGELOG.md").read_text(), version)
    return version, head


def binaries(version):
    return {f"coppiz_{version}_{key}": target for key, target in TARGETS.items()}


def metadata(version, revision):
    details = {
        "version": version,
        "revision": revision,
        "zig": ZIG,
        "flags": FLAGS,
        "targets": binaries(version),
    }
    return json.dumps(details, sort_keys=True, indent=2) + "\n"


def checksums(out, version):
    names = sorted([*binaries(version), "LICENSE", "build-info.json"])
    return "".join(f"{sha256((out / name).read_bytes()).hexdigest()}  {name}\n" for name in names)


def write_metadata(root, out, version, revision):
    shutil.copyfile(root / "LICENSE", out / "LICENSE")
    (out / "build-info.json").write_text(metadata(version, revision))
    (out / "checksums.txt").write_text(checksums(out, version))


def verify(root, out, version, revision):
    names = {*binaries(version), "LICENSE", "build-info.json", "checksums.txt"}
    require({p.name for p in out.iterdir()} == names, "Unexpected or missing release files")
    require(
        all(p.is_file() and not p.is_symlink() for p in out.iterdir()), "Expected regular files"
    )
    require(
        (out / "checksums.txt").read_bytes() == checksums(out, version).encode(),
        "Checksum mismatch",
    )
    require((out / "LICENSE").read_bytes() == (root / "LICENSE").read_bytes(), "License changed")
    require(
        (out / "build-info.json").read_bytes() == metadata(version, revision).encode(),
        "Build details changed",
    )
    for name, target in binaries(version).items():
        data = (out / name).read_bytes()
        require(
            str(root).encode() not in data and str(Path.home()).encode() not in data,
            f"Local build path found in {name}",
        )
        arm = target.startswith("aarch64")
        if target.endswith("macos"):
            # Mach-O 64-bit, little endian. cputype follows the magic.
            cpu = 0x0100000C if arm else 0x01000007
            correct = data[:8] == b"\xcf\xfa\xed\xfe" + cpu.to_bytes(4, "little")
        else:
            # ELF64, little endian. e_machine starts at byte 18.
            cpu = 183 if arm else 62
            correct = data[:6] == b"\x7fELF\x02\x01" and data[18:20] == cpu.to_bytes(2, "little")
        require(correct, f"Wrong binary format for {name}")


def smoke(out, version, expected=None):
    """Exercise the actual downloaded executable on the runner's architecture."""
    arch = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "amd64"}[platform.machine()]
    target = f"{platform.system().lower()}_{arch}"
    require(expected is None or expected == target, f"Expected {expected} runner, got {target}")
    binary = out / f"coppiz_{version}_{target}"
    binary.chmod(0o755)

    def run(*args):
        return sp.check_output([binary, *args], text=True, timeout=30).strip()

    require(run("--version") == version, "Unexpected executable version")
    caps = json.loads(run("--capabilities"))
    require(
        caps.get("version") == version and "append.batch" in caps.get("features", []),
        "Unexpected capabilities",
    )
    with TemporaryDirectory() as tmp:
        journal = ("--dir", tmp, "--journal", "smoke")
        run("init", *journal)
        entry = run("append", *journal, "--payload", "release-ok")
        require(run("read", *journal) == f"1:1 {entry} data release-ok", "Journal read failed")
        require(run("head", *journal) == "1:1", "Unexpected journal head")
    print(f"Verified version, capabilities and journal operations with {binary.name}")


def package(root, out, tag=None):
    version, head = preflight(root, tag)
    require(not out.exists(), f"Will not overwrite {out}")
    require(sp.check_output(["zig", "version"], text=True).strip() == ZIG, f"Use Zig {ZIG}")
    for target in ("x86_64-linux-gnu", "x86_64-linux-musl"):
        print("Testing", target, flush=True)
        sp.run(
            ["zig", "build", "test", f"-Dtarget={target}", "--summary", "all"],
            cwd=root,
            check=True,
        )
    out.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=out.parent) as tmp:
        stage = Path(tmp) / "assets"
        stage.mkdir()

        def build(item):
            name, target = item
            print("Building", name, flush=True)
            prefix = Path(tmp) / target
            sp.run(
                ["zig", "build", *FLAGS, f"-Dtarget={target}", "--prefix", prefix],
                cwd=root,
                check=True,
            )
            shutil.copy(prefix / "bin" / "coppiz", stage / name)

        # Each target installs to its own prefix. Surface every build failure
        # before producing the manifest or moving the staged directory.
        with ThreadPoolExecutor(max_workers=4) as workers:
            list(workers.map(build, binaries(version).items()))
        write_metadata(root, stage, version, head)
        verify(root, stage, version, head)
        smoke(stage, version)
        require(candidate(root, tag) == (version, head), "Checkout changed during build")
        stage.rename(out)
    print(f"Verified v{version} at {head} in {out}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    for action in ("rehearse", "package", "verify", "smoke"):
        command = sub.add_parser(action)
        if action in ("package", "verify"):
            command.add_argument("tag")
        if action == "smoke":
            command.add_argument("--target", choices=TARGETS)
        command.add_argument("directory", type=Path)
    args = parser.parse_args()
    out = args.directory.resolve()
    require(not out.is_relative_to(ROOT), "Choose a directory outside the checkout")
    tag = getattr(args, "tag", None)
    if args.action in ("package", "rehearse"):
        require(
            (platform.system(), platform.machine()) == ("Linux", "x86_64"), "Build on x86_64 Linux"
        )
        package(ROOT, out, tag)
    else:
        version, head = candidate(ROOT, tag)
        verify(ROOT, out, version, head)
        if args.action == "smoke":
            smoke(out, version, args.target)
        else:
            sys.stdout.write(notes((ROOT / "CHANGELOG.md").read_text(), version))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, sp.SubprocessError) as exc:
        sys.exit(f"Release stopped. {exc}")
