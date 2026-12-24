# Release and compatibility policy

The first published version is v0.1.0. Development happens at the version
declared in `build.zig.zon`. That value alone does not make a release. A version is
published only when an immutable `vMAJOR.MINOR.PATCH` Git tag and a matching
dated `CHANGELOG.md` section exist for the same commit.

`build.zig.zon` is the single source of truth for the program version.
`build.zig` reads it and hands the raw value to the library, which parses it
into `coppiz.version` (`src/root.zig`) and fails the build for values that are
not valid Semantic Versioning. The node prints that same version with
`coppiz --version` or `coppiz version` as a single SemVer line with no
prefix. The Git tag adds the leading `v`. There is no startup banner.

## Install the CLI

The release includes four standalone executables, the license,
`checksums.txt` and `build-info.json`. Each checksum covers the file
as downloaded. The manifest records the source commit, version, Zig
toolchain, build flags and target triples.

https://github.com/ywy50/coppiz/releases

| System | Processor | Filename ending |
|---|---|---|
| Linux | Intel or AMD x86-64 | `linux_amd64` |
| Linux | Arm64 | `linux_arm64` |
| macOS 15+ | Intel | `darwin_amd64` |
| macOS 15+ | Apple silicon | `darwin_arm64` |

The Linux executables are static. The macOS builds are unnotarized.
If your Mac requires notarization, use the [source build](README.md#quick-start).

This installs v0.13.0 under your home directory. It needs `curl`, `awk`
and either `sha256sum` or `shasum`. It stops before installation if the
download or checksum fails. A checksum from the same release detects a
damaged download. It gives no independent guarantee of origin.

```sh
(
  set -eu
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) target=linux_amd64 ;;
    Linux-aarch64|Linux-arm64) target=linux_arm64 ;;
    Darwin-x86_64) target=darwin_amd64 ;;
    Darwin-arm64) target=darwin_arm64 ;;
    *) echo 'Unsupported system' >&2; exit 1 ;;
  esac
  version=0.13.0
  file=coppiz_${version}_${target}
  url=https://github.com/ywy50/coppiz/releases/download/v$version
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  cd "$work"
  curl -fsSLO "$url/$file"
  curl -fsSLO "$url/checksums.txt"
  awk -v name="$file" '$2 == name { print $1 "  " name }' checksums.txt > selected.txt
  if command -v sha256sum >/dev/null; then
    sha256sum -c selected.txt
  else
    shasum -a 256 -c selected.txt
  fi
  mkdir -p "$HOME/.local/bin"
  install -m 755 "$file" "$HOME/.local/bin/coppiz"
  "$HOME/.local/bin/coppiz" --version
)
```

Make the CLI available to the commands in the [quick start](README.md#quick-start).

```sh
export PATH="$HOME/.local/bin:$PATH"
```

## Rehearse a release

Use a clean x86-64 Linux checkout with Git, Zig 0.17.1, uv and Python 3.11
or later. This checks the release scripts and documentation, runs
`zig build test` for GNU and musl, and builds all four executables with
`-Doptimize=ReleaseSafe -Dstrip=true`. Stripping removes debug symbols
and absolute build paths from the published files. The rehearsal uses
a fresh directory outside the checkout and leaves Git references alone.

```sh
work=$(mktemp -d)
uv run --no-project python -B -m unittest discover -s scripts -v
uv run --no-project scripts/project-kit.py docs-check
uv run --no-project python -B scripts/release.py rehearse "$work/artifacts"
```

Compare the rehearsed x86-64 file with the last published one. The script lets
both extend each other's journals and compares every answer, so it catches a
change of format or behaviour that the tests do not expect. It needs `perf`,
`strace` and GNU `time`. Download the last release to `./coppiz-old` first.

```sh
uv run --no-project scripts/compare-builds.py ./coppiz-old "$work"/artifacts/coppiz_*_linux_amd64
```

The [workflow](.github/workflows/release.yml) runs on pull requests and
version tags. The smoke jobs download the same files on each native runner,
verify every checksum and run the CLI. Each test checks the version and
capabilities, creates a journal, appends one payload and checks the read
and head. Only a tag push can reach the publication job. It independently
checks the manifest, release notes, reviewed commit and remote tag object
before calling `gh release create --verify-tag`.

## Publish from main

1. Choose the next version under the compatibility policy below. Update
   `build.zig.zon` and the install example. Move the pending notes into a
   dated `## [MAJOR.MINOR.PATCH] - YYYY-MM-DD` section immediately after
   an empty `## [Unreleased]`. The full section becomes the release notes.
2. Rehearse and merge the reviewed version change after all four native
   jobs pass. Fetch main and inspect the exact commit before tagging it.

```sh
git fetch origin main --tags
git log -1 --oneline origin/main
git show origin/main:build.zig.zon
git show origin/main:CHANGELOG.md | head -40
```

Create one new annotated tag at that reviewed commit. The push triggers
packaging and publication. Git refuses an existing tag.

```sh
(
  set -eu
  revision=$(git rev-parse origin/main)
  version=$(git show "$revision:build.zig.zon" | awk -F'"' '/^    \.version = / { print $2 }')
  test -n "$version"
  git tag -a "v$version" "$revision" -m "coppiz v$version"
  git push origin "refs/tags/v$version"
)
```

In a clean checkout at that tag, verify all published downloads against
the reviewed source. The final command exercises the native executable.

```sh
tag=$(git describe --tags --exact-match)
work=$(mktemp -d)
gh release download "$tag" --dir "$work/artifacts"
uv run --no-project python -B scripts/release.py verify "$tag" "$work/artifacts"
uv run --no-project python -B scripts/release.py smoke "$work/artifacts"
```

If a runner or network fails before publication, inspect the workflow
and any draft release. Retry transient failures on the original tag only
when the release does not exist. Never move a tag or overwrite published
files. For a source or packaging defect, prepare a new version.

## Compatibility contract

coppiz uses Semantic Versioning with the following explicit pre-1.0 policy:

- `0.MINOR.0` may make breaking changes. Release notes must label each break
  and give a concrete migration.
- `0.MINOR.PATCH` is backward compatible and contains fixes only.
- From `1.0.0`, incompatible public changes require a major release,
  compatible features a minor, compatible fixes a patch.

The public contract includes more than Zig declarations: the library API in
`src/root.zig`; documented CLI commands, flags and output; the schema of
journal settings and local config and their defaults; the on-disk entry, slot,
segment and snapshot formats (each carries a version a reader refuses when
unknown); and the replication wire protocol once [OQ
19](docs/prds/0003-membership-and-leadership.md) decides whether it is public (RFC 0001 keeps the
protocol specified either way; whether it is a public contract is that
question, not the library/service one). A signature-preserving change to
results, errors, defaults, side effects, wire data, or persisted data can
therefore be breaking.

Persisted and wire formats add one rule the Zig API does not have: a cluster
may run two adjacent versions during a rolling upgrade, the leader is
upgraded last, and the procedure is a runbook before the first release that
needs it (OQ 26).

Anything described as experimental or internal in documentation is outside
the stable API. A source-file location or absence from the README does not by
itself make a reachable surface private.

## Deprecation and migration

A stable surface is deprecated before removal. The deprecation names its
replacement, emits a warning where practical, and stays for at least one minor
release. On-disk format changes ship with `coppiz migrate`, never with an
implicit rewrite at open.
